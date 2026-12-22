/**
 * OpenAI 兼容 /chat/completions 协议实现（零第三方 SDK，Node 原生 fetch）。
 * 这里只负责"对某个具体目标发一次请求"，不做 profile 选择、灰度、影子或降级；
 * 这些路由策略都在 router.ts。
 */
import type {
  ChatMessage,
  LlmCallOptions,
  LlmResult,
  LlmStreamChunk,
  LlmStreamOptions,
  LlmToolCall,
  LlmUsage,
} from '../types.js';

export type ProviderTarget = {
  /** 仅用于错误/审计标识，不会发给上游 */
  profileId: string;
  apiKey: string;
  baseUrl: string;
  model: string;
};

type RawToolCall = {
  id?: unknown;
  index?: unknown;
  function?: { name?: unknown; arguments?: unknown };
};

function stringifyArguments(value: unknown): string {
  if (typeof value === 'string') return value;
  if (value === undefined || value === null) return '';
  try {
    return JSON.stringify(value);
  } catch {
    return '';
  }
}

/** 提取非流式响应 message.tool_calls[] → 归一形态；缺 name 的脏数据忽略 */
function parseToolCalls(list: unknown): LlmToolCall[] {
  if (!Array.isArray(list)) return [];
  const out: LlmToolCall[] = [];
  for (const item of list) {
    if (!item || typeof item !== 'object') continue;
    const tc = item as RawToolCall;
    const name = typeof tc.function?.name === 'string' ? tc.function.name : '';
    if (!name) continue;
    const call: LlmToolCall = { name, arguments: stringifyArguments(tc.function?.arguments) };
    if (typeof tc.id === 'string' && tc.id) call.id = tc.id;
    out.push(call);
  }
  return out;
}

function normalizeBaseUrl(baseUrl: string): string {
  return baseUrl.trim().replace(/\/+$/, '');
}

/** 调用 OpenAI 兼容 /chat/completions 接口（非流式）。行为/错误文案与旧 lib/llm.ts 保持一致。 */
export async function rawChatCompletion(
  target: ProviderTarget,
  messages: ChatMessage[],
  opts: LlmCallOptions = {},
): Promise<LlmResult> {
  const baseUrl = normalizeBaseUrl(target.baseUrl);
  const url = `${baseUrl}/chat/completions`;
  const timeoutMs = opts.timeoutMs ?? 45_000;
  const started = Date.now();

  const body: Record<string, unknown> = {
    model: target.model,
    messages,
    temperature: opts.temperature ?? 0.3,
    max_tokens: opts.maxTokens ?? 1600,
    stream: false,
  };
  if (opts.jsonMode) {
    body['response_format'] = { type: 'json_object' };
  }
  // tools 已是 OpenAI {type:'function',function:{...}} 形态，原样透传
  if (opts.tools && opts.tools.length > 0) {
    body['tools'] = opts.tools;
    body['tool_choice'] = opts.toolChoice ?? 'auto';
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);

  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${target.apiKey}`,
      },
      body: JSON.stringify(body),
      signal: controller.signal,
    });

    const text = await res.text();
    if (!res.ok) {
      throw new Error(`LLM HTTP ${res.status}: ${text.slice(0, 300)}`);
    }

    const data = JSON.parse(text) as {
      model?: string;
      choices?: Array<{
        message?: {
          content?: string | null;
          reasoning_content?: string | null;
          reasoning?: string | null;
          tool_calls?: unknown[];
        };
      }>;
      usage?: Partial<LlmUsage>;
    };

    const message = data.choices?.[0]?.message;
    const rawContent = typeof message?.content === 'string' ? message.content : '';
    const content = rawContent.trim();
    const rawReasoning =
      (typeof message?.reasoning_content === 'string' && message.reasoning_content) ||
      (typeof message?.reasoning === 'string' && message.reasoning) ||
      '';
    const reasoningContent = rawReasoning.trim();
    const toolCalls = parseToolCalls(message?.tool_calls);
    if (!content && toolCalls.length === 0) {
      throw new Error('LLM 返回空内容');
    }

    const usage: LlmUsage | null =
      data.usage && typeof data.usage.total_tokens === 'number'
        ? {
            prompt_tokens: data.usage.prompt_tokens ?? 0,
            completion_tokens: data.usage.completion_tokens ?? 0,
            total_tokens: data.usage.total_tokens,
          }
        : null;

    const result: LlmResult = {
      content,
      model: data.model ?? target.model,
      usage,
      elapsedMs: Date.now() - started,
    };
    if (toolCalls.length > 0) result.toolCalls = toolCalls;
    if (reasoningContent) result.reasoningContent = reasoningContent;
    return result;
  } finally {
    clearTimeout(timer);
  }
}

/**
 * 流式调用 OpenAI 兼容 /chat/completions 接口（SSE）。
 * 逐段 yield 文本增量 delta，结束时附带 usage（若上游返回）。
 * 支持外部 AbortSignal：客户端断开时立即中止上游 fetch / 流读取，停止继续消耗 token。
 */
export async function* rawChatCompletionStream(
  target: ProviderTarget,
  messages: ChatMessage[],
  opts: LlmStreamOptions = {},
): AsyncGenerator<LlmStreamChunk> {
  const baseUrl = normalizeBaseUrl(target.baseUrl);
  const url = `${baseUrl}/chat/completions`;
  const timeoutMs = opts.timeoutMs ?? 90_000;

  const body: Record<string, unknown> = {
    model: target.model,
    messages,
    temperature: opts.temperature ?? 0.6,
    max_tokens: opts.maxTokens ?? 1500,
    stream: true,
    stream_options: { include_usage: true },
  };
  if (opts.jsonMode) {
    body['response_format'] = { type: 'json_object' };
  }
  if (opts.tools && opts.tools.length > 0) {
    body['tools'] = opts.tools;
    body['tool_choice'] = opts.toolChoice ?? 'auto';
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error('LLM 流式响应超时')), timeoutMs);

  // 把外部 signal（如客户端断开）与内部超时 controller 联动起来：任一方 abort 都会中止上游 fetch
  const externalSignal = opts.signal;
  const onExternalAbort = () => {
    if (!controller.signal.aborted) controller.abort(externalSignal?.reason);
  };
  if (externalSignal) {
    if (externalSignal.aborted) onExternalAbort();
    else externalSignal.addEventListener('abort', onExternalAbort, { once: true });
  }

  let reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${target.apiKey}`,
      },
      body: JSON.stringify(body),
      signal: controller.signal,
    });

    if (!res.ok) {
      const text = await res.text();
      throw new Error(`LLM HTTP ${res.status}: ${text.slice(0, 300)}`);
    }
    if (!res.body) {
      throw new Error('LLM 响应无流式内容');
    }

    reader = res.body.getReader();
    const decoder = new TextDecoder('utf-8');
    let buffer = '';
    // 流式工具调用按 index 聚合：id/name 取首个非空片段，arguments 为分片字符串需拼接
    const toolAcc = new Map<number, { id?: string; name: string; arguments: string }>();

    while (true) {
      // 外部已中止时不再等待下一块数据
      if (externalSignal?.aborted) break;
      const { value, done } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });

      let nlIdx = buffer.indexOf('\n');
      while (nlIdx !== -1) {
        const line = buffer.slice(0, nlIdx).trim();
        buffer = buffer.slice(nlIdx + 1);
        nlIdx = buffer.indexOf('\n');

        if (!line.startsWith('data:')) continue;
        const dataStr = line.slice(5).trim();
        if (!dataStr || dataStr === '[DONE]') continue;

        try {
          const parsed = JSON.parse(dataStr) as {
            choices?: Array<{
              delta?: {
                content?: string;
                reasoning_content?: string;
                reasoning?: string;
                tool_calls?: unknown[];
              };
            }>;
            usage?: Partial<LlmUsage>;
          };
          const deltaObj = parsed.choices?.[0]?.delta;
          // v1.8.1：推理模型的思考过程增量（DeepSeek/通用 OpenAI 兼容 reasoning_content 或 reasoning），单独 yield
          const reasoningDelta =
            typeof deltaObj?.reasoning_content === 'string' && deltaObj.reasoning_content.length > 0
              ? deltaObj.reasoning_content
              : typeof deltaObj?.reasoning === 'string' && deltaObj.reasoning.length > 0
                ? deltaObj.reasoning
                : '';
          if (reasoningDelta) {
            yield { reasoning: reasoningDelta };
          }
          const delta = deltaObj?.content;
          if (typeof delta === 'string' && delta.length > 0) {
            yield { delta };
          }
          if (Array.isArray(deltaObj?.tool_calls)) {
            for (const item of deltaObj.tool_calls) {
              if (!item || typeof item !== 'object') continue;
              const tc = item as RawToolCall;
              const idxRaw = typeof tc.index === 'number' && Number.isFinite(tc.index) ? tc.index : 0;
              const cur = toolAcc.get(idxRaw) ?? { name: '', arguments: '' };
              if (!cur.id && typeof tc.id === 'string' && tc.id) cur.id = tc.id;
              if (typeof tc.function?.name === 'string' && tc.function.name) cur.name += tc.function.name;
              if (typeof tc.function?.arguments === 'string') cur.arguments += tc.function.arguments;
              else if (tc.function?.arguments !== undefined && tc.function?.arguments !== null) {
                cur.arguments += stringifyArguments(tc.function.arguments);
              }
              toolAcc.set(idxRaw, cur);
            }
          }
          if (parsed.usage && typeof parsed.usage.total_tokens === 'number') {
            yield {
              usage: {
                prompt_tokens: parsed.usage.prompt_tokens ?? 0,
                completion_tokens: parsed.usage.completion_tokens ?? 0,
                total_tokens: parsed.usage.total_tokens,
              },
            };
          }
        } catch {
          // 忽略非标准片段
        }
      }
    }
    // 流结束后，如有工具调用则单独 yield 一帧（name 为空的脏片段忽略）
    const toolCalls: LlmToolCall[] = [...toolAcc.entries()]
      .sort((a, b) => a[0] - b[0])
      .filter(([, v]) => v.name.length > 0)
      .map(([, v]) => {
        const call: LlmToolCall = { name: v.name, arguments: v.arguments };
        if (v.id) call.id = v.id;
        return call;
      });
    if (toolCalls.length > 0) {
      yield { toolCalls };
    }
  } finally {
    clearTimeout(timer);
    externalSignal?.removeEventListener('abort', onExternalAbort);
    // 消费方提前 break / 异常退出时主动取消底层流，避免连接悬挂继续计费
    if (reader) {
      void reader.cancel().catch(() => undefined);
    }
  }
}
