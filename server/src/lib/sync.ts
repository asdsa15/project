import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import type { ResourceDef } from './resources.js';
import { RESOURCES, allColumns, parsePkValue, pkColumns, validateInput } from './resources.js';

export function validDay(day: string): boolean {
  return /^\d{4}-\d\d-\d\d$/.test(day) && Number.isFinite(Date.parse(day))
    && new Date(day).toISOString().slice(0, 10) === day;
}

export class HttpError extends Error {
  constructor(
    public statusCode: number,
    public code: string,
    message: string,
  ) {
    super(message);
  }
}

/** 生成按成员身份过滤的 WHERE 片段与参数（方案 4.2 规范 5：服务端强制过滤） */
function visibilityClause(def: ResourceDef, member: Member): { sql: string; params: unknown[] } {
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
    const last = rows.at(-1);
    const nextCursor = last
      ? encodeSyncCursor(def.path, Number(last['change_seq']), pkCols.map((c) => last[c]))
      : null;
    return {
      rows,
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

  return { rows, cursor, next_cursor: null, has_more: false, mode: 'legacy', next_seq: currentSyncSeq() };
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

export type UpsertResult = { id: string; action: 'inserted' | 'updated'; updated_at: string };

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
    extraCols.push('confirm_status');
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

    const settable = def.fields.filter((f) => f in input);
    if (def.table === 'todos' && 'completed_at' in input) settable.push('completed_at');
    const setSql = settable.map((f) => `${f} = ?`).join(', ');
    const values = settable.map((f) => normalize(input[f]));

    if (settable.length > 0) {
      db.prepare(
        `UPDATE ${def.table} SET ${setSql}, updated_at = ? WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`,
      ).run(...values, ts, ...pkVals);
    }
    return { id: logicalId, action: 'updated', updated_at: ts };
  }

  // 插入：未提供的字段用 undefined → 交给 SQLite 默认值
  const problems = validateInput(def, input);
  if (problems.length > 0) {
    throw new HttpError(400, 'invalid', problems.join('; '));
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

  const db = getDb();
  const pkCols = pkColumns(def);

  let pkVals: unknown[];
  try {
    pkVals = parsePkValue(def, id);
  } catch (err) {
    throw new HttpError(400, 'invalid', err instanceof Error ? err.message : String(err));
  }

  const ts = nowIso();
  db.prepare(
    `UPDATE ${def.table} SET deleted_at = ?, updated_at = ? WHERE ${pkCols.map((c) => `${c} = ?`).join(' AND ')}`,
  ).run(ts, ts, ...pkVals);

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
    db.prepare(`UPDATE ${def.table} SET deleted_at = NULL, updated_at = ? WHERE ${wherePk}`).run(ts, ...pkVals);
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
