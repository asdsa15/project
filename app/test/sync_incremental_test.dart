import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HttpError implements Exception {
  _HttpError(this.status, this.message);
  final int status;
  final String message;
}

/// 支持新同步协议（after_seq / items / has_more / next_cursor / next_seq / 墓碑行 /
/// restore / recycle）与旧 offset 列表接口的内存假服务端。
class FakeLifeOsServer {
  FakeLifeOsServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final Map<String, List<Map<String, dynamic>>> store = {};
  final Map<String, int> _seq = {};
  final List<Map<String, dynamic>> requests = [];

  /// 服务端每页最大条数（测试分页用，忽略客户端更大的 limit）。
  int pageCap = 500;
  int recyclePageCap = 100;

  /// resource → 状态码：GET `/api/:resource?after_seq=...` 失败。
  final Map<String, int> failGet = {};

  /// PUT todos 时这些 title 直接 422。
  final Set<String> rejectTodoTitles = {};

  /// PUT todos 时这些 title 返回指定状态码（模拟 5xx）。
  final Map<String, int> failPutTitles = {};

  /// PUT 时命中的 `resource:key` 返回 409 冲突。
  final Set<String> conflictPutKeys = {};
  bool failRecycle = false;
  Duration putDelay = Duration.zero;

  static String keyOf(String resource, Map<String, dynamic> row) {
    if (resource == 'member-settings') {
      return (row['owner_id'] ?? row['id'] ?? 'me').toString();
    }
    return (row['id'] ?? '').toString();
  }

  int _bump(String resource) {
    final seq = (_seq[resource] ?? 0) + 1;
    _seq[resource] = seq;
    return seq;
  }

  void seed(String resource, Map<String, dynamic> row) {
    final seq = _bump(resource);
    store.putIfAbsent(resource, () => <Map<String, dynamic>>[]).add(
      <String, dynamic>{...row, 'change_seq': seq},
    );
  }

  void resetStore() {
    store.clear();
    _seq.clear();
  }

  List<Map<String, dynamic>> liveRows(String resource) =>
      (store[resource] ?? const <Map<String, dynamic>>[])
          .where((r) => r['deleted_at'] == null)
          .toList();

  Map<String, dynamic>? liveRow(String resource, String id) {
    for (final r in store[resource] ?? const <Map<String, dynamic>>[]) {
      if (keyOf(resource, r) == id && r['deleted_at'] == null) return r;
    }
    return null;
  }

  void deleteRow(String resource, String id) {
    for (final r in store[resource] ?? const <Map<String, dynamic>>[]) {
      if (keyOf(resource, r) == id && r['deleted_at'] == null) {
        r['deleted_at'] = '2026-12-20T00:00:00.000Z';
        r['change_seq'] = _bump(resource);
        return;
      }
    }
    throw StateError('no live row $resource/$id');
  }

  List<Map<String, dynamic>> getRequests(String path, {String? afterSeq}) {
    return requests
        .where(
          (r) =>
              r['method'] == 'GET' &&
              r['path'] == path &&
              (afterSeq == null ||
                  (r['query'] as Map)['after_seq']?.toString() == afterSeq),
        )
        .toList();
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final query = req.uri.queryParameters;
    requests.add(<String, dynamic>{
      'method': req.method,
      'path': path,
      'query': Map<String, String>.from(query),
    });
    try {
      Map<String, dynamic> result;
      if (req.method == 'GET' && path == '/api/me') {
        result = {
          'member': {'id': 'u1', 'name': '测试', 'role': 'member'},
        };
      } else if (req.method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (req.method == 'GET' && path == '/api/family/members') {
        result = {'members': []};
      } else if (req.method == 'GET' && path == '/api/recycle') {
        result = _recycle(query);
      } else if (req.method == 'GET' && path.startsWith('/api/')) {
        result = _getResource(path.substring('/api/'.length), query);
      } else if (req.method == 'PUT' && path.startsWith('/api/')) {
        final body = jsonDecode(
          await utf8.decoder.bind(req).join(),
        ) as Map<String, dynamic>;
        if (putDelay > Duration.zero) {
          await Future<void>.delayed(putDelay);
        }
        result = _put(path.substring('/api/'.length), body);
      } else if (req.method == 'DELETE' && path.startsWith('/api/')) {
        result = _delete(path.substring('/api/'.length));
      } else if (req.method == 'POST' && path.endsWith('/restore')) {
        result = _restore(path.substring('/api/'.length));
      } else {
        throw _HttpError(404, 'not found: ${req.method} $path');
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(result));
    } on _HttpError catch (e) {
      req.response.statusCode = e.status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'message': e.message}));
    } catch (e) {
      req.response.statusCode = 500;
      req.response.write(jsonEncode({'message': '$e'}));
    }
    await req.response.close();
  }

  Map<String, dynamic> _getResource(
    String resource,
    Map<String, String> query,
  ) {
    final afterRaw = query['after_seq'];
    if (afterRaw != null) {
      final failStatus = failGet[resource];
      if (failStatus != null) {
        throw _HttpError(failStatus, 'resource $resource unavailable');
      }
      final after = int.tryParse(afterRaw) ?? 0;
      final all =
          (store[resource] ?? const <Map<String, dynamic>>[])
              .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
              .toList()
            ..sort(
              (a, b) => ((a['change_seq'] as num).toInt()).compareTo(
                (b['change_seq'] as num).toInt(),
              ),
            );
      final limit = int.tryParse(query['limit'] ?? '') ?? 500;
      final cap = math.min(limit, pageCap);
      final page = all.take(cap).toList();
      final hasMore = all.length > page.length;
      return <String, dynamic>{
        'items': page,
        'has_more': hasMore,
        'next_cursor': hasMore && page.isNotEmpty
            ? '${page.last['change_seq']}'
            : null,
        'next_seq': _seq[resource] ?? 0,
      };
    }
    // 旧 offset 列表接口（冲突回滚 _fetchServerRow 用）：返回存活行。
    return <String, dynamic>{'items': liveRows(resource), 'next_offset': null};
  }

  Map<String, dynamic> _put(String resource, Map<String, dynamic> body) {
    final key = keyOf(resource, body);
    if (conflictPutKeys.contains('$resource:$key')) {
      throw _HttpError(409, 'conflict');
    }
    if (resource == 'todos') {
      final title = body['title']?.toString() ?? '';
      if (rejectTodoTitles.contains(title)) {
        throw _HttpError(422, 'todo rejected');
      }
      final failStatus = failPutTitles[title];
      if (failStatus != null) {
        throw _HttpError(failStatus, 'todo unavailable');
      }
    }
    final rows = store.putIfAbsent(resource, () => <Map<String, dynamic>>[]);
    final seq = _bump(resource);
    final idx = rows.indexWhere((r) => keyOf(resource, r) == key);
    if (idx >= 0) {
      rows[idx] = <String, dynamic>{
        ...rows[idx],
        ...body,
        'id': rows[idx]['id'] ?? body['id'] ?? key,
        'deleted_at': null,
        'change_seq': seq,
      };
      return <String, dynamic>{'ok': true, 'row': rows[idx]};
    }
    final row = <String, dynamic>{
      ...body,
      'id': body['id'] ?? key,
      'change_seq': seq,
    };
    rows.add(row);
    return <String, dynamic>{'ok': true, 'row': row};
  }

  Map<String, dynamic> _delete(String rest) {
    final parts = rest.split('/');
    final resource = parts.first;
    final id = Uri.decodeComponent(parts.sublist(1).join('/'));
    for (final r in store[resource] ?? const <Map<String, dynamic>>[]) {
      if (keyOf(resource, r) == id && r['deleted_at'] == null) {
        r['deleted_at'] = '2026-12-20T00:00:00.000Z';
        r['change_seq'] = _bump(resource);
        return <String, dynamic>{'ok': true};
      }
    }
    throw _HttpError(404, 'not found');
  }

  Map<String, dynamic> _restore(String rest) {
    final parts = rest.split('/');
    final resource = parts.first;
    final id = parts.length >= 2 ? parts[1] : '';
    for (final r in store[resource] ?? const <Map<String, dynamic>>[]) {
      if (keyOf(resource, r) == id) {
        r['deleted_at'] = null;
        r['change_seq'] = _bump(resource);
        return <String, dynamic>{'ok': true};
      }
    }
    throw _HttpError(404, 'not found');
  }

  Map<String, dynamic> _recycle(Map<String, String> query) {
    if (failRecycle) throw _HttpError(500, 'recycle unavailable');
    final all = <Map<String, dynamic>>[];
    for (final entry in store.entries) {
      for (final r in entry.value) {
        if (r['deleted_at'] == null) continue;
        final id = keyOf(entry.key, r);
        all.add(<String, dynamic>{
          'resource': entry.key,
          'id': id,
          'title': (r['title'] ?? r['name'] ?? id).toString(),
          'summary': '',
          'deleted_at': r['deleted_at'],
        });
      }
    }
    final offset = int.tryParse(query['cursor'] ?? '') ?? 0;
    final page = all.skip(offset).take(recyclePageCap).toList();
    final nextOffset = offset + page.length;
    final hasMore = nextOffset < all.length;
    return <String, dynamic>{
      'items': page,
      'has_more': hasMore,
      'next_cursor': hasMore ? '$nextOffset' : null,
    };
  }
}

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 8),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsedMilliseconds > timeout.inMilliseconds) {
      fail('waitFor timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  // 让紧随其后的 unawaited 后台同步有机会启动/落盘。
  await Future<void>.delayed(const Duration(milliseconds: 40));
}

bool outboxIdle(AppState s) =>
    !s.outbox.isFlushing && s.outbox.pendingCount == 0 && !s.isSyncing;

String scopedKey(AppState s, String base) =>
    s.accountScopeId.isEmpty
        ? base
        : AccountScope.scopedKey(base, s.accountScopeId);

Future<Map<String, dynamic>> cursorOf(AppState s) async {
  final prefs = await SharedPreferences.getInstance();
  return jsonDecode(prefs.getString(scopedKey(s, 'sync_cursor_v1'))!)
      as Map<String, dynamic>;
}

void main() {
  late HttpServer server;
  late FakeLifeOsServer fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake = FakeLifeOsServer(server);
  });

  tearDown(() async {
    await server.close(force: true);
  });

  AppState newState() {
    final s = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = 'fake-test-key';
    addTearDown(s.dispose);
    return s;
  }

  test('增量同步：after_seq 分页、墓碑删除、游标落盘，重启后只拉增量', () async {
    fake.pageCap = 2;
    for (var i = 0; i < 5; i++) {
      fake.seed('todos', {'id': 't$i', 'title': '待办$i', 'is_completed': 0});
    }
    fake.seed('goals', {'id': 'g1', 'title': '目标'});
    fake.seed('member-settings', {
      'owner_id': 'u1',
      'id': 'u1',
      'weather_city': regionWeatherCity(kChinaRegions.first),
    });

    final s = newState();
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.isSyncing, isFalse);
    expect(s.lastSyncedAt, isNotNull);
    expect(s.lastSyncTime, isNotNull);
    expect(s.todos, hasLength(5));
    expect(s.goals, hasLength(1));
    expect(s.memberSettings?['weather_city'], isNotNull);

    // 500 条/页上限被分页驱动：after_seq 依次推进 0 → 2 → 4。
    var todoReqs = fake.getRequests('/api/todos');
    expect(todoReqs.map((r) => (r['query'] as Map)['after_seq']), [
      '0',
      '2',
      '4',
    ]);
    expect(
      todoReqs.every((r) => (r['query'] as Map)['limit'] == '500'),
      isTrue,
    );
    var cursors = await cursorOf(s);
    expect(cursors['todos'], 5);
    expect(cursors['goals'], 1);
    expect(cursors['transactions'], 0);

    // 第二次同步只拉增量（after_seq=5 一页），新行合入、deleted_at 墓碑行从本地移除。
    fake.seed('todos', {'id': 't5', 'title': '新待办', 'is_completed': 0});
    fake.deleteRow('todos', 't1');
    fake.requests.clear();
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.todos.map((e) => e['id']), ['t0', 't2', 't3', 't4', 't5']);
    todoReqs = fake.getRequests('/api/todos');
    expect(todoReqs, hasLength(1));
    expect((todoReqs.single['query'] as Map)['after_seq'], '5');
    cursors = await cursorOf(s);
    expect(cursors['todos'], 7);

    // 模拟重启：新 AppState 经 init() 从 prefs 读回游标，只发增量请求。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('server_url', 'http://127.0.0.1:${server.port}');
    await prefs.setString('api_key', 'fake-test-key');
    fake.requests.clear();
    final s2 = AppState();
    addTearDown(s2.dispose);
    await s2.init();
    expect(s2.todos.map((e) => e['id']), ['t0', 't2', 't3', 't4', 't5']);
    todoReqs = fake.getRequests('/api/todos');
    expect(todoReqs, hasLength(1));
    expect((todoReqs.single['query'] as Map)['after_seq'], '7');
  });

  test('单资源失败隔离：保留失败资源旧缓存与游标、其他资源照常更新，恢复后只补拉失败资源', () async {
    for (var i = 0; i < 3; i++) {
      fake.seed('todos', {'id': 't$i', 'title': '待办$i', 'is_completed': 0});
    }
    fake.seed('courses', {'id': 'c1', 'name': '课1'});
    fake.seed('courses', {'id': 'c2', 'name': '课2'});
    fake.seed('goals', {'id': 'g1', 'title': '目标'});

    final s = newState();
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.courses, hasLength(2));

    // courses 故障；todos/goals/courses 服务端都有新数据。
    fake.failGet['courses'] = 503;
    fake.seed('todos', {'id': 't3', 'title': '待办3', 'is_completed': 0});
    fake.seed('goals', {'id': 'g2', 'title': '新目标'});
    fake.seed('courses', {'id': 'c3', 'name': '新课'});
    final prefs = await SharedPreferences.getInstance();
    final cachedCoursesBefore = prefs.getString(scopedKey(s, 'cache_courses'));
    await s.syncAll();

    expect(s.lastError, isNotNull);
    expect(s.lastError, contains('courses'));
    expect(s.syncErrors.keys.toList(), ['courses']);
    expect(s.isSyncing, isFalse);
    expect(s.todos, hasLength(4));
    expect(s.goals, hasLength(2));
    // 失败资源保留旧列表、旧缓存与旧游标。
    expect(s.courses.map((e) => e['id']), ['c1', 'c2']);
    expect(prefs.getString(scopedKey(s, 'cache_courses')), cachedCoursesBefore);
    var cursors = await cursorOf(s);
    expect(cursors['todos'], 4);
    expect(cursors['goals'], 2);
    expect(cursors['courses'], 2);
    expect(s.lastSyncTime, isNotNull);

    // 故障恢复：只补拉 courses，after_seq 用旧游标 2；其余资源没有新变更不多拉。
    fake.failGet.clear();
    fake.requests.clear();
    fake.pageCap = 1; // 也验证增量补拉自身的多页
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);
    expect(s.courses.map((e) => e['id']), ['c1', 'c2', 'c3']);
    final courseReqs = fake.getRequests('/api/courses');
    expect(courseReqs, hasLength(1));
    expect((courseReqs.single['query'] as Map)['after_seq'], '2');
    cursors = await cursorOf(s);
    expect(cursors['courses'], 3);
  });

  test('全量/强制同步：无游标或 syncAllForce 整表替换，游标损坏经 init 回退全量重建', () async {
    for (var i = 0; i < 3; i++) {
      fake.seed('todos', {'id': 't$i', 'title': '待办$i', 'is_completed': 0});
    }
    final s = newState();
    await s.syncAll();
    expect(s.todos, hasLength(3));
    expect((await cursorOf(s))['todos'], 3);

    // 服务端数据被重置（只剩 t9，seq=1）：增量用旧游标 3 拉不到任何行，本地缓存暂不丢。
    fake.resetStore();
    fake.seed('todos', {'id': 't9', 'title': '仅剩', 'is_completed': 0});
    fake.seed('member-settings', {
      'owner_id': 'u1',
      'id': 'u1',
      'weather_city': regionWeatherCity(kChinaRegions.first),
    });
    fake.requests.clear();
    await s.syncAll();
    expect(fake.getRequests('/api/todos'), hasLength(1));
    expect(
      (fake.getRequests('/api/todos').single['query'] as Map)['after_seq'],
      '3',
    );
    expect(s.todos.map((e) => e['id']), ['t0', 't1', 't2']);

    // 强制全量：从 after_seq=0 重新拉，整表替换为服务端现存行。
    fake.requests.clear();
    await s.syncAllForce();
    expect(s.lastError, isNull);
    final todoReqs = fake.getRequests('/api/todos');
    expect((todoReqs.first['query'] as Map)['after_seq'], '0');
    expect(s.todos.map((e) => e['id']), ['t9']);
    expect((await cursorOf(s))['todos'], 1); // resetStore 后 t9 重新从 seq=1 开始

    // 损坏游标：init() 忽略损坏值并从 after_seq=0 全量重建（不崩，缓存里的旧 t0 被清掉）。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('server_url', 'http://127.0.0.1:${server.port}');
    await prefs.setString('api_key', 'fake-test-key');
    await prefs.setString(scopedKey(s, 'sync_cursor_v1'), '{broken-json');
    fake.requests.clear();
    final s2 = AppState();
    addTearDown(s2.dispose);
    await s2.init();
    expect(
      (fake.getRequests('/api/todos').first['query'] as Map)['after_seq'],
      '0',
    );
    expect(s2.todos.map((e) => e['id']), ['t9']);
    final repaired = await cursorOf(s2);
    expect(repaired['todos'], 1);
  });

  test('回收站：listRecycleBin 游标分页、loadRecycleBin、restoreItem 恢复并增量同步', () async {
    fake.seed('todos', {'id': 't1', 'title': '待办1', 'is_completed': 0});
    fake.seed('todos', {'id': 't2', 'title': '待办2', 'is_completed': 0});
    fake.seed('todos', {'id': 't3', 'title': '待办3', 'is_completed': 0});
    fake.seed('goals', {'id': 'g1', 'title': '目标1'});
    final s = newState();
    await s.syncAll();
    expect(s.todos, hasLength(3));

    fake.deleteRow('todos', 't1');
    fake.deleteRow('todos', 't3');
    fake.deleteRow('goals', 'g1');
    fake.recyclePageCap = 1; // 3 条回收站记录分 3 页
    fake.requests.clear();

    expect(await s.loadRecycleBin(), isTrue);
    expect(s.recycleItems, hasLength(3));
    expect(s.recycleItems.map((e) => '${e['resource']}:${e['id']}'), [
      'todos:t1',
      'todos:t3',
      'goals:g1',
    ]);
    expect(
      s.recycleItems.every(
        (e) =>
            e['deleted_at'] != null &&
            e['title'] != null &&
            e['summary'] != null,
      ),
      isTrue,
    );
    final recycleReqs = fake.requests
        .where((r) => r['path'] == '/api/recycle')
        .toList();
    expect(recycleReqs, hasLength(3));
    expect((recycleReqs[0]['query'] as Map).containsKey('cursor'), isFalse);
    expect((recycleReqs[1]['query'] as Map)['cursor'], '1');
    expect((recycleReqs[2]['query'] as Map)['cursor'], '2');

    // 恢复 t1：POST restore → 单资源增量同步 → 本地重新出现 t1、t3 墓碑被移除 → 回收站少一条。
    fake.requests.clear();
    await s.restoreItem('todos', 't1');
    final restoreReqs = fake.requests
        .where(
          (r) => r['method'] == 'POST' && r['path'] == '/api/todos/t1/restore',
        )
        .toList();
    expect(restoreReqs, hasLength(1));
    expect(fake.liveRow('todos', 't1'), isNotNull);
    expect(s.recycleItems.map((e) => '${e['resource']}:${e['id']}'), [
      'todos:t3',
      'goals:g1',
    ]);
    expect(s.todos.map((e) => e['id']).toSet(), {'t1', 't2'});
    expect(s.isSyncing, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(
      (jsonDecode(prefs.getString(scopedKey(s, 'cache_todos'))!) as List)
          .map((e) => (e as Map)['id'])
          .toSet(),
      {'t1', 't2'},
    );

    // 再拉一次回收站保持一致；接口失败时返回 false 且保留现有列表、不抛出。
    expect(await s.loadRecycleBin(), isTrue);
    expect(s.recycleItems, hasLength(2));
    fake.failRecycle = true;
    expect(await s.loadRecycleBin(), isFalse);
    expect(s.recycleItems, hasLength(2));
  });

  test('写路径：addTodo/deleteItem 乐观更新并入 outbox，成功后出队并后台增量校正', () async {
    fake.seed('todos', {'id': 't0', 'title': '旧待办', 'is_completed': 0});
    final s = newState();
    await s.syncAll();
    expect(s.todos, hasLength(1));

    // addTodo 返回时本地已可见（乐观），随后后台 flush + 增量同步。
    await s.addTodo('写牛奶', isTopFocus: true);
    expect(s.todos.any((t) => t['title'] == '写牛奶'), isTrue);
    await waitFor(() => outboxIdle(s), reason: 'addTodo flush');
    expect(s.outbox.entries, isEmpty);
    expect(s.outbox.failedCount, 0);
    expect(s.lastError, isNull);
    final created = s.todos.firstWhere((t) => t['title'] == '写牛奶');
    expect(created['id'], isNotNull);
    expect(created['is_top_focus'], 1);
    expect(fake.liveRows('todos').any((t) => t['id'] == created['id']), isTrue);
    expect(s.todos, hasLength(2));
    // 写后走增量（旧游标 1）而不是全量重拉。
    final todoGetReqs = fake.getRequests('/api/todos');
    expect((todoGetReqs.last['query'] as Map)['after_seq'], '1');

    // deleteItem：本地立即移除，队列成功后服务端墓碑 + 增量同步后仍不存在。
    await s.deleteItem('todos', created['id'].toString());
    expect(s.todos.any((t) => t['id'] == created['id']), isFalse);
    await waitFor(() => outboxIdle(s), reason: 'deleteItem flush');
    expect(s.outbox.entries, isEmpty);
    expect(fake.liveRow('todos', created['id'].toString()), isNull);
    expect(s.todos.map((e) => e['id']), ['t0']);
  });

  test('写路径：409 回滚为服务端行；4xx 标 failed 保留本地需手动重试；5xx 保持 pending', () async {
    fake.seed('todos', {'id': 't1', 'title': 'A', 'is_completed': 0});
    final s = newState();
    await s.syncAll();
    expect(s.todos.single['is_completed'], 0);

    // ---- 409 冲突：乐观翻转后，服务端回 409 → 用服务端行覆盖本地并出队。
    fake.conflictPutKeys.add('todos:t1');
    fake.putDelay = const Duration(milliseconds: 150);
    await s.toggleTodo({'id': 't1', 'is_completed': 0});
    expect(s.todos.firstWhere((e) => e['id'] == 't1')['is_completed'], 1);
    await waitFor(() => outboxIdle(s), reason: '409 conflict');
    fake.putDelay = Duration.zero;
    fake.conflictPutKeys.clear();
    expect(s.outbox.entries, isEmpty);
    expect(s.outbox.failedCount, 0);
    expect(s.todos.firstWhere((e) => e['id'] == 't1')['is_completed'], 0);
    expect(fake.liveRow('todos', 't1')!['is_completed'], 0);
    final prefs = await SharedPreferences.getInstance();
    expect(
      (jsonDecode(
        prefs.getString(scopedKey(s, 'cache_todos'))!,
      ) as List).single['is_completed'],
      0,
    );

    // ---- 4xx（422）：标 failed、保留 payload、本地乐观行不撤回；不自动重试。
    fake.rejectTodoTitles.add('bad');
    await s.addTodo('bad');
    expect(s.todos.any((t) => t['title'] == 'bad'), isTrue);
    await waitFor(
      () =>
          !s.outbox.isFlushing &&
          s.outbox.pendingCount == 0 &&
          s.outbox.failedCount == 1,
      reason: '4xx failed',
    );
    var entry = s.outbox.entries.single;
    expect(entry.isFailed, isTrue);
    expect(entry.attempts, 1);
    expect(entry.lastError, contains('422'));
    expect(entry.payload['title'], 'bad');
    expect(s.todos.any((t) => t['title'] == 'bad'), isTrue);
    expect(fake.liveRows('todos').any((t) => t['title'] == 'bad'), isFalse);

    // syncAll 不会自动重试 failed（不产生额外 PUT）。
    fake.requests.clear();
    await s.syncAll();
    expect(fake.requests.where((r) => r['method'] == 'PUT'), isEmpty);
    expect(s.outbox.failedCount, 1);
    expect(s.outbox.entries.single.attempts, 1);

    // 无参 flushOutbox() = 手动重试（先恢复 failed → 再发送）；仍 422 则 attempts 累加。
    await s.flushOutbox();
    expect(s.outbox.failedCount, 1);
    expect(s.outbox.entries.single.attempts, 2);
    expect(s.todos.any((t) => t['title'] == 'bad'), isTrue);

    // 服务端接受后手动重试成功：出队、后台增量同步合并且不重复。
    fake.rejectTodoTitles.clear();
    await s.flushOutbox();
    await waitFor(() => outboxIdle(s), reason: 'manual retry success');
    expect(s.outbox.entries, isEmpty);
    expect(s.outbox.failedCount, 0);
    expect(s.todos.where((t) => t['title'] == 'bad').length, 1);
    expect(fake.liveRows('todos').where((t) => t['title'] == 'bad').length, 1);

    // ---- 5xx：保持 pending、attempts+1、lastError 记录；恢复后 includeFailed:false 直接补发。
    fake.failPutTitles['flaky'] = 503;
    await s.addTodo('flaky');
    await waitFor(
      () =>
          !s.outbox.isFlushing &&
          s.outbox.entries.length == 1 &&
          s.outbox.entries.single.isPending &&
          s.outbox.entries.single.attempts == 1,
      reason: '5xx pending',
    );
    entry = s.outbox.entries.single;
    expect(entry.payload['title'], 'flaky');
    expect(entry.lastError, contains('503'));
    expect(s.outbox.failedCount, 0);
    expect(s.todos.any((t) => t['title'] == 'flaky'), isTrue);
    expect(fake.liveRows('todos').any((t) => t['title'] == 'flaky'), isFalse);

    fake.failPutTitles.clear();
    await s.flushOutbox(includeFailed: false);
    await waitFor(() => outboxIdle(s), reason: '5xx retry success');
    expect(s.outbox.entries, isEmpty);
    expect(s.todos.where((t) => t['title'] == 'flaky').length, 1);
    expect(
      fake.liveRows('todos').where((t) => t['title'] == 'flaky').length,
      1,
    );
  });
}
