/**
 * LifeOS AI 优化规格统一路由（§7 收件箱、§9 报告与数据质量、§10 规划与厨房、§11 应用内建议）
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { isAiFeatureEnabled } from '../lib/ai-boundary.js';
import { commitInboxItems, ingestInboxInput, undoInboxItem } from '../lib/ai-inbox.js';
import {
  actOnSuggestion,
  getSuggestionDetail,
  getSuggestionMetrics,
  listActiveSuggestions,
} from '../lib/ai-suggestions.js';
import { buildFamilyWeeklyReport, buildMonthlyReport, scanDataQualityAnomalies } from '../lib/ai-reports.js';
import { buildCrossModulePlan, buildKitchenPlan } from '../lib/ai-planner.js';

export async function registerAiWorkspaceRoutes(app: FastifyInstance): Promise<void> {
  /* ---------------- §7 统一录入收件箱 ---------------- */
  app.post('/api/ai/inbox/ingest', async (req) => {
    const body = z
      .object({
        text: z.string().max(10_000).default(''),
        category_hint: z.string().max(30).optional(),
        source_channel: z.enum(['text', 'sms', 'image_ocr', 'forward', 'offline_voice']).optional(),
        structured_receipt: z
          .object({
            merchant: z.string().max(60).optional(),
            occurred_at: z.string().max(20).optional(),
            subtotal_cents: z.number().int().nonnegative(),
            discount_cents: z.number().int().nonnegative().optional(),
            surcharge_cents: z.number().int().nonnegative().optional(),
            paid_amount_cents: z.number().int().positive(),
            items: z.array(
              z.object({
                name: z.string().min(1).max(100),
                qty: z.string().max(30).optional(),
                unit: z.string().max(20).optional(),
                is_food: z.boolean().optional(),
                category: z.string().max(20).optional(),
              }),
            ),
          })
          .optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', '收件箱入参格式无效');
    return ingestInboxInput(getDb(), req.member.id, {
      text: body.data.text,
      categoryHint: body.data.category_hint,
      sourceChannel: body.data.source_channel,
      structuredReceipt: body.data.structured_receipt,
    });
  });

  app.post('/api/ai/inbox/:batchId/commit', async (req) => {
    const params = z.object({ batchId: z.string().min(1).max(128) }).safeParse(req.params ?? {});
    const body = z
      .object({
        sub_item_ids: z.array(z.string().min(1).max(64)).min(1).max(50),
        edits: z.record(z.string(), z.record(z.string(), z.unknown())).optional(),
      })
      .safeParse(req.body ?? {});
    if (!params.success || !body.success) throw new HttpError(400, 'invalid_body', '提交参数无效');
    return commitInboxItems(getDb(), req.member, params.data.batchId, body.data.sub_item_ids, body.data.edits);
  });

  app.post('/api/ai/inbox/:batchId/items/:subItemId/undo', async (req) => {
    const params = z
      .object({ batchId: z.string().min(1).max(128), subItemId: z.string().min(1).max(64) })
      .safeParse(req.params ?? {});
    if (!params.success) throw new HttpError(400, 'invalid_params', '撤销参数无效');
    const res = undoInboxItem(getDb(), req.member.id, params.data.batchId, params.data.subItemId);
    if (res.conflict) throw new HttpError(409, 'version_conflict', res.reason ?? '记录已被修改，无法撤销');
    if (!res.undone) throw new HttpError(404, res.reason ?? 'undo_failed', '无法撤销该条目');
    return res;
  });

  /* ---------------- §11 应用内建议 ---------------- */
  app.get('/api/ai/suggestions', async (req) => {
    if (!isAiFeatureEnabled('suggestions')) return { items: [], suppressedByQuietHours: false };
    const q = z
      .object({
        surface: z.enum(['home', 'inbox']).default('inbox'),
        daily_limit: z.coerce.number().int().min(1).max(20).default(5),
      })
      .safeParse(req.query ?? {});
    const opts = q.success ? q.data : { surface: 'inbox' as const, daily_limit: 5 };
    return listActiveSuggestions(getDb(), req.member.id, { surface: opts.surface, dailyLimit: opts.daily_limit });
  });

  app.get('/api/ai/suggestions/metrics', async (req) => {
    return { metrics: getSuggestionMetrics(getDb(), req.member.id) };
  });

  app.get('/api/ai/suggestions/:id', async (req) => {
    const params = z.object({ id: z.string().min(1).max(128) }).safeParse(req.params ?? {});
    if (!params.success) throw new HttpError(400, 'invalid_params', '建议 ID 无效');
    const res = getSuggestionDetail(getDb(), req.member.id, params.data.id);
    if (!res.allowed) throw new HttpError(403, res.reason ?? 'permission_revoked', '该建议关联数据已失效或撤回权限');
    return res;
  });

  app.post('/api/ai/suggestions/:id/action', async (req) => {
    const params = z.object({ id: z.string().min(1).max(128) }).safeParse(req.params ?? {});
    const body = z
      .object({
        action: z.enum(['done', 'snooze', 'dismiss']),
        snooze_hours: z.coerce.number().int().min(1).max(72).optional(),
      })
      .safeParse(req.body ?? {});
    if (!params.success || !body.success) throw new HttpError(400, 'invalid_body', '反馈参数无效');
    const res = actOnSuggestion(getDb(), req.member.id, params.data.id, body.data.action, {
      snoozeHours: body.data.snooze_hours,
    });
    if (!res.ok) throw new HttpError(404, 'not_found', '建议不存在');
    return res;
  });

  /* ---------------- §9 确定性报告与数据质量 ---------------- */
  app.get('/api/ai/reports/monthly', async (req) => {
    if (!isAiFeatureEnabled('reports')) throw new HttpError(503, 'feature_disabled', '报告功能已关闭');
    const q = z.object({ month: z.string().regex(/^\d{4}-\d{2}$/) }).safeParse(req.query ?? {});
    if (!q.success) throw new HttpError(400, 'invalid_query', '请提供 month=YYYY-MM');
    return buildMonthlyReport(getDb(), req.member.id, q.data.month);
  });

  app.post('/api/ai/reports/family-weekly', async (req) => {
    if (!isAiFeatureEnabled('reports')) throw new HttpError(503, 'feature_disabled', '报告功能已关闭');
    const body = z
      .object({
        participant_ids: z.array(z.string().min(1).max(128)).max(20),
        week_start: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
        week_end: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', '周报参数无效');
    return buildFamilyWeeklyReport(getDb(), body.data.participant_ids, body.data.week_start, body.data.week_end);
  });

  app.post('/api/ai/data-quality/scan', async (req) => {
    const body = z.object({ emit_suggestions: z.boolean().default(true) }).safeParse(req.body ?? {});
    const anomalies = scanDataQualityAnomalies(getDb(), req.member.id, {
      emitSuggestions: body.success ? body.data.emit_suggestions : true,
    });
    return { anomalies };
  });

  /* ---------------- §10 跨模块计划与厨房 ---------------- */
  app.post('/api/ai/planner/cross-module', async (req) => {
    if (!isAiFeatureEnabled('planner')) throw new HttpError(503, 'feature_disabled', '规划功能已关闭');
    const body = z
      .object({
        scenario: z.enum(['trip', 'moving', 'enrollment']),
        title: z.string().trim().min(1).max(80),
        target_date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', '计划参数无效');
    return buildCrossModulePlan(getDb(), req.member.id, {
      scenario: body.data.scenario,
      title: body.data.title,
      targetDate: body.data.target_date,
    });
  });

  app.post('/api/ai/planner/kitchen', async (req) => {
    if (!isAiFeatureEnabled('planner')) throw new HttpError(503, 'feature_disabled', '厨房规划功能已关闭');
    const body = z
      .object({
        required_ingredients: z.array(
          z.object({
            name: z.string().trim().min(1).max(60),
            qty: z.number().positive(),
            unit: z.string().trim().min(1).max(16),
          }),
        ),
        shared_ordinary_tastes: z.array(z.string().max(40)).max(20).optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', '厨房规划参数无效');
    return buildKitchenPlan(getDb(), {
      requiredIngredients: body.data.required_ingredients,
      sharedOrdinaryTastes: body.data.shared_ordinary_tastes,
    });
  });
}
