// 首页天气服务（v1.6：优先读服务端缓存 `/api/weather`，失败降级旧的 Open-Meteo 直连）。
//
// 设计：
//  - 不新增三方包（只用已依赖的 dart:io / dart:convert / shared_preferences）；
//  - 网络层与解析层分离：`parseOpenMeteoForecast` / `parseServerWeatherResponse` /
//    `wmoLabel` / `wmoCategory` / `categoryFromWeatherDesc` 都是纯函数，可在单测里离线验证；
//  - 服务端 `/api/weather`：按城市 key 的 TTL 缓存 + stale 标记（上游失败时返回旧缓存），
//    客户端只发 `X-API-Key`（与其它 API 相同的访问密钥），不把密钥写进 URL、日志或错误文案；
//  - 服务端不可用/未连接/返回空时，自动降级为旧直连逻辑（Open-Meteo geocode + forecast）；
//  - 结果在内存里缓存 10 分钟，避免每次切回首页都打网络；
//  - 任何失败都返回 null（由界面回退到简报里的天气文字或友好占位），不抛异常。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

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

  /// 降水概率（%，0–100）；上游未提供时为 null。
  final int? precipChance;

  /// 空气质量：上游可能给 AQI 数值（如 62）或中文等级（如「良」），统一存为展示文本；
  /// 界面用 [airQualityLabel] 转成中文文案，永远不会直出英文。
  final String? airQuality;

  final bool isDay;
  final DateTime fetchedAt;

  /// 服务端标记：天气数据可能已过时（上游失败时回退的旧缓存）。
  final bool stale;

  /// 数据来源（如 `open-meteo` / `wttr.in`）；旧直连路径为 null。
  final String? source;

  /// 是否来自 LifeOS 服务端 `/api/weather` 缓存（含 stale 旧缓存）。
  final bool fromServerCache;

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
    this.precipChance,
    this.airQuality,
    this.isDay = true,
    required this.fetchedAt,
    this.stale = false,
    this.source,
    this.fromServerCache = false,
  });

  /// 兼容旧字段的可选复制（v1.9 新增 precipChance / airQuality 等）。
  WeatherNow copyWith({
    String? place,
    String? region,
    int? code,
    String? condition,
    WeatherCategory? category,
    double? tempC,
    double? feelsLikeC,
    int? humidity,
    double? windKph,
    String? windDir,
    double? highC,
    double? lowC,
    int? precipChance,
    String? airQuality,
    bool? isDay,
    DateTime? fetchedAt,
    bool? stale,
    String? source,
    bool? fromServerCache,
  }) {
    return WeatherNow(
      place: place ?? this.place,
      region: region ?? this.region,
      code: code ?? this.code,
      condition: condition ?? this.condition,
      category: category ?? this.category,
      tempC: tempC ?? this.tempC,
      feelsLikeC: feelsLikeC ?? this.feelsLikeC,
      humidity: humidity ?? this.humidity,
      windKph: windKph ?? this.windKph,
      windDir: windDir ?? this.windDir,
      highC: highC ?? this.highC,
      lowC: lowC ?? this.lowC,
      precipChance: precipChance ?? this.precipChance,
      airQuality: airQuality ?? this.airQuality,
      isDay: isDay ?? this.isDay,
      fetchedAt: fetchedAt ?? this.fetchedAt,
      stale: stale ?? this.stale,
      source: source ?? this.source,
      fromServerCache: fromServerCache ?? this.fromServerCache,
    );
  }

  String get tempText => '${tempC.round()}°';

  /// 空气质量中文文案（如「空气 良」）；无数据或空串返回空串。
  String get airQualityLabel {
    final raw = (airQuality ?? '').trim();
    if (raw.isEmpty) return '';
    final n = int.tryParse(raw.replaceAll(RegExp(r'[^0-9]'), ''));
    if (n != null && RegExp(r'^[0-9]+$').hasMatch(raw)) {
      final level = n <= 50
          ? '优'
          : n <= 100
              ? '良'
              : n <= 150
                  ? '轻度污染'
                  : n <= 200
                      ? '中度污染'
                      : n <= 300
                          ? '重度污染'
                          : '严重污染';
      return '空气 $level';
    }
    // 已经是中文等级（含「空气」前缀则原样返回）；英文兜底不直出。
    if (RegExp(r'[\u4e00-\u9fff]').hasMatch(raw)) {
      return raw.startsWith('空气') ? raw : '空气 $raw';
    }
    return '空气 良';
  }

  /// 降水概率文案（如「降水 30%」）；无数据返回空串。
  String get precipText {
    final p = precipChance;
    if (p == null) return '';
    final clamped = p.clamp(0, 100);
    return '降水 $clamped%';
  }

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

  /// 给界面用的数据新鲜度说明：stale 时必须明示「可能已过时」。
  String get freshnessNote {
    if (!fromServerCache) return updateText;
    if (stale) return '$updateText · 可能已过时（旧缓存）';
    return '$updateText · 服务端缓存';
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
  if (v is String) return int.tryParse(v.trim());
  return null;
}

int? _asPercent(dynamic v) {
  if (v == null) return null;
  if (v is num) {
    if (!v.isFinite) return null;
    return v.round().clamp(0, 100);
  }
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final n = double.tryParse(s.replaceAll(RegExp(r'[^0-9.]'), ''));
  if (n == null || !n.isFinite) return null;
  return n.round().clamp(0, 100);
}

String _windDirLabel(int? deg) {
  if (deg == null) return '';
  const names = ['北风', '东北风', '东风', '东南风', '南风', '西南风', '西风', '西北风'];
  final idx = (((deg % 360) / 45).round()) % 8;
  return names[idx];
}

/// 纯函数：中文/英文天气描述 → 图标类别（服务端缓存只返回描述文本，没有 WMO code）。
WeatherCategory categoryFromWeatherDesc(String desc) {
  final s = desc.trim().toLowerCase();
  if (s.isEmpty) return WeatherCategory.partlyCloudy;
  if (s.contains('雷') || s.contains('thunder')) return WeatherCategory.thunder;
  if (s.contains('雪') || s.contains('冰雹') || s.contains('snow') || s.contains('sleet') || s.contains('hail')) {
    return WeatherCategory.snow;
  }
  if (s.contains('雨') || s.contains('rain') || s.contains('drizzle') || s.contains('shower')) {
    return WeatherCategory.rain;
  }
  if (s.contains('雾') || s.contains('霾') || s.contains('fog') || s.contains('mist') || s.contains('haze')) {
    return WeatherCategory.fog;
  }
  if (s.contains('阴') || s.contains('overcast')) return WeatherCategory.cloudy;
  if (s.contains('晴') || s.contains('clear') || s.contains('sun')) {
    if (s.contains('云') || s.contains('少云') || s.contains('cloud')) return WeatherCategory.partlyCloudy;
    return WeatherCategory.sun;
  }
  if (s.contains('云') || s.contains('cloud')) return WeatherCategory.partlyCloudy;
  return WeatherCategory.partlyCloudy;
}

/// 纯函数：把任意上游天气描述规范成 100% 中文。
///
/// - 含中文的描述直接返回（去掉首尾空白；混合描述保留中文原文）；
/// - 英文（wttr.in / Open-Meteo 等）按关键词映射到中文：smoky haze→烟霾、haze→霾、
///   mist→薄雾、fog→雾、overcast→阴、sunny/clear→晴、partly cloudy→多云、cloudy→多云、
///   light rain/drizzle→小雨/毛毛雨、moderate/heavy rain→中雨/大雨、rain shower→阵雨、
///   thunderstorm→雷暴、snow variants→小雪/中雪/大雪、sleet→雨夹雪 等；
/// - 含 ASCII 字母但无法识别的英文一律兜底为「多云」，绝不让英文直出界面。
String zhWeatherLabel(String desc) {
  final raw = desc.trim();
  if (raw.isEmpty) return '天气';
  if (RegExp(r'[\u4e00-\u9fff]').hasMatch(raw)) return raw;
  final s = raw
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z]+'), ' ')
      .trim();
  if (s.isEmpty) return '天气';
  bool has(List<String> keys) => keys.any(s.contains);

  // 1) 雷暴 / 冰雹 / 雨夹雪 / 冻雨等特殊天气优先。
  if (has(const ['thunder', 'lightning', 'storm'])) {
    return s.contains('snow') ? '雷阵雪' : '雷暴';
  }
  if (s.contains('hail')) return '冰雹';
  if (s.contains('sleet')) return '雨夹雪';
  if (s.contains('freezing rain') || s.contains('freezing drizzle')) return '冻雨';
  if (s.contains('ice pellet') || s.contains('ice crystal')) return '冰粒';

  // 2) 雪。
  if (s.contains('snow') || s.contains('flurr')) {
    if (s.contains('blizzard')) return '暴雪';
    if (s.contains('heavy')) return '大雪';
    if (s.contains('moderate') || s.contains('medium')) return '中雪';
    return '小雪';
  }

  // 3) 雨。
  if (s.contains('drizzle')) {
    return s.contains('light') || s.length <= 7 ? '毛毛雨' : '毛毛雨';
  }
  if (s.contains('torrential') || s.contains('downpour') || s.contains('monsoon')) {
    return '暴雨';
  }
  if (s.contains('shower')) {
    if (s.contains('heavy') || s.contains('violent')) return '强阵雨';
    return '阵雨';
  }
  if (s.contains('rain') || s.contains('rainfall') || s.contains('precip')) {
    if (s.contains('heavy') || s.contains('strong') || s.contains('torrential')) {
      return '大雨';
    }
    if (s.contains('moderate')) return '中雨';
    if (s.contains('light') || s.contains('patchy') || s.contains('possible') ||
        s.contains('isolated') || s.contains('scattered')) {
      return '小雨';
    }
    return '雨';
  }

  // 4) 雾 / 霾 / 沙尘。
  if (s.contains('smoky haze') || s.contains('smoke') || s.contains('smog')) {
    return '烟霾';
  }
  if (s.contains('haze') || s.contains('hazy')) return '霾';
  if (s.contains('mist') || s.contains('misty')) return '薄雾';
  if (s.contains('fog') || s.contains('foggy')) return '雾';
  if (s.contains('sand') || s.contains('dust')) return '浮尘';

  // 5) 云 / 晴。
  if (s.contains('overcast')) return '阴';
  if (s.contains('partly') || s.contains('mostly cloudy') ||
      s.contains('broken cloud') || s.contains('scattered cloud')) {
    return '多云';
  }
  if (s.contains('cloud') || s.contains('cloudy')) return '多云';
  if (s.contains('sunny') || s.contains('clear') || s.contains('sun') ||
      s.contains('fair')) {
    if (s.contains('partly')) return '多云';
    return '晴';
  }
  if (s.contains('cold') || s.contains('hot') || s.contains('warm')) return '多云';

  // 含英文但无法识别：统一中文兜底，不直出英文。
  if (RegExp(r'[a-zA-Z]').hasMatch(raw)) return '多云';
  return '天气';
}

/// 纯解析：LifeOS 服务端 `GET /api/weather` 的响应 → [WeatherNow]。
/// 响应形状：`{ok, weather: {city, tempC, feelsLikeC, desc, humidity, windKmph, ...}, stale, cached, ...}`；
/// `weather` 缺失或温度非法时返回 null（由调用方降级旧直连逻辑）。不读取/不记录任何密钥。
WeatherNow? parseServerWeatherResponse(
  dynamic json, {
  String place = '',
  String region = '',
  DateTime? now,
}) {
  try {
    if (json is! Map) return null;
    final raw = json['weather'];
    if (raw is! Map) return null;
    final temp = _asDouble(raw['tempC']);
    if (temp == null || !temp.isFinite) return null;
    final descRaw = raw['desc'];
    final desc = descRaw == null ? '' : descRaw.toString().trim();
    final sourceRaw = raw['source'];
    final source = sourceRaw is String && sourceRaw.trim().isNotEmpty ? sourceRaw.trim() : null;
    final cityRaw = raw['city'];
    final city = cityRaw is String && cityRaw.trim().isNotEmpty ? cityRaw.trim() : place;
    final wind = _asDouble(raw['windKmph']);
    // 服务端（wttr 降级）可能返回英文 desc：统一映射成中文，绝不直出英文。
    final condition = desc.isEmpty ? '天气' : zhWeatherLabel(desc);
    final high = _asDouble(raw['highC'] ?? raw['tempMaxC'] ?? raw['high'] ?? raw['high_c']);
    final low = _asDouble(raw['lowC'] ?? raw['tempMinC'] ?? raw['low'] ?? raw['low_c']);
    final precipRaw = raw['precipChance'] ??
        raw['precip_chance'] ??
        raw['rainChance'] ??
        raw['precipitation_probability'] ??
        raw['precip'];
    final aqRaw = raw['airQuality'] ?? raw['air_quality'] ?? raw['aqi'];
    final String? airQuality;
    if (aqRaw == null) {
      airQuality = null;
    } else if (aqRaw is num) {
      airQuality = aqRaw.round().toString();
    } else {
      final t = aqRaw.toString().trim();
      airQuality = t.isEmpty ? null : t;
    }
    return WeatherNow(
      place: city,
      region: region,
      code: 0,
      condition: condition,
      category: categoryFromWeatherDesc(condition),
      tempC: temp,
      feelsLikeC: _asDouble(raw['feelsLikeC'] ?? raw['feels_like'] ?? raw['apparent_temperature']),
      humidity: _asInt(raw['humidity']),
      windKph: wind != null && wind.isFinite ? wind : null,
      windDir: null,
      highC: high != null && high.isFinite ? high : null,
      lowC: low != null && low.isFinite ? low : null,
      precipChance: _asPercent(precipRaw),
      airQuality: airQuality,
      isDay: true,
      fetchedAt: now ?? DateTime.now(),
      stale: json['stale'] == true,
      source: source,
      fromServerCache: true,
    );
  } catch (_) {
    return null;
  }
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
    int? precip;
    final daily = json['daily'];
    if (daily is Map) {
      final hi = daily['temperature_2m_max'];
      final lo = daily['temperature_2m_min'];
      if (hi is List && hi.isNotEmpty) high = _asDouble(hi.first);
      if (lo is List && lo.isNotEmpty) low = _asDouble(lo.first);
      final pp = daily['precipitation_probability_max'];
      if (pp is List && pp.isNotEmpty) precip = _asPercent(pp.first);
    }
    precip ??= _asPercent(cur['precipitation_probability']);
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
      precipChance: precip,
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

  /// 测试钩子：替换服务器配置读取（默认从 SharedPreferences 读 `server_url` / `api_key`）。
  static Future<({String baseUrl, String apiKey})?> Function()? debugConfigLoader;

  /// 测试钩子：替换 `/api/weather` 的 HTTP 请求（入参含请求头；返回已解码 JSON 或 null）。
  static Future<Map<String, dynamic>?> Function(Uri uri, Map<String, String> headers)? debugServerJson;

  /// 测试钩子：替换服务端失败后的旧直连逻辑。
  static Future<WeatherNow?> Function({
    required String query,
    required String label,
    required String region,
    double? lat,
    double? lng,
  })? debugDirectFetcher;

  /// 测试用：清除所有可注入钩子。
  static void resetDebugHooks() {
    debugConfigLoader = null;
    debugServerJson = null;
    debugDirectFetcher = null;
  }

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
    final future = _fetchPreferred(
      force: force,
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

  /// 先读服务端缓存（`GET /api/weather`），失败或空结果时降级旧的直连逻辑。
  Future<WeatherNow?> _fetchPreferred({
    required bool force,
    required String query,
    required String label,
    required String region,
    double? lat,
    double? lng,
  }) async {
    try {
      final fromServer = await _fetchServer(
        query: query,
        label: label,
        region: region,
        refresh: force,
      );
      if (fromServer != null) return fromServer;
    } catch (_) {
      // 服务端不可用：静默降级
    }
    final direct = debugDirectFetcher;
    if (direct != null) {
      try {
        return await direct(query: query, label: label, region: region, lat: lat, lng: lng);
      } catch (_) {
        return null;
      }
    }
    return _fetchRemote(query: query, label: label, region: region, lat: lat, lng: lng);
  }

  /// 读取 LifeOS 服务器地址与访问密钥（与 app_state 使用同一组 SharedPreferences 键）。
  Future<({String baseUrl, String apiKey})?> _loadServerConfig() async {
    final loader = debugConfigLoader;
    if (loader != null) return loader();
    // flutter_test 的 FakeAsync 环境下，未 mock 的 SharedPreferences 平台通道回调不会在 await 中推进，
    // 会让首页等旧组件测试的 pumpAndSettle 永久挂起。测试中未显式注入 debugConfigLoader 时视为
    // 「未配置服务器」，直接走旧的直连降级逻辑（旧测试的 HttpOverrides fake 继续生效）。
    try {
      if (Platform.environment['FLUTTER_TEST'] == 'true') return null;
    } catch (_) {
      // 读取环境变量失败不影响真实运行
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final baseUrl = (prefs.getString('server_url') ?? '').trim();
      final apiKey = (prefs.getString('api_key') ?? '').trim();
      if (baseUrl.isEmpty || apiKey.isEmpty) return null;
      return (baseUrl: baseUrl, apiKey: apiKey);
    } catch (_) {
      return null;
    }
  }

  /// 请求服务端天气缓存。未配置服务器、网络失败、非 200、解析失败一律返回 null（由调用方降级）。
  /// 密钥只放在 `X-API-Key` 请求头里，不拼进 URL，也不写日志。
  Future<WeatherNow?> _fetchServer({
    required String query,
    required String label,
    required String region,
    required bool refresh,
  }) async {
    final cfg = await _loadServerConfig();
    if (cfg == null) return null;
    final base = Uri.tryParse(cfg.baseUrl);
    if (base == null || base.host.isEmpty || !(base.scheme == 'http' || base.scheme == 'https')) return null;
    final city = label.trim().isNotEmpty ? label.trim() : query.trim();
    if (city.isEmpty) return null;
    var basePath = base.path;
    while (basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    final params = <String, String>{
      'city': city,
      if (region.trim().isNotEmpty) 'province': region.trim(),
      if (refresh) 'refresh': '1',
    };
    final uri = base.replace(path: '$basePath/api/weather', queryParameters: params);
    final headers = <String, String>{
      HttpHeaders.acceptHeader: 'application/json',
      'X-API-Key': cfg.apiKey,
    };
    Map<String, dynamic>? json;
    final hook = debugServerJson;
    if (hook != null) {
      json = await hook(uri, headers);
    } else {
      final client = HttpClient()..connectionTimeout = _timeout;
      try {
        json = await _getJson(client, uri, headers: headers);
      } finally {
        client.close(force: true);
      }
    }
    if (json == null) return null;
    return parseServerWeatherResponse(json, place: label.trim(), region: region.trim());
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
  // 预报仅在用户展开时按城市查询，不传本机定位或账号凭据。
  Future<List<String>> cityOutlook(String city) async {
    final point=await geocode(city);
    if(point==null)return [];
    final client=HttpClient()..connectionTimeout=_timeout;
    try{
      final data=await _getJson(client,Uri.https('api.open-meteo.com','/v1/forecast',{
        'latitude':point.lat.toStringAsFixed(2),'longitude':point.lon.toStringAsFixed(2),
        'daily':'weather_code,temperature_2m_max,temperature_2m_min',
        'hourly':'temperature_2m','timezone':'auto','forecast_days':'3',
      }));
      final daily=data?['daily'],hourly=data?['hourly'];
      if(daily is! Map||hourly is! Map)return [];
      final now=DateTime.now();
      final hours=<String>[];
      for(int n=now.hour+1;n<=now.hour+10;n+=3){
        final temp=_asDouble(hourly['temperature_2m'][n]);
        if(temp!=null)hours.add('${n%24}时 ${temp.round()}°');
      }
      final result=<String>[hours.join('  ·  ')];
      for(int i=0;i<3;i++){
        final lo=_asDouble(daily['temperature_2m_min'][i]);
        final hi=_asDouble(daily['temperature_2m_max'][i]);
        final code=_asDouble(daily['weather_code'][i]);
        if(lo!=null&&hi!=null&&code!=null)result.add('${daily['time'][i].toString().substring(5)}    ${wmoLabel(code.round())}    ${lo.round()}° ~ ${hi.round()}°');
      }
      return result;
    }catch(_){return [];}finally{client.close(force:true);}
  }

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

  Future<Map<String, dynamic>?> _getJson(HttpClient client, Uri uri, {Map<String, String>? headers}) async {
    final req = await client.getUrl(uri).timeout(_timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (headers != null) {
      headers.forEach((name, value) {
        if (name.toLowerCase() == HttpHeaders.acceptHeader.toLowerCase()) return;
        req.headers.set(name, value);
      });
    }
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
