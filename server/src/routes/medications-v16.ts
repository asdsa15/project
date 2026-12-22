/**
 * LifeOS v1.6 服药打卡依从性 + 余药续方提醒 —— 专用路由。
 *
 * 鉴权：沿用 app.ts 全局 onRequest 钩子（X-API-Key → req.member）。
 * 归属：只读/只写「本人名下」(owner_id = req.member.id) 且未删除的药物；
 *   - GET 只返回本人的在服药物（medications 资源仍是 owner_write_family_read，家人可在旧页面查看，但洞察与打卡只按本人隔离）；
 *   - 写接口碰到其他成员的药物 id → 403 forbidden；不存在/已删除 → 404 not_found；已停用（is_active=0）打卡 → 409 medication_inactive。
 * 打卡日志落在 medication_logs（唯一键 medication_id+taken_date+slot；撤销 = 软删 deleted_at，重打复活同一行），
 *   同时把「每时段最近一次打卡日期」回写到 medications.taken_slots_json / last_taken_date，兼容旧版 family_hub 页面与离线降级。
 *   medication_logs 不在 RESOURCES/SYNC_TABLES 内：不参与通用 /api/:resource 同步，只能通过本文件路由读写。
 *   medication_logs 的读取始终以 GET /api/medication-insights 的实时汇总为准；页面失败时回退本地 AppState（旧字段）计算。
 */
import type { FastifyInstance } from 'fastify';
import { randomUUID } from 'node:crypto';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  isMedicationActive,
  isValidDay,
  legacyTakenMap,
  MAX_ADD_QTY,
  MAX_STOCK_QTY,
  beijingClock,
  buildMedicationInsights,
  nextStockQty,
  normalizeSlot,
  normalizeTakenAt,
  parseAddQty,
  parseSchedule,
  stockInsightFor,
  type MedicationLogRow,
  type MedicationRow,
} from '../lib/medication-insights.js';

type Db = ReturnType<typeof getDb>;

function nowIso(): string {
  return new Date().toISOString();
}

function parseIdParam(params: unknown): string {
  const p = (params ?? {}) as Record<string, unknown>;
  return typeof p.id === 'string' ? p.id.trim() : '';
}

/** 读取本人名下未删除的药物；越权 403，不存在 404。 */
function loadOwnMedication(db: Db, id: string, memberId: string): MedicationRow {
  if (!id) throw new HttpError(400, 'invalid_id', '缺少药物 id');
  const row = db.prepare(`SELECT * FROM medications WHERE id = ? AND deleted_at IS NULL`).get(id) as MedicationRow | undefined;
  if (!row) throw new HttpError(404, 'not_found', '药物不存在或已删除');
  if (row.owner_id !== memberId) throw new HttpError(403, 'forbidden', '只能操作自己名下的药物');
  return row;
}

function bodyObject(body: unknown): Record<string, unknown> {
  if (body === undefined || body === null) return {};
  if (typeof body !== 'object' || Array.isArray(body)) {
    throw new HttpError(400, 'invalid_body', '请求体需为 JSON 对象');
  }
  return body as Record<string, unknown>;
}

/** GET ?today=：缺省用北京时间今天；出现则必须是严格有效的 YYYY-MM-DD。 */
function parseTodayQuery(query: unknown): string {
  const q = (query ?? {}) as Record<string, unknown>;
  const raw = q.today;
  if (raw === undefined) return '';
  if (typeof raw !== 'string' || !isValidDay(raw)) {
    throw new HttpError(400, 'invalid_query', 'today 需为 YYYY-MM-DD 格式的有效日期');
  }
  return raw;
}

/**
 * 把旧版打卡字段（taken_slots_json / last_taken_date）实体化成 medication_logs 行。
 * 幂等：已存在且未删除的行保持原样；已软删的同键行复活（说明旧页面又打了一次卡）。
 */
function materializeLegacy(db: Db, med: MedicationRow): void {
  const schedule = parseSchedule(med.schedule_time);
  const legacy = legacyTakenMap(med, schedule);
  if (legacy.size === 0) return;
  const medId = String(med.id ?? '');
  const ts = nowIso();
  const upsert = db.prepare(`
    INSERT INTO medication_logs (id, owner_id, medication_id, slot, taken_date, taken_at, created_at, updated_at, deleted_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)
    ON CONFLICT(medication_id, taken_date, slot) DO UPDATE SET
      deleted_at = NULL,
      updated_at = excluded.updated_at
    WHERE medication_logs.deleted_at IS NOT NULL
  `);
  for (const [slot, date] of legacy) {
    upsert.run(randomUUID(), String(med.owner_id ?? ''), medId, slot, date, `${date}T${slot}:00+08:00`, ts, ts);
  }
}

/**
 * 旧字段镜像：taken_slots_json[slot] = 该时段最近一次（未撤销）打卡日期；last_taken_date = 所有时段都完成且为同一天时的日期。
 * 与旧版 family_hub_page 写入的格式一致；UPDATE 会触发 change_seq，供旧客户端同步。
 */
function syncLegacyMirror(db: Db, medId: string, schedule: string[], ts: string): void {
  const rows = db
    .prepare(`SELECT slot, MAX(taken_date) AS latest FROM medication_logs WHERE medication_id = ? AND deleted_at IS NULL GROUP BY slot`)
    .all(medId) as Array<{ slot?: string | null; latest?: string | null }>;
  const latest = new Map<string, string>();
  for (const row of rows) {
    const slot = normalizeSlot(row.slot);
    if (slot && isValidDay(row.latest)) latest.set(slot, row.latest);
  }
  const obj: Record<string, string> = {};
  let complete = schedule.length > 0;
  let sameDay: string | null = null;
  for (const slot of schedule) {
    const d = latest.get(slot) ?? '';
    obj[slot] = d;
    if (!d) {
      complete = false;
      continue;
    }
    if (sameDay === null) sameDay = d;
    else if (sameDay !== d) complete = false;
  }
  const lastTakenDate = complete && sameDay ? sameDay : '';
  db.prepare(`UPDATE medications SET taken_slots_json = ?, last_taken_date = ?, updated_at = ? WHERE id = ?`).run(
    JSON.stringify(obj),
    lastTakenDate,
    ts,
    medId,
  );
}

export function registerMedicationV16Routes(app: FastifyInstance): void {
  /** 依从性 + 余药洞察（当前成员本人；仅未删除且在服的药）。 */
  app.get('/api/medication-insights', async (req) => {
    const db = getDb();
    const todayParam = parseTodayQuery(req.query);
    const now = new Date();
    const clock = beijingClock(now);
    const today = todayParam || clock.date;
    const meds = db
      .prepare(`SELECT * FROM medications WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1 ORDER BY created_at ASC, id ASC`)
      .all(req.member.id) as MedicationRow[];
    let logs: MedicationLogRow[] = [];
    if (meds.length > 0) {
      logs = db
        .prepare(`SELECT * FROM medication_logs WHERE owner_id = ? AND deleted_at IS NULL`)
        .all(req.member.id) as MedicationLogRow[];
    }
    const payload = buildMedicationInsights(meds, logs, today, clock.minutes, clock.date);
    return {
      ...payload,
      server_time: now.toISOString(),
      actual_today: clock.date,
      now_minutes: clock.minutes,
    };
  });

  /** 打卡：{ date, slot, at? }；同一 (medication_id, taken_date, slot) 重复打卡不重复计数、不改变首次打卡时间。 */
  app.post('/api/medications/:id/take', async (req) => {
    const db = getDb();
    const med = loadOwnMedication(db, parseIdParam(req.params), req.member.id);
    const medId = String(med.id ?? '');
    const body = bodyObject(req.body);
    const date = body.date;
    if (!isValidDay(date)) throw new HttpError(400, 'invalid_body', 'date 需为 YYYY-MM-DD 格式的有效日期');
    const slot = normalizeSlot(body.slot);
    if (!slot) throw new HttpError(400, 'invalid_body', 'slot 需为 HH:mm 格式（00:00–23:59）');
    const schedule = parseSchedule(med.schedule_time);
    if (!schedule.includes(slot)) {
      throw new HttpError(400, 'slot_not_scheduled', '该时段不在当前服药计划内');
    }
    if (!isMedicationActive(med)) {
      throw new HttpError(409, 'medication_inactive', '该药物已停用，请先在用药列表恢复后再打卡');
    }
    const takenAt = normalizeTakenAt(body.at);
    if (takenAt === null) throw new HttpError(400, 'invalid_body', 'at 需为 ISO 8601 时间（如 2026-12-20T08:05:00+08:00）');

    const ts = nowIso();
    const tx = db.transaction(() => {
      materializeLegacy(db, med);
      const existing = db
        .prepare(`SELECT * FROM medication_logs WHERE medication_id = ? AND taken_date = ? AND slot = ?`)
        .get(medId, date, slot) as MedicationLogRow | undefined;
      if (existing && !existing.deleted_at) {
        syncLegacyMirror(db, medId, schedule, ts);
        return { duplicate: true, log: existing };
      }
      if (existing) {
        db.prepare(`UPDATE medication_logs SET deleted_at = NULL, taken_at = ?, updated_at = ? WHERE id = ?`).run(takenAt, ts, String(existing.id));
        syncLegacyMirror(db, medId, schedule, ts);
        return { duplicate: false, log: { ...existing, taken_at: takenAt, updated_at: ts, deleted_at: null } };
      }
      const row: MedicationLogRow = {
        id: randomUUID(),
        owner_id: String(med.owner_id ?? req.member.id),
        medication_id: medId,
        slot,
        taken_date: date,
        taken_at: takenAt,
        created_at: ts,
        updated_at: ts,
        deleted_at: null,
      };
      db.prepare(
        `INSERT INTO medication_logs (id, owner_id, medication_id, slot, taken_date, taken_at, created_at, updated_at, deleted_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
      ).run(row.id ?? '', row.owner_id ?? '', medId, slot, date, takenAt, ts, ts);
      syncLegacyMirror(db, medId, schedule, ts);
      return { duplicate: false, log: row };
    });
    const result = tx();
    return { ok: true, duplicate: result.duplicate, log: result.log };
  });

  /** 撤销：DELETE /api/medications/:id/take?date=&slot=；幂等，removed=false 表示当天该时段本来就没有有效打卡。 */
  app.delete('/api/medications/:id/take', async (req) => {
    const db = getDb();
    const med = loadOwnMedication(db, parseIdParam(req.params), req.member.id);
    const medId = String(med.id ?? '');
    const q = (req.query ?? {}) as Record<string, unknown>;
    const date = q.date;
    if (!isValidDay(date)) throw new HttpError(400, 'invalid_query', 'date 需为 YYYY-MM-DD 格式的有效日期');
    const slot = normalizeSlot(q.slot);
    if (!slot) throw new HttpError(400, 'invalid_query', 'slot 需为 HH:mm 格式（00:00–23:59）');
    const schedule = parseSchedule(med.schedule_time);
    if (!schedule.includes(slot)) {
      throw new HttpError(400, 'slot_not_scheduled', '该时段不在当前服药计划内');
    }
    const ts = nowIso();
    const tx = db.transaction(() => {
      // 旧版标记先实体化，撤销时一并按 (date, slot) 软删，并在镜像时从旧字段清除，避免 union 读取又把撤销的打卡算回来
      materializeLegacy(db, med);
      const info = db
        .prepare(`UPDATE medication_logs SET deleted_at = ?, updated_at = ? WHERE medication_id = ? AND taken_date = ? AND slot = ? AND deleted_at IS NULL`)
        .run(ts, ts, medId, date, slot);
      syncLegacyMirror(db, medId, schedule, ts);
      return Number(info.changes) > 0;
    });
    const removed = Boolean(tx());
    return { ok: true, removed };
  });

  /** 续方补药：可选 { add_qty }（缺省 1，正数，最多 3 位小数，≤ MAX_ADD_QTY），累加到 medications.stock_qty。 */
  app.post('/api/medications/:id/refill', async (req) => {
    const db = getDb();
    const med = loadOwnMedication(db, parseIdParam(req.params), req.member.id);
    const medId = String(med.id ?? '');
    const body = bodyObject(req.body);
    const parsed = parseAddQty(body.add_qty);
    if (!parsed.ok) {
      if (parsed.code === 'add_qty_too_large') {
        throw new HttpError(400, 'add_qty_too_large', `add_qty 不能超过 ${MAX_ADD_QTY}`);
      }
      throw new HttpError(400, 'invalid_add_qty', 'add_qty 需为大于 0 的数字（最多 3 位小数）');
    }
    const next = nextStockQty(med.stock_qty, parsed.addQty);
    if (!next.ok) {
      throw new HttpError(400, 'stock_limit', `补充后余量不能超过 ${MAX_STOCK_QTY}`);
    }
    const ts = nowIso();
    db.prepare(`UPDATE medications SET stock_qty = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`).run(next.stockQty, ts, medId);
    return {
      ok: true,
      added: parsed.addQty,
      stock_qty: next.stockQty,
      stock: stockInsightFor({ ...med, stock_qty: next.stockQty }),
    };
  });
}
