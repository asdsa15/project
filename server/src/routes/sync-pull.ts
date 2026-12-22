/**
 * P1-A §7.1/7.2：批量只读同步拉取路由。
 *   POST /api/sync/pull
 * 认证：沿用 app.ts 全局 onRequest 鉴权（未认证 401）。
 * 非法请求体 → 400 invalid_body；单个资源错误/未知/预算不足都在 200 响应的 results 中逐项返回。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { pullSyncBatch, type SyncPullRequest } from '../lib/sync-batch.js';

const ResourceItem = z
  .object({
    resource: z.string().min(1).max(100),
    after_seq: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER).optional(),
    cursor: z.string().min(1).max(4096).optional(),
  })
  .refine((v) => !(v.after_seq !== undefined && v.cursor !== undefined), {
    message: 'after_seq 与 cursor 不能同时传入',
  });

const SyncPullBody = z
  .object({
    protocol: z.literal(1),
    client: z.string().max(200).optional(),
    instance: z.string().max(200).optional(),
    perm_versions: z.record(z.string().max(100), z.number().int().min(0)).optional(),
    priority: z.array(z.string().max(100)).max(64).optional(),
    want_members: z.boolean().optional(),
    want_briefing: z.boolean().optional(),
    rebuild: z.array(z.string().max(100)).max(64).optional(),
    resources: z.array(ResourceItem).max(64),
  })
  .superRefine((v, ctx) => {
    const seen = new Set<string>();
    v.resources.forEach((r, i) => {
      if (seen.has(r.resource)) {
        ctx.addIssue({
          code: z.ZodIssueCode.custom,
          path: ['resources', i, 'resource'],
          message: `重复的资源：${r.resource}`,
        });
      }
      seen.add(r.resource);
    });
  });

export async function registerSyncPullRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/sync/pull', async (req) => {
    const parsed = SyncPullBody.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(
        400,
        'invalid_body',
        parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '),
      );
    }
    return pullSyncBatch(req.member, parsed.data as SyncPullRequest, req.id);
  });
}
