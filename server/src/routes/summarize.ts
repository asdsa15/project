/**
 * LifeOS v1.8 §3.2 多场景摘要路由（由 app.ts 调用 registerSummarizeRoutes(app) 注册）：
 *  - POST /api/ai/summarize/chat      家庭聊天一键摘要（默认取最近窗口内未读消息，或指定 message_ids）
 *  - POST /api/ai/summarize/trip/:tripId  行程一键总结（关联账单 + 城市轨迹 + 共同回忆）
 * 鉴权：沿用全局鉴权钩子注入的 req.member；成员隔离/行程可见性在 lib/summarize.ts 内校验。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { summarizeChatMessages, summarizeTripById } from '../lib/summarize.js';

const chatSummaryBodySchema = z.object({
  message_ids: z
    .array(z.string().trim().min(1, '消息 id 不能为空').max(120))
    .max(200, '一次最多摘要 200 条消息')
    .optional(),
  limit: z.coerce
    .number()
    .int('limit 必须是整数')
    .min(15, 'limit 取值范围为 15–200')
    .max(200, 'limit 取值范围为 15–200')
    .optional(),
});

const tripParamsSchema = z.object({
  tripId: z.string().trim().min(1).max(120),
});

export async function registerSummarizeRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/ai/summarize/chat', async (req) => {
    const parsed = chatSummaryBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      const firstIssue = parsed.error.issues[0];
      throw new HttpError(400, 'invalid_body', firstIssue?.message ?? '请求参数不合法');
    }
    const result = await summarizeChatMessages(req.member.id, parsed.data, req.log);
    return {
      summary: result.summary,
      action_items: result.action_items,
      pending_questions: result.pending_questions,
      source: result.source,
      message_count: result.message_count,
      ...(result.model ? { model: result.model } : {}),
    };
  });

  app.post('/api/ai/summarize/trip/:tripId', async (req) => {
    const parsed = tripParamsSchema.safeParse(req.params ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', '行程 ID 不合法');
    }
    return summarizeTripById(req.member.id, parsed.data.tripId, req.log);
  });
}
