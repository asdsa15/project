/**
 * §10.2 S2：AI 资讯/额度独立来源（RSS fixture）核验字段、旧标题筛选仅候选、失败隔离。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  annotateTitleCandidates,
  detectRegion,
  fetchAiNewsSources,
  hasClaimRules,
  mergeAiNews,
  parseAiNewsSourceEnv,
  parseExpiresAt,
  parseFeedItems,
  verifyAiNewsItem,
  type AiNewsSourceConfig,
} from '../src/lib/ai-sources.js';

const NOW = Date.parse('2026-12-21T10:00:00+08:00');

function rss(items: Array<{ title: string; link?: string; description?: string; pubDate?: string }>): string {
  return `<?xml version="1.0"?><rss version="2.0"><channel><title>Fixture</title>${items
    .map(
      (i) =>
        `<item><title>${i.title}</title>${i.link ? `<link>${i.link}</link>` : ''}<description>${i.description ?? ''}</description>${
          i.pubDate ? `<pubDate>${i.pubDate}</pubDate>` : ''
        }</item>`,
    )
    .join('')}</channel></rss>`;
}

const trustedSource: AiNewsSourceConfig = { url: 'https://news.aihot.example/rss', name: 'AIHOT', trusted: true, region: 'CN', category: 'ai_quota' };

test('parseFeedItems：RSS 条目字段解析（标题/链接/摘要/时间）', () => {
  const items = parseFeedItems(
    rss([
      { title: '某大模型免费额度领取', link: 'https://news.aihot.example/p/1', description: '仅限中国大陆用户，领取截止 2026-12-31', pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT' },
      { title: '无链接条目', description: 'x' },
    ]),
  );
  assert.equal(items.length, 2);
  assert.equal(items[0]!.title, '某大模型免费额度领取');
  assert.equal(items[0]!.link, 'https://news.aihot.example/p/1');
  assert.ok(items[0]!.description.includes('截止 2026-12-31'));
  assert.equal(items[1]!.link, null);
});

test('parseExpiresAt / hasClaimRules / detectRegion：确定性解析，不编造', () => {
  assert.equal(parseExpiresAt('活动有效期至 2027-01-15，先到先得'), '2027-01-15');
  assert.equal(parseExpiresAt('expires on 2027/02/03'), '2027-02-03');
  assert.equal(parseExpiresAt('2026年12月31日前截止'), '2026-12-31');
  assert.equal(parseExpiresAt('没有期限说明'), null);
  assert.equal(parseExpiresAt('截止 2026-02-31'), null, '非法日期不编造');
  assert.equal(hasClaimRules('新用户注册即送免费额度'), true);
  assert.equal(hasClaimRules('公司发布新模型，性能提升'), false);
  assert.equal(detectRegion('仅限中国大陆用户'), 'CN');
  assert.equal(detectRegion('global availability', null), 'global');
  assert.equal(detectRegion('no region info', null), null);
});

test('verifyAiNewsItem：可信源 + 原链接 + 新鲜 + 规则 + 地区 + 未过期 → verified/claimable', () => {
  const [raw] = parseFeedItems(
    rss([
      {
        title: '某大模型免费额度领取',
        link: 'https://news.aihot.example/p/1',
        description: '新用户注册即送免费额度，仅限中国大陆用户，领取截止 2026-12-31',
        pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
      },
    ]),
  );
  const v = verifyAiNewsItem(raw!, trustedSource, { nowMs: NOW });
  assert.equal(v.claim_status, 'verified');
  assert.equal(v.claimable, true);
  assert.equal(v.source_url, 'https://news.aihot.example/p/1');
  assert.equal(v.region, 'CN');
  assert.equal(v.expires_at, '2026-12-31');
  assert.ok(v.published_at && v.published_at.startsWith('2026-12-21'));
  assert.equal(v.verification_reason, 'ok');
});

test('verifyAiNewsItem：未核实/过期/不可信/缺链接/缺规则 一律不可领取', () => {
  const [rawOk] = parseFeedItems(
    rss([
      {
        title: '某大模型免费额度领取',
        link: 'https://news.aihot.example/p/2',
        description: '新用户注册即送免费额度，仅限中国大陆用户，领取截止 2026-12-31',
        pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
      },
    ]),
  );
  // 不可信源
  const untrusted = verifyAiNewsItem(rawOk!, { ...trustedSource, trusted: false }, { nowMs: NOW });
  assert.equal(untrusted.claim_status, 'unverified');
  assert.equal(untrusted.claimable, false);
  assert.ok(untrusted.verification_reason.includes('untrusted_source'));

  // 已过期
  const [rawExpired] = parseFeedItems(
    rss([
      {
        title: '某大模型免费额度领取',
        link: 'https://news.aihot.example/p/3',
        description: '注册即送免费额度，仅限中国大陆用户，领取截止 2026-12-01',
        pubDate: 'Sun, 20 Dec 2026 01:00:00 GMT',
      },
    ]),
  );
  const expired = verifyAiNewsItem(rawExpired!, trustedSource, { nowMs: NOW });
  assert.equal(expired.claim_status, 'expired');
  assert.equal(expired.claimable, false);
  assert.equal(expired.expires_at, '2026-12-01');

  // 缺原始链接
  const [rawNoLink] = parseFeedItems(
    rss([{ title: '注册即送免费额度', description: '仅限中国大陆用户，领取截止 2026-12-31', pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT' }]),
  );
  const noLink = verifyAiNewsItem(rawNoLink!, trustedSource, { nowMs: NOW });
  assert.equal(noLink.claim_status, 'unverified');
  assert.equal(noLink.claimable, false);
  assert.equal(noLink.source_url, null);

  // 私网链接 / javascript 链接
  const [rawBadLink] = parseFeedItems(
    rss([
      {
        title: '注册即送免费额度',
        link: 'http://127.0.0.1/admin',
        description: '仅限中国大陆用户，领取截止 2026-12-31',
        pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
      },
    ]),
  );
  const badLink = verifyAiNewsItem(rawBadLink!, trustedSource, { nowMs: NOW });
  assert.equal(badLink.claimable, false);
  assert.equal(badLink.claim_status, 'unverified');

  // 缺领取规则 / 缺地区
  const [rawPlain] = parseFeedItems(
    rss([{ title: '大模型性能评测', link: 'https://news.aihot.example/p/4', description: '评测结果公布', pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT' }]),
  );
  const plain = verifyAiNewsItem(rawPlain!, { ...trustedSource, region: null }, { nowMs: NOW });
  assert.equal(plain.claim_status, 'unverified');
  assert.equal(plain.claimable, false);
  assert.ok(plain.verification_reason.includes('missing_claim_rules'));

  // 缺日期且不可信 → unknown
  const [rawUnknown] = parseFeedItems(rss([{ title: '传闻某活动上线', description: '未经证实' }]));
  const unknown = verifyAiNewsItem(rawUnknown!, { ...trustedSource, trusted: false }, { nowMs: NOW });
  assert.equal(unknown.claim_status, 'unknown');
  assert.equal(unknown.claimable, false);
});

test('旧标题筛选仅作候选：固定 claim_status=unverified、claimable=false，不与独立源重复', () => {
  const candidates = annotateTitleCandidates([
    { title: '某大模型免费额度领取', link: 'https://tech.example.com/a', source: 'IT之家', pubDate: '2026-12-21 08:00' },
    { title: '另一条 AI 优惠', link: 'https://tech.example.com/b', source: '36氪' },
  ]);
  assert.equal(candidates.every((c) => c.claim_status === 'unverified' && c.claimable === false), true);
  assert.equal(candidates[0]!.source_url, 'https://tech.example.com/a');
  assert.ok(candidates[0]!.published_at);

  const [raw] = parseFeedItems(
    rss([
      {
        title: '某大模型免费额度领取',
        link: 'https://news.aihot.example/p/1',
        description: '新用户注册即送免费额度，仅限中国大陆用户，领取截止 2026-12-31',
        pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
      },
    ]),
  );
  const verified = verifyAiNewsItem(raw!, trustedSource, { nowMs: NOW });
  const merged = mergeAiNews([verified], candidates);
  assert.equal(merged.length, 2, '标题相同的旧候选被独立源替代');
  assert.equal((merged[0] as typeof verified).claim_status, 'verified');
  assert.equal((merged[1] as (typeof candidates)[number]).claimable, false);
});

test('fetchAiNewsSources：并行抓取、单源失败隔离；未配置源返回空', async () => {
  const fetchedUrls: string[] = [];
  const result = await fetchAiNewsSources({
    sources: [
      trustedSource,
      { url: 'https://broken.example.com/rss', name: 'Broken', trusted: false, region: null, category: null },
      { url: 'https://third.example.com/rss', name: 'Third', trusted: false, region: 'global', category: 'ai_news' },
    ],
    nowMs: NOW,
    timeoutMs: 100,
    fetchText: async (url) => {
      fetchedUrls.push(url);
      if (url.includes('broken')) throw new Error('timeout');
      if (url.includes('third')) {
        return rss([
          {
            title: '海外额度活动',
            link: 'https://third.example.com/p/1',
            description: 'free trial quota, worldwide, no expiry',
            pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
          },
        ]);
      }
      return rss([
        {
          title: '某大模型免费额度领取',
          link: 'https://news.aihot.example/p/1',
          description: '新用户注册即送免费额度，仅限中国大陆用户，领取截止 2026-12-31',
          pubDate: 'Mon, 21 Dec 2026 01:00:00 GMT',
        },
      ]);
    },
  });
  assert.equal(fetchedUrls.length, 3);
  assert.equal(result.sources.length, 3);
  assert.deepEqual(result.sources.map((s) => s.ok), [true, false, true]);
  assert.ok(result.errors['Broken']?.includes('timeout'));
  const verifiedItems = result.items.filter((i) => i.claim_status === 'verified');
  assert.equal(verifiedItems.length, 1);
  assert.equal(verifiedItems[0]!.source, 'AIHOT');

  const empty = await fetchAiNewsSources({ sources: [], nowMs: NOW });
  assert.equal(empty.items.length, 0);
  assert.equal(empty.sources.length, 0);
});

test('parseAiNewsSourceEnv：支持 name|url|trusted|region|category 与纯 url；AIHOT 别名默认可信', () => {
  const parsed = parseAiNewsSourceEnv(
    'MyFeed|https://feed.example.com/rss|1|CN|ai_quota, https://plain.example.com/rss',
    'https://aihot.example.com/rss',
  );
  assert.equal(parsed.length, 3);
  assert.equal(parsed[0]!.name, 'MyFeed');
  assert.equal(parsed[0]!.trusted, true);
  assert.equal(parsed[0]!.region, 'CN');
  assert.equal(parsed[1]!.name, 'plain.example.com');
  assert.equal(parsed[1]!.trusted, false);
  assert.equal(parsed[2]!.name, 'AIHOT');
  assert.equal(parsed[2]!.trusted, true);
});
