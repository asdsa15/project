/**
 * iCalendar（RFC 5545）导出工具（LifeOS 1.5.1 日历订阅）。
 *
 * 纯函数、不碰数据库：export.ts 负责按可见性查行，这里负责把「课程 / 考试 / 家庭事件」
 * 转成 VEVENT 并生成 VCALENDAR 文本。
 *
 * 时间口径：
 * - 所有时间都按家庭所在时区 Asia/Shanghai（北京时间，UTC+8，无夏令时）书写；
 * - 定时事件用 `DTSTART;TZID=Asia/Shanghai:YYYYMMDDTHHMMSS`（本地墙上时间）+ 内嵌固定 +0800 的
 *   VTIMEZONE，日历客户端无需再查时区库；全天事件用 `VALUE=DATE`，DTEND 为次日（排他）。
 * - 数据库里的日期时间若带 `Z`/偏移量，先换算到北京时间再写；不带时区的按北京时间墙上时间理解。
 *
 * 课程 → 每周重复：
 * - `courses` 只有星期几 + 第几节 + 起止周 + 单双周（all/odd/even），没有具体日期；第 1 周周一取
 *   课程所有者的 `member_settings.term_start_date`，缺失时回退到与客户端 AppState.termStartDate
 *   默认值一致的 2026-09-07。
 * - 节次起止时间沿用客户端 lib/utils/course_time.dart 的默认作息（第 1..12 节，每节 45 分钟，
 *   课间 10 分钟、午休/晚休更长）。查不到节次（例如第 13 节）或星期/节次非法的课程直接跳过，
 *   不臆造时间；`end_period < start_period` 同样跳过。
 * - 全部周次：`RRULE:FREQ=WEEKLY;BYDAY=..;COUNT=N`；单/双周：从第一个匹配周开始
 *   `INTERVAL=2`，COUNT 为区间内匹配的周数。
 *
 * 考试 → 单次日程：`exams.exam_date` 只有日期（或带时间）时，全天/定时单次事件；带时间的默认按
 * 1 小时时长处理（表里没有结束时间）。
 *
 * 家庭事件：
 * - `repeat_yearly = 1` 且非农历 → 全天 + `RRULE:FREQ=YEARLY`；
 * - 农历纪念日（`lunar_flag = 1`）的农历日期每年对应的公历日期不同，无法用公历 YEARLY 规则准确
 *   表达：只导出当天一次的全天事件，并在描述里写明农历日期与手动重复提示（保持既有导出契约与
 *   RSS/订阅端 VEVENT 数量稳定；农历换算与 `anniversaries` 共用 `lib/lunar.ts`）；
 * - 其它 → 单次事件（无时间则全天）。
 */

import { solarToLunar } from './lunar.js';

export const BEIJING_TZ = 'Asia/Shanghai';

/** 与客户端 lib/utils/course_time.dart 的 kPeriodStartTimes 一致（第 1..12 节）。 */
export const PERIOD_START_TIMES: Readonly<Record<number, string>> = {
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

/** 与客户端 lib/utils/course_time.dart 的 kPeriodEndTimes 一致（第 1..12 节）。 */
export const PERIOD_END_TIMES: Readonly<Record<number, string>> = {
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

/** 与客户端 AppState.termStartDate 默认值一致：未设置学期开始日时的第 1 周周一。 */
export const DEFAULT_TERM_START = '2026-09-07';

const WEEKDAY_CODES: Readonly<Record<number, string>> = {
  1: 'MO',
  2: 'TU',
  3: 'WE',
  4: 'TH',
  5: 'FR',
  6: 'SA',
  7: 'SU',
};

/** 墙上时间：date 为 YYYY-MM-DD；time 为 24 小时制 HH:mm，null 表示全天事件。 */
export interface WallTime {
  date: string;
  time: string | null;
}

export interface IcsEvent {
  uid: string;
  summary: string;
  start: WallTime;
  /** 仅定时事件使用（与 start.date 同日）；全天事件自动取 start.date 次日。 */
  end?: WallTime;
  rrule?: string;
  description?: string;
  location?: string;
  categories?: string[];
}

export interface CourseExportRow {
  id: string;
  name: string;
  teacher?: string | null;
  location?: string | null;
  weekday: number;
  start_period: number;
  end_period: number;
  start_week: number;
  end_week: number;
  parity?: string | null;
}

export interface ExamExportRow {
  id: string;
  name: string;
  exam_date: string;
  notes?: string | null;
}

export interface FamilyEventExportRow {
  id: string;
  title: string;
  event_date: string;
  lunar_flag?: number | null;
  repeat_yearly?: number | null;
  category?: string | null;
  notes?: string | null;
}

// ---------------------------------------------------------------------------
// 文本转义与折行
// ---------------------------------------------------------------------------

/**
 * 按 RFC 5545 §3.3.11 转义 TEXT 值：反斜杠、分号、逗号前加 `\`，换行写成字面量 `\n`。
 * 其它控制字符（NUL、VT 等）在 iCalendar 里不合法，直接剔除；`\r\n`/`\r` 统一成 `\n`。
 * 注意：必须由调用方先转义再折行（折行只看字节数）。
 */
export function escapeIcsText(value: unknown): string {
  return String(value ?? '')
    .replace(/\r\n|\r/g, '\n')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '')
    .replace(/\\/g, '\\\\')
    .replace(/;/g, '\\;')
    .replace(/,/g, '\\,')
    .replace(/\n/g, '\\n');
}

/**
 * 把一行内容折成每行不超过 maxBytes（默认 75）个 UTF-8 字节的物理行（RFC 5545 §3.1）。
 * 续行以一个空格开头（该空格计入 75 字节）；只在完整 Unicode 码点边界处断开，绝不会把
 * 多字节字符 / 代理对切成两半，所以每个物理行单独按 UTF-8 解码都不会出现乱码。
 * 返回用 CRLF 连接的物理行（不含末尾 CRLF）。
 */
export function foldIcsLine(line: string, maxBytes = 75): string {
  const encoder = new TextEncoder();
  if (encoder.encode(line).length <= maxBytes) return line;
  const out: string[] = [];
  let cur = '';
  let curBytes = 0;
  for (const ch of line) {
    const b = encoder.encode(ch).length;
    if (curBytes + b > maxBytes && cur.length > 0) {
      out.push(cur);
      // 续行以空格开头，空格本身占 1 字节并计入下一行的预算
      cur = ` ${ch}`;
      curBytes = 1 + b;
    } else {
      cur += ch;
      curBytes += b;
    }
  }
  if (cur.length > 0) out.push(cur);
  return out.join('\r\n');
}

/** 把含 CRLF/LF 的整份 iCalendar 文本逐行（保留折行）折到 75 字节以内，输出 CRLF 行尾。 */
export function foldIcsText(text: string, maxBytes = 75): string {
  const physical = text.split(/\r\n|\n|\r/);
  const out: string[] = [];
  for (const line of physical) {
    if (line.length === 0 && physical[physical.length - 1] === line) continue;
    out.push(foldIcsLine(line, maxBytes));
  }
  return `${out.join('\r\n')}\r\n`;
}

// ---------------------------------------------------------------------------
// 日期时间解析与格式化
// ---------------------------------------------------------------------------

function validYmd(y: number, m: number, d: number): boolean {
  if (!Number.isInteger(y) || !Number.isInteger(m) || !Number.isInteger(d)) return false;
  if (m < 1 || m > 12 || d < 1 || d > 31) return false;
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

function ymd(y: number, m: number, d: number): string {
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

/** 纯日期 YYYY-MM-DD（校验真实存在的公历日期），失败返回 null。 */
export function parseIsoDate(value: unknown): { y: number; m: number; d: number } | null {
  const s = String(value ?? '').trim();
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  return validYmd(y, mo, d) ? { y, m: mo, d } : null;
}

/** 在 YYYY-MM-DD 上加减天数（按 UTC 正午算，避开任何时区/DST 干扰）。 */
export function addDays(date: string, days: number): string {
  const parsed = parseIsoDate(date);
  if (!parsed) return date;
  const dt = new Date(Date.UTC(parsed.y, parsed.m - 1, parsed.d + days, 12));
  return ymd(dt.getUTCFullYear(), dt.getUTCMonth() + 1, dt.getUTCDate());
}

function normalizeOffset(tz: string): string {
  if (tz === 'Z' || tz === 'z') return 'Z';
  const m = /^([+-])(\d{2}):?(\d{2})$/.exec(tz);
  if (!m) return 'Z';
  return `${m[1]}${m[2]}:${m[3]}`;
}

/**
 * 解析数据库里的日期/时间文本为北京时间墙上时间。
 * - `YYYY-MM-DD` → 全天；
 * - `YYYY-MM-DD HH:mm[:ss[.sss]]` / `YYYY-MM-DDTHH:mm...`：
 *   - 带 `Z` 或 `±HH:mm`/`±HHmm` → 按绝对时刻换算到 UTC+8；
 *   - 不带时区 → 视为北京时间墙上时间；
 * - forceAllDay=true 时忽略时间部分（纪念日/生日按全天处理）；
 * - 无法识别或日期非法 → null（调用方跳过该行）。
 */
export function parseWallTime(value: unknown, opts?: { forceAllDay?: boolean }): WallTime | null {
  const s = String(value ?? '').trim();
  if (!s) return null;
  const dm = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
  if (dm) {
    const y = Number(dm[1]);
    const mo = Number(dm[2]);
    const d = Number(dm[3]);
    if (!validYmd(y, mo, d)) return null;
    return { date: ymd(y, mo, d), time: null };
  }
  const tm =
    /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?\s*(Z|[+-]\d{2}:?\d{2})?$/i.exec(s);
  if (!tm) return null;
  const y = Number(tm[1]);
  const mo = Number(tm[2]);
  const d = Number(tm[3]);
  const hh = Number(tm[4]);
  const mi = Number(tm[5]);
  const ss = tm[6] === undefined ? 0 : Number(tm[6]);
  if (!validYmd(y, mo, d) || hh > 23 || mi > 59 || ss > 59) return null;
  const dateOnly = { date: ymd(y, mo, d), time: null };
  if (opts?.forceAllDay) return dateOnly;
  const wall = { date: ymd(y, mo, d), time: `${pad2(hh)}:${pad2(mi)}` };
  const tz = tm[7];
  if (!tz) return wall;
  const iso = `${ymd(y, mo, d)}T${pad2(hh)}:${pad2(mi)}:${pad2(ss)}${normalizeOffset(tz)}`;
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return wall;
  const bj = new Date(ms + 8 * 60 * 60 * 1000);
  return {
    date: ymd(bj.getUTCFullYear(), bj.getUTCMonth() + 1, bj.getUTCDate()),
    time: `${pad2(bj.getUTCHours())}:${pad2(bj.getUTCMinutes())}`,
  };
}

/** 取 `YYYY-MM-DD HH:mm` 或 `YYYY-MM-DD HH:mm:ss` 的 HH:mm 部分（内部用于已知格式的节次时间）。 */
function hm(value: string): { hh: number; mm: number } | null {
  const m = /^(\d{2}):(\d{2})$/.exec(value);
  if (!m) return null;
  const hh = Number(m[1]);
  const mm = Number(m[2]);
  if (hh > 23 || mm > 59) return null;
  return { hh, mm };
}

function compactDate(date: string): string {
  return date.replace(/-/g, '');
}

function compactDateTime(wall: WallTime): string {
  const [h, mi] = (wall.time ?? '00:00').split(':');
  return `${compactDate(wall.date)}T${h}${mi}00`;
}

function utcStamp(date: Date): string {
  return `${date.getUTCFullYear()}${pad2(date.getUTCMonth() + 1)}${pad2(date.getUTCDate())}T${pad2(
    date.getUTCHours(),
  )}${pad2(date.getUTCMinutes())}${pad2(date.getUTCSeconds())}Z`;
}

// ---------------------------------------------------------------------------
// 业务行 → VEVENT
// ---------------------------------------------------------------------------

function cleanUidPart(id: unknown): string {
  return String(id ?? '').replace(/[\r\n]/g, '').trim() || 'unknown';
}

/** 课程 → 每周重复的定时 VEVENT；节次/星期非法或查不到作息则返回 null（跳过）。 */
export function courseToIcsEvent(course: CourseExportRow, termStartDate?: string | null): IcsEvent | null {
  const weekday = Number(course.weekday);
  const startPeriod = Number(course.start_period);
  const endPeriod = Number(course.end_period);
  if (!Number.isInteger(weekday) || weekday < 1 || weekday > 7) return null;
  if (!Number.isInteger(startPeriod) || !Number.isInteger(endPeriod)) return null;
  if (startPeriod < 1 || endPeriod < startPeriod) return null;
  const startStr = PERIOD_START_TIMES[startPeriod];
  const endStr = PERIOD_END_TIMES[endPeriod];
  if (!startStr || !endStr) return null;
  const startAt = hm(startStr);
  const endAt = hm(endStr);
  if (!startAt || !endAt) return null;
  const startMin = startAt.hh * 60 + startAt.mm;
  const endMin = endAt.hh * 60 + endAt.mm;
  if (endMin <= startMin) return null;

  const termStart = parseIsoDate(termStartDate) ? String(termStartDate).trim() : DEFAULT_TERM_START;

  const rawStartWeek = Number(course.start_week);
  const rawEndWeek = Number(course.end_week);
  const startWeek = Number.isFinite(rawStartWeek) ? Math.max(1, Math.floor(rawStartWeek)) : 1;
  const endWeek = Number.isFinite(rawEndWeek) ? Math.floor(rawEndWeek) : startWeek;
  if (endWeek < startWeek) return null;

  const parity = course.parity === 'odd' || course.parity === 'even' ? course.parity : 'all';
  const matched: number[] = [];
  for (let w = startWeek; w <= endWeek; w++) {
    if (parity === 'all' || (parity === 'odd' ? w % 2 === 1 : w % 2 === 0)) matched.push(w);
  }
  const firstWeek = matched[0];
  if (firstWeek === undefined) return null;

  // 第 N 周周一 = 学期开始日 + (N-1)*7 天；再偏移 (weekday-1) 天到上课日。
  const date = addDays(termStart, (firstWeek - 1) * 7 + (weekday - 1));
  const interval = parity === 'all' ? 1 : 2;
  const byday = WEEKDAY_CODES[weekday] ?? 'MO';
  const rrule = `FREQ=WEEKLY;INTERVAL=${interval};BYDAY=${byday};COUNT=${matched.length}`;

  const descParts: string[] = [];
  if (course.teacher) descParts.push(`教师：${course.teacher}`);
  if (course.location) descParts.push(`地点：${course.location}`);
  const parityLabel = parity === 'odd' ? ' · 单周' : parity === 'even' ? ' · 双周' : '';
  descParts.push(`第${startPeriod}-${endPeriod}节 · 第${startWeek}-${endWeek}周${parityLabel}`);

  return {
    uid: `course-${cleanUidPart(course.id)}@lifeos`,
    summary: String(course.name ?? ''),
    start: { date, time: startStr },
    end: { date, time: endStr },
    rrule,
    description: descParts.join('\n'),
    location: course.location ? String(course.location) : undefined,
    categories: ['课程'],
  };
}

/** 考试 → 单次 VEVENT；只有日期则全天，带时间则默认 1 小时时长。日期非法返回 null。 */
export function examToIcsEvent(exam: ExamExportRow): IcsEvent | null {
  const start = parseWallTime(exam.exam_date);
  if (!start) return null;
  let end: WallTime | undefined;
  if (start.time) {
    const [h, mi] = start.time.split(':').map(Number);
    const total = (h ?? 0) * 60 + (mi ?? 0) + 60;
    const hh = Math.floor((total % (24 * 60)) / 60);
    const mm = total % 60;
    const endDate = total >= 24 * 60 ? addDays(start.date, 1) : start.date;
    end = { date: endDate, time: `${pad2(hh)}:${pad2(mm)}` };
  }
  const desc = exam.notes ? String(exam.notes) : undefined;
  return {
    uid: `exam-${cleanUidPart(exam.id)}@lifeos`,
    summary: `考试：${String(exam.name ?? '')}`,
    start,
    ...(end ? { end } : {}),
    description: desc,
    categories: ['考试'],
  };
}

/**
 * 家庭事件 → VEVENT。
 * - repeat_yearly=1 且非农历：全天 + RRULE:FREQ=YEARLY；
 * - 农历纪念日（lunar_flag=1）不用公历 YEARLY（会错日），只导出当天一次并在描述里说明；
 * - 其余：单次（有具体时间则定时 1 小时，否则全天）。
 */
export function familyEventToIcsEvent(ev: FamilyEventExportRow): IcsEvent | null {
  const repeatYearly = Number(ev.repeat_yearly) === 1;
  const lunar = Number(ev.lunar_flag) === 1;
  const start = parseWallTime(ev.event_date, { forceAllDay: repeatYearly || lunar });
  if (!start) return null;

  const descParts: string[] = [];
  if (ev.category) descParts.push(`分类：${ev.category}`);
  if (ev.notes) descParts.push(String(ev.notes));
  const recurring = repeatYearly && !lunar;
  if (repeatYearly && lunar) {
    const ld = solarToLunar(start.date);
    if (ld) descParts.push(`农历日期：${ld.label}（${ld.yearlyLabel}）`);
    descParts.push('农历纪念日：每年农历日期对应的公历日期不同，请在日历中按农历手动设置重复。');
  } else if (recurring) {
    descParts.push('每年重复');
  }

  let end: WallTime | undefined;
  if (start.time) {
    const [h, mi] = start.time.split(':').map(Number);
    const total = (h ?? 0) * 60 + (mi ?? 0) + 60;
    end = {
      date: total >= 24 * 60 ? addDays(start.date, 1) : start.date,
      time: `${pad2(Math.floor((total % (24 * 60)) / 60))}:${pad2(total % 60)}`,
    };
  }

  const categories = ['家庭'];
  if (ev.category) categories.push(String(ev.category));

  return {
    uid: `event-${cleanUidPart(ev.id)}@lifeos`,
    summary: String(ev.title ?? ''),
    start,
    ...(end ? { end } : {}),
    ...(recurring ? { rrule: 'FREQ=YEARLY' } : {}),
    description: descParts.length > 0 ? descParts.join('\n') : undefined,
    categories,
  };
}

// ---------------------------------------------------------------------------
// VCALENDAR 组装
// ---------------------------------------------------------------------------

function eventLines(ev: IcsEvent, stamp: string): string[] {
  const lines: string[] = ['BEGIN:VEVENT', `UID:${escapeIcsText(ev.uid)}`, `DTSTAMP:${stamp}`];
  if (ev.start.time) {
    const tzid = BEIJING_TZ;
    lines.push(`DTSTART;TZID=${tzid}:${compactDateTime(ev.start)}`);
    const end = ev.end ?? ev.start;
    lines.push(`DTEND;TZID=${tzid}:${compactDateTime(end)}`);
  } else {
    lines.push(`DTSTART;VALUE=DATE:${compactDate(ev.start.date)}`);
    lines.push(`DTEND;VALUE=DATE:${compactDate(addDays(ev.start.date, 1))}`);
  }
  if (ev.rrule) lines.push(`RRULE:${ev.rrule}`);
  lines.push(`SUMMARY:${escapeIcsText(ev.summary)}`);
  if (ev.description) lines.push(`DESCRIPTION:${escapeIcsText(ev.description)}`);
  if (ev.location) lines.push(`LOCATION:${escapeIcsText(ev.location)}`);
  if (ev.categories && ev.categories.length > 0) {
    lines.push(`CATEGORIES:${ev.categories.map((c) => escapeIcsText(c)).join(',')}`);
  }
  lines.push('END:VEVENT');
  return lines;
}

/**
 * 生成整份 VCALENDAR 文本（CRLF 行尾，所有物理行 ≤ 75 UTF-8 字节，以单个 CRLF 结束）。
 * 固定 +0800 的 VTIMEZONE 让只认 TZID 的客户端也能正确显示北京时间。
 */
export function buildIcsCalendar(events: IcsEvent[], opts?: { now?: Date }): string {
  const now = opts?.now ?? new Date();
  const stamp = utcStamp(now);
  const lines: string[] = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//LifeOS//Calendar Export 1.5.1//ZH',
    'CALSCALE:GREGORIAN',
    'METHOD:PUBLISH',
    'X-WR-CALNAME:LifeOS 日历',
    `X-WR-TIMEZONE:${BEIJING_TZ}`,
    'REFRESH-INTERVAL;VALUE=DURATION:PT1H',
    'X-PUBLISHED-TTL:PT1H',
    'BEGIN:VTIMEZONE',
    `TZID:${BEIJING_TZ}`,
    'BEGIN:STANDARD',
    'DTSTART:19700101T000000',
    'TZOFFSETFROM:+0800',
    'TZOFFSETTO:+0800',
    'TZNAME:CST',
    'END:STANDARD',
    'END:VTIMEZONE',
  ];
  for (const ev of events) lines.push(...eventLines(ev, stamp));
  lines.push('END:VCALENDAR');
  return `${lines.map((l) => foldIcsLine(l)).join('\r\n')}\r\n`;
}
