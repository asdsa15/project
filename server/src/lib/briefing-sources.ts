/**
 * 每日简报外部数据源抓取器（v3 升级）：
 * - 主流热点：抖音热榜 + 今日头条热榜 + 微博热搜（替代不精准的百度热搜）
 * - 科技/AI：IT之家 + 36氪 + 少数派（可按 includeAiDeals 开关）
 * - 地方天气与油价：支持手动输入的省/市/区县；小众区县天气失败时自动回退到上级城市/省份
 */
import { env } from '../config.js';
import { fetchCustomUrlItems } from './web-search.js';
import {
  annotateTitleCandidates,
  fetchAiNewsSources,
  mergeAiNews,
  type AiNewsItem,
  type AiNewsSourceMeta,
} from './ai-sources.js';
import { resolveOilRegion, describeRegionInput, OilRegionUnresolvedError } from './region.js';
import { fetchOilPriceWithFallback } from './oil-price.js';
import { getOilPriceCached } from './oil-price-cache.js';
import { toChineseWeatherDesc } from './weather-zh.js';

export type RawArticle = {
  title: string;
  link?: string;
  source: string;
  pubDate?: string;
  /** §10.2 S2：AI 资讯/额度核验字段（旧标题筛选候选固定 unverified / claimable=false；独立源核验通过才可能 verified） */
  claim_status?: 'verified' | 'unverified' | 'expired' | 'unknown';
  claimable?: boolean;
  source_url?: string | null;
  published_at?: string;
  region?: string | null;
  expires_at?: string | null;
  verification_reason?: string;
  category?: string;
};

export type RawWeather = {
  city: string;
  tempC?: string;
  feelsLikeC?: string;
  desc?: string;
  humidity?: string;
  windKmph?: string;
  rainChance?: string;
  /** 数据来源：Open-Meteo 为首选；降级到 wttr.in 时标 degraded=true */
  source?: 'open-meteo' | 'wttr.in';
  /** true = 首选源失败后的降级结果 */
  degraded?: boolean;
  /** 预报/数据生成时刻（ISO 8601） */
  fetched_at?: string;
  /** 数据有效时刻/日期（Open-Meteo daily.time[0] 或 current.time） */
  valid_at?: string | null;
  /** IANA 时区（Open-Meteo timezone=auto） */
  timezone?: string | null;
  /** 地理编码返回的坐标（用于和确认坐标/行政中心核对） */
  lat?: number | null;
  lon?: number | null;
  /** 实际解析到的地点名（geocoding name / admin1） */
  resolved_name?: string | null;
  admin1?: string | null;
  /** 地点来源：district=区县；city=市级；province=省级；query=仅查询词 */
  location_source?: 'district' | 'city' | 'province' | 'query';
  /** true = 请求了区县但只解析到市级/省级（界面与文案必须明示） */
  district_fallback?: boolean;
  /** forecast=数值预报（Open-Meteo current 也是模式当前场，不是观测）；observation=实况报告（wttr.in current_condition） */
  data_kind?: 'forecast' | 'observation';
  current_kind?: 'model_current' | 'observation';
  /** 体感温度与气温分列展示（apparent_temperature） */
  feels_like_kind?: 'apparent_temperature';
  degradation_reason?: string;
  /** ===== v1.9 数值化补充字段（可选；旧 mock/旧缓存可能没有） ===== */
  /** 当日最高气温（℃） */
  highC?: number | null;
  /** 当日最低气温（℃） */
  lowC?: number | null;
  /** 降水概率（0-100 数值；旧字段 rainChance 为带 % 的字符串） */
  precipChance?: number | null;
  /** 空气质量指数（Open-Meteo us_aqi；不可得时为 null） */
  airQuality?: number | null;
};

export type RawOilPrice = {
  /** 解析后实际抓取的省份页（如「四川」）；未识别到省份页时为「全国」 */
  province: string;
  /** 清洗后的页面纯文本，保留原始数字供结构化解析（briefing.ts parseOilPrice） */
  rawText: string;
  /** 来源页面 URL */
  source: string;
  pageUrl?: string;
  /** true = 抓到的是全国汇总页（或未识别省份的回退页），不能把其中任一地区的价格当作本地油价 */
  isNational?: boolean;
  /** 非空 = 该地区未能定位/抓取（地区未识别等），parseOilPrice 应直接给「未获取到该地区油价」而不是去解析页面数字 */
  error?: string;
  /** ===== v1.6 多源/兜底元信息（可选，旧 mock/旧调用方不传时 parseOilPrice 按旧字段兜底） ===== */
  /** 实际提供数据的源：qiyoujiage / youjiacha / xiaoxiongyouhao / static */
  source_name?: string;
  /** 来源中文名（奇游油价网 / 油价查 / 小熊油耗 / 内置兜底参考价（非实时）） */
  source_label?: string;
  /** live = 实时源成功；static = 全部实时源失败后的内置静态兜底 */
  source_kind?: 'live' | 'static';
  /** 数据在来源处的时间（ISO 8601；静态兜底为内置参考日期） */
  updated_at?: string;
  /** 本次抓取完成时间（ISO 8601） */
  fetched_at?: string;
  /** 仅静态兜底为 true；前端必须标注「非实时」 */
  stale?: boolean;
  /** 是否走了静态兜底 */
  fallback?: boolean;
  /** 来源页面提示的下次调价生效日 YYYY-MM-DD（非官方公告） */
  next_adjust_hint?: string | null;
  /** 来源页面提示原文（如「12月24日24时」） */
  next_adjust_cue?: string | null;
};

export type FetchedSources = {
  weather: RawWeather | null;
  oil: RawOilPrice | null;
  news: RawArticle[];
  aiDeals: RawArticle[];
  errors: Record<string, string>;
  /** §10.2 S2 追加元数据：独立 AI 资讯源抓取状态（可选，旧调用方忽略） */
  aiNewsSources?: AiNewsSourceMeta[];
};

const USER_AGENT =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

async function fetchText(url: string, timeoutMs = 10_000, extraHeaders: Record<string, string> = {}): Promise<string> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: {
        'User-Agent': USER_AGENT,
        Accept: 'application/json, application/rss+xml, application/xml, text/xml, text/html, */*',
        ...extraHeaders,
      },
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return await res.text();
  } finally {
    clearTimeout(timer);
  }
}

export type RawHtmlResponse = {
  bytes: Uint8Array;
  contentType: string;
};

/** 抓原始字节（仅供需要按页面 charset 解码的页面，如油价页；RSS/JSON 仍走 fetchText） */
async function fetchHtmlBytes(url: string, timeoutMs = 10_000, extraHeaders: Record<string, string> = {}): Promise<RawHtmlResponse> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: {
        'User-Agent': USER_AGENT,
        Accept: 'text/html,application/xhtml+xml,*/*;q=0.8',
        ...extraHeaders,
      },
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const buf = await res.arrayBuffer();
    return { bytes: new Uint8Array(buf), contentType: res.headers.get('content-type') ?? '' };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * 按 HTTP Content-Type / `<meta charset>` 声明解码 HTML 字节。
 * - gb2312 / gbk / gb18030 → 统一用 Node 内置 ICU 的 gbk 解码（Node 22 支持，需 full-icu；本机实测可用）；
 * - 声明与实际不符（如声明 utf-8 实际 GBK，或声明 gbk 实际 UTF-8）：按「声明 → utf-8 → gbk」顺序严格解码，取首个合法结果；
 * - 都非法时退回非严格解码，取替换符最少的编码。
 */
export function decodeHtmlBuffer(bytes: Uint8Array, contentType = ''): string {
  const tryDecode = (enc: string, fatal: boolean): string | null => {
    try {
      return new TextDecoder(enc, { fatal }).decode(bytes);
    } catch {
      return null;
    }
  };
  const normalizeCharset = (cs: string | undefined): string => {
    const c = (cs ?? '').trim().toLowerCase().replace(/^["']|["']$/g, '');
    if (!c) return '';
    if (['gb2312', 'gbk', 'gb18030', 'x-gbk', 'gb_2312-80', 'cp936', 'ms936'].includes(c)) return 'gbk';
    if (c === 'utf8' || c === 'utf-8') return 'utf-8';
    return c;
  };
  const head = new TextDecoder('latin1').decode(bytes.subarray(0, 4096));
  const headerCs = /charset\s*=\s*["']?([\w-]+)/i.exec(contentType)?.[1];
  const metaCs = /<meta[^>]*?charset\s*=\s*["']?\s*([\w-]+)/i.exec(head)?.[1];
  const declared = normalizeCharset(headerCs ?? metaCs);

  const candidates: string[] = [];
  if (declared) candidates.push(declared);
  if (!candidates.includes('utf-8')) candidates.push('utf-8');
  if (!candidates.includes('gbk')) candidates.push('gbk');

  for (const enc of candidates) {
    const strict = tryDecode(enc, true);
    if (strict !== null && !strict.includes('\uFFFD')) return strict;
  }
  let best = '';
  let bestBad = Number.POSITIVE_INFINITY;
  for (const enc of candidates) {
    const loose = tryDecode(enc, false);
    if (loose === null) continue;
    const bad = (loose.match(/\uFFFD/g) ?? []).length;
    if (bad < bestBad) {
      best = loose;
      bestBad = bad;
    }
  }
  return best || tryDecode('utf-8', false) || '';
}

export type OilFetchDeps = {
  /** 测试注入：直接返回已解码的 HTML 字符串 */
  fetchText?: (url: string, timeoutMs?: number) => Promise<string>;
  /** 测试注入：返回原始 HTML 字节 + content-type（用于验证 GBK 解码链路） */
  fetchBuffer?: (url: string, timeoutMs?: number) => Promise<RawHtmlResponse>;
  /** 区县名（仅用于省份兜底定位，如 city 缺失时 district=简阳） */
  district?: string;
};

/** 天气抓取超时：Open-Meteo 单请求 5s，避免拖慢简报 */
export const OPEN_METEO_TIMEOUT_MS = 5_000;
export const WttrTimeoutMs = 5_000;
/** 空气质量请求短超时：失败只置 airQuality=null，不拖慢/不影响天气成功 */
export const AIR_QUALITY_TIMEOUT_MS = 3_000;

/** 默认空气质量抓取：Open-Meteo air-quality API（us_aqi）；任何失败/超时返回 null，绝不抛出 */
async function fetchAirQualityDefault(lat: number, lon: number, timeoutMs = AIR_QUALITY_TIMEOUT_MS): Promise<number | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const url =
      `https://air-quality-api.open-meteo.com/v1/air-quality?latitude=${lat}&longitude=${lon}` +
      '&current=pm2_5,us_aqi&timezone=auto';
    const res = await fetch(url, {
      headers: { 'User-Agent': USER_AGENT, Accept: 'application/json' },
      signal: controller.signal,
    });
    if (!res.ok) return null;
    const data = (await res.json()) as { current?: { us_aqi?: number | null; pm2_5?: number | null } };
    const aqi = data.current?.us_aqi;
    return typeof aqi === 'number' && Number.isFinite(aqi) ? Math.round(aqi) : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

function stripCdataAndTags(s: string): string {
  return s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, '$1')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/\s+/g, ' ')
    .trim();
}

function parseRssItems(xml: string, sourceName: string, limit = 8): RawArticle[] {
  const items: RawArticle[] = [];
  const itemMatches = xml.matchAll(/<(?:item|entry)\b[^>]*>([\s\S]*?)<\/(?:item|entry)>/gi);
  for (const m of itemMatches) {
    if (items.length >= limit) break;
    const block = m[1] ?? '';
    const titleM = block.match(/<title\b[^>]*>([\s\S]*?)<\/title>/i);
    if (!titleM) continue;
    const title = stripCdataAndTags(titleM[1] ?? '');
    if (!title) continue;

    const linkHrefM = block.match(/<link\b[^>]*href=["']([^"']+)["']/i);
    const linkTagM = block.match(/<link\b[^>]*>([\s\S]*?)<\/link>/i);
    const link = linkHrefM?.[1]?.trim() || (linkTagM ? stripCdataAndTags(linkTagM[1] ?? '') : undefined);

    const dateM = block.match(/<(?:pubDate|updated|published)\b[^>]*>([\s\S]*?)<\/(?:pubDate|updated|published)>/i);
    const pubDate = dateM ? stripCdataAndTags(dateM[1] ?? '') : undefined;

    items.push({ title, link, source: sourceName, pubDate });
  }
  return items;
}

type WttrJson = {
    current_condition?: Array<{
      temp_C?: string;
      FeelsLikeC?: string;
      humidity?: string;
      windspeedKmph?: string;
      lang_zh?: Array<{ value?: string }>;
      weatherDesc?: Array<{ value?: string }>;
    }>;
    weather?: Array<{
      maxtempC?: string;
      mintempC?: string;
      hourly?: Array<{ chanceofrain?: string }>;
    }>;
  };

function numOrUndefined(raw: unknown): number | undefined {
  const n = typeof raw === 'number' ? raw : Number(raw);
  return raw !== undefined && raw !== null && raw !== '' && Number.isFinite(n) ? n : undefined;
}

/** 纯映射：wttr.in j1 JSON → RawWeather（实况型，降级源） */
export function mapWttrWeather(
  query: string,
  data: WttrJson,
  meta: { fetchedAt: string; degradationReason?: string; districtFallback?: boolean } = { fetchedAt: new Date().toISOString() },
): RawWeather {
  const cur = data.current_condition?.[0];
  if (!cur) throw new Error('天气接口返回结构为空');

  const hourlyRain = data.weather?.[0]?.hourly?.map((h) => Number(h.chanceofrain ?? 0)) ?? [];
  const maxRain = hourlyRain.length > 0 ? Math.max(...hourlyRain) : undefined;
  const today = data.weather?.[0];
  const high = numOrUndefined(today?.maxtempC);
  const low = numOrUndefined(today?.mintempC);
  // v1.9：wttr 无 lang_zh 时会回退英文 weatherDesc，这里统一转中文（已是纯中文则原样保留）
  const rawDesc = cur.lang_zh?.[0]?.value ?? cur.weatherDesc?.[0]?.value ?? '未知';

  return {
    city: query,
    tempC: cur.temp_C,
    feelsLikeC: cur.FeelsLikeC,
    desc: toChineseWeatherDesc(rawDesc),
    humidity: cur.humidity,
    windKmph: cur.windspeedKmph,
    rainChance: maxRain !== undefined ? `${maxRain}%` : undefined,
    highC: high ?? null,
    lowC: low ?? null,
    precipChance: maxRain !== undefined && Number.isFinite(maxRain) ? Math.round(maxRain) : null,
    airQuality: null,
    source: 'wttr.in',
    degraded: true,
    fetched_at: meta.fetchedAt,
    valid_at: null,
    timezone: null,
    lat: null,
    lon: null,
    location_source: 'query',
    district_fallback: meta.districtFallback === true,
    data_kind: 'observation',
    current_kind: 'observation',
    ...(meta.degradationReason ? { degradation_reason: meta.degradationReason } : {}),
  };
}

async function fetchWttrSingle(
  query: string,
  meta: { fetchedAt: string; degradationReason?: string; districtFallback?: boolean },
  doFetch: (url: string, timeoutMs?: number, extraHeaders?: Record<string, string>) => Promise<string> = fetchText,
): Promise<RawWeather> {
  const url = `https://wttr.in/${encodeURIComponent(query)}?format=j1&lang=zh-cn`;
  const text = await doFetch(url, WttrTimeoutMs);
  return mapWttrWeather(query, JSON.parse(text) as WttrJson, meta);
}

/* ---------------- Open-Meteo（首选天气源） ---------------- */

type OpenMeteoGeo = {
  name?: string;
  latitude?: number;
  longitude?: number;
  country_code?: string;
  country?: string;
  admin1?: string;
  timezone?: string;
};
type OpenMeteoGeoResponse = { results?: OpenMeteoGeo[] };
type OpenMeteoForecastResponse = {
  timezone?: string;
  current?: {
    time?: string;
    temperature_2m?: number;
    apparent_temperature?: number;
    relative_humidity_2m?: number;
    precipitation_probability?: number | null;
    weather_code?: number;
    wind_speed_10m?: number;
  };
  daily?: {
    time?: string[];
    weather_code?: number[];
    temperature_2m_max?: number[];
    temperature_2m_min?: number[];
    precipitation_probability_max?: Array<number | null>;
    precipitation_sum?: Array<number | null>;
  };
};

const WMO_WEATHER_DESC: Record<number, string> = {
  0: '晴', 1: '大致晴朗', 2: '多云', 3: '阴',
  45: '雾', 48: '雾凇',
  51: '小毛毛雨', 53: '毛毛雨', 55: '大毛毛雨',
  56: '冻毛毛雨', 57: '强冻毛毛雨',
  61: '小雨', 63: '中雨', 65: '大雨',
  66: '冻雨', 67: '强冻雨',
  71: '小雪', 73: '中雪', 75: '大雪', 77: '雪粒',
  80: '阵雨', 81: '中阵雨', 82: '强阵雨',
  85: '阵雪', 86: '强阵雪',
  95: '雷阵雨', 96: '雷阵雨伴冰雹', 99: '强雷阵雨伴冰雹',
};

export function describeWmoCode(code: number | undefined | null): string {
  if (code === undefined || code === null) return '未知';
  return WMO_WEATHER_DESC[code] ?? `天气代码${code}`;
}

/** 纯映射：Open-Meteo geocoding + forecast JSON → RawWeather（预报型） */
export function mapOpenMeteoWeather(
  geo: OpenMeteoGeo,
  forecast: OpenMeteoForecastResponse,
  meta: {
    fetchedAt: string;
    requested: string;
    geocodeQuery: string;
    locationSource: 'city' | 'province';
    districtFallback?: boolean;
    /** v1.9：空气质量指数（us_aqi）；不可得时 null */
    airQuality?: number | null;
  },
): RawWeather {
  const cur = forecast.current;
  if (!cur || typeof cur.temperature_2m !== 'number') {
    throw new Error('Open-Meteo 返回缺少 current.temperature_2m');
  }
  if (typeof geo.latitude !== 'number' || typeof geo.longitude !== 'number') {
    throw new Error('Open-Meteo 地理编码缺少经纬度');
  }
  const code = forecast.daily?.weather_code?.[0] ?? cur.weather_code;
  const rain = cur.precipitation_probability ?? forecast.daily?.precipitation_probability_max?.[0] ?? undefined;
  const highC = numOrUndefined(forecast.daily?.temperature_2m_max?.[0]);
  const lowC = numOrUndefined(forecast.daily?.temperature_2m_min?.[0]);
  const precipChance = numOrUndefined(rain);
  const resolvedName = geo.name ?? meta.geocodeQuery;
  const admin1 = geo.admin1 ?? null;
  const shownName = meta.districtFallback
    ? `${meta.requested}（区县未定位，按${meta.locationSource === 'province' ? '省级' : '市级'}参考：${[resolvedName, admin1].filter(Boolean).join(' ')}）`
    : resolvedName;
  const windMs = cur.wind_speed_10m;
  return {
    city: shownName,
    tempC: String(cur.temperature_2m),
    feelsLikeC: typeof cur.apparent_temperature === 'number' ? String(cur.apparent_temperature) : undefined,
    desc: describeWmoCode(code),
    humidity: typeof cur.relative_humidity_2m === 'number' ? String(cur.relative_humidity_2m) : undefined,
    windKmph: typeof windMs === 'number' ? String(Math.round(windMs * 3.6)) : undefined,
    rainChance: typeof rain === 'number' ? `${Math.round(rain)}%` : undefined,
    highC: highC ?? null,
    lowC: lowC ?? null,
    precipChance: precipChance !== undefined ? Math.round(precipChance) : null,
    airQuality: typeof meta.airQuality === 'number' && Number.isFinite(meta.airQuality) ? Math.round(meta.airQuality) : null,
    source: 'open-meteo',
    degraded: false,
    fetched_at: meta.fetchedAt,
    valid_at: forecast.daily?.time?.[0] ?? cur.time ?? null,
    timezone: forecast.timezone ?? geo.timezone ?? null,
    lat: geo.latitude,
    lon: geo.longitude,
    resolved_name: resolvedName,
    admin1,
    location_source: meta.locationSource,
    district_fallback: meta.districtFallback === true,
    data_kind: 'forecast',
    current_kind: 'model_current',
    feels_like_kind: 'apparent_temperature',
  };
}

export type WeatherDeps = {
  fetchText?: (url: string, timeoutMs?: number, extraHeaders?: Record<string, string>) => Promise<string>;
  now?: () => Date;
  openMeteoTimeoutMs?: number;
  wttrTimeoutMs?: number;
  /** 测试注入：空气质量查询（返回 AQI 或 null；失败返回 null 即可）；注入 fetchText 时默认不触网查询空气质量 */
  fetchAirQuality?: (lat: number, lon: number, timeoutMs?: number) => Promise<number | null>;
  airQualityTimeoutMs?: number;
};

async function fetchOpenMeteoWeather(
  loc: { city: string; province?: string; district?: string; fallbackCity?: string },
  deps: WeatherDeps = {},
): Promise<RawWeather> {
  const doFetch = deps.fetchText ?? fetchText;
  const now = deps.now ?? (() => new Date());
  const timeout = deps.openMeteoTimeoutMs ?? OPEN_METEO_TIMEOUT_MS;
  const city = (loc.city ?? '').trim() || env.WEATHER_CITY;
  const province = (loc.province ?? '').trim();
  const district = (loc.district ?? '').trim();
  // 以省市名/城市名为输入；有区县时地理编码用市级（回退须明示）
  const geocodeQuery = city || province;
  if (!geocodeQuery) throw new Error('缺少城市/省份，无法调用 Open-Meteo');
  const locationSource: 'city' | 'province' = city ? 'city' : 'province';
  const geoUrl = `https://geocoding-api.open-meteo.com/v1/search?name=${encodeURIComponent(geocodeQuery)}&count=1&language=zh&format=json`;
  const geoData = JSON.parse(await doFetch(geoUrl, timeout)) as OpenMeteoGeoResponse;
  const geo = geoData.results?.[0];
  if (!geo || typeof geo.latitude !== 'number' || typeof geo.longitude !== 'number') {
    throw new Error(`Open-Meteo 地理编码无结果：${geocodeQuery}`);
  }
  const forecastUrl =
    `https://api.open-meteo.com/v1/forecast?latitude=${geo.latitude}&longitude=${geo.longitude}` +
    '&current=temperature_2m,apparent_temperature,relative_humidity_2m,precipitation_probability,weather_code,wind_speed_10m' +
    '&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,precipitation_sum' +
    '&timezone=auto&forecast_days=1';
  // 空气质量与天气预报并行请求：短超时、失败只置 null，不影响天气成功。
  // 注：注入 fetchText 的离线/测试路径默认不发起空气质量请求（除非显式注入 fetchAirQuality），避免触网。
  const airTimeout = deps.airQualityTimeoutMs ?? AIR_QUALITY_TIMEOUT_MS;
  const airPromise: Promise<number | null> = deps.fetchAirQuality
    ? Promise.resolve()
        .then(() => deps.fetchAirQuality!(geo.latitude as number, geo.longitude as number, airTimeout))
        .catch(() => null)
    : deps.fetchText
      ? Promise.resolve(null)
      : fetchAirQualityDefault(geo.latitude, geo.longitude, airTimeout);
  const [forecastText, airQuality] = await Promise.all([doFetch(forecastUrl, timeout), airPromise]);
  const forecastData = JSON.parse(forecastText) as OpenMeteoForecastResponse;
  return mapOpenMeteoWeather(geo, forecastData, {
    fetchedAt: now().toISOString(),
    requested: district ? (province && city && !city.includes(province) ? `${province}${city}${district}` : `${city}${district}`) : geocodeQuery,
    geocodeQuery,
    locationSource,
    districtFallback: Boolean(district),
    airQuality,
  });
}

export type FetchWeatherOptions = WeatherDeps & { province?: string; district?: string };

/**
 * 首选 Open-Meteo（geocoding + forecast，5s 超时）；失败降级 wttr.in 并标 source/degraded=true；
 * 全部失败抛出包含两源失败原因的明确错误。区县回退到市级时在 city 与 district_fallback 中明示。
 */
export async function fetchWeather(
  city = env.WEATHER_CITY,
  fallbackCity?: string,
  opts: FetchWeatherOptions = {},
): Promise<RawWeather> {
  const deps: WeatherDeps = {
    fetchText: opts.fetchText,
    now: opts.now,
    openMeteoTimeoutMs: opts.openMeteoTimeoutMs,
    wttrTimeoutMs: opts.wttrTimeoutMs,
    fetchAirQuality: opts.fetchAirQuality,
    airQualityTimeoutMs: opts.airQualityTimeoutMs,
  };
  const now = deps.now ?? (() => new Date());
  const district = opts.district?.trim();
  const requested = [opts.province?.trim(), city?.trim(), district].filter(Boolean).join(' ') || city;
  let primaryErr: unknown;
  try {
    return await fetchOpenMeteoWeather({ city, province: opts.province, district, fallbackCity }, deps);
  } catch (err) {
    primaryErr = err;
  }

  // 降级 wttr.in：区县查询失败（或首选已失败）时回退到市级/备用城市
  const degradedReason = `Open-Meteo 失败：${primaryErr instanceof Error ? primaryErr.message : String(primaryErr)}`;
  const attempts: Array<{ query: string; shown: string; districtFallback: boolean }> = [];
  const districtQuery = district ? `${city} ${district}` : city;
  attempts.push({ query: districtQuery, shown: district ? `${district}（区县未定位，按市级参考：${city}）` : city, districtFallback: Boolean(district) });
  if (fallbackCity && fallbackCity !== city) {
    attempts.push({ query: fallbackCity, shown: `${city}（参考${fallbackCity}）`, districtFallback: Boolean(district) });
  } else if (district && city) {
    attempts.push({ query: city, shown: `${district}（区县未定位，按市级参考：${city}）`, districtFallback: true });
  }
  let lastErr: unknown;
  for (const a of attempts) {
    try {
      const w = await fetchWttrSingle(
        a.query,
        {
          fetchedAt: now().toISOString(),
          degradationReason: degradedReason,
          districtFallback: a.districtFallback,
        },
        deps.fetchText ?? fetchText,
      );
      return { ...w, city: a.shown, location_source: a.districtFallback ? 'city' : 'query' };
    } catch (err) {
      lastErr = err;
    }
  }
  const wttrReason = lastErr instanceof Error ? lastErr.message : String(lastErr);
  throw new Error(`天气获取失败（${requested}）：Open-Meteo ${primaryErr instanceof Error ? primaryErr.message : String(primaryErr)}；wttr.in ${wttrReason}`);
}

/**
 * 抓取指定地区的油价（v1.6：多源 + 静态兜底）。
 * - 入参可以是省（四川/四川省）、市（成都/Chengdu）、县级市/区县（简阳/绵阳/乐山），
 *   统一经 resolveOilRegion 解析到省份页；
 * - 解析不到（未知地名、同名跨省、港澳台）直接抛出 OilRegionUnresolvedError，
 *   绝不回退到全国首页拿北京价冒充本地价，也绝不静态兜底冒充该地区；
 * - 实时源按序降级：奇游油价网（原有来源，fetchBuffer 优先以兼容既有 GBK 测试）→ 油价查 →
 *   小熊油耗；任一成功即返回，source_name/source_label/source_kind/updated_at/fetched_at/stale 随结果返回；
 * - 全部实时源失败：返回内置静态兜底参考价（source='static'，stale=true，source_kind='static'），
 *   并保留 attempts 供排查/前端标注，绝不伪装实时；
 * - 页面字节按 charset 解码（GBK/UTF-8 都实测支持）。
 */
export async function fetchOilPrice(provinceOrCity = '北京', city?: string, deps: OilFetchDeps = {}): Promise<RawOilPrice> {
  const district = deps.district?.trim() || undefined;
  const region = resolveOilRegion({ province: provinceOrCity, city, district });
  if (!region) {
    throw new OilRegionUnresolvedError(describeRegionInput({ province: provinceOrCity, city, district }));
  }
  return fetchOilPriceWithFallback(region, deps);
}

async function decodeHtmlBufferFrom(
  fetcher: (url: string, timeoutMs?: number) => Promise<RawHtmlResponse>,
  url: string,
): Promise<string> {
  const { bytes, contentType } = await fetcher(url, 10_000);
  return decodeHtmlBuffer(bytes, contentType);
}

/** 抖音实时热点榜 */
async function fetchDouyinHot(): Promise<RawArticle[]> {
  const text = await fetchText('https://www.iesdouyin.com/web/api/v2/hotsearch/billboard/word/', 10_000, {
    Referer: 'https://www.douyin.com/',
  });
  const data = JSON.parse(text) as {
    word_list?: Array<{ word?: string; hot_value?: number }>;
  };
  return (data.word_list ?? [])
    .filter((i) => i.word)
    .slice(0, 15)
    .map((i) => ({
      title: i.word!,
      link: `https://www.douyin.com/search/${encodeURIComponent(i.word!)}`,
      source: '抖音热榜',
    }));
}

/** 今日头条热榜 */
async function fetchToutiaoHot(): Promise<RawArticle[]> {
  const text = await fetchText('https://www.toutiao.com/hot-event/hot-board/?origin=toutiao_pc', 10_000);
  const data = JSON.parse(text) as {
    data?: Array<{ Title?: string; Url?: string }>;
  };
  return (data.data ?? [])
    .filter((i) => i.Title)
    .slice(0, 14)
    .map((i) => ({
      title: i.Title!,
      link: i.Url,
      source: '头条热榜',
    }));
}

/** 微博实时热搜 */
async function fetchWeiboHot(): Promise<RawArticle[]> {
  const text = await fetchText('https://weibo.com/ajax/side/hotSearch', 10_000, {
    Referer: 'https://weibo.com/',
  });
  const data = JSON.parse(text) as {
    data?: {
      realtime?: Array<{ note?: string; word?: string; label_name?: string }>;
    };
  };
  return (data.data?.realtime ?? [])
    .filter((i) => (i.note || i.word) && i.label_name !== '商')
    .slice(0, 12)
    .map((i) => {
      const w = (i.note || i.word)!;
      return {
        title: w,
        link: `https://s.weibo.com/weibo?q=${encodeURIComponent(w)}`,
        source: '微博热搜',
      };
    });
}

/** B站热门榜 */
async function fetchBilibiliHot(): Promise<RawArticle[]> {
  const text = await fetchText('https://api.bilibili.com/x/web-interface/popular?ps=12&pn=1', 10_000, {
    Referer: 'https://www.bilibili.com/',
  });
  const data = JSON.parse(text) as {
    data?: { list?: Array<{ title?: string; short_link_v2?: string; bvid?: string }> };
  };
  return (data.data?.list ?? [])
    .filter((i) => i.title)
    .slice(0, 10)
    .map((i) => ({
      title: i.title!,
      link: i.short_link_v2 || (i.bvid ? `https://www.bilibili.com/video/${i.bvid}` : undefined),
      source: 'B站热门',
    }));
}

const TECH_FEEDS: ReadonlyArray<{ name: string; url: string }> = [
  { name: 'IT之家·数码', url: 'https://www.ithome.com/rss/' },
  { name: '36氪·商业', url: 'https://36kr.com/feed' },
  { name: '少数派·效率', url: 'https://sspai.com/feed' },
  { name: '虎嗅·商业', url: 'https://www.huxiu.com/rss/0.xml' },
  { name: '爱范儿·生活', url: 'https://www.ifanr.com/feed' },
  { name: '机核·游戏文化', url: 'https://www.gcores.com/rss' },
  { name: '中科院·科学', url: 'https://www.cas.cn/syky/rss.xml' },
];

export async function fetchAllSources(opts: {
  city?: string;
  province?: string;
  district?: string;
  includeAiDeals?: boolean;
  customUrls?: string[];
} = {}): Promise<FetchedSources> {
  const errors: Record<string, string> = {};
  const city = opts.city?.trim() || env.WEATHER_CITY;
  const provinceInput = opts.province?.trim() || '';
  const province = provinceInput || city; // 天气展示标签沿用「省市兜底」口径
  const district = opts.district?.trim() || undefined;
  const includeAi = opts.includeAiDeals ?? true;
  const customUrls = (opts.customUrls ?? []).map((u) => u.trim()).filter(Boolean).slice(0, 6);

  const [weatherRes, oilRes, douyinRes, toutiaoRes, weiboRes, biliRes, customResults, aiNewsRes, ...techResults] =
    await Promise.allSettled([
      fetchWeather(city, city, { province, district }),
      // v1.9：油价走共享缓存（与 GET /api/prices/oil 共用同一份上游抓取结果，30 分钟 TTL）
      getOilPriceCached({
        province: provinceInput || opts.city?.trim() || city,
        city: opts.city?.trim() || undefined,
        district,
      }),
      fetchDouyinHot(),
      fetchToutiaoHot(),
      fetchWeiboHot(),
      fetchBilibiliHot(),
      Promise.allSettled(customUrls.map((u) => fetchCustomUrlItems(u, 6))),
      // §10.2 S2：独立 AI 资讯/额度源（RSS，env 配置；未配置时立即返回空，失败隔离不阻塞简报）
      fetchAiNewsSources().catch(() => ({ items: [] as AiNewsItem[], sources: [] as AiNewsSourceMeta[], errors: {} })),
      ...TECH_FEEDS.map(async (f) => ({ name: f.name, items: parseRssItems(await fetchText(f.url, 9_000), f.name, 8) })),
    ]);

  let weather: RawWeather | null = null;
  if (weatherRes.status === 'fulfilled') {
    weather = weatherRes.value;
  } else {
    errors['weather'] = weatherRes.reason instanceof Error ? weatherRes.reason.message : String(weatherRes.reason);
  }

  let oil: RawOilPrice | null = null;
  if (oilRes.status === 'fulfilled') {
    const cached = oilRes.value;
    if (cached.ok && cached.oil) {
      oil = cached.oil;
    } else {
      const reason = cached.error ?? '油价获取失败';
      errors['oil'] = reason;
      // 地区未识别/缓存无数据：保留空壳并带 error，让 parseOilPrice 给「未获取到该地区油价」
      oil = { province: '', rawText: '', source: '', isNational: false, error: reason };
    }
  } else {
    const reason = oilRes.reason instanceof Error ? oilRes.reason.message : String(oilRes.reason);
    errors['oil'] = reason;
    if (oilRes.reason instanceof OilRegionUnresolvedError) {
      // 地区未识别：保留一个空壳并带 error，让 parseOilPrice 给「未获取到该地区油价」，绝不去全国页抓数字
      oil = { province: '', rawText: '', source: '', isNational: false, error: reason };
    }
  }

  const news: RawArticle[] = [];
  // 用户自定义源条目放最前，确保优先送给 AI 审查
  if (customResults.status === 'fulfilled') {
    for (const r of customResults.value) {
      if (r.status === 'fulfilled') news.push(...r.value);
    }
  }
  if (douyinRes.status === 'fulfilled') {
    news.push(...douyinRes.value);
  } else {
    errors['hot:抖音热榜'] = douyinRes.reason instanceof Error ? douyinRes.reason.message : String(douyinRes.reason);
  }

  if (toutiaoRes.status === 'fulfilled') {
    news.push(...toutiaoRes.value);
  } else {
    errors['hot:头条热榜'] = toutiaoRes.reason instanceof Error ? toutiaoRes.reason.message : String(toutiaoRes.reason);
  }

  if (weiboRes.status === 'fulfilled') {
    news.push(...weiboRes.value);
  } else {
    errors['hot:微博热搜'] = weiboRes.reason instanceof Error ? weiboRes.reason.message : String(weiboRes.reason);
  }

  if (biliRes.status === 'fulfilled') {
    news.push(...biliRes.value);
  } else {
    errors['hot:B站热门'] = biliRes.reason instanceof Error ? biliRes.reason.message : String(biliRes.reason);
  }

  const techItems: RawArticle[] = [];
  techResults.forEach((res, idx) => {
    const feedMeta = TECH_FEEDS[idx]!;
    if (res.status === 'fulfilled') {
      techItems.push(...res.value.items);
      news.push(...res.value.items.slice(0, 6));
    } else {
      errors[`feed:${feedMeta.name}`] = res.reason instanceof Error ? res.reason.message : String(res.reason);
    }
  });

  const aiRegex = /(AI|大模型|LLM|GPT|Claude|Gemini|DeepSeek|日日新|免费|额度|算力|Agent|开源模型|芯片|机器人)/i;
  // 仅保留真实匹配 AI 关键词的候选；不再用普通科技新闻硬凑条数
  const titleCandidates: RawArticle[] = includeAi ? techItems.filter((item) => aiRegex.test(item.title)) : [];
  let aiNewsItems: AiNewsItem[] = [];
  let aiNewsSources: AiNewsSourceMeta[] = [];
  if (aiNewsRes.status === 'fulfilled') {
    aiNewsItems = includeAi ? aiNewsRes.value.items : [];
    aiNewsSources = aiNewsRes.value.sources;
    for (const [name, msg] of Object.entries(aiNewsRes.value.errors)) errors[`aiNews:${name}`] = msg;
  } else {
    errors['aiNews'] = aiNewsRes.reason instanceof Error ? aiNewsRes.reason.message : String(aiNewsRes.reason);
  }
  // 独立源条目（已核验字段）放前；旧标题筛选结果只作候选，annotateTitleCandidates 固定 claim_status='unverified'/claimable=false
  const mergedAi = includeAi ? mergeAiNews(aiNewsItems, titleCandidates) : [];
  const aiDeals: RawArticle[] = mergedAi.map((entry) => {
    if ('trust_source' in entry) {
      const it = entry as AiNewsItem;
      return {
        title: it.title,
        link: it.source_url ?? it.link ?? undefined,
        source: it.source,
        pubDate: it.published_at ?? undefined,
        published_at: it.published_at ?? undefined,
        source_url: it.source_url,
        region: it.region,
        expires_at: it.expires_at,
        claim_status: it.claim_status,
        claimable: it.claimable,
        verification_reason: it.verification_reason,
        category: it.category,
      };
    }
    const c = entry as ReturnType<typeof annotateTitleCandidates>[number];
    return {
      title: c.title,
      link: typeof c.link === 'string' ? c.link : undefined,
      source: c.source,
      pubDate: c.pubDate,
      source_url: c.source_url,
      published_at: c.published_at ?? undefined,
      region: c.region,
      expires_at: c.expires_at,
      claim_status: 'unverified',
      claimable: false,
      verification_reason: 'title_filter_candidate_only',
    };
  });

  return {
    weather,
    oil,
    news: news.slice(0, 70),
    aiDeals: aiDeals.slice(0, 14),
    errors,
    ...(aiNewsSources.length > 0 ? { aiNewsSources } : {}),
  };
}
