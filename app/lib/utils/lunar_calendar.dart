/// 农历（阴阳历）纯 Dart 算法库，覆盖公历 1900-01-31 ~ 2100-12-31（农历 1900 年正月初一 ~ 2100 年腊月）。
///
/// - 数据表：标准 `lunarInfo` 表（1900–2100 共 201 项），与 `server/src/lib/lunar.ts` 使用同一份数据，
///   保证客户端与服务端换算结果逐日一致；
/// - 纯函数、无 Flutter 依赖，可直接单测（见 `test/lunar_calendar_test.dart`）；
/// - 所有日期只取年月日（本地日历日期），忽略时分秒，不做时区/UTC 截断；
/// - 节日规则：闰月不重复过节日（如闰五月初五不是端午节）；除夕按当年腊月实际天数（廿九或三十）计算；
/// - 生日/纪念日逐年重复（[nextLunarOccurrenceInfo]）：
///   * 原为闰月：当年有该闰月优先用闰月，无则回退到平月同日；
///   * 原为平月：始终用平月，不会漂到闰月；
///   * 该年该月没有三十（小月 29 天）：回退到当月最后一天，并在结果里标记 `adjusted: true`。
library;

// ---------------------------------------------------------------------------
// 数据表与基础天数
// ---------------------------------------------------------------------------

/// 支持的最小公历日期（农历 1900 年正月初一）。
const int kLunarMinSolarYear = 1900;
const int kLunarMinSolarMonth = 1;
const int kLunarMinSolarDay = 31;

/// 支持的最大公历日期（农历 2100 年腊月初一）。
const int kLunarMaxSolarYear = 2100;
const int kLunarMaxSolarMonth = 12;
const int kLunarMaxSolarDay = 31;

const int _lunarYearMin = 1900;
const int _lunarYearMax = 2100;
const int _dayMs = 86400000;

/// 标准农历数据表 1900–2100（每项位含义：
/// - bit 0..3：该年闰月月份（0 = 无闰月）；
/// - bit 16：闰月是大月（30 天）还是小月（29 天）；
/// - bit 15..4：正月至腊月各月大小（1 = 30 天，0 = 29 天），从 bit 15（正月）依次到 bit 4（腊月）。
/// 与常见开源农历实现（lunarInfo）完全一致。
const List<int> _lunarInfo = <int>[
  0x04bd8, 0x04ae0, 0x0a570, 0x054d5, 0x0d260, 0x0d950, 0x16554, 0x056a0, 0x09ad0, 0x055d2,
  0x04ae0, 0x0a5b6, 0x0a4d0, 0x0d250, 0x1d255, 0x0b540, 0x0d6a0, 0x0ada2, 0x095b0, 0x14977,
  0x04970, 0x0a4b0, 0x0b4b5, 0x06a50, 0x06d40, 0x1ab54, 0x02b60, 0x09570, 0x052f2, 0x04970,
  0x06566, 0x0d4a0, 0x0ea50, 0x06e95, 0x05ad0, 0x02b60, 0x186e3, 0x092e0, 0x1c8d7, 0x0c950,
  0x0d4a0, 0x1d8a6, 0x0b550, 0x056a0, 0x1a5b4, 0x025d0, 0x092d0, 0x0d2b2, 0x0a950, 0x0b557,
  0x06ca0, 0x0b550, 0x15355, 0x04da0, 0x0a5d0, 0x14573, 0x052d0, 0x0a9a8, 0x0e950, 0x06aa0,
  0x0aea6, 0x0ab50, 0x04b60, 0x0aae4, 0x0a570, 0x05260, 0x0f263, 0x0d950, 0x05b57, 0x056a0,
  0x096d0, 0x04dd5, 0x04ad0, 0x0a4d0, 0x0d4d4, 0x0d250, 0x0d558, 0x0b540, 0x0b5a0, 0x195a6,
  0x095b0, 0x049b0, 0x0a974, 0x0a4b0, 0x0b27a, 0x06a50, 0x06d40, 0x0af46, 0x0ab60, 0x09570,
  0x04af5, 0x04970, 0x064b0, 0x074a3, 0x0ea50, 0x06b58, 0x05ac0, 0x0ab60, 0x096d5, 0x092e0,
  0x0c960, 0x0d954, 0x0d4a0, 0x0da50, 0x07552, 0x056a0, 0x0abb7, 0x025d0, 0x092d0, 0x0cab5,
  0x0a950, 0x0b4a0, 0x0baa4, 0x0ad50, 0x055d9, 0x04ba0, 0x0a5b0, 0x15176, 0x052b0, 0x0a930,
  0x07954, 0x06aa0, 0x0ad50, 0x05b52, 0x04b60, 0x0a6e6, 0x0a4e0, 0x0d260, 0x0ea65, 0x0d530,
  0x05aa0, 0x076a3, 0x096d0, 0x04afb, 0x04ad0, 0x0a4d0, 0x1d0b6, 0x0d250, 0x0d520, 0x0dd45,
  0x0b5a0, 0x056d0, 0x055b2, 0x049b0, 0x0a577, 0x0a4b0, 0x0aa50, 0x1b255, 0x06d20, 0x0ada0,
  0x14b63, 0x09370, 0x049f8, 0x04970, 0x064b0, 0x168a6, 0x0ea50, 0x06b20, 0x1a6c4, 0x0aae0,
  0x0a2e0, 0x0d2e3, 0x0c960, 0x0d557, 0x0d4a0, 0x0da50, 0x05d55, 0x056a0, 0x0a6d0, 0x055d4,
  0x052d0, 0x0a9b8, 0x0a950, 0x0b4a0, 0x0b6a6, 0x0ad50, 0x055a0, 0x0aba4, 0x0a5b0, 0x052b0,
  0x0b273, 0x06930, 0x07337, 0x06aa0, 0x0ad50, 0x14b55, 0x04b60, 0x0a570, 0x054e4, 0x0d160,
  0x0e968, 0x0d520, 0x0daa0, 0x16aa6, 0x056d0, 0x04ae0, 0x0a9d4, 0x0a2d0, 0x0d150, 0x0f252,
  0x0d520,
];

int _utcMs(int y, int m, int d) => DateTime.utc(y, m, d).millisecondsSinceEpoch;

int _baseMs() => _utcMs(_lunarYearMin, 1, 31);

/// 某农历年的闰月月份（0 表示无闰月）。
int lunarLeapMonth(int lunarYear) {
  if (lunarYear < _lunarYearMin || lunarYear > _lunarYearMax) return 0;
  return _lunarInfo[lunarYear - _lunarYearMin] & 0xf;
}

/// 某农历年闰月的天数（无闰月返回 0，闰月 29 或 30 天）。
int lunarLeapDays(int lunarYear) {
  if (lunarLeapMonth(lunarYear) == 0) return 0;
  return (_lunarInfo[lunarYear - _lunarYearMin] & 0x10000) != 0 ? 30 : 29;
}

/// 某农历年某月（1–12；[isLeap] 指定是否闰月）的天数（29 或 30）；年份或月份非法返回 0。
int lunarMonthDays(int lunarYear, int month, {bool isLeap = false}) {
  if (lunarYear < _lunarYearMin || lunarYear > _lunarYearMax) return 0;
  if (month < 1 || month > 12) return 0;
  if (isLeap) {
    if (lunarLeapMonth(lunarYear) != month) return 0;
    return lunarLeapDays(lunarYear);
  }
  return (_lunarInfo[lunarYear - _lunarYearMin] & (0x10000 >> month)) != 0 ? 30 : 29;
}

/// 某农历年的总天数（含闰月）。
int lunarYearDays(int lunarYear) {
  if (lunarYear < _lunarYearMin || lunarYear > _lunarYearMax) return 0;
  var sum = 348;
  for (var i = 0x8000; i > 0x8; i >>= 1) {
    if ((_lunarInfo[lunarYear - _lunarYearMin] & i) != 0) sum += 1;
  }
  return sum + lunarLeapDays(lunarYear);
}

// ---------------------------------------------------------------------------
// 干支、生肖、月名、日名
// ---------------------------------------------------------------------------

const List<String> _kGan = <String>['甲', '乙', '丙', '丁', '戊', '己', '庚', '辛', '壬', '癸'];
const List<String> _kZhi = <String>['子', '丑', '寅', '卯', '辰', '巳', '午', '未', '申', '酉', '戌', '亥'];
const List<String> _kZodiac = <String>['鼠', '牛', '虎', '兔', '龙', '蛇', '马', '羊', '猴', '鸡', '狗', '猪'];
const List<String> _kMonthNames = <String>['正月', '二月', '三月', '四月', '五月', '六月', '七月', '八月', '九月', '十月', '冬月', '腊月'];
const List<String> _kDayNames = <String>[
  '初一', '初二', '初三', '初四', '初五', '初六', '初七', '初八', '初九', '初十',
  '十一', '十二', '十三', '十四', '十五', '十六', '十七', '十八', '十九', '二十',
  '廿一', '廿二', '廿三', '廿四', '廿五', '廿六', '廿七', '廿八', '廿九', '三十',
];

/// 农历年的干支（如 2026 → 「丙午」）。
String lunarYearGanZhi(int lunarYear) {
  final gan = _kGan[((lunarYear - 4) % 10 + 10) % 10];
  final zhi = _kZhi[((lunarYear - 4) % 12 + 12) % 12];
  return '$gan$zhi';
}

/// 农历年的生肖（如 2026 → 「马」）。
String lunarZodiac(int lunarYear) {
  return _kZodiac[((lunarYear - 4) % 12 + 12) % 12];
}

/// 农历年份标签，如「2026 丙午年」。
String lunarYearLabel(int lunarYear) => '$lunarYear ${lunarYearGanZhi(lunarYear)}年';

/// 农历月名（正月…冬月/腊月），闰月加「闰」前缀（如「闰六月」）。
String lunarMonthName(int month, {bool isLeap = false}) {
  if (month < 1 || month > 12) return '';
  final name = _kMonthNames[month - 1];
  return isLeap ? '闰$name' : name;
}

/// 农历日名（初一…三十）；非法返回空串。
String lunarDayName(int day) {
  if (day < 1 || day > 30) return '';
  return _kDayNames[day - 1];
}

// ---------------------------------------------------------------------------
// 模型
// ---------------------------------------------------------------------------

/// 一个农历日期（公历→农历换算结果）。
class LunarDate {
  const LunarDate({
    required this.lunarYear,
    required this.lunarMonth,
    required this.lunarDay,
    required this.isLeap,
  });

  /// 农历年份（干支年，以正月初一为界）。
  final int lunarYear;

  /// 农历月份 1–12（正月=1，腊月=12）。
  final int lunarMonth;

  /// 农历日 1–30。
  final int lunarDay;

  /// 是否闰月。
  final bool isLeap;

  String get yearGanZhi => lunarYearGanZhi(lunarYear);
  String get zodiac => lunarZodiac(lunarYear);

  /// 月名：正月…腊月；闰月带「闰」前缀。
  String get monthName => lunarMonthName(lunarMonth, isLeap: isLeap);
  String get dayName => lunarDayName(lunarDay);

  /// 年份标签（如「2026 丙午年」）。
  String get yearlyLabel => lunarYearLabel(lunarYear);

  /// 农历日期标签（如「农历腊月初八」）。
  String get label => '农历$monthName$dayName';

  /// 农历日期 + 年份（如「农历腊月初八 · 2026 丙午年」）。
  String get fullLabel => '$label · $yearlyLabel';

  /// 当天农历节日（闰月不算节日；除夕按当年腊月实际天数判断）。
  String? get festival => lunarFestivalOf(lunarMonth, lunarDay, isLeap: isLeap, lunarYear: lunarYear);

  /// 是否除夕（腊月最后一天）。
  bool get isNewYearEve => !isLeap && lunarMonth == 12 && lunarDay == lunarMonthDays(lunarYear, 12);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'lunar_year': lunarYear,
        'lunar_month': lunarMonth,
        'lunar_day': lunarDay,
        'is_leap': isLeap,
        'year_gan_zhi': yearGanZhi,
        'zodiac': zodiac,
        'month_name': monthName,
        'day_name': dayName,
        'label': label,
      };

  @override
  String toString() => 'LunarDate($lunarYear, $monthName$dayName)';
}

/// 农历生日/纪念日的下一次发生信息。
class LunarOccurrence {
  const LunarOccurrence({
    required this.date,
    required this.lunarYear,
    required this.month,
    required this.day,
    required this.isLeap,
    required this.adjusted,
  });

  /// 对应的公历日期（本地日历日期，仅年月日有效）。
  final DateTime date;
  final int lunarYear;

  /// 请求的农历月份（1–12）。
  final int month;

  /// 实际使用的农历日（小月回退时可能小于请求的 day）。
  final int day;

  /// 实际是否闰月（原闰月当年无该闰月时回退平月为 false）。
  final bool isLeap;

  /// 是否因目标日大于当月实际天数（如三十遇小月）回退到当月最后一天。
  final bool adjusted;

  String get monthName => lunarMonthName(month, isLeap: isLeap);
  String get dayName => lunarDayName(day);
  String get label => '农历$monthName$dayName';

  @override
  String toString() =>
      'LunarOccurrence(${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}, '
      '$lunarYear年$label${adjusted ? ', adjusted' : ''})';
}

// ---------------------------------------------------------------------------
// 公历 <-> 农历
// ---------------------------------------------------------------------------

/// 公历日期 → 农历（按本地日历日期的年月日，忽略时分秒）。
/// 超出 1900-01-31 ~ 2100-12-31 返回 null。
LunarDate? solarToLunar(DateTime date) {
  final y = date.year;
  final m = date.month;
  final d = date.day;
  if (y < _lunarYearMin || y > _lunarYearMax) return null;
  final dayMs = _utcMs(y, m, d);
  var offset = (dayMs - _baseMs()) ~/ _dayMs;
  if (offset < 0) return null;
  var lunarYear = _lunarYearMin;
  while (lunarYear <= _lunarYearMax) {
    final yd = lunarYearDays(lunarYear);
    if (offset < yd) break;
    offset -= yd;
    lunarYear++;
  }
  if (lunarYear > _lunarYearMax) return null;
  final leap = lunarLeapMonth(lunarYear);
  var lunarMonth = 1;
  var isLeap = false;
  for (lunarMonth = 1; lunarMonth <= 12; lunarMonth++) {
    final md = lunarMonthDays(lunarYear, lunarMonth);
    if (offset < md) break;
    offset -= md;
    if (leap == lunarMonth) {
      final ld = lunarLeapDays(lunarYear);
      if (offset < ld) {
        isLeap = true;
        break;
      }
      offset -= ld;
    }
  }
  return LunarDate(
    lunarYear: lunarYear,
    lunarMonth: lunarMonth,
    lunarDay: offset + 1,
    isLeap: isLeap,
  );
}

/// 农历 → 公历。年份超出 1900–2100、月份/日期越界、该年无该闰月、该月无该日（如小月三十）均返回 null。
DateTime? lunarToSolar(int year, int month, int day, {bool isLeap = false}) {
  if (year < _lunarYearMin || year > _lunarYearMax) return null;
  if (month < 1 || month > 12) return null;
  if (day < 1) return null;
  final maxDay = lunarMonthDays(year, month, isLeap: isLeap);
  if (maxDay == 0 || day > maxDay) return null;
  var offset = 0;
  for (var y = _lunarYearMin; y < year; y++) {
    offset += lunarYearDays(y);
  }
  for (var m = 1; m < month; m++) {
    offset += lunarMonthDays(year, m);
    if (lunarLeapMonth(year) == m) offset += lunarLeapDays(year);
  }
  if (isLeap) offset += lunarMonthDays(year, month);
  offset += day - 1;
  final ms = _baseMs() + offset * _dayMs;
  final u = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  return DateTime(u.year, u.month, u.day);
}

// ---------------------------------------------------------------------------
// 农历节日
// ---------------------------------------------------------------------------

/// 固定农历月日节日（不含除夕；除夕按当年腊月天数动态判断）。
const Map<int, String> _kFixedLunarFestivals = <int, String>{
  101: '春节',
  115: '元宵节',
  202: '龙头节',
  505: '端午节',
  707: '七夕节',
  815: '中秋节',
  909: '重阳节',
  1208: '腊八节',
  1223: '小年',
};

/// 农历节日名；闰月不重复过节日（返回 null）。
/// 除夕 = 腊月最后一天：需要 [lunarYear] 才能精确判断廿九/三十；未提供年份时仅当 day==30 认作除夕。
String? lunarFestivalOf(int month, int day, {bool isLeap = false, int? lunarYear}) {
  if (month < 1 || month > 12 || day < 1 || day > 30) return null;
  if (isLeap) return null;
  if (month == 12) {
    if (lunarYear != null && lunarYear >= _lunarYearMin && lunarYear <= _lunarYearMax) {
      if (day == lunarMonthDays(lunarYear, 12)) return '除夕';
    } else if (day == 30) {
      return '除夕';
    }
  }
  return _kFixedLunarFestivals[month * 100 + day];
}

/// 供 UI 快捷选择用的节日预设（除夕的 day 为 0，表示按所选年份腊月最后一天动态计算）。
class LunarFestivalPreset {
  const LunarFestivalPreset(this.name, this.month, this.day);
  final String name;
  final int month;
  final int day;
}

const List<LunarFestivalPreset> kLunarFestivalPresets = <LunarFestivalPreset>[
  LunarFestivalPreset('春节', 1, 1),
  LunarFestivalPreset('元宵节', 1, 15),
  LunarFestivalPreset('龙头节', 2, 2),
  LunarFestivalPreset('端午节', 5, 5),
  LunarFestivalPreset('七夕节', 7, 7),
  LunarFestivalPreset('中秋节', 8, 15),
  LunarFestivalPreset('重阳节', 9, 9),
  LunarFestivalPreset('腊八节', 12, 8),
  LunarFestivalPreset('小年', 12, 23),
  LunarFestivalPreset('除夕', 12, 0),
];

// ---------------------------------------------------------------------------
// 逐年重复：下一次农历发生日
// ---------------------------------------------------------------------------

/// 某农历年里锚点（月/日/是否闰月）对应的实际公历日期（处理闰月回退与小月回退）。
({DateTime date, int day, bool isLeap, bool adjusted})? _occurrenceInLunarYear({
  required int month,
  required int day,
  required bool isLeapOriginal,
  required int lunarYear,
}) {
  if (lunarYear < _lunarYearMin || lunarYear > _lunarYearMax) return null;
  final useLeap = isLeapOriginal && lunarLeapMonth(lunarYear) == month;
  final maxDay = lunarMonthDays(lunarYear, month, isLeap: useLeap);
  if (maxDay == 0) return null;
  final actualDay = day > maxDay ? maxDay : day;
  final solar = lunarToSolar(lunarYear, month, actualDay, isLeap: useLeap);
  if (solar == null) return null;
  return (date: solar, day: actualDay, isLeap: useLeap, adjusted: actualDay != day);
}

/// 从 [from]（默认今天，只取年月日）当天起，找下一次农历 [month] 月 [day] 日对应的公历日期。
///
/// 规则：
/// - 农历生日/纪念日按农历年逐年重复；
/// - `isLeapOriginal = true`（原为闰月）：当年有该闰月优先用闰月，无则回退到平月同日；
/// - `isLeapOriginal = false`（原为平月）：始终用平月同日，不会漂到闰月；
/// - 该年该月为小月（29 天）而请求 day=30 时，回退到当月最后一天并标记 `adjusted: true`；
/// - 找不到（超出 2100 年或参数非法）返回 null。
LunarOccurrence? nextLunarOccurrenceInfo({
  required int month,
  required int day,
  bool isLeapOriginal = false,
  DateTime? from,
}) {
  if (month < 1 || month > 12 || day < 1 || day > 30) return null;
  final f = from ?? DateTime.now();
  final fromDate = DateTime(f.year, f.month, f.day);
  final fromLunar = solarToLunar(fromDate) ?? solarToLunar(DateTime(1900, 1, 31));
  if (fromLunar == null) return null;
  for (var ly = fromLunar.lunarYear; ly <= _lunarYearMax; ly++) {
    final occ = _occurrenceInLunarYear(
      month: month,
      day: day,
      isLeapOriginal: isLeapOriginal,
      lunarYear: ly,
    );
    if (occ == null) continue;
    if (occ.date.isBefore(fromDate)) continue;
    return LunarOccurrence(
      date: occ.date,
      lunarYear: ly,
      month: month,
      day: occ.day,
      isLeap: occ.isLeap,
      adjusted: occ.adjusted,
    );
  }
  return null;
}

/// [nextLunarOccurrenceInfo] 的简化版：只返回下一次对应的公历日期。
DateTime? nextLunarOccurrence({
  required int month,
  required int day,
  bool isLeapOriginal = false,
  DateTime? from,
}) {
  return nextLunarOccurrenceInfo(month: month, day: day, isLeapOriginal: isLeapOriginal, from: from)?.date;
}

/// 某农历 [lunarYear] 年中，锚点（月/日/是否闰月）对应的公历日期；用于纪念日整年周年计算。
/// 非法/越界返回 null。
DateTime? lunarOccurrenceInLunarYear({
  required int lunarYear,
  required int month,
  required int day,
  bool isLeapOriginal = false,
}) {
  return _occurrenceInLunarYear(
    month: month,
    day: day,
    isLeapOriginal: isLeapOriginal,
    lunarYear: lunarYear,
  )?.date;
}

// ---------------------------------------------------------------------------
// 展示辅助
// ---------------------------------------------------------------------------

/// 公历日期 → 农历展示标签（默认「农历腊月初八」；`withYear: true` 时附带年份「· 2026 丙午年」）。
String lunarToLabel(DateTime date, {bool withYear = false}) {
  final l = solarToLunar(date);
  if (l == null) return '';
  return withYear ? l.fullLabel : l.label;
}
