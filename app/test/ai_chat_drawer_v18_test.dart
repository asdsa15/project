import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/pages/persona_settings_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/chat_format.dart';
import 'package:lifeos_app/widgets/chat/chat_session_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.8 §2.5D：标准左侧会话抽屉（分组/搜索/新建/管理/底部入口）+ context_report_id 透传。

class _FakeAiApi extends LifeOsApiClient {
  _FakeAiApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  final List<String> openedIds = [];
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
    openedIds.add(id);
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
      'web_search': webSearch,
      'use_personal_data': usePersonalData,
      'context_mode': contextMode,
      'images': images,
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

void _useSurface(WidgetTester tester, {Size size = const Size(430, 1000)}) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<_FakeAiState> _pumpChat(
  WidgetTester tester,
  _FakeAiApi api, {
  Map<String, Object> prefs = const {},
  String? contextReportId,
  Size size = const Size(430, 1000),
}) async {
  _useSurface(tester, size: size);
  SharedPreferences.setMockInitialValues(Map<String, Object>.from(prefs));
  final state = _FakeAiState(api);
  await tester.pumpWidget(
    MaterialApp(
      home: AiChatPage(state: state, contextReportId: contextReportId),
    ),
  );
  await tester.pumpAndSettle();
  return state;
}

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-menu-btn')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-session-drawer')), findsOneWidget);
}

Future<void> _sendText(WidgetTester tester, String text) async {
  await tester.enterText(find.byKey(const ValueKey('ai-chat-input')), text);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
  await tester.pumpAndSettle();
}

Finder _drawerItem(String id) => find.byKey(ValueKey('ai-drawer-item-$id'));

String _iso(DateTime t) => t.toUtc().toIso8601String();

List<Map<String, dynamic>> _rounds(int n, String tag) => [
  for (var i = 0; i < n; i++) ...[
    {'role': 'user', 'content': '第 ${i + 1} 轮$tag提问'},
    {'role': 'assistant', 'content': '第 ${i + 1} 轮$tag回答'},
  ],
];

void main() {
  group('会话分组纯逻辑', () {
    final now = DateTime(2026, 12, 20, 15, 0);

    test('分组标题与分组规则：置顶 / 今天 / 最近 7 天 / 更早', () {
      expect(aiChatSessionGroupTitle(ChatSessionGroup.pinned), '置顶');
      expect(aiChatSessionGroupTitle(ChatSessionGroup.today), '今天');
      expect(aiChatSessionGroupTitle(ChatSessionGroup.week), '最近 7 天');
      expect(aiChatSessionGroupTitle(ChatSessionGroup.earlier), '更早');

      Map<String, dynamic> conv(String id, Object? lastAt) => {
        'conversation_id': id,
        'title': id,
        'last_at': ?lastAt,
      };

      // 置顶优先于一切时间分组（即使很旧）。
      expect(
        aiChatConversationGroup(
          conv('p', _iso(DateTime(2026, 1, 1))),
          pinnedIds: ['p'],
          now: now,
        ),
        ChatSessionGroup.pinned,
      );
      // 今天（同日任意时刻）。
      expect(
        aiChatConversationGroup(conv('a', _iso(DateTime(2026, 12, 20, 0, 5))),
            pinnedIds: const [], now: now),
        ChatSessionGroup.today,
      );
      // 今天 23:59（将来时刻也归今天，避免时区/时钟偏差漏组）。
      expect(
        aiChatConversationGroup(conv('b', _iso(DateTime(2026, 12, 20, 23, 59))),
            pinnedIds: const [], now: now),
        ChatSessionGroup.today,
      );
      // 1 天前 / 6 天前 / 7 天前 → 最近 7 天。
      for (final d in [1, 6, 7]) {
        expect(
          aiChatConversationGroup(
            conv('w$d', _iso(DateTime(2026, 12, 20).subtract(Duration(days: d)))),
            pinnedIds: const [],
            now: now,
          ),
          ChatSessionGroup.week,
          reason: '$d 天前应归入最近 7 天',
        );
      }
      // 8 天前 / 30 天前 → 更早。
      for (final d in [8, 30]) {
        expect(
          aiChatConversationGroup(
            conv('o$d', _iso(DateTime(2026, 12, 20).subtract(Duration(days: d)))),
            pinnedIds: const [],
            now: now,
          ),
          ChatSessionGroup.earlier,
          reason: '$d 天前应归入更早',
        );
      }
      // 兼容其它时间字段名与毫秒时间戳。
      expect(
        aiChatConversationGroup(
          {'conversation_id': 'x', 'updated_at': now.millisecondsSinceEpoch},
          pinnedIds: const [],
          now: now,
        ),
        ChatSessionGroup.today,
      );
      expect(
        aiChatConversationGroup(
          {'conversation_id': 'y', 'last_message_at': _iso(now)},
          pinnedIds: const [],
          now: now,
        ),
        ChatSessionGroup.today,
      );
      // 缺失/非法时间 + 非置顶 → 更早（兜底不丢会话）。
      expect(
        aiChatConversationGroup(conv('n', null), pinnedIds: const [], now: now),
        ChatSessionGroup.earlier,
      );
      expect(
        aiChatConversationGroup(conv('bad', 'not-a-date'),
            pinnedIds: const [], now: now),
        ChatSessionGroup.earlier,
      );
      expect(aiChatConversationLastAt(conv('n', null)), isNull);
    });

    test('分组排序、搜索过滤（标题 / 本地覆盖标题，忽略大小写）与空组省略', () {
      final convs = <Map<String, dynamic>>[
        {
          'conversation_id': 'c-old',
          'title': '去年旅行清单',
          'last_at': _iso(DateTime(2026, 11, 1, 10)),
        },
        {
          'conversation_id': 'c-today',
          'title': 'Today Budget 预算',
          'last_at': _iso(DateTime(2026, 12, 20, 9)),
        },
        {
          'conversation_id': 'c-week',
          'title': '高数复习计划',
          'last_at': _iso(DateTime(2026, 12, 17, 9)),
        },
        {
          'conversation_id': 'c-pin',
          'title': '置顶周报',
          'last_at': _iso(DateTime(2026, 1, 1, 9)),
        },
        {
          'conversation_id': 'c-rename',
          'title': '服务端旧标题',
          'last_at': _iso(DateTime(2026, 12, 20, 8)),
        },
      ];
      final sections = aiChatGroupConversations(
        convs,
        localTitles: const {'c-rename': '自定义标题'},
        pinnedIds: const ['c-pin'],
        now: now,
      );
      expect(
        sections.map((s) => s.group).toList(),
        [
          ChatSessionGroup.pinned,
          ChatSessionGroup.today,
          ChatSessionGroup.week,
          ChatSessionGroup.earlier,
        ],
      );
      expect(sections[0].title, '置顶');
      expect(sections[0].conversations.map((c) => c['conversation_id']), ['c-pin']);
      // 今天：9:00 在 8:00 之前（服务端顺序 / 时间倒序）。
      expect(
        sections[1].conversations.map((c) => c['conversation_id']),
        ['c-today', 'c-rename'],
      );
      expect(sections[2].conversations.single['conversation_id'], 'c-week');
      expect(sections[3].conversations.single['conversation_id'], 'c-old');

      // 搜索：标题不区分大小写；命中后空组省略。
      final byTitle = aiChatGroupConversations(
        convs,
        query: 'today budget',
        localTitles: const {'c-rename': '自定义标题'},
        pinnedIds: const ['c-pin'],
        now: now,
      );
      expect(byTitle.length, 1);
      expect(byTitle.single.group, ChatSessionGroup.today);
      expect(byTitle.single.conversations.single['conversation_id'], 'c-today');

      // 搜索命中本地覆盖标题（而非服务端旧标题）。
      final byLocal = aiChatGroupConversations(
        convs,
        query: '自定义',
        localTitles: const {'c-rename': '自定义标题'},
        pinnedIds: const ['c-pin'],
        now: now,
      );
      expect(byLocal.single.conversations.single['conversation_id'], 'c-rename');
      final byOldTitle = aiChatGroupConversations(
        convs,
        query: '服务端旧标题',
        localTitles: const {'c-rename': '自定义标题'},
        pinnedIds: const ['c-pin'],
        now: now,
      );
      expect(byOldTitle, isEmpty);

      // 无匹配 → 空列表（UI 显示空态）。
      expect(
        aiChatGroupConversations(convs, query: '没有这个会话', now: now),
        isEmpty,
      );
      // 置顶组内保持置顶顺序（靠前的在前）。
      final pinnedOrder = aiChatGroupConversations(
        convs,
        pinnedIds: const ['c-old', 'c-week'],
        now: now,
      );
      expect(pinnedOrder.first.group, ChatSessionGroup.pinned);
      expect(
        pinnedOrder.first.conversations.map((c) => c['conversation_id']),
        ['c-old', 'c-week'],
      );
    });
  });

  group('标准左侧会话抽屉', () {
    testWidgets('分组、搜索过滤、本地标题覆盖、底部入口与跳转', (tester) async {
      final api = _FakeAiApi();
      final now = DateTime.now();
      // 服务端按最近活跃倒序返回会话（组内保持该顺序，置顶靠前）。
      api.conversations = [
        {
          'conversation_id': 'c-today',
          'title': '今天的预算',
          'message_count': 4,
          'last_at': _iso(now),
        },
        {
          'conversation_id': 'c-rename',
          'title': '服务端旧标题',
          'message_count': 1,
          'last_at': _iso(now.subtract(const Duration(days: 1))),
        },
        {
          'conversation_id': 'c-week',
          'title': '高数复习计划',
          'message_count': 2,
          'last_at': _iso(now.subtract(const Duration(days: 3))),
        },
        {
          'conversation_id': 'c-old',
          'title': '去年旅行清单',
          'message_count': 6,
          'last_at': _iso(now.subtract(const Duration(days: 20))),
        },
        {
          'conversation_id': 'c-pin',
          'title': '置顶的周报',
          'message_count': 8,
          'last_at': _iso(now.subtract(const Duration(days: 30))),
        },
      ];
      await _pumpChat(
        tester,
        api,
        prefs: {
          kAiChatPinnedConvsPrefsKey: jsonEncode(['c-pin']),
          kAiChatLocalTitlesPrefsKey: jsonEncode({'c-rename': '自定义标题'}),
          'ai_last_conv_id': 'c-today',
          'ai_last_messages': jsonEncode([
            {'role': 'user', 'content': '今天预算怎么样'},
            {'role': 'assistant', 'content': '还可以，控制在计划内。'},
          ]),
        },
      );

      // 标题行改为当前模式▾（点开模式弹层）；左上角汉堡按钮打开抽屉。
      expect(find.byKey(const ValueKey('ai-mode-title')), findsOneWidget);
      expect(find.text('管家▾'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-menu-btn')), findsOneWidget);
      await _openDrawer(tester);

      // 醒目「+ 新建对话」按钮、搜索框、会话计数。
      expect(find.byKey(const ValueKey('ai-chat-new-session')), findsOneWidget);
      expect(find.text('新建对话'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-search')), findsOneWidget);
      expect(find.text('搜索会话'), findsOneWidget);
      expect(find.text('会话'), findsOneWidget);
      expect(find.text('5 个'), findsOneWidget);

      // 四个分组都在，且按 置顶 → 今天 → 最近 7 天 → 更早 排列。
      expect(find.byKey(const ValueKey('ai-drawer-group-pinned')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-group-today')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-group-week')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-group-earlier')), findsOneWidget);
      expect(find.text('置顶'), findsOneWidget);
      expect(find.text('今天'), findsOneWidget);
      expect(find.text('最近 7 天'), findsOneWidget);
      expect(find.text('更早'), findsOneWidget);
      // 分组按「置顶 / 今天 / 最近 7 天 / 更早」的时间顺序排列（按自然日划分）：
      // c-pin 置顶；c-today 今天；c-rename（昨天）与 c-week（3 天前）同属最近 7 天；
      // c-old（20 天前）属于更早。
      double dy(String id) => tester.getTopLeft(_drawerItem(id)).dy;
      expect(dy('c-pin'), lessThan(dy('c-today')));
      expect(dy('c-today'), lessThan(dy('c-rename')));
      expect(dy('c-rename'), lessThan(dy('c-week')));
      expect(dy('c-week'), lessThan(dy('c-old')));

      // 全部会话都在；本地标题覆盖服务端标题；显示消息数。
      for (final id in ['c-pin', 'c-today', 'c-rename', 'c-week', 'c-old']) {
        expect(_drawerItem(id), findsOneWidget, reason: '会话 $id 应在抽屉中');
      }
      expect(find.text('自定义标题'), findsOneWidget);
      expect(find.text('服务端旧标题'), findsNothing);
      expect(find.textContaining('4 条消息'), findsOneWidget);

      // 底部快捷入口（固定可见）。
      expect(find.byKey(const ValueKey('ai-drawer-persona')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-model-settings')), findsOneWidget);
      expect(find.text('AI 人设与记忆'), findsOneWidget);
      expect(find.text('模型与联网开关'), findsOneWidget);

      // 搜索：按标题过滤，空组省略。
      await tester.enterText(
        find.byKey(const ValueKey('ai-drawer-search')),
        '高数',
      );
      await tester.pumpAndSettle();
      expect(_drawerItem('c-week'), findsOneWidget);
      for (final id in ['c-pin', 'c-today', 'c-rename', 'c-old']) {
        expect(_drawerItem(id), findsNothing, reason: '搜索「高数」不应出现 $id');
      }
      expect(find.byKey(const ValueKey('ai-drawer-group-week')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-group-pinned')), findsNothing);
      expect(find.byKey(const ValueKey('ai-drawer-group-today')), findsNothing);
      expect(find.byKey(const ValueKey('ai-drawer-group-earlier')), findsNothing);

      // 搜索命中本地覆盖标题。
      await tester.enterText(
        find.byKey(const ValueKey('ai-drawer-search')),
        '自定义',
      );
      await tester.pumpAndSettle();
      expect(_drawerItem('c-rename'), findsOneWidget);
      expect(_drawerItem('c-week'), findsNothing);

      // 无结果 → 空态文案。
      await tester.enterText(
        find.byKey(const ValueKey('ai-drawer-search')),
        '没有这个会话',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-drawer-empty')), findsOneWidget);
      expect(find.text('没有找到相关会话'), findsOneWidget);
      for (final id in ['c-pin', 'c-today', 'c-rename', 'c-week', 'c-old']) {
        expect(_drawerItem(id), findsNothing);
      }
      // 底部入口在空态下仍可用。
      expect(find.byKey(const ValueKey('ai-drawer-model-settings')), findsOneWidget);

      // 清空搜索：恢复全部会话。
      await tester.tap(find.byKey(const ValueKey('ai-drawer-search-clear')));
      await tester.pumpAndSettle();
      for (final id in ['c-pin', 'c-today', 'c-rename', 'c-week', 'c-old']) {
        expect(_drawerItem(id), findsOneWidget, reason: '清空搜索后 $id 应恢复');
      }

      // 底部入口「模型与联网开关」→ 关闭抽屉并打开现有对话设置底部弹窗。
      await tester.tap(find.byKey(const ValueKey('ai-drawer-model-settings')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-settings-sheet')), findsOneWidget);
      // 关闭弹窗。
      await tester.tapAt(const Offset(215, 80));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-settings-sheet')), findsNothing);

      // 底部入口「AI 人设与记忆」→ 关闭抽屉并进入 PersonaSettingsPage。
      await _openDrawer(tester);
      await tester.tap(find.byKey(const ValueKey('ai-drawer-persona')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsNothing);
      expect(find.byType(PersonaSettingsPage), findsOneWidget);
    });

    testWidgets('新建对话：关闭抽屉、清空当前消息、清除会话 ID，新消息不带旧会话', (tester) async {
      final api = _FakeAiApi();
      final now = DateTime.now();
      api.conversations = [
        {
          'conversation_id': 'c-today',
          'title': '今天的预算',
          'message_count': 8,
          'last_at': _iso(now),
        },
        {
          'conversation_id': 'c-week',
          'title': '高数复习计划',
          'message_count': 2,
          'last_at': _iso(now.subtract(const Duration(days: 2))),
        },
      ];
      api.conversationsById['c-week'] = _rounds(4, '周');
      api.chatEvents = [
        {'type': 'delta', 'content': '这是新对话里的回答'},
        {'type': 'done', 'message_id': 'm-new', 'conversation_id': 'conv-fresh'},
      ];
      await _pumpChat(
        tester,
        api,
        prefs: {
          'ai_last_conv_id': 'c-today',
          'ai_last_messages': jsonEncode(_rounds(4, '今')),
        },
      );
      // 长会话有目录：入口收在标题栏右侧「⋯」菜单里，不再占标题栏。
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-more-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsOneWidget);
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-more-sheet'))),
      ).pop();
      await tester.pumpAndSettle();

      await _openDrawer(tester);
      await tester.tap(find.byKey(const ValueKey('ai-chat-new-session')));
      await tester.pumpAndSettle();

      // 抽屉已收起；回到空态；目录无内容时在「⋯」菜单里隐藏。
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsNothing);
      expect(find.byKey(const ValueKey('ai-empty-state')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-message-list')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-more-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('ai_last_conv_id'), isNull);
      final cached = jsonDecode(prefs.getString('ai_last_messages')!) as List;
      expect(cached, isEmpty);

      // 新对话里发送第一条消息：不带旧会话 ID。
      await _sendText(tester, '开启一个新话题');
      expect(api.chatCalls.single['message'], '开启一个新话题');
      expect(api.chatCalls.single['conversation_id'], isNull);
      expect(prefs.getString('ai_last_conv_id'), 'conv-fresh');
    });

    testWidgets('长按/菜单：置顶、重命名、删除均复用现有会话管理与存储', (tester) async {
      final api = _FakeAiApi();
      final now = DateTime.now();
      api.conversations = [
        {
          'conversation_id': 'c1',
          'title': '餐饮预算复盘',
          'message_count': 4,
          'last_at': _iso(now.subtract(const Duration(seconds: 5))),
        },
        {
          'conversation_id': 'c2',
          'title': '高数复习计划',
          'message_count': 2,
          'last_at': _iso(now.subtract(const Duration(days: 3))),
        },
        {
          'conversation_id': 'c3',
          'title': '去年旅行清单',
          'message_count': 6,
          'last_at': _iso(now.subtract(const Duration(days: 20))),
        },
      ];
      await _pumpChat(
        tester,
        api,
        prefs: {
          'ai_last_conv_id': 'c1',
          'ai_last_messages': jsonEncode([
            {'role': 'user', 'content': '这个月餐饮超支了吗'},
            {'role': 'assistant', 'content': '略有超支，建议压缩外卖。'},
          ]),
        },
      );
      final prefs = await SharedPreferences.getInstance();
      await _openDrawer(tester);

      // 长按 c2 → 动作面板（重命名 / 置顶 / 删除）。
      await tester.longPress(_drawerItem('c2'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-drawer-action-rename')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-action-pin')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-action-delete')), findsOneWidget);

      // 置顶 c2：进入「置顶」分组并排到最上，本地持久化。
      await tester.tap(find.byKey(const ValueKey('ai-drawer-action-pin')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-drawer-group-pinned')), findsOneWidget);
      expect(jsonDecode(prefs.getString(kAiChatPinnedConvsPrefsKey)!), ['c2']);
      expect(
        tester.getTopLeft(_drawerItem('c2')).dy,
        lessThan(tester.getTopLeft(_drawerItem('c1')).dy),
      );
      // 抽屉仍然打开着，可继续管理。
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsOneWidget);

      // 菜单 → 重命名 c2：弹窗预填当前标题，保存后本地覆盖并立即刷新。
      await tester.tap(find.byKey(const ValueKey('ai-drawer-menu-c2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-drawer-menu-rename')));
      await tester.pumpAndSettle();
      expect(find.text('重命名会话'), findsOneWidget);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('ai-history-rename-field')),
      );
      expect(field.controller?.text, '高数复习计划');
      await tester.enterText(
        find.byKey(const ValueKey('ai-history-rename-field')),
        '高数复习（冲刺版）',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-history-rename-save')));
      await tester.pumpAndSettle();
      expect(find.text('高数复习（冲刺版）'), findsOneWidget);
      expect(
        jsonDecode(prefs.getString(kAiChatLocalTitlesPrefsKey)!),
        {'c2': '高数复习（冲刺版）'},
      );

      // 菜单 → 删除 c3：二次确认后走 DELETE 接口并从抽屉消失。
      await tester.tap(find.byKey(const ValueKey('ai-drawer-menu-c3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-drawer-menu-delete')));
      await tester.pumpAndSettle();
      expect(find.text('删除会话'), findsOneWidget);
      expect(find.textContaining('确定删除「去年旅行清单」吗'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-history-delete-confirm')));
      await tester.pumpAndSettle();
      expect(api.deletedIds, ['c3']);
      expect(_drawerItem('c3'), findsNothing);
      expect(_drawerItem('c2'), findsOneWidget);
      expect(_drawerItem('c1'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-drawer-group-earlier')), findsNothing);
    });

    testWidgets('侧滑关闭抽屉不改变当前会话；打开抽屉时保留输入草稿', (tester) async {
      final api = _FakeAiApi();
      final now = DateTime.now();
      api.conversations = [
        {
          'conversation_id': 'c-today',
          'title': '今天的预算',
          'message_count': 2,
          'last_at': _iso(now),
        },
      ];
      await _pumpChat(
        tester,
        api,
        prefs: {
          'ai_last_conv_id': 'c-today',
          'ai_last_messages': jsonEncode([
            {'role': 'user', 'content': '今天预算怎么样'},
            {'role': 'assistant', 'content': '还可以。'},
          ]),
        },
      );
      await tester.enterText(
        find.byKey(const ValueKey('ai-chat-input')),
        '还没发出去的草稿',
      );
      await tester.pump();
      await _openDrawer(tester);
      // 点击抽屉外遮罩关闭。
      await tester.tapAt(const Offset(420, 500));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-session-drawer')), findsNothing);
      expect(api.openedIds, isEmpty);
      // 草稿仍在，取消发送不会丢。
      final input = tester.widget<TextField>(
        find.byKey(const ValueKey('ai-chat-input')),
      );
      expect(input.controller?.text, '还没发出去的草稿');
    });
  });

  group('context_report_id 透传到 POST /api/ai/chat', () {
    test('真实 LifeOsApiClient：请求体带 context_report_id，缺省/空白时不带该字段', () async {
      final captured = <Map<String, dynamic>>[];
      const sse = 'data: {"type":"delta","content":"ok"}\n\n'
          'data: {"type":"done","message_id":"m1"}\n\n';
      final mock = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/ai/chat');
        captured.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          sse,
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');

      final events = await client
          .streamAiChat(
            transport: mock,
            message: '结合报告分析本月支出',
            contextReportId: ' report-42 ',
          )
          .toList();
      expect(captured.length, 1);
      expect(captured.single['message'], '结合报告分析本月支出');
      expect(captured.single['context_report_id'], 'report-42');
      expect(captured.single['stream'], isTrue);
      expect(events.map((e) => e['type']), ['delta', 'done']);

      // 不传 / 空白：请求体不含该字段，老调用方行为完全不变。
      await client
          .streamAiChat(transport: mock, message: '你好')
          .toList();
      expect(captured.last.containsKey('context_report_id'), isFalse);
      await client
          .streamAiChat(
            transport: mock,
            message: '你好',
            contextReportId: '   ',
          )
          .toList();
      expect(captured.last.containsKey('context_report_id'), isFalse);
    });

    testWidgets('AiChatPage(contextReportId) 发送消息时把报告 ID 交给客户端', (tester) async {
      final api = _FakeAiApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '这是结合报告的回答'},
        {'type': 'done', 'message_id': 'm-report', 'conversation_id': 'conv-r'},
      ];
      await _pumpChat(tester, api, contextReportId: 'report-42');
      await _sendText(tester, '根据报告分析本月支出');

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '根据报告分析本月支出');
      expect(api.chatCalls.single['context_report_id'], 'report-42');
      // 报告上下文不改变既有消息展示。
      expect(find.textContaining('这是结合报告的回答', findRichText: true), findsWidgets);
    });

    testWidgets('未传 contextReportId 的既有调用方：请求不带报告字段', (tester) async {
      final api = _FakeAiApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '普通回答'},
        {'type': 'done', 'message_id': 'm-plain', 'conversation_id': 'conv-p'},
      ];
      await _pumpChat(tester, api);
      await _sendText(tester, '普通提问');

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['conversation_id'], isNull);
      expect(api.chatCalls.single['context_report_id'], isNull);
    });
  });
}
