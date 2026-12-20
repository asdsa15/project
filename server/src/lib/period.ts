/**
 * 账本时区（Asia/Shanghai，固定 UTC+8，无夏令时）时间窗工具。
 *
 * 约定：
 *  - 所有时间窗一律左闭右开 [start, end)。
 *  - 返回的 UTC ISO 字符串为毫秒精度（...T16:00:00.000Z），与 nowIso() 落库格式一致；
 *    对 "YYYY-MM-DDTHH:mm:ssZ" 这类无毫秒 Z 字符串，字典序仍保持同一秒内先后正确
 *    （'.' < 'Z'），因此 SQLite 中 `col >= ? AND col < ?` 的字符串比较成立。
 *  - 仅适用于 UTC ISO（带 Z）时间戳；带 +08:00 等偏移的字符串不能参与字典序比较。
 *  - 纯函数，不读系统时区、不依赖当前时钟（除非调用方省略 now）。
 */

export const SHANGHAI_OFFSET_MS = 8 * 3600 * 1000;
const DAY_MS = 24 * 3600 * 1000;

const YMD_RE = /^(\d{4})-(\d{2})-(\d{2})$/;
const MONTH_RE = /^(\d{4})-(\d{2})$/;

function assertYmd(ymd: string): void {
  const m = YMD_RE.exec(ymd);
  if (!m) throw new RangeError(`period: 非法日期 "${ymd}"，应为 YYYY-MM-DD`);
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) throw new RangeError(`period: 非法日期 "${ymd}"`);
  // 校验日期真实存在（如 2027-02-30 不接受）
  const check = new Date(Date.UTC(y, mo - 1, d));
  if (check.getUTCFullYear() !== y || check.getUTCMonth() !== mo - 1 || check.getUTCDate() !== d) {
    throw new RangeError(`period: 非法日期 "${ymd}"`);
  }
}

function assertMonth(month: string): { year: number; mon: number } {
  const m = MONTH_RE.exec(month);
  if (!m) throw new RangeError(`period: 非法月份 "${month}"，应为 YYYY-MM`);
  const year = Number(m[1]);
  const mon = Number(m[2]);
  if (mon < 1 || mon > 12) throw new RangeError(`period: 非法月份 "${month}"`);
  return { year, mon };
}

/** 北京时间的日期字符串 YYYY-MM-DD（用于按“自然日”落库的列，如 metric_date / 周报 week_start_date）。 */
export function shanghaiYmd(now: Date = new Date()): string {
  return new Date(now.getTime() + SHANGHAI_OFFSET_MS).toISOString().slice(0, 10);
}

/** 北京时间某天 00:00 对应的 UTC 时刻（Date）。 */
function shanghaiMidnightUtcMs(ymd: string): number {
  assertYmd(ymd);
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  // 北京时间 YYYY-MM-DD 00:00:00 == 前一天 16:00:00Z
  return Date.UTC(y, m - 1, d) - SHANGHAI_OFFSET_MS;
}

/** 纯日期加减（按公历自然日，与时区无关）。 */
export function addDaysYmd(ymd: string, delta: number): string {
  assertYmd(ymd);
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return new Date(Date.UTC(y, m - 1, d) + delta * DAY_MS).toISOString().slice(0, 10);
}

/** 左闭右开的日期序列 [startYmd, endExclusiveYmd) → YYYY-MM-DD[]（用于标注缺失日期）。 */
export function listYmdRange(startYmd: string, endExclusiveYmd: string): string[] {
  assertYmd(startYmd);
  assertYmd(endExclusiveYmd);
  const out: string[] = [];
  let cur = startYmd;
  while (cur < endExclusiveYmd) {
    out.push(cur);
    cur = addDaysYmd(cur, 1);
  }
  return out;
}

/** 北京时间自然日 [当天 00:00, 次日 00:00) → UTC ISO 半开区间。 */
export function shanghaiDayRangeUtc(date: string): [string, string] {
  assertYmd(date);
  return [
    new Date(shanghaiMidnightUtcMs(date)).toISOString(),
    new Date(shanghaiMidnightUtcMs(addDaysYmd(date, 1))).toISOString(),
  ];
}

/**
 * 账期（账本时区 Asia/Shanghai）自然月 [月初 00:00, 下月初 00:00) → UTC ISO 半开区间。
 * 例：2027-03 → ["2027-02-28T16:00:00.000Z", "2027-03-31T16:00:00.000Z")；
 * 北京时间 2027-03-01 00:15（=2027-02-28T16:15Z）落在区间内。
 */
export function shanghaiMonthRangeUtc(month: string): [string, string] {
  const { year, mon } = assertMonth(month);
  const startYmd = `${String(year).padStart(4, '0')}-${String(mon).padStart(2, '0')}-01`;
  const nextYear = mon === 12 ? year + 1 : year;
  const nextMon = mon === 12 ? 1 : mon + 1;
  const endYmd = `${String(nextYear).padStart(4, '0')}-${String(nextMon).padStart(2, '0')}-01`;
  return [
    new Date(shanghaiMidnightUtcMs(startYmd)).toISOString(),
    new Date(shanghaiMidnightUtcMs(endYmd)).toISOString(),
  ];
}

/** 月账中按自然日字符串（YYYY-MM-DD）筛选的列所用的半开日期区间 [月初, 下月初)。 */
export function shanghaiMonthYmdRange(month: string): [string, string] {
  const { year, mon } = assertMonth(month);
  const startYmd = `${String(year).padStart(4, '0')}-${String(mon).padStart(2, '0')}-01`;
  const nextYear = mon === 12 ? year + 1 : year;
  const nextMon = mon === 12 ? 1 : mon + 1;
  return [startYmd, `${String(nextYear).padStart(4, '0')}-${String(nextMon).padStart(2, '0')}-01`];
}

/** 上一个月（YYYY-MM），用于环比。 */
export function previousMonth(month: string): string {
  const { year, mon } = assertMonth(month);
  const y = mon === 1 ? year - 1 : year;
  const m = mon === 1 ? 12 : mon - 1;
  return `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}`;
}

/** 北京时间所在自然周的周一（YYYY-MM-DD）。anchor 可为 YYYY-MM-DD 或 Date。 */
export function shanghaiWeekStartYmd(anchor: string | Date = new Date()): string {
  const ymd = typeof anchor === 'string' ? anchor : shanghaiYmd(anchor);
  assertYmd(ymd);
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  const day = new Date(Date.UTC(y, m - 1, d)).getUTCDay(); // 0=周日..6=周六
  const diffToMon = day === 0 ? -6 : 1 - day;
  return addDaysYmd(ymd, diffToMon);
}

/**
 * 周账 [周一 00:00, 下周一 00:00)（Asia/Shanghai）→ UTC ISO 半开区间。
 * anchor 为北京时间日期（YYYY-MM-DD）或时刻，落在哪一周就取那一周。
 */
export function shanghaiWeekRangeUtc(anchor: string | Date = new Date()): [string, string] {
  const monday = shanghaiWeekStartYmd(anchor);
  return [
    new Date(shanghaiMidnightUtcMs(monday)).toISOString(),
    new Date(shanghaiMidnightUtcMs(addDaysYmd(monday, 7))).toISOString(),
  ];
}

/** 周账中按自然日字符串筛选的列所用的半开日期区间 [周一, 下周一)。 */
export function shanghaiWeekYmdRange(anchor: string | Date = new Date()): [string, string] {
  const monday = shanghaiWeekStartYmd(anchor);
  return [monday, addDaysYmd(monday, 7)];
}

/** 上一个月/上一周：给定 UTC 半开区间 [start,end)，返回相邻的前一个等长… 仅用于周：回看上一周。 */
export function previousWeekRangeUtc(weekStartYmd: string): [string, string] {
  return shanghaiWeekRangeUtc(addDaysYmd(weekStartYmd, -7));
}

/** 判断 UTC ISO 时间戳是否落在 [start, end) 内（纯字符串字典序，与 SQL 语义一致）。 */
export function inUtcRange(iso: string, range: [string, string]): boolean {
  return iso >= range[0] && iso < range[1];
}
