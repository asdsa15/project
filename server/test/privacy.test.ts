/**
 * LifeOS 1.7.0 隐私与权限 P0 修复回归测试（自包含，不触碰真实数据库 / 上传目录 / 网络）
 * ---------------------------------------------------------------------------
 * 运行：cd server && npx tsx --test test/privacy.test.ts
 *
 * 覆盖：
 *   A. 行程可见性规则统一（lib/trip-visibility.ts）与 AI 上下文按可见行程聚合（ai-data.ts buildTrips）
 *   B. 上传图片对象级授权（GET /api/uploads/:filename）：私人行程照片 / 家庭行程照片 / 未关联文件 / 共享图片 / 回忆 / 路径穿越 / 缓存头
 *   C. 行程更新修订号强校验（缺失 / 空 / null / 过期 → 409 rev_conflict；正确 rev 成功；越权与非法 visibility 仍被拒）
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-privacy-test-'));
const ADMIN_KEY = 'lof_privtest_admin_key_0123456789abcdef';
const ADMIN_NAME = '隐私测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { buildLifeContext } = await import('../src/lib/ai-data.js');
const { isTripVisibleToMember, tripVisibilityWhere } = await import('../src/lib/trip-visibility.js');
const { isValidUploadFilename } = await import('../src/lib/upload-access.js');
const { getUploadsDir } = await import('../src/routes/media.js');

// ---------------------------------------------------------------------------
// 2) 公共工具
// ---------------------------------------------------------------------------
type Method = 'GET' | 'POST' | 'PUT' | 'DELETE';
type Member = { id: string; name: string; role: string; key: string };
type Ctx = { app: any; db: any; dir: string; admin: Member; a: Member; b: Member };
type Res = { status: number; body: any; headers: Record<string, unknown>; rawPayload?: Buffer };

const cleanups: Array<() => Promise<void> | void> = [];
let caseSeq = 0;

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* 清理失败不覆盖用例结论 */
    }
  }
});

test.after(() => {
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

async function call(app: any, method: Method, url: string, who?: Member | null, payload?: unknown): Promise<Res> {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload !== undefined ? { payload: payload as any } : {}),
  });
  let body: any = null;
  if (res.body) {
    try {
      body = res.json();
    } catch {
      body = res.body;
    }
  }
  return { status: res.statusCode, body, headers: res.headers as Record<string, unknown>, rawPayload: res.rawPayload };
}

/** 每个用例：独立临时目录 + 空白 SQLite + 全新 buildApp + admin / 甲 / 乙 三名成员 */
async function setup(): Promise<Ctx> {
  const dir = join(TEST_ROOT, `case-${++caseSeq}-${Date.now()}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'lifeos.db');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  const db = getDb();
  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应使用 LIFEOS_ADMIN_KEY 创建 admin');
  const admin: Member = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  cleanups.push(async () => {
    await app.close();
    closeDb();
    rmSync(dir, { recursive: true, force: true });
  });

  const mk = async (name: string): Promise<Member> => {
    const r = await call(app, 'POST', '/api/members', admin, { name });
    assert.equal(r.status, 201, `创建成员 ${name} 失败: ${JSON.stringify(r.body)}`);
    assert.equal(typeof r.body.api_key, 'string');
    return { id: r.body.id, name: r.body.name, role: r.body.role, key: r.body.api_key };
  };
  const a = await mk('甲');
  const b = await mk('乙');
  return { app, db, dir, admin, a, b };
}

const putTrip = (ctx: Ctx, who: Member, body: Record<string, unknown>) => call(ctx.app, 'PUT', '/api/trips', who, body);
const getTrip = (ctx: Ctx, who: Member, id: string) => call(ctx.app, 'GET', `/api/trips/${encodeURIComponent(id)}`, who);

/** 通过真实上传接口上传一张图片（服务端会记录上传者），返回文件名与原始字节。 */
async function uploadImage(ctx: Ctx, who: Member, tag: string): Promise<{ filename: string; bytes: Buffer }> {
  const bytes = Buffer.from(`privacy-test-image:${tag}:${who.id}`, 'utf8');
  const r = await call(ctx.app, 'POST', '/api/uploads', who, { image_base64: bytes.toString('base64'), mime: 'image/jpeg' });
  assert.equal(r.status, 201, `上传失败: ${JSON.stringify(r.body)}`);
  assert.equal(r.body.url, `/api/uploads/${r.body.filename}`);
  return { filename: r.body.filename, bytes };
}

/** 直接落盘生成「功能上线前上传、无 upload_owners 记录」的历史文件。 */
function writeLegacyUpload(ctx: Ctx, filename: string, tag: string): Buffer {
  // 必须与服务端 GET/POST 使用同一目录解析规则（<DB 所在目录>/uploads），不能用自造的 ctx.dir 子目录
  const dir = getUploadsDir();
  mkdirSync(dir, { recursive: true });
  const bytes = Buffer.from(`legacy-upload:${tag}`, 'utf8');
  writeFileSync(join(dir, filename), bytes);
  return bytes;
}

async function fetchUpload(ctx: Ctx, who: Member | null, filename: string): Promise<Res> {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  const res = await ctx.app.inject({ method: 'GET', url: `/api/uploads/${encodeURIComponent(filename)}`, headers });
  let body: any = res.body;
  try {
    body = res.json();
  } catch {
    /* 二进制 / 空响应体保留原文 */
  }
  return { status: res.statusCode, body, headers: res.headers as Record<string, unknown>, rawPayload: res.rawPayload };
}

function rawTripRow(ctx: Ctx, id: string): any {
  return ctx.db.prepare(`SELECT * FROM trips WHERE id = ?`).get(id);
}

// ---------------------------------------------------------------------------
// 3) A. 可见性纯函数 / SQL 谓词
// ---------------------------------------------------------------------------
test('trip-visibility: 家庭/历史空值全员可见，self 仅 owner，未知值 fail-closed 仅 owner', () => {
  // 家庭可见
  assert.equal(isTripVisibleToMember('u1', { visibility: 'family', owner_id: 'u2' }), true);
  assert.equal(isTripVisibleToMember('u2', { visibility: 'family', owner_id: 'u2' }), true);
  // 历史旧数据：visibility / owner_id 为空
  assert.equal(isTripVisibleToMember('u1', { visibility: null, owner_id: null }), true);
  assert.equal(isTripVisibleToMember('u1', { visibility: undefined, owner_id: 'u2' }), true);
  assert.equal(isTripVisibleToMember('u1', { visibility: '', owner_id: null }), true);
  assert.equal(isTripVisibleToMember('u1', {}), true);
  // self：仅 owner 本人
  assert.equal(isTripVisibleToMember('u2', { visibility: 'self', owner_id: 'u2' }), true);
  assert.equal(isTripVisibleToMember('u1', { visibility: 'self', owner_id: 'u2' }), false);
  assert.equal(isTripVisibleToMember('u1', { visibility: 'self', owner_id: null }), false);
  // 未知取值：仅 owner 可见（fail-closed）
  assert.equal(isTripVisibleToMember('u2', { visibility: 'public', owner_id: 'u2' }), true);
  assert.equal(isTripVisibleToMember('u1', { visibility: 'public', owner_id: 'u2' }), false);

  const where = tripVisibilityWhere('u1', 't');
  assert.match(where.sql, /COALESCE\(t\.visibility, ''\) IN \('', 'family'\) OR t\.owner_id = \?/);
  assert.deepEqual(where.params, ['u1']);
});

test('isValidUploadFilename: 拒绝路径穿越 / 分隔符 / 非白名单扩展名', () => {
  assert.equal(isValidUploadFilename('3f2b8c1e-1a2b-4c3d-8e9f-0123456789ab.jpg'), true);
  assert.equal(isValidUploadFilename('3F2B8C1E-1A2B-4C3D-8E9F-0123456789AB.webp'), true);
  for (const bad of ['../secret.jpg', '..\\secret.jpg', 'a/b.jpg', 'a\\b.jpg', '..%2fsecret.jpg', 'x.jpg.exe', '.jpg', '', null, undefined, 'a'.repeat(200) + '.jpg']) {
    assert.equal(isValidUploadFilename(bad as any), false, `应拒绝 ${String(bad)}`);
  }
});

// ---------------------------------------------------------------------------
// 4) A. AI 上下文按可见行程聚合
// ---------------------------------------------------------------------------
test('AI 上下文 buildTrips：不含他人私人行程，含本人私人 + 家庭 + 历史行程；管理员无特权', async () => {
  const ctx = await setup();
  // 乙的私人行程（日期最新，若泄露会排在明细最前）
  const rSelfB = await putTrip(ctx, ctx.b, {
    id: 'trip-b-self', city_name: '秘密城', province: '隐省', start_date: '2026-08-01', end_date: '2026-08-03', visibility: 'self',
  });
  assert.equal(rSelfB.status, 201, JSON.stringify(rSelfB.body));
  assert.equal(rSelfB.body.row.visibility, 'self');
  assert.equal(rSelfB.body.row.owner_id, ctx.b.id);
  // 乙创建的家庭行程
  const rFam = await putTrip(ctx, ctx.b, {
    id: 'trip-b-family', city_name: '家庭城', province: '川', start_date: '2026-07-01', end_date: '2026-07-02', visibility: 'family',
  });
  assert.equal(rFam.status, 201, JSON.stringify(rFam.body));
  // 甲的私人行程
  const rSelfA = await putTrip(ctx, ctx.a, {
    id: 'trip-a-self', city_name: '甲方私城', start_date: '2026-06-01', visibility: 'self',
  });
  assert.equal(rSelfA.status, 201, JSON.stringify(rSelfA.body));
  // 历史行：owner_id 为空（v1.7 之前的旧数据），按家庭历史可见
  ctx.db.prepare(
    `INSERT INTO trips (id, city_name, province, country, start_date, end_date, owner_id, visibility, rev, created_at, updated_at)
     VALUES ('trip-legacy', '历史城', NULL, NULL, '2025-01-01', '2025-01-02', NULL, 'family', 1, '2025-01-01T00:00:00.000Z', '2025-01-01T00:00:00.000Z')`,
  ).run();
  // 软删除行程不应计入任何人的摘要
  const del = await putTrip(ctx, ctx.a, { id: 'trip-del', city_name: '已删城', start_date: '2026-09-01', visibility: 'family' });
  assert.equal(del.status, 201, JSON.stringify(del.body));
  const delRes = await call(ctx.app, 'DELETE', '/api/trips/trip-del', ctx.a);
  assert.equal(delRes.status, 200, JSON.stringify(delRes.body));

  const nowMs = Date.parse('2026-12-20T04:00:00.000Z');
  const ask = (who: Member) =>
    buildLifeContext(ctx.db, { ownerId: who.id, memberName: who.name, message: '帮我看看我的旅行足迹和行程', nowMs, charBudget: 4000 });

  // 甲：本人私人 + 乙的家庭 + 历史 = 3 段、3 座城市；看不到乙的私人行程与软删行
  const ctxA = ask(ctx.a).text;
  assert.match(ctxA, /已记录 3 段行程、3 座城市/, ctxA);
  assert.ok(ctxA.includes('家庭城'), ctxA);
  assert.ok(ctxA.includes('甲方私城'), ctxA);
  assert.ok(ctxA.includes('历史城'), ctxA);
  assert.ok(!ctxA.includes('秘密城'), `甲的 AI 上下文泄露了乙的私人行程：${ctxA}`);
  assert.ok(!ctxA.includes('已删城'), ctxA);

  // 乙：本人私人 + 本人家庭 + 历史 = 3 段；看不到甲的私人行程
  const ctxB = ask(ctx.b).text;
  assert.match(ctxB, /已记录 3 段行程、3 座城市/, ctxB);
  assert.ok(ctxB.includes('秘密城'), ctxB);
  assert.ok(ctxB.includes('家庭城'), ctxB);
  assert.ok(ctxB.includes('历史城'), ctxB);
  assert.ok(!ctxB.includes('甲方私城'), `乙的 AI 上下文泄露了甲的私人行程：${ctxB}`);

  // 管理员：不是他人私人行程的特权读者；自己未创建任何行程 → 只看到家庭 + 历史 = 2 段
  const ctxAdmin = ask(ctx.admin).text;
  assert.match(ctxAdmin, /已记录 2 段行程、2 座城市/, ctxAdmin);
  assert.ok(ctxAdmin.includes('家庭城'), ctxAdmin);
  assert.ok(ctxAdmin.includes('历史城'), ctxAdmin);
  assert.ok(!ctxAdmin.includes('秘密城'), `管理员的 AI 上下文泄露了乙的私人行程：${ctxAdmin}`);
  assert.ok(!ctxAdmin.includes('甲方私城'), `管理员的 AI 上下文泄露了甲的私人行程：${ctxAdmin}`);
});

// ---------------------------------------------------------------------------
// 5) B. 媒体访问矩阵
// ---------------------------------------------------------------------------
test('媒体访问矩阵：私人行程照片仅本人可读；家庭行程/共享图片家人可读；未关联文件默认收紧', async () => {
  const ctx = await setup();

  // 1) 甲上传图片并放入甲的 self 私人行程
  const imgPrivate = await uploadImage(ctx, ctx.a, 'private');
  const privTrip = await putTrip(ctx, ctx.a, {
    id: 'trip-a-private', city_name: '私城', start_date: '2026-08-01', visibility: 'self',
    photo_urls_json: JSON.stringify([`/api/uploads/${imgPrivate.filename}`]),
  });
  assert.equal(privTrip.status, 201, JSON.stringify(privTrip.body));

  const pA = await fetchUpload(ctx, ctx.a, imgPrivate.filename);
  assert.equal(pA.status, 200, '甲本人应可读自己的私人行程照片');
  assert.deepEqual(pA.rawPayload, imgPrivate.bytes, '响应内容应为原图字节');
  assert.match(String(pA.headers['cache-control']), /private/, 'Cache-Control 应为 private');
  assert.match(String(pA.headers['cache-control']), /no-cache/, 'v1.8.1：Cache-Control 为 private, no-cache（每次仍需对象鉴权，可 304 复用）');
  assert.ok(!/max-age=604800|immutable/.test(String(pA.headers['cache-control'])));
  assert.ok(typeof pA.headers['etag'] === 'string' && pA.headers['etag'].length > 4, 'v1.8.1：200 响应应带强 ETag');

  for (const who of [ctx.b, ctx.admin]) {
    const r = await fetchUpload(ctx, who, imgPrivate.filename);
    assert.equal(r.status, 404, `${who.name} 不应读到他人私人行程照片: ${r.status} ${r.body}`);
    assert.equal(r.body.error, 'not_found');
    assert.ok(!String(r.body).includes('privacy-test-image'), '拒绝响应不得泄露文件内容');
  }
  assert.equal((await fetchUpload(ctx, null, imgPrivate.filename)).status, 401, '未登录不得读取');

  // 2) 乙的家庭行程引用甲上传的图片：甲（上传者）、乙（家人）、管理员都可读
  const imgFamily = await uploadImage(ctx, ctx.a, 'family');
  const famTrip = await putTrip(ctx, ctx.b, {
    id: 'trip-b-family', city_name: '家庭城', start_date: '2026-09-01', visibility: 'family',
    photo_urls_json: JSON.stringify([`https://lifeos.example/api/uploads/${imgFamily.filename}`]),
  });
  assert.equal(famTrip.status, 201, JSON.stringify(famTrip.body));
  for (const who of [ctx.a, ctx.b, ctx.admin]) {
    const r = await fetchUpload(ctx, who, imgFamily.filename);
    assert.equal(r.status, 200, `${who.name} 应可读家庭行程照片`);
    assert.deepEqual(r.rawPayload, imgFamily.bytes);
  }

  // 3) 甲上传但未关联任何业务对象：仅上传者本人可读（其他成员与管理员都不可读）
  const imgOrphan = await uploadImage(ctx, ctx.a, 'orphan');
  assert.equal((await fetchUpload(ctx, ctx.a, imgOrphan.filename)).status, 200);
  assert.equal((await fetchUpload(ctx, ctx.b, imgOrphan.filename)).status, 404, '未关联的私人上传文件，家人不可读');
  assert.equal((await fetchUpload(ctx, ctx.admin, imgOrphan.filename)).status, 404, '未关联的私人上传文件，管理员也不可读');

  // 4) 历史文件（无 upload_owners 记录）被甲的私人行程引用：甲按引用可见，乙/管理员不可读
  const legacyPrivate = 'aaaaaaaa-1111-4111-8111-111111111111.jpg';
  const legacyPrivateBytes = writeLegacyUpload(ctx, legacyPrivate, 'private');
  ctx.db.prepare(`UPDATE trips SET photo_urls_json = ? WHERE id = 'trip-a-private'`).run(
    JSON.stringify([`/api/uploads/${imgPrivate.filename}`, `/api/uploads/${legacyPrivate}`]),
  );
  const lpA = await fetchUpload(ctx, ctx.a, legacyPrivate);
  assert.equal(lpA.status, 200, '历史文件被本人可见行程引用时应可读');
  assert.deepEqual(lpA.rawPayload, legacyPrivateBytes);
  assert.equal((await fetchUpload(ctx, ctx.b, legacyPrivate)).status, 404, '历史文件被他人私人行程引用时家人不可读');
  assert.equal((await fetchUpload(ctx, ctx.admin, legacyPrivate)).status, 404, '历史文件被他人私人行程引用时管理员不可读');

  // 5) 历史文件被家庭行程引用：全家（含非上传者）可读
  const legacyFamily = 'bbbbbbbb-2222-4222-8222-222222222222.jpg';
  writeLegacyUpload(ctx, legacyFamily, 'family');
  ctx.db.prepare(`UPDATE trips SET photo_urls_json = ? WHERE id = 'trip-b-family'`).run(
    JSON.stringify([`/api/uploads/${imgFamily.filename}`, `/api/uploads/${legacyFamily}`]),
  );
  assert.equal((await fetchUpload(ctx, ctx.a, legacyFamily)).status, 200);
  assert.equal((await fetchUpload(ctx, ctx.b, legacyFamily)).status, 200);
  assert.equal((await fetchUpload(ctx, ctx.admin, legacyFamily)).status, 200);

  // 6) 历史文件完全未关联：无法判定上传者 → 默认仅管理员可读
  const legacyUnref = 'cccccccc-3333-4333-8333-333333333333.png';
  writeLegacyUpload(ctx, legacyUnref, 'unref');
  assert.equal((await fetchUpload(ctx, ctx.admin, legacyUnref)).status, 200, '无上传者记录的历史未关联文件仅管理员可读');
  assert.equal((await fetchUpload(ctx, ctx.a, legacyUnref)).status, 404, '普通成员不可读未关联的历史文件');
  assert.equal((await fetchUpload(ctx, ctx.b, legacyUnref)).status, 404, '普通成员不可读未关联的历史文件');

  // 7) 同名文件不能被「前缀/子串」误伤：另一文件的引用不应授权本文件
  const imgPrefix = await uploadImage(ctx, ctx.b, 'prefix');
  ctx.db.prepare(`UPDATE trips SET photo_urls_json = ? WHERE id = 'trip-b-family'`).run(
    JSON.stringify([`/api/uploads/${imgFamily.filename}`, `/api/uploads/${imgPrefix.filename}.bak`]),
  );
  assert.equal((await fetchUpload(ctx, ctx.a, imgPrefix.filename)).status, 404, '前缀相近的引用不得授权其他文件');

  // 8) trip_memories.image_url 跟随父行程可见性：甲私人行程下的回忆照片，乙不可读；家庭行程下的回忆照片家人可读
  const imgMemory = await uploadImage(ctx, ctx.a, 'memory');
  ctx.db.prepare(
    `INSERT INTO trip_memories (id, trip_id, owner_id, content, image_url, created_at, updated_at) VALUES (?, ?, ?, '', ?, ?, ?)`,
  ).run('mem-private', 'trip-a-private', ctx.a.id, `/api/uploads/${imgMemory.filename}`, '2026-08-02T00:00:00.000Z', '2026-08-02T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.a, imgMemory.filename)).status, 200);
  assert.equal((await fetchUpload(ctx, ctx.b, imgMemory.filename)).status, 404, '私人行程回忆照片家人不可读');
  assert.equal((await fetchUpload(ctx, ctx.admin, imgMemory.filename)).status, 404, '私人行程回忆照片管理员不可读');

  const imgFamMemory = await uploadImage(ctx, ctx.a, 'family-memory');
  ctx.db.prepare(
    `INSERT INTO trip_memories (id, trip_id, owner_id, content, image_url, created_at, updated_at) VALUES (?, ?, ?, '', ?, ?, ?)`,
  ).run('mem-family', 'trip-b-family', ctx.b.id, `/api/uploads/${imgFamMemory.filename}`, '2026-09-02T00:00:00.000Z', '2026-09-02T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.b, imgFamMemory.filename)).status, 200, '家庭行程回忆照片家人可读');

  // 9) 家庭相册 / 家庭聊天共享图片：非上传者家人仍可正常查看
  const imgAlbum = await uploadImage(ctx, ctx.a, 'album');
  ctx.db.prepare(
    `INSERT INTO family_photos (id, owner_id, caption, photo_url, created_at, updated_at) VALUES (?, ?, NULL, ?, ?, ?)`,
  ).run('photo-shared', ctx.a.id, `/api/uploads/${imgAlbum.filename}`, '2026-10-01T00:00:00.000Z', '2026-10-01T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.b, imgAlbum.filename)).status, 200, '家庭相册图片家人应可读');
  assert.equal((await fetchUpload(ctx, ctx.admin, imgAlbum.filename)).status, 200);

  const imgMsg = await uploadImage(ctx, ctx.b, 'family-message');
  ctx.db.prepare(
    `INSERT INTO family_messages (id, owner_id, author_name, content, image_url, created_at, updated_at) VALUES (?, ?, '乙', '看图', ?, ?, ?)`,
  ).run('msg-shared', ctx.b.id, `/api/uploads/${imgMsg.filename}`, '2026-10-02T00:00:00.000Z', '2026-10-02T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.a, imgMsg.filename)).status, 200, '家庭聊天图片家人应可读');

  // 10) ai_messages 图片仅记录 owner 本人可读（乙不能凭甲的 AI 消息引用读取，甲上传者本人仍可读）
  const imgAi = await uploadImage(ctx, ctx.a, 'ai');
  ctx.db.prepare(
    `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, images_json, created_at, updated_at) VALUES (?, ?, 'conv-a', 'user', '看图', ?, ?, ?)`,
  ).run('ai-a', ctx.a.id, JSON.stringify([`/api/uploads/${imgAi.filename}`]), '2026-10-03T00:00:00.000Z', '2026-10-03T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.a, imgAi.filename)).status, 200, 'AI 对话图片：上传者本人可读');
  assert.equal((await fetchUpload(ctx, ctx.b, imgAi.filename)).status, 404, 'AI 对话图片：其他成员不可读');
  assert.equal((await fetchUpload(ctx, ctx.admin, imgAi.filename)).status, 404, 'AI 对话图片：管理员不可读');

  // 11) inbox 私人图片：仅 owner 可读
  const imgInbox = await uploadImage(ctx, ctx.a, 'inbox');
  ctx.db.prepare(
    `INSERT INTO inbox (id, owner_id, content, source, kind, image_url, created_at, updated_at) VALUES (?, ?, '收藏', 'manual', 'image_ref', ?, ?, ?)`,
  ).run('inbox-a', ctx.a.id, `/api/uploads/${imgInbox.filename}`, '2026-10-04T00:00:00.000Z', '2026-10-04T00:00:00.000Z');
  assert.equal((await fetchUpload(ctx, ctx.a, imgInbox.filename)).status, 200);
  assert.equal((await fetchUpload(ctx, ctx.b, imgInbox.filename)).status, 404, 'inbox 私人图片家人不可读');

  // 12) 路径穿越：带 ../ 的请求不能读到 uploads 目录之外的文件
  const outside = await ctx.app.inject({ method: 'GET', url: '/api/uploads/..%2F..%2Fpackage.json', headers: { 'x-api-key': ctx.a.key } });
  assert.ok([400, 404].includes(outside.statusCode), `穿越请求应被拒: ${outside.statusCode}`);
  assert.ok(!outside.body.includes('"scripts"'), '不得返回 uploads 目录之外的文件内容');
  assert.equal(existsSync(join(ctx.dir, 'uploads', '..', 'lifeos.db')), true, '沙箱自检：db 位于 uploads 上级目录');
  const traversal = await ctx.app.inject({ method: 'GET', url: '/api/uploads/..%2Flifeos.db', headers: { 'x-api-key': ctx.a.key } });
  assert.ok([400, 404].includes(traversal.statusCode), `穿越读取数据库应被拒: ${traversal.statusCode}`);
});

// ---------------------------------------------------------------------------
// 6) C. 修订号强校验与越权回写
// ---------------------------------------------------------------------------
test('行程更新 rev 强校验：缺失/空/null/非法/过期 → 409 rev_conflict 且不落库；正确 rev 成功', async () => {
  const ctx = await setup();
  const created = await putTrip(ctx, ctx.b, {
    id: 'trip-b-family', city_name: '成都', notes: '原始', start_date: '2026-12-28', end_date: '2026-12-30', visibility: 'family',
  });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  assert.equal(created.body.row.rev, 1);

  // 缺失 / 空串 / null / 非数字 / 0 / 小数 / 过期 rev 全部 409，数据库保持原样
  const badInputs: Array<[string, Record<string, unknown>]> = [
    ['缺 rev', { id: 'trip-b-family', city_name: '旧端覆盖', notes: '被改' }],
    ['空串 rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: '' }],
    ['null rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: null }],
    ['非数字 rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: 'abc' }],
    ['0 rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: 0 }],
    ['小数 rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: 1.5 }],
    ['过期 rev', { id: 'trip-b-family', city_name: '旧端覆盖', rev: 2 }],
  ];
  for (const [label, body] of badInputs) {
    const r = await putTrip(ctx, ctx.b, body);
    assert.equal(r.status, 409, `${label} 应返回 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'rev_conflict', label);
    assert.equal(r.body.row?.id, 'trip-b-family', `${label} 应携带最新 row`);
    assert.equal(r.body.row?.rev, 1, `${label} row.rev 应为当前修订号`);
    assert.equal(r.body.row?.city_name, '成都', `${label} row 应为最新内容`);
    const row = rawTripRow(ctx, 'trip-b-family');
    assert.equal(row.city_name, '成都', `${label} 不得覆盖数据`);
    assert.equal(row.notes, '原始');
    assert.equal(row.rev, 1);
    assert.equal(row.visibility, 'family');
  }

  // 正确 rev=1 → 200，rev 递增为 2
  const ok = await putTrip(ctx, ctx.b, { id: 'trip-b-family', city_name: '成都+重庆', notes: '新版', rev: 1 });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  assert.equal(ok.body.row.rev, 2);
  assert.equal(ok.body.row.city_name, '成都+重庆');
  assert.equal(ok.body.row.owner_id, ctx.b.id, '客户端不得通过更新篡改 owner_id');

  // 拿旧 rev=1 再改 → 409，携带 rev=2 的最新 row
  const stale = await putTrip(ctx, ctx.b, { id: 'trip-b-family', city_name: '过期覆盖', rev: 1 });
  assert.equal(stale.status, 409, JSON.stringify(stale.body));
  assert.equal(stale.body.error, 'rev_conflict');
  assert.equal(stale.body.row.rev, 2);
  assert.equal(stale.body.row.city_name, '成都+重庆');
  assert.equal(rawTripRow(ctx, 'trip-b-family').city_name, '成都+重庆');

  // 合法可见性枚举：更新为 self 成功（owner 自行缩小范围），并可再改回 family
  const narrow = await putTrip(ctx, ctx.b, { id: 'trip-b-family', visibility: 'self', rev: 2 });
  assert.equal(narrow.status, 200, JSON.stringify(narrow.body));
  assert.equal(narrow.body.row.visibility, 'self');
  assert.equal(narrow.body.row.rev, 3);
  assert.equal((await getTrip(ctx, ctx.a, 'trip-b-family')).status, 404, '改为 self 后家人不可见');
  const widen = await putTrip(ctx, ctx.b, { id: 'trip-b-family', visibility: 'family', rev: 3 });
  assert.equal(widen.status, 200, JSON.stringify(widen.body));
  assert.equal(widen.body.row.rev, 4);
  assert.equal((await getTrip(ctx, ctx.a, 'trip-b-family')).status, 200);

  // 非法 visibility：更新（带正确 rev）→ 400 invalid，数据与 rev 不变；新建同样 400
  for (const badVis of ['public', 'everyone', 'private', 'FAMILY', 1]) {
    const r = await putTrip(ctx, ctx.b, { id: 'trip-b-family', visibility: badVis, rev: 4 });
    assert.equal(r.status, 400, `非法 visibility=${String(badVis)} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(rawTripRow(ctx, 'trip-b-family').visibility, 'family');
    assert.equal(rawTripRow(ctx, 'trip-b-family').rev, 4);
    const c = await putTrip(ctx, ctx.b, { id: `bad-vis-${String(badVis)}`, city_name: '城', start_date: '2026-01-01', visibility: badVis });
    assert.equal(c.status, 400, `新建非法 visibility=${String(badVis)} 应 400`);
  }
});

test('行程写权限：非 owner 不能改他人家庭/私人行程的范围；管理员不能读或改他人私人行程；旧端不带 rev 无法恢复/覆盖可见范围', async () => {
  const ctx = await setup();
  // 乙创建家庭行程 + 私人行程
  assert.equal((await putTrip(ctx, ctx.b, { id: 'trip-fam', city_name: '杭州', start_date: '2026-10-01', visibility: 'family' })).status, 201);
  assert.equal((await putTrip(ctx, ctx.b, { id: 'trip-self', city_name: '舟山', start_date: '2026-10-05', visibility: 'self' })).status, 201);

  // 甲（同家庭非 owner）即便带正确 rev 也不能改乙的家庭行程或可见范围 → 403 forbidden
  for (const body of [
    { id: 'trip-fam', visibility: 'self', rev: 1 },
    { id: 'trip-fam', city_name: '篡改', rev: 1 },
    { id: 'trip-fam', owner_id: ctx.a.id, rev: 1 },
  ]) {
    const r = await putTrip(ctx, ctx.a, body);
    assert.equal(r.status, 403, `非 owner 改他人家庭行程应 403: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'forbidden');
  }
  const famRow = rawTripRow(ctx, 'trip-fam');
  assert.equal(famRow.city_name, '杭州');
  assert.equal(famRow.visibility, 'family');
  assert.equal(famRow.owner_id, ctx.b.id);
  assert.equal(famRow.rev, 1);

  // 甲 / 管理员对乙的私人行程：无论带不带 rev 都按不存在处理（404），不泄露存在性
  for (const who of [ctx.a, ctx.admin]) {
    for (const body of [
      { id: 'trip-self', visibility: 'family', rev: 1 },
      { id: 'trip-self', visibility: 'family' },
      { id: 'trip-self', city_name: '篡改', rev: 1 },
    ]) {
      const r = await putTrip(ctx, who, body);
      assert.equal(r.status, 404, `${who.name} 改他人私人行程应 404: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.error, 'not_found');
      const d = await call(ctx.app, 'DELETE', `/api/trips/trip-self`, who);
      assert.equal(d.status, 404, `${who.name} 删他人私人行程应 404`);
      const rest = await call(ctx.app, 'POST', `/api/trips/trip-self/restore`, who, {});
      assert.ok([404, 405].includes(rest.status), `${who.name} 恢复他人私人行程应被拒: ${rest.status}`);
    }
  }
  const selfRow = rawTripRow(ctx, 'trip-self');
  assert.equal(selfRow.visibility, 'self');
  assert.equal(selfRow.city_name, '舟山');
  assert.equal(selfRow.rev, 1);

  // 旧端不带 rev 想把乙的 self 行程扩成 family / 改回新版本：乙自己不带 rev 也必须 409
  const noRev = await putTrip(ctx, ctx.b, { id: 'trip-self', visibility: 'family', city_name: '被旧端覆盖' });
  assert.equal(noRev.status, 409, JSON.stringify(noRev.body));
  assert.equal(noRev.body.error, 'rev_conflict');
  assert.equal(rawTripRow(ctx, 'trip-self').visibility, 'self');
  assert.equal(rawTripRow(ctx, 'trip-self').city_name, '舟山');
  assert.equal(rawTripRow(ctx, 'trip-self').rev, 1);
  // 带正确 rev 的本人更新仍可成功
  const own = await putTrip(ctx, ctx.b, { id: 'trip-self', notes: '本人更新', rev: 1 });
  assert.equal(own.status, 200, JSON.stringify(own.body));
  assert.equal(own.body.row.rev, 2);
  assert.equal(own.body.row.visibility, 'self');

  // 软删除后的私人行程：对家人仍不可见（列表/单条/回收站），不会被旧端恢复或改回
  const del = await call(ctx.app, 'DELETE', '/api/trips/trip-self', ctx.b);
  assert.equal(del.status, 200, JSON.stringify(del.body));
  const listA = await call(ctx.app, 'GET', '/api/trips?includeDeleted=1', ctx.a);
  assert.equal(listA.status, 200);
  assert.ok(!(listA.body.rows as any[]).some((r) => r.id === 'trip-self'), '家人列表（含 includeDeleted）不应出现乙的私人行程');

  // 历史无 owner 行：rev 强校验同样生效（schema 中 rev NOT NULL DEFAULT 1），任何成员带正确 rev 可编辑，owner_id 保持为空
  ctx.db.prepare(
    `INSERT INTO trips (id, city_name, start_date, owner_id, visibility, rev, created_at, updated_at)
     VALUES ('trip-legacy', '老城', '2024-05-01', NULL, 'family', 1, '2024-05-01T00:00:00.000Z', '2024-05-01T00:00:00.000Z')`,
  ).run();
  const legNoRev = await putTrip(ctx, ctx.a, { id: 'trip-legacy', city_name: '旧端覆盖' });
  assert.equal(legNoRev.status, 409, JSON.stringify(legNoRev.body));
  assert.equal(legNoRev.body.error, 'rev_conflict');
  assert.equal(legNoRev.body.row.rev, 1);
  assert.equal(rawTripRow(ctx, 'trip-legacy').city_name, '老城');
  const legOk = await putTrip(ctx, ctx.a, { id: 'trip-legacy', city_name: '老城新貌', owner_id: ctx.a.id, rev: 1 });
  assert.equal(legOk.status, 200, JSON.stringify(legOk.body));
  assert.equal(legOk.body.row.rev, 2);
  assert.equal(legOk.body.row.owner_id, null, '历史行 owner_id 不得被客户端写入');
  assert.equal(legOk.body.row.city_name, '老城新貌');
  // 历史无 owner 行在 AI 上下文中仍按家庭历史可见（乙可见更新后的城市）
  const ctxB = buildLifeContext(ctx.db, { ownerId: ctx.b.id, memberName: '乙', message: '看看我的旅行足迹', nowMs: Date.parse('2026-12-20T04:00:00.000Z'), charBudget: 4000 }).text;
  assert.ok(ctxB.includes('老城新貌'), ctxB);
});

test('trip_memories 等子表没有 rev 列（schema 事实），其写入仍受父行程可见性约束', async () => {
  const ctx = await setup();
  const cols = (table: string) => (ctx.db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>).map((c) => c.name);
  assert.equal(cols('trips').includes('rev'), true);
  assert.equal(cols('trip_memories').includes('rev'), false);
  assert.equal(cols('trip_participants').includes('rev'), false);

  // 乙创建私人行程，甲无法向其中写入回忆或同行关系（跟随父行程可见性 → 404）
  assert.equal((await putTrip(ctx, ctx.b, { id: 'trip-b-self', city_name: '秘密城', start_date: '2026-11-01', visibility: 'self' })).status, 201);
  const mem = await call(ctx.app, 'PUT', '/api/trip-memories', ctx.a, { id: 'mem-evil', trip_id: 'trip-b-self', content: '越权写入' });
  assert.equal(mem.status, 403, `甲不应能向乙的私人行程写回忆: ${JSON.stringify(mem.body)}`);
  assert.equal(mem.body.error, 'forbidden');
  assert.equal(ctx.db.prepare(`SELECT COUNT(*) AS n FROM trip_memories WHERE id = 'mem-evil'`).get().n, 0);
  const list = await call(ctx.app, 'GET', '/api/trip-memories', ctx.a);
  assert.equal(list.status, 200);
  assert.ok(!(list.body.rows as any[]).some((r) => r.trip_id === 'trip-b-self'));
});
