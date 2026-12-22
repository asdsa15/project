/// 预算建议值与预算周期（月/周/学期）纯函数。
library;

double _round2(double v) => (v * 100).roundToDouble() / 100;

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

String _ym(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 预算周期。
enum BudgetPeriodType {
  month('月预算'),
  week('周预算'),
  semester('学期预算');

  const BudgetPeriodType(this.label);
  final String label;

  static BudgetPeriodType parse(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'week':
      case 'weekly':
      case '周':
        return BudgetPeriodType.week;
      case 'semester':
      case 'term':
      case '学期':
        return BudgetPeriodType.semester;
      default:
        return BudgetPeriodType.month;
    }
  }

  String get key => switch (this) {
        BudgetPeriodType.month => 'month',
        BudgetPeriodType.week => 'week',
        BudgetPeriodType.semester => 'semester',
      };
}

/// 周期区间（含首尾自然日）。
class BudgetPeriodRange {
  const BudgetPeriodRange({
    required this.type,
    required this.start,
    required this.end,
    required this.key,
    required this.label,
  });

  final BudgetPeriodType type;
  final DateTime start;
  final DateTime end;

  /// 用于和 budgets 行匹配的周期键：月=YYYY-MM；周=YYYY-MM-DD（周起始日）；学期=YYYY-MM-DD~YYYY-MM-DD。
  final String key;
  final String label;

  bool contains(DateTime day) {
    final d = _dateOnly(day);
    return !d.isBefore(start) && !d.isAfter(end);
  }
}

/// 计算指定预算周期区间。
/// - 月：自然月；
/// - 周：`weekStartsOn` 1=周一（默认）/7=周日；
/// - 学期：优先使用传入的 `semesterStart/semesterEnd`；否则按常见校历估算：
///   2–7 月为春季学期（2/15 起至 7/10），8 月–次年 1 月为秋季学期（8/25 起至 1/20），落在区间外时顺延。
BudgetPeriodRange budgetPeriodRange(
  BudgetPeriodType type,
  DateTime now, {
  int weekStartsOn = 1,
  DateTime? semesterStart,
  DateTime? semesterEnd,
}) {
  final today = _dateOnly(now);
  switch (type) {
    case BudgetPeriodType.month:
      final start = DateTime(today.year, today.month, 1);
      final end = DateTime(today.year, today.month + 1, 0);
      final key = _ym(start);
      return BudgetPeriodRange(
        type: type,
        start: start,
        end: end,
        key: key,
        label: '$key 月',
      );
    case BudgetPeriodType.week:
      final ws = weekStartsOn == 7 ? DateTime.sunday : DateTime.monday;
      final diff = (today.weekday - ws) % 7;
      final start = today.subtract(Duration(days: diff));
      final end = start.add(const Duration(days: 6));
      final key = _ymd(start);
      return BudgetPeriodRange(
        type: type,
        start: start,
        end: end,
        key: key,
        label: '${start.month}/${start.day}–${end.month}/${end.day} 周',
      );
    case BudgetPeriodType.semester:
      DateTime start;
      DateTime end;
      if (semesterStart != null && semesterEnd != null && !semesterEnd.isBefore(semesterStart)) {
        start = _dateOnly(semesterStart);
        end = _dateOnly(semesterEnd);
      } else {
        // 常见校历估算：春季 2/15–7/10；秋季 8/25–次年 1/20。
        final y = today.year;
        final springStart = DateTime(y, 2, 15);
        final springEnd = DateTime(y, 7, 10);
        final fallStart = DateTime(y, 8, 25);
        final nextSpringEnd = DateTime(y + 1, 1, 20);
        if (!today.isBefore(springStart) && !today.isAfter(springEnd)) {
          start = springStart;
          end = springEnd;
        } else if (!today.isBefore(fallStart) && !today.isAfter(nextSpringEnd)) {
          start = fallStart;
          end = nextSpringEnd;
        } else if (today.isBefore(springStart)) {
          // 1 月下旬–2 月中旬：仍属上一秋季学期。
          start = DateTime(y - 1, 8, 25);
          end = DateTime(y, 1, 20);
        } else {
          // 7 月中旬–8 月下旬：暑假，归入即将开始的秋季学期。
          start = fallStart;
          end = nextSpringEnd;
        }
      }
      final label = start.year == end.year
          ? '${start.year} 学期'
          : '${start.year}-${end.year} 学年学期';
      return BudgetPeriodRange(
        type: type,
        start: start,
        end: end,
        key: '${_ymd(start)}~${_ymd(end)}',
        label: label,
      );
  }
}

/// 预算建议：基于最近 `lookbackMonths` 个完整自然月的已确认支出均值，
/// 向上取整到 `roundTo`（默认 10 元），并给出总预算建议。
class BudgetSuggestion {
  const BudgetSuggestion({
    required this.byCategory,
    required this.total,
    required this.sampleMonths,
    required this.monthCount,
  });

  final Map<String, double> byCategory;
  final double total;
  final int sampleMonths;
  final int monthCount;
}

double _toDouble(dynamic v) {
  if (v is num && v.isFinite) return v.toDouble();
  return double.tryParse((v ?? '').toString()) ?? 0;
}

bool _isConfirmed(Map<String, dynamic> tx) {
  final s = (tx['confirm_status'] ?? '').toString().trim();
  return s.isEmpty || s == 'confirmed';
}

bool _isDeleted(Map<String, dynamic> tx) {
  final d = (tx['deleted_at'] ?? '').toString().trim();
  return d.isNotEmpty && d != 'null' && d != '0';
}

double _ceilTo(double v, double step) {
  if (v <= 0) return 0;
  if (step <= 0) return _round2(v);
  return (v / step).ceilToDouble() * step;
}

/// 根据历史已确认支出计算预算建议。
///
/// [now] 默认为当前时间；只统计 `now` 之前最近 `lookbackMonths` 个完整自然月（不含当月），
/// 排除 pending、软删、收入与退款（category='退款' 的收入）；没有历史数据时返回空建议。
BudgetSuggestion suggestBudgets({
  required List<Map<String, dynamic>> transactions,
  DateTime? now,
  int lookbackMonths = 3,
  double roundTo = 10,
}) {
  final ref = now ?? DateTime.now();
  final currentMonthStart = DateTime(ref.year, ref.month, 1);
  final months = <String>[];
  for (var i = 1; i <= (lookbackMonths < 1 ? 1 : lookbackMonths); i++) {
    final d = DateTime(ref.year, ref.month - i, 1);
    months.add(_ym(d));
  }
  final sums = <String, double>{};
  final seenMonths = <String>{};
  for (final tx in transactions) {
    if (_isDeleted(tx) || !_isConfirmed(tx)) continue;
    final type = (tx['type'] ?? '').toString().trim().toLowerCase();
    if (type != 'expense') continue;
    final rawDate = (tx['occurred_at'] ?? tx['date'] ?? '').toString().trim();
    final parsed = DateTime.tryParse(rawDate);
    if (parsed == null) continue;
    final local = parsed.isUtc ? parsed.toLocal() : parsed;
    final monthKey = _ym(local);
    if (!months.contains(monthKey)) continue;
    if (!local.isBefore(currentMonthStart)) continue;
    final amount = _toDouble(tx['amount']);
    if (amount <= 0) continue;
    final catRaw = (tx['category'] ?? '').toString().trim();
    final cat = catRaw.isEmpty ? '其他' : catRaw;
    if (cat == '退款') continue;
    sums[cat] = (sums[cat] ?? 0) + amount;
    seenMonths.add(monthKey);
  }
  final n = months.length;
  final byCategory = <String, double>{};
  double total = 0;
  final sortedKeys = sums.keys.toList()..sort();
  for (final k in sortedKeys) {
    final avg = (sums[k] ?? 0) / n;
    final suggested = _ceilTo(avg, roundTo);
    if (suggested > 0) {
      byCategory[k] = _round2(suggested);
      total += suggested;
    }
  }
  final totalSuggested = _ceilTo(total, roundTo);
  return BudgetSuggestion(
    byCategory: byCategory,
    total: _round2(totalSuggested),
    sampleMonths: n,
    monthCount: seenMonths.length,
  );
}
