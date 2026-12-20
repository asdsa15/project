// 账本纯计算工具：本地账期（月份）区间与金额「整数分」运算。
//
// 约定：
// - 账期月份一律指设备本地时区的公历年月，对应
//   [当月 1 日 00:00:00 本地, 下月 1 日 00:00:00 本地) 左闭右开区间；
// - occurred_at 是 UTC 时间字符串，筛选时先解析为绝对时间点（UTC 毫秒）
//   再与上述本地月初/下月初转成 UTC 后的区间比较，不做字符串前缀匹配；
// - utcOffset 只用于固定时区测试/历史对账；正常记账传 null 使用设备本地时区
//   （由 DateTime 本地构造自动处理夏令时）。

String _two(int n) => n.toString().padLeft(2, '0');

/// 规范月份键为 `YYYY-MM`；无法解析返回 null。
String? normalizeMonthKey(String raw) {
  final m = RegExp(r'^\s*(\d{4})-(\d{1,2})\s*$').firstMatch(raw);
  if (m == null) return null;
  final year = int.parse(m.group(1)!);
  final month = int.parse(m.group(2)!);
  if (month < 1 || month > 12) return null;
  return formatMonthKey(year, month);
}

/// 由年、月构造 `YYYY-MM` 月份键。
String formatMonthKey(int year, int month) =>
    '${year.toString().padLeft(4, '0')}-${_two(month)}';

/// [localInMonth] 所在本地月份的 UTC 左闭右开区间。
///
/// - 未传 [utcOffset]：按设备本地时区构造月初/下月初。若传入 UTC DateTime，
///   先 `toLocal()` 再取其年月（与账本时区一致）。
/// - 传入 [utcOffset]：把 [localInMonth] 当作一个绝对时间点，换算到该固定偏移
///   下的年月后构造月初/下月初，再转回 UTC 时间点。
({DateTime startUtc, DateTime endUtc}) monthRangeUtc(
  DateTime localInMonth, {
  Duration? utcOffset,
}) {
  if (utcOffset != null) {
    final local = localInMonth.toUtc().add(utcOffset);
    final startLocalAsUtc = DateTime.utc(local.year, local.month, 1);
    final endLocalAsUtc = DateTime.utc(local.year, local.month + 1, 1);
    return (
      startUtc: startLocalAsUtc.subtract(utcOffset),
      endUtc: endLocalAsUtc.subtract(utcOffset),
    );
  }
  final local = localInMonth.isUtc ? localInMonth.toLocal() : localInMonth;
  return (
    startUtc: DateTime(local.year, local.month, 1).toUtc(),
    endUtc: DateTime(local.year, local.month + 1, 1).toUtc(),
  );
}

/// 某个时间点（通常是 UTC 的 occurred_at / now）所在的本地账期键 `YYYY-MM`。
///
/// 未传 [utcOffset] 时按设备本地时区换算。
String monthKeyLocal(DateTime instant, {Duration? utcOffset}) {
  final local = utcOffset == null
      ? instant.toLocal()
      : instant.toUtc().add(utcOffset);
  return formatMonthKey(local.year, local.month);
}

/// 解析账本时间戳为 UTC 时间点。
///
/// 支持 `...Z`、带 `+08:00` 偏移的 ISO 字符串以及 SQLite 常见的不带偏移
/// 本地时间字符串 `YYYY-MM-DD HH:MM:SS`（按设备本地时区解释）。
DateTime? parseLedgerTimestamp(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  return DateTime.tryParse(text)?.toUtc();
}

/// 时间点是否落在 UTC 左闭右开区间 [startUtc, endUtc) 内（按毫秒比较）。
bool isInUtcRange(
  DateTime instant,
  ({DateTime startUtc, DateTime endUtc}) range,
) {
  final ms = instant.toUtc().millisecondsSinceEpoch;
  return ms >= range.startUtc.millisecondsSinceEpoch &&
      ms < range.endUtc.millisecondsSinceEpoch;
}

/// 时间点是否落在 [localInMonth] 所在的本地账期（可选固定偏移）。
bool isInLocalMonth(
  DateTime instant,
  DateTime localInMonth, {
  Duration? utcOffset,
}) => isInUtcRange(
  instant,
  monthRangeUtc(localInMonth, utcOffset: utcOffset),
);

// ---------------------------------------------------------------------------
// 金额：一律先规范为整数分再比较/相加，输出时再转回元（保持现有 double 字段兼容）。
// ---------------------------------------------------------------------------

/// 元 → 整数分（四舍五入到分）。`0.1 + 0.2` → 30。
int toCents(num amount) {
  if (!amount.isFinite) throw ArgumentError('金额必须是有限数值');
  return (amount * 100).round();
}

/// 整数分 → 元。
double fromCents(int cents) => cents / 100;

/// 把金额规范到分（例如 0.1 + 0.2 → 0.3），用于写入/显示。
double normalizeAmount(num amount) => fromCents(toCents(amount));

/// 按分求和多笔金额，返回整数分。
int sumCents(Iterable<num> amounts) {
  var total = 0;
  for (final a in amounts) {
    total += toCents(a);
  }
  return total;
}

/// 汇总 [localInMonth] 本地账期内「已确认的支出」：返回按分类的整数分，
/// 并以 `'总预算'` 键保存当月总支出（与 AppState.currentMonthExpenseByCategory 兼容）。
///
/// - 待确认（pending）、收入（income）不计入；
/// - 负金额（退款冲减）原样计入对应分类与总额；
/// - 区间左闭右开：[月初 00:00 本地, 下月初 00:00 本地)。
Map<String, int> monthlyExpenseCentsByCategory(
  Iterable<Map<String, dynamic>> transactions,
  DateTime localInMonth, {
  Duration? utcOffset,
}) {
  final range = monthRangeUtc(localInMonth, utcOffset: utcOffset);
  final map = <String, int>{'总预算': 0};
  for (final tx in transactions) {
    if (tx['confirm_status'] != 'confirmed' || tx['type'] != 'expense') {
      continue;
    }
    final occurred = parseLedgerTimestamp(tx['occurred_at']);
    if (occurred == null || !isInUtcRange(occurred, range)) continue;
    final rawAmount = tx['amount'];
    final cents = rawAmount is num && rawAmount.isFinite ? toCents(rawAmount) : 0;
    final cat = (tx['category'] ?? '其他').toString();
    map['总预算'] = map['总预算']! + cents;
    map[cat] = (map[cat] ?? 0) + cents;
  }
  return map;
}
