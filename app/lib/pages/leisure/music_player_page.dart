import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';

import '../../services/app_state.dart';
import '../../services/leisure_remote_service.dart';
import '../../services/leisure_store.dart';
import '../../services/local_playback.dart';
import '../../services/music_background_service.dart';
import '../../widgets/leisure/synced_lyrics_view.dart';
import '../../widgets/leisure/music_atmosphere_background.dart';
import '../../services/music_stream_helper.dart';

String _formatDuration(Duration d) {
  final totalSec = d.inSeconds < 0 ? 0 : d.inSeconds;
  final m = totalSec ~/ 60;
  final s = totalSec % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

({String title, String artist}) _splitTitleArtist(String displayName) {
  final raw = displayName.trim();
  for (final sep in const [' · ', ' - ', ' — ']) {
    final idx = raw.indexOf(sep);
    if (idx > 0 && idx + sep.length < raw.length) {
      return (
        title: raw.substring(0, idx).trim(),
        artist: raw.substring(idx + sep.length).trim(),
      );
    }
  }
  return (title: raw.isEmpty ? '未命名曲目' : raw, artist: '');
}

String? _kugouHashOf(LeisureMediaItem track) {
  if (track.id.startsWith('remote-kugou-kugou:')) {
    return track.id.substring('remote-kugou-kugou:'.length);
  }
  if (track.id.startsWith('remote-kugou-')) {
    return track.id.substring('remote-kugou-'.length);
  }
  final m = RegExp(
    r'kugou(?::|%3A)([A-Za-z0-9]+)',
    caseSensitive: false,
  ).firstMatch(track.uri);
  return m?.group(1);
}

/// 全屏沉浸式音乐播放页（v2.5.15 重做）：
/// - 真实封面为中心（点击可与沉浸歌词视图切换），无封面采用克制纯色唱片排版兜底；
/// - 歌名与歌手仅呈现一处；歌词去边框融于背景，手滑不拉回并带「回到当前歌词」按钮；
/// - 三档背景系统：跟随封面（默认）/ 内置图库 / 相册自定义（可裁剪定位，按成员存服务端同步）。
class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({
    super.key,
    required this.state,
    this.playback,
    this.onToggleFavorite,
    this.onSelectQueueTrack,
  });

  final AppState state;
  final LocalPlayback? playback;
  final Future<void> Function(LeisureMediaItem track)? onToggleFavorite;
  final Future<void> Function(
    List<LeisureMediaItem> queue,
    LeisureMediaItem track,
  )?
  onSelectQueueTrack;

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final _audio = widget.playback ?? LocalPlayback.instance;
  final _picker = ImagePicker();
  late final AnimationController _spinCtrl = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 24),
  );

  static const Color _warmBg = Color(0xFFFFFAF1);
  static const Color _warmInk = Color(0xFF392D25);
  static const Color _terracotta = Color(0xFFA64C29);

  String? _loadedTrackId;
  bool _loadingLyrics = false;
  String _lyricSource = 'none';
  String _coverUrl = '';
  List<LrcLine> _lrcLines = const <LrcLine>[];
  String _plainLyrics = '';
  double? _draggingMs;
  bool _lyricsExpanded = false;
  bool _spinEnabled = true;
  bool _nightMode = false;
  bool _appResumed = true;
  bool _disableAnimations = false;
  List<MusicBackgroundPreset> _builtinPresets = const <MusicBackgroundPreset>[];
  Color _accentColor = const Color(0xFFA64C29);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    bindMusicUrlResolver(widget.state.client);
    _audio.addListener(_onAudioChanged);
    _audio.playingListenable.addListener(_syncVinylSpin);
    try {
      _audio.readyListenable.addListener(_syncVinylSpin);
    } catch (_) {
      // 测试桩未实现处理状态通道：忽略，仅由播放状态控制旋转。
    }
    _audio.playbackNotice.addListener(_onPlaybackNotice);
    MusicCoverCache.instance.addListener(_onCoverCacheChanged);
    widget.state.addListener(_onStateChanged);
    _loadBuiltinCatalog();
    _fetchLyricsForCurrent();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _audio.removeListener(_onAudioChanged);
    _audio.playingListenable.removeListener(_syncVinylSpin);
    try {
      _audio.readyListenable.removeListener(_syncVinylSpin);
    } catch (_) {}
    _audio.playbackNotice.removeListener(_onPlaybackNotice);
    MusicCoverCache.instance.removeListener(_onCoverCacheChanged);
    widget.state.removeListener(_onStateChanged);
    _spinCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    _syncVinylSpin();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _syncVinylSpin();
  }

  String? _safePlaybackError() {
    try {
      return _audio.error;
    } catch (_) {
      return null;
    }
  }

  /// 音源是否已就绪：真实播放器读取处理状态（缓冲/加载/失败为未就绪）；
  /// 测试桩或未实现该通道时按就绪处理，仅由播放状态与界面条件控制旋转。
  bool _safePlaybackReady() {
    try {
      return _audio.readyListenable.value;
    } catch (_) {
      return true;
    }
  }

  void _syncVinylSpin() {
    if (!mounted) return;
    final playing = _audio.playingListenable.value;
    final hasError = _safePlaybackError() != null;
    final shouldSpin =
        _spinEnabled &&
        !_disableAnimations &&
        _appResumed &&
        !_lyricsExpanded &&
        playing &&
        !hasError &&
        _safePlaybackReady() &&
        _audio.current != null;
    if (shouldSpin) {
      if (!_spinCtrl.isAnimating) {
        _spinCtrl.repeat();
      }
    } else {
      if (_spinCtrl.isAnimating) {
        _spinCtrl.stop(canceled: false);
      }
    }
  }

  void _onPlaybackNotice() {
    final msg = _audio.playbackNotice.value;
    if (msg == null || msg.isEmpty || !mounted) return;
    _audio.playbackNotice.value = null;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _onCoverCacheChanged() {
    final cur = _audio.current;
    final cached = cur != null
        ? MusicCoverCache.instance.getCover(cur.id)
        : null;
    if (cached != null && cached != _coverUrl && mounted) {
      setState(() => _coverUrl = cached);
    }
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  void _onAudioChanged() {
    if (!mounted) return;
    final cur = _audio.current;
    if (cur?.id != _loadedTrackId) {
      _fetchLyricsForCurrent();
      setState(() {});
    }
    _syncVinylSpin();
    // 其余播放/暂停状态由底部控制区 ValueListenableBuilder 局部消费，不再整页重建。
  }

  Future<void> _loadBuiltinCatalog() async {
    final presets = await MusicBackgroundCatalog.loadPresets();
    if (mounted) {
      setState(() => _builtinPresets = presets);
    }
  }

  Future<void> _fetchLyricsForCurrent({bool force = false}) async {
    final track = _audio.current;
    if (track == null) return;
    if (!force && _loadedTrackId == track.id) return;
    _loadedTrackId = track.id;

    final cachedCover = MusicCoverCache.instance.getCover(track.id) ?? '';
    if (!widget.state.isConfigured) {
      if (mounted) {
        setState(() {
          _loadingLyrics = false;
          _lyricSource = 'none';
          _coverUrl = cachedCover;
          _lrcLines = const <LrcLine>[];
          _plainLyrics = '';
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _loadingLyrics = true;
        _coverUrl = cachedCover;
        _lrcLines = const <LrcLine>[];
        _plainLyrics = '';
      });
    }
    try {
      final parts = _splitTitleArtist(track.displayName);
      final remote = LeisureRemoteService(widget.state.client);
      final res = await remote.fetchMusicLyrics(
        hash: _kugouHashOf(track),
        title: parts.title,
        artist: parts.artist,
        durationMs: _audio.player?.duration?.inMilliseconds ?? track.durationMs,
      );
      if (!mounted || _audio.current?.id != track.id) return;
      final parsed = res.lrc.isNotEmpty
          ? parseLrcLines(res.lrc)
          : const <LrcLine>[];
      final resolvedCover = res.coverUrl.trim().isNotEmpty
          ? res.coverUrl.trim()
          : cachedCover;
      if (resolvedCover.isNotEmpty) {
        MusicCoverCache.instance.putCover(track.id, resolvedCover);
      }
      setState(() {
        _loadingLyrics = false;
        _lyricSource = res.source;
        _coverUrl = resolvedCover;
        _lrcLines = parsed;
        _plainLyrics = res.plain;
      });
    } catch (_) {
      if (!mounted || _audio.current?.id != track.id) return;
      setState(() {
        _loadingLyrics = false;
        _lyricSource = 'none';
        _lrcLines = const <LrcLine>[];
        _plainLyrics = '';
      });
    }
  }

  String _resolveServerUrl(String rawUrl) {
    final u = rawUrl.trim();
    if (u.isEmpty) return '';
    if (u.startsWith('http://') || u.startsWith('https://')) return u;
    final base = widget.state.client.baseUrl.replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return u;
    return u.startsWith('/') ? '$base$u' : '$base/$u';
  }

  Map<String, String>? _serverHeadersFor(String url) {
    final base = widget.state.client.baseUrl.replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty || !url.startsWith(base)) return null;
    final key = widget.state.client.apiKey.trim();
    if (key.isEmpty) return null;
    return <String, String>{'X-API-Key': key};
  }

  MusicBackgroundPreset? _activePreset(MusicBackgroundConfig cfg) {
    if (_builtinPresets.isEmpty) return null;
    for (final p in _builtinPresets) {
      if (p.id == cfg.presetId) return p;
    }
    return _builtinPresets.first;
  }

  /// 计算当前实际生效的背景明暗倾向：默认暖色明亮，夜间深色可选。
  bool _isDarkSurface(BuildContext context, MusicBackgroundConfig cfg) {
    if (_nightMode) return true;
    switch (cfg.mode) {
      case MusicBackgroundMode.cover:
        // 默认暖色明亮（#FFFAF1），夜间模式下才切深色氛围。
        return false;
      case MusicBackgroundMode.builtin:
        final preset = _activePreset(cfg);
        if (preset != null) return preset.isDark;
        return Theme.of(context).brightness == Brightness.dark;
      case MusicBackgroundMode.custom:
        if (cfg.customUrl.isNotEmpty) {
          return cfg.customTone == MusicBackgroundTone.dark;
        }
        return Theme.of(context).brightness == Brightness.dark;
    }
  }

  Widget _buildBackgroundLayer(
    BuildContext context,
    MusicBackgroundConfig cfg,
    bool isDarkBg,
  ) {
    final fallbackDark = const Color(0xFF14181F);
    final fallbackLight = _warmBg;
    final baseColor = isDarkBg ? fallbackDark : fallbackLight;

    if (cfg.mode == MusicBackgroundMode.cover) {
      if (!isDarkBg) {
        return ColoredBox(
          color: _warmBg,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  const Color(0xFFFFF5E6),
                  _warmBg,
                  const Color(0xFFF9EFE0),
                ],
              ),
            ),
          ),
        );
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          MusicAtmosphereBackground(
            coverUrl: _coverUrl,
            trackKey: _audio.current?.id ?? '',
            onAccentChanged: (c) {
              if (mounted && _accentColor != c)
                setState(() => _accentColor = c);
            },
          ),
        ],
      );
    }

    Widget? imageLayer;
    if (cfg.mode == MusicBackgroundMode.builtin) {
      final preset = _activePreset(cfg);
      if (preset != null) {
        imageLayer = Image.asset(
          preset.assetPath,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => ColoredBox(color: baseColor),
        );
      }
    } else if (cfg.mode == MusicBackgroundMode.custom &&
        cfg.customUrl.isNotEmpty) {
      final fullUrl = _resolveServerUrl(cfg.customUrl);
      imageLayer = Image.network(
        fullUrl,
        headers: _serverHeadersFor(fullUrl),
        fit: BoxFit.cover,
        alignment: Alignment(cfg.alignX, cfg.alignY),
        errorBuilder: (_, _, _) => ColoredBox(color: baseColor),
      );
    }

    if (imageLayer == null) {
      // 无封面 / 无图时克制纯色兜底，禁止渐变色块假图
      return ColoredBox(color: baseColor);
    }

    final scrimBase = isDarkBg ? Colors.black : Colors.white;
    final topAlpha = (cfg.scrim * 0.72).clamp(0.10, 0.78);
    final midAlpha = (cfg.scrim * 0.88).clamp(0.14, 0.84);
    final bottomAlpha = (cfg.scrim * 1.05).clamp(0.20, 0.88);

    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: baseColor),
        imageLayer,
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                scrimBase.withValues(alpha: topAlpha),
                scrimBase.withValues(alpha: midAlpha),
                scrimBase.withValues(alpha: bottomAlpha),
              ],
              stops: const <double>[0.0, 0.48, 1.0],
            ),
          ),
        ),
      ],
    );
  }

  /// 旋转黑胶唱片视觉中心：每 24 秒一圈，暂停停在原角度，RepaintBoundary 独立隔离重绘；
  /// 点击与歌词同区域切换；无封面/加载中沿用同色系唱片纹理占位，避免切歌闪白。
  Widget _buildCoverVisual({
    required String trackKey,
    required bool isDarkBg,
    required double size,
  }) {
    final rimOuter = isDarkBg
        ? const Color(0xFF1D2433)
        : const Color(0xFF2B231E);
    final grooveCol = Colors.white.withValues(alpha: isDarkBg ? 0.12 : 0.14);
    final surfaceCol = isDarkBg
        ? const Color(0xFF141C2B)
        : const Color(0xFFEDE2D3);
    final artSize = size * 0.64;

    Widget placeholder() => _coverVinylPlaceholder(
      trackKey: trackKey,
      isDarkBg: isDarkBg,
      surfaceCol: surfaceCol,
      size: artSize,
    );

    return GestureDetector(
      key: const ValueKey('music_player_cover_card'),
      onTap: () {
        setState(() => _lyricsExpanded = !_lyricsExpanded);
        _syncVinylSpin();
      },
      child: RepaintBoundary(
        child: RotationTransition(
          key: const ValueKey('music_player_vinyl_rotor'),
          turns: _spinCtrl,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: rimOuter,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDarkBg ? 0.35 : 0.14),
                  blurRadius: 22,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                for (final ratio in const [0.92, 0.84, 0.76])
                  Container(
                    width: size * ratio,
                    height: size * ratio,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: grooveCol, width: 1),
                    ),
                  ),
                ClipOval(
                  child: SizedBox(
                    width: artSize,
                    height: artSize,
                    child: _coverUrl.isNotEmpty
                        ? Image.network(
                            _coverUrl,
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            loadingBuilder: (_, child, progress) =>
                                progress == null ? child : placeholder(),
                            errorBuilder: (_, _, _) => placeholder(),
                          )
                        : placeholder(),
                  ),
                ),
                Container(
                  width: size * 0.08,
                  height: size * 0.08,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isDarkBg ? const Color(0xFF14181F) : _warmBg,
                    border: Border.all(
                      color: isDarkBg ? Colors.white24 : const Color(0xFFD6C7B6),
                      width: 2,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 同色系抽象唱片纹理占位：不写 LOCAL、不重复歌名、不冒充专辑封面。
  Widget _coverVinylPlaceholder({
    required String trackKey,
    required bool isDarkBg,
    required Color surfaceCol,
    required double size,
  }) {
    final preset = musicFallbackForKey(trackKey);
    final ringTone = isDarkBg ? preset.accent : const Color(0xFF475569);
    return Container(
      key: const ValueKey('music_player_vinyl_placeholder'),
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: surfaceCol,
        gradient: RadialGradient(
          center: const Alignment(-0.25, -0.25),
          radius: 1.05,
          colors: [
            ringTone.withValues(alpha: isDarkBg ? 0.16 : 0.10),
            surfaceCol,
          ],
        ),
      ),
      child: Center(
        child: SizedBox(
          width: size * 0.72,
          height: size * 0.72,
          child: Stack(
            alignment: Alignment.center,
            children: [
              for (final factor in const [1.0, 0.82, 0.64, 0.46])
                Container(
                  width: size * 0.72 * factor,
                  height: size * 0.72 * factor,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: ringTone.withValues(
                        alpha: factor == 1.0 ? 0.24 : 0.12,
                      ),
                      width: 1,
                    ),
                  ),
                ),
              Container(
                width: size * 0.22,
                height: size * 0.22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: ringTone.withValues(alpha: isDarkBg ? 0.24 : 0.16),
                  border: Border.all(
                    color: ringTone.withValues(alpha: 0.40),
                    width: 1.2,
                  ),
                ),
                child: Center(
                  child: Container(
                    width: size * 0.06,
                    height: size * 0.06,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: surfaceCol,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickAndCropCustomBackground(
    MusicBackgroundConfig current,
  ) async {
    final picked = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1600,
      imageQuality: 85,
    );
    if (picked == null || !mounted) return;
    final bytes = await picked.readAsBytes();
    if (bytes.isEmpty || !mounted) return;
    final mime = picked.name.toLowerCase().endsWith('.png')
        ? 'image/png'
        : (picked.name.toLowerCase().endsWith('.webp')
              ? 'image/webp'
              : 'image/jpeg');

    final cropped = await _showCropPositionDialog(
      bytes: bytes,
      initialAlignX: current.alignX,
      initialAlignY: current.alignY,
      initialTone: current.customTone,
    );
    if (cropped == null || !mounted) return;

    if (!widget.state.isConfigured) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先连接服务器后再上传自定义背景（支持换设备同步）')),
      );
      return;
    }

    try {
      final url = await widget.state.uploadMusicBackgroundImage(
        bytes,
        mime: mime,
      );
      final next = current.copyWith(
        mode: MusicBackgroundMode.custom,
        customUrl: url,
        customTone: cropped.tone,
        alignX: cropped.alignX,
        alignY: cropped.alignY,
      );
      await widget.state.saveMusicBackgroundConfig(next);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已应用自定义背景并同步到账号')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('上传自定义背景失败：$e')));
      }
    }
  }

  Future<({double alignX, double alignY, MusicBackgroundTone tone})?>
  _showCropPositionDialog({
    required Uint8List bytes,
    required double initialAlignX,
    required double initialAlignY,
    required MusicBackgroundTone initialTone,
  }) async {
    var ax = initialAlignX;
    var ay = initialAlignY;
    var tone = initialTone;
    return showDialog<
      ({double alignX, double alignY, MusicBackgroundTone tone})
    >(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('调整背景构图与字色'),
          content: SizedBox(
            width: 280,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '拖动画面微调居中构图',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                GestureDetector(
                  onPanUpdate: (d) {
                    setDlg(() {
                      ax = (ax - d.delta.dx / 120).clamp(-1.0, 1.0);
                      ay = (ay - d.delta.dy / 160).clamp(-1.0, 1.0);
                    });
                  },
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: SizedBox(
                      width: 190,
                      height: 290,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.memory(
                            bytes,
                            fit: BoxFit.cover,
                            alignment: Alignment(ax, ay),
                          ),
                          ColoredBox(
                            color:
                                (tone == MusicBackgroundTone.dark
                                        ? Colors.black
                                        : Colors.white)
                                    .withValues(alpha: 0.35),
                          ),
                          Center(
                            child: Text(
                              '歌词预览效果\n清晰可读',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                color: tone == MusicBackgroundTone.dark
                                    ? Colors.white
                                    : const Color(0xFF1A1E24),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SegmentedButton<MusicBackgroundTone>(
                  segments: const [
                    ButtonSegment(
                      value: MusicBackgroundTone.dark,
                      label: Text('深底白字'),
                    ),
                    ButtonSegment(
                      value: MusicBackgroundTone.light,
                      label: Text('浅底深字'),
                    ),
                  ],
                  selected: {tone},
                  onSelectionChanged: (s) => setDlg(() => tone = s.first),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(ctx, (alignX: ax, alignY: ay, tone: tone)),
              child: const Text('确认使用'),
            ),
          ],
        ),
      ),
    );
  }

  void _showBackgroundSheet() {
    var cfg = widget.state.musicBackgroundConfig;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final cs = Theme.of(ctx).colorScheme;
          Future<void> apply(MusicBackgroundConfig next) async {
            cfg = next;
            setSheet(() {});
            await widget.state.saveMusicBackgroundConfig(next);
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '播放器背景',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  SegmentedButton<MusicBackgroundMode>(
                    key: const ValueKey('music_bg_mode_selector'),
                    segments: const [
                      ButtonSegment(
                        value: MusicBackgroundMode.cover,
                        label: Text('跟随封面'),
                      ),
                      ButtonSegment(
                        value: MusicBackgroundMode.builtin,
                        label: Text('内置图库'),
                      ),
                      ButtonSegment(
                        value: MusicBackgroundMode.custom,
                        label: Text('自定义'),
                      ),
                    ],
                    selected: {cfg.mode},
                    onSelectionChanged: (sel) {
                      final nextMode = sel.first;
                      if (nextMode == MusicBackgroundMode.builtin &&
                          _builtinPresets.isNotEmpty &&
                          cfg.presetId.isEmpty) {
                        unawaited(
                          apply(
                            cfg.copyWith(
                              mode: nextMode,
                              presetId: _builtinPresets.first.id,
                            ),
                          ),
                        );
                      } else {
                        unawaited(apply(cfg.copyWith(mode: nextMode)));
                      }
                    },
                  ),
                  const SizedBox(height: 14),
                  if (cfg.mode == MusicBackgroundMode.cover)
                    Text(
                      '自动提取当前曲目真实封面并做柔和模糊氛围，换歌自动切换；无封面时采用克制纯色兜底。',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  if (cfg.mode == MusicBackgroundMode.builtin) ...[
                    if (_builtinPresets.isEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          '内置背景图包（music-backgrounds.zip）尚未导入工程资源目录，导入后将自动显示全部 9 张暗/浅内置场景图。',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      SizedBox(
                        height: 124,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _builtinPresets.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 10),
                          itemBuilder: (_, i) {
                            final preset = _builtinPresets[i];
                            final selected =
                                cfg.presetId == preset.id ||
                                (cfg.presetId.isEmpty && i == 0);
                            return GestureDetector(
                              onTap: () => unawaited(
                                apply(
                                  cfg.copyWith(
                                    mode: MusicBackgroundMode.builtin,
                                    presetId: preset.id,
                                  ),
                                ),
                              ),
                              child: SizedBox(
                                width: 82,
                                child: Column(
                                  children: [
                                    Expanded(
                                      child: Container(
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: selected
                                                ? cs.primary
                                                : cs.outlineVariant,
                                            width: selected ? 2.2 : 1,
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            Image.asset(
                                              preset.assetPath,
                                              fit: BoxFit.cover,
                                            ),
                                            Positioned(
                                              right: 4,
                                              top: 4,
                                              child: Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 5,
                                                      vertical: 2,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: preset.isDark
                                                      ? Colors.black.withValues(
                                                          alpha: 0.65,
                                                        )
                                                      : Colors.white.withValues(
                                                          alpha: 0.80,
                                                        ),
                                                  borderRadius:
                                                      BorderRadius.circular(6),
                                                ),
                                                child: Text(
                                                  preset.isDark ? '暗' : '浅',
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w600,
                                                    color: preset.isDark
                                                        ? Colors.white
                                                        : Colors.black87,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      preset.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: selected
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                  if (cfg.mode == MusicBackgroundMode.custom) ...[
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: () {
                              Navigator.pop(ctx);
                              unawaited(_pickAndCropCustomBackground(cfg));
                            },
                            icon: const Icon(
                              Icons.photo_library_outlined,
                              size: 18,
                            ),
                            label: Text(
                              cfg.customUrl.isEmpty ? '从相册选图并裁剪' : '重新选图',
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (cfg.customUrl.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Text(
                            '文字明暗',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const Spacer(),
                          ChoiceChip(
                            label: const Text('深底白字'),
                            selected:
                                cfg.customTone == MusicBackgroundTone.dark,
                            onSelected: (_) => unawaited(
                              apply(
                                cfg.copyWith(
                                  customTone: MusicBackgroundTone.dark,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('浅底深字'),
                            selected:
                                cfg.customTone == MusicBackgroundTone.light,
                            onSelected: (_) => unawaited(
                              apply(
                                cfg.copyWith(
                                  customTone: MusicBackgroundTone.light,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(
                        '遮罩浓度',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          value: cfg.scrim,
                          min: 0.15,
                          max: 0.75,
                          onChanged: (v) {
                            cfg = cfg.copyWith(scrim: v);
                            setSheet(() {});
                          },
                          onChangeEnd: (v) =>
                              unawaited(apply(cfg.copyWith(scrim: v))),
                        ),
                      ),
                      SizedBox(
                        width: 38,
                        child: Text(
                          '${(cfg.scrim * 100).round()}%',
                          textAlign: TextAlign.end,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showSleepSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                '定时停止播放',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            for (final mins in const [15, 30, 45, 60])
              ListTile(
                leading: const Icon(Icons.bedtime_outlined),
                title: Text('$mins 分钟后停止'),
                onTap: () {
                  _audio.sleepAfter(mins);
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text('已设置 $mins 分钟后自动暂停')));
                },
              ),
            if (_audio.timerActive)
              ListTile(
                leading: const Icon(Icons.cancel_outlined),
                title: const Text('取消定时'),
                onTap: () {
                  _audio.sleepAfter(null);
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }

  void _showQueueSheet() {
    final queue = _audio.queue;
    final cs = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Text(
                      '当前播放列表 (${queue.length})',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: queue.length,
                  itemBuilder: (_, i) {
                    final item = queue[i];
                    final active = item.id == _audio.current?.id;
                    final parts = _splitTitleArtist(item.displayName);
                    return ListTile(
                      dense: true,
                      leading: active
                          ? Icon(Icons.graphic_eq_rounded, color: cs.primary)
                          : Text(
                              '${i + 1}',
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                      title: Text(
                        parts.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: active
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: active ? cs.primary : cs.onSurface,
                        ),
                      ),
                      subtitle: parts.artist.isEmpty
                          ? null
                          : Text(
                              parts.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                      onTap: () {
                        Navigator.pop(ctx);
                        if (widget.onSelectQueueTrack != null) {
                          unawaited(widget.onSelectQueueTrack!(queue, item));
                        } else {
                          unawaited(
                            _audio.player?.seek(Duration.zero, index: i),
                          );
                          unawaited(_audio.player?.play());
                        }
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final track = _audio.current;
    final player = _audio.player;
    if (track == null || player == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('正在播放')),
        body: const Center(child: Text('当前没有正在播放的曲目')),
      );
    }

    final cfg = widget.state.musicBackgroundConfig;
    final isDarkBg = _isDarkSurface(context, cfg);
    final fg = isDarkBg ? Colors.white : _warmInk;
    final fgMuted = fg.withValues(alpha: 0.62);
    final accent = isDarkBg ? Colors.white : _terracotta;
    final parts = _splitTitleArtist(track.displayName);
    final isRepeatOne = player.loopMode == LoopMode.one;
    final isShuffle = player.shuffleModeEnabled;

    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: isDarkBg ? const Color(0xFF14181F) : _warmBg,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _buildBackgroundLayer(context, cfg, isDarkBg),
          SafeArea(
            child: Column(
              children: [
                // 极简沉浸顶栏（不重复显示歌名）
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: '收起',
                        icon: Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 30,
                          color: fg,
                        ),
                        onPressed: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Center(
                          child: TextButton(
                            onPressed: () {
                              setState(
                                () => _lyricsExpanded = !_lyricsExpanded,
                              );
                              _syncVinylSpin();
                            },
                            child: Text(
                              _lyricsExpanded ? '歌词 · 封面' : '封面 · 歌词',
                              style: TextStyle(color: fg),
                            ),
                          ),
                        ),
                      ),
                      PopupMenuButton<VoidCallback>(
                        tooltip: '更多',
                        icon: Icon(Icons.more_horiz, color: fg),
                        onSelected: (action) => action(),
                        itemBuilder: (_) => [
                          PopupMenuItem(
                            key: const ValueKey('music_toggle_spin'),
                            value: () {
                              setState(() => _spinEnabled = !_spinEnabled);
                              _syncVinylSpin();
                            },
                            child: Text(_spinEnabled ? '关闭唱片转动' : '开启唱片转动'),
                          ),
                          PopupMenuItem(
                            key: const ValueKey('music_toggle_night'),
                            value: () =>
                                setState(() => _nightMode = !_nightMode),
                            child: Text(_nightMode ? '切换暖色明亮' : '切换夜间深色'),
                          ),
                          PopupMenuItem(
                            value: _showBackgroundSheet,
                            child: const Text('播放器背景'),
                          ),
                          PopupMenuItem(
                            value: _showSleepSheet,
                            child: Text(_audio.timerActive ? '定时已开启' : '定时关闭'),
                          ),
                          PopupMenuItem(
                            value: () => _fetchLyricsForCurrent(force: true),
                            child: Text('重新匹配歌词 · $_lyricSource'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      if (_lyricsExpanded)
                        return ValueListenableBuilder<Duration>(
                          valueListenable: _audio.positionListenable,
                          builder: (context, pos, _) {
                            return SyncedLyricsView(
                              lines: _lrcLines,
                              position: pos,
                              isDarkBackground: isDarkBg,
                              plainLyrics: _plainLyrics,
                              loading: _loadingLyrics,
                              activeFontSize: 20,
                              onSeek: (d) => _audio.seek(d),
                              onRetryMatch: () =>
                                  _fetchLyricsForCurrent(force: true),
                            );
                          },
                        );
                      final size = (constraints.biggest.shortestSide - 24)
                          .clamp(120.0, 288.0);
                      return Center(
                        child: _buildCoverVisual(
                          trackKey: track.id,
                          isDarkBg: isDarkBg,
                          size: size,
                        ),
                      );
                    },
                  ),
                ),
                // 歌名 22 sp / 歌手 14 sp（全页唯一一处）+ 喜欢按钮
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 4, 16, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              parts.title,
                              key: const ValueKey('music_player_title'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.w700,
                                color: fg,
                              ),
                            ),
                            if (parts.artist.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                parts.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  color: fgMuted,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (widget.onToggleFavorite != null)
                        IconButton(
                          tooltip: '喜欢',
                          icon: Icon(
                            track.favorite
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: track.favorite
                                ? const Color(0xFFFF5A6E)
                                : fgMuted,
                          ),
                          onPressed: () async {
                            await widget.onToggleFavorite!(track);
                            if (mounted) setState(() {});
                          },
                        ),
                    ],
                  ),
                ),

                // 底部进度条与控制栏
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
                  child: Column(
                    children: [
                      ValueListenableBuilder<Duration>(
                        valueListenable: _audio.durationListenable,
                        builder: (context, durValue, _) {
                          final total = durValue.inMilliseconds > 0
                              ? durValue
                              : (player.duration ??
                                    Duration(
                                      milliseconds: track.durationMs > 0
                                          ? track.durationMs
                                          : 0,
                                    ));
                          final maxMs = total.inMilliseconds > 0
                              ? total.inMilliseconds.toDouble()
                              : 1.0;
                          return ValueListenableBuilder<Duration>(
                            valueListenable: _audio.positionListenable,
                            builder: (context, posValue, _) {
                              final currentMs =
                                  (_draggingMs ??
                                          posValue.inMilliseconds.toDouble())
                                      .clamp(0.0, maxMs);
                              return Column(
                                children: [
                                  SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 2.4,
                                      activeTrackColor: accent,
                                      inactiveTrackColor: fg.withValues(
                                        alpha: 0.20,
                                      ),
                                      thumbColor: accent,
                                      thumbShape: const RoundSliderThumbShape(
                                        enabledThumbRadius: 4.5,
                                      ),
                                      overlayShape:
                                          const RoundSliderOverlayShape(
                                            overlayRadius: 12,
                                          ),
                                    ),
                                    child: Slider(
                                      key: const ValueKey(
                                        'music_player_seek_slider',
                                      ),
                                      value: currentMs,
                                      min: 0,
                                      max: maxMs,
                                      onChanged: total.inMilliseconds > 0
                                          ? (v) =>
                                                setState(() => _draggingMs = v)
                                          : null,
                                      onChangeEnd: total.inMilliseconds > 0
                                          ? (v) async {
                                              setState(
                                                () => _draggingMs = null,
                                              );
                                              await _audio.seek(
                                                Duration(
                                                  milliseconds: v.round(),
                                                ),
                                              );
                                            }
                                          : null,
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          _formatDuration(
                                            Duration(
                                              milliseconds: currentMs.round(),
                                            ),
                                          ),
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: fgMuted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                        Text(
                                          _formatDuration(total),
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: fgMuted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          IconButton(
                            tooltip: isShuffle
                                ? '随机播放'
                                : (isRepeatOne ? '单曲循环' : '列表循环'),
                            icon: Icon(
                              isShuffle
                                  ? Icons.shuffle_rounded
                                  : (isRepeatOne
                                        ? Icons.repeat_one_rounded
                                        : Icons.repeat_rounded),
                              color: (isShuffle || isRepeatOne) ? fg : fgMuted,
                            ),
                            onPressed: () async {
                              if (!isRepeatOne && !isShuffle) {
                                await player.setLoopMode(LoopMode.one);
                              } else if (isRepeatOne) {
                                await player.setLoopMode(LoopMode.all);
                                await player.setShuffleModeEnabled(true);
                              } else {
                                await player.setShuffleModeEnabled(false);
                                await player.setLoopMode(LoopMode.all);
                              }
                              if (mounted) setState(() {});
                            },
                          ),
                          IconButton(
                            tooltip: '上一首',
                            iconSize: 30,
                            color: fg,
                            onPressed: () => unawaited(_audio.skipPrevious()),
                            icon: const Icon(Icons.skip_previous_outlined),
                          ),
                          Material(
                            color: accent,
                            shape: const CircleBorder(),
                            child: InkWell(
                              key: const ValueKey('music_player_play_btn'),
                              customBorder: const CircleBorder(),
                              onTap: _audio.toggle,
                              child: SizedBox(
                                width: 60,
                                height: 60,
                                child: Center(
                                  child: ValueListenableBuilder<bool>(
                                    valueListenable: _audio.playingListenable,
                                    builder: (_, playing, _) => Icon(
                                      playing
                                          ? Icons.pause_rounded
                                          : Icons.play_arrow_rounded,
                                      size: 32,
                                      color: isDarkBg
                                          ? const Color(0xFF0B111E)
                                          : Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: '下一首',
                            iconSize: 30,
                            color: fg,
                            onPressed: () => unawaited(_audio.skipNext()),
                            icon: const Icon(Icons.skip_next_outlined),
                          ),
                          IconButton(
                            tooltip: '播放列表',
                            icon: Icon(Icons.queue_music_outlined, color: fg),
                            onPressed: _showQueueSheet,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
