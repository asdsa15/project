/**
 * LifeOS v1.9 §4.3 闭环 2（C4）· 家庭聊天服务端增量路由 `registerFamilyChatRoutes(app)`
 *
 *   GET  /api/family/chat/unread
 *        → { last_read_seq, unread_count, unread_seqs: number[], max_seq }
 *        未读定义：seq > last_read_seq AND owner_id != 当前成员 AND deleted_at IS NULL（family_messages 全家可见）。
 *        无 member_chat_reads 行时 last_read_seq=0 → 全部他人未删消息计入未读（新成员首次调用不回填历史，
 *        避免“看似已读其实没看”；客户端首次进入会话后可自行调 POST /read 推进游标）。
 *
 *   POST /api/family/chat/read   body { last_read_seq: number }
 *        → { last_read_seq, previous_last_read_seq, advanced, clamped, max_seq, unread_count, unread_seqs }
 *        校验：必须是 ≥0 的整数（否则 400 validation_error）；超过当前最大 seq 时 clamp 到 max_seq（clamped=true）。
 *        单调推进：UPSERT member_chat_reads，`MAX(existing, new)`，绝不回退；只能写调用者自己的游标。
 *
 *   POST /api/family/chat/messages/:id/convert
 *        body { target: 'handoff'|'todo'|'shopping'|'ledger', ...字段 }（字段见下）
 *        → 200 { created, idempotent, target, linked_entity_type, linked_entity_id, linked_status, entity, message }
 *        长按消息转任务：
 *          - 仅当消息存在且未删除（否则 404 not_found）；任何可读该消息的家庭成员都可发起，创建实体归发起人 owner_id；
 *          - 幂等去重：同一消息 + 同一 target 重复请求返回既有实体（created=false, idempotent=true, HTTP 200）；
 *            消息已关联到其它类型/其它实体 → 409 already_linked（除非旧关联实体已软删，可重新转）；
 *          - handoff：assignee_id 必填（存在的其他成员，不能是自己）；title 缺省取消息正文（图片消息用占位标题）；
 *            source_type='family_message', source_id=<msgId>，依赖唯一索引 ux_task_handoffs_source(owner_id, source_type, source_id) 兜底去重；
 *            提交后发 task_handoff(offered) 事件（→ 规则 linked_message_status_sync 回写原消息 linked_entity_* 并广播 family_message.linked_update）。
 *          - todo：source_type='manual'，source_key='family_message:<msgId>:<memberId>'（todos.source_type CHECK 不含 family_message，故用 source_key 去重）。
 *          - shopping：shopping_items 无来源列，依赖消息 linked_entity_* 指针去重（同进程同步事务，无竞态）。
 *          - ledger：transactions，dedup_hash='family_message:<msgId>:<memberId>'（唯一索引兜底），source='manual'，confirm_status='confirmed'，is_shared=0（私有）。
 *            amount 必填正数，type 缺省 'expense'，note 缺省取消息正文。
 *          - todo/shopping/ledger 提交后：回写原消息 linked_entity_type/id（触发器推进 change_seq），广播
 *            family_message 事件 action='linked_update'（payload 仅 linked_status/实体类型/ID/seq，无正文）。
 *        「接手/完成」沿用既有 POST /api/task-handoffs/:id/respond；状态变化由 v17/handoffs.ts 发 task_handoff 事件 →
 *        规则 linked_message_status_sync 广播 family_message.linked_update；同时 GET 消息时由 decorateFamilyMessageRow
 *        实时 join 返回 `linked_status`（handoff→task_handoffs.status；todo→completed/open；shopping→done/open；ledger→pending/recorded）。
 *
 * 字段契约（给 app 代理）：消息行新增/规范化字段见 lib/resources.ts decorateFamilyMessageRow：
 *   mentions: string[]、reply_to: null | {id, unavailable:false, owner_id, author_name, content, image_url, seq, created_at}
 *                              | {id, unavailable:true, text:'原消息不可用'}、reply_unavailable: boolean、linked_status: string | null。
 * 事件帧（SSE）见 routes/events.ts。
 */
import type { FastifyInstance } from 'fastify';
import { randomInt, randomUUID } from 'node:crypto';
import { getDb, nowIso } from '../db/index.js';
import { HttpError, validDay } from '../lib/sync.js';
import { shanghaiToday } from '../lib/recurring.js';
import {
  decorateFamilyMessageRow,
  resolveLinkedStatus,
  FAMILY_MESSAGE_SERVER_MANAGED_FIELDS,
} from '../lib/resources.js';
import { publishAfterCommit, taskHandoffEvent, familyMessageEvent } from '../lib/event-bus.js';
import { ensureAutomationRuleSubscriptions } from '../lib/rules.js';
import { ensureSseBusSubscription } from './events.js';

type Db = ReturnType<typeof getDb>;
type Member = { id: string; role?: string };

const CONVERT_TARGETS = ['handoff', 'todo', 'shopping', 'ledger'] as const;
type ConvertTarget = (typeof CONVERT_TARGETS)[number];

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function validationError(message: string): HttpError {
  return new HttpError(400, 'validation_error', message);
}

function optTrimmed(v: unknown, field: string, maxLen: number): string | undefined {
  if (v === undefined || v === null) return undefined;
  if (typeof v !== 'string') throw validationError(`${field} 必须是字符串`);
  const t = v.trim();
  if (t.length > maxLen) throw validationError(`${field} 过长（最多 ${maxLen} 字符）`);
  return t === '' ? undefined : t;
}

function requireIntField(v: unknown, field: string): number {
  if (typeof v !== 'number' || !Number.isFinite(v) || !Number.isInteger(v)) {
    throw validationError(`${field} 必须是非负整数`);
  }
  if (v < 0) throw validationError(`${field} 必须是非负整数`);
  return v;
}

/** 当前最大 seq（含软删行，用作游标 clamp 上界）。 */
function maxMessageSeq(db: Db): number {
  const row = db.prepare('SELECT COALESCE(MAX(seq), 0) AS m FROM family_messages').get() as { m: number };
  return Number(row?.m) || 0;
}

function readCursor(db: Db, memberId: string): number {
  const row = db.prepare('SELECT last_read_seq FROM member_chat_reads WHERE member_id = ?').get(memberId) as
    | { last_read_seq: number }
    | undefined;
  return Number(row?.last_read_seq) || 0;
}

/** 未读消息 seq 列表（升序）：seq > last_read_seq AND owner_id != 当前成员 AND deleted_at IS NULL。 */
function unreadSeqsOf(db: Db, memberId: string, lastReadSeq: number): number[] {
  const rows = db
    .prepare(
      `SELECT seq FROM family_messages
        WHERE seq IS NOT NULL AND seq > ? AND owner_id != ? AND deleted_at IS NULL
        ORDER BY seq ASC`,
    )
    .all(lastReadSeq, memberId) as Array<{ seq: number }>;
  return rows.map((r) => Number(r.seq)).filter((n) => Number.isFinite(n));
}

function getMessageRow(db: Db, id: string): Record<string, unknown> | undefined {
  return db.prepare('SELECT * FROM family_messages WHERE id = ?').get(id) as Record<string, unknown> | undefined;
}

/** 关联实体是否仍存活（未软删）。用于判断“重复转同类”还是“旧关联已删除可重转”。 */
function linkedEntityAlive(db: Db, type: string | null, id: string | null): boolean {
  if (!type || !id) return false;
  const tableMap: Record<string, { table: string; deletedCol?: string }> = {
    handoff: { table: 'task_handoffs', deletedCol: 'deleted_at' },
    task_handoff: { table: 'task_handoffs', deletedCol: 'deleted_at' },
    todo: { table: 'todos', deletedCol: 'deleted_at' },
    shopping: { table: 'shopping_items', deletedCol: 'deleted_at' },
    shopping_item: { table: 'shopping_items', deletedCol: 'deleted_at' },
    ledger: { table: 'transactions', deletedCol: 'deleted_at' },
    transaction: { table: 'transactions', deletedCol: 'deleted_at' },
  };
  const meta = tableMap[type];
  if (!meta) return false;
  const sql = meta.deletedCol
    ? `SELECT 1 AS x FROM ${meta.table} WHERE id = ? AND ${meta.deletedCol} IS NULL`
    : `SELECT 1 AS x FROM ${meta.table} WHERE id = ?`;
  return db.prepare(sql).get(id) !== undefined;
}

/** 实体类型归一（handoff/todo/shopping/ledger）。 */
function normalizeLinkedType(t: string | null | undefined): ConvertTarget | null {
  if (!t) return null;
  if (t === 'handoff' || t === 'task_handoff') return 'handoff';
  if (t === 'todo') return 'todo';
  if (t === 'shopping' || t === 'shopping_item') return 'shopping';
  if (t === 'ledger' || t === 'transaction') return 'ledger';
  return null;
}

const RECEIPT_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
function randomReceiptSegment(len: number): string {
  let out = '';
  for (let i = 0; i < len; i += 1) out += RECEIPT_ALPHABET[randomInt(RECEIPT_ALPHABET.length)];
  return out;
}
function newReceiptNo(db: Db): string {
  const day = shanghaiToday(new Date()).ymd.replace(/-/g, '');
  const exists = db.prepare('SELECT 1 AS x FROM task_handoffs WHERE receipt_no = ? LIMIT 1');
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const candidate = `HO-${day}-${randomReceiptSegment(4)}`;
    if (exists.get(candidate) === undefined) return candidate;
  }
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const candidate = `HO-${day}-${randomReceiptSegment(8)}`;
    if (exists.get(candidate) === undefined) return candidate;
  }
  throw new HttpError(500, 'receipt_exhausted', '无法生成唯一回执号');
}

function defaultTitleFromMessage(row: Record<string, unknown>, fallback: string): string {
  const content = typeof row.content === 'string' ? row.content.trim() : '';
  if (!content) return fallback;
  const firstLine = content.split(/\r?\n/)[0]!.trim();
  return (firstLine || fallback).slice(0, 200);
}

/** 关联实体行（含软删）查回，用于幂等返回。 */
function findLinkedEntity(db: Db, target: ConvertTarget, memberId: string, messageId: string, linkedId: string | null): Record<string, unknown> | undefined {
  if (target === 'handoff') {
    if (linkedId) {
      const row = db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(linkedId) as Record<string, unknown> | undefined;
      if (row) return row;
    }
    return db
      .prepare(
        `SELECT * FROM task_handoffs
          WHERE owner_id = ? AND source_type = 'family_message' AND source_id = ? AND deleted_at IS NULL
          ORDER BY created_at DESC, id DESC LIMIT 1`,
      )
      .get(memberId, messageId) as Record<string, unknown> | undefined;
  }
  if (target === 'todo') {
    if (linkedId) {
      const row = db.prepare('SELECT * FROM todos WHERE id = ?').get(linkedId) as Record<string, unknown> | undefined;
      if (row) return row;
    }
    return db
      .prepare(`SELECT * FROM todos WHERE source_key = ? AND deleted_at IS NULL LIMIT 1`)
      .get(`family_message:${messageId}:${memberId}`) as Record<string, unknown> | undefined;
  }
  if (target === 'shopping') {
    if (!linkedId) return undefined;
    return db.prepare('SELECT * FROM shopping_items WHERE id = ?').get(linkedId) as Record<string, unknown> | undefined;
  }
  // ledger
  if (linkedId) {
    const row = db.prepare('SELECT * FROM transactions WHERE id = ?').get(linkedId) as Record<string, unknown> | undefined;
    if (row) return row;
  }
  return db
    .prepare('SELECT * FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1')
    .get(`family_message:${messageId}:${memberId}`) as Record<string, unknown> | undefined;
}

export async function registerFamilyChatRoutes(app: FastifyInstance): Promise<void> {
  // 事件总线事务钩子 + 规则订阅（幂等）+ SSE 转发订阅（幂等），保证 convert / handoff 事件能被规则实时消费
  ensureAutomationRuleSubscriptions();
  ensureSseBusSubscription();

  // ------------------------------------------------------------------
  // 1) 未读
  // ------------------------------------------------------------------
  app.get('/api/family/chat/unread', async (req) => {
    const db = getDb();
    const memberId = req.member.id;
    const lastReadSeq = readCursor(db, memberId);
    const unreadSeqs = unreadSeqsOf(db, memberId, lastReadSeq);
    return {
      last_read_seq: lastReadSeq,
      unread_count: unreadSeqs.length,
      unread_seqs: unreadSeqs,
      max_seq: maxMessageSeq(db),
    };
  });

  // ------------------------------------------------------------------
  // 2) 推进已读游标（单调）
  // ------------------------------------------------------------------
  app.post('/api/family/chat/read', async (req) => {
    const db = getDb();
    const memberId = req.member.id;
    if (!isPlainObject(req.body)) throw validationError('请求体必须是 JSON 对象');
    const requested = requireIntField(req.body.last_read_seq, 'last_read_seq');
    const maxSeq = maxMessageSeq(db);
    const clamped = requested > maxSeq;
    const target = clamped ? maxSeq : requested;
    const previous = readCursor(db, memberId);
    const ts = nowIso();
    // 单调推进：取 MAX(existing, target)；无行则插入。只能写调用者自己的游标（memberId 来自鉴权身份）。
    db.prepare(
      `INSERT INTO member_chat_reads (member_id, last_read_seq, updated_at)
       VALUES (?, ?, ?)
       ON CONFLICT(member_id) DO UPDATE SET
         last_read_seq = MAX(member_chat_reads.last_read_seq, excluded.last_read_seq),
         updated_at = CASE WHEN excluded.last_read_seq > member_chat_reads.last_read_seq
                           THEN excluded.updated_at ELSE member_chat_reads.updated_at END`,
    ).run(memberId, target, ts);
    const lastReadSeq = readCursor(db, memberId);
    const unreadSeqs = unreadSeqsOf(db, memberId, lastReadSeq);
    return {
      last_read_seq: lastReadSeq,
      previous_last_read_seq: previous,
      advanced: lastReadSeq > previous,
      clamped,
      max_seq: maxSeq,
      unread_count: unreadSeqs.length,
      unread_seqs: unreadSeqs,
    };
  });

  // ------------------------------------------------------------------
  // 3) 消息转任务（handoff / todo / shopping / ledger），同一消息+目标幂等
  // ------------------------------------------------------------------
  app.post('/api/family/chat/messages/:id/convert', async (req, reply) => {
    const db = getDb();
    const member = req.member as Member;
    const memberId = member.id;
    const messageId = String((req.params as { id?: string }).id ?? '');
    if (!isPlainObject(req.body)) throw validationError('请求体必须是 JSON 对象');
    const body = req.body;
    const target = body.target;
    if (typeof target !== 'string' || !(CONVERT_TARGETS as readonly string[]).includes(target)) {
      throw validationError("target 只能是 handoff/todo/shopping/ledger 之一");
    }
    const tgt = target as ConvertTarget;

    const msg = getMessageRow(db, messageId);
    if (!msg || msg.deleted_at) throw new HttpError(404, 'not_found', '消息不存在或已删除');

    const decorated = (row: Record<string, unknown> | undefined): Record<string, unknown> =>
      decorateFamilyMessageRow(db, row as Record<string, unknown>, member as { id?: string; role?: string });

    const respondIdempotent = (entity: Record<string, unknown>): Record<string, unknown> => {
      const freshMsg = getMessageRow(db, messageId);
      const linkedId = String(entity.id);
      reply.code(200);
      return {
        created: false,
        idempotent: true,
        target: tgt,
        linked_entity_type: tgt,
        linked_entity_id: linkedId,
        linked_status: resolveLinkedStatus(db, tgt, linkedId),
        entity,
        message: decorated(freshMsg),
      };
    };

    // 已关联判定：指向同一 target 且实体存活 → 幂等返回既有；指向其它 target（存活）→ 409；旧关联已删 → 允许重新转
    const linkedType = normalizeLinkedType(msg.linked_entity_type as string | null);
    const linkedIdRaw = (msg.linked_entity_id as string | null) ?? null;
    if (linkedType && linkedIdRaw) {
      const linkedAlive = linkedEntityAlive(db, msg.linked_entity_type as string, linkedIdRaw);
      if (linkedAlive) {
        if (linkedType === tgt) {
          const existing = findLinkedEntity(db, tgt, memberId, messageId, linkedIdRaw);
          if (existing) return respondIdempotent(existing);
        } else {
          throw new HttpError(409, 'already_linked', '该消息已关联其它任务，不能重复转换', {
            linked_entity_type: linkedType,
            linked_entity_id: linkedIdRaw,
          });
        }
      }
    }

    const now = nowIso();
    const content = typeof msg.content === 'string' ? msg.content : '';

    // ---------- 预校验 + 构造（事务外做字段校验，事务内只写库） ----------
    if (tgt === 'handoff') {
      const assigneeId = optTrimmed(body.assignee_id, 'assignee_id', 128);
      if (!assigneeId) throw validationError('assignee_id 不能为空');
      if (assigneeId === memberId) throw validationError('不能把任务交接给自己：assignee_id 必须为其他成员');
      const assignee = db.prepare('SELECT id FROM members WHERE id = ? AND deleted_at IS NULL').get(assigneeId) as
        | { id: string }
        | undefined;
      if (!assignee) throw validationError('assignee_id 不是存在的家庭成员');
      const title = (optTrimmed(body.title, 'title', 500) ?? defaultTitleFromMessage(msg, '来自家庭聊天的任务')).slice(0, 500);
      const dueDateRaw = optTrimmed(body.due_date, 'due_date', 10);
      if (dueDateRaw !== undefined && !validDay(dueDateRaw)) throw validationError('due_date 必须为 YYYY-MM-DD 格式的合法日期');
      const dueDate = dueDateRaw ?? null;
      const noteRaw = typeof body.note === 'string' ? body.note : undefined;
      if (noteRaw !== undefined && noteRaw.length > 5000) throw validationError('note 过长（最多 5000 字符）');
      const note = noteRaw === undefined || noteRaw === '' ? null : noteRaw;

      // 去重（同 owner + 来源消息）：先查既有
      const existing = db
        .prepare(
          `SELECT * FROM task_handoffs
            WHERE owner_id = ? AND source_type = 'family_message' AND source_id = ? AND deleted_at IS NULL
            ORDER BY created_at DESC, id DESC LIMIT 1`,
        )
        .get(memberId, messageId) as Record<string, unknown> | undefined;
      if (existing) return respondIdempotent(existing);

      const handoffId = randomUUID();
      let insertedId: string | null = null;
      const run = db.transaction((): Record<string, unknown> => {
        const receiptNo = newReceiptNo(db);
        const info = db
          .prepare(
            `INSERT OR IGNORE INTO task_handoffs
               (id, owner_id, assignee_id, title, source_type, source_id, due_date, note, status, version,
                accepted_by, receipt_no, responded_at, created_at, updated_at, deleted_at)
             VALUES (?, ?, ?, ?, 'family_message', ?, ?, ?, 'offered', 1, NULL, ?, NULL, ?, ?, NULL)`,
          )
          .run(handoffId, memberId, assigneeId, title, messageId, dueDate, note, receiptNo, now, now);
        if (info.changes === 1) {
          insertedId = handoffId;
          const row = db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(handoffId) as Record<string, unknown>;
          // 提交后派发：task_handoff(offered) → SSE 推给 owner+assignee；规则 linked_message_status_sync 回写原消息并广播 family_message.linked_update
          publishAfterCommit(db, taskHandoffEvent(row, 'offered'));
          return row;
        }
        // 唯一索引冲突（不同 owner 的并发/重复 push 等）：回读已有行
        const dup = db
          .prepare(
            `SELECT * FROM task_handoffs
              WHERE owner_id = ? AND source_type = 'family_message' AND source_id = ? AND deleted_at IS NULL LIMIT 1`,
          )
          .get(memberId, messageId) as Record<string, unknown> | undefined;
        if (dup) return dup;
        throw new HttpError(409, 'conflict', '交接已存在，请刷新后重试');
      });
      const entity = run();
      if (insertedId === null) return respondIdempotent(entity);
      reply.code(201);
      const linkedId = String(entity.id);
      return {
        created: true,
        idempotent: false,
        target: tgt,
        linked_entity_type: tgt,
        linked_entity_id: linkedId,
        linked_status: resolveLinkedStatus(db, tgt, linkedId),
        entity,
        message: decorated(getMessageRow(db, messageId)),
      };
    }

    if (tgt === 'todo') {
      const title = (optTrimmed(body.title, 'title', 500) ?? defaultTitleFromMessage(msg, '来自家庭聊天的待办')).slice(0, 500);
      const dueDateRaw = optTrimmed(body.due_date, 'due_date', 10);
      if (dueDateRaw !== undefined && !validDay(dueDateRaw)) throw validationError('due_date 必须为 YYYY-MM-DD 格式的合法日期');
      const dueDate = dueDateRaw ?? null;
      const sourceKey = `family_message:${messageId}:${memberId}`;
      const existing = db
        .prepare('SELECT * FROM todos WHERE source_key = ? AND deleted_at IS NULL LIMIT 1')
        .get(sourceKey) as Record<string, unknown> | undefined;
      if (existing) return respondIdempotent(existing);

      const todoId = randomUUID();
      let insertedId: string | null = null;
      const run = db.transaction((): Record<string, unknown> => {
        const info = db
          .prepare(
            `INSERT OR IGNORE INTO todos (id, owner_id, title, due_date, is_completed, source_type, source_key, created_at, updated_at)
             VALUES (?, ?, ?, ?, 0, 'manual', ?, ?, ?)`,
          )
          .run(todoId, memberId, title, dueDate, sourceKey, now, now);
        if (info.changes === 1) {
          insertedId = todoId;
          const row = db.prepare('SELECT * FROM todos WHERE id = ?').get(todoId) as Record<string, unknown>;
          db.prepare(
            `UPDATE family_messages
                SET linked_entity_type = 'todo', linked_entity_id = ?, updated_at = ?
              WHERE id = ? AND deleted_at IS NULL`,
          ).run(todoId, now, messageId);
          const fresh = getMessageRow(db, messageId) as Record<string, unknown>;
          publishAfterCommit(
            db,
            familyMessageEvent(fresh, 'linked_update', {
              linked_entity_type: 'todo',
              linked_entity_id: todoId,
              linked_status: resolveLinkedStatus(db, 'todo', todoId),
            }),
          );
          return row;
        }
        const dup = db.prepare('SELECT * FROM todos WHERE source_key = ? AND deleted_at IS NULL LIMIT 1').get(sourceKey) as
          | Record<string, unknown>
          | undefined;
        if (dup) return dup;
        throw new HttpError(409, 'conflict', '待办已存在，请刷新后重试');
      });
      const entity = run();
      if (insertedId === null) return respondIdempotent(entity);
      reply.code(201);
      const linkedId = String(entity.id);
      return {
        created: true,
        idempotent: false,
        target: tgt,
        linked_entity_type: tgt,
        linked_entity_id: linkedId,
        linked_status: resolveLinkedStatus(db, tgt, linkedId),
        entity,
        message: decorated(getMessageRow(db, messageId)),
      };
    }

    if (tgt === 'shopping') {
      const title = (optTrimmed(body.title, 'title', 500) ?? defaultTitleFromMessage(msg, '来自家庭聊天的购物项')).slice(0, 500);
      const qtyRaw = body.qty;
      let qty: string | null = null;
      if (qtyRaw !== undefined && qtyRaw !== null) {
        if (typeof qtyRaw === 'number' && Number.isFinite(qtyRaw)) qty = String(qtyRaw);
        else if (typeof qtyRaw === 'string') qty = qtyRaw.trim().slice(0, 100) || null;
        else throw validationError('qty 必须是字符串或数字');
      }
      // 指针去重：同消息已指向存活 shopping 项则幂等返回
      if (linkedType === 'shopping' && linkedIdRaw && linkedEntityAlive(db, 'shopping_item', linkedIdRaw)) {
        const existing = db.prepare('SELECT * FROM shopping_items WHERE id = ?').get(linkedIdRaw) as Record<string, unknown> | undefined;
        if (existing) return respondIdempotent(existing);
      }
      const itemId = randomUUID();
      const run = db.transaction((): Record<string, unknown> => {
        // 重读消息，避免事务外判定与写入间的不一致（同步单进程下其实无并发，但保持严谨）
        const cur = getMessageRow(db, messageId) as Record<string, unknown>;
        if (cur.linked_entity_type && cur.linked_entity_id && cur.linked_entity_id !== itemId) {
          throw new HttpError(409, 'already_linked', '该消息已关联其它任务，不能重复转换');
        }
        db.prepare(
          `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, claimed_by, is_done, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, NULL, 0, ?, ?)`,
        ).run(itemId, memberId, title, qty, memberId, now, now);
        db.prepare(
          `UPDATE family_messages
              SET linked_entity_type = 'shopping', linked_entity_id = ?, updated_at = ?
            WHERE id = ? AND deleted_at IS NULL`,
        ).run(itemId, now, messageId);
        const fresh = getMessageRow(db, messageId) as Record<string, unknown>;
        publishAfterCommit(
          db,
          familyMessageEvent(fresh, 'linked_update', {
            linked_entity_type: 'shopping',
            linked_entity_id: itemId,
            linked_status: 'open',
          }),
        );
        return db.prepare('SELECT * FROM shopping_items WHERE id = ?').get(itemId) as Record<string, unknown>;
      });
      const entity = run();
      reply.code(201);
      return {
        created: true,
        idempotent: false,
        target: tgt,
        linked_entity_type: tgt,
        linked_entity_id: itemId,
        linked_status: 'open',
        entity,
        message: decorated(getMessageRow(db, messageId)),
      };
    }

    // ---------- ledger（transactions） ----------
    const amount = body.amount;
    if (typeof amount !== 'number' || !Number.isFinite(amount) || amount <= 0) {
      throw validationError('amount 必须是大于 0 的数字（元）');
    }
    const rounded = Math.round(amount * 100) / 100;
    if (rounded <= 0) throw validationError('amount 必须大于 0');
    const typeRaw = body.type === undefined || body.type === null || body.type === '' ? 'expense' : body.type;
    if (typeRaw !== 'expense' && typeRaw !== 'income') throw validationError("type 只能是 expense 或 income");
    const txnType = typeRaw as 'expense' | 'income';
    const category = optTrimmed(body.category, 'category', 64) ?? null;
    let note: string | null;
    if (body.note === undefined || body.note === null) {
      note = content.trim() ? content.trim().slice(0, 500) : null;
    } else if (typeof body.note === 'string') {
      if (body.note.length > 1000) throw validationError('note 过长（最多 1000 字符）');
      note = body.note === '' ? null : body.note;
    } else {
      throw validationError('note 必须是字符串');
    }
    let occurredAt = now;
    if (body.occurred_at !== undefined && body.occurred_at !== null && body.occurred_at !== '') {
      if (typeof body.occurred_at !== 'string' || body.occurred_at.length > 40) throw validationError('occurred_at 必须是时间字符串');
      occurredAt = body.occurred_at;
    }
    const dedupHash = `family_message:${messageId}:${memberId}`;
    const existing = db
      .prepare('SELECT * FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1')
      .get(dedupHash) as Record<string, unknown> | undefined;
    if (existing) return respondIdempotent(existing);

    const txnId = randomUUID();
    let insertedId: string | null = null;
    const run = db.transaction((): Record<string, unknown> => {
      const info = db
        .prepare(
          `INSERT OR IGNORE INTO transactions
             (id, owner_id, amount, type, category, source, dedup_hash, confirm_status, note, kind, is_shared, occurred_at, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, 'manual', ?, 'confirmed', ?, 'payment', 0, ?, ?, ?)`,
        )
        .run(txnId, memberId, rounded, txnType, category, dedupHash, note, occurredAt, now, now);
      if (info.changes === 1) {
        insertedId = txnId;
        const row = db.prepare('SELECT * FROM transactions WHERE id = ?').get(txnId) as Record<string, unknown>;
        db.prepare(
          `UPDATE family_messages
              SET linked_entity_type = 'ledger', linked_entity_id = ?, updated_at = ?
            WHERE id = ? AND deleted_at IS NULL`,
        ).run(txnId, now, messageId);
        const fresh = getMessageRow(db, messageId) as Record<string, unknown>;
        publishAfterCommit(
          db,
          familyMessageEvent(fresh, 'linked_update', {
            linked_entity_type: 'ledger',
            linked_entity_id: txnId,
            linked_status: 'recorded',
          }),
        );
        return row;
      }
      const dup = db.prepare('SELECT * FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1').get(dedupHash) as
        | Record<string, unknown>
        | undefined;
      if (dup) return dup;
      throw new HttpError(409, 'conflict', '账目已存在，请刷新后重试');
    });
    const entity = run();
    if (insertedId === null) return respondIdempotent(entity);
    reply.code(201);
    return {
      created: true,
      idempotent: false,
      target: tgt,
      linked_entity_type: tgt,
      linked_entity_id: txnId,
      linked_status: 'recorded',
      entity,
      message: decorated(getMessageRow(db, messageId)),
    };
  });
}

// 保留导出，防止未使用告警并供文档/测试引用“服务端托管字段”清单
export const FAMILY_CHAT_SERVER_MANAGED_FIELDS = FAMILY_MESSAGE_SERVER_MANAGED_FIELDS;
