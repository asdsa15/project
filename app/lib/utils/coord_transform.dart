// WGS-84 ↔ GCJ-02 坐标纠偏（高德等国内底图使用 GCJ-02）。
// 纯数学实现，无任何依赖；境外坐标原样返回。

import 'dart:math';

const double _a = 6378245.0;
const double _ee = 0.00669342162296594323;

/// 粗略判断是否位于中国大陆范围内（仅用于决定是否做偏移纠偏，不用于过滤足迹）。
bool isInChinaBounds(double lat, double lng) =>
    lng >= 72.004 && lng <= 137.8347 && lat >= 0.8293 && lat <= 55.8271;

double _transformLat(double x, double y) {
  var ret = -100.0 +
      2.0 * x +
      3.0 * y +
      0.2 * y * y +
      0.1 * x * y +
      0.2 * sqrt(x.abs());
  ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
  ret += (20.0 * sin(y * pi) + 40.0 * sin(y / 3.0 * pi)) * 2.0 / 3.0;
  ret += (160.0 * sin(y / 12.0 * pi) + 320 * sin(y * pi / 30.0)) * 2.0 / 3.0;
  return ret;
}

double _transformLng(double x, double y) {
  var ret = 300.0 +
      x +
      2.0 * y +
      0.1 * x * x +
      0.1 * x * y +
      0.1 * sqrt(x.abs());
  ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
  ret += (20.0 * sin(x * pi) + 40.0 * sin(x / 3.0 * pi)) * 2.0 / 3.0;
  ret += (150.0 * sin(x / 12.0 * pi) + 300.0 * sin(x / 30.0 * pi)) * 2.0 / 3.0;
  return ret;
}

/// WGS-84 → GCJ-02：中国境内坐标做火星坐标纠偏，境外原样返回。
(double, double) wgs84ToGcj02(double lat, double lng) {
  if (!lat.isFinite || !lng.isFinite || !isInChinaBounds(lat, lng)) {
    return (lat, lng);
  }
  var dLat = _transformLat(lng - 105.0, lat - 35.0);
  var dLng = _transformLng(lng - 105.0, lat - 35.0);
  final radLat = lat / 180.0 * pi;
  var magic = sin(radLat);
  magic = 1 - _ee * magic * magic;
  final sqrtMagic = sqrt(magic);
  dLat = (dLat * 180.0) / ((_a * (1 - _ee)) / (magic * sqrtMagic) * pi);
  dLng = (dLng * 180.0) / (_a / sqrtMagic * cos(radLat) * pi);
  return (lat + dLat, lng + dLng);
}

/// GCJ-02 → WGS-84：一次近似反解（米级误差，够用于展示与测试）。
(double, double) gcj02ToWgs84(double lat, double lng) {
  if (!lat.isFinite || !lng.isFinite || !isInChinaBounds(lat, lng)) {
    return (lat, lng);
  }
  final g = wgs84ToGcj02(lat, lng);
  return (lat * 2 - g.$1, lng * 2 - g.$2);
}
