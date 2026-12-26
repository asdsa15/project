/**
 * Profile 注册表：从环境变量解析多模型 profile、能力矩阵与 feature 别名/映射。
 * - 旧 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL 自动映射为缺省 profile `main`；
 * - 只在 `main` 缺字段时才回退旧变量，因此 LLM_PROFILES 里显式配置的 main 仍然优先且可覆盖旧值；
 * - 不读取、不打印任何 key 明文。
 */
import { maskKey, redactUrl } from './redact.js';
import type {
  LlmCapabilities,
  LlmDeclaredCapabilities,
  LlmProbeRecord,
  LlmProfile,
  PersistedGrayConfig,
} from './types.js';

export type EnvRecord = Record<string, string | undefined>;

export const DEFAULT_MAX_CONTEXT = 128_000;
/** §4.1：无实测探针结果时的保守短档安全上限（注册表估值不能自动打开长档） */
export const UNVERIFIED_SAFE_CONTEXT_LIMIT = 32_000;
export const DEFAULT_OUTPUT_RESERVE = 4_096;
export const RESERVED_PROFILE_IDS = ['member-byok', 'custom-credentials'] as const;

export type RuntimeContextLimitInput = {
  businessLimit: number;
  verifiedSafeCapacity?: number | null;
  accountLimit?: number | null;
  outputReserve?: number;
};

/**
 * §4.1 运行时有效上下文上限：
 * 取 业务上限、已验证安全容量扣除输出预留、账户限制 三者中的最小可用值。
 * 无实测（verifiedSafeCapacity 为空或 ≤0）时，固定回落到经回归的短档安全上限，关闭长档。
 */
export function resolveSafeRuntimeContextLimit(input: RuntimeContextLimitInput): {
  effectiveLimit: number;
  verified: boolean;
  longTierAllowed: boolean;
} {
  const reserve = Math.max(512, Math.floor(input.outputReserve ?? DEFAULT_OUTPUT_RESERVE));
  const biz = Math.max(1024, Math.floor(input.businessLimit));
  const hasVerified = typeof input.verifiedSafeCapacity === 'number' && Number.isFinite(input.verifiedSafeCapacity) && input.verifiedSafeCapacity > reserve;
  const verifiedUsable = hasVerified ? Math.floor(input.verifiedSafeCapacity! - reserve) : UNVERIFIED_SAFE_CONTEXT_LIMIT;
  const candidates = [biz, verifiedUsable];
  if (typeof input.accountLimit === 'number' && Number.isFinite(input.accountLimit) && input.accountLimit > 0) {
    candidates.push(Math.floor(input.accountLimit));
  }
  const effectiveLimit = Math.max(1024, Math.min(...candidates));
  return {
    effectiveLimit,
    verified: hasVerified,
    longTierAllowed: hasVerified && effectiveLimit > UNVERIFIED_SAFE_CONTEXT_LIMIT,
  };
}

/** 按已知模型名推断默认上下文上限与最大输出（未显式配置 MAX_CONTEXT 时生效）。 */
export function inferModelMaxContext(model: string): number {
  const m = model.trim().toLowerCase();
  if (!m) return DEFAULT_MAX_CONTEXT;
  // 商汤日日新 6.9 Flash / 6.9 系列：1M 上下文（最大输出 384K），非 128K
  if (/sensenova[-_ ]?6\.9|sensechat[-_ ]?6\.9/.test(m)) return 1_000_000;
  // 商汤日日新 6.8 系列：1M 上下文（最大输出 128K）
  if (/sensenova[-_ ]?6\.8/.test(m)) return 1_000_000;
  // Gemini 1.5 / 2.x / 3.x 1M 上下文模型
  if (/gemini[-_ ]?(1\.5|2\.|3\.)/.test(m)) return 1_000_000;
  // Claude 3.x / 4.x 200K 上下文
  if (/claude[-_ ]?(3|4)/.test(m)) return 200_000;
  return DEFAULT_MAX_CONTEXT;
}

const PROFILE_ID_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/;
const FEATURE_KEY_RE = /^[a-z0-9][a-z0-9_.-]{0,63}$/;

/** 管理端总览展示的已知 feature（未知 feature 仍可被路由，只是不在列表里预展） */
export const KNOWN_FEATURES = [
  'chat',
  'plan',
  'vision',
  'recognize',
  'report',
  'summary',
  'briefing',
  'weekly',
  'monthly',
  'form-image',
  'payment-image',
  'course-image',
  'kitchen-match',
  'test',
] as const;

/**
 * feature 别名：未单独配置某 feature 时按顺序尝试，最后兜底 default / main。
 * 例如只写了 FEATURE_MODEL_MAP=vision:vision 时，form-image/payment-image/course-image/recognize 都会落 vision。
 */
export const FEATURE_ALIASES: Record<string, readonly string[]> = {
  'form-image': ['recognize', 'vision'],
  'payment-image': ['recognize', 'vision'],
  'course-image': ['recognize', 'vision'],
  recognize: ['vision'],
  vision: ['recognize'],
  weekly: ['report', 'summary'],
  monthly: ['report', 'summary'],
  briefing: ['report', 'summary'],
  report: ['summary'],
  'kitchen-match': ['summary', 'report'],
  summary: ['report'],
};

function logWarn(message: string): void {
  if (process.env.NODE_ENV === 'test' || process.env.LOG_LEVEL === 'error') return;
  console.warn(`[llm] ${message}`);
}

export function normalizeProfileId(raw: string): string {
  return String(raw ?? '').trim().toLowerCase();
}

export function isValidProfileId(raw: string): boolean {
  return PROFILE_ID_RE.test(String(raw ?? '').trim());
}

export function isReservedProfileId(normalized: string): boolean {
  return (RESERVED_PROFILE_IDS as readonly string[]).includes(normalized);
}

export function normalizeFeatureKey(raw: string): string {
  return String(raw ?? '').trim().toLowerCase();
}

export function isValidFeatureKey(normalized: string): boolean {
  return FEATURE_KEY_RE.test(normalized);
}

/** feature 查找键：自身 → 别名链 → default */
export function featureLookupKeys(feature: string): string[] {
  const f = normalizeFeatureKey(feature) || 'chat';
  const keys: string[] = [f];
  for (const alias of FEATURE_ALIASES[f] ?? []) {
    if (!keys.includes(alias)) keys.push(alias);
  }
  if (!keys.includes('default')) keys.push('default');
  return keys;
}

function parseOptionalBool(raw: string | undefined): boolean | undefined {
  if (raw === undefined) return undefined;
  const v = raw.trim().toLowerCase();
  if (['1', 'true', 'yes', 'on'].includes(v)) return true;
  if (['0', 'false', 'no', 'off'].includes(v)) return false;
  return undefined;
}

function parsePositiveInt(raw: string | undefined): number | undefined {
  if (raw === undefined) return undefined;
  const n = Number(raw.trim());
  if (!Number.isFinite(n) || n <= 0) return undefined;
  return Math.floor(n);
}

/** 逗号分隔的 profile id 列表（去重、小写、忽略非法与保留名） */
export function parseProfileIdList(raw: string | undefined): string[] {
  const out: string[] = [];
  for (const token of String(raw ?? '').split(',')) {
    const trimmed = token.trim();
    if (!trimmed) continue;
    if (!isValidProfileId(trimmed)) {
      logWarn(`忽略非法 profile id：${trimmed.slice(0, 32)}`);
      continue;
    }
    const id = normalizeProfileId(trimmed);
    if (isReservedProfileId(id)) {
      logWarn(`忽略保留 profile id：${id}`);
      continue;
    }
    if (!out.includes(id)) out.push(id);
  }
  return out;
}

/** `feature:profile,feature2:profile2` → 路由表（feature 小写；profile 规范化；忽略非法/保留项） */
export function parseFeatureMap(raw: string | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  for (const item of String(raw ?? '').split(',')) {
    const entry = item.trim();
    if (!entry) continue;
    const idx = entry.indexOf(':');
    if (idx <= 0) {
      logWarn(`忽略非法映射项：${entry.slice(0, 48)}`);
      continue;
    }
    const feature = normalizeFeatureKey(entry.slice(0, idx));
    const profile = normalizeProfileId(entry.slice(idx + 1));
    if (!isValidFeatureKey(feature) || !isValidProfileId(profile) || isReservedProfileId(profile)) {
      logWarn(`忽略非法映射项：${entry.slice(0, 48)}`);
      continue;
    }
    out[feature] = profile;
  }
  return out;
}

/** `feature:profile:percent,...` → 灰度初始配置（percent 0-100，非法项忽略） */
export function parseGrayMap(raw: string | undefined): Record<string, PersistedGrayConfig> {
  const out: Record<string, PersistedGrayConfig> = {};
  for (const item of String(raw ?? '').split(',')) {
    const entry = item.trim();
    if (!entry) continue;
    const parts = entry.split(':');
    if (parts.length !== 3) {
      logWarn(`忽略非法灰度项：${entry.slice(0, 48)}`);
      continue;
    }
    const feature = normalizeFeatureKey(parts[0]!);
    const profile = normalizeProfileId(parts[1]!);
    const percent = Number(parts[2]!);
    if (
      !isValidFeatureKey(feature) ||
      !isValidProfileId(profile) ||
      isReservedProfileId(profile) ||
      !Number.isFinite(percent) ||
      percent < 0 ||
      percent > 100
    ) {
      logWarn(`忽略非法灰度项：${entry.slice(0, 48)}`);
      continue;
    }
    out[feature] = { profile, percent };
  }
  return out;
}

/** `feature:version,feature2:version2` → 各 feature 的提示词版本 */
export function parsePromptVersionMap(raw: string | undefined): Record<string, string> {
  const out: Record<string, string> = {};
  for (const item of String(raw ?? '').split(',')) {
    const entry = item.trim();
    if (!entry) continue;
    const idx = entry.indexOf(':');
    if (idx <= 0) continue;
    const feature = normalizeFeatureKey(entry.slice(0, idx));
    const version = entry.slice(idx + 1).trim();
    if (!version) continue;
    out[feature] = version.slice(0, 64);
  }
  return out;
}

function envNameCandidates(id: string, original?: string): string[] {
  const bases = [original, id, original?.toUpperCase(), id.toUpperCase(), id.toUpperCase().replace(/[^A-Z0-9]/g, '_')];
  const out: string[] = [];
  for (const base of bases) {
    if (base && !out.includes(base)) out.push(base);
  }
  return out;
}

/** 读取 `LLM_PROFILE_<id>_<FIELD>`（兼容原样、大写、连字符转下划线三种写法） */
export function readProfileVar(source: EnvRecord, id: string, field: string, original?: string): string | undefined {
  for (const base of envNameCandidates(id, original)) {
    const raw = source[`LLM_PROFILE_${base}_${field}`];
    if (raw !== undefined && raw.trim() !== '') return raw.trim();
  }
  return undefined;
}

type ExplicitProfileFields = {
  baseUrl?: string;
  apiKey?: string;
  model?: string;
  tools?: boolean;
  vision?: boolean;
  jsonMode?: boolean;
  stream?: boolean;
  maxContext?: number;
};

export function readExplicitProfileFields(source: EnvRecord, id: string, original?: string): ExplicitProfileFields {
  const fields: ExplicitProfileFields = {};
  const baseUrl = readProfileVar(source, id, 'BASE_URL', original);
  const apiKey = readProfileVar(source, id, 'API_KEY', original);
  const model = readProfileVar(source, id, 'MODEL', original);
  const tools = parseOptionalBool(readProfileVar(source, id, 'TOOLS', original));
  const vision = parseOptionalBool(readProfileVar(source, id, 'VISION', original));
  const jsonMode = parseOptionalBool(readProfileVar(source, id, 'JSON_MODE', original));
  const stream = parseOptionalBool(readProfileVar(source, id, 'STREAM', original));
  const maxContext = parsePositiveInt(readProfileVar(source, id, 'MAX_CONTEXT', original));
  if (baseUrl !== undefined) fields.baseUrl = baseUrl;
  if (apiKey !== undefined) fields.apiKey = apiKey;
  if (model !== undefined) fields.model = model;
  if (tools !== undefined) fields.tools = tools;
  if (vision !== undefined) fields.vision = vision;
  if (jsonMode !== undefined) fields.jsonMode = jsonMode;
  if (stream !== undefined) fields.stream = stream;
  if (maxContext !== undefined) fields.maxContext = maxContext;
  return fields;
}

export type LegacyMainVars = { apiKey?: string; baseUrl?: string; model?: string };

function cleanLegacy(value: string | undefined): string {
  return String(value ?? '').trim();
}

/**
 * 从 env 构建 profile 注册表。
 * `legacy` 可显式传入旧 LLM_* 三元组（缺省取 source 里的 LLM_API_KEY/LLM_BASE_URL/LLM_MODEL）。
 */
export function buildProfilesFromEnv(source: EnvRecord, legacy?: LegacyMainVars): Map<string, LlmProfile> {
  const legacyMain: LegacyMainVars = {
    apiKey: cleanLegacy(legacy?.apiKey ?? source['LLM_API_KEY']),
    baseUrl: cleanLegacy(legacy?.baseUrl ?? source['LLM_BASE_URL']),
    model: cleanLegacy(legacy?.model ?? source['LLM_MODEL']),
  };

  const declared: Array<{ id: string; original: string }> = [];
  for (const token of String(source['LLM_PROFILES'] ?? '').split(',')) {
    const trimmed = token.trim();
    if (!trimmed) continue;
    if (!isValidProfileId(trimmed)) {
      logWarn(`忽略非法 profile id：${trimmed.slice(0, 32)}`);
      continue;
    }
    const id = normalizeProfileId(trimmed);
    if (isReservedProfileId(id)) {
      logWarn(`忽略保留 profile id：${id}`);
      continue;
    }
    if (!declared.some((d) => d.id === id)) declared.push({ id, original: trimmed });
  }

  const hasMain = declared.some((d) => d.id === 'main');
  if (!hasMain) {
    const mainExplicit = readExplicitProfileFields(source, 'main');
    const hasLegacy = Boolean(legacyMain.apiKey || legacyMain.baseUrl || legacyMain.model);
    const hasExplicit = Boolean(mainExplicit.baseUrl || mainExplicit.apiKey || mainExplicit.model || mainExplicit.tools !== undefined || mainExplicit.vision !== undefined || mainExplicit.jsonMode !== undefined || mainExplicit.stream !== undefined || mainExplicit.maxContext !== undefined);
    if (hasLegacy || hasExplicit) declared.unshift({ id: 'main', original: 'main' });
  }

  const profiles = new Map<string, LlmProfile>();
  for (const { id, original } of declared) {
    const explicit = readExplicitProfileFields(source, id, original);
    const isMain = id === 'main';
    const baseUrl = explicit.baseUrl ?? (isMain ? legacyMain.baseUrl : undefined) ?? '';
    const apiKey = explicit.apiKey ?? (isMain ? legacyMain.apiKey : undefined) ?? '';
    const model = explicit.model ?? (isMain ? legacyMain.model : undefined) ?? '';
    const fromLegacy =
      isMain &&
      ((explicit.baseUrl === undefined && legacyMain.baseUrl !== '') ||
        (explicit.apiKey === undefined && legacyMain.apiKey !== '') ||
        (explicit.model === undefined && legacyMain.model !== ''));

    const inferredMaxContext = inferModelMaxContext(model);
    const capabilities: LlmCapabilities = {
      tools: explicit.tools ?? true,
      vision: explicit.vision ?? true,
      jsonMode: explicit.jsonMode ?? true,
      stream: explicit.stream ?? true,
      maxContext: explicit.maxContext ?? inferredMaxContext,
    };
    const declaredCaps: LlmDeclaredCapabilities = { maxContext: explicit.maxContext ?? inferredMaxContext };
    if (explicit.tools !== undefined) declaredCaps.tools = explicit.tools;
    if (explicit.vision !== undefined) declaredCaps.vision = explicit.vision;
    if (explicit.jsonMode !== undefined) declaredCaps.jsonMode = explicit.jsonMode;
    if (explicit.stream !== undefined) declaredCaps.stream = explicit.stream;

    profiles.set(id, {
      id,
      baseUrl,
      apiKey,
      model,
      configured: Boolean(baseUrl && apiKey && model),
      capabilities,
      declared: declaredCaps,
      fromLegacy,
    });
  }
  return profiles;
}

export function findProfile(profiles: Map<string, LlmProfile>, id: string | undefined | null): LlmProfile | undefined {
  if (!id) return undefined;
  return profiles.get(normalizeProfileId(id));
}

/**
 * 有效能力 = 声明能力 AND 最近一次探测能力（探测为 false 才覆盖；声明为 false 始终生效）。
 * maxContext 只来自声明/默认值。
 */
export function getEffectiveCapabilities(profile: LlmProfile, probe?: LlmProbeRecord | null): LlmCapabilities {
  const probeCaps = probe?.capabilities ?? {};
  const supported = (key: 'tools' | 'vision' | 'jsonMode' | 'stream'): boolean =>
    profile.capabilities[key] && probeCaps[key] !== false;
  return {
    tools: supported('tools'),
    vision: supported('vision'),
    jsonMode: supported('jsonMode'),
    stream: supported('stream'),
    maxContext: profile.capabilities.maxContext,
  };
}

/** 旧 LLM_* 语义对应的主 profile（无视 disabled）：用于成员 BYOK 缺省 base_url/model 与服务端兜底 */
export function getLegacyMainProfile(profiles: Map<string, LlmProfile>): LlmProfile | undefined {
  const main = profiles.get('main');
  if (main && (main.baseUrl || main.model || main.apiKey)) return main;
  for (const profile of profiles.values()) {
    if (profile.configured) return profile;
  }
  return main;
}

/** 当前可用于服务端调用的主 profile：优先 main，其次任意已配置且未禁用的 profile */
export function getPrimaryServerProfile(
  profiles: Map<string, LlmProfile>,
  disabledProfiles: readonly string[] = [],
): LlmProfile | undefined {
  const main = profiles.get('main');
  if (main && main.configured && !disabledProfiles.includes(main.id)) return main;
  for (const profile of profiles.values()) {
    if (profile.configured && !disabledProfiles.includes(profile.id)) return profile;
  }
  return undefined;
}

export type PublicProfileView = {
  id: string;
  model: string;
  base_url: string;
  key_masked: string;
  configured: boolean;
  enabled: boolean;
  from_legacy: boolean;
  capabilities: LlmCapabilities;
  declared: LlmDeclaredCapabilities;
  probe: LlmProbeRecord | null;
};

/** 管理端脱敏视图：永远不包含 apiKey/baseUrl 的 userinfo/query 凭据 */
export function buildPublicProfileView(
  profile: LlmProfile,
  opts: { enabled: boolean; effective: LlmCapabilities; probe?: LlmProbeRecord | null },
): PublicProfileView {
  return {
    id: profile.id,
    model: profile.model,
    base_url: redactUrl(profile.baseUrl),
    key_masked: maskKey(profile.apiKey),
    configured: profile.configured,
    enabled: opts.enabled,
    from_legacy: profile.fromLegacy,
    capabilities: { ...opts.effective },
    declared: { ...profile.declared },
    probe: opts.probe ? { ...opts.probe } : null,
  };
}
