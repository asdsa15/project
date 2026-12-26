/**
 * LifeOS 2.7.x · 未来 30 天资金日历路由（D 批）
 *
 * 全部挂在 /api/finance-calendar 下，依赖 app.ts 全局 onRequest 鉴权钩子（req.member 为当前成员）：
 *   GET  /api/finance-calendar?from=YYYY-MM-DD&days=30&filter=pending|all|confirmed|skipped&include_candidates=1
 *   GET  /api/finance-calendar/summary?from=YYYY-MM-DD&days=30[&today=YYYY-MM-DD]
 *   POST /api/finance-calendar/occurrences/:key/confirm
 *        body: { txn_id?, txn_ids?, mode?: 'auto'|'handled'|'link', expected_version?, idempotency_key?, note?,
 *                currency?, fx_rate_to_cny? }
 *   POST /api/finance-calendar/occurrences/:key/skip     body: { expected_version?, idempotency_key? }
 *   POST /api/finance-calendar/occurrences/:key/unskip   body: { expected_version?, idempotency_key? }
 *   POST /api/finance-calendar/occurrences/:key/unmatch  body: { expected_version?, idempotency_key? }
 *
 * :key 为 `<kind>:<source_id>:<YYYY-MM-DD>`（客户端需 encodeURIComponent，Fastify 会解码）；
 * 仅使用 req.member.id —— 不信任任何 body/query 中的 member_id，私有财务行仅本人可见可写，
 * 家庭共享订阅仅返回聚合后的发生项（已关联流水仅确认人本人可见），不暴露其他成员金额。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { getDb } from '../db/index.js';
import {
  confirmOccurrence,
  ensureFinanceCalendarSchema,
  getFinanceCalendar,
  getFinanceSummary,
  skipOccurrence,
  unmatchOccurrence,
  unskipOccurrence,
} from '../lib/finance-calendar.js';
import { HttpError } from '../lib/sync.js';

type AuthedRequest = FastifyRequest & { member?: { id?: string; name?: string } };

function requireMember(req: FastifyRequest): string {
  const id = (req as AuthedRequest).member?.id;
  if (typeof id !== 'string' || id === '') {
    throw new HttpError(401, 'unauthorized', '缺少成员身份');
  }
  return id;
}

function queryOf(req: FastifyRequest): Record<string, unknown> {
  const q = req.query;
  return q !== null && typeof q === 'object' ? (q as Record<string, unknown>) : {};
}

function paramKey(req: FastifyRequest): string {
  const params = req.params;
  const key = params !== null && typeof params === 'object' ? (params as { key?: unknown }).key : undefined;
  if (typeof key !== 'string' || key === '') {
    throw new HttpError(400, 'invalid_occurrence_key', '缺少发生项键');
  }
  return key;
}

export function registerFinanceCalendarRoutes(app: FastifyInstance): void {
  try {
    ensureFinanceCalendarSchema(getDb());
  } catch {
    /* 数据库尚未就绪时，首个请求内会再次 ensure */
  }

  app.get('/api/finance-calendar', async (req) => {
    const memberId = requireMember(req);
    return getFinanceCalendar(getDb(), memberId, queryOf(req));
  });

  app.get('/api/finance-calendar/summary', async (req) => {
    const memberId = requireMember(req);
    return getFinanceSummary(getDb(), memberId, queryOf(req));
  });

  app.post('/api/finance-calendar/occurrences/:key/confirm', async (req) => {
    const memberId = requireMember(req);
    return confirmOccurrence(getDb(), memberId, paramKey(req), req.body ?? {});
  });

  app.post('/api/finance-calendar/occurrences/:key/skip', async (req) => {
    const memberId = requireMember(req);
    return skipOccurrence(getDb(), memberId, paramKey(req), req.body ?? {});
  });

  app.post('/api/finance-calendar/occurrences/:key/unskip', async (req) => {
    const memberId = requireMember(req);
    return unskipOccurrence(getDb(), memberId, paramKey(req), req.body ?? {});
  });

  app.post('/api/finance-calendar/occurrences/:key/unmatch', async (req) => {
    const memberId = requireMember(req);
    return unmatchOccurrence(getDb(), memberId, paramKey(req), req.body ?? {});
  });
}
