import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// 「测试连接」结果（P0-A §3.2.1）。
///
/// `failureKind` 取值：`invalid_url` | `timeout` | `network` | `redirect` |
/// `http_status` | `invalid_response`（成功时为 null）。
class ConnectionProbeResult {
  final bool ok;
  final String baseUrl;
  final String? version;
  final String? buildDate;
  final String? instance;
  final int elapsedMs;
  final String? failureKind;
  final int? statusCode;
  final String message;

  const ConnectionProbeResult({
    required this.ok,
    required this.baseUrl,
    this.version,
    this.buildDate,
    this.instance,
    required this.elapsedMs,
    this.failureKind,
    this.statusCode,
    required this.message,
  });

  @override
  String toString() =>
      'ConnectionProbeResult(ok=$ok, base=$baseUrl, version=$version, '
      'elapsed=${elapsedMs}ms${failureKind != null ? ', failure=$failureKind' : ''})';
}

/// 只读连接探测：使用临时 `http.Client`，仅访问用户输入的受信入口的只读健康与版本接口。
///
/// 约束：不带任何 API Key（本类没有 apiKey 参数）、不跟随跨域/任何重定向、不调用保存配置、
/// 不触碰 `LifeOsApiClient` 静态状态 / prefs / AppState / 游标 / 队列 / 当前 SSE。
class ConnectionProbe {
  ConnectionProbe._();

  static const String _invalidUrlMessage = '服务器地址无效：仅支持 http/https 且需包含主机名，不能携带账号信息';

  /// 探测 [url]（用户输入的服务器根地址）。
  ///
  /// [timeout] 为整个探测（包括版本接口回退）的总预算。
  /// [clientFactory] 仅供测试注入，默认每次新建 `http.Client`。
  static Future<ConnectionProbeResult> probe(
    String url, {
    Duration timeout = const Duration(seconds: 6),
    http.Client Function()? clientFactory,
  }) async {
    final trimmed = url.trim();
    final invalid = ConnectionProbeResult(
      ok: false,
      baseUrl: trimmed,
      elapsedMs: 0,
      failureKind: 'invalid_url',
      message: _invalidUrlMessage,
    );
    if (trimmed.isEmpty || trimmed.contains(RegExp(r'\s'))) return invalid;
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) return invalid;
    final scheme = parsed.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return invalid;
    if (parsed.host.isEmpty) return invalid;
    if (parsed.userInfo.isNotEmpty) return invalid;

    final cleanPath = parsed.path.replaceAll(RegExp(r'/+$'), '');
    // 丢弃查询串 / 片段 / 账号信息，只保留 scheme + host[:port] + 去尾斜杠的路径。
    final baseUri = Uri(
      scheme: scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: cleanPath,
    );
    final base = baseUri.toString().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return invalid;

    final stopwatch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout.inMilliseconds - stopwatch.elapsedMilliseconds;
      return Duration(milliseconds: left > 0 ? left : 0);
    }

    ConnectionProbeResult fail(
      String kind,
      String message, {
      int? statusCode,
    }) => ConnectionProbeResult(
      ok: false,
      baseUrl: base,
      elapsedMs: stopwatch.elapsedMilliseconds,
      failureKind: kind,
      statusCode: statusCode,
      message: message,
    );

    http.Client? client;
    try {
      client = (clientFactory ?? http.Client.new)();
      final healthUri = Uri.parse('$base/healthz');
      final res = await _getNoRedirect(client, healthUri, remaining());

      if (res.statusCode >= 300 && res.statusCode < 400) {
        return fail(
          'redirect',
          '服务器返回重定向（HTTP ${res.statusCode}），测试连接不跟随重定向'
              '（redirect not followed）',
          statusCode: res.statusCode,
        );
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return fail(
          'http_status',
          '服务器返回 HTTP ${res.statusCode}',
          statusCode: res.statusCode,
        );
      }

      final payload = _decodeJsonObject(res.bodyBytes);
      if (payload == null) {
        return fail(
          'invalid_response',
          '健康检查响应不是有效的 JSON 对象',
          statusCode: res.statusCode,
        );
      }

      String? version = _nonBlank(payload['version']);
      String? instance = _nonBlank(payload['instance']);
      String? buildDate =
          _nonBlank(payload['build_date']) ?? _nonBlank(payload['buildDate']);

      if (version == null && remaining() > const Duration(seconds: 1)) {
        // healthz 没带版本号时，用同一个临时客户端（同样不带 Key、不跟随重定向）
        // 补查只读版本接口；补查失败不影响「连接可用」的结论。
        try {
          final verUri = Uri.parse('$base/api/app/version');
          final verRes = await _getNoRedirect(client, verUri, remaining());
          if (verRes.statusCode >= 200 && verRes.statusCode < 300) {
            final verPayload = _decodeJsonObject(verRes.bodyBytes);
            if (verPayload != null) {
              version = _nonBlank(verPayload['version']);
              instance ??= _nonBlank(verPayload['instance']);
              buildDate ??=
                  _nonBlank(verPayload['build_date']) ??
                  _nonBlank(verPayload['buildDate']);
            }
          }
        } catch (_) {
          // 版本接口不可用（超时/网络/解析）：保留 healthz 的成功结论。
        }
      }

      final versionText = version == null || version.isEmpty
          ? ''
          : '（服务 v$version）';
      return ConnectionProbeResult(
        ok: true,
        baseUrl: base,
        version: version,
        buildDate: buildDate,
        instance: instance,
        elapsedMs: stopwatch.elapsedMilliseconds,
        message: '连接成功$versionText',
      );
    } on TimeoutException {
      return fail('timeout', '连接超时（${timeout.inSeconds} 秒）');
    } catch (e) {
      return fail('network', '网络异常：${e.runtimeType}');
    } finally {
      try {
        client?.close();
      } catch (_) {}
    }
  }

  static Future<http.Response> _getNoRedirect(
    http.Client client,
    Uri uri,
    Duration budget,
  ) async {
    final effective = budget <= Duration.zero
        ? const Duration(milliseconds: 1)
        : budget;
    final req = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['Accept'] = 'application/json';
    final streamed = await client.send(req).timeout(effective);
    final bytes = await streamed.stream.toBytes().timeout(effective);
    return http.Response.bytes(
      bytes,
      streamed.statusCode,
      headers: streamed.headers,
      request: req,
    );
  }

  static Map<String, dynamic>? _decodeJsonObject(List<int> bytes) {
    if (bytes.isEmpty) return null;
    try {
      final raw = jsonDecode(utf8.decode(bytes));
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return null;
  }

  static String? _nonBlank(Object? v) {
    if (v == null) return null;
    final t = v.toString().trim();
    return t.isEmpty ? null : t;
  }
}
