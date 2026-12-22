// v1.7 本周视图纯函数（不依赖 Flutter / AppState，便于单测）。
//
// 生成指定周（按 weekStartsOn 周一起始或周日起始）的 7 天条目：
//   - 本人课程（courses.owner_id == 当前成员；兼容 weekday 1..7 / 字符串星期名；遵循周次/单双周/停课）
//   - 待办（todos 未完成且 due_date 落在该天）
//   - 作业（homework 按 due_date；有 due_time 时显示 HH:mm）
//   - 考试（exams.exam_date）
//   - 班次（shiftTemplates 按 cycle_days/start_date 展开 + shiftExceptions cancel/override/swap 覆盖；
//     跨日班次只归属起始日，时段用分钟表示）
//   - 家庭事件（events.event_date；repeat_yearly 每年重复）
//
// 班次最小内置展开规则（与 docs/v17/CONTRACT.md §4.7 对齐）：
//   - 模板有效条件：未删除、is_active != 0/false、start_date 可解析；
//   - 命中日期：days = (date - start_date) 的整天数；days >= 0 且 days % cycle_days == 0；
//     cycle_days 默认 7，非法值回退 7；
//   - 例外按 (template_id, date) 命中该模板当日班次：
//       cancel   → 当日不出现；
//       override → 用 override_start/override_end 替换时段（缺失则沿用模板时段）；
//       swap     → 备注 + 可选替代时段（有则替换时段，无则保留模板时段并显示备注）；
//     非计划日出现 override/swap 且带有效替代时段时，补一班（便于「临时加/换班」）；
//   - 是否跨日：时段替换后按 end <= start 判定；模板 cross_day=1 同样视为跨日；
//     跨日班次只挂在起始日，不会在次日重复出现。

import 'course_time.dart';

export 'course_time.dart' show localDateKey;

/// 一天的条目类型。
enum WeekItemType { course, shift, exam, homework, todo, event }

extension WeekItemTypeLabel on WeekItemType {
  String get label {
    switch (this) {
      case WeekItemType.course:
        return '课程';
      case WeekItemType.shift:
        return '班次';
      case WeekItemType.exam:
        return '考试';
      case WeekItemType.homework:
        return '作业';
      case WeekItemType.todo:
        return '待办';
      case WeekItemType.event:
        return '事件';
    }
  }

  /// 同日同时段的排序优先级：课程 → 班次 → 考试 → 作业 → 待办 → 事件。
  int get rank {
    switch (this) {
      case WeekItemType.course:
        return 0;
      case WeekItemType.shift:
        return 1;
      case WeekItemType.exam:
        return 2;
      case WeekItemType.homework:
        return 3;
      case WeekItemType.todo:
        return 4;
      case WeekItemType.event:
        return 5;
    }
  }
}

/// 周视图里的一个条目。
class WeekItem {
  final String id;
  final WeekItemType type;
  final String title;

  /// 时间标签：如 `08:00–09:40`、`22:00–次日06:00`、`23:59`；无时间时为空串。
  final String timeLabel;

  /// 副标题（地点、备注、状态等），可能为空串。
  final String subtitle;

  /// 用于当天排序的起始分钟（0..1439）；无时间条目为 [noTimeSortMinutes]。
  final int sortMinutes;

  /// 原始数据行（点击跳转/详情用，可为空 map）。
  final Map<String, dynamic> raw;

  static const int noTimeSortMinutes = 24 * 60;

  const WeekItem({
    required this.id,
    required this.type,
    required this.title,
    this.timeLabel = '',
    this.subtitle = '',
    this.sortMinutes = noTimeSortMinutes,
    this.raw = const <String, dynamic>{},
  });

  String get typeLabel => type.label;
  bool get hasTime => timeLabel.isNotEmpty && sortMinutes < noTimeSortMinutes;

  @override
  String toString() =>
      'WeekItem(${type.name}, $title, ${timeLabel.isEmpty ? '-' : timeLabel})';
}

/// 一天（日期 + 条目）。
class WeekDay {
  final DateTime date;
  final List<WeekItem> items;

  const WeekDay({required this.date, required this.items});

  bool get isEmpty => items.isEmpty;
  String get dateKey => localDateKey(date);

  @override
  String toString() => 'WeekDay($dateKey, ${items.length} items)';
}

/// 一整周的数据。
class WeekViewData {
  /// 本周第一天（00:00）。
  final DateTime weekStart;

  /// 实际生效的周起始日：1=周一 / 7=周日。
  final int weekStartsOn;

  /// 固定 7 天，从 [weekStart] 起连续自然日。
  final List<WeekDay> days;

  const WeekViewData({
    required this.weekStart,
    required this.weekStartsOn,
    required this.days,
  });

  DateTime get weekEnd => days.isEmpty ? weekStart : days.last.date;

  /// 七天中非空的天数。
  int get busyDayCount => days.where((d) => d.items.isNotEmpty).length;

  int get itemCount => days.fold(0, (sum, d) => sum + d.items.length);

  bool get isEmpty => itemCount == 0;

  @override
  String toString() =>
      'WeekViewData(${localDateKey(weekStart)}, startsOn: $weekStartsOn, items: $itemCount)';
}

// -----------------------------------------------------------------------------
// 日期 / 时间解析
// -----------------------------------------------------------------------------

/// 解析 `YYYY-MM-DD`（也接受 `YYYY/M/D`、`YYYY年M月D日`、带时间的 ISO 前缀、DateTime）。
/// 非法日期（如 2026-02-31）返回 null。返回本地 00:00 的 DateTime。
DateTime? parseDateOnly(Object? raw) {
  if (raw == null) return null;
  if (raw is DateTime) return DateTime(raw.year, raw.month, raw.day);
  final s = raw.toString().trim();
  if (s.isEmpty) return null;
  int y;
  int m;
  int d;
  final match = RegExp(r'^(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})').firstMatch(s);
  if (match != null) {
    y = int.parse(match.group(1)!);
    m = int.parse(match.group(2)!);
    d = int.parse(match.group(3)!);
  } else {
    final parsed = DateTime.tryParse(s);
    if (parsed == null) return null;
    final local = parsed.isUtc ? parsed.toLocal() : parsed;
    y = local.year;
    m = local.month;
    d = local.day;
  }
  final dt = DateTime(y, m, d);
  if (dt.year != y || dt.month != m || dt.day != d) return null;
  return dt;
}

/// 把 HH:mm 分钟数格式化为两位 `HH:mm`。
String formatClockMinutes(int minutes) {
  final m = minutes % (24 * 60);
  final h = (m ~/ 60).toString().padLeft(2, '0');
  final mm = (m % 60).toString().padLeft(2, '0');
  return '$h:$mm';
}

/// 解析星期：兼容 1..7（数字或字符串）、0=周日，以及英文/中文星期名。
int? parseWeekday(Object? raw) {
  if (raw == null) return null;
  if (raw is num) {
    final v = raw.toInt();
    if (v >= 1 && v <= 7) return v;
    if (v == 0) return 7;
    return null;
  }
  final s = raw.toString().trim().toLowerCase();
  if (s.isEmpty) return null;
  final n = int.tryParse(s);
  if (n != null) {
    if (n >= 1 && n <= 7) return n;
    if (n == 0) return 7;
    return null;
  }
  const names = <String, int>{
    'mon': 1, 'monday': 1, '周一': 1, '星期一': 1, '礼拜一': 1,
    'tue': 2, 'tues': 2, 'tuesday': 2, '周二': 2, '星期二': 2, '礼拜二': 2,
    'wed': 3, 'weds': 3, 'wednesday': 3, '周三': 3, '星期三': 3, '礼拜三': 3,
    'thu': 4, 'thur': 4, 'thurs': 4, 'thursday': 4, '周四': 4, '星期四': 4, '礼拜四': 4,
    'fri': 5, 'friday': 5, '周五': 5, '星期五': 5, '礼拜五': 5,
    'sat': 6, 'saturday': 6, '周六': 6, '星期六': 6, '礼拜六': 6,
    'sun': 7, 'sunday': 7, '周日': 7, '周天': 7, '星期日': 7, '星期天': 7, '礼拜日': 7, '礼拜天': 7,
  };
  return names[s];
}

/// 两个日期相差的整天数（按 UTC 日历日相减，避免夏令时/时区影响）。
int daysBetweenDates(DateTime from, DateTime to) {
  final a = DateTime.utc(from.year, from.month, from.day);
  final b = DateTime.utc(to.year, to.month, to.day);
  return b.difference(a).inDays;
}

/// 把 [weekStartsOn] 规范化为 1（周一）或 7（周日），其它值回退周一。
int normalizeWeekStartsOn(int? value) => value == DateTime.sunday ? 7 : 1;

/// [date] 所在周的第一天（00:00）。
DateTime weekStartFor(DateTime date, int weekStartsOn) {
  final startDay = normalizeWeekStartsOn(weekStartsOn);
  final day = DateTime(date.year, date.month, date.day);
  final diff = (day.weekday - startDay + 7) % 7;
  return DateTime(day.year, day.month, day.day - diff);
}

/// 周偏移：在 [weekStart] 基础上前后移动 [deltaWeeks] 周，返回新的周起始日 00:00。
DateTime shiftWeek(DateTime weekStart, int deltaWeeks) {
  return DateTime(weekStart.year, weekStart.month, weekStart.day + deltaWeeks * 7);
}

bool _truthy(Object? v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  return s.isNotEmpty &&
      s != '0' &&
      s != 'false' &&
      s != 'no' &&
      s != 'off' &&
      s != 'null';
}

bool _isDeleted(Map<String, dynamic> row) {
  final d = row['deleted_at'];
  return d != null && d.toString().trim().isNotEmpty;
}

String _str(Object? v) => (v ?? '').toString().trim();

// -----------------------------------------------------------------------------
// 班次展开
// -----------------------------------------------------------------------------

/// 展开后的一个班次（归属起始日）。
class ShiftOccurrence {
  final String templateId;
  final String title;

  /// 归属日（班次开始的那一天，00:00）。
  final DateTime date;

  /// 开始时刻（自 00:00 起的分钟数）。
  final int startMinutes;

  /// 结束时刻（自 00:00 起的分钟数；跨日时小于 [startMinutes]）。
  final int endMinutes;

  /// 是否跨日（结束落在次日）。
  final bool crossDay;

  /// 是否由例外（cancel 以外的 override/swap）产生/修改。
  final bool isException;

  /// 例外备注（swap 换班说明等）。
  final String note;

  final String? color;

  /// 产生该班次的例外 kind（cancel 不会出现在结果中）。
  final String? exceptionKind;

  const ShiftOccurrence({
    required this.templateId,
    required this.title,
    required this.date,
    required this.startMinutes,
    required this.endMinutes,
    required this.crossDay,
    this.isException = false,
    this.note = '',
    this.color,
    this.exceptionKind,
  });

  String get startText => formatClockMinutes(startMinutes);
  String get endText => formatClockMinutes(endMinutes);

  /// 展示用时间标签：跨日显示 `22:00–次日06:00`。
  String get timeLabel =>
      crossDay ? '$startText–次日$endText' : '$startText–$endText';

  /// 班次时长（分钟）；跨日按 24 小时折算。
  int get durationMinutes {
    if (crossDay || endMinutes <= startMinutes) {
      return (24 * 60 - startMinutes) + endMinutes;
    }
    return endMinutes - startMinutes;
  }

  /// 班次占用的绝对分钟区间 [开始, 结束)，以归属日 00:00 为 0；跨日时结束 > 1440。
  int get absoluteStart => startMinutes;
  int get absoluteEnd =>
      crossDay || endMinutes <= startMinutes ? 1440 + endMinutes : endMinutes;

  @override
  String toString() =>
      'ShiftOccurrence(${localDateKey(date)}, $title, $timeLabel)';
}

Map<String, dynamic>? _lastExceptionOn(
  List<Map<String, dynamic>> list,
  DateTime day,
) {
  Map<String, dynamic>? found;
  for (final ex in list) {
    final d = parseDateOnly(ex['date']);
    if (d != null && d == day) found = ex;
  }
  return found;
}

/// 展开指定日期 [date] 的班次（只包含归属起始日为该日的班次；跨日班次不在次日重复）。
List<ShiftOccurrence> expandShiftsForDate({
  required DateTime date,
  required List<Map<String, dynamic>> templates,
  List<Map<String, dynamic>> exceptions = const <Map<String, dynamic>>[],
}) {
  final day = DateTime(date.year, date.month, date.day);
  final result = <ShiftOccurrence>[];

  // 例外按 template_id 归组（跳过已删除/无 template_id 的脏数据）。
  final exceptionsByTemplate = <String, List<Map<String, dynamic>>>{};
  for (final ex in exceptions) {
    if (_isDeleted(ex)) continue;
    final tid = _str(ex['template_id']);
    if (tid.isEmpty) continue;
    exceptionsByTemplate.putIfAbsent(tid, () => <Map<String, dynamic>>[]).add(ex);
  }

  for (final tpl in templates) {
    if (_isDeleted(tpl)) continue;
    final active = tpl['is_active'];
    if (active != null && !_truthy(active)) continue;

    final tid = _str(tpl['id']);
    final title = _str(tpl['name']).isEmpty ? '班次' : _str(tpl['name']);
    final startDate = parseDateOnly(tpl['start_date']);
    final cycleRaw = parsePeriod(tpl['cycle_days']);
    final cycleDays = (cycleRaw == null || cycleRaw < 1) ? 7 : cycleRaw;
    final baseStart = parseClockMinutes(tpl['start_time']);
    final baseEnd = parseClockMinutes(tpl['end_time']);
    final baseCross = _truthy(tpl['cross_day']) ||
        (baseStart != null && baseEnd != null && baseEnd <= baseStart);
    final color = _str(tpl['color']).isEmpty ? null : _str(tpl['color']);

    List<Map<String, dynamic>>? exList;
    Map<String, dynamic>? ex;
    if (tid.isNotEmpty) {
      exList = exceptionsByTemplate[tid];
      if (exList != null) ex = _lastExceptionOn(exList, day);
    }

    bool scheduled = false;
    if (startDate != null) {
      final diff = daysBetweenDates(startDate, day);
      scheduled = diff >= 0 && diff % cycleDays == 0;
    }

    final kind = ex == null ? '' : (_str(ex['kind']).toLowerCase().isEmpty ? 'override' : _str(ex['kind']).toLowerCase());

    if (!scheduled) {
      // 非计划日：只有 override/swap 且带完整替代时段时才补一班；cancel 无效果。
      if (ex != null && kind != 'cancel') {
        final os = parseClockMinutes(ex['override_start']);
        final oe = parseClockMinutes(ex['override_end']);
        if (os != null && oe != null) {
          final cross = oe <= os;
          result.add(ShiftOccurrence(
            templateId: tid,
            title: title,
            date: day,
            startMinutes: os,
            endMinutes: oe,
            crossDay: cross,
            isException: true,
            note: _str(ex['note']),
            color: color,
            exceptionKind: kind,
          ));
        }
      }
      continue;
    }

    // 计划日。
    var start = baseStart;
    var end = baseEnd;
    var cross = baseCross;
    var isException = false;
    var note = '';
    String? exceptionKind;

    if (ex != null) {
      if (kind == 'cancel') continue;
      isException = true;
      exceptionKind = kind;
      note = _str(ex['note']);
      final os = parseClockMinutes(ex['override_start']);
      final oe = parseClockMinutes(ex['override_end']);
      if (os != null) start = os;
      if (oe != null) end = oe;
      if (os != null || oe != null) {
        // 时段被例外替换：是否跨日按替换后的起止判定。
        cross = start != null && end != null && end <= start;
      }
    }

    // 模板缺少合法起止时刻（脏数据）时无法展示，跳过该班次。
    if (start == null || end == null) continue;
    if (end <= start) cross = true;

    result.add(ShiftOccurrence(
      templateId: tid,
      title: title,
      date: day,
      startMinutes: start,
      endMinutes: end,
      crossDay: cross,
      isException: isException,
      note: note,
      color: color,
      exceptionKind: exceptionKind,
    ));
  }

  result.sort((a, b) {
    final c = a.startMinutes.compareTo(b.startMinutes);
    if (c != 0) return c;
    return a.title.compareTo(b.title);
  });
  return result;
}

/// 展开 [start]..[endInclusive] 区间内每天的班次（按归属日起始日归并）。
List<ShiftOccurrence> expandShiftsInRange({
  required DateTime start,
  required DateTime endInclusive,
  required List<Map<String, dynamic>> templates,
  List<Map<String, dynamic>> exceptions = const <Map<String, dynamic>>[],
}) {
  final out = <ShiftOccurrence>[];
  final first = DateTime(start.year, start.month, start.day);
  final last = DateTime(endInclusive.year, endInclusive.month, endInclusive.day);
  final total = daysBetweenDates(first, last);
  for (var i = 0; i <= total; i++) {
    final day = DateTime(first.year, first.month, first.day + i);
    out.addAll(expandShiftsForDate(
      date: day,
      templates: templates,
      exceptions: exceptions,
    ));
  }
  return out;
}

// -----------------------------------------------------------------------------
// 一周视图构建
// -----------------------------------------------------------------------------

/// 构建 [anchor] 所在周的 7 天视图。
///
/// [memberId] 为空时**不展示任何课程**（身份未确认时不回退到全部课程）。
/// [termStartDate] 用于课程周次/单双周判定（与 `course_time.dart` 一致）。
WeekViewData buildWeekView({
  required DateTime anchor,
  int weekStartsOn = 1,
  String? memberId,
  List<Map<String, dynamic>> courses = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> todos = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> homework = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> exams = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> events = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> shiftTemplates = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> shiftExceptions = const <Map<String, dynamic>>[],
  String termStartDate = '2026-09-07',
}) {
  final startsOn = normalizeWeekStartsOn(weekStartsOn);
  final start = weekStartFor(anchor, startsOn);
  final me = _str(memberId);

  // 课程 id → 名称（作业副标题用，含所有课程即可）。
  final courseNames = <String, String>{};
  for (final c in courses) {
    final id = _str(c['id']);
    if (id.isNotEmpty) {
      courseNames[id] = _str(c['name']).isEmpty ? '课程' : _str(c['name']);
    }
  }

  // 预先按日期键归组（仅带日期字段的条目）。
  final todosByDate = <String, List<WeekItem>>{};
  for (final t in todos) {
    if (_isDeleted(t)) continue;
    if (_truthy(t['is_completed']) || _truthy(t['done']) || _truthy(t['completed'])) {
      continue;
    }
    final status = _str(t['status']).toLowerCase();
    if (status == 'done' || status == 'completed' || status == 'cancelled') continue;
    final due = parseDateOnly(t['due_date']);
    if (due == null) continue;
    final dueMin = parseClockMinutes(t['due_time']);
    final title = _str(t['title']).isEmpty ? '待办' : _str(t['title']);
    todosByDate.putIfAbsent(localDateKey(due), () => <WeekItem>[]).add(
          WeekItem(
            id: 'todo-${_str(t['id'])}',
            type: WeekItemType.todo,
            title: title,
            timeLabel: dueMin == null ? '' : formatClockMinutes(dueMin),
            subtitle: _truthy(t['is_top_focus']) ? '重点待办' : '',
            sortMinutes: dueMin ?? WeekItem.noTimeSortMinutes,
            raw: t,
          ),
        );
  }

  final homeworkByDate = <String, List<WeekItem>>{};
  for (final h in homework) {
    if (_isDeleted(h)) continue;
    final due = parseDateOnly(h['due_date']);
    if (due == null) continue;
    final dueMin = parseClockMinutes(h['due_time']);
    final title = _str(h['title']).isEmpty ? '作业' : _str(h['title']);
    final courseName = courseNames[_str(h['course_id'])] ?? '';
    final status = _str(h['submit_status']).toLowerCase();
    final statusLabel = switch (status) {
      'submitted' => '已提交',
      'graded' => '已批改',
      _ => '',
    };
    final subtitleParts = <String>[
      if (courseName.isNotEmpty) courseName,
      if (statusLabel.isNotEmpty) statusLabel,
    ];
    homeworkByDate.putIfAbsent(localDateKey(due), () => <WeekItem>[]).add(
          WeekItem(
            id: 'homework-${_str(h['id'])}',
            type: WeekItemType.homework,
            title: title,
            timeLabel: dueMin == null ? '' : formatClockMinutes(dueMin),
            subtitle: subtitleParts.join(' · '),
            sortMinutes: dueMin ?? WeekItem.noTimeSortMinutes,
            raw: h,
          ),
        );
  }

  final examsByDate = <String, List<WeekItem>>{};
  for (final e in exams) {
    if (_isDeleted(e)) continue;
    final d = parseDateOnly(e['exam_date']);
    if (d == null) continue;
    final title = _str(e['name']).isEmpty ? '考试' : _str(e['name']);
    final timeRaw = e['start_time'] ?? e['exam_time'] ?? e['start_time_text'];
    final minutes = parseClockMinutes(timeRaw);
    examsByDate.putIfAbsent(localDateKey(d), () => <WeekItem>[]).add(
          WeekItem(
            id: 'exam-${_str(e['id'])}',
            type: WeekItemType.exam,
            title: title,
            timeLabel: minutes == null ? '' : formatClockMinutes(minutes),
            subtitle: _str(e['notes']),
            sortMinutes: minutes ?? WeekItem.noTimeSortMinutes,
            raw: e,
          ),
        );
  }

  final days = <WeekDay>[];
  for (var i = 0; i < 7; i++) {
    final day = DateTime(start.year, start.month, start.day + i);
    final key = localDateKey(day);
    final items = <WeekItem>[];
    final weekNo = weekNumberFor(day, termStartDate);

    // 1. 本人课程。
    if (me.isNotEmpty) {
      for (final c in courses) {
        if (_isDeleted(c)) continue;
        if (_str(c['owner_id']) != me) continue;
        if (parseWeekday(c['weekday']) != day.weekday) continue;
        if (!isCourseActiveInWeek(c, weekNo)) continue;

        final name = _str(c['name']).isEmpty ? '课程' : _str(c['name']);
        final explicitStart = parseClockMinutes(c['start_time']);
        final explicitEnd = parseClockMinutes(c['end_time']);
        int? startMin = explicitStart;
        int? endMin = explicitEnd;
        String timeLabel = '';
        if (explicitStart != null && explicitEnd != null) {
          timeLabel = '${formatClockMinutes(explicitStart)}–${formatClockMinutes(explicitEnd)}';
        } else {
          final sp = parsePeriod(c['start_period']);
          var ep = parsePeriod(c['end_period']) ?? sp;
          if (sp != null) {
            if (ep != null && ep < sp) ep = sp;
            startMin ??= kDefaultTimetable.startMinute(sp);
            if (ep != null) endMin ??= kDefaultTimetable.endMinute(ep);
            if (startMin != null && endMin != null) {
              timeLabel = '${formatClockMinutes(startMin)}–${formatClockMinutes(endMin)}';
            } else if (startMin != null) {
              timeLabel = formatClockMinutes(startMin);
            } else {
              timeLabel = sp == ep || ep == null ? '第$sp节' : '第$sp-$ep节';
            }
          } else if (explicitStart != null) {
            timeLabel = formatClockMinutes(explicitStart);
          }
        }
        final sub = <String>[
          if (_str(c['teacher']).isNotEmpty) _str(c['teacher']),
          if (_str(c['location']).isNotEmpty) _str(c['location']),
        ].join(' · ');
        items.add(WeekItem(
          id: 'course-${_str(c['id'])}',
          type: WeekItemType.course,
          title: name,
          timeLabel: timeLabel,
          subtitle: sub,
          sortMinutes: startMin ?? WeekItem.noTimeSortMinutes,
          raw: c,
        ));
      }
    }

    items.addAll(todosByDate[key] ?? const []);
    items.addAll(homeworkByDate[key] ?? const []);
    items.addAll(examsByDate[key] ?? const []);

    // 3. 家庭事件：当日事件 + repeat_yearly 的年度重复事件。
    for (final ev in events) {
      if (_isDeleted(ev)) continue;
      final base = parseDateOnly(ev['event_date']);
      if (base == null) continue;
      final repeatYearly = _truthy(ev['repeat_yearly']);
      final sameDay = base.month == day.month && base.day == day.day;
      final matches = repeatYearly
          ? (sameDay && !day.isBefore(DateTime(base.year, base.month, base.day)))
          : localDateKey(base) == key;
      if (!matches) continue;
      final title = _str(ev['title']).isEmpty ? '家庭事件' : _str(ev['title']);
      final timeRaw = ev['start_time'] ?? ev['event_time'] ?? ev['time'];
      final minutes = parseClockMinutes(timeRaw);
      items.add(WeekItem(
        id: 'event-${_str(ev['id'])}',
        type: WeekItemType.event,
        title: title,
        timeLabel: minutes == null ? '' : formatClockMinutes(minutes),
        subtitle: _str(ev['notes']),
        sortMinutes: minutes ?? WeekItem.noTimeSortMinutes,
        raw: ev,
      ));
    }

    // 4. 班次（跨日班次只归属起始日）。
    for (final s in expandShiftsForDate(
      date: day,
      templates: shiftTemplates,
      exceptions: shiftExceptions,
    )) {
      String sub = s.note;
      if (s.isException && (s.exceptionKind == 'swap' || s.exceptionKind == 'override')) {
        final kindLabel = s.exceptionKind == 'swap' ? '换班' : '调班';
        sub = sub.isEmpty ? kindLabel : '$kindLabel：$sub';
      }
      items.add(WeekItem(
        id: 'shift-${s.templateId}-$key',
        type: WeekItemType.shift,
        title: s.title,
        timeLabel: s.timeLabel,
        subtitle: sub,
        sortMinutes: s.startMinutes,
        raw: <String, dynamic>{
          'template_id': s.templateId,
          'date': key,
          'start_time': s.startText,
          'end_time': s.endText,
          'cross_day': s.crossDay ? 1 : 0,
          'note': s.note,
        },
      ));
    }

    items.sort((a, b) {
      final ta = a.sortMinutes;
      final tb = b.sortMinutes;
      if (ta != tb) return ta.compareTo(tb);
      final ra = a.type.rank.compareTo(b.type.rank);
      if (ra != 0) return ra;
      return a.title.compareTo(b.title);
    });

    days.add(WeekDay(date: day, items: List<WeekItem>.unmodifiable(items)));
  }

  return WeekViewData(
    weekStart: start,
    weekStartsOn: startsOn,
    days: List<WeekDay>.unmodifiable(days),
  );
}
