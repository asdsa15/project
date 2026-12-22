/**
 * 模型路由层：feature → profile 选择（灰度）、能力裁剪、影子、失败自动降级、审计。
 * 所有调用方（chat / plan / report / vision / 摘要 / 设置页测试）都经由这里，
 * 每次调用都读取最新运行时 layer.state，因此管理端热更后下一次调用立即生效。
 */
import { getLlmLayer, recordAudit, resolvePromptVersion, trackShadowTask } from './layer.js';
import type { LlmLayer } from './types.js';
import {
  DEFAULT_MAX_CONTEXT,
  KNOWN_FEATURES,
  buildPublicProfileView,
  featureLookupKeys,
  findProfile,
  getEffectiveCapabilities,
  getLegacyMainProfile,
  normalizeFeatureKey,
} from './registry.js';
import { rawChatCompletion, rawChatCompletionStream } from './providers/openai-compatible.js';
import type { ProviderTarget } from './providers/openai-compatible.js';
import { extractJsonObject } from './json.js';
import { redactSecrets } from './redact.js';
import type {
  ChatMessage,
  LlmAttempt,
  LlmCallOptions,
  LlmCapabilities,
  LlmCredentials,
  LlmMemberOverride,
  LlmProfile,
  LlmResult,
  LlmStreamChunk,
  LlmStreamOptions,
  LlmUsage,
  PersistedGrayConfig,
} from './types.js';

function profileTarget(profile: LlmProfile): ProviderTarget {
  return { profileId: profile.id, apiKey: profile.apiKey, baseUrl: profile.baseUrl, model: profile.model };
}

function collectSecrets(layer: LlmLayer, extra: Array<string | undefined | null> = []): string[] {
  const out: string[] = [];
  const push = (value: string | undefined | null): void => {
    if (typeof value === 'string' && value.length >= 4 && !out.includes(value)) out.push(value);
  };
  for (const profile of layer.profiles.values()) push(profile.apiKey);
  for (const value of extra) push(value);
  return out;
}

function sanitizeError(err: unknown, secrets: string[]): string {
  const message = err instanceof Error ? err.message : String(err);
  return redactSecrets(message, secrets);
}

export function messagesHaveImage(messages: ChatMessage[]): boolean {
  return messages.some(
    (m) =>
      Array.isArray(m.content) &&
      m.content.some((part) => {
        if (!part || typeof part !== 'object') return false;
        const type = (part as Record<string, unknown>)['type'];
        return type === 'image_url' || type === 'image';
      }),
  );
}

/** 粗略 token 估算（中文按 1.2 token/字，图片按 1200 token 计入），用于 maxContext 能力判断 */
export function estimateMessagesTokens(messages: ChatMessage[]): number {
  let chars = 0;
  let images = 0;
  for (const m of messages) {
    chars += 16;
    if (typeof m.content === 'string') {
      chars += m.content.length;
      continue;
    }
    for (const part of m.content) {
      if (!part || typeof part !== 'object') continue;
      const record = part as Record<string, unknown>;
      const type = record['type'];
      if (type === 'text') chars += String(record['text'] ?? '').length;
      else if (type === 'image_url' || type === 'image') images += 1;
      else chars += JSON.stringify(record).length;
    }
  }
  return Math.ceil(chars * 1.2) + images * 1200;
}

/** feature 推断：显式 feature 优先；显式凭据归为 test；识图 → vision；jsonMode → report；其余 chat */
export function inferFeature(messages: ChatMessage[], opts: LlmCallOptions = {}): string {
  const explicit = typeof opts.feature === 'string' ? normalizeFeatureKey(opts.feature) : '';
  if (explicit) return explicit;
  if (opts.credentials) return 'test';
  if (messagesHaveImage(messages)) return 'vision';
  if (opts.jsonMode) return 'report';
  return 'chat';
}

export type LlmSelection = {
  /** 显式配置（含别名）命中的 profile；没有任何配置时为 null */
  requestedProfileId: string | null;
  /** 本次实际首选 profile（应用灰度/可用性过滤后）；无可用候选时为最后尝试的原始首选 */
  chosenProfileId: string | null;
  grayApplied: boolean;
  /** 实际会依次尝试的可用 profile（已配置且未禁用） */
  candidates: string[];
};

/**
 * 候选链：路由首选（灰度可能改选）→ 若灰度改选则加入原路由 → 该 feature 的 fallbacks →
 * 全局 fallbackOrder → main → 其余已启用且配置完整的 profile（注册顺序，确定性）。
 */
export function selectLlmCandidates(
  feature: string,
  layer: LlmLayer = getLlmLayer(),
  options: { ignoreGray?: boolean; profileOverride?: string } = {},
): LlmSelection {
  const state = layer.state;
  // v1.8.1：显式 profile 覆盖：只允许该 profile（不回退其他 profile；禁用/未配置时无候选）
  if (options.profileOverride) {
    const overridden = findProfile(layer.profiles, options.profileOverride);
    const overrideId = overridden?.id ?? null;
    const candidates =
      overridden && overridden.configured && !state.disabledProfiles.includes(overridden.id) ? [overridden.id] : [];
    return { requestedProfileId: overrideId, chosenProfileId: overrideId, grayApplied: false, candidates };
  }
  const rawFeature = feature;
  const keys = featureLookupKeys(rawFeature);
  let primary: string | null = null;
  for (const key of keys) {
    const routed = state.routes[key];
    if (!routed) continue;
    const profile = findProfile(layer.profiles, routed);
    if (profile) {
      primary = profile.id;
      break;
    }
  }
  const chosenBase = primary ?? 'main';
  let chosen = chosenBase;
  let grayApplied = false;
  if (!options.ignoreGray) {
    for (const key of keys) {
      const cfg = state.gray[key];
      if (!cfg) continue;
      const grayProfile = findProfile(layer.profiles, cfg.profile);
      if (grayProfile && Math.random() * 100 < cfg.percent) {
        chosen = grayProfile.id;
        grayApplied = true;
      }
      break;
    }
  }

  const order: string[] = [];
  const push = (id: string | null | undefined): void => {
    if (!id) return;
    const profile = findProfile(layer.profiles, id);
    if (profile && !order.includes(profile.id)) order.push(profile.id);
  };
  push(chosen);
  if (chosen !== chosenBase) push(chosenBase);
  for (const key of keys) for (const id of state.fallbacks[key] ?? []) push(id);
  for (const id of state.fallbackOrder) push(id);
  push('main');
  for (const id of layer.profiles.keys()) push(id);

  const candidates = order.filter((id) => {
    const profile = layer.profiles.get(id);
    return Boolean(profile && profile.configured && !state.disabledProfiles.includes(id));
  });
  const effectiveChosen = candidates.includes(chosen) ? chosen : (candidates[0] ?? chosen);
  return { requestedProfileId: primary, chosenProfileId: effectiveChosen, grayApplied, candidates };
}

/**
 * 本次尝试是否属于"降级"：
 * - 实际尝试的 profile 不是本次首选（已跳过/失败后换用下一候选）→ 是；
 * - 非灰度场景下，路由指定的 profile 因被禁用/未配置完整而被绕过（首选已被迫改成其它可用 profile）→ 也是降级。
 * 灰度命中属于预期切流，不算降级；但灰度 profile 失败后换用其它候选仍算降级。
 */
function attemptIsFallback(route: LlmSelection, profileId: string): boolean {
  if (profileId !== route.chosenProfileId) return true;
  return !route.grayApplied && route.requestedProfileId !== null && route.chosenProfileId !== route.requestedProfileId;
}

function resolveShadowProfile(layer: LlmLayer, feature: string, primaryId: string | null): LlmProfile | null {
  const state = layer.state;
  let shadowId: string | null = null;
  for (const key of featureLookupKeys(feature)) {
    const configured = state.shadow[key];
    if (configured) {
      shadowId = configured;
      break;
    }
  }
  if (!shadowId) return null;
  const profile = findProfile(layer.profiles, shadowId);
  if (!profile || !profile.configured) return null;
  if (state.disabledProfiles.includes(profile.id)) return null;
  if (primaryId && profile.id === primaryId) return null;
  return profile;
}

function buildEffectiveOptions(caps: LlmCapabilities, opts: LlmCallOptions): { opts: LlmCallOptions; degraded: string[] } {
  const degraded: string[] = [];
  const next: LlmCallOptions = { ...opts };
  delete next.credentials;
  delete next.memberOverride;
  if (next.tools && next.tools.length > 0 && !caps.tools) {
    delete next.tools;
    delete next.toolChoice;
    degraded.push('tools');
  }
  if (next.jsonMode && !caps.jsonMode) {
    next.jsonMode = false;
    degraded.push('jsonMode');
  }
  return { opts: next, degraded };
}

/** 成功结果校验：请求了 jsonMode 就要求输出可解析为 JSON 对象（即使 profile 未声明 jsonMode，也据此降级） */
function validateResult(result: LlmResult, opts: LlmCallOptions): void {
  if (opts.jsonMode && opts.validateJson !== false) {
    try {
      extractJsonObject(result.content);
    } catch (err) {
      throw new Error(err instanceof Error ? err.message : '模型输出不是有效 JSON 对象');
    }
  }
  if (opts.validate) {
    const verdict = opts.validate(result);
    if (verdict === false) throw new Error('模型输出未通过校验');
    if (typeof verdict === 'string' && verdict) throw new Error(verdict);
  }
}

type ShadowArgs = {
  layer: LlmLayer;
  feature: string;
  promptVersion: string;
  messages: ChatMessage[];
  opts: LlmCallOptions;
  primaryProfileId: string | null;
  ownerId?: string | undefined;
  imageRequired: boolean;
};

/** 影子调用：与主调用并行，走非流式；结果只写审计（shadow=true），任何失败都不影响主调用 */
function startShadow(args: ShadowArgs): void {
  const { layer, feature, promptVersion, messages, opts } = args;
  if (opts.skipShadow || opts.credentials || opts.memberOverride || opts.profileOverride) return;
  const shadow = resolveShadowProfile(layer, feature, args.primaryProfileId);
  if (!shadow) return;
  // 在启动时快照能力与路由状态，避免与运行中的热更相互影响
  const probe = layer.state.probes[shadow.id];
  const caps = getEffectiveCapabilities(shadow, probe);
  if (args.imageRequired && !caps.vision) return;
  if (estimateMessagesTokens(messages) > caps.maxContext) return;
  const eff = buildEffectiveOptions(caps, opts);
  const primaryId = args.primaryProfileId ?? null;
  const task = (async (): Promise<void> => {
    try {
      const res = await rawChatCompletion(profileTarget(shadow), messages, eff.opts);
      recordAudit(layer, {
        ownerId: args.ownerId ?? null,
        feature,
        promptVersion,
        profileId: shadow.id,
        requestedProfileId: primaryId,
        model: res.model,
        stream: false,
        ok: true,
        fallbackUsed: false,
        shadow: true,
        shadowOf: primaryId,
        source: 'shadow',
        elapsedMs: res.elapsedMs,
        usage: res.usage,
        degraded: eff.degraded,
        attempts: [],
        error: null,
      });
    } catch (err) {
      const message = sanitizeError(err, collectSecrets(layer, [shadow.apiKey]));
      recordAudit(layer, {
        ownerId: args.ownerId ?? null,
        feature,
        promptVersion,
        profileId: shadow.id,
        requestedProfileId: primaryId,
        model: null,
        stream: false,
        ok: false,
        fallbackUsed: false,
        shadow: true,
        shadowOf: primaryId,
        source: 'shadow',
        elapsedMs: null,
        usage: null,
        degraded: eff.degraded,
        attempts: [],
        error: `影子调用失败：${message}`,
      });
      // 影子只记日志（脱敏后），不影响主调用返回
      if (process.env.NODE_ENV !== 'test' && process.env.LOG_LEVEL !== 'error') {
        console.error(`[llm:shadow] feature=${feature} profile=${shadow.id} 失败：${message.slice(0, 200)}`);
      }
    }
  })();
  trackShadowTask(layer, task);
}

type DirectTarget = { target: ProviderTarget; source: 'member-byok' | 'custom-credentials' };

/** 显式凭据（设置页测试等）与成员 BYOK：绕过服务端 profile 路由，直接使用给定 key 与端点 */
function resolveDirectTarget(layer: LlmLayer, opts: LlmCallOptions): DirectTarget | null {
  if (opts.credentials) {
    const c = opts.credentials;
    return {
      target: { profileId: 'custom-credentials', apiKey: c.apiKey, baseUrl: c.baseUrl, model: c.model },
      source: 'custom-credentials',
    };
  }
  if (opts.memberOverride && !opts.profileOverride) {
    const m: LlmMemberOverride = opts.memberOverride;
    const base = getLegacyMainProfile(layer.profiles);
    const target: ProviderTarget = {
      profileId: 'member-byok',
      apiKey: m.apiKey,
      baseUrl: (m.baseUrl ?? '').trim() || base?.baseUrl || '',
      model: (m.model ?? '').trim() || base?.model || '',
    };
    if (!target.apiKey || !target.baseUrl || !target.model) {
      throw new Error('成员 BYOK 配置不完整：缺少 api_key / base_url / model');
    }
    return { target, source: 'member-byok' };
  }
  return null;
}

function stripDirectCredentials(opts: LlmCallOptions | LlmStreamOptions): LlmCallOptions {
  const next: LlmCallOptions = { ...opts };
  delete next.credentials;
  delete next.memberOverride;
  return next;
}

function composeFinalError(lastError: unknown, attempts: LlmAttempt[], imageRequired: boolean): Error {
  const lastMessage = lastError instanceof Error ? lastError.message : String(lastError ?? '未知错误');
  if (attempts.length > 0 && attempts.every((a) => !a.ok && (a.error ?? '').includes('视觉'))) {
    return new Error(`没有支持视觉（vision）的可用 LLM profile：${lastMessage}`);
  }
  if (attempts.length > 1) {
    const tried = attempts.map((a) => a.profileId).join(' → ');
    return new Error(`LLM 调用失败（已尝试 ${tried}）：${lastMessage}`);
  }
  return new Error(lastMessage);
}

async function directChatCompletion(
  layer: LlmLayer,
  target: ProviderTarget,
  source: DirectTarget['source'],
  feature: string,
  promptVersion: string,
  messages: ChatMessage[],
  opts: LlmCallOptions,
  ownerId: string | undefined,
  started: number,
): Promise<LlmResult> {
  const t0 = Date.now();
  const secrets = collectSecrets(layer, [target.apiKey]);
  const cleanOpts = stripDirectCredentials(opts);
  try {
    const res = await rawChatCompletion(target, messages, cleanOpts);
    validateResult(res, opts);
    const elapsedMs = Date.now() - t0;
    const attempts: LlmAttempt[] = [{ profileId: target.profileId, ok: true, elapsedMs }];
    const result: LlmResult = {
      ...res,
      profileId: target.profileId,
      requestedProfileId: target.profileId,
      promptVersion,
      feature,
      fallbackUsed: false,
      attempts,
      degraded: [],
    };
    recordAudit(layer, {
      ownerId: ownerId ?? null,
      feature,
      promptVersion,
      profileId: target.profileId,
      requestedProfileId: target.profileId,
      model: res.model,
      stream: false,
      ok: true,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source,
      elapsedMs: Date.now() - started,
      usage: res.usage,
      degraded: [],
      attempts,
      error: null,
    });
    return result;
  } catch (err) {
    const message = sanitizeError(err, secrets);
    const elapsedMs = Date.now() - t0;
    const attempts: LlmAttempt[] = [{ profileId: target.profileId, ok: false, elapsedMs, error: message.slice(0, 300) }];
    recordAudit(layer, {
      ownerId: ownerId ?? null,
      feature,
      promptVersion,
      profileId: target.profileId,
      requestedProfileId: target.profileId,
      model: null,
      stream: false,
      ok: false,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source,
      elapsedMs: Date.now() - started,
      usage: null,
      degraded: [],
      attempts,
      error: message,
    });
    throw new Error(message);
  }
}

/** 非流式对话补全：按 feature 路由 + 能力裁剪 + 影子 + 失败自动降级。兼容旧 chatCompletion 签名。 */
export async function chatCompletion(messages: ChatMessage[], opts: LlmCallOptions = {}): Promise<LlmResult> {
  const layer = getLlmLayer();
  const started = Date.now();
  const feature = inferFeature(messages, opts);
  const promptVersion = resolvePromptVersion(layer, feature, opts.promptVersion);

  const direct = resolveDirectTarget(layer, opts);
  if (direct) {
    return directChatCompletion(layer, direct.target, direct.source, feature, promptVersion, messages, opts, opts.ownerId, started);
  }

  const imageRequired = messagesHaveImage(messages);
  const route = selectLlmCandidates(feature, layer, opts.profileOverride ? { profileOverride: opts.profileOverride } : {});
  const requestedId = route.requestedProfileId ?? route.chosenProfileId;
  startShadow({
    layer,
    feature,
    promptVersion,
    messages,
    opts,
    primaryProfileId: route.chosenProfileId,
    ownerId: opts.ownerId,
    imageRequired,
  });

  const secrets = collectSecrets(layer);
  const attempts: LlmAttempt[] = [];
  let lastError: unknown = null;
  let lastProfileId = route.chosenProfileId ?? 'none';

  if (layer.profiles.size === 0) {
    recordAudit(layer, {
      ownerId: opts.ownerId ?? null,
      feature,
      promptVersion,
      profileId: 'none',
      requestedProfileId: null,
      model: null,
      stream: false,
      ok: false,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source: 'profile',
      elapsedMs: Date.now() - started,
      usage: null,
      degraded: [],
      attempts: [],
      error: '未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL',
    });
    throw new Error('未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL');
  }
  if (route.candidates.length === 0) {
    const message = opts.profileOverride
      ? `指定的模型配置不可用：${opts.profileOverride}`
      : '没有可用的 LLM profile（全部被禁用或未配置完整）';
    recordAudit(layer, {
      ownerId: opts.ownerId ?? null,
      feature,
      promptVersion,
      profileId: route.chosenProfileId ?? 'none',
      requestedProfileId: requestedId,
      model: null,
      stream: false,
      ok: false,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source: 'profile',
      elapsedMs: Date.now() - started,
      usage: null,
      degraded: [],
      attempts: [],
      error: message,
    });
    throw new Error(message);
  }

  for (const id of route.candidates) {
    const profile = layer.profiles.get(id);
    if (!profile) continue;
    lastProfileId = id;
    const caps = getEffectiveCapabilities(profile, layer.state.probes[id]);
    const t0 = Date.now();
    const degraded: string[] = [];

    if (imageRequired && !caps.vision) {
      const message = `profile ${id} 不支持视觉（vision），已跳过`;
      attempts.push({ profileId: id, ok: false, elapsedMs: 0, error: message });
      lastError = new Error(message);
      continue;
    }
    const tokenEstimate = estimateMessagesTokens(messages);
    if (tokenEstimate > caps.maxContext) {
      const message = `prompt 约 ${tokenEstimate} tokens，超过 profile ${id} 的 maxContext（${caps.maxContext}）`;
      attempts.push({ profileId: id, ok: false, elapsedMs: 0, error: message });
      lastError = new Error(message);
      continue;
    }

    const eff = buildEffectiveOptions(caps, opts);
    degraded.push(...eff.degraded);
    const fallbackUsed = attemptIsFallback(route, id);
    try {
      const res = await rawChatCompletion(profileTarget(profile), messages, eff.opts);
      validateResult(res, opts);
      const elapsedMs = Date.now() - t0;
      attempts.push({ profileId: id, ok: true, elapsedMs, ...(degraded.length ? { degraded } : {}) });
      const result: LlmResult = {
        ...res,
        profileId: id,
        requestedProfileId: requestedId ?? id,
        promptVersion,
        feature,
        fallbackUsed,
        attempts: [...attempts],
        degraded,
      };
      recordAudit(layer, {
        ownerId: opts.ownerId ?? null,
        feature,
        promptVersion,
        profileId: id,
        requestedProfileId: requestedId,
        model: res.model,
        stream: false,
        ok: true,
        fallbackUsed,
        shadow: false,
        shadowOf: null,
        source: 'profile',
        elapsedMs: Date.now() - started,
        usage: res.usage,
        degraded,
        attempts: [...attempts],
        error: null,
      });
      return result;
    } catch (err) {
      const message = sanitizeError(err, secrets);
      attempts.push({ profileId: id, ok: false, elapsedMs: Date.now() - t0, error: message.slice(0, 300) });
      lastError = new Error(message);
    }
  }

  const finalError = composeFinalError(lastError, attempts, imageRequired);
  recordAudit(layer, {
    ownerId: opts.ownerId ?? null,
    feature,
    promptVersion,
    profileId: lastProfileId,
    requestedProfileId: requestedId,
    model: null,
    stream: false,
    ok: false,
    fallbackUsed: route.candidates.length > 1,
    shadow: false,
    shadowOf: null,
    source: 'profile',
    elapsedMs: Date.now() - started,
    usage: null,
    degraded: [],
    attempts: [...attempts],
    error: finalError.message,
  });
  throw finalError;
}

async function* directChatCompletionStream(
  layer: LlmLayer,
  target: ProviderTarget,
  source: DirectTarget['source'],
  feature: string,
  promptVersion: string,
  messages: ChatMessage[],
  opts: LlmStreamOptions,
  ownerId: string | undefined,
  started: number,
): AsyncGenerator<LlmStreamChunk> {
  const secrets = collectSecrets(layer, [target.apiKey]);
  const cleanOpts = stripDirectCredentials(opts) as LlmStreamOptions;
  let usage: LlmUsage | null = null;
  let audited = false;
  let completed = false;
  try {
    for await (const chunk of rawChatCompletionStream(target, messages, cleanOpts)) {
      if (chunk.usage) usage = chunk.usage;
      yield chunk;
    }
    completed = true;
  } catch (err) {
    const message = opts.signal?.aborted ? '请求已取消' : sanitizeError(err, secrets);
    const attempts: LlmAttempt[] = [
      { profileId: target.profileId, ok: false, elapsedMs: Date.now() - started, error: message.slice(0, 300) },
    ];
    recordAudit(layer, {
      ownerId: ownerId ?? null,
      feature,
      promptVersion,
      profileId: target.profileId,
      requestedProfileId: target.profileId,
      model: null,
      stream: true,
      ok: false,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source,
      elapsedMs: Date.now() - started,
      usage,
      degraded: [],
      attempts,
      error: message,
    });
    audited = true;
    if (opts.signal?.aborted) throw err;
    throw new Error(message);
  } finally {
    if (completed) {
      recordAudit(layer, {
        ownerId: ownerId ?? null,
        feature,
        promptVersion,
        profileId: target.profileId,
        requestedProfileId: target.profileId,
        model: target.model,
        stream: true,
        ok: true,
        fallbackUsed: false,
        shadow: false,
        shadowOf: null,
        source,
        elapsedMs: Date.now() - started,
        usage,
        degraded: [],
        attempts: [{ profileId: target.profileId, ok: true, elapsedMs: Date.now() - started }],
        error: null,
      });
    } else if (!audited) {
      recordAudit(layer, {
        ownerId: ownerId ?? null,
        feature,
        promptVersion,
        profileId: target.profileId,
        requestedProfileId: target.profileId,
        model: target.model,
        stream: true,
        ok: false,
        fallbackUsed: false,
        shadow: false,
        shadowOf: null,
        source,
        elapsedMs: Date.now() - started,
        usage,
        degraded: [],
        attempts: [],
        error: opts.signal?.aborted ? '请求已取消（流式调用提前终止）' : '流式调用被调用方提前终止',
      });
    }
  }
}

/**
 * 流式对话补全：
 * - 只有"尚未向调用方输出任何 chunk"的失败才会自动降级到下一 profile；
 * - 已输出部分内容后上游中断则直接抛错（避免拼接两个模型的内容）；
 * - profile 未声明 stream 时退化为一次性返回完整内容（作为单帧 chunk），仍走校验/降级；
 * - 影子仍以非流式并行执行，只写审计。
 */
export async function* chatCompletionStream(
  messages: ChatMessage[],
  opts: LlmStreamOptions = {},
): AsyncGenerator<LlmStreamChunk> {
  const layer = getLlmLayer();
  const started = Date.now();
  const feature = inferFeature(messages, opts);
  const promptVersion = resolvePromptVersion(layer, feature, opts.promptVersion);

  const direct = resolveDirectTarget(layer, opts);
  if (direct) {
    yield* directChatCompletionStream(layer, direct.target, direct.source, feature, promptVersion, messages, opts, opts.ownerId, started);
    return;
  }

  const imageRequired = messagesHaveImage(messages);
  const route = selectLlmCandidates(feature, layer, opts.profileOverride ? { profileOverride: opts.profileOverride } : {});
  const requestedId = route.requestedProfileId ?? route.chosenProfileId;
  startShadow({
    layer,
    feature,
    promptVersion,
    messages,
    opts,
    primaryProfileId: route.chosenProfileId,
    ownerId: opts.ownerId,
    imageRequired,
  });

  const secrets = collectSecrets(layer);
  const attempts: LlmAttempt[] = [];
  let lastError: unknown = null;
  let lastProfileId = route.chosenProfileId ?? 'none';
  let currentProfileId = route.chosenProfileId ?? 'none';
  let currentUsage: LlmUsage | null = null;
  let audited = false;

  if (layer.profiles.size === 0) {
    throw new Error('未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL');
  }
  if (route.candidates.length === 0) {
    const message = opts.profileOverride
      ? `指定的模型配置不可用：${opts.profileOverride}`
      : '没有可用的 LLM profile（全部被禁用或未配置完整）';
    recordAudit(layer, {
      ownerId: opts.ownerId ?? null,
      feature,
      promptVersion,
      profileId: route.chosenProfileId ?? 'none',
      requestedProfileId: requestedId,
      model: null,
      stream: true,
      ok: false,
      fallbackUsed: false,
      shadow: false,
      shadowOf: null,
      source: 'profile',
      elapsedMs: Date.now() - started,
      usage: null,
      degraded: [],
      attempts: [],
      error: message,
    });
    throw new Error(message);
  }

  try {
    for (const id of route.candidates) {
      const profile = layer.profiles.get(id);
      if (!profile) continue;
      lastProfileId = id;
      currentProfileId = id;
      currentUsage = null;
      let emitted = false;
      const caps = getEffectiveCapabilities(profile, layer.state.probes[id]);
      const t0 = Date.now();
      const degraded: string[] = [];

      if (imageRequired && !caps.vision) {
        const message = `profile ${id} 不支持视觉（vision），已跳过`;
        attempts.push({ profileId: id, ok: false, elapsedMs: 0, error: message });
        lastError = new Error(message);
        continue;
      }
      const tokenEstimate = estimateMessagesTokens(messages);
      if (tokenEstimate > caps.maxContext) {
        const message = `prompt 约 ${tokenEstimate} tokens，超过 profile ${id} 的 maxContext（${caps.maxContext}）`;
        attempts.push({ profileId: id, ok: false, elapsedMs: 0, error: message });
        lastError = new Error(message);
        continue;
     }

      const eff = buildEffectiveOptions(caps, opts);
      degraded.push(...eff.degraded);
      const fallbackUsed = attemptIsFallback(route, id);

      if (!caps.stream) {
        // 不支持流式的 profile：一次性取回完整结果，按单帧流输出（仍可校验 + 降级）
        try {
          const res = await rawChatCompletion(profileTarget(profile), messages, eff.opts);
          validateResult(res, opts);
          const reason = 'stream 不被支持，已退化为一次性返回';
          const effectiveDegraded = [...degraded, reason];
          attempts.push({ profileId: id, ok: true, elapsedMs: Date.now() - t0, degraded: effectiveDegraded });
          currentUsage = res.usage;
          emitted = true;
          if (res.reasoningContent) yield { reasoning: res.reasoningContent };
          yield { delta: res.content };
          if (res.toolCalls && res.toolCalls.length > 0) yield { toolCalls: res.toolCalls };
          if (res.usage) yield { usage: res.usage };
          recordAudit(layer, {
            ownerId: opts.ownerId ?? null,
            feature,
            promptVersion,
            profileId: id,
            requestedProfileId: requestedId,
            model: res.model,
            stream: true,
            ok: true,
            fallbackUsed,
            shadow: false,
            shadowOf: null,
            source: 'profile',
            elapsedMs: Date.now() - started,
            usage: res.usage,
            degraded: effectiveDegraded,
            attempts: [...attempts],
            error: null,
          });
          audited = true;
          return;
        } catch (err) {
          const message = sanitizeError(err, secrets);
          attempts.push({ profileId: id, ok: false, elapsedMs: Date.now() - t0, error: message.slice(0, 300) });
          lastError = new Error(message);
          continue;
        }
      }

      try {
        for await (const chunk of rawChatCompletionStream(profileTarget(profile), messages, eff.opts)) {
          emitted = true;
          if (chunk.usage) currentUsage = chunk.usage;
          yield chunk;
        }
        attempts.push({ profileId: id, ok: true, elapsedMs: Date.now() - t0, ...(degraded.length ? { degraded } : {}) });
        recordAudit(layer, {
          ownerId: opts.ownerId ?? null,
          feature,
          promptVersion,
          profileId: id,
          requestedProfileId: requestedId,
          model: profile.model,
          stream: true,
          ok: true,
          fallbackUsed,
          shadow: false,
          shadowOf: null,
          source: 'profile',
          elapsedMs: Date.now() - started,
          usage: currentUsage,
          degraded,
          attempts: [...attempts],
          error: null,
        });
        audited = true;
        return;
      } catch (err) {
        if (opts.signal?.aborted) {
          recordAudit(layer, {
            ownerId: opts.ownerId ?? null,
            feature,
            promptVersion,
            profileId: id,
            requestedProfileId: requestedId,
            model: profile.model,
            stream: true,
            ok: false,
            fallbackUsed,
            shadow: false,
            shadowOf: null,
            source: 'profile',
            elapsedMs: Date.now() - started,
            usage: currentUsage,
            degraded,
            attempts: [...attempts],
            error: '请求已取消（流式调用提前终止）',
          });
          audited = true;
          throw err;
        }
        const message = sanitizeError(err, secrets);
        attempts.push({ profileId: id, ok: false, elapsedMs: Date.now() - t0, error: message.slice(0, 300) });
        lastError = new Error(message);
        if (emitted) {
          // 已经向客户端输出过内容：不能静默换模型拼接
          const partialError = new Error(`LLM 流式输出中断（${id}，已输出部分内容，不再降级）：${message}`);
          recordAudit(layer, {
            ownerId: opts.ownerId ?? null,
            feature,
            promptVersion,
            profileId: id,
            requestedProfileId: requestedId,
            model: profile.model,
            stream: true,
            ok: false,
            fallbackUsed,
            shadow: false,
            shadowOf: null,
            source: 'profile',
            elapsedMs: Date.now() - started,
            usage: currentUsage,
            degraded,
            attempts: [...attempts],
            error: partialError.message,
          });
          audited = true;
          throw partialError;
        }
        // 未输出任何内容 → 自动降级下一候选
      }
    }

    const finalError = composeFinalError(lastError, attempts, imageRequired);
    recordAudit(layer, {
      ownerId: opts.ownerId ?? null,
      feature,
      promptVersion,
      profileId: lastProfileId,
      requestedProfileId: requestedId,
      model: null,
      stream: true,
      ok: false,
      fallbackUsed: route.candidates.length > 1,
      shadow: false,
      shadowOf: null,
      source: 'profile',
      elapsedMs: Date.now() - started,
      usage: null,
      degraded: [],
      attempts: [...attempts],
      error: finalError.message,
    });
    audited = true;
    throw finalError;
  } finally {
    if (!audited) {
      // 调用方提前 break/return（客户端断开等）
      recordAudit(layer, {
        ownerId: opts.ownerId ?? null,
        feature,
        promptVersion,
        profileId: currentProfileId,
        requestedProfileId: requestedId,
        model: null,
        stream: true,
        ok: false,
        fallbackUsed: currentProfileId !== route.chosenProfileId,
        shadow: false,
        shadowOf: null,
        source: 'profile',
        elapsedMs: Date.now() - started,
        usage: currentUsage,
        degraded: [],
        attempts: [...attempts],
        error: opts.signal?.aborted ? '请求已取消（流式调用提前终止）' : '流式调用被调用方提前终止',
      });
    }
  }
}

export type LlmRouteDescription = {
  feature: string;
  /** 显式路由（含别名）命中的 profile；未配置路由时为 null（默认 main） */
  configuredProfileId: string | null;
  /** 基础首选 profile（不含灰度随机；取可用候选第一个） */
  profileId: string;
  gray: PersistedGrayConfig | null;
  shadow: string | null;
  fallbackExtra: string[];
  fallbackOrder: string[];
  promptVersion: string;
  /** 当前可用候选链（按尝试顺序） */
  chain: string[];
};

/** 管理展示用：某 feature 的当前路由描述（不做灰度随机） */
export function describeLlmRoute(feature: string, layer: LlmLayer = getLlmLayer()): LlmRouteDescription {
  const state = layer.state;
  const keys = featureLookupKeys(feature);
  const selection = selectLlmCandidates(feature, layer, { ignoreGray: true });
  let configuredProfileId: string | null = null;
  let gray: PersistedGrayConfig | null = null;
  let shadow: string | null = null;
  let fallbackExtra: string[] = [];
  for (const key of keys) {
    const routed = state.routes[key];
    if (routed) {
      configuredProfileId = routed;
      break;
    }
  }
  for (const key of keys) {
    const cfg = state.gray[key];
    if (cfg) {
      gray = { ...cfg };
      break;
    }
  }
  for (const key of keys) {
    const shadowId = state.shadow[key];
    if (shadowId) {
      shadow = shadowId;
      break;
    }
  }
  for (const key of keys) {
    const list = state.fallbacks[key];
    if (list && list.length > 0) {
      fallbackExtra = [...list];
      break;
    }
  }
  return {
    feature,
    configuredProfileId,
    profileId: selection.chosenProfileId ?? 'main',
    gray,
    shadow,
    fallbackExtra,
    fallbackOrder: [...state.fallbackOrder],
    promptVersion: resolvePromptVersion(layer, feature),
    chain: selection.candidates,
  };
}

/** 供调用方按模型能力分配历史窗口：基于该 feature 首选可用 profile 的 maxContext */
export function getFeatureContextBudget(
  feature: string,
  layer: LlmLayer = getLlmLayer(),
  profileOverride?: string,
): { feature: string; profileId: string | null; maxContext: number; maxMessages: number; charBudget: number } {
  const selection = selectLlmCandidates(feature, layer, profileOverride ? { profileOverride } : {});
  const firstId = selection.candidates[0] ?? selection.chosenProfileId;
  const profile = firstId ? layer.profiles.get(firstId) : undefined;
  const maxContext = profile ? getEffectiveCapabilities(profile, layer.state.probes[profile.id]).maxContext : DEFAULT_MAX_CONTEXT;
  const maxMessages = Math.max(16, Math.min(48, Math.floor(maxContext / 4000)));
  const charBudget = Math.max(5000, Math.min(30000, Math.floor((maxContext - 4000) * 2)));
  return { feature, profileId: profile?.id ?? null, maxContext, maxMessages, charBudget };
}

/** 管理端总览（全部脱敏：profile 的 apiKey 只以 key_masked 出现；base_url 去 userinfo/敏感 query） */
export function getLlmOverview(layer: LlmLayer = getLlmLayer()): Record<string, unknown> {
  const state = layer.state;
  const features: string[] = [...KNOWN_FEATURES];
  for (const map of [state.routes, state.gray, state.shadow, state.fallbacks]) {
    for (const key of Object.keys(map)) {
      if (!features.includes(key)) features.push(key);
    }
  }
  return {
    version: state.version,
    updated_at: state.updatedAt,
    persistence: {
      enabled: layer.persistenceEnabled,
      loaded_from_store: layer.loadedFromStore,
      last_save_ok: layer.lastSaveOk,
      store_table: layer.persistenceEnabled ? 'llm_runtime_state' : null,
    },
    profiles: [...layer.profiles.values()].map((profile) =>
      buildPublicProfileView(profile, {
        enabled: !state.disabledProfiles.includes(profile.id),
        effective: getEffectiveCapabilities(profile, state.probes[profile.id]),
        probe: state.probes[profile.id] ?? null,
      }),
    ),
    routes: { ...state.routes },
    gray: { ...state.gray },
    shadow: { ...state.shadow },
    fallbacks: Object.fromEntries(Object.entries(state.fallbacks).map(([k, v]) => [k, [...v]])),
    fallback_order: [...state.fallbackOrder],
    disabled_profiles: [...state.disabledProfiles],
    env_defaults: {
      routes: { ...layer.envDefaults.routes },
      shadow: { ...layer.envDefaults.shadow },
      gray: { ...layer.envDefaults.gray },
      fallback_order: [...layer.envDefaults.fallbackOrder],
    },
    prompt_version: { default: layer.defaultPromptVersion, map: { ...layer.promptVersions } },
    features: features.map((feature) => ({
      ...describeLlmRoute(feature, layer),
      known: (KNOWN_FEATURES as readonly string[]).includes(feature),
    })),
    audit: {
      buffer_size: layer.auditBuffer.length,
      table: layer.persistenceEnabled ? 'llm_call_audit' : null,
    },
  };
}

export { DEFAULT_MAX_CONTEXT };
