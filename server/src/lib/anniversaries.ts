/**
 * LifeOS v1.6 纪念日 / 倒数日 / 生日 —— 纯函数领域层。
 *
 * 设计约定：
 *  - 所有日期都是「本地日历日期字符串」YYYY-MM-DD，绝不经过 UTC 时间戳做天数差
 *    （日期加减统一借 Date.UTC(y, m-1, d) 做纯日历运算，再取 getUTC* 还原；
 *     不读取服务器本地时区，因此不存在 DST / 跨日偏移错一天的问题）。
 *  - 重复规则（短月取最后一天，参考 RFC 5545 的 BYMONTHDAY 语义）：
 *      yearly  : 每年同月同日；2/29 在平年取 2/28；1/31 每年 1/31。
 *      monthly : 每月同一日号；1/31 → 2 月取 2/28（闰年 2/29）、4 月取 4/30。
 *      weekly  : 以 target_date 为锚点每 7 天一次（occurrence = target + 7k）。
 *      none    : 固定日期，不重复。
 *  - 方向：
 *      countdown 固定目标（none）：target > today → future；== → today；< → past（不滚动）。
 *      countdown 带重复：滚动到 >= today 的下一次；不会出现 past。
 *      anniversary/birthday：target > today → future（倒数第一次到来）；
 *         otherwise 正数（elapsed_days / years_count），并给出距下一次 occurrence 的
 *        days_remaining；若下一次 occurrence 就是今天 → direction='today'、days_remaining=0，
 *        且不会跳到下一年（years_count 已按今天计入）。
 *  - 农历（lunar）：calendar_type 允许 'solar' | 'lunar'。公历记录按上述规则滚动；农历记录的
 *    target_date 仍是「锚点公历日期」（创建时即该农历月/日对应的公历日期），农历月/日/是否闰月由
 *    solarToLunar(target_date) 推得；周年重复时用 nextLunarOccurrenceInfo 逐年求下一次公历日期
 *    （闰月生日：当年有该闰月优先闰月，无则回退平月；平月生日不漂到闰月；小月三十回退到廿九并标记）。
 *    农历只允许 repeat_rule = yearly（每年）或 none（不重复）；monthly / weekly 拒绝（400）。
 *    也可直接提交 lunar_year / lunar_month / lunar_day / lunar_leap 由服务端换算 target_date；
 *    非法农历日期（如农历二月三十）返回 400 invalid_lunar_date。
 */
import type Database from 'better-sqlite3';
import {
  LUNAR_MAX_SOLAR,
  LUNAR_MIN_SOLAR,
  lunarLeapMonth,
  lunarMonthDays,
  lunarMonthName,
  lunarDayName,
  lunarOccurrenceInLunarYear,
  lunarToSolar,
  nextLunarOccurrenceInfo,
  solarToLunar,
  lunarToLabel,
} from './lunar.js';

export const ANNIVERSARY_KINDS = ['anniversary', 'countdown', 'birthday'] as const;
export type AnniversaryKind = (typeof ANNIVERSARY_KINDS)[number];

export const CALENDAR_TYPES = ['solar', 'lunar'] as const;
export type CalendarType = (typeof CALENDAR_TYPES)[number];

export const REPEAT_RULES = ['none', 'yearly', 'monthly', 'weekly'] as const;
export type RepeatRule = (typeof REPEAT_RULES)[number];

export const ALLOWED_REMIND_DAYS = [1, 3, 7] as const;
export const DEFAULT_REMIND_DAYS: readonly number[] = [1, 3, 7];
export const DEFAULT_MILESTONES: readonly number[] = [100, 365, 1000];
export const TITLE_MAX = 50;
export const NOTE_MAX = 500;
export const MILESTONE_MAX_DAYS = 36500;
export const MILESTONES_MAX_COUNT = 20;
export const TARGET_YEAR_MIN = 1900;
export const TARGET_YEAR_MAX = 2200;
export const UPCOMING_DAYS_DEFAULT = 30;
export const UPCOMING_DAYS_MAX = 36500;

export class AnniversaryValidationError extends Error {
  constructor(
    public code: string,
    message: string,
  ) {
    super(message);
    this.name = 'AnniversaryValidationError';
  }
}

// ---------------------------------------------------------------------------
// 类型
// ---------------------------------------------------------------------------

export interface AnniversaryInput {
  title: string;
  kind: AnniversaryKind;
  target_date: string;
  repeat_rule: RepeatRule;
  calendar_type: CalendarType;
  remind_days: number[];
  milestones: number[];
  note: string;
}

/** 可选的农历日期输入（不落库；服务端校验后换算为公历 target_date 存储）。 */
export interface LunarInputFields {
  lunar_year: number | null;
  lunar_month: number;
  lunar_day: number;
  lunar_leap: boolean;
}

export interface AnniversaryRecord extends AnniversaryInput {
  id: string;
  owner_id: string;
  created_at: string;
  updated_at: string;
}

export interface AnniversaryRow {
  id: string;
  owner_id: string;
  title: string;
  kind: string;
  target_date: string;
  repeat_rule: string;
  calendar_type: string;
  remind_days: string;
  milestones: string;
  note: string | null;
  created_at: string;
  updated_at: string;
  deleted_at?: string | null;
}

export type Direction = 'future' | 'past' | 'today';

export interface Milestone {
  /** days: target + N 天；years: 第 N 个整年周年；days_before: 倒数第 N 天（target - N） */
  type: 'days' | 'years' | 'days_before';
  value: number;
  date: string;
  days_remaining: number;
  label: string;
}

export interface ComputedAnniversary extends AnniversaryRecord {
  direction: Direction;
  /** 下一次发生日；无下一次时为 null（仅 repeat=none 的 anniversary/birthday 已开始后） */
  next_occurrence: string | null;
  /** 距下一次的天数（>=0）；已过期的固定倒数日为负数（-已过天数）；无下一次为 null */
  days_remaining: number | null;
  /** 已过天数（倒数日已过期时 = 已过天数；否则 0） */
  days_passed: number;
  /** 从 target_date 到 today 的总天数（today < target 时为 0） */
  elapsed_days: number;
  /** 截至今天已满的整年数（周年数 / 周岁） */
  years_count: number;
  /** 下一次周年是第几个（today < target 时为 1；无下一次为 null） */
  next_anniversary_number: number | null;
  /** 下一次 occurrence 是否就是今天（days_remaining === 0） */
  is_today: boolean;
  next_milestone: Milestone | null;
}

export interface ReminderItem {
  reminder_type: 'occasion' | 'milestone';
  dedup_key: string;
  anniversary_id: string;
  title: string;
  kind: AnniversaryKind;
  occurrence_date: string;
  /** 提前天数：0 = 当天，1/3/7 = 提前命中 */
  days_before: number;
  label: string;
  message: string;
  acknowledged?: boolean;
}

// ---------------------------------------------------------------------------
// 日历日期纯运算
// ---------------------------------------------------------------------------

export interface DateParts {
  y: number;
  m: number;
  d: number;
}

const DATE_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

export function isLeapYear(y: number): boolean {
  return (y % 4 === 0 && y % 100 !== 0) || y % 400 === 0;
}

export function daysInMonth(y: number, m: number): number {
  if (m === 2) return isLeapYear(y) ? 29 : 28;
  if (m === 4 || m === 6 || m === 9 || m === 11) return 30;
  return 31;
}

/** 严格解析 YYYY-MM-DD；不存在的日期（2025-02-29、2026-04-31、2026-13-01）返回 null。 */
export function parseDateParts(value: unknown): DateParts | null {
  if (typeof value !== 'string') return null;
  const match = DATE_RE.exec(value);
  if (!match) return null;
  const y = Number(match[1]);
  const m = Number(match[2]);
  const d = Number(match[3]);
  if (!Number.isInteger(y) || y < 1 || y > 9999) return null;
  if (!Number.isInteger(m) || m < 1 || m > 12) return null;
  if (!Number.isInteger(d) || d < 1 || d > daysInMonth(y, m)) return null;
  return { y, m, d };
}

export function isValidDateString(value: unknown): value is string {
  return parseDateParts(value) !== null;
}

function pad4(n: number): string {
  return String(n).padStart(4, '0');
}

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

export function formatDateParts(p: DateParts): string {
  return `${pad4(p.y)}-${pad2(p.m)}-${pad2(p.d)}`;
}

function toUtcMs(p: DateParts): number {
  return Date.UTC(p.y, p.m - 1, p.d);
}

function fromUtcMs(ms: number): DateParts {
  const dt = new Date(ms);
  return { y: dt.getUTCFullYear(), m: dt.getUTCMonth() + 1, d: dt.getUTCDate() };
}

/** 日历日期 + n 天（纯日历运算，不经过本地时区）。 */
export function addDays(date: string, n: number): string {
  const p = parseDateParts(date);
  if (!p) throw new Error(`invalid date: ${String(date)}`);
  return formatDateParts(fromUtcMs(toUtcMs(p) + n * 86_400_000));
}

/** to - from 的整天数（可为负）。 */
export function diffDays(from: string, to: string): number {
  const a = parseDateParts(from);
  const b = parseDateParts(to);
  if (!a || !b) throw new Error(`invalid date range: ${String(from)} .. ${String(to)}`);
  return Math.round((toUtcMs(b) - toUtcMs(a)) / 86_400_000);
}

/** -1 / 0 / 1 比较两个日期字符串。 */
export function compareDate(a: string, b: string): number {
  if (a === b) return 0;
  return a < b ? -1 : 1;
}

export function minInt(a: number, b: number): number {
  return a < b ? a : b;
}

/**
 * 某年某月的重复发生日：日号超过当月天数时取当月最后一天（短月取最后一天）。
 * 例：31 号在 2 月 → 28（平年）/29（闰年），在 4 月 → 30。
 */
export function occurrenceInMonth(dayOfMonth: number, y: number, m: number): string {
  const d = minInt(dayOfMonth, daysInMonth(y, m));
  return formatDateParts({ y, m, d });
}

/** 某年的年度发生日：2/29 在平年 → 2/28；其余同月同日。 */
export function occurrenceInYear(month: number, dayOfMonth: number, y: number): string {
  return occurrenceInMonth(dayOfMonth, y, month);
}

/**
 * 重复规则在 >= today 的第一次发生日；anchor（target_date）之前不产生发生日。
 * repeat='none' 时：target >= today 返回 target，否则 null。
 */
export function nextOccurrence(target: string, rule: RepeatRule, today: string): string | null {
  const t = parseDateParts(target);
  const n = parseDateParts(today);
  if (!t || !n) throw new Error(`invalid date: ${String(target)} / ${String(today)}`);
  const targetStr = formatDateParts(t);
  const todayStr = formatDateParts(n);
  if (rule === 'none') return targetStr >= todayStr ? targetStr : null;
  if (targetStr >= todayStr) return targetStr;
  if (rule === 'weekly') {
    const delta = diffDays(targetStr, todayStr);
    const k = Math.ceil(delta / 7);
    return addDays(targetStr, k * 7);
  }
  if (rule === 'monthly') {
    if (n.y < t.y) return targetStr;
    let y = n.y;
    let m = n.m;
    let cand = occurrenceInMonth(t.d, y, m);
    if (cand < todayStr) {
      m += 1;
      if (m > 12) {
        m = 1;
        y += 1;
      }
      cand = occurrenceInMonth(t.d, y, m);
    }
    return cand;
  }
  // yearly
  let y = Math.max(n.y, t.y);
  let cand = occurrenceInYear(t.m, t.d, y);
  if (cand < todayStr) {
    y += 1;
    cand = occurrenceInYear(t.m, t.d, y);
  }
  return cand;
}

/** 截至 today 已满的整年数（today 早于 target 时为 0；2/29 在平年按 2/28 计满）。 */
export function completedYears(target: string, today: string): number {
  const t = parseDateParts(target);
  const n = parseDateParts(today);
  if (!t || !n) throw new Error(`invalid date: ${String(target)} / ${String(today)}`);
  if (formatDateParts(n) < formatDateParts(t)) return 0;
  let years = n.y - t.y;
  const anniversaryThisYear = occurrenceInYear(t.m, t.d, n.y);
  if (anniversaryThisYear > formatDateParts(n)) years -= 1;
  return Math.max(0, years);
}

/** 服务端「今天」：固定按北京时间（UTC+8）取日历日期，避免服务器时区影响。 */
export function beijingToday(now: Date = new Date()): string {
  const t = now.getTime();
  if (!Number.isFinite(t)) return beijingToday(new Date());
  return new Date(t + 8 * 3_600_000).toISOString().slice(0, 10);
}

// ---------------------------------------------------------------------------
// 农历锚点与逐年重复
// ---------------------------------------------------------------------------

interface LunarAnchor {
  lunarYear: number;
  month: number;
  day: number;
  isLeap: boolean;
}

/** 由锚点公历日期推得农历月/日/是否闰月；超出 1900–2100 返回 null。 */
export function lunarAnchorOf(targetDate: string): LunarAnchor | null {
  const l = solarToLunar(targetDate);
  if (!l) return null;
  return { lunarYear: l.lunarYear, month: l.lunarMonth, day: l.lunarDay, isLeap: l.isLeap };
}

/**
 * 农历周年的「已满整年数」：以农历年计，today 所在农历年的对应发生日未到则少算一年。
 * 与公历 completedYears 语义一致（2/29 平年按 2/28 计满 → 农历三十遇小月按廿九计满）。
 */
function lunarCompletedYears(anchor: LunarAnchor, target: string, today: string): number {
  if (today < target) return 0;
  const todayLunar = solarToLunar(today);
  if (!todayLunar) return completedYears(target, today);
  let years = todayLunar.lunarYear - anchor.lunarYear;
  const occ = lunarOccurrenceInLunarYear(todayLunar.lunarYear, anchor.month, anchor.day, anchor.isLeap);
  if (occ !== null && occ > today) years -= 1;
  return Math.max(0, years);
}

/** 农历周年的第 k 个周年（锚点农历年 + k）发生日；越界返回 null。 */
function lunarAnniversaryDate(anchor: LunarAnchor, k: number): string | null {
  return lunarOccurrenceInLunarYear(anchor.lunarYear + k, anchor.month, anchor.day, anchor.isLeap);
}

// ---------------------------------------------------------------------------
// 核心：纪念日计算
// ---------------------------------------------------------------------------

function milestoneLabel(kind: AnniversaryKind, type: Milestone['type'], value: number): string {
  if (type === 'days') return `${value} 天`;
  if (type === 'days_before') return `倒数 ${value} 天`;
  return kind === 'birthday' ? `${value} 周岁` : `${value} 周年`;
}

function nextMilestoneFor(
  record: Pick<AnniversaryRecord, 'kind' | 'target_date' | 'repeat_rule' | 'milestones'> &
    Partial<Pick<AnniversaryRecord, 'calendar_type'>>,
  today: string,
  yearsCount: number,
): Milestone | null {
  const target = parseDateParts(record.target_date);
  if (!target) return null;
  const calendarType: CalendarType = record.calendar_type === 'lunar' ? 'lunar' : 'solar';
  const lunarAnchor = calendarType === 'lunar' ? lunarAnchorOf(record.target_date) : null;
  const candidates: Milestone[] = [];
  if (record.kind === 'countdown') {
    // 倒数日的里程碑 = 倒数第 N 天（target - N 天），只对固定目标（repeat=none）有意义
    if (record.repeat_rule !== 'none' || today > record.target_date) return null;
    for (const m of record.milestones) {
      const date = addDays(record.target_date, -m);
      if (date >= today) {
        candidates.push({
          type: 'days_before',
          value: m,
          date,
          days_remaining: diffDays(today, date),
          label: milestoneLabel(record.kind, 'days_before', m),
        });
      }
    }
  } else {
    for (const m of record.milestones) {
      const date = addDays(record.target_date, m);
      if (date >= today) {
        candidates.push({
          type: 'days',
          value: m,
          date,
          days_remaining: diffDays(today, date),
          label: milestoneLabel(record.kind, 'days', m),
        });
      }
    }
    if (record.repeat_rule !== 'none') {
      const k = yearsCount + 1;
      const yearDate =
        calendarType === 'lunar'
          ? lunarAnchor
            ? lunarAnniversaryDate(lunarAnchor, k)
            : null
          : occurrenceInYear(target.m, target.d, target.y + k);
      if (yearDate !== null && yearDate >= today) {
        candidates.push({
          type: 'years',
          value: k,
          date: yearDate,
          days_remaining: diffDays(today, yearDate),
          label: milestoneLabel(record.kind, 'years', k),
        });
      }
    }
  }
  if (candidates.length === 0) return null;
  candidates.sort((a, b) => {
    if (a.date !== b.date) return a.date < b.date ? -1 : 1;
    // 同一天：整年优先于整数天（“1 周年”比 “365 天” 更直观）
    if (a.type !== b.type) return a.type === 'years' ? -1 : 1;
    return a.value - b.value;
  });
  return candidates[0] ?? null;
}

/**
 * 由一条记录 + 「今天」（YYYY-MM-DD）计算展示所需的全部派生字段。纯函数、可重复调用。
 */
export function computeAnniversary(
  record: Pick<
    AnniversaryRecord,
    'id' | 'title' | 'kind' | 'target_date' | 'repeat_rule' | 'remind_days' | 'milestones'
  > &
    Partial<Pick<AnniversaryRecord, 'owner_id' | 'note' | 'created_at' | 'updated_at' | 'calendar_type'>>,
  today: string,
): ComputedAnniversary {
  if (!parseDateParts(record.target_date)) throw new Error(`invalid target_date: ${String(record.target_date)}`);
  if (!parseDateParts(today)) throw new Error(`invalid today: ${String(today)}`);
  const target = record.target_date;
  const hasRepeat = record.repeat_rule !== 'none';
  const calendarType: CalendarType = record.calendar_type === 'lunar' ? 'lunar' : 'solar';
  const lunarAnchor = calendarType === 'lunar' ? lunarAnchorOf(target) : null;
  const lunarRepeat = calendarType === 'lunar' && hasRepeat && lunarAnchor !== null;
  const elapsed = today >= target ? diffDays(target, today) : 0;
  const years = lunarRepeat ? lunarCompletedYears(lunarAnchor, target, today) : completedYears(target, today);
  const nextFor = (from: string): string | null =>
    lunarRepeat ? (nextLunarOccurrenceInfo(lunarAnchor.month, lunarAnchor.day, lunarAnchor.isLeap, from)?.date ?? null) : nextOccurrence(target, record.repeat_rule, from);

  let direction: Direction;
  let nextOccurrenceDate: string | null;
  let daysRemaining: number | null;
  let daysPassed = 0;
  let nextAnniversaryNumber: number | null;

  if (record.kind === 'countdown') {
    if (!hasRepeat) {
      nextOccurrenceDate = target;
      daysRemaining = diffDays(today, target);
      if (target < today) {
        direction = 'past';
        daysPassed = diffDays(target, today);
      } else {
        direction = target === today ? 'today' : 'future';
      }
      nextAnniversaryNumber = null;
    } else {
      const next = nextFor(today);
      nextOccurrenceDate = next;
      daysRemaining = next === null ? null : diffDays(today, next);
      direction = next === today ? 'today' : 'future';
      daysPassed = target < today ? elapsed : 0;
      nextAnniversaryNumber = null;
    }
  } else {
    // anniversary / birthday
    if (today < target) {
      direction = 'future';
      nextOccurrenceDate = target;
      daysRemaining = diffDays(today, target);
      nextAnniversaryNumber = 1;
    } else if (hasRepeat) {
      const next = nextFor(today);
      nextOccurrenceDate = next;
      daysRemaining = next === null ? null : diffDays(today, next);
      direction = next === today ? 'today' : 'past';
      nextAnniversaryNumber = years + 1;
    } else if (target === today) {
      // 一次性纪念日恰好是今天：下一次 occurrence 就是今天，days_remaining=0
      direction = 'today';
      nextOccurrenceDate = target;
      daysRemaining = 0;
      nextAnniversaryNumber = null;
    } else {
      direction = 'past';
      nextOccurrenceDate = null;
      daysRemaining = null;
      nextAnniversaryNumber = null;
    }
  }

  const nextMilestone = nextMilestoneFor(record, today, years);

  return {
    id: record.id,
    owner_id: record.owner_id ?? '',
    title: record.title,
    kind: record.kind,
    target_date: record.target_date,
    repeat_rule: record.repeat_rule,
    calendar_type: record.calendar_type ?? 'solar',
    remind_days: [...record.remind_days],
    milestones: [...record.milestones],
    note: record.note ?? '',
    created_at: record.created_at ?? '',
    updated_at: record.updated_at ?? '',
    direction,
    next_occurrence: nextOccurrenceDate,
    days_remaining: daysRemaining,
    days_passed: daysPassed,
    elapsed_days: elapsed,
    years_count: years,
    next_anniversary_number: nextAnniversaryNumber,
    is_today: daysRemaining === 0,
    next_milestone: nextMilestone,
  };
}

/**
 * 「即将到来」排序：今天 → 未来（按剩余天数升序）→ 正数/已过
 * （正数里仍有下一次周年的按剩余天数升序；无下一次的按已过天数降序）。稳定兜底按标题、id。
 */
export function sortUpcoming<T extends ComputedAnniversary>(items: readonly T[]): T[] {
  const rank = (d: Direction): number => (d === 'today' ? 0 : d === 'future' ? 1 : 2);
  return [...items].sort((a, b) => {
    if (a.direction !== b.direction) return rank(a.direction) - rank(b.direction);
    if (a.direction === 'future' || a.direction === 'today') {
      const dr = (a.days_remaining ?? 0) - (b.days_remaining ?? 0);
      if (dr !== 0) return dr;
    } else {
      const an = a.days_remaining !== null && a.days_remaining >= 0;
      const bn = b.days_remaining !== null && b.days_remaining >= 0;
      if (an !== bn) return an ? -1 : 1;
      if (an && bn) {
        const dr = (a.days_remaining as number) - (b.days_remaining as number);
        if (dr !== 0) return dr;
      }
      const de = b.elapsed_days - a.elapsed_days;
      if (de !== 0) return de;
    }
    if (a.target_date !== b.target_date) return a.target_date < b.target_date ? -1 : 1;
    if (a.title !== b.title) return a.title < b.title ? -1 : 1;
    return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
  });
}

/**
 * upcoming 的窗口语义：
 *  - 正数中的「已开始」项（anniversary/birthday 且 today >= target）始终保留，便于展示正数分组；
 *  - 其余项要求 days_remaining !== null 且 <= days（今天与窗口内的未来/到期项）。
 */
export function withinUpcomingWindow(c: ComputedAnniversary, days: number): boolean {
  if (c.kind !== 'countdown' && c.direction === 'past') return true;
  if (c.days_remaining === null) return false;
  return c.days_remaining >= 0 && c.days_remaining <= days;
}

// ---------------------------------------------------------------------------
// 提醒（提前 1/3/7 天 + 当天 + 里程碑）
// ---------------------------------------------------------------------------

function occurrenceNoun(kind: AnniversaryKind): string {
  if (kind === 'birthday') return '生日';
  if (kind === 'anniversary') return '纪念日';
  return '倒数日';
}

/**
 * 计算 today 当天应提醒的条目（未去重）：提前 remind_days 命中或当天命中。
 * dedup_key：
 *  - 到期：`${id}:${occurrence}:${days_before}`（occurrence=YYYY-MM-DD，days_before=0/1/3/7）
 *  - 里程碑：`${id}:milestone:${type}:${value}:${date}:${days_before}`
 */
export function buildReminders(
  records: ReadonlyArray<
    Pick<AnniversaryRecord, 'id' | 'title' | 'kind' | 'target_date' | 'repeat_rule' | 'remind_days' | 'milestones'> &
      Partial<Pick<AnniversaryRecord, 'calendar_type' | 'owner_id' | 'note' | 'created_at' | 'updated_at'>>
  >,
  today: string,
): ReminderItem[] {
  if (!parseDateParts(today)) throw new Error(`invalid today: ${String(today)}`);
  const out: ReminderItem[] = [];
  for (const record of records) {
    const c = computeAnniversary(record, today);
    const remindDays = new Set(record.remind_days);
    // 1) 到期提醒：当天必提醒；提前天数只认 1/3/7 且必须在 remind_days 中
    // 注意：重复型周年/生日在「已开始正数」阶段（direction=past）时，next_occurrence 是下一次周年，
    // days_remaining>=0 同样要按提前提醒窗口命中；不能只认 today/future。
    // 已过期的固定倒数日 days_remaining<0；repeat=none 的周年过了当天后 next_occurrence=null，自然不会命中。
    if (c.next_occurrence !== null && c.days_remaining !== null && c.days_remaining >= 0) {
      const daysBefore = c.days_remaining;
      if (daysBefore === 0 || remindDays.has(daysBefore)) {
        const dedupKey = `${c.id}:${c.next_occurrence}:${daysBefore}`;
        const when =
          daysBefore === 0 ? '就是今天' : `还有 ${daysBefore} 天（提前 ${daysBefore} 天提醒）`;
        out.push({
          reminder_type: 'occasion',
          dedup_key: dedupKey,
          anniversary_id: c.id,
          title: c.title,
          kind: c.kind,
          occurrence_date: c.next_occurrence,
          days_before: daysBefore,
          label: daysBefore === 0 ? '今天' : `提前 ${daysBefore} 天`,
          message: `「${c.title}」${occurrenceNoun(c.kind)}${when}`,
        });
      }
    }
    // 2) 里程碑提醒：里程碑当天必提醒；提前天数同样只认 remind_days
    if (c.next_milestone !== null) {
      const ms = c.next_milestone;
      if (ms.days_remaining === 0 || remindDays.has(ms.days_remaining)) {
        const dedupKey = `${c.id}:milestone:${ms.type}:${ms.value}:${ms.date}:${ms.days_remaining}`;
        out.push({
          reminder_type: 'milestone',
          dedup_key: dedupKey,
          anniversary_id: c.id,
          title: c.title,
          kind: c.kind,
          occurrence_date: ms.date,
          days_before: ms.days_remaining,
          label: ms.days_remaining === 0 ? `今天 · ${ms.label}` : `提前 ${ms.days_remaining} 天 · ${ms.label}`,
          message:
            ms.days_remaining === 0
              ? `「${c.title}」今天达成里程碑：${ms.label}`
              : `「${c.title}」即将达成里程碑：${ms.label}（${ms.date}，还有 ${ms.days_remaining} 天）`,
        });
      }
    }
  }
  out.sort((a, b) => {
    if (a.days_before !== b.days_before) return a.days_before - b.days_before;
    if (a.occurrence_date !== b.occurrence_date) return a.occurrence_date < b.occurrence_date ? -1 : 1;
    if (a.reminder_type !== b.reminder_type) return a.reminder_type === 'occasion' ? -1 : 1;
    return a.dedup_key < b.dedup_key ? -1 : a.dedup_key > b.dedup_key ? 1 : 0;
  });
  return out;
}

// ---------------------------------------------------------------------------
// 分享卡片（纯文本 / JSON，摘要不引入图片库）
// ---------------------------------------------------------------------------

export interface ShareCard {
  title: string;
  kind: AnniversaryKind;
  kind_label: string;
  direction: Direction;
  headline: string;
  big_number: number;
  big_number_label: string;
  date_label: string;
  next_label: string | null;
  milestone_label: string | null;
  note: string | null;
  footer: string;
}

export interface ShareCardResult {
  generated_for: string;
  card: ShareCard;
  text: string;
}

const KIND_LABELS: Record<AnniversaryKind, string> = {
  anniversary: '纪念日',
  birthday: '生日',
  countdown: '倒数日',
};

const REPEAT_LABELS: Record<RepeatRule, string> = {
  none: '不重复',
  yearly: '每年',
  monthly: '每月',
  weekly: '每周',
};

export function kindLabel(kind: AnniversaryKind): string {
  return KIND_LABELS[kind] ?? '纪念日';
}

export function repeatLabel(rule: RepeatRule): string {
  return REPEAT_LABELS[rule] ?? '不重复';
}

function roundLabel(c: ComputedAnniversary): string {
  if (c.kind === 'birthday') return `${c.years_count} 周岁`;
  return `${c.years_count} 周年`;
}

/** 生成分享卡片 JSON + 可直接复制/渲染的纯文本。 */
export function buildShareCard(
  record: Pick<
    AnniversaryRecord,
    'id' | 'title' | 'kind' | 'target_date' | 'repeat_rule' | 'remind_days' | 'milestones'
  > &
    Partial<Pick<AnniversaryRecord, 'owner_id' | 'note' | 'created_at' | 'updated_at' | 'calendar_type'>>,
  today: string,
): ShareCardResult {
  const c = computeAnniversary(record, today);
  const lunarLabel = c.calendar_type === 'lunar' ? lunarToLabel(c.target_date) : '';
  let headline: string;
  let bigNumber: number;
  let bigLabel: string;
  let dateLabel: string;
  let nextLabel: string | null = null;

  if (c.kind === 'countdown') {
    if (c.direction === 'today') {
      headline = '就是今天';
      bigNumber = 0;
      bigLabel = '天';
      dateLabel = `目标日 ${c.target_date}`;
    } else if (c.direction === 'past') {
      headline = '已过';
      bigNumber = c.days_passed;
      bigLabel = '天';
      dateLabel = `目标日 ${c.target_date}`;
    } else {
      headline = '还有';
      bigNumber = c.days_remaining ?? 0;
      bigLabel = '天';
      dateLabel = `目标日 ${c.target_date}`;
      if (c.repeat_rule !== 'none') nextLabel = `每${repeatLabel(c.repeat_rule).replace('每', '')}重复`;
    }
  } else if (c.direction === 'future') {
    headline = '还有';
    bigNumber = c.days_remaining ?? 0;
    bigLabel = '天';
    dateLabel = `${c.kind === 'birthday' ? '生日' : '纪念日'} ${c.target_date}`;
  } else {
    headline = c.kind === 'birthday' ? '已走过' : '已相伴';
    bigNumber = c.elapsed_days;
    bigLabel = '天';
    dateLabel = `自 ${c.target_date}`;
    if (c.direction === 'today') {
      nextLabel = c.years_count > 0 ? `今天正是${roundLabel(c)}` : '今天就是第一天';
    } else if (c.next_occurrence !== null && c.days_remaining !== null) {
      const ord = c.kind === 'birthday' ? `第 ${c.next_anniversary_number ?? c.years_count + 1} 个生日` : `第 ${c.next_anniversary_number ?? c.years_count + 1} 个周年`;
      nextLabel = `${ord} ${c.next_occurrence}（还有 ${c.days_remaining} 天）`;
    } else {
      nextLabel = `已走过 ${c.years_count} 整年`;
    }
  }

  let milestoneLabel: string | null = null;
  if (c.next_milestone) {
    const ms = c.next_milestone;
    milestoneLabel =
      ms.days_remaining === 0
        ? `今天达成里程碑 · ${ms.label}`
        : `下一个里程碑 · ${ms.label}（${ms.date}，还有 ${ms.days_remaining} 天）`;
  }

  const footer = '—— LifeOS 纪念日';
  const note = c.note.trim();
  const lines: string[] = [];
  lines.push(`「${c.title}」`);
  lines.push(`${kindLabel(c.kind)} · ${repeatLabel(c.repeat_rule)}${c.kind === 'birthday' ? '' : c.kind === 'anniversary' ? '纪念' : ''}`);
  lines.push(`${headline} ${bigNumber} ${bigLabel}`);
  lines.push(dateLabel);
  if (lunarLabel) lines.push(`农历日期：${lunarLabel}`);
  if (nextLabel) lines.push(nextLabel);
  if (milestoneLabel) lines.push(milestoneLabel);
  if (note) lines.push(note);
  lines.push(footer);

  const card: ShareCard = {
    title: c.title,
    kind: c.kind,
    kind_label: kindLabel(c.kind),
    direction: c.direction,
    headline,
    big_number: bigNumber,
    big_number_label: bigLabel,
    date_label: dateLabel,
    next_label: nextLabel,
    milestone_label: milestoneLabel,
    note: note ? note : null,
    footer,
  };
  return { generated_for: today, card, text: lines.join('\n') };
}

// ---------------------------------------------------------------------------
// 输入校验（严格）
// ---------------------------------------------------------------------------

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

const CONTROL_RE = /[\u0000-\u001f\u007f]/;
const CREATE_ALLOWED = new Set([
  'title',
  'kind',
  'target_date',
  'repeat_rule',
  'calendar_type',
  'lunar_year',
  'lunar_month',
  'lunar_day',
  'lunar_leap',
  'remind_days',
  'milestones',
  'note',
  'owner_id',
]);
const UPDATE_ALLOWED = new Set([
  'title',
  'kind',
  'target_date',
  'repeat_rule',
  'calendar_type',
  'lunar_year',
  'lunar_month',
  'lunar_day',
  'lunar_leap',
  'remind_days',
  'milestones',
  'note',
  'owner_id',
]);

function charLength(s: string): number {
  return [...s].length;
}

export function validateTitle(raw: unknown): string {
  if (typeof raw !== 'string') throw new AnniversaryValidationError('invalid_title', 'title 必须是字符串');
  const title = raw.trim();
  if (title.length === 0) throw new AnniversaryValidationError('invalid_title', '标题不能为空');
  if (CONTROL_RE.test(title)) throw new AnniversaryValidationError('invalid_title', '标题不能包含换行或控制字符');
  if (charLength(title) > TITLE_MAX) {
    throw new AnniversaryValidationError('invalid_title', `标题最长 ${TITLE_MAX} 个字符`);
  }
  return title;
}

export function validateKind(raw: unknown): AnniversaryKind {
  if (typeof raw !== 'string' || !(ANNIVERSARY_KINDS as readonly string[]).includes(raw)) {
    throw new AnniversaryValidationError('invalid_kind', 'kind 只允许 anniversary / countdown / birthday');
  }
  return raw as AnniversaryKind;
}

export function validateRepeatRule(raw: unknown): RepeatRule {
  if (typeof raw !== 'string' || !(REPEAT_RULES as readonly string[]).includes(raw)) {
    throw new AnniversaryValidationError('invalid_repeat_rule', 'repeat_rule 只允许 none / yearly / monthly / weekly');
  }
  return raw as RepeatRule;
}

export function validateTargetDate(raw: unknown): string {
  if (typeof raw !== 'string') throw new AnniversaryValidationError('invalid_target_date', 'target_date 必须是 YYYY-MM-DD 字符串');
  const p = parseDateParts(raw);
  if (!p) throw new AnniversaryValidationError('invalid_target_date', 'target_date 不是合法的公历日期（YYYY-MM-DD）');
  if (p.y < TARGET_YEAR_MIN || p.y > TARGET_YEAR_MAX) {
    throw new AnniversaryValidationError(
      'invalid_target_date',
      `target_date 年份需在 ${TARGET_YEAR_MIN}–${TARGET_YEAR_MAX} 之间`,
    );
  }
  return raw;
}

export function validateCalendarType(raw: unknown): CalendarType {
  if (raw === undefined) return 'solar';
  if (raw === 'solar' || raw === 'lunar') return raw;
  throw new AnniversaryValidationError('invalid_calendar_type', "calendar_type 只支持 'solar'（公历）或 'lunar'（农历）");
}

function parseLunarInputFields(raw: Record<string, unknown>): LunarInputFields | null {
  const keys = ['lunar_year', 'lunar_month', 'lunar_day', 'lunar_leap'];
  if (!keys.some((k) => raw[k] !== undefined)) return null;
  const monthRaw = raw['lunar_month'];
  const dayRaw = raw['lunar_day'];
  if (typeof monthRaw !== 'number' || !Number.isInteger(monthRaw) || monthRaw < 1 || monthRaw > 12) {
    throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_month 必须是 1–12 的整数（正月=1，腊月=12）');
  }
  if (typeof dayRaw !== 'number' || !Number.isInteger(dayRaw) || dayRaw < 1 || dayRaw > 30) {
    throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_day 必须是 1–30 的整数（初一=1，三十=30）');
  }
  let leap = false;
  const leapRaw = raw['lunar_leap'];
  if (leapRaw !== undefined) {
    if (leapRaw === true || leapRaw === 1) leap = true;
    else if (leapRaw === false || leapRaw === 0) leap = false;
    else throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_leap 只接受 true/false 或 1/0');
  }
  let year: number | null = null;
  const yearRaw = raw['lunar_year'];
  if (yearRaw !== undefined) {
    if (typeof yearRaw !== 'number' || !Number.isInteger(yearRaw) || yearRaw < 1900 || yearRaw > 2100) {
      throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_year 必须是 1900–2100 的整数');
    }
    year = yearRaw;
  }
  return { lunar_year: year, lunar_month: monthRaw, lunar_day: dayRaw, lunar_leap: leap };
}

/** 校验农历日期字段并换算为公历锚点日期；非法（如二月三十、无该闰月）抛 invalid_lunar_date。 */
function resolveLunarTarget(fields: LunarInputFields, fallbackYear: number): string {
  const year = fields.lunar_year ?? fallbackYear;
  if (year < 1900 || year > 2100) {
    throw new AnniversaryValidationError('invalid_lunar_date', '农历年份需在 1900–2100 之间');
  }
  if (fields.lunar_leap && lunarLeapMonth(year) !== fields.lunar_month) {
    const leap = lunarLeapMonth(year);
    throw new AnniversaryValidationError(
      'invalid_lunar_date',
      `农历 ${year} 年没有闰${lunarMonthName(fields.lunar_month)}（该年${leap ? `闰${lunarMonthName(leap)}` : '无闰月'}），不能选择闰月`,
    );
  }
  const maxDay = lunarMonthDays(year, fields.lunar_month, fields.lunar_leap);
  if (maxDay === 0 || fields.lunar_day > maxDay) {
    throw new AnniversaryValidationError(
      'invalid_lunar_date',
      `农历 ${year} 年${lunarMonthName(fields.lunar_month, fields.lunar_leap)}共 ${maxDay} 天，没有「${lunarDayName(fields.lunar_day)}」`,
    );
  }
  const solar = lunarToSolar(year, fields.lunar_month, fields.lunar_day, fields.lunar_leap);
  if (!solar) {
    throw new AnniversaryValidationError('invalid_lunar_date', '农历日期无法换算为公历日期，请检查月份/日期/闰月');
  }
  return solar;
}

function fallbackLunarYear(dateStr: string | null | undefined, today: string): number {
  if (dateStr) {
    const l = solarToLunar(dateStr);
    if (l) return l.lunarYear;
  }
  return solarToLunar(today)?.lunarYear ?? 2026;
}

export function validateRemindDays(raw: unknown): number[] {
  if (!Array.isArray(raw)) throw new AnniversaryValidationError('invalid_remind_days', 'remind_days 必须是数组');
  const out: number[] = [];
  const seen = new Set<number>();
  for (const v of raw) {
    if (typeof v !== 'number' || !Number.isInteger(v) || !(ALLOWED_REMIND_DAYS as readonly number[]).includes(v)) {
      throw new AnniversaryValidationError('invalid_remind_days', 'remind_days 只允许 1 / 3 / 7（整数）');
    }
    if (seen.has(v)) throw new AnniversaryValidationError('invalid_remind_days', 'remind_days 不能包含重复项');
    seen.add(v);
    out.push(v);
  }
  if (out.length > ALLOWED_REMIND_DAYS.length) {
    throw new AnniversaryValidationError('invalid_remind_days', 'remind_days 最多 3 项');
  }
  out.sort((a, b) => a - b);
  return out;
}

export function validateMilestones(raw: unknown): number[] {
  if (!Array.isArray(raw)) throw new AnniversaryValidationError('invalid_milestones', 'milestones 必须是数组');
  if (raw.length > MILESTONES_MAX_COUNT) {
    throw new AnniversaryValidationError('invalid_milestones', `milestones 最多 ${MILESTONES_MAX_COUNT} 项`);
  }
  const out: number[] = [];
  const seen = new Set<number>();
  for (const v of raw) {
    if (typeof v !== 'number' || !Number.isInteger(v) || v < 1 || v > MILESTONE_MAX_DAYS) {
      throw new AnniversaryValidationError(
        'invalid_milestones',
        `milestones 每项必须是 1–${MILESTONE_MAX_DAYS} 的整数（天数）`,
      );
    }
    if (seen.has(v)) throw new AnniversaryValidationError('invalid_milestones', 'milestones 不能包含重复项');
    seen.add(v);
    out.push(v);
  }
  out.sort((a, b) => a - b);
  return out;
}

export function validateNote(raw: unknown): string {
  if (typeof raw !== 'string') throw new AnniversaryValidationError('invalid_note', 'note 必须是字符串');
  const note = raw.trim();
  if (note.includes('\u0000')) throw new AnniversaryValidationError('invalid_note', '备注不能包含空字符');
  if (charLength(note) > NOTE_MAX) throw new AnniversaryValidationError('invalid_note', `备注最长 ${NOTE_MAX} 个字符`);
  return note;
}

function normalizedCreateObject(raw: unknown): Record<string, unknown> {
  if (!isPlainObject(raw)) throw new AnniversaryValidationError('invalid_body', '请求体需为 JSON 对象');
  for (const key of Object.keys(raw)) {
    if (!CREATE_ALLOWED.has(key)) throw new AnniversaryValidationError('unknown_field', `不支持的字段：${key}`);
  }
  return raw;
}

/** 校验上下文：today 用于农历字段缺省年份；existing 用于局部更新时承接原记录的农历年/日历类型。 */
export interface ValidateLunarContext {
  today?: string;
  existing?: Pick<AnniversaryRecord, 'target_date' | 'calendar_type'>;
}

/** 创建校验：返回规范化后的完整输入；任何非法字段抛 AnniversaryValidationError。 */
export function validateCreateInput(rawBody: unknown, opts?: ValidateLunarContext): AnniversaryInput {
  const raw = normalizedCreateObject(rawBody);
  if (raw['kind'] === undefined) throw new AnniversaryValidationError('invalid_kind', 'kind 必填');
  const kind = validateKind(raw['kind']);
  const title = validateTitle(raw['title']);
  const calendarType = validateCalendarType(raw['calendar_type']);
  const repeatRule =
    raw['repeat_rule'] === undefined
      ? kind === 'countdown'
        ? 'none'
        : 'yearly'
      : validateRepeatRule(raw['repeat_rule']);
  const today = opts?.today ?? beijingToday();
  const rawTarget = raw['target_date'] !== undefined ? validateTargetDate(raw['target_date']) : null;
  const lunarFields = parseLunarInputFields(raw);
  let targetDate: string;
  if (lunarFields) {
    if (calendarType !== 'lunar') {
      throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_month / lunar_day 等农历字段仅在 calendar_type=lunar 时可用');
    }
    targetDate = resolveLunarTarget(lunarFields, fallbackLunarYear(rawTarget, today));
  } else {
    if (rawTarget === null) throw new AnniversaryValidationError('invalid_target_date', 'target_date 必须是 YYYY-MM-DD 字符串');
    targetDate = rawTarget;
  }
  if (calendarType === 'lunar') {
    if (!solarToLunar(targetDate)) {
      throw new AnniversaryValidationError('invalid_target_date', `农历仅支持 ${LUNAR_MIN_SOLAR} 至 ${LUNAR_MAX_SOLAR} 范围内的公历日期`);
    }
    if (repeatRule !== 'yearly' && repeatRule !== 'none') {
      throw new AnniversaryValidationError('invalid_repeat_rule', '农历日期仅支持每年重复（yearly）或不重复（none）');
    }
  }
  const remindDays = raw['remind_days'] === undefined ? [...DEFAULT_REMIND_DAYS] : validateRemindDays(raw['remind_days']);
  const milestones = raw['milestones'] === undefined ? [...DEFAULT_MILESTONES] : validateMilestones(raw['milestones']);
  const note = raw['note'] === undefined ? '' : validateNote(raw['note']);
  return {
    title,
    kind,
    target_date: targetDate,
    repeat_rule: repeatRule,
    calendar_type: calendarType,
    remind_days: remindDays,
    milestones,
    note,
  };
}

/** 更新校验：局部更新；至少一个可写字段；未知字段 / 非法值一律 400。 */
export function validateUpdateInput(rawBody: unknown, opts?: ValidateLunarContext): Partial<AnniversaryInput> {
  if (!isPlainObject(rawBody)) throw new AnniversaryValidationError('invalid_body', '请求体需为 JSON 对象');
  for (const key of Object.keys(rawBody)) {
    if (!UPDATE_ALLOWED.has(key)) throw new AnniversaryValidationError('unknown_field', `不支持的字段：${key}`);
  }
  const raw = rawBody;
  const out: Partial<AnniversaryInput> = {};
  if (raw['title'] !== undefined) out.title = validateTitle(raw['title']);
  if (raw['kind'] !== undefined) out.kind = validateKind(raw['kind']);
  if (raw['target_date'] !== undefined) out.target_date = validateTargetDate(raw['target_date']);
  if (raw['repeat_rule'] !== undefined) out.repeat_rule = validateRepeatRule(raw['repeat_rule']);
  if (raw['calendar_type'] !== undefined) out.calendar_type = validateCalendarType(raw['calendar_type']);
  if (raw['remind_days'] !== undefined) out.remind_days = validateRemindDays(raw['remind_days']);
  if (raw['milestones'] !== undefined) out.milestones = validateMilestones(raw['milestones']);
  if (raw['note'] !== undefined) out.note = validateNote(raw['note']);
  const lunarFields = parseLunarInputFields(raw);
  const finalCalendar: CalendarType = out.calendar_type ?? (opts?.existing?.calendar_type === 'lunar' ? 'lunar' : 'solar');
  if (lunarFields) {
    if (finalCalendar !== 'lunar') {
      throw new AnniversaryValidationError('invalid_lunar_date', 'lunar_month / lunar_day 等农历字段仅在 calendar_type=lunar 时可用');
    }
    const today = opts?.today ?? beijingToday();
    const fallbackYear = fallbackLunarYear(opts?.existing?.target_date ?? out.target_date ?? null, today);
    out.target_date = resolveLunarTarget(lunarFields, fallbackYear);
  }
  if (finalCalendar === 'lunar') {
    if (out.repeat_rule !== undefined && out.repeat_rule !== 'yearly' && out.repeat_rule !== 'none') {
      throw new AnniversaryValidationError('invalid_repeat_rule', '农历日期仅支持每年重复（yearly）或不重复（none）');
    }
    if (out.target_date !== undefined && !solarToLunar(out.target_date)) {
      throw new AnniversaryValidationError('invalid_target_date', `农历仅支持 ${LUNAR_MIN_SOLAR} 至 ${LUNAR_MAX_SOLAR} 范围内的公历日期`);
    }
  }
  if (Object.keys(out).length === 0) {
    throw new AnniversaryValidationError('empty_update', '至少提供一个可更新字段（title/kind/target_date/repeat_rule/calendar_type/lunar_month/lunar_day/remind_days/milestones/note）');
  }
  return out;
}

// ---------------------------------------------------------------------------
// 数据库行 <-> 记录
// ---------------------------------------------------------------------------

export function parseRemindDaysStored(text: unknown): number[] {
  if (typeof text !== 'string') return [...DEFAULT_REMIND_DAYS];
  try {
    const parsed: unknown = JSON.parse(text);
    if (!Array.isArray(parsed)) return [...DEFAULT_REMIND_DAYS];
    const out: number[] = [];
    for (const v of parsed) {
      if (typeof v === 'number' && Number.isInteger(v) && (ALLOWED_REMIND_DAYS as readonly number[]).includes(v) && !out.includes(v)) {
        out.push(v);
      }
    }
    out.sort((a, b) => a - b);
    return out;
  } catch {
    return [...DEFAULT_REMIND_DAYS];
  }
}

export function parseMilestonesStored(text: unknown): number[] {
  if (typeof text !== 'string') return [...DEFAULT_MILESTONES];
  try {
    const parsed: unknown = JSON.parse(text);
    if (!Array.isArray(parsed)) return [...DEFAULT_MILESTONES];
    const out: number[] = [];
    for (const v of parsed) {
      if (
        typeof v === 'number' &&
        Number.isInteger(v) &&
        v >= 1 &&
        v <= MILESTONE_MAX_DAYS &&
        !out.includes(v) &&
        out.length < MILESTONES_MAX_COUNT
      ) {
        out.push(v);
      }
    }
    out.sort((a, b) => a - b);
    return out;
  } catch {
    return [...DEFAULT_MILESTONES];
  }
}

/** 行 → 领域记录；target_date 非法或 kind 未知返回 null（读取时跳过损坏行，不 500）。 */
export function rowToRecord(row: AnniversaryRow): AnniversaryRecord | null {
  if (!row || typeof row.id !== 'string' || typeof row.owner_id !== 'string') return null;
  if (!parseDateParts(row.target_date)) return null;
  const kind: AnniversaryKind = (ANNIVERSARY_KINDS as readonly string[]).includes(row.kind)
    ? (row.kind as AnniversaryKind)
    : 'anniversary';
  const repeat: RepeatRule = (REPEAT_RULES as readonly string[]).includes(row.repeat_rule)
    ? (row.repeat_rule as RepeatRule)
    : 'none';
  return {
    id: row.id,
    owner_id: row.owner_id,
    title: typeof row.title === 'string' ? row.title : '',
    kind,
    target_date: row.target_date,
    repeat_rule: repeat,
    calendar_type: row.calendar_type === 'lunar' ? 'lunar' : 'solar',
    remind_days: parseRemindDaysStored(row.remind_days),
    milestones: parseMilestonesStored(row.milestones),
    note: typeof row.note === 'string' ? row.note : '',
    created_at: row.created_at ?? '',
    updated_at: row.updated_at ?? '',
  };
}

/**
 * 幂等建表（模块自持；不改 schema.sql / db/index.ts）。
 * 必须在每次读写前调用，老库首次访问也会自动补表。
 */
export function ensureAnniversaryTables(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS anniversary_reminder_log (
      owner_id        TEXT NOT NULL,
      dedup_key       TEXT NOT NULL,
      anniversary_id  TEXT NOT NULL,
      reminder_type   TEXT NOT NULL,
      occurrence_date TEXT NOT NULL,
      days_before     INTEGER NOT NULL,
      logged_at       TEXT NOT NULL,
      PRIMARY KEY (owner_id, dedup_key)
    );
    CREATE INDEX IF NOT EXISTS idx_anniv_reminder_log_item ON anniversary_reminder_log(owner_id, anniversary_id);
  `);
  const existing = db
    .prepare(`SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'anniversaries'`)
    .get() as { sql?: string } | undefined;
  if (!existing) {
    createAnniversariesTable(db);
  } else if (existing.sql && /CHECK\s*\(\s*calendar_type\s+IN\s*\(\s*'solar'\s*\)\s*\)/i.test(existing.sql)) {
    // 旧库约束只允许 solar：重建表以允许 lunar（保留全部数据；不改 schema.sql / db/index.ts）。
    db.transaction(() => {
      db.exec(`DROP TABLE IF EXISTS anniversaries_legacy_v15`);
      db.exec(`ALTER TABLE anniversaries RENAME TO anniversaries_legacy_v15`);
      createAnniversariesTable(db);
      db.exec(`
        INSERT INTO anniversaries
          (id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at, deleted_at)
        SELECT id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at, deleted_at
          FROM anniversaries_legacy_v15
      `);
      db.exec(`DROP TABLE anniversaries_legacy_v15`);
    })();
  }
  db.exec(`CREATE INDEX IF NOT EXISTS idx_anniversaries_owner ON anniversaries(owner_id, target_date);`);
}

function createAnniversariesTable(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS anniversaries (
      id            TEXT PRIMARY KEY,
      owner_id      TEXT NOT NULL,
      title         TEXT NOT NULL,
      kind          TEXT NOT NULL CHECK (kind IN ('anniversary','countdown','birthday')),
      target_date   TEXT NOT NULL,
      repeat_rule   TEXT NOT NULL DEFAULT 'none' CHECK (repeat_rule IN ('none','yearly','monthly','weekly')),
      calendar_type TEXT NOT NULL DEFAULT 'solar' CHECK (calendar_type IN ('solar','lunar')),
      remind_days   TEXT NOT NULL DEFAULT '[1,3,7]',
      milestones    TEXT NOT NULL DEFAULT '[100,365,1000]',
      note          TEXT NOT NULL DEFAULT '',
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL,
      deleted_at    TEXT
    );
  `);
}

/** 读取本人全部未删除记录（已按 owner 过滤）。 */
export function listOwnRecords(db: Database.Database, ownerId: string): AnniversaryRecord[] {
  ensureAnniversaryTables(db);
  const rows = db
    .prepare(`SELECT * FROM anniversaries WHERE owner_id = ? AND deleted_at IS NULL ORDER BY target_date ASC, created_at ASC, id ASC`)
    .all(ownerId) as AnniversaryRow[];
  const out: AnniversaryRecord[] = [];
  for (const row of rows) {
    const rec = rowToRecord(row);
    if (rec) out.push(rec);
  }
  return out;
}
