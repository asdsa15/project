import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/report_service.dart';
import 'package:lifeos_app/pages/report_detail_page.dart';
import 'package:lifeos_app/pages/trends_page.dart';

// ---------------------------------------------------------------------------
// 测试夹具
// ---------------------------------------------------------------------------

void _useTallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 4400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Map<String, dynamic> _sec(String key, String title, String content) => {'key': key, 'title': title, 'content': content};

const Map<String, String> _sectionTitles = {
  'overview': '概览',
  'key_numbers': '关键数字',
  'trends': '趋势/变化',
  'risks': '风险/提醒',
  'suggestions': '可执行建议',
  'limitations': '数据局限',
};

Map<String, dynamic> demoSnapshotRaw({
  String type = 'weekly',
  String periodKey = '2026-12-14',
  int version = 1,
  bool isCurrent = true,
  bool degraded = false,
  bool truncated = false,
  bool llmUsed = true,
  int wordCount = 298,
  int wordLimit = 400,
  String? overviewText,
  List<String> order = const ['overview', 'key_numbers', 'trends', 'risks', 'suggestions', 'limitations'],
  Map<String, String>? contentOverrides,
  String? degradedReason = 'llm_error',
  String? degradedMessage = 'AI 调用失败（超时），已返回模板化报告，全部数字来自数据库事实表。',
}) {
  final contents = <String, String>{
    'overview': overviewText ?? '本期支出 ¥1,000，收入 ¥3,000，结余 ¥2,000，预算执行平稳。',
    'key_numbers': '支出 ¥1,000；收入 ¥3,000；结余 ¥2,000；总预算 ¥3,000；预算已用 33.3%；大额支出 1 笔。',
    'trends': '支出集中在餐饮与交通；与上期相比大额支出增加 1 笔。',
    'risks': '暂无超预算分类；疑似重复交易 0 笔。',
    'suggestions': '保持当前支出节奏，为下月预留 10% 弹性预算。',
    'limitations': '仅统计本周期已确认交易；缺失字段已在事实表中标注为不可用，未做估算。',
    ...?contentOverrides,
  };
  return <String, dynamic>{
    'id': 'snap-$type-$periodKey-v$version',
    'type': type,
    'period_type': type,
    'title': '${reportTypeLabel(type)} $periodKey',
    'period_key': periodKey,
    'period_start': type == 'monthly' ? '$periodKey-01' : '2026-12-14',
    'period_end': type == 'monthly' ? '$periodKey-31' : '2026-12-20',
    'timezone': 'Asia/Shanghai',
    'version': version,
    'is_current': isCurrent,
    'status': degraded ? 'degraded' : 'ok',
    'degraded': degraded,
    if (degraded) 'degraded_reason': degradedReason,
    if (degraded) 'degraded_message': degradedMessage,
    'llm_used': llmUsed,
    'llm_model': llmUsed ? 'mock-llm' : null,
    'llm_rejected_sentences': 0,
    'word_count': wordCount,
    'word_limit': wordLimit,
    'truncated': truncated,
    'truncated_sections': truncated ? ['suggestions'] : <String>[],
    'generated_by': llmUsed ? 'llm' : 'template',
    'source': 'generated',
    'facts': <String, dynamic>{
      'finance': {'expense': 1000.0, 'income': 3000.0, 'net': 2000.0, 'count': 12},
      'budgets': {
        'has_any': true,
        'total_budget': 3000.0,
        'total_spent': 1000.0,
        'remaining': 2000.0,
        'used_pct': 33.3,
        'over_budget': false,
      },
      'large_transactions': {'count': 1, 'threshold': 500.0, 'total': 800.0},
      'anomalies': {'duplicate_transactions': 0, 'suspicious_transactions': 1},
      'sleep': {'avg_hours': 7.2, 'days': 6},
    },
    'sections': [for (final k in order) _sec(k, _sectionTitles[k]!, contents[k]!)],
    'created_at': '2026-12-20T01:00:00.000Z',
    'generated_at': '2026-12-20T01:00:00.000Z',
  };
}

ReportSnapshot demoSnapshot({
  String type = 'weekly',
  String periodKey = '2026-12-14',
  int version = 1,
  bool isCurrent = true,
  bool degraded = false,
  bool truncated = false,
  bool llmUsed = true,
  int wordCount = 298,
  int wordLimit = 400,
  List<String> order = const ['overview', 'key_numbers', 'trends', 'risks', 'suggestions', 'limitations'],
}) =>
    ReportSnapshot(demoSnapshotRaw(
      type: type,
      periodKey: periodKey,
      version: version,
      isCurrent: isCurrent,
      degraded: degraded,
      truncated: truncated,
      llmUsed: llmUsed,
      wordCount: wordCount,
      wordLimit: wordLimit,
      order: order,
    ));

List<TrendPointModel> demoPoints() => const [
      TrendPointModel(key: '2026-12-14', label: '12-14', start: '2026-12-14', end: '2026-12-14', expense: 120, income: 0, net: -120, count: 2),
      TrendPointModel(key: '2026-12-15', label: '12-15', start: '2026-12-15', end: '2026-12-15', expense: 80, income: 500, net: 420, count: 2),
      TrendPointModel(key: '2026-12-16', label: '12-16', start: '2026-12-16', end: '2026-12-16', expense: 200, income: 0, net: -200, count: 3),
    ];

ReportTrendsModel demoEmptyTrends(String granularity, {String month = '2026-12'}) => ReportTrendsModel(
      granularity: granularity,
      anchor: '2026-12-20',
      timezone: 'Asia/Shanghai',
      rangeStart: '2026-12-07',
      rangeEnd: '2026-12-20',
      buckets: 14,
      points: const [],
      categories: const [],
      totalsExpense: 0,
      totalsIncome: 0,
      totalsNet: 0,
      totalsCount: 0,
      budget: TrendBudget(
        month: month,
        hasAny: false,
        hasTotal: false,
        derivedTotal: false,
        totalBudget: null,
        totalSpent: 0,
        remaining: null,
        usedPct: null,
        overBudget: false,
        items: const [],
      ),
      hasData: false,
    );

ReportTrendsModel demoFullTrends(String granularity) => ReportTrendsModel(
      granularity: granularity,
      anchor: '2026-12-20',
      timezone: 'Asia/Shanghai',
      rangeStart: '2026-12-07',
      rangeEnd: '2026-12-20',
      buckets: 14,
      points: demoPoints(),
      categories: const [
        TrendCategory(category: '餐饮', amount: 250, count: 5, sharePct: 62.5, colorIndex: 0),
        TrendCategory(category: '交通', amount: 150, count: 2, sharePct: 37.5, colorIndex: 1),
      ],
      totalsExpense: 400,
      totalsIncome: 500,
      totalsNet: 100,
      totalsCount: 7,
      budget: const TrendBudget(
        month: '2026-12',
        hasAny: true,
        hasTotal: true,
        derivedTotal: false,
        totalBudget: 3000,
        totalSpent: 400,
        remaining: 2600,
        usedPct: 13.3,
        overBudget: false,
        items: [
          TrendBudgetItem(category: '餐饮', budget: 300, spent: 250, remaining: 50, usedPct: 83.3, status: 'near_limit', overBudget: false, nearLimit: true),
          TrendBudgetItem(category: '交通', budget: 100, spent: 150, remaining: -50, usedPct: 150, status: 'over_budget', overBudget: true, nearLimit: false),
        ],
      ),
      hasData: true,
    );

ReportHistoryItem demoHistoryItem({
  required String id,
  String type = 'daily',
  required String periodKey,
  int version = 1,
  bool isCurrent = true,
  bool degraded = false,
  bool llmUsed = true,
  bool truncated = false,
  int wordCount = 100,
  int wordLimit = 120,
  String overview = '',
}) =>
    ReportHistoryItem(
      id: id,
      type: type,
      title: '${reportTypeLabel(type)} $periodKey',
      periodKey: periodKey,
      periodStart: periodKey,
      periodEnd: periodKey,
      timezone: 'Asia/Shanghai',
      version: version,
      isCurrent: isCurrent,
      status: degraded ? 'degraded' : 'ok',
      degraded: degraded,
      degradedReason: degraded ? 'llm_error' : null,
      llmUsed: llmUsed,
      truncated: truncated,
      wordCount: wordCount,
      wordLimit: wordLimit,
      generatedBy: llmUsed ? 'llm' : 'template',
      createdAt: '2026-12-20T01:05:00.000Z',
      source: 'generated',
      overviewExcerpt: overview,
    );

/// 不发起任何真实网络请求的假服务：所有用到的接口都返回可控数据。
class FakeReportService extends ReportService {
  FakeReportService() : super(baseUrl: 'http://fake.lifeos.local', apiKey: 'test-key');

  final List<String> trendRequests = [];
  Completer<ReportTrendsModel>? trendsGate;
  bool failTrends = false;
  ReportTrendsModel? trends;

  final List<Map<String, Object?>> historyRequests = [];
  Completer<ReportHistoryPage>? historyGate;
  bool failHistory = false;
  List<ReportHistoryItem> historyItems = [];

  final List<(String, String)> snapshotRequests = [];
  ReportSnapshot? snapshotResult;
  bool failSnapshot = false;

  final List<Map<String, Object?>> generateRequests = [];
  Completer<ReportSnapshot>? generateGate;
  bool failGenerate = false;
  ReportSnapshot? generateResult;

  @override
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) {
    trendRequests.add(granularity);
    final gate = trendsGate;
    if (gate != null) return gate.future;
    if (failTrends) return Future.error(const ReportApiException(500, '服务器内部错误'));
    final t = trends;
    if (t == null) return Future.value(demoEmptyTrends(granularity));
    if (t.granularity != granularity && t.hasData) return Future.value(demoFullTrends(granularity));
    return Future.value(t);
  }

  @override
  Future<ReportHistoryPage> getHistory({
    String? type,
    String? period,
    int limit = 30,
    int offset = 0,
    bool allVersions = false,
  }) {
    historyRequests.add({'type': type, 'period': period, 'limit': limit, 'offset': offset, 'allVersions': allVersions});
    final gate = historyGate;
    if (gate != null) return gate.future;
    if (failHistory) return Future.error(const ReportApiException(500, '历史接口不可用'));
    var list = historyItems;
    if (type != null && type.isNotEmpty) list = list.where((e) => e.type == type).toList();
    if (period != null && period.isNotEmpty) list = list.where((e) => e.periodKey == period).toList();
    if (!allVersions) {
      final seen = <String>{};
      list = list.where((e) => e.isCurrent && seen.add(e.periodKey)).toList();
    }
    return Future.value(ReportHistoryPage(items: list, total: list.length, limit: limit, offset: offset, allVersions: allVersions));
  }

  @override
  Future<ReportSnapshot> getSnapshot(String type, String periodKey, {int? version}) {
    snapshotRequests.add((type, periodKey));
    if (failSnapshot) return Future.error(const ReportApiException(404, '未找到该周期的报告快照'));
    final s = snapshotResult;
    if (s == null) return Future.error(const ReportApiException(404, '未找到该周期的报告快照'));
    return Future.value(s);
  }

  @override
  Future<ReportSnapshot> generate({required String type, String? date, String? period, bool force = false}) {
    generateRequests.add({'type': type, 'date': date, 'period': period, 'force': force});
    final gate = generateGate;
    if (gate != null) return gate.future;
    if (failGenerate) return Future.error(const ReportApiException(502, 'AI 服务暂时不可用'));
    final fallbackKey = type == 'daily' ? (date ?? '2026-12-20') : (type == 'monthly' ? (period ?? '2026-12') : (period ?? '2026-12-14'));
    return Future.value(generateResult ?? demoSnapshot(type: type, periodKey: fallbackKey));
  }
}

// ---------------------------------------------------------------------------
// 模型与服务
// ---------------------------------------------------------------------------

void main() {
  group('报告模型（v1.6）', () {
    test('结构化数字只来自 facts 事实表，不解析 LLM 文本里的数字', () {
      final raw = demoSnapshotRaw();
      raw['sections'] = [
        _sec('overview', '概览', '模型乱写的数字：支出 ¥9,999，收入 ¥0，结余 -¥9,999，预算已用 99.9%。'),
        _sec('limitations', '数据局限', '仅统计当前成员已确认数据。'),
      ];
      final snap = ReportSnapshot(raw);
      final figs = reportHeadlineFigures(snap);
      String val(String label) => figs.firstWhere((f) => f.label == label).value;
      expect(val('支出'), '¥1,000');
      expect(val('收入'), '¥3,000');
      expect(val('结余'), '¥2,000');
      expect(val('总预算'), '¥3,000');
      expect(val('预算已用'), '33.3%');
      expect(val('预算剩余'), '¥2,000');
      expect(val('大额支出'), '1 笔');
      expect(val('疑似重复'), '0 笔');
      expect(val('平均睡眠'), '7.2h');
      // 文本里被改写过的数字不会出现在结构化数字中。
      expect(figs.map((f) => f.value).toList(), isNot(contains('¥9,999')));
    });

    test('章节按固定顺序重排：概览→关键数字→趋势/变化→风险/提醒→可执行建议→数据局限', () {
      final snap = demoSnapshot(order: const ['limitations', 'suggestions', 'risks', 'trends', 'key_numbers', 'overview']);
      expect(snap.sections.map((s) => s.key).toList(), kReportSectionOrder);
      expect(snap.sections.map((s) => s.title).toList(), ['概览', '关键数字', '趋势/变化', '风险/提醒', '可执行建议', '数据局限']);
      expect(snap.degraded, isFalse);
      expect(snap.llmUsed, isTrue);
      expect(snap.truncated, isFalse);
    });

    test('降级快照只从 status 或 degraded 字段识别，旧快照回退 summary_markdown', () {
      final raw = demoSnapshotRaw(degraded: true, llmUsed: false);
      raw['status'] = 'ok'; // 只有 degraded 标志
      final degraded = ReportSnapshot(raw);
      expect(degraded.degraded, isTrue);
      expect(degraded.degradedReason, 'llm_error');
      expect(degraded.llmUsed, isFalse);

      final legacy = ReportSnapshot({'period_type': 'weekly', 'period_key': '2025-01-06', 'summary_markdown': '# 旧版周报\n内容', 'status': 'legacy'});
      expect(legacy.type, 'weekly');
      expect(legacy.sections.single.key, 'summary');
      expect(legacy.sections.single.content, contains('旧版周报'));

      final empty = ReportSnapshot({'period_type': 'daily', 'period_key': '2026-12-20'});
      expect(empty.sections, isEmpty);
      expect(empty.hasContent, isFalse);
    });

    test('历史条目展示标题与周期格式', () {
      final item = demoHistoryItem(id: 'h1', periodKey: '2026-12-19', version: 2);
      expect(item.displayTitle, '日报');
      expect(item.periodKey, '2026-12-19');
      final parsed = ReportHistoryPage.fromJson({
        'items': [
          {'id': 'a', 'type': 'monthly', 'title': '月报 2026-11', 'period_key': '2026-11', 'version': 1, 'is_current': 1, 'status': 'degraded', 'word_count': 590, 'word_limit': 600},
        ],
        'total': 1,
        'limit': 30,
        'offset': 0,
        'all_versions': false,
      });
      expect(parsed.items.single.displayTitle, '月报');
      expect(parsed.items.single.degraded, isTrue);
      expect(parsed.items.single.type, 'monthly');
    });

    test('ReportService 请求路径/鉴权头/force 字段正确，错误映射为 ReportApiException', () async {
      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        final body = utf8.encode(jsonEncode({'id': 'x', 'version': 2, 'type': 'weekly', 'period_key': '2026-12-14'}));
        return http.Response.bytes(body, 200, headers: {'content-type': 'application/json'});
      });
      final svc = ReportService(baseUrl: 'http://example.test/', apiKey: 'key-123', client: client);
      final snap = await svc.generate(type: 'weekly', period: '2026-12-14', force: true);
      expect(snap.version, 2);
      expect(captured, isNotNull);
      expect(captured!.method, 'POST');
      expect(captured!.url.path, '/api/reports/generate');
      final apiKeyHeader = captured!.headers.entries.firstWhere((e) => e.key.toLowerCase() == 'x-api-key').value;
      expect(apiKeyHeader, 'key-123');
      final sent = jsonDecode(captured!.body) as Map<String, dynamic>;
      expect(sent['type'], 'weekly');
      expect(sent['period'], '2026-12-14');
      expect(sent['force'], true);

      final failing = MockClient((_) async {
        final body = utf8.encode(jsonEncode({'message': 'period_type 必须是 daily/weekly/monthly'}));
        return http.Response.bytes(body, 400, headers: {'content-type': 'application/json'});
      });
      final svc2 = ReportService(baseUrl: 'http://example.test', apiKey: 'k', client: failing);
      await expectLater(
        () => svc2.getTrends(granularity: 'quarter'),
        throwsA(isA<ReportApiException>().having((e) => e.message, 'message', contains('period_type'))),
      );
    });
  });

  // -------------------------------------------------------------------------
  // 趋势页三图
  // -------------------------------------------------------------------------

  group('趋势页三图（v1.6）', () {
    testWidgets('展示支出趋势、分类占比、结余与预算进度三图，按日/周/月切换重新请求', (tester) async {
      _useTallSurface(tester);
      final state = AppState();
      state.metrics.clear();
      state.budgets.clear();
      state.transactions.clear();
      final fake = FakeReportService()..trends = demoFullTrends('day');

      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: state, reportService: fake)));
      await tester.pumpAndSettle();

      expect(fake.trendRequests, ['day']);
      expect(find.text('收支与预算趋势'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-category')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-budget')), findsOneWidget);
      // 三张图（支出折线/分类环形图/结余柱状 + 预算进度条）都真实渲染，不是占位。
      expect(find.byKey(const Key('trend-expense-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-category-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-net-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-budget-chart')), findsOneWidget);
      expect(find.text('支出趋势'), findsOneWidget);
      expect(find.text('分类占比'), findsOneWidget);
      expect(find.text('结余与预算进度'), findsOneWidget);
      expect(find.text('近 14 天 · 按日'), findsOneWidget);

      // 数字来自接口 totals / budget，而不是写死的示例。
      expect(find.text('支出 ¥400'), findsOneWidget);
      expect(find.text('收入 ¥500'), findsOneWidget);
      expect(find.text('结余 ¥100'), findsOneWidget);
      expect(find.text('总预算 ¥3,000'), findsOneWidget);
      expect(find.text('已花 ¥400'), findsOneWidget);
      expect(find.text('还可花 ¥2,600'), findsOneWidget);
      expect(find.text('已使用总预算的 13.3%'), findsOneWidget);

      await tester.tap(find.descendant(of: find.byKey(const Key('trend-granularity-switch')), matching: find.text('按周')));
      await tester.pumpAndSettle();
      expect(fake.trendRequests, ['day', 'week']);
      expect(find.text('近 8 周 · 按周'), findsOneWidget);

      await tester.tap(find.descendant(of: find.byKey(const Key('trend-granularity-switch')), matching: find.text('按月')));
      await tester.pumpAndSettle();
      expect(fake.trendRequests, ['day', 'week', 'month']);
      expect(find.text('近 6 个月 · 按月'), findsOneWidget);
      expect(find.byKey(const Key('trend-category-chart')), findsOneWidget);
    });

    testWidgets('加载中显示加载态，返回后渲染图表', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..trendsGate = Completer<ReportTrendsModel>();
      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: AppState(), reportService: fake)));
      await tester.pump();
      expect(find.byKey(const Key('trends-loading')), findsOneWidget);
      expect(find.text('正在加载趋势数据…'), findsOneWidget);
      expect(find.byKey(const Key('trend-card-expense')), findsNothing);

      fake.trendsGate!.complete(demoFullTrends('day'));
      fake.trendsGate = null;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-loading')), findsNothing);
      expect(find.byKey(const Key('trend-expense-chart')), findsOneWidget);
    });

    testWidgets('加载失败显示错误与重试，不显示任何假数据；重试成功后展示三图', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..failTrends = true;
      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trends-error')), findsOneWidget);
      expect(find.textContaining('趋势数据加载失败：服务器内部错误'), findsOneWidget);
      expect(find.byKey(const Key('trend-expense-chart')), findsNothing);
      expect(find.byKey(const Key('trend-category-chart')), findsNothing);
      expect(find.byKey(const Key('trend-budget-chart')), findsNothing);

      fake.failTrends = false;
      fake.trends = demoFullTrends('day');
      await tester.tap(find.byKey(const Key('trends-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-error')), findsNothing);
      expect(find.byKey(const Key('trend-expense-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-category-chart')), findsOneWidget);
      expect(find.byKey(const Key('trend-budget-chart')), findsOneWidget);
      expect(fake.trendRequests, ['day', 'day']);
    });

    testWidgets('空数据时三张卡片给出空态文案，不画假曲线/假占比/假预算', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..trends = demoEmptyTrends('day');
      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('trend-card-expense')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-category')), findsOneWidget);
      expect(find.byKey(const Key('trend-card-budget')), findsOneWidget);
      expect(find.byKey(const Key('trend-expense-chart')), findsNothing);
      expect(find.byKey(const Key('trend-category-chart')), findsNothing);
      expect(find.byKey(const Key('trend-net-chart')), findsNothing);
      expect(find.byKey(const Key('trend-budget-chart')), findsNothing);
      expect(find.text('所选区间暂无收支记录，先记一笔账再看趋势'), findsOneWidget);
      expect(find.text('所选区间暂无支出分类数据'), findsOneWidget);
      expect(find.text('所选区间暂无收支记录'), findsOneWidget);
      expect(find.textContaining('2026-12 尚未设置预算'), findsOneWidget);
      // 汇总数字如实为 ¥0（来自接口 totals），不是伪造的非零示例。
      expect(find.text('支出 ¥0'), findsOneWidget);
      expect(find.text('收入 ¥0'), findsOneWidget);
      expect(find.text('结余 ¥0'), findsOneWidget);
    });

    testWidgets('未配置服务器/API Key 时三图区显示未连接提示，不发请求', (tester) async {
      _useTallSurface(tester);
      final state = AppState();
      state.apiKey = '';
      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: state)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('trends-not-connected')), findsOneWidget);
      expect(find.textContaining('尚未连接服务器，暂时无法加载支出趋势、分类占比与预算进度'), findsOneWidget);
      expect(find.byKey(const Key('trend-expense-chart')), findsNothing);
    });

    testWidgets('趋势页右上角「报告中心」入口可打开报告中心', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..historyItems = [demoHistoryItem(id: 'w1', type: 'weekly', periodKey: '2026-12-14', wordLimit: 400, overview: '本周结余 ¥200。')];
      await tester.pumpWidget(MaterialApp(home: TrendsPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reports-center-entry')), findsOneWidget);
      await tester.tap(find.byKey(const Key('reports-center-entry')));
      await tester.pumpAndSettle();

      expect(find.text('报告中心'), findsOneWidget);
      expect(find.byKey(const ValueKey('report-history-w1')), findsOneWidget);
      expect(find.text('本周结余 ¥200。'), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // 报告中心
  // -------------------------------------------------------------------------

  group('报告中心（v1.6）', () {
    List<ReportHistoryItem> dailyItems() => [
          demoHistoryItem(id: 'd1', periodKey: '2026-12-19', version: 2, overview: '本期支出 ¥120，结余 -¥120。'),
          demoHistoryItem(id: 'd0', periodKey: '2026-12-18', degraded: true, llmUsed: false, truncated: true, wordCount: 96, overview: '模板化日报：本期支出 ¥80。'),
        ];

    testWidgets('历史快照列表、降级/截断标识、日周月切换与「含历史版本」筛选', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()
        ..historyItems = [
          ...dailyItems(),
          demoHistoryItem(id: 'd1-v1', periodKey: '2026-12-19', version: 1, isCurrent: false, overview: '旧版本日报。'),
          demoHistoryItem(id: 'w1', type: 'weekly', periodKey: '2026-12-14', version: 1, wordLimit: 400, overview: '本周结余 ¥200。'),
        ];
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();

      expect(find.text('报告中心'), findsOneWidget);
      expect(fake.historyRequests.single['type'], 'weekly');
      // 默认是周报：只展示周报的当前版本。
      expect(find.byKey(const ValueKey('report-history-w1')), findsOneWidget);
      expect(find.byKey(const ValueKey('report-history-d1')), findsNothing);
      expect(find.text('历史快照（1）'), findsOneWidget);
      expect(find.textContaining('2026-12-14 · v1 当前'), findsOneWidget);
      expect(find.text('本周结余 ¥200。'), findsOneWidget);

      // 切到日报：两条当前版本，分别带「AI 解读」与「降级·已截断」标识。
      await tester.tap(find.descendant(of: find.byKey(const Key('report-type-switch')), matching: find.text('日报')));
      await tester.pumpAndSettle();
      expect(fake.historyRequests.last['type'], 'daily');
      expect(find.byKey(const ValueKey('report-history-d1')), findsOneWidget);
      expect(find.byKey(const ValueKey('report-history-d0')), findsOneWidget);
      expect(find.byKey(const ValueKey('report-history-d1-v1')), findsNothing, reason: '默认不含历史版本');
      expect(find.text('历史快照（2）'), findsOneWidget);
      expect(find.text('降级'), findsOneWidget);
      expect(find.text('AI 解读'), findsOneWidget);
      expect(find.text('2026-12-19 · v2 当前'), findsOneWidget);
      expect(find.text('2026-12-18 · v1 当前 · 已截断'), findsOneWidget);
      expect(find.text('96/120 字'), findsOneWidget);

      // 勾选「含历史版本」：包含 12-19 的旧版 v1。
      await tester.tap(find.byKey(const Key('report-all-versions-toggle')));
      await tester.pumpAndSettle();
      expect(fake.historyRequests.last['allVersions'], true);
      expect(find.byKey(const ValueKey('report-history-d1-v1')), findsOneWidget);
      expect(find.text('历史快照（3）'), findsOneWidget);
      expect(find.text('2026-12-19 · v1 历史'), findsOneWidget);

      // 切到月报：没有快照 → 空态。
      await tester.tap(find.descendant(of: find.byKey(const Key('report-type-switch')), matching: find.text('月报')));
      await tester.pumpAndSettle();
      expect(fake.historyRequests.last['type'], 'monthly');
      expect(find.byKey(const Key('report-center-empty')), findsOneWidget);
      expect(find.text('还没有月报快照'), findsOneWidget);
      expect(find.textContaining('生成月报'), findsWidgets);
      expect(find.byKey(const Key('report-history-d1')), findsNothing);
    });

    testWidgets('加载中→加载失败可重试；重试后展示列表', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..historyGate = Completer<ReportHistoryPage>();
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: AppState(), reportService: fake)));
      await tester.pump();
      expect(find.byKey(const Key('report-center-loading')), findsOneWidget);
      expect(find.text('正在加载周报…'), findsOneWidget);

      fake.historyGate!.completeError(const ReportApiException(500, '历史接口不可用'));
      fake.historyGate = null;
      fake.failHistory = true;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-center-error')), findsOneWidget);
      expect(find.textContaining('报告加载失败：历史接口不可用'), findsOneWidget);

      fake.failHistory = false;
      fake.historyItems = [demoHistoryItem(id: 'w1', type: 'weekly', periodKey: '2026-12-14', wordLimit: 400, overview: '本周结余 ¥200。')];
      await tester.tap(find.byKey(const Key('report-center-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-center-error')), findsNothing);
      expect(find.byKey(const ValueKey('report-history-w1')), findsOneWidget);
    });

    testWidgets('点击「生成周报」：force=false 调用生成接口，进入详情页，返回后刷新列表', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()
        ..historyItems = [demoHistoryItem(id: 'w1', type: 'weekly', periodKey: '2026-12-14', wordLimit: 400)]
        ..generateResult = demoSnapshot(type: 'weekly', periodKey: '2026-12-14', version: 2);
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();
      final before = fake.historyRequests.length;

      await tester.tap(find.byKey(const Key('report-generate-button')));
      await tester.pumpAndSettle();

      expect(fake.generateRequests.single['type'], 'weekly');
      expect(fake.generateRequests.single['force'], false);
      // 生成后进入详情页，默认展示新快照。
      expect(find.text('报告详情'), findsOneWidget);
      expect(find.text('第 2 版'), findsOneWidget);
      expect(find.byKey(ValueKey('report-section-overview')), findsOneWidget);
      expect(fake.snapshotRequests, isEmpty, reason: '生成返回的快照直接用于展示，无需再拉一次');
      expect(fake.historyRequests.length, greaterThan(before), reason: '生成后刷新历史列表');

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('报告中心'), findsOneWidget);
      expect(find.byKey(const ValueKey('report-history-w1')), findsOneWidget);
    });

    testWidgets('生成失败时显示错误提示，不伪造快照、不跳转详情', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()
        ..historyItems = [demoHistoryItem(id: 'w1', type: 'weekly', periodKey: '2026-12-14', wordLimit: 400)]
        ..failGenerate = true;
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: AppState(), reportService: fake)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('report-generate-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-center-gen-error')), findsOneWidget);
      // 页面内错误提示 + SnackBar 各出现一次。
      expect(find.textContaining('生成失败：AI 服务暂时不可用'), findsWidgets);
      expect(find.text('报告详情'), findsNothing);
      expect(find.byKey(const ValueKey('report-history-w1')), findsOneWidget);
    });

    testWidgets('点击历史条目进入详情并按 type+periodKey 拉取对应快照', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()
        ..historyItems = dailyItems()
        ..snapshotResult = demoSnapshot(type: 'daily', periodKey: '2026-12-19', wordLimit: 120);
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: AppState(), reportService: fake, initialType: 'daily')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('report-history-d1')));
      await tester.pumpAndSettle();
      expect(fake.snapshotRequests, [('daily', '2026-12-19')]);
      expect(find.text('报告详情'), findsOneWidget);
      expect(find.text('日报 · 周期 2026-12-19'), findsOneWidget);
      expect(find.byKey(ValueKey('report-section-limitations')), findsOneWidget);
    });

    testWidgets('未连接服务器时报告中心给出空态且生成按钮不可用', (tester) async {
      _useTallSurface(tester);
      final state = AppState();
      state.apiKey = '';
      await tester.pumpWidget(MaterialApp(home: ReportCenterPage(state: state)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-center-empty')), findsOneWidget);
      expect(find.text('尚未连接服务器'), findsOneWidget);
      final btn = tester.widget<TextButton>(find.byKey(const Key('report-generate-button')));
      expect(btn.onPressed, isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 报告详情
  // -------------------------------------------------------------------------

  group('报告详情（v1.6）', () {
    testWidgets('按固定顺序渲染六个章节、标题/周期/结构化数字与状态标签', (tester) async {
      _useTallSurface(tester);
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: demoSnapshot())));
      await tester.pumpAndSettle();

      expect(find.text('报告详情'), findsOneWidget);
      expect(find.text('周报 · 周期 2026-12-14'), findsOneWidget);
      expect(find.textContaining('统计区间 2026-12-14 ~ 2026-12-20 · Asia/Shanghai'), findsOneWidget);
      expect(find.text('第 1 版'), findsOneWidget);
      expect(find.text('当前版本'), findsOneWidget);
      expect(find.text('AI 解读'), findsOneWidget);
      expect(find.text('298/400 字'), findsOneWidget);

      for (final key in kReportSectionOrder) {
        expect(find.byKey(ValueKey('report-section-$key')), findsOneWidget, reason: '缺少章节 $key');
      }
      final ys = [for (final key in kReportSectionOrder) tester.getTopLeft(find.byKey(ValueKey('report-section-$key'))).dy];
      for (var i = 1; i < ys.length; i++) {
        expect(ys[i], greaterThan(ys[i - 1]), reason: '章节顺序应为固定顺序：$kReportSectionOrder');
      }
      expect(find.text('概览'), findsOneWidget);
      expect(find.text('关键数字'), findsOneWidget);
      expect(find.text('趋势/变化'), findsOneWidget);
      expect(find.text('风险/提醒'), findsOneWidget);
      expect(find.text('可执行建议'), findsOneWidget);
      expect(find.text('数据局限'), findsOneWidget);
      expect(find.text('本期支出 ¥1,000，收入 ¥3,000，结余 ¥2,000，预算执行平稳。'), findsOneWidget);
      expect(find.text('保持当前支出节奏，为下月预留 10% 弹性预算。'), findsOneWidget);
      expect(find.byKey(const Key('report-degraded-banner')), findsNothing);
      expect(find.byKey(const Key('report-truncated-banner')), findsNothing);
      expect(find.byKey(const Key('report-detail-generating')), findsNothing);

      // 结构化数字区直接取自 facts。
      expect(find.byKey(const Key('report-figures-card')), findsOneWidget);
      expect(find.text('结构化数字（来自数据库事实表）'), findsOneWidget);
      expect(find.text('¥1,000'), findsOneWidget);
      // ¥3,000 同时是「收入」与「总预算」，¥2,000 同时是「结余」与「预算剩余」。
      expect(find.text('¥3,000'), findsNWidgets(2));
      expect(find.text('¥2,000'), findsNWidgets(2));
      expect(find.text('33.3%'), findsOneWidget);
      expect(find.text('1 笔'), findsOneWidget);
      expect(find.text('7.2h'), findsOneWidget);
    });

    testWidgets('后端章节乱序返回时，详情页仍按固定顺序展示', (tester) async {
      _useTallSurface(tester);
      final snap = demoSnapshot(order: const ['limitations', 'suggestions', 'risks', 'trends', 'key_numbers', 'overview']);
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: snap)));
      await tester.pumpAndSettle();
      final keys = kReportSectionOrder;
      final ys = [for (final key in keys) tester.getTopLeft(find.byKey(ValueKey('report-section-$key'))).dy];
      for (var i = 1; i < ys.length; i++) {
        expect(ys[i], greaterThan(ys[i - 1]));
      }
    });

    testWidgets('LLM 文本里被改写的数字不会进入结构化数字区（页面只认 facts）', (tester) async {
      _useTallSurface(tester);
      final raw = demoSnapshotRaw(overviewText: '（被改写的错误解读）本期支出 ¥9,999，结余 -¥9,999。');
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: ReportSnapshot(raw))));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-figures-card')), findsOneWidget);
      expect(find.text('¥1,000'), findsOneWidget);
      expect(find.text('¥2,000'), findsNWidgets(2));
      expect(find.text('¥9,999'), findsNothing);
      expect(find.text('-¥9,999'), findsNothing);
      // 文本原样保留在对应章节里，但不影响数字区。
      expect(find.textContaining('本期支出 ¥9,999'), findsOneWidget);
    });

    testWidgets('降级快照展示降级标识与原因说明，不冒充 AI 解读', (tester) async {
      _useTallSurface(tester);
      final snap = demoSnapshot(degraded: true, llmUsed: false, wordCount: 205);
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: snap)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('report-degraded-banner')), findsOneWidget);
      expect(find.text('降级 · 模板报告'), findsOneWidget);
      expect(find.text('降级提示 · 当前为模板化报告'), findsOneWidget);
      expect(find.textContaining('AI 调用失败（超时），已返回模板化报告'), findsOneWidget);
      expect(find.text('原因：AI 调用失败'), findsOneWidget);
      expect(find.text('AI 解读'), findsNothing);
      // 降级态只显示「降级 · 模板报告」，不显示普通「模板报告」标签。
      expect(find.text('模板报告'), findsNothing);
      expect(find.byKey(const Key('report-truncated-banner')), findsNothing);
      // 降级 ≠ 假数据：模板报告的章节与结构化数字照常展示。
      for (final key in kReportSectionOrder) {
        expect(find.byKey(ValueKey('report-section-$key')), findsOneWidget);
      }
      expect(find.byKey(const Key('report-figures-card')), findsOneWidget);
      expect(find.text('¥1,000'), findsOneWidget);
      expect(find.text('205/400 字'), findsOneWidget);
    });

    testWidgets('截断快照展示截断提示与截断章节，关键数字与六章节仍完整', (tester) async {
      _useTallSurface(tester);
      final snap = demoSnapshot(truncated: true, wordCount: 398);
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: snap)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('report-truncated-banner')), findsOneWidget);
      expect(find.textContaining('内容已达 400 字上限，超限部分已在句子边界截断，关键数字已保留。'), findsOneWidget);
      expect(find.textContaining('被截断章节：可执行建议'), findsOneWidget);
      expect(find.text('已截断'), findsOneWidget);
      expect(find.text('398/400 字'), findsOneWidget);
      expect(find.byKey(const Key('report-degraded-banner')), findsNothing);
      for (final key in kReportSectionOrder) {
        expect(find.byKey(ValueKey('report-section-$key')), findsOneWidget);
      }
      expect(find.byKey(const Key('report-figures-card')), findsOneWidget);
      expect(find.text('¥1,000'), findsOneWidget);
    });

    testWidgets('详情页「生成新版本」走 force=true 重算，生成中显示加载态，完成后切换为新版本', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..generateGate = Completer<ReportSnapshot>();
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: demoSnapshot(version: 1), service: fake)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pump();
      expect(find.byKey(const Key('report-detail-generating')), findsOneWidget);
      expect(find.textContaining('正在重新生成新版本'), findsOneWidget);
      expect(find.text('生成中…'), findsOneWidget);
      expect(fake.generateRequests.single, {'type': 'weekly', 'date': null, 'period': '2026-12-14', 'force': true});

      fake.generateGate!.complete(demoSnapshot(version: 2, wordCount: 399));
      fake.generateGate = null;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-detail-generating')), findsNothing);
      expect(find.text('第 2 版'), findsOneWidget);
      expect(find.text('第 1 版'), findsNothing);
      expect(find.text('399/400 字'), findsOneWidget);
      expect(find.textContaining('已生成新版本 v2'), findsOneWidget);
    });

    testWidgets('详情页重新生成失败时显示错误且保留原快照内容', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..failGenerate = true;
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(snapshot: demoSnapshot(version: 1), service: fake)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-detail-gen-error')), findsOneWidget);
      expect(find.textContaining('生成失败：AI 服务暂时不可用'), findsOneWidget);
      expect(find.text('第 1 版'), findsOneWidget);
      expect(find.byKey(ValueKey('report-section-overview')), findsOneWidget);
    });

    testWidgets('未传入快照时按 type+periodKey 拉取；日报重算传 date 且默认返回历史快照', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..snapshotResult = demoSnapshot(type: 'daily', periodKey: '2026-12-20', wordLimit: 120);
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(type: 'daily', periodKey: '2026-12-20', service: fake)));
      await tester.pumpAndSettle();
      expect(fake.snapshotRequests, [('daily', '2026-12-20')]);
      expect(find.text('日报 · 周期 2026-12-20'), findsOneWidget);
      expect(find.text('298/120 字'), findsOneWidget);

      await tester.tap(find.byKey(const Key('report-detail-generate')));
      await tester.pumpAndSettle();
      expect(fake.generateRequests.single, {'type': 'daily', 'date': '2026-12-20', 'period': null, 'force': true});
    });

    testWidgets('拉取失败显示错误态与重试；重试成功后展示报告；无 service 且无快照时为错误占位而非空白', (tester) async {
      _useTallSurface(tester);
      final fake = FakeReportService()..failSnapshot = true;
      await tester.pumpWidget(MaterialApp(home: ReportDetailPage(type: 'monthly', periodKey: '2026-11', service: fake)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-detail-error')), findsOneWidget);
      expect(find.textContaining('报告加载失败：未找到该周期的报告快照'), findsOneWidget);

      fake.failSnapshot = false;
      fake.snapshotResult = demoSnapshot(type: 'monthly', periodKey: '2026-11', wordLimit: 600, llmUsed: false, degraded: true);
      await tester.tap(find.byKey(const Key('report-detail-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-detail-error')), findsNothing);
      expect(find.text('月报 · 周期 2026-11'), findsOneWidget);
      expect(find.text('600/600 字'), findsNothing, reason: '字数用 wordCount/wordLimit，不写死');
      expect(find.text('298/600 字'), findsOneWidget);
      expect(find.byKey(const Key('report-degraded-banner')), findsOneWidget);

      // 换 key 强制重建 State（否则会复用上一个同类型页面的快照）。
      await tester.pumpWidget(const MaterialApp(home: ReportDetailPage(key: ValueKey('detail-no-args'))));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('report-detail-error')), findsOneWidget);
      expect(find.textContaining('缺少报告标识'), findsOneWidget);
      final btn = tester.widget<TextButton>(find.byKey(const Key('report-detail-generate')));
      expect(btn.onPressed, isNull);
    });
  });
}
