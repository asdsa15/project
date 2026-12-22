// LifeOS v2.1 P0-D §6.1：家庭聊天增量拉取 / 合并 / 最小写入测试。
//
// 使用本地假 HttpServer 模拟键集协议（after_seq + cursor 分页）与旧协议回退，
// 以及真实内存 SQLite（NativeDatabase.memory()）验证本地库事务增量。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart' show NativeDatabase;
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/chat_delta.dart';
import 'package:lifeos_app/services/family_chat_queue.dart';
import 'package:lifeos_app/services/local_db.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _msg(
  String id,
  int changeSeq, {
  String content = '消息',
  String? deletedAt,
  int isPinned = 0,
  String createdAt = '2026-12-20T10:00:00.000Z',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'mem1',
      'author_name': '小明',
      'content': content,
      'image_url': null,
      'is_pinned': isPinned,
      'pinned_by': null,
      'pinned_at': null,
      'seq': changeSeq,
      'change_seq': changeSeq,
      'created_at': createdAt,
      'updated_at': createdAt,
      'deleted_at': deletedAt,
    };

class _FakeChatServer {
  _FakeChatServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final List<Map<String, dynamic>> rows = <Map<String, dynamic>>[];
  final List<Map<String, String>> getRequests = <Map<String, String>>[];
  final List<String> paths = <String>[];
  int pageSize = 500;
  bool legacyMode = false;
  bool stuckCursor = false;
  int nextSeqAdvertised = 999;
  int requestCount = 0;
  int? failRequestNumber;
  int failStatus = 500;
  Duration responseDelay = Duration.zero;
  int inFlight = 0;
  int maxInFlight = 0;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  void seed(Map<String, dynamic> row) {
    rows.add(row);
  }

  Map<String, dynamic> _legacyBody() => <String, dynamic>{
        'resource': 'messages',
        'count': rows.length,
        'cursor': null,
        'rows': rows,
        'next_offset': null,
      };

  Map<String, dynamic> _keysetBody(Map<String, String> query) {
    final cursor = query['cursor'] ?? '';
    int after;
    int start;
    if (cursor == 'same') {
      return <String, dynamic>{
        'resource': 'messages',
        'count': 1,
        'cursor': cursor,
        'rows': <Map<String, dynamic>>[rows.first],
        'next_cursor': 'same',
        'has_more': true,
        'next_seq': nextSeqAdvertised,
      };
    }
    if (stuckCursor) {
      final page = rows.isNotEmpty ? <Map<String, dynamic>>[rows.first] : <Map<String, dynamic>>[];
      return <String, dynamic>{
        'resource': 'messages',
        'count': page.length,
        'cursor': cursor,
        'rows': page,
        'next_cursor': 'same',
        'has_more': true,
        'next_seq': nextSeqAdvertised,
      };
    }
    if (cursor.startsWith('c:')) {
      final parts = cursor.split(':');
      after = int.parse(parts[1]);
      start = int.parse(parts[2]);
    } else {
      after = int.tryParse(query['after_seq'] ?? '0') ?? 0;
      start = 0;
    }
    final filtered = rows
        .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
        .toList()
      ..sort(
        (a, b) => ((a['change_seq'] as num?)?.toInt() ?? 0)
            .compareTo((b['change_seq'] as num?)?.toInt() ?? 0),
      );
    final page = filtered.skip(start).take(pageSize).toList();
    final nextOffset = start + page.length;
    final hasMore = nextOffset < filtered.length;
    return <String, dynamic>{
      'resource': 'messages',
      'count': page.length,
      'cursor': cursor,
      'rows': page,
      'next_cursor': hasMore ? 'c:$after:$nextOffset' : null,
      'has_more': hasMore,
      'next_seq': nextSeqAdvertised,
    };
  }

  Future<void> _handle(HttpRequest req) async {
    final query = Map<String, String>.from(req.uri.queryParameters);
    paths.add('${req.method} ${req.uri.path}');
    if (req.method == 'GET' && req.uri.path == '/api/messages') {
      requestCount++;
      getRequests.add(query);
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      try {
        if (responseDelay > Duration.zero) {
          await Future<void>.delayed(responseDelay);
        }
        req.response.headers.contentType = ContentType.json;
        if (failRequestNumber != null && requestCount == failRequestNumber) {
          req.response.statusCode = failStatus;
          req.response.write(jsonEncode(<String, dynamic>{'message': 'boom'}));
          await req.response.close();
          return;
        }
        final body = legacyMode ? _legacyBody() : _keysetBody(query);
        req.response.write(jsonEncode(body));
        await req.response.close();
      } finally {
        inFlight--;
      }
      return;
    }
    req.response.statusCode = 404;
    req.response.write(jsonEncode(<String, dynamic>{'message': 'not found'}));
    await req.response.close();
  }
}

Future<_FakeChatServer> _startServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return _FakeChatServer(server);
}

Future<LocalDatabase> _openMemoryDb() async {
  final db = await LocalDatabase.open(executor: NativeDatabase.memory());
  addTearDown(db.close);
  return db;
}

Future<void> _resetToggles() async {
  final prefs = await SharedPreferences.getInstance();
  await SyncToggles.instance.load(prefs);
  for (final key in SyncToggleKeys.all) {
    await SyncToggles.instance.set(key, true);
  }
}

Future<Map<String, dynamic>> _cursors(AppState s) async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString(
    s.accountScopeId.isEmpty
        ? 'sync_cursor_v1'
        : AccountScope.scopedKey('sync_cursor_v1', s.accountScopeId),
  );
  if (raw == null || raw.isEmpty) return <String, dynamic>{};
  return Map<String, dynamic>.from(jsonDecode(raw) as Map);
}

AppState _newState(_FakeChatServer server) {
  final s = AppState()
    ..serverUrl = server.baseUrl
    ..apiKey = 'test-key'
    ..currentMember = const <String, dynamic>{
      'id': 'mem1',
      'name': '小明',
      'role': 'member',
    };
  addTearDown(s.dispose);
  return s;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides? previousOverrides;

  setUp(() async {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _resetToggles();
  });

  tearDown(() async {
    HttpOverrides.global = previousOverrides;
    for (final key in SyncToggleKeys.all) {
      await SyncToggles.instance.set(key, true);
    }
  });

  test('无水位：after_seq/cursor 两页全量基线，水位取最大 change_seq，缓存仅 messages，本地库 replace 提交', () async {
    final server = await _startServer();
    server.pageSize = 1;
    server.seed(_msg('m1', 1, content: '第一条', createdAt: '2026-12-20T10:00:01.000Z'));
    server.seed(_msg('m2', 2, content: '第二条', createdAt: '2026-12-20T10:00:02.000Z'));
    final db = await _openMemoryDb();
    final s = _newState(server);
    s.accountScopeKey = AccountScope.scopeKeyFor(
      serverUrl: server.baseUrl,
      memberId: 'mem1',
      instanceId: 'inst-a',
    );
    s.localDbOpener = () async => db;

    await s.refreshMessages();

    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2']);
    expect(server.requestCount, 2);
    expect(server.getRequests.first['after_seq'], '0');
    expect(server.getRequests.first.containsKey('cursor'), isFalse);
    expect(server.getRequests.first['limit'], '500');
    expect(server.getRequests[1]['cursor'], 'c:0:1');
    expect(server.getRequests[1].containsKey('after_seq'), isFalse);

    final cursors = await _cursors(s);
    expect(cursors['messages'], 2, reason: '水位取最大 change_seq 而非 next_seq');
    expect(s.lastSavedCacheResources, <String>{'cache_messages'});
    expect(s.cacheSaveCount, 1);
    expect(s.localDeltaStatus['messages'], 'applied:commit1');
    expect(s.localDeltaStatus['family_messages'], 'applied:commit1');
    final dbRows = await db.readScopedRows(
      'family_messages',
      scope: s.accountScopeKey,
    );
    expect(dbRows.map((r) => r['id']).toSet(), <String>{'m1', 'm2'});
    final state = await db.readSyncState(s.accountScopeKey, 'family_messages');
    expect(state!.afterSeq, 2);
    expect(state.commitVersion, 1);
  });

  test('第二次刷新带 after_seq 水位：空增量不写缓存、不重排、不通知', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一', createdAt: '2026-12-20T10:00:01.000Z'));
    server.seed(_msg('m2', 2, content: '二', createdAt: '2026-12-20T10:00:02.000Z'));
    final s = _newState(server);
    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2']);
    final savesBefore = s.cacheSaveCount;
    final orderBefore = s.messages.map((m) => m['id']).toList();
    final firstRowBefore = Map<String, dynamic>.from(s.messages.first);
    var notifications = 0;
    s.addListener(() => notifications++);

    await s.refreshMessages();

    expect(server.getRequests.last['after_seq'], '2');
    expect(s.cacheSaveCount, savesBefore, reason: '空增量不写缓存');
    expect(s.messages.map((m) => m['id']).toList(), orderBefore);
    expect(s.messages.first, firstRowBefore, reason: '不重排/不替换列表');
    expect(notifications, 0, reason: '无变化不通知');
    expect(s.messagesRefreshFailed, isFalse);
    expect(s.messagesRefreshError, isNull);
    expect(s.lastMessagesSyncedAt, isNotNull);
    final cursors = await _cursors(s);
    expect(cursors['messages'], 2);
  });

  test('增量增改置顶删除：墓碑阻止旧活跃行复活，待发气泡保留，本地库 replace=false 不删无关行', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '最早', createdAt: '2026-12-20T10:00:01.000Z'));
    server.seed(_msg('m2', 2, content: '中间', createdAt: '2026-12-20T10:00:02.000Z'));
    final db = await _openMemoryDb();
    final s = _newState(server);
    final scope = AccountScope.scopeKeyFor(
      serverUrl: server.baseUrl,
      memberId: 'mem1',
      instanceId: 'inst-a',
    );
    s.accountScopeKey = scope;
    s.localDbOpener = () async => db;

    // 本机待发队列项：服务端随后出现同 ID 但内容不一致的行不应覆盖本机气泡。
    final q = await FamilyChatQueue.load(s.chatInstanceId, 'mem1');
    await q.put(FamilyChatPending(
      id: 'p-local',
      content: '还在发送',
      createdAtLocal: '2026-12-20T10:00:05.000Z',
      status: FamilyChatStatus.pending,
      memberId: 'mem1',
      instanceId: s.chatInstanceId,
    ));

    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2', 'p-local']);
    expect(s.messages.last['_local_pending'], isTrue);
    final cursors0 = await _cursors(s);
    expect(cursors0['messages'], 2);

    // 本地库先写入一条与本次增量无关的行（验证 replace=false 不删除缺失行）。
    await db.applyResourceDelta(
      scope: scope,
      resource: 'family_messages',
      rows: <Map<String, dynamic>>[_msg('unrelated', 1, content: '别处数据')],
      replace: false,
    );

    // 增量：编辑 m2、置顶 m1、新增 m3、软删 m1（更高版本）、同 ID 但内容不符的服务端旧行。
    server.seed(_msg(
      'm2',
      4,
      content: '中间已编辑',
      isPinned: 1,
      createdAt: '2026-12-20T10:00:02.000Z',
    ));
    server.seed(_msg('m3', 3, content: '新消息', createdAt: '2026-12-20T10:00:03.000Z'));
    server.seed(_msg(
      'm1',
      5,
      content: '最早',
      deletedAt: '2026-12-20T11:00:00.000Z',
      createdAt: '2026-12-20T10:00:01.000Z',
    ));
    server.seed(_msg('p-local', 6, content: '服务端旧行内容'));

    var notifications = 0;
    s.addListener(() => notifications++);
    await s.refreshMessages();

    expect(server.getRequests.last['after_seq'], '2');
    expect(s.messages.map((m) => m['id']).toList(), <String>['m2', 'm3', 'p-local']);
    final m2 = s.messages.firstWhere((m) => m['id'] == 'm2');
    expect(m2['content'], '中间已编辑');
    expect(m2['is_pinned'], 1);
    final local = s.messages.firstWhere((m) => m['id'] == 'p-local');
    expect(local['content'], '还在发送');
    expect(local['_local_pending'], isTrue);
    expect(notifications, greaterThan(0));
    expect(s.localDeltaStatus['messages'], 'applied:commit3');

    final cursors = await _cursors(s);
    expect(cursors['messages'], 6);
    final dbState = await db.readSyncState(scope, 'family_messages');
    expect(dbState!.afterSeq, 6);
    final active = await db.readScopedRows('family_messages', scope: scope);
    expect(active.map((r) => r['id']).toSet(), contains('unrelated'));
    expect(active.map((r) => r['id']).toSet(), containsAll(<String>['m2', 'm3']));
    final tombstones = await db.readTombstones(
      scope: scope,
      resource: 'family_messages',
    );
    expect(tombstones.map((t) => t['row_key']), contains('m1'));

    final savesAfterDelta = s.cacheSaveCount;

    // 旧活跃行（change_seq 3 < 墓碑 5）晚到：不复活、无可见变化、不写缓存不通知。
    server.seed(_msg(
      'm1',
      3,
      content: '试图复活',
      createdAt: '2026-12-20T10:00:01.000Z',
    ));
    notifications = 0;
    await s.refreshMessages();
    expect(server.getRequests.last['after_seq'], '6');
    expect(s.messages.map((m) => m['id']).toList(), <String>['m2', 'm3', 'p-local']);
    expect(s.messages.any((m) => m['id'] == 'm1'), isFalse);
    expect(s.cacheSaveCount, savesAfterDelta);
    expect(notifications, 0);
    // 墓碑仍保留在内存：更晚的活跃恢复行（change_seq > 5）可以重新出现。
    server.seed(_msg(
      'm1',
      7,
      content: '恢复后',
      createdAt: '2026-12-20T10:00:01.000Z',
    ));
    await s.refreshMessages();
    final restored = s.messages.firstWhere((m) => m['id'] == 'm1');
    expect(restored['content'], '恢复后');
    expect((await _cursors(s))['messages'], 7);
  });

  test('旧活跃行不能复活墓碑，即使当前行已被移除', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一'));
    final s = _newState(server);
    await s.refreshMessages();
    server.seed(_msg('m1', 2, deletedAt: '2026-12-20T11:00:00.000Z'));
    await s.refreshMessages();
    expect(s.messages, isEmpty);
    server.seed(_msg('m1', 1, content: '更旧活跃行'));
    final saves = s.cacheSaveCount;
    await s.refreshMessages();
    expect(s.messages, isEmpty);
    expect(s.cacheSaveCount, saves);
  });

  test('第一页成功、第二页失败：保留旧列表与旧水位、不写缓存；重试成功后整批应用', () async {
    final server = await _startServer();
    server.pageSize = 2;
    server.seed(_msg('m1', 1, content: '一'));
    server.seed(_msg('m2', 2, content: '二'));
    final s = _newState(server);
    await s.refreshMessages();
    final saves = s.cacheSaveCount;
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2']);
    expect((await _cursors(s))['messages'], 2);

    // 增量两页（pageSize=1）：第一页成功，第二页失败。
    server.pageSize = 1;
    server.seed(_msg('m3', 3, content: '三'));
    server.seed(_msg('m4', 4, content: '四'));
    server.failRequestNumber = server.requestCount + 2;
    server.failStatus = 500;
    await s.refreshMessages();

    expect(s.messagesRefreshFailed, isTrue);
    expect(s.messagesRefreshError, isNotNull);
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2']);
    expect((await _cursors(s))['messages'], 2);
    expect(s.cacheSaveCount, saves, reason: '失败不写缓存');
    expect(s.localDeltaStatus['messages'], isNot(startsWith('applied:commit2')));

    // 重试成功：整批增量合并。
    server.failRequestNumber = null;
    await s.refreshMessages();
    expect(s.messagesRefreshFailed, isFalse);
    expect(s.messagesRefreshError, isNull);
    expect(
      s.messages.map((m) => m['id']).toList(),
      <String>['m1', 'm2', 'm3', 'm4'],
    );
    expect((await _cursors(s))['messages'], 4);
    expect(s.cacheSaveCount, saves + 1);
  });

  test('分页游标未推进：视为错误，保留旧状态', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一'));
    final s = _newState(server);
    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1']);

    server.seed(_msg('m2', 2, content: '二'));
    server.pageSize = 1;
    server.stuckCursor = true;
    final saves = s.cacheSaveCount;
    await s.refreshMessages();

    expect(s.messagesRefreshFailed, isTrue);
    expect(s.messagesRefreshError, contains('游标未推进'));
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1']);
    expect((await _cursors(s))['messages'], 1);
    expect(s.cacheSaveCount, saves);
  });

  test('旧服务端（非键集响应）：按完整列表做全量基线替换', () async {
    final server = await _startServer();
    server.legacyMode = true;
    // 旧服务端行不带 change_seq：无水位，且每次刷新都走完整基线。
    Map<String, dynamic> legacyMsg(String id, String content) {
      final row = _msg(id, 0, content: content);
      row.remove('change_seq');
      return row;
    }

    server.seed(legacyMsg('m1', '一'));
    server.seed(legacyMsg('m2', '二'));
    final s = _newState(server);

    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'm2']);
    expect(s.cacheSaveCount, 1);
    expect((await _cursors(s))['messages'] ?? 0, 0);
    expect(
      server.paths.any((p) => p == 'GET /api/messages'),
      isTrue,
    );

    // 服务端切到键集协议（带 change_seq）：建立水位。
    for (final row in server.rows) {
      row['change_seq'] = row['id'] == 'm1' ? 1 : 2;
    }
    server.legacyMode = false;
    await s.refreshMessages();
    expect((await _cursors(s))['messages'], 2);

    // 已有水位后服务端降级为旧协议：仍整表替换（缺行被移除）。
    server.rows.removeWhere((r) => r['id'] == 'm1');
    server.legacyMode = true;
    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m2']);
  });

  test('并发刷新单飞：同一时刻仅一个请求；并发触发只补拉一次，事件期间触发合并进补拉', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一'));
    server.responseDelay = const Duration(milliseconds: 120);
    final s = _newState(server);

    final f1 = s.refreshMessages();
    final f2 = s.refreshMessages();
    await Future.wait(<Future<void>>[f1, f2]);
    expect(server.requestCount, 2, reason: '首轮 1 次 + 自动补拉 1 次');
    expect(server.maxInFlight, 1, reason: '并发调用不并行发请求');
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1']);

    // 顺序调用在上一轮完成后各自发起新请求。
    final before = server.requestCount;
    await s.refreshMessages();
    expect(server.requestCount, before + 1);

    // 在途期间到达多个 SSE 事件：只触发一次自动补拉。
    final base = server.requestCount;
    final f3 = s.refreshMessages();
    final e1 = s.refreshMessagesFromEvent();
    final e2 = s.refreshMessagesFromEvent();
    await Future.wait(<Future<void>>[f3, e1, e2]);
    expect(server.requestCount, base + 2, reason: '在途事件只补拉一次');
    expect(server.maxInFlight, 1);
  });

  test('切号后旧账号晚到回包丢弃：不污染新账号消息列表', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '旧账号消息'));
    server.responseDelay = const Duration(milliseconds: 250);
    final s = _newState(server);
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final fut = s.refreshMessages();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await s.saveConnection(url: 'http://127.0.0.1:9', key: 'key-b');
    await fut;

    expect(s.messages, isEmpty, reason: '旧回包被会话代次/刷新序号丢弃');
    expect(s.messagesRefreshFailed, isFalse);
    expect(s.messagesRefreshError, isNull);
  });

  test('开关 chatIncremental=false：回退旧版全量 GET /api/messages?limit=2000&offset=0', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一'));
    final s = _newState(server);
    await SyncToggles.instance.setChatIncremental(false);

    await s.refreshMessages();

    expect(
      server.getRequests.any(
        (q) => q['limit'] == '2000' && q['offset'] == '0',
      ),
      isTrue,
    );
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1']);
    final cursors = await _cursors(s);
    expect(cursors.containsKey('messages'), isFalse, reason: '旧路径不推进增量游标');
  });

  test('无可见变化但水位推进：不写缓存、不通知，仅持久化游标', () async {
    final server = await _startServer();
    server.seed(_msg('m1', 1, content: '一'));
    final s = _newState(server);
    final q = await FamilyChatQueue.load(s.chatInstanceId, 'mem1');
    await q.put(FamilyChatPending(
      id: 'p-local',
      content: '待发送',
      createdAtLocal: '2026-12-20T10:00:05.000Z',
      status: FamilyChatStatus.pending,
      memberId: 'mem1',
      instanceId: s.chatInstanceId,
    ));
    await s.refreshMessages();
    final saves = s.cacheSaveCount;
    var notifications = 0;
    s.addListener(() => notifications++);
    // 受保护待发气泡收到内容不符的服务端旧行：不覆盖气泡，但水位随 change_seq 推进。
    server.seed(_msg('p-local', 5, content: '不同内容'));
    await s.refreshMessages();
    expect(s.messages.map((m) => m['id']).toList(), <String>['m1', 'p-local']);
    expect(s.messages.last['content'], '待发送');
    expect(s.cacheSaveCount, saves);
    expect(notifications, 0);
    expect(s.messagesRefreshFailed, isFalse);
    expect((await _cursors(s))['messages'], 5);
  });

  group('chatPollDelay', () {
    test('SSE 健康时逐步放宽到 60s 封顶', () {
      expect(
        chatPollDelay(failCount: 0, sseHealthy: true, healthyStep: 0),
        const Duration(seconds: 10),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: true, healthyStep: 1),
        const Duration(seconds: 20),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: true, healthyStep: 2),
        const Duration(seconds: 40),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: true, healthyStep: 3),
        const Duration(seconds: 60),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: true, healthyStep: 9),
        const Duration(seconds: 60),
      );
    });

    test('失败退避 30s/60s；SSE 不健康回到 10s 基线', () {
      expect(
        chatPollDelay(failCount: 1, sseHealthy: true, healthyStep: 5),
        const Duration(seconds: 30),
      );
      expect(
        chatPollDelay(failCount: 2, sseHealthy: true, healthyStep: 5),
        const Duration(seconds: 60),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: false, healthyStep: 5),
        const Duration(seconds: 10),
      );
      expect(
        chatPollDelay(failCount: 0, sseHealthy: false, healthyStep: 0),
        const Duration(seconds: 10),
      );
    });
  });
}
