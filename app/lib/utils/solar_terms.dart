/// 二十四节气与中国法定节日（农历/节气动态生成）—— 纯 Dart，无 Flutter 依赖。
///
/// - 节气使用低精度太阳视黄经天文公式（Meeus 低精度算法，误差约数分钟）按北京时间（UTC+8）
///   取日期，覆盖 1900–2100；可替代 `AppState.kSolarTerms` 的 2027-06 静态表（到期续期问题）。
///   已对照 2024–2030 及 2035 年立春/清明/夏至/秋分/冬至等已知日期校核（见 `test/lunar_calendar_test.dart`）。
/// - `cnHolidayOf` / `cnHolidaySetForYear` 用农历与节气动态生成法定节日，不再依赖 2026-2027 静态表，
///   2027 年 6 月之后仍然有效。
/// - 全部为纯函数，便于测试与后续接入 `app_state`（接线建议见交付报告）。
library;

import 'dart:math' as math;

import 'lunar_calendar.dart';

/// 二十四节气名称（按公历年内顺序：小寒 … 冬至）。
const List<String> kSolarTermNames = <String>[
  '小寒', '大寒', '立春', '雨水', '惊蛰', '春分', '清明', '谷雨',
  '立夏', '小满', '芒种', '夏至', '小暑', '大暑', '立秋', '处暑',
  '白露', '秋分', '寒露', '霜降', '立冬', '小雪', '大雪', '冬至',
];

/// 节气支持年份范围。
const int kSolarTermYearMin = 1900;
const int kSolarTermYearMax = 2100;

const double _rad = math.pi / 180.0;
const double _beijingOffsetMs = 8 * 3600 * 1000;
const double _msPerDay = 86400000.0;

/// 某公历日期对应的节气（`SolarTerm.index` 0=小寒 … 23=冬至；`date` 为北京时间日历日期）。
class SolarTerm {
  const SolarTerm({required this.index, required this.name, required this.date});

  final int index;
  final String name;
  final DateTime date;

  @override
  String toString() => '$name(${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')})';
}

/// 太阳视黄经（度，0–360），输入为 UTC 毫秒时间戳（Meeus 低精度算法）。
double _sunApparentLongitude(double ms) {
  final jd = ms / _msPerDay + 2440587.5;
  final t = (jd - 2451545.0) / 36525.0;
  final l0 = 280.46646 + 36000.76983 * t + 0.0003032 * t * t;
  final m = 357.52911 + 35999.05029 * t - 0.0001537 * t * t;
  final mr = m * _rad;
  final c = (1.914602 - 0.004817 * t - 0.000014 * t * t) * math.sin(mr) +
      (0.019993 - 0.000101 * t) * math.sin(2 * mr) +
      0.000289 * math.sin(3 * mr);
  final omega = (125.04 - 1934.136 * t) * _rad;
  var lambda = l0 + c - 0.00569 - 0.00478 * math.sin(omega);
  lambda = lambda % 360;
  if (lambda < 0) lambda += 360;
  return lambda;
}

/// 求 [year] 年第 [termIndex] 个节气的 UTC 毫秒时刻（Newton 迭代求解太阳黄经 = 目标值）。
double _termUtcMs(int year, int termIndex) {
  final target = (285 + termIndex * 15) % 360;
  // 初值：小寒约在 1 月 5-6 日，此后每气约 15.22 天。
  var ms = DateTime.utc(year, 1, 1).millisecondsSinceEpoch + (4.5 + termIndex * 15.22) * _msPerDay;
  for (var i = 0; i < 12; i++) {
    final lambda = _sunApparentLongitude(ms);
    var diff = target - lambda;
    while (diff > 180) {
      diff -= 360;
    }
    while (diff < -180) {
      diff += 360;
    }
    // 太阳黄经平均每天约 0.9856°。
    ms += (diff / 0.9856) * _msPerDay;
    if (diff.abs() < 1e-7) break;
  }
  return ms;
}

/// [year] 年第 [termIndex] 个节气（0=小寒 … 23=冬至）的北京时间日历日期。
/// 年份超出 1900–2100 或 index 越界返回 null。
DateTime? solarTermDate(int year, int termIndex) {
  if (year < kSolarTermYearMin || year > kSolarTermYearMax) return null;
  if (termIndex < 0 || termIndex >= kSolarTermNames.length) return null;
  final ms = _termUtcMs(year, termIndex);
  final bj = DateTime.fromMillisecondsSinceEpoch((ms + _beijingOffsetMs).round(), isUtc: true);
  return DateTime(bj.year, bj.month, bj.day);
}

/// [year] 年全部 24 节气（按公历年内顺序：小寒 … 冬至）；年份越界返回空列表。
List<SolarTerm> solarTermsOfYear(int year) {
  if (year < kSolarTermYearMin || year > kSolarTermYearMax) return const <SolarTerm>[];
  final out = <SolarTerm>[];
  for (var i = 0; i < kSolarTermNames.length; i++) {
    final d = solarTermDate(year, i);
    if (d != null) out.add(SolarTerm(index: i, name: kSolarTermNames[i], date: d));
  }
  return out;
}

String _fmtDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 如果 [date] 当天恰好是某个节气，返回节气名，否则 null。
String? solarTermOn(DateTime date) {
  final terms = solarTermsOfYear(date.year);
  for (final t in terms) {
    if (t.date.year == date.year && t.date.month == date.month && t.date.day == date.day) return t.name;
  }
  return null;
}

/// 从 [from]（含当天）起的下一个节气（跨年自动取次年小寒）。
({DateTime date, String name})? nextSolarTerm(DateTime from) {
  final today = DateTime(from.year, from.month, from.day);
  for (var y = from.year; y <= from.year + 1; y++) {
    for (final t in solarTermsOfYear(y)) {
      if (!t.date.isBefore(today)) return (date: t.date, name: t.name);
    }
  }
  return null;
}

/// 与 `AppState.upcomingSolarTermHint` 同格式的节气提示（`今日节气：冬至` / `距「立春」还有 42 天（2027-02-04）`）。
String upcomingSolarTermHint(DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final next = nextSolarTerm(today);
  if (next == null) return '';
  final diff = next.date.difference(today).inDays;
  return diff == 0 ? '今日节气：${next.name}' : '距「${next.name}」还有 $diff 天（${_fmtDate(next.date)}）';
}

// ---------------------------------------------------------------------------
// 中国法定节日（动态生成：农历 + 节气）
// ---------------------------------------------------------------------------

/// 按农历/节气动态判断 [date] 当天对应的中国法定节日名；不是节日返回 null。
///
/// - 元旦：公历 1 月 1 日；
/// - 除夕：农历腊月最后一天（廿九或三十，按当年腊月实际天数）；
/// - 春节：农历正月初一至初三；
/// - 清明节：清明节气当天；
/// - 劳动节：公历 5 月 1 日；
/// - 端午节：农历五月初五；
/// - 中秋节：农历八月十五；
/// - 国庆节：公历 10 月 1 日至 3 日。
/// 闰月不重复过节。
String? cnHolidayOf(DateTime date) {
  final m = date.month;
  final d = date.day;
  // 农历节日优先（如 2028 年中秋恰逢 10 月 3 日，应显示「中秋节」）。
  final lunar = solarToLunar(date);
  if (lunar != null && !lunar.isLeap) {
    if (lunar.lunarMonth == 12 && lunar.lunarDay == lunarMonthDays(lunar.lunarYear, 12)) return '除夕';
    if (lunar.lunarMonth == 1 && lunar.lunarDay >= 1 && lunar.lunarDay <= 3) return '春节';
    if (lunar.lunarMonth == 5 && lunar.lunarDay == 5) return '端午节';
    if (lunar.lunarMonth == 8 && lunar.lunarDay == 15) return '中秋节';
  }
  if (solarTermOn(date) == '清明') return '清明节';
  if (m == 1 && d == 1) return '元旦';
  if (m == 5 && d == 1) return '劳动节';
  if (m == 10 && d >= 1 && d <= 3) return '国庆节';
  return null;
}

/// [date] 是否为法定节日（含春节/国庆假期内的法定日）。
bool isCnHoliday(DateTime date) => cnHolidayOf(date) != null;

/// 生成 [year] 年所有法定节日日期集合（`YYYY-MM-DD`）。
/// 可用于替换 `AppState.kCnHolidays` 的『跳过法定假日』判定（不含每年国务院公布的调休跨度，
/// 如需整段连休请在调用处叠加当年公布的调休表）。
Set<String> cnHolidaySetForYear(int year) {
  final out = <String>{};
  if (year < kSolarTermYearMin || year > kSolarTermYearMax) return out;
  var day = DateTime(year, 1, 1);
  final end = DateTime(year + 1, 1, 1);
  while (day.isBefore(end)) {
    if (cnHolidayOf(day) != null) out.add(_fmtDate(day));
    day = DateTime(day.year, day.month, day.day + 1);
  }
  return out;
}
