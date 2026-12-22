/**
 * 逆地理编码路由（1.4.5）：客户端 GPS 定位后调用，拿到省 / 市 / 区县短名与展示 label。
 * 鉴权由 app.ts 的全局 onRequest 钩子负责，本文件不重复挂鉴权。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { HttpError } from '../lib/sync.js';
import { reverseGeocode } from '../lib/geo.js';
import { fetchWeather } from '../lib/briefing-sources.js';
import { WeatherCache } from '../lib/weather-cache.js';

const reverseGeoBodySchema = z.object({
  lat: z.number().finite().min(-90).max(90),
  lng: z.number().finite().min(-180).max(180),
});

/**
 * 服务端天气缓存（v1.6）：按城市 key 缓存、TTL 内不重复打上游；
 * 上游失败时返回旧缓存并标 `stale=true`，绝不覆盖旧值。客户端 weather_service 优先读这里，
 * 失败再降级旧直连逻辑。响应不包含任何上游/服务端密钥。
 */
let weatherCache: WeatherCache | null = null;
function getWeatherCache(): WeatherCache {
  if (!weatherCache) {
    weatherCache = new WeatherCache({
      fetcher: (city, opts) => fetchWeather(city, undefined, { province: opts.province, district: opts.district }),
    });
  }
  return weatherCache;
}

/** 供测试注入：替换/重置天气缓存实例。 */
export function setWeatherCacheForTest(cache: WeatherCache | null): void {
  weatherCache = cache;
}

const weatherQuerySchema = z.object({
  city: z.string().trim().min(1).max(40).optional(),
  province: z.string().trim().max(40).optional(),
  district: z.string().trim().max(40).optional(),
  label: z.string().trim().max(80).optional(),
  refresh: z.union([z.literal('1'), z.literal('true'), z.literal('0'), z.literal('false')]).optional(),
});

export async function registerGeoRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/geo/reverse', async (req) => {
    const parsed = reverseGeoBodySchema.safeParse(req.body);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_coords', '经纬度不合法');
    }

    try {
      const result = await reverseGeocode(parsed.data.lat, parsed.data.lng);
      return {
        ok: true,
        province: result.province,
        city: result.city,
        district: result.district,
        label: result.label,
        source: result.source,
      };
    } catch (err) {
      req.log.warn({ err, lat: parsed.data.lat, lng: parsed.data.lng }, '[geo] reverse geocode failed');
      throw new HttpError(502, 'geocode_failed', '暂时无法解析当前位置，请稍后重试或手动选择地区');
    }
  });

  // 天气（服务端缓存 + stale 标记）。GET /api/weather?city=成都&province=四川省&district=武侯区[&refresh=1]
  app.get('/api/weather', async (req) => {
    const parsed = weatherQuerySchema.safeParse(req.query ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_weather_query', '天气查询参数不合法');
    }
    const q = parsed.data;
    const city = q.city || '';
    if (!city) {
      return {
        ok: false,
        city: '',
        key: '',
        weather: null,
        cached: false,
        stale: false,
        fetched_at: null,
        expires_at: null,
        checked_at: new Date().toISOString(),
        source: null,
        degraded: false,
        error: '缺少 city 参数',
      };
    }

    const cache = getWeatherCache();
    const result = await cache.get(
      { city, province: q.province, district: q.district },
      { refresh: q.refresh === '1' || q.refresh === 'true' },
    );
    const weather = result.weather;
    return {
      ok: result.ok,
      city: weather?.city || city,
      key: result.key,
      weather,
      // 兼容旧客户端直连解析的扁平字段（与 RawWeather 同名同形）
      ...(weather
        ? {
            tempC: weather.tempC,
            feelsLikeC: weather.feelsLikeC,
            desc: weather.desc,
            humidity: weather.humidity,
            windKmph: weather.windKmph,
            rainChance: weather.rainChance,
            // v1.9：数值化补充字段（嵌套 weather 内同样包含）
            highC: weather.highC,
            lowC: weather.lowC,
            precipChance: weather.precipChance,
            airQuality: weather.airQuality,
            source: weather.source,
            degraded: weather.degraded === true,
            fetched_at: result.fetched_at,
            valid_at: weather.valid_at,
          }
        : {}),
      cached: result.cached,
      stale: result.stale,
      expires_at: result.expires_at,
      checked_at: result.checked_at,
      error: result.error,
    };
  });
}
