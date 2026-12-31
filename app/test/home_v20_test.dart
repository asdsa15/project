// Home v2.0 验收测试：
//  - 取消固定高度拉伸后的自然高度 + 默认 8 卡严格一屏不滚动（模型锁死）
//  - 迁移只补默认预设卡，按需卡不自动进 order（模型 + 模块管理页）
//  - 顶栏「全部功能」图标按钮 + 油价四项可见
//  - 首页内编辑态：长按 500ms 进入不误触拍一拍、编辑态屏蔽卡片动作、尺寸切换/拖拽缩放、
//    移除 + 撤销、添加模块、拖拽排序、完成后 home_json 持久化并立即生效
//  - 未设预算轻量行可关闭；M 档待核对金额副文案

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/home_preferences_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/oil_price_service.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

AppState _fixture({
  bool withMember = true,
  bool withBudget = true,
  bool withFamily = true,
}) {
  final s = AppState();
  s.sceneMode = 'personal';
  final now = DateTime.now();
  final today = _day(now);
  if (withMember) {
    s.currentMember = {'id': 'm1', 'name': '小明'};
  }
  s.briefing = {
    'brief_date': today,
    'weather_tip': '晴转多云，10~16℃',
    'news_summary': [
      {'title': '测试热点新闻标题', 'source': '测试'},
    ],
  };
  final nowIso = now.toUtc().toIso8601String();
  s.transactions = [
    {
      'id': 'x1',
      'type': 'expense',
      'amount': 25.0,
      'category': '餐饮',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x2',
      'type': 'expense',
      'amount': 18.0,
      'category': '餐饮',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x3',
      'type': 'expense',
      'amount': 8.0,
      'category': '交通',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
  ];
  if (withBudget) {
    s.budgets = [
      {
        'id': 'b1',
        'month': s.currentMonthKey,
        'category': '总预算',
        'amount': 3000.0,
      },
    ];
  }
  s.todos = [
    {
      'id': 't1',
      'title': '完成首页 v20 测试',
      'is_completed': 0,
      'due_date': today,
      'created_at': '$today 08:00:00',
    },
  ];
  if (withFamily) {
    s.messages = [
      {
        'id': 'msg1',
        'owner_id': 'm2',
        'author_name': '妈妈',
        'content': '今晚吃饺子',
        'created_at': nowIso,
      },
    ];
  }
  return s;
}

class _Harness extends StatelessWidget {
  const _Harness({
    required this.state,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onUniversalScan,
  });

  final AppState state;
  final VoidCallback? onQuickExpense;
  final VoidCallback? onQuickTodo;
  final VoidCallback? onUniversalScan;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: HomeView(
        state: state,
        onPickRegion: () {},
        onQuickExpense: onQuickExpense ?? () {},
        onQuickTodo: onQuickTodo ?? () {},
        onAddMetric: () async {},
        onRefresh: () async {},
        onOpenSettings: () {},
        onOpenFamily: () {},
        onOpenDrawer: () {},
        onUniversalScan: onUniversalScan,
      ),
      bottomNavigationBar: NavigationBar(
        height: 66,
        selectedIndex: 0,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.today_outlined), label: '今日'),
          NavigationDestination(icon: Icon(Icons.checklist_rounded), label: '行动记账'),
          NavigationDestination(icon: Icon(Icons.family_restroom), label: '家庭'),
          NavigationDestination(icon: Icon(Icons.person_outline), label: '我的'),
        ],
      ),
    );
  }
}

Widget _shell(
  AppState state, {
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onUniversalScan,
}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: _Harness(
      state: state,
      onQuickExpense: onQuickExpense,
      onQuickTodo: onQuickTodo,
      onUniversalScan: onUniversalScan,
    ),
  );
}

void _useViewport(WidgetTester tester, {double width = 360, double height = 900}) {
  tester.view.physicalSize = Size(width * 3, height * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

Future<void> _pump(WidgetTester tester, Widget shell) async {
  await tester.pumpWidget(shell);
  await tester.pumpAndSettle();
}

Finder _homeScrollable() => find
    .descendant(
      of: find.byKey(const ValueKey('home_scroll')),
      matching: find.byType(Scrollable),
    )
    .first;

/// 首页顶部新增焦点卡后，靠下卡片在 ListView 中懒加载，先滚到可见再断言。
Future<void> _reveal(WidgetTester tester, Finder f, {double delta = 140}) async {
  await tester.scrollUntilVisible(f, delta, scrollable: _homeScrollable());
  await tester.pumpAndSettle();
}

Finder _inKey(String key, Finder inner) =>
    find.descendant(of: find.byKey(ValueKey(key)), matching: inner);

Map<String, dynamic> _oilPayload() {
  return {
    'ok': true,
    'oil': {
      'region': '四川',
      'is_rising': true,
      'summary': '预计上调',
      'items': [
        {'label': '92号汽油', 'price': 7.20},
        {'label': '95号汽油', 'price': 7.60},
        {'label': '98号汽油', 'price': 8.10},
        {'label': '0号柴油', 'price': 6.80},
      ],
      'oil_source': 'qiyoujiage',
      'oil_source_kind': 'live',
      'oil_updated_at': '2026-12-20T08:00:00.000Z',
      'adjust_days_until': 3,
      'adjust_date': '2026-12-24',
      'adjust_source': 'estimated',
      'adjust_estimate': true,
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    WeatherService.instance.clearCache();
    WeatherService.debugConfigLoader = () async => null;
    WeatherService.debugDirectFetcher = ({
      required String query,
      required String label,
      required String region,
      double? lat,
      double? lng,
    }) async =>
        null;
    OilPriceService.instance.clearCache();
    OilPriceService.resetDebugHooks();
  });

  tearDown(() {
    WeatherService.resetDebugHooks();
    WeatherService.instance.clearCache();
    OilPriceService.resetDebugHooks();
    OilPriceService.instance.clearCache();
  });

  group('v2.0 布局与迁移（模型锁死）', () {
    test('默认 8 卡估算 fitsBudget && oneScreen，但滚动始终开放；五套预设均 fitsBudget', () {
      final layout = HomeDashboardLayout.compute(
        width: 360,
        textScale: 1.0,
        prefs: HomeDashboardPrefs.defaults,
        presentCards: HomeDashboardPrefs.defaults.order.toSet(),
      );
      expect(layout.fitsBudget, isTrue);
      expect(layout.scrollEnabled, isTrue);
      expect(layout.oneScreen, isTrue);
      expect(layout.totalHeight, lessThanOrEqualTo(HomeDashboardBudget.totalBudget));
      // 预算高度字段语义保留，同时新增每卡最小高度（自然高度兜底）。
      expect(layout.heightOf(HomeCard.metrics), 66);
      expect(layout.minHeightOf(HomeCard.metrics), greaterThan(0));
      expect(layout.minHeightOf(HomeCard.metrics), lessThan(66));

      for (final preset in HomePreset.all) {
        final prefs = HomeDashboardPrefs(
          order: preset.order,
          hidden: const <HomeCard>{},
          pinned: const <HomeCard>{},
          sizes: preset.sizes,
        );
        final l = HomeDashboardLayout.compute(
          width: 360,
          prefs: prefs,
          presentCards: preset.order.toSet(),
        );
        expect(l.fitsBudget, isTrue, reason: '${preset.key} 应一屏放下：${l.totalHeight}');
        expect(l.scrollEnabled, isTrue, reason: preset.key);
        expect(l.oneScreen, isTrue, reason: preset.key);
      }
    });

    test('旧 home_json 只含旧卡时迁移只补默认预设，optional 不自动进 order', () {
      final p = HomeDashboardPrefs.fromJsonString(jsonEncode(<String, dynamic>{
        'order': <String>['date', 'metrics', 'today', 'quick', 'briefing'],
      }));
      expect(p.order.toSet(), HomeCardIds.defaultOrder.map(HomeCardX.fromId).toSet());
      for (final id in const ['reminders', 'family', 'footprint', 'package', 'health']) {
        expect(p.order, isNot(contains(HomeCardX.fromId(id))), reason: '迁移不应塞入 $id');
      }
      // 显式加入 order 的按需卡保留。
      final explicit = HomeDashboardPrefs.fromJsonString(jsonEncode(<String, dynamic>{
        'order': <String>['date', 'family', 'reminders'],
      }));
      expect(explicit.order, contains(HomeCard.family));
      expect(explicit.order, contains(HomeCard.reminders));
      expect(explicit.order, isNot(contains(HomeCard.footprint)));
    });

    testWidgets('模块管理页保存旧配置：order 只含默认预设 + 显式按需卡', (tester) async {
      _useViewport(tester, width: 400, height: 1000);
      final state = _fixture();
      state.memberSettings = <String, dynamic>{
        'home_json': '{"order":["date","metrics","today","quick","briefing"]}',
      };
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
        home: HomePreferencesPage(state: state),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final id in const ['reminders', 'family', 'footprint', 'package', 'health']) {
        expect(find.byKey(ValueKey('home_pref_add_$id')), findsOneWidget, reason: '$id 应在可添加区');
      }
      await tester.tap(find.byKey(const ValueKey('home_pref_appbar_save')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final raw = state.memberSettings?['home_json'];
      expect(raw, isA<String>());
      final parsed = HomeDashboardPrefs.fromJsonString(raw as String);
      for (final c in HomeDashboardPrefs.defaults.order) {
        expect(parsed.order, contains(c));
      }
      for (final id in const ['reminders', 'family', 'footprint', 'package', 'health']) {
        expect(parsed.order.map((c) => c.id), isNot(contains(id)),
            reason: '保存迁移不应自动加入 $id');
      }
    });
  });

  group('v2.0 顶栏 / 油价 / 空态 / 待核对金额', () {
    testWidgets('顶栏「全部功能」图标按钮：360dp 不溢出，点击打开全部功能面板', (tester) async {
      _useViewport(tester);
      final errors = <FlutterErrorDetails>[];
      final prev = FlutterError.onError;
      FlutterError.onError = errors.add;
      final state = _fixture();
      await _pump(tester, _shell(state));
      FlutterError.onError = prev;
      expect(tester.takeException(), isNull);
      expect(errors, isEmpty);

      final icon = find.byKey(const ValueKey('home_all_features_icon'));
      expect(icon, findsOneWidget);
      expect(_inKey('home_card_date', icon), findsOneWidget);
      expect(find.byTooltip('全部功能'), findsOneWidget);
      // v2.5 顶栏保留四格图标与语义提示。
      expect(_inKey('home_all_features_icon', find.byIcon(Icons.grid_view_rounded)), findsOneWidget,
          reason: '图标与语义提示均应可见');
      final iconRect = tester.getRect(icon);
      expect(iconRect.right, lessThanOrEqualTo(360));
      expect(iconRect.height, greaterThanOrEqualTo(48),
          reason: '「全部功能」胶囊触控高度 ≥48dp');
      expect(iconRect.width, greaterThanOrEqualTo(48),
          reason: '「全部功能」胶囊触控宽度 ≥48dp');
      // 既有顶栏元素仍在；编辑入口移到「我的常用」卡头（不再挤占顶栏）。
      expect(find.byKey(const ValueKey('home_menu_btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_sync_dot')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_entry')), findsOneWidget);
      expect(_inKey('home_favorites_card', find.byKey(const ValueKey('home_edit_entry'))),
          findsOneWidget, reason: '「编辑」入口在「我的常用」卡内');
      // v2.3 新顶栏为多行结构（菜单/同步/全部功能胶囊 + 日期/农历 + 问候/模式/地区 + 搜索），
      // 360dp 下实测约 179dp；旧「<90dp 单行」合同已被新设计取代，改为紧凑上限回归。
      final headerRect = tester.getRect(find.byKey(const ValueKey('home_card_date')));
      expect(headerRect.height, greaterThan(60));
      expect(headerRect.height, lessThanOrEqualTo(220),
          reason: '360dp 下顶栏保持紧凑（含胶囊与搜索行）');

      await tester.tap(icon);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('all_features_group_个人')), findsOneWidget);
      expect(find.byKey(const ValueKey('feature_dir_open_music_library')), findsOneWidget);
    });

    testWidgets('油价卡 360dp 四项油品全部可见（92/95/98/0号），高度 ≤96', (tester) async {
      _useViewport(tester);
      OilPriceService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com', apiKey: 'k');
      OilPriceService.debugServerJson = (uri, headers) async => _oilPayload();
      final state = _fixture();
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      await _reveal(tester, find.byKey(const ValueKey('home_card_oil')));
      expect(_inKey('home_card_oil', find.textContaining('92号 7.20')), findsOneWidget);
      expect(_inKey('home_card_oil', find.textContaining('95号 7.60')), findsOneWidget);
      expect(_inKey('home_card_oil', find.textContaining('98号 8.10')), findsOneWidget);
      expect(_inKey('home_card_oil', find.textContaining('0号 6.80')), findsOneWidget);
      expect(_inKey('home_card_oil', find.text('下次调价：3 天后')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('home_card_oil'))).height,
        lessThanOrEqualTo(96),
      );
    });

    testWidgets('未设预算轻量行可关闭（本地隐藏，不占整卡）', (tester) async {
      _useViewport(tester);
      final state = _fixture(withBudget: false);
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_budget_empty_row')), findsOneWidget);
      expect(_inKey('home_card_metrics', find.text('设置本月预算 ›')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_budget_empty_close')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_budget_empty_row')), findsNothing);
      expect(find.byKey(const ValueKey('home_card_metrics')), findsNothing);
    });

    testWidgets('预算卡 M 档不再重复旧待核对徽标与副文案（今日去重，由唯一入口承载）', (tester) async {
      _useViewport(tester);
      final state = _fixture();
      state.memberSettings = <String, dynamic>{
        'home_json': '{"sizes":{"metrics":"M"}}',
      };
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      expect(_inKey('home_hero_card', find.text('待核对 2 笔')), findsNothing);
      expect(_inKey('home_hero_card', find.byKey(const ValueKey('home_pending_badge'))), findsNothing);
      expect(find.byKey(const ValueKey('home_pending_amount')), findsNothing);
      expect(find.textContaining('另有 ¥26.00 待核对'), findsNothing);
      // 预算卡主体数据保持完整。
      expect(_inKey('home_hero_card', find.text('¥2,975.00')), findsOneWidget);
    });
  });

  group('v2.0 首页内编辑态', () {
    testWidgets('长按 500ms 进入编辑态且不触发业务动作；编辑态内点击/长按卡片不触发业务动作', (tester) async {
      _useViewport(tester);
      var scan = 0;
      var expense = 0;
      var todo = 0;
      final state = _fixture();
      await _pump(
        tester,
        _shell(
          state,
          onUniversalScan: () => scan++,
          onQuickExpense: () => expense++,
          onQuickTodo: () => todo++,
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_edit_list')), findsNothing);

      // v2.3：旧「万能拍一拍 / 更多」胶囊已并入「全部功能」面板（home_quick_scan 不再存在），
      // 首页长按进入编辑的入口保留在每张卡片上（_wrapHomeCard.onLongPress → _enterEditMode）。
      // 这里长按「我的常用」里的首个快捷项：只进编辑态，不触发记账 / 待办 / 拍一拍等业务回调。
      final favTile = find.byKey(const ValueKey('home_quick_expense'));
      await tester.ensureVisible(favTile);
      await tester.pumpAndSettle();
      await tester.longPress(favTile);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(scan, 0, reason: '普通态长按不得触发万能拍一拍');
      expect(expense, 0, reason: '普通态长按常用项不得误触记账');
      expect(todo, 0, reason: '普通态长按常用项不得误触待办');
      expect(find.text('编辑首页'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_done')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_budget_bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_overflow_hint')), findsNothing);
      expect(state.memberSettings?['home_json'], isNull, reason: '未点完成前不落盘');
      // E1/E2：date 固定尺寸无胶囊；weather 支持 S/M/L 胶囊（快捷动作在列表下方，
      // 由 lazy 列表按需构建，这里断言首屏可视卡片的尺寸胶囊）。
      expect(find.byKey(const ValueKey('home_edit_fixed_date')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_size_date_M')), findsNothing);
      expect(find.byKey(const ValueKey('home_edit_size_weather_S')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_size_weather_M')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_size_weather_L')), findsOneWidget);

      // 编辑态内点击 / 长按卡片预览不触发任何业务回调（先滚到快捷动作卡）。
      final editListScroll = find
          .descendant(
            of: find.byKey(const ValueKey('home_edit_list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_card_quick')),
        160,
        scrollable: editListScroll,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_card_quick')));
      await tester.pump();
      await tester.longPress(find.byKey(const ValueKey('home_edit_card_quick')));
      await tester.pumpAndSettle();
      expect(scan, 0);
      expect(expense, 0);
      expect(todo, 0);
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);
    });

    testWidgets('切换尺寸/拖拽缩放、移除+撤销、添加模块、拖拽排序 → 完成后持久化并立即生效', (tester) async {
      _useViewport(tester);
      final state = _fixture();
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);

      // 显式编辑入口。
      await tester.tap(find.byKey(const ValueKey('home_edit_entry')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);

      // 点 S/M/L 胶囊切换快捷动作为 L（快捷动作在列表下方，先滚到可见）。
      final editListScroll = find
          .descendant(
            of: find.byKey(const ValueKey('home_edit_list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_size_quick_L')),
        160,
        scrollable: editListScroll,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_size_quick_L')));
      await tester.pump();
      // 回到列表顶部，才能对天气卡的缩放手柄做纵向拖拽。
      final editPos = tester.state<ScrollableState>(editListScroll).position;
      editPos.jumpTo(0);
      await tester.pumpAndSettle();
      // 缩放手柄：天气默认 M，向下拖 60dp 吸附到 L。
      await tester.drag(
        find.byKey(const ValueKey('home_edit_resize_weather')),
        const Offset(0, 60),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 移除 + 撤销。
      await tester.ensureVisible(find.byKey(const ValueKey('home_edit_remove_oil')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_remove_oil')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_card_oil')), findsNothing);
      expect(find.byKey(const ValueKey('home_edit_undo')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_edit_undo')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_card_oil')), findsOneWidget);

      // 移除简报（保存后应进入 hidden）。v2.3：编辑项触控目标提升到 48dp 后列表可滚动，先滚到可见。
      final editScrollable = find.descendant(
        of: find.byKey(const ValueKey('home_edit_list')),
        matching: find.byType(Scrollable),
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_remove_briefing')),
        120,
        scrollable: editScrollable.first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_remove_briefing')));
      await tester.pump();
      expect(find.byKey(const ValueKey('home_edit_card_briefing')), findsNothing);

      // 添加按需模块（家庭动态）→ 追加到末尾并提示已超出一屏。
      final addFamily = find.byKey(const ValueKey('home_edit_add_family'));
      expect(addFamily, findsOneWidget);
      await tester.ensureVisible(addFamily);
      await tester.pumpAndSettle();
      await tester.tap(addFamily);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_add_family')), findsNothing);
      expect(find.byKey(const ValueKey('home_edit_overflow_hint')), findsOneWidget);
      final editScroll = find.descendant(
        of: find.byKey(const ValueKey('home_edit_list')),
        matching: find.byType(Scrollable),
      );
      final editPosTail = tester.state<ScrollableState>(editScroll.first).position;
      editPosTail.jumpTo(editPosTail.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_card_family')), findsOneWidget);
      editPosTail.jumpTo(0);
      await tester.pumpAndSettle();

      // 拖拽排序：把油价的拖拽手柄向上拖到日期之前。
      // 用多步小增量拖拽（单步大位移会落到视口外，代理中心不更新、不触发重排）。
      final oilHandle = find.byKey(const ValueKey('home_edit_drag_oil'));
      expect(oilHandle, findsOneWidget);
      await tester.ensureVisible(oilHandle);
      await tester.pumpAndSettle();
      final reorderGesture = await tester.startGesture(tester.getCenter(oilHandle));
      await tester.pump(const Duration(milliseconds: 60));
      for (var i = 0; i < 45; i++) {
        await reorderGesture.moveBy(const Offset(0, -10));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await reorderGesture.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.getRect(find.byKey(const ValueKey('home_edit_card_oil'))).top,
        lessThan(tester.getRect(find.byKey(const ValueKey('home_edit_card_date'))).top),
        reason: '拖拽后油价应排在日期之前',
      );

      // 完成保存。
      await tester.tap(find.byKey(const ValueKey('home_edit_done')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_edit_list')), findsNothing);
      expect(find.text('编辑首页'), findsNothing);

      final raw = state.memberSettings?['home_json'];
      expect(raw, isA<String>());
      final parsed = HomeDashboardPrefs.fromJsonString(raw as String);
      expect(parsed.order.indexOf(HomeCard.oil),
          lessThan(parsed.order.indexOf(HomeCard.date)));
      expect(parsed.order, contains(HomeCard.family));
      expect(parsed.hidden, contains(HomeCard.briefing));
      expect(parsed.hidden, isNot(contains(HomeCard.family)));
      expect(parsed.sizeFor(HomeCard.quick), HomeCardSizes.l);
      expect(parsed.sizeFor(HomeCard.weather), HomeCardSizes.l);

      // 退出编辑态后首页立即按新配置渲染：油价排到日期前、简报隐藏。
      // 首页 ListView 按需构建；退出编辑后可能沿用之前的滚动位置，顶部的油价卡不在视口/缓存内时会找不到。
      // 先回到顶部再断言首屏真实渲染顺序（这同时验证编辑页关闭后首页实卡可直达）。
      final homeScroll = find
          .descendant(
            of: find.byKey(const ValueKey('home_scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      final homePosition = tester.state<ScrollableState>(homeScroll).position;
      homePosition.jumpTo(homePosition.minScrollExtent);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget,
          reason: '完成后首页顶部应渲染油价卡');
      final oilTop = tester.getRect(find.byKey(const ValueKey('home_card_oil'))).top;
      final dateTop = tester.getRect(find.byKey(const ValueKey('home_card_date'))).top;
      expect(oilTop, lessThan(dateTop), reason: '完成后首页立即应用新顺序');
      expect(find.byKey(const ValueKey('home_card_briefing')), findsNothing,
          reason: '已移除的简报不再渲染');
      // v2.3：「我的常用」L 档为 2 列网格——前两项（记一笔 / 加待办）同排，后两项换到下一排。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_quick_expense')),
        240,
        scrollable: homeScroll,
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_quick_family_chat')),
        120,
        scrollable: homeScroll,
      );
      await tester.pumpAndSettle();
      final q0 = tester.getRect(find.byKey(const ValueKey('home_quick_expense')));
      final q1 = tester.getRect(find.byKey(const ValueKey('home_quick_todo')));
      final q3 = tester.getRect(find.byKey(const ValueKey('home_quick_family_chat')));
      expect(q1.top, equals(q0.top), reason: 'L 档「我的常用」两列网格：记一笔与加待办同排');
      expect(q1.left, greaterThan(q0.left), reason: 'L 档「我的常用」两列：加待办在记一笔右侧');
      expect(q3.top, greaterThan(q0.top), reason: 'L 档「我的常用」四格两列换行：家庭聊天在下一排');
      // 新增的家庭动态在首页（按需且有数据），滚到底可达。
      final homePos = tester.state<ScrollableState>(homeScroll).position;
      homePos.jumpTo(homePos.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_card_family')), findsOneWidget,
          reason: '新增的家庭动态应在首页（按需且有数据）');
    });

    testWidgets('当前成员缺失时点完成给出提示且不落盘、不退出编辑态', (tester) async {
      _useViewport(tester);
      final state = _fixture(withMember: false);
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('home_edit_entry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_done')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_edit_done')));
      await tester.pumpAndSettle();
      expect(find.text('尚未找到当前成员，无法保存首页'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_done')), findsOneWidget);
      expect(state.memberSettings?['home_json'], isNull);
    });
  });
}
