/**
 * 兼容门面（v1.6）：原 `lib/llm.ts` 的 API（isLlmConfigured / chatCompletion / chatCompletionStream / extractJsonObject 及类型）保持不变；
 * 实现已迁移到 `lib/llm/` 模型抽象层（profile 注册表、能力矩阵、feature 路由、运行时热更/回滚、影子、失败降级、审计）。
 * 既有调用方无需修改；新代码可直接从 `lib/llm.js`（目录索引）导入新增 API。
 */
export * from './llm/index.js';
export type {
  ChatMessage,
  LlmUsage,
  LlmCredentials,
  LlmToolCall,
  LlmCallOptions,
  LlmResult,
  LlmMemberOverride,
  LlmStreamChunk,
  LlmStreamOptions,
} from './llm/types.js';
