/**
 * 模型抽象层公共类型（v1.6）。
 * 兼容旧 `lib/llm.ts` 的全部导出；新增字段均为可选，不破坏既有调用方。
 */
export type ChatMessage = {
  role: 'system' | 'user' | 'assistant';
  content: string | Array<Record<string, unknown>>;
};

export type LlmUsage = {
  prompt_tokens: number;
  completion_tokens: number;
  total_tokens: number;
};

/** 调用方可传入的独立大模型凭据（BYOK / 设置页测试）；不传时沿用服务端 profile 路由 */
export type LlmCredentials = { apiKey: string; baseUrl: string; model: string };

/** 成员级 BYOK 覆盖：只带成员自己的 key（及可选的 base_url/model），缺省项由主 profile 补齐 */
export type LlmMemberOverride = { apiKey: string; baseUrl?: string; model?: string };

/** 归一后的工具调用：id 可缺省，name 为工具名，arguments 为原始 JSON 字符串 */
export type LlmToolCall = { id?: string; name: string; arguments: string };

export type LlmCapabilityKey = 'tools' | 'vision' | 'jsonMode' | 'stream';

export type LlmCapabilities = {
  tools: boolean;
  vision: boolean;
  jsonMode: boolean;
  stream: boolean;
  maxContext: number;
};

export type LlmCapabilityOverrides = Partial<Omit<LlmCapabilities, 'maxContext'>>;

export type LlmDeclaredCapabilities = {
  tools?: boolean;
  vision?: boolean;
  jsonMode?: boolean;
  stream?: boolean;
  maxContext: number;
};

export type LlmProbeCapabilities = Partial<Record<LlmCapabilityKey, boolean>>;

/** 探测结果（不含任何密钥；error 已脱敏） */
export type LlmProbeRecord = {
  reachable: boolean;
  checkedAt: string;
  latencyMs?: number;
  model?: string;
  error?: string;
  capabilities?: LlmProbeCapabilities;
};

export type LlmProfile = {
  /** 规范化后的 profile id（小写） */
  id: string;
  baseUrl: string;
  apiKey: string;
  model: string;
  configured: boolean;
  /** 声明能力（默认全支持 + maxContext 默认值） */
  capabilities: LlmCapabilities;
  /** 显式声明的可选项：未声明的布尔项为 undefined（默认支持），供 probe 纠正 */
  declared: LlmDeclaredCapabilities;
  /** 是否有字段沿用旧 LLM_API_KEY/LLM_BASE_URL/LLM_MODEL */
  fromLegacy: boolean;
};

export type LlmAttempt = {
  profileId: string;
  ok: boolean;
  elapsedMs?: number;
  error?: string;
  degraded?: string[];
};

export type LlmCallOptions = {
  temperature?: number;
  maxTokens?: number;
  timeoutMs?: number;
  jsonMode?: boolean;
  tools?: unknown[];
  toolChoice?: 'auto' | 'none';
  /** v1.8.1：强制本轮只使用该 profile id（不再按 feature 路由/灰度/降级，不回退其他 profile） */
  profileOverride?: string;
  /** 显式凭据：完全跳过服务端 profile 路由（设置页测试 / 直接 BYOK 调用） */
  credentials?: LlmCredentials;
  /** 成员 BYOK：绕过服务端路由，用成员 key + 其 base_url/model（缺省回退主 profile） */
  memberOverride?: LlmMemberOverride;
  /** 功能标识（chat/report/vision/...）；缺省时由 router 推断 */
  feature?: string;
  /** 审计归属成员 */
  ownerId?: string;
  /** 提示词版本（缺省取 LLM_PROMPT_VERSIONS / LLM_PROMPT_VERSION） */
  promptVersion?: string;
  /** 成功结果校验器：返回 false / 字符串或抛错视为失败并自动降级到下一候选 */
  validate?: (result: LlmResult) => void | boolean | string;
  /** jsonMode 下是否自动做 JSON 可解析校验（默认 true） */
  validateJson?: boolean;
  /** 本次调用不跑影子 */
  skipShadow?: boolean;
};

export type LlmStreamOptions = LlmCallOptions & { signal?: AbortSignal };

export type LlmResult = {
  content: string;
  model: string;
  usage: LlmUsage | null;
  elapsedMs: number;
  toolCalls?: LlmToolCall[];
  /** v1.8.1：推理模型返回的思考过程（reasoning_content / reasoning），不混入 content */
  reasoningContent?: string;
  /** 以下为路由元数据（新增，可选）：实际使用的 profile / 请求的 profile / 提示词版本 / 是否降级 */
  profileId?: string;
  requestedProfileId?: string;
  promptVersion?: string;
  feature?: string;
  fallbackUsed?: boolean;
  attempts?: LlmAttempt[];
  degraded?: string[];
};

/** 流式增量：delta=正文增量；reasoning=推理模型思考增量（v1.8.1）；toolCalls/usage 为终帧附载 */
export type LlmStreamChunk = {
  delta?: string;
  reasoning?: string;
  usage?: LlmUsage;
  toolCalls?: LlmToolCall[];
};

export type PersistedGrayConfig = { profile: string; percent: number };

export type LlmRouteState = {
  version: number;
  updatedAt: string;
  /** feature → profile id（缺省由候选链兜底 main） */
  routes: Record<string, string>;
  /** feature → 额外的降级 profile 列表（在路由/灰度之后、fallbackOrder 之前尝试） */
  fallbacks: Record<string, string[]>;
  /** 全局降级顺序 */
  fallbackOrder: string[];
  disabledProfiles: string[];
  /** feature → 灰度配置（percent 0-100） */
  gray: Record<string, PersistedGrayConfig>;
  /** feature → 影子 profile（并行执行，只记日志不返回） */
  shadow: Record<string, string>;
  /** profile id → 最近一次探测结果 */
  probes: Record<string, LlmProbeRecord>;
};

export type LlmRuntimePatch = {
  routes?: Record<string, string | null>;
  gray?: Record<string, PersistedGrayConfig | null>;
  shadow?: Record<string, string | null>;
  fallbackOrder?: string[];
  fallbacks?: Record<string, string[] | null>;
  disabledProfiles?: string[];
};

export type LlmAuditRecord = {
  id?: number;
  createdAt: string;
  ownerId?: string | null;
  feature: string;
  promptVersion: string;
  profileId: string;
  requestedProfileId?: string | null;
  model?: string | null;
  stream?: boolean;
  ok: boolean;
  fallbackUsed?: boolean;
  shadow?: boolean;
  shadowOf?: string | null;
  source?: string | null;
  elapsedMs?: number | null;
  usage?: LlmUsage | null;
  degraded?: string[] | null;
  attempts?: LlmAttempt[] | null;
  error?: string | null;
};

/** 路由状态/审计持久化接口；测试可注入内存实现 */
export type LlmStateStore = {
  load(): LlmRouteState | null;
  save(state: LlmRouteState): boolean;
  appendAudit(record: LlmAuditRecord): void;
  listAudit?(limit: number, feature?: string): LlmAuditRecord[];
};

export type LlmLayerEnvDefaults = {
  routes: Record<string, string>;
  shadow: Record<string, string>;
  gray: Record<string, PersistedGrayConfig>;
  fallbackOrder: string[];
};

export type LlmLayer = {
  profiles: Map<string, LlmProfile>;
  state: LlmRouteState;
  store: LlmStateStore | null;
  persistenceEnabled: boolean;
  loadedFromStore: boolean;
  lastSaveOk: boolean;
  envDefaults: LlmLayerEnvDefaults;
  promptVersions: Record<string, string>;
  defaultPromptVersion: string;
  auditBuffer: LlmAuditRecord[];
  shadowTasks: Set<Promise<void>>;
  auditSeq: number;
};
