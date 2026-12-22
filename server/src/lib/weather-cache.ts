/**
 * 天气服务端缓存（v1.6）：
 * - 按城市 key 缓存 `RawWeather`（同城多端/多次打开只打一次上游）；
 * - TTL 内直接命中；TTL 过期后尝试刷新；
 * - 刷新失败时 **不覆盖旧缓存**，返回旧数据并标 `stale=true`（同时带旧数据抓取时间）；
 * - 旧缓存超过可接受陈旧上限（默认 6 小时）后不再当作有效天气返回（避免拿几天前的天气冒充当前）；
 * - 同一 key 的并发请求合并为一次上游调用（single-flight），避免缓存击穿。
 *
 * 不涉及任何 API Key；上游是 Open-Meteo（失败自动降级 wttr.in，由 fetchWeather 内部完成）。
 */
import type { RawWeather } from './briefing-sources.js';
import { toChineseWeatherDesc } from './weather-zh.js';

/** 天气描述统一归一化为中文（v1.9）：写入缓存前与读取/返回时都执行，旧缓存英文描述也会被纠正 */
function normalizeWeather(weather: RawWeather): RawWeather {
  return { ...weather, desc: toChineseWeatherDesc(weather.desc) };
}

const envInt = (raw: string | undefined, fallback: number): number => {
  if (raw === undefined || raw.trim() === '') return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n > 0 ? Math.floor(n) : fallback;
};

/** 缓存新鲜期（TTL）：默认 10 分钟，可用 WEATHER_CACHE_TTL_MS 覆盖。 */
export const DEFAULT_WEATHER_TTL_MS = envInt(process.env.WEATHER_CACHE_TTL_MS, 10 * 60 * 1000);
/** 旧缓存最多可陈旧多久：默认 6 小时，可用 WEATHER_CACHE_STALE_MS 覆盖。 */
export const DEFAULT_WEATHER_MAX_STALE_MS = envInt(process.env.WEATHER_CACHE_STALE_MS, 6 * 60 * 60 * 1000);
export const DEFAULT_WEATHER_CACHE_MAX_ENTRIES = 256;

export type WeatherQuery = {
  city: string;
  province?: string;
  district?: string;
};

export type WeatherFetcher = (city: string, opts: { province?: string; district?: string }) => Promise<RawWeather>;

export type WeatherCacheEntry = {
  key: string;
  weather: RawWeather;
  /** 抓取成功时刻（服务端毫秒时间戳） */
  fetchedAtMs: number;
  /** 过期时刻（服务端毫秒时间戳） */
  expiresAtMs: number;
  source: string | null;
};

export type WeatherCacheResult = {
  /** 是否有可用天气数据（新鲜或仍在可接受陈旧期内） */
  ok: boolean;
  key: string;
  weather: RawWeather | null;
  /** 是否来自缓存（含陈旧缓存） */
  cached: boolean;
  /** 是否陈旧：刷新失败后回退旧缓存时为 true */
  stale: boolean;
  /** 当前数据的抓取时间（ISO）；从未成功过为 null */
  fetched_at: string | null;
  /** 当前数据的过期时间（ISO）；从未成功过为 null */
  expires_at: string | null;
  /** 本次请求的检查时刻（ISO） */
  checked_at: string;
  /** 上游数据来源（open-meteo / wttr.in）；无数据时 null */
  source: string | null;
  /** 上游是否降级（wttr.in 兜底） */
  degraded: boolean;
  /** 本次刷新失败原因（成功刷新/命中新鲜缓存时为 null） */
  error: string | null;
};

export type WeatherCacheOptions = {
  ttlMs?: number;
  maxStaleMs?: number;
  maxEntries?: number;
  now?: () => number;
  fetcher?: WeatherFetcher;
};

/** 统一城市 key：`province/city/district`（去空白、拉丁字母小写；空段省略）。 */
export function buildWeatherCacheKey(q: WeatherQuery): string {
  const norm = (v: string | undefined): string => {
    const s = (v ?? '').trim().replace(/\s+/g, '').toLowerCase();
    // 仅保留安全字符，避免异常超长 key 污染缓存
    return s.replace(/[|/\\?#&=%\u0000-\u001f]/g, '').slice(0, 40);
  };
  const parts = [norm(q.province), norm(q.city), norm(q.district)].filter((s) => s.length > 0);
  return parts.join('/');
}

function iso(ms: number): string {
  return new Date(ms).toISOString();
}

function errMsg(err: unknown): string {
  if (err instanceof Error) return err.message || err.name || 'unknown error';
  return String(err);
}

/** 判断一份上游结果是否可用于写缓存（至少要有温度或天气描述，排除空壳）。 */
function isUsableWeather(w: RawWeather | null | undefined): w is RawWeather {
  if (!w || typeof w !== 'object') return false;
  const hasTemp = typeof w.tempC === 'string' && w.tempC.trim().length > 0;
  const hasDesc = typeof w.desc === 'string' && w.desc.trim().length > 0;
  return hasTemp || hasDesc;
}

export class WeatherCache {
  private readonly entries = new Map<string, WeatherCacheEntry>();
  private readonly inflight = new Map<string, Promise<WeatherCacheResult>>();
  private readonly ttlMs: number;
  private readonly maxStaleMs: number;
  private readonly maxEntries: number;
  private readonly now: () => number;
  private readonly fetcher: WeatherFetcher;

  constructor(opts: WeatherCacheOptions = {}) {
    this.ttlMs = opts.ttlMs ?? DEFAULT_WEATHER_TTL_MS;
    this.maxStaleMs = opts.maxStaleMs ?? DEFAULT_WEATHER_MAX_STALE_MS;
    this.maxEntries = opts.maxEntries ?? DEFAULT_WEATHER_CACHE_MAX_ENTRIES;
    this.now = opts.now ?? (() => Date.now());
    this.fetcher = opts.fetcher ?? (async () => {
      throw new Error('WeatherCache 未配置 fetcher');
    });
  }

  /** 仅供测试/诊断：返回某 key 的缓存副本。 */
  peek(key: string): WeatherCacheEntry | undefined {
    const e = this.entries.get(key);
    return e ? { ...e, weather: { ...e.weather } } : undefined;
  }

  get size(): number {
    return this.entries.size;
  }

  invalidate(key?: string): void {
    if (key === undefined) this.entries.clear();
    else this.entries.delete(key);
  }

  /**
   * 取天气：TTL 内命中直接返回；否则合并并发刷新；刷新失败不覆盖旧缓存，旧数据以 stale=true 返回。
   * `refresh=true` 时跳过新鲜缓存强制刷新（旧缓存仍作为失败时的兜底）。
   */
  async get(query: WeatherQuery, opts: { refresh?: boolean } = {}): Promise<WeatherCacheResult> {
    const key = buildWeatherCacheKey(query);
    const city = query.city?.trim() ?? '';
    const nowMs = this.now();

    if (!key || !city) {
      return {
        ok: false,
        key,
        weather: null,
        cached: false,
        stale: false,
        fetched_at: null,
        expires_at: null,
        checked_at: iso(nowMs),
        source: null,
        degraded: false,
        error: '缺少城市名，无法查询天气',
      };
    }

    const existing = this.entries.get(key);
    if (!opts.refresh && existing && nowMs < existing.expiresAtMs) {
      return this.resultFromEntry(existing, { cached: true, stale: false, checkedAtMs: nowMs, error: null });
    }

    const running = this.inflight.get(key);
    if (running) return running;

    const task = this.refresh(key, query).finally(() => {
      if (this.inflight.get(key) === task) this.inflight.delete(key);
    });
    this.inflight.set(key, task);
    return task;
  }

  private resultFromEntry(
    entry: WeatherCacheEntry,
    extra: { cached: boolean; stale: boolean; checkedAtMs: number; error: string | null },
  ): WeatherCacheResult {
    return {
      ok: true,
      key: entry.key,
      weather: normalizeWeather(entry.weather),
      cached: extra.cached,
      stale: extra.stale,
      fetched_at: iso(entry.fetchedAtMs),
      expires_at: iso(entry.expiresAtMs),
      checked_at: iso(extra.checkedAtMs),
      source: entry.weather.source ?? entry.source,
      degraded: entry.weather.degraded === true,
      error: extra.error,
    };
  }

  private async refresh(key: string, query: WeatherQuery): Promise<WeatherCacheResult> {
    const province = query.province?.trim() || undefined;
    const district = query.district?.trim() || undefined;
    try {
      const rawWeather = await this.fetcher(query.city.trim(), { province, district });
      if (!isUsableWeather(rawWeather)) throw new Error('天气上游返回空结果');
      const weather = normalizeWeather(rawWeather);
      const nowMs = this.now();
      const entry: WeatherCacheEntry = {
        key,
        weather,
        fetchedAtMs: nowMs,
        expiresAtMs: nowMs + this.ttlMs,
        source: weather.source ?? null,
      };
      this.store(entry);
      return this.resultFromEntry(entry, { cached: false, stale: false, checkedAtMs: nowMs, error: null });
    } catch (err) {
      const message = errMsg(err);
      const nowMs = this.now();
      const old = this.entries.get(key);
      if (old) {
        // 刷新失败：旧缓存保持原样（不删除、不覆盖），按陈旧程度决定是否仍可展示
        const age = nowMs - old.fetchedAtMs;
        if (age <= this.maxStaleMs) {
          return this.resultFromEntry(old, { cached: true, stale: true, checkedAtMs: nowMs, error: message });
        }
        return {
          ok: false,
          key,
          weather: null,
          cached: false,
          stale: true,
          fetched_at: iso(old.fetchedAtMs),
          expires_at: iso(old.expiresAtMs),
          checked_at: iso(nowMs),
          source: old.weather.source ?? old.source,
          degraded: old.weather.degraded === true,
          error: `${message}（旧缓存已超过可接受陈旧上限，不再展示）`,
        };
      }
      return {
        ok: false,
        key,
        weather: null,
        cached: false,
        stale: false,
        fetched_at: null,
        expires_at: null,
        checked_at: iso(nowMs),
        source: null,
        degraded: false,
        error: message,
      };
    }
  }

  private store(entry: WeatherCacheEntry): void {
    if (this.entries.has(entry.key)) this.entries.delete(entry.key);
    while (this.entries.size >= this.maxEntries) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey === undefined) break;
      this.entries.delete(oldestKey);
    }
    this.entries.set(entry.key, entry);
  }
}

/** 默认 fetcher：走 briefing-sources 的 fetchWeather（Open-Meteo 优先、wttr.in 兜底、自带 5s 超时）。 */
export function createDefaultWeatherFetcher(fetchWeatherImpl: WeatherFetcher): WeatherFetcher {
  return (city, opts) => fetchWeatherImpl(city, opts);
}
