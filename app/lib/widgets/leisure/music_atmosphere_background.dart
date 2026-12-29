import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

class MusicFallbackPreset {
  const MusicFallbackPreset({
    required this.id,
    required this.name,
    required this.assetPath,
    required this.accent,
  });

  final String id;
  final String name;
  final String assetPath;
  final Color accent;
}

/// 方案 §4.3 三张摄影级默认氛围背景图：晴朗海岸云层 / 暮色雪山湖影 / 雨夜暖色散景。
const List<MusicFallbackPreset> kMusicFallbackPresets = [
  MusicFallbackPreset(
    id: 'music_bg_sunny',
    name: '晴朗海岸云层',
    assetPath: 'assets/music/music_bg_sunny.jpg',
    accent: Color(0xFF7DD3FC),
  ),
  MusicFallbackPreset(
    id: 'music_bg_fuji',
    name: '暮色雪山湖影',
    assetPath: 'assets/music/music_bg_fuji.jpg',
    accent: Color(0xFFF9A8D4),
  ),
  MusicFallbackPreset(
    id: 'music_bg_night',
    name: '雨夜暖色散景',
    assetPath: 'assets/music/music_bg_night.jpg',
    accent: Color(0xFFFCD34D),
  ),
];

MusicFallbackPreset musicFallbackByHour(int hour) {
  if (hour >= 6 && hour < 16) return kMusicFallbackPresets[0];
  if (hour >= 16 && hour < 20) return kMusicFallbackPresets[1];
  return kMusicFallbackPresets[2];
}

MusicFallbackPreset musicFallbackForKey(String key) {
  if (key.trim().isEmpty) return musicFallbackByHour(DateTime.now().hour);
  var hash = 0;
  for (final unit in key.codeUnits) {
    hash = (hash * 31 + unit) & 0x7fffffff;
  }
  return kMusicFallbackPresets[hash % kMusicFallbackPresets.length];
}

/// 封面主色提取缓存：按 URL 解码 RGBA 抽样平均，提亮饱和度后作为进度条/光晕高亮色。
class MusicAccentColorCache {
  MusicAccentColorCache._();
  static final Map<String, Color> _cache = <String, Color>{};
  static final Set<String> _pending = <String>{};
  static final ValueNotifier<int> changes = ValueNotifier<int>(0);

  static Color? get(String url) => _cache[url.trim()];

  static Future<Color?> ensure(String url) async {
    final key = url.trim();
    if (key.isEmpty) return null;
    final cached = _cache[key];
    if (cached != null) return cached;
    if (_pending.contains(key)) return null;
    _pending.add(key);
    try {
      final ImageProvider provider = key.startsWith('assets/')
          ? AssetImage(key)
          : NetworkImage(key);
      final color = await _extract(provider);
      if (color != null) {
        _cache[key] = color;
        changes.value = changes.value + 1;
      }
      return color;
    } catch (_) {
      return null;
    } finally {
      _pending.remove(key);
    }
  }

  static Future<ui.Image?> _firstImage(ImageProvider provider) {
    final completer = Completer<ui.Image?>();
    final stream = provider.resolve(const ImageConfiguration());
    late ImageStreamListener listener;
    listener = ImageStreamListener(
      (frame, _) {
        if (!completer.isCompleted) completer.complete(frame.image);
      },
      onError: (_, _) {
        if (!completer.isCompleted) completer.complete(null);
      },
    );
    stream.addListener(listener);
    return completer.future.whenComplete(() {
      try {
        stream.removeListener(listener);
      } catch (_) {}
    }).timeout(const Duration(seconds: 6), onTimeout: () => null);
  }

  static Future<Color?> _extract(ImageProvider provider) async {
    final img = await _firstImage(provider);
    if (img == null) return null;
    try {
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      return _computeAccentFromRgba(data.buffer.asUint8List(), img.width, img.height);
    } finally {
      img.dispose();
    }
  }

  static Color _computeAccentFromRgba(Uint8List pixels, int width, int height) {
    final total = width * height;
    final step = (total / 400).ceil().clamp(1, 64);
    double rSum = 0, gSum = 0, bSum = 0, weightSum = 0;
    for (var i = 0; i < total; i += step) {
      final o = i * 4;
      if (o + 2 >= pixels.length) break;
      final r = pixels[o].toDouble();
      final g = pixels[o + 1].toDouble();
      final b = pixels[o + 2].toDouble();
      final maxC = [r, g, b].reduce((a, b) => a > b ? a : b);
      final minC = [r, g, b].reduce((a, b) => a < b ? a : b);
      final weight = 0.4 + (maxC - minC) / 255.0 * 1.6;
      rSum += r * weight;
      gSum += g * weight;
      bSum += b * weight;
      weightSum += weight;
    }
    if (weightSum <= 0) return const Color(0xFF7DD3FC);
    final base = Color.fromARGB(
      255,
      (rSum / weightSum).round().clamp(0, 255),
      (gSum / weightSum).round().clamp(0, 255),
      (bSum / weightSum).round().clamp(0, 255),
    );
    final hsl = HSLColor.fromColor(base);
    return hsl
        .withLightness(hsl.lightness.clamp(0.58, 0.76))
        .withSaturation(hsl.saturation.clamp(0.42, 0.92))
        .toColor();
  }
}

List<double> _saturationBrightnessMatrix(double saturation, double brightness) {
  const lr = 0.2126, lg = 0.7152, lb = 0.0722;
  final s = saturation;
  return <double>[
    (lr + (1 - lr) * s) * brightness, (lg * (1 - s)) * brightness, (lb * (1 - s)) * brightness, 0, 0,
    (lr * (1 - s)) * brightness, (lg + (1 - lg) * s) * brightness, (lb * (1 - s)) * brightness, 0, 0,
    (lr * (1 - s)) * brightness, (lg * (1 - s)) * brightness, (lb + (1 - lb) * s) * brightness, 0, 0,
    0, 0, 0, 1, 0,
  ];
}

/// 方案 §3.1 / §4.2 三层沉浸背景：
/// ① 当前封面（无封面则 3 张内置摄影氛围图）放大 1.16x + 高斯模糊 sigma 34 + 饱和 1.32 + 亮度 0.46
/// ② 纵向深色渐变 rgba(10,13,20,0.34 → 0.58 → 0.88)
/// ③ 封面主色（或兜底图高亮色）微弱径向光晕；切图/切色 450ms 平滑交叉淡入淡出。
class MusicAtmosphereBackground extends StatefulWidget {
  const MusicAtmosphereBackground({
    super.key,
    this.coverUrl = '',
    this.trackKey = '',
    this.serverHeaders,
    this.sigma = 34,
    this.overlayAlphaScale = 1.0,
    this.onAccentChanged,
  });

  final String coverUrl;
  final String trackKey;
  final Map<String, String>? serverHeaders;
  final double sigma;
  final double overlayAlphaScale;
  final ValueChanged<Color>? onAccentChanged;

  @override
  State<MusicAtmosphereBackground> createState() => _MusicAtmosphereBackgroundState();
}

class _MusicAtmosphereBackgroundState extends State<MusicAtmosphereBackground> {
  Color _accent = kMusicFallbackPresets[0].accent;

  @override
  void initState() {
    super.initState();
    _accent = widget.coverUrl.trim().isEmpty
        ? musicFallbackForKey(widget.trackKey).accent
        : (MusicAccentColorCache.get(widget.coverUrl.trim()) ?? const Color(0xFF7DD3FC));
    _updateAccentAsync();
  }

  @override
  void didUpdateWidget(covariant MusicAtmosphereBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl || oldWidget.trackKey != widget.trackKey) {
      setState(() {
        _accent = widget.coverUrl.trim().isEmpty
            ? musicFallbackForKey(widget.trackKey).accent
            : (MusicAccentColorCache.get(widget.coverUrl.trim()) ?? const Color(0xFF7DD3FC));
      });
      _updateAccentAsync();
    }
  }

  void _emitAccent(Color c) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onAccentChanged?.call(c);
    });
  }

  Future<void> _updateAccentAsync() async {
    final clean = widget.coverUrl.trim();
    if (clean.isEmpty) {
      _emitAccent(_accent);
      return;
    }
    final c = MusicAccentColorCache.get(clean) ?? await MusicAccentColorCache.ensure(clean);
    if (c != null && mounted && widget.coverUrl.trim() == clean) {
      setState(() => _accent = c);
      _emitAccent(c);
    } else {
      _emitAccent(_accent);
    }
  }

  @override
  Widget build(BuildContext context) {
    final clean = widget.coverUrl.trim();
    final fallback = musicFallbackForKey(widget.trackKey);
    final matrix = _saturationBrightnessMatrix(1.32, 0.46);
    final scaleAlpha = widget.overlayAlphaScale.clamp(0.0, 1.0);
    final cacheKey = ValueKey<String>(clean.isNotEmpty ? 'cover-$clean' : 'fallback-${fallback.assetPath}');

    return Positioned.fill(
      child: ColoredBox(
        color: const Color(0xFF0A0D14),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ClipRect(
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: widget.sigma, sigmaY: widget.sigma),
                child: ColorFiltered(
                  colorFilter: ColorFilter.matrix(matrix),
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 450),
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeIn,
                    child: Transform.scale(
                      key: cacheKey,
                      scale: 1.16,
                      child: SizedBox.expand(
                        child: clean.isNotEmpty
                            ? Image.network(
                                clean,
                                headers: widget.serverHeaders,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Image.asset(fallback.assetPath, fit: BoxFit.cover),
                              )
                            : Image.asset(fallback.assetPath, fit: BoxFit.cover),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0.0, 0.48, 1.0],
                  colors: [
                    const Color(0xFF0A0D14).withValues(alpha: 0.34 * scaleAlpha),
                    const Color(0xFF0A0D14).withValues(alpha: 0.58 * scaleAlpha),
                    const Color(0xFF0A0D14).withValues(alpha: 0.88 * scaleAlpha),
                  ],
                ),
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 450),
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0, -0.62),
                  radius: 0.95,
                  colors: [
                    _accent.withValues(alpha: 0.24),
                    _accent.withValues(alpha: 0.05),
                    Colors.transparent,
                  ],
                  stops: const [0.0, 0.45, 1.0],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 毛玻璃交互容器（Design Tokens 4.2：rgba(255,255,255,0.10–0.14) + 1px rgba(255,255,255,0.14–0.18) + blur 18）。
class MusicGlassBox extends StatelessWidget {
  const MusicGlassBox({
    super.key,
    required this.child,
    this.padding,
    this.borderRadius = 18,
    this.backgroundAlpha = 0.11,
    this.borderAlpha = 0.16,
    this.blur = 18,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double borderRadius;
  final double backgroundAlpha;
  final double borderAlpha;
  final double blur;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final borderR = BorderRadius.circular(borderRadius);
    Widget box = Container(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: backgroundAlpha),
        borderRadius: borderR,
        border: Border.all(color: Colors.white.withValues(alpha: borderAlpha)),
      ),
      padding: padding,
      child: child,
    );
    if (blur > 0) {
      box = ClipRRect(
        borderRadius: borderR,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
          child: box,
        ),
      );
    }
    if (onTap != null) {
      box = Material(
        color: Colors.transparent,
        child: InkWell(borderRadius: borderR, onTap: onTap, child: box),
      );
    }
    return box;
  }
}
