import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/anniversary.dart';

/// 纪念日 API 异常：statusCode=0 表示网络/配置错误；code 为服务端错误码（如 invalid_title）。
class AnniversaryApiException implements Exception {
  final int statusCode;
  final String message;
  final String? code;
  const AnniversaryApiException(this.statusCode, this.message, {this.code});

  @override
  String toString() => message;
}

/// 服务端返回的分享卡片（纯文本 + JSON 摘要，不引入图片库）。
class ShareCardResult {
  const ShareCardResult({required this.id, required this.generatedFor, required this.text, required this.card});
  final String id;
  final String generatedFor;
  final String text;
  final Map<String, dynamic> card;
}

typedef AnniversaryConfig = ({String baseUrl, String apiKey});
typedef AnniversaryConfigLoader = Future<AnniversaryConfig?> Function();

Future<AnniversaryConfig?> _loadConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

/// 纪念日接口抽象：页面只依赖此接口，测试注入假实现，不连真实网络。
abstract class AnniversaryApi {
  Future<List<Anniversary>> list();

  /// [days] 默认 30（服务端上限 36500）；「已开始正数」的纪念日/生日始终保留在结果里。
  Future<List<ComputedAnniversary>> upcoming({int days = 30, DateTime? today});

  /// 今天及提前 1/3/7 天（按各自 remind_days）命中的提醒；默认不含已 ack 的 dedup_key。
  Future<List<AnniversaryReminder>> reminders({DateTime? today});

  Future<Anniversary> create(Anniversary draft);

  Future<Anniversary> update(String id, Anniversary draft);

  Future<void> delete(String id);

  Future<ShareCardResult> shareCard(String id, {DateTime? today});

  /// 标记已读/已提醒（写入服务端 anniversary_reminder_log，幂等）；返回本次新增确认数。
  Future<int> acknowledgeReminders(List<String> dedupKeys, {DateTime? today});
}

/// 纪念日 API 客户端（http + SharedPreferences 中的 server_url / api_key，`X-API-Key` 鉴权）。
class AnniversaryService implements AnniversaryApi {
  AnniversaryService({
    http.Client? client,
    AnniversaryConfigLoader? configLoader,
    this.timeout = const Duration(seconds: 15),
  })  : _client = client ?? http.Client(),
        _configLoader = configLoader ?? _loadConfigFromPrefs;

  static final AnniversaryService instance = AnniversaryService();

  final http.Client _client;
  final AnniversaryConfigLoader _configLoader;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw const AnniversaryApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    final base = cfg.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    var uri = Uri.parse('$base$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
    }
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
    };
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _client.get(uri, headers: headers).timeout(timeout);
          break;
        case 'POST':
          res = await _client.post(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{})).timeout(timeout);
          break;
        case 'PUT':
          res = await _client.put(uri, headers: headers, body: jsonEncode(body ?? const <String, dynamic>{})).timeout(timeout);
          break;
        case 'DELETE':
          res = await _client.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw const AnniversaryApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw const AnniversaryApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw const AnniversaryApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw const AnniversaryApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {
        // 非 JSON 响应（网关错误页等）：下面按状态码给出通用错误
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '').toString().trim();
      final code = decoded['error']?.toString() ?? decoded['code']?.toString();
      throw AnniversaryApiException(
        res.statusCode,
        msg.isEmpty ? '请求失败（HTTP ${res.statusCode}）' : msg,
        code: code,
      );
    }
    return decoded;
  }

  String _todayQuery(DateTime? today) => formatDate(today ?? todayLocal());

  List<dynamic> _items(Map<String, dynamic> body) => body['items'] is List ? body['items'] as List : const <dynamic>[];

  @override
  Future<List<Anniversary>> list() async {
    final body = await _request('GET', '/api/anniversaries');
    return _items(body).whereType<Map>().map((e) => Anniversary.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  @override
  Future<List<ComputedAnniversary>> upcoming({int days = 30, DateTime? today}) async {
    final body = await _request('GET', '/api/anniversaries/upcoming', query: {'days': '$days', 'today': _todayQuery(today)});
    return _items(body).whereType<Map>().map((e) => ComputedAnniversary.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  @override
  Future<List<AnniversaryReminder>> reminders({DateTime? today}) async {
    final body = await _request('GET', '/api/anniversaries/reminders', query: {'today': _todayQuery(today)});
    return _items(body).whereType<Map>().map((e) => AnniversaryReminder.fromJson(Map<String, dynamic>.from(e))).toList();
  }

  @override
  Future<Anniversary> create(Anniversary draft) async {
    final body = await _request('POST', '/api/anniversaries', body: draft.toWriteJson());
    return Anniversary.fromJson(Map<String, dynamic>.from(body['item'] as Map));
  }

  @override
  Future<Anniversary> update(String id, Anniversary draft) async {
    final body = await _request('PUT', '/api/anniversaries/${Uri.encodeComponent(id)}', body: draft.toWriteJson());
    return Anniversary.fromJson(Map<String, dynamic>.from(body['item'] as Map));
  }

  @override
  Future<void> delete(String id) async {
    await _request('DELETE', '/api/anniversaries/${Uri.encodeComponent(id)}');
  }

  @override
  Future<ShareCardResult> shareCard(String id, {DateTime? today}) async {
    final body = await _request('POST', '/api/anniversaries/${Uri.encodeComponent(id)}/share-card', body: {'today': _todayQuery(today)});
    return ShareCardResult(
      id: (body['id'] ?? id).toString(),
      generatedFor: (body['generated_for'] ?? _todayQuery(today)).toString(),
      text: (body['text'] ?? '').toString(),
      card: body['card'] is Map ? Map<String, dynamic>.from(body['card'] as Map) : const <String, dynamic>{},
    );
  }

  @override
  Future<int> acknowledgeReminders(List<String> dedupKeys, {DateTime? today}) async {
    if (dedupKeys.isEmpty) return 0;
    final body = await _request('POST', '/api/anniversaries/reminders/ack', body: {'dedup_keys': dedupKeys, 'today': _todayQuery(today)});
    final v = body['acknowledged'];
    return v is num ? v.toInt() : 0;
  }
}
