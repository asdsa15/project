// LifeOS v2.1 P0-A §3.2.3：旧服务端缺少 instance 时按独立配置隔离（noinstance）。
//
// 覆盖：
//  - `/api/me` 只返回 member（无 instance / capabilities）时，同步后缓存、游标与本地库
//    都落在 `<url>|noinstance|<member>` 分区；
//  - 同一 URL 的另一成员、同一成员的另一 URL 各自隔离，A→B→A 恢复原分区；
//  - 离线首启只读上次确认的 noinstance 分区，不加载旧版未分区缓存。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/local_db.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 旧式服务端：`/api/me` 只返回 member，不返回 instance/capabilities。
class _OldServer {
  _OldServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final Map<String, Map<String, dynamic>> membersByKey =
      <String, Map<String, dynamic>>{
        'key-a': <String, dynamic>{'id': 'm1', 'name': '小明', 'role': 'member'},
        'key-b': <String, dynamic>{'id': 'm2', 'name': '小红', 'role': 'member'},
      };
  final Map<String, Map<String, List<Map<String, dynamic>>>> store =
      <String, Map<String, List<Map<String, dynamic>>>>{};
  final Map<String, int> _seq = <String, int>{};

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  void seed(String memberId, String resource, Map<String, dynamic> row) {
    final key = '$memberId|$resource';
    final seq = (_seq[key] ?? 0) + 1;
    _seq[key] = seq;
    store
        .putIfAbsent(memberId, () => <String, List<Map<String, dynamic>>>{})
        .putIfAbsent(resource, () => <Map<String, dynamic>>[])
        .add(<String, dynamic>{...row, 'change_seq': seq});
  }

  Future<void> _handle(HttpRequest req) async {
    req.response.headers.contentType = ContentType.json;
    final path = req.uri.path;
    final method = req.method;
    final member = membersByKey[req.headers.value('x-api-key') ?? ''];
    if (method == 'GET' && path == '/api/me') {
      if (member == null) {
        req.response.statusCode = 401;
        req.response.write(jsonEncode(<String, dynamic>{'error': 'unauthorized'}));
      } else {
        // 旧服务端：只有 member，没有 instance / capabilities / perm_versions。
        req.response.write(jsonEncode(<String, dynamic>{'member': member}));
      }
      await req.response.close();
      return;
    }
    if (member == null) {
      req.response.statusCode = 401;
      req.response.write(jsonEncode(<String, dynamic>{'error': 'unauthorized'}));
      await req.response.close();
      return;
    }
    if (method == 'GET' && path == '/api/briefings/today') {
      req.response.write(jsonEncode(<String, dynamic>{'briefing': null}));
    } else if (method == 'GET' && path == '/api/family/members') {
      req.response.write(jsonEncode(<String, dynamic>{'members': <dynamic>[]}));
    } else if (method == 'GET' && path == '/api/perm-versions') {
      req.response.write(
        jsonEncode(<String, dynamic>{
          'versions': <String, dynamic>{'trips': 0},
        }),
      );
    } else if (method == 'GET' && path == '/api/recycle') {
      req.response.write(
        jsonEncode(<String, dynamic>{
          'items': <dynamic>[],
          'has_more': false,
          'next_cursor': null,
        }),
      );
    } else if (method == 'GET' && path.startsWith('/api/')) {
      final resource = path.substring('/api/'.length);
      final memberId = member['id'].toString();
      final rows = store[memberId]?[resource] ?? const <Map<String, dynamic>>[];
      final after = int.tryParse(req.uri.queryParameters['after_seq'] ?? '') ?? 0;
      final filtered = rows
          .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
          .toList();
      int? maxSeq;
      for (final r in filtered) {
        final seq = (r['change_seq'] as num?)?.toInt();
        if (seq != null && (maxSeq == null || seq > maxSeq)) maxSeq = seq;
      }
      req.response.write(
        jsonEncode(<String, dynamic>{
          'items': filtered,
          'has_more': false,
          'next_cursor': null,
          'next_seq': maxSeq,
        }),
      );
    } else {
      req.response.statusCode = 404;
      req.response.write(jsonEncode(<String, dynamic>{'message': 'not found'}));
    }
    await req.response.close();
  }
}

Future<_OldServer> _startOldServer() async {
  final raw = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => raw.close(force: true));
  return _OldServer(raw);
}

Future<LocalDatabase> _openMemoryDb() async {
  final db = await LocalDatabase.open(executor: NativeDatabase.memory());
  addTearDown(db.close);
  return db;
}

String _scopeKey(String baseUrl, String memberId) => AccountScope.scopeKeyFor(
  serverUrl: baseUrl,
  memberId: memberId,
  instanceId: '',
);

Map<String, dynamic> _todo(String id, String title) =>
    <String, dynamic>{'id': id, 'title': title, 'is_completed': 0};

Map<String, dynamic> _tx(String id, double amount) => <String, dynamic>{
  'id': id,
  'owner_id': 'u1',
  'amount': amount,
  'type': 'expense',
  'category': '餐饮',
  'note': id,
  'occurred_at': '2026-12-20T09:00:00',
  'created_at': '2026-12-20T09:00:00',
  'updated_at': '2026-12-20T09:00:00',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides? previousOverrides;

  setUp(() async {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    await SyncToggles.instance.load(prefs);
    for (final key in SyncToggleKeys.all) {
      await SyncToggles.instance.set(key, true);
    }
  });

  tearDown(() async {
    HttpOverrides.global = previousOverrides;
    for (final key in SyncToggleKeys.all) {
      await SyncToggles.instance.set(key, true);
    }
  });

  test('无 instance 服务端：noinstance 分区隔离（成员/地址）、A→B→A 恢复、本地库同分区', () async {
    final server1 = await _startOldServer();
    final server2 = await _startOldServer();
    server1.seed('m1', 'todos', _todo('a1', 'A1'));
    server1.seed('m1', 'transactions', _tx('tx-a1', 10));
    server1.seed('m2', 'todos', _todo('b1', 'B1'));
    server1.seed('m2', 'transactions', _tx('tx-b1', 20));
    server2.seed('m1', 'todos', _todo('c1', 'C1'));
    server2.seed('m1', 'transactions', _tx('tx-c1', 30));

    final db = await _openMemoryDb();
    final s = AppState()
      ..serverUrl = server1.baseUrl
      ..apiKey = 'key-a';
    s.localDbOpener = () async => db;
    addTearDown(s.dispose);
    final prefs = await SharedPreferences.getInstance();

    final scopeA = _scopeKey(server1.baseUrl, 'm1');
    final scopeB = _scopeKey(server1.baseUrl, 'm2');
    final scopeC = _scopeKey(server2.baseUrl, 'm1');
    expect(scopeA, endsWith('|noinstance|m1'));

    // --- A：server1 的 m1
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.accountScopeKey, scopeA);
    expect(s.serverInstance, '');
    expect(s.confirmedIdentity?.instanceId, '');
    expect(s.batchPullEnabled, isFalse, reason: '无实例标识不做批量拉取协商');
    expect(s.lastSyncTransport, 'legacy');
    expect(s.todos.map((e) => e['id']), <String>['a1']);
    final scopeIdA = AccountScope.scopeIdOf(scopeA);
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdA)),
      contains('a1'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey('sync_cursor_v1', scopeIdA)),
      contains('"todos":1'),
    );
    expect(prefs.getString('cache_todos'), isNull, reason: '不写旧版全局 key');
    expect(prefs.getString('sync_cursor_v1'), isNull);
    final dbA = await db.readScopedRows('transactions', scope: scopeA);
    expect(dbA.map((r) => r['id']), <String>['tx-a1']);
    final allTxA = await db.readAll('transactions');
    expect(
      allTxA.every((r) => r['account_scope'] == scopeA),
      isTrue,
    );
    expect(
      (await db.readSyncState(scopeA, 'transactions'))!.afterSeq,
      1,
    );

    // --- B：同一 URL 的另一成员
    await s.saveConnection(url: server1.baseUrl, key: 'key-b');
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.accountScopeKey, scopeB);
    expect(s.todos.map((e) => e['id']), <String>['b1']);
    final scopeIdB = AccountScope.scopeIdOf(scopeB);
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdB)),
      contains('b1'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdA)),
      contains('a1'),
      reason: 'A 的分区缓存不被 B 覆盖',
    );
    expect(
      (await db.readScopedRows('transactions', scope: scopeB)).map((r) => r['id']),
      <String>['tx-b1'],
    );
    expect(
      (await db.readScopedRows('transactions', scope: scopeA)).map((r) => r['id']),
      <String>['tx-a1'],
      reason: '本地库按 scope 隔离',
    );

    // --- C：不同 URL 的同一成员
    await s.saveConnection(url: server2.baseUrl, key: 'key-a');
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.accountScopeKey, scopeC);
    expect(s.todos.map((e) => e['id']), <String>['c1']);
    final scopeIdC = AccountScope.scopeIdOf(scopeC);
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdC)),
      contains('c1'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', scopeIdA)),
      contains('a1'),
      reason: '不同地址互不覆盖',
    );
    expect(
      (await db.readScopedRows('transactions', scope: scopeC)).map((r) => r['id']),
      <String>['tx-c1'],
    );

    // --- A → B → A 恢复
    await s.saveConnection(url: server1.baseUrl, key: 'key-a');
    await s.syncAll();
    expect(s.accountScopeKey, scopeA);
    expect(s.todos.map((e) => e['id']), <String>['a1']);
    final allScopes = (await db.readAll('transactions'))
        .map((r) => r['account_scope'])
        .toSet();
    expect(allScopes, containsAll(<String>[scopeA, scopeB, scopeC]));

    // 离线首启：新 AppState 只读上次确认的 noinstance 分区，不加载旧版全局 key。
    await prefs.setString('cache_todos', jsonEncode(<dynamic>[_todo('legacy', '旧全局')]));
    final offline = AppState()
      ..serverUrl = server1.baseUrl
      ..apiKey = '';
    addTearDown(offline.dispose);
    await offline.init();
    expect(offline.accountScopeKey, scopeA);
    expect(offline.confirmedIdentity?.instanceId, '');
    expect(offline.todos.map((e) => e['id']), <String>['a1']);
    expect(offline.todos.any((e) => e['id'] == 'legacy'), isFalse);
  });

  test('离线首启读取上次确认的 noinstance 分区缓存与队列', () async {
    const url = 'http://offline.example:3000';
    final scopeKey = _scopeKey(url, 'm1');
    final scopeId = AccountScope.scopeIdOf(scopeKey);
    expect(scopeKey, 'http://offline.example:3000|noinstance|m1');
    SharedPreferences.setMockInitialValues(<String, Object>{
      'cache_todos': jsonEncode(<dynamic>[_todo('legacy', '旧全局')]),
      AccountScope.scopedKey('cache_todos', scopeId): jsonEncode(
        <dynamic>[_todo('offline-1', '离线分区')],
      ),
      AccountScope.scopedKey('sync_cursor_v1', scopeId): '{"todos":3}',
    });
    final prefs = await SharedPreferences.getInstance();
    await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: url,
      memberId: 'm1',
      instanceId: '',
    );
    final s = AppState()
      ..serverUrl = url
      ..apiKey = '';
    addTearDown(s.dispose);
    await s.init();
    expect(s.accountScopeKey, scopeKey);
    expect(s.accountScopeId, scopeId);
    expect(s.todos.map((e) => e['id']), <String>['offline-1']);
    expect(s.todos.any((e) => e['id'] == 'legacy'), isFalse);
  });
}
