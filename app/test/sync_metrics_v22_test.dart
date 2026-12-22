// v2.2 §3.1：同步指标（AppState.lastSyncMetrics）测试。
// 覆盖：成功同步指标字段/耗时/传输方式；部分失败时失败资源名与计数；指标 JSON 不含密钥与成员名。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HttpError implements Exception {
  _HttpError(this.status, this.message);
  final int status;
  final String message;
}

class _FakeServer {
  _FakeServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final Map<String, List<Map<String, dynamic>>> store = {};
  final Map<String, int> _seq = {};
  final Map<String, int> failGet = {};
  final List<Map<String, dynamic>> requests = [];
  String memberName = '机密成员名';
  String apiKey = 'secret-key-123';

  int _bump(String resource) {
    final n = (_seq[resource] ?? 0) + 1;
    _seq[resource] = n;
    return n;
  }

  List<Map<String, dynamic>> liveRows(String resource) =>
      (store[resource] ?? const <Map<String, dynamic>>[])
          .where((r) => r['deleted_at'] == null)
          .toList();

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
          'member': {'id': 'u1', 'name': memberName, 'role': 'member'},
        };
      } else if (req.method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (req.method == 'GET' && path == '/api/family/members') {
        result = {'members': []};
      } else if (req.method == 'PUT' && path.startsWith('/api/')) {
        final body =
            jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        final resource = path.substring('/api/'.length);
        final id = (body['id'] ?? 'row-${_bump(resource)}').toString();
        final rows = store.putIfAbsent(resource, () => []);
        final idx = rows.indexWhere((r) => r['id']?.toString() == id);
        final row = <String, dynamic>{
          ...body,
          'id': id,
          'change_seq': _bump(resource),
          'deleted_at': null,
        };
        if (idx >= 0) {
          rows[idx] = row;
        } else {
          rows.add(row);
        }
        result = {'ok': true, 'row': row};
      } else if (req.method == 'DELETE' && path.startsWith('/api/')) {
        result = {'ok': true};
      } else if (req.method == 'GET' && path.startsWith('/api/')) {
        final rest = path.substring('/api/'.length);
        if (rest.contains('/')) throw _HttpError(404, 'not found');
        result = _getResource(rest, query);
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

  Map<String, dynamic> _getResource(String resource, Map<String, String> query) {
    final afterRaw = query['after_seq'];
    if (afterRaw != null) {
      final fail = failGet[resource];
      if (fail != null) throw _HttpError(fail, 'resource $resource unavailable');
      final after = int.tryParse(afterRaw) ?? 0;
      final all = (store[resource] ?? const <Map<String, dynamic>>[])
          .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
          .toList()
        ..sort(
          (a, b) => ((a['change_seq'] as num).toInt())
              .compareTo((b['change_seq'] as num).toInt()),
        );
      final limit = int.tryParse(query['limit'] ?? '') ?? 500;
      final page = all.take(limit).toList();
      final hasMore = all.length > page.length;
      return {
        'items': page,
        'has_more': hasMore,
        'next_cursor': hasMore && page.isNotEmpty ? '${page.last['change_seq']}' : null,
        'next_seq': _seq[resource] ?? 0,
      };
    }
    return {'items': liveRows(resource), 'next_offset': null};
  }
}

void main() {
  late HttpServer server;
  late _FakeServer fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SyncToggles.instance.load();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake = _FakeServer(server);
  });

  tearDown(() async {
    await server.close(force: true);
  });

  AppState newState() {
    final s = AppState()
      ..serverUrl = 'http://127.0.0.1:${server.port}'
      ..apiKey = fake.apiKey;
    addTearDown(s.dispose);
    return s;
  }

  test('fake server 同步成功：指标字段齐全、耗时非负、传输方式正确', () async {
    fake.store['todos'] = [
      {'id': 't1', 'title': '待办一', 'change_seq': fake._bump('todos')},
    ];
    final s = newState();
    await s.syncAll();
    expect(s.lastError, isNull);
    expect(s.syncErrors, isEmpty);

    final m = s.lastSyncMetrics;
    expect(m, isNotNull);
    expect(m!['started_at'], isA<String>());
    expect(DateTime.tryParse(m['started_at'] as String), isNotNull);
    expect(m['duration_ms'], isA<int>());
    expect(m['duration_ms'] as int, greaterThanOrEqualTo(0));
    expect(m['transport'], 'legacy_scheduled');
    expect(m['rounds'], greaterThanOrEqualTo(1));
    expect(m['resources_failed'], 0);
    expect(m['resources_ok'], 35);
    expect(m['deferred_count'], 0);
    expect(m['failed_resources'], isEmpty);
    expect(m['outbox_flushed'], 0);

    // 指标 JSON 不含密钥/成员名/正文
    final encoded = jsonEncode(m);
    expect(encoded.contains(fake.apiKey), isFalse);
    expect(encoded.contains(fake.memberName), isFalse);
    expect(encoded.length, lessThan(300), reason: '指标应保持精简：$encoded');
  });

  test('部分资源失败：failed_resources 只含失败资源名，计数正确', () async {
    fake.failGet['todos'] = 500;
    fake.failGet['goals'] = 503;
    final s = newState();
    await s.syncAll();
    expect(s.syncErrors.keys, containsAll(<String>['todos', 'goals']));

    final m = s.lastSyncMetrics!;
    expect(m['resources_failed'], 2);
    expect(m['resources_ok'], 33);
    expect(m['failed_resources'], containsAll(<String>['todos', 'goals']));
    expect((m['failed_resources'] as List).length, 2);
    final encoded = jsonEncode(m);
    expect(encoded.contains(fake.apiKey), isFalse);
    expect(encoded.contains(fake.memberName), isFalse);
  });

  test('同步链内补发离线队列：outbox_flushed 计入且写入成功', () async {
    final s = newState();
    await s.outbox.enqueueUpsert('todos', 'local-1', {
      'id': 'local-1',
      'title': '离线新增',
    });
    await s.syncAll();
    expect(fake.liveRows('todos').map((r) => r['id']), contains('local-1'));
    final m = s.lastSyncMetrics!;
    expect(m['outbox_flushed'], greaterThanOrEqualTo(1));
    expect(s.outbox.pendingCount, 0);
  });

  test('未配置服务器不产生同步指标', () async {
    final s = AppState();
    addTearDown(s.dispose);
    await s.syncAll();
    expect(s.lastSyncMetrics, isNull);
  });
}
