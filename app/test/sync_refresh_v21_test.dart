// LifeOS v2.1 · 手动刷新 / 单飞合并 / 排队 / 写代次 / 冷启动阶段测试（P0-B §4.2 / P0-C §5.1-5.2）。
//
// 覆盖：
//  1) 并发 syncAll 加入同一在途 Future，最多一轮有界补跑；
//  2) 全量同步进行中调用 syncResource 不被静默丢弃，排队并在本轮结束后完成 Future；
//  3) 拉取起点之后的本地写触发该资源额外补拉一次（有界）；
//  4) saveConnection 切换后旧账号的单资源回包被丢弃；
//  5) 冷启动阶段顺序：本地就绪 → 当前页就绪 → 后台完成（延迟假服务端）；
//  6) retryFailedResources 只重新请求失败资源；
//  7) 未配置时本地阶段即标记三个阶段完成；
//  8) 失败资源展示名与刷新状态 getter 语义。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeServer {
  _FakeServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  String instance = 'inst-a';
  Map<String, dynamic> member = <String, dynamic>{
    'id': 'u1',
    'name': '小明',
    'role': 'member',
  };
  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> _seq = <String, int>{};
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final Map<String, Completer<void>> holds = <String, Completer<void>>{};

  /// resource → 状态码：GET `/api/:resource` 失败。
  final Map<String, int> failGet = <String, int>{};
  Duration meDelay = Duration.zero;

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

  List<Map<String, dynamic>> requestsTo(String method, String path) => requests
      .where((r) => r['method'] == method && r['path'] == path)
      .toList();

  Completer<void> hold(String method, String path) {
    final c = Completer<void>();
    holds['$method $path'] = c;
    return c;
  }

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
      'body': body,
    });
    final gate = holds['$method $path'];
    if (gate != null) await gate.future;
    if (method == 'GET' && path == '/api/me' && meDelay > Duration.zero) {
      await Future<void>.delayed(meDelay);
    }

    var status = 200;
    Map<String, dynamic> result;
    try {
      if (method == 'GET' && path == '/healthz') {
        result = {'status': 'ok', 'version': '1.6.0', 'instance': instance};
      } else if (method == 'GET' && path == '/api/me') {
        result = {
          'member': member,
          'instance': instance,
          'server_time': '2026-12-21T00:00:00.000Z',
          'capabilities': {'sync_pull': 1},
          'perm_versions': {'trips': 0},
        };
      } else if (method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (method == 'GET' && path == '/api/family/members') {
        result = {'members': <dynamic>[]};
      } else if (method == 'GET' && path == '/api/members') {
        result = {'members': <dynamic>[]};
      } else if (method == 'GET' && path == '/api/recycle') {
        result = {
          'items': <dynamic>[],
          'has_more': false,
          'next_cursor': null,
        };
      } else if (method == 'GET' && path == '/api/perm-versions') {
        result = {
          'versions': {'trips': 0},
        };
      } else if (method == 'GET' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final failStatus = failGet[resource];
        if (failStatus != null) {
          status = failStatus;
          result = {'message': '$resource unavailable'};
        } else {
          final after = int.tryParse(query['after_seq'] ?? '') ?? 0;
          final rows = (store[resource] ?? const <Map<String, dynamic>>[])
              .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
              .toList();
          result = {
            'items': rows,
            'has_more': false,
            'next_cursor': null,
            'next_seq': _seq[resource] ?? 0,
          };
        }
      } else if (method == 'PUT' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final row = Map<String, dynamic>.from(body ?? <String, dynamic>{});
        final id = (row['id'] ?? '').toString();
        final seq = _bump(resource);
        final list = store.putIfAbsent(
          resource,
          () => <Map<String, dynamic>>[],
        );
        final stored = <String, dynamic>{...row, 'change_seq': seq};
        final idx = list.indexWhere((e) => (e['id'] ?? '').toString() == id);
        if (idx >= 0) {
          list[idx] = stored;
        } else {
          list.add(stored);
        }
        result = {'ok': true, 'row': stored, 'id': id};
      } else if (method == 'DELETE' && path.startsWith('/api/')) {
        result = {'ok': true, 'deleted': true};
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

Future<_FakeServer> _startFake() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return _FakeServer(server);
}

void main() {
  test('syncAll 并发调用：加入同一在途 Future，最多一轮有界补跑，双方都在刷新后完成', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't1', 'title': '待办1', 'is_completed': 0});
    fake.meDelay = const Duration(milliseconds: 80);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final f1 = s.syncAll();
    final f2 = s.syncAll();
    expect(identical(f1, f2), isTrue, reason: '并发 syncAll 共享同一在途 Future');
    await Future.wait([f1, f2]);

    final meCalls = fake.requestsTo('GET', '/api/me').length;
    expect(meCalls, inInclusiveRange(1, 2), reason: '一轮或一轮有界补跑');
    expect(s.isSyncing, isFalse);
    expect(s.syncStartedAt, isNull);
    expect(s.lastError, isNull);
    expect(s.todos.map((e) => e['id']), contains('t1'));
  });

  test('全量同步进行中调用 syncResource 不被丢弃：排队到本轮结束后执行并完成 Future', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't1', 'title': '待办1', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final meGate = fake.hold('GET', '/api/me');
    final full = s.syncAll();
    await _waitFor(
      () => fake.requestsTo('GET', '/api/me').isNotEmpty,
      reason: '/api/me 请求到达',
    );
    var resourceDone = false;
    final rf = s.syncResource('todos');
    unawaited(rf.then((_) => resourceDone = true));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(resourceDone, isFalse, reason: '全量同步未结束前排队等待');
    expect(fake.requestsTo('GET', '/api/todos'), isEmpty);
    // 同资源重复调用去重：返回同一个 Future。
    expect(identical(s.syncResource('todos'), rf), isTrue);

    meGate.complete();
    await Future.wait([full, rf]);
    await Future<void>.delayed(Duration.zero);
    expect(resourceDone, isTrue);
    final todoGets = fake.requestsTo('GET', '/api/todos');
    expect(todoGets.length, greaterThanOrEqualTo(2), reason: '本轮一次 + 排队请求一次');
    expect(s.todos.map((e) => e['id']), contains('t1'));
    expect(s.syncErrors, isEmpty);
    expect(s.isSyncing, isFalse);
  });

  test('拉取起点之后的本地写 → 对应资源合并后再补拉一次（有界）', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't1', 'title': '待办1', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);
    // 账号身份需先由 /api/me 确认：未确认时自动补发暂停（队列原样保留），
    // 所以本用例先完成一次同步把发件箱绑定到已确认分区。
    await s.syncAll();
    expect(s.confirmedIdentity, isNotNull);

    final gate = fake.hold('GET', '/api/todos');
    final pull = s.syncResource('todos');
    await _waitFor(
      () => fake.requestsTo('GET', '/api/todos').isNotEmpty,
      reason: '首拉请求到达',
    );
    // 拉取未回包期间本地写入该资源（乐观写 + 入队）。
    await s.addTodo('拉取中写入');
    expect(s.todos.any((t) => t['title'] == '拉取中写入'), isTrue);
    gate.complete();
    await pull;
    await _waitFor(
      () => !s.outbox.isFlushing && !s.isSyncing,
      reason: '写后刷新完成',
    );
    final gets = fake.requestsTo('GET', '/api/todos');
    expect(
      gets.length,
      greaterThanOrEqualTo(2),
      reason: '写入晚于拉取起点 → 额外补拉一次',
    );
    expect(gets.length, lessThanOrEqualTo(3));
    expect(s.todos.any((t) => t['title'] == '拉取中写入'), isTrue);
    expect(s.outbox.pendingCount, 0);
    expect(s.syncErrors, isEmpty);
  });

  test('saveConnection 切换后旧账号的单资源回包被丢弃', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't-a', 'title': 'A 的待办', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final gate = fake.hold('GET', '/api/todos');
    final pull = s.syncResource('todos');
    await _waitFor(
      () => fake.requestsTo('GET', '/api/todos').isNotEmpty,
      reason: 'A 的 /api/todos 请求到达',
    );
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-b',
      confirmed: true,
    );
    expect(s.accountScopeKey, '');
    expect(s.apiKey, 'key-b');
    gate.complete();
    await pull;

    expect(s.todos, isEmpty, reason: '旧账号回包不得写入新状态');
    expect(s.lastSyncedAt, isNull);
    expect(s.accountScopeKey, '');
    // 旧回包没有落盘到任何新分区 key。
    expect(
      prefs
          .getKeys()
          .where((k) => k.startsWith('acct_') && k.contains('cache_todos')),
      isEmpty,
    );
    expect(AccountScope.discoverLegacyAccountKeys(prefs), isEmpty);
  });

  test('冷启动阶段顺序：本地就绪先于同步完成，随后当前页就绪与后台完成', () async {
    final fake = await _startFake();
    fake.meDelay = const Duration(milliseconds: 300);
    fake.seed('todos', {'id': 't-server', 'title': '服务端待办', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
    });
    final prefs = await SharedPreferences.getInstance();
    final scopeA =
        '${AccountScope.normalizeServerUrl(fake.baseUrl)}|inst-a|u1';
    final idA = AccountScope.scopeIdOf(scopeA);
    await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: fake.baseUrl,
      memberId: 'u1',
      instanceId: 'inst-a',
    );
    await prefs.setString(
      AccountScope.scopedKey('cache_todos', idA),
      jsonEncode([
        {'id': 'cached-1', 'title': '上次缓存', 'is_completed': 0},
      ]),
    );

    final s = AppState();
    addTearDown(s.dispose);
    final events = <String>[];
    s.addListener(() {
      if (s.initLocalReady && !events.contains('local')) events.add('local');
      if (s.initCurrentPageReady && !events.contains('current')) {
        events.add('current');
      }
      if (s.initBackgroundDone && !events.contains('background')) {
        events.add('background');
      }
    });
    final initFuture = s.init();
    await _waitFor(() => events.contains('local'), reason: '本地阶段通知');
    expect(events, ['local']);
    expect(s.initCurrentPageReady, isFalse);
    expect(s.initBackgroundDone, isFalse);
    expect(s.isSyncing, isTrue, reason: '网络同步仍在进行');
    expect(s.todos.map((e) => e['id']), contains('cached-1'));

    await initFuture;
    expect(events, ['local', 'current', 'background']);
    expect(s.todos.map((e) => e['id']), contains('t-server'));
  });

  test('retryFailedResources 只重新请求失败资源', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't1', 'title': '待办1', 'is_completed': 0});
    fake.seed('goals', {'id': 'g1', 'title': '目标1'});
    fake.failGet['goals'] = 503;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    expect(s.failedResources, contains('goals'));
    expect(s.syncErrors.containsKey('goals'), isTrue);
    expect(s.todos.map((e) => e['id']), contains('t1'));

    fake.requests.clear();
    fake.failGet.clear();
    await s.retryFailedResources();
    final paths = fake.requests
        .map((r) => '${r['method']} ${r['path']}')
        .toList();
    expect(paths, isNotEmpty);
    expect(
      paths.every((p) => p == 'GET /api/goals'),
      isTrue,
      reason: '只重试失败资源，不重新请求其它资源',
    );
    expect(s.syncErrors, isEmpty);
    expect(s.goals.map((e) => e['id']), contains('g1'));
    expect(s.failedResources, isEmpty);
  });

  test('未配置服务器：本地阶段即标记三个阶段完成', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final s = AppState();
    addTearDown(s.dispose);
    final snapshots = <List<bool>>[];
    s.addListener(() {
      if (s.initLocalReady) {
        snapshots.add([s.initCurrentPageReady, s.initBackgroundDone]);
      }
    });
    await s.init();
    expect(snapshots, isNotEmpty);
    expect(
      snapshots.first,
      [true, true],
      reason: '未配置时本地阶段即标记当前页与后台完成',
    );
    expect(
      s.initLocalReady && s.initCurrentPageReady && s.initBackgroundDone,
      isTrue,
    );
  });

  test('失败资源展示名与刷新状态 getter 语义', () {
    final s = AppState();
    addTearDown(s.dispose);
    expect(s.failedResources, isEmpty);
    expect(s.isSyncSlow, isFalse);
    expect(s.dataMaybeStale, isFalse);
    s.syncErrors['todos'] = 'boom';
    s.syncErrors['family_messages'] = 'x';
    s.syncErrors['admin-family-transactions'] = 'y';
    s.syncErrors['unknown_res'] = 'z';
    expect(s.failedResources, [
      'todos',
      'family_messages',
      'admin-family-transactions',
      'unknown_res',
    ]);
    expect(s.resourceDisplayName('todos'), '待办');
    expect(s.resourceDisplayName('transactions'), '账本');
    expect(s.resourceDisplayName('family_messages'), '家庭聊天');
    expect(s.resourceDisplayName('events'), '日程');
    expect(s.resourceDisplayName('budgets'), '预算');
    expect(s.resourceDisplayName('trips'), '足迹');
    expect(s.resourceDisplayName('unknown_res'), 'unknown_res');
  });
}
