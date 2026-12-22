/**
 * LifeOS v1.8 → v2.0 · server-v20 共享工具（纯函数 + 日期/时区换算）
 *
 * 约定：
 *  - 所有落库的“日期”列为 YYYY-MM-DD（Asia/Shanghai 自然日）；时间戳列为 UTC ISO（nowIso）。
 *  - 周报/回忆 feed 需要同时兼容「纯日期」「UTC ISO」「无时区本地时间」三种存储形态：
 *    `ymdInTzOf` 对纯日期/无时区字符串直接取日期部分，对带时区的时间戳按指定 IANA 时区换算自然日。
 */
import type BetterSqlite3 from 'better-sqlite3';
import { validDay, HttpError } from '../../lib/sync.js';

export type Db = BetterSqlite3.Database;

export const V20_DEFAULT_TZ = 'Asia/Shanghai';

/** 金额保留 2 位（四舍五入，消除浮点尾差）。 */
export function round2(n: number): number {
  if (!Number.isFinite(n)) return 0;
  return Math.round((n + Number.EPSILON) * 100) / 100;
}

/** 比率保留 4 位。 */
export function round4(n: number): number {
  if (!Number.isFinite(n)) return 0;
  return Math.round((n + Number.EPSILON) * 10000) / 10000;
}

/** 校验 IANA 时区名（如 Asia/Shanghai、UTC）。 */
export function isValidTimeZone(tz: string): boolean {
  if (typeof tz !== 'string' || tz.length === 0 || tz.length > 64) return false;
  try {
    new Intl.DateTimeFormat('en-CA', { timeZone: tz }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
}

/** Date（时刻）→ 指定时区的 YYYY-MM-DD。 */
export function ymdInTz(date: Date, tz: string): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: tz,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const pick = (type: string): string => parts.find((p) => p.type === type)?.value ?? '';
  const y = pick('year');
  const m = pick('month');
  const d = pick('day');
  if (y && m && d) return `${y.padStart(4, '0')}-${m}-${d}`;
  // 极端兜底（不应发生）
  return date.toISOString().slice(0, 10);
}

const DATE_PREFIX_RE = /^(\d{4}-\d{2}-\d{2})/;
const NAIVE_DATETIME_RE = /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,9})?)?$/;

/**
 * 任意存储形态的日期/时间戳 → 指定时区的 YYYY-MM-DD（非法/空返回 null）。
 *  - 'YYYY-MM-DD' → 原样（校验真实日期）
 *  - 'YYYY-MM-DD HH:mm[:ss]'（无时区）→ 取日期部分（视为该自然日）
 *  - 带 Z / ±hh:mm 的 ISO 时间戳 → 解析为时刻后按 tz 换算自然日
 */
export function ymdInTzOf(value: unknown, tz: string): string | null {
  if (typeof value !== 'string') return null;
  const raw = value.trim();
  if (!raw) return null;
  const m = DATE_PREFIX_RE.exec(raw);
  if (m && m[1]) {
    if (raw.length === 10) return validDay(m[1]) ? m[1] : null;
    if (NAIVE_DATETIME_RE.test(raw)) return validDay(m[1]) ? m[1] : null;
  }
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) return m && m[1] && validDay(m[1]) ? m[1] : null;
  return ymdInTz(new Date(ms), tz);
}

/** 两个 YYYY-MM-DD 之间相差的自然日（to - from）。 */
export function diffDaysYmd(fromYmd: string, toYmd: string): number {
  const a = Date.parse(`${fromYmd}T00:00:00.000Z`);
  const b = Date.parse(`${toYmd}T00:00:00.000Z`);
  if (!Number.isFinite(a) || !Number.isFinite(b)) return 0;
  return Math.round((b - a) / 86_400_000);
}

/**
 * 解析可注入的 `now` 参数：
 *  - 省略 / 空 → 当前时钟，todayYmd = 该时区的今天；
 *  - 'YYYY-MM-DD' → 视为该时区的“当天”（todayYmd 即该日期；generated_at 返回该日 00:00:00Z）；
 *  - ISO 时间戳（带 Z 或偏移）→ 解析为时刻后按 tz 换算 todayYmd。
 * 非法输入 → HttpError 400 invalid_query。
 */
export function resolveNow(raw: unknown, tz: string): { now: Date; todayYmd: string } {
  if (raw === undefined || raw === null || raw === '') {
    const now = new Date();
    return { now, todayYmd: ymdInTz(now, tz) };
  }
  if (typeof raw !== 'string') {
    throw new HttpError(400, 'invalid_query', 'now 必须为 ISO 时间戳或 YYYY-MM-DD');
  }
  const s = raw.trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    if (!validDay(s)) throw new HttpError(400, 'invalid_query', 'now 不是合法日期');
    return { now: new Date(`${s}T00:00:00.000Z`), todayYmd: s };
  }
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) {
    throw new HttpError(400, 'invalid_query', 'now 必须为 ISO 时间戳或 YYYY-MM-DD');
  }
  const d = new Date(ms);
  return { now: d, todayYmd: ymdInTz(d, tz) };
}

/** 查询参数取单值字符串（Fastify query 可能为 string | string[] | undefined）。 */
export function queryString(v: unknown): string | undefined {
  if (typeof v === 'string') return v;
  if (Array.isArray(v) && typeof v[0] === 'string') return v[0];
  return undefined;
}
