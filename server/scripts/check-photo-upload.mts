/**
 * LifeOS 1.5.1 家庭相册照片上传 · 离线验收脚本
 *
 * 覆盖：
 *  1. POST /api/uploads/photo（body {image_base64, mime}）：
 *     - jpg/jpeg/png/webp 合法小图 → 201 {filename,url,size}，落盘到临时 DB_PATH 同级的 uploads 目录，返回字节与上传一致
 *     - GET 返回的 url（x-api-key）→ 200 + 正确 Content-Type + 字节一致；不带 key → 401
 *     - 恰好 5MB → 201；5MB+1 → 413 photo_too_large；非法 mime → 400；空图/缺字段 → 400
 *  2. 旧 POST /api/uploads 行为不变（2MB 上限仍生效，不能传 5MB 图；小图仍 201）
 *  3. 临时目录隔离：env.DB_PATH 指向 mkdtemp 临时目录，真实 server/data/uploads 不被写入
 *
 * 运行：npx tsx scripts/check-photo-upload.mts （或编译到临时目录后 node 执行）
 * 只使用临时目录，全程不联网。
 */
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-photo-'));
const dataDir = join(tmpDir, 'data');
process.env['DB_PATH'] = join(dataDir, 'photo.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-photo-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { closeDb, getDb } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { getUploadsDir, MAX_PHOTO_BYTES } = await import('../src/routes/media.js');
const { recordUploadOwner } = await import('../src/lib/upload-access.js');

type Json = Record<string, any>;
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
async function uploadPhoto(image_base64: string, mime?: string, headers: Record<string, string> = HEADERS) {
  const payload: Json = { image_base64 };
  if (mime !== undefined) payload.mime = mime;
  const res = await app.inject({ method: 'POST', url: '/api/uploads/photo', headers, payload });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}
const TINY_PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
const tinyBytes = Buffer.from(TINY_PNG, 'base64');

// ===========================================================================
section('1. 临时目录隔离');
await check('DB_PATH 与 getUploadsDir 位于 mkdtemp 临时目录，而非真实 server/data', () => {
  assert.equal(env.DB_PATH, join(dataDir, 'photo.db'));
  assert.equal(getUploadsDir(), join(dataDir, 'uploads'));
  assert.ok(getUploadsDir().startsWith(tmpDir), 'uploads 应位于临时目录');
});

// ===========================================================================
section('2. 合法小图上传：jpg / png / webp / image/jpg');
let jpgFile = '';
await check('未携带认证 → 401', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/uploads/photo', payload: { image_base64: TINY_PNG, mime: 'image/png' } });
  assert.equal(res.statusCode, 401);
});
await check('image/jpeg → 201 {filename,url,size}，.jpg 落盘内容一致', async () => {
  const r = await uploadPhoto(TINY_PNG, 'image/jpeg');
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const { filename, url, size } = r.body;
  assert.ok(/^[a-f0-9-]+\.jpg$/.test(filename), `filename 非法：${filename}`);
  assert.equal(url, `/api/uploads/${filename}`);
  assert.equal(size, tinyBytes.length);
  jpgFile = filename;
  const target = join(getUploadsDir(), filename);
  assert.ok(existsSync(target), '文件应写入 uploads 目录');
  assert.deepEqual(readFileSync(target), tinyBytes, '落盘字节应与上传一致');
});
await check('GET 返回的 url 带 x-api-key → 200 + image/jpeg + 字节一致', async () => {
  const res = await app.inject({ method: 'GET', url: `/api/uploads/${jpgFile}`, headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(res.statusCode, 200);
  assert.equal(res.headers['content-type'], 'image/jpeg');
  assert.deepEqual(res.rawPayload, tinyBytes);
});
await check('GET 同一 url 不带 key → 401', async () => {
  const res = await app.inject({ method: 'GET', url: `/api/uploads/${jpgFile}` });
  assert.equal(res.statusCode, 401);
});
await check('image/png → 201 .png；GET → image/png', async () => {
  const r = await uploadPhoto(TINY_PNG, 'image/png');
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.ok(r.body.filename.endsWith('.png'));
  assert.equal(r.body.size, tinyBytes.length);
  const g = await app.inject({ method: 'GET', url: r.body.url, headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(g.statusCode, 200);
  assert.equal(g.headers['content-type'], 'image/png');
  assert.deepEqual(g.rawPayload, tinyBytes);
});
await check('image/webp → 201 .webp；GET → image/webp', async () => {
  const r = await uploadPhoto(TINY_PNG, 'image/webp');
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.ok(r.body.filename.endsWith('.webp'));
  const g = await app.inject({ method: 'GET', url: r.body.url, headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(g.headers['content-type'], 'image/webp');
  assert.deepEqual(g.rawPayload, tinyBytes);
});
await check('image/jpg → 201 .jpg', async () => {
  const r = await uploadPhoto(TINY_PNG, 'image/jpg');
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.ok(r.body.filename.endsWith('.jpg'));
});
await check('data-url 前缀的 image_base64 亦可解码', async () => {
  const r = await uploadPhoto(`data:image/png;base64,${TINY_PNG}`, 'image/png');
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.equal(r.body.size, tinyBytes.length);
});

// ===========================================================================
section('3. 非法 mime / 空图 / 缺字段 → 400');
await check('image/gif → 400；缺失 mime → 400', async () => {
  const r1 = await uploadPhoto(TINY_PNG, 'image/gif');
  assert.equal(r1.status, 400, JSON.stringify(r1.body));
  const r2 = await uploadPhoto(TINY_PNG);
  assert.equal(r2.status, 400, JSON.stringify(r2.body));
});
await check('空 image_base64 → 400；缺失 image_base64 → 400；只含空白/无法解码 → 400', async () => {
  const r1 = await uploadPhoto('', 'image/png');
  assert.equal(r1.status, 400, JSON.stringify(r1.body));
  const r2 = await app.inject({ method: 'POST', url: '/api/uploads/photo', headers: HEADERS, payload: { mime: 'image/png' } });
  assert.equal(r2.statusCode, 400);
  const r3 = await uploadPhoto('   ', 'image/png');
  assert.equal(r3.status, 400, JSON.stringify(r3.body));
});
await check('失败的上传没有留下空文件：uploads 目录里都是有效文件', () => {
  const files = readdirSync(getUploadsDir());
  for (const f of files) assert.ok(readFileSync(join(getUploadsDir(), f)).length > 0, `${f} 不应为空文件`);
});

// ===========================================================================
section('4. 大小边界：恰好 5MB 成功；5MB+1 → 413');
await check('MAX_PHOTO_BYTES = 5 * 1024 * 1024，解码后恰好 5MB → 201', async () => {
  assert.equal(MAX_PHOTO_BYTES, 5 * 1024 * 1024);
  const buf = Buffer.alloc(MAX_PHOTO_BYTES, 1);
  const r = await uploadPhoto(buf.toString('base64'), 'image/jpeg');
  assert.equal(r.status, 201, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.size, MAX_PHOTO_BYTES);
  assert.ok(r.body.filename.endsWith('.jpg'));
  const g = await app.inject({ method: 'GET', url: r.body.url, headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(g.statusCode, 200);
  assert.equal(g.rawPayload.length, MAX_PHOTO_BYTES);
  assert.ok(g.rawPayload.equals(buf));
});
await check('解码后 5MB+1 → 413 photo_too_large', async () => {
  const buf = Buffer.alloc(MAX_PHOTO_BYTES + 1, 2);
  const r = await uploadPhoto(buf.toString('base64'), 'image/jpeg');
  assert.equal(r.status, 413, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.error, 'photo_too_large');
});
await check('解码后 6MB → 413（仍由路由返回 JSON 错误，而非 Fastify body limit 拒绝）', async () => {
  const buf = Buffer.alloc(6 * 1024 * 1024, 2);
  const r = await uploadPhoto(buf.toString('base64'), 'image/png');
  assert.equal(r.status, 413, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.error, 'photo_too_large');
});

// ===========================================================================
section('5. 旧 POST /api/uploads 行为不变（2MB 上限）');
await check('旧 /api/uploads 小图 → 201（仍可用）；2MB+1 → 413 image_too_large', async () => {
  const small = await app.inject({
    method: 'POST',
    url: '/api/uploads',
    headers: HEADERS,
    payload: { image_base64: TINY_PNG, mime: 'image/png' },
  });
  assert.equal(small.statusCode, 201, small.body);
  assert.equal(small.json().size, tinyBytes.length);
  const big = Buffer.alloc(2 * 1024 * 1024 + 1, 3);
  const bigRes = await app.inject({
    method: 'POST',
    url: '/api/uploads',
    headers: HEADERS,
    payload: { image_base64: big.toString('base64'), mime: 'image/png' },
  });
  assert.equal(bigRes.statusCode, 413, bigRes.body.slice(0, 300));
  assert.equal(bigRes.json().error, 'image_too_large');
});

// ===========================================================================
section('6. O7 图片 ETag + private, no-cache 鉴权缓存（304 复用 / 撤权立即 404）');
const addMemberRes = await app.inject({
  method: 'POST',
  url: '/api/members',
  headers: HEADERS,
  payload: { name: 'ETag测试成员', role: 'member' },
});
const memberKey = String(addMemberRes.json().api_key ?? '');
const memberHeaders = { 'x-api-key': memberKey, 'content-type': 'application/json' };
const adminMeRes = await app.inject({ method: 'GET', url: '/api/me', headers: { 'x-api-key': ADMIN_KEY } });
const adminId = String(adminMeRes.json().member?.id ?? '');
await check('已创建普通成员（用于验证对象级撤权后 304 不得绕过鉴权）', () => {
  assert.equal(addMemberRes.statusCode, 201, addMemberRes.body);
  assert.ok(memberKey.length > 10);
  assert.ok(adminId.length > 0);
});
let etagFile = '';
let etagValue = '';
await check('授权首次获取 → 200 + ETag + Cache-Control: private, no-cache + Vary: X-API-Key + Content-Length', async () => {
  const up = await uploadPhoto(TINY_PNG, 'image/png', memberHeaders);
  assert.equal(up.status, 201, JSON.stringify(up.body));
  etagFile = up.body.filename;
  const res = await app.inject({ method: 'GET', url: `/api/uploads/${etagFile}`, headers: { 'x-api-key': memberKey } });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.rawPayload, tinyBytes);
  etagValue = String(res.headers['etag'] ?? '');
  assert.ok(/^"[0-9a-f]{64}"$/.test(etagValue), `应返回强 ETag，实际：${etagValue}`);
  assert.match(String(res.headers['cache-control']), /private/);
  assert.match(String(res.headers['cache-control']), /no-cache/);
  assert.equal(String(res.headers['vary']), 'X-API-Key');
  assert.equal(Number(res.headers['content-length']), tinyBytes.length);
});
await check('带匹配 If-None-Match → 304 无正文（仍带 ETag / private,no-cache / Vary）', async () => {
  const res = await app.inject({
    method: 'GET',
    url: `/api/uploads/${etagFile}`,
    headers: { 'x-api-key': memberKey, 'if-none-match': etagValue },
  });
  assert.equal(res.statusCode, 304);
  assert.equal(res.rawPayload.length, 0);
  assert.equal(String(res.headers['etag']), etagValue);
  assert.match(String(res.headers['cache-control']), /private/);
  assert.match(String(res.headers['cache-control']), /no-cache/);
  assert.equal(String(res.headers['vary']), 'X-API-Key');
});
await check('If-None-Match 不匹配 → 200 返回完整内容', async () => {
  const res = await app.inject({
    method: 'GET',
    url: `/api/uploads/${etagFile}`,
    headers: { 'x-api-key': memberKey, 'if-none-match': '"deadbeef"' },
  });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.rawPayload, tinyBytes);
});
await check('撤权后即使携带匹配 If-None-Match 也立即 404（绝不返回 304 泄露存在性）', async () => {
  // 把上传者改为管理员（模拟授权对象变更/撤销）：普通成员既非上传者也无可见引用 → 必须 404
  recordUploadOwner(getDb(), etagFile, adminId);
  const res = await app.inject({
    method: 'GET',
    url: `/api/uploads/${etagFile}`,
    headers: { 'x-api-key': memberKey, 'if-none-match': etagValue },
  });
  assert.equal(res.statusCode, 404);
  const body = res.json() as Json;
  assert.equal(body.error, 'not_found');
  assert.equal(res.rawPayload.includes(Buffer.from(tinyBytes)), false);
});

// ---- 收尾：清理临时目录（含上传文件） ----
await app.close();
closeDb();
rmSync(tmpDir, { recursive: true, force: true });
await check('临时目录已清理，不残留测试上传文件', () => {
  assert.equal(existsSync(tmpDir), false);
});

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
