// 足迹 F4 年度短片（分镜）纯模型：不依赖 Flutter Widget / IO，便于单测。
//
// 输入是「已按视图 / 年份 / 成员 / 可见性筛选后的行程与回忆」，输出一组分镜：
// 封面 → 年度概览 → 城市卡片（次数 / 停留 / 最近到访 / 出行类型 / 交通 / 可选备注与照片）
// → 里程与远方（标注估算）→ 照片记忆（可选）→ 旅途回忆（可选）→ 结尾隐私说明。
// 导出能力边界见 services/annual_film_exporter.dart：当前项目没有视频编码器，
// 默认导出「分镜帧序列（PNG）+ storyboard.json」，不产出 MP4；长图导出保留。

import 'dart:convert';

import 'footprint.dart';
import 'travel_stats.dart';

/// 分镜时长 / 清晰度档位（低性能设备可选低清或缩短时长）。
enum AnnualFilmQuality { standard, low }

/// 帧尺寸（像素，宽 x 高；9:16 竖版）。
({int w, int h}) annualFilmFrameSize(AnnualFilmQuality quality) =>
    quality == AnnualFilmQuality.low ? (w: 180, h: 320) : (w: 360, h: 640);

/// 单个分镜的建议播放时长（毫秒）；低清档缩短。
int annualFilmSlideDurationMs(String kind, AnnualFilmQuality quality) {
  final base = switch (kind) {
    'cover' => 1800,
    'summary' => 2600,
    'city' => 2200,
    'mileage' => 2200,
    'photos' => 2600,
    'memories' => 2400,
    'end' => 1800,
    _ => 2000,
  };
  return quality == AnnualFilmQuality.low ? (base * 0.6).round() : base;
}

class AnnualFilmSlide {
  const AnnualFilmSlide({
    required this.id,
    required this.kind,
    required this.title,
    this.subtitle = '',
    this.lines = const <String>[],
    this.photoUrls = const <String>[],
    this.cityKey,
    this.durationMs = 2200,
  });

  final String id;

  /// cover / summary / city / mileage / photos / memories / end。
  final String kind;
  final String title;
  final String subtitle;
  final List<String> lines;
  final List<String> photoUrls;
  final String? cityKey;
  final int durationMs;
}

class AnnualFilm {
  const AnnualFilm({
    required this.year,
    required this.scopeLabel,
    required this.slides,
    required this.stats,
    required this.totalDurationMs,
    required this.tripCount,
    required this.photoCount,
    required this.memoryCount,
    required this.estimatedMileage,
    required this.selection,
  });

  final int? year;
  final String scopeLabel;
  final List<AnnualFilmSlide> slides;
  final TravelStats stats;
  final int totalDurationMs;
  final int tripCount;
  final int photoCount;
  final int memoryCount;

  /// 里程为按城市中心估算（F3 / F4 一致标注）。
  final bool estimatedMileage;
  final AnnualFilmSelection selection;

  int get slideCount => slides.length;
  bool get isEmpty => tripCount == 0 && memoryCount == 0;

  String get yearLabel => year == null ? '全部年份' : '$year 年';
}

/// 回顾素材选择：成员范围 + 年份 + 选入的素材。
class AnnualFilmSelection {
  const AnnualFilmSelection({
    this.view = 'all',
    this.memberIds = const <String>{},
    this.year,
    this.includePhotos = true,
    this.includeNotes = true,
    this.includeMemories = true,
    this.quality = AnnualFilmQuality.standard,
  });

  final String view;
  final Set<String> memberIds;
  final int? year;
  final bool includePhotos;
  final bool includeNotes;
  final bool includeMemories;
  final AnnualFilmQuality quality;

  AnnualFilmSelection copyWith({
    String? view,
    Set<String>? memberIds,
    Object? year = _unset,
    bool? includePhotos,
    bool? includeNotes,
    bool? includeMemories,
    AnnualFilmQuality? quality,
  }) {
    return AnnualFilmSelection(
      view: view ?? this.view,
      memberIds: memberIds ?? this.memberIds,
      year: year == _unset ? this.year : year as int?,
      includePhotos: includePhotos ?? this.includePhotos,
      includeNotes: includeNotes ?? this.includeNotes,
      includeMemories: includeMemories ?? this.includeMemories,
      quality: quality ?? this.quality,
    );
  }
}

const Object _unset = Object();

// ---------------------------------------------------------------------------
// 解析辅助（与 trip_editor_sheet / place_services 同一编码，但保持纯 Dart）
// ---------------------------------------------------------------------------

const String _kNotesMetaPrefix = '〔LifeOS足迹〕';

/// 备注正文（去掉 `〔LifeOS足迹〕` 元数据首行；损坏时整体当正文）。
String filmTripNotesBody(Map<String, dynamic> trip) {
  final raw = (trip['notes'] ?? '').toString().trim();
  if (raw.isEmpty) return '';
  if (!raw.startsWith(_kNotesMetaPrefix)) return raw;
  final nl = raw.indexOf('\n');
  return nl < 0 ? '' : raw.substring(nl + 1).trim();
}

/// 行程照片 URL（photo_urls_json / photo_urls；坏数据返回空）。
List<String> filmTripPhotoUrls(Map<String, dynamic> trip) {
  Object? raw = trip['photo_urls_json'];
  if (raw == null || (raw is String && raw.trim().isEmpty)) raw = trip['photo_urls'];
  if (raw == null) return const <String>[];
  dynamic decoded = raw;
  if (decoded is String) {
    final s = decoded.trim();
    if (s.isEmpty) return const <String>[];
    try {
      decoded = jsonDecode(s);
    } catch (_) {
      return const <String>[];
    }
  }
  if (decoded is! List) return const <String>[];
  final out = <String>[];
  for (final item in decoded) {
    if (item is String && item.trim().isNotEmpty && !out.contains(item.trim())) {
      out.add(item.trim());
    }
  }
  return out;
}

bool _isDeletedMemory(Map<String, dynamic> m) {
  final d = m['deleted_at'];
  if (d == null) return false;
  final s = d.toString().trim();
  return s.isNotEmpty && s != '0' && s != 'null';
}

// ---------------------------------------------------------------------------
// 城市聚合（用于城市卡片分镜）
// ---------------------------------------------------------------------------

class _FilmCity {
  _FilmCity({required this.key, required this.name, required this.province});

  final String key;
  final String name;
  final String province;
  final List<Map<String, dynamic>> trips = <Map<String, dynamic>>[];
  final List<String> visitTypes = <String>[];
  final List<String> transportModes = <String>[];
  final List<String> photos = <String>[];
  final List<String> notes = <String>[];
  int stayDays = 0;
  DateTime? firstDate;
  DateTime? latestDate;

  int get visitCount => trips.length;
  String get latestText => latestDate == null
      ? '日期待补'
      : '${latestDate!.year.toString().padLeft(4, '0')}-${latestDate!.month.toString().padLeft(2, '0')}-${latestDate!.day.toString().padLeft(2, '0')}';
}

String _fmtKm(double km) {
  if (km <= 0) return '0';
  return km >= 100 ? km.round().toString() : km.toStringAsFixed(1);
}

/// 纯函数：构建年度回顾分镜。
AnnualFilm buildAnnualFilm({
  required List<Map<String, dynamic>> trips,
  List<Map<String, dynamic>> memories = const <Map<String, dynamic>>[],
  List<String> knownProvinceShortNames = const <String>[],
  AnnualFilmSelection selection = const AnnualFilmSelection(),
  DateTime? now,
  String scopeLabel = '全家',
  int maxCitySlides = 8,
  int maxPhotoSlides = 6,
  int maxMemoryLines = 6,
}) {
  final year = selection.year;
  bool inYear(Map<String, dynamic> t) {
    if (year == null) return true;
    final d = parseIsoDate((t['start_date'] ?? '').toString());
    return d != null && d.year == year;
  }

  final scopedTrips = dedupeById(trips.where(inYear));
  final stats = computeTravelStats(scopedTrips, knownProvinceShortNames: knownProvinceShortNames);

  // 城市聚合。
  final byCity = <String, _FilmCity>{};
  final cityOrder = <String>[];
  for (final trip in scopedTrips) {
    final prov = tripProvinceShort(trip, knownShortNames: knownProvinceShortNames);
    var city = tripCityName(trip).trim();
    if (city.length > 1 && city.endsWith('市')) city = city.substring(0, city.length - 1);
    if (city.isEmpty && prov.isEmpty) continue;
    final key = '$prov|$city';
    final acc = byCity[key] ??= _FilmCity(key: key, name: city.isEmpty ? prov : city, province: prov);
    if (!cityOrder.contains(key)) cityOrder.add(key);
    acc.trips.add(trip);
    acc.stayDays += tripStayDays(trip);
    final vt = tripVisitTypeOf(trip);
    if (!acc.visitTypes.contains(vt)) acc.visitTypes.add(vt);
    final tm = tripTransportModeOf(trip);
    if (!acc.transportModes.contains(tm)) acc.transportModes.add(tm);
    final d = parseIsoDate((trip['start_date'] ?? '').toString());
    if (d != null) {
      if (acc.firstDate == null || d.isBefore(acc.firstDate!)) acc.firstDate = d;
      if (acc.latestDate == null || d.isAfter(acc.latestDate!)) acc.latestDate = d;
    }
    if (selection.includePhotos) {
      for (final u in filmTripPhotoUrls(trip)) {
        if (!acc.photos.contains(u)) acc.photos.add(u);
      }
    }
    if (selection.includeNotes) {
      final body = filmTripNotesBody(trip);
      if (body.isNotEmpty && !acc.notes.contains(body)) acc.notes.add(body);
    }
  }
  final cities = [for (final k in cityOrder) byCity[k]!]
    ..sort((a, b) {
      final byCount = b.visitCount.compareTo(a.visitCount);
      if (byCount != 0) return byCount;
      final byStay = b.stayDays.compareTo(a.stayDays);
      if (byStay != 0) return byStay;
      return a.name.compareTo(b.name);
    });

  // 回忆（只取传入的可见回忆；软删忽略）。
  final visibleMemories = <Map<String, dynamic>>[];
  for (final m in memories) {
    if (_isDeletedMemory(m)) continue;
    final content = (m['content'] ?? '').toString().trim();
    if (content.isEmpty) continue;
    if (year != null) {
      final created = DateTime.tryParse((m['created_at'] ?? '').toString().trim());
      if (created != null && created.year != year) continue;
    }
    visibleMemories.add(m);
  }

  final slides = <AnnualFilmSlide>[];
  final quality = selection.quality;
  int dur(String kind) => annualFilmSlideDurationMs(kind, quality);

  final scopeTripsCount = scopedTrips.length;
  final yearText = year == null ? '全部年份' : '$year 年';
  final totalPhotos = cities.fold<int>(0, (a, c) => a + c.photos.length);
  final kmText = _fmtKm(stats.totalMileageKm);

  // 1) 封面。
  slides.add(AnnualFilmSlide(
    id: 'cover',
    kind: 'cover',
    title: '$yearText年度足迹',
    subtitle: '$scopeLabel · ${scopeTripsCount} 段行程 · ${stats.cityCount} 座城市',
    lines: <String>[
      if (scopeTripsCount > 0)
        '点亮 ${stats.provinceCount} 省 · ${stats.cityCount} 城${stats.countryCount > 0 ? ' · ${stats.countryCount} 国' : ''}'
      else
        '这一年还没有足迹记录',
      if (stats.totalStayDays > 0) '停留 ${stats.totalStayDays} 天 · 里程约 $kmText km（估算）',
    ],
    durationMs: dur('cover'),
  ));

  // 2) 年度概览。
  final farthest = stats.farthestLeg;
  slides.add(AnnualFilmSlide(
    id: 'summary',
    kind: 'summary',
    title: '$yearText概览',
    subtitle: scopeLabel,
    lines: <String>[
      '出行 ${stats.tripCount} 次 · 停留 ${stats.totalStayDays} 天 · 最长连续 ${stats.longestStreakDays} 天',
      '省份 ${stats.provinceCount} · 城市 ${stats.cityCount} · 国家 ${stats.countryCount}',
      '交通：飞机${stats.transportCount('plane')} / 火车${stats.transportCount('train')} / 自驾${stats.transportCount('car')} / 其他${stats.transportCount('other')}',
      if (stats.longestStayCity.isNotEmpty) '停留最久：${stats.longestStayCity} ${stats.longestStayDays} 天',
      if (farthest.hasValue) '最远一段：${farthest.fromCity} → ${farthest.toCity} 约 ${_fmtKm(farthest.km)} km（估算）',
    ],
    durationMs: dur('summary'),
  ));

  // 3) 城市卡片。
  for (final c in cities.take(maxCitySlides)) {
    final lines = <String>[
      '${c.province.isEmpty ? '足迹' : c.province} · 去过 ${c.visitCount} 次 · 停留 ${c.stayDays} 天',
      '最近 ${c.latestText}',
      '出行：${c.visitTypes.map(visitTypeLabel).join('、')} · 交通：${c.transportModes.map(transportModeLabel).join('、')}',
      if (c.notes.isNotEmpty) '“${c.notes.first}”',
    ];
    slides.add(AnnualFilmSlide(
      id: 'city:${c.key}',
      kind: 'city',
      title: c.name,
      subtitle: '${c.province.isEmpty ? '足迹' : c.province} · 去过 ${c.visitCount} 次',
      lines: lines,
      photoUrls: List<String>.unmodifiable(c.photos.take(3)),
      cityKey: c.key,
      durationMs: dur('city'),
    ));
  }

  // 4) 里程与远方。
  if (stats.totalMileageKm > 0 || farthest.hasValue) {
    slides.add(AnnualFilmSlide(
      id: 'mileage',
      kind: 'mileage',
      title: '里程与远方',
      lines: <String>[
        '总里程约 $kmText km（估算）',
        if (farthest.hasValue)
          '最远一段：${farthest.fromCity} → ${farthest.toCity} 约 ${_fmtKm(farthest.km)} km${farthest.year > 0 ? '（${farthest.year}）' : ''}',
        '估算口径：按城市中心球面距离累加，非实际路径',
      ],
      durationMs: dur('mileage'),
    ));
  }

  // 5) 照片记忆（可选）。
  final allPhotos = <String>[];
  for (final c in cities) {
    for (final u in c.photos) {
      if (!allPhotos.contains(u)) allPhotos.add(u);
    }
  }
  if (selection.includePhotos && allPhotos.isNotEmpty) {
    slides.add(AnnualFilmSlide(
      id: 'photos',
      kind: 'photos',
      title: '照片记忆',
      subtitle: '共 ${allPhotos.length} 张',
      lines: <String>['来自 ${cities.where((c) => c.photos.isNotEmpty).length} 座城市'],
      photoUrls: List<String>.unmodifiable(allPhotos.take(maxPhotoSlides)),
      durationMs: dur('photos'),
    ));
  }

  // 6) 旅途回忆（可选）。
  if (selection.includeMemories && visibleMemories.isNotEmpty) {
    final lines = <String>[
      for (final m in visibleMemories.take(maxMemoryLines)) (m['content'] ?? '').toString().trim(),
    ];
    slides.add(AnnualFilmSlide(
      id: 'memories',
      kind: 'memories',
      title: '旅途回忆',
      subtitle: '共 ${visibleMemories.length} 条',
      lines: lines,
      durationMs: dur('memories'),
    ));
  }

  // 7) 结尾。
  slides.add(AnnualFilmSlide(
    id: 'end',
    kind: 'end',
    title: scopeTripsCount > 0 ? '下一站，继续点亮' : '去记录下一段旅程',
    subtitle: '由 LifeOS 生成 · 仅含已记录足迹，不含实时位置',
    durationMs: dur('end'),
  ));

  return AnnualFilm(
    year: year,
    scopeLabel: scopeLabel,
    slides: List<AnnualFilmSlide>.unmodifiable(slides),
    stats: stats,
    totalDurationMs: slides.fold<int>(0, (a, s) => a + s.durationMs),
    tripCount: stats.tripCount,
    photoCount: totalPhotos,
    memoryCount: visibleMemories.length,
    estimatedMileage: true,
    selection: selection,
  );
}

List<Map<String, dynamic>> dedupeById(Iterable<Map<String, dynamic>> trips) {
  final seen = <String>{};
  final out = <Map<String, dynamic>>[];
  for (final t in trips) {
    final id = (t['id'] ?? '').toString().trim();
    if (id.isNotEmpty && !seen.add(id)) continue;
    out.add(t);
  }
  return out;
}
