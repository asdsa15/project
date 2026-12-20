/**
 * 地点搜索 + 目的地代表图片（1.4.6 足迹地图）。
 *
 *  GET /api/places/search?q=成都&limit=8
 *    → Open-Meteo Geocoding（免 Key，服务端 ECS 与天气共用同一上游）正向解析城市/景点名，
 *      结果统一为 { name, province, country, lat, lng, country_code }，中国结果优先。
 *  GET /api/place-photo?name=成都&province=四川
 *    → 取该地的代表性风景图：{ image_url, title, source, page_url, cached }。
 *      依次尝试中文维基百科 REST summary → 必应图片搜索首图 → 百度百科 og:image；
 *      每个源都有独立超时与总预算，全部失败返回 200 + { image_url: null }，绝不 5xx。
 *
 * 设计参考成熟旅行足迹产品的做法（Wanderlog 的地点图钉 + 旅行记录、Google Maps Timeline 的
 * 地点/照片回忆、高德/马蜂窝的「点亮城市」）：地点搜索与定位自动填表降低记录成本，
 * 点亮后以「城市 → 我的旅行 + 上传照片 + 目的地氛围图」形成闭环；图片只做展示，不落盘。
 * 鉴权由 app.ts 的全局 onRequest 钩子负责，本文件不重复挂鉴权。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { normalizeRegionName } from '../lib/geo.js';

const USER_AGENT =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36 LifeOS/1.4.6';
const JSON_HEADERS: Record<string, string> = { accept: 'application/json' };
const HTML_HEADERS: Record<string, string> = {
  accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
  'accept-language': 'zh-CN,zh;q=0.9,en;q=0.6',
};

const SEARCH_TTL_MS = 24 * 60 * 60 * 1000;
const PHOTO_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const PHOTO_MISS_TTL_MS = 15 * 60 * 1000;
const MAX_SEARCH_CACHE = 400;
const MAX_PHOTO_CACHE = 300;
/** 一次 /api/place-photo 的总预算：客户端超时 15s，服务端最坏 ~9s 内必须返回。 */
const PHOTO_BUDGET_MS = 9000;
const WIKI_BUDGET_MS = 3200;
const BING_BUDGET_MS = 4000;
const BAIKE_BUDGET_MS = 2600;

export type PlacePhotoSource = 'wikipedia' | 'bing' | 'baike';

export interface PlaceItem {
  name: string;
  province: string;
  country: string;
  lat: number;
  lng: number;
  country_code: string;
  feature_code: string;
  population: number;
}

export interface PlacePhoto {
  image_url: string | null;
  title: string;
  source: PlacePhotoSource | null;
  page_url: string | null;
}

export interface BingImageHit {
  image_url: string;
  page_url: string;
  title: string;
}

interface CacheEntry<T> {
  value: T;
  expiresAt: number;
}

const searchCache = new Map<string, CacheEntry<PlaceItem[]>>();
const photoCache = new Map<string, CacheEntry<PlacePhoto>>();
const photoInflight = new Map<string, Promise<PlacePhoto>>();

/** 测试用：清空内存缓存。 */
export function resetPlaceCaches(): void {
  searchCache.clear();
  photoCache.clear();
  photoInflight.clear();
}

function cacheGet<T>(map: Map<string, CacheEntry<T>>, key: string): T | undefined {
  const hit = map.get(key);
  if (!hit) return undefined;
  if (hit.expiresAt <= Date.now()) {
    map.delete(key);
    return undefined;
  }
  // 刷新 LRU 顺序（Map 按插入顺序迭代）
  map.delete(key);
  map.set(key, hit);
  return hit.value;
}

function cacheSet<T>(
  map: Map<string, CacheEntry<T>>,
  key: string,
  value: T,
  ttlMs: number,
  maxSize: number,
): void {
  if (map.size >= maxSize && !map.has(key)) {
    const oldest = map.keys().next();
    if (!oldest.done) map.delete(oldest.value);
  }
  map.set(key, { value, expiresAt: Date.now() + ttlMs });
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function asString(value: unknown): string {
  return typeof value === 'string' ? value.trim() : '';
}

function asFinite(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

function isHttpUrl(value: unknown): value is string {
  if (typeof value !== 'string') return false;
  const s = value.trim();
  if (!/^https?:\/\/[^\s"'<>]+$/i.test(s)) return false;
  return true;
}

/* -------------------------------------------------------------------------- */
/* Open-Meteo 正向地理编码                                                     */
/* -------------------------------------------------------------------------- */

/** 构造 Open-Meteo 正向搜索 URL；多取一些候选，便于把中国结果排在前面。 */
export function buildPlaceSearchUrl(query: string, limit: number): string {
  const count = Math.min(30, Math.max(8, limit * 3));
  const params = new URLSearchParams({
    name: query,
    count: String(count),
    language: 'zh',
    format: 'json',
  });
  return `https://geocoding-api.open-meteo.com/v1/search?${params.toString()}`;
}

/**
 * 把 Open-Meteo 的 results 归一为客户端可直接使用的 {name, province, country, lat, lng}：
 *  - 中国结果优先（country_code === CN），其次按人口/知名度降序；
 *  - 省名走与逆地理编码相同的归一（四川省→四川），城市名保留上游中文名；
 *  - 过滤缺坐标/缺名称的脏行与重复项。
 */
export function parseOpenMeteoPlaces(payload: unknown): PlaceItem[] {
  const root = asRecord(payload);
  const rows = Array.isArray(root?.results) ? root.results : [];
  const items: PlaceItem[] = [];
  const seen = new Set<string>();
  for (const raw of rows) {
    const r = asRecord(raw);
    if (!r) continue;
    const name = asString(r.name);
    const lat = asFinite(r.latitude);
    const lng = asFinite(r.longitude);
    if (!name || lat === null || lng === null) continue;
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) continue;
    const code = asString(r.country_code).toUpperCase();
    const admin1 = asString(r.admin1);
    const province = admin1 ? normalizeRegionName(admin1, 'province') : '';
    const key = `${name}|${province}|${lat.toFixed(2)}|${lng.toFixed(2)}`;
    if (seen.has(key)) continue;
    seen.add(key);
    items.push({
      name,
      province,
      country: asString(r.country),
      lat,
      lng,
      country_code: code,
      feature_code: asString(r.feature_code),
      population: asFinite(r.population) ?? 0,
    });
  }
  const rank = (item: PlaceItem): number => {
    const china = item.country_code === 'CN' ? 0 : 1;
    // 城市/居民点（PPL*）优先于行政区、景点等其它要素
    const settlement = item.feature_code.startsWith('PPL') ? 0 : 1;
    return china * 10 + settlement;
  };
  items.sort((a, b) => {
    const ra = rank(a);
    const rb = rank(b);
    if (ra !== rb) return ra - rb;
    if (b.population !== a.population) return b.population - a.population;
    return a.name.length - b.name.length;
  });
  return items;
}

/* -------------------------------------------------------------------------- */
/* 代表图片源解析（纯函数，便于单测）                                           */
/* -------------------------------------------------------------------------- */

function decodeHtmlEntities(raw: string): string {
  return raw
    .replace(/&quot;/g, '"')
    .replace(/&#0*34;/g, '"')
    .replace(/&#x0*22;/gi, '"')
    .replace(/&#0*39;/g, "'")
    .replace(/&#x0*27;/gi, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&amp;/g, '&')
    .replace(/\\u002f/gi, '/')
    .replace(/\\\//g, '/');
}

/**
 * 解析必应图片搜索结果页：每个结果的 `m` 属性里带有 JSON `{murl,turl,purl,t}`。
 * 返回按页面顺序的图片列表（murl=原图地址，purl=来源页，t=标题）。
 */
export function parseBingImages(html: string): BingImageHit[] {
  const decoded = decodeHtmlEntities(html);
  const hits: BingImageHit[] = [];
  const seen = new Set<string>();
  const re = /"murl"\s*:\s*"(https?:\/\/[^"]+)"([^}]*)\}/g;
  let match: RegExpExecArray | null;
  while ((match = re.exec(decoded)) !== null) {
    const imageUrl = (match[1] ?? '').trim();
    const rest = match[2] ?? '';
    if (!isHttpUrl(imageUrl) || seen.has(imageUrl)) continue;
    // 排除占位图/像素图/非图片资源
    if (/(1x1|spacer|blank)\.(gif|png)/i.test(imageUrl)) continue;
    seen.add(imageUrl);
    const purl = /"purl"\s*:\s*"([^"]+)"/.exec(rest)?.[1] ?? '';
    const title = /"t"\s*:\s*"([^"]*)"/.exec(rest)?.[1] ?? '';
    hits.push({
      image_url: imageUrl,
      page_url: isHttpUrl(purl) ? purl : '',
      title: title.trim(),
    });
    if (hits.length >= 12) break;
  }
  return hits;
}

/** 解析中文维基百科 REST summary：优先 originalimage，其次 thumbnail。 */
export function parseWikipediaSummary(payload: unknown, fallbackTitle: string): PlacePhoto | null {
  const root = asRecord(payload);
  if (!root) return null;
  // 消歧义页/未找到
  if (asString(root.type).toLowerCase().includes('disambiguation')) return null;
  const original = asRecord(root.originalimage);
  const thumb = asRecord(root.thumbnail);
  const image = isHttpUrl(original?.source)
    ? original.source
    : isHttpUrl(thumb?.source)
      ? thumb.source
      : null;
  if (!image) return null;
  const title = asString(root.title) || fallbackTitle;
  const contentUrls = asRecord(root.content_urls);
  const desktop = asRecord(contentUrls?.desktop);
  const page = isHttpUrl(desktop?.page)
    ? desktop.page
    : `https://zh.wikipedia.org/wiki/${encodeURIComponent(title)}`;
  return { image_url: image, title, source: 'wikipedia', page_url: page };
}

/** 解析百度百科词条页的 og:image（通常是词条首图/封面）。 */
export function parseBaikeImage(html: string, title: string): PlacePhoto | null {
  const patterns = [
    /<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']/i,
    /<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:image["']/i,
  ];
  for (const pattern of patterns) {
    const m = pattern.exec(html);
    if (!m) continue;
    const url = decodeHtmlEntities(m[1] ?? '').trim();
    if (!isHttpUrl(url)) continue;
    // 百度通用占位 logo 不是地点图
    if (/baidu\.com\/img\/|logo/i.test(url) && /\.(gif|svg)(\?|$)/i.test(url)) continue;
    return {
      image_url: url,
      title,
      source: 'baike',
      page_url: `https://baike.baidu.com/item/${encodeURIComponent(title)}`,
    };
  }
  return null;
}

/* -------------------------------------------------------------------------- */
/* 上游抓取（全部带超时，失败返回 null 走下一源）                                 */
/* -------------------------------------------------------------------------- */

interface FetchedText {
  text: string;
  finalUrl: string;
}

async function fetchText(
  url: string,
  timeoutMs: number,
  headers: Record<string, string>,
): Promise<FetchedText | null> {
  if (timeoutMs < 200) return null;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: { 'user-agent': USER_AGENT, ...headers },
      redirect: 'follow',
      signal: controller.signal,
    });
    if (!res.ok) return null;
    const text = await res.text();
    return { text, finalUrl: res.url || url };
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function wikiTitles(name: string): string[] {
  const titles = [name];
  // 「成都」→「成都市」：很多中文维基地级市条目的规范标题带「市」。
  if (name.length <= 6 && !/[市县区州盟旗]$/.test(name)) titles.push(`${name}市`);
  return titles;
}

function remaining(deadline: number): number {
  return deadline - Date.now();
}

/** 查询代表图片；永不抛异常，全部失败返回 image_url=null 的空结果。 */
export async function fetchPlacePhoto(name: string, province = ''): Promise<PlacePhoto> {
  const missing: PlacePhoto = { image_url: null, title: name, source: null, page_url: null };
  const deadline = Date.now() + PHOTO_BUDGET_MS;

  // 1) 中文维基百科 REST summary（图片质量最好、来源可追溯；ECS 上可能不可达，预算 3.2s）
  const wikiDeadline = Math.min(deadline, Date.now() + WIKI_BUDGET_MS);
  for (const title of wikiTitles(name)) {
    const budget = Math.min(2200, remaining(wikiDeadline));
    if (budget < 220) break;
    const res = await fetchText(
      `https://zh.wikipedia.org/api/rest_v1/page/summary/${encodeURIComponent(title)}?redirect=true`,
      budget,
      JSON_HEADERS,
    );
    if (!res) continue;
    try {
      const photo = parseWikipediaSummary(JSON.parse(res.text), title);
      if (photo) return photo;
    } catch {
      // 非 JSON（被劫持/验证页）：继续尝试下一个标题或下一个源
    }
  }

  // 2) 必应图片搜索（国内 ECS 一般可达）：抓取结果页首张原图
  const bingDeadline = Math.min(deadline, Date.now() + BING_BUDGET_MS);
  const keyword = [name, province, '风景'].filter((s) => s && s.trim().length > 0).join(' ');
  for (const host of ['cn.bing.com', 'www.bing.com']) {
    const budget = Math.min(4000, remaining(bingDeadline));
    if (budget < 300) break;
    const searchUrl = `https://${host}/images/search?q=${encodeURIComponent(keyword)}&form=HDRSC2&first=1`;
    const res = await fetchText(searchUrl, budget, HTML_HEADERS);
    if (!res) continue;
    const hit = parseBingImages(res.text)[0];
    if (hit) {
      return {
        image_url: hit.image_url,
        title: hit.title || `${province}${name}`.trim(),
        source: 'bing',
        page_url: hit.page_url || searchUrl,
      };
    }
  }

  // 3) 百度百科 og:image（最后的兜底；可能返回验证页而拿不到图）
  const baikeBudget = Math.min(BAIKE_BUDGET_MS, remaining(deadline));
  if (baikeBudget >= 300) {
    const res = await fetchText(
      `https://baike.baidu.com/item/${encodeURIComponent(name)}`,
      baikeBudget,
      HTML_HEADERS,
    );
    if (res) {
      const photo = parseBaikeImage(res.text, name);
      if (photo) return photo;
    }
  }

  return missing;
}

/* -------------------------------------------------------------------------- */
/* 路由                                                                        */
/* -------------------------------------------------------------------------- */

const searchQuerySchema = z.object({
  q: z.string().trim().min(1).max(48),
  limit: z.coerce.number().int().min(1).max(12).optional(),
});

const photoQuerySchema = z.object({
  name: z.string().trim().min(1).max(40),
  province: z.string().trim().max(20).optional(),
});

export async function registerPlaceRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/places/search', async (req) => {
    const parsed = searchQuerySchema.safeParse(req.query);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_query', '请输入 1-48 个字的地点关键词');
    }
    const q = parsed.data.q.replace(/\s+/g, ' ');
    const limit = parsed.data.limit ?? 8;
    const cacheKey = `${q.toLowerCase()}|${limit}`;
    const cached = cacheGet(searchCache, cacheKey);
    if (cached) {
      return { ok: true, query: q, source: 'open-meteo', cached: true, items: cached };
    }

    const res = await fetchText(buildPlaceSearchUrl(q, limit), 5000, JSON_HEADERS);
    if (!res) {
      req.log.warn({ q }, '[places] open-meteo geocoding unreachable');
      throw new HttpError(
        502,
        'place_search_failed',
        '地点搜索服务暂时不可用，请使用当前定位或手动输入城市',
      );
    }
    let payload: unknown = null;
    try {
      payload = JSON.parse(res.text);
    } catch {
      payload = null;
    }
    const items = parseOpenMeteoPlaces(payload).slice(0, limit);
    cacheSet(
      searchCache,
      cacheKey,
      items,
      items.length > 0 ? SEARCH_TTL_MS : 10 * 60 * 1000,
      MAX_SEARCH_CACHE,
    );
    return { ok: true, query: q, source: 'open-meteo', cached: false, items };
  });

  app.get('/api/place-photo', async (req) => {
    const parsed = photoQuerySchema.safeParse(req.query);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_query', '缺少地点名称 name');
    }
    const name = parsed.data.name;
    const province = parsed.data.province ?? '';
    const cacheKey = `${name.toLowerCase()}|${province.toLowerCase()}`;
    const cached = cacheGet(photoCache, cacheKey);
    if (cached) return { ...cached, cached: true };

    let pending = photoInflight.get(cacheKey);
    if (!pending) {
      pending = fetchPlacePhoto(name, province).catch(
        (): PlacePhoto => ({ image_url: null, title: name, source: null, page_url: null }),
      );
      photoInflight.set(cacheKey, pending);
      const settle = (photo: PlacePhoto): void => {
        photoInflight.delete(cacheKey);
        cacheSet(
          photoCache,
          cacheKey,
          photo,
          photo.image_url ? PHOTO_TTL_MS : PHOTO_MISS_TTL_MS,
          MAX_PHOTO_CACHE,
        );
      };
      pending.then(settle, () =>
        settle({ image_url: null, title: name, source: null, page_url: null }),
      );
    }
    const photo = await pending;
    if (!photo.image_url) {
      req.log.info({ name, province }, '[places] no representative photo found');
    }
    return { ...photo, cached: false };
  });
}
