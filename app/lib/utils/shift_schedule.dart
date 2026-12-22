// 班次排班纯逻辑（LifeOS v1.7 §7.2 / 契约 §4.7）。
//
// 只展开查看区间内的班次，不生成持久记录。全部为纯 Dart（不 import Flutter），
// 可直接单测：
// - 模板：start_date 起，每 cycle_days 天命中一次；时间按分钟计算；
//   end <= start 自动视为跨日（结束时间落到次日），班次归属**起始日**；
// - 例外按 (template_id, date) 命中：cancel 取消该日；override 替换时段；
//   swap 保留（或可选替换）时段并附备注；
// - 区间边界：from..to 含首尾；includeCarryIn=true 时额外带上前一天开始、
//   延续到区间内的跨日班次；月历 / 周视图按「覆盖到当天」在两天都显示跨日班次。

/// 预设色板（hex 字符串）。渲染层可自行转 Color。
const List<String> kShiftColorPresets = <String>[
  '#2563EB', // 蓝
  '#0891B2', // 青
  '#16A34A', // 绿
  '#D97706', // 琥珀
  '#DC2626', // 红
  '#DB2777', // 粉
  '#7C3AED', // 紫
  '#475569', // 石墨
];

const List<String> kShiftWeekdayLabels = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

/// DateTime.weekday（1=周一 .. 7=周日）→ 中文标签。
String shiftWeekdayLabel(int weekday) =>
    kShiftWeekdayLabels[((weekday - 1) % 7 + 7) % 7];

String formatShiftYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 解析 YYYY-MM-DD（允许 M/D 不补零），校验真实日期，非法返回 null。
DateTime? parseShiftYmd(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

/// 解析 HH:mm（也接受 H:mm），返回 0..1439 的分钟数；非法返回 null。
int? parseShiftHm(Object? raw) {
  final s = (raw ?? '').toString().trim();
  final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(s);
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final mi = int.parse(m.group(2)!);
  if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;
  return h * 60 + mi;
}

/// 分钟数 → HH:mm（自动按 24h 取模，如 1440 → 00:00）。
String formatShiftHm(int minutes) {
  final m = ((minutes % 1440) + 1440) % 1440;
  return '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}

/// 解析 hex 颜色为 ARGB 整数；支持 `#RRGGBB` / `RRGGBB` / `#AARRGGBB` / `AARRGGBB`。
/// 非法或空返回 null。
int? parseShiftColorValue(String? raw) {
  var s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  if (s.startsWith('#')) s = s.substring(1);
  if (!RegExp(r'^[0-9a-fA-F]{6}$|^[0-9a-fA-F]{8}$').hasMatch(s)) return null;
  final value = int.parse(s, radix: 16);
  return s.length == 6 ? (0xFF000000 | value) : value;
}

/// 归一化 hex 颜色字符串（大写、带 #）；非法返回 null。
String? normalizeShiftColor(String? raw) {
  final v = parseShiftColorValue(raw);
  if (v == null) return null;
  return '#${v.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}';
}

bool _flag(Object? v, {required bool fallback}) {
  if (v == null) return fallback;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  if (s.isEmpty) return fallback;
  return !(s == '0' || s == 'false' || s == 'no' || s == 'off');
}

/// 班次模板（由服务端行派生；字段名按契约 §一）。
class ShiftTemplate {
  const ShiftTemplate({
    required this.raw,
    required this.id,
    required this.ownerId,
    required this.name,
    required this.startTime,
    required this.endTime,
    required this.startMinutes,
    required this.endMinutes,
    required this.cycleDays,
    required this.startDate,
    required this.color,
    required this.notes,
    required this.isActive,
  });

  final Map<String, dynamic> raw;
  final String id;
  final String ownerId;
  final String name;

  /// 归一化 HH:mm。
  final String startTime;
  final String endTime;

  /// 0..1439 的分钟数。
  final int startMinutes;
  final int endMinutes;

  /// 重复周期天数（1..31；非法值回退 7）。
  final int cycleDays;

  /// 归一化起始日 YYYY-MM-DD；非法为 null（永不命中）。
  final String? startDate;
  final String color;
  final String notes;
  final bool isActive;

  /// 是否跨日：end <= start 自动判定（结束时间落到次日）。
  bool get crossDay => endMinutes <= startMinutes;

  /// 时长（分钟）；跨日已加一天。
  int get durationMinutes => crossDay
      ? (endMinutes + 1440 - startMinutes)
      : (endMinutes - startMinutes);

  /// 展示用时段：`22:00 – 次日 06:00` / `09:00 – 17:00`。
  String get timeLabel =>
      crossDay ? '$startTime – 次日 $endTime' : '$startTime – $endTime';

  factory ShiftTemplate.fromRow(Map<String, dynamic> row) {
    final start = parseShiftHm(row['start_time']);
    final end = parseShiftHm(row['end_time']);
    final rawCycle = row['cycle_days'];
    var cycle = rawCycle is num
        ? rawCycle.toInt()
        : int.tryParse((rawCycle ?? '').toString().trim()) ?? 7;
    if (cycle < 1 || cycle > 31) cycle = 7;
    final parsedStart = parseShiftYmd(row['start_date']?.toString());
    final activeSource =
        row.containsKey('is_active') ? row['is_active'] : row['enabled'];
    return ShiftTemplate(
      raw: Map<String, dynamic>.from(row),
      id: (row['id'] ?? '').toString(),
      ownerId: (row['owner_id'] ?? '').toString(),
      name: (row['name'] ?? '').toString().trim(),
      startTime: formatShiftHm(start ?? 0),
      endTime: formatShiftHm(end ?? 0),
      startMinutes: start ?? 0,
      endMinutes: end ?? 0,
      cycleDays: cycle,
      startDate: parsedStart == null ? null : formatShiftYmd(parsedStart),
      color: normalizeShiftColor(row['color']?.toString()) ?? '',
      notes: (row['notes'] ?? '').toString(),
      isActive: _flag(activeSource, fallback: true),
    );
  }
}

/// 班次例外（由服务端行派生）。字段按契约：template_id, date, kind,
/// override_start, override_end, note；兼容 start_time / end_time 写法。
class ShiftException {
  const ShiftException({
    required this.raw,
    required this.id,
    required this.ownerId,
    required this.templateId,
    required this.date,
    required this.kind,
    required this.overrideStart,
    required this.overrideEnd,
    required this.note,
  });

  final Map<String, dynamic> raw;
  final String id;
  final String ownerId;
  final String templateId;

  /// 归一化 YYYY-MM-DD；非法为空串（永不命中）。
  final String date;

  /// cancel / override / swap。
  final String kind;

  /// 归一化 HH:mm；未提供为 null。
  final String? overrideStart;
  final String? overrideEnd;
  final String note;

  bool get isCancel => kind == 'cancel';
  bool get isSwap => kind == 'swap';
  bool get isOverride => kind == 'override';

  int? get overrideStartMinutes => parseShiftHm(overrideStart);
  int? get overrideEndMinutes => parseShiftHm(overrideEnd);

  /// override 与 swap 都可在两端时间都有效时替换本次时段。
  bool get hasOverrideTimes =>
      overrideStartMinutes != null && overrideEndMinutes != null;

  /// 中文标签。
  String get kindLabel {
    if (isCancel) return '取消';
    if (isSwap) return '换班';
    return '调整时间';
  }

  factory ShiftException.fromRow(Map<String, dynamic> row) {
    final rawKind = (row['kind'] ?? '').toString().trim().toLowerCase();
    final kind = rawKind == 'cancel'
        ? 'cancel'
        : (rawKind == 'swap' ? 'swap' : 'override');
    final parsedDate = parseShiftYmd(row['date']?.toString());
    final start =
        parseShiftHm(row['override_start'] ?? row['start_time']);
    final end = parseShiftHm(row['override_end'] ?? row['end_time']);
    return ShiftException(
      raw: Map<String, dynamic>.from(row),
      id: (row['id'] ?? '').toString(),
      ownerId: (row['owner_id'] ?? '').toString(),
      templateId: (row['template_id'] ?? '').toString(),
      date: parsedDate == null ? '' : formatShiftYmd(parsedDate),
      kind: kind,
      overrideStart: start == null ? null : formatShiftHm(start),
      overrideEnd: end == null ? null : formatShiftHm(end),
      note: (row['note'] ?? '').toString(),
    );
  }
}

/// 一次具体班次（已解析为起止时间，锚定在归属起始日）。
class ShiftOccurrence {
  const ShiftOccurrence({
    required this.templateId,
    required this.name,
    required this.date,
    required this.start,
    required this.end,
    required this.startTime,
    required this.endTime,
    required this.crossDay,
    required this.color,
    required this.note,
    this.exceptionId,
    this.exceptionKind,
    this.hasTimeOverride = false,
  });

  final String templateId;
  final String name;

  /// 归属起始日 YYYY-MM-DD。
  final String date;
  final DateTime start;
  final DateTime end;

  /// 实际生效的时刻（override / swap 替换后）HH:mm。
  final String startTime;
  final String endTime;
  final bool crossDay;
  final String color;
  final String note;

  /// 命中的例外 id；无例外为 null。
  final String? exceptionId;

  /// 命中的例外类型：null / override / swap（cancel 不会产生班次）。
  final String? exceptionKind;

  /// override 或带替代时段的 swap。
  final bool hasTimeOverride;

  bool get isOverride => exceptionKind == 'override';
  bool get isSwap => exceptionKind == 'swap';
  bool get isAdjusted => exceptionKind != null;

  int get durationMinutes => end.difference(start).inMinutes;

  /// 展示用时段：`22:00 – 次日 06:00`。
  String get timeLabel =>
      crossDay ? '$startTime – 次日 $endTime' : '$startTime – $endTime';

  /// 是否覆盖某个自然日（跨日班次在起始日与次日都为 true）。
  bool coversDay(DateTime day) {
    final ds = DateTime(day.year, day.month, day.day);
    final de = DateTime(day.year, day.month, day.day + 1);
    return start.isBefore(de) && end.isAfter(ds);
  }

  /// 某一时刻是否正在进行：start <= moment < end。
  bool coversMoment(DateTime moment) =>
      !start.isAfter(moment) && end.isAfter(moment);
}

int _compareOccurrences(ShiftOccurrence a, ShiftOccurrence b) {
  final c = a.start.compareTo(b.start);
  if (c != 0) return c;
  final e = a.end.compareTo(b.end);
  if (e != 0) return e;
  final n = a.name.compareTo(b.name);
  return n != 0 ? n : a.templateId.compareTo(b.templateId);
}

/// 展开 [from]..[to]（含首尾自然日）内命中的班次，按开始时间升序返回。
///
/// - 模板未到 start_date 不命中；`(date - start_date).days % cycle_days == 0` 命中；
/// - 已停用模板（is_active=0）跳过；
/// - 例外按 `(template_id, date)` 覆盖：cancel 跳过、override 替换时段、
///   swap 保留或替换时段并附 note；
/// - [includeCarryIn] 为 true 时，额外检查 `from` 前一天开始的班次，只保留
///   延续进 `from` 当天（end > from 00:00）的那些（跨日班次在区间边界可见）。
List<ShiftOccurrence> expandShifts({
  required List<Map<String, dynamic>> templates,
  required List<Map<String, dynamic>> exceptions,
  required DateTime from,
  required DateTime to,
  bool includeCarryIn = false,
}) {
  final fromDay = DateTime(from.year, from.month, from.day);
  final toDay = DateTime(to.year, to.month, to.day);
  if (toDay.isBefore(fromDay)) return <ShiftOccurrence>[];

  final parsedTemplates = templates
      .map(ShiftTemplate.fromRow)
      .where((t) => t.id.isNotEmpty && t.isActive && t.startDate != null)
      .toList(growable: false);

  final exByKey = <String, ShiftException>{};
  for (final raw in exceptions) {
    final ex = ShiftException.fromRow(raw);
    if (ex.templateId.isEmpty || ex.date.isEmpty) continue;
    exByKey['${ex.templateId}|${ex.date}'] = ex;
  }

  final startDay = includeCarryIn
      ? DateTime(fromDay.year, fromDay.month, fromDay.day - 1)
      : fromDay;
  final result = <ShiftOccurrence>[];

  for (var d = startDay;
      !d.isAfter(toDay);
      d = DateTime(d.year, d.month, d.day + 1)) {
    final dYmd = formatShiftYmd(d);
    final dUtc = DateTime.utc(d.year, d.month, d.day);
    for (final t in parsedTemplates) {
      final tStart = parseShiftYmd(t.startDate)!;
      final diffDays =
          dUtc.difference(DateTime.utc(tStart.year, tStart.month, tStart.day)).inDays;
      if (diffDays < 0) continue;
      if (diffDays % t.cycleDays != 0) continue;

      final ex = exByKey['${t.id}|$dYmd'];
      if (ex != null && ex.isCancel) continue;

      var startMin = t.startMinutes;
      var endMin = t.endMinutes;
      var timeOverride = false;
      if (ex != null && ex.hasOverrideTimes) {
        startMin = ex.overrideStartMinutes!;
        endMin = ex.overrideEndMinutes!;
        timeOverride = true;
      }
      final cross = endMin <= startMin;
      final start = DateTime(d.year, d.month, d.day, startMin ~/ 60, startMin % 60);
      final endDate = DateTime(d.year, d.month, d.day + (cross ? 1 : 0));
      final end = DateTime(
        endDate.year,
        endDate.month,
        endDate.day,
        endMin ~/ 60,
        endMin % 60,
      );
      final occ = ShiftOccurrence(
        templateId: t.id,
        name: t.name,
        date: dYmd,
        start: start,
        end: end,
        startTime: formatShiftHm(startMin),
        endTime: formatShiftHm(endMin),
        crossDay: cross,
        color: t.color,
        note: ex?.note ?? '',
        exceptionId: ex == null || ex.id.isEmpty ? null : ex.id,
        exceptionKind: ex?.kind,
        hasTimeOverride: timeOverride,
      );
      // includeCarryIn 时，前一天的班次只保留延续进 from 当天的。
      if (d.isBefore(fromDay) && !occ.end.isAfter(fromDay)) continue;
      result.add(occ);
    }
  }
  result.sort(_compareOccurrences);
  return result;
}

/// 覆盖到 [day] 当天的班次（含前一天开始、延续到当天的跨日班次），按开始时间排序。
List<ShiftOccurrence> shiftsOnDay(
  Iterable<ShiftOccurrence> occurrences,
  DateTime day,
) {
  final ds = DateTime(day.year, day.month, day.day);
  final de = DateTime(day.year, day.month, day.day + 1);
  final list = occurrences
      .where((o) => o.start.isBefore(de) && o.end.isAfter(ds))
      .toList();
  list.sort(_compareOccurrences);
  return list;
}

/// 今日班次卡数据。
class ShiftTodayInfo {
  const ShiftTodayInfo({
    required this.date,
    required this.todayShifts,
    required this.ongoing,
    required this.next,
  });

  final DateTime date;

  /// 今天覆盖到的班次（含昨日跨日延续到今天的），按开始时间升序。
  final List<ShiftOccurrence> todayShifts;

  /// 当前正在进行的班次（可能始于昨天）。
  final ShiftOccurrence? ongoing;

  /// 下一个将在未来开始的班次（now 之后最早开始，最多往后找 62 天）。
  final ShiftOccurrence? next;

  bool get isEmpty => todayShifts.isEmpty;
  bool get hasOngoing => ongoing != null;
  bool get hasNext => next != null;

  /// 进行中 / 下一班 / 今日无班：有进行中优先「进行中」，否则有今日班次
  /// 或未来下一班时为「下一班」，完全没有班次时为「今日无班」。
  String get statusLabel {
    if (ongoing != null) return '进行中';
    if (todayShifts.isNotEmpty || next != null) return '下一班';
    return '今日无班';
  }
}

/// 计算今日班次卡：今日班次、进行中、下一班。
ShiftTodayInfo buildShiftTodayInfo({
  required List<Map<String, dynamic>> templates,
  required List<Map<String, dynamic>> exceptions,
  required DateTime now,
}) {
  final today = DateTime(now.year, now.month, now.day);
  // 周期最大 31 天，往后看 62 天足以找到下一班。
  final horizon = DateTime(today.year, today.month, today.day + 62);
  final occs = expandShifts(
    templates: templates,
    exceptions: exceptions,
    from: today,
    to: horizon,
    includeCarryIn: true,
  );
  final todayShifts = shiftsOnDay(occs, today);
  ShiftOccurrence? ongoing;
  for (final o in todayShifts) {
    if (o.coversMoment(now)) {
      ongoing = o;
      break;
    }
  }
  ShiftOccurrence? next;
  for (final o in occs) {
    if (o.start.isAfter(now)) {
      next = o;
      break;
    }
  }
  return ShiftTodayInfo(
    date: today,
    todayShifts: List<ShiftOccurrence>.unmodifiable(todayShifts),
    ongoing: ongoing,
    next: next,
  );
}

/// 周视图的一天。
class ShiftWeekDay {
  const ShiftWeekDay({
    required this.date,
    required this.ymd,
    required this.isToday,
    required this.shifts,
  });

  final DateTime date;
  final String ymd;
  final bool isToday;
  final List<ShiftOccurrence> shifts;

  int get weekday => date.weekday;
  String get weekdayLabel => shiftWeekdayLabel(date.weekday);
  bool get isEmpty => shifts.isEmpty;
}

/// 生成包含 [anchor] 的周一到周日 7 天（周视图数据）。
List<ShiftWeekDay> buildShiftWeekDays({
  required DateTime anchor,
  required List<Map<String, dynamic>> templates,
  required List<Map<String, dynamic>> exceptions,
  DateTime? today,
}) {
  final a = DateTime(anchor.year, anchor.month, anchor.day);
  final monday = DateTime(a.year, a.month, a.day - (a.weekday - 1));
  final sunday = DateTime(monday.year, monday.month, monday.day + 6);
  final occs = expandShifts(
    templates: templates,
    exceptions: exceptions,
    from: monday,
    to: sunday,
    includeCarryIn: true,
  );
  final todayDay = today == null ? null : DateTime(today.year, today.month, today.day);
  return <ShiftWeekDay>[
    for (var i = 0; i < 7; i++)
      () {
        final d = DateTime(monday.year, monday.month, monday.day + i);
        return ShiftWeekDay(
          date: d,
          ymd: formatShiftYmd(d),
          isToday: todayDay != null && d == todayDay,
          shifts: List<ShiftOccurrence>.unmodifiable(
            shiftsOnDay(occs, d),
          ),
        );
      }(),
  ];
}

/// 月历格子（含前后月补齐日）。
class ShiftCalendarDay {
  const ShiftCalendarDay({
    required this.date,
    required this.ymd,
    required this.inMonth,
    required this.isToday,
    required this.shifts,
  });

  final DateTime date;
  final String ymd;

  /// 是否属于当前月（false 为前后月补齐格）。
  final bool inMonth;
  final bool isToday;
  final List<ShiftOccurrence> shifts;

  int get day => date.day;
  bool get isEmpty => shifts.isEmpty;
}

/// 生成 [year] 年 [month] 月的周一起始月历（5x7 或 6x7，共 35 / 42 格）。
/// 每格带当天班次摘要（跨日班次在起始日与次日都出现，按覆盖自然日判断）。
List<ShiftCalendarDay> buildShiftMonthGrid({
  required int year,
  required int month,
  required List<Map<String, dynamic>> templates,
  required List<Map<String, dynamic>> exceptions,
  DateTime? today,
}) {
  final first = DateTime(year, month, 1);
  final y = first.year;
  final m = first.month;
  final daysInMonth = DateTime(y, m + 1, 0).day;
  final leading = first.weekday - 1; // 周一 = 0
  final weeks = ((leading + daysInMonth) / 7).ceil();
  final total = weeks * 7;
  final gridStart = DateTime(y, m, 1 - leading);
  final gridEnd = DateTime(y, m, 1 - leading + total - 1);
  final occs = expandShifts(
    templates: templates,
    exceptions: exceptions,
    from: gridStart,
    to: gridEnd,
    includeCarryIn: true,
  );
  final todayDay = today == null ? null : DateTime(today.year, today.month, today.day);
  return <ShiftCalendarDay>[
    for (var i = 0; i < total; i++)
      () {
        final d = DateTime(gridStart.year, gridStart.month, gridStart.day + i);
        return ShiftCalendarDay(
          date: d,
          ymd: formatShiftYmd(d),
          inMonth: d.month == m && d.year == y,
          isToday: todayDay != null && d == todayDay,
          shifts: List<ShiftOccurrence>.unmodifiable(shiftsOnDay(occs, d)),
        );
      }(),
  ];
}

/// 某一天命中的例外列表（用于日详情里编辑/删除）。
List<Map<String, dynamic>> shiftExceptionsOnDay(
  List<Map<String, dynamic>> exceptions,
  DateTime day,
) {
  final ymd = formatShiftYmd(day);
  return exceptions
      .where((e) {
        final d = parseShiftYmd(e['date']?.toString());
        return d != null && formatShiftYmd(d) == ymd;
      })
      .toList(growable: false);
}
