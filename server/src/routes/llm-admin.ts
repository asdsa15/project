/**
 * 模型抽象层管理 API（v1.6，仅 admin）：
 * - GET  /api/admin/llm/overview          脱敏 profile / 能力矩阵 / 探活结果 / 路由 / 灰度 / 影子 / 降级链
 * - POST /api/admin/llm/probe             探测某个（或全部）profile 的连通性与可选能力（不泄露 key）
 * - PUT  /api/admin/llm/routes            运行时更新路由 / 降级顺序 / 每 feature 降级 / 禁用 profile（热更，落库）
 * - PUT  /api/admin/llm/gray              运行时更新灰度 / 影子配置（热更，落库）
 * - PUT  /api/admin/llm/runtime           合并式更新上述全部运行时字段
 * - POST /api/admin/llm/gray/promote      灰度升到 100% / 下线灰度（percent=null）
 * - POST /api/admin/llm/rollback          单 feature 或全量回滚到 main / 指定 profile（同时清灰度、影子）
 * - GET  /api/admin/llm/audit             调用审计（prompt_version / profile_id / 降级尝试 / 影子记录）
 *
 * 所有更新无需重启：改内存 state 后下一次调用立即生效；持久化失败不会阻止生效，overview 的 persistence 字段会显示 last_save_ok。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { requireAdmin } from '../auth/index.js';
import {
  LlmConfigError,
  getLlmLayer,
  getLlmOverview,
  listLlmAudit,
  probeLlmProfile,
  promoteGray,
  rollbackLlmRuntime,
  updateLlmRuntime,
} from '../lib/llm.js';
import type { LlmRuntimePatch } from '../lib/llm.js';

function assertAdmin(req: FastifyRequest): void {
  requireAdmin(req, '仅管理员可管理大模型路由');
}

const profileIdSchema = z.string().trim().min(1).max(64);
const featureSchema = z.string().trim().min(1).max(64);

const runtimePatchSchema = z.object({
  routes: z.record(z.string(), z.string().nullable()).optional(),
  gray: z
    .record(
      z.string(),
      z
        .object({
          profile: profileIdSchema,
          percent: z.number().finite().min(0).max(100),
        })
        .nullable(),
    )
    .optional(),
  shadow: z.record(z.string(), z.string().nullable()).optional(),
  fallback_order: z.array(profileIdSchema).max(32).optional(),
  fallbacks: z.record(z.string(), z.array(profileIdSchema).max(16).nullable()).optional(),
  disabled_profiles: z.array(profileIdSchema).max(64).optional(),
});

type RuntimePatchBody = z.infer<typeof runtimePatchSchema>;

function toRuntimePatch(data: RuntimePatchBody): LlmRuntimePatch {
  const patch: LlmRuntimePatch = {};
  if (data.routes !== undefined) patch.routes = data.routes;
  if (data.gray !== undefined) {
    const gray: NonNullable<LlmRuntimePatch['gray']> = {};
    for (const [feature, cfg] of Object.entries(data.gray)) {
      gray[feature] = cfg === null ? null : { profile: cfg.profile, percent: cfg.percent };
    }
    patch.gray = gray;
  }
  if (data.shadow !== undefined) patch.shadow = data.shadow;
  if (data.fallback_order !== undefined) patch.fallbackOrder = data.fallback_order;
  if (data.fallbacks !== undefined) patch.fallbacks = data.fallbacks;
  if (data.disabled_profiles !== undefined) patch.disabledProfiles = data.disabled_profiles;
  return patch;
}

function applyPatch(body: unknown, only?: 'routes' | 'gray'): Record<string, unknown> {
  const parsed = runtimePatchSchema.safeParse(body ?? {});
  if (!parsed.success) throw new HttpError(400, 'invalid_body', parsed.error.message);
  const data = parsed.data;
  if (only === 'routes' && (data.gray !== undefined || data.shadow !== undefined)) {
    throw new HttpError(400, 'invalid_body', '灰度/影子配置请使用 PUT /api/admin/llm/gray');
  }
  if (only === 'gray' && (data.routes !== undefined || data.fallback_order !== undefined || data.fallbacks !== undefined || data.disabled_profiles !== undefined)) {
    throw new HttpError(400, 'invalid_body', '路由/降级/禁用配置请使用 PUT /api/admin/llm/routes');
  }
  if (only === 'gray' && data.gray === undefined && data.shadow === undefined) {
    throw new HttpError(400, 'invalid_body', '至少提供 gray 或 shadow');
  }
  const patch = toRuntimePatch(data);
  if (only === 'routes' && Object.keys(patch).length === 0) {
    throw new HttpError(400, 'invalid_body', '至少提供 routes / fallback_order / fallbacks / disabled_profiles 之一');
  }
  try {
    updateLlmRuntime(patch);
  } catch (err) {
    if (err instanceof LlmConfigError) throw new HttpError(err.statusCode, err.code, err.message);
    throw err;
  }
  return { ok: true, overview: getLlmOverview() };
}

const probeBodySchema = z.object({
  profile_id: profileIdSchema.optional(),
  capabilities: z.boolean().optional(),
  timeout_ms: z.number().int().min(500).max(30000).optional(),
});

const promoteBodySchema = z.object({
  feature: featureSchema,
  percent: z.number().finite().min(0).max(100).nullable(),
});

const rollbackBodySchema = z.object({
  feature: featureSchema.optional(),
  to_profile: profileIdSchema.optional(),
});

const auditQuerySchema = z.object({
  limit: z.coerce.number().int().min(1).max(500).optional(),
  feature: featureSchema.optional(),
});

export function registerLlmAdminRoutes(app: FastifyInstance): void {
  app.get('/api/admin/llm/overview', async (req) => {
    assertAdmin(req);
    return getLlmOverview();
  });

  app.post('/api/admin/llm/probe', async (req) => {
    assertAdmin(req);
    const parsed = probeBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', parsed.error.message);
    const data = parsed.data;
    const layer = getLlmLayer();
    const options: { capabilities: boolean; timeoutMs?: number } = { capabilities: data.capabilities === true };
    if (data.timeout_ms !== undefined) options.timeoutMs = data.timeout_ms;

    const ids = data.profile_id ? [data.profile_id] : [...layer.profiles.keys()];
    const results: Array<Awaited<ReturnType<typeof probeLlmProfile>>> = [];
    for (const id of ids) {
      try {
        results.push(await probeLlmProfile(id, options));
      } catch (err) {
        if (err instanceof LlmConfigError) throw new HttpError(err.statusCode, err.code, err.message);
        throw err;
      }
    }
    return { results, overview: getLlmOverview() };
  });

  app.put('/api/admin/llm/routes', async (req) => {
    assertAdmin(req);
    return applyPatch(req.body, 'routes');
  });

  app.put('/api/admin/llm/gray', async (req) => {
    assertAdmin(req);
    return applyPatch(req.body, 'gray');
  });

  app.put('/api/admin/llm/runtime', async (req) => {
    assertAdmin(req);
    return applyPatch(req.body);
  });

  app.post('/api/admin/llm/gray/promote', async (req) => {
    assertAdmin(req);
    const parsed = promoteBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', parsed.error.message);
    try {
      promoteGray(parsed.data.feature, parsed.data.percent);
    } catch (err) {
      if (err instanceof LlmConfigError) throw new HttpError(err.statusCode, err.code, err.message);
      throw err;
    }
    return { ok: true, overview: getLlmOverview() };
  });

  app.post('/api/admin/llm/rollback', async (req) => {
    assertAdmin(req);
    const parsed = rollbackBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', parsed.error.message);
    const data = parsed.data;
    const options: { feature?: string; toProfile?: string } = {};
    if (data.feature !== undefined) options.feature = data.feature;
    options.toProfile = data.to_profile ?? 'main';
    try {
      rollbackLlmRuntime(options);
    } catch (err) {
      if (err instanceof LlmConfigError) throw new HttpError(err.statusCode, err.code, err.message);
      throw err;
    }
    return {
      ok: true,
      rolled_back: { feature: data.feature ?? null, to_profile: options.toProfile },
      overview: getLlmOverview(),
    };
  });

  app.get('/api/admin/llm/audit', async (req) => {
    assertAdmin(req);
    const parsed = auditQuerySchema.safeParse(req.query ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', parsed.error.message);
    const limit = parsed.data.limit ?? 50;
    const records = listLlmAudit(limit, parsed.data.feature);
    return { count: records.length, limit, records };
  });
}
