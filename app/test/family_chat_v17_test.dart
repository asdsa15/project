// LifeOS v1.7 家庭聊天 C1–C3 契约测试（假 HttpServer 实现 /api/messages PUT/GET）。
// 覆盖：本机待发队列按实例/成员隔离、失败重试同 ID 仅一行、刷新合并保留 pending 并排在末尾、
// 置顶不动顺序不改作者、同 created_at 用 id 兜底排序、旧回包不覆盖新草稿/新账号、
// 服务端已含该 ID（即使无 seq）视为已发送、重启后 uploading 降级为 pending 再由 flush 发出。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/family_chat_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChatApi {
  HttpServer? _server;
  final List<Map<String, dynamic>> puts = [];
  final List<String> paths = [];
  final Map<String, Map<String, dynamic>> stored = {};
  int putDelayMs = 0;
  bool failPut = false;
  bool reverseGet = false;
  String ownerId = 'mem1';
  String authorName = '小明';
  int _seq = 0;
  int _createdTick = 0;

  int get port => _server!.port;

  int getCount() => paths.where((p) => p == 'GET /api/messages').length;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
  }

  String _nextCreatedAt() =>
      DateTime.utc(2026, 12, 20, 5, 0, _createdTick++).toIso8601String();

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
      // 服务端按请求到达时的登录成员归属；之后的切号不影响这条旧请求。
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
      final stamp = _nextCreatedAt();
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
        'pinned_by': pinTouched
            ? (newPin == 1 ? owner : null)
            : existing?['pinned_by'],
        'pinned_at': newPin == 1
            ? (pinTouched ? stamp : existing?['pinned_at'])
            : null,
        'created_at': existing?['created_at'] ?? stamp,
        'updated_at': stamp,
      };
      stored[id] = row;
      req.response.statusCode = existing == null ? 201 : 200;
      req.response.write(jsonEncode({
        'resource': 'messages',
        'id': id,
        'action': existing == null ? 'inserted' : 'updated',
        'updated_at': stamp,
        'row': row,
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
        'rows': reverseGet ? rows.reversed.toList() : rows,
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
  final deadline = DateTime.now().add(const Duration(seconds: 6));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时：${reason ?? '条件未满足'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _settle([int ms = 60]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

AppState _newState(_FakeChatApi api, {String memberId = 'mem1', String name = '小明'}) {
  SharedPreferences.setMockInitialValues({});
  return AppState()
    ..serverUrl = 'http://127.0.0.1:${api.port}'
    ..apiKey = 'test-key'
    ..currentMember = {'id': memberId, 'name': name, 'role': 'member'};
}

Map<String, dynamic> _row(
  String id, {
  String content = '',
  required String createdAt,
  String owner = 'mem1',
  String author = '小明',
  int isPinned = 0,
}) =>
    <String, dynamic>{
      'id': id,
      'seq': 0,
      'owner_id': owner,
      'author_name': author,
      'content': content,
      'image_url': null,
      'is_pinned': isPinned,
      'pinned_by': null,
      'pinned_at': null,
      'created_at': createdAt,
      'updated_at': createdAt,
    };

List<String> _ids(AppState s) => s.messages.map((m) => m['id'].toString()).toList();

Map<String, dynamic> _byId(AppState s, String id) =>
    s.messages.firstWhere((m) => m['id'].toString() == id);

void main() {
  group('v1.7 本机待发队列 FamilyChatQueue', () {
    test('队列按实例 + 成员 + 会话隔离，草稿同样隔离；uploading 重载后降级为 pending', () async {
      SharedPreferences.setMockInitialValues({});
      const a = 'https://a.example';
      const b = 'https://b.example';
      // 规范化：末尾斜杠/大小写差异视为同一实例。
      expect(FamilyChatQueue.normalizeInstance('https://A.example/'), a);

      final qa1 = await FamilyChatQueue.load(a, 'mem1');
      await qa1.put(const FamilyChatPending(
        id: 'p-a1',
        content: '实例A成员1',
        createdAtLocal: '2026-12-20T00:00:01.000Z',
        status: FamilyChatStatus.uploading,
        memberId: 'mem1',
        instanceId: a,
      ));
      final qb1 = await FamilyChatQueue.load(b, 'mem1');
      await qb1.put(const FamilyChatPending(
        id: 'p-b1',
        content: '实例B成员1',
        createdAtLocal: '2026-12-20T00:00:02.000Z',
        memberId: 'mem1',
        instanceId: b,
      ));
      final qa2 = await FamilyChatQueue.load(a, 'mem2');
      await qa2.put(const FamilyChatPending(
        id: 'p-a2',
        content: '实例A成员2',
        createdAtLocal: '2026-12-20T00:00:03.000Z',
        memberId: 'mem2',
        instanceId: a,
      ));
      final qaOtherConv = await FamilyChatQueue.load(a, 'mem1', conversation: 'group:other');
      await qaOtherConv.put(const FamilyChatPending(
        id: 'p-other',
        content: '另一个会话',
        createdAtLocal: '2026-12-20T00:00:04.000Z',
        conversation: 'group:other',
        memberId: 'mem1',
        instanceId: a,
      ));

      final ra1 = await FamilyChatQueue.load(a, 'mem1');
      expect(ra1.entries.map((e) => e.id).toList(), ['p-a1']);
      expect(ra1.entries.single.status, FamilyChatStatus.pending,
          reason: '上次进程退出时还在 uploading 的项，重启后回到本地待发');
      expect((await FamilyChatQueue.load(b, 'mem1')).entries.map((e) => e.id).toList(), ['p-b1']);
      expect((await FamilyChatQueue.load(a, 'mem2')).entries.map((e) => e.id).toList(), ['p-a2']);
      expect((await FamilyChatQueue.load(a, 'mem1', conversation: 'group:other')).entries.map((e) => e.id).toList(), ['p-other']);

      // 草稿按实例 + 成员隔离
      await FamilyChatQueue.saveDraft(instanceId: a, memberId: 'mem1', text: 'A1 草稿');
      await FamilyChatQueue.saveDraft(instanceId: a, memberId: 'mem2', text: 'A2 草稿');
      expect(await FamilyChatQueue.loadDraft(instanceId: a, memberId: 'mem1'), 'A1 草稿');
      expect(await FamilyChatQueue.loadDraft(instanceId: a, memberId: 'mem2'), 'A2 草稿');
      expect(await FamilyChatQueue.loadDraft(instanceId: b, memberId: 'mem1'), '');

      // 删除只影响本队列
      await ra1.remove('p-a1');
      expect((await FamilyChatQueue.load(a, 'mem1')).entries, isEmpty);
      expect((await FamilyChatQueue.load(a, 'mem2')).entries, hasLength(1));
      expect((await FamilyChatQueue.load(b, 'mem1')).entries, hasLength(1));
    });
  });

  group('v1.7 AppState 家庭聊天', () {
    test('队列按成员隔离：成员1的失败待发与草稿不会出现在成员2；切回后恢复在末尾，可重试', () async {
      final api = _FakeChatApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.saveChatDraft('小明的草稿');
      await state.postFamilyMessage('小明没发出去的');
      await _waitFor(
        () => state.messages.length == 1 && state.messages.single['_local_status'] == 'failed',
        reason: '成员1消息失败落行',
      );
      final id1 = state.messages.single['id'].toString();

      // 切到成员2（小红）
      state.currentMember = const {'id': 'mem2', 'name': '小红', 'role': 'member'};
      await state.refreshMessages();
      expect(state.messages, isEmpty, reason: '成员2看不到成员1的本机待发行');
      expect(await state.loadChatDraft(), '', reason: '成员2不继承成员1的草稿');
      final qMem2Before = await FamilyChatQueue.load(state.chatInstanceId, 'mem2');
      expect(qMem2Before.entries, isEmpty, reason: '成员1的待发队列不归成员2');
      await state.saveChatDraft('小红的草稿');

      // 成员2成功发一条
      api.failPut = false;
      api.ownerId = 'mem2';
      api.authorName = '小红';
      await state.postFamilyMessage('小红发出的');
      await _waitFor(
        () => state.messages.length == 1 && state.messages.single['_local_pending'] != true,
        reason: '成员2消息确认',
      );
      final id2 = state.messages.single['id'].toString();
      expect(id2, isNot(id1));
      expect(state.messages.single['owner_id'], 'mem2');
      expect(state.messages.single['author_name'], '小红');
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem2')).entries, isEmpty);
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries.map((e) => e.id).toList(), [id1],
          reason: '成员1的失败行仍在成员1队列里');

      // 切回成员1
      api.ownerId = 'mem1';
      api.authorName = '小明';
      state.currentMember = const {'id': 'mem1', 'name': '小明', 'role': 'member'};
      await state.refreshMessages();
      expect(_ids(state), [id2, id1], reason: '服务端确认行在前，本机待发行保留在时间线末尾');
      expect(state.messages.first['author_name'], '小红');
      expect(_byId(state, id1)['_local_pending'], isTrue);
      expect(_byId(state, id1)['_local_status'], 'failed');
      expect(_byId(state, id1)['content'], '小明没发出去的');
      expect(await state.loadChatDraft(), '小明的草稿');
      expect(await FamilyChatQueue.loadDraft(instanceId: state.chatInstanceId, memberId: 'mem2'), '小红的草稿');

      // 成员1重试：复用原 ID，服务端同 ID 不新增第二行，列表也只有一行
      await state.retryFamilyMessage(id1);
      await _waitFor(
        () =>
            state.messages.length == 2 &&
            _byId(state, id1)['_local_pending'] != true &&
            _byId(state, id1)['seq'] != null,
        reason: '成员1重试成功',
      );
      await _settle();
      expect(_ids(state), [id2, id1]);
      expect(_byId(state, id1)['owner_id'], 'mem1');
      expect(_byId(state, id1)['author_name'], '小明');
      expect(_byId(state, id1)['content'], '小明没发出去的');
      expect(api.stored.keys.toSet(), {id1, id2});
      final retryPuts = api.puts.where((p) => p['id'] == id1).toList();
      expect(retryPuts, hasLength(2), reason: '一次失败 + 一次重试，均为同一 ID');
      expect(api.puts.map((p) => p['id'].toString()).toSet(), {id1, id2});
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries, isEmpty);
      expect(await state.loadChatDraft(), '小明的草稿', reason: '发送/重试不改草稿');
    });

    test('失败重试同 ID 仅一行：两条失败各自重试后仍各只有一行，本机发送顺序保留', () async {
      final api = _FakeChatApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('第一条失败');
      await _waitFor(() => state.messages.length == 2 || (state.messages.length == 1 && state.messages.single['_local_status'] == 'failed'), reason: '第一条失败');
      await state.postFamilyMessage('第二条失败');
      await _waitFor(
        () => state.messages.length == 2 && state.messages.every((m) => m['_local_status'] == 'failed'),
        reason: '两条都失败',
      );
      final ids = _ids(state);
      expect(ids.toSet(), hasLength(2));
      expect(state.messages[0]['content'], '第一条失败');
      expect(state.messages[1]['content'], '第二条失败');
      expect(api.stored, isEmpty);
      expect(api.puts, hasLength(2));

      api.failPut = false;
      final getsBefore = api.getCount();
      await state.retryFamilyMessage(ids[0]);
      await _waitFor(
        () =>
            api.stored.containsKey(ids[0]) &&
            _byId(state, ids[0])['_local_pending'] != true &&
            api.getCount() > getsBefore,
        reason: '第一条重试成功并刷新',
      );
      expect(_ids(state), [ids[0], ids[1]], reason: '重试不在列表新增第二行，也不打乱本机顺序');
      expect(_byId(state, ids[0])['_local_status'], isNull);
      expect(_byId(state, ids[1])['_local_status'], 'failed');
      expect(_byId(state, ids[1])['_local_pending'], isTrue);
      expect(api.puts.where((p) => p['id'] == ids[0]), hasLength(2), reason: '同一 ID：一次失败 + 一次成功');

      await state.retryFamilyMessage(ids[1]);
      await _waitFor(
        () => state.messages.length == 2 && state.messages.every((m) => m['_local_pending'] != true && m['seq'] != null),
        reason: '第二条重试成功',
      );
      await _settle();
      expect(_ids(state), [ids[0], ids[1]]);
      expect(_ids(state).toSet(), {ids[0], ids[1]}, reason: '不存在重复行');
      expect(api.stored.keys.toSet(), {ids[0], ids[1]});
      expect(state.messages[0]['content'], '第一条失败');
      expect(state.messages[1]['content'], '第二条失败');
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries, isEmpty);
    });

    test('刷新合并保留 pending：服务端行按时间在前，本地未确认行按本地发送顺序排在末尾', () async {
      final api = _FakeChatApi()..failPut = true;
      api.stored['s-old'] = _row('s-old', content: '更早的服务端消息', createdAt: '2026-12-20T00:10:00.000Z');
      api.stored['s-new'] = _row('s-new', content: '较新的服务端消息', createdAt: '2026-12-20T00:20:00.000Z');
      api.reverseGet = true; // 服务端乱序返回，客户端自己排
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('本地一');
      await _waitFor(() => state.messages.isNotEmpty && state.messages.last['_local_status'] == 'failed', reason: '本地一失败');
      await state.postFamilyMessage('本地二');
      await _waitFor(
        () => state.messages.where((m) => m['_local_pending'] == true).length == 2 && state.messages.every((m) => m['_local_status'] == 'failed'),
        reason: '本地二失败',
      );
      final localIds = _ids(state);
      expect(localIds, hasLength(2));
      expect(state.messages[0]['content'], '本地一');
      expect(state.messages[1]['content'], '本地二');

      // 后台 10s 增量/手动刷新：服务端没有这两条本地待发 → 必须保留在末尾。
      await state.refreshMessages();
      expect(_ids(state), ['s-old', 's-new', ...localIds], reason: '先按 created_at 排服务端行，再按本地发送顺序追加未确认行');
      expect(_byId(state, 's-old')['content'], '更早的服务端消息');
      expect(_byId(state, 's-new')['content'], '较新的服务端消息');
      for (final id in localIds) {
        final row = _byId(state, id);
        expect(row['_local_pending'], isTrue);
        expect(row['_local_status'], 'failed');
        expect(row['_local_error'], isNotNull);
      }
      expect(_byId(state, localIds[0])['content'], '本地一');
      expect(_byId(state, localIds[1])['content'], '本地二');
      // 本地行只属于本机，不出现在服务端
      expect(api.stored.keys.toSet(), {'s-old', 's-new'});
      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q.entries.map((e) => e.id).toList(), localIds, reason: '待发队列保持本地发送顺序');

      // 再刷一次仍是幂等的同一结果
      await state.refreshMessages();
      expect(_ids(state), ['s-old', 's-new', ...localIds]);

      // 分别重试成功后，合并成一份数据：每 ID 一行，按服务端 created_at 升序。
      api.failPut = false;
      await state.retryFamilyMessage(localIds[0]);
      await _waitFor(() => _byId(state, localIds[0])['_local_pending'] != true && api.stored.containsKey(localIds[0]), reason: '本地一确认');
      await state.retryFamilyMessage(localIds[1]);
      await _waitFor(
        () => state.messages.length == 4 && state.messages.every((m) => m['_local_pending'] != true && m['seq'] != null),
        reason: '本地二确认',
      );
      await _settle();
      expect(_ids(state), ['s-old', 's-new', localIds[0], localIds[1]]);
      expect(_ids(state).toSet(), hasLength(4));
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries, isEmpty);
    });

    test('服务端已含该 ID（即使没有 seq）即视为已发送：刷新后从队列移除、列表不重复', () async {
      final api = _FakeChatApi()..failPut = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.postFamilyMessage('可能已送达');
      await _waitFor(() => state.messages.length == 1 && state.messages.single['_local_status'] == 'failed', reason: '本地失败');
      final id = state.messages.single['id'].toString();
      final localCreatedAt = state.messages.single['created_at'];
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries, hasLength(1));

      // 服务端其实已经落库（例如上次回包丢失）：同 ID 的行，且没有 seq 字段。
      api.stored[id] = <String, dynamic>{
        'id': id,
        'owner_id': 'mem1',
        'author_name': '小明',
        'content': '可能已送达',
        'image_url': null,
        'is_pinned': 0,
        'pinned_by': null,
        'pinned_at': null,
        'created_at': localCreatedAt,
        'updated_at': localCreatedAt,
      };
      await state.refreshMessages();
      await _settle();

      expect(_ids(state), [id], reason: '同一 ID 只有一行');
      final row = state.messages.single;
      expect(row.containsKey('_local_pending'), isFalse);
      expect(row['_local_status'], isNull);
      expect(row['content'], '可能已送达');
      expect(row['owner_id'], 'mem1');
      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      expect(q.entries, isEmpty, reason: '服务端已有该 ID，本地待发项视为已发送并移除');
    });

    test('重启恢复：落盘的 uploading 项经刷新以 pending 行出现在末尾，flushPendingChatMessages 用同 ID 补发', () async {
      final api = _FakeChatApi();
      api.stored['s-old'] = _row('s-old', content: '历史的服务端消息', createdAt: '2026-12-20T00:10:00.000Z');
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({});
      final state = AppState()
        ..serverUrl = 'http://127.0.0.1:${api.port}'
        ..apiKey = 'test-key'
        ..currentMember = const {'id': 'mem1', 'name': '小明', 'role': 'member'};

      // 模拟上次进程被杀时“先落盘、上传中”的队列项（没有任何内存行、也没有网络请求）。
      final stamp = DateTime.now().toUtc().toIso8601String();
      final q = await FamilyChatQueue.load(state.chatInstanceId, 'mem1');
      await q.put(FamilyChatPending(
        id: 'local-persisted-1',
        content: '上次没发出去的',
        createdAtLocal: stamp,
        status: FamilyChatStatus.uploading,
        memberId: 'mem1',
        instanceId: state.chatInstanceId,
      ));
      expect(api.puts, isEmpty);

      // 重启后的新 AppState 以同一个“磁盘”（SharedPreferences mock）为准。
      final restored = AppState()
        ..serverUrl = 'http://127.0.0.1:${api.port}'
        ..apiKey = 'test-key'
        ..currentMember = const {'id': 'mem1', 'name': '小明', 'role': 'member'};
      expect((await FamilyChatQueue.load(restored.chatInstanceId, 'mem1')).entries.single.status, FamilyChatStatus.pending);

      // 刷新不是自动发送：只合并且不调用 PUT。
      await restored.refreshMessages();
      expect(api.puts, isEmpty);
      expect(_ids(restored), ['s-old', 'local-persisted-1']);
      final local = restored.messages.last;
      expect(local['_local_pending'], isTrue);
      expect(local['_local_status'], 'pending');
      expect(local['content'], '上次没发出去的');
      expect(local['created_at'], stamp);

      // 前台恢复：补发当前成员队列里的本地待发。
      final getsBefore = api.getCount();
      restored.flushPendingChatMessages();
      await _waitFor(
        () =>
            api.stored.containsKey('local-persisted-1') &&
            api.getCount() > getsBefore &&
            restored.messages.length == 2 &&
            restored.messages.every((m) => m['_local_pending'] != true),
        reason: 'flush 后补发成功并刷新',
      );
      expect(api.puts, hasLength(1));
      expect(api.puts.single['id'], 'local-persisted-1');
      expect(api.puts.single['content'], '上次没发出去的');
      expect(api.stored.keys.toSet(), {'s-old', 'local-persisted-1'});
      expect(_ids(restored), ['s-old', 'local-persisted-1']);
      expect((await FamilyChatQueue.load(restored.chatInstanceId, 'mem1')).entries, isEmpty);
    });

    test('置顶不动顺序、不改作者与时间；刷新后服务端回传 is_pinned 仍保持时间线顺序', () async {
      final api = _FakeChatApi();
      api.stored['m1'] = _row('m1', content: '最早', createdAt: '2026-12-20T01:00:00.000Z');
      api.stored['m2'] = _row('m2', content: '中间', createdAt: '2026-12-20T02:00:00.000Z');
      api.stored['m3'] = _row('m3', content: '最新', createdAt: '2026-12-20T03:00:00.000Z');
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      await state.refreshMessages();
      expect(_ids(state), ['m1', 'm2', 'm3']);
      final before = Map<String, dynamic>.from(_byId(state, 'm1'));
      api.puts.clear();

      await state.togglePinMessage(_byId(state, 'm1'));
      expect(_ids(state), ['m1', 'm2', 'm3'], reason: '置顶最早的一条不把它挪到顶部');
      expect(api.puts, hasLength(1));
      expect(api.puts.single, {'id': 'm1', 'is_pinned': 1}, reason: '置顶只发 {id,is_pinned}');

      await state.refreshMessages();
      await _settle();
      expect(_ids(state), ['m1', 'm2', 'm3'], reason: '刷新后仍按 created_at 升序');
      final m1 = _byId(state, 'm1');
      expect(m1['is_pinned'], 1);
      expect(m1['pinned_by'], 'mem1');
      expect(m1['pinned_at'], isNotNull);
      expect(m1['author_name'], before['author_name'], reason: '置顶不改作者');
      expect(m1['owner_id'], before['owner_id']);
      expect(m1['content'], before['content']);
      expect(m1['created_at'], before['created_at']);
      expect(m1['seq'], before['seq']);
      expect(state.pinnedMessages.map((m) => m['id']).toList(), ['m1'], reason: '置顶只派生摘要');
      expect(_byId(state, 'm2')['is_pinned'], 0);
      expect(_byId(state, 'm3')['author_name'], '小明');

      // 取消置顶同样不重排
      await state.togglePinMessage(_byId(state, 'm1'));
      expect(_ids(state), ['m1', 'm2', 'm3']);
      expect(api.puts.last, {'id': 'm1', 'is_pinned': 0});
      await state.refreshMessages();
      expect(_ids(state), ['m1', 'm2', 'm3']);
      expect(_byId(state, 'm1')['is_pinned'], 0);
      expect(state.pinnedMessages, isEmpty);
    });

    test('同 created_at 用 id 升序兜底；服务端乱序返回也一样', () async {
      final api = _FakeChatApi();
      const same = '2026-12-20T02:00:00.000Z';
      api.stored['mb'] = _row('mb', content: 'b', createdAt: same);
      api.stored['mc'] = _row('mc', content: 'c', createdAt: same);
      api.stored['ma'] = _row('ma', content: 'a', createdAt: same);
      api.stored['m0'] = _row('m0', content: '早', createdAt: '2026-12-20T01:00:00.000Z');
      api.stored['mz'] = _row('mz', content: '晚', createdAt: '2026-12-20T03:00:00.000Z');
      api.reverseGet = true;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.refreshMessages();
      expect(_ids(state), ['m0', 'ma', 'mb', 'mc', 'mz']);

      // 置顶同一时间里的中间一条，仍然不重排。
      await state.togglePinMessage(_byId(state, 'mb'));
      expect(_ids(state), ['m0', 'ma', 'mb', 'mc', 'mz']);
      expect(_byId(state, 'mb')['is_pinned'], 1);
      expect(_byId(state, 'mb')['author_name'], '小明');

      // 再刷新一次（服务端已置顶）顺序仍一致，且不丢行、不多行。
      await state.refreshMessages();
      await _settle();
      expect(_ids(state), ['m0', 'ma', 'mb', 'mc', 'mz']);
      expect(_ids(state).toSet(), hasLength(5));
    });

    test('旧回包不覆盖新草稿；回包前切换账号：旧回包只结算原成员队列，不污染新账号草稿/队列/本机行', () async {
      final api = _FakeChatApi()..putDelayMs = 300;
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);

      await state.saveChatDraft('旧草稿');
      final sendFuture = state.postFamilyMessage('小明的慢消息');
      await _waitFor(() => api.puts.isNotEmpty, reason: 'PUT 请求已到达服务端');
      final slowId = api.puts.single['id'].toString();
      // 上传中：只有一条本机行
      expect(state.messages, hasLength(1));
      expect(state.messages.single['_local_pending'], isTrue);
      expect(state.messages.single['_local_status'], isNot('sent'));

      // 等待回包期间：用户继续输入（新草稿），并且发生了一次后台刷新。
      await state.saveChatDraft('新草稿');
      await state.refreshMessages();
      expect(await state.loadChatDraft(), '新草稿', reason: '刷新不覆盖草稿');
      expect(state.messages, hasLength(1), reason: '服务端还没有这条，本机行保留');
      expect(state.messages.single['_local_pending'], isTrue);
      expect(state.messages.single['content'], '小明的慢消息');
      expect(api.paths.where((p) => p == 'GET /api/messages').length, greaterThanOrEqualTo(1),
          reason: '刷新只走 messages 路由');
      expect(api.paths.every((p) => p == 'PUT /api/messages' || p == 'GET /api/messages'), isTrue);

      // 回包到达之前切到小红；服务端仍把在途请求归属给小明（fake 在收到请求时已固定归属）。
      api.ownerId = 'mem2';
      api.authorName = '小红';
      state.currentMember = const {'id': 'mem2', 'name': '小红', 'role': 'member'};
      await state.refreshMessages();
      expect(state.messages, isEmpty, reason: '小红的视图里不应出现小明的本机未确认行');
      await state.saveChatDraft('小红的草稿');

      // 等旧回包落地。
      await sendFuture;
      await _settle(80);

      // 小红的草稿/队列/本机行都不被旧回包影响。
      expect(await state.loadChatDraft(), '小红的草稿', reason: '旧回包不覆盖新草稿');
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem2')).entries, isEmpty);
      expect((await FamilyChatQueue.load(state.chatInstanceId, 'mem1')).entries, isEmpty,
          reason: '旧回包结算的是小明自己的队列项');
      expect(await FamilyChatQueue.loadDraft(instanceId: state.chatInstanceId, memberId: 'mem1'), '新草稿');
      expect(state.messages.where((m) => m['_local_pending'] == true), isEmpty,
          reason: '旧回包不会在小红视图里留下本机未确认行');

      // 旧消息最终以“已确认的共享家庭消息（作者小明）”出现，而不是小红的本地行。
      // 契约：旧回包只结算原成员（小明）的队列，不把本机行推给当前正在看的小红视图；
      // 这条已落库的消息要等下一次前台轮询/手动刷新（GET /api/messages）才出现在小红的时间线里。
      final getsBeforeAppear = api.getCount();
      await state.refreshMessages();
      expect(api.getCount(), greaterThan(getsBeforeAppear), reason: '刷新走 GET /api/messages');
      await _waitFor(
        () => state.messages.any((m) => m['id'] == slowId),
        reason: '旧消息经刷新以确认行出现',
      );
      final row = _byId(state, slowId);
      expect(row['owner_id'], 'mem1');
      expect(row['author_name'], '小明');
      expect(row['content'], '小明的慢消息');
      expect(row['seq'], isNotNull);
      expect(row.containsKey('_local_pending'), isFalse);
      expect(row.containsKey('_local_status'), isFalse);
      expect(state.messages, hasLength(1));
      expect(await state.loadChatDraft(), '小红的草稿');
    });
  });
}
