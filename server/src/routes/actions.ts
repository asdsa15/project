import type { FastifyInstance } from 'fastify';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import { findResource } from '../lib/resources.js';
import { findRow, HttpError, upsertRow, validDay } from '../lib/sync.js';
import { checkMemoryBoundary } from '../lib/ai-boundary.js';

const day = z.string().refine(validDay);
const id = z.string().min(1).max(128);
const money = z.coerce.number().finite().positive();
const title = z.string().trim().min(1).max(500);
const nullableShort = (max: number) =>
  z
    .string()
    .trim()
    .max(max)
    .nullish()
    .transform((v) => (v === undefined || v === null || v === '' ? null : v));
const nullableDay = z
  .union([day, z.literal(''), z.null()])
  .optional()
  .transform((v) => (v === undefined || v === null || v === '' ? null : v));
const actionSchema = z.discriminatedUnion('type', [
  z.object({ type: z.literal('transaction'), amount: money, occurred_at: day,
    tx_type: z.enum(['expense','income']), category: title, note: z.string().max(2000).default('') }),
  z.object({ type: z.literal('todo'), title, due_date: day.nullish() }),
  z.object({ type: z.literal('wishlist'), title, current_price: money.nullish(), target_price: money.nullish() }),
  z.object({
    type: z.literal('shopping'),
    title: z.string().trim().min(1).max(200),
    // DB 里 qty 为 TEXT：接受规格文本（≤30 字）或 0<qty≤30 的数字，统一归一为文本 / null
    qty: z
      .union([z.string().trim().max(30), z.number().finite().positive().max(30)])
      .nullish()
      .transform((v) => {
        if (v === undefined || v === null) return null;
        const text = typeof v === 'number' ? String(v) : v;
        return text === '' ? null : text;
      }),
  }),
  z.object({
    type: z.literal('pantry'),
    name: z.string().trim().min(1).max(100),
    // 与 shopping 一致：DB 里 qty 为 TEXT，接受 ≤30 字规格文本或有限数字，统一归一为文本 / null
    qty: z
      .union([z.string().trim().max(30), z.number().finite()])
      .nullish()
      .transform((v) => {
        if (v === undefined || v === null) return null;
        const text = typeof v === 'number' ? String(v) : v;
        return text === '' ? null : text;
      }),
    category: nullableShort(20),
    expiry_date: nullableDay,
    location: nullableShort(20),
  }),
  z.object({
    type: z.literal('recipe'),
    name: z.string().trim().min(1).max(100),
    category: nullableShort(20),
    // 归一后的食材数组 JSON 字符串（[{name, qty}]）；缺省视为空数组
    ingredients_json: z
      .string()
      .max(20_000)
      .refine((s) => {
        try {
          return Array.isArray(JSON.parse(s));
        } catch {
          return false;
        }
      }, 'ingredients_json 需为 JSON 数组')
      .default('[]'),
    steps: z
      .string()
      .max(4000)
      .nullish()
      .transform((v) => v ?? null),
  }),
  // v1.8：5 个新提案工具的 action 负载（与 citations.ts 归一化后的 payload 形状一致）
  z.object({
    type: z.literal('handoff'),
    title,
    assignee_name_or_id: z.string().trim().min(1).max(100),
    due_date: day.nullish(),
    note: nullableShort(2000),
    source_type: nullableShort(30),
    source_id: nullableShort(128),
  }),
  z.object({
    type: z.literal('homework'),
    title,
    course_name: nullableShort(100),
    description: nullableShort(2000),
    due_date: day.nullish(),
    due_time: nullableShort(10),
  }),
  z.object({
    type: z.literal('shift_exception'),
    date: day,
    kind: z.enum(['swap', 'cancel', 'override']),
    override_start: nullableShort(10),
    override_end: nullableShort(10),
    note: nullableShort(500),
  }),
  z.object({
    type: z.literal('reimbursement'),
    title,
    counterparty: nullableShort(100),
    expected_amount_cents: z.coerce.number().int().positive().max(1e12),
    due_date: day.nullish(),
    note: nullableShort(1000),
  }),
  z.object({
    type: z.literal('memory'),
    content: z.string().trim().min(1).max(1000),
    category: nullableShort(30),
  }),
]);

const request = z.discriminatedUnion('kind', [
  z.object({ kind: z.literal('renew'), id, date: day }),
  z.object({ kind: z.literal('buy'), id }),
  z.object({
    kind: z.literal('ai'),
    id,
    conversation: id,
    /** 可选：done.actions 中返回的 ai_actions.id，用于校验提案归属（老消息/老客户端可不传） */
    proposal_id: id.optional(),
    action: actionSchema,
  }),
]);

export type CommitActionRequest = z.infer<typeof request>;
const commitActionSchema = request;
/** 批量提交只校验外层信封；逐条单独 safeParse，坏条目只记入该条的 error，不影响其它条目 */
const batchEnvelope = z.object({ items: z.array(z.unknown()).min(1).max(20) });
type Db = ReturnType<typeof getDb>;

/** 提案类型 → 该提案保存后创建的资源表（未提交过的提案 result_id 为空，不能撤销） */
const AI_RESULT_TABLES: Record<string, string> = {
  transaction: 'transactions',
  todo: 'todos',
  wishlist: 'wishlist_items',
  shopping: 'shopping_items',
  pantry: 'pantry_items',
  recipe: 'recipes',
  // v1.8：5 个新提案工具（均为带 owner_id/deleted_at/updated_at 的实体表，可走同一软删除撤销路径）
  handoff: 'task_handoffs',
  homework: 'homework',
  shift_exception: 'shift_exceptions',
  reimbursement: 'reimbursements',
  memory: 'member_memories',
};

function aiActionsTableExists(db: Db): boolean {
  try {
    return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='ai_actions'").get();
  } catch {
    return false;
  }
}

/** 两种历史建表并存：db/index.ts 迁移版有 updated_at，schema.sql 版没有；写 SQL 前探测，避免新旧库其一出错 */
function aiActionsHasColumn(db: Db, name: 'updated_at' | 'undone_at' | 'committed_at'): boolean {
  try {
    const cols = db.prepare('PRAGMA table_info(ai_actions)').all() as Array<{ name?: string }>;
    return cols.some((c) => c.name === name);
  } catch {
    return false;
  }
}

/** 探测任意表的列是否存在（新库/旧库、并行迁移中的库结构可能不同） */
function tableHasColumn(db: Db, table: string, col: string): boolean {
  try {
    const cols = db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name?: string }>;
    return cols.some((c) => c.name === col);
  } catch {
    return false;
  }
}

/** v1.8：把 assignee_name_or_id 解析成真实成员（先按 id，再按姓名；仅未删除且在职成员） */
function resolveMemberRef(db: Db, ref: string): { id: string; name: string } | null {
  const raw = typeof ref === 'string' ? ref.trim() : '';
  if (!raw) return null;
  const picks = [
    'SELECT id, name FROM members WHERE id = ? AND deleted_at IS NULL AND is_active = 1',
    'SELECT id, name FROM members WHERE name = ? AND deleted_at IS NULL AND is_active = 1 ORDER BY created_at ASC, rowid ASC LIMIT 1',
  ];
  for (const sql of picks) {
    try {
      const row = db.prepare(sql).get(raw) as { id: string; name: string } | undefined;
      if (row) return row;
    } catch {
      // 老库缺列时退回不过滤 is_active 的查询
      try {
        const fallback = sql.replace(' AND is_active = 1', '');
        const row = db.prepare(fallback).get(raw) as { id: string; name: string } | undefined;
        if (row) return row;
      } catch {
        /* ignore */
      }
    }
  }
  return null;
}

/** 软删除本人创建的资源（仅允许固定白名单表名）；返回是否存在及本次是否真的删除 */
function softDeleteOwned(
  db: Db,
  memberId: string,
  table: string,
  resultId: string,
  ts: string,
  opts?: { expectedUpdatedAt?: string | null },
): { found: boolean; changed: boolean } {
  const hasOwner = tableHasColumn(db, table, 'owner_id');
  const row = (hasOwner
    ? db.prepare(`SELECT deleted_at, updated_at FROM ${table} WHERE id = ? AND (owner_id = ? OR owner_id IS NULL)`).get(resultId, memberId)
    : db.prepare(`SELECT deleted_at, updated_at FROM ${table} WHERE id = ?`).get(resultId)) as
    | { deleted_at: string | null; updated_at?: string | null }
    | undefined;
  if (!row) return { found: false, changed: false };
  if (row.deleted_at) return { found: true, changed: false };
  // §5.3 / §7：撤销前检查记录版本，若提交后已被手动修改则禁止覆盖后续编辑
  if (opts?.expectedUpdatedAt && row.updated_at && row.updated_at > opts.expectedUpdatedAt) {
    throw new HttpError(
      409,
      'version_conflict',
      '该记录在提交后已被手动修改，为避免覆盖后续编辑已取消撤销，请前往对应页面人工核对',
    );
  }
  const bumpSeq = tableHasColumn(db, table, 'change_seq') ? ', change_seq = change_seq + 1' : '';
  if (hasOwner) {
    db.prepare(`UPDATE ${table} SET deleted_at = ?, updated_at = ?${bumpSeq} WHERE id = ? AND (owner_id = ? OR owner_id IS NULL) AND deleted_at IS NULL`)
      .run(ts, ts, resultId, memberId);
  } else {
    db.prepare(`UPDATE ${table} SET deleted_at = ?, updated_at = ?${bumpSeq} WHERE id = ? AND deleted_at IS NULL`)
      .run(ts, ts, resultId);
  }
  return { found: true, changed: true };
}

export function advance(day: string, cycle: string) {
  const d = new Date(day);
  if (cycle === 'weekly') d.setUTCDate(d.getUTCDate() + 7);
  else {
    const n = cycle === 'yearly' ? 12 : cycle === 'quarterly' ? 3 : 1;
    const end = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + n + 1, 0));
    d.setUTCMonth(d.getUTCMonth() + n, Math.min(d.getUTCDate(), end.getUTCDate()));
  }
  return d.toISOString().slice(0, 10);
}

/**
 * 提交动作（路由与离线测试共用）：
 *  - action_key 幂等：重复提交直接回原 result id，不重复记账；
 *  - AI 分支：保持「消息内嵌 :::action 块 type 必须与提交 type 一致」校验；
 *    若 ai_actions 中存在该消息的 proposed 提案（或传了 proposal_id），在同一事务内改为 committed
 *    并写入 modified_json / result_id / receipt_json / committed_at；老消息没有 ai_actions 行则照旧放行。
 */
export function commitActionCore(
  db: Db,
  member: Member,
  b: CommitActionRequest,
): { repeated: boolean; id?: string | null } {
  const key = JSON.stringify(b.kind === 'renew' ? ['renew', b.id, b.date] :
    b.kind === 'ai'
      ? (b.proposal_id
          ? ['ai', member.id, b.conversation, b.id, b.proposal_id]
          : ['ai', member.id, b.conversation, b.id])
      : ['buy', member.id, b.id]);
  return db.transaction(() => {
    const prior = db.prepare('SELECT owner_id,result_id FROM action_receipts WHERE action_key=?')
      .get(key) as { owner_id: string; result_id: string } | undefined;
    if (prior) return { repeated: true, id: prior.owner_id === member.id ? prior.result_id : null };
    const result = randomUUID();
    const put = (path: string, data: Record<string, unknown>) =>
      upsertRow(findResource(path)!, member, { id: result, ...data });
    const charge = (amount: unknown, category: string, note: string) =>
      put('transactions', { amount, category, note, type: 'expense', source: 'manual', confirm_status: 'confirmed', occurred_at: nowIso() });
    if (b.kind === 'renew') {
      const s = findRow(findResource('subscriptions')!, member, b.id);
      if (s.next_billing_date !== b.date) throw new HttpError(409, 'stale', '扣费周期已变更，请刷新');
      charge(s.amount, '订阅', String(s.name) + ' 续费');
      put('subscriptions', { id: b.id, next_billing_date: advance(b.date, String(s.billing_cycle)) });
    } else if (b.kind === 'buy') {
      const s = findRow(findResource('wishlist')!, member, b.id);
      if (s.status === 'bought') return { repeated: true };
      if (s.status !== 'watching') throw new HttpError(409, 'stale', '心愿状态已变化');
      charge(s.current_price ?? s.target_price ?? 0, '购物', '心愿单购入：' + String(s.title));
      put('wishlist', { id: b.id, status: 'bought' });
    } else {
      const a = b.action;
      if (b.proposal_id) {
        // 新客户端：按 proposal_id 严格校验 ai_actions 行（必须存在、本人、同消息、同会话、同类型、仍为 proposed），不再用正文正则
        const row = aiActionsTableExists(db)
          ? (db.prepare(
              'SELECT id, member_id, message_id, conversation_id, type, status FROM ai_actions WHERE id=?',
            ).get(b.proposal_id) as
              | { id: string; member_id: string; message_id: string; conversation_id: string; type: string; status: string }
              | undefined)
          : undefined;
        if (
          !row ||
          row.member_id !== member.id ||
          row.message_id !== b.id ||
          row.conversation_id !== b.conversation ||
          row.type !== a.type ||
          row.status !== 'proposed'
        ) {
          throw new HttpError(400, 'invalid', '提案归属校验失败，请重新打开会话');
        }
      } else {
        // 旧客户端（不带 proposal_id）：保留正文正则校验的旧逻辑
        const msg = db.prepare("SELECT content FROM ai_messages WHERE id=? AND owner_id=? AND conversation_id=? AND role='assistant' AND deleted_at IS NULL")
          .get(b.id, member.id, b.conversation) as { content: string } | undefined;
        const block = msg?.content.match(/:::action\s*(\{[\s\S]*?\})\s*:::/);
        let type;
        try { type = JSON.parse(block?.[1] ?? '{}').type; } catch { type = null; }
        if (type !== a.type) throw new HttpError(400, 'invalid', '未找到匹配的本人提案，请重新打开会话');
      }
      if (a.type === 'transaction') {
        put('transactions', { amount: a.amount, type: a.tx_type, category: a.category, note: a.note, source: 'manual',
          confirm_status: 'confirmed', occurred_at: a.occurred_at + 'T04:00:00.000Z' });
      } else if (a.type === 'todo') {
        put('todos', { title: a.title, due_date: a.due_date ?? null, source_type: 'manual' });
      } else if (a.type === 'wishlist') {
        put('wishlist', { title: a.title, current_price: a.current_price ?? null, target_price: a.target_price ?? null, status: 'watching' });
      } else if (a.type === 'pantry') {
        // pantry：写入全家共享的冰箱库存（owner_id 由 upsertRow 记为提交人）
        put('pantry-items', {
          name: a.name,
          qty: a.qty ?? null,
          category: a.category ?? null,
          expiry_date: a.expiry_date ?? null,
          location: a.location ?? null,
        });
      } else if (a.type === 'recipe') {
        // recipe：写入全家共享的菜谱库（ingredients_json 为归一后的 [{name, qty}] JSON 字符串）
        put('recipes', {
          name: a.name,
          category: a.category ?? null,
          ingredients_json: a.ingredients_json ?? '[]',
          steps: a.steps ?? null,
        });
      } else if (a.type === 'handoff') {
        // v1.8 handoff：把 assignee_name_or_id 解析为真实成员后写入 task_handoffs（待对方接受：offered）
        const target = resolveMemberRef(db, a.assignee_name_or_id);
        if (!target) {
          throw new HttpError(409, 'assignee_not_found', `未找到成员「${a.assignee_name_or_id}」，请确认对方姓名或成员 ID`);
        }
        const ts = nowIso();
        const cols = ['id', 'owner_id', 'assignee_id', 'title', 'source_type', 'source_id', 'due_date', 'note', 'status', 'version', 'created_at', 'updated_at'];
        const vals: Array<string | number | null> = [
          result, member.id, target.id, a.title, a.source_type ?? 'ai', a.source_id ?? null,
          a.due_date ?? null, a.note ?? null, 'offered', 1, ts, ts,
        ];
        if (tableHasColumn(db, 'task_handoffs', 'assignee_name')) {
          cols.push('assignee_name');
          vals.push(target.name);
        }
        db.prepare(`INSERT INTO task_handoffs(${cols.join(', ')}) VALUES(${cols.map(() => '?').join(', ')})`).run(...vals);
      } else if (a.type === 'homework') {
        // v1.8 homework：写 homework（提交人本人，pending）；course_name 尽量匹配本人课表，匹配不到并入备注
        const ts = nowIso();
        let courseId: string | null = null;
        let description = a.description ?? null;
        if (a.course_name) {
          const course = db
            .prepare('SELECT id FROM courses WHERE name = ? AND deleted_at IS NULL ORDER BY (owner_id = ?) DESC, created_at ASC LIMIT 1')
            .get(a.course_name, member.id) as { id: string } | undefined;
          if (course) courseId = course.id;
          else description = `课程：${a.course_name}${description ? `\n${description}` : ''}`;
        }
        db.prepare(
          `INSERT INTO homework(id, owner_id, course_id, title, description, due_date, due_time, submit_status, created_at, updated_at)
           VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(result, member.id, courseId, a.title, description, a.due_date ?? null, a.due_time ?? null, 'pending', ts, ts);
      } else if (a.type === 'shift_exception') {
        // v1.8 shift_exception：写 shift_exceptions（template_id 取本人最早的有效班次模板；没有模板时明确报错而不是伪造）
        const tpl = db
          .prepare('SELECT id FROM shift_templates WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1 ORDER BY created_at ASC, rowid ASC LIMIT 1')
          .get(member.id) as { id: string } | undefined;
        if (!tpl) throw new HttpError(409, 'no_shift_template', '还没有可用的班次模板，请先在排班页创建班次后再登记换班或请假');
        const ts = nowIso();
        db.prepare(
          `INSERT INTO shift_exceptions(id, owner_id, template_id, date, kind, override_start, override_end, note, created_at, updated_at)
           VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(result, member.id, tpl.id, a.date, a.kind, a.override_start ?? null, a.override_end ?? null, a.note ?? null, ts, ts);
      } else if (a.type === 'reimbursement') {
        // v1.8 reimbursement：写 reimbursements（open，金额以分计，已结清为 0）
        const ts = nowIso();
        const cols = ['id', 'owner_id', 'title', 'counterparty', 'expected_amount_cents', 'settled_amount_cents', 'status', 'due_date', 'note', 'created_at', 'updated_at'];
        const vals: Array<string | number | null> = [
          result, member.id, a.title, a.counterparty ?? null, a.expected_amount_cents, 0, 'open', a.due_date ?? null, a.note ?? null, ts, ts,
        ];
        if (tableHasColumn(db, 'reimbursements', 'change_seq')) {
          cols.push('change_seq');
          const next = (db.prepare('SELECT COALESCE(MAX(change_seq), 0) + 1 AS n FROM reimbursements').get() as { n: number }).n;
          vals.push(next);
        }
        db.prepare(`INSERT INTO reimbursements(${cols.join(', ')}) VALUES(${cols.map(() => '?').join(', ')})`).run(...vals);
      } else if (a.type === 'memory') {
        // v1.8 memory：统一校验 §2 数据边界（健康/证件即使显式确认也禁止写入）
        const memBoundary = checkMemoryBoundary(a.content, a.category);
        if (memBoundary.blocked) {
          throw new HttpError(403, memBoundary.reasonCode ?? 'boundary_blocked_memory', memBoundary.reason ?? '受限内容禁止写入记忆');
        }
        const ts = nowIso();
        db.prepare(
          `INSERT INTO member_memories(id, owner_id, content, category, source, active, created_at, updated_at)
           VALUES(?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(result, member.id, a.content, a.category || 'preference', 'explicit', 1, ts, ts);
      } else {
        // shopping：写入家庭共享购物清单，added_by 记录提交人姓名；认领/打勾由家人在共享页操作
        put('shopping', { title: a.title, qty: a.qty ?? null, added_by: member.name });
      }

      // ai_actions：状态联动（表不存在 / 老消息无行时放行，兼容 1.4.1 会话）
      if (aiActionsTableExists(db)) {
        let row: { id: string } | undefined;
        if (b.proposal_id) {
          // 入口已严格校验；这里再带齐条件并限 status='proposed'，防并发重复提交
          row = db.prepare(
            "SELECT id FROM ai_actions WHERE id=? AND message_id=? AND member_id=? AND conversation_id=? AND type=? AND status='proposed'",
          ).get(b.proposal_id, b.id, member.id, b.conversation, a.type) as { id: string } | undefined;
          if (!row) throw new HttpError(400, 'invalid', '提案归属校验失败，请重新打开会话');
        } else {
          row = (db.prepare(
            "SELECT id FROM ai_actions WHERE message_id=? AND member_id=? AND type=? AND status='proposed' ORDER BY created_at ASC, rowid ASC LIMIT 1",
          ).get(b.id, member.id, a.type) ?? db.prepare(
            "SELECT id FROM ai_actions WHERE message_id=? AND member_id=? AND status='proposed' ORDER BY created_at ASC, rowid ASC LIMIT 1",
          ).get(b.id, member.id)) as { id: string } | undefined;
        }
        if (row) {
          const ts = nowIso();
          const targetTable = AI_RESULT_TABLES[a.type];
          let committedUpdatedAt = ts;
          if (targetTable) {
            try {
              const targetRow = db.prepare(`SELECT updated_at FROM ${targetTable} WHERE id = ?`).get(result) as { updated_at?: string } | undefined;
              if (targetRow?.updated_at) committedUpdatedAt = targetRow.updated_at;
            } catch { /* ignore */ }
          }
          const undoDeadlineAt = new Date(Date.now() + 24 * 3600 * 1000).toISOString();
          const receipt = JSON.stringify({
            result_id: result,
            kind: 'ai',
            type: a.type,
            at: ts,
            committed_updated_at: committedUpdatedAt,
            undo_deadline_at: undoDeadlineAt,
          });
          const sets = ["status='committed'", 'modified_json=?', 'result_id=?', 'receipt_json=?', 'committed_at=?'];
          const args: Array<string | null> = [JSON.stringify(a), result, receipt, ts];
          if (aiActionsHasColumn(db, 'updated_at')) {
            sets.push('updated_at=?');
            args.push(ts);
          }
          args.push(row.id);
          db.prepare(`UPDATE ai_actions SET ${sets.join(', ')} WHERE id=? AND status='proposed'`).run(...args);
        }
      }
    }
    db.prepare('INSERT INTO action_receipts(action_key,owner_id,result_id,created_at) VALUES(?,?,?,?)')
      .run(key, member.id, result, nowIso());
    return { repeated: false, id: result };
  }).immediate();
}

/**
 * 撤销一次已提交的动作（路由与离线测试共用）：
 *  - 优先按 ai_actions.result_id 找当前成员的已提交记录（proposed / 已撤销 / 非本人 → 404 或幂等）；
 *  - 兼容非 AI 动作与未独立落库的旧 AI 动作：走 action_receipts + 对应资源；
 *  - 事务内软删除创建物并保留回执（status=undone、undone_at、receipt_json.undo 追加）。
 */
export function undoActionCore(db: Db, memberId: string, resultId: string): { undone: true; repeated: boolean } {
  return db.transaction(() => {
    const ts = nowIso();
    type AiRow = { id: string; member_id: string; type: string; status: string; receipt_json: string | null };
    let aiRow: AiRow | undefined;
    if (aiActionsTableExists(db)) {
      aiRow = db.prepare(
        'SELECT id, member_id, type, status, receipt_json FROM ai_actions WHERE result_id=? ORDER BY committed_at DESC, rowid DESC LIMIT 1',
      ).get(resultId) as AiRow | undefined;
      if (aiRow && aiRow.member_id !== memberId) throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
    }
    if (aiRow) {
      if (aiRow.status === 'undone') return { undone: true as const, repeated: true };
      if (aiRow.status !== 'committed') throw new HttpError(404, 'not_found', '该提案尚未保存，无法撤销');
      const table = AI_RESULT_TABLES[aiRow.type];
      if (!table) throw new HttpError(400, 'invalid', '不支持的提案类型');
      // 解析回执中的撤销截止时间与提交时版本（§5.3 / §7）
      let receipt: Record<string, unknown> = {};
      try {
        const parsed = JSON.parse(aiRow.receipt_json ?? '{}');
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) receipt = parsed as Record<string, unknown>;
      } catch { /* 损坏回执按空对象处理 */ }
      if (typeof receipt.undo_deadline_at === 'string' && receipt.undo_deadline_at < ts) {
        throw new HttpError(409, 'undo_expired', '已超过撤销截止时间，请前往对应页面人工更正');
      }
      const expectedUpdatedAt =
        typeof receipt.committed_updated_at === 'string'
          ? receipt.committed_updated_at
          : typeof receipt.at === 'string'
            ? receipt.at
            : null;
      softDeleteOwned(db, memberId, table, resultId, ts, { expectedUpdatedAt });
      // 回执追加撤销信息（保留原 result/kind/type/at）
      receipt.undo = { at: ts, status: 'undone', by: memberId };
      const sets = ["status='undone'", 'undone_at=?', 'receipt_json=?'];
      const args: string[] = [ts, JSON.stringify(receipt)];
      if (aiActionsHasColumn(db, 'updated_at')) {
        sets.push('updated_at=?');
        args.push(ts);
      }
      args.push(aiRow.id);
      db.prepare(`UPDATE ai_actions SET ${sets.join(', ')} WHERE id=? AND status='committed'`).run(...args);
      return { undone: true as const, repeated: false };
    }

    // 非 AI 动作（renew / buy）或旧 AI 动作（尚无 ai_actions 行）：按回执找创建物
    const receiptRow = db.prepare('SELECT action_key, owner_id FROM action_receipts WHERE result_id=?')
      .get(resultId) as { action_key: string; owner_id: string } | undefined;
    if (!receiptRow || receiptRow.owner_id !== memberId) throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
    let parts: unknown;
    try { parts = JSON.parse(receiptRow.action_key); } catch { parts = null; }
    if (!Array.isArray(parts)) throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
    const kind = parts[0];

    if (kind === 'ai') {
      // 旧 AI 消息：结果 id 落在哪张表就删哪张（仅限本人）
      const tx = softDeleteOwned(db, memberId, 'transactions', resultId, ts);
      if (tx.found) return { undone: true as const, repeated: !tx.changed };
      const todo = softDeleteOwned(db, memberId, 'todos', resultId, ts);
      if (todo.found) return { undone: true as const, repeated: !todo.changed };
      const wish = softDeleteOwned(db, memberId, 'wishlist_items', resultId, ts);
      if (wish.found) return { undone: true as const, repeated: !wish.changed };
      const shopping = softDeleteOwned(db, memberId, 'shopping_items', resultId, ts);
      if (shopping.found) return { undone: true as const, repeated: !shopping.changed };
      const pantry = softDeleteOwned(db, memberId, 'pantry_items', resultId, ts);
      if (pantry.found) return { undone: true as const, repeated: !pantry.changed };
      const recipe = softDeleteOwned(db, memberId, 'recipes', resultId, ts);
      if (recipe.found) return { undone: true as const, repeated: !recipe.changed };
      for (const table of ['task_handoffs', 'homework', 'shift_exceptions', 'reimbursements', 'member_memories']) {
        const hit = softDeleteOwned(db, memberId, table, resultId, ts);
        if (hit.found) return { undone: true as const, repeated: !hit.changed };
      }
      throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
    }

    if (kind === 'renew' || kind === 'buy') {
      const tx = softDeleteOwned(db, memberId, 'transactions', resultId, ts);
      if (!tx.found) throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
      if (!tx.changed) return { undone: true as const, repeated: true };
      if (kind === 'renew' && typeof parts[1] === 'string' && typeof parts[2] === 'string') {
        // 仅当订阅仍停在本次提交推进后的日期时恢复原扣费日，避免覆盖之后的新续费
        const sub = db.prepare('SELECT id, next_billing_date, billing_cycle FROM subscriptions WHERE id=? AND deleted_at IS NULL')
          .get(parts[1]) as { id: string; next_billing_date: string; billing_cycle: string } | undefined;
        if (sub && advance(parts[2], String(sub.billing_cycle)) === sub.next_billing_date) {
          db.prepare('UPDATE subscriptions SET next_billing_date=?, updated_at=? WHERE id=?').run(parts[2], ts, parts[1]);
        }
      } else if (kind === 'buy' && typeof parts[2] === 'string') {
        db.prepare("UPDATE wishlist_items SET status='watching', updated_at=? WHERE id=? AND owner_id=? AND status='bought' AND deleted_at IS NULL")
          .run(ts, parts[2], memberId);
      }
      return { undone: true as const, repeated: false };
    }
    throw new HttpError(404, 'not_found', '未找到可撤销的本人记录');
  }).immediate();
}

type BatchResultItem =
  | {
      index: number;
      ok: true;
      repeated: boolean;
      id: string | null;
      status: 'committed' | 'repeated' | 'deduped';
      deduped?: boolean;
      duplicate_of?: number;
      proposal_id?: string | null;
    }
  | {
      index: number;
      ok: false;
      error: { code: string; message: string };
      status: 'failed';
      deduped?: boolean;
      duplicate_of?: number;
    };

type BatchRow = {
  id: string;
  member_id: string;
  status: 'committed' | 'partial' | 'failed' | 'undone';
  items_json: string;
  results_json: string;
  created_at: string;
  updated_at: string;
};

/** 幂等建表（schema.sql/migrateV21 已建；最小测试库兜底） */
function ensureActionBatches(db: Db): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS action_batches (
      id           TEXT PRIMARY KEY,
      member_id    TEXT NOT NULL,
      status       TEXT NOT NULL DEFAULT 'committed' CHECK (status IN ('committed','partial','failed','undone')),
      items_json   TEXT NOT NULL,
      results_json TEXT NOT NULL,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_action_batches_member ON action_batches(member_id, created_at);
  `);
}

function batchStatusOf(results: BatchResultItem[]): 'committed' | 'partial' | 'failed' {
  const okCount = results.filter((r) => r.ok).length;
  if (okCount === results.length) return 'committed';
  return okCount > 0 ? 'partial' : 'failed';
}

function runBatchItem(db: Db, member: Member, raw: unknown, index: number): BatchResultItem {
  try {
    const parsed = commitActionSchema.safeParse(raw);
    if (!parsed.success) {
      return { index, ok: false, error: { code: 'invalid', message: '请检查金额、日期和必填内容' }, status: 'failed' };
    }
    const r = commitActionCore(db, member, parsed.data);
    return {
      index,
      ok: true,
      repeated: r.repeated,
      id: r.id ?? null,
      status: r.repeated ? 'repeated' : 'committed',
    };
  } catch (err) {
    if (err instanceof HttpError) {
      return { index, ok: false, error: { code: err.code, message: err.message }, status: 'failed' };
    }
    return {
      index,
      ok: false,
      error: { code: 'failed', message: err instanceof Error ? err.message : '提交失败' },
      status: 'failed',
    };
  }
}

export function registerActions(app: FastifyInstance) {
  app.post('/api/actions/commit', async req => {
    const body = req.body;
    const isBatch =
      !!body && typeof body === 'object' && !Array.isArray(body) && Object.prototype.hasOwnProperty.call(body, 'items');
    if (isBatch) {
      const envelope = batchEnvelope.safeParse(body);
      if (!envelope.success) throw new HttpError(400, 'invalid', 'items 需为 1–20 条待提交动作');
      const db = getDb();
      ensureActionBatches(db);
      const items = envelope.data.items;
      const results: BatchResultItem[] = [];
      // 批内去重：完全相同条目只提交一次；首条成功后其余记为 deduped（repeated=true，同一 id）
      const seenByKey = new Map<string, { result: BatchResultItem; index: number }>();
      items.forEach((item, index) => {
        const key = JSON.stringify(item);
        const prior = seenByKey.get(key);
        if (prior && prior.result.ok) {
          results.push({
            index,
            ok: true,
            repeated: true,
            id: prior.result.id,
            status: 'deduped',
            deduped: true,
            duplicate_of: prior.index,
          });
          return;
        }
        const r = runBatchItem(db, req.member, item, index);
        results.push(r);
        if (!prior && r.ok) seenByKey.set(key, { result: r, index });
      });
      const succeeded = results.filter((r) => r.ok).length;
      const failed = results.length - succeeded;
      const status = batchStatusOf(results);
      const batchId = randomUUID();
      const ts = nowIso();
      db.prepare(
        `INSERT INTO action_batches (id, member_id, status, items_json, results_json, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
      ).run(batchId, req.member.id, status, JSON.stringify(items), JSON.stringify(results), ts, ts);
      return { batch_id: batchId, status, results, succeeded, failed };
    }
    const parsed = commitActionSchema.safeParse(body);
    if (!parsed.success) throw new HttpError(400, 'invalid', '请检查金额、日期和必填内容');
    return commitActionCore(getDb(), req.member, parsed.data);
  });

  // §10.3.5 部分失败重试：仅重试该批次上次失败的条目；成功条目不会重复提交
  app.post('/api/actions/batch/:batchId/retry', async req => {
    const idp = z.object({ batchId: id }).safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid', '缺少批次 id');
    const db = getDb();
    ensureActionBatches(db);
    const row = db.prepare('SELECT * FROM action_batches WHERE id = ? AND member_id = ?').get(idp.data.batchId, req.member.id) as BatchRow | undefined;
    if (!row) throw new HttpError(404, 'not_found', '未找到该批次');
    if (row.status === 'undone') throw new HttpError(409, 'batch_undone', '该批次已撤销，无法重试');
    let items: unknown[];
    let results: BatchResultItem[];
    try {
      items = JSON.parse(row.items_json) as unknown[];
      results = JSON.parse(row.results_json) as BatchResultItem[];
    } catch {
      throw new HttpError(500, 'invalid_batch', '批次记录损坏');
    }
    const data = req.body && typeof req.body === 'object' ? (req.body as Record<string, unknown>) : {};
    const requestedIndexes = Array.isArray(data['indexes'])
      ? data['indexes'].filter((n): n is number => typeof n === 'number' && Number.isInteger(n) && n >= 0 && n < items.length)
      : null;
    const retryIndexes = results
      .filter((r) => !r.ok && (requestedIndexes ? requestedIndexes.includes(r.index) : true))
      .map((r) => r.index);
    if (retryIndexes.length === 0) {
      const succeeded = results.filter((r) => r.ok).length;
      return { batch_id: row.id, status: row.status, retried: 0, results, succeeded, failed: results.length - succeeded };
    }
    const nextResults = [...results];
    for (const idx of retryIndexes) {
      const r = runBatchItem(db, req.member, items[idx], idx);
      nextResults[idx] = { ...r, ...(r.ok ? { repeated: r.repeated } : {}) } as BatchResultItem;
    }
    const succeeded = nextResults.filter((r) => r.ok).length;
    const failed = nextResults.length - succeeded;
    const status = batchStatusOf(nextResults);
    const ts = nowIso();
    db.prepare('UPDATE action_batches SET status = ?, results_json = ?, updated_at = ? WHERE id = ? AND member_id = ?').run(
      status,
      JSON.stringify(nextResults),
      ts,
      row.id,
      req.member.id,
    );
    return { batch_id: row.id, status, retried: retryIndexes.length, results: nextResults, succeeded, failed };
  });

  // §10.3.5 批量撤销：撤销该批次中所有已提交的结果（逐项隔离失败）
  app.post('/api/actions/batch/:batchId/undo', async req => {
    const idp = z.object({ batchId: id }).safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid', '缺少批次 id');
    const db = getDb();
    ensureActionBatches(db);
    const row = db.prepare('SELECT * FROM action_batches WHERE id = ? AND member_id = ?').get(idp.data.batchId, req.member.id) as BatchRow | undefined;
    if (!row) throw new HttpError(404, 'not_found', '未找到该批次');
    let results: BatchResultItem[];
    try {
      results = JSON.parse(row.results_json) as BatchResultItem[];
    } catch {
      throw new HttpError(500, 'invalid_batch', '批次记录损坏');
    }
    const undoResults: Array<{ index: number; id: string | null; ok: boolean; undone?: boolean; repeated?: boolean; error?: string }> = [];
    let undone = 0;
    let repeated = 0;
    for (const r of results) {
      if (!r.ok || !r.id) {
        undoResults.push({ index: r.index, id: r.ok ? r.id : null, ok: false, error: r.ok ? 'no_result_id' : r.error.code });
        continue;
      }
      try {
        const u = undoActionCore(db, req.member.id, r.id);
        if (u.repeated) repeated += 1;
        else undone += 1;
        undoResults.push({ index: r.index, id: r.id, ok: true, undone: u.undone, repeated: u.repeated });
      } catch (err) {
        undoResults.push({ index: r.index, id: r.id, ok: false, error: err instanceof Error ? err.message : 'undo_failed' });
      }
    }
    const ts = nowIso();
    db.prepare('UPDATE action_batches SET status = ?, updated_at = ? WHERE id = ? AND member_id = ?').run('undone', ts, row.id, req.member.id);
    return { batch_id: row.id, status: 'undone', undone, repeated, failed: undoResults.filter((u) => !u.ok).length, results: undoResults };
  });

  // 撤销已提交动作：按 result id 定位；重复撤销幂等；非本人/未提交/不存在一律 404
  app.post('/api/actions/undo', async req => {
    const parsed = z.object({ id }).safeParse(req.body);
    if (!parsed.success) throw new HttpError(400, 'invalid', '缺少要撤销的记录 id');
    return undoActionCore(getDb(), req.member.id, parsed.data.id);
  });
}
