// 首页油价客户端（v1.9：独立的 GET /api/prices/oil 数据源）。
//
// 与 weather_service.dart 同风格：
//  - 解析层 `parseOilPriceResponse` 是纯函数，可在单测离线验证；
//  - 服务器地址 / API Key 复用 SharedPreferences 的 `server_url` / `api_key`，密钥只放
//    `X-API-Key` 请求头，不拼进 URL，也不写日志或错误文案；
//  - 成功结果在内存里缓存 30 分钟（force 时带 refresh=1 重新抓取）；失败不缓存、不覆盖旧数据；
//  - 任何失败都返回带中文错误文案的 [OilPriceResult]（oil 为 null），不抛异常，
//    界面据此展示「油价暂未获取 · 点此重试」，绝不留空白；
//  - 若服务端是旧版（没有该接口）或不可达，本服务返回失败，由首页决定是否回退简报里的油价。

import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// 一次油价请求的结果。
class OilPriceResult {
  /// 服务端 `oil` 字段（与 briefing.oil_price 同形）；失败时为 null。
  final Map<String, dynamic>? oil;
  final bool cached;
  final bool stale;

  /// 失败时的中文提示（如「油价暂未获取」）；成功为 null。
  final String? error;
  final DateTime fetchedAt;

  const OilPriceResult({
    this.oil,
    this.cached = false,
    this.stale = false,
    this.error,
    required this.fetchedAt,
  });

  bool get ok => oil != null;
}

/// 纯解析：`GET /api/prices/oil` 的 JSON → [OilPriceResult]。
/// 响应形状：`{ok, oil: <同 briefing.oil_price>, cached, stale, province, city, updated_at, error?}`。
OilPriceResult parseOilPriceResponse(dynamic json, {DateTime? now}) {
  final at = now ?? DateTime.now();
  if (json is! Map) {
    return OilPriceResult(error: '油价暂未获取', fetchedAt: at);
  }
  final ok = json['ok'] != false;
  final rawOil = json['oil'];
  if (ok && rawOil is Map) {
    final oil = <String, dynamic>{};
    rawOil.forEach((key, value) => oil[key.toString()] = value);
    // 顶层 updated_at / stale 兜底写进 oil，复用 OilPriceCard 的 v1.6 元信息展示。
    if ((oil['oil_updated_at'] ?? '').toString().trim().isEmpty &&
        json['updated_at'] is String) {
      oil['oil_updated_at'] = json['updated_at'];
    }
    if (json['stale'] == true && !oil.containsKey('oil_stale')) {
      oil['oil_stale'] = true;
    }
    return OilPriceResult(
      oil: oil,
      cached: json['cached'] == true,
      stale: json['stale'] == true,
      fetchedAt: at,
    );
  }
  // 错误文案统一中文、不直出英文/密钥。
  return OilPriceResult(error: '油价暂未获取', fetchedAt: at);
}

class OilPriceService {
  OilPriceService._();

  static final OilPriceService instance = OilPriceService._();

  /// 本地内存缓存 30 分钟（服务端另有 30 分钟缓存）。
  static const Duration cacheTtl = Duration(minutes: 30);
  static const Duration _timeout = Duration(seconds: 6);

  final Map<String, OilPriceResult> _cache = {};
  final Map<String, DateTime> _cacheAt = {};
  final Map<String, Future<OilPriceResult>> _inflight = {};

  /// 测试钩子：替换服务器配置读取（默认从 SharedPreferences 读 `server_url` / `api_key`）。
  static Future<({String baseUrl, String apiKey})?> Function()? debugConfigLoader;

  /// 测试钩子：替换 `/api/prices/oil` 的 HTTP 请求（返回已解码 JSON 或 null）。
  static Future<Map<String, dynamic>?> Function(
    Uri uri,
    Map<String, String> headers,
  )? debugServerJson;

  /// 测试用：清除所有可注入钩子。
  static void resetDebugHooks() {
    debugConfigLoader = null;
    debugServerJson = null;
  }

  static String cacheKeyFor({required String province, required String city}) =>
      '${province.trim()}|${city.trim()}';

  OilPriceResult? cachedFor(String key) {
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

  /// 读取指定省/市的油价；失败返回 `ok == false` 的结果（不抛异常）。
  Future<OilPriceResult> fetch({
    required String province,
    required String city,
    bool force = false,
  }) {
    final key = cacheKeyFor(province: province, city: city);
    if (!force) {
      final cached = cachedFor(key);
      if (cached != null) return Future.value(cached);
      final running = _inflight[key];
      if (running != null) return running;
    }
    final future = _fetchRemote(
      province: province.trim(),
      city: city.trim(),
      refresh: force,
    ).then((result) {
      if (result.ok) {
        _cache[key] = result;
        _cacheAt[key] = DateTime.now();
      }
      return result;
    }).whenComplete(() {
      _inflight.remove(key);
    });
    _inflight[key] = future;
    return future;
  }

  Future<({String baseUrl, String apiKey})?> _loadServerConfig() async {
    final loader = debugConfigLoader;
    if (loader != null) return loader();
    // flutter_test 的 FakeAsync 环境下未 mock 的平台通道可能让 pumpAndSettle 挂起：
    // 测试中未显式注入 debugConfigLoader 时视为「未配置服务器」。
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

  Future<OilPriceResult> _fetchRemote({
    required String province,
    required String city,
    required bool refresh,
  }) async {
    final now = DateTime.now();
    OilPriceResult fail() => OilPriceResult(error: '油价暂未获取', fetchedAt: now);
    try {
      final cfg = await _loadServerConfig();
      if (cfg == null) return fail();
      final base = Uri.tryParse(cfg.baseUrl);
      if (base == null ||
          base.host.isEmpty ||
          !(base.scheme == 'http' || base.scheme == 'https')) {
        return fail();
      }
      if (province.isEmpty && city.isEmpty) return fail();
      var basePath = base.path;
      while (basePath.endsWith('/')) {
        basePath = basePath.substring(0, basePath.length - 1);
      }
      final params = <String, String>{
        if (province.isNotEmpty) 'province': province,
        if (city.isNotEmpty) 'city': city,
        if (refresh) 'refresh': '1',
      };
      final uri = base.replace(
        path: '$basePath/api/prices/oil',
        queryParameters: params,
      );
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
      if (json == null) return fail();
      return parseOilPriceResponse(json, now: now);
    } catch (_) {
      return fail();
    }
  }

  Future<Map<String, dynamic>?> _getJson(
    HttpClient client,
    Uri uri, {
    Map<String, String>? headers,
  }) async {
    final req = await client.getUrl(uri).timeout(_timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    headers?.forEach((name, value) {
      if (name.toLowerCase() == HttpHeaders.acceptHeader.toLowerCase()) return;
      req.headers.set(name, value);
    });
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
