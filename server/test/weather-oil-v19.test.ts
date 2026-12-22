/**
 * v1.9 天气中文归一化 / 天气数值字段 / 油价共享缓存 单测（不依赖外网与数据库）。
 * 运行：cd server && npx tsx --test test/weather-oil-v19.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { toChineseWeatherDesc } from '../src/lib/weather-zh.js';
import { mapWttrWeather, mapOpenMeteoWeather } from '../src/lib/briefing-sources.js';
import { WeatherCache } from '../src/lib/weather-cache.js';
import { OilPriceCache, buildOilCacheKey } from '../src/lib/oil-price-cache.js';
import { buildStaticOilFallback } from '../src/lib/oil-price.js';

test('toChineseWeatherDesc: 英文 wttr 描述映射为中文；纯中文原样；未知英文不直出', () => {
  assert.equal(toChineseWeatherDesc('Smoky haze'), '烟霾');
  assert.equal(toChineseWeatherDesc('Haze'), '霾');
  assert.equal(toChineseWeatherDesc('Mist'), '薄雾');
  assert.equal(toChineseWeatherDesc('Freezing fog'), '冻雾');
  assert.equal(toChineseWeatherDesc('Overcast'), '阴');
  assert.equal(toChineseWeatherDesc('Partly cloudy'), '多云');
  assert.equal(toChineseWeatherDesc('Light rain'), '小雨');
  assert.equal(toChineseWeatherDesc('Moderate rain'), '中雨');
  assert.equal(toChineseWeatherDesc('Heavy snow'), '大雪');
  assert.equal(toChineseWeatherDesc('Thundery outbreaks possible'), '雷阵雨');
  assert.equal(toChineseWeatherDesc('some weird rain stuff'), '雨');
  assert.equal(toChineseWeatherDesc('unknown phenomenon'), '未知');
  assert.equal(toChineseWeatherDesc('晴'), '晴');
  assert.equal(toChineseWeatherDesc('多云转晴'), '多云转晴');
  assert.equal(toChineseWeatherDesc(''), '未知');
  assert.equal(toChineseWeatherDesc(null), '未知');
  for (const input of ['Smoky haze', 'Partly cloudy', 'weird weather xyz']) {
    const out = toChineseWeatherDesc(input);
    assert.ok(!/[A-Za-z]/.test(out), `${input} → ${out} 不应含英文`);
  }
});

test('mapWttrWeather: 无 lang_zh 英文 desc 归一化；highC/lowC/precipChance/airQuality 补齐', () => {
  const w = mapWttrWeather(
    '成都',
    {
      current_condition: [{ temp_C: '9', weatherDesc: [{ value: 'Smoky haze' }] }],
      weather: [{ maxtempC: '12', mintempC: '5', hourly: [{ chanceofrain: '35' }] }],
    },
    { fetchedAt: '2026-12-21T00:00:00.000Z' },
  );
  assert.equal(w.desc, '烟霾');
  assert.equal(w.highC, 12);
  assert.equal(w.lowC, 5);
  assert.equal(w.precipChance, 35);
  assert.equal(w.airQuality, null);
});

test('mapOpenMeteoWeather: highC/lowC/precipChance 数值；airQuality 透传或 null', () => {
  const geo = { name: '成都市', latitude: 30.6, longitude: 104.0, timezone: 'Asia/Shanghai' };
  const forecast = {
    timezone: 'Asia/Shanghai',
    current: { time: '2026-12-21T10:00', temperature_2m: 9.4, precipitation_probability: 20, weather_code: 3 },
    daily: {
      time: ['2026-12-21'],
      weather_code: [3],
      temperature_2m_max: [12.1],
      temperature_2m_min: [5.2],
      precipitation_probability_max: [35],
    },
  };
  const meta = { fetchedAt: '2026-12-21T00:00:00.000Z', requested: '成都', geocodeQuery: '成都', locationSource: 'city' as const };
  const w = mapOpenMeteoWeather(geo, forecast, { ...meta, airQuality: 55 });
  assert.equal(w.desc, '阴');
  assert.equal(w.highC, 12.1);
  assert.equal(w.lowC, 5.2);
  assert.equal(w.precipChance, 20);
  assert.equal(w.airQuality, 55);
  const w2 = mapOpenMeteoWeather(geo, forecast, meta);
  assert.equal(w2.airQuality, null);
});

test('WeatherCache: 缓存写入前归一化英文 desc；读取旧缓存英文也归一化', async () => {
  const cache = new WeatherCache({
    ttlMs: 60_000,
    fetcher: async (city) => ({ city, tempC: '6', desc: 'Smoky haze', source: 'wttr.in' }) as any,
  });
  const r = await cache.get({ city: '成都' });
  assert.equal(r.weather?.desc, '烟霾');
  assert.equal(cache.peek('成都')?.weather.desc, '烟霾');

  const nowMs = Date.parse('2026-12-21T00:00:00.000Z');
  const oldCache = new WeatherCache({ ttlMs: 60_000, now: () => nowMs });
  (oldCache as any).entries.set('成都', {
    key: '成都',
    weather: { city: '成都', tempC: '5', desc: 'Light rain' },
    fetchedAtMs: nowMs,
    expiresAtMs: nowMs + 60_000,
    source: 'wttr.in',
  });
  const old = await oldCache.get({ city: '成都' });
  assert.equal(old.cached, true);
  assert.equal(old.weather?.desc, '小雨');
});

test('OilPriceCache: key 归一化；未识别地区 ok:false；静态兜底 stale=true 并缓存', async () => {
  assert.equal(buildOilCacheKey('四川', '成都'), '四川|成都');
  const cache = new OilPriceCache({
    fetcher: async ({ region }) => buildStaticOilFallback(region.province, [], new Date('2026-12-21T00:00:00.000Z')),
  });
  const bad = await cache.get({ province: '火星' });
  assert.equal(bad.ok, false);
  assert.equal(bad.oil, null);
  assert.equal(bad.stale, false);
  assert.match(String(bad.error), /未识别/);

  const r1 = await cache.get({ province: '四川', city: '成都' });
  assert.equal(r1.ok, true);
  assert.equal(r1.cached, false);
  assert.equal(r1.stale, true, '静态兜底必须 stale');
  assert.equal(r1.province, '四川');
  assert.equal(r1.city, '成都');
  assert.equal(r1.updated_at, '2026-12-11T00:00:00+08:00');
  const r2 = await cache.get({ province: '四川', city: '成都' });
  assert.equal(r2.cached, true);
  assert.equal(r2.stale, true);
});

test('OilPriceCache: 30 分钟 TTL、refresh 绕过、并发单飞、刷新失败回退旧缓存 stale', async () => {
  let nowMs = Date.parse('2026-12-21T00:00:00.000Z');
  let calls = 0;
  let fail = false;
  const cache = new OilPriceCache({
    now: () => nowMs,
    fetcher: async ({ province }) => {
      calls += 1;
      if (fail) throw new Error('upstream down');
      return {
        province,
        rawText: `${province}92#汽油 8.11元/升 ${province}95#汽油 8.67元/升`,
        source: 'https://mock.example/p',
        isNational: false,
        source_name: 'qiyoujiage',
        source_label: '奇游油价网',
        source_kind: 'live',
        updated_at: '2026-12-20T08:00:00+08:00',
        fetched_at: '2026-12-21T00:00:00.000Z',
        stale: false,
        fallback: false,
      };
    },
  });
  const q = { province: '四川', city: '成都' };
  const a = await cache.get(q);
  assert.equal(a.ok, true);
  assert.equal(a.cached, false);
  assert.equal(a.stale, false);
  assert.equal(calls, 1);

  const b = await cache.get(q);
  assert.equal(b.cached, true);
  assert.equal(calls, 1);

  const forced = await cache.get({ ...q, refresh: true });
  assert.equal(forced.cached, false);
  assert.equal(calls, 2);

  // 30 分钟 TTL：29 分钟内命中，超过后刷新
  nowMs += 29 * 60 * 1000;
  assert.equal((await cache.get(q)).cached, true);
  assert.equal(calls, 2);
  nowMs += 2 * 60 * 1000;
  assert.equal((await cache.get(q)).cached, false);
  assert.equal(calls, 3);

  // 刷新失败：保留旧缓存并 stale=true
  fail = true;
  nowMs += 31 * 60 * 1000;
  const stale = await cache.get(q);
  assert.equal(stale.ok, true);
  assert.equal(stale.cached, true);
  assert.equal(stale.stale, true);
  assert.match(String(stale.error), /upstream down/);
  assert.equal(stale.oil?.rawText.includes('8.11'), true);

  // 并发 single-flight
  fail = false;
  const sfCache = new OilPriceCache({
    fetcher: async ({ province }) => {
      calls += 1;
      await new Promise((r) => setTimeout(r, 20));
      return { province, rawText: `${province}92#汽油 8.11元/升`, source: 'https://mock.example/sf', isNational: false };
    },
  });
  const before = calls;
  await Promise.all([sfCache.get({ province: '四川', city: '成都' }), sfCache.get({ province: '四川', city: '成都' })]);
  assert.equal(calls - before, 1, '同 key 并发只调用一次上游');
});
