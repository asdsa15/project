/**
 * 家庭厨房路由（LifeOS 1.4.9）：
 *  - GET  /api/kitchen/recipes/:id/missing                       菜谱缺料分析（本地别名 + 可选 AI 归一）
 *  - POST /api/kitchen/recipes/:id/add-missing-to-shopping       缺料加入家庭共享购物清单（去重）
 *  - POST /api/kitchen/pantry/batch                              冰箱库存批量录入（坏行跳过并记入 errors）
 * 核心逻辑都在 lib/kitchen.ts，路由只做参数校验与错误映射；成员/权限由全局鉴权钩子注入 req.member。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { addMissingToShopping, addPantryBatch, analyzeRecipeMissing } from '../lib/kitchen.js';

/** 缺料转购物清单的请求体：允许空对象；items 可选（传了就用传入条目，否则按缺料分析结果） */
const addMissingBody = z.object({
  items: z
    .array(
      z.object({
        name: z.string().trim().min(1).max(200),
        qty: z.union([z.string(), z.number().finite()]).nullish(),
      }),
    )
    .max(100)
    .optional(),
  use_ai: z.boolean().optional(),
});

/** 批量录入信封：items 必须存在且为 1..50 的数组；单条内容由 lib/kitchen 逐条校验 */
const pantryBatchEnvelope = z.object({
  items: z.array(z.unknown()).min(1).max(50),
});

export function registerKitchenRoutes(app: FastifyInstance): void {
  app.get('/api/kitchen/recipes/:id/missing', async (req) => {
    const { id } = req.params as { id: string };
    const q = (req.query ?? {}) as Record<string, unknown>;
    const raw = typeof q.use_ai === 'string' ? q.use_ai.trim() : q.use_ai;
    // use_ai=0/false 关闭 AI 归一；缺省或其它值按开启处理（真正调用前还会检查 LLM 配置与是否有缺料）
    const useAi = !(raw === '0' || raw === 'false' || raw === 'FALSE' || raw === 'False' || raw === 'off' || raw === false);
    return analyzeRecipeMissing(getDb(), req.member.id, id, { useAi });
  });

  app.post('/api/kitchen/recipes/:id/add-missing-to-shopping', async (req) => {
    const { id } = req.params as { id: string };
    const parsed = addMissingBody.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', '请求内容不正确，请检查食材名称与数量');
    }
    return addMissingToShopping(getDb(), req.member, id, parsed.data);
  });

  app.post('/api/kitchen/pantry/batch', async (req) => {
    const parsed = pantryBatchEnvelope.safeParse(req.body);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', 'items 需为 1–50 条食材');
    }
    return addPantryBatch(getDb(), req.member, parsed.data.items);
  });
}
