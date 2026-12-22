/**
 * v1.9 独立油价接口离线自检（npx tsx scripts/check-oil-api.mts）
 *
 * 覆盖：
 *  A. 默认缓存 + 离线（所有上游 fetch 立即失败）→ 返回静态兜底参考价（非实时），shape 完整、stale=true
 *  B. 注入 mock fetcher：响应契约字段（ok/oil/cached/stale/province/city/updated_at）、
 *     二次请求命中缓存 cached=true、refresh=1 绕过缓存、TTL 30 分钟过期后刷新
 *  C. 地区无法识别 / 非法查询参数 → HTTP 200 + ok:false + oil:null（客户端可展示「油价暂未获取 · 点此重试」）
 *  D. 简报 fetchAllSources 复用同一份缓存（共享上游抓取次数）
 *
 * 全程临时 SQLite + 不触网（global fetch 抛错；mock fetcher 不发起网络请求）。
 */
import assert from 'node:assert/strict';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-oil-api-'));
process.env['DB_PATH'] = join(tmp, 'oil-api.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-oil-api-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '我';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];
globalThis.fetch = (async () => {
  throw new Error('offline-check');
}) as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb } = await import('../src/db/index.js');
const { OilPriceCache, setOilPriceCacheForTest, buildOilCacheKey } = await import('../src/lib/oil-price-cache.js');
const { fetchAllSources } = await import('../src/lib/briefing-sources.js');
const { parseOilPrice } = await import('../src/lib/briefing.js');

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
    console.error(`  ✗ ${name}\n      ${msg.split('\n').slice(0, 6).join('\n      ')}`);
  }
}

bootstrapAdmin();
const app = await buildApp();
const ADMIN = 'admin-key-for-oil-api-check-0123456789abcdef';
const H = { 'x-api-key': ADMIN };

async function getOil(query: string): Promise<{ status: number; body: any }> {
  const res = await app.inject({ method: 'GET', url: `/api/prices/oil${query}`, headers: H });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body };
}

const LIVE_RAW_TEXT =
  '四川92#汽油 8.11元/升 四川95#汽油 8.67元/升 四川98#汽油 9.89元/升 四川0#柴油 7.73元/升 下次油价12月24日24时调整';

function mockLiveFetcher(state: { calls: number }) {
  return async ({ province, region }: { province: string; region: { province: string } }) => {
    state.calls += 1;
    return {
      province: region.province,
      rawText: LIVE_RAW_TEXT.replace(/四川/g, province),
      source: 'https://mock.example/sichuan',
      isNational: false,
      source_name: 'qiyoujiage',
      source_label: '奇游油价网',
      source_kind: 'live' as const,
      updated_at: '2026-12-20T08:00:00+08:00',
      fetched_at: '2026-12-20T08:00:00+08:00',
      stale: false,
      fallback: false,
      attempts: [],
    };
  };
}

/* ============================ A. 离线静态兜底 ============================ */
await check('离线全部上游失败 → 默认缓存返回静态兜底参考价（非实时）：items 完整、oil_source_kind=static、oil_stale/stale=true', async () => {
  setOilPriceCacheForTest(null);
  const r1 = await getOil('?province=四川&city=成都');
  assert.equal(r1.status, 200, JSON.stringify(r1.body).slice(0, 300));
  const b = r1.body;
  assert.equal(b.ok, true);
  assert.ok(b.oil && typeof b.oil === 'object', 'oil 必须非空');
  assert.equal(b.cached, false);
  assert.equal(b.stale, true, '静态兜底必须标 stale');
  assert.equal(b.province, '四川');
  assert.equal(b.city, '成都');
  assert.equal(b.error, undefined);
  assert.equal(b.oil.oil_source_kind, 'static');
  assert.equal(b.oil.oil_stale, true);
  assert.equal(b.oil.oil_fallback, true);
  assert.equal(b.oil.oil_source, 'static');
  assert.equal(b.oil.unit, '元/升');
  assert.deepEqual(
    b.oil.items.map((i: { label: string }) => i.label),
    ['92号汽油', '95号汽油', '98号汽油', '0号柴油'],
  );
  assert.deepEqual(
    b.oil.items.map((i: { price: number | null }) => i.price),
    [8.11, 8.67, 9.89, 7.73],
    '四川静态兜底价',
  );
  assert.equal(b.oil.prices['92'], '8.11元/升');
  assert.equal(b.updated_at, '2026-12-11T00:00:00+08:00');
  assert.match(b.oil.summary, /非实时/);

  // 第二次命中缓存：不再反复尝试上游
  const r2 = await getOil('?province=四川&city=成都');
  assert.equal(r2.body.ok, true);
  assert.equal(r2.body.cached, true);
  assert.equal(r2.body.stale, true);
  assert.deepEqual(r2.body.oil.items, b.oil.items);
});

/* ============================ B. 注入 fetcher：契约/缓存/refresh/TTL ============================ */
await check('注入 mock fetcher：响应契约字段完整；二次命中 cached=true；refresh=1 绕过缓存；TTL 30 分钟过期刷新', async () => {
  assert.equal(buildOilCacheKey('四川', '成都'), '四川|成都');
  assert.equal(buildOilCacheKey(' 四川 ', ' 成都 '), '四川|成都');
  let clock = Date.parse('2026-12-20T10:00:00.000Z');
  const state = { calls: 0 };
  setOilPriceCacheForTest(
    new OilPriceCache({
      ttlMs: 30 * 60 * 1000,
      now: () => clock,
      fetcher: mockLiveFetcher(state),
    }),
  );

  // 只传 city（province 缺失）：按城市解析到省份
  const r1 = await getOil('?city=成都');
  assert.equal(r1.status, 200);
  const b1 = r1.body;
  assert.equal(b1.ok, true);
  assert.equal(b1.cached, false);
  assert.equal(b1.stale, false);
  assert.equal(b1.province, '四川');
  assert.equal(b1.city, '成都');
  assert.equal(b1.updated_at, '2026-12-20T08:00:00+08:00');
  assert.equal(b1.oil.oil_source, 'qiyoujiage');
  assert.equal(b1.oil.oil_source_label, '奇游油价网');
  assert.equal(b1.oil.oil_source_kind, 'live');
  assert.equal(b1.oil.oil_stale, false);
  assert.equal(b1.oil.oil_fallback, false);
  assert.equal(b1.oil.oil_updated_at, '2026-12-20T08:00:00+08:00');
  assert.equal(b1.oil.region, '四川 成都');
  assert.deepEqual(
    b1.oil.items.map((i: { price: number | null }) => i.price),
    [8.11, 8.67, 9.89, 7.73],
  );
  assert.equal(b1.oil.prices['95'], '8.67元/升');
  assert.equal(state.calls, 1);

  // 第二次（refresh 缺省）命中缓存
  const r2 = await getOil('?city=成都');
  assert.equal(r2.body.ok, true);
  assert.equal(r2.body.cached, true);
  assert.equal(r2.body.stale, false);
  assert.equal(r2.body.oil.oil_source_kind, 'live');
  assert.equal(state.calls, 1, 'TTL 内不得重复调用上游');

  // refresh=1 跳过新鲜缓存
  const r3 = await getOil('?province=四川&city=成都&refresh=1');
  assert.equal(r3.body.ok, true);
  assert.equal(r3.body.cached, false, 'refresh=1 必须绕过缓存');
  assert.equal(r3.body.province, '四川');
  assert.equal(r3.body.city, '成都');
  assert.equal(state.calls, 2);

  // TTL 30 分钟内仍命中；超过 30 分钟后自动刷新
  clock += 29 * 60 * 1000;
  const r4 = await getOil('?province=四川&city=成都');
  assert.equal(r4.body.cached, true);
  assert.equal(state.calls, 2);
  clock += 2 * 60 * 1000;
  const r5 = await getOil('?province=四川&city=成都');
  assert.equal(r5.body.cached, false);
  assert.equal(state.calls, 3);
});

/* ============================ C. 地区未识别 / 非法参数 ============================ */
await check('地区无法识别 → HTTP 200 + ok:false/oil:null；非法查询参数同样优雅返回', async () => {
  const state = { calls: 0 };
  setOilPriceCacheForTest(new OilPriceCache({ fetcher: mockLiveFetcher(state) }));

  const unres = await getOil('?province=火星');
  assert.equal(unres.status, 200);
  assert.equal(unres.body.ok, false);
  assert.equal(unres.body.oil, null);
  assert.equal(unres.body.cached, false);
  assert.equal(unres.body.stale, false);
  assert.equal(unres.body.province, '火星');
  assert.equal(unres.body.city, '');
  assert.equal(unres.body.updated_at, null);
  assert.match(String(unres.body.error), /未识别/);
  assert.equal(state.calls, 0, '无法定位省份时不得发起任何抓取');

  // 无参数
  const empty = await getOil('');
  assert.equal(empty.status, 200);
  assert.equal(empty.body.ok, false);
  assert.equal(empty.body.oil, null);
  assert.ok(typeof empty.body.error === 'string' && empty.body.error.length > 0);

  // 超长 province（>40 字）与非法 refresh 值：返回 ok:false 而非 500
  const tooLong = await getOil(`?province=${'川'.repeat(41)}`);
  assert.equal(tooLong.status, 200);
  assert.equal(tooLong.body.ok, false);
  assert.equal(tooLong.body.oil, null);
  assert.match(String(tooLong.body.error), /不合法/);

  const badRefresh = await getOil('?province=四川&refresh=maybe');
  assert.equal(badRefresh.status, 200);
  assert.equal(badRefresh.body.ok, false);
  assert.equal(badRefresh.body.oil, null);
  assert.ok(typeof badRefresh.body.error === 'string' && badRefresh.body.error.length > 0);
  assert.equal(state.calls, 0);
});

/* ============================ D. 简报复用同一缓存 ============================ */
await check('简报 fetchAllSources 与 /api/prices/oil 共用缓存：先接口后简报只抓一次上游', async () => {
  const state = { calls: 0 };
  setOilPriceCacheForTest(new OilPriceCache({ fetcher: mockLiveFetcher(state) }));

  const apiRes = await getOil('?province=四川&city=成都');
  assert.equal(apiRes.body.ok, true);
  assert.equal(state.calls, 1);

  // 简报抓取（离线：天气/热榜失败只记录 errors，不影响油价复用缓存）
  const sources = await fetchAllSources({ province: '四川', city: '成都', includeAiDeals: false });
  assert.ok(sources.oil && !sources.oil.error, `简报应拿到同一份油价：${JSON.stringify(sources.errors.oil)}`);
  assert.equal(sources.oil?.province, '四川');
  assert.ok(String(sources.oil?.rawText).includes('92#汽油 8.11元/升'));
  assert.equal(state.calls, 1, '简报应复用 /api/prices/oil 已写入的缓存，不再打上游');
  const info = parseOilPrice(sources.oil, { province: '四川', city: '成都' }, '四川 成都');
  assert.equal(info.oil_source_kind, 'live');
  assert.deepEqual(
    info.items.map((i) => i.price),
    [8.11, 8.67, 9.89, 7.73],
  );

  // 反向：简报先抓（缓存）→ 接口命中缓存
  const state2 = { calls: 0 };
  setOilPriceCacheForTest(new OilPriceCache({ fetcher: mockLiveFetcher(state2) }));
  const sources2 = await fetchAllSources({ province: '四川', city: '成都', includeAiDeals: false });
  assert.ok(sources2.oil && !sources2.oil.error);
  assert.equal(state2.calls, 1);
  const apiRes2 = await getOil('?province=四川&city=成都');
  assert.equal(apiRes2.body.ok, true);
  assert.equal(apiRes2.body.cached, true);
  assert.equal(state2.calls, 1);
});

setOilPriceCacheForTest(null);
await app.close();
closeDb();

console.log(`\n${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
