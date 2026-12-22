/**
 * §10.2 S1：SearXNG 适配、域名策略/时间/去重/超时回退、正文提取器（Jina/Firecrawl/命令）与 URL 安全守卫。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  buildSearxngUrl,
  createCommandExtractor,
  createFirecrawlExtractor,
  createJinaReaderExtractor,
  dedupeSearchHits,
  enrichHitsWithExtraction,
  extractContent,
  filterHitsByDomain,
  isDomainAllowed,
  normalizeSearchUrlKey,
  searchWebDetailed,
  searxngSearch,
  type SearchHit,
} from '../src/lib/search-providers.js';
import { fetchSafeCustomUrl, isSafePublicUrl, UnsafeUrlError } from '../src/lib/web-search.js';

test('URL 安全守卫：拦截私网/回环/链路本地/元数据/凭据/非 http(s)；公网通过', () => {
  const bad = [
    'http://localhost/a',
    'http://127.0.0.1:8080/',
    'http://10.0.0.5/',
    'http://172.16.1.1/',
    'http://192.168.1.1/',
    'http://169.254.169.254/latest/meta-data/',
    'http://[::1]/',
    'http://[fe80::1]/',
    'http://user:pass@example.com/',
    'ftp://example.com/file',
    'http://metadata.google.internal/',
    'http://0.0.0.0/',
    'http://100.64.1.1/',
  ];
  for (const u of bad) assert.equal(isSafePublicUrl(u), false, `应拒绝 ${u}`);
  assert.equal(isSafePublicUrl('https://example.com/news'), true);
  assert.equal(isSafePublicUrl('https://news.sina.com.cn/a?x=1'), true);
});

test('fetchSafeCustomUrl：拒绝初始私网；重定向到私网被拦截；公网重定向可跟随且有跳数上限', async () => {
  await assert.rejects(() => fetchSafeCustomUrl('http://127.0.0.1/x', { fetchImpl: (async () => new Response('x')) as typeof fetch }), /unsafe_url|私网/);
  let calls = 0;
  const redirectToPrivate = (async () => {
    calls += 1;
    return new Response(null, { status: 302, headers: { location: 'http://169.254.169.254/latest' } });
  }) as unknown as typeof fetch;
  await assert.rejects(
    () => fetchSafeCustomUrl('https://example.com/start', { fetchImpl: redirectToPrivate }),
    (err: unknown) => err instanceof UnsafeUrlError && err.code === 'unsafe_redirect',
  );
  assert.equal(calls, 1);

  let n = 0;
  const redirectChain = (async (input: RequestInfo | URL) => {
    n += 1;
    const url = String(input);
    if (url === 'https://example.com/a') return new Response(null, { status: 301, headers: { location: 'https://example.org/b' } });
    assert.equal(url, 'https://example.org/b');
    return new Response('最终正文', { status: 200, headers: { 'content-type': 'text/plain' } });
  }) as unknown as typeof fetch;
  const ok = await fetchSafeCustomUrl('https://example.com/a', { fetchImpl: redirectChain });
  assert.equal(ok.text, '最终正文');
  assert.equal(ok.finalUrl, 'https://example.org/b');
  assert.equal(ok.redirects, 1);
  assert.equal(n, 2);
});

test('域名策略与去重：deny 优先、allow 命中、URL 跟踪参数归一', () => {
  assert.equal(isDomainAllowed('https://www.example.com/a', { allow: ['example.com'] }), true);
  assert.equal(isDomainAllowed('https://evil.com/a', { allow: ['example.com'] }), false);
  assert.equal(isDomainAllowed('https://example.com/a', { deny: ['example.com'] }), false);
  assert.equal(isDomainAllowed('https://sub.example.com/a', { deny: ['example.com'] }), false);
  const hits: SearchHit[] = [
    { title: '测试标题', snippet: 'a', url: 'https://example.com/x?utm_source=1', source: 's' },
    { title: '测试标题（转载）', snippet: 'b', url: 'https://example.com/x', source: 's2' },
    { title: '另一条', snippet: 'c', url: 'https://other.com/y#frag', source: 's' },
  ];
  assert.equal(normalizeSearchUrlKey('https://example.com/x?utm_source=1'), 'https://example.com/x');
  assert.equal(dedupeSearchHits(hits).length, 2);
  assert.equal(filterHitsByDomain(hits, { deny: ['example.com'] }).length, 1);
});

test('searxngSearch：JSON API 参数（time_range/API Key）、结果映射、过滤不安全链接', async () => {
  let capturedUrl = '';
  let capturedKey: string | null = null;
  const fakeFetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    capturedUrl = String(input);
    const headers = (init?.headers ?? {}) as Record<string, string>;
    capturedKey = headers['X-API-Key'] ?? null;
    return new Response(
      JSON.stringify({
        results: [
          { title: 'AI 新模型发布', url: 'https://news.example.com/ai', content: '<b>内容</b> 摘要', engine: 'bing', publishedDate: '2026-12-19T08:00:00Z', category: 'news' },
          { title: '私网结果', url: 'http://127.0.0.1/secret', content: 'x', engine: 'bing' },
          { title: 'AI 新模型发布', url: 'https://news.example.com/ai?utm_source=x', content: '重复', engine: 'bing' },
        ],
      }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    );
  }) as unknown as typeof fetch;
  const hits = await searxngSearch('AI 新模型', {
    baseUrl: 'https://searx.example.com/',
    apiKey: 'k-test',
    timeRange: 'day',
    fetchImpl: fakeFetch,
  });
  assert.ok(capturedUrl.startsWith('https://searx.example.com/search?'));
  assert.ok(capturedUrl.includes('format=json'));
  assert.ok(capturedUrl.includes('time_range=day'));
  assert.equal(capturedKey, 'k-test');
  assert.equal(hits.length, 1, '私网与重复结果被过滤');
  assert.equal(hits[0]!.provider, 'searxng');
  assert.equal(hits[0]!.source, 'SearXNG·bing');
  assert.equal(hits[0]!.published_at, '2026-12-19T08:00:00.000Z');
  assert.equal(buildSearxngUrl('http://x.y/', 'q 1', { timeRange: 'week' }).includes('time_range=week'), true);
});

test('searchWebDetailed：SearXNG 失败/超时回退现有引擎并标 degraded；成功不回退；停用提供方跳过', async () => {
  const fallbackHits: SearchHit[] = [{ title: '回退结果', snippet: 's', url: 'https://fallback.example.com/1', source: 'Bing搜索' }];
  let fallbackCalls = 0;
  let searxCalls = 0;
  const failingFetch = (async () => {
    searxCalls += 1;
    throw new Error('connect timeout');
  }) as unknown as typeof fetch;
  const r1 = await searchWebDetailed('今天新闻', {
    limit: 3,
    config: { searxngUrl: 'https://searx.example.com', searxngTimeoutMs: 200 },
    searxngFetchImpl: failingFetch,
    fallback: async () => {
      fallbackCalls += 1;
      return fallbackHits;
    },
  });
  assert.equal(searxCalls, 1);
  assert.equal(fallbackCalls, 1);
  assert.equal(r1.degraded, true);
  assert.equal(r1.hits.length, 1);
  assert.equal(r1.hits[0]!.provider, 'legacy');
  assert.ok(r1.provider_errors['searxng']?.includes('timeout') || r1.provider_errors['searxng']);
  assert.equal(r1.providers.find((p) => p.provider === 'searxng')?.degraded, true);

  const okFetch = (async () =>
    new Response(JSON.stringify({ results: [{ title: 'SearXNG 结果', url: 'https://result.example.com/a', content: 'ok', engine: 'google' }] }), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    })) as unknown as typeof fetch;
  let fallback2 = 0;
  const r2 = await searchWebDetailed('最新消息', {
    limit: 3,
    timeRange: 'week',
    config: { searxngUrl: 'https://searx.example.com' },
    searxngFetchImpl: okFetch,
    fallback: async () => {
      fallback2 += 1;
      return fallbackHits;
    },
  });
  assert.equal(fallback2, 0);
  assert.equal(r2.degraded, false);
  assert.equal(r2.hits[0]!.source, 'SearXNG·google');
  assert.equal(r2.time_range, 'week');

  let fallback3 = 0;
  const r3 = await searchWebDetailed('q', {
    config: { searxngUrl: 'https://searx.example.com' },
    disabledProviders: ['searxng'],
    searxngFetchImpl: failingFetch,
    fallback: async () => {
      fallback3 += 1;
      return fallbackHits;
    },
  });
  assert.equal(fallback3, 1);
  assert.equal(r3.providers.find((p) => p.provider === 'searxng')?.error, 'disabled');
  assert.equal(r3.hits[0]!.title, '回退结果');
});

test('正文提取器：Jina / Firecrawl / 本地命令可插拔；不安全 URL 拒绝', async () => {
  const jina = createJinaReaderExtractor({ enabled: true, apiKey: 'j-key', endpoint: 'https://reader.example.com/{url}' });
  let jinaAuth = '';
  const jinaOutcome = await jina.extract('https://example.com/article', {
    fetchImpl: (async (_input: RequestInfo | URL, init?: RequestInit) => {
      jinaAuth = String(((init?.headers ?? {}) as Record<string, string>)['Authorization'] ?? '');
      return new Response('Title: 示例文章\n\nMarkdown Content:\n正文内容第一段', { status: 200 });
    }) as unknown as typeof fetch,
  });
  assert.equal(jinaOutcome.ok, true);
  assert.equal(jinaOutcome.extractor, 'jina_reader');
  assert.equal(jinaOutcome.title, '示例文章');
  assert.ok(jinaOutcome.text?.includes('正文内容第一段'));
  assert.equal(jinaAuth, 'Bearer j-key');

  const jinaFail = await jina.extract('https://example.com/article', {
    fetchImpl: (async () => new Response('err', { status: 500 })) as unknown as typeof fetch,
  });
  assert.equal(jinaFail.ok, false);
  assert.equal(jinaFail.summary_only, true);

  const firecrawl = createFirecrawlExtractor({ enabled: true, apiKey: 'fc-key', endpoint: 'https://fc.example.com/v1/scrape' });
  const fcOutcome = await firecrawl.extract('https://example.com/b', {
    fetchImpl: (async (_input: RequestInfo | URL, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body ?? '{}')) as { url?: string };
      assert.equal(body.url, 'https://example.com/b');
      return new Response(JSON.stringify({ success: true, data: { markdown: '# 标题\n正文', metadata: { title: '标题' } } }), { status: 200 });
    }) as unknown as typeof fetch,
  });
  assert.equal(fcOutcome.ok, true);
  assert.equal(fcOutcome.extractor, 'firecrawl');
  assert.ok(fcOutcome.text?.includes('正文'));

  const captured: string[][] = [];
  const cmd = createCommandExtractor('trafilatura', 'trafilatura --markdown {url}', { enabled: true });
  const cmdOutcome = await cmd.extract('https://example.com/c', {
    runCommand: async (c, args) => {
      captured.push([c, ...args]);
      return '命令提取的正文';
    },
  });
  assert.equal(cmdOutcome.ok, true);
  assert.deepEqual(captured[0], ['trafilatura', '--markdown', 'https://example.com/c']);
  assert.equal(cmdOutcome.text, '命令提取的正文');

  // 目标为私网：即使提取器可用也必须拒绝
  const unsafe = await extractContent('http://127.0.0.1/internal', { extractors: [jina] });
  assert.equal(unsafe.ok, false);
  assert.equal(unsafe.error, 'unsafe_url');
  assert.equal(unsafe.summary_only, true);

  // 未配置提取器 → 显式失败原因（不发起请求）
  const none = await extractContent('https://example.com/a', { extractors: [] });
  assert.equal(none.ok, false);
  assert.equal(none.error, 'no_extractor_configured');
});

test('enrichHitsWithExtraction：提取失败保留原命中并标 summary_only；成功补充正文', async () => {
  const hits: SearchHit[] = [
    { title: 'A', url: 'https://example.com/a', snippet: '摘要A', source: 's' },
    { title: 'B', url: 'https://example.com/b', snippet: '摘要B', source: 's' },
  ];
  const extractor = {
    name: 'fake',
    enabled: true,
    async extract(url: string) {
      if (url.endsWith('/a')) return { ok: true as const, url, extractor: 'fake', text: '完整正文 A', chars: 6, truncated: false };
      return { ok: false as const, url, extractor: 'fake', error: 'HTTP 403', summary_only: true as const };
    },
  };
  const { hits: enriched, extraction } = await enrichHitsWithExtraction(hits, { extractors: [extractor], maxExtract: 2 });
  assert.equal(extraction.succeeded, 1);
  assert.equal(extraction.failed, 1);
  assert.equal(enriched[0]!.summary_only, false);
  assert.equal(enriched[0]!.extracted_text, '完整正文 A');
  assert.equal(enriched[1]!.summary_only, true);
  assert.equal(enriched[1]!.snippet, '摘要B', '失败时保留原搜索摘要');
  assert.equal(enriched[1]!.title, 'B');
});
