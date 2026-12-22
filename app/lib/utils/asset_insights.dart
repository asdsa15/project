/// LifeOS v1.6 大件资产洞察（纯 Dart 逻辑，与服务端 server/src/lib/asset-insights.ts 同口径）。
///
/// 折旧方法（金额四舍五入到分；计划长度 = 有效寿命月数）：
///  - straight_line     直线法：(原价 - 残值) / 寿命月数，最后一月吸收分位尾差。
///  - double_declining  双倍余额递减法：月折旧率 2 / 寿命月数，按月初账面净值计提；
///                      当「剩余可折旧额 / 剩余月数」更大时切换为直线摊销，期末恰好到残值。
///  - sum_of_years      年数总和法：按年权重（寿命年数、寿命年数-1、…、1）分摊可折旧额；
///                      不足整年的最后一年按实际月数均摊该年权重。例：36 个月 → 权重 3:2:1。
///
/// 口径：
///  - 购入当月起按月计提；已折旧/账面净值截至上一个已结束月份；本月折旧为当前自然月计划额。
///  - 购入日期晚于今天 → 未开始：账面净值 = 原价、累计折旧 = 0、本月折旧 = 0。
///  - 寿命为空/<=0 → 不生成计划、不计提；残值 < 0 夹取为 0、残值 > 原价 夹取为原价。
///  - 非法/缺失方法回退直线法；结果确定（同一输入同一输出）。
///
/// 保修状态（warranty_expiry + warranty_remind_days）：
///  - none     未填或日期非法
///  - expired  warranty_expiry < today（daysRemaining 为负，daysOverdue 为已过天数）
///  - upcoming today <= warranty_expiry <= today + N 天（到期当日剩 0 天仍算 upcoming）
///  - ok       warranty_expiry > today + N 天
///  - N = warranty_remind_days：空/非数 → 默认 30；负数 → 0；向下取整。
library;

const List<String> kDepreciationMethods = <String>[
  'straight_line',
  'double_declining',
  'sum_of_years',
];

const Map<String, String> kDepreciationMethodLabels = <String, String>{
  'straight_line': '直线法',
  'double_declining': '双倍余额递减法',
  'sum_of_years': '年数总和法',
};

const List<String> kWarrantyStatuses = <String>['upcoming', 'expired', 'ok', 'none'];

const Map<String, String> kWarrantyStatusLabels = <String, String>{
  'upcoming': '即将到期',
  'expired': '已过期',
  'ok': '保修中',
  'none': '无保修',
};

const String kDefaultDepreciationMethod = 'straight_line';
const int kDefaultWarrantyRemindDays = 30;

const double _dayMs = 86400000;
final RegExp _ymdRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _strictYmdRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 四舍五入到分（与服务端 round2 同口径），消除 -0。
double roundAssetMoney(double value) {
  if (!value.isFinite) return 0;
  final r = ((value + 2.220446049250313e-16) * 100).round() / 100;
  return r == 0 ? 0 : r;
}

double _toFiniteNumber(Object? value, double fallback) {
  if (value is num) {
    final v = value.toDouble();
    return v.isFinite ? v : fallback;
  }
  if (value is String && value.trim().isNotEmpty) {
    final v = double.tryParse(value.trim());
    return (v != null && v.isFinite) ? v : fallback;
  }
  return fallback;
}

double _clampD(double value, double min, double max) {
  if (value < min) return min;
  if (value > max) return max;
  return value;
}

/// 严格解析 YYYY-MM-DD（允许带时间后缀的 ISO 字符串，取前 10 位）；非法日期返回 null。
DateTime? _parseYmd(Object? value) {
  if (value is! String) return null;
  final s = value.trim();
  if (s.length < 10) return null;
  final m = _ymdRe.firstMatch(s.substring(0, 10));
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1900 || y > 9999 || mo < 1 || mo > 12 || d < 1) return null;
  final daysInMonth = DateTime.utc(y, mo + 1, 0).day;
  if (d > daysInMonth) return null;
  return DateTime.utc(y, mo, d);
}

String _formatYmd(DateTime d) {
  final y = d.year.toString().padLeft(4, '0');
  final m = d.month.toString().padLeft(2, '0');
  final day = d.day.toString().padLeft(2, '0');
  return '$y-$m-$day';
}

/// 规整为 YYYY-MM-DD；非法/空返回 null。
String? normalizeAssetYmd(Object? value) {
  final parsed = _parseYmd(value);
  return parsed == null ? null : _formatYmd(parsed);
}

/// 解析评估日：today 为合法 YYYY-MM-DD（严格）时采用；否则用 now（或当前本地时间）的日期。
String resolveAssetTodayYmd({String? today, DateTime? now}) {
  if (today != null) {
    final t = today.trim();
    if (_strictYmdRe.hasMatch(t)) {
      final normalized = normalizeAssetYmd(t);
      if (normalized != null) return normalized;
    }
  }
  return _formatYmd(now ?? DateTime.now());
}

class _MethodNormalization {
  final String method;
  final String requested;
  final bool fallback;
  const _MethodNormalization(this.method, this.requested, this.fallback);
}

/// 规整折旧方法；非法/缺失回退直线法并标记 fallback。
_MethodNormalization _normalizeDepreciationMethod(Object? value) {
  final requested = value is String ? value.trim() : '';
  if (requested.isEmpty) {
    return _MethodNormalization(kDefaultDepreciationMethod, requested, false);
  }
  if (kDepreciationMethods.contains(requested)) {
    return _MethodNormalization(requested, requested, false);
  }
  return _MethodNormalization(kDefaultDepreciationMethod, requested, true);
}

/// 规整提前提醒天数：空/非数 → 30；负数 → 0；向下取整。
int normalizeWarrantyRemindDays(Object? value) {
  final raw = _toFiniteNumber(value, double.nan);
  if (!raw.isFinite) return kDefaultWarrantyRemindDays;
  final v = raw.floor();
  return v < 0 ? 0 : v;
}

class DepreciationMonth {
  /// 第几个折旧月，从 1 开始
  final int month;

  /// 该折旧月所属自然月 YYYY-MM
  final String period;
  final double openingValue;
  final double depreciation;
  final double accumulatedDepreciation;
  final double closingValue;

  const DepreciationMonth({
    required this.month,
    required this.period,
    required this.openingValue,
    required this.depreciation,
    required this.accumulatedDepreciation,
    required this.closingValue,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'month': month,
        'period': period,
        'opening_value': openingValue,
        'depreciation': depreciation,
        'accumulated_depreciation': accumulatedDepreciation,
        'closing_value': closingValue,
      };
}

class DepreciationResult {
  /// 实际采用的方法（非法输入时为回退后的 straight_line）
  final String method;
  final String requestedMethod;
  final bool methodFallback;
  final double purchasePrice;
  final double salvageValue;
  final int usefulLifeMonths;
  final String purchaseDate;
  final String asOf;
  final bool started;
  final int monthsElapsed;
  final int monthsRemaining;
  final double totalDepreciable;
  final double accumulatedDepreciation;
  final double currentBookValue;
  final double thisMonthDepreciation;

  /// 已折旧进度 0..1（可折旧额为 0 时为 0）
  final double progress;

  /// 已持有天数（至少 1、最多 36500）
  final int daysUsed;

  /// 日均成本（沿用旧页面口径：(原价 - 残值) / 已持有天数）
  final double dailyCost;
  final List<DepreciationMonth> schedule;
  final List<String> warnings;

  const DepreciationResult({
    required this.method,
    required this.requestedMethod,
    required this.methodFallback,
    required this.purchasePrice,
    required this.salvageValue,
    required this.usefulLifeMonths,
    required this.purchaseDate,
    required this.asOf,
    required this.started,
    required this.monthsElapsed,
    required this.monthsRemaining,
    required this.totalDepreciable,
    required this.accumulatedDepreciation,
    required this.currentBookValue,
    required this.thisMonthDepreciation,
    required this.progress,
    required this.daysUsed,
    required this.dailyCost,
    required this.schedule,
    required this.warnings,
  });
}

class WarrantyResult {
  /// upcoming / expired / ok / none
  final String status;

  /// 规范化的到期日 YYYY-MM-DD；无保修/非法为 null
  final String? expiry;
  final int remindDays;

  /// 距到期天数：正数=还剩，0=今天到期，负数=已过期；none 时为 null
  final int? daysRemaining;

  /// 已过期天数（未过期为 0；none 时为 null）
  final int? daysOverdue;
  final String label;

  const WarrantyResult({
    required this.status,
    required this.expiry,
    required this.remindDays,
    required this.daysRemaining,
    required this.daysOverdue,
    required this.label,
  });

  bool get hasWarranty => expiry != null;
}

class AssetInsight {
  final DepreciationResult depreciation;
  final WarrantyResult warranty;
  final String? warrantyNotes;

  const AssetInsight({
    required this.depreciation,
    required this.warranty,
    required this.warrantyNotes,
  });
}

({int year, int month}) _addMonths(int y, int m, int offset) {
  final total = y * 12 + (m - 1) + offset;
  return (year: total ~/ 12, month: total % 12 + 1);
}

String _ym(int y, int m) => '${y.toString().padLeft(4, '0')}-${m.toString().padLeft(2, '0')}';

/// 返回每个折旧月的「未取整」折旧额（长度 = life）；分位取整与尾差吸收在 computeAssetDepreciation 处理。
List<double> _weightedMonthly(String method, double price, double salvage, int life) {
  final base = roundAssetMoney(price - salvage);
  if (base <= 0) return List<double>.filled(life, 0);

  if (method == 'straight_line') {
    return List<double>.filled(life, base / life);
  }

  if (method == 'double_declining') {
    final out = List<double>.filled(life, 0);
    var opening = price;
    for (var i = 0; i < life; i++) {
      final remainingMonths = life - i;
      final remainingDep = opening - salvage > 0 ? opening - salvage : 0.0;
      if (remainingDep <= 0) {
        out[i] = 0;
        continue;
      }
      final ddb = opening * (2 / life);
      final straight = remainingDep / remainingMonths;
      final dep = ddb > straight ? ddb : straight;
      final capped = dep < remainingDep ? dep : remainingDep;
      final rounded = i == life - 1 ? remainingDep : roundAssetMoney(capped);
      out[i] = rounded;
      opening = roundAssetMoney(opening - rounded);
    }
    return out;
  }

  // sum_of_years：年权重按整年/最后不足一年分摊
  final years = life / 12;
  final weights = <double>[];
  var remaining = life;
  var yearIndex = 0;
  while (remaining > 0) {
    final count = remaining < 12 ? remaining : 12;
    final yearWeight = years - yearIndex;
    for (var k = 0; k < count; k++) {
      weights.add(yearWeight / count);
    }
    remaining -= count;
    yearIndex += 1;
  }
  final sumWeights = weights.fold<double>(0, (s, w) => s + w);
  final out = List<double>.filled(life, 0);
  for (var i = 0; i < life; i++) {
    out[i] = sumWeights > 0 ? base * weights[i] / sumWeights : 0;
  }
  return out;
}

/// 计算月度折旧计划、当前账面净值、累计折旧与本月折旧。
DepreciationResult computeAssetDepreciation({
  Object? purchasePrice,
  Object? purchaseDate,
  Object? usefulLifeMonths,
  Object? salvageValue,
  Object? depreciationMethod,
  String? today,
  DateTime? now,
}) {
  final warnings = <String>[];

  final methodInfo = _normalizeDepreciationMethod(depreciationMethod);
  if (methodInfo.fallback) warnings.add('invalid_method');

  final rawPrice = _toFiniteNumber(purchasePrice, double.nan);
  double price;
  if (!rawPrice.isFinite || rawPrice < 0) {
    warnings.add('invalid_price');
    price = 0;
  } else {
    price = roundAssetMoney(rawPrice);
  }

  final rawSalvage = _toFiniteNumber(salvageValue, 0);
  final salvage = _clampD(roundAssetMoney(rawSalvage), 0, price);
  if (rawSalvage < 0 || rawSalvage > price) warnings.add('salvage_clamped');
  final base = roundAssetMoney(price - salvage);

  final rawLife = _toFiniteNumber(usefulLifeMonths, double.nan);
  int life;
  if (!rawLife.isFinite || rawLife < 1) {
    final given = usefulLifeMonths != null && usefulLifeMonths != '';
    warnings.add(given ? 'invalid_life' : 'missing_life');
    life = 0;
  } else {
    life = rawLife.floor();
  }

  final purchase = _parseYmd(purchaseDate);
  if (purchase == null) warnings.add('invalid_purchase_date');
  final purchaseDateStr = purchase == null ? '' : _formatYmd(purchase);

  final asOfStr = resolveAssetTodayYmd(today: today, now: now);
  final asOf = _parseYmd(asOfStr)!;

  var isFuture = false;
  if (purchase != null && purchase.isAfter(asOf)) {
    isFuture = true;
    warnings.add('future_purchase_date');
  }

  // ---- 生成计划 ----
  final schedule = <DepreciationMonth>[];
  if (purchase != null && life > 0) {
    final perMonth = _weightedMonthly(methodInfo.method, price, salvage, life);
    var accumulated = 0.0;
    for (var i = 0; i < life; i++) {
      final opening = roundAssetMoney(price - accumulated);
      final remainingBase = roundAssetMoney(base - accumulated);
      var dep = i == life - 1 ? remainingBase : roundAssetMoney(perMonth[i]);
      dep = _clampD(dep, 0, remainingBase);
      dep = roundAssetMoney(dep);
      accumulated = roundAssetMoney(accumulated + dep);
      final ym = _addMonths(purchase.year, purchase.month, i);
      schedule.add(DepreciationMonth(
        month: i + 1,
        period: _ym(ym.year, ym.month),
        openingValue: opening,
        depreciation: dep,
        accumulatedDepreciation: accumulated,
        closingValue: roundAssetMoney(price - accumulated),
      ));
    }
  }

  // ---- 截至 asOf 的账面状态 ----
  final rawElapsed = purchase != null ? (asOf.year - purchase.year) * 12 + (asOf.month - purchase.month) : 0;
  final started = purchase != null && !isFuture;
  final monthsElapsed = started && life > 0 ? (rawElapsed < 0 ? 0 : (rawElapsed > life ? life : rawElapsed)) : 0;
  final accumulatedDepreciation = monthsElapsed > 0 ? schedule[monthsElapsed - 1].accumulatedDepreciation : 0.0;
  final currentBookValue = roundAssetMoney(price - accumulatedDepreciation);
  final thisMonthDepreciation = started && monthsElapsed < life ? schedule[monthsElapsed].depreciation : 0.0;
  final monthsRemaining = started && life > 0 ? (life - monthsElapsed < 0 ? 0 : life - monthsElapsed) : life;

  final rawDays = purchase != null ? ((asOf.millisecondsSinceEpoch - purchase.millisecondsSinceEpoch) / _dayMs).floor() : 0;
  final daysUsed = rawDays < 1 ? 1 : (rawDays > 36500 ? 36500 : rawDays);
  final dailyCost = roundAssetMoney((price - salvage) / daysUsed);
  final progress = base > 0 ? _clampD(accumulatedDepreciation / base, 0, 1) : 0.0;

  return DepreciationResult(
    method: methodInfo.method,
    requestedMethod: methodInfo.requested,
    methodFallback: methodInfo.fallback,
    purchasePrice: price,
    salvageValue: salvage,
    usefulLifeMonths: life,
    purchaseDate: purchaseDateStr,
    asOf: asOfStr,
    started: started,
    monthsElapsed: monthsElapsed,
    monthsRemaining: monthsRemaining,
    totalDepreciable: base,
    accumulatedDepreciation: accumulatedDepreciation,
    currentBookValue: currentBookValue,
    thisMonthDepreciation: thisMonthDepreciation,
    progress: roundAssetMoney(progress * 10000) / 10000,
    daysUsed: daysUsed,
    dailyCost: dailyCost,
    schedule: schedule,
    warnings: warnings,
  );
}

/// 保修/到期状态：upcoming（≤N 天）、expired、ok、none，并给出剩余天数。
WarrantyResult computeWarrantyStatus({
  Object? warrantyExpiry,
  Object? warrantyRemindDays,
  String? today,
  DateTime? now,
}) {
  final remindDays = normalizeWarrantyRemindDays(warrantyRemindDays);
  final expiry = _parseYmd(warrantyExpiry);
  if (expiry == null) {
    return WarrantyResult(
      status: 'none',
      expiry: null,
      remindDays: remindDays,
      daysRemaining: null,
      daysOverdue: null,
      label: kWarrantyStatusLabels['none']!,
    );
  }
  final todayDate = _parseYmd(resolveAssetTodayYmd(today: today, now: now))!;
  final diffDays = ((expiry.millisecondsSinceEpoch - todayDate.millisecondsSinceEpoch) / _dayMs).round();
  final String status;
  if (diffDays < 0) {
    status = 'expired';
  } else if (diffDays <= remindDays) {
    status = 'upcoming';
  } else {
    status = 'ok';
  }
  return WarrantyResult(
    status: status,
    expiry: _formatYmd(expiry),
    remindDays: remindDays,
    daysRemaining: diffDays,
    daysOverdue: diffDays < 0 ? -diffDays : 0,
    label: kWarrantyStatusLabels[status]!,
  );
}

/// 组合：单资产洞察（折旧 + 保修 + 备注）。
AssetInsight computeAssetInsight({
  Object? purchasePrice,
  Object? purchaseDate,
  Object? usefulLifeMonths,
  Object? salvageValue,
  Object? depreciationMethod,
  Object? warrantyExpiry,
  Object? warrantyRemindDays,
  Object? warrantyNotes,
  String? today,
  DateTime? now,
}) {
  final notes = warrantyNotes is String && warrantyNotes.trim().isNotEmpty ? warrantyNotes.trim() : null;
  return AssetInsight(
    depreciation: computeAssetDepreciation(
      purchasePrice: purchasePrice,
      purchaseDate: purchaseDate,
      usefulLifeMonths: usefulLifeMonths,
      salvageValue: salvageValue,
      depreciationMethod: depreciationMethod,
      today: today,
      now: now,
    ),
    warranty: computeWarrantyStatus(
      warrantyExpiry: warrantyExpiry,
      warrantyRemindDays: warrantyRemindDays,
      today: today,
      now: now,
    ),
    warrantyNotes: notes,
  );
}

/// 直接从 AppState.assets 的行（snake_case）计算洞察；旧行缺新列时自动走默认值。
AssetInsight computeAssetInsightFromRow(Map<String, dynamic> row, {String? today, DateTime? now}) {
  return computeAssetInsight(
    purchasePrice: row['purchase_price'],
    purchaseDate: row['purchase_date'],
    usefulLifeMonths: row['useful_life_months'],
    salvageValue: row['salvage_value'],
    depreciationMethod: row['depreciation_method'],
    warrantyExpiry: row['warranty_expiry'],
    warrantyRemindDays: row['warranty_remind_days'],
    warrantyNotes: row['warranty_notes'],
    today: today,
    now: now,
  );
}
