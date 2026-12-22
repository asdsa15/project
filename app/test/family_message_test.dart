// 家庭留言发送链路（v1.7 / 契约 C1–C3）：本机假 HttpServer 实现 /api/messages（PUT/GET）。
// 新语义要点：
// - 发送失败不清空列表：本机行保留在时间线末尾（状态 failed），可原地重试；
// - 重试复用原消息 ID：服务端 upsert 幂等，列表只有一行；
// - 置顶只改置顶字段，不改顺序、不改作者与时间。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/family_chat_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeMessagesApi {
  HttpServer? _server;
  final List<Map<String, dynamic>> puts = [];
  final List<String> paths = [];
  final Map<String, Map<String, dynamic>> stored = {};
  int putDelayMs = 0;
  bool failPut = false;
  bool reverseGet = false;
  String ownerId = 'mem1';
  String authorName = '小明';
  static const String serverStamp = '2026-12-20T04:34:05.000Z';
  int _seq = 0;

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
      // 服务端在收到请求时就确定了归属成员。
      final owner = ownerId;
      final author = authorName;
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
      final prevPin = existing?['is_pinned'] ?? 0;
      final newPin = body.containsKey('is_pinned')
          ? (body['is_pinned'] == 1 ? 1 : 0)
          : prevPin;
      final pinTouched = newPin != prevPin;
      final pinChanger = pinTouched && newPin == 1
          ? owner
          : (pinTouched ? null : existing?['pinned_by']);
      // 同 ID 的 upsert 幂等：不会新增第二行。
      final row = <String, dynamic>{
        ...?existing,
        'id': id,
        'seq': existing?['seq'] ?? (++_seq),
        'owner_id': existing?['owner_id'] ?? owner,
        'author_name': existing?['author_name'] ?? author,
        'content': body.containsKey('content')
            ? body['content']
            : existing?['content'],
        'image_url': body.containsKey('image_url')
            ? body['image_url']
            : existing?['image_url'],
        'is_pinned': newPin,
        'pinned_by': pinChanger,
        'pinned_at': newPin == 1
            ? (existing?['pinned_at'] ?? serverStamp)
            : null,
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
        'row': row,
      }));
      await req.response.close();
      return;
    }
    if (path == '/api/messages' && req.method == 'GET') {
      final rows = stored.values.toList();
      if (reverseGet) {
        req.response.write(jsonEncode({
          'resource': 'messages',
          'count': rows.length,
          'cursor': null,
          'rows': rows.reversed.toList(),
          'next_offset': null,
        }));
      } else {
        req.response.write(jsonEncode({
          'resource': 'messages',
          'count': rows.length,
          'cursor': null,
          'rows': rows,
          'next_offset': null,
        }));
      }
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

Map<String, dynamic> _serverRow(
  String id, {
  String content = '',
  String createdAt = '2026-12-20T01:00:00.000Z',
  int isPinned = 0,
}) =>
    <String, dynamic>{
      'id': id,
      'seq': 1,
      'owner_id': 'mem1',
      'author_name': '小明',
      'content': content,
      'image_url': null,
      'is_pinned': isPinned,
      'pinned_by': null,
      'pinned_at': null,
      'created_at': createdAt,
      'updated_at': createdAt,
    };

void main() {
  group('AppState 家庭留言（假 HttpServer）', () {
    test('发送：先落盘再发一条 PUT，回包/后台刷新只发 messages 路由，不触发 syncAll', () async {
      final api = _FakeMessagesApi();
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      expect(state.messages, isEmpty);

      await state.postFamilyMessage('今晚七点吃饭');

      expect(api.puts, hasLength(1));
      final id = api.puts.single['id'].toString();
      expect(id, isNotEmpty);
      expect(api.puts.single['content'], '今晚七点吃饭');
      expect(api.stored.keys, [id]);

      await _waitFor(
        () => api.paths.contains('GET /api/messages') && state.lastMessagesSyncedAt != null,
        reason: '后台刷新 messages 完成',
      );
      expect(state.messages, hasLength(1));
      final m = state.messages.single;
      expect(m['id'], id);
      expect(m['content'], '今晚七点吃饭');
      expect(m['author_name'], '小明');
      // 以服务端落库时间与回包为准。
      expect(m['created_at'], _FakeMessagesApi.serverStamp);
      expect(m['seq'], 1);
      expect(m.containsKey('_local_pending'), isFalse);
      expect(m.containsKey('_local_status'), isFalse);
      expect(api.paths.toSet(), {'PUT /api/messages', 'GET /api/messages'});
      expect(state.todos, isEmpty);

      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q.entries, isEmpty, reason: '已发送消息从待发队列移除');
    });

    test('发送失败：不清空列表，本地行保留在末尾并可重试；重试复用原 ID 仅一行', () async {
      final api = _FakeMessagesApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('会失败的消息');
      await _waitFor(
        () => state.messages.length == 1 && state.messages.single['_local_status'] == 'failed',
        reason: '失败状态落到本地行',
      );
      final failed = state.messages.single;
      final id = failed['id'] as String;
      expect(id, isNotEmpty);
      expect(failed['content'], '会失败的消息');
      expect(failed['_local_pending'], isTrue);
      expect(failed['_local_status'], 'failed');
      expect(failed['_local_error'], isNotNull);
      expect(api.stored, isEmpty);
      expect(state.messages, hasLength(1), reason: '失败不再清空列表');

      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q.entries.map((e) => e.id).toList(), [id]);
      expect(q.entries.single.status, FamilyChatStatus.failed);

      // 失败后刷新（服务端没有这条）：本地行仍在列表末尾。
      await state.refreshMessages();
      expect(state.messages.map((m) => m['id']).toList(), [id]);
      expect(state.messages.single['_local_status'], 'failed');

      // 重试：复用原 ID。
      api.failPut = false;
      final getsBefore = api.paths.where((p) => p == 'GET /api/messages').length;
      await state.retryFamilyMessage(id);
      await _waitFor(
        () =>
            api.paths.where((p) => p == 'GET /api/messages').length > getsBefore &&
            state.messages.length == 1 &&
            state.messages.single['_local_pending'] != true,
        reason: '重试成功并刷新完成',
      );

      expect(api.puts, hasLength(2));
      expect(api.puts.map((p) => p['id']).toSet(), {id}, reason: '两次 PUT 使用同一 ID');
      expect(api.stored.keys.toList(), [id], reason: '服务端同 ID upsert 幂等');
      expect(state.messages, hasLength(1), reason: '重试不在列表新增第二行');
      final ok = state.messages.single;
      expect(ok['id'], id);
      expect(ok['content'], '会失败的消息');
      expect(ok['_local_status'], isNull);
      expect(ok.containsKey('_local_pending'), isFalse);
      expect(ok['author_name'], '小明');
      expect(ok['seq'], isNotNull);
      final q2 = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q2.entries, isEmpty);
    });

    test('v1.9 O3：断网/5xx 失败（failed）项回到前台 flush 自动同 ID 补发，成功后清理本地 pending', () async {
      final api = _FakeMessagesApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('离线发送呢?');
      await _waitFor(
        () =>
            state.messages.length == 1 &&
            state.messages.single['_local_pending'] == true &&
            state.messages.single['_local_status'] == 'failed',
        reason: '离线发送失败落为本地 failed 行',
      );
      final id = state.messages.single['id'].toString();
      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q.entries.single.status, FamilyChatStatus.failed);
      expect(q.entries.single.rejected, isFalse);

      // 服务端恢复可达：不手动重试，直接 flush（App 回到前台/刷新成功时触发）。
      api.failPut = false;
      final putsBefore = api.puts.length;
      await state.flushPendingChatMessages();
      await _waitFor(
        () =>
            api.puts.length > putsBefore &&
            api.stored.containsKey(id) &&
            state.messages.length == 1 &&
            state.messages.single['_local_pending'] != true &&
            state.messages.single['_local_status'] == null,
        reason: 'flush 自动补发成功并清除本地 pending 行',
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(api.puts.where((p) => p['id'] == id).length, 2, reason: '失败一次 + flush 补发一次，同一 ID');
      expect(api.stored.keys.toSet(), {id});
      expect(state.messages.single['content'], '离线发送呢?');
      expect(state.messages.single['seq'], isNotNull);
      final after = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(after.entries, isEmpty, reason: '发送成功后队列项移除');
    });

    test('图片消息：无文字时 content 记为 [图片]，并携带 image_url', () async {
      final api = _FakeMessagesApi();
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('', imageUrl: 'https://img.example/a.jpg');
      expect(api.puts, hasLength(1));
      expect(api.puts.single['content'], '[图片]');
      expect(api.puts.single['image_url'], 'https://img.example/a.jpg');

      await _waitFor(
        () => api.paths.contains('GET /api/messages') && state.messages.isNotEmpty && state.messages.single['_local_pending'] != true,
        reason: '图片消息确认',
      );
      expect(state.messages.single['content'], '[图片]');
      expect(state.messages.single['image_url'], 'https://img.example/a.jpg');
    });

    test('置顶：只发 {id,is_pinned}，不重排、不改作者/时间；再点取消', () async {
      final api = _FakeMessagesApi();
      api.stored['m1'] = _serverRow('m1', content: '旧消息', createdAt: '2026-12-20T01:00:00.000Z');
      api.stored['m2'] = _serverRow('m2', content: '新消息', createdAt: '2026-12-20T02:00:00.000Z');
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      await state.refreshMessages();
      expect(state.messages.map((m) => m['id']).toList(), ['m1', 'm2']);
      final before = Map<String, dynamic>.from(state.messages.first);
      api.puts.clear();
      api.paths.clear();

      await state.togglePinMessage(state.messages.first);

      expect(state.messages.map((m) => m['id']).toList(), ['m1', 'm2'], reason: '置顶不重排');
      final pinned = state.messages.first;
      expect(pinned['is_pinned'], 1);
      expect(pinned['pinned_by'], 'mem1');
      expect(pinned['pinned_at'], isNotNull);
      expect(pinned['author_name'], before['author_name'], reason: '置顶不改作者');
      expect(pinned['created_at'], before['created_at']);
      expect(pinned['content'], before['content']);
      expect(pinned['seq'], before['seq']);
      expect(api.puts, hasLength(1));
      expect(api.puts.single, {'id': 'm1', 'is_pinned': 1}, reason: '置顶只发 id 与 is_pinned');
      expect(api.paths, ['PUT /api/messages'], reason: '置顶不触发 syncAll/刷新');
      expect(state.pinnedMessages.map((m) => m['id']).toList(), ['m1']);

      await state.togglePinMessage(state.messages.first);
      expect(state.messages.map((m) => m['id']).toList(), ['m1', 'm2']);
      expect(state.messages.first['is_pinned'], 0);
      expect(state.messages.first['pinned_by'], isNull);
      expect(api.puts, hasLength(2));
      expect(api.puts.last, {'id': 'm1', 'is_pinned': 0});
      expect(state.pinnedMessages, isEmpty);
    });

    test('置顶失败：只回滚置顶字段，顺序与作者保持不变，错误抛给页面', () async {
      final api = _FakeMessagesApi();
      api.stored['m1'] = _serverRow('m1', content: '旧消息', createdAt: '2026-12-20T01:00:00.000Z');
      api.stored['m2'] = _serverRow('m2', content: '新消息', createdAt: '2026-12-20T02:00:00.000Z');
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      await state.refreshMessages();
      final before = Map<String, dynamic>.from(state.messages.first);
      api.failPut = true;

      await expectLater(state.togglePinMessage(state.messages.first), throwsA(anything));

      expect(state.messages.map((m) => m['id']).toList(), ['m1', 'm2']);
      final row = state.messages.first;
      expect(row['is_pinned'], 0);
      expect(row['pinned_by'], isNull);
      expect(row['pinned_at'], isNull);
      expect(row['author_name'], before['author_name']);
      expect(row['content'], before['content']);
      expect(row['created_at'], before['created_at']);
    });
  });
}
