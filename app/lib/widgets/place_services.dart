// 足迹地图的地点/照片服务层（客户端）。
//
// 不修改共享的 api_client.dart / app_state.dart：直接基于已公开的
// AppState.client（LifeOsApiClient）与 http 包发请求、直接 upsertResource 持久化。

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../services/api_client.dart';
import '../services/app_state.dart';

/// 地点搜索候选（服务端 Open-Meteo 或本地离线表）。
class PlaceCandidate {
  final String name;
  final String province;
  final String country;
  final double lat;
  final double lng;
  final String? countryCode;
  final String? featureCode;
  final int population;

  /// 'remote'（服务端 Open-Meteo）或 'local'（内置离线城市表）。
  final String source;

  const PlaceCandidate({
    required this.name,
    required this.province,
    required this.country,
    required this.lat,
    required this.lng,
    this.countryCode,
    this.featureCode,
    this.population = 0,
    this.source = 'remote',
  });

  factory PlaceCandidate.fromJson(Map<String, dynamic> json, {String source = 'remote'}) {
    return PlaceCandidate(
      name: (json['name'] ?? '').toString().trim(),
      province: (json['province'] ?? '').toString().trim(),
      country: (json['country'] ?? '').toString().trim(),
      lat: (json['lat'] as num?)?.toDouble() ?? 0,
      lng: (json['lng'] as num?)?.toDouble() ?? 0,
      countryCode: json['country_code']?.toString(),
      featureCode: json['feature_code']?.toString(),
      population: (json['population'] as num?)?.toInt() ?? 0,
      source: source,
    );
  }

  String get subtitle {
    if (province.isNotEmpty && province != name) return '$province · $country';
    return country.isEmpty ? '' : country;
  }

  @override
  bool operator ==(Object other) =>
      other is PlaceCandidate &&
      other.name == name &&
      other.province == province &&
      (other.lat - lat).abs() < 1e-6 &&
      (other.lng - lng).abs() < 1e-6;

  @override
  int get hashCode => Object.hash(name, province, lat.toStringAsFixed(4), lng.toStringAsFixed(4));
}

/// 地点代表图片（联网搜图结果）。
class PlacePhoto {
  final String imageUrl;
  final String title;
  final String source;
  final String pageUrl;

  const PlacePhoto({required this.imageUrl, required this.title, required this.source, required this.pageUrl});

  /// 来源展示名：「维基百科 · 词条名」「必应图片 · 关键词」「百度百科 · 词条名」。
  String get attribution {
    switch (source) {
      case 'wikipedia':
        return '维基百科 · ${title.isEmpty ? '词条' : title}';
      case 'bing':
        return '必应图片 · ${title.isEmpty ? '搜索结果' : title}';
      case 'baike':
        return '百度百科 · ${title.isEmpty ? '词条' : title}';
      default:
        return title.isEmpty ? source : '$source · $title';
    }
  }

  static PlacePhoto? tryParse(Object? data) {
    if (data is! Map) return null;
    final url = data['image_url'];
    if (url is! String || url.trim().isEmpty) return null;
    return PlacePhoto(
      imageUrl: url.trim(),
      title: (data['title'] ?? '').toString(),
      source: (data['source'] ?? '').toString(),
      pageUrl: (data['page_url'] ?? '').toString(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PlacePhoto && other.imageUrl == imageUrl && other.source == source && other.pageUrl == pageUrl;

  @override
  int get hashCode => Object.hash(imageUrl, source, pageUrl);
}

class PlaceSearchResult {
  final List<PlaceCandidate> items;

  /// 网络失败等非致命错误的中文描述；为空表示请求成功。
  final String? error;
  final bool cached;

  const PlaceSearchResult({required this.items, this.error, this.cached = false});
}

class PlacePhotoResult {
  final PlacePhoto? photo;
  final String? error;
  final bool cached;

  const PlacePhotoResult({this.photo, this.error, this.cached = false});
}

/// 地点/照片网络客户端。超时短、失败静默（UI 走本地兜底/占位）。
class PlaceApi {
  final LifeOsApiClient client;
  final http.Client _http;

  PlaceApi(this.client, {http.Client? httpClient}) : _http = httpClient ?? http.Client();

  /// GET /api/places/search?q=&limit= （携带 X-API-Key 等与普通 API 相同的头）。
  Future<PlaceSearchResult> searchPlaces(String query, {int limit = 8}) async {
    final q = query.trim();
    if (q.isEmpty) return const PlaceSearchResult(items: []);
    final uri = Uri.parse(client.fullUrl('/api/places/search')).replace(
      queryParameters: {'q': q, 'limit': '$limit'},
    );
    try {
      final resp = await _http.get(uri, headers: client.authHeaders).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) {
        return PlaceSearchResult(items: const [], error: '地点搜索服务暂时不可用（${resp.statusCode}）');
      }
      final body = jsonDecode(utf8.decode(resp.bodyBytes));
      if (body is! Map) return const PlaceSearchResult(items: [], error: '地点搜索返回格式异常');
      final rawItems = body['items'];
      final items = <PlaceCandidate>[];
      if (rawItems is List) {
        for (final raw in rawItems) {
          if (raw is Map) {
            final c = PlaceCandidate.fromJson(Map<String, dynamic>.from(raw));
            if (c.name.isNotEmpty) items.add(c);
          }
        }
      }
      return PlaceSearchResult(items: items, cached: body['cached'] == true);
    } catch (_) {
      return const PlaceSearchResult(items: [], error: '网络不可用，已显示本地城市');
    }
  }

  /// GET /api/place-photo?name=&province= ，失败/无图返回 photo == null。
  Future<PlacePhotoResult> placePhoto(String name, {String province = ''}) async {
    final n = name.trim();
    if (n.isEmpty) return const PlacePhotoResult(error: '缺少地点名称');
    final uri = Uri.parse(client.fullUrl('/api/place-photo')).replace(
      queryParameters: {'name': n, if (province.trim().isNotEmpty) 'province': province.trim()},
    );
    try {
      final resp = await _http.get(uri, headers: client.authHeaders).timeout(const Duration(seconds: 9));
      if (resp.statusCode != 200) {
        return PlacePhotoResult(error: '图片服务暂时不可用（${resp.statusCode}）');
      }
      final body = jsonDecode(utf8.decode(resp.bodyBytes));
      if (body is! Map) return const PlacePhotoResult(error: '图片服务返回格式异常');
      final photo = PlacePhoto.tryParse(body);
      if (photo == null) {
        return PlacePhotoResult(error: '暂未找到「$n」的代表图片', cached: body['cached'] == true);
      }
      return PlacePhotoResult(photo: photo, cached: body['cached'] == true);
    } catch (_) {
      return const PlacePhotoResult(error: '联网搜图超时，请稍后重试');
    }
  }

  void dispose() => _http.close();
}

// ---------------------------------------------------------------------------
// 图片 URL 工具（上传图可能是相对路径，联网图是绝对 URL）。
// ---------------------------------------------------------------------------

bool isAbsoluteHttpUrl(String url) {
  final u = url.trim().toLowerCase();
  return u.startsWith('http://') || u.startsWith('https://');
}

/// 把服务端返回的图片路径拼成可加载的完整 URL。
String resolvePlaceImageUrl(LifeOsApiClient client, String raw) {
  final url = raw.trim();
  if (url.isEmpty) return url;
  if (isAbsoluteHttpUrl(url)) return url;
  return client.absoluteUrl(url);
}

/// 加载该图片需要的请求头：只有自家上传（相对路径/同域）才带 X-API-Key，外链不带。
Map<String, String> placeImageHeaders(LifeOsApiClient client, String url) {
  if (isAbsoluteHttpUrl(url)) return const {};
  return client.assetHeaders;
}

/// 从 trips 行数据解析上传照片列表（photo_urls_json 为 JSON 数组字符串；
/// 兼容 photo_urls 直接是 List 或 JSON 字符串的情况）。
List<String> tripPhotoUrls(Map<String, dynamic>? trip) {
  if (trip == null) return const [];
  Object? raw = trip['photo_urls_json'];
  if (raw == null || (raw is String && raw.trim().isEmpty)) raw = trip['photo_urls'];
  return parsePhotoUrlsValue(raw);
}

List<String> parsePhotoUrlsValue(Object? raw) {
  List<dynamic>? list;
  if (raw is List) {
    list = raw;
  } else if (raw is String) {
    final s = raw.trim();
    if (s.isEmpty) return const [];
    try {
      final decoded = jsonDecode(s);
      if (decoded is List) list = decoded;
    } catch (_) {
      return const [];
    }
  }
  if (list == null) return const [];
  final out = <String>[];
  for (final item in list) {
    if (item is String && item.trim().isNotEmpty && !out.contains(item.trim())) {
      out.add(item.trim());
    }
  }
  return out;
}

/// 编码为写入 trips.photo_urls_json 的字符串。
String encodePhotoUrls(List<String> urls) => jsonEncode(urls.where((e) => e.trim().isNotEmpty).toList(growable: false));

/// 关键字段指纹：当天 syncAll 后若记录的日期/备注/坐标/照片被其他设备或回调改动，用它判断是否需要刷新本地表单。
String tripFingerprint(Map<String, dynamic>? trip) {
  if (trip == null) return '';
  return [
    trip['city_name'],
    trip['province'],
    trip['start_date'],
    trip['end_date'],
    trip['notes'],
    trip['lat'],
    trip['lng'],
    encodePhotoUrls(tripPhotoUrls(trip)),
  ].join('|');
}

bool tripHasPhoto(Map<String, dynamic>? trip) => tripPhotoUrls(trip).isNotEmpty;

/// 行程保存时的乐观锁冲突（服务端 409 `rev_conflict`：该行程已被其他成员或设备修改）。
/// 抛出前已尽力 `syncAll()` 拉取服务端最新行（含最新 rev）；界面应提示用户刷新后重试。
class TripSaveConflictException implements Exception {
  const TripSaveConflictException(this.id, [this.message = '行程已被其他成员修改，请刷新后重试']);
  final String id;
  final String message;

  @override
  String toString() => message;
}

/// 一次旅行写库的统一入口：新增/编辑都带 photo_urls_json，然后 syncAll。
/// 注意：不走 AppState.updateTrip/addTrip（它们不接受额外字段），直接 upsertResource。
/// 编辑已有行程时必须带当前行 `rev`（缺省 1）；服务端 rev 不一致返回 409 rev_conflict，
/// 这里会先 syncAll 刷新本地再抛 [TripSaveConflictException]。
Future<void> saveTripWithPhotos(
  AppState state, {
  Map<String, dynamic>? existing,
  required String id,
  required String cityName,
  required String province,
  required String startDate,
  required String endDate,
  required String notes,
  double? lat,
  double? lng,
  required List<String> photos,
}) async {
  final cleanPhotos = photos.where((e) => e.trim().isNotEmpty).toList(growable: false);
  final row = <String, dynamic>{
    'id': id,
    'city_name': cityName.trim(),
    'province': province.trim(),
    'start_date': startDate,
    'notes': notes.trim(),
  };
  if (existing != null) {
    row['end_date'] = endDate.trim().isEmpty ? null : endDate.trim();
    // 保持旧行为：未传坐标时沿用原值
    row['lat'] = lat ?? existing['lat'];
    row['lng'] = lng ?? existing['lng'];
    // v1.7 乐观锁：更新已有行程带当前 rev（与服务端 rev 不一致 → 409 rev_conflict）。
    row['rev'] = (existing['rev'] as num?)?.toInt() ?? 1;
  } else {
    if (endDate.trim().isNotEmpty) row['end_date'] = endDate.trim();
    if (lat != null) row['lat'] = lat;
    if (lng != null) row['lng'] = lng;
  }
  // 编辑时即使用户删光了照片也写 '[]'，让服务端知道要清空；新增时也写，便于统一。
  row['photo_urls_json'] = encodePhotoUrls(cleanPhotos);
  try {
    await state.client.upsertResource('trips', row);
  } on ApiException catch (e) {
    if (e.statusCode == 409 && existing != null) {
      // 版本冲突：先拉一次最新数据刷新本地（表单/列表可拿到新的 rev），再提示用户重试。
      try {
        await state.syncAll();
      } catch (_) {
        // 刷新失败不掩盖冲突本身。
      }
      final msg = e.message.trim();
      throw TripSaveConflictException(
        id,
        msg.isEmpty ? '行程已被其他成员修改，请刷新后重试' : msg,
      );
    }
    rethrow;
  }
  await state.syncAll();
}
