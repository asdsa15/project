import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/report_service.dart';

/// 趋势页三视图（收支 / 作息 / 专注）验收测试。
/// 重点关注：默认收支、预算与收支图同屏、加载时保留其他区块、
/// 无作息记录折叠热力图、缺失值与有效零值分开、专注视图空态与汇总。

class _ViewsState extends AppState {
  _ViewsState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
  }

  void refresh() => notifyListeners();
}

ReportTrendsModel _trendsModel({String granularity = 'day', bool hasData = false}) {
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
    hasData: hasData,
  );
}

class _ViewsReportService extends ReportService {
  _ViewsReportService({this.gate}) : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final Completer<ReportTrendsModel>? gate;
  int calls = 0;

  @override
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) {
    calls++;
    final g = gate;
    if (g != null) return g.future;
    return Future<ReportTrendsModel>.value(_trendsModel(granularity: granularity));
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

String _ymd(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

String _mmdd(DateTime d) => '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Map<String, dynamic> _metric(DateTime day, {dynamic sleep, dynamic screen}) => {
      'metric_date': _ymd(day),
      'sleep_duration_min': sleep,
      'screen_time_min': screen,
    };

Map<String, dynamic> _budget(String month, String category, num amount) => {
      'id': 'b-$category',
      'month': month,
      'category': category,
      'amount': amount,
    };

Map<String, dynamic> _focus({
  required String id,
  dynamic startedAt,
  dynamic durationSec,
  String? task,
  dynamic deletedAt,
}) =>
    {
      'id': id,
      'started_at': startedAt,
      'duration_sec': durationSec,
      'task': task,
      'deleted_at': deletedAt,
    };

void main() {
  group('trends 三视图纯函数', () {
    test('trendsMetricMinutes / formatTrendsHours：缺失值 null →「—」，有效零值 0 →「0.0h」', () {
      expect(trendsMetricMinutes(null), isNull);
      expect(trendsMetricMinutes(''), isNull);
      expect(trendsMetricMinutes('  '), isNull);
      expect(trendsMetricMinutes('abc'), isNull);
      expect(trendsMetricMinutes(double.nan), isNull);
      expect(trendsMetricMinutes(double.infinity), isNull);
      expect(trendsMetricMinutes(-5), isNull);
      expect(trendsMetricMinutes('-5'), isNull);
      expect(trendsMetricMinutes(true), isNull);

      // 真实 0 是有效数值，不是缺失。
      expect(trendsMetricMinutes(0), 0.0);
      expect(trendsMetricMinutes(0.0), 0.0);
      expect(trendsMetricMinutes('0'), 0.0);
      expect(trendsMetricMinutes(480), 480.0);
      expect(trendsMetricMinutes(' 120 '), 120.0);

      expect(formatTrendsHours(null), '—');
      expect(formatTrendsHours(0), '0.0h');
      expect(formatTrendsHours(480), '8.0h');
      expect(formatTrendsHours(120), '2.0h');
      expect(formatTrendsHours(90), '1.5h');

      // 只有缺失或 ≤0 才算「无数据」；真实 0 仍然不构成有效趋势。
      expect(trendsMetricHasData({'sleep_duration_min': 0, 'screen_time_min': 30}), isTrue);
      expect(trendsMetricHasData({'sleep_duration_min': 0, 'screen_time_min': null}), isFalse);
      expect(trendsMetricHasData({'sleep_duration_min': '0', 'screen_time_min': ''}), isFalse);
    });

    test('formatTrendsDuration / formatFocusCompact：0 秒是有效零值，不做除法丢精度', () {
      expect(formatTrendsDuration(0), '0 分钟');
      expect(formatTrendsDuration(-10), '0 分钟');
      expect(formatTrendsDuration(45), '45 秒');
      expect(formatTrendsDuration(2700), '45 分钟');
      expect(formatTrendsDuration(3600), '1 小时');
      expect(formatTrendsDuration(4800), '1 小时 20 分');
      expect(formatTrendsDuration(7500), '2 小时 5 分');

      expect(formatFocusCompact(0), '0');
      expect(formatFocusCompact(-1), '0');
      expect(formatFocusCompact(45), '45s');
      expect(formatFocusCompact(2700), '45m');
      expect(formatFocusCompact(3600), '1h');
      expect(formatFocusCompact(5400), '1.5h');
      expect(formatFocusCompact(36000), '10h');
      expect(formatFocusCompact(39600), '11h');
    });

    test('trendsFocusDurationSeconds：无效 / 非正时长视为缺失', () {
      expect(trendsFocusDurationSeconds(1500), 1500);
      expect(trendsFocusDurationSeconds('900'), 900);
      expect(trendsFocusDurationSeconds(600.9), 600);
      expect(trendsFocusDurationSeconds(null), isNull);
      expect(trendsFocusDurationSeconds(''), isNull);
      expect(trendsFocusDurationSeconds('abc'), isNull);
      expect(trendsFocusDurationSeconds(double.nan), isNull);
      expect(trendsFocusDurationSeconds(double.infinity), isNull);
      expect(trendsFocusDurationSeconds(0), isNull);
      expect(trendsFocusDurationSeconds(-60), isNull);
      expect(trendsFocusDurationSeconds('0'), isNull);
      expect(trendsFocusDurationSeconds(0.4), isNull);
    });

    test('buildTrendsFocusDays：近 7 天按本地日期汇总，忽略已删除/缺时间/非正时长/窗口外记录', () {
      // 用本地时间构造再转 UTC，模拟服务端返回的 UTC ISO 字符串。
      String iso(DateTime local) => local.toUtc().toIso8601String();
      final now = DateTime(2026, 12, 20, 15, 0);
      final sessions = <Map<String, dynamic>>[
        _focus(id: 'a', startedAt: iso(DateTime(2026, 12, 20, 9, 0)), durationSec: 1500, task: '写方案'),
        _focus(id: 'b', startedAt: iso(DateTime(2026, 12, 20, 11, 0)), durationSec: '900', task: '   '),
        _focus(id: 'c', startedAt: iso(DateTime(2026, 12, 19, 10, 0)), durationSec: 600, task: '复盘'),
        // 第 8 天（窗口起点 12-14 之前）：不计入 7 天趋势。
        _focus(id: 'd', startedAt: iso(DateTime(2026, 12, 13, 10, 0)), durationSec: 1200, task: '窗外'),
        // 未来时间：不计入 7 天趋势。
        _focus(id: 'e', startedAt: iso(DateTime(2026, 12, 21, 10, 0)), durationSec: 1200, task: '未来'),
        // 已删除：忽略。
        _focus(
          id: 'f',
          startedAt: iso(DateTime(2026, 12, 20, 12, 0)),
          durationSec: 3600,
          task: '已删',
          deletedAt: '2026-12-20T05:00:00Z',
        ),
        // 缺开始时间 / 非法时间 / 零时长 / 负时长：忽略。
        _focus(id: 'g', durationSec: 300, task: '缺开始时间'),
        _focus(id: 'h', startedAt: 'not-a-date', durationSec: 100, task: '坏时间'),
        _focus(id: 'i', startedAt: iso(DateTime(2026, 12, 20, 13, 0)), durationSec: 0, task: '零时长'),
        _focus(id: 'j', startedAt: iso(DateTime(2026, 12, 20, 13, 0)), durationSec: -60, task: '负时长'),
      ];

      expect(trendsValidFocusSessions(sessions).map((e) => e['id']).toList(), ['a', 'b', 'c', 'd', 'e']);

      final days = buildTrendsFocusDays(sessions, now: now);
      expect(days.length, 7);
      expect(days.first.day, DateTime(2026, 12, 14));
      expect(days.last.day, DateTime(2026, 12, 20));
      expect(days.map((d) => d.seconds).toList(), [0, 0, 0, 0, 0, 600, 2400]);
      expect(days.map((d) => d.sessions).toList(), [0, 0, 0, 0, 0, 1, 2]);
      expect(days.fold<int>(0, (sum, d) => sum + d.seconds), 3000);

      // 最近记录：按开始时间倒序，空任务保留为空串由页面回退「未命名专注」；limit 生效。
      final recent = buildTrendsRecentFocus(sessions, limit: 3, now: now);
      expect(recent.length, 3);
      expect(recent.map((e) => e.task).toList(), ['', '写方案', '复盘']);
      expect(recent.first.startedAt, DateTime(2026, 12, 20, 11, 0));
      expect(recent.first.seconds, 900);
      expect(buildTrendsRecentFocus(sessions, now: now).length, 4);
      // 只有「未来」日期的记录：不进最近列表（与 7 日汇总的窗口规则一致）。
      expect(
        buildTrendsRecentFocus(
          [_focus(id: 'future', startedAt: iso(DateTime(2026, 12, 21, 10, 0)), durationSec: 600, task: '未来')],
          now: now,
        ),
        isEmpty,
      );
    });

    test('buildTrendsRecentFocus：没有任何有效记录时返回空列表', () {
      expect(buildTrendsRecentFocus(const []), isEmpty);
      expect(
        buildTrendsRecentFocus([
          _focus(id: 'x', startedAt: null, durationSec: 300),
          _focus(id: 'y', startedAt: '2026-12-20T01:00:00Z', durationSec: 0),
        ]),
        isEmpty,
      );
      expect(buildTrendsFocusDays(const [], now: DateTime(2026, 12, 20)).every((d) => d.seconds == 0), isTrue);
    });
  });

  group('trends 三视图页面', () {
    testWidgets('默认收支：顶部三 tab 带语义标签与选中态；切换视图不重复请求、状态保活', (tester) async {
      _useSurface(tester);
      final handle = tester.ensureSemantics();
      final state = _ViewsState();
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trends-view-switch')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-finance')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-sleep')), findsNothing);
      expect(find.byKey(const Key('trends-view-focus')), findsNothing);
      // 收支首屏：预算卡在上、收支三图同屏可见。
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.text('本月已花'), findsOneWidget);
      expect(find.byKey(const Key('trends-metrics-card')), findsNothing);
      expect(find.byKey(const Key('trends-focus-empty')), findsNothing);
      expect(service.calls, 1);

      // 语义：三个 tab 均为按钮、有选中状态与点击动作，标签为「xx视图」。
      expect(
        tester.getSemantics(find.byKey(const Key('trends-tab-finance'))),
        isSemantics(label: '收支视图', isButton: true, isSelected: true, hasSelectedState: true, hasTapAction: true),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('trends-tab-sleep'))),
        isSemantics(label: '作息视图', isButton: true, isSelected: false, hasSelectedState: true, hasTapAction: true),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('trends-tab-focus'))),
        isSemantics(label: '专注视图', isButton: true, isSelected: false, hasSelectedState: true, hasTapAction: true),
      );

      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-sleep')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-finance')), findsNothing);
      expect(find.byKey(const Key('trends-view-focus')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byKey(const Key('trend-card-expense')), findsNothing);
      expect(
        tester.getSemantics(find.byKey(const Key('trends-tab-sleep'))),
        isSemantics(label: '作息视图', isButton: true, isSelected: true, hasSelectedState: true, hasTapAction: true),
      );
      expect(
        tester.getSemantics(find.byKey(const Key('trends-tab-finance'))),
        isSemantics(label: '收支视图', isSelected: false, hasSelectedState: true),
      );
      // Offstage 隐藏的收支视图保活：切 tab 不重建 TrendsReportSection，不重复请求。
      expect(service.calls, 1);

      await tester.tap(find.byKey(const Key('trends-tab-focus')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-focus')), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-empty')), findsOneWidget);
      expect(find.text('暂无专注记录'), findsOneWidget);
      expect(find.byKey(const Key('trends-metrics-empty')), findsNothing);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(service.calls, 1);

      await tester.tap(find.byKey(const Key('trends-tab-finance')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-finance')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-empty')), findsNothing);
      expect(service.calls, 1);
      expect(tester.takeException(), isNull);
      handle.dispose();
    });

    testWidgets('图表加载中：切换控件与预算卡保留不白屏，切回后仍显示加载态；返回后渲染三图', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      final gate = Completer<ReportTrendsModel>();
      final service = _ViewsReportService(gate: gate);
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pump();

      expect(service.calls, 1);
      expect(find.byKey(const Key('trends-loading')), findsOneWidget);
      expect(find.text('正在加载趋势数据…'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsNothing);
      // 加载中其他区块仍在：预算卡、三个 tab、本月已花（有效零值 ¥0）。
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-finance')), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-sleep')), findsOneWidget);
      expect(find.byKey(const Key('trends-tab-focus')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-spent-value'))).data, '¥0');

      // 加载中切走：loading 三图区域随收支视图隐藏，但状态保留；切回仍为加载态且不重新请求。
      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pump();
      expect(find.byKey(const Key('trends-loading')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      await tester.tap(find.byKey(const Key('trends-tab-finance')));
      await tester.pump();
      expect(find.byKey(const Key('trends-loading')), findsOneWidget);
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(service.calls, 1);

      gate.complete(_trendsModel());
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-loading')), findsNothing);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-category')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-budget')), findsOneWidget);
      expect(find.text('本月预算（${state.currentMonthKey}）'), findsOneWidget);
      expect(service.calls, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('收支视图：有预算且尚无支出时显示真实 ¥0，缺失占位「—」不再出现', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      state.budgets = [_budget(state.currentMonthKey, '总预算', 2000)];
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-spent-value'))).data, '¥0');
      expect(find.byKey(const Key('trends-budget-remaining')), findsOneWidget);
      expect(find.byKey(const Key('trends-budget-over')), findsNothing);
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-total-value'))).data, '¥2000');
      expect(find.text('还可花'), findsOneWidget);
      // 本月已花是真实 0 元：显示「¥0」而不是占位「—」；还可花 = 2000 - 0 = ¥2000。
      expect(find.text('¥0'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-remaining-value'))).data, '¥2000');
      expect(find.text('—'), findsNothing);
      expect(find.byKey(const Key('trends-budget-missing-total')), findsNothing);
      expect(find.byKey(const Key('trends-budget-missing-remaining')), findsNothing);
      expect(find.byKey(const Key('trends-budget-legend')), findsNothing);
      expect(find.textContaining('还没有设置'), findsNothing);
      expect(find.text('已使用总预算的 0%'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('收支视图：未设预算且本月无支出时，「—」占位与真实 ¥0 同时可辨', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-missing-total'))).data, '—');
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-missing-remaining'))).data, '—');
      expect(tester.widget<Text>(find.byKey(const Key('trends-budget-spent-value'))).data, '¥0');
      expect(find.byKey(const Key('trends-budget-remaining')), findsNothing);
      expect(find.byKey(const Key('trends-budget-over')), findsNothing);
      expect(find.byKey(const Key('trends-budget-legend')), findsOneWidget);
      expect(find.text('总预算'), findsOneWidget);
      expect(find.text('本月已花'), findsOneWidget);
      expect(find.text('还可花'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('作息视图：有记录显示联动趋势与热力图；缺失「—」与有效零值「0.0h」区分；监测提示随开关变化', (tester) async {
      _useSurface(tester, width: 360);
      final state = _ViewsState();
      final today = DateTime.now();
      final yesterday = DateTime(today.year, today.month, today.day - 1);
      state.metrics = [
        _metric(today, sleep: 480, screen: null),
        _metric(yesterday, sleep: 0, screen: 120),
      ];
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      // 默认收支：即便有作息数据，也不在收支首屏出现睡眠/热力图；健康模块关闭时不抢占首屏。
      expect(find.byKey(const Key('trends-metrics-card')), findsNothing);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsNothing);

      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-metrics-card')), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsOneWidget);
      expect(find.text('近 12 周作息打卡热力图'), findsOneWidget);
      expect(find.text('连续 2 天 · 累计 2 天'), findsOneWidget);
      expect(find.text('近 2 天睡眠 vs 屏幕时长对比'), findsOneWidget);
      // 监测关闭但已有数据：顶部提示不采集，数据仍可看。
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsOneWidget);
      expect(find.textContaining('作息与屏幕监测当前未开启'), findsOneWidget);

      // 今天：睡眠 8.0h 有效，屏幕缺失 →「—」；昨天：睡眠真实 0 →「0.0h」，屏幕 2.0h。
      final todayValue = tester.widget<Text>(find.byKey(Key('trends-metric-value-${_mmdd(today)}')));
      final yesterdayValue = tester.widget<Text>(find.byKey(Key('trends-metric-value-${_mmdd(yesterday)}')));
      expect(todayValue.data, '睡眠 8.0h · 屏幕 —');
      expect(yesterdayValue.data, '睡眠 0.0h · 屏幕 2.0h');
      expect(find.text('睡眠 8.0h · 屏幕 —'), findsOneWidget);
      expect(find.text('睡眠 0.0h · 屏幕 2.0h'), findsOneWidget);
      expect(find.text('睡眠 0.0h · 屏幕 0.0h'), findsNothing);
      expect(find.textContaining('—h'), findsNothing);

      // 打开监测并刷新：提示消失，图表与热力图保留。
      state.enableMetricsTracking = true;
      state.refresh();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsNothing);
      expect(find.byKey(const Key('trends-metrics-card')), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsOneWidget);
      expect(find.text('睡眠 8.0h · 屏幕 —'), findsOneWidget);
      expect(find.text('睡眠 0.0h · 屏幕 2.0h'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('作息视图：无记录或仅全 0 记录时折叠热力图，只留轻量空态与未开启提示', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      final today = DateTime.now();
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('trends-tab-sleep')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(find.text('暂无作息与屏幕记录，先在首页采集或录入几天数据吧'), findsOneWidget);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.text('近 12 周作息打卡热力图'), findsNothing);
      expect(find.byKey(const Key('trends-metrics-card')), findsNothing);
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsOneWidget);
      // 轻量空态而不是整块热力图：空态卡存在且没有 GridView。
      expect(
        find.descendant(of: find.byKey(const Key('trends-metrics-empty')), matching: find.byType(GridView)),
        findsNothing,
      );

      // 有记录行但时长全为缺失/0：仍是数据不足空态，热力图折叠。
      state.metrics = [
        _metric(today, sleep: 0, screen: null),
        _metric(DateTime(today.year, today.month, today.day - 1), sleep: null, screen: 0),
      ];
      state.refresh();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(find.text('数据不足，暂无法绘制趋势：已录入的记录里没有有效的睡眠或屏幕时长（需大于 0）。'), findsOneWidget);
      expect(find.byKey(const Key('trends-metrics-card')), findsNothing);
      expect(find.byKey(const Key('trends-heatmap-card')), findsNothing);
      expect(find.byType(GridView), findsNothing);
      expect(tester.takeException(), isNull);

      // 打开监测后空态仍只保留空态文案，不再出现未开启提示。
      state.enableMetricsTracking = true;
      state.refresh();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-metrics-empty')), findsOneWidget);
      expect(find.byKey(const Key('trends-sleep-disabled-hint')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('专注视图：有记录显示 7 日汇总、柱图与最近记录；已删除/零时长/缺时间行被忽略，窄屏不溢出', (tester) async {
      _useSurface(tester, width: 320);
      final state = _ViewsState();
      final now = DateTime.now();
      DateTime at(DateTime d, int hour, int minute) => DateTime(d.year, d.month, d.day, hour, minute);
      String iso(DateTime local) => local.toUtc().toIso8601String();
      final today = DateTime(now.year, now.month, now.day);
      final yesterday = DateTime(today.year, today.month, today.day - 1);
      final old = DateTime(today.year, today.month, today.day - 20);
      state.focusSessions = [
        _focus(id: 'f1', startedAt: iso(at(today, 9, 0)), durationSec: 1500, task: '写方案'),
        _focus(id: 'f2', startedAt: iso(at(today, 11, 0)), durationSec: 900, task: '   '),
        _focus(id: 'f3', startedAt: iso(at(yesterday, 10, 0)), durationSec: 600, task: '复盘'),
        _focus(id: 'f4', startedAt: iso(at(old, 10, 0)), durationSec: 7200, task: '很久以前'),
        _focus(id: 'f5', startedAt: iso(at(today, 12, 0)), durationSec: 3600, task: '已删除', deletedAt: '2026-12-20T05:00:00Z'),
        _focus(id: 'f6', startedAt: iso(at(today, 13, 0)), durationSec: 0, task: '零时长'),
        _focus(id: 'f7', durationSec: 300, task: '缺开始时间'),
      ];
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();

      // 默认收支：专注内容不抢首屏。
      expect(find.byKey(const Key('trends-focus-card')), findsNothing);
      expect(find.byKey(const Key('trends-focus-empty')), findsNothing);

      await tester.tap(find.byKey(const Key('trends-tab-focus')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-focus-empty')), findsNothing);
      expect(find.byKey(const Key('trends-focus-card')), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-chart')), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-recent')), findsOneWidget);
      expect(find.text('近 7 天专注趋势'), findsOneWidget);
      expect(find.text('最近专注记录'), findsOneWidget);

      // 今日 1500+900=2400s=40 分钟；昨日 600s → 近 7 天合计 3000s=50 分钟；2 个有记录的天。
      // 20 天前的记录不计入 7 日汇总，只出现在「最近专注记录」。
      expect(tester.widget<Text>(find.byKey(const Key('trends-focus-today'))).data, '40 分钟');
      expect(tester.widget<Text>(find.byKey(const Key('trends-focus-week-total'))).data, '50 分钟');
      expect(tester.widget<Text>(find.byKey(const Key('trends-focus-days'))).data, '2 天');

      // 最近记录：有效记录按时间倒序；空任务回退「未命名专注」；脏数据不展示。
      expect(find.text('未命名专注'), findsOneWidget);
      expect(find.text('写方案'), findsOneWidget);
      expect(find.text('复盘'), findsOneWidget);
      expect(find.text('很久以前'), findsOneWidget);
      expect(find.text('已删除'), findsNothing);
      expect(find.text('零时长'), findsNothing);
      expect(find.text('缺开始时间'), findsNothing);
      // 未删除有效记录共 4 条，全部出现在最近记录卡内。
      expect(
        find.descendant(of: find.byKey(const Key('trends-focus-recent')), matching: find.byType(Row)),
        findsNWidgets(4),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('专注视图：无专注数据（含只有已删除/无效行）显示空态「暂无专注记录」，不报错', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('trends-tab-focus')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trends-focus-empty')), findsOneWidget);
      expect(find.text('暂无专注记录'), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-card')), findsNothing);
      expect(find.byKey(const Key('trends-focus-chart')), findsNothing);
      expect(find.byKey(const Key('trends-focus-recent')), findsNothing);

      // 只有已删除 / 零时长 / 缺开始时间的行：仍然视为「暂无专注记录」。
      final nowIso = DateTime.now().toUtc().toIso8601String();
      final tomorrowIso = DateTime.now().add(const Duration(days: 1)).toUtc().toIso8601String();
      state.focusSessions = [
        _focus(id: 'd1', startedAt: nowIso, durationSec: 600, task: '已删除', deletedAt: '2026-12-20T00:00:00Z'),
        _focus(id: 'd2', startedAt: nowIso, durationSec: 0, task: '零时长'),
        _focus(id: 'd3', durationSec: 600, task: '缺开始时间'),
        _focus(id: 'd4', startedAt: tomorrowIso, durationSec: 600, task: '未来日期'),
      ];
      state.refresh();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-focus-empty')), findsOneWidget);
      expect(find.text('暂无专注记录'), findsOneWidget);
      expect(find.byKey(const Key('trends-focus-chart')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('initialView 可指定进入视图；默认与显式收支一致', (tester) async {
      _useSurface(tester);
      final state = _ViewsState();
      state.focusSessions = [
        _focus(
          id: 'f1',
          startedAt: DateTime.now().toUtc().toIso8601String(),
          durationSec: 1800,
          task: '背单词',
        ),
      ];
      final service = _ViewsReportService();
      await tester.pumpWidget(
        MaterialApp(home: TrendsPage(state: state, reportService: service, initialView: TrendsView.focus)),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trends-view-focus')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-finance')), findsNothing);
      expect(find.byKey(const Key('trends-focus-card')), findsOneWidget);
      expect(find.text('背单词'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('trends-focus-today'))).data, '30 分钟');

      // 即使从专注进入，收支三图仍只请求一次并保活，切回收支直接可见。
      expect(service.calls, 1);
      await tester.tap(find.byKey(const Key('trends-tab-finance')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-view-finance')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trends-view-focus')), findsNothing);
      expect(service.calls, 1);
      expect(tester.takeException(), isNull);
    });
  });
}
