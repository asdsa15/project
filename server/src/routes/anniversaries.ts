/**
 * LifeOS v1.6 纪念日 / 倒数日 / 生日 —— 路由。
 *
 * 鉴权：沿用 app.ts 全局 onRequest 钩子（X-API-Key → req.member）。
 * 归属：全部读写只作用于「本人」owner_id = req.member.id 且 deleted_at IS NULL 的行；
 *   - query/body 里的 owner_id 若与当前成员不一致 → 403 forbidden；
 *   - 单条接口碰到他人记录 → 403 forbidden；不存在/已删除 → 404 not_found。
 * 存储：本模块自持 anniversaries / anniversary_reminder_log（ensureAnniversaryTables 幂等建表），
 *   不修改 schema.sql、db/index.ts、RESOURCES / SYNC_TABLES，也不进入通用 /api/:resource。
 * 提醒：GET /api/anniversaries/reminders 只做「命中计算」；POST /reminders/ack 由 App 展示后
 *   写入 anniversary_reminder_log 去重。未接入系统级推送/本地通知插件（不伪造已发送）。
 */
import type { FastifyInstance } from 'fastify';
import { randomUUID } from 'node:crypto';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  AnniversaryValidationError,
  UPCOMING_DAYS_DEFAULT,
  UPCOMING_DAYS_MAX,
  beijingToday,
  buildReminders,
  buildShareCard,
  computeAnniversary,
  ensureAnniversaryTables,
  isValidDateString,
  listOwnRecords,
  rowToRecord,
  sortUpcoming,
  validateCreateInput,
  validateKind,
  validateUpdateInput,
  withinUpcomingWindow,
  type AnniversaryRecord,
  type AnniversaryRow,
  type ComputedAnniversary,
} from '../lib/anniversaries.js';

type Db = ReturnType<typeof getDb>;
type Query = Record<string, unknown>;

function queryObject(query: unknown): Query {
  if (query === null || typeof query !== 'object' || Array.isArray(query)) return {};
  return query as Query;
}

function bodyObject(body: unknown): Record<string, unknown> {
  if (body === undefined || body === null) return {};
  if (typeof body !== 'object' || Array.isArray(body)) {
    throw new HttpError(400, 'invalid_body', '请求体需为 JSON 对象');
  }
  return body as Record<string, unknown>;
}

function nowIsoSafe(): string {
  return nowIso();
}

/** owner_id 查询参数：缺省 = 本人；出现则必须严格等于本人，否则 403。 */
function resolveOwnerQuery(query: unknown, memberId: string): string {
  const q = queryObject(query);
  const raw = q['owner_id'];
  if (raw === undefined) return memberId;
  if (typeof raw !== 'string' || raw.length === 0) {
    throw new HttpError(400, 'invalid_owner', 'owner_id 必须是非空字符串');
  }
  if (raw !== memberId) throw new HttpError(403, 'forbidden', '只能访问自己的纪念日数据');
  return memberId;
}

/** 请求体里的 owner_id：若出现必须等于本人，否则 403；校验前剥离。 */
function stripBodyOwner(body: Record<string, unknown>, memberId: string): Record<string, unknown> {
  if (!Object.prototype.hasOwnProperty.call(body, 'owner_id')) return body;
  if (body['owner_id'] !== memberId) {
    throw new HttpError(403, 'forbidden', '只能操作自己的纪念日数据');
  }
  const copy: Record<string, unknown> = { ...body };
  delete copy['owner_id'];
  return copy;
}

/** today 查询/请求体参数：缺省用北京时间今天；出现必须是合法 YYYY-MM-DD。 */
function parseToday(raw: unknown): string {
  if (raw === undefined) return beijingToday();
  if (typeof raw !== 'string' || !isValidDateString(raw)) {
    throw new HttpError(400, 'invalid_query', 'today 需为 YYYY-MM-DD 格式的合法日期');
  }
  return raw;
}

function parseDays(raw: unknown): number {
  if (raw === undefined) return UPCOMING_DAYS_DEFAULT;
  if (typeof raw !== 'string' || !/^\d{1,5}$/.test(raw)) {
    throw new HttpError(400, 'invalid_query', `days 需为 1–${UPCOMING_DAYS_MAX} 的整数`);
  }
  const n = Number(raw);
  if (!Number.isInteger(n) || n < 1 || n > UPCOMING_DAYS_MAX) {
    throw new HttpError(400, 'invalid_query', `days 需为 1–${UPCOMING_DAYS_MAX} 的整数`);
  }
  return n;
}

function parseBoolFlag(raw: unknown, name: string, fallback: boolean): boolean {
  if (raw === undefined) return fallback;
  if (raw === '1' || raw === 'true') return true;
  if (raw === '0' || raw === 'false') return false;
  throw new HttpError(400, 'invalid_query', `${name} 只接受 1/0/true/false`);
}

function loadOwnRow(db: Db, idRaw: unknown, memberId: string): { row: AnniversaryRow; record: AnniversaryRecord } {
  if (typeof idRaw !== 'string' || idRaw.trim() === '') {
    throw new HttpError(400, 'invalid_id', '缺少纪念日 id');
  }
  ensureAnniversaryTables(db);
  const row = db
    .prepare(`SELECT * FROM anniversaries WHERE id = ? AND deleted_at IS NULL`)
    .get(idRaw.trim()) as AnniversaryRow | undefined;
  if (!row) throw new HttpError(404, 'not_found', '纪念日不存在或已删除');
  if (row.owner_id !== memberId) throw new HttpError(403, 'forbidden', '只能操作自己的纪念日');
  const record = rowToRecord(row);
  if (!record) throw new HttpError(500, 'corrupt_record', '纪念日记录已损坏，无法读取');
  return { row, record };
}

function asHttpError(e: unknown): never {
  if (e instanceof AnniversaryValidationError) throw new HttpError(400, e.code, e.message);
  throw e;
}

function withOwnerCheck(body: unknown, memberId: string): Record<string, unknown> {
  return stripBodyOwner(bodyObject(body), memberId);
}

export function registerAnniversaryRoutes(app: FastifyInstance): void {
  // -------------------------------------------------------------------------
  // 列表（本人全部未删除记录；原始记录，不含派生字段）
  // -------------------------------------------------------------------------
  app.get('/api/anniversaries', async (req) => {
    const db = getDb();
    const ownerId = resolveOwnerQuery(req.query, req.member.id);
    const q = queryObject(req.query);
    let records = listOwnRecords(db, ownerId);
    if (q['kind'] !== undefined) {
      let kind: string;
      try {
        kind = validateKind(q['kind']);
      } catch (e) {
        asHttpError(e);
      }
      records = records.filter((r) => r.kind === kind);
    }
    return { owner_id: ownerId, count: records.length, items: records };
  });

  // -------------------------------------------------------------------------
  // 即将到来 / 正数总览：服务端纯函数计算方向、下一次 occurrence、剩余天数、里程碑
  // -------------------------------------------------------------------------
  app.get('/api/anniversaries/upcoming', async (req) => {
    const db = getDb();
    const ownerId = resolveOwnerQuery(req.query, req.member.id);
    const q = queryObject(req.query);
    const today = parseToday(q['today']);
    const days = parseDays(q['days']);
    const computed: ComputedAnniversary[] = listOwnRecords(db, ownerId)
      .map((r) => computeAnniversary(r, today))
      .filter((c) => withinUpcomingWindow(c, days));
    const items = sortUpcoming(computed);
    return { today, days, owner_id: ownerId, count: items.length, items };
  });

  // -------------------------------------------------------------------------
  // 今日应提醒项（当天命中 + 提前 remind_days 命中；含里程碑提醒）
  // 默认不含已 ack 的 dedup_key；?include_acknowledged=1 可一并返回并标注 acknowledged。
  // -------------------------------------------------------------------------
  app.get('/api/anniversaries/reminders', async (req) => {
    const db = getDb();
    const ownerId = resolveOwnerQuery(req.query, req.member.id);
    const q = queryObject(req.query);
    const today = parseToday(q['today']);
    const includeAcknowledged = parseBoolFlag(q['include_acknowledged'], 'include_acknowledged', false);
    ensureAnniversaryTables(db);
    const records = listOwnRecords(db, ownerId);
    const due = buildReminders(records, today);
    const loggedRows = db
      .prepare(`SELECT dedup_key FROM anniversary_reminder_log WHERE owner_id = ?`)
      .all(ownerId) as Array<{ dedup_key: string }>;
    const logged = new Set(loggedRows.map((r) => r.dedup_key));
    const all = due.map((r) => ({ ...r, acknowledged: logged.has(r.dedup_key) }));
    const items = includeAcknowledged ? all : all.filter((r) => !r.acknowledged);
    return {
      today,
      owner_id: ownerId,
      count: items.length,
      due_count: all.length,
      acknowledged_count: all.filter((r) => r.acknowledged).length,
      items,
    };
  });

  // -------------------------------------------------------------------------
  // 记录「已在 App 内展示/提醒」：写入 anniversary_reminder_log（幂等）
  // 仅接受今天确实命中的 dedup_key，且必须是本人的条目（owner 隔离）。
  // -------------------------------------------------------------------------
  app.post('/api/anniversaries/reminders/ack', async (req) => {
    const db = getDb();
    const memberId = req.member.id;
    const raw = bodyObject(req.body);
    if (Object.prototype.hasOwnProperty.call(raw, 'owner_id') && raw['owner_id'] !== memberId) {
      throw new HttpError(403, 'forbidden', '只能操作自己的纪念日数据');
    }
    const allowed = new Set(['dedup_key', 'dedup_keys', 'today', 'owner_id']);
    for (const key of Object.keys(raw)) {
      if (!allowed.has(key)) throw new HttpError(400, 'unknown_field', `不支持的字段：${key}`);
    }
    const today = parseToday(raw['today']);
    const keys: string[] = [];
    if (raw['dedup_key'] !== undefined) {
      if (typeof raw['dedup_key'] !== 'string' || raw['dedup_key'].length === 0) {
        throw new HttpError(400, 'invalid_dedup_key', 'dedup_key 必须是非空字符串');
      }
      keys.push(raw['dedup_key']);
    }
    if (raw['dedup_keys'] !== undefined) {
      if (!Array.isArray(raw['dedup_keys']) || raw['dedup_keys'].length === 0 || raw['dedup_keys'].length > 100) {
        throw new HttpError(400, 'invalid_dedup_keys', 'dedup_keys 需为 1–100 项的字符串数组');
      }
      for (const k of raw['dedup_keys']) {
        if (typeof k !== 'string' || k.length === 0) {
          throw new HttpError(400, 'invalid_dedup_keys', 'dedup_keys 每项必须是非空字符串');
        }
        keys.push(k);
      }
    }
    if (keys.length === 0) {
      throw new HttpError(400, 'invalid_dedup_key', '需提供 dedup_key 或 dedup_keys');
    }
    const uniqueKeys = [...new Set(keys)];

    ensureAnniversaryTables(db);
    const records = listOwnRecords(db, memberId);
    const dueMap = new Map(buildReminders(records, today).map((r) => [r.dedup_key, r]));
    for (const k of uniqueKeys) {
      if (!dueMap.has(k)) {
        throw new HttpError(400, 'invalid_dedup_key', `dedup_key 不是今天（${today}）应提醒的条目：${k}`);
      }
    }
    const ts = nowIsoSafe();
    const insert = db.prepare(`
      INSERT OR IGNORE INTO anniversary_reminder_log
        (owner_id, dedup_key, anniversary_id, reminder_type, occurrence_date, days_before, logged_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `);
    let newlyLogged = 0;
    db.transaction(() => {
      for (const k of uniqueKeys) {
        const r = dueMap.get(k);
        if (!r) continue;
        const info = insert.run(
          memberId,
          r.dedup_key,
          r.anniversary_id,
          r.reminder_type,
          r.occurrence_date,
          r.days_before,
          ts,
        );
        newlyLogged += info.changes;
      }
    })();
    return {
      ok: true,
      today,
      owner_id: memberId,
      acknowledged: uniqueKeys.length,
      newly_logged: newlyLogged,
      dedup_keys: uniqueKeys,
    };
  });

  // -------------------------------------------------------------------------
  // 单条
  // -------------------------------------------------------------------------
  app.get('/api/anniversaries/:id', async (req) => {
    const db = getDb();
    const { record } = loadOwnRow(db, (req.params as Record<string, unknown>)['id'], req.member.id);
    return { item: record };
  });

  // -------------------------------------------------------------------------
  // 创建
  // -------------------------------------------------------------------------
  app.post('/api/anniversaries', async (req, reply) => {
    const db = getDb();
    const body = withOwnerCheck(req.body, req.member.id);
    let input;
    try {
      input = validateCreateInput(body, { today: beijingToday() });
    } catch (e) {
      asHttpError(e);
    }
    ensureAnniversaryTables(db);
    const ts = nowIsoSafe();
    const id = randomUUID();
    db.prepare(`
      INSERT INTO anniversaries
        (id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at, deleted_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
    `).run(
      id,
      req.member.id,
      input.title,
      input.kind,
      input.target_date,
      input.repeat_rule,
      input.calendar_type,
      JSON.stringify(input.remind_days),
      JSON.stringify(input.milestones),
      input.note,
      ts,
      ts,
    );
    const { record } = loadOwnRow(db, id, req.member.id);
    return reply.code(201).send({ item: record });
  });

  // -------------------------------------------------------------------------
  // 更新（PUT / PATCH 等价，局部更新）
  // -------------------------------------------------------------------------
  const updateHandler = async (req: { params: unknown; body: unknown; member: { id: string } }) => {
    const db = getDb();
    const memberId = req.member.id;
    const { record: existing } = loadOwnRow(db, (req.params as Record<string, unknown>)['id'], memberId);
    const body = withOwnerCheck(req.body, memberId);
    let patch;
    try {
      patch = validateUpdateInput(body, { existing, today: beijingToday() });
    } catch (e) {
      asHttpError(e);
    }
    const merged = { ...existing, ...patch } as AnniversaryRecord;
    const ts = nowIsoSafe();
    const info = db
      .prepare(`
        UPDATE anniversaries
           SET title = ?, kind = ?, target_date = ?, repeat_rule = ?, calendar_type = ?,
               remind_days = ?, milestones = ?, note = ?, updated_at = ?
         WHERE id = ? AND owner_id = ? AND deleted_at IS NULL
      `)
      .run(
        merged.title,
        merged.kind,
        merged.target_date,
        merged.repeat_rule,
        merged.calendar_type,
        JSON.stringify(merged.remind_days),
        JSON.stringify(merged.milestones),
        merged.note,
        ts,
        existing.id,
        memberId,
      );
    if (info.changes === 0) throw new HttpError(404, 'not_found', '纪念日不存在或已删除');
    const { record } = loadOwnRow(db, existing.id, memberId);
    return { item: record };
  };
  app.put('/api/anniversaries/:id', updateHandler);
  app.patch('/api/anniversaries/:id', updateHandler);

  // -------------------------------------------------------------------------
  // 删除（软删；本人记录；重复删除 404）
  // -------------------------------------------------------------------------
  app.delete('/api/anniversaries/:id', async (req) => {
    const db = getDb();
    const { record } = loadOwnRow(db, (req.params as Record<string, unknown>)['id'], req.member.id);
    const ts = nowIsoSafe();
    db.prepare(`UPDATE anniversaries SET deleted_at = ?, updated_at = ? WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).run(
      ts,
      ts,
      record.id,
      req.member.id,
    );
    return { ok: true, id: record.id };
  });

  // -------------------------------------------------------------------------
  // 分享卡片摘要（纯文本 + JSON；不生成图片）
  // -------------------------------------------------------------------------
  app.post('/api/anniversaries/:id/share-card', async (req) => {
    const db = getDb();
    const { record } = loadOwnRow(db, (req.params as Record<string, unknown>)['id'], req.member.id);
    const body = withOwnerCheck(req.body, req.member.id);
    for (const key of Object.keys(body)) {
      if (key !== 'today') throw new HttpError(400, 'unknown_field', `不支持的字段：${key}`);
    }
    const today = parseToday(body['today']);
    const result = buildShareCard(record, today);
    return { id: record.id, generated_for: result.generated_for, card: result.card, text: result.text };
  });
}
