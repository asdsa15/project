/**
 * AI 用量配额与并发锁（1.4.7：feature 级锁 + feature 级 token 限额 + 用量汇总）。
 *
 * - 锁按 `owner:featureGroup`，不同功能组互不阻塞（如 chat 进行中 plan 仍可发起）；
 *   同组并发 → 429 busy（识图组有专门文案）。
 * - 全局 `AI_WINDOW_TOKEN_LIMIT` 口径不变（ai_messages + model_usage 全部）。
 * - feature 限额来自 env.AI_FEATURE_TOKEN_LIMITS（JSON：组名 → 正数），非法 JSON 只告警不崩溃。
 * - 用量口径：chat/plan = ai_messages(feature 匹配).tokens_used + model_usage(feature 匹配).total；
 *   recognize = model_usage feature IN ('form-image','payment-image','course-image')；
 *   其余组 = model_usage feature=group。
 */
import { env } from '../config.js';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import { chatCompletion } from './llm.js';

export type QuotaFeatureKey = 'chat' | 'recognize' | 'plan' | 'briefing' | 'weekly' | 'monthly' | 'other';

export type QuotaFeatureSummary = {
  key: QuotaFeatureKey;
  label: string;
  used: number;
  limit: number | null;
  remaining: number | null;
};

export type QuotaSummary = {
  window_hours: number;
  window_used: number;
  window_limit: number;
  remaining: number;
  features: QuotaFeatureSummary[];
};

const FEATURE_GROUP: Record<string, QuotaFeatureKey> = {
  'form-image': 'recognize',
  'payment-image': 'recognize',
  'course-image': 'recognize',
  chat: 'chat',
  plan: 'plan',
  briefing: 'briefing',
  weekly: 'weekly',
  monthly: 'monthly',
};

const GROUP_ORDER: readonly QuotaFeatureKey[] = ['chat', 'recognize', 'plan', 'briefing', 'weekly', 'monthly', 'other'];
const FEATURE_LABELS: Record<QuotaFeatureKey, string> = {
  chat: '对话',
  recognize: '识图',
  plan: '规划',
  briefing: '简报',
  weekly: '周报',
  monthly: '月报',
  other: 'AI',
};
const RECOGNIZE_FEATURES = ['form-image', 'payment-image', 'course-image'] as const;

/** feature（原始功能名，如 form-image / plan）→ 配额组名。未知功能归入 other。 */
export function quotaFeatureGroup(feature: string): QuotaFeatureKey {
  return FEATURE_GROUP[feature] ?? 'other';
}

/** 解析各配额组限额；非法 JSON / 非正数会被忽略（JSON 非法时告警一次/每次调用）。 */
function getFeatureLimits(): Partial<Record<QuotaFeatureKey, number>> {
  const raw = env.AI_FEATURE_TOKEN_LIMITS;
  if (typeof raw !== 'string' || raw.trim() === '') return {};
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch (err) {
    console.warn(
      '[quota] AI_FEATURE_TOKEN_LIMITS 不是合法 JSON，已忽略 feature 限额：',
      err instanceof Error ? err.message : String(err),
    );
    return {};
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
  const out: Partial<Record<QuotaFeatureKey, number>> = {};
  for (const key of GROUP_ORDER) {
    const v = (parsed as Record<string, unknown>)[key];
    if (typeof v === 'number' && Number.isFinite(v) && v > 0) out[key] = v;
  }
  return out;
}

function windowSince(hours: number): string {
  return new Date(Date.now() - hours * 3600000).toISOString();
}

/* -------------------------------------------------------------------------- */
/* v1.8.1 按成员治理配置（member_quotas）：独立窗口限额 + 是否允许个人 BYOK       */
/* -------------------------------------------------------------------------- */

export type MemberQuotaRow = {
  owner_id: string;
  window_token_limit: number | null;
  allow_byok: number;
  updated_at: string;
};

const quotasTableReady = new WeakSet<object>();

/** 幂等建表：最小测试库/旧库即便没跑迁移也能用（与 schema.sql / db 迁移一致）。 */
export function ensureMemberQuotasTable(db: ReturnType<typeof getDb> = getDb()): void {
  if (quotasTableReady.has(db)) return;
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS member_quotas (
        owner_id           TEXT PRIMARY KEY REFERENCES members(id),
        window_token_limit REAL,
        allow_byok         INTEGER NOT NULL DEFAULT 1,
        updated_at         TEXT NOT NULL
      );
    `);
    quotasTableReady.add(db);
  } catch {
    /* 只读库/迁移期：读取侧按默认值兜底 */
  }
}

/** 读取成员治理配置；无记录或表不存在时返回安全默认值（limit=null 用全局、allow_byok=true）。 */
export function getMemberQuota(
  ownerId: string,
  db: ReturnType<typeof getDb> = getDb(),
): { window_token_limit: number | null; allow_byok: boolean } {
  try {
    ensureMemberQuotasTable(db);
    const row = db
      .prepare(`SELECT owner_id, window_token_limit, allow_byok, updated_at FROM member_quotas WHERE owner_id = ?`)
      .get(ownerId) as MemberQuotaRow | undefined;
    if (!row) return { window_token_limit: null, allow_byok: true };
    const rawLimit = row.window_token_limit;
    const limit = typeof rawLimit === 'number' && Number.isFinite(rawLimit) && rawLimit > 0 ? rawLimit : null;
    return { window_token_limit: limit, allow_byok: Number(row.allow_byok) !== 0 };
  } catch {
    return { window_token_limit: null, allow_byok: true };
  }
}

/** 成员是否允许使用个人 BYOK Key（默认允许）。 */
export function isMemberByokAllowed(ownerId: string, db: ReturnType<typeof getDb> = getDb()): boolean {
  return getMemberQuota(ownerId, db).allow_byok;
}

/** 成员当前生效的窗口 token 限额：成员独立限额优先，否则全局 AI_WINDOW_TOKEN_LIMIT。 */
export function getEffectiveWindowTokenLimit(ownerId: string, db: ReturnType<typeof getDb> = getDb()): number {
  const q = getMemberQuota(ownerId, db);
  return q.window_token_limit !== null ? q.window_token_limit : env.AI_WINDOW_TOKEN_LIMIT;
}

/** 管理员写入成员治理配置（仅更新传入字段；window_token_limit=null 清空回退全局）。 */
export function setMemberQuota(
  ownerId: string,
  patch: { window_token_limit?: number | null; allow_byok?: boolean },
  db: ReturnType<typeof getDb> = getDb(),
): { window_token_limit: number | null; allow_byok: boolean } {
  ensureMemberQuotasTable(db);
  const existing = getMemberQuota(ownerId, db);
  const nextLimit =
    patch.window_token_limit === undefined
      ? existing.window_token_limit
      : patch.window_token_limit === null
        ? null
        : patch.window_token_limit;
  const nextAllow = patch.allow_byok === undefined ? existing.allow_byok : patch.allow_byok;
  const ts = nowIso();
  db.prepare(
    `INSERT INTO member_quotas (owner_id, window_token_limit, allow_byok, updated_at)
     VALUES (?, ?, ?, ?)
     ON CONFLICT(owner_id) DO UPDATE SET
       window_token_limit = excluded.window_token_limit,
       allow_byok         = excluded.allow_byok,
       updated_at         = excluded.updated_at`,
  ).run(ownerId, nextLimit, nextAllow ? 1 : 0, ts);
  return { window_token_limit: nextLimit, allow_byok: nextAllow };
}


/** 窗口内全部 AI 用量（旧口径：ai_messages + model_usage 全部，用于全局限额与旧字段）。 */
export function getWindowTokensUsed(owner: string): number {
  const since = windowSince(env.AI_WINDOW_HOURS);
  // Chat usage is saved with its message. Hiding a conversation does not refund tokens.
  const row = getDb()
    .prepare(
      `SELECT
    (SELECT COALESCE(SUM(tokens_used),0) FROM ai_messages WHERE owner_id=? AND created_at>=?) +
    (SELECT COALESCE(SUM(total),0) FROM model_usage WHERE owner_id=? AND created_at>=?) AS used`,
    )
    .get(owner, since, owner, since) as { used: number };
  return row.used;
}

/** 某个配额组在窗口内的 token 用量（口径见文件头注释）。 */
export function getFeatureTokensUsed(owner: string, group: QuotaFeatureKey, since?: string): number {
  const sinceIso = since ?? windowSince(env.AI_WINDOW_HOURS);
  const db = getDb();
  if (group === 'chat' || group === 'plan') {
    const row = db
      .prepare(
        `SELECT
      (SELECT COALESCE(SUM(tokens_used),0) FROM ai_messages WHERE owner_id=? AND created_at>=? AND feature=?) +
      (SELECT COALESCE(SUM(total),0) FROM model_usage WHERE owner_id=? AND feature=? AND created_at>=?) AS used`,
      )
      .get(owner, sinceIso, group, owner, group, sinceIso) as { used: number };
    return row.used;
  }
  if (group === 'recognize') {
    const row = db
      .prepare(
        `SELECT COALESCE(SUM(total),0) AS used FROM model_usage
          WHERE owner_id=? AND feature IN ('form-image','payment-image','course-image') AND created_at>=?`,
      )
      .get(owner, sinceIso) as { used: number };
    return row.used;
  }
  const row = db
    .prepare(`SELECT COALESCE(SUM(total),0) AS used FROM model_usage WHERE owner_id=? AND feature=? AND created_at>=?`)
    .get(owner, group, sinceIso) as { used: number };
  return row.used;
}

/** 配额汇总：固定含 chat / recognize / plan，其余组用量 > 0 或配置了限额时也列出。 */
export function getQuotaSummary(owner: string): QuotaSummary {
  const since = windowSince(env.AI_WINDOW_HOURS);
  const limits = getFeatureLimits();
  const keys: QuotaFeatureKey[] = ['chat', 'recognize', 'plan'];
  for (const key of GROUP_ORDER) {
    if (keys.includes(key)) continue;
    if (limits[key] !== undefined || getFeatureTokensUsed(owner, key, since) > 0) keys.push(key);
  }
  const features: QuotaFeatureSummary[] = keys.map((key) => {
    const used = getFeatureTokensUsed(owner, key, since);
    const limit = limits[key] ?? null;
    return {
      key,
      label: FEATURE_LABELS[key],
      used,
      limit,
      remaining: limit === null ? null : Math.max(0, limit - used),
    };
  });
  const windowUsed = getWindowTokensUsed(owner);
  // v1.8.1：按成员独立限额优先（管理员通过 PUT /api/admin/members/:id/quota 配置），否则用全局默认
  const windowLimit = getEffectiveWindowTokenLimit(owner);
  return {
    window_hours: env.AI_WINDOW_HOURS,
    window_used: windowUsed,
    window_limit: windowLimit,
    remaining: Math.max(0, windowLimit - windowUsed),
    features,
  };
}

const active = new Set<string>();

/**
 * 在配额与并发锁保护下执行 AI 调用。
 * @param owner   成员 id
 * @param feature 原始功能名（chat / plan / form-image / payment-image / course-image / briefing / weekly / monthly …）
 * @param run     实际执行体
 */
export async function withQuota<T>(owner: string, feature: string, run: () => Promise<T>): Promise<T> {
  const group = quotaFeatureGroup(feature);
  const lockKey = `${owner}:${group}`;
  if (active.has(lockKey)) {
    throw new HttpError(
      429,
      'busy',
      group === 'recognize' ? '已有识图请求正在进行，请稍后再试' : '已有 AI 请求正在进行，请稍后再试',
    );
  }
  const effectiveLimit = getEffectiveWindowTokenLimit(owner);
  if (getWindowTokensUsed(owner) >= effectiveLimit) {
    throw new HttpError(429, 'quota_exceeded', `近 ${env.AI_WINDOW_HOURS} 小时 AI 配额已用完`);
  }
  const limits = getFeatureLimits();
  const featureLimit = limits[group];
  if (featureLimit !== undefined) {
    const usedInGroup = getFeatureTokensUsed(owner, group);
    if (usedInGroup >= featureLimit) {
      throw new HttpError(
        429,
        'quota_exceeded',
        `近 ${env.AI_WINDOW_HOURS} 小时${FEATURE_LABELS[group]}额度已用完`,
      );
    }
  }
  active.add(lockKey);
  try {
    return await run();
  } finally {
    active.delete(lockKey);
  }
}

/** 带配额与锁的补全调用：成功后写入 model_usage（feature 写原始 feature 名，不写配额组名）。 */
export async function meteredCompletion(owner: string, feature: string, ...args: Parameters<typeof chatCompletion>) {
  return withQuota(owner, feature, async () => {
    const t0 = Date.now();
    const res = await chatCompletion(...args);
    const latencyMs = Date.now() - t0;
    const text = JSON.stringify(args[0]).replace(/data:image\/[^"]+/g, '[image]');
    const images = (text.match(/\[image\]/g) ?? []).length;
    const hasProviderReceipt = Boolean(res.usage?.prompt_tokens || res.usage?.completion_tokens || res.usage?.total_tokens);
    const prompt = res.usage?.prompt_tokens || Math.ceil(text.length * 1.2) + images * 1500;
    const completion = res.usage?.completion_tokens || Math.ceil(res.content.length * 1.2);
    const total = res.usage?.total_tokens || prompt + completion;
    const ts = nowIso();
    getDb()
      .prepare('INSERT INTO model_usage(owner_id,feature,prompt,completion,total,created_at) VALUES(?,?,?,?,?,?)')
      .run(owner, feature, prompt, completion, total, ts);
    recordBillingEvent(getDb(), {
      billingEventId: `mc_${owner}_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`,
      requestId: `req_${Date.now()}`,
      ownerId: owner,
      feature,
      model: res.model ?? 'unknown',
      promptTokens: prompt,
      completionTokens: completion,
      cachedTokens: 0,
      latencyMs,
      status: 'ok',
      costSource: hasProviderReceipt ? 'provider_receipt' : 'estimated',
    });
    return res;
  });
}

/* -------------------------------------------------------------------------- */
/* §4.2 统一计费事件与每日次数/费用上限（幂等入账、不含原文/密钥/图片）           */
/* -------------------------------------------------------------------------- */

export type BillingCostSource = 'estimated' | 'provider_receipt';

export type BillingEventInput = {
  billingEventId: string;
  requestId: string;
  ownerId: string;
  feature: string;
  model: string;
  promptTokens: number;
  completionTokens: number;
  cachedTokens?: number;
  latencyMs: number;
  status: 'ok' | 'error' | 'timeout' | 'aborted';
  costSource: BillingCostSource;
  costYuan?: number | null;
  createdAt?: string;
};

const billingTableReady = new WeakSet<object>();

export function ensureBillingEventsTable(db: ReturnType<typeof getDb> = getDb()): void {
  if (billingTableReady.has(db)) return;
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS ai_billing_events (
        billing_event_id  TEXT PRIMARY KEY,
        request_id        TEXT NOT NULL,
        owner_id          TEXT NOT NULL,
        feature           TEXT NOT NULL,
        model             TEXT NOT NULL,
        prompt_tokens     INTEGER NOT NULL DEFAULT 0,
        completion_tokens INTEGER NOT NULL DEFAULT 0,
        cached_tokens     INTEGER NOT NULL DEFAULT 0,
        latency_ms        INTEGER NOT NULL DEFAULT 0,
        status            TEXT NOT NULL DEFAULT 'ok',
        cost_source       TEXT NOT NULL CHECK (cost_source IN ('estimated','provider_receipt')),
        cost_yuan         REAL NOT NULL DEFAULT 0,
        created_at        TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS ix_ai_billing_owner_day ON ai_billing_events(owner_id, created_at);
      CREATE INDEX IF NOT EXISTS ix_ai_billing_req ON ai_billing_events(request_id);
    `);
    billingTableReady.add(db);
  } catch {
    /* 只读库忽略 */
  }
}

/** 按假设参考价估算费用（每百万输入 1 元、输出 4 元，未含缓存折扣；仅作 cost_source='estimated' 时兜底） */
export function estimateCostYuan(promptTokens: number, completionTokens: number): number {
  const inputRate = Number(process.env.AI_EST_INPUT_YUAN_PER_M ?? 1);
  const outputRate = Number(process.env.AI_EST_OUTPUT_YUAN_PER_M ?? 4);
  const cost = (Math.max(0, promptTokens) / 1_000_000) * inputRate + (Math.max(0, completionTokens) / 1_000_000) * outputRate;
  return Math.round(cost * 1_000_000) / 1_000_000;
}

/** 幂等记账：同一 billing_event_id 重复提交只入账一次，返回 inserted=false */
export function recordBillingEvent(
  db: ReturnType<typeof getDb>,
  event: BillingEventInput,
): { inserted: boolean; costYuan: number } {
  ensureBillingEventsTable(db);
  const costYuan =
    typeof event.costYuan === 'number' && Number.isFinite(event.costYuan) && event.costYuan >= 0
      ? event.costYuan
      : estimateCostYuan(event.promptTokens, event.completionTokens);
  const res = db
    .prepare(
      `INSERT OR IGNORE INTO ai_billing_events (
        billing_event_id, request_id, owner_id, feature, model,
        prompt_tokens, completion_tokens, cached_tokens, latency_ms,
        status, cost_source, cost_yuan, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .run(
      event.billingEventId,
      event.requestId,
      event.ownerId,
      event.feature,
      event.model,
      Math.max(0, Math.floor(event.promptTokens)),
      Math.max(0, Math.floor(event.completionTokens)),
      Math.max(0, Math.floor(event.cachedTokens ?? 0)),
      Math.max(0, Math.floor(event.latencyMs)),
      event.status,
      event.costSource,
      costYuan,
      event.createdAt ?? nowIso(),
    );
  return { inserted: res.changes > 0, costYuan };
}

/** 检查成员当日某功能的调用次数与费用是否超过上限（§4.2：超限回退规则查询或明确停止） */
export function checkDailyMemberFeatureCap(
  db: ReturnType<typeof getDb>,
  ownerId: string,
  feature: string,
  opts: { maxDailyCalls?: number; maxDailyCostYuan?: number; nowMs?: number } = {},
): { allowed: boolean; callsToday: number; costTodayYuan: number; reason?: string } {
  ensureBillingEventsTable(db);
  const nowMs = opts.nowMs ?? Date.now();
  const bjDay = new Date(nowMs + 8 * 3_600_000).toISOString().slice(0, 10);
  const startIso = new Date(Date.parse(`${bjDay}T00:00:00+08:00`)).toISOString();
  const row = db
    .prepare(
      `SELECT COUNT(*) AS calls, COALESCE(SUM(cost_yuan), 0) AS cost
         FROM ai_billing_events
        WHERE owner_id = ? AND feature = ? AND created_at >= ?`,
    )
    .get(ownerId, feature, startIso) as { calls: number; cost: number } | undefined;
  const callsToday = Number(row?.calls ?? 0);
  const costTodayYuan = Number(row?.cost ?? 0);
  const maxCalls = opts.maxDailyCalls ?? Number(process.env.AI_DAILY_MAX_CALLS_PER_FEATURE ?? 200);
  const maxCost = opts.maxDailyCostYuan ?? Number(process.env.AI_DAILY_MAX_COST_YUAN_PER_FEATURE ?? 5);
  if (callsToday >= maxCalls) {
    return { allowed: false, callsToday, costTodayYuan, reason: `今日 ${feature} 调用次数已达上限（${maxCalls}）` };
  }
  if (costTodayYuan >= maxCost) {
    return { allowed: false, callsToday, costTodayYuan, reason: `今日 ${feature} 费用已达上限（¥${maxCost}）` };
  }
  return { allowed: true, callsToday, costTodayYuan };
}
