// 中国离线底图的几何与投影纯逻辑（1.4.6 足迹地图）。
// 底图来自 DataV.GeoAtlas 100000_full 的离线简化（assets/china_provinces.json），
// 不依赖任何地图 API Key；地图组件与「地图选点」共用这里的投影/命中算法，方便单测。

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';

/// 底图中的一个省级单位。坐标均为经纬度（经度→dx，纬度→dy）。
class ChinaProvince {
  final String fullName;
  final String shortName;

  /// 行政中心（省会），用于旧数据缺坐标时的城市打点兜底。
  final Offset centerLonLat;

  /// 视觉中心（centroid），用于省名标注。
  final Offset labelLonLat;

  /// 多边形 → 环 → 点（第一环为外环，其余为洞）。
  final List<List<List<Offset>>> polys;

  const ChinaProvince({
    required this.fullName,
    required this.shortName,
    required this.centerLonLat,
    required this.labelLonLat,
    required this.polys,
  });
}

class ChinaGeoData {
  final List<ChinaProvince> provinces;

  /// 九段线（以细长多边形表示）。
  final List<List<Offset>> nineDash;

  /// 南海诸岛（海南的远海岛礁环）。
  final List<List<Offset>> southIslands;

  const ChinaGeoData({
    required this.provinces,
    required this.nineDash,
    required this.southIslands,
  });

  List<String> get shortNames =>
      provinces.map((p) => p.shortName).toList(growable: false);

  ChinaProvince? byShortName(String shortName) {
    for (final p in provinces) {
      if (p.shortName == shortName) return p;
    }
    return null;
  }
}

// 主图投影：保留经纬度比例（按 35°N 处经度余弦 0.82 收缩），居中留白。
const double kChinaMapMinLon = 73.2;
const double kChinaMapMaxLon = 135.5;
const double kChinaMapMinLat = 17.55;
const double kChinaMapMaxLat = 53.9;
const double kChinaMapLonK = 0.82;

/// 底图在当前画布尺寸下的内容矩形（等比适配 + 居中留白）。
Rect chinaMapContentRect(Size size, {double pad = 4}) {
  final w = math.max(1.0, size.width - pad * 2);
  final h = math.max(1.0, size.height - pad * 2);
  final k = math.min(
    w / ((kChinaMapMaxLon - kChinaMapMinLon) * kChinaMapLonK),
    h / (kChinaMapMaxLat - kChinaMapMinLat),
  );
  final mapW = (kChinaMapMaxLon - kChinaMapMinLon) * kChinaMapLonK * k;
  final mapH = (kChinaMapMaxLat - kChinaMapMinLat) * k;
  final left = (size.width - mapW) / 2;
  final top = (size.height - mapH) / 2;
  return Rect.fromLTWH(left, top, mapW, mapH);
}

/// 经纬度（Offset(lon, lat)，单位：度）→ 画布像素坐标。保持与旧版底图一致的映射，
/// 这样历史测试里的点击坐标在 scale=1 时仍然命中同一个省。
Offset projectLonLat(Offset lonLat, Size size, {double pad = 4}) {
  final w = math.max(1.0, size.width - pad * 2);
  final h = math.max(1.0, size.height - pad * 2);
  final k = math.min(
    w / ((kChinaMapMaxLon - kChinaMapMinLon) * kChinaMapLonK),
    h / (kChinaMapMaxLat - kChinaMapMinLat),
  );
  final mapW = (kChinaMapMaxLon - kChinaMapMinLon) * kChinaMapLonK * k;
  final mapH = (kChinaMapMaxLat - kChinaMapMinLat) * k;
  final left = (size.width - mapW) / 2;
  final top = (size.height - mapH) / 2;
  return Offset(
    left + (lonLat.dx - kChinaMapMinLon) * kChinaMapLonK * k,
    top + (kChinaMapMaxLat - lonLat.dy) * k,
  );
}

/// [projectLonLat] 的逆变换：画布像素坐标 → Offset(lon, lat)。
/// 结果会夹在主图经纬度范围内，避免拖出底图后得到离谱坐标。
Offset unprojectPoint(Offset point, Size size, {double pad = 4}) {
  final rect = chinaMapContentRect(size, pad: pad);
  final fx = rect.width <= 0 ? 0.0 : (point.dx - rect.left) / rect.width;
  final fy = rect.height <= 0 ? 0.0 : (point.dy - rect.top) / rect.height;
  final lon = kChinaMapMinLon + fx.clamp(0.0, 1.0) * (kChinaMapMaxLon - kChinaMapMinLon);
  final lat = kChinaMapMaxLat - fy.clamp(0.0, 1.0) * (kChinaMapMaxLat - kChinaMapMinLat);
  return Offset(lon, lat);
}

/// 射线法判断点是否在多边形内。
bool pointInRing(Offset p, List<Offset> ring) {
  var inside = false;
  for (int i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    final xi = ring[i].dx, yi = ring[i].dy;
    final xj = ring[j].dx, yj = ring[j].dy;
    final denom = (yj - yi) == 0 ? 1e-9 : (yj - yi);
    final intersect = ((yi > p.dy) != (yj > p.dy)) &&
        (p.dx < (xj - xi) * (p.dy - yi) / denom + xi);
    if (intersect) inside = !inside;
  }
  return inside;
}

/// 省份命中测试：[localPos] 为底图基础坐标系（scale=1 投影）下的像素点。
/// 先判外环多边形；未命中时按省名标注点最近距离（24px）兜底，方便点中小省/港澳。
ChinaProvince? hitTestProvince(
  ChinaGeoData data,
  Offset localPos,
  Size size, {
  double labelTolerance = 24.0,
}) {
  for (final prov in data.provinces) {
    for (final poly in prov.polys) {
      if (poly.isEmpty) continue;
      final outer = [for (final pt in poly.first) projectLonLat(pt, size)];
      if (pointInRing(localPos, outer)) return prov;
    }
  }
  ChinaProvince? nearest;
  double best = labelTolerance;
  for (final prov in data.provinces) {
    final d = (projectLonLat(prov.labelLonLat, size) - localPos).distance;
    if (d < best) {
      best = d;
      nearest = prov;
    }
  }
  return nearest;
}

/// 点 [lonLat] 所在的省份（用于「地图选点」补全省份），找不到返回 null。
ChinaProvince? provinceAtLonLat(ChinaGeoData data, Offset lonLat) {
  for (final prov in data.provinces) {
    for (final poly in prov.polys) {
      if (poly.isEmpty) continue;
      if (pointInRing(lonLat, poly.first)) return prov;
    }
  }
  // 离岛/边境点：按最近标注点兜底（经度差按 0.82 收缩）
  ChinaProvince? nearest;
  double best = 4.0;
  for (final prov in data.provinces) {
    final dx = (prov.labelLonLat.dx - lonLat.dx) * kChinaMapLonK;
    final dy = prov.labelLonLat.dy - lonLat.dy;
    final d = math.sqrt(dx * dx + dy * dy);
    if (d < best) {
      best = d;
      nearest = prov;
    }
  }
  return nearest;
}

/// 解析底图 JSON（资产或测试内联数据）。
ChinaGeoData parseChinaGeoData(Map<String, dynamic> root) {
  Offset readPoint(dynamic p) {
    final list = p as List<dynamic>;
    return Offset((list[0] as num).toDouble(), (list[1] as num).toDouble());
  }

  final provinces = <ChinaProvince>[];
  final south = <List<Offset>>[];
  for (final item in (root['provinces'] as List<dynamic>? ?? const [])) {
    final m = item as Map<String, dynamic>;
    final polys = <List<List<Offset>>>[];
    for (final polyRaw in (m['polys'] as List<dynamic>? ?? const [])) {
      final rings = <List<Offset>>[];
      for (final ringRaw in (polyRaw as List<dynamic>)) {
        final pts = <Offset>[];
        for (final pt in (ringRaw as List<dynamic>)) {
          pts.add(readPoint(pt));
        }
        if (pts.length >= 3) rings.add(pts);
      }
      if (rings.isEmpty) continue;
      // 远海岛礁（整组纬度都低于主图范围）归入「南海诸岛」插图，避免主图比例失衡。
      final outer = rings.first;
      final isFarIsland = outer.every((p) => p.dy < 17.55);
      if (isFarIsland) {
        south.add(outer);
      } else {
        polys.add(rings);
      }
    }
    provinces.add(ChinaProvince(
      fullName: (m['name'] ?? '').toString(),
      shortName: (m['short'] ?? '').toString(),
      centerLonLat: readPoint(m['center'] ?? const [105, 35]),
      labelLonLat: readPoint(m['label'] ?? m['center'] ?? const [105, 35]),
      polys: polys,
    ));
  }
  final nineDash = <List<Offset>>[];
  for (final dashRaw in (root['nineDash'] as List<dynamic>? ?? const [])) {
    nineDash.add([for (final pt in (dashRaw as List<dynamic>)) readPoint(pt)]);
  }
  return ChinaGeoData(
    provinces: provinces,
    nineDash: nineDash,
    southIslands: south,
  );
}

ChinaGeoData? _geoCache;
Future<ChinaGeoData>? _geoLoading;

/// 加载并缓存离线底图；读取失败时降级为空底图（不抛异常）。
Future<ChinaGeoData> loadChinaGeoData() {
  final cached = _geoCache;
  if (cached != null) return Future.value(cached);
  return _geoLoading ??= rootBundle
      .loadString('assets/china_provinces.json')
      .then((raw) {
        final data = parseChinaGeoData(jsonDecode(raw) as Map<String, dynamic>);
        _geoCache = data;
        return data;
      })
      .catchError((Object e) {
        _geoLoading = null;
        return const ChinaGeoData(provinces: [], nineDash: [], southIslands: []);
      });
}
