// LifeOS v2.3 家庭聊天体验首批可用调整测试（全 fake：AppState 子类 / ChatC4Service /
// EventsService / SearchService，不触网、不启真实定时器）。
//
// 覆盖：
// - 连接/待发状态映射（正在重连 / 重新拉取 / 待发送 N 条）与实时胶囊；
// - 聊天信息：成员只读展示、置顶消息、已加载的图片（非服务端分页）、本机提醒设置，
//   不展示无效开关；
// - 更多菜单项随未读/置顶状态显隐；未读定位、刷新、搜索返回都不清未读、不拉全家数据；
// - 右上搜索只查家庭消息；已删除/无用结果不露内容；点选结果在原聊天定位并高亮，
//   不重复压入聊天页，返回后保留草稿与滚动位置。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/family_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/chat_c4_service.dart';
import 'package:lifeos_app/services/events_service.dart';
import 'package:lifeos_app/services/search_service.dart';
import 'package:lifeos_app/widgets/family_chat/chat_connection_status.dart';
import 'package:lifeos_app/widgets/family_chat/chat_info_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 注入给 fake service 的占位 http client：任何真实请求都直接失败（测试不应触网）。
class _NoHttp extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Future<http.StreamedResponse>.error(
        StateError('fake service must not perform real HTTP'),
      );
}

class _FakeEvents extends EventsService {
  _FakeEvents()
      : super(
          baseUrl: 'http://fake.local:3000',
          apiKey: 'test-key',
          httpClient: _NoHttp(),
        );

  bool startedFlag = false;

  @override
  bool get isStarted => startedFlag;

  final StreamController<LifeOsEvent> _ctrl =
      StreamController<LifeOsEvent>.broadcast();

  @override
  Stream<LifeOsEvent> get events => _ctrl.stream;

  Future<void> close() => _ctrl.close();
}

class _FakeC4 extends ChatC4Service {
  _FakeC4({ChatUnread? unread})
      : unread = unread ??
            const ChatUnread(
              lastReadSeq: 0,
              unreadCount: 0,
              unreadSeqs: <int>[],
              maxSeq: 0,
            ),
        super(
          baseUrl: 'http://fake.local:3000',
          apiKey: 'test-key',
          httpClient: _NoHttp(),
        );

  ChatUnread unread;
  int fetchCount = 0;
  final List<int> markReadCalls = <int>[];

  @override
  Future<ChatUnread> fetchUnread() async {
    fetchCount++;
    return unread;
  }

  @override
  Future<ChatUnread> markRead(int lastReadSeq) async {
    markReadCalls.add(lastReadSeq);
    final remaining =
        unread.unreadSeqs.where((s) => s > lastReadSeq).toList(growable: false);
    unread = ChatUnread(
      lastReadSeq: lastReadSeq,
      unreadCount: remaining.length,
      unreadSeqs: remaining,
      maxSeq: unread.maxSeq < lastReadSeq ? lastReadSeq : unread.maxSeq,
      previousLastReadSeq: unread.lastReadSeq,
      advanced: lastReadSeq > unread.lastReadSeq,
    );
    return unread;
  }
}

class _FakeSearchService extends SearchService {
  _FakeSearchService()
      : super(
          baseUrl: 'http://fake.local:3000',
          apiKey: 'test-key',
          httpClient: _NoHttp(),
        );

  final List<Map<String, dynamic>> calls = <Map<String, dynamic>>[];
  List<SearchItem> items = <SearchItem>[];
  Object? error;
  Completer<void>? gate;

  @override
  Future<SearchResult> search({
    required String query,
    List<String>? types,
    int? limit,
  }) async {
    calls.add(<String, dynamic>{
      'query': query,
      'types': types == null ? null : List<String>.from(types),
      'limit': limit,
    });
    final g = gate;
    if (g != null) await g.future;
    final err = error;
    if (err != null) throw err;
    return SearchResult(
      query: query,
      total: items.length,
      items: List<SearchItem>.from(items),
      availableTypes: const <SearchAvailableType>[],
    );
  }
}

/// AppState 子类：不触网、不起真实队列，只记录页面调用。
class _FakeChatState extends AppState {
  _FakeChatState(List<Map<String, dynamic>> initialMessages) {
    serverUrl = 'http://fake.local:3000';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{
      'id': 'mem1',
      'name': '小明',
      'role': 'admin',
    };
    familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'mem1', 'name': '小明', 'role': 'admin'},
      <String, dynamic>{'id': 'mem2', 'name': '小红', 'role': 'member'},
      <String, dynamic>{'id': 'mem3', 'name': '小刚', 'role': 'member'},
    ];
    messages = initialMessages;
  }

  int refreshCount = 0;
  int eventRefreshCount = 0;
  int reconcileRefreshCount = 0;
  int flushCount = 0;
  int syncAllCount = 0;
  int pendingCountValue = 0;
  int failedCountValue = 0;
  bool failRefresh = false;
  Completer<void>? refreshGate;
  final List<String> savedDrafts = <String>[];
  final List<String> deletedLocal = <String>[];
  String draftToLoad = '';

  /// 让测试主动通知监听者（例如模拟待发队列变化）。
  void emitChange() => notifyListeners();

  @override
  int get chatPendingCount => pendingCountValue;

  @override
  int get chatFailedCount => failedCountValue;

  void Function()? onEventRefresh;

  @override
  Future<void> syncAll() async {
    syncAllCount++;
  }

  @override
  Future<void> refreshMessages() async {
    refreshCount++;
    final gate = refreshGate;
    if (gate != null) await gate.future;
    messagesRefreshFailed = failRefresh;
    notifyListeners();
  }

  @override
  Future<void> refreshMessagesFromEvent() async {
    eventRefreshCount++;
    onEventRefresh?.call();
    notifyListeners();
  }

  @override
  Future<void> refreshReconcileLight() async {
    reconcileRefreshCount++;
  }

  @override
  Future<void> flushPendingChatMessages() async {
    flushCount++;
  }

  @override
  Future<void> deleteLocalFamilyMessage(String id) async {
    deletedLocal.add(id);
  }

  @override
  Future<String> loadChatDraft() async => draftToLoad;

  @override
  Future<void> saveChatDraft(String text) async {
    savedDrafts.add(text);
  }
}

Map<String, dynamic> _row(
  String id,
  int seq, {
  String owner = 'mem1',
  String author = '小明',
  String? content,
  int pinned = 0,
  Map<String, dynamic>? extra,
}) {
  final ts = DateTime.utc(2026, 12, 20, 8, 0, seq).toIso8601String();
  return <String, dynamic>{
    'id': id,
    'owner_id': owner,
    'author_name': author,
    'content': content ?? '消息 $seq',
    'seq': seq,
    'is_pinned': pinned,
    'created_at': ts,
    'updated_at': ts,
    ...?extra,
  };
}

/// 30 条消息：m1 为本人，其余为小红（他人）；可选置顶某一条。
List<Map<String, dynamic>> _manyMessages({int count = 30, String? pinnedId}) {
  final rows = <Map<String, dynamic>>[];
  for (var i = 1; i <= count; i++) {
    final id = 'm$i';
    rows.add(_row(
      id,
      i,
      owner: i == 1 ? 'mem1' : 'mem2',
      author: i == 1 ? '小明' : '小红',
      content: i == 1 ? '早上好' : '消息内容 $i',
      pinned: id == pinnedId ? 1 : 0,
      extra: <String, dynamic>{
        if (id == pinnedId) 'pinned_at': '2026-12-20T08:30:00Z',
      },
    ));
  }
  return rows;
}

/// 服务端未读：seq (lastReadSeq, maxSeq] 均为未读。
ChatUnread _unreadSince(int lastReadSeq, int maxSeq) => ChatUnread(
      lastReadSeq: lastReadSeq,
      unreadCount: maxSeq - lastReadSeq,
      unreadSeqs: <int>[
        for (var s = lastReadSeq + 1; s <= maxSeq; s++) s,
      ],
      maxSeq: maxSeq,
    );

Widget _app(
  _FakeChatState state,
  _FakeC4 c4,
  _FakeEvents events, {
  _FakeSearchService? search,
}) =>
    MaterialApp(
      home: FamilyChatPage(
        state: state,
        c4Service: c4,
        eventsService: events,
        searchService: search,
      ),
    );

/// 推进若干帧（16ms/帧），让 async 加载、post-frame 回调与异步 setState 完成。
Future<void> _frames(WidgetTester tester, {int count = 12}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
  await tester.pump();
}

/// 点开右上「更多」菜单。
Future<void> _openMore(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('family_chat_more')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await _frames(tester, count: 4);
}

/// 在已展开的菜单里点选一项，等菜单收起。
Future<void> _pickMore(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await _frames(tester, count: 8);
}

String _badgeText(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('family_chat_unread_badge_text')))
    .data!;

/// 把某个 key 所在列表项（title/subtitle 等）下的所有 Text 文案拼起来，
/// 用于 key 落在 ListTile 而非 Text 上的只读摘要。
String _keyedTexts(WidgetTester tester, Key key) => tester
    .widgetList<Text>(
      find.descendant(of: find.byKey(key), matching: find.byType(Text)),
    )
    .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
    .join(' | ');

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // ---------------------------------------------------------------------------
  // A. 连接/待发状态映射
  // ---------------------------------------------------------------------------
  group('ChatConnectionStatus 映射', () {
    test('健康且有实时通道：live=true、无提示条', () {
      const s = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 0,
      );
      expect(s.live, isTrue);
      expect(s.reconnecting, isFalse);
      expect(s.refetching, isFalse);
      expect(s.hasPending, isFalse);
      expect(s.hasNotice, isFalse);
      expect(s.pendingLabel, '待发送 0 条');
    });

    test('SSE 未连接、重连尝试中、或尚未启用时不算实时', () {
      const disconnected = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: false,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 0,
      );
      expect(disconnected.live, isFalse);
      expect(disconnected.reconnecting, isTrue);
      expect(disconnected.hasNotice, isTrue);

      const retrying = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 2,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 0,
      );
      expect(retrying.live, isFalse);
      expect(retrying.reconnecting, isTrue);

      // 实时通道根本没启动（例如未配置）：不能伪装成「正在重连」。
      const idle = ChatConnectionStatus(
        sseEnabled: false,
        sseConnected: false,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 0,
      );
      expect(idle.live, isFalse);
      expect(idle.reconnecting, isFalse);
      expect(idle.hasNotice, isFalse);
    });

    test('拉取中 / 刷新失败：refetching；有失败时不算实时', () {
      const refreshing = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: true,
        refreshFailed: false,
        pendingCount: 0,
      );
      expect(refreshing.refetching, isTrue);
      expect(refreshing.live, isFalse);
      expect(refreshing.hasNotice, isTrue);

      const failed = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: true,
        pendingCount: 0,
      );
      expect(failed.refetching, isTrue);
      expect(failed.live, isFalse);
      expect(failed.hasNotice, isTrue);
    });

    test('待发条数：含失败待重试，映射「待发送 N 条」', () {
      const s = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 3,
      );
      expect(s.hasPending, isTrue);
      expect(s.hasNotice, isTrue);
      expect(s.pendingLabel, '待发送 3 条');
      // 有待发但实时通道健康：仍算实时，只额外显示待发提示。
      expect(s.live, isTrue);
    });

    testWidgets('实时胶囊与提示条：全健康不占位；各状态如实显示', (tester) async {
      const healthy = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 0,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Column(
            children: <Widget>[
              ChatLiveStatusPill(),
              ChatConnectionStatusStrip(status: healthy),
            ],
          ),
        ),
      ));
      expect(find.byKey(const Key('family_chat_live_status')), findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_live_status_text')))
            .data,
        '实时',
      );
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsNothing);

      const all = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: false,
        reconnectAttempt: 2,
        refreshing: true,
        refreshFailed: true,
        pendingCount: 3,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: ChatConnectionStatusStrip(status: all)),
      ));
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_reconnecting')))
            .data,
        '正在重连',
      );
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_refetching')))
            .data,
        '重新拉取',
      );
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_pending')))
            .data,
        '待发送 3 条',
      );
      expect(find.byKey(const Key('family_chat_connection_refetch_note')),
          findsOneWidget);

      // 仅待发：只显示待发 chip，不虚报重连 / 拉取。
      const onlyPending = ChatConnectionStatus(
        sseEnabled: true,
        sseConnected: true,
        reconnectAttempt: 0,
        refreshing: false,
        refreshFailed: false,
        pendingCount: 3,
      );
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: ChatConnectionStatusStrip(status: onlyPending)),
      ));
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_pending')))
            .data,
        '待发送 3 条',
      );
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_connection_refetching')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_connection_refetch_note')),
          findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // B. 聊天信息纯函数
  // ---------------------------------------------------------------------------
  group('聊天信息纯函数', () {
    test('只把可见行纳入展示：待发、已删除、失效 id 都不算', () {
      expect(chatInfoRowVisible(_row('a', 1)), isTrue);
      expect(chatInfoRowVisible(_row('', 1)), isFalse);
      expect(
        chatInfoRowVisible(
            _row('b', 1, extra: <String, dynamic>{'_local_pending': true})),
        isFalse,
      );
      expect(
        chatInfoRowVisible(_row('c', 1,
            extra: <String, dynamic>{'deleted_at': '2026-12-20T09:00:00Z'})),
        isFalse,
      );
      expect(
        chatInfoRowVisible(_row('d', 1,
            extra: <String, dynamic>{'_deleted': true})),
        isFalse,
      );
      expect(chatInfoRowVisible(<String, dynamic>{}), isFalse);
    });

    test('置顶消息：只含可见置顶行，按 pinned_at 倒序', () {
      final rows = <Map<String, dynamic>>[
        _row('old', 1,
            content: '旧的置顶',
            pinned: 1,
            extra: <String, dynamic>{'pinned_at': '2026-12-19T08:05:00Z'}),
        _row('normal', 2, content: '普通消息'),
        _row('new', 3,
            content: '新的置顶',
            pinned: 1,
            extra: <String, dynamic>{'pinned_at': '2026-12-20T08:05:00Z'}),
        _row('gone', 4,
            content: '已删除的置顶',
            pinned: 1,
            extra: <String, dynamic>{
              'pinned_at': '2026-12-21T08:05:00Z',
              'deleted_at': '2026-12-21T09:00:00Z',
            }),
        _row('local', 5,
            content: '本机待发置顶',
            pinned: 1,
            extra: <String, dynamic>{
              'pinned_at': '2026-12-21T08:05:00Z',
              '_local_pending': true,
            }),
      ];
      final pinned = chatInfoPinnedMessages(rows);
      expect(pinned.map((m) => m['id']).toList(), <String>['new', 'old']);
    });

    test('图片：只含可见且带 image_url / _local_media_path 的行，最新在前', () {
      final rows = <Map<String, dynamic>>[
        _row('t1', 1, content: '纯文本'),
        _row('i1', 2,
            content: '图片1',
            extra: <String, dynamic>{'image_url': '/api/chat/media/i1.png'}),
        _row('i2', 3,
            content: '本机待发图',
            extra: <String, dynamic>{
              'image_url': '/api/chat/media/i2.png',
              '_local_pending': true,
            }),
        _row('i3', 4,
            content: '已删除图',
            extra: <String, dynamic>{
              'image_url': '/api/chat/media/i3.png',
              'deleted_at': '2026-12-20T09:00:00Z',
            }),
        _row('i4', 5, extra: <String, dynamic>{'_local_media_path': 'C:/x.jpg'}),
      ];
      final imgs = chatInfoImageMessages(rows);
      expect(imgs.map((m) => m['id']).toList(), <String>['i4', 'i1']);
    });

    test('成员按 id 去重，保留首次出现的顺序', () {
      final members = chatInfoMembers(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'mem1', 'name': '小明'},
        <String, dynamic>{'id': 'mem2', 'name': '小红'},
        <String, dynamic>{'id': 'mem1', 'name': '小明（重复）'},
      ]);
      expect(members.map((m) => m['id']).toList(), <String>['mem1', 'mem2']);
    });
  });

  // ---------------------------------------------------------------------------
  // C. 聊天信息页：成员只读、置顶、已加载图片、提醒设置（无无效开关）
  // ---------------------------------------------------------------------------
  group('聊天信息页', () {
    _FakeChatState buildInfoState() {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('p1', 5,
            owner: 'mem2',
            author: '小红',
            content: '周六上午十点集合',
            pinned: 1,
            extra: <String, dynamic>{'pinned_at': '2026-12-20T08:05:00Z'}),
        _row('p0', 1,
            content: '旧的置顶',
            pinned: 1,
            extra: <String, dynamic>{'pinned_at': '2026-12-19T08:05:00Z'}),
        _row('img1', 2,
            owner: 'mem2',
            author: '小红',
            content: '公园照片',
            extra: <String, dynamic>{
              'image_url': '/api/chat/media/img1.png',
            }),
        _row('img2', 3,
            content: '本地待发图片',
            extra: <String, dynamic>{
              'image_url': '/api/chat/media/img2.png',
              '_local_pending': true,
            }),
        _row('img3', 4,
            owner: 'mem2',
            author: '小红',
            content: '已删除图片',
            extra: <String, dynamic>{
              'image_url': '/api/chat/media/img3.png',
              'deleted_at': '2026-12-20T09:00:00Z',
            }),
        _row('txt', 6, content: '纯文本消息'),
      ]);
      state.memberSettings = <String, dynamic>{
        'notify_prefs_json': jsonEncode(<String, bool>{
          'medications': true,
          'packages': true,
        }),
        'quiet_hours': '23:00-07:00',
      };
      return state;
    }

    testWidgets('成员只读展示；置顶与已加载图片只列可见项；提醒仅为本机摘要，无无效开关',
        (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = buildInfoState();
      await tester.pumpWidget(MaterialApp(home: ChatInfoPage(state: state)));
      await _frames(tester, count: 4);

      expect(find.text('聊天信息'), findsOneWidget);

      // ---- 成员：只读，无操作入口，与输入区 @ 提及无关 ----
      final membersSection = find.byKey(const Key('chat_info_members'));
      expect(membersSection, findsOneWidget);
      for (final id in <String>['mem1', 'mem2', 'mem3']) {
        expect(find.byKey(ValueKey('chat_info_member_$id')), findsOneWidget);
      }
      expect(find.text('管理员 · 只读'), findsOneWidget);
      expect(find.text('家庭成员 · 只读'), findsNWidgets(2));
      expect(find.text('我'), findsOneWidget);
      final memberTiles = tester.widgetList<ListTile>(
        find.descendant(of: membersSection, matching: find.byType(ListTile)),
      );
      expect(memberTiles.length, 3);
      for (final tile in memberTiles) {
        expect(tile.onTap, isNull);
        expect(tile.onLongPress, isNull);
        expect(tile.trailing, isNull);
      }
      expect(
        find.descendant(of: membersSection, matching: find.byType(TextField)),
        findsNothing,
      );
      expect(
        find.descendant(
            of: membersSection, matching: find.byType(IconButton)),
        findsNothing,
      );
      expect(
        find.descendant(
            of: membersSection, matching: find.byType(PopupMenuButton<String>)),
        findsNothing,
      );

      // ---- 置顶消息：只列可见置顶，按时间倒序 ----
      expect(find.byKey(const ValueKey('chat_info_pinned_p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_info_pinned_p0')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('chat_info_pinned_img2')),
        findsNothing,
      );
      expect(find.textContaining('小红：周六上午十点集合'), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('chat_info_pinned_p1'))).dy,
        lessThan(
          tester
              .getTopLeft(find.byKey(const ValueKey('chat_info_pinned_p0')))
              .dy,
        ),
      );

      // ---- 已加载的图片：明确边界，不伪装服务端分页 ----
      expect(find.text('已加载的图片'), findsOneWidget);
      expect(find.textContaining('不是服务端媒体分页'), findsOneWidget);
      expect(find.byKey(const Key('chat_info_media_grid')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_info_media_img1')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat_info_media_img2')), findsNothing);
      expect(find.byKey(const ValueKey('chat_info_media_img3')), findsNothing);
      expect(find.textContaining('本地待发图片'), findsNothing);
      expect(find.textContaining('已删除图片'), findsNothing);

      // ---- 提醒设置：本机已有设置只读摘要 + 真实设置页入口 ----
      expect(find.byKey(const Key('chat_info_reminders')), findsOneWidget);
      expect(find.text('提醒设置'), findsOneWidget);
      expect(
        _keyedTexts(tester, const Key('chat_info_reminder_summary')),
        contains('已开启 2 项'),
      );
      expect(find.textContaining('家庭用药、待取快递'), findsOneWidget);
      expect(find.text('23:00-07:00'), findsOneWidget);
      expect(
        find.byKey(const Key('chat_info_reminder_settings')),
        findsOneWidget,
      );
      expect(find.text('调整日常提醒与静默时段'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('chat_info_reminder_note')))
            .data,
        contains('不提供免打扰开关'),
      );

      // 整页没有任何开关类控件（无会话级免打扰接口，不画无效开关）。
      expect(find.byType(Switch), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.byType(CheckboxListTile), findsNothing);
    });

    testWidgets('空态：无置顶、无图片时给出长按置顶与图片边界说明', (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('t1', 1, content: '纯文本消息'),
        _row('t2', 2, owner: 'mem2', author: '小红', content: '另一条文本'),
      ]);
      await tester.pumpWidget(MaterialApp(home: ChatInfoPage(state: state)));
      await _frames(tester, count: 4);

      expect(find.byKey(const Key('chat_info_pinned_empty')), findsOneWidget);
      expect(find.textContaining('长按任意消息'), findsOneWidget);
      expect(find.byKey(const Key('chat_info_media_empty')), findsOneWidget);
      // 未设置提醒：如实显示未开启，不伪造开关。
      expect(
        _keyedTexts(tester, const Key('chat_info_reminder_summary')),
        contains('未开启'),
      );
      expect(find.byType(Switch), findsNothing);
    });

    testWidgets('点选置顶/图片条目把消息 id 交还调用方用于回原聊天定位', (tester) async {
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = buildInfoState();
      String? popped;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                key: const Key('open_info'),
                onPressed: () async {
                  popped = await Navigator.of(context).push<String>(
                    MaterialPageRoute<String>(
                      builder: (_) => ChatInfoPage(state: state),
                    ),
                  );
                },
                child: const Text('打开聊天信息'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('open_info')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat_info_pinned_p1')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('chat_info_pinned_p1')));
      await tester.pumpAndSettle();
      expect(popped, 'p1');
      expect(find.byKey(const Key('chat_info_list')), findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // D. 更多菜单项随未读/置顶状态显隐；刷新/定位不清未读；聊天信息从标题与菜单可达
  // ---------------------------------------------------------------------------
  group('更多菜单与状态显隐', () {
    testWidgets('无未读无置顶：隐藏跳转/摘要，保留长按置顶提示、聊天信息、刷新与同步中心',
        (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1, content: '早上好'),
        _row('m2', 2, content: '今天我来做晚饭'),
      ]);
      final c4 = _FakeC4();
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);

      expect(find.byKey(const Key('family_chat_unread_badge_text')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_summarize')), findsNothing);
      expect(find.byKey(const Key('family_chat_search')), findsOneWidget);
      expect(find.byKey(const Key('family_chat_info_entry')), findsOneWidget);

      await _openMore(tester);
      expect(find.byKey(const Key('family_chat_more_pinned')), findsNothing);
      expect(
          find.byKey(const Key('family_chat_more_pinned_empty')), findsOneWidget);
      expect(find.text('暂无置顶 · 长按消息可置顶'), findsOneWidget);
      expect(find.byKey(const Key('family_chat_more_unread')), findsNothing);
      expect(find.byKey(const Key('family_chat_summarize')), findsNothing);
      expect(find.text('跳至首条未读'), findsNothing);
      expect(find.text('摘要未读'), findsNothing);
      // 固定入口仍在；整家同步不再叫「同步家庭数据」。
      expect(find.byKey(const Key('family_chat_more_info')), findsOneWidget);
      expect(find.text('聊天信息'), findsOneWidget);
      expect(find.byKey(const Key('family_chat_more_refresh')), findsOneWidget);
      expect(find.text('刷新消息'), findsOneWidget);
      expect(
          find.byKey(const Key('family_chat_more_sync_center')), findsOneWidget);
      expect(find.text('同步中心'), findsOneWidget);
      expect(find.text('同步家庭数据'), findsNothing);

      await _unmount(tester);
    });

    testWidgets('有未读且置顶：菜单四项随状态出现；刷新只 refreshMessages 不清未读；信息页回退仍保留未读',
        (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1,
            content: '早上好',
            pinned: 1,
            extra: <String, dynamic>{'pinned_at': '2026-12-20T08:05:00Z'}),
        _row('m2', 2, owner: 'mem2', author: '小红', content: '周六去买菜'),
        _row('m3', 3,
            owner: 'mem2', author: '小红', content: '周日的聚餐订哪家'),
      ]);
      final c4 = _FakeC4(unread: _unreadSince(1, 3));
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);

      expect(_badgeText(tester), '2 条新消息');
      expect(find.byKey(const Key('family_chat_summarize')), findsNothing);
      expect(c4.markReadCalls, isEmpty);

      await _openMore(tester);
      expect(find.byKey(const Key('family_chat_more_pinned')), findsOneWidget);
      expect(find.text('置顶消息'), findsOneWidget);
      expect(find.byKey(const Key('family_chat_more_pinned_empty')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_more_unread')), findsOneWidget);
      expect(find.text('跳至首条未读'), findsOneWidget);
      expect(find.byKey(const Key('family_chat_summarize')), findsOneWidget);
      expect(find.text('摘要未读'), findsOneWidget);

      // 跳至首条未读：定位不清未读。
      await _pickMore(tester, 'family_chat_more_unread');
      expect(c4.markReadCalls, isEmpty);
      expect(_badgeText(tester), '2 条新消息');

      // 刷新消息：只刷新消息与未读读数，不拉全家数据（syncAll）也不清未读。
      final refreshBefore = state.refreshCount;
      final fetchBefore = c4.fetchCount;
      await _openMore(tester);
      await _pickMore(tester, 'family_chat_more_refresh');
      expect(state.refreshCount, greaterThan(refreshBefore));
      expect(state.syncAllCount, 0);
      expect(c4.fetchCount, greaterThan(fetchBefore));
      expect(c4.markReadCalls, isEmpty);
      expect(_badgeText(tester), '2 条新消息');

      // 聊天信息：从菜单 push 新页，不重复压入聊天页。
      await _openMore(tester);
      await _pickMore(tester, 'family_chat_more_info');
      expect(find.text('聊天信息'), findsOneWidget);
      expect(find.byKey(const Key('chat_info_members')), findsOneWidget);
      expect(find.byType(FamilyChatPage), findsNothing);
      expect(find.byType(FamilyChatPage, skipOffstage: false), findsOneWidget);

      // 返回原聊天页：仍是同一页，未读不被清空。
      await tester.pageBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 8);
      expect(find.byType(FamilyChatPage), findsOneWidget);
      expect(find.text('聊天信息'), findsNothing);
      expect(_badgeText(tester), '2 条新消息');
      expect(c4.markReadCalls, isEmpty);
      expect(state.syncAllCount, 0);

      await _unmount(tester);
    });
  });

  // ---------------------------------------------------------------------------
  // E. 标题「家庭聊天 ›」→ 聊天信息 → 点置顶消息回原聊天定位
  // ---------------------------------------------------------------------------
  group('标题进入聊天信息并回原聊天定位', () {
    testWidgets('只保留一个聊天页；置顶消息定位后可见且不误标已读', (tester) async {
      final state = _FakeChatState(_manyMessages(count: 30, pinnedId: 'm25'));
      final c4 = _FakeC4(unread: _unreadSince(1, 30));
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 20);

      expect(find.byType(FamilyChatPage), findsOneWidget);
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);

      // 标题「家庭聊天 ›」打开聊天信息。
      await tester.tap(find.byKey(const Key('family_chat_info_entry')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 8);

      expect(find.text('聊天信息'), findsOneWidget);
      final pinnedTile = find.byKey(const ValueKey('chat_info_pinned_m25'));
      await tester.ensureVisible(pinnedTile);
      await tester.pump();
      expect(pinnedTile, findsOneWidget);
      // 新页覆盖在原聊天页之上：聊天页仍在栈里（offstage），没有第二个实例。
      expect(find.byType(FamilyChatPage), findsNothing);
      expect(find.byType(FamilyChatPage, skipOffstage: false), findsOneWidget);

      // 点置顶消息：pop 结果回到原聊天页定位（不新增聊天页，不标成搜索高亮）。
      await tester.tap(pinnedTile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 30);

      expect(find.text('聊天信息'), findsNothing);
      expect(find.byType(FamilyChatPage), findsOneWidget);
      expect(find.byType(FamilyChatPage, skipOffstage: false), findsOneWidget);
      // 置顶条摘要是「置顶 · 小红：消息内容 25」，消息气泡是独立的精确文案。
      expect(find.text('置顶 · 小红：消息内容 25'), findsOneWidget);
      expect(find.text('消息内容 25'), findsOneWidget);
      expect(find.textContaining('消息内容 25'), findsNWidgets(2));
      expect(find.byKey(const ValueKey('family-chat-search-highlight')),
          findsNothing);
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);
      expect(state.syncAllCount, 0);

      await _unmount(tester);
    });
  });

  // ---------------------------------------------------------------------------
  // F. 右上搜索：默认只查家庭消息；失效/无权结果不露内容；点选原页定位高亮；保草稿与未读
  // ---------------------------------------------------------------------------
  group('右上搜索', () {
    _FakeSearchService buildSearch() => _FakeSearchService()
      ..error = ApiException(500, '搜索服务暂不可用')
      ..items = const <SearchItem>[
        SearchItem(
          entityType: 'family_messages',
          entityTypeLabel: '家庭消息',
          entityId: 'ghost',
          title: '已删除的私密标题',
          snippet: '已删除的私密摘要',
          date: '2026-12-20T08:20:00Z',
          target: 'family_chat',
        ),
        SearchItem(
          entityType: 'family_messages',
          entityTypeLabel: '家庭消息',
          entityId: 'm20',
          title: '小红：消息内容 20',
          snippet: '消息内容 20',
          date: '2026-12-20T08:20:00Z',
          target: 'family_chat',
        ),
        SearchItem(
          entityType: 'family_messages',
          entityTypeLabel: '家庭消息',
          entityId: 'm5',
          title: '小红：消息内容 5',
          snippet: '消息内容 5',
          date: '2026-12-20T08:05:00Z',
          target: 'family_chat',
        ),
        // 即便服务端误返回其它类型，本页只呈现家庭消息。
        SearchItem(
          entityType: 'todos',
          entityTypeLabel: '待办',
          entityId: 'todo-1',
          title: '买菜待办',
          snippet: '与该聊天无关',
          date: '2026-12-20T08:06:00Z',
          target: 'todos',
        ),
      ];

    testWidgets('仅查 family_messages；失败可重试；无效结果不露内容；点选在原页定位高亮并保留草稿与未读',
        (tester) async {
      final state = _FakeChatState(_manyMessages(count: 30));
      final c4 = _FakeC4(unread: _unreadSince(1, 30));
      final events = _FakeEvents();
      addTearDown(events.close);
      final search = buildSearch();

      await tester.pumpWidget(_app(state, c4, events, search: search));
      await _frames(tester, count: 20);

      expect(find.byKey(const Key('family_chat_summarize')), findsNothing);
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);

      // 先写草稿（300ms 防抖落盘）。
      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), '还没发出去的草稿');
      await tester.pump(const Duration(milliseconds: 350));
      expect(state.savedDrafts, contains('还没发出去的草稿'));

      await tester.tap(find.byKey(const Key('family_chat_search')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 4);
      expect(find.byKey(const Key('family_chat_search_sheet')), findsOneWidget);
      expect(find.textContaining('仅搜索家庭消息'), findsOneWidget);

      // 防抖：300ms 内不发请求。
      await tester.enterText(
          find.byKey(const Key('family_chat_search_input')), '买菜');
      await tester.pump(const Duration(milliseconds: 100));
      expect(search.calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 250));
      await _frames(tester, count: 4);
      expect(search.calls, hasLength(1));
      expect(search.calls.single['query'], '买菜');
      expect(search.calls.single['types'], <String>['family_messages']);

      // 失败态可重试。
      expect(find.byKey(const Key('family_chat_search_error')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('family_chat_search_error')))
            .data,
        '搜索失败：搜索服务暂不可用',
      );
      search.error = null;
      await tester.tap(find.byKey(const Key('family_chat_search_retry')));
      await _frames(tester, count: 6);
      expect(search.calls, hasLength(2));

      // 只显示当前已加载且可见的家庭消息；失效/无权/非家庭消息不露内容。
      expect(find.byKey(const ValueKey('family_chat_search_result_m20')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('family_chat_search_result_m5')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('family_chat_search_result_ghost')),
          findsNothing);
      expect(find.textContaining('已删除的私密'), findsNothing);
      expect(
          find.byKey(const ValueKey('family_chat_search_result_todo-1')),
          findsNothing);
      expect(find.textContaining('与该聊天无关'), findsNothing);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_search_hidden_note')))
            .data,
        contains('另有 2 条'),
      );
      // 搜索本身不改变已读。
      expect(c4.markReadCalls, isEmpty);

      // 点选结果 → 面板关闭，在原聊天定位并高亮 m20；不压入新的聊天页。
      await tester.tap(
          find.byKey(const ValueKey('family_chat_search_result_m20')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 30);

      expect(find.byKey(const Key('family_chat_search_sheet')), findsNothing);
      expect(find.byType(FamilyChatPage), findsOneWidget);
      expect(find.byType(FamilyChatPage, skipOffstage: false), findsOneWidget);
      expect(find.byKey(const ValueKey('family-chat-search-highlight')),
          findsOneWidget);
      expect(find.textContaining('消息内容 20'), findsOneWidget);
      // 定位高亮不清未读，草稿仍在输入框里。
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '还没发出去的草稿',
      );
      expect(state.syncAllCount, 0);

      await _unmount(tester);
    });

    testWidgets('打开搜索再返回：滚动位置、草稿与未读都保留', (tester) async {
      final state = _FakeChatState(_manyMessages(count: 30));
      final c4 = _FakeC4(unread: _unreadSince(1, 30));
      final events = _FakeEvents();
      addTearDown(events.close);
      final search = buildSearch()..error = null;

      await tester.pumpWidget(_app(state, c4, events, search: search));
      await _frames(tester, count: 20);
      expect(_badgeText(tester), '29 条新消息');

      // 向上滑往更新的消息（离开底部，避免触发已读推进）。
      await tester.drag(find.byType(ListView), const Offset(0, -240));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final offsetBefore =
          tester.widget<ListView>(find.byType(ListView)).controller!.offset;
      expect(offsetBefore, greaterThan(100));

      // 写草稿，再打开搜索（输入框失焦、聚焦状态切换）。
      await tester.enterText(find.byType(TextField), '搜索完还要继续写的草稿');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byKey(const Key('family_chat_search')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 4);
      expect(find.byKey(const Key('family_chat_search_sheet')), findsOneWidget);

      // 不点结果直接返回（系统返回 / 关闭面板）。
      Navigator.of(
        tester.element(find.byKey(const Key('family_chat_search_sheet'))),
      ).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 10);

      expect(find.byKey(const Key('family_chat_search_sheet')), findsNothing);
      expect(find.byType(FamilyChatPage), findsOneWidget);
      final offsetAfter =
          tester.widget<ListView>(find.byType(ListView)).controller!.offset;
      expect(offsetAfter, closeTo(offsetBefore, 1.0));
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '搜索完还要继续写的草稿',
      );
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);
      expect(state.syncAllCount, 0);

      await _unmount(tester);
    });
  });

  // ---------------------------------------------------------------------------
  // G. 连接异常在聊天页按状态展示：正在重连 / 重新拉取 / 待发送 N 条
  // ---------------------------------------------------------------------------
  group('聊天页连接状态', () {
    testWidgets('SSE 断开显示正在重连；连上显示实时；待发聚合；手动刷新显示重新拉取', (tester) async {
      final state = _FakeChatState(_manyMessages(count: 30));
      final c4 = _FakeC4(unread: _unreadSince(1, 30));
      final events = _FakeEvents()..startedFlag = true;
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 20);

      // SSE 已启动但尚未连上：正在重连，不显示「实时」。
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_reconnecting')))
            .data,
        '正在重连',
      );
      expect(
          find.byKey(const Key('family_chat_live_status')), findsNothing);

      // 连上：显示实时胶囊，提示条消失。
      events.connected.value = true;
      await tester.pump();
      expect(find.byKey(const Key('family_chat_live_status')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('family_chat_live_status_text')))
            .data,
        '实时',
      );
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsNothing);

      // 断开且进入重连退避：撤回实时胶囊，显示正在重连。
      events.connected.value = false;
      events.reconnectAttempt.value = 2;
      await tester.pump();
      expect(find.byKey(const Key('family_chat_live_status')), findsNothing);
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsOneWidget);

      // 待发队列：待发送 2 + 失败待重试 1 → 待发送 3 条（重连 chip 同时保留）。
      state.pendingCountValue = 2;
      state.failedCountValue = 1;
      state.emitChange();
      await tester.pump();
      expect(find.byKey(const Key('family_chat_connection_pending')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_pending')))
            .data,
        '待发送 3 条',
      );
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsOneWidget);

      // 队列清空后待发 chip 消失。
      state.pendingCountValue = 0;
      state.failedCountValue = 0;
      state.emitChange();
      await tester.pump();
      expect(
          find.byKey(const Key('family_chat_connection_pending')), findsNothing);
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsOneWidget);

      // 恢复实时后手动刷新：请求未返回期间显示「重新拉取」，返回后恢复。
      events.reconnectAttempt.value = 0;
      events.connected.value = true;
      await tester.pump();
      expect(find.byKey(const Key('family_chat_live_status')), findsOneWidget);

      final gate = Completer<void>();
      state.refreshGate = gate;
      await _openMore(tester);
      await tester.tap(find.byKey(const Key('family_chat_more_refresh')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 4);
      expect(find.byKey(const Key('family_chat_connection_refetching')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(
                find.byKey(const Key('family_chat_connection_refetching')))
            .data,
        '重新拉取',
      );
      expect(find.byKey(const Key('family_chat_live_status')), findsNothing);

      gate.complete();
      await _frames(tester, count: 12);
      expect(find.byKey(const Key('family_chat_connection_refetching')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_live_status')), findsOneWidget);
      expect(find.byKey(const Key('family_chat_connection_status')),
          findsNothing);
      // 手动刷新仍不清未读、不拉全家数据。
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);
      expect(state.syncAllCount, 0);

      await _unmount(tester);
    });

    testWidgets('增量刷新失败：显示重新拉取与退避重试说明；SSE 未启用时不虚报正在重连', (tester) async {
      final state = _FakeChatState(_manyMessages(count: 30))..failRefresh = true;
      final c4 = _FakeC4(unread: _unreadSince(1, 30));
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 20);

      expect(find.byKey(const Key('family_chat_connection_refetching')),
          findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('family_chat_connection_refetch_note')))
            .data,
        contains('稍后自动重试'),
      );
      expect(find.byKey(const Key('family_chat_connection_reconnecting')),
          findsNothing);
      expect(find.byKey(const Key('family_chat_live_status')), findsNothing);
      // 失败只影响刷新提示，不清未读。
      expect(_badgeText(tester), '29 条新消息');
      expect(c4.markReadCalls, isEmpty);

      await _unmount(tester);
    });
  });
}
