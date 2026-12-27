/**
 * §13.3 / §13.5 / §10.6 服务端运维治理路由：
 *  - 管理员临时提权与审计（/api/admin/elevation*、/api/admin/audit*）
 *  - AI 只读诊断问答（/api/admin/diagnostics/ask，需提权 purpose=diagnostics）
 *  - 家庭意见箱（/api/feedback*）
 *  - 每周维护报告（/api/admin/maintenance/weekly*）
 *  - 功能实验范围（/api/features/experiments、/api/admin/features/:id/experiment）
 *
 * 说明：/api/admin/* 在 app.ts 的鉴权钩子里已有统一非管理员 403 前置守卫；各处理器仍显式调用
 * requireAdmin 以保持与既有路由一致的写法。提权仅用于新增的高风险/敏感端点（审计导出、AI 诊断、
 * 使用 AI 的周报生成）；既有管理员端点（备份触发、成员管理、来源/公告等）保持仅角色校验以兼容既有测试。
 */
import type { FastifyInstance } from 'fastify';
import { randomUUID } from 'node:crypto';
import { z } from 'zod';
import { getDb, nowIso } from '../db/index.js';
import { requireAdmin } from '../auth/index.js';
import { HttpError } from '../lib/sync.js';
import { scrubText } from '../lib/redact.js';
import {
  ELEVATION_HEADER,
  ELEVATION_PURPOSES,
  createElevation,
  endElevationSession,
  listMemberElevations,
  presentElevation,
  renewElevationSession,
  requireElevation,
  revokeElevationSession,
  verifyConfirmApiKey,
  type ElevationRow,
} from '../lib/elevation.js';
import {
  buildAuditMarkdown,
  listAdminAudit,
  logAdminAudit,
  presentAuditRow,
  type AdminAuditFilters,
} from '../lib/audit.js';
import {
  answerDiagnosticQuestion,
  buildAdminDiagnostics,
} from '../lib/admin-diagnostics.js';
import {
  EXPERIMENT_SCOPES,
  FEATURE_EXPERIMENT_IDS,
  effectiveFeatureMap,
  getFeatureExperimentRow,
  isDefaultEnabledFeatureExperiment,
  isFeatureEnabledForMember,
  isKnownFeatureExperimentId,
  listExperimentConfigs,
  presentExperiment,
  setFeatureExperiment,
} from '../lib/feature-experiments.js';
import {
  generateWeeklyReport,
  getMaintenanceReport,
  getMaintenanceSettings,
  listMaintenanceReports,
  normalizeWeekStart,
  presentMaintenanceReport,
  renderWeeklyReportMarkdown,
  reviewMaintenanceReport,
  setMaintenancePaused,
} from '../lib/weekly-maintenance.js';
import { chatCompletion, isLlmConfigured } from '../lib/llm.js';

type Json = Record<string, unknown>;

const FEEDBACK_CATEGORIES = ['fault', 'idea', 'good', 'need_convenience'] as const;
const FEEDBACK_STATUSES = ['open', 'triaged', 'done', 'wontfix'] as const;

type FeedbackRow = {
  id: string;
  owner_id: string;
  category: string;
  text: string;
  page: string | null;
  action: string | null;
  app_version: string | null;
  status: string;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  owner_name?: string | null;
};

function presentFeedback(row: FeedbackRow, includeOwner: boolean): Json {
  const base: Json = {
    id: row.id,
    owner_id: row.owner_id,
    category: row.category,
    text: row.text,
    page: row.page,
    action: row.action,
    app_version: row.app_version,
    status: row.status,
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
  if (includeOwner) {
    base['owner_name'] = row.owner_name ?? null;
  }
  return base;
}

function firstIssue(error: z.ZodError): string {
  return (error.issues[0]?.message ?? error.message).slice(0, 300);
}

function queryText(q: Json, key: string): string | null {
  const v = q[key];
  return typeof v === 'string' && v.trim() !== '' ? v.trim() : null;
}

function validateAuditRange(from: string | null, to: string | null): void {
  for (const [label, val] of [
    ['from', from],
    ['to', to],
  ] as const) {
    if (val && !Number.isFinite(Date.parse(val))) {
      throw new HttpError(400, 'invalid_query', `${label} 必须是合法的 ISO 时间`);
    }
  }
}

function memberName(db: ReturnType<typeof getDb>, memberId: string): string | null {
  try {
    const row = db.prepare(`SELECT name FROM members WHERE id = ?`).get(memberId) as { name?: string } | undefined;
    return row?.name ?? null;
  } catch {
    return null;
  }
}

async function withTimeout<T>(promise: Promise<T>, ms: number, message: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<T>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error(message)), ms);
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}

export function registerAdminOpsRoutes(app: FastifyInstance): void {
  // =========================================================================
  // 1) 管理员临时提权
  // =========================================================================

  app.post('/api/admin/elevation', async (req, reply) => {
    requireAdmin(req, '仅管理员可申请临时提权');
    const body = z
      .object({
        reason: z.string().trim().min(1, 'reason 不能为空：请说明提权原因').max(300, 'reason 最长 300 字'),
        purpose: z.enum(ELEVATION_PURPOSES, {
          errorMap: () => ({ message: `purpose 必须是 ${ELEVATION_PURPOSES.join(' / ')} 之一` }),
        }),
        target_scope: z.string().max(200).optional(),
        ttl_minutes: z
          .number({ invalid_type_error: 'ttl_minutes 必须是数字' })
          .int('ttl_minutes 必须是整数')
          .min(1, 'ttl_minutes 最小为 1 分钟')
          .max(30, 'ttl_minutes 最长 30 分钟')
          .optional(),
        confirm_api_key: z.string().min(1, 'confirm_api_key 必填：需再次输入当前管理员的 API Key'),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    if (!verifyConfirmApiKey(db, req.member.id, body.data.confirm_api_key)) {
      throw new HttpError(403, 'confirm_failed', '二次确认失败：confirm_api_key 与当前管理员的 API Key 不匹配');
    }
    const row = createElevation(db, {
      memberId: req.member.id,
      purpose: body.data.purpose,
      reason: body.data.reason,
      ...(body.data.target_scope !== undefined ? { targetScope: body.data.target_scope } : {}),
      ...(body.data.ttl_minutes !== undefined ? { ttlMinutes: body.data.ttl_minutes } : {}),
    });
    reply.code(201);
    const view = presentElevation(row);
    return {
      id: view['id'],
      member_id: view['member_id'],
      purpose: view['purpose'],
      target_scope: view['target_scope'],
      reason: view['reason'],
      issued_at: view['issued_at'],
      expires_at: view['expires_at'],
      ttl_minutes: body.data.ttl_minutes ?? 30,
      status: view['status'],
      remaining_minutes: view['remaining_minutes'],
      confirm_method: 'api_key',
      header: ELEVATION_HEADER,
      note: `后续敏感请求请携带 ${ELEVATION_HEADER} 请求头；默认 30 分钟，最长 30 分钟，可续期，退出或过期立即失效`,
    };
  });

  app.get('/api/admin/elevation', async (req) => {
    requireAdmin(req, '仅管理员可查看临时提权会话');
    const db = getDb();
    const q = (req.query ?? {}) as Json;
    const rawLimit = queryText(q, 'limit');
    const limit = rawLimit && Number.isFinite(Number(rawLimit)) ? Math.max(1, Math.min(200, Math.floor(Number(rawLimit)))) : 50;
    const rows = listMemberElevations(db, req.member.id, limit);
    return {
      header: ELEVATION_HEADER,
      elevations: rows.map((r) => presentElevation(r)),
    };
  });

  app.post('/api/admin/elevation/:id/renew', async (req) => {
    requireAdmin(req, '仅管理员可续期临时提权');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        confirm_api_key: z.string().min(1, 'confirm_api_key 必填'),
        ttl_minutes: z.number().int().min(1).max(30).optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    if (!verifyConfirmApiKey(db, req.member.id, body.data.confirm_api_key)) {
      throw new HttpError(403, 'confirm_failed', '二次确认失败：confirm_api_key 与当前管理员的 API Key 不匹配');
    }
    const row = renewElevationSession(db, id, req.member.id, body.data.ttl_minutes ?? 30);
    return { ok: true, elevation: presentElevation(row) };
  });

  // 立即撤销（无需会话仍有效）；返回脱敏 Markdown 摘要
  app.delete('/api/admin/elevation/:id', async (req) => {
    requireAdmin(req, '仅管理员可撤销临时提权');
    const { id } = req.params as { id: string };
    const db = getDb();
    const { elevation, summary_md } = revokeElevationSession(db, id, req.member.id);
    return {
      ok: true,
      id: elevation.id,
      status: 'revoked',
      revoked_at: elevation.revoked_at,
      summary_md,
    };
  });

  // 结束会话：自动生成脱敏 Markdown 摘要并存库
  app.post('/api/admin/elevation/:id/end', async (req) => {
    requireAdmin(req, '仅管理员可结束临时提权');
    const { id } = req.params as { id: string };
    const db = getDb();
    const { elevation, summary_md } = endElevationSession(db, id, req.member.id);
    return {
      ok: true,
      id: elevation.id,
      status: elevation.status,
      ended_at: elevation.ended_at,
      summary_md,
    };
  });

  // =========================================================================
  // 2) 审计查询与导出
  // =========================================================================

  app.get('/api/admin/audit', async (req) => {
    requireAdmin(req, '仅管理员可查看审计日志');
    const q = (req.query ?? {}) as Json;
    const from = queryText(q, 'from');
    const to = queryText(q, 'to');
    validateAuditRange(from, to);
    const rawLimit = queryText(q, 'limit');
    const rawOffset = queryText(q, 'offset');
    const limit = rawLimit && Number.isFinite(Number(rawLimit)) ? Math.max(1, Math.min(200, Math.floor(Number(rawLimit)))) : 50;
    const offset = rawOffset && Number.isFinite(Number(rawOffset)) ? Math.max(0, Math.floor(Number(rawOffset))) : 0;
    const filters: AdminAuditFilters = {
      from,
      to,
      module: queryText(q, 'module'),
      action: queryText(q, 'action'),
      limit,
      offset,
    };
    const entries = listAdminAudit(getDb(), filters).map(presentAuditRow);
    return { entries, limit, offset, count: entries.length };
  });

  // 审计导出：需要提权 purpose=audit；支持 format=md（默认，脱敏 Markdown）| json
  app.get('/api/admin/audit/export', async (req, reply) => {
    requireAdmin(req, '仅管理员可导出审计日志');
    const q = (req.query ?? {}) as Json;
    const from = queryText(q, 'from');
    const to = queryText(q, 'to');
    const module = queryText(q, 'module');
    const action = queryText(q, 'action');
    const formatRaw = (queryText(q, 'format') ?? 'md').toLowerCase();
    if (formatRaw !== 'md' && formatRaw !== 'json') {
      throw new HttpError(400, 'invalid_query', 'format 只能是 md 或 json');
    }
    validateAuditRange(from, to);
    const elevation = requireElevation(req, {
      purpose: 'audit',
      target: module ? `audit.${module}` : 'audit',
    });
    const db = getDb();
    const entries = listAdminAudit(db, { from, to, module, action, limit: 500, offset: 0 }).map(presentAuditRow);
    const exportedAt = nowIso();
    logAdminAudit(db, {
      memberId: req.member.id,
      elevationId: elevation.id,
      action: 'audit.export',
      module: 'audit',
      purpose: 'audit',
      targetScope: module ? `audit.${module}` : 'audit',
      summary: `导出脱敏审计日志 ${entries.length} 条（format=${formatRaw}${module ? `，module=${module}` : ''}）`,
      changeSummary: `from=${from ?? '不限'} to=${to ?? '不限'} action=${action ?? '不限'}`,
      result: 'ok',
      aiBasis: null,
      todo: null,
    });
    // 导出动作本身也留痕，并在本次导出结果中可见
    const exportedEntries = listAdminAudit(db, { from, to, module, action, limit: 500, offset: 0 }).map(presentAuditRow);
    if (formatRaw === 'json') {
      return {
        exported_at: exportedAt,
        format: 'json',
        redacted: true,
        filters: { from, to, module, action },
        elevation: {
          id: elevation.id,
          purpose: elevation.purpose,
          target_scope: elevation.target_scope,
          reason: elevation.reason,
        },
        operator: { id: req.member.id, name: memberName(db, req.member.id) },
        entries: exportedEntries.map((e) => ({
          id: e.id,
          created_at: e.created_at,
          member_id: e.member_id,
          elevation_id: e.elevation_id,
          action: e.action,
          module: e.module,
          purpose: e.purpose,
          target_scope: e.target_scope,
          summary: e.summary,
          change_summary: e.change_summary,
          result: e.result,
          ai_basis: e.ai_basis,
          todo: e.todo,
        })),
      };
    }
    const md = buildAuditMarkdown(exportedEntries, {
      operator: memberName(db, req.member.id),
      operatorId: req.member.id,
      elevation: {
        id: elevation.id,
        purpose: elevation.purpose,
        target_scope: elevation.target_scope,
        reason: elevation.reason,
      },
      filters: { from, to, module, action },
      exportedAt,
    });
    reply.header('Content-Type', 'text/markdown; charset=utf-8');
    return md;
  });

  // =========================================================================
  // 3) AI 诊断只读问答（需提权 purpose=diagnostics）
  // =========================================================================

  app.post('/api/admin/diagnostics/ask', async (req) => {
    requireAdmin(req, '仅管理员可使用 AI 诊断问答');
    const body = z
      .object({
        question: z.string().trim().min(1, 'question 不能为空').max(200, 'question 最长 200 字'),
        useAi: z.boolean().optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const elevation = requireElevation(req, { purpose: 'diagnostics', target: 'diagnostics' });
    const db = getDb();
    const diag = buildAdminDiagnostics(db, { nowMs: Date.now() });
    const answer = answerDiagnosticQuestion(body.data.question, diag);

    let aiUsed = false;
    let aiSummary: string | null = null;
    let aiError: string | null = null;
    if (body.data.useAi === true) {
      if (!answer.supported) {
        aiError = '问题不在支持的只读诊断范围内，未调用 AI';
      } else if (!isLlmConfigured('report')) {
        aiError = 'LLM 未配置，仅返回确定性回答';
      } else {
        try {
          const res = await withTimeout(
            chatCompletion(
              [
                {
                  role: 'system',
                  content:
                    '你是只读运维诊断助手。只能依据给定聚合证据总结 2-3 句中文结论，必须标注证据不足；不得猜测原因，不得输出密钥、成员交易/聊天/位置明细。',
                },
                {
                  role: 'user',
                  content: JSON.stringify({
                    question: body.data.question,
                    deterministic_answer: answer.answer,
                    evidence_status: answer.evidence_status,
                    evidence: answer.evidence,
                  }),
                },
              ],
              { feature: 'report', temperature: 0.1, maxTokens: 300 },
            ),
            8_000,
            'AI 诊断总结超时',
          );
          aiSummary = scrubText(res.content, 800);
          aiUsed = true;
        } catch (err) {
          aiError = `AI 总结失败，已回退确定性回答：${scrubText(err instanceof Error ? err.message : String(err), 160)}`;
        }
      }
    }

    logAdminAudit(db, {
      memberId: req.member.id,
      elevationId: elevation.id,
      action: 'diagnostics.ask',
      module: 'diagnostics',
      purpose: 'diagnostics',
      targetScope: 'diagnostics',
      summary: `只读诊断问答（${answer.topic ?? 'unsupported'}，证据${answer.evidence_status}）：${body.data.question}`,
      changeSummary: null,
      result: 'ok',
      aiBasis: `${answer.answer}${aiSummary ? ` | AI 总结: ${aiSummary}` : ''}`,
      todo: answer.evidence_status === 'ok' ? null : '证据不足：补充样本后再判断，不猜测原因',
    });

    return {
      question: answer.question,
      topic: answer.topic,
      supported: answer.supported,
      evidence_status: answer.evidence_status,
      answer: answer.answer,
      evidence: answer.evidence,
      summary: answer.summary,
      ai_used: aiUsed,
      ai_summary: aiSummary,
      ai_error: aiError,
      elevation_id: elevation.id,
      generated_at: diag.generated_at,
    };
  });

  // =========================================================================
  // 4) 家庭意见箱
  // =========================================================================

  // 成员提交（字段白名单 strict；文本统一脱敏，绝不保存 API Key/令牌）
  app.post('/api/feedback', async (req, reply) => {
    const body = z
      .object({
        category: z.enum(FEEDBACK_CATEGORIES, {
          errorMap: () => ({ message: 'category 必须是 fault / idea / good / need_convenience 之一' }),
        }),
        text: z.string().trim().min(1, 'text 不能为空').max(2000, 'text 最多 2000 字'),
        page: z.string().trim().max(120).optional(),
        action: z.string().trim().max(120).optional(),
        app_version: z.string().trim().max(40).optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    const id = randomUUID();
    const ts = nowIso();
    const text = scrubText(body.data.text, 2000);
    if (text.trim().length === 0) throw new HttpError(400, 'invalid_body', 'text 不能为空');
    const page = body.data.page ? scrubText(body.data.page, 120) : null;
    const action = body.data.action ? scrubText(body.data.action, 120) : null;
    const appVersion = body.data.app_version ? scrubText(body.data.app_version, 40) : null;
    db.prepare(
      `INSERT INTO family_feedback (id, owner_id, category, text, page, action, app_version, status, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, 'open', ?, ?, NULL)`,
    ).run(id, req.member.id, body.data.category, text, page, action, appVersion, ts, ts);
    const row = db.prepare(`SELECT * FROM family_feedback WHERE id = ?`).get(id) as FeedbackRow;
    reply.code(201);
    return { feedback: presentFeedback(row, false) };
  });

  app.get('/api/feedback', async (req) => {
    const q = (req.query ?? {}) as Json;
    const categoryRaw = queryText(q, 'category');
    const statusRaw = queryText(q, 'status');
    if (categoryRaw && !(FEEDBACK_CATEGORIES as readonly string[]).includes(categoryRaw)) {
      throw new HttpError(400, 'invalid_query', 'category 必须是 fault / idea / good / need_convenience 之一');
    }
    if (statusRaw && !(FEEDBACK_STATUSES as readonly string[]).includes(statusRaw)) {
      throw new HttpError(400, 'invalid_query', 'status 必须是 open / triaged / done / wontfix 之一');
    }
    const allFlag = ['1', 'true', 'yes'].includes((queryText(q, 'all') ?? '').toLowerCase());
    const viewAll = req.member.role === 'admin' && allFlag;
    const db = getDb();
    const where: string[] = ['f.deleted_at IS NULL'];
    const args: unknown[] = [];
    if (!viewAll) {
      where.push('f.owner_id = ?');
      args.push(req.member.id);
    }
    if (categoryRaw) {
      where.push('f.category = ?');
      args.push(categoryRaw);
    }
    if (statusRaw) {
      where.push('f.status = ?');
      args.push(statusRaw);
    }
    const rows = db
      .prepare(
        `SELECT f.*, m.name AS owner_name
           FROM family_feedback f
      LEFT JOIN members m ON m.id = f.owner_id
          WHERE ${where.join(' AND ')}
       ORDER BY f.created_at DESC, f.id DESC
          LIMIT 200`,
      )
      .all(...args) as FeedbackRow[];
    return {
      scope: viewAll ? 'all' : 'own',
      feedback: rows.map((r) => presentFeedback(r, viewAll)),
    };
  });

  // 管理员更新状态（审计留痕）；普通成员 403
  app.patch('/api/feedback/:id', async (req) => {
    requireAdmin(req, '仅管理员可修改反馈状态');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        status: z.enum(FEEDBACK_STATUSES, {
          errorMap: () => ({ message: 'status 必须是 open / triaged / done / wontfix 之一' }),
        }),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    const row = db.prepare(`SELECT * FROM family_feedback WHERE id = ? AND deleted_at IS NULL`).get(id) as FeedbackRow | undefined;
    if (!row) throw new HttpError(404, 'not_found', '反馈不存在或已删除');
    const ts = nowIso();
    db.prepare(`UPDATE family_feedback SET status = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`).run(
      body.data.status,
      ts,
      id,
    );
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'feedback.status',
      module: 'feedback',
      targetScope: `feedback:${id}`,
      summary: `反馈 ${id} 状态 ${row.status} → ${body.data.status}`,
      changeSummary: `category=${row.category}; status: ${row.status} → ${body.data.status}`,
      result: 'ok',
    });
    const updated = db.prepare(`SELECT * FROM family_feedback WHERE id = ?`).get(id) as FeedbackRow;
    return { ok: true, feedback: presentFeedback(updated, true) };
  });

  // 软删除：本人或管理员；管理员删除他人反馈时写审计
  app.delete('/api/feedback/:id', async (req) => {
    const { id } = req.params as { id: string };
    const db = getDb();
    const row = db.prepare(`SELECT * FROM family_feedback WHERE id = ? AND deleted_at IS NULL`).get(id) as FeedbackRow | undefined;
    if (!row) throw new HttpError(404, 'not_found', '反馈不存在或已删除');
    const isAdmin = req.member.role === 'admin';
    const isOwner = row.owner_id === req.member.id;
    if (!isOwner && !isAdmin) throw new HttpError(403, 'forbidden', '只能删除自己提交的反馈');
    const ts = nowIso();
    db.prepare(`UPDATE family_feedback SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`).run(ts, ts, id);
    if (isAdmin && !isOwner) {
      logAdminAudit(db, {
        memberId: req.member.id,
        action: 'feedback.delete',
        module: 'feedback',
        targetScope: `feedback:${id}`,
        summary: `管理员删除反馈 ${id}（${row.category}，状态 ${row.status}）`,
        changeSummary: `deleted_at=${ts}`,
        result: 'ok',
        todo: '保留数据可追溯；软删除不物理删除',
      });
    }
    return { ok: true, id, deleted: true };
  });

  // =========================================================================
  // 5) 每周维护报告
  // =========================================================================

  app.post('/api/admin/maintenance/weekly/run', async (req) => {
    requireAdmin(req, '仅管理员可生成每周维护报告');
    const body = z
      .object({
        week_start: z.string().trim().max(20).optional(),
        useAi: z.boolean().optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    let weekStart: string | null = null;
    if (body.data.week_start !== undefined) {
      try {
        weekStart = normalizeWeekStart(body.data.week_start);
      } catch (err) {
        throw new HttpError(400, 'invalid_body', err instanceof Error ? err.message : 'week_start 不合法');
      }
    }
    const useAi = body.data.useAi === true;
    const db = getDb();
    let elevation: ElevationRow | null = null;
    let skipAiReason: string | null = null;
    if (useAi) {
      elevation = requireElevation(req, { purpose: 'weekly', target: 'weekly' });
      if (!isFeatureEnabledForMember(db, 'weekly_ai', req.member.id)) {
        skipAiReason = '功能 weekly_ai 当前未对当前管理员开放，已跳过 AI 分析（仅输出确定性统计）';
      }
    }
    const result = await generateWeeklyReport(db, {
      weekStart,
      useAi,
      generatedBy: req.member.id,
      elevationId: elevation?.id ?? null,
      ...(skipAiReason ? { skipAiReason } : {}),
    });
    return {
      ok: true,
      paused: result.paused,
      ai_skipped_reason: result.ai_skipped_reason,
      report: result.report,
    };
  });

  app.get('/api/admin/maintenance/weekly', async (req) => {
    requireAdmin(req, '仅管理员可查看每周维护报告');
    const q = (req.query ?? {}) as Json;
    const rawLimit = queryText(q, 'limit');
    const limit = rawLimit && Number.isFinite(Number(rawLimit)) ? Math.max(1, Math.min(50, Math.floor(Number(rawLimit)))) : 10;
    let weekStart: string | null = null;
    const rawWeek = queryText(q, 'week_start');
    if (rawWeek) {
      try {
        weekStart = normalizeWeekStart(rawWeek);
      } catch (err) {
        throw new HttpError(400, 'invalid_query', err instanceof Error ? err.message : 'week_start 不合法');
      }
    }
    const db = getDb();
    return {
      settings: getMaintenanceSettings(db),
      reports: listMaintenanceReports(db, { limit, weekStart }).map(presentMaintenanceReport),
    };
  });

  app.get('/api/admin/maintenance/weekly/settings', async (req) => {
    requireAdmin(req, '仅管理员可查看每周维护设置');
    return { settings: getMaintenanceSettings(getDb()) };
  });

  app.patch('/api/admin/maintenance/weekly/settings', async (req) => {
    requireAdmin(req, '仅管理员可修改每周维护设置');
    const body = z.object({ paused: z.boolean() }).strict().safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    const before = getMaintenanceSettings(db);
    const settings = setMaintenancePaused(db, body.data.paused, req.member.id);
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'weekly.settings',
      module: 'weekly',
      targetScope: 'weekly:settings',
      summary: `每周维护 AI 分析：${body.data.paused ? '暂停' : '恢复'}`,
      changeSummary: `paused: ${before.paused} → ${settings.paused}`,
      result: 'ok',
      todo: body.data.paused ? '暂停期间仅生成确定性统计；确认后恢复 AI 分析' : null,
    });
    return { ok: true, settings };
  });

  // 人工审阅：仅 draft/reviewed 互转 + 备注；不自动改变排期
  app.post('/api/admin/maintenance/weekly/:id/review', async (req) => {
    requireAdmin(req, '仅管理员可审阅每周维护报告');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        status: z.enum(['draft', 'reviewed']).optional(),
        notes: z.string().max(1000).nullable().optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    const before = getMaintenanceReport(db, id);
    if (!before) throw new HttpError(404, 'not_found', '周报不存在');
    let updated: ReturnType<typeof reviewMaintenanceReport>;
    try {
      updated = reviewMaintenanceReport(db, id, {
        ...(body.data.status !== undefined ? { status: body.data.status } : {}),
        ...(body.data.notes !== undefined ? { notes: body.data.notes } : {}),
      });
    } catch (err) {
      throw new HttpError(400, 'invalid_body', err instanceof Error ? err.message : '审阅参数无效');
    }
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'weekly.review',
      module: 'weekly',
      targetScope: `weekly:${before.week_start}`,
      summary: `人工审阅周报 ${id}：${before.status} → ${updated.status}${body.data.notes !== undefined ? '（更新备注）' : ''}`,
      changeSummary: `status: ${before.status} → ${updated.status}; report=${id}`,
      result: 'ok',
      todo: '审阅仅记录人工结论，不自动修改排期或配置',
    });
    return { ok: true, report: presentMaintenanceReport(updated) };
  });

  app.get('/api/admin/maintenance/weekly/:id/export', async (req, reply) => {
    requireAdmin(req, '仅管理员可导出每周维护报告');
    const { id } = req.params as { id: string };
    const q = (req.query ?? {}) as Json;
    const formatRaw = (queryText(q, 'format') ?? 'md').toLowerCase();
    if (formatRaw !== 'md' && formatRaw !== 'json') {
      throw new HttpError(400, 'invalid_query', 'format 只能是 md 或 json');
    }
    const db = getDb();
    const row = getMaintenanceReport(db, id);
    if (!row) throw new HttpError(404, 'not_found', '周报不存在');
    const view = presentMaintenanceReport(row);
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'weekly.export',
      module: 'weekly',
      targetScope: `weekly:${row.week_start}`,
      summary: `导出周报 ${id}（${row.week_start}，format=${formatRaw}）`,
      changeSummary: null,
      result: 'ok',
      todo: null,
    });
    if (formatRaw === 'json') return { report: view, exported_at: nowIso() };
    const md = renderWeeklyReportMarkdown(view);
    reply.header('Content-Type', 'text/markdown; charset=utf-8');
    return md;
  });

  // =========================================================================
  // 6) 功能实验范围
  // =========================================================================

  app.get('/api/features/experiments', async (req) => {
    const db = getDb();
    const isAdmin = req.member.role === 'admin';
    return {
      member_id: req.member.id,
      role: req.member.role,
      features: [...FEATURE_EXPERIMENT_IDS],
      effective: effectiveFeatureMap(db, req.member.id),
      ...(isAdmin ? { config: listExperimentConfigs(db) } : {}),
      note:
        '存量功能（sources.fetch / ai.web / search.external / briefing.external / offsite / weekly_ai）未配置默认开启；本轮新增写入口（purchase_flow.write / receipt.write / import.commit / payment_events.write / ai.write）未配置默认关闭，须显式按 self / selected / family 开启。停用仅暂停新的写入/外部调用与定时任务，保留已有数据、只读历史与撤销、解除误关联等纠错，重开可恢复',
    };
  });

  app.put('/api/admin/features/:id/experiment', async (req) => {
    requireAdmin(req, '仅管理员可调整功能实验范围');
    const { id } = req.params as { id: string };
    if (!isKnownFeatureExperimentId(id)) {
      throw new HttpError(400, 'invalid_body', `未知功能 ID：须为 ${FEATURE_EXPERIMENT_IDS.join(' / ')} 之一`);
    }
    const body = z
      .object({
        scope: z.enum(EXPERIMENT_SCOPES, {
          errorMap: () => ({ message: `scope 必须是 ${EXPERIMENT_SCOPES.join(' / ')} 之一` }),
        }),
        member_ids: z.array(z.string().trim().min(1).max(80)).max(100).optional(),
      })
      .strict()
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', firstIssue(body.error));
    const db = getDb();
    const before = getFeatureExperimentRow(db, id);
    const saved = setFeatureExperiment(
      db,
      id,
      { scope: body.data.scope, ...(body.data.member_ids !== undefined ? { memberIds: body.data.member_ids } : {}) },
      req.member.id,
    );
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'feature.experiment',
      module: 'features',
      targetScope: `feature:${id}`,
      summary: `功能 ${id} 实验范围：${before?.scope ?? (isDefaultEnabledFeatureExperiment(id) ? 'default(开启)' : 'default(关闭)')} → ${saved.scope}`,
      changeSummary: `scope=${saved.scope}; member_ids=${saved.member_ids_json}`,
      result: 'ok',
      todo:
        saved.scope === 'off'
          ? '已暂停新的写入/外部调用与定时任务；保留数据、只读历史与撤销、解除误关联等纠错，重开可恢复'
          : null,
    });
    return { ok: true, experiment: presentExperiment(saved) };
  });
}
