/**
 * 新闻/简报去重（今日简报、我的关注）：
 *  - 规范 URL：小写协议与主机、去 hash、去 utm_* / ref / spm / from / share 等跟踪参数、参数排序、去尾部斜杠
 *  - 标题归一化 + 同日事件聚类：标题 Jaccard（字符二元组）或最长公共子串达到阈值即视为同一事件
 *  - 同一事件只保留一条（优先最早发布、其次权威/原始发布方），其余合并为「N 家转载」
 *  - 纯函数，无网络/DB 依赖，可离线测试
 */

export type NewsLike = {
  title: string;
  url?: string;
  link?: string;
  source?: string;
  published_at?: string;
  pubDate?: string;
  snippet?: string;
  [key: string]: unknown;
};

export type DedupeMeta = {
  /** 规范化后的 URL（原始 url/link 保留不变） */
  canonical_url: string;
  /** 统一后的链接字段（= 原 url 或 link） */
  url: string;
  /** 统一后的发布时间字段（= 原 published_at 或 pubDate） */
  published_at?: string;
  /** 保留的原始发布方 */
  origin_source: string;
  /** 除原始发布方外还有多少家转载（0 = 未合并） */
  repost_count: number;
  /** 形如「4 家转载」，无转载时缺省 */
  repost_label?: string;
  /** 参与该事件的全部来源（去重） */
  merged_sources: string[];
  /** 该事件下全部条目数（含原始方） */
  event_size: number;
  /** 发布日期 YYYY-MM-DD（东八区；无法解析时缺省） */
  event_date?: string;
};

export type DedupedNews<T extends NewsLike> = T & DedupeMeta;

const TRACKING_PARAMS = [
  /^utm_/i,
  /^utm$/i,
  /^(ref|ref_src|ref_url|referrer|refer)$/i,
  /^(spm|spm_id_from|vd_source|from_spmid|share_source|share_from|share_token|share_id|share|share_medium|share_plat|share_session_id|share_tag|share_times|share_type|share_url|src|source|from|fr|frm|feed|entry|click|clicktime|enterid|isappinstalled|qq_aio_lk|tt_from|wxshare_count|wxfrom|wxco|nsukey|key|_wv|wfr|s_trans|s_channel|s_share|isappinstalled|timestamp|ts)$/i,
  /^(fbclid|gclid|dclid|gbraid|wbraid|yclid|msclkid|twclid|igshid|mc_cid|mc_eid|mkt_tok|_hsenc|_hsmi|vero_id|oly_enc_id|oly_anon_id|vero_conv)$/i,
  /^(campaign|campaign_id|adid|ad_id|track|tracking|track_id|trk|scm|sc_cid|plat_id|sourceid|source_id)$/i,
];

function isTrackingParam(key: string): boolean {
  return TRACKING_PARAMS.some((re) => re.test(key));
}

/** 协议/主机大小写统一、去 hash、去跟踪参数、去尾斜杠、参数排序；非法 URL 只做安全去空白 */
export function canonicalizeUrl(raw: string | undefined | null): string {
  const input = (raw ?? '').trim();
  if (!input) return '';
  try {
    const u = new URL(input);
    u.hash = '';
    u.protocol = u.protocol.toLowerCase();
    u.hostname = u.hostname.toLowerCase();
    const keys = Array.from(u.searchParams.keys());
    for (const k of keys) {
      if (isTrackingParam(k)) u.searchParams.delete(k);
    }
    const entries = Array.from(u.searchParams.entries()).sort(([a, av], [b, bv]) =>
      a === b ? av.localeCompare(bv) : a.localeCompare(b),
    );
    u.search = '';
    for (const [k, v] of entries) u.searchParams.append(k, v);
    let path = u.pathname.replace(/\/{2,}/g, '/');
    if (path.length > 1 && path.endsWith('/')) path = path.replace(/\/+$/, '');
    u.pathname = path || '/';
    let out = u.toString();
    // URL#toString 会为无路径的根地址补 /，统一去掉根斜杠尾部（仅当无 query 时）
    if (u.pathname === '/' && !u.search) out = out.replace(/\/$/, '');
    return out;
  } catch {
    return input.split('#')[0]!.replace(/\s+/g, '').replace(/\/+$/, '');
  }
}

/** URL 的主机名（用于来源/权威判断），失败返回空串 */
export function urlHost(raw: string | undefined | null): string {
  try {
    return new URL((raw ?? '').trim()).hostname.toLowerCase().replace(/^www\./, '');
  } catch {
    return '';
  }
}

const TITLE_SUFFIX_RE = /\s*(?:[-_|｜—–]\s*)?(?:新浪财经|新浪新闻|网易新闻|腾讯新闻|搜狐新闻|凤凰网|澎湃新闻|界面新闻|每日经济新闻|第一财经|36氪|IT之家|快科技|央视新闻|人民日报|新华社|中国新闻网|环球网|观察者网|财联社|东方财富网|证券时报|北京青年报|极目新闻|九派新闻|封面新闻|上游新闻|光明网|人民网|新华网)$/;
const TITLE_BRACKET_RE = /[【\[（(](?:图|组图|视频|快讯|突发|最新|独家|全文|更新|多图|直播|附视频|热点)[】\]）)]/g;
const HTML_ENTITY_MAP: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', '#39': "'", nbsp: ' ' };

function decodeEntities(s: string): string {
  return s.replace(/&(#x?[0-9a-f]+|[a-z]+);/gi, (m, g) => HTML_ENTITY_MAP[String(g).toLowerCase()] ?? m);
}

/** 标题归一化：解码实体、去常见来源后缀/标签、全角转半角、小写、仅保留中日韩文字与字母数字 */
export function normalizeTitle(raw: string | undefined | null): string {
  let s = decodeEntities(String(raw ?? '')).trim();
  if (!s) return '';
  s = s.replace(TITLE_BRACKET_RE, ' ').replace(TITLE_SUFFIX_RE, '').trim();
  // 全角字母数字转半角
  s = s.replace(/[\uFF01-\uFF5E]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0xfee0));
  s = s.toLowerCase();
  s = s.replace(/[\s\p{P}\p{S}]+/gu, '');
  return s;
}

/** 字符二元组集合（CJK 与拉丁字母均适用） */
function bigrams(s: string): Set<string> {
  const out = new Set<string>();
  if (!s) return out;
  if (s.length === 1) {
    out.add(s);
    return out;
  }
  for (let i = 0; i < s.length - 1; i++) out.add(s.slice(i, i + 2));
  return out;
}

export function titleJaccard(a: string, b: string): number {
  const na = normalizeTitle(a);
  const nb = normalizeTitle(b);
  if (!na || !nb) return 0;
  if (na === nb) return 1;
  const A = bigrams(na);
  const B = bigrams(nb);
  let inter = 0;
  for (const g of A) if (B.has(g)) inter++;
  const union = A.size + B.size - inter;
  return union > 0 ? inter / union : 0;
}

/** 最长公共子串长度（动态规划，短标题足够） */
export function longestCommonSubstring(a: string, b: string): number {
  const na = normalizeTitle(a);
  const nb = normalizeTitle(b);
  if (!na || !nb) return 0;
  const m = na.length;
  const n = nb.length;
  let prev = new Array<number>(n + 1).fill(0);
  let best = 0;
  for (let i = 1; i <= m; i++) {
    const cur = new Array<number>(n + 1).fill(0);
    for (let j = 1; j <= n; j++) {
      if (na[i - 1] === nb[j - 1]) {
        cur[j] = (prev[j - 1] ?? 0) + 1;
        if (cur[j]! > best) best = cur[j]!;
      }
    }
    prev = cur;
  }
  return best;
}

/** 同事件相似度：Jaccard ≥ 0.55，或最长公共子串 ≥ 6 且占较长标题 ≥ 60%，或短标题完整包含于长标题 */
export function isSameEventTitle(a: string, b: string): boolean {
  const na = normalizeTitle(a);
  const nb = normalizeTitle(b);
  if (!na || !nb) return false;
  if (na === nb) return true;
  const short = na.length <= nb.length ? na : nb;
  const long = na.length <= nb.length ? nb : na;
  if (short.length >= 8 && long.includes(short)) return true;
  if (titleJaccard(na, nb) >= 0.55) return true;
  const lcs = longestCommonSubstring(na, nb);
  return lcs >= 6 && lcs / long.length >= 0.6;
}

/** 东八区日期 YYYY-MM-DD；无法解析返回 undefined */
export function toCnDay(raw: string | undefined | null): string | undefined {
  const s = (raw ?? '').trim();
  if (!s) return undefined;
  // 仅有 YYYY-MM-DD 或 YYYY/MM/DD 时直接取日
  const ymd = /^(\d{4})[-/年](\d{1,2})[-/月](\d{1,2})/.exec(s);
  if (ymd) {
    const y = Number(ymd[1]);
    const m = Number(ymd[2]);
    const d = Number(ymd[3]);
    if (m >= 1 && m <= 12 && d >= 1 && d <= 31) {
      // 带显式时区/时间且可解析时，仍按东八区换算
      if (/T\d{1,2}:\d{2}|:\d{2}:\d{2}/.test(s) && /(?:Z|[+-]\d{2}:?\d{2})$/i.test(s)) {
        const t = Date.parse(s);
        if (Number.isFinite(t)) return new Date(t + 8 * 3600 * 1000).toISOString().slice(0, 10);
      }
      return `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
    }
  }
  const t = Date.parse(s);
  if (Number.isFinite(t)) return new Date(t + 8 * 3600 * 1000).toISOString().slice(0, 10);
  return undefined;
}

function parseTimestamp(raw: string | undefined | null): number {
  const s = (raw ?? '').trim();
  if (!s) return Number.POSITIVE_INFINITY;
  const t = Date.parse(s);
  if (Number.isFinite(t)) return t;
  const cn = /^(\d{4})[年/-](\d{1,2})[月/-](\d{1,2})日?(?:\s*(\d{1,2}):(\d{2}))?/.exec(s);
  if (cn) {
    const t2 = Date.UTC(Number(cn[1]), Number(cn[2]) - 1, Number(cn[3]), Number(cn[4] ?? 0) - 8, Number(cn[5] ?? 0));
    if (Number.isFinite(t2)) return t2;
  }
  return Number.POSITIVE_INFINITY;
}

/** 聚合/转载站优先度更低；原始发布方（官网、央媒、地方政府、通报）更高 */
const AGGREGATOR_HINT = /(转载|综合|聚合|快讯|热搜|热榜|头条号|百家号|企鹅号|网易号|搜狐号|新浪看点|东方财富|同花顺|财富号|资讯|频道)/;
const PRIMARY_HINT = /(官网|官方|公告|通报|发布|政府|发改委|新华社|人民日报|央视|中新社|中国新闻网|新华网|人民网|光明网)/;

function sourceAuthority(source: string, url: string): number {
  const s = `${source} ${url}`;
  let score = 0;
  if (PRIMARY_HINT.test(s)) score += 2;
  if (AGGREGATOR_HINT.test(source)) score -= 1;
  return score;
}

function rawUrlOf(item: NewsLike): string {
  return String(item.url ?? item.link ?? '').trim();
}

function rawDateOf(item: NewsLike): string | undefined {
  const v = item.published_at ?? item.pubDate;
  return typeof v === 'string' && v.trim() ? v.trim() : undefined;
}

function rawSourceOf(item: NewsLike): string {
  const s = item.source;
  return typeof s === 'string' && s.trim() ? s.trim() : urlHost(rawUrlOf(item)) || '未知来源';
}

type Cluster<T> = {
  members: Array<{ item: T; index: number; canonical: string; date?: string }>;
  repUrls: Set<string>;
};

/**
 * 去重主函数：输入任意带 title 的新闻/主题条目，输出保留原始发布方并附转载计数的条目。
 * 规则：
 *  1. 规范化 URL 完全相同 → 同一事件（不论日期/标题）；
 *  2. 同日（双方日期均可解析时必须相同；任一方缺失日期时允许）且标题判定为同一事件 → 合并；
 *  3. 原始发布方：优先最早发布时间，其次权威度（原始方 > 聚合/转载），再次输入顺序。
 */
export function dedupeNews<T extends NewsLike>(items: T[]): Array<DedupedNews<T>> {
  const clusters: Array<Cluster<T>> = [];
  for (let index = 0; index < items.length; index++) {
    const item = items[index]!;
    if (!item || typeof item.title !== 'string' || !item.title.trim()) continue;
    const url = rawUrlOf(item);
    const canonical = canonicalizeUrl(url);
    const date = toCnDay(rawDateOf(item));
    let matched: Cluster<T> | undefined;
    // 第一轮：规范化 URL 精确匹配
    if (canonical) {
      matched = clusters.find((c) => c.repUrls.has(canonical));
    }
    // 第二轮：同日 + 标题事件相似度
    if (!matched) {
      for (const c of clusters) {
        for (const m of c.members) {
          if (date && m.date && date !== m.date) continue;
          if (isSameEventTitle(item.title, m.item.title)) {
            matched = c;
            break;
          }
          // 同一事件下原始标题与转发标题可能改写较大，但 URL 同站路径一致时也算（不同域名转载靠标题）
        }
        if (matched) break;
      }
    }
    if (matched) {
      matched.members.push({ item, index, canonical, date });
      if (canonical) matched.repUrls.add(canonical);
    } else {
      clusters.push({
        members: [{ item, index, canonical, date }],
        repUrls: new Set(canonical ? [canonical] : []),
      });
    }
  }

  const out: Array<DedupedNews<T>> = [];
  for (const cluster of clusters) {
    const ranked = [...cluster.members].sort((a, b) => {
      const ta = parseTimestamp(rawDateOf(a.item));
      const tb = parseTimestamp(rawDateOf(b.item));
      if (ta !== tb) return ta - tb; // 最早发布优先；无日期排最后
      const aa = sourceAuthority(rawSourceOf(a.item), rawUrlOf(a.item));
      const ab = sourceAuthority(rawSourceOf(b.item), rawUrlOf(b.item));
      if (aa !== ab) return ab - aa; // 更权威/原始优先
      // 跨站原始源优先于聚合站
      const ha = urlHost(rawUrlOf(a.item));
      const hb = urlHost(rawUrlOf(b.item));
      const aggA = AGGREGATOR_HINT.test(ha) || AGGREGATOR_HINT.test(rawSourceOf(a.item));
      const aggB = AGGREGATOR_HINT.test(hb) || AGGREGATOR_HINT.test(rawSourceOf(b.item));
      if (aggA !== aggB) return aggA ? 1 : -1;
      return a.index - b.index;
    });
    const origin = ranked[0]!;
    const originSource = rawSourceOf(origin.item);
    const mergedSources: string[] = [];
    for (const m of ranked) {
      const s = rawSourceOf(m.item);
      if (!mergedSources.includes(s)) mergedSources.push(s);
    }
    const repostCount = cluster.members.length - 1;
    const base: DedupedNews<T> = {
      ...origin.item,
      canonical_url: origin.canonical,
      url: rawUrlOf(origin.item),
      ...(rawDateOf(origin.item) ? { published_at: rawDateOf(origin.item) } : {}),
      origin_source: originSource,
      source: originSource,
      repost_count: repostCount,
      ...(repostCount > 0 ? { repost_label: `${repostCount} 家转载` } : {}),
      merged_sources: mergedSources,
      event_size: cluster.members.length,
      ...(cluster.members.find((m) => m.date)?.date ? { event_date: cluster.members.find((m) => m.date)!.date } : {}),
    };
    out.push(base);
  }
  return out;
}
