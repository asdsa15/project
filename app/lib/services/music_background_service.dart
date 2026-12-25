import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 音乐播放器背景三档模式。
enum MusicBackgroundMode {
  cover('cover', '跟随封面'),
  builtin('builtin', '内置图库'),
  custom('custom', '相册自定义');

  const MusicBackgroundMode(this.code, this.label);
  final String code;
  final String label;

  static MusicBackgroundMode fromCode(String? code) {
    for (final m in values) {
      if (m.code == code) return m;
    }
    return MusicBackgroundMode.cover;
  }
}

/// 背景明暗倾向，决定歌词与控制文字使用深底白字还是浅底深字。
enum MusicBackgroundTone {
  dark('dark', '深色背景（白字）'),
  light('light', '浅色背景（深字）');

  const MusicBackgroundTone(this.code, this.label);
  final String code;
  final String label;

  static MusicBackgroundTone fromCode(String? code) =>
      code == 'light' ? MusicBackgroundTone.light : MusicBackgroundTone.dark;
}

/// 内置音乐背景图元数据（与 music-backgrounds.zip / MANIFEST.txt 对齐）。
class MusicBackgroundPreset {
  const MusicBackgroundPreset({
    required this.id,
    required this.name,
    required this.assetPath,
    required this.tone,
  });

  final String id;
  final String name;
  final String assetPath;
  final MusicBackgroundTone tone;

  bool get isDark => tone == MusicBackgroundTone.dark;
}

/// 成员级音乐播放器背景配置（持久化至 member_settings.music_bg_json，换设备同步）。
class MusicBackgroundConfig {
  const MusicBackgroundConfig({
    this.mode = MusicBackgroundMode.cover,
    this.presetId = '',
    this.customUrl = '',
    this.customTone = MusicBackgroundTone.dark,
    this.alignX = 0.0,
    this.alignY = 0.0,
    this.scrim = 0.42,
  });

  final MusicBackgroundMode mode;
  final String presetId;
  final String customUrl;
  final MusicBackgroundTone customTone;
  final double alignX;
  final double alignY;
  final double scrim;

  MusicBackgroundConfig copyWith({
    MusicBackgroundMode? mode,
    String? presetId,
    String? customUrl,
    MusicBackgroundTone? customTone,
    double? alignX,
    double? alignY,
    double? scrim,
  }) {
    return MusicBackgroundConfig(
      mode: mode ?? this.mode,
      presetId: presetId ?? this.presetId,
      customUrl: customUrl ?? this.customUrl,
      customTone: customTone ?? this.customTone,
      alignX: (alignX ?? this.alignX).clamp(-1.0, 1.0),
      alignY: (alignY ?? this.alignY).clamp(-1.0, 1.0),
      scrim: (scrim ?? this.scrim).clamp(0.12, 0.78),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'mode': mode.code,
        'preset_id': presetId,
        'custom_url': customUrl,
        'custom_tone': customTone.code,
        'align_x': double.parse(alignX.toStringAsFixed(3)),
        'align_y': double.parse(alignY.toStringAsFixed(3)),
        'scrim': double.parse(scrim.toStringAsFixed(3)),
      };

  static MusicBackgroundConfig fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const MusicBackgroundConfig();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return fromJson(decoded);
      if (decoded is Map) return fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {}
    return const MusicBackgroundConfig();
  }

  static MusicBackgroundConfig fromJson(Map<String, dynamic> m) {
    double asDouble(dynamic v, double fallback) =>
        v is num ? v.toDouble() : (double.tryParse(v?.toString() ?? '') ?? fallback);
    return MusicBackgroundConfig(
      mode: MusicBackgroundMode.fromCode(m['mode']?.toString()),
      presetId: (m['preset_id'] ?? '').toString().trim(),
      customUrl: (m['custom_url'] ?? '').toString().trim(),
      customTone: MusicBackgroundTone.fromCode(m['custom_tone']?.toString()),
      alignX: asDouble(m['align_x'], 0.0).clamp(-1.0, 1.0),
      alignY: asDouble(m['align_y'], 0.0).clamp(-1.0, 1.0),
      scrim: asDouble(m['scrim'], 0.42).clamp(0.12, 0.78),
    );
  }
}

/// 内置图库加载器：只加载随附资产包 `assets/music_backgrounds/` 中的图片与 `MANIFEST.txt`，
/// 绝不自行拼网图或假图。
class MusicBackgroundCatalog {
  MusicBackgroundCatalog._();

  static const String _manifestPath = 'assets/music_backgrounds/MANIFEST.txt';
  static List<MusicBackgroundPreset>? _cached;

  static const Map<String, String> _knownDisplayNames = <String, String>{
    'bg-dark-jiangnan-night': '江南夜',
    'bg-dark-snow-cabin': '雪山小屋',
    'bg-dark-sea-sailboat': '海面孤帆',
    'bg-dark-lighthouse': '海岸灯塔',
    'bg-dark-lantern-street': '古城灯笼街',
    'bg-light-bamboo-morning': '竹林晨光',
    'bg-light-wheat-tree': '麦田孤树',
    'bg-light-plum-wall': '梅枝粉墙',
    'bg-light-bamboo-mist': '竹林晨雾',
  };

  /// 解析 MANIFEST.txt 文本（支持 `filename\ttone\t1080x1920\t115KB` 与 `filename|tone|displayName` 等格式）。
  static List<MusicBackgroundPreset> parseManifest(String raw) {
    final out = <MusicBackgroundPreset>[];
    final dimRe = RegExp(r'^\d+x\d+$', caseSensitive: false);
    for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.contains('|')
          ? line.split('|').map((e) => e.trim()).toList()
          : line.contains('\t')
              ? line.split('\t').map((e) => e.trim()).toList()
              : line.contains(',')
                  ? line.split(',').map((e) => e.trim()).toList()
                  : line.split(RegExp(r'\s+')).map((e) => e.trim()).toList();
      if (parts.isEmpty) continue;
      final file = parts[0];
      if (!RegExp(r'\.(jpg|jpeg|png|webp)$', caseSensitive: false).hasMatch(file)) {
        continue;
      }
      final toneToken = parts.length >= 2 ? parts[1].toLowerCase() : 'dark';
      final tone = (toneToken == 'light' || toneToken == '浅' || toneToken == '浅色')
          ? MusicBackgroundTone.light
          : MusicBackgroundTone.dark;
      final baseName = file.replaceAll(RegExp(r'\.[^.]+$'), '');
      final rawThird = parts.length >= 3 ? parts[2] : '';
      final name = (rawThird.isNotEmpty && !dimRe.hasMatch(rawThird))
          ? rawThird
          : (_knownDisplayNames[baseName] ?? baseName);
      out.add(
        MusicBackgroundPreset(
          id: baseName,
          name: name,
          assetPath: 'assets/music_backgrounds/$file',
          tone: tone,
        ),
      );
    }
    return out;
  }

  /// 读取已随包打入的内置图库；若资产包尚未放入则返回空列表。
  static Future<List<MusicBackgroundPreset>> loadPresets({
    AssetBundle? bundle,
    bool forceReload = false,
  }) async {
    if (!forceReload && _cached != null) return _cached!;
    final b = bundle ?? rootBundle;
    try {
      final raw = await b.loadString(_manifestPath);
      final parsed = parseManifest(raw);
      _cached = parsed;
      return parsed;
    } catch (_) {
      _cached = const <MusicBackgroundPreset>[];
      return const <MusicBackgroundPreset>[];
    }
  }
}

/// 跨页共享的曲目真实封面 URL 缓存（播放页拉到封面后，音乐库列表缩略图自动联动显示）。
class MusicCoverCache extends ChangeNotifier {
  MusicCoverCache._();
  static final MusicCoverCache instance = MusicCoverCache._();

  final Map<String, String> _byTrackId = <String, String>{};

  String? getCover(String trackId) {
    final u = _byTrackId[trackId];
    return (u != null && u.isNotEmpty) ? u : null;
  }

  void putCover(String trackId, String coverUrl) {
    final clean = coverUrl.trim();
    if (trackId.isEmpty || clean.isEmpty) return;
    if (_byTrackId[trackId] == clean) return;
    _byTrackId[trackId] = clean;
    notifyListeners();
  }
}
