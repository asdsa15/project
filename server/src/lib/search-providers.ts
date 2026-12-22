/**
 * §10.2 S1 搜索提供方与正文提取适配层。
 *
 * - SearXNG JSON API 适配：SEARXNG_URL / SEARXNG_API_KEY / SEARXNG_TIMEOUT_MS（全部可选）；
 * - 域名允许/拒绝策略（SEARCH_DOMAIN_ALLOW / SEARCH_DOMAIN_DENY 或调用参数）、时间范围（day/week/month/year）、
 *   归一化去重、每个提供方独立超时；
 * - SearXNG 已配置时优先使用；失败/超时/0 结果自动回退现有 Bing/360/百度（webSearch），保证搜索仍可用并标记 degraded；
 * - 正文提取可插拔 ContentExtractor：Jina Reader（HTTP）、Firecrawl（HTTP）、Trafilatura / Crawl4AI（本地命令，
 *   未配置则禁用）；未配置任何提取器时不会发起外部抓取；
 * - 所有外部抓取复用/加强 web-search 的 URL 安全守卫：仅 http/https、禁止 URL 凭据、禁止私网/回环/链路本地/元数据
 *   地址、重定向逐跳校验（fetchSafeCustomUrl）。
 */
import { execFile } from 'node:child_process';
import { env } from '../config.js';
import {
  fetchSafeCustomUrl,
  isSafePublicUrl,
  normalizePublishedAt,
  stripHtmlTags,
  withDeadline,
  webSearch,
  type SearchHit,
} from './web-search.js';

export type SearchTimeRange = 'day' | 'week' | 'month' | 'year';
export const SEARCH_TIME_RANGES: readonly SearchTimeRange[] = ['day', 'week', 'month', 'year'];

export type SearchProviderMeta = {
  provider: string;
  ok: boolean;
  count: number;
  elapsed_ms: number;
  error?: string;
  /** true = 该提供方失败/超时后使用了回退引擎 */
  degraded?: boolean;
};

export type SearchConfig = {
  searxngUrl: string | null;
  searxngApiKey: string | null;
  searxngTimeoutMs: number;
  domainAllow: string[];
  domainDeny: string[];
};

export function parseDomainList(raw: string | undefined | null): string[] {
  if (!raw) return [];
  return raw
    .split(/[\s,;，；]+/)
    .map((s) => s.trim().toLowerCase().replace(/^https?:\/\//, '').replace(/\/.*$/, '').replace(/^\./, ''))
    .filter((s) => s.length > 0 && /^[a-z0-9.-]+$/.test(s));
}

export function getSearchConfig(overrides: Partial<SearchConfig> = {}): SearchConfig {
  const searxngUrl = (overrides.searxngUrl ?? env.SEARXNG_URL ?? '').trim().replace(/\/+$/, '');
  return {
    searxngUrl: searxngUrl || null,
    searxngApiKey: (overrides.searxngApiKey ?? env.SEARXNG_API_KEY ?? '').trim() || null,
    searxngTimeoutMs: overrides.searxngTimeoutMs ?? env.SEARXNG_TIMEOUT_MS,
    domainAllow: overrides.domainAllow ?? parseDomainList(env.SEARCH_DOMAIN_ALLOW),
    domainDeny: overrides.domainDeny ?? parseDomainList(env.SEARCH_DOMAIN_DENY),
  };
}

export function hostOfUrl(raw: string): string {
  try {
    return new URL(raw).hostname.toLowerCase().replace(/^www\./, '');
  } catch {
    return '';
  }
}

function hostMatches(host: string, domain: string): boolean {
  return host === domain || host.endsWith(`.${domain}`);
}

/** 域名策略：deny 永远优先；allow 非空时必须命中 allow。 */
export function isDomainAllowed(url: string, policy: { allow?: string[]; deny?: string[] } = {}): boolean {
  const host = hostOfUrl(url);
  if (!host) return false;
  const deny = (policy.deny ?? []).map((d) => d.toLowerCase()).filter(Boolean);
  const allow = (policy.allow ?? []).map((d) => d.toLowerCase()).filter(Boolean);
  if (deny.some((d) => hostMatches(host, d))) return false;
  if (allow.length > 0 && !allow.some((d) => hostMatches(host, d))) return false;
  return true;
}

/** 归一化 URL 去重键：去 fragment / 跟踪参数 / 末尾斜杠，主机小写。 */
export function normalizeSearchUrlKey(raw: string): string {
  try {
    const u = new URL(raw.trim());
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return '';
    const drop = new Set(['utm_source', 'utm_medium', 'utm_campaign', 'utm_term', 'utm_content', 'from', 'spm', 'source', 'ref', 'fbclid', 'gclid']);
    const params = [...u.searchParams.entries()].filter(([k]) => !drop.has(k.toLowerCase()));
    const qs = params.length > 0 ? `?${params.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&')}` : '';
    const path = u.pathname.replace(/\/+$/, '') || '/';
    return `${u.protocol}//${u.hostname.toLowerCase()}${u.port ? `:${u.port}` : ''}${path}${qs}`;
  } catch {
    return '';
  }
}

function normalizeTitleKey(title: string): string {
  return title
    .replace(/\s+/g, '')
    .replace(/[（(]转载[)）]|_百度百科$/g, '')
    .toLowerCase()
    .slice(0, 24);
}

/** 搜索命中去重（归一化 URL + 标题前缀），保留首次出现顺序。 */
export function dedupeSearchHits(hits: SearchHit[]): SearchHit[] {
  const out: SearchHit[] = [];
  const seenUrl = new Set<string>();
  const seenTitle = new Set<string>();
  for (const hit of hits ?? []) {
    if (!hit || typeof hit.title !== 'string' || typeof hit.url !== 'string') continue;
    const urlKey = normalizeSearchUrlKey(hit.url);
    const titleKey = normalizeTitleKey(hit.title);
    if (!urlKey) continue;
    if (seenUrl.has(urlKey) || (titleKey && seenTitle.has(titleKey))) continue;
    seenUrl.add(urlKey);
    if (titleKey) seenTitle.add(titleKey);
    out.push(hit);
  }
  return out;
}

export function filterHitsByDomain(hits: SearchHit[], policy: { allow?: string[]; deny?: string[] }): SearchHit[] {
  return hits.filter((h) => isSafePublicUrl(h.url) && isDomainAllowed(h.url, policy));
}

/* -------------------------------------------------------------------------- */
/* SearXNG 适配                                                                */
/* -------------------------------------------------------------------------- */

export type SearxngResult = {
  title?: string;
  url?: string;
  content?: string;
  engine?: string;
  engines?: string[];
  category?: string;
  publishedDate?: string | null;
  pubdate?: string | null;
  published_at?: string | null;
};

export function buildSearxngUrl(
  baseUrl: string,
  query: string,
  params: { timeRange?: SearchTimeRange | null; categories?: string; language?: string } = {},
): string {
  const base = baseUrl.trim().replace(/\/+$/, '');
  const qs = new URLSearchParams();
  qs.set('q', query);
  qs.set('format', 'json');
  qs.set('pageno', '1');
  qs.set('categories', params.categories ?? 'general');
  qs.set('language', params.language ?? 'zh-CN');
  if (params.timeRange) qs.set('time_range', params.timeRange);
  return `${base}/search?${qs.toString()}`;
}

export type SearxngOptions = {
  baseUrl?: string;
  apiKey?: string | null;
  timeoutMs?: number;
  timeRange?: SearchTimeRange | null;
  limit?: number;
  categories?: string;
  domainAllow?: string[];
  domainDeny?: string[];
  fetchImpl?: typeof fetch;
};

export async function searxngSearch(query: string, opts: SearxngOptions = {}): Promise<SearchHit[]> {
  const clean = query.trim();
  if (!clean) return [];
  const baseUrl = (opts.baseUrl ?? env.SEARXNG_URL ?? '').trim();
  if (!baseUrl) throw new Error('SearXNG 未配置');
  const timeoutMs = opts.timeoutMs ?? env.SEARXNG_TIMEOUT_MS;
  const url = buildSearxngUrl(baseUrl, clean, { timeRange: opts.timeRange ?? null, categories: opts.categories });
  const doFetch = opts.fetchImpl ?? fetch;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const apiKey = opts.apiKey ?? (env.SEARXNG_API_KEY ?? '').trim();
    const res = await doFetch(url, {
      headers: {
        Accept: 'application/json',
        ...(apiKey ? { 'X-API-Key': apiKey, Authorization: `Bearer ${apiKey}` } : {}),
      },
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const data = (await res.json()) as { results?: SearxngResult[] };
    const list = Array.isArray(data.results) ? data.results : [];
    const limit = Math.max(1, Math.min(opts.limit ?? 8, 20));
    const hits: SearchHit[] = [];
    for (const r of list) {
      if (hits.length >= limit) break;
      const rawUrl = typeof r.url === 'string' ? r.url.trim() : '';
      const title = stripHtmlTags(String(r.title ?? '')).trim();
      if (!rawUrl || !title) continue;
      if (!isSafePublicUrl(rawUrl)) continue;
      if (!isDomainAllowed(rawUrl, { allow: opts.domainAllow ?? [], deny: opts.domainDeny ?? [] })) continue;
      const engine = r.engine || (Array.isArray(r.engines) ? r.engines[0] : '') || 'search';
      hits.push({
        title: title.slice(0, 200),
        snippet: stripHtmlTags(String(r.content ?? '')).trim().slice(0, 240),
        url: rawUrl,
        source: `SearXNG·${engine}`,
        published_at: normalizePublishedAt(r.publishedDate ?? r.pubdate ?? r.published_at ?? null),
        provider: 'searxng',
        category: r.category || 'general',
      });
    }
    return dedupeSearchHits(hits);
  } finally {
    clearTimeout(timer);
  }
}

/* -------------------------------------------------------------------------- */
/* 多提供方聚合 + 回退                                                         */
/* -------------------------------------------------------------------------- */

export type DetailedSearchResult = {
  hits: SearchHit[];
  providers: SearchProviderMeta[];
  degraded: boolean;
  provider_errors: Record<string, string>;
  time_range: SearchTimeRange | null;
};

export type DetailedSearchOptions = {
  limit?: number;
  timeRange?: SearchTimeRange | null;
  domainAllow?: string[];
  domainDeny?: string[];
  /** 显式禁用某些提供方（如已停用的来源），被禁用的提供方直接跳过且不阻塞 */
  disabledProviders?: string[];
  /** 测试注入 */
  config?: Partial<SearchConfig>;
  searxngFetchImpl?: typeof fetch;
  fallback?: (query: string, limit: number) => Promise<SearchHit[]>;
  fallbackTimeoutMs?: number;
  /** 仅用 SearXNG，不回退（测试用） */
  noFallback?: boolean;
};

/**
 * 多提供方搜索（S1）：
 *  - SearXNG 已配置且未被禁用：先走 SearXNG（独立超时）；
 *  - SearXNG 失败/超时/0 结果：回退现有引擎（Bing/360/百度），degraded=true 并记录 provider_errors；
 *  - SearXNG 未配置：直接走现有引擎，providers 标记 legacy；
 *  - 统一做域名策略过滤与归一化去重。
 */
export async function searchWebDetailed(query: string, opts: DetailedSearchOptions = {}): Promise<DetailedSearchResult> {
  const clean = query.trim();
  const limit = Math.max(1, Math.min(opts.limit ?? 6, 20));
  const cfg = getSearchConfig(opts.config);
  const disabled = new Set((opts.disabledProviders ?? []).map((p) => p.toLowerCase()));
  const allow = opts.domainAllow ?? cfg.domainAllow;
  const deny = opts.domainDeny ?? cfg.domainDeny;
  const providers: SearchProviderMeta[] = [];
  const providerErrors: Record<string, string> = {};
  const timeRange = opts.timeRange ?? null;

  const runFallback = async (): Promise<SearchHit[]> => {
    if (opts.noFallback) return [];
    const fn = opts.fallback ?? ((q: string, l: number) => webSearch(q, l));
    const started = Date.now();
    const hits = await withDeadline(Promise.resolve().then(() => fn(clean, limit)), opts.fallbackTimeoutMs ?? 9000, [] as SearchHit[]);
    const tagged = hits.map((h) => ({ ...h, provider: h.provider ?? 'legacy' }));
    providers.push({ provider: 'legacy', ok: tagged.length > 0, count: tagged.length, elapsed_ms: Date.now() - started });
    return tagged;
  };

  const searxngUsable = !!cfg.searxngUrl && !disabled.has('searxng');
  if (!searxngUsable) {
    if (cfg.searxngUrl && disabled.has('searxng')) {
      providers.push({ provider: 'searxng', ok: false, count: 0, elapsed_ms: 0, error: 'disabled' });
      providerErrors['searxng'] = 'disabled';
    }
    const raw = await runFallback();
    const hits = dedupeSearchHits(filterHitsByDomain(raw, { allow, deny })).slice(0, limit + 2);
    return { hits, providers, degraded: false, provider_errors: providerErrors, time_range: timeRange };
  }

  const started = Date.now();
  let searxHits: SearchHit[] = [];
  let searxError: string | null = null;
  try {
    searxHits = await withDeadline(
      searxngSearch(clean, {
        baseUrl: cfg.searxngUrl ?? undefined,
        apiKey: cfg.searxngApiKey,
        timeoutMs: cfg.searxngTimeoutMs,
        timeRange,
        limit: limit + 2,
        domainAllow: allow,
        domainDeny: deny,
        ...(opts.searxngFetchImpl ? { fetchImpl: opts.searxngFetchImpl } : {}),
      }),
      cfg.searxngTimeoutMs + 500,
      [] as SearchHit[],
    );
  } catch (err) {
    searxError = err instanceof Error ? err.message : String(err);
  }
  const searxOk = searxHits.length > 0;
  if (searxOk) {
    providers.push({ provider: 'searxng', ok: true, count: searxHits.length, elapsed_ms: Date.now() - started });
    const hits = dedupeSearchHits(filterHitsByDomain(searxHits, { allow, deny })).slice(0, limit + 2);
    return { hits, providers, degraded: false, provider_errors: providerErrors, time_range: timeRange };
  }
  const reason = searxError ?? 'no_results';
  providerErrors['searxng'] = reason;
  providers.push({ provider: 'searxng', ok: false, count: 0, elapsed_ms: Date.now() - started, error: reason, degraded: true });
  // 回退现有引擎：保证搜索仍能返回
  const fallbackRaw = await runFallback();
  const merged = dedupeSearchHits(filterHitsByDomain(fallbackRaw, { allow, deny })).slice(0, limit + 2);
  return {
    hits: merged,
    providers,
    degraded: true,
    provider_errors: providerErrors,
    time_range: timeRange,
  };
}

/* -------------------------------------------------------------------------- */
/* 正文提取（可插拔 ContentExtractor）                                          */
/* -------------------------------------------------------------------------- */

export type ExtractCallOptions = {
  timeoutMs?: number;
  maxChars?: number;
  fetchImpl?: typeof fetch;
  /** 测试注入：本地命令执行器（默认 execFile，不经 shell） */
  runCommand?: (command: string, args: string[], timeoutMs: number) => Promise<string>;
  apiKey?: string;
  /** Jina/Firecrawl 端点覆盖（测试用） */
  endpoint?: string;
  /** 测试注入：URL 安全校验（默认 isSafePublicUrl；生产不得关闭） */
  validateUrl?: (url: string) => boolean;
};

export type ExtractOutcome = {
  ok: boolean;
  url: string;
  extractor: string;
  text?: string;
  title?: string;
  chars?: number;
  truncated?: boolean;
  error?: string;
  /** 失败时 true：调用方应保留原搜索摘要并标注 summary_only */
  summary_only?: boolean;
};

export interface ContentExtractor {
  name: string;
  enabled: boolean;
  extract(url: string, opts?: ExtractCallOptions): Promise<ExtractOutcome>;
}

function ensureSafeTarget(url: string, opts: ExtractCallOptions): void {
  const validate = opts.validateUrl ?? isSafePublicUrl;
  if (!validate(url)) {
    const err = new Error('unsafe_url: 目标地址为私网/回环/非公网地址或包含凭据');
    (err as Error & { code?: string }).code = 'unsafe_url';
    throw err;
  }
}

function clipText(raw: string, maxChars: number): { text: string; truncated: boolean } {
  const text = raw.replace(/\r\n?/g, '\n').trim();
  if (text.length <= maxChars) return { text, truncated: false };
  return { text: text.slice(0, maxChars), truncated: true };
}

function parseJinaPayload(raw: string): { title?: string; text: string } {
  let text = raw;
  let title: string | undefined;
  const tm = /^Title:\s*(.+)$/m.exec(raw.slice(0, 500));
  if (tm) title = tm[1]!.trim();
  const marker = raw.indexOf('Markdown Content:');
  if (marker >= 0) text = raw.slice(marker + 'Markdown Content:'.length).trim();
  return { title, text: text.trim() };
}

/** Jina Reader（HTTP）：仅在配置 JINA_READER_API_KEY 或 JINA_READER_URL 时启用 */
export function createJinaReaderExtractor(overrides: { enabled?: boolean; apiKey?: string; endpoint?: string } = {}): ContentExtractor {
  const envEnabled = Boolean((env.JINA_READER_API_KEY ?? '').trim() || (env.JINA_READER_URL ?? '').trim());
  return {
    name: 'jina_reader',
    enabled: overrides.enabled ?? envEnabled,
    async extract(url, opts = {}) {
      try {
        ensureSafeTarget(url, opts);
        const template = opts.endpoint ?? overrides.endpoint ?? (env.JINA_READER_URL ?? '').trim() ?? '';
        const readerUrl = (template || 'https://r.jina.ai/{url}').replace('{url}', url);
        if (!isSafePublicUrl(readerUrl) && !opts.endpoint && !overrides.endpoint) {
          return { ok: false, url, extractor: 'jina_reader', error: 'unsafe_reader_url', summary_only: true };
        }
        const key = opts.apiKey ?? overrides.apiKey ?? (env.JINA_READER_API_KEY ?? '').trim();
        const timeoutMs = opts.timeoutMs ?? env.JINA_READER_TIMEOUT_MS;
        const doFetch = opts.fetchImpl ?? fetch;
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
          const res = await doFetch(readerUrl, {
            headers: {
              Accept: 'text/plain, text/markdown, */*',
              ...(key ? { Authorization: `Bearer ${key}` } : {}),
            },
            signal: controller.signal,
          });
          if (!res.ok) return { ok: false, url, extractor: 'jina_reader', error: `HTTP ${res.status}`, summary_only: true };
          const raw = await res.text();
          const parsed = parseJinaPayload(raw);
          const clipped = clipText(parsed.text, opts.maxChars ?? 20000);
          if (!clipped.text) return { ok: false, url, extractor: 'jina_reader', error: 'empty_content', summary_only: true };
          return {
            ok: true,
            url,
            extractor: 'jina_reader',
            text: clipped.text,
            chars: clipped.text.length,
            truncated: clipped.truncated,
            ...(parsed.title ? { title: parsed.title } : {}),
          };
        } finally {
          clearTimeout(timer);
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        return { ok: false, url, extractor: 'jina_reader', error: msg, summary_only: true };
      }
    },
  };
}

/** Firecrawl（HTTP）：仅在配置 FIRECRAWL_API_KEY 时启用 */
export function createFirecrawlExtractor(overrides: { enabled?: boolean; apiKey?: string; endpoint?: string } = {}): ContentExtractor {
  const envEnabled = Boolean((env.FIRECRAWL_API_KEY ?? '').trim() || (env.FIRECRAWL_URL ?? '').trim());
  return {
    name: 'firecrawl',
    enabled: overrides.enabled ?? envEnabled,
    async extract(url, opts = {}) {
      try {
        ensureSafeTarget(url, opts);
        const endpoint = opts.endpoint ?? overrides.endpoint ?? ((env.FIRECRAWL_URL ?? '').trim() || 'https://api.firecrawl.dev/v1/scrape');
        const key = opts.apiKey ?? overrides.apiKey ?? (env.FIRECRAWL_API_KEY ?? '').trim();
        const timeoutMs = opts.timeoutMs ?? env.FIRECRAWL_TIMEOUT_MS;
        const doFetch = opts.fetchImpl ?? fetch;
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
          const res = await doFetch(endpoint, {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              ...(key ? { Authorization: `Bearer ${key}` } : {}),
            },
            body: JSON.stringify({ url, formats: ['markdown'] }),
            signal: controller.signal,
          });
          if (!res.ok) return { ok: false, url, extractor: 'firecrawl', error: `HTTP ${res.status}`, summary_only: true };
          const data = (await res.json()) as { success?: boolean; data?: { markdown?: string; content?: string; metadata?: { title?: string } } };
          const raw = String(data.data?.markdown ?? data.data?.content ?? '');
          const clipped = clipText(raw, opts.maxChars ?? 20000);
          if (!clipped.text) return { ok: false, url, extractor: 'firecrawl', error: 'empty_content', summary_only: true };
          return {
            ok: true,
            url,
            extractor: 'firecrawl',
            text: clipped.text,
            chars: clipped.text.length,
            truncated: clipped.truncated,
            ...(data.data?.metadata?.title ? { title: data.data.metadata.title } : {}),
          };
        } finally {
          clearTimeout(timer);
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        return { ok: false, url, extractor: 'firecrawl', error: msg, summary_only: true };
      }
    },
  };
}

/** 简单命令拆分（支持单/双引号，不支持管道与 shell 语法 → 避免命令注入） */
export function splitCommandSpec(spec: string): string[] {
  const out: string[] = [];
  let cur = '';
  let quote: '"' | "'" | null = null;
  for (let i = 0; i < spec.length; i++) {
    const ch = spec[i]!;
    if (quote) {
      if (ch === quote) quote = null;
      else cur += ch;
    } else if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (/\s/.test(ch)) {
      if (cur) {
        out.push(cur);
        cur = '';
      }
    } else {
      cur += ch;
    }
  }
  if (cur) out.push(cur);
  return out;
}

const defaultExecFile = (command: string, args: string[], timeoutMs: number): Promise<string> =>
  new Promise((resolve, reject) => {
    execFile(command, args, { timeout: timeoutMs, maxBuffer: 2 * 1024 * 1024, windowsHide: true }, (err, stdout) => {
      if (err) reject(err);
      else resolve(String(stdout ?? ''));
    });
  });

/** 本地命令提取（Trafilatura / Crawl4AI）：未配置命令则禁用；通过 execFile 传参，不经过 shell */
export function createCommandExtractor(name: string, commandSpec: string, overrides: { enabled?: boolean } = {}): ContentExtractor {
  const enabled = overrides.enabled ?? Boolean(commandSpec.trim());
  return {
    name,
    enabled,
    async extract(url, opts = {}) {
      try {
        ensureSafeTarget(url, opts);
        if (!commandSpec.trim()) return { ok: false, url, extractor: name, error: 'not_configured', summary_only: true };
        const parts = splitCommandSpec(commandSpec);
        if (parts.length === 0) return { ok: false, url, extractor: name, error: 'not_configured', summary_only: true };
        const [cmd, ...rest] = parts as [string, ...string[]];
        let replaced = false;
        const args = rest.map((a) => {
          if (a.includes('{url}')) {
            replaced = true;
            return a.replace('{url}', url);
          }
          return a;
        });
        if (!replaced) args.push(url);
        const run = opts.runCommand ?? defaultExecFile;
        const timeoutMs = opts.timeoutMs ?? env.EXTRACT_TIMEOUT_MS;
        const raw = await run(cmd, args, timeoutMs);
        const clipped = clipText(String(raw ?? ''), opts.maxChars ?? 20000);
        if (!clipped.text) return { ok: false, url, extractor: name, error: 'empty_content', summary_only: true };
        return {
          ok: true,
          url,
          extractor: name,
          text: clipped.text,
          chars: clipped.text.length,
          truncated: clipped.truncated,
        };
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        return { ok: false, url, extractor: name, error: msg, summary_only: true };
      }
    },
  };
}

export function getContentExtractors(): ContentExtractor[] {
  return [
    createJinaReaderExtractor(),
    createFirecrawlExtractor(),
    createCommandExtractor('trafilatura', (env.TRAFILATURA_CMD ?? '').trim()),
    createCommandExtractor('crawl4ai', (env.CRAWL4AI_CMD ?? '').trim()),
  ];
}

export type ExtractContentOptions = ExtractCallOptions & {
  /** 指定只使用某个提取器（名称） */
  extractor?: string;
  /** 测试注入提取器列表 */
  extractors?: ContentExtractor[];
  /** 允许不安全目标（仅测试用，生产禁止） */
  allowUnsafeForTest?: boolean;
};

/** 正文提取入口：验证目标 URL → 依次尝试已启用提取器；失败不抛错，返回 summary_only=true。 */
export async function extractContent(url: string, opts: ExtractContentOptions = {}): Promise<ExtractOutcome> {
  const safeOpts: ExtractCallOptions = opts.allowUnsafeForTest ? { ...opts, validateUrl: () => true } : opts;
  if (!opts.allowUnsafeForTest && !isSafePublicUrl(url)) {
    return { ok: false, url, extractor: opts.extractor ?? 'none', error: 'unsafe_url', summary_only: true };
  }
  const all = opts.extractors ?? getContentExtractors();
  const candidates = (opts.extractor ? all.filter((e) => e.name === opts.extractor) : all).filter((e) => e.enabled);
  if (candidates.length === 0) {
    return { ok: false, url, extractor: 'none', error: 'no_extractor_configured', summary_only: true };
  }
  const errors: string[] = [];
  for (const ex of candidates) {
    const outcome = await ex.extract(url, safeOpts);
    if (outcome.ok) return outcome;
    errors.push(`${ex.name}:${outcome.error ?? 'failed'}`);
  }
  return {
    ok: false,
    url,
    extractor: candidates[candidates.length - 1]!.name,
    error: errors.join('; ').slice(0, 300),
    summary_only: true,
  };
}

export type EnrichedHit = SearchHit & {
  extracted_text?: string;
  extractor?: string;
  extracted_truncated?: boolean;
};

export type ExtractionMeta = {
  requested: boolean;
  attempted: number;
  succeeded: number;
  failed: number;
  extractors_used: string[];
  note: string;
};

/**
 * 对搜索结果做可选正文提取（默认最多前 2 条）：成功时补充全文并保留原摘要；
 * 失败时保留原命中并标记 summary_only=true（绝不因抓取失败让搜索失败）。
 */
export async function enrichHitsWithExtraction(
  hits: SearchHit[],
  opts: ExtractContentOptions & { maxExtract?: number } = {},
): Promise<{ hits: EnrichedHit[]; extraction: ExtractionMeta }> {
  const maxExtract = Math.max(1, Math.min(opts.maxExtract ?? 2, hits.length));
  const out: EnrichedHit[] = hits.map((h) => ({ ...h }));
  const extractorsUsed = new Set<string>();
  let attempted = 0;
  let succeeded = 0;
  let failed = 0;
  for (let i = 0; i < maxExtract; i++) {
    const hit = out[i];
    if (!hit) continue;
    attempted += 1;
    const res = await extractContent(hit.url, opts);
    if (res.ok && res.text) {
      succeeded += 1;
      extractorsUsed.add(res.extractor);
      hit.extracted_text = res.text.slice(0, 4000);
      hit.extractor = res.extractor;
      hit.extracted_truncated = res.truncated === true;
      hit.summary_only = false;
      if (!hit.snippet && res.text) hit.snippet = res.text.slice(0, 240);
    } else {
      failed += 1;
      hit.summary_only = true;
    }
  }
  const note =
    attempted === 0
      ? '未发起正文提取'
      : succeeded > 0
        ? `正文提取成功 ${succeeded}/${attempted}，其余仅保留搜索摘要`
        : '正文提取失败，均已保留原搜索摘要（summary_only）';
  return { hits: out, extraction: { requested: true, attempted, succeeded, failed, extractors_used: [...extractorsUsed], note } };
}

/* -------------------------------------------------------------------------- */
/* 搜索 + 可选正文提取（供搜索路由/AI 研究模式使用）                             */
/* -------------------------------------------------------------------------- */

export type SearchWithContentResult = DetailedSearchResult & {
  extraction: ExtractionMeta | null;
  notes: string[];
};

export type SearchWithContentOptions = DetailedSearchOptions & {
  /** true = 尝试正文提取；失败保留原命中并标 summary_only */
  extract?: boolean;
  maxExtract?: number;
  extractOptions?: ExtractContentOptions;
};

export async function searchWithContent(query: string, opts: SearchWithContentOptions = {}): Promise<SearchWithContentResult> {
  const detailed = await searchWebDetailed(query, opts);
  if (!opts.extract) {
    return { ...detailed, extraction: null, notes: detailed.degraded ? ['searxng 已降级回退现有搜索引擎'] : [] };
  }
  const { hits, extraction } = await enrichHitsWithExtraction(detailed.hits, {
    ...(opts.extractOptions ?? {}),
    maxExtract: opts.maxExtract ?? 2,
  });
  const notes: string[] = [];
  if (detailed.degraded) notes.push('searxng 已降级回退现有搜索引擎');
  if (extraction.failed > 0) notes.push('部分或全部正文提取失败，已保留原搜索摘要');
  if (extraction.extractors_used.length === 0 && extraction.attempted > 0) notes.push('未配置可用的正文提取器，仅返回搜索摘要');
  // 若请求了提取但没有任何启用提取器，attempted 仍会计数并全部标记 summary_only
  return { ...detailed, hits, extraction, notes };
}

/** 仅用于导出给类型/测试：正文提取器是否至少配置一个 */
export function hasConfiguredExtractor(extractors: ContentExtractor[] = getContentExtractors()): boolean {
  return extractors.some((e) => e.enabled);
}

/** 供其他模块复用：安全抓取 RSS/JSON 文本（带超时与重定向校验） */
export async function fetchSafeText(
  url: string,
  opts: { timeoutMs?: number; headers?: Record<string, string>; maxBytes?: number; fetchImpl?: typeof fetch } = {},
): Promise<string> {
  const res = await fetchSafeCustomUrl(url, {
    timeoutMs: opts.timeoutMs ?? 8000,
    headers: opts.headers,
    maxBytes: opts.maxBytes,
    ...(opts.fetchImpl ? { fetchImpl: opts.fetchImpl } : {}),
  });
  return res.text;
}

export { fetchSafeCustomUrl, isSafePublicUrl };
export type { SearchHit };
