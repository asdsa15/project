/**
 * LifeOS v1.6【0.7 油价多源+兜底 & 0.6/G 购物价格追踪 & 天气服务端缓存】离线验收。
 * 运行：cd server && npx tsx scripts/check-prices.mts
 *
 * 全程使用独立临时 SQLite（os.tmpdir），不触碰真实 data/lifeos.db；
 * 油价/天气全部走 mock fetch（不发真实网络请求，LLM 环境变量清空）。
 * 覆盖：
 *  A. 价格史规范化：旧格式（{date,price}/{time,amount}/{recorded_at,p,memo}/数字数组/手写文本/包裹对象）
 *     → [{at,price,source,note?}]，时间升序、非法价格丢弃、幂等迁移。
 *  B. 当前价/历史最低/目标价状态：computePriceStats + 记录价格校验（正数、来源枚举）。
 *  C. 目标价提醒幂等：<= target_price 只提醒一次（同商品同目标价），改目标价后可再次提醒；已读/未读；
 *     price_alerts 私有（成员隔离、不写共享表/不发 webhook）。
 *  D. 条码查询本地历史（仅当前成员）；删除价格记录后重算当前价/历史最低。
 *  E. 油价多源：顺序降级（奇游 → 油价查 → 小熊油耗）、各源页面解析、全部失败 → 静态兜底
 *     （source='static'、stale=true、updated_at=2026-12-11，不伪装实时）；调价日估算（10 工作日可配置，
 *     明确「估算、非官方」）。
 *  F. 天气缓存：按城市 key、TTL 命中、过期刷新、刷新失败不覆盖旧缓存（stale=true + 旧时间）、
 *     超过可接受陈旧上限不再展示、并发 single-flight；GET /api/weather 路由兼容字段。
 *  G. 路由：/api/prices/*、/api/wishlist 新字段、/api/weather 鉴权与参数校验。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-prices-'));
process.env['DB_PATH'] = join(tmpDir, 'prices.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-prices-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';
process.env['LIFEOS_SECRET_KEY'] = '';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const pt = await import('../src/lib/price-tracker.js');
const oil = await import('../src/lib/oil-price.js');
const { parseOilPrice } = await import('../src/lib/briefing.js');
const { WeatherCache, buildWeatherCacheKey } = await import('../src/lib/weather-cache.js');
const { setWeatherCacheForTest } = await import('../src/routes/geo.js');

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  ✓ ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}

type ApiResult = { status: number; body: any; text: string };
let app: Awaited<ReturnType<typeof buildApp>>;

async function api(method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE', url: string, apiKey?: string, payload?: unknown): Promise<ApiResult> {
  const res = await app.inject({
    method,
    url,
    headers: apiKey ? { 'x-api-key': apiKey } : {},
    ...(payload !== undefined ? { payload: payload as object } : {}),
  });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, text: res.body };
}

console.log('\n价格追踪 / 油价多源 / 天气缓存 离线自检（scripts/check-prices.mts）\n');

/* ==========================================================================
 * A. 价格史规范化（纯函数）
 * ========================================================================== */
await check('价格史：旧格式多形态 → 规范 [{at,price,source,note?}]，时间升序、非法值丢弃', () => {
  const legacy = JSON.stringify([
    { date: '2026-11-02', price: '12.5' },
    { time: '2026-10-01T08:00:00Z', amount: 15, source: 'scan' },
    { recorded_at: '2026-12-01T00:00:00+08:00', p: 9.9, memo: '大促' },
    { price: -1, at: '2026-12-02' },
    { price: 0, at: '2026-12-03' },
    { price: 'abc', at: '2026-12-04' },
    null,
  ]);
  const pts = pt.parsePriceHistory(legacy);
  assert.equal(pts.length, 3, '应只保留 3 条合法记录');
  assert.deepEqual(pts.map((p) => p.price), [15, 12.5, 9.9], '按时间升序：10-01 → 11-02 → 12-01');
  assert.equal(pts[0]!.source, 'scan');
  assert.equal(pts[1]!.source, 'manual', '旧记录无 source 默认 manual');
  assert.equal(pts[2]!.note, '大促', 'memo 映射为 note');
  assert.ok(pts.every((p) => !Number.isNaN(Date.parse(p.at))), 'at 全部规范为可解析时间');
  assert.equal(pts[2]!.at, '2026-11-30T16:00:00.000Z', '带时区时间转 UTC ISO');
  assert.deepEqual(Object.keys(pts[0]!).sort(), ['at', 'price', 'source'], '无 note 的条目不应带 note 键');

  // 数字数组 / 单对象 / 包裹对象 / 手写文本 / 坏 JSON
  assert.deepEqual(pt.parsePriceHistory([12.5, 0, -3, 'abc']).map((p) => p.price), [12.5]);
  assert.deepEqual(pt.parsePriceHistory({ price: 8.8, at: '2026-01-01T00:00:00Z' }).map((p) => p.price), [8.8]);
  assert.deepEqual(pt.parsePriceHistory({ history: [{ price: 3.5 }] }).map((p) => p.price), [3.5]);
  assert.deepEqual(pt.parsePriceHistory({ price_history: JSON.stringify([{ price: 4.5 }]) }).map((p) => p.price), [4.5]);
  const text = pt.parsePriceHistory('12.5@2026-01-01; 9.9@2026-02-01');
  assert.deepEqual(text.map((p) => p.price), [12.5, 9.9]);
  assert.deepEqual(pt.parsePriceHistory('not json'), []);
  assert.deepEqual(pt.parsePriceHistory(null), []);
  assert.deepEqual(pt.parsePriceHistory(''), []);
});

await check('价格史：迁移 helper 输出规范 JSON 且幂等（旧条目一律带 source）', () => {
  const legacy = '[{"date":"2026-11-02","price":"12.5"},{"time":"2026-10-01T08:00:00Z","amount":15,"source":"import"},{"price":8,"at":"2026-12-01T00:00:00Z","source":"bogus"}]';
  const canon = pt.migratePriceHistoryJson(legacy);
  assert.ok(canon, '应输出规范 JSON');
  const arr = JSON.parse(canon!);
  assert.equal(arr.length, 3);
  assert.deepEqual(arr.map((p: any) => p.price), [15, 12.5, 8]);
  assert.deepEqual(arr.map((p: any) => p.source), ['import', 'manual', 'manual'], '未知来源回退 manual');
  for (const p of arr) {
    assert.deepEqual(Object.keys(p).sort(), ['at', 'price', 'source']);
  }
  assert.equal(pt.migratePriceHistoryJson(canon), canon, '再次迁移结果完全相同（幂等）');
  assert.equal(pt.migratePriceHistoryJson([]), null);
  assert.equal(pt.serializePriceHistory([]), null);
  assert.equal(pt.serializePriceHistory(pt.parsePriceHistory(legacy)), canon);
  // 规范格式再读不丢信息（含 note）
  const withNote = pt.parsePriceHistory([{ at: '2026-12-01T00:00:00Z', price: 9.9, source: 'screenshot', note: '拼多多百亿补贴' }]);
  assert.equal(withNote[0]!.source, 'screenshot');
  assert.equal(withNote[0]!.note, '拼多多百亿补贴');
  assert.equal(pt.migratePriceHistoryJson(JSON.stringify(withNote)), JSON.stringify(withNote));
});

await check('价格校验：正数/金额四舍五入/来源枚举/时间规范化', () => {
  assert.equal(pt.parsePositivePrice(12.5), 12.5);
  assert.equal(pt.parsePositivePrice('12.50'), 12.5);
  assert.equal(pt.parsePositivePrice('￥19.9'), 19.9, '容忍货币符号');
  assert.equal(pt.parsePositivePrice(0), null);
  assert.equal(pt.parsePositivePrice(-5), null);
  assert.equal(pt.parsePositivePrice('abc'), null);
  assert.equal(pt.parsePositivePrice(null), null);
  assert.equal(pt.parsePositivePrice(Infinity), null);
  assert.equal(pt.parsePositivePrice(''), null);
  assert.equal(pt.roundPrice(12.344), 12.34);
  assert.equal(pt.roundPrice(12.345), 12.35);
  assert.deepEqual([...pt.PRICE_SOURCES], ['manual', 'screenshot', 'scan', 'import']);
  for (const s of pt.PRICE_SOURCES) assert.equal(pt.isPriceSource(s), true);
  assert.equal(pt.isPriceSource('ai'), false);
  assert.equal(pt.normalizePriceSource('ai'), 'manual');
  assert.equal(pt.normalizePriceSource('scan'), 'scan');
  assert.equal(pt.normalizePriceAt('2026-12-01T08:00:00+08:00'), '2026-12-01T00:00:00.000Z');
  assert.equal(pt.normalizePriceAt('2026-12-01'), '2026-12-01T00:00:00.000Z');
  assert.equal(pt.normalizeBarcode(' 690-1234 567890 '), '6901234567890');
  assert.equal(pt.normalizeBarcode(6901234567890), '6901234567890');
  assert.equal(pt.normalizeBarcode('ab'), '');
  assert.equal(pt.normalizeBarcode('ab!!'), '');
});

/* ==========================================================================
 * B. 统计：当前价 / 历史最低 / 目标价状态
 * ========================================================================== */
await check('统计：当前价取最新一条、历史最低独立、目标价状态与缺口', () => {
  const s = pt.computePriceStats(
    [
      { at: '2026-01-01T00:00:00Z', price: 20, source: 'manual' },
      { at: '2026-02-01T00:00:00Z', price: 15, source: 'scan' },
      { at: '2026-03-01T00:00:00Z', price: 18, source: 'manual' },
    ],
    16,
  );
  assert.equal(s.current, 18, '当前价 = 时间最新一条（18），不是最低价');
  assert.equal(s.current_at, '2026-03-01T00:00:00.000Z');
  assert.equal(s.lowest, 15, '历史最低 = 15');
  assert.equal(s.lowest_at, '2026-02-01T00:00:00.000Z');
  assert.equal(s.count, 3);
  assert.equal(s.target_price, 16);
  assert.equal(s.at_target, false);
  assert.equal(s.gap_to_target, 2);
  assert.equal(s.latest_source, 'manual');

  // 旧格式直接参与统计；等于目标价即达标
  const old = pt.computePriceStats('[12, 9.9]', 10);
  assert.equal(old.current, 9.9);
  assert.equal(old.lowest, 9.9);
  assert.equal(old.at_target, true, '价格 <= 目标价即达标');
  assert.equal(old.gap_to_target, -0.1);

  // 新价格低于目标价，但历史最低仍是更早的低点
  const lower = pt.computePriceStats(
    [
      { at: '2026-01-01T00:00:00Z', price: 9, source: 'import' },
      { at: '2026-02-01T00:00:00Z', price: 11, source: 'manual' },
    ],
    10,
  );
  assert.equal(lower.current, 11);
  assert.equal(lower.lowest, 9);
  assert.equal(lower.at_target, false);

  const empty = pt.computePriceStats([], 10);
  assert.equal(empty.current, null);
  assert.equal(empty.lowest, null);
  assert.equal(empty.at_target, false);
  assert.equal(empty.gap_to_target, null);
  // 目标价非法 → 视为未设置
  assert.equal(pt.computePriceStats([{ at: '2026-01-01T00:00:00Z', price: 5, source: 'manual' }], -1).target_price, null);
  assert.equal(pt.parseOptionalTargetPrice('12.5'), 12.5);
  assert.equal(pt.parseOptionalTargetPrice(''), null);
  assert.equal(pt.parseOptionalTargetPrice(null), null);
  assert.equal(pt.parseOptionalTargetPrice(undefined), null);
});

/* ==========================================================================
 * C-G. 启动应用（临时库）
 * ========================================================================== */
bootstrapAdmin();
app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const m1 = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as { id: string; name: string; role: string };
assert.ok(m1?.id, 'bootstrapAdmin 应创建管理员成员');
const createdM2 = await api('POST', '/api/members', ADMIN_KEY, { name: '成员二', role: 'member' });
assert.equal(createdM2.status, 201, `创建成员二失败：${createdM2.text.slice(0, 200)}`);
const m2 = createdM2.body as { id: string; api_key: string };

const ITEM_ID = 'w-price-1';
const BARCODE = '6901234567890';

await check('心愿条目：/api/wishlist 写入 barcode/price_source/target_price/旧格式 price_history_json', async () => {
  const res = await api('PUT', '/api/wishlist', ADMIN_KEY, {
    id: ITEM_ID,
    title: '降噪蓝牙耳机',
    platform: '京东',
    current_price: 199,
    target_price: 150,
    price_history_json: JSON.stringify([
      { date: '2026-11-01', price: 220 },
      { at: '2026-11-15T00:00:00Z', price: 199, source: 'manual' },
    ]),
    barcode: BARCODE,
    price_source: 'manual',
    status: 'watching',
  });
  assert.ok(res.status === 200 || res.status === 201, `写入心愿条目失败 ${res.status}: ${res.text.slice(0, 300)}`);
  const row = db.prepare('SELECT id, title, barcode, target_price, current_price, price_source, price_history_json FROM wishlist_items WHERE id = ?').get(ITEM_ID) as any;
  assert.ok(row, '条目应落库');
  assert.equal(row.barcode, BARCODE);
  assert.equal(row.target_price, 150);
  assert.equal(row.price_source, 'manual');
  // 新字段应出现在资源读取中
  const list = await api('GET', '/api/wishlist', ADMIN_KEY);
  assert.equal(list.status, 200);
  const found = (list.body.rows ?? []).find((r: any) => r.id === ITEM_ID);
  assert.ok(found, 'GET /api/wishlist 应返回新条目');
  assert.equal(found.barcode, BARCODE);
  assert.equal(found.target_price, 150);
});

await check('价格追踪列表：/api/prices/items 返回当前价/历史最低/目标价状态', async () => {
  const res = await api('GET', '/api/prices/items', ADMIN_KEY);
  assert.equal(res.status, 200, res.text.slice(0, 200));
  assert.ok(Array.isArray(res.body.items));
  const it = res.body.items.find((x: any) => x.id === ITEM_ID);
  assert.ok(it, '应包含刚创建的心愿条目');
  assert.equal(it.current_price, 199);
  assert.equal(it.stats.current, 199);
  assert.equal(it.stats.lowest, 199);
  assert.equal(it.stats.target_price, 150);
  assert.equal(it.stats.at_target, false);
  assert.equal(it.stats.count, 2, '旧格式 2 条价史应被识别');
  assert.equal(it.stats.history.length, 2);
  assert.ok(it.stats.history.every((p: any) => typeof p.at === 'string' && typeof p.price === 'number' && p.source === 'manual'));
});

await check('记录价格：校验价格正数、来源枚举、item 存在性、时间格式', async () => {
  for (const [payload, label] of [
    [{ item_id: ITEM_ID, price: 0 }, 'price=0'],
    [{ item_id: ITEM_ID, price: -9.9 }, 'price<0'],
    [{ item_id: ITEM_ID, price: 'abc' }, 'price=abc'],
    [{ item_id: ITEM_ID, price: 10, source: 'ai' }, 'source=ai'],
    [{ item_id: ITEM_ID, price: 10, at: 'not-a-date' }, 'at 非法'],
    [{ price: 10 }, '缺 item_id 与 barcode'],
    [{ barcode: 'ab', price: 10 }, '条码非法'],
  ] as const) {
    const r = await api('POST', '/api/prices/record', ADMIN_KEY, payload);
    assert.equal(r.status, 400, `${label}: 应 400，实际 ${r.status} ${r.text.slice(0, 160)}`);
  }
  const badItem = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: 'no-such-item', price: 10 });
  assert.equal(badItem.status, 404, '不存在的 item 应 404');
  // 未鉴权
  const unauth = await api('GET', '/api/prices/items');
  assert.equal(unauth.status, 401, '未鉴权应 401');
});

let firstAlertId = '';
await check('目标价提醒：价格 > 目标价不提醒；价格 <= 目标价提醒一次；重复记录不轰炸', async () => {
  const above = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 180, source: 'manual', note: '日常价' });
  assert.equal(above.status, 201, above.text.slice(0, 300));
  assert.equal(above.body.at_target, false);
  assert.equal(above.body.alert_created, false);
  assert.equal(above.body.item.current_price, 180, '当前价应更新为最新 180');
  assert.equal(above.body.item.stats.lowest, 180);
  assert.equal(above.body.item.stats.count, 3);

  const hit = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 149, source: 'scan', note: '门店扫码' });
  assert.equal(hit.status, 201, hit.text.slice(0, 300));
  assert.equal(hit.body.at_target, true);
  assert.equal(hit.body.alert_created, true, '首次达到目标价应产生提醒');
  assert.ok(hit.body.alert?.id, '应返回提醒对象');
  assert.equal(hit.body.alert.price, 149);
  assert.equal(hit.body.alert.target_price, 150);
  assert.ok(String(hit.body.alert.message).includes('149'));
  assert.equal(hit.body.item.current_price, 149);
  assert.equal(hit.body.item.stats.lowest, 149);
  firstAlertId = hit.body.alert.id;

  // 同目标价再次触发：不重复写提醒
  const again = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 140, source: 'screenshot' });
  assert.equal(again.status, 201);
  assert.equal(again.body.at_target, true);
  assert.equal(again.body.alert_created, false, '同商品同目标价不得重复提醒');
  assert.equal(again.body.alert?.id, firstAlertId, '应返回同一条已有提醒');
  assert.equal(again.body.item.stats.lowest, 140, '历史最低继续下降');
  assert.equal(again.body.item.current_price, 140);

  // 非达标价：不改提醒，但当前价/最低价照常更新
  const up = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 160, source: 'import' });
  assert.equal(up.status, 201);
  assert.equal(up.body.at_target, false);
  assert.equal(up.body.alert_created, false);
  assert.equal(up.body.item.current_price, 160, '当前价取时间最新一条（160），不是最低价');
  assert.equal(up.body.item.stats.lowest, 140);

  const alerts = await api('GET', '/api/prices/alerts', ADMIN_KEY);
  assert.equal(alerts.status, 200);
  assert.equal(alerts.body.alerts.length, 1, '只应有 1 条提醒（dedup）');
  assert.equal(alerts.body.unread, 1);
  const unread = await api('GET', '/api/prices/alerts?unread=1', ADMIN_KEY);
  assert.equal(unread.body.alerts.length, 1);
});

await check('目标价提醒：已读后不重复轰炸；修改目标价后新目标可再次提醒', async () => {
  const read = await api('POST', `/api/prices/alerts/${firstAlertId}/read`, ADMIN_KEY);
  assert.equal(read.status, 200, read.text.slice(0, 200));
  assert.ok(read.body.alert.read_at, '应记录已读时间');
  const afterRead = await api('GET', '/api/prices/alerts?unread=1', ADMIN_KEY);
  assert.equal(afterRead.body.alerts.length, 0);
  assert.equal(afterRead.body.unread, 0);

  // 已读后再次达标（同目标价）：仍不新建提醒
  const again = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 145, source: 'manual' });
  assert.equal(again.body.alert_created, false);
  assert.equal(again.body.alert?.id, firstAlertId);
  assert.equal((await api('GET', '/api/prices/alerts', ADMIN_KEY)).body.alerts.length, 1);

  // 修改目标价为 130 → 新 dedup key，可再次提醒
  const patch = await api('PATCH', `/api/prices/items/${ITEM_ID}`, ADMIN_KEY, { target_price: 130 });
  assert.equal(patch.status, 200, patch.text.slice(0, 300));
  assert.equal(patch.body.item.stats.target_price, 130);
  const notYet = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 135, source: 'manual' });
  assert.equal(notYet.body.at_target, false);
  assert.equal(notYet.body.alert_created, false);
  const hit2 = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 128, source: 'manual' });
  assert.equal(hit2.status, 201);
  assert.equal(hit2.body.at_target, true);
  assert.equal(hit2.body.alert_created, true, '目标价变化后应允许再次提醒');
  assert.notEqual(hit2.body.alert?.id, firstAlertId);
  assert.equal((await api('GET', '/api/prices/alerts', ADMIN_KEY)).body.alerts.length, 2);

  // 成员隔离：成员二看不到成员的提醒
  const m2Alerts = await api('GET', '/api/prices/alerts', m2.api_key);
  assert.equal(m2Alerts.status, 200);
  assert.equal(m2Alerts.body.alerts.length, 0);

  // 不改目标价但重复达标：第二次不再新建
  const again2 = await api('POST', '/api/prices/record', ADMIN_KEY, { item_id: ITEM_ID, price: 120, source: 'manual' });
  assert.equal(again2.body.alert_created, false);
  assert.equal((await api('GET', '/api/prices/alerts', ADMIN_KEY)).body.alerts.length, 2);
  assert.equal(again2.body.item.stats.lowest, 120, '历史最低更新为 120');
});

await check('条码查询本地历史：仅当前成员自己的条目；规范化条码', async () => {
  const mine = await api('GET', `/api/prices/barcode/${BARCODE}`, ADMIN_KEY);
  assert.equal(mine.status, 200, mine.text.slice(0, 200));
  assert.equal(mine.body.ok, true);
  assert.equal(mine.body.barcode, BARCODE);
  assert.equal(mine.body.items.length, 1);
  assert.equal(mine.body.items[0].id, ITEM_ID);
  assert.equal(mine.body.current, 120, '当前价 = 最新一条 120');
  assert.equal(mine.body.lowest, 120);
  assert.equal(mine.body.count, mine.body.history.length);
  assert.ok(mine.body.count >= 6, '应包含旧格式 2 条 + 新记录');
  // 历史升序
  const times = mine.body.history.map((p: any) => Date.parse(p.at));
  assert.deepEqual(times, [...times].sort((a, b) => a - b), '按时间升序');
  assert.ok(mine.body.history.every((p: any) => ['manual', 'screenshot', 'scan', 'import'].includes(p.source)));

  const theirs = await api('GET', `/api/prices/barcode/${BARCODE}`, m2.api_key);
  assert.equal(theirs.status, 200);
  assert.equal(theirs.body.items.length, 0, '其他成员查不到别人的条目（价格数据按成员隔离）');
  assert.equal(theirs.body.history.length, 0);
  assert.equal(theirs.body.current, null);
  assert.equal(theirs.body.lowest, null);
  const bad = await api('GET', '/api/prices/barcode/ab', ADMIN_KEY);
  assert.equal(bad.status, 400);
});

await check('按条码记录价格：不带 item_id 时用当前成员的条码匹配条目；成员二无此条码不匹配', async () => {
  const res = await api('POST', '/api/prices/record', ADMIN_KEY, { barcode: '690-1234 567890', price: 155.5, source: 'scan' });
  assert.equal(res.status, 201, res.text.slice(0, 300));
  assert.equal(res.body.item.id, ITEM_ID);
  assert.equal(res.body.record.price, 155.5);
  assert.equal(res.body.record.source, 'scan');
  assert.equal(res.body.record.note, undefined, '未给 note 不应出现该字段');
  assert.equal(res.body.item.current_price, 155.5);
  const m2res = await api('POST', '/api/prices/record', m2.api_key, { barcode: '6901234567890', price: 100 });
  assert.equal(m2res.status, 404, '条码只在本人条目里匹配');
});

await check('删除记录：按 price / index 删除后重算当前价与历史最低；不存在返回 404', async () => {
  // 当前最新是 155.5（scan），最低 120（manual）。先删除 155.5，当前价应回退到次新一条
  const del = await api('DELETE', `/api/prices/items/${ITEM_ID}/history?price=155.5`, ADMIN_KEY);
  assert.equal(del.status, 200, del.text.slice(0, 300));
  assert.equal(del.body.ok, true);
  assert.equal(del.body.removed.length, 1);
  assert.equal(del.body.removed[0].price, 155.5);
  assert.equal(del.body.item.current_price, 120, '删除最新一条后当前价回退为剩余最新 120');
  assert.equal(del.body.item.stats.lowest, 120);

  const notFound = await api('DELETE', `/api/prices/items/${ITEM_ID}/history?price=999`, ADMIN_KEY);
  assert.equal(notFound.status, 404);
  const noMatcher = await api('DELETE', `/api/prices/items/${ITEM_ID}/history`, ADMIN_KEY);
  assert.equal(noMatcher.status, 400);
  const badIndex = await api('DELETE', `/api/prices/items/${ITEM_ID}/history?index=999`, ADMIN_KEY);
  assert.equal(badIndex.status, 404);

  // 按 index=0（最早的旧记录 220）删除，历史最低不变（120），但条数减少
  const before = await api('GET', `/api/prices/items/${ITEM_ID}/history`, ADMIN_KEY);
  assert.equal(before.status, 200);
  const beforeCount = before.body.history.length;
  assert.equal(before.body.history[0].price, 220, '最早一条是旧格式 220');
  const delIdx = await api('DELETE', `/api/prices/items/${ITEM_ID}/history?index=0`, ADMIN_KEY);
  assert.equal(delIdx.status, 200, delIdx.text.slice(0, 200));
  assert.equal(delIdx.body.history.length, beforeCount - 1);
  assert.equal(delIdx.body.item.stats.lowest, 120);
  // 删除历史最低（120）后，最低应重算为剩余最小（128）
  const delLow = await api('DELETE', `/api/prices/items/${ITEM_ID}/history?price=120`, ADMIN_KEY);
  assert.equal(delLow.status, 200, delLow.text.slice(0, 300));
  assert.equal(delLow.body.removed[0].price, 120);
  assert.equal(delLow.body.item.stats.lowest, 128, '删除最低价记录后历史最低重算为 128');
  assert.equal(delLow.body.item.current_price, 128, '剩余最新一条是 128');
});

const LEGACY_ID = 'w-price-legacy';

await check('旧价史落库迁移：/api/prices/migrate-history 规范化并幂等', async () => {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO wishlist_items (id, owner_id, title, current_price, target_price, price_history_json, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(LEGACY_ID, m1.id, '旧数据-机械键盘', 299, 250, '[{"date":"2026-10-01","price":"329"},{"date":"2026-11-11","price":299}]', ts, ts);
  const r1 = await api('POST', '/api/prices/migrate-history', ADMIN_KEY);
  assert.equal(r1.status, 200, r1.text.slice(0, 200));
  assert.equal(r1.body.ok, true);
  assert.ok(r1.body.updated >= 1, `应至少迁移 1 条，实际 ${r1.body.updated}`);
  const row = db.prepare('SELECT price_history_json, price_source FROM wishlist_items WHERE id = ?').get(LEGACY_ID) as any;
  const arr = JSON.parse(row.price_history_json);
  assert.equal(arr.length, 2);
  assert.deepEqual(arr.map((p: any) => p.price), [329, 299]);
  for (const p of arr) {
    assert.deepEqual(Object.keys(p).sort(), ['at', 'price', 'source']);
    assert.equal(p.source, 'manual');
    assert.ok(!Number.isNaN(Date.parse(p.at)));
  }
  assert.equal(row.price_source, 'manual', '空 price_source 用最新一条来源回填');
  const r2 = await api('POST', '/api/prices/migrate-history', ADMIN_KEY);
  assert.equal(r2.body.updated, 0, '再次迁移应为 0（幂等）');
  const detail = await api('GET', `/api/prices/items/${LEGACY_ID}`, ADMIN_KEY);
  assert.equal(detail.status, 200);
  assert.equal(detail.body.item.stats.current, 299);
  assert.equal(detail.body.item.stats.lowest, 299);
  assert.equal(detail.body.item.stats.target_price, 250);
});

await check('PATCH /api/prices/items/:id：设置条码/目标价/清空目标价；非法值拒绝', async () => {
  const p = await api('PATCH', `/api/prices/items/${LEGACY_ID}`, ADMIN_KEY, { barcode: '6900000000017', target_price: 240.5 });
  assert.equal(p.status, 200, p.text.slice(0, 250));
  assert.equal(p.body.item.barcode, '6900000000017');
  assert.equal(p.body.item.stats.target_price, 240.5);
  const bad = await api('PATCH', `/api/prices/items/${LEGACY_ID}`, ADMIN_KEY, { target_price: -1 });
  assert.equal(bad.status, 400);
  const badBc = await api('PATCH', `/api/prices/items/${LEGACY_ID}`, ADMIN_KEY, { barcode: 'x' });
  assert.equal(badBc.status, 400);
  const cleared = await api('PATCH', `/api/prices/items/${LEGACY_ID}`, ADMIN_KEY, { clear_target: true });
  assert.equal(cleared.status, 200, cleared.text.slice(0, 250));
  assert.equal(cleared.body.item.stats.target_price, null);
  const other = await api('PATCH', `/api/prices/items/${LEGACY_ID}`, m2.api_key, { target_price: 1 });
  assert.equal(other.status, 404, '不能改别人的条目');
});

/* ==========================================================================
 * E. 油价多源 + 静态兜底 + 调价日估算
 * ========================================================================== */
const NOW = new Date('2026-12-20T04:00:00.000Z'); // 上海 2026-12-20 12:00

await check('调价窗口估算：默认 10 个工作日（2026-12-11 起 → 12-25 生效，12-24 24 时开窗），明示估算', () => {
  const p = oil.estimateNextOilAdjust(NOW);
  assert.equal(p.next_adjust_date, '2026-12-25');
  assert.equal(p.window_date, '2026-12-24');
  assert.equal(p.days_until, 5);
  assert.equal(p.source, 'estimated');
  assert.equal(p.estimate, true, '必须标明是估算');
  assert.match(p.rule, /10 个工作日/);
  assert.match(p.note, /估算/);
  assert.match(p.note, /非官方/);
  assert.equal(p.effective_at_iso, '2026-12-25T00:00:00+08:00');

  // 可配置：间隔工作日 + 起点 + 节假日
  const cfg = oil.estimateNextOilAdjust(NOW, { intervalWorkdays: 5, anchorDate: '2026-12-18' });
  assert.equal(cfg.next_adjust_date, '2026-12-25', '锚点 12-18(周五) 后第 5 个工作日 = 12-25');
  assert.match(cfg.rule, /5 个工作日/);
  const hol = oil.estimateNextOilAdjust(NOW, { intervalWorkdays: 5, anchorDate: '2026-12-18', holidays: ['2026-12-25'] });
  assert.equal(hol.next_adjust_date, '2026-12-28', '配置节假日 12-25 应跳过至 12-28');
  // 已知窗口优先
  const known = oil.estimateNextOilAdjust(NOW, { knownWindows: ['2026-12-31', '2027-01-15'] });
  assert.equal(known.next_adjust_date, '2026-12-31');
  assert.equal(known.source, 'known');
  assert.equal(known.estimate, false, '配置的已知窗口不算估算');
  // 配置的已知窗口优先于来源页面提示；未配置已知窗口时用提示（仍属提示，estimate=true）
  const knownWins = oil.estimateNextOilAdjust(NOW, { hintEffectiveDate: '2026-12-26', knownWindows: ['2027-02-01'] });
  assert.equal(knownWins.next_adjust_date, '2027-02-01', '已配置的已知窗口优先于页面提示');
  assert.equal(knownWins.source, 'known');
  const hint = oil.estimateNextOilAdjust(NOW, { hintEffectiveDate: '2026-12-26' });
  assert.equal(hint.next_adjust_date, '2026-12-26');
  assert.equal(hint.source, 'hint');
  assert.equal(hint.estimate, true);
  assert.match(hint.note, /非官方/);
  // 过期的提示忽略，回到估算
  const expired = oil.estimateNextOilAdjust(NOW, { hintEffectiveDate: '2026-12-01' });
  assert.equal(expired.source, 'estimated');
  assert.equal(expired.next_adjust_date, '2026-12-25');
  // 时区：上海 12-25 00:05 已过生效日 → 下一窗口顺延
  const after = oil.estimateNextOilAdjust(new Date('2026-12-24T16:05:00.000Z'));
  assert.equal(after.source, 'estimated');
  assert.ok(after.next_adjust_date && after.next_adjust_date > '2026-12-25', `跨过 12-25 后应顺延到下一窗口，实际 ${after.next_adjust_date}`);
});

/** 构造奇游风格页面（GBK 字节在真实链路已由 check-briefing 覆盖，这里用 UTF-8 mock） */
function qiyouHtml(province = '四川', grade92 = '8.11'): string {
  return `<!doctype html><html><head><title>${province}油价</title></head><body>
  <h2>${province}今日油价</h2>
  <p>单位：元/升（最高零售价，仅供参考）</p>
  <p>92#汽油 ${grade92}元/升</p><p>95#汽油 8.67元/升</p><p>98#汽油 9.89元/升</p><p>0#柴油 7.73元/升</p>
  <p>下次油价12月24日24时调整，预计下调，预测仅供参考。</p></body></html>`;
}
const YOUJIACHA_HTML = `<!doctype html><html><body><h1>四川省油价</h1>
  <span>更新时间：<strong id="updateTime">2026-12-11 17:35</strong></span>
  <p>下次调价：<strong>12月24日</strong>（24时开启）</p>
  <table class="price-table"><thead><tr><th>地区</th><th>92号汽油</th><th>95号汽油</th><th>98号汽油</th><th>0号柴油</th></tr></thead>
  <tbody id="historyBody"><tr><td class="region">2026-12-11</td><td>8.11</td><td>8.67</td><td>9.89</td><td>7.73</td></tr>
  <tr><td class="region">2026-11-24</td><td>8.2</td><td>8.76</td><td>9.98</td><td>7.82</td></tr></tbody></table></body></html>`;
const XIAOXIONG_HTML = `<!doctype html><html><head><title>四川省油价_2026年12月20日</title></head><body>
  <p>下次调价：12-25</p>
  <table class="price-table"><thead><tr><th>地区</th><th>92#(93)</th><th>95#(97)</th><th>0#柴油</th></tr></thead>
  <tbody><tr><td class="region-name"><a href="/fprice/proilprice.php?province=四川省">四川省</a></td><td class="price-val">8.11</td><td class="price-val">8.67</td><td class="price-val">7.73</td></tr></tbody></table></body></html>`;

await check('油价多源：奇游成功时不触达后续源；原始来源/名称/live 标记随结果返回', async () => {
  const requested: string[] = [];
  const deps = {
    fetchBuffer: async (url: string) => {
      requested.push(url);
      return { bytes: new TextEncoder().encode(qiyouHtml()), contentType: 'text/html; charset=utf-8' };
    },
    fetchText: async (url: string) => {
      requested.push(url);
      throw new Error('后续源不应被调用');
    },
  };
  const region = { province: '四川', slug: 'sichuan' };
  const res = await oil.fetchOilPriceWithFallback(region, deps, {}, NOW);
  assert.equal(res.source_name, 'qiyoujiage');
  assert.equal(res.source_label, '奇游油价网');
  assert.equal(res.source_kind, 'live');
  assert.equal(res.stale, false);
  assert.equal(res.fallback, false);
  assert.equal(res.source, 'http://www.qiyoujiage.com/sichuan.shtml');
  assert.equal(requested.length, 1, '首选成功不应调用后续源');
  assert.equal(res.attempts.length, 1);
  assert.equal(res.attempts[0]!.ok, true);
  assert.equal(res.updated_at, NOW.toISOString());
  assert.equal(res.next_adjust_hint, '2026-12-25', '奇游页面「下次油价12月24日24时」→ 12-25 生效');

  const info = parseOilPrice(res, { province: '四川', city: '成都' }, undefined, NOW);
  assert.equal(info.oil_source, 'qiyoujiage');
  assert.equal(info.oil_source_label, '奇游油价网');
  assert.equal(info.oil_source_kind, 'live');
  assert.equal(info.oil_stale, false);
  assert.equal(info.oil_fallback, false);
  assert.equal(info.oil_updated_at, NOW.toISOString());
  assert.equal(info.oil_fetched_at, NOW.toISOString());
  assert.equal(info.adjust_date, '2026-12-25');
  assert.equal(info.adjust_window_date, '2026-12-24');
  assert.equal(info.adjust_source, 'hint', '页面提示优先于规则估算');
  assert.equal(info.adjust_estimate, true);
  assert.match(String(info.adjust_note), /非官方/);
  assert.equal(info.prices['92'], '8.11元/升');
  assert.equal(info.prices['95'], '8.67元/升');
  assert.equal(info.prices['98'], '9.89元/升');
  assert.equal(info.prices['0'], '7.73元/升');
  assert.ok(!info.summary.includes('非实时'), '实时源成功时不应标非实时');
});

await check('油价多源：奇游失败 → 油价查成功（表头映射解析 92/95/98/0、更新时间、下次调价提示）', async () => {
  const calls: string[] = [];
  const deps = {
    fetchBuffer: async (url: string) => {
      calls.push(`buf:${url}`);
      throw new Error('qiyoujiage 502');
    },
    fetchText: async (url: string) => {
      calls.push(`txt:${url}`);
      return YOUJIACHA_HTML;
    },
  };
  const region = { province: '四川', slug: 'sichuan' };
  const res = await oil.fetchOilPriceWithFallback(region, deps, {}, NOW);
  assert.equal(calls.length, 2, '奇游失败后应只再调用油价查');
  assert.equal(calls[0], 'buf:http://www.qiyoujiage.com/sichuan.shtml');
  assert.equal(calls[1], 'txt:https://www.youjiacha.com/youjia/sichuan/');
  assert.equal(res.source_name, 'youjiacha');
  assert.equal(res.source_kind, 'live');
  assert.equal(res.stale, false);
  assert.equal(res.updated_at, '2026-12-11T17:35:00+08:00');
  assert.equal(res.next_adjust_hint, '2026-12-25', '油价查「下次调价 12月24日」= 窗口日，24 时开启 → 12-25 生效');
  assert.equal(res.next_adjust_cue, '12月24日24时');
  assert.equal(res.attempts.length, 2);
  assert.equal(res.attempts[0]!.ok, false);
  assert.match(String(res.attempts[0]!.error), /qiyoujiage 502/);
  assert.equal(res.attempts[1]!.ok, true);
  assert.ok(res.rawText.includes('92#汽油 8.11元/升'));
  assert.ok(res.rawText.includes('95#汽油 8.67元/升'));
  assert.ok(res.rawText.includes('98#汽油 9.89元/升'));
  assert.ok(res.rawText.includes('0#柴油 7.73元/升'));

  const info = parseOilPrice(res, { province: '四川' }, undefined, NOW);
  assert.equal(info.oil_source, 'youjiacha');
  assert.equal(info.oil_source_label, '油价查');
  assert.deepEqual(info.items.map((i) => i.price), [8.11, 8.67, 9.89, 7.73]);
  assert.equal(info.adjust_date, '2026-12-25');
  assert.equal(info.adjust_source, 'hint');
  assert.equal(info.next_adjust, '12月24日24时', '兼容字段 next_adjust 由来源提示回填');
  assert.equal(info.oil_stale, false);
});

await check('油价多源：奇游+油价查失败 → 小熊油耗成功（92/95/0，无 98 不编造）', async () => {
  const calls: string[] = [];
  const deps = {
    fetchBuffer: async (url: string) => {
      calls.push(`buf:${url}`);
      throw new Error('qiyoujiage 超时');
    },
    fetchText: async (url: string) => {
      calls.push(`txt:${url}`);
      if (url.includes('youjiacha.com')) throw new Error('youjiacha 503');
      return XIAOXIONG_HTML;
    },
  };
  const res = await oil.fetchOilPriceWithFallback({ province: '四川', slug: 'sichuan' }, deps, {}, NOW);
  assert.equal(calls.length, 3, '应依次尝试三个实时源');
  assert.equal(res.source_name, 'xiaoxiongyouhao');
  assert.equal(res.source_label, '小熊油耗');
  assert.equal(res.source_kind, 'live');
  assert.equal(res.stale, false);
  assert.equal(res.updated_at, '2026-12-20T00:00:00+08:00');
  assert.equal(res.next_adjust_hint, '2026-12-25');
  assert.deepEqual(res.attempts.map((a) => [a.name, a.ok]), [['qiyoujiage', false], ['youjiacha', false], ['xiaoxiongyouhao', true]]);
  assert.ok(res.rawText.includes('92#汽油 8.11元/升'));
  assert.ok(res.rawText.includes('95#汽油 8.67元/升'));
  assert.ok(res.rawText.includes('0#柴油 7.73元/升'));
  assert.ok(res.rawText.includes('98号汽油报价'));

  const info = parseOilPrice(res, { province: '四川' }, undefined, NOW);
  assert.deepEqual(info.items.map((i) => i.price), [8.11, 8.67, null, 7.73], '98 号该源未提供 → null，绝不编造');
  assert.equal(info.prices['98'], '');
  assert.equal(info.oil_source, 'xiaoxiongyouhao');
  assert.equal(info.adjust_date, '2026-12-25');
  assert.equal(info.adjust_source, 'hint');
  assert.equal(info.summary.includes('暂无'), true, '缺失标号在摘要中明示暂无');
});

await check('油价多源：全部实时源失败 → 静态兜底 source=static / stale=true / 数据截至 2026-12-11，不伪装实时', async () => {
  const calls: string[] = [];
  const deps = {
    fetchBuffer: async (url: string) => {
      calls.push(url);
      throw new Error('getaddrinfo ENOTFOUND www.qiyoujiage.com');
    },
    fetchText: async (url: string) => {
      calls.push(url);
      throw new Error('timeout 8000ms');
    },
  };
  const res = await oil.fetchOilPriceWithFallback({ province: '四川', slug: 'sichuan' }, deps, {}, NOW);
  assert.equal(calls.length, 3, '三个实时源都应被尝试');
  assert.equal(res.source_name, 'static');
  assert.equal(res.source, 'static');
  assert.equal(res.source_kind, 'static');
  assert.equal(res.stale, true);
  assert.equal(res.fallback, true);
  assert.equal(res.source_label, '内置兜底参考价（非实时）');
  assert.equal(res.updated_at, '2026-12-11T00:00:00+08:00');
  assert.equal(res.fetched_at, NOW.toISOString());
  assert.equal(res.attempts.length, 3);
  assert.ok(res.attempts.every((a) => a.ok === false && a.error));
  assert.ok(res.rawText.includes('非实时'));
  assert.ok(res.rawText.includes('数据截至 2026-12-11'));

  const info = parseOilPrice(res, { province: '四川', city: '成都' }, undefined, NOW);
  assert.equal(info.oil_source, 'static');
  assert.equal(info.oil_source_kind, 'static');
  assert.equal(info.oil_source_label, '内置兜底参考价（非实时）');
  assert.equal(info.oil_stale, true);
  assert.equal(info.oil_fallback, true);
  assert.equal(info.oil_updated_at, '2026-12-11T00:00:00+08:00');
  assert.equal(info.oil_fetched_at, NOW.toISOString());
  assert.equal(info.source, 'static', '兼容字段 source 也应为 static，便于旧前端区分');
  assert.deepEqual(info.items.map((i) => i.price), [8.11, 8.67, 9.89, 7.73], '兜底仍给出该省静态参考价（四川）');
  assert.match(info.summary, /非实时/);
  assert.match(info.summary, /内置兜底/);
  assert.match(info.summary, /2026-12-11/);
  assert.notEqual(info.status, 'forecast', '静态兜底不冒充调价预测');
  assert.equal(info.is_rising, false);
  assert.equal(info.adjust_source, 'estimated', '兜底时调价日仍给出估算');
  assert.equal(info.adjust_estimate, true);
  assert.equal(info.adjust_date, '2026-12-25');
  assert.match(String(info.adjust_note), /非官方/);
  assert.ok(info.summary.length <= 150, `summary 长度应 ≤150，实际 ${info.summary.length}`);

  // 另一省份静态兜底读的是该省的表（不拿四川价冒充）
  const bj = parseOilPrice(oil.buildStaticOilFallback('北京', [], NOW), { province: '北京' }, undefined, NOW);
  assert.deepEqual(bj.items.map((i) => i.price), [8.02, 8.54, 10.04, 7.74]);
  assert.equal(bj.oil_stale, true);

  // allowStatic=false 时全部失败直接抛最后错误
  await assert.rejects(() => oil.fetchOilPriceWithFallback({ province: '四川', slug: 'sichuan' }, deps, { allowStatic: false }, NOW), /timeout 8000ms/);

  // 未识别的省份名 → 用全国参考也不谎称具体省价（region 仍是请求省）
  const unknown = oil.buildStaticOilFallback('不存在省', [], NOW);
  assert.equal(unknown.stale, true);
  assert.ok(unknown.rawText.includes('全国参考'));
});

await check('油价兼容：旧调用/旧 mock（无 v1.6 元信息）parseOilPrice 仍正常，字段确定不为 undefined', () => {
  const legacyRaw = {
    province: '四川',
    rawText: '四川 92#汽油 8.11元/升、95#汽油 8.67元/升、98#汽油 9.89元/升、0#柴油 7.73元/升。下次油价12月24日24时调整，预计下调330元/吨。',
    source: 'http://www.qiyoujiage.com/sichuan.shtml',
    isNational: false,
  };
  const info = parseOilPrice(legacyRaw as any, { province: '四川' }, undefined, NOW);
  assert.equal(info.prices['92'], '8.11元/升');
  assert.equal(info.status, 'forecast');
  assert.equal(info.oil_source, null, '旧 mock 未提供来源名 → null（不编造）');
  assert.equal(info.oil_source_kind, 'live', '旧 mock 的 source 是 http 地址 → 视为实时源');
  assert.equal(info.oil_stale, false);
  assert.equal(info.oil_fallback, false);
  assert.equal(info.oil_updated_at, null);
  assert.equal(info.adjust_estimate, true, '旧数据也给出调价估算提示');
  assert.equal(info.adjust_date, '2026-12-25');
  assert.ok(typeof info.adjust_note === 'string' && info.adjust_note.length > 0);
  // 无油价数据时字段仍为确定形状
  const none = parseOilPrice(null, { province: '四川' }, undefined, NOW);
  assert.equal(none.oil_stale, false);
  assert.equal(none.adjust_date, null);
  assert.equal(none.adjust_estimate, false);
  assert.equal(none.oil_source, null);
  // 地区未识别错误的 raw：不估算调价窗口
  const errInfo = parseOilPrice({ province: '', rawText: '', source: '', error: '无法识别的地区' }, { province: '火星' }, undefined, NOW);
  assert.equal(errInfo.adjust_date, null);
  assert.match(errInfo.summary, /未获取到/);
});

/* ==========================================================================
 * F. 天气服务端缓存
 * ========================================================================== */
await check('天气缓存：按城市 key 命中 TTL；不同城市互不串；刷新成功覆盖', async () => {
  assert.equal(buildWeatherCacheKey({ city: '成都', province: '四川省' }), '四川省/成都');
  assert.equal(buildWeatherCacheKey({ city: ' 成都 ', province: ' 四川省 ' }), '四川省/成都');
  assert.equal(buildWeatherCacheKey({ city: 'Chengdu' }), 'chengdu');

  let nowMs = Date.parse('2026-12-20T02:00:00.000Z');
  let calls = 0;
  const cache = new WeatherCache({
    ttlMs: 10 * 60 * 1000,
    maxStaleMs: 6 * 60 * 60 * 1000,
    now: () => nowMs,
    fetcher: async (city, opts) => {
      calls += 1;
      return { city: `${opts.province ?? ''}${city}`, tempC: String(10 + calls), desc: '晴', source: 'open-meteo', degraded: false } as any;
    },
  });
  const q = { city: '成都', province: '四川省' };
  const a = await cache.get(q);
  assert.equal(a.ok, true);
  assert.equal(a.cached, false);
  assert.equal(a.stale, false);
  assert.equal(a.error, null);
  assert.equal(calls, 1);
  assert.equal(a.weather?.tempC, '11');
  assert.equal(a.source, 'open-meteo');
  assert.equal(a.fetched_at, new Date(nowMs).toISOString());
  assert.equal(a.expires_at, new Date(nowMs + 10 * 60 * 1000).toISOString());
  const k = a.key;

  // 同城（规范化后 key 相同）TTL 内命中，不再打上游
  const b = await cache.get({ city: ' 成都 ', province: '四川省' });
  assert.equal(b.ok, true);
  assert.equal(b.cached, true);
  assert.equal(b.stale, false);
  assert.equal(calls, 1, 'TTL 内不得重复调用上游');
  assert.equal(b.weather?.tempC, '11');
  assert.equal(b.key, k);

  // 另城独立 key
  const other = await cache.get({ city: '重庆' });
  assert.equal(other.key, '重庆');
  assert.notEqual(other.key, k);
  assert.equal(calls, 2);
  assert.equal(other.weather?.tempC, '12');

  // 成都 9 分钟后仍在 TTL 内
  nowMs += 9 * 60 * 1000;
  const c = await cache.get(q);
  assert.equal(c.cached, true);
  assert.equal(calls, 2);

  // 过期后刷新成功 → cached=false, stale=false, 新值新时间
  nowMs += 2 * 60 * 1000;
  const refreshedAt = nowMs;
  const d = await cache.get(q);
  assert.equal(d.ok, true);
  assert.equal(d.cached, false);
  assert.equal(d.stale, false);
  assert.equal(calls, 3);
  assert.equal(d.weather?.tempC, '13');
  assert.equal(d.fetched_at, new Date(refreshedAt).toISOString());

  // refresh=true 跳过新鲜缓存强制刷新
  const forced = await cache.get(q, { refresh: true });
  assert.equal(forced.cached, false);
  assert.equal(calls, 4);

  // 空城市
  const empty = await cache.get({ city: '   ' });
  assert.equal(empty.ok, false);
  assert.equal(empty.weather, null);
  assert.ok(empty.error);
});

await check('天气缓存：TTL 过期后上游失败 → 不覆盖旧缓存，返回旧值 stale=true + 旧抓取时间；超上限不再展示', async () => {
  let nowMs = Date.parse('2026-12-20T02:00:00.000Z');
  let calls = 0;
  let fail = false;
  const cache = new WeatherCache({
    ttlMs: 10 * 60 * 1000,
    maxStaleMs: 6 * 60 * 60 * 1000,
    now: () => nowMs,
    fetcher: async (city) => {
      calls += 1;
      if (fail) throw new Error('upstream down');
      return { city, tempC: '18', desc: '多云', source: 'wttr.in', degraded: true } as any;
    },
  });
  const q = { city: '成都', province: '四川省' };
  const first = await cache.get(q);
  assert.equal(first.ok, true);
  assert.equal(first.stale, false);
  assert.equal(first.source, 'wttr.in');
  assert.equal(first.degraded, true);
  const firstFetchedAt = first.fetched_at;
  const firstKey = first.key;

  // 过期 + 上游失败
  fail = true;
  nowMs += 11 * 60 * 1000;
  const stale = await cache.get(q);
  assert.equal(stale.ok, true, '旧缓存仍可用');
  assert.equal(stale.cached, true);
  assert.equal(stale.stale, true, '刷新失败必须标 stale');
  assert.equal(stale.weather?.tempC, '18', '返回旧值，不被失败覆盖');
  assert.equal(stale.fetched_at, firstFetchedAt, '保留旧数据抓取时间（不是本次失败时间）');
  assert.equal(stale.expires_at, first.expires_at, '旧过期时间不变');
  assert.match(String(stale.error), /upstream down/);
  assert.equal(cache.peek(firstKey)?.weather.tempC, '18', '旧缓存未被覆盖/删除');
  assert.equal(cache.size, 1, '缓存条数不变');
  assert.equal(calls, 2, '失败后过期窗口内再次请求会重试上游');

  // 再次请求仍失败（在可接受陈旧期内）：依旧返回旧值 stale=true
  nowMs += 60 * 1000;
  const stale2 = await cache.get(q);
  assert.equal(stale2.ok, true);
  assert.equal(stale2.stale, true);
  assert.equal(stale2.weather?.tempC, '18');
  assert.equal(calls, 3);

  // 上游仍失败，但已超过 maxStaleMs（6h）→ 不再展示旧数据
  nowMs += 6 * 60 * 60 * 1000;
  const tooOld = await cache.get(q);
  assert.equal(tooOld.ok, false);
  assert.equal(tooOld.weather, null, '超过可接受陈旧上限不得再拿旧天气冒充当前');
  assert.equal(tooOld.stale, true);
  assert.equal(tooOld.error !== null, true);
  assert.equal(cache.peek(firstKey)?.weather.tempC, '18', '底层旧条目仍未被失败覆盖');

  // 无任何旧缓存且上游失败
  const never = await cache.get({ city: '拉萨' });
  assert.equal(never.ok, false);
  assert.equal(never.cached, false);
  assert.equal(never.stale, false);
  assert.equal(never.weather, null);
  assert.match(String(never.error), /upstream down/);
  assert.equal(never.fetched_at, null);

  // 上游恢复后刷新成功 → 新值覆盖旧值，stale=false
  fail = false;
  const recovered = await cache.get(q);
  assert.equal(recovered.ok, true);
  assert.equal(recovered.cached, false);
  assert.equal(recovered.stale, false);
  assert.equal(recovered.weather?.tempC, '18');
  assert.equal(recovered.fetched_at, new Date(nowMs).toISOString());
  assert.notEqual(recovered.fetched_at, firstFetchedAt);
});

await check('天气缓存：同 key 并发请求合并为一次上游调用（single-flight）', async () => {
  let calls = 0;
  const cache = new WeatherCache({
    ttlMs: 60_000,
    fetcher: async (city) => {
      calls += 1;
      await new Promise((r) => setTimeout(r, 30));
      return { city, tempC: '20', desc: '晴', source: 'open-meteo' } as any;
    },
  });
  const [a, b, c] = await Promise.all([cache.get({ city: '成都' }), cache.get({ city: '成都' }), cache.get({ city: '成都' })]);
  assert.equal(calls, 1, '并发同 key 应只调用一次上游');
  assert.equal(a.weather?.tempC, '20');
  assert.equal(b.weather?.tempC, '20');
  assert.equal(c.weather?.tempC, '20');
  assert.equal(a.key, b.key);
  assert.equal(cache.size, 1);
  // 空结果/无温度且无描述 → 视为失败不写缓存
  const emptyCache = new WeatherCache({ fetcher: async (city) => ({ city }) as any });
  const r = await emptyCache.get({ city: '成都' });
  assert.equal(r.ok, false);
  assert.equal(emptyCache.size, 0);
});

await check('GET /api/weather：服务端缓存优先 + 兼容扁平字段 + 失败返回 stale 旧缓存；不泄露任何 key', async () => {
  let nowMs = Date.parse('2026-12-20T02:00:00.000Z');
  let calls = 0;
  let fail = false;
  setWeatherCacheForTest(
    new WeatherCache({
      ttlMs: 10 * 60 * 1000,
      maxStaleMs: 6 * 60 * 60 * 1000,
      now: () => nowMs,
      fetcher: async (city, opts) => {
        calls += 1;
        if (fail) throw new Error('open-meteo timeout');
        return {
          city: `${opts.province ?? ''}${city}`,
          tempC: '15',
          feelsLikeC: '14',
          desc: '晴',
          humidity: '60',
          windKmph: '8',
          rainChance: '10',
          source: 'open-meteo',
          degraded: false,
          fetched_at: new Date(nowMs).toISOString(),
        } as any;
      },
    }),
  );
  const r1 = await api('GET', '/api/weather?city=成都&province=四川省', ADMIN_KEY);
  assert.equal(r1.status, 200, r1.text.slice(0, 300));
  assert.equal(r1.body.ok, true);
  assert.equal(r1.body.cached, false);
  assert.equal(r1.body.stale, false);
  assert.equal(r1.body.key, '四川省/成都');
  assert.equal(r1.body.weather.tempC, '15');
  assert.equal(r1.body.tempC, '15', '兼容旧客户端直连解析的扁平字段');
  assert.equal(r1.body.desc, '晴');
  assert.equal(r1.body.source, 'open-meteo');
  assert.equal(r1.body.degraded, false);
  assert.equal(calls, 1);

  // 第二次（TTL 内）：不再打上游
  const r2 = await api('GET', '/api/weather?city=成都&province=四川省', ADMIN_KEY);
  assert.equal(r2.status, 200);
  assert.equal(r2.body.cached, true);
  assert.equal(r2.body.stale, false);
  assert.equal(calls, 1, 'TTL 内命中缓存不应调用上游');

  // 过期 + 上游失败 → 旧数据 stale=true
  fail = true;
  nowMs += 11 * 60 * 1000;
  const r3 = await api('GET', '/api/weather?city=成都&province=四川省', ADMIN_KEY);
  assert.equal(r3.status, 200);
  assert.equal(r3.body.ok, true);
  assert.equal(r3.body.cached, true);
  assert.equal(r3.body.stale, true);
  assert.equal(r3.body.weather.tempC, '15', '失败时返回旧缓存');
  assert.equal(r3.body.tempC, '15');
  assert.equal(calls, 2);
  assert.match(String(r3.body.error), /timeout/);

  // 参数校验
  const noCity = await api('GET', '/api/weather', ADMIN_KEY);
  assert.equal(noCity.status, 200);
  assert.equal(noCity.body.ok, false);
  assert.equal(noCity.body.weather, null);
  const badRefresh = await api('GET', '/api/weather?city=成都&refresh=maybe', ADMIN_KEY);
  assert.equal(badRefresh.status, 400);
  const unauth = await api('GET', '/api/weather?city=成都');
  assert.equal(unauth.status, 401, '天气缓存路由要求鉴权');

  // 不泄露 key：响应中不应出现任何上游密钥/服务端密钥字样
  const textAll = [r1.text, r2.text, r3.text, noCity.text].join('\n').toLowerCase();
  for (const banned of ['api_key', 'apikey', 'secret', 'admin-key-for-prices-check', 'open-meteo.com', 'wttr.in/']) {
    assert.ok(!textAll.includes(banned), `响应不应包含 ${banned}`);
  }
  setWeatherCacheForTest(null);
});

/* ==========================================================================
 * 收尾
 * ========================================================================== */
try {
  await app.close();
} catch {
  /* ignore */
}
closeDb();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* ignore */
}

console.log(`\n合计：${passed} 通过 / ${failures.length} 失败`);
if (failures.length > 0) {
  console.error(failures.join('\n'));
  process.exit(1);
}
