// A1 + A2 回归测试：
// - A1：场景/示例/规划模板只填入草稿，已有文字时「插入光标处 / 替换 / 取消」，
//   取消保留原文、选区与待发附件；只有点发送才会带快照附件发起请求。
// - A2：文档解析与图片上传绑定成员 / 会话 / 草稿代际；新建、切换会话、切成员、
//   取消、退出页面后旧异步回调不得写入新附件或清掉新的忙碌状态。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/vision_preprocess_service.dart';
import 'package:lifeos_app/widgets/chat/chat_composer.dart';
import 'package:lifeos_app/widgets/chat/chat_empty_state.dart';

/// 可延迟的 API 替身：所有在途请求都挂在 Completer 上，由用例决定先后顺序。
class _FakeA1A2Api extends LifeOsApiClient {
  _FakeA1A2Api() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  bool delayExtract = false;
  bool delayUpload = false;
  bool delayListConversations = false;
  bool delayGetConversation = false;

  final List<Map<String, dynamic>> chatCalls = [];
  final List<Map<String, dynamic>> planCalls = [];
  final List<Map<String, dynamic>> extractCalls = [];
  final List<Map<String, dynamic>> uploadCalls = [];
  final List<String> getConversationCalls = [];

  final List<Completer<Map<String, dynamic>>> extractGates = [];
  final List<Completer<Map<String, dynamic>>> uploadGates = [];
  final List<Completer<Map<String, dynamic>>> listConvGates = [];
  final List<Completer<List<Map<String, dynamic>>>> getConversationGates = [];

  List<Map<String, dynamic>> conversations = [];
  final Map<String, List<Map<String, dynamic>>> conversationsById = {};

  Map<String, dynamic> conversationsResponse() => <String, dynamic>{
    'conversations': conversations,
    'quota': {
      'window_hours': 5,
      'window_used': 0,
      'window_limit': 5000000,
      'window_resets_at': '2026-12-21T15:00:00Z',
    },
    'llm_configured': true,
  };

  @override
  Future<Map<String, dynamic>> listAiConversations() async {
    if (delayListConversations) {
      final gate = Completer<Map<String, dynamic>>();
      listConvGates.add(gate);
      return gate.future;
    }
    return conversationsResponse();
  }

  @override
  Future<List<Map<String, dynamic>>> getAiConversation(String id) async {
    getConversationCalls.add(id);
    if (delayGetConversation) {
      final gate = Completer<List<Map<String, dynamic>>>();
      getConversationGates.add(gate);
      return gate.future;
    }
    return conversationsById[id] ?? <Map<String, dynamic>>[];
  }

  @override
  Future<Map<String, dynamic>> listAiModels() async => <String, dynamic>{
    'profiles': <dynamic>[],
    'default_profile_id': null,
    'llm_configured': true,
    'member_byok': false,
  };

  @override
  Future<Map<String, dynamic>> uploadImage(
    String base64Data, {
    String mime = 'image/jpeg',
  }) async {
    uploadCalls.add({'mime': mime, 'length': base64Data.length});
    if (delayUpload) {
      final gate = Completer<Map<String, dynamic>>();
      uploadGates.add(gate);
      return gate.future;
    }
    return {'url': 'https://img.test/${uploadCalls.length}.png'};
  }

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
    if (delayExtract) {
      final gate = Completer<Map<String, dynamic>>();
      extractGates.add(gate);
      return gate.future;
    }
    final name = (filename ?? '').trim();
    final body = (text ?? '').trim();
    return {
      'ok': true,
      'kind': 'text',
      'title': name.isEmpty ? '文档' : name,
      'text': body.isEmpty ? '解析后的内容' : body,
      'chars': body.length,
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
    chatCalls.add(<String, dynamic>{
      'conversation_id': conversationId,
      'message': message,
      'web_search': webSearch,
      'use_personal_data': usePersonalData,
      'images': images,
      'documents': documents,
      'mode': mode,
      'history_rounds': historyRounds,
    });
    return Stream<Map<String, dynamic>>.fromIterable(<Map<String, dynamic>>[
      {'type': 'delta', 'content': '收到：$message'},
      {
        'type': 'done',
        'message_id': 'a-${chatCalls.length}',
        if (conversationId != null) 'conversation_id': conversationId,
      },
    ]);
  }

  @override
  Stream<Map<String, dynamic>> streamAiPlan({
    required http.Client transport,
    required String goal,
    String scene = 'auto',
    String? conversationId,
  }) {
    planCalls.add(<String, dynamic>{
      'goal': goal,
      'scene': scene,
      'conversation_id': conversationId,
    });
    return Stream<Map<String, dynamic>>.fromIterable(<Map<String, dynamic>>[
      {'type': 'delta', 'content': '规划：$goal'},
      {'type': 'done', 'message_id': 'p-${planCalls.length}'},
    ]);
  }
}

class _FakeA1A2State extends AppState {
  _FakeA1A2State(this.api) {
    serverUrl = 'http://fake.local';
    apiKey = 'test-key';
    currentMember = {'id': 'm1', 'name': '爸爸'};
  }

  final _FakeA1A2Api api;

  @override
  LifeOsApiClient get client => api;

  @override
  Future<void> syncAll() async {}

  void switchMember(Map<String, dynamic>? member) {
    currentMember = member;
    notifyListeners();
  }
}

class _FakeImagePickerPlatform extends ImagePickerPlatform {
  XFile? nextFile;
  int pickCount = 0;

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async {
    pickCount++;
    return nextFile;
  }
}

const String _inputKey = 'ai-chat-input';

Finder _k(String key) => find.byKey(ValueKey<String>(key));

TextEditingController _inputController(WidgetTester tester) =>
    tester.widget<TextField>(_k(_inputKey)).controller!;

FocusNode? _inputFocusNode(WidgetTester tester) =>
    tester.widget<TextField>(_k(_inputKey)).focusNode;

void _useSurface(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _pumpChat(
  WidgetTester tester,
  _FakeA1A2Api api, {
  String? conversationId,
  List<Map<String, dynamic>>? messages,
  Map<String, Object> extraPrefs = const {},
  Size size = const Size(430, 900),
}) async {
  _useSurface(tester, size);
  final prefs = <String, Object>{
    'ai_chat_onboarding_seen': true,
    ...extraPrefs,
  };
  if (conversationId != null) {
    prefs['ai_last_conv_id'] = conversationId;
    prefs['ai_last_messages'] = jsonEncode(messages ?? const []);
  }
  SharedPreferences.setMockInitialValues(prefs);
  final state = _FakeA1A2State(api);
  await tester.pumpWidget(
    MaterialApp(
      home: AiChatPage(
        state: state,
        // §6.2：聊天图片先经端侧 OCR 隐私预检才允许上传；测试环境无 ML Kit，
        // 注入「正常购物小票」的本机 OCR 结果，保持图片附件流程可回归。
        visionPreprocessService: VisionPreprocessService(
          ocrFn: (bytes, path) async => '永辉超市 购物小票 牛奶 12.50 合计 12.50',
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

List<Map<String, dynamic>> _msgs(String tag) => <Map<String, dynamic>>[
  {'id': 'u-$tag', 'role': 'user', 'content': '$tag的历史提问'},
  {'id': 'a-$tag', 'role': 'assistant', 'content': '$tag的历史回答'},
];

/// 卸载页面树，释放 SnackBar 的自动关闭 Timer，避免测试结束时悬挂定时器。
Future<void> _disposeTree(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

Future<void> _clearSnackBars(WidgetTester tester) async {
  final messenger = ScaffoldMessenger.maybeOf(
    tester.element(_k(_inputKey)),
  );
  messenger?.clearSnackBars();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _openPlusPanel(WidgetTester tester) async {
  await tester.ensureVisible(_k('ai-chat-attach'));
  await tester.pump();
  await tester.tap(_k('ai-chat-attach'));
  await _settleSheet(tester);
  expect(_k('ai-plus-panel'), findsOneWidget, reason: '「＋」应打开带文字分组的附件面板');
}

/// 面板/抽屉动画用有限 pump 收尾：解析中界面可能有常驻进度动画，
/// 不能使用 pumpAndSettle（会一直等到超时）。
Future<void> _settleSheet(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _tapInPlus(WidgetTester tester, String key) async {
  final target = _k(key);
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
}

Future<void> _openMoreAndTap(WidgetTester tester, String key) async {
  await tester.tap(_k('ai-chat-more-btn'));
  await tester.pumpAndSettle();
  expect(_k('ai-chat-more-sheet'), findsOneWidget);
  await tester.tap(_k(key));
  await tester.pumpAndSettle();
  // _afterSheetClosed 内含固定 220ms 延时，确保后续动作真正开始。
  await tester.pump(const Duration(milliseconds: 320));
  await tester.pump();
}

Future<void> _switchToConversation(WidgetTester tester, String id) async {
  await tester.tap(_k('ai-chat-menu-btn'));
  await _settleSheet(tester);
  final item = _k('ai-drawer-item-$id');
  await tester.ensureVisible(item);
  await tester.pump();
  await tester.tap(item);
  await _settleSheet(tester);
}

/// 走完「＋ → 链接或粘贴文档 → 粘贴文本 → 填内容 → 添加」。
Future<void> _startPasteDoc(
  WidgetTester tester, {
  String name = '账单.pdf',
  String text = '本月餐饮 1200 元',
  bool settle = false,
}) async {
  await _openPlusPanel(tester);
  await _tapInPlus(tester, 'ai-attach-doc');
  await tester.pumpAndSettle();
  await tester.tap(_k('ai-doc-source-text'));
  await tester.pumpAndSettle();
  expect(_k('ai-doc-dialog'), findsOneWidget);
  await tester.enterText(_k('ai-doc-name-input'), name);
  await tester.enterText(_k('ai-doc-text-input'), text);
  await tester.pump();
  await tester.tap(_k('ai-doc-add-confirm'));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }
}

/// 从「＋ → 相册」选一张内存图片并开始上传。
Future<void> _startPickGallery(
  WidgetTester tester, {
  bool settle = false,
}) async {
  await _openPlusPanel(tester);
  await _tapInPlus(tester, 'ai-attach-gallery');
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }
}

void main() {
  late _FakeImagePickerPlatform picker;

  setUp(() {
    // 内存 XFile：testWidgets 的 fake async 下真实文件 readAsBytes 不会完成，
    // 还会占用文件句柄导致清理失败，因此用 bytes 构造。
    picker = _FakeImagePickerPlatform()
      ..nextFile = XFile.fromData(
        Uint8List.fromList(<int>[137, 80, 78, 71, 1, 2, 3, 4]),
        name: 'photo.png',
        mimeType: 'image/png',
      );
    final previous = ImagePickerPlatform.instance;
    ImagePickerPlatform.instance = picker;
    addTearDown(() => ImagePickerPlatform.instance = previous);
  });

  group('A1 场景模板只填入草稿', () {
    testWidgets('已有文字和附件时点四个场景都不会覆盖或自动发送；取消保留原文/选区/附件', (tester) async {
      final api = _FakeA1A2Api();
      await _pumpChat(
        tester,
        api,
        conversationId: 'conv-1',
        messages: _msgs('A'),
      );
      // 先放一个待发文档与一张待发图片：模板不得自动带上它们发出去。
      await _startPasteDoc(tester, settle: true);
      expect(_k('ai-pending-doc-0'), findsOneWidget);
      await _startPickGallery(tester, settle: true);
      expect(api.uploadCalls, hasLength(1));
      expect(find.byTooltip('移除图片'), findsOneWidget);
      expect(api.chatCalls, isEmpty);

      const original = '我想记录一下昨天的午饭';
      await tester.enterText(_k(_inputKey), original);
      await tester.pump();
      final ctrl = _inputController(tester);
      ctrl.selection = const TextSelection.collapsed(offset: 3);
      await tester.pump();

      for (var i = 0; i < kChatSceneChips.length; i++) {
        await _openPlusPanel(tester);
        expect(_k('ai-scene-chips'), findsOneWidget);
        await _tapInPlus(tester, 'ai-scene-chip-$i');
        await tester.pumpAndSettle();
        expect(
          _k('ai-scene-conflict-dialog'),
          findsOneWidget,
          reason: '已有文字时点「${kChatSceneChips[i].label}」必须先确认，绝不直接覆盖或发送',
        );
        expect(_k('ai-scene-insert'), findsOneWidget);
        expect(_k('ai-scene-replace'), findsOneWidget);
        expect(_k('ai-scene-cancel'), findsOneWidget);

        await tester.tap(_k('ai-scene-cancel'));
        await tester.pumpAndSettle();
        expect(_k('ai-scene-conflict-dialog'), findsNothing);
        expect(api.chatCalls, isEmpty, reason: '模板只产生草稿，不能自动发送');
        expect(ctrl.text, original, reason: '取消后保留原文');
        expect(ctrl.selection.baseOffset, 3, reason: '取消后保留选区');
        expect(ctrl.selection.extentOffset, 3, reason: '取消后保留选区');
        expect(_k('ai-pending-doc-0'), findsOneWidget, reason: '取消后保留待发文档');
        expect(find.byTooltip('移除图片'), findsOneWidget, reason: '取消后保留待发图片');
      }

      // 插入光标处：插在「我想记｜录一下…」的选区位置，光标落到插入文本之后。
      const chip0 = '帮我记一笔：';
      expect(kChatSceneChips[0].prompt, chip0);
      await _openPlusPanel(tester);
      await _tapInPlus(tester, 'ai-scene-chip-0');
      await tester.pumpAndSettle();
      await tester.tap(_k('ai-scene-insert'));
      await tester.pumpAndSettle();
      expect(ctrl.text, '我想记 $chip0录一下昨天的午饭');
      expect(ctrl.selection.baseOffset, '我想记 $chip0'.length);
      expect(api.chatCalls, isEmpty);
      expect(_k('ai-pending-doc-0'), findsOneWidget);
      expect(find.byTooltip('移除图片'), findsOneWidget);

      // 替换：只换文字，附件原样保留，仍然不发送。
      final chip1 = kChatSceneChips[1].prompt;
      await _openPlusPanel(tester);
      await _tapInPlus(tester, 'ai-scene-chip-1');
      await tester.pumpAndSettle();
      await tester.tap(_k('ai-scene-replace'));
      await tester.pumpAndSettle();
      expect(ctrl.text, chip1);
      expect(api.chatCalls, isEmpty);
      expect(_k('ai-pending-doc-0'), findsOneWidget);
      expect(find.byTooltip('移除图片'), findsOneWidget);

      // 只有点发送才发起请求，并携带此刻的图片/文档快照。
      final sendButton = tester.widget<IconButton>(_k('ai-chat-send'));
      expect(sendButton.onPressed, isNotNull);
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.chatCalls, hasLength(1));
      final call = api.chatCalls.single;
      expect(call['message'], chip1);
      expect(call['conversation_id'], 'conv-1');
      expect(call['images'], <String>['https://img.test/1.png']);
      expect(call['documents'], <Map<String, dynamic>>[
        {'name': '账单.pdf', 'text': '本月餐饮 1200 元'},
      ]);
      // 发送后草稿附件被消费。
      expect(_k('ai-pending-doc-0'), findsNothing);
      expect(find.byTooltip('移除图片'), findsNothing);

      await _disposeTree(tester);
    });

    testWidgets('空会话只保留少量可编辑示例：点示例/规划只填入并聚焦，不带附件也不发送', (tester) async {
      final api = _FakeA1A2Api();
      await _pumpChat(tester, api);
      expect(_k('ai-empty-state'), findsOneWidget);
      expect(_k('ai-empty-examples'), findsOneWidget);
      expect(_k('ai-scene-chips'), findsNothing, reason: '空会话不再常驻场景条');
      final ctrl = _inputController(tester);
      expect(ctrl.text, isEmpty);
      expect(kChatEmptyPrompts.length, lessThanOrEqualTo(4), reason: '少量示例');
      expect(find.byType(ActionChip), findsNWidgets(kChatEmptyPrompts.length + kChatPlanPrompts.length));

      // 点第一条示例：只填入 + 聚焦，不发送、不离开空会话。
      final example = _k('ai-empty-prompt-0');
      await tester.ensureVisible(example);
      await tester.pumpAndSettle();
      await tester.tap(example);
      await tester.pumpAndSettle();
      expect(ctrl.text, kChatEmptyPrompts.first.text);
      expect(_inputFocusNode(tester)?.hasFocus, isTrue);
      expect(api.chatCalls, isEmpty);
      expect(api.planCalls, isEmpty);
      expect(_k('ai-empty-state'), findsOneWidget, reason: '空会话示例保持可用，直到真正进入会话');

      // 已有文字时点规划：同样走冲突确认，替换后只留下可改的规划草稿。
      final plan = kChatPlanPrompts.first;
      final planChip = _k(plan.keyName);
      await tester.ensureVisible(planChip);
      await tester.pumpAndSettle();
      await tester.tap(planChip);
      await tester.pumpAndSettle();
      expect(_k('ai-scene-conflict-dialog'), findsOneWidget);
      await tester.tap(_k('ai-scene-replace'));
      await tester.pumpAndSettle();
      expect(ctrl.text, plan.goal);
      expect(_k('ai-draft-plan-chip'), findsOneWidget);
      expect(find.textContaining(plan.label), findsWidgets);
      expect(api.planCalls, isEmpty);
      expect(api.chatCalls, isEmpty);

      // 换普通场景模板 → 规划标记被清掉，仍是草稿。
      await _openPlusPanel(tester);
      await _tapInPlus(tester, 'ai-scene-chip-2');
      await tester.pumpAndSettle();
      await tester.tap(_k('ai-scene-replace'));
      await tester.pumpAndSettle();
      expect(ctrl.text, kChatSceneChips[2].prompt);
      expect(_k('ai-draft-plan-chip'), findsNothing);
      expect(api.planCalls, isEmpty);
      expect(api.chatCalls, isEmpty);

      // 点发送后按普通聊天路径发出（不误走规划接口）。
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.chatCalls, hasLength(1));
      expect(api.chatCalls.single['message'], kChatSceneChips[2].prompt);
      expect(api.planCalls, isEmpty);
      expect(_k('ai-empty-state'), findsNothing, reason: '进入会话后移除空态/示例');

      await _disposeTree(tester);
    });

    testWidgets('规划草稿可直接发送：发送才走 /api/ai/plan 且不带待发图片文档', (tester) async {
      final api = _FakeA1A2Api();
      await _pumpChat(tester, api);
      final plan = kChatPlanPrompts.first;
      final planChip = _k(plan.keyName);
      await tester.ensureVisible(planChip);
      await tester.pumpAndSettle();
      await tester.tap(planChip);
      await tester.pumpAndSettle();
      final ctrl = _inputController(tester);
      expect(ctrl.text, plan.goal);
      expect(api.planCalls, isEmpty);
      await tester.enterText(_k(_inputKey), '${plan.goal}（周末想休息半天）');
      await tester.pump();
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.planCalls, hasLength(1));
      expect(api.planCalls.single['goal'], '${plan.goal}（周末想休息半天）');
      expect(api.planCalls.single['scene'], plan.scene);
      expect(api.chatCalls, isEmpty);

      await _disposeTree(tester);
    });
  });

  group('A2 附件任务与会话/成员/草稿代际绑定', () {
    testWidgets('文档解析中显示进度、可取消且禁止发送；取消后旧回调成功/失败都无效', (tester) async {
      final api = _FakeA1A2Api()..delayExtract = true;
      await _pumpChat(tester, api);
      await _startPasteDoc(tester);
      expect(api.extractCalls, hasLength(1));
      expect(api.extractCalls.single['text'], '本月餐饮 1200 元');
      expect(_k('ai-pending-doc-loading'), findsOneWidget);
      expect(_k('ai-doc-parse-progress'), findsOneWidget);
      expect(_k('ai-cancel-doc-parse'), findsOneWidget);
      expect(find.textContaining('正在解析文档'), findsOneWidget);

      // 解析中输入文字也不能发送：未完成附件不得被当作已发送。
      await tester.enterText(_k(_inputKey), '先别发，文档还在解析');
      await tester.pump();
      expect(
        tester.widget<IconButton>(_k('ai-chat-send')).onPressed,
        isNull,
        reason: '文档解析未完成时发送按钮必须禁用',
      );
      expect(api.chatCalls, isEmpty);

      // 取消：进度与忙碌态立即消失，输入文字保留，发送恢复可用。
      await tester.tap(_k('ai-cancel-doc-parse'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(_k('ai-doc-parse-progress'), findsNothing);
      expect(_k('ai-cancel-doc-parse'), findsNothing);
      expect(find.textContaining('已取消文档解析'), findsOneWidget);
      expect(_inputController(tester).text, '先别发，文档还在解析');
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNotNull);
      await _clearSnackBars(tester);

      // 旧任务稍后成功返回：不得补写进待发文档，也不得改动忙碌状态。
      api.extractGates.single.complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': '旧文档',
        'text': '旧任务内容',
        'chars': 5,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-0'), findsNothing, reason: '已取消的旧解析回包不得写入附件');
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(find.text('旧文档'), findsNothing);

      // 再取消一次，旧任务以异常收尾：不得弹出「文档解析失败」。
      await _startPasteDoc(tester, name: '第二份.pdf', text: '第二份内容');
      expect(api.extractGates, hasLength(2));
      await tester.tap(_k('ai-cancel-doc-parse'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await _clearSnackBars(tester);
      api.extractGates[1].completeError(StateError('旧任务失败'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('文档解析失败'), findsNothing);
      expect(_k('ai-pending-doc-0'), findsNothing);
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNotNull);

      // 发送：请求里不能带任何已取消的旧文档。
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.chatCalls, hasLength(1));
      expect(api.chatCalls.single['documents'], isNull);
      expect(api.chatCalls.single['message'], '先别发，文档还在解析');

      await _disposeTree(tester);
    });

    testWidgets('新建对话使旧解析失效：旧回调不写入新会话、不清空忙碌态，新首条消息不夹带旧文档', (tester) async {
      final api = _FakeA1A2Api()..delayExtract = true;
      api.conversations = [
        {'conversation_id': 'conv-1', 'title': '旧会话', 'message_count': 2, 'last_at': '2026-12-21T10:00:00Z'},
      ];
      api.conversationsById['conv-1'] = _msgs('旧');
      await _pumpChat(tester, api, conversationId: 'conv-1', messages: _msgs('旧'));
      await _startPasteDoc(tester);
      expect(_k('ai-pending-doc-loading'), findsOneWidget);

      await tester.tap(_k('ai-chat-new'));
      await tester.pumpAndSettle();
      expect(_k('ai-empty-state'), findsOneWidget);
      expect(_k('ai-pending-doc-loading'), findsNothing, reason: '新建对话后旧会话的解析进度不得残留');
      expect(_k('ai-cancel-doc-parse'), findsNothing);

      // 旧回调晚到：成功也不得把旧文档塞进新会话。
      api.extractGates.single.complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': '旧文档',
        'text': '旧任务内容',
        'chars': 5,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-0'), findsNothing);
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(_k('ai-empty-state'), findsOneWidget);
      expect(find.textContaining('旧文档'), findsNothing);

      await tester.enterText(_k(_inputKey), '新会话提问');
      await tester.pump();
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.chatCalls, hasLength(1));
      expect(api.chatCalls.single['conversation_id'], isNull);
      expect(api.chatCalls.single['message'], '新会话提问');
      expect(api.chatCalls.single['documents'], isNull, reason: '旧会话文档不能被新会话首条消息带上');

      await _disposeTree(tester);
    });

    testWidgets('切换会话后旧解析不能写入新会话附件，也不能清掉新会话自己的解析忙碌态', (tester) async {
      final api = _FakeA1A2Api()
        ..delayExtract = true
        ..conversations = [
          {'conversation_id': 'conv-a', 'title': '会话 A', 'message_count': 2, 'last_at': '2026-12-21T10:00:00Z'},
          {'conversation_id': 'conv-b', 'title': '会话 B', 'message_count': 2, 'last_at': '2026-12-21T09:00:00Z'},
        ];
      api.conversationsById['conv-a'] = _msgs('A');
      api.conversationsById['conv-b'] = _msgs('B');
      await _pumpChat(tester, api, conversationId: 'conv-a', messages: _msgs('A'));

      // 在 A 里开始解析文档（延迟）。
      await _startPasteDoc(tester, name: 'A 的文档.pdf', text: 'A 会话的文档内容');
      expect(api.extractGates, hasLength(1));
      expect(_k('ai-pending-doc-loading'), findsOneWidget);

      // 切到 B（抽屉）：A 的解析进度不残留，B 里没有 A 的附件。
      await _switchToConversation(tester, 'conv-b');
      expect(find.textContaining('B的历史提问'), findsOneWidget);
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(_k('ai-pending-doc-0'), findsNothing);

      // 在 B 里再发起一个新的解析任务（同样延迟）。
      await _startPasteDoc(tester, name: 'B 的文档.pdf', text: 'B 会话的文档内容');
      expect(api.extractGates, hasLength(2));
      expect(_k('ai-pending-doc-loading'), findsOneWidget);

      // A 的旧任务后到（成功）：不得写入 B 的待发附件，也不得提前结束 B 新任务的进度。
      api.extractGates[0].complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': 'A 的旧文档',
        'text': '旧任务内容',
        'chars': 5,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-0'), findsNothing, reason: '旧会话回调不得写入新会话附件');
      expect(_k('ai-pending-doc-loading'), findsOneWidget, reason: '旧回调不得清掉新任务的忙碌态');
      expect(_k('ai-doc-parse-progress'), findsOneWidget);
      expect(
        tester.widget<IconButton>(_k('ai-chat-send')).onPressed,
        isNull,
        reason: 'B 的新文档仍在解析中，发送保持禁用',
      );

      // 新任务完成：只留下新会话自己的文档。
      api.extractGates[1].complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': 'B 的新文档',
        'text': 'B 会话的文档内容',
        'chars': 9,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(_k('ai-pending-doc-0'), findsOneWidget);
      expect(find.text('B 的新文档'), findsOneWidget);
      expect(find.text('A 的文档'), findsNothing);

      await _disposeTree(tester);
    });

    testWidgets('切换成员使旧解析失效：旧成员回包不落入新成员草稿也不清掉新任务状态', (tester) async {
      final api = _FakeA1A2Api()..delayExtract = true;
      _useSurface(tester, const Size(430, 900));
      SharedPreferences.setMockInitialValues(<String, Object>{
        'ai_chat_onboarding_seen': true,
        'ai_last_conv_id': 'conv-1',
        'ai_last_messages': jsonEncode(_msgs('A')),
      });
      final state = _FakeA1A2State(api);
      await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
      await tester.pumpAndSettle();

      await _startPasteDoc(tester, name: '爸爸的文档.pdf', text: '爸爸的文档内容');
      expect(api.extractGates, hasLength(1));
      expect(_k('ai-pending-doc-loading'), findsOneWidget);
      await tester.enterText(_k(_inputKey), '爸爸还没发出去的草稿');
      await tester.pump();

      // 切成员：旧成员的在途解析、进度与草稿都不得带入新成员。
      state.switchMember({'id': 'm2', 'name': '妈妈'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(_k('ai-doc-parse-progress'), findsNothing);
      expect(_k('ai-cancel-doc-parse'), findsNothing);
      expect(_inputController(tester).text, isEmpty);

      // 新成员开始自己的解析任务。
      await _startPasteDoc(tester, name: '妈妈的文档.pdf', text: '妈妈的文档内容');
      expect(api.extractGates, hasLength(2));
      expect(_k('ai-pending-doc-loading'), findsOneWidget);

      // 爸爸的旧任务后到：不能变成妈妈的附件，也不能提前结束妈妈的解析状态。
      api.extractGates[0].complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': '爸爸的旧文档',
        'text': '旧成员内容',
        'chars': 5,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-0'), findsNothing);
      expect(_k('ai-pending-doc-loading'), findsOneWidget, reason: '旧成员回调不得改新成员忙碌状态');
      expect(find.text('爸爸的文档'), findsNothing);
      expect(find.text('爸爸的旧文档'), findsNothing);

      api.extractGates[1].complete(<String, dynamic>{
        'ok': true,
        'kind': 'text',
        'title': '妈妈的新文档',
        'text': '妈妈文档内容',
        'chars': 7,
        'truncated': false,
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(find.text('妈妈的新文档'), findsOneWidget);
      expect(find.text('爸爸的旧文档'), findsNothing);

      await _disposeTree(tester);
    });

    testWidgets('退出页面后在途解析/上传回包不再触发报错、快照或 setState', (tester) async {
      final api = _FakeA1A2Api()
        ..delayExtract = true
        ..delayUpload = true;
      // 第一段：文档解析在途时退出页面，旧失败回调不得报错/重建界面。
      await _pumpChat(tester, api);
      await _startPasteDoc(tester);
      expect(api.extractGates, hasLength(1));
      expect(_k('ai-pending-doc-loading'), findsOneWidget);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump(const Duration(milliseconds: 50));
      expect(_k('ai-pending-doc-loading'), findsNothing);
      expect(tester.takeException(), isNull);
      api.extractGates.single.completeError(StateError('退出后的旧失败'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.byType(AiChatPage), findsNothing);
      expect(find.byKey(const ValueKey<String>('ai-pending-doc-0')), findsNothing);

      // 第二段：重新进入新页面，图片上传在途时退出；旧成功回调不得写入或报错。
      await _pumpChat(tester, api);
      await _startPickGallery(tester);
      expect(api.uploadGates, hasLength(1));
      expect(_k('ai-cancel-image-upload'), findsOneWidget);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump(const Duration(milliseconds: 50));
      api.uploadGates.single.complete(<String, dynamic>{
        'url': 'https://img.test/late.png',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.byType(AiChatPage), findsNothing);
      expect(find.byTooltip('移除图片'), findsNothing);

      await _disposeTree(tester);
    });

    testWidgets('图片上传取消：旧上传成功不补图，新上传成功才出现并可发送', (tester) async {
      final api = _FakeA1A2Api()..delayUpload = true;
      await _pumpChat(tester, api);
      await _startPickGallery(tester);
      expect(picker.pickCount, 1);
      expect(api.uploadCalls, hasLength(1));
      expect(_k('ai-cancel-image-upload'), findsOneWidget);
      // 上传中发送按钮禁用（即使输入了文字）。
      await tester.enterText(_k(_inputKey), '带图的问题');
      await tester.pump();
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNull);

      // 取消：忙着上传的缩略图与取消入口消失，文字保留，发送恢复。
      await tester.tap(_k('ai-cancel-image-upload'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_k('ai-cancel-image-upload'), findsNothing);
      expect(find.byTooltip('移除图片'), findsNothing);
      expect(find.textContaining('已取消图片上传'), findsOneWidget);
      expect(_inputController(tester).text, '带图的问题');
      await _clearSnackBars(tester);
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNotNull);

      // 旧上传稍后成功：不得补写缩略图。
      api.uploadGates[0].complete(<String, dynamic>{
        'url': 'https://img.test/old.png',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-cancel-image-upload'), findsNothing);
      expect(find.byTooltip('移除图片'), findsNothing);
      expect(api.uploadCalls, hasLength(1));

      // 第二次选择：新上传被挂起，成功后缩略图才出现。
      await _startPickGallery(tester);
      expect(picker.pickCount, 2);
      expect(api.uploadGates, hasLength(2));
      expect(_k('ai-cancel-image-upload'), findsOneWidget);
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNull);
      api.uploadGates[1].complete(<String, dynamic>{
        'url': 'https://img.test/new.png',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-cancel-image-upload'), findsNothing);
      expect(find.byTooltip('移除图片'), findsOneWidget);

      // 发送请求只带新图片。
      await tester.tap(_k('ai-chat-send'));
      await tester.pumpAndSettle();
      expect(api.chatCalls, hasLength(1));
      expect(api.chatCalls.single['images'], <String>['https://img.test/new.png']);
      expect(api.chatCalls.single['message'], '带图的问题');

      await _disposeTree(tester);
    });

    testWidgets('图片上传取消：旧任务稍后失败不报旧错、不清新上传忙碌态', (tester) async {
      final api = _FakeA1A2Api()..delayUpload = true;
      await _pumpChat(tester, api);
      await _startPickGallery(tester);
      expect(picker.pickCount, 1);
      expect(api.uploadGates, hasLength(1));
      await tester.tap(_k('ai-cancel-image-upload'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_k('ai-cancel-image-upload'), findsNothing);
      await _clearSnackBars(tester);

      // 取消后马上开启第二次上传：旧任务仍挂起，新任务成为当前忙碌任务。
      await _startPickGallery(tester);
      expect(picker.pickCount, 2);
      expect(api.uploadGates, hasLength(2));
      expect(_k('ai-cancel-image-upload'), findsOneWidget);

      // 旧任务此时失败：不得清掉新上传忙碌态、不得报旧错误。
      api.uploadGates[0].completeError(StateError('旧上传超时'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-cancel-image-upload'), findsOneWidget, reason: '旧上传回调不得清掉新上传忙碌态');
      expect(find.textContaining('图片上传失败'), findsNothing);
      expect(find.textContaining('旧上传超时'), findsNothing);
      expect(tester.widget<IconButton>(_k('ai-chat-send')).onPressed, isNull);

      // 新任务成功：缩略图出现。
      api.uploadGates[1].complete(<String, dynamic>{
        'url': 'https://img.test/new2.png',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(_k('ai-cancel-image-upload'), findsNothing);
      expect(find.byTooltip('移除图片'), findsOneWidget);

      await _disposeTree(tester);
    });
  });

  group('会话切换/刷新竞态与草稿范围', () {
    testWidgets('手动刷新期间切换会话：旧刷新成功或失败回包都不得覆盖新选中的会话或写入错误', (tester) async {
      final api = _FakeA1A2Api()
        ..conversations = [
          {'conversation_id': 'conv-a', 'title': '会话 A', 'message_count': 2, 'last_at': '2026-12-21T10:00:00Z'},
          {'conversation_id': 'conv-b', 'title': '会话 B', 'message_count': 2, 'last_at': '2026-12-21T09:00:00Z'},
        ];
      api.conversationsById['conv-a'] = _msgs('A');
      api.conversationsById['conv-b'] = _msgs('B');
      // 首次加载的列表立即返回，避免阻塞启动。
      await _pumpChat(tester, api, conversationId: 'conv-a', messages: _msgs('A'));
      expect(api.listConvGates, isEmpty);
      api.delayListConversations = true;

      // 1) 成功回包过期。
      await _openMoreAndTap(tester, 'ai-chat-refresh');
      expect(api.listConvGates, hasLength(1), reason: '更多 → 手动刷新应开始拉取会话列表');
      await _switchToConversation(tester, 'conv-b');
      expect(find.textContaining('B的历史提问'), findsOneWidget);

      api.listConvGates[0].complete(api.conversationsResponse());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('B的历史提问'), findsOneWidget, reason: '旧刷新回包不得覆盖新选中的会话');
      expect(find.textContaining('A的历史提问'), findsNothing);
      expect(api.getConversationCalls, <String>['conv-b'], reason: '旧刷新不得把 A 再拉回来');

      // 2) 失败回包过期：新会话里不得出现「刷新失败」。
      await _switchToConversation(tester, 'conv-a');
      expect(find.textContaining('A的历史提问'), findsOneWidget);
      await _openMoreAndTap(tester, 'ai-chat-refresh');
      expect(api.listConvGates, hasLength(2));
      await _switchToConversation(tester, 'conv-b');
      api.listConvGates[1].completeError(StateError('网络断开'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('刷新失败'), findsNothing);
      expect(find.textContaining('网络断开'), findsNothing);
      expect(find.textContaining('B的历史提问'), findsOneWidget);
      // 新会话自己的加载已结束，刷新入口仍可用（旧刷新没有改坏 loading）。
      await tester.tap(_k('ai-chat-more-btn'));
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(_k('ai-chat-refresh')).enabled, isTrue);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await _disposeTree(tester);
    });

    testWidgets('连续切会话：先发后到的旧会话读取不覆盖后选中的会话，且加载状态最终恢复', (tester) async {
      final api = _FakeA1A2Api()
        ..delayGetConversation = true
        ..conversations = [
          {'conversation_id': 'conv-a', 'title': '会话 A', 'message_count': 2, 'last_at': '2026-12-21T10:00:00Z'},
          {'conversation_id': 'conv-b', 'title': '会话 B', 'message_count': 2, 'last_at': '2026-12-21T09:00:00Z'},
        ];
      api.conversationsById['conv-a'] = _msgs('A');
      api.conversationsById['conv-b'] = _msgs('B');
      await _pumpChat(tester, api, conversationId: 'conv-a', messages: _msgs('A'));

      // 选 B（读取挂起），紧接着改选 A（读取也挂起）。
      await _switchToConversation(tester, 'conv-b');
      expect(api.getConversationGates, hasLength(1));
      await _switchToConversation(tester, 'conv-a');
      expect(api.getConversationGates, hasLength(2));

      // 后选的 A 先返回 → 展示 A；先选的 B 后返回 → 不得把界面改回 B。
      api.getConversationGates[1].complete(_msgs('A2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('A2的历史提问'), findsOneWidget);
      api.getConversationGates[0].complete(_msgs('B2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('A2的历史提问'), findsOneWidget, reason: '后选中的会话不能被先发后到的旧回包覆盖');
      expect(find.textContaining('B2的历史提问'), findsNothing);

      // loading 最终为 false：刷新入口可用（若旧回调错误地复位/保持 loading 这里会失败）。
      await tester.tap(_k('ai-chat-more-btn'));
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(_k('ai-chat-refresh')).enabled, isTrue);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await _disposeTree(tester);
    });

    testWidgets('文字草稿：开面板/切模式保留，切会话/新建/切成员清空以免旧会话文字发进新会话', (tester) async {
      final api = _FakeA1A2Api()
        ..conversations = [
          {'conversation_id': 'conv-a', 'title': '会话 A', 'message_count': 2, 'last_at': '2026-12-21T10:00:00Z'},
          {'conversation_id': 'conv-b', 'title': '会话 B', 'message_count': 2, 'last_at': '2026-12-21T09:00:00Z'},
        ];
      api.conversationsById['conv-a'] = _msgs('A');
      api.conversationsById['conv-b'] = _msgs('B');
      _useSurface(tester, const Size(430, 900));
      SharedPreferences.setMockInitialValues(<String, Object>{
        'ai_chat_onboarding_seen': true,
        'ai_last_conv_id': 'conv-a',
        'ai_last_messages': jsonEncode(_msgs('A')),
      });
      final state = _FakeA1A2State(api);
      await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
      await tester.pumpAndSettle();
      final ctrl = _inputController(tester);

      await tester.enterText(_k(_inputKey), 'A 会话的草稿');
      await tester.pump();
      expect(ctrl.text, 'A 会话的草稿');

      // 打开「＋」面板再关闭：草稿保留。
      await _openPlusPanel(tester);
      Navigator.of(tester.element(_k('ai-plus-panel'))).pop();
      await tester.pumpAndSettle();
      expect(ctrl.text, 'A 会话的草稿');

      // 打开模式弹层再关闭：草稿保留。
      await tester.tap(_k('ai-mode-title'));
      await tester.pumpAndSettle();
      expect(_k('ai-mode-sheet'), findsOneWidget);
      Navigator.of(tester.element(_k('ai-mode-sheet'))).pop();
      await tester.pumpAndSettle();
      expect(ctrl.text, 'A 会话的草稿', reason: '切模式/开关弹层不得清空草稿');

      // 切到会话 B：A 的未发文字不得带入 B。
      await _switchToConversation(tester, 'conv-b');
      expect(ctrl.text, isEmpty);
      expect(find.textContaining('B的历史提问'), findsOneWidget);

      // 新建对话：清空当前草稿。
      await tester.enterText(_k(_inputKey), 'B 会话的草稿');
      await tester.pump();
      await tester.tap(_k('ai-chat-new'));
      await tester.pumpAndSettle();
      expect(ctrl.text, isEmpty);
      expect(_k('ai-empty-state'), findsOneWidget);

      // 切成员：清空当前草稿。
      await tester.enterText(_k(_inputKey), '爸爸的草稿');
      await tester.pump();
      state.switchMember({'id': 'm2', 'name': '妈妈'});
      await tester.pump();
      expect(ctrl.text, isEmpty, reason: '切成员后旧成员的未发文字不得带入新成员');

      await _disposeTree(tester);
    });
  });
}
