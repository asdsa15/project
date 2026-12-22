// LifeOS v1.8.1 快递包裹客户端（单号驱动 + 取件短信解析）。
//
// 与 PriceService 同风格：只依赖 http + shared_preferences；
// 服务器地址与访问密钥复用设置页写入的 SharedPreferences（server_url / api_key），
// 每次请求现读，避免缓存密钥；错误信息不回显密钥或请求头。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 快递接口错误：message 永远是可展示给用户的中文文案。
class PackageApiException implements Exception {
  PackageApiException(this.statusCode, this.message);
  final int statusCode;
  final String message;

  @override
  String toString() => message;
}

typedef PackageConfig = ({String baseUrl, String apiKey});
typedef PackageConfigLoader = Future<PackageConfig?> Function();

Future<PackageConfig?> _loadConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '')
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

class PackageService {
  PackageService({
    http.Client? client,
    PackageConfigLoader? configLoader,
    this.timeout = const Duration(seconds: 20),
  }) : _client = client ?? http.Client(),
       _configLoader = configLoader ?? _loadConfigFromPrefs;

  static final PackageService instance = PackageService();

  final http.Client _client;
  final PackageConfigLoader _configLoader;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration? timeout,
  }) async {
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw PackageApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    final uri = Uri.parse('${cfg.baseUrl}$path');
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
    };
    http.Response res;
    try {
      switch (method) {
        case 'POST':
          res = await _client
              .post(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(timeout ?? this.timeout);
          break;
        case 'GET':
          res = await _client.get(uri, headers: headers).timeout(timeout ?? this.timeout);
          break;
        default:
          throw PackageApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw PackageApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw PackageApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw PackageApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {
        // 非 JSON 响应：按状态码给通用错误
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '').toString().trim();
      throw PackageApiException(
        res.statusCode,
        msg.isNotEmpty ? msg : _defaultErrorForStatus(res.statusCode),
      );
    }
    return decoded;
  }

  String _defaultErrorForStatus(int status) {
    if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
    if (status == 403) return '没有权限执行该操作';
    if (status == 404) return '接口不存在或记录已被删除';
    if (status == 429) return '操作过于频繁，请稍后再试';
    if (status >= 500) return '服务器暂时不可用，请稍后重试';
    return '请求失败（HTTP $status）';
  }

  /// 按单号查询物流轨迹；[phoneTail]/[mobile] 为收件人手机尾号（4 位）或完整手机号，[expressCode] 为快递公司编码。
  Future<Map<String, dynamic>> trackPackage({
    required String trackingNo,
    String? packageId,
    String? phoneTail,
    String? mobile,
    String? expressCode,
  }) async {
    final no = trackingNo.trim();
    if (no.isEmpty) throw PackageApiException(400, '请填写快递单号');
    final tail = (phoneTail ?? '').trim();
    final mob = (mobile ?? '').trim();
    final exp = (expressCode ?? '').trim();
    return _request(
      'POST',
      '/api/packages/track',
      body: {
        'tracking_no': no,
        if (packageId != null && packageId.trim().isNotEmpty)
          'package_id': packageId.trim(),
        if (RegExp(r'^\d{4}$').hasMatch(tail)) 'phone_tail': tail,
        if (mob.isNotEmpty) 'mobile': mob else if (tail.isNotEmpty) 'mobile': tail,
        if (exp.isNotEmpty) 'express_code': exp,
      },
    );
  }

  /// 解析取件短信文案：返回 { ok, tracking_no, carrier, pickup_code, pickup_station }。
  Future<Map<String, dynamic>> parseSms(String text) async {
    final t = text.trim();
    if (t.isEmpty) throw PackageApiException(400, '请粘贴取件短信内容');
    return _request(
      'POST',
      '/api/packages/parse-sms',
      body: {'text': t},
      timeout: const Duration(seconds: 10),
    );
  }
}
