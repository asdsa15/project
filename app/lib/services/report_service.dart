import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// LifeOS v1.6 日/周/月报告 + 趋势页三图的数据服务。
///
/// 独立于 `api_client.dart`（该文件不在 v1.6 报告模块的写入范围内），
/// 但沿用同一套鉴权头（`X-API-Key`）与 JSON 约定。所有接口都只读取
/// 当前 API Key 所属成员的数据，服务端按 owner 隔离。
class ReportApiException implements Exception {
  final int statusCode;
  final String message;
  const ReportApiException(this.statusCode, this.message);

  @override
  String toString() => 'ReportApiException($statusCode): $message';
}

/// 报告类型（与后端 `period_type` 一致）。
const List<String> kReportTypes = ['daily', 'weekly', 'monthly'];

String reportTypeLabel(String type) {
  switch (type) {
    case 'daily':
      return '日报';
    case 'weekly':
      return '周报';
    case 'monthly':
      return '月报';
    default:
      return '报告';
  }
}

String reportTypePeriodHint(String type) {
  switch (type) {
    case 'daily':
      return 'YYYY-MM-DD';
    case 'weekly':
      return 'YYYY-MM-DD（该周任意一天，自动对齐周一）';
    case 'monthly':
      return 'YYYY-MM';
    default:
      return '';
  }
}

/// 固定章节顺序（方案 A.5.2）。即使后端返回顺序有变，前端也按此顺序展示。
const List<String> kReportSectionOrder = [
  'overview',
  'key_numbers',
  'trends',
  'risks',
  'suggestions',
  'limitations',
];

const Map<String, String> kReportSectionTitles = {
  'overview': '概览',
  'key_numbers': '关键数字',
  'trends': '趋势/变化',
  'risks': '风险/提醒',
  'suggestions': '可执行建议',
  'limitations': '数据局限',
};

String reportDegradedReasonLabel(String? reason) {
  switch (reason) {
    case 'llm_not_configured':
      return '未配置 AI 模型';
    case 'llm_skipped':
      return '已跳过 AI 解读';
    case 'llm_error':
      return 'AI 调用失败';
    case 'llm_invalid_output':
      return 'AI 输出格式不合法';
    case 'llm_empty_output':
      return 'AI 输出为空';
    case 'llm_numbers_rejected':
      return 'AI 改写了事实数字，已被拦截';
    case 'llm_output_too_long':
      return 'AI 输出超出字数上限';
    case 'llm_unavailable':
      return 'AI 暂不可用';
    case 'legacy_import':
      return '旧版周报迁移';
    default:
      return '模板报告';
  }
}

/// 金额展示：¥1,234 / ¥12.5 / -¥30。空值展示为 '—'。
String formatMoney(num? value, {bool symbol = true}) {
  if (value == null || value.isNaN || value.isInfinite) return '—';
  final neg = value < 0;
  final abs = value.abs();
  final isInt = (abs - abs.roundToDouble()).abs() < 0.005;
  String intPart;
  String fracPart = '';
  if (isInt) {
    intPart = abs.round().toString();
  } else {
    final fixed = abs.toStringAsFixed(2);
    final parts = fixed.split('.');
    intPart = parts[0];
    fracPart = parts.length > 1 ? '.${parts[1]}' : '';
  }
  final grouped = intPart.replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (m) => ',');
  final body = symbol ? '¥$grouped$fracPart' : '$grouped$fracPart';
  return neg ? '-$body' : body;
}

/// 图表坐标轴用的紧凑金额：¥8,000 → 8k，¥12,000 → 1.2万。
String formatCompactMoney(num value) {
  final abs = value.abs();
  final sign = value < 0 ? '-' : '';
  if (abs >= 10000) return '$sign${(abs / 10000).toStringAsFixed(abs >= 100000 ? 0 : 1)}万';
  if (abs >= 1000) return '$sign${(abs / 1000).toStringAsFixed(abs >= 10000 ? 0 : 1)}k';
  if ((abs - abs.roundToDouble()).abs() < 0.005) return '$sign${abs.round()}';
  return '$sign${abs.toStringAsFixed(1)}';
}

/// 把 ISO 时间转成本地 `YYYY-MM-DD HH:mm`；解析失败原样返回。
String formatReportTime(String? iso, {DateTime? now}) {
  if (iso == null || iso.isEmpty) return '';
  final dt = DateTime.tryParse(iso)?.toLocal();
  if (dt == null) return iso;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
}

double _toDouble(dynamic v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? 0;
  return 0;
}

double? _toNullableDouble(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v);
  return null;
}

int _toInt(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

Map<String, dynamic> _toMap(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  return <String, dynamic>{};
}

List<dynamic> _toList(dynamic v) => v is List ? v : const [];

// ---------------------------------------------------------------------------
// 快照模型
// ---------------------------------------------------------------------------

class ReportSection {
  final String key;
  final String title;
  final String content;
  const ReportSection({required this.key, required this.title, required this.content});

  factory ReportSection.fromJson(Map<String, dynamic> json) {
    final key = (json['key'] ?? '').toString();
    final title = (json['title'] ?? '').toString();
    return ReportSection(
      key: key,
      title: title.isNotEmpty ? title : (kReportSectionTitles[key] ?? key),
      content: (json['content'] ?? '').toString(),
    );
  }
}

/// 报告快照（`/api/reports/snapshot/...`、`/api/reports/generate` 返回体）。
/// 同时保留原始 JSON，方便后端新增字段时向前兼容。
class ReportSnapshot {
  final Map<String, dynamic> raw;
  const ReportSnapshot(this.raw);
  factory ReportSnapshot.fromJson(Map<String, dynamic> json) => ReportSnapshot(json);

  String get id => (raw['id'] ?? raw['snapshot_id'] ?? '').toString();
  String get type => (raw['type'] ?? raw['period_type'] ?? '').toString();
  String get periodType => (raw['period_type'] ?? raw['type'] ?? '').toString();
  String get title {
    final t = (raw['title'] ?? '').toString();
    if (t.isNotEmpty) return t;
    return '${reportTypeLabel(type)} $periodKey'.trim();
  }

  String get periodKey => (raw['period_key'] ?? '').toString();
  String get periodStart => (raw['period_start'] ?? '').toString();
  String get periodEnd => (raw['period_end'] ?? '').toString();
  String get timezone => (raw['timezone'] ?? 'Asia/Shanghai').toString();
  int get version => _toInt(raw['version']);
  bool get isCurrent => raw['is_current'] == true || raw['is_current'] == 1;
  String get status => (raw['status'] ?? 'ok').toString();
  bool get degraded => raw['degraded'] == true || raw['degraded'] == 1 || status == 'degraded';
  String? get degradedReason {
    final r = raw['degraded_reason'];
    if (r == null) return null;
    final s = r.toString();
    return s.isEmpty ? null : s;
  }

  String get degradedMessage => (raw['degraded_message'] ?? '').toString();
  bool get llmUsed => raw['llm_used'] == true || raw['llm_used'] == 1;
  String get llmModel => (raw['llm_model'] ?? '').toString();
  int get llmRejectedSentences => _toInt(raw['llm_rejected_sentences']);
  int get wordCount => _toInt(raw['word_count']);
  int get wordLimit => _toInt(raw['word_limit']);
  bool get truncated => raw['truncated'] == true || raw['truncated'] == 1;
  List<String> get truncatedSections =>
      _toList(raw['truncated_sections']).map((e) => e.toString()).toList(growable: false);
  String get generatedBy => (raw['generated_by'] ?? '').toString();
  String get createdAt => (raw['created_at'] ?? '').toString();
  String get generatedAt => (raw['generated_at'] ?? '').toString();
  String get source => (raw['source'] ?? '').toString();
  String get keyNumbers => (raw['key_numbers'] ?? '').toString();
  String get summaryMarkdown => (raw['summary_markdown'] ?? '').toString();
  bool get fromStore => raw['from_store'] == true;
  bool get created => raw['created'] == true;

  Map<String, dynamic> get facts => _toMap(raw['facts']);
  Map<String, dynamic> get finance => _toMap(facts['finance']);
  Map<String, dynamic> get budgets => _toMap(facts['budgets']);
  Map<String, dynamic> get anomalies => _toMap(facts['anomalies']);
  Map<String, dynamic> get largeTransactions => _toMap(facts['large_transactions']);
  Map<String, dynamic> get sleep => _toMap(facts['sleep']);

  /// 后端返回的结构化章节；若为空（旧版/异常快照）则退回 summary_markdown。
  List<ReportSection> get sections {
    final list = _toList(raw['sections'])
        .whereType<Map>()
        .map((e) => ReportSection.fromJson(Map<String, dynamic>.from(e)))
        .where((s) => s.content.trim().isNotEmpty)
        .toList();
    if (list.isNotEmpty) return orderedSections(list);
    if (summaryMarkdown.trim().isNotEmpty) {
      return [
        ReportSection(key: 'summary', title: '报告摘要', content: summaryMarkdown.trim()),
      ];
    }
    return const [];
  }

  /// 固定章节顺序：overview → key_numbers → trends → risks → suggestions → limitations，
  /// 未知 key 原样追加在后。
  static List<ReportSection> orderedSections(List<ReportSection> list) {
    final byKey = <String, ReportSection>{};
    final extras = <ReportSection>[];
    for (final s in list) {
      if (kReportSectionOrder.contains(s.key)) {
        byKey.putIfAbsent(s.key, () => s);
      } else {
        extras.add(s);
      }
    }
    return [
      for (final k in kReportSectionOrder)
        if (byKey[k] != null) byKey[k]!,
      ...extras,
    ];
  }

  /// 是否处于「可读的完整快照」状态（加载失败时为 null）。
  bool get hasContent => sections.isNotEmpty;
}

/// 详情页顶部的「结构化数字」：全部直接取自快照的 facts（SQL 聚合事实表），
/// 不从自然语言里解析，避免 LLM 文本影响关键数字展示。
class ReportFigure {
  final String label;
  final String value;
  final bool emphasize;
  const ReportFigure(this.label, this.value, {this.emphasize = false});
}

List<ReportFigure> reportHeadlineFigures(ReportSnapshot s) {
  final out = <ReportFigure>[];
  final f = s.finance;
  if (f.isNotEmpty) {
    out.add(ReportFigure('支出', formatMoney(_toNullableDouble(f['expense'])), emphasize: true));
    out.add(ReportFigure('收入', formatMoney(_toNullableDouble(f['income']))));
    final net = _toNullableDouble(f['net']);
    out.add(ReportFigure('结余', formatMoney(net), emphasize: true));
  }
  final b = s.budgets;
  if ((b['has_any'] == true || b['has_any'] == 1) && b['total_budget'] != null) {
    final totalBudget = _toNullableDouble(b['total_budget']);
    final usedPct = _toNullableDouble(b['used_pct']);
    out.add(ReportFigure('总预算', formatMoney(totalBudget)));
    out.add(ReportFigure(
      '预算已用',
      usedPct == null ? '—' : '${usedPct.toStringAsFixed(1)}%',
      emphasize: b['over_budget'] == true,
    ));
    final remaining = _toNullableDouble(b['remaining']);
    final over = b['over_budget'] == true;
    out.add(ReportFigure(
      over ? '预算超支' : '预算剩余',
      formatMoney(over && remaining != null ? remaining.abs() : remaining),
      emphasize: over,
    ));
  }
  final large = s.largeTransactions;
  if (large.isNotEmpty) {
    out.add(ReportFigure('大额支出', '${_toInt(large['count'])} 笔'));
  }
  final anomalies = s.anomalies;
  if (anomalies.isNotEmpty) {
    out.add(ReportFigure('疑似重复', '${_toInt(anomalies['duplicate_transactions'])} 笔'));
  }
  final sleep = s.sleep;
  final avgHours = _toNullableDouble(sleep['avg_hours']);
  if (avgHours != null) {
    out.add(ReportFigure('平均睡眠', '${avgHours.toStringAsFixed(1)}h'));
  }
  return out;
}

// ---------------------------------------------------------------------------
// 历史列表模型
// ---------------------------------------------------------------------------

class ReportHistoryItem {
  final String id;
  final String type;
  final String title;
  final String periodKey;
  final String periodStart;
  final String periodEnd;
  final String timezone;
  final int version;
  final bool isCurrent;
  final String status;
  final bool degraded;
  final String? degradedReason;
  final bool llmUsed;
  final bool truncated;
  final int wordCount;
  final int wordLimit;
  final String generatedBy;
  final String createdAt;
  final String source;
  final String overviewExcerpt;

  const ReportHistoryItem({
    required this.id,
    required this.type,
    required this.title,
    required this.periodKey,
    required this.periodStart,
    required this.periodEnd,
    required this.timezone,
    required this.version,
    required this.isCurrent,
    required this.status,
    required this.degraded,
    required this.degradedReason,
    required this.llmUsed,
    required this.truncated,
    required this.wordCount,
    required this.wordLimit,
    required this.generatedBy,
    required this.createdAt,
    required this.source,
    required this.overviewExcerpt,
  });

  factory ReportHistoryItem.fromJson(Map<String, dynamic> json) {
    return ReportHistoryItem(
      id: (json['id'] ?? '').toString(),
      type: (json['type'] ?? json['period_type'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      periodKey: (json['period_key'] ?? '').toString(),
      periodStart: (json['period_start'] ?? '').toString(),
      periodEnd: (json['period_end'] ?? '').toString(),
      timezone: (json['timezone'] ?? 'Asia/Shanghai').toString(),
      version: _toInt(json['version']),
      isCurrent: json['is_current'] == true || json['is_current'] == 1,
      status: (json['status'] ?? 'ok').toString(),
      degraded: json['degraded'] == true || json['degraded'] == 1 || json['status'] == 'degraded',
      degradedReason: json['degraded_reason']?.toString(),
      llmUsed: json['llm_used'] == true || json['llm_used'] == 1,
      truncated: json['truncated'] == true || json['truncated'] == 1,
      wordCount: _toInt(json['word_count']),
      wordLimit: _toInt(json['word_limit']),
      generatedBy: (json['generated_by'] ?? '').toString(),
      createdAt: (json['created_at'] ?? '').toString(),
      source: (json['source'] ?? '').toString(),
      overviewExcerpt: (json['overview_excerpt'] ?? '').toString(),
    );
  }

  String get displayTitle {
    final base = title.isNotEmpty && title.endsWith(periodKey) ? reportTypeLabel(type) : title;
    final t = base.isNotEmpty ? base : '${reportTypeLabel(type)} $periodKey';
    return t;
  }
}

class ReportHistoryPage {
  final List<ReportHistoryItem> items;
  final int total;
  final int limit;
  final int offset;
  final bool allVersions;
  const ReportHistoryPage({
    required this.items,
    required this.total,
    required this.limit,
    required this.offset,
    required this.allVersions,
  });

  factory ReportHistoryPage.fromJson(Map<String, dynamic> json) {
    final items = _toList(json['items'])
        .whereType<Map>()
        .map((e) => ReportHistoryItem.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
    return ReportHistoryPage(
      items: items,
      total: _toInt(json['total']),
      limit: _toInt(json['limit']),
      offset: _toInt(json['offset']),
      allVersions: json['all_versions'] == true,
    );
  }
}

// ---------------------------------------------------------------------------
// 趋势模型
// ---------------------------------------------------------------------------

class TrendPointModel {
  final String key;
  final String label;
  final String start;
  final String end;
  final double expense;
  final double income;
  final double net;
  final int count;

  const TrendPointModel({
    required this.key,
    required this.label,
    required this.start,
    required this.end,
    required this.expense,
    required this.income,
    required this.net,
    required this.count,
  });

  factory TrendPointModel.fromJson(Map<String, dynamic> json) {
    return TrendPointModel(
      key: (json['key'] ?? '').toString(),
      label: (json['label'] ?? json['key'] ?? '').toString(),
      start: (json['start'] ?? '').toString(),
      end: (json['end'] ?? '').toString(),
      expense: _toDouble(json['expense']),
      income: _toDouble(json['income']),
      net: _toDouble(json['net']),
      count: _toInt(json['count']),
    );
  }
}

class TrendCategory {
  final String category;
  final double amount;
  final int count;
  final double sharePct;
  final int colorIndex;

  const TrendCategory({
    required this.category,
    required this.amount,
    required this.count,
    required this.sharePct,
    required this.colorIndex,
  });

  factory TrendCategory.fromJson(Map<String, dynamic> json) {
    return TrendCategory(
      category: (json['category'] ?? '').toString(),
      amount: _toDouble(json['amount']),
      count: _toInt(json['count']),
      sharePct: _toDouble(json['share_pct']),
      colorIndex: _toInt(json['color_index']),
    );
  }
}

class TrendBudgetItem {
  final String category;
  final double budget;
  final double spent;
  final double remaining;
  final double? usedPct;
  final String status;
  final bool overBudget;
  final bool nearLimit;

  const TrendBudgetItem({
    required this.category,
    required this.budget,
    required this.spent,
    required this.remaining,
    required this.usedPct,
    required this.status,
    required this.overBudget,
    required this.nearLimit,
  });

  factory TrendBudgetItem.fromJson(Map<String, dynamic> json) {
    return TrendBudgetItem(
      category: (json['category'] ?? '').toString(),
      budget: _toDouble(json['budget']),
      spent: _toDouble(json['spent']),
      remaining: _toDouble(json['remaining']),
      usedPct: _toNullableDouble(json['used_pct']),
      status: (json['status'] ?? '').toString(),
      overBudget: json['over_budget'] == true,
      nearLimit: json['near_limit'] == true,
    );
  }
}

class TrendBudget {
  final String month;
  final bool hasAny;
  final bool hasTotal;
  final bool derivedTotal;
  final double? totalBudget;
  final double totalSpent;
  final double? remaining;
  final double? usedPct;
  final bool overBudget;
  final List<TrendBudgetItem> items;

  const TrendBudget({
    required this.month,
    required this.hasAny,
    required this.hasTotal,
    required this.derivedTotal,
    required this.totalBudget,
    required this.totalSpent,
    required this.remaining,
    required this.usedPct,
    required this.overBudget,
    required this.items,
  });

  factory TrendBudget.fromJson(Map<String, dynamic>? json) {
    final j = json ?? const <String, dynamic>{};
    return TrendBudget(
      month: (j['month'] ?? '').toString(),
      hasAny: j['has_any'] == true || j['has_any'] == 1,
      hasTotal: j['has_total'] == true || j['has_total'] == 1,
      derivedTotal: j['derived_total'] == true || j['derived_total'] == 1,
      totalBudget: _toNullableDouble(j['total_budget']),
      totalSpent: _toDouble(j['total_spent']),
      remaining: _toNullableDouble(j['remaining']),
      usedPct: _toNullableDouble(j['used_pct']),
      overBudget: j['over_budget'] == true,
      items: _toList(j['items'])
          .whereType<Map>()
          .map((e) => TrendBudgetItem.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false),
    );
  }
}

/// `/api/reports/trends` 返回体（见 `server/src/lib/reports.ts` ReportTrends）。
class ReportTrendsModel {
  final String granularity;
  final String anchor;
  final String timezone;
  final String rangeStart;
  final String rangeEnd;
  final int buckets;
  final List<TrendPointModel> points;
  final List<TrendCategory> categories;
  final double totalsExpense;
  final double totalsIncome;
  final double totalsNet;
  final int totalsCount;
  final TrendBudget budget;
  final bool hasData;

  const ReportTrendsModel({
    required this.granularity,
    required this.anchor,
    required this.timezone,
    required this.rangeStart,
    required this.rangeEnd,
    required this.buckets,
    required this.points,
    required this.categories,
    required this.totalsExpense,
    required this.totalsIncome,
    required this.totalsNet,
    required this.totalsCount,
    required this.budget,
    required this.hasData,
  });

  factory ReportTrendsModel.fromJson(Map<String, dynamic> json) {
    final range = _toMap(json['range']);
    final totals = _toMap(json['totals']);
    final points = _toList(json['expense_trend'])
        .whereType<Map>()
        .map((e) => TrendPointModel.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
    final categories = _toList(json['categories'])
        .whereType<Map>()
        .map((e) => TrendCategory.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
    return ReportTrendsModel(
      granularity: (json['granularity'] ?? 'day').toString(),
      anchor: (json['anchor'] ?? '').toString(),
      timezone: (json['timezone'] ?? 'Asia/Shanghai').toString(),
      rangeStart: (range['start'] ?? '').toString(),
      rangeEnd: (range['end'] ?? '').toString(),
      buckets: _toInt(json['buckets']),
      points: points,
      categories: categories,
      totalsExpense: _toDouble(totals['expense']),
      totalsIncome: _toDouble(totals['income']),
      totalsNet: _toDouble(totals['net']),
      totalsCount: _toInt(totals['count']),
      budget: TrendBudget.fromJson(_toMap(json['budget'])),
      hasData: json['has_data'] == true,
    );
  }

  /// 按日近 14 天 / 按周近 8 周 / 按月近 6 个月。
  String get rangeLabel {
    switch (granularity) {
      case 'week':
        return '近 8 周';
      case 'month':
        return '近 6 个月';
      default:
        return '近 14 天';
    }
  }
}

// ---------------------------------------------------------------------------
// 报告服务（HTTP）
// ---------------------------------------------------------------------------

class ReportService {
  ReportService({required this.baseUrl, required this.apiKey, http.Client? client}) : _client = client;

  final String baseUrl;
  final String apiKey;
  final http.Client? _client;

  String get _cleanBase => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
      };

  /// GET 趋势三图数据。
  Future<ReportTrendsModel> getTrends({String granularity = 'day', String? anchor}) async {
    final json = await _send('GET', '/api/reports/trends', query: {
      'granularity': granularity,
      if (anchor != null && anchor.isNotEmpty) 'anchor': anchor,
    });
    return ReportTrendsModel.fromJson(json);
  }

  /// GET 历史快照列表。
  Future<ReportHistoryPage> getHistory({
    String? type,
    String? period,
    int limit = 30,
    int offset = 0,
    bool allVersions = false,
  }) async {
    final json = await _send('GET', '/api/reports/history', query: {
      if (type != null && type.isNotEmpty) 'type': type,
      if (period != null && period.isNotEmpty) 'period': period,
      'limit': '$limit',
      'offset': '$offset',
      if (allVersions) 'all_versions': '1',
    });
    return ReportHistoryPage.fromJson(json);
  }

  /// GET 单个快照详情（默认当前版本，可指定 version 审计旧版）。
  Future<ReportSnapshot> getSnapshot(String type, String periodKey, {int? version}) async {
    final json = await _send(
      'GET',
      '/api/reports/snapshot/$type/${Uri.encodeComponent(periodKey)}',
      query: {if (version != null) 'version': '$version'},
    );
    return ReportSnapshot(json);
  }

  /// POST 生成报告（固定类型）。`force=false` 时同周期已有当前快照直接返回历史；
  /// `force=true` 才重算并保留旧版本。
  Future<ReportSnapshot> generate({
    required String type,
    String? date,
    String? period,
    bool force = false,
  }) async {
    final json = await _send('POST', '/api/reports/generate', body: {
      'type': type,
      if (date != null && date.isNotEmpty) 'date': date,
      if (period != null && period.isNotEmpty) 'period': period,
      'force': force,
    });
    return ReportSnapshot(json);
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
  }) async {
    if (_cleanBase.isEmpty) {
      throw const ReportApiException(0, '尚未配置服务器地址');
    }
    final uri = Uri.parse('$_cleanBase$path').replace(queryParameters: query);
    final ownsClient = _client == null;
    final client = _client ?? http.Client();
    try {
      late http.Response res;
      switch (method) {
        case 'GET':
          res = await client.get(uri, headers: _headers).timeout(const Duration(seconds: 20));
          break;
        case 'POST':
          res = await client
              .post(uri, headers: _headers, body: jsonEncode(body ?? const <String, dynamic>{}))
              .timeout(const Duration(seconds: 60));
          break;
        default:
          throw ArgumentError('Unsupported method: $method');
      }
      dynamic raw;
      if (res.bodyBytes.isNotEmpty) {
        try {
          raw = jsonDecode(utf8.decode(res.bodyBytes));
        } catch (_) {
          raw = null;
        }
      }
      final decoded = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
      if (res.statusCode < 200 || res.statusCode >= 300) {
        final msg = (decoded['message'] ?? decoded['error'] ?? '请求失败').toString();
        throw ReportApiException(res.statusCode, msg);
      }
      if (raw is! Map) {
        throw ReportApiException(res.statusCode, '响应格式异常');
      }
      return decoded;
    } on TimeoutException {
      throw const ReportApiException(0, '请求超时，请检查网络或稍后重试');
    } finally {
      if (ownsClient) client.close();
    }
  }
}
