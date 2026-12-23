// 足迹地图的数据派生（纯函数 + 轻量模型），v1.9 从 travel_interactive_map.dart 拆出，
// 供默认「自绘足迹视图」、OpenFreeMap 街道图与高德兜底层共用，避免循环依赖。
//
// 坐标口径（v1.9）：[TravelCityMark.lat] / [TravelCityMark.lng] 与 [TravelRoute.points]
// 一律保存 **WGS-84 原始坐标**（内置城市表 / 行程自带 GPS，均为 WGS-84）。
// 只有高德底图（GCJ-02）需要在渲染层用 `wgs84ToGcj02` 转换（见 travel_interactive_map.dart
// 的 `travelLayerCoord`）；自绘足迹视图、OpenFreeMap 矢量街道图、离线 Canvas 地图直接用 WGS-84，
// 这样「定位落点不因换底图而偏移」。

import 'dart:ui' show Color;

import 'package:maplibre_gl/maplibre_gl.dart' show LatLng;

import '../utils/china_cities.dart';
import '../utils/coord_transform.dart' show gcj02ToWgs84;
import '../utils/footprint.dart';
import '../utils/travel_stats.dart';
import 'place_services.dart';

/// 出行类型（六态）配色：居住 / 工作 / 游玩 / 出差 / 换乘 / 路过。
/// 用于城市光点描边、省份填色与图例。
const Map<String, Color> kTravelVisitTypeColors = <String, Color>{
  'residence': Color(0xFF0D9488),
  'work': Color(0xFF6366F1),
  'travel': Color(0xFFF59E0B),
  'business': Color(0xFFEF4444),
  'transit': Color(0xFF0EA5E9),
  'pass': Color(0xFF94A3B8),
};

Color travelVisitTypeColor(String type) =>
    kTravelVisitTypeColors[normalizeTripVisitType(type)] ?? kTravelVisitTypeColors[kTripVisitTypeDefault]!;

/// 一个已点亮的城市（同城多条行程合并）。
class TravelCityMark {
  const TravelCityMark({
    required this.key,
    required this.name,
    required this.province,
    required this.lat,
    required this.lng,
    required this.located,
    required this.trips,
    required this.photos,
    this.visitCount = 1,
    this.stayDays = 0,
    this.visitTypes = const <String>[],
    this.transportModes = const <String>[],
    this.firstDate,
    this.latestDate,
  });

  /// 稳定主键：`省|城市词干`（未定位城市带 `?|` 前缀）。
  final String key;
  final String name;
  final String province;

  /// **WGS-84** 经纬度；[located] 为 false 时为 0，仅用于清单展示，绝不进地图 Pin。
  final double lat;
  final double lng;

  /// 是否有可靠坐标（内置城市表，或行程自带且在合理经纬度范围内）。
  final bool located;
  final List<Map<String, dynamic>> trips;
  final List<String> photos;

  /// v2.0：去过几次（同城多条行程累计）。
  final int visitCount;

  /// v2.0：累计停留天数（start..end 含首尾，缺 end 按 1 天）。
  final int stayDays;

  /// v2.0：出现过的出行类型（按第一次出现顺序，已归一）。
  final List<String> visitTypes;

  /// v2.0：出现过的交通方式（按第一次出现顺序，已归一）。
  final List<String> transportModes;

  /// v2.0：第一次 / 最近一次出行日期（无可解析日期为 null）。
  final DateTime? firstDate;
  final DateTime? latestDate;

  int get tripCount => trips.length;

  /// 主要出行类型（出现次数最多；并列按六态顺序取先者）。
  String get dominantVisitType {
    if (visitTypes.isEmpty) return kTripVisitTypeDefault;
    var best = visitTypes.first;
    var bestCount = -1;
    for (final type in kTripVisitTypes) {
      var c = 0;
      for (final t in trips) {
        if (tripVisitTypeOf(t) == type) c++;
      }
      if (c > bestCount) {
        bestCount = c;
        best = type;
      }
    }
    return best;
  }

  /// 主要交通方式（用于航线 / 图例）。
  String get dominantTransportMode {
    if (transportModes.isEmpty) return kTripTransportModeDefault;
    var best = transportModes.first;
    var bestCount = -1;
    for (final mode in kTripTransportModes) {
      var c = 0;
      for (final t in trips) {
        if (tripTransportModeOf(t) == mode) c++;
      }
      if (c > bestCount) {
        bestCount = c;
        best = mode;
      }
    }
    return best;
  }
}

/// 同一年的城市航线（已定位城市按出发日期升序；相邻同城已去重）。
class TravelRoute {
  const TravelRoute({
    required this.year,
    required this.points,
    required this.cityKeys,
    this.segmentModes = const <String>[],
  });

  final int year;

  /// 航线节点，**WGS-84** 坐标（高德图层渲染前再转 GCJ-02）。
  final List<LatLng> points;
  final List<String> cityKeys;

  /// v2.0：每段航线的交通方式（长度 = points.length - 1）；缺省按 other 处理。
  final List<String> segmentModes;

  /// 某一段的交通方式。
  String modeForSegment(int index) {
    if (index < 0 || index >= segmentModes.length) return kTripTransportModeDefault;
    return normalizeTripTransportMode(segmentModes[index]);
  }

  /// 整条航线的主要交通方式（出现次数最多者）。
  String get dominantTransportMode {
    if (segmentModes.isEmpty) return kTripTransportModeDefault;
    var best = kTripTransportModeDefault;
    var bestCount = -1;
    for (final mode in kTripTransportModes) {
      final c = segmentModes.where((m) => normalizeTripTransportMode(m) == mode).length;
      if (c > bestCount) {
        bestCount = c;
        best = mode;
      }
    }
    return best;
  }
}

/// 聚合成图结果：可上图的城市 Pin + 无坐标城市 + 年度航线。
class TravelCityMarks {
  const TravelCityMarks({required this.pins, required this.unlocated, required this.routes});
  final List<TravelCityMark> pins;
  final List<TravelCityMark> unlocated;
  final List<TravelRoute> routes;

  List<TravelCityMark> get all => [...pins, ...unlocated];
}

double? _asDouble(Object? v) {
  if (v == null) return null;
  if (v is num) return v.isFinite ? v.toDouble() : null;
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final d = double.tryParse(s);
  return (d != null && d.isFinite) ? d : null;
}

/// 合法全球经纬度（放开海外足迹，不再用中国矩形过滤）。
bool _isValidLatLng(double lat, double lng) =>
    lat.isFinite && lng.isFinite && lat >= -90.0 && lat <= 90.0 && lng >= -180.0 && lng <= 180.0;

class _CityAcc {
  _CityAcc({
    required this.key,
    required this.name,
    required this.province,
    required this.lat,
    required this.lng,
    required this.located,
  });

  final String key;
  final String name;
  final String province;
  final double lat;
  final double lng;
  final bool located;
  final List<Map<String, dynamic>> trips = [];
  final List<String> photos = [];
  final List<String> visitTypes = [];
  final List<String> transportModes = [];
  int stayDays = 0;
  DateTime? firstDate;
  DateTime? latestDate;

  TravelCityMark toMark() => TravelCityMark(
        key: key,
        name: name,
        province: province,
        lat: lat,
        lng: lng,
        located: located,
        trips: List<Map<String, dynamic>>.unmodifiable(trips),
        photos: List<String>.unmodifiable(photos),
        visitCount: trips.length,
        stayDays: stayDays,
        visitTypes: List<String>.unmodifiable(visitTypes),
        transportModes: List<String>.unmodifiable(transportModes),
        firstDate: firstDate,
        latestDate: latestDate,
      );
}

class _RouteStop {
  const _RouteStop({required this.date, required this.key, required this.mode, required this.order});

  final DateTime date;
  final String key;
  final String mode;
  final int order;
}

/// 纯函数：把（已按视图 / 年份筛选过的）行程聚合成地图用的城市标记与年度航线。
///
/// 坐标保持 WGS-84 原始值（不再在这里转 GCJ-02），渲染层按底图决定是否纠偏。
TravelCityMarks buildTravelCityMarks({
  required List<Map<String, dynamic>> trips,
  required List<String> knownProvinceShortNames,
}) {
  final byKey = <String, _CityAcc>{};
  final order = <String>[];
  final locatedTripKey = <int, String>{};

  for (var i = 0; i < trips.length; i++) {
    final trip = trips[i];
    final prov = tripProvinceShort(trip, knownShortNames: knownProvinceShortNames);
    final rawCity = (trip['city_name'] ?? '').toString().trim();
    final label = rawCity.isNotEmpty ? rawCity : prov;
    if (label.isEmpty) continue;

    final LocatedCity? found = findChinaCity(label, preferProvince: prov.isEmpty ? null : prov);
    String name;
    String province;
    double lat;
    double lng;
    bool located;
    String key;

    final la = _asDouble(trip['lat']);
    final ln = _asDouble(trip['lng']);
    final hasTripGps = la != null && ln != null && _isValidLatLng(la, ln);

    if (found != null) {
      name = found.city.name;
      province = found.province.isNotEmpty ? found.province : prov;
      if (hasTripGps) {
        // 优先使用行程自带的真实 WGS-84 GPS 坐标，不强行覆盖成市政府中心点。
        lat = la;
        lng = ln;
      } else {
        // 内置中国城市表坐标多源自 GCJ-02（如高德/百度行政中心），统一反解为标准 WGS-84，
        // 避免在 OpenFreeMap 街道图偏移 500m 或在高德图层二次纠偏偏移 ~1km。
        final wgs = gcj02ToWgs84(found.city.lat, found.city.lng);
        lat = wgs.$1;
        lng = wgs.$2;
      }
      located = true;
      key = '$province|${cityStem(name)}';
    } else {
      name = label;
      province = prov;
      if (hasTripGps) {
        // 行程自带 GPS 也是 WGS-84（系统 LocationManager / 照片 EXIF）。
        lat = la;
        lng = ln;
        located = true;
        key = '$province|${cityStem(name)}|gps';
      } else {
        lat = 0;
        lng = 0;
        located = false;
        key = '?|$province|${cityStem(name)}';
      }
    }

    var acc = byKey[key];
    if (acc == null) {
      acc = _CityAcc(key: key, name: name, province: province, lat: lat, lng: lng, located: located);
      byKey[key] = acc;
      order.add(key);
    }
    acc.trips.add(trip);
    acc.stayDays += tripStayDays(trip);
    final vt = tripVisitTypeOf(trip);
    if (!acc.visitTypes.contains(vt)) acc.visitTypes.add(vt);
    final tm = tripTransportModeOf(trip);
    if (!acc.transportModes.contains(tm)) acc.transportModes.add(tm);
    final startDate = parseIsoDate((trip['start_date'] ?? '').toString());
    if (startDate != null) {
      if (acc.firstDate == null || startDate.isBefore(acc.firstDate!)) acc.firstDate = startDate;
      if (acc.latestDate == null || startDate.isAfter(acc.latestDate!)) acc.latestDate = startDate;
    }
    for (final photo in tripPhotoUrls(trip)) {
      if (!acc.photos.contains(photo)) acc.photos.add(photo);
    }
    if (located) locatedTripKey[i] = key;
  }

  final pins = <TravelCityMark>[];
  final unlocated = <TravelCityMark>[];
  for (final k in order) {
    final mark = byKey[k]!.toMark();
    if (mark.located) {
      pins.add(mark);
    } else {
      unlocated.add(mark);
    }
  }

  // 年度航线：只连可靠坐标的城市；某年只有一个城市（或都无坐标）不画线。
  // 每段记录后一个节点行程的交通方式，供自绘视图按交通方式区分线型。
  final byYear = <int, List<_RouteStop>>{};
  for (var i = 0; i < trips.length; i++) {
    final key = locatedTripKey[i];
    if (key == null) continue;
    final date = parseIsoDate((trips[i]['start_date'] ?? '').toString());
    final year = date?.year ?? 0;
    (byYear[year] ??= []).add(_RouteStop(
      date: date ?? DateTime(1900),
      key: key,
      mode: tripTransportModeOf(trips[i]),
      order: i,
    ));
  }
  final routes = <TravelRoute>[];
  final years = byYear.keys.toList()..sort();
  for (final year in years) {
    final entries = byYear[year]!..sort((a, b) {
      final byDate = a.date.compareTo(b.date);
      if (byDate != 0) return byDate;
      if (a.key != b.key) return a.key.compareTo(b.key);
      return a.order.compareTo(b.order);
    });
    final points = <LatLng>[];
    final keys = <String>[];
    final modes = <String>[];
    for (final e in entries) {
      if (keys.isNotEmpty && keys.last == e.key) {
        // 同城连续行程：不新增节点，也不改写进城那一段的交通方式。
        continue;
      }
      final m = byKey[e.key]!;
      final point = LatLng(m.lat, m.lng);
      if (points.isNotEmpty && points.last.latitude == point.latitude && points.last.longitude == point.longitude) {
        continue;
      }
      if (points.isNotEmpty) modes.add(e.mode);
      points.add(point);
      keys.add(e.key);
    }
    if (points.length >= 2) {
      routes.add(TravelRoute(
        year: year,
        points: List<LatLng>.unmodifiable(points),
        cityKeys: List<String>.unmodifiable(keys),
        segmentModes: List<String>.unmodifiable(modes),
      ));
    }
  }

  return TravelCityMarks(
    pins: List<TravelCityMark>.unmodifiable(pins),
    unlocated: List<TravelCityMark>.unmodifiable(unlocated),
    routes: List<TravelRoute>.unmodifiable(routes),
  );
}

// ---------------------------------------------------------------------------
// 年度配色 / 里程（足迹视图 · 街道图 · 高德航线共用）
// ---------------------------------------------------------------------------

/// 年度航线 / 城市光点配色（与 v1.8 航线调色板一致，按年份稳定取色）。
const List<Color> kTravelYearPalette = <Color>[
  Color(0xFFF97316),
  Color(0xFF0EA5E9),
  Color(0xFF10B981),
  Color(0xFF8B5CF6),
  Color(0xFFEC4899),
  Color(0xFFEAB308),
];

/// 年份 → 颜色（缺失年份 / year<=0 用中性灰）。
Color travelYearColor(int year) =>
    year <= 0 ? const Color(0xFF64748B) : kTravelYearPalette[year.abs() % kTravelYearPalette.length];

/// 城市最近一次出行的年份（无合法日期返回 0）。
int latestTripYear(TravelCityMark city) {
  var latest = 0;
  for (final t in city.trips) {
    final d = parseIsoDate((t['start_date'] ?? '').toString());
    if (d != null && d.year > latest) latest = d.year;
  }
  return latest;
}

// ---------------------------------------------------------------------------
// F1 省 → 市下钻（复用已聚合的城市标记）+ 数据来源 / 估算说明
// ---------------------------------------------------------------------------

/// 离线底图数据来源与授权口径（F1）：省界来自公开行政区划数据简化，仅作示意。
const String kTravelBasemapSourceNote = '底图：DataV.GeoAtlas 省级离线简化（免 Key，仅作示意）';

/// 城市落点坐标口径（F1）：内置城市表与行程 GPS 均为 WGS-84，高德底图渲染时单独转 GCJ-02。
const String kTravelCityCoordSourceNote = '落点：内置 WGS-84 城市表或行程 GPS；高德底图（GCJ-02）单独纠偏一次，不重复换算';

/// 里程 / 最远距离为估算值（F3）：按城市中心点球面距离累加，非实际路径里程。
const String kTravelMileageEstimateNote = '里程/最远为估算：按城市中心球面距离累加';

String _fmtDrillDate(DateTime? d) {
  if (d == null) return '日期待补';
  return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}

/// 省→市下钻的一行：直接复用 [TravelCityMark] 的次数 / 停留 / 类型 / 交通方式 / 最近到访，
/// 不重新计算，避免与地图、统计口径分叉。
class TravelCityDrillDetail {
  const TravelCityDrillDetail({required this.mark});

  final TravelCityMark mark;

  String get key => mark.key;
  String get name => mark.name;

  /// 最近一次到访（无合法日期为 null）。
  DateTime? get lastVisit => mark.latestDate ?? mark.firstDate;

  String get lastVisitText => '最近 ${_fmtDrillDate(lastVisit)}';

  String get visitTypesText => mark.visitTypes.isEmpty
      ? visitTypeLabel(kTripVisitTypeDefault)
      : mark.visitTypes.map(visitTypeLabel).join('、');

  String get transportText => mark.transportModes.isEmpty
      ? transportModeLabel(kTripTransportModeDefault)
      : mark.transportModes.map(transportModeLabel).join('、');

  /// 城市弹层 chip 主文案：`成都 · 2次 · 8天`（保留既有 `成都 · 2次` 前缀）。
  String get headline => '${mark.name} · ${mark.visitCount}次${mark.stayDays > 0 ? ' · ${mark.stayDays}天' : ''}';

  /// 次行详情：最近到访 · 出行类型 · 交通方式（未定位城市额外标注）。
  String get detailLine => '${lastVisitText} · ${visitTypesText} · ${transportText}${mark.located ? '' : ' · 待补坐标（暂不上图）'}';
}

/// 纯函数：某省下所有可见城市的下钻明细（含无坐标城市，与统计口径一致），
/// 按到访次数、停留天数、最近到访倒序、名称排序。
List<TravelCityDrillDetail> buildProvinceCityDetails(
  TravelCityMarks marks,
  String provinceShort,
) {
  final prov = provinceShort.trim();
  if (prov.isEmpty) return const <TravelCityDrillDetail>[];
  final out = <TravelCityDrillDetail>[
    for (final c in marks.all)
      if (c.province == prov) TravelCityDrillDetail(mark: c),
  ];
  out.sort((a, b) {
    final byCount = b.mark.visitCount.compareTo(a.mark.visitCount);
    if (byCount != 0) return byCount;
    final byStay = b.mark.stayDays.compareTo(a.mark.stayDays);
    if (byStay != 0) return byStay;
    final da = a.lastVisit, db = b.lastVisit;
    if (da != null && db != null) {
      final c = db.compareTo(da);
      if (c != 0) return c;
    } else if (da == null && db != null) {
      return 1;
    } else if (da != null && db == null) {
      return -1;
    }
    return a.name.compareTo(b.name);
  });
  return List<TravelCityDrillDetail>.unmodifiable(out);
}

/// 年度航线总里程（公里，haversine 累加相邻节点）。
double travelMileageKm(List<TravelRoute> routes) {
  var total = 0.0;
  for (final r in routes) {
    for (var i = 1; i < r.points.length; i++) {
      final a = r.points[i - 1];
      final b = r.points[i];
      total += haversineKm(a.latitude, a.longitude, b.latitude, b.longitude);
    }
  }
  return total;
}
