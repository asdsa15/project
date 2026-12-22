import { randomUUID } from 'node:crypto';
import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import type { ResourceDef } from './resources.js';
import {
  RESOURCES, allColumns, parsePkValue, pkColumns, validateInput,
  FAMILY_MESSAGE_SERVER_MANAGED_FIELDS, normalizeMentionsJson, decorateFamilyMessageRow, decorateFamilyMessageRows,
} from './resources.js';
import { publishAfterCommit, familyMessageEvent } from './event-bus.js';
import { autoCategorizeTransactionRow, learnRuleFromCorrection } from './txn-rules.js';
import { shanghaiToday } from './recurring.js';
import { isTripVisibleToMember, tripChildVisibilityWhere, tripVisibilityWhere } from './trip-visibility.js';
import { applyTripPermissionChange, bumpPermVersions } from './perm-versions.js';

export function validDay(day: string): boolean {
  return /^\d{4}-\d\d-\d\d$/.test(day) && Number.isFinite(Date.parse(day))
    && new Date(day).toISOString().slice(0, 10) === day;
}

export class HttpError extends Error {
  constructor(
    public statusCode: number,
    public code: string,
    message: string,
    /** 附加错误载荷（如 409 冲突时附带当前 row） */
    public extra?: Record<string, unknown>,
  ) {
    super(message);
  }
}

/** 生成按成员身份过滤的 WHERE 片段与参数（方案 4.2 规范 5：服务端强制过滤） */
export function visibilityClause(def: ResourceDef, member: Member): { sql: string; params: unknown[] } {
  // v1.7 + P0：行程与子表（同行/回忆）的可见性统一来自 lib/trip-visibility.ts（与 AI 上下文、媒体授权共用同一规则）
  if (def.table === 'trips') return tripVisibilityWhere(member.id);
  if (def.table === 'trip_participants' || def.table === 'trip_memories') {
    return tripChildVisibilityWhere(member.id);
  }
  switch (def.visibility) {
    case 'shared':
      return { sql: '1=1', params: [] };
    case 'server':
      // 服务器生成的按成员隔离资源（如每日简报）：只返回当前成员自己的行
      return { sql: 'owner_id = ?', params: [member.id] };
    case 'owner_write_family_read':
      return { sql: '1=1', params: [] };
    case 'private':
      return { sql: 'owner_id = ?', params: [member.id] };
    case 'hybrid':
      // 私有行 + 共享事件行（owner_id 为空，全家可见）
      return { sql: '(owner_id = ? OR owner_id IS NULL)', params: [member.id] };
  }
}

export type ListOptions = {
  since?: string | undefined;
  offset?: number;
  limit?: number | undefined;
  includeDeleted?: boolean | undefined;
  /** 新协议：keyset 游标（上一页 next_cursor）或起始序号 after_seq 二选一 */
  cursor?: string | undefined;
  afterSeq?: number | undefined;
};

export type ListResult = {
  rows: Record<string, unknown>[];
  /** 旧协议：最后一行 updated_at；新协议：等同 next_cursor */
  cursor: string | null;
  next_cursor?: string | null;
  has_more?: boolean;
  mode?: 'legacy' | 'keyset';
  /** 当前全局同步序号（sync_counter.value）；客户端整批成功后把它保存为下次的 after_seq */
  next_seq: number;
};

/** 当前全局同步序号（sync_counter.value）；表/计数行缺失时为 0。 */
export function currentSyncSeq(): number {
  const row = getDb()
    .prepare(`SELECT COALESCE((SELECT value FROM sync_counter WHERE id = 1), 0) AS v`)
    .get() as { v: number } | undefined;
  return Number(row?.v ?? 0);
}

/** 新协议游标：不透明字符串，编码 (resource, change_seq, 主键值)。 */
export function encodeSyncCursor(resource: string, seq: number, pkVals: readonly unknown[]): string {
  return 'v1.' + Buffer.from(JSON.stringify([resource, seq, ...pkVals]), 'utf8').toString('base64url');
}

export function decodeSyncCursor(cursor: string, resource: string): { seq: number; pkVals: unknown[] } {
  if (!cursor.startsWith('v1.')) {
    throw new HttpError(400, 'invalid_cursor', '游标格式无效，请使用服务端返回的 next_cursor 原样回传');
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(Buffer.from(cursor.slice(3), 'base64url').toString('utf8'));
  } catch {
    throw new HttpError(400, 'invalid_cursor', '游标无法解析');
  }
  if (!Array.isArray(parsed) || parsed.length < 2 || typeof parsed[0] !== 'string'
      || typeof parsed[1] !== 'number' || !Number.isFinite(parsed[1]) || parsed[1] < 0) {
    throw new HttpError(400, 'invalid_cursor', '游标内容无效');
  }
  if (parsed[0] !== resource) {
    throw new HttpError(400, 'invalid_cursor', `游标属于其他资源（${parsed[0]}），不能用于 ${resource}`);
  }
  return { seq: parsed[1], pkVals: parsed.slice(2) };
}

export function listRows(
  def: ResourceDef,
  member: Member,
  opts: ListOptions = {},
): ListResult {
  const db = getDb();
  const vis = visibilityClause(def, member);

  // 新协议：按 (change_seq ASC, 主键 ASC) keyset 稳定推进，包含软删除行（带 deleted_at）。
  // 快照语义：以每行读取时的 change_seq 推进；翻页期间对「尚未读到」的行做更新/软删会把它
  // 推进到更大序号（旧位置不再返回，后续页以新版本出现一次）；对「已读过」的行再次修改会
  // 排到下一页之后、不会造成重复，但本次遍历拿到的是旧版本，下一次增量同步会补拉到新版本。
  if (opts.cursor !== undefined || opts.afterSeq !== undefined) {
    const limit = Math.min(Math.max(opts.limit ?? 2000, 1), 2000);
    const pkCols = pkColumns(def);
    const cols = [...allColumns(def), 'change_seq'].join(', ');
    const where: string[] = [vis.sql];
    const params: unknown[] = [...vis.params];

    if (opts.cursor !== undefined) {
      const { seq, pkVals } = decodeSyncCursor(opts.cursor, def.path);
      if (pkVals.length !== pkCols.length) {
        throw new HttpError(400, 'invalid_cursor', '游标主键段数量与资源不匹配');
      }
      where.push(`(change_seq, ${pkCols.map((c) => `"${c}"`).join(', ')}) > (${Array.from({ length: pkCols.length + 1 }, () => '?').join(', ')})`);
      params.push(seq, ...pkVals.map((v) => (v === null || v === undefined ? '' : String(v))));
    } else {
      where.push('change_seq > ?');
      params.push(opts.afterSeq ?? 0);
    }

    const fetched = db
      .prepare(
        `SELECT ${cols} FROM ${def.table} WHERE ${where.join(' AND ')} ORDER BY change_seq ASC, ${pkCols.map((c) => `"${c}"`).join(', ')} ASC LIMIT ?`,
      )
      .all(...params, limit + 1) as Record<string, unknown>[];

    const hasMore = fetched.length > limit;
    const rows = hasMore ? fetched.slice(0, limit) : fetched;
    // v1.9 §4.3 C4：family_messages 读取时补充 mentions / reply_to 占位 / linked_status（只修饰响应，不落库）
    const outRows = def.table === 'family_messages' ? decorateFamilyMessageRows(db, rows, member) : rows;
    const last = rows.at(-1);
    const nextCursor = last
      ? encodeSyncCursor(def.path, Number(last['change_seq']), pkCols.map((c) => last[c]))
      : null;
    return {
      rows: outRows,
      cursor: nextCursor,
      next_cursor: nextCursor,
      has_more: hasMore,
      mode: 'keyset',
      next_seq: currentSyncSeq(),
    };
  }

  const where: string[] = [vis.sql];
  const params: unknown[] = [...vis.params];

  if (opts.since) {
    where.push('updated_at > ?');
    params.push(opts.since);
  }
  if (!opts.includeDeleted) {
    where.push('deleted_at IS NULL');
  }

  // 默认一页取满上限 2000（此前默认 500，增量同步/导出不传 limit 时会静默截断）
  const limit = Math.min(Math.max(opts.limit ?? 2000, 1), 2000);
  const cols = allColumns(def).join(', ');
  const order = def.orderBy ? `${def.orderBy}` : 'updated_at ASC';

  // 增量同步时按 updated_at 升序返回，保证游标单调推进
  const orderClause = [opts.since ? 'updated_at ASC' : order, ...pkColumns(def)].join(', ');

  const rows = db
    .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${where.join(' AND ')} ORDER BY ${orderClause} LIMIT ? OFFSET ?`)
    .all(...params, limit, opts.offset ?? 0) as Record<string, unknown>[];

  const last = rows.at(-1);
  const cursor = last && typeof last['updated_at'] === 'string' ? last['updated_at'] : null;

  // v1.9 §4.3 C4：family_messages 读取时补充 mentions / reply_to 占位 / linked_status（只修饰响应，不落库）
  const outRows = def.table === 'family_messages' ? decorateFamilyMessageRows(db, rows, member) : rows;
  return { rows: outRows, cursor, next_cursor: null, has_more: false, mode: 'legacy', next_seq: currentSyncSeq() };
}

/** 单条读取：同样按可见性过滤，越权一律 404（不泄露存在性） */
export function findRow(
  def: ResourceDef,
  member: Member,
  id: string,
): Record<string, unknown> {
  const db = getDb();
  const pkCols = pkColumns(def);

  let pkVals: unknown[];
  try {
    pkVals = parsePkValue(def, id);
  } catch (err) {
    throw new HttpError(400, 'invalid', err instanceof Error ? err.message : String(err));
  }

  const vis = visibilityClause(def, member);
  const cols = allColumns(def).join(', ');
  const row = db
    .prepare(
      `SELECT ${cols} FROM ${def.table} WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')} AND ${vis.sql}`,
    )
    .get(...pkVals, ...vis.params) as Record<string, unknown> | undefined;

  if (!row) throw new HttpError(404, 'not_found', '记录不存在或无权访问');
  // v1.9 §4.3 C4：消息单条读取同样带 mentions / reply_to 占位 / linked_status
  if (def.table === 'family_messages') return decorateFamilyMessageRow(db, row, member);
  return row;
}

function validateOwnerForWrite(def: ResourceDef, member: Member, input: Record<string, unknown>): void {
  const declared = input['owner_id'];

  if (def.visibility === 'private' || def.visibility === 'owner_write_family_read') {
    // 私有表 / 本人写家人读表：owner_id 必须是自己，服务端强制覆写并拒绝越权
    if (declared !== undefined && declared !== null && declared !== member.id) {
      throw new HttpError(403, 'forbidden', `不允许写入他人数据（owner_id 应为 ${member.id}）`);
    }
    input['owner_id'] = member.id;
    return;
  }

  if (def.visibility === 'hybrid') {
    // 混合表（todos）：默认归创建者本人私有；
    // 仅 auto_* 来源（规则引擎生成的共享事件待办）或 admin 显式指定才写 owner_id = NULL。
    const sourceType = String(input['source_type'] ?? 'manual');
    const isAuto = sourceType.startsWith('auto_');
    const explicitlyNull = 'owner_id' in input && input['owner_id'] === null;

    if (explicitlyNull) {
      // 显式请求"全家共享"：只有自动规则或 admin 可以
      if (!isAuto && member.role !== 'admin') {
        throw new HttpError(403, 'forbidden', '普通成员不能创建全家共享待办（owner_id 不能为空）');
      }
      input['owner_id'] = null;
      return;
    }

    if (declared === undefined) {
      // 未声明归属：自动规则 → 共享；其余 → 本人私有（防普通成员借空 owner_id 绕过隔离）
      input['owner_id'] = isAuto ? null : member.id;
      return;
    }

    if (declared === member.id) {
      input['owner_id'] = declared;
      return;
    }

    if (member.role === 'admin') {
      input['owner_id'] = declared;
      return;
    }

    throw new HttpError(403, 'forbidden', '不允许写入他人待办');
  }

  if (def.visibility === 'shared') {
    // 共享表：owner_id 是"记录人留痕"，强制为本人，防止冒名
    if (declared !== undefined && declared !== null && declared !== member.id && member.role !== 'admin') {
      throw new HttpError(403, 'forbidden', '不允许以他人名义记录共享数据');
    }
    if (def.fields.includes('owner_id')) {
      input['owner_id'] = declared ?? member.id;
    }
    if (def.table === 'family_messages') {
      input['author_name'] = member.name;
    }
  }
}

export type UpsertResult = { id: string; action: 'inserted' | 'updated'; updated_at: string; row?: Record<string, unknown> };

// ===========================================================================
// v1.7 资源特殊行为：trips / messages / trip-participants / trip-memories
// ===========================================================================

function fetchFullRow(def: ResourceDef, pkVals: readonly unknown[]): Record<string, unknown> {
  const pkCols = pkColumns(def);
  const cols = allColumns(def).join(', ');
  const row = getDb()
    .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`)
    .get(...pkVals) as Record<string, unknown> | undefined;
  return row ?? {};
}

function getTripRow(tripId: string): Record<string, unknown> | undefined {
  return getDb().prepare(`SELECT * FROM trips WHERE id = ?`).get(tripId) as Record<string, unknown> | undefined;
}

/** 行级可见性：self 行程对家人和 admin 都不可见；family 或历史未标记（visibility 空/owner_id 为空）全员可见。 */
function tripRowVisible(member: Member, trip: Record<string, unknown>): boolean {
  return isTripVisibleToMember(member.id, { visibility: trip['visibility'], owner_id: trip['owner_id'] });
}

/** 行程 owner/admin（或 owner_id 为空的历史行程的任意成员）可管理整条行程及其同行关系。 */
function canManageTrip(member: Member, trip: Record<string, unknown>): boolean {
  const owner = trip['owner_id'];
  if (owner === null || owner === undefined) return true;
  return owner === member.id || member.role === 'admin';
}

function parseCompanionIds(raw: unknown): string[] {
  let arr: unknown = raw;
  if (typeof raw === 'string') {
    try {
      arr = JSON.parse(raw);
    } catch {
      throw new HttpError(400, 'invalid', 'companion_ids_json 必须是合法的 JSON 数组');
    }
  }
  if (!Array.isArray(arr)) throw new HttpError(400, 'invalid', 'companion_ids_json 必须是成员 id 数组');
  const out: string[] = [];
  for (const v of arr) {
    if (typeof v !== 'string' || v.trim() === '') throw new HttpError(400, 'invalid', 'companion_ids_json 只能包含成员 id 字符串');
    if (!out.includes(v)) out.push(v);
  }
  return out;
}

function assertMembersExist(ids: readonly string[]): void {
  if (ids.length === 0) return;
  const db = getDb();
  const ph = ids.map(() => '?').join(', ');
  const rows = db.prepare(`SELECT id FROM members WHERE id IN (${ph}) AND deleted_at IS NULL`).all(...ids) as Array<{ id: string }>;
  const found = new Set(rows.map((r) => r.id));
  const missing = ids.filter((id) => !found.has(id));
  if (missing.length > 0) throw new HttpError(400, 'invalid', `同行成员不存在：${missing.join(', ')}`);
}

/** 把 companion_ids_json 同步到 trip_participants：新增确认行、移除软删、已存在行保留 status/hidden。 */
function syncTripParticipants(tripId: string, ids: readonly string[], actorId: string, ts: string): void {
  const db = getDb();
  const rows = db
    .prepare(`SELECT member_id, deleted_at FROM trip_participants WHERE trip_id = ?`)
    .all(tripId) as Array<{ member_id: string; deleted_at: string | null }>;
  const byId = new Map(rows.map((r) => [r.member_id, r]));
  for (const r of rows) {
    if (!ids.includes(r.member_id) && (r.deleted_at === null || r.deleted_at === undefined)) {
      db.prepare(`UPDATE trip_participants SET deleted_at = ?, updated_at = ? WHERE trip_id = ? AND member_id = ?`)
        .run(ts, ts, tripId, r.member_id);
    }
  }
  for (const id of ids) {
    const ex = byId.get(id);
    if (!ex) {
      db.prepare(
        `INSERT INTO trip_participants (trip_id, member_id, status, hidden, updated_by, created_at, updated_at) VALUES (?, ?, 'confirmed', 0, ?, ?, ?)`,
      ).run(tripId, id, actorId, ts, ts);
    } else if (ex.deleted_at !== null && ex.deleted_at !== undefined) {
      // 曾被移除的成员重新加入：复活原行，保留 status/hidden
      db.prepare(`UPDATE trip_participants SET deleted_at = NULL, updated_by = ?, updated_at = ? WHERE trip_id = ? AND member_id = ?`)
        .run(actorId, ts, tripId, id);
    }
    // 已存在且活跃的行：保留 status/hidden，不做无谓变更
  }
}

function upsertTrip(def: ResourceDef, member: Member, input: Record<string, unknown>): UpsertResult {
  const db = getDb();
  const rawId = input['id'];
  if (typeof rawId !== 'string' || rawId.length === 0) throw new HttpError(400, 'invalid', '缺少 id（客户端生成的 UUID）');
  const id = rawId;
  const ts = nowIso();
  const existing = getTripRow(id);

  // companion_ids_json 接受 JSON 数组字符串或 List；先解析并校验成员存在性
  let companions: string[] | null = null;
  if ('companion_ids_json' in input) {
    companions = parseCompanionIds(input['companion_ids_json']);
    assertMembersExist(companions);
  }

  if (existing) {
    // 可见性：self 行程对家人和 admin 都不可见 → 404（不泄露存在性）
    if (!tripRowVisible(member, existing)) throw new HttpError(404, 'not_found', '记录不存在或无权访问');
    // 编辑权限：已有 owner 的行仅 owner/admin；历史未归属行任何成员可改
    if (!canManageTrip(member, existing)) throw new HttpError(403, 'forbidden', '仅行程创建者或管理员可修改该行程');

    // P0：乐观锁强校验。服务端已有非空 rev 时，输入缺失 / 为空 / 非整数 / 不相等一律 409 rev_conflict
    // （阻断不带 rev 的旧端或请求静默覆盖他人新版本与可见范围）；仅 rev 完全相等才允许更新。
    const rawExistingRev = existing['rev'];
    const serverHasRev = rawExistingRev !== null && rawExistingRev !== undefined && String(rawExistingRev).trim() !== '';
    const currentRev = serverHasRev ? Number(rawExistingRev) : 1;
    if (serverHasRev) {
      const rawClientRev = input['rev'];
      const clientRevMissing =
        !('rev' in input) || rawClientRev === undefined || rawClientRev === null || String(rawClientRev).trim() === '';
      if (clientRevMissing) {
        throw new HttpError(409, 'rev_conflict', '缺少修订号（rev），行程可能已被其他成员修改，请刷新后重试', {
          row: { ...existing },
          reason: 'rev_required',
        });
      }
      const clientRev = Number(rawClientRev);
      if (!Number.isFinite(currentRev) || !Number.isFinite(clientRev) || !Number.isInteger(clientRev) || clientRev !== currentRev) {
        throw new HttpError(409, 'rev_conflict', '行程已被其他成员修改，请刷新后重试', { row: { ...existing } });
      }
    }

    const updateProblems = validateInput(def, input, { requireAll: false });
    if (updateProblems.length > 0) throw new HttpError(400, 'invalid', updateProblems.join('; '));

    db.transaction(() => {
      const settable = def.fields.filter((f) => f in input && f !== 'owner_id' && f !== 'rev' && f !== 'companion_ids_json');
      const sets: string[] = settable.map((f) => `${f} = ?`);
      const values: unknown[] = [];
      for (const f of settable) {
        let v = input[f];
        // 普通编辑缺少范围字段时沿用原值
        if (f === 'visibility' && (v === undefined || v === null || v === '')) v = existing['visibility'] ?? 'family';
        values.push(normalize(v));
      }
      if (companions !== null) {
        sets.push('companion_ids_json = ?');
        values.push(JSON.stringify(companions));
      }
      sets.push('rev = ?');
      values.push(currentRev + 1);
      db.prepare(`UPDATE trips SET ${sets.join(', ')}, updated_at = ? WHERE id = ?`).run(...values, ts, id);
      // 能走到这里的都是 owner/admin 或历史行编辑者；同步同行关系
      if (companions !== null) syncTripParticipants(id, companions, member.id, ts);
      // 权限版本号（§4.3）：仅当 visibility / owner_id 相对旧行发生变化时全员（含操作者）trips 版本 +1；
      // 与上面的 UPDATE 处于同一事务，写入失败回滚时版本不变。
      applyTripPermissionChange(db, existing, getTripRow(id));
    })();

    return { id, action: 'updated', updated_at: ts, row: fetchFullRow(def, [id]) };
  }

  // 新建：owner_id 强制当前成员，rev=1，visibility 缺省 family
  const problems = validateInput(def, input);
  if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
  const visibility = input['visibility'] === undefined || input['visibility'] === null || input['visibility'] === ''
    ? 'family'
    : input['visibility'];
  db.transaction(() => {
    const fields: string[] = [];
    const vals: unknown[] = [];
    for (const f of def.fields) {
      if (f === 'owner_id' || f === 'rev' || f === 'companion_ids_json') continue;
      if (f === 'visibility') {
        fields.push(f);
        vals.push(normalize(visibility));
        continue;
      }
      if (f in input) {
        fields.push(f);
        vals.push(normalize(input[f]));
      }
    }
    fields.push('owner_id', 'rev', 'companion_ids_json', 'created_at', 'updated_at');
    vals.push(member.id, 1, JSON.stringify(companions ?? []), typeof input['created_at'] === 'string' ? input['created_at'] : ts, ts);
    try {
      db.prepare(`INSERT INTO trips (id, ${fields.join(', ')}) VALUES (?, ${fields.map(() => '?').join(', ')})`).run(id, ...vals);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg.includes('UNIQUE')) throw new HttpError(409, 'conflict', `唯一约束冲突：${msg}`);
      throw new HttpError(400, 'invalid', `写入失败：${msg}`);
    }
    if (companions !== null && companions.length > 0) syncTripParticipants(id, companions, member.id, ts);
  })();
  return { id, action: 'inserted', updated_at: ts, row: fetchFullRow(def, [id]) };
}

function nextMessageSeq(): number {
  const db = getDb();
  db.prepare(`UPDATE message_seq_counter SET value = value + 1 WHERE id = 1`).run();
  const r = db.prepare(`SELECT value FROM message_seq_counter WHERE id = 1`).get() as { value: number } | undefined;
  return Number(r?.value ?? 0);
}

/** v1.9 §4.3 C4：从 push 输入里抽取并规范化 mentions（接受 mentions 数组 或 mentions_json JSON 字符串）。未传返回 undefined。 */
function extractMentionsJson(input: Record<string, unknown>): string | undefined {
  const hasAlias = 'mentions' in input && input['mentions'] !== undefined;
  const hasJson = 'mentions_json' in input && input['mentions_json'] !== undefined;
  if (!hasAlias && !hasJson) return undefined;
  const raw = hasAlias ? input['mentions'] : input['mentions_json'];
  try {
    return normalizeMentionsJson(raw);
  } catch (err) {
    throw new HttpError(400, 'invalid_mentions', err instanceof Error ? err.message : String(err));
  }
}

/** v1.9 §4.3 C4：校验 reply_to_id。空 → null；否则必须指向一条已存在的消息（已软删的也接受，读取时显示「原消息不可用」占位）。 */
function normalizeReplyToId(input: Record<string, unknown>, selfId: string): string | null {
  const raw = input['reply_to_id'];
  if (raw === undefined || raw === null || raw === '') return null;
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_reply_target', 'reply_to_id 必须是消息 id 字符串');
  const target = raw.trim();
  if (target.length === 0) return null;
  if (target.length > 200) throw new HttpError(400, 'invalid_reply_target', 'reply_to_id 过长');
  if (target === selfId) throw new HttpError(400, 'invalid_reply_target', '不能引用自己');
  const row = getDb().prepare('SELECT id FROM family_messages WHERE id = ?').get(target) as { id: string } | undefined;
  if (!row) throw new HttpError(400, 'invalid_reply_target', '被引用的消息不存在');
  return target;
}

function upsertMessage(def: ResourceDef, member: Member, input: Record<string, unknown>): UpsertResult {
  const db = getDb();
  const ts = nowIso();
  const rawId = input['id'];
  const id = typeof rawId === 'string' && rawId.length > 0 ? rawId : randomUUID();
  const existing = db
    .prepare(`SELECT ${allColumns(def).join(', ')} FROM family_messages WHERE id = ?`)
    .get(id) as Record<string, unknown> | undefined;
  const isAdmin = member.role === 'admin';

  // v1.9 §4.3 C4：mentions 规范化（默认 '[]'）；linked_entity_type / linked_entity_id 为服务端托管字段，
  // push 传入一律忽略（只由 POST /api/family/chat/messages/:id/convert 写入）。
  const mentionsJson = extractMentionsJson(input);
  const src: Record<string, unknown> = { ...input };
  delete src['mentions'];
  for (const k of FAMILY_MESSAGE_SERVER_MANAGED_FIELDS) delete src[k];

  if (!existing) {
    // 新建：id 用客户端 UUID（无则服务端生成）；owner_id/author_name/seq/created_at 由服务端绑定
    if (mentionsJson !== undefined) src['mentions_json'] = mentionsJson;
    else delete src['mentions_json'];
    const problems = validateInput(def, src);
    if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
    const pinned = normalizeFlag(src['is_pinned']) ? 1 : 0;
    const replyToId = normalizeReplyToId(src, id);
    try {
      db.transaction(() => {
        const seq = nextMessageSeq();
        db.prepare(
          `INSERT INTO family_messages (id, owner_id, author_name, content, image_url, is_pinned, pinned_by, pinned_at, edited_at, seq, created_at, updated_at, reply_to_id, mentions_json, linked_entity_type, linked_entity_id)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, NULL, NULL)`,
        ).run(
          id,
          member.id,
          member.name,
          normalize(src['content']),
          src['image_url'] === undefined ? null : normalize(src['image_url']),
          pinned,
          pinned ? member.id : null,
          pinned ? ts : null,
          seq,
          ts,
          ts,
          replyToId,
          mentionsJson ?? '[]',
        );
        // 事件在事务内入队，db.transaction 提交成功后由 event-bus 统一派发（回滚则丢弃）
        publishAfterCommit(db, familyMessageEvent(fetchFullRow(def, [id]), 'created'));
      })();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg.includes('UNIQUE')) throw new HttpError(409, 'conflict', `唯一约束冲突：${msg}`);
      throw new HttpError(400, 'invalid', `写入失败：${msg}`);
    }
    return { id, action: 'inserted', updated_at: ts, row: decorateFamilyMessageRow(db, fetchFullRow(def, [id]), member) };
  }

  const isOwner = existing['owner_id'] === member.id;

  if (!isOwner && !isAdmin) {
    // 非 owner（且非 admin）只允许写 is_pinned；不得改内容/图片/删除
    if ('content' in input || 'image_url' in input) {
      throw new HttpError(403, 'forbidden', '非作者只能置顶消息，不能修改内容或图片');
    }
    if (!('is_pinned' in input)) {
      // 无可写字段：幂等返回当前行，不改变作者/内容/seq/created_at
      return { id, action: 'updated', updated_at: String(existing['updated_at']), row: decorateFamilyMessageRow(db, existing, member) };
    }
    const pinned = normalizeFlag(src['is_pinned']) ? 1 : 0;
    const wasPinned = normalizeFlag(existing['is_pinned']) ? 1 : 0;
    db.transaction(() => {
      db.prepare(
        `UPDATE family_messages SET is_pinned = ?, pinned_by = ?, pinned_at = ?, updated_at = ? WHERE id = ?`,
      ).run(pinned, pinned ? member.id : null, pinned ? ts : null, ts, id);
      if (pinned !== wasPinned) {
        publishAfterCommit(db, familyMessageEvent(fetchFullRow(def, [id]), pinned ? 'pinned' : 'unpinned'));
      }
    })();
    return { id, action: 'updated', updated_at: ts, row: decorateFamilyMessageRow(db, fetchFullRow(def, [id]), member) };
  }

  // owner / admin：owner_id/author_name/seq/created_at/reply_to_id/linked_entity_* 永不被 payload 覆盖
  const sets: string[] = [];
  const vals: unknown[] = [];
  let edited = false;
  let mentionsChanged = false;
  let pinnedChange: 'pinned' | 'unpinned' | null = null;
  if ('content' in input) {
    const nextContent = normalize(input['content']);
    if (nextContent !== existing['content']) edited = true;
    sets.push('content = ?');
    vals.push(nextContent);
  }
  if ('image_url' in input) {
    const nextImage = normalize(input['image_url']);
    if (nextImage !== existing['image_url']) edited = true;
    sets.push('image_url = ?');
    vals.push(nextImage);
  }
  if ('is_pinned' in input) {
    const pinned = normalizeFlag(src['is_pinned']) ? 1 : 0;
    const wasPinned = normalizeFlag(existing['is_pinned']) ? 1 : 0;
    if (pinned !== wasPinned) pinnedChange = pinned ? 'pinned' : 'unpinned';
    sets.push('is_pinned = ?', 'pinned_by = ?', 'pinned_at = ?');
    vals.push(pinned, pinned ? member.id : null, pinned ? ts : null);
  }
  if (mentionsJson !== undefined) {
    if (mentionsJson !== String(existing['mentions_json'] ?? '[]')) mentionsChanged = true;
    sets.push('mentions_json = ?');
    vals.push(mentionsJson);
  }
  if (edited) {
    sets.push('edited_at = ?');
    vals.push(ts);
  }
  if (sets.length > 0) {
    db.transaction(() => {
      db.prepare(`UPDATE family_messages SET ${sets.join(', ')}, updated_at = ? WHERE id = ?`).run(...vals, ts, id);
      const fresh = fetchFullRow(def, [id]);
      if (pinnedChange !== null) {
        publishAfterCommit(db, familyMessageEvent(fresh, pinnedChange));
        if (edited) publishAfterCommit(db, familyMessageEvent(fresh, 'edited'));
      } else if (edited || mentionsChanged) {
        publishAfterCommit(db, familyMessageEvent(fresh, 'edited'));
      }
    })();
  }
  return { id, action: 'updated', updated_at: ts, row: decorateFamilyMessageRow(db, fetchFullRow(def, [id]), member) };
}

function upsertTripParticipant(def: ResourceDef, member: Member, input: Record<string, unknown>): UpsertResult {
  const db = getDb();
  const tripId = input['trip_id'];
  const memberId = input['member_id'];
  if (typeof tripId !== 'string' || tripId.length === 0) throw new HttpError(400, 'invalid', '缺少主键字段 trip_id');
  if (typeof memberId !== 'string' || memberId.length === 0) throw new HttpError(400, 'invalid', '缺少主键字段 member_id');
  const trip = getTripRow(tripId);
  if (!trip) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  if (!tripRowVisible(member, trip)) throw new HttpError(403, 'forbidden', '无权操作该行程的同行成员');
  const manager = canManageTrip(member, trip);
  if (!manager && memberId !== member.id) throw new HttpError(403, 'forbidden', '普通成员只能维护自己的同行信息');

  const pkVals = [tripId, memberId];
  const existing = db
    .prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`)
    .get(tripId, memberId) as Record<string, unknown> | undefined;
  const ts = nowIso();
  // updated_by 恒为当前操作人
  input['updated_by'] = member.id;

  if (existing) {
    if (!manager && existing['member_id'] !== member.id) throw new HttpError(403, 'forbidden', '普通成员只能维护自己的同行信息');
    const problems = validateInput(def, input, { requireAll: false });
    if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
    const settable = def.fields.filter((f) => f in input && f !== 'trip_id' && f !== 'member_id' && f !== 'updated_by');
    const sets = [...settable.map((f) => `${f} = ?`), 'updated_by = ?'];
    const vals = [...settable.map((f) => normalize(input[f])), member.id];
    db.prepare(`UPDATE trip_participants SET ${sets.join(', ')}, updated_at = ? WHERE trip_id = ? AND member_id = ?`)
      .run(...vals, ts, tripId, memberId);
    return { id: `${tripId}|${memberId}`, action: 'updated', updated_at: ts, row: fetchFullRow(def, pkVals) };
  }

  const problems = validateInput(def, input);
  if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
  const fields: string[] = ['trip_id', 'member_id'];
  const vals: unknown[] = [tripId, memberId];
  for (const f of ['status', 'hidden']) {
    if (f in input && input[f] !== undefined) {
      fields.push(f);
      vals.push(normalize(input[f]));
    }
  }
  fields.push('updated_by', 'created_at', 'updated_at');
  vals.push(member.id, typeof input['created_at'] === 'string' ? input['created_at'] : ts, ts);
  try {
    db.prepare(`INSERT INTO trip_participants (${fields.join(', ')}) VALUES (${fields.map(() => '?').join(', ')})`).run(...vals);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (msg.includes('UNIQUE')) throw new HttpError(409, 'conflict', `唯一约束冲突：${msg}`);
    throw new HttpError(400, 'invalid', `写入失败：${msg}`);
  }
  return { id: `${tripId}|${memberId}`, action: 'inserted', updated_at: ts, row: fetchFullRow(def, pkVals) };
}

function upsertTripMemory(def: ResourceDef, member: Member, input: Record<string, unknown>): UpsertResult {
  const db = getDb();
  const ts = nowIso();
  const rawId = input['id'];
  const hasId = typeof rawId === 'string' && rawId.length > 0;
  const memoryId: string = hasId ? (rawId as string) : '';
  const existing = hasId
    ? (db.prepare(`SELECT ${allColumns(def).join(', ')} FROM trip_memories WHERE id = ?`).get(memoryId) as Record<string, unknown> | undefined)
    : undefined;

  if (existing) {
    // 父行程可见性优先：不可见一律 404
    const parent = getTripRow(String(existing['trip_id']));
    if (!parent || !tripRowVisible(member, parent)) throw new HttpError(404, 'not_found', '记录不存在或无权访问');
    if (existing['owner_id'] !== member.id && member.role !== 'admin') {
      throw new HttpError(403, 'forbidden', '仅回忆作者或管理员可修改该回忆');
    }
    const problems = validateInput(def, input, { requireAll: false });
    if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
    let targetTripId = String(existing['trip_id']);
    if ('trip_id' in input && input['trip_id'] !== existing['trip_id']) {
      const targetTrip = typeof input['trip_id'] === 'string' ? getTripRow(input['trip_id']) : undefined;
      if (!targetTrip || !tripRowVisible(member, targetTrip)) throw new HttpError(403, 'forbidden', '无权把回忆关联到不可见的行程');
      targetTripId = String(input['trip_id']);
    }
    const settable = def.fields.filter((f) => f in input && f !== 'owner_id' && f !== 'trip_id');
    const sets = settable.map((f) => `${f} = ?`);
    const vals = settable.map((f) => normalize(input[f]));
    if (targetTripId !== existing['trip_id']) {
      sets.push('trip_id = ?');
      vals.push(targetTripId);
    }
    if (sets.length > 0) {
      db.prepare(`UPDATE trip_memories SET ${sets.join(', ')}, updated_at = ? WHERE id = ?`).run(...vals, ts, rawId);
    } else {
      db.prepare(`UPDATE trip_memories SET updated_at = ? WHERE id = ?`).run(ts, rawId);
    }
    return { id: memoryId, action: 'updated', updated_at: ts, row: fetchFullRow(def, [memoryId]) };
  }

  // 新建：父行程可见即可创建；owner_id 强制为当前成员
  if (!hasId) throw new HttpError(400, 'invalid', '缺少 id（客户端生成的 UUID）');
  const problems = validateInput(def, input);
  if (problems.length > 0) throw new HttpError(400, 'invalid', problems.join('; '));
  const trip = typeof input['trip_id'] === 'string' ? getTripRow(input['trip_id']) : undefined;
  if (!trip) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  if (!tripRowVisible(member, trip)) throw new HttpError(403, 'forbidden', '无权向该行程添加回忆');
  const fields = ['id', 'trip_id', 'owner_id'];
  const vals: unknown[] = [rawId, String(input['trip_id']), member.id];
  for (const f of ['content', 'image_url']) {
    if (f in input && input[f] !== undefined) {
      fields.push(f);
      vals.push(normalize(input[f]));
    }
  }
  fields.push('created_at', 'updated_at');
  vals.push(typeof input['created_at'] === 'string' ? input['created_at'] : ts, ts);
  try {
    db.prepare(`INSERT INTO trip_memories (${fields.join(', ')}) VALUES (${fields.map(() => '?').join(', ')})`).run(...vals);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (msg.includes('UNIQUE')) throw new HttpError(409, 'conflict', `唯一约束冲突：${msg}`);
    throw new HttpError(400, 'invalid', `写入失败：${msg}`);
  }
  return { id: memoryId, action: 'inserted', updated_at: ts, row: fetchFullRow(def, [memoryId]) };
}

/** 交易行 → 自动待办标题（≤60 字）：核对账单 · <note/category> ¥<金额> · <counterparty> */
export function buildPendingBillTodoTitle(row: {
  note?: unknown;
  category?: unknown;
  amount?: unknown;
  counterparty?: unknown;
}): string {
  const note = typeof row.note === 'string' ? row.note.trim() : '';
  const category = typeof row.category === 'string' ? row.category.trim() : '';
  const cp = typeof row.counterparty === 'string' ? row.counterparty.trim() : '';
  const amount = Number(row.amount);
  const amountText = Number.isFinite(amount) ? `¥${amount.toFixed(2)}` : '';
  const head = note || category || '自动记账';
  const parts = ['核对账单', `${head} ${amountText}`.trim()];
  if (cp && !head.includes(cp)) parts.push(cp);
  const title = parts.join(' · ');
  return title.length > 60 ? title.slice(0, 60) : title;
}

/** pending 交易 → 自动待办（source_key='bill-pending:<txnId>'，唯一索引天然幂等）。 */
function ensurePendingBillTodo(
  db: ReturnType<typeof getDb>,
  txnId: string,
  ts: string,
): void {
  const row = db
    .prepare(
      `SELECT id, owner_id, amount, category, note, counterparty, confirm_status, deleted_at
         FROM transactions WHERE id = ?`,
    )
    .get(txnId) as
    | {
        id: string;
        owner_id: string | null;
        amount: number | null;
        category: string | null;
        note: string | null;
        counterparty: string | null;
        confirm_status: string | null;
        deleted_at: string | null;
      }
    | undefined;
  if (!row || row.deleted_at !== null || row.confirm_status !== 'pending') return;
  if (!row.owner_id) return;
  const title = buildPendingBillTodoTitle({
    note: row.note,
    category: row.category,
    amount: row.amount,
    counterparty: row.counterparty,
  });
  const due = shanghaiToday(new Date()).ymd;
  db.prepare(
    `INSERT OR IGNORE INTO todos
       (id, owner_id, title, source_type, source_key, due_date, is_completed, created_at, updated_at)
     VALUES (?, ?, ?, 'auto_bill', ?, ?, 0, ?, ?)`,
  ).run(randomUUID(), row.owner_id, title, `bill-pending:${txnId}`, due, ts, ts);
}

/** 交易确认或软删后完成对应自动待办（幂等：仅对未完成且未删的）。 */
function completePendingBillTodo(db: ReturnType<typeof getDb>, txnId: string, ts: string): void {
  db.prepare(
    `UPDATE todos SET is_completed = 1, completed_at = ?, updated_at = ?
      WHERE source_key = ? AND is_completed = 0 AND deleted_at IS NULL`,
  ).run(ts, ts, `bill-pending:${txnId}`);
}

/**
 * 幂等 upsert：按客户端 UUID 写入，已存在则按 updated_at 较新者胜（方案 4.2 规范 5）。
 */
export function upsertRow(
  def: ResourceDef,
  member: Member,
  input: Record<string, unknown>,
): UpsertResult {
  if (!def.writable) {
    throw new HttpError(405, 'readonly', `${def.path} 为服务器生成资源，客户端不可写`);
  }

  // v1.7：需要特殊权限/字段绑定的资源走专用分支
  if (def.table === 'trips') return upsertTrip(def, member, input);
  if (def.table === 'family_messages') return upsertMessage(def, member, input);
  if (def.table === 'trip_participants') return upsertTripParticipant(def, member, input);
  if (def.table === 'trip_memories') return upsertTripMemory(def, member, input);

  const db = getDb();
  const pkCols = pkColumns(def);
  const hasId = pkCols.includes('id');

  const rawId = input['id'];
  if (hasId && (typeof rawId !== 'string' || rawId.length === 0)) {
    throw new HttpError(400, 'invalid', '缺少 id（客户端生成的 UUID）');
  }

  const rawHasOwnerId = 'owner_id' in input;
  validateOwnerForWrite(def, member, input);
  // 写层时间归一：带时间部分且可解析的 occurred_at 统一转为 UTC ISO(Z)，非法值保持原样交给后续校验
  if (def.fields.includes('occurred_at') && typeof input['occurred_at'] === 'string') {
    input['occurred_at'] = normalizeOccurredAt(input['occurred_at']);
  }

  const pkVals = pkCols.map((c) => {
    const v = input[c];
    if (v === undefined || v === null) {
      throw new HttpError(400, 'invalid', `缺少主键字段 ${c}`);
    }
    return v;
  });

  const extraCols: string[] = [];
  if (def.table === 'shopping_items') extraCols.push('claimed_by');
  if (def.table === 'todos') extraCols.push('completed_at');
  if (def.fields.includes('owner_id') && !pkCols.includes('owner_id')) {
    extraCols.push('owner_id');
  }
  if (def.table === 'transactions') {
    if ('amount' in input && (typeof input.amount !== 'number' || !Number.isFinite(input.amount) || input.amount <= 0)) {
      throw new HttpError(400, 'invalid', '金额必须大于零');
    }
    if ('occurred_at' in input && (typeof input.occurred_at !== 'string' ||
        !Number.isFinite(Date.parse(input.occurred_at)) || !validDay(input.occurred_at.slice(0, 10)))) {
      throw new HttpError(400, 'invalid', '交易日期无效');
    }
    // v1.7 §4.1：is_shared 为显式共享标记，只接受布尔或 0/1（normalize 后落库为 0/1）。
    if ('is_shared' in input) {
      const shared = input.is_shared;
      if (!(shared === true || shared === false || shared === 0 || shared === 1)) {
        throw new HttpError(400, 'invalid', 'is_shared 仅支持布尔值或 0/1');
      }
    }
    extraCols.push(
      'confirm_status',
      'category',
      'category_source',
      'counterparty',
      'note',
      'amount',
      'kind',
    );
  }
  const baseCols = hasId ? ['id', 'updated_at', 'deleted_at'] : [...pkCols, 'updated_at', 'deleted_at'];
  const selCols = [...baseCols, ...extraCols].join(', ');

  const existing = db
    .prepare(`SELECT ${selCols} FROM ${def.table} WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`)
    .get(...pkVals) as Record<string, unknown> | undefined;

  const ts = nowIso();
  // todos 完成时间维护（客户端 1.4.1 只传 is_completed，不带 completed_at）
  if (def.table === 'todos') {
    if ('is_completed' in input) {
      const done = normalizeFlag(input['is_completed']);
      const existingDoneAt =
        typeof existing?.['completed_at'] === 'string' && existing['completed_at'].length > 0
          ? existing['completed_at']
          : null;
      const clientDoneAt = normalizeOptionalIso(input['completed_at']);
      input['completed_at'] = done ? (clientDoneAt ?? existingDoneAt ?? ts) : null;
    } else if ('completed_at' in input) {
      const clientDoneAt = normalizeOptionalIso(input['completed_at']);
      if (clientDoneAt !== null || input['completed_at'] === null) input['completed_at'] = clientDoneAt;
      else delete input['completed_at'];
    }
  }
  const logicalId = hasId
    ? ((existing?.['id'] as string) ?? String(rawId))
    : typeof rawId === 'string' && rawId.length > 0
      ? rawId
      : pkVals.map(String).join('|');

  if (def.table === 'shopping_items' && 'claimed_by' in input) {
    const previous = existing?.claimed_by;
    const ref = 'id:' + member.id;
    if (previous && previous !== ref && previous !== member.name) {
      throw new HttpError(409, 'claimed', '其他家庭成员已认领');
    }
    input.claimed_by = input.claimed_by ? ref : '';
  }
  if (existing) {
    // 已有记录归属校验：防止普通成员用他人记录的 UUID 覆盖/劫持他人私有数据
    if (def.visibility === 'private' || def.visibility === 'owner_write_family_read') {
      if (existing['owner_id'] !== member.id) {
        throw new HttpError(403, 'forbidden', '不允许修改他人私有或只读数据');
      }
    } else if (def.visibility === 'hybrid') {
      const existingOwner = existing['owner_id'];
      if (existingOwner !== null && existingOwner !== member.id && member.role !== 'admin') {
        throw new HttpError(403, 'forbidden', '不允许修改他人私有待办');
      }
      // 共享待办（owner_id 为空）允许家人勾选完成，但普通成员不得改写归属
      if (existingOwner === null && member.role !== 'admin') {
        input['owner_id'] = null;
      }
    } else if (def.visibility === 'shared') {
      if (def.fields.includes('owner_id')) {
        // 共享表记录人留痕：非 admin 更新时保留原记录人
        if (!(member.role === 'admin' && rawHasOwnerId)) {
          input['owner_id'] = existing['owner_id'];
        }
      }
      if (
        def.table === 'transactions' &&
        existing['confirm_status'] === 'pending' &&
        input['confirm_status'] === 'confirmed' &&
        existing['owner_id'] !== member.id
      ) {
        throw new HttpError(403, 'forbidden', '自动记账待确认队列仅记录人可确认');
      }
    }
    // 冲突策略：updated_at 较新者胜。客户端显式带了更新的 updated_at 才覆盖。
    const existingUpdatedAt = String(existing['updated_at']);
    const clientUpdatedAt = typeof input['updated_at'] === 'string' ? input['updated_at'] : ts;
    if (clientUpdatedAt < existingUpdatedAt) {
      // 服务端记录更新，忽略这次较旧的写入（幂等，不报错）
      return { id: logicalId, action: 'updated', updated_at: existingUpdatedAt };
    }

    // 更新路径同样要校验枚举：必填字段已存在于库中，不要求客户端重复传
    const updateProblems = validateInput(def, input, { requireAll: false });
    if (updateProblems.length > 0) {
      throw new HttpError(400, 'invalid', updateProblems.join('; '));
    }

    // 记账分类来源：用户改分类 → category_source='user' 并「核对即学习」写规则；
    // 规则/历史来源的改写不学习；分类未变化时不接受客户端改写来源。
    let learnFromCorrection: {
      counterparty: string | null;
      note: string | null;
      category: string;
    } | null = null;
    if (def.table === 'transactions') {
      const incomingCat = typeof input['category'] === 'string' ? input['category'].trim() : '';
      const existingCat = typeof existing['category'] === 'string' ? existing['category'].trim() : '';
      const incomingSourceRaw =
        typeof input['category_source'] === 'string' ? input['category_source'].trim() : '';
      const existingSource =
        typeof existing['category_source'] === 'string' ? existing['category_source'].trim() : '';
      if (incomingCat !== '' && incomingCat !== existingCat) {
        if (incomingSourceRaw === 'rule' || incomingSourceRaw === 'history') {
          input['category_source'] = incomingSourceRaw;
        } else if (incomingSourceRaw === 'llm') {
          input['category_source'] = 'llm';
        } else {
          input['category_source'] = 'user';
          learnFromCorrection = {
            counterparty:
              typeof input['counterparty'] === 'string'
                ? input['counterparty']
                : ((existing['counterparty'] as string | null) ?? null),
            note:
              typeof input['note'] === 'string'
                ? input['note']
                : ((existing['note'] as string | null) ?? null),
            category: incomingCat,
          };
        }
      } else if ('category_source' in input) {
        if (incomingSourceRaw === '' || (existingSource !== '' && incomingSourceRaw !== existingSource)) {
          delete input['category_source'];
        }
      }
    }

    const settable = def.fields.filter((f) => f in input);
    if (def.table === 'todos' && 'completed_at' in input) settable.push('completed_at');
    const setSql = settable.map((f) => `${f} = ?`).join(', ');
    const values = settable.map((f) => normalize(input[f]));

    if (settable.length > 0) {
      db.prepare(
        `UPDATE ${def.table} SET ${setSql}, updated_at = ? WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`,
      ).run(...values, ts, ...pkVals);
    }
    // v16 0.8 / v2.0：交易更新后自动分类（规则 → 历史同类）+ 核对即学习 + pending 待办联动
    if (def.table === 'transactions') {
      if (learnFromCorrection) {
        try {
          const ownerIdForLearn =
            typeof existing['owner_id'] === 'string' && existing['owner_id'].length > 0
              ? existing['owner_id']
              : member.id;
          learnRuleFromCorrection(
            ownerIdForLearn,
            {
              counterparty: learnFromCorrection.counterparty,
              note: learnFromCorrection.note,
              category: learnFromCorrection.category,
              txnId: logicalId,
              source: 'correction',
            },
            db,
          );
        } catch {
          // 规则上限等失败不得阻塞交易更新
        }
      }
      autoCategorizeTransactionRow(logicalId, db);
      const newConfirm =
        typeof input['confirm_status'] === 'string'
          ? input['confirm_status']
          : (existing['confirm_status'] as string | null);
      if (input['confirm_status'] === 'confirmed' || newConfirm === 'confirmed') {
        completePendingBillTodo(db, logicalId, ts);
      } else if (newConfirm === 'pending') {
        ensurePendingBillTodo(db, logicalId, ts);
      }
    }
    return { id: logicalId, action: 'updated', updated_at: ts };
  }

  // 插入：未提供的字段用 undefined → 交给 SQLite 默认值
  const problems = validateInput(def, input);
  if (problems.length > 0) {
    throw new HttpError(400, 'invalid', problems.join('; '));
  }

  // 分类来源默认值：显式分类默认 user；自动通知解析器的猜测默认 parser（允许规则覆盖）；
  // 客户端显式携带 category_source（parser/llm/rule/history/user）时保留。
  if (def.table === 'transactions') {
    const rawCat = typeof input['category'] === 'string' ? input['category'].trim() : '';
    const rawSrc = typeof input['category_source'] === 'string' ? input['category_source'].trim() : '';
    if (rawSrc !== '') {
      input['category_source'] = rawSrc;
    } else if (rawCat !== '') {
      input['category_source'] = input['source'] === 'auto_notification' ? 'parser' : 'user';
    } else {
      delete input['category_source'];
    }
  }

  const insertFields: string[] = [];
  const insertValues: unknown[] = [];

  for (const col of allColumns(def)) {
    if (col === 'created_at' || col === 'updated_at') continue;
    if (col in input) {
      insertFields.push(col);
      insertValues.push(normalize(input[col]));
    }
  }
  if (def.table === 'todos' && 'completed_at' in input) {
    insertFields.push('completed_at');
    insertValues.push(normalize(input['completed_at']));
  }
  insertFields.push('created_at', 'updated_at');
  insertValues.push(typeof input['created_at'] === 'string' ? input['created_at'] : ts, ts);

  try {
    db.prepare(
      `INSERT INTO ${def.table} (${insertFields.join(', ')}) VALUES (${insertFields.map(() => '?').join(', ')})`,
    ).run(...insertValues);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    // 只有 UNIQUE 才是"冲突"；CHECK / NOT NULL / FOREIGN KEY 是数据不合法，
    // 必须报 400，否则客户端会把可修正的字段问题当成同步冲突无限重试。
    if (msg.includes('UNIQUE')) {
      throw new HttpError(409, 'conflict', `唯一约束冲突：${msg}`);
    }
    throw new HttpError(400, 'invalid', `写入失败：${msg}`);
  }

  // v16 0.8 / v2.0：新交易自动分类（规则 → 历史同类）；pending 交易自动生成核对待办
  if (def.table === 'transactions') {
    autoCategorizeTransactionRow(logicalId, db);
    ensurePendingBillTodo(db, logicalId, ts);
  }
  return { id: logicalId, action: 'inserted', updated_at: ts };
}

/** 软删除：一次普通更新，deleted_at 置为当前时间（方案 4.2 规范 5） */
export function softDelete(def: ResourceDef, member: Member, id: string): { id: string; updated_at: string } {
  if (!def.writable) {
    throw new HttpError(405, 'readonly', `${def.path} 客户端不可写`);
  }

  // 先按可见性校验存在性与权限，越权直接 404
  const row = findRow(def, member, id);
  if (def.visibility === 'owner_write_family_read' && row['owner_id'] !== member.id) {
    throw new HttpError(403, 'forbidden', '仅记录所有者可删除该条数据');
  }
  // v1.7 删除权限
  if (def.table === 'family_messages') {
    if (row['owner_id'] !== member.id && member.role !== 'admin') {
      throw new HttpError(403, 'forbidden', '仅作者或管理员可删除消息');
    }
  } else if (def.table === 'trips') {
    if (!canManageTrip(member, row)) {
      throw new HttpError(403, 'forbidden', '仅行程创建者或管理员可删除该行程');
    }
  } else if (def.table === 'trip_participants') {
    const trip = getTripRow(String(row['trip_id']));
    if (!trip || !tripRowVisible(member, trip)) throw new HttpError(404, 'not_found', '记录不存在或无权访问');
    if (!canManageTrip(member, trip) && row['member_id'] !== member.id) {
      throw new HttpError(403, 'forbidden', '普通成员只能退出自己的同行记录');
    }
  } else if (def.table === 'trip_memories') {
    if (row['owner_id'] !== member.id && member.role !== 'admin') {
      throw new HttpError(403, 'forbidden', '仅回忆作者或管理员可删除该回忆');
    }
  }

  const db = getDb();
  const pkCols = pkColumns(def);

  let pkVals: unknown[];
  try {
    pkVals = parsePkValue(def, id);
  } catch (err) {
    throw new HttpError(400, 'invalid', err instanceof Error ? err.message : String(err));
  }

  const ts = nowIso();
  const updateDeletedAt = () =>
    db.prepare(
      `UPDATE ${def.table} SET deleted_at = ?, updated_at = ? WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`,
    ).run(ts, ts, ...pkVals);
  if (def.table === 'trips') {
    // 权限版本号（§4.3）：行程软删后对该成员不再可见 → 全体成员（含操作者）trips 版本 +1；与软删同一事务。
    db.transaction(() => {
      updateDeletedAt();
      bumpPermVersions(db, 'trips');
    })();
  } else if (def.table === 'family_messages') {
    // v1.9 §4.3 C4：消息软删与 family_message 事件同一事务（提交后派发，回滚不发）
    db.transaction(() => {
      updateDeletedAt();
      const fresh = db
        .prepare(`SELECT ${allColumns(def).join(', ')}, change_seq FROM family_messages WHERE id = ?`)
        .get(id) as Record<string, unknown> | undefined;
      if (fresh) publishAfterCommit(db, familyMessageEvent(fresh, 'deleted'));
    })();
  } else if (def.table === 'transactions') {
    updateDeletedAt();
    // 待核对交易被删除（如「这不是账单」）→ 完成对应自动待办
    completePendingBillTodo(db, id, ts);
  } else {
    updateDeletedAt();
  }

  return { id, updated_at: ts };
}

/** SQLite 不接受 boolean / undefined，统一归一化 */
function normalize(v: unknown): unknown {
  if (v === undefined || v === null) return null;
  if (typeof v === 'boolean') return v ? 1 : 0;
  if (typeof v === 'object') return JSON.stringify(v);
  return v;
}

/** 布尔标志归一：1/true/'1'/'true' 视为真，其余（0/false/null/缺失）视为假 */
function normalizeFlag(v: unknown): boolean {
  return v === true || v === 1 || v === '1' || v === 'true';
}

/** 可解析的时间字符串归一为 UTC ISO(Z)；无效/非字符串返回 null */
function normalizeOptionalIso(v: unknown): string | null {
  if (typeof v !== 'string' || v.trim().length === 0) return null;
  const t = Date.parse(v);
  return Number.isFinite(t) ? new Date(t).toISOString() : null;
}

/** occurred_at 归一：仅完整日期时间（含 T/空格 + 时分）转 UTC ISO；纯日期与非法值原样返回 */
function normalizeOccurredAt(v: string): string {
  const s = v.trim();
  if (!/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}/.test(s)) return v;
  const t = Date.parse(s);
  return Number.isFinite(t) ? new Date(t).toISOString() : v;
}

// ===========================================================================
// 回收站（1.5.0 数据可靠性）：软删行列表 + 恢复
// ===========================================================================

/** 回收站条目（GET /api/recycle 与 POST /api/:resource/:id/restore 的 item 同形）。 */
export type RecycleItem = {
  resource: string;
  id: string;
  title: string;
  summary: string;
  deleted_at: string;
  updated_at: string;
};

/** 资源中文名（与客户端回收站页面映射保持一致）。 */
const RESOURCE_TITLES: Record<string, string> = {
  transactions: '记账',
  todos: '待办',
  messages: '留言',
  subscriptions: '订阅',
  assets: '资产',
  trips: '足迹',
  certificates: '证件',
  goals: '目标',
  metrics: '健康指标',
  inbox: '收集箱',
  courses: '课表',
  exams: '考试',
  budgets: '预算',
  'member-settings': '成员设置',
  wishlist: '心愿',
  events: '纪念日',
  shopping: '购物清单',
  chores: '家务',
  grades: '成绩',
  medications: '用药',
  packages: '快递',
  'pantry-items': '库存',
  recipes: '菜谱',
  'meal-plans': '餐单',
  'ingredient-aliases': '食材别名',
  homework: '作业',
  'shift-templates': '班次模板',
  'shift-exceptions': '排班例外',
  'trip-participants': '同行成员',
  'trip-memories': '旅行回忆',
};

function text(v: unknown): string {
  return v === null || v === undefined ? '' : String(v).trim();
}

function moneyText(v: unknown): string {
  const n = Number(v);
  if (!Number.isFinite(n)) return text(v);
  return Number.isInteger(n) ? String(n) : n.toFixed(2).replace(/\.?0+$/, '');
}

function shortDate(v: unknown): string {
  const s = text(v);
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(s);
  return m ? `${m[2]}-${m[3]}` : s;
}

function clip(s: string, max = 80): string {
  const oneLine = s.replace(/\s+/g, ' ').trim();
  return oneLine.length > max ? `${oneLine.slice(0, max - 1)}…` : oneLine;
}

function joinParts(parts: Array<string | null | undefined>, sep = ' · '): string {
  return parts.map((p) => (p ?? '').trim()).filter((p) => p.length > 0).join(sep);
}

/** 为回收站条目生成一行摘要（例：餐饮 ¥32 · 12-20）。未知字段一律安全降级为空。 */
function summarizeRow(def: ResourceDef, row: Record<string, unknown>): string {
  const y = row;
  let s = '';
  switch (def.path) {
    case 'transactions': {
      const category = text(y['category']) || (y['type'] === 'income' ? '收入' : '支出');
      const amount = `${y['type'] === 'income' ? '+' : ''}¥${moneyText(y['amount'])}`;
      s = joinParts([category, amount, shortDate(y['occurred_at'])]);
      break;
    }
    case 'todos':
      s = joinParts([text(y['title']), y['due_date'] ? `截止 ${shortDate(y['due_date'])}` : '', y['is_completed'] ? '已完成' : '']);
      break;
    case 'messages':
      s = clip(text(y['content']), 50);
      break;
    case 'subscriptions':
      s = joinParts([text(y['name']), `¥${moneyText(y['amount'])}`, text(y['billing_cycle'])]);
      break;
    case 'assets':
      s = joinParts([text(y['name']), `¥${moneyText(y['purchase_price'])}`, text(y['status'])]);
      break;
    case 'trips':
      s = joinParts([text(y['city_name']), shortDate(y['start_date']), shortDate(y['end_date'])]);
      break;
    case 'certificates':
      s = joinParts([text(y['name']), y['expiry_date'] ? `到期 ${shortDate(y['expiry_date'])}` : '']);
      break;
    case 'goals':
      s = joinParts([
        text(y['title']),
        y['target_value'] !== undefined && y['target_value'] !== null
          ? `${moneyText(y['current_value'])}/${moneyText(y['target_value'])}${text(y['unit'])}`
          : '',
      ]);
      break;
    case 'metrics':
      s = joinParts([
        text(y['metric_date']),
        y['sleep_duration_min'] !== null && y['sleep_duration_min'] !== undefined ? `睡眠 ${text(y['sleep_duration_min'])} 分钟` : '',
        y['screen_time_min'] !== null && y['screen_time_min'] !== undefined ? `屏幕 ${text(y['screen_time_min'])} 分钟` : '',
      ]);
      break;
    case 'inbox':
      s = clip(text(y['content']), 50);
      break;
    case 'courses':
      s = joinParts([text(y['name']), text(y['location']) || text(y['teacher'])]);
      break;
    case 'exams':
      s = joinParts([text(y['name']), shortDate(y['exam_date'])]);
      break;
    case 'budgets':
      s = joinParts([text(y['month']), text(y['category']), `¥${moneyText(y['amount'])}`]);
      break;
    case 'member-settings':
      s = joinParts([text(y['weather_city']), text(y['theme']), '成员设置']);
      break;
    case 'wishlist':
      s = joinParts([
        text(y['title']),
        y['target_price'] !== null && y['target_price'] !== undefined ? `目标价 ¥${moneyText(y['target_price'])}` : '',
      ]);
      break;
    case 'events':
      s = joinParts([text(y['title']), shortDate(y['event_date'])]);
      break;
    case 'shopping':
      s = joinParts([text(y['title']), text(y['qty']), y['is_done'] ? '已买' : '']);
      break;
    case 'chores':
      s = clip(joinParts([text(y['title']), text(y['notes'])]), 60);
      break;
    case 'grades':
      s = joinParts([text(y['course_name']), text(y['score']), text(y['semester'])]);
      break;
    case 'medications':
      s = joinParts([text(y['person_name']), text(y['med_name']), text(y['dosage'])]);
      break;
    case 'packages':
      s = joinParts([text(y['title']), text(y['carrier']), text(y['status'])]);
      break;
    case 'pantry-items':
      s = joinParts([text(y['name']), text(y['qty']), y['expiry_date'] ? `到期 ${shortDate(y['expiry_date'])}` : '']);
      break;
    case 'recipes':
      s = joinParts([text(y['name']), text(y['category'])]);
      break;
    case 'meal-plans': {
      const mealLabel: Record<string, string> = { breakfast: '早餐', lunch: '午餐', dinner: '晚餐' };
      s = joinParts([shortDate(y['plan_date']), mealLabel[text(y['meal_type'])] ?? text(y['meal_type']), text(y['title'])]);
      break;
    }
    case 'ingredient-aliases':
      s = `${text(y['alias'])} → ${text(y['canonical'])}`;
      break;
    default:
      s = joinParts([text(y['title']) || text(y['name']) || text(y['content']), text(y['note']) || text(y['notes'])]);
  }
  return clip(s || text(y['id']) || def.path, 80);
}

function rowId(def: ResourceDef, row: Record<string, unknown>): string {
  const pkCols = pkColumns(def);
  if (pkCols.length === 1) return String(row[pkCols[0]!] ?? '');
  return pkCols.map((c) => String(row[c] ?? '')).join('|');
}

function recycleItem(def: ResourceDef, row: Record<string, unknown>): RecycleItem {
  return {
    resource: def.path,
    id: rowId(def, row),
    title: RESOURCE_TITLES[def.path] ?? def.path,
    summary: summarizeRow(def, row),
    deleted_at: text(row['deleted_at']),
    updated_at: text(row['updated_at']),
  };
}

/**
 * 恢复权限：
 *  - shared：全家可恢复；
 *  - private / owner_write_family_read：仅本人（他人一律 404，不泄露存在性）；
 *  - hybrid：自己的私有行或 owner_id 为空的共享行可恢复（与删除/列表可见性一致）。
 * 注：owner_write_family_read 的家人虽然能读活跃行，但无权删除它们，也无权恢复。
 */
function canRestoreRow(def: ResourceDef, member: Member, row: Record<string, unknown>): boolean {
  // v1.7：行程及跟随父行程的子表
  if (def.table === 'trips') {
    return tripRowVisible(member, row) && canManageTrip(member, row);
  }
  if (def.table === 'trip_participants') {
    const trip = getTripRow(String(row['trip_id']));
    if (!trip || !tripRowVisible(member, trip)) return false;
    return canManageTrip(member, trip) || row['member_id'] === member.id;
  }
  if (def.table === 'trip_memories') {
    const trip = getTripRow(String(row['trip_id']));
    if (!trip || !tripRowVisible(member, trip)) return false;
    return row['owner_id'] === member.id || member.role === 'admin';
  }
  switch (def.visibility) {
    case 'shared':
      return true;
    case 'private':
    case 'owner_write_family_read':
    case 'server':
      return row['owner_id'] === member.id;
    case 'hybrid':
      return row['owner_id'] === member.id || row['owner_id'] === null || row['owner_id'] === undefined;
  }
}

/** 回收站可见性：private / owner_write_family_read 只看自己的软删行；shared 全部；hybrid 本人 + 共享行。 */
function recycleVisibility(def: ResourceDef, member: Member): { sql: string; params: unknown[] } {
  // v1.7：trips 按其 visibility/owner_id；trip_participants / trip_memories 跟随父行程可见性
  if (def.table === 'trips' || def.table === 'trip_participants' || def.table === 'trip_memories') {
    return visibilityClause(def, member);
  }
  switch (def.visibility) {
    case 'shared':
      return { sql: '1=1', params: [] };
    case 'hybrid':
      return { sql: '(owner_id = ? OR owner_id IS NULL)', params: [member.id] };
    case 'private':
    case 'owner_write_family_read':
    case 'server':
    default:
      return { sql: 'owner_id = ?', params: [member.id] };
  }
}

/**
 * 回收站列表：只统计可写（可恢复）资源里当前成员可见的软删行，按 deleted_at DESC（同刻再按 updated_at DESC）排序，最多 200 条。
 * 单个资源查询失败（缺表/旧库列缺失等）不会拖垮整个回收站，跳过该资源继续。
 */
export function listRecycle(member: Member, limit = 200): RecycleItem[] {
  const db = getDb();
  const items: RecycleItem[] = [];
  for (const def of RESOURCES) {
    if (!def.writable) continue;
    const vis = recycleVisibility(def, member);
    let rows: Record<string, unknown>[];
    try {
      rows = db
        .prepare(
          `SELECT ${allColumns(def).join(', ')} FROM ${def.table} WHERE deleted_at IS NOT NULL AND ${vis.sql}`,
        )
        .all(...vis.params) as Record<string, unknown>[];
    } catch {
      continue;
    }
    for (const row of rows) items.push(recycleItem(def, row));
  }
  items.sort((a, b) => {
    if (a.deleted_at !== b.deleted_at) return a.deleted_at < b.deleted_at ? 1 : -1;
    if (a.updated_at !== b.updated_at) return a.updated_at < b.updated_at ? 1 : -1;
    if (a.resource !== b.resource) return a.resource < b.resource ? -1 : 1;
    return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
  });
  return items.slice(0, limit);
}

/**
 * 恢复一条软删记录（POST /api/:resource/:id/restore）：
 *  - 不存在 / 无权 → 404（越权不泄露存在性）；
 *  - 已是活跃状态 → 幂等返回 { restored: false, item }，不再写库（change_seq 不变）；
 *  - 恢复会与现有活跃行撞唯一索引（ux_transactions_dedup / ux_todos_source_key / …）→ 409 unique_conflict；
 *  - 成功：deleted_at 置 NULL、updated_at 刷新（触发器自动推进 change_seq），返回 { restored: true, item }。
 */
export function restoreRow(def: ResourceDef, member: Member, id: string): { restored: boolean; item: RecycleItem } {
  if (!def.writable) {
    throw new HttpError(405, 'readonly', `${def.path} 为服务器生成资源，客户端不可写`);
  }
  const db = getDb();
  const pkCols = pkColumns(def);

  let pkVals: unknown[];
  try {
    pkVals = parsePkValue(def, id);
  } catch (err) {
    throw new HttpError(400, 'invalid', err instanceof Error ? err.message : String(err));
  }

  const cols = allColumns(def).join(', ');
  const wherePk = pkCols.map((c) => `${c} = ?`).join(' AND ');
  // 不能复用 findRow：它叠加的是活跃列表的可见性（且部分资源家人可读包含他人行）；恢复只看归属与可恢复权限
  const row = db
    .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${wherePk}`)
    .get(...pkVals) as Record<string, unknown> | undefined;
  if (!row || !canRestoreRow(def, member, row)) {
    throw new HttpError(404, 'not_found', '记录不存在或无权访问');
  }

  if (row['deleted_at'] === null || row['deleted_at'] === undefined) {
    return { restored: false, item: recycleItem(def, row) };
  }

  const ts = nowIso();
  try {
    const restoreStmt = db.prepare(`UPDATE ${def.table} SET deleted_at = NULL, updated_at = ? WHERE ${wherePk}`);
    if (def.table === 'trips') {
      // 权限版本号（§4.3）：行程恢复可能重新进入某些成员的可见集合 → 全体成员（含操作者）trips 版本 +1；
      // 与恢复同一事务：UPDATE 抛错（如唯一冲突 409）时事务回滚，版本不 bump。
      db.transaction(() => {
        restoreStmt.run(ts, ...pkVals);
        bumpPermVersions(db, 'trips');
      })();
    } else if (def.table === 'family_messages') {
      // v1.9 §4.3 C4：消息恢复后广播 family_message（action='restored'）
      db.transaction(() => {
        restoreStmt.run(ts, ...pkVals);
        const fresh = db
          .prepare(`SELECT ${cols}, change_seq FROM family_messages WHERE id = ?`)
          .get(id) as Record<string, unknown> | undefined;
        if (fresh) publishAfterCommit(db, familyMessageEvent(fresh, 'restored'));
      })();
    } else {
      restoreStmt.run(ts, ...pkVals);
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (msg.includes('UNIQUE')) {
      throw new HttpError(409, 'unique_conflict', `恢复失败：与现有记录存在唯一约束冲突（${msg}）`);
    }
    throw err;
  }

  const restored = db
    .prepare(`SELECT ${cols} FROM ${def.table} WHERE ${wherePk}`)
    .get(...pkVals) as Record<string, unknown>;
  return { restored: true, item: recycleItem(def, restored) };
}
