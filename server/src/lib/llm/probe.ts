/**
 * Profile 连通性/能力探测：发最小请求确认可达性与真实能力，结果只含脱敏错误与布尔能力。
 * 永不回传、永不记录 apiKey / Authorization。
 */
import { redactSecrets } from './redact.js';
import type { LlmProbeCapabilities, LlmProbeRecord, LlmProfile } from './types.js';

export type ProbeOptions = { capabilities?: boolean; timeoutMs?: number };

const TINY_PNG_DATA_URL =
  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

type ProbeFetchResult = { status: number; ok: boolean; contentType: string; text: string };

function timeoutSignal(ms: number): { signal: AbortSignal; done: () => void } {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error('probe timeout')), ms);
  return { signal: controller.signal, done: () => clearTimeout(timer) };
}

async function postProbe(
  profile: LlmProfile,
  body: Record<string, unknown>,
  timeoutMs: number,
): Promise<ProbeFetchResult> {
  const { signal, done } = timeoutSignal(timeoutMs);
  try {
    const url = `${profile.baseUrl.trim().replace(/\/+$/, '')}/chat/completions`;
    const res = await fetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${profile.apiKey}` },
      body: JSON.stringify(body),
      signal,
    });
    const text = await res.text();
    return { status: res.status, ok: res.ok, contentType: res.headers.get('content-type') ?? '', text };
  } finally {
    done();
  }
}

function probeError(err: unknown, profile: LlmProfile, timeoutMs: number): string {
  const raw = err instanceof Error ? err.message : String(err);
  const isAbort = err instanceof Error && (err.name === 'AbortError' || /abort|timeout/i.test(raw));
  const message = isAbort ? `探测超时（${timeoutMs}ms）` : raw;
  return redactSecrets(message, [profile.apiKey]).slice(0, 300);
}

function looksLikeCompletion(res: ProbeFetchResult): boolean {
  try {
    const data = JSON.parse(res.text) as { choices?: unknown };
    return Array.isArray(data.choices);
  } catch {
    return false;
  }
}

export type ConnectivityResult = {
  reachable: boolean;
  latencyMs: number;
  model?: string;
  error?: string;
};

export async function probeConnectivity(profile: LlmProfile, timeoutMs = 8000): Promise<ConnectivityResult> {
  if (!profile.configured) {
    return { reachable: false, latencyMs: 0, error: 'profile 未配置完整（缺少 base_url / api_key / model）' };
  }
  const started = Date.now();
  try {
    const res = await postProbe(
      profile,
      {
        model: profile.model,
        messages: [{ role: 'user', content: 'ping' }],
        max_tokens: 4,
        temperature: 0,
        stream: false,
      },
      timeoutMs,
    );
    const latencyMs = Date.now() - started;
    if (!res.ok) {
      return {
        reachable: false,
        latencyMs,
        error: redactSecrets(`LLM HTTP ${res.status}: ${res.text.slice(0, 240)}`, [profile.apiKey]),
      };
    }
    if (!looksLikeCompletion(res)) {
      return {
        reachable: false,
        latencyMs,
        error: redactSecrets(`响应不是有效的 chat/completions 结构：${res.text.slice(0, 160)}`, [profile.apiKey]),
      };
    }
    let model = profile.model;
    try {
      const data = JSON.parse(res.text) as { model?: unknown };
      if (typeof data.model === 'string' && data.model) model = data.model;
    } catch {
      // 已通过 choices 检查，保留请求模型名
    }
    return { reachable: true, latencyMs, model };
  } catch (err) {
    return { reachable: false, latencyMs: Date.now() - started, error: probeError(err, profile, timeoutMs) };
  }
}

async function probeJsonMode(profile: LlmProfile, timeoutMs: number): Promise<boolean> {
  try {
    const res = await postProbe(
      profile,
      {
        model: profile.model,
        messages: [{ role: 'user', content: 'Reply with the JSON object {"ok":true} only.' }],
        response_format: { type: 'json_object' },
        max_tokens: 32,
        temperature: 0,
        stream: false,
      },
      timeoutMs,
    );
    return res.ok && looksLikeCompletion(res);
  } catch {
    return false;
  }
}

async function probeTools(profile: LlmProfile, timeoutMs: number): Promise<boolean> {
  try {
    const res = await postProbe(
      profile,
      {
        model: profile.model,
        messages: [{ role: 'user', content: 'Call the llm_probe_noop tool with no arguments.' }],
        tools: [
          {
            type: 'function',
            function: {
              name: 'llm_probe_noop',
              description: 'A no-op connectivity probe tool.',
              parameters: { type: 'object', properties: {} },
            },
          },
        ],
        tool_choice: 'auto',
        max_tokens: 32,
        temperature: 0,
        stream: false,
      },
      timeoutMs,
    );
    return res.ok && looksLikeCompletion(res);
  } catch {
    return false;
  }
}

async function probeVision(profile: LlmProfile, timeoutMs: number): Promise<boolean> {
  try {
    const res = await postProbe(
      profile,
      {
        model: profile.model,
        messages: [
          {
            role: 'user',
            content: [
              { type: 'text', text: 'What color is this image? Answer in one word.' },
              { type: 'image_url', image_url: { url: TINY_PNG_DATA_URL } },
            ],
          },
        ],
        max_tokens: 8,
        temperature: 0,
        stream: false,
      },
      timeoutMs,
    );
    return res.ok && looksLikeCompletion(res);
  } catch {
    return false;
  }
}

async function probeStream(profile: LlmProfile, timeoutMs: number): Promise<boolean> {
  const { signal, done } = timeoutSignal(timeoutMs);
  let reader: ReadableStreamDefaultReader<Uint8Array> | null = null;
  try {
    const url = `${profile.baseUrl.trim().replace(/\/+$/, '')}/chat/completions`;
    const res = await fetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${profile.apiKey}` },
      body: JSON.stringify({
        model: profile.model,
        messages: [{ role: 'user', content: 'Say hi.' }],
        max_tokens: 8,
        temperature: 0,
        stream: true,
      }),
      signal,
    });
    if (!res.ok) return false;
    const contentType = (res.headers.get('content-type') ?? '').toLowerCase();
    if (!res.body) return contentType.includes('text/event-stream');
    reader = res.body.getReader();
    const decoder = new TextDecoder('utf-8');
    let seen = '';
    for (let i = 0; i < 4; i += 1) {
      const { value, done: streamDone } = await reader.read();
      if (streamDone) break;
      seen += decoder.decode(value, { stream: true });
      if (seen.includes('data:') || seen.includes('"choices"')) break;
    }
    const looksSse = seen.includes('data:') || contentType.includes('text/event-stream');
    return looksSse;
  } catch {
    return false;
  } finally {
    done();
    if (reader) void reader.cancel().catch(() => undefined);
  }
}

/** 顺序探测四类能力；单类失败按不支持处理 */
export async function probeCapabilities(profile: LlmProfile, timeoutMs = 8000): Promise<LlmProbeCapabilities> {
  const jsonMode = await probeJsonMode(profile, timeoutMs);
  const tools = await probeTools(profile, timeoutMs);
  const vision = await probeVision(profile, timeoutMs);
  const stream = await probeStream(profile, timeoutMs);
  return { tools, vision, jsonMode, stream };
}

/** 完整探测：连通性 +（可选）能力矩阵 → 可缓存的 LlmProbeRecord */
export async function probeProfile(profile: LlmProfile, opts: ProbeOptions = {}): Promise<LlmProbeRecord> {
  const timeoutMs = opts.timeoutMs ?? 8000;
  const conn = await probeConnectivity(profile, timeoutMs);
  const record: LlmProbeRecord = {
    reachable: conn.reachable,
    checkedAt: new Date().toISOString(),
    latencyMs: conn.latencyMs,
  };
  if (conn.model) record.model = conn.model;
  if (conn.error) record.error = conn.error;
  if (opts.capabilities) {
    record.capabilities = conn.reachable
      ? await probeCapabilities(profile, timeoutMs)
      : { tools: false, vision: false, jsonMode: false, stream: false };
  }
  return record;
}
