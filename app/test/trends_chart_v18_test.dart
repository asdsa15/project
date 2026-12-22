// v2.0 趋势图（fl_chart + 双视角）测试。
//
// 覆盖：
//  (a) 各图表在 fl_chart 下正常渲染（LineChart / BarChart / PieChart），数值与范围正确；
//  (b) 点选 / 长按数据点出现 Tooltip（含数值与日期），点空白 / 松手 / 点圆心可收起；
//  (c) 双视角口径：现金流视角=实际发生额；净消费视角=支出−退款、收入−退款入账、结余一致；
//      区块内切换控件 key 可点，图线、金额、环形图、预算同步变化；
//  (d) 空数据 / 单数据点 / 窄屏 320 / 大字体不溢出；
//  (e) 深色模式渲染与颜色提亮；
//  (f) 180 天日数据渲染与点选。
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/report_service.dart';
import 'package:lifeos_app/widgets/trends/trend_charts.dart';
import 'package:lifeos_app/widgets/trends/trend_view_math.dart';
import 'package:lifeos_app/widgets/trends/trends_report_section.dart';

// ---------------------------------------------------------------------------
// 夹具
// ---------------------------------------------------------------------------

const Key _kExpenseTip = Key('trend-expense-tooltip');
const Key _kNetTip = Key('trend-net-tooltip');
const Key _kCategoryTip = Key('trend-category-tooltip');

/// 与 trend_charts.dart 内 `_kLeftReserved` 一致：左侧 Y 轴标题预留宽度。
const double _kLeftReserved = 46;

String _nextDay(String ymd) {
  final d = DateTime.utc(int.parse(ymd.substring(0, 4)), int.parse(ymd.substring(5, 7)), int.parse(ymd.substring(8, 10)))
      .add(const Duration(days: 1));
  return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}

TrendPointModel _point(String key, String label, {double expense = 0, double income = 0, int count = 1}) =>
    TrendPointModel(
      key: key,
      label: label,
      start: key,
      end: _nextDay(key),
      expense: expense,
      income: income,
      net: income - expense,
      count: count,
    );

/// 三天数据：支出 100+200+100=400；收入 200+300+0=500；结余 100。
/// 退款 50 落在 2026-12-19（餐饮）→ 净消费视角支出 350、收入 450、结余仍 100。
final List<TrendPointModel> _points = <TrendPointModel>[
  _point('2026-12-18', '12-18', expense: 100, income: 200, count: 2),
  _point('2026-12-19', '12-19', expense: 200, income: 300, count: 3),
  _point('2026-12-20', '12-20', expense: 100, income: 0, count: 1),
];

const List<TrendCategory> _categories = <TrendCategory>[
  TrendCategory(category: '餐饮', amount: 300, count: 4, sharePct: 75, colorIndex: 0),
  TrendCategory(category: '交通', amount: 100, count: 2, sharePct: 25, colorIndex: 2),
];

const TrendBudgetItem _foodBudget = TrendBudgetItem(
  category: '餐饮',
  budget: 400,
  spent: 300,
  remaining: 100,
  usedPct: 75,
  status: '正常',
  overBudget: false,
  nearLimit: false,
);

const TrendBudgetItem _trafficBudget = TrendBudgetItem(
  category: '交通',
  budget: 200,
  spent: 100,
  remaining: 100,
  usedPct: 50,
  status: '正常',
  overBudget: false,
  nearLimit: false,
);

const TrendBudget _budget = TrendBudget(
  month: '2026-12',
  hasAny: true,
  hasTotal: true,
  derivedTotal: false,
  totalBudget: 600,
  totalSpent: 400,
  remaining: 200,
  usedPct: 66.7,
  overBudget: false,
  items: <TrendBudgetItem>[_foodBudget, _trafficBudget],
);

ReportTrendsModel _trends() => ReportTrendsModel(
      granularity: 'day',
      anchor: '2026-12-20',
      timezone: 'Asia/Shanghai',
      rangeStart: '2026-12-18',
      rangeEnd: '2026-12-20',
      buckets: 3,
      points: _points,
      categories: _categories,
      totalsExpense: 400,
      totalsIncome: 500,
      totalsNet: 100,
      totalsCount: 6,
      budget: _budget,
      hasData: true,
    );

const TrendBudget _emptyBudget = TrendBudget(
  month: '2026-12',
  hasAny: false,
  hasTotal: false,
  derivedTotal: false,
  totalBudget: null,
  totalSpent: 0,
  remaining: null,
  usedPct: null,
  overBudget: false,
  items: <TrendBudgetItem>[],
);

/// 账本流水行（`AppState.transactions` 的原始 JSON 形态）。
Map<String, dynamic> _refundRow({
  String id = 'r1',
  String? kind = 'refund',
  String? type = 'income',
  num amount = 50,
  String occurredAt = '2026-12-19T12:00:00+08:00',
  String? category = '餐饮',
  String? note = '午餐退款',
  String? confirmStatus = 'confirmed',
  Object? deletedAt,
  String? relatedTxnNo,
}) =>
    <String, dynamic>{
      'id': id,
      'kind': kind,
      'type': type,
      'amount': amount,
      'occurred_at': occurredAt,
      'category': category,
      'note': note,
      'confirm_status': confirmStatus,
      'deleted_at': deletedAt,
      'related_txn_no': relatedTxnNo,
    };

class _FakeTrendsReportService extends ReportService {
  _FakeTrendsReportService(this.trends) : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final ReportTrendsModel trends;
  final List<String> requests = <String>[];

  @override
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) async {
    requests.add(granularity);
    return trends;
  }
}

void _useSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  double width = 360,
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) async {
  final theme = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: ColorScheme.fromSeed(seedColor: kTrendExpenseColor, brightness: brightness),
  );
  await tester.pumpWidget(MaterialApp(
    theme: theme,
    builder: (BuildContext context, Widget? inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner ?? const SizedBox.shrink(),
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        child: Center(child: SizedBox(width: width, child: child)),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _pumpSection(
  WidgetTester tester,
  AppState state,
  ReportService service, {
  double width = 800,
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) async {
  final theme = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: ColorScheme.fromSeed(seedColor: kTrendExpenseColor, brightness: brightness),
  );
  await tester.pumpWidget(MaterialApp(
    theme: theme,
    builder: (BuildContext context, Widget? inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
      child: inner ?? const SizedBox.shrink(),
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        child: Center(
          child: SizedBox(
            width: width,
            child: TrendsReportSection(state: state, reportService: service),
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

/// 折线图第 [index] 个数据点（[count] 个点）在屏幕上的像素位置。
/// 与 trend_charts.dart 内像素映射一致：x 轴按索引线性分布；单点居中。
Offset _linePointAt(WidgetTester tester, int index, int count) {
  final rect = tester.getRect(find.byType(LineChart));
  final usable = rect.width - _kLeftReserved;
  final raw = rect.left + _kLeftReserved + (count <= 1 ? 0.5 : index / (count - 1)) * usable;
  // 首尾数据点落在绘图区边界（= RenderBox 边缘）上，边界像素不属于命中区域，
  // 因此向内收 1px；fl_chart 的 touchSpotThreshold=24 仍会命中该点。
  final dx = raw.clamp(rect.left + _kLeftReserved, rect.right - 1.0);
  // 折线图绘图区高度 = 200 − 22，取纵向中点即可（fl_chart 只按 X 距离命中）。
  return Offset(dx, rect.top + (rect.height - 22) / 2);
}

/// 柱状图第 [index] 根柱子的水平中心（与 trend_charts.dart 的 spaceAround 布局一致）。
Offset _barPointAt(WidgetTester tester, int index, int count) {
  final rect = tester.getRect(find.byType(BarChart));
  final usable = rect.width - _kLeftReserved;
  final barW = math.min(20.0, math.max(3.0, usable / count * 0.55));
  final eachSpace = (usable - count * barW) / (2 * count);
  final dx = rect.left + _kLeftReserved + eachSpace * (2 * index + 1) + barW * (index + 0.5);
  // 图表总高 152，其中 BarChart 区域 134；正值柱的柱子位于零线以上。
  return Offset(dx, rect.top + rect.height * 0.42);
}

/// 环形图扇区内的点：环心到半径 41，角度 [angleDeg]（0° 向右）。
Offset _piePoint(WidgetTester tester, {double radius = 41, double angleDeg = -45}) {
  final c = tester.getRect(find.byType(PieChart)).center;
  final a = angleDeg * math.pi / 180;
  return Offset(c.dx + radius * math.cos(a), c.dy + radius * math.sin(a));
}

Finder _inTip(Key key, String text) =>
    find.descendant(of: find.byKey(key), matching: find.text(text));

void main() {
  // -------------------------------------------------------------------------
  // (a) 渲染
  // -------------------------------------------------------------------------
  testWidgets('(a) 四类图表：折线 / 柱状 / 环形由 fl_chart 渲染，预算进度为原生进度条', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1600));
    final refunds = extractTrendRefunds(<dynamic>[_refundRow()]);
    await _pump(
      tester,
      Column(
        children: <Widget>[
          ExpenseTrendChart(points: _points, refunds: refunds, granularity: 'day'),
          NetBarChart(points: _points, refunds: refunds, granularity: 'day'),
          CategoryDonutChart(categories: _categories, total: 400),
          BudgetBarsChart(items: _budget.items),
        ],
      ),
    );

    final LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.length, 2);
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 200, 100]);
    expect(line.data.lineBarsData[1].spots.map((FlSpot s) => s.y).toList(), <double>[200, 300, 0]);
    expect(line.data.minX, 0);
    expect(line.data.maxX, 2);
    expect(line.data.lineTouchData.enabled, isTrue);

    final BarChart bar = tester.widget<BarChart>(find.byType(BarChart));
    expect(bar.data.barGroups.length, 3);
    expect(bar.data.barGroups.map((BarChartGroupData g) => g.barRods.first.toY).toList(), <double>[100, 100, -100]);
    expect(bar.data.barTouchData.enabled, isTrue);

    final PieChart pie = tester.widget<PieChart>(find.byType(PieChart));
    expect(pie.data.sections.length, 2);
    expect(pie.data.sections.map((PieChartSectionData s) => s.value).toList(), <double>[300, 100]);
    expect(pie.data.pieTouchData.enabled, isTrue);

    // 预算进度：非坐标图，保持原生进度条 + 数值文案。
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    expect(find.text('¥300 / ¥400'), findsOneWidget);
    expect(find.text('¥100 / ¥200'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // -------------------------------------------------------------------------
  // (b) Tooltip
  // -------------------------------------------------------------------------
  testWidgets('(b) 折线图点选数据点弹出 Tooltip（数值 + 日期），切点更新，点空白收起', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 900));
    await _pump(tester, ExpenseTrendChart(points: _points));
    expect(find.byKey(_kExpenseTip), findsNothing);

    await tester.tapAt(_linePointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-19'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥200'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥300'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '结余 ¥100'), findsOneWidget);

    // 点选另一个数据点：Tooltip 切换到该点。
    await tester.tapAt(_linePointAt(tester, 0, 3));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-18'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥100'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-19'), findsNothing);

    // 点空白（远离任何数据点，超出 24px 命中阈值）收起。
    final Rect rect = tester.getRect(find.byType(LineChart));
    await tester.tapAt(Offset(rect.left + 10, rect.top + 20));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('(b2) 长按显示 Tooltip、松手收起；柱状图与环形图点选出现 Tooltip 并可收起', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1500));
    await _pump(
      tester,
      Column(
        children: <Widget>[
          ExpenseTrendChart(points: _points),
          const SizedBox(height: 12),
          NetBarChart(points: _points),
          const SizedBox(height: 12),
          CategoryDonutChart(categories: _categories, total: 400),
        ],
      ),
    );

    // --- 长按折线图第 3 个点（12-20，支出 100 / 收入 0 → 结余 -100）
    final TestGesture gesture = await tester.startGesture(_linePointAt(tester, 2, 3));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 150));
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-20'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥100'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥0'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '结余 -¥100'), findsOneWidget);
    // 松手（长按结束）收起。
    await gesture.up();
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsNothing);

    // --- 柱状图点选第 2 根柱子（12-19：支出 200 / 收入 300 / 结余 100）
    await tester.tapAt(_barPointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kNetTip), findsOneWidget);
    expect(_inTip(_kNetTip, '12-19'), findsOneWidget);
    expect(_inTip(_kNetTip, '结余 ¥100'), findsOneWidget);
    expect(_inTip(_kNetTip, '支出 ¥200'), findsOneWidget);
    expect(_inTip(_kNetTip, '收入 ¥300'), findsOneWidget);
    // 点另一根柱子：Tooltip 切换（12-18：结余 100）。
    await tester.tapAt(_barPointAt(tester, 0, 3));
    await tester.pump();
    expect(find.byKey(_kNetTip), findsOneWidget);
    expect(_inTip(_kNetTip, '12-18'), findsOneWidget);
    expect(_inTip(_kNetTip, '支出 ¥100'), findsOneWidget);

    // --- 环形图点选第一个扇区（从正上方 -90° 顺时针起，餐饮 300 占 75%）
    await tester.tapAt(_piePoint(tester, radius: 41, angleDeg: -45));
    await tester.pump();
    expect(find.byKey(_kCategoryTip), findsOneWidget);
    expect(_inTip(_kCategoryTip, '餐饮'), findsOneWidget);
    expect(_inTip(_kCategoryTip, '金额 ¥300'), findsOneWidget);
    expect(_inTip(_kCategoryTip, '占比 75.0%'), findsOneWidget);
    expect(_inTip(_kCategoryTip, '笔数 4'), findsOneWidget);

    // 点环心空洞：不命中任何扇区 → 收起。
    await tester.tapAt(tester.getRect(find.byType(PieChart)).center);
    await tester.pump();
    expect(find.byKey(_kCategoryTip), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // -------------------------------------------------------------------------
  // (c) 双视角口径
  // -------------------------------------------------------------------------
  test('(c0) 双视角纯函数：现金流=原值；净消费=支出−退款、收入−退款入账，结余一致；分类与预算同步', () {
    final List<TrendRefund> refunds = extractTrendRefunds(<dynamic>[_refundRow()]);
    expect(refunds.length, 1);
    expect(refunds.single.amount, 50);
    expect(refunds.single.category, '餐饮');

    final TrendRefundIndex idx = TrendRefundIndex.build(refunds, _points, granularity: 'day');
    expect(idx.total, 50);
    expect(idx.byPointKey['2026-12-19'], 50);
    expect(idx.refundFor(_points[1]), 50);
    expect(idx.refundFor(_points[0]), 0);
    expect(idx.refundsInMonth('2026-12'), 50);

    final TrendTotalsView cash = trendTotalsForMode(
      mode: TrendViewMode.cashflow,
      totalsExpense: 400,
      totalsIncome: 500,
      totalsNet: 100,
      refundInRange: idx.total,
    );
    expect(<double>[cash.expense, cash.income, cash.net], <double>[400, 500, 100]);

    final TrendTotalsView net = trendTotalsForMode(
      mode: TrendViewMode.net,
      totalsExpense: 400,
      totalsIncome: 500,
      totalsNet: 100,
      refundInRange: idx.total,
    );
    expect(<double>[net.expense, net.income, net.net, net.refund], <double>[350, 450, 100, 50]);

    // 单桶：12-19 现金 200/300/100 → 净 150/250/100。
    final TrendBucketView cashBucket = trendBucketView(_points[1], idx.refundFor(_points[1]), TrendViewMode.cashflow);
    expect(<double>[cashBucket.expense, cashBucket.income, cashBucket.net], <double>[200, 300, 100]);
    final TrendBucketView netBucket = trendBucketView(_points[1], idx.refundFor(_points[1]), TrendViewMode.net);
    expect(<double>[netBucket.expense, netBucket.income, netBucket.net, netBucket.refund], <double>[150, 250, 100, 50]);
    // 无退款的桶两视角一致。
    final TrendBucketView cashBucket0 = trendBucketView(_points[0], 0, TrendViewMode.cashflow);
    final TrendBucketView netBucket0 = trendBucketView(_points[0], 0, TrendViewMode.net);
    expect(<double>[cashBucket0.expense, cashBucket0.income], <double>[netBucket0.expense, netBucket0.income]);

    // 分类净额：餐饮 300−50=250（占净额 350 的 71.4%），交通 100（28.6%）。
    expect(identical(trendNetCategories(_categories, const <TrendRefund>[]), _categories), isTrue);
    final List<TrendCategory> netCats = trendNetCategories(_categories, idx.inRange, netTotal: net.expense);
    expect(netCats.map((TrendCategory c) => c.category).toList(), <String>['餐饮', '交通']);
    expect(netCats.map((TrendCategory c) => c.amount).toList(), <double>[250, 100]);
    expect(netCats.map((TrendCategory c) => c.sharePct).toList(), <double>[71.4, 28.6]);
    expect(netCats.map((TrendCategory c) => c.count).toList(), <int>[4, 2]);

    // 预算：净消费视角按当月已确认退款抵减已花；现金流视角原样返回。
    expect(identical(trendBudgetForMode(_budget, refunds, TrendViewMode.cashflow), _budget), isTrue);
    final TrendBudget netBudget = trendBudgetForMode(_budget, refunds, TrendViewMode.net);
    expect(netBudget.hasAny, isTrue);
    expect(netBudget.totalSpent, 350);
    expect(netBudget.remaining, 250);
    expect(netBudget.usedPct, 58.3);
    expect(netBudget.overBudget, isFalse);
    expect(netBudget.items.first.category, '餐饮');
    expect(netBudget.items.first.spent, 250);
    expect(netBudget.items.first.remaining, 150);
    expect(netBudget.items.first.usedPct, 62.5);
    expect(netBudget.items.first.status, '正常');
    expect(netBudget.items.last.spent, 100);
    expect(netBudget.items.last.usedPct, 50);

    // 退款超过支出时，分类净额不为负、预算已花不为负。
    final List<TrendCategory> floored = trendNetCategories(
      const <TrendCategory>[TrendCategory(category: '餐饮', amount: 30, count: 1, sharePct: 100, colorIndex: 0)],
      <TrendRefund>[TrendRefund(amount: 80, occurredAt: DateTime.utc(2026, 12, 19), category: '餐饮')],
      netTotal: 0,
    );
    // 超出部分不摊给其它分类、也不产生负的分类金额：汇总为一条负向「退款抵减」对照项
    // （count=0，表示不是额外的一笔消费），总净额仍不为负。
    expect(floored, hasLength(1));
    expect(floored.single.category, kTrendRefundOffsetLabel);
    expect(floored.single.amount, -50);
    expect(floored.single.count, 0);
    final TrendBudget flooredBudget = trendBudgetForMode(
      _budget,
      <TrendRefund>[TrendRefund(amount: 9999, occurredAt: DateTime.utc(2026, 12, 19), category: '餐饮')],
      TrendViewMode.net,
    );
    expect(flooredBudget.totalSpent, 0);
    expect(flooredBudget.items.first.spent, 0);
  });

  test('(c0b) 退款识别：仅已确认、未软删的 kind=refund（或旧 type=refund）入账；按原支出分类归属', () {
    final List<dynamic> rows = <dynamic>[
      _refundRow(id: 'legacy', kind: null, type: 'refund', amount: 20, category: '退款', occurredAt: '2026-12-19T08:00:00+08:00'),
      _refundRow(id: 'kept'),
      // 以下均不应计入：
      _refundRow(id: 'not-refund', kind: 'expense', type: 'expense', amount: 999, category: '餐饮'),
      _refundRow(id: 'income', kind: 'income', type: 'income', amount: 8000, category: '工资', note: '12 月工资'),
      _refundRow(id: 'pending', confirmStatus: 'pending', amount: 30),
      _refundRow(id: 'deleted', deletedAt: '2026-12-20T00:00:00.000Z', amount: 40),
      _refundRow(id: 'transfer', kind: 'transfer', type: 'transfer', category: '转账', amount: 500),
      _refundRow(id: 'repayment', kind: 'repayment', type: 'repayment', category: '还款', amount: 600),
    ];
    final List<TrendRefund> refunds = extractTrendRefunds(rows);
    expect(refunds.map((TrendRefund r) => r.amount).toList(), <double>[20, 50]);
    // 旧的「退款」伪分类归一为未分类。
    expect(refunds.first.category, kTrendUncategorized);
    expect(refunds.last.category, '餐饮');

    // 退款行自身没带分类时，按关联的原支出交易分类归属。
    final List<TrendRefund> attributed = extractTrendRefunds(<dynamic>[
      _refundRow(id: 'r9', category: null, note: '退款', amount: 30, relatedTxnNo: 'o1', occurredAt: '2026-12-19T13:00:00+08:00'),
      <String, dynamic>{'id': 'o1', 'kind': 'expense', 'type': 'expense', 'amount': 30, 'category': '交通'},
    ]);
    expect(attributed.single.amount, 30);
    expect(attributed.single.category, '交通');

    // 非本成员的退款被排除。
    final List<TrendRefund> mine = extractTrendRefunds(<dynamic>[
      <String, dynamic>{..._refundRow(id: 'other'), 'owner_id': 'someone-else'},
    ], ownerId: 'me');
    expect(mine, isEmpty);
  });

  testWidgets('(c1) 区块内切换双视角：折线/金额/分类/预算同步变化，不重新请求趋势接口', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 2200));
    final AppState state = AppState();
    state.transactions = <Map<String, dynamic>>[
      _refundRow(), // 12-19 餐饮 50（入账）
      _refundRow(id: 'pending', confirmStatus: 'pending', amount: 30), // 待确认 → 不计
      _refundRow(id: 'exp', kind: 'expense', type: 'expense', amount: 999, note: '普通支出'), // 非退款 → 不计
    ];
    final _FakeTrendsReportService fake = _FakeTrendsReportService(_trends());

    await _pumpSection(tester, state, fake);

    // 切换控件存在且可点。
    expect(find.byKey(const Key('trends_view_mode_switch')), findsOneWidget);
    expect(find.byKey(const Key('trends_view_toggle_cashflow')), findsOneWidget);
    expect(find.byKey(const Key('trends_view_toggle_net')), findsOneWidget);
    final SegmentedButton<TrendViewMode> segmented =
        tester.widget<SegmentedButton<TrendViewMode>>(find.byKey(const Key('trends_view_mode_switch')));
    expect(segmented.selected, <TrendViewMode>{TrendViewMode.cashflow});

    // ---- 现金流视角（默认，与 v1.7 一致）：支出 400 / 收入 500 / 结余 100
    expect(find.byType(LineChart), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.byType(PieChart), findsOneWidget);
    expect(find.text('支出趋势'), findsOneWidget);
    expect(find.text('支出 ¥400'), findsOneWidget);
    expect(find.text('收入 ¥500'), findsOneWidget);
    expect(find.text('结余 ¥100'), findsOneWidget);
    expect(find.text('总支出'), findsOneWidget);
    expect(find.text('按支出金额 · 近 14 天'), findsOneWidget);
    expect(find.text('75.0%'), findsOneWidget);
    expect(find.text('25.0%'), findsOneWidget);
    expect(find.text('已花 ¥400'), findsOneWidget);
    expect(find.text('已使用总预算的 66.7%'), findsOneWidget);
    expect(find.text('退款抵减 -¥50'), findsNothing);
    expect(find.text('已抵减当月退款 ¥50'), findsNothing);
    LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 200, 100]);
    expect(line.data.lineBarsData[1].spots.map((FlSpot s) => s.y).toList(), <double>[200, 300, 0]);
    PieChart pie = tester.widget<PieChart>(find.byType(PieChart));
    expect(pie.data.sections.map((PieChartSectionData s) => s.value).toList(), <double>[300, 100]);

    // ---- 切到净消费视角
    await tester.tap(find.byKey(const Key('trends_view_toggle_net')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SegmentedButton<TrendViewMode>>(find.byKey(const Key('trends_view_mode_switch'))).selected,
      <TrendViewMode>{TrendViewMode.net},
    );
    expect(find.text('净消费趋势'), findsOneWidget);
    expect(find.text('支出趋势'), findsNothing);
    // 净消费 400−50=350；退款入账同步从收入剔除 500−50=450；结余两视角一致 100。
    expect(find.text('净消费 ¥350'), findsOneWidget);
    expect(find.text('退款抵减 -¥50'), findsOneWidget);
    expect(find.text('收入 ¥450'), findsOneWidget);
    expect(find.text('结余 ¥100'), findsOneWidget);
    expect(find.text('支出 ¥400'), findsNothing);
    expect(find.text('收入 ¥500'), findsNothing);
    expect(find.text('按净消费金额 · 近 14 天'), findsOneWidget);
    expect(find.text('按支出金额 · 近 14 天'), findsNothing);
    expect(find.descendant(of: find.byType(CategoryDonutChart), matching: find.text('净消费')), findsOneWidget);
    expect(find.descendant(of: find.byType(CategoryDonutChart), matching: find.text('总支出')), findsNothing);

    // 折线：12-19 的 200→150、300→250；无退款的桶不变。
    line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 150, 100]);
    expect(line.data.lineBarsData[1].spots.map((FlSpot s) => s.y).toList(), <double>[200, 250, 0]);

    // 环形图：餐饮 300−50=250（占 350 的 71.4%），交通 100（28.6%）；中心总额 350。
    pie = tester.widget<PieChart>(find.byType(PieChart));
    expect(pie.data.sections.map((PieChartSectionData s) => s.value).toList(), <double>[250, 100]);
    expect(find.text('¥250'), findsOneWidget);
    expect(find.text('¥100'), findsOneWidget);
    expect(find.text('71.4%'), findsOneWidget);
    expect(find.text('28.6%'), findsOneWidget);
    expect(find.text('75.0%'), findsNothing);
    expect(find.descendant(of: find.byType(CategoryDonutChart), matching: find.text('¥350')), findsOneWidget);

    // 预算：已花 400−50=350，还可花 250，使用率 58.3%；餐饮 300−50=250 → ¥250 / ¥400。
    expect(find.text('已花 ¥350'), findsOneWidget);
    expect(find.text('已花 ¥400'), findsNothing);
    expect(find.text('还可花 ¥250'), findsOneWidget);
    expect(find.text('已使用总预算的 58.3%'), findsOneWidget);
    expect(find.text('已抵减当月退款 ¥50'), findsOneWidget);
    expect(find.text('¥250 / ¥400'), findsOneWidget);
    expect(find.text('¥100 / ¥200'), findsOneWidget);
    expect(find.text('¥300 / ¥400'), findsNothing);

    // 切换视角是纯前端口径切换：只请求过一次趋势接口。
    expect(fake.requests, <String>['day']);

    // ---- 切回现金流视角：恢复原值与原文案
    await tester.tap(find.byKey(const Key('trends_view_toggle_cashflow')));
    await tester.pumpAndSettle();
    expect(find.text('支出趋势'), findsOneWidget);
    expect(find.text('净消费趋势'), findsNothing);
    expect(find.text('支出 ¥400'), findsOneWidget);
    expect(find.text('收入 ¥500'), findsOneWidget);
    expect(find.text('已花 ¥400'), findsOneWidget);
    expect(find.text('已使用总预算的 66.7%'), findsOneWidget);
    expect(find.text('退款抵减 -¥50'), findsNothing);
    expect(find.text('已抵减当月退款 ¥50'), findsNothing);
    expect(find.text('75.0%'), findsOneWidget);
    line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 200, 100]);
    expect(fake.requests, <String>['day']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('(c2) 图表自身接入双视角：TrendViewScope(net) 下折线/柱状数据与 Tooltip 按净额显示', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1000));
    final List<TrendRefund> refunds = extractTrendRefunds(<dynamic>[_refundRow()]);

    // 不依赖页面：图表组件直接读取上层 TrendViewScope。
    await _pump(
      tester,
      TrendViewScope(
        mode: TrendViewMode.net,
        child: Column(
          children: <Widget>[
            ExpenseTrendChart(points: _points, refunds: refunds, granularity: 'day'),
            NetBarChart(points: _points, refunds: refunds, granularity: 'day'),
          ],
        ),
      ),
    );
    LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 150, 100]);
    expect(line.data.lineBarsData[1].spots.map((FlSpot s) => s.y).toList(), <double>[200, 250, 0]);

    await tester.tapAt(_linePointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-19'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '净消费 ¥150'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥250'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '结余 ¥100'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '退款抵减 -¥50'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥200'), findsNothing);

    await tester.tapAt(_barPointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kNetTip), findsOneWidget);
    expect(_inTip(_kNetTip, '结余 ¥100'), findsOneWidget);
    expect(_inTip(_kNetTip, '净消费 ¥150'), findsOneWidget);
    expect(_inTip(_kNetTip, '收入 ¥250'), findsOneWidget);
    expect(_inTip(_kNetTip, '退款抵减 -¥50'), findsOneWidget);

    // 同一份数据、同一组件，在现金流 scope 下显示实际发生额。
    await _pump(
      tester,
      TrendViewScope(
        mode: TrendViewMode.cashflow,
        child: Column(
          children: <Widget>[
            ExpenseTrendChart(points: _points, refunds: refunds, granularity: 'day'),
            NetBarChart(points: _points, refunds: refunds, granularity: 'day'),
          ],
        ),
      ),
    );
    // 切换 scope 后旧选中态被清空。
    expect(find.byKey(_kExpenseTip), findsNothing);
    expect(find.byKey(_kNetTip), findsNothing);
    line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.map((FlSpot s) => s.y).toList(), <double>[100, 200, 100]);
    expect(line.data.lineBarsData[1].spots.map((FlSpot s) => s.y).toList(), <double>[200, 300, 0]);
    await tester.tapAt(_linePointAt(tester, 1, 3));
    await tester.pump();
    expect(_inTip(_kExpenseTip, '支出 ¥200'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥300'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '含退款入账 ¥50'), findsOneWidget);
    await tester.tapAt(_barPointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kNetTip), findsOneWidget);
    expect(_inTip(_kNetTip, '支出 ¥200'), findsOneWidget);
    expect(_inTip(_kNetTip, '含退款入账 ¥50'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // -------------------------------------------------------------------------
  // (d) 空数据 / 单点 / 窄屏 / 大字体
  // -------------------------------------------------------------------------
  testWidgets('(d) 空数据：不渲染折线/柱状图，环形图显示占位环，预算进度为空，无异常', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1000));
    await _pump(
      tester,
      const Column(
        children: <Widget>[
          ExpenseTrendChart(points: <TrendPointModel>[]),
          NetBarChart(points: <TrendPointModel>[]),
          CategoryDonutChart(categories: <TrendCategory>[], total: 0),
          BudgetBarsChart(items: <TrendBudgetItem>[]),
        ],
      ),
    );
    expect(find.byType(LineChart), findsNothing);
    expect(find.byType(BarChart), findsNothing);
    // 环形图空态为灰色占位环（不可交互、无标题）。
    expect(find.byType(PieChart), findsOneWidget);
    final PieChart pie = tester.widget<PieChart>(find.byType(PieChart));
    expect(pie.data.sections.length, 1);
    expect(pie.data.sections.single.showTitle, isFalse);
    expect(pie.data.pieTouchData.enabled, isFalse);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(BudgetBarsChart), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('(d2) 区块空态：显示空态文案、不画假图；切换视角仍可用', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1400));
    final ReportTrendsModel empty = ReportTrendsModel(
      granularity: 'day',
      anchor: '2026-12-20',
      timezone: 'Asia/Shanghai',
      rangeStart: '2026-12-07',
      rangeEnd: '2026-12-20',
      buckets: 14,
      points: const <TrendPointModel>[],
      categories: const <TrendCategory>[],
      totalsExpense: 0,
      totalsIncome: 0,
      totalsNet: 0,
      totalsCount: 0,
      budget: _emptyBudget,
      hasData: false,
    );
    final _FakeTrendsReportService fake = _FakeTrendsReportService(empty);
    await _pumpSection(tester, AppState(), fake, width: 360);

    expect(find.byType(LineChart), findsNothing);
    expect(find.byType(BarChart), findsNothing);
    expect(find.byType(PieChart), findsNothing);
    expect(find.text('所选区间暂无收支记录，先记一笔账再看趋势'), findsOneWidget);
    expect(find.text('所选区间暂无支出分类数据'), findsOneWidget);
    expect(find.text('所选区间暂无收支记录'), findsOneWidget);
    expect(find.textContaining('尚未设置预算'), findsOneWidget);
    expect(find.text('支出 ¥0'), findsOneWidget);
    expect(find.text('收入 ¥0'), findsOneWidget);
    expect(find.text('结余 ¥0'), findsOneWidget);

    await tester.tap(find.byKey(const Key('trends_view_toggle_net')));
    await tester.pumpAndSettle();
    expect(find.text('净消费趋势'), findsOneWidget);
    expect(find.text('净消费 ¥0'), findsOneWidget);
    expect(find.text('按净消费金额 · 近 14 天'), findsOneWidget);
    expect(find.byType(LineChart), findsNothing);
    expect(fake.requests, <String>['day']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('(d3) 单数据点 + 窄屏 320 + 大字体 2.0：四图渲染不溢出，单点仍可点选显示 Tooltip', (WidgetTester tester) async {
    _useSurface(tester, const Size(320, 1600));
    final List<TrendPointModel> single = <TrendPointModel>[
      _point('2026-12-20', '12-20', expense: 88.5, income: 0),
    ];
    await _pump(
      tester,
      Column(
        children: <Widget>[
          ExpenseTrendChart(points: single),
          const SizedBox(height: 8),
          NetBarChart(points: single),
          const SizedBox(height: 8),
          CategoryDonutChart(
            categories: const <TrendCategory>[
              TrendCategory(category: '餐饮', amount: 88.5, count: 1, sharePct: 100, colorIndex: 0),
            ],
            total: 88.5,
          ),
          const SizedBox(height: 8),
          BudgetBarsChart(items: _budget.items),
        ],
      ),
      width: 320,
      textScale: 2.0,
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(LineChart), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.byType(PieChart), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));

    // 单点位于绘图区水平中心（xMin=-1, xMax=1 → spot 0 在正中）；柱状图单柱同理。
    final LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.minX, -1);
    expect(line.data.maxX, 1);
    final Rect lineRect = tester.getRect(find.byType(LineChart));
    expect(lineRect.width, 320);
    await tester.tapAt(_linePointAt(tester, 0, 1));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-20'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥88.50'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥0'), findsOneWidget);

    // 单柱也能命中（柱宽 20，位于绘图区中心）。
    await tester.tapAt(_barPointAt(tester, 0, 1));
    await tester.pump();
    expect(find.byKey(_kNetTip), findsOneWidget);
    expect(_inTip(_kNetTip, '12-20'), findsOneWidget);
    expect(_inTip(_kNetTip, '结余 -¥88.50'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    expect(tester.takeException(), isNull);

    // 环形图单分类（100%）在窄屏大字体下也不溢出；点选可见 Tooltip。
    expect(find.text('100.0%'), findsOneWidget);
    await tester.tapAt(_piePoint(tester, radius: 41, angleDeg: 0));
    await tester.pump();
    expect(find.byKey(_kCategoryTip), findsOneWidget);
    expect(_inTip(_kCategoryTip, '餐饮'), findsOneWidget);
    expect(_inTip(_kCategoryTip, '金额 ¥88.50'), findsOneWidget);
    expect(_inTip(_kCategoryTip, '占比 100.0%'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('(d4) 区块在窄屏 320 + 大字体 1.6 下不溢出，双视角仍可切换', (WidgetTester tester) async {
    _useSurface(tester, const Size(320, 3200));
    final AppState state = AppState();
    state.transactions = <Map<String, dynamic>>[_refundRow()];
    await _pumpSection(tester, state, _FakeTrendsReportService(_trends()), width: 320, textScale: 1.6);

    expect(tester.takeException(), isNull);
    expect(find.byType(LineChart), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.byType(PieChart), findsOneWidget);
    expect(find.text('支出 ¥400'), findsOneWidget);

    await tester.tap(find.byKey(const Key('trends_view_toggle_net')), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('净消费 ¥350'), findsOneWidget);
    expect(find.text('已花 ¥350'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // -------------------------------------------------------------------------
  // (e) 深色模式
  // -------------------------------------------------------------------------
  testWidgets('(e) 深色模式：四图渲染、颜色按深色提亮、Tooltip 正常出现', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 2200));
    final AppState state = AppState();
    state.transactions = <Map<String, dynamic>>[_refundRow()];
    await _pumpSection(tester, state, _FakeTrendsReportService(_trends()), width: 760, brightness: Brightness.dark);

    expect(find.byType(LineChart), findsOneWidget);
    expect(find.byType(BarChart), findsOneWidget);
    expect(find.byType(PieChart), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsWidgets);

    final BuildContext ctx = tester.element(find.byType(LineChart));
    expect(Theme.of(ctx).brightness, Brightness.dark);

    // 深色下语义色向白色提亮 22%，与 light 模式的原始 token 不同。
    final LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.color, Color.lerp(kTrendExpenseColor, Colors.white, 0.22));
    expect(line.data.lineBarsData[1].color, Color.lerp(kTrendIncomeColor, Colors.white, 0.22));
    expect(line.data.lineBarsData.first.color, isNot(kTrendExpenseColor));
    expect(line.data.gridData.getDrawingHorizontalLine(0).color?.a, lessThan(1.0));

    final BarChart bar = tester.widget<BarChart>(find.byType(BarChart));
    // 柱子颜色取自提亮后的鼠尾草（正）/ 珊瑚（负）。
    expect(bar.data.barGroups.first.barRods.first.color, Color.lerp(kTrendIncomeColor, Colors.white, 0.22));
    expect(bar.data.barGroups.last.barRods.first.color, Color.lerp(kTrendLossColor, Colors.white, 0.22));

    final PieChart pie = tester.widget<PieChart>(find.byType(PieChart));
    expect(pie.data.sections.first.color, isNot(kTrendPalette.first));

    // 深色面板上点选折线图数据点：Tooltip 出现且文案可读（深色反色底）。
    await tester.ensureVisible(find.byType(LineChart));
    await tester.pumpAndSettle();
    await tester.tapAt(_linePointAt(tester, 1, 3));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    expect(_inTip(_kExpenseTip, '12-19'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '支出 ¥200'), findsOneWidget);
    expect(_inTip(_kExpenseTip, '收入 ¥300'), findsOneWidget);
    final Container tipBox = tester.widget<Container>(
      find.descendant(of: find.byKey(_kExpenseTip), matching: find.byType(Container)).first,
    );
    final BoxDecoration? deco = tipBox.decoration as BoxDecoration?;
    final ColorScheme darkCs = Theme.of(ctx).colorScheme;
    expect(deco?.color, darkCs.inverseSurface);
    final Text firstLine = tester.widget<Text>(find.descendant(of: find.byKey(_kExpenseTip), matching: find.text('支出 ¥200')));
    expect(firstLine.style?.color, darkCs.onInverseSurface);

    // 点空白收起。
    final Rect rect = tester.getRect(find.byType(LineChart));
    await tester.tapAt(Offset(rect.left + 10, rect.top + 20));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsNothing);
    expect(tester.takeException(), isNull);
  });

  // -------------------------------------------------------------------------
  // (f) 大数据量
  // -------------------------------------------------------------------------
  testWidgets('(f) 180 天日数据：折线 180 个点完整渲染，点选邻近数据点不报错', (WidgetTester tester) async {
    _useSurface(tester, const Size(800, 1000));
    final DateTime base = DateTime.utc(2026, 7, 1);
    final List<TrendPointModel> pts = <TrendPointModel>[
      for (int i = 0; i < 180; i++)
        () {
          final DateTime d = base.add(Duration(days: i));
          final String key =
              '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
          return _point(key, '${d.month}/${d.day}', expense: 20.0 + (i % 7) * 10.0, income: i % 15 == 0 ? 500 : 0);
        }(),
    ];
    await _pump(tester, ExpenseTrendChart(points: pts, granularity: 'day'));
    final LineChart line = tester.widget<LineChart>(find.byType(LineChart));
    expect(line.data.lineBarsData.first.spots.length, 180);
    expect(line.data.lineBarsData.length, 2);
    expect(find.byType(LineChart), findsOneWidget);

    // 180 个点 x 间距约 1.75px：落点会命中最近的某个点并显示 Tooltip。
    final Rect rect = tester.getRect(find.byType(LineChart));
    final Offset tap = Offset(rect.left + _kLeftReserved + (90 / 179) * (rect.width - _kLeftReserved), rect.top + 80);
    await tester.tapAt(tap);
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsOneWidget);
    // 命中的是最近的桶（索引 90 或相邻），其支出应为 20 + (i%7)*10 中的某个值。
    final Finder anyTipText = find.descendant(of: find.byKey(_kExpenseTip), matching: find.textContaining('支出 ¥'));
    expect(anyTipText, findsOneWidget);
    final String amountText = tester.widget<Text>(anyTipText).data ?? '';
    expect(
      <String>['支出 ¥20', '支出 ¥30', '支出 ¥40', '支出 ¥50', '支出 ¥60', '支出 ¥70', '支出 ¥80'],
      contains(amountText),
    );
    // 点空白收起。
    await tester.tapAt(Offset(rect.left + 10, rect.top + 20));
    await tester.pump();
    expect(find.byKey(_kExpenseTip), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
