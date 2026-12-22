/**
 * LifeOS v1.6 订阅日历导出 —— 纯函数 iCalendar（RFC 5545）生成器。
 *
 * 设计口径（详见 docs/v16/calendar-export.md）：
 * - 行结束一律 CRLF；每个物理行不超过 75 个 UTF-8 字节，续行以单个空格开头，只在完整码点处折行；
 * - 全天事件用 DATE 值（`DTSTART;VALUE=DATE:YYYYMMDD` + 次日 `DTEND`），
 *   定时事件（提醒）统一换算成 UTC 写成 `DTSTART:YYYYMMDDTHHMMSSZ`，因此不需要 VTIMEZONE；
 * - TEXT 值（SUMMARY / DESCRIPTION / CATEGORIES / VALARM DESCRIPTION）严格按 RFC 5545 §3.3.11 转义，
 *   控制字符剔除、CR/LF 归一后写成字面量 `\n`，杜绝通过标题/备注注入额外的 ICS 行；
 * - UID 由「类型 + 资源 id」确定性生成（`<type>-<id>@lifeos`），同一行数据重复导出保持不变；
 * - 重复规则只接受白名单语法（FREQ=DAILY/WEEKLY/MONTHLY/YEARLY + INTERVAL/COUNT/UNTIL），
 *   不支持的自由文本一律不进入输出；短月/闰日按 RFC 5545 语义「忽略不存在的日期」，不做月末钳位；
 * - 本文件不碰数据库、不读环境变量，方便脚本直接做单元测试。
 */
import { createHash } from 'node:crypto';

export type CalendarEventType = 'subscription' | 'reminder' | 'anniversary';
export type CalendarSourceType = 'subscriptions' | 'reminders' | 'anniversaries';
export const CALENDAR_SOURCE_TYPES: readonly CalendarSourceType[] = ['subscriptions', 'reminders', 'anniversaries'];

/** 归一化后的日历事件（由路由层从数据库行生成，保证字段已校验）。 */
export interface CalendarEvent {
  type: CalendarEventType;
  id: string;
  summary: string;
  /** 全天事件：YYYY-MM-DD；与 startUtc 互斥。 */
  startDate?: string;
  /** 定时事件：UTC 紧凑时间 YYYYMMDDTHHMMSSZ；与 startDate 互斥。 */
  startUtc?: string;
  /** 已归一化的 RRULE（如 FREQ=MONTHLY;INTERVAL=3），可缺省。 */
  rrule?: string;
  /** EXDATE 列表（仅全天事件）：YYYY-MM-DD。 */
  exdates?: string[];
  description?: string;
  /** 提醒提前量（分钟）：0 = 事件开始时；缺省/null = 不带 VALARM。 */
  alarmMinutes?: number | null;
  alarmText?: string;
  categories?: string[];
}

export interface BuildIcsOptions {
  /** DTSTAMP 使用的当前时刻，测试可注入固定值。 */
  now?: Date;
  calendarName?: string;
  prodId?: string;
}

export interface DateParts {
  y: number;
  m: number;
  d: number;
}

export const BEIJING_OFFSET_MS = 8 * 60 * 60 * 1000;
export const DEFAULT_CALENDAR_NAME = 'LifeOS 订阅与提醒';
export const DEFAULT_PRODID = '-//LifeOS//Calendar Export 1.6//ZH';
export const MAX_RANGE_DAYS = 730;
export const DEFAULT_RANGE_DAYS = 90;
export const MAX_FOLD_OCTETS = 75;

// ---------------------------------------------------------------------------
// 文本转义 / 密钥脱敏 / 行折叠
// ---------------------------------------------------------------------------

/**
 * RFC 5545 §3.3.11 TEXT 转义：反斜杠、分号、逗号前加 `\`，换行写成字面量 `\n`。
 * 先归一 CRLF/CR/U+2028/U+2029 为换行，再剔除其它控制字符（C0 + DEL + C1），
 * 因此任何输入都不可能产生新的物理行。
 */
export function escapeIcsText(value: unknown): string {
  return String(value ?? '')
    .replace(/\r\n|\r|\u2028|\u2029/g, '\n')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f]/g, '')
    .replace(/\\/g, '\\\\')
    .replace(/;/g, '\\;')
    .replace(/,/g, '\\,')
    .replace(/\n/g, '\\n');
}

/** 把 TEXT 值中的潜在密钥/令牌替换成占位符（纵深防御；路由层本就不查询密钥列）。 */
export function redactSecrets(value: unknown): string {
  let s = String(value ?? '');
  s = s.replace(/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----/g, '[已隐藏私钥]');
  s = s.replace(/\b(?:sk|pk|rk)-[A-Za-z0-9_-]{8,}\b/g, '[已隐藏密钥]');
  s = s.replace(/\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{10,}\b/g, '[已隐藏密钥]');
  s = s.replace(/\bxox[baprs]-[A-Za-z0-9-]{8,}\b/g, '[已隐藏密钥]');
  s = s.replace(/\bAKIA[0-9A-Z]{12,}\b/g, '[已隐藏密钥]');
  s = s.replace(/\b(Bearer)\s+[A-Za-z0-9._~+/=-]{8,}/gi, '$1 [已隐藏令牌]');
  s = s.replace(
    /((?:api[_-]?key|access[_-]?token|refresh[_-]?token|secret|password|passwd|token|私钥|密钥|密码|口令)\s*[:=：]\s*)([^\s，,;；]+)/gi,
    '$1[已隐藏]',
  );
  return s;
}

/**
 * 按 RFC 5545 §3.1 折行：首行与每个续行都不超过 maxOctets 个 UTF-8 字节（续行以空格开头，该空格计入预算）。
 * 只在完整 Unicode 码点处断开，绝不截断中文/emoji 多字节序列。返回以 CRLF 连接的物理行（不含末尾 CRLF）。
 * 传入含 CR/LF 的字符串直接抛错——调用方必须先转义或校验，这是防注入的最后一道断言。
 */
export function foldIcsLine(line: string, maxOctets = MAX_FOLD_OCTETS): string {
  if (/[\r\n\u2028\u2029]/.test(line)) throw new Error('foldIcsLine expects a single logical line');
  const budget = Math.max(6, Math.floor(maxOctets));
  const encoder = new TextEncoder();
  if (encoder.encode(line).length <= budget) return line;
  const out: string[] = [];
  let cur = '';
  let curBytes = 0;
  for (const ch of line) {
    const b = encoder.encode(ch).length;
    if (curBytes + b > budget && curBytes > 0) {
      out.push(cur);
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

// ---------------------------------------------------------------------------
// 日期 / 时间工具（全部按 UTC 正午算术，不受服务器本地时区影响）
// ---------------------------------------------------------------------------

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

export function validYmd(y: number, m: number, d: number): boolean {
  if (!Number.isInteger(y) || !Number.isInteger(m) || !Number.isInteger(d)) return false;
  if (y < 1 || y > 9999 || m < 1 || m > 12 || d < 1 || d > 31) return false;
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

export function formatYmd(y: number, m: number, d: number): string {
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

/** 严格解析 `YYYY-MM-DD` 为真实公历日期；非法返回 null。 */
export function parseCalendarDate(value: unknown): DateParts | null {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(String(value ?? '').trim());
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  return validYmd(y, mo, d) ? { y, m: mo, d } : null;
}

/** 只取日期部分：接受 `YYYY-MM-DD`，或带时间部分的 ISO 字符串（按存储的墙上日期截取）；校验真实日期。 */
export function parseDateOnly(value: unknown): string | null {
  const s = String(value ?? '').trim();
  const m = /^(\d{4})-(\d{2})-(\d{2})(?:[T\s].*)?$/.exec(s);
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  return validYmd(y, mo, d) ? formatYmd(y, mo, d) : null;
}

/** 在 `YYYY-MM-DD` 上加减天数。 */
export function addDays(date: string, days: number): string {
  const p = parseCalendarDate(date);
  if (!p) return date;
  const dt = new Date(Date.UTC(p.y, p.m - 1, p.d + days, 12));
  return formatYmd(dt.getUTCFullYear(), dt.getUTCMonth() + 1, dt.getUTCDate());
}

/** 取 Asia/Shanghai 的「今天」YYYY-MM-DD。 */
export function shanghaiToday(now: Date = new Date()): string {
  return new Date(now.getTime() + BEIJING_OFFSET_MS).toISOString().slice(0, 10);
}

/** Date → UTC 紧凑时间 `YYYYMMDDTHHMMSSZ`。 */
export function utcStamp(date: Date): string {
  const y = date.getUTCFullYear();
  if (!Number.isFinite(date.getTime()) || y < 1 || y > 9999) throw new Error('invalid Date for DTSTAMP');
  return `${String(y).padStart(4, '0')}${pad2(date.getUTCMonth() + 1)}${pad2(date.getUTCDate())}T${pad2(
    date.getUTCHours(),
  )}${pad2(date.getUTCMinutes())}${pad2(date.getUTCSeconds())}Z`;
}

/** 紧凑 UTC 时间 → 毫秒时间戳；非法返回 null。 */
export function compactUtcToMs(compact: string): number | null {
  const m = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/.exec(String(compact ?? '').trim());
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  const hh = Number(m[4]);
  const mi = Number(m[5]);
  const ss = Number(m[6]);
  if (!validYmd(y, mo, d) || hh > 23 || mi > 59 || ss > 59) return null;
  return Date.UTC(y, mo - 1, d, hh, mi, ss);
}

/**
 * 解析数据库里的时间文本：
 * - `YYYY-MM-DD HH:mm[:ss[.fff]]` / ISO 8601，带 `Z` 或 `±HH:mm`/`±HHmm` → 按绝对时刻换算；
 * - 不带时区 → 按 Asia/Shanghai（UTC+8）墙上时间换算；
 * - 返回 UTC 紧凑时间、毫秒时间戳与 ISO 字符串；非法或纯日期返回 null。
 */
export function parseUtcDateTime(value: unknown): { utc: string; epochMs: number; iso: string } | null {
  const s = String(value ?? '').trim();
  const m =
    /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?\s*(Z|[+-]\d{2}:?\d{2})?$/i.exec(s);
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  const hh = Number(m[4]);
  const mi = Number(m[5]);
  const ss = m[6] === undefined ? 0 : Number(m[6]);
  if (!validYmd(y, mo, d) || hh > 23 || mi > 59 || ss > 59) return null;
  let tz = '+08:00';
  const rawTz = m[8];
  if (rawTz) {
    if (rawTz.toUpperCase() === 'Z') tz = 'Z';
    else {
      const z = /^([+-])(\d{2}):?(\d{2})$/.exec(rawTz);
      if (!z) return null;
      const oh = Number(z[2]);
      const om = Number(z[3]);
      if (oh > 23 || om > 59) return null;
      tz = `${z[1]}${z[2]}:${z[3]}`;
    }
  }
  const frac = (m[7] ?? '').padEnd(3, '0').slice(0, 3);
  const ms = Date.parse(`${formatYmd(y, mo, d)}T${pad2(hh)}:${pad2(mi)}:${pad2(ss)}.${frac}${tz}`);
  if (Number.isNaN(ms)) return null;
  const dt = new Date(ms);
  return { utc: utcStamp(dt), epochMs: ms, iso: dt.toISOString() };
}

/** 查询区间 [from, to]（Asia/Shanghai 自然日，闭区间）对应的毫秒窗口 [fromMs, toMs)。 */
export function rangeWindowMs(from: string, to: string): { fromMs: number; toMs: number } {
  const fromMs = Date.parse(`${from}T00:00:00+08:00`);
  const toMs = Date.parse(`${to}T00:00:00+08:00`) + 24 * 60 * 60 * 1000;
  return { fromMs, toMs };
}

// ---------------------------------------------------------------------------
// RRULE
// ---------------------------------------------------------------------------

export type RruleFreq = 'DAILY' | 'WEEKLY' | 'MONTHLY' | 'YEARLY';
export interface ParsedRrule {
  freq: RruleFreq;
  interval: number;
  count?: number;
  until?: string;
}

const RRULE_RE =
  /^FREQ=(DAILY|WEEKLY|MONTHLY|YEARLY)(?:;INTERVAL=([1-9]\d{0,2}))?(?:;COUNT=([1-9]\d{0,3}))?(?:;UNTIL=(\d{4})(\d{2})(\d{2}))?$/;

const RRULE_ALIASES: Readonly<Record<string, string>> = {
  daily: 'FREQ=DAILY',
  weekly: 'FREQ=WEEKLY',
  monthly: 'FREQ=MONTHLY',
  quarterly: 'FREQ=MONTHLY;INTERVAL=3',
  yearly: 'FREQ=YEARLY',
  annually: 'FREQ=YEARLY',
  annual: 'FREQ=YEARLY',
};

/**
 * 把周期字符串/ RRULE 归一化成白名单内的规范形式。
 * 支持别名 daily/weekly/monthly/quarterly/yearly/annually/annual；其它（含 none、空串、非法文本）返回 null。
 * 非法返回 null 时由调用方决定是「单次」还是「跳过」——这里不抛错。
 */
export function normalizeRrule(input: unknown): string | null {
  if (typeof input !== 'string') return null;
  const raw = input.trim();
  if (!raw) return null;
  const alias = RRULE_ALIASES[raw.toLowerCase()];
  const candidate = (alias ?? raw.toUpperCase()).replace(/\s+/g, '');
  const m = RRULE_RE.exec(candidate);
  if (!m) return null;
  const freq = m[1] as RruleFreq;
  const interval = m[2] === undefined ? 1 : Number(m[2]);
  const count = m[3] === undefined ? undefined : Number(m[3]);
  let until: string | undefined;
  if (m[4] !== undefined) {
    if (count !== undefined) return null; // RFC 5545：COUNT 与 UNTIL 不得同时出现
    const y = Number(m[4]);
    const mo = Number(m[5]);
    const d = Number(m[6]);
    if (!validYmd(y, mo, d)) return null;
    until = formatYmd(y, mo, d);
  }
  if (!Number.isInteger(interval) || interval < 1 || interval > 999) return null;
  let out = `FREQ=${freq}`;
  if (interval > 1) out += `;INTERVAL=${interval}`;
  if (count !== undefined) out += `;COUNT=${count}`;
  if (until !== undefined) out += `;UNTIL=${until.replace(/-/g, '')}`;
  return out;
}

export function parseRrule(input: string): ParsedRrule | null {
  const canonical = normalizeRrule(input);
  if (!canonical) return null;
  const m = RRULE_RE.exec(canonical);
  if (!m) return null;
  const parsed: ParsedRrule = { freq: m[1] as RruleFreq, interval: m[2] === undefined ? 1 : Number(m[2]) };
  if (m[3] !== undefined) parsed.count = Number(m[3]);
  if (m[4] !== undefined) parsed.until = `${m[4]}-${m[5]}-${m[6]}`;
  return parsed;
}

/** 逐个生成重复日期（YYYY-MM-DD）；COUNT 只统计真实存在的日期，短月/闰日缺失的日期直接跳过。 */
export function listOccurrences(startDate: string, rule: string | null | undefined, limit = 1000): string[] {
  const start = parseCalendarDate(startDate);
  if (!start) return [];
  const cap = Math.max(1, Math.min(50000, Math.floor(limit)));
  const parsed = rule ? parseRrule(rule) : null;
  if (!parsed) return [formatYmd(start.y, start.m, start.d)];
  const out: string[] = [];
  for (let k = 0; k < 100000 && out.length < cap; k++) {
    let ymd: string | null = null;
    switch (parsed.freq) {
      case 'DAILY': {
        ymd = addDays(startDate, k * parsed.interval);
        break;
      }
      case 'WEEKLY': {
        ymd = addDays(startDate, k * parsed.interval * 7);
        break;
      }
      case 'MONTHLY': {
        const monthIndex = start.m - 1 + k * parsed.interval;
        const y = start.y + Math.floor(monthIndex / 12);
        const m = ((monthIndex % 12) + 12) % 12 + 1;
        ymd = validYmd(y, m, start.d) ? formatYmd(y, m, start.d) : null;
        break;
      }
      case 'YEARLY': {
        const y = start.y + k * parsed.interval;
        ymd = validYmd(y, start.m, start.d) ? formatYmd(y, start.m, start.d) : null;
        break;
      }
    }
    if (ymd === null) continue;
    if (parsed.until && ymd > parsed.until) break;
    out.push(ymd);
    if (parsed.count !== undefined && out.length >= parsed.count) break;
    // 防止无 COUNT/UNTIL 的超长规则占用过多内存：调用方按区间取用前自行设 limit，或靠上面 cap 截断
  }
  return out;
}

/**
 * 事件起始日 + 重复规则在 [from, to]（YYYY-MM-DD，闭区间）内第一次出现且未被 EXDATE 排除的日期。
 * 单次事件只在 startDate ∈ [from, to] 时返回 startDate；区间外返回 null。
 */
export function firstOccurrenceInRange(
  startDate: string,
  rule: string | undefined | null,
  from: string,
  to: string,
  exdates?: ReadonlySet<string>,
): string | null {
  const start = parseCalendarDate(startDate);
  if (!start) return null;
  if (startDate > to) return null;
  const excluded = exdates ?? new Set<string>();
  const canonical = rule ? normalizeRrule(rule) : null;
  const parsed = canonical ? parseRrule(canonical) : null;
  if (!parsed) {
    return startDate >= from && !excluded.has(startDate) ? startDate : null;
  }
  let yielded = 0;
  for (let k = 0; k < 20000; k++) {
    let ymd: string | null = null;
    switch (parsed.freq) {
      case 'DAILY':
        ymd = addDays(startDate, k * parsed.interval);
        break;
      case 'WEEKLY':
        ymd = addDays(startDate, k * parsed.interval * 7);
        break;
      case 'MONTHLY': {
        const monthIndex = start.m - 1 + k * parsed.interval;
        const y = start.y + Math.floor(monthIndex / 12);
        const m = ((monthIndex % 12) + 12) % 12 + 1;
        ymd = validYmd(y, m, start.d) ? formatYmd(y, m, start.d) : null;
        break;
      }
      case 'YEARLY': {
        const y = start.y + k * parsed.interval;
        ymd = validYmd(y, start.m, start.d) ? formatYmd(y, start.m, start.d) : null;
        break;
      }
    }
    if (ymd === null) continue;
    if (parsed.until && ymd > parsed.until) return null;
    if (ymd > to) return null;
    yielded += 1;
    if (parsed.count !== undefined && yielded > parsed.count) return null;
    if (ymd >= from && !excluded.has(ymd)) return ymd;
  }
  return null;
}

/** 事件是否与导出区间 [from, to] 有交集（全天事件按日期闭区间；定时事件按 Asia/Shanghai 自然日窗口）。 */
export function eventInRange(ev: CalendarEvent, from: string, to: string): boolean {
  if (ev.startDate) {
    const ex = new Set<string>();
    for (const d of ev.exdates ?? []) {
      const normalized = parseDateOnly(d);
      if (normalized) ex.add(normalized);
    }
    return firstOccurrenceInRange(ev.startDate, ev.rrule, from, to, ex) !== null;
  }
  if (ev.startUtc) {
    const ms = compactUtcToMs(ev.startUtc);
    if (ms === null) return false;
    const { fromMs, toMs } = rangeWindowMs(from, to);
    return ms >= fromMs && ms < toMs;
  }
  return false;
}

// ---------------------------------------------------------------------------
// VEVENT / VCALENDAR 组装
// ---------------------------------------------------------------------------

/** UID 的稳定生成：`<type>-<sanitized id>@lifeos`；id 含非法字符时附加原始 id 的 sha1 前 8 位，避免净化后撞车。 */
export function eventUid(ev: Pick<CalendarEvent, 'type' | 'id'>): string {
  const raw = String(ev.id ?? '').trim() || 'unknown';
  const safe = raw.replace(/[^A-Za-z0-9._@-]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 96) || 'unknown';
  let suffix = '';
  if (safe !== raw || raw.length > 96) {
    suffix = `-${createHash('sha1').update(raw, 'utf8').digest('hex').slice(0, 8)}`;
  }
  return `${ev.type}-${safe}${suffix}@lifeos`;
}

/** 提醒提前量 → VALARM TRIGGER 值（如 1440 → -P1D，60 → -PT1H，0 → PT0S）。 */
export function alarmTrigger(minutes: number): string {
  const m = Math.floor(minutes);
  if (!Number.isFinite(m) || m < 0 || m > 43200) throw new Error('alarmMinutes must be an integer in [0, 43200]');
  if (m === 0) return 'PT0S';
  if (m % 1440 === 0) return `-P${m / 1440}D`;
  if (m % 60 === 0) return `-PT${m / 60}H`;
  return `-PT${m}M`;
}

function ymdCompact(ymd: string): string {
  return ymd.replace(/-/g, '');
}

function normalizedExdates(ev: CalendarEvent): string[] {
  if (!ev.exdates || ev.exdates.length === 0) return [];
  if (!ev.startDate) throw new Error(`EXDATE 仅支持全天事件（${ev.type}）`);
  const set = new Set<string>();
  for (const raw of ev.exdates) {
    const d = parseDateOnly(raw);
    if (!d) throw new Error(`invalid EXDATE for ${ev.type} event`);
    set.add(ymdCompact(d));
  }
  return [...set].sort();
}

function validateEvent(ev: CalendarEvent): void {
  if (!ev || typeof ev !== 'object') throw new Error('invalid calendar event');
  if (!ev.id || !String(ev.id).trim()) throw new Error('calendar event requires id');
  if (!ev.summary || !String(ev.summary).trim()) throw new Error('calendar event requires summary');
  const hasDate = typeof ev.startDate === 'string' && ev.startDate.length > 0;
  const hasUtc = typeof ev.startUtc === 'string' && ev.startUtc.length > 0;
  if (hasDate === hasUtc) throw new Error('calendar event requires exactly one of startDate / startUtc');
  if (hasDate) {
    const d = parseCalendarDate(ev.startDate);
    if (!d || formatYmd(d.y, d.m, d.d) !== ev.startDate) throw new Error('invalid startDate');
  } else if (compactUtcToMs(String(ev.startUtc)) === null) {
    throw new Error('invalid startUtc');
  }
  if (ev.rrule !== undefined && ev.rrule !== null && normalizeRrule(ev.rrule) === null) {
    throw new Error('invalid rrule');
  }
  if (ev.alarmMinutes !== undefined && ev.alarmMinutes !== null) {
    if (!Number.isInteger(ev.alarmMinutes) || ev.alarmMinutes < 0 || ev.alarmMinutes > 43200) {
      throw new Error('invalid alarmMinutes');
    }
  }
}

function veventLines(ev: CalendarEvent, stamp: string): string[] {
  const lines: string[] = ['BEGIN:VEVENT', `UID:${escapeIcsText(eventUid(ev))}`, `DTSTAMP:${stamp}`];
  const rule = ev.rrule ? normalizeRrule(ev.rrule) : null;
  const exdates = normalizedExdates(ev);
  if (ev.startDate) {
    lines.push(`DTSTART;VALUE=DATE:${ymdCompact(ev.startDate)}`);
    lines.push(`DTEND;VALUE=DATE:${ymdCompact(addDays(ev.startDate, 1))}`);
  } else {
    lines.push(`DTSTART:${ev.startUtc}`);
  }
  if (rule) lines.push(`RRULE:${rule}`);
  if (exdates.length > 0) lines.push(`EXDATE;VALUE=DATE:${exdates.join(',')}`);
  lines.push(`SUMMARY:${escapeIcsText(String(ev.summary).trim())}`);
  const desc = ev.description === undefined || ev.description === null ? '' : String(ev.description).trim();
  if (desc) lines.push(`DESCRIPTION:${escapeIcsText(desc)}`);
  const cats = (ev.categories ?? []).map((c) => String(c).trim()).filter((c) => c.length > 0);
  if (cats.length > 0) lines.push(`CATEGORIES:${cats.map((c) => escapeIcsText(c)).join(',')}`);
  if (ev.startDate) lines.push('TRANSP:TRANSPARENT');
  if (typeof ev.alarmMinutes === 'number') {
    const fallbackText = `提醒：${String(ev.summary).trim()}`;
    const alarmText = ev.alarmText && ev.alarmText.trim() ? ev.alarmText.trim() : fallbackText;
    lines.push('BEGIN:VALARM');
    lines.push('ACTION:DISPLAY');
    lines.push(`DESCRIPTION:${escapeIcsText(alarmText)}`);
    lines.push(`TRIGGER:${alarmTrigger(ev.alarmMinutes)}`);
    lines.push('END:VALARM');
  }
  lines.push('END:VEVENT');
  return lines;
}

/** 排序键：全天取本地日期；定时事件换算为 Asia/Shanghai 日期，再按 UID 稳定排序。 */
function eventSortKey(ev: CalendarEvent): string {
  let day = ev.startDate ?? '9999-99-99';
  if (!ev.startDate && ev.startUtc) {
    const ms = compactUtcToMs(ev.startUtc);
    if (ms !== null) day = new Date(ms + BEIJING_OFFSET_MS).toISOString().slice(0, 10);
  }
  return `${day} ${ev.startUtc ?? `${ev.startDate}T00:00`} ${eventUid(ev)}`;
}

/**
 * 生成整份 VCALENDAR 文本：CRLF 行尾、以单个 CRLF 结束、所有物理行 ≤ 75 UTF-8 字节。
 * 事件按日期、UID 稳定排序；DTSTAMP 全部取同一个 now（默认当前时刻）。
 */
export function buildIcs(events: readonly CalendarEvent[], opts: BuildIcsOptions = {}): string {
  const now = opts.now ?? new Date();
  const stamp = utcStamp(now);
  const calName = opts.calendarName && opts.calendarName.trim() ? opts.calendarName.trim() : DEFAULT_CALENDAR_NAME;
  const prodId = opts.prodId && opts.prodId.trim() ? opts.prodId.trim() : DEFAULT_PRODID;
  for (const ev of events) validateEvent(ev);
  const sorted = [...events].sort((a, b) => {
    const ka = eventSortKey(a);
    const kb = eventSortKey(b);
    return ka < kb ? -1 : ka > kb ? 1 : 0;
  });
  const logical: string[] = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    `PRODID:${prodId.replace(/[\r\n\u0000-\u001f\u007f]/g, '')}`,
    'CALSCALE:GREGORIAN',
    'METHOD:PUBLISH',
    `X-WR-CALNAME:${escapeIcsText(calName)}`,
    'X-WR-TIMEZONE:Asia/Shanghai',
    'REFRESH-INTERVAL;VALUE=DURATION:PT1H',
    'X-PUBLISHED-TTL:PT1H',
  ];
  for (const ev of sorted) logical.push(...veventLines(ev, stamp));
  logical.push('END:VCALENDAR');
  return `${logical.map((line) => foldIcsLine(line)).join('\r\n')}\r\n`;
}

/** 生成给 App 预览用的 JSON 友好结构（字段与 ICS 中暴露的内容一致，不含数据库内部列）。 */
export function eventToPreview(ev: CalendarEvent): Record<string, unknown> {
  const rule = ev.rrule ? normalizeRrule(ev.rrule) : null;
  const out: Record<string, unknown> = {
    uid: eventUid(ev),
    type: ev.type,
    summary: String(ev.summary).trim(),
    all_day: Boolean(ev.startDate),
    start: ev.startDate ?? ev.startUtc ?? null,
  };
  if (!ev.startDate && ev.startUtc) {
    const ms = compactUtcToMs(ev.startUtc);
    if (ms !== null) out['start_utc_iso'] = new Date(ms).toISOString();
  }
  if (rule) out['rrule'] = rule;
  if (ev.exdates && ev.exdates.length > 0) out['exdates'] = normalizedExdates(ev).map((d) => `${d.slice(0, 4)}-${d.slice(4, 6)}-${d.slice(6, 8)}`);
  if (ev.description && ev.description.trim()) out['description'] = ev.description.trim();
  if (ev.categories && ev.categories.length > 0) out['categories'] = ev.categories.filter((c) => c.trim().length > 0);
  if (typeof ev.alarmMinutes === 'number') {
    out['alarm_minutes'] = ev.alarmMinutes;
    out['alarm_trigger'] = alarmTrigger(ev.alarmMinutes);
  }
  return out;
}
