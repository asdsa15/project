// LifeOS v1.9 家庭聊天 C4 前端联动测试（全 fake：AppState 子类 / ChatC4Service / EventsService / MockClient）。
//
// 覆盖：未读只计他人可见消息、滚到底才单调推进已读；置顶 / 轮询不误清未读；
// SSE 新消息实时出现 + 未读浮标（未到底不清）；引用回复携带 reply_to_id、
// 被删原消息显示「原消息不可用」；@提及解析与 @徽标；长按转家庭交接（assignee / 默认标题）、
// 同目标去重、不同目标 409 文案、关联状态条经 SSE task_handoff / linked_update 实时更新；
// 未读一键摘要（加载态 / 渲染 summary+action_items+pending_questions / 建待办 / 错误态重试）；
// ChatC4Service 薄封装的请求体与错误映射。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/family_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/chat_c4_service.dart';
import 'package:lifeos_app/services/events_service.dart';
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

  final StreamController<LifeOsEvent> _ctrl =
      StreamController<LifeOsEvent>.broadcast();

  @override
  Stream<LifeOsEvent> get events => _ctrl.stream;

  void emit(LifeOsEvent event) => _ctrl.add(event);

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
  final List<Map<String, dynamic>> convertCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> summarizeCalls = <Map<String, dynamic>>[];
  Object? summarizeError;
  Object? convertError;
  Completer<ChatSummary>? summarizeGate;
  ChatSummary summary = const ChatSummary(
    summary: '摘要：周六买菜；周日聚餐待定。',
    actionItems: <ChatActionItem>[
      ChatActionItem(
        title: '买菜',
        dueDate: '2026-12-26',
        assigneeName: '小明',
        sourceMessageId: 'm2',
      ),
      ChatActionItem(title: '订聚餐餐厅'),
    ],
    pendingQuestions: <String>['周日的聚餐订哪家？'],
    source: 'llm',
    messageCount: 2,
  );

  ChatConvertResult Function(String messageId, String target)? onConvert;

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

  @override
  Future<ChatConvertResult> convert(
    String messageId,
    String target, {
    String? assigneeId,
    String? title,
    String? dueDate,
    String? note,
    num? amount,
    String? type,
    String? category,
    Object? qty,
    String? occurredAt,
  }) async {
    convertCalls.add(<String, dynamic>{
      'messageId': messageId,
      'target': target,
      'assigneeId': assigneeId,
      'title': title,
      'dueDate': dueDate,
      'note': note,
      'amount': amount,
      'type': type,
      'category': category,
      'qty': qty,
    });
    final err = convertError;
    if (err != null) throw err;
    final handler = onConvert;
    if (handler != null) return handler(messageId, target);
    final linkedType = switch (target) {
      'handoff' => 'task_handoff',
      'todo' => 'todo',
      'shopping' => 'shopping_item',
      _ => 'transaction',
    };
    final status = switch (target) {
      'handoff' => 'offered',
      'todo' || 'shopping' => 'open',
      _ => 'recorded',
    };
    return ChatConvertResult(
      created: true,
      idempotent: false,
      target: target,
      linkedEntityType: linkedType,
      linkedEntityId: '$target-1',
      linkedStatus: status,
    );
  }

  @override
  Future<ChatSummary> summarizeUnread({
    List<String>? messageIds,
    int? limit,
  }) async {
    summarizeCalls.add(<String, dynamic>{
      'messageIds': messageIds == null ? null : List<String>.from(messageIds),
      'limit': limit,
    });
    final gate = summarizeGate;
    if (gate != null) return gate.future;
    final err = summarizeError;
    if (err != null) throw err;
    return summary;
  }
}

/// AppState 子类：不触网、不起真实队列/定时器，只记录页面调用。
class _FakeChatState extends AppState {
  _FakeChatState(List<Map<String, dynamic>> initialMessages) {
    serverUrl = 'http://fake.local:3000';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{
      'id': 'mem1',
      'name': '小明',
      'role': 'member',
    };
    familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'mem1', 'name': '小明', 'role': 'member'},
      <String, dynamic>{'id': 'mem2', 'name': '小红', 'role': 'member'},
      <String, dynamic>{'id': 'mem3', 'name': '小刚', 'role': 'member'},
    ];
    messages = initialMessages;
  }

  int refreshCount = 0;
  int eventRefreshCount = 0;
  int reconcileRefreshCount = 0;
  int flushCount = 0;
  final List<Map<String, dynamic>> posted = <Map<String, dynamic>>[];
  final List<String> retried = <String>[];
  final List<String> deletedLocal = <String>[];
  final List<String> deletedItems = <String>[];
  final List<Map<String, dynamic>> toggledPins = <Map<String, dynamic>>[];
  final List<String> savedDrafts = <String>[];
  final List<String> todosCreated = <String>[];
  String draftToLoad = '';
  void Function()? onEventRefresh;

  @override
  Future<void> refreshMessages() async {
    refreshCount++;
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
  Future<void> postFamilyMessage(
    String content, {
    String? imageUrl,
    bool pinned = false,
    String? localMediaPath,
    String? attachmentId,
    String? mediaMime,
    int? mediaWidth,
    int? mediaHeight,
    String? replyToId,
    List<String>? mentions,
  }) async {
    posted.add(<String, dynamic>{
      'content': content,
      'replyToId': replyToId,
      'mentions': mentions == null ? null : List<String>.from(mentions),
      'imageUrl': imageUrl,
      'pinned': pinned,
    });
  }

  @override
  Future<void> retryFamilyMessage(String id) async {
    retried.add(id);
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
  Future<void> deleteItem(String resource, String id) async {
    deletedItems.add('$resource/$id');
  }

  @override
  Future<void> togglePinMessage(Map<String, dynamic> msg) async {
    toggledPins.add(msg);
  }

  @override
  Future<void> replaceLocalChatMedia(
    String id, {
    required String localMediaPath,
    required String attachmentId,
    String? mediaMime,
    int? mediaWidth,
    int? mediaHeight,
  }) async {}

  @override
  Future<String> loadChatDraft() async => draftToLoad;

  @override
  Future<void> saveChatDraft(String text) async {
    savedDrafts.add(text);
  }

  @override
  Future<String> createTodoFromChatSummary(int index, ChatActionItem item) async {
    todosCreated.add('$index:${item.title}');
    return 'todo-$index';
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

Widget _app(_FakeChatState state, _FakeC4 c4, _FakeEvents events) => MaterialApp(
      home: FamilyChatPage(
        state: state,
        c4Service: c4,
        eventsService: events,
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

/// UTF-8 JSON 响应（`http.Response(String)` 默认按 latin-1 编码中文会抛 invalid argument）。
http.Response _jsonRes(Object body, int status) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('未读：只计他人可见消息，滚到底才单调推进', () {
    testWidgets('30 条消息里只计他人未删的 9 条；跳转首条未读不清未读；滚到底后 markRead(30)',
        (tester) async {
      final msgs = <Map<String, dynamic>>[];
      for (var seq = 1; seq <= 30; seq++) {
        // 1..10 全是我；>10 奇数是我、偶数是他；seq 14 是他人已删消息。
        final mine = seq <= 10 || seq.isOdd;
        msgs.add(_row(
          'm$seq',
          seq,
          owner: mine ? 'mem1' : 'mem2',
          author: mine ? '小明' : '小红',
          extra: seq == 14 ? <String, dynamic>{'deleted_at': '2026-12-20T08:00:14.000Z'} : null,
        ));
      }
      final state = _FakeChatState(msgs);
      final c4 = _FakeC4(
        unread: ChatUnread(
          lastReadSeq: 10,
          // 服务端故意多算（含本人 11、13… 与已删 14）：页面必须按本地可见消息清洗。
          unreadCount: 20,
          unreadSeqs: List<int>.generate(20, (i) => 11 + i),
          maxSeq: 30,
        ),
      );
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);

      // 首条未读（seq 12 小红）被定位到视口内，未读计数 = 9（他人且未删）。
      final badgeText = find.byKey(const Key('family_chat_unread_badge_text'));
      expect(badgeText, findsOneWidget);
      expect(tester.widget<Text>(badgeText).data, '9 条新消息');
      final bannerText = find.byKey(const Key('family_chat_unread_banner_text'));
      expect(bannerText, findsOneWidget);
      expect(tester.widget<Text>(bannerText).data, '未读 9 条');
      expect(find.text('消息 12'), findsOneWidget);
      expect(c4.fetchCount, greaterThanOrEqualTo(1));
      // 只是进入页面 / 定位首条未读：绝不推进已读。
      expect(c4.markReadCalls, isEmpty);

      // 「置顶」等 state 变更触发 notifyListeners：不清未读。
      await state.togglePinMessage(msgs[1]);
      state.notifyListeners();
      await _frames(tester, count: 4);
      expect(c4.markReadCalls, isEmpty);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsOneWidget);

      // 10s 轮询（silent 刷新未读）：仍不清未读。
      final fetchesBeforePoll = c4.fetchCount;
      await tester.pump(const Duration(seconds: 10));
      await _frames(tester, count: 6);
      expect(c4.fetchCount, greaterThan(fetchesBeforePoll));
      expect(c4.markReadCalls, isEmpty);
      expect(tester.widget<Text>(badgeText).data, '9 条新消息');

      // 用户把列表拖到最底：此时才推进已读，且只推进一次到 30。
      await tester.drag(find.byType(ListView), const Offset(0, -6000));
      await tester.pump();
      await _frames(tester, count: 10);

      expect(c4.markReadCalls, <int>[30]);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);
      expect(find.byKey(const Key('family_chat_unread_banner')), findsNothing);

      // 已在最底时再拖动 / 收到旧消息 SSE：不会重复推进也不回退（单调）。
      await tester.drag(find.byType(ListView), const Offset(0, 100));
      await tester.pump();
      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pump();
      await _frames(tester, count: 4);
      events.emit(LifeOsEvent(
        type: 'family_message',
        resourceType: 'family_message',
        resourceId: 'm12',
        version: 12,
        payload: <String, dynamic>{
          'action': 'edited',
          'seq': 12,
          'owner_id': 'mem2',
        },
      ));
      await _frames(tester, count: 8);
      expect(c4.markReadCalls, <int>[30]);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);

      await _unmount(tester);
    });
  });

  group('SSE：新消息实时出现、未到最底保留未读浮标', () {
    testWidgets('在底部时 SSE 新消息自动滚出并推进已读；上滑后 SSE 新消息只亮浮标',
        (tester) async {
      final msgs = <Map<String, dynamic>>[];
      for (var seq = 1; seq <= 24; seq++) {
        final mine = seq.isOdd;
        msgs.add(_row(
          'm$seq',
          seq,
          owner: mine ? 'mem1' : 'mem2',
          author: mine ? '小明' : '小红',
        ));
      }
      final state = _FakeChatState(msgs);
      final c4 = _FakeC4(
        unread: const ChatUnread(
          lastReadSeq: 24,
          unreadCount: 0,
          unreadSeqs: <int>[],
          maxSeq: 24,
        ),
      );
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 12);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);
      expect(c4.markReadCalls, isEmpty);

      // ---- 阶段 1：用户停在底部，SSE 推来小红的新消息 m25 ----
      state.onEventRefresh = () {
        if (!state.messages.any((m) => m['id'] == 'm25')) {
          state.messages.add(_row('m25', 25,
              owner: 'mem2', author: '小红', content: '周六回家吃饭'));
        }
        c4.unread = const ChatUnread(
          lastReadSeq: 24,
          unreadCount: 1,
          unreadSeqs: <int>[25],
          maxSeq: 25,
        );
      };
      events.emit(LifeOsEvent(
        type: 'family_message',
        resourceType: 'family_message',
        resourceId: 'm25',
        version: 25,
        payload: <String, dynamic>{
          'action': 'created',
          'seq': 25,
          'owner_id': 'mem2',
        },
      ));
      // 只推进几十毫秒：事件到达即增量刷新，不依赖 10s 轮询。
      await _frames(tester, count: 12);

      expect(state.eventRefreshCount, 1);
      expect(find.text('周六回家吃饭'), findsOneWidget);
      // 停在底部 → 新消息可见后推进已读 25，浮标清零。
      expect(c4.markReadCalls, <int>[25]);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);

      // ---- 阶段 2：上滑离开底部，再来 m26 → 只亮未读浮标，不推进已读 ----
      await tester.drag(find.byType(ListView), const Offset(0, 400));
      await tester.pump();
      await _frames(tester, count: 4);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);

      state.onEventRefresh = () {
        if (!state.messages.any((m) => m['id'] == 'm26')) {
          state.messages.add(_row('m26', 26,
              owner: 'mem2', author: '小红', content: '记得带伞'));
        }
        c4.unread = const ChatUnread(
          lastReadSeq: 25,
          unreadCount: 1,
          unreadSeqs: <int>[26],
          maxSeq: 26,
        );
      };
      events.emit(LifeOsEvent(
        type: 'family_message',
        resourceType: 'family_message',
        resourceId: 'm26',
        version: 26,
        payload: <String, dynamic>{
          'action': 'created',
          'seq': 26,
          'owner_id': 'mem2',
        },
      ));
      await _frames(tester, count: 12);

      expect(state.eventRefreshCount, 2);
      expect(c4.markReadCalls, <int>[25], reason: '未滚到底不得推进已读');
      // 消息已并入列表（ListView 子项从 25 变 26），但用户未到底 → 浮标提示。
      final listView = tester.widget<ListView>(find.byType(ListView));
      final delegate = listView.childrenDelegate as SliverChildBuilderDelegate;
      expect(delegate.childCount, 26);
      final badgeText = find.byKey(const Key('family_chat_unread_badge_text'));
      expect(badgeText, findsOneWidget);
      expect(tester.widget<Text>(badgeText).data, '1 条新消息');
      final bannerText = find.byKey(const Key('family_chat_unread_banner_text'));
      expect(bannerText, findsOneWidget);
      expect(tester.widget<Text>(bannerText).data, '未读 1 条');

      // 点浮标 → 滚到最新并推进已读 → 浮标消失、新消息可见。
      await tester.tap(find.byKey(const Key('family_chat_unread_badge')));
      await _frames(tester, count: 20);
      expect(c4.markReadCalls, <int>[25, 26]);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsNothing);
      expect(find.text('记得带伞'), findsOneWidget);

      // reconcile_update 轻量触发 state 刷新；permission_bump 忽略不重复实现。
      events.emit(const LifeOsEvent(type: 'reconcile_update'));
      await _frames(tester, count: 4);
      expect(state.reconcileRefreshCount, 1);
      events.emit(LifeOsEvent(
        type: 'permission_bump',
        payload: <String, dynamic>{'version': 3},
      ));
      await _frames(tester, count: 4);
      expect(state.reconcileRefreshCount, 1);
      expect(state.eventRefreshCount, 2);

      await _unmount(tester);
    });
  });

  group('引用回复 / @提及 / 被删原消息占位', () {
    testWidgets('引用块显示摘要、被删原消息显示「原消息不可用」、发送携带 reply_to_id 与 mentions',
        (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1,
            owner: 'mem2', author: '小红', content: '明天记得买牛奶和鸡蛋'),
        _row('m2', 2,
            owner: 'mem2',
            author: '小红',
            content: '@小明 好的，我下班顺路买',
            extra: <String, dynamic>{
              'mentions': <String>['mem1'],
              'reply_to_id': 'm1',
              'reply_to': <String, dynamic>{
                'id': 'm1',
                'owner_id': 'mem2',
                'author_name': '小红',
                'content': '明天记得买牛奶和鸡蛋',
                'seq': 1,
              },
              'reply_unavailable': false,
            }),
        _row('m3', 3,
            owner: 'mem1',
            author: '小明',
            content: '这条引用的原消息被删了',
            extra: <String, dynamic>{
              'reply_to_id': 'm0',
              'reply_to': <String, dynamic>{
                'id': 'm0',
                'unavailable': true,
                'text': '原消息不可用',
              },
            }),
        _row('m4', 4,
            owner: 'mem1',
            author: '小明',
            content: '本机缓存回退也要占位',
            extra: <String, dynamic>{'reply_to_id': 'gone'}),
      ]);
      final c4 = _FakeC4(
        unread: const ChatUnread(
          lastReadSeq: 4,
          unreadCount: 0,
          unreadSeqs: <int>[],
          maxSeq: 4,
        ),
      );
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 12);

      // m2 的引用块：服务端装饰的 reply_to → 「小红：原消息摘要」。
      expect(find.byKey(const Key('family_chat_quote_text_m1')), findsOneWidget);
      expect(find.text('小红：明天记得买牛奶和鸡蛋'), findsOneWidget);
      // m3（服务端标 unavailable）与 m4（仅 reply_to_id 且原消息不在可见列表）→ 占位文案。
      expect(
        tester.widget<Text>(find.byKey(const Key('family_chat_quote_text_m0'))).data,
        '原消息不可用',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('family_chat_quote_text_gone'))).data,
        '原消息不可用',
      );
      // 被 @ 的消息显示 @徽标。
      expect(find.byKey(const Key('family_chat_mention_badge_m2')), findsOneWidget);
      expect(find.text('@我'), findsOneWidget);
      expect(find.byKey(const Key('family_chat_mention_badge_m1')), findsNothing);

      // 长按 m2 → 动作面板 → 「引用回复」。
      final target = find.text('@小明 好的，我下班顺路买');
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.longPress(target);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const Key('chat_action_quote')), findsOneWidget);
      expect(find.byKey(const Key('chat_action_handoff')), findsOneWidget);

      await tester.tap(find.byKey(const Key('chat_action_quote')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 3);

      // 输入区出现引用条：回复 小红 + 原文摘要。
      expect(find.byKey(const Key('family_chat_reply_bar')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('family_chat_reply_preview'))).data,
        '@小明 好的，我下班顺路买',
      );

      // 输入带 @昵称 的回复并发送。
      await tester.enterText(find.byType(TextField), '收到，@小红 今晚就买');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      await _frames(tester, count: 4);

      expect(state.posted, hasLength(1));
      expect(state.posted.single['content'], '收到，@小红 今晚就买');
      expect(state.posted.single['replyToId'], 'm2');
      expect(state.posted.single['mentions'], <String>['mem2']);
      // 发送后引用条清除。
      expect(find.byKey(const Key('family_chat_reply_bar')), findsNothing);

      // 引用条可取消：再次引用后点取消 → 引用条消失、不携带 reply_to_id。
      await tester.longPress(target);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const Key('chat_action_quote')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 3);
      expect(find.byKey(const Key('family_chat_reply_bar')), findsOneWidget);
      await tester.tap(find.byKey(const Key('family_chat_reply_cancel')));
      await tester.pump();
      await _frames(tester, count: 3);
      expect(find.byKey(const Key('family_chat_reply_bar')), findsNothing);

      await tester.enterText(find.byType(TextField), '普通消息 @小刚');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      await _frames(tester, count: 4);
      expect(state.posted, hasLength(2));
      expect(state.posted[1]['replyToId'], isNull);
      expect(state.posted[1]['mentions'], <String>['mem3']);

      await _unmount(tester);
    });
  });

  group('长按转任务：交接 / 关联状态条 / 去重 / 409', () {
    testWidgets('转交接需选接手人并带 assignee；同目标提示已关联；不同目标展示 409 文案；状态条随 SSE 更新',
        (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1, owner: 'mem2', author: '小红', content: '周六帮我接一下孩子'),
        _row('m2', 2, owner: 'mem1', author: '小明', content: '好'),
      ]);
      final c4 = _FakeC4(
        unread: const ChatUnread(
          lastReadSeq: 2,
          unreadCount: 0,
          unreadSeqs: <int>[],
          maxSeq: 2,
        ),
      );
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 12);

      Future<void> openHandoff() async {
        await tester.longPress(find.text('周六帮我接一下孩子'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const Key('chat_action_handoff')), findsOneWidget);
        await tester.tap(find.byKey(const Key('chat_action_handoff')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _frames(tester, count: 3);
      }

      await openHandoff();
      expect(find.byKey(const Key('chat_convert_submit')), findsOneWidget);
      // 未选接手人 → 校验错误，不发请求。
      await tester.tap(find.byKey(const Key('chat_convert_submit')));
      await tester.pump();
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_convert_error'))).data,
        '请选择接手人',
      );
      expect(c4.convertCalls, isEmpty);

      // 自身（mem1 小明）不在接手人列表；选小刚（mem3）后提交。
      expect(find.byKey(const Key('chat_convert_assignee_mem1')), findsNothing);
      final assignee = find.byKey(const Key('chat_convert_assignee_mem3'));
      await tester.ensureVisible(assignee);
      await tester.pump();
      await tester.tap(assignee);
      await tester.pump();
      final submit = find.byKey(const Key('chat_convert_submit'));
      await tester.ensureVisible(submit);
      await tester.pump();
      await tester.tap(submit);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 10);

      expect(c4.convertCalls, hasLength(1));
      final call = c4.convertCalls.single;
      expect(call['messageId'], 'm1');
      expect(call['target'], 'handoff');
      expect(call['assigneeId'], 'mem3');
      expect(call['title'], '周六帮我接一下孩子');

      // 消息下方出现关联状态条：家庭交接 · 待接受。
      final statusKey = find.byKey(const Key('family_chat_linked_status_m1'));
      expect(statusKey, findsOneWidget);
      expect(tester.widget<Text>(statusKey).data, '关联家庭交接 · 待接受');
      expect(find.byKey(const Key('family_chat_linked_bar_m1')), findsOneWidget);

      // SSE task_handoff(accepted) → 状态条实时更新为「已接受」。
      events.emit(LifeOsEvent(
        type: 'task_handoff',
        resourceType: 'task_handoff',
        resourceId: 'handoff-1',
        version: 2,
        payload: <String, dynamic>{
          'action': 'accepted',
          'status': 'accepted',
          'source_type': 'family_message',
          'source_id': 'm1',
          'owner_id': 'mem2',
          'assignee_id': 'mem3',
        },
      ));
      await _frames(tester, count: 10);
      expect(tester.widget<Text>(statusKey).data, '关联家庭交接 · 已接受');

      // family_message linked_update：m2 关联了待办，随后再收到完成状态。
      events.emit(LifeOsEvent(
        type: 'family_message',
        resourceType: 'family_message',
        resourceId: 'm2',
        version: 2,
        payload: <String, dynamic>{
          'action': 'linked_update',
          'seq': 2,
          'owner_id': 'mem1',
          'linked_entity_type': 'todo',
          'linked_entity_id': 'todo-9',
          'linked_status': 'open',
        },
      ));
      await _frames(tester, count: 10);
      final m2Status = find.byKey(const Key('family_chat_linked_status_m2'));
      expect(m2Status, findsOneWidget);
      expect(tester.widget<Text>(m2Status).data, '关联待办 · 未完成');

      events.emit(LifeOsEvent(
        type: 'family_message',
        resourceType: 'family_message',
        resourceId: 'm2',
        version: 3,
        payload: <String, dynamic>{
          'action': 'linked_update',
          'seq': 2,
          'owner_id': 'mem1',
          'linked_entity_type': 'todo',
          'linked_entity_id': 'todo-9',
          'linked_status': 'completed',
        },
      ));
      await _frames(tester, count: 10);
      expect(tester.widget<Text>(m2Status).data, '关联待办 · 已完成');

      // 重复转同一目标（handoff）：本地按 source_id 去重，直接提示已关联，不再发请求。
      await openHandoff();
      expect(find.byKey(const Key('chat_convert_submit')), findsNothing);
      expect(find.text('该消息已关联家庭交接，无需重复转换'), findsOneWidget);
      expect(c4.convertCalls, hasLength(1));
      expect(tester.widget<Text>(statusKey).data, '关联家庭交接 · 已接受');

      // 等提示消失，避免下一条 SnackBar 排队。
      await tester.pump(const Duration(seconds: 5));
      await _frames(tester, count: 4);

      // 转为其它目标（待办）：服务端 409 already_linked → 展示服务端文案，状态条不变。
      c4.convertError = ApiException(
        409,
        '该消息已关联其它任务，不能重复转换',
        code: 'already_linked',
      );
      await tester.longPress(find.text('周六帮我接一下孩子'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final todoAction = find.byKey(const Key('chat_action_todo'));
      await tester.ensureVisible(todoAction);
      await tester.pump();
      await tester.tap(todoAction);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 3);
      expect(c4.convertCalls, hasLength(1));
      final submit2 = find.byKey(const Key('chat_convert_submit'));
      expect(submit2, findsOneWidget);
      await tester.ensureVisible(submit2);
      await tester.pump();
      await tester.tap(submit2);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 10);

      expect(c4.convertCalls, hasLength(2));
      expect(c4.convertCalls[1]['target'], 'todo');
      expect(c4.convertCalls[1]['assigneeId'], isNull);
      expect(find.text('该消息已关联其它任务，不能重复转换'), findsOneWidget);
      // 失败不改关联状态。
      expect(tester.widget<Text>(statusKey).data, '关联家庭交接 · 已接受');

      await _unmount(tester);
    });
  });

  group('未读一键摘要', () {
    testWidgets('未读时显示入口；加载态 → 渲染 summary/action_items/pending_questions；可建待办；错误态可重试',
        (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1, owner: 'mem1', author: '小明', content: '早上好'),
        _row('m2', 2,
            owner: 'mem2', author: '小红', content: '@小明 周六去买菜，记得带伞'),
        _row('m3', 3, owner: 'mem2', author: '小红', content: '周日的聚餐订哪家？'),
      ]);
      final c4 = _FakeC4(
        unread: const ChatUnread(
          lastReadSeq: 1,
          unreadCount: 2,
          unreadSeqs: <int>[2, 3],
          maxSeq: 3,
        ),
      );
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);

      // v2.3：未读入口收进「更多」菜单，不再固定占 AppBar；先确认菜单里可见。
      Future<void> openSummaryFromMore() async {
        await tester.tap(find.byKey(const Key('family_chat_more')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await _frames(tester, count: 2);
        expect(find.byKey(const Key('family_chat_summarize')), findsOneWidget);
        await tester.tap(find.byKey(const Key('family_chat_summarize')));
      }

      expect(find.byKey(const Key('family_chat_summarize')), findsNothing);
      expect(tester.widget<Text>(find.byKey(const Key('family_chat_unread_badge_text'))).data,
          '2 条新消息');
      expect(c4.markReadCalls, isEmpty);

      // 点「一键摘要」→ 加载态（用 Completer 卡住响应）。
      final gate = Completer<ChatSummary>();
      c4.summarizeGate = gate;
      await openSummaryFromMore();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 3);

      expect(c4.summarizeCalls, hasLength(1));
      expect(c4.summarizeCalls.single['messageIds'], <String>['m2', 'm3']);
      expect(c4.summarizeCalls.single['limit'], isNull);
      expect(find.byKey(const Key('chat_summary_loading')), findsOneWidget);
      expect(find.byKey(const Key('chat_summary_text')), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_hint'))).data,
        '将基于 2 条未读消息生成摘要',
      );

      // 摘要返回 → 渲染正文 / 待办 / 待确认问题。
      c4.summarizeGate = null;
      gate.complete(c4.summary);
      await _frames(tester, count: 12);

      expect(find.byKey(const Key('chat_summary_loading')), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_text'))).data,
        '摘要：周六买菜；周日聚餐待定。',
      );
      expect(find.byKey(const Key('chat_summary_template_note')), findsNothing);
      expect(find.text('待办事项'), findsOneWidget);
      expect(find.text('待确认问题'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_item_title_0'))).data,
        '买菜',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_item_title_1'))).data,
        '订聚餐餐厅',
      );
      // 结构化字段（截止日期 / 接手人）随条目展示。
      expect(find.textContaining('2026-12-26'), findsWidgets);
      expect(find.textContaining('小明'), findsWidgets);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_question_0'))).data,
        '周日的聚餐订哪家？',
      );
      expect(find.byKey(const Key('chat_summary_no_items')), findsNothing);
      expect(find.byKey(const Key('chat_summary_no_questions')), findsNothing);

      // 「建待办」→ 调 state.createTodoFromChatSummary → 变为已建待办。
      final todoBtn = find.byKey(const Key('chat_summary_item_todo_0'));
      await tester.ensureVisible(todoBtn);
      await tester.pump();
      await tester.tap(todoBtn);
      await _frames(tester, count: 8);
      expect(state.todosCreated, <String>['0:买菜']);
      expect(find.byKey(const Key('chat_summary_item_todo_done_0')), findsOneWidget);
      expect(find.text('已建待办'), findsOneWidget);
      expect(find.byKey(const Key('chat_summary_item_todo_0')), findsNothing);

      // 关闭摘要面板（点遮罩）。
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 4);
      expect(find.byKey(const Key('chat_summary_text')), findsNothing);

      // ---- 错误态：加载失败显示失败文案与重试按钮 ----
      c4.summarizeError = ApiException(500, 'AI 服务暂不可用');
      await openSummaryFromMore();
      await tester.pump(const Duration(milliseconds: 400));
      await _frames(tester, count: 8);
      expect(c4.summarizeCalls, hasLength(2));
      expect(find.byKey(const Key('chat_summary_error')), findsOneWidget);
      final errText =
          tester.widget<Text>(find.byKey(const Key('chat_summary_error'))).data ?? '';
      expect(errText, contains('摘要生成失败'));
      expect(errText, contains('AI 服务暂不可用'));
      expect(find.byKey(const Key('chat_summary_retry')), findsOneWidget);
      expect(find.byKey(const Key('chat_summary_text')), findsNothing);

      // 点重试 → 这次成功 → 渲染摘要。
      c4.summarizeError = null;
      c4.summary = const ChatSummary(
        summary: '本地模板摘要：买菜、订餐厅。',
        actionItems: <ChatActionItem>[],
        pendingQuestions: <String>[],
        source: 'template',
        messageCount: 2,
      );
      await tester.tap(find.byKey(const Key('chat_summary_retry')));
      await _frames(tester, count: 10);
      expect(c4.summarizeCalls, hasLength(3));
      expect(find.byKey(const Key('chat_summary_error')), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('chat_summary_text'))).data,
        '本地模板摘要：买菜、订餐厅。',
      );
      // 模板降级提示 + 空列表占位。
      expect(find.byKey(const Key('chat_summary_template_note')), findsOneWidget);
      expect(find.byKey(const Key('chat_summary_no_items')), findsOneWidget);
      expect(find.byKey(const Key('chat_summary_no_questions')), findsOneWidget);
      // 查看摘要不清未读（只有滚到底才推进）。
      expect(c4.markReadCalls, isEmpty);
      expect(find.byKey(const Key('family_chat_unread_badge')), findsOneWidget);

      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _unmount(tester);
    });
  });

  group('ChatC4Service 薄封装（MockClient，不触网）', () {
    test('fetchUnread 解析 unread_seqs / 请求头与路径正确', () async {
      late http.Request captured;
      final svc = ChatC4Service(
        baseUrl: 'http://server.local:3000/',
        apiKey: 'k-123',
        httpClient: MockClient((request) async {
          captured = request;
          return _jsonRes(<String, dynamic>{
            'last_read_seq': 4,
            'unread_count': 2,
            'unread_seqs': <int>[5, 6],
            'max_seq': 6,
          }, 200);
        }),
      );
      addTearDown(svc.dispose);

      final unread = await svc.fetchUnread();
      expect(captured.method, 'GET');
      expect(captured.url.toString(), 'http://server.local:3000/api/family/chat/unread');
      expect(captured.headers['X-API-Key'], 'k-123');
      expect(unread.lastReadSeq, 4);
      expect(unread.unreadCount, 2);
      expect(unread.unreadSeqs, <int>[5, 6]);
      expect(unread.maxSeq, 6);
      expect(svc.lastUnread, isNotNull);
    });

    test('markRead 单调：POST last_read_seq；<= 本地游标时短路不重复请求', () async {
      final requests = <Map<String, dynamic>>[];
      final svc = ChatC4Service(
        baseUrl: 'http://server.local:3000',
        apiKey: 'k-123',
        httpClient: MockClient((request) async {
          requests.add(<String, dynamic>{
            'method': request.method,
            'path': request.url.path,
            'body': request.body.isEmpty ? null : jsonDecode(request.body),
          });
          if (request.method == 'GET') {
            return _jsonRes(<String, dynamic>{
              'last_read_seq': 4,
              'unread_count': 2,
              'unread_seqs': <int>[5, 6],
              'max_seq': 6,
            }, 200);
          }
          final sent = (jsonDecode(request.body) as Map<String, dynamic>)['last_read_seq'] as int;
          final advanced = sent > 4;
          return _jsonRes(<String, dynamic>{
            'last_read_seq': sent,
            'previous_last_read_seq': 4,
            'advanced': advanced,
            'clamped': false,
            'max_seq': 6,
            'unread_count': sent >= 6 ? 0 : 1,
            'unread_seqs': sent >= 6 ? <int>[] : <int>[6],
          }, 200);
        }),
      );
      addTearDown(svc.dispose);

      await svc.fetchUnread();
      final r1 = await svc.markRead(6);
      expect(r1.lastReadSeq, 6);
      expect(r1.unreadSeqs, isEmpty);
      expect(requests.where((r) => r['method'] == 'POST'), hasLength(1));
      final post = requests.firstWhere((r) => r['method'] == 'POST');
      expect(post['path'], '/api/family/chat/read');
      expect(post['body'], <String, dynamic>{'last_read_seq': 6});

      // 回退 / 重复值：客户端短路，返回缓存（单调），不再发请求。
      final r2 = await svc.markRead(3);
      final r3 = await svc.markRead(6);
      expect(r2.lastReadSeq, 6);
      expect(r3.lastReadSeq, 6);
      expect(requests.where((r) => r['method'] == 'POST'), hasLength(1));
      expect(svc.lastUnread!.lastReadSeq, 6);
    });

    test('summarizeUnread 传 message_ids / limit 并解析 summary、action_items、pending_questions', () async {
      final bodies = <Map<String, dynamic>>[];
      final svc = ChatC4Service(
        baseUrl: 'http://server.local:3000',
        apiKey: 'k-123',
        httpClient: MockClient((request) async {
          bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
          return _jsonRes(<String, dynamic>{
            'summary': '周末安排已汇总',
            'action_items': <Object>[
              <String, dynamic>{
                'title': '买菜',
                'due_date': '2026-12-26',
                'assignee_name': '小明',
                'source_message_id': 'm2',
              },
              '订餐厅',
            ],
            'pending_questions': <String>['周日的聚餐订哪家？'],
            'source': 'llm',
            'message_count': 2,
          }, 200);
        }),
      );
      addTearDown(svc.dispose);

      final s = await svc.summarizeUnread(messageIds: const <String>['m2', 'm3']);
      expect(s.summary, '周末安排已汇总');
      expect(s.actionItems, hasLength(2));
      expect(s.actionItems[0].title, '买菜');
      expect(s.actionItems[0].dueDate, '2026-12-26');
      expect(s.actionItems[0].assigneeName, '小明');
      expect(s.actionItems[0].sourceMessageId, 'm2');
      expect(s.actionItems[1].title, '订餐厅');
      expect(s.pendingQuestions, <String>['周日的聚餐订哪家？']);
      expect(s.source, 'llm');
      expect(s.isTemplate, isFalse);
      expect(bodies.single, <String, dynamic>{
        'message_ids': <String>['m2', 'm3'],
      });

      await svc.summarizeUnread(limit: 50);
      expect(bodies[1], <String, dynamic>{'limit': 50});
    });

    test('convert 请求体与路径；409 already_linked 映射为 ApiException.message', () async {
      late http.Request captured;
      final svc = ChatC4Service(
        baseUrl: 'http://server.local:3000',
        apiKey: 'k-123',
        httpClient: MockClient((request) async {
          captured = request;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (body['target'] == 'handoff') {
            return _jsonRes(<String, dynamic>{
              'created': true,
              'idempotent': false,
              'target': 'handoff',
              'linked_entity_type': 'task_handoff',
              'linked_entity_id': 'handoff-1',
              'linked_status': 'offered',
            }, 201);
          }
          return _jsonRes(<String, dynamic>{
            'error': 'already_linked',
            'message': '该消息已关联其它任务，不能重复转换',
            'linked_entity_type': 'task_handoff',
            'linked_entity_id': 'handoff-1',
          }, 409);
        }),
      );
      addTearDown(svc.dispose);

      final ok = await svc.convert(
        'm1',
        'handoff',
        assigneeId: 'mem3',
        title: '接孩子',
        dueDate: '2026-12-26',
        note: '放学后',
      );
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/family/chat/messages/m1/convert');
      expect(captured.headers['X-API-Key'], 'k-123');
      expect(jsonDecode(captured.body), <String, dynamic>{
        'target': 'handoff',
        'assignee_id': 'mem3',
        'title': '接孩子',
        'due_date': '2026-12-26',
        'note': '放学后',
      });
      expect(ok.created, isTrue);
      expect(ok.linkedEntityType, 'task_handoff');
      expect(ok.linkedStatus, 'offered');

      await expectLater(
        svc.convert('m1', 'todo', title: '买牛奶'),
        throwsA(
          isA<ApiException>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.code, 'code', 'already_linked')
              .having((e) => e.message, 'message', '该消息已关联其它任务，不能重复转换'),
        ),
      );
      expect(jsonDecode(captured.body), <String, dynamic>{
        'target': 'todo',
        'title': '买牛奶',
      });
    });
  });

  group('v1.8.1 全局搜索直达消息', () {
    testWidgets('initialMessageId：进入后定位并高亮指定消息（不强行滚到底）', (tester) async {
      final msgs = <Map<String, dynamic>>[];
      for (var seq = 1; seq <= 30; seq++) {
        msgs.add(_row('m$seq', seq, owner: 'mem2', author: '小红'));
      }
      final state = _FakeChatState(msgs);
      final c4 = _FakeC4();
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(
        MaterialApp(
          home: FamilyChatPage(
            state: state,
            initialMessageId: 'm12',
            c4Service: c4,
            eventsService: events,
          ),
        ),
      );
      await _frames(tester, count: 24);

      expect(find.byKey(const ValueKey('family-chat-search-highlight')), findsOneWidget);
      expect(find.text('消息 12'), findsOneWidget);
      // 目标消息位于视口内（而不是停留在最底部）。
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final rect = tester.getRect(find.text('消息 12'));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(screen.height));
      // 最后一条（m30）不应在视口内：说明没有跳到底部。
      expect(find.text('消息 30'), findsNothing);
      await _unmount(tester);
    });

    testWidgets('initialMessageId 不存在时安静回退（不崩、无高亮）', (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        _row('m1', 1),
        _row('m2', 2),
      ]);
      final c4 = _FakeC4();
      final events = _FakeEvents();
      addTearDown(events.close);
      await tester.pumpWidget(
        MaterialApp(
          home: FamilyChatPage(
            state: state,
            initialMessageId: 'missing-id',
            c4Service: c4,
            eventsService: events,
          ),
        ),
      );
      await _frames(tester, count: 16);
      expect(find.byKey(const ValueKey('family-chat-search-highlight')), findsNothing);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });
  });

  group('v1.9 O3 家庭聊天本地待发状态与回前台补发', () {
    Map<String, dynamic> localRow(
      String id,
      String content,
      String status, {
      String? error,
    }) =>
        <String, dynamic>{
          'id': id,
          'content': content,
          'owner_id': 'mem1',
          'author_name': '小明',
          'created_at': '2026-12-20T08:01:00.000Z',
          'updated_at': '2026-12-20T08:01:00.000Z',
          '_local_pending': true,
          '_local_status': status,
          '_local_attempt': 1,
          if (error != null) '_local_error': error,
        };

    testWidgets('文字气泡：pending 显示「发送中…」；failed 显示「发送失败」+「点此重试」并可点击重试', (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        localRow('local-pending-1', '离线发送呢?', 'pending'),
        localRow(
          'local-failed-1',
          '这条发送失败了',
          'failed',
          error: '未确认发送成功，可点重试再发一次',
        ),
      ]);
      final c4 = _FakeC4();
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);
      expect(tester.takeException(), isNull);

      final pendingStatus = find.byKey(const ValueKey('family-chat-msg-status-local-pending-1'));
      expect(pendingStatus, findsOneWidget);
      expect(find.descendant(of: pendingStatus, matching: find.text('发送中…')), findsOneWidget);
      expect(find.text('本地待发'), findsNothing);

      final failedStatus = find.byKey(const ValueKey('family-chat-msg-status-local-failed-1'));
      expect(failedStatus, findsOneWidget);
      expect(find.descendant(of: failedStatus, matching: find.text('发送失败')), findsOneWidget);
      final retryBtn = find.byKey(const ValueKey('family-chat-msg-retry-local-failed-1'));
      expect(retryBtn, findsOneWidget);
      expect(find.descendant(of: retryBtn, matching: find.text('点此重试')), findsOneWidget);

      await tester.ensureVisible(retryBtn);
      await tester.pump();
      await tester.tap(retryBtn);
      await _frames(tester, count: 4);
      expect(state.retried, ['local-failed-1']);
      await _unmount(tester);
    });

    testWidgets('回到前台（resumed）触发一次 flushPendingChatMessages', (tester) async {
      final state = _FakeChatState(<Map<String, dynamic>>[
        localRow('local-pending-1', '离线发送呢?', 'pending'),
      ]);
      final c4 = _FakeC4();
      final events = _FakeEvents();
      addTearDown(events.close);

      await tester.pumpWidget(_app(state, c4, events));
      await _frames(tester, count: 16);
      final baseline = state.flushCount;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _frames(tester, count: 12);

      expect(state.flushCount, baseline + 1, reason: '回到前台只触发一次补发');
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });
  });
}
