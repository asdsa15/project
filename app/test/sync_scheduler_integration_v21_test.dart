// LifeOS v2.1 · 统一同步调度器集成测试（P1-A §7.1 / P0-B §4.2）。
//
// 覆盖：
//  1) legacy 全量同步走调度器：后台并发 ≤3、用户 syncResource 用保留名额立即并发、
//     无批次栅栏（释放一个槽位立刻开始下一个资源）；
//  2) 全量同步进行中 syncResource 不被静默丢弃，资源刷新后才完成 Future；
//  3) retryFailedResources 只请求失败资源，单资源失败隔离；
//  4) 并发完成时游标串行持久化不丢更新；
//  5) 开关 syncScheduler=false 回退旧分批循环。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/sync_scheduler.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HttpErr implements Exception {
  _HttpErr(this.status, this.message);
  final int status;
  final String message;
}

class _FakeLegacyServer {
  _FakeLegacyServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> seq = <String, int>{};
  final Map<String, int> failGet = <String, int>{};
  final Map<String, int> delaysMs = <String, int>{};
  final Map<String, Completer<void>> holds = <String, Completer<void>>{};
  int inFlight = 0;
  int maxInFlight = 0;
  final List<String> resourceStarts = <String>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  static const Set<String> _specialPaths = <String>{
    '/api/me',
    '/api/briefings/today',
    '/api/family/members',
    '/api/members',
    '/api/recycle',
    '/api/perm-versions',
    '/api/app/version',
    '/api/healthz',
  };

  void seed(String resource, Map<String, dynamic> row) {
    final n = (seq[resource] ?? 0) + 1;
    seq[resource] = n;
    store.putIfAbsent(resource, () => <Map<String, dynamic>>[]).add(
      <String, dynamic>{
        ...row,
        'id': row['id'] ?? '$resource-$n',
        'change_seq': n,
      },
    );
  }

  List<Map<String, dynamic>> requestsTo(String method, String path) =>
      requests
          .where((r) => r['method'] == method && r['path'] == path)
          .toList();

  List<Map<String, dynamic>> resourceGets() => requests
      .where(
        (r) =>
            r['method'] == 'GET' &&
            (r['path'] as String).startsWith('/api/') &&
            !_specialPaths.contains(r['path'] as String),
      )
      .toList();

  int resourceGetCount(String resource) => requests
      .where((r) => r['method'] == 'GET' && r['path'] == '/api/$resource')
      .length;

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    final query = Map<String, String>.from(req.uri.queryParameters);
    final rawBody = await utf8.decoder.bind(req).join();
    if (rawBody.trim().isNotEmpty) {
      // 不解析 body（本文件不测写接口），仅消费请求流。
    }
    requests.add(<String, dynamic>{
      'method': method,
      'path': path,
      'query': query,
    });
    var status = 200;
    Map<String, dynamic> result = <String, dynamic>{};
    var countedResource = false;
    try {
      if (method == 'GET' && path == '/api/me') {
        result = <String, dynamic>{
          'member': <String, dynamic>{
            'id': 'u1',
            'name': '小明',
            'role': 'member',
          },
        };
      } else if (method == 'GET' && path == '/api/briefings/today') {
        result = <String, dynamic>{'briefing': null};
      } else if (method == 'GET' && path == '/api/family/members') {
        result = <String, dynamic>{'members': <dynamic>[]};
      } else if (method == 'GET' && path == '/api/perm-versions') {
        result = <String, dynamic>{
          'versions': <String, dynamic>{'trips': 0},
        };
      } else if (method == 'GET' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        countedResource = true;
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        resourceStarts.add(resource);
        final hold = holds[resource];
        if (hold != null) await hold.future;
        final delay = delaysMs[resource] ?? 0;
        if (delay > 0) {
          await Future<void>.delayed(Duration(milliseconds: delay));
        }
        final fail = failGet[resource];
        if (fail != null) {
          throw _HttpErr(fail, '$resource unavailable');
        }
        final after = int.tryParse(query['after_seq'] ?? '') ?? 0;
        final rows = (store[resource] ?? const <Map<String, dynamic>>[])
            .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
            .toList();
        result = <String, dynamic>{
          'items': rows,
          'has_more': false,
          'next_cursor': null,
          'next_seq': seq[resource] ?? 0,
        };
      } else {
        status = 404;
        result = <String, dynamic>{'message': 'not found: $method $path'};
      }
    } on _HttpErr catch (e) {
      status = e.status;
      result = <String, dynamic>{'message': e.message};
    } catch (e) {
      status = 500;
      result = <String, dynamic>{'message': '$e'};
    }
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(result));
    await req.response.close();
    if (countedResource) inFlight--;
  }
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsedMilliseconds > timeout.inMilliseconds) {
      fail('waitFor timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<_FakeLegacyServer> _startFake() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return _FakeLegacyServer(server);
}

Future<void> _enableAllToggles() async {
  final prefs = await SharedPreferences.getInstance();
  await SyncToggles.instance.load(prefs);
  for (final key in SyncToggleKeys.all) {
    await SyncToggles.instance.set(key, true);
  }
}

const List<String> _allResources = <String>[
  'todos', 'goals', 'transactions', 'inbox',
  'metrics', 'subscriptions', 'certificates', 'trips',
  'assets', 'reports', 'messages', 'courses',
  'exams', 'budgets', 'wishlist', 'events',
  'shopping', 'chores', 'grades', 'medications',
  'packages', 'pantry-items', 'recipes', 'meal-plans',
  'ingredient-aliases', 'member-settings',
  'recurring-rules', 'family-photos', 'focus-sessions',
  'homework', 'shift-templates', 'shift-exceptions',
  'task-handoffs', 'trip-participants', 'trip-memories',
];

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _enableAllToggles();
  });

  tearDown(() async {
    for (final key in SyncToggleKeys.all) {
      await SyncToggles.instance.set(key, true);
    }
  });

  test('legacy 全量同步走调度器：后台 ≤3 并发、用户动作走保留名额、无批次栅栏', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': '待办1'});
    fake.seed('transactions', <String, dynamic>{'amount': 12.0, 'type': 'expense'});
    fake.seed('budgets', <String, dynamic>{'name': '餐饮预算'});
    fake.seed('events', <String, dynamic>{'title': '日程1'});
    fake.seed('shopping', <String, dynamic>{'name': '牛奶'});
    final holds = <String, Completer<void>>{
      'todos': Completer<void>(),
      'transactions': Completer<void>(),
      'budgets': Completer<void>(),
    };
    fake.holds.addAll(holds);
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final full = s.syncAll();
    await _waitFor(
      () =>
          holds.keys.every((r) => fake.resourceGetCount(r) >= 1),
      reason: '三个后台资源请求已发出并挂起',
    );
    // 后台并发上限 3（maxConcurrent 4 保留 1 个给用户）。
    expect(fake.maxInFlight, 3);
    expect(fake.resourceGetCount('events'), 0);
    expect(fake.resourceGetCount('shopping'), 0);

    // 用户触发 syncResource：已排队任务升级为用户优先级，立即用保留名额并发执行。
    var userDone = false;
    final userFuture = s.syncResource('shopping');
    unawaited(userFuture.then((_) => userDone = true));
    await _waitFor(
      () => fake.resourceGetCount('shopping') >= 1,
      reason: '用户请求使用保留名额立即发出',
    );
    expect(fake.maxInFlight, 4);
    expect(
      holds.values.every((c) => !c.isCompleted),
      isTrue,
      reason: '后台资源仍挂起',
    );
    await userFuture;
    expect(userDone, isTrue, reason: '用户资源刷新完成后 Future 才完成');
    expect(s.shopping.map((e) => e['name']), contains('牛奶'));
    expect(s.syncTaskStates['shopping'], SyncTaskState.done);

    // 无批次栅栏：释放一个槽位后，下一个资源（events）立即开始，不等 slowest 批次完成。
    holds['transactions']!.complete();
    await _waitFor(
      () => fake.resourceGetCount('events') >= 1,
      reason: '槽位释放后立即调度下一个资源',
    );
    expect(holds['todos']!.isCompleted, isFalse);
    expect(holds['budgets']!.isCompleted, isFalse);

    holds['todos']!.complete();
    holds['budgets']!.complete();
    await full;
    await _waitFor(() => !s.isSyncing, reason: '全量同步结束');

    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.isSyncing, isFalse);
    expect(s.lastSyncTransport, 'legacy');
    expect(fake.requestsTo('POST', '/api/sync/pull'), isEmpty);
    for (final r in _allResources) {
      expect(fake.resourceGetCount(r), greaterThanOrEqualTo(1), reason: r);
    }
    expect(fake.maxInFlight, lessThanOrEqualTo(4));
    expect(s.todos.map((e) => e['title']), contains('待办1'));
    expect(s.transactions.map((e) => e['amount']), contains(12.0));
    expect(s.events.map((e) => e['title']), contains('日程1'));
    expect(s.syncTaskStates['todos'], SyncTaskState.done);
    expect(s.syncTaskStates['transactions'], SyncTaskState.done);
    expect(s.syncTaskStates['budgets'], SyncTaskState.done);
  });

  test('全量同步进行中 syncResource 不被静默丢弃：补拉完成后 Future 才完成', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': '待办1'});
    final hold = Completer<void>();
    fake.holds['todos'] = hold;
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final full = s.syncAll();
    await _waitFor(
      () => fake.resourceGetCount('todos') >= 1,
      reason: '全量同步已请求 todos',
    );

    var userDone = false;
    final rf = s.syncResource('todos');
    unawaited(rf.then((_) => userDone = true));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(userDone, isFalse, reason: '资源仍在刷新，Future 不应提前完成');
    expect(identical(s.syncResource('todos'), rf), isTrue, reason: '同资源去重');

    hold.complete();
    await rf;
    expect(userDone, isTrue);
    await full;
    await _waitFor(() => !s.isSyncing, reason: '全量同步结束');
    expect(
      fake.resourceGetCount('todos'),
      greaterThanOrEqualTo(2),
      reason: '执行期间的新请求触发补拉一轮',
    );
    expect(s.todos.map((e) => e['title']), contains('待办1'));
    expect(s.syncErrors, isEmpty);
    expect(s.lastError, isNull);
    expect(s.syncTaskStates['todos'], SyncTaskState.done);
  });

  test('retryFailedResources 只请求失败资源；单资源失败隔离', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': '待办1'});
    fake.seed('goals', <String, dynamic>{'title': '目标1'});
    fake.failGet['goals'] = 503;
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    await _waitFor(() => !s.isSyncing);

    expect(s.failedResources, <String>['goals']);
    expect(s.syncErrors.containsKey('goals'), isTrue);
    expect(s.lastError, contains('goals'));
    expect(s.todos.map((e) => e['title']), contains('待办1'));
    expect(s.goals, isEmpty);

    fake.requests.clear();
    fake.failGet.clear();
    await s.retryFailedResources();

    final paths = fake.requests.map((r) => '${r['method']} ${r['path']}').toList();
    expect(paths, isNotEmpty);
    expect(
      paths.every((p) => p == 'GET /api/goals'),
      isTrue,
      reason: '只重试失败资源，不重新请求其他资源',
    );
    expect(s.goals.map((e) => e['title']), contains('目标1'));
    expect(s.failedResources, isEmpty);
    expect(s.syncErrors, isEmpty);
    expect(s.syncTaskStates['goals'], SyncTaskState.done);
  });

  test('并发完成时游标串行持久化不丢更新：最终游标包含全部资源', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': 'a'});
    fake.seed('todos', <String, dynamic>{'title': 'b'});
    fake.seed('goals', <String, dynamic>{'title': 'g1'});
    fake.seed('goals', <String, dynamic>{'title': 'g2'});
    fake.seed('goals', <String, dynamic>{'title': 'g3'});
    for (var i = 0; i < 4; i++) {
      fake.seed('transactions', <String, dynamic>{'amount': i + 1.0, 'type': 'expense'});
    }
    for (var i = 0; i < 5; i++) {
      fake.seed('trips', <String, dynamic>{'city_name': '城市$i'});
    }
    for (var i = 0; i < 6; i++) {
      fake.seed('shopping', <String, dynamic>{'name': '物品$i'});
    }
    fake.seed('pantry-items', <String, dynamic>{'name': '鸡蛋'});
    // 让多个资源几乎同时完成（不同延迟），验证串行游标写入不互相覆盖。
    fake.delaysMs['transactions'] = 25;
    fake.delaysMs['goals'] = 15;
    fake.delaysMs['trips'] = 35;
    fake.delaysMs['shopping'] = 5;
    fake.delaysMs['pantry-items'] = 20;
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    await _waitFor(() => !s.isSyncing);

    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    // 假服务端无 instance：游标与同步时间落在 `|noinstance|<member>` 分区。
    String scopedKey(String base) => s.accountScopeId.isEmpty
        ? base
        : AccountScope.scopedKey(base, s.accountScopeId);
    final raw = prefs.getString(scopedKey('sync_cursor_v1'));
    expect(raw, isNotNull);
    final cursors = Map<String, dynamic>.from(jsonDecode(raw!) as Map);
    expect(cursors.length, _allResources.length);
    for (final r in _allResources) {
      expect(cursors.containsKey(r), isTrue, reason: '游标缺失：$r');
    }
    expect(cursors['todos'], 2);
    expect(cursors['goals'], 3);
    expect(cursors['transactions'], 4);
    expect(cursors['trips'], 5);
    expect(cursors['shopping'], 6);
    expect(cursors['pantry-items'], 1);
    expect(prefs.getString(scopedKey('last_sync_time')), isNotNull);
  });

  test('开关 syncScheduler=false：回退旧分批循环', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': '旧循环待办'});
    await SyncToggles.instance.set(SyncToggleKeys.syncScheduler, false);
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    await _waitFor(() => !s.isSyncing);

    expect(fake.requestsTo('POST', '/api/sync/pull'), isEmpty);
    expect(fake.resourceGets().length, greaterThanOrEqualTo(35));
    expect(s.todos.map((e) => e['title']), contains('旧循环待办'));
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.lastSyncTransport, 'legacy');
    expect(s.isSyncing, isFalse);
  });
}
