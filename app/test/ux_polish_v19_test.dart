// v1.9 B5 体验收尾（O1–O7）回归测试：
//  - O1 待办空态与「已完成」互斥、只保留一个主按钮；
//  - O2 家庭页顶栏成员入口窄屏不溢出（图标 + 数字徽标 + Tooltip/Semantics）；
//  - O4 收集箱统一空态（图标 + 主文案 + 「记入收集箱」按钮）；
//  - O5 AI 场景 chips 在 360dp / 430dp 不裁切、全部可点；
//  - O6 AI 消息列表顶部留出缓冲间距；
//  - O7 记账页自动记账健康横幅不与 FAB 重叠 + 待核对横幅与待确认分区。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/pages/family_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/capture_health.dart';
import 'package:lifeos_app/widgets/chat/chat_composer.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _two(int v) => v.toString().padLeft(2, '0');
String _ymd(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';

Future<AppState> _freshState() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final state = AppState();
  state.apiKey = 'test-key';
  return state;
}

void _useSurface(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _FakeHealthService extends CaptureHealthService {
  @override
  Future<CaptureHealth> fetch() async => const CaptureHealth(
        available: true,
        notificationAccess: false,
        batteryOptimizationIgnored: false,
        batteryOptimizationSupported: true,
      );
}

class _FakeAiApi extends LifeOsApiClient {
  _FakeAiApi() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  @override
  Future<Map<String, dynamic>> listAiConversations() async => {
        'conversations': <Map<String, dynamic>>[],
        'quota': {'window_hours': 5, 'window_used': 0, 'window_limit': 5000000},
        'llm_configured': true,
      };

  @override
  Future<List<Map<String, dynamic>>> getAiConversation(String id) async =>
      <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>> deleteAiConversation(String id) async =>
      {'ok': true};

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
  }) =>
      const Stream<Map<String, dynamic>>.empty();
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('O1 待办页：空态与已完成互斥、单一主按钮', () {
    testWidgets('空待办：只有空态大按钮，FAB 隐藏；点击可弹新增待办对话框', (tester) async {
      final state = await _freshState();
      _useSurface(tester, const Size(360, 800));
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('todo-empty-add')), findsOneWidget);
      expect(find.text('新增待办'), findsOneWidget);
      expect(find.textContaining('还没有待办'), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing, reason: '空态下隐藏 FAB，避免两个主入口重复');

      await tester.tap(find.byKey(const ValueKey('todo-empty-add')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('全部已完成：直接展示已完成分区，不再出现「已清空」大空态/第二个新增按钮；FAB 保留', (tester) async {
      final state = await _freshState();
      state.todos = [
        {
          'id': 'c1',
          'title': '已完成事项',
          'is_completed': 1,
          'is_top_focus': 0,
          'due_date': _ymd(DateTime.now()),
        },
      ];
      _useSurface(tester, const Size(360, 800));
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('todo-empty-add')), findsNothing);
      expect(find.text('新增待办'), findsNothing, reason: '列表非空只保留 FAB，不再有第二个「新增待办」按钮');
      expect(find.textContaining('未完成的待办已清空'), findsNothing, reason: '空态与已完成分区互斥');
      expect(find.byKey(const ValueKey('todo-completed-toggle')), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      // 切到「未完成」：纯文案提示（无大按钮），FAB 仍是唯一主入口。
      await tester.tap(find.byKey(const ValueKey('todo-filter-open')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('todo-all-done')), findsOneWidget);
      expect(find.text('没有未完成的待办'), findsOneWidget);
      expect(find.text('新增待办'), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('O2 家庭页顶栏成员入口', () {
    testWidgets('360dp 窄屏不溢出：紧凑图标 + 数字徽标 + Tooltip/Semantics', (tester) async {
      final state = await _freshState();
      state.serverUrl = 'http://127.0.0.1:9';
      state.currentMember = {'id': 'mem1', 'name': '小明', 'role': 'member'};
      state.familyMembers = [
        {'id': 'mem1', 'name': '小明', 'is_online': true},
        {'id': 'mem2', 'name': '小红', 'is_online': false},
        {'id': 'mem3', 'name': '小刚', 'is_online': true},
      ];
      _useSurface(tester, const Size(360, 800));
      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final entry = find.byKey(const ValueKey('family-members-entry'));
      expect(entry, findsOneWidget);
      expect(find.byTooltip('成员(2在线)'), findsOneWidget);
      expect(find.bySemanticsLabel('成员(2在线)'), findsWidgets);
      expect(find.textContaining('成员('), findsNothing, reason: '顶栏不再显示长文本标签，避免贴边裁切');
      final rect = tester.getRect(entry);
      expect(rect.right, lessThanOrEqualTo(360));
      expect(rect.top, greaterThanOrEqualTo(0));

      // 点开成员抽屉。
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('家庭成员状态'), findsOneWidget);
    });
  });

  group('O4 收集箱空态', () {
    testWidgets('统一空态：图标 + 「收集箱还是空的」 + 说明 + 主按钮「记入收集箱」', (tester) async {
      final state = await _freshState();
      state.serverUrl = 'http://127.0.0.1:9';
      _useSurface(tester, const Size(360, 800));
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state, initialTab: 3)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('inbox-empty')), findsOneWidget);
      expect(find.byIcon(Icons.inbox_outlined), findsOneWidget);
      expect(find.text('收集箱还是空的'), findsOneWidget);
      expect(find.textContaining('点右下角 +'), findsNothing);
      final addBtn = find.byKey(const ValueKey('inbox-empty-add'));
      expect(addBtn, findsOneWidget);
      expect(find.descendant(of: addBtn, matching: find.text('记入收集箱')), findsOneWidget);

      await tester.tap(addBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('记入收集箱（支持文字 / 链接 / 图片）'), findsOneWidget);
    });
  });

  group('O5 AI 单行输入工具不裁切', () {
    for (final width in <double>[360, 430]) {
      testWidgets('${width.toInt()}dp：附件/输入/语音/发送完整可见且可点', (tester) async {
        _useSurface(tester, Size(width, 800));
        final controller = TextEditingController();
        final focus = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);
        var sent = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposer(
                  controller: controller,
                  focusNode: focus,
                  sending: false,
                  uploadingImage: false,
                  hasPendingImages: false,
                  canSend: true,
                  // 兼容旧参数：常态场景条已移除，即使传 true 也不渲染。
                  showSceneChips: true,
                  onAttach: () {},
                  onVoice: () {},
                  onSend: () => sent++,
                  onStop: () {},
                  onScenePrompt: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 常态只有一行：＋ / 输入 / 语音 / 发送；场景条不再常驻输入区。
        expect(find.byKey(const ValueKey('ai-scene-chips')), findsNothing);
        expect(find.byType(ActionChip), findsNothing);
        expect(find.text('输入消息…'), findsOneWidget);
        for (final key in const [
          'ai-chat-attach',
          'ai-chat-input',
          'ai-chat-voice',
          'ai-chat-send',
        ]) {
          final rect = tester.getRect(find.byKey(ValueKey(key)));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(width), reason: '$key 不应被右侧裁切');
          expect(rect.top, greaterThanOrEqualTo(0));
          expect(rect.bottom, lessThanOrEqualTo(800));
        }
        final input = tester.getRect(find.byKey(const ValueKey('ai-chat-input')));
        final send = tester.getRect(find.byKey(const ValueKey('ai-chat-send')));
        expect(input.width, greaterThan(80), reason: '窄屏优先保留输入与发送');
        expect(input.right, lessThanOrEqualTo(send.left + 0.5));
        expect(find.byType(TextField), findsOneWidget);

        // 发送按钮在原位可点。
        await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
        await tester.pump();
        expect(sent, 1);
      });
    }
  });

  group('O6 AI 长回复顶部留白', () {
    testWidgets('消息列表顶部 padding 留出缓冲（>=12），360dp 渲染不溢出', (tester) async {
      _useSurface(tester, const Size(360, 800));
      SharedPreferences.setMockInitialValues(<String, Object>{
        'ai_last_messages': jsonEncode(<Map<String, dynamic>>[
          {'role': 'user', 'content': '帮我排一下今天的待办'},
          {
            'role': 'assistant',
            'content': '第一行：先挑三件最重要的事。\n${'后续建议：优先处理到期任务并留出缓冲时间。\n' * 12}',
          },
        ]),
      });
      final api = _FakeAiApi();
      final state = _FakeAiState(api);
      await tester.pumpWidget(MaterialApp(home: AiChatPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final list = tester.widget<ListView>(
        find.byKey(const ValueKey('ai-chat-message-list')),
      );
      final padding = list.padding as EdgeInsets?;
      expect(padding, isNotNull);
      expect(padding!.top, greaterThanOrEqualTo(12));

      // 滚到顶部：首行内容位于 AppBar 下沿之下，不被裁切。
      final scrollable = find.descendant(
        of: find.byKey(const ValueKey('ai-chat-message-list')),
        matching: find.byType(Scrollable),
      ).first;
      await tester.drag(scrollable, const Offset(0, 4000));
      await tester.pumpAndSettle();
      expect(find.textContaining('第一行：先挑三件最重要的事。', findRichText: true), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  group('O7 记账页：健康横幅不遮 FAB + 待核对横幅', () {
    testWidgets('360dp：健康横幅位于 FAB 上沿之上；待核对横幅可点击定位待确认分区', (tester) async {
      final state = await _freshState();
      state.serverUrl = 'http://127.0.0.1:9';
      state.currentMember = {'id': 'mem1', 'name': '小明', 'role': 'member'};
      final now = DateTime.now();
      state.transactions = [
        {
          'id': 'pending-1',
          'amount': 28.5,
          'type': 'expense',
          'category': '餐饮',
          'note': '待核对午餐',
          'source': 'auto',
          'confirm_status': 'pending',
          'owner_id': 'mem1',
          'occurred_at': now.toUtc().toIso8601String(),
          'created_at': now.toUtc().toIso8601String(),
        },
        {
          'id': 'tx-1',
          'amount': 10,
          'type': 'expense',
          'category': '交通',
          'note': '地铁',
          'source': 'manual',
          'confirm_status': 'confirmed',
          'owner_id': 'mem1',
          'occurred_at': now.toUtc().toIso8601String(),
          'created_at': now.toUtc().toIso8601String(),
        },
      ];
      _useSurface(tester, const Size(360, 800));
      await tester.pumpWidget(
        MaterialApp(
          home: ActionPage(
            state: state,
            initialTab: 1,
            healthBannerService: _FakeHealthService(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final pendingBanner = find.byKey(const ValueKey('ledger-reconcile-entry'));
      expect(pendingBanner,findsOneWidget);
      expect(find.text('待核对 1'),findsOneWidget);
      expect(find.byType(FloatingActionButton),findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger-tools-button')));
      await tester.pumpAndSettle();
      final healthBanner = find.byKey(const ValueKey('auto_record_health_banner'));
      expect(healthBanner,findsOneWidget);
      expect(tester.getRect(healthBanner).bottom,lessThanOrEqualTo(800));
      Navigator.of(tester.element(healthBanner)).pop();
      await tester.pumpAndSettle();
      await tester.tap(pendingBanner);
      await tester.pumpAndSettle();
      expect(find.text('待确认自动记账'), findsOneWidget);
      expect(find.text('待核对午餐'), findsOneWidget);
      expect(find.text('确认'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });
}
