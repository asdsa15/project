/// 趋势图 v2.0 双视角口径（纯 Dart 计算，不依赖 Flutter widget）。
///
/// 背景：`GET /api/reports/trends` 只返回现金流口径（支出 = 账本 `type='expense'`
/// 发生额合计；收入 = 账本 `type='income'` 发生额合计，其中包含退款入账；
/// 结余 = 收入 − 支出）。v2.0 趋势页需要额外的「净消费视角」，其口径与服务端
/// v1.9 `reimburse.ts`（退款归属分类 / `isRefundTxn`）与 `reports.ts`
/// （按上海自然日、成员、`confirm_status='confirmed'`、未软删聚合）对齐：
///
/// * 现金流视角（[TrendViewMode.cashflow]，默认，保持既有行为）：
///   - 支出 = 支出原值；收入 = 收入原值（含退款入账）；结余 = 收入 − 支出。
/// * 净消费视角（[TrendViewMode.net]）：
///   - 退款（`kind='refund'` 的入账行）按同口径归属到对应分类，并从所在周期桶的
///     支出与收入中同时抵减：净消费 = 支出 − 退款；净收入 = 收入 − 退款；
///     结余 = 净收入 − 净消费 = 收入 − 支出（两视角结余一致）。
///   - 分类净额 = 该分类支出 − 归属到该分类的退款；退款超出分类支出（或找不到
///     对应分类支出）的部分汇入「退款抵减」负值行，保证分类净额合计仍等于净消费。
///   - 预算：当月已花 / 分类已花扣除当月退款后重算剩余、使用率与超支状态。
///
/// 退款归属分类规则（同 `resolveRefundCategory`）：
/// 1) `related_txn_no` 命中同账本未删交易 → 取该交易分类；
/// 2) 否则把 `related_txn_no` 当作分类名；
/// 3) 否则取退款行自己的 `category`；空 / `退款` 归入「未分类」。
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart' show BuildContext, InheritedWidget;

import '../../services/report_service.dart';
import '../../utils/reconcile_merge.dart' show beijingDayKey;

double _r2(double v) => double.parse(v.toStringAsFixed(2));
double _r1(double v) => double.parse(v.toStringAsFixed(1));

double _amountOf(dynamic raw) {
  if (raw is num) return raw.toDouble();
  if (raw is String) return double.tryParse(raw.trim()) ?? 0;
  return 0;
}

/// 「退款抵减」行的固定名称（净消费视角下退款超出对应分类支出时的负值汇总行）。
const String kTrendRefundOffsetLabel = '退款抵减';

/// 退款 / 收入行未带分类时的归类名。
const String kTrendUncategorized = '未分类';

/// 旧账本把退款记成 `income + category='退款'`，它不是真实消费分类。
const String kTrendRefundCategory = '退款';

/// 趋势页金额视角（v2.0）。
enum TrendViewMode {
  /// 现金流视角：按实际发生额（原值）展示，退款作为收入入账，不抵减支出。
  cashflow('现金流视角'),

  /// 净消费视角：支出 / 分类 / 预算扣除退款（净额 = 支出 − 退款）。
  net('净消费视角');

  /// 切换控件文案。
  final String label;

  const TrendViewMode(this.label);
}

/// 一条参与「净消费视角」抵减的退款记录（已归属到分类、金额已按分位四舍五入）。
class TrendRefund {
  /// 退款金额（元，> 0）。
  final double amount;

  /// 退款入账时间（`occurred_at` 解析结果）。
  final DateTime occurredAt;

  /// 归属分类（解析后；空 / `退款` 归一为 [kTrendUncategorized]）。
  final String category;

  /// 原始 `kind`（小写，缺省 `refund`）。
  final String kind;

  /// 原始备注。
  final String note;

  const TrendRefund({
    required this.amount,
    required this.occurredAt,
    this.category = kTrendUncategorized,
    this.kind = 'refund',
    this.note = '',
  });

  @override
  String toString() => 'TrendRefund(amount: $amount, occurredAt: $occurredAt, category: $category)';
}

/// 判断一行账本交易是否为「退款」（与服务端 v1.9 `isRefundTxn` / `resolveRefundCategory`
/// 以及 `reconcile_merge._isRefundRow` 的识别范围保持同口径的超集）：
/// * `kind='refund'` 且不是支出方向（`type` 为 `income` / `refund` / 空）；
/// * 旧数据 `type='refund'`；
/// * 旧数据 `type='income'` 且 `category='退款'` 或备注以「退款」开头。
///
/// 普通收入、转账（`transfer` / `repayment`）与支出行一律不算退款。
bool isTrendRefundRow(dynamic raw) {
  if (raw is! Map) return false;
  final kind = (raw['kind'] ?? '').toString().trim().toLowerCase();
  final type = (raw['type'] ?? '').toString().trim().toLowerCase();
  if (kind == 'transfer' || kind == 'repayment') return false;
  if (type == 'expense' || type == 'transfer' || type == 'repayment') return false;
  if (kind == 'refund') return type == 'income' || type == 'refund' || type.isEmpty;
  if (type == 'refund') return true;
  if (type != 'income') return false;
  final category = (raw['category'] ?? '').toString().trim();
  final note = (raw['note'] ?? '').toString().trimLeft();
  return category == kTrendRefundCategory || note.startsWith(kTrendRefundCategory);
}

String _normalizeCategory(dynamic raw) {
  final s = raw == null ? '' : raw.toString().trim();
  if (s.isEmpty || s == kTrendRefundCategory) return kTrendUncategorized;
  return s;
}

/// 从账本交易列表（`AppState.transactions` 的原始行）提取退款记录。
///
/// 过滤条件与服务端趋势聚合一致：未软删、已确认（`confirm_status` 为空视为已确认，
/// `pending` / 其它非确认状态跳过）、`occurred_at` 可解析、金额 > 0、属于 [ownerId]
/// （行带 `owner_id` 时）。结果按发生时间升序、不可变。
///
/// 说明：退款归属分类优先用 `related_txn_no` 查同账本未删交易（[transactions] 内），
/// 因此 [transactions] 应传当前成员可见的完整账本列表，而不只是退款行。
List<TrendRefund> extractTrendRefunds(Iterable<dynamic> transactions, {String? ownerId}) {
  final rows = <Map>[];
  for (final raw in transactions) {
    if (raw is Map) rows.add(raw);
  }
  final categoryById = <String, String>{};
  for (final row in rows) {
    final id = (row['id'] ?? '').toString().trim();
    if (id.isEmpty || row['deleted_at'] != null) continue;
    categoryById[id] = _normalizeCategory(row['category']);
  }
  final out = <TrendRefund>[];
  for (final row in rows) {
    if (row['deleted_at'] != null) continue;
    final status = (row['confirm_status'] ?? '').toString().trim().toLowerCase();
    if (status != '' && status != 'confirmed') continue;
    if (!isTrendRefundRow(row)) continue;
    final rowOwner = (row['owner_id'] ?? '').toString().trim();
    if (ownerId != null && ownerId.isNotEmpty && rowOwner.isNotEmpty && rowOwner != ownerId) continue;
    final when = DateTime.tryParse((row['occurred_at'] ?? '').toString());
    if (when == null) continue;
    final amount = _r2(_amountOf(row['amount']));
    if (amount <= 0) continue;
    final rel = (row['related_txn_no'] ?? '').toString().trim();
    final String category;
    if (rel.isNotEmpty) {
      final hit = categoryById[rel];
      category = hit ?? _normalizeCategory(rel);
    } else {
      category = _normalizeCategory(row['category']);
    }
    out.add(
      TrendRefund(
        amount: amount,
        occurredAt: when,
        category: category,
        kind: (row['kind'] ?? 'refund').toString().trim().toLowerCase(),
        note: (row['note'] ?? '').toString(),
      ),
    );
  }
  out.sort((a, b) => a.occurredAt.compareTo(b.occurredAt));
  return List<TrendRefund>.unmodifiable(out);
}

String _datePart(String s) => s.length >= 10 ? s.substring(0, 10) : s;

bool _inBucket(TrendPointModel p, String day, String granularity) {
  final start = _datePart(p.start.trim());
  final end = _datePart(p.end.trim());
  if (start.isNotEmpty && end.isNotEmpty && start.length >= 10 && end.length >= 10) {
    return day.compareTo(start) >= 0 && day.compareTo(end) < 0;
  }
  switch (granularity) {
    case 'month':
      return day.length >= 7 && p.key.isNotEmpty && day.substring(0, 7) == p.key;
    case 'week':
      return _weekStartKey(day) == p.key;
    default:
      return day == p.key;
  }
}

String _weekStartKey(String day) {
  if (day.length < 10) return day;
  final y = int.tryParse(day.substring(0, 4));
  final m = int.tryParse(day.substring(5, 7));
  final d = int.tryParse(day.substring(8, 10));
  if (y == null || m == null || d == null) return day;
  final date = DateTime.utc(y, m, d);
  final monday = date.subtract(Duration(days: date.weekday - DateTime.monday));
  return '${monday.year.toString().padLeft(4, '0')}-'
      '${monday.month.toString().padLeft(2, '0')}-'
      '${monday.day.toString().padLeft(2, '0')}';
}

/// 把退款按趋势桶（[TrendPointModel.key]）归集，并提供分类 / 月份维度的合计。
///
/// * [inRange]：落在 [points] 任一周期的退款（用于桶级折线、净消费合计、分类净额）；
/// * [byMonth] / [byMonthCategory]：全量退款按北京自然月归集（用于当月预算抵减，
///   不局限于趋势窗口）。
class TrendRefundIndex {
  final List<TrendRefund> refunds;

  /// 落在 [points] 桶内的退款。
  final List<TrendRefund> inRange;

  /// 桶内退款按归属分类合计（元）。
  final Map<String, double> byCategory;

  /// 全量退款按北京月份（`YYYY-MM`）合计（元）。
  final Map<String, double> byMonth;

  /// 全量退款按北京月份 + 归属分类合计（元）。
  final Map<String, Map<String, double>> byMonthCategory;

  /// 桶内退款合计（元）。
  final double total;

  /// 桶 key → 桶内退款合计（元）。
  final Map<String, double> byPointKey;

  const TrendRefundIndex._({
    required this.refunds,
    required this.inRange,
    required this.byCategory,
    required this.byMonth,
    required this.byMonthCategory,
    required this.total,
    required this.byPointKey,
  });

  /// [granularity] 仅在桶缺少 `start` / `end` 时作为 key 匹配的兜底。
  factory TrendRefundIndex.build(
    List<TrendRefund> refunds,
    List<TrendPointModel> points, {
    String granularity = 'day',
  }) {
    final byKey = <String, double>{};
    final inRange = <TrendRefund>[];
    final byCategory = <String, double>{};
    final byMonth = <String, double>{};
    final byMonthCategory = <String, Map<String, double>>{};
    var total = 0.0;
    for (final r in refunds) {
      final day = beijingDayKey(r.occurredAt);
      final month = day.length >= 7 ? day.substring(0, 7) : day;
      byMonth[month] = _r2((byMonth[month] ?? 0) + r.amount);
      final mc = byMonthCategory.putIfAbsent(month, () => <String, double>{});
      mc[r.category] = _r2((mc[r.category] ?? 0) + r.amount);
      TrendPointModel? hit;
      for (final p in points) {
        if (_inBucket(p, day, granularity)) {
          hit = p;
          break;
        }
      }
      if (hit == null) continue;
      inRange.add(r);
      total = _r2(total + r.amount);
      byKey[hit.key] = _r2((byKey[hit.key] ?? 0) + r.amount);
      byCategory[r.category] = _r2((byCategory[r.category] ?? 0) + r.amount);
    }
    return TrendRefundIndex._(
      refunds: refunds,
      inRange: List<TrendRefund>.unmodifiable(inRange),
      byCategory: Map<String, double>.unmodifiable(byCategory),
      byMonth: Map<String, double>.unmodifiable(byMonth),
      byMonthCategory: Map<String, Map<String, double>>.unmodifiable(
        byMonthCategory.map((k, v) => MapEntry(k, Map<String, double>.unmodifiable(v))),
      ),
      total: total,
      byPointKey: Map<String, double>.unmodifiable(byKey),
    );
  }

  /// 某个趋势桶内可抵减的退款合计（元，恒 >= 0）。
  double refundFor(TrendPointModel point) => byPointKey[point.key] ?? 0;

  /// 某北京月份（`YYYY-MM`）的全部退款合计。
  double refundsInMonth(String month) => byMonth[month.trim()] ?? 0;

  /// 某北京月份某归属分类的退款合计。
  double refundsInMonthCategory(String month, String category) =>
      byMonthCategory[month.trim()]?[category] ?? 0;
}

/// 单个趋势桶在当前视角下的数值。
class TrendBucketView {
  /// 当前视角的支出（现金流：支出原值；净消费：支出 − 退款）。
  final double expense;

  /// 当前视角的收入（现金流：收入原值含退款；净消费：收入 − 退款）。
  final double income;

  /// 结余（= 收入原值 − 支出原值，两视角一致）。
  final double net;

  /// 桶内退款抵减额（元，>= 0）。
  final double refund;

  /// 现金流口径支出原值。
  final double grossExpense;

  /// 现金流口径收入原值（含退款入账）。
  final double cashIncome;

  const TrendBucketView({
    required this.expense,
    required this.income,
    required this.net,
    required this.refund,
    required this.grossExpense,
    required this.cashIncome,
  });
}

/// 计算某桶在 [mode] 下的展示数值；[refund] 为该桶内退款合计（由 [TrendRefundIndex.refundFor] 得到）。
TrendBucketView trendBucketView(TrendPointModel p, double refund, TrendViewMode mode) {
  final r = _r2(refund < 0 ? 0 : refund);
  if (mode == TrendViewMode.net && r > 0) {
    return TrendBucketView(
      expense: _r2(p.expense - r),
      income: _r2(p.income - r),
      net: p.net,
      refund: r,
      grossExpense: p.expense,
      cashIncome: p.income,
    );
  }
  return TrendBucketView(
    expense: p.expense,
    income: p.income,
    net: p.net,
    refund: r,
    grossExpense: p.expense,
    cashIncome: p.income,
  );
}

/// 区间合计在当前视角下的数值。
class TrendTotalsView {
  /// 当前视角的支出 / 净消费合计。
  final double expense;

  /// 当前视角的收入合计（净消费视角剔除退款入账）。
  final double income;

  /// 结余合计（两视角一致）。
  final double net;

  /// 区间内退款抵减合计。
  final double refund;

  /// 现金流口径支出合计。
  final double grossExpense;

  /// 现金流口径收入合计（含退款入账）。
  final double cashIncome;

  const TrendTotalsView({
    required this.expense,
    required this.income,
    required this.net,
    required this.refund,
    required this.grossExpense,
    required this.cashIncome,
  });
}

/// 由报告接口返回的现金流合计（`totalsExpense` / `totalsIncome` / `totalsNet`）与
/// 区间内退款合计 [refundInRange] 得到当前视角的合计。
///
/// 现金流视角原样返回；净消费视角：支出减退款、收入减退款、结余不变。
TrendTotalsView trendTotalsForMode({
  required TrendViewMode mode,
  required double totalsExpense,
  required double totalsIncome,
  required double totalsNet,
  double refundInRange = 0,
}) {
  final r = _r2(refundInRange < 0 ? 0 : refundInRange);
  if (mode == TrendViewMode.net && r > 0) {
    return TrendTotalsView(
      expense: _r2(totalsExpense - r),
      income: _r2(totalsIncome - r),
      net: totalsNet,
      refund: r,
      grossExpense: totalsExpense,
      cashIncome: totalsIncome,
    );
  }
  return TrendTotalsView(
    expense: totalsExpense,
    income: totalsIncome,
    net: totalsNet,
    refund: r,
    grossExpense: totalsExpense,
    cashIncome: totalsIncome,
  );
}

/// 净消费视角的分类占比数据：
/// * 各分类净额 = 分类支出 − 归属到该分类的退款（同口径抵减）；
/// * 净额 <= 0 的分类不进入环形图：为负的部分与找不到对应分类支出的退款一起汇入
///   负值行「[kTrendRefundOffsetLabel]」，保证各行金额之和 = 净消费合计；
/// * `sharePct` 以 [netTotal]（缺省为 毛支出 − 退款）为分母；负值行占比为负；
/// * 没有可抵减退款时原样返回 [grossCategories]。
List<TrendCategory> trendNetCategories(
  List<TrendCategory> grossCategories,
  List<TrendRefund> refundsInRange, {
  double? netTotal,
}) {
  if (refundsInRange.isEmpty) return grossCategories;
  final byCat = <String, double>{};
  var refundSum = 0.0;
  for (final r in refundsInRange) {
    byCat[r.category] = _r2((byCat[r.category] ?? 0) + r.amount);
    refundSum = _r2(refundSum + r.amount);
  }
  final positives = <TrendCategory>[];
  var pool = 0.0;
  var grossSum = 0.0;
  final seen = <String>{};
  for (final g in grossCategories) {
    if (g.amount <= 0) continue;
    grossSum = _r2(grossSum + g.amount);
    seen.add(g.category);
    final refunded = byCat[g.category] ?? 0;
    final net = _r2(g.amount - refunded);
    if (net > 0) {
      positives.add(TrendCategory(category: g.category, amount: net, count: g.count, sharePct: 0, colorIndex: g.colorIndex));
    } else if (net < 0) {
      pool = _r2(pool - net);
    }
  }
  for (final entry in byCat.entries) {
    if (seen.contains(entry.key)) continue;
    pool = _r2(pool + entry.value);
  }
  if (pool <= 0 && grossSum <= 0) return const <TrendCategory>[];
  final total = netTotal ?? _r2(grossSum - refundSum);
  positives.sort((a, b) {
    final c = b.amount.compareTo(a.amount);
    return c != 0 ? c : a.category.compareTo(b.category);
  });
  final out = <TrendCategory>[];
  for (final p in positives) {
    out.add(
      TrendCategory(
        category: p.category,
        amount: p.amount,
        count: p.count,
        sharePct: total > 0 ? _r1(p.amount / total * 100) : 0,
        colorIndex: p.colorIndex,
      ),
    );
  }
  if (pool > 0) {
    out.add(
      TrendCategory(
        category: kTrendRefundOffsetLabel,
        amount: _r2(-pool),
        count: 0,
        sharePct: total > 0 ? -_r1(pool / total * 100) : 0,
        colorIndex: 7,
      ),
    );
  }
  return List<TrendCategory>.unmodifiable(out);
}

TrendBudgetItem _recalcBudgetItem(TrendBudgetItem it, double refunded) {
  final spent = _r2(math.max(0.0, it.spent - refunded));
  const eps = 0.005;
  final over = it.budget > 0 && spent > it.budget + eps;
  final remaining = _r2(it.budget - spent);
  final usedPct = it.budget > 0 ? _r1(spent / it.budget * 100) : null;
  final isExhausted = it.budget > 0 && !over && (spent - it.budget).abs() <= eps;
  final near = !over && usedPct != null && usedPct >= 80;
  final status = over ? '超支' : (isExhausted ? '已用尽' : (usedPct != null && usedPct >= 80 ? '接近上限' : '正常'));
  return TrendBudgetItem(
    category: it.category,
    budget: it.budget,
    spent: spent,
    remaining: remaining,
    usedPct: usedPct,
    status: status,
    overBudget: over,
    nearLimit: near,
  );
}

/// 预算数据在当前视角下的数值：
/// * 现金流视角：原样返回 [budget]；
/// * 净消费视角：当月（[TrendBudget.month]）退款抵减当月已花——分类项按归属分类抵减
///   `spent`，总已花抵减当月全部退款；随后按服务端 `collectBudgetFacts` 同公式重算
///   `remaining` / `usedPct` / `overBudget` / `nearLimit` / `status`（接近上限阈值 80%）。
///   当月没有退款时原样返回 [budget]。
TrendBudget trendBudgetForMode(TrendBudget budget, List<TrendRefund> refunds, TrendViewMode mode) {
  if (mode != TrendViewMode.net || refunds.isEmpty) return budget;
  final month = budget.month.trim();
  if (month.isEmpty) return budget;
  var totalRefund = 0.0;
  final byCat = <String, double>{};
  for (final r in refunds) {
    final day = beijingDayKey(r.occurredAt);
    if (day.length < 7 || day.substring(0, 7) != month) continue;
    totalRefund = _r2(totalRefund + r.amount);
    byCat[r.category] = _r2((byCat[r.category] ?? 0) + r.amount);
  }
  if (totalRefund <= 0) return budget;
  final items = <TrendBudgetItem>[];
  for (final it in budget.items) {
    final refunded = byCat[it.category] ?? 0;
    items.add(refunded > 0 ? _recalcBudgetItem(it, refunded) : it);
  }
  final spent = _r2(math.max(0.0, budget.totalSpent - totalRefund));
  final totalBudget = budget.totalBudget;
  final remaining = totalBudget == null ? null : _r2(totalBudget - spent);
  final usedPct = totalBudget != null && totalBudget > 0 ? _r1(spent / totalBudget * 100) : null;
  final over = totalBudget != null && totalBudget > 0 && spent > totalBudget + 0.005;
  return TrendBudget(
    month: budget.month,
    hasAny: budget.hasAny,
    hasTotal: budget.hasTotal,
    derivedTotal: budget.derivedTotal,
    totalBudget: totalBudget,
    totalSpent: spent,
    remaining: remaining,
    usedPct: usedPct,
    overBudget: over,
    items: List<TrendBudgetItem>.unmodifiable(items),
  );
}

/// 视角作用域：`TrendsReportSection` 在切换控件变化时更新 [mode]，内部各图表
/// （[ExpenseTrendChart] / [CategoryDonutChart] / [NetBarChart] / [BudgetBarsChart]）
/// 通过 [modeOf] 读取。未包裹时默认 [TrendViewMode.cashflow]，旧调用零改动。
class TrendViewScope extends InheritedWidget {
  final TrendViewMode mode;

  const TrendViewScope({super.key, required this.mode, required super.child});

  /// 读取当前视角；没有祖先 [TrendViewScope] 时返回 [TrendViewMode.cashflow]。
  static TrendViewMode modeOf(BuildContext context) => maybeModeOf(context) ?? TrendViewMode.cashflow;

  static TrendViewMode? maybeModeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TrendViewScope>()?.mode;

  @override
  bool updateShouldNotify(covariant TrendViewScope oldWidget) => oldWidget.mode != mode;
}
