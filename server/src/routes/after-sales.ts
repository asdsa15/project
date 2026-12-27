/**
 * LifeOS 2.7.x · 退换货与保修跟踪路由（/api/after-sales）
 *
 * 鉴权沿用 app.ts 的全局 onRequest 钩子（X-API-Key → req.member）；
 * 所有读写都按 req.member.id 做 owner 隔离，本模块不信任任何客户端传入的 owner_id。
 *
 *   POST   /api/after-sales                         创建售后单（201）
 *   GET    /api/after-sales                         列表（?status=&resolution=&limit=&offset=）
 *   GET    /api/after-sales/reminders               提醒候选（?today=YYYY-MM-DD&within_days=7）
 *   GET    /api/after-sales/:id                     详情（含 items / refunds / events / links）
 *   PATCH  /api/after-sales/:id                     更新期限/备注/物流占位/标题（expected_version）
 *   POST   /api/after-sales/:id/refunds             记录实际退款到账（幂等键 + expected_version）
 *   POST   /api/after-sales/:id/refund              同上（单数别名）
 *   POST   /api/after-sales/:id/events              寄回 / 等待退款 / 换货寄出与收到 / 备注
 *   POST   /api/after-sales/:id/event               同上（单数别名）
 *   POST   /api/after-sales/:id/link-asset          关联资产 / 资产文档（可选同时确认保修截止日）
 *   GET    /api/after-sales/:id/impact              影响清单（?item_id=&mode=return|correct，只读）
 *   POST   /api/after-sales/:id/impact              确认寄回 / 调整库存 / 重新待购 / 更正（逐项回执 + 幂等键）
 *
 * 错误统一抛 HttpError，由 app.ts 的 error handler 映射为 { error, message, ...extra }；
 * 409 错误会在 extra.latest 中附带最新售后单视图。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError, validDay } from '../lib/sync.js';
import {
  addAfterSalesEvent,
  createAfterSalesCase,
  ensureAfterSalesSchema,
  getAfterSalesCase,
  linkAfterSalesAsset,
  listAfterSalesCases,
  listAfterSalesReminders,
  previewAfterSalesImpact,
  recordAfterSalesRefund,
  submitAfterSalesImpact,
  updateAfterSalesCase,
} from '../lib/after-sales.js';

function memberId(req: FastifyRequest): string {
  const member = req.member;
  if (!member || typeof member.id !== 'string' || !member.id) {
    throw new HttpError(401, 'unauthorized', '缺少成员身份，请先通过 X-API-Key 鉴权');
  }
  return member.id;
}

const paramsSchema = z.object({ id: z.string().trim().min(1).max(128) });

function caseIdOf(req: FastifyRequest): string {
  const parsed = paramsSchema.safeParse(req.params ?? {});
  if (!parsed.success) throw new HttpError(400, 'invalid_params', '售后单编号无效');
  return parsed.data.id;
}

export function registerAfterSalesRoutes(app: FastifyInstance): void {
  // 模块自有表保底创建；失败不阻断注册，首次读写时 / 启动迁移仍会再建
  try {
    ensureAfterSalesSchema(getDb());
  } catch {
    /* ignore */
  }

  app.post('/api/after-sales', async (req, reply) => {
    const view = createAfterSalesCase(getDb(), memberId(req), req.body ?? {});
    reply.code(201);
    return view;
  });

  app.get('/api/after-sales', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    return listAfterSalesCases(getDb(), memberId(req), {
      status: q.status,
      resolution: q.resolution,
      limit: q.limit,
      offset: q.offset,
    });
  });

  // 注意：/reminders 必须先于 /:id 声明
  app.get('/api/after-sales/reminders', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    if (q.today !== undefined && q.today !== null && q.today !== '') {
      if (typeof q.today !== 'string' || !validDay(q.today)) {
        throw new HttpError(400, 'invalid_query', 'today 须为 YYYY-MM-DD');
      }
    }
    return listAfterSalesReminders(getDb(), memberId(req), {
      today: q.today,
      withinDays: q.within_days,
    });
  });

  app.get('/api/after-sales/:id', async (req) => {
    return getAfterSalesCase(getDb(), memberId(req), caseIdOf(req));
  });

  app.patch('/api/after-sales/:id', async (req) => {
    return updateAfterSalesCase(getDb(), memberId(req), caseIdOf(req), req.body ?? {});
  });

  const refundHandler = async (req: FastifyRequest) => {
    return recordAfterSalesRefund(getDb(), memberId(req), caseIdOf(req), req.body ?? {});
  };
  app.post('/api/after-sales/:id/refunds', refundHandler);
  app.post('/api/after-sales/:id/refund', refundHandler);

  const eventHandler = async (req: FastifyRequest) => {
    return addAfterSalesEvent(getDb(), memberId(req), caseIdOf(req), req.body ?? {});
  };
  app.post('/api/after-sales/:id/events', eventHandler);
  app.post('/api/after-sales/:id/event', eventHandler);

  app.post('/api/after-sales/:id/link-asset', async (req) => {
    return linkAfterSalesAsset(getDb(), memberId(req), caseIdOf(req), req.body ?? {});
  });

  // P1 F1「改一处先看影响」：确认寄回前的影响清单（只读）与逐项回执提交
  app.get('/api/after-sales/:id/impact', async (req) => {
    return previewAfterSalesImpact(getDb(), memberId(req), caseIdOf(req), req.query ?? {});
  });

  app.post('/api/after-sales/:id/impact', async (req) => {
    return submitAfterSalesImpact(getDb(), memberId(req), caseIdOf(req), req.body ?? {});
  });
}
