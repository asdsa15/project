/**
 * E2 · 行前清单与旅后整理路由（LifeOS 2.8.x）
 *
 * 全部端点位于 /api/trip-prep，成员身份由全局鉴权钩子注入 req.member；参数统一用 zod 校验，业务错误抛 HttpError。
 *
 *   POST /api/trip-prep/preview                      导入预览（不落库；同 source_key/ticket_no 显示将更新哪个行程）
 *   POST /api/trip-prep（别名 /create、/import）    幂等导入/更新一个行程 + 清单（201 新建 / 200 更新）
 *   POST /api/trip-prep/import/preview               同上预览别名
 *   GET  /api/trip-prep                              可访问的行程准备列表（本人创建 / 共享且已确认同行）
 *   GET  /api/trip-prep/:tripId                      详情（owner 全量；同行成员仅摘要 + 已选择分享项）
 *   POST /api/trip-prep/:tripId/checklist/:taskId/toggle   勾选/取消勾选准备事项
 *   POST /api/trip-prep/:tripId/reschedule/preview   改期预览（不动数据）
 *   POST /api/trip-prep/:tripId/reschedule/apply     改期应用（只移动 pending 任务，已完成/已丢弃不动）
 *   POST /api/trip-prep/:tripId/cancel/preview       退票/取消预览（列出可丢弃 vs 始终保留）
 *   POST /api/trip-prep/:tripId/cancel/apply         退票/取消应用（必须显式 keep_task_ids，可为 []）
 *   GET  /api/trip-prep/:tripId/post-trip/candidates 旅后候选（仅 owner；返程后才出现；私人默认不共享）
 *   POST /api/trip-prep/:tripId/post-trip/select     显式选入分享（仅选中的照片/消费进入摘要；账目此时才写 trip_id）
 *   POST /api/trip-prep/:tripId/post-trip/unselect   取消分享（只撤销关系/恢复 trip_id；原记录保留）
 *   GET  /api/trip-prep/:tripId/family-preview       家庭只读摘要（仅共享清单 + 已选分享项，无坐标/私人数据）
 *   GET  /api/trip-prep/:tripId/export               导出：?format=markdown|json（默认 json；内容同家庭摘要）
 */
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  TRIP_PREP_TEMPLATE_KEYS,
  applyCancel,
  applyReschedule,
  buildTripPrepMarkdown,
  ensureTripPrepSchema,
  getFamilyTripPreview,
  getPostTripCandidates,
  getTripPrepDetail,
  importTrip,
  listTripPrep,
  previewCancel,
  previewReschedule,
  previewTripImport,
  selectPostTripCandidates,
  toggleChecklistTask,
  unselectPostTripCandidates,
  type ChecklistTemplateKey,
  type TripImportInput,
} from '../lib/trip-prep.js';

const DATE_ONLY_RE = /^\d{4}-\d{2}-\d{2}$/;
const dateOnly = z.string().trim().regex(DATE_ONLY_RE, '日期格式须为 YYYY-MM-DD');
const idString = z.string().trim().min(1).max(200);

const importSchema = z
  .object({
    source_key: z.string().trim().min(1).max(200).optional(),
    ticket_no: z.string().trim().min(1).max(100).optional(),
    city_name: z.string().trim().min(1).max(100),
    province: z.string().trim().max(100).nullable().optional(),
    country: z.string().trim().max(100).nullable().optional(),
    lat: z.number().finite().min(-90).max(90).nullable().optional(),
    lng: z.number().finite().min(-180).max(180).nullable().optional(),
    departure_date: dateOnly,
    return_date: dateOnly.nullable().optional(),
    visibility: z.enum(['self', 'family']).optional(),
    participant_ids: z.array(idString).max(50).optional(),
    companion_ids: z.array(idString).max(50).optional(),
    template: z.enum(TRIP_PREP_TEMPLATE_KEYS).optional(),
    notes: z.string().max(2000).nullable().optional(),
    transport_mode: z.enum(['plane', 'train', 'car', 'other']).optional(),
  })
  .refine((v) => Boolean(v.source_key) || Boolean(v.ticket_no), {
    message: '需要 source_key 或 ticket_no 作为幂等键',
    path: ['source_key'],
  });

const toggleSchema = z.object({
  completed: z.boolean().optional(),
  is_completed: z.boolean().optional(),
});

const rescheduleSchema = z.object({
  departure_date: dateOnly,
  return_date: dateOnly.nullable().optional(),
  // 可选：确认改期时复查行程版本（F1/T13）；不传仍兼容旧客户端。
  expected_version: z.number().int().positive().nullable().optional(),
});

const cancelApplySchema = z
  .object({
    keep_task_ids: z.array(idString).max(300).optional(),
    keep_ids: z.array(idString).max(300).optional(),
  })
  .refine((v) => v.keep_task_ids !== undefined || v.keep_ids !== undefined, {
    message: '必须显式提供 keep_task_ids（可为空数组 [] 表示不保留任何未完成事项）',
    path: ['keep_task_ids'],
  });

const selectionSchema = z
  .object({
    candidate_ids: z.array(idString).max(200).optional(),
    ids: z.array(idString).max(200).optional(),
    photo_candidate_ids: z.array(idString).max(100).optional(),
    transaction_candidate_ids: z.array(idString).max(100).optional(),
  })
  .refine(
    (v) => v.candidate_ids !== undefined || v.ids !== undefined || v.photo_candidate_ids !== undefined || v.transaction_candidate_ids !== undefined,
    { message: '需要 candidate_ids（可同时传 photo_candidate_ids / transaction_candidate_ids）', path: ['candidate_ids'] },
  );

function parseBody<S extends z.ZodTypeAny>(schema: S, value: unknown): z.infer<S> {
  const parsed = schema.safeParse(value ?? {});
  if (!parsed.success) {
    const first = parsed.error.issues[0];
    throw new HttpError(400, 'invalid_body', first?.message ?? '请求参数不合法', {
      issues: parsed.error.issues.map((i) => ({ path: i.path.join('.'), message: i.message })),
    });
  }
  return parsed.data;
}

function memberIdOf(req: FastifyRequest): string {
  const id = req.member?.id;
  if (!id) throw new HttpError(401, 'unauthorized', '未登录或成员身份无效');
  return id;
}

function tripIdOf(req: FastifyRequest): string {
  const { tripId } = req.params as { tripId?: string };
  const id = String(tripId ?? '').trim();
  if (!id || id.length > 200) throw new HttpError(400, 'invalid_trip_id', '无效的行程 id');
  return id;
}

function collectCandidateIds(v: z.infer<typeof selectionSchema>): string[] {
  return [...(v.candidate_ids ?? []), ...(v.ids ?? []), ...(v.photo_candidate_ids ?? []), ...(v.transaction_candidate_ids ?? [])];
}

export function registerTripPrepRoutes(app: FastifyInstance): void {
  ensureTripPrepSchema(getDb());

  // ---- 导入 / 预览 -------------------------------------------------
  app.post('/api/trip-prep/preview', async (req) => {
    const body = parseBody(importSchema, req.body) as TripImportInput;
    return previewTripImport(getDb(), memberIdOf(req), body);
  });

  const previewAlias = async (req: FastifyRequest) => {
    const body = parseBody(importSchema, req.body) as TripImportInput;
    return previewTripImport(getDb(), memberIdOf(req), body);
  };
  app.post('/api/trip-prep/import/preview', previewAlias);

  const createHandler = async (req: FastifyRequest, reply: FastifyReply) => {
    const body = parseBody(importSchema, req.body) as TripImportInput;
    const result = importTrip(getDb(), memberIdOf(req), body);
    reply.code(result.action === 'created' ? 201 : 200);
    return result;
  };
  app.post('/api/trip-prep', createHandler);
  app.post('/api/trip-prep/create', createHandler);
  app.post('/api/trip-prep/import', createHandler);

  // ---- 列表 / 详情 -------------------------------------------------
  app.get('/api/trip-prep', async (req) => listTripPrep(getDb(), memberIdOf(req)));
  app.get('/api/trip-prep/:tripId', async (req) => getTripPrepDetail(getDb(), memberIdOf(req), tripIdOf(req)));

  // ---- 清单勾选 ----------------------------------------------------
  app.post('/api/trip-prep/:tripId/checklist/:taskId/toggle', async (req) => {
    const { taskId } = req.params as { taskId?: string };
    const tid = String(taskId ?? '').trim();
    if (!tid || tid.length > 200) throw new HttpError(400, 'invalid_task_id', '无效的准备事项 id');
    const body = parseBody(toggleSchema, req.body);
    const completed = body.completed !== undefined ? body.completed : body.is_completed;
    return toggleChecklistTask(getDb(), memberIdOf(req), tripIdOf(req), tid, completed);
  });

  // ---- 改期 --------------------------------------------------------
  app.post('/api/trip-prep/:tripId/reschedule/preview', async (req) => {
    const body = parseBody(rescheduleSchema, req.body);
    return previewReschedule(getDb(), memberIdOf(req), tripIdOf(req), body);
  });
  app.post('/api/trip-prep/:tripId/reschedule/apply', async (req) => {
    const body = parseBody(rescheduleSchema, req.body);
    return applyReschedule(getDb(), memberIdOf(req), tripIdOf(req), body);
  });

  // ---- 取消 / 退票 -------------------------------------------------
  app.post('/api/trip-prep/:tripId/cancel/preview', async (req) => previewCancel(getDb(), memberIdOf(req), tripIdOf(req)));
  app.post('/api/trip-prep/:tripId/cancel/apply', async (req) => {
    const body = parseBody(cancelApplySchema, req.body);
    const keep = [...(body.keep_task_ids ?? []), ...(body.keep_ids ?? [])];
    return applyCancel(getDb(), memberIdOf(req), tripIdOf(req), keep);
  });

  // ---- 旅后整理 ----------------------------------------------------
  app.get('/api/trip-prep/:tripId/post-trip/candidates', async (req) => getPostTripCandidates(getDb(), memberIdOf(req), tripIdOf(req)));

  app.post('/api/trip-prep/:tripId/post-trip/select', async (req) => {
    const body = parseBody(selectionSchema, req.body);
    return selectPostTripCandidates(getDb(), memberIdOf(req), tripIdOf(req), collectCandidateIds(body));
  });
  app.post('/api/trip-prep/:tripId/post-trip/unselect', async (req) => {
    const body = parseBody(selectionSchema, req.body);
    return unselectPostTripCandidates(getDb(), memberIdOf(req), tripIdOf(req), collectCandidateIds(body));
  });

  // ---- 家庭预览 / 导出 --------------------------------------------
  app.get('/api/trip-prep/:tripId/family-preview', async (req) => getFamilyTripPreview(getDb(), memberIdOf(req), tripIdOf(req)));

  app.get('/api/trip-prep/:tripId/export', async (req, reply) => {
    const preview = getFamilyTripPreview(getDb(), memberIdOf(req), tripIdOf(req));
    const q = (req.query ?? {}) as Record<string, unknown>;
    const format = typeof q.format === 'string' ? q.format.trim().toLowerCase() : 'json';
    if (format === 'markdown' || format === 'md') {
      reply.type('text/markdown; charset=utf-8');
      return buildTripPrepMarkdown(preview);
    }
    return preview;
  });
}

// 便于测试/集成方直接引用模板键类型
export type { ChecklistTemplateKey };
