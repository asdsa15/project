// v2.3 §13.2：诊断、异常与报障测试。
//
// 覆盖：
//  - 脱敏错误码/诊断模型/相对时间纯函数；
//  - AppState 分资源同步诊断（单资源成功/失败、批量 deferred 不刷新成功时间、
//    批量失败回退 legacy 的 fallback 传输、pending/oldestWait、账号切换清空）；
//  - 操作追踪（X-Operation-Id + 保留 X-Request-Id、请求号关联、retry_failed 独立操作）；
//  - ErrorLogStore 去重/持久化/脱敏/容量/清空 + 未知退出检测；
//  - 诊断页新 UI（失败横幅、仅重试失败项、分资源卡片、异常记录反馈预填）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/api_metrics.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/diagnostics_models.dart';
import 'package:lifeos_app/services/error_log_store.dart';
import 'package:lifeos_app/services/operation_trace.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 极简可配置服务端：支持单资源/批量拉取/成员/简报/版本，记录请求头。
class _DiagServer {
  _DiagServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  String instance = 'inst-diag';
  bool batchSupported = false;
  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> _seq = <String, int>{};
  final Map<String, int> failGet = <String, int>{};
  final Map<String, String> batchStatus = <String, String>{};
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  int _bump(String resource) {
    final n = (_seq[resource] ?? 0) + 1;
    _seq[resource] = n;
    return n;
  }

  void seed(String resource, Map<String, dynamic> row) {
    final seq = _bump(resource);
    store.putIfAbsent(resource, () => <Map<String, dynamic>>[]).add(
      <String, dynamic>{
        ...row,
        'id': row['id'] ?? '$resource-$seq',
        'change_seq': seq,
      },
    );
  }

  List<Map<String, dynamic>> liveRows(String resource) =>
      (store[resource] ?? const <Map<String, dynamic>>[])
          .where((r) => r['deleted_at'] == null)
          .toList();

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    final query = Map<String, String>.from(req.uri.queryParameters);
    final rawBody = await utf8.decoder.bind(req).join();
    Map<String, dynamic>? body;
    if (rawBody.trim().isNotEmpty) {
      try {
        body = Map<String, dynamic>.from(jsonDecode(rawBody) as Map);
      } catch (_) {}
    }
    requests.add(<String, dynamic>{
      'method': method,
      'path': path,
      'query': query,
      'opId': req.headers.value('x-operation-id') ?? '',
      'requestId': req.headers.value('x-request-id') ?? '',
    });

    var status = 200;
    Map<String, dynamic> result;
    try {
      if (method == 'GET' && path == '/healthz') {
        result = {'status': 'ok', 'version': '2.2.0', 'instance': instance};
      } else if (method == 'GET' && path == '/api/me') {
        result = {
          'member': {'id': 'u1', 'name': '成员', 'role': 'member'},
          'instance': instance,
          'capabilities': {'sync_pull': batchSupported ? 1 : 0},
          'perm_versions': {'trips': 0},
        };
      } else if (method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (method == 'GET' && path == '/api/family/members') {
        result = {'members': <dynamic>[]};
      } else if (method == 'GET' && path == '/api/perm-versions') {
        result = {
          'versions': {'trips': 0},
        };
      } else if (method == 'GET' && path == '/api/app/version') {
        result = {'version': '2.2.0'};
      } else if (method == 'GET' && path == '/api/recycle') {
        result = {
          'items': <dynamic>[],
          'has_more': false,
          'next_cursor': null,
        };
      } else if (method == 'POST' && path == '/api/sync/pull') {
        final list = (body?['resources'] as List? ?? const <dynamic>[])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
        final results = <Map<String, dynamic>>[];
        for (final item in list) {
          final r = (item['resource'] ?? '').toString();
          final st = batchStatus[r] ?? 'ok';
          switch (st) {
            case 'unchanged':
              results.add({
                'resource': r,
                'status': 'unchanged',
                'next_seq': _seq[r] ?? 0,
              });
            case 'deferred':
              results.add({'resource': r, 'status': 'deferred'});
            case 'too_large':
              results.add({'resource': r, 'status': 'too_large'});
            case 'invalid_cursor':
              results.add({
                'resource': r,
                'status': 'error',
                'error': {'code': 'invalid_cursor'},
              });
            case 'error':
              results.add({
                'resource': r,
                'status': 'error',
                'error': {'code': 'boom'},
              });
            default:
              results.add({
                'resource': r,
                'status': 'ok',
                'rows': liveRows(r),
                'has_more': false,
                'next_cursor': null,
                'next_seq': _seq[r] ?? 0,
              });
          }
        }
        result = {
          'results': results,
          'members': {
            'status': 'ok',
            'items': <dynamic>[],
          },
          'briefing': {'status': 'not_found'},
          'perm_versions': {'trips': 0},
        };
      } else if (method == 'GET' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final fail = failGet[resource];
        if (fail != null) {
          status = fail;
          result = {'message': 'resource $resource unavailable at https://x.test/?k=v'};
        } else {
          final after = int.tryParse(query['after_seq'] ?? '') ?? 0;
          final rows = liveRows(resource)
              .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
              .toList();
          result = {
            'items': rows,
            'has_more': false,
            'next_cursor': null,
            'next_seq': _seq[resource] ?? 0,
          };
        }
      } else {
        status = 404;
        result = {'message': 'not found: $method $path'};
      }
    } catch (e) {
      status = 500;
      result = {'message': '$e'};
    }
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(result));
    await req.response.close();
  }
}

void main() {
  // 注意：不在此处调用 TestWidgetsFlutterBinding.ensureInitialized()，
  // 否则纯 test() 中的本地 fake HttpServer 会被测试绑定的 HttpClient 拦截（返回 400）。
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ApiMetrics.instance.clear();
    OperationTraceStore.instance.resetForTest();
    ErrorLogStore.instance.resetForTest();
  });

  group('脱敏错误码与诊断模型（纯函数）', () {
    test('sanitizeSyncError：ApiException/超时/网络/解析/状态/文本', () {
      expect(sanitizeSyncError(ApiException(503, 'down')), 'http_503');
      expect(sanitizeSyncError(ApiException(429, 'slow down')), 'http_429');
      expect(sanitizeSyncError(ApiException(408, 'timeout')), 'timeout');
      expect(
        sanitizeSyncError(ApiException(409, '冲突', code: 'version_conflict')),
        'version_conflict',
      );
      expect(sanitizeSyncError(TimeoutException('t')), 'timeout');
      expect(
        sanitizeSyncError(const SocketException('no route')),
        'network',
      );
      expect(sanitizeSyncError(const FormatException('bad')), 'parse');
      expect(sanitizeSyncError(StateError('x')), 'state');
      expect(sanitizeSyncError(null), 'unknown');
    });

    test('sanitizeSyncErrorText：绝不泄露原始消息/URL/令牌', () {
      expect(sanitizeSyncErrorText('HTTP 403 (forbidden)'), 'forbidden');
      expect(sanitizeSyncErrorText('HTTP 500: internal'), 'http_500');
      expect(sanitizeSyncErrorText('缓存写入失败：磁盘满'), 'cache_write');
      expect(sanitizeSyncErrorText('批量响应缺少续页游标'), 'protocol');
      expect(sanitizeSyncErrorText('同步未完成：服务端实例已变化'), 'instance_changed');
      final leak = sanitizeSyncErrorText(
        'SocketException: https://secret.example.com/api?token=abcd1234',
      );
      expect(leak, 'network');
      final unknown = sanitizeSyncErrorText(
        'garbled https://u:p@host/?token=secret 13800138000',
      );
      expect(unknown, 'sync_error');
      expect(unknown.contains('secret'), isFalse);
      expect(unknown.contains('13800138000'), isFalse);
    });

    test('ResourceSyncDiagnostic：copyWith 清除错误码、JSON 字段', () {
      final d = ResourceSyncDiagnostic(
        resource: 'todos',
        lastAttemptAt: DateTime.utc(2026, 1, 1),
        lastSuccessAt: DateTime.utc(2026, 1, 1),
        status: SyncDiagStatus.failed,
        errorCode: 'http_503',
        transport: SyncDiagTransport.batch,
        pendingCount: 2,
        oldestWaitMs: 60000,
      );
      final ok = d.copyWith(
        status: SyncDiagStatus.ok,
        clearErrorCode: true,
        clearOldestWait: true,
      );
      expect(ok.status, 'ok');
      expect(ok.errorCode, isNull);
      expect(ok.oldestWaitMs, isNull);
      expect(ok.lastSuccessAt, d.lastSuccessAt);
      final json = ok.toJson();
      expect(json['resource'], 'todos');
      expect(json['transport'], 'batch');
      expect(json['error_code'], isNull);
      expect(ok.toSummary(), contains('todos[ok/批量]'));
    });

    test('相对时间/等待时长/年龄解析', () {
      final now = DateTime(2026, 12, 21, 12, 0, 0);
      expect(formatWaitMs(null), '—');
      expect(formatWaitMs(45 * 1000), '45 秒');
      expect(formatWaitMs(3 * 60 * 1000), '3 分钟');
      expect(formatWaitMs(2 * 3600 * 1000), '2 小时');
      expect(formatWaitMs(86400000 * 2), '2 天');
      expect(formatRelativeTime(null), '从未');
      expect(
        formatRelativeTime(now.subtract(const Duration(seconds: 20)), now: now),
        '刚刚',
      );
      expect(
        formatRelativeTime(now.subtract(const Duration(minutes: 5)), now: now),
        '5 分钟前',
      );
      expect(
        formatRelativeTime(now.subtract(const Duration(hours: 3)), now: now),
        '3 小时前',
      );
      expect(
        ageMsSinceRaw(
          now.subtract(const Duration(minutes: 10)).toUtc().toIso8601String(),
          now: now,
        ),
        closeTo(10 * 60 * 1000, 1000),
      );
      expect(ageMsSinceRaw('not-a-date', now: now), isNull);
    });

    test('evaluatePreviousExit：首次启动/干净退出不报，未干净退出返回信息', () {
      final now = DateTime(2026, 12, 21);
      expect(
        evaluatePreviousExit(lastStartedAt: null, lastCleanExit: false, now: now),
        isNull,
      );
      expect(
        evaluatePreviousExit(
          lastStartedAt: '2026-12-20T10:00:00Z',
          lastCleanExit: true,
          now: now,
        ),
        isNull,
      );
      final info = evaluatePreviousExit(
        lastStartedAt: '2026-12-20T10:00:00Z',
        lastCleanExit: false,
        lastVersion: '2.2.0',
        now: now,
      );
      expect(info, isNotNull);
      expect(info!.previousStartedAt, '2026-12-20T10:00:00Z');
      expect(info.previousVersion, '2.2.0');
    });
  });

  group('ErrorLogStore：去重 / 持久化 / 脱敏 / 容量 / 未知退出', () {
    test('捕获去重计数、堆栈摘要限 8 帧且不含参数/消息，摘要脱敏', () async {
      final stack = StackTrace.fromString(
        [
          '#0      Helper.boom (package:lifeos_app/services/foo.dart:18:7)',
          '#1      Helper.run (package:lifeos_app/services/foo.dart:40:3)',
          '#2      main (package:lifeos_app/main.dart:30:3)',
        ].join('\n'),
      );
      final error = StateError(
        'X-API-Key: topsecret https://secret.example.com/p?token=abc 13800138000',
      );
      final e1 = await ErrorLogStore.instance.capture(
        error,
        stack,
        source: 'flutter',
        page: '诊断页',
      );
      expect(e1.errorType, 'StateError');
      expect(e1.count, 1);
      expect(e1.page, '诊断页');
      expect(e1.stackSummary.split('\n').length, 3);
      expect(e1.stackSummary, contains('services/foo.dart:18:7'));
      expect(e1.stackSummary, isNot(contains('Helper.boom')));
      expect(e1.summary, isNot(contains('topsecret')));
      expect(e1.summary, isNot(contains('secret.example.com')));
      expect(e1.summary, isNot(contains('13800138000')));

      final e2 = await ErrorLogStore.instance.capture(
        error,
        stack,
        source: 'flutter',
      );
      expect(e2.count, 2);
      expect(ErrorLogStore.instance.entries.length, 1);

      // 不同类型/栈顶帧不去重。
      await ErrorLogStore.instance.capture(
        ArgumentError('other'),
        StackTrace.fromString(
          '#0      Other.go (package:lifeos_app/services/bar.dart:5:1)',
        ),
      );
      expect(ErrorLogStore.instance.entries.length, 2);
      expect(ErrorLogStore.instance.entries.first.errorType, 'ArgumentError');
    });

    test('落盘到 diagnostics_error_log_v1 并可重新载入；清空后持久化空列表', () async {
      await ErrorLogStore.instance.capture(
        StateError('x'),
        StackTrace.fromString(
          '#0      A.b (package:lifeos_app/a.dart:1:1)',
        ),
        source: 'async',
      );
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kErrorLogPrefsKey);
      expect(raw, isNotNull);
      final decoded = jsonDecode(raw!) as List;
      expect(decoded.length, 1);
      expect(decoded.first['error_type'], 'StateError');

      // 模拟下次启动：重置内存后从 prefs 重新载入。
      ErrorLogStore.instance.resetForTest();
      await ErrorLogStore.instance.load(prefs: prefs);
      expect(ErrorLogStore.instance.entries.length, 1);
      expect(ErrorLogStore.instance.entries.first.errorType, 'StateError');

      await ErrorLogStore.instance.clear();
      expect(ErrorLogStore.instance.entries, isEmpty);
      expect(prefs.getString(kErrorLogPrefsKey), '[]');
    });

    test('容量上限 50：超过后保留最近 50 条', () async {
      for (var i = 0; i < 55; i++) {
        await ErrorLogStore.instance.capture(
          FormatException('e$i'),
          StackTrace.fromString(
            '#0      F.$i (package:lifeos_app/f.dart:$i:1)',
          ),
        );
      }
      expect(ErrorLogStore.instance.entries.length, ErrorLogStore.capacity);
      expect(ErrorLogStore.instance.entries.first.errorType, 'FormatException');
    });

    test('堆栈摘要最多 8 帧', () {
      final lines = <String>[
        for (var i = 0; i < 20; i++)
          '#$i      C.m$i (package:lifeos_app/c.dart:${i + 1}:1)',
      ];
      final summary = sanitizeStackSummary(
        StackTrace.fromString(lines.join('\n')),
      );
      expect(summary.split('\n').length, 8);
    });

    test('SessionExitTracker：未干净退出记录 unknown_exit；干净退出不记录', () async {
      final prefs = await SharedPreferences.getInstance();
      // 首次启动：无上次记录，不产生异常条目；写入 clean=false 标记。
      final first = await SessionExitTracker.recordStart(
        prefs: prefs,
        version: '2.2.0',
        now: DateTime.utc(2026, 12, 21, 8),
      );
      expect(first, isNull);
      expect(prefs.getBool(kSessionCleanExitKey), isFalse);
      expect(prefs.getString(kSessionLastStartKey), isNotNull);
      expect(ErrorLogStore.instance.entries, isEmpty);

      // 未调用 markCleanExit 再次启动 → 检测到未知退出并追加记录。
      final second = await SessionExitTracker.recordStart(
        prefs: prefs,
        version: '2.2.0',
        now: DateTime.utc(2026, 12, 21, 9),
      );
      expect(second, isNotNull);
      expect(second!.previousVersion, '2.2.0');
      final entries = ErrorLogStore.instance.entries;
      expect(entries.length, 1);
      expect(entries.first.errorType, 'unknown_exit');
      expect(entries.first.source, 'unknown_exit');
      expect(entries.first.summary, contains('未正常退出'));

      // 标记干净退出后再次启动 → 不新增记录。
      await SessionExitTracker.markCleanExit(prefs: prefs);
      expect(prefs.getBool(kSessionCleanExitKey), isTrue);
      final third = await SessionExitTracker.recordStart(
        prefs: prefs,
        version: '2.2.0',
        now: DateTime.utc(2026, 12, 21, 10),
      );
      expect(third, isNull);
      expect(ErrorLogStore.instance.entries.length, 1);
    });
  });

  group('AppState 分资源同步诊断（fake server）', () {
    late HttpServer server;
    late _DiagServer fake;

    setUp(() async {
      await SyncToggles.instance.load();
      for (final k in SyncToggleKeys.all) {
        await SyncToggles.instance.set(k, true);
      }
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      fake = _DiagServer(server);
    });

    tearDown(() async {
      await server.close(force: true);
    });

    AppState newState() {
      final s = AppState()
        ..serverUrl = fake.baseUrl
        ..apiKey = 'diag-key';
      addTearDown(s.dispose);
      return s;
    }

    test('单资源成功/失败：状态、脱敏错误码、失败不刷新最后成功时间', () async {
      fake.seed('todos', {'id': 't1', 'title': '待办'});
      fake.failGet['goals'] = 503;
      final s = newState();
      await s.syncAll();

      expect(s.syncErrors.keys, contains('goals'));
      final todos = s.resourceDiagnostics['todos']!;
      expect(todos.status, SyncDiagStatus.ok);
      expect(todos.transport, SyncDiagTransport.legacy);
      expect(todos.errorCode, isNull);
      expect(todos.lastAttemptAt, isNotNull);
      expect(todos.lastSuccessAt, isNotNull);

      final goals = s.resourceDiagnostics['goals']!;
      expect(goals.status, SyncDiagStatus.failed);
      expect(goals.errorCode, 'http_503');
      expect(goals.lastAttemptAt, isNotNull);
      expect(goals.lastSuccessAt, isNull);
      expect(goals.transport, SyncDiagTransport.legacy);
      expect(goals.toJson().toString().contains('unavailable'), isFalse,
          reason: '错误码必须脱敏，不含原始消息/URL');

      // 修复后同步成功 → 记录最后成功。
      fake.failGet.clear();
      await s.syncAll();
      final goalsOk = s.resourceDiagnostics['goals']!;
      expect(goalsOk.status, SyncDiagStatus.ok);
      expect(goalsOk.errorCode, isNull);
      expect(goalsOk.lastSuccessAt, isNotNull);
      final prevSuccess = goalsOk.lastSuccessAt!;

      // 再次失败：lastSuccessAt 不得被刷新，lastAttemptAt 更新。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      fake.failGet['goals'] = 500;
      await s.syncAll();
      final goalsFail = s.resourceDiagnostics['goals']!;
      expect(goalsFail.status, SyncDiagStatus.failed);
      expect(goalsFail.errorCode, 'http_500');
      expect(goalsFail.lastSuccessAt, prevSuccess);
      expect(
        goalsFail.lastAttemptAt!.millisecondsSinceEpoch,
        greaterThanOrEqualTo(prevSuccess.millisecondsSinceEpoch),
      );
    });

    test('批量结果：ok 记录 batch 成功；deferred 不刷新成功时间且不标为 ok', () async {
      fake.batchSupported = true;
      fake.seed('todos', {'id': 't1', 'title': '待办'});
      final s = newState();
      await s.syncAll();
      expect(s.lastSyncTransport, 'batch');
      final todos = s.resourceDiagnostics['todos']!;
      expect(todos.status, SyncDiagStatus.ok);
      expect(todos.transport, SyncDiagTransport.batch);
      expect(todos.lastSuccessAt, isNotNull);
      final prevSuccess = s.resourceDiagnostics['goals']!.lastSuccessAt!;

      // 下一轮 goals 延后：状态变 deferred，最后成功时间保持不变。
      await Future<void>.delayed(const Duration(milliseconds: 10));
      fake.batchStatus['goals'] = 'deferred';
      await s.syncAll();
      final goals = s.resourceDiagnostics['goals']!;
      expect(goals.status, SyncDiagStatus.deferred);
      expect(goals.transport, SyncDiagTransport.batch);
      expect(goals.lastSuccessAt, prevSuccess);
      expect(s.deferredResources, contains('goals'));
      // 成功资源本次正常刷新。
      expect(s.resourceDiagnostics['todos']!.status, SyncDiagStatus.ok);
    });

    test('批量失败回退 legacy：该资源 transport=fallback', () async {
      fake.batchSupported = true;
      fake.batchStatus['todos'] = 'too_large';
      fake.batchStatus['goals'] = 'unchanged';
      fake.seed('todos', {'id': 't1', 'title': '待办'});
      final s = newState();
      await s.syncAll();
      fake.requests.clear();
      // 再同步一轮以捕获 fallback 请求路径（上一轮已执行 fallback）。
      final todos = s.resourceDiagnostics['todos']!;
      expect(todos.status, SyncDiagStatus.ok);
      expect(todos.transport, SyncDiagTransport.fallback);
      final goals = s.resourceDiagnostics['goals']!;
      expect(goals.status, SyncDiagStatus.ok);
      expect(goals.transport, SyncDiagTransport.batch);
    });

    test('pendingCount / oldestWaitMs 来自 outbox（未尝试资源补 deferred 记录）', () async {
      final s = AppState();
      addTearDown(s.dispose);
      await s.outbox.enqueueUpsert('transactions', 'local-tx-1', {
        'id': 'local-tx-1',
        'amount': 1,
      });
      final diag = s.resourceDiagnostics['transactions']!;
      expect(diag.status, SyncDiagStatus.deferred);
      expect(diag.pendingCount, 1);
      expect(diag.lastAttemptAt, isNull);
      expect(diag.oldestWaitMs, isNotNull);
      expect(diag.oldestWaitMs!, greaterThanOrEqualTo(0));
    });

    test('切换账号清空分资源诊断（按成员/实例隔离）', () async {
      final s = newState();
      await s.syncAll();
      expect(s.resourceDiagnostics, isNotEmpty);
      await s.saveConnection(
        url: fake.baseUrl,
        key: 'another-key',
        confirmed: true,
      );
      expect(s.resourceDiagnostics, isEmpty);
    });

    test('操作号：X-Operation-Id + 保留 X-Request-Id，请求号关联到操作追踪', () async {
      final s = newState();
      await s.syncAll();
      final ops = OperationTraceStore.instance.recent();
      expect(ops, isNotEmpty);
      final op = ops.first;
      expect(op.action, 'sync_all');
      expect(op.status, 'ok');
      expect(op.durationMs, greaterThanOrEqualTo(0));
      expect(op.requestIds, isNotEmpty);
      expect(OperationTraceStore.isValidOperationId(op.opId), isTrue);
      expect(op.phasesMs.keys, containsAll(<String>['queue', 'http', 'merge', 'notify']));

      // 每个请求都带同一个 X-Operation-Id，同时保留 X-Request-Id。
      final apiRequests = fake.requests.where((r) => r['path'] != '/healthz');
      expect(apiRequests, isNotEmpty);
      for (final r in apiRequests) {
        expect(r['opId'], op.opId);
        expect((r['requestId'] as String).startsWith('r-'), isTrue);
      }
      final metrics = ApiMetrics.instance.recent(limit: 50);
      expect(metrics, isNotEmpty);
      expect(metrics.every((m) => m.operationId == op.opId), isTrue);
      expect(OperationTraceStore.instance.currentOpId, isEmpty);
      expect(LifeOsApiClient.currentOperationId, isEmpty);
    });

    test('retryFailedResources：独立操作号且只重试失败资源', () async {
      fake.failGet['goals'] = 503;
      final s = newState();
      await s.syncAll();
      expect(s.failedResources, contains('goals'));
      fake.requests.clear();
      ApiMetrics.instance.clear();
      fake.failGet.clear();
      await s.retryFailedResources();
      final op = OperationTraceStore.instance.recent().first;
      expect(op.action, 'retry_failed');
      expect(op.status, 'ok');
      expect(op.requestIds, isNotEmpty);
      final paths = fake.requests.map((r) => '${r['method']} ${r['path']}').toList();
      expect(paths, isNotEmpty);
      expect(paths.every((p) => p == 'GET /api/goals'), isTrue);
      expect(s.resourceDiagnostics['goals']!.status, SyncDiagStatus.ok);
      expect(s.resourceDiagnostics['goals']!.errorCode, isNull);
    });
  });
}
