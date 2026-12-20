// 课表时间纯函数：节次作息表、单双周/停课过滤、上课中/下一节判定。
// 不依赖 Flutter；所有判定都显式接收当前时间/当日分钟数，便于固定时钟单测。

/// 每节课默认时长（分钟）。作息表只给每节开始时间，结束时间 = 开始 + 该时长。
const int kPeriodDurationMinutes = 45;

/// 每节课参考开始时间（第 1~12 节）。AppState.kPeriodStartTimes 复用此表。
const Map<int, String> kPeriodStartTimes = {
  1: '08:00',
  2: '08:55',
  3: '10:00',
  4: '10:55',
  5: '14:00',
  6: '14:55',
  7: '16:00',
  8: '16:55',
  9: '19:00',
  10: '19:55',
  11: '20:50',
  12: '21:40',
};

/// 每节课参考结束时间（开始时间 + 45 分钟）。
/// 连堂课（如 start_period=1、end_period=2）时间为 08:00–09:40。
const Map<int, String> kPeriodEndTimes = {
  1: '08:45',
  2: '09:40',
  3: '10:45',
  4: '11:40',
  5: '14:45',
  6: '15:40',
  7: '16:45',
  8: '17:40',
  9: '19:45',
  10: '20:40',
  11: '21:35',
  12: '22:25',
};

/// 可配置的作息表（不同学校/夏冬令时可整体替换；缺项不虚构时间）。
class PeriodTimetable {
  final Map<int, String> startTimes;
  final Map<int, String> endTimes;
  final int periodDurationMinutes;

  const PeriodTimetable({
    this.startTimes = kPeriodStartTimes,
    this.endTimes = kPeriodEndTimes,
    this.periodDurationMinutes = kPeriodDurationMinutes,
  });

  /// 起始节开始时间（分钟数）；作息表缺该节返回 null。
  int? startMinute(int period) => parseClockMinutes(startTimes[period]);

  /// 结束节结束时间（分钟数）：优先查结束表，其次开始时间 + 每节时长。
  int? endMinute(int period) {
    final explicit = parseClockMinutes(endTimes[period]);
    if (explicit != null) return explicit;
    final start = startMinute(period);
    return start == null ? null : start + periodDurationMinutes;
  }
}

const PeriodTimetable kDefaultTimetable = PeriodTimetable();

/// 解析 `HH:MM` 为自 00:00 起的分钟数；非法返回 null。
int? parseClockMinutes(Object? raw) {
  if (raw == null) return null;
  final m = RegExp(r'^\s*(\d{1,2}):(\d{2})\s*$').firstMatch(raw.toString());
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final min = int.parse(m.group(2)!);
  if (h > 23 || min > 59) return null;
  return h * 60 + min;
}

/// 解析节次/周次整数（兼容 num 与数字字符串）。
int? parsePeriod(Object? raw) {
  if (raw == null) return null;
  if (raw is num) return raw.toInt();
  return int.tryParse(raw.toString().trim());
}

/// 默认作息表下第 [period] 节的开始分钟数；缺作息返回 null（不默认 08:00）。
int? periodStartMinutes(int period) => kDefaultTimetable.startMinute(period);

/// 默认作息表下第 [period] 节的结束分钟数；缺作息返回 null。
int? periodEndMinutes(int period) => kDefaultTimetable.endMinute(period);

/// 课程在某个时刻的相位。
enum CourseTiming {
  /// 尚未开始。
  upcoming,

  /// 正在上课（含连堂课中间课间）。
  ongoing,

  /// 已结束。
  finished,

  /// 作息表缺少该节次，无法判定时间（只能展示节次）。
  unknown,
}

/// 一门课在当天的节次时间槽：起始节开始 ~ 结束节结束，左闭右开。
class CourseSlot {
  final int startPeriod;
  final int endPeriod;
  final int? startMinute;
  final int? endMinute;

  const CourseSlot({
    required this.startPeriod,
    required this.endPeriod,
    this.startMinute,
    this.endMinute,
  });

  bool get hasTime =>
      startMinute != null && endMinute != null && endMinute! > startMinute!;

  factory CourseSlot.fromCourse(
    Map<String, dynamic> course, {
    PeriodTimetable timetable = kDefaultTimetable,
  }) {
    final sp = parsePeriod(course['start_period']) ?? 1;
    var ep = parsePeriod(course['end_period']) ?? sp;
    if (ep < sp) ep = sp;
    final start = timetable.startMinute(sp);
    int? end;
    if (start != null) {
      end = timetable.endMinute(ep);
      // 结束节不在作息表：按已知起始节 + 每节时长推算，不虚构墙钟时间。
      end ??= start + timetable.periodDurationMinutes * (ep - sp + 1);
      if (end <= start) end = start + timetable.periodDurationMinutes;
    }
    return CourseSlot(
      startPeriod: sp,
      endPeriod: ep,
      startMinute: start,
      endMinute: end,
    );
  }

  /// 在当日第 [minuteOfDay] 分钟时的相位（区间左闭右开：结束时刻即切换）。
  CourseTiming statusAt(int minuteOfDay) {
    if (!hasTime) return CourseTiming.unknown;
    if (minuteOfDay < startMinute!) return CourseTiming.upcoming;
    if (minuteOfDay < endMinute!) return CourseTiming.ongoing;
    return CourseTiming.finished;
  }
}

/// 自 00:00 起的当日分钟数（按设备本地时间）。
int minuteOfDay(DateTime now) => now.hour * 60 + now.minute;

/// 本地自然日键 `YYYY-MM-DD`。
String localDateKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 学期第几周（[termStartDate] 为第一周周一；开始前按第 1 周）。
/// 用 UTC 日历日相减，避免本地夏令时导致 `inDays` 偏差。
int weekNumberFor(DateTime now, String termStartDate) {
  final start = DateTime.tryParse(termStartDate.trim());
  if (start == null) return 1;
  final todayUtc = DateTime.utc(now.year, now.month, now.day);
  final startUtc = DateTime.utc(start.year, start.month, start.day);
  final diffDays = todayUtc.difference(startUtc).inDays;
  if (diffDays < 0) return 1;
  return diffDays ~/ 7 + 1;
}

/// 当天是否命中 [holidays] 中的日期键（法定节假日/校历停课日）。
bool isHoliday(DateTime now, Set<String> holidays) =>
    holidays.contains(localDateKey(now));

bool _containsWeek(Object? raw, int week) {
  if (raw == null) return false;
  if (raw is List) {
    return raw.any((e) => int.tryParse(e.toString().trim()) == week);
  }
  if (raw is String) {
    return raw
        .split(RegExp(r'[,，\s]+'))
        .any((e) => int.tryParse(e.trim()) == week);
  }
  return raw is num && raw.toInt() == week;
}

/// 课程在第 [week] 周是否开课：周次范围、单双周、停课/停用字段兼容。
bool isCourseActiveInWeek(Map<String, dynamic> course, int week) {
  // 停用/停课字段兼容（当前服务端 courses 表不存这些列，旧缓存或后续校历扩展可能带）。
  final active = course['is_active'];
  if (active == false || active == 0 || active == '0' || active == 'false') {
    return false;
  }
  if (course['is_paused'] == true ||
      course['paused'] == true ||
      course['suspended'] == true ||
      course['is_suspended'] == true) {
    return false;
  }
  final status = (course['status'] ?? '').toString().trim().toLowerCase();
  if (const {
    'paused',
    'suspended',
    'cancelled',
    'canceled',
    'inactive',
    'stopped',
  }.contains(status)) {
    return false;
  }
  for (final key in const [
    'suspended_weeks',
    'off_weeks',
    'skip_weeks',
    'cancelled_weeks',
  ]) {
    if (_containsWeek(course[key], week)) return false;
  }
  final sw = parsePeriod(course['start_week']) ?? 1;
  final ew = parsePeriod(course['end_week']) ?? 20;
  if (week < sw || week > ew) return false;
  final parity = (course['parity'] ?? 'all').toString().trim().toLowerCase();
  if (parity == 'odd' && week.isEven) return false;
  if (parity == 'even' && week.isOdd) return false;
  return true;
}

/// [now] 当天实际开课的课程列表（已过滤节假日、星期、周次、单双周、停课），
/// 按起始节升序。
List<Map<String, dynamic>> coursesForDay({
  required DateTime now,
  required List<Map<String, dynamic>> courses,
  required String termStartDate,
  Set<String> holidays = const <String>{},
}) {
  if (holidays.contains(localDateKey(now))) return <Map<String, dynamic>>[];
  final week = weekNumberFor(now, termStartDate);
  final weekday = now.weekday; // 1=Mon..7=Sun
  final list = courses.where((c) {
    final deleted = c['deleted_at'];
    if (deleted != null && deleted.toString().trim().isNotEmpty) return false;
    if (parsePeriod(c['weekday']) != weekday) return false;
    return isCourseActiveInWeek(c, week);
  }).toList();
  list.sort((a, b) {
    final pa = parsePeriod(a['start_period']) ?? 0;
    final pb = parsePeriod(b['start_period']) ?? 0;
    if (pa != pb) return pa.compareTo(pb);
    final ea = parsePeriod(a['end_period']) ?? pa;
    final eb = parsePeriod(b['end_period']) ?? pb;
    return ea.compareTo(eb);
  });
  return list;
}

/// 上课中的课程：开始节开始 <= 当前 < 结束节结束（连堂课中间不切换）。
Map<String, dynamic>? ongoingCourseAt(
  List<Map<String, dynamic>> courses,
  int minuteOfDay, {
  PeriodTimetable timetable = kDefaultTimetable,
}) {
  for (final c in courses) {
    final slot = CourseSlot.fromCourse(c, timetable: timetable);
    if (slot.statusAt(minuteOfDay) == CourseTiming.ongoing) return c;
  }
  return null;
}

/// 下一节（含正在上的那一节）：按节次顺序返回第一门尚未结束的课。
///
/// - 仍然在上课中 → 返回当前这门（直到结束节结束时刻才切换）；
/// - 已结束的跳过，返回后面的课；全部结束返回 null；
/// - 作息表缺该节课时间 → 无法判定已结束，返回该课程以展示节次信息，
///   不虚构 08:00 等时间。
Map<String, dynamic>? nextCourseAt(
  List<Map<String, dynamic>> courses,
  int minuteOfDay, {
  PeriodTimetable timetable = kDefaultTimetable,
}) {
  final sorted = List<Map<String, dynamic>>.of(courses);
  sorted.sort((a, b) {
    final pa = parsePeriod(a['start_period']) ?? 0;
    final pb = parsePeriod(b['start_period']) ?? 0;
    if (pa != pb) return pa.compareTo(pb);
    final ea = parsePeriod(a['end_period']) ?? pa;
    final eb = parsePeriod(b['end_period']) ?? pb;
    return ea.compareTo(eb);
  });
  for (final c in sorted) {
    final status = CourseSlot.fromCourse(c, timetable: timetable)
        .statusAt(minuteOfDay);
    if (status == CourseTiming.ongoing ||
        status == CourseTiming.upcoming ||
        status == CourseTiming.unknown) {
      return c;
    }
  }
  return null;
}
