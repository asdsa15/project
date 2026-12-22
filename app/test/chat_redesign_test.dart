import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/chat_format.dart';
import 'package:lifeos_app/widgets/ai/voice_input_button.dart';
import 'package:lifeos_app/widgets/chat/chat_composer.dart';
import 'package:lifeos_app/widgets/chat/chat_empty_state.dart';
import 'package:lifeos_app/widgets/chat/chat_message_actions.dart';
import 'package:lifeos_app/widgets/markdown_message_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// 测试替身：覆写网络入口，记录调用并按需回放事件流 / 手动推送流式事件。
// ---------------------------------------------------------------------------

class _FakeApi extends LifeOsApiClient {
  _FakeApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  final List<Map<String, dynamic>> planCalls = [];
  final List<String> deleteCalls = [];
  final Map<String, List<Map<String, dynamic>>> conversationsById = {};

  List<Map<String, dynamic>> conversations = [];
  List<Map<String, dynamic>> chatEvents = [];
  final List<Map<String, dynamic>> planEvents = [];

  int quotaHours = 5;
  int quotaUsed = 0;
  int quotaLimit = 5000000;
  bool llmConfigured = true;

  /// 非空时 `streamAiChat` 返回该 controller 的 stream，供流式测试分步推送事件。
  StreamController<Map<String, dynamic>>? chatController;

  @override
  Future<Map<String, dynamic>> listAiConversations() async => {
    'conversations': conversations
        .map((e) => Map<String, dynamic>.from(e))
        .toList(),
    'quota': {
      'window_hours': quotaHours,
      'window_used': quotaUsed,
      'window_limit': quotaLimit,
    },
    'llm_configured': llmConfigured,
  };

  @override
  Future<List<Map<String, dynamic>>> getAiConversation(String id) async =>
      conversationsById[id] ?? <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>> deleteAiConversation(String id) async {
    deleteCalls.add(id);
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

  @override
  Stream<Map<String, dynamic>> streamAiPlan({
    required http.Client transport,
    required String goal,
    String scene = 'auto',
    String? conversationId,
  }) {
    planCalls.add({
      'goal': goal,
      'scene': scene,
      'conversation_id': conversationId,
    });
    return Stream<Map<String, dynamic>>.fromIterable(planEvents);
  }
}

class _FakeAppState extends AppState {
  _FakeAppState(this._api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
  }

  final _FakeApi _api;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncAll() async {}
}

void _useSurface(WidgetTester tester, {Size? size}) {
  tester.view.devicePixelRatio = 1.0;
  if (size != null) {
    tester.view.physicalSize = size;
  } else {
    // 与既有 ai_assistant_test 一致：高画布让消息与输入区同时可见。
    tester.view.physicalSize = const Size(900, 1800);
  }
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<_FakeAppState> _pumpChat(
  WidgetTester tester,
  _FakeApi api, {
  List<Map<String, dynamic>>? messages,
  String? conversationId,
  Size? size,
  bool settle = true,
}) async {
  _useSurface(tester, size: size);
  final initial = <String, Object>{};
  if (messages != null) {
    initial['ai_last_messages'] = jsonEncode(messages);
  }
  if (conversationId != null) {
    initial['ai_last_conv_id'] = conversationId;
  }
  SharedPreferences.setMockInitialValues(initial);
  final state = _FakeAppState(api);
  await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
  }
  return state;
}

Finder _fieldFinder() => find.byKey(const ValueKey('ai-chat-input'));

/// 常态输入区只保留一行工具：对话设置收进标题栏右侧「⋯」菜单。
Future<void> _openChatSettings(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('ai-chat-chat-settings')));
  await tester.pumpAndSettle();
}

/// 左上统一历史/切换：抽屉里的「全部历史会话」打开历史面板。
Future<void> _openHistorySheet(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-menu-btn')));
  await tester.pumpAndSettle();
  final entry = find.byKey(const ValueKey('ai-open-history-sheet'));
  await tester.ensureVisible(entry);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

TextField _inputField(WidgetTester tester) =>
    tester.widget<TextField>(_fieldFinder());

/// 捕获 Clipboard.setData 的平台调用。
List<String> _captureClipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments;
        if (args is Map) copied.add((args['text'] ?? '').toString());
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return copied;
}

/// 让 SnackBar 自动消失（避免遮挡底部输入区）。
Future<void> _dismissSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  // =========================================================================
  // 1. 纯逻辑：额度 / 阶段 / 追问 / 历史排序 / 反馈键
  // =========================================================================

  group('chat_format 纯逻辑', () {
    test('额度提示仅在 >80% 时出现，边界 80% 不提示', () {
      expect(aiQuotaShouldWarn(80, 100), isFalse);
      expect(aiQuotaShouldWarn(81, 100), isTrue);
      expect(aiQuotaShouldWarn(0, 100), isFalse);
      expect(aiQuotaShouldWarn(10, 0), isFalse);
      expect(aiQuotaShouldWarn(10, -5), isFalse);
      expect(aiQuotaShouldWarn(50, 100, threshold: 0.4), isTrue);
      expect(kAiQuotaWarnRatio, 0.8);

      expect(aiQuotaRatio(25, 100), 0.25);
      expect(aiQuotaRatio(150, 100), 1.0);
      expect(aiQuotaRatio(1, 0), 0);
      expect(aiQuotaRatio(-3, 100), 0);

      expect(aiQuotaWarningText(85, 100, 5), '近5小时额度已用 85%');
      // 80.x% 触发提醒时至少显示 81%，不出现“已用 80%”的歧义。
      expect(aiQuotaWarningText(804, 1000, 5), '近5小时额度已用 81%');
      expect(aiQuotaWarningText(150, 100, 24), '近24小时额度已用 100%');

      expect(aiFormatTokens(9999), '9999');
      expect(aiFormatTokens(10000), '1万');
      expect(aiFormatTokens(12500), '1.3万');
      expect(aiFormatTokens(5000000), '500万');
    });

    test('阶段状态归类与文案', () {
      expect(aiChatPhaseFromStatus('正在联网搜索实时信息…'), ChatPhase.searching);
      expect(aiChatPhaseFromStatus('正在搜索资料'), ChatPhase.searching);
      expect(aiChatPhaseFromStatus('正在读取你的账本…'), ChatPhase.reading);
      expect(aiChatPhaseFromStatus('正在结合你的生活数据规划…'), ChatPhase.planning);
      expect(aiChatPhaseFromStatus('正在生成回复…'), ChatPhase.generating);
      expect(aiChatPhaseFromStatus('正在思考…'), ChatPhase.thinking);
      expect(aiChatPhaseFromStatus(null), ChatPhase.thinking);
      expect(aiChatPhaseFromStatus('   '), ChatPhase.thinking);
      expect(aiChatPhaseFromStatus('嗯……'), ChatPhase.thinking);

      for (final p in ChatPhase.values) {
        expect(aiChatPhaseLabel(p), isNotEmpty);
      }
      expect(aiChatPhaseLabel(ChatPhase.searching), '正在联网搜索…');
      expect(aiChatPhaseLabel(ChatPhase.reading), '正在读取你的账本…');
    });

    test('追问建议：剥离回复末尾建议段，优先并合并服务端结构化 followups', () {
      const reply = '本月一共支出 1,280 元，餐饮占 52%。\n\n你可以继续问：\n- 哪一类花得最多？\n- 预算还剩多少？\n';
      final split = aiChatSplitFollowups(reply);
      expect(split.visible, '本月一共支出 1,280 元，餐饮占 52%。');
      expect(split.followups, ['哪一类花得最多？', '预算还剩多少？']);

      // 普通正文里的列表不会被误当作追问段剥离。
      const normal = '本月支出：\n- 餐饮 650 元\n- 交通 200 元\n1. 先控制外卖\n2. 再做预算';
      final plain = aiChatSplitFollowups(normal);
      expect(plain.visible, normal);
      expect(plain.followups, isEmpty);

      // 服务端结构化字段：支持字符串与对象，去重并截断到 4 条。
      final server = aiChatSplitFollowups(
        '正文内容',
        serverFollowups: [
          '看看餐饮明细',
          {'text': '预算还剩多少？'},
          {'question': '对比上月呢？'},
          {'prompt': '生成省钱计划'},
          '第五条应被截断',
          '',
        ],
      );
      expect(server.visible, '正文内容');
      expect(server.followups, ['看看餐饮明细', '预算还剩多少？', '对比上月呢？', '生成省钱计划']);

      // 服务端字段与正文建议合并，重复项只保留一次。
      final merged = aiChatSplitFollowups(
        '正文\n\n**猜你想问**\n1. 问题A\n2. 问题B',
        serverFollowups: ['问题B', '问题C'],
      );
      expect(merged.visible, '正文');
      expect(merged.followups, ['问题B', '问题C', '问题A']);
    });

    test('历史会话：本地标题覆盖、搜索过滤、置顶优先排序', () {
      final list = [
        {'conversation_id': 'c1', 'title': '餐饮预算复盘', 'message_count': 4},
        {'conversation_id': 'c2', 'title': '高数复习计划', 'message_count': 2},
        {'conversation_id': 'c3', 'title': '', 'message_count': 1},
      ];
      expect(aiChatConversationTitle(list[0]), '餐饮预算复盘');
      expect(aiChatConversationTitle(list[2]), '新对话');
      expect(
        aiChatConversationTitle(list[0], {'c1': '  我的新标题  '}),
        '我的新标题',
      );

      // 无置顶：保持服务端顺序。
      final plain = aiChatSortAndFilterConversations(list);
      expect(plain.map(aiChatConversationId), ['c1', 'c2', 'c3']);

      // 置顶按 pinnedIds 顺序排在前面，其余保持原顺序。
      final pinned = aiChatSortAndFilterConversations(
        list,
        pinnedIds: ['c3', 'c1'],
      );
      expect(pinned.map(aiChatConversationId), ['c3', 'c1', 'c2']);

      // 标题搜索不区分大小写，并命中本地重命名后的标题。
      expect(
        aiChatSortAndFilterConversations(list, query: '预算')
            .map(aiChatConversationId),
        ['c1'],
      );
      expect(
        aiChatSortAndFilterConversations(
          list,
          query: '我的新标题',
          localTitles: {'c1': '我的新标题'},
        ).map(aiChatConversationId),
        ['c1'],
      );
      expect(aiChatSortAndFilterConversations(list, query: '不存在'), isEmpty);

      // 置顶 + 搜索同时生效。
      expect(
        aiChatSortAndFilterConversations(
          list,
          query: '计划',
          pinnedIds: ['c2'],
          localTitles: {'c2': '高数复习计划（冲刺）'},
        ).map(aiChatConversationId),
        ['c2'],
      );
    });

    test('反馈键与本地反馈归一化', () {
      expect(
        aiChatFeedbackKey(
          conversationId: 'conv-1',
          message: {'id': 'm-9', 'content': 'abc'},
          index: 3,
        ),
        'conv-1|id:m-9',
      );
      final localKey = aiChatFeedbackKey(
        conversationId: null,
        message: {'role': 'assistant', 'content': 'abc'},
        index: 2,
      );
      expect(localKey.startsWith('local|i:2|'), isTrue);
      // 同一内容/下标产生稳定键。
      expect(
        localKey,
        aiChatFeedbackKey(
          conversationId: '',
          message: {'role': 'assistant', 'content': 'abc'},
          index: 2,
        ),
      );
      expect(
        localKey,
        isNot(aiChatFeedbackKey(
          conversationId: null,
          message: {'role': 'assistant', 'content': 'abc'},
          index: 3,
        )),
      );

      final normalized = aiChatNormalizeFeedback({
        'a': 'up',
        'b': 'down',
        'c': 'sideways',
        'd': null,
        5: 'up',
      });
      expect(normalized, {'a': 'up', 'b': 'down', '5': 'up'});
      expect(aiChatNormalizeFeedback(null), isEmpty);
      expect(aiChatNormalizeFeedback('oops'), isEmpty);
    });
  });

  // =========================================================================
  // 2. 文档流 + Markdown 代码块 / 表格
  // =========================================================================

  group('文档流与 Markdown', () {
    testWidgets('AI 回复无气泡文档流；用户为右对齐小气泡', (tester) async {
      final api = _FakeApi();
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '你好，帮我看看这周的安排'},
          {
            'role': 'assistant',
            'id': 'm-1',
            'content':
                '这周有 **3 件事** 要优先处理：\n\n- 周一：交高数作业\n- 周三：小组汇报\n\n| 日期 | 事项 |\n| --- | --- |\n| 周一 | 高数作业 |\n| 周三 | 小组汇报 |',
          },
        ],
      );

      expect(find.byType(MarkdownMessageView), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-message-1')), findsOneWidget);
      final cs = Theme.of(tester.element(find.byType(MarkdownMessageView))).colorScheme;

      // 用户：右对齐、主色小气泡。
      final userText = find.text('你好，帮我看看这周的安排');
      expect(userText, findsOneWidget);
      final userAncestors = find.ancestor(of: userText, matching: find.byType(Align));
      final alignments = tester
          .widgetList<Align>(userAncestors)
          .map((a) => a.alignment)
          .toList();
      expect(alignments.contains(Alignment.centerRight), isTrue);
      final userContainers = tester.widgetList<Container>(
        find.ancestor(of: userText, matching: find.byType(Container)),
      );
      final bubble = userContainers.firstWhere(
        (c) =>
            c.decoration is BoxDecoration &&
            (c.decoration as BoxDecoration).color == cs.primary,
      );
      expect(bubble.constraints?.maxWidth ?? 9999, lessThan(900 * 0.85));

      // AI：头像 + Expanded 文档列，没有主色气泡包裹整条回复。
      final aiSubtree = find.byKey(const ValueKey('ai-message-1'));
      final row = tester.widget<Row>(
        find
            .descendant(of: aiSubtree, matching: find.byType(Row))
            .first,
      );
      expect(row.children.length, 3);
      expect(row.children[0], isA<Container>());
      expect(row.children[1], isA<SizedBox>());
      expect(row.children[2], isA<Expanded>());
      final aiContainers = tester.widgetList<Container>(
        find.descendant(of: aiSubtree, matching: find.byType(Container)),
      );
      final hasPrimaryBubble = aiContainers.any(
        (c) =>
            c.decoration is BoxDecoration &&
            (c.decoration as BoxDecoration).color == cs.primary,
      );
      expect(hasPrimaryBubble, isFalse);

      // Markdown 富文本正常渲染；末尾有操作行（复制/重新生成/引用/赞/踩）。
      expect(find.textContaining('要优先处理', findRichText: true), findsWidgets);
      expect(find.textContaining('周一：交高数作业', findRichText: true), findsWidgets);
      expect(find.byKey(const ValueKey('ai-msg-copy-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-regenerate-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-quote-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-like-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-dislike-1')), findsOneWidget);
      expect(find.byTooltip('复制'), findsWidgets);
      expect(find.byTooltip('重新生成'), findsOneWidget);
      expect(find.byTooltip('引用到输入框'), findsOneWidget);
    });

    testWidgets('fenced code block：语言标签、复制按钮、横向滚动、无语言回退纯文本', (tester) async {
      final copied = _captureClipboard(tester);
      final api = _FakeApi();
      const code = 'final answer = 42;\nprint(answer); // 一段很长的代码注释：用来确认代码区可以横向滚动而不换行';
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '给我一段 Dart 代码'},
          {
            'role': 'assistant',
            'id': 'm-1',
            'content': '```dart\n$code\n```\n\n```\nplain text block\n```',
          },
        ],
      );

      final codeBlock = find.byKey(const ValueKey('md-code-block-0'));
      expect(codeBlock, findsOneWidget);
      expect(
        find.descendant(of: codeBlock, matching: find.text('dart')),
        findsOneWidget,
      );
      // 代码不自动换行，放在横向滚动容器中。
      final horizontal = find.descendant(
        of: codeBlock,
        matching: find.byWidgetPredicate(
          (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
        ),
      );
      expect(horizontal, findsOneWidget);
      final codeText = tester.widget<Text>(
        find.descendant(of: horizontal, matching: find.byType(Text)),
      );
      expect(codeText.softWrap, isFalse);
      expect(codeText.data, code);

      // 没有语言标注的代码块回退为「纯文本」。
      final plainBlock = find.byKey(const ValueKey('md-code-block-1'));
      expect(plainBlock, findsOneWidget);
      expect(
        find.descendant(of: plainBlock, matching: find.text('纯文本')),
        findsOneWidget,
      );

      // 复制按钮写入剪贴板（精确写入代码正文）并提示。
      final copyButton = find.byKey(const ValueKey('md-copy-code-0'));
      expect(copyButton, findsOneWidget);
      await tester.tap(copyButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(copied, [code]);
      expect(find.text('已复制代码'), findsOneWidget);
      await _dismissSnackBars(tester);
    });

    testWidgets('链接可点击（启动失败复制兜底）、图片渲染与占位、嵌套列表、任务列表、引用与表格', (tester) async {
      final copied = _captureClipboard(tester);
      final api = _FakeApi();
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '看看富文本'},
          {
            'role': 'assistant',
            'id': 'm-1',
            'content': '参考 [LifeOS 官网](https://lifeos.example/docs) 获取完整说明。\n\n'
                '![示意图](data:image/png;base64,$pngBase64)\n\n'
                '![坏图](/no/such/file.png)\n\n'
                '- 一级条目\n'
                '  - 二级条目\n'
                '    - 三级条目\n'
                '- [ ] 未完成\n'
                '- [x] 已完成\n\n'
                '> 引用要点\n\n'
                '| 列A | 列B |\n'
                '| --- | --- |\n'
                '| 1 | 2 |',
          },
        ],
      );

      // 1) 链接：测试环境没有 url_launcher 插件 → launchUrl 失败 → 兜底复制 URL 到剪贴板。
      expect(find.textRange.ofSubstring('LifeOS 官网'), findsOneWidget);
      await tester.tapOnText(find.textRange.ofSubstring('LifeOS 官网'));
      // 测试宿主没有 url_launcher 实现：等待 600ms 兜底超时后复制 URL。
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(copied, contains('https://lifeos.example/docs'));

      // 2) 图片：data:image 走内存图，坏路径走本地文件失败占位（不抛异常）。
      final md = find.byType(MarkdownMessageView);
      final images = tester
          .widgetList<Image>(find.descendant(of: md, matching: find.byType(Image)))
          .toList();
      expect(images.length, 2);
      expect(images.where((im) => im.image is MemoryImage).length, 1);
      expect(images.where((im) => im.image is FileImage).length, 1);
      // Image.file 读盘失败是真实 I/O，需要在 runAsync 里等它回报错误。
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pumpAndSettle();
      expect(find.text('坏图'), findsOneWidget);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);

      // 3) 嵌套列表：每层多缩进 18px（顶层 4 / 二级 22 / 三级 40）。
      bool hasIndent(String text, double left) {
        final f = find.text(text, findRichText: true);
        expect(f, findsOneWidget);
        return tester
            .widgetList<Padding>(find.ancestor(of: f, matching: find.byType(Padding)))
            .any((p) => p.padding == EdgeInsets.only(top: 2, bottom: 2, left: left));
      }

      expect(hasIndent('一级条目', 4), isTrue);
      expect(hasIndent('二级条目', 22), isTrue);
      expect(hasIndent('三级条目', 40), isTrue);

      // 4) 任务列表：未完成/已完成使用不同前缀。
      expect(find.text('☐', findRichText: true), findsOneWidget);
      expect(find.text('☑', findRichText: true), findsOneWidget);
      expect(find.text('未完成', findRichText: true), findsOneWidget);
      expect(find.text('已完成', findRichText: true), findsOneWidget);

      // 5) 引用块：主色淡底 + 左侧主色竖线。
      final cs = Theme.of(tester.element(md)).colorScheme;
      final quoteCandidates = tester
          .widgetList<Container>(
            find.ancestor(
              of: find.text('引用要点', findRichText: true),
              matching: find.byType(Container),
            ),
          )
          .where((c) {
        final d = c.decoration;
        return d is BoxDecoration &&
            d.color == cs.primary.withValues(alpha: 0.05) &&
            d.border is Border &&
            (d.border as Border).left.color == cs.primary.withValues(alpha: 0.55);
      });
      expect(quoteCandidates.length, 1);

      // 6) 表格：保留横向可滚动表格渲染。
      expect(find.text('列A', findRichText: true), findsOneWidget);
      expect(find.text('列B', findRichText: true), findsOneWidget);
      expect(find.text('1', findRichText: true), findsWidgets);
      expect(
        find.descendant(
          of: md,
          matching: find.byWidgetPredicate(
            (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
          ),
        ),
        findsOneWidget,
      );
    });
  });

  // =========================================================================
  // 3. 空态能力卡 / 示例 prompt / 场景 chips / placeholder
  // =========================================================================

  group('空态与输入区', () {
    testWidgets('空态示例只填入草稿 + 单行输入工具 + 更多菜单；场景不自动发送', (tester) async {
      final api = _FakeApi();
      api.chatEvents = [
        {'type': 'meta', 'conversation_id': 'conv-new'},
        {'type': 'delta', 'content': '好的，先挑三件最重要的事。'},
        {
          'type': 'done',
          'message_id': 'm-1',
          'conversation_id': 'conv-new',
          'window_hours': 5,
          'window_used': 100,
          'window_limit': 5000000,
        },
      ];
      await _pumpChat(tester, api);

      // 空态：问候 + 少量可编辑示例 + AI 规划（不再是四组能力卡）。
      expect(find.byKey(const ValueKey('ai-empty-state')), findsOneWidget);
      expect(find.textContaining('小账'), findsOneWidget);
      expect(find.text('试试这些'), findsOneWidget);
      expect(kChatEmptyPrompts.length, 4);
      for (var i = 0; i < kChatEmptyPrompts.length; i++) {
        expect(find.byKey(ValueKey('ai-empty-prompt-$i')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('ai-plan-week')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-plan-budget')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-plan-meal')), findsOneWidget);
      // 常驻模型开关已移出主界面，空态不显示额度条（0/5000000）。
      expect(find.text('联网搜索'), findsNothing);
      expect(find.text('个人数据感知'), findsNothing);
      expect(find.byKey(const ValueKey('ai-quota-warning')), findsNothing);
      // 进入会话前不常驻场景条；场景模板在「＋」面板里。
      expect(find.byKey(const ValueKey('ai-scene-chips')), findsNothing);

      // 常态一行输入工具：＋ 输入消息… 语音 发送；标题栏 模式▾ / 新对话 / ⋯。
      expect(_inputField(tester).decoration?.hintText, '输入消息…');
      expect(find.byKey(const ValueKey('ai-chat-attach')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-voice')), findsOneWidget);
      expect(find.byType(VoiceInputButton), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-mode-title')), findsOneWidget);
      expect(find.text('管家▾'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-new')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-more-btn')), findsOneWidget);
      // 旧的常驻按钮全部收进左上抽屉/更多菜单。
      expect(find.byKey(const ValueKey('ai-chat-history')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-chat-settings')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-refresh')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      const sttChannel = MethodChannel('plugin.csdcorp.com/speech_to_text');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(sttChannel, (call) async {
        throw MissingPluginException('No implementation found for method ${call.method}');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(sttChannel, null));
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('当前平台暂不支持语音输入，请直接打字输入'), findsOneWidget);
      await _dismissSnackBars(tester);

      // 点击空态示例：只填入草稿并聚焦，绝不自动发送。
      final chip = find.byKey(const ValueKey('ai-empty-prompt-2'));
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(api.chatCalls, isEmpty);
      expect(_inputField(tester).controller!.text, kChatEmptyPrompts[2].text);
      expect(_inputField(tester).focusNode?.hasFocus, isTrue);
      expect(find.byKey(const ValueKey('ai-empty-state')), findsOneWidget);

      // 只有点发送才发请求。
      final send = tester.widget<IconButton>(
        find.byKey(const ValueKey('ai-chat-send')),
      );
      expect(send.onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '帮我排一下今天的待办');
      expect(api.chatCalls.single['web_search'], isTrue);
      expect(api.chatCalls.single['use_personal_data'], isTrue);
      expect(api.chatCalls.single['images'], isNull);

      // 进入对话：空态消失，用户消息为右对齐气泡，AI 以文档流出现。
      expect(find.byKey(const ValueKey('ai-empty-state')), findsNothing);
      expect(find.text('帮我排一下今天的待办'), findsOneWidget);
      expect(find.textContaining('先挑三件最重要的事', findRichText: true), findsWidgets);
      expect(find.byType(MarkdownMessageView), findsOneWidget);
      // 进入对话后移除常驻场景条，输入区回到一行工具。
      expect(find.byKey(const ValueKey('ai-scene-chips')), findsNothing);
      expect(_inputField(tester).controller!.text, isEmpty);

      // 更多菜单：短会话没有目录（无内容隐藏），保留对话设置/手动刷新。
      await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-more-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-outline-btn')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-chat-settings')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-refresh')), findsOneWidget);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      // 已有文字时点场景：不自动发送、不直接覆盖，先让用户选择处理方式。
      await tester.enterText(_fieldFinder(), '先帮我记一下今天的账');
      await tester.pump();
      // 场景收在「＋」面板里（更多菜单不再承载场景）。
      await tester.tap(find.byKey(const ValueKey('ai-chat-attach')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-plus-panel')), findsOneWidget);
      final sceneChip0 = find.byKey(const ValueKey('ai-scene-chip-0'));
      await tester.ensureVisible(sceneChip0);
      await tester.pumpAndSettle();
      await tester.tap(sceneChip0);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-scene-conflict-dialog')), findsOneWidget);
      expect(api.chatCalls.length, 1);
      // 取消：保留原文与选区，不发送。
      await tester.tap(find.byKey(const ValueKey('ai-scene-cancel')));
      await tester.pumpAndSettle();
      final ctrl = _inputField(tester).controller!;
      expect(ctrl.text, '先帮我记一下今天的账');
      expect(ctrl.selection.isCollapsed, isTrue);
      expect(ctrl.selection.baseOffset, ctrl.text.length);
      expect(api.chatCalls.length, 1);

      // 再次选择场景并「替换」：只替换草稿，仍不发送。
      await tester.tap(find.byKey(const ValueKey('ai-chat-attach')));
      await tester.pumpAndSettle();
      final sceneChip0Again = find.byKey(const ValueKey('ai-scene-chip-0'));
      await tester.ensureVisible(sceneChip0Again);
      await tester.pumpAndSettle();
      await tester.tap(sceneChip0Again);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-scene-replace')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 1);
      expect(_inputField(tester).controller!.text, kChatSceneChips[0].prompt);
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 2);
      expect(api.chatCalls[1]['message'], kChatSceneChips[0].prompt);
      expect(api.chatCalls[1]['conversation_id'], 'conv-new');
      expect(_inputField(tester).controller!.text, isEmpty);
    });

    testWidgets('输入框可多行输入；空内容不可发送，输入后发送按钮可用', (tester) async {
      final api = _FakeApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-new'},
      ];
      await _pumpChat(tester, api);
      final field = _inputField(tester);
      expect(field.minLines, 1);
      expect(field.maxLines, 5);
      expect(field.keyboardType, TextInputType.multiline);

      // 初始：发送按钮禁用（无内容）。
      var send = tester.widget<IconButton>(
        find.byKey(const ValueKey('ai-chat-send')),
      );
      expect(send.onPressed, isNull);
      // 空白内容即便有按钮也不可发送。
      await tester.enterText(_fieldFinder(), '   ');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      expect(api.chatCalls, isEmpty);

      await tester.enterText(_fieldFinder(), '第一行\n第二行');
      await tester.pump();
      send = tester.widget<IconButton>(
        find.byKey(const ValueKey('ai-chat-send')),
      );
      expect(send.onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.single['message'], '第一行\n第二行');
      expect(_inputField(tester).controller!.text, isEmpty);
    });
  });

  // =========================================================================
  // 4. 额度条：仅 >80% 出现
  // =========================================================================

  group('额度条', () {
    testWidgets('已用 80% 不提示；超过 80% 才显示克制提醒', (tester) async {
      final api = _FakeApi();
      api.quotaUsed = 800;
      api.quotaLimit = 1000;
      await _pumpChat(tester, api);
      expect(find.byKey(const ValueKey('ai-quota-warning')), findsNothing);
      expect(find.textContaining('额度已用'), findsNothing);

      api.quotaUsed = 850;
      api.quotaLimit = 1000;
      // 重新进入页面（新 State 才会重新拉取额度）。
      await tester.pumpWidget(
        MaterialApp(
          home: KeyedSubtree(
            key: UniqueKey(),
            child: AiChatPage(state: _FakeAppState(api)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-quota-warning')), findsOneWidget);
      expect(find.textContaining('近5小时额度已用 85%'), findsOneWidget);
      expect(find.textContaining('850 / 1000 tokens'), findsOneWidget);
      // 旧版常驻额度文案不再出现。
      expect(find.textContaining('近5小时额度：'), findsNothing);
    });
  });

  // =========================================================================
  // 5. 消息操作：复制 / 引用到输入 / 赞踩 / 重新生成
  // =========================================================================

  group('消息操作', () {
    testWidgets('复制、引用、赞/踩本地持久化与取消、重新生成走既有 stream', (tester) async {
      final copied = _captureClipboard(tester);
      final api = _FakeApi();
      api.chatEvents = [
        {'type': 'meta', 'conversation_id': 'conv-1'},
        {'type': 'delta', 'content': '这是重新生成后的回复。'},
        {'type': 'done', 'message_id': 'm-regen', 'conversation_id': 'conv-1'},
      ];
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '本月花了多少？'},
          {'role': 'assistant', 'id': 'm-1', 'content': '本月共支出 1,280 元。'},
        ],
      );

      // 1) 复制消息正文。
      await tester.tap(find.byKey(const ValueKey('ai-msg-copy-1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(copied, ['本月共支出 1,280 元。']);
      expect(find.text('已复制消息内容'), findsOneWidget);
      await _dismissSnackBars(tester);

      // 2) 引用到输入框：以 Markdown 引用块填入。
      await tester.tap(find.byKey(const ValueKey('ai-msg-quote-1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        _inputField(tester).controller!.text,
        '> 本月共支出 1,280 元。\n\n',
      );
      expect(find.text('已引用到输入框'), findsOneWidget);
      await _dismissSnackBars(tester);
      // 清空输入，避免影响后续重新生成。
      await tester.enterText(_fieldFinder(), '');
      await tester.pump();

      // 3) 赞 / 踩：本地记录，同键再点取消。
      final prefs = await SharedPreferences.getInstance();
      await tester.tap(find.byKey(const ValueKey('ai-msg-like-1')));
      await tester.pumpAndSettle();
      expect(jsonDecode(prefs.getString(kAiChatFeedbackPrefsKey)!),
          {'conv-1|id:m-1': 'up'});
      final actions = tester.widget<ChatMessageActions>(
        find.byType(ChatMessageActions),
      );
      expect(actions.feedback, 'up');

      // 改点踩：覆盖为 down。
      await tester.tap(find.byKey(const ValueKey('ai-msg-dislike-1')));
      await tester.pumpAndSettle();
      expect(jsonDecode(prefs.getString(kAiChatFeedbackPrefsKey)!),
          {'conv-1|id:m-1': 'down'});
      // 再点踩：取消。
      await tester.tap(find.byKey(const ValueKey('ai-msg-dislike-1')));
      await tester.pumpAndSettle();
      expect(jsonDecode(prefs.getString(kAiChatFeedbackPrefsKey)!), isEmpty);

      // 4) 重新生成：取上一条用户原文走现有 streamAiChat。
      await tester.tap(find.byKey(const ValueKey('ai-msg-regenerate-1')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '本月花了多少？');
      expect(api.chatCalls.single['conversation_id'], 'conv-1');
      expect(find.textContaining('这是重新生成后的回复', findRichText: true), findsWidgets);
      // 新回复追加在末尾：user(2) + assistant(3)。
      expect(find.byKey(const ValueKey('ai-msg-copy-3')), findsOneWidget);
    });

    testWidgets('follow-ups：从回复末尾建议段提取并发送；服务端结构化 followups 同样生效', (tester) async {
      final api = _FakeApi();
      api.chatEvents = [
        {'type': 'meta', 'conversation_id': 'conv-f'},
        {'type': 'delta', 'content': '餐饮最多，共 650 元。'},
        {
          'type': 'done',
          'message_id': 'm-2',
          'conversation_id': 'conv-f',
          'followups': ['按周拆分看看', '和上个月对比'],
        },
      ];
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-f',
        messages: [
          {'role': 'user', 'content': '本月花了多少？'},
          {
            'role': 'assistant',
            'id': 'm-1',
            'content': '本月共支出 1,280 元。\n\n你可以继续问：\n- 哪一类花得最多？\n- 预算还剩多少？',
          },
        ],
      );

      // 末尾建议段被提取成 chips，不在正文里重复显示标题。
      expect(find.textContaining('你可以继续问'), findsNothing);
      expect(find.textContaining('本月共支出 1,280 元', findRichText: true), findsWidgets);
      expect(find.byKey(const ValueKey('ai-followup-1-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-followup-1-1')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-followup-1-0')),
          matching: find.text('哪一类花得最多？'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-followup-1-1')),
          matching: find.text('预算还剩多少？'),
        ),
        findsOneWidget,
      );

      // 点击追问 chip 直接发送。
      await tester.tap(find.byKey(const ValueKey('ai-followup-1-0')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '哪一类花得最多？');
      expect(api.chatCalls.single['conversation_id'], 'conv-f');

      // 完成后：末尾新回复 index=3，服务端 followups 成为新的 chips。
      expect(find.byKey(const ValueKey('ai-followup-3-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-followup-3-1')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-followup-3-0')),
          matching: find.text('按周拆分看看'),
        ),
        findsOneWidget,
      );
    });
  });

  // =========================================================================
  // 6. 对话设置面板 / 附件 / 额度开关移出主界面
  // =========================================================================

  group('对话设置面板', () {
    testWidgets('联网搜索/个人数据偏好移入菜单并立即影响下一次请求', (tester) async {
      final api = _FakeApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-s'},
      ];
      await _pumpChat(tester, api);

      await _openChatSettings(tester);
      expect(find.byKey(const ValueKey('ai-chat-settings-sheet')), findsOneWidget);
      expect(find.text('联网搜索'), findsOneWidget);
      expect(find.text('个人数据感知'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-settings')), findsOneWidget);

      // 关闭联网搜索与个人数据感知。
      await tester.tap(find.byKey(const ValueKey('ai-pref-web-search')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-pref-personal-data')));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kAiChatWebSearchPrefsKey), isFalse);
      expect(prefs.getBool(kAiChatPersonalDataPrefsKey), isFalse);

      // 关闭面板回到对话页。
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-settings-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-settings-sheet')), findsNothing);

      await tester.enterText(_fieldFinder(), '今天有什么新闻？');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.single['message'], '今天有什么新闻？');
      expect(api.chatCalls.single['web_search'], isFalse);
      expect(api.chatCalls.single['use_personal_data'], isFalse);

      // 重新进入对话设置：偏好状态保留，并可跳到模型与连接设置。
      await _openChatSettings(tester);
      final webSwitch = tester.widget<SwitchListTile>(
        find.byKey(const ValueKey('ai-pref-web-search')),
      );
      expect(webSwitch.value, isFalse);
      expect(find.text('模型与连接设置'), findsOneWidget);
    });

    testWidgets('文档模式默认开启；设置里可切到气泡样式并持久化偏好', (tester) async {
      final api = _FakeApi();
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: [
          {'role': 'user', 'content': '帮我看看这周的安排'},
          {'role': 'assistant', 'id': 'm-1', 'content': '这周有 **3 件事** 要优先处理。'},
        ],
      );

      final cs = Theme.of(
        tester.element(find.byType(MarkdownMessageView)),
      ).colorScheme;
      final bubbleFinder = find.byKey(const ValueKey('ai-msg-bubble-1'));
      BoxDecoration? bubbleDecoration() =>
          tester.widget<Container>(bubbleFinder).decoration as BoxDecoration?;

      // 默认文档模式：AI 回复容器无底色、无内边距，铺满整列。
      expect(bubbleDecoration(), isNull);
      expect(tester.widget<Container>(bubbleFinder).padding, EdgeInsets.zero);
      expect(tester.widget<Container>(bubbleFinder).constraints, isNull);

      // 设置面板：「文档模式」默认开启；关闭后切到气泡样式并写入本地偏好。
      await _openChatSettings(tester);
      final docSwitch = tester.widget<SwitchListTile>(
        find.byKey(const ValueKey('ai-pref-doc-mode')),
      );
      expect(docSwitch.value, isTrue);
      expect(find.text('文档模式'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-pref-doc-mode')));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(kAiChatDocModePrefsKey), isFalse);

      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-settings-sheet'))),
      ).pop();
      await tester.pumpAndSettle();

      // 气泡样式：surfaceContainerHighest 底色 + 圆角 + 宽度受限，Markdown 照常渲染。
      final bubble = bubbleDecoration();
      expect(bubble, isNotNull);
      expect(bubble!.color, cs.surfaceContainerHighest);
      expect(bubble.borderRadius, BorderRadius.circular(14));
      expect(
        tester.widget<Container>(bubbleFinder).constraints?.maxWidth,
        lessThan(900),
      );
      expect(find.byType(MarkdownMessageView), findsOneWidget);

      // 再次切换到文档模式：气泡底色消失、偏好回写为 true。
      await _openChatSettings(tester);
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('ai-pref-doc-mode'))).value,
        isFalse,
      );
      await tester.tap(find.byKey(const ValueKey('ai-pref-doc-mode')));
      await tester.pumpAndSettle();
      expect(prefs.getBool(kAiChatDocModePrefsKey), isTrue);
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-settings-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      expect(bubbleDecoration(), isNull);
    });
  });

  // =========================================================================
  // 7. 历史会话：本地搜索 / 重命名 / 置顶 / 调用已有删除接口
  // =========================================================================

  group('历史会话面板', () {
    testWidgets('搜索、置顶、重命名（本地持久化）与删除（已有接口）', (tester) async {
      final api = _FakeApi();
      api.conversations = [
        {'conversation_id': 'c1', 'title': '餐饮预算复盘', 'message_count': 4},
        {'conversation_id': 'c2', 'title': '高数复习计划', 'message_count': 2},
      ];
      await _pumpChat(tester, api);

      await _openHistorySheet(tester);
      expect(find.byKey(const ValueKey('ai-history-sheet')), findsOneWidget);
      expect(find.text('历史会话'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-history-item-c1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-history-item-c2')), findsOneWidget);
      expect(find.textContaining('4 条消息'), findsOneWidget);

      // 本地搜索（标题包含，不区分大小写）。
      await tester.enterText(
        find.byKey(const ValueKey('ai-history-search')),
        '高数',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-history-item-c2')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-history-item-c1')), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('ai-history-search')),
        '没有这个会话',
      );
      await tester.pumpAndSettle();
      expect(find.text('没有找到相关会话'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('ai-history-search')),
        '',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-history-item-c1')), findsOneWidget);

      // 置顶 c2：排到 c1 前面并落盘。
      final c1Before = tester.getTopLeft(
        find.byKey(const ValueKey('ai-history-item-c1')),
      );
      await tester.tap(find.byKey(const ValueKey('ai-history-pin-c2')));
      await tester.pumpAndSettle();
      final c2After = tester.getTopLeft(
        find.byKey(const ValueKey('ai-history-item-c2')),
      );
      final c1After = tester.getTopLeft(
        find.byKey(const ValueKey('ai-history-item-c1')),
      );
      // 置顶后 c2 占据原先 c1 的位置（列表顶部），c1 被挤到其后。
      expect(c2After.dy, c1Before.dy);
      expect(c2After.dy, lessThan(c1After.dy));
      expect(find.textContaining('已置顶'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString(kAiChatPinnedConvsPrefsKey)!), ['c2']);

      // 重命名 c2：本地标题覆盖并落盘，列表立即刷新。
      await tester.tap(find.byKey(const ValueKey('ai-history-menu-c2')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名').last);
      await tester.pumpAndSettle();
      expect(find.text('重命名会话'), findsOneWidget);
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

      // 删除 c1：走已有 DELETE 接口，成功后从列表消失，并清理置顶/标题覆盖。
      await tester.tap(find.byKey(const ValueKey('ai-history-menu-c1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除').last);
      await tester.pumpAndSettle();
      expect(find.text('删除会话'), findsOneWidget);
      expect(find.textContaining('确定删除「餐饮预算复盘」吗'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-history-delete-confirm')));
      await tester.pumpAndSettle();
      expect(api.deleteCalls, ['c1']);
      expect(find.byKey(const ValueKey('ai-history-item-c1')), findsNothing);
      expect(find.byKey(const ValueKey('ai-history-item-c2')), findsOneWidget);
      expect(jsonDecode(prefs.getString(kAiChatLocalTitlesPrefsKey)!),
          isNot(contains('c1')));
    });
  });

  // =========================================================================
  // 8. 流式：阶段状态条 / 光标 / 智能滚动 / 完成后操作行 / 额度更新
  // =========================================================================

  group('流式输出与智能滚动', () {
    testWidgets('阶段状态条 → 流式光标 → 用户上滑不抢滚动并提示 → 回到底部继续跟随', (tester) async {
      final api = _FakeApi();
      final controller = StreamController<Map<String, dynamic>>();
      api.chatController = controller;
      addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });

      await _pumpChat(tester, api, size: const Size(800, 600));

      // 空态输入并发送，流保持打开。
      await tester.enterText(_fieldFinder(), '帮我写一份很长的周报');
      await tester.pump();
      expect(find.byKey(const ValueKey('ai-chat-send')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '帮我写一份很长的周报');

      // 发送中：发送按钮换成停止按钮，消息尾部为空的助手消息显示阶段状态条。
      expect(find.byKey(const ValueKey('ai-chat-send')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-stage-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-stage-toggle')), findsOneWidget);

      // status 事件：阶段切到联网搜索并记录过程；可展开查看明细。
      controller.add({'type': 'status', 'message': '正在联网搜索实时信息…'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-stage-bar')),
          matching: find.text('正在联网搜索实时信息…'),
        ),
        findsOneWidget,
      );
      expect(find.text('过程 1'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-stage-toggle')));
      await tester.pump();
      expect(find.text('收起'), findsOneWidget);
      // 状态原文同时作为过程明细展示一次（标题 + 明细）。
      expect(find.text('正在联网搜索实时信息…'), findsNWidgets(2));
      await tester.tap(find.byKey(const ValueKey('ai-stage-toggle')));
      await tester.pump();

      // meta 带数据域：明细追加“已参考：…”。
      controller.add({
        'type': 'meta',
        'conversation_id': 'conv-stream',
        'data_domains': [
          {'domain': 'ledger', 'label': '账本'},
        ],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));

      // 第一批 delta：长文本让列表可滚动；到达正文后阶段条让位给正文 + 流式光标。
      final part1 = List.generate(
        70,
        (i) => '第 ${i + 1} 行：本周完成了需求评审、接口联调与回归测试。',
      ).join('\n');
      controller.add({'type': 'delta', 'content': part1});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('ai-stream-cursor')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-stage-bar')), findsNothing);
      expect(find.textContaining('本周完成了需求评审', findRichText: true), findsWidgets);
      expect(find.textContaining('第 70 行', findRichText: true), findsWidgets);
      // 生成中不出现成品操作行。
      expect(find.byKey(const ValueKey('ai-msg-copy-1')), findsNothing);

      final listFinder = find.byWidgetPredicate(
        (w) => w is ListView && w.controller != null,
      );
      expect(listFinder, findsOneWidget);
      final scrollCtrl = tester.widget<ListView>(listFinder).controller!;
      expect(scrollCtrl.hasClients, isTrue);
      final maxBefore = scrollCtrl.position.maxScrollExtent;
      expect(maxBefore, greaterThan(300));
      // 自动跟随：已在底部。
      expect(
        (scrollCtrl.position.maxScrollExtent - scrollCtrl.position.pixels).abs(),
        lessThan(1.0),
      );

      // 用户上滑（拖动使内容向下、查看更早内容）：放弃自动跟随。
      await tester.drag(listFinder, const Offset(0, 340));
      await tester.pumpAndSettle();
      final afterDrag = scrollCtrl.position.pixels;
      expect(afterDrag, lessThan(maxBefore - 100));
      final maxAfterDrag = scrollCtrl.position.maxScrollExtent;

      // 新一轮 delta：不抢滚动（位置不变），出现“有新内容 · 回到底部”。
      final part2 = List.generate(
        25,
        (i) => '追加 ${i + 1}：补充说明与后续计划，请查收。',
      ).join('\n');
      controller.add({'type': 'delta', 'content': '\n$part2'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();

      expect(scrollCtrl.position.pixels, closeTo(afterDrag, 0.5));
      expect(scrollCtrl.position.maxScrollExtent, greaterThan(maxAfterDrag + 100));
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsOneWidget);
      expect(find.text('有新内容 · 回到底部'), findsOneWidget);

      // 点击回到底部：滚到最新位置并隐藏提示。
      await tester.tap(find.byKey(const ValueKey('ai-jump-bottom')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsNothing);
      expect(
        (scrollCtrl.position.maxScrollExtent - scrollCtrl.position.pixels).abs(),
        lessThan(1.0),
      );

      // 恢复跟随后，后续 delta 继续自动贴底。
      final maxBeforeFollow = scrollCtrl.position.maxScrollExtent;
      controller.add({'type': 'delta', 'content': '\n$part2'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpAndSettle();
      expect(scrollCtrl.position.maxScrollExtent, greaterThan(maxBeforeFollow + 100));
      expect(
        (scrollCtrl.position.maxScrollExtent - scrollCtrl.position.pixels).abs(),
        lessThan(1.0),
      );
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsNothing);

      // 高额度（95%）通过 done 更新后显示额度提醒；服务端 followups 可点击。
      api.quotaUsed = 950;
      api.quotaLimit = 1000;
      controller.add({
        'type': 'done',
        'message_id': 'm-stream',
        'conversation_id': 'conv-stream',
        'window_hours': 5,
        'window_used': 950,
        'window_limit': 1000,
        'sources': [
          {'index': 1, 'title': '示例来源', 'url': 'https://example.com/a'},
        ],
        'followups': ['继续写第 2 部分'],
      });
      await tester.pump();
      await controller.close();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      // 完成：光标消失，发送按钮恢复，操作行出现；额度提醒出现。
      expect(find.byKey(const ValueKey('ai-stream-cursor')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-send')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsNothing);
      expect(find.byKey(const ValueKey('ai-msg-copy-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-like-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-quota-warning')), findsOneWidget);
      expect(find.textContaining('额度已用 95%'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-followup-1-0')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-followup-1-0')),
          matching: find.text('继续写第 2 部分'),
        ),
        findsOneWidget,
      );
      // 进入对话后常驻场景条一直移除；场景模板仅在「＋」面板里。
      expect(find.byKey(const ValueKey('ai-scene-chips')), findsNothing);
      // 输入区保持单行工具：发送按钮恢复。
      expect(find.byKey(const ValueKey('ai-chat-attach')), findsOneWidget);

      // 结束后仍可继续发送追问并自动跟随，不抛错。
      api.chatController = null;
      api.chatEvents = [
        {'type': 'delta', 'content': '好的，继续写第 2 部分。'},
        {'type': 'done', 'message_id': 'm-stream-2', 'conversation_id': 'conv-stream'},
      ];
      await tester.tap(find.byKey(const ValueKey('ai-followup-1-0')));
      await tester.pumpAndSettle();
      expect(api.chatCalls.length, 2);
      expect(api.chatCalls[1]['message'], '继续写第 2 部分');
      expect(find.byKey(const ValueKey('ai-msg-copy-3')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
