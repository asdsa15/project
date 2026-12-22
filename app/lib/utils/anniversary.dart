/// LifeOS 纪念日 / 倒数日 / 生日纯计算（与 server/src/lib/anniversaries.ts 等价）。
///
/// 所有日期都是「日历日期」`YYYY-MM-DD`，不带时区：
/// - 内部加减天数/比较一律用 `DateTime.utc(y, m, d)` 或整数序数，避开 DST 造成 ±1 小时甚至差一天；
/// - 对外的 `DateTime` 一律由 `y/m/d` 构造，只读取 `.year/.month/.day`，不调用 `toUtc()/toLocal()`；
/// - 「今天」由本地时钟的 `y/m/d` 构造（[todayLocal]），不经过 UTC 字符串截断。
///
/// 农历支持：`calendar_type` 允许 `'solar'`（公历）与 `'lunar'`（农历，见 `lunar_calendar.dart`）。
/// 农历记录同样以 `target_date`（公历锚点日期）存储，农历月/日/是否闰月由该日期的农历换算推得，
/// 周年重复时用 `nextLunarOccurrence` 逐年求下一次公历日期（规则与服务端 `anniversaries.ts` 一致：
/// 闰月生日当年有闰月优先闰月、无则回退平月；平月生日不漂到闰月；小月三十回退廿九）。
library;

import 'lunar_calendar.dart';

// ---------------------------------------------------------------------------
// 枚举与标签
// ---------------------------------------------------------------------------

enum AnniversaryKind {
  anniversary('anniversary', '纪念日'),
  countdown('countdown', '倒数日'),
  birthday('birthday', '生日');

  const AnniversaryKind(this.wire, this.label);
  final String wire;
  final String label;

  static AnniversaryKind fromWire(Object? v) {
    for (final k in AnniversaryKind.values) {
      if (k.wire == v) return k;
    }
    throw FormatException('invalid kind: $v');
  }
}

enum RepeatRule {
  none('none', '不重复'),
  yearly('yearly', '每年'),
  monthly('monthly', '每月'),
  weekly('weekly', '每周');

  const RepeatRule(this.wire, this.label);
  final String wire;
  final String label;

  static RepeatRule fromWire(Object? v) {
    for (final r in RepeatRule.values) {
      if (r.wire == v) return r;
    }
    throw FormatException('invalid repeat_rule: $v');
  }
}

enum AnniversaryDirection {
  future('future', '倒数'),
  past('past', '正数'),
  today('today', '今天');

  const AnniversaryDirection(this.wire, this.label);
  final String wire;
  final String label;

  static AnniversaryDirection fromWire(Object? v) {
    for (final d in AnniversaryDirection.values) {
      if (d.wire == v) return d;
    }
    throw FormatException('invalid direction: $v');
  }
}

/// 允许的提前提醒天数（唯一来源）。
const List<int> kAnniversaryRemindDays = <int>[1, 3, 7];
const List<int> kDefaultRemindDays = <int>[1, 3, 7];
const List<int> kDefaultMilestones = <int>[100, 365, 1000];
const int kTitleMax = 50;
const int kNoteMax = 500;
const int kTargetYearMin = 1900;
const int kTargetYearMax = 2200;
const int kMilestoneMaxDays = 36500;
const int kMilestonesMaxCount = 20;

// ---------------------------------------------------------------------------
// 日历日期纯运算
// ---------------------------------------------------------------------------

bool isLeapYear(int y) => (y % 4 == 0 && y % 100 != 0) || y % 400 == 0;

int daysInMonth(int y, int m) {
  const table = <int>[31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  if (m < 1 || m > 12) return 0;
  if (m == 2 && isLeapYear(y)) return 29;
  return table[m - 1];
}

/// 构造只含年月日的本地日期（时间 00:00:00，本地时区），不用于时间戳。
DateTime dateOnly(int y, int m, int d) => DateTime(y, m, d);

/// 今天：取本地时钟的日历日期。
DateTime todayLocal([DateTime? now]) {
  final n = now ?? DateTime.now();
  return dateOnly(n.year, n.month, n.day);
}

String _two(int n) => n < 10 ? '0$n' : '$n';

String formatDate(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

final RegExp _dateRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// 严格解析 `YYYY-MM-DD`：格式不符、月/日越界（如 2025-02-29、2026-04-31）返回 null。
DateTime? parseDateOnly(String? value) {
  if (value == null) return null;
  final m = _dateRe.firstMatch(value);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < kTargetYearMin || y > kTargetYearMax) return null;
  if (mo < 1 || mo > 12) return null;
  if (d < 1 || d > daysInMonth(y, mo)) return null;
  return dateOnly(y, mo, d);
}

int _ordinal(DateTime d) => DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 86400000;

/// 从 [from] 到 [to] 的整天数差（to 在后为正）。基于 UTC 序数，不受 DST 影响。
int diffDays(DateTime from, DateTime to) => _ordinal(to) - _ordinal(from);

DateTime addDays(DateTime d, int n) {
  final u = DateTime.utc(d.year, d.month, d.day).add(Duration(days: n));
  return dateOnly(u.year, u.month, u.day);
}

int compareDates(DateTime a, DateTime b) => _ordinal(a) - _ordinal(b);

/// 某年某月里「日号 dayOfMonth」的合法日期：超出当月最大天数时钳到当月最后一天。
/// 例：dayOfMonth=31 在 2 月 → 2/28（平年）或 2/29（闰年），在 4 月 → 4/30。
DateTime occurrenceInMonth(int dayOfMonth, int y, int m) {
  final day = dayOfMonth.clamp(1, daysInMonth(y, m));
  return dateOnly(y, m, day);
}

/// 某年的年度发生日：2/29 在平年 → 2/28；其余同月同日。
DateTime occurrenceInYear(int month, int dayOfMonth, int y) => occurrenceInMonth(dayOfMonth, y, month);

/// 重复规则下 >= [today] 的第一次发生日；anchor（target）之前不产生发生日（今天 < target 时直接返回 target）。
/// repeat=none：target >= today 返回 target，否则 null。
DateTime? nextOccurrence(DateTime target, RepeatRule rule, DateTime today) {
  if (rule == RepeatRule.none) return compareDates(target, today) >= 0 ? target : null;
  if (compareDates(target, today) >= 0) return target;
  if (rule == RepeatRule.weekly) {
    final delta = diffDays(target, today);
    final k = (delta / 7).ceil();
    return addDays(target, k * 7);
  }
  if (rule == RepeatRule.monthly) {
    if (today.year < target.year) return target;
    var y = today.year;
    var m = today.month;
    var cand = occurrenceInMonth(target.day, y, m);
    if (compareDates(cand, today) < 0) {
      m += 1;
      if (m > 12) {
        m = 1;
        y += 1;
      }
      cand = occurrenceInMonth(target.day, y, m);
    }
    return cand;
  }
  // yearly
  var y = today.year > target.year ? today.year : target.year;
  var cand = occurrenceInYear(target.month, target.day, y);
  if (compareDates(cand, today) < 0) {
    y += 1;
    cand = occurrenceInYear(target.month, target.day, y);
  }
  return cand;
}

/// 截至 today 已满的整年数（today 早于 target → 0；2/29 在平年按 2/28 计满）。
int completedYears(DateTime target, DateTime today) {
  if (compareDates(today, target) < 0) return 0;
  var years = today.year - target.year;
  final anniversaryThisYear = occurrenceInYear(target.month, target.day, today.year);
  if (compareDates(anniversaryThisYear, today) > 0) years -= 1;
  return years < 0 ? 0 : years;
}

// ---------------------------------------------------------------------------
// 模型
// ---------------------------------------------------------------------------

class Anniversary {
  const Anniversary({
    required this.id,
    this.ownerId = '',
    required this.title,
    required this.kind,
    required this.targetDate,
    required this.repeatRule,
    this.calendarType = 'solar',
    this.remindDays = kDefaultRemindDays,
    this.milestones = kDefaultMilestones,
    this.note = '',
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String id;
  final String ownerId;
  final String title;
  final AnniversaryKind kind;

  /// 原始日历日期字符串 `YYYY-MM-DD`（保持用户输入的日历日期，不做时区转换）。
  final String targetDate;
  final RepeatRule repeatRule;
  final String calendarType;
  final List<int> remindDays;
  final List<int> milestones;
  final String note;
  final String createdAt;
  final String updatedAt;

  DateTime get target => parseDateOnly(targetDate)!;

  factory Anniversary.fromJson(Map<String, dynamic> json) {
    final remind = (json['remind_days'] is List)
        ? (json['remind_days'] as List).whereType<num>().map((e) => e.toInt()).toList()
        : kDefaultRemindDays;
    final ms = (json['milestones'] is List)
        ? (json['milestones'] as List).whereType<num>().map((e) => e.toInt()).toList()
        : kDefaultMilestones;
    return Anniversary(
      id: (json['id'] ?? '').toString(),
      ownerId: (json['owner_id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      kind: AnniversaryKind.fromWire(json['kind']),
      targetDate: (json['target_date'] ?? '').toString(),
      repeatRule: RepeatRule.fromWire(json['repeat_rule']),
      calendarType: (json['calendar_type'] ?? 'solar').toString(),
      remindDays: remind,
      milestones: ms,
      note: (json['note'] ?? '').toString(),
      createdAt: (json['created_at'] ?? '').toString(),
      updatedAt: (json['updated_at'] ?? '').toString(),
    );
  }

  /// 可写字段（创建/更新提交给服务端）。owner_id/时间戳由服务端维护。
  Map<String, dynamic> toWriteJson() => <String, dynamic>{
        'title': title,
        'kind': kind.wire,
        'target_date': targetDate,
        'repeat_rule': repeatRule.wire,
        'calendar_type': calendarType,
        'remind_days': remindDays,
        'milestones': milestones,
        'note': note,
      };

  Anniversary copyWith({
    String? title,
    AnniversaryKind? kind,
    String? targetDate,
    RepeatRule? repeatRule,
    String? calendarType,
    List<int>? remindDays,
    List<int>? milestones,
    String? note,
  }) =>
      Anniversary(
        id: id,
        ownerId: ownerId,
        title: title ?? this.title,
        kind: kind ?? this.kind,
        targetDate: targetDate ?? this.targetDate,
        repeatRule: repeatRule ?? this.repeatRule,
        calendarType: calendarType ?? this.calendarType,
        remindDays: remindDays ?? this.remindDays,
        milestones: milestones ?? this.milestones,
        note: note ?? this.note,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
}

class AnniversaryMilestone {
  const AnniversaryMilestone({
    required this.type,
    required this.value,
    required this.date,
    required this.daysRemaining,
    required this.label,
  });

  /// days：target + N 天；years：第 N 个整年周年；days_before：倒数第 N 天（target - N）。
  final String type;
  final int value;
  final DateTime date;
  final int daysRemaining;
  final String label;

  factory AnniversaryMilestone.fromJson(Map<String, dynamic> json) => AnniversaryMilestone(
        type: (json['type'] ?? '').toString(),
        value: (json['value'] is num) ? (json['value'] as num).toInt() : 0,
        date: parseDateOnly(json['date'] as String?) ?? DateTime(1970),
        daysRemaining: (json['days_remaining'] is num) ? (json['days_remaining'] as num).toInt() : 0,
        label: (json['label'] ?? '').toString(),
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'value': value,
        'date': formatDate(date),
        'days_remaining': daysRemaining,
        'label': label,
      };
}

String _milestoneLabel(AnniversaryKind kind, String type, int value) {
  if (type == 'days') return '$value 天';
  if (type == 'days_before') return '倒数 $value 天';
  return kind == AnniversaryKind.birthday ? '$value 周岁' : '$value 周年';
}

/// 农历锚点：由公历 target_date 推得的农历月/日/是否闰月（与服务端 lunarAnchorOf 等价）。
class LunarAnchor {
  const LunarAnchor({required this.lunarYear, required this.month, required this.day, required this.isLeap});
  final int lunarYear;
  final int month;
  final int day;
  final bool isLeap;

  String get label => '农历${lunarMonthName(month, isLeap: isLeap)}${lunarDayName(day)}';
}

LunarAnchor? lunarAnchorOf(DateTime targetDate) {
  final l = solarToLunar(targetDate);
  if (l == null) return null;
  return LunarAnchor(lunarYear: l.lunarYear, month: l.lunarMonth, day: l.lunarDay, isLeap: l.isLeap);
}

/// 农历周年的「已满整年数」：today 所在农历年的对应发生日未到则少算一年。
int _lunarCompletedYears(LunarAnchor anchor, DateTime target, DateTime today) {
  if (compareDates(today, target) < 0) return 0;
  final todayLunar = solarToLunar(today);
  if (todayLunar == null) return completedYears(target, today);
  var years = todayLunar.lunarYear - anchor.lunarYear;
  final occ = lunarOccurrenceInLunarYear(
    lunarYear: todayLunar.lunarYear,
    month: anchor.month,
    day: anchor.day,
    isLeapOriginal: anchor.isLeap,
  );
  if (occ != null && compareDates(occ, today) > 0) years -= 1;
  return years < 0 ? 0 : years;
}

AnniversaryMilestone? nextMilestoneFor(Anniversary record, DateTime today, int yearsCount) {
  final target = record.target;
  final candidates = <AnniversaryMilestone>[];
  if (record.kind == AnniversaryKind.countdown) {
    if (record.repeatRule != RepeatRule.none || compareDates(today, target) > 0) return null;
    for (final m in record.milestones) {
      final date = addDays(target, -m);
      if (compareDates(date, today) >= 0) {
        candidates.add(AnniversaryMilestone(
          type: 'days_before',
          value: m,
          date: date,
          daysRemaining: diffDays(today, date),
          label: _milestoneLabel(record.kind, 'days_before', m),
        ));
      }
    }
  } else {
    for (final m in record.milestones) {
      final date = addDays(target, m);
      if (compareDates(date, today) >= 0) {
        candidates.add(AnniversaryMilestone(
          type: 'days',
          value: m,
          date: date,
          daysRemaining: diffDays(today, date),
          label: _milestoneLabel(record.kind, 'days', m),
        ));
      }
    }
    if (record.repeatRule != RepeatRule.none) {
      final k = yearsCount + 1;
      DateTime? yearDate;
      if (record.calendarType == 'lunar') {
        final anchor = lunarAnchorOf(target);
        if (anchor != null) {
          yearDate = lunarOccurrenceInLunarYear(
            lunarYear: anchor.lunarYear + k,
            month: anchor.month,
            day: anchor.day,
            isLeapOriginal: anchor.isLeap,
          );
        }
      } else {
        yearDate = occurrenceInYear(target.month, target.day, target.year + k);
      }
      if (yearDate != null && compareDates(yearDate, today) >= 0) {
        candidates.add(AnniversaryMilestone(
          type: 'years',
          value: k,
          date: yearDate,
          daysRemaining: diffDays(today, yearDate),
          label: _milestoneLabel(record.kind, 'years', k),
        ));
      }
    }
  }
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) {
    final d = compareDates(a.date, b.date);
    if (d != 0) return d;
    // 同一天：整年优先于整数天（“1 周年”比 “365 天” 更直观）
    if (a.type != b.type) return a.type == 'years' ? -1 : 1;
    return a.value - b.value;
  });
  return candidates.first;
}

/// 一条纪念日的全部派生展示字段（服务端 upcoming 的每一项与此一一对应）。
class ComputedAnniversary {
  const ComputedAnniversary({
    required this.record,
    required this.direction,
    required this.nextOccurrence,
    required this.daysRemaining,
    required this.daysPassed,
    required this.elapsedDays,
    required this.yearsCount,
    required this.nextAnniversaryNumber,
    required this.nextMilestone,
  });

  final Anniversary record;
  final AnniversaryDirection direction;

  /// 下一次发生日；无下一次时为 null（仅 repeat=none 的 anniversary/birthday 已开始后或已过固定倒数日）。
  final DateTime? nextOccurrence;

  /// 距下一次的天数（>=0）；已过期的固定倒数日为负数（-已过天数）；无下一次为 null。
  final int? daysRemaining;

  /// 倒数日已过期时 = 已过天数；否则 0。
  final int daysPassed;

  /// 从 target 到 today 的总天数（today < target 时为 0）。
  final int elapsedDays;

  /// 截至今天已满的整年数（周年数 / 周岁）。
  final int yearsCount;

  /// 下一次周年是第几个（today < target 时为 1；无下一次为 null）。
  final int? nextAnniversaryNumber;

  final AnniversaryMilestone? nextMilestone;

  bool get isToday => daysRemaining == 0;
  String get id => record.id;
  String get title => record.title;
  AnniversaryKind get kind => record.kind;
  DateTime get target => record.target;
  RepeatRule get repeatRule => record.repeatRule;
  List<int> get remindDays => record.remindDays;
  List<int> get milestones => record.milestones;
  String get note => record.note;
  bool get isLunar => record.calendarType == 'lunar';

  /// 农历记录：农历月日标签（如「农历八月十五」）；公历记录返回 null。
  String? get lunarLabel => isLunar ? lunarToLabel(target) : null;
  String? get lunarAnchorLabel => isLunar ? lunarAnchorOf(target)?.label : null;

  /// 已过期的固定倒数日（direction=past 且 daysRemaining<0）。
  bool get isOverdueCountdown => kind == AnniversaryKind.countdown && daysRemaining != null && daysRemaining! < 0;

  factory ComputedAnniversary.fromJson(Map<String, dynamic> json) {
    final rec = Anniversary.fromJson(json);
    final nextRaw = json['next_occurrence'];
    final msRaw = json['next_milestone'];
    return ComputedAnniversary(
      record: rec,
      direction: AnniversaryDirection.fromWire(json['direction']),
      nextOccurrence: nextRaw is String ? parseDateOnly(nextRaw) : null,
      daysRemaining: json['days_remaining'] is num ? (json['days_remaining'] as num).toInt() : null,
      daysPassed: json['days_passed'] is num ? (json['days_passed'] as num).toInt() : 0,
      elapsedDays: json['elapsed_days'] is num ? (json['elapsed_days'] as num).toInt() : 0,
      yearsCount: json['years_count'] is num ? (json['years_count'] as num).toInt() : 0,
      nextAnniversaryNumber:
          json['next_anniversary_number'] is num ? (json['next_anniversary_number'] as num).toInt() : null,
      nextMilestone: msRaw is Map ? AnniversaryMilestone.fromJson(Map<String, dynamic>.from(msRaw)) : null,
    );
  }
}

/// 服务端/客户端一致的周年计算纯函数。
ComputedAnniversary computeAnniversary(Anniversary record, DateTime today) {
  final target = record.target;
  final hasRepeat = record.repeatRule != RepeatRule.none;
  final anchor = record.calendarType == 'lunar' ? lunarAnchorOf(target) : null;
  final lunarRepeat = record.calendarType == 'lunar' && hasRepeat && anchor != null;
  final elapsed = compareDates(today, target) >= 0 ? diffDays(target, today) : 0;
  final years = lunarRepeat ? _lunarCompletedYears(anchor, target, today) : completedYears(target, today);

  DateTime? nextFor(DateTime from) => lunarRepeat
      ? nextLunarOccurrence(month: anchor.month, day: anchor.day, isLeapOriginal: anchor.isLeap, from: from)
      : nextOccurrence(target, record.repeatRule, from);

  AnniversaryDirection direction;
  DateTime? next;
  int? daysRemaining;
  var daysPassed = 0;
  int? nextAnniversaryNumber;

  if (record.kind == AnniversaryKind.countdown) {
    if (!hasRepeat) {
      next = target;
      daysRemaining = diffDays(today, target);
      if (compareDates(target, today) < 0) {
        direction = AnniversaryDirection.past;
        daysPassed = diffDays(target, today);
      } else {
        direction = compareDates(target, today) == 0 ? AnniversaryDirection.today : AnniversaryDirection.future;
      }
      nextAnniversaryNumber = null;
    } else {
      next = nextFor(today);
      daysRemaining = next == null ? null : diffDays(today, next);
      direction = (next != null && compareDates(next, today) == 0) ? AnniversaryDirection.today : AnniversaryDirection.future;
      daysPassed = compareDates(target, today) < 0 ? elapsed : 0;
      nextAnniversaryNumber = null;
    }
  } else {
    // anniversary / birthday
    if (compareDates(today, target) < 0) {
      direction = AnniversaryDirection.future;
      next = target;
      daysRemaining = diffDays(today, target);
      nextAnniversaryNumber = 1;
    } else if (hasRepeat) {
      next = nextFor(today);
      daysRemaining = next == null ? null : diffDays(today, next);
      direction = (next != null && compareDates(next, today) == 0) ? AnniversaryDirection.today : AnniversaryDirection.past;
      nextAnniversaryNumber = years + 1;
    } else if (compareDates(target, today) == 0) {
      direction = AnniversaryDirection.today;
      next = target;
      daysRemaining = 0;
      nextAnniversaryNumber = null;
    } else {
      direction = AnniversaryDirection.past;
      next = null;
      daysRemaining = null;
      nextAnniversaryNumber = null;
    }
  }

  return ComputedAnniversary(
    record: record,
    direction: direction,
    nextOccurrence: next,
    daysRemaining: daysRemaining,
    daysPassed: daysPassed,
    elapsedDays: elapsed,
    yearsCount: years,
    nextAnniversaryNumber: nextAnniversaryNumber,
    nextMilestone: nextMilestoneFor(record, today, years),
  );
}

/// 「即将到来」排序：今天 → 未来（剩余天数升序）→ 正数/已过
/// （正数里仍有下一次周年的按剩余天数升序；无下一次的按已过天数降序）。
/// 与 server sortUpcoming 等价；Dart 的 List.sort 不保证稳定，因此用序号兜底保证确定性。
List<ComputedAnniversary> sortUpcoming(Iterable<ComputedAnniversary> items) {
  int rank(AnniversaryDirection d) =>
      d == AnniversaryDirection.today ? 0 : (d == AnniversaryDirection.future ? 1 : 2);
  final indexed = items.toList().asMap().entries.toList();
  indexed.sort((ea, eb) {
    final a = ea.value;
    final b = eb.value;
    if (a.direction != b.direction) return rank(a.direction) - rank(b.direction);
    if (a.direction == AnniversaryDirection.future || a.direction == AnniversaryDirection.today) {
      final dr = (a.daysRemaining ?? 0) - (b.daysRemaining ?? 0);
      if (dr != 0) return dr;
    } else {
      final an = a.daysRemaining != null && a.daysRemaining! >= 0;
      final bn = b.daysRemaining != null && b.daysRemaining! >= 0;
      if (an != bn) return an ? -1 : 1;
      if (an && bn) {
        final dr = a.daysRemaining! - b.daysRemaining!;
        if (dr != 0) return dr;
      }
      final de = b.elapsedDays - a.elapsedDays;
      if (de != 0) return de;
    }
    final td = compareDates(a.target, b.target);
    if (td != 0) return td;
    final tc = a.title.compareTo(b.title);
    if (tc != 0) return tc;
    final ic = a.id.compareTo(b.id);
    if (ic != 0) return ic;
    return ea.key - eb.key;
  });
  return indexed.map((e) => e.value).toList();
}

/// upcoming 窗口语义：
/// - 正数中的「已开始」项（anniversary/birthday 且 today >= target）始终保留，便于展示正数分组；
/// - 其余项要求 daysRemaining 非空、>=0 且 <= days（今天与窗口内的未来/到期项）。
bool withinUpcomingWindow(ComputedAnniversary c, int days) {
  if (c.kind != AnniversaryKind.countdown && c.direction == AnniversaryDirection.past) return true;
  if (c.daysRemaining == null) return false;
  return c.daysRemaining! >= 0 && c.daysRemaining! <= days;
}

// ---------------------------------------------------------------------------
// 提醒（提前 1/3/7 天 + 当天 + 里程碑）—— 与服务端 buildReminders 等价
// ---------------------------------------------------------------------------

class AnniversaryReminder {
  const AnniversaryReminder({
    required this.reminderType,
    required this.dedupKey,
    required this.anniversaryId,
    required this.title,
    required this.kind,
    required this.occurrenceDate,
    required this.daysBefore,
    required this.label,
    required this.message,
    this.acknowledged = false,
  });

  /// occasion：到期/当天提醒；milestone：里程碑提醒。
  final String reminderType;

  /// 到期：`{id}:{occurrence}:{days_before}`；里程碑：`{id}:milestone:{type}:{value}:{date}:{days_before}`。
  final String dedupKey;
  final String anniversaryId;
  final String title;
  final AnniversaryKind kind;
  final String occurrenceDate;
  final int daysBefore;
  final String label;
  final String message;
  final bool acknowledged;

  factory AnniversaryReminder.fromJson(Map<String, dynamic> json) => AnniversaryReminder(
        reminderType: (json['reminder_type'] ?? 'occasion').toString(),
        dedupKey: (json['dedup_key'] ?? '').toString(),
        anniversaryId: (json['anniversary_id'] ?? '').toString(),
        title: (json['title'] ?? '').toString(),
        kind: AnniversaryKind.fromWire(json['kind']),
        occurrenceDate: (json['occurrence_date'] ?? '').toString(),
        daysBefore: json['days_before'] is num ? (json['days_before'] as num).toInt() : 0,
        label: (json['label'] ?? '').toString(),
        message: (json['message'] ?? '').toString(),
        acknowledged: json['acknowledged'] == true,
      );
}

String _occurrenceNoun(AnniversaryKind kind) {
  if (kind == AnniversaryKind.birthday) return '生日';
  if (kind == AnniversaryKind.anniversary) return '纪念日';
  return '倒数日';
}

/// 计算 today 当天应提醒的条目（未去重、未 ack）。App 只展示 + 调用 ack 接口记录已读；
/// 不接系统推送/本地通知插件（见 docs/v16/anniversaries.md）。
List<AnniversaryReminder> buildReminders(Iterable<Anniversary> records, DateTime today) {
  final out = <AnniversaryReminder>[];
  for (final record in records) {
    final c = computeAnniversary(record, today);
    final remindDays = record.remindDays.toSet();
    // 1) 到期提醒：当天必提醒；提前天数只认 remind_days 中的 1/3/7。
    // 注意：重复型周年/生日在「已开始正数」阶段（direction=past）时 nextOccurrence 是下一次周年，
    // daysRemaining>=0 同样命中；已过期的固定倒数日 daysRemaining<0；repeat=none 过了当天 nextOccurrence=null。
    if (c.nextOccurrence != null && c.daysRemaining != null && c.daysRemaining! >= 0) {
      final daysBefore = c.daysRemaining!;
      if (daysBefore == 0 || remindDays.contains(daysBefore)) {
        final occStr = formatDate(c.nextOccurrence!);
        final when = daysBefore == 0 ? '就是今天' : '还有 $daysBefore 天（提前 $daysBefore 天提醒）';
        out.add(AnniversaryReminder(
          reminderType: 'occasion',
          dedupKey: '${c.id}:$occStr:$daysBefore',
          anniversaryId: c.id,
          title: c.title,
          kind: c.kind,
          occurrenceDate: occStr,
          daysBefore: daysBefore,
          label: daysBefore == 0 ? '今天' : '提前 $daysBefore 天',
          message: '「${c.title}」${_occurrenceNoun(c.kind)}$when',
        ));
      }
    }
    // 2) 里程碑提醒：里程碑当天必提醒；提前天数同样只认 remind_days。
    final ms = c.nextMilestone;
    if (ms != null && (ms.daysRemaining == 0 || remindDays.contains(ms.daysRemaining))) {
      final dateStr = formatDate(ms.date);
      out.add(AnniversaryReminder(
        reminderType: 'milestone',
        dedupKey: '${c.id}:milestone:${ms.type}:${ms.value}:$dateStr:${ms.daysRemaining}',
        anniversaryId: c.id,
        title: c.title,
        kind: c.kind,
        occurrenceDate: dateStr,
        daysBefore: ms.daysRemaining,
        label: ms.daysRemaining == 0 ? '今天 · ${ms.label}' : '提前 ${ms.daysRemaining} 天 · ${ms.label}',
        message: ms.daysRemaining == 0
            ? '「${c.title}」今天达成里程碑：${ms.label}'
            : '「${c.title}」即将达成里程碑：${ms.label}（$dateStr，还有 ${ms.daysRemaining} 天）',
      ));
    }
  }
  out.sort((a, b) {
    if (a.daysBefore != b.daysBefore) return a.daysBefore - b.daysBefore;
    final oc = a.occurrenceDate.compareTo(b.occurrenceDate);
    if (oc != 0) return oc;
    if (a.reminderType != b.reminderType) return a.reminderType == 'occasion' ? -1 : 1;
    return a.dedupKey.compareTo(b.dedupKey);
  });
  return out;
}

// ---------------------------------------------------------------------------
// 展示辅助 + 本地分享卡片文本
// ---------------------------------------------------------------------------

/// 卡片大数字：倒数/未来 → 剩余天数；今天 → 已过总天数（周年/生日）或 0（倒数）；已过期倒数 → 已过天数。
({String headline, int number, String unit}) shareBigNumber(ComputedAnniversary c) {
  if (c.kind == AnniversaryKind.countdown) {
    if (c.direction == AnniversaryDirection.past) {
      return (headline: '已过', number: c.daysPassed, unit: '天');
    }
    if (c.direction == AnniversaryDirection.today) return (headline: '就是今天', number: 0, unit: '天');
    return (headline: '还有', number: c.daysRemaining ?? 0, unit: '天');
  }
  if (c.direction == AnniversaryDirection.future) {
    return (headline: '还有', number: c.daysRemaining ?? 0, unit: '天');
  }
  if (c.direction == AnniversaryDirection.today) {
    return (headline: c.kind == AnniversaryKind.birthday ? '今天生日' : '就是今天', number: c.elapsedDays, unit: '天');
  }
  return (headline: c.kind == AnniversaryKind.birthday ? '已走过' : '已相伴', number: c.elapsedDays, unit: '天');
}

/// 一行式摘要：next/days 文案（卡片与列表 chip 共用）。
String nextOccurrenceSummary(ComputedAnniversary c) {
  if (c.daysRemaining == null || c.nextOccurrence == null) {
    return c.isOverdueCountdown ? '已过 ${c.daysPassed} 天' : '已过去';
  }
  final occ = formatDate(c.nextOccurrence!);
  final d = c.daysRemaining!;
  if (d < 0) return '已过 ${c.daysPassed} 天（原定 $occ）';
  if (d == 0) return '今天 · $occ';
  if (c.kind == AnniversaryKind.countdown) return '还有 $d 天 · $occ';
  return '还有 $d 天 · 第 ${c.nextAnniversaryNumber ?? (c.yearsCount + 1)} 个${c.kind == AnniversaryKind.birthday ? '生日' : '周年'} · $occ';
}

/// 农历记录的一行式摘要：「农历八月十五 · 下一次公历 2027-09-15（269 天后）」。
/// 公历记录返回空串（调用方用 [nextOccurrenceSummary]）。
String lunarNextOccurrenceSummary(ComputedAnniversary c) {
  final label = c.lunarAnchorLabel;
  if (label == null) return '';
  final next = c.nextOccurrence;
  final days = c.daysRemaining;
  if (next == null || days == null) return '$label · 暂无下一次公历日期';
  final d = formatDate(next);
  if (days == 0) return '$label · 下一次公历 $d（就是今天）';
  if (days > 0) return '$label · 下一次公历 $d（$days 天后）';
  return '$label · 下一次公历 $d（已过 ${c.daysPassed} 天）';
}

/// 本地生成的可复制卡片文本（纯文本，不依赖图片库）。服务端 share-card 返回的 `text` 为权威版本。
String buildLocalShareCardText(ComputedAnniversary c, {required DateTime today}) {
  final big = shareBigNumber(c);
  final lines = <String>[
    '「${c.title}」',
    '${c.kind.label} · ${big.headline}',
    '${big.number} ${big.unit}',
    '始于 ${formatDate(c.target)}${c.repeatRule == RepeatRule.none ? '' : ' · ${c.repeatRule.label}'}',
  ];
  final lunarLabel = c.lunarLabel;
  if (lunarLabel != null && lunarLabel.isNotEmpty) lines.add('农历日期：$lunarLabel');
  if (c.direction == AnniversaryDirection.today) {
    if (c.kind == AnniversaryKind.countdown) {
      lines.add('今天就是目标日');
    } else if (c.yearsCount > 0) {
      lines.add(c.kind == AnniversaryKind.birthday
          ? '今天是第 ${c.yearsCount} 个生日 · 满 ${c.yearsCount} 周岁'
          : '今天是第 ${c.yearsCount} 个周年');
    }
  } else {
    lines.add(nextOccurrenceSummary(c));
  }
  final ms = c.nextMilestone;
  if (ms != null) lines.add('下一个里程碑：${ms.label} · ${formatDate(ms.date)}（还有 ${ms.daysRemaining} 天）');
  if (c.note.trim().isNotEmpty) lines.add('备注：${c.note.trim()}');
  lines.add('—— LifeOS 纪念日 · ${formatDate(today)}');
  return lines.join('\n');
}

/// 校验新增/编辑表单（客户端先行校验，规则与服务端一致；最终以服务端校验为准）。
/// 返回 null 表示通过，否则返回可直接展示给用户的错误文案。
String? validateAnniversaryDraft({
  required String title,
  required String targetDate,
  required List<int> remindDays,
  required List<int> milestones,
  required String note,
  String calendarType = 'solar',
  int? lunarMonth,
  int? lunarDay,
  bool lunarLeap = false,
  int? lunarYear,
}) {
  final t = title.trim();
  if (t.isEmpty) return '请填写标题';
  if (t.length > kTitleMax) return '标题不能超过 $kTitleMax 个字';
  final target = parseDateOnly(targetDate);
  if (target == null) return '日期格式应为 YYYY-MM-DD 且必须是真实存在的日期';
  if (calendarType != 'solar' && calendarType != 'lunar') return '日历类型只支持公历或农历';
  if (calendarType == 'lunar') {
    if (solarToLunar(target) == null) return '农历仅支持 1900–2100 年范围内的日期';
    if (lunarMonth != null || lunarDay != null) {
      if (lunarMonth == null || lunarMonth < 1 || lunarMonth > 12) return '请选择农历月份（正月…腊月）';
      if (lunarDay == null || lunarDay < 1 || lunarDay > 30) return '请选择农历日期（初一…三十）';
      if (lunarLeap && lunarYear != null && lunarLeapMonth(lunarYear) != lunarMonth) {
        return '农历 $lunarYear 年没有闰${lunarMonthName(lunarMonth)}';
      }
      if (lunarYear != null) {
        final maxDay = lunarMonthDays(lunarYear, lunarMonth, isLeap: lunarLeap);
        if (maxDay == 0 || lunarDay > maxDay) {
          return '农历 $lunarYear 年${lunarMonthName(lunarMonth, isLeap: lunarLeap)}没有${lunarDayName(lunarDay)}';
        }
      }
    }
  }
  for (final d in remindDays) {
    if (!kAnniversaryRemindDays.contains(d)) return '提醒只能提前 1/3/7 天';
  }
  if (milestones.length > kMilestonesMaxCount) return '里程碑最多 $kMilestonesMaxCount 个';
  for (final m in milestones) {
    if (m < 1 || m > kMilestoneMaxDays) return '里程碑天数需在 1–$kMilestoneMaxDays 之间';
  }
  if (note.length > kNoteMax) return '备注不能超过 $kNoteMax 个字';
  return null;
}
