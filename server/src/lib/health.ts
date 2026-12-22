/**
 * LifeOS v1.6 · C 手环/健康数据接入（服务端领域逻辑）
 *
 * 复用 daily_metrics 表（按 owner_id + metric_date 主键，私有，按成员隔离），扩展：
 *   steps / resting_hr / sleep_score / sleep_minutes / source_device / source_priority / recorded_at。
 *
 * 设计要点（对应方案 A.3.3）：
 *  - 不接华为 Health Kit / Health Connect SDK；本文件只处理 CSV 导入、截图 AI 识图结果与手动补录。
 *  - 来源优先级：华为运动健康/Health Connect 等厂商设备 > CSV 导入 > 截图识图 > 自动采集 > 手动。
 *  - 冲突解决：高优先级覆盖；同优先级按记录时间（recorded_at，缺省用请求时刻）取较新者；
 *    低优先级只补空字段（merged），不覆盖已有值；值完全相同则跳过（unchanged）。
 *  - 同一晚跨午夜睡眠统一归属「醒来日」（metric_date 即醒来日，与既有 sleep_end 口径一致）。
 *  - 缺失日不补零：查询只返回真实存在的行，调用方按日期自行留空。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import { extractJsonObject, isLlmConfigured, type ChatMessage, type LlmResult } from './llm.js';
import { meteredCompletion } from './quota.js';

// ---------------------------------------------------------------------------
// 来源与优先级
// ---------------------------------------------------------------------------

export const HEALTH_SOURCES = [
  'huawei_health',
  'health_connect',
  'csv_import',
  'screenshot_ai',
  'auto',
  'manual',
] as const;

export type HealthSource = (typeof HEALTH_SOURCES)[number];

/** 来源优先级（数值越大越可信）。按方案 A.3.3：厂商 SDK > CSV 导入 > 截图识图 > 手动。 */
export const SOURCE_PRIORITY: Readonly<Record<HealthSource, number>> = {
  huawei_health: 60,
  health_connect: 50,
  csv_import: 40,
  screenshot_ai: 30,
  auto: 20,
  manual: 10,
};

const SOURCE_LABELS: Readonly<Record<string, string>> = {
  huawei_health: '华为运动健康',
  health_connect: 'Health Connect',
  csv_import: 'CSV 导入',
  screenshot_ai: '截图识图',
  auto: '自动采集',
  manual: '手动录入',
};

export function isHealthSource(value: unknown): value is HealthSource {
  return typeof value === 'string' && (HEALTH_SOURCES as readonly string[]).includes(value);
}

export function priorityForSource(source: string): number {
  return (SOURCE_PRIORITY as Readonly<Record<string, number>>)[source] ?? 0;
}

export function healthSourceLabel(source: string): string {
  return SOURCE_LABELS[source] ?? source;
}

// ---------------------------------------------------------------------------
// 日期/数值基础工具
// ---------------------------------------------------------------------------

const pad2 = (n: number): string => String(n).padStart(2, '0');

function stripBom(s: string): string {
  return s.replace(/^\uFEFF/, '');
}

/** 全角转半角（数字、括号、斜杠、冒号等），用于容错中文/全角导出。 */
function toHalfWidth(s: string): string {
  return s
    .replace(/[\uFF01-\uFF5E]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0xfee0))
    .replace(/\u3000/g, ' ');
}

export function isValidYmd(ymd: string): boolean {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(ymd);
  if (!m) return false;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  const dt = new Date(Date.UTC(y, mo - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === mo - 1 && dt.getUTCDate() === d;
}

function toYmd(y: number, mo: number, d: number): string | null {
  if (!Number.isInteger(y) || !Number.isInteger(mo) || !Number.isInteger(d)) return null;
  if (y < 1900 || y > 2100 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  const ymd = `${y}-${pad2(mo)}-${pad2(d)}`;
  return isValidYmd(ymd) ? ymd : null;
}

/** 以 Asia/Shanghai（UTC+8，无夏令时）计算「今天」的 YYYY-MM-DD。 */
export function todayYmd(now: Date = new Date()): string {
  return new Date(now.getTime() + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

export function addDaysYmd(ymd: string, delta: number): string {
  const [y, m, d] = ymd.split('-').map(Number);
  const dt = new Date(Date.UTC(y ?? 1970, (m ?? 1) - 1, (d ?? 1) + delta));
  return `${dt.getUTCFullYear()}-${pad2(dt.getUTCMonth() + 1)}-${pad2(dt.getUTCDate())}`;
}

export function diffDaysYmd(from: string, to: string): number {
  const [fy, fm, fd] = from.split('-').map(Number);
  const [ty, tm, td] = to.split('-').map(Number);
  const a = Date.UTC(fy ?? 1970, (fm ?? 1) - 1, fd ?? 1);
  const b = Date.UTC(ty ?? 1970, (tm ?? 1) - 1, td ?? 1);
  return Math.round((b - a) / 86_400_000);
}

/**
 * 容错日期解析，返回标准 YYYY-MM-DD 或 null（绝不猜测无法确定的日期）。
 * 支持：YYYY-MM-DD / YYYY/M/D / YYYY.M.D / YYYY年M月D日 / YYYYMMDD /
 *       M/D/YYYY（或 D/M/YYYY，依据 >12 的段判断）/ 带时间的时间戳（取书写当地日期）/
 *       Excel 序列号 / 「M月D日」（结合 opts.today 补年份）。
 * 带时间的值直接取日期部分：睡眠导出的「醒来时间」因此自然归到醒来日。
 */
export function normalizeDate(raw: unknown, opts: { today?: string } = {}): string | null {
  if (raw === null || raw === undefined) return null;
  if (typeof raw === 'number') {
    if (Number.isInteger(raw) && raw >= 20000 && raw <= 80000) {
      // Excel 1900 日期系统（含 1900-02-29 历史 bug，以 1899-12-30 为原点）
      const dt = new Date(Date.UTC(1899, 11, 30) + raw * 86_400_000);
      return `${dt.getUTCFullYear()}-${pad2(dt.getUTCMonth() + 1)}-${pad2(dt.getUTCDate())}`;
    }
    return null;
  }
  if (raw instanceof Date) {
    if (Number.isNaN(raw.getTime())) return null;
    return `${raw.getFullYear()}-${pad2(raw.getMonth() + 1)}-${pad2(raw.getDate())}`;
  }
  if (typeof raw !== 'string') return null;
  const s = toHalfWidth(stripBom(raw)).trim().replace(/^["']+|["']+$/g, '').trim();
  if (!s) return null;

  // 2026-12-20 / 2026/12/20 / 2026.12.20 / 2026年12月20日（可带时间）
  let m = /^(\d{4})\s*[-/.年]\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})\s*日?(?:[T\s].*)?$/.exec(s);
  if (m) return toYmd(Number(m[1]), Number(m[2]), Number(m[3]));

  // 20261220（可带时间）
  m = /^(\d{4})(\d{2})(\d{2})(?:[T\s].*)?$/.exec(s);
  if (m) return toYmd(Number(m[1]), Number(m[2]), Number(m[3]));

  // 12/20/2026 或 20/12/2026（可带时间）；无法区分时按 月/日/年
  m = /^(\d{1,2})\s*[/.-]\s*(\d{1,2})\s*[/.-]\s*(\d{4})(?:[T\s].*)?$/.exec(s);
  if (m) {
    const a = Number(m[1]);
    const b = Number(m[2]);
    const y = Number(m[3]);
    if (a > 12 && b <= 12) return toYmd(y, b, a);
    return toYmd(y, a, b);
  }

  // 12月20日（缺年份，结合今天推断：若比今天晚则视为去年）
  m = /^(\d{1,2})\s*月\s*(\d{1,2})\s*日?$/.exec(s);
  if (m && opts.today) {
    const today = opts.today;
    const y = Number(today.slice(0, 4));
    const cand = toYmd(y, Number(m[1]), Number(m[2]));
    if (!cand) return null;
    if (cand > today) {
      const prev = toYmd(y - 1, Number(m[1]), Number(m[2]));
      return prev ?? null;
    }
    return cand;
  }

  return null;
}

/** 把任意可解析的时间串归一为 ISO8601 UTC；无效返回 null。 */
export function normalizeTimestampIso(raw: unknown): string | null {
  if (raw === null || raw === undefined) return null;
  if (typeof raw !== 'string') return null;
  const s = toHalfWidth(stripBom(raw)).trim();
  if (!s) return null;
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

const NULLISH_TEXT = new Set(['', '-', '--', '—', 'null', 'none', 'n/a', 'na', '暂无', '无', '未知', '/']);

/** 解析整数指标（容忍千分位、"8,532 步"、"72 次/分"、"85分" 等单位后缀）。 */
export function parseHealthInt(raw: unknown): number | null {
  if (raw === null || raw === undefined) return null;
  if (typeof raw === 'number') {
    if (!Number.isFinite(raw)) return null;
    return Math.round(raw);
  }
  if (typeof raw === 'boolean') return null;
  if (typeof raw !== 'string') return null;
  const s = toHalfWidth(stripBom(raw)).trim();
  if (NULLISH_TEXT.has(s.toLowerCase())) return null;
  const compact = s.replace(/[,\s，]/g, '');
  const m = /^[+]?(\d+(?:\.\d+)?)/.exec(compact);
  if (!m) return null;
  const n = Number(m[1]);
  if (!Number.isFinite(n)) return null;
  return Math.round(n);
}

/** 睡眠时长单位提示：分钟 / 小时 / 自动（按数值大小与单位后缀判断）。 */
export type SleepUnitHint = 'min' | 'hour' | 'auto';

/**
 * 解析睡眠时长为整数分钟：
 *  - 数字/纯数字串：按 unitHint；auto 时 ≤24 视为小时（如 7.5 → 450），>24 视为分钟（450 → 450）
 *  - "7h30m" / "7小时30分" / "7小时" / "7.5h" / "450分钟" / "450 min" / "07:30" / "7:30:00"
 * 非法或超过 24 小时返回 null。
 */
export function sleepMinutesFromValue(raw: unknown, unitHint: SleepUnitHint = 'auto'): number | null {
  if (raw === null || raw === undefined) return null;
  const finish = (n: number): number | null => {
    if (!Number.isFinite(n) || n < 0) return null;
    let mins: number;
    if (unitHint === 'hour') mins = Math.round(n * 60);
    else if (unitHint === 'min') mins = Math.round(n);
    else mins = n <= 24 ? Math.round(n * 60) : Math.round(n);
    return mins >= 0 && mins <= 1440 ? mins : null;
  };
  if (typeof raw === 'number') return finish(raw);
  if (typeof raw !== 'string') return null;
  const s = toHalfWidth(stripBom(raw)).trim().toLowerCase().replace(/\s+/g, '');
  if (NULLISH_TEXT.has(s)) return null;

  // hh:mm(:ss)
  let m = /^(\d{1,3}):(\d{1,2})(?::\d{1,2})?$/.exec(s);
  if (m) {
    const mins = Number(m[1]) * 60 + Number(m[2]);
    return mins >= 0 && mins <= 1440 ? mins : null;
  }
  // 7h30m / 7h / 7小时30分 / 7时30分 / 7.5h / 7.5小时
  m = /^(\d+(?:\.\d+)?)(?:h|hr|hrs|hour|hours|小时|时)(?:(\d+(?:\.\d+)?)(?:m|min|mins|minute|minutes|分钟|分)?)?$/.exec(s);
  if (m) {
    const h = Number(m[1]);
    const mm = m[2] ? Number(m[2]) : 0;
    const total = Math.round(h * 60 + mm);
    return total >= 0 && total <= 1440 ? total : null;
  }
  // 450m / 450分钟 / 450min
  m = /^(\d+(?:\.\d+)?)(?:m|min|mins|minute|minutes|分钟|分)$/.exec(s);
  if (m) {
    const total = Math.round(Number(m[1]));
    return total >= 0 && total <= 1440 ? total : null;
  }
  // 纯数字串
  if (/^[+]?\d+(?:\.\d+)?$/.test(s)) return finish(Number(s));
  return null;
}

// ---------------------------------------------------------------------------
// 指标范围与记录结构
// ---------------------------------------------------------------------------

export const HEALTH_METRIC_LIMITS = {
  steps: { min: 0, max: 200000, label: '步数', unit: '步' },
  resting_hr: { min: 20, max: 250, label: '静息心率', unit: '次/分' },
  sleep_score: { min: 0, max: 100, label: '睡眠评分', unit: '分' },
  sleep_minutes: { min: 0, max: 1440, label: '睡眠时长', unit: '分钟' },
} as const;

export type HealthMetricKey = keyof typeof HEALTH_METRIC_LIMITS;
export const HEALTH_METRIC_KEYS: readonly HealthMetricKey[] = ['steps', 'resting_hr', 'sleep_score', 'sleep_minutes'];

/** 校验单个指标值是否在合理范围（必须是整数）；合法返回 null，否则返回中文原因。 */
export function metricRangeError(field: HealthMetricKey, value: number): string | null {
  const lim = HEALTH_METRIC_LIMITS[field];
  if (typeof value !== 'number' || !Number.isFinite(value) || !Number.isInteger(value)) {
    return `${lim.label}需为 ${lim.min}-${lim.max} 之间的整数（${lim.unit}）`;
  }
  if (value < lim.min || value > lim.max) {
    return `${lim.label}超出合理范围 ${lim.min}-${lim.max} ${lim.unit}（收到 ${value}）`;
  }
  return null;
}

export interface HealthRecordInput {
  date: string;
  steps: number | null;
  resting_hr: number | null;
  sleep_score: number | null;
  sleep_minutes: number | null;
  source: HealthSource;
  source_device: string | null;
  recorded_at: string | null;
}

/** 校验外部传入的原始记录，返回错误列表（不抛异常）。 */
export function validateRawHealthRecord(raw: {
  date?: unknown;
  steps?: unknown;
  resting_hr?: unknown;
  sleep_score?: unknown;
  sleep_minutes?: unknown;
}): { errors: string[]; record: HealthRecordInput | null } {
  const errors: string[] = [];
  const date = typeof raw.date === 'string' ? normalizeDate(raw.date, { today: todayYmd() }) : null;
  if (!date) errors.push('date 需为有效日期（YYYY-MM-DD）');
  const values: Record<HealthMetricKey, number | null> = {
    steps: null,
    resting_hr: null,
    sleep_score: null,
    sleep_minutes: null,
  };
  let hasAny = false;
  for (const key of HEALTH_METRIC_KEYS) {
    const v = raw[key];
    if (v === undefined || v === null) continue;
    if (typeof v !== 'number' || !Number.isFinite(v)) {
      errors.push(`${HEALTH_METRIC_LIMITS[key].label}需为数字`);
      continue;
    }
    const err = metricRangeError(key, v);
    if (err) {
      errors.push(err);
      continue;
    }
    values[key] = v;
    hasAny = true;
  }
  if (!hasAny && errors.length === 0) errors.push('至少填写一项健康指标');
  if (errors.length > 0 || !date) {
    return { errors: errors.length > 0 ? errors : ['记录不完整'], record: null };
  }
  return {
    errors: [],
    record: {
      date,
      steps: values.steps,
      resting_hr: values.resting_hr,
      sleep_score: values.sleep_score,
      sleep_minutes: values.sleep_minutes,
      source: 'manual',
      source_device: null,
      recorded_at: null,
    },
  };
}

// ---------------------------------------------------------------------------
// 读取
// ---------------------------------------------------------------------------

interface DailyMetricRow {
  owner_id?: string;
  metric_date: string;
  sleep_duration_min?: number | null;
  screen_time_min?: number | null;
  steps?: number | null;
  resting_hr?: number | null;
  sleep_score?: number | null;
  sleep_minutes?: number | null;
  source: string;
  source_device?: string | null;
  source_priority?: number | null;
  recorded_at?: string | null;
  updated_at: string;
  deleted_at?: string | null;
}

/** 对外的健康日视图（缺失指标为 null，绝不补 0）。 */
export interface HealthDay {
  date: string;
  steps: number | null;
  resting_hr: number | null;
  sleep_score: number | null;
  sleep_minutes: number | null;
  source: string;
  source_label: string;
  source_device: string | null;
  source_priority: number;
  recorded_at: string | null;
  updated_at: string;
}

function numOrNull(v: unknown): number | null {
  return typeof v === 'number' && Number.isFinite(v) ? v : null;
}

function rowToHealthDay(row: DailyMetricRow): HealthDay {
  const storedPriority = numOrNull(row.source_priority) ?? 0;
  return {
    date: row.metric_date,
    steps: numOrNull(row.steps),
    resting_hr: numOrNull(row.resting_hr),
    sleep_score: numOrNull(row.sleep_score),
    // 兼容既有 daily_metrics 的 sleep_duration_min（历史/通用资源写入）
    sleep_minutes: numOrNull(row.sleep_minutes) ?? numOrNull(row.sleep_duration_min),
    source: row.source,
    source_label: healthSourceLabel(row.source),
    source_device: row.source_device ?? null,
    source_priority: storedPriority > 0 ? storedPriority : priorityForSource(row.source),
    recorded_at: row.recorded_at ?? null,
    updated_at: row.updated_at,
  };
}

const HEALTH_ROW_WHERE = `deleted_at IS NULL AND (
  steps IS NOT NULL OR resting_hr IS NOT NULL OR sleep_score IS NOT NULL
  OR sleep_minutes IS NOT NULL OR sleep_duration_min IS NOT NULL
)`;

/**
 * 范围查询：只返回 [from, to] 内真实存在且有健康指标的行，按日期升序。
 * 缺失日不会出现在结果里（调用方按日期轴自行留空，不要补零）。
 */
export function listHealthDays(db: Database.Database, ownerId: string, from: string, to: string): HealthDay[] {
  const rows = db
    .prepare(
      `SELECT * FROM daily_metrics
        WHERE owner_id = ? AND metric_date >= ? AND metric_date <= ? AND ${HEALTH_ROW_WHERE}
        ORDER BY metric_date ASC`,
    )
    .all(ownerId, from, to) as DailyMetricRow[];
  return rows.map(rowToHealthDay);
}

/** 最新一条健康记录（可按 onOrBefore 截断，例如只看今天及以前）；没有则 null。 */
export function getLatestHealthDay(db: Database.Database, ownerId: string, onOrBefore?: string): HealthDay | null {
  const rows = (
    onOrBefore
      ? db
          .prepare(
            `SELECT * FROM daily_metrics
              WHERE owner_id = ? AND metric_date <= ? AND ${HEALTH_ROW_WHERE}
              ORDER BY metric_date DESC LIMIT 1`,
          )
          .all(ownerId, onOrBefore)
      : db
          .prepare(
            `SELECT * FROM daily_metrics
              WHERE owner_id = ? AND ${HEALTH_ROW_WHERE}
              ORDER BY metric_date DESC LIMIT 1`,
          )
          .all(ownerId)
  ) as DailyMetricRow[];
  const row = rows[0];
  return row ? rowToHealthDay(row) : null;
}

// ---------------------------------------------------------------------------
// 写入（按优先级与更新时间解决冲突）
// ---------------------------------------------------------------------------

export type UpsertAction = 'inserted' | 'updated' | 'merged' | 'skipped';

export interface UpsertOutcome {
  date: string;
  action: UpsertAction;
  /** 跳过/合并时的机器可读原因：unchanged | lower_priority | older_conflict */
  code?: string;
  /** 中文说明（写进导入统计的 skipped_rows 供 UI 展示） */
  reason?: string;
  /** 生效来源（merged/skipped 保留原来源） */
  source: string;
  source_label: string;
}

interface MergedValues {
  steps: number | null;
  resting_hr: number | null;
  sleep_score: number | null;
  sleep_minutes: number | null;
}

function existingValues(row: DailyMetricRow): MergedValues {
  return {
    steps: numOrNull(row.steps),
    resting_hr: numOrNull(row.resting_hr),
    sleep_score: numOrNull(row.sleep_score),
    sleep_minutes: numOrNull(row.sleep_minutes) ?? numOrNull(row.sleep_duration_min),
  };
}

function getRow(db: Database.Database, ownerId: string, date: string): DailyMetricRow | undefined {
  return db
    .prepare(`SELECT * FROM daily_metrics WHERE owner_id = ? AND metric_date = ?`)
    .get(ownerId, date) as DailyMetricRow | undefined;
}

const INSERT_SQL = `INSERT INTO daily_metrics
  (owner_id, metric_date, steps, resting_hr, sleep_score, sleep_minutes, sleep_duration_min,
   source, source_device, source_priority, recorded_at, created_at, updated_at, deleted_at)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
  ON CONFLICT(owner_id, metric_date) DO UPDATE SET
    steps = excluded.steps, resting_hr = excluded.resting_hr, sleep_score = excluded.sleep_score,
    sleep_minutes = excluded.sleep_minutes, sleep_duration_min = excluded.sleep_duration_min,
    source = excluded.source, source_device = excluded.source_device, source_priority = excluded.source_priority,
    recorded_at = excluded.recorded_at, updated_at = excluded.updated_at, deleted_at = NULL`;

const UPDATE_SQL = `UPDATE daily_metrics SET
  steps = ?, resting_hr = ?, sleep_score = ?, sleep_minutes = ?, sleep_duration_min = ?,
  source = ?, source_device = ?, source_priority = ?, recorded_at = ?, updated_at = ?, deleted_at = NULL
  WHERE owner_id = ? AND metric_date = ?`;

function sameValues(a: MergedValues, b: MergedValues): boolean {
  return (
    a.steps === b.steps &&
    a.resting_hr === b.resting_hr &&
    a.sleep_score === b.sleep_score &&
    a.sleep_minutes === b.sleep_minutes
  );
}

/**
 * 写入一条健康记录（按 owner_id + metric_date upsert）。
 *  - 新行 / 复活软删行 → inserted
 *  - 高优先级，或同优先级且 incoming 较新（>=）→ 覆盖非空字段（空字段保留原值），updated
 *  - 低优先级，或同优先级但更旧 → 只补原行缺失（NULL）的字段：有可补则 merged，否则 skipped
 *  - 所有非空字段值都与已有相同 → skipped（unchanged）
 * 注意：sleep_minutes 与既有 sleep_duration_min 同步写入，保证旧消费者（AI 摘要/周报）读到同一份睡眠时长。
 */
export function upsertHealthRecord(
  db: Database.Database,
  ownerId: string,
  input: HealthRecordInput,
  now: string = nowIso(),
): UpsertOutcome {
  if (!isValidYmd(input.date)) {
    throw new HttpError(400, 'invalid_date', 'date 需为有效日期（YYYY-MM-DD）');
  }
  if (!isHealthSource(input.source)) {
    throw new HttpError(400, 'invalid_source', '不支持的健康数据来源');
  }
  const priority = priorityForSource(input.source);
  const existing = getRow(db, ownerId, input.date);

  // 新行，或原行已被软删除（视为新记录复活）
  if (!existing || existing.deleted_at) {
    db.prepare(INSERT_SQL).run(
      ownerId,
      input.date,
      input.steps,
      input.resting_hr,
      input.sleep_score,
      input.sleep_minutes,
      input.sleep_minutes,
      input.source,
      input.source_device,
      priority,
      input.recorded_at ?? now,
      now,
      now,
    );
    return {
      date: input.date,
      action: 'inserted',
      source: input.source,
      source_label: healthSourceLabel(input.source),
    };
  }

  const existingPriority =
    (numOrNull(existing.source_priority) ?? 0) > 0
      ? (numOrNull(existing.source_priority) as number)
      : priorityForSource(existing.source);
  const existingStamp = existing.recorded_at ?? existing.updated_at ?? '';
  const incomingStamp = input.recorded_at ?? now;
  const higherPriority = priority > existingPriority;
  const canOverwrite = higherPriority || (priority === existingPriority && incomingStamp >= existingStamp);

  const cur = existingValues(existing);

  if (canOverwrite) {
    const merged: MergedValues = {
      steps: input.steps ?? cur.steps,
      resting_hr: input.resting_hr ?? cur.resting_hr,
      sleep_score: input.sleep_score ?? cur.sleep_score,
      sleep_minutes: input.sleep_minutes ?? cur.sleep_minutes,
    };
    if (sameValues(merged, cur)) {
      return {
        date: input.date,
        action: 'skipped',
        code: 'unchanged',
        reason: `数据无变化（已有 ${healthSourceLabel(existing.source)} 记录）`,
        source: existing.source,
        source_label: healthSourceLabel(existing.source),
      };
    }
    // 覆盖时的元数据：来源/优先级/记录时间取 incoming；设备名在跨来源且 incoming 未提供时清空，避免沿用旧来源设备
    const device = input.source_device ?? (higherPriority ? null : (existing.source_device ?? null));
    const recordedAt = input.recorded_at ?? now;
    db.prepare(UPDATE_SQL).run(
      merged.steps,
      merged.resting_hr,
      merged.sleep_score,
      merged.sleep_minutes,
      merged.sleep_minutes,
      input.source,
      device,
      priority,
      recordedAt,
      now,
      ownerId,
      input.date,
    );
    return {
      date: input.date,
      action: 'updated',
      source: input.source,
      source_label: healthSourceLabel(input.source),
    };
  }

  // 低优先级或同优先级更旧：只能补原行为 NULL 的字段，不能覆盖已有值
  const filled: MergedValues = {
    steps: cur.steps ?? input.steps,
    resting_hr: cur.resting_hr ?? input.resting_hr,
    sleep_score: cur.sleep_score ?? input.sleep_score,
    sleep_minutes: cur.sleep_minutes ?? input.sleep_minutes,
  };
  if (sameValues(filled, cur)) {
    const code = priority < existingPriority ? 'lower_priority' : 'older_conflict';
    const reason =
      priority < existingPriority
        ? `来源优先级较低（${healthSourceLabel(input.source)} < ${healthSourceLabel(existing.source)}），不覆盖已有数据`
        : `来源优先级相同但记录时间更早，保留较新的 ${healthSourceLabel(existing.source)} 数据`;
    return {
      date: input.date,
      action: 'skipped',
      code,
      reason,
      source: existing.source,
      source_label: healthSourceLabel(existing.source),
    };
  }
  // 仅补空：保持原行的 source/source_device/source_priority/recorded_at 不变
  db.prepare(
    `UPDATE daily_metrics SET steps = ?, resting_hr = ?, sleep_score = ?, sleep_minutes = ?, sleep_duration_min = ?,
       updated_at = ? WHERE owner_id = ? AND metric_date = ?`,
  ).run(
    filled.steps,
    filled.resting_hr,
    filled.sleep_score,
    filled.sleep_minutes,
    filled.sleep_minutes,
    now,
    ownerId,
    input.date,
  );
  return {
    date: input.date,
    action: 'merged',
    code: 'filled_missing',
    reason: `低优先级来源仅补全缺失字段，保留 ${healthSourceLabel(existing.source)} 来源归属`,
    source: existing.source,
    source_label: healthSourceLabel(existing.source),
  };
}

export interface UpsertBatchSummary {
  total: number;
  inserted: number;
  updated: number;
  merged: number;
  skipped: number;
  outcomes: UpsertOutcome[];
}

/** 批量 upsert（同一事务内）。 */
export function upsertHealthRecords(
  db: Database.Database,
  ownerId: string,
  inputs: readonly HealthRecordInput[],
  now: string = nowIso(),
): UpsertBatchSummary {
  const summary: UpsertBatchSummary = { total: inputs.length, inserted: 0, updated: 0, merged: 0, skipped: 0, outcomes: [] };
  const run = db.transaction(() => {
    for (const input of inputs) {
      const out = upsertHealthRecord(db, ownerId, input, now);
      summary.outcomes.push(out);
      summary[out.action] += 1;
    }
  });
  run();
  return summary;
}

// ---------------------------------------------------------------------------
// CSV 解析与导入（华为运动健康 / 通用列名映射）
// ---------------------------------------------------------------------------

export class HealthCsvError extends Error {}

type CsvField = 'date' | 'steps' | 'resting_hr' | 'sleep_score' | 'sleep_minutes' | 'source_device' | 'recorded_at';

const FIELD_ALIASES: Readonly<Record<CsvField, readonly string[]>> = {
  date: [
    '日期', 'date', 'day', 'metric_date', 'metricdate', '测量日期', '统计日期', '记录日期', '数据日期',
    '数据时间', '时间', 'time', 'timestamp', '醒来日期', '醒来时间', '起床时间', '起床日期',
    'wake_date', 'wake_up_date', 'wakeup_date', 'sleep_date', '睡眠日期', 'sleep_end', '结束时间',
  ],
  steps: [
    '步数', 'steps', 'step', 'step_count', 'stepcount', 'total_steps', '总步数', '每日步数',
    '活动步数', '步数统计', '全天步数',
  ],
  resting_hr: [
    '静息心率', 'resting_hr', 'restinghr', 'resting_heart_rate', 'restingheartrate',
    '平均静息心率', '静息心率平均值', 'resting_hr_bpm',
  ],
  sleep_score: ['睡眠评分', 'sleep_score', 'sleepscore', '睡眠得分', 'sleep_quality_score', '睡眠质量评分'],
  sleep_minutes: [
    '睡眠时长', 'sleep_minutes', 'sleepminutes', 'sleep_duration', 'sleep_duration_min', 'sleepduration',
    '睡眠总时长', '睡眠时间', '总睡眠时长', '睡眠', 'sleep_hours', '睡眠小时数',
  ],
  source_device: ['设备', '设备名称', 'device', 'device_name', '来源设备', '终端', '手环', '穿戴设备'],
  recorded_at: ['recorded_at', 'recordedat', 'updated_at', 'updatedat', '更新时间', '同步时间', 'capture_time', '采集时间'],
};

const CSV_FIELD_ORDER: readonly CsvField[] = [
  'date',
  'steps',
  'resting_hr',
  'sleep_score',
  'sleep_minutes',
  'source_device',
  'recorded_at',
];

/** 表头归一化：去 BOM/空白/下划线/连字符、全角转半角、小写。 */
function normHeader(h: string): string {
  return toHalfWidth(stripBom(h))
    .trim()
    .toLowerCase()
    .replace(/[\s_\-]+/g, '');
}

function stripParens(h: string): string {
  return h.replace(/\([^)]*\)/g, '').replace(/\[[^\]]*\]/g, '');
}

const ALIAS_INDEX: ReadonlyMap<string, CsvField> = (() => {
  const m = new Map<string, CsvField>();
  for (const field of CSV_FIELD_ORDER) {
    for (const alias of FIELD_ALIASES[field]) {
      const key = normHeader(alias);
      if (!m.has(key)) m.set(key, field);
    }
  }
  return m;
})();

function classifyHeader(header: string): CsvField | null {
  const h = normHeader(header);
  if (!h) return null;
  const exact = ALIAS_INDEX.get(h);
  if (exact) return exact;
  const base = stripParens(h);
  const baseHit = ALIAS_INDEX.get(base);
  if (baseHit) return baseHit;
  return null;
}

function detectSleepUnit(header: string): SleepUnitHint {
  const h = normHeader(header);
  if (/(小时|hours?|hrs?|\(h\)|\(时\)|时$)/.test(h)) return 'hour';
  if (/(分钟|mins?|minutes?|\(分\)|分$)/.test(h)) return 'min';
  if (h.includes('sleep_minutes') || h.includes('sleep_duration_min')) return 'min';
  if (h.includes('sleep_hours')) return 'hour';
  return 'auto';
}

export interface CsvColumns {
  date?: number;
  steps?: number;
  resting_hr?: number;
  sleep_score?: number;
  sleep_minutes?: number;
  source_device?: number;
  recorded_at?: number;
  sleep_unit: SleepUnitHint;
}

/** 表头 → 列下标映射（同时识别各列睡眠时长单位）。 */
export function mapHealthHeaders(headers: readonly string[]): CsvColumns {
  const cols: CsvColumns = { sleep_unit: 'auto' };
  headers.forEach((raw, idx) => {
    const field = classifyHeader(raw);
    if (!field) return;
    if (cols[field] === undefined) cols[field] = idx;
    if (field === 'sleep_minutes') cols.sleep_unit = detectSleepUnit(raw);
  });
  return cols;
}

function detectDelimiter(text: string): string {
  const lines = stripBom(text)
    .split(/\r?\n|\r/)
    .filter((l) => l.trim() !== '')
    .slice(0, 12);
  const cands = [',', '\t', ';'];
  let best = ',';
  let bestCount = 0;
  for (const c of cands) {
    let n = 0;
    for (const line of lines) {
      let inQ = false;
      for (const ch of line) {
        if (ch === '"') inQ = !inQ;
        else if (!inQ && ch === c) n += 1;
      }
    }
    if (n > bestCount) {
      bestCount = n;
      best = c;
    }
  }
  return best;
}

/** RFC4180 风格解析（支持引号、转义双引号、引号内换行/分隔符、CRLF/LF/CR）。 */
export function parseDelimited(text: string, delimiter: string): string[][] {
  const src = stripBom(text);
  const rows: string[][] = [];
  let row: string[] = [];
  let cell = '';
  let inQuotes = false;
  let i = 0;
  const pushRow = () => {
    row.push(cell);
    rows.push(row);
    row = [];
    cell = '';
  };
  while (i < src.length) {
    const ch = src[i] as string;
    if (inQuotes) {
      if (ch === '"') {
        if (src[i + 1] === '"') {
          cell += '"';
          i += 2;
          continue;
        }
        inQuotes = false;
        i += 1;
        continue;
      }
      cell += ch;
      i += 1;
      continue;
    }
    if (ch === '"' && cell.trim() === '') {
      inQuotes = true;
      cell = '';
      i += 1;
      continue;
    }
    if (ch === delimiter) {
      row.push(cell);
      cell = '';
      i += 1;
      continue;
    }
    if (ch === '\r') {
      if (src[i + 1] === '\n') i += 1;
      pushRow();
      i += 1;
      continue;
    }
    if (ch === '\n') {
      pushRow();
      i += 1;
      continue;
    }
    cell += ch;
    i += 1;
  }
  if (cell.length > 0 || row.length > 0) pushRow();
  return rows.filter((r) => r.some((c) => c.trim() !== ''));
}

export interface CsvSkip {
  row: number;
  date: string | null;
  code: string;
  reason: string;
}

export interface ParsedHealthRow {
  /** 原始表格中的数据行号（从 1 开始，含表头与前导说明行；与表格软件行号一致） */
  row: number;
  date: string | null;
  record?: HealthRecordInput;
  skip?: CsvSkip;
}

export interface ParsedHealthCsv {
  total: number;
  rows: ParsedHealthRow[];
}

const SKIP_REASON_EMPTY = '没有可导入的指标（步数/静息心率/睡眠评分/睡眠时长全为空）';

/**
 * 解析健康 CSV（不写库）。找不到可用表头时抛 HealthCsvError（路由转 400）。
 *  - 自动跳过表头前的说明行（如华为导出的标题/账号信息），取第一个同时含「日期」与至少一个指标列的行作表头；
 *  - 自动识别 , / Tab / ; 分隔符；容错 UTF-8 BOM、中文列名、全角字符、带单位数值、多种日期格式；
 *  - 空单元格 = 未测量（null），不会写成 0；
 *  - 非空但无法解析/超范围的指标 → 整行跳过并给出中文原因（不写入半截脏数据）。
 */
export function parseHealthCsv(
  csv: string,
  opts: { now?: string; device?: string } = {},
): ParsedHealthCsv {
  const text = stripBom(String(csv ?? ''));
  if (text.trim() === '') throw new HealthCsvError('CSV 内容为空');
  const delimiter = detectDelimiter(text);
  const table = parseDelimited(text, delimiter);
  if (table.length === 0) throw new HealthCsvError('CSV 内容为空');

  // 在前 12 行里找表头：包含「日期」列且至少一个健康指标列
  let headerIdx = -1;
  let cols: CsvColumns = { sleep_unit: 'auto' };
  for (let i = 0; i < Math.min(table.length, 12); i += 1) {
    const candidate = mapHealthHeaders(table[i] ?? []);
    const metricCount = [candidate.steps, candidate.resting_hr, candidate.sleep_score, candidate.sleep_minutes].filter(
      (v) => v !== undefined,
    ).length;
    if (candidate.date !== undefined && metricCount > 0) {
      headerIdx = i;
      cols = candidate;
      break;
    }
  }
  if (headerIdx < 0) {
    const first = mapHealthHeaders(table[0] ?? []);
    const hasDate = first.date !== undefined;
    const hasMetric = [first.steps, first.resting_hr, first.sleep_score, first.sleep_minutes].some((v) => v !== undefined);
    if (!hasDate) {
      throw new HealthCsvError(
        'CSV 缺少日期列：请包含「日期」（或 date / 日期时间 / 醒来时间 等）列，且不要修改表头',
      );
    }
    if (!hasMetric) {
      throw new HealthCsvError(
        'CSV 缺少健康指标列：至少需要「步数」「静息心率」「睡眠评分」「睡眠时长」中的一列',
      );
    }
    throw new HealthCsvError('CSV 格式无法识别：请确认首行或前几行包含「日期 + 步数/静息心率/睡眠评分/睡眠时长」表头');
  }

  const now = opts.now ?? nowIso();
  const today = todayYmd(new Date(now));
  const rows: ParsedHealthRow[] = [];

  for (let i = headerIdx + 1; i < table.length; i += 1) {
    const cells = table[i] ?? [];
    const rowNo = i + 1;
    const cellAt = (idx: number | undefined): string => (idx === undefined ? '' : String(cells[idx] ?? '').trim());
    const skipRow = (date: string | null, code: string, reason: string): void => {
      rows.push({ row: rowNo, date, skip: { row: rowNo, date, code, reason } });
    };

    const dateRaw = cellAt(cols.date);
    const date = normalizeDate(dateRaw, { today });
    if (!date) {
      const shown = dateRaw === '' ? '空' : `"${dateRaw}"`;
      skipRow(null, 'invalid_date', `日期无法识别或缺失（${shown}）`);
      continue;
    }

    const record: HealthRecordInput = {
      date,
      steps: null,
      resting_hr: null,
      sleep_score: null,
      sleep_minutes: null,
      source: 'csv_import',
      source_device: opts.device?.trim() ? opts.device.trim().slice(0, 120) : 'CSV 文件',
      recorded_at: null,
    };
    let rowError: string | null = null;

    // 步数
    const stepsRaw = cellAt(cols.steps);
    if (stepsRaw !== '') {
      const v = parseHealthInt(stepsRaw);
      if (v === null) rowError = `步数无法识别或超出范围（收到 "${stepsRaw}"）`;
      else {
        const err = metricRangeError('steps', v);
        if (err) rowError = `${err}（收到 "${stepsRaw}"）`;
        else record.steps = v;
      }
    }
    // 静息心率
    const rhrRaw = cellAt(cols.resting_hr);
    if (!rowError && rhrRaw !== '') {
      const v = parseHealthInt(rhrRaw);
      if (v === null) rowError = `静息心率无法识别或超出范围（收到 "${rhrRaw}"）`;
      else {
        const err = metricRangeError('resting_hr', v);
        if (err) rowError = `${err}（收到 "${rhrRaw}"）`;
        else record.resting_hr = v;
      }
    }
    // 睡眠评分
    const scoreRaw = cellAt(cols.sleep_score);
    if (!rowError && scoreRaw !== '') {
      const v = parseHealthInt(scoreRaw);
      if (v === null) rowError = `睡眠评分无法识别或超出范围（收到 "${scoreRaw}"）`;
      else {
        const err = metricRangeError('sleep_score', v);
        if (err) rowError = `${err}（收到 "${scoreRaw}"）`;
        else record.sleep_score = v;
      }
    }
    // 睡眠时长
    const sleepRaw = cellAt(cols.sleep_minutes);
    if (!rowError && sleepRaw !== '') {
      const v = sleepMinutesFromValue(sleepRaw, cols.sleep_unit);
      if (v === null) rowError = `睡眠时长无法识别或超出范围（收到 "${sleepRaw}"）`;
      else {
        const err = metricRangeError('sleep_minutes', v);
        if (err) rowError = `${err}（收到 "${sleepRaw}"）`;
        else record.sleep_minutes = v;
      }
    }
    if (rowError) {
      skipRow(date, 'invalid_value', rowError);
      continue;
    }
    if (record.steps === null && record.resting_hr === null && record.sleep_score === null && record.sleep_minutes === null) {
      skipRow(date, 'empty', SKIP_REASON_EMPTY);
      continue;
    }

    // 可选元数据：设备名 / 记录时间（无效时间忽略，不影响指标入库）
    const device = cellAt(cols.source_device);
    if (device !== '') record.source_device = device.slice(0, 120);
    const recRaw = cellAt(cols.recorded_at);
    if (recRaw !== '') {
      const iso = normalizeTimestampIso(recRaw);
      if (iso) record.recorded_at = iso;
    }
    rows.push({ row: rowNo, date, record });
  }

  return { total: rows.length, rows };
}

export interface HealthImportSummary {
  source: 'csv_import';
  total: number;
  inserted: number;
  updated: number;
  merged: number;
  skipped: number;
  dates: string[];
  outcomes: UpsertOutcome[];
  skipped_rows: CsvSkip[];
}

/**
 * CSV 导入：解析 + 按来源优先级 upsert（单事务，任一步失败整体回滚）。
 * 返回逐行统计、生效日期与所有跳过原因（解析阶段 + 冲突阶段）。
 */
export function importHealthCsv(
  db: Database.Database,
  ownerId: string,
  csv: string,
  opts: { now?: string; device?: string } = {},
): HealthImportSummary {
  const now = opts.now ?? nowIso();
  const parsed = parseHealthCsv(csv, { now, device: opts.device });
  const summary: HealthImportSummary = {
    source: 'csv_import',
    total: parsed.total,
    inserted: 0,
    updated: 0,
    merged: 0,
    skipped: 0,
    dates: [],
    outcomes: [],
    skipped_rows: [],
  };
  const dateSet = new Set<string>();
  const run = db.transaction(() => {
    for (const r of parsed.rows) {
      if (!r.record || r.skip) {
        summary.skipped += 1;
        if (r.skip) summary.skipped_rows.push(r.skip);
        continue;
      }
      const out = upsertHealthRecord(db, ownerId, r.record, now);
      summary.outcomes.push(out);
      summary[out.action] += 1;
      if (out.action === 'skipped') {
        summary.skipped_rows.push({
          row: r.row,
          date: out.date,
          code: out.code ?? 'skipped',
          reason: out.reason ?? '未更新',
        });
      } else {
        dateSet.add(out.date);
      }
    }
  });
  run();
  summary.dates = [...dateSet].sort();
  summary.skipped_rows.sort((a, b) => a.row - b.row);
  return summary;
}

// ---------------------------------------------------------------------------
// 截图 AI 识图：提示词 + 结果归一化（纯函数，可单测）+ LLM 调用
// ---------------------------------------------------------------------------

export interface RecognizedHealthFields {
  date: string | null;
  steps: number | null;
  resting_hr: number | null;
  sleep_score: number | null;
  sleep_minutes: number | null;
}

function emptyRecognized(): RecognizedHealthFields {
  return { date: null, steps: null, resting_hr: null, sleep_score: null, sleep_minutes: null };
}

const HEALTH_RECOGNIZE_SYSTEM = (today: string): string =>
  [
    '你是 LifeOS 的健康数据提取助手。用户会给你一张手机健康 App（如华为运动健康、Apple 健康、小米运动健康等）的截图。',
    '请只提取图片中明确显示的健康指标，输出一个 JSON 对象，只允许包含下面 5 个键：',
    '- "date": 数据所属日期。睡眠记录取「醒来日」（日期标题/醒来时间显示的日期），格式 YYYY-MM-DD；无法确定时为 null。',
    '- "steps": 步数，整数（单位：步）。只取当日步数总量；未显示或看不清时为 null。',
    '- "resting_hr": 静息心率，整数（单位：次/分）。只取「静息心率」，不要把运动心率、最大心率、最低心率、当前心率当成静息心率；未显示时为 null。',
    '- "sleep_score": 睡眠评分，整数（0-100）；未显示时为 null。',
    '- "sleep_minutes": 睡眠总时长，整数分钟（例如 7 小时 30 分钟 = 450）。只取总睡眠时长，不要用卧床时长/在床时间代替；未显示时为 null。',
    '',
    '严格遵守：',
    `1. 只提取图片中明确显示的内容。看不清、被截断、只能猜测的一律返回 null，不要编造，不要用常识补全。今天是 ${today}（Asia/Shanghai）。`,
    '2. 图中带单位的数值按上面定义换算为整数（如 8,532 步 → 8532，7小时30分 → 450）；不要做其他推算（如用步数估距离、用时长估评分）。',
    '3. 如果图中写「今天」或只有月日：今天是 ' + today + '，「今天」即今天；只有月日时结合今天推断年份（若该月日比今天晚，则视为去年）。',
    '4. 如果图中同时出现多天数据，只提取最主要/日期最晚的那一天，不要混合多天；无法判断归属哪一天时 date 返回 null。',
    '5. 只输出一个 JSON 对象，不要 Markdown 代码块，不要解释。格式：',
    '{"date": "YYYY-MM-DD" 或 null, "steps": 整数或 null, "resting_hr": 整数或 null, "sleep_score": 整数或 null, "sleep_minutes": 整数或 null}',
  ].join('\n');

/** 构造视觉大模型消息（OpenAI 兼容的 image_url content 数组）。 */
export function buildHealthRecognizeMessages(dataUrl: string, today: string = todayYmd()): ChatMessage[] {
  return [
    { role: 'system', content: HEALTH_RECOGNIZE_SYSTEM(today) },
    {
      role: 'user',
      content: [
        { type: 'text', text: '请提取这张健康截图中的指标，只返回 JSON。' },
        { type: 'image_url', image_url: { url: dataUrl } },
      ],
    },
  ];
}

function pickKey(raw: Record<string, unknown>, keys: readonly string[]): unknown {
  for (const k of keys) {
    if (k in raw) return raw[k];
  }
  return undefined;
}

/**
 * 把模型返回的 JSON 归一化为白名单字段（永不 throw，不确定/非法 → null）。
 * 同时接受少量别名键（如 sleep_duration_min / resting_heart_rate / metric_date）。
 * 所有字段都会出现在结果里，缺失即 null。
 */
export function normalizeRecognizedHealth(
  raw: unknown,
  opts: { today?: string } = {},
): { fields: RecognizedHealthFields; warnings: string[] } {
  const fields = emptyRecognized();
  const warnings: string[] = [];
  const today = opts.today ?? todayYmd();
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { fields, warnings: ['未能从图片中识别出健康数据，请手动补录或导入 CSV'] };
  }
  const obj = raw as Record<string, unknown>;

  // date
  const rawDate = pickKey(obj, ['date', 'metric_date', 'record_date']);
  if (rawDate !== null && rawDate !== undefined && String(rawDate).trim() !== '') {
    const d = normalizeDate(rawDate, { today });
    if (d) fields.date = d;
    else warnings.push(`日期无法识别（收到 "${String(rawDate).slice(0, 24)}"），已留空`);
  }

  // 整数指标：steps / resting_hr / sleep_score
  const intFields: Array<{ key: 'steps' | 'resting_hr' | 'sleep_score'; aliases: readonly string[] }> = [
    { key: 'steps', aliases: ['steps', 'step_count', 'total_steps'] },
    { key: 'resting_hr', aliases: ['resting_hr', 'resting_heart_rate', 'restingHeartRate'] },
    { key: 'sleep_score', aliases: ['sleep_score', 'sleepScore'] },
  ];
  for (const { key, aliases } of intFields) {
    const v = pickKey(obj, aliases);
    if (v === null || v === undefined) continue;
    if (typeof v === 'string' && NULLISH_TEXT.has(toHalfWidth(v).trim().toLowerCase())) continue;
    const n = parseHealthInt(v);
    if (n === null) {
      warnings.push(`${HEALTH_METRIC_LIMITS[key].label}无法识别（收到 "${String(v).slice(0, 24)}"），已留空`);
      continue;
    }
    const err = metricRangeError(key, n);
    if (err) {
      warnings.push(`${err}，已留空`);
      continue;
    }
    fields[key] = n;
  }

  // sleep_minutes：数字按分钟；字符串支持 "7小时30分" / "450分钟"（小数 ≤24 视为小时）
  const rawSleep = pickKey(obj, ['sleep_minutes', 'sleep_duration_min', 'sleepMinutes']);
  if (rawSleep !== null && rawSleep !== undefined) {
    if (!(typeof rawSleep === 'string' && NULLISH_TEXT.has(toHalfWidth(rawSleep).trim().toLowerCase()))) {
      const n = sleepMinutesFromValue(rawSleep, 'auto');
      if (n === null) {
        warnings.push(`睡眠时长无法识别或超出范围（收到 "${String(rawSleep).slice(0, 24)}"），已留空`);
      } else {
        const err = metricRangeError('sleep_minutes', n);
        if (err) warnings.push(`${err}，已留空`);
        else fields.sleep_minutes = n;
      }
    }
  }

  const recognizedCount = [
    fields.date,
    fields.steps,
    fields.resting_hr,
    fields.sleep_score,
    fields.sleep_minutes,
  ].filter((v) => v !== null).length;
  const metricCount = [fields.steps, fields.resting_hr, fields.sleep_score, fields.sleep_minutes].filter(
    (v) => v !== null,
  ).length;
  if (metricCount === 0) {
    warnings.push('未能从图片中识别出有效的健康指标，请手动补录或换一张更清晰的截图');
  } else if (recognizedCount < 5) {
    warnings.push('部分字段未在图片中明确显示或无法确定，已留空，请核对后补录');
  }
  return { fields, warnings };
}

/** 解析模型文本输出（提取 JSON 对象后归一化）。无 JSON 时抛错，由路由转为 502。 */
export function parseRecognizedHealthContent(
  content: string,
  opts: { today?: string } = {},
): { fields: RecognizedHealthFields; warnings: string[] } {
  const parsed = extractJsonObject<Record<string, unknown>>(content);
  return normalizeRecognizedHealth(parsed, opts);
}

export interface HealthRecognizeResult {
  fields: RecognizedHealthFields;
  warnings: string[];
  model: string;
  usage: LlmResult['usage'];
}

/**
 * 调用现有视觉大模型提取健康指标（不写库、不落盘；由客户端确认后再 POST /api/health/records）。
 *  - 未配置大模型 → 503 llm_not_configured（客户端可降级到手动补录/CSV）
 *  - 配额/限流 429 原样抛出；其他失败 → 502 recognize_failed
 *  - 配额记账沿用现有识图 feature "form-image"
 */
export async function recognizeHealthFromImage(
  dataUrl: string,
  ownerId: string,
  today: string = todayYmd(),
): Promise<HealthRecognizeResult> {
  if (!isLlmConfigured()) {
    throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可识图；可手动补录或导入 CSV');
  }
  const messages = buildHealthRecognizeMessages(dataUrl, today);
  let llmRes: LlmResult;
  try {
    llmRes = await meteredCompletion(ownerId, 'form-image', messages, {
      temperature: 0.1,
      maxTokens: 800,
      jsonMode: true,
      timeoutMs: 75_000,
    });
  } catch (err) {
    if (err instanceof HttpError && err.statusCode === 429) throw err;
    // 模型偶发输出非 JSON 文本：模型层（jsonMode 结果校验）会直接抛错。此时按「未能识别」降级为
    // 全 null + warning（200，由用户手动补录），而不是 502；真正的上游/网络故障仍返回 502。
    const msg = err instanceof Error ? err.message : String(err);
    if (/\bjson\b/i.test(msg)) {
      const fallback = normalizeRecognizedHealth(null, { today });
      return { fields: fallback.fields, warnings: fallback.warnings, model: '', usage: null };
    }
    throw new HttpError(502, 'recognize_failed', '图片识别失败，请换一张更清晰的截图，或手动补录/导入 CSV');
  }
  let outcome: { fields: RecognizedHealthFields; warnings: string[] };
  try {
    outcome = parseRecognizedHealthContent(llmRes.content, { today });
  } catch {
    // 模型偶尔会把 JSON 包在说明文字里或输出非法 JSON：给出可降级提示，不当作服务端崩溃
    const fallback = normalizeRecognizedHealth(null, { today });
    return { fields: fallback.fields, warnings: fallback.warnings, model: llmRes.model, usage: llmRes.usage };
  }
  return { fields: outcome.fields, warnings: outcome.warnings, model: llmRes.model, usage: llmRes.usage };
}

/** 便于路由/脚本复用的指标字段白名单（顺序与前端卡片一致）。 */
export const HEALTH_FIELD_LABELS: Readonly<Record<string, string>> = {
  steps: '步数',
  resting_hr: '静息心率',
  sleep_score: '睡眠评分',
  sleep_minutes: '睡眠时长',
};
