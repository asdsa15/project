/**
 * 轻量免 Key 实时联网搜索与安全自定义 RSS/网页抓取模块。
 *
 * - smartWebSearch(query):
 *   1. 天气意图（含“天气/气温/下雨/温度/穿衣”）直接调用 wttr.in 实时天气接口，精准返回温度/体感/湿度/降水；
 *   2. 热点/新闻意图自动附带实时头条/抖音热榜；
 *   3. 通用网页搜索并发请求 Bing 中国（过滤词典卡片）+ 360 搜索 + 百度搜索，
 *      每个引擎独立超时（6.5~7.5s），部分成功即合并去重返回（稳定优先；搜狗已对免 Key 抓取返回反爬空页，故不再使用）。
 * - fetchSafeCustomUrl(url): 校验公网 HTTP/HTTPS 地址（拦截内网 IP/localhost 防 SSRF），
 *   自动识别 RSS/Atom 或普通网页提取条目，供用户自定义简报信息源使用。
 */

export type SearchHit = {
  title: string;
  snippet: string;
  url: string;
  source: string;
  /** 结果标注的发布日期/时刻（ISO 字符串或 YYYY-MM-DD）；无法确定时为 null */
  published_at?: string | null;
  /** 提供该结果的检索提供方（searxng / bing / 360 / baidu / direct 等；可选，旧调用方无需关心） */
  provider?: string;
  /** 结果类别（general/news/finance/medical/legal/policy/weather/...；可选） */
  category?: string;
  /** true = 抓取正文失败，仅保留搜索摘要（S1） */
  summary_only?: boolean;
};

/**
 * 把 RSS pubDate / 网页日期文本 / 时间戳归一成 ISO 日期或时刻字符串。
 * 无法识别或不是真实日期时返回 null（绝不编造日期）。
 */
export function normalizePublishedAt(raw: unknown): string | null {
  if (raw === null || raw === undefined) return null;
  if (typeof raw === 'number' && Number.isFinite(raw)) {
    const ms = raw < 1e12 ? raw * 1000 : raw;
    const d = new Date(ms);
    return Number.isNaN(d.getTime()) ? null : d.toISOString();
  }
  const text = String(raw).trim();
  if (!text) return null;
  if (/^\d{10,13}$/.test(text)) {
    const n = Number(text);
    const ms = text.length <= 10 ? n * 1000 : n;
    const d = new Date(ms);
    return Number.isNaN(d.getTime()) ? null : d.toISOString();
  }
  const ymd = /^(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?$/.exec(text);
  if (ymd) {
    const y = Number(ymd[1]);
    const m = Number(ymd[2]);
    const d = Number(ymd[3]);
    const dt = new Date(Date.UTC(y, m - 1, d));
    if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
    return `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
  }
  const parsed = Date.parse(text);
  if (!Number.isNaN(parsed)) {
    // 形如 "2026-12-19 08:30" 的文本按东八区理解，避免服务器 UTC 时区把日期算错一天
    const local = /^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})[ T](\d{1,2}):(\d{2})(?::(\d{2}))?$/.exec(text);
    if (local) {
      const ms = Date.UTC(
        Number(local[1]),
        Number(local[2]) - 1,
        Number(local[3]),
        Number(local[4]) - 8,
        Number(local[5]),
        Number(local[6] ?? '0'),
      );
      return new Date(ms).toISOString();
    }
    return new Date(parsed).toISOString();
  }
  return null;
}

/** 从搜索结果 HTML 块中尽力提取日期（只认带年份的完整日期，避免把“12月20日”归到错误年份） */
function extractPublishedAtFromHtml(block: string): string | null {
  const newsDt = block.match(/class="[^"]*news_dt[^"]*"[^>]*>([\s\S]*?)<\/span>/i);
  if (newsDt) {
    const v = normalizePublishedAt(stripHtml(newsDt[1]!));
    if (v) return v;
  }
  const text = stripHtml(block);
  const m = /((?:19|20)\d{2})[年\-/.](\d{1,2})[月\-/.](\d{1,2})日?/.exec(text);
  if (m) return normalizePublishedAt(`${m[1]}-${m[2]}-${m[3]}`);
  return null;
}

const UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

const NAMED_ENTITIES: Record<string, string> = {
  nbsp: ' ', ensp: ' ', emsp: ' ', thinsp: ' ', amp: '&', lt: '<', gt: '>', quot: '"', apos: "'",
  middot: '·', hellip: '…', mdash: '—', ndash: '–', ldquo: '“', rdquo: '”', lsquo: '‘', rsquo: '’',
  copy: '©', reg: '®', trade: '™', laquo: '«', raquo: '»',
};

function decodeEntities(text: string): string {
  return text.replace(/&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);/g, (whole, body: string) => {
    if (body[0] === '#') {
      const hex = body[1] === 'x' || body[1] === 'X';
      const code = hex ? parseInt(body.slice(2), 16) : parseInt(body.slice(1), 10);
      if (!Number.isFinite(code) || code <= 0 || code > 0x10ffff) return '';
      try {
        return String.fromCodePoint(code);
      } catch {
        return '';
      }
    }
    return NAMED_ENTITIES[body.toLowerCase()] ?? whole;
  });
}

function stripHtml(html: string): string {
  const text = html
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/<!--[\s\S]*?-->/g, ' ')
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    // 高亮/字体类内联标签直接去掉（否则中文词会被拆出空格）；其他块级标签换空格
    .replace(/<\/?(?:em|strong|b|i|u|mark|font|span|small|sup|sub)\b[^>]*>/gi, '')
    .replace(/<[^>]+>/g, ' ');
  return decodeEntities(text)
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\ufeff]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

/** 给单个引擎加硬性截止时间：即使底层连接卡住，也不会拖垮整体搜索 */
export function withDeadline<T>(promise: Promise<T>, ms: number, fallback: T): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const guard = new Promise<T>((resolve) => {
    timer = setTimeout(() => resolve(fallback), ms);
  });
  return Promise.race([promise.catch(() => fallback), guard]).finally(() => {
    if (timer) clearTimeout(timer);
  });
}

export async function fetchHtml(url: string, timeoutMs = 8000): Promise<string> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: {
        'User-Agent': UA,
        Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      },
      redirect: 'follow',
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return await res.text();
  } finally {
    clearTimeout(timer);
  }
}

const CITY_PINYIN: Record<string, string> = {
  成都: 'Chengdu', 北京: 'Beijing', 上海: 'Shanghai', 广州: 'Guangzhou', 深圳: 'Shenzhen',
  杭州: 'Hangzhou', 南京: 'Nanjing', 武汉: 'Wuhan', 重庆: 'Chongqing', 西安: 'Xian',
  长沙: 'Changsha', 苏州: 'Suzhou', 天津: 'Tianjin', 郑州: 'Zhengzhou', 济南: 'Jinan',
  青岛: 'Qingdao', 厦门: 'Xiamen', 合肥: 'Hefei', 昆明: 'Kunming', 沈阳: 'Shenyang',
  哈尔滨: 'Harbin', 南宁: 'Nanning', 海口: 'Haikou', 福州: 'Fuzhou', 南昌: 'Nanchang',
};

/** 识别天气查询并直连 wttr.in 实时天气 JSON */
async function tryWeatherDirect(query: string): Promise<SearchHit | null> {
  if (!/(天气|气温|温度|下雨|穿衣|冷不冷|热不热)/.test(query)) return null;
  const cleaned = query
    .replace(/(查看|查询|查一下|帮我查|请问|今天|今日|明天|现在|实时|的|一下|怎么样|如何|天气|气温|温度|下雨|穿衣|预报)/g, '')
    .replace(/[？?！!。，,\s]/g, '')
    .trim();
  const city = cleaned.length >= 2 && cleaned.length <= 12 ? cleaned : '成都';
  const queryCity = CITY_PINYIN[city.replace(/市$/, '')] ?? city;

  try {
    const raw = await fetchHtml(`https://wttr.in/${encodeURIComponent(queryCity)}?format=j1&lang=zh`, 7500);
    const data = JSON.parse(raw) as {
      current_condition?: Array<{
        temp_C?: string;
        FeelsLikeC?: string;
        humidity?: string;
        windspeedKmph?: string;
        lang_zh?: Array<{ value?: string }>;
        weatherDesc?: Array<{ value?: string }>;
      }>;
      weather?: Array<{
        date?: string;
        mintempC?: string;
        maxtempC?: string;
        hourly?: Array<{ chanceofrain?: string }>;
      }>;
    };
    const cur = data.current_condition?.[0];
    if (!cur) return null;
    const desc = cur.lang_zh?.[0]?.value ?? cur.weatherDesc?.[0]?.value ?? '';
    const days = (data.weather ?? []).slice(0, 3).map((d) => {
      const rain = d.hourly?.[4]?.chanceofrain ?? '0';
      return `${d.date}: ${d.mintempC}~${d.maxtempC}°C(降水概率${rain}%)`;
    });
    return {
      title: `${city}实时天气预报`,
      snippet: `当前 ${desc}，气温 ${cur.temp_C}°C（体感 ${cur.FeelsLikeC}°C），湿度 ${cur.humidity}%，风速 ${cur.windspeedKmph}km/h。未来3天：${days.join('；')}`,
      url: `https://wttr.in/${encodeURIComponent(city)}`,
      source: 'wttr.in实时气象',
      published_at: new Date().toISOString(),
    };
  } catch {
    return null;
  }
}

/** 识别新闻/热点意图并直连头条实时热榜 + 科技资讯 RSS */
async function tryNewsDirect(query: string): Promise<SearchHit[]> {
  if (!/(新闻|热点|热搜|大事件|发生什么|科技|AI|数码|最新消息|资讯)/.test(query)) return [];
  const results: SearchHit[] = [];
  const [ttRes, ithomeRes] = await Promise.allSettled([
    fetchHtml('https://www.toutiao.com/hot-event/hot-board/?origin=toutiao_pc', 6500),
    fetchHtml('https://www.ithome.com/rss/', 6500),
  ]);
  if (ithomeRes.status === 'fulfilled') {
    const blocks = ithomeRes.value.match(/<item\b[\s\S]*?<\/item>/gi) ?? [];
    for (const b of blocks.slice(0, 6)) {
      const t = b.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
      const l = b.match(/<link[^>]*>([\s\S]*?)<\/link>/i);
      const pd = b.match(/<pubDate[^>]*>([\s\S]*?)<\/pubDate>/i);
      const title = t ? stripHtml(t[1]!) : '';
      if (title.length >= 4) {
        results.push({
          title,
          snippet: `IT之家最新科技快讯：${title}`,
          url: l ? stripHtml(l[1]!) : 'https://www.ithome.com/',
          source: 'IT之家科技快讯',
          published_at: pd ? normalizePublishedAt(stripHtml(pd[1]!)) : extractPublishedAtFromHtml(b),
        });
      }
    }
  }
  if (ttRes.status === 'fulfilled') {
    try {
      const data = JSON.parse(ttRes.value) as {
        data?: Array<{ Title?: string; Url?: string; PublishTime?: string | number }>;
      };
      for (const i of (data.data ?? []).filter((x) => x.Title).slice(0, 6)) {
        results.push({
          title: i.Title!,
          snippet: `今日头条实时热榜：${i.Title!}`,
          url: i.Url ?? 'https://www.toutiao.com/',
          source: '头条实时热榜',
          published_at: normalizePublishedAt(i.PublishTime),
        });
      }
    } catch {
      // ignore
    }
  }
  return results;
}

/** Bing 中国网页搜索（过滤词典垃圾卡片） */
async function searchBingCn(query: string, limit = 6): Promise<SearchHit[]> {
  const url = `https://cn.bing.com/search?q=${encodeURIComponent(query)}&ensearch=0`;
  const html = await fetchHtml(url, 7500);
  const hits: SearchHit[] = [];

  const blocks = html.match(/<li[^>]+class="[^"]*b_algo[^"]*"[^>]*>[\s\S]*?<\/li>/gi) ?? [];
  for (const block of blocks) {
    const linkMatch = block.match(/<h2[^>]*>\s*<a[^>]+href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/i);
    if (!linkMatch) continue;
    const href = linkMatch[1]!.trim();
    const title = stripHtml(linkMatch[2]!);
    if (/dict\.bing|必应词典|什么意思|英文翻译/.test(href + title)) continue;
    const pMatch = block.match(/<p[^>]*>([\s\S]*?)<\/p>/i);
    const snippet = pMatch ? stripHtml(pMatch[1]!) : '';
    if (title.length >= 2) {
      hits.push({
        title,
        snippet: snippet.slice(0, 180),
        url: href,
        source: 'Bing搜索',
        published_at: extractPublishedAtFromHtml(block),
      });
    }
    if (hits.length >= limit) break;
  }
  return hits;
}

/** 百度网页搜索：按 c-container 卡片起点切分，优先取卡片 mu 属性里的真实落地页，摘要取 summary-text */
async function searchBaidu(query: string, limit = 6): Promise<SearchHit[]> {
  const url = `https://www.baidu.com/s?wd=${encodeURIComponent(query)}&rn=${limit + 2}`;
  const html = await fetchHtml(url, 7500);
  const hits: SearchHit[] = [];
  const starts: Array<{ index: number; tag: string }> = [];
  const openRe = /<div\b[^>]*class="[^"]*\bc-container\b[^"]*"[^>]*>/gi;
  let m: RegExpExecArray | null;
  while ((m = openRe.exec(html))) starts.push({ index: m.index, tag: m[0] });
  for (let i = 0; i < starts.length && hits.length < limit; i++) {
    const start = starts[i]!;
    const seg = html.slice(start.index, starts[i + 1]?.index ?? Math.min(html.length, start.index + 12000));
    if (/百度安全验证/.test(seg.slice(0, 600))) continue;
    const h3Match = seg.match(/<h3\b[^>]*>[\s\S]*?<\/h3>/i);
    if (!h3Match) continue; // 没有标题的热榜/相关搜索/视频卡片不算网页结果
    const aMatch = h3Match[0].match(/<a\b[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/i);
    if (!aMatch) continue;
    const title = stripHtml(aMatch[2]!);
    if (title.length < 3) continue;
    const mu = /\bmu="([^"]+)"/i.exec(start.tag)?.[1];
    const direct = mu ? decodeEntities(mu) : '';
    const href = /^https?:\/\//i.test(direct) ? direct : aMatch[1]!.trim();
    if (!/^https?:\/\//i.test(href)) continue;
    const sum = seg.match(/class="[^"]*(?:summary-text|c-abstract|content-right|c-span-last)[^"]*"[^>]*>([\s\S]{0,1200})/i);
    let snippet = sum ? stripHtml(sum[1]!) : '';
    if (!snippet) {
      const after = seg.slice((h3Match.index ?? 0) + h3Match[0].length);
      snippet = stripHtml(after).slice(0, 180);
    }
    hits.push({
      title,
      snippet: snippet.slice(0, 180),
      url: href,
      source: '百度实时搜索',
      published_at: extractPublishedAtFromHtml(seg),
    });
  }
  return hits;
}

/** 360 搜索：结果卡片 li.res-list，标题链接的 data-mdurl 即真实目标地址（href 本身是 so.com 跳转） */
async function searchSo360(query: string, limit = 6): Promise<SearchHit[]> {
  const url = `https://www.so.com/s?q=${encodeURIComponent(query)}`;
  const html = await fetchHtml(url, 7000);
  const hits: SearchHit[] = [];
  const starts: Array<{ index: number }> = [];
  const openRe = /<li\b[^>]*class="[^"]*\bres-list\b[^"]*"[^>]*>/gi;
  let m: RegExpExecArray | null;
  while ((m = openRe.exec(html))) starts.push({ index: m.index });
  for (let i = 0; i < starts.length && hits.length < limit; i++) {
    const seg = html.slice(starts[i]!.index, starts[i + 1]?.index ?? Math.min(html.length, starts[i]!.index + 12000));
    const h3 = seg.match(/<h3\b[^>]*>[\s\S]*?<\/h3>/i);
    if (!h3) continue;
    const aMatch = h3[0].match(/<a\b([^>]*)>([\s\S]*?)<\/a>/i);
    if (!aMatch) continue;
    const title = stripHtml(aMatch[2]!);
    if (title.length < 3) continue;
    const attrs = aMatch[1]!;
    const md = /\bdata-mdurl="([^"]+)"/i.exec(attrs)?.[1];
    const rawHref = /\bhref="([^"]+)"/i.exec(attrs)?.[1] ?? '';
    let href = md ? decodeEntities(md) : decodeEntities(rawHref);
    if (href.startsWith('//')) href = `https:${href}`;
    if (!/^https?:\/\//i.test(href)) continue;
    // 过滤 360 站内聚合/生成页（不是原始来源）
    if (/^https?:\/\/(?:ai\.so\.com\/search|news\.so\.com\/ns)/i.test(href)) continue;
    const sum =
      seg.match(/<span\b[^>]*data-result-summary[^>]*>([\s\S]*?)<\/span>/i) ??
      seg.match(/class="[^"]*res-list-summary[^"]*"[^>]*>([\s\S]*?)<\/span>/i) ??
      seg.match(/<p\b[^>]*>([\s\S]*?)<\/p>/i);
    const snippet = sum ? stripHtml(sum[1]!) : '';
    hits.push({
      title,
      snippet: snippet.slice(0, 180),
      url: href,
      source: '360搜索',
      published_at: extractPublishedAtFromHtml(seg),
    });
  }
  return hits;
}

/** 智能实时联网搜索：直连天气/热榜 + Bing/360/百度多源并发，单引擎独立超时，合并去重 */
export async function webSearch(query: string, limit = 6): Promise<SearchHit[]> {
  const clean = query.trim();
  if (!clean) return [];

  const [weatherRes, newsRes, bingRes, so360Res, baiduRes] = await Promise.allSettled([
    withDeadline(tryWeatherDirect(clean), 8000, null),
    withDeadline(tryNewsDirect(clean), 7500, [] as SearchHit[]),
    withDeadline(searchBingCn(clean, limit), 8000, [] as SearchHit[]),
    withDeadline(searchSo360(clean, limit), 7500, [] as SearchHit[]),
    withDeadline(searchBaidu(clean, limit), 8000, [] as SearchHit[]),
  ]);

  const merged: SearchHit[] = [];
  const seen = new Set<string>();
  const push = (hit: SearchHit) => {
    const urlKey = hit.url.trim().replace(/#.*$/, '').replace(/[?&](?:utm_[^=]+|from|spm|source|ref)=[^&]*/g, '').replace(/[?&]+$/, '');
    const titleKey = hit.title.replace(/\s+/g, '').replace(/[（(]转载[)）]|_百度百科$|-?\s*百度搜索$/, '').slice(0, 22);
    if (!urlKey || seen.has(`u:${urlKey}`) || seen.has(`t:${titleKey}`)) return;
    seen.add(`u:${urlKey}`);
    seen.add(`t:${titleKey}`);
    merged.push(hit);
  };

  if (weatherRes.status === 'fulfilled' && weatherRes.value) push(weatherRes.value);
  if (newsRes.status === 'fulfilled') {
    for (const h of newsRes.value) {
      push(h);
      if (merged.length >= limit + 2) return merged;
    }
  }
  // 同一网页可能在多个引擎重复出现；Bing/360 优先（摘要干净、直链可用），百度兜底（补充中文长尾）
  for (const r of [bingRes, so360Res, baiduRes]) {
    if (r.status !== 'fulfilled') continue;
    for (const hit of r.value) {
      push(hit);
      if (merged.length >= limit + 2) return merged;
    }
  }
  return merged;
}

function privateIpv4(host: string): boolean {
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (!m) return false;
  const parts = m.slice(1).map(Number);
  if (parts.some((n) => !Number.isFinite(n) || n < 0 || n > 255)) return true;
  const [a, b] = parts as [number, number, number, number];
  if (a === 0) return true; // 0.0.0.0/8
  if (a === 10) return true; // 10/8
  if (a === 100 && b >= 64 && b <= 127) return true; // 100.64/10
  if (a === 127) return true; // loopback
  if (a === 169 && b === 254) return true; // link-local / cloud metadata (169.254.169.254)
  if (a === 172 && b >= 16 && b <= 31) return true; // 172.16/12
  if (a === 192 && b === 168) return true; // 192.168/16
  if (a === 192 && b === 0 && parts[2] === 0) return true;
  if (a === 198 && (b === 18 || b === 19)) return true;
  if (a >= 224) return true; // multicast / reserved / broadcast
  return false;
}

function privateIpv6(host: string): boolean {
  const h = host.startsWith('[') && host.endsWith(']') ? host.slice(1, -1) : host;
  if (!h.includes(':')) return false;
  const lower = h.toLowerCase();
  if (lower === '::' || lower === '::1' || lower === '0:0:0:0:0:0:0:1' || lower === '0:0:0:0:0:0:0:0') return true;
  // IPv4-mapped / compatible: ::ffff:127.0.0.1 / ::127.0.0.1
  const v4 = /(?:^|:)(?:ffff:)?(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})$/.exec(lower);
  if (v4) return privateIpv4(v4[1]!);
  const first = lower.split(':')[0] ?? '';
  const firstVal = parseInt(first || '0', 16);
  if (!Number.isFinite(firstVal)) return true;
  if ((firstVal & 0xfe00) === 0xfc00) return true; // fc00::/7 unique local
  if ((firstVal & 0xffc0) === 0xfe80) return true; // fe80::/10 link-local
  if ((firstVal & 0xff00) === 0xff00) return true; // ff00::/8 multicast
  if ((firstVal & 0xffc0) === 0xfec0) return true; // site-local deprecated
  return false;
}

/** 校验 URL 是否为公网安全地址（防止 SSRF）：仅 http/https、禁止凭据、禁止私网/回环/链路本地/元数据地址 */
export function isSafePublicUrl(raw: string): boolean {
  try {
    const u = new URL(raw.trim());
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return false;
    if (u.username || u.password) return false;
    const host = u.hostname.toLowerCase().replace(/\.$/, '');
    if (!host) return false;
    if (
      host === 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.lan') ||
      host === 'metadata' ||
      host === 'metadata.google.internal' ||
      host === 'instance-data'
    ) {
      return false;
    }
    if (privateIpv4(host)) return false;
    if (privateIpv6(host)) return false;
    return true;
  } catch {
    return false;
  }
}

export class UnsafeUrlError extends Error {
  code: 'unsafe_url' | 'unsafe_redirect' | 'too_many_redirects' | 'too_large';
  constructor(code: UnsafeUrlError['code'], message: string) {
    super(message);
    this.code = code;
    this.name = 'UnsafeUrlError';
  }
}

export type SafeFetchOptions = {
  timeoutMs?: number;
  maxRedirects?: number;
  maxBytes?: number;
  headers?: Record<string, string>;
  /** 测试注入 fetch（默认全局 fetch） */
  fetchImpl?: typeof fetch;
  method?: 'GET' | 'POST';
  body?: string;
};

export type SafeFetchResult = {
  text: string;
  status: number;
  contentType: string;
  finalUrl: string;
  bytes: number;
  redirects: number;
};

/**
 * 安全抓取公网 URL（S1）：复用并加强 isSafePublicUrl：
 *  - 只允许 http/https，拒绝 URL 内凭据；
 *  - 手工跟随重定向（最多 maxRedirects 跳），每一跳目标都重新做公网安全校验，跳往私网/回环/元数据地址立即拒绝；
 *  - 硬性超时与最大响应体限制，防止拖垮调用方。
 */
export async function fetchSafeCustomUrl(rawUrl: string, opts: SafeFetchOptions = {}): Promise<SafeFetchResult> {
  const doFetch = opts.fetchImpl ?? fetch;
  const maxRedirects = opts.maxRedirects ?? 3;
  const maxBytes = opts.maxBytes ?? 2 * 1024 * 1024;
  const timeoutMs = opts.timeoutMs ?? 9000;
  let current = rawUrl.trim();
  if (!isSafePublicUrl(current)) throw new UnsafeUrlError('unsafe_url', '目标是私网/回环/非公网地址或包含凭据，已拒绝读取');
  let redirects = 0;
  for (;;) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const res = await doFetch(current, {
        method: opts.method ?? 'GET',
        headers: {
          'User-Agent': UA,
          Accept: 'application/rss+xml, application/atom+xml, application/xml, application/json, text/html, text/plain, */*',
          'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          ...(opts.headers ?? {}),
        },
        redirect: 'manual',
        ...(opts.body !== undefined ? { body: opts.body } : {}),
        signal: controller.signal,
      });
      if (res.status >= 300 && res.status < 400) {
        const loc = res.headers.get('location');
        if (!loc) throw new UnsafeUrlError('unsafe_redirect', `HTTP ${res.status} 重定向缺少 Location`);
        if (redirects >= maxRedirects) throw new UnsafeUrlError('too_many_redirects', '重定向次数过多');
        let next: string;
        try {
          next = new URL(loc, current).toString();
        } catch {
          throw new UnsafeUrlError('unsafe_redirect', '重定向地址无效');
        }
        if (!isSafePublicUrl(next)) throw new UnsafeUrlError('unsafe_redirect', '重定向目标为私网/回环/不安全地址，已拒绝');
        current = next;
        redirects += 1;
        continue;
      }
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const contentType = String(res.headers.get('content-type') ?? '');
      const reader = res.body?.getReader();
      let bytes = 0;
      let text = '';
      if (reader) {
        const chunks: Uint8Array[] = [];
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          if (!value) continue;
          bytes += value.byteLength;
          if (bytes > maxBytes) {
            try {
              await reader.cancel();
            } catch {
              /* ignore */
            }
            throw new UnsafeUrlError('too_large', '响应内容过大，已中止读取');
          }
          chunks.push(value);
        }
        const merged = new Uint8Array(bytes);
        let off = 0;
        for (const c of chunks) {
          merged.set(c, off);
          off += c.byteLength;
        }
        text = new TextDecoder('utf-8').decode(merged);
      } else {
        const buf = new Uint8Array(await res.arrayBuffer());
        bytes = buf.byteLength;
        if (bytes > maxBytes) throw new UnsafeUrlError('too_large', '响应内容过大，已中止读取');
        text = new TextDecoder('utf-8').decode(buf);
      }
      return { text, status: res.status, contentType, finalUrl: current, bytes, redirects };
    } finally {
      clearTimeout(timer);
    }
  }
}

/** 导出：供其他模块按同一规则清洗 HTML（不导出命名实体表） */
export function stripHtmlTags(html: string): string {
  return stripHtml(html);
}

/** 安全抓取用户自定义 RSS/网页链接，提取标题列表供简报 AI 整合 */
export async function fetchCustomUrlItems(
  rawUrl: string,
  limit = 6,
): Promise<Array<{ title: string; link: string; source: string }>> {
  if (!isSafePublicUrl(rawUrl)) return [];
  const u = new URL(rawUrl.trim());
  const sourceName = `自定义·${u.hostname.replace(/^www\./, '')}`;
  let text: string;
  try {
    const fetched = await fetchSafeCustomUrl(u.toString(), { timeoutMs: 9000 });
    text = fetched.text;
  } catch {
    return [];
  }

  if (/<(item|entry)\b/i.test(text)) {
    const out: Array<{ title: string; link: string; source: string }> = [];
    const blocks = text.match(/<(item|entry)\b[\s\S]*?<\/\1>/gi) ?? [];
    for (const block of blocks) {
      const t = block.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
      const l = block.match(/<link[^>]*href="([^"]+)"/i) ?? block.match(/<link[^>]*>([\s\S]*?)<\/link>/i);
      const title = t ? stripHtml(t[1]!) : '';
      const link = l ? stripHtml(l[1]!) : u.toString();
      if (title.length >= 4) {
        out.push({ title, link, source: sourceName });
      }
      if (out.length >= limit) break;
    }
    if (out.length > 0) return out;
  }

  const titleMatch = text.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  const pageTitle = titleMatch ? stripHtml(titleMatch[1]!) : sourceName;
  const hMatches = text.match(/<h[123][^>]*>([\s\S]*?)<\/h[123]>/gi) ?? [];
  const items: Array<{ title: string; link: string; source: string }> = [];
  for (const h of hMatches) {
    const clean = stripHtml(h);
    if (clean.length >= 8 && clean.length <= 80 && !items.some((i) => i.title === clean)) {
      items.push({ title: clean, link: u.toString(), source: sourceName });
    }
    if (items.length >= limit) break;
  }
  if (items.length === 0 && pageTitle) {
    items.push({ title: pageTitle.slice(0, 80), link: u.toString(), source: sourceName });
  }
  return items;
}
