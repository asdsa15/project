// 长辈简洁首页（§5.1）回归：大字换行、不缩小；办结常驻反馈；失败可「重试 / 稍后处理」。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/elder_mode_store.dart';
import 'package:lifeos_app/services/voice_input_service.dart';
import 'package:lifeos_app/widgets/elder_home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

const longTitle = '上午去社区卫生服务中心找王医生复诊并带上医保卡和最近三个月的检查报告';
const longMessage = '女儿说：明天上午九点半我来接您，先去社区医院拿检查结果，再一起去菜市场买点新鲜蔬菜和水果，不着急慢慢走。';

/// 可按需让待办/语音加待办失败一次或多次，失败后走真实 AppState 逻辑。
class _FlakyState extends AppState {
  int failToggles = 0;
  int failAddTodos = 0;

  @override
  Future<void> toggleTodo(Map<String, dynamic> todo) async {
    if (failToggles > 0) {
      failToggles--;
      throw StateError('offline');
    }
    return super.toggleTodo(todo);
  }

  @override
  Future<void> addTodo(
    String title, {
    bool isTopFocus = false,
    String? dueDate,
    String? courseId,
    String? goalId,
  }) async {
    if (failAddTodos > 0) {
      failAddTodos--;
      throw StateError('offline');
    }
    return super.addTodo(
      title,
      isTopFocus: isTopFocus,
      dueDate: dueDate,
      courseId: courseId,
      goalId: goalId,
    );
  }
}

class _FakeSpeechEngine implements SpeechEngine {
  SpeechEngineResultCallback? _onResult;
  bool _listening = false;

  @override
  bool get isSupported => true;

  @override
  bool get isAvailable => true;

  @override
  bool get isListening => _listening;

  @override
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  }) async => true;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) async {
    _listening = true;
    _onResult = onResult;
  }

  void emitFinal(String text) {
    _listening = false;
    _onResult?.call(text, true);
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {
    _listening = false;
  }
}

_FlakyState _seededState() {
  final now = DateTime.now();
  final today =
      '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
  final iso = now.toUtc().toIso8601String();
  final s = _FlakyState();
  s.currentMember = {'id': 'm1', 'name': '王阿姨'};
  s.todos = [
    {'id': 't1', 'title': '吃降压药', 'is_completed': 0, 'due_date': today},
    {'id': 't2', 'title': longTitle, 'is_completed': 0},
    {'id': 't3', 'title': '去菜市场买菜', 'is_completed': 0},
  ];
  s.messages = [
    {
      'id': 'msg1',
      'owner_id': 'm2',
      'author_name': '女儿',
      'content': longMessage,
      'created_at': iso,
    },
  ];
  return s;
}

void _useViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(360 * 3, 800 * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

Widget _harness({
  required AppState state,
  required ElderModeStore store,
  double textScale = 1.6,
  VoiceInputService? voice,
  Future<void> Function()? onRefresh,
}) {
  return MaterialApp(
    theme: ThemeData(
      useMaterial3: true,
      colorSchemeSeed: const Color(0xFF3A7BD5),
    ),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(
          body: ElderHomeView(
            state: state,
            store: store,
            voiceService: voice,
            onOpenSettings: () {},
            onRefresh: onRefresh,
            onQuickExpense: () {},
            onQuickTodo: () {},
            onUniversalScan: () {},
            // 关掉 AI 后仍应能手动办结待办。
            onOpenAi: null,
          ),
        ),
      ),
    ),
  );
}

Future<void> _show(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final defaultLauncher = ElderHomeView.urlLauncher;

  tearDown(() async {
    ElderHomeView.urlLauncher = defaultLauncher;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await ElderModeStore.instance.load();
  });

  testWidgets('360dp + 1.6 倍字号：长待办/长消息换行不溢出、文字不缩小；关 AI 仍能办结并常驻反馈', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _useViewport(tester);
    final state = _seededState();
    addTearDown(state.dispose);
    final store = ElderModeStore.forTest();
    addTearDown(store.dispose);
    await store.load();

    await tester.pumpWidget(_harness(state: state, store: store));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 分区命名按 §5.1：「今天要办」「联系家人」。
    expect(find.text('今天要办'), findsOneWidget);
    expect(find.text('联系家人'), findsOneWidget);

    // 放不下时换行，而不是把字缩小（页面里不再有 FittedBox 缩放）。
    expect(find.byType(FittedBox), findsNothing);
    for (final text in [longTitle, longMessage]) {
      final widget = tester.widget<Text>(find.text(text));
      expect(widget.maxLines, isNull);
      expect(widget.overflow, isNot(TextOverflow.ellipsis));
    }
    expect(tester.takeException(), isNull);

    // AI 入口关闭（onTap 为 null），但手动办结不受影响。
    final ai = find.byKey(const ValueKey('elder_action_ai'));
    expect(ai, findsOneWidget);
    expect(tester.widget<InkWell>(ai).onTap, isNull);

    final check = find.byKey(const ValueKey('elder_todo_check_t1'));
    await _show(tester, check);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'], 1);

    // 反馈常驻：不会被 4 秒的 SnackBar 计时器收走。
    expect(find.byKey(const ValueKey('elder_done_notice')), findsOneWidget);
    expect(find.text('已完成：吃降压药'), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    await tester.pumpAndSettle();
    expect(find.text('已完成：吃降压药'), findsOneWidget);
    expect(find.text('撤销'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('elder_done_undo')));
    await tester.pumpAndSettle();
    expect(state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'], 0);
    expect(find.byKey(const ValueKey('elder_done_notice')), findsNothing);
    expect(find.text('吃降压药'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('办结失败：失败卡给「重试 / 稍后处理」，重试成功，稍后处理可关闭', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _useViewport(tester);
    final state = _seededState();
    addTearDown(state.dispose);
    final store = ElderModeStore.forTest();
    addTearDown(store.dispose);
    await store.load();

    await tester.pumpWidget(_harness(state: state, store: store));
    await tester.pumpAndSettle();

    final check = find.byKey(const ValueKey('elder_todo_check_t1'));
    await _show(tester, check);

    // 第一次失败：状态不变，出现常驻失败卡。
    state.failToggles = 1;
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'], 0);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);
    expect(find.textContaining('没能办完「吃降压药」'), findsOneWidget);
    expect(find.byKey(const ValueKey('elder_failure_retry')), findsOneWidget);
    expect(find.byKey(const ValueKey('elder_failure_later')), findsOneWidget);
    expect(find.text('已完成：吃降压药'), findsNothing);

    // 失败卡固定顶部，向下滚动后仍然可见。
    await tester.drag(
      find.byKey(const ValueKey('elder_home_scroll')),
      const Offset(0, -600),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);

    // 重试成功：卡片消失，出现办结反馈。
    await tester.tap(find.byKey(const ValueKey('elder_failure_retry')));
    await tester.pumpAndSettle();
    expect(state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'], 1);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsNothing);
    expect(find.text('已完成：吃降压药'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 恢复原状后，再失败一次，选「稍后处理」：关掉卡片，不误报成功。
    await _show(tester, find.byKey(const ValueKey('elder_done_undo')));
    await tester.tap(find.byKey(const ValueKey('elder_done_undo')));
    await tester.pumpAndSettle();
    await _show(tester, check);
    state.failToggles = 1;
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('elder_failure_later')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('elder_failure_card')), findsNothing);
    expect(find.text('已完成：吃降压药'), findsNothing);
    expect(state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'], 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('刷新/拨号失败：都进入失败卡，可重试成功', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _useViewport(tester);
    final state = _seededState();
    addTearDown(state.dispose);
    final store = ElderModeStore.forTest();
    addTearDown(store.dispose);
    await store.addContact(name: '女儿', phone: '138 0013 8000');

    var refreshes = 0;
    Future<void> refresh() async {
      refreshes++;
      if (refreshes == 1) {
        // 与真实 _refresh 一致：失败不抛异常，只记在 syncErrors。
        state.syncErrors['todos'] = '网络暂不可用';
      } else {
        state.syncErrors.clear();
      }
    }

    var dialOk = false;
    final calls = <Uri>[];
    ElderHomeView.urlLauncher = (uri) async {
      calls.add(uri);
      return dialOk;
    };

    await tester.pumpWidget(
      _harness(state: state, store: store, textScale: 1.3, onRefresh: refresh),
    );
    await tester.pumpAndSettle();

    // 刷新失败 → 失败卡 → 重试成功清除。
    final refreshBtn = find.byKey(const ValueKey('elder_refresh'));
    await _show(tester, refreshBtn);
    await tester.tap(refreshBtn);
    await tester.pumpAndSettle();
    expect(refreshes, 1);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);
    expect(find.textContaining('有些内容还没刷新成功'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('elder_failure_retry')));
    await tester.pumpAndSettle();
    expect(refreshes, 2);
    expect(state.syncErrors, isEmpty);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsNothing);

    // 拨号失败：提示手动拨打客服电话 + 失败卡可重试。
    final contact = find.byKey(const ValueKey('elder_contact_0'));
    await _show(tester, contact);
    await tester.tap(contact);
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(calls.single.scheme, 'tel');
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);
    expect(find.textContaining('没能打开拨号'), findsOneWidget);
    expect(find.textContaining('13800138000'), findsWidgets);
    expect(find.byKey(const ValueKey('elder_failure_later')), findsOneWidget);

    dialOk = true;
    await tester.tap(find.byKey(const ValueKey('elder_failure_retry')));
    await tester.pumpAndSettle();
    expect(calls, hasLength(2));
    expect(find.byKey(const ValueKey('elder_failure_card')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('语音确认后「加为待办」失败：失败卡可重试，重试成功后写入并反馈', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _useViewport(tester);
    final state = _seededState();
    addTearDown(state.dispose);
    final store = ElderModeStore.forTest();
    addTearDown(store.dispose);
    await store.load();
    final engine = _FakeSpeechEngine();
    final voice = VoiceInputService(engine: engine);

    await tester.pumpWidget(_harness(state: state, store: store, voice: voice));
    await tester.pumpAndSettle();

    final voiceBtn = find.byKey(const ValueKey('elder_voice_button'));
    await _show(tester, voiceBtn);
    await tester.tap(voiceBtn);
    await tester.pump();
    await tester.pump();
    engine.emitFinal('明天买降压药');
    await tester.pumpAndSettle();
    expect(find.text('您说的是：'), findsOneWidget);

    // 第一次「加为待办」失败：不写入、关闭确认面板但保留失败卡。
    state.failAddTodos = 1;
    await tester.tap(find.byKey(const ValueKey('elder_voice_add_todo')));
    await tester.pumpAndSettle();
    expect(find.text('您说的是：'), findsNothing);
    expect(state.todos.any((t) => t['title'] == '明天买降压药'), isFalse);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsOneWidget);
    expect(find.textContaining('待办没有添加成功'), findsOneWidget);

    // 重试（顶部失败卡）→ 写入成功，卡片消失、出现完成反馈。
    await tester.tap(find.byKey(const ValueKey('elder_failure_retry')));
    await tester.pumpAndSettle();
    expect(state.todos.any((t) => t['title'] == '明天买降压药'), isTrue);
    expect(find.byKey(const ValueKey('elder_failure_card')), findsNothing);
    expect(find.textContaining('已添加待办：明天买降压药'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
