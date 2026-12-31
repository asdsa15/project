import Fastify, { type FastifyInstance } from 'fastify';
import cors from '@fastify/cors';
import sensible from '@fastify/sensible';
import { existsSync, mkdirSync, readdirSync, readFileSync, statfsSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { env } from './config.js';
import { authenticate, bootstrapAdmin, generateApiKey, hashKey, requireAdmin } from './auth/index.js';
import { getDb, getServerGeneration, getServerInstanceId, nowIso } from './db/index.js';
import { registerBriefingRoutes } from './routes/briefings.js';
import { registerSyncPullRoutes } from './routes/sync-pull.js';
import { getMemberPermVersions } from './lib/perm-versions.js';
import { listFamilyMembers } from './lib/family-members.js';
import { getUploadsDir, registerMediaRoutes } from './routes/media.js';
import { registerResourceRoutes } from './routes/resources.js';
import { registerV17Routes } from './modules/v17/index.js';
import { registerV20Routes } from './modules/v20/index.js';
import { registerActions } from './routes/actions.js';
import { registerAiRoutes } from './routes/ai.js';
import { registerAiWorkspaceRoutes } from './routes/ai-workspace.js';
import { registerAiSettings } from './routes/ai-settings.js';
import { registerPersonaRoutes } from './routes/persona.js';
import { registerSensitiveDocRoutes } from './routes/sensitive-docs.js';
import { registerLlmAdminRoutes } from './routes/llm-admin.js';
import { registerExportRoutes } from './routes/export.js';
import { registerGeoRoutes } from './routes/geo.js';
import { registerPriceRoutes } from './routes/prices.js';
import { registerPlaceRoutes } from './routes/places.js';
import { registerRecognizeRoutes } from './routes/recognize.js';
import { registerHealthRoutes } from './routes/health.js';
import { registerKitchenRoutes } from './routes/kitchen.js';
import { registerPurchaseFlowRoutes } from './routes/purchase-flow.js';
import { registerImportRoutes } from './routes/import.js';
import { registerLedgerRoutes } from './routes/ledger.js';
import { registerPaymentEventRoutes } from './routes/payment-events.js';
import { registerRecurringRoutes } from './routes/recurring.js';
import { registerAssetInsightsRoutes } from './routes/asset-insights.js';
import { registerKitchenInsightsRoutes } from './routes/kitchen-insights.js';
import { registerMedicationV16Routes } from './routes/medications-v16.js';
import { registerAnniversaryRoutes } from './routes/anniversaries.js';
import { registerReportRoutes } from './routes/reports.js';
import { registerCalendarRoutes } from './routes/calendar.js';
import { registerTxnRulesRoutes } from './routes/txn-rules.js';
import { registerPermVersionRoutes } from './routes/perm-versions.js';
import { registerSharingRoutes } from './routes/sharing.js';
import { registerEventRoutes } from './routes/events.js';
import { registerFamilyChatRoutes } from './routes/family-chat.js';
import { registerSummarizeRoutes } from './routes/summarize.js';
import { runAutomationRules } from './lib/rules.js';
import { HttpError } from './lib/sync.js';
import { assertWriteFeatureEnabled, requiredWriteExperimentId } from './lib/feature-experiments.js';
import { setMemberQuota } from './lib/quota.js';
import { getBackupStatus, listBackups, readBackupRuntimeState, runBackup, verifyBackup } from './lib/backup.js';
import { extractPickupCode, extractPickupStation, parsePickupSms } from './lib/package-parse.js';
import { mergeExpressStatus, trackExpress } from './lib/express-track.js';
import { syncPackagePickupTodo } from './lib/package-todo.js';
import { registerSearchRoutes } from './routes/search.js';
import { registerSourceRoutes } from './routes/sources.js';
import { registerLeisureRoutes } from './routes/leisure.js';
import { registerAdminOpsRoutes } from './routes/admin-ops.js';
import { registerV19FinanceRoutes } from './routes/v19-finance.js';
import { ensureAfterSalesSchema } from './lib/after-sales.js';
import { registerAfterSalesRoutes } from './routes/after-sales.js';
import { ensureWeeklyDecisionsSchema } from './lib/weekly-decisions.js';
import { registerWeeklyDecisionsRoutes } from './routes/weekly-decisions.js';
import { registerFamilyAvailabilityRoutes } from './routes/family-availability.js';
import { registerTripPrepRoutes } from './routes/trip-prep.js';
import { registerFinanceCalendarRoutes } from './routes/finance-calendar.js';
import { registerPickupCardsRoutes } from './routes/pickup-cards.js';
import { registerFamilyTasksRoutes } from './routes/family-tasks.js';
import { logAdminAudit } from './lib/audit.js';
import { buildAdminDiagnostics } from './lib/admin-diagnostics.js';
import { z } from 'zod';
import { randomUUID } from 'node:crypto';
import { performance } from 'node:perf_hooks';
import { metrics } from './lib/metrics.js';
import { getTelemetry } from './lib/telemetry.js';
import { scrubText, scrubUrl } from './lib/redact.js';

/** 服务端与客户端对齐版本（不在此处改版本号；版本升级另行走版本流程） */
const APP_VERSION = '2.5.23';

/** 请求起始时间（performance.now）——用于 x-processing-ms */
const REQUEST_START = Symbol('lifeosRequestStart');
/** 可透传的 x-request-id 白名单：1..80 字符，仅 [A-Za-z0-9_.:-] */
const SAFE_REQUEST_ID = /^[A-Za-z0-9_.:-]{1,80}$/;

/** 路由模板（仅用于指标/追踪标签；未知路由统一 unmatched，绝不使用原始 URL/查询串） */
function routeTemplate(req: { routeOptions?: { url?: string }; url?: string }): string {
  const url = req.routeOptions?.url;
  if (typeof url === 'string' && url.startsWith('/')) return url.split('?')[0]!.slice(0, 120);
  return 'unmatched';
}

function timingSafeEqualStr(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function isLoopbackIp(ip: string | undefined): boolean {
  if (!ip) return false;
  return ip === '127.0.0.1' || ip === '::1' || ip === '::ffff:127.0.0.1';
}

/** 简单内存限流：每 Key / 认证失败 IP 每分钟请求数上限（方案 4.2 规范 2：错误返回 401 并限流） */
const buckets = new Map<string, { count: number; resetAt: number }>();

function pruneBuckets(now: number): void {
  if (buckets.size <= 1000) return;
  for (const [k, v] of buckets) {
    if (now > v.resetAt) buckets.delete(k);
  }
}

function isRateLimited(key: string, limit: number): boolean {
  const now = Date.now();
  const b = buckets.get(key);
  return !!b && now <= b.resetAt && b.count >= limit;
}

function hitRateLimit(key: string, limit: number): boolean {
  const now = Date.now();
  pruneBuckets(now);
  const b = buckets.get(key);
  if (!b || now > b.resetAt) {
    buckets.set(key, { count: 1, resetAt: now + 60_000 });
    return true;
  }
  b.count += 1;
  return b.count <= limit;
}

/** 递归统计目录字节数（忽略不存在/无权限的条目） */
function dirSizeRecursive(dir: string): number {
  let total = 0;
  try {
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, ent.name);
      try {
        if (ent.isDirectory()) total += dirSizeRecursive(full);
        else if (ent.isFile()) total += statSync(full).size;
      } catch {
        /* 单个条目失败忽略 */
      }
    }
  } catch {
    /* 目录不存在/无权限 */
  }
  return total;
}

export async function buildApp(
  options: { loggerStream?: { write(msg: string): void } } = {},
): Promise<FastifyInstance> {
  const telemetry = getTelemetry();
  const app = Fastify({
    logger: {
      level: env.LOG_LEVEL,
      // §13.4 V7：请求日志里的 URL 先脱敏（/api/export/ics?token=... 等查询令牌不落盘）；
      // 同时用 redact 兜底请求头里的凭据字段。
      redact: {
        paths: [
          'req.headers.authorization',
          'req.headers["x-api-key"]',
          'req.headers.cookie',
          'res.headers["set-cookie"]',
        ],
        censor: '[REDACTED]',
      },
      serializers: {
        req: (req) => ({
          method: req.method,
          url: scrubUrl(req.url ?? ''),
          host: req.hostname,
          remoteAddress: req.ip,
        }),
      },
      ...(options.loggerStream ? { stream: options.loggerStream } : {}),
    },
    bodyLimit: 4 * 1024 * 1024,
    // P0-A §3.1：合法 x-request-id 原样沿用，否则生成 UUID（不信任超长/含特殊字符的头）
    genReqId: (req) => {
      const raw = req.headers['x-request-id'];
      const header = Array.isArray(raw) ? raw[0] : raw;
      if (typeof header === 'string' && SAFE_REQUEST_ID.test(header)) return header;
      return randomUUID();
    },
  });

  // P0-A §3.1 请求可观测性：所有响应（含健康检查与错误响应）附 x-request-id / x-server-time / x-processing-ms
  app.addHook('onRequest', async (req) => {
    (req as unknown as Record<symbol, number>)[REQUEST_START] = performance.now();
  });
  // §13.4 V7：请求完成后记录指标与（可选）追踪 span；观测失败绝不影响业务
  app.addHook('onResponse', async (req, reply) => {
    try {
      const start = (req as unknown as Record<symbol, number | undefined>)[REQUEST_START];
      const elapsed = typeof start === 'number' ? performance.now() - start : 0;
      const route = routeTemplate(req);
      const method = req.method.toUpperCase();
      const status = String(reply.statusCode);
      metrics.inc('lifeos_http_requests_total', { route, method, status });
      metrics.observe('lifeos_http_request_duration_ms', { route, method }, elapsed);
      if (route === '/api/sync/pull') {
        metrics.observe('lifeos_sync_pull_duration_ms', {}, elapsed);
      }
      if (reply.statusCode >= 500) {
        metrics.inc('lifeos_errors_total', { route, status });
      }
      telemetry.recordHttpRequest({
        requestId: req.id,
        method,
        route,
        status: reply.statusCode,
        durationMs: elapsed,
        ...(typeof start === 'number' ? { startTimeMs: Date.now() - (performance.now() - start) } : {}),
      });
    } catch {
      /* ignore */
    }
  });
  app.addHook('onSend', async (req, reply, payload) => {
    const start = (req as unknown as Record<symbol, number | undefined>)[REQUEST_START];
    const elapsed = typeof start === 'number' ? performance.now() - start : 0;
    reply.header('x-request-id', req.id);
    reply.header('x-server-time', nowIso());
    reply.header('x-processing-ms', String(Math.round(Math.max(0, elapsed) * 10) / 10));
    return payload;
  });
  app.addHook('onClose', async () => {
    try {
      // 只刷新在途/排队 span，不永久关闭单例（便于同进程重启/测试多次 buildApp）
      await telemetry.flush();
    } catch {
      /* ignore */
    }
  });

  await app.register(cors, { origin: true });
  await app.register(sensible);

  app.setErrorHandler((err, req, reply) => {
    if (err instanceof HttpError) {
      reply.code(err.statusCode).send({ error: err.code, message: err.message, ...(err.extra ?? {}) });
      return;
    }
    const status = (err as { statusCode?: number }).statusCode;
    if (status && status < 500) {
      reply.code(status).send({
        error: 'bad_request',
        message: (err as Error).message,
      });
      return;
    }
    // 日志/异常摘要先脱敏（不保留查询令牌等凭据）
    const errObj = err instanceof Error ? err : new Error(scrubText(err, 500));
    req.log.error(
      { err: { name: errObj.name, message: scrubText(errObj.message, 500), stack: scrubText(errObj.stack, 2000) } },
      'request failed',
    );
    try {
      telemetry.captureError(errObj, { route: routeTemplate(req), requestId: req.id });
    } catch {
      /* ignore */
    }
    reply.code(500).send({ error: 'internal', message: '服务器内部错误' });
  });

  // 健康检查（§13.4 V7 最小化）：免鉴权，只返回必要状态，供 docker healthcheck / 负载均衡探活。
  // 实例代次、成员数、版本明细、备份/磁盘等留在鉴权诊断端 GET /api/diagnostics/health。
  // 兼容性：旧客户端连接探测在 /healthz 缺版本号时回退读取公开的 /api/app/version。
  app.get('/healthz', async (_req, reply) => {
    try {
      getDb().prepare('SELECT 1').get();
      return { status: 'ok', time: nowIso() };
    } catch {
      reply.code(503);
      return { status: 'error', time: nowIso() };
    }
  });

  // Prometheus 指标（§13.4 V7）：配置 METRICS_TOKEN 时必须携带 X-Metrics-Token 或 Authorization: Bearer；
  // 未配置 token 时仅允许回环地址访问。不接受查询串 token，不记录请求内容/令牌。
  app.get('/metrics', async (req, reply) => {
    const configuredToken = (process.env['METRICS_TOKEN'] ?? '').trim();
    const headerToken = (() => {
      const raw = req.headers['x-metrics-token'];
      if (typeof raw === 'string' && raw.trim()) return raw.trim();
      const auth = req.headers['authorization'];
      if (typeof auth === 'string' && /^Bearer\s+/i.test(auth)) return auth.replace(/^Bearer\s+/i, '').trim();
      return '';
    })();
    const allowed = configuredToken
      ? headerToken.length > 0 && timingSafeEqualStr(headerToken, configuredToken)
      : isLoopbackIp(req.ip) || isLoopbackIp(req.socket?.remoteAddress);
    if (!allowed) {
      reply.code(403).send({ error: 'forbidden', message: '指标端点需要私有令牌或回环访问' });
      return;
    }
    // 备份运行状态仪表（来自状态文件，不含凭据）
    try {
      const state = readBackupRuntimeState();
      if (state?.last_success_at) {
        const tsMs = Date.parse(state.last_success_at);
        if (!Number.isNaN(tsMs)) metrics.setGauge('lifeos_backup_last_success_timestamp_seconds', {}, Math.floor(tsMs / 1000));
      }
      metrics.setGauge('lifeos_backup_last_run_status', {}, state?.last_status === 'ok' ? 1 : state?.last_status === 'error' ? 0 : -1);
      metrics.setGauge('lifeos_backup_runs_ok_total', {}, state?.success_count ?? 0);
      metrics.setGauge('lifeos_backup_runs_error_total', {}, state?.error_count ?? 0);
    } catch {
      /* ignore */
    }
    reply.header('Content-Type', 'text/plain; version=0.0.4; charset=utf-8');
    reply.header('Cache-Control', 'no-store');
    return metrics.render();
  });

  // 客户端自托管版本检查（免鉴权，方便家人检查更新）
app.get('/api/app/version', async () => ({
  version: APP_VERSION,
  build_date: '2026-12-31',
  changelog: '切号核对页请求隔离与跨成员旧响应丢弃；待核对排重与批量确认只提交已核查流水，疑似重复/缺金额单独处理并支持补录与原位撤销；服务端新增账单原子确认(版本+疑似重复+本人校验)；账本净支出/退款/结余统一整数分口径，整期汇总与明细筛选分离、失败不沿用旧范围；首页待核对去重统一入口；音乐唱片按就绪/前台/歌词状态旋转。',
    download_hint: '请联系管理员获取最新安装包，或在正式服启用自托管下载',
  }));

  // 免费实时汇率（用于出境旅游预算换算，失败自动兜底参考汇率）
  app.get('/api/tools/fx', async () => {
    const fallback = { CNY: 1, USD: 0.138, JPY: 21.2, EUR: 0.129, HKD: 1.075, GBP: 0.109, KRW: 196.0, THB: 4.75 };
    try {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 5000);
      try {
        const res = await fetch('https://open.er-api.com/v6/latest/CNY', { signal: controller.signal });
        if (res.ok) {
          const data = (await res.json()) as { rates?: Record<string, number>; time_last_update_utc?: string };
          if (data.rates) {
            return {
              base: 'CNY',
              source: 'live',
              updated_at: data.time_last_update_utc ?? nowIso(),
              rates: {
                CNY: 1,
                USD: data.rates['USD'] ?? fallback.USD,
                JPY: data.rates['JPY'] ?? fallback.JPY,
                EUR: data.rates['EUR'] ?? fallback.EUR,
                HKD: data.rates['HKD'] ?? fallback.HKD,
                GBP: data.rates['GBP'] ?? fallback.GBP,
                KRW: data.rates['KRW'] ?? fallback.KRW,
                THB: data.rates['THB'] ?? fallback.THB,
              },
            };
          }
        }
      } finally {
        clearTimeout(timer);
      }
    } catch {
      // 降级兜底
    }
    return { base: 'CNY', source: 'fallback', updated_at: nowIso(), rates: fallback };
  });

  // ===== 以下全部需要鉴权 =====
  app.addHook('onRequest', async (req, reply) => {
    const pathOnlyBeforeAuth = req.url.split('?')[0] ?? '';
    // LifeOS 1.5.1：仅日历订阅（GET /api/export/ics…）与仪表盘（GET /dashboard…）接受 ?token= 作为 X-API-Key 的等价来源，
    // 供浏览器/日历客户端等无法自定义请求头的场景使用；随后仍走原 authenticate 校验。其它路径/方法不接受 query token。
    // 注意：req.headers 里转出的 key 不写日志；日志 URL 由 scrubUrl 脱敏。
    if (
      req.method === 'GET' &&
      (req.url.startsWith('/api/export/ics') || req.url.startsWith('/api/calendar/') || req.url.startsWith('/dashboard')) &&
      typeof (req.query as any)?.token === 'string' &&
      (req.query as any).token.length > 0
    ) {
      req.headers['x-api-key'] = (req.query as any).token;
    }

    if (req.url === '/healthz' || req.url.startsWith('/healthz?')) return;
    if (req.url === '/api/app/version' || req.url.startsWith('/api/app/version?')) return;
    if (req.url === '/' || req.url.startsWith('/?')) return;
    // /metrics 使用自己的私有令牌/回环校验（见路由），不走 API Key 鉴权
    if (pathOnlyBeforeAuth === '/metrics') return;

    const authFailKey = `authfail:${req.ip}`;
    const authFailLimit = Math.max(20, Math.floor(env.RATE_LIMIT_PER_MIN / 2));
    if (isRateLimited(authFailKey, authFailLimit)) {
      reply.code(429).send({ error: 'rate_limited', message: '认证失败次数过多，请稍后重试' });
      return;
    }

    await authenticate(req, reply);
    if (reply.sent) {
      hitRateLimit(authFailKey, authFailLimit);
      return;
    }

    const key = String(req.headers['x-api-key']);
    if (!hitRateLimit(`key:${hashKey(key)}`, env.RATE_LIMIT_PER_MIN)) {
      reply.code(429).send({ error: 'rate_limited', message: '请求过于频繁，请稍后重试' });
      return;
    }

    // v1.8.1：统一管理员 RBAC 前置守卫（在 body 解析之前拦截，保证非管理员对 /api/admin/* 与成员写接口
    // 永远得到 403 forbidden，即使请求体为空/非法也不会先返回 400）。
    const pathOnly = req.url.split('?')[0] ?? '';
    const isAdminArea = pathOnly === '/api/admin' || pathOnly.startsWith('/api/admin/');
    const isMemberMgmt = pathOnly === '/api/members' || pathOnly.startsWith('/api/members/');
    if ((isAdminArea || isMemberMgmt) && req.member.role !== 'admin') {
      reply.code(403).send({ error: 'forbidden', message: '仅管理员可执行此操作' });
      return;
    }
  });

  // §6.3 统一写能力门禁：鉴权之后、任何业务路由之前执行（preValidation 已解析 JSON，可识别旧入口上的新载荷；
  // 也支持更新版客户端用 X-LifeOS-Write-Feature 头显式声明走新能力）。
  // 只拦本轮真正新增的写端点/新载荷/显式能力头；旧客户端（v2.5.17）原载荷不因这些开关被拦。
  // 关闭时直接 403 feature_disabled + feature_id，业务处理器不执行，不落库、不改状态；
  // 只读 GET、撤销/纠错（undo / unlink / restore / revoke 等）不会命中门禁。
  app.addHook('preValidation', async (req) => {
    if (!req.member) return;
    const featureId = requiredWriteExperimentId(req.method, req.url, req.body, req.headers);
    if (!featureId) return;
    assertWriteFeatureEnabled(getDb(), featureId, req.member.id);
  });

  app.get('/', async () => ({
    name: 'LifeOS API',
    version: APP_VERSION,
    hint: '请求头需携带 X-API-Key',
    docs: '/api',
  }));

  // 当前身份 + P0-A 能力发现：实例 id/代数、服务端时间、能力位、当前成员权限版本号
  app.get('/api/me', async (req) => ({
    member: req.member,
    server_time: nowIso(),
    instance: getServerInstanceId(),
    generation: getServerGeneration(),
    capabilities: { sync_pull: 1 },
    perm_versions: getMemberPermVersions(getDb(), req.member.id),
  }));

  // v2.5.2：成员自助修改自定义名称与头像（所有已认证成员可改本人资料，家人聊天与家庭名录同步生效）
  app.patch('/api/me/profile', async (req) => {
    const body = z
      .object({
        name: z.string().trim().min(1, '昵称不能为空').max(30, '昵称不超过 30 字').optional(),
        avatar_base64: z.string().max(3_000_000).optional(),
        avatar_mime: z.string().max(40).optional(),
        clear_avatar: z.boolean().optional(),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    const { name, avatar_base64: avatarB64, avatar_mime: avatarMime, clear_avatar: clearAvatar } = body.data;

    const avatarsDir = join(getUploadsDir(), 'avatars');
    const safeId = req.member.id.replace(/[^a-zA-Z0-9_-]/g, '');
    let nextAvatarUrl: string | null | undefined;

    if (clearAvatar) {
      nextAvatarUrl = null;
      for (const ext of ['jpg', 'png', 'webp']) {
        const p = join(avatarsDir, `${safeId}.${ext}`);
        try {
          if (existsSync(p)) unlinkSync(p);
        } catch {
          // ignore
        }
      }
    } else if (avatarB64 && avatarB64.trim()) {
      const cleaned = avatarB64.replace(/^data:image\/[a-zA-Z0-9+.-]+;base64,/, '').trim();
      const buf = Buffer.from(cleaned, 'base64');
      if (buf.length === 0 || buf.length > 2 * 1024 * 1024) {
        throw new HttpError(400, 'invalid_avatar', '头像图片大小须在 1B ~ 2MB 之间');
      }
      const mime = (avatarMime ?? '').toLowerCase();
      const ext = mime.includes('png') ? 'png' : mime.includes('webp') ? 'webp' : 'jpg';
      mkdirSync(avatarsDir, { recursive: true });
      for (const oldExt of ['jpg', 'png', 'webp']) {
        if (oldExt !== ext) {
          const oldPath = join(avatarsDir, `${safeId}.${oldExt}`);
          try {
            if (existsSync(oldPath)) unlinkSync(oldPath);
          } catch {
            // ignore
          }
        }
      }
      writeFileSync(join(avatarsDir, `${safeId}.${ext}`), buf);
      nextAvatarUrl = `/api/avatars/${safeId}?v=${Date.now()}`;
    }

    const sets: string[] = [];
    const vals: unknown[] = [];
    if (name !== undefined) {
      sets.push('name = ?');
      vals.push(name);
    }
    if (nextAvatarUrl !== undefined) {
      sets.push('avatar_url = ?');
      vals.push(nextAvatarUrl);
    }
    if (sets.length > 0) {
      sets.push('updated_at = ?');
      vals.push(nowIso(), req.member.id);
      getDb().prepare(`UPDATE members SET ${sets.join(', ')} WHERE id = ? AND deleted_at IS NULL`).run(...vals);
    }
    const updated = getDb()
      .prepare(`SELECT id, name, role, avatar_url FROM members WHERE id = ? AND deleted_at IS NULL`)
      .get(req.member.id) as { id: string; name: string; role: string; avatar_url?: string | null } | undefined;
    return {
      ok: true,
      member: updated ?? req.member,
    };
  });

  // v2.5.2：读取成员自定义头像图片（受 X-API-Key 鉴权保护）
  app.get('/api/avatars/:id', async (req, reply) => {
    const rawId = ((req.params as { id?: string }).id ?? '').trim();
    const safeId = rawId.replace(/[^a-zA-Z0-9_-]/g, '');
    if (!safeId) throw new HttpError(400, 'invalid_id', '无效成员 ID');
    const avatarsDir = join(getUploadsDir(), 'avatars');
    for (const [ext, mime] of [
      ['jpg', 'image/jpeg'],
      ['png', 'image/png'],
      ['webp', 'image/webp'],
    ] as const) {
      const fp = join(avatarsDir, `${safeId}.${ext}`);
      if (existsSync(fp)) {
        reply.header('Content-Type', mime);
        reply.header('Cache-Control', 'private, max-age=3600');
        return reply.send(readFileSync(fp));
      }
    }
    throw new HttpError(404, 'not_found', '暂无自定义头像');
  });

  // v1.6 §13.4 V7：鉴权诊断健康详情（仅管理员）。公开 /healthz 只保留最小状态；
  // 实例代次、成员数、版本、库/附件/磁盘占用、备份有效配置与下次计划都留在这里。
  app.get('/api/diagnostics/health', async (req) => {
    requireAdmin(req, '仅管理员可查看诊断健康详情');
    const db = getDb();
    let dbOk = true;
    try {
      db.prepare('SELECT 1').get();
    } catch {
      dbOk = false;
    }
    let memberCount = 0;
    try {
      memberCount = (db.prepare(`SELECT COUNT(*) AS c FROM members WHERE deleted_at IS NULL`).get() as { c: number }).c;
    } catch {
      memberCount = 0;
    }
    const dbFile = resolve((process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim());
    let dbSize = 0;
    try {
      dbSize = statSync(dbFile).size;
    } catch {
      dbSize = 0;
    }
    let uploadsSize = 0;
    try {
      uploadsSize = dirSizeRecursive(getUploadsDir());
    } catch {
      uploadsSize = 0;
    }
    let diskFree: number | null = null;
    let diskTotal: number | null = null;
    try {
      const fsStat = statfsSync(resolve(dbFile, '..'));
      diskFree = Number(fsStat.bavail) * Number(fsStat.bsize);
      diskTotal = Number(fsStat.blocks) * Number(fsStat.bsize);
    } catch {
      diskFree = null;
      diskTotal = null;
    }
    let backup: ReturnType<typeof getBackupStatus> | null = null;
    try {
      backup = getBackupStatus({}, { verifyLatest: true });
    } catch {
      backup = null;
    }
    // §13.3/§13.4 管理员诊断增量：请求指标快照、支付解析统计、AI 用量/降级、容量、意见箱、遥测开关（仅管理员可见）
    let diagnostics: ReturnType<typeof buildAdminDiagnostics> | null = null;
    try {
      diagnostics = buildAdminDiagnostics(db, { backup });
    } catch {
      diagnostics = null;
    }
    return {
      status: dbOk ? 'ok' : 'degraded',
      time: nowIso(),
      db: dbOk ? 'ok' : 'error',
      members: memberCount,
      version: APP_VERSION,
      instance: getServerInstanceId(),
      generation: getServerGeneration(),
      uptime_ms: Math.round(process.uptime() * 1000),
      db_size_bytes: dbSize,
      uploads_size_bytes: uploadsSize,
      disk_free_bytes: diskFree,
      disk_total_bytes: diskTotal,
      backup,
      telemetry: telemetry.status(),
      metrics: {
        endpoint: '/metrics',
        token_required: (process.env['METRICS_TOKEN'] ?? '').trim().length > 0,
      },
      telemetry_flags: {
        otel_enabled: telemetry.otelEnabled,
        error_reporter_enabled: telemetry.sentryEnabled,
        metrics_token_configured: (process.env['METRICS_TOKEN'] ?? '').trim().length > 0,
      },
      diagnostics,
    };
  });

  // 家庭成员基础名录（所有已认证成员可读，含在线状态，不含任何 Key）
  app.get('/api/family/members', async () => ({
    members: listFamilyMembers(),
  }));

  // 成员管理（仅 admin）
  app.get('/api/members', async (req) => {
    requireAdmin(req, '仅管理员可查看成员列表');
    const rows = getDb()
      .prepare(
        `SELECT id, name, role, joined_at, is_active, created_at, updated_at
           FROM members WHERE deleted_at IS NULL ORDER BY joined_at ASC`,
      )
      .all();
    return { members: rows };
  });

  app.post('/api/members', async (req, reply) => {
    requireAdmin(req, '仅管理员可添加成员');

    const body = z
      .object({
        name: z.string().min(1).max(32),
        role: z.enum(['admin', 'member']).default('member'),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);

    const apiKey = generateApiKey();
    const id = randomUUID();
    const ts = nowIso();

    getDb()
      .prepare(
        `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
      )
      .run(id, body.data.name, hashKey(apiKey), body.data.role, ts, ts, ts);

    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'member.create',
      module: 'members',
      purpose: 'members',
      targetScope: `member:${id}`,
      summary: `创建成员「${body.data.name}」（角色 ${body.data.role}）`,
      changeSummary: `member_id=${id}; role=${body.data.role}`,
      result: 'ok',
      todo: '明文 Key 仅在创建响应返回一次，请成员立即保存',
    });

    reply.code(201);
    // 明文 Key 只在创建时返回一次，服务端只存哈希
    return { id, name: body.data.name, role: body.data.role, api_key: apiKey, warning: '此 Key 仅显示一次，请立即保存' };
  });

  app.delete('/api/members/:id', async (req) => {
    requireAdmin(req, '仅管理员可吊销成员');
    const { id } = req.params as { id: string };
    if (id === req.member.id) throw new HttpError(400, 'invalid', '不能吊销自己的 Key');

    const ts = nowIso();
    const info = getDb()
      .prepare(`UPDATE members SET is_active = 0, deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`)
      .run(ts, ts, id);

    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'member.revoke',
      module: 'members',
      purpose: 'members',
      targetScope: `member:${id}`,
      summary: `吊销成员 ${id} 的访问权限（软删除，保留历史数据）`,
      changeSummary: `is_active: 1 → 0; deleted_at=${ts}`,
      result: 'ok',
      todo: '请同时移除该成员的组网设备',
    });
    return { id, revoked: true, note: '请同时移除该成员的组网设备（方案 4.2 规范 8）' };
  });

  // 管理员修改成员信息 / 暂停或恢复访问（不删数据）
  app.patch('/api/members/:id', async (req) => {
    requireAdmin(req, '仅管理员可修改成员');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        name: z.string().min(1).max(32).optional(),
        role: z.enum(['admin', 'member']).optional(),
        is_active: z.boolean().optional(),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);
    if (id === req.member.id && body.data.is_active === false) {
      throw new HttpError(400, 'invalid', '不能暂停自己的账号');
    }

    const sets: string[] = [];
    const vals: unknown[] = [];
    if (body.data.name !== undefined) {
      sets.push('name = ?');
      vals.push(body.data.name);
    }
    if (body.data.role !== undefined) {
      sets.push('role = ?');
      vals.push(body.data.role);
    }
    if (body.data.is_active !== undefined) {
      sets.push('is_active = ?');
      vals.push(body.data.is_active ? 1 : 0);
    }
    if (sets.length === 0) throw new HttpError(400, 'invalid_body', '未提供可更新字段');

    const ts = nowIso();
    sets.push('updated_at = ?');
    vals.push(ts, id);

    const info = getDb()
      .prepare(`UPDATE members SET ${sets.join(', ')} WHERE id = ? AND deleted_at IS NULL`)
      .run(...vals);
    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'member.update',
      module: 'members',
      purpose: 'members',
      targetScope: `member:${id}`,
      summary: `修改成员 ${id}：${Object.keys(body.data).join(', ')}`,
      changeSummary: `fields=${JSON.stringify(body.data)}`,
      result: 'ok',
    });
    return { id, updated: true, ...body.data };
  });

  // 管理员轮换/重置成员 API Key（旧 Key 立即失效，成员历史数据全保留）——共享处理器，供旧路径与 /api/admin 路径复用
  const rotateMemberKey = (id: string, actorId?: string): Record<string, unknown> => {
    const apiKey = generateApiKey();
    const ts = nowIso();
    const info = getDb()
      .prepare(`UPDATE members SET api_key_hash = ?, is_active = 1, updated_at = ? WHERE id = ? AND deleted_at IS NULL`)
      .run(hashKey(apiKey), ts, id);

    if (info.changes === 0) throw new HttpError(404, 'not_found', '成员不存在');
    if (actorId) {
      logAdminAudit(getDb(), {
        memberId: actorId,
        action: 'member.rotate_key',
        module: 'members',
        purpose: 'members',
        targetScope: `member:${id}`,
        summary: `轮换/重置成员 ${id} 的 API Key（旧 Key 立即失效，历史数据保留）`,
        changeSummary: `rotated_at=${ts}`,
        result: 'ok',
        todo: '新 Key 仅在此响应返回一次，请通过受保护渠道交给对应成员',
      });
    }
    return { id, api_key: apiKey, rotated_at: ts, warning: '旧 Key 已立即失效，请将新 Key 发给对应成员' };
  };

  app.post('/api/members/:id/rotate-key', async (req) => {
    requireAdmin(req, '仅管理员可重置成员 Key');
    const { id } = req.params as { id: string };
    return rotateMemberKey(id, req.member.id);
  });

  // ---------------------------------------------------------------------------
  // 管理员专属：家庭账单只读视图（v1.7 §4.1，替代旧版「无条件汇总所有成员私有交易」）。
  // 合规口径：只聚合各成员「本人主动共享」(transactions.is_shared = 1) 且未删、已确认的交易。
  //   - 改前（legacy）：所有成员未删且已确认的交易都被计入并可列出明细（含私有）；
  //   - 改后（shared_only）：仅 is_shared = 1 的交易进入统计与 rows；私有交易只在 excluded_private_count 中体现数量；
  //   - rows 仅含 id/owner_id/owner_name/amount/type/category/occurred_at（不含 note，不带出付款凭证/私人备注）。
  // 金额汇总按分（2 位小数）四舍五入，避免 REAL 求和误差。
  // ---------------------------------------------------------------------------
  type FamilyTxnTotals = { count: number; total_expense: number; total_income: number };
  type FamilyTxnByMemberRow = { member_id: string; member_name: string; expense: number; income: number; count: number };
  const roundMoney = (v: number): number => Math.round((v + Number.EPSILON) * 100) / 100;
  /** 家庭账单聚合：sharedOnly=false → legacy 全量（未删且已确认）；true → 仅本人主动共享（is_shared=1）。 */
  const queryFamilyTxnTotals = (db: ReturnType<typeof getDb>, sharedOnly: boolean): FamilyTxnTotals => {
    const sharedCond = sharedOnly ? ' AND is_shared = 1' : '';
    const row = db
      .prepare(
        `SELECT COUNT(*) AS count,
                COALESCE(SUM(CASE WHEN type = 'expense' THEN amount ELSE 0 END), 0) AS expense,
                COALESCE(SUM(CASE WHEN type = 'income' THEN amount ELSE 0 END), 0) AS income
           FROM transactions
          WHERE deleted_at IS NULL AND confirm_status = 'confirmed'
            AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')${sharedCond}`,
      )
      .get() as { count: number; expense: number; income: number };
    return {
      count: Number(row.count) || 0,
      total_expense: roundMoney(Number(row.expense) || 0),
      total_income: roundMoney(Number(row.income) || 0),
    };
  };
  const queryFamilyTxnByMember = (db: ReturnType<typeof getDb>, sharedOnly: boolean): FamilyTxnByMemberRow[] => {
    const sharedCond = sharedOnly ? ' AND t.is_shared = 1' : '';
    return db
      .prepare(
        `SELECT m.id AS member_id, m.name AS member_name,
                COALESCE(SUM(CASE WHEN t.type = 'expense' THEN t.amount ELSE 0 END), 0) AS expense,
                COALESCE(SUM(CASE WHEN t.type = 'income' THEN t.amount ELSE 0 END), 0) AS income,
                COUNT(t.id) AS count
           FROM members m
      LEFT JOIN transactions t
             ON t.owner_id = m.id AND t.deleted_at IS NULL AND t.confirm_status = 'confirmed'
            AND COALESCE(t.kind, 'payment') NOT IN ('transfer', 'internal_move')${sharedCond}
          WHERE m.deleted_at IS NULL
       GROUP BY m.id, m.name
       ORDER BY m.joined_at ASC, m.id ASC`,
      )
      .all()
      .map((r) => {
        const row = r as FamilyTxnByMemberRow;
        return {
          member_id: row.member_id,
          member_name: row.member_name,
          expense: roundMoney(Number(row.expense) || 0),
          income: roundMoney(Number(row.income) || 0),
          count: Number(row.count) || 0,
        };
      });
  };

  // 管理员专属：家庭账单只读视图（仅本人主动共享的交易；默认私有交易不出现）
  app.get('/api/admin/family-transactions', async (req) => {
    requireAdmin(req, '仅管理员可查看家庭共享账单');
    const db = getDb();
    const byMember = queryFamilyTxnByMember(db, true);
    const totals = queryFamilyTxnTotals(db, true);
    const recent = db
      .prepare(
        `SELECT t.id, t.owner_id, m.name AS owner_name, t.amount, t.type, t.category, t.occurred_at
           FROM transactions t
           JOIN members m ON m.id = t.owner_id
          WHERE t.deleted_at IS NULL AND t.confirm_status = 'confirmed' AND t.is_shared = 1
       ORDER BY t.occurred_at DESC, t.id DESC
          LIMIT 100`,
      )
      .all();
    const excluded = db
      .prepare(
        `SELECT COUNT(*) AS c FROM transactions
          WHERE deleted_at IS NULL AND confirm_status = 'confirmed' AND is_shared = 0`,
      )
      .get() as { c: number };
    return {
      total_expense: totals.total_expense,
      total_income: totals.total_income,
      by_member: byMember,
      rows: recent,
      shared_only: true,
      excluded_private_count: Number(excluded.c) || 0,
    };
  });

  // 管理员专属：家庭账单改造前后差异预览（仅汇总数字，不含任何明细，不泄露成员明细）
  app.get('/api/admin/family-transactions/preview', async (req) => {
    requireAdmin(req, '仅管理员可预览家庭共享账单');
    const db = getDb();
    const legacy = queryFamilyTxnTotals(db, false);
    const sharedOnly = queryFamilyTxnTotals(db, true);
    return {
      legacy,
      shared_only: sharedOnly,
      difference: {
        count: legacy.count - sharedOnly.count,
        total_expense: roundMoney(legacy.total_expense - sharedOnly.total_expense),
        total_income: roundMoney(legacy.total_income - sharedOnly.total_income),
      },
    };
  });

  // ===== v1.8.1 管理员专属能力（统一 requireAdmin 守卫；只做治理，不越权读成员私人明细） =====

  // 家庭系统总览：成员数/在线数/SQLite 体积/附件占用/近 7 天 AI Token/最近备份状态/版本
  app.get('/api/admin/overview', async (req) => {
    requireAdmin(req, '仅管理员可查看系统总览');
    const db = getDb();
    const memberRow = db
      .prepare(
        `SELECT COUNT(*) AS total,
                COALESCE(SUM(CASE WHEN is_active = 1 THEN 1 ELSE 0 END), 0) AS active
           FROM members WHERE deleted_at IS NULL`,
      )
      .get() as { total: number; active: number };
    const onlineSince = new Date(Date.now() - 5 * 60_000).toISOString();
    const onlineRow = db
      .prepare(
        `SELECT COUNT(*) AS c FROM members
          WHERE deleted_at IS NULL AND is_active = 1 AND last_seen_at IS NOT NULL AND last_seen_at >= ?`,
      )
      .get(onlineSince) as { c: number };
    let dbSize = 0;
    try {
      // 与 getDb() 一致：LIFEOS_DB_PATH > 运行时 process.env.DB_PATH > env.DB_PATH
      const dbFile = resolve((process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim());
      dbSize = statSync(dbFile).size;
    } catch {
      dbSize = 0;
    }
    let uploadsSize = 0;
    try {
      uploadsSize = dirSizeRecursive(getUploadsDir());
    } catch {
      uploadsSize = 0;
    }
    const since7d = new Date(Date.now() - 7 * 24 * 3600 * 1000).toISOString();
    let aiTokens7d = 0;
    try {
      const tok = db
        .prepare(`SELECT COALESCE(SUM(tokens_used), 0) AS t FROM ai_messages WHERE created_at >= ?`)
        .get(since7d) as { t: number };
      aiTokens7d = Number(tok.t) || 0;
    } catch {
      aiTokens7d = 0;
    }
    let lastBackup: { at: string | null; verified: boolean | null; ok: boolean | null } | null = null;
    try {
      const items = listBackups();
      if (items.length > 0) {
        const top = items[0]!;
        lastBackup = {
          at: top.created_at ?? null,
          verified: top.valid_manifest,
          ok: top.valid_manifest && !top.error,
        };
      }
    } catch {
      lastBackup = null;
    }
    let diagnostics: ReturnType<typeof buildAdminDiagnostics> | null = null;
    try {
      diagnostics = buildAdminDiagnostics(db);
    } catch {
      diagnostics = null;
    }
    return {
      members: {
        total: Number(memberRow.total) || 0,
        active: Number(memberRow.active) || 0,
        online: Number(onlineRow.c) || 0,
      },
      db_size_bytes: dbSize,
      uploads_size_bytes: uploadsSize,
      ai_tokens_7d: aiTokens7d,
      last_backup: lastBackup,
      version: APP_VERSION,
      diagnostics,
    };
  });

  // 按成员设置独立 AI 窗口限额（null 清空回退全局）与是否允许个人 BYOK Key
  app.put('/api/admin/members/:id/quota', async (req) => {
    requireAdmin(req, '仅管理员可调整成员配额');
    const { id } = req.params as { id: string };
    const body = z
      .object({
        window_token_limit: z.union([z.number().finite().min(1000, '窗口限额至少为 1000'), z.null()]).optional(),
        allow_byok: z.boolean().optional(),
      })
      .refine((v) => v.window_token_limit !== undefined || v.allow_byok !== undefined, {
        message: '至少提供 window_token_limit 或 allow_byok',
      })
      .safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    const exists = getDb()
      .prepare(`SELECT id FROM members WHERE id = ? AND deleted_at IS NULL`)
      .get(id) as { id: string } | undefined;
    if (!exists) throw new HttpError(404, 'not_found', '成员不存在');
    const patch: { window_token_limit?: number | null; allow_byok?: boolean } = {};
    if (body.data.window_token_limit !== undefined) patch.window_token_limit = body.data.window_token_limit;
    if (body.data.allow_byok !== undefined) patch.allow_byok = body.data.allow_byok;
    const saved = setMemberQuota(id, patch);
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'member.quota',
      module: 'members',
      purpose: 'members',
      targetScope: `member:${id}`,
      summary: `调整成员 ${id} 的 AI 配额/个人 Key 权限`,
      changeSummary: `window_token_limit=${saved.window_token_limit ?? 'null'}; allow_byok=${saved.allow_byok}`,
      result: 'ok',
    });
    return { ok: true, member_id: id, window_token_limit: saved.window_token_limit, allow_byok: saved.allow_byok };
  });

  // 一键停用/恢复成员账号（缺省 active 时取反；不能停用自己）
  app.post('/api/admin/members/:id/toggle', async (req) => {
    requireAdmin(req, '仅管理员可启停成员');
    const { id } = req.params as { id: string };
    const body = z
      .object({ active: z.boolean().optional() })
      .safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    }
    const row = getDb()
      .prepare(`SELECT id, is_active FROM members WHERE id = ? AND deleted_at IS NULL`)
      .get(id) as { id: string; is_active: number } | undefined;
    if (!row) throw new HttpError(404, 'not_found', '成员不存在');
    const nextActive = body.data.active === undefined ? Number(row.is_active) !== 1 : body.data.active;
    if (id === req.member.id && nextActive === false) {
      throw new HttpError(400, 'invalid', '不能停用当前管理员账号');
    }
    const ts = nowIso();
    getDb().prepare(`UPDATE members SET is_active = ?, updated_at = ? WHERE id = ?`).run(nextActive ? 1 : 0, ts, id);
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'member.toggle',
      module: 'members',
      purpose: 'members',
      targetScope: `member:${id}`,
      summary: `成员 ${id} 访问状态：${nextActive ? '恢复启用' : '暂停'}`,
      changeSummary: `is_active: ${Number(row.is_active) ? 1 : 0} → ${nextActive ? 1 : 0}`,
      result: 'ok',
    });
    return { ok: true, id, is_active: nextActive, active: nextActive };
  });

  // 轮换/重置成员 API Key（与 /api/members/:id/rotate-key 同一共享处理器）
  app.post('/api/admin/members/:id/rotate-key', async (req) => {
    requireAdmin(req, '仅管理员可重置成员 Key');
    const { id } = req.params as { id: string };
    return rotateMemberKey(id, req.member.id);
  });

  // 一键触发备份（同步执行现有备份 runner：DB 快照 + uploads + manifest + sha256 校验）
  app.post('/api/admin/backup/trigger', async (req) => {
    requireAdmin(req, '仅管理员可执行数据库快照备份');
    let result: ReturnType<typeof runBackup>;
    try {
      result = runBackup();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      throw new HttpError(500, 'backup_failed', `备份失败：${msg}`);
    }
    let verified = true;
    try {
      verified = verifyBackup(result.manifestPath).ok;
    } catch {
      verified = false;
    }
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'backup.trigger',
      module: 'backup',
      purpose: 'backup',
      targetScope: 'backup:manual',
      summary: `手动触发备份 ${result.manifest.db.file}（大小 ${result.manifest.db.size} 字节，校验 ${verified ? '通过' : '未通过'}）`,
      changeSummary: `batch=${result.manifest.db.file}; verified=${verified}`,
      result: verified ? 'ok' : 'error',
      todo: verified ? '如需异地副本，请按流程执行加密异地复制' : '备份校验未通过：请检查备份目录与磁盘空间',
    });
    return {
      ok: true,
      backup: {
        name: result.manifest.db.file,
        file: result.manifest.db.file,
        path: result.backupPath,
        manifest: result.manifestPath,
        at: result.manifest.created_at,
        size_bytes: result.manifest.db.size,
        verified,
      },
    };
  });

  // 最近备份列表（最新在前，最多 20 条）
  app.get('/api/admin/backups', async (req) => {
    requireAdmin(req, '仅管理员可查看备份列表');
    let items: ReturnType<typeof listBackups> = [];
    try {
      items = listBackups();
    } catch {
      items = [];
    }
    const backups = items.slice(0, 20).map((it) => ({
      name: it.batch,
      batch: it.batch,
      created_at: it.created_at,
      at: it.created_at,
      size_bytes: it.db_size ?? 0,
      verified: it.valid_manifest,
      valid_manifest: it.valid_manifest,
      path: it.path,
    }));
    return { backups };
  });

  // v1.6 §13.1 V3/V5：备份状态（有效保留份数、目录、最近一次成功与校验、Asia/Shanghai 下次计划、时区）
  app.get('/api/admin/backup', async (req) => {
    requireAdmin(req, '仅管理员可查看备份状态');
    return getBackupStatus({}, { verifyLatest: true });
  });

  // 自动化规则引擎手动触发（重算目标进度 + 扫描临期订阅/证件）
  app.post('/api/rules/run', async () => runAutomationRules());

  // 个人 AI 日/周/月报告：见 routes/reports.ts（/api/reports/*，v1.6 快照体系，兼容旧版周报/月报响应）。

  // 快递单号主动识别快递公司并尝试抓取最新物流轨迹（可选回写 packages 表）
  const tracking = new Map<string,{until:number; result:Record<string,unknown>}>();
  app.post('/api/packages/track', async (req) => {
    const body = z
      .object({
        tracking_no: z.string().trim().min(5).max(40),
        package_id: z.string().optional(),
        // v1.8.1：收件人手机尾号（4 位，部分快递查轨迹需验证）；取件码/驿站位置可随请求持久化
        phone_tail: z.string().trim().regex(/^\d{4}$/, '手机尾号必须是 4 位数字').optional(),
        // 可选：完整手机号或快递公司编码（供阿里云快递查询 V2 使用）
        mobile: z.string().trim().regex(/^\d{4,11}$/, '手机号格式不正确').optional(),
        express_code: z.string().trim().max(32).optional(),
        pickup_code: z.string().trim().max(40).optional(),
        pickup_station: z.string().trim().max(120).optional(),
        // 已签收包裹默认不再重复调付费接口；仅在用户显式 force=true 时强制重查
        force: z.boolean().optional(),
      })
      .safeParse(req.body);
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);

    const no = body.data.tracking_no;
    const phoneTail = body.data.phone_tail ?? '';
    const mobile = (body.data.mobile ?? '').trim() || phoneTail;
    const expressCode = (body.data.express_code ?? '').trim();

    // 已签收防重复扣费：直接读取数据库中的终态记录，不再请求外部付费 API
    if (body.data.package_id && !body.data.force) {
      try {
        const existingPkg = getDb()
          .prepare(
            `SELECT carrier, status, notes, pickup_code, pickup_station
               FROM packages
              WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
          )
          .get(body.data.package_id, req.member.id) as
          | {
              carrier?: string | null;
              status?: string | null;
              notes?: string | null;
              pickup_code?: string | null;
              pickup_station?: string | null;
            }
          | undefined;
        if (existingPkg && existingPkg.status === 'delivered') {
          return {
            tracking_no: no,
            com_code: expressCode,
            carrier: (existingPkg.carrier ?? '').trim(),
            status: 'delivered',
            latest_info: (existingPkg.notes ?? '').trim() || '包裹已签收（跳过重复查询）',
            traces: [],
            source: 'local_cache',
            cached: true,
            already_delivered: true,
            query_url: `https://m.kuaidi100.com/result.jsp?nu=${encodeURIComponent(no)}`,
            ...(existingPkg.pickup_code ? { pickup_code: existingPkg.pickup_code } : {}),
            ...(existingPkg.pickup_station ? { pickup_station: existingPkg.pickup_station } : {}),
          };
        }
      } catch {
        // 旧库缺列或只读异常时不阻断正常查单
      }
    }

    // v1.8.1：手机尾号/手机号/公司编码计入缓存键（不同参数查询结果可能不同）
    const cacheKey = JSON.stringify([req.member.id, body.data.package_id, no, mobile, expressCode]);
    const cached = tracking.get(cacheKey);
    if (cached && cached.until>Date.now()) return {...cached.result,cached:true};
    if (!hitRateLimit('tracking:'+req.member.id,6)) {
      throw new HttpError(429,'rate_limited','每分钟最多查询六次新轨迹，请稍后再试');
    }

    const tracked = await trackExpress(
      {
        trackingNo: no,
        mobile: mobile || undefined,
        expressCode: expressCode || undefined,
        sort: 'desc',
      },
      {
        appCode: env.EXPRESS_API_APPCODE,
        apiUrl: env.EXPRESS_API_URL,
        timeoutMs: env.EXPRESS_API_TIMEOUT_MS,
      },
    );

    const comCode = tracked.com_code;
    const carrierName = tracked.carrier;
    const traces = tracked.traces;
    const latestInfo = tracked.latest_info;

    // v1.8.1：取件码/驿站位置（请求体显式传入优先；否则从轨迹文本中检测）
    const scanText = [latestInfo, ...traces.map((t) => t.context)].join('\n');
    const pickupCode = (body.data.pickup_code ?? '').trim() || extractPickupCode(scanText) || '';
    const pickupStation = (body.data.pickup_station ?? '').trim() || extractPickupStation(scanText) || '';

    // v2.5.2：状态只进不退（本地已到站/已有取件码优先于 API 滞后的运输中状态）
    let existingStatus: string | null = null;
    let existingHasPickup = false;
    if (body.data.package_id) {
      try {
        const cur = getDb()
          .prepare(`SELECT status, pickup_code, pickup_station FROM packages WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
          .get(body.data.package_id, req.member.id) as
          | { status?: string | null; pickup_code?: string | null; pickup_station?: string | null }
          | undefined;
        if (cur) {
          existingStatus = cur.status ?? null;
          existingHasPickup = Boolean((cur.pickup_code ?? '').trim() || (cur.pickup_station ?? '').trim());
        }
      } catch {
        // ignore
      }
    }
    const status = mergeExpressStatus(
      existingStatus,
      tracked.status,
      Boolean(pickupCode || pickupStation || existingHasPickup),
    );

    if (body.data.package_id) {
      const ts = nowIso();
      const hasTraceInfo = traces.length > 0;
      try {
        getDb()
          .prepare(
            `UPDATE packages
                SET carrier = COALESCE(NULLIF(?, ''), carrier),
                    status = ?,
                    notes = CASE WHEN ? = 1 THEN ? ELSE notes END,
                    phone_tail = COALESCE(NULLIF(?, ''), phone_tail),
                    pickup_code = COALESCE(NULLIF(?, ''), pickup_code),
                    pickup_station = COALESCE(NULLIF(?, ''), pickup_station),
                    updated_at = ?
              WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
          )
          .run(
            carrierName,
            status,
            hasTraceInfo ? 1 : 0,
            latestInfo.slice(0, 120),
            phoneTail,
            pickupCode,
            pickupStation,
            ts,
            body.data.package_id,
            req.member.id,
          );
      } catch {
        // 旧库尚未迁移到新列：回退旧版更新（只写 carrier/status/notes），不阻断查单响应
        if (hasTraceInfo) {
          getDb()
            .prepare(
              `UPDATE packages
                  SET carrier = COALESCE(NULLIF(?, ''), carrier),
                      status = ?,
                      notes = ?,
                      updated_at = ?
                WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
            )
            .run(carrierName, status, latestInfo.slice(0, 120), ts, body.data.package_id, req.member.id);
        }
      }
    }

    // 路线 B：待取件自动生成今日待办，已签收自动完成对应取件待办（失败不阻断查单）
    let todoSync: { action: string; todo_id: string | null } = { action: 'none', todo_id: null };
    if (status === 'pickup' || status === 'delivered') {
      try {
        const synced = syncPackagePickupTodo(getDb(), {
          ownerId: req.member.id,
          trackingNo: no,
          packageId: body.data.package_id,
          carrier: carrierName,
          status,
          pickupCode,
          pickupStation,
          nowIso: nowIso(),
        });
        todoSync = { action: synced.action, todo_id: synced.todo_id };
      } catch {
        // 联动失败不影响查单结果返回
      }
    }

    const result = {
      tracking_no: no,
      com_code: comCode,
      carrier: carrierName,
      status,
      latest_info: latestInfo,
      traces,
      source: tracked.source,
      ...(todoSync.action !== 'none' ? { pickup_todo_action: todoSync.action, pickup_todo_id: todoSync.todo_id } : {}),
      ...(tracked.logistics_status ? { logistics_status: tracked.logistics_status } : {}),
      ...(tracked.logistics_status_desc ? { logistics_status_desc: tracked.logistics_status_desc } : {}),
      ...(tracked.courier ? { courier: tracked.courier } : {}),
      ...(tracked.courier_phone ? { courier_phone: tracked.courier_phone } : {}),
      ...(typeof tracked.api_code === 'number' ? { api_code: tracked.api_code } : {}),
      ...(req.member.role === 'admin' && tracked.admin_alert ? { admin_alert: tracked.admin_alert } : {}),
      query_url: `https://m.kuaidi100.com/result.jsp?nu=${encodeURIComponent(no)}`,
      ...(pickupCode ? { pickup_code: pickupCode } : {}),
      ...(pickupStation ? { pickup_station: pickupStation } : {}),
    };
    if (tracking.size>=128) tracking.delete(tracking.keys().next().value!);
    tracking.set(cacheKey,{until:Date.now()+(traces.length ? 600000 : 60000), result});
    return result;
  });

  // v1.8.1 取件短信智能解析（菜鸟驿站/丰巢/妈妈驿站/快递柜）：提取单号 + 快递公司 + 取件码 + 驿站位置
  app.post('/api/packages/parse-sms', async (req) => {
    const body = z
      .object({
        text: z.string().trim().min(1, '短信内容不能为空').max(2000, '短信内容最多 2000 字'),
      })
      .safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.issues[0]?.message ?? body.error.message);
    const parsed = parsePickupSms(body.data.text);
    return { ok: true, ...parsed };
  });

  await registerBriefingRoutes(app);
  await registerMediaRoutes(app);
  registerImportRoutes(app);
  registerLedgerRoutes(app);
  registerPaymentEventRoutes(app);
  registerRecurringRoutes(app);
  registerAssetInsightsRoutes(app);
  await registerGeoRoutes(app);
  await registerPriceRoutes(app);
  await registerPlaceRoutes(app);
  await registerRecognizeRoutes(app);
  registerHealthRoutes(app);
  registerKitchenRoutes(app);
  registerPurchaseFlowRoutes(app);
  registerKitchenInsightsRoutes(app);
  registerMedicationV16Routes(app);
  registerAnniversaryRoutes(app);
  registerAiRoutes(app);
  await registerAiWorkspaceRoutes(app);
  registerLlmAdminRoutes(app);
registerAiSettings(app);
registerPersonaRoutes(app);
  registerSensitiveDocRoutes(app);
registerExportRoutes(app);
  await registerResourceRoutes(app);
  await registerSyncPullRoutes(app);
  registerReportRoutes(app);
  registerCalendarRoutes(app);
  registerTxnRulesRoutes(app);
  registerActions(app);
  registerV17Routes(app);
  registerPermVersionRoutes(app);
  await registerSharingRoutes(app);
  await registerEventRoutes(app);
  await registerFamilyChatRoutes(app);
  await registerSummarizeRoutes(app);
  registerV19FinanceRoutes(app);
  ensureAfterSalesSchema(getDb());
  registerAfterSalesRoutes(app);
  ensureWeeklyDecisionsSchema(getDb());
  registerWeeklyDecisionsRoutes(app);
  registerFamilyAvailabilityRoutes(app);
  registerTripPrepRoutes(app);
  registerFinanceCalendarRoutes(app);
  registerPickupCardsRoutes(app);
  registerFamilyTasksRoutes(app);
  registerV20Routes(app);
  registerSearchRoutes(app);
  registerSourceRoutes(app);
  await registerLeisureRoutes(app);
  registerAdminOpsRoutes(app);

  return app;
}

export { bootstrapAdmin };
