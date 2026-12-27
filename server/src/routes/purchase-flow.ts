/**
 * LifeOS 2.6.0 B-batch · 采购流程路由（小票入账 + 购物计划 → 实际购买）。
 *
 * 挂载前缀：/api/purchase-flow（由 app.ts 调 registerPurchaseFlowRoutes(app) 注册）。
 * 鉴权沿用全局 onRequest 钩子写入的 req.member；本模块不自行解析 token。
 *
 * 端点：
 *   POST /api/purchase-flow/receipts/preview                 预览/校验/（save_draft=true 时）存草稿
 *   POST /api/purchase-flow/receipts/commit                  分步入账（201 新建/推进，200 幂等回放）
 *   GET  /api/purchase-flow/receipts/:receipt_id             读取回执（仅 owner）
 *   POST /api/purchase-flow/receipts/:receipt_id/undo        按 expected_version 补偿撤销（仅 owner）
 *   POST /api/purchase-flow/shopping-runs                    创建购物计划（认领 / 指定数量）
 *   GET  /api/purchase-flow/shopping-runs/recent             最近一份已核对且未撤销的本人购物计划（「照上次买」，仅 owner；字面量路由先于 /:run_id 注册）
 *   GET  /api/purchase-flow/shopping-runs/:run_id            读取购物计划及匹配结果（仅 owner）
 *   GET  /api/purchase-flow/shopping-runs/:run_id/family     家庭视图：只含 title / qty / status（owner 或仍有效的共享授权，逐次核对）
 *   GET  /api/purchase-flow/shopping-runs/:run_id/shares     列出共享授权（仅 owner）
 *   POST /api/purchase-flow/shopping-runs/:run_id/shares     授予共享授权：scope=family | scope=member + viewer_id(s) / expires_at（仅 owner）
 *   POST /api/purchase-flow/shopping-runs/:run_id/shares/revoke  撤销共享授权（仅 owner；DELETE .../shares 等价）
 *   DELETE /api/purchase-flow/shopping-runs/:run_id/shares   撤销共享授权（body 同 revoke；仅 owner）
 *   POST /api/purchase-flow/shopping-runs/:run_id/match      提交实际购买行 → 匹配
 *   POST /api/purchase-flow/shopping-runs/:run_id/undo       撤销本次购物计划（expected_version）
 */
import type Database from 'better-sqlite3';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  commitPurchaseReceipt,
  createShoppingRun,
  ensurePurchaseFlowSchema,
  getPurchaseReceipt,
  getShoppingRun,
  getShoppingRunFamily,
  listShoppingRunShares,
  previewPurchaseReceipt,
  getRecentMatchedShoppingRun,
  revokeShoppingRunShare,
  shareShoppingRun,
  submitShoppingRunMatch,
  undoPurchaseReceipt,
  undoPurchaseRun,
  type PurchaseMember,
} from '../lib/purchase-flow.js';

const receiptParamsSchema = z.object({ receipt_id: z.string().trim().min(1).max(200) });
const runParamsSchema = z.object({ run_id: z.string().trim().min(1).max(200) });

function parseParams<T>(schema: z.ZodType<T>, raw: unknown): T {
  const parsed = schema.safeParse(raw);
  if (!parsed.success) {
    const first = parsed.error.issues[0];
    throw new HttpError(400, 'invalid_params', first ? `路径参数无效: ${first.path.join('.')} ${first.message}` : '路径参数无效');
  }
  return parsed.data;
}

/** 路由层只取 req.member.id / name；未通过全局鉴权的请求不会带 member。 */
function memberOf(req: { member?: PurchaseMember }): PurchaseMember {
  const m = req.member;
  if (!m || typeof m.id !== 'string' || m.id === '') {
    throw new HttpError(401, 'unauthorized', '未登录或成员身份无效');
  }
  return { id: m.id, name: m.name, role: m.role };
}

export type RegisterPurchaseFlowOptions = {
  /** 测试可注入内存库；生产不传，使用 getDb()。 */
  db?: Database.Database;
};

export function registerPurchaseFlowRoutes(app: FastifyInstance, opts: RegisterPurchaseFlowOptions = {}): void {
  const db = (): Database.Database => opts.db ?? getDb();
  ensurePurchaseFlowSchema(db());

  app.post('/api/purchase-flow/receipts/preview', async (req) => {
    return previewPurchaseReceipt(db(), memberOf(req as never), req.body);
  });

  app.post('/api/purchase-flow/receipts/commit', async (req, reply) => {
    const result = commitPurchaseReceipt(db(), memberOf(req as never), req.body);
    reply.code(result.idempotent ? 200 : 201);
    return result;
  });

  app.get('/api/purchase-flow/receipts/:receipt_id', async (req) => {
    const { receipt_id } = parseParams(receiptParamsSchema, req.params);
    return getPurchaseReceipt(db(), memberOf(req as never), receipt_id);
  });

  app.post('/api/purchase-flow/receipts/:receipt_id/undo', async (req) => {
    const { receipt_id } = parseParams(receiptParamsSchema, req.params);
    return undoPurchaseReceipt(db(), memberOf(req as never), receipt_id, req.body);
  });

  app.post('/api/purchase-flow/shopping-runs', async (req, reply) => {
    const view = createShoppingRun(db(), memberOf(req as never), req.body);
    reply.code(201);
    return view;
  });

  // 必须注册在 /:run_id 之前，否则 "recent" 会被参数路由吞掉。
  app.get('/api/purchase-flow/shopping-runs/recent', async (req) => {
    return getRecentMatchedShoppingRun(db(), memberOf(req as never));
  });

  app.get('/api/purchase-flow/shopping-runs/:run_id', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return getShoppingRun(db(), memberOf(req as never), run_id);
  });

  app.get('/api/purchase-flow/shopping-runs/:run_id/family', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return getShoppingRunFamily(db(), memberOf(req as never), run_id);
  });

  app.get('/api/purchase-flow/shopping-runs/:run_id/shares', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return listShoppingRunShares(db(), memberOf(req as never), run_id);
  });

  app.post('/api/purchase-flow/shopping-runs/:run_id/shares', async (req, reply) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    const result = shareShoppingRun(db(), memberOf(req as never), run_id, req.body);
    reply.code(201);
    return result;
  });

  app.post('/api/purchase-flow/shopping-runs/:run_id/shares/revoke', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return revokeShoppingRunShare(db(), memberOf(req as never), run_id, req.body);
  });

  app.delete('/api/purchase-flow/shopping-runs/:run_id/shares', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return revokeShoppingRunShare(db(), memberOf(req as never), run_id, req.body);
  });

  app.post('/api/purchase-flow/shopping-runs/:run_id/match', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return submitShoppingRunMatch(db(), memberOf(req as never), run_id, req.body);
  });

  app.post('/api/purchase-flow/shopping-runs/:run_id/undo', async (req) => {
    const { run_id } = parseParams(runParamsSchema, req.params);
    return undoPurchaseRun(db(), memberOf(req as never), run_id, req.body);
  });
}
