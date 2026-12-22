/**
 * 可选可观测性（v1.6 §13.4 V7）：OTLP/HTTP 追踪 + Sentry/GlitchTip 兼容错误上报。
 * ---------------------------------------------------------------------------
 * 设计原则：
 * - **默认关闭**：未设置 OTEL_EXPORTER_OTLP_ENDPOINT / GLITCHTIP_DSN / SENTRY_DSN 时所有方法都是无副作用 no-op。
 * - **隔离失败**：所有导出都用内置 fetch + 短超时 + try/catch + 有限队列 + 连续失败熔断；
 *   观测端不可用、超时或返回 5xx 时业务代码不受影响（调用方从不等待网络）。
 * - **脱敏**：只发送路由模板、方法、状态码、耗时、请求号等低敏字段；不发送查询串、请求体、
 *   令牌、附件内容、账单/聊天正文。错误消息/堆栈先经 scrubText 清理并截断。
 * - **资源有界**：span 队列上限 maxQueue（默认 200），超过丢弃并计数；队列达到 batchSize 或定时器触发时批量发送。
 *
 * 环境变量：
 *   OTEL_EXPORTER_OTLP_ENDPOINT  例 http://collector:4318（自动补 /v1/traces；也可写完整 .../v1/traces）
 *   OTEL_SERVICE_NAME            默认 lifeos-server
 *   OTEL_SAMPLING_RATIO          0..1，默认 0.1
 *   OTEL_SDK_DISABLED=true       显式禁用（即便配置了 endpoint）
 *   GLITCHTIP_DSN / SENTRY_DSN   标准 DSN：https://<key>@<host>/<project>
 *   超时/熔断可在 createTelemetry options 中覆盖（测试用），默认 timeout 2000ms / 3 次失败熔断 60s。
 */
import { randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { scrubText } from './redact.js';

const DEFAULT_BATCH_SIZE = 20;
const DEFAULT_MAX_QUEUE = 200;
const DEFAULT_TIMEOUT_MS = 2000;
const DEFAULT_FAILURE_THRESHOLD = 3;
const DEFAULT_CIRCUIT_RESET_MS = 60_000;

export type TelemetryEnv = Record<string, string | undefined>;

export type TelemetryOptions = {
  env?: TelemetryEnv;
  fetchImpl?: typeof fetch;
  now?: () => number;
  random?: () => number;
  flushIntervalMs?: number;
  batchSize?: number;
  maxQueue?: number;
  timeoutMs?: number;
  failureThreshold?: number;
  circuitResetMs?: number;
  serverVersion?: string;
};

export type TelemetryStatus = {
  otel: {
    enabled: boolean;
    endpoint_configured: boolean;
    service_name: string;
    sampling_ratio: number;
    queue_length: number;
    exported_spans: number;
    dropped_spans: number;
    failures: number;
    circuit_open: boolean;
  };
  error_reporter: {
    enabled: boolean;
    dsn_configured: boolean;
    sent: number;
    failures: number;
    circuit_open: boolean;
  };
};

type Span = {
  traceId: string;
  spanId: string;
  name: string;
  startUnixNano: string;
  endUnixNano: string;
  attributes: Array<{ key: string; value: Record<string, string | number> }>;
  error: boolean;
};

type SentryTarget = { url: string; key: string };

class CircuitBreaker {
  failures = 0;
  openUntil = 0;
  constructor(
    private readonly threshold: number,
    private readonly resetMs: number,
  ) {}
  allow(now: number): boolean {
    return now >= this.openUntil;
  }
  onSuccess(): void {
    this.failures = 0;
    this.openUntil = 0;
  }
  onFailure(now: number): void {
    this.failures += 1;
    if (this.failures >= this.threshold) {
      this.openUntil = now + this.resetMs;
    }
  }
  get isOpen(): boolean {
    return this.openUntil > 0;
  }
}

function readServerVersion(): string {
  try {
    const raw = readFileSync(new URL('../../package.json', import.meta.url), 'utf8');
    const pkg = JSON.parse(raw) as { version?: string };
    return typeof pkg.version === 'string' ? pkg.version : 'unknown';
  } catch {
    return 'unknown';
  }
}

function resolveTracesUrl(endpoint: string): string {
  const trimmed = endpoint.trim().replace(/\/+$/, '');
  if (/\/v1\/traces$/i.test(trimmed)) return trimmed;
  return `${trimmed}/v1/traces`;
}

export function parseSentryDsn(dsn: string | undefined): SentryTarget | null {
  if (!dsn || !dsn.trim()) return null;
  try {
    const u = new URL(dsn.trim());
    const key = u.username;
    const project = u.pathname.replace(/^\/+/, '');
    if (!key || !project) return null;
    return { url: `${u.protocol}//${u.host}/api/${project}/envelope/`, key };
  } catch {
    return null;
  }
}

function attr(key: string, value: string | number): { key: string; value: Record<string, string | number> } {
  if (typeof value === 'number' && Number.isFinite(value)) return { key, value: { intValue: Math.round(value) } };
  return { key, value: { stringValue: String(value) } };
}

function sanitizeRoute(route: string): string {
  if (!route || !route.startsWith('/')) return 'unmatched';
  // 防御：即便调用方误传了完整 URL/查询串，也只保留路径中的模板部分
  return route.split('?')[0]!.slice(0, 120);
}

export class Telemetry {
  readonly otelEnabled: boolean;
  readonly sentryEnabled: boolean;
  readonly serviceName: string;
  readonly samplingRatio: number;
  readonly tracesUrl: string | null;
  readonly sentryTarget: SentryTarget | null;
  private readonly endpointConfigured: boolean;

  private readonly fetchImpl: typeof fetch | undefined;
  private readonly now: () => number;
  private readonly random: () => number;
  private readonly timeoutMs: number;
  private readonly batchSize: number;
  private readonly maxQueue: number;
  private readonly flushIntervalMs: number;
  private readonly version: string;
  private readonly otelBreaker: CircuitBreaker;
  private readonly sentryBreaker: CircuitBreaker;

  private queue: Span[] = [];
  private timer: ReturnType<typeof setInterval> | null = null;
  private flushing: Promise<void> | null = null;
  private exportedSpans = 0;
  private droppedSpans = 0;
  private otelFailures = 0;
  private sentrySent = 0;
  private sentryFailures = 0;
  private inflight: Promise<void>[] = [];
  private closed = false;

  constructor(options: TelemetryOptions = {}) {
    const env = options.env ?? process.env;
    this.serviceName = (env['OTEL_SERVICE_NAME'] ?? '').trim() || 'lifeos-server';
    const ratioRaw = Number.parseFloat((env['OTEL_SAMPLING_RATIO'] ?? '').trim());
    this.samplingRatio = Number.isFinite(ratioRaw) ? Math.min(1, Math.max(0, ratioRaw)) : 0.1;
    const disabled = String(env['OTEL_SDK_DISABLED'] ?? '').toLowerCase() === 'true';
    const endpoint = (env['OTEL_EXPORTER_OTLP_ENDPOINT'] ?? '').trim();
    this.endpointConfigured = endpoint.length > 0;
    this.otelEnabled = !disabled && endpoint.length > 0;
    this.tracesUrl = this.otelEnabled ? resolveTracesUrl(endpoint) : null;
    const dsnRaw = (env['GLITCHTIP_DSN'] ?? env['SENTRY_DSN'] ?? '').trim();
    this.sentryTarget = parseSentryDsn(dsnRaw);
    this.sentryEnabled = !!this.sentryTarget;

    this.fetchImpl = options.fetchImpl ?? (typeof fetch === 'function' ? fetch.bind(globalThis) : undefined);
    this.now = options.now ?? (() => Date.now());
    this.random = options.random ?? Math.random;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.batchSize = Math.max(1, options.batchSize ?? DEFAULT_BATCH_SIZE);
    this.maxQueue = Math.max(1, options.maxQueue ?? DEFAULT_MAX_QUEUE);
    this.flushIntervalMs = options.flushIntervalMs ?? 5000;
    this.version = options.serverVersion ?? readServerVersion();
    const threshold = Math.max(1, options.failureThreshold ?? DEFAULT_FAILURE_THRESHOLD);
    const resetMs = options.circuitResetMs ?? DEFAULT_CIRCUIT_RESET_MS;
    this.otelBreaker = new CircuitBreaker(threshold, resetMs);
    this.sentryBreaker = new CircuitBreaker(threshold, resetMs);

    if (this.otelEnabled && this.flushIntervalMs > 0) {
      this.timer = setInterval(() => {
        void this.flush();
      }, this.flushIntervalMs);
      // 不阻止进程退出
      (this.timer as { unref?: () => void }).unref?.();
    }
  }

  /** 记录一次 HTTP 请求：按采样率写入 span；不抛错、不阻塞 */
  recordHttpRequest(input: {
    requestId?: string;
    method: string;
    route: string;
    status: number;
    durationMs: number;
    startTimeMs?: number;
  }): void {
    if (!this.otelEnabled || this.closed) return;
    try {
      if (this.samplingRatio <= 0) return;
      if (this.samplingRatio < 1 && this.random() >= this.samplingRatio) return;
      const end = this.now();
      const start = input.startTimeMs !== undefined && Number.isFinite(input.startTimeMs) ? input.startTimeMs : end - Math.max(0, input.durationMs);
      const route = sanitizeRoute(input.route);
      const span: Span = {
        traceId: randomBytes(16).toString('hex'),
        spanId: randomBytes(8).toString('hex'),
        name: `${input.method.toUpperCase()} ${route}`,
        startUnixNano: `${BigInt(Math.max(0, Math.round(start))) * 1_000_000n}`,
        endUnixNano: `${BigInt(Math.max(0, Math.round(end))) * 1_000_000n}`,
        attributes: [
          attr('http.request.method', input.method.toUpperCase()),
          attr('http.route', route),
          attr('http.response.status_code', input.status),
          attr('lifeos.request_id', scrubText(input.requestId ?? '', 80)),
          attr('service.name', this.serviceName),
        ],
        error: input.status >= 500,
      };
      if (this.queue.length >= this.maxQueue) {
        this.queue.shift();
        this.droppedSpans += 1;
      }
      this.queue.push(span);
      if (this.queue.length >= this.batchSize) void this.flush();
    } catch {
      /* 观测代码任何异常都不得影响业务 */
    }
  }

  /** 上报一条错误事件（先脱敏，再按配置发送到 Sentry/GlitchTip 兼容端点）；失败静默 */
  captureError(err: unknown, context: { route?: string; requestId?: string } = {}): void {
    if (!this.sentryEnabled || !this.sentryTarget || this.closed) return;
    try {
      const now = this.now();
      if (!this.sentryBreaker.allow(now)) return;
      const message = scrubText(err instanceof Error ? err.message : err, 500) || 'unknown error';
      const name = err instanceof Error ? err.name.slice(0, 80) : 'Error';
      const rawStack = err instanceof Error && err.stack ? err.stack : '';
      const stack = rawStack
        .split('\n')
        .slice(0, 8)
        .map((line) => scrubText(line, 240))
        .join('\n');
      const eventId = randomBytes(16).toString('hex');
      const tags: Record<string, string> = { service: this.serviceName };
      if (context.route) tags['route'] = sanitizeRoute(context.route);
      if (context.requestId) tags['request_id'] = scrubText(context.requestId, 80);
      const event = {
        event_id: eventId,
        timestamp: Math.floor(now / 1000),
        platform: 'node',
        level: 'error',
        logger: 'lifeos-server',
        release: `lifeos-server@${this.version}`,
        message: { formatted: message },
        exception: { values: [{ type: name, value: message, stacktrace: { frames: [] }, mechanism: { handled: true } }] },
        tags,
      };
      if (stack) {
        (event.exception.values[0] as Record<string, unknown>)['stacktrace'] = {
          frames: stack.split('\n').map((line) => ({ filename: line.trim().slice(0, 240) })),
        };
      }
      const body = `${JSON.stringify({ event_id: eventId, sent_at: new Date(now).toISOString() })}\n{"type":"event"}\n${JSON.stringify(event)}\n`;
      const target = this.sentryTarget;
      const headers: Record<string, string> = {
        'content-type': 'application/x-sentry-envelope',
        'x-sentry-auth': `Sentry sentry_version=7, sentry_client=lifeos-telemetry/1.0, sentry_key=${target.key}`,
      };
      const p = this.send(target.url, body, headers)
        .then((ok) => {
          if (ok) {
            this.sentrySent += 1;
            this.sentryBreaker.onSuccess();
          } else {
            this.sentryFailures += 1;
            this.sentryBreaker.onFailure(this.now());
          }
        })
        .catch(() => {
          this.sentryFailures += 1;
          this.sentryBreaker.onFailure(this.now());
        });
      this.inflight.push(p);
      void p.finally(() => {
        const idx = this.inflight.indexOf(p);
        if (idx >= 0) this.inflight.splice(idx, 1);
      });
    } catch {
      /* 忽略 */
    }
  }

  /** 发送队列中的 span；从不 reject。并发调用会等待同一轮发送完成后再检查队列。 */
  async flush(): Promise<void> {
    while (this.flushing) {
      try {
        await this.flushing;
      } catch {
        /* ignore */
      }
    }
    if (!this.otelEnabled || !this.tracesUrl) return;
    if (this.queue.length === 0) return;
    const p = this.drainQueue().finally(() => {
      if (this.flushing === p) this.flushing = null;
    });
    this.flushing = p;
    await p;
  }

  private async drainQueue(): Promise<void> {
    while (this.queue.length > 0) {
      const now = this.now();
      if (!this.otelBreaker.allow(now)) {
        // 熔断中：丢弃排队 span（保持内存有界），不发起网络请求
        this.droppedSpans += this.queue.length;
        this.queue = [];
        return;
      }
      const batch = this.queue.splice(0, this.queue.length);
      if (!this.fetchImpl) {
        this.droppedSpans += batch.length;
        continue;
      }
      const payload = {
        resourceSpans: [
          {
            resource: {
              attributes: [
                { key: 'service.name', value: { stringValue: this.serviceName } },
                { key: 'service.version', value: { stringValue: this.version } },
              ],
            },
            scopeSpans: [
              {
                scope: { name: 'lifeos-server', version: this.version },
                spans: batch.map((s) => ({
                  traceId: s.traceId,
                  spanId: s.spanId,
                  name: s.name,
                  kind: 2,
                  startTimeUnixNano: s.startUnixNano,
                  endTimeUnixNano: s.endUnixNano,
                  attributes: s.attributes,
                  status: { code: s.error ? 2 : 1 },
                })),
              },
            ],
          },
        ],
      };
      try {
        const ok = await this.send(this.tracesUrl!, JSON.stringify(payload), { 'content-type': 'application/json' });
        if (ok) {
          this.exportedSpans += batch.length;
          this.otelBreaker.onSuccess();
        } else {
          this.otelFailures += 1;
          this.droppedSpans += batch.length;
          this.otelBreaker.onFailure(this.now());
        }
      } catch {
        this.otelFailures += 1;
        this.droppedSpans += batch.length;
        this.otelBreaker.onFailure(this.now());
      }
    }
  }

  /** 等待在途的导出（app 关闭 / 测试用）；带超时上限，永不 reject */
  async close(): Promise<void> {
    this.closed = true;
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
    try {
      await this.flush();
    } catch {
      /* ignore */
    }
    if (this.inflight.length > 0) {
      await Promise.race([
        Promise.allSettled(this.inflight.slice()),
        new Promise<void>((resolve) => {
          const t = setTimeout(resolve, Math.min(this.timeoutMs, 1000));
          (t as { unref?: () => void }).unref?.();
        }),
      ]);
    }
  }

  status(): TelemetryStatus {
    const now = this.now();
    // 注意：不返回 endpoint / DSN 原值，只给开关状态
    return {
      otel: {
        enabled: this.otelEnabled,
        endpoint_configured: this.endpointConfigured,
        service_name: this.serviceName,
        sampling_ratio: this.samplingRatio,
        queue_length: this.queue.length,
        exported_spans: this.exportedSpans,
        dropped_spans: this.droppedSpans,
        failures: this.otelFailures,
        circuit_open: this.otelBreaker.isOpen && !this.otelBreaker.allow(now),
      },
      error_reporter: {
        enabled: this.sentryEnabled,
        dsn_configured: this.sentryEnabled,
        sent: this.sentrySent,
        failures: this.sentryFailures,
        circuit_open: this.sentryBreaker.isOpen && !this.sentryBreaker.allow(now),
      },
    };
  }

  private async send(url: string, body: string, headers: Record<string, string>): Promise<boolean> {
    const f = this.fetchImpl;
    if (!f) throw new Error('fetch unavailable');
    let controller: AbortController | null = null;
    let timer: ReturnType<typeof setTimeout> | null = null;
    try {
      if (typeof AbortSignal !== 'undefined' && typeof AbortSignal.timeout === 'function') {
        const res = await f(url, { method: 'POST', headers, body, signal: AbortSignal.timeout(this.timeoutMs) });
        return res.ok;
      }
      controller = new AbortController();
      timer = setTimeout(() => controller?.abort(), this.timeoutMs);
      (timer as { unref?: () => void }).unref?.();
      const res = await f(url, { method: 'POST', headers, body, signal: controller.signal });
      return res.ok;
    } finally {
      if (timer) clearTimeout(timer);
    }
  }
}

/** 工厂：按给定 env / deps 创建独立遥测实例（测试/嵌入用）；未配置 env 时自动退化为 no-op */
export function createTelemetry(options: TelemetryOptions = {}): Telemetry {
  return new Telemetry(options);
}

let singleton: Telemetry | null = null;

/** 进程级单例（首次调用时按当前 env 初始化；测试可 resetTelemetryForTests） */
export function getTelemetry(): Telemetry {
  if (!singleton) singleton = new Telemetry();
  return singleton;
}

export function resetTelemetryForTests(): void {
  if (singleton) {
    void singleton.close();
  }
  singleton = null;
}
