// 首页天气直连服务（Open-Meteo，无需 API Key）。
//
// 设计：
//  - 只依赖 dart:io / dart:convert，不新增三方包；
//  - 网络层与解析层分离：`parseOpenMeteoForecast` / `wmoLabel` / `wmoCategory`
//    都是纯函数，可在单测里离线验证；
//  - 结果在内存里缓存 10 分钟，避免每次切回首页都打网络；
//  - 任何失败都返回 null（由界面回退到简报里的天气文字或友好占位），不抛异常。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 天气图标类别（界面据此选 Material 图标）。
enum WeatherCategory { sun, partlyCloudy, cloudy, fog, rain, snow, thunder }

/// 首页展示用的结构化实况天气。
class WeatherNow {
  final String place;
  final String region;
  final int code;
  final String condition;
  final WeatherCategory category;
  final double tempC;
  final double? feelsLikeC;
  final int? humidity;
  final double? windKph;
  final String? windDir;
  final double? highC;
  final double? lowC;
  final bool isDay;
  final DateTime fetchedAt;

  const WeatherNow({
    required this.place,
    required this.region,
    required this.code,
    required this.condition,
    required this.category,
    required this.tempC,
    this.feelsLikeC,
    this.humidity,
    this.windKph,
    this.windDir,
    this.highC,
    this.lowC,
    this.isDay = true,
    required this.fetchedAt,
  });

  String get tempText => '${tempC.round()}°';

  String get placeLabel {
    final p = place.trim();
    final r = region.trim();
    if (p.isEmpty) return r;
    if (r.isEmpty || p == r) return p;
    return '$p · $r';
  }

  /// 温度区间文字，例如「10° / 16°」。
  String get rangeText {
    final hi = highC;
    final lo = lowC;
    if (hi == null || lo == null) return '';
    return '${hi.round()}° / ${lo.round()}°';
  }

  String get detailLine {
    final parts = <String>[];
    if (feelsLikeC != null) parts.add('体感 ${feelsLikeC!.round()}°');
    if (humidity != null) parts.add('湿度 ${humidity!}%');
    if (windKph != null) {
      final dir = (windDir ?? '').trim();
      parts.add('${dir.isEmpty ? '' : '$dir '}${windKph!.round()} km/h');
    }
    return parts.join(' · ');
  }

  String get updateText {
    final t = fetchedAt;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)} 更新';
  }
}

/// WMO 天气代码 → 中文描述（Open-Meteo 文档口径）。
String wmoLabel(int code) {
  switch (code) {
    case 0:
      return '晴';
    case 1:
      return '晴间少云';
    case 2:
      return '多云';
    case 3:
      return '阴';
    case 45:
    case 48:
      return '雾';
    case 51:
    case 53:
    case 55:
      return '毛毛雨';
    case 56:
    case 57:
      return '冻毛毛雨';
    case 61:
      return '小雨';
    case 63:
      return '中雨';
    case 65:
      return '大雨';
    case 66:
    case 67:
      return '冻雨';
    case 71:
      return '小雪';
    case 73:
      return '中雪';
    case 75:
      return '大雪';
    case 77:
      return '米雪';
    case 80:
      return '小阵雨';
    case 81:
      return '阵雨';
    case 82:
      return '强阵雨';
    case 85:
    case 86:
      return '阵雪';
    case 95:
      return '雷阵雨';
    case 96:
    case 99:
      return '雷阵雨伴冰雹';
    default:
      return '天气';
  }
}

/// WMO 天气代码 → 图标类别。
WeatherCategory wmoCategory(int code) {
  if (code == 0) return WeatherCategory.sun;
  if (code == 1 || code == 2) return WeatherCategory.partlyCloudy;
  if (code == 3) return WeatherCategory.cloudy;
  if (code == 45 || code == 48) return WeatherCategory.fog;
  if ((code >= 71 && code <= 77) || code == 85 || code == 86) {
    return WeatherCategory.snow;
  }
  if (code >= 95) return WeatherCategory.thunder;
  if (code >= 51) return WeatherCategory.rain;
  return WeatherCategory.cloudy;
}

double? _asDouble(dynamic v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v);
  return null;
}

int? _asInt(dynamic v) {
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v);
  return null;
}

String _windDirLabel(int? deg) {
  if (deg == null) return '';
  const names = ['北风', '东北风', '东风', '东南风', '南风', '西南风', '西风', '西北风'];
  final idx = (((deg % 360) / 45).round()) % 8;
  return names[idx];
}

/// 纯解析：Open-Meteo `/v1/forecast` 的 JSON map + 地点 → [WeatherNow]；异常返回 null。
WeatherNow? parseOpenMeteoForecast(
  Map<String, dynamic> json, {
  String place = '',
  String region = '',
  DateTime? now,
}) {
  try {
    final cur = json['current'];
    if (cur is! Map) return null;
    final temp = _asDouble(cur['temperature_2m']);
    if (temp == null) return null;
    final code = _asInt(cur['weather_code']) ?? 0;
    final isDay = _asInt(cur['is_day']) != 0;
    double? high;
    double? low;
    final daily = json['daily'];
    if (daily is Map) {
      final hi = daily['temperature_2m_max'];
      final lo = daily['temperature_2m_min'];
      if (hi is List && hi.isNotEmpty) high = _asDouble(hi.first);
      if (lo is List && lo.isNotEmpty) low = _asDouble(lo.first);
    }
    return WeatherNow(
      place: place,
      region: region,
      code: code,
      condition: wmoLabel(code),
      category: wmoCategory(code),
      tempC: temp,
      feelsLikeC: _asDouble(cur['apparent_temperature']),
      humidity: _asInt(cur['relative_humidity_2m']),
      windKph: _asDouble(cur['wind_speed_10m']),
      windDir: _windDirLabel(_asInt(cur['wind_direction_10m'])),
      highC: high,
      lowC: low,
      isDay: isDay,
      fetchedAt: now ?? DateTime.now(),
    );
  } catch (_) {
    return null;
  }
}

class WeatherService {
  WeatherService._();

  static final WeatherService instance = WeatherService._();

  static const Duration cacheTtl = Duration(minutes: 10);
  static const Duration _timeout = Duration(seconds: 6);

  final Map<String, WeatherNow> _cache = {};
  final Map<String, DateTime> _cacheAt = {};
  final Map<String, Future<WeatherNow?>> _inflight = {};

  WeatherNow? cachedFor(String key) {
    final v = _cache[key];
    final at = _cacheAt[key];
    if (v == null || at == null) return null;
    if (DateTime.now().difference(at) > cacheTtl) return null;
    return v;
  }

  /// 供测试或「强制刷新」清理缓存。
  void clearCache() {
    _cache.clear();
    _cacheAt.clear();
    _inflight.clear();
  }

  /// 坐标是否可用于直接查询天气（非 NaN/无穷、在经纬度合法范围内）。
  static bool isValidGeo(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    if (!lat.isFinite || !lng.isFinite) return false;
    return lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180;
  }

  /// 统一的天气缓存 key（home_view 的 `_regionKey` 也用这个函数，才能命中 `cachedFor`）。
  /// - 有合法坐标：`gps:<lat 3位小数>,<lng 3位小数>|<label>|<region>`，与同名城市的 geocode 缓存隔离；
  /// - 无坐标：沿用旧的 `<query>|<label>|<region>`，旧调用与旧缓存完全兼容。
  static String cacheKeyFor({
    required String query,
    required String label,
    String region = '',
    double? lat,
    double? lng,
  }) {
    if (isValidGeo(lat, lng)) {
      return 'gps:${lat!.toStringAsFixed(3)},${lng!.toStringAsFixed(3)}|$label|$region';
    }
    return '$query|$label|$region';
  }

  /// 按地点查询实况天气；失败返回 null，不抛异常。
  /// [query] 用拼音/英文城市名（如 Chengdu），[label]/[region] 用于界面展示。
  /// [lat]/[lng] 是「使用当前定位」拿到的真实坐标：两者都合法时跳过 geocode，直接按坐标请求 Open-Meteo；
  /// 坐标不完整或越界时按旧逻辑用 [query] 做城市名解析。
  Future<WeatherNow?> fetch({
    required String query,
    required String label,
    String region = '',
    bool force = false,
    double? lat,
    double? lng,
  }) {
    final key = cacheKeyFor(
      query: query,
      label: label,
      region: region,
      lat: lat,
      lng: lng,
    );
    final hasGeo = isValidGeo(lat, lng);
    if (!force) {
      final cached = cachedFor(key);
      if (cached != null) return Future.value(cached);
      final running = _inflight[key];
      if (running != null) return running;
    }
    final future = _fetchRemote(
      query: query,
      label: label,
      region: region,
      lat: hasGeo ? lat : null,
      lng: hasGeo ? lng : null,
    )
        .then((w) {
      if (w != null) {
        _cache[key] = w;
        _cacheAt[key] = DateTime.now();
      }
      return w;
    }).whenComplete(() {
      _inflight.remove(key);
    });
    _inflight[key] = future;
    return future;
  }

  Future<WeatherNow?> _fetchRemote({
    required String query,
    required String label,
    required String region,
    double? lat,
    double? lng,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final bool useGps = isValidGeo(lat, lng);
      final double resolvedLat;
      final double resolvedLon;
      final String placeName;
      final String resolvedRegion;
      if (useGps) {
        // 真实定位坐标：不再 geocode（地名已由 Android 反向地理编码得到），直接把坐标发给 Open-Meteo。
        resolvedLat = lat!;
        resolvedLon = lng!;
        final trimmedLabel = label.trim();
        placeName = trimmedLabel.isEmpty ? '当前位置' : trimmedLabel;
        resolvedRegion = region.trim();
      } else {
        final geo = await _getJson(
          client,
          Uri.https('geocoding-api.open-meteo.com', '/v1/search', {
            'name': query,
            'count': '1',
            'language': 'zh',
            'format': 'json',
          }),
        );
        final results = geo?['results'];
        if (results is! List || results.isEmpty) return null;
        final first = results.first;
        if (first is! Map) return null;
        final geoLat = _asDouble(first['latitude']);
        final geoLon = _asDouble(first['longitude']);
        if (geoLat == null || geoLon == null) return null;
        resolvedLat = geoLat;
        resolvedLon = geoLon;
        placeName = (first['name'] ?? label).toString();
        final admin1 = (first['admin1'] ?? region).toString();
        resolvedRegion = region.isNotEmpty ? region : admin1;
      }
      final forecast = await _getJson(
        client,
        Uri.https('api.open-meteo.com', '/v1/forecast', {
          'latitude': resolvedLat.toStringAsFixed(4),
          'longitude': resolvedLon.toStringAsFixed(4),
          'current':
              'temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,wind_speed_10m,wind_direction_10m',
          'daily': 'weather_code,temperature_2m_max,temperature_2m_min',
          'timezone': 'auto',
          'forecast_days': '1',
          'wind_speed_unit': 'kmh',
        }),
      );
      if (forecast == null) return null;
      return parseOpenMeteoForecast(
        forecast,
        place: placeName,
        region: resolvedRegion,
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static final Map<String, ({double lat, double lon})?> _geocodeCache = {};

  /// 城市名 → 经纬度（Open-Meteo geocoding，匿名免密钥）；失败返回 null，不抛异常。
  Future<({double lat, double lon})?> geocode(String name) async {
    final q = name.trim();
    if (q.isEmpty) return null;
    if (_geocodeCache.containsKey(q)) return _geocodeCache[q];
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final geo = await _getJson(
        client,
        Uri.https('geocoding-api.open-meteo.com', '/v1/search', {
          'name': q,
          'count': '1',
          'language': 'zh',
          'format': 'json',
        }),
      );
      final results = geo?['results'];
      if (results is! List || results.isEmpty) return null;
      final first = results.first;
      if (first is! Map) return null;
      final lat = _asDouble(first['latitude']);
      final lon = _asDouble(first['longitude']);
      if (lat == null || lon == null) return null;
      final hit = (lat: lat, lon: lon);
      _geocodeCache[q] = hit;
      return hit;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> _getJson(HttpClient client, Uri uri) async {
    final req = await client.getUrl(uri).timeout(_timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final resp = await req.close().timeout(_timeout);
    if (resp.statusCode != 200) {
      await resp.drain<void>();
      return null;
    }
    final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
    return null;
  }
}
