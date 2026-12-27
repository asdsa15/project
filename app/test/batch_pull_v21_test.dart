// LifeOS v2.1 · 批量只读同步拉取（POST /api/sync/pull）客户端测试（P1-A §7.1/7.2）。
//
// 覆盖：
//  1) 能力协商成功：一次批量 POST 拉完所有资源，零 legacy 资源 GET，游标/缓存只写受影响资源；
//  2) has_more + next_cursor 续页：水位在末页前不推进，跨页行合并后统一提交；
//  3) deferred：下一轮只重试 pending 资源（want_members/want_briefing 不再重复请求）；
//  4) rebuild_required：清游标 + after_seq=0 重建替换旧行；
//  5) too_large / error：仅该资源回退 legacy 单资源接口；
//  6) 能力缺失 / 批量 404：回退 legacy 并按实例缓存不支持标记，下次不再打 /api/sync/pull；
//  7) 批量 5xx / 401：不扇出 legacy 资源 GET，lastError 记录，旧数据保留；
//  8) 批量响应中的 members / briefing 直接使用；briefing/members deferred 时各回退一次；
//  9) trips perm_changed：全量替换；
// 10) 开关 batchPull=false：走 legacy。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HttpErr implements Exception {
  _HttpErr(this.status, this.body);
  final int status;
  final Map<String, dynamic> body;
}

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
  String instance = 'inst-b';
  Map<String, dynamic>? capabilities = <String, dynamic>{'sync_pull': 1};
  Map<String, dynamic>? permVersions = <String, dynamic>{'trips': 0};
  int watcherTripsVersion = 0;
  Map<String, dynamic> member = <String, dynamic>{
    'id': 'u1',
    'name': '小明',
    'role': 'member',
  };
  int? pullFailStatus;
  Map<String, dynamic> pullFailBody = <String, dynamic>{'message': 'pull failed'};
  _PullHandler? onPull;
  int pullCallCount = 0;
  final Map<int, Completer<void>> pullGates = <int, Completer<void>>{};
  final List<Map<String, dynamic>> pullRequests = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  final Map<String, List<Map<String, dynamic>>> store =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, int> seq = <String, int>{};
  Map<String, dynamic>? todayBriefing = <String, dynamic>{'brief_date': '2026-12-21'};
  List<Map<String, dynamic>> familyMembers = <Map<String, dynamic>>[];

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
    // v2.5.15 新增的疑似重复忽略指纹专用接口（附属读，非 legacy 单资源回退）。
    '/api/reconcile/duplicate-ignores',
    // 家庭代取卡安全共享视图（附属读，走专用卡片接口而非批量资源/legacy 回退）。
    '/api/pickup-cards',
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

  int get legacyGetCount => resourceGets().length;

  List<String> legacyGetPaths() =>
      resourceGets().map((r) => r['path'] as String).toList();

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
          if (instance.isNotEmpty) 'instance': instance,
          'server_time': '2026-12-21T00:00:00.000Z',
          if (capabilities != null) 'capabilities': capabilities,
          if (permVersions != null) 'perm_versions': permVersions,
        };
      } else if (method == 'GET' && path == '/api/briefings/today') {
        result = <String, dynamic>{'briefing': todayBriefing};
      } else if (method == 'GET' && path == '/api/family/members') {
        result = <String, dynamic>{'members': familyMembers};
      } else if (method == 'GET' && path == '/api/perm-versions') {
        result = <String, dynamic>{
          'versions': <String, dynamic>{'trips': watcherTripsVersion},
        };
      } else if (method == 'GET' && path == '/api/pickup-cards') {
        result = <String, dynamic>{'cards': <Map<String, dynamic>>[]};
      } else if (method == 'POST' && path == '/api/sync/pull') {
        pullCallCount++;
        final idx = pullCallCount;
        final reqBody = body ?? <String, dynamic>{};
        pullRequests.add(reqBody);
        final gate = pullGates[idx];
        if (gate != null) await gate.future;
        if (pullFailStatus != null) {
          status = pullFailStatus!;
          result = pullFailBody;
        } else if (onPull != null) {
          result = await onPull!(reqBody, idx);
        } else {
          result = _defaultPull(reqBody);
        }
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
          'next_seq': seq[resource] ?? 0,
        };
      } else {
        status = 404;
        result = <String, dynamic>{'message': 'not found: $method $path'};
      }
    } on _HttpErr catch (e) {
      status = e.status;
      result = e.body;
    } catch (e) {
      status = 500;
      result = <String, dynamic>{'message': '$e'};
    }
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(result));
    await req.response.close();
  }

  Map<String, dynamic> _defaultPull(Map<String, dynamic> body) {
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
      'member': member,
      'perm_versions': permVersions ?? <String, dynamic>{'trips': 0},
      'instance_changed': false,
      'timings_ms': <String, dynamic>{'total': 1, 'sql': 0},
      'members': <String, dynamic>{'status': 'not_requested'},
      'briefing': <String, dynamic>{
        'status': 'not_requested',
        'today': '2026-12-21',
        'is_today': false,
        'is_shared': false,
        'briefing': null,
      },
      'results': <Map<String, dynamic>>[
        for (final r in resources)
          _result(
            r['resource'] as String,
            'unchanged',
            nextSeq: 0,
            upperBound: 0,
          ),
      ],
    };
  }
}

Map<String, dynamic> _result(
  String resource,
  String status, {
  List<Map<String, dynamic>> rows = const <Map<String, dynamic>>[],
  bool hasMore = false,
  String? nextCursor,
  int nextSeq = 10,
  int? upperBound,
  bool permChanged = false,
  Map<String, dynamic>? error,
}) => <String, dynamic>{
  'resource': resource,
  'status': status,
  'rows': rows,
  'has_more': hasMore,
  'next_cursor': nextCursor,
  'next_seq': nextSeq,
  'upper_bound': upperBound ?? nextSeq,
  'perm_changed': permChanged,
  'error': ?error,
};

Map<String, dynamic> _pullResponse({
  required Map<String, dynamic> body,
  required Map<String, dynamic> Function(String resource) build,
  String instance = 'inst-b',
  Map<String, dynamic> permVersions = const <String, dynamic>{'trips': 0},
  Map<String, dynamic>? members,
  Map<String, dynamic>? briefing,
  bool instanceChanged = false,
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
    'perm_versions': permVersions,
    'instance_changed': instanceChanged,
    'timings_ms': <String, dynamic>{'total': 1, 'sql': 0},
    'members':
        members ??
        <String, dynamic>{'status': 'ok', 'items': <dynamic>[]},
    'briefing':
        briefing ??
        <String, dynamic>{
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

  test('批量拉取成功：一次 POST 拉完所有资源，零 legacy 资源 GET，游标/缓存只写受影响资源', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async => _pullResponse(
      body: body,
      build: (resource) {
        if (resource == 'todos') {
          return _result(
            resource,
            'ok',
            rows: <Map<String, dynamic>>[
              <String, dynamic>{'id': 't1', 'title': '待办1', 'change_seq': 3},
            ],
            nextSeq: 10,
          );
        }
        if (resource == 'transactions') {
          return _result(
            resource,
            'ok',
            rows: <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'tx1',
                'amount': 12.5,
                'type': 'expense',
                'change_seq': 4,
              },
            ],
            nextSeq: 10,
          );
        }
        return _result(resource, 'unchanged', nextSeq: 10);
      },
    );
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullRequests, hasLength(1), reason: '一轮批量请求');
    final req = fake.pullRequests.single;
    expect(req['protocol'], 1);
    expect(req['client'], startsWith('android/'));
    expect(req['instance'], 'inst-b');
    expect(req['perm_versions'], <String, dynamic>{'trips': 0});
    expect(req['want_members'], isTrue);
    expect(req['want_briefing'], isTrue);
    final resources = (req['resources'] as List<dynamic>).cast<Map>();
    expect(resources, hasLength(35));
    expect(resources.first['resource'], 'todos');
    expect(resources.every((r) => r['after_seq'] == 0), isTrue);
    final priority = (req['priority'] as List<dynamic>).cast<String>();
    expect(priority.first, 'todos');
    expect(priority, contains('messages'));
    expect(priority, isNot(contains('family_messages')));

    expect(fake.legacyGetCount, 0, reason: '不发送任何 legacy 单资源 GET');
    expect(fake.requestsTo('GET', '/api/briefings/today'), isEmpty);
    expect(fake.requestsTo('GET', '/api/family/members'), isEmpty);

    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.isSyncing, isFalse);
    expect(s.lastSyncTransport, 'batch');
    expect(s.debugBatchPullUsed, isTrue);
    expect(s.todos.map((e) => e['id']), contains('t1'));
    expect(s.transactions.map((e) => e['id']), contains('tx1'));
    expect(s.currentMember?['id'], 'u1');
    expect(s.accountScopeKey, contains('inst-b'));

    final cursors = await _cursorsOf(s);
    expect(cursors['todos'], 10);
    expect(cursors['transactions'], 10);
    expect(cursors['goals'], 10, reason: 'unchanged 也推进到 next_seq');

    // 只保存受影响资源（ok 的 todos/transactions + 成员名录）；unchanged 不写缓存。
    expect(
      s.lastSavedCacheResources,
      <String>{'cache_todos', 'cache_transactions', 'cache_family_members'},
    );
    expect(s.cacheSaveCount, 3);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_scopedKey(s, 'cache_todos')), isNotNull);
    expect(prefs.getString(_scopedKey(s, 'cache_transactions')), isNotNull);
    expect(prefs.getString(_scopedKey(s, 'cache_goals')), isNull);
    expect(s.lastSyncTime, isNotNull);
    expect(s.lastSyncedAt, isNotNull);
  });

  test('has_more + next_cursor 续页：末页前不推进水位，跨页行合并后一次性提交', () async {
    final fake = await _startFake();
    final gate = Completer<void>();
    fake.pullGates[2] = gate;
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
                  <String, dynamic>{'id': 't1', 'title': '第一页', 'change_seq': 1},
                ],
                hasMore: true,
                nextCursor: 'p1.page2',
                nextSeq: 10,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 10);
          },
        );
      }
      final resources = (body['resources'] as List<dynamic>).cast<Map>();
      expect(resources, hasLength(1));
      expect(resources.single['resource'], 'todos');
      expect(resources.single['cursor'], 'p1.page2');
      expect(resources.single.containsKey('after_seq'), isFalse);
      expect(body['want_members'], isNot(true));
      expect(body['want_briefing'], isNot(true));
      expect(body['priority'], <String>['todos']);
      return _pullResponse(
        body: body,
        build: (resource) => _result(
          resource,
          'ok',
          rows: <Map<String, dynamic>>[
            <String, dynamic>{'id': 't2', 'title': '第二页', 'change_seq': 2},
          ],
          nextSeq: 10,
          upperBound: 10,
        ),
      );
    };
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    final syncFuture = s.syncAll();
    await _waitFor(
      () => fake.pullCallCount == 2 && !gate.isCompleted,
      reason: '续页请求已发出并等待回包',
    );
    // 续页未完成：缓冲未提交、水位未推进、内存列表未出现第一页行。
    expect(s.todos.any((e) => e['id'] == 't1'), isFalse);
    final midCursors = await _cursorsOf(s);
    expect(midCursors.containsKey('todos'), isFalse);
    expect(s.syncErrors, isEmpty);

    gate.complete();
    await syncFuture;

    expect(fake.pullRequests, hasLength(2));
    expect(s.todos.map((e) => e['id']).toSet(), <String>{'t1', 't2'});
    final cursors = await _cursorsOf(s);
    expect(cursors['todos'], 10);
    // todos 只提交一次缓存（两页合并后一次性写）。
    expect(s.lastSavedCacheResources, contains('cache_todos'));
    expect(s.syncErrors, isEmpty);
    expect(s.lastError, isNull);
  });

  test('deferred：下一轮只重试 pending 资源，不丢失其他资源结果', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async {
      if (idx == 1) {
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'todos') {
              return _result(
                resource,
                'deferred',
                hasMore: true,
                nextSeq: 10,
              );
            }
            if (resource == 'transactions') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'tx1',
                    'amount': 8.0,
                    'type': 'expense',
                    'change_seq': 2,
                  },
                ],
                nextSeq: 10,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 10);
          },
        );
      }
      final resources = (body['resources'] as List<dynamic>).cast<Map>();
      expect(resources, hasLength(1));
      expect(resources.single['resource'], 'todos');
      expect(resources.single['after_seq'], 0, reason: 'deferred 不推进游标');
      expect(body['want_members'], isNot(true));
      expect(body['want_briefing'], isNot(true));
      return _pullResponse(
        body: body,
        build: (resource) => _result(
          resource,
          'ok',
          rows: <Map<String, dynamic>>[
            <String, dynamic>{'id': 't1', 'title': '延迟后成功', 'change_seq': 1},
          ],
          nextSeq: 10,
        ),
        members: <String, dynamic>{'status': 'not_requested'},
        briefing: <String, dynamic>{
          'status': 'not_requested',
          'today': '2026-12-21',
          'is_today': false,
          'is_shared': false,
          'briefing': null,
        },
      );
    };
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullRequests, hasLength(2));
    expect(s.todos.map((e) => e['id']), contains('t1'));
    expect(s.transactions.map((e) => e['id']), contains('tx1'));
    expect(s.syncErrors, isEmpty);
    expect(s.lastError, isNull);
    expect(s.deferredResources, isEmpty);
    final cursors = await _cursorsOf(s);
    expect(cursors['todos'], 10);
    expect(s.isSyncing, isFalse);
  });

  test('rebuild_required：清游标后以 after_seq=0 重建并替换旧行', () async {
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
                  <String, dynamic>{'id': 'old1', 'title': '旧行', 'change_seq': 2},
                ],
                nextSeq: 5,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 5);
          },
        );
      }
      if (idx == 2) {
        final resources = (body['resources'] as List<dynamic>).cast<Map>();
        final todos = resources.firstWhere((r) => r['resource'] == 'todos');
        expect(todos['after_seq'], 5, reason: '带旧游标请求触发重建');
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'todos') {
              return _result(resource, 'rebuild_required', nextSeq: 5);
            }
            return _result(resource, 'unchanged', nextSeq: 5);
          },
        );
      }
      final resources = (body['resources'] as List<dynamic>).cast<Map>();
      expect(resources, hasLength(1));
      expect(resources.single['resource'], 'todos');
      expect(resources.single['after_seq'], 0, reason: '重建从 0 开始');
      return _pullResponse(
        body: body,
        build: (resource) => _result(
          resource,
          'ok',
          rows: <Map<String, dynamic>>[
            <String, dynamic>{'id': 'new1', 'title': '新行', 'change_seq': 3},
          ],
          nextSeq: 7,
          upperBound: 7,
        ),
        members: <String, dynamic>{'status': 'not_requested'},
        briefing: <String, dynamic>{
          'status': 'not_requested',
          'today': '2026-12-21',
          'is_today': false,
          'is_shared': false,
          'briefing': null,
        },
      );
    };
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    expect(s.todos.map((e) => e['id']), <String>['old1']);
    expect((await _cursorsOf(s))['todos'], 5);

    await s.syncAll();
    expect(fake.pullRequests, hasLength(3));
    expect(s.todos.map((e) => e['id']), <String>['new1']);
    expect((await _cursorsOf(s))['todos'], 7);
    expect(s.syncErrors, isEmpty);
    expect(s.lastError, isNull);
  });

  test('too_large / error：仅该资源回退 legacy 单资源接口，其他资源保持批量', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': 'legacy 待办'});
    fake.seed('goals', <String, dynamic>{'title': 'legacy 目标'});
    fake.onPull = (body, idx) async => _pullResponse(
      body: body,
      build: (resource) {
        if (resource == 'todos') {
          return _result(
            resource,
            'too_large',
            error: <String, dynamic>{
              'code': 'row_too_large',
              'message': '单行过大',
            },
          );
        }
        if (resource == 'goals') {
          return _result(
            resource,
            'error',
            error: <String, dynamic>{
              'code': 'resource_unavailable',
              'message': '暂不可用',
            },
          );
        }
        if (resource == 'transactions') {
          return _result(
            resource,
            'ok',
            rows: <Map<String, dynamic>>[
              <String, dynamic>{
                'id': 'tx1',
                'amount': 5.0,
                'type': 'expense',
                'change_seq': 1,
              },
            ],
            nextSeq: 10,
          );
        }
        return _result(resource, 'unchanged', nextSeq: 10);
      },
    );
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullRequests, hasLength(1));
    expect(
      fake.legacyGetPaths().toSet(),
      <String>{'/api/todos', '/api/goals'},
      reason: '仅失败的两个资源回退 legacy',
    );
    expect(fake.legacyGetCount, 2);
    expect(s.todos.map((e) => e['title']), contains('legacy 待办'));
    expect(s.goals.map((e) => e['title']), contains('legacy 目标'));
    expect(s.transactions.map((e) => e['id']), contains('tx1'));
    expect(s.syncErrors, isEmpty);
    expect(s.lastError, isNull);
    expect(s.lastSyncTransport, 'batch');
    final cursors = await _cursorsOf(s);
    expect(cursors['todos'], 1);
    expect(cursors['goals'], 1);
    expect(cursors['transactions'], 10);
  });

  test('能力缺失：/api/me 未声明能力 → legacy 路径，零 POST /api/sync/pull，不支持标记按实例缓存', () async {
    final fake = await _startFake();
    fake.capabilities = null;
    fake.permVersions = null;
    fake.seed('todos', <String, dynamic>{'title': '旧服务端待办'});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullRequests, isEmpty, reason: '未声明能力不尝试批量接口');
    expect(fake.legacyGetCount, greaterThanOrEqualTo(35));
    expect(s.lastSyncTransport, 'legacy');
    expect(s.batchPullEnabled, isFalse);
    expect(s.todos.map((e) => e['title']), contains('旧服务端待办'));
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(_scopedKey(s, 'sync_batch_unsupported_instance_v1')),
      'inst-b',
    );
    expect(s.lastError, isNull);

    // 下一次同步仍走 legacy，仍不请求批量接口。
    final legacyBefore = fake.legacyGetCount;
    await s.syncAll();
    expect(fake.pullRequests, isEmpty);
    expect(fake.legacyGetCount, greaterThan(legacyBefore));
  });

  test('批量接口 404：回退 legacy，按实例缓存标记，下次同步不再打 /api/sync/pull', () async {
    final fake = await _startFake();
    fake.pullFailStatus = 404;
    fake.pullFailBody = <String, dynamic>{'message': 'not found', 'error': 'not_found'};
    fake.seed('todos', <String, dynamic>{'title': '回退待办'});
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullCallCount, 1);
    expect(fake.legacyGetCount, greaterThanOrEqualTo(35));
    expect(s.lastSyncTransport, 'legacy');
    expect(s.lastError, isNull);
    expect(s.todos.map((e) => e['title']), contains('回退待办'));
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(_scopedKey(s, 'sync_batch_unsupported_instance_v1')),
      'inst-b',
    );
    expect(s.batchPullEnabled, isFalse);

    await s.syncAll();
    expect(fake.pullCallCount, 1, reason: '同实例不再重复尝试批量接口');
    expect(s.lastSyncTransport, 'legacy');
  });

  test('批量 5xx：不扇出 legacy，lastError 记录，旧数据保留', () async {
    final fake = await _startFake();
    fake.onPull = (body, idx) async => _pullResponse(
      body: body,
      build: (resource) {
        if (resource == 'todos') {
          return _result(
            resource,
            'ok',
            rows: <Map<String, dynamic>>[
              <String, dynamic>{'id': 't1', 'title': '旧数据', 'change_seq': 1},
            ],
            nextSeq: 5,
          );
        }
        return _result(resource, 'unchanged', nextSeq: 5);
      },
    );
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    expect(s.todos.map((e) => e['id']), <String>['t1']);
    expect((await _cursorsOf(s))['todos'], 5);

    fake.onPull = null;
    fake.pullFailStatus = 503;
    fake.requests.clear();
    final oldSyncTime = s.lastSyncTime;

    await s.syncAll();

    expect(fake.pullCallCount, greaterThanOrEqualTo(2), reason: '5xx 按读策略最多重试一次');
    expect(fake.legacyGetCount, 0, reason: '不扇出 35 个 legacy GET');
    expect(s.lastError, isNotNull);
    expect(s.lastError, contains('同步未完成'));
    expect(s.todos.map((e) => e['id']), <String>['t1'], reason: '旧数据保留');
    expect((await _cursorsOf(s))['todos'], 5);
    expect(s.lastSyncTime, oldSyncTime);
    expect(s.isSyncing, isFalse);
  });

  test('批量 401：记录错误且不回退 legacy', () async {
    final fake = await _startFake();
    fake.pullFailStatus = 401;
    fake.pullFailBody = <String, dynamic>{'message': 'unauthorized'};
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullCallCount, 1);
    expect(fake.legacyGetCount, 0);
    expect(s.lastError, isNotNull);
    expect(s.lastError, contains('同步未完成'));
    expect(s.todos, isEmpty);
    expect(s.lastSyncTime, isNull);
    expect(s.isSyncing, isFalse);
  });

  test('批量响应中的 members / briefing 直接使用；deferred 时各回退一次', () async {
    final fake = await _startFake();
    fake.todayBriefing = <String, dynamic>{
      'brief_date': '2026-12-21',
      'weather_tip': '晴',
    };
    fake.familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm2', 'name': '回退成员'},
    ];
    var round = 0;
    fake.onPull = (body, idx) async {
      round++;
      if (round == 1) {
        return _pullResponse(
          body: body,
          build: (resource) => _result(resource, 'unchanged', nextSeq: 10),
          members: <String, dynamic>{
            'status': 'ok',
            'items': <dynamic>[
              <String, dynamic>{'id': 'm1', 'name': '批量成员'},
            ],
          },
          briefing: <String, dynamic>{
            'status': 'ok',
            'today': '2026-12-21',
            'is_today': true,
            'is_shared': false,
            'briefing': <String, dynamic>{
              'brief_date': '2026-12-21',
              'weather_tip': '多云',
            },
          },
        );
      }
      return _pullResponse(
        body: body,
        build: (resource) => _result(resource, 'unchanged', nextSeq: 10),
        members: <String, dynamic>{'status': 'deferred'},
        briefing: <String, dynamic>{
          'status': 'deferred',
          'today': '2026-12-21',
          'is_today': false,
          'is_shared': false,
          'briefing': null,
        },
      );
    };
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(s.familyMembers.map((e) => e['id']), <String>['m1']);
    expect(s.briefing?['weather_tip'], '多云');
    expect(fake.requestsTo('GET', '/api/family/members'), isEmpty);
    expect(fake.requestsTo('GET', '/api/briefings/today'), isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_scopedKey(s, 'cache_family_members')), contains('m1'));
    expect(prefs.getString(_scopedKey(s, 'cache_briefing')), contains('多云'));

    // 第二次同步：members/briefing deferred → 各回退一次专用接口。
    fake.requests.clear();
    await s.syncAll();
    expect(fake.requestsTo('GET', '/api/briefings/today'), hasLength(1));
    expect(fake.requestsTo('GET', '/api/family/members'), hasLength(1));
    expect(s.familyMembers.map((e) => e['id']), <String>['m2']);
    expect(s.briefing?['weather_tip'], '晴');
    expect(s.lastError, isNull);
  });

  test('trips perm_changed：按全量快照替换 trips', () async {
    final fake = await _startFake();
    fake.watcherTripsVersion = 1;
    fake.onPull = (body, idx) async {
      if (idx == 1) {
        expect(body['perm_versions'], <String, dynamic>{'trips': 0});
        return _pullResponse(
          body: body,
          build: (resource) {
            if (resource == 'trips') {
              return _result(
                resource,
                'ok',
                rows: <Map<String, dynamic>>[
                  <String, dynamic>{
                    'id': 'trip-a',
                    'city_name': '成都',
                    'change_seq': 2,
                  },
                ],
                nextSeq: 3,
              );
            }
            return _result(resource, 'unchanged', nextSeq: 3);
          },
          permVersions: <String, dynamic>{'trips': 0},
        );
      }
      expect(body['perm_versions'], <String, dynamic>{'trips': 1});
      return _pullResponse(
        body: body,
        build: (resource) {
          if (resource == 'trips') {
            return _result(
              resource,
              'ok',
              rows: <Map<String, dynamic>>[
                <String, dynamic>{
                  'id': 'trip-b',
                  'city_name': '杭州',
                  'change_seq': 3,
                },
              ],
              nextSeq: 4,
              permChanged: true,
            );
          }
          return _result(resource, 'unchanged', nextSeq: 4);
        },
        permVersions: <String, dynamic>{'trips': 1},
      );
    };
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();
    expect(s.trips.map((e) => e['id']), <String>['trip-a']);
    expect((await _cursorsOf(s))['trips'], 3);
    expect(s.serverTripsPermVersion, 0);

    fake.permVersions = <String, dynamic>{'trips': 1};
    await s.syncAll();

    expect(fake.pullRequests, hasLength(2));
    expect(s.trips.map((e) => e['id']), <String>['trip-b'],
        reason: 'perm_changed 触发全量替换，旧行不再保留');
    expect((await _cursorsOf(s))['trips'], 4);
    expect(s.serverTripsPermVersion, 1);
    expect(s.lastError, isNull);
  });

  test('开关 batchPull=false：能力具备也走 legacy 路径', () async {
    final fake = await _startFake();
    fake.seed('todos', <String, dynamic>{'title': '开关关闭待办'});
    await SyncToggles.instance.set(SyncToggleKeys.batchPull, false);
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);

    await s.syncAll();

    expect(fake.pullRequests, isEmpty);
    expect(fake.legacyGetCount, greaterThanOrEqualTo(35));
    expect(s.lastSyncTransport, 'legacy');
    expect(s.debugBatchPullUsed, isFalse);
    expect(s.todos.map((e) => e['title']), contains('开关关闭待办'));
    expect(s.lastError, isNull);
  });
}
