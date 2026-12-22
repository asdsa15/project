import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/ai_modes.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.8.1 AI 工作台测试替身：覆盖网络入口，记录 streamAiChat / extractAiDocument /
/// listAiModels 调用并回放 SSE 事件流。
class _FakeWorkbenchApi extends LifeOsApiClient {
  _FakeWorkbenchApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  final List<Map<String, dynamic>> extractCalls = [];
  final List<String> openedConversationIds = [];
  final Map<String, List<Map<String, dynamic>>> conversationsById = {};

  List<Map<String, dynamic>> conversations = [];
  List<Map<String, dynamic>> chatEvents = [];
  StreamController<Map<String, dynamic>>? chatController;

  Map<String, dynamic> modelsResponse = {
    'profiles': [
      {
        'id': 'main',
        'name': '主模型',
        'label': '主模型',
        'model': 'gpt-4o',
        'provider': 'openai',
        'capabilities': {
          'tools': true,
          'vision': true,
          'json_mode': true,
          'stream': true,
          'max_context': 128000,
        },
        'is_default': true,
        'source': 'env',
      },
      {
        'id': 'deep',
        'name': '深度思考',
        'model': 'deepseek-r1',
        'provider': 'deepseek',
        'capabilities': {'tools': false, 'stream': true},
        'is_default': false,
      },
    ],
    'default_profile_id': 'main',
    'llm_configured': true,
    'member_byok': false,
  };

  @override
  Future<Map<String, dynamic>> listAiModels() async => modelsResponse;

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
  Future<Map<String, dynamic>> deleteAiConversation(String id) async =>
      {'ok': true};

  @override
  Future<Map<String, dynamic>> extractAiDocument({
    String? url,
    String? text,
    String? filename,
    String? mime,
    String? base64,
  }) async {
    extractCalls.add({
      'url': url,
      'text': text,
      'filename': filename,
      'mime': mime,
      'base64': base64,
    });
    if (url != null && url.trim().isNotEmpty) {
      return {
        'ok': true,
        'kind': 'web',
        'title': '示例网页标题',
        'text': '网页正文提取结果',
        'chars': 8,
        'truncated': false,
        'url': url,
      };
    }
    final raw = text ?? '';
    final title = (filename == null || filename.trim().isEmpty)
        ? '文档'
        : filename.trim();
    return {
      'ok': true,
      'kind': 'text',
      'title': title,
      'text': raw,
      'chars': raw.length,
      'truncated': false,
    };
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
      'temperature': temperature,
      'history_rounds': historyRounds,
    });
    final ctrl = chatController;
    if (ctrl != null) return ctrl.stream;
    return Stream<Map<String, dynamic>>.fromIterable(chatEvents);
  }
}

class _FakeWorkbenchState extends AppState {
  _FakeWorkbenchState(this._api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
  }

  final _FakeWorkbenchApi _api;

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

Finder _inputFinder() => find.byKey(const ValueKey('ai-chat-input'));

Future<void> _pumpChat(
  WidgetTester tester,
  _FakeWorkbenchApi api, {
  List<Map<String, dynamic>>? messages,
  String? conversationId,
  Size size = const Size(430, 900),
}) async {
  _useSurface(tester, size: size);
  SharedPreferences.setMockInitialValues({
    'ai_last_conv_id': ?conversationId,
    'ai_last_messages': ?(messages == null ? null : jsonEncode(messages)),
  });
  final state = _FakeWorkbenchState(api);
  await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
  await tester.pumpAndSettle();
}

Future<void> _sendText(WidgetTester tester, String text) async {
  await tester.enterText(_inputFinder(), text);
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
  await tester.pumpAndSettle();
}

/// 标题栏右侧「⋯」菜单：目录 / 对话设置 / 手动刷新。
Future<void> _openMore(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-chat-more-sheet')), findsOneWidget);
}

/// 标题旁「当前模式▾」弹层：五种主模式 + 收起的「高级设置」。
Future<void> _openModeSheet(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('ai-mode-title')));
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-mode-sheet')), findsOneWidget);
}

Future<void> _expandAdvanced(WidgetTester tester) async {
  final tile = find.byKey(const ValueKey('ai-mode-advanced'));
  await tester.ensureVisible(tile);
  await tester.pumpAndSettle();
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

Future<void> _closeModeSheet(WidgetTester tester) async {
  Navigator.of(
    tester.element(find.byKey(const ValueKey('ai-mode-sheet'))),
  ).pop();
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('ai-mode-sheet')), findsNothing);
}

void main() {
  group('v1.8.1 模型选择', () {
    testWidgets('加载模型列表，默认选中 is_default；切换后发送透传 profile_id', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      await _pumpChat(tester, api);

      // 当前模式显示在标题旁；模型收在模式弹层的「高级设置」里并显示当前值。
      expect(find.text('管家▾'), findsOneWidget);
      await _openModeSheet(tester);
      await _expandAdvanced(tester);
      expect(find.byKey(const ValueKey('ai-model-picker')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-model-picker')),
          matching: find.textContaining('主模型'),
        ),
        findsOneWidget,
      );

      // 未切换：发送透传默认 profile_id。先收起模式弹层，避免遮罩挡住输入行。
      await _closeModeSheet(tester);
      await _sendText(tester, '先问一句');
      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['profile_id'], 'main');
      expect(api.chatCalls.single['mode'], 'agent');

      // 重新打开模式弹层 → 高级设置 → 模型选择面板：展示 name / model / 能力提示，选择「深度思考」。
      await _openModeSheet(tester);
      await _expandAdvanced(tester);
      await tester.tap(find.byKey(const ValueKey('ai-model-picker')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-model-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-model-option-main')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-model-option-deep')), findsOneWidget);
      expect(find.textContaining('gpt-4o'), findsWidgets);
      expect(find.textContaining('工具'), findsWidgets);
      expect(find.textContaining('128K 上下文'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('ai-model-option-deep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-model-sheet')), findsNothing);
      // 模式弹层仍在，高级设置里的模型当前值已更新。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-model-picker')),
          matching: find.textContaining('深度思考'),
        ),
        findsOneWidget,
      );
      await _closeModeSheet(tester);

      await _sendText(tester, '换个模型再问');
      expect(api.chatCalls.length, 2);
      expect(api.chatCalls[1]['profile_id'], 'deep');
      expect(api.chatCalls[1]['message'], '换个模型再问');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kAiChatProfilePrefsKey), 'deep');
    });

    testWidgets('服务端无模型列表时回退「默认模型」，发送不带 profile_id', (tester) async {
      final api = _FakeWorkbenchApi();
      api.modelsResponse = {'profiles': <Map<String, dynamic>>[]};
      api.chatEvents = [
        {'type': 'delta', 'content': '好的'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      await _pumpChat(tester, api);

      await _openModeSheet(tester);
      await _expandAdvanced(tester);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('ai-model-picker')),
          matching: find.textContaining('默认模型'),
        ),
        findsOneWidget,
      );
      await _closeModeSheet(tester);
      await _sendText(tester, '你好');
      expect(api.chatCalls.single['profile_id'], isNull);
      expect(api.chatCalls.single['mode'], 'agent');
    });
  });

  group('v1.8.1 三大工作模式', () {
    testWidgets('默认 agent；切 direct 关闭联网与个人数据；切 web 强制联网并持久化', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      await _pumpChat(tester, api);

      // 先发一条验证默认 agent：沿用现有联网/个人数据偏好（默认均开启）。
      await _sendText(tester, '默认模式提问');
      expect(api.chatCalls[0]['mode'], 'agent');
      expect(api.chatCalls[0]['web_search'], isTrue);
      expect(api.chatCalls[0]['use_personal_data'], isTrue);

      // 旧工作台条已移除；模式入口收进标题行（ai-mode-selector 现在只是标题旁的当前模式▾）。
      expect(find.byKey(const ValueKey('ai-constraint-chip')), findsNothing);
      expect(find.byKey(const ValueKey('ai-context-tier-chip')), findsNothing);
      expect(find.byKey(const ValueKey('ai-mode-selector')), findsOneWidget);
      expect(find.text('管家▾'), findsOneWidget);
      // 五种主模式都在标题旁的模式弹层里，每种都有一句用途说明。
      await _openModeSheet(tester);
      for (final mode in kAiChatPrimaryModes) {
        expect(find.byKey(ValueKey('ai-mode-$mode')), findsOneWidget);
        expect(
          find.text(aiChatModePurpose(mode)),
          findsOneWidget,
          reason: '模式 $mode 应有一句用途说明',
        );
      }
      // 切到纯模型（direct）：联网与个人数据均强制关闭。
      await tester.tap(find.byKey(const ValueKey('ai-mode-direct')));
      await tester.pumpAndSettle();
      await _closeModeSheet(tester);
      expect(find.text('纯模型▾'), findsOneWidget);

      await _sendText(tester, '纯模型提问');
      expect(api.chatCalls[1]['mode'], 'direct');
      expect(api.chatCalls[1]['web_search'], isFalse);
      expect(api.chatCalls[1]['use_personal_data'], isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kAiChatModePrefsKey), 'direct');

      // 切到深度研究模式（旧联网 /web 的新主入口）：强制 web_search=true。
      await _openModeSheet(tester);
      await tester.ensureVisible(find.byKey(const ValueKey('ai-mode-research')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-mode-research')));
      await tester.pumpAndSettle();
      await _closeModeSheet(tester);
      expect(find.text('深度研究▾'), findsOneWidget);
      await _sendText(tester, '联网提问');
      expect(api.chatCalls[2]['mode'], 'research');
      expect(api.chatCalls[2]['web_search'], isTrue);
      expect(prefs.getString(kAiChatModePrefsKey), 'research');
    });

    testWidgets('本地持久化的模式在下次进入时恢复', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      _useSurface(tester);
      SharedPreferences.setMockInitialValues({kAiChatModePrefsKey: 'direct'});
      await tester.pumpWidget(
        MaterialApp(home: AiChatPage(state: _FakeWorkbenchState(api))),
      );
      await tester.pumpAndSettle();

      await _sendText(tester, '恢复后的模式');
      expect(api.chatCalls.single['mode'], 'direct');
      expect(api.chatCalls.single['web_search'], isFalse);
      expect(api.chatCalls.single['use_personal_data'], isFalse);
    });
  });

  group('v1.8.1 思考过程面板', () {
    testWidgets('reasoning 事件流式展示为可折叠面板，与正文分离并显示耗时', (tester) async {
      final api = _FakeWorkbenchApi();
      final ctrl = StreamController<Map<String, dynamic>>();
      api.chatController = ctrl;
      addTearDown(() async {
        if (!ctrl.isClosed) await ctrl.close();
      });
      await _pumpChat(tester, api);

      await tester.enterText(_inputFinder(), '为什么本月超支？');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();

      // 流式思考：面板实时出现，默认折叠，按钮可见、内容隐藏。
      ctrl.add({'type': 'reasoning', 'delta': '先看本月账本，'});
      await tester.pump();
      ctrl.add({'type': 'reasoning', 'delta': '再对比预算。'});
      await tester.pump();
      expect(find.byKey(const ValueKey('ai-reasoning-1')), findsOneWidget);
      expect(find.textContaining('思考过程（思考中…）'), findsOneWidget);
      expect(find.textContaining('先看本月账本'), findsNothing);

      // 展开后可见思考内容。
      await tester.tap(find.byKey(const ValueKey('ai-reasoning-toggle-1')));
      await tester.pump();
      expect(find.textContaining('先看本月账本，再对比预算。'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-reasoning-toggle-1')));
      await tester.pump();
      expect(find.textContaining('先看本月账本'), findsNothing);

      // 正文与思考分离；done 带 reasoning_content / reasoning_ms。
      ctrl.add({'type': 'delta', 'content': '本月餐饮超支 300 元。'});
      await tester.pump();
      ctrl.add({
        'type': 'done',
        'message_id': 'm-r',
        'conversation_id': 'conv-r',
        'content': '本月餐饮超支 300 元。',
        'reasoning_content': '先看本月账本，再对比预算。',
        'reasoning_ms': 2300,
      });
      await ctrl.close();
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('ai-reasoning-1')), findsOneWidget);
      expect(find.textContaining('思考过程（用时 2.3 秒）'), findsOneWidget);
      expect(
        find.textContaining('本月餐饮超支 300 元。', findRichText: true),
        findsWidgets,
      );
      // 思考内容不在正文气泡中。
      final msg = find.byKey(const ValueKey('ai-message-1'));
      expect(
        find.descendant(of: msg, matching: find.textContaining('先看本月账本')),
        findsNothing,
      );
    });
  });

  group('v1.8.1 工具调用步骤卡', () {
    testWidgets('tool_call / tool_result 渲染为可展开步骤卡（工具名/参数/状态/摘要）', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {
          'type': 'tool_call',
          'name': 'query_ledger',
          'arguments': {'month': '2026-12'},
        },
        {
          'type': 'tool_result',
          'name': 'query_ledger',
          'ok': true,
          'summary': '本月支出 ¥1200',
        },
        {
          'type': 'tool_call',
          'name': 'web_search',
          'arguments': {'q': '天气'},
        },
        {
          'type': 'tool_result',
          'name': 'web_search',
          'ok': false,
          'summary': '搜索不可用',
        },
        {'type': 'delta', 'content': '本月共花费 1200 元。'},
        {'type': 'done', 'message_id': 'm-t', 'conversation_id': 'conv-t'},
      ];
      await _pumpChat(tester, api);

      await _sendText(tester, '本月花了多少？');

      expect(find.byKey(const ValueKey('ai-tool-steps-1')), findsOneWidget);
      expect(find.text('工具调用步骤（2 步）'), findsOneWidget);
      // 默认折叠：步骤明细不可见。
      expect(find.textContaining('1. query_ledger'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('ai-tool-steps-toggle-1')));
      await tester.pumpAndSettle();

      expect(find.textContaining('1. query_ledger'), findsOneWidget);
      expect(find.textContaining('2. web_search'), findsOneWidget);
      expect(find.textContaining('"month":"2026-12"'), findsOneWidget);
      expect(find.textContaining('结果：本月支出 ¥1200'), findsOneWidget);
      expect(find.textContaining('结果：搜索不可用'), findsOneWidget);
      expect(find.text('完成'), findsOneWidget);
      expect(find.text('失败'), findsOneWidget);
    });
  });

  group('v1.8.1 文档附件', () {
    testWidgets('粘贴文本：调用 extract，生成待发送文档胶囊；空白输入也能发送并带 documents', (
      tester,
    ) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '已阅读账单'},
        {'type': 'done', 'message_id': 'm-d', 'conversation_id': 'conv-d'},
      ];
      await _pumpChat(tester, api);

      await tester.tap(find.byKey(const ValueKey('ai-chat-attach')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-attach-doc')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-attach-doc')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-doc-source-text')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-doc-source-text')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-doc-dialog')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('ai-doc-name-input')),
        '账单.pdf',
      );
      await tester.enterText(
        find.byKey(const ValueKey('ai-doc-text-input')),
        '十二月餐饮支出 500 元',
      );
      await tester.tap(find.byKey(const ValueKey('ai-doc-add-confirm')));
      await tester.pumpAndSettle();

      expect(api.extractCalls.length, 1);
      expect(api.extractCalls.single['text'], '十二月餐饮支出 500 元');
      expect(api.extractCalls.single['filename'], '账单.pdf');
      expect(find.byKey(const ValueKey('ai-pending-doc-0')), findsOneWidget);
      expect(find.textContaining('账单.pdf'), findsOneWidget);

      // 无文字但有待发送文档：发送按钮可用；发送后带 documents 且清空待发送文档。
      final sendBtn = tester.widget<IconButton>(
        find.byKey(const ValueKey('ai-chat-send')),
      );
      expect(sendBtn.onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], kAiChatDocumentOnlyMessage);
      expect(api.chatCalls.single['documents'], [
        {'name': '账单.pdf', 'text': '十二月餐饮支出 500 元'},
      ]);
      expect(find.byKey(const ValueKey('ai-pending-doc-0')), findsNothing);
    });

    testWidgets('粘贴链接：调用 extract(url)，文档名取服务端标题并在发送时写入 documents', (
      tester,
    ) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '网页摘要'},
        {'type': 'done', 'message_id': 'm-u', 'conversation_id': 'conv-u'},
      ];
      await _pumpChat(tester, api);

      await tester.tap(find.byKey(const ValueKey('ai-chat-attach')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-attach-doc')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-doc-source-url')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-doc-url-input')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('ai-doc-url-input')),
        'https://example.com/a',
      );
      await tester.tap(find.byKey(const ValueKey('ai-doc-add-confirm')));
      await tester.pumpAndSettle();

      expect(api.extractCalls.single['url'], 'https://example.com/a');
      expect(find.byKey(const ValueKey('ai-pending-doc-0')), findsOneWidget);
      expect(find.textContaining('示例网页标题'), findsOneWidget);

      await _sendText(tester, '总结这个网页');
      expect(api.chatCalls.single['message'], '总结这个网页');
      expect(api.chatCalls.single['documents'], [
        {'name': '示例网页标题', 'text': '网页正文提取结果'},
      ]);
    });
  });

  group('v1.8.1 换个模型重新生成', () {
    testWidgets('点击 ai-regenerate 打开模型选择，选中后用该 profile_id 重发上一条用户原文', (
      tester,
    ) async {
      final api = _FakeWorkbenchApi();
      api.conversations = [
        {'conversation_id': 'conv-1', 'title': '本周待办'},
      ];
      api.conversationsById['conv-1'] = [
        {'role': 'user', 'content': '帮我列一下本周待办'},
        {'role': 'assistant', 'id': 'm-1', 'content': '这是原来的回复'},
      ];
      api.chatEvents = [
        {'type': 'delta', 'content': '新模型给出的待办清单'},
        {
          'type': 'done',
          'message_id': 'm-2',
          'conversation_id': 'conv-1',
          'content': '新模型给出的待办清单',
        },
      ];
      await _pumpChat(tester, api);

      expect(find.byKey(const ValueKey('ai-regenerate-1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-regenerate-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-model-sheet')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ai-model-option-deep')));
      await tester.pumpAndSettle();

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '帮我列一下本周待办');
      expect(api.chatCalls.single['profile_id'], 'deep');
      expect(api.chatCalls.single['conversation_id'], 'conv-1');
      expect(api.chatCalls.single['mode'], 'agent');
      expect(
        find.textContaining('新模型给出的待办清单', findRichText: true),
        findsWidgets,
      );
      // 追加新一轮：user(2) + assistant(3)。
      expect(find.byKey(const ValueKey('ai-msg-copy-3')), findsOneWidget);
    });
  });

  group('v1.8.1 会话设置：温度 / 上下文轮数 / 人设入口', () {
    testWidgets('对话设置可选择精准/平衡/创意温度与上下文轮数，并随请求透传且持久化', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      await _pumpChat(tester, api);

      await _openMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-chat-chat-settings')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-chat-settings-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-temp-precise')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-temp-balanced')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-temp-creative')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-rounds-5')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-rounds-10')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-rounds-20')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-settings-persona')), findsOneWidget);

      // 关闭设置面板后：默认参数为 平衡 0.7 + 10 轮。
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-settings-sheet'))),
      ).pop();
      await tester.pumpAndSettle();
      await _sendText(tester, '默认参数提问');
      expect(api.chatCalls.single['temperature'], 0.7);
      expect(api.chatCalls.single['history_rounds'], 10);

      // 切到「创意 1.0」+ 20 轮。
      await _openMore(tester);
      await tester.tap(find.byKey(const ValueKey('ai-chat-chat-settings')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('ai-temp-creative')));
      await tester.tap(find.byKey(const ValueKey('ai-temp-creative')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('ai-rounds-20')));
      await tester.tap(find.byKey(const ValueKey('ai-rounds-20')));
      await tester.pump();
      // 关闭设置面板。
      Navigator.of(
        tester.element(find.byKey(const ValueKey('ai-chat-settings-sheet'))),
      ).pop();
      await tester.pumpAndSettle();

      await _sendText(tester, '创意参数提问');
      expect(api.chatCalls.length, 2);
      expect(api.chatCalls[1]['temperature'], 1.0);
      expect(api.chatCalls[1]['history_rounds'], 20);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble(kAiChatTemperaturePrefsKey), 1.0);
      expect(prefs.getInt(kAiChatHistoryRoundsPrefsKey), 20);
    });

    testWidgets('温度与上下文轮数持久化在下次进入时恢复', (tester) async {
      final api = _FakeWorkbenchApi();
      api.chatEvents = [
        {'type': 'delta', 'content': '收到'},
        {'type': 'done', 'message_id': 'm-1', 'conversation_id': 'conv-1'},
      ];
      _useSurface(tester);
      SharedPreferences.setMockInitialValues({
        kAiChatTemperaturePrefsKey: 0.2,
        kAiChatHistoryRoundsPrefsKey: 5,
      });
      await tester.pumpWidget(
        MaterialApp(home: AiChatPage(state: _FakeWorkbenchState(api))),
      );
      await tester.pumpAndSettle();
      await _sendText(tester, '恢复参数');
      expect(api.chatCalls.single['temperature'], 0.2);
      expect(api.chatCalls.single['history_rounds'], 5);
    });
  });
}
