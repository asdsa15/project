import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.8 §2.5D「进入/切换会话精准定位最新消息」回归测试。
///
/// 真实页面 + 假网络层：不依赖服务端，直接比较消息列表的 pixels 与
/// maxScrollExtent，并校验最后一条（或目标用户消息）在视口内可见。

class _FakeAiApi extends LifeOsApiClient {
  _FakeAiApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  final List<String> openedConversationIds = [];
  final List<String> deletedIds = [];
  List<Map<String, dynamic>> conversations = [];
  final Map<String, List<Map<String, dynamic>>> conversationsById = {};
  List<Map<String, dynamic>> chatEvents = [];
  StreamController<Map<String, dynamic>>? chatController;

  @override
  Future<Map<String, dynamic>> listAiConversations() async => {
    'conversations': conversations
        .map((e) => Map<String, dynamic>.from(e))
        .toList(),
    'quota': {'window_hours': 5, 'window_used': 0, 'window_limit': 5000000},
    'llm_configured': true,
  };

  @override
  Future<List<Map<String, dynamic>>> getAiConversation(String id) async {
    openedConversationIds.add(id);
    return (conversationsById[id] ?? const <Map<String, dynamic>>[])
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  @override
  Future<Map<String, dynamic>> deleteAiConversation(String id) async {
    deletedIds.add(id);
    conversations.removeWhere((c) => c['conversation_id'] == id);
    return {'ok': true};
  }

  @override
  Stream<Map<String, dynamic>> streamAiChat({
    required http.Client transport,
    String? conversationId,
    required String message,
    bool webSearch = true,
    bool usePersonalData = true,
    String contextMode = 'auto',
    List<String>? images,
    String? contextReportId,
    String? profileId,
    String? mode,
    List<Map<String, dynamic>>? documents,
    double? temperature,
    int? historyRounds,
  }) {
    chatCalls.add({
      'conversation_id': conversationId,
      'message': message,
      'context_report_id': contextReportId,
      'profile_id': profileId,
      'mode': mode,
      'documents': documents,
    });
    final ctrl = chatController;
    if (ctrl != null) return ctrl.stream;
    return Stream<Map<String, dynamic>>.fromIterable(chatEvents);
  }
}

class _FakeAiState extends AppState {
  _FakeAiState(this._api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
  }

  final _FakeAiApi _api;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncAll() async {}
}

void _useSurface(WidgetTester tester, {Size size = const Size(430, 900)}) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// 构造一段足够长的历史（默认 14 轮问答 = 28 条，远超一屏）。
List<Map<String, dynamic>> _longHistory({
  int rounds = 14,
  String tag = '',
}) {
  final out = <Map<String, dynamic>>[];
  for (var i = 0; i < rounds; i++) {
    out.add({
      'role': 'user',
      'content':
          '第 ${i + 1} 轮提问$tag：帮我看看这个月的餐饮预算和超支情况，并给出三条可执行建议。'
              '${'补充说明：优先保留必要开销。' * 3}',
    });
    out.add({
      'role': 'assistant',
      'content': List.generate(
        8,
        (j) => '- 第 ${j + 1} 条建议：减少外卖频次，优先消耗冰箱库存，周末集中备餐。',
      ).join('\n'),
    });
  }
  return out;
}

Future<_FakeAiState> _pumpChat(
  WidgetTester tester,
  _FakeAiApi api, {
  List<Map<String, dynamic>>? cachedMessages,
  String? cachedConversationId,
  String? contextReportId,
  Size size = const Size(430, 900),
  bool settle = true,
}) async {
  _useSurface(tester, size: size);
  final initial = <String, Object>{};
  if (cachedMessages != null) {
    initial['ai_last_messages'] = jsonEncode(cachedMessages);
  }
  if (cachedConversationId != null) {
    initial['ai_last_conv_id'] = cachedConversationId;
  }
  SharedPreferences.setMockInitialValues(initial);
  final state = _FakeAiState(api);
  await tester.pumpWidget(
    MaterialApp(
      home: AiChatPage(state: state, contextReportId: contextReportId),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
  }
  return state;
}

ListView _messageList(WidgetTester tester) =>
    tester.widget<ListView>(find.byKey(const ValueKey('ai-chat-message-list')));

ScrollController _listController(WidgetTester tester) =>
    _messageList(tester).controller!;

/// 断言：列表可滚动且当前停在最底部（pixels == maxScrollExtent）。
void _expectAtBottom(WidgetTester tester, {String? reason}) {
  final ctrl = _listController(tester);
  expect(ctrl.hasClients, isTrue, reason: '消息列表尚未挂载');
  final pos = ctrl.position;
  expect(
    pos.maxScrollExtent,
    greaterThan(1.0),
    reason: '长历史应当可以滚动（内容高度需大于视口）',
  );
  expect(
    (pos.maxScrollExtent - pos.pixels).abs(),
    lessThan(1.0),
    reason: '${reason ?? ''} 期望贴底：pixels=${pos.pixels} '
        'maxScrollExtent=${pos.maxScrollExtent}',
  );
  expect(find.byKey(const ValueKey('ai-jump-bottom')), findsNothing);
}

/// 断言：某条消息当前在视口内完整（或至少主体）可见。
void _expectMessageVisible(
  WidgetTester tester,
  int index, {
  required bool isUser,
}) {
  final finder = find.byKey(
    ValueKey(isUser ? 'ai-user-msg-$index' : 'ai-message-$index'),
  );
  expect(finder, findsOneWidget, reason: '第 $index 条消息应已构建在列表内');
  final size = tester.view.physicalSize / tester.view.devicePixelRatio;
  final rect = tester.getRect(finder);
  // 底部必须在视口内（消息的结尾/最新内容是可见的）。
  expect(
    rect.bottom,
    lessThanOrEqualTo(size.height + 1.0),
    reason: '第 $index 条消息底部越出视口：$rect，视口高 ${size.height}',
  );
  expect(
    rect.bottom,
    greaterThan(0),
    reason: '第 $index 条消息完全在视口上方：$rect',
  );
  // 高度小于视口的长消息必须整条可见；比视口还高的超长消息只要求尾部可见。
  if (rect.height <= size.height) {
    expect(
      rect.top,
      greaterThanOrEqualTo(-1.0),
      reason: '第 $index 条消息顶部越出视口：$rect',
    );
  }
}

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-menu-btn')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-session-drawer')), findsOneWidget);
}

/// 标题栏右侧「⋯」：目录、对话设置、手动刷新都收在这里。
Future<void> _openMoreMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-chat-more-sheet')), findsOneWidget);
}

Future<void> _closeMoreMenu(WidgetTester tester) async {
  Navigator.of(
    tester.element(find.byKey(const ValueKey('ai-chat-more-sheet'))),
  ).pop();
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-chat-more-sheet')), findsNothing);
}

Future<void> _openOutlineFromMore(WidgetTester tester) async {
  await _openMoreMenu(tester);
  final entry = find.byKey(const ValueKey('ai-chat-outline-btn'));
  expect(entry, findsOneWidget);
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

void main() {
  group('进入页面精准定位最新消息', () {
    testWidgets('本地缓存恢复长历史后停在底部，退出重进仍贴底', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory();
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '餐饮预算长会话', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-long',
      );

      _expectAtBottom(tester, reason: '本地缓存恢复');
      _expectMessageVisible(tester, msgs.length - 1, isUser: false);
      final firstOffset = _listController(tester).offset;
      // 确认第一帧后就贴底（不是靠后续用户滚动碰巧到达）。
      expect(firstOffset, greaterThan(0));

      // 退出页面再重新进入（同样的本地缓存 + 新的页面 State）。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        MaterialApp(home: AiChatPage(state: _FakeAiState(api))),
      );
      await tester.pumpAndSettle();

      _expectAtBottom(tester, reason: '退出重进');
      _expectMessageVisible(tester, msgs.length - 1, isUser: false);
    });

    testWidgets('无本地缓存时自动打开最近活跃会话并停在底部', (tester) async {
      final api = _FakeAiApi();
      final newest = _longHistory(rounds: 12, tag: '（最近）');
      final older = _longHistory(rounds: 6, tag: '（更早）');
      api.conversations = [
        {'conversation_id': 'c-newest', 'title': '最近活跃会话', 'message_count': newest.length},
        {'conversation_id': 'c-older', 'title': '旧会话', 'message_count': older.length},
      ];
      api.conversationsById['c-newest'] = newest;
      api.conversationsById['c-older'] = older;

      await _pumpChat(tester, api);

      expect(api.openedConversationIds, ['c-newest']);
      _expectAtBottom(tester, reason: '服务端最近活跃会话首次打开');
      _expectMessageVisible(tester, newest.length - 1, isUser: false);
      // 最近会话的用户提问 > 3：定位目录入口应出现在标题栏「⋯」菜单里。
      await _openMoreMenu(tester);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsOneWidget);
      await _closeMoreMenu(tester);
    });

    testWidgets('切换会话：长→短→长，每次都停在最新一条', (tester) async {
      final api = _FakeAiApi();
      final longMsgs = _longHistory(rounds: 14, tag: '（长）');
      final shortMsgs = _longHistory(rounds: 7, tag: '（短）');
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '长会话', 'message_count': longMsgs.length},
        {'conversation_id': 'c-short', 'title': '短会话', 'message_count': shortMsgs.length},
      ];
      api.conversationsById['c-long'] = longMsgs;
      api.conversationsById['c-short'] = shortMsgs;

      await _pumpChat(
        tester,
        api,
        cachedMessages: longMsgs,
        cachedConversationId: 'c-long',
      );
      _expectAtBottom(tester, reason: '初始长会话');
      _expectMessageVisible(tester, longMsgs.length - 1, isUser: false);

      // 切到短会话。
      await _openDrawer(tester);
      await tester.tap(find.byKey(const ValueKey('ai-drawer-item-c-short')));
      await tester.pumpAndSettle();
      expect(api.openedConversationIds, ['c-short']);
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsNothing);
      _expectAtBottom(tester, reason: '切换到短会话');
      _expectMessageVisible(tester, shortMsgs.length - 1, isUser: false);
      expect(
        find.byKey(ValueKey('ai-message-${longMsgs.length - 1}')),
        findsNothing,
      );

      // 再切回长会话。
      await _openDrawer(tester);
      await tester.tap(find.byKey(const ValueKey('ai-drawer-item-c-long')));
      await tester.pumpAndSettle();
      expect(api.openedConversationIds, ['c-short', 'c-long']);
      _expectAtBottom(tester, reason: '切回长会话');
      _expectMessageVisible(tester, longMsgs.length - 1, isUser: false);

      // 连续切换（不等待中间 settle 的快速操作）后仍应贴底。
      await _openDrawer(tester);
      await tester.tap(find.byKey(const ValueKey('ai-drawer-item-c-short')));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '再次切到短会话');
      _expectMessageVisible(tester, shortMsgs.length - 1, isUser: false);
    });

    testWidgets('视口高度变化（键盘弹出/收起、横竖屏）后仍贴底', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory();
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '长会话', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-long',
      );
      _expectAtBottom(tester, reason: '初始');
      final maxTall = _listController(tester).position.maxScrollExtent;

      // 高度变小：可用高度减少 → maxScrollExtent 增大，必须重新贴底。
      tester.view.physicalSize = const Size(430, 620);
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '视口变矮（键盘弹出）');
      expect(
        _listController(tester).position.maxScrollExtent,
        greaterThan(maxTall),
      );
      _expectMessageVisible(tester, msgs.length - 1, isUser: false);

      // 高度恢复：maxScrollExtent 减小后，pixels 不能停在旧的超大值。
      tester.view.physicalSize = const Size(430, 900);
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '视口恢复（键盘收起）');
      _expectMessageVisible(tester, msgs.length - 1, isUser: false);
    });
  });

  group('流式回复与智能滚动', () {
    testWidgets('v1.8.1：手指上拖 30 / 200 / 1000px 均停在松手位置，绝不弹回底部', (tester) async {
      for (final dragPx in <double>[30, 200, 1000]) {
        final api = _FakeAiApi();
        final msgs = _longHistory(rounds: 10, tag: '（拖动 $dragPx）');
        api.conversations = [];
        await _pumpChat(
          tester,
          api,
          cachedMessages: msgs,
          cachedConversationId: 'c-drag-$dragPx',
        );
        _expectAtBottom(tester, reason: '初始（$dragPx）');

        final listFinder = find.byKey(const ValueKey('ai-chat-message-list'));
        await tester.drag(listFinder, Offset(0, dragPx));
        await tester.pumpAndSettle();
        final ctrl = _listController(tester);
        final released = ctrl.position.pixels;
        expect(released, lessThan(ctrl.position.maxScrollExtent - 1.0),
            reason: '上拖 $dragPx px 后应离开底部');

        // 多帧 + 静止等待：贴底锁循环不得把用户拉回底部。
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pumpAndSettle();
        expect(
          _listController(tester).position.pixels,
          closeTo(released, 0.5),
          reason: '上拖 $dragPx px 后应停在松手位置，绝不反弹',
        );

        // 卸载页面，避免影响下一轮。
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });

    testWidgets('v1.8.1：上拖后发送新消息或点击回到底部都能恢复贴底跟随', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory(rounds: 10, tag: '（恢复）');
      final controller = StreamController<Map<String, dynamic>>();
      api.chatController = controller;
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-resume',
      );
      _expectAtBottom(tester, reason: '初始');

      // 上拖 300px 后新内容到达：不抢滚，只显示「回到底部」浮钮。
      await tester.drag(find.byKey(const ValueKey('ai-chat-message-list')), const Offset(0, 300));
      await tester.pumpAndSettle();
      final afterUp = _listController(tester).position.pixels;
      expect(afterUp, lessThan(_listController(tester).position.maxScrollExtent - 100));

      // 点击浮钮前先通过发送新消息场景验证：发送会恢复跟随并滚到最新一条。
      await tester.enterText(find.byKey(const ValueKey('ai-chat-input')), '继续');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      controller.add({'type': 'meta', 'conversation_id': 'c-resume'});
      controller.add({
        'type': 'delta',
        'content': List.generate(30, (i) => '回复第 ${i + 1} 行').join('\n'),
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '发送新消息后恢复跟随');

      // 再次上拖并模拟流式新内容 → 出现浮钮 → 点击回到底部恢复跟随。
      await tester.drag(find.byKey(const ValueKey('ai-chat-message-list')), const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(_listController(tester).position.pixels,
          lessThan(_listController(tester).position.maxScrollExtent - 150));
      controller.add({'type': 'delta', 'content': '\n${List.generate(20, (i) => '追加 ${i + 1}').join('\n')}'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      final jumpBtn = find.byKey(const ValueKey('ai-jump-bottom'));
      expect(jumpBtn, findsOneWidget);
      await tester.tap(jumpBtn);
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '点击回到底部恢复跟随');

      // 恢复跟随后新内容继续自动贴底。
      controller.add({'type': 'delta', 'content': '\n${List.generate(20, (i) => '继续 ${i + 1}').join('\n')}'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '恢复跟随后新内容');
      controller.add({'type': 'done', 'message_id': 'm-r', 'conversation_id': 'c-resume'});
      await tester.pump();
      await controller.close();
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '流式完成');
    });

    testWidgets('流式长回复：正文增长、阶段条让位、完成后都贴在最新一条', (tester) async {
      final api = _FakeAiApi();
      final controller = StreamController<Map<String, dynamic>>();
      api.chatController = controller;
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      await _pumpChat(tester, api, size: const Size(430, 760));

      await tester.enterText(
        find.byKey(const ValueKey('ai-chat-input')),
        '帮我写一份很长的周报',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(api.chatCalls.single['message'], '帮我写一份很长的周报');
      expect(find.byKey(const ValueKey('ai-stage-bar')), findsOneWidget);

      // 第一批长正文：阶段条让位给正文，内容高度超过一屏。
      final part1 = List.generate(
        70,
        (i) => '第 ${i + 1} 行：本周完成了需求评审、接口联调与回归测试，并跟进修复了阻塞项。',
      ).join('\n');
      controller.add({'type': 'status', 'message': '正在联网搜索实时信息…'});
      controller.add({'type': 'meta', 'conversation_id': 'conv-stream'});
      controller.add({'type': 'delta', 'content': part1});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('ai-stream-cursor')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-stage-bar')), findsNothing);
      _expectAtBottom(tester, reason: '流式第一批正文');
      final maxAfterFirst = _listController(tester).position.maxScrollExtent;
      expect(maxAfterFirst, greaterThan(300));

      // 第二批长正文继续增长：仍贴底。
      final part2 = List.generate(
        40,
        (i) => '追加 ${i + 1}：补充说明与后续计划，请查收。',
      ).join('\n');
      controller.add({'type': 'delta', 'content': '\n$part2'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '流式第二批正文');
      expect(
        _listController(tester).position.maxScrollExtent,
        greaterThan(maxAfterFirst + 100),
      );

      // 完成：流式光标收起、操作行出现，版式变化后仍贴底。
      controller.add({
        'type': 'done',
        'message_id': 'm-stream',
        'conversation_id': 'conv-stream',
        'window_hours': 5,
        'window_used': 0,
        'window_limit': 5000000,
        'followups': ['继续写第 2 部分'],
      });
      await tester.pump();
      await controller.close();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-stream-cursor')), findsNothing);
      _expectAtBottom(tester, reason: '流式完成');
      _expectMessageVisible(tester, 1, isUser: false);
    });

    testWidgets('用户上滑后不被贴底锁抢回；新内容到达只提示不抢滚，点击回到底部恢复跟随', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory();
      final controller = StreamController<Map<String, dynamic>>();
      api.chatController = controller;
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '长会话', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-long',
      );
      _expectAtBottom(tester, reason: '初始');

      // 发送一条新消息，流式返回长回复 → 跟随到底。
      await tester.enterText(
        find.byKey(const ValueKey('ai-chat-input')),
        '继续补充一份详细计划',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      String lines(int start, int count) => List.generate(
        count,
        (i) => '计划第 ${start + i} 条：本周先完成高优先级事项，再复盘预算与待办。',
      ).join('\n');
      controller.add({'type': 'meta', 'conversation_id': 'c-long'});
      controller.add({'type': 'delta', 'content': lines(1, 45)});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '流式回复跟随到底');

      // 用户上滑：放弃跟随。
      final listFinder = find.byKey(const ValueKey('ai-chat-message-list'));
      await tester.drag(listFinder, const Offset(0, 380));
      await tester.pumpAndSettle();
      final ctrl = _listController(tester);
      final afterUp = ctrl.position.pixels;
      expect(afterUp, lessThan(ctrl.position.maxScrollExtent - 150));

      // 多等若干帧：贴底锁循环不得把用户拉回底部。
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(_listController(tester).position.pixels, closeTo(afterUp, 0.5));

      // 新内容到达：不抢滚动（位置不变），只出现「有新内容 · 回到底部」提示。
      controller.add({'type': 'delta', 'content': '\n${lines(46, 20)}'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      final afterDelta = _listController(tester).position;
      expect(afterDelta.pixels, closeTo(afterUp, 0.5));
      expect(afterDelta.maxScrollExtent, greaterThan(afterUp + 100));
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsOneWidget);
      expect(find.text('有新内容 · 回到底部'), findsOneWidget);

      // 回到底部：重新贴底并隐藏提示。
      await tester.tap(find.byKey(const ValueKey('ai-jump-bottom')));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '点击回到底部');
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsNothing);

      // 恢复跟随后，新内容继续自动贴底。
      controller.add({'type': 'delta', 'content': '\n${lines(66, 15)}'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      _expectAtBottom(tester, reason: '恢复跟随后新内容');

      // 完成：版式变化后仍贴底，最后一条助手消息尾部可见。
      controller.add({
        'type': 'done',
        'message_id': 'm-follow',
        'conversation_id': 'c-long',
        'followups': ['再精简成 5 条'],
      });
      await tester.pump();
      await controller.close();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-stream-cursor')), findsNothing);
      _expectAtBottom(tester, reason: '流式完成');
      _expectMessageVisible(tester, msgs.length + 1, isUser: false);
    });
  });

  group('右侧提问定位目录', () {
    testWidgets('用户消息 ≤ 3 条时不显示定位目录入口、不挂载 endDrawer', (tester) async {
      final api = _FakeAiApi();
      final msgs = <Map<String, dynamic>>[];
      for (var i = 0; i < 3; i++) {
        msgs.add({'role': 'user', 'content': '第 ${i + 1} 个提问'});
        msgs.add({'role': 'assistant', 'content': '第 ${i + 1} 个回答'});
      }
      api.conversations = [
        {'conversation_id': 'c-three', 'title': '三条提问', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-three',
      );
      // 标题栏只留模式/新对话/⋯，目录入口不再常驻；短会话时菜单里也不出现。
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      await _openMoreMenu(tester);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      await _closeMoreMenu(tester);
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
      expect(scaffold.endDrawer, isNull);
      expect(find.byKey(const ValueKey('ai-outline-panel')), findsNothing);
    });

    testWidgets('>3 轮显示定位目录：#1 原文标题、点击定位到该条、直达顶部/最新', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory(rounds: 6);
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '长会话', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-long',
      );
      _expectAtBottom(tester, reason: '初始');

      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      await _openOutlineFromMore(tester);

      expect(find.byKey(const ValueKey('ai-outline-panel')), findsOneWidget);
      // 6 条用户提问 → #1..#6，标题为原文精简（截断加省略号）。
      expect(find.byKey(const ValueKey('ai-outline-item-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-outline-item-10')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-outline-item-1')), findsNothing);
      final firstItem = find.byKey(const ValueKey('ai-outline-item-0'));
      expect(
        find.descendant(of: firstItem, matching: find.textContaining('#1 第 1 轮提问')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('ai-outline-top')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-outline-latest')), findsOneWidget);

      // 点击 #1：目录收起，第 0 条用户消息（最早一条）滚到可见位置。
      await tester.tap(firstItem);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-outline-panel')), findsNothing);
      _expectMessageVisible(tester, 0, isUser: true);
      final ctrl = _listController(tester);
      expect(ctrl.position.pixels, lessThan(ctrl.position.maxScrollExtent - 100));

      // 重新打开目录 → 直达最新：回到最底部。
      await _openOutlineFromMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-outline-latest')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-outline-panel')), findsNothing);
      _expectAtBottom(tester, reason: '目录·直达最新');
      _expectMessageVisible(tester, msgs.length - 1, isUser: false);

      // 再打开目录 → 直达顶部：第一条消息可见。
      await _openOutlineFromMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-outline-top')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-outline-panel')), findsNothing);
      _expectMessageVisible(tester, 0, isUser: true);
      expect(_listController(tester).position.pixels, lessThan(100));

      // 定位到中间一轮（#4 → 下标 6），该条用户消息可见。
      await _openOutlineFromMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-outline-item-6')));
      await tester.pumpAndSettle();
      _expectMessageVisible(tester, 6, isUser: true);

      // 点击中间条目后，列表停止跟随：不应被自动拉回底部。
      final afterJump = _listController(tester).position.pixels;
      expect(afterJump, lessThan(_listController(tester).position.maxScrollExtent - 100));
    });

    testWidgets('目录定位后发送新消息：重新跟随并贴底到新的最新一条', (tester) async {
      final api = _FakeAiApi();
      final msgs = _longHistory(rounds: 6);
      api.chatEvents = [
        {'type': 'delta', 'content': List.generate(40, (i) => '新回复第 ${i + 1} 行').join('\n')},
        {'type': 'done', 'message_id': 'm-new', 'conversation_id': 'c-long'},
      ];
      api.conversations = [
        {'conversation_id': 'c-long', 'title': '长会话', 'message_count': msgs.length},
      ];
      await _pumpChat(
        tester,
        api,
        cachedMessages: msgs,
        cachedConversationId: 'c-long',
      );

      // 先通过目录跳回第一条。
      await _openOutlineFromMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-outline-item-0')));
      await tester.pumpAndSettle();
      _expectMessageVisible(tester, 0, isUser: true);

      // 发送新消息：发送动作本身应恢复跟随，回复完成后贴底到新的最后一条。
      await tester.enterText(
        find.byKey(const ValueKey('ai-chat-input')),
        '再补充一个问题',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();

      expect(api.chatCalls.single['message'], '再补充一个问题');
      _expectAtBottom(tester, reason: '发送新消息后');
      // 原 6 轮 = 12 条；新增 user(12) + assistant(13) → 最后一条下标 13。
      _expectMessageVisible(tester, 13, isUser: false);
      // 现在 7 条用户提问，目录条目随之更新（入口仍在「⋯」菜单里）。
      await _openMoreMenu(tester);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsOneWidget);
      await _closeMoreMenu(tester);
    });
  });
}
