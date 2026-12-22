/**
 * 油价服务端共享缓存（v1.9）：
 * - GET /api/prices/oil 与每日简报油价共用同一份上游抓取/缓存结果（同一省份|城市 key 只打一次上游）；
 * - TTL 默认 30 分钟，可用 OIL_CACHE_TTL_MS 覆盖；支持 refresh（forceRefresh）绕过新鲜缓存；
 * - 上游全部实时源失败时，fetchOilPriceWithFallback 会返回内置静态兜底（source_kind='static', stale=true），
 *   该结果同样写入缓存（30 分钟内不再反复打上游/反复失败），并始终标记 stale=true；
 * - 刷新抛错时保留旧缓存，返回旧数据并标 stale=true（超过可接受陈旧上限后不再当作有效结果）；
 * - 地区无法识别时直接返回 ok:false（油价格为 null），绝不回退全国页或其它省份；
 * - 同一 key 的并发请求合并为一次上游调用（single-flight）。
 *
 * 依赖方向：region / oil-price（oil-price 仅 import type briefing-sources），无循环运行时依赖。
 */
import { resolveOilRegion, describeRegionInput, OilRegionUnresolvedError, type ResolvedOilRegion } from './region.js';
import { fetchOilPriceWithFallback, oilSourceMeta } from './oil-price.js';
import type { RawOilPrice } from './briefing-sources.js';

const envInt = (raw: string | undefined, fallback: number): number => {
  if (raw === undefined || raw.trim() === '') return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : fallback;
};

/** 油价缓存新鲜期：默认 30 分钟，可用 OIL_CACHE_TTL_MS 覆盖 */
export const DEFAULT_OIL_CACHE_TTL_MS = envInt(process.env.OIL_CACHE_TTL_MS, 30 * 60 * 1000);
/** 刷新失败时旧缓存最多可陈旧多久：默认 6 小时 */
export const DEFAULT_OIL_CACHE_MAX_STALE_MS = envInt(process.env.OIL_CACHE_MAX_STALE_MS, 6 * 60 * 60 * 1000);
export const DEFAULT_OIL_CACHE_MAX_ENTRIES = 64;

export type OilCacheQuery = {
  province?: string;
  city?: string;
  district?: string;
  /** true = 跳过新鲜缓存强制刷新（旧缓存仍作为刷新失败时的兜底） */
  refresh?: boolean;
};

export type OilFetcherContext = {
  /** 解析后的省份短名（如 四川） */
  province: string;
  /** 请求的城市名（可能为空 = 仅按省查询） */
  city: string;
  district?: string;
  region: ResolvedOilRegion;
};

export type OilFetcher = (ctx: OilFetcherContext) => Promise<RawOilPrice>;

export type OilCacheEntry = {
  key: string;
  oil: RawOilPrice;
  /** 写入缓存时刻（毫秒时间戳） */
  fetchedAtMs: number;
  /** 过期时刻（毫秒时间戳） */
  expiresAtMs: number;
  /** 解析后的省份短名 */
  province: string;
  /** 请求的城市名（可能为空） */
  city: string;
};

export type OilCacheResult = {
  ok: boolean;
  oil: RawOilPrice | null;
  /** 是否来自缓存（含陈旧缓存） */
  cached: boolean;
  /** true = 当前返回的是静态兜底（非实时）或刷新失败后的旧缓存 */
  stale: boolean;
  /** 解析后的省份短名（未识别时为请求值） */
  province: string;
  /** 请求的城市名（未传时为空串） */
  city: string;
  /** 数据在来源处的时间（ISO；静态兜底为参考日期）；无数据时 null */
  updated_at: string | null;
  /** 失败/降级原因（正常命中时省略） */
  error?: string;
};

export type OilPriceCacheOptions = {
  ttlMs?: number;
  maxStaleMs?: number;
  maxEntries?: number;
  now?: () => number;
  fetcher?: OilFetcher;
};

function normPart(v: string | undefined): string {
  const s = (v ?? '').trim().replace(/\s+/g, '').toLowerCase();
  return s.replace(/[|/\\?#&=%\u0000-\u001f]/g, '').slice(0, 40);
}

/** 统一缓存 key：`province|city`（去空白、拉丁字母小写、仅保留安全字符） */
export function buildOilCacheKey(province: string | undefined, city: string | undefined): string {
  return `${normPart(province)}|${normPart(city)}`;
}

function errMsg(err: unknown): string {
  if (err instanceof Error) return err.message || err.name || 'unknown error';
  return String(err);
}

export class OilPriceCache {
  private readonly entries = new Map<string, OilCacheEntry>();
  private readonly inflight = new Map<string, Promise<OilCacheResult>>();
  private readonly ttlMs: number;
  private readonly maxStaleMs: number;
  private readonly maxEntries: number;
  private readonly now: () => number;
  private readonly fetcher: OilFetcher;

  constructor(opts: OilPriceCacheOptions = {}) {
    this.ttlMs = opts.ttlMs ?? DEFAULT_OIL_CACHE_TTL_MS;
    this.maxStaleMs = opts.maxStaleMs ?? DEFAULT_OIL_CACHE_MAX_STALE_MS;
    this.maxEntries = opts.maxEntries ?? DEFAULT_OIL_CACHE_MAX_ENTRIES;
    this.now = opts.now ?? (() => Date.now());
    this.fetcher =
      opts.fetcher ??
      (async ({ region }) => fetchOilPriceWithFallback(region));
  }

  /** 仅供测试/诊断：返回某 key 的缓存副本。 */
  peek(key: string): OilCacheEntry | undefined {
    const e = this.entries.get(key);
    return e ? { ...e, oil: { ...e.oil } } : undefined;
  }

  get size(): number {
    return this.entries.size;
  }

  invalidate(key?: string): void {
    if (key === undefined) this.entries.clear();
    else this.entries.delete(key);
  }

  async get(query: OilCacheQuery = {}): Promise<OilCacheResult> {
    const rawProvince = query.province?.trim() || '';
    const rawCity = query.city?.trim() || '';
    const rawDistrict = query.district?.trim() || '';
    const region = resolveOilRegion({
      province: rawProvince || undefined,
      city: rawCity || undefined,
      district: rawDistrict || undefined,
    });
    if (!region) {
      const label = describeRegionInput({ province: rawProvince, city: rawCity, district: rawDistrict });
      const error = new OilRegionUnresolvedError(label).message;
      return {
        ok: false,
        oil: null,
        cached: false,
        stale: false,
        province: rawProvince,
        city: rawCity,
        updated_at: null,
        error,
      };
    }

    const key = buildOilCacheKey(region.province, rawCity);
    const nowMs = this.now();
    const existing = this.entries.get(key);
    if (!query.refresh && existing && nowMs < existing.expiresAtMs) {
      return this.resultFromEntry(existing, { cached: true, stale: false });
    }

    const running = this.inflight.get(key);
    if (running) return running;

    const task = this.refresh(key, region, rawCity, rawDistrict).finally(() => {
      if (this.inflight.get(key) === task) this.inflight.delete(key);
    });
    this.inflight.set(key, task);
    return task;
  }

  private resultFromEntry(
    entry: OilCacheEntry,
    extra: { cached: boolean; stale: boolean; error?: string },
  ): OilCacheResult {
    const meta = oilSourceMeta(entry.oil);
    // 静态兜底（非实时）无论是否命中缓存都必须 stale=true；刷新失败回退旧缓存同样 stale=true
    const stale = extra.stale || meta.stale || entry.oil.stale === true || meta.source_kind === 'static';
    return {
      ok: true,
      oil: { ...entry.oil },
      cached: extra.cached,
      stale,
      province: entry.province,
      city: entry.city,
      updated_at: meta.updated_at,
      ...(extra.error ? { error: extra.error } : {}),
    };
  }

  private async refresh(
    key: string,
    region: ResolvedOilRegion,
    city: string,
    district: string,
  ): Promise<OilCacheResult> {
    try {
      const oil = await this.fetcher({
        province: region.province,
        city,
        ...(district ? { district } : {}),
        region,
      });
      if (!oil || typeof oil !== 'object') throw new Error('油价上游返回空结果');
      const nowMs = this.now();
      const entry: OilCacheEntry = {
        key,
        oil,
        fetchedAtMs: nowMs,
        expiresAtMs: nowMs + this.ttlMs,
        province: region.province,
        city,
      };
      this.store(entry);
      return this.resultFromEntry(entry, { cached: false, stale: false });
    } catch (err) {
      const message = errMsg(err);
      const nowMs = this.now();
      const old = this.entries.get(key);
      if (old) {
        const age = nowMs - old.fetchedAtMs;
        if (age <= this.maxStaleMs) {
          return this.resultFromEntry(old, { cached: true, stale: true, error: message });
        }
        const meta = oilSourceMeta(old.oil);
        return {
          ok: false,
          oil: null,
          cached: false,
          stale: true,
          province: region.province,
          city,
          updated_at: meta.updated_at,
          error: `${message}（旧缓存已超过可接受陈旧上限，不再展示）`,
        };
      }
      return {
        ok: false,
        oil: null,
        cached: false,
        stale: false,
        province: region.province,
        city,
        updated_at: null,
        error: message,
      };
    }
  }

  private store(entry: OilCacheEntry): void {
    if (this.entries.has(entry.key)) this.entries.delete(entry.key);
    while (this.entries.size >= this.maxEntries) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey === undefined) break;
      this.entries.delete(oldestKey);
    }
    this.entries.set(entry.key, entry);
  }
}

let defaultCache: OilPriceCache | null = null;

/** 共享默认实例：/api/prices/oil 与每日简报共用 */
export function getDefaultOilPriceCache(): OilPriceCache {
  if (!defaultCache) defaultCache = new OilPriceCache();
  return defaultCache;
}

/** 供测试/检查脚本注入：替换或重置共享油价缓存实例。 */
export function setOilPriceCacheForTest(cache: OilPriceCache | null): void {
  defaultCache = cache;
}

/** 共享缓存取数（默认实例） */
export async function getOilPriceCached(query: OilCacheQuery = {}): Promise<OilCacheResult> {
  return getDefaultOilPriceCache().get(query);
}
