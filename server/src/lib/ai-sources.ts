/**
 * §10.2 S2 AI 资讯 / 额度独立来源适配器（RSS 优先，环境变量配置，不编造接口）。
 *
 * - 源配置来自 AI_NEWS_RSS_URLS / AIHOT_RSS_URL（name|url|trusted|region|category 或纯 url）；
 * - 与现有简报标题筛选并行运行：旧标题筛选结果只能作为候选，一律标注 claim_status='unverified'、claimable=false；
 * - 只有通过「可信源 + 原始链接 + 发布时间新鲜度 + 领取/资格规则 + 地区 + 未过期」全部校验的条目才是 verified / claimable=true；
 * - 字段：claim_status（verified/unverified/expired/unknown）、claimable、source_url、published_at、region、expires_at。
 */
import { env } from '../config.js';
import { normalizePublishedAt } from './web-search.js';
import { fetchSafeText, isSafePublicUrl } from './search-providers.js';

export type ClaimStatus = 'verified' | 'unverified' | 'expired' | 'unknown';

export type AiNewsSourceConfig = {
  url: string;
  name: string;
  /** 是否为经过人工核实的可信源（配置里显式标记 true 才视为可信） */
  trusted: boolean;
  region: string | null;
  category: string | null;
};

export type RawFeedItem = {
  title: string;
  link: string | null;
  description: string;
  pubDate: string | null;
};

export type AiNewsItem = {
  title: string;
  link: string | null;
  source: string;
  source_url: string | null;
  published_at: string | null;
  summary: string;
  region: string | null;
  expires_at: string | null;
  category: string;
  trust_source: boolean;
  rules_found: boolean;
  claim_status: ClaimStatus;
  claimable: boolean;
  verification_reason: string;
};

export type AiNewsSourceMeta = { name: string; url: string; ok: boolean; count: number; error?: string };

export type AiNewsFetchResult = {
  items: AiNewsItem[];
  sources: AiNewsSourceMeta[];
  errors: Record<string, string>;
};

function stripXml(raw: string): string {
  return raw
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/\s+/g, ' ')
    .trim();
}

/** 解析 RSS 2.0 / Atom 条目（纯函数，无网络） */
export function parseFeedItems(xml: string, limit = 30): RawFeedItem[] {
  const out: RawFeedItem[] = [];
  const blocks = xml.match(/<(item|entry)\b[\s\S]*?<\/\1>/gi) ?? [];
  for (const block of blocks) {
    if (out.length >= limit) break;
    const titleM = block.match(/<title\b[^>]*>([\s\S]*?)<\/title>/i);
    const title = titleM ? stripXml(titleM[1] ?? '') : '';
    if (!title) continue;
    const linkHrefM = block.match(/<link\b[^>]*href=["']([^"']+)["']/i);
    const linkTagM = block.match(/<link\b[^>]*>([\s\S]*?)<\/link>/i);
    const link = (linkHrefM?.[1]?.trim() || (linkTagM ? stripXml(linkTagM[1] ?? '') : '')) || null;
    const descM =
      block.match(/<description\b[^>]*>([\s\S]*?)<\/description>/i) ??
      block.match(/<summary\b[^>]*>([\s\S]*?)<\/summary>/i) ??
      block.match(/<content[^>]*>([\s\S]*?)<\/content>/i);
    const description = descM ? stripXml(descM[1] ?? '') : '';
    const dateM = block.match(/<(?:pubDate|published|updated|dc:date)\b[^>]*>([\s\S]*?)<\/(?:pubDate|published|updated|dc:date)>/i);
    const pubDate = dateM ? stripXml(dateM[1] ?? '') : null;
    out.push({ title, link, description, pubDate });
  }
  return out;
}

/** 解析环境变量里的 RSS 源清单（逗号/换行分隔；条目: url 或 name|url|trusted|region|category） */
export function parseAiNewsSourceEnv(raw?: string | null, aihotUrl?: string | null): AiNewsSourceConfig[] {
  const entries: string[] = [];
  const pushRaw = (text: string | null | undefined): void => {
    if (!text) return;
    for (const part of text.split(/[\n,]+/)) {
      const trimmed = part.trim();
      if (trimmed) entries.push(trimmed);
    }
  };
  pushRaw(raw ?? env.AI_NEWS_RSS_URLS ?? '');
  if (aihotUrl ?? env.AIHOT_RSS_URL) {
    const hot = (aihotUrl ?? env.AIHOT_RSS_URL ?? '').trim();
    if (hot) entries.push(`AIHOT|${hot}|1|CN|ai_quota`);
  }
  const out: AiNewsSourceConfig[] = [];
  const seen = new Set<string>();
  for (const entry of entries) {
    const parts = entry.split('|').map((p) => p.trim());
    let name = '';
    let url = '';
    let trusted = false;
    let region: string | null = null;
    let category: string | null = null;
    if (parts.length > 1 && /^https?:\/\//i.test(parts[1] ?? '')) {
      name = parts[0] ?? '';
      url = parts[1] ?? '';
      trusted = /^(1|true|yes|verified|trusted)$/i.test(parts[2] ?? '');
      region = parts[3] || null;
      category = parts[4] || null;
    } else if (/^https?:\/\//i.test(parts[0] ?? '')) {
      url = parts[0] ?? '';
      try {
        name = new URL(url).hostname.replace(/^www\./, '');
      } catch {
        name = url;
      }
    } else {
      continue;
    }
    if (!url || seen.has(url)) continue;
    seen.add(url);
    out.push({ url, name: name || url, trusted, region, category });
  }
  return out;
}

const REGION_CN_RE = /(国内|中国大陆|中国区|仅限中国|限中国大陆|人民币|CNY|¥|￥)/;
const REGION_GLOBAL_RE = /(全球|海外|国际|美国|US only|worldwide|global)/i;

export function detectRegion(text: string, explicit?: string | null): string | null {
  if (explicit && explicit.trim()) return explicit.trim();
  if (/限中国大陆|仅限中国|国内用户|仅限国内/.test(text)) return 'CN';
  if (/US only|美国用户|仅限美国/i.test(text)) return 'US';
  if (REGION_CN_RE.test(text) && !REGION_GLOBAL_RE.test(text)) return 'CN';
  if (REGION_GLOBAL_RE.test(text)) return 'global';
  return null;
}

function ymdFromParts(y: string, m: string, d: string): string | null {
  const yy = Number(y);
  const mm = Number(m);
  const dd = Number(d);
  if (!Number.isFinite(yy) || !Number.isFinite(mm) || !Number.isFinite(dd)) return null;
  const dt = new Date(Date.UTC(yy, mm - 1, dd));
  if (dt.getUTCFullYear() !== yy || dt.getUTCMonth() !== mm - 1 || dt.getUTCDate() !== dd) return null;
  return `${String(yy).padStart(4, '0')}-${String(mm).padStart(2, '0')}-${String(dd).padStart(2, '0')}`;
}

/** 从文本解析失效/截止时间（YYYY-MM-DD）；无法确定时返回 null（绝不编造） */
export function parseExpiresAt(text: string): string | null {
  if (!text) return null;
  const labeled =
    /(?:截止|截至|有效期至|有效期到|有效期|过期时间|过期|失效时间|expires?(?:\s+on)?|valid\s+until|until|deadline)[：:\s]*((?:20)\d{2})\s*[-/.年]\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})\s*日?/i.exec(
      text,
    );
  if (labeled) return ymdFromParts(labeled[1]!, labeled[2]!, labeled[3]!);
  const beforeCutoff = /((?:20)\d{2})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*日?\s*(?:前|之前|截止)/.exec(text);
  if (beforeCutoff) return ymdFromParts(beforeCutoff[1]!, beforeCutoff[2]!, beforeCutoff[3]!);
  return null;
}

const CLAIM_RULE_RE =
  /(领取|申领|免费|白嫖|额度|免费额度|试用|体验|优惠|折扣|代金券|优惠券|兑换|邀请|注册即|限时|限免|资格|条件|仅限|面向|credit|free\s*tier|free\s*trial|trial|quota|coupon|promo|redeem|eligibility)/i;

export function hasClaimRules(text: string): boolean {
  return CLAIM_RULE_RE.test(text);
}

export type VerifyContext = {
  nowMs?: number;
  /** 发布时间最大允许天数（超过视为不新鲜，不可领取） */
  maxPublishedAgeDays?: number;
};

/**
 * 核验单条 AI 资讯/额度（确定性纯函数，不联网）：
 * verified 需同时满足：可信源、原始链接（安全 http/https 且与源同域或源显式可信）、有发布时间且在新鲜期内、
 * 可识别领取/资格规则、识别到地区、未过期；否则 unverified / expired / unknown，claimable 一律 false。
 */
export function verifyAiNewsItem(raw: RawFeedItem, source: AiNewsSourceConfig, ctx: VerifyContext = {}): AiNewsItem {
  const nowMs = ctx.nowMs ?? Date.now();
  const maxAgeDays = ctx.maxPublishedAgeDays ?? 30;
  const today = new Date(nowMs + 8 * 3600_000).toISOString().slice(0, 10);
  const text = `${raw.title} ${raw.description}`;
  const publishedAt = normalizePublishedAt(raw.pubDate);
  const link = raw.link && /^https?:\/\//i.test(raw.link) ? raw.link.trim() : null;
  const linkSafe = Boolean(link && isSafePublicUrl(link));
  let sameHost = false;
  if (linkSafe && link) {
    try {
      const host = new URL(link).hostname.replace(/^www\./, '').toLowerCase();
      const srcHost = new URL(source.url).hostname.replace(/^www\./, '').toLowerCase();
      sameHost = host === srcHost || host.endsWith(`.${srcHost}`) || srcHost.endsWith(`.${host}`);
    } catch {
      sameHost = false;
    }
  }
  const region = detectRegion(text, source.region);
  const expiresAt = parseExpiresAt(text);
  const rulesFound = hasClaimRules(text);
  const publishedMs = publishedAt ? Date.parse(publishedAt) : NaN;
  const fresh = Number.isFinite(publishedMs) && nowMs - publishedMs <= maxAgeDays * 86400_000 && publishedMs - nowMs <= 86400_000;
  const expired = expiresAt !== null && expiresAt < today;

  const reasons: string[] = [];
  if (expired) reasons.push('expired');
  if (!source.trusted) reasons.push('untrusted_source');
  if (!linkSafe) reasons.push('missing_or_unsafe_link');
  else if (!sameHost) reasons.push('link_not_from_source_host');
  if (!publishedAt) reasons.push('missing_published_at');
  else if (!fresh) reasons.push('stale');
  if (!rulesFound) reasons.push('missing_claim_rules');
  if (!region) reasons.push('missing_region');

  let claimStatus: ClaimStatus;
  if (!publishedAt && !rulesFound && !source.trusted) claimStatus = 'unknown';
  else if (expired) claimStatus = 'expired';
  else if (reasons.length === 0) claimStatus = 'verified';
  else claimStatus = 'unverified';

  const claimable = claimStatus === 'verified' && linkSafe && !expired;
  return {
    title: raw.title.slice(0, 200),
    link,
    source: source.name,
    source_url: linkSafe ? link : null,
    published_at: publishedAt,
    summary: raw.description.slice(0, 300),
    region,
    expires_at: expiresAt,
    category: source.category ?? 'ai_news',
    trust_source: source.trusted,
    rules_found: rulesFound,
    claim_status: claimStatus,
    claimable,
    verification_reason: claimable ? 'ok' : reasons.join(',') || claimStatus,
  };
}

export type FetchAiNewsOptions = {
  sources?: AiNewsSourceConfig[];
  /** 测试注入：按 URL 返回 RSS 文本（默认 fetchSafeText） */
  fetchText?: (url: string, timeoutMs: number) => Promise<string>;
  timeoutMs?: number;
  nowMs?: number;
  limitPerSource?: number;
};

const AI_FEED_CACHE_TTL_MS = 30 * 60 * 1000;
const aiFeedCache = new Map<string, { text: string; expiresAt: number }>();

async function fetchAiFeedWithCache(url: string, timeoutMs: number, nowMs: number): Promise<string> {
  const cached = aiFeedCache.get(url);
  if (cached && cached.expiresAt > nowMs) return cached.text;
  // aihot.news 要求请求必须带 Accept-Encoding（gzip / br），否则会被拒绝
  const text = await fetchSafeText(url, {
    timeoutMs,
    headers: { 'Accept-Encoding': 'gzip, br, deflate' },
  });
  if (aiFeedCache.size >= 32) aiFeedCache.delete(aiFeedCache.keys().next().value!);
  aiFeedCache.set(url, { text, expiresAt: nowMs + AI_FEED_CACHE_TTL_MS });
  return text;
}

/** 并行抓取所有已配置 AI 资讯源；单源失败/超时隔离，不抛错。未配置任何源时返回空结果。 */
export async function fetchAiNewsSources(opts: FetchAiNewsOptions = {}): Promise<AiNewsFetchResult> {
  const sources = opts.sources ?? parseAiNewsSourceEnv();
  const timeoutMs = opts.timeoutMs ?? env.SOURCE_FETCH_TIMEOUT_MS;
  const nowMs = opts.nowMs ?? Date.now();
  const limit = opts.limitPerSource ?? 15;
  const fetchText = opts.fetchText ?? ((url: string, t: number) => fetchAiFeedWithCache(url, t, nowMs));
  const items: AiNewsItem[] = [];
  const metas: AiNewsSourceMeta[] = [];
  const errors: Record<string, string> = {};
  const results = await Promise.allSettled(
    sources.map(async (s) => {
      const text = await fetchText(s.url, timeoutMs);
      const raw = parseFeedItems(text, limit);
      return raw.map((r) => verifyAiNewsItem(r, s, { nowMs }));
    }),
  );
  results.forEach((res, i) => {
    const src = sources[i]!;
    if (res.status === 'fulfilled') {
      items.push(...res.value);
      metas.push({ name: src.name, url: src.url, ok: true, count: res.value.length });
    } else {
      const msg = res.reason instanceof Error ? res.reason.message : String(res.reason);
      errors[src.name] = msg;
      metas.push({ name: src.name, url: src.url, ok: false, count: 0, error: msg });
    }
  });
  return { items, sources: metas, errors };
}

export type TitleFilterCandidate = {
  title: string;
  link?: string;
  source: string;
  pubDate?: string;
  source_url?: string | null;
  [key: string]: unknown;
};

/**
 * 旧标题筛选结果仅作为候选：绝不贴可领取标签（claim_status 固定 unverified，claimable=false），
 * 并补齐 source_url/published_at/region/expires_at 字段形状，便于与独立源比对。
 */
export function annotateTitleCandidates<T extends TitleFilterCandidate>(candidates: T[]): Array<T & {
  claim_status: 'unverified';
  claimable: false;
  source_url: string | null;
  published_at: string | null;
  region: string | null;
  expires_at: string | null;
}> {
  return candidates.map((c) => {
    const link = typeof c.link === 'string' && /^https?:\/\//i.test(c.link) ? c.link : null;
    return {
      ...c,
      claim_status: 'unverified' as const,
      claimable: false as const,
      source_url: c.source_url ?? link,
      published_at: normalizePublishedAt(c.pubDate ?? null),
      region: typeof c.region === 'string' ? c.region : null,
      expires_at: typeof c.expires_at === 'string' ? c.expires_at : parseExpiresAt(`${c.title} `),
    };
  });
}

/**
 * 合并独立源（已核验）与旧标题候选：独立源条目在前；标题相同的旧候选不重复添加；
 * 若同名条目已有 verified 独立源，用独立源核验字段覆盖候选（候选永不带 claimable=true）。
 */
export function mergeAiNews(
  aiItems: AiNewsItem[],
  titleCandidates: TitleFilterCandidate[],
): Array<AiNewsItem | (ReturnType<typeof annotateTitleCandidates>[number])> {
  const out: Array<AiNewsItem | (ReturnType<typeof annotateTitleCandidates>[number])> = [];
  const seenTitles = new Set<string>();
  const normTitle = (t: string) => t.replace(/\s+/g, '').toLowerCase().slice(0, 30);
  for (const item of aiItems) {
    const key = normTitle(item.title);
    if (seenTitles.has(key)) continue;
    seenTitles.add(key);
    out.push(item);
  }
  for (const cand of annotateTitleCandidates(titleCandidates)) {
    const key = normTitle(cand.title);
    if (seenTitles.has(key)) continue;
    seenTitles.add(key);
    out.push(cand);
  }
  return out;
}
