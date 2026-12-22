// v2.3 §10.4 人群功能纯计算辅助：
//  - 课程资料筛选、错题本复习计划；
//  - 发薪日 / 信用卡周期 / 话费水电燃气余额 / 通勤 / 限行日期计算；
//  - 手工违章记录标签、到期交接；
//  - 考试与作业复合指令解析、统一日程汇总；
//  - 跨夜班只计一次、家庭忙闲授权可见；
//  - 汇总「需要留意」ProactiveHint（与既有 buildProactiveHints 合并）。
//
// 全部为纯函数/不可变模型，不依赖 Flutter 与 SharedPreferences。

import 'homework_model.dart';
import 'proactive_hints.dart';
import 'shift_schedule.dart';

// ---------------------------------------------------------------------------
// 基础日期/数字工具
// ---------------------------------------------------------------------------

double _num(dynamic v) {
  if (v is num && v.isFinite) return v.toDouble();
  return double.tryParse((v ?? '').toString().trim()) ?? 0;
}

int _intOf(dynamic v) {
  if (v is num) return v.toInt();
  return int.tryParse((v ?? '').toString().trim()) ?? 0;
}

DateTime popDateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

DateTime? popParseDate(dynamic raw) {
  final s = (raw ?? '').toString().trim();
  if (s.isEmpty) return null;
  final d = DateTime.tryParse(s);
  if (d == null) return null;
  return d.isUtc ? d.toLocal() : d;
}

String popTwo(int v) => v.toString().padLeft(2, '0');

String popYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${popTwo(d.month)}-${popTwo(d.day)}';

String popHm(int minutes) {
  final m = ((minutes % 1440) + 1440) % 1440;
  return '${popTwo(m ~/ 60)}:${popTwo(m % 60)}';
}

String popDateTimeLabel(DateTime d) =>
    '${popYmd(d)} ${popTwo(d.hour)}:${popTwo(d.minute)}';

/// 自然日差：目标日 − 当前日（含正负，按本地自然日）。
int popDaysBetween(DateTime from, DateTime to) =>
    popDateOnly(to).difference(popDateOnly(from)).inDays;

int? popParseHm(dynamic raw) {
  final s = (raw ?? '').toString().trim();
  final m = RegExp(r'^(\d{1,2})[:：](\d{2})$').firstMatch(s);
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final mi = int.parse(m.group(2)!);
  if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;
  return h * 60 + mi;
}

String _money(num v) {
  if (v.isFinite && (v - v.roundToDouble()).abs() < 0.0001) {
    return v.toStringAsFixed(0);
  }
  return v.toStringAsFixed(2);
}

bool _truthy(dynamic v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  final s = v.toString().trim().toLowerCase();
  return s == '1' || s == 'true' || s == 'yes' || s == 'on';
}

// ---------------------------------------------------------------------------
// 课程资料库
// ---------------------------------------------------------------------------

const Map<String, String> kCourseMaterialKindLabels = <String, String>{
  'link': '链接',
  'note': '笔记',
  'file': '资料文本',
};

String courseMaterialKindLabel(dynamic raw) {
  final k = (raw ?? '').toString().trim();
  return kCourseMaterialKindLabels[k] ?? kCourseMaterialKindLabels['note']!;
}

List<Map<String, dynamic>> filterCourseMaterials(
  List<Map<String, dynamic>> items, {
  String kind = '',
  String courseId = '',
  String query = '',
}) {
  final q = query.trim().toLowerCase();
  return items.where((m) {
    if (kind.isNotEmpty &&
        kind != 'all' &&
        (m['kind'] ?? '').toString() != kind) {
      return false;
    }
    if (courseId.isNotEmpty && (m['course_id'] ?? '').toString() != courseId) {
      return false;
    }
    if (q.isEmpty) return true;
    final hay =
        '${m['title'] ?? ''} ${m['content'] ?? ''} ${m['note'] ?? ''} ${m['course_name'] ?? ''}'
            .toLowerCase();
    return hay.contains(q);
  }).toList(growable: false);
}

// ---------------------------------------------------------------------------
// 错题本
// ---------------------------------------------------------------------------

const String kMistakeMasteryPending = 'pending';
const String kMistakeMasteryMastered = 'mastered';

/// 间隔复习天数：首次 1 天，之后 2 / 4 / 7 / 15 天。
const List<int> kMistakeReviewIntervals = <int>[1, 2, 4, 7, 15];

String normalizeMistakeMastery(dynamic raw) {
  final s = (raw ?? '').toString().trim().toLowerCase();
  if (s == kMistakeMasteryMastered || s == 'mastered' || s == '已掌握') {
    return kMistakeMasteryMastered;
  }
  return kMistakeMasteryPending;
}

String mistakeMasteryLabel(dynamic raw) =>
    normalizeMistakeMastery(raw) == kMistakeMasteryMastered ? '已掌握' : '待复习';

List<String> mistakeTags(dynamic raw) {
  if (raw is List) {
    return raw
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }
  return raw
      .toString()
      .split(RegExp(r'[,，、;；\s]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);
}

/// 间隔复习：stage 0 表示首次，下次间隔 [kMistakeReviewIntervals][stage] 天。
DateTime nextMistakeReviewDate(int stage, DateTime from) {
  final idx = stage.clamp(0, kMistakeReviewIntervals.length - 1);
  return popDateOnly(from).add(Duration(days: kMistakeReviewIntervals[idx]));
}

bool mistakeIsDue(Map<String, dynamic> row, DateTime now) {
  if (normalizeMistakeMastery(row['mastery']) != kMistakeMasteryPending) {
    return false;
  }
  final review = popParseDate(row['review_date']);
  if (review == null) return true;
  return !popDateOnly(review).isAfter(popDateOnly(now));
}

List<Map<String, dynamic>> dueMistakes(
  List<Map<String, dynamic>> mistakes,
  DateTime now,
) {
  final out = mistakes.where((m) => mistakeIsDue(m, now)).toList();
  out.sort((a, b) {
    final ad = popParseDate(a['review_date']);
    final bd = popParseDate(b['review_date']);
    if (ad == null && bd == null) return 0;
    if (ad == null) return -1;
    if (bd == null) return 1;
    return ad.compareTo(bd);
  });
  return out;
}

Map<String, dynamic> advanceMistakeReview(
  Map<String, dynamic> row, {
  required DateTime now,
  bool mastered = false,
}) {
  if (mastered) {
    return <String, dynamic>{
      ...row,
      'mastery': kMistakeMasteryMastered,
      'review_date': null,
    };
  }
  final stage = _intOf(row['review_stage']);
  final nextStage = (stage + 1).clamp(0, kMistakeReviewIntervals.length - 1);
  return <String, dynamic>{
    ...row,
    'mastery': kMistakeMasteryPending,
    'review_stage': nextStage,
    'review_date': popYmd(nextMistakeReviewDate(nextStage, now)),
  };
}

/// 重新进入待复习（立即到期）。
Map<String, dynamic> reopenMistake(Map<String, dynamic> row, DateTime now) =>
    <String, dynamic>{
      ...row,
      'mastery': kMistakeMasteryPending,
      'review_stage': 0,
      'review_date': popYmd(now),
    };

Map<String, int> mistakeCounts(
  List<Map<String, dynamic>> mistakes,
  DateTime now,
) {
  var pending = 0;
  var mastered = 0;
  var due = 0;
  for (final m in mistakes) {
    if (normalizeMistakeMastery(m['mastery']) == kMistakeMasteryMastered) {
      mastered++;
    } else {
      pending++;
      if (mistakeIsDue(m, now)) due++;
    }
  }
  return <String, int>{
    'all': mistakes.length,
    'pending': pending,
    'mastered': mastered,
    'due': due,
  };
}

List<Map<String, dynamic>> filterMistakes(
  List<Map<String, dynamic>> mistakes, {
  String mastery = '',
  String subject = '',
  String query = '',
}) {
  final q = query.trim().toLowerCase();
  return mistakes.where((m) {
    if (mastery.isNotEmpty &&
        mastery != 'all' &&
        normalizeMistakeMastery(m['mastery']) != mastery) {
      return false;
    }
    if (subject.isNotEmpty) {
      final subj = (m['subject'] ?? '').toString();
      final course = (m['course_name'] ?? '').toString();
      final courseId = (m['course_id'] ?? '').toString();
      if (subject != subj && subject != course && subject != courseId) {
        return false;
      }
    }
    if (q.isEmpty) return true;
    final hay =
        '${m['subject'] ?? ''} ${m['course_name'] ?? ''} ${m['question'] ?? ''} ${m['wrong_answer'] ?? ''} ${m['reason'] ?? ''} ${m['correct_answer'] ?? ''} ${mistakeTags(m['tags']).join(' ')}'
            .toLowerCase();
    return hay.contains(q);
  }).toList(growable: false);
}

String mistakeDueLabel(Map<String, dynamic> row, DateTime now) {
  if (normalizeMistakeMastery(row['mastery']) == kMistakeMasteryMastered) {
    return '已掌握';
  }
  final review = popParseDate(row['review_date']);
  if (review == null) return '待安排复习';
  final diff = popDaysBetween(now, review);
  if (diff < 0) return '已到期 ${-diff} 天';
  if (diff == 0) return '今日需复习';
  return '下次复习 ${popYmd(review)}（$diff 天后）';
}

// ---------------------------------------------------------------------------
// 工作与提醒：发薪日 / 信用卡 / 余额 / 通勤 / 限行
// ---------------------------------------------------------------------------

const String kWorkKindPayday = 'payday';
const String kWorkKindCreditCard = 'credit_card';
const String kWorkKindUtility = 'utility';
const String kWorkKindCommute = 'commute';
const String kWorkKindTrafficRestriction = 'traffic_restriction';

const Map<String, String> kWorkReminderKindLabels = <String, String>{
  kWorkKindPayday: '发薪日',
  kWorkKindCreditCard: '信用卡周期',
  kWorkKindUtility: '话费/水电燃气余额',
  kWorkKindCommute: '通勤提醒',
  kWorkKindTrafficRestriction: '限行提醒',
};

const Map<String, String> kUtilityTypeLabels = <String, String>{
  'phone': '手机话费',
  'water': '水费',
  'electric': '电费',
  'gas': '燃气费',
};

String workReminderKindLabel(dynamic raw) {
  final k = (raw ?? '').toString().trim();
  return kWorkReminderKindLabels[k] ?? kWorkReminderKindLabels[kWorkKindPayday]!;
}

String utilityTypeLabel(dynamic raw) {
  final k = (raw ?? '').toString().trim();
  return kUtilityTypeLabels[k] ?? kUtilityTypeLabels['phone']!;
}

int popDaysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// 某月按 dayOfMonth 取日期，超过月末则夹到月末（如 31 → 2 月 28/29 日）。
DateTime popClampedMonthlyDate(int year, int month, int dayOfMonth) {
  final day = dayOfMonth.clamp(1, 31);
  final max = popDaysInMonth(year, month);
  return DateTime(year, month, day > max ? max : day);
}

/// 下一次「每月第 dayOfMonth 日」（含今天；已过则下月，月末自动夹取）。
DateTime nextMonthlyOccurrence(int dayOfMonth, DateTime now) {
  final today = popDateOnly(now);
  var candidate = popClampedMonthlyDate(today.year, today.month, dayOfMonth);
  if (candidate.isBefore(today)) {
    final nextMonth = DateTime(today.year, today.month + 1, 1);
    candidate =
        popClampedMonthlyDate(nextMonth.year, nextMonth.month, dayOfMonth);
  }
  return candidate;
}

/// 本月/上次已过的「每月第 dayOfMonth 日」（用于卡片提示）。
DateTime currentMonthOccurrence(int dayOfMonth, DateTime now) =>
    popClampedMonthlyDate(now.year, now.month, dayOfMonth);

const String kTrafficRestrictionPresetTailPairId = 'tail_pair';
const String kTrafficRestrictionPresetManual = 'manual';
const String kTrafficRestrictionPresetNone = 'none';

const Map<String, String> kTrafficRestrictionPresetLabels = <String, String>{
  kTrafficRestrictionPresetTailPairId: '示例：尾号分组（周一 1/6、周二 2/7…周五 5/0）',
  kTrafficRestrictionPresetManual: '手动映射（1=1,6;2=2,7 …）',
  kTrafficRestrictionPresetNone: '不启用规则',
};

/// 示例尾号分组（非某城市实时政策，仅作可修改的初始示例）。
const Map<int, List<String>> kTrafficRestrictionPresetTailPair =
    <int, List<String>>{
  1: <String>['1', '6'],
  2: <String>['2', '7'],
  3: <String>['3', '8'],
  4: <String>['4', '9'],
  5: <String>['5', '0'],
};

/// 解析手动限行映射：支持 `1=1,6;2=2,7` 或 `{1: '1,6'}`。
Map<int, Set<String>> parseTrafficRestrictionRules(dynamic raw) {
  final out = <int, Set<String>>{};
  void addRule(String weekdayRaw, dynamic digitsRaw) {
    final wd = int.tryParse(weekdayRaw.trim());
    if (wd == null || wd < 1 || wd > 7) return;
    final set = out.putIfAbsent(wd, () => <String>{});
    void addDigits(String s) {
      for (final part in s.split(RegExp(r'[^0-9]+'))) {
        if (part.isEmpty) continue;
        set.add(part[part.length - 1]);
      }
    }

    if (digitsRaw is List) {
      for (final d in digitsRaw) {
        addDigits(d.toString());
      }
    } else if (digitsRaw != null) {
      addDigits(digitsRaw.toString());
    }
  }

  if (raw is Map) {
    raw.forEach((k, v) => addRule(k.toString(), v));
  } else if (raw is String && raw.trim().isNotEmpty) {
    for (final part in raw.split(RegExp(r'[;；\n]+'))) {
      final idx = part.indexOf(RegExp(r'[=:：]'));
      if (idx <= 0) continue;
      addRule(part.substring(0, idx), part.substring(idx + 1));
    }
  }
  out.removeWhere((_, v) => v.isEmpty);
  return out;
}

String? plateLastDigit(String plate) {
  final s = plate.trim().toUpperCase();
  if (s.isEmpty) return null;
  final matches = RegExp(r'\d').allMatches(s).toList();
  if (matches.isEmpty) return null;
  return matches.last.group(0);
}

Map<int, Set<String>> trafficRestrictionRules(Map<String, dynamic> row) {
  final manual = parseTrafficRestrictionRules(row['rules']);
  if (manual.isNotEmpty) return manual;
  final preset = (row['preset'] ?? kTrafficRestrictionPresetTailPairId).toString();
  if (preset == kTrafficRestrictionPresetTailPairId) {
    return <int, Set<String>>{
      for (final e in kTrafficRestrictionPresetTailPair.entries)
        e.key: e.value.toSet(),
    };
  }
  return <int, Set<String>>{};
}

class TrafficRestrictionToday {
  const TrafficRestrictionToday({
    required this.restricted,
    required this.restrictedNow,
    required this.city,
    required this.plate,
    required this.digit,
    required this.weekday,
    required this.windowLabel,
    required this.withinWindow,
  });

  /// 今天是否属于限行日（按尾号 + 周几映射）。
  final bool restricted;

  /// 今天限行且当前时刻在限行时段内。
  final bool restrictedNow;
  final String city;
  final String plate;
  final String? digit;
  final int weekday;
  final String windowLabel;
  final bool withinWindow;
}

TrafficRestrictionToday trafficRestrictionToday(
  Map<String, dynamic> row,
  DateTime now,
) {
  final city = (row['city'] ?? '').toString().trim();
  final plate = (row['plate'] ?? row['plate_no'] ?? '').toString().trim();
  final digit = plateLastDigit(plate);
  final rules = trafficRestrictionRules(row);
  final restrictedDay =
      digit != null && (rules[now.weekday]?.contains(digit) ?? false);
  final start = popParseHm(row['start_time']) ?? (7 * 60);
  final end = popParseHm(row['end_time']) ?? (20 * 60);
  final cur = now.hour * 60 + now.minute;
  final within = cur >= start && cur < end;
  return TrafficRestrictionToday(
    restricted: restrictedDay,
    restrictedNow: restrictedDay && within,
    city: city,
    plate: plate,
    digit: digit,
    weekday: now.weekday,
    windowLabel: '${popHm(start)}-${popHm(end)}',
    withinWindow: within,
  );
}

class UtilityBalanceStatus {
  const UtilityBalanceStatus({
    required this.balance,
    required this.threshold,
    required this.low,
    required this.lastRecordedAt,
  });

  final double balance;
  final double threshold;
  final bool low;
  final DateTime? lastRecordedAt;
}

UtilityBalanceStatus utilityBalanceStatus(Map<String, dynamic> row) {
  final balance = _num(row['balance']);
  final threshold = _num(row['threshold']);
  return UtilityBalanceStatus(
    balance: balance,
    threshold: threshold,
    low: threshold > 0 && balance <= threshold,
    lastRecordedAt: popParseDate(row['last_recorded_at']),
  );
}

String utilityManualRecordLabel(Map<String, dynamic> row) {
  final d = popParseDate(row['last_recorded_at']);
  return d == null
      ? '手工记录 · 记录时间未填'
      : '手工记录 · 记录于 ${popYmd(d)}';
}

List<int> commuteWeekdays(Map<String, dynamic> row) {
  final raw = row['weekdays'];
  final out = <int>[];
  if (raw is List) {
    for (final v in raw) {
      final n = _intOf(v);
      if (n >= 1 && n <= 7 && !out.contains(n)) out.add(n);
    }
  } else if (raw is String && raw.trim().isNotEmpty) {
    for (final part in raw.split(RegExp(r'[^0-9]+'))) {
      final n = int.tryParse(part);
      if (n != null && n >= 1 && n <= 7 && !out.contains(n)) out.add(n);
    }
  }
  if (out.isEmpty) return List<int>.unmodifiable(<int>[1, 2, 3, 4, 5, 6, 7]);
  out.sort();
  return out;
}

String commuteWeekdayLabel(List<int> days) {
  if (days.length >= 7) return '每天';
  const labels = <String>['一', '二', '三', '四', '五', '六', '日'];
  return days.map((d) => '周${labels[((d - 1) % 7 + 7) % 7]}').join('、');
}

class CommuteStatus {
  const CommuteStatus({
    required this.departTime,
    required this.minutesUntil,
    required this.route,
  });

  final String departTime;
  final int minutesUntil;
  final String route;
}

/// 今天通勤是否临近出发（限定在 `withinMinutes` 内）；不在今天/已过/非通勤日返回 null。
CommuteStatus? commuteStatusToday(
  Map<String, dynamic> row,
  DateTime now, {
  int withinMinutes = 60,
}) {
  final depart = popParseHm(row['depart_time']);
  if (depart == null) return null;
  if (!commuteWeekdays(row).contains(now.weekday)) return null;
  final cur = now.hour * 60 + now.minute;
  final diff = depart - cur;
  if (diff < 0 || diff > withinMinutes) return null;
  return CommuteStatus(
    departTime: popHm(depart),
    minutesUntil: diff,
    route: (row['route'] ?? row['notes'] ?? '').toString().trim(),
  );
}

String workReminderSummary(Map<String, dynamic> row, DateTime now) {
  final name = (row['name'] ?? '').toString().trim();
  final kind = (row['kind'] ?? '').toString().trim();
  switch (kind) {
    case kWorkKindPayday:
      final day = _intOf(row['day_of_month']);
      if (day <= 0) return '未设置发薪日';
      final next = nextMonthlyOccurrence(day, now);
      final left = popDaysBetween(now, next);
      return '每月 $day 日发薪 · 下次 ${popYmd(next)}（${left == 0 ? '今天' : '$left 天后'}）';
    case kWorkKindCreditCard:
      final billDay = _intOf(row['bill_day']);
      final dueDay = _intOf(row['due_day']);
      final limit = _num(row['credit_limit']);
      final parts = <String>[
        if (billDay > 0) '账单日 每月 $billDay 日',
        if (dueDay > 0) '还款日 每月 $dueDay 日',
        if (limit > 0) '额度 ¥${_money(limit)}',
      ];
      if (parts.isEmpty) return '未设置账单日/还款日';
      final due = dueDay > 0 ? nextMonthlyOccurrence(dueDay, now) : null;
      final tail = due == null
          ? ''
          : ' · 下次还款 ${popYmd(due)}（${popDaysBetween(now, due)} 天后）';
      return '${parts.join(' · ')}$tail';
    case kWorkKindUtility:
      final st = utilityBalanceStatus(row);
      final label = name.isEmpty ? utilityTypeLabel(row['utility_type']) : name;
      return '$label 余额 ¥${_money(st.balance)} · 预警 ¥${_money(st.threshold)} · ${utilityManualRecordLabel(row)}';
    case kWorkKindCommute:
      final t = popParseHm(row['depart_time']);
      final days = commuteWeekdayLabel(commuteWeekdays(row));
      final route = (row['route'] ?? '').toString().trim();
      if (t == null) return '未设置出发时间';
      return '$days ${popHm(t)} 出发${route.isEmpty ? '' : ' · $route'}';
    case kWorkKindTrafficRestriction:
      final st = trafficRestrictionToday(row, now);
      final rules = trafficRestrictionRules(row);
      final ruleText = rules.isEmpty
          ? '未配置限行映射'
          : [
              for (final wd in rules.keys.toList()..sort())
                '周${'一二三四五六日'[wd - 1]}=${(rules[wd]!.toList()..sort()).join('/')}',
            ].join(' ');
      return '${st.city.isEmpty ? '' : '${st.city} · '}${st.plate}（尾号 ${st.digit ?? '?'}）· ${st.windowLabel} · $ruleText';
    default:
      return name.isEmpty ? '未命名提醒' : name;
  }
}

/// 本轮「需要留意」的工作/生活提醒（发薪、信用卡、余额、通勤、限行）。
class WorkReminderAlert {
  const WorkReminderAlert({
    required this.id,
    required this.kind,
    required this.text,
    required this.priority,
    this.daysLeft,
  });

  final String id;
  final String kind;
  final String text;
  final int priority;
  final int? daysLeft;
}

List<WorkReminderAlert> workReminderAlerts(
  List<Map<String, dynamic>> reminders, {
  required DateTime now,
}) {
  final out = <WorkReminderAlert>[];
  for (final r in reminders) {
    final id = (r['id'] ?? '').toString();
    final name = (r['name'] ?? '').toString().trim();
    final kind = (r['kind'] ?? '').toString().trim();
    switch (kind) {
      case kWorkKindPayday:
        final day = _intOf(r['day_of_month']);
        if (day <= 0) continue;
        final next = nextMonthlyOccurrence(day, now);
        final left = popDaysBetween(now, next);
        if (left >= 0 && left <= 1) {
          out.add(WorkReminderAlert(
            id: '$id-payday',
            kind: kind,
            text:
                '${name.isEmpty ? '发薪日' : name}${left == 0 ? ' 今天' : ' 明天'}（${popYmd(next)}）',
            priority: 60,
            daysLeft: left,
          ));
        }
      case kWorkKindCreditCard:
        final label = name.isEmpty ? '信用卡' : name;
        final billDay = _intOf(r['bill_day']);
        if (billDay > 0) {
          final bill = nextMonthlyOccurrence(billDay, now);
          if (popDaysBetween(now, bill) == 0) {
            out.add(WorkReminderAlert(
              id: '$id-bill',
              kind: kind,
              text: '$label 今天账单日（${popYmd(bill)}）',
              priority: 70,
              daysLeft: 0,
            ));
          }
        }
        final dueDay = _intOf(r['due_day']);
        if (dueDay > 0) {
          final due = nextMonthlyOccurrence(dueDay, now);
          final left = popDaysBetween(now, due);
          if (left <= 3) {
            out.add(WorkReminderAlert(
              id: '$id-due',
              kind: kind,
              text: '$label ${left == 0 ? '今天还款' : '$left 天后还款'}（${popYmd(due)}）',
              priority: left == 0 ? 87 : 82,
              daysLeft: left,
            ));
          }
        }
      case kWorkKindUtility:
        final st = utilityBalanceStatus(r);
        if (st.low) {
          final label = name.isEmpty ? utilityTypeLabel(r['utility_type']) : name;
          out.add(WorkReminderAlert(
            id: '$id-utility',
            kind: kind,
            text:
                '$label 余额 ¥${_money(st.balance)} 已低于预警 ¥${_money(st.threshold)}（${utilityManualRecordLabel(r)}）',
            priority: 72,
          ));
        }
      case kWorkKindCommute:
        final st = commuteStatusToday(r, now);
        if (st != null) {
          out.add(WorkReminderAlert(
            id: '$id-commute',
            kind: kind,
            text:
                '通勤提醒：${st.departTime} 出发${name.isEmpty ? '' : ' · $name'}${st.route.isEmpty ? '' : '（${st.route}）'}',
            priority: 62,
            daysLeft: 0,
          ));
        }
      case kWorkKindTrafficRestriction:
        final st = trafficRestrictionToday(r, now);
        if (st.restricted) {
          out.add(WorkReminderAlert(
            id: '$id-traffic',
            kind: kind,
            text:
                '今日限行：${st.city.isEmpty ? '' : '${st.city} '}${st.plate}（尾号 ${st.digit}）${st.windowLabel}',
            priority: 78,
            daysLeft: 0,
          ));
        }
    }
  }
  out.sort((a, b) {
    final p = b.priority.compareTo(a.priority);
    return p != 0 ? p : a.id.compareTo(b.id);
  });
  return out;
}

// ---------------------------------------------------------------------------
// 车辆手工违章 / 到期交接
// ---------------------------------------------------------------------------

const String kViolationSourceManual = 'manual';

bool violationHandled(Map<String, dynamic> row) => _truthy(row['handled']);

String violationHandledLabel(Map<String, dynamic> row) =>
    violationHandled(row) ? '已处理' : '未处理';

/// 手工违章必须显示记录时间；无授权查询源时不得伪装成实时数据。
String manualViolationRecordedLabel(Map<String, dynamic> row) {
  final d = popParseDate(row['recorded_at']);
  if (d == null) return '手工记录 · 记录时间未填';
  return '手工记录 · 记录于 ${popDateTimeLabel(d)}';
}

String violationSummary(Map<String, dynamic> row) {
  final parts = <String>[];
  final occurred = popParseDate(row['occurred_at']);
  if (occurred != null) parts.add('违章时间 ${popDateTimeLabel(occurred)}');
  final location = (row['location'] ?? '').toString().trim();
  if (location.isNotEmpty) parts.add(location);
  final reason = (row['reason'] ?? '').toString().trim();
  if (reason.isNotEmpty) parts.add(reason);
  final points = _intOf(row['points']);
  if (points > 0) parts.add('扣 $points 分');
  final fine = _num(row['fine']);
  if (fine > 0) parts.add('罚款 ¥${_money(fine)}');
  return parts.join(' · ');
}

const String kHandoverTypeRental = 'rental';
const String kHandoverTypeInsurance = 'insurance';
const String kHandoverTypeVehicle = 'vehicle';
const String kHandoverTypeSubscription = 'subscription';
const String kHandoverTypeOther = 'other';

const Map<String, String> kHandoverTypeLabels = <String, String>{
  kHandoverTypeRental: '租房合同',
  kHandoverTypeInsurance: '保单',
  kHandoverTypeVehicle: '车辆',
  kHandoverTypeSubscription: '订阅',
  kHandoverTypeOther: '其他',
};

String handoverTypeLabel(dynamic raw) {
  final t = (raw ?? '').toString().trim();
  return kHandoverTypeLabels[t] ?? kHandoverTypeLabels[kHandoverTypeOther]!;
}

bool handoverCompleted(Map<String, dynamic> row) => _truthy(row['completed']);

int handoverRemindDays(Map<String, dynamic> row) =>
    ((row['remind_days_before'] as num?)?.toInt() ?? 14).clamp(1, 365);

int? handoverDaysLeft(Map<String, dynamic> row, DateTime now) {
  final due = popParseDate(row['due_date']);
  if (due == null) return null;
  return popDaysBetween(now, due);
}

bool handoverIsDue(Map<String, dynamic> row, DateTime now) {
  if (handoverCompleted(row)) return false;
  final left = handoverDaysLeft(row, now);
  if (left == null) return false;
  return left <= handoverRemindDays(row);
}

String handoverDueLabel(Map<String, dynamic> row, DateTime now) {
  if (handoverCompleted(row)) return '已完成';
  final left = handoverDaysLeft(row, now);
  if (left == null) return '未设置到期日';
  if (left < 0) return '已到期 ${-left} 天';
  if (left == 0) return '今天到期';
  return '$left 天后到期';
}

String handoverChecklistSummary(Map<String, dynamic> row) {
  final parts = <String>[];
  final who = (row['assignee'] ?? '').toString().trim();
  if (who.isNotEmpty) parts.add('交接给 $who');
  final contact = (row['contact'] ?? '').toString().trim();
  if (contact.isNotEmpty) parts.add('联系 $contact');
  final loc = (row['document_location'] ?? '').toString().trim();
  if (loc.isNotEmpty) parts.add('资料位置 $loc');
  final notes = (row['notes'] ?? '').toString().trim();
  if (notes.isNotEmpty) parts.add(notes);
  return parts.join(' · ');
}

String handoverHintText(Map<String, dynamic> row, DateTime now) {
  final title = (row['title'] ?? '').toString().trim();
  final typeLabel = handoverTypeLabel(row['target_type']);
  final due = handoverDueLabel(row, now);
  final checklist = handoverChecklistSummary(row);
  return '${title.isEmpty ? typeLabel : title} $due${checklist.isEmpty ? '' : ' · $checklist'}';
}

// ---------------------------------------------------------------------------
// 考试日程与作业复合指令
// ---------------------------------------------------------------------------

const List<String> kSubjectKeywords = <String>[
  '高数',
  '线代',
  '概率',
  '数学',
  '语文',
  '英语',
  '物理',
  '化学',
  '生物',
  '历史',
  '地理',
  '政治',
  '道法',
  '科学',
  '编程',
  '计算机',
  '体育',
  '音乐',
  '美术',
];

class CompoundTaskDraft {
  const CompoundTaskDraft({
    required this.raw,
    required this.title,
    required this.kind,
    required this.subject,
    required this.courseId,
    required this.dueDate,
    required this.dueTime,
    required this.note,
  });

  final String raw;
  final String title;

  /// homework / exam。
  final String kind;
  final String subject;
  final String courseId;
  final String? dueDate;
  final String? dueTime;
  final String note;

  bool get isExam => kind == 'exam';

  /// 考试必须有日期，缺日期时确认添加会跳过。
  bool get needsDate => isExam && (dueDate == null || dueDate!.isEmpty);

  String get kindLabel => isExam ? '考试' : '作业';
}

int _weekdayFromToken(String token) {
  switch (token) {
    case '一':
    case '1':
      return 1;
    case '二':
    case '2':
      return 2;
    case '三':
    case '3':
      return 3;
    case '四':
    case '4':
      return 4;
    case '五':
    case '5':
      return 5;
    case '六':
    case '6':
      return 6;
    case '日':
    case '天':
    case '7':
      return 7;
  }
  return 1;
}

DateTime _mondayOfWeek(DateTime day) =>
    DateTime(day.year, day.month, day.day - (day.weekday - 1));

DateTime? _resolveWeekday(
  String? prefix,
  String token,
  DateTime today,
) {
  final wd = _weekdayFromToken(token);
  switch (prefix) {
    case '下下':
      return _mondayOfWeek(today).add(Duration(days: 14 + wd - 1));
    case '下':
      return _mondayOfWeek(today).add(Duration(days: 7 + wd - 1));
    case '本周':
    case '本':
    case '这周':
    case '这':
      var d = _mondayOfWeek(today).add(Duration(days: wd - 1));
      if (d.isBefore(today)) d = d.add(const Duration(days: 7));
      return d;
    default:
      final offset = (wd - today.weekday + 7) % 7;
      return today.add(Duration(days: offset));
  }
}

/// 复合指令解析：支持「明天交数学作业和英语单词」、多行粘贴、周几/下周三/M月D日。
///
/// 规则：
/// - 按换行、分号、句号拆句；句内按「和 / 、 / 以及」拆成多项，后续项继承本句已出现的日期；
/// - 识别考试关键词（考试/测验/期中/期末/补考/小测/模考/测试）归为 exam，其余为 homework；
/// - 课程优先匹配传入的 [courses] 名称，其次匹配常见学科关键词；
/// - 解析不到日期则 dueDate 为空（作业允许无期限；考试在确认时提示补日期）。
List<CompoundTaskDraft> parseCompoundTasks(
  String input, {
  DateTime? now,
  List<Map<String, dynamic>> courses = const <Map<String, dynamic>>[],
}) {
  final today = popDateOnly(now ?? DateTime.now());
  final out = <CompoundTaskDraft>[];

  final clauses = input.split(RegExp(r'[\n；;。]+'));
  for (final clauseRaw in clauses) {
    final clause = clauseRaw.trim();
    if (clause.isEmpty) continue;
    String? carryDate;
    final parts = clause.split(RegExp(r'\s*(?:和|以及|、|,|，)\s*'));
    for (final partRaw in parts) {
      final part = partRaw.trim();
      if (part.isEmpty) continue;
      var rest = part;
      String? dateFound;

      final absMatch =
          RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(rest);
      final mdMatch = RegExp(r'(\d{1,2})月(\d{1,2})[日号]').firstMatch(rest);
      final slashMatch =
          RegExp(r'(?<!\d)(\d{1,2})/(\d{1,2})(?!\d)').firstMatch(rest);
      final relMatch =
          RegExp(r'(大后天|后天|明天|明日|今天|今日)').firstMatch(rest);
      final weekMatch =
          RegExp(r'(下下|下|本周|本|这周|这)?(?:周|星期|礼拜)([一二三四五六日天1-7])')
              .firstMatch(rest);

      DateTime? parsed;
      RegExpMatch? used;
      if (absMatch != null) {
        final y = int.parse(absMatch.group(1)!);
        final mo = int.parse(absMatch.group(2)!);
        final d = int.parse(absMatch.group(3)!);
        final dt = DateTime(y, mo, d);
        if (dt.year == y && dt.month == mo && dt.day == d) {
          parsed = dt;
          used = absMatch;
        }
      } else if (mdMatch != null) {
        final mo = int.parse(mdMatch.group(1)!);
        final d = int.parse(mdMatch.group(2)!);
        if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) {
          var dt = DateTime(today.year, mo, d);
          if (dt.month == mo && dt.day == d) {
            if (dt.isBefore(today)) dt = DateTime(today.year + 1, mo, d);
            if (dt.month == mo && dt.day == d) {
              parsed = dt;
              used = mdMatch;
            }
          }
        }
        // 类似 12/25 的写法和 12月25日 冲突，吃掉无效匹配避免留在标题里。
        used ??= mdMatch;
      } else if (slashMatch != null) {
        final mo = int.parse(slashMatch.group(1)!);
        final d = int.parse(slashMatch.group(2)!);
        if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) {
          var dt = DateTime(today.year, mo, d);
          if (dt.month == mo && dt.day == d) {
            if (dt.isBefore(today)) dt = DateTime(today.year + 1, mo, d);
            if (dt.month == mo && dt.day == d) {
              parsed = dt;
              used = slashMatch;
            }
          }
        }
        used ??= slashMatch;
      } else if (relMatch != null) {
        final word = relMatch.group(1)!;
        final offset = switch (word) {
          '大后天' => 3,
          '后天' => 2,
          '明天' || '明日' => 1,
          _ => 0,
        };
        parsed = today.add(Duration(days: offset));
        used = relMatch;
      } else if (weekMatch != null) {
        parsed = _resolveWeekday(weekMatch.group(1), weekMatch.group(2)!, today);
        used = weekMatch;
      }

      if (used != null) {
        rest = rest.replaceRange(used.start, used.end, ' ').trim();
        if (parsed != null) dateFound = popYmd(popDateOnly(parsed));
      }
      final dueDate = dateFound ?? carryDate;
      if (dateFound != null) carryDate = dateFound;

      String? dueTime;
      final timeMatch = RegExp(r'(\d{1,2})[:：](\d{2})').firstMatch(rest);
      if (timeMatch != null) {
        final h = int.parse(timeMatch.group(1)!);
        final mi = int.parse(timeMatch.group(2)!);
        if (h >= 0 && h <= 23 && mi >= 0 && mi <= 59) {
          dueTime = '${popTwo(h)}:${popTwo(mi)}';
          rest = rest.replaceRange(timeMatch.start, timeMatch.end, ' ').trim();
        }
      }

      final isExam = RegExp(r'(考试|测验|期中|期末|补考|小测|模考|测试|四六级|考研|等级考)')
          .hasMatch(rest);

      var subject = '';
      var courseId = '';
      for (final c in courses) {
        final name = (c['name'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        if (rest.contains(name)) {
          subject = name;
          courseId = (c['id'] ?? '').toString();
          break;
        }
      }
      if (subject.isEmpty) {
        for (final kw in kSubjectKeywords) {
          if (rest.contains(kw)) {
            subject = kw;
            break;
          }
        }
        if (subject.isNotEmpty) {
          for (final c in courses) {
            final name = (c['name'] ?? '').toString().trim();
            if (name.isNotEmpty && name.contains(subject)) {
              courseId = (c['id'] ?? '').toString();
              subject = name;
              break;
            }
          }
        }
      }

      var title = rest.replaceAll(RegExp(r'\s+'), ' ').trim();
      title = title.replaceFirst(
        RegExp(r'^(请|需要|要|记得|准备|今晚|明早)+'),
        '',
      );
      title = title.replaceFirst(
        RegExp(r'^(交|提交|做|写|完成|复习|背诵|抄写|看|布置)(一下)?'),
        '',
      );
      title = title.replaceFirst(RegExp(r'^的'), '').trim();
      title = title.replaceAll(RegExp(r'^(和|以及|、|,|，)'), '').trim();
      if (title.isEmpty) {
        if (subject.isEmpty) {
          title = isExam ? '考试' : '作业';
        } else {
          title = isExam ? '$subject考试' : '$subject作业';
        }
      }

      out.add(CompoundTaskDraft(
        raw: part,
        title: title,
        kind: isExam ? 'exam' : 'homework',
        subject: subject,
        courseId: courseId,
        dueDate: dueDate,
        dueTime: dueTime,
        note: '',
      ));
    }
  }
  return out;
}

class StudentScheduleEntry {
  const StudentScheduleEntry({
    required this.id,
    required this.title,
    required this.kind,
    required this.courseName,
    required this.date,
    required this.daysLeft,
    required this.overdue,
    this.notes = '',
  });

  final String id;
  final String title;

  /// exam / homework。
  final String kind;
  final String courseName;
  final DateTime? date;
  final int? daysLeft;
  final bool overdue;
  final String notes;

  String get kindLabel => kind == 'exam' ? '考试' : '作业';

  String get dateLabel => date == null ? '日期待定' : popYmd(date!);

  String get countdownLabel {
    final d = daysLeft;
    if (d == null) return '';
    if (d < 0) return '已过期 ${-d} 天';
    if (d == 0) return '今天';
    return '$d 天后';
  }
}

/// 是否属于当前成员：课程严格按 owner_id == 当前成员（本人为空不把任何课程当本人）。
bool populationIsOwnCourse(Map<String, dynamic> course, String? myId) {
  final me = (myId ?? '').trim();
  if (me.isEmpty) return false;
  final owner = (course['owner_id'] ?? '').toString().trim();
  return owner == me;
}

/// 统一日程：本人考试 + 本人待提交作业，按日期升序。
///
/// 课程名只用本人课程解析；他人课程不会进入名单。
List<StudentScheduleEntry> buildStudentScheduleEntries({
  required List<Map<String, dynamic>> exams,
  required List<Map<String, dynamic>> homework,
  required List<Map<String, dynamic>> courses,
  required DateTime now,
  String? myId,
  int withinDays = 60,
}) {
  final today = popDateOnly(now);
  final courseNames = <String, String>{};
  for (final c in courses) {
    if (!populationIsOwnCourse(c, myId)) continue;
    final id = (c['id'] ?? '').toString().trim();
    if (id.isEmpty) continue;
    courseNames[id] = (c['name'] ?? '').toString().trim();
  }

  bool includeRow(Map<String, dynamic> row) {
    final owner = (row['owner_id'] ?? '').toString().trim();
    if (owner.isEmpty) return true; // 本机乐观新增/无归属旧数据
    final me = (myId ?? '').trim();
    if (me.isEmpty) return false;
    return owner == me;
  }

  final out = <StudentScheduleEntry>[];
  for (final e in exams) {
    if (!includeRow(e)) continue;
    final d = popParseDate(e['exam_date']);
    if (d == null) continue;
    final day = popDateOnly(d);
    final diff = popDaysBetween(today, day);
    if (diff < 0 || diff > withinDays) continue;
    final name = (e['name'] ?? '').toString().trim();
    out.add(StudentScheduleEntry(
      id: 'exam-${e['id'] ?? out.length}',
      title: name.isEmpty ? '考试' : name,
      kind: 'exam',
      courseName: '',
      date: day,
      daysLeft: diff,
      overdue: false,
      notes: (e['notes'] ?? '').toString().trim(),
    ));
  }
  for (final h in homework) {
    if (!includeRow(h)) continue;
    final item = HomeworkItem.fromRow(h, courseNames: courseNames);
    if (item.status != kHomeworkStatusPending) continue;
    final due = item.dueAt;
    if (due == null) continue;
    final day = popDateOnly(due);
    final diff = popDaysBetween(today, day);
    if (diff < -7 || diff > withinDays) continue;
    out.add(StudentScheduleEntry(
      id: 'homework-${item.id.isEmpty ? out.length : item.id}',
      title: item.title.isEmpty ? '未命名作业' : item.title,
      kind: 'homework',
      courseName: item.courseName,
      date: day,
      daysLeft: diff,
      overdue: diff < 0 && item.isOverdueAt(now),
    ));
  }
  out.sort((a, b) {
    final ad = a.date;
    final bd = b.date;
    if (ad != null && bd != null) {
      final c = ad.compareTo(bd);
      if (c != 0) return c;
    }
    final k = a.kind.compareTo(b.kind);
    return k != 0 ? k : a.title.compareTo(b.title);
  });
  return out;
}

// ---------------------------------------------------------------------------
// 跨夜班只计一次 / 家庭忙闲授权可见
// ---------------------------------------------------------------------------

/// 区间内班次总时长（分钟）：同一班次（同模板、同归属日、同起止）只计一次，
/// 跨夜班按实际起止裁剪，不会在两天重复累计。
int shiftMinutesCountedOnce(
  Iterable<ShiftOccurrence> occurrences, {
  required DateTime from,
  required DateTime to,
}) {
  if (!to.isAfter(from)) return 0;
  final seen = <String>{};
  var total = 0;
  for (final o in occurrences) {
    final identity =
        '${o.templateId}|${o.date}|${o.start.toIso8601String()}|${o.end.toIso8601String()}';
    if (!seen.add(identity)) continue;
    final start = o.start.isBefore(from) ? from : o.start;
    final end = o.end.isAfter(to) ? to : o.end;
    if (end.isAfter(start)) total += end.difference(start).inMinutes;
  }
  return total;
}

/// 家庭只看本人允许的忙闲：未授权（shareAllowed=false）时对家人返回空列表。
List<ShiftOccurrence> familyVisibleBusyFree({
  required bool shareAllowed,
  required List<ShiftOccurrence> ownOccurrences,
}) {
  if (!shareAllowed) return const <ShiftOccurrence>[];
  return List<ShiftOccurrence>.unmodifiable(ownOccurrences);
}

bool busyFreeShareAllowed(Map<String, dynamic>? pref) {
  if (pref == null) return false;
  return _truthy(pref['allowed']);
}

// ---------------------------------------------------------------------------
// 「需要留意」汇总
// ---------------------------------------------------------------------------

List<ProactiveHint> _sortHints(List<ProactiveHint> input) {
  final indexed = input.asMap().entries.toList()
    ..sort((a, b) {
      final p = b.value.priority.compareTo(a.value.priority);
      return p != 0 ? p : a.key.compareTo(b.key);
    });
  return indexed.map((e) => e.value).toList(growable: false);
}

/// 人群功能新增提醒：错题复习 / 工作提醒 / 到期交接 / 手工违章未处理。
List<ProactiveHint> buildPopulationHints({
  required DateTime now,
  List<Map<String, dynamic>> mistakes = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> workReminders = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> handoverNotes = const <Map<String, dynamic>>[],
  List<Map<String, dynamic>> vehicleViolations =
      const <Map<String, dynamic>>[],
}) {
  final out = <ProactiveHint>[];

  final due = dueMistakes(mistakes, now);
  if (due.isNotEmpty) {
    out.add(ProactiveHint(
      id: 'mistakes-due',
      kind: 'mistake',
      text: '错题本有 ${due.length} 道到期待复习，记得回顾',
      priority: 68,
      actionKey: 'mistake_book',
    ));
  }

  for (final a in workReminderAlerts(workReminders, now: now)) {
    out.add(ProactiveHint(
      id: 'work-${a.id}',
      kind: 'work',
      text: a.text,
      priority: a.priority,
      actionKey: 'work_reminders',
    ));
  }

  for (final h in handoverNotes) {
    if (!handoverIsDue(h, now)) continue;
    final left = handoverDaysLeft(h, now) ?? 0;
    out.add(ProactiveHint(
      id: 'handover-${h['id'] ?? h['title'] ?? left}',
      kind: 'handover',
      text: '交接提醒：${handoverHintText(h, now)}',
      priority: left < 0 ? 86 : 70,
      actionKey: 'handover_notes',
    ));
  }

  final unhandled =
      vehicleViolations.where((v) => !violationHandled(v)).toList(growable: false);
  if (unhandled.isNotEmpty) {
    out.add(ProactiveHint(
      id: 'violation-unhandled',
      kind: 'violation',
      text:
          '有 ${unhandled.length} 条手工登记的违章未处理（未配置授权查询源，按记录时间手工更新）',
      priority: 65,
      actionKey: 'vehicle_violations',
    ));
  }

  return _sortHints(out);
}

/// 合并既有提醒与人群功能提醒，按 priority 降序稳定排序。
List<ProactiveHint> mergeProactiveHints(
  Iterable<ProactiveHint> base,
  Iterable<ProactiveHint> extra,
) =>
    _sortHints(<ProactiveHint>[...base, ...extra]);
