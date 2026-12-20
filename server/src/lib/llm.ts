/**
 * OpenAI 兼容大模型客户端（支持商汤日日新 SenseNova 等兼容 /chat/completions 的服务）。
 * 零第三方 SDK 依赖，直接使用 Node 22+ 原生 fetch，记录 token 用量（方案 4.2 规范 7）。
 */
import { env } from '../config.js';

export type ChatMessage = {
  role: 'system' | 'user' | 'assistant';
  content: string | Array<Record<string, unknown>>;
};

export type LlmUsage = {
  prompt_tokens: number;
  completion_tokens: number;
  total_tokens: number;
};

/** 调用方可传入的独立大模型凭据（BYOK）；不传时沿用 env 服务端配置 */
export type LlmCredentials = { apiKey: string; baseUrl: string; model: string };

/** 归一后的工具调用：id 可缺省，name 为工具名，arguments 为原始 JSON 字符串 */
export type LlmToolCall = { id?: string; name: string; arguments: string };

export type LlmCallOptions = {
  temperature?: number;
  maxTokens?: number;
  timeoutMs?: number;
  jsonMode?: boolean;
  tools?: unknown[];
  toolChoice?: 'auto' | 'none';
  credentials?: LlmCredentials;
};

export type LlmResult = {
  content: string;
  model: string;
  usage: LlmUsage | null;
  elapsedMs: number;
  toolCalls?: LlmToolCall[];
};

export function isLlmConfigured(): boolean {
  return Boolean(env.LLM_API_KEY && env.LLM_BASE_URL && env.LLM_MODEL);
}

/** 解析本次调用使用的凭据：传入的 credentials 优先，否则回退 env；不完整时返回 null */
function resolveCredentials(credentials?: LlmCredentials): LlmCredentials | null {
  if (credentials && credentials.apiKey && credentials.baseUrl && credentials.model) {
    return {
      apiKey: credentials.apiKey,
      baseUrl: credentials.baseUrl.replace(/\/+$/, ''),
      model: credentials.model,
    };
  }
  if (env.LLM_API_KEY && env.LLM_BASE_URL && env.LLM_MODEL) {
    return {
      apiKey: env.LLM_API_KEY,
      baseUrl: env.LLM_BASE_URL.replace(/\/+$/, ''),
      model: env.LLM_MODEL,
    };
  }
  return null;
}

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

/**
 * 调用 OpenAI 兼容 /chat/completions 接口。
 */
export async function chatCompletion(
  messages: ChatMessage[],
  opts: LlmCallOptions = {},
): Promise<LlmResult> {
  const creds = resolveCredentials(opts.credentials);
  if (!creds) {
    throw new Error('未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL');
  }

  const baseUrl = creds.baseUrl;
  const url = `${baseUrl}/chat/completions`;
  const timeoutMs = opts.timeoutMs ?? 45_000;
  const started = Date.now();

  const body: Record<string, unknown> = {
    model: creds.model,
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
        Authorization: `Bearer ${creds.apiKey}`,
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
          tool_calls?: unknown[];
        };
      }>;
      usage?: Partial<LlmUsage>;
    };

    const message = data.choices?.[0]?.message;
    const rawContent = typeof message?.content === 'string' ? message.content : '';
    const content = rawContent.trim();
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
      model: data.model ?? creds.model,
      usage,
      elapsedMs: Date.now() - started,
    };
    if (toolCalls.length > 0) result.toolCalls = toolCalls;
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
export async function* chatCompletionStream(
  messages: ChatMessage[],
  opts: LlmCallOptions & { signal?: AbortSignal } = {},
): AsyncGenerator<{ delta?: string; usage?: LlmUsage; toolCalls?: LlmToolCall[] }> {
  const creds = resolveCredentials(opts.credentials);
  if (!creds) {
    throw new Error('未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL');
  }

  const baseUrl = creds.baseUrl;
  const url = `${baseUrl}/chat/completions`;
  const timeoutMs = opts.timeoutMs ?? 90_000;

  const body: Record<string, unknown> = {
    model: creds.model,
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
        Authorization: `Bearer ${creds.apiKey}`,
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
            choices?: Array<{ delta?: { content?: string; tool_calls?: unknown[] } }>;
            usage?: Partial<LlmUsage>;
          };
          const deltaObj = parsed.choices?.[0]?.delta;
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

/** 从模型输出中容错提取 JSON 对象（兼容 ```json ... ``` 包裹） */
export function extractJsonObject<T = Record<string, unknown>>(raw: string): T {
  const trimmed = raw.trim();
  const fenced = trimmed.match(/```(?:json)?\s*([\s\S]*?)```/i);
  const candidate = fenced ? fenced[1]!.trim() : trimmed;
  const start = candidate.indexOf('{');
  const end = candidate.lastIndexOf('}');
  if (start === -1 || end === -1 || end <= start) {
    throw new Error('模型输出中未找到有效 JSON 对象');
  }
  return JSON.parse(candidate.slice(start, end + 1)) as T;
}
