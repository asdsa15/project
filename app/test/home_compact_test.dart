// 首页「紧凑回归」测试（v1.8 重写）：
// v1.7 的 7 卡固定高度（HomeDashboardLayout.heightOf）已退役，本文件改为守护 v1.8 首页
// 仍然保留的老能力：TodayPage 构造签名兼容与回调透传、首页偏好（order/pinned/hidden/坏 JSON）、
// 全部功能入口（v1.7 新工具 + v1.6 八项工具/纪念日/聚焦）、离线天气回退文案、大字体自然滚动无溢出、
// 空数据零值渲染、下拉刷新回调。布局语义（Hero/时间轴/胶囊/按需浮现）的细致验收见 home_v18_test.dart。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/today_page.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 有数据的家庭：学生场景 + 预算 3000 + 今日已确认支出 25 + 待核对 2 笔
/// + 逾期待办 / 今日待办 2 条 / 今天截止作业 1 条 + 快递 2 件 + 交接 1 条
/// + 家庭聊天 1 条 + 今日简报（weather_tip 首段 =「晴转多云」）。
AppState _fixture() {
  final s = AppState();
  s.sceneMode = 'student';
  final now = DateTime.now();
  final today = _day(now);
  s.termStartDate = today;
  s.currentMember = {'id': 'm1', 'name': '小明'};
  s.briefing = {
    'brief_date': today,
    'weather_tip': '晴转多云，10~16℃，早晚偏凉，出门记得加件外套。',
    'news_summary': [
      {'title': '央行发布最新利率决议，市场预期明年一季度降息', 'source': '财联社'},
      {'title': '全国多地迎来大范围降温，部分地区降温超过 10℃', 'source': '央视新闻'},
    ],
  };
  s.todos = [
    {
      'id': 't1',
      'title': '给妈妈打个电话',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': _day(now.subtract(const Duration(days: 2))),
      'created_at': '$today 07:00:00',
    },
    {
      'id': 't2',
      'title': '完成首页布局重做并自查',
      'is_completed': 0,
      'is_top_focus': 1,
      'due_date': today,
      'created_at': '$today 08:00:00',
    },
    {
      'id': 't3',
      'title': '下午给绿植浇水',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': today,
      'created_at': '$today 09:00:00',
    },
    {
      'id': 't4',
      'title': '已完成的任务不应出现',
      'is_completed': 1,
      'is_top_focus': 1,
      'due_date': today,
      'created_at': '$today 05:00:00',
    },
    {
      'id': 't5',
      'title': '周末采购清单',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': _day(now.add(const Duration(days: 3))),
      'created_at': '$today 06:00:00',
    },
  ];
  s.homework = [
    {'id': 'hw1', 'title': '数学练习册 P12', 'subject': '数学', 'due_date': today, 'is_completed': 0},
    {'id': 'hw2', 'title': '已提交的作业不应出现', 'subject': '语文', 'due_date': today, 'is_completed': 1},
  ];
  final nowIso = now.toUtc().toIso8601String();
  s.transactions = [
    {
      'id': 'x1',
      'type': 'expense',
      'amount': 25.0,
      'category': '餐饮',
      'note': '午饭',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x2',
      'type': 'expense',
      'amount': 18.0,
      'category': '餐饮',
      'note': '咖啡',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x3',
      'type': 'expense',
      'amount': 8.0,
      'category': '交通',
      'note': '地铁',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
  ];
  s.packages = [
    {'id': 'p1', 'carrier': '顺丰', 'pickup_code': 'A-12', 'status': 'pending'},
    {'id': 'p2', 'carrier': '中通', 'pickup_code': 'B-07', 'status': 'pending'},
  ];
  s.budgets = [
    {'id': 'b1', 'month': s.currentMonthKey, 'category': '总预算', 'amount': 3000.0},
  ];
  s.taskHandoffs = [
    {
      'id': 'ho1',
      'title': '接孩子放学',
      'from_name': '妈妈',
      'to_member_id': 'm1',
      'status': 'pending',
      'updated_at': '$today 08:00:00',
    },
  ];
  s.messages = [
    {
      'id': 'msg1',
      'owner_id': 'm2',
      'author_name': '妈妈',
      'content': '今晚吃饺子',
      'created_at': nowIso,
    },
  ];
  s.familyMembers = [
    {'id': 'm1', 'name': '我', 'role': '本人'},
    {'id': 'm2', 'name': '妈妈', 'role': '家人'},
  ];
  return s;
}

/// 全空白的家庭：零预算、零账目、零待办、零提醒、零聊天、无简报。
AppState _emptyState() {
  final s = AppState();
  s.sceneMode = 'student';
  s.currentMember = {'id': 'm1', 'name': '小明'};
  s.familyMembers = [
    {'id': 'm1', 'name': '我', 'role': '本人'},
  ];
  return s;
}

/// 仿 Main shell：Scaffold + NavigationBar(66dp) 包着 HomeView。
class _Harness extends StatefulWidget {
  const _Harness({
    required this.state,
    this.textScale = 1.0,
    this.onRefresh,
  });

  final AppState state;
  final double textScale;
  final Future<void> Function()? onRefresh;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(widget.textScale)),
        child: HomeView(
          state: widget.state,
          onPickRegion: () {},
          onQuickExpense: () {},
          onQuickTodo: () {},
          onAddMetric: () async {},
          onRefresh: widget.onRefresh ?? () async {},
          onOpenSettings: () {},
          onOpenFamily: () {},
          onOpenDrawer: () {},
        ),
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
  double textScale = 1.0,
  Future<void> Function()? onRefresh,
}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: _Harness(state: state, textScale: textScale, onRefresh: onRefresh),
  );
}

Widget _todayShell(
  AppState state, {
  required VoidCallback onOpenDrawer,
  VoidCallback? onUniversalScan,
  VoidCallback? onOpenAi,
}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: Scaffold(
      body: TodayPage(
        state: state,
        onOpenSettings: () {},
        onOpenFamily: () {},
        onOpenDrawer: onOpenDrawer,
        onUniversalScan: onUniversalScan,
        onOpenAi: onOpenAi,
      ),
    ),
  );
}

/// 手机视口：宽 [width]dp × 800dp，状态栏 24dp。
void _useViewport(WidgetTester tester, {double width = 360}) {
  tester.view.physicalSize = Size(width * 3, 2400);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

ScrollPosition _homeScroll(WidgetTester tester) {
  final scrollable = find.descendant(
    of: find.byKey(const ValueKey('home_scroll')),
    matching: find.byType(Scrollable),
  ).first;
  // v2.3：AI 卡输入条（TextField）自带内部 Scrollable，外层列表是第一个。
  return tester.state<ScrollableState>(scrollable).position;
}

Future<void> _pump(WidgetTester tester, Widget shell) async {
  await tester.pumpWidget(shell);
  await tester.pumpAndSettle();
}

Finder _inKey(String key, Finder inner) =>
    find.descendant(of: find.byKey(ValueKey(key)), matching: inner);

Finder _homeScrollable() => find.descendant(
      of: find.byKey(const ValueKey('home_scroll')),
      matching: find.byType(Scrollable),
    ).first;

void main() {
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
  });

  tearDown(() {
    WeatherService.resetDebugHooks();
    WeatherService.instance.clearCache();
  });

  testWidgets('TodayPage 构造签名兼容：v1.8 可选回调都传入时正常渲染，侧栏 / 顶部扫描 / 常用问 AI 回调透传', (tester) async {
    _useViewport(tester);
    var drawer = 0;
    var scan = 0;
    var ai = 0;
    final state = _fixture();
    await _pump(
      tester,
      _todayShell(
        state,
        onOpenDrawer: () => drawer++,
        onUniversalScan: () => scan++,
        onOpenAi: () => ai++,
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(HomeView), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_date')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_bento_oil')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_card')), findsNothing);
    // v2.3：「我的常用」可滚动到达（排默认第 7 位）。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_quick')),
      140,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_quick')), findsOneWidget);

    // 回到顶部：左侧菜单按钮 → TodayPage.onOpenDrawer。
    _homeScroll(tester).jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home_menu_btn')));
    await tester.pump();
    expect(drawer, 1);

    // 顶部扫描入口 → TodayPage.onUniversalScan（不弹占位 SnackBar）。
    await tester.tap(find.byKey(const ValueKey('home_scan_entry')));
    await tester.pump();
    expect(scan, 1);
    expect(find.text('万能拍一拍即将开放'), findsNothing);

    // 「我的常用」里的问 AI → TodayPage.onOpenAi。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_fav_ai')),
      140,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home_fav_ai')));
    await tester.pump();
    expect(ai, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('TodayPage 旧调用方式（不传 v1.8 可选回调）仍可渲染，扫描直接打开 UniversalScanPage', (tester) async {
    _useViewport(tester);
    var drawer = 0;
    await _pump(tester, _todayShell(_fixture(), onOpenDrawer: () => drawer++));
    expect(tester.takeException(), isNull);
    expect(find.byType(HomeView), findsOneWidget);
    expect(find.byKey(const ValueKey('home_scan_entry')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('home_scan_entry')));
    await tester.pumpAndSettle();
    expect(find.byType(UniversalScanPage), findsOneWidget);
    expect(find.text('万能拍一拍即将开放'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首页偏好 home_json：order / pinned / hidden 仍生效，坏 JSON 回退默认顺序', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    state.memberSettings = <String, dynamic>{
      'home_json': '{"order":["today","metrics","date","quick"],"hidden":["family"],"pinned":["today"]}',
    };
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing, reason: 'hidden 里的家庭动态不渲染');
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing, reason: '按需模块需显式加入 order');
    expect(find.byKey(const ValueKey('home_card_date')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_metrics')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_today')), findsOneWidget);
    // 先记录首屏内三张卡片的纵向顺序（滚动后顶部卡片会被懒加载回收）。
    final todayTop = tester.getRect(find.byKey(const ValueKey('home_card_today'))).top;
    final metricsTop = tester.getRect(find.byKey(const ValueKey('home_card_metrics'))).top;
    final dateTop = tester.getRect(find.byKey(const ValueKey('home_card_date'))).top;
    expect(todayTop, lessThan(metricsTop), reason: '置顶的「接下来」应排到预算卡之前');
    expect(metricsTop, lessThan(dateTop), reason: 'order 生效：metrics 在 date 之前');
    // 顶部新增焦点卡后，天气卡被推到首屏之外；ListView 懒加载需先滚到可见。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_weather')),
      120,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    await tester.scrollUntilVisible(find.byKey(const ValueKey('home_card_oil')),120,scrollable:find.byType(Scrollable).first);
    expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_ai')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);

    // 坏 JSON：回退默认顺序（date → weather → metrics → … → briefing），不崩溃、不隐藏。
    await tester.pumpWidget(const SizedBox.shrink());
    final bad = _fixture();
    bad.memberSettings = <String, dynamic>{'home_json': '{broken json'};
    await _pump(tester, _shell(bad));
    expect(tester.takeException(), isNull);
    // 用「视口内 top + 当前滚动偏移」还原内容坐标；焦点卡使 today 不在首屏，需逐个滚到可见。
    final dateTop2 =
        tester.getRect(find.byKey(const ValueKey('home_card_date'))).top + _homeScroll(tester).pixels;
    final heroTop2 =
        tester.getRect(find.byKey(const ValueKey('home_card_metrics'))).top + _homeScroll(tester).pixels;
    expect(dateTop2, lessThan(heroTop2));
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_weather')),
      120,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_today')),
      120,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    final timelineTop2 =
        tester.getRect(find.byKey(const ValueKey('home_card_today'))).top + _homeScroll(tester).pixels;
    expect(heroTop2, lessThan(timelineTop2), reason: '默认顺序：预算卡在时间轴之前');
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_oil')),
      120,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_ai')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
    final pos = _homeScroll(tester);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing, reason: '按需模块不在默认预设');
    expect(find.byKey(const ValueKey('home_card_briefing')), findsOneWidget);
  });

  testWidgets('全部功能入口保留：可滚动到底部简报卡与「全部功能」按钮；统一目录可按名搜索 v1.7 新工具 + v1.6 八项工具', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    final pos = _homeScroll(tester);
    // v2.3：默认首页可自然滚动，不再要求严格一屏。
    expect(pos.maxScrollExtent, greaterThanOrEqualTo(0));
    expect(pos.axis, Axis.vertical);
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pumpAndSettle();

    // 底部简报卡与未读角标仍在。
    expect(find.byKey(const ValueKey('home_card_briefing')), findsOneWidget);
    expect(
      _inKey('home_card_briefing', find.byKey(const ValueKey('home_briefing_badge'))),
      findsOneWidget,
      reason: '简报未读角标保留',
    );

    final btn = find.byKey(const ValueKey('home_all_features_btn'));
    expect(btn.hitTestable(), findsOneWidget, reason: '「全部功能」应可点');
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // v2.3 H3：全部功能改为统一目录（搜索框 + 四个分组）；旧 v1.6/v1.7 分区已并入。
    final search = find.byKey(const ValueKey('feature_directory_search'));
    expect(search, findsOneWidget);
    for (final label in const [
      '自动记账健康', '健康趋势', '价格追踪', '纪念日', 'AI 报告', '记账规则', '家庭用药', '资产折旧',
      '作业助手', '我的排班', '任务交接', '对账', '固定支出', '本周视图', '首页偏好', '家庭聊天',
    ]) {
      await tester.enterText(search, label);
      await tester.pumpAndSettle();
      expect(find.text(label, skipOffstage: false), findsWidgets, reason: '目录搜索应能直达工具：$label');
    }
  });

  testWidgets('离线天气：实时获取不可用时，独立天气卡回退到简报天气提示（不空白、不报错）', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    expect(homeWeatherShort(state.briefing), '晴转多云');
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    final now = DateTime.now();
    expect(_inKey('home_card_date', find.text('${now.month}月${now.day}日')), findsOneWidget);
    // 顶栏不再放天气 chip，回退文案在独立天气卡里。
    expect(_inKey('home_card_date', find.text('晴转多云')), findsNothing);
    expect(_inKey('home_card_date', find.byKey(const ValueKey('home_menu_btn'))), findsOneWidget);
    // 焦点卡插在顶部后，天气卡需滚动到可见（ListView 懒加载）。
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_weather')),
      140,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    expect(_inKey('home_card_weather', find.text('晴转多云')), findsOneWidget, reason: '无实时天气时天气卡回退 weather_tip 首段');
    expect(_inKey('home_card_weather', find.byType(Icon)), findsWidgets, reason: '离线时天气图标仍显示');
  });

  testWidgets('长辈模式 1.5x：自然增高可滚动，默认预设卡片全部可达、无溢出', (tester) async {
    _useViewport(tester);
    final errors = <FlutterErrorDetails>[];
    final prev = FlutterError.onError;
    FlutterError.onError = errors.add;
    addTearDown(() => FlutterError.onError = prev);
    final state = _fixture();
    await _pump(tester, _shell(state, textScale: 1.5));
    expect(tester.takeException(), isNull);
    expect(errors, isEmpty, reason: '360dp @1.5x 首屏不应溢出：${errors.map((e) => e.exceptionAsString()).join('\n')}');

    final pos = _homeScroll(tester);
    expect(pos.maxScrollExtent, greaterThan(0), reason: '大字体下应自然增高并可滚动');

    // 逐段滚到底，记录途经卡片（懒加载 ListView 未滚到前不会 build 下方卡片）。
    final seen = <String>{};
    void collect() {
      for (final c in HomeDashboardPrefs.defaults.order) {
        if (find.byKey(ValueKey('home_card_${c.id}'), skipOffstage: false).evaluate().isNotEmpty) {
          seen.add(c.id);
        }
      }
    }

    collect();
    while (pos.pixels < pos.maxScrollExtent) {
      pos.jumpTo((pos.pixels + 140).clamp(0.0, pos.maxScrollExtent));
      await tester.pump();
      collect();
    }
    await tester.pumpAndSettle();
    FlutterError.onError = prev;
    expect(
      seen,
      containsAll(HomeDashboardPrefs.defaults.order.map((c) => c.id)),
      reason: '默认预设卡片都应可达，实际只见到 $seen',
    );
    expect(find.byKey(const ValueKey('home_all_features_btn')).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(errors, isEmpty, reason: '滚动过程中不应溢出：${errors.map((e) => e.exceptionAsString()).join('\n')}');
  });

  testWidgets('空数据：预算卡渲染轻量「设置本月预算」行，提醒/家庭区块不占位，无溢出', (tester) async {
    _useViewport(tester);
    final state = _emptyState();
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    // 未设预算：默认 S 档只渲染一行轻量入口，不占整卡。
    expect(find.byKey(const ValueKey('home_card_metrics')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_budget_empty_row')), findsOneWidget);
    expect(_inKey('home_card_metrics', find.text('设置本月预算 ›')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_card')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_progress')), findsNothing);
    expect(find.text('本月已支出'), findsNothing);

    expect(find.byKey(const ValueKey('home_card_today')), findsOneWidget);
    expect(_inKey('home_card_today', find.textContaining('今天暂无安排')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);

    // 空数据首页更短：AI 独立卡仍在；「我的常用」4 格可滚动到达（v2.3：没有万能拍一拍快捷胶囊，扫描在顶部）。
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_favorites_card')),
      140,
      scrollable: _homeScrollable(),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_quick')), findsOneWidget);
    for (final k in const ['home_quick_expense', 'home_quick_todo', 'home_fav_ai', 'home_quick_family_chat']) {
      expect(find.byKey(ValueKey(k)), findsOneWidget, reason: '空数据下我的常用 $k 仍应可达');
    }
    expect(find.byKey(const ValueKey('home_quick_scan')), findsNothing,
        reason: '扫描已移到顶部区，不再放快捷格');
    expect(find.byKey(const ValueKey('home_scan_entry')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下拉刷新：RefreshIndicator 仍接到 onRefresh 回调', (tester) async {
    _useViewport(tester);
    var refreshed = 0;
    await _pump(tester, _shell(_fixture(), onRefresh: () async {
      refreshed++;
    }));
    expect(tester.takeException(), isNull);

    final indicator = tester.state<RefreshIndicatorState>(find.byKey(const ValueKey('home_refresh')));
    final future = indicator.show();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await future;
    expect(refreshed, 1);
    expect(tester.takeException(), isNull);
  });
}
