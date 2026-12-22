/**
 * LifeOS v1.7 P1.3 · 任务交接（/api/task-handoffs）
 *
 * 通用资源读写（GET 列表 / 同步 / 回收站等）由 RESOURCES 中的 `task-handoffs`（shared、writable:false）负责，
 * 本文件只注册两个写动作：
 *   POST /api/task-handoffs                 创建交接（owner_id=当前成员, assignee_id=接手人, status='offered', version=1）
 *   POST /api/task-handoffs/:id/respond     接手人/创建人响应（accept / decline / withdraw / complete）
 *
 * 并发控制：respond 使用带 version + status 条件的单条 UPDATE（`WHERE id=? AND version=? AND status=?`），
 * 以 changes 判定是否抢到状态迁移；两个并发 accept 只有一个 changes=1，另一个回读最新行并返回 409 version_conflict。
 * 所有写入的 change_seq 由 db/index.ts 的触发器维护（供增量同步）。
 */
import type { FastifyInstance } from 'fastify';
import { randomInt, randomUUID } from 'node:crypto';
import { z } from 'zod';
import { getDb, nowIso } from '../../db/index.js';
import { HttpError, validDay } from '../../lib/sync.js';
import { shanghaiToday } from '../../lib/recurring.js';
import { publishAfterCommit, taskHandoffEvent } from '../../lib/event-bus.js';

type HandoffRow = {
  id: string;
  owner_id: string;
  assignee_id: string;
  title: string;
  source_type: string | null;
  source_id: string | null;
  due_date: string | null;
  note: string | null;
  status: 'offered' | 'accepted' | 'declined' | 'withdrawn' | 'completed';
  version: number;
  accepted_by: string | null;
  receipt_no: string | null;
  responded_at: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  change_seq: number;
};

const ACTIONS = ['accept', 'decline', 'withdraw', 'complete'] as const;
type Action = (typeof ACTIONS)[number];

/** 状态机：动作 → 允许的起始状态、目标状态、允许的操作人（其余情况 403 invalid_transition）。 */
const TRANSITIONS: Record<
  Action,
  { from: HandoffRow['status']; to: HandoffRow['status']; allow: (row: HandoffRow, memberId: string) => boolean; roleHint: string }
> = {
  accept: { from: 'offered', to: 'accepted', allow: (r, m) => r.assignee_id === m, roleHint: '只有接手人可以接受交接' },
  decline: { from: 'offered', to: 'declined', allow: (r, m) => r.assignee_id === m, roleHint: '只有接手人可以拒绝交接' },
  withdraw: { from: 'offered', to: 'withdrawn', allow: (r, m) => r.owner_id === m, roleHint: '只有创建人可以撤回交接' },
  complete: {
    from: 'accepted',
    to: 'completed',
    allow: (r, m) => r.owner_id === m || r.assignee_id === m,
    roleHint: '只有创建人或接手人可以完成交接',
  },
};

const CreateBody = z.object({
  id: z.string().trim().min(1, 'id 不能为空').max(128).optional(),
  title: z.string({ required_error: 'title 不能为空', invalid_type_error: 'title 必须为字符串' }).trim().min(1, 'title 不能为空').max(500),
  source_type: z.string().trim().max(50).nullish(),
  source_id: z.string().trim().max(200).nullish(),
  due_date: z.string().trim().max(10).nullish(),
  note: z.string().max(5000).nullish(),
  assignee_id: z.string({ required_error: 'assignee_id 不能为空', invalid_type_error: 'assignee_id 必须为字符串' }).trim().min(1, 'assignee_id 不能为空'),
});

const RespondBody = z.object({
  action: z.enum(ACTIONS, { errorMap: () => ({ message: 'action 只能是 accept/decline/withdraw/complete' }) }),
  expected_version: z.number({ required_error: 'expected_version 不能为空', invalid_type_error: 'expected_version 必须为整数' }).int('expected_version 必须为整数').positive('expected_version 必须为正整数'),
});

function parseOr400<T extends z.ZodTypeAny>(schema: T, raw: unknown): z.infer<T> {
  const parsed = schema.safeParse(raw);
  if (!parsed.success) {
    const detail = parsed.error.issues.map((i) => `${i.path.join('.') || 'body'}: ${i.message}`).join('; ');
    throw new HttpError(400, 'invalid_body', detail || '请求体不合法');
  }
  return parsed.data;
}

/** 回执号随机段：去掉易混淆字符（I/O/0/1）。 */
const RECEIPT_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
function randomReceiptSegment(len: number): string {
  let out = '';
  for (let i = 0; i < len; i++) out += RECEIPT_ALPHABET[randomInt(RECEIPT_ALPHABET.length)];
  return out;
}

function receiptExists(receiptNo: string): boolean {
  const row = getDb().prepare('SELECT 1 AS x FROM task_handoffs WHERE receipt_no = ? LIMIT 1').get(receiptNo);
  return row !== undefined;
}

/** 生成如 HO-20261220-AB12 的回执号（日期取北京今日）。 */
function newReceiptNo(): string {
  const day = shanghaiToday(new Date()).ymd.replace(/-/g, '');
  for (let attempt = 0; attempt < 20; attempt++) {
    const candidate = `HO-${day}-${randomReceiptSegment(4)}`;
    if (!receiptExists(candidate)) return candidate;
  }
  // 极端情况下（同一天回执几乎被占满）退化为更长的随机段，保证唯一
  for (let attempt = 0; attempt < 20; attempt++) {
    const candidate = `HO-${day}-${randomReceiptSegment(8)}`;
    if (!receiptExists(candidate)) return candidate;
  }
  throw new HttpError(500, 'receipt_exhausted', '无法生成唯一回执号');
}

/** 接受回执：在原回执号后追加 -A（幂等：已带 -A 不重复追加）。 */
function acceptedReceiptOf(row: HandoffRow): string {
  const base = (row.receipt_no ?? newReceiptNo()).replace(/-A$/, '');
  return `${base}-A`;
}

function findHandoff(id: string): HandoffRow | undefined {
  return getDb().prepare('SELECT * FROM task_handoffs WHERE id = ?').get(id) as HandoffRow | undefined;
}

export function registerHandoffRoutes(app: FastifyInstance): void {
  // 1) 创建交接
  app.post('/api/task-handoffs', async (req, reply) => {
    const member = req.member;
    const body = parseOr400(CreateBody, req.body ?? {});

    const title = body.title.trim();
    const assigneeId = body.assignee_id.trim();
    if (assigneeId === member.id) {
      throw new HttpError(400, 'invalid_body', '不能把任务交接给自己：assignee_id 必须为其他成员');
    }
    const dueDate = body.due_date === undefined || body.due_date === null || body.due_date === '' ? null : body.due_date;
    if (dueDate !== null && !validDay(dueDate)) {
      throw new HttpError(400, 'invalid_body', 'due_date 必须为 YYYY-MM-DD 格式的合法日期');
    }
    const sourceType = body.source_type === undefined || body.source_type === null || body.source_type === '' ? 'task' : body.source_type;
    const sourceId = body.source_id === undefined || body.source_id === null || body.source_id === '' ? null : body.source_id;
    const note = body.note === undefined || body.note === null || body.note === '' ? null : body.note;
    const id = body.id ?? randomUUID();

    const db = getDb();
    const run = db.transaction((): HandoffRow => {
      const assignee = db
        .prepare('SELECT id FROM members WHERE id = ? AND deleted_at IS NULL')
        .get(assigneeId) as { id: string } | undefined;
      if (!assignee) {
        throw new HttpError(400, 'invalid_body', 'assignee_id 不是存在的家庭成员');
      }

      // 重复判定：同 (source_type, source_id, due_date) 且仍在流转/已完成、未删除的交接。
      // due_date 用 IS 比较：两端都为 NULL 视为“同一到期日（未指定）”。
      if (sourceId !== null) {
        const dup = db
          .prepare(
            `SELECT * FROM task_handoffs
              WHERE source_type = ? AND source_id = ? AND due_date IS ?
                AND status IN ('offered','accepted','completed') AND deleted_at IS NULL
              ORDER BY created_at DESC, id DESC LIMIT 1`,
          )
          .get(sourceType, sourceId, dueDate) as HandoffRow | undefined;
        if (dup) throw new HandoffConflict('duplicate', '同一来源任务在该到期日已有待处理/已接受的交接', dup);
      }

      const existingId = db.prepare('SELECT id FROM task_handoffs WHERE id = ?').get(id) as { id: string } | undefined;
      if (existingId) {
        throw new HandoffConflict('conflict', '交接 id 已存在', findHandoff(existingId.id) as HandoffRow);
      }

      const now = nowIso();
      const receiptNo = newReceiptNo();
      db.prepare(
        `INSERT INTO task_handoffs
           (id, owner_id, assignee_id, title, source_type, source_id, due_date, note, status, version,
            accepted_by, receipt_no, responded_at, created_at, updated_at, deleted_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'offered', 1, NULL, ?, NULL, ?, ?, NULL)`,
      ).run(id, member.id, assigneeId, title, sourceType, sourceId, dueDate, note, receiptNo, now, now);
      return findHandoff(id) as HandoffRow;
    });

    try {
      const row = run();
      publishAfterCommit(db, taskHandoffEvent(row as unknown as Record<string, unknown>, 'offered'));
      reply.code(201).send({ row });
    } catch (err) {
      if (err instanceof HandoffConflict) {
        reply.code(409).send({ error: err.code, message: err.message, row: err.row });
        return;
      }
      throw err;
    }
  });

  // 2) 响应交接（接受 / 拒绝 / 撤回 / 完成）
  app.post('/api/task-handoffs/:id/respond', async (req, reply) => {
    const member = req.member;
    const id = String((req.params as { id?: string }).id ?? '');
    const body = parseOr400(RespondBody, req.body ?? {});
    const action = body.action;
    const expectedVersion = body.expected_version;
    const transition = TRANSITIONS[action];
    const db = getDb();

    const respondTxn = db.transaction((): { status: number; payload: Record<string, unknown> } => {
      const row = findHandoff(id);
      if (!row || row.deleted_at !== null) {
        throw new HttpError(404, 'not_found', '交接不存在或已删除');
      }
      const currentVersion = Number(row.version ?? 0);
      if (currentVersion !== expectedVersion) {
        return { status: 409, payload: { error: 'version_conflict', message: '交接已被其他人更新，请刷新后重试', row } };
      }
      if (row.status !== transition.from) {
        return {
          status: 409,
          payload: { error: 'invalid_transition', message: `当前状态为 ${row.status}，不能执行 ${action}`, row },
        };
      }
      if (!transition.allow(row, member.id)) {
        return { status: 403, payload: { error: 'invalid_transition', message: transition.roleHint, row } };
      }

      const now = nowIso();
      // 条件更新：version + status 同时匹配才生效；并发时只有一个请求 changes=1。
      let info: { changes: number };
      if (action === 'accept') {
        info = db
          .prepare(
            `UPDATE task_handoffs
                SET status = 'accepted', version = COALESCE(version, 0) + 1,
                    accepted_by = ?, receipt_no = ?, responded_at = ?, updated_at = ?
              WHERE id = ? AND COALESCE(version, 0) = ? AND status = ? AND deleted_at IS NULL`,
          )
          .run(member.id, acceptedReceiptOf(row), now, now, id, expectedVersion, transition.from);
      } else if (action === 'decline' || action === 'withdraw') {
        info = db
          .prepare(
            `UPDATE task_handoffs
                SET status = ?, version = COALESCE(version, 0) + 1, responded_at = ?, updated_at = ?
              WHERE id = ? AND COALESCE(version, 0) = ? AND status = ? AND deleted_at IS NULL`,
          )
          .run(transition.to, now, now, id, expectedVersion, transition.from);
      } else {
        // complete：accepted → completed，保留接受时的 accepted_by / receipt_no / responded_at
        info = db
          .prepare(
            `UPDATE task_handoffs
                SET status = 'completed', version = COALESCE(version, 0) + 1, updated_at = ?
              WHERE id = ? AND COALESCE(version, 0) = ? AND status = ? AND deleted_at IS NULL`,
          )
          .run(now, id, expectedVersion, transition.from);
      }

      const fresh = findHandoff(id) as HandoffRow | undefined;
      if (info.changes === 0) {
        // 被并发请求抢先：回读最新行。版本已变 → version_conflict；版本相同但状态已变 → invalid_transition。
        if (!fresh) throw new HttpError(404, 'not_found', '交接不存在或已删除');
        const code = Number(fresh.version ?? 0) !== expectedVersion ? 'version_conflict' : 'invalid_transition';
        return { status: 409, payload: { error: code, message: '交接状态已变化，请刷新后重试', row: fresh } };
      }
      return { status: 200, payload: { row: fresh } };
    });

    const result = respondTxn();
    if (result.status === 200) {
      const fresh = (result.payload as { row?: Record<string, unknown> }).row;
      if (fresh) publishAfterCommit(db, taskHandoffEvent(fresh, body.action));
    }
    reply.code(result.status).send(result.payload);
  });
}

/** 仅用于在事务内携带 409 响应体（error/row）向上抛出，由路由转换为响应。 */
class HandoffConflict extends Error {
  constructor(
    public code: 'duplicate' | 'conflict',
    message: string,
    public row: HandoffRow,
  ) {
    super(message);
  }
}
