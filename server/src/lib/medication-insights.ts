/**
 * v1.6 服药打卡依从性 + 余药续方提醒 —— 纯逻辑（无 IO，时间由调用方传入）。
 *
 * 约定（与 app/lib/utils/medication_insights.dart 同口径）：
 * - 日期一律是北京时间的日历日 `YYYY-MM-DD`；服药时段 `HH:mm` 是北京时间的墙上时间。
 * - 服药时段解析：逗号 / 中文逗号 / 顿号 / 分号 / 空白分隔；接受 `H:mm` 与 `HH:mm`，
 *   统一规范成 `HH:mm`；非法片段直接丢弃；去重后升序。
 * - 依从率：窗口为「截至 today（含）的最近 N 天」，应服 = 每日有效时段数 × 窗口内
 *   「不早于创建日期（北京时间）」的天数；已服只统计落在计划时段内且未软删的打卡记录
 *   （另外兼容旧版 medications.taken_slots_json / last_taken_date 标记，见 effectiveTaken）。
 * - streak：从 today 往前连续「当天所有应服时段都已打卡」的天数。today 尚未完成时
 *   不打断连续记录，从昨天开始回溯（给今天还没到的时段留余地）。
 * - 余药：剩余天数 = stock_qty / (每日时段数 × dose_per_take)；
 *   stock_qty 为空/非法 → unknown；stock_qty ≤ 0 → empty；无法估算 → unknown；
 *   remaining_days ≤ refill_remind_days → low；否则 ok。
 *   refill_remind=0 只表示「不提醒」（alert=false），不改变 status。
 * - 所有非法输入都安全兜底，不抛异常。
 */

export const BEIJING_OFFSET_MINUTES = 8 * 60;
export const ADHERENCE_WINDOWS = [7, 30] as const;
export const DEFAULT_DOSE_PER_TAKE = 1;
export const DEFAULT_REFILL_REMIND_DAYS = 7;
export const MAX_REFILL_REMIND_DAYS = 365;
export const MAX_ADD_QTY = 10_000;
export const MAX_STOCK_QTY = 100_000;
const MAX_WINDOW_DAYS = 3_660;
const BEIJING_TZ = 'Asia/Shanghai';

export type MedicationRow = {
  id?: string | null;
  owner_id?: string | null;
  person_name?: string | null;
  med_name?: string | null;
  dosage?: string | null;
  schedule_time?: string | null;
  taken_slots_json?: string | null;
  last_taken_date?: string | null;
  notes?: string | null;
  is_active?: number | string | boolean | null;
  stock_qty?: number | string | null;
  stock_unit?: string | null;
  dose_per_take?: number | string | null;
  refill_remind_days?: number | string | null;
  refill_remind?: number | string | boolean | null;
  created_at?: string | null;
  updated_at?: string | null;
  deleted_at?: string | null;
};

export type MedicationLogRow = {
  id?: string | null;
  owner_id?: string | null;
  medication_id?: string | null;
  slot?: string | null;
  taken_date?: string | null;
  taken_at?: string | null;
  created_at?: string | null;
  updated_at?: string | null;
  deleted_at?: string | null;
};

export type DoseStatus = 'taken' | 'pending' | 'missed';
export type DayOverallStatus = 'done' | 'partial' | 'pending' | 'missed' | 'none';
export type StockLevelStatus = 'ok' | 'low' | 'empty' | 'unknown';

export type TakenMark = { takenAt: string | null; source: 'log' | 'legacy' };

export type SlotInsight = {
  slot: string;
  status: DoseStatus;
  taken_at: string | null;
  source: 'log' | 'legacy' | null;
};

export type AdherenceWindow = {
  days: number;
  expected: number;
  taken: number;
  /** 0..1，保留 4 位小数；expected=0 时为 null（不适用/未在服）。 */
  rate: number | null;
};

export type StockInsight = {
  status: StockLevelStatus;
  stock_qty: number | null;
  stock_unit: string;
  dose_per_take: number;
  /** 每日估算消耗量；服药时段为空/非法时为 null。 */
  daily_usage: number | null;
  /** 估算剩余天数（1 位小数）；无法估算为 null。 */
  remaining_days: number | null;
  refill_remind_days: number;
  refill_remind: boolean;
  /** 是否应该展示续药提醒（开关打开且 low/empty）。 */
  alert: boolean;
};

export type TodayInsight = {
  date: string;
  slots: SlotInsight[];
  due: number;
  taken: number;
  pending: number;
  missed: number;
  status: DayOverallStatus;
};

export type MedicationInsight = {
  id: string;
  person_name: string;
  med_name: string;
  dosage: string;
  schedule_time: string;
  schedule: string[];
  is_active: 0 | 1;
  stock_qty: number | null;
  stock_unit: string;
  dose_per_take: number;
  refill_remind_days: number;
  refill_remind: 0 | 1;
  today: TodayInsight;
  adherence: { '7d': AdherenceWindow; '30d': AdherenceWindow };
  streak: number;
  stock: StockInsight;
};

export type AdherenceAggregate = { expected: number; taken: number; rate: number | null };

export type MedicationSummary = {
  medications: number;
  due_today: number;
  taken_today: number;
  pending_today: number;
  missed_today: number;
  completed_today: number;
  completion_rate: number | null;
  adherence_7d: AdherenceAggregate;
  adherence_30d: AdherenceAggregate;
  needs_refill: number;
  low: number;
  empty: number;
  unknown: number;
  ok: number;
  streak_max: number;
  all_done_today: boolean;
};

export type MedicationInsightsPayload = {
  today: string;
  timezone: string;
  medications: MedicationInsight[];
  summary: MedicationSummary;
};

// ───────────────────────── 基础工具 ─────────────────────────

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

function round(value: number, digits: number): number {
  const factor = 10 ** digits;
  return Math.round(value * factor) / factor;
}

/** 宽松地把 number / 数字字符串转成有限数字，其余返回 null。 */
export function toFiniteNumber(value: unknown): number | null {
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if (trimmed === '') return null;
    const n = Number(trimmed);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

/** 严格校验 `YYYY-MM-DD` 且必须是真实存在的日历日。 */
export function isValidDay(value: unknown): value is string {
  if (typeof value !== 'string') return false;
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!m) return false;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return false;
  const dt = new Date(Date.UTC(y, mo - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === mo - 1 && dt.getUTCDate() === d;
}

/** 返回某时刻对应的北京时间日期与当日分钟数（0..1439）。 */
export function beijingClock(now: Date = new Date()): { date: string; minutes: number } {
  const raw = now instanceof Date ? now.getTime() : Number.NaN;
  const ms = Number.isFinite(raw) ? raw : Date.now();
  const shifted = new Date(ms + BEIJING_OFFSET_MINUTES * 60_000);
  return {
    date: shifted.toISOString().slice(0, 10),
    minutes: shifted.getUTCHours() * 60 + shifted.getUTCMinutes(),
  };
}

/** 北京时间「今天」。 */
export function beijingToday(now: Date = new Date()): string {
  return beijingClock(now).date;
}

/** 日期平移（仅接受合法日期，否则返回空串）。 */
export function shiftDay(day: string, delta: number): string {
  if (!isValidDay(day) || !Number.isFinite(delta)) return '';
  const t = Date.parse(`${day}T00:00:00Z`);
  const d = Math.trunc(delta);
  return new Date(t + d * 86_400_000).toISOString().slice(0, 10);
}

/** a - b 的天数差（a、b 均为合法 YYYY-MM-DD）。 */
export function diffDays(a: string, b: string): number {
  if (!isValidDay(a) || !isValidDay(b)) return Number.NaN;
  return Math.round((Date.parse(`${a}T00:00:00Z`) - Date.parse(`${b}T00:00:00Z`)) / 86_400_000);
}

/** 规范单个服药时段：接受 `H:mm` / `HH:mm`（半角或全角冒号），返回 `HH:mm` 或 null。 */
export function normalizeSlot(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const m = /^(\d{1,2})[:：](\d{2})$/.exec(value.trim());
  if (!m) return null;
  const h = Number(m[1]);
  const min = Number(m[2]);
  if (!Number.isInteger(h) || !Number.isInteger(min) || h < 0 || h > 23 || min < 0 || min > 59) {
    return null;
  }
  return `${pad2(h)}:${pad2(min)}`;
}

/** 时段 → 当日分钟数；非法返回 null。 */
export function slotMinutes(slot: string): number | null {
  const s = normalizeSlot(slot);
  if (!s) return null;
  return Number(s.slice(0, 2)) * 60 + Number(s.slice(3, 5));
}

/** 解析 schedule_time：逗号/中文逗号/顿号/分号/空白分隔，HH:mm 校验，去重升序。 */
export function parseSchedule(raw: unknown): string[] {
  if (typeof raw !== 'string') return [];
  const set = new Set<string>();
  for (const token of raw.split(/[\s,，、;；]+/)) {
    if (!token) continue;
    const slot = normalizeSlot(token);
    if (slot) set.add(slot);
  }
  return [...set].sort();
}

// ───────────────────────── 字段清洗 ─────────────────────────

export function isMedicationActive(med: MedicationRow): boolean {
  const v = med.is_active;
  if (v === undefined || v === null) return true; // 缺省按在服处理（表默认 1）
  if (typeof v === 'boolean') return v;
  return toFiniteNumber(v) === 1;
}

export function sanitizeDosePerTake(value: unknown): number {
  const n = toFiniteNumber(value);
  return n !== null && n > 0 ? n : DEFAULT_DOSE_PER_TAKE;
}

/** 当前余量：非法/缺失返回 null（未知）；负数保留（状态按 empty 兜底）。 */
export function sanitizeStockQty(value: unknown): number | null {
  const n = toFiniteNumber(value);
  return n === null ? null : round(n, 3);
}

export function sanitizeStockUnit(value: unknown): string {
  if (typeof value !== 'string') return '';
  return value.trim().slice(0, 24);
}

export function sanitizeRemindDays(value: unknown): number {
  const n = toFiniteNumber(value);
  if (n === null) return DEFAULT_REFILL_REMIND_DAYS;
  return Math.min(MAX_REFILL_REMIND_DAYS, Math.max(0, Math.floor(n)));
}

export function reminderEnabled(value: unknown): boolean {
  if (value === undefined || value === null) return true; // 默认 1
  if (typeof value === 'boolean') return value;
  const n = toFiniteNumber(value);
  return n === null ? true : n !== 0;
}

/** created_at（ISO 时间）对应的北京日期；缺失/非法返回 null。 */
export function createdDayOf(med: MedicationRow): string | null {
  if (typeof med.created_at !== 'string' || med.created_at.trim() === '') return null;
  const ms = Date.parse(med.created_at);
  if (!Number.isFinite(ms)) return null;
  return beijingClock(new Date(ms)).date;
}

// ───────────────────────── 旧版打卡字段兼容 ─────────────────────────

function parseLegacySlots(med: MedicationRow): Record<string, string> {
  let obj: unknown = med.taken_slots_json;
  if (typeof obj === 'string') {
    if (obj.trim() === '') return {};
    try {
      obj = JSON.parse(obj);
    } catch {
      return {};
    }
  }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return {};
  const out: Record<string, string> = {};
  for (const [key, val] of Object.entries(obj as Record<string, unknown>)) {
    const slot = normalizeSlot(key);
    if (slot && isValidDay(val)) out[slot] = val;
  }
  return out;
}

/**
 * 旧版 medications 的打卡标记（family_hub 页面 / 离线降级沿用）：
 * - taken_slots_json: { "08:00": "2026-12-20", ... }，每个时段只记最近一次打卡日期；
 * - last_taken_date: 当天所有时段都完成时的日期。
 */
export function legacyTakenMap(med: MedicationRow, schedule = parseSchedule(med.schedule_time)): Map<string, string> {
  const out = new Map<string, string>();
  if (schedule.length === 0) return out;
  const sched = new Set(schedule);
  for (const [slot, date] of Object.entries(parseLegacySlots(med))) {
    if (sched.has(slot)) out.set(slot, date);
  }
  if (isValidDay(med.last_taken_date)) {
    for (const slot of schedule) {
      if (!out.has(slot)) out.set(slot, med.last_taken_date);
    }
  }
  return out;
}

function legacyTakenAt(date: string, slot: string): string {
  return `${date}T${slot}:00+08:00`;
}

/** 某药的有效打卡索引，key = `${taken_date}|${slot}`；旧版标记优先级低于 medication_logs。 */
export function effectiveTaken(med: MedicationRow, logs: readonly MedicationLogRow[] | null | undefined): Map<string, TakenMark> {
  if (!med || typeof med !== 'object') return new Map<string, TakenMark>();
  const schedule = parseSchedule(med.schedule_time);
  const sched = new Set(schedule);
  const map = new Map<string, TakenMark>();
  if (sched.size === 0) return map;
  for (const [slot, date] of legacyTakenMap(med, schedule)) {
    map.set(`${date}|${slot}`, { takenAt: legacyTakenAt(date, slot), source: 'legacy' });
  }
  const list = Array.isArray(logs) ? logs : [];
  const medId = typeof med.id === 'string' ? med.id : '';
  for (const log of list) {
    if (!log || typeof log !== 'object') continue;
    if (log.deleted_at) continue;
    if (medId && log.medication_id && log.medication_id !== medId) continue;
    const slot = normalizeSlot(log.slot);
    const date = log.taken_date;
    if (!slot || !sched.has(slot) || !isValidDay(date)) continue;
    const takenAt = typeof log.taken_at === 'string' && log.taken_at.trim() !== '' ? log.taken_at : null;
    map.set(`${date}|${slot}`, { takenAt, source: 'log' });
  }
  return map;
}

// ───────────────────────── 当日状态 ─────────────────────────

/** 某日应服时段：仅未删除、在服（is_active=1）、且不早于创建日期的药。 */
export function dueSlotsFor(med: MedicationRow, date: string): string[] {
  if (!med || typeof med !== 'object') return [];
  if (!isValidDay(date)) return [];
  if (med.deleted_at) return [];
  if (!isMedicationActive(med)) return [];
  const created = createdDayOf(med);
  if (created && date < created) return [];
  return parseSchedule(med.schedule_time);
}

/**
 * 某日各时段状态。
 * - date < today → 未打卡即 missed；date > today → pending。
 * - date == today → 只有「参考日 today 等于真实今天 actualToday」才按 nowMinutes 判断：
 *   时段早于当前分钟 → missed，否则 pending；参考日早于真实今天 → missed；晚于 → pending。
 */
export function doseSlotsForDay(
  med: MedicationRow,
  taken: Map<string, TakenMark>,
  date: string,
  today: string,
  nowMinutes = 0,
  actualToday = today,
): SlotInsight[] {
  const due = dueSlotsFor(med, date);
  if (due.length === 0) return [];
  const minutes = Number.isFinite(nowMinutes) ? Math.min(24 * 60, Math.max(0, Math.trunc(nowMinutes))) : 24 * 60;
  const real = isValidDay(actualToday) ? actualToday : today;
  return due.map((slot): SlotInsight => {
    const mark = taken.get(`${date}|${slot}`);
    if (mark) return { slot, status: 'taken', taken_at: mark.takenAt, source: mark.source };
    let status: DoseStatus;
    if (date < today) status = 'missed';
    else if (date > today) status = 'pending';
    else if (today < real) status = 'missed';
    else if (today > real) status = 'pending';
    else {
      const mins = slotMinutes(slot);
      status = mins !== null && mins < minutes ? 'missed' : 'pending';
    }
    return { slot, status, taken_at: null, source: null };
  });
}

function overallStatus(counts: { due: number; taken: number; missed: number }): DayOverallStatus {
  if (counts.due <= 0) return 'none';
  if (counts.taken >= counts.due) return 'done';
  if (counts.taken > 0) return 'partial';
  if (counts.missed > 0) return 'missed';
  return 'pending';
}

export function countSlots(slots: readonly SlotInsight[]): { due: number; taken: number; pending: number; missed: number } {
  let taken = 0;
  let pending = 0;
  let missed = 0;
  for (const s of slots) {
    if (s.status === 'taken') taken += 1;
    else if (s.status === 'pending') pending += 1;
    else missed += 1;
  }
  return { due: slots.length, taken, pending, missed };
}

/**
 * 最近 N 天依从率（窗口含 today，共 N 天）。
 * 应服 = 每日时段数 × 窗口内不早于创建日期的天数；软删/停用的药 expected=0，rate=null。
 */
export function adherenceForRange(
  med: MedicationRow,
  taken: Map<string, TakenMark>,
  today: string,
  days: number,
): AdherenceWindow {
  const requested = Number.isFinite(days) ? Math.min(MAX_WINDOW_DAYS, Math.trunc(days)) : 0;
  const empty: AdherenceWindow = { days: requested, expected: 0, taken: 0, rate: null };
  if (!med || typeof med !== 'object') return empty;
  if (!isValidDay(today) || requested <= 0) return empty;
  if (med.deleted_at || !isMedicationActive(med)) return empty;
  const schedule = parseSchedule(med.schedule_time);
  if (schedule.length === 0) return empty;
  const created = createdDayOf(med);
  const start = shiftDay(today, -(requested - 1));
  if (!start) return empty;
  let expected = 0;
  let takenCount = 0;
  for (let i = 0; i < requested; i += 1) {
    const date = shiftDay(start, i);
    if (!date) continue;
    if (created && date < created) continue;
    expected += schedule.length;
    for (const slot of schedule) {
      if (taken.has(`${date}|${slot}`)) takenCount += 1;
    }
  }
  return {
    days: requested,
    expected,
    taken: takenCount,
    rate: expected > 0 ? round(takenCount / expected, 4) : null,
  };
}

/** 连续打卡天数：见文件头口径。 */
export function streakFor(med: MedicationRow, taken: Map<string, TakenMark>, today: string): number {
  if (!med || typeof med !== 'object') return 0;
  if (!isValidDay(today)) return 0;
  if (med.deleted_at || !isMedicationActive(med)) return 0;
  const schedule = parseSchedule(med.schedule_time);
  if (schedule.length === 0) return 0;
  const created = createdDayOf(med);
  const completed = (date: string): boolean => {
    if (!isValidDay(date)) return false;
    if (created && date < created) return false;
    for (const slot of schedule) {
      if (!taken.has(`${date}|${slot}`)) return false;
    }
    return true;
  };
  let cursor = today;
  if (!completed(cursor)) cursor = shiftDay(cursor, -1);
  let streak = 0;
  while (streak < MAX_WINDOW_DAYS) {
    if (!isValidDay(cursor)) break;
    if (created && cursor < created) break;
    if (!completed(cursor)) break;
    streak += 1;
    cursor = shiftDay(cursor, -1);
  }
  return streak;
}

// ───────────────────────── 余药 / 续方 ─────────────────────────

export function stockInsightFor(med: MedicationRow): StockInsight {
  if (!med || typeof med !== 'object') {
    return {
      status: 'unknown',
      stock_qty: null,
      stock_unit: '',
      dose_per_take: DEFAULT_DOSE_PER_TAKE,
      daily_usage: null,
      remaining_days: null,
      refill_remind_days: DEFAULT_REFILL_REMIND_DAYS,
      refill_remind: true,
      alert: false,
    };
  }
  const schedule = parseSchedule(med.schedule_time);
  const dosePerTake = sanitizeDosePerTake(med.dose_per_take);
  const stockQty = sanitizeStockQty(med.stock_qty);
  const remindDays = sanitizeRemindDays(med.refill_remind_days);
  const remind = reminderEnabled(med.refill_remind);
  const stockUnit = sanitizeStockUnit(med.stock_unit);
  const dailyUsage = schedule.length > 0 ? round(schedule.length * dosePerTake, 6) : null;
  let remainingDays: number | null = null;
  let status: StockLevelStatus;
  if (stockQty === null) {
    status = 'unknown';
  } else if (stockQty <= 0) {
    status = 'empty';
    remainingDays = 0;
  } else if (dailyUsage === null || dailyUsage <= 0) {
    status = 'unknown';
  } else {
    remainingDays = stockQty / dailyUsage;
    status = remainingDays <= remindDays ? 'low' : 'ok';
  }
  return {
    status,
    stock_qty: stockQty,
    stock_unit: stockUnit,
    dose_per_take: dosePerTake,
    daily_usage: dailyUsage,
    remaining_days: remainingDays === null ? null : round(remainingDays, 1),
    refill_remind_days: remindDays,
    refill_remind: remind,
    alert: remind && (status === 'low' || status === 'empty'),
  };
}

export type AddQtyResult =
  | { ok: true; addQty: number }
  | { ok: false; code: 'invalid_add_qty' | 'add_qty_too_large' };

/** 校验续方补充数量：缺省为 1，必须是正数（JSON number），最多 3 位小数，上限 MAX_ADD_QTY。 */
export function parseAddQty(value: unknown): AddQtyResult {
  if (value === undefined || value === null) return { ok: true, addQty: 1 };
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    return { ok: false, code: 'invalid_add_qty' };
  }
  if (value > MAX_ADD_QTY) return { ok: false, code: 'add_qty_too_large' };
  const rounded = round(value, 3);
  if (rounded <= 0) return { ok: false, code: 'invalid_add_qty' };
  return { ok: true, addQty: rounded };
}

/** 计算补充后的余量：空/负数按 0 起算，结果不得超过 MAX_STOCK_QTY。 */
export function nextStockQty(current: unknown, addQty: number): { ok: true; stockQty: number } | { ok: false; code: 'stock_limit' } {
  const base = sanitizeStockQty(current);
  const safeBase = base === null || base < 0 ? 0 : base;
  const add = Number.isFinite(addQty) && addQty > 0 ? addQty : 0;
  const next = round(safeBase + add, 3);
  if (!Number.isFinite(next) || next > MAX_STOCK_QTY) return { ok: false, code: 'stock_limit' };
  return { ok: true, stockQty: next };
}

/** 校验打卡时间 at：缺省用当前时间；无时区后缀按北京时间（+08:00）解释；非法返回 null。 */
export function normalizeTakenAt(value: unknown, now: Date = new Date()): string | null {
  if (value === undefined || value === null || value === '') {
    const t = now instanceof Date ? now.getTime() : Number.NaN;
    return new Date(Number.isFinite(t) ? t : Date.now()).toISOString();
  }
  if (typeof value !== 'string') return null;
  const s = value.trim();
  const m = /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(:\d{2}(\.\d{1,9})?)?(Z|[+-]\d{2}:?\d{2})?$/.exec(s);
  if (!m) return null;
  const hasZone = m[5] !== undefined;
  const ms = Date.parse(hasZone ? s.replace(' ', 'T') : `${m[1]}T${m[2]}${m[3] ?? ':00'}+08:00`);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

// ───────────────────────── 汇总 ─────────────────────────

export function medicationInsight(
  med: MedicationRow,
  logs: readonly MedicationLogRow[] | null | undefined,
  today: string,
  nowMinutes = 0,
  actualToday = today,
): MedicationInsight {
  const m: MedicationRow = med && typeof med === 'object' ? med : {};
  const refToday = isValidDay(today) ? today : beijingToday();
  const realToday = isValidDay(actualToday) ? actualToday : refToday;
  const parsed = parseSchedule(m.schedule_time);
  const taken = effectiveTaken(m, logs);
  const slots = doseSlotsForDay(m, taken, refToday, refToday, nowMinutes, realToday);
  const counts = countSlots(slots);
  const stock = stockInsightFor(m);
  return {
    id: typeof m.id === 'string' ? m.id : String(m.id ?? ''),
    person_name: typeof m.person_name === 'string' ? m.person_name : '',
    med_name: typeof m.med_name === 'string' ? m.med_name : '',
    dosage: typeof m.dosage === 'string' ? m.dosage : '',
    schedule_time: typeof m.schedule_time === 'string' ? m.schedule_time : '',
    schedule: parsed,
    is_active: isMedicationActive(m) ? 1 : 0,
    stock_qty: stock.stock_qty,
    stock_unit: stock.stock_unit,
    dose_per_take: stock.dose_per_take,
    refill_remind_days: stock.refill_remind_days,
    refill_remind: stock.refill_remind ? 1 : 0,
    today: { date: refToday, slots, ...counts, status: overallStatus(counts) },
    adherence: {
      '7d': adherenceForRange(m, taken, refToday, 7),
      '30d': adherenceForRange(m, taken, refToday, 30),
    },
    streak: streakFor(m, taken, refToday),
    stock,
  };
}

function aggregateAdherence(list: readonly MedicationInsight[], key: '7d' | '30d'): AdherenceAggregate {
  let expected = 0;
  let taken = 0;
  for (const m of list) {
    expected += m.adherence[key].expected;
    taken += m.adherence[key].taken;
  }
  return { expected, taken, rate: expected > 0 ? round(taken / expected, 4) : null };
}

/**
 * 仅统计未删除且在服的药（is_active=1、deleted_at 为空），保持传入顺序。
 * logs 可以是全部成员的日志，会按 medication_id 过滤。
 */
export function buildMedicationInsights(
  meds: readonly MedicationRow[] | null | undefined,
  logs: readonly MedicationLogRow[] | null | undefined,
  today: string,
  nowMinutes = 0,
  actualToday = today,
): MedicationInsightsPayload {
  const refToday = isValidDay(today) ? today : beijingToday();
  const list: MedicationInsight[] = [];
  for (const med of Array.isArray(meds) ? meds : []) {
    if (!med || typeof med !== 'object') continue;
    if (med.deleted_at) continue;
    if (!isMedicationActive(med)) continue;
    list.push(medicationInsight(med, logs, refToday, nowMinutes, actualToday));
  }
  let due = 0;
  let taken = 0;
  let pending = 0;
  let missed = 0;
  let completed = 0;
  let streakMax = 0;
  let low = 0;
  let empty = 0;
  let unknown = 0;
  let ok = 0;
  let needsRefill = 0;
  for (const m of list) {
    due += m.today.due;
    taken += m.today.taken;
    pending += m.today.pending;
    missed += m.today.missed;
    if (m.today.status === 'done') completed += 1;
    if (m.streak > streakMax) streakMax = m.streak;
    if (m.stock.status === 'ok') ok += 1;
    else if (m.stock.status === 'low') low += 1;
    else if (m.stock.status === 'empty') empty += 1;
    else unknown += 1;
    if (m.stock.alert) needsRefill += 1;
  }
  return {
    today: refToday,
    timezone: BEIJING_TZ,
    medications: list,
    summary: {
      medications: list.length,
      due_today: due,
      taken_today: taken,
      pending_today: pending,
      missed_today: missed,
      completed_today: completed,
      completion_rate: due > 0 ? round(taken / due, 4) : null,
      adherence_7d: aggregateAdherence(list, '7d'),
      adherence_30d: aggregateAdherence(list, '30d'),
      needs_refill: needsRefill,
      low,
      empty,
      unknown,
      ok,
      streak_max: streakMax,
      all_done_today: list.length > 0 && due > 0 && taken >= due,
    },
  };
}
