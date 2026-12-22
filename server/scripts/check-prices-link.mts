/* eslint-disable no-console */
/**
 * LifeOS v1.8.1 — 链接追价 + 单号查快递离线验收脚本（临时 SQLite + mock fetch，不读写真实库、不访问外网）
 *
 * 覆盖：
 *  1. 迁移后 schema 列：wishlist_items.product_url/image_url、packages.phone_tail/pickup_code/pickup_station、
 *     ai_messages.reasoning_content、member_quotas 表；resources 白名单包含新字段且可见性不变。
 *  2. POST /api/prices/parse-link：淘宝/京东/拼多多/抖音/闲鱼分享文案解析 + 无 URL 文案优雅降级 + 空文案 400。
 *  3. PATCH /api/prices/items/:id 接受并回显 product_url/image_url（含 null 清空）；GET items/:id 含新列。
 *  4. POST /api/packages/parse-sms：菜鸟驿站 / 丰巢取件短信提取单号 + 公司 + 取件码 + 驿站。
 *  5. POST /api/packages/track：phone_tail 透传 kuaidi100（phone 参数）并计入缓存键；持久化 carrier/status/
 *     phone_tail/pickup_code/pickup_station 到 packages。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type Json = Record<string, any>;

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-prices-link-'));
const dataDir = join(tmpDir, 'data');
process.env['DB_PATH'] = join(dataDir, 'prices.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'check-prices-link-admin-key-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
process.env['LIFEOS_BACKUP_DIR'] = join(tmpDir, 'backups');
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const kuaidiRequests: string[] = [];
globalThis.fetch = (async (input: RequestInfo | URL) => {
  const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
  if (url.includes('kuaidi100.com/autonumber')) {
    kuaidiRequests.push(url);
    return new Response(JSON.stringify({ auto: [{ comCode: 'shunfeng' }] }), {
      status: 200,
      headers: { 'content-type': 'application/json' },
    });
  }
  if (url.includes('kuaidi100.com/query')) {
    kuaidiRequests.push(url);
    return new Response(
      JSON.stringify({
        state: '1',
        data: [{ ftime: '2026-12-20 10:00:00', context: '已到达阳光花园驿站，请凭取件码 12-3-4567 取件' }],
      }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    );
  }
  throw new Error('offline-check: 不应访问外部网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb, getDb } = await import('../src/db/index.js');
const { RESOURCES } = await import('../src/lib/resources.js');

bootstrapAdmin();
const app = await buildApp();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const HEADERS = { 'x-api-key': ADMIN_KEY, 'content-type': 'application/json' };

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
async function parseLink(text: string) {
  const res = await app.inject({ method: 'POST', url: '/api/prices/parse-link', headers: HEADERS, payload: { text } });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

// ===========================================================================
section('1. 迁移后的 schema 列与 resources 白名单');
await check('wishlist_items 新增 product_url/image_url；packages 新增 phone_tail/pickup_code/pickup_station', () => {
  const db = getDb();
  const cols = (table: string) =>
    (db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>).map((c) => c.name);
  const wish = cols('wishlist_items');
  assert.ok(wish.includes('product_url'), 'wishlist_items.product_url 应存在');
  assert.ok(wish.includes('image_url'), 'wishlist_items.image_url 应存在');
  const pkg = cols('packages');
  assert.ok(pkg.includes('phone_tail'), 'packages.phone_tail 应存在');
  assert.ok(pkg.includes('pickup_code'), 'packages.pickup_code 应存在');
  assert.ok(pkg.includes('pickup_station'), 'packages.pickup_station 应存在');
  const msgs = cols('ai_messages');
  assert.ok(msgs.includes('reasoning_content'), 'ai_messages.reasoning_content 应存在');
  const quotas = db
    .prepare(`SELECT name FROM sqlite_master WHERE type='table' AND name='member_quotas'`)
    .get() as { name?: string } | undefined;
  assert.equal(quotas?.name, 'member_quotas');
});
await check('resources 白名单包含新字段且可见性不变（wishlist/packages 仍为 private）', () => {
  const wish = RESOURCES.find((r) => r.path === 'wishlist')!;
  const pkg = RESOURCES.find((r) => r.path === 'packages')!;
  assert.equal(wish.visibility, 'private');
  assert.equal(pkg.visibility, 'private');
  assert.ok(wish.fields.includes('product_url') && wish.fields.includes('image_url'));
  assert.ok(pkg.fields.includes('phone_tail') && pkg.fields.includes('pickup_code') && pkg.fields.includes('pickup_station'));
});

// ===========================================================================
section('2. POST /api/prices/parse-link：分享文案解析（不联网，强反爬平台直接降级）');
await check('淘宝分享文案 → 平台/URL/标题/价格', async () => {
  const r = await parseLink('【淘宝】https://item.taobao.com/item.htm?id=123456789 冬季加厚保暖羽绒服男款 券后价 ¥199.9 已售1000+');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.platform, '淘宝');
  assert.ok(String(r.body.url).startsWith('https://item.taobao.com/item.htm?id=123456789'));
  assert.equal(r.body.price, 199.9);
  assert.ok(String(r.body.title).includes('羽绒服'), `标题应含商品名，实际：${r.body.title}`);
  assert.ok(Array.isArray(r.body.warnings));
  assert.equal(r.body.source, 'text');
});
await check('京东分享文案 → 平台/标题/价格（网页抓取失败优雅降级，仍 200）', async () => {
  const r = await parseLink('【京东】https://item.jd.com/100012043978.html 机械键盘 红轴 到手价 299元');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.platform, '京东');
  assert.equal(r.body.price, 299);
  assert.ok(String(r.body.title).includes('机械键盘'), `实际标题：${r.body.title}`);
  assert.ok(r.body.warnings.some((w: string) => w.includes('网页抓取失败')), '抓取失败应有 warning');
});
await check('拼多多分享文案 → 平台/标题/价格', async () => {
  const r = await parseLink('https://mobile.yangkeduo.com/goods.html?goods_id=998877 【拼多多】纯棉儿童睡衣套装 ¥59.8');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.platform, '拼多多');
  assert.equal(r.body.price, 59.8);
  assert.ok(String(r.body.title).includes('睡衣'), `实际标题：${r.body.title}`);
});
await check('抖音分享文案 → 平台/标题/价格', async () => {
  const r = await parseLink('7.89 复制打开抖音，看看【好物推荐 保温杯】https://v.douyin.com/abc123/ 到手价29.9元');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.platform, '抖音');
  assert.ok(String(r.body.url).includes('v.douyin.com/abc123'));
  assert.equal(r.body.price, 29.9);
  assert.ok(String(r.body.title).includes('保温杯'), `实际标题：${r.body.title}`);
});
await check('闲鱼分享文案 → 平台/标题/价格', async () => {
  const r = await parseLink('【闲鱼】https://2.taobao.com/item.htm?id=55555 九成新数位板 ¥260');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.platform, '闲鱼');
  assert.equal(r.body.price, 260);
  assert.ok(String(r.body.title).includes('数位板'), `实际标题：${r.body.title}`);
});
await check('无链接文案 → 200 url=null、platform=null，仍解析标题/价格并带 warning', async () => {
  const r = await parseLink('羽绒服 券后价 199元 冬季加厚');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.url, null);
  assert.equal(r.body.platform, null);
  assert.equal(r.body.price, 199);
  assert.ok(String(r.body.title).length > 0);
  assert.ok(r.body.warnings.some((w: string) => w.includes('未识别到链接')));
});
await check('空文案 / 缺失 text → 400 invalid_body', async () => {
  const r1 = await parseLink('   ');
  assert.equal(r1.status, 400);
  assert.equal(r1.body.error, 'invalid_body');
  const r2 = await app.inject({ method: 'POST', url: '/api/prices/parse-link', headers: HEADERS, payload: {} });
  assert.equal(r2.statusCode, 400);
  assert.equal((r2.json() as Json).error, 'invalid_body');
});

// ===========================================================================
section('3. PATCH /api/prices/items/:id 支持 product_url / image_url，GET 回显新列');
await check('创建心愿条目 → PATCH product_url/image_url → GET items/:id 与列表回显 → null 清空', async () => {
  const put = await app.inject({
    method: 'PUT',
    url: '/api/wishlist',
    headers: HEADERS,
    payload: { id: 'wish-1', title: '测试商品', current_price: 100, target_price: 90 },
  });
  assert.ok(put.statusCode === 200 || put.statusCode === 201, put.body);

  const patch = await app.inject({
    method: 'PATCH',
    url: '/api/prices/items/wish-1',
    headers: HEADERS,
    payload: { product_url: 'https://item.jd.com/1.html', image_url: 'https://img.example.com/1.jpg' },
  });
  assert.equal(patch.statusCode, 200, patch.body);
  const patched = (patch.json() as Json).item as Json;
  assert.equal(patched.product_url, 'https://item.jd.com/1.html');
  assert.equal(patched.image_url, 'https://img.example.com/1.jpg');

  const detail = await app.inject({ method: 'GET', url: '/api/prices/items/wish-1', headers: HEADERS });
  assert.equal(detail.statusCode, 200, detail.body);
  const item = (detail.json() as Json).item as Json;
  assert.equal(item.product_url, 'https://item.jd.com/1.html');
  assert.equal(item.image_url, 'https://img.example.com/1.jpg');

  const list = await app.inject({ method: 'GET', url: '/api/prices/items', headers: HEADERS });
  assert.equal(list.statusCode, 200, list.body);
  const listed = ((list.json() as Json).items as Json[]).find((i) => i.id === 'wish-1')!;
  assert.equal(listed.product_url, 'https://item.jd.com/1.html');
  assert.equal(listed.image_url, 'https://img.example.com/1.jpg');

  const clear = await app.inject({
    method: 'PATCH',
    url: '/api/prices/items/wish-1',
    headers: HEADERS,
    payload: { product_url: null, image_url: null },
  });
  assert.equal(clear.statusCode, 200, clear.body);
  const cleared = (clear.json() as Json).item as Json;
  assert.equal(cleared.product_url, null);
  assert.equal(cleared.image_url, null);

  const tooLong = await app.inject({
    method: 'PATCH',
    url: '/api/prices/items/wish-1',
    headers: HEADERS,
    payload: { product_url: 'https://example.com/' + 'a'.repeat(2000) },
  });
  assert.equal(tooLong.statusCode, 400);
});

// ===========================================================================
section('4. POST /api/packages/parse-sms：取件短信解析');
await check('菜鸟驿站短信 → 单号/圆通/取件码/驿站', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/packages/parse-sms',
    headers: HEADERS,
    payload: {
      text: '【菜鸟驿站】您的包裹已到阳光花园驿站，请凭取件码 12-3-4567 于20点前取件，运单号 YT1234567890123',
    },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.ok, true);
  assert.equal(b.tracking_no, 'YT1234567890123');
  assert.equal(b.carrier, '圆通');
  assert.equal(b.pickup_code, '12-3-4567');
  assert.ok(String(b.pickup_station).includes('阳光花园驿站'), `驿站：${b.pickup_station}`);
});
await check('丰巢短信 → 单号/顺丰/取件码/柜位置', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/packages/parse-sms',
    headers: HEADERS,
    payload: {
      text: '【丰巢】您的快递已存放至阳光花园丰巢快递柜，取件码 12345678，单号 SF1234567890123',
    },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.ok, true);
  assert.equal(b.tracking_no, 'SF1234567890123');
  assert.equal(b.carrier, '顺丰');
  assert.equal(b.pickup_code, '12345678');
  assert.ok(String(b.pickup_station).includes('阳光花园丰巢快递柜'), `柜位置：${b.pickup_station}`);
});
await check('信息缺失时字段为 null（不报错）；空字符串 → 400 invalid_body', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/packages/parse-sms',
    headers: HEADERS,
    payload: { text: '今天天气不错' },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.ok, true);
  assert.equal(b.tracking_no, null);
  assert.equal(b.pickup_code, null);
  assert.equal(b.pickup_station, null);
  const bad = await app.inject({ method: 'POST', url: '/api/packages/parse-sms', headers: HEADERS, payload: { text: '  ' } });
  assert.equal(bad.statusCode, 400);
  assert.equal((bad.json() as Json).error, 'invalid_body');
});

// ===========================================================================
section('5. POST /api/packages/track：phone_tail 透传 + 持久化 + 缓存键');
await check('phone_tail 非法（非 4 位数字）→ 400 invalid_body', async () => {
  const res = await app.inject({
    method: 'POST',
    url: '/api/packages/track',
    headers: HEADERS,
    payload: { tracking_no: 'SF1234567890123', phone_tail: '12' },
  });
  assert.equal(res.statusCode, 400, res.body);
  assert.equal((res.json() as Json).error, 'invalid_body');
});
await check('查单透传 phone 参数、返回取件码/驿站并持久化到 packages（含 phone_tail）', async () => {
  const put = await app.inject({
    method: 'PUT',
    url: '/api/packages',
    headers: HEADERS,
    payload: { id: 'pkg-1', title: '测试快递', tracking_no: 'SF1234567890123', carrier: '顺丰' },
  });
  assert.ok(put.statusCode === 200 || put.statusCode === 201, put.body);
  kuaidiRequests.length = 0;
  const res = await app.inject({
    method: 'POST',
    url: '/api/packages/track',
    headers: HEADERS,
    payload: {
      tracking_no: 'SF1234567890123',
      package_id: 'pkg-1',
      phone_tail: '1234',
      pickup_code: '12-3-4567',
      pickup_station: '阳光花园驿站',
    },
  });
  assert.equal(res.statusCode, 200, res.body);
  const b = res.json() as Json;
  assert.equal(b.carrier, '顺丰速运');
  assert.equal(b.status, 'pickup');
  assert.equal(b.pickup_code, '12-3-4567');
  assert.equal(b.pickup_station, '阳光花园驿站');
  const queryUrl = kuaidiRequests.find((u) => u.includes('/query'))!;
  assert.ok(queryUrl && queryUrl.includes('phone=1234'), `kuaidi100 query 应透传 phone=1234：${queryUrl}`);

  const detail = await app.inject({ method: 'GET', url: '/api/packages/pkg-1', headers: HEADERS });
  assert.equal(detail.statusCode, 200, detail.body);
  const row = (detail.json() as Json).row as Json;
  assert.equal(row.phone_tail, '1234');
  assert.equal(row.pickup_code, '12-3-4567');
  assert.equal(row.pickup_station, '阳光花园驿站');
  assert.equal(row.carrier, '顺丰速运');
  assert.equal(row.status, 'pickup');
  assert.ok(String(row.notes).includes('阳光花园驿站'));

  // 同 phone_tail 命中缓存（不再发起上游请求，cached=true）
  const before = kuaidiRequests.length;
  const cached = await app.inject({
    method: 'POST',
    url: '/api/packages/track',
    headers: HEADERS,
    payload: { tracking_no: 'SF1234567890123', package_id: 'pkg-1', phone_tail: '1234' },
  });
  assert.equal(cached.statusCode, 200, cached.body);
  assert.equal((cached.json() as Json).cached, true);
  assert.equal(kuaidiRequests.length, before, '同缓存键不应再次请求上游');

  // 不同 phone_tail 不命中缓存（缓存键含手机尾号），查询 URL 使用新尾号
  const other = await app.inject({
    method: 'POST',
    url: '/api/packages/track',
    headers: HEADERS,
    payload: { tracking_no: 'SF1234567890123', package_id: 'pkg-1', phone_tail: '5678' },
  });
  assert.equal(other.statusCode, 200, other.body);
  assert.ok(kuaidiRequests.length > before, '不同 phone_tail 应重新查询');
  const lastQuery = [...kuaidiRequests].reverse().find((u) => u.includes('/query'))!;
  assert.ok(lastQuery.includes('phone=5678'), `应透传新尾号：${lastQuery}`);
  // 未显式传 pickup 字段时从轨迹自动检测
  const auto = other.json() as Json;
  assert.equal(auto.pickup_code, '12-3-4567');
  assert.ok(String(auto.pickup_station).includes('阳光花园驿站'));
});

// ---- 收尾 ----
await app.close();
closeDb();
rmSync(tmpDir, { recursive: true, force: true });

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
