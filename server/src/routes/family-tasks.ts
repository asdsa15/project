/**
 * 家庭任务扩展路由（LifeOS 2.6.x · C 批）
 *
 *  家务轮值（所有有效家庭成员可读；仅当次轮值人可发起换班）：
 *    GET  /api/family-tasks/chores                       当次轮值列表（?from&to&chore_id）；conflict 只返回给当次轮值人
 *    GET  /api/family-tasks/chores/conflict              仅当次轮值人：某天排班冲突 flag + 时间段
 *    GET  /api/family-tasks/chores/swaps                 换班请求列表（?status&chore_id&date）
 *    POST /api/family-tasks/chores/:id/swaps             发起单次换班（body: date,target_id,expected_version,expires_at?）
 *                                                         date 为当次轮值周内任意一天；occurrence = 该轮值周，只换本周、不动 rotation_json
 *    POST /api/family-tasks/chores/swaps/:swapId/accept  目标成员接受（body: expected_version）
 *    POST /api/family-tasks/chores/swaps/:swapId/decline 目标成员拒绝（body: expected_version）
 *    POST /api/family-tasks/chores/swaps/:swapId/withdraw 发起人撤回（body: expected_version）
 *
 *  车辆共享跑腿：
 *    GET  /api/family-tasks/vehicles/:vehicleId/errand-items  仅车主：可共享的维护条目（含来源备注，供显式选择）
 *    GET  /api/family-tasks/vehicle-errands                   家庭可见列表（?status）
 *    POST /api/family-tasks/vehicle-errands                   仅车主：由单个条目创建任务
 *    GET  /api/family-tasks/vehicle-errands/:id               家庭可见详情（干净字段）
 *    POST /api/family-tasks/vehicle-errands/:id/accept        开放池/指定成员接受
 *    POST /api/family-tasks/vehicle-errands/:id/complete      接手人/车主完成（可选关联支出、下一次维护日期）
 *    POST /api/family-tasks/vehicle-errands/:id/cancel        仅车主取消（保留原到期日与私有维护记录）
 *
 *  提醒去重助手：
 *    GET  /api/family-tasks/reminders/due                已到期 pending（成员只看到自己的 + 开放池；?limit）
 *    POST /api/family-tasks/reminders                    管理员：创建提醒（同 object+stage 幂等去重）
 *
 * 鉴权：依赖全局 auth 钩子注入的 req.member；无 token 在钩子处已 401。
 * 参数：全部经 zod 校验；领域错误由 HttpError 统一映射（{ error, message, ...details }）。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { requireAdmin } from '../auth/index.js';
import { HttpError } from '../lib/sync.js';
import {
  MAX_SHARED_NOTE_LENGTH,
  acceptVehicleErrand,
  cancelVehicleErrand,
  claimReminder,
  completeVehicleErrand,
  createReminder,
  createVehicleErrand,
  ensureFamilyTasksSchema,
  getChoreConflict,
  getVehicleErrand,
  isYmd,
  listChoreOccurrences,
  listChoreSwaps,
  listDueReminders,
  listVehicleErrandItems,
  listVehicleErrands,
  proposeChoreSwap,
  respondChoreSwap,
} from '../lib/family-tasks.js';
import type { FamilyTaskActor, ReminderRow } from '../lib/family-tasks.js';

const idSchema = z.string().trim().min(1).max(100);

const listChoresQuery = z.object({
  from: z.string().trim().optional(),
  to: z.string().trim().optional(),
  chore_id: idSchema.optional(),
});

const conflictQuery = z.object({
  chore_id: idSchema,
  date: z.string().trim().min(1).max(10),
});

const swapStatusSchema = z.enum(['proposed', 'accepted', 'declined', 'withdrawn', 'expired']);

const listSwapsQuery = z.object({
  status: swapStatusSchema.optional(),
  chore_id: idSchema.optional(),
  date: z.string().trim().min(1).max(10).optional(),
});

const proposeSwapBody = z
  .object({
    date: z.string().trim().min(1).max(10),
    target_id: idSchema,
    expected_version: z.number().int().min(1),
    expires_at: z.string().trim().max(64).nullish(),
  })
  .strict();

const respondBody = z
  .object({
    expected_version: z.number().int().min(1),
  })
  .strict();

const createErrandBody = z
  .object({
    vehicle_id: idSchema,
    source_type: z.enum(['vehicle_field', 'maintenance_plan']),
    source_ref: z.string().trim().min(1).max(100),
    name: z.string().trim().min(1).max(120).optional(),
    due_date: z.string().trim().min(1).max(10).optional(),
    shared_note: z.string().max(MAX_SHARED_NOTE_LENGTH).nullish(),
    share_source_note: z.boolean().optional(),
    assignee_id: z.string().trim().max(100).nullish(),
  })
  .strict();

const completeErrandBody = z
  .object({
    expected_version: z.number().int().min(1),
    transaction_id: z.string().trim().max(100).nullish(),
    next_due_date: z.string().trim().max(10).nullish(),
  })
  .strict();

const errandStatusSchema = z.enum(['open', 'accepted', 'completed', 'cancelled']);
const listErrandsQuery = z.object({ status: errandStatusSchema.optional() });

const dueRemindersQuery = z.object({
  limit: z.coerce.number().int().min(1).max(500).optional(),
  recipient_id: idSchema.optional(),
});

const createReminderBody = z
  .object({
    object_type: z.string().trim().min(1).max(64),
    object_id: z.string().trim().min(1).max(128),
    stage: z.string().trim().min(1).max(64),
    recipient_id: z.string().trim().max(100).nullish(),
    title: z.string().trim().max(300).nullish(),
    due_at: z.string().trim().max(64).nullish(),
  })
  .strict();

function invalid(message: string): HttpError {
  return new HttpError(400, 'invalid_body', message);
}

function parse<T>(schema: z.ZodType<T>, input: unknown): T {
  const parsed = schema.safeParse(input);
  if (!parsed.success) {
    const issue = parsed.error.issues[0];
    const path = issue && issue.path.length > 0 ? issue.path.join('.') : 'body';
    throw invalid(`请求参数不合法：${path}${issue ? `（${issue.message}）` : ''}`);
  }
  return parsed.data;
}

function actorOf(req: { member: FamilyTaskActor }): FamilyTaskActor {
  return { id: req.member.id, role: req.member.role };
}

function reminderView(r: ReminderRow): Omit<ReminderRow, 'created_at' | 'updated_at'> & { created_at: string; updated_at: string } {
  return {
    id: r.id,
    object_type: r.object_type,
    object_id: r.object_id,
    stage: r.stage,
    recipient_id: r.recipient_id,
    title: r.title,
    due_at: r.due_at,
    status: r.status,
    claimed_by: r.claimed_by,
    claimed_at: r.claimed_at,
    completed_by: r.completed_by,
    completed_at: r.completed_at,
    cancelled_at: r.cancelled_at,
    created_at: r.created_at,
    updated_at: r.updated_at,
  };
}

export function registerFamilyTasksRoutes(app: FastifyInstance): void {
  const db = getDb();
  // 路由自注册时做一次幂等建表，保证单独注册本模块（测试/子应用）也能工作。
  ensureFamilyTasksSchema(db);

  // ---- 家务轮值 -----------------------------------------------------------

  app.get('/api/family-tasks/chores', async (req) => {
    const q = parse(listChoresQuery, req.query);
    return listChoreOccurrences(db, actorOf(req), {
      ...(q.from !== undefined ? { from: q.from } : {}),
      ...(q.to !== undefined ? { to: q.to } : {}),
      ...(q.chore_id !== undefined ? { chore_id: q.chore_id } : {}),
    });
  });

  app.get('/api/family-tasks/chores/conflict', async (req) => {
    const q = parse(conflictQuery, req.query);
    return getChoreConflict(db, actorOf(req), q.chore_id, q.date);
  });

  app.get('/api/family-tasks/chores/swaps', async (req) => {
    const q = parse(listSwapsQuery, req.query);
    if (q.date !== undefined && !isYmd(q.date)) throw invalid('date 必须为 YYYY-MM-DD 格式的合法日期');
    const swaps = listChoreSwaps(db, {
      ...(q.status !== undefined ? { status: q.status } : {}),
      ...(q.chore_id !== undefined ? { chore_id: q.chore_id } : {}),
      ...(q.date !== undefined ? { date: q.date } : {}),
    });
    return { swaps };
  });

  app.post('/api/family-tasks/chores/:id/swaps', async (req, reply) => {
    const params = parse(z.object({ id: idSchema }), req.params);
    const body = parse(proposeSwapBody, req.body);
    const result = proposeChoreSwap(db, actorOf(req), params.id, {
      date: body.date,
      target_id: body.target_id,
      expected_version: body.expected_version,
      ...(body.expires_at !== undefined ? { expires_at: body.expires_at } : {}),
    });
    return reply.status(201).send(result);
  });

  app.post('/api/family-tasks/chores/swaps/:swapId/accept', async (req) => {
    const params = parse(z.object({ swapId: idSchema }), req.params);
    const body = parse(respondBody, req.body);
    return respondChoreSwap(db, actorOf(req), params.swapId, 'accept', body.expected_version);
  });

  app.post('/api/family-tasks/chores/swaps/:swapId/decline', async (req) => {
    const params = parse(z.object({ swapId: idSchema }), req.params);
    const body = parse(respondBody, req.body);
    return respondChoreSwap(db, actorOf(req), params.swapId, 'decline', body.expected_version);
  });

  app.post('/api/family-tasks/chores/swaps/:swapId/withdraw', async (req) => {
    const params = parse(z.object({ swapId: idSchema }), req.params);
    const body = parse(respondBody, req.body);
    return respondChoreSwap(db, actorOf(req), params.swapId, 'withdraw', body.expected_version);
  });

  // ---- 车辆共享跑腿 -------------------------------------------------------

  app.get('/api/family-tasks/vehicles/:vehicleId/errand-items', async (req) => {
    const params = parse(z.object({ vehicleId: idSchema }), req.params);
    return listVehicleErrandItems(db, req.member.id, params.vehicleId);
  });

  app.get('/api/family-tasks/vehicle-errands', async (req) => {
    const q = parse(listErrandsQuery, req.query);
    const errands = listVehicleErrands(db, actorOf(req), {
      ...(q.status !== undefined ? { status: q.status } : {}),
    });
    return { errands };
  });

  app.post('/api/family-tasks/vehicle-errands', async (req, reply) => {
    const body = parse(createErrandBody, req.body);
    const errand = createVehicleErrand(db, actorOf(req), {
      vehicle_id: body.vehicle_id,
      source_type: body.source_type,
      source_ref: body.source_ref,
      ...(body.name !== undefined ? { name: body.name } : {}),
      ...(body.due_date !== undefined ? { due_date: body.due_date } : {}),
      ...(body.shared_note !== undefined ? { shared_note: body.shared_note } : {}),
      ...(body.share_source_note !== undefined ? { share_source_note: body.share_source_note } : {}),
      ...(body.assignee_id !== undefined ? { assignee_id: body.assignee_id } : {}),
    });
    return reply.status(201).send({ errand });
  });

  app.get('/api/family-tasks/vehicle-errands/:id', async (req) => {
    const params = parse(z.object({ id: idSchema }), req.params);
    return { errand: getVehicleErrand(db, actorOf(req), params.id) };
  });

  app.post('/api/family-tasks/vehicle-errands/:id/accept', async (req) => {
    const params = parse(z.object({ id: idSchema }), req.params);
    const body = parse(respondBody, req.body);
    return { errand: acceptVehicleErrand(db, actorOf(req), params.id, body.expected_version) };
  });

  app.post('/api/family-tasks/vehicle-errands/:id/complete', async (req) => {
    const params = parse(z.object({ id: idSchema }), req.params);
    const body = parse(completeErrandBody, req.body);
    return completeVehicleErrand(db, actorOf(req), params.id, {
      expected_version: body.expected_version,
      ...(body.transaction_id !== undefined ? { transaction_id: body.transaction_id } : {}),
      ...(body.next_due_date !== undefined ? { next_due_date: body.next_due_date } : {}),
    });
  });

  app.post('/api/family-tasks/vehicle-errands/:id/cancel', async (req) => {
    const params = parse(z.object({ id: idSchema }), req.params);
    const body = parse(respondBody, req.body);
    return { errand: cancelVehicleErrand(db, actorOf(req), params.id, body.expected_version) };
  });

  // ---- 提醒去重助手 -------------------------------------------------------

  app.get('/api/family-tasks/reminders/due', async (req) => {
    const q = parse(dueRemindersQuery, req.query);
    const isAdmin = req.member.role === 'admin';
    let recipientId: string | undefined;
    if (isAdmin) {
      recipientId = q.recipient_id;
    } else {
      if (q.recipient_id !== undefined && q.recipient_id !== req.member.id) {
        throw new HttpError(403, 'forbidden', '只能查看自己的到期提醒');
      }
      recipientId = req.member.id;
    }
    const now = new Date();
    const reminders = listDueReminders(db, now, {
      ...(recipientId !== undefined ? { recipient_id: recipientId } : {}),
      ...(q.limit !== undefined ? { limit: q.limit } : {}),
    });
    return { now: now.toISOString(), reminders };
  });

  app.post('/api/family-tasks/reminders', async (req, reply) => {
    requireAdmin(req);
    const body = parse(createReminderBody, req.body);
    const { reminder, created } = createReminder(db, {
      object_type: body.object_type,
      object_id: body.object_id,
      stage: body.stage,
      ...(body.recipient_id !== undefined ? { recipient_id: body.recipient_id } : {}),
      ...(body.title !== undefined ? { title: body.title } : {}),
      ...(body.due_at !== undefined ? { due_at: body.due_at } : {}),
    });
    return reply.status(created ? 201 : 200).send({ reminder: reminderView(reminder), created });
  });
}

/** 供测试/脚本复用的提醒认领（HTTP 层未暴露：由业务动作触发）。 */
export { claimReminder };
