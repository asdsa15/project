// 客户端网络基础（P0-A/P0-B）：请求分类策略、脱敏指标、_request 策略接入测试。
//
// 覆盖：
//  1) classifyRequest / ApiRequestPolicy.forKind / forRequest 的默认试验值与显式超时；
//  2) ApiMetrics 环形缓冲（200 条）、序号、revision、toJson/toSummary、路径模板脱敏；
//  3) ApiException.retryAfter / apiExceptionFromResponse(retryAfter:)；
//  4) 真实本地 HttpServer 下的 _request：
//     - GET 503 重试一次（同 X-Request-Id），指标 attempts=2/retried/outcome=ok；
//     - GET 503 两次 → ApiException(503)，最多重试一次；
//     - POST/PUT 写与 AI 请求 503 不自动重试；
//     - 网络异常重试一次且保留原始异常类型；
//     - 429 Retry-After 可塞进预算 → 等待后重试一次；超出预算 → ApiException.retryAfter；
//     - 429 HTTP-date 解析；写请求 429 绝不重试；
//     - 并发相同 GET 共享在途请求（只打一次服务端），完成后不缓存；
//     - DELETE 仍不发送 Content-Type；路径数字段折叠为 :id。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/api_metrics.dart';
import 'package:lifeos_app/services/api_request_policy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? previousOverrides;

  setUp(() {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    ApiMetrics.instance.clear();
    LifeOsApiClient.resetPages();
  });

  tearDown(() {
    HttpOverrides.global = previousOverrides;
  });

  group('classifyRequest', () {
    test('GET 一律归类为 read（只读可重试）', () {
      expect(classifyRequest('GET', '/api/todos'), ApiRequestKind.read);
      expect(classifyRequest('get', '/api/payments?limit=10'), ApiRequestKind.read);
      expect(classifyRequest('GET', '/api/ai/models'), ApiRequestKind.read);
      expect(classifyRequest('GET', '/api/family/messages'), ApiRequestKind.read);
      expect(classifyRequest('GET', '/healthz'), ApiRequestKind.read);
    });

    test('非 GET 按路径归类，其余为 write', () {
      expect(classifyRequest('POST', '/api/todos'), ApiRequestKind.write);
      expect(classifyRequest('PUT', '/api/todos'), ApiRequestKind.write);
      expect(classifyRequest('PATCH', '/api/todos/1'), ApiRequestKind.write);
      expect(classifyRequest('DELETE', '/api/todos/1'), ApiRequestKind.write);

      expect(
        classifyRequest('POST', '/api/payments/123/resolve'),
        ApiRequestKind.payment,
      );
      expect(
        classifyRequest('POST', '/api/payments'),
        ApiRequestKind.payment,
      );
      expect(
        classifyRequest('POST', '/api/payment-events/1/ignore'),
        ApiRequestKind.payment,
      );

      expect(
        classifyRequest('POST', '/api/family/messages'),
        ApiRequestKind.chat,
      );
      expect(classifyRequest('POST', '/api/chats'), ApiRequestKind.chat);
      expect(
        classifyRequest('POST', '/api/chats/1/messages'),
        ApiRequestKind.chat,
      );

      expect(classifyRequest('POST', '/api/uploads'), ApiRequestKind.fileUpload);
      expect(
        classifyRequest('POST', '/api/uploads/photo'),
        ApiRequestKind.fileUpload,
      );
      expect(
        classifyRequest('POST', '/api/photos'),
        ApiRequestKind.fileUpload,
      );
      expect(
        classifyRequest('POST', '/api/recognize-image'),
        ApiRequestKind.fileUpload,
      );
      expect(
        classifyRequest('POST', '/api/transactions/recognize-image'),
        ApiRequestKind.fileUpload,
      );
      expect(
        classifyRequest('POST', '/api/courses/recognize-image'),
        ApiRequestKind.fileUpload,
      );

      expect(classifyRequest('POST', '/api/ai/chat'), ApiRequestKind.ai);
      expect(classifyRequest('POST', '/api/ai/extract'), ApiRequestKind.ai);
      expect(classifyRequest('POST', '/api/llm/ping'), ApiRequestKind.ai);
      expect(
        classifyRequest('POST', '/api/briefings/generate'),
        ApiRequestKind.ai,
      );
      expect(
        classifyRequest('POST', '/api/reports/generate'),
        ApiRequestKind.ai,
      );
      expect(
        classifyRequest('POST', '/api/summarize'),
        ApiRequestKind.ai,
      );
      expect(
        classifyRequest('POST', '/api/ai/chat?stream=1'),
        ApiRequestKind.ai,
      );
    });
  });

  group('ApiRequestPolicy', () {
    test('各类别默认试验值', () {
      final diagnostic = ApiRequestPolicy.forKind(ApiRequestKind.diagnostic);
      expect(diagnostic.totalBudget, const Duration(seconds: 6));
      expect(diagnostic.connectTimeout, const Duration(seconds: 6));
      expect(diagnostic.maxRetries, 0);
      expect(diagnostic.retryTransient, isFalse);
      expect(diagnostic.reportStages, isTrue);
      expect(diagnostic.kind, ApiRequestKind.diagnostic);

      final read = ApiRequestPolicy.forKind(ApiRequestKind.read);
      expect(read.totalBudget, const Duration(seconds: 20));
      expect(read.maxRetries, 1);
      expect(read.retryTransient, isTrue);
      expect(read.honorRetryAfter, isTrue);
      expect(read.reportStages, isTrue);

      for (final kind in [
        ApiRequestKind.write,
        ApiRequestKind.chat,
        ApiRequestKind.payment,
        ApiRequestKind.fileUpload,
      ]) {
        final p = ApiRequestPolicy.forKind(kind);
        expect(p.totalBudget, const Duration(seconds: 20), reason: kind.name);
        expect(p.maxRetries, 0, reason: kind.name);
        expect(p.retryTransient, isFalse, reason: kind.name);
        expect(p.honorRetryAfter, isFalse, reason: kind.name);
        expect(p.reportStages, isFalse, reason: kind.name);
      }

      final ai = ApiRequestPolicy.forKind(ApiRequestKind.ai);
      expect(ai.totalBudget, const Duration(seconds: 95));
      expect(ai.maxRetries, 0);
      expect(ai.retryTransient, isFalse);
      expect(ai.honorRetryAfter, isFalse);

      final stream = ApiRequestPolicy.forKind(ApiRequestKind.stream);
      expect(stream.maxRetries, 0);
      expect(stream.retryTransient, isFalse);
      expect(stream.honorRetryAfter, isFalse);
    });

    test('forRequest 自动归类与显式 kind / timeout', () {
      final read = ApiRequestPolicy.forRequest(
        method: 'GET',
        path: '/api/todos?limit=10',
      );
      expect(read.kind, ApiRequestKind.read);
      expect(read.totalBudget, const Duration(seconds: 20));

      final write = ApiRequestPolicy.forRequest(
        method: 'PUT',
        path: '/api/todos',
      );
      expect(write.kind, ApiRequestKind.write);
      expect(write.maxRetries, 0);

      final ai = ApiRequestPolicy.forRequest(
        method: 'POST',
        path: '/api/briefings/generate',
      );
      expect(ai.kind, ApiRequestKind.ai);
      expect(ai.totalBudget, const Duration(seconds: 95));
      expect(ai.maxRetries, 0);

      final explicit = ApiRequestPolicy.forRequest(
        method: 'POST',
        path: '/api/briefings/generate',
        explicitTimeout: const Duration(seconds: 42),
      );
      expect(explicit.kind, ApiRequestKind.ai);
      expect(explicit.totalBudget, const Duration(seconds: 42));
      expect(explicit.connectTimeout, const Duration(seconds: 42));
      expect(explicit.maxRetries, 0, reason: '显式超时不能给 AI 写请求带来重试');

      final upload = ApiRequestPolicy.forRequest(
        method: 'POST',
        path: '/api/uploads',
        explicitTimeout: const Duration(seconds: 30),
      );
      expect(upload.kind, ApiRequestKind.fileUpload);
      expect(upload.totalBudget, const Duration(seconds: 30));
      expect(upload.maxRetries, 0);

      final diagnostic = ApiRequestPolicy.forRequest(
        method: 'GET',
        path: '/api/me',
        kind: ApiRequestKind.diagnostic,
      );
      expect(diagnostic.kind, ApiRequestKind.diagnostic);
      expect(diagnostic.totalBudget, const Duration(seconds: 6));
      expect(diagnostic.maxRetries, 0);
    });
  });

  group('ApiMetrics / apiPathTemplate', () {
    test('路径模板：去查询串，数字与 UUID 段折叠为 :id', () {
      expect(apiPathTemplate('/api/todos?limit=2000&offset=0'), '/api/todos');
      expect(apiPathTemplate('/api/todos/123'), '/api/todos/:id');
      expect(
        apiPathTemplate(
          '/api/ai/conversations/550e8400-e29b-41d4-a716-446655440000'
          '?limit=5',
        ),
        '/api/ai/conversations/:id',
      );
      expect(apiPathTemplate('/healthz'), '/healthz');
      expect(
        apiPathTemplate('/api/medications/take?date=2026-12-21&slot=am'),
        '/api/medications/take',
      );
      expect(apiPathTemplate('/api/todos/42/notes#frag'), '/api/todos/:id/notes');
      expect(apiPathTemplate(''), '/');
      expect(apiPathTemplate('/api/todos/abc'), '/api/todos/abc');
    });

    test('环形缓冲保存最近 200 条，revision 递增，clear 清空', () {
      final metrics = ApiMetrics.instance;
      expect(metrics.capacity, 200);
      expect(metrics.recent(), isEmpty);
      final rev0 = metrics.revision.value;
      for (var i = 0; i < 205; i++) {
        metrics.record(
          ApiMetricEntry(
            requestId: 'r-$i',
            method: 'GET',
            pathTemplate: '/api/todos',
            kind: ApiRequestKind.read,
            durationMs: i,
            statusCode: 200,
            outcome: 'ok',
          ),
        );
      }
      expect(metrics.recent().length, 200);
      expect(metrics.recent(limit: 1000).length, 200);
      expect(metrics.revision.value, greaterThan(rev0));

      final newest = metrics.recent(limit: 3);
      expect(newest.map((e) => e.durationMs).toList(), [204, 203, 202]);
      expect(newest.first.seq, 205);
      expect(newest.first.requestId, 'r-204');
      expect(metrics.recent(limit: 0), isEmpty);
      expect(
        metrics.recent().last.durationMs,
        5,
        reason: '最早保留的第 5 条（i=0..4 已被挤出）',
      );

      final json = newest.first.toJson();
      expect(json['requestId'], 'r-204');
      expect(json['method'], 'GET');
      expect(json['pathTemplate'], '/api/todos');
      expect(json['kind'], 'read');
      expect(json['attempts'], 1);
      expect(json['retried'], isFalse);
      expect(json['statusCode'], 200);
      expect(json['requestBytes'], 0);
      expect(json['responseBytes'], 0);
      expect(json['durationMs'], 204);
      expect(json['outcome'], 'ok');
      expect(json['errorCode'], isNull);

      final summary = newest.first.toSummary();
      expect(summary, contains('GET'));
      expect(summary, contains('/api/todos'));
      expect(summary, contains('ok'));

      metrics.clear();
      expect(metrics.recent(), isEmpty);
      expect(metrics.revision.value, greaterThan(rev0));
    });

    test('toSummary 包含 outcome / errorCode / attempts / retried', () {
      const entry = ApiMetricEntry(
        requestId: 'r-1',
        method: 'POST',
        pathTemplate: '/api/todos',
        kind: ApiRequestKind.write,
        attempts: 2,
        retried: true,
        statusCode: 503,
        requestBytes: 12,
        responseBytes: 34,
        durationMs: 150,
        outcome: 'server_error',
        errorCode: 'unavailable',
      );
      final summary = entry.toSummary();
      expect(summary, contains('server_error'));
      expect(summary, contains('unavailable'));
      expect(summary, contains('attempt=2'));
      expect(summary, contains('retried'));
      expect(summary, contains('503'));
    });
  });

  group('ApiException.retryAfter', () {
    test('构造与 apiExceptionFromResponse 支持 retryAfter，保持旧字段/toString', () {
      final plain = ApiException(400, '参数错误');
      expect(plain.statusCode, 400);
      expect(plain.message, '参数错误');
      expect(plain.code, isNull);
      expect(plain.row, isNull);
      expect(plain.retryAfter, isNull);
      expect(plain.toString(), 'HTTP 400: 参数错误');

      final limited = ApiException(
        429,
        '慢点',
        code: 'rate_limited',
        retryAfter: const Duration(seconds: 3),
      );
      expect(limited.retryAfter, const Duration(seconds: 3));
      expect(limited.toString(), 'HTTP 429 (rate_limited): 慢点');

      final parsed = apiExceptionFromResponse(
        429,
        {'error': 'rate_limited', 'message': '请求过于频繁'},
        retryAfter: const Duration(seconds: 5),
      );
      expect(parsed.statusCode, 429);
      expect(parsed.code, 'rate_limited');
      expect(parsed.message, '请求过于频繁');
      expect(parsed.retryAfter, const Duration(seconds: 5));
      expect(
        apiExceptionFromResponse(400, {'message': 'x'}).retryAfter,
        isNull,
      );
    });
  });

  group('_request 接入策略（真实本地 HttpServer）', () {
    Future<HttpServer> startServer(
      Future<void> Function(HttpRequest req) handler,
    ) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        try {
          await handler(req);
        } catch (_) {
          try {
            req.response.statusCode = 500;
            await req.response.close();
          } catch (_) {}
        }
      });
      addTearDown(() => server.close(force: true));
      return server;
    }

    LifeOsApiClient clientFor(HttpServer server, {String apiKey = 'secret-key'}) =>
        LifeOsApiClient(
          baseUrl: 'http://127.0.0.1:${server.port}',
          apiKey: apiKey,
        );

    void jsonResponse(
      HttpResponse res,
      int status,
      Map<String, dynamic> body, {
      Map<String, String> headers = const {},
    }) {
      res.statusCode = status;
      res.headers.contentType = ContentType.json;
      headers.forEach(res.headers.set);
      res.write(jsonEncode(body));
    }

    test('GET 503 重试一次后成功：复用 X-Request-Id，指标记录 attempts/retried/模板', () async {
      var hits = 0;
      final requestIds = <String>[];
      final server = await startServer((req) async {
        hits++;
        requestIds.add(req.headers.value('x-request-id') ?? '');
        if (hits == 1) {
          jsonResponse(req.response, 503, {
            'error': 'unavailable',
            'message': '服务暂时不可用',
          });
        } else {
          jsonResponse(req.response, 200, {
            'items': [],
            'has_more': false,
            'next_cursor': null,
            'next_seq': 0,
          });
        }
        await req.response.close();
      });

      final res = await clientFor(server).listResourceAfter('todos', 42, limit: 10);
      expect(res['items'], isEmpty);
      expect(hits, 2);
      expect(requestIds[0], isNotEmpty);
      expect(requestIds[1], requestIds[0], reason: '重试必须复用同一 request id');

      final entries = ApiMetrics.instance.recent();
      expect(entries, hasLength(1));
      final e = entries.single;
      expect(e.method, 'GET');
      expect(e.kind, ApiRequestKind.read);
      expect(e.pathTemplate, '/api/todos');
      expect(e.requestId, requestIds[0]);
      expect(e.attempts, 2);
      expect(e.retried, isTrue);
      expect(e.statusCode, 200);
      expect(e.outcome, 'ok');
      expect(e.errorCode, isNull);
      expect(e.requestBytes, 0);
      expect(e.responseBytes, greaterThan(0));
      expect(e.durationMs, greaterThanOrEqualTo(0));

      final dump = jsonEncode(e.toJson());
      expect(dump.contains('secret-key'), isFalse);
      expect(dump.contains('after_seq'), isFalse);
      expect(dump.contains('limit=10'), isFalse);
      expect(e.toSummary().contains('secret-key'), isFalse);
    });

    test('GET 连续 503：最多重试一次后抛 ApiException(503)，指标 outcome=server_error', () async {
      var hits = 0;
      final requestIds = <String>[];
      final server = await startServer((req) async {
        hits++;
        requestIds.add(req.headers.value('x-request-id') ?? '');
        jsonResponse(req.response, 503, {
          'error': 'unavailable',
          'message': '忙',
        });
        await req.response.close();
      });

      ApiException? caught;
      try {
        await clientFor(server).me();
      } on ApiException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.statusCode, 503);
      expect(caught.code, 'unavailable');
      expect(caught.message, '忙');
      expect(hits, 2);
      expect(requestIds[1], requestIds[0]);

      final e = ApiMetrics.instance.recent().single;
      expect(e.method, 'GET');
      expect(e.kind, ApiRequestKind.read);
      expect(e.pathTemplate, '/api/me');
      expect(e.attempts, 2);
      expect(e.retried, isTrue);
      expect(e.statusCode, 503);
      expect(e.outcome, 'server_error');
      expect(e.errorCode, 'unavailable');
    });

    test('写请求（PUT）与 AI（POST /api/briefings/generate）503 绝不自动重试', () async {
      final seenPaths = <String>[];
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        seenPaths.add('${req.method} ${req.uri.path}');
        // 消费请求体，避免连接复用异常。
        await req.drain<void>();
        jsonResponse(req.response, 503, {
          'error': 'unavailable',
          'message': '服务暂时不可用',
        });
        await req.response.close();
      });
      final client = clientFor(server);

      ApiException? putErr;
      try {
        await client.upsertResource('todos', {'id': 't1', 'title': 'x'});
      } on ApiException catch (e) {
        putErr = e;
      }
      expect(putErr, isNotNull);
      expect(putErr!.statusCode, 503);
      expect(hits, 1, reason: '写请求不得自动重试');

      var putMetric = ApiMetrics.instance.recent().single;
      expect(putMetric.method, 'PUT');
      expect(putMetric.kind, ApiRequestKind.write);
      expect(putMetric.attempts, 1);
      expect(putMetric.retried, isFalse);
      expect(putMetric.outcome, 'server_error');
      expect(putMetric.requestBytes, greaterThan(0));
      expect(putMetric.pathTemplate, '/api/todos');

      ApiException? aiErr;
      try {
        await client.generateBriefing();
      } on ApiException catch (e) {
        aiErr = e;
      }
      expect(aiErr, isNotNull);
      expect(aiErr!.statusCode, 503);
      expect(hits, 2, reason: 'AI 生成请求不得自动重试');
      expect(seenPaths, ['PUT /api/todos', 'POST /api/briefings/generate']);
      putMetric = ApiMetrics.instance.recent().first;
      expect(putMetric.kind, ApiRequestKind.ai);
      expect(putMetric.attempts, 1);
      expect(putMetric.retried, isFalse);
      expect(putMetric.pathTemplate, '/api/briefings/generate');
    });

    test('网络异常：GET 重试一次后仍失败并保留原始异常类型；指标 attempts=2 network_error', () async {
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        // 直接断开连接，模拟网络中断。
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });

      Object? caught;
      try {
        await clientFor(server).me();
      } catch (e) {
        caught = e;
      }
      expect(
        caught,
        anyOf(
          isA<http.ClientException>(),
          isA<SocketException>(),
          isA<HttpException>(),
        ),
        reason: '最终失败应保留原始异常类型，不包装成 ApiException',
      );
      expect(hits, 2, reason: 'GET 读请求对网络异常重试一次');
      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'network_error');
      expect(e.statusCode, isNull);
      expect(e.attempts, 2);
      expect(e.retried, isTrue);
      expect(e.errorCode, caught.runtimeType.toString());
    });

    test('POST 网络异常不重试', () async {
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.destroy();
      });

      await expectLater(
        clientFor(server).upsertResource('todos', {'id': 't1'}),
        throwsA(isA<Object>()),
      );
      expect(hits, 1);
      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'network_error');
      expect(e.attempts, 1);
      expect(e.retried, isFalse);
      expect(e.kind, ApiRequestKind.write);
    });

    test('429 Retry-After 等待可塞进剩余预算：等待后重试一次并成功', () async {
      var hits = 0;
      final requestIds = <String>[];
      final server = await startServer((req) async {
        hits++;
        requestIds.add(req.headers.value('x-request-id') ?? '');
        if (hits == 1) {
          jsonResponse(
            req.response,
            429,
            {'error': 'rate_limited', 'message': '慢点'},
            headers: {'retry-after': '1'},
          );
        } else {
          jsonResponse(req.response, 200, {'version': '2.0.0'});
        }
        await req.response.close();
      });

      final sw = Stopwatch()..start();
      final res = await clientFor(server).getAppVersion();
      sw.stop();
      expect(res['version'], '2.0.0');
      expect(hits, 2);
      expect(requestIds[1], requestIds[0]);
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(900));

      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'ok');
      expect(e.attempts, 2);
      expect(e.retried, isTrue);
      expect(e.statusCode, 200);
    });

    test('429 Retry-After 超出剩余预算：不重试，抛 ApiException 并带 retryAfter（秒数）', () async {
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        jsonResponse(
          req.response,
          429,
          {'error': 'rate_limited', 'message': '请求过于频繁'},
          headers: {'retry-after': '30'},
        );
        await req.response.close();
      });

      ApiException? caught;
      try {
        await clientFor(server).me();
      } on ApiException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.statusCode, 429);
      expect(caught.code, 'rate_limited');
      expect(caught.message, '请求过于频繁');
      expect(caught.retryAfter, const Duration(seconds: 30));
      expect(hits, 1, reason: 'Retry-After 等待超过总预算，不应重试');

      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'rate_limited');
      expect(e.statusCode, 429);
      expect(e.attempts, 1);
      expect(e.retried, isFalse);
      expect(e.errorCode, 'rate_limited');
    });

    test('429 Retry-After 为 HTTP-date 时解析为等待时长', () async {
      final server = await startServer((req) async {
        jsonResponse(
          req.response,
          429,
          {'error': 'rate_limited', 'message': '稍后再试'},
          headers: {
            'retry-after': HttpDate.format(
              DateTime.now().toUtc().add(const Duration(hours: 1)),
            ),
          },
        );
        await req.response.close();
      });

      ApiException? caught;
      try {
        await clientFor(server).me();
      } on ApiException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.statusCode, 429);
      expect(caught.retryAfter, isNotNull);
      expect(
        caught.retryAfter!.inMinutes,
        inInclusiveRange(59, 60),
      );
    });

    test('写请求收到 429：绝不重试也不等待，ApiException 带 retryAfter', () async {
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        await req.drain<void>();
        jsonResponse(
          req.response,
          429,
          {'error': 'rate_limited', 'message': '慢点'},
          headers: {'retry-after': '1'},
        );
        await req.response.close();
      });

      final sw = Stopwatch()..start();
      ApiException? caught;
      try {
        await clientFor(server).upsertResource('todos', {'id': 't1'});
      } on ApiException catch (e) {
        caught = e;
      }
      sw.stop();
      expect(caught, isNotNull);
      expect(caught!.statusCode, 429);
      expect(caught.retryAfter, const Duration(seconds: 1));
      expect(hits, 1, reason: '写请求收到 429 不得回放');
      expect(sw.elapsedMilliseconds, lessThan(900));

      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'rate_limited');
      expect(e.kind, ApiRequestKind.write);
      expect(e.attempts, 1);
      expect(e.retried, isFalse);
    });

    test('并发相同 GET 共享一个在途请求（不缓存结果）：两次逻辑调用只打一次服务端', () async {
      var hits = 0;
      final server = await startServer((req) async {
        hits++;
        await req.drain<void>();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        jsonResponse(req.response, 200, {
          'member': {'id': 'u1', 'role': 'member', 'name': '测试'},
        });
        await req.response.close();
      });
      final client = clientFor(server);

      final f1 = client.me();
      final f2 = client.me();
      final results = await Future.wait([f1, f2]);
      expect(hits, 1, reason: '并发相同 GET 应共享在途请求');
      expect(
        (results[0]['member'] as Map)['id'],
        (results[1]['member'] as Map)['id'],
      );
      expect(ApiMetrics.instance.recent(), hasLength(1));
      expect(ApiMetrics.instance.recent().single.pathTemplate, '/api/me');

      // 完成后不缓存结果：顺序再请求一次会重新打服务端。
      final again = await client.me();
      expect(again['member'], isNotNull);
      expect(hits, 2);
      expect(ApiMetrics.instance.recent(), hasLength(2));
      expect(ApiMetrics.instance.recent().first.requestId,
          isNot(ApiMetrics.instance.recent().last.requestId));
      expect(LifeOsApiClient(baseUrl: client.baseUrl, apiKey: client.apiKey).fullUrl('/x'),
          '${client.baseUrl}/x');
    });

    test('DELETE 保持只带鉴权头（无 Content-Type），路径数字段进指标时折叠为 :id', () async {
      String? contentType;
      String? apiKeyHeader;
      String? requestId;
      final server = await startServer((req) async {
        contentType = req.headers.contentType?.mimeType;
        apiKeyHeader = req.headers.value('x-api-key');
        requestId = req.headers.value('x-request-id');
        await req.drain<void>();
        jsonResponse(req.response, 200, {'ok': true});
        await req.response.close();
      });

      final res = await clientFor(server).deleteResource('todos', '123');
      expect(res['ok'], isTrue);
      expect(contentType, isNull, reason: 'DELETE 不应带 Content-Type: application/json');
      expect(apiKeyHeader, 'secret-key');
      expect(requestId, isNotNull);

      final e = ApiMetrics.instance.recent().single;
      expect(e.method, 'DELETE');
      expect(e.kind, ApiRequestKind.write);
      expect(e.pathTemplate, '/api/todos/:id');
      expect(e.statusCode, 200);
      expect(e.outcome, 'ok');
    });

    test('响应格式异常（2xx 非 JSON 对象）与旧约定一致', () async {
      final server = await startServer((req) async {
        req.response.statusCode = 200;
        req.response.write('[1,2,3]');
        await req.response.close();
      });

      ApiException? caught;
      try {
        await clientFor(server).me();
      } on ApiException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.statusCode, 200);
      expect(caught.message, '响应格式异常');
      final e = ApiMetrics.instance.recent().single;
      expect(e.outcome, 'http_error');
      expect(e.statusCode, 200);
    });
  });
}
