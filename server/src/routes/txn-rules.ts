/**
 * v16 批次 0.8：记账轻量规则 API（/api/txn-rules）。
 * 鉴权沿用 app.ts 的全局 onRequest 钩子（req.member）；所有操作按 req.member.id 隔离。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify';
import {
  applyRulesToTransactions,
  createRule,
  deleteRule,
  learnRuleFromCorrection,
  listRules,
  testRule,
  updateRule,
} from '../lib/txn-rules.js';
import { HttpError } from '../lib/sync.js';

function parseDryRun(value: unknown): boolean | undefined {
  if (value === undefined || value === null || value === '') return undefined;
  if (value === true || value === 1 || value === '1' || value === 'true') return true;
  if (value === false || value === 0 || value === '0' || value === 'false') return false;
  throw new HttpError(400, 'invalid_dry_run', 'dry_run 只能是 true 或 false');
}

function idParam(req: FastifyRequest): string {
  const id = (req.params as { id?: unknown } | undefined)?.id;
  return typeof id === 'string' ? id : '';
}

export async function registerTxnRulesRoutes(app: FastifyInstance): Promise<void> {
  // 列表：按 priority DESC、创建顺序升序；同时返回上限与已用数量
  app.get('/api/txn-rules', async (req) => listRules(req.member.id));

  // 新建：每个 owner 最多 20 条（含 disabled），第 21 条返回 409 rule_limit_reached
  app.post('/api/txn-rules', async (req, reply) => {
    const created = createRule(req.member.id, req.body);
    return reply.code(201).send(created);
  });

  // 显式核对即学习：POST /api/txn-rules/learn {counterparty?, merchant?, note?, category, txn_id?}
  // B1：单笔改分类不再自动学习；只有调用本接口才保存/更新规则并写学习审计日志（返回 { rule, created, ..., applied }）。
  // 带 txn_id 时只把该笔定为 user 分类；随后仅用新规则补其他本人未分类/parser 猜测的流水（不覆盖已有可信分类）。
  app.post('/api/txn-rules/learn', async (req) => {
    const body = req.body;
    if (body === null || typeof body !== 'object' || Array.isArray(body)) {
      throw new HttpError(400, 'invalid_rule', '参数校验失败：请求体必须是 JSON 对象');
    }
    const b = body as Record<string, unknown>;
    const str = (v: unknown, label: string, max: number): string | null => {
      if (v === undefined || v === null) return null;
      if (typeof v !== 'string') throw new HttpError(400, 'invalid_rule', `${label}必须是字符串`);
      const t = v.trim();
      if (Array.from(t).length > max) throw new HttpError(400, 'invalid_rule', `${label}不能超过 ${max} 个字符`);
      return t === '' ? null : t;
    };
    const category = str(b['category'], '分类', 30);
    if (!category) throw new HttpError(400, 'invalid_rule', '分类不能为空');
    const counterparty = str(b['counterparty'], '对方', 120);
    const merchant = str(b['merchant'], '商户', 120);
    const note = str(b['note'], '备注', 300);
    if (!counterparty && !merchant && !note) {
      throw new HttpError(400, 'invalid_rule', '缺少可用于学习的关键词（对方/商户/备注至少填一个）');
    }
    const txnId = str(b['txn_id'], '交易编号', 120);
    const outcome = learnRuleFromCorrection(req.member.id, {
      counterparty,
      merchant,
      note,
      category,
      txnId,
      source: 'learn',
    });
    return outcome;
  });

  // 应用规则到未分类交易（只补空分类、kind='payment'、未删、本人）；?dry_run=true 只预演
  app.post('/api/txn-rules/apply', async (req) => {
    const query = (req.query ?? {}) as Record<string, unknown>;
    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    const dryRun = parseDryRun(query['dry_run']) ?? parseDryRun(body['dry_run']) ?? false;
    return applyRulesToTransactions(req.member.id, { dryRun });
  });

  // 试用单条规则：POST /api/txn-rules/:id/test?sample=星巴克 （sample 也可放 JSON body）
  app.post('/api/txn-rules/:id/test', async (req) => {
    const query = (req.query ?? {}) as Record<string, unknown>;
    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    const raw = query['sample'] !== undefined ? query['sample'] : body['sample'];
    if (raw !== undefined && raw !== null && typeof raw !== 'string') {
      throw new HttpError(400, 'invalid_sample', 'sample 必须是字符串');
    }
    const sample = typeof raw === 'string' ? raw : '';
    if (sample.length > 500) throw new HttpError(400, 'invalid_sample', 'sample 不能超过 500 个字符');
    return testRule(req.member.id, idParam(req), sample);
  });

  // PUT 与 PATCH 都接受部分字段更新（PUT 也允许只传要改的字段，便于 App 复用）
  const updateHandler = async (req: FastifyRequest) => updateRule(req.member.id, idParam(req), req.body);
  app.put('/api/txn-rules/:id', updateHandler);
  app.patch('/api/txn-rules/:id', updateHandler);

  app.delete('/api/txn-rules/:id', async (req) => deleteRule(req.member.id, idParam(req)));
}
