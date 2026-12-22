// ConnectionProbe（P0-A §3.2.1）测试：用本机真实 HttpServer 验证只读探测行为。
//
// 覆盖：
//  1) 成功：带 version/instance/buildDate，elapsedMs>=0，请求不带 X-API-Key，只访问 /healthz；
//  2) healthz 无 version 时回退 /api/app/version（同样不带 Key）；
//  3) 3xx 重定向不被跟随（第二跳路径不命中）；
//  4) 超时返回 failureKind=timeout；
//  5) 非法 URL 不发任何请求；
//  6) 非 2xx 返回 http_status；非 JSON 对象返回 invalid_response；
//  7) 临时客户端在结束后被 close。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/services/connection_probe.dart';

class _ClosingClient extends http.BaseClient {
  _ClosingClient(this._inner, this._onClose);
  final http.Client _inner;
  final void Function() _onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    _onClose();
    _inner.close();
  }
}

void main() {
  HttpOverrides? previousOverrides;

  setUp(() {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });

  tearDown(() {
    HttpOverrides.global = previousOverrides;
  });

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

  test('成功：返回 version/instance/buildDate，不带 X-API-Key，只访问 /healthz', () async {
    final paths = <String>[];
    final apiKeys = <String?>[];
    final accepts = <String?>[];
    final server = await startServer((req) async {
      paths.add(req.uri.path);
      apiKeys.add(req.headers.value('x-api-key'));
      accepts.add(req.headers.value('accept'));
      req.response.headers.contentType = ContentType.json;
      req.response.statusCode = 200;
      req.response.write(
        jsonEncode({
          'ok': true,
          'version': '1.6.0',
          'instance': 'inst-a',
          'build_date': '2026-12-20',
        }),
      );
      await req.response.close();
    });

    var closed = 0;
    final result = await ConnectionProbe.probe(
      '  http://127.0.0.1:${server.port}///  ',
      clientFactory: () => _ClosingClient(http.Client(), () => closed++),
    );

    expect(result.ok, isTrue);
    expect(result.failureKind, isNull);
    expect(result.statusCode, isNull);
    expect(result.version, '1.6.0');
    expect(result.instance, 'inst-a');
    expect(result.buildDate, '2026-12-20');
    expect(result.baseUrl, 'http://127.0.0.1:${server.port}');
    expect(result.elapsedMs, greaterThanOrEqualTo(0));
    expect(result.message, isNotEmpty);

    expect(paths, ['/healthz']);
    expect(apiKeys, [null], reason: '探测请求绝不能携带 X-API-Key');
    expect(accepts.single, contains('application/json'));
    expect(closed, 1, reason: '临时客户端必须在结束后 close');
  });

  test('healthz 无 version 时回退 /api/app/version（同样不带 Key）', () async {
    final seen = <String>[];
    final apiKeys = <String?>[];
    final server = await startServer((req) async {
      seen.add(req.uri.path);
      apiKeys.add(req.headers.value('x-api-key'));
      req.response.headers.contentType = ContentType.json;
      req.response.statusCode = 200;
      if (req.uri.path == '/healthz') {
        req.response.write(jsonEncode({'ok': true}));
      } else if (req.uri.path == '/api/app/version') {
        req.response.write(
          jsonEncode({
            'version': '2.0.0',
            'build_date': '2026-12-21',
            'instance': 'srv-1',
          }),
        );
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
    );

    expect(result.ok, isTrue);
    expect(result.version, '2.0.0');
    expect(result.buildDate, '2026-12-21');
    expect(result.instance, 'srv-1');
    expect(seen, ['/healthz', '/api/app/version']);
    expect(apiKeys, [null, null]);
  });

  test('healthz 无 version 且版本接口 500：仍视为连接成功，version 为空', () async {
    final server = await startServer((req) async {
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/healthz') {
        req.response.statusCode = 200;
        req.response.write(jsonEncode({'ok': true}));
      } else {
        req.response.statusCode = 500;
        req.response.write(jsonEncode({'message': 'boom'}));
      }
      await req.response.close();
    });

    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
    );

    expect(result.ok, isTrue);
    expect(result.failureKind, isNull);
    expect(result.version, isNull);
  });

  test('3xx 重定向不跟随：返回 redirect，第二跳路径不命中', () async {
    final hits = <String>[];
    final server = await startServer((req) async {
      hits.add(req.uri.path);
      if (req.uri.path == '/healthz') {
        req.response.statusCode = 302;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${req.connectionInfo!.localPort}/elsewhere',
        );
        await req.response.close();
      } else {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'version': '9.9.9'}));
        await req.response.close();
      }
    });

    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
    );

    expect(result.ok, isFalse);
    expect(result.failureKind, 'redirect');
    expect(result.statusCode, 302);
    expect(result.message, contains('redirect'));
    expect(hits, ['/healthz'], reason: '探测不能跟随重定向到第二跳');
  });

  test('慢响应超过 timeout 预算：返回 timeout', () async {
    final server = await startServer((req) async {
      await Future<void>.delayed(const Duration(seconds: 3));
      req.response.statusCode = 200;
      req.response.write('{"version":"1.0.0"}');
      await req.response.close();
    });

    final sw = Stopwatch()..start();
    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
      timeout: const Duration(milliseconds: 300),
    );
    sw.stop();

    expect(result.ok, isFalse);
    expect(result.failureKind, 'timeout');
    expect(result.statusCode, isNull);
    expect(result.elapsedMs, greaterThanOrEqualTo(250));
    expect(sw.elapsedMilliseconds, lessThan(2500));
  });

  test('非法 URL：返回 invalid_url 且不发任何请求', () async {
    var hits = 0;
    final server = await startServer((req) async {
      hits++;
      req.response.statusCode = 200;
      await req.response.close();
    });
    final badUrls = <String>[
      '',
      '   ',
      'not a url',
      'ftp://127.0.0.1:${server.port}',
      'http://',
      'http://user:pass@127.0.0.1:${server.port}',
      '127.0.0.1:${server.port}',
    ];
    for (final url in badUrls) {
      final result = await ConnectionProbe.probe(url);
      expect(result.ok, isFalse, reason: 'url=$url');
      expect(result.failureKind, 'invalid_url', reason: 'url=$url');
      expect(result.elapsedMs, 0, reason: 'url=$url');
    }
    expect(hits, 0);
  });

  test('非 2xx 返回 http_status 与状态码', () async {
    final server = await startServer((req) async {
      req.response.statusCode = 500;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'message': 'internal'}));
      await req.response.close();
    });

    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
    );

    expect(result.ok, isFalse);
    expect(result.failureKind, 'http_status');
    expect(result.statusCode, 500);
  });

  test('2xx 但响应不是 JSON 对象：返回 invalid_response', () async {
    var body = 'not-json';
    final server = await startServer((req) async {
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(body);
      await req.response.close();
    });

    var result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
    );
    expect(result.ok, isFalse);
    expect(result.failureKind, 'invalid_response');
    expect(result.statusCode, 200);

    body = '[1,2,3]';
    result = await ConnectionProbe.probe('http://127.0.0.1:${server.port}');
    expect(result.ok, isFalse);
    expect(result.failureKind, 'invalid_response');
  });

  test('连接被中断：返回 network', () async {
    final server = await startServer((req) async {
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.destroy();
    });

    final result = await ConnectionProbe.probe(
      'http://127.0.0.1:${server.port}',
      timeout: const Duration(seconds: 2),
    );

    expect(result.ok, isFalse);
    expect(result.failureKind, 'network');
    expect(result.statusCode, isNull);
  });
}
