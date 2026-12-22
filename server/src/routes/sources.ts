/**
 * §10.2 S3/S4 来源注册表与垂类来源 API。
 *
 * - 成员只读：GET /api/sources（已启用且未过期来源 + 垂类元数据 + 集成配置状态）、GET /api/sources/vertical
 * - 管理员（/api/admin/sources*，由 app.ts 统一 RBAC 守卫拦截非管理员 → 403）：
 *   CRUD、导入（OPML/JSON，可 dry_run 预览）、试抓 /test、启用/停用、集成状态、垂类安全试抓
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  SOURCE_KINDS,
  createSource,
  deleteSource,
  fetchSource,
  getIntegrationStatus,
  getSourceRow,
  importSources,
  listEnabledSourcesForMembers,
  listSources,
  testSource,
  toPublicSource,
  updateSource,
} from '../lib/source-registry.js';
import { fetchVerticalSource, getVerticalSource, listVerticalSources } from '../lib/vertical-sources.js';
import { logAdminAudit } from '../lib/audit.js';
import * as features from '../lib/feature-experiments.js';

/**
 * §10.6 功能实验 sources.fetch：停用/未对当前管理员开放时暂停新的外部抓取，
 * 返回 skipped 提示；已有来源配置、缓存与导出全部保留，重开后恢复原行为。
 */
function sourcesFetchBlocked(reqMemberId: string): { blocked: boolean; reason?: string } {
  if (features.isFeatureEnabledForMember(getDb(), 'sources.fetch', reqMemberId)) return { blocked: false };
  return { blocked: true, reason: features.featureDisabledMessage('sources.fetch') };
}

const configSchema = z.record(z.unknown());

const sourceBodySchema = z
  .object({
    kind: z.enum(SOURCE_KINDS).optional(),
    name: z.string().trim().min(1).max(100).optional(),
    url: z.string().trim().max(2000).nullish(),
    category: z.string().trim().max(40).nullish(),
    enabled: z.boolean().optional(),
    priority: z.number().int().min(-1000).max(1000).optional(),
    refresh_interval_min: z.number().int().min(1).max(10080).optional(),
    cache_ttl_min: z.number().int().min(1).max(10080).optional(),
    requires_auth: z.boolean().optional(),
    cost_note: z.string().trim().max(200).nullish(),
    expire_at: z
      .string()
      .regex(/^\d{4}-\d{2}-\d{2}$/)
      .nullish(),
    config: configSchema.nullish(),
  })
  .strict();

const createBodySchema = sourceBodySchema.extend({
  kind: z.enum(SOURCE_KINDS),
  name: z.string().trim().min(1).max(100),
});

const importBodySchema = z
  .object({
    opml: z.string().max(500_000).optional(),
    sources: z
      .array(
        z
          .object({
            name: z.string().trim().max(100).optional(),
            url: z.string().trim().min(1).max(2000),
            category: z.string().trim().max(40).nullish(),
            config: configSchema.nullish(),
          })
          .strict(),
      )
      .max(500)
      .optional(),
    dry_run: z.boolean().optional(),
    default_kind: z.enum(SOURCE_KINDS).optional(),
    category: z.string().trim().max(40).optional(),
  })
  .strict();

const idParams = z.object({ id: z.string().min(1).max(80) });

function invalid(error: z.ZodError): HttpError {
  const msg = error.issues
    .slice(0, 3)
    .map((i) => `${i.path.join('.') || '(root)'}: ${i.message}`)
    .join('; ');
  return new HttpError(400, 'invalid_body', msg.slice(0, 300));
}

export function registerSourceRoutes(app: FastifyInstance): void {
  // 成员：已启用来源 + 垂类元数据 + 集成配置状态（不含任何密钥）
  app.get('/api/sources', async (req) => {
    const db = getDb();
    return {
      sources: listEnabledSourcesForMembers(db),
      vertical: listVerticalSources(),
      integrations: getIntegrationStatus().map((s) => ({ provider: s.provider, configured: s.configured, enabled: s.enabled, note: s.note })),
    };
  });

  app.get('/api/sources/vertical', async () => ({ sources: listVerticalSources() }));

  app.get('/api/sources/vertical/:id', async (req) => {
    const p = z.object({ id: z.string().min(1).max(40) }).safeParse(req.params ?? {});
    if (!p.success) throw new HttpError(400, 'invalid_id', '垂类来源 ID 无效');
    const meta = getVerticalSource(p.data.id);
    if (!meta) throw new HttpError(404, 'source_not_found', '未知的垂类来源');
    return { source: meta };
  });

  // ---------------- 管理员 ----------------
  app.get('/api/admin/sources', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const kind = typeof q['kind'] === 'string' && (SOURCE_KINDS as readonly string[]).includes(q['kind']) ? q['kind'] : undefined;
    const includeDisabled = q['include_disabled'] !== '0';
    const includeDeleted = q['include_deleted'] === '1';
    return {
      sources: listSources(getDb(), { includeDisabled, includeDeleted, ...(kind ? { kind } : {}) }),
      integrations: getIntegrationStatus(),
    };
  });

  app.get('/api/admin/sources/integrations', async () => ({ integrations: getIntegrationStatus() }));

  app.post('/api/admin/sources', async (req, reply) => {
    const parsed = createBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalid(parsed.error);
    const created = createSource(getDb(), parsed.data, { createdBy: req.member.id });
    if (created.duplicate) {
      return reply.code(409).send({ error: 'duplicate_source', message: '相同 URL 的来源已存在', existing_id: created.existing_id, source: created.source });
    }
    const createdSource = created.source as { id?: string; name?: string; kind?: string; enabled?: unknown };
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.create',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${String(createdSource.id ?? '')}`,
      summary: `新增来源「${String(createdSource.name ?? '').slice(0, 60)}」`,
      changeSummary: `kind=${String(createdSource.kind ?? '')}; enabled=${String(createdSource.enabled ?? '')}`,
      result: 'ok',
    });
    return reply.code(201).send({ source: created.source });
  });

  app.post('/api/admin/sources/import', async (req) => {
    const parsed = importBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalid(parsed.error);
    if (!parsed.data.opml && !(parsed.data.sources && parsed.data.sources.length > 0)) {
      throw new HttpError(400, 'invalid_body', '请提供 opml 文本或 sources 数组');
    }
    const imported = importSources(getDb(), {
      ...(parsed.data.opml ? { opml: parsed.data.opml } : {}),
      ...(parsed.data.sources
        ? {
            sources: parsed.data.sources.map((s) => ({
              name: s.name ?? s.url,
              url: s.url,
              category: s.category ?? parsed.data.category ?? null,
              ...(s.config ? { config: s.config } : {}),
            })),
          }
        : {}),
      ...(parsed.data.default_kind ? { defaultKind: parsed.data.default_kind } : {}),
      ...(parsed.data.category ? { defaultCategory: parsed.data.category } : {}),
      dryRun: parsed.data.dry_run === true,
    }, { createdBy: req.member.id });
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: parsed.data.dry_run === true ? 'source.import_preview' : 'source.import',
      module: 'sources',
      purpose: 'sources',
      targetScope: 'sources:import',
      summary: `${parsed.data.dry_run === true ? '预览导入' : '导入'}来源（OPML/JSON）`,
      changeSummary: `dry_run=${parsed.data.dry_run === true}`,
      result: 'ok',
    });
    return imported;
  });

  app.put('/api/admin/sources/:id', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const parsed = sourceBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalid(parsed.error);
    const source = updateSource(getDb(), idp.data.id, parsed.data);
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.update',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `更新来源配置 ${idp.data.id}`,
      changeSummary: `fields=${Object.keys(parsed.data).join(',')}`,
      result: 'ok',
    });
    return { source };
  });

  app.delete('/api/admin/sources/:id', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const ok = deleteSource(getDb(), idp.data.id);
    if (!ok) throw new HttpError(404, 'source_not_found', '来源不存在或已删除');
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.delete',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `删除来源 ${idp.data.id}`,
      changeSummary: 'deleted=true',
      result: 'ok',
    });
    return { ok: true, id: idp.data.id };
  });

  app.post('/api/admin/sources/:id/enable', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const source = updateSource(getDb(), idp.data.id, { enabled: true });
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.enable',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `启用来源 ${idp.data.id}`,
      result: 'ok',
    });
    return { source };
  });

  app.post('/api/admin/sources/:id/disable', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const source = updateSource(getDb(), idp.data.id, { enabled: false });
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.disable',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `停用来源 ${idp.data.id}`,
      result: 'ok',
    });
    return { source };
  });

  // 试抓（不要求来源启用；失败返回 200 + ok:false，记录 last_status/last_error 与缓存）
  app.post('/api/admin/sources/:id/test', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const db = getDb();
    const row = getSourceRow(db, idp.data.id);
    if (!row) throw new HttpError(404, 'source_not_found', '来源不存在或已删除');
    const gate = sourcesFetchBlocked(req.member.id);
    if (gate.blocked) {
      logAdminAudit(db, {
        memberId: req.member.id,
        action: 'source.test',
        module: 'sources',
        purpose: 'sources',
        targetScope: `source:${idp.data.id}`,
        summary: `试抓来源 ${idp.data.id} 已跳过：功能开关 sources.fetch 未开放`,
        result: 'skipped',
        todo: gate.reason ?? null,
      });
      return {
        skipped: true,
        ok: false,
        reason: 'feature_disabled',
        feature_id: 'sources.fetch',
        message: gate.reason,
        items: [],
        sample: [],
        source: toPublicSource(row),
      };
    }
    const body = (req.body ?? {}) as Record<string, unknown>;
    const timeoutMs = typeof body['timeout_ms'] === 'number' && Number.isFinite(body['timeout_ms']) ? Math.max(500, Math.min(30_000, body['timeout_ms'])) : undefined;
    const result = await testSource(db, row, timeoutMs ? { timeoutMs } : {});
    const refreshed = getSourceRow(db, row.id);
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'source.test',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `试抓来源 ${idp.data.id}：${result.ok ? '成功' : '失败'}`,
      changeSummary: `ok=${result.ok}; items=${result.items.length}`,
      result: result.ok ? 'ok' : 'error',
    });
    return {
      ...result,
      sample: result.items.slice(0, 3),
      source: refreshed ? toPublicSource(refreshed) : null,
    };
  });

  // 刷新（仅启用且未过期的来源；等同抓取并更新缓存）
  app.post('/api/admin/sources/:id/refresh', async (req) => {
    const idp = idParams.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '来源 ID 无效');
    const db = getDb();
    const row = getSourceRow(db, idp.data.id);
    if (!row) throw new HttpError(404, 'source_not_found', '来源不存在或已删除');
    const gate = sourcesFetchBlocked(req.member.id);
    if (gate.blocked) {
      logAdminAudit(db, {
        memberId: req.member.id,
        action: 'source.refresh',
        module: 'sources',
        purpose: 'sources',
        targetScope: `source:${idp.data.id}`,
        summary: `刷新来源 ${idp.data.id} 已跳过：功能开关 sources.fetch 未开放`,
        result: 'skipped',
        todo: gate.reason ?? null,
      });
      return {
        skipped: true,
        ok: false,
        reason: 'feature_disabled',
        feature_id: 'sources.fetch',
        message: gate.reason,
        items: [],
        source: toPublicSource(row),
      };
    }
    const result = await fetchSource(db, row);
    const refreshed = getSourceRow(db, row.id);
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'source.refresh',
      module: 'sources',
      purpose: 'sources',
      targetScope: `source:${idp.data.id}`,
      summary: `刷新来源 ${idp.data.id}：${result.ok ? '成功' : '失败'}`,
      changeSummary: `ok=${result.ok}; items=${result.items.length}`,
      result: result.ok ? 'ok' : 'error',
    });
    return { ...result, source: refreshed ? toPublicSource(refreshed) : null };
  });

  // 垂类安全试抓（未配置/未授权返回 manual_only / unverified，不发请求）
  app.post('/api/admin/sources/vertical/:id/test', async (req) => {
    const p = z.object({ id: z.string().min(1).max(40) }).safeParse(req.params ?? {});
    if (!p.success) throw new HttpError(400, 'invalid_id', '垂类来源 ID 无效');
    if (!getVerticalSource(p.data.id)) throw new HttpError(404, 'source_not_found', '未知的垂类来源');
    const gate = sourcesFetchBlocked(req.member.id);
    if (gate.blocked) {
      logAdminAudit(getDb(), {
        memberId: req.member.id,
        action: 'source.vertical_test',
        module: 'sources',
        purpose: 'sources',
        targetScope: `vertical:${p.data.id}`,
        summary: `垂类来源试抓 ${p.data.id} 已跳过：功能开关 sources.fetch 未开放`,
        result: 'skipped',
        todo: gate.reason ?? null,
      });
      return {
        skipped: true,
        reason: 'feature_disabled',
        feature_id: 'sources.fetch',
        message: gate.reason,
        source_id: p.data.id,
      };
    }
    const verticalResult = await fetchVerticalSource(p.data.id);
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'source.vertical_test',
      module: 'sources',
      purpose: 'sources',
      targetScope: `vertical:${p.data.id}`,
      summary: `垂类来源安全试抓 ${p.data.id}`,
      result: 'ok',
    });
    return verticalResult;
  });
}
