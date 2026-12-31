import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'api_metrics.dart';
import 'api_request_policy.dart';
import 'ai_boundary_guard.dart';
import 'operation_trace.dart';
import 'sync_toggles.dart';

class ApiException implements Exception {
  final int statusCode;
  final String message;

  /// 服务端结构化错误码（响应体 `error` 字段，如 `version_conflict` / `duplicate`）。
  final String? code;

  /// 409 冲突响应携带的最新服务端行（响应体 `row` 字段），其他错误为 null。
  final Map<String, dynamic>? row;

  /// 完整的错误响应体（供页面/调用方按需读取额外字段）。
  final Map<String, dynamic>? body;

  /// 429 响应携带的 `Retry-After` 建议等待时长（秒数或 HTTP-date 解析结果），其他错误为 null。
  final Duration? retryAfter;
  ApiException(
    this.statusCode,
    this.message, {
    this.code,
    this.row,
    this.body,
    this.retryAfter,
  });

  @override
  String toString() =>
      'HTTP $statusCode${code != null ? ' ($code)' : ''}: $message';
}

/// 云端模型请求在离开设备前的最后一道边界检查。
///
/// 聊天、文档直读和识图共用同一规则；命中健康/证件/敏感保单时直接拒绝，
/// 快递凭证与手机号在发送前脱敏。服务端仍会独立复查，不能只依赖这里。
void _assertCloudTextAllowed(String text) {
  final check = checkClientOutboundBoundary(text);
  if (check.blocked) {
    throw ApiException(
      422,
      check.reason ?? '检测到受限内容，已在设备端拦截。',
      code: check.reasonCode ?? 'client_boundary_blocked',
    );
  }
}

String _scrubCloudText(String text) {
  _assertCloudTextAllowed(text);
  return scrubClientPickupCredentials(text);
}

/// 把非 2xx 响应体解析成结构化 [ApiException]（v1.7 交接版本冲突/重复需要 error+row）。
ApiException apiExceptionFromResponse(
  int statusCode,
  Map<String, dynamic> decoded, {
  Duration? retryAfter,
}) {
  final rawMessage = decoded['message'];
  final rawError = decoded['error'];
  final code = rawError is String && rawError.trim().isNotEmpty
      ? rawError.trim()
      : null;
  final message = (rawMessage ?? rawError ?? '请求失败').toString();
  final rawRow = decoded['row'];
  final row = rawRow is Map ? Map<String, dynamic>.from(rawRow) : null;
  return ApiException(
    statusCode,
    message,
    code: code,
    row: row,
    body: Map<String, dynamic>.from(decoded),
    retryAfter: retryAfter,
  );
}

/// 构造 `POST /api/briefings/generate` 的请求体（1.4.8）。
///
/// `city / province / district` 为空或纯空白时不发送该字段：旧版在定位只拿到坐标
/// （逆地理失败）时会把 `city: ""`、`province: ""` 发出去，服务端返回 400。
/// 省略后服务端回退到成员设置的 weather_*，省份仍缺再由城市离线推导。
Map<String, dynamic> buildBriefingGenerateBody({
  String? city,
  String? province,
  String? district,
  bool includeAiDeals = true,
  List<String>? customTopics,
  List<String>? customUrls,
  int? newsCount,
  bool force = true,
}) {
  String? nonBlank(String? v) {
    final t = v?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  final c = nonBlank(city);
  final p = nonBlank(province);
  final d = nonBlank(district);
  return {
    'city': ?c,
    'province': ?p,
    'district': ?d,
    'include_ai_deals': includeAiDeals,
    if (customTopics != null && customTopics.isNotEmpty)
      'custom_topics': customTopics,
    if (customUrls != null && customUrls.isNotEmpty) 'custom_urls': customUrls,
    'news_count': ?newsCount,
    'force': force,
  };
}

class LifeOsApiClient {
  /// 全局复用单个 HTTP Keep-Alive 连接池，避免 Tailscale 高延迟下并发短连接握手超时
  static final http.Client _http = http.Client();
  static final _pages = <String, (String, Map<String, dynamic>)>{};
  static String _account = '';

  /// 并发的相同 GET（同 base/apiKey/path）共享同一个在途请求，完成后立即移除（不缓存结果）。
  static final Map<String, Future<Map<String, dynamic>>> _inflightGets = {};
  static int _requestSeq = 0;

  static void resetPages() {
    _pages.clear();
    _account = '';
  }

  /// 生成一次逻辑请求的 id（重试复用同一个 id，通过 `X-Request-Id` 发给服务端）。
  static String _nextRequestId() {
    _requestSeq++;
    return 'r-${DateTime.now().millisecondsSinceEpoch}-$_requestSeq';
  }

  /// §13.2：当前逻辑操作号（只读；由 [OperationTraceStore] 在用户动作/手动刷新期间维护）。
  /// 每个请求会把它作为 `X-Operation-Id` 发给服务端，便于跨设备按关联号串起链路。
  static String get currentOperationId =>
      OperationTraceStore.instance.currentOpId;

  final String baseUrl;
  final String apiKey;

  LifeOsApiClient({required this.baseUrl, required this.apiKey});

  String get _cleanBase => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  String fullUrl(String path) =>
      path.startsWith('http') ? path : '$_cleanBase$path';

  /// 供 Image.network 等资源加载使用的绝对地址（相对路径自动拼上服务器根地址）。
  String absoluteUrl(String path) => fullUrl(path);

  Map<String, String> get authHeaders => {
    if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
  };

  /// 加载受保护的图片资源时附带的鉴权头。
  Map<String, String> get assetHeaders => authHeaders;

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    ...authHeaders,
  };

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration? timeout,
    ApiRequestKind? kind,
    bool dedupe = true,
  }) {
    final ApiRequestPolicy policy;
    if (!SyncToggles.instance.networkPolicy) {
      // v2.1 批开关关闭：回退旧版单次尝试策略（显式 timeout ?? 20s 总预算，不重试/不等待 429）。
      final budget = timeout ?? const Duration(seconds: 20);
      policy = ApiRequestPolicy(
        kind: kind ?? classifyRequest(method, path),
        totalBudget: budget,
        connectTimeout: budget,
        maxRetries: 0,
        retryTransient: false,
        honorRetryAfter: false,
        reportStages: false,
      );
    } else {
      policy = ApiRequestPolicy.forRequest(
        method: method,
        path: path,
        kind: kind,
        explicitTimeout: timeout,
      );
    }
    final upperMethod = method.trim().toUpperCase();
    if (upperMethod == 'GET' && dedupe) {
      final key = '$_cleanBase\n$apiKey\n$path';
      final existing = _inflightGets[key];
      if (existing != null) return existing;
      final shared = _performRequest(
        method: upperMethod,
        path: path,
        body: body,
        policy: policy,
      );
      // 在途请求结束（成功或失败）立即移除，避免缓存结果；后续请求重新发起。
      _inflightGets[key] = shared;
      shared.then<void>(
        (_) {
          if (identical(_inflightGets[key], shared)) _inflightGets.remove(key);
        },
        onError: (Object _, StackTrace _) {
          if (identical(_inflightGets[key], shared)) _inflightGets.remove(key);
        },
      );
      return shared;
    }
    return _performRequest(
      method: upperMethod,
      path: path,
      body: body,
      policy: policy,
    );
  }

  /// 执行一次逻辑请求：按 [policy] 计算每次尝试超时、在剩余预算内重试瞬时错误、
  /// 处理 429 `Retry-After`，并记录脱敏指标。
  ///
  /// 失败时保留调用方可见的原始异常类型（[TimeoutException]、SocketException、
  /// http.ClientException 等原样抛出；HTTP 非 2xx 仍抛 [ApiException]）。
  Future<Map<String, dynamic>> _performRequest({
    required String method,
    required String path,
    required Map<String, dynamic>? body,
    required ApiRequestPolicy policy,
  }) async {
    // 先校验方法，保持原有「不支持的方法抛 ArgumentError」且不产生网络请求/指标。
    // §6.2 设备端最后一道发送前检查：凡携带用户内容发往云端模型的请求，
    // 在真正编码/打开网络之前统一拦截受限文本，并剥离取件凭证/手机号。
    Map<String, dynamic>? outboundBody = body;
    if (method != 'GET' &&
        method != 'DELETE' &&
        body != null &&
        isCloudModelOutboundPath(path)) {
      if (path.contains('/recognize')) {
        final kind = body['kind'];
        if (kind is String && !isRecognizeKindAllowedForCloud(kind)) {
          throw ApiException(
            422,
            '药品/证件图片只在本机处理，不会上传云端模型。',
            code: 'client_boundary_blocked_recognize_kind',
          );
        }
      }
      final payloadCheck = checkClientCloudPayload(body);
      if (payloadCheck.blocked) {
        throw ApiException(
          422,
          payloadCheck.reason ?? '检测到受限内容，已在设备端拦截，不会发往云端模型。',
          code: payloadCheck.reasonCode ?? 'client_boundary_blocked',
        );
      }
      final scrubbed = scrubClientCloudPayload(body);
      if (scrubbed is Map<String, dynamic>) outboundBody = scrubbed;
    }
    final String? encodedBody;
    final Map<String, String> baseHeaders;
    final uri = Uri.parse('$_cleanBase$path');
    final account = '$_cleanBase\n$apiKey';
    if (account != _account) {
      resetPages();
      _account = account;
    }
    final cached = _pages[path];
    switch (method) {
      case 'GET':
        encodedBody = null;
        baseHeaders = {
          ...authHeaders,
          if (cached != null) 'If-None-Match': cached.$1,
        };
        break;
      case 'POST':
        encodedBody = outboundBody != null ? jsonEncode(outboundBody) : '{}';
        baseHeaders = _headers;
        break;
      case 'PUT':
      case 'PATCH':
        encodedBody = jsonEncode(outboundBody ?? {});
        baseHeaders = _headers;
        break;
      case 'DELETE':
        // Fastify 收到空请求体但带 Content-Type: application/json 会直接报 400，因此 DELETE 仅传鉴权头
        encodedBody = null;
        baseHeaders = authHeaders;
        break;
      default:
        throw ArgumentError('Unsupported method: $method');
    }

    final requestId = _nextRequestId();
    final requestBytes = encodedBody == null
        ? 0
        : utf8.encode(encodedBody).length;
    // 逻辑操作号：开启用户动作/手动刷新时由 OperationTraceStore 提供，未开启时为空（不发头）。
    final operationId = currentOperationId;
    final headers = <String, String>{
      ...baseHeaders,
      'X-Request-Id': requestId,
      if (operationId.isNotEmpty) 'X-Operation-Id': operationId,
    };
    final template = apiPathTemplate(path);
    final stopwatch = Stopwatch()..start();
    final budgetMs = policy.totalBudget.inMilliseconds;

    Duration remaining() {
      final left = budgetMs - stopwatch.elapsedMilliseconds;
      return Duration(milliseconds: left > 0 ? left : 0);
    }

    var attempts = 0;
    var retried = false;

    void record(
      String outcome, {
      int? statusCode,
      int responseBytes = 0,
      String? errorCode,
    }) {
      ApiMetrics.instance.record(
        ApiMetricEntry(
          requestId: requestId,
          method: method,
          pathTemplate: template,
          kind: policy.kind,
          attempts: attempts,
          retried: retried,
          statusCode: statusCode,
          requestBytes: requestBytes,
          responseBytes: responseBytes,
          durationMs: stopwatch.elapsedMilliseconds,
          outcome: outcome,
          errorCode: errorCode,
          operationId: operationId.isEmpty ? null : operationId,
        ),
      );
      if (operationId.isNotEmpty) {
        OperationTraceStore.instance.noteRequest(
          opId: operationId,
          requestId: requestId,
        );
      }
    }

    while (true) {
      attempts++;
      final rem = remaining();
      final attemptTimeout = policy.connectTimeout < rem
          ? policy.connectTimeout
          : rem;
      final canRetryTransient =
          policy.retryTransient && attempts <= policy.maxRetries;

      http.Response? res;
      Object? netError;
      StackTrace? netStack;
      try {
        res = await _sendOnce(
          method: method,
          uri: uri,
          headers: headers,
          body: encodedBody,
          timeout: attemptTimeout,
        );
      } catch (e, st) {
        if (e is! TimeoutException &&
            e is! SocketException &&
            e is! http.ClientException &&
            e is! HandshakeException &&
            e is! HttpException) {
          record('network_error', errorCode: e.runtimeType.toString());
          rethrow;
        }
        netError = e;
        netStack = st;
      }

      if (netError != null) {
        final isTimeout = netError is TimeoutException;
        if (canRetryTransient &&
            remaining() >= ApiRequestPolicy.minRetryBudget) {
          retried = true;
          continue;
        }
        record(
          isTimeout ? 'timeout' : 'network_error',
          errorCode: netError.runtimeType.toString(),
        );
        Error.throwWithStackTrace(netError, netStack ?? StackTrace.current);
      }

      final response = res!;
      final status = response.statusCode;
      final responseBytes = response.bodyBytes.length;

      // 命中本地 ETag 缓存：直接返回旧对象（不解析空响应体）。
      if (method == 'GET' && status == 304 && cached != null) {
        record('ok', statusCode: status, responseBytes: responseBytes);
        return cached.$2;
      }

      // 瞬时网关错误：仅策略允许的请求（GET 读）在剩余预算内重试一次。
      if ((status == 502 || status == 503 || status == 504) &&
          canRetryTransient &&
          remaining() >= ApiRequestPolicy.minRetryBudget) {
        retried = true;
        continue;
      }

      // 429：仅在策略允许且 Retry-After 等待时间塞得进剩余预算时重试一次。
      if (status == 429) {
        final retryAfter = _parseRetryAfter(response.headers['retry-after']);
        if (policy.honorRetryAfter && attempts <= policy.maxRetries) {
          final wait = retryAfter ?? Duration.zero;
          final remNow = remaining();
          if (wait < remNow) {
            retried = true;
            if (wait > Duration.zero) {
              await Future<void>.delayed(wait);
            }
            continue;
          }
        }
        final decoded = _decodeErrorBody(response);
        final err = decoded.isEmpty
            ? ApiException(429, '请求过于频繁，请稍后重试', retryAfter: retryAfter)
            : apiExceptionFromResponse(status, decoded, retryAfter: retryAfter);
        record(
          'rate_limited',
          statusCode: status,
          responseBytes: responseBytes,
          errorCode: err.code ?? err.runtimeType.toString(),
        );
        throw err;
      }

      // 其它响应：保持原有解码 / 异常 / ETag 缓存行为。
      final dynamic rawDecoded;
      final Map<String, dynamic> decoded;
      try {
        rawDecoded = response.body.isNotEmpty
            ? jsonDecode(utf8.decode(response.bodyBytes))
            : <String, dynamic>{};
        decoded = rawDecoded is Map
            ? Map<String, dynamic>.from(rawDecoded)
            : <String, dynamic>{};
      } catch (e) {
        record(
          status >= 500 ? 'server_error' : 'http_error',
          statusCode: status,
          responseBytes: responseBytes,
          errorCode: e.runtimeType.toString(),
        );
        rethrow;
      }

      if (status < 200 || status >= 300) {
        final err = apiExceptionFromResponse(status, decoded);
        record(
          status >= 500 ? 'server_error' : 'http_error',
          statusCode: status,
          responseBytes: responseBytes,
          errorCode: err.code ?? err.runtimeType.toString(),
        );
        throw err;
      }
      // 1.4.7：AI 设置等接口按契约必须返回 JSON 对象；非对象响应统一视为接口异常。
      if (rawDecoded is! Map) {
        final err = ApiException(status, '响应格式异常');
        record(
          'http_error',
          statusCode: status,
          responseBytes: responseBytes,
          errorCode: err.runtimeType.toString(),
        );
        throw err;
      }
      final tag = response.headers['etag'];
      if (method == 'GET' &&
          tag != null &&
          path.contains('?limit=2000&offset=') &&
          _account == account) {
        if (_pages.length >= 48) _pages.remove(_pages.keys.first);
        _pages[path] = (tag, decoded);
      }
      record('ok', statusCode: status, responseBytes: responseBytes);
      return decoded;
    }
  }

  Future<http.Response> _sendOnce({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required String? body,
    required Duration timeout,
  }) {
    switch (method) {
      case 'GET':
        return _http.get(uri, headers: headers).timeout(timeout);
      case 'POST':
        return _http.post(uri, headers: headers, body: body).timeout(timeout);
      case 'PUT':
        return _http.put(uri, headers: headers, body: body).timeout(timeout);
      case 'PATCH':
        return _http.patch(uri, headers: headers, body: body).timeout(timeout);
      case 'DELETE':
        return _http.delete(uri, headers: headers).timeout(timeout);
      default:
        throw ArgumentError('Unsupported method: $method');
    }
  }

  static Map<String, dynamic> _decodeErrorBody(http.Response response) {
    if (response.bodyBytes.isEmpty) return <String, dynamic>{};
    try {
      final raw = jsonDecode(utf8.decode(response.bodyBytes));
      if (raw is Map) return Map<String, dynamic>.from(raw);
    } catch (_) {}
    return <String, dynamic>{};
  }

  /// 解析 `Retry-After`：整数秒（或小数秒）或 HTTP-date；无法解析返回 null。
  static Duration? _parseRetryAfter(String? raw) {
    if (raw == null) return null;
    final text = raw.trim();
    if (text.isEmpty) return null;
    final seconds = int.tryParse(text);
    if (seconds != null) {
      return seconds <= 0 ? Duration.zero : Duration(seconds: seconds);
    }
    final fractional = double.tryParse(text);
    if (fractional != null) {
      final ms = (fractional * 1000).round();
      return ms <= 0 ? Duration.zero : Duration(milliseconds: ms);
    }
    try {
      final date = HttpDate.parse(text).toUtc();
      final diff = date.difference(DateTime.now().toUtc());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> healthz() => _request('GET', '/healthz');

  Future<Map<String, dynamic>> me() => _request('GET', '/api/me');

  /// 新功能模块的通用 JSON 请求入口（沿用鉴权、超时、重试与错误归一化）。
  /// 页面/模块各自封装路径和返回类型，避免把业务细节继续堆进本文件。
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) => _request(method, path, body: body);

  /// v2.5.2：更新当前成员自定义昵称与头像（所有已认证成员可用）。
  Future<Map<String, dynamic>> updateMyProfile({
    String? name,
    String? avatarBase64,
    String? avatarMime,
    bool clearAvatar = false,
  }) => _request(
    'PATCH',
    '/api/me/profile',
    body: <String, dynamic>{
      if (name != null) 'name': name,
      if (avatarBase64 != null) 'avatar_base64': avatarBase64,
      if (avatarMime != null) 'avatar_mime': avatarMime,
      if (clearAvatar) 'clear_avatar': true,
    },
    timeout: const Duration(seconds: 30),
  );

  /// v2.2 P0：读取单个资源行（`GET /api/:resource/:id`，服务端返回 `{row}`）。
  /// 404 视为行不存在（已删除）返回 null；403/409 等其他非 2xx 仍抛 [ApiException]。
  Future<Map<String, dynamic>?> getResourceRow(
    String resource,
    String id,
  ) async {
    try {
      final res = await _request(
        'GET',
        '/api/$resource/${Uri.encodeComponent(id)}',
      );
      final raw = res['row'];
      if (raw is Map) return Map<String, dynamic>.from(raw);
      if (raw == null && res.containsKey('row')) return null;
      if (res['id'] != null) return Map<String, dynamic>.from(res);
      return null;
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<Map<String, dynamic>> getTodayBriefing() =>
      _request('GET', '/api/briefings/today');

  Future<Map<String, dynamic>> generateBriefing({
    String? city,
    String? province,
    String? district,
    bool includeAiDeals = true,
    List<String>? customTopics,
    List<String>? customUrls,
    int? newsCount,
    bool force = true,
  }) => _request(
    'POST',
    '/api/briefings/generate',
    body: buildBriefingGenerateBody(
      city: city,
      province: province,
      district: district,
      includeAiDeals: includeAiDeals,
      customTopics: customTopics,
      customUrls: customUrls,
      newsCount: newsCount,
      force: force,
    ),
    timeout: const Duration(seconds: 95),
  );

  /// 解析资源列表响应：新协议键名为 `items`，旧协议为 `rows`。
  static List<Map<String, dynamic>> _extractRows(Map<String, dynamic> res) {
    final raw = res['items'] ?? res['rows'];
    if (raw is! List) return <Map<String, dynamic>>[];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  /// 拉取单个资源的完整列表（向后兼容：默认仍走旧 offset 协议，传入 cursor 时
  /// 走键集游标分页直到 has_more=false）。
  Future<List<Map<String, dynamic>>> listResource(
    String resource, {
    int pageSize = 2000,
    String? cursor,
  }) async {
    if (pageSize < 1) throw ArgumentError.value(pageSize, 'pageSize');
    if (cursor != null && cursor.isNotEmpty) {
      final all = <Map<String, dynamic>>[];
      var next = cursor;
      while (true) {
        final res = await _request(
          'GET',
          '/api/$resource?limit=$pageSize&cursor=${Uri.encodeQueryComponent(next)}',
        );
        final rows = _extractRows(res);
        all.addAll(rows);
        final nextCursor = res['next_cursor']?.toString();
        if (res['has_more'] != true ||
            nextCursor == null ||
            nextCursor.isEmpty ||
            nextCursor == next) {
          return all;
        }
        next = nextCursor;
      }
    }
    final all = <Map<String, dynamic>>[];
    final ids = <String>{};
    while (true) {
      final res = await _request(
        'GET',
        '/api/$resource?limit=$pageSize&offset=${all.length}',
      );
      final rows = _extractRows(res);
      for (final row in rows) {
        if (row['id'] != null && !ids.add(row['id'].toString())) {
          throw StateError('分页时数据已变化，请刷新');
        }
      }
      all.addAll(rows);
      final next = res['next_offset'];
      if (next == null) {
        if (!res.containsKey('next_offset') && rows.length >= pageSize) {
          throw StateError('服务器尚未支持完整分页，请更新服务端');
        }
        return all;
      }
      if (rows.isEmpty || next != all.length) throw StateError('分页响应无效');
    }
  }

  /// 单资源增量分页：`GET /api/:resource?after_seq=<afterSeq>&limit=<limit>`。
  ///
  /// 统一返回 `{items: List<Map<String,dynamic>>, has_more: bool,
  /// next_cursor: String?, next_seq: int?}`。若服务端仍是旧 offset 协议
  /// （响应不含 items/has_more/next_cursor/next_seq，仅 rows/next_offset），
  /// 回退到 [listResource] 拉全量并返回 `has_more:false, next_seq:null`，
  /// 保证旧服务端与旧测试桩仍可完整同步。
  Future<Map<String, dynamic>> listResourceAfter(
    String resource,
    int afterSeq, {
    int limit = 500,
    String? cursor,
  }) async {
    final hasCursor = cursor != null && cursor.isNotEmpty;
    final path = hasCursor
        // 服务端拒绝 cursor 与 after_seq 同时传入：带游标续页时只传 cursor。
        ? '/api/$resource?limit=$limit&cursor=${Uri.encodeQueryComponent(cursor)}'
        : '/api/$resource?after_seq=$afterSeq&limit=$limit';
    final res = await _request('GET', path);
    final isKeySetProtocol =
        res.containsKey('has_more') ||
        res.containsKey('next_cursor') ||
        res.containsKey('next_seq') ||
        res.containsKey('items');
    if (!isKeySetProtocol) {
      final rows = await listResource(resource);
      return <String, dynamic>{
        'items': rows,
        'has_more': false,
        'next_cursor': null,
        'next_seq': null,
        // 标记这是旧协议返回的「全量列表」，调用方应整表替换而不是增量合并。
        'legacy': true,
      };
    }
    final items = _extractRows(res);
    final rawNextCursor = res['next_cursor'];
    final nextCursor = rawNextCursor?.toString();
    final rawNextSeq = res['next_seq'];
    final nextSeq = rawNextSeq is num ? rawNextSeq.toInt() : null;
    return <String, dynamic>{
      'items': items,
      'has_more': res['has_more'] == true,
      'next_cursor': (nextCursor == null || nextCursor.isEmpty)
          ? null
          : nextCursor,
      'next_seq': nextSeq,
    };
  }

  /// 批量只读同步拉取（P1-A §7.1/7.2）：`POST /api/sync/pull`。
  /// 归类为只读请求（瞬时错误在预算内重试一次），显式 20s 总预算。
  Future<Map<String, dynamic>> syncPull(
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 20),
  }) => _request(
    'POST',
    '/api/sync/pull',
    body: body,
    kind: ApiRequestKind.read,
    timeout: timeout,
  );

  /// 回收站列表：`GET /api/recycle`（自动跟随 next_cursor 翻完所有页）。
  /// 返回 `{items: [{resource,id,title,summary,deleted_at,updated_at}],
  /// has_more:false, next_cursor:null}`；服务端若用 deletedAt 也会补成 deleted_at。
  Future<Map<String, dynamic>> listRecycleBin() async {
    final all = <Map<String, dynamic>>[];
    String? cursor;
    var guard = 0;
    while (true) {
      if (++guard > 200) break;
      final path = (cursor == null || cursor.isEmpty)
          ? '/api/recycle'
          : '/api/recycle?cursor=${Uri.encodeQueryComponent(cursor)}';
      final res = await _request('GET', path);
      final raw = res['items'] ?? res['rows'];
      final items = raw is List
          ? raw.whereType<Map>().map((e) {
              final m = Map<String, dynamic>.from(e);
              if (m['deleted_at'] == null && m['deletedAt'] != null) {
                m['deleted_at'] = m['deletedAt'];
              }
              return m;
            }).toList()
          : <Map<String, dynamic>>[];
      all.addAll(items);
      final next = res['next_cursor']?.toString();
      if (res['has_more'] != true || next == null || next.isEmpty) {
        return <String, dynamic>{
          'items': all,
          'has_more': false,
          'next_cursor': null,
        };
      }
      cursor = next;
    }
    return <String, dynamic>{
      'items': all,
      'has_more': false,
      'next_cursor': null,
    };
  }

  Future<Map<String, dynamic>> commitAction(Map<String, dynamic> body) =>
      _request('POST', '/api/actions/commit', body: body);

  /// 撤销一次已提交动作（传 commit 返回的 result id）；服务端保留回执，重复撤销幂等
  Future<Map<String, dynamic>> undoAction(String id) =>
      _request('POST', '/api/actions/undo', body: {'id': id});

  /// §10.3.5 部分失败重试：仅重试该批次上次失败的条目（可传 indexes 指定子集）；
  /// 旧服务端无该路由时由调用方回退到逐条重提或提示。
  Future<Map<String, dynamic>> retryActionBatch(
    String batchId, {
    List<int>? indexes,
  }) => _request(
    'POST',
    '/api/actions/batch/${Uri.encodeComponent(batchId)}/retry',
    body: <String, dynamic>{
      if (indexes != null && indexes.isNotEmpty) 'indexes': indexes,
    },
  );

  /// §10.3.5 批量撤销：撤销该批次中所有已提交的结果（逐项隔离失败）。
  Future<Map<String, dynamic>> undoActionBatch(String batchId) => _request(
    'POST',
    '/api/actions/batch/${Uri.encodeComponent(batchId)}/undo',
  );

  Future<Map<String, dynamic>> upsertResource(
    String resource,
    Map<String, dynamic> row,
  ) => _request('PUT', '/api/$resource', body: row);

  Future<Map<String, dynamic>> deleteResource(String resource, String id) =>
      _request('DELETE', '/api/$resource/${Uri.encodeComponent(id)}');

  /// 恢复回收站中的一条记录：`POST /api/:resource/:id/restore`。
  Future<void> restoreResource(String resource, String id) async {
    await _request('POST', '/api/$resource/${Uri.encodeComponent(id)}/restore');
  }

  Future<List<Map<String, dynamic>>> listMembers() async {
    final res = await _request('GET', '/api/members');
    return (res['members'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createMember(
    String name, {
    String role = 'member',
  }) => _request('POST', '/api/members', body: {'name': name, 'role': role});

  Future<Map<String, dynamic>> revokeMember(String id) =>
      _request('DELETE', '/api/members/${Uri.encodeComponent(id)}');

  Future<Map<String, dynamic>> updateMember(
    String id, {
    String? name,
    String? role,
    bool? isActive,
  }) => _request(
    'PATCH',
    '/api/members/${Uri.encodeComponent(id)}',
    body: {'name': ?name, 'role': ?role, 'is_active': ?isActive},
  );

  Future<Map<String, dynamic>> rotateMemberKey(String id) =>
      _request('POST', '/api/members/${Uri.encodeComponent(id)}/rotate-key');

  Future<Map<String, dynamic>> runRules() => _request('POST', '/api/rules/run');

  Future<Map<String, dynamic>> generateWeeklyReport({bool force = true}) =>
      _request(
        'POST',
        '/api/reports/generate',
        // 「生成本周」是显式动作：force=true 按本周最新数据重算并覆盖当周快照；
        // 历史周报仍由服务端保留原文（仅显式传 week_start 时才会重算那周）。
        body: {'force': force},
        timeout: const Duration(seconds: 90),
      );

  Future<Map<String, dynamic>> generateMonthlyInsight() => _request(
    'POST',
    '/api/reports/monthly',
    timeout: const Duration(seconds: 90),
  );

  Future<Map<String, dynamic>> getAppVersion() =>
      _request('GET', '/api/app/version');

  Future<Map<String, dynamic>> trackPackage(
    String trackingNo, {
    String? packageId,
    String? phoneTail,
    String? mobile,
    String? expressCode,
  }) {
    final tail = (phoneTail ?? '').trim();
    final mob = (mobile ?? '').trim();
    final exp = (expressCode ?? '').trim();
    return _request(
      'POST',
      '/api/packages/track',
      body: {
        'tracking_no': trackingNo.trim(),
        'package_id': ?packageId,
        if (RegExp(r'^\d{4}$').hasMatch(tail)) 'phone_tail': tail,
        if (mob.isNotEmpty)
          'mobile': mob
        else if (tail.isNotEmpty)
          'mobile': tail,
        if (exp.isNotEmpty) 'express_code': exp,
      },
      timeout: const Duration(seconds: 20),
    );
  }

  Future<Map<String, dynamic>> getAdminFamilyTransactions() =>
      _request('GET', '/api/admin/family-transactions');

  Future<Map<String, dynamic>> uploadImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/uploads',
    body: {'image_base64': base64Data, 'mime': mime},
    timeout: const Duration(seconds: 30),
  );

  Future<Map<String, dynamic>> recognizeTransactionImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/transactions/recognize-image',
    body: {'image_base64': base64Data, 'mime': mime},
    timeout: const Duration(seconds: 60),
  );

  // ===== v3 P0/P1：AI 对话流式接口 & 导出 / 备份 =====

  Future<Map<String, dynamic>> listAiConversations() =>
      _request('GET', '/api/ai/conversations');

  Future<List<Map<String, dynamic>>> getAiConversation(
    String conversationId,
  ) async {
    final res = await _request(
      'GET',
      '/api/ai/conversations/${Uri.encodeComponent(conversationId)}',
    );
    return (res['messages'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> deleteAiConversation(String conversationId) =>
      _request(
        'DELETE',
        '/api/ai/conversations/${Uri.encodeComponent(conversationId)}',
      );

  /// v1.8.1：可用模型 Profile 列表（脱敏，不含 Key）。
  /// 返回 `{profiles: [...], default_profile_id, llm_configured, member_byok}`。
  /// 旧服务端无该接口（404）或网络异常时返回空 Map：页面回退到「默认模型」旧行为。
  Future<Map<String, dynamic>> listAiModels() async {
    try {
      return await _request(
        'GET',
        '/api/ai/models',
        timeout: const Duration(seconds: 12),
      );
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  /// §10.3：模式 / 三档约束 / 上下文档位能力表（`GET /api/ai/modes`）。
  /// 旧服务端无该接口（404）或网络异常时返回空 Map：页面回退到本地内置规格。
  Future<Map<String, dynamic>> getAiModes() async {
    try {
      return await _request(
        'GET',
        '/api/ai/modes',
        timeout: const Duration(seconds: 8),
      );
    } catch (_) {
      return const <String, dynamic>{};
    }
  }

  /// v1.8.1：把 PDF/TXT/CSV/Markdown/网页链接在服务端轻量提取为纯文本。
  /// body: `{ url?, text?, filename?, mime?, base64? }`
  /// 返回 `{ ok, kind, title, text, chars, truncated, url? }`。
  Future<Map<String, dynamic>> extractAiDocument({
    String? url,
    String? text,
    String? filename,
    String? mime,
    String? base64,
  }) async {
    if (text != null && text.trim().isNotEmpty) {
      _assertCloudTextAllowed(text);
    }
    return _request(
      'POST',
      '/api/ai/extract',
      body: {
        if (url != null && url.trim().isNotEmpty) 'url': url.trim(),
        if (text != null && text.isNotEmpty)
          'text': scrubClientPickupCredentials(text),
        if (filename != null && filename.trim().isNotEmpty)
          'filename': filename.trim(),
        if (mime != null && mime.trim().isNotEmpty) 'mime': mime.trim(),
        if (base64 != null && base64.isNotEmpty) 'base64': base64,
      },
      timeout: const Duration(seconds: 45),
    );
  }

  /// §10.3：本轮追加字段（constraint_level / context_tier）。由 [streamAiChatWithTurn]
  /// 在调用 [streamAiChat] 前置入、流结束后清空；不改动既有 [streamAiChat] 签名，
  /// 兼容旧测试替身与旧调用方。
  Map<String, dynamic> _aiTurnExtra = const <String, dynamic>{};

  /// 当前 pending 的 §10.3 追加请求字段（便于测试替身在不覆写新方法时断言）。
  Map<String, dynamic> get aiTurnExtraBody =>
      Map<String, dynamic>.unmodifiable(_aiTurnExtra);

  /// 已通过本机 OCR 隐私判定、由上传接口返回的聊天图片地址。
  ///
  /// [streamAiChat] 只放行这里登记过的图片；未经 [markChatImageLocallyVerified]
  /// 的地址一律拒绝发送，避免绕过「先本机 OCR、再上传」的门禁。
  final Set<String> _locallyVerifiedChatImages = <String>{};

  /// 登记一张已通过 [checkClientImageForCloud] 本机判定的聊天图片地址。
  void markChatImageLocallyVerified(String imageUrl) {
    final url = imageUrl.trim();
    if (url.isNotEmpty) _locallyVerifiedChatImages.add(url);
  }

  /// SSE 流式对话，逐条 yield 解析后的 JSON 事件：meta / status / reasoning /
  /// delta / replace / tool_call / tool_result / done / error
  Stream<Map<String, dynamic>> streamAiChat({
    required http.Client transport,
    String? conversationId,
    required String message,
    bool webSearch = true,
    bool usePersonalData = true,
    String contextMode = 'auto',
    List<String>? images,
    String? contextReportId,
    String? profileId,
    String? mode,
    List<Map<String, dynamic>>? documents,
    double? temperature,
    int? historyRounds,
  }) {
    final extra = _aiTurnExtra;
    if (images != null && images.isNotEmpty) {
      final unverified = images.where(
        (u) => !_locallyVerifiedChatImages.contains(u.trim()),
      );
      if (unverified.isNotEmpty) {
        throw ApiException(
          422,
          '图片尚未通过本机 OCR 隐私检查，不会发送到云端模型。请移除图片后手动描述内容，或重新选择图片。',
          code: 'client_boundary_blocked_image_unverified',
        );
      }
    }
    final safeMessage = _scrubCloudText(message);
    final safeDocuments = documents == null
        ? null
        : documents
              .map((d) {
                final copy = Map<String, dynamic>.from(d);
                final rawText = copy['text'];
                if (rawText is String) {
                  copy['text'] = _scrubCloudText(rawText);
                }
                return copy;
              })
              .toList(growable: false);
    return _streamAiSse(
      transport: transport,
      path: '/api/ai/chat',
      fallbackErrorMessage: 'AI 请求失败',
      body: {
        if (conversationId != null && conversationId.isNotEmpty)
          'conversation_id': conversationId,
        'message': safeMessage,
        'stream': true,
        'web_search': webSearch,
        'use_personal_data': usePersonalData,
        'context_mode': contextMode,
        if (images != null && images.isNotEmpty) 'images': images,
        // v1.8：携带报告上下文（服务端校验报告归属后注入报告 facts）。
        if (contextReportId != null && contextReportId.trim().isNotEmpty)
          'context_report_id': contextReportId.trim(),
        // v1.8.1：模型 Profile / 工作模式 / 文档直读（省略 = 旧行为）。
        if (profileId != null && profileId.trim().isNotEmpty)
          'profile_id': profileId.trim(),
        if (mode != null && mode.trim().isNotEmpty) 'mode': mode.trim(),
        if (safeDocuments != null && safeDocuments.isNotEmpty)
          'documents': safeDocuments,
        // v1.8.1 会话参数：温度与上下文轮数（省略 = 服务端默认）。
        'temperature': ?temperature,
        'history_rounds': ?historyRounds,
        // §10.3 三档约束 / 上下文档位（仅在通过 streamAiChatWithTurn 指定时附带）。
        ...extra,
      },
    );
  }

  /// §10.3：在既有 [streamAiChat] 基础上附带 `constraint_level` 与 `context_tier`。
  ///
  /// 新参数不加入 [streamAiChat] 的签名，避免破坏既有测试替身/调用方的 override；
  /// 这里通过临时字段传给 `streamAiChat` 的请求体构造，流结束后清理。
  Stream<Map<String, dynamic>> streamAiChatWithTurn({
    required http.Client transport,
    String? conversationId,
    required String message,
    bool webSearch = true,
    bool usePersonalData = true,
    String contextMode = 'auto',
    List<String>? images,
    String? contextReportId,
    String? profileId,
    String? mode,
    List<Map<String, dynamic>>? documents,
    double? temperature,
    int? historyRounds,
    String? constraintLevel,
    String? contextTier,
  }) async* {
    _aiTurnExtra = <String, dynamic>{
      if (constraintLevel != null && constraintLevel.trim().isNotEmpty)
        'constraint_level': constraintLevel.trim(),
      if (contextTier != null && contextTier.trim().isNotEmpty)
        'context_tier': contextTier.trim(),
    };
    try {
      yield* streamAiChat(
        transport: transport,
        conversationId: conversationId,
        message: message,
        webSearch: webSearch,
        usePersonalData: usePersonalData,
        contextMode: contextMode,
        images: images,
        contextReportId: contextReportId,
        profileId: profileId,
        mode: mode,
        documents: documents,
        temperature: temperature,
        historyRounds: historyRounds,
      );
    } finally {
      _aiTurnExtra = const <String, dynamic>{};
    }
  }

  /// 1.4.7：AI 场景规划（plan）SSE 流式接口。
  /// [scene] 取值 auto / meal / budget / week；事件结构与 streamAiChat 相同，
  /// meta / done 额外带 feature:'plan' 与 scene，调用方忽略未知字段即可。
  Stream<Map<String, dynamic>> streamAiPlan({
    required http.Client transport,
    required String goal,
    String scene = 'auto',
    String? conversationId,
  }) {
    final safeGoal = _scrubCloudText(goal);
    return _streamAiSse(
      transport: transport,
      path: '/api/ai/plan',
      fallbackErrorMessage: 'AI 规划请求失败',
      body: {
        'goal': safeGoal,
        'scene': scene,
        'stream': true,
        if (conversationId != null && conversationId.isNotEmpty)
          'conversation_id': conversationId,
      },
    );
  }

  /// 公共 SSE 实现：POST JSON 请求，逐条 yield 解析后的 JSON 事件。
  /// 非 2xx 时尽量取服务端 message/error 文本抛出 ApiException；忽略心跳与非 JSON 行。
  Stream<Map<String, dynamic>> _streamAiSse({
    required http.Client transport,
    required String path,
    required Map<String, dynamic> body,
    required String fallbackErrorMessage,
  }) async* {
    // 最后一道兜底：即使某个调用方绕过了上游检查，也不把受限文本或
    // 未脱敏的取件凭证/手机号编码进真正发送的请求体。
    final payloadCheck = checkClientCloudPayload(body);
    if (payloadCheck.blocked) {
      throw ApiException(
        422,
        payloadCheck.reason ?? '检测到受限内容，已在设备端拦截，不会发往云端模型。',
        code: payloadCheck.reasonCode ?? 'client_boundary_blocked',
      );
    }
    final outboundBody = scrubClientCloudPayload(body);
    final uri = Uri.parse('$_cleanBase$path');
    final req = http.Request('POST', uri)
      ..headers.addAll(_headers)
      ..body = jsonEncode(outboundBody);

    final streamed = await transport
        .send(req)
        .timeout(const Duration(seconds: 90));
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      final raw = await streamed.stream.bytesToString();
      String msg = fallbackErrorMessage;
      try {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        msg = (decoded['message'] ?? decoded['error'] ?? msg).toString();
      } catch (_) {
        if (raw.isNotEmpty) msg = raw.substring(0, raw.length.clamp(0, 200));
      }
      throw ApiException(streamed.statusCode, msg);
    }

    final lines = streamed.stream
        .timeout(const Duration(seconds: 90))
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('data:')) continue;
      final dataStr = trimmed.substring(5).trim();
      if (dataStr.isEmpty || dataStr == '[DONE]') continue;
      try {
        final ev = jsonDecode(dataStr) as Map<String, dynamic>;
        yield ev;
      } catch (_) {
        // 忽略非 JSON 心跳行
      }
    }
  }

  // ===== 1.4.7：AI 助手增强（个人大模型设置 / 批量动作回执） =====

  /// 读取当前成员生效的 AI 配置视图（不含明文 Key，只返回 key_masked）。
  Future<Map<String, dynamic>> getAiSettings() =>
      _request('GET', '/api/ai/settings');

  /// 保存个人 AI 配置。[apiKey] 为空时不下发，表示保持已保存的 Key 不变。
  Future<Map<String, dynamic>> saveAiSettings({
    String? apiKey,
    String? baseUrl,
    String? model,
    bool clearApiKey = false,
  }) => _request(
    'PUT',
    '/api/ai/settings',
    body: {
      if (apiKey != null && apiKey.trim().isNotEmpty) 'api_key': apiKey.trim(),
      if (baseUrl != null) 'base_url': baseUrl.trim(),
      if (model != null) 'model': model.trim(),
      if (clearApiKey) 'clear_api_key': true,
    },
  );

  /// 清除个人 AI 配置（回落到服务端默认 Key / 未配置）。
  Future<Map<String, dynamic>> clearAiSettings() =>
      _request('DELETE', '/api/ai/settings');

  /// 用当前生效配置发起一次真实模型调用做连通性测试；
  /// 服务端 HTTP 200 返回 {ok, model, latency_ms, reply|error}。
  Future<Map<String, dynamic>> testAiSettings() => _request(
    'POST',
    '/api/ai/settings/test',
    body: const <String, dynamic>{},
    timeout: const Duration(seconds: 60),
  );

  /// 批量提交动作（1..20 条），返回 {results:[{index, ok, repeated?, id? , error?}], succeeded, failed}。
  Future<Map<String, dynamic>> commitActionsBatch(
    List<Map<String, dynamic>> items,
  ) => _request(
    'POST',
    '/api/actions/commit',
    body: {'items': items},
    timeout: const Duration(seconds: 45),
  );

  Future<String> exportData({String format = 'json', String? resource}) async {
    final q = resource != null
        ? '?format=$format&resource=${Uri.encodeQueryComponent(resource)}'
        : '?format=$format';
    final uri = Uri.parse('$_cleanBase/api/export$q');
    final res = await _http
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 30));
    final text = utf8.decode(res.bodyBytes);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiException(
        res.statusCode,
        text.substring(0, text.length.clamp(0, 200)),
      );
    }
    return text;
  }

  Future<Map<String, dynamic>> triggerAdminBackup() => _request(
    'POST',
    '/api/admin/backup',
    timeout: const Duration(seconds: 30),
  );

  Future<List<Map<String, dynamic>>> listFamilyMembers() async {
    final res = await _request('GET', '/api/family/members');
    return (res['members'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  Future<List<Map<String, dynamic>>> recognizeCoursesImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) async {
    final res = await _request(
      'POST',
      '/api/courses/recognize-image',
      body: {'image_base64': base64Data, 'mime': mime},
      timeout: const Duration(seconds: 80),
    );
    return (res['courses'] as List<dynamic>? ?? [])
        .cast<Map<String, dynamic>>();
  }

  // ===== 1.4.5：逆地理编码（设备定位联动）+ 通用 AI 识图填表 =====

  /// 设备定位坐标 → 服务端逆地理编码，返回结构化 `{province, city, district, label, source}`。
  Future<Map<String, dynamic>> reverseGeocode({
    required double latitude,
    required double longitude,
  }) => _request(
    'POST',
    '/api/geo/reverse',
    body: {'lat': latitude, 'lng': longitude},
    timeout: const Duration(seconds: 14),
  );

  /// 通用「AI 识图填表」：拍/选一张图片，AI 只提取表单字段，由用户在表单里核对后保存。
  /// [kind] 见服务端 `/api/recognize-image`；返回 `{kind, fields, items?, warnings, model, usage}`。
  Future<Map<String, dynamic>> recognizeFormImage(
    String kind,
    String base64Data, {
    String mime = 'image/jpeg',
  }) {
    if (!isRecognizeKindAllowedForCloud(kind)) {
      throw ApiException(
        422,
        '该图片类型只在本机处理，不会上传云端模型。',
        code: 'client_boundary_blocked_recognize_kind',
      );
    }
    return _request(
      'POST',
      '/api/recognize-image',
      body: {'kind': kind, 'image_base64': base64Data, 'mime': mime},
      timeout: const Duration(seconds: 75),
    );
  }

  // ===== 1.4.9：家庭厨房（菜谱缺料分析 / 缺料转购物清单 / 库存批量入库） =====

  /// 菜谱缺料分析：返回 `{recipe_id, recipe_name, ingredients, missing, ai_used, warnings}`。
  Future<Map<String, dynamic>> analyzeRecipeMissing(
    String recipeId, {
    bool useAi = true,
  }) => _request(
    'GET',
    '/api/kitchen/recipes/${Uri.encodeComponent(recipeId)}/missing?use_ai=${useAi ? 1 : 0}',
  );

  /// 把菜谱缺料加入购物清单；不传 [items] 时由服务端按同一套规则计算缺料。
  /// 返回 `{recipe_id, added, skipped}`。
  Future<Map<String, dynamic>> addMissingToShopping(
    String recipeId, {
    List<Map<String, dynamic>>? items,
    bool useAi = true,
  }) => _request(
    'POST',
    '/api/kitchen/recipes/${Uri.encodeComponent(recipeId)}/add-missing-to-shopping',
    body: {'use_ai': useAi, 'items': ?items},
  );

  /// 库存批量入库（1..50 条）；返回 `{added, skipped, items, errors}`。
  Future<Map<String, dynamic>> addPantryBatch(
    List<Map<String, dynamic>> items,
  ) => _request('POST', '/api/kitchen/pantry/batch', body: {'items': items});

  // ===== 1.5.1：账单导入 / 周期账 / 照片上传 =====

  /// CSV 账单导入；返回 `{imported, skipped, errors}`。
  ///
  /// [associations] 为 B1 逐行显式选择：`{row, action: 'link'|'new'|'skip',
  /// transaction_id?}`；仅 `needs_confirmation` / `conflict` 行需要。
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) => _request(
    'POST',
    '/api/transactions/import',
    body: <String, dynamic>{
      'csv': csv,
      if (associations.isNotEmpty) 'associations': associations,
    },
    timeout: const Duration(seconds: 60),
  );

  /// B1：账单补导服务端预览（只读，不写库、不建事件、不增 hit_count）。
  ///
  /// `POST /api/transactions/import/preview` body `{csv}` → `{summary, rows}`；
  /// 逐行返回 import / duplicate / event / ignored / needs_confirmation /
  /// conflict，以及缺金额、方向不明、转账/退款支付事件、已忽略事件（可取消忽略）、
  /// 已关联事件（可解除错误关联）、同日同额候选与冲突差异。
  Future<Map<String, dynamic>> previewTransactionsCsv(String csv) => _request(
    'POST',
    '/api/transactions/import/preview',
    body: {'csv': csv},
    timeout: const Duration(seconds: 60),
  );

  /// 立即执行一次周期账生成；返回 `{created, skipped}` 等结果。
  Future<Map<String, dynamic>> runRecurringNow() =>
      _request('POST', '/api/recurring/run');

  /// 上传家庭相册照片（base64，默认 image/jpeg，服务端 ≤5MB）；返回 `{filename, url, size}`。
  Future<Map<String, dynamic>> uploadPhoto(
    String imageBase64, {
    String mime = 'image/jpeg',
  }) => _request(
    'POST',
    '/api/uploads/photo',
    body: {'image_base64': imageBase64, 'mime': mime},
    timeout: const Duration(seconds: 30),
  );

  // ===== 1.6：服药打卡依从性 + 余药续方提醒 =====

  /// 当前成员的服药洞察（今日各时段状态 / 7、30 天依从率 / streak / 余药）。
  /// [today] 可选 `YYYY-MM-DD`（北京时间日历日）；不传则用服务端北京时间今天。
  Future<Map<String, dynamic>> getMedicationInsights({String? today}) {
    final q = (today != null && today.isNotEmpty)
        ? '?today=${Uri.encodeQueryComponent(today)}'
        : '';
    return _request('GET', '/api/medication-insights$q');
  }

  /// 打卡某日某时段。幂等：重复打卡返回 `duplicate: true`，不重复计数、不改首次打卡时间。
  Future<Map<String, dynamic>> takeMedicationSlot(
    String medicationId, {
    required String date,
    required String slot,
    String? at,
  }) => _request(
    'POST',
    '/api/medications/${Uri.encodeComponent(medicationId)}/take',
    body: {'date': date, 'slot': slot, 'at': ?at},
  );

  /// 撤销某日某时段打卡。幂等：`removed: false` 表示本来就没有有效打卡。
  Future<Map<String, dynamic>> undoTakenMedicationSlot(
    String medicationId, {
    required String date,
    required String slot,
  }) => _request(
    'DELETE',
    '/api/medications/${Uri.encodeComponent(medicationId)}/take'
        '?date=${Uri.encodeQueryComponent(date)}&slot=${Uri.encodeQueryComponent(slot)}',
  );

  /// 续方补药：累加余量（[addQty] 缺省由服务端按 1 处理），返回 `{ok, added, stock_qty, stock}`。
  Future<Map<String, dynamic>> refillMedication(
    String medicationId, {
    double? addQty,
  }) => _request(
    'POST',
    '/api/medications/${Uri.encodeComponent(medicationId)}/refill',
    body: {'add_qty': ?addQty},
  );

  // ===== v1.7 家庭任务交接 / 今日待核对 / 固定开销 =====

  /// 发起家庭任务交接：`POST /api/task-handoffs` → 201 `{row}`。
  ///
  /// 重复来源（同 `source_type + source_id` 已有待处理交接）时抛出
  /// [ApiException]，其 `statusCode == 409`、`code == 'duplicate'`、`row` 为已存在的行。
  Future<Map<String, dynamic>> createTaskHandoff({
    required String assigneeId,
    required String title,
    String? note,
    String? sourceType,
    String? sourceId,
    String? dueDate,
  }) {
    String? nonBlank(String? v) {
      final t = v?.trim() ?? '';
      return t.isEmpty ? null : t;
    }

    final source = nonBlank(sourceType);
    final srcId = nonBlank(sourceId);
    final due = nonBlank(dueDate);
    final memo = nonBlank(note);
    return _request(
      'POST',
      '/api/task-handoffs',
      body: {
        'assignee_id': assigneeId,
        'title': title.trim(),
        'note': ?memo,
        'source_type': ?source,
        'source_id': ?srcId,
        'due_date': ?due,
      },
    );
  }

  /// 响应交接：`POST /api/task-handoffs/:id/respond` → 200 `{row}`。
  ///
  /// [action] ∈ `accept | decline | withdraw | complete`；[expectedVersion]
  /// 不匹配时抛出 `statusCode == 409`、`code == 'version_conflict'` 且带 `row` 的 [ApiException]。
  Future<Map<String, dynamic>> respondTaskHandoff(
    String id,
    String action,
    int expectedVersion,
  ) => _request(
    'POST',
    '/api/task-handoffs/${Uri.encodeComponent(id)}/respond',
    body: {'action': action, 'expected_version': expectedVersion},
  );

  /// 未来 [days] 天（14/30/60）的固定开销预告。
  Future<Map<String, dynamic>> getFixedCostsUpcoming({int days = 30}) =>
      _request('GET', '/api/fixed-costs/upcoming?days=$days');

  /// 今日待核对：待补金额/待确认入账、疑似重复等。
  Future<Map<String, dynamic>> getReconcileToday() =>
      _request('GET', '/api/reconcile/today');

  /// 固定开销「这一次」的调整：跳过一次 / 改当次金额 / 恢复默认。
  ///
  /// `POST /api/fixed-costs/adjustments` → 200 `{adjustment, replayed}`。
  /// 只调整预测（不生成真实交易、不改规则默认金额）。
  /// 409 `version_conflict`（body 带 `version` / `current`）、409 `idempotency_conflict`、
  /// 403 `forbidden`（他人周期记账规则）、404 `occurrence_not_found` 均以 [ApiException] 抛出。
  Future<Map<String, dynamic>> adjustFixedCost({
    required String key,
    required String action,
    double? amount,
    required int expectedVersion,
    String? idempotencyKey,
  }) {
    final idem = idempotencyKey?.trim() ?? '';
    return _request(
      'POST',
      '/api/fixed-costs/adjustments',
      body: <String, dynamic>{
        'key': key,
        'action': action,
        'amount': ?amount,
        'expected_version': expectedVersion,
        if (idem.isNotEmpty) 'idempotency_key': idem,
      },
    );
  }

  /// 支付事件：补金额 / 确认入账（`POST /api/payment-events/:id/resolve`，幂等）。
  ///
  /// [amountCents] 为 null 表示按事件已有金额与方向确认入账；缺金额会得到 400 `amount_required`。
  /// [association] 仅在 resolve 返回 409 关联候选/冲突后，携带用户明确选择的
  /// `{action: link|new|skip, transaction_id?}` 重试；为 null 时请求体不含该字段。
  Future<Map<String, dynamic>> resolvePaymentEvent(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) => _request(
    'POST',
    '/api/payment-events/${Uri.encodeComponent(id)}/resolve',
    body: <String, dynamic>{
      'amount_cents': ?amountCents,
      if (association != null && association.isNotEmpty)
        'association': association,
    },
  );

  /// 支付事件：忽略（不记账、不生成流水；`POST /api/payment-events/:id/ignore`，幂等）。
  Future<Map<String, dynamic>> ignorePaymentEvent(String id) => _request(
    'POST',
    '/api/payment-events/${Uri.encodeComponent(id)}/ignore',
    body: const <String, dynamic>{},
  );

  /// B1：解除支付事件的错误关联（`POST /api/payment-events/:id/unlink`）。
  /// 若关联交易由该事件自动生成会一并软删并返回 removed_transaction_id；既有交易只解绑。
  Future<Map<String, dynamic>> unlinkPaymentEvent(String id) => _request(
    'POST',
    '/api/payment-events/${Uri.encodeComponent(id)}/unlink',
    body: const <String, dynamic>{},
  );

  /// B1：取消已忽略的支付事件（`POST /api/payment-events/:id/restore`）。
  Future<Map<String, dynamic>> restorePaymentEvent(String id) => _request(
    'POST',
    '/api/payment-events/${Uri.encodeComponent(id)}/restore',
    body: const <String, dynamic>{},
  );

  /// v2.5.15：一次性批量入账已积压的导入 pending 支付事件（`POST /api/payment-events/batch-resolve`）。
  Future<Map<String, dynamic>> batchResolvePaymentEvents({
    String source = 'csv',
  }) => _request(
    'POST',
    '/api/payment-events/batch-resolve',
    body: <String, dynamic>{'source': source},
  );

  /// v2.5.15：读取服务端已持久化的疑似重复账单忽略指纹列表。
  Future<List<String>> getDuplicateIgnores() async {
    final res = await _request('GET', '/api/reconcile/duplicate-ignores');
    final raw = res['fingerprints'];
    if (raw is! List) return const <String>[];
    return raw
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  /// v2.5.15：写入疑似重复账单忽略指纹到服务端（幂等批量）。
  Future<List<String>> addDuplicateIgnores(List<String> fingerprints) async {
    if (fingerprints.isEmpty) return const <String>[];
    final res = await _request(
      'POST',
      '/api/reconcile/duplicate-ignores',
      body: <String, dynamic>{'fingerprints': fingerprints},
    );
    final raw = res['fingerprints'];
    if (raw is! List) return fingerprints;
    return raw
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  /// v2.5.15：取消疑似重复账单忽略（幂等）。
  ///
  /// `DELETE` 不携带请求体（见 `_performRequest`），指纹放 query；返回服务端最新
  /// 的剩余忽略指纹列表。服务端只删除当前成员自己的记录。
  Future<List<String>> removeDuplicateIgnores(List<String> fingerprints) async {
    final cleaned = fingerprints
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (cleaned.isEmpty) return const <String>[];
    final query = cleaned
        .map((e) => 'fingerprints=${Uri.encodeQueryComponent(e)}')
        .join('&');
    final res = await _request(
      'DELETE',
      '/api/reconcile/duplicate-ignores?$query',
    );
    final raw = res['fingerprints'];
    if (raw is! List) {
      // 不把响应缺失当成「全部取消成功」；保留本地状态并让界面提示重试。
      throw StateError('服务端未返回最新忽略列表，请稍后重试');
    }
    return raw
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  /// 确认一笔「待确认账单」（自动记账生成的 `confirm_status='pending'` 流水）。
  ///
  /// 仅更新 `confirm_status='confirmed'`（`PUT /api/transactions`），不改金额与方向。
  Future<Map<String, dynamic>> confirmPendingTransaction(String id) => _request(
    'PUT',
    '/api/transactions',
    body: <String, dynamic>{'id': id, 'confirm_status': 'confirmed'},
  );

  Future<Map<String, dynamic>> getLedgerMerges({String? keptId}) {
    final query = (keptId != null && keptId.trim().isNotEmpty)
        ? '?kept_id=${Uri.encodeQueryComponent(keptId.trim())}'
        : '';
    return _request('GET', '/api/ledger/merges$query');
  }

  Future<Map<String, dynamic>> mergeLedgerRows(
    String keep,
    List<String> remove, {
    Map<String, String>? expectedVersions,
  }) => _request(
    'POST',
    '/api/ledger/merges',
    body: <String, dynamic>{
      'keep': keep,
      'remove': remove,
      if (expectedVersions != null && expectedVersions.isNotEmpty)
        'expected_versions': expectedVersions,
    },
  );

  /// v2.5.23：原子确认单笔待核对流水（服务端条件更新：本人、未删、仍待确认且版本一致；
  /// 服务端疑似重复/冲突结论优先）。旧服务没有该路由时返回 404/405，由调用方回退原链路。
  Future<Map<String, dynamic>> confirmLedgerTransaction(
    String id, {
    String? expectedUpdatedAt,
  }) => _request(
    'POST',
    '/api/ledger/transactions/${Uri.encodeComponent(id)}/confirm',
    body: <String, dynamic>{
      if (expectedUpdatedAt != null && expectedUpdatedAt.trim().isNotEmpty)
        'expected_updated_at': expectedUpdatedAt.trim(),
    },
  );

  Future<Map<String, dynamic>> restoreLedgerRow(String id) =>
      _request('POST', '/api/ledger/merges/${Uri.encodeComponent(id)}/restore');

  /// 账本周期预聚合汇总（服务端 SQL 聚合，不返回原始流水明细）。
  Future<Map<String, dynamic>> getLedgerSummary({
    String? from,
    String? to,
    int? year,
    String scope = 'all',
  }) {
    final qp = <String, String>{
      'scope': scope,
      if (from != null && from.isNotEmpty) 'from': from,
      if (to != null && to.isNotEmpty) 'to': to,
      if (year != null) 'year': '$year',
    };
    final qs = qp.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    return _request('GET', '/api/ledger/summary?$qs');
  }

  /// 账本流水游标分页 + 名称/精确金额/金额区间检索（按 owner_id 隔离，每次默认 30 条）。
  Future<Map<String, dynamic>> getLedgerTransactions({
    bool confirmed = false,
    String? from,
    String? to,
    String scope = 'all',
    String type = 'all',
    String? q,
    double? amount,
    double? minAmount,
    double? maxAmount,
    int limit = 30,
    String? cursor,
  }) {
    final qp = <String, String>{
      'scope': scope,
      'limit': '$limit',
      if (confirmed) 'confirmed': '1',
      if (confirmed) 'offset_minutes': DateTime.now().timeZoneOffset.inMinutes.toString(),
      if (type != 'all') 'type': type,
      if (from != null && from.isNotEmpty) 'from': from,
      if (to != null && to.isNotEmpty) 'to': to,
      if (q != null && q.isNotEmpty) 'q': q,
      if (amount != null) 'amount': '$amount',
      if (minAmount != null) 'min_amount': '$minAmount',
      if (maxAmount != null) 'max_amount': '$maxAmount',
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
    };
    final qs = qp.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    return _request('GET', '/api/ledger/transactions?$qs');
  }
}
