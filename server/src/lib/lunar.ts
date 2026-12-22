/**
 * 农历（阴阳历）与二十四节气纯函数模块，覆盖公历 1900-01-31 ~ 2100-12-31。
 *
 * 与客户端 `app/lib/utils/lunar_calendar.dart` / `app/lib/utils/solar_terms.dart` 使用同一份
 * `lunarInfo` 数据表与同一套算法（低精度太阳视黄经牛顿迭代），保证双端换算结果逐日一致。
 *
 * 约定：
 * - 对外日期一律是本地日历日期字符串 `YYYY-MM-DD`（与 anniversaries.ts 口径一致）；
 * - 纯函数、不依赖数据库/环境变量；
 * - 闰月不重复过节日；除夕按当年腊月实际天数（廿九或三十）；
 * - 生日/纪念日逐年重复规则：
 *     * 原为闰月：当年有该闰月优先用闰月，无则回退平月同日；
 *     * 原为平月：始终用平月，不漂到闰月；
 *     * 当月无三十（小月 29 天）：回退到当月最后一天并标记 adjusted=true。
 */

const LUNAR_YEAR_MIN = 1900;
const LUNAR_YEAR_MAX = 2100;
export const LUNAR_MIN_SOLAR = '1900-01-31';
export const LUNAR_MAX_SOLAR = '2100-12-31';
const DAY_MS = 86_400_000;

/** 标准农历数据表 1900–2100（与 Dart 端 `_lunarInfo` 完全一致）。 */
const LUNAR_INFO: readonly number[] = [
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

const BASE_MS = Date.UTC(1900, 0, 31);

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

function utcMs(y: number, m: number, d: number): number {
  return Date.UTC(y, m - 1, d);
}

function parseYmd(date: string): { y: number; m: number; d: number } | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(date);
  if (!match) return null;
  const y = Number(match[1]);
  const m = Number(match[2]);
  const d = Number(match[3]);
  if (!Number.isInteger(y) || !Number.isInteger(m) || !Number.isInteger(d)) return null;
  const dt = new Date(utcMs(y, m, d));
  if (dt.getUTCFullYear() !== y || dt.getUTCMonth() + 1 !== m || dt.getUTCDate() !== d) return null;
  return { y, m, d };
}

function fmtYmd(y: number, m: number, d: number): string {
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

// ---------------------------------------------------------------------------
// 基础天数
// ---------------------------------------------------------------------------

/** 某农历年的闰月月份（0 表示无闰月）。 */
export function lunarLeapMonth(lunarYear: number): number {
  if (lunarYear < LUNAR_YEAR_MIN || lunarYear > LUNAR_YEAR_MAX) return 0;
  return (LUNAR_INFO[lunarYear - LUNAR_YEAR_MIN] as number) & 0xf;
}

/** 某农历年闰月的天数（无闰月返回 0，闰月 29 或 30 天）。 */
export function lunarLeapDays(lunarYear: number): number {
  if (lunarLeapMonth(lunarYear) === 0) return 0;
  return ((LUNAR_INFO[lunarYear - LUNAR_YEAR_MIN] as number) & 0x10000) !== 0 ? 30 : 29;
}

/** 某农历年某月（1–12，isLeap 指定闰月）的天数（29 或 30）；非法返回 0。 */
export function lunarMonthDays(lunarYear: number, month: number, isLeap = false): number {
  if (lunarYear < LUNAR_YEAR_MIN || lunarYear > LUNAR_YEAR_MAX) return 0;
  if (month < 1 || month > 12) return 0;
  if (isLeap) {
    if (lunarLeapMonth(lunarYear) !== month) return 0;
    return lunarLeapDays(lunarYear);
  }
  return ((LUNAR_INFO[lunarYear - LUNAR_YEAR_MIN] as number) & (0x10000 >> month)) !== 0 ? 30 : 29;
}

/** 某农历年的总天数（含闰月）。 */
export function lunarYearDays(lunarYear: number): number {
  if (lunarYear < LUNAR_YEAR_MIN || lunarYear > LUNAR_YEAR_MAX) return 0;
  let sum = 348;
  const info = LUNAR_INFO[lunarYear - LUNAR_YEAR_MIN] as number;
  for (let i = 0x8000; i > 0x8; i >>= 1) {
    if ((info & i) !== 0) sum += 1;
  }
  return sum + lunarLeapDays(lunarYear);
}

// ---------------------------------------------------------------------------
// 干支、生肖、月名、日名
// ---------------------------------------------------------------------------

const GAN = ['甲', '乙', '丙', '丁', '戊', '己', '庚', '辛', '壬', '癸'] as const;
const ZHI = ['子', '丑', '寅', '卯', '辰', '巳', '午', '未', '申', '酉', '戌', '亥'] as const;
const ZODIAC = ['鼠', '牛', '虎', '兔', '龙', '蛇', '马', '羊', '猴', '鸡', '狗', '猪'] as const;
const MONTH_NAMES = ['正月', '二月', '三月', '四月', '五月', '六月', '七月', '八月', '九月', '十月', '冬月', '腊月'] as const;
const DAY_NAMES = [
  '初一', '初二', '初三', '初四', '初五', '初六', '初七', '初八', '初九', '初十',
  '十一', '十二', '十三', '十四', '十五', '十六', '十七', '十八', '十九', '二十',
  '廿一', '廿二', '廿三', '廿四', '廿五', '廿六', '廿七', '廿八', '廿九', '三十',
] as const;

export function lunarYearGanZhi(lunarYear: number): string {
  const g = GAN[(((lunarYear - 4) % 10) + 10) % 10] as string;
  const z = ZHI[(((lunarYear - 4) % 12) + 12) % 12] as string;
  return `${g}${z}`;
}

export function lunarZodiac(lunarYear: number): string {
  return ZODIAC[(((lunarYear - 4) % 12) + 12) % 12] as string;
}

export function lunarYearLabel(lunarYear: number): string {
  return `${lunarYear} ${lunarYearGanZhi(lunarYear)}年`;
}

export function lunarMonthName(month: number, isLeap = false): string {
  if (month < 1 || month > 12) return '';
  const name = MONTH_NAMES[month - 1] as string;
  return isLeap ? `闰${name}` : name;
}

export function lunarDayName(day: number): string {
  if (day < 1 || day > 30) return '';
  return DAY_NAMES[day - 1] as string;
}

// ---------------------------------------------------------------------------
// 模型
// ---------------------------------------------------------------------------

export interface LunarDate {
  lunarYear: number;
  lunarMonth: number;
  lunarDay: number;
  isLeap: boolean;
  yearGanZhi: string;
  zodiac: string;
  monthName: string;
  dayName: string;
  label: string;
  yearlyLabel: string;
  festival: string | null;
}

/** 公历日期字符串 `YYYY-MM-DD` → 农历；越界或非法日期返回 null。 */
export function solarToLunar(date: string): LunarDate | null {
  const p = parseYmd(date);
  if (!p) return null;
  if (p.y < 1900 || p.y > 2100) return null;
  let offset = Math.round((utcMs(p.y, p.m, p.d) - BASE_MS) / DAY_MS);
  if (offset < 0) return null;
  let lunarYear = LUNAR_YEAR_MIN;
  while (lunarYear <= LUNAR_YEAR_MAX) {
    const yd = lunarYearDays(lunarYear);
    if (offset < yd) break;
    offset -= yd;
    lunarYear++;
  }
  if (lunarYear > LUNAR_YEAR_MAX) return null;
  const leap = lunarLeapMonth(lunarYear);
  let lunarMonth = 1;
  let isLeap = false;
  for (lunarMonth = 1; lunarMonth <= 12; lunarMonth++) {
    const md = lunarMonthDays(lunarYear, lunarMonth);
    if (offset < md) break;
    offset -= md;
    if (leap === lunarMonth) {
      const ld = lunarLeapDays(lunarYear);
      if (offset < ld) {
        isLeap = true;
        break;
      }
      offset -= ld;
    }
  }
  const lunarDay = offset + 1;
  const monthName = lunarMonthName(lunarMonth, isLeap);
  const dayName = lunarDayName(lunarDay);
  return {
    lunarYear,
    lunarMonth,
    lunarDay,
    isLeap,
    yearGanZhi: lunarYearGanZhi(lunarYear),
    zodiac: lunarZodiac(lunarYear),
    monthName,
    dayName,
    label: `农历${monthName}${dayName}`,
    yearlyLabel: lunarYearLabel(lunarYear),
    festival: lunarFestivalOf(lunarMonth, lunarDay, isLeap, lunarYear),
  };
}

/** 农历 → 公历 `YYYY-MM-DD`；越界/非法/该年无该闰月/该月无该日返回 null。 */
export function lunarToSolar(year: number, month: number, day: number, isLeap = false): string | null {
  if (year < LUNAR_YEAR_MIN || year > LUNAR_YEAR_MAX) return null;
  if (month < 1 || month > 12) return null;
  if (day < 1) return null;
  const maxDay = lunarMonthDays(year, month, isLeap);
  if (maxDay === 0 || day > maxDay) return null;
  let offset = 0;
  for (let y = LUNAR_YEAR_MIN; y < year; y++) offset += lunarYearDays(y);
  for (let m = 1; m < month; m++) {
    offset += lunarMonthDays(year, m);
    if (lunarLeapMonth(year) === m) offset += lunarLeapDays(year);
  }
  if (isLeap) offset += lunarMonthDays(year, month);
  offset += day - 1;
  const dt = new Date(BASE_MS + offset * DAY_MS);
  return fmtYmd(dt.getUTCFullYear(), dt.getUTCMonth() + 1, dt.getUTCDate());
}

// ---------------------------------------------------------------------------
// 农历节日
// ---------------------------------------------------------------------------

const FIXED_FESTIVALS: Readonly<Record<number, string>> = {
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

/** 农历节日名；闰月不算节日；除夕按当年腊月实际天数（需传 lunarYear，缺省 day==30 视作除夕）。 */
export function lunarFestivalOf(month: number, day: number, isLeap = false, lunarYear?: number): string | null {
  if (month < 1 || month > 12 || day < 1 || day > 30) return null;
  if (isLeap) return null;
  if (month === 12) {
    if (lunarYear !== undefined && lunarYear >= LUNAR_YEAR_MIN && lunarYear <= LUNAR_YEAR_MAX) {
      if (day === lunarMonthDays(lunarYear, 12)) return '除夕';
    } else if (day === 30) {
      return '除夕';
    }
  }
  return FIXED_FESTIVALS[month * 100 + day] ?? null;
}

export interface LunarFestivalPreset {
  name: string;
  month: number;
  day: number;
}

export const LUNAR_FESTIVAL_PRESETS: readonly LunarFestivalPreset[] = [
  { name: '春节', month: 1, day: 1 },
  { name: '元宵节', month: 1, day: 15 },
  { name: '龙头节', month: 2, day: 2 },
  { name: '端午节', month: 5, day: 5 },
  { name: '七夕节', month: 7, day: 7 },
  { name: '中秋节', month: 8, day: 15 },
  { name: '重阳节', month: 9, day: 9 },
  { name: '腊八节', month: 12, day: 8 },
  { name: '小年', month: 12, day: 23 },
  { name: '除夕', month: 12, day: 0 },
];

// ---------------------------------------------------------------------------
// 逐年重复：下一次农历发生日
// ---------------------------------------------------------------------------

interface OccurrenceInYear {
  date: string;
  day: number;
  isLeap: boolean;
  adjusted: boolean;
}

function occurrenceInLunarYear(
  month: number,
  day: number,
  isLeapOriginal: boolean,
  lunarYear: number,
): OccurrenceInYear | null {
  if (lunarYear < LUNAR_YEAR_MIN || lunarYear > LUNAR_YEAR_MAX) return null;
  const useLeap = isLeapOriginal && lunarLeapMonth(lunarYear) === month;
  const maxDay = lunarMonthDays(lunarYear, month, useLeap);
  if (maxDay === 0) return null;
  const actualDay = day > maxDay ? maxDay : day;
  const solar = lunarToSolar(lunarYear, month, actualDay, useLeap);
  if (!solar) return null;
  return { date: solar, day: actualDay, isLeap: useLeap, adjusted: actualDay !== day };
}

export interface LunarOccurrence {
  date: string;
  lunarYear: number;
  month: number;
  day: number;
  isLeap: boolean;
  adjusted: boolean;
  label: string;
}

/**
 * 从 from（含当天，默认北京时间今天）起找下一次农历 month 月 day 日对应的公历日期。
 * 闰月/平月/小月三十回退规则见文件头注释；越界返回 null。
 */
export function nextLunarOccurrenceInfo(
  month: number,
  day: number,
  isLeapOriginal = false,
  from?: string,
): LunarOccurrence | null {
  if (month < 1 || month > 12 || day < 1 || day > 30) return null;
  let fromStr = from;
  if (fromStr === undefined) {
    const bj = new Date(Date.now() + 8 * 3_600_000);
    fromStr = fmtYmd(bj.getUTCFullYear(), bj.getUTCMonth() + 1, bj.getUTCDate());
  }
  const fp = parseYmd(fromStr);
  if (!fp) return null;
  const fromMs = utcMs(fp.y, fp.m, fp.d);
  const fromLunar = solarToLunar(fmtYmd(fp.y, fp.m, fp.d)) ?? solarToLunar(LUNAR_MIN_SOLAR);
  if (!fromLunar) return null;
  for (let ly = fromLunar.lunarYear; ly <= LUNAR_YEAR_MAX; ly++) {
    const occ = occurrenceInLunarYear(month, day, isLeapOriginal, ly);
    if (!occ) continue;
    const sp = parseYmd(occ.date);
    if (!sp) continue;
    if (utcMs(sp.y, sp.m, sp.d) < fromMs) continue;
    return {
      date: occ.date,
      lunarYear: ly,
      month,
      day: occ.day,
      isLeap: occ.isLeap,
      adjusted: occ.adjusted,
      label: `农历${lunarMonthName(month, occ.isLeap)}${lunarDayName(occ.day)}`,
    };
  }
  return null;
}

/** 只返回下一次对应的公历日期。 */
export function nextLunarOccurrence(month: number, day: number, isLeapOriginal = false, from?: string): string | null {
  return nextLunarOccurrenceInfo(month, day, isLeapOriginal, from)?.date ?? null;
}

/** 某农历年 ly 中锚点（月/日/是否闰月）对应的公历日期；用于整年周年里程碑。 */
export function lunarOccurrenceInLunarYear(
  lunarYear: number,
  month: number,
  day: number,
  isLeapOriginal = false,
): string | null {
  return occurrenceInLunarYear(month, day, isLeapOriginal, lunarYear)?.date ?? null;
}

/** 公历日期 → 农历标签（「农历腊月初八」；withYear 时附带「· 2026 丙午年」）。 */
export function lunarToLabel(date: string, withYear = false): string {
  const l = solarToLunar(date);
  if (!l) return '';
  return withYear ? `${l.label} · ${l.yearlyLabel}` : l.label;
}

// ---------------------------------------------------------------------------
// 二十四节气（低精度太阳视黄经 + 北京时间；与 Dart 端一致）
// ---------------------------------------------------------------------------

export const SOLAR_TERM_NAMES = [
  '小寒', '大寒', '立春', '雨水', '惊蛰', '春分', '清明', '谷雨',
  '立夏', '小满', '芒种', '夏至', '小暑', '大暑', '立秋', '处暑',
  '白露', '秋分', '寒露', '霜降', '立冬', '小雪', '大雪', '冬至',
] as const;

export const SOLAR_TERM_YEAR_MIN = 1900;
export const SOLAR_TERM_YEAR_MAX = 2100;
const RAD = Math.PI / 180;
const BEIJING_OFFSET_MS = 8 * 3600 * 1000;

function sunApparentLongitude(ms: number): number {
  const jd = ms / DAY_MS + 2440587.5;
  const t = (jd - 2451545.0) / 36525.0;
  const l0 = 280.46646 + 36000.76983 * t + 0.0003032 * t * t;
  const m = 357.52911 + 35999.05029 * t - 0.0001537 * t * t;
  const mr = m * RAD;
  const c =
    (1.914602 - 0.004817 * t - 0.000014 * t * t) * Math.sin(mr) +
    (0.019993 - 0.000101 * t) * Math.sin(2 * mr) +
    0.000289 * Math.sin(3 * mr);
  const omega = (125.04 - 1934.136 * t) * RAD;
  let lambda = l0 + c - 0.00569 - 0.00478 * Math.sin(omega);
  lambda = ((lambda % 360) + 360) % 360;
  return lambda;
}

function termUtcMs(year: number, termIndex: number): number {
  const target = (285 + termIndex * 15) % 360;
  let ms = Date.UTC(year, 0, 1) + (4.5 + termIndex * 15.22) * DAY_MS;
  for (let i = 0; i < 12; i++) {
    const lambda = sunApparentLongitude(ms);
    let diff = target - lambda;
    while (diff > 180) diff -= 360;
    while (diff < -180) diff += 360;
    ms += (diff / 0.9856) * DAY_MS;
    if (Math.abs(diff) < 1e-7) break;
  }
  return ms;
}

export interface SolarTermInfo {
  index: number;
  name: string;
  date: string;
}

/** year 年第 termIndex 个节气（0=小寒…23=冬至）的北京时间日期；越界返回 null。 */
export function solarTermDate(year: number, termIndex: number): string | null {
  if (year < SOLAR_TERM_YEAR_MIN || year > SOLAR_TERM_YEAR_MAX) return null;
  if (termIndex < 0 || termIndex >= SOLAR_TERM_NAMES.length) return null;
  const ms = termUtcMs(year, termIndex);
  const bj = new Date(Math.round(ms + BEIJING_OFFSET_MS));
  return fmtYmd(bj.getUTCFullYear(), bj.getUTCMonth() + 1, bj.getUTCDate());
}

export function solarTermsOfYear(year: number): SolarTermInfo[] {
  if (year < SOLAR_TERM_YEAR_MIN || year > SOLAR_TERM_YEAR_MAX) return [];
  const out: SolarTermInfo[] = [];
  for (let i = 0; i < SOLAR_TERM_NAMES.length; i++) {
    const date = solarTermDate(year, i);
    if (date) out.push({ index: i, name: SOLAR_TERM_NAMES[i] as string, date });
  }
  return out;
}

/** 当天恰好是节气则返回节气名，否则 null。 */
export function solarTermOn(date: string): string | null {
  const p = parseYmd(date);
  if (!p) return null;
  for (const t of solarTermsOfYear(p.y)) {
    if (t.date === date) return t.name;
  }
  return null;
}

/**
 * 中国法定节日（农历/节气动态生成）；闰月不重复过节。
 * 元旦 1/1；除夕 腊月最后一天；春节 正月初一至初三；清明节 清明节气当天；
 * 劳动节 5/1；端午节 5/5；中秋节 8/15；国庆节 10/1–10/3。
 */
export function cnHolidayOf(date: string): string | null {
  const p = parseYmd(date);
  if (!p) return null;
  // 农历节日优先（如 2028 年中秋恰逢 10 月 3 日，应显示「中秋节」）。
  const lunar = solarToLunar(date);
  if (lunar && !lunar.isLeap) {
    if (lunar.lunarMonth === 12 && lunar.lunarDay === lunarMonthDays(lunar.lunarYear, 12)) return '除夕';
    if (lunar.lunarMonth === 1 && lunar.lunarDay >= 1 && lunar.lunarDay <= 3) return '春节';
    if (lunar.lunarMonth === 5 && lunar.lunarDay === 5) return '端午节';
    if (lunar.lunarMonth === 8 && lunar.lunarDay === 15) return '中秋节';
  }
  if (solarTermOn(date) === '清明') return '清明节';
  if (p.m === 1 && p.d === 1) return '元旦';
  if (p.m === 5 && p.d === 1) return '劳动节';
  if (p.m === 10 && p.d >= 1 && p.d <= 3) return '国庆节';
  return null;
}

export function isCnHoliday(date: string): boolean {
  return cnHolidayOf(date) !== null;
}

/** year 年全部法定节日日期集合（YYYY-MM-DD）。 */
export function cnHolidaySetForYear(year: number): Set<string> {
  const out = new Set<string>();
  if (year < SOLAR_TERM_YEAR_MIN || year > SOLAR_TERM_YEAR_MAX) return out;
  let cur = Date.UTC(year, 0, 1);
  const end = Date.UTC(year + 1, 0, 1);
  while (cur < end) {
    const dt = new Date(cur);
    const s = fmtYmd(dt.getUTCFullYear(), dt.getUTCMonth() + 1, dt.getUTCDate());
    if (cnHolidayOf(s) !== null) out.add(s);
    cur += DAY_MS;
  }
  return out;
}
