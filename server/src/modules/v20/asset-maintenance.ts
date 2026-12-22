/**
 * LifeOS v2.0 · 资产周期维护 + 资产票据/说明书文档（server-v20）
 *
 * 路由（全部由 app.ts 全局 onRequest authenticate 鉴权，`req.member` 为当前成员）：
 *   GET    /api/assets/:assetId/maintenance
 *   POST   /api/assets/:assetId/maintenance-plans
 *   PUT    /api/assets/maintenance-plans/:planId      （语义同 PATCH，支持部分字段）
 *   PATCH  /api/assets/maintenance-plans/:planId
 *   DELETE /api/assets/maintenance-plans/:planId      （软删；撤回该计划尚未关闭的到期交接）
 *   POST   /api/assets/maintenance-plans/:planId/complete
 *   GET    /api/assets/:assetId/documents
 *   POST   /api/assets/:assetId/documents
 *   DELETE /api/assets/documents/:id                  （软删；仅上传者本人可删）
 *
 * 另导出 `runAssetMaintenanceDue(db, now, opts)` 供 cron / integration 调用：
 *   对 next_due_date 在阈值内（默认 ≤7 天或已过期）且未软删的计划做 **幂等** 家庭交接提醒。
 *   去重键：`automation_runs.event_key = asset_maintenance:<planId>:<next_due_date>:<thresholdDays>`。
 *   完成后 next_due_date 变化 → 新 event_key 自然可再次触发；同一到期日重复扫描不重复创建。
 *
 * 资产可见性：
 *   当前真实 schema 的 `assets` 是家庭共享资源（无 visibility/owner_id 列，resources.ts visibility:'shared'），
 *   因此所有成员都可见。本模块读取资产行时按以下规则做防御式判定（与 trips 口径一致）：
 *     - 无 visibility 或 visibility='family' → 所有成员可见；
 *     - visibility='self' → 仅 assets.owner_id === 当前成员可见；
 *   若未来给 assets 增加私有列，本模块自动生效（不可见一律 404，不泄露存在性）。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { getDb, nowIso } from '../../db/index.js';
import { HttpError, validDay } from '../../lib/sync.js';
import { addDaysYmd, shanghaiYmd } from '../../lib/period.js';
import { publishAfterCommit, recordAutomationRun, taskHandoffEvent } from '../../lib/event-bus.js';
import { upsertFtsEntity, removeFtsEntity } from '../../db/fts.js';
import { diffDaysYmd, type Db } from './shared.js';

/* ------------------------------------------------------------------------- */
/* 行类型                                                                      */
/* ------------------------------------------------------------------------- */

type Row = Record<string, unknown>;

export type AssetRow = Row & {
  id: string;
  name?: string | null;
  visibility?: string | null;
  owner_id?: string | null;
  deleted_at?: string | null;
};

export type MaintenancePlanRow = Row & {
  id: string;
  asset_id: string;
  owner_id: string;
  title: string;
  schedule_type: 'fixed_interval' | 'after_completion';
  interval_days: number;
  next_due_date: string | null;
  last_done_at: string | null;
  default_assignee_id: string | null;
  notes: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export type MaintenanceLogRow = Row & {
  id: string;
  plan_id: string;
  asset_id: string;
  done_at: string;
  done_by: string | null;
  cost_cents: number | null;
  note: string | null;
  created_at: string;
  plan_title?: string | null;
};

export type AssetDocumentRow = Row & {
  id: string;
  asset_id: string;
  owner_id: string;
  title: string;
  doc_type: 'invoice' | 'manual' | 'warranty' | 'repair';
  file_url: string | null;
  ocr_summary: string | null;
  visibility: 'family' | 'self';
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

/* ------------------------------------------------------------------------- */
/* 可见性 / 小工具                                                             */
/* ------------------------------------------------------------------------- */

/** 资产是否对成员可见：无 visibility 或 'family' → 全家；'self' → 仅 owner_id 本人。 */
export function isAssetVisibleToMember(memberId: string, asset: Row): boolean {
  const vis = typeof asset['visibility'] === 'string' ? asset['visibility'].trim() : '';
  if (vis === '' || vis === 'family') return true;
  const owner = typeof asset['owner_id'] === 'string' ? asset['owner_id'] : '';
  return owner !== '' && owner === memberId;
}

function loadVisibleAsset(db: Db, memberId: string, assetId: string): AssetRow | null {
  if (!assetId) return null;
  const row = db.prepare('SELECT * FROM assets WHERE id = ? AND deleted_at IS NULL').get(assetId) as AssetRow | undefined;
  if (!row) return null;
  return isAssetVisibleToMember(memberId, row) ? row : null;
}

function requireVisibleAsset(db: Db, memberId: string, assetId: string): AssetRow {
  const asset = loadVisibleAsset(db, memberId, assetId);
  if (!asset) throw new HttpError(404, 'not_found', '资产不存在或无权访问');
  return asset;
}

function memberExists(db: Db, memberId: string): boolean {
  return !!db.prepare('SELECT 1 AS ok FROM members WHERE id = ? AND deleted_at IS NULL').get(memberId);
}

function getPlan(db: Db, planId: string): MaintenancePlanRow | null {
  const row = db
    .prepare('SELECT * FROM asset_maintenance_plans WHERE id = ? AND deleted_at IS NULL')
    .get(planId) as MaintenancePlanRow | undefined;
  return row ?? null;
}

function requireVisiblePlan(db: Db, memberId: string, planId: string): { plan: MaintenancePlanRow; asset: AssetRow } {
  const plan = planId ? getPlan(db, planId) : null;
  if (!plan) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');
  const asset = loadVisibleAsset(db, memberId, plan.asset_id);
  if (!asset) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');
  return { plan, asset };
}

function getLog(db: Db, logId: string): MaintenanceLogRow | null {
  const row = db
    .prepare(
      `SELECT l.*, p.title AS plan_title
         FROM asset_maintenance_logs l LEFT JOIN asset_maintenance_plans p ON p.id = l.plan_id
        WHERE l.id = ?`,
    )
    .get(logId) as MaintenanceLogRow | undefined;
  return row ?? null;
}

function getHandoffRow(db: Db, handoffId: string): Row | null {
  const row = db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(handoffId) as Row | undefined;
  return row ?? null;
}

type JsonResult = { ok: true; data: unknown } | { ok: false; message: string };

function parseWith<T extends z.ZodTypeAny>(schema: T, raw: unknown): JsonResult {
  const input = raw === undefined || raw === null ? {} : raw;
  const res = schema.safeParse(input);
  if (res.success) return { ok: true, data: res.data };
  const issue = res.error.issues[0];
  const path = issue && issue.path.length > 0 ? `${issue.path.join('.')}: ` : '';
  return { ok: false, message: `${path}${issue?.message ?? '格式不正确'}` };
}

/* ------------------------------------------------------------------------- */
/* 校验 Schema                                                                 */
/* ------------------------------------------------------------------------- */

const ymd = z
  .string()
  .trim()
  .refine((v) => validDay(v), { message: '日期必须为 YYYY-MM-DD 格式的合法日期' });

const scheduleTypeSchema = z.enum(['fixed_interval', 'after_completion']);

const planCreateSchema = z.object({
  title: z.string().trim().min(1, '标题不能为空').max(200, '标题最长 200 字'),
  schedule_type: scheduleTypeSchema.optional().default('fixed_interval'),
  interval_days: z
    .number()
    .int('interval_days 必须为整数')
    .min(1, 'interval_days 至少为 1')
    .max(36500, 'interval_days 过大'),
  next_due_date: ymd.nullable().optional(),
  last_done_at: ymd.nullable().optional(),
  default_assignee_id: z.string().trim().min(1).max(128).nullable().optional(),
  notes: z.string().max(2000, '备注最长 2000 字').nullable().optional(),
});

const planUpdateSchema = z.object({
  title: z.string().trim().min(1, '标题不能为空').max(200, '标题最长 200 字').optional(),
  schedule_type: scheduleTypeSchema.optional(),
  interval_days: z
    .number()
    .int('interval_days 必须为整数')
    .min(1, 'interval_days 至少为 1')
    .max(36500, 'interval_days 过大')
    .optional(),
  next_due_date: ymd.nullable().optional(),
  last_done_at: ymd.nullable().optional(),
  default_assignee_id: z.string().trim().min(1).max(128).nullable().optional(),
  notes: z.string().max(2000, '备注最长 2000 字').nullable().optional(),
});

const planCompleteSchema = z.object({
  done_at: ymd.optional(),
  done_by: z.string().trim().min(1).max(128).nullable().optional(),
  cost_cents: z
    .number()
    .int('cost_cents 必须为整数（分）')
    .min(0, 'cost_cents 不能为负')
    .max(1_000_000_000_000, 'cost_cents 过大')
    .nullable()
    .optional(),
  note: z.string().max(2000, '备注最长 2000 字').nullable().optional(),
});

const docCreateSchema = z.object({
  title: z.string().trim().min(1, '标题不能为空').max(200, '标题最长 200 字'),
  doc_type: z.enum(['invoice', 'manual', 'warranty', 'repair']).optional().default('invoice'),
  file_url: z.string().trim().max(2000, 'file_url 最长 2000 字符').nullable().optional(),
  ocr_summary: z.string().max(10000, 'ocr_summary 最长 10000 字').nullable().optional(),
  visibility: z.enum(['family', 'self']).optional().default('family'),
});

/* ------------------------------------------------------------------------- */
/* 到期提醒 / 交接（幂等）                                                      */
/* ------------------------------------------------------------------------- */

export const ASSET_MAINTENANCE_RULE_NAME = 'asset_maintenance_due';
export const ASSET_MAINTENANCE_DEFAULT_THRESHOLD_DAYS = 7;

export type AssetMaintenanceDueOptions = {
  /** 提前提醒阈值（天）；next_due_date - today <= thresholdDays 即触发（含已过期）。默认 7。 */
  thresholdDays?: number;
  /** 业务时区（决定 now 对应的“今天”），默认 Asia/Shanghai。 */
  tz?: string;
};

export type AssetMaintenanceDueReminder = {
  plan_id: string;
  asset_id: string;
  handoff_id: string;
  due_date: string;
  days_until_due: number;
  threshold: number;
  event_key: string;
  owner_id: string;
  assignee_id: string;
};

export type AssetMaintenanceDueResult = {
  date: string;
  threshold_days: number;
  /** 扫描到的未软删且 next_due_date 非空的计划数 */
  checked: number;
  /** 其中落在阈值内（含已过期）的计划数 */
  due: number;
  /** 本次新建的提醒交接数 */
  created: number;
  /** 本次因已存在 event_key / 已存在同到期日交接而跳过的数量 */
  skipped: number;
  /** 处理异常的 plan 数（不阻断其余计划） */
  failed: number;
  reminders: AssetMaintenanceDueReminder[];
};

function todayYmdOf(now: Date | string | undefined, tz: string): string {
  if (now === undefined || now === null) return shanghaiYmd(new Date());
  if (typeof now === 'string') {
    const s = now.trim();
    if (/^\d{4}-\d{2}-\d{2}$/.test(s) && validDay(s)) return s;
    const ms = Date.parse(s);
    if (Number.isFinite(ms)) return ymdInTzSafe(new Date(ms), tz);
    throw new Error('runAssetMaintenanceDue: now 必须为 Date、ISO 时间戳或 YYYY-MM-DD');
  }
  if (now instanceof Date && Number.isFinite(now.getTime())) return ymdInTzSafe(now, tz);
  throw new Error('runAssetMaintenanceDue: now 非法');
}

function ymdInTzSafe(date: Date, tz: string): string {
  if (tz === 'Asia/Shanghai') return shanghaiYmd(date);
  try {
    const parts = new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(date);
    const y = parts.find((p) => p.type === 'year')?.value ?? '';
    const m = parts.find((p) => p.type === 'month')?.value ?? '';
    const d = parts.find((p) => p.type === 'day')?.value ?? '';
    return `${y.padStart(4, '0')}-${m}-${d}`;
  } catch {
    return shanghaiYmd(date);
  }
}

function resolveMemberOrDefault(db: Db, candidate: unknown, fallback: string): string {
  if (typeof candidate === 'string' && candidate.trim() !== '' && memberExists(db, candidate.trim())) return candidate.trim();
  return fallback;
}

/**
 * 对到期（≤ thresholdDays 天或已过期）的资产维护计划幂等创建家庭交接提醒。
 *
 * - 幂等键：`automation_runs.event_key = asset_maintenance:<planId>:<next_due_date>:<thresholdDays>`；
 * - 交接行：`task_handoffs(source_type='asset_maintenance', source_id=planId, status='offered'（真实 schema CHECK 无 'open'）,
 *   owner_id=plan.owner_id, assignee_id=plan.default_assignee_id 若仍为有效成员，否则 plan.owner_id,
 *   due_date=plan.next_due_date)`；
 * - 创建后 `publishAfterCommit(taskHandoffEvent(row,'offered'))`（已有 SSE 事件类型，只发给 owner + assignee）；
 * - 同一到期日重复调用不会重复创建；完成维护后 next_due_date 变化 → 新 event_key，可再次触发；
 * - 不修改计划本身的 last_done_at / next_due_date（只有 complete 接口才推进周期）。
 */
export function runAssetMaintenanceDue(
  db: Db,
  now: Date | string = new Date(),
  options: AssetMaintenanceDueOptions = {},
): AssetMaintenanceDueResult {
  const tz = options.tz ?? 'Asia/Shanghai';
  const today = todayYmdOf(now, tz);
  const rawThreshold = Number(options.thresholdDays ?? ASSET_MAINTENANCE_DEFAULT_THRESHOLD_DAYS);
  const threshold = Number.isFinite(rawThreshold) ? Math.max(0, Math.min(365, Math.floor(rawThreshold))) : ASSET_MAINTENANCE_DEFAULT_THRESHOLD_DAYS;

  const result: AssetMaintenanceDueResult = {
    date: today,
    threshold_days: threshold,
    checked: 0,
    due: 0,
    created: 0,
    skipped: 0,
    failed: 0,
    reminders: [],
  };

  const plans = db
    .prepare(
      `SELECT p.*, a.name AS asset_name
         FROM asset_maintenance_plans p
         JOIN assets a ON a.id = p.asset_id AND a.deleted_at IS NULL
        WHERE p.deleted_at IS NULL AND p.next_due_date IS NOT NULL
        ORDER BY p.next_due_date ASC, p.created_at ASC, p.id ASC`,
    )
    .all() as Array<MaintenancePlanRow & { asset_name?: string | null }>;

  for (const plan of plans) {
    result.checked += 1;
    const due = typeof plan.next_due_date === 'string' ? plan.next_due_date.trim() : '';
    if (!due || !validDay(due)) continue;
    const days = diffDaysYmd(today, due);
    if (days > threshold) continue;
    result.due += 1;
    const eventKey = `asset_maintenance:${plan.id}:${due}:${threshold}`;

    try {
      const outcome = db.transaction((): AssetMaintenanceDueReminder | 'skipped' | 'changed' => {
        // 事务内复核：计划仍在且到期日未变（避免扫描后被并发修改）
        const fresh = db
          .prepare(
            `SELECT p.*, a.name AS asset_name
               FROM asset_maintenance_plans p
               JOIN assets a ON a.id = p.asset_id AND a.deleted_at IS NULL
              WHERE p.id = ? AND p.deleted_at IS NULL`,
          )
          .get(plan.id) as (MaintenancePlanRow & { asset_name?: string | null }) | undefined;
        if (!fresh || fresh.next_due_date !== due) return 'changed';

        const ownerId = fresh.owner_id;
        const assigneeId = resolveMemberOrDefault(db, fresh.default_assignee_id, ownerId);

        // 1) 已有同计划/同到期日的有效或已完成交接 → 记录 skipped 的 automation_run（占位防未来重复建）并跳过
        const existing = db
          .prepare(
            `SELECT id FROM task_handoffs
              WHERE source_type = 'asset_maintenance' AND source_id = ? AND due_date = ?
                AND deleted_at IS NULL AND status IN ('offered','accepted','completed')
              LIMIT 1`,
          )
          .get(fresh.id, due) as { id: string } | undefined;
        if (existing) {
          recordAutomationRun(db, eventKey, ASSET_MAINTENANCE_RULE_NAME, 'skipped', {
            reason: 'handoff_exists',
            plan_id: fresh.id,
            asset_id: fresh.asset_id,
            handoff_id: existing.id,
            due_date: due,
            days_until_due: days,
            threshold,
          });
          return 'skipped';
        }

        // 2) 幂等占位：首次写入成功才继续创建交接；已存在（重复 run）直接跳过
        const first = recordAutomationRun(db, eventKey, ASSET_MAINTENANCE_RULE_NAME, 'applied', {
          plan_id: fresh.id,
          asset_id: fresh.asset_id,
          due_date: due,
          days_until_due: days,
          threshold,
          owner_id: ownerId,
          assignee_id: assigneeId,
        });
        if (!first) return 'skipped';

        // 3) 创建交接提醒（status 用真实 schema 允许的 offered）
        const handoffId = randomUUID();
        const ts = nowIso();
        const assetName = typeof fresh.asset_name === 'string' && fresh.asset_name.trim() ? fresh.asset_name.trim() : '';
        const title = `资产维护到期：${assetName ? `${assetName} · ` : ''}${fresh.title}`.slice(0, 500);
        const dueLabel = days < 0 ? `已逾期 ${-days} 天` : days === 0 ? '今天到期' : `${days} 天后到期`;
        const noteParts = [`到期日 ${due}（${dueLabel}）`, `周期：每 ${fresh.interval_days} 天`];
        if (typeof fresh.notes === 'string' && fresh.notes.trim()) noteParts.push(fresh.notes.trim());
        const note = noteParts.join('；').slice(0, 2000);

        db.prepare(
          `INSERT INTO task_handoffs
             (id, owner_id, assignee_id, title, source_type, source_id, due_date, note, status, version,
              accepted_by, receipt_no, responded_at, created_at, updated_at, deleted_at)
           VALUES (?, ?, ?, ?, 'asset_maintenance', ?, ?, ?, 'offered', 1, NULL, NULL, NULL, ?, ?, NULL)`,
        ).run(handoffId, ownerId, assigneeId, title, fresh.id, due, note, ts, ts);

        const row = getHandoffRow(db, handoffId);
        if (row) publishAfterCommit(db, taskHandoffEvent(row, 'offered'));

        return {
          plan_id: fresh.id,
          asset_id: fresh.asset_id,
          handoff_id: handoffId,
          due_date: due,
          days_until_due: days,
          threshold,
          event_key: eventKey,
          owner_id: ownerId,
          assignee_id: assigneeId,
        };
      })();

      if (outcome === 'skipped') {
        result.skipped += 1;
      } else if (outcome !== 'changed') {
        result.created += 1;
        result.reminders.push(outcome);
      }
    } catch (err) {
      result.failed += 1;
      console.error(`[asset-maintenance] due reminder failed for plan ${plan.id}:`, err);
    }
  }

  return result;
}

/**
 * 关闭（completed）或撤回（withdrawn）某计划下尚未结束（offered/accepted）的交接提醒。
 * 必须在调用方事务内执行（事件由 publishAfterCommit 在提交后派发）。
 *  - keepDueDate === undefined：处理该计划全部未结束交接（计划删除 / 完成维护）；
 *  - keepDueDate 为字符串：只处理 due_date 为空或 ≠ keepDueDate 的旧提醒（改期后撤回过期提醒）。
 * 返回受影响条数。
 */
function closeOpenMaintenanceHandoffs(
  db: Db,
  planId: string,
  status: 'completed' | 'withdrawn',
  opts: { keepDueDate?: string | null; actorId?: string | null } = {},
): number {
  const keep = opts.keepDueDate;
  const rows = (
    keep === undefined
      ? db
          .prepare(
            `SELECT * FROM task_handoffs
              WHERE source_type = 'asset_maintenance' AND source_id = ? AND deleted_at IS NULL
                AND status IN ('offered','accepted')`,
          )
          .all(planId)
      : db
          .prepare(
            `SELECT * FROM task_handoffs
              WHERE source_type = 'asset_maintenance' AND source_id = ? AND deleted_at IS NULL
                AND status IN ('offered','accepted') AND (due_date IS NULL OR due_date <> ?)`,
          )
          .all(planId, keep)
  ) as Row[];
  const ts = nowIso();
  let changed = 0;
  for (const h of rows) {
    const id = String(h['id'] ?? '');
    if (!id) continue;
    let info;
    if (status === 'completed') {
      info = db
        .prepare(
          `UPDATE task_handoffs
              SET status = 'completed', version = COALESCE(version, 0) + 1,
                  accepted_by = COALESCE(accepted_by, ?), responded_at = ?, updated_at = ?
            WHERE id = ? AND status IN ('offered','accepted') AND deleted_at IS NULL`,
        )
        .run(opts.actorId ?? null, ts, ts, id);
    } else {
      info = db
        .prepare(
          `UPDATE task_handoffs
              SET status = 'withdrawn', version = COALESCE(version, 0) + 1, responded_at = ?, updated_at = ?
            WHERE id = ? AND status IN ('offered','accepted') AND deleted_at IS NULL`,
        )
        .run(ts, ts, id);
    }
    if (info.changes > 0) {
      changed += 1;
      const fresh = getHandoffRow(db, id);
      if (fresh) publishAfterCommit(db, taskHandoffEvent(fresh, status));
    }
  }
  return changed;
}

/* ------------------------------------------------------------------------- */
/* 路由                                                                        */
/* ------------------------------------------------------------------------- */

function param(req: FastifyRequest, key: string): string {
  const p = (req.params ?? {}) as Record<string, unknown>;
  const v = p[key];
  return typeof v === 'string' ? v : '';
}

export function registerAssetMaintenanceRoutes(app: FastifyInstance): void {
  /* ---------------------------- 维护计划 ---------------------------- */

  app.get('/api/assets/:assetId/maintenance', async (req) => {
    const db = getDb();
    const assetId = param(req, 'assetId');
    const asset = requireVisibleAsset(db, req.member.id, assetId);

    const plans = db
      .prepare(
        `SELECT * FROM asset_maintenance_plans
          WHERE asset_id = ? AND deleted_at IS NULL
          ORDER BY CASE WHEN next_due_date IS NULL THEN 1 ELSE 0 END, next_due_date ASC, created_at ASC, id ASC`,
      )
      .all(assetId) as MaintenancePlanRow[];

    const logs = db
      .prepare(
        `SELECT l.*, p.title AS plan_title
           FROM asset_maintenance_logs l LEFT JOIN asset_maintenance_plans p ON p.id = l.plan_id
          WHERE l.asset_id = ?
          ORDER BY l.done_at DESC, l.created_at DESC, l.id DESC`,
      )
      .all(assetId) as MaintenanceLogRow[];

    const dueDates = plans
      .map((p) => p.next_due_date)
      .filter((d): d is string => typeof d === 'string' && d.length > 0)
      .sort();
    const nextDueDate = dueDates[0] ?? null;
    const primary = (nextDueDate ? plans.find((p) => p.next_due_date === nextDueDate) : plans[0]) ?? null;

    return {
      generated_at: nowIso(),
      asset: { id: asset.id, name: asset.name ?? null },
      plan: primary,
      plans,
      logs,
      next_due_date: nextDueDate,
    };
  });

  app.post('/api/assets/:assetId/maintenance-plans', async (req, reply) => {
    const db = getDb();
    const member = req.member;
    const asset = requireVisibleAsset(db, member.id, param(req, 'assetId'));
    const parsed = parseWith(planCreateSchema, req.body);
    if (!parsed.ok) throw new HttpError(400, 'invalid_body', `维护计划校验失败：${parsed.message}`);
    const body = parsed.data as z.infer<typeof planCreateSchema>;

    if (body.default_assignee_id && !memberExists(db, body.default_assignee_id)) {
      throw new HttpError(400, 'invalid_body', 'default_assignee_id 不是有效的家庭成员');
    }

    const lastDone = body.last_done_at ?? null;
    let nextDue = body.next_due_date ?? null;
    if (nextDue === null && lastDone !== null) nextDue = addDaysYmd(lastDone, body.interval_days);
    if (nextDue === null && body.schedule_type === 'fixed_interval') {
      throw new HttpError(400, 'invalid_body', '固定周期计划（fixed_interval）需要提供 next_due_date 或 last_done_at');
    }

    const id = randomUUID();
    const ts = nowIso();
    db.prepare(
      `INSERT INTO asset_maintenance_plans
         (id, asset_id, owner_id, title, schedule_type, interval_days, next_due_date, last_done_at,
          default_assignee_id, notes, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
    ).run(
      id,
      asset.id,
      member.id,
      body.title,
      body.schedule_type,
      body.interval_days,
      nextDue,
      lastDone,
      body.default_assignee_id ?? null,
      body.notes ?? null,
      ts,
      ts,
    );
    const plan = getPlan(db, id);
    reply.code(201).send({ plan });
  });

  const updatePlan = async (req: FastifyRequest) => {
    const db = getDb();
    const member = req.member;
    const planId = param(req, 'planId');
    const { plan } = requireVisiblePlan(db, member.id, planId);
    const parsed = parseWith(planUpdateSchema, req.body);
    if (!parsed.ok) throw new HttpError(400, 'invalid_body', `维护计划校验失败：${parsed.message}`);
    const body = parsed.data as z.infer<typeof planUpdateSchema>;

    if (body.default_assignee_id !== undefined && body.default_assignee_id !== null && !memberExists(db, body.default_assignee_id)) {
      throw new HttpError(400, 'invalid_body', 'default_assignee_id 不是有效的家庭成员');
    }

    const merged = {
      title: body.title ?? plan.title,
      schedule_type: body.schedule_type ?? plan.schedule_type,
      interval_days: body.interval_days ?? plan.interval_days,
      last_done_at: body.last_done_at !== undefined ? body.last_done_at : plan.last_done_at,
      default_assignee_id: body.default_assignee_id !== undefined ? body.default_assignee_id : plan.default_assignee_id,
      notes: body.notes !== undefined ? body.notes : plan.notes,
      next_due_date: body.next_due_date !== undefined ? body.next_due_date : plan.next_due_date,
    };
    // 仅在 next_due_date 为空时尝试按最近完成日推算（显式传入的 next_due_date 优先）
    if (merged.next_due_date === null) {
      if (merged.last_done_at !== null) {
        merged.next_due_date = addDaysYmd(merged.last_done_at, merged.interval_days);
      } else if (merged.schedule_type === 'fixed_interval') {
        throw new HttpError(400, 'invalid_body', '固定周期计划（fixed_interval）需要 next_due_date 或 last_done_at');
      }
    }

    const ts = nowIso();
    const updated = db.transaction(() => {
      const info = db
        .prepare(
          `UPDATE asset_maintenance_plans
              SET title = ?, schedule_type = ?, interval_days = ?, next_due_date = ?, last_done_at = ?,
                  default_assignee_id = ?, notes = ?, updated_at = ?
            WHERE id = ? AND deleted_at IS NULL`,
        )
        .run(
          merged.title,
          merged.schedule_type,
          merged.interval_days,
          merged.next_due_date,
          merged.last_done_at,
          merged.default_assignee_id,
          merged.notes,
          ts,
          planId,
        );
      if (info.changes === 0) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');
      // 改期后：撤回过期（due_date 与新 next_due_date 不一致）的未结束提醒
      closeOpenMaintenanceHandoffs(db, planId, 'withdrawn', { keepDueDate: merged.next_due_date });
      return getPlan(db, planId);
    })();

    return { plan: updated };
  };

  app.put('/api/assets/maintenance-plans/:planId', updatePlan);
  app.patch('/api/assets/maintenance-plans/:planId', updatePlan);

  app.delete('/api/assets/maintenance-plans/:planId', async (req) => {
    const db = getDb();
    const planId = param(req, 'planId');
    requireVisiblePlan(db, req.member.id, planId);
    const ts = nowIso();
    db.transaction(() => {
      const info = db
        .prepare('UPDATE asset_maintenance_plans SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL')
        .run(ts, ts, planId);
      if (info.changes === 0) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');
      closeOpenMaintenanceHandoffs(db, planId, 'withdrawn', { keepDueDate: undefined });
    })();
    return { deleted: true, id: planId, deleted_at: ts };
  });

  app.post('/api/assets/maintenance-plans/:planId/complete', async (req) => {
    const db = getDb();
    const member = req.member;
    const planId = param(req, 'planId');
    const { plan } = requireVisiblePlan(db, member.id, planId);
    const parsed = parseWith(planCompleteSchema, req.body);
    if (!parsed.ok) throw new HttpError(400, 'invalid_body', `完成维护校验失败：${parsed.message}`);
    const body = parsed.data as z.infer<typeof planCompleteSchema>;

    const doneAt = body.done_at ?? shanghaiYmd(new Date());
    const doneBy: string | null = body.done_by === undefined ? member.id : body.done_by;
    if (doneBy !== null && !memberExists(db, doneBy)) {
      throw new HttpError(400, 'invalid_body', 'done_by 不是有效的家庭成员');
    }
    const ts = nowIso();
    const logId = randomUUID();

    const out = db.transaction(() => {
      const fresh = getPlan(db, planId);
      if (!fresh) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');
      const nextDue = addDaysYmd(doneAt, fresh.interval_days);

      db.prepare(
        `INSERT INTO asset_maintenance_logs (id, plan_id, asset_id, done_at, done_by, cost_cents, note, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      ).run(logId, planId, fresh.asset_id, doneAt, doneBy, body.cost_cents ?? null, body.note ?? null, ts);

      const info = db
        .prepare(
          `UPDATE asset_maintenance_plans
              SET last_done_at = ?, next_due_date = ?, updated_at = ?
            WHERE id = ? AND deleted_at IS NULL`,
        )
        .run(doneAt, nextDue, ts, planId);
      if (info.changes === 0) throw new HttpError(404, 'not_found', '维护计划不存在或已删除');

      // 本次维护完成 → 该计划此前尚未结束的到期提醒交接标记为 completed（回执 accepted_by=done_by）
      closeOpenMaintenanceHandoffs(db, planId, 'completed', { keepDueDate: undefined, actorId: doneBy });

      return { log: getLog(db, logId), plan: getPlan(db, planId) };
    })();

    // plan 展开便于调用方读取（保持与 GET 一致的 plan 字段）
    return { log: out.log, plan: out.plan };
  });

  /* ---------------------------- 资产文档 ---------------------------- */

  app.get('/api/assets/:assetId/documents', async (req) => {
    const db = getDb();
    const memberId = req.member.id;
    const asset = requireVisibleAsset(db, memberId, param(req, 'assetId'));
    const documents = db
      .prepare(
        `SELECT * FROM asset_documents
          WHERE asset_id = ? AND deleted_at IS NULL
            AND (visibility = 'family' OR owner_id = ?)
          ORDER BY created_at DESC, id DESC`,
      )
      .all(asset.id, memberId) as AssetDocumentRow[];
    return { asset_id: asset.id, documents, total: documents.length };
  });

  app.post('/api/assets/:assetId/documents', async (req, reply) => {
    const db = getDb();
    const member = req.member;
    const asset = requireVisibleAsset(db, member.id, param(req, 'assetId'));
    const parsed = parseWith(docCreateSchema, req.body);
    if (!parsed.ok) throw new HttpError(400, 'invalid_body', `资产文档校验失败：${parsed.message}`);
    const body = parsed.data as z.infer<typeof docCreateSchema>;

    const fileUrl = body.file_url && body.file_url.length > 0 ? body.file_url : null;
    const ocrSummary = body.ocr_summary && body.ocr_summary.trim().length > 0 ? body.ocr_summary.trim() : null;
    // 防御：若资产本身是私有（visibility='self'，未来 schema 扩展后），其文档强制降级为 self，
    // 避免文档的 family 可见性绕过资产可见性（尤其在 life_fts 全局搜索中）。
    const assetVisibility = typeof asset.visibility === 'string' ? asset.visibility.trim() : '';
    const assetIsPrivate = assetVisibility !== '' && assetVisibility !== 'family';
    const visibility: 'family' | 'self' = assetIsPrivate ? 'self' : body.visibility;
    const id = randomUUID();
    const ts = nowIso();

    const created = db.transaction(() => {
      db.prepare(
        `INSERT INTO asset_documents
           (id, asset_id, owner_id, title, doc_type, file_url, ocr_summary, visibility, created_at, updated_at, deleted_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
      ).run(id, asset.id, member.id, body.title, body.doc_type, fileUrl, ocrSummary, visibility, ts, ts);
      // 所有 doc_type 均非 sensitive_docs：title + ocr_summary 进入 life_fts（visibility/owner 由 fts.ts 源映射落库，
      // 查询侧强制 visibility='family' OR owner_id=当前成员）。索引失败不阻断文档入库。
      try {
        upsertFtsEntity(db, 'asset_documents', id);
      } catch (err) {
        console.error('[asset-maintenance] fts upsert failed (document still saved):', err);
      }
      const row = db.prepare('SELECT * FROM asset_documents WHERE id = ?').get(id) as AssetDocumentRow | undefined;
      return row ?? null;
    })();

    reply.code(201).send({ document: created });
  });

  app.delete('/api/assets/documents/:id', async (req) => {
    const db = getDb();
    const memberId = req.member.id;
    const docId = param(req, 'id');
    const doc = db.prepare('SELECT * FROM asset_documents WHERE id = ? AND deleted_at IS NULL').get(docId) as
      | AssetDocumentRow
      | undefined;
    if (!doc) throw new HttpError(404, 'not_found', '文档不存在或已删除');
    const asset = loadVisibleAsset(db, memberId, doc.asset_id);
    if (!asset) throw new HttpError(404, 'not_found', '文档不存在或已删除');
    if (doc.visibility === 'self' && doc.owner_id !== memberId) {
      // 他人私有文档：不泄露存在性
      throw new HttpError(404, 'not_found', '文档不存在或已删除');
    }
    if (doc.owner_id !== memberId) {
      throw new HttpError(403, 'forbidden', '仅上传者本人可删除该文档');
    }

    const ts = nowIso();
    db.transaction(() => {
      const info = db
        .prepare('UPDATE asset_documents SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL')
        .run(ts, ts, docId);
      if (info.changes === 0) throw new HttpError(404, 'not_found', '文档不存在或已删除');
      try {
        removeFtsEntity(db, 'asset_documents', docId);
      } catch (err) {
        console.error('[asset-maintenance] fts remove failed (document still deleted):', err);
      }
    })();
    return { deleted: true, id: docId, deleted_at: ts };
  });
}

/**
 * 资产侧变更后的索引对账（可选调用，供 lead 在资产被软删 / 改 visibility / 改 owner 后接入资源层）：
 *   - 资产已删或对“全家”不可见：其下全部文档强制 visibility='self'（若 schema 有该列）并重新索引；
 *   - 资产为 family：重新索引其下未删文档。
 * 即使未被调用：GET /api/assets/:assetId/documents 始终先校验资产可见性，不会通过接口泄露；
 * 但 life_fts 是独立索引表，父资产状态变化后需由调用方触发本函数或 fts 触发器，才能保证搜索结果同步。
 */
export function reconcileAssetDocumentsFts(db: Db, assetId: string): { indexed: number; hidden: number } {
  if (!assetId) return { indexed: 0, hidden: 0 };
  const asset = db.prepare('SELECT * FROM assets WHERE id = ?').get(assetId) as AssetRow | undefined;
  const familyVisible = !!asset && !asset.deleted_at && (typeof asset.visibility !== 'string' || asset.visibility === '' || asset.visibility === 'family');
  const docs = db.prepare('SELECT id, visibility FROM asset_documents WHERE asset_id = ? AND deleted_at IS NULL').all(assetId) as Array<{ id: string; visibility: string }>;
  let indexed = 0;
  let hidden = 0;
  try {
    if (!familyVisible) {
      const assetVisibility = asset && typeof asset.visibility === 'string' ? asset.visibility.trim() : '';
      const selfAsset = assetVisibility !== '' && assetVisibility !== 'family';
      if (selfAsset) {
        // 资产改为 self：其下文档降级为 self，并重新索引（仅 owner 可搜到），避免历史 family 文档继续对全家可见
        db.prepare(`UPDATE asset_documents SET visibility = 'self' WHERE asset_id = ? AND visibility <> 'self'`).run(assetId);
        for (const d of docs) {
          upsertFtsEntity(db, 'asset_documents', d.id);
          hidden += 1;
        }
      } else {
        // 资产已删：移除其下全部文档索引
        for (const d of docs) removeFtsEntity(db, 'asset_documents', d.id);
        hidden = docs.length;
      }
    } else {
      for (const d of docs) {
        upsertFtsEntity(db, 'asset_documents', d.id);
        indexed += 1;
      }
    }
  } catch (err) {
    console.error('[asset-maintenance] reconcileAssetDocumentsFts failed:', err);
  }
  return { indexed, hidden };
}
