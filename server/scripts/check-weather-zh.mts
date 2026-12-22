/**
 * v1.9 天气中文归一化 & 数值字段离线自检（npx tsx scripts/check-weather-zh.mts）
 *
 * 覆盖：
 *  A. toChineseWeatherDesc：wttr 英文 desc → 中文（Smoky haze→烟霾 等）；纯中文原样；未知英文不直出（回退中文）
 *  B. mapWttrWeather / fetchWeather(wttr 降级)：无 lang_zh 的英文 weatherDesc 归一化为中文；补齐 highC/lowC/precipChance
 *  C. Open-Meteo 路径：highC/lowC/precipChance(数值) 与 airQuality（成功/失败都不影响天气成功）
 *  D. weather-cache：写入前与读取时都归一化（旧缓存英文描述也会被纠正）
 *  E. GET /api/weather：嵌套 weather 与扁平字段均含 highC/lowC/precipChance/airQuality
 *
 * 全程注入 mock / 临时 SQLite，不触网（global fetch 直接抛错）。
 */
import assert from 'node:assert/strict';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-weather-zh-'));
process.env['DB_PATH'] = join(tmp, 'weather-zh.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-weather-zh-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];
globalThis.fetch = (async () => {
  throw new Error('offline-check');
}) as typeof fetch;

const { toChineseWeatherDesc } = await import('../src/lib/weather-zh.js');
const { mapWttrWeather, mapOpenMeteoWeather, fetchWeather } = await import('../src/lib/briefing-sources.js');
const { WeatherCache } = await import('../src/lib/weather-cache.js');
const { setWeatherCacheForTest } = await import('../src/routes/geo.js');
const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb } = await import('../src/db/index.js');

let passed = 0;
let failed = 0;
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  ✓ ${name}`);
  } catch (err) {
    failed += 1;
    const msg = err instanceof Error ? err.message : String(err);
    console.error(`  ✗ ${name}\n      ${msg.split('\n').slice(0, 5).join('\n      ')}`);
  }
}

const NOW = new Date('2026-12-21T02:00:00.000Z');

/* ============================ A. 纯映射 ============================ */
await check('英文→中文映射：常见 wttr 短语全覆盖（含 Smoky haze→烟霾），纯中文原样', () => {
  const samples: Array<[string, string]> = [
    ['Smoky haze', '烟霾'],
    ['smoky haze', '烟霾'],
    ['Haze', '霾'],
    ['Mist', '薄雾'],
    ['Fog', '雾'],
    ['Freezing fog', '冻雾'],
    ['Sunny', '晴'],
    ['Clear', '晴'],
    ['Partly cloudy', '多云'],
    ['Cloudy', '多云'],
    ['Overcast', '阴'],
    ['Patchy rain possible', '局部有雨'],
    ['Light drizzle', '毛毛雨'],
    ['Drizzle', '小雨'],
    ['Light rain', '小雨'],
    ['Light rain shower', '阵雨'],
    ['Moderate rain', '中雨'],
    ['Heavy rain', '大雨'],
    ['Rain', '雨'],
    ['Light snow', '小雪'],
    ['Snow', '雪'],
    ['Heavy snow', '大雪'],
    ['Sleet', '雨夹雪'],
    ['Thundery outbreaks possible', '雷阵雨'],
    ['Thunderstorm', '雷暴'],
    ['Blizzard', '暴雪'],
    ['  Smoky   Haze  ', '烟霾'],
    ['晴', '晴'],
    ['多云转晴', '多云转晴'],
  ];
  for (const [en, zh] of samples) {
    const out = toChineseWeatherDesc(en);
    assert.equal(out, zh, `${en} → ${out}，应为 ${zh}`);
    assert.ok(!/[A-Za-z]/.test(out), `输出不得含英文：${out}`);
  }
});

await check('关键词兜底与未知英文：绝不直出英文；空值→未知', () => {
  const cases: Array<[string, string]> = [
    ['Possible thunderstorm', '雷阵雨'],
    ['dense fog patches', '雾'],
    ['some smoky weather', '烟霾'],
    ['very heavy rain today', '雨'],
    ['light snow showers likely', '雪'],
    ['strange weather phenomenon', '未知'],
    ['', '未知'],
    ['   ', '未知'],
  ];
  for (const [en, zh] of cases) assert.equal(toChineseWeatherDesc(en), zh, `${en}`);
  assert.equal(toChineseWeatherDesc(null), '未知');
  assert.equal(toChineseWeatherDesc(undefined), '未知');
});

/* ============================ B. wttr / parseWttr ============================ */
await check('mapWttrWeather：无 lang_zh 的 Smoky haze → 烟霾；highC/lowC/precipChance 补齐；lang_zh 中文保持', () => {
  const w = mapWttrWeather(
    '成都',
    {
      current_condition: [
        { temp_C: '9', FeelsLikeC: '7', humidity: '70', windspeedKmph: '8', weatherDesc: [{ value: 'Smoky haze' }] },
      ],
      weather: [{ maxtempC: '12', mintempC: '5', hourly: [{ chanceofrain: '20' }, { chanceofrain: '35' }] }],
    },
    { fetchedAt: NOW.toISOString() },
  );
  assert.equal(w.desc, '烟霾');
  assert.equal(w.highC, 12);
  assert.equal(w.lowC, 5);
  assert.equal(w.precipChance, 35);
  assert.equal(w.airQuality, null);

  const zh = mapWttrWeather(
    '成都',
    {
      current_condition: [{ temp_C: '8', lang_zh: [{ value: '多云' }], weatherDesc: [{ value: 'Partly cloudy' }] }],
    },
    { fetchedAt: NOW.toISOString() },
  );
  assert.equal(zh.desc, '多云');
  assert.equal(zh.highC, null);
  assert.equal(zh.lowC, null);
  assert.equal(zh.precipChance, null);
});

await check('fetchWeather 降级 wttr：英文 desc 归一化为中文并带数值字段（mock fetchText，不触网）', async () => {
  const wttrJson = JSON.stringify({
    current_condition: [{ temp_C: '9', FeelsLikeC: '7', humidity: '70', windspeedKmph: '8', weatherDesc: [{ value: 'Smoky haze' }] }],
    weather: [{ maxtempC: '12', mintempC: '5', hourly: [{ chanceofrain: '10' }, { chanceofrain: '40' }] }],
  });
  const w = await fetchWeather('成都', '成都', {
    province: '四川',
    now: () => NOW,
    fetchText: async (url) => {
      if (url.includes('open-meteo')) throw new Error('mock open-meteo timeout');
      return wttrJson;
    },
  });
  assert.equal(w.source, 'wttr.in');
  assert.equal(w.desc, '烟霾');
  assert.equal(w.highC, 12);
  assert.equal(w.lowC, 5);
  assert.equal(w.precipChance, 40);
  assert.equal(w.rainChance, '40%');
});

/* ============================ C. Open-Meteo 新字段 ============================ */
const geo = { name: '成都市', latitude: 30.6667, longitude: 104.0667, country_code: 'CN', admin1: '四川省', timezone: 'Asia/Shanghai' };
const forecast = {
  timezone: 'Asia/Shanghai',
  current: {
    time: '2026-12-21T10:00',
    temperature_2m: 9.4,
    apparent_temperature: 7.1,
    relative_humidity_2m: 71,
    precipitation_probability: 20,
    weather_code: 3,
    wind_speed_10m: 2.5,
  },
  daily: {
    time: ['2026-12-21'],
    weather_code: [3],
    temperature_2m_max: [12.1],
    temperature_2m_min: [5.2],
    precipitation_probability_max: [35],
    precipitation_sum: [0.4],
  },
};

await check('mapOpenMeteoWeather：highC/lowC/precipChance 来自 daily/current；airQuality 透传', () => {
  const w = mapOpenMeteoWeather(geo, forecast, {
    fetchedAt: NOW.toISOString(),
    requested: '成都',
    geocodeQuery: '成都',
    locationSource: 'city',
    districtFallback: false,
    airQuality: 42,
  });
  assert.equal(w.desc, '阴');
  assert.equal(w.highC, 12.1);
  assert.equal(w.lowC, 5.2);
  assert.equal(w.precipChance, 20, 'current.precipitation_probability 与 rainChance 口径一致');
  assert.equal(w.rainChance, '20%');
  assert.equal(w.airQuality, 42);
  const noAq = mapOpenMeteoWeather(geo, forecast, {
    fetchedAt: NOW.toISOString(),
    requested: '成都',
    geocodeQuery: '成都',
    locationSource: 'city',
  });
  assert.equal(noAq.airQuality, null);
});

await check('fetchWeather(Open-Meteo)：注入 fetchAirQuality 成功/失败都不影响天气成功', async () => {
  const mockFetch = async (url: string): Promise<string> => {
    if (url.includes('geocoding-api.open-meteo.com')) return JSON.stringify({ results: [geo] });
    if (url.includes('api.open-meteo.com')) return JSON.stringify(forecast);
    throw new Error(`unexpected url ${url}`);
  };
  const wOk = await fetchWeather('成都', undefined, {
    province: '四川',
    now: () => NOW,
    fetchText: mockFetch,
    fetchAirQuality: async () => 55,
  });
  assert.equal(wOk.source, 'open-meteo');
  assert.equal(wOk.highC, 12.1);
  assert.equal(wOk.lowC, 5.2);
  assert.equal(wOk.precipChance, 20);
  assert.equal(wOk.airQuality, 55);

  const wFail = await fetchWeather('成都', undefined, {
    province: '四川',
    now: () => NOW,
    fetchText: mockFetch,
    fetchAirQuality: async () => {
      throw new Error('air quality down');
    },
  });
  assert.equal(wFail.source, 'open-meteo');
  assert.equal(wFail.airQuality, null);
  assert.equal(wFail.tempC, '9.4');
  assert.equal(wFail.desc, '阴');
});

/* ============================ D. WeatherCache 归一化 ============================ */
await check('weather-cache：写入前归一化英文 desc；旧缓存英文描述读取时也被纠正', async () => {
  const cache = new WeatherCache({
    ttlMs: 60_000,
    fetcher: async (city) =>
      ({ city, tempC: '5', desc: 'Smoky haze', highC: 9, lowC: 1, precipChance: 30, airQuality: 40, source: 'wttr.in' }) as any,
  });
  const r = await cache.get({ city: '成都' });
  assert.equal(r.ok, true);
  assert.equal(r.weather?.desc, '烟霾');
  assert.equal(r.weather?.highC, 9);
  assert.equal(cache.peek('成都')?.weather.desc, '烟霾', '写入缓存前已归一化为中文');
  // 命中缓存（读取路径）仍为中文
  const r2 = await cache.get({ city: '成都' });
  assert.equal(r2.cached, true);
  assert.equal(r2.weather?.desc, '烟霾');

  // 模拟升级前已缓存的英文旧条目：读取返回时归一化为中文（不修改底层条目也可）
  const nowMs = Date.parse('2026-12-21T02:00:00.000Z');
  const oldCache = new WeatherCache({ ttlMs: 600_000, now: () => nowMs });
  (oldCache as any).entries.set('成都', {
    key: '成都',
    weather: { city: '成都', tempC: '6', desc: 'Light rain', highC: 8, lowC: 2, source: 'wttr.in' },
    fetchedAtMs: nowMs,
    expiresAtMs: nowMs + 600_000,
    source: 'wttr.in',
  });
  const old = await oldCache.get({ city: '成都' });
  assert.equal(old.ok, true);
  assert.equal(old.cached, true);
  assert.equal(old.weather?.desc, '小雨');
  assert.ok(!/[A-Za-z]/.test(String(old.weather?.desc)));
});

/* ============================ E. GET /api/weather ============================ */
bootstrapAdmin();
const app = await buildApp();
const ADMIN = 'admin-key-for-weather-zh-check-0123456789abcdef';
const H = { 'x-api-key': ADMIN };

await check('GET /api/weather：嵌套 weather 与扁平字段均含 highC/lowC/precipChance/airQuality；英文 desc 归一化', async () => {
  setWeatherCacheForTest(
    new WeatherCache({
      ttlMs: 600_000,
      fetcher: async (city) =>
        ({
          city,
          tempC: '9',
          feelsLikeC: '7',
          desc: 'Smoky haze',
          humidity: '70',
          windKmph: '8',
          rainChance: '35%',
          highC: 12,
          lowC: 5,
          precipChance: 35,
          airQuality: 42,
          source: 'open-meteo',
          degraded: false,
        }) as any,
    }),
  );
  const res = await app.inject({ method: 'GET', url: '/api/weather?city=成都&province=四川', headers: H });
  assert.equal(res.statusCode, 200, res.body.slice(0, 300));
  const body = res.json() as any;
  assert.equal(body.ok, true);
  assert.equal(body.weather.desc, '烟霾');
  assert.equal(body.desc, '烟霾', '扁平兼容字段同样是中文');
  for (const [key, val] of [
    ['highC', 12],
    ['lowC', 5],
    ['precipChance', 35],
    ['airQuality', 42],
  ] as const) {
    assert.equal(body.weather[key], val, `weather.${key}`);
    assert.equal(body[key], val, `扁平 ${key}`);
  }
  // 第二次命中缓存仍有新字段
  const res2 = await app.inject({ method: 'GET', url: '/api/weather?city=成都&province=四川', headers: H });
  const body2 = res2.json() as any;
  assert.equal(body2.cached, true);
  assert.equal(body2.weather.desc, '烟霾');
  assert.equal(body2.highC, 12);
  assert.equal(body2.airQuality, 42);
});

setWeatherCacheForTest(null);
await app.close();
closeDb();

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
