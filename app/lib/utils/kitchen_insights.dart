/// 食材库存智能预警 + 购物清单联动（v1.6）的纯 Dart 逻辑（不依赖 Flutter，便于单测）。
///
/// 与后端 `server/src/lib/kitchen-insights.ts` 保持同口径：
/// - 到期状态：`expired`（已过期）/ `soon`（今天起 3 天内，含今天）/ `fresh`（更晚）/ `no_expiry`（未填或非法）；
/// - 低库存：`min_qty > 0` 且能从 `qty` 自由文本安全提取出正数，且 `当前数量 < min_qty`；
/// - 风险分（0-100 整数）：过期 `min(100, 90 + 过期天数)`；临期 `80 - 剩余天数*5`（80/75/70/65）；
///   新鲜 `max(10, 60 - (剩余天数-4)*2)`；无到期 `5`；
/// - 建议采购：低库存 / 已过期 / 即将过期的未软删食材，同名（NFKC/空白折叠/小写）合并，
///   数量 = `max(1, 最小值*2 - 当前数量)`（非低库存为 1），组内相加；按 `max_risk` 降序、归一化名称码点升序。
library;

/// 临期阈值：今天起 N 天内（含今天）到期视为 soon。
const int kPantrySoonDays = 3;

/// 无到期日 / 非法到期日的风险分。
const int kRiskNoExpiry = 5;

/// 新鲜食材风险分下限。
const int kRiskFreshFloor = 10;

/// 到期状态：已过期。
const String kPantryStatusExpired = 'expired';

/// 到期状态：即将过期（≤3 天）。
const String kPantryStatusSoon = 'soon';

/// 到期状态：新鲜。
const String kPantryStatusFresh = 'fresh';

/// 到期状态：无到期 / 到期日非法。
const String kPantryStatusNoExpiry = 'no_expiry';

/// 建议采购原因：已过期。
const String kReasonExpired = 'expired';

/// 建议采购原因：即将过期。
const String kReasonSoon = 'soon';

/// 建议采购原因：库存不足。
const String kReasonLowStock = 'low_stock';

/// 建议原因固定顺序。
const List<String> kSuggestionReasons = [
  kReasonExpired,
  kReasonSoon,
  kReasonLowStock,
];

/// 建议原因中文标签。
const Map<String, String> kSuggestionReasonLabels = {
  kReasonExpired: '已过期',
  kReasonSoon: '即将过期',
  kReasonLowStock: '库存不足',
};

/// 到期状态中文标签。
const Map<String, String> kPantryStatusLabels = {
  kPantryStatusExpired: '已过期',
  kPantryStatusSoon: '即将过期',
  kPantryStatusFresh: '新鲜',
  kPantryStatusNoExpiry: '无到期',
};

/// 状态中文标签（未知值回退为空串）。
String pantryStatusText(String status) => kPantryStatusLabels[status] ?? '';

/* ------------------------------ 日期工具（北京时间） ------------------------------ */

const int _beijingOffsetMs = 8 * 60 * 60 * 1000;

String _two(int n) => n.toString().padLeft(2, '0');

/// 北京时间「今天」YYYY-MM-DD；[now] 为空时取当前时刻，永不抛错。
String todayYmdBeijing([DateTime? now]) {
  final utc = (now ?? DateTime.now()).toUtc().add(
    const Duration(milliseconds: _beijingOffsetMs),
  );
  return '${utc.year.toString().padLeft(4, '0')}-${_two(utc.month)}-${_two(utc.day)}';
}

/// 公历日期 → 自 1970-01-01 起的天数（Howard Hinnant civil 算法，对 0000-9999 年稳定）。
int _daysFromCivil(int year, int month, int day) {
  final y = month <= 2 ? year - 1 : year;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yoe = y - era * 400; // [0, 399]
  final doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) ~/ 5 + day - 1;
  final doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy;
  return era * 146097 + doe - 719468;
}

int _daysInMonth(int year, int month) {
  if (month == 2) {
    final leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    return leap ? 29 : 28;
  }
  return const [4, 6, 9, 11].contains(month) ? 30 : 31;
}

/// 严格 `YYYY-MM-DD`（四位年/两位月日 + 真实日历日）；其它一律返回 null。容忍首尾空白。
String? normalizeYmd(dynamic value) {
  if (value is! String) return null;
  final s = value.trim();
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s)) return null;
  final year = int.parse(s.substring(0, 4));
  final month = int.parse(s.substring(5, 7));
  final day = int.parse(s.substring(8, 10));
  if (month < 1 || month > 12) return null;
  if (day < 1 || day > _daysInMonth(year, month)) return null;
  return s;
}

int _ymdToDayNumber(String ymd) => _daysFromCivil(
  int.parse(ymd.substring(0, 4)),
  int.parse(ymd.substring(5, 7)),
  int.parse(ymd.substring(8, 10)),
);

/// `to - from` 的天数差（两者均需是有效 YYYY-MM-DD）。
int diffDaysYmd(String from, String to) =>
    _ymdToDayNumber(to) - _ymdToDayNumber(from);

/// 把可选的 today 入参解析成有效 YYYY-MM-DD：非法/缺失回退到当前北京时间日期。
String resolveTodayYmd(dynamic input) {
  if (input is String) {
    final normalized = normalizeYmd(input);
    if (normalized != null) return normalized;
    return todayYmdBeijing();
  }
  if (input is DateTime) return todayYmdBeijing(input);
  return todayYmdBeijing();
}

/* ------------------------------ 数量解析与低库存 ------------------------------ */

String _toHalfWidthDigits(String text) {
  final out = StringBuffer();
  for (final rune in text.runes) {
    if (rune >= 0xFF10 && rune <= 0xFF19) {
      out.writeCharCode(rune - 0xFEE0);
    } else if (rune == 0xFF0E) {
      out.write('.');
    } else if (rune == 0xFF0B) {
      out.write('+');
    } else if (rune == 0xFF0D || rune == 0x2212 || rune == 0xFE63) {
      out.write('-');
    } else {
      out.writeCharCode(rune);
    }
  }
  return out.toString();
}

/// 从自由文本数量中安全提取第一个正数：`"2个"→2`、`"500 g"→500`、`"1.5kg"→1.5`、`"约 3 瓶"→3`。
/// 千分位逗号（"1,000g"）、全角数字/小数点可识别；无法解析 / 为 0 / 为负 → null。
double? parseQtyNumber(dynamic qty) {
  if (qty is num) {
    final v = qty.toDouble();
    return v.isFinite && v > 0 ? v : null;
  }
  if (qty is! String) return null;
  var text = _toHalfWidthDigits(qty);
  var prev = '';
  final thousands = RegExp(r'(\d)[,，](?=\d{3}(?:\D|$))');
  while (prev != text) {
    prev = text;
    text = text.replaceAllMapped(thousands, (m) => m.group(1)!);
  }
  final m = RegExp(r'[+-]?\d+(?:\.\d+)?').firstMatch(text);
  if (m == null) return null;
  final n = double.tryParse(m.group(0)!);
  if (n == null || !n.isFinite || n <= 0) return null;
  return n;
}

/// 从自由文本数量中提取单位文本（仅展示用，如 "个"/"g"/"kg"/"瓶"）；无单位返回 null。
String? extractQtyUnit(dynamic qty) {
  if (qty is! String) return null;
  final normalized = _toHalfWidthDigits(qty.trim());
  if (normalized.isEmpty) return null;
  final m = RegExp(r'\d+(?:\.\d+)?').firstMatch(normalized);
  if (m == null) return null;
  var rest = normalized.substring(m.end).trim();
  rest = rest.replaceFirst(RegExp(r'^[约大約大约xX×*:：\s]+'), '');
  final unit = rest.split(RegExp(r'[\s,，、;；/（(]+')).first;
  if (unit.isEmpty) return null;
  return unit.length > 12 ? unit.substring(0, 12) : unit;
}

/// 规整 min_qty：仅接受有限正数（数字或数字字符串），其余（缺失/0/负/非法）统一为 0。
double normalizeMinQty(dynamic value) {
  double n = double.nan;
  if (value is num) {
    n = value.toDouble();
  } else if (value is String && value.trim().isNotEmpty) {
    n = double.tryParse(value.trim()) ?? double.nan;
  }
  return n.isFinite && n > 0 ? n : 0;
}

/// 低库存判定：min_qty > 0 且能解析出正数当前数量且 当前数量 < min_qty。
bool evaluateLowStock(dynamic qty, dynamic minQty) {
  final min = normalizeMinQty(minQty);
  if (min <= 0) return false;
  final current = parseQtyNumber(qty);
  return current != null && current > 0 && current < min;
}

/// 把整数值的 double 收敛为 int（8.0 → 8），与后端 JSON 的数字形态一致。
num _cleanNum(double v) =>
    (v.isFinite && v == v.roundToDouble()) ? v.toInt() : v;

/// 数量展示文本：去掉无意义的小数尾零（8.0 → "8"，3.5 → "3.5"）。
String formatQtyNumber(num v) {
  if (v is int) return v.toString();
  final d = v.toDouble();
  if (!d.isFinite) return '0';
  if (d == d.roundToDouble()) return d.round().toString();
  var s = d.toStringAsFixed(2);
  s = s.replaceFirst(RegExp(r'0+$'), '');
  s = s.replaceFirst(RegExp(r'\.$'), '');
  return s;
}

double _roundQty(double n) => (n * 100).round() / 100;

/* ------------------------------ 到期状态与风险分 ------------------------------ */

/// 按状态与 expiry_days 计算 0-100 整数风险分。
int expiryRisk(String status, int? expiryDays) {
  switch (status) {
    case kPantryStatusExpired:
      final overdue = (expiryDays ?? 1).abs();
      final n = overdue < 1 ? 1 : overdue;
      final v = 90 + n;
      return v > 100 ? 100 : v;
    case kPantryStatusSoon:
      final raw = (expiryDays ?? 0).clamp(0, kPantrySoonDays);
      return 80 - raw * 5;
    case kPantryStatusFresh:
      final d = (expiryDays ?? (kPantrySoonDays + 1)) < (kPantrySoonDays + 1)
          ? (kPantrySoonDays + 1)
          : (expiryDays ?? (kPantrySoonDays + 1));
      final v = 60 - (d - (kPantrySoonDays + 1)) * 2;
      return v < kRiskFreshFloor ? kRiskFreshFloor : v;
    case kPantryStatusNoExpiry:
    default:
      return kRiskNoExpiry;
  }
}

/// 到期分类结果。
class KitchenExpiry {
  /// expired / soon / fresh / no_expiry。
  final String status;

  /// 距今天的天数（负数为已过期天数）；无有效日期为 null。
  final int? expiryDays;

  /// 风险分 0-100。
  final int risk;

  /// 规整后的有效期（无效为 null）。
  final String? expiryDate;

  const KitchenExpiry({
    required this.status,
    required this.expiryDays,
    required this.risk,
    required this.expiryDate,
  });
}

/// 按到期文本与「今天」(YYYY-MM-DD) 分类；非法/缺失日期兜底为 no_expiry，不抛错。
KitchenExpiry classifyExpiry(dynamic expiryRaw, String todayYmd) {
  final expiry = normalizeYmd(expiryRaw);
  if (expiry == null) {
    return const KitchenExpiry(
      status: kPantryStatusNoExpiry,
      expiryDays: null,
      risk: kRiskNoExpiry,
      expiryDate: null,
    );
  }
  final today = normalizeYmd(todayYmd) ?? todayYmdBeijing();
  final days = diffDaysYmd(today, expiry);
  String status;
  if (days < 0) {
    status = kPantryStatusExpired;
  } else if (days <= kPantrySoonDays) {
    status = kPantryStatusSoon;
  } else {
    status = kPantryStatusFresh;
  }
  return KitchenExpiry(
    status: status,
    expiryDays: days,
    risk: expiryRisk(status, days),
    expiryDate: expiry,
  );
}

/// 名称归一化（去重键）：全角转半角 → 去首尾空白 → 合并连续空白 → 小写。
String normalizePantryName(dynamic name) {
  if (name is! String) return '';
  final buf = StringBuffer();
  for (final rune in name.runes) {
    if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buf.writeCharCode(rune - 0xFEE0);
    } else if (rune == 0x3000) {
      buf.write(' ');
    } else {
      buf.writeCharCode(rune);
    }
  }
  return buf.toString().trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
}

/// 计算单条食材的洞察（原字段保留 + min_qty/status/expiry_days/low_stock/risk）。
Map<String, dynamic> computePantryItem(
  Map<String, dynamic> row,
  String todayYmd,
) {
  final expiry = classifyExpiry(row['expiry_date'], todayYmd);
  final minQty = normalizeMinQty(row['min_qty']);
  final lowStock = evaluateLowStock(row['qty'], minQty);
  return <String, dynamic>{
    ...row,
    'min_qty': _cleanNum(minQty),
    'status': expiry.status,
    'expiry_days': expiry.expiryDays,
    'low_stock': lowStock,
    'risk': expiry.risk,
  };
}

/* ------------------------------ 建议采购聚合 ------------------------------ */

/// 单条食材的建议采购数量：低库存且可算 → max(1, round2(min*2 - 当前))；否则 1。
/// 传入已计算洞察的条目时以其 low_stock 为准（显式布尔）；未带 low_stock 时按 qty/min_qty 现算。
num suggestedQtyForItem(Map<String, dynamic> item) {
  final min = normalizeMinQty(item['min_qty']);
  final current = parseQtyNumber(item['qty']);
  final rawLow = item['low_stock'];
  final low = rawLow is bool ? rawLow : evaluateLowStock(item['qty'], min);
  if (low && min > 0 && current != null && current > 0) {
    final need = _roundQty(min * 2 - current);
    return _cleanNum(need > 0 ? need : 1);
  }
  return 1;
}

/// 由已计算洞察的食材条目生成去重合并后的建议采购清单（确定性排序）。
List<Map<String, dynamic>> buildShoppingSuggestions(
  List<Map<String, dynamic>> items,
) {
  final accs = <String, Map<String, dynamic>>{};

  for (final item in items) {
    final reasons = <String>[];
    final status = item['status'];
    if (status == kPantryStatusExpired) {
      reasons.add(kReasonExpired);
    } else if (status == kPantryStatusSoon) {
      reasons.add(kReasonSoon);
    }
    if (item['low_stock'] == true) reasons.add(kReasonLowStock);
    if (reasons.isEmpty) continue;

    final rawName = item['name'];
    final displayName = rawName is String ? rawName.trim() : '';
    final key = normalizePantryName(displayName);
    if (key.isEmpty) continue;

    var acc = accs[key];
    if (acc == null) {
      acc = <String, dynamic>{
        'normalized_name': key,
        'name': displayName,
        'qty_raw': 0.0,
        'unit': null,
        'reasons': <String>{},
        'item_ids': <String>[],
        'source_count': 0,
        'max_risk': 0,
      };
      accs[key] = acc;
    }
    (acc['reasons'] as Set<String>).addAll(reasons);
    acc['qty_raw'] =
        (acc['qty_raw'] as double) + suggestedQtyForItem(item).toDouble();
    if (acc['unit'] == null) {
      final unit = extractQtyUnit(item['qty']);
      if (unit != null) acc['unit'] = unit;
    }
    final id = item['id'];
    if (id is String && id.isNotEmpty) {
      (acc['item_ids'] as List<String>).add(id);
    }
    acc['source_count'] = (acc['source_count'] as int) + 1;
    final risk = item['risk'];
    if (risk is num && risk > (acc['max_risk'] as int)) {
      acc['max_risk'] = risk.toInt();
    }
  }

  final out = <Map<String, dynamic>>[];
  for (final acc in accs.values) {
    final suggestedQty = _cleanNum(_roundQty(acc['qty_raw'] as double));
    final reasonSet = acc['reasons'] as Set<String>;
    final reasons = kSuggestionReasons.where(reasonSet.contains).toList();
    final unit = acc['unit'] as String?;
    out.add(<String, dynamic>{
      'name': acc['name'],
      'normalized_name': acc['normalized_name'],
      'suggested_qty': suggestedQty,
      'unit': unit,
      'qty_text': unit != null
          ? '${formatQtyNumber(suggestedQty)} $unit'
          : formatQtyNumber(suggestedQty),
      'reasons': reasons,
      'reason_labels': [
        for (final r in reasons) kSuggestionReasonLabels[r] ?? r,
      ],
      'item_ids': acc['item_ids'],
      'source_count': acc['source_count'],
      'max_risk': acc['max_risk'],
    });
  }

  out.sort((a, b) {
    final ra = a['max_risk'] as int;
    final rb = b['max_risk'] as int;
    if (rb != ra) return rb - ra;
    return (a['normalized_name'] as String).compareTo(
      b['normalized_name'] as String,
    );
  });
  return out;
}

/* ------------------------------ 汇总入口 ------------------------------ */

/// 汇总入口：与后端 `GET /api/kitchen-insights` 返回结构一致。
///
/// 返回 `{today, items, summary: {total, expired, soon, low_stock}, shopping_suggestions}`。
/// [today] 可传 `YYYY-MM-DD`；非法/缺失回退当前北京时间日期。
Map<String, dynamic> computeKitchenInsights(
  List<Map<String, dynamic>> rows, {
  dynamic today,
}) {
  final todayYmd = resolveTodayYmd(today);
  final items = [for (final row in rows) computePantryItem(row, todayYmd)];
  final summary = <String, int>{
    'total': items.length,
    'expired': 0,
    'soon': 0,
    'low_stock': 0,
  };
  for (final item in items) {
    if (item['status'] == kPantryStatusExpired) {
      summary['expired'] = summary['expired']! + 1;
    } else if (item['status'] == kPantryStatusSoon) {
      summary['soon'] = summary['soon']! + 1;
    }
    if (item['low_stock'] == true) {
      summary['low_stock'] = summary['low_stock']! + 1;
    }
  }
  return <String, dynamic>{
    'today': todayYmd,
    'items': items,
    'summary': summary,
    'shopping_suggestions': buildShoppingSuggestions(items),
  };
}

/// 是否软删行（`deleted_at` 非空字符串即视为已删除）。
bool isPantryRowDeleted(Map<String, dynamic> row) {
  final d = row['deleted_at'];
  return d != null && d.toString().trim().isNotEmpty;
}
