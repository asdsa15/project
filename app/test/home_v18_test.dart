// 首页 v1.8「呼吸感重做」的验收测试：
// 无框顶部（日期/星期/地点/天气 + 同步圆点 + 侧栏按钮，无阴影卡片）
// 1 张 Hero 主卡（本月预算余额/进度/今日支出/待核对徽标融合，tabulate 数字）
// 时间轴「接下来」最多 3 条 + 空态；4 个快捷胶囊单行 + 回调（含万能拍一拍 SnackBar 兜底）
// 「需要留意」「家庭动态」有内容才显示；整页自然滚动；320/360 窄屏与大字体无溢出。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/utils/home_favorite_tools.dart';
import 'package:lifeos_app/widgets/home/home_daily_view.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

String _weekday(DateTime d) =>
    '周${const ['一', '二', '三', '四', '五', '六', '日'][d.weekday - 1]}';

WeatherNow _weatherNow() => WeatherNow(
  place: '北京',
  region: '北京',
  code: 0,
  condition: '晴',
  category: WeatherCategory.sun,
  tempC: 12.4,
  fetchedAt: DateTime.now(),
);

/// 有数据的家庭。默认：学生场景 + 预算 3000 + 今日已确认支出 25 + 待核对 2 笔
/// + 逾期待办 / 今日待办 3 条 / 今天截止作业 1 条 + 快递 2 件 + 交接 1 条 + 明天待办 1 条
/// + 家庭聊天 1 条 + 今日简报。
AppState _fixture({
  bool attention = true,
  bool family = true,
  bool timeline = true,
  double? budget = 3000.0,
  List<Map<String, dynamic>>? transactions,
}) {
  final s = AppState();
  s.sceneMode = 'student';
  final now = DateTime.now();
  final today = _day(now);
  s.termStartDate = today;
  s.currentMember = {'id': 'm1', 'name': '小明'};

  s.briefing = {
    'brief_date': today,
    'weather_tip': '晴，10~16℃，早晚偏凉，出门记得加件外套。',
    'news_summary': [
      {'title': '央行发布最新利率决议，市场预期明年一季度降息', 'source': '财联社'},
      {'title': '全国多地迎来大范围降温，部分地区降温超过 10℃', 'source': '央视新闻'},
      {'title': '第三条热点新闻标题用于测试未读角标显示', 'source': '新华社'},
    ],
  };

  if (timeline) {
    s.todos = [
      if (attention)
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
        'title': '晚上整理书包',
        'is_completed': 0,
        'is_top_focus': 0,
        'due_date': today,
        'created_at': '$today 09:30:00',
      },
      {
        'id': 't5',
        'title': '已完成的任务不应出现',
        'is_completed': 1,
        'is_top_focus': 1,
        'due_date': today,
        'created_at': '$today 05:00:00',
      },
      if (attention)
        {
          'id': 't7',
          'title': '明天交水电费',
          'is_completed': 0,
          'is_top_focus': 0,
          'due_date': _day(now.add(const Duration(days: 1))),
          'created_at': '$today 04:00:00',
        },
      if (attention)
        {
          'id': 't8',
          'title': '周末采购清单',
          'is_completed': 0,
          'is_top_focus': 0,
          'due_date': _day(now.add(const Duration(days: 3))),
          'created_at': '$today 06:00:00',
        },
    ];
    s.homework = [
      if (attention)
        {
          'id': 'hw1',
          'title': '数学练习册 P12',
          'subject': '数学',
          'due_date': today,
          'is_completed': 0,
        },
      {
        'id': 'hw2',
        'title': '已提交的作业不应出现',
        'subject': '语文',
        'due_date': today,
        'is_completed': 1,
      },
    ];
  }

  final nowIso = now.toUtc().toIso8601String();
  final confirmedOnly = [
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
  ];
  s.transactions =
      transactions ??
      (attention
          ? [
              ...confirmedOnly,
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
            ]
          : confirmedOnly);
  s.packages = attention
      ? [
          {
            'id': 'p1',
            'carrier': '顺丰',
            'pickup_code': 'A-12',
            'status': 'pending',
          },
          {
            'id': 'p2',
            'carrier': '中通',
            'pickup_code': 'B-07',
            'status': 'pending',
          },
        ]
      : <Map<String, dynamic>>[];
  s.budgets = budget == null
      ? <Map<String, dynamic>>[]
      : [
          {
            'id': 'b1',
            'month': s.currentMonthKey,
            'category': '总预算',
            'amount': budget,
          },
        ];
  s.taskHandoffs = attention
      ? [
          {
            'id': 'ho1',
            'title': '接孩子放学',
            'from_name': '妈妈',
            'to_member_id': 'm1',
            'status': 'pending',
            'updated_at': '$today 08:00:00',
          },
        ]
      : <Map<String, dynamic>>[];
  s.messages = family
      ? [
          {
            'id': 'msg1',
            'owner_id': 'm2',
            'author_name': '妈妈',
            'content': '今晚吃饺子',
            'created_at': nowIso,
          },
        ]
      : <Map<String, dynamic>>[];
  s.familyMembers = [
    {'id': 'm1', 'name': '我', 'role': '本人'},
    {'id': 'm2', 'name': '妈妈', 'role': '家人'},
  ];
  return s;
}

class _Harness extends StatefulWidget {
  const _Harness({
    required this.state,
    this.compact = false,
    this.textScale = 1.0,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onOpenDrawer,
    this.onUniversalScan,
    this.onOpenAi,
  });

  final AppState state;
  final double textScale;
  final bool compact;
  final VoidCallback? onQuickExpense;
  final VoidCallback? onQuickTodo;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onUniversalScan;
  final VoidCallback? onOpenAi;

  @override
  State<_Harness> createState() => _HarnessState();
}

/// 仿 Main shell：Scaffold + NavigationBar(66dp) 包着 HomeView；textScaler 只作用于页面内容。
class _HarnessState extends State<_Harness> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(widget.textScale)),
        child: HomeView(
          startCompact: widget.compact,
          state: widget.state,
          onPickRegion: () {},
          onQuickExpense: widget.onQuickExpense ?? () {},
          onQuickTodo: widget.onQuickTodo ?? () {},
          onAddMetric: () async {},
          onRefresh: () async {},
          onOpenSettings: () {},
          onOpenFamily: () {},
          onOpenDrawer: widget.onOpenDrawer ?? () {},
          onUniversalScan: widget.onUniversalScan,
          onOpenAi: widget.onOpenAi,
        ),
      ),
      bottomNavigationBar: NavigationBar(
        height: 66,
        selectedIndex: 0,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.today_outlined), label: '今日'),
          NavigationDestination(
            icon: Icon(Icons.checklist_rounded),
            label: '行动记账',
          ),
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
  bool dark = false,
  Color seed = const Color(0xFF3A7BD5),
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onOpenDrawer,
  VoidCallback? onUniversalScan,
  VoidCallback? onOpenAi,
}) {
  return MaterialApp(
    theme: ThemeData(
      useMaterial3: true,
      brightness: dark ? Brightness.dark : Brightness.light,
      colorSchemeSeed: seed,
    ),
    home: _Harness(
      state: state,
      textScale: textScale,
      onQuickExpense: onQuickExpense,
      onQuickTodo: onQuickTodo,
      onOpenDrawer: onOpenDrawer,
      onUniversalScan: onUniversalScan,
      onOpenAi: onOpenAi,
    ),
  );
}

/// 手机视口：宽 [width]dp × 高 [height]dp（默认 800dp），状态栏 24dp。
/// v2.3：首页可自然滚动；个别需要一次性对比多张卡片纵向位置的用例可临时加高视口。
void _useViewport(
  WidgetTester tester, {
  double width = 360,
  double height = 800,
}) {
  tester.view.physicalSize = Size(width * 3, height * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

ScrollPosition _homeScroll(WidgetTester tester) {
  final scrollable = find
      .descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      )
      .first;
  // v2.3：AI 卡输入条（TextField）自带内部 Scrollable，外层列表是第一个。
  return tester.state<ScrollableState>(scrollable).position;
}

Finder get _homeScrollable => find
    .descendant(
      of: find.byKey(const ValueKey('home_scroll')),
      matching: find.byType(Scrollable),
    )
    .first;

/// v2.3：首页不再强制一屏；把懒加载的目标滚到可见并稳定后再断言/点击。
Future<void> _reveal(
  WidgetTester tester,
  Finder f, {
  double delta = 140,
}) async {
  await tester.scrollUntilVisible(f, delta, scrollable: _homeScrollable);
  await tester.pumpAndSettle();
}

Future<void> _pump(WidgetTester tester, Widget shell) async {
  await tester.pumpWidget(shell);
  await tester.pumpAndSettle();
}

Finder _inKey(String key, Finder inner) =>
    find.descendant(of: find.byKey(ValueKey(key)), matching: inner);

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
    }) async => null;
  });

  tearDown(() {
    WeatherService.resetDebugHooks();
    WeatherService.instance.clearCache();
  });

  testWidgets('v2.3 顶部：菜单 + 可读同步状态 + 唯一四格入口；日期/星期/农历/问候/地区/搜索/扫描；天气独立卡', (
    tester,
  ) async {
    _useViewport(tester);
    WeatherService.debugDirectFetcher = ({
      required String query,
      required String label,
      required String region,
      double? lat,
      double? lng,
    }) async => _weatherNow();
    var drawer = 0;
    final state = _fixture();
    await _pump(tester, _shell(state, onOpenDrawer: () => drawer++));
    expect(tester.takeException(), isNull);

    final header = find.byKey(const ValueKey('home_card_date'));
    expect(header, findsOneWidget);
    final now = DateTime.now();
    expect(
      _inKey('home_card_date', find.text('${now.month}月${now.day}日')),
      findsOneWidget,
    );
    expect(_inKey('home_card_date', find.text(_weekday(now))), findsOneWidget);
    expect(
      _inKey('home_card_date', find.textContaining(state.region.label)),
      findsOneWidget,
    );
    // v2.3：农历摘要在日期下方第二行，不再挤在日期同一行。
    final dateRect = tester.getRect(
      _inKey('home_card_date', find.text('${now.month}月${now.day}日')),
    );
    final lunar = find.byKey(const ValueKey('home_lunar_date'));
    expect(lunar, findsOneWidget);
    expect(
      tester.getRect(lunar).top,
      greaterThanOrEqualTo(dateRect.bottom - 0.5),
    );
    // 右上：可读同步状态（已同步 / 同步中 / 待同步 N / 离线），不是无文字圆点；点按只弹状态面板。
    final syncPill = find.byKey(const ValueKey('home_sync_dot'));
    expect(_inKey('home_card_date', syncPill), findsOneWidget);
    expect(
      tester.getSize(syncPill).height,
      greaterThanOrEqualTo(48),
      reason: '同步状态点击区 ≥48dp',
    );
    final syncTexts = tester
        .widgetList<Text>(
          find.descendant(of: syncPill, matching: find.byType(Text)),
        )
        .map((t) => t.data ?? '')
        .toList();
    if (syncTexts.isNotEmpty) {
      expect(
        RegExp(r'^(已同步|同步中|待同步 \d+|离线)$').hasMatch(syncTexts.single),
        isTrue,
        reason: '同步状态应为可读文案，实际：$syncTexts',
      );
    } else {
      // v2.4：已同步态收口为 48dp 绿点 + Tooltip 说明。
      final tip = tester.widget<Tooltip>(
        find.ancestor(of: syncPill, matching: find.byType(Tooltip)).first,
      );
      expect(tip.message ?? '', contains('同步'));
    }
    // 右上只保留一个四格入口（方格入口已移除），点击区 ≥48dp。
    final allPill = find.byKey(const ValueKey('home_all_features_icon'));
    expect(_inKey('home_card_date', allPill), findsOneWidget);
    expect(
      _inKey('home_all_features_icon', find.byIcon(Icons.grid_view_rounded)),
      findsOneWidget,
    );
    expect(_inKey('home_all_features_icon', find.text('全部功能')), findsNothing);
    expect(tester.getSize(allPill).height, greaterThanOrEqualTo(48));
    // 编辑入口不在顶栏（移到「我的常用 → 编辑」与侧栏菜单），右上不能出现两个相似入口。
    expect(
      _inKey('home_card_date', find.byKey(const ValueKey('home_edit_entry'))),
      findsNothing,
    );
    expect(
      _inKey('home_card_date', find.byIcon(Icons.grid_view_rounded)),
      findsOneWidget,
    );
    // 首屏搜索功能 / 扫描入口在顶部区。
    final search = find.byKey(const ValueKey('home_search_entry'));
    final scan = find.byKey(const ValueKey('home_scan_entry'));
    expect(_inKey('home_card_date', search), findsOneWidget);
    expect(_inKey('home_card_date', scan), findsOneWidget);
    expect(tester.getSize(search).height, greaterThanOrEqualTo(48));
    expect(tester.getSize(scan).height, greaterThanOrEqualTo(48));
    // 左侧菜单按钮（侧栏入口）仍在顶部区。
    expect(
      _inKey('home_card_date', find.byKey(const ValueKey('home_menu_btn'))),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('home_menu_btn')));
    await tester.pump();
    expect(drawer, 1);

    // 无框：顶部区没有 Card，也没有带阴影的盒子。
    expect(_inKey('home_card_date', find.byType(Card)), findsNothing);
    final shadowed = tester
        .widgetList<DecoratedBox>(
          _inKey('home_card_date', find.byType(DecoratedBox)),
        )
        .where((d) {
          final dec = d.decoration;
          return dec is BoxDecoration && (dec.boxShadow?.isNotEmpty ?? false);
        });
    expect(shadowed, isEmpty, reason: '顶部区应直接平铺在主题表面色上，不套卡片/阴影');

    // 新增的首页焦点卡在首屏最顶部；日期顶栏紧随其后且自身保持克制。
    final focus = find.byKey(const ValueKey('home_focus_card'));
    expect(focus, findsOneWidget, reason: '有到期待办时首页顶部应出现「现在做什么」焦点卡');
    final focusBox = tester.getRect(focus);
    final headerBox = tester.getRect(header);
    expect(focusBox.top, lessThan(80), reason: '焦点卡应位于首屏顶部');
    expect(
      headerBox.top,
      greaterThanOrEqualTo(focusBox.bottom - 0.5),
      reason: '日期顶栏应排在焦点卡之后，不与其重叠',
    );
    expect(
      headerBox.height,
      lessThan(340),
      reason: '顶栏应保持轻盈：菜单/状态/胶囊 + 日期/农历/问候 + 搜索/扫描',
    );

    // 顶栏不再放天气 chip；天气升级为独立卡片：大号温度 + 中文描述 + 图标。
    await _reveal(tester, find.byKey(const ValueKey('home_card_weather')));
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_weather_chip')), findsOneWidget);
    expect(_inKey('home_card_date', find.textContaining('12°')), findsNothing);
    expect(_inKey('home_card_weather', find.text('12°')), findsOneWidget);
    expect(_inKey('home_card_weather', find.text('晴')), findsOneWidget);
    expect(
      _inKey('home_card_weather', find.byIcon(Icons.wb_sunny_rounded)),
      findsOneWidget,
    );
    // 点反馈：点状态胶囊只打开「同步状态」面板，不跳设置页，也不改数据。
    _homeScroll(tester).jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home_sync_dot')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('home_sync_status_sheet')),
      findsOneWidget,
    );
    final nav = Navigator.of(
      tester.element(find.byKey(const ValueKey('home_sync_status_sheet'))),
    );
    nav.pop();
    await tester.pumpAndSettle();
    // 右上四格入口打开同一份功能目录（底部面板）。
    await tester.tap(find.byKey(const ValueKey('home_all_features_icon')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('feature_directory_search')),
      findsOneWidget,
    );
    Navigator.of(
      tester.element(find.byKey(const ValueKey('feature_directory_search'))),
    ).pop();
    await tester.pumpAndSettle();
    // 搜索入口同样直达功能目录搜索。
    await tester.tap(find.byKey(const ValueKey('home_search_entry')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('feature_directory_search')),
      findsOneWidget,
    );
    Navigator.of(
      tester.element(find.byKey(const ValueKey('feature_directory_search'))),
    ).pop();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // 没有焦点事项时焦点卡整块不占位，日期顶栏回到首屏顶部（高度 <80）。
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(
      tester,
      _shell(_fixture(attention: false, family: false, timeline: false)),
    );
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_focus_card')), findsNothing);
    expect(
      tester.getRect(find.byKey(const ValueKey('home_card_date'))).top,
      lessThan(80),
      reason: '无焦点事项时顶栏仍直接位于首屏顶部',
    );
  });

  testWidgets('预算卡默认 S 档：一行本月预算/剩 + 进度条 ≤96dp，待核对徽标保留', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    // 焦点卡在顶部，预算卡位于其下，需滚动到可见（ListView 懒加载）。
    await _reveal(tester, find.byKey(const ValueKey('home_card_metrics')));
    const heroKey = 'home_hero_card';
    expect(find.byKey(const ValueKey(heroKey)), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_metrics')), findsOneWidget);
    expect(
      _inKey('home_card_metrics', find.byKey(const ValueKey(heroKey))),
      findsOneWidget,
      reason: '预算卡就是唯一的指标卡',
    );
    // 验收：默认首屏预算区高度 ≤ 96dp。
    expect(
      tester.getRect(find.byKey(const ValueKey('home_card_metrics'))).height,
      lessThanOrEqualTo(96),
    );
    // 旧的三等分格子 key 与懒加载指标全退役。
    for (final old in const [
      'home_metric_today_spend',
      'home_metric_budget_left',
      'home_metric_pending',
    ]) {
      expect(find.byKey(ValueKey(old)), findsNothing);
    }
    // S 档：本月预算 + 剩 + 进度条 + 待核对徽标；不再重复「今日支出」。
    expect(_inKey(heroKey, find.textContaining('本月预算')), findsWidgets);
    expect(_inKey(heroKey, find.text('剩 ')), findsOneWidget);
    final big = tester.widget<Text>(
      find.byKey(const ValueKey('home_hero_amount')),
    );
    expect(big.data, '¥2,975.00');
    final features = big.style?.fontFeatures ?? const <FontFeature>[];
    expect(
      features.any((f) => f.feature == 'tnum'),
      isTrue,
      reason: '金额应使用 tabular figures',
    );
    // 今日去重：预算卡不再重复挂待核对徽标，待核对统一由下方唯一入口承载。
    expect(_inKey(heroKey, find.text('待核对 2 笔')), findsNothing);
    expect(
      _inKey(heroKey, find.byKey(const ValueKey('home_pending_badge'))),
      findsNothing,
    );
    expect(_inKey(heroKey, find.text('1%')), findsOneWidget);
    expect(
      _inKey(heroKey, find.text('今日支出 ')),
      findsNothing,
      reason: 'S 档不重复展示今日支出',
    );
    final progress = find.descendant(
      of: find.byKey(const ValueKey('home_hero_progress')),
      matching: find.byType(FractionallySizedBox),
    );
    expect(progress, findsOneWidget);
    expect(
      tester.widget<FractionallySizedBox>(progress).widthFactor,
      closeTo(25.0 / 3000.0, 1e-9),
    );
    final heroDecorations = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(const ValueKey('home_card_metrics')),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((d) => d.decoration)
        .whereType<BoxDecoration>()
        .toList();
    expect(
      heroDecorations.any(
        (d) => d.boxShadow != null && d.boxShadow!.isNotEmpty,
      ),
      isTrue,
    );
    expect(
      heroDecorations.any((d) => d.border != null),
      isFalse,
      reason: '预算卡使用柔和阴影，不用描边',
    );
  });

  testWidgets('预算卡超支（S 档）：珊瑚色提示超支，进度条封顶 100%', (tester) async {
    _useViewport(tester);
    final state = _fixture(budget: 20.0);
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    await _reveal(tester, find.byKey(const ValueKey('home_card_metrics')));
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('home_hero_amount'))).data,
      '¥5.00',
    );
    expect(_inKey('home_hero_card', find.text('超支 ')), findsOneWidget);
    expect(_inKey('home_hero_card', find.text('125%')), findsOneWidget);
    final progress = find.descendant(
      of: find.byKey(const ValueKey('home_hero_progress')),
      matching: find.byType(FractionallySizedBox),
    );
    expect(tester.widget<FractionallySizedBox>(progress).widthFactor, 1.0);
  });

  testWidgets('预算卡 M 档：增加今日支出 + 日均，信息只出现一次；L 档保留完整 Hero', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    state.memberSettings = <String, dynamic>{
      'home_json': '{"sizes":{"metrics":"M"}}',
    };
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_hero_card')), findsOneWidget);
    expect(_inKey('home_hero_card', find.text('本月预算余额')), findsOneWidget);
    expect(
      _inKey('home_hero_card', find.byKey(const ValueKey('home_hero_today'))),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('home_hero_today_amount')))
          .data,
      '¥25.00',
    );
    expect(_inKey('home_hero_card', find.textContaining('日均')), findsOneWidget);
    expect(
      _inKey('home_hero_card', find.text('今日支出 ')),
      findsOneWidget,
      reason: '今日支出只出现一次',
    );

    // L 档：完整 Hero 主卡（大金额 36sp + 今日支出块）。
    final bigState = _fixture();
    bigState.memberSettings = <String, dynamic>{
      'home_json': '{"sizes":{"metrics":"L"}}',
    };
    await _pump(tester, _shell(bigState));
    expect(tester.takeException(), isNull);
    final big = tester.widget<Text>(
      find.byKey(const ValueKey('home_hero_amount')),
    );
    expect(big.data, '¥2,975.00');
    expect(big.style?.fontSize, greaterThanOrEqualTo(32));
    expect(_inKey('home_hero_card', find.text('本月预算余额')), findsOneWidget);
    expect(
      _inKey('home_hero_card', find.byKey(const ValueKey('home_hero_today'))),
      findsOneWidget,
    );
  });

  testWidgets('预算卡未设预算：S 档只渲染轻量「设置本月预算」行，不占整卡', (tester) async {
    _useViewport(tester);
    final state = _fixture(budget: null);
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    await _reveal(tester, find.byKey(const ValueKey('home_card_metrics')));
    expect(find.byKey(const ValueKey('home_budget_empty_row')), findsOneWidget);
    expect(_inKey('home_card_metrics', find.text('设置本月预算 ›')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_progress')), findsNothing);
    expect(find.byKey(const ValueKey('home_hero_amount')), findsNothing);
    expect(find.byKey(const ValueKey('home_hero_budget_hint')), findsNothing);
    expect(
      tester.getRect(find.byKey(const ValueKey('home_card_metrics'))).height,
      lessThanOrEqualTo(96),
    );
    // 今日去重：未设预算时也不再在预算卡重复待核对，统一由下方唯一入口承载。
    expect(_inKey('home_card_metrics', find.text('待核对 2 笔')), findsNothing);
    expect(find.byKey(const ValueKey('home_pending_badge')), findsNothing);

    // L 档未设预算：保留旧版完整 Hero（本月已支出 + 去设置）。
    final lState = _fixture(budget: null);
    lState.memberSettings = <String, dynamic>{
      'home_json': '{"sizes":{"metrics":"L"}}',
    };
    await _pump(tester, _shell(lState));
    expect(tester.takeException(), isNull);
    await _reveal(tester, find.byKey(const ValueKey('home_card_metrics')));
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('home_hero_amount'))).data,
      '¥25.00',
    );
    expect(_inKey('home_hero_card', find.text('本月已支出')), findsOneWidget);
    expect(_inKey('home_hero_card', find.text('还没有设置本月预算')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_budget_hint')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_percent')), findsNothing);
    final progress = find.descendant(
      of: find.byKey(const ValueKey('home_hero_progress')),
      matching: find.byType(FractionallySizedBox),
    );
    expect(tester.widget<FractionallySizedBox>(progress).widthFactor, 0.0);
    expect(_inKey('home_hero_card', find.text('待核对 2 笔')), findsNothing);
  });

  testWidgets('预算卡 M 档无待核对：显示「账目已清」而不是徽标', (tester) async {
    _useViewport(tester);
    final state = _fixture(attention: false, family: false);
    state.memberSettings = <String, dynamic>{
      'home_json': '{"sizes":{"metrics":"M"}}',
    };
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_pending_badge')), findsNothing);
    expect(_inKey('home_hero_card', find.text('账目已清')), findsOneWidget);
  });

  testWidgets('时间轴「接下来」最多 3 条，取最近日程，已完成/过远不出现', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    final data = HomeDashboardData.fromState(state, now: DateTime.now());
    expect(data.schedule.length, 3, reason: '模型层先截断到 3 条');
    expect(
      data.schedule.map((e) => e.title).join('|'),
      isNot(contains('已完成的任务不应出现')),
    );
    expect(
      data.schedule.map((e) => e.title).join('|'),
      isNot(contains('周末采购清单')),
    );

    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    await _reveal(tester, find.byKey(const ValueKey('home_card_today')));
    const cardKey = 'home_card_today';
    expect(find.byKey(const ValueKey(cardKey)), findsOneWidget);
    expect(_inKey(cardKey, find.text('接下来')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_timeline_card')), findsOneWidget);
    expect(
      _inKey(cardKey, find.byKey(const ValueKey('home_today_all'))),
      findsOneWidget,
    );
    for (var i = 0; i < 3; i++) {
      final row = find.byKey(ValueKey('home_schedule_item_$i'));
      expect(row, findsOneWidget, reason: '第 ${i + 1} 条日程应渲染');
      final title = data.schedule[i].title;
      expect(
        _inKey(cardKey, find.text(title)),
        findsWidgets,
        reason: '应展示 $title',
      );
      // 时间标签（如「逾期 2 天」/「今天 14:00」）在细竖线左侧，等宽数字右对齐。
      expect(
        _inKey(cardKey, find.text(data.schedule[i].timeLabel)),
        findsWidgets,
        reason: '每条日程带语义化的时间标签',
      );
    }
    expect(
      find.byKey(const ValueKey('home_schedule_item_3')),
      findsNothing,
      reason: '时间轴最多 3 条',
    );
    expect(find.textContaining('已完成的任务不应出现'), findsNothing);
    expect(_inKey(cardKey, find.textContaining('周末采购清单')), findsNothing);
    // 今天是「下一条 3 条」而不是全部 5 条候选。
    expect(data.schedule.length, lessThan(5));
    // 第 4 条候选（有一条被挤出前 3）不在这张卡里。
    final shown = data.schedule.map((e) => e.title).toSet();
    for (final hidden in const ['下午给绿植浇水', '晚上整理书包', '完成首页布局重做并自查']) {
      if (!shown.contains(hidden)) {
        expect(_inKey(cardKey, find.textContaining(hidden)), findsNothing);
      }
    }
  });

  testWidgets('时间轴空态：无日程时一行友好提示，不留空白骨架', (tester) async {
    _useViewport(tester);
    final state = _fixture(timeline: false);
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(_inKey('home_card_today', find.text('接下来')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_today_empty')), findsOneWidget);
    expect(
      _inKey('home_card_today', find.textContaining('今天暂无安排')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('home_schedule_item_0')), findsNothing);
  });

  testWidgets('今日概览只保留核心卡片，详情可展开和收起', (tester) async {
    await _pump(
      tester,
      MaterialApp(home: _Harness(state: _fixture(), compact: true)),
    );
    final more = find.byKey(const ValueKey('home_more_cards'));
    final oil = find.byKey(const ValueKey('home_card_oil'));
    expect(find.byKey(const ValueKey('home_bento_oil')), findsOneWidget);
    expect(oil, findsNothing);
    expect(find.text('导入行程'), findsOneWidget);
    await _reveal(tester, more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      oil,
      100,
      scrollable: find.byType(Scrollable).first,
    );
    expect(oil, findsOneWidget);
    await tester.scrollUntilVisible(
      more,
      100,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(oil, findsNothing);
  });
  test('行程排除过去、已删除记录，跨日进行中优先', () {
    final trips = <Map<String, dynamic>>[
      {'start_date': '2026-12-01'},
      {'start_date': '2026-12-22', 'deleted_at': '2026-12-22'},
      {'start_date': '2026-12-25'},
      {'start_date': '2026-12-23'},
      {'start_date': '2026-12-21', 'end_date': '2026-12-22'},
    ];
    expect(nextHomeTrip(trips, DateTime(2026, 12, 22, 23)), same(trips.last));
    expect(nextHomeTrip(trips, DateTime(2026, 12, 23)), same(trips[3]));
    expect(nextHomeTrip(trips, DateTime(2026, 12, 26)), isNull);
  });

  testWidgets('常用编辑：取消不落盘，移除和拖动保存后重进仍有效', (tester) async {
    final state = _fixture();
    const identity = ConfirmedIdentity(
      baseUrl: 'https://example.invalid',
      memberId: 'm1',
      instanceId: 'test',
    );
    state.confirmedIdentity = identity;
    await _pump(tester, _shell(state));
    final edit = find.byKey(const ValueKey('home_fav_edit'));
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    // 焦点卡插在顶部后，「我的常用」不在首屏，先滚动到编辑入口再点击。
    await _reveal(tester, edit);
    await tap(edit);
    await tap(find.byIcon(Icons.remove_circle_outline).first);
    await tap(find.text('取消'));
    expect(await loadHomeFavorites(identity.scopeKey), isEmpty);
    await tap(edit);
    await tap(find.byIcon(Icons.remove_circle_outline).first);
    await tester.drag(
      find.byIcon(Icons.drag_handle).first,
      const Offset(0, 83),
    );
    await tester.pumpAndSettle();
    await tap(find.text('保存'));
    final saved = await loadHomeFavorites(identity.scopeKey);
    expect(saved, isNot(contains('quick_expense')));
    expect(saved.first, 'ask_ai');
    await tester.pumpWidget(const SizedBox.shrink());
    await _pump(tester, _shell(state));
    await _reveal(tester, find.byKey(const ValueKey('home_fav_ai')));
    expect(find.byKey(const ValueKey('home_quick_expense')), findsNothing);
    expect(find.byKey(const ValueKey('home_fav_ai')), findsOneWidget);
  });

  testWidgets('「我的常用」：标题 + 编辑入口，默认 4 个等宽格子（记一笔 / 添待办 / 问 AI / 家庭聊天）；AI 独立卡仍在', (
    tester,
  ) async {
    _useViewport(tester);
    final state = _fixture();
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    // v2.3：我的常用区默认四项，可替换；旧快捷胶囊（记一笔/万能拍一拍/添待办）与顶部方格入口已退出首页。
    await _reveal(tester, find.byKey(const ValueKey('home_favorites_card')));
    expect(find.byKey(const ValueKey('home_card_quick')), findsOneWidget);
    expect(_inKey('home_favorites_card', find.text('我的常用')), findsOneWidget);
    // 编辑入口在我的常用标题行（不在右上角），点击区 ≥48dp。
    final editEntry = find.byKey(const ValueKey('home_edit_entry'));
    expect(_inKey('home_favorites_card', editEntry), findsOneWidget);
    expect(_inKey('home_edit_entry', find.text('首页')), findsOneWidget);
    expect(_inKey('home_fav_edit', find.text('编辑')), findsOneWidget);
    expect(tester.getSize(editEntry).height, greaterThanOrEqualTo(48));

    const keys = [
      'home_quick_expense',
      'home_quick_todo',
      'home_fav_ai',
      'home_quick_family_chat',
    ];
    const labels = ['记一笔', '添待办', '问 AI', '家庭聊天'];
    final rects = <Rect>[];
    for (var i = 0; i < keys.length; i++) {
      final f = find.byKey(ValueKey(keys[i]));
      expect(
        _inKey('home_favorites_card', f),
        findsOneWidget,
        reason: '我的常用缺少 ${keys[i]}',
      );
      expect(_inKey(keys[i], find.text(labels[i])), findsOneWidget);
      expect(_inKey(keys[i], find.byType(Icon)), findsOneWidget);
      final r = tester.getRect(f);
      rects.add(r);
      expect(
        r.height,
        greaterThanOrEqualTo(48),
        reason: '${keys[i]} 点击区应 ≥48dp',
      );
    }
    // 360dp 默认一行 4 格：中心 y 一致；从左到右；等宽。
    for (var i = 1; i < keys.length; i++) {
      expect(
        rects[i].center.dy,
        closeTo(rects[0].center.dy, 0.5),
        reason: '4 个常用格应在同一行',
      );
      expect(
        rects[i].left,
        greaterThan(rects[i - 1].right - 0.5),
        reason: '按 记一笔→添待办→问 AI→家庭聊天 排列',
      );
      expect(rects[i].width, closeTo(rects[0].width, 1.0), reason: '4 个常用格等宽');
      expect(rects[i].left, greaterThan(rects[i - 1].left));
    }
    // 旧的万能拍一拍快捷胶囊/方格入口不再出现；扫描与全部功能改在顶部区。
    expect(find.byKey(const ValueKey('home_quick_scan')), findsNothing);
    expect(find.byKey(const ValueKey('home_quick_allFeatures')), findsNothing);

    // AI 独立卡仍在：输入条 ≥56dp + 3 个建议 chip（与常用格里的「问 AI」是不同入口）。
    await _reveal(tester, find.byKey(const ValueKey('home_card_ai')));
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_ai_entry')), findsOneWidget);
    final aiRect = tester.getRect(find.byKey(const ValueKey('home_ai_entry')));
    expect(aiRect.height, greaterThanOrEqualTo(56));
    for (final label in const ['记一笔', '本月花了多少', '排今天的待办']) {
      expect(
        _inKey('home_card_ai', find.text(label)),
        findsOneWidget,
        reason: 'AI 卡缺少建议 chip：$label',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('常用动作回调：记一笔 / 添待办 / 问 AI（注入 onOpenAi）/ 侧栏', (tester) async {
    _useViewport(tester);
    var expense = 0;
    var todo = 0;
    var drawer = 0;
    var ai = 0;
    final state = _fixture();
    await _pump(
      tester,
      _shell(
        state,
        onQuickExpense: () => expense++,
        onQuickTodo: () => todo++,
        onOpenDrawer: () => drawer++,
        onOpenAi: () => ai++,
      ),
    );
    await _reveal(tester, find.byKey(const ValueKey('home_quick_todo')));
    await tester.tap(find.byKey(const ValueKey('home_quick_expense')));
    await tester.pump();
    expect(expense, 1);
    await tester.tap(find.byKey(const ValueKey('home_quick_todo')));
    await tester.pump();
    expect(todo, 1);
    await tester.tap(find.byKey(const ValueKey('home_fav_ai')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(ai, 1, reason: '注入 onOpenAi 时常用格「问 AI」应由外部接管');
    expect(find.byType(SnackBar), findsNothing);
    // 回顶后侧栏入口仍可用。
    _homeScroll(tester).jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home_menu_btn')));
    await tester.pump();
    expect(drawer, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('顶部扫描入口：未注入回调 → 打开 UniversalScanPage；注入回调 → 被调用且不出提示', (tester) async {
    _useViewport(tester);
    var scan = 0;
    final state = _fixture();
    // 第一段：未注入 onUniversalScan → 复用现有 UniversalScanPage。
    await _pump(tester, _shell(state));
    final scanEntry = find.byKey(const ValueKey('home_scan_entry'));
    expect(scanEntry, findsOneWidget);
    expect(tester.getSize(scanEntry).height, greaterThanOrEqualTo(48));
    await tester.tap(scanEntry);
    await tester.pumpAndSettle();
    expect(find.byType(UniversalScanPage), findsOneWidget);
    expect(find.text('万能拍一拍即将开放'), findsNothing);
    Navigator.of(tester.element(find.byType(UniversalScanPage))).pop();
    await tester.pumpAndSettle();

    // 第二段：注入回调。
    await _pump(tester, _shell(_fixture(), onUniversalScan: () => scan++));
    await tester.tap(find.byKey(const ValueKey('home_scan_entry')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(scan, 1, reason: '注入 onUniversalScan 后应由外部打开 UniversalScanPage');
    expect(find.text('万能拍一拍即将开放'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  const addedOrderJson =
      '{"order":["date","weather","metrics","oil","ai","today","quick","reminders","family","briefing"],'
      '"sizes":{"metrics":"S","reminders":"M","family":"M"}}';

  testWidgets('按需模块（需要留意/家庭动态）默认不在预设中；显式加入 order 后有内容才出现', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    final data = HomeDashboardData.fromState(state, now: DateTime.now());
    expect(data.reminders, isNotEmpty);
    expect(data.family, isNotEmpty);
    expect(data.presentCards, contains(HomeCard.reminders));
    expect(data.presentCards, contains(HomeCard.family));
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    // 默认一屏预设（8 张核心卡）不包含按需模块。
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.byKey(const ValueKey('home_attention_card')), findsNothing);

    state.memberSettings = <String, dynamic>{'home_json': addedOrderJson};
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    final scrollable = find.descendant(
      of: find.byKey(const ValueKey('home_scroll')),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_reminders')),
      120,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_reminders')), findsOneWidget);
    expect(_inKey('home_card_reminders', find.text('需要留意')), findsOneWidget);
    // 今日去重：需要留意卡不再重复「待核对 N 笔」提醒行，条目数只统计真实提醒。
    expect(
      _inKey(
        'home_card_reminders',
        find.byKey(const ValueKey('home_attention_pending')),
      ),
      findsNothing,
    );
    expect(
      _inKey('home_card_reminders', find.textContaining('笔账目等待确认')),
      findsNothing,
    );
    expect(
      _inKey(
        'home_card_reminders',
        find.byKey(const ValueKey('home_reminder_0')),
      ),
      findsOneWidget,
    );
    expect(
      _inKey(
        'home_card_reminders',
        find.text('${data.reminders.length} 项'),
      ),
      findsOneWidget,
    );

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('home_card_family')),
      120,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_family')), findsOneWidget);
    expect(_inKey('home_card_family', find.text('家庭动态')), findsOneWidget);
    expect(
      _inKey(
        'home_card_family',
        find.byKey(const ValueKey('home_family_more')),
      ),
      findsOneWidget,
    );
    expect(
      _inKey(
        'home_card_family',
        find.byKey(const ValueKey('home_family_item_0')),
      ),
      findsOneWidget,
    );
    expect(
      _inKey('home_card_family', find.textContaining('今晚吃饺子')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('按需浮现：无内容时即使加入 order 也不渲染空壳占位', (tester) async {
    _useViewport(tester);
    final state = _fixture(attention: false, family: false);
    state.memberSettings = <String, dynamic>{'home_json': addedOrderJson};
    final data = HomeDashboardData.fromState(state, now: DateTime.now());
    expect(data.reminders, isEmpty);
    expect(data.family, isEmpty);
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.byKey(const ValueKey('home_attention_card')), findsNothing);
    expect(find.text('需要留意'), findsNothing);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.byKey(const ValueKey('home_family_card')), findsNothing);
    expect(find.text('家庭动态'), findsNothing);
    // 核心区块仍在（v2.3 首页可滚动：逐个滚到可见再断言）。
    expect(find.byKey(const ValueKey('home_card_date')), findsOneWidget);
    for (final k in const [
      'home_card_metrics',
      'home_card_today',
      'home_card_quick',
    ]) {
      await _reveal(tester, find.byKey(ValueKey(k)));
      expect(find.byKey(ValueKey(k)), findsOneWidget, reason: '核心区块 $k 不应被误隐藏');
    }
    // 一路滚到底，按需卡即使加入 order 也无空壳。
    await tester.drag(
      find.byKey(const ValueKey('home_scroll')),
      const Offset(0, -2000),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.text('需要留意'), findsNothing);
    expect(find.text('家庭动态'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('按需浮现独立判断：仅有家庭动态 → 只显示家庭动态；仅有待留意 → 只显示需要留意', (tester) async {
    _useViewport(tester);
    // 仅有家庭动态（待核对/快递/交接/作业全部为空）。
    final onlyFamily = _fixture(attention: false, family: true);
    onlyFamily.memberSettings = <String, dynamic>{'home_json': addedOrderJson};
    await _pump(tester, _shell(onlyFamily));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.text('需要留意'), findsNothing);
    await _reveal(tester, find.byKey(const ValueKey('home_card_family')));
    expect(find.byKey(const ValueKey('home_card_family')), findsOneWidget);
    // 滚到底也不出现空的「需要留意」。
    await tester.drag(
      find.byKey(const ValueKey('home_scroll')),
      const Offset(0, -2000),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);

    // 仅有需要留意（清掉聊天 + 交接）。
    final onlyAttention = _fixture(attention: true, family: false);
    onlyAttention.taskHandoffs = <Map<String, dynamic>>[];
    onlyAttention.memberSettings = <String, dynamic>{
      'home_json': addedOrderJson,
    };
    await _pump(tester, _shell(onlyAttention));
    expect(tester.takeException(), isNull);
    await _reveal(tester, find.byKey(const ValueKey('home_card_reminders')));
    expect(find.byKey(const ValueKey('home_card_reminders')), findsOneWidget);
    expect(find.text('需要留意'), findsOneWidget);
    // 滚到底也不出现空的「家庭动态」。
    await tester.drag(
      find.byKey(const ValueKey('home_scroll')),
      const Offset(0, -2000),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.text('家庭动态'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v2.3 默认首页：卡片预算内 8 张默认卡片均可滚动到达；首屏有搜索/扫描/全部功能；底部入口打开同一目录', (
    tester,
  ) async {
    _useViewport(tester);
    final state = _fixture();
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);

    final pos = _homeScroll(tester);
    expect(pos.axis, Axis.vertical);
    expect(find.byKey(const ValueKey('home_scroll')), findsOneWidget);
    expect(pos.maxScrollExtent.isFinite, isTrue, reason: '首页可自然滚动，不强制一屏');
    // 首屏顶部三入口：全部功能 › / 搜索 / 扫描，均可点且不被遮挡。
    expect(
      find.byKey(const ValueKey('home_all_features_icon')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home_search_entry')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home_scan_entry')).hitTestable(),
      findsOneWidget,
    );
    // 保留卡片预算：默认预设仍是 8 张卡片（不堆新的重复快捷区）；每张都能滚动到达。
    expect(HomeDashboardPrefs.defaults.order.length, 8);
    for (final c in HomeDashboardPrefs.defaults.order) {
      final f = find.byKey(ValueKey('home_card_${c.id}'));
      await _reveal(tester, f);
      expect(f, findsOneWidget, reason: '默认卡片 ${c.id} 应可滚动到达');
    }
    final brief = find.byKey(const ValueKey('home_card_briefing'));
    expect(brief, findsOneWidget);
    expect(brief.hitTestable(), findsOneWidget);
    expect(_inKey('home_card_briefing', find.text('今日简报')), findsOneWidget);
    expect(
      _inKey(
        'home_card_briefing',
        find.byKey(const ValueKey('home_briefing_badge')),
      ),
      findsOneWidget,
    );
    expect(
      _inKey('home_card_briefing', find.textContaining('央行发布最新利率决议')),
      findsOneWidget,
    );

    // 底部「全部功能」入口（与右上胶囊同一目录）：点开带搜索的功能面板。
    final footer = find.byKey(const ValueKey('home_all_features_btn'));
    await _reveal(tester, footer);
    expect(footer.hitTestable(), findsOneWidget, reason: '底部「全部功能」应可点击');
    await tester.tap(footer);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('feature_directory_search')),
      findsOneWidget,
    );
    // v1.7 新工具统一并入目录（v2.3 H3）：按名称搜索直达，跨角色工具也能找到。
    for (final label in const [
      '作业助手',
      '我的排班',
      '任务交接',
      '对账',
      '固定支出',
      '本周视图',
      '首页偏好',
      '家庭聊天',
    ]) {
      await tester.enterText(
        find.byKey(const ValueKey('feature_directory_search')),
        label,
      );
      await tester.pumpAndSettle();
      expect(
        find.text(label, skipOffstage: false),
        findsWidgets,
        reason: '目录搜索应能直达 v1.7 工具：$label',
      );
    }
    // v1.6 八项工具也都在目录里可按名称搜到（旧 spotlight 独立分区已并入统一目录）。
    for (final label in const [
      '自动记账健康',
      '健康趋势',
      '价格追踪',
      '纪念日',
      'AI 报告',
      '记账规则',
      '家庭用药',
      '资产折旧',
    ]) {
      await tester.enterText(
        find.byKey(const ValueKey('feature_directory_search')),
        label,
      );
      await tester.pumpAndSettle();
      expect(
        find.text(label, skipOffstage: false),
        findsWidgets,
        reason: '目录搜索应能直达 v1.6 工具：$label',
      );
    }
  });

  testWidgets('滚动后记忆：首页偏好 home_json 的排序/置顶/隐藏仍生效，坏 JSON 回退默认', (tester) async {
    // 本用例一次对比多张卡片的纵向位置，用加高视口让它们同时在场（布局按宽度/字号自适应，与高度无关）。
    _useViewport(tester, height: 2600);
    final state = _fixture();
    state.memberSettings = <String, dynamic>{
      'home_json': '{"order":["today","metrics","date","quick"],"hidden":["family"],"pinned":["today"]}',
    };
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.byKey(const ValueKey('home_card_date')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_metrics')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_today')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
    final todayTop = tester
        .getRect(find.byKey(const ValueKey('home_card_today')))
        .top;
    final metricsTop = tester
        .getRect(find.byKey(const ValueKey('home_card_metrics')))
        .top;
    final dateTop = tester
        .getRect(find.byKey(const ValueKey('home_card_date')))
        .top;
    expect(todayTop, lessThan(metricsTop), reason: '置顶的「接下来」应排到预算卡之前');
    expect(metricsTop, lessThan(dateTop), reason: 'order 生效：metrics 在 date 之前');

    // 坏 JSON：回退默认顺序，不崩溃。
    final bad = _fixture();
    bad.memberSettings = <String, dynamic>{'home_json': '{broken json'};
    await _pump(tester, _shell(bad));
    expect(tester.takeException(), isNull);
    final dateTop2 = tester
        .getRect(find.byKey(const ValueKey('home_card_date')))
        .top;
    final metricsTop2 = tester
        .getRect(find.byKey(const ValueKey('home_card_metrics')))
        .top;
    final timelineTop2 = tester
        .getRect(find.byKey(const ValueKey('home_card_today')))
        .top;
    expect(dateTop2, lessThan(metricsTop2));
    expect(metricsTop2, lessThan(timelineTop2));
    // 默认预设不含按需模块；简报仍在默认预设末尾。
    expect(find.byKey(const ValueKey('home_card_family')), findsNothing);
    expect(find.byKey(const ValueKey('home_card_briefing')), findsOneWidget);
  });

  testWidgets('隐藏「需要留意」：即使显式加入 order，hidden 也让它完全不渲染', (tester) async {
    _useViewport(tester);
    final state = _fixture();
    state.memberSettings = <String, dynamic>{
      'home_json': '{"order":["date","weather","metrics","oil","ai","today","quick","reminders","briefing"],"hidden":["reminders"]}',
    };
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_card_reminders')), findsNothing);
    expect(find.text('需要留意'), findsNothing);
    // 隐藏「需要留意」不影响唯一待核对入口；预算卡不再重复旧徽标。
    expect(_inKey('home_hero_card', find.text('待核对 2 笔')), findsNothing);
    expect(find.byKey(const ValueKey('home_pending_badge')), findsNothing);
  });

  testWidgets('深色模式：首页底色从当前 ColorScheme.surface 派生（不是旧色板），文字与卡片不溢出', (
    tester,
  ) async {
    _useViewport(tester);
    final state = _fixture();
    // 用非默认种子，确保深色底色确实从主题派生（默认种子的深色 surface 恰为旧色板 0xFF111318）。
    const seed = Color(0xFF8E24AA);
    await _pump(tester, _shell(state, dark: true, seed: seed));
    expect(tester.takeException(), isNull);
    final root = tester.widget<ColoredBox>(
      find.byKey(const ValueKey('home_root')),
    );
    final cs = Theme.of(tester.element(find.byKey(const ValueKey('home_root'))))
        .colorScheme;
    expect(cs.brightness, Brightness.dark);
    // v2.3：首页/常用/入口统一从 Theme.colorScheme 派生。
    expect(root.color, cs.surface);
    expect(root.color.computeLuminance(), lessThan(0.2), reason: '深色模式应为深底');
    expect(root.color, isNot(const Color(0xFF111318)), reason: '不应再硬编码旧色板');
    expect(cs.surface, isNot(const Color(0xFF111318)));
    expect(
      root.color,
      ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: seed,
      ).colorScheme.surface,
    );
    await _reveal(tester, find.byKey(const ValueKey('home_hero_card')));
    expect(_inKey('home_hero_card', find.textContaining('本月预算')), findsWidgets);
    await _reveal(tester, find.byKey(const ValueKey('home_card_weather')));
    expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
    await _reveal(tester, find.byKey(const ValueKey('home_card_ai')));
    expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
    await _reveal(tester, find.byKey(const ValueKey('home_favorites_card')));
    // 常用格文字颜色取自主题 onSurface（深色下为浅色），而不是旧的深色字。
    final label = tester.widget<Text>(
      _inKey('home_quick_expense', find.text('记一笔')),
    );
    expect(label.style?.color, cs.onSurface);
    expect(find.byKey(const ValueKey('home_quick_scan')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final width in const [320.0, 360.0]) {
    testWidgets('窄屏 ${width.toInt()}dp：完整数据下无溢出，顶栏/预算/时间轴/天气/油价/AI/我的常用都在', (
      tester,
    ) async {
      _useViewport(tester, width: width);
      final errors = <FlutterErrorDetails>[];
      final prev = FlutterError.onError;
      FlutterError.onError = errors.add;
      addTearDown(() => FlutterError.onError = prev);
      final state = _fixture();
      await _pump(tester, _shell(state));
      FlutterError.onError = prev;
      expect(tester.takeException(), isNull);
      expect(
        errors,
        isEmpty,
        reason:
            '${width.toInt()}dp 不应有 RenderFlex overflow：${errors.map((e) => e.exceptionAsString()).join('\n')}',
      );

      // 顶部：日期卡与四个顶栏入口（菜单 / 同步 / 全部功能 / 搜索 / 扫描）都完整落在屏宽内。
      expect(
        tester.getRect(find.byKey(const ValueKey('home_card_date'))).width,
        lessThanOrEqualTo(width),
      );
      for (final k in const [
        'home_menu_btn',
        'home_sync_dot',
        'home_all_features_icon',
        'home_search_entry',
        'home_scan_entry',
      ]) {
        final f = find.byKey(ValueKey(k));
        expect(f, findsOneWidget, reason: '窄屏顶栏缺少 $k');
        final r = tester.getRect(f);
        expect(r.right, lessThanOrEqualTo(width + 0.01), reason: '$k 超出屏宽');
        expect(r.height, greaterThanOrEqualTo(48), reason: '$k 点击区应 ≥48dp');
      }
      expect(
        _inKey('home_all_features_icon', find.byIcon(Icons.grid_view_rounded)),
        findsOneWidget,
      );

      // 关键内容在窄屏仍完整：逐张滚到可见再断言（首页可滚动，不强制一屏）。
      // 按首页实际顺序验证：天气在预算卡上方。先滚到下方再回头找上方卡片，
      // 会因 ListView 回收屏幕外子项而找不到；从天气开始顺着往下滚即可。
      await _reveal(tester, find.byKey(const ValueKey('home_card_weather')));
      expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
      await _reveal(tester, find.byKey(const ValueKey('home_hero_card')));
      expect(_inKey('home_hero_card', find.text('¥2,975.00')), findsOneWidget);
      // 今日去重：预算卡不再重复待核对徽标。
      expect(_inKey('home_hero_card', find.text('待核对 2 笔')), findsNothing);
      await _reveal(tester, find.byKey(const ValueKey('home_card_oil')));
      expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget);
      await _reveal(tester, find.byKey(const ValueKey('home_card_ai')));
      expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
      await _reveal(tester, find.byKey(const ValueKey('home_favorites_card')));
      expect(_inKey('home_favorites_card', find.text('我的常用')), findsOneWidget);
      for (final k in const [
        'home_quick_expense',
        'home_quick_todo',
        'home_fav_ai',
        'home_quick_family_chat',
      ]) {
        expect(find.byKey(ValueKey(k)), findsOneWidget);
        final r = tester.getRect(find.byKey(ValueKey(k)));
        expect(r.right, lessThanOrEqualTo(width + 0.01), reason: '窄屏 $k 超出屏宽');
        expect(r.height, greaterThanOrEqualTo(48), reason: '窄屏 $k 点击区应 ≥48dp');
      }
      // 两个窄屏宽度都允许自然滚动（320dp 下 4 格改 2 列）。
      expect(_homeScroll(tester).maxScrollExtent, greaterThan(0));
      if (width <= 320) {
        final r0 = tester.getRect(
          find.byKey(const ValueKey('home_quick_expense')),
        );
        final r1 = tester.getRect(
          find.byKey(const ValueKey('home_quick_todo')),
        );
        final r2 = tester.getRect(find.byKey(const ValueKey('home_fav_ai')));
        final r3 = tester.getRect(
          find.byKey(const ValueKey('home_quick_family_chat')),
        );
        // Wrap 是行优先：第 1/3 格在左列，第 2/4 格在右列。
        expect(r1.top, closeTo(r0.top, 0.5), reason: '320dp 下第 1、2 格应在同一行');
        expect(r1.left, closeTo(r3.left, 0.5), reason: '320dp 下第 2、4 格同处右列');
        expect(r2.left, closeTo(r0.left, 0.5), reason: '320dp 下第 3 格应换到下一行左侧');
        expect(r2.top, greaterThan(r0.bottom - 0.5));
        expect(r3.top, closeTo(r2.top, 0.5), reason: '第 3、4 格应同处第二行');
      }
      // 继续滚到底（简报/底部入口）也无异常。
      await tester.drag(
        find.byKey(const ValueKey('home_scroll')),
        const Offset(0, -2500),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(errors, isEmpty);
    });

    testWidgets(
      '窄屏 ${width.toInt()}dp + 大字体 1.6x：顶栏「全部功能」不消失、常用区自然变 2 列可滚动、无溢出',
      (tester) async {
        _useViewport(tester, width: width);
        final errors = <FlutterErrorDetails>[];
        final prev = FlutterError.onError;
        FlutterError.onError = errors.add;
        addTearDown(() => FlutterError.onError = prev);
        final state = _fixture();
        await _pump(tester, _shell(state, textScale: 1.6));
        FlutterError.onError = prev;
        expect(tester.takeException(), isNull);
        expect(
          errors,
          isEmpty,
          reason:
              '${width.toInt()}dp @1.6x 不应有溢出：${errors.map((e) => e.exceptionAsString()).join('\n')}',
        );
        final pos = _homeScroll(tester);
        expect(pos.maxScrollExtent, greaterThan(0));
        // 字体真的放大了。
        expect(
          MediaQuery.of(
            tester.element(find.byKey(const ValueKey('home_scroll'))),
          ).textScaler.scale(15.5),
          closeTo(15.5 * 1.6, 0.01),
        );
        // 大字体下顶栏仍完整可点：「全部功能」胶囊不消失、不溢出右侧。
        final all = find.byKey(const ValueKey('home_all_features_icon'));
        expect(all, findsOneWidget);
        expect(all.hitTestable(), findsOneWidget);
        expect(tester.getRect(all).right, lessThanOrEqualTo(width + 0.01));
        expect(
          _inKey(
            'home_all_features_icon',
            find.byIcon(Icons.grid_view_rounded),
          ),
          findsOneWidget,
        );
        // 顶栏容器高度不随大字体重叠出界。
        final headerRect = tester.getRect(
          find.byKey(const ValueKey('home_card_date')),
        );
        expect(headerRect.height, greaterThanOrEqualTo(120));

        // 大字体（或窄屏）下「我的常用」自动改 2 列：四格均可达、不超出屏宽、每格 ≥48dp。
        await _reveal(
          tester,
          find.byKey(const ValueKey('home_favorites_card')),
        );
        expect(
          _inKey('home_favorites_card', find.text('我的常用')),
          findsOneWidget,
        );
        final r0 = tester.getRect(
          find.byKey(const ValueKey('home_quick_expense')),
        );
        final r1 = tester.getRect(
          find.byKey(const ValueKey('home_quick_todo')),
        );
        final r2 = tester.getRect(find.byKey(const ValueKey('home_fav_ai')));
        final r3 = tester.getRect(
          find.byKey(const ValueKey('home_quick_family_chat')),
        );
        for (final r in [r0, r1, r2, r3]) {
          expect(
            r.right,
            lessThanOrEqualTo(width + 0.01),
            reason: '大字体常用格超出屏宽',
          );
          expect(
            r.height,
            greaterThanOrEqualTo(48),
            reason: '大字体常用格点击区应 ≥48dp',
          );
        }
        // Wrap 是行优先：第 1/2 格第一行（左/右），第 3/4 格第二行（左/右）。
        expect(r1.top, closeTo(r0.top, 0.5), reason: '大字体下第 1、2 格应在同一行');
        expect(r1.left, closeTo(r3.left, 0.5), reason: '大字体下第 2、4 格同处右列');
        expect(r2.left, closeTo(r0.left, 0.5), reason: '大字体下第 3 格应在下一行左侧');
        expect(r2.top, greaterThan(r0.bottom - 0.5));
        expect(r3.top, closeTo(r2.top, 0.5), reason: '第 3、4 格应同处第二行');
        expect(tester.takeException(), isNull);

        // 时间轴标题仍可读（字体放大后不裁切）。
        await _reveal(tester, find.byKey(const ValueKey('home_card_today')));
        final title = tester.widget<Text>(
          _inKey('home_card_today', find.text('接下来')),
        );
        expect(title.data, '接下来');

        // AI 独立卡输入条在大字体下仍 ≥56dp。
        await _reveal(tester, find.byKey(const ValueKey('home_card_ai')));
        final aiPill = find.byKey(
          const ValueKey('home_ai_entry'),
          skipOffstage: false,
        );
        expect(aiPill, findsOneWidget);
        expect(
          tester.getRect(find.byKey(const ValueKey('home_ai_entry'))).height,
          greaterThanOrEqualTo(56),
        );

        // 一路滚到底也无异常。
        await tester.drag(
          find.byKey(const ValueKey('home_scroll')),
          const Offset(0, -3000),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(errors, isEmpty);
      },
    );
  }

  testWidgets('课程场景：时间轴优先展示课程与班次语义信息，仍不超过 3 条', (tester) async {
    _useViewport(tester);
    final state = _fixture(attention: false, family: false);
    state.sceneMode = 'student';
    final now = DateTime.now();
    final today = _day(now);
    state.courses = [
      {
        'id': 'c1',
        'name': '高等数学',
        'weekday': now.weekday,
        'start_time': '23:58',
        'end_time': '23:59',
        'location': '教三 201',
        'start_week': 1,
        'end_week': 20,
      },
      {
        'id': 'c2',
        'name': '大学英语',
        'weekday': now.weekday,
        'start_time': '23:59',
        'end_time': '23:59',
        'location': '外语楼 101',
        'start_week': 1,
        'end_week': 20,
      },
    ];
    state.todos = [
      {
        'id': 'tt1',
        'title': '晚间复盘',
        'is_completed': 0,
        'is_top_focus': 0,
        'due_date': today,
        'created_at': '$today 08:00:00',
      },
    ];
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    final data = HomeDashboardData.fromState(state, now: DateTime.now());
    expect(data.schedule.length, lessThanOrEqualTo(3));
    for (var i = 0; i < data.schedule.length; i++) {
      expect(find.byKey(ValueKey('home_schedule_item_$i')), findsOneWidget);
    }
    expect(
      find.byKey(ValueKey('home_schedule_item_${data.schedule.length}')),
      findsNothing,
    );
    if (data.schedule.isNotEmpty) {
      expect(
        _inKey(
          'home_card_today',
          find.textContaining(data.schedule.first.title),
        ),
        findsWidgets,
      );
    }
  });

  testWidgets('首页焦点卡直达我接手的家庭代取卡（复用已加载 pickupCards，不逐卡请求）', (tester) async {
    _useViewport(tester);
    final state = _fixture(attention: false, family: false, timeline: false);
    final now = DateTime.now();
    final today = _day(now);
    state.pickupCards = [
      <String, dynamic>{
        'id': 'pc1',
        'title': '驿站大件包裹',
        'status': 'accepted',
        'owner_id': 'm2',
        'owner_name': '妈妈',
        'assignee_id': 'm1',
        'assignee_name': '我',
        'pickup_by': '${today}T18:00:00',
        'updated_at': '${today}T08:00:00',
        'version': 2,
        'reminders': <Map<String, dynamic>>[],
      },
    ];
    await _pump(tester, _shell(state));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_focus_card')), findsOneWidget);
    expect(find.text('驿站大件包裹'), findsWidgets);
    expect(find.textContaining('我已接手，待取件'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('home_focus_primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    // 直达「代取卡详情」弹层，而不是只打开家庭计划/购物清单。
    expect(find.text('代取卡详情'), findsOneWidget);
    expect(find.text('驿站大件包裹'), findsWidgets);
  });
}
