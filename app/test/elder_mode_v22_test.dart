// v2.2 P2 长辈简洁首页验收测试：
//  - ElderModeStore：默认关闭 / 开关持久化 / 联系人校验与规范化 / 增删改持久化 / 重新加载；
//  - ElderHomeView：360dp × 1.3 倍字号无溢出；问候/待办/消息/本月花费/联系人/动作按钮；
//    勾选待办走 AppState.toggleTodo（含撤销）；打开家人聊天推入 FamilyChatPage；
//    一键拨号走可注入 urlLauncher 捕获 tel: URI；无联系人提示去设置；刷新回调；
//  - 语音：假 SpeechEngine 识别出文字 → 确认面板 → 加为待办（写入 AppState.todos）/取消；
//    权限拒绝时给出友好降级提示且手动按钮仍可用；
//  - TodayPage 集成：默认标准首页（home_root）不变，开启后切换长辈首页，关闭恢复；刷新状态条仍工作；
//  - 设置页：开关 + 紧急联系人增删改校验；设置搜索可搜到「长辈简洁首页 / 紧急联系人 / 一键联系」。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_chat_page.dart';
import 'package:lifeos_app/pages/settings/appearance_home_settings_page.dart';
import 'package:lifeos_app/pages/settings/settings_search_page.dart';
import 'package:lifeos_app/pages/today_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/elder_mode_store.dart';
import 'package:lifeos_app/services/voice_input_service.dart';
import 'package:lifeos_app/widgets/elder_home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 可手动触发一次数据通知（不递增 uiRevision）的 AppState 测试替身，用于观察刷新状态条。
class _DataState extends AppState {
  void emitDataChange() => notifyListeners();
}

class _FakeSpeechEngine implements SpeechEngine {
  _FakeSpeechEngine({this.initOk = true, this.permission = true});

  final bool initOk;
  final bool permission;

  bool _listening = false;
  int listenCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  SpeechEngineResultCallback? _onResult;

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
  }) async {
    return initOk;
  }

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) async {
    listenCalls++;
    _listening = true;
    _onResult = onResult;
  }

  void emitPartial(String text) => _onResult?.call(text, false);

  void emitFinal(String text) {
    _listening = false;
    _onResult?.call(text, true);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _listening = false;
  }
}

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

AppState _seededState() {
  final s = AppState();
  final now = DateTime.now();
  final today = _day(now);
  final nowIso = now.toUtc().toIso8601String();
  s.currentMember = {'id': 'm1', 'name': '王阿姨'};
  s.todos = [
    {
      'id': 't1',
      'title': '吃降压药',
      'is_completed': 0,
      'due_date': today,
    },
    {
      'id': 't2',
      'title': '给花浇水',
      'is_completed': 0,
    },
    {
      'id': 't3',
      'title': '去菜市场买菜',
      'is_completed': 0,
      'is_top_focus': 1,
      'note': '私密备注不应显示',
    },
    {
      'id': 't4',
      'title': '已经做完的事',
      'is_completed': 1,
    },
    {
      'id': 't5',
      'title': '已删除的待办',
      'is_completed': 0,
      'deleted_at': nowIso,
    },
  ];
  s.messages = [
    {
      'id': 'msg4',
      'owner_id': 'm2',
      'author_name': '女儿',
      'content': '更早的一条消息不展示',
      'created_at': '2020-01-01T00:00:00.000Z',
    },
    {
      'id': 'msg1',
      'owner_id': 'm2',
      'author_name': '女儿',
      'content': '晚上回家吃饭，路上慢一点',
      'created_at': nowIso,
    },
    {
      'id': 'msg2',
      'owner_id': 'm3',
      'author_name': '儿子',
      'content': '明天带您去公园',
      'created_at': nowIso,
    },
    {
      'id': 'msg3',
      'owner_id': 'm3',
      'author_name': '儿子',
      'content': '删除的消息不应出现',
      'deleted_at': nowIso,
      'created_at': nowIso,
    },
  ];
  s.transactions = [
    {
      'id': 'x1',
      'type': 'expense',
      'amount': 12.5,
      'category': '餐饮',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x2',
      'type': 'expense',
      'amount': 99.0,
      'category': '餐饮',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x3',
      'type': 'income',
      'amount': 100.0,
      'category': '工资',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x4',
      'type': 'expense',
      'amount': 50.0,
      'category': '餐饮',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'other',
    },
  ];
  return s;
}

void _useElderViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(360 * 3, 800 * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

Widget _elderHarness({
  required AppState state,
  required ElderModeStore store,
  VoiceInputService? voice,
  VoidCallback? onOpenSettings,
  VoidCallback? onOpenFamily,
  Future<void> Function()? onRefresh,
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onUniversalScan,
  VoidCallback? onOpenAi,
}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: const TextScaler.linear(1.3),
        ),
        child: Scaffold(
          body: ElderHomeView(
            state: state,
            store: store,
            voiceService: voice,
            onOpenSettings: onOpenSettings ?? () {},
            onOpenFamily: onOpenFamily,
            onRefresh: onRefresh,
            onQuickExpense: onQuickExpense,
            onQuickTodo: onQuickTodo,
            onUniversalScan: onUniversalScan,
            onOpenAi: onOpenAi,
          ),
        ),
      ),
    ),
  );
}

Future<void> _ensureVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final defaultLauncher = ElderHomeView.urlLauncher;

  tearDown(() async {
    // 恢复全局单例与静态拨号钩子，避免测试间串扰。
    ElderHomeView.urlLauncher = defaultLauncher;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await ElderModeStore.instance.load();
  });

  group('ElderModeStore（单元）', () {
    test('默认关闭、无联系人；setEnabled 持久化并可重新加载', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final store = ElderModeStore.forTest(prefs);
      addTearDown(store.dispose);

      expect(store.enabled, isFalse);
      expect(store.contacts, isEmpty);

      var notified = 0;
      store.addListener(() => notified++);
      await store.setEnabled(true);
      expect(store.enabled, isTrue);
      expect(notified, 1);
      expect(prefs.getBool(ElderModeStore.kEnabledKey), isTrue);

      // 重新加载（新实例，同一份 prefs）。
      final reloaded = ElderModeStore.forTest(prefs);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.enabled, isTrue);
      expect(reloaded.contacts, isEmpty);

      await store.setEnabled(false);
      expect(prefs.getBool(ElderModeStore.kEnabledKey), isFalse);
      await reloaded.load();
      expect(reloaded.enabled, isFalse);
    });

    test('联系人校验：空姓名 / 非法电话 / 太短太长都拒绝，合法号码规范化', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final store = ElderModeStore.forTest(prefs);
      addTearDown(store.dispose);
      await store.load();

      // 空姓名 / 全是空白。
      expect(await store.addContact(name: '', phone: '13800138000'), isNull);
      expect(await store.addContact(name: '   ', phone: '13800138000'), isNull);
      // 含字母 / 非法符号。
      expect(await store.addContact(name: '女儿', phone: '138abc'), isNull);
      expect(await store.addContact(name: '女儿', phone: '138#0013'), isNull);
      // 太短 / 太长。
      expect(await store.addContact(name: '女儿', phone: '1234'), isNull);
      expect(
        await store.addContact(name: '女儿', phone: '123456789012345678901'),
        isNull,
      );
      // 多个 + 号。
      expect(await store.addContact(name: '女儿', phone: '++8613800138000'), isNull);
      expect(store.contacts, isEmpty);
      expect(prefs.getString(ElderModeStore.kContactsKey), isNull);

      // 合法：去掉空格与 -，保留国家码 +。
      final c1 = await store.addContact(
        name: '  女儿 小芳 ',
        phone: '138 0013-8000',
      );
      expect(c1, isNotNull);
      expect(c1!.name, '女儿 小芳');
      expect(c1.phone, '13800138000');
      final c2 = await store.addContact(
        name: '儿子',
        phone: '+86 139-0000-0000',
      );
      expect(c2!.phone, '+8613900000000');
      expect(store.contacts.length, 2);

      // 持久化 JSON 已写入。
      final raw = prefs.getString(ElderModeStore.kContactsKey);
      expect(raw, isNotNull);
      final list = jsonDecode(raw!) as List;
      expect(list.length, 2);
      expect((list.first as Map)['phone'], '13800138000');
    });

    test('removeContact / updateContact 持久化，重载后可恢复；坏 JSON 不崩溃', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final store = ElderModeStore.forTest(prefs);
      addTearDown(store.dispose);
      await store.load();
      await store.addContact(name: '女儿', phone: '13800138000');
      await store.addContact(name: '儿子', phone: '13900000000');

      // 更新：越界 / 非法值均失败且不改动。
      expect(await store.updateContact(5, name: '谁'), isFalse);
      expect(await store.updateContact(0, phone: 'abc'), isFalse);
      expect(await store.updateContact(0, name: '  '), isFalse);
      expect(store.contacts[0].name, '女儿');

      expect(
        await store.updateContact(0, name: ' 大女儿 ', phone: '137-1111-2222'),
        isTrue,
      );
      expect(store.contacts[0].name, '大女儿');
      expect(store.contacts[0].phone, '13711112222');

      // 重载核对持久化。
      final reloaded = ElderModeStore.forTest(prefs);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      expect(reloaded.contacts.length, 2);
      expect(reloaded.contacts[0].name, '大女儿');
      expect(reloaded.contacts[0].phone, '13711112222');
      expect(reloaded.contacts[1].name, '儿子');

      // 删除 + 越界忽略。
      await store.removeContact(0);
      await store.removeContact(99);
      await store.removeContact(-1);
      expect(store.contacts.map((c) => c.name), ['儿子']);
      expect((jsonDecode(prefs.getString(ElderModeStore.kContactsKey)!) as List).length, 1);
      await reloaded.load();
      expect(reloaded.contacts.map((c) => c.name), ['儿子']);

      // 坏缓存行被跳过；非法 JSON 回落为空列表，不抛错。
      final bad = ElderModeStore.forTest(prefs);
      addTearDown(bad.dispose);
      await prefs.setString(ElderModeStore.kContactsKey, '{not json');
      await bad.load();
      expect(bad.contacts, isEmpty);
      await prefs.setString(
        ElderModeStore.kContactsKey,
        jsonEncode([
          {'name': '', 'phone': '13800138000'},
          {'name': '女儿', 'phone': 'bad'},
          {'name': '女儿', 'phone': '13800138000'},
          42,
        ]),
      );
      await bad.load();
      expect(bad.contacts, [const ElderContact(name: '女儿', phone: '13800138000')]);

      // 预置 prefs 直接加载。
      SharedPreferences.setMockInitialValues(<String, Object>{
        ElderModeStore.kEnabledKey: true,
        ElderModeStore.kContactsKey: jsonEncode([
          {'name': '老伴', 'phone': '13500000000'},
        ]),
      });
      final fresh = ElderModeStore.forTest();
      addTearDown(fresh.dispose);
      var events = 0;
      fresh.addListener(() => events++);
      await fresh.load();
      expect(fresh.enabled, isTrue);
      expect(fresh.contacts.single.name, '老伴');
      expect(events, 1);
      // 无变化再次加载不通知。
      await fresh.load();
      expect(events, 1);
    });
  });

  group('ElderHomeView（360×800，1.3 倍字号）', () {
    testWidgets('展示问候/待办/消息/本月花费/联系人，大按钮回调可用且无溢出', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.addContact(name: '女儿 小芳', phone: '13800138000');
      await store.addContact(name: '儿子', phone: '13900000000');

      var openSettings = 0;
      var refresh = 0;
      var expense = 0;
      var todo = 0;
      var scan = 0;
      var ai = 0;
      await tester.pumpWidget(
        _elderHarness(
          state: state,
          store: store,
          onOpenSettings: () => openSettings++,
          onRefresh: () async => refresh++,
          onQuickExpense: () => expense++,
          onQuickTodo: () => todo++,
          onUniversalScan: () => scan++,
          onOpenAi: () => ai++,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('elder_home_root')), findsOneWidget);
      // a. 问候 + 成员姓名 + 日期 + 地区。
      expect(find.textContaining('王阿姨'), findsOneWidget);
      expect(find.textContaining('好，王阿姨'), findsOneWidget);
      final now = DateTime.now();
      final weekday = const ['一', '二', '三', '四', '五', '六', '日'][now.weekday - 1];
      expect(
        find.text('今天 ${now.month}月${now.day}日 周$weekday'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('elder_home_region')), findsOneWidget);
      // b. 今天要做什么：只显示未完成且未删除的 3 条，不含敏感备注。
      expect(find.text('吃降压药'), findsOneWidget);
      expect(find.text('给花浇水'), findsOneWidget);
      expect(find.text('去菜市场买菜'), findsOneWidget);
      expect(find.text('已经做完的事'), findsNothing);
      expect(find.text('已删除的待办'), findsNothing);
      expect(find.textContaining('私密备注'), findsNothing);
      expect(find.text('今天没有待办，真好'), findsNothing);
      // c. 家里消息：最多 2 条最新，跳过已删除与更早消息。
      expect(find.text('明天带您去公园'), findsOneWidget);
      expect(find.text('晚上回家吃饭，路上慢一点'), findsOneWidget);
      expect(find.text('删除的消息不应出现'), findsNothing);
      expect(find.text('更早的一条消息不展示'), findsNothing);
      // 「儿子」既是消息发送者，也是下方联系人按钮上的名字。
      expect(find.text('儿子'), findsWidgets);
      // d. 本月花费：仅当前成员 confirmed expense 本月。
      expect(find.text('本月花了 ¥12.50'), findsOneWidget);
      // e. 一键联系：联系人按钮展示姓名与电话。
      await _ensureVisible(tester, find.byKey(const ValueKey('elder_contact_0')));
      expect(find.byKey(const ValueKey('elder_contact_0')), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_contact_1')), findsOneWidget);
      expect(find.text('女儿 小芳'), findsOneWidget);
      expect(find.text('13800138000'), findsOneWidget);

      // 大按钮回调。
      await _ensureVisible(tester, find.byKey(const ValueKey('elder_action_expense')));
      await tester.tap(find.byKey(const ValueKey('elder_action_expense')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('elder_action_todo')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('elder_action_scan')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('elder_action_ai')));
      await tester.pump();
      expect([expense, todo, scan, ai], [1, 1, 1, 1]);

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_refresh')));
      await tester.tap(find.byKey(const ValueKey('elder_refresh')));
      await tester.pump();
      expect(refresh, 1);

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_footer_settings')));
      await tester.tap(find.byKey(const ValueKey('elder_footer_settings')));
      await tester.pump();
      expect(openSettings, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('缺少成员/待办/消息时显示友好空状态与「您好」', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = AppState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      await tester.pumpWidget(_elderHarness(state: state, store: store));
      await tester.pumpAndSettle();

      expect(find.textContaining('您好'), findsOneWidget);
      expect(find.text('今天没有待办，真好'), findsOneWidget);
      expect(find.text('还没有家里消息，点下面按钮看看'), findsOneWidget);
      expect(find.text('本月花了 ¥0.00'), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_contacts_empty')), findsOneWidget);
      expect(find.text('还没有紧急联系人 · 去设置'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('勾选待办走 AppState.toggleTodo 并可从 SnackBar 撤销', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      await tester.pumpWidget(_elderHarness(state: state, store: store));
      await tester.pumpAndSettle();

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_todo_check_t1')));
      await tester.tap(find.byKey(const ValueKey('elder_todo_check_t1')));
      await tester.pumpAndSettle();

      expect(
        state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'],
        1,
      );
      expect(find.text('吃降压药'), findsNothing);
      expect(find.text('已完成：吃降压药'), findsOneWidget);

      // 撤销恢复原状。
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(
        state.todos.firstWhere((t) => t['id'] == 't1')['is_completed'],
        0,
      );
      expect(find.text('吃降压药'), findsOneWidget);
    });

    testWidgets('点「打开家人聊天」推入 FamilyChatPage，「刷新」回调可用', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      var refresh = 0;
      await tester.pumpWidget(
        _elderHarness(
          state: state,
          store: store,
          onRefresh: () async => refresh++,
        ),
      );
      await tester.pumpAndSettle();

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_open_chat')));
      await tester.tap(find.byKey(const ValueKey('elder_open_chat')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(FamilyChatPage), findsOneWidget);

      // 返回长辈首页并结束 FamilyChatPage 的轮询计时器。
      Navigator.of(tester.element(find.byType(FamilyChatPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(FamilyChatPage), findsNothing);
      expect(find.byKey(const ValueKey('elder_home_root')), findsOneWidget);

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_refresh')));
      await tester.tap(find.byKey(const ValueKey('elder_refresh')));
      await tester.pump();
      expect(refresh, 1);
    });

    testWidgets('点联系人用注入的 urlLauncher 拨号；失败时给出提示', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.addContact(name: '女儿', phone: '138 0013 8000');
      final original = ElderHomeView.urlLauncher;
      addTearDown(() => ElderHomeView.urlLauncher = original);
      final captured = <Uri>[];
      var result = true;
      ElderHomeView.urlLauncher = (uri) async {
        captured.add(uri);
        return result;
      };

      await tester.pumpWidget(_elderHarness(state: state, store: store));
      await tester.pumpAndSettle();

      await _ensureVisible(tester, find.byKey(const ValueKey('elder_contact_0')));
      await tester.tap(find.byKey(const ValueKey('elder_contact_0')));
      await tester.pumpAndSettle();
      expect(captured.length, 1);
      expect(captured.single.scheme, 'tel');
      expect(captured.single.toString(), 'tel:13800138000');

      // 拨号失败：提示手动拨打，不抛异常。
      result = false;
      await tester.tap(find.byKey(const ValueKey('elder_contact_0')));
      await tester.pumpAndSettle();
      expect(captured.length, 2);
      expect(find.textContaining('没能打开拨号'), findsOneWidget);
    });

    testWidgets('无联系人时显示去设置引导卡并触发回调', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      var openSettings = 0;
      await tester.pumpWidget(
        _elderHarness(
          state: state,
          store: store,
          onOpenSettings: () => openSettings++,
        ),
      );
      await tester.pumpAndSettle();

      final hint = find.byKey(const ValueKey('elder_contacts_empty'));
      await _ensureVisible(tester, hint);
      expect(hint, findsOneWidget);
      await tester.tap(hint);
      await tester.pump();
      expect(openSettings, 1);
    });
  });

  group('ElderHomeView 语音', () {
    testWidgets('识别出文字 → 确认面板（可编辑）→ 加为待办写入 AppState', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      final engine = _FakeSpeechEngine();
      final voice = VoiceInputService(engine: engine);

      await tester.pumpWidget(
        _elderHarness(state: state, store: store, voice: voice),
      );
      await tester.pumpAndSettle();

      final button = find.byKey(const ValueKey('elder_voice_button'));
      await _ensureVisible(tester, button);
      expect(find.text('说一句话'), findsOneWidget);
      await tester.tap(button);
      await tester.pump();
      await tester.pump();

      expect(engine.listenCalls, 1);
      expect(find.text('正在听，请说话…'), findsOneWidget);

      engine.emitPartial('明天买');
      await tester.pump();
      expect(find.byKey(const ValueKey('elder_voice_partial')), findsOneWidget);
      expect(find.textContaining('明天买'), findsOneWidget);

      engine.emitFinal('明天买降压药');
      await tester.pumpAndSettle();

      // 确认面板：大号可编辑输入框 + 两个大按钮。
      expect(find.text('您说的是：'), findsOneWidget);
      final field = find.byKey(const ValueKey('elder_voice_result_field'));
      expect(field, findsOneWidget);
      expect(
        tester.widget<TextField>(field).controller!.text,
        '明天买降压药',
      );
      expect(find.byKey(const ValueKey('elder_voice_add_todo')), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_voice_cancel')), findsOneWidget);

      // 面板里改一改再确认。
      await tester.enterText(field, '明天买降压药和蔬菜');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('elder_voice_add_todo')));
      await tester.pumpAndSettle();

      expect(find.text('您说的是：'), findsNothing);
      expect(
        state.todos.any((t) => t['title'] == '明天买降压药和蔬菜'),
        isTrue,
      );
      expect(find.text('已添加待办：明天买降压药和蔬菜'), findsOneWidget);
      // 新待办出现在首页列表里。
      expect(find.text('明天买降压药和蔬菜'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('确认面板点取消不添加待办；再次点按钮可停止听写', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      final engine = _FakeSpeechEngine();
      final voice = VoiceInputService(engine: engine);
      final before = state.todos.length;

      await tester.pumpWidget(
        _elderHarness(state: state, store: store, voice: voice),
      );
      await tester.pumpAndSettle();

      final button = find.byKey(const ValueKey('elder_voice_button'));
      await _ensureVisible(tester, button);
      await tester.tap(button);
      await tester.pump();
      await tester.pump();
      expect(find.text('正在听，请说话…'), findsOneWidget);

      engine.emitFinal('随便说点什么');
      await tester.pumpAndSettle();
      expect(find.text('您说的是：'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('elder_voice_cancel')));
      await tester.pumpAndSettle();
      await tester.pump();
      expect(find.text('您说的是：'), findsNothing);
      expect(state.todos.length, before);

      // 听写 → 再次点按钮停止，用已识别的部分文字弹出确认面板。
      await tester.tap(button);
      await tester.pump();
      await tester.pump();
      expect(engine.listenCalls, 2);
      expect(find.text('正在听，请说话…'), findsOneWidget);
      engine.emitPartial('关窗户');
      await tester.pump();
      expect(find.byKey(const ValueKey('elder_voice_partial')), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(engine.stopCalls, greaterThanOrEqualTo(1));
      expect(find.text('您说的是：'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('elder_voice_cancel')));
      await tester.pumpAndSettle();
      expect(state.todos.length, before);
    });

    testWidgets('权限被拒时显示友好降级提示，手动大按钮仍可用', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      final store = ElderModeStore.forTest();
      addTearDown(store.dispose);
      await store.load();
      final engine = _FakeSpeechEngine(initOk: false, permission: false);
      final voice = VoiceInputService(engine: engine);
      var expense = 0;

      await tester.pumpWidget(
        _elderHarness(
          state: state,
          store: store,
          voice: voice,
          onQuickExpense: () => expense++,
        ),
      );
      await tester.pumpAndSettle();

      final button = find.byKey(const ValueKey('elder_voice_button'));
      await _ensureVisible(tester, button);
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('elder_voice_notice')), findsOneWidget);
      expect(find.textContaining('语音暂不可用'), findsWidgets);
      expect(find.textContaining('麦克风权限'), findsWidgets);
      expect(find.text('正在听，请说话…'), findsNothing);

      // 手动按钮不受影响。
      await _ensureVisible(tester, find.byKey(const ValueKey('elder_action_expense')));
      await tester.tap(find.byKey(const ValueKey('elder_action_expense')));
      await tester.pump();
      expect(expense, 1);
    });
  });

  group('TodayPage 集成', () {
    testWidgets('默认标准首页不变；开启长辈模式切换；关闭恢复；刷新状态条仍工作', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      _useElderViewport(tester);
      final state = _DataState();
      addTearDown(state.dispose);
      state.currentMember = {'id': 'm1', 'name': '王阿姨'};

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TodayPage(
              state: state,
              onOpenSettings: () {},
              onOpenFamily: () {},
              onOpenDrawer: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 默认（未开启）：标准首页。
      expect(find.byKey(const ValueKey('home_root')), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_home_root')), findsNothing);

      // 开启：切换为长辈简洁首页（不再构建标准 HomeView）。
      await ElderModeStore.instance.setEnabled(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('elder_home_root')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_root')), findsNothing);
      expect(find.textContaining('王阿姨'), findsOneWidget);

      // 刷新状态条仍工作（同步中显示，结束后消失）。
      expect(find.byKey(const ValueKey('home_refresh_status')), findsNothing);
      state.isSyncing = true;
      state.emitDataChange();
      await tester.pump();
      expect(find.byKey(const ValueKey('home_refresh_status')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home_refresh_status_text')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('elder_home_root')), findsOneWidget);
      state.isSyncing = false;
      state.emitDataChange();
      await tester.pump();
      expect(find.byKey(const ValueKey('home_refresh_status')), findsNothing);

      // 关闭：立即恢复标准首页。
      await ElderModeStore.instance.setEnabled(false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_root')), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_home_root')), findsNothing);
    });

    testWidgets('预置本机开关为开启时，首次加载后直接显示长辈首页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        ElderModeStore.kEnabledKey: true,
      });
      _useElderViewport(tester);
      final state = _seededState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TodayPage(
              state: state,
              onOpenSettings: () {},
              onOpenFamily: () {},
              onOpenDrawer: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(ElderModeStore.instance.enabled, isTrue);
      expect(find.byKey(const ValueKey('elder_home_root')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_root')), findsNothing);
    });
  });

  group('设置页与设置搜索', () {
    testWidgets('外观与首页：长辈模式开关 + 紧急联系人增删改与校验', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(500, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await ElderModeStore.instance.load();
      final state = AppState();
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(home: AppearanceHomeSettingsPage(state: state)),
      );
      await tester.pumpAndSettle();

      final switchFinder = find.byKey(const ValueKey('elder_mode_switch'));
      await tester.scrollUntilVisible(
        switchFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('开启长辈简洁首页'), findsOneWidget);
      expect(find.textContaining('关闭立即恢复标准首页'), findsOneWidget);
      expect(find.byKey(const ValueKey('elder_contacts_empty_hint')), findsOneWidget);

      // 开关：打开并写入本机 prefs。
      expect(tester.widget<SwitchListTile>(switchFinder).value, isFalse);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(ElderModeStore.instance.enabled, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(ElderModeStore.kEnabledKey), isTrue);
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);

      // 添加联系人：先触发校验错误。
      await tester.tap(find.byKey(const ValueKey('elder_add_contact')));
      await tester.pumpAndSettle();
      expect(find.text('添加紧急联系人'), findsWidgets);
      await tester.enterText(
        find.byKey(const ValueKey('elder_contact_name_field')),
        '   ',
      );
      await tester.enterText(
        find.byKey(const ValueKey('elder_contact_phone_field')),
        'abc',
      );
      await tester.tap(find.byKey(const ValueKey('elder_contact_save')));
      await tester.pumpAndSettle();
      expect(find.textContaining('请填写姓名'), findsOneWidget);
      expect(find.textContaining('请填写电话号码'), findsOneWidget);
      expect(ElderModeStore.instance.contacts, isEmpty);

      // 填写合法值保存。
      await tester.enterText(
        find.byKey(const ValueKey('elder_contact_name_field')),
        '女儿 小芳',
      );
      await tester.enterText(
        find.byKey(const ValueKey('elder_contact_phone_field')),
        '138 0013-8000',
      );
      await tester.tap(find.byKey(const ValueKey('elder_contact_save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('elder_contact_row_0')), findsOneWidget);
      expect(find.text('13800138000'), findsOneWidget);
      expect(ElderModeStore.instance.contacts.single.name, '女儿 小芳');
      expect(
        prefs.getString(ElderModeStore.kContactsKey),
        contains('13800138000'),
      );

      // 编辑联系人。
      await tester.tap(find.byKey(const ValueKey('elder_contact_edit_0')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('elder_contact_name_field')),
        '大女儿',
      );
      await tester.tap(find.byKey(const ValueKey('elder_contact_save')));
      await tester.pumpAndSettle();
      expect(ElderModeStore.instance.contacts.single.name, '大女儿');
      expect(find.text('大女儿'), findsOneWidget);

      // 删除联系人。
      await tester.tap(find.byKey(const ValueKey('elder_contact_delete_0')));
      await tester.pumpAndSettle();
      expect(ElderModeStore.instance.contacts, isEmpty);
      expect(find.byKey(const ValueKey('elder_contacts_empty_hint')), findsOneWidget);
      expect(find.textContaining('仅保存在本机'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    test('设置搜索包含「长辈简洁首页 / 紧急联系人 / 一键联系」', () {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = AppState();
      addTearDown(state.dispose);
      final entries = buildSettingsSearchEntries(state);

      expect(
        entries.where((e) => e.matches('长辈')).map((e) => e.title),
        contains('长辈简洁首页'),
      );
      expect(
        entries.where((e) => e.matches('长辈简洁首页')).map((e) => e.title),
        contains('长辈简洁首页'),
      );
      expect(
        entries.where((e) => e.matches('紧急联系人')).map((e) => e.title),
        contains('紧急联系人'),
      );
      expect(entries.where((e) => e.matches('一键联系')), isNotEmpty);
      expect(
        entries.where((e) => e.matches('一键拨号')).map((e) => e.title),
        contains('紧急联系人'),
      );
      expect(
        entries.where((e) => e.matches('语音')).map((e) => e.title),
        contains('长辈简洁首页'),
      );
    });

    testWidgets('全部设置搜索页输入「紧急联系人」可命中并可打开外观与首页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(500, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);

      await tester.pumpWidget(MaterialApp(home: SettingsSearchPage(state: state)));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('settings_search_input')),
        '紧急联系人',
      );
      await tester.pumpAndSettle();
      final item = find.byKey(const ValueKey('settings_search_item_紧急联系人'));
      expect(item, findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings_search_item_长辈简洁首页')),
        findsNothing,
      );

      await tester.tap(item);
      await tester.pumpAndSettle();
      expect(find.byType(AppearanceHomeSettingsPage), findsOneWidget);
    });
  });
}
