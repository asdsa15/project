// 家庭留言发送链路：乐观插入立即反馈，只发单条 upsert（不触发全量 syncAll / isSyncing）。
// 本机假 HttpServer 只实现 /api/messages（PUT/GET），若客户端误调 syncAll 其它路由会被记录。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/time_format.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeMessagesApi {
  HttpServer? _server;
  final List<Map<String, dynamic>> puts = [];
  final List<String> paths = [];
  final Map<String, Map<String, dynamic>> stored = {};
  int putDelayMs = 0;
  bool failPut = false;

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(text) as Map<String, dynamic>;
    final path = req.uri.path;
    paths.add('${req.method} $path');
    req.response.headers.contentType = ContentType.json;
    if (path == '/api/messages' && req.method == 'PUT') {
      puts.add(body);
      if (putDelayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: putDelayMs));
      }
      if (failPut) {
        req.response.statusCode = 500;
        req.response.write(jsonEncode({'error': '保存失败'}));
        await req.response.close();
        return;
      }
      final id = body['id'].toString();
      final existing = stored[id];
      // 服务端真实落库时间与客户端本地时间不同，用于验证回包/后台刷新后的校正。
      final serverStamp = '2026-12-20T04:34:05.000Z';
      final row = <String, dynamic>{
        ...?existing,
        'id': id,
        'owner_id': 'mem1',
        'author_name': '小明',
        'content': body['content'],
        'image_url': body['image_url'],
        'is_pinned': body['is_pinned'] ?? 0,
        'created_at': existing?['created_at'] ?? serverStamp,
        'updated_at': serverStamp,
      };
      stored[id] = row;
      req.response.statusCode = existing == null ? 201 : 200;
      req.response.write(jsonEncode({
        'resource': 'messages',
        'id': id,
        'action': existing == null ? 'inserted' : 'updated',
        'updated_at': serverStamp,
      }));
      await req.response.close();
      return;
    }
    if (path == '/api/messages' && req.method == 'GET') {
      final rows = stored.values.toList();
      req.response.write(jsonEncode({
        'resource': 'messages',
        'count': rows.length,
        'cursor': null,
        'rows': rows,
        'next_offset': null,
      }));
      await req.response.close();
      return;
    }
    req.response.statusCode = 404;
    req.response.write(jsonEncode({'error': 'not_found'}));
    await req.response.close();
  }
}

Future<void> _waitFor(bool Function() cond, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时：${reason ?? '条件未满足'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

AppState _newState(_FakeMessagesApi api) {
  SharedPreferences.setMockInitialValues({});
  final state = AppState()
    ..serverUrl = 'http://127.0.0.1:${api.port}'
    ..apiKey = 'test-key'
    ..currentMember = const {'id': 'mem1', 'name': '小明', 'role': 'member'};
  return state;
}

void main() {
  group('AppState 家庭留言（假 HttpServer）', () {
    test('发送：先乐观显示（isSyncing=false、只发一条 PUT），回包/后台刷新后校正，不触发 syncAll',
        () async {
      final api = _FakeMessagesApi()
        ..putDelayMs = 400
        ..stored['old-1'] = {
          'id': 'old-1',
          'owner_id': 'mem1',
          'author_name': '小明',
          'content': '旧消息',
          'image_url': null,
          'is_pinned': 0,
          'created_at': '2026-12-19T10:00:00.000Z',
          'updated_at': '2026-12-19T10:00:00.000Z',
        };
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      addTearDown(state.dispose);
      state.messages = [Map<String, dynamic>.from(api.stored['old-1']!)];
      var notifications = 0;
      state.addListener(() => notifications++);

      final sw = Stopwatch()..start();
      final future = state.postFamilyMessage('能看见吗?');
      // 尚未等服务器回包：乐观消息已经可见，且没有进入全量同步转圈。
      expect(state.isSyncing, isFalse);
      expect(state.messages, hasLength(2));
      final optimistic = state.messages.first;
      expect(optimistic['content'], '能看见吗?');
      expect(optimistic['author_name'], '小明');
      expect(optimistic['owner_id'], 'mem1');
      expect(optimistic['is_pinned'], 0);
      expect(optimistic['_local_pending'], isTrue);
      final localStamp = optimistic['created_at'].toString();
      expect(localStamp.endsWith('Z'), isTrue);
      expect(parseServerTime(localStamp), isNotNull);
      expect(notifications, greaterThanOrEqualTo(1));
      final localId = optimistic['id'];
      expect(localId, isNotEmpty);
      // 乐观行已同步写入本地缓存（杀进程重开也能看到）。
      final prefs = await SharedPreferences.getInstance();
      var cached = prefs.getString('cache_messages');
      for (var i = 0;
          i < 100 && (cached == null || !cached.contains('能看见吗?'));
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        cached = prefs.getString('cache_messages');
      }
      expect(cached, contains('能看见吗?'));
      // 等服务端收到这条 PUT（仍在延迟回包中）：只允许这一条请求，没有 /api/todos 等全量同步。
      await _waitFor(() => api.puts.isNotEmpty, reason: '应发出单条 upsert');
      expect(api.paths, ['PUT /api/messages']);
      expect(state.messages.first['_local_pending'], isTrue);

      await future;
      sw.stop();
      // 发送完成：仅等这一条 upsert（假服务端延迟 400ms），远小于全量 syncAll 多轮请求。
      expect(sw.elapsedMilliseconds, lessThan(2000));
      expect(state.isSyncing, isFalse);
      expect(api.puts, hasLength(1));
      expect(api.puts.single['content'], '能看见吗?');
      expect(api.puts.single['is_pinned'], 0);
      expect(api.puts.single['id'], localId);

      // 后台只刷新 messages，最终与服务端真实行对齐（去掉 _local_pending，created_at 用服务端时间）。
      await _waitFor(
        () =>
            state.messages.length == 2 &&
            state.messages.every((m) => m['_local_pending'] != true) &&
            state.messages.any(
              (m) =>
                  m['id'] == localId &&
                  m['created_at'] == '2026-12-20T04:34:05.000Z',
            ),
        reason: '后台刷新后应移除本地挂起标记',
      );
      final synced = state.messages.firstWhere((m) => m['id'] == localId);
      expect(synced['created_at'], '2026-12-20T04:34:05.000Z');
      expect(synced['author_name'], '小明');
      expect(
        api.paths.toSet(),
        {'PUT /api/messages', 'GET /api/messages'},
        reason: '发送链路不应触碰 messages 之外的任何资源',
      );
      expect(state.todos, isEmpty);
    });

    test('发送失败：撤回乐观行、通知界面并把错误抛给页面提示', () async {
      final api = _FakeMessagesApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      addTearDown(state.dispose);
      var notifications = 0;
      state.addListener(() => notifications++);

      await expectLater(
        state.postFamilyMessage('这条会失败'),
        throwsA(isA<Exception>()),
      );
      expect(state.messages, isEmpty);
      expect(notifications, greaterThanOrEqualTo(2));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cache_messages'), '[]');
      expect(state.isSyncing, isFalse);
    });

    test('图片消息：无文字时 content 记为 [图片]，并携带 image_url', () async {
      final api = _FakeMessagesApi();
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      addTearDown(state.dispose);

      await state.postFamilyMessage('', imageUrl: 'https://example.com/a.jpg');
      await _waitFor(() => state.messages.isNotEmpty && state.messages.first['_local_pending'] != true);
      expect(api.puts.single['content'], '[图片]');
      expect(api.puts.single['image_url'], 'https://example.com/a.jpg');
      expect(state.messages.single['image_url'], 'https://example.com/a.jpg');
      // 等后台刷新落地，避免测试结束时还有在途请求。
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(state.messages.single['created_at'], '2026-12-20T04:34:05.000Z');
    });

    test('置顶：乐观改状态与排序，只发单条 upsert（不 syncAll、不置 isSyncing）', () async {
      final api = _FakeMessagesApi()
        ..putDelayMs = 300
        ..stored['m1'] = {
          'id': 'm1',
          'owner_id': 'mem1',
          'author_name': '小明',
          'content': '较新',
          'image_url': null,
          'is_pinned': 0,
          'created_at': '2026-12-20T03:00:00.000Z',
          'updated_at': '2026-12-20T03:00:00.000Z',
        }
        ..stored['m2'] = {
          'id': 'm2',
          'owner_id': 'mem1',
          'author_name': '小明',
          'content': '较旧',
          'image_url': null,
          'is_pinned': 0,
          'created_at': '2026-12-19T03:00:00.000Z',
          'updated_at': '2026-12-19T03:00:00.000Z',
        };
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      addTearDown(state.dispose);
      state.messages = [
        Map<String, dynamic>.from(api.stored['m1']!),
        Map<String, dynamic>.from(api.stored['m2']!),
      ];
      expect(state.messages.first['id'], 'm1');

      final future = state.togglePinMessage(state.messages.last); // 置顶较旧的 m2
      expect(state.isSyncing, isFalse);
      expect(state.messages.first['id'], 'm2');
      expect(state.messages.first['is_pinned'], 1);
      await _waitFor(() => api.puts.length == 1, reason: '应发出单条置顶 upsert');
      expect(api.paths, ['PUT /api/messages']);

      await future;
      expect(api.puts.single, {'id': 'm2', 'is_pinned': 1});
      await _waitFor(() => api.stored['m2']!['is_pinned'] == 1);
      expect(state.messages.first['id'], 'm2');
      expect(state.messages.first['is_pinned'], 1);

      // 再点一次取消置顶：只发单条 upsert。
      await state.togglePinMessage(state.messages.first);
      expect(api.puts.last, {'id': 'm2', 'is_pinned': 0});
      await _waitFor(() => api.stored['m2']!['is_pinned'] == 0);
      expect(
        api.paths.toSet(),
        {'PUT /api/messages'},
        reason: '置顶链路不应触碰 messages 之外的任何资源',
      );
    });

    test('置顶失败：恢复原状态与顺序并把错误抛给页面', () async {
      final api = _FakeMessagesApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      addTearDown(state.dispose);
      state.messages = [
        {
          'id': 'm1',
          'content': '较新',
          'is_pinned': 0,
          'created_at': '2026-12-20T03:00:00.000Z',
        },
        {
          'id': 'm2',
          'content': '较旧',
          'is_pinned': 0,
          'created_at': '2026-12-19T03:00:00.000Z',
        },
      ];
      await expectLater(
        state.togglePinMessage(state.messages.last),
        throwsA(isA<Exception>()),
      );
      expect(state.messages.map((m) => m['id']).toList(), ['m1', 'm2']);
      expect(state.messages.every((m) => m['is_pinned'] == 0), isTrue);
    });
  });
}
