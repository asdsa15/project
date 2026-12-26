/**
 * LifeOS 2.6.x 家庭任务扩展（C 批）
 *
 * 范围：
 *  1. 家务轮值冲突 + 单次换班（只改当次 occurrence，不动 chores.rotation_json）
 *  2. 车辆共享跑腿：车主从车辆日期 / 维护计划中选一条，显式选择共享备注，创建家庭任务
 *  3. 提醒去重助手：同一 object + stage 只保留一条 pending；claim / complete 会取消 pending
 *
 * 隐私边界：
 *  - 排班模板 / 例外 / 备注从不离开本模块；冲突结果只给「当次轮值人本人」返回 flag + 时间段。
 *  - 车辆任务快照只含 name / due_date / 显式选择的 note；不带车牌、不带原始车辆备注批次。
 *  - 关联支出只允许任务 owner 本人的 expense；家庭其他成员看不到 transaction id。
 *
 * 本模块只负责建表与领域逻辑，HTTP 层见 routes/family-tasks.ts。
 */
import type BetterSqlite3 from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { addDaysYmd, listYmdRange, shanghaiWeekStartYmd, shanghaiYmd } from './period.js';
import { HttpError, validDay } from './sync.js';

export type FamilyTasksDb = BetterSqlite3.Database;
export type FamilyTaskActor = { id: string; role?: string };

const DAY_MS = 86_400_000;
/** 换班请求缺省有效期：48 小时；超时后原轮值人保持不变。 */
export const DEFAULT_SWAP_TTL_MS = 48 * 3600 * 1000;
/** 显式共享备注最长字符数。 */
export const MAX_SHARED_NOTE_LENGTH = 2000;

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

/**
 * 幂等建表。路由注册时调用；测试可直接调用。
 * 表名统一带 family_task_ 前缀，避免与其他模块冲突。
 */
export function ensureFamilyTasksSchema(db: FamilyTasksDb): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS family_task_chore_occurrences (
      chore_id            TEXT NOT NULL,
      occurrence_date     TEXT NOT NULL,
      week_start          TEXT NOT NULL,
      base_assignee_id    TEXT,
      base_assignee_ref   TEXT NOT NULL,
      assignee_id         TEXT,
      assignee_ref        TEXT NOT NULL,
      source              TEXT NOT NULL DEFAULT 'rotation' CHECK (source IN ('rotation','swap')),
      swap_id             TEXT,
      version             INTEGER NOT NULL DEFAULT 1,
      created_at          TEXT NOT NULL,
      updated_at          TEXT NOT NULL,
      PRIMARY KEY (chore_id, occurrence_date)
    );
    CREATE INDEX IF NOT EXISTS ix_ft_chore_occ_assignee ON family_task_chore_occurrences(assignee_id);

    CREATE TABLE IF NOT EXISTS family_task_chore_swaps (
      id                  TEXT PRIMARY KEY,
      chore_id            TEXT NOT NULL,
      occurrence_date     TEXT NOT NULL,
      week_start          TEXT NOT NULL,
      proposer_id         TEXT NOT NULL,
      from_assignee_id    TEXT NOT NULL,
      target_id           TEXT NOT NULL,
      status              TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed','accepted','declined','withdrawn','expired')),
      version             INTEGER NOT NULL DEFAULT 1,
      occurrence_version  INTEGER NOT NULL,
      expires_at          TEXT,
      responded_at        TEXT,
      created_at          TEXT NOT NULL,
      updated_at          TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_ft_chore_swaps_occurrence ON family_task_chore_swaps(chore_id, occurrence_date, status);
    CREATE INDEX IF NOT EXISTS ix_ft_chore_swaps_target ON family_task_chore_swaps(target_id, status);
    CREATE UNIQUE INDEX IF NOT EXISTS ux_ft_chore_swaps_open
      ON family_task_chore_swaps(chore_id, occurrence_date) WHERE status = 'proposed';

    CREATE TABLE IF NOT EXISTS family_task_vehicle_errands (
      id                    TEXT PRIMARY KEY,
      owner_id              TEXT NOT NULL,
      assignee_id           TEXT,
      title                 TEXT NOT NULL,
      due_date              TEXT NOT NULL,
      original_due_date     TEXT NOT NULL,
      note                  TEXT,
      source_vehicle_id     TEXT NOT NULL,
      source_type           TEXT NOT NULL CHECK (source_type IN ('vehicle_field','maintenance_plan')),
      source_ref            TEXT NOT NULL,
      status                TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','accepted','completed','cancelled')),
      version               INTEGER NOT NULL DEFAULT 1,
      next_due_date         TEXT,
      linked_transaction_id TEXT,
      accepted_at           TEXT,
      completed_by          TEXT,
      completed_at          TEXT,
      cancelled_by          TEXT,
      cancelled_at          TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL,
      deleted_at            TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_ft_vehicle_errands_owner ON family_task_vehicle_errands(owner_id, status);
    CREATE INDEX IF NOT EXISTS ix_ft_vehicle_errands_assignee ON family_task_vehicle_errands(assignee_id, status);
    CREATE INDEX IF NOT EXISTS ix_ft_vehicle_errands_due ON family_task_vehicle_errands(due_date);

    CREATE TABLE IF NOT EXISTS family_task_reminders (
      id            TEXT PRIMARY KEY,
      object_type   TEXT NOT NULL,
      object_id     TEXT NOT NULL,
      stage         TEXT NOT NULL,
      recipient_id  TEXT NOT NULL DEFAULT '',
      title         TEXT,
      due_at        TEXT,
      status        TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','claimed','completed','cancelled')),
      claimed_by    TEXT,
      claimed_at    TEXT,
      completed_by  TEXT,
      completed_at  TEXT,
      cancelled_at  TEXT,
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_ft_reminders_due ON family_task_reminders(status, due_at);
    CREATE INDEX IF NOT EXISTS ix_ft_reminders_object ON family_task_reminders(object_type, object_id);
    -- 同一 object + stage 只允许一条 pending（与 recipient 无关）
    CREATE UNIQUE INDEX IF NOT EXISTS ux_ft_reminders_pending
      ON family_task_reminders(object_type, object_id, stage) WHERE status = 'pending';
  `);
}

// ---------------------------------------------------------------------------
// 通用日期 / 成员小工具
// ---------------------------------------------------------------------------

/** YYYY-MM-DD 且为真实存在的公历日期。 */
export function isYmd(value: unknown): value is string {
  return typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) && validDay(value);
}

function ymdUtcMs(ymd: string): number {
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return Date.UTC(y, m - 1, d);
}

/** b - a，按 UTC 日历日计算，可负。 */
function diffDays(b: string, a: string): number {
  return Math.round((ymdUtcMs(b) - ymdUtcMs(a)) / DAY_MS);
}

function mod(n: number, m: number): number {
  return ((n % m) + m) % m;
}

function memberName(db: FamilyTasksDb, memberId: string | null | undefined): string | null {
  if (!memberId) return null;
  const row = db.prepare('SELECT name FROM members WHERE id = ?').get(memberId) as { name: string } | undefined;
  return row?.name ?? null;
}

function activeMember(db: FamilyTasksDb, memberId: string): { id: string; name: string } | undefined {
  return db.prepare('SELECT id, name FROM members WHERE id = ? AND deleted_at IS NULL').get(memberId) as
    | { id: string; name: string }
    | undefined;
}

// ---------------------------------------------------------------------------
// 家务轮值：当前当次轮值人
// ---------------------------------------------------------------------------

type ChoreRow = {
  id: string;
  title: string;
  rotation_json: string;
  week_anchor: string;
  notes: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  change_seq: number;
};

function loadChore(db: FamilyTasksDb, choreId: string): ChoreRow | undefined {
  return db.prepare('SELECT * FROM chores WHERE id = ? AND deleted_at IS NULL').get(choreId) as ChoreRow | undefined;
}

/** 解析 rotation_json；仅接受字符串数组，其他内容视为空轮值。 */
function parseRotation(rotationJson: string): string[] {
  try {
    const parsed: unknown = JSON.parse(rotationJson);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((v): v is string => typeof v === 'string' && v.trim() !== '').map((v) => v.trim());
  } catch {
    return [];
  }
}

export type ResolvedRotationEntry = {
  /** 能对应到现有成员（未软删）时为其 id，否则 null */
  memberId: string | null;
  memberName: string | null;
  /** 规范化引用：能解析为成员时统一为 id:<memberId>，否则保留原始条目 */
  ref: string;
};

/**
 * 解析单个轮值条目：
 *  - `id:<memberId>`：按成员 id 匹配；
 *  - 其他文本：按成员姓名精确匹配（重名时应由客户端写入 `id:` 形式）；
 *  - 兼容直接写成员 id 的旧数据。
 */
export function resolveRotationEntry(db: FamilyTasksDb, rawEntry: string): ResolvedRotationEntry {
  const entry = rawEntry.trim();
  const lookupName = db.prepare('SELECT id, name FROM members WHERE name = ? AND deleted_at IS NULL ORDER BY created_at ASC, id ASC LIMIT 1');
  const lookupId = db.prepare('SELECT id, name FROM members WHERE id = ? AND deleted_at IS NULL LIMIT 1');
  if (entry.startsWith('id:')) {
    const id = entry.slice(3).trim();
    const m = id ? (lookupId.get(id) as { id: string; name: string } | undefined) : undefined;
    if (m) return { memberId: m.id, memberName: m.name, ref: `id:${m.id}` };
    return { memberId: null, memberName: null, ref: `id:${id}` };
  }
  const byName = lookupName.get(entry) as { id: string; name: string } | undefined;
  if (byName) return { memberId: byName.id, memberName: byName.name, ref: `id:${byName.id}` };
  const byId = lookupId.get(entry) as { id: string; name: string } | undefined;
  if (byId) return { memberId: byId.id, memberName: byId.name, ref: `id:${byId.id}` };
  return { memberId: null, memberName: null, ref: entry };
}

export type ChoreBaseOccurrence = {
  chore_id: string;
  title: string;
  date: string;
  week_start: string;
  assignee_id: string | null;
  assignee_name: string | null;
  assignee_ref: string;
  raw_entry: string;
};

/**
 * 按 `chores.rotation_json` + `week_anchor` 计算某天当次轮值人。
 * 周索引 = floor((date - week_anchor) / 7)，条目 = rotation[周索引 mod 条目数]。
 * week_anchor 是轮转起始周一（沿用 App 端算法，不依赖“今天”）。
 */
export function computeChoreOccurrence(db: FamilyTasksDb, chore: ChoreRow, date: string): ChoreBaseOccurrence | null {
  if (!isYmd(date)) return null;
  const anchor = chore.week_anchor;
  if (!isYmd(anchor)) return null;
  const roster = parseRotation(chore.rotation_json);
  if (roster.length === 0) return null;
  const weekIndex = Math.floor(diffDays(date, anchor) / 7);
  const raw = roster[mod(weekIndex, roster.length)];
  if (raw === undefined) return null;
  const resolved = resolveRotationEntry(db, raw);
  // occurrence 以「轮值周」为单位（只换本周）：以 week_anchor 为对齐，取该日期所在轮值周的起始日。
  // week_anchor 为周一时与 shanghaiWeekStartYmd(date) 一致。
  const weekStart = addDaysYmd(anchor, weekIndex * 7);
  return {
    chore_id: chore.id,
    title: chore.title,
    date,
    week_start: weekStart,
    assignee_id: resolved.memberId,
    assignee_name: resolved.memberName,
    assignee_ref: resolved.ref,
    raw_entry: raw,
  };
}

// ---------------------------------------------------------------------------
// 排班冲突（shift_templates + shift_exceptions）
// ---------------------------------------------------------------------------

export type ConflictShift = {
  /** 本地起始 HH:mm */
  start: string;
  /** 本地结束 HH:mm（跨天时结束时间落在次日） */
  end: string;
  /** 带 +08:00 的起始时间（跨天时结束日期为次日） */
  start_at: string;
  end_at: string;
};

type ShiftTemplateLite = {
  id: string;
  start_time: string;
  end_time: string;
  start_date: string | null;
  cycle_days: number;
  is_active: number;
};

type ShiftExceptionLite = {
  template_id: string;
  date: string;
  kind: string;
  override_start: string | null;
  override_end: string | null;
};

function parseHHmm(value: unknown): number | null {
  if (typeof value !== 'string') return null;
  const m = /^(\d{1,2}):(\d{2})$/.exec(value.trim());
  if (!m) return null;
  const h = Number(m[1]);
  const mi = Number(m[2]);
  if (!Number.isInteger(h) || !Number.isInteger(mi) || h < 0 || h > 23 || mi < 0 || mi > 59) return null;
  return h * 60 + mi;
}

function fmtHHmm(minutes: number): string {
  return `${String(Math.floor(minutes / 60)).padStart(2, '0')}:${String(minutes % 60).padStart(2, '0')}`;
}

type ShiftInterval = { startMs: number; endMs: number; anchor: string; startMin: number; endMin: number };

/**
 * 展开某成员在指定自然日 [00:00, 24:00)（Asia/Shanghai）内重叠的所有班次。
 * 只 SELECT 时间字段（不取 name / notes / note），从源头避免敏感信息外泄。
 *  - 模板命中：is_active、start_date 已到、diff % cycle_days === 0；
 *  - 例外按 (template_id, date) 以最后一条为准；cancel 取消；override_start+override_end 同时合法才覆盖；
 *  - end <= start 视为跨天（与 App 端一致）；
 *  - 同时检查前一天的跨天班次在本日 00:00 之后的残留。
 */
function listShiftIntervals(db: FamilyTasksDb, memberId: string, date: string): ShiftInterval[] {
  const templates = db
    .prepare(
      `SELECT id, start_time, end_time, start_date, cycle_days, is_active
         FROM shift_templates WHERE owner_id = ? AND deleted_at IS NULL`,
    )
    .all(memberId) as ShiftTemplateLite[];
  if (templates.length === 0) return [];
  const prev = addDaysYmd(date, -1);
  const exceptions = db
    .prepare(
      `SELECT template_id, date, kind, override_start, override_end
         FROM shift_exceptions
        WHERE owner_id = ? AND deleted_at IS NULL AND date IN (?, ?)
        ORDER BY created_at ASC, id ASC`,
    )
    .all(memberId, prev, date) as ShiftExceptionLite[];
  const exMap = new Map<string, ShiftExceptionLite>();
  for (const ex of exceptions) exMap.set(`${ex.template_id}|${ex.date}`, ex);

  const dayStart = ymdUtcMs(date);
  const dayEnd = dayStart + DAY_MS;
  const out: ShiftInterval[] = [];
  for (const anchor of [prev, date]) {
    const anchorStart = ymdUtcMs(anchor);
    for (const t of templates) {
      if (!t.is_active) continue;
      if (!isYmd(t.start_date)) continue;
      const delta = diffDays(anchor, t.start_date);
      if (delta < 0) continue;
      const cycle = Number.isInteger(t.cycle_days) && t.cycle_days >= 1 && t.cycle_days <= 31 ? t.cycle_days : 7;
      if (mod(delta, cycle) !== 0) continue;

      const ex = exMap.get(`${t.id}|${anchor}`);
      if (ex && ex.kind === 'cancel') continue;
      let startMin = parseHHmm(t.start_time);
      let endMin = parseHHmm(t.end_time);
      if (ex && ex.kind !== 'cancel') {
        const os = parseHHmm(ex.override_start);
        const oe = parseHHmm(ex.override_end);
        if (os !== null && oe !== null) {
          startMin = os;
          endMin = oe;
        }
      }
      if (startMin === null || endMin === null) continue;
      const startMs = anchorStart + startMin * 60_000;
      const endMs = anchorStart + endMin * 60_000 + (endMin <= startMin ? DAY_MS : 0);
      if (startMs < dayEnd && endMs > dayStart) {
        out.push({ startMs, endMs, anchor, startMin, endMin });
      }
    }
  }
  out.sort((a, b) => a.startMs - b.startMs);
  return out;
}

/**
 * 计算某成员在指定日期是否有排班冲突；返回时间段（start_at / end_at 为 +08:00 本地时间）。
 * 仅返回时间，不返回班次名称、模板备注或例外原因。
 */
export function computeChoreConflictShifts(db: FamilyTasksDb, memberId: string, date: string): ConflictShift[] {
  if (!isYmd(date)) return [];
  const intervals = listShiftIntervals(db, memberId, date);
  return intervals.map((s) => {
    const cross = s.endMin <= s.startMin;
    const endDate = addDaysYmd(s.anchor, cross ? 1 : 0);
    return {
      start: fmtHHmm(s.startMin),
      end: fmtHHmm(s.endMin),
      start_at: `${s.anchor}T${fmtHHmm(s.startMin)}:00+08:00`,
      end_at: `${endDate}T${fmtHHmm(s.endMin)}:00+08:00`,
    };
  });
}

// ---------------------------------------------------------------------------
// 当次轮值覆盖（occurrence override）与视图
// ---------------------------------------------------------------------------

type OccurrenceRow = {
  chore_id: string;
  occurrence_date: string;
  week_start: string;
  base_assignee_id: string | null;
  base_assignee_ref: string;
  assignee_id: string | null;
  assignee_ref: string;
  source: 'rotation' | 'swap';
  swap_id: string | null;
  version: number;
  created_at: string;
  updated_at: string;
};

function loadOccurrenceRow(db: FamilyTasksDb, choreId: string, date: string): OccurrenceRow | undefined {
  return db
    .prepare('SELECT * FROM family_task_chore_occurrences WHERE chore_id = ? AND occurrence_date = ?')
    .get(choreId, date) as OccurrenceRow | undefined;
}

type EffectiveOccurrence = {
  chore: ChoreRow;
  date: string;
  week_start: string;
  assignee_id: string | null;
  assignee_name: string | null;
  assignee_ref: string;
  source: 'rotation' | 'swap';
  version: number;
  base_assignee_id: string | null;
  base_assignee_ref: string | null;
  materialized: boolean;
};

/**
 * 当次实际轮值人：
 *  - 有 swap 覆盖 → 用覆盖值；
 *  - 否则用当前 rotation 计算结果（若之前物化过 rotation 行，会同步刷新，保证轮值表改动生效）。
 * 纯 rotation 未物化时 version 视为 1。
 */
function resolveEffectiveOccurrence(db: FamilyTasksDb, chore: ChoreRow, date: string): EffectiveOccurrence | null {
  const base = computeChoreOccurrence(db, chore, date);
  // 覆盖行以「轮值周起始日」为键：一次换班影响该周内所有天，其他周仍按 rotation 计算。
  const key = base?.week_start ?? shanghaiWeekStartYmd(date);
  let row = loadOccurrenceRow(db, chore.id, key);
  if (row && row.source === 'rotation' && base) {
    if (
      row.assignee_id !== base.assignee_id ||
      row.assignee_ref !== base.assignee_ref ||
      row.base_assignee_id !== base.assignee_id ||
      row.base_assignee_ref !== base.assignee_ref
    ) {
      const nowS = new Date().toISOString();
      db.prepare(
        `UPDATE family_task_chore_occurrences
            SET base_assignee_id = ?, base_assignee_ref = ?, assignee_id = ?, assignee_ref = ?, week_start = ?, updated_at = ?
          WHERE chore_id = ? AND occurrence_date = ?`,
      ).run(base.assignee_id, base.assignee_ref, base.assignee_id, base.assignee_ref, base.week_start, nowS, chore.id, key);
      row = loadOccurrenceRow(db, chore.id, key);
    }
  }
  if (row && row.source === 'swap') {
    return {
      chore,
      date,
      week_start: row.week_start,
      assignee_id: row.assignee_id,
      assignee_name: memberName(db, row.assignee_id),
      assignee_ref: row.assignee_ref,
      source: 'swap',
      version: row.version,
      base_assignee_id: row.base_assignee_id ?? base?.assignee_id ?? null,
      base_assignee_ref: row.base_assignee_ref ?? base?.assignee_ref ?? null,
      materialized: true,
    };
  }
  if (base) {
    return {
      chore,
      date,
      week_start: base.week_start,
      assignee_id: base.assignee_id,
      assignee_name: base.assignee_name,
      assignee_ref: base.assignee_ref,
      source: 'rotation',
      version: row?.version ?? 1,
      base_assignee_id: row?.base_assignee_id ?? base.assignee_id,
      base_assignee_ref: row?.base_assignee_ref ?? base.assignee_ref,
      materialized: Boolean(row),
    };
  }
  if (row) {
    return {
      chore,
      date,
      week_start: row.week_start,
      assignee_id: row.assignee_id,
      assignee_name: memberName(db, row.assignee_id),
      assignee_ref: row.assignee_ref,
      source: row.source,
      version: row.version,
      base_assignee_id: row.base_assignee_id,
      base_assignee_ref: row.base_assignee_ref,
      materialized: true,
    };
  }
  return null;
}

/** 为当次轮值建立/刷新覆盖行（发起换班前调用）。返回物化后的行。 */
function ensureOccurrenceRow(db: FamilyTasksDb, chore: ChoreRow, date: string, now: Date): OccurrenceRow {
  const effective = resolveEffectiveOccurrence(db, chore, date);
  if (!effective) throw new HttpError(404, 'occurrence_not_found', '该日期没有家务轮值安排');
  if (!effective.assignee_id) throw new HttpError(409, 'assignee_unresolved', '当次轮值人无法对应到家庭成员，不能发起换班');
  const key = effective.week_start;
  const existing = loadOccurrenceRow(db, chore.id, key);
  if (existing) return existing;
  const nowS = now.toISOString();
  db.prepare(
    `INSERT INTO family_task_chore_occurrences
       (chore_id, occurrence_date, week_start, base_assignee_id, base_assignee_ref, assignee_id, assignee_ref, source, swap_id, version, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'rotation', NULL, 1, ?, ?)`,
  ).run(
    chore.id,
    key,
    effective.week_start,
    effective.base_assignee_id ?? effective.assignee_id,
    effective.base_assignee_ref ?? effective.assignee_ref,
    effective.assignee_id,
    effective.assignee_ref,
    nowS,
    nowS,
  );
  return loadOccurrenceRow(db, chore.id, key)!;
}

export type ChoreOccurrenceView = {
  chore_id: string;
  title: string;
  date: string;
  week_start: string;
  assignee_id: string | null;
  assignee_name: string | null;
  assignee_ref: string;
  source: 'rotation' | 'swap';
  version: number;
  swapped: boolean;
  /** 仅当次轮值人本人可见：flag + 时间段；其他家庭成员响应中完全省略本字段 */
  conflict?: { conflict: boolean; date: string; shifts: ConflictShift[] };
  pending_swap: ChoreSwapView | null;
};

function buildOccurrenceView(
  db: FamilyTasksDb,
  chore: ChoreRow,
  date: string,
  actor: FamilyTaskActor,
  now: Date,
): ChoreOccurrenceView | null {
  const effective = resolveEffectiveOccurrence(db, chore, date);
  if (!effective) return null;
  const pending = db
    .prepare(
      `SELECT * FROM family_task_chore_swaps
        WHERE chore_id = ? AND occurrence_date = ? AND status = 'proposed'
        ORDER BY created_at DESC, id DESC LIMIT 1`,
    )
    .get(chore.id, effective.week_start) as SwapRow | undefined;
  const view: ChoreOccurrenceView = {
    chore_id: chore.id,
    title: chore.title,
    date,
    week_start: effective.week_start,
    assignee_id: effective.assignee_id,
    assignee_name: effective.assignee_name,
    assignee_ref: effective.assignee_ref,
    source: effective.source,
    version: effective.version,
    swapped: effective.source === 'swap',
    pending_swap: pending ? buildSwapView(db, pending) : null,
  };
  // 只有当次轮值人（排班数据的所有者）能看到冲突标记与时段
  if (effective.assignee_id !== null && effective.assignee_id === actor.id) {
    const shifts = computeChoreConflictShifts(db, actor.id, date);
    view.conflict = { conflict: shifts.length > 0, date, shifts };
  }
  void now;
  return view;
}

// ---------------------------------------------------------------------------
// 换班（只影响当次 occurrence）
// ---------------------------------------------------------------------------

type SwapStatus = 'proposed' | 'accepted' | 'declined' | 'withdrawn' | 'expired';
export type RespondSwapAction = 'accept' | 'decline' | 'withdraw';

type SwapRow = {
  id: string;
  chore_id: string;
  occurrence_date: string;
  week_start: string;
  proposer_id: string;
  from_assignee_id: string;
  target_id: string;
  status: SwapStatus;
  version: number;
  occurrence_version: number;
  expires_at: string | null;
  responded_at: string | null;
  created_at: string;
  updated_at: string;
};

function loadSwap(db: FamilyTasksDb, swapId: string): SwapRow | undefined {
  return db.prepare('SELECT * FROM family_task_chore_swaps WHERE id = ?').get(swapId) as SwapRow | undefined;
}

export type ChoreSwapView = {
  id: string;
  chore_id: string;
  chore_title: string | null;
  occurrence_date: string;
  week_start: string;
  proposer_id: string;
  proposer_name: string | null;
  from_assignee_id: string;
  from_assignee_name: string | null;
  target_id: string;
  target_name: string | null;
  status: SwapStatus;
  version: number;
  occurrence_version: number;
  expires_at: string | null;
  responded_at: string | null;
  created_at: string;
  updated_at: string;
};

function buildSwapView(db: FamilyTasksDb, row: SwapRow): ChoreSwapView {
  const chore = db.prepare('SELECT title FROM chores WHERE id = ?').get(row.chore_id) as { title: string } | undefined;
  return {
    id: row.id,
    chore_id: row.chore_id,
    chore_title: chore?.title ?? null,
    occurrence_date: row.occurrence_date,
    week_start: row.week_start,
    proposer_id: row.proposer_id,
    proposer_name: memberName(db, row.proposer_id),
    from_assignee_id: row.from_assignee_id,
    from_assignee_name: memberName(db, row.from_assignee_id),
    target_id: row.target_id,
    target_name: memberName(db, row.target_id),
    status: row.status,
    version: row.version,
    occurrence_version: row.occurrence_version,
    expires_at: row.expires_at,
    responded_at: row.responded_at,
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

/** 懒过期：把已超过 expires_at 的 proposed 换班标记为 expired，并取消其 pending 提醒。 */
export function expireStaleSwaps(db: FamilyTasksDb, now: Date = new Date()): number {
  const nowS = now.toISOString();
  const run = db.transaction((): number => {
    const stale = db
      .prepare(`SELECT id FROM family_task_chore_swaps WHERE status = 'proposed' AND expires_at IS NOT NULL AND expires_at <= ?`)
      .all(nowS) as { id: string }[];
    let changed = 0;
    const upd = db.prepare(
      `UPDATE family_task_chore_swaps SET status = 'expired', version = version + 1, updated_at = ? WHERE id = ? AND status = 'proposed'`,
    );
    for (const s of stale) {
      const res = upd.run(nowS, s.id);
      if (res.changes > 0) {
        changed += 1;
        cancelReminders(db, 'chore_swap', s.id, now);
      }
    }
    return changed;
  });
  return run();
}

/**
 * 列出范围内的家务当次轮值（家庭共享视图）。
 * 只有请求者是当次轮值人时，对应 occurrence 才带 conflict 字段。
 */
export function listChoreOccurrences(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  opts: { from?: string; to?: string; chore_id?: string } = {},
  now: Date = new Date(),
): { from: string; to: string; occurrences: ChoreOccurrenceView[] } {
  const from = opts.from ?? shanghaiYmd(now);
  const to = opts.to ?? addDaysYmd(from, 13);
  if (!isYmd(from) || !isYmd(to)) throw new HttpError(400, 'invalid_body', 'from / to 必须为 YYYY-MM-DD 格式的合法日期');
  const span = diffDays(to, from) + 1;
  if (span < 1) throw new HttpError(400, 'invalid_body', 'to 不能早于 from');
  if (span > 62) throw new HttpError(400, 'invalid_body', '查询范围不能超过 62 天');
  expireStaleSwaps(db, now);

  let chores: ChoreRow[];
  if (opts.chore_id) {
    const chore = loadChore(db, opts.chore_id);
    if (!chore) throw new HttpError(404, 'chore_not_found', '家务不存在或已删除');
    chores = [chore];
  } else {
    chores = db.prepare('SELECT * FROM chores WHERE deleted_at IS NULL ORDER BY created_at ASC, id ASC').all() as ChoreRow[];
  }
  const dates = listYmdRange(from, addDaysYmd(to, 1));
  const occurrences: ChoreOccurrenceView[] = [];
  for (const date of dates) {
    for (const chore of chores) {
      const view = buildOccurrenceView(db, chore, date, actor, now);
      if (view) occurrences.push(view);
    }
  }
  occurrences.sort((a, b) => (a.date === b.date ? a.chore_id.localeCompare(b.chore_id) : a.date.localeCompare(b.date)));
  return { from, to, occurrences };
}

/**
 * 仅当次轮值人本人可查询某天该家务的排班冲突：只返回 flag + 时间段。
 */
export function getChoreConflict(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  choreId: string,
  date: string,
): { chore_id: string; date: string; conflict: boolean; shifts: ConflictShift[] } {
  if (!isYmd(date)) throw new HttpError(400, 'invalid_body', 'date 必须为 YYYY-MM-DD 格式的合法日期');
  const chore = loadChore(db, choreId);
  if (!chore) throw new HttpError(404, 'chore_not_found', '家务不存在或已删除');
  const effective = resolveEffectiveOccurrence(db, chore, date);
  if (!effective) throw new HttpError(404, 'occurrence_not_found', '该日期没有家务轮值安排');
  if (effective.assignee_id !== actor.id) {
    throw new HttpError(403, 'forbidden', '只有当次轮值人本人可查看排班冲突');
  }
  const shifts = computeChoreConflictShifts(db, actor.id, date);
  return { chore_id: choreId, date, conflict: shifts.length > 0, shifts };
}

export type ProposeChoreSwapInput = {
  date: string;
  target_id: string;
  expected_version: number;
  expires_at?: string | null;
};

/**
 * 发起换班：只有当次轮值人可发起，目标必须是其他有效家庭成员；
 * 同一 occurrence 同时只能有一个 proposed 换班；expected_version 必须等于当次 occurrence 版本。
 */
export function proposeChoreSwap(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  choreId: string,
  input: ProposeChoreSwapInput,
  now: Date = new Date(),
): { swap: ChoreSwapView; occurrence: ChoreOccurrenceView } {
  if (!isYmd(input.date)) throw new HttpError(400, 'invalid_body', 'date 必须为 YYYY-MM-DD 格式的合法日期');
  if (!Number.isInteger(input.expected_version) || input.expected_version < 1) {
    throw new HttpError(400, 'invalid_body', 'expected_version 必须为正整数');
  }
  expireStaleSwaps(db, now);
  const nowS = now.toISOString();

  const tx = db.transaction((): string => {
    const chore = loadChore(db, choreId);
    if (!chore) throw new HttpError(404, 'chore_not_found', '家务不存在或已删除');
    const effective = resolveEffectiveOccurrence(db, chore, input.date);
    if (!effective) throw new HttpError(404, 'occurrence_not_found', '该日期没有家务轮值安排');
    if (!effective.assignee_id) {
      throw new HttpError(409, 'assignee_unresolved', '当次轮值人无法对应到家庭成员，不能发起换班');
    }
    if (effective.assignee_id !== actor.id) {
      throw new HttpError(403, 'forbidden', '只有当次轮值人可发起换班');
    }
    const target = activeMember(db, input.target_id);
    if (!target) throw new HttpError(400, 'invalid_body', 'target_id 不是有效的家庭成员');
    if (target.id === effective.assignee_id) {
      throw new HttpError(400, 'invalid_body', '换班目标不能是当次轮值人本人');
    }
    if (input.expected_version !== effective.version) {
      throw new HttpError(409, 'version_conflict', '轮值版本已变化，请刷新后重试', {
        current_version: effective.version,
        occurrence: buildOccurrenceView(db, chore, input.date, actor, now),
      });
    }
    const occKey = effective.week_start;
    const pending = db
      .prepare(`SELECT * FROM family_task_chore_swaps WHERE chore_id = ? AND occurrence_date = ? AND status = 'proposed' LIMIT 1`)
      .get(choreId, occKey) as SwapRow | undefined;
    if (pending) {
      throw new HttpError(409, 'swap_pending', '当次家务已有待处理的换班请求', { swap: buildSwapView(db, pending) });
    }

    let expiresAt: string;
    if (input.expires_at !== undefined && input.expires_at !== null && String(input.expires_at).trim() !== '') {
      const ms = Date.parse(String(input.expires_at));
      if (Number.isNaN(ms)) throw new HttpError(400, 'invalid_body', 'expires_at 不是合法时间');
      if (ms <= now.getTime()) throw new HttpError(400, 'invalid_body', 'expires_at 必须晚于当前时间');
      expiresAt = new Date(ms).toISOString();
    } else {
      expiresAt = new Date(now.getTime() + DEFAULT_SWAP_TTL_MS).toISOString();
    }

    ensureOccurrenceRow(db, chore, input.date, now);
    const swapId = randomUUID();
    db.prepare(
      `INSERT INTO family_task_chore_swaps
         (id, chore_id, occurrence_date, week_start, proposer_id, from_assignee_id, target_id, status, version, occurrence_version, expires_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, 'proposed', 1, ?, ?, ?, ?)`,
    ).run(
      swapId,
      choreId,
      occKey,
      occKey,
      actor.id,
      effective.assignee_id,
      target.id,
      effective.version,
      expiresAt,
      nowS,
      nowS,
    );
    createReminder(
      db,
      {
        object_type: 'chore_swap',
        object_id: swapId,
        stage: 'swap_requested',
        recipient_id: target.id,
        title: `换班请求：${chore.title}（${input.date}）`,
        due_at: expiresAt,
      },
      now,
    );
    return swapId;
  });

  const swapId = tx();
  const swap = loadSwap(db, swapId)!;
  const chore = loadChore(db, choreId)!;
  return {
    swap: buildSwapView(db, swap),
    occurrence: buildOccurrenceView(db, chore, swap.occurrence_date, actor, now)!,
  };
}

/**
 * 目标成员 accept / decline，发起人 withdraw。
 *  - accept 仅改当次 occurrence 的 assignee（source='swap'），不碰 rotation_json；
 *  - decline / withdraw / 超时 不改 occurrence（原轮值人保持）；
 *  - 所有写操作使用 version 条件更新，只有一个 accept 能成功。
 */
export function respondChoreSwap(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  swapId: string,
  action: RespondSwapAction,
  expectedVersion: number,
  now: Date = new Date(),
): { swap: ChoreSwapView; occurrence: ChoreOccurrenceView | null } {
  if (!Number.isInteger(expectedVersion) || expectedVersion < 1) {
    throw new HttpError(400, 'invalid_body', 'expected_version 必须为正整数');
  }
  const nowS = now.toISOString();

  // 返回 true 表示「本次调用刚把请求标记为超时」：需先提交 expired 状态，再在事务外抛出 409。
  const tx = db.transaction((): boolean => {
    const swap = loadSwap(db, swapId);
    if (!swap) throw new HttpError(404, 'swap_not_found', '换班请求不存在');
    if (action === 'accept' || action === 'decline') {
      if (swap.target_id !== actor.id) {
        throw new HttpError(403, 'forbidden', '只有被邀请的家庭成员可以接受或拒绝换班');
      }
    } else if (swap.proposer_id !== actor.id) {
      throw new HttpError(403, 'forbidden', '只有换班发起人可以撤回请求');
    }
    if (expectedVersion !== swap.version) {
      throw new HttpError(409, 'version_conflict', '换班请求版本已变化，请刷新后重试', {
        current_version: swap.version,
        swap: buildSwapView(db, swap),
      });
    }
    if (swap.status !== 'proposed') {
      throw new HttpError(409, 'invalid_transition', '换班请求已结束', { swap: buildSwapView(db, swap) });
    }
    if (swap.expires_at !== null && swap.expires_at <= nowS) {
      const expired = db
        .prepare(
          `UPDATE family_task_chore_swaps SET status = 'expired', version = version + 1, updated_at = ? WHERE id = ? AND version = ? AND status = 'proposed'`,
        )
        .run(nowS, swap.id, swap.version);
      if (expired.changes === 1) {
        cancelReminders(db, 'chore_swap', swap.id, now);
        return true;
      }
      throw new HttpError(409, 'version_conflict', '换班请求版本已变化，请刷新后重试');
    }

    if (action === 'accept') {
      const chore = loadChore(db, swap.chore_id);
      if (!chore) throw new HttpError(404, 'chore_not_found', '家务不存在或已删除');
      const occ = resolveEffectiveOccurrence(db, chore, swap.occurrence_date);
      if (
        !occ ||
        occ.assignee_id !== swap.from_assignee_id ||
        occ.version !== swap.occurrence_version
      ) {
        throw new HttpError(409, 'version_conflict', '当次轮值已变化，请重新发起换班');
      }
      const occRes = db
        .prepare(
          `UPDATE family_task_chore_occurrences
              SET assignee_id = ?, assignee_ref = ?, source = 'swap', swap_id = ?, version = version + 1, updated_at = ?
            WHERE chore_id = ? AND occurrence_date = ? AND version = ? AND assignee_id IS ?`,
        )
        .run(
          swap.target_id,
          `id:${swap.target_id}`,
          swap.id,
          nowS,
          swap.chore_id,
          swap.occurrence_date,
          swap.occurrence_version,
          swap.from_assignee_id,
        );
      if (occRes.changes !== 1) {
        throw new HttpError(409, 'version_conflict', '当次轮值已变化，请重新发起换班');
      }
      const swapRes = db
        .prepare(
          `UPDATE family_task_chore_swaps SET status = 'accepted', version = version + 1, responded_at = ?, updated_at = ?
            WHERE id = ? AND version = ? AND status = 'proposed'`,
        )
        .run(nowS, nowS, swap.id, expectedVersion);
      if (swapRes.changes !== 1) throw new HttpError(409, 'version_conflict', '换班请求版本已变化，请刷新后重试');
      completeReminder(db, { object_type: 'chore_swap', object_id: swap.id, actor_id: actor.id }, now);
    } else if (action === 'decline') {
      const res = db
        .prepare(
          `UPDATE family_task_chore_swaps SET status = 'declined', version = version + 1, responded_at = ?, updated_at = ?
            WHERE id = ? AND version = ? AND status = 'proposed'`,
        )
        .run(nowS, nowS, swap.id, expectedVersion);
      if (res.changes !== 1) throw new HttpError(409, 'version_conflict', '换班请求版本已变化，请刷新后重试');
      cancelReminders(db, 'chore_swap', swap.id, now);
    } else {
      const res = db
        .prepare(
          `UPDATE family_task_chore_swaps SET status = 'withdrawn', version = version + 1, responded_at = ?, updated_at = ?
            WHERE id = ? AND version = ? AND status = 'proposed'`,
        )
        .run(nowS, nowS, swap.id, expectedVersion);
      if (res.changes !== 1) throw new HttpError(409, 'version_conflict', '换班请求版本已变化，请刷新后重试');
      cancelReminders(db, 'chore_swap', swap.id, now);
    }
    return false;
  });

  const expiredNow = tx();
  if (expiredNow) {
    // 过期标记已提交：原轮值人保持不变，只取消 pending 提醒。
    const fresh = loadSwap(db, swapId)!;
    const chore = loadChore(db, fresh.chore_id);
    throw new HttpError(409, 'swap_expired', '换班请求已超时，原轮值人保持不变', {
      swap: buildSwapView(db, fresh),
      occurrence: chore ? buildOccurrenceView(db, chore, fresh.occurrence_date, actor, now) : null,
    });
  }

  const swap = loadSwap(db, swapId)!;
  const chore = loadChore(db, swap.chore_id);
  return {
    swap: buildSwapView(db, swap),
    occurrence: chore ? buildOccurrenceView(db, chore, swap.occurrence_date, actor, now) : null,
  };
}

/** 列出换班请求（家庭可见；可按 status / chore_id / date 过滤）。 */
export function listChoreSwaps(
  db: FamilyTasksDb,
  filters: { status?: SwapStatus; chore_id?: string; date?: string } = {},
  now: Date = new Date(),
): ChoreSwapView[] {
  expireStaleSwaps(db, now);
  const where: string[] = ['1 = 1'];
  const params: string[] = [];
  if (filters.status) {
    where.push('status = ?');
    params.push(filters.status);
  }
  if (filters.chore_id) {
    where.push('chore_id = ?');
    params.push(filters.chore_id);
  }
  if (filters.date) {
    where.push('occurrence_date = ?');
    params.push(filters.date);
  }
  const rows = db
    .prepare(`SELECT * FROM family_task_chore_swaps WHERE ${where.join(' AND ')} ORDER BY created_at DESC, id DESC LIMIT 500`)
    .all(...params) as SwapRow[];
  return rows.map((r) => buildSwapView(db, r));
}

// ---------------------------------------------------------------------------
// 车辆共享跑腿
// ---------------------------------------------------------------------------

/**
 * 车辆上可共享的日期字段（只允许这些列名进入动态 SQL）。
 * note 语义：该车辆条目的来源备注统一取 vehicles.notes；只有显式选择才会写入任务快照。
 */
const VEHICLE_FIELD_DEFS = [
  { column: 'maintenance_next_date', label: '保养' },
  { column: 'inspection_expiry', label: '年检' },
  { column: 'insurance_expiry', label: '保险' },
  { column: 'etc_expiry', label: 'ETC' },
] as const;
type VehicleDateField = (typeof VEHICLE_FIELD_DEFS)[number]['column'];

function vehicleFieldDef(ref: string): (typeof VEHICLE_FIELD_DEFS)[number] | undefined {
  return VEHICLE_FIELD_DEFS.find((f) => f.column === ref);
}

type VehicleRow = {
  id: string;
  owner_id: string;
  name: string;
  plate_no: string | null;
  insurance_expiry: string | null;
  inspection_expiry: string | null;
  etc_expiry: string | null;
  maintenance_next_date: string | null;
  notes: string | null;
  [key: string]: unknown;
};

type MaintenancePlanRow = {
  id: string;
  asset_id: string;
  owner_id: string;
  title: string;
  schedule_type: string;
  interval_days: number;
  next_due_date: string | null;
  last_done_at: string | null;
  notes: string | null;
};

function loadOwnedVehicle(db: FamilyTasksDb, ownerId: string, vehicleId: string): VehicleRow | undefined {
  const row = db.prepare('SELECT * FROM vehicles WHERE id = ? AND deleted_at IS NULL').get(vehicleId) as VehicleRow | undefined;
  if (!row || row.owner_id !== ownerId) return undefined;
  return row;
}

function latestPlanLog(db: FamilyTasksDb, planId: string): { done_at: string } | undefined {
  return db
    .prepare('SELECT done_at FROM asset_maintenance_logs WHERE plan_id = ? ORDER BY done_at DESC, created_at DESC, id DESC LIMIT 1')
    .get(planId) as { done_at: string } | undefined;
}

/** 计划的下一次维护日期：优先 next_due_date，缺失时用最近一次维护记录 done_at + interval_days 推算。 */
function planDueDate(db: FamilyTasksDb, plan: MaintenancePlanRow): { due: string | null; lastDoneAt: string | null } {
  const latest = latestPlanLog(db, plan.id);
  const lastDoneAt = latest?.done_at ?? plan.last_done_at ?? null;
  const stored = isYmd(plan.next_due_date) ? plan.next_due_date : null;
  if (stored) return { due: stored, lastDoneAt };
  const doneYmd = typeof latest?.done_at === 'string' ? latest.done_at.slice(0, 10) : null;
  const interval = Number(plan.interval_days);
  if (doneYmd && isYmd(doneYmd) && Number.isFinite(interval) && interval > 0) {
    return { due: addDaysYmd(doneYmd, Math.round(interval)), lastDoneAt };
  }
  return { due: null, lastDoneAt };
}

export type VehicleErrandSourceItem = {
  source_type: 'vehicle_field' | 'maintenance_plan';
  source_ref: string;
  /** 建议的任务名（来源条目名称） */
  name: string;
  due_date: string;
  /** 来源备注（仅车主本人查看候选时返回；默认不会写入共享任务） */
  note: string | null;
  last_done_at: string | null;
};

/**
 * 车主本人查看可共享的维护条目（车辆日期字段 + 车辆名下的 asset_maintenance_plans）。
 * 非车主（包括管理员）一律 404，不泄露车辆是否存在。
 */
export function listVehicleErrandItems(
  db: FamilyTasksDb,
  actorId: string,
  vehicleId: string,
): { vehicle: { id: string; name: string }; items: VehicleErrandSourceItem[] } {
  const vehicle = loadOwnedVehicle(db, actorId, vehicleId);
  if (!vehicle) throw new HttpError(404, 'vehicle_not_found', '车辆不存在或无权访问');
  const items: VehicleErrandSourceItem[] = [];
  for (const def of VEHICLE_FIELD_DEFS) {
    const value = vehicle[def.column];
    if (isYmd(value)) {
      items.push({
        source_type: 'vehicle_field',
        source_ref: def.column,
        name: def.label,
        due_date: value,
        note: vehicle.notes ?? null,
        last_done_at: null,
      });
    }
  }
  const plans = db
    .prepare(
      `SELECT * FROM asset_maintenance_plans
        WHERE asset_id = ? AND owner_id = ? AND deleted_at IS NULL
        ORDER BY (next_due_date IS NULL), next_due_date ASC, created_at ASC, id ASC`,
    )
    .all(vehicle.id, actorId) as MaintenancePlanRow[];
  for (const plan of plans) {
    const { due, lastDoneAt } = planDueDate(db, plan);
    if (!due) continue;
    items.push({
      source_type: 'maintenance_plan',
      source_ref: plan.id,
      name: plan.title,
      due_date: due,
      note: plan.notes ?? null,
      last_done_at: lastDoneAt,
    });
  }
  items.sort((a, b) => (a.due_date === b.due_date ? a.name.localeCompare(b.name) : a.due_date.localeCompare(b.due_date)));
  return { vehicle: { id: vehicle.id, name: vehicle.name }, items };
}

export type VehicleErrandStatus = 'open' | 'accepted' | 'completed' | 'cancelled';

type VehicleErrandRow = {
  id: string;
  owner_id: string;
  assignee_id: string | null;
  title: string;
  due_date: string;
  original_due_date: string;
  note: string | null;
  source_vehicle_id: string;
  source_type: 'vehicle_field' | 'maintenance_plan';
  source_ref: string;
  status: VehicleErrandStatus;
  version: number;
  next_due_date: string | null;
  linked_transaction_id: string | null;
  accepted_at: string | null;
  completed_by: string | null;
  completed_at: string | null;
  cancelled_by: string | null;
  cancelled_at: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

function loadErrand(db: FamilyTasksDb, id: string): VehicleErrandRow | undefined {
  return db.prepare('SELECT * FROM family_task_vehicle_errands WHERE id = ? AND deleted_at IS NULL').get(id) as
    | VehicleErrandRow
    | undefined;
}

export type VehicleErrandView = {
  id: string;
  kind: 'vehicle_errand';
  title: string;
  due_date: string;
  /** 来源条目原始到期日快照；取消预约也不会改变 */
  original_due_date: string;
  note: string | null;
  owner_id: string;
  assignee_id: string | null;
  /** 仅 status='open' 且未指定接手人时为 true（家庭开放池） */
  is_open_pool: boolean;
  status: VehicleErrandStatus;
  version: number;
  next_due_date: string | null;
  has_linked_expense: boolean;
  /** 仅车主本人响应中带出关联支出 id，其他家庭成员只看到 has_linked_expense */
  linked_transaction_id?: string | null;
  accepted_at: string | null;
  completed_by: string | null;
  completed_at: string | null;
  cancelled_by: string | null;
  cancelled_at: string | null;
  created_at: string;
  updated_at: string;
};

/**
 * 家庭安全视图：不包含 source_vehicle_id / source_ref / 车牌 / 车辆原始备注；
 * 关联支出 id 只返回给任务车主。
 */
function vehicleErrandView(row: VehicleErrandRow, viewerId: string): VehicleErrandView {
  const view: VehicleErrandView = {
    id: row.id,
    kind: 'vehicle_errand',
    title: row.title,
    due_date: row.due_date,
    original_due_date: row.original_due_date,
    note: row.note,
    owner_id: row.owner_id,
    assignee_id: row.assignee_id,
    is_open_pool: row.status === 'open' && row.assignee_id === null,
    status: row.status,
    version: row.version,
    next_due_date: row.next_due_date,
    has_linked_expense: row.linked_transaction_id !== null,
    accepted_at: row.accepted_at,
    completed_by: row.completed_by,
    completed_at: row.completed_at,
    cancelled_by: row.cancelled_by,
    cancelled_at: row.cancelled_at,
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
  if (viewerId === row.owner_id) view.linked_transaction_id = row.linked_transaction_id;
  return view;
}

export type CreateVehicleErrandInput = {
  vehicle_id: string;
  source_type: 'vehicle_field' | 'maintenance_plan';
  source_ref: string;
  /** 任务名；缺省使用来源条目名称（车辆日期字段用“保养/年检/…”；计划用计划标题） */
  name?: string;
  /** 可选；若提供必须等于来源条目的到期日（任务日期不可任意改写） */
  due_date?: string;
  /** 显式选择要共享的备注文本（唯一会被写入任务快照的备注来源） */
  shared_note?: string | null;
  /** 显式为 true 时，才把该条目的来源备注复制进任务快照 */
  share_source_note?: boolean;
  /** 指定家庭成员；缺省 / null → 家庭开放池 */
  assignee_id?: string | null;
};

/**
 * 车主创建车辆共享跑腿：
 *  - 车辆必须属于当前成员（非车主 404）；
 *  - 只选一个来源条目（车辆日期字段或维护计划），日期取自来源；
 *  - 任务快照只写 title / due_date / note（note 仅来自 shared_note 或显式 share_source_note=true）；
 *  - 不复制车牌、车辆全部备注或其他计划备注；
 *  - assignee_id 为空 → 开放池，家庭成员可认领。
 */
export function createVehicleErrand(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  input: CreateVehicleErrandInput,
  now: Date = new Date(),
): VehicleErrandView {
  const nowS = now.toISOString();
  const tx = db.transaction((): string => {
    const vehicle = loadOwnedVehicle(db, actor.id, input.vehicle_id);
    if (!vehicle) throw new HttpError(404, 'vehicle_not_found', '车辆不存在或无权操作');

    let sourceName: string;
    let sourceDue: string | null;
    let sourceNote: string | null;
    if (input.source_type === 'vehicle_field') {
      const def = vehicleFieldDef(input.source_ref);
      if (!def) throw new HttpError(400, 'invalid_body', 'source_ref 不是支持的车辆日期项');
      sourceName = def.label;
      const raw = vehicle[def.column];
      sourceDue = isYmd(raw) ? raw : null;
      sourceNote = vehicle.notes ?? null;
    } else {
      const plan = db
        .prepare('SELECT * FROM asset_maintenance_plans WHERE id = ? AND deleted_at IS NULL')
        .get(input.source_ref) as MaintenancePlanRow | undefined;
      if (!plan || plan.owner_id !== actor.id || plan.asset_id !== vehicle.id) {
        throw new HttpError(404, 'maintenance_plan_not_found', '维护计划不存在或不属于该车辆');
      }
      sourceName = plan.title;
      sourceDue = planDueDate(db, plan).due;
      sourceNote = plan.notes ?? null;
    }
    if (!sourceDue) {
      throw new HttpError(409, 'source_date_missing', '该维护条目尚无有效日期，请先在车辆/维护计划中补充日期');
    }
    if (input.due_date !== undefined && input.due_date !== sourceDue) {
      throw new HttpError(400, 'invalid_body', 'due_date 必须与来源条目的维护日期一致');
    }

    const title = (input.name ?? sourceName).trim();
    if (title.length === 0 || title.length > 120) {
      throw new HttpError(400, 'invalid_body', 'name 长度必须为 1-120 个字符');
    }

    let assigneeId: string | null = null;
    if (input.assignee_id !== undefined && input.assignee_id !== null && input.assignee_id.trim() !== '') {
      const assignee = activeMember(db, input.assignee_id.trim());
      if (!assignee) throw new HttpError(400, 'invalid_body', 'assignee_id 不是有效的家庭成员');
      if (assignee.id === actor.id) {
        throw new HttpError(400, 'invalid_body', '不能把车辆任务分配给自己；如需自己处理请留空作为开放池');
      }
      assigneeId = assignee.id;
    }

    // 备注：唯一允许进入任务快照的路径
    let note: string | null = null;
    const explicitNote = input.shared_note === undefined || input.shared_note === null ? '' : input.shared_note.trim();
    if (explicitNote !== '') {
      note = explicitNote;
    } else if (input.share_source_note === true && typeof sourceNote === 'string' && sourceNote.trim() !== '') {
      note = sourceNote.trim();
    }
    if (note !== null && note.length > MAX_SHARED_NOTE_LENGTH) {
      throw new HttpError(400, 'invalid_body', `共享备注不能超过 ${MAX_SHARED_NOTE_LENGTH} 个字符`);
    }

    const id = randomUUID();
    db.prepare(
      `INSERT INTO family_task_vehicle_errands
         (id, owner_id, assignee_id, title, due_date, original_due_date, note, source_vehicle_id, source_type, source_ref,
          status, version, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', 1, ?, ?)`,
    ).run(
      id,
      actor.id,
      assigneeId,
      title,
      sourceDue,
      sourceDue,
      note,
      vehicle.id,
      input.source_type,
      input.source_ref,
      nowS,
      nowS,
    );

    createReminder(
      db,
      {
        object_type: 'vehicle_errand',
        object_id: id,
        stage: 'open',
        recipient_id: assigneeId ?? '',
        title: `车辆任务：${title}`,
        due_at: sourceDue,
      },
      now,
    );
    return id;
  });

  const id = tx();
  return vehicleErrandView(loadErrand(db, id)!, actor.id);
}

/** 家庭所有有效成员可查看车辆跑腿列表（含历史状态）；按到期日、创建时间升序。 */
export function listVehicleErrands(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  opts: { status?: VehicleErrandStatus } = {},
): VehicleErrandView[] {
  const rows = opts.status
    ? (db
        .prepare(
          `SELECT * FROM family_task_vehicle_errands WHERE deleted_at IS NULL AND status = ? ORDER BY due_date ASC, created_at ASC, id ASC LIMIT 500`,
        )
        .all(opts.status) as VehicleErrandRow[])
    : (db
        .prepare(
          `SELECT * FROM family_task_vehicle_errands WHERE deleted_at IS NULL ORDER BY due_date ASC, created_at ASC, id ASC LIMIT 500`,
        )
        .all() as VehicleErrandRow[]);
  return rows.map((r) => vehicleErrandView(r, actor.id));
}

export function getVehicleErrand(db: FamilyTasksDb, actor: FamilyTaskActor, id: string): VehicleErrandView {
  const row = loadErrand(db, id);
  if (!row) throw new HttpError(404, 'errand_not_found', '车辆任务不存在');
  return vehicleErrandView(row, actor.id);
}

/**
 * 接受/认领车辆任务：
 *  - 指定成员的任务只有该成员可接受；开放池任意有效家庭成员可接受；
 *  - 只有 open 状态可接受；只能成功一次；version 不符 409。
 */
export function acceptVehicleErrand(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  id: string,
  expectedVersion: number,
  now: Date = new Date(),
): VehicleErrandView {
  const nowS = now.toISOString();
  const tx = db.transaction((): VehicleErrandRow => {
    const row = loadErrand(db, id);
    if (!row) throw new HttpError(404, 'errand_not_found', '车辆任务不存在');
    if (row.status !== 'open') {
      if (expectedVersion !== row.version) {
        throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试', {
          current_version: row.version,
          errand: vehicleErrandView(row, actor.id),
        });
      }
      throw new HttpError(409, 'invalid_transition', '任务已被认领或已结束', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    if (row.assignee_id !== null && row.assignee_id !== actor.id) {
      throw new HttpError(403, 'forbidden', '该车辆任务已指定给其他家庭成员');
    }
    if (expectedVersion !== row.version) {
      throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    const res = db
      .prepare(
        `UPDATE family_task_vehicle_errands
            SET status = 'accepted', assignee_id = ?, accepted_at = ?, version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status = 'open' AND (assignee_id IS NULL OR assignee_id = ?)`,
      )
      .run(actor.id, nowS, nowS, id, expectedVersion, actor.id);
    if (res.changes !== 1) {
      const fresh = loadErrand(db, id);
      if (!fresh) throw new HttpError(404, 'errand_not_found', '车辆任务不存在');
      throw new HttpError(409, fresh.version !== expectedVersion ? 'version_conflict' : 'invalid_transition', '任务状态已变化，请刷新后重试', {
        current_version: fresh.version,
        errand: vehicleErrandView(fresh, actor.id),
      });
    }
    claimReminder(db, { object_type: 'vehicle_errand', object_id: id, stage: 'open', actor_id: actor.id }, now);
    return loadErrand(db, id)!;
  });
  return vehicleErrandView(tx(), actor.id);
}

export type CompleteVehicleErrandInput = {
  expected_version: number;
  /** 可选：关联一条已存在的支出；必须是任务车主本人的 expense */
  transaction_id?: string | null;
  /** 可选：下一次维护日期（YYYY-MM-DD）；提供时同步推进来源车辆字段 / 维护计划日期 */
  next_due_date?: string | null;
};

/**
 * 完成车辆任务（仅当前接手人或车主）：
 *  - 可关联车主本人已存在的 expense（不修改该支出记录）；其他成员或非支出/已删除支出 → 404；
 *  - 可给下一次维护日期：写入任务 next_due_date，并推进来源车辆日期字段 / 维护计划 next_due_date + last_done_at；
 *  - 原到期日（due_date / original_due_date）保持不变，作为本次预约的快照。
 */
export function completeVehicleErrand(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  id: string,
  input: CompleteVehicleErrandInput,
  now: Date = new Date(),
): { errand: VehicleErrandView; source_updated: boolean } {
  const nowS = now.toISOString();
  const txnId = input.transaction_id === undefined || input.transaction_id === null || input.transaction_id.trim() === ''
    ? null
    : input.transaction_id.trim();
  const nextDue = input.next_due_date === undefined || input.next_due_date === null || input.next_due_date === '' ? null : input.next_due_date;
  if (nextDue !== null && !isYmd(nextDue)) throw new HttpError(400, 'invalid_body', 'next_due_date 必须为 YYYY-MM-DD 格式的合法日期');
  if (!Number.isInteger(input.expected_version) || input.expected_version < 1) {
    throw new HttpError(400, 'invalid_body', 'expected_version 必须为正整数');
  }

  const tx = db.transaction((): { id: string; sourceUpdated: boolean } => {
    const row = loadErrand(db, id);
    if (!row) throw new HttpError(404, 'errand_not_found', '车辆任务不存在');
    if (row.owner_id !== actor.id && row.assignee_id !== actor.id) {
      throw new HttpError(403, 'forbidden', '只有车主或当前接手人可以完成该任务');
    }
    if (expectedVersionOf(input) !== row.version) {
      throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    if (row.status !== 'accepted') {
      throw new HttpError(409, 'invalid_transition', '只有已接受的任务可以完成', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    if (txnId !== null) {
      const txn = db
        .prepare('SELECT id, owner_id, type, deleted_at FROM transactions WHERE id = ?')
        .get(txnId) as { id: string; owner_id: string; type: string; deleted_at: string | null } | undefined;
      if (!txn || txn.deleted_at !== null || txn.owner_id !== row.owner_id || txn.type !== 'expense') {
        // 不区分“不存在”和“别人的/类型不符”，避免探测他人账目
        throw new HttpError(404, 'transaction_not_found', '支出不存在或无权关联（仅可关联车主本人的支出）');
      }
    }

    const res = db
      .prepare(
        `UPDATE family_task_vehicle_errands
            SET status = 'completed', completed_by = ?, completed_at = ?, version = version + 1, updated_at = ?,
                linked_transaction_id = COALESCE(?, linked_transaction_id),
                next_due_date = COALESCE(?, next_due_date)
          WHERE id = ? AND version = ? AND status = 'accepted'`,
      )
      .run(actor.id, nowS, nowS, txnId, nextDue, id, row.version);
    if (res.changes !== 1) throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试');

    let sourceUpdated = false;
    if (nextDue !== null) {
      if (row.source_type === 'vehicle_field') {
        const def = vehicleFieldDef(row.source_ref);
        if (def) {
          const src = db
            .prepare(`UPDATE vehicles SET ${def.column} = ?, updated_at = ? WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
            .run(nextDue, nowS, row.source_vehicle_id, row.owner_id);
          sourceUpdated = src.changes > 0;
        }
      } else {
        const src = db
          .prepare(
            `UPDATE asset_maintenance_plans SET next_due_date = ?, last_done_at = ?, updated_at = ?
              WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
          )
          .run(nextDue, nowS, nowS, row.source_ref, row.owner_id);
        sourceUpdated = src.changes > 0;
      }
    }
    completeReminder(db, { object_type: 'vehicle_errand', object_id: id, actor_id: actor.id }, now);
    return { id, sourceUpdated };
  });

  const done = tx();
  return { errand: vehicleErrandView(loadErrand(db, done.id)!, actor.id), source_updated: done.sourceUpdated };
}

function expectedVersionOf(input: CompleteVehicleErrandInput): number {
  return input.expected_version;
}

/**
 * 取消车辆任务（仅车主）：
 *  - 仅 open / accepted 可取消；
 *  - 原到期日 due_date / original_due_date 不变；
 *  - 不修改、不删除 vehicles / asset_maintenance_plans / asset_maintenance_logs 中的任何私有维护记录。
 */
export function cancelVehicleErrand(
  db: FamilyTasksDb,
  actor: FamilyTaskActor,
  id: string,
  expectedVersion: number,
  now: Date = new Date(),
): VehicleErrandView {
  const nowS = now.toISOString();
  const tx = db.transaction((): VehicleErrandRow => {
    const row = loadErrand(db, id);
    if (!row) throw new HttpError(404, 'errand_not_found', '车辆任务不存在');
    if (row.owner_id !== actor.id) throw new HttpError(403, 'forbidden', '只有车主可以取消该车辆任务');
    if (expectedVersion !== row.version) {
      throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    if (row.status !== 'open' && row.status !== 'accepted') {
      throw new HttpError(409, 'invalid_transition', '只有待接受或进行中的任务可以取消', {
        current_version: row.version,
        errand: vehicleErrandView(row, actor.id),
      });
    }
    const res = db
      .prepare(
        `UPDATE family_task_vehicle_errands
            SET status = 'cancelled', cancelled_by = ?, cancelled_at = ?, version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status IN ('open','accepted')`,
      )
      .run(actor.id, nowS, nowS, id, expectedVersion);
    if (res.changes !== 1) throw new HttpError(409, 'version_conflict', '任务版本已变化，请刷新后重试');
    // 只取消该任务的提醒；车辆 / 维护计划 / 原始到期日一律不动
    cancelReminders(db, 'vehicle_errand', id, now);
    return loadErrand(db, id)!;
  });
  return vehicleErrandView(tx(), actor.id);
}

// ---------------------------------------------------------------------------
// 提醒去重助手（无调度器）
// ---------------------------------------------------------------------------

export type ReminderStatus = 'pending' | 'claimed' | 'completed' | 'cancelled';

export type ReminderRow = {
  id: string;
  object_type: string;
  object_id: string;
  stage: string;
  recipient_id: string;
  title: string | null;
  due_at: string | null;
  status: ReminderStatus;
  claimed_by: string | null;
  claimed_at: string | null;
  completed_by: string | null;
  completed_at: string | null;
  cancelled_at: string | null;
  created_at: string;
  updated_at: string;
};

export type CreateReminderInput = {
  object_type: string;
  object_id: string;
  stage: string;
  /** '' / null = 家庭开放池；其他值为成员 id */
  recipient_id?: string | null;
  title?: string | null;
  /** ISO 时间或 YYYY-MM-DD；日期按 Asia/Shanghai 09:00 解释；null = 无固定到期时间 */
  due_at?: string | null;
};

function getReminder(db: FamilyTasksDb, id: string): ReminderRow | undefined {
  return db.prepare('SELECT * FROM family_task_reminders WHERE id = ?').get(id) as ReminderRow | undefined;
}

function normalizeReminderRecipient(value: string | null | undefined): string {
  return value === undefined || value === null ? '' : value.trim();
}

function normalizeDueAt(value: string | null | undefined): string | null {
  if (value === undefined || value === null) return null;
  const s = String(value).trim();
  if (s === '') return null;
  if (isYmd(s)) return new Date(`${s}T09:00:00+08:00`).toISOString();
  const ms = Date.parse(s);
  if (Number.isNaN(ms)) throw new HttpError(400, 'invalid_body', 'due_at 不是合法时间');
  return new Date(ms).toISOString();
}

/**
 * 创建提醒（幂等去重）：同一 object_type + object_id + stage 若已有 pending 记录，直接返回原记录。
 * 去重与 recipient 无关——同一对象同一阶段同时只保留一条 pending。
 */
export function createReminder(
  db: FamilyTasksDb,
  input: CreateReminderInput,
  now: Date = new Date(),
): { reminder: ReminderRow; created: boolean } {
  const objectType = input.object_type.trim();
  const objectId = input.object_id.trim();
  const stage = input.stage.trim();
  if (!objectType || !objectId || !stage) throw new HttpError(400, 'invalid_body', 'object_type / object_id / stage 不能为空');
  const recipient = normalizeReminderRecipient(input.recipient_id);
  const dueAt = normalizeDueAt(input.due_at);

  const existing = db
    .prepare(`SELECT * FROM family_task_reminders WHERE object_type = ? AND object_id = ? AND stage = ? AND status = 'pending' LIMIT 1`)
    .get(objectType, objectId, stage) as ReminderRow | undefined;
  if (existing) return { reminder: existing, created: false };

  const nowS = now.toISOString();
  const id = randomUUID();
  db.prepare(
    `INSERT INTO family_task_reminders
       (id, object_type, object_id, stage, recipient_id, title, due_at, status, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)`,
  ).run(id, objectType, objectId, stage, recipient, input.title ?? null, dueAt, nowS, nowS);
  return { reminder: getReminder(db, id)!, created: true };
}

/**
 * 认领提醒：仅 pending 可认领；recipient_id 为 ''（开放池）或本人时可认领。
 * 认领成功后，同一对象的所有其他 pending 提醒（任意阶段）立即取消。
 * 返回认领后的提醒；无可认领记录（或不是本人的）时返回 null。
 */
export function claimReminder(
  db: FamilyTasksDb,
  input: { object_type: string; object_id: string; stage: string; actor_id: string },
  now: Date = new Date(),
): ReminderRow | null {
  const tx = db.transaction((): ReminderRow | null => {
    const row = db
      .prepare(
        `SELECT * FROM family_task_reminders WHERE object_type = ? AND object_id = ? AND stage = ? AND status = 'pending' LIMIT 1`,
      )
      .get(input.object_type, input.object_id, input.stage) as ReminderRow | undefined;
    if (!row) return null;
    if (row.recipient_id !== '' && row.recipient_id !== input.actor_id) return null;
    const nowS = now.toISOString();
    const res = db
      .prepare(
        `UPDATE family_task_reminders SET status = 'claimed', claimed_by = ?, claimed_at = ?, recipient_id = ?, updated_at = ?
          WHERE id = ? AND status = 'pending'`,
      )
      .run(input.actor_id, nowS, input.actor_id, nowS, row.id);
    if (res.changes !== 1) return null;
    db.prepare(
      `UPDATE family_task_reminders SET status = 'cancelled', cancelled_at = ?, updated_at = ?
        WHERE object_type = ? AND object_id = ? AND status = 'pending'`,
    ).run(nowS, nowS, input.object_type, input.object_id);
    return getReminder(db, row.id)!;
  });
  return tx();
}

/**
 * 完成对象（可指定 stage）：
 *  - 该对象所有 pending 提醒 → cancelled（claim/complete 都会清掉 pending）；
 *  - claimed 的提醒 → completed（指定 stage 时只完成该 stage 的 claimed）。
 */
export function completeReminder(
  db: FamilyTasksDb,
  input: { object_type: string; object_id: string; stage?: string; actor_id?: string },
  now: Date = new Date(),
): { completed: number; cancelled: number } {
  const nowS = now.toISOString();
  const tx = db.transaction((): { completed: number; cancelled: number } => {
    const cancelled = db
      .prepare(
        `UPDATE family_task_reminders SET status = 'cancelled', cancelled_at = ?, updated_at = ?
          WHERE object_type = ? AND object_id = ? AND status = 'pending'`,
      )
      .run(nowS, nowS, input.object_type, input.object_id).changes;
    let completed: number;
    if (input.stage) {
      completed = db
        .prepare(
          `UPDATE family_task_reminders SET status = 'completed', completed_by = COALESCE(?, claimed_by), completed_at = ?, updated_at = ?
            WHERE object_type = ? AND object_id = ? AND stage = ? AND status = 'claimed'`,
        )
        .run(input.actor_id ?? null, nowS, nowS, input.object_type, input.object_id, input.stage).changes;
    } else {
      completed = db
        .prepare(
          `UPDATE family_task_reminders SET status = 'completed', completed_by = COALESCE(?, claimed_by), completed_at = ?, updated_at = ?
            WHERE object_type = ? AND object_id = ? AND status = 'claimed'`,
        )
        .run(input.actor_id ?? null, nowS, nowS, input.object_type, input.object_id).changes;
    }
    return { completed, cancelled };
  });
  return tx();
}

/** 仅取消 pending 提醒（可按 stage 过滤）。 */
export function cancelPendingReminders(
  db: FamilyTasksDb,
  objectType: string,
  objectId: string,
  stage?: string,
  now: Date = new Date(),
): number {
  const nowS = now.toISOString();
  if (stage) {
    return db
      .prepare(
        `UPDATE family_task_reminders SET status = 'cancelled', cancelled_at = ?, updated_at = ?
          WHERE object_type = ? AND object_id = ? AND stage = ? AND status = 'pending'`,
      )
      .run(nowS, nowS, objectType, objectId, stage).changes;
  }
  return db
    .prepare(
      `UPDATE family_task_reminders SET status = 'cancelled', cancelled_at = ?, updated_at = ?
        WHERE object_type = ? AND object_id = ? AND status = 'pending'`,
    )
    .run(nowS, nowS, objectType, objectId).changes;
}

/** 取消对象下所有 pending 与 claimed 提醒（任务撤销 / 换班被拒 / 超时时使用）。 */
export function cancelReminders(
  db: FamilyTasksDb,
  objectType: string,
  objectId: string,
  now: Date = new Date(),
): number {
  const nowS = now.toISOString();
  return db
    .prepare(
      `UPDATE family_task_reminders SET status = 'cancelled', cancelled_at = ?, updated_at = ?
        WHERE object_type = ? AND object_id = ? AND status IN ('pending','claimed')`,
    )
    .run(nowS, nowS, objectType, objectId).changes;
}

/**
 * 列出已到期的 pending 提醒（无调度器；调用方自行轮询）。
 *  - due_at 为 null 视为一直到期；
 *  - opts.recipient_id 给出时，返回该成员自己的 + 开放池（recipient_id=''）的提醒。
 */
export function listDueReminders(
  db: FamilyTasksDb,
  now: Date | string = new Date(),
  opts: { recipient_id?: string; limit?: number } = {},
): ReminderRow[] {
  const ms = typeof now === 'string' ? Date.parse(now) : now.getTime();
  if (Number.isNaN(ms)) throw new HttpError(400, 'invalid_body', 'now 不是合法时间');
  const nowIso = new Date(ms).toISOString();
  const limitRaw = opts.limit ?? 100;
  const limit = Number.isFinite(limitRaw) ? Math.max(1, Math.min(500, Math.trunc(limitRaw))) : 100;
  if (opts.recipient_id !== undefined) {
    return db
      .prepare(
        `SELECT * FROM family_task_reminders
          WHERE status = 'pending' AND (due_at IS NULL OR due_at <= ?) AND recipient_id IN (?, '')
          ORDER BY (due_at IS NULL), due_at ASC, created_at ASC, id ASC LIMIT ?`,
      )
      .all(nowIso, opts.recipient_id, limit) as ReminderRow[];
  }
  return db
    .prepare(
      `SELECT * FROM family_task_reminders
        WHERE status = 'pending' AND (due_at IS NULL OR due_at <= ?)
        ORDER BY (due_at IS NULL), due_at ASC, created_at ASC, id ASC LIMIT ?`,
    )
    .all(nowIso, limit) as ReminderRow[];
}
