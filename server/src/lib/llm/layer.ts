/**
 * LLM 运行时层：profile 注册表 + 路由状态（env 初始值 / DB 持久化 / 内存热更）+ 审计记录。
 * 热更只改内存状态并尽力落库，所有读取方每次调用都拿最新 layer.state，因此无需重启即可生效/回滚。
 */
import { nowIso } from '../../db/index.js';
import { env } from '../../config.js';
import { probeProfile } from './probe.js';
import { redactSecrets } from './redact.js';
import {
  buildProfilesFromEnv,
  featureLookupKeys,
  findProfile,
  isValidFeatureKey,
  normalizeFeatureKey,
  normalizeProfileId,
  parseFeatureMap,
  parseGrayMap,
  parseProfileIdList,
  parsePromptVersionMap,
  isValidProfileId,
  isReservedProfileId,
} from './registry.js';
import type { EnvRecord } from './registry.js';
import { DbLlmStateStore, MemoryLlmStateStore } from './store.js';
import type {
  LlmAuditRecord,
  LlmLayer,
  LlmLayerEnvDefaults,
  LlmProbeCapabilities,
  LlmProbeRecord,
  LlmProfile,
  LlmRouteState,
  LlmRuntimePatch,
  LlmStateStore,
  PersistedGrayConfig,
} from './types.js';

const AUDIT_BUFFER_LIMIT = 500;
const MAX_FEATURE_MAP_ENTRIES = 128;

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function cloneGray(gray: Record<string, PersistedGrayConfig>): Record<string, PersistedGrayConfig> {
  const out: Record<string, PersistedGrayConfig> = {};
  for (const [k, v] of Object.entries(gray)) out[k] = { profile: v.profile, percent: v.percent };
  return out;
}

function cloneFallbacks(fallbacks: Record<string, string[]>): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  for (const [k, v] of Object.entries(fallbacks)) out[k] = [...v];
  return out;
}

function cloneState(state: LlmRouteState): LlmRouteState {
  return {
    version: state.version,
    updatedAt: state.updatedAt,
    routes: { ...state.routes },
    fallbacks: cloneFallbacks(state.fallbacks),
    fallbackOrder: [...state.fallbackOrder],
    disabledProfiles: [...state.disabledProfiles],
    gray: cloneGray(state.gray),
    shadow: { ...state.shadow },
    probes: { ...state.probes },
  };
}

export class LlmConfigError extends Error {
  readonly code: string;
  readonly statusCode = 400;
  constructor(message: string, code = 'invalid_llm_config') {
    super(message);
    this.name = 'LlmConfigError';
    this.code = code;
  }
}

/** 从当前 process.env 读取初始值（只保留已注册 profile 的引用；环境里无效引用忽略并告警由 registry 处理） */
function readEnvDefaults(source: EnvRecord, profiles: Map<string, LlmProfile>): LlmLayerEnvDefaults {
  const keep = (map: Record<string, string>): Record<string, string> => {
    const out: Record<string, string> = {};
    for (const [feature, profileId] of Object.entries(map)) {
      if (profiles.has(profileId)) out[feature] = profileId;
    }
    return out;
  };
  const routes = keep(parseFeatureMap(source['FEATURE_MODEL_MAP']));
  const shadow = keep(parseFeatureMap(source['LLM_SHADOW_MAP']));
  const gray: Record<string, PersistedGrayConfig> = {};
  for (const [feature, cfg] of Object.entries(parseGrayMap(source['LLM_GRAY_MAP']))) {
    if (profiles.has(cfg.profile)) gray[feature] = { ...cfg };
  }
  const fallbackOrder = parseProfileIdList(source['LLM_FALLBACK_ORDER']).filter((id) => profiles.has(id));
  return { routes, shadow, gray, fallbackOrder };
}

function buildInitialState(defaults: LlmLayerEnvDefaults): LlmRouteState {
  return {
    version: 1,
    updatedAt: nowIso(),
    routes: { ...defaults.routes },
    fallbacks: {},
    fallbackOrder: [...defaults.fallbackOrder],
    disabledProfiles: [],
    gray: cloneGray(defaults.gray),
    shadow: { ...defaults.shadow },
    probes: {},
  };
}

function sanitizeProbeRecord(raw: unknown, profile: LlmProfile): LlmProbeRecord | null {
  if (!isRecord(raw) || typeof raw['checkedAt'] !== 'string') return null;
  const rec: LlmProbeRecord = { reachable: raw['reachable'] === true, checkedAt: raw['checkedAt'] };
  if (typeof raw['latencyMs'] === 'number' && Number.isFinite(raw['latencyMs'])) rec.latencyMs = raw['latencyMs'];
  if (typeof raw['model'] === 'string' && raw['model']) rec.model = raw['model'];
  if (typeof raw['error'] === 'string' && raw['error']) {
    rec.error = redactSecrets(raw['error'], [profile.apiKey]).slice(0, 300);
  }
  if (isRecord(raw['capabilities'])) {
    const caps: LlmProbeCapabilities = {};
    for (const key of ['tools', 'vision', 'jsonMode', 'stream'] as const) {
      const value = raw['capabilities'][key];
      if (typeof value === 'boolean') caps[key] = value;
    }
    rec.capabilities = caps;
  }
  return rec;
}

/** 校验并规范化从 DB 读回的状态：未知 profile/非法 feature 被丢弃，绝不因坏数据让服务起不来 */
function sanitizeRouteState(raw: unknown, profiles: Map<string, LlmProfile>, defaults: LlmLayerEnvDefaults): LlmRouteState {
  const state = buildInitialState(defaults);
  if (!isRecord(raw)) return state;
  if (typeof raw['version'] === 'number' && Number.isFinite(raw['version']) && raw['version'] >= 1) {
    state.version = Math.floor(raw['version']);
  }
  if (typeof raw['updatedAt'] === 'string' && raw['updatedAt']) state.updatedAt = raw['updatedAt'];
  state.routes = {};
  if (isRecord(raw['routes'])) {
    for (const [featureRaw, profileRaw] of Object.entries(raw['routes'])) {
      if (Object.keys(state.routes).length >= MAX_FEATURE_MAP_ENTRIES) break;
      const feature = normalizeFeatureKey(featureRaw);
      const profile = findProfile(profiles, typeof profileRaw === 'string' ? profileRaw : undefined);
      if (isValidFeatureKey(feature) && profile) state.routes[feature] = profile.id;
    }
  }
  state.fallbacks = {};
  if (isRecord(raw['fallbacks'])) {
    for (const [featureRaw, list] of Object.entries(raw['fallbacks'])) {
      const feature = normalizeFeatureKey(featureRaw);
      if (!isValidFeatureKey(feature) || !Array.isArray(list)) continue;
      const ids: string[] = [];
      for (const item of list) {
        const profile = findProfile(profiles, typeof item === 'string' ? item : undefined);
        if (profile && !ids.includes(profile.id)) ids.push(profile.id);
      }
      if (ids.length > 0) state.fallbacks[feature] = ids.slice(0, 16);
    }
  }
  state.fallbackOrder = [];
  if (Array.isArray(raw['fallbackOrder'])) {
    for (const item of raw['fallbackOrder']) {
      const profile = findProfile(profiles, typeof item === 'string' ? item : undefined);
      if (profile && !state.fallbackOrder.includes(profile.id)) state.fallbackOrder.push(profile.id);
    }
  }
  state.disabledProfiles = [];
  if (Array.isArray(raw['disabledProfiles'])) {
    for (const item of raw['disabledProfiles']) {
      const profile = findProfile(profiles, typeof item === 'string' ? item : undefined);
      if (profile && !state.disabledProfiles.includes(profile.id)) state.disabledProfiles.push(profile.id);
    }
  }
  state.gray = {};
  if (isRecord(raw['gray'])) {
    for (const [featureRaw, cfgRaw] of Object.entries(raw['gray'])) {
      const feature = normalizeFeatureKey(featureRaw);
      if (!isValidFeatureKey(feature) || !isRecord(cfgRaw)) continue;
      const profile = findProfile(profiles, typeof cfgRaw['profile'] === 'string' ? cfgRaw['profile'] : undefined);
      const percent = cfgRaw['percent'];
      if (!profile || typeof percent !== 'number' || !Number.isFinite(percent) || percent < 0 || percent > 100) continue;
      state.gray[feature] = { profile: profile.id, percent };
    }
  }
  state.shadow = {};
  if (isRecord(raw['shadow'])) {
    for (const [featureRaw, profileRaw] of Object.entries(raw['shadow'])) {
      const feature = normalizeFeatureKey(featureRaw);
      const profile = findProfile(profiles, typeof profileRaw === 'string' ? profileRaw : undefined);
      if (isValidFeatureKey(feature) && profile) state.shadow[feature] = profile.id;
    }
  }
  state.probes = {};
  if (isRecord(raw['probes'])) {
    for (const [profileRaw, probeRaw] of Object.entries(raw['probes'])) {
      const profile = findProfile(profiles, profileRaw);
      if (!profile) continue;
      const rec = sanitizeProbeRecord(probeRaw, profile);
      if (rec) state.probes[profile.id] = rec;
    }
  }
  return state;
}

let currentLayer: LlmLayer | null = null;

/** 从当前环境重建 layer；默认尝试加载 DB 持久化状态（persist=0 时仅内存）。 */
export function reloadLlmLayer(options: { ignorePersisted?: boolean } = {}): LlmLayer {
  const source: EnvRecord = { ...process.env };
  const legacy = {
    apiKey: source['LLM_API_KEY'] ?? env.LLM_API_KEY,
    baseUrl: source['LLM_BASE_URL'] ?? env.LLM_BASE_URL,
    model: source['LLM_MODEL'] ?? env.LLM_MODEL,
  };
  const profiles = buildProfilesFromEnv(source, legacy);
  const envDefaults = readEnvDefaults(source, profiles);
  const persistRaw = (source['LLM_STATE_PERSIST'] ?? env.LLM_STATE_PERSIST ?? '1').trim().toLowerCase();
  const persistenceEnabled = !(persistRaw === '0' || persistRaw === 'false' || persistRaw === 'off');
  const store: LlmStateStore = persistenceEnabled ? new DbLlmStateStore() : new MemoryLlmStateStore();

  let loaded: LlmRouteState | null = null;
  if (persistenceEnabled && !options.ignorePersisted) {
    try {
      loaded = store.load();
    } catch {
      loaded = null;
    }
  }
  const state = loaded ? sanitizeRouteState(loaded, profiles, envDefaults) : buildInitialState(envDefaults);
  const defaultPromptVersion = (source['LLM_PROMPT_VERSION'] ?? env.LLM_PROMPT_VERSION ?? 'v1.6').trim() || 'v1.6';

  currentLayer = {
    profiles,
    state,
    store,
    persistenceEnabled,
    loadedFromStore: Boolean(loaded),
    lastSaveOk: Boolean(loaded),
    envDefaults,
    promptVersions: parsePromptVersionMap(source['LLM_PROMPT_VERSIONS']),
    defaultPromptVersion,
    auditBuffer: [],
    shadowTasks: new Set(),
    auditSeq: 0,
  };
  return currentLayer;
}

export function getLlmLayer(): LlmLayer {
  if (!currentLayer) return reloadLlmLayer();
  return currentLayer;
}

/** 仅测试使用：丢弃当前 layer，下次访问重新从 env/DB 构建 */
export function resetLlmLayerForTests(): void {
  currentLayer = null;
}

export function persistLlmLayer(layer: LlmLayer = getLlmLayer()): boolean {
  if (!layer.store) return false;
  let ok = false;
  try {
    ok = layer.store.save(cloneState(layer.state));
  } catch {
    ok = false;
  }
  layer.lastSaveOk = layer.persistenceEnabled ? ok : false;
  return ok;
}

function requireFeature(raw: unknown, label = 'feature'): string {
  if (typeof raw !== 'string') throw new LlmConfigError(`${label} 必须是字符串`, 'invalid_feature');
  const feature = normalizeFeatureKey(raw);
  if (!isValidFeatureKey(feature)) throw new LlmConfigError(`非法 ${label}：${raw.slice(0, 64)}`, 'invalid_feature');
  return feature;
}

function requireProfile(layer: LlmLayer, raw: unknown, label = 'profile'): LlmProfile {
  if (typeof raw !== 'string' || !isValidProfileId(raw) || isReservedProfileId(normalizeProfileId(raw))) {
    throw new LlmConfigError(`非法 ${label}：${String(raw).slice(0, 64)}`, 'invalid_profile');
  }
  const profile = findProfile(layer.profiles, raw);
  if (!profile) throw new LlmConfigError(`未知 ${label}：${normalizeProfileId(raw)}`, 'unknown_profile');
  return profile;
}

/**
 * 运行时更新：合并式更新路由/灰度/影子/降级/禁用，严格校验 profile 与 feature 名。
 * 校验失败抛 LlmConfigError，不改动现有状态；成功则原子替换 state、version+1 并尽力落库。
 */
export function updateLlmRuntime(patch: LlmRuntimePatch): LlmLayer {
  const layer = getLlmLayer();
  const next = cloneState(layer.state);

  if (patch.routes) {
    const entries = Object.entries(patch.routes);
    if (entries.length > MAX_FEATURE_MAP_ENTRIES) throw new LlmConfigError('routes 条目过多', 'invalid_routes');
    for (const [featureRaw, value] of entries) {
      const feature = requireFeature(featureRaw, 'routes 的 feature');
      if (value === null) {
        delete next.routes[feature];
        continue;
      }
      next.routes[feature] = requireProfile(layer, value, 'routes 的 profile').id;
    }
  }
  if (patch.fallbacks) {
    for (const [featureRaw, list] of Object.entries(patch.fallbacks)) {
      const feature = requireFeature(featureRaw, 'fallbacks 的 feature');
      if (list === null) {
        delete next.fallbacks[feature];
        continue;
      }
      if (!Array.isArray(list) || list.length > 16) {
        throw new LlmConfigError(`fallbacks[${feature}] 必须是不超过 16 项的 profile 数组`, 'invalid_fallbacks');
      }
      const ids: string[] = [];
      for (const item of list) {
        const id = requireProfile(layer, item, 'fallbacks 的 profile').id;
        if (!ids.includes(id)) ids.push(id);
      }
      next.fallbacks[feature] = ids;
    }
  }
  if (patch.fallbackOrder) {
    if (!Array.isArray(patch.fallbackOrder) || patch.fallbackOrder.length > 32) {
      throw new LlmConfigError('fallback_order 必须是不超过 32 项的 profile 数组', 'invalid_fallback_order');
    }
    const ids: string[] = [];
    for (const item of patch.fallbackOrder) {
      const id = requireProfile(layer, item, 'fallback_order 的 profile').id;
      if (!ids.includes(id)) ids.push(id);
    }
    next.fallbackOrder = ids;
  }
  if (patch.disabledProfiles) {
    if (!Array.isArray(patch.disabledProfiles) || patch.disabledProfiles.length > 64) {
      throw new LlmConfigError('disabled_profiles 必须是 profile 数组', 'invalid_disabled_profiles');
    }
    const ids: string[] = [];
    for (const item of patch.disabledProfiles) {
      const id = requireProfile(layer, item, 'disabled_profiles 的 profile').id;
      if (!ids.includes(id)) ids.push(id);
    }
    next.disabledProfiles = ids;
  }
  if (patch.gray) {
    for (const [featureRaw, cfg] of Object.entries(patch.gray)) {
      const feature = requireFeature(featureRaw, 'gray 的 feature');
      if (cfg === null) {
        delete next.gray[feature];
        continue;
      }
      if (!isRecord(cfg) || typeof cfg.percent !== 'number' || !Number.isFinite(cfg.percent) || cfg.percent < 0 || cfg.percent > 100) {
        throw new LlmConfigError(`gray[${feature}].percent 必须是 0-100 的数字`, 'invalid_gray');
      }
      next.gray[feature] = { profile: requireProfile(layer, cfg.profile, 'gray 的 profile').id, percent: cfg.percent };
    }
  }
  if (patch.shadow) {
    for (const [featureRaw, value] of Object.entries(patch.shadow)) {
      const feature = requireFeature(featureRaw, 'shadow 的 feature');
      if (value === null) {
        delete next.shadow[feature];
        continue;
      }
      next.shadow[feature] = requireProfile(layer, value, 'shadow 的 profile').id;
    }
  }

  next.version = layer.state.version + 1;
  next.updatedAt = nowIso();
  layer.state = next;
  persistLlmLayer(layer);
  return layer;
}

/**
 * 一键回滚：
 * - 传 feature：该 feature 路由切到 to_profile（默认 main），并清掉它（含别名）的灰度/影子/额外降级；
 * - 不传 feature：所有路由/灰度/影子/降级/禁用清空，全部回到默认 main（旧 profile 仍在注册表，可随时再切回）。
 */
export function rollbackLlmRuntime(options: { feature?: string; toProfile?: string } = {}): LlmLayer {
  const layer = getLlmLayer();
  const target = requireProfile(layer, options.toProfile ?? 'main', 'to_profile');
  const next = cloneState(layer.state);

  if (options.feature !== undefined) {
    const feature = requireFeature(options.feature, 'feature');
    next.routes[feature] = target.id;
    for (const key of featureLookupKeys(feature)) {
      if (key === 'default') continue;
      delete next.gray[key];
      delete next.shadow[key];
      delete next.fallbacks[key];
    }
  } else {
    next.routes = {};
    next.fallbacks = {};
    next.fallbackOrder = [];
    next.gray = {};
    next.shadow = {};
    next.disabledProfiles = [];
  }
  next.version = layer.state.version + 1;
  next.updatedAt = nowIso();
  layer.state = next;
  persistLlmLayer(layer);
  return layer;
}

/** 让指定 profile 的灰度立即全量生效（percent=100）或退出灰度（null）；会校验 profile 存在 */
export function promoteGray(feature: string, percent: number | null): LlmLayer {
  const layer = getLlmLayer();
  const key = requireFeature(feature, 'feature');
  const next = cloneState(layer.state);
  if (percent === null) {
    delete next.gray[key];
  } else {
    if (!Number.isFinite(percent) || percent < 0 || percent > 100) {
      throw new LlmConfigError('percent 必须是 0-100 的数字', 'invalid_gray');
    }
    const existing = next.gray[key];
    if (!existing) throw new LlmConfigError(`feature ${key} 没有进行中的灰度`, 'invalid_gray');
    next.gray[key] = { profile: existing.profile, percent };
  }
  next.version = layer.state.version + 1;
  next.updatedAt = nowIso();
  layer.state = next;
  persistLlmLayer(layer);
  return layer;
}

/** 解析某 feature 的提示词版本：显式传入 → LLM_PROMPT_VERSIONS（按别名）→ LLM_PROMPT_VERSION */
export function resolvePromptVersion(layer: LlmLayer, feature: string, explicit?: string): string {
  const direct = explicit?.trim();
  if (direct) return direct.slice(0, 64);
  for (const key of featureLookupKeys(feature)) {
    const version = layer.promptVersions[key];
    if (version) return version;
  }
  return layer.defaultPromptVersion;
}

/** 探测 profile 并把结果写入运行时缓存（持久化）；返回脱敏后的记录 + profile_id */
export async function probeLlmProfile(
  profileId: string,
  options: { capabilities?: boolean; timeoutMs?: number } = {},
): Promise<{ profile_id: string; reachable: boolean; latency_ms?: number; model?: string; error?: string; capabilities?: LlmProbeCapabilities; checked_at: string }> {
  const layer = getLlmLayer();
  const profile = requireProfile(layer, profileId, 'profile_id');
  const record = await probeProfile(profile, {
    capabilities: options.capabilities === true,
    ...(options.timeoutMs !== undefined ? { timeoutMs: options.timeoutMs } : {}),
  });
  const sanitized: LlmProbeRecord = { ...record };
  if (sanitized.error) sanitized.error = redactSecrets(sanitized.error, [profile.apiKey]).slice(0, 300);

  // 探测是异步的：写回前重新取 layer，避免覆盖探测期间发生的路由热更
  const latest = getLlmLayer();
  if (latest === layer) {
    const next = cloneState(layer.state);
    const previous = next.probes[profile.id];
    if (options.capabilities !== true && previous?.capabilities && !sanitized.capabilities) {
      sanitized.capabilities = { ...previous.capabilities };
    }
    next.probes[profile.id] = sanitized;
    next.version = layer.state.version + 1;
    next.updatedAt = nowIso();
    layer.state = next;
    persistLlmLayer(layer);
  }
  const out: {
    profile_id: string;
    reachable: boolean;
    latency_ms?: number;
    model?: string;
    error?: string;
    capabilities?: LlmProbeCapabilities;
    checked_at: string;
  } = { profile_id: profile.id, reachable: sanitized.reachable, checked_at: sanitized.checkedAt };
  if (sanitized.latencyMs !== undefined) out.latency_ms = sanitized.latencyMs;
  if (sanitized.model) out.model = sanitized.model;
  if (sanitized.error) out.error = sanitized.error;
  if (sanitized.capabilities) out.capabilities = sanitized.capabilities;
  return out;
}

/** 写一条审计（内存环形缓冲 + 尽力落库）；error/attempts 内的错误文本统一脱敏 */
export function recordAudit(
  layer: LlmLayer,
  input: Omit<LlmAuditRecord, 'createdAt' | 'id'> & { createdAt?: string },
): LlmAuditRecord {
  const record: LlmAuditRecord = { ...input, createdAt: input.createdAt ?? nowIso() };
  if (record.error) record.error = redactSecrets(record.error).slice(0, 600);
  if (record.attempts) {
    record.attempts = record.attempts.map((a) => (a.error ? { ...a, error: redactSecrets(a.error).slice(0, 300) } : a));
  }
  layer.auditSeq += 1;
  layer.auditBuffer.push(record);
  if (layer.auditBuffer.length > AUDIT_BUFFER_LIMIT) {
    layer.auditBuffer.splice(0, layer.auditBuffer.length - AUDIT_BUFFER_LIMIT);
  }
  try {
    layer.store?.appendAudit(record);
  } catch {
    // 审计落库失败不影响调用
  }
  return record;
}

/** 读取审计：优先 DB 倒序记录；DB 不可用或为空时回退内存缓冲 */
export function listLlmAudit(limit = 50, feature?: string): LlmAuditRecord[] {
  const layer = getLlmLayer();
  const safeLimit = Math.max(1, Math.min(500, Math.floor(Number.isFinite(limit) ? limit : 50)));
  const normalizedFeature = feature ? normalizeFeatureKey(feature) : undefined;
  let rows: LlmAuditRecord[] = [];
  try {
    rows = layer.store?.listAudit?.(safeLimit, normalizedFeature) ?? [];
  } catch {
    rows = [];
  }
  if (rows.length > 0) return rows;
  const buffer = normalizedFeature ? layer.auditBuffer.filter((r) => r.feature === normalizedFeature) : layer.auditBuffer;
  return buffer.slice(-safeLimit).reverse();
}

/** 登记后台影子任务（不阻塞主调用），供进程退出/测试等待 */
export function trackShadowTask(layer: LlmLayer, task: Promise<void>): void {
  layer.shadowTasks.add(task);
  void task.then(
    () => layer.shadowTasks.delete(task),
    () => layer.shadowTasks.delete(task),
  );
}

export async function flushShadowTasks(layer: LlmLayer = getLlmLayer()): Promise<void> {
  while (layer.shadowTasks.size > 0) {
    await Promise.allSettled([...layer.shadowTasks]);
  }
}
