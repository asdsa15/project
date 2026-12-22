/// LifeOS v1.6 服药打卡依从性 + 余药续方提醒 —— 纯逻辑（无 IO，时间由调用方传入）。
///
/// 与 `server/src/lib/medication-insights.ts` 同口径：
/// - 日期一律是北京时间（Asia/Shanghai, UTC+8）的日历日 `YYYY-MM-DD`；服药时段 `HH:mm`
///   是北京时间的墙上时间。
/// - 服药时段解析：逗号 / 中文逗号 / 顿号 / 分号 / 空白分隔；接受 `H:mm` 与 `HH:mm`
///   （半角或全角冒号），统一规范成 `HH:mm`；非法片段直接丢弃；去重后升序。
/// - 依从率：窗口为「截至 today（含）的最近 N 天」，应服 = 每日有效时段数 × 窗口内
///   「不早于创建日期（北京时间）」的天数；已服只统计落在计划时段内且未软删的打卡记录
///   （另外兼容旧版 medications.taken_slots_json / last_taken_date 标记，见 [effectiveTaken]）。
/// - streak：从 today 往前连续「当天所有应服时段都已打卡」的天数。today 尚未完成时
///   不打断连续记录，从昨天开始回溯（给今天还没到的时段留余地）。
/// - 余药：剩余天数 = stock_qty / (每日时段数 × dose_per_take)；
///   stock_qty 为空/非法 → unknown；stock_qty ≤ 0 → empty；无法估算 → unknown；
///   remaining_days ≤ refill_remind_days → low；否则 ok。
///   refill_remind=0 只表示「不提醒」（alert=false），不改变 status。
/// - 所有非法输入都安全兜底，不抛异常。
///
/// 与 TS 版的唯一差异：`diffDays` 非法输入返回 `null`（TS 为 NaN）；浮点舍入使用
/// Dart 的 `round()`（半数远离零），与 JS `Math.round` 仅在恰好 .5 的负值上有别。
library;

import 'dart:convert';
import 'dart:math' as math;

const int kBeijingOffsetMinutes = 8 * 60;
const List<int> kAdherenceWindows = <int>[7, 30];
const double kDefaultDosePerTake = 1;
const int kDefaultRefillRemindDays = 7;
const int kMaxRefillRemindDays = 365;
const double kMaxAddQty = 10000;
const double kMaxStockQty = 100000;
const int kMaxWindowDays = 3660;
const String kMedicationTimezone = 'Asia/Shanghai';

final RegExp _scheduleSplit = RegExp(r'[\s,，、;；]+');
final RegExp _slotRe = RegExp(r'^(\d{1,2})[:：](\d{2})$');
final RegExp _dayRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _takenAtRe = RegExp(
  r'^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2}(\.\d{1,9})?)?(Z|[+-]\d{2}:?\d{2})?$',
);

// ───────────────────────── 基础工具 ─────────────────────────

String _pad2(int n) => n < 10 ? '0$n' : '$n';

double _round(double value, int digits) {
  final factor = math.pow(10, digits).toDouble();
  return (value * factor).round() / factor;
}

String _fmtUtcDay(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${_pad2(d.month)}-${_pad2(d.day)}';

/// 宽松地把 number / 数字字符串转成有限数字，其余返回 null。
double? toFiniteNumber(dynamic value) {
  if (value is num) return value.isFinite ? value.toDouble() : null;
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final n = double.tryParse(trimmed);
    return n != null && n.isFinite ? n : null;
  }
  return null;
}

/// 严格校验 `YYYY-MM-DD` 且必须是真实存在的日历日。
bool isValidDay(String? value) {
  if (value == null) return false;
  final m = _dayRe.firstMatch(value);
  if (m == null) return false;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return false;
  final dt = DateTime.utc(y, mo, d);
  return dt.year == y && dt.month == mo && dt.day == d;
}

DateTime _dayUtc(String day) {
  final m = _dayRe.firstMatch(day)!;
  return DateTime.utc(int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
}

/// 返回某时刻对应的北京时间日期与当日分钟数（0..1439）。
({String date, int minutes}) beijingClock([DateTime? now]) {
  final base = (now ?? DateTime.now()).toUtc();
  final shifted = base.add(const Duration(minutes: kBeijingOffsetMinutes));
  return (date: _fmtUtcDay(shifted), minutes: shifted.hour * 60 + shifted.minute);
}

/// 北京时间「今天」。
String beijingToday([DateTime? now]) => beijingClock(now).date;

/// 日期平移（仅接受合法日期，否则返回空串）。
String shiftDay(String day, num delta) {
  if (!isValidDay(day) || delta.isNaN || delta.isInfinite) return '';
  final d = _dayUtc(day).add(Duration(days: delta.truncate()));
  return _fmtUtcDay(d);
}

/// a - b 的天数差（a、b 均为合法 YYYY-MM-DD；非法返回 null）。
int? diffDays(String a, String b) {
  if (!isValidDay(a) || !isValidDay(b)) return null;
  return _dayUtc(a).difference(_dayUtc(b)).inDays;
}

/// 规范单个服药时段：接受 `H:mm` / `HH:mm`（半角或全角冒号），返回 `HH:mm` 或 null。
String? normalizeSlot(dynamic value) {
  if (value is! String) return null;
  final m = _slotRe.firstMatch(value.trim());
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final min = int.parse(m.group(2)!);
  if (h < 0 || h > 23 || min < 0 || min > 59) return null;
  return '${_pad2(h)}:${_pad2(min)}';
}

/// 时段 → 当日分钟数；非法返回 null。
int? slotMinutes(String slot) {
  final s = normalizeSlot(slot);
  if (s == null) return null;
  return int.parse(s.substring(0, 2)) * 60 + int.parse(s.substring(3, 5));
}

/// 解析 schedule_time：逗号/中文逗号/顿号/分号/空白分隔，HH:mm 校验，去重升序。
List<String> parseSchedule(dynamic raw) {
  if (raw is! String) return const <String>[];
  final set = <String>{};
  for (final token in raw.split(_scheduleSplit)) {
    if (token.isEmpty) continue;
    final slot = normalizeSlot(token);
    if (slot != null) set.add(slot);
  }
  final list = set.toList()..sort();
  return list;
}

/// 表单校验用：列出 schedule_time 里无法识别的时间片段（空列表表示全部合法）。
List<String> invalidScheduleTokens(String raw) {
  final bad = <String>[];
  for (final token in raw.split(_scheduleSplit)) {
    if (token.isNotEmpty && normalizeSlot(token) == null) bad.add(token);
  }
  return bad;
}

// ───────────────────────── 字段清洗 ─────────────────────────

bool _truthy(dynamic v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is String) return v.isNotEmpty;
  if (v is num) return v != 0;
  return true;
}

bool _isDeleted(Map<dynamic, dynamic> row) => _truthy(row['deleted_at']);

bool isMedicationActive(Map<dynamic, dynamic> med) {
  final v = med['is_active'];
  if (v == null) return true; // 缺省按在服处理（表默认 1）
  if (v is bool) return v;
  return toFiniteNumber(v) == 1;
}

double sanitizeDosePerTake(dynamic value) {
  final n = toFiniteNumber(value);
  return (n != null && n > 0) ? n : kDefaultDosePerTake;
}

/// 当前余量：非法/缺失返回 null（未知）；负数保留（状态按 empty 兜底）。
double? sanitizeStockQty(dynamic value) {
  final n = toFiniteNumber(value);
  return n == null ? null : _round(n, 3);
}

String sanitizeStockUnit(dynamic value) {
  if (value is! String) return '';
  final t = value.trim();
  return t.length <= 24 ? t : t.substring(0, 24);
}

int sanitizeRemindDays(dynamic value) {
  final n = toFiniteNumber(value);
  if (n == null) return kDefaultRefillRemindDays;
  return math.min(kMaxRefillRemindDays, math.max(0, n.floor()));
}

bool reminderEnabled(dynamic value) {
  if (value == null) return true; // 默认 1
  if (value is bool) return value;
  final n = toFiniteNumber(value);
  return n == null ? true : n != 0;
}

/// created_at（ISO 时间）对应的北京日期；缺失/非法返回 null。
String? createdDayOf(Map<dynamic, dynamic> med) {
  final raw = med['created_at'];
  if (raw is! String || raw.trim().isEmpty) return null;
  final dt = DateTime.tryParse(raw.trim());
  if (dt == null) return null;
  return _fmtUtcDay(dt.toUtc().add(const Duration(minutes: kBeijingOffsetMinutes)));
}

// ───────────────────────── 旧版打卡字段兼容 ─────────────────────────

Map<String, String> _parseLegacySlots(Map<dynamic, dynamic> med) {
  dynamic obj = med['taken_slots_json'];
  if (obj is String) {
    if (obj.trim().isEmpty) return <String, String>{};
    try {
      obj = jsonDecode(obj);
    } catch (_) {
      return <String, String>{};
    }
  }
  if (obj is! Map) return <String, String>{};
  final out = <String, String>{};
  obj.forEach((key, val) {
    final slot = normalizeSlot(key);
    if (slot != null && val is String && isValidDay(val)) out[slot] = val;
  });
  return out;
}

/// 旧版 medications 的打卡标记（family_hub 页面 / 离线降级沿用）：
/// - taken_slots_json: `{ "08:00": "2026-12-20", ... }`，每个时段只记最近一次打卡日期；
/// - last_taken_date: 当天所有时段都完成时的日期。
Map<String, String> legacyTakenMap(Map<dynamic, dynamic> med, [List<String>? schedule]) {
  final out = <String, String>{};
  final sched = schedule ?? parseSchedule(med['schedule_time']);
  if (sched.isEmpty) return out;
  final schedSet = sched.toSet();
  _parseLegacySlots(med).forEach((slot, date) {
    if (schedSet.contains(slot)) out[slot] = date;
  });
  final last = med['last_taken_date'];
  if (last is String && isValidDay(last)) {
    for (final slot in sched) {
      out.putIfAbsent(slot, () => last);
    }
  }
  return out;
}

/// 某药的有效打卡索引，key = `taken_date|slot`；旧版标记优先级低于 medication_logs。
Map<String, TakenMark> effectiveTaken(
  Map<dynamic, dynamic> med,
  List<Map<String, dynamic>>? logs,
) {
  final out = <String, TakenMark>{};
  final schedule = parseSchedule(med['schedule_time']);
  final sched = schedule.toSet();
  if (sched.isEmpty) return out;
  legacyTakenMap(med, schedule).forEach((slot, date) {
    out['$date|$slot'] = TakenMark(takenAt: '${date}T$slot:00+08:00', source: 'legacy');
  });
  final medId = med['id'] == null ? '' : med['id'].toString();
  for (final log in logs ?? const <Map<String, dynamic>>[]) {
    if (log['deleted_at'] != null && _truthy(log['deleted_at'])) continue;
    final slot = normalizeSlot(log['slot']);
    final date = log['taken_date'];
    if (slot == null || !sched.contains(slot) || date is! String || !isValidDay(date)) {
      continue;
    }
    final logMed = log['medication_id'] == null ? '' : log['medication_id'].toString();
    if (medId.isNotEmpty && logMed.isNotEmpty && logMed != medId) continue;
    final at = log['taken_at'];
    out['$date|$slot'] = TakenMark(
      takenAt: (at is String && at.trim().isNotEmpty) ? at : null,
      source: 'log',
    );
  }
  return out;
}

// ───────────────────────── 当日状态 ─────────────────────────

/// 某日应服时段：仅未删除、在服（is_active=1）、且不早于创建日期的药。
List<String> dueSlotsFor(Map<dynamic, dynamic> med, String date) {
  if (!isValidDay(date)) return const <String>[];
  if (_isDeleted(med)) return const <String>[];
  if (!isMedicationActive(med)) return const <String>[];
  final created = createdDayOf(med);
  if (created != null && date.compareTo(created) < 0) return const <String>[];
  return parseSchedule(med['schedule_time']);
}

/// 某日各时段状态。
/// - date < today → 未打卡即 missed；date > today → pending。
/// - date == today → 只有「参考日 today 等于真实今天 actualToday」才按 nowMinutes 判断：
///   时段早于当前分钟 → missed，否则 pending；参考日早于真实今天 → missed；晚于 → pending。
List<SlotInsight> doseSlotsForDay(
  Map<dynamic, dynamic> med,
  Map<String, TakenMark> taken,
  String date,
  String today, {
  int nowMinutes = 0,
  String? actualToday,
}) {
  final due = dueSlotsFor(med, date);
  if (due.isEmpty) return const <SlotInsight>[];
  final minutes = math.min(24 * 60, math.max(0, nowMinutes));
  final real = (actualToday != null && isValidDay(actualToday)) ? actualToday : today;
  final out = <SlotInsight>[];
  for (final slot in due) {
    final mark = taken['$date|$slot'];
    if (mark != null) {
      out.add(SlotInsight(slot: slot, status: 'taken', takenAt: mark.takenAt, source: mark.source));
      continue;
    }
    String status;
    if (date.compareTo(today) < 0) {
      status = 'missed';
    } else if (date.compareTo(today) > 0) {
      status = 'pending';
    } else if (today.compareTo(real) < 0) {
      status = 'missed';
    } else if (today.compareTo(real) > 0) {
      status = 'pending';
    } else {
      final mins = slotMinutes(slot);
      status = (mins != null && mins < minutes) ? 'missed' : 'pending';
    }
    out.add(SlotInsight(slot: slot, status: status));
  }
  return out;
}

/// 汇总当日各时段计数。
({int due, int taken, int pending, int missed}) countSlots(List<SlotInsight> slots) {
  var taken = 0;
  var pending = 0;
  var missed = 0;
  for (final s in slots) {
    if (s.status == 'taken') {
      taken += 1;
    } else if (s.status == 'pending') {
      pending += 1;
    } else {
      missed += 1;
    }
  }
  return (due: slots.length, taken: taken, pending: pending, missed: missed);
}

String overallDayStatus(int due, int taken, int missed) {
  if (due <= 0) return 'none';
  if (taken >= due) return 'done';
  if (taken > 0) return 'partial';
  if (missed > 0) return 'missed';
  return 'pending';
}

/// 最近 N 天依从率（窗口含 today，共 N 天）。
/// 应服 = 每日时段数 × 窗口内不早于创建日期的天数；软删/停用的药 expected=0，rate=null。
AdherenceWindow adherenceForRange(
  Map<dynamic, dynamic> med,
  Map<String, TakenMark> taken,
  String today,
  int days,
) {
  final requested = math.min(kMaxWindowDays, days);
  final empty = AdherenceWindow(days: requested, expected: 0, taken: 0, rate: null);
  if (!isValidDay(today) || requested <= 0) return empty;
  if (_isDeleted(med) || !isMedicationActive(med)) return empty;
  final schedule = parseSchedule(med['schedule_time']);
  if (schedule.isEmpty) return empty;
  final created = createdDayOf(med);
  final start = shiftDay(today, -(requested - 1));
  if (start.isEmpty) return empty;
  var expected = 0;
  var takenCount = 0;
  for (var i = 0; i < requested; i += 1) {
    final date = shiftDay(start, i);
    if (date.isEmpty) continue;
    if (created != null && date.compareTo(created) < 0) continue;
    expected += schedule.length;
    for (final slot in schedule) {
      if (taken.containsKey('$date|$slot')) takenCount += 1;
    }
  }
  return AdherenceWindow(
    days: requested,
    expected: expected,
    taken: takenCount,
    rate: expected > 0 ? _round(takenCount / expected, 4) : null,
  );
}

/// 连续打卡天数：见文件头口径。
int streakFor(Map<dynamic, dynamic> med, Map<String, TakenMark> taken, String today) {
  if (!isValidDay(today)) return 0;
  if (_isDeleted(med) || !isMedicationActive(med)) return 0;
  final schedule = parseSchedule(med['schedule_time']);
  if (schedule.isEmpty) return 0;
  final created = createdDayOf(med);
  bool completed(String date) {
    if (!isValidDay(date)) return false;
    if (created != null && date.compareTo(created) < 0) return false;
    for (final slot in schedule) {
      if (!taken.containsKey('$date|$slot')) return false;
    }
    return true;
  }

  var cursor = today;
  if (!completed(cursor)) cursor = shiftDay(cursor, -1);
  var streak = 0;
  while (streak < kMaxWindowDays) {
    if (!isValidDay(cursor)) break;
    if (created != null && cursor.compareTo(created) < 0) break;
    if (!completed(cursor)) break;
    streak += 1;
    cursor = shiftDay(cursor, -1);
  }
  return streak;
}

// ───────────────────────── 余药 / 续方 ─────────────────────────

StockInsight stockInsightFor(Map<dynamic, dynamic> med) {
  final schedule = parseSchedule(med['schedule_time']);
  final dosePerTake = sanitizeDosePerTake(med['dose_per_take']);
  final stockQty = sanitizeStockQty(med['stock_qty']);
  final remindDays = sanitizeRemindDays(med['refill_remind_days']);
  final remind = reminderEnabled(med['refill_remind']);
  final stockUnit = sanitizeStockUnit(med['stock_unit']);
  final dailyUsage = schedule.isNotEmpty ? _round(schedule.length * dosePerTake, 6) : null;
  double? remainingDays;
  String status;
  if (stockQty == null) {
    status = 'unknown';
  } else if (stockQty <= 0) {
    status = 'empty';
    remainingDays = 0;
  } else if (dailyUsage == null || dailyUsage <= 0) {
    status = 'unknown';
  } else {
    remainingDays = stockQty / dailyUsage;
    status = remainingDays <= remindDays ? 'low' : 'ok';
  }
  return StockInsight(
    status: status,
    stockQty: stockQty,
    stockUnit: stockUnit,
    dosePerTake: dosePerTake,
    dailyUsage: dailyUsage,
    remainingDays: remainingDays == null ? null : _round(remainingDays, 1),
    refillRemindDays: remindDays,
    refillRemind: remind,
    alert: remind && (status == 'low' || status == 'empty'),
  );
}

/// 续方补充数量的校验结果：[ok] 为 true 时 [addQty] 是规范化后的补充量（3 位小数），
/// 否则 [code] 为 `invalid_add_qty` / `add_qty_too_large`。
class AddQtyResult {
  final bool ok;
  final double addQty;
  final String? code;

  const AddQtyResult.ok(double value)
      : ok = true,
        addQty = value,
        code = null;
  const AddQtyResult.fail(String this.code)
      : ok = false,
        addQty = 0;
}

/// 补充后的余量计算：成功时 [stockQty] 为四舍五入到 3 位小数的结果；
/// 失败时 [code] 为 `stock_limit`（超过 [kMaxStockQty]）。
class NextStockResult {
  final bool ok;
  final double stockQty;
  final String? code;

  const NextStockResult.ok(double value)
      : ok = true,
        stockQty = value,
        code = null;
  const NextStockResult.fail(String this.code)
      : ok = false,
        stockQty = 0;
}

/// 校验续方补充数量：缺省为 1，必须是正数，最多 3 位小数，上限 [kMaxAddQty]。
AddQtyResult parseAddQty(dynamic value) {
  if (value == null) return const AddQtyResult.ok(1);
  if (value is! num || !value.isFinite || value <= 0) {
    return const AddQtyResult.fail('invalid_add_qty');
  }
  final v = value.toDouble();
  if (v > kMaxAddQty) return const AddQtyResult.fail('add_qty_too_large');
  final rounded = _round(v, 3);
  if (rounded <= 0) return const AddQtyResult.fail('invalid_add_qty');
  return AddQtyResult.ok(rounded);
}

/// 计算补充后的余量：空/负数按 0 起算，结果不得超过 [kMaxStockQty]。
NextStockResult nextStockQty(dynamic current, double addQty) {
  final base = sanitizeStockQty(current);
  final safeBase = (base == null || base < 0) ? 0.0 : base;
  final add = (addQty.isFinite && addQty > 0) ? addQty : 0.0;
  final next = _round(safeBase + add, 3);
  if (!next.isFinite || next > kMaxStockQty) return const NextStockResult.fail('stock_limit');
  return NextStockResult.ok(next);
}

/// 校验打卡时间 at：缺省用当前时间；无时区后缀按北京时间（+08:00）解释；非法返回 null。
/// 返回 UTC ISO 字符串（形如 `2026-12-20T00:05:00.000Z`）。
String? normalizeTakenAt(dynamic value, [DateTime? now]) {
  if (value == null || value == '') {
    return (now ?? DateTime.now()).toUtc().toIso8601String();
  }
  if (value is! String) return null;
  final s = value.trim();
  final m = _takenAtRe.firstMatch(s);
  if (m == null) return null;
  final day = m.group(1)!;
  if (!isValidDay(day)) return null;
  // DateTime.tryParse 会把 25:00 / 08:60 这类越界时间静默进位，必须显式校验。
  final hm = m.group(2)!.split(':');
  if (int.parse(hm[0]) > 23 || int.parse(hm[1]) > 59) return null;
  final secRaw = m.group(3);
  if (secRaw != null && int.parse(secRaw.substring(1, 3)) > 59) return null;
  var zone = m.group(5) ?? '';
  if (zone.isEmpty) zone = '+08:00'; // 无时区后缀一律按北京时间解释，避免受设备本地时区影响
  if (zone.length == 5) zone = '${zone.substring(0, 3)}:${zone.substring(3)}';
  var sec = m.group(3) ?? ':00';
  sec = sec.replaceFirstMapped(RegExp(r'\.(\d{6})\d+$'), (mm) => '.${mm.group(1)}');
  final iso = '${day}T${m.group(2)}$sec$zone';
  final dt = DateTime.tryParse(iso);
  if (dt == null) return null;
  return dt.toUtc().toIso8601String();
}

/// 离线/降级模式下切换某时段打卡后，旧版 medications 字段的新值。
/// 返回 `{'taken_slots_json': ..., 'last_taken_date': ...}`，与旧版 family_hub 写入格式一致。
Map<String, String> legacyToggleFields(
  Map<dynamic, dynamic> med, {
  required String slot,
  required String date,
  required bool taken,
}) {
  final schedule = parseSchedule(med['schedule_time']);
  final norm = normalizeSlot(slot);
  final legacy = legacyTakenMap(med, schedule);
  final obj = <String, String>{};
  for (final s in schedule) {
    obj[s] = legacy[s] ?? '';
  }
  final day = isValidDay(date) ? date : '';
  if (norm != null && day.isNotEmpty && schedule.contains(norm)) {
    if (taken) {
      obj[norm] = day;
    } else if (obj[norm] == day) {
      obj[norm] = '';
    }
  }
  String lastTakenDate = '';
  if (schedule.isNotEmpty) {
    String? sameDay;
    var complete = true;
    for (final s in schedule) {
      final d = obj[s] ?? '';
      if (d.isEmpty) {
        complete = false;
        break;
      }
      if (sameDay == null) {
        sameDay = d;
      } else if (sameDay != d) {
        complete = false;
        break;
      }
    }
    if (complete && sameDay != null) lastTakenDate = sameDay;
  }
  return <String, String>{
    'taken_slots_json': jsonEncode(obj),
    'last_taken_date': lastTakenDate,
  };
}

/// 在本地缓存的 medications 列表里按 id 找原始行。
Map<String, dynamic>? findRawMedication(List<Map<String, dynamic>> meds, String id) {
  for (final row in meds) {
    if (row['id']?.toString() == id) return row;
  }
  return null;
}

// ───────────────────────── 数据模型 ─────────────────────────

Map<String, dynamic> _asMap(dynamic v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    v.forEach((k, val) => out[k.toString()] = val);
    return out;
  }
  return <String, dynamic>{};
}

List<dynamic> _asList(dynamic v) => v is List ? v : const <dynamic>[];

List<String> _asStringList(dynamic v) {
  if (v is! List) return const <String>[];
  final out = <String>[];
  for (final e in v) {
    final s = normalizeSlot(e);
    if (s != null) out.add(s);
  }
  return out;
}

int _asInt(dynamic v, int fallback) {
  final n = toFiniteNumber(v);
  return n == null ? fallback : n.toInt();
}

bool _asBool(dynamic v) {
  if (v is bool) return v;
  final n = toFiniteNumber(v);
  return n != null && n != 0;
}

class TakenMark {
  final String? takenAt;
  final String source; // log | legacy
  const TakenMark({this.takenAt, required this.source});
}

class SlotInsight {
  final String slot;
  final String status; // taken | pending | missed
  final String? takenAt;
  final String? source; // log | legacy | null

  const SlotInsight({required this.slot, required this.status, this.takenAt, this.source});

  factory SlotInsight.fromJson(Map<String, dynamic> j) => SlotInsight(
    slot: normalizeSlot(j['slot']) ?? (j['slot'] ?? '').toString(),
    status: (j['status'] ?? 'pending').toString(),
    takenAt: j['taken_at']?.toString(),
    source: j['source']?.toString(),
  );

  bool get isTaken => status == 'taken';
  bool get isMissed => status == 'missed';
  bool get isPending => status == 'pending';
}

class TodayInsight {
  final String date;
  final List<SlotInsight> slots;
  final int due;
  final int taken;
  final int pending;
  final int missed;
  final String status; // done | partial | pending | missed | none

  const TodayInsight({
    required this.date,
    required this.slots,
    required this.due,
    required this.taken,
    required this.pending,
    required this.missed,
    required this.status,
  });

  factory TodayInsight.fromJson(Map<String, dynamic> j) => TodayInsight(
    date: (j['date'] ?? '').toString(),
    slots: _asList(j['slots']).map((e) => SlotInsight.fromJson(_asMap(e))).toList(),
    due: _asInt(j['due'], 0),
    taken: _asInt(j['taken'], 0),
    pending: _asInt(j['pending'], 0),
    missed: _asInt(j['missed'], 0),
    status: (j['status'] ?? 'none').toString(),
  );

  /// 今日完成度 0..1（无应服时段时为 null）。
  double? get completionRate => due > 0 ? taken / due : null;
}

class AdherenceWindow {
  final int days;
  final int expected;
  final int taken;

  /// 0..1，保留 4 位小数；expected=0 时为 null（不适用/未在服）。
  final double? rate;

  const AdherenceWindow({required this.days, required this.expected, required this.taken, required this.rate});

  factory AdherenceWindow.fromJson(Map<String, dynamic> j) => AdherenceWindow(
    days: _asInt(j['days'], 0),
    expected: _asInt(j['expected'], 0),
    taken: _asInt(j['taken'], 0),
    rate: toFiniteNumber(j['rate']),
  );

  /// 百分比文案（一位小数）；无应服次数时为「—」。
  String get percentText => rate == null ? '—' : '${(rate! * 100).toStringAsFixed(1)}%';
}

class AdherenceAggregate {
  final int expected;
  final int taken;
  final double? rate;

  const AdherenceAggregate({required this.expected, required this.taken, required this.rate});

  factory AdherenceAggregate.fromJson(Map<String, dynamic> j) => AdherenceAggregate(
    expected: _asInt(j['expected'], 0),
    taken: _asInt(j['taken'], 0),
    rate: toFiniteNumber(j['rate']),
  );

  String get percentText => rate == null ? '—' : '${(rate! * 100).toStringAsFixed(1)}%';
}

class StockInsight {
  final String status; // ok | low | empty | unknown
  final double? stockQty;
  final String stockUnit;
  final double dosePerTake;

  /// 每日估算消耗量；服药时段为空/非法时为 null。
  final double? dailyUsage;

  /// 估算剩余天数（1 位小数）；无法估算为 null。
  final double? remainingDays;
  final int refillRemindDays;
  final bool refillRemind;

  /// 是否应该展示续药提醒（开关打开且 low/empty）。
  final bool alert;

  const StockInsight({
    required this.status,
    required this.stockQty,
    required this.stockUnit,
    required this.dosePerTake,
    required this.dailyUsage,
    required this.remainingDays,
    required this.refillRemindDays,
    required this.refillRemind,
    required this.alert,
  });

  factory StockInsight.fromJson(Map<String, dynamic> j) => StockInsight(
    status: (j['status'] ?? 'unknown').toString(),
    stockQty: toFiniteNumber(j['stock_qty']),
    stockUnit: (j['stock_unit'] ?? '').toString(),
    dosePerTake: toFiniteNumber(j['dose_per_take']) ?? kDefaultDosePerTake,
    dailyUsage: toFiniteNumber(j['daily_usage']),
    remainingDays: toFiniteNumber(j['remaining_days']),
    refillRemindDays: _asInt(j['refill_remind_days'], kDefaultRefillRemindDays),
    refillRemind: j.containsKey('refill_remind') ? _asBool(j['refill_remind']) : true,
    alert: j['alert'] == true,
  );

  bool get isOk => status == 'ok';
  bool get isLow => status == 'low';
  bool get isEmpty => status == 'empty';
  bool get isUnknown => status == 'unknown';
}

class MedicationInsight {
  final String id;
  final String personName;
  final String medName;
  final String dosage;
  final String scheduleTime;
  final List<String> schedule;
  final int isActive;
  final double? stockQty;
  final String stockUnit;
  final double dosePerTake;
  final int refillRemindDays;
  final int refillRemind;
  final TodayInsight today;
  final AdherenceWindow adherence7d;
  final AdherenceWindow adherence30d;
  final int streak;
  final StockInsight stock;

  const MedicationInsight({
    required this.id,
    required this.personName,
    required this.medName,
    required this.dosage,
    required this.scheduleTime,
    required this.schedule,
    required this.isActive,
    required this.stockQty,
    required this.stockUnit,
    required this.dosePerTake,
    required this.refillRemindDays,
    required this.refillRemind,
    required this.today,
    required this.adherence7d,
    required this.adherence30d,
    required this.streak,
    required this.stock,
  });

  factory MedicationInsight.fromJson(Map<String, dynamic> j) {
    final adherence = _asMap(j['adherence']);
    return MedicationInsight(
      id: (j['id'] ?? '').toString(),
      personName: (j['person_name'] ?? '').toString(),
      medName: (j['med_name'] ?? '').toString(),
      dosage: (j['dosage'] ?? '').toString(),
      scheduleTime: (j['schedule_time'] ?? '').toString(),
      schedule: _asStringList(j['schedule']),
      isActive: _asInt(j['is_active'], 1),
      stockQty: toFiniteNumber(j['stock_qty']),
      stockUnit: (j['stock_unit'] ?? '').toString(),
      dosePerTake: toFiniteNumber(j['dose_per_take']) ?? kDefaultDosePerTake,
      refillRemindDays: _asInt(j['refill_remind_days'], kDefaultRefillRemindDays),
      refillRemind: _asInt(j['refill_remind'], 1),
      today: TodayInsight.fromJson(_asMap(j['today'])),
      adherence7d: AdherenceWindow.fromJson(_asMap(adherence['7d'])),
      adherence30d: AdherenceWindow.fromJson(_asMap(adherence['30d'])),
      streak: _asInt(j['streak'], 0),
      stock: j['stock'] == null ? stockInsightFor(j) : StockInsight.fromJson(_asMap(j['stock'])),
    );
  }
}

class MedicationSummary {
  final int medications;
  final int dueToday;
  final int takenToday;
  final int pendingToday;
  final int missedToday;
  final int completedToday;
  final double? completionRate;
  final AdherenceAggregate adherence7d;
  final AdherenceAggregate adherence30d;
  final int needsRefill;
  final int low;
  final int empty;
  final int unknown;
  final int ok;
  final int streakMax;
  final bool allDoneToday;

  const MedicationSummary({
    required this.medications,
    required this.dueToday,
    required this.takenToday,
    required this.pendingToday,
    required this.missedToday,
    required this.completedToday,
    required this.completionRate,
    required this.adherence7d,
    required this.adherence30d,
    required this.needsRefill,
    required this.low,
    required this.empty,
    required this.unknown,
    required this.ok,
    required this.streakMax,
    required this.allDoneToday,
  });

  factory MedicationSummary.fromJson(Map<String, dynamic> j) => MedicationSummary(
    medications: _asInt(j['medications'], 0),
    dueToday: _asInt(j['due_today'], 0),
    takenToday: _asInt(j['taken_today'], 0),
    pendingToday: _asInt(j['pending_today'], 0),
    missedToday: _asInt(j['missed_today'], 0),
    completedToday: _asInt(j['completed_today'], 0),
    completionRate: toFiniteNumber(j['completion_rate']),
    adherence7d: AdherenceAggregate.fromJson(_asMap(j['adherence_7d'])),
    adherence30d: AdherenceAggregate.fromJson(_asMap(j['adherence_30d'])),
    needsRefill: _asInt(j['needs_refill'], 0),
    low: _asInt(j['low'], 0),
    empty: _asInt(j['empty'], 0),
    unknown: _asInt(j['unknown'], 0),
    ok: _asInt(j['ok'], 0),
    streakMax: _asInt(j['streak_max'], 0),
    allDoneToday: j['all_done_today'] == true,
  );

  /// 今日完成度百分比文案（一位小数）；无应服时段时为「—」。
  String get completionPercentText =>
      completionRate == null ? '—' : '${(completionRate! * 100).toStringAsFixed(1)}%';
}

class MedicationInsightsPayload {
  final String today;
  final String timezone;
  final List<MedicationInsight> medications;
  final MedicationSummary summary;

  /// 服务端真实「今天」（北京时间）；离线计算时等于 [today]。
  final String? actualToday;
  final int? nowMinutes;

  const MedicationInsightsPayload({
    required this.today,
    required this.timezone,
    required this.medications,
    required this.summary,
    this.actualToday,
    this.nowMinutes,
  });

  factory MedicationInsightsPayload.fromJson(Map<String, dynamic> j) => MedicationInsightsPayload(
    today: (j['today'] ?? beijingToday()).toString(),
    timezone: (j['timezone'] ?? kMedicationTimezone).toString(),
    medications: _asList(j['medications']).map((e) => MedicationInsight.fromJson(_asMap(e))).toList(),
    summary: MedicationSummary.fromJson(_asMap(j['summary'])),
    actualToday: j['actual_today']?.toString(),
    nowMinutes: toFiniteNumber(j['now_minutes'])?.toInt(),
  );
}

// ───────────────────────── 汇总 ─────────────────────────

MedicationInsight medicationInsight(
  Map<dynamic, dynamic> med, {
  List<Map<String, dynamic>>? logs,
  String? today,
  int nowMinutes = 0,
  String? actualToday,
}) {
  final refToday = (today != null && isValidDay(today)) ? today : beijingToday();
  final realToday = (actualToday != null && isValidDay(actualToday)) ? actualToday : refToday;
  final m = _asMap(med);
  final parsed = parseSchedule(m['schedule_time']);
  final taken = effectiveTaken(m, logs);
  final slots = doseSlotsForDay(m, taken, refToday, refToday, nowMinutes: nowMinutes, actualToday: realToday);
  final counts = countSlots(slots);
  final stock = stockInsightFor(m);
  return MedicationInsight(
    id: ((m['id'] ?? '') as Object).toString(),
    personName: m['person_name'] is String ? m['person_name'] as String : '',
    medName: m['med_name'] is String ? m['med_name'] as String : '',
    dosage: m['dosage'] is String ? m['dosage'] as String : '',
    scheduleTime: m['schedule_time'] is String ? m['schedule_time'] as String : '',
    schedule: parsed,
    isActive: isMedicationActive(m) ? 1 : 0,
    stockQty: stock.stockQty,
    stockUnit: stock.stockUnit,
    dosePerTake: stock.dosePerTake,
    refillRemindDays: stock.refillRemindDays,
    refillRemind: stock.refillRemind ? 1 : 0,
    today: TodayInsight(
      date: refToday,
      slots: slots,
      due: counts.due,
      taken: counts.taken,
      pending: counts.pending,
      missed: counts.missed,
      status: overallDayStatus(counts.due, counts.taken, counts.missed),
    ),
    adherence7d: adherenceForRange(m, taken, refToday, 7),
    adherence30d: adherenceForRange(m, taken, refToday, 30),
    streak: streakFor(m, taken, refToday),
    stock: stock,
  );
}

AdherenceAggregate _aggregateAdherence(List<MedicationInsight> list, bool use7d) {
  var expected = 0;
  var taken = 0;
  for (final m in list) {
    final w = use7d ? m.adherence7d : m.adherence30d;
    expected += w.expected;
    taken += w.taken;
  }
  return AdherenceAggregate(
    expected: expected,
    taken: taken,
    rate: expected > 0 ? _round(taken / expected, 4) : null,
  );
}

/// 仅统计未删除且在服的药（is_active=1、deleted_at 为空），保持传入顺序。
/// logs 可以是全部成员的日志，会按 medication_id 过滤。
MedicationInsightsPayload buildMedicationInsights(
  List<Map<String, dynamic>>? meds,
  List<Map<String, dynamic>>? logs, {
  String? today,
  int nowMinutes = 0,
  String? actualToday,
}) {
  final refToday = (today != null && isValidDay(today)) ? today : beijingToday();
  final list = <MedicationInsight>[];
  for (final med in meds ?? const <Map<String, dynamic>>[]) {
    if (_isDeleted(med)) continue;
    if (!isMedicationActive(med)) continue;
    list.add(medicationInsight(med, logs: logs, today: refToday, nowMinutes: nowMinutes, actualToday: actualToday));
  }
  var due = 0;
  var taken = 0;
  var pending = 0;
  var missed = 0;
  var completed = 0;
  var streakMax = 0;
  var low = 0;
  var empty = 0;
  var unknown = 0;
  var ok = 0;
  var needsRefill = 0;
  for (final m in list) {
    due += m.today.due;
    taken += m.today.taken;
    pending += m.today.pending;
    missed += m.today.missed;
    if (m.today.status == 'done') completed += 1;
    if (m.streak > streakMax) streakMax = m.streak;
    if (m.stock.isOk) {
      ok += 1;
    } else if (m.stock.isLow) {
      low += 1;
    } else if (m.stock.isEmpty) {
      empty += 1;
    } else {
      unknown += 1;
    }
    if (m.stock.alert) needsRefill += 1;
  }
  final rate7 = _aggregateAdherence(list, true);
  final rate30 = _aggregateAdherence(list, false);
  return MedicationInsightsPayload(
    today: refToday,
    timezone: kMedicationTimezone,
    medications: list,
    summary: MedicationSummary(
      medications: list.length,
      dueToday: due,
      takenToday: taken,
      pendingToday: pending,
      missedToday: missed,
      completedToday: completed,
      completionRate: due > 0 ? _round(taken / due, 4) : null,
      adherence7d: rate7,
      adherence30d: rate30,
      needsRefill: needsRefill,
      low: low,
      empty: empty,
      unknown: unknown,
      ok: ok,
      streakMax: streakMax,
      allDoneToday: list.isNotEmpty && due > 0 && taken >= due,
    ),
  );
}

/// 工具：给 medication_logs 行按打卡索引时用；把 `taken` 索引转成某日某时段的打卡标记。
TakenMark? takenMarkFor(Map<String, TakenMark> taken, String date, String slot) {
  final norm = normalizeSlot(slot);
  if (norm == null) return null;
  return taken['$date|$norm'];
}
