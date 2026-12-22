import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/report_service.dart';

/// v1.7 趋势与预算测试替身：本地数据直接挂到 AppState，报告接口用 fake 注入。
class _FakeTrendsState extends AppState {
  _FakeTrendsState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
  }

  void refresh() => notifyListeners();
}

ReportTrendsModel _emptyTrends({String granularity = 'day'}) {
  return ReportTrendsModel(
    granularity: granularity,
    anchor: '',
    timezone: 'Asia/Shanghai',
    rangeStart: '',
    rangeEnd: '',
    buckets: 0,
    points: const [],
    categories: const [],
    totalsExpense: 0,
    totalsIncome: 0,
    totalsNet: 0,
    totalsCount: 0,
    budget: const TrendBudget(
      month: '',
      hasAny: false,
      hasTotal: false,
      derivedTotal: false,
      totalBudget: null,
      totalSpent: 0,
      remaining: null,
      usedPct: null,
      overBudget: false,
      items: [],
    ),
    hasData: false,
  );
}

class _FakeTrendsReportService extends ReportService {
  _FakeTrendsReportService({this.failures = 0})
      : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final int failures;
  int calls = 0;

  @override
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) async {
    calls++;
    if (calls <= failures) {
      throw Exception('network down');
    }
    return _emptyTrends(granularity: granularity);
  }
}

void _useSurface(WidgetTester tester, {double width = 420, double height = 2400}) {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Map<String, dynamic> _metric(DateTime day, {dynamic sleep, dynamic screen}) => {
      'metric_date':
          '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}',
      'sleep_duration_min': sleep,
      'screen_time_min': screen,
    };

Map<String, dynamic> _tx(String id, num amount, String category) => {
      'id': id,
      'type': 'expense',
      'confirm_status': 'confirmed',
      'amount': amount,
      'category': category,
      'occurred_at': DateTime.now().toUtc().toIso8601String(),
    };

void main() {
  group('trends v1.7 纯函数', () {
    test('formatTrendsYuan：整数去小数、两位小数、千分位、负数与异常值', () {
      expect(formatTrendsYuan(0), '0');
      expect(formatTrendsYuan(3000), '3000');
      expect(formatTrendsYuan(1500.5), '1500.50');
      expect(formatTrendsYuan(1234.56), '1234.56');
      expect(formatTrendsYuan(10000), '10,000');
      expect(formatTrendsYuan(12345.6), '12,345.60');
      expect(formatTrendsYuan(1234567.891), '1,234,567.89');
      expect(formatTrendsYuan(-1500.5), '1500.50');
      expect(formatTrendsYuan(-10000), '10,000');
      expect(formatTrendsYuan(double.nan), '0');
      expect(formatTrendsYuan(double.infinity), '0');
      expect(formatTrendsYuan(double.negativeInfinity), '0');
    });

    test('trendsMetricHasData：缺失/null/非数值/≤0 不算有效数据', () {
      expect(trendsMetricHasData({'sleep_duration_min': 420}), isTrue);
      expect(trendsMetricHasData({'screen_time_min': '120'}), isTrue);
      expect(trendsMetricHasData({'sleep_duration_min': 0, 'screen_time_min': 30}), isTrue);
      expect(trendsMetricHasData({'sleep_duration_min': 0, 'screen_time_min': 0}), isFalse);
      expect(trendsMetricHasData({'sleep_duration_min': null, 'screen_time_min': null}), isFalse);
      expect(trendsMetricHasData({'sleep_duration_min': 'abc', 'screen_time_min': '15'}), isTrue);
      expect(trendsMetricHasData({'sleep_duration_min': '-5', 'screen_time_min': 'bad'}), isFalse);
      expect(trendsMetricHasData({}), isFalse);
    });
  });

  group('trends v1.7 页面', () {
    testWidgets('默认收支视图：预算与收支三图同屏，无预算显示缺失占位；切到作息才出现作息空态', (tester) async {
      _useSurface(tester);
      final state = _FakeTrendsState();
      final service = _FakeTrendsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      expect(service.calls, 1);
      // 默认落在「收支」：顶部三个切换都在，但作息/专注内容不进入首屏（Offstage 隐藏）。
      expect(find.byKey(const Key('trends-tab-finance')), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-sleep')), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-focus')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-finance')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-sleep')), findsNothing);
      expect(find.byKey(const Key('trends-view-focus')), findsNothing);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-empty')), findsNothing);

      expect(
        find.textContaining('还没有设置 ${state.currentMonthKey} 的预算'),
        findsOneWidget,
      );
      // 未设置预算：总预算/还可花是缺失值「—」；真实发生额为 0 时「本月已花」显示「¥0」。
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-missing-total'))).data, '—');
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-missing-remaining'))).data, '—');
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-spent-value'))).data, '¥0');
      expect(find.byKey(const Key('trends-budget-legend')), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-empty-spent')), findsNothing);
      expect(find.byKey(const Key('trends-budget-over')), findsNothing);
      expect(find.byKey(const Key('trends-budget-remaining')), findsNothing);

      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-category')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-budget')), findsOneWidget);
      expect(find.text('所选区间暂无收支记录，先记一笔账再看趋势'), findsOneWidget);
      expect(find.text('所选区间暂无支出分类数据'), findsOneWidget);
      expect(find.text('所选区间暂无收支记录'), findsOneWidget);

      // 切到作息：无记录时只有轻量空态，整块热力图折叠；切 tab 不重复拉报告接口。
      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-sleep')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-finance')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(find.text('暂无作息与屏幕记录，先在首页采集或录入几天数据吧'), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsOneWidget);
      expect(service.calls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('有记录但时长全为 0/空：作息视图显示数据不足并折叠热力图；无预算但有支出时展示本月已花', (tester) async {
      _useSurface(tester);
      final state = _FakeTrendsState();
      final today = DateTime.now();
      state.metrics = [
        _metric(today, sleep: 0, screen: null),
        _metric(today.subtract(const Duration(days: 1)), sleep: null, screen: 0),
      ];
      state.transactions = [_tx('t1', 3000, '餐饮')];
      final service = _FakeTrendsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      // 收支：无预算但有支出 → 本月已花是真实金额，缺失的预算与可花金额仍是「—」。
      expect(find.byKey(const Key('trends-budget-empty-spent')), findsOneWidget);
      expect(
        find.text('本月已花 ¥3000，设置预算后可查看剩余与超支提醒。'),
        findsOneWidget,
      );
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-spent-value'))).data, '¥3000');
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-missing-total'))).data, '—');
      expect(find.byKey(const Key('trends-metrics-empty')), findsNothing);

      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-metrics-card')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(
        find.text('数据不足，暂无法绘制趋势：已录入的记录里没有有效的睡眠或屏幕时长（需大于 0）。'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('预算剩余/超支清晰、金额格式正确、窄屏长金额不溢出，数据不足提示保留', (tester) async {
      _useSurface(tester, width: 320);
      final state = _FakeTrendsState();
      final today = DateTime.now();
      final month = state.currentMonthKey;
      state.metrics = [
        _metric(today, sleep: 480, screen: 120),
      ];
      state.budgets = [
        {'id': 'b0', 'month': month, 'category': '总预算', 'amount': 5000},
        {'id': 'b1', 'month': month, 'category': '餐饮', 'amount': 800},
        {'id': 'b2', 'month': month, 'category': '交通', 'amount': 200},
      ];
      state.transactions = [_tx('t1', 1500.5, '餐饮')];
      final service = _FakeTrendsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      // 收支视图（默认首屏）：预算与三图同屏。
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-remaining')), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-over')), findsNothing);
      expect(find.text('¥5000'), findsOneWidget);
      expect(find.text('¥1500.50'), findsOneWidget);
      expect(find.text('¥3499.50'), findsOneWidget);
      expect(find.text('还可花'), findsOneWidget);
      expect(find.text('¥1500.50 / ¥800'), findsOneWidget);
      expect(find.text('已超支 ¥700.50'), findsOneWidget);
      expect(find.text('剩余 ¥200'), findsOneWidget);
      expect(find.text('已使用总预算的 30%'), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-missing-total')), findsNothing);
      expect(tester.takeException(), isNull);

      // 作息视图：有有效记录时正常显示联动趋势与热力图。
      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-metrics-card')), findsOneWidget);
      expect(find.text('近 1 天睡眠 vs 屏幕时长对比'), findsOneWidget);
      expect(find.text('目前仅有 1 天有效记录，连续记录 3 天以上趋势会更清晰'), findsOneWidget);
      expect(find.text('睡眠 8.0h · 屏幕 2.0h'), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsOneWidget);
      expect(find.text('近 12 周作息打卡热力图'), findsOneWidget);

      // 切回收支再验证预算实时刷新（数据更新后隐藏的作息视图也同步重建）。
      await tester.tap(find.byKey(const Key('trends-tab-finance')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-finance')), findsOneWidget);
      expect(service.calls, 1);
      expect(tester.takeException(), isNull);

      // 总预算被突破：展示「已超支」与正数差额，不用负号。
      state.budgets = [
        {'id': 'b0', 'month': month, 'category': '总预算', 'amount': 1000},
        {'id': 'b1', 'month': month, 'category': '餐饮', 'amount': 800},
      ];
      state.transactions = [_tx('t1', 1234.56, '餐饮')];
      state.refresh();
      await tester.pump();
      expect(find.byKey(const Key('trends-budget-over')), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-remaining')), findsNothing);
      expect(find.text('已超支'), findsOneWidget);
      // 超支差额 = 已花 1234.56 - 总预算 1000 = 234.56（页面展示为正数差额）。
      expect(find.text('¥234.56'), findsOneWidget);
      expect(find.text('已使用总预算的 123%，注意控制支出'), findsOneWidget);
      expect(find.text('已超支 ¥434.56'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 大金额：千分位 + 分类名/金额在 320 宽下不溢出。
      state.budgets = [
        {'id': 'b0', 'month': month, 'category': '总预算', 'amount': 123456.78},
        {'id': 'b1', 'month': month, 'category': '餐饮', 'amount': 10000},
      ];
      state.transactions = [_tx('t1', 12345.6, '餐饮')];
      state.refresh();
      await tester.pump();
      expect(find.byKey(const Key('trends-budget-remaining')), findsOneWidget);
      expect(find.text('¥123,456.78'), findsOneWidget);
      expect(find.text('¥12,345.60'), findsOneWidget);
      expect(find.text('¥111,111.18'), findsOneWidget);
      expect(find.text('¥12,345.60 / ¥10,000'), findsOneWidget);
      // formatTrendsYuan 约定 < 10000 的金额不加千分位（与既有 decor_actions_test 的
      // ¥3000/¥1300/¥1700 断言一致），因此分类超支差额 2345.60 显示为 ¥2345.60。
      expect(find.text('已超支 ¥2345.60'), findsOneWidget);
      expect(find.text('已使用总预算的 10%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('报告三图接口失败给出错误文案，点重试后恢复为数据不足空态', (tester) async {
      _useSurface(tester);
      final state = _FakeTrendsState();
      final service = _FakeTrendsReportService(failures: 1);
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      expect(service.calls, 1);
      // 图表失败时预算卡与视图切换仍保留，不白屏。
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-sleep')), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-focus')), findsOneWidget);
      expect(find.byKey(const Key('trends-error')), findsOneWidget);
      expect(find.textContaining('趋势数据加载失败：Exception: network down'), findsOneWidget);
      expect(find.byKey(const Key('trends-retry')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 错误卡可能在长列表下方，先滚动到按钮可见再点。
      await tester.ensureVisible(find.byKey(const Key('trends-retry')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('trends-retry')));
      await tester.pumpAndSettle();
      expect(service.calls, 2);
      expect(find.byKey(const Key('trends-error')), findsNothing);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.text('所选区间暂无收支记录，先记一笔账再看趋势'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
