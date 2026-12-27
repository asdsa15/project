/**
 * E1 家庭共同空闲时段路由（v2.8.x）
 *
 * 基础路径：/api/family-availability
 * 鉴权：沿用全局 onRequest 钩子写入的 req.member（X-API-Key）；这里只做防御性检查。
 *
 * 响应只包含：投票元信息、参与状态/聚合忙闲交集、候选/选定时段（日期、起止、分钟数）与邀请状态。
 * 不包含任何班次/例外、课程/日程名称或他人个人忙闲明细（班次名、备注、颜色、模板 id、指纹等）。
 */

import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  MAX_DURATION_MINUTES,
  MAX_POLL_MEMBERS,
  MAX_POLL_DAYS,
  MAX_PROPOSED_SLOTS,
  MIN_DURATION_MINUTES,
  cancelAvailabilityPoll,
  cancelAvailabilitySlot,
  chooseAvailabilitySlot,
  createAvailabilityPoll,
  ensureFamilyAvailabilitySchema,
  getAvailabilityPollDetail,
  listAvailabilityPolls,
  proposeAvailabilitySlots,
  respondAvailabilityInvitation,
  setAvailabilityConsent,
} from '../lib/family-availability.js';

interface RequestMember {
  id: string;
  name?: string;
  role?: string;
}

const YMD_RE = /^\d{4}-\d{2}-\d{2}$/;
const START_CLOCK_RE = /^([01]\d|2[0-3]):[0-5]\d$/;
const END_CLOCK_RE = /^(([01]\d|2[0-3]):[0-5]\d|24:00)$/;

const createPollSchema = z
  .object({
    title: z.string().trim().max(80).nullable().optional(),
    member_ids: z.array(z.string().trim().min(1).max(200)).min(1).max(MAX_POLL_MEMBERS),
    date_from: z.string().regex(YMD_RE, '日期格式应为 YYYY-MM-DD'),
    date_to: z.string().regex(YMD_RE, '日期格式应为 YYYY-MM-DD'),
    duration_minutes: z.number().int().min(MIN_DURATION_MINUTES).max(MAX_DURATION_MINUTES),
    earliest_time: z.string().regex(START_CLOCK_RE, '时间格式应为 HH:mm').nullable().optional(),
    latest_time: z.string().regex(END_CLOCK_RE, '时间格式应为 HH:mm（最晚可为 24:00）').nullable().optional(),
  })
  .strict();

const chooseSlotSchema = z
  .object({
    candidate_id: z.string().min(1).optional(),
    slot_id: z.string().min(1).optional(),
  })
  .strict()
  .refine((v) => !!v.candidate_id || !!v.slot_id, { message: 'candidate_id 必填', path: ['candidate_id'] });

// 兼容客户端常见的几种写法（accept / accepted、decline / declined，或放在 status 里）。
const responseActionSchema = z.enum(['accept', 'accepted', 'decline', 'declined']);
const respondBodySchema = z
  .object({
    action: responseActionSchema.optional(),
    response: responseActionSchema.optional(),
    status: responseActionSchema.optional(),
  })
  .strict();

const consentBodySchema = z
  .object({
    action: z.enum(['grant', 'revoke']),
    share_courses: z.boolean().optional(),
    share_events: z.boolean().optional(),
  })
  .strict();

function normalizeResponseAction(raw: z.infer<typeof responseActionSchema>): 'accept' | 'decline' {
  return raw === 'accept' || raw === 'accepted' ? 'accept' : 'decline';
}

const idParamsSchema = z.object({ id: z.string().min(1) });
const pollSlotParamsSchema = z.object({ id: z.string().min(1), slotId: z.string().min(1) });
const pollInvitationParamsSchema = z.object({ pollId: z.string().min(1), invitationId: z.string().min(1) });
const invitationParamsSchema = z.object({ invitationId: z.string().min(1) });

function currentMember(req: FastifyRequest): RequestMember {
  const member = (req as FastifyRequest & { member?: RequestMember }).member;
  if (!member || typeof member.id !== 'string' || member.id.length === 0) {
    throw new HttpError(401, 'unauthorized', '请先登录');
  }
  return member;
}

function parseInput<S extends z.ZodTypeAny>(schema: S, value: unknown): z.infer<S> {
  const parsed = schema.safeParse(value ?? {});
  if (!parsed.success) {
    const issue = parsed.error.issues[0];
    const field = issue?.path?.join('.') ?? '';
    const message = issue?.message ?? '参数不合法';
    throw new HttpError(400, 'invalid_input', field ? `${field}: ${message}` : message);
  }
  return parsed.data as z.infer<S>;
}

function resolveResponseAction(body: z.infer<typeof respondBodySchema>): 'accept' | 'decline' {
  const actions: Array<'accept' | 'decline'> = [];
  if (body.action) actions.push(normalizeResponseAction(body.action));
  if (body.response) actions.push(normalizeResponseAction(body.response));
  if (body.status) actions.push(normalizeResponseAction(body.status));
  if (actions.length === 0) throw new HttpError(400, 'invalid_input', '缺少 action');
  const first = actions[0]!;
  if (actions.some((a) => a !== first)) throw new HttpError(400, 'invalid_input', '响应参数不一致');
  return first;
}

export function registerFamilyAvailabilityRoutes(app: FastifyInstance): void {
  // 数据库已初始化时顺手建表；未初始化时由每个处理函数延迟建表，避免注册顺序耦合。
  try {
    ensureFamilyAvailabilitySchema(getDb());
  } catch {
    /* getDb() 尚未初始化，交给请求时 ensure */
  }

  // 创建投票（仅 creator 可指定参与成员；未选中的成员不参与计算）
  app.post('/api/family-availability/polls', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const input = parseInput(createPollSchema, req.body);
    const result = createAvailabilityPoll(db, currentMember(req).id, input);
    return reply.code(201).send(result);
  });

  // 列表：我发起的 + 我被邀请参与的；只返回最小摘要
  app.get('/api/family-availability/polls', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    return reply.send(listAvailabilityPolls(db, currentMember(req).id));
  });

  // 详情：发起人看全部参与者忙闲 + 候选 + 邀请；受邀人只看参与者的忙闲与自己那条邀请
  app.get('/api/family-availability/polls/:id', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(idParamsSchema, req.params);
    return reply.send(getAvailabilityPollDetail(db, currentMember(req).id, params.id));
  });

  // 本人同意/撤回参与及共享范围（只能操作自己；不能替他人确认）
  app.post('/api/family-availability/polls/:id/consent', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(idParamsSchema, req.params);
    const body = parseInput(consentBodySchema, req.body);
    return reply.send(setAvailabilityConsent(db, currentMember(req).id, params.id, body));
  });

  // 重新推荐候选时段（仅发起人；会作废旧候选）
  app.post('/api/family-availability/polls/:id/propose', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(idParamsSchema, req.params);
    return reply.send(proposeAvailabilitySlots(db, currentMember(req).id, params.id));
  });

  // 选定一个候选时段并邀请全部参与者（仅发起人）
  const chooseHandler = async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(idParamsSchema, req.params);
    const body = parseInput(chooseSlotSchema, req.body);
    return reply.send(chooseAvailabilitySlot(db, currentMember(req).id, params.id, body));
  };
  app.post('/api/family-availability/polls/:id/choose', chooseHandler);
  app.post('/api/family-availability/polls/:id/invite', chooseHandler);

  // 取消整个投票（仅发起人）
  app.post('/api/family-availability/polls/:id/cancel', async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(idParamsSchema, req.params);
    return reply.send(cancelAvailabilityPoll(db, currentMember(req).id, params.id));
  });

  // 取消选中时段（回到 open，可重新推荐）或取消单个候选时段（仅发起人）
  app.post(
    '/api/family-availability/polls/:id/slots/:slotId/cancel',
    async (req: FastifyRequest, reply: FastifyReply) => {
      const db = getDb();
      ensureFamilyAvailabilitySchema(db);
      const params = parseInput(pollSlotParamsSchema, req.params);
      return reply.send(cancelAvailabilitySlot(db, currentMember(req).id, params.id, params.slotId));
    },
  );

  // 受邀人响应邀请（accept / decline）。仅邀请对象本人可响应，其他人 404。
  const respondPollHandler = async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(pollInvitationParamsSchema, req.params);
    const body = parseInput(respondBodySchema, req.body);
    const action = resolveResponseAction(body);
    return reply.send(
      respondAvailabilityInvitation(db, currentMember(req).id, params.invitationId, action, params.pollId),
    );
  };
  app.post('/api/family-availability/polls/:pollId/invitations/:invitationId/respond', respondPollHandler);

  const respondHandler = async (req: FastifyRequest, reply: FastifyReply) => {
    const db = getDb();
    ensureFamilyAvailabilitySchema(db);
    const params = parseInput(invitationParamsSchema, req.params);
    const body = parseInput(respondBodySchema, req.body);
    const action = resolveResponseAction(body);
    return reply.send(respondAvailabilityInvitation(db, currentMember(req).id, params.invitationId, action));
  };
  app.post('/api/family-availability/invitations/:invitationId/respond', respondHandler);
}
