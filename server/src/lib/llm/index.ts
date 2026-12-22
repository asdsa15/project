/**
 * LifeOS v1.6 模型抽象层公共入口。
 * 旧的 `lib/llm.ts` 作为兼容门面重新导出这里的一切；新代码可直接从 `lib/llm.js`（目录索引）导入。
 */
import { getLlmLayer } from './layer.js';
import { getLegacyMainProfile as pickLegacyMainProfile, getPrimaryServerProfile as pickPrimaryServerProfile } from './registry.js';
import { selectLlmCandidates } from './router.js';
import type { LlmProfile } from './types.js';

export * from './types.js';
export { extractJsonObject } from './json.js';
export { maskKey, redactSecrets, redactUrl, objectLeaksSecret } from './redact.js';
export {
  DEFAULT_MAX_CONTEXT,
  RESERVED_PROFILE_IDS,
  KNOWN_FEATURES,
  FEATURE_ALIASES,
  normalizeProfileId,
  isValidProfileId,
  isReservedProfileId,
  normalizeFeatureKey,
  isValidFeatureKey,
  featureLookupKeys,
  parseProfileIdList,
  parseFeatureMap,
  parseGrayMap,
  parsePromptVersionMap,
  readProfileVar,
  readExplicitProfileFields,
  buildProfilesFromEnv,
  findProfile,
  getEffectiveCapabilities,
  getLegacyMainProfile,
  getPrimaryServerProfile,
  buildPublicProfileView,
} from './registry.js';
export type { EnvRecord, LegacyMainVars, PublicProfileView } from './registry.js';
export { probeProfile, probeConnectivity, probeCapabilities } from './probe.js';
export {
  LlmConfigError,
  reloadLlmLayer,
  getLlmLayer,
  resetLlmLayerForTests,
  persistLlmLayer,
  updateLlmRuntime,
  rollbackLlmRuntime,
  promoteGray,
  resolvePromptVersion,
  probeLlmProfile,
  recordAudit,
  listLlmAudit,
  trackShadowTask,
  flushShadowTasks,
} from './layer.js';
export {
  messagesHaveImage,
  estimateMessagesTokens,
  inferFeature,
  selectLlmCandidates,
  chatCompletion,
  chatCompletionStream,
  describeLlmRoute,
  getFeatureContextBudget,
  getLlmOverview,
} from './router.js';
export type { LlmSelection, LlmRouteDescription } from './router.js';
export { rawChatCompletion, rawChatCompletionStream } from './providers/openai-compatible.js';
export type { ProviderTarget } from './providers/openai-compatible.js';

/** 当前是否存在可用的服务端 LLM profile（旧 `isLlmConfigured` 语义；可传 feature 检查该路由是否有可用候选） */
export function isLlmConfigured(feature?: string): boolean {
  const layer = getLlmLayer();
  if (feature) return selectLlmCandidates(feature, layer).candidates.length > 0;
  return [...layer.profiles.values()].some((p) => p.configured && !layer.state.disabledProfiles.includes(p.id));
}

/** 服务端当前首选可用 profile（main 优先，否则首个已配置且启用的 profile） */
export function getPrimaryServerProfileOrNull(): LlmProfile | null {
  const layer = getLlmLayer();
  return pickPrimaryServerProfile(layer.profiles, layer.state.disabledProfiles) ?? null;
}

/** 主 profile（缺省回退首个已配置 profile），用于成员 BYOK 未填 base_url/model 时补齐 */
export function getLegacyMainProfileOrNull(): LlmProfile | null {
  return pickLegacyMainProfile(getLlmLayer().profiles) ?? null;
}
