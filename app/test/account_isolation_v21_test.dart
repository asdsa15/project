// LifeOS v2.1 · 账号本地数据隔离与安全切换测试（P0-A §3.2.3）。
//
// 覆盖：
//  1) 首次验证同步把旧版未分区缓存迁入确认分区（旧 key 移除、outbox 随迁）；
//  2) A→B 切换：预览计数、未确认抛 ConnectionSwitchPendingException 且不改状态、
//     确认后清内存但旧分区队列不动、B 期间绝不发送 A 的队列、旧账号晚到回包被丢弃；
//  3) A→B→A：回到 A 后缓存/游标/发件箱恢复，A 的队列只发给 A 的服务端；
//  4) 归属有歧义的旧数据被密封而非迁移，可整体恢复；
//  5) 离线首启只读上次确认分区，不加载其它分区与旧全局缓存；
//  6) probeServer / testConnection 只读探测：不调用 /api/me、不带 X-API-Key、不改状态。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/connection_probe.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 假 LifeOS 服务端：`/api/me` 返回 `instance`，并按 API Key 区分成员。
class _FakeServer {
  _FakeServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  String instance = 'inst-a';

  /// API Key → 成员信息；未列出的 Key 回退到 [defaultMember]。
  final Map<String, Map<String, dynamic>> memberByKey =
      <String, Map<String, dynamic>>{};
  Map<String, dynamic> defaultMember = <String, dynamic>{
    'id': 'u1',
    'name': '小明',
    'role': 'member',
  };

  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> _seq = <String, int>{};
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final Map<String, Completer<void>> holds = <String, Completer<void>>{};
  int? forcePutStatus;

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

  Map<String, dynamic> _memberFor(HttpRequest req) {
    final key = req.headers.value('x-api-key') ?? '';
    return memberByKey[key] ?? defaultMember;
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
    final key = req.headers.value('x-api-key') ?? '';
    final member = _memberFor(req);
    requests.add(<String, dynamic>{
      'method': method,
      'path': path,
      'query': query,
      'apiKey': key,
      'body': body,
      'member': member['id'],
    });
    final gate = holds['$method $path'];
    if (gate != null) await gate.future;

    var status = 200;
    Map<String, dynamic> result;
    try {
      if (method == 'GET' && path == '/healthz') {
        result = {'status': 'ok', 'version': '1.6.0', 'instance': instance};
      } else if (method == 'GET' && path == '/api/app/version') {
        result = {
          'version': '1.6.0',
          'build_date': '2026-12-21',
          'instance': instance,
        };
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
      } else if (method == 'PUT' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        if (forcePutStatus != null) {
          status = forcePutStatus!;
          result = {'message': 'put refused'};
        } else {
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
        }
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
  test('首次验证同步：旧版未分区缓存迁入确认分区，旧 key 移除，outbox 随迁', () async {
    final fake = await _startFake();
    fake.seed('todos', {'id': 't-server', 'title': '服务端待办', 'is_completed': 0});
    fake.forcePutStatus = 503; // 旧 outbox 保持 pending，验证迁移而非已发送
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
      'cache_todos': jsonEncode([
        {'id': 't-old', 'title': '旧待办', 'is_completed': 0},
      ]),
      'last_sync_time': '2026-12-20 10:00:00',
      'sync_cursor_v1': jsonEncode({'todos': 1}),
      'outbox_v1': jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'off-1',
          'payload': {'id': 'off-1', 'title': '离线待办'},
          'status': 'pending',
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final s = AppState();
    addTearDown(s.dispose);
    await s.init();

    final scopeKey =
        '${AccountScope.normalizeServerUrl(fake.baseUrl)}|inst-a|u1';
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    expect(s.accountScopeKey, scopeKey);
    expect(s.serverInstance, 'inst-a');
    expect(s.confirmedIdentity?.memberId, 'u1');
    expect(s.confirmedIdentity?.scopeKey, scopeKey);

    // 内存数据可见（旧缓存保留，配置 / 发件箱目标迁移到分区）。
    expect(s.todos.map((e) => e['id']), contains('t-old'));

    // 旧版全局 key 已迁走。
    for (final base in <String>[
      'cache_todos',
      'last_sync_time',
      'sync_cursor_v1',
      'outbox_v1',
    ]) {
      expect(prefs.containsKey(base), isFalse, reason: '旧的全局 key 应已迁移：$base');
    }
    // 分区 key 已写入。
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeId)),
      contains('t-old'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey('last_sync_time', scopeId)),
      isNotNull,
    );
    expect(
      prefs.getString(AccountScope.scopedKey('cache_member_id', scopeId)),
      'u1',
    );
    expect(
      prefs.getString(AccountScope.scopedKey('sync_cursor_v1', scopeId)),
      isNotNull,
    );
    expect(
      prefs.getString(AccountScope.scopedKey('outbox_v1', scopeId)),
      contains('off-1'),
    );
    // 发件箱实例绑定到分区 key，条目仍在内存中。
    expect(s.outbox.storageKey, AccountScope.scopedKey('outbox_v1', scopeId));
    expect(s.outbox.entries.map((e) => e.id), contains('off-1'));
    expect(s.outbox.pendingCount, 1);
  });

  test('A→B 切换：预览计数、未确认抛错不改状态、确认后内存清空但旧分区与队列不变、B 不发 A 队列', () async {
    final fake = await _startFake();
    fake.memberByKey['key-a'] = {'id': 'u1', 'name': '小明', 'role': 'member'};
    fake.memberByKey['key-b'] = {'id': 'u2', 'name': '小红', 'role': 'member'};
    fake.seed('todos', {'id': 't-a', 'title': 'A 的待办', 'is_completed': 0});
    fake.forcePutStatus = 503;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
    });
    final prefs = await SharedPreferences.getInstance();
    final s = AppState();
    addTearDown(s.dispose);
    await s.init();
    final base = AccountScope.normalizeServerUrl(fake.baseUrl);
    final scopeA = '$base|inst-a|u1';
    final scopeIdA = AccountScope.scopeIdOf(scopeA);
    expect(s.accountScopeKey, scopeA);
    expect(s.todos.map((e) => e['id']), contains('t-a'));

    // A 的离线/失败写留在 pending。
    await s.addTodo('A 的离线待办');
    await _waitFor(() => !s.outbox.isFlushing, reason: 'A flush settle');
    expect(s.outbox.pendingCount, greaterThanOrEqualTo(1));
    final aOutboxBefore = prefs.getString(
      AccountScope.scopedKey('outbox_v1', scopeIdA),
    );
    expect(aOutboxBefore, contains('A 的离线待办'));

    // 预览：只统计、不改任何状态。
    final preview = await s.previewConnectionSwitch(
      url: fake.baseUrl,
      key: 'key-b',
    );
    expect(preview.sameConfig, isFalse);
    expect(preview.isLogout, isFalse);
    expect(preview.outboxPending, greaterThanOrEqualTo(1));
    expect(preview.hasPending, isTrue);
    expect(preview.summary, contains('待发送'));
    expect(s.apiKey, 'key-a');
    expect(s.accountScopeKey, scopeA);

    // 未确认：抛 ConnectionSwitchPendingException，配置/数据/分区均不变。
    await expectLater(
      s.saveConnection(url: fake.baseUrl, key: 'key-b'),
      throwsA(isA<ConnectionSwitchPendingException>()),
    );
    expect(s.apiKey, 'key-a');
    expect(s.serverUrl, fake.baseUrl);
    expect(s.accountScopeKey, scopeA);
    expect(s.todos.map((e) => e['id']), contains('t-a'));
    expect(prefs.getString('server_url'), fake.baseUrl);
    expect(prefs.getString('api_key'), 'key-a');
    expect(s.outbox.entries, isNotEmpty);

    // 确认切换：配置更新、内存清空、发件箱绑定空占位，旧分区队列保持不动。
    final putCountBefore = fake.requestsTo('PUT', '/api/todos').length;
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-b',
      confirmed: true,
    );
    expect(s.apiKey, 'key-b');
    expect(s.accountScopeKey, '');
    expect(s.todos, isEmpty);
    expect(s.currentMember, isNull);
    expect(s.outbox.entries, isEmpty);
    expect(s.outbox.isBoundEmpty, isTrue);
    expect(
      prefs.getString(AccountScope.scopedKey('outbox_v1', scopeIdA)),
      aOutboxBefore,
    );

    // B 同步：新分区为 B，B 期间不发送 A 的待发写入。
    fake.forcePutStatus = 200;
    await s.syncAll();
    final scopeB = '$base|inst-a|u2';
    expect(s.accountScopeKey, scopeB);
    expect(s.currentMember?['id'], 'u2');
    expect(
      s.todos.any((t) => (t['title'] ?? '') == 'A 的离线待办'),
      isFalse,
    );
    final putsAfterSwitch = fake
        .requestsTo('PUT', '/api/todos')
        .sublist(putCountBefore);
    expect(putsAfterSwitch, isEmpty, reason: 'A 的待发队列绝不能发到 B');
    expect(s.outbox.entries, isEmpty);
  });

  test('旧账号的晚到回包被丢弃：不写入新状态也不污染 A 的分区缓存', () async {
    final fake = await _startFake();
    fake.memberByKey['key-a'] = {'id': 'u1', 'name': '小明', 'role': 'member'};
    fake.memberByKey['key-b'] = {'id': 'u2', 'name': '小红', 'role': 'member'};
    fake.seed('todos', {'id': 't-a', 'title': 'A 的待办', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
    });
    final prefs = await SharedPreferences.getInstance();
    final s = AppState();
    addTearDown(s.dispose);
    await s.init();
    final base = AccountScope.normalizeServerUrl(fake.baseUrl);
    final scopeIdA = AccountScope.scopeIdOf('$base|inst-a|u1');
    expect(s.accountScopeKey, '$base|inst-a|u1');
    expect(s.todos.map((e) => e['id']), contains('t-a'));

    // 挂起 A 的 /api/todos 回包，再发起一轮全量同步（在途）。
    final gate = fake.hold('GET', '/api/todos');
    final slowSync = s.syncAll();
    await _waitFor(
      () => fake.requestsTo('GET', '/api/todos').isNotEmpty,
      reason: 'A 同步到达 /api/todos',
    );
    // 回包前切换到 B 并确认。
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-b',
      confirmed: true,
    );
    expect(s.apiKey, 'key-b');
    expect(s.accountScopeKey, '');
    expect(s.todos, isEmpty);

    // 放行旧回包。
    gate.complete();
    await slowSync;

    // 旧账号数据没有出现在新状态里。
    expect(s.accountScopeKey, '');
    expect(s.currentMember, isNull);
    expect(s.todos, isEmpty);
    expect(s.lastSyncTime, isNull);
    // A 的分区缓存原样保留。
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdA)),
      contains('t-a'),
    );
  });

  test('A→B→A：回到 A 后缓存/游标/发件箱恢复，A 的队列从未发到 B', () async {
    final fake = await _startFake();
    fake.memberByKey['key-a'] = {'id': 'u1', 'name': '小明', 'role': 'member'};
    fake.memberByKey['key-b'] = {'id': 'u2', 'name': '小红', 'role': 'member'};
    fake.seed('todos', {'id': 't-a', 'title': 'A 的待办', 'is_completed': 0});
    fake.forcePutStatus = 503;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
    });
    final prefs = await SharedPreferences.getInstance();
    final s = AppState();
    addTearDown(s.dispose);
    await s.init();
    final base = AccountScope.normalizeServerUrl(fake.baseUrl);
    final scopeA = '$base|inst-a|u1';
    final scopeB = '$base|inst-a|u2';
    final idA = AccountScope.scopeIdOf(scopeA);
    final idB = AccountScope.scopeIdOf(scopeB);
    expect(s.accountScopeKey, scopeA);

    // A 的离线待发写（PUT 503 保持 pending）。
    await s.addTodo('A 的离线待办');
    await _waitFor(() => !s.outbox.isFlushing, reason: 'A flush settle');
    expect(s.outbox.pendingCount, 1);
    expect(
      prefs.getString(AccountScope.scopedKey('sync_cursor_v1', idA)),
      isNotNull,
    );
    final putMarkBeforeB = fake.requestsTo('PUT', '/api/todos').length;

    // 切到 B 并同步。
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-b',
      confirmed: true,
    );
    fake.forcePutStatus = 200;
    await s.syncAll();
    expect(s.accountScopeKey, scopeB);
    expect(s.currentMember?['id'], 'u2');
    expect(
      s.todos.any((t) => (t['title'] ?? '') == 'A 的离线待办'),
      isFalse,
    );
    expect(s.outbox.entries, isEmpty);
    final bCacheBefore = prefs.getString(
      AccountScope.scopedKey('cache_todos', idB),
    );
    expect(bCacheBefore, isNotNull);
    // B 期间没有任何 A 的待发写入被发送。
    expect(
      fake
          .requestsTo('PUT', '/api/todos')
          .sublist(putMarkBeforeB)
          .where((r) => (r['body']?['title'] ?? '') == 'A 的离线待办'),
      isEmpty,
      reason: 'B 在线期间 A 的队列条目不得发送',
    );
    final putMark = fake.requestsTo('PUT', '/api/todos').length;

    // 切回 A：缓存/游标/发件箱恢复，补发 A 的待发写（只发给 key-a）。
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-a',
      confirmed: true,
    );
    expect(s.accountScopeKey, '');
    expect(s.todos, isEmpty);
    await s.syncAll();
    expect(s.accountScopeKey, scopeA);
    expect(s.currentMember?['id'], 'u1');
    expect(s.todos.map((e) => e['id']), contains('t-a'));
    expect(
      s.todos.any((t) => (t['title'] ?? '') == 'A 的离线待办'),
      isTrue,
    );
    expect(s.outbox.pendingCount, 0);
    expect(s.outbox.storageKey, AccountScope.scopedKey('outbox_v1', idA));
    expect(
      prefs.getString(AccountScope.scopedKey('sync_cursor_v1', idA)),
      isNotNull,
    );
    final putsAfterBack = fake
        .requestsTo('PUT', '/api/todos')
        .sublist(putMark);
    expect(putsAfterBack, isNotEmpty);
    expect(putsAfterBack.every((r) => r['apiKey'] == 'key-a'), isTrue);
    expect(
      putsAfterBack.any(
        (r) => (r['body']?['title'] ?? '') == 'A 的离线待办',
      ),
      isTrue,
    );
    // B 的分区缓存保持完整（未被 A 覆盖）。
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', idB)),
      bCacheBefore,
    );
  });

  test('归属有歧义的旧数据被封存而非迁移，可整体恢复', () async {
    final fake = await _startFake();
    fake.instance = 'inst-new';
    fake.seed('todos', {'id': 't-new', 'title': '新实例待办', 'is_completed': 0});
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
      'cache_todos': jsonEncode([
        {'id': 'legacy-1', 'title': '归属不明的旧待办'},
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    // 该入口此前确认过另一个实例：旧全局缓存归属有歧义。
    await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: fake.baseUrl,
      memberId: 'u1',
      instanceId: 'inst-old',
    );
    final oldScope =
        '${AccountScope.normalizeServerUrl(fake.baseUrl)}|inst-old|u1';
    final oldId = AccountScope.scopeIdOf(oldScope);
    await prefs.setString(
      AccountScope.scopedKey('cache_todos', oldId),
      jsonEncode([
        {'id': 'old-partition'},
      ]),
    );

    final s = AppState();
    addTearDown(s.dispose);
    await s.init();
    final newScope =
        '${AccountScope.normalizeServerUrl(fake.baseUrl)}|inst-new|u1';
    final newId = AccountScope.scopeIdOf(newScope);
    expect(s.accountScopeKey, newScope);
    expect(s.serverInstance, 'inst-new');

    // 旧全局 key 已移除并封存登记；没有迁入新分区。
    expect(prefs.getString('cache_todos'), isNull);
    final scopedNew = prefs.getString(
      AccountScope.scopedKey('cache_todos', newId),
    );
    if (scopedNew != null) {
      expect(scopedNew, isNot(contains('legacy-1')));
    }
    expect(s.todos.map((e) => e['id']), contains('t-new'));
    expect(s.todos.map((e) => e['id']), isNot(contains('legacy-1')));
    final sealed = AccountScope.sealedIndex(prefs);
    expect(sealed, isNotEmpty);
    expect(sealed.last['original'], 'cache_todos');
    expect(sealed.last['reason'], 'ambiguous_owner');
    // 旧实例自己的分区数据仍在。
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', oldId)),
      contains('old-partition'),
    );
    // 恢复入口：写回原 key。
    expect(await AccountScope.restoreSealedKey(prefs, 'cache_todos'), isTrue);
    expect(prefs.getString('cache_todos'), contains('legacy-1'));
  });

  test('离线首启只读上次确认分区，不加载其它分区与旧全局缓存', () async {
    // 先占用端口再关闭，保证连接被拒绝（离线）。
    final tmp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final deadUrl = 'http://127.0.0.1:${tmp.port}';
    await tmp.close(force: true);
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': deadUrl,
      'api_key': 'key-a',
      'cache_todos': jsonEncode([
        {'id': 'legacy-plain'},
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final scopeA = '${AccountScope.normalizeServerUrl(deadUrl)}|inst-a|u1';
    final scopeB = '${AccountScope.normalizeServerUrl(deadUrl)}|inst-a|u2';
    final idA = AccountScope.scopeIdOf(scopeA);
    final idB = AccountScope.scopeIdOf(scopeB);
    await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: deadUrl,
      memberId: 'u1',
      instanceId: 'inst-a',
    );
    await prefs.setString(
      AccountScope.scopedKey('cache_todos', idA),
      jsonEncode([
        {'id': 'a-todo', 'title': 'A 的缓存'},
      ]),
    );
    await prefs.setString(
      AccountScope.scopedKey('cache_todos', idB),
      jsonEncode([
        {'id': 'b-todo', 'title': 'B 的缓存'},
      ]),
    );
    await prefs.setString(
      AccountScope.scopedKey('sync_cursor_v1', idA),
      jsonEncode({'todos': 7}),
    );
    await prefs.setString(
      AccountScope.scopedKey('outbox_v1', idA),
      jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'a-off',
          'payload': {'id': 'a-off', 'title': 'A 离线'},
          'status': 'pending',
        },
      ]),
    );
    await prefs.setString(
      AccountScope.scopedKey('outbox_v1', idB),
      jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'b-off',
          'payload': {'id': 'b-off', 'title': 'B 离线'},
          'status': 'pending',
        },
      ]),
    );

    final s = AppState();
    addTearDown(s.dispose);
    var localBeforeNetwork = false;
    s.addListener(() {
      if (s.initLocalReady && s.isSyncing) localBeforeNetwork = true;
    });
    await s.init();
    expect(s.accountScopeKey, scopeA);
    expect(s.confirmedIdentity?.memberId, 'u1');
    expect(s.todos.map((e) => e['id']), ['a-todo']);
    expect(s.todos.any((e) => e['id'] == 'b-todo'), isFalse);
    expect(s.todos.any((e) => e['id'] == 'legacy-plain'), isFalse);
    // 只加载并绑定 A 自己的队列（不展示 B 的待发项）。
    expect(s.outbox.entries.map((e) => e.id), ['a-off']);
    expect(s.outbox.storageKey, AccountScope.scopedKey('outbox_v1', idA));
    // 离线时各阶段最终都标记完成，且本地阶段在同步开始/完成前即置位。
    expect(localBeforeNetwork, isTrue);
    expect(s.initLocalReady, isTrue);
    expect(s.initCurrentPageReady, isTrue);
    expect(s.initBackgroundDone, isTrue);
  });

  test('待发队列只在 /api/me 确认身份并按已确认分区绑定之后补发：确认前绝不发送', () async {
    final fake = await _startFake();
    final base = AccountScope.normalizeServerUrl(fake.baseUrl);
    final scopeA = '$base|inst-a|u1';
    final idA = AccountScope.scopeIdOf(scopeA);
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
      AccountScope.scopedKey('outbox_v1', idA): jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'off-before-confirm',
          'payload': {
            'id': 'off-before-confirm',
            'title': '确认前不得发送',
            'is_completed': 0,
          },
          'status': 'pending',
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final s = AppState();
    addTearDown(s.dispose);
    // 卡住 /api/me：身份尚未确认时观察是否会发生任何待发写入。
    final gate = fake.hold('GET', '/api/me');
    final initFuture = s.init();
    await _waitFor(
      () => fake.requestsTo('GET', '/api/me').isNotEmpty,
      reason: '/api/me 已发出',
    );
    expect(s.confirmedIdentity, isNull);
    expect(s.accountScopeKey, '');
    expect(fake.requestsTo('PUT', '/api/todos'), isEmpty);
    // 待发项仍原样留在它自己的分区里，没有被读取进当前未确认的账号或删除。
    expect(
      prefs.getString(AccountScope.scopedKey('outbox_v1', idA)),
      contains('确认前不得发送'),
    );

    // 放行 /api/me：确认身份、绑定 A 的分区后，才补发 A 的待发写入。
    gate.complete();
    await initFuture;
    await _waitFor(
      () =>
          fake.requestsTo('PUT', '/api/todos').isNotEmpty &&
          s.outbox.pendingCount == 0,
      reason: '确认身份后补发完成',
    );
    expect(s.confirmedIdentity?.memberId, 'u1');
    expect(s.accountScopeKey, scopeA);
    final puts = fake.requestsTo('PUT', '/api/todos');
    expect(puts.every((r) => r['apiKey'] == 'key-a'), isTrue);
    expect(
      puts.any((r) => (r['body']?['title'] ?? '') == '确认前不得发送'),
      isTrue,
    );
    final meIdx = fake.requests.indexWhere(
      (r) => r['method'] == 'GET' && r['path'] == '/api/me',
    );
    final firstPutIdx = fake.requests.indexWhere(
      (r) => r['method'] == 'PUT' && r['path'] == '/api/todos',
    );
    expect(meIdx, greaterThanOrEqualTo(0));
    expect(firstPutIdx, greaterThan(meIdx), reason: '待发写入必须发生在 /api/me 确认之后');
    expect(s.outbox.pendingCount, 0);
  });

  test('切号后未确认期间后台与启动同步都不补发旧队列；再回旧账号也须等 /api/me', () async {
    final fake = await _startFake();
    fake.memberByKey['key-a'] = {'id': 'u1', 'name': '小明', 'role': 'member'};
    fake.memberByKey['key-b'] = {'id': 'u2', 'name': '小红', 'role': 'member'};
    fake.forcePutStatus = 503;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': fake.baseUrl,
      'api_key': 'key-a',
    });
    final s = AppState();
    addTearDown(s.dispose);
    await s.init();
    final base = AccountScope.normalizeServerUrl(fake.baseUrl);
    final scopeA = '$base|inst-a|u1';
    final idA = AccountScope.scopeIdOf(scopeA);
    expect(s.accountScopeKey, scopeA);
    await s.addTodo('A 的离线待办');
    await _waitFor(() => !s.outbox.isFlushing, reason: 'A flush settle');
    expect(s.outbox.pendingCount, 1);
    final putMarkAfterA = fake.requestsTo('PUT', '/api/todos').length;

    // 切到 B（已确认切换但尚未同步确认新身份）：旧队列不可见，也不会被任何触发补发。
    fake.forcePutStatus = 200;
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-b',
      confirmed: true,
    );
    expect(s.accountScopeKey, '');
    expect(s.confirmedIdentity, isNull);
    expect(s.outbox.isBoundEmpty, isTrue);
    // 卡住 B 的 /api/me，模拟未确认期间的同步窗口与后台触发。
    final gateB = fake.hold('GET', '/api/me');
    final syncFuture = s.syncAll();
    await _waitFor(
      () => fake.requestsTo('GET', '/api/me').isNotEmpty,
      reason: 'B 的 /api/me 已发出',
    );
    expect(s.confirmedIdentity, isNull);
    expect(
      fake
          .requestsTo('PUT', '/api/todos')
          .sublist(putMarkAfterA)
          .where((r) => (r['body']?['title'] ?? '') == 'A 的离线待办'),
      isEmpty,
      reason: 'B 身份未确认前不得补发 A 的待发写入',
    );
    gateB.complete();
    await syncFuture;
    expect(s.confirmedIdentity?.memberId, 'u2');
    expect(s.accountScopeKey, '$base|inst-a|u2');
    expect(
      fake
          .requestsTo('PUT', '/api/todos')
          .sublist(putMarkAfterA)
          .where((r) => (r['body']?['title'] ?? '') == 'A 的离线待办'),
      isEmpty,
      reason: 'B 在线期间也不得补发 A 的待发写入',
    );
    // A 的分区队列仍在。
    expect(
      (await SharedPreferences.getInstance()).getString(
        AccountScope.scopedKey('outbox_v1', idA),
      ),
      contains('A 的离线待办'),
    );

    // 切回 A：先确认保存连接清空内存；在 /api/me 确认 A 之前同样不补发。
    await s.saveConnection(
      url: fake.baseUrl,
      key: 'key-a',
      confirmed: true,
    );
    expect(s.accountScopeKey, '');
    final gateA = fake.hold('GET', '/api/me');
    final backFuture = s.syncAll();
    await _waitFor(
      () => fake.requestsTo('GET', '/api/me').length >= 3,
      reason: '回到 A 后 /api/me 已发出',
    );
    expect(
      fake
          .requestsTo('PUT', '/api/todos')
          .sublist(putMarkAfterA)
          .where((r) => (r['body']?['title'] ?? '') == 'A 的离线待办'),
      isEmpty,
      reason: '/api/me 确认前不得补发回 A 的队列',
    );
    gateA.complete();
    await backFuture;
    await _waitFor(
      () =>
          s.outbox.pendingCount == 0 &&
          fake
              .requestsTo('PUT', '/api/todos')
              .sublist(putMarkAfterA)
              .any((r) => (r['body']?['title'] ?? '') == 'A 的离线待办'),
      reason: '确认 A 后补发完成',
    );
    final backPuts = fake
        .requestsTo('PUT', '/api/todos')
        .sublist(putMarkAfterA)
        .where((r) => (r['body']?['title'] ?? '') == 'A 的离线待办')
        .toList();
    expect(backPuts.every((r) => r['apiKey'] == 'key-a'), isTrue);
  });

  test('probeServer / testConnection 只读探测：不调用 /api/me、不带 X-API-Key、不改任何状态', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((req) async {
      requests.add(<String, dynamic>{
        'method': req.method,
        'path': req.uri.path,
        'apiKey': req.headers.value('x-api-key'),
      });
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/healthz') {
        req.response.write(
          jsonEncode({
            'status': 'ok',
            'version': '1.6.0',
            'instance': 'inst-a',
          }),
        );
      } else {
        req.response.statusCode = 404;
        req.response.write(jsonEncode({'message': 'not found'}));
      }
      await req.response.close();
    });
    final baseUrl = 'http://127.0.0.1:${server.port}';
    const secretKey = 'secret-key-should-not-leak';
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'http://original.invalid:3000',
      'api_key': 'original-key',
      'outbox_v1': jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'pending-1',
          'payload': {'id': 'pending-1', 'title': '待发'},
          'status': 'pending',
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final outboxRawBefore = prefs.getString('outbox_v1');

    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = secretKey
      ..currentMember = {'id': 'u1', 'name': '小明', 'role': 'member'};
    addTearDown(s.dispose);
    s.outbox.attach(prefs);
    expect(s.outbox.pendingCount, 1);

    final probe = await s.probeServer('  $baseUrl  ');
    expect(probe.ok, isTrue);
    expect(probe.version, '1.6.0');
    expect(probe.instance, 'inst-a');
    expect(probe.elapsedMs, greaterThanOrEqualTo(0));

    final msg = await s.testConnection();
    expect(msg, contains('连接成功'));
    expect(msg, contains('服务 v1.6.0'));
    expect(msg, contains('仅检测地址，未验证密钥'));

    // 只访问只读健康接口，不带 X-API-Key，不调用 /api/me。
    expect(requests.map((r) => r['path']).toSet(), {'/healthz'});
    expect(requests.every((r) => r['apiKey'] == null), isTrue);
    // 不改任何状态/配置/队列/磁盘内容。
    expect(s.serverUrl, baseUrl);
    expect(s.apiKey, secretKey);
    expect(s.currentMember?['id'], 'u1');
    expect(s.outbox.pendingCount, 1);
    expect(s.outbox.entries.single.id, 'pending-1');
    expect(prefs.getString('server_url'), 'http://original.invalid:3000');
    expect(prefs.getString('api_key'), 'original-key');
    expect(prefs.getString('outbox_v1'), outboxRawBefore);

    // 失败：probe 返回 failureKind；testConnection 抛 StateError('连接失败…')。
    final tmp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final deadUrl = 'http://127.0.0.1:${tmp.port}';
    await tmp.close(force: true);
    final s2 = AppState()
      ..serverUrl = deadUrl
      ..apiKey = 'key-2';
    addTearDown(s2.dispose);
    final bad = await s2.probeServer(deadUrl);
    expect(bad.ok, isFalse);
    expect(bad.failureKind, isNotNull);
    await expectLater(
      s2.testConnection(),
      throwsA(
        predicate(
          (e) => e is StateError && e.message.toString().startsWith('连接失败'),
        ),
      ),
    );
    expect(bad, isA<ConnectionProbeResult>());
  });
}
