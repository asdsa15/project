// LifeOS v2.1 · 本地库事务增量同步 / 局部缓存保存测试（P1-B §8 A/B）。
//
// 使用真实内存 SQLite（NativeDatabase.memory()）注入 AppState.localDbOpener。
// 覆盖：
//  1) 已验证分区 + localDeltaTables 开启：批量同步把 transactions/messages/trips 写入
//     本地库（account_scope = accountScopeKey，水位 = 游标，commit_version 递增）；
//     增量（replace=false）不删除缺失行；force 全量快照软删缺失并替换；
//  2) 本地库不可用时同步/prefs 不受影响（localDeltaStatus = error，游标照常推进）；
//  3) 局部缓存保存：全量同步按受影响资源写缓存（记录 lastSavedCacheResources），
//     独立 syncResource 只写该资源，unchanged 批量结果不写资源缓存。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/local_db.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _PullHandler =
    Future<Map<String, dynamic>> Function(
      Map<String, dynamic> body,
      int callIndex,
    );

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
  _PullHandler? onPull;
  int pullCallCount = 0;
  final List<Map<String, dynamic>> pullRequests = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> legacyNextSeq = <String, int>{};

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  List<Map<String, dynamic>> requestsTo(String method, String path) =>
      requests
          .where((r) => r['method'] == method && r['path'] == path)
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
      'body': body,
    });
    var status = 200;
    Map<String, dynamic> result = <String, dynamic>{};
    try {
      if (method == 'GET' && path == '/api/me') {
        result = <String, dynamic>{
          'member': member,
          'instance': instance,
          'server_time': '2026-12-21T00:00:00.000Z',
          'capabilities': <String, dynamic>{'sync_pull': 1},
          'perm_versions': <String, dynamic>{'trips': 0},
        };
      } else if (method == 'GET' && path == '/api/briefings/today') {
        result = <String, dynamic>{'briefing': null};
      } else if (method == 'GET' && path == '/api/family/members') {
        result = <String, dynamic>{'members': <dynamic>[]};
      } else if (method == 'GET' && path == '/api/perm-versions') {
        result = <String, dynamic>{
          'versions': <String, dynamic>{'trips': 0},
        };
      } else if (method == 'POST' && path == '/api/sync/pull') {
        pullCallCount++;
        final reqBody = body ?? <String, dynamic>{};
        pullRequests.add(reqBody);
        result = await onPull!(reqBody, pullCallCount);
      } else if (method == 'GET' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final after = int.tryParse(query['after_seq'] ?? '') ?? 0;
        final rows = (store[resource] ?? const <Map<String, dynamic>>[])
            .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
            .toList();
        result = <String, dynamic>{
          'items': rows,
          'has_more': false,
          'next_cursor': null,
          'next_seq': legacyNextSeq[resource] ?? after,
        };
      } else {
        status = 404;
        result = <String, dynamic>{'message': 'not found: $method $path'};
      }
    } catch (e) {
      status = 500;
      result = <String, dynamic>{'message': '$e'};
    }
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(result));
    await req.response.close();
  }
}

Map<String, dynamic> _result(
  String resource,
  String status, {
  List<Map<String, dynamic>> rows = const <Map<String, dynamic>>[],
  int nextSeq = 10,
  bool permChanged = false,
}) => <String, dynamic>{
  'resource': resource,
  'status': status,
  'rows': rows,
  'has_more': false,
  'next_cursor': null,
  'next_seq': nextSeq,
  'upper_bound': nextSeq,
  'perm_changed': permChanged,
};

Map<String, dynamic> _pullResponse({
  required Map<String, dynamic> body,
  required Map<String, dynamic> Function(String resource) build,
  String instance = 'inst-a',
}) {
  final resources = (body['resources'] as List<dynamic>? ?? <dynamic>[])
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .toList();
  return <String, dynamic>{
    'protocol': 1,
    'request_id': 'r',
    'server_time': '2026-12-21T00:00:00.000Z',
    'instance': instance,
    'generation': 1,
    'member': <String, dynamic>{'id': 'u1', 'name': '小明', 'role': 'member'},
    'perm_versions': <String, dynamic>{'trips': 0},
    'instance_changed': false,
    'timings_ms': <String, dynamic>{'total': 1, 'sql': 0},
    'members': <String, dynamic>{'status': 'ok', 'items': <dynamic>[]},
    'briefing': <String, dynamic>{
      'status': 'not_found',
      'today': '2026-12-21',
      'is_today': false,
      'is_shared': false,
      'briefing': null,
    },
    'results': <Map<String, dynamic>>[
      for (final r in resources) build(r['resource'] as String),
    ],
  };
}

Map<String, dynamic> _tx(String id, {double amount = 10, int seq = 0}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'amount': amount,
      'type': 'expense',
      'category': '餐饮',
      'note': '测试$id',
      'occurred_at': '2026-12-20T09:00:00',
      'created_at': '2026-12-20T09:00:00',
      'updated_at': '2026-12-20T09:00:00',
      'change_seq': seq,
    };

Map<String, dynamic> _msg(String id, {String content = '消息', int seq = 0}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'author_name': '小明',
      'content': content,
      'seq': 1,
      'created_at': '2026-12-20T10:00:00',
      'updated_at': '2026-12-20T10:00:00',
      'change_seq': seq,
    };

Map<String, dynamic> _trip(String id, {String city = '杭州', int seq = 0}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'city_name': city,
      'start_date': '2026-10-01',
      'change_seq': seq,
    };

String _scopedKey(AppState s, String base) =>
    s.accountScopeId.isEmpty
        ? base
        : AccountScope.scopedKey(base, s.accountScopeId);

Future<Map<String, dynamic>> _cursorsOf(AppState s) async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString(_scopedKey(s, 'sync_cursor_v1'));
  if (raw == null || raw.isEmpty) return <String, dynamic>{};
  return Map<String, dynamic>.from(jsonDecode(raw) as Map);
}

Future<_FakeServer> _startFake() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return _FakeServer(server);
}

Future<void> _enableAllToggles() async {
  final prefs = await SharedPreferences.getInstance();
  await SyncToggles.instance.load(prefs);
  for (final key in SyncToggleKeys.all) {
    await SyncToggles.instance.set(key, true);
  }
}

Future<LocalDatabase> _openMemoryDb() async {
  final db = await LocalDatabase.open(executor: NativeDatabase.memory());
  addTearDown(() async {
    await db.close();
  });
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides? previousOverrides;

  setUp(() async {
    // TestWidgetsFlutterBinding 默认拦截 HTTP 返回 400；本文件需要真实本地 HttpServer。
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _enableAllToggles();
  });

  tearDown(() async {
    HttpOverrides.global = previousOverrides;
    for (final key in SyncToggleKeys.all) {
      await SyncToggles.instance.set(key, true);
    }
  });

  test('本地事务增量：分区写入、水位=游标、commit_version 递增、增量不删缺失行、force 全量软删', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async {
      if (idx == 1) {
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'transactions') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[
                  _tx('tx1', seq: 1),
                  _tx('tx2', amount: 20, seq: 2),
                ],
                nextSeq: 21,
              );
            }
            if (resource == 'messages') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_msg('m1', seq: 1)],
                nextSeq: 22,
              );
            }
            if (resource == 'trips') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_trip('trip1', seq: 1)],
                nextSeq: 23,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 21);
          },
        );
      }
      if (idx == 2) {
        final resources = (body['resources'] as List<dynamic>).cast<Map>();
        final txReq =
            resources.firstWhere((r) => r['resource'] == 'transactions');
        expect(txReq['after_seq'], 21, reason: '增量使用持久化游标');
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'transactions') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_tx('tx2', amount: 99, seq: 25)],
                nextSeq: 30,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 30);
          },
        );
      }
      final resources = (body['resources'] as List<dynamic>).cast<Map>();
      expect(
        resources.every((r) => r['after_seq'] == 0),
        isTrue,
        reason: 'force 全量从 0 开始',
      );
      return _pullResponse(
        body: body,
        build: (resource) {
          if (resource == 'transactions') {
            return _result(
              resource,
              'ok',
              rows: <Map<String, dynamic>>[_tx('tx2', amount: 99, seq: 25)],
              nextSeq: 35,
            );
          }
          if (resource == 'messages') {
            return _result(
              resource,
              'ok',
              rows: <Map<String, dynamic>>[_msg('m2', content: '新消息', seq: 3)],
              nextSeq: 36,
            );
          }
          if (resource == 'trips') {
            return _result(
              resource,
              'ok',
              rows: <Map<String, dynamic>>[_trip('trip1', seq: 1)],
              nextSeq: 37,
            );
          }
          return _result(resource, 'unchanged', nextSeq: 35);
        },
      );
    };
    final db = await _openMemoryDb();
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    s.localDbOpener = () async => db;
    addTearDown(s.dispose);

    await s.syncAll();
    final scope = s.accountScopeKey;
    expect(scope, isNotEmpty);
    expect(scope, contains('inst-a'));
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);

    // 本地库行按分区写入（account_scope = accountScopeKey）。
    final rawTx = await db.readAll('transactions');
    expect(rawTx.map((r) => r['id']).toSet(), <String>{'tx1', 'tx2'});
    expect(rawTx.every((r) => r['account_scope'] == scope), isTrue);
    expect(
      (await db.readScopedRows('family_messages', scope: scope))
          .map((r) => r['id'])
          .toSet(),
      <String>{'m1'},
    );
    expect(
      (await db.readScopedRows('trips', scope: scope)).map((r) => r['id']).toSet(),
      <String>{'trip1'},
    );

    // 水位 = 游标，commit_version 递增。
    var cursors = await _cursorsOf(s);
    var txState = await db.readSyncState(scope, 'transactions');
    expect(txState, isNotNull);
    expect(txState!.afterSeq, cursors['transactions']);
    expect(txState.afterSeq, 21);
    expect(txState.upperBound, 21);
    expect(txState.commitVersion, 1);
    final msgState = await db.readSyncState(scope, 'family_messages');
    expect(msgState!.afterSeq, 22);
    expect(msgState.commitVersion, 1);
    expect((await db.readSyncState(scope, 'trips'))!.afterSeq, 23);
    expect(s.localDeltaStatus['transactions'], 'applied:commit1');
    expect(s.localDeltaStatus['messages'], 'applied:commit1');
    expect(s.localDeltaStatus['trips'], 'applied:commit1');

    // 第二次同步：增量（replace=false）只更新 tx2，不删除未返回的 tx1。
    await s.syncAll();
    expect(s.lastError, isNull);
    cursors = await _cursorsOf(s);
    txState = await db.readSyncState(scope, 'transactions');
    expect(txState!.afterSeq, 30);
    expect(txState.afterSeq, cursors['transactions']);
    expect(txState.commitVersion, 2);
    expect(s.localDeltaStatus['transactions'], 'applied:commit2');
    expect(
      (await db.readScopedRows('transactions', scope: scope))
          .map((r) => r['id'])
          .toSet(),
      <String>{'tx1', 'tx2'},
      reason: '增量不删除缺失行',
    );
    final activeTx2 = (await db.readScopedRows('transactions', scope: scope))
        .firstWhere((r) => r['id'] == 'tx2');
    expect(activeTx2['amount'], 99.0);

    // 强制全量（after_seq=0）：快照替换，缺失行被软删并记墓碑。
    await s.syncAllForce();
    expect(s.lastError, isNull);
    cursors = await _cursorsOf(s);
    txState = await db.readSyncState(scope, 'transactions');
    expect(txState!.afterSeq, 35);
    expect(txState.afterSeq, cursors['transactions']);
    expect(txState.commitVersion, 3);
    expect(
      (await db.readScopedRows('transactions', scope: scope))
          .map((r) => r['id'])
          .toList(),
      <String>['tx2'],
    );
    final allTx = await db.readAll('transactions');
    final tx1 = allTx.firstWhere((r) => r['id'] == 'tx1');
    expect(tx1['deleted_at'], isNotNull, reason: '全量快照缺失行被软删');
    expect(
      await db.readTombstones(scope: scope, resource: 'transactions'),
      isNotEmpty,
    );
    // messages 快照同样替换：m1 软删、m2 活跃。
    expect(
      (await db.readScopedRows('family_messages', scope: scope))
          .map((r) => r['id'])
          .toList(),
      <String>['m2'],
    );
    expect((await db.readSyncState(scope, 'family_messages'))!.afterSeq, 36);
    expect(s.transactions.map((e) => e['id']).toList(), <String>['tx2']);
    expect(s.transactions.single['amount'], 99.0);
  });

  test('本地库不可用：同步与 prefs 缓存不受影响，游标照常推进，状态记 error/skipped', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async => _pullResponse(
      body: body,
      build: (resource) {
        if (resource == 'transactions') {
          return _result(
            resource,
            'ok',
            rows: <Map<String, dynamic>>[_tx('tx1', seq: 1)],
            nextSeq: 15,
          );
        }
        return _result(resource, 'unchanged', nextSeq: 15);
      },
    );
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    s.localDbOpener = () async => throw StateError('db down');
    addTearDown(s.dispose);

    await s.syncAll();

    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.transactions.map((e) => e['id']), <String>['tx1']);
    expect((await _cursorsOf(s))['transactions'], 15);
    expect(s.localDeltaStatus['transactions'], 'error');
    expect(s.lastLocalDeltaResult, startsWith('error'));
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(_scopedKey(s, 'cache_transactions')),
      contains('tx1'),
    );

    // 关闭 localDeltaTables：跳过本地库，状态记 skipped。
    await SyncToggles.instance.set(SyncToggleKeys.localDeltaTables, false);
    await s.syncAll();
    expect(s.localDeltaStatus['transactions'], 'skipped');
    expect(s.lastError, isNull);
    expect(s.transactions.map((e) => e['id']), <String>['tx1']);
  });

  test('局部缓存保存：全量按受影响资源保存、独立 syncResource 只写该资源、unchanged 不写资源缓存', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async {
      if (idx == 1) {
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'todos') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[
                  <String, dynamic>{'id': 't1', 'title': '待办1', 'change_seq': 1},
                ],
                nextSeq: 10,
              );
            }
            if (resource == 'transactions') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_tx('tx1', seq: 1)],
                nextSeq: 10,
              );
            }
            if (resource == 'messages') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_msg('m1', seq: 1)],
                nextSeq: 10,
              );
            }
            if (resource == 'trips') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[_trip('trip1', seq: 1)],
                nextSeq: 10,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 10);
          },
        );
      }
      // 第二次全量同步：全部 unchanged（成员仍 ok → 只有 family-members 缓存写入）。
      return _pullResponse(
        body: body,
        build: (resource) => _result(resource, 'unchanged', nextSeq: 10),
      );
    };
    final db = await _openMemoryDb();
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    s.localDbOpener = () async => db;
    addTearDown(s.dispose);

    await s.syncAll();
    expect(s.lastError, isNull);
    expect(
      s.lastSavedCacheResources,
      <String>{
        'cache_todos',
        'cache_transactions',
        'cache_messages',
        'cache_trips',
        'cache_family_members',
      },
    );
    expect(s.cacheSaveCount, 5);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_scopedKey(s, 'cache_transactions')), isNotNull);
    expect(prefs.getString(_scopedKey(s, 'cache_todos')), isNotNull);
    expect(prefs.getString(_scopedKey(s, 'cache_goals')), isNull,
        reason: 'unchanged 的资源不写缓存');

    // 独立单资源同步：只写该资源的缓存 key。
    fake.store['transactions'] = <Map<String, dynamic>>[];
    fake.legacyNextSeq['transactions'] = 10;
    await s.syncResource('transactions');
    expect(s.syncErrors, isEmpty);
    expect(s.lastSavedCacheResources, <String>{'cache_transactions'});
    expect(s.cacheSaveCount, 6);

    // 全部 unchanged 的批量结果：不写任何资源缓存。
    final before2 = s.cacheSaveCount;
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.lastSavedCacheResources, <String>{'cache_family_members'});
    expect(s.cacheSaveCount, before2 + 1,
        reason: '仅成员名录缓存写入一次，资源缓存不重复写');
    expect(prefs.getString(_scopedKey(s, 'cache_goals')), isNull);
    expect(prefs.getString(_scopedKey(s, 'cache_transactions')), contains('tx1'));
  });
}
