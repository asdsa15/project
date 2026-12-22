/**
 * LifeOS v1.9 财务闭环路由（闭环 1 小票一拍四联 + 闭环 3 垫付/报销/核销）。
 *
 * 小票：
 *   POST /api/receipts/commit               小票一拍四联提交（幂等键 receipt_id；可选 steps 单步重试）
 *   GET  /api/receipts/commits/:receipt_id  读取已存回执（仅本人）
 * 报销：
 *   GET    /api/reimbursements                        列表（?status=open|partial|settled|written_off|all&include_deleted=true|false）
 *   POST   /api/reimbursements                        创建报销单（201）
 *   GET    /api/reimbursements/:id                    详情
 *   PATCH  /api/reimbursements/:id                    修改（元数据任意状态；expected_amount_cents 仅未结算未核销时可改）
 *   DELETE /api/reimbursements/:id                    软删（已有结算 → 409；幂等）
 *   POST   /api/reimbursements/:id/settle             结算到账 {amount_cents>0, txn_id?, settled_at?}
 *   POST   /api/reimbursements/:id/write-off          核销剩余转个人承担 {amount_cents?}（缺省=全部剩余；仅支持全额核销剩余）
 *
 * 鉴权：沿用全局 X-API-Key → req.member（registerV19FinanceRoutes 需在鉴权钩子与 registerV20Routes 之前/任意顺序由 app.ts 注册，
 * 只注册路由本身）。错误统一由 app 的 error handler 输出 {error:{code,message}}。
 * 本文件不依赖 `req.member` 以外的全局状态；测试脚本可在进程内自行调用 registerV19FinanceRoutes(app)。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { commitReceipt, ensureV19FinanceTables, getReceiptCommit } from '../modules/v19/receipt-commit.js';
import {
  createReimbursement,
  deleteReimbursement,
  getReimbursement,
  listReimbursements,
  settleReimbursement,
  updateReimbursement,
  writeOffReimbursement,
} from '../modules/v19/reimburse.js';

export function registerV19FinanceRoutes(app: FastifyInstance): void {
  // 模块自有表保底创建（receipt_commits / price_records）；失败不阻塞路由注册，由具体步骤报错
  try {
    ensureV19FinanceTables(getDb());
  } catch {
    /* ignore：首次 commit 时还会再次尝试 */
  }

  /* ------------------------------ 小票一拍四联 ------------------------------ */

  app.post('/api/receipts/commit', async (req) => {
    return commitReceipt(getDb(), req.member.id, req.body ?? {});
  });

  app.get('/api/receipts/commits/:receipt_id', async (req) => {
    const { receipt_id } = req.params as { receipt_id: string };
    return getReceiptCommit(getDb(), req.member.id, decodeURIComponent(receipt_id));
  });

  /* ------------------------------ 垫付 / 报销 ------------------------------ */

  app.get('/api/reimbursements', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    return listReimbursements(getDb(), req.member.id, {
      status: q.status,
      includeDeleted: q.include_deleted,
    });
  });

  app.post('/api/reimbursements', async (req, reply) => {
    const view = createReimbursement(getDb(), req.member.id, req.body ?? {});
    reply.code(201);
    return view;
  });

  app.get('/api/reimbursements/:id', async (req) => {
    const { id } = req.params as { id: string };
    return getReimbursement(getDb(), req.member.id, id);
  });

  app.patch('/api/reimbursements/:id', async (req) => {
    const { id } = req.params as { id: string };
    return updateReimbursement(getDb(), req.member.id, id, req.body ?? {});
  });

  app.delete('/api/reimbursements/:id', async (req) => {
    const { id } = req.params as { id: string };
    return deleteReimbursement(getDb(), req.member.id, id);
  });

  app.post('/api/reimbursements/:id/settle', async (req) => {
    const { id } = req.params as { id: string };
    return settleReimbursement(getDb(), req.member.id, id, req.body ?? {});
  });

  app.post('/api/reimbursements/:id/write-off', async (req) => {
    const { id } = req.params as { id: string };
    return writeOffReimbursement(getDb(), req.member.id, id, req.body ?? undefined);
  });
}
