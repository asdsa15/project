import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/chat/chat_empty_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// v1.7 AI 助手测试替身：覆盖网络入口，记录请求并回放 SSE 事件流。
class _FakeAiApi extends LifeOsApiClient {
  _FakeAiApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final List<Map<String, dynamic>> chatCalls = [];
  List<Map<String, dynamic>> conversations = [];
  final Map<String, List<Map<String, dynamic>>> conversationsById = {};
  List<Map<String, dynamic>> chatEvents = [];
  int getCalls = 0;

  /// 非空时用该 controller 的流，便于分步推送事件、验证发送中的防重复。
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
    getCalls++;
    return (conversationsById[id] ?? const <Map<String, dynamic>>[])
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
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

void _useSurface(WidgetTester tester, {double width = 430, double height = 900}) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = Size(width, height);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Finder _inputFinder() => find.byKey(const ValueKey('ai-chat-input'));

Future<_FakeAiState> _pumpChat(WidgetTester tester, _FakeAiApi api) async {
  _useSurface(tester);
  SharedPreferences.setMockInitialValues({});
  final state = _FakeAiState(api);
  await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
  await tester.pumpAndSettle();
  return state;
}

Future<void> _dismissSnackBars(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  group('ai_chat v1.7 纯逻辑', () {
    test('aiChatCanSend：发送中/上传中拒绝重复发送，空文本无图不可发', () {
      expect(aiChatCanSend('', const []), isFalse);
      expect(aiChatCanSend('   ', const []), isFalse);
      expect(aiChatCanSend('帮我记一笔午餐 20 元', const []), isTrue);
      expect(aiChatCanSend('  hi  ', const []), isTrue);
      expect(aiChatCanSend('还有内容', const []), isTrue);
      expect(aiChatCanSend('正在发送', const [], sending: true), isFalse);
      expect(aiChatCanSend('', const ['http://img/1.png']), isTrue);
      expect(
        aiChatCanSend('', const ['http://img/1.png'], uploading: true),
        isFalse,
      );
      expect(
        aiChatCanSend('', const ['http://img/1.png'], sending: true),
        isFalse,
      );
    });

    test('aiChatMessageText：文字去空白，无文字有图片时使用图片占位文案', () {
      expect(aiChatMessageText('  本月还剩多少预算？  ', const []), '本月还剩多少预算？');
      expect(aiChatMessageText('  ', const []), '');
      expect(aiChatMessageText('   ', const ['http://img/1.png']), kAiChatImageOnlyMessage);
      expect(kAiChatImageOnlyMessage, '请看看这张图片');
      expect(aiChatMessageText('看看这张图', const ['http://img/1.png']), '看看这张图');
    });
  });

  group('ai_chat v1.7 页面', () {
    testWidgets('空态/欢迎建议可读，空输入禁用发送、输入后启用发送', (tester) async {
      final api = _FakeAiApi();
      await _pumpChat(tester, api);

      expect(find.byKey(const ValueKey('ai-empty-state')), findsOneWidget);
      expect(find.text('我是小账，今天想看点什么？'), findsOneWidget);
      expect(find.text('记账、待办、预算和课表，都可以直接用一句话问我'), findsOneWidget);
      // 2.4 起空态只保留少量可编辑示例（点一下填入草稿，不自动发送）与 AI 规划。
      expect(find.text('试试这些'), findsOneWidget);
      expect(find.text('AI 规划'), findsOneWidget);
      for (var i = 0; i < kChatEmptyPrompts.length; i++) {
        expect(find.byKey(ValueKey('ai-empty-prompt-$i')), findsOneWidget);
      }
      expect(kChatEmptyPrompts.length, 4);

      IconButton sendButton() =>
          tester.widget<IconButton>(find.byKey(const ValueKey('ai-chat-send')));
      expect(sendButton().onPressed, isNull, reason: '空输入时发送按钮应禁用');
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsNothing);

      await tester.enterText(_inputFinder(), '本月餐饮花了多少？');
      await tester.pump();
      expect(sendButton().onPressed, isNotNull, reason: '输入文本后发送按钮应启用');
      expect(api.chatCalls, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('流式错误有可读提示与消息级重试，重试成功后展示回答', (tester) async {
      final api = _FakeAiApi();
      api.chatEvents = [
        {'type': 'error', 'message': '模型开小差了，请稍后再试'},
      ];
      await _pumpChat(tester, api);

      await tester.enterText(_inputFinder(), '帮我看看本月预算');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pumpAndSettle();

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '帮我看看本月预算');
      expect(find.byKey(const ValueKey('ai-msg-bubble-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-msg-retry-1')), findsOneWidget);
      expect(find.text('回复未完成'), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-error-retry')), findsOneWidget);
      expect(find.textContaining('模型开小差了，请稍后再试'), findsWidgets);
      expect(tester.takeException(), isNull);

      // SnackBar 会遮住底部；先等它自动消失再点消息级重试。
      await _dismissSnackBars(tester);
      api.chatEvents = [
        {'type': 'delta', 'content': '本月已花 '},
        {'type': 'delta', 'content': '¥1500.50'},
        {
          'type': 'done',
          'message_id': 'm-ok',
          'conversation_id': 'conv-1',
          'content': '本月已花 ¥1500.50，预算 ¥5000，还可花 ¥3499.50。',
        },
      ];
      await tester.tap(find.byKey(const ValueKey('ai-msg-retry-1')));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(api.chatCalls.length, 2);
      expect(api.chatCalls[1]['message'], '帮我看看本月预算');
      expect(find.byKey(const ValueKey('ai-msg-retry-1')), findsNothing);
      expect(find.text('回复未完成'), findsNothing);
      expect(find.byKey(const ValueKey('ai-error-retry')), findsNothing);
      expect(
        find.textContaining('还可花 ¥3499.50', findRichText: true),
        findsWidgets,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('刷新会话不重置输入草稿，并展示服务端最新消息', (tester) async {
      final api = _FakeAiApi();
      api.conversations = [
        {'conversation_id': 'conv-1', 'title': '预算讨论'},
      ];
      api.conversationsById['conv-1'] = [
        {'role': 'user', 'content': '旧问题：预算还剩多少？'},
        {'role': 'assistant', 'content': '旧回答：还可以花 3499.50 元。'},
      ];
      await _pumpChat(tester, api);

      expect(api.getCalls, 1);
      expect(find.textContaining('还可以花 3499.50 元', findRichText: true), findsWidgets);

      await tester.enterText(_inputFinder(), '草稿：下周的餐饮预算怎么分？');
      await tester.pump();
      final draft = tester.widget<TextField>(_inputFinder()).controller!.text;
      expect(draft, '草稿：下周的餐饮预算怎么分？');

      api.conversationsById['conv-1'] = [
        {'role': 'user', 'content': '旧问题：预算还剩多少？'},
        {'role': 'assistant', 'content': '旧回答：还可以花 3499.50 元。'},
        {'role': 'user', 'content': '新问题：这周花超了吗？'},
        {'role': 'assistant', 'content': '刷新后的新回答：本周没有超支。'},
      ];
      // 手动刷新收进标题栏右侧「⋯」菜单（正常会话都有该入口）。
      await tester.tap(find.byKey(const ValueKey('ai-chat-more-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-chat-refresh')));
      await tester.pumpAndSettle();

      expect(api.getCalls, 2);
      expect(
        find.textContaining('刷新后的新回答：本周没有超支。', findRichText: true),
        findsWidgets,
      );
      expect(
        tester.widget<TextField>(_inputFinder()).controller!.text,
        '草稿：下周的餐饮预算怎么分？',
        reason: '刷新会话后输入框草稿必须保留',
      );
      expect(find.byKey(const ValueKey('ai-msg-bubble-3')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('发送中只发起一次请求：发送按钮变停止、流关闭后恢复并可再发', (tester) async {
      final api = _FakeAiApi();
      final ctrl = StreamController<Map<String, dynamic>>();
      api.chatController = ctrl;
      addTearDown(() async {
        if (!ctrl.isClosed) await ctrl.close();
      });
      await _pumpChat(tester, api);

      await tester.enterText(_inputFinder(), '帮我记账：午餐 20 元');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();

      expect(api.chatCalls.length, 1);
      expect(api.chatCalls.single['message'], '帮我记账：午餐 20 元');
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-chat-send')), findsNothing);
      expect(tester.widget<TextField>(_inputFinder()).controller!.text, '');

      // 流未关闭期间连续 pump：不会产生第二次请求，也不会丢用户消息/助手占位。
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(api.chatCalls.length, 1);
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsOneWidget);
      expect(find.textContaining('帮我记账：午餐 20 元', findRichText: true), findsWidgets);

      ctrl.add({'type': 'delta', 'content': '已记录午餐 '});
      await tester.pump();
      expect(
        find.textContaining('已记录午餐', findRichText: true),
        findsWidgets,
      );
      expect(api.chatCalls.length, 1);

      ctrl.add({
        'type': 'done',
        'message_id': 'm-1',
        'conversation_id': 'conv-1',
        'content': '已记录午餐 ¥20。',
      });
      await ctrl.close();
      await tester.pump();
      await tester.pumpAndSettle();

      expect(api.chatCalls.length, 1, reason: '流关闭前不应重复发送');
      expect(find.byKey(const ValueKey('ai-chat-stop')), findsNothing);
      expect(find.byKey(const ValueKey('ai-chat-send')), findsOneWidget);
      expect(find.textContaining('已记录午餐 ¥20。', findRichText: true), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('长对话打开后自动贴底，列表按需懒加载不溢出', (tester) async {
      final api = _FakeAiApi();
      api.conversations = [
        {'conversation_id': 'conv-long', 'title': '长对话'},
      ];
      api.conversationsById['conv-long'] = [
        for (int i = 1; i <= 30; i++) ...[
          {'role': 'user', 'content': '问题编号-$i'},
          {'role': 'assistant', 'content': '回答编号-$i'},
        ],
      ];
      await _pumpChat(tester, api);

      expect(api.getCalls, 1);
      // 60 条消息的末尾应已滚动可见（最后一条助手消息下标 59）。
      expect(find.byKey(const ValueKey('ai-msg-bubble-59')), findsOneWidget);
      expect(find.textContaining('回答编号-30', findRichText: true), findsWidgets);
      // 顶部的早期消息在视口外，不应全部构建（懒加载）。
      expect(find.byKey(const ValueKey('ai-message-0')), findsNothing);
      expect(find.byKey(const ValueKey('ai-msg-bubble-1')), findsNothing);
      expect(find.byKey(const ValueKey('ai-jump-bottom')), findsNothing);
      expect(find.byKey(const ValueKey('ai-empty-state')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
