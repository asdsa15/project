/**
 * LifeOS 2.8.x · E3 周决策队列路由（registerWeeklyDecisionsRoutes）
 *
 *   GET  /api/weekly-decisions?scope=personal|family&at=ISO
 *        → 最多 3 条待决定事项（确定性排序、按 scope 隔离状态）；空队列 should_notify=false
 *   GET  /api/weekly-decisions/weekly?week_start=YYYY-MM-DD&scope=personal|family&at=ISO
 *        → 队列（items + queue 别名）+ 仅聚合数字的安全家庭计数 family_counts
 *   POST /api/weekly-decisions/:id/action
 *        body { action: 'done'|'snooze'|'ignore', until?: ISO|YYYY-MM-DD, at?: ISO, scope?: 'personal'|'family' }
 *        - done   : todo 就地完成 / handoff 就地接受 / 其余来源记录已处理
 *        - snooze : 必须显式 until（晚于当前时间），到点后重现
 *        - ignore : 仅当前自然周（北京时间周一起算）隐藏，下一周自动重现
 *
 * 鉴权沿用 app.ts 的 X-API-Key onRequest 钩子（req.member）；本模块不读取任何 AI 开关、
 * 不调用 LLM 或外部网络，关闭 AI 后仍可用。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  applyWeeklyDecisionAction,
  buildWeeklyDecisionQueue,
  getWeeklyDecisionReport,
  type WeeklyDecisionReportOptions,
  type WeeklyDecisionQueueOptions,
} from '../lib/weekly-decisions.js';

function q(req: { query?: unknown }): Record<string, unknown> {
  return (req.query ?? {}) as Record<string, unknown>;
}

function queryStr(v: unknown): string | undefined {
  return typeof v === 'string' && v.trim() !== '' ? v.trim() : undefined;
}

function requireMember(req: { member?: { id?: string } }): { id: string } {
  if (!req.member || typeof req.member.id !== 'string' || req.member.id === '') {
    throw new HttpError(401, 'unauthorized', '缺少登录成员');
  }
  return req.member as { id: string };
}

export function registerWeeklyDecisionsRoutes(app: FastifyInstance): void {
  // 1) 本周待决定队列
  app.get('/api/weekly-decisions', async (req) => {
    const member = requireMember(req);
    const query = q(req);
    const opts: WeeklyDecisionQueueOptions = {};
    if (query['scope'] !== undefined) opts.scope = query['scope'] as WeeklyDecisionQueueOptions['scope'];
    const at = queryStr(query['at']);
    if (at !== undefined) opts.at = at;
    return buildWeeklyDecisionQueue(getDb(), member, opts);
  });

  // 2) 周报扩展：队列 + 安全家庭计数（路由注册在参数路由之前，避免歧义）
  app.get('/api/weekly-decisions/weekly', async (req) => {
    const member = requireMember(req);
    const query = q(req);
    const opts: WeeklyDecisionReportOptions = {};
    if (query['scope'] !== undefined) opts.scope = query['scope'] as WeeklyDecisionReportOptions['scope'];
    const at = queryStr(query['at']);
    if (at !== undefined) opts.at = at;
    const weekStart = queryStr(query['week_start']);
    if (weekStart !== undefined) opts.week_start = weekStart;
    return getWeeklyDecisionReport(getDb(), member, opts);
  });

  // 3) 原地处理：done / snooze / ignore
  app.post('/api/weekly-decisions/:id/action', async (req) => {
    const member = requireMember(req);
    const id = String((req.params as { id?: string }).id ?? '');
    const body = (req.body ?? {}) as Record<string, unknown>;
    if (!body || typeof body !== 'object' || Array.isArray(body)) {
      throw new HttpError(400, 'invalid_body', '请求体必须为 JSON 对象');
    }
    return applyWeeklyDecisionAction(getDb(), member, {
      id,
      action: body['action'],
      until: body['until'],
      at: body['at'],
      scope: body['scope'],
    });
  });
}
