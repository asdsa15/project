/**
 * P0-A / P1-A 服务端回归：实例身份 + 能力宣告 + 请求可观测性 + POST /api/sync/pull 批量只读拉取。
 * 自包含：临时目录 + 空白 SQLite，不触碰真实库、不联网。
 * 运行：cd server && npx tsx --test test/sync-pull.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const APP_VERSION_FOR_TEST = (readFileSync(new URL('../../app/pubspec.yaml', import.meta.url), 'utf8').match(/^version:\s*([^+\s]+)/m)?.[1] ?? '');

// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-syncpull-test-'));
const ADMIN_KEY = 'lof_syncpull_admin_key_0123456789abcdef';
const ADMIN_NAME = '同步测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { todayCnDate } = await import('../src/lib/briefing.js');

// 2) 公共工具
type Method = 'GET' | 'POST' | 'PUT' | 'DELETE';
type Member = { id: string; name: string; role: string; key: string };
type Ctx = { app: any; db: any; dir: string; admin: Member; a: Member; b: Member };
type Res = { status: number; body: any; headers: Record<string, unknown> };

const cleanups: Array<() => Promise<void> | void> = [];
let caseSeq = 0;

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* ignore */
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

async function call(
  app: any,
  method: Method,
  url: string,
  who?: Member | null,
  payload?: unknown,
  extraHeaders: Record<string, string> = {},
): Promise<Res> {
  const headers: Record<string, string> = { ...extraHeaders };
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
  return { status: res.statusCode, body, headers: res.headers as Record<string, unknown> };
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
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');
  const admin: Member = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  const mk = async (name: string): Promise<Member> => {
    const r = await call(app, 'POST', '/api/members', admin, { name });
    assert.equal(r.status, 201, `创建成员 ${name} 失败: ${JSON.stringify(r.body)}`);
    return { id: r.body.id, name: r.body.name, role: r.body.role, key: r.body.api_key };
  };
  const a = await mk('甲');
  const b = await mk('乙');
  const ctx: Ctx = { app, db, dir, admin, a, b };
  cleanups.push(async () => {
    await ctx.app.close();
    closeDb();
    rmSync(dir, { recursive: true, force: true });
  });
  return ctx;
}

const pull = (ctx: Ctx, who: Member | null, body: unknown, headers: Record<string, string> = {}) =>
  call(ctx.app, 'POST', '/api/sync/pull', who, body, headers);

/** 直接 SQL 批量插入 transactions（触发器分配 change_seq） */
function insertTxRows(
  ctx: Ctx,
  ownerId: string,
  count: number,
  opts: { prefix?: string; note?: string } = {},
): string[] {
  const prefix = opts.prefix ?? 'tx';
  const stmt = ctx.db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', 'test', 'manual', 'confirmed', ?, ?, ?, ?)`,
  );
  const ts = '2026-06-01T00:00:00.000Z';
  const ids: string[] = [];
  ctx.db.transaction(() => {
    for (let i = 0; i < count; i += 1) {
      const id = `${prefix}-${String(i).padStart(4, '0')}`;
      ids.push(id);
      stmt.run(id, ownerId, 10 + i, opts.note ?? `note ${i}`, ts, ts, ts);
    }
  })();
  return ids;
}

function insertTodoRows(ctx: Ctx, ownerId: string, count: number, prefix = 'todo'): string[] {
  const stmt = ctx.db.prepare(`INSERT INTO todos (id, owner_id, title, created_at, updated_at) VALUES (?, ?, ?, ?, ?)`);
  const ts = '2026-06-01T00:00:00.000Z';
  const ids: string[] = [];
  ctx.db.transaction(() => {
    for (let i = 0; i < count; i += 1) {
      const id = `${prefix}-${String(i).padStart(4, '0')}`;
      ids.push(id);
      stmt.run(id, ownerId, `待办 ${i}`, ts, ts);
    }
  })();
  return ids;
}

function insertTripRow(ctx: Ctx, id: string, ownerId: string, city = '杭州'): void {
  const ts = '2026-06-01T00:00:00.000Z';
  ctx.db
    .prepare(
      `INSERT INTO trips (id, city_name, start_date, owner_id, visibility, rev, created_at, updated_at)
       VALUES (?, ?, '2026-07-01', ?, 'family', 1, ?, ?)`,
    )
    .run(id, city, ownerId, ts, ts);
}

const counterNow = (ctx: Ctx): number =>
  (ctx.db.prepare('SELECT value FROM sync_counter WHERE id = 1').get() as { value: number }).value;

const ISO_UTC = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/;

/** 解码 p1. 游标并修改数组元素后重新编码 */
function mutateCursor(cursor: string, mutate: (arr: any[]) => void): string {
  assert.ok(cursor.startsWith('p1.'), '应返回 p1. 游标');
  const arr = JSON.parse(Buffer.from(cursor.slice(3), 'base64url').toString('utf8'));
  mutate(arr);
  return 'p1.' + Buffer.from(JSON.stringify(arr), 'utf8').toString('base64url');
}

// 3) 用例
test('P0-A：/api/me 能力与实例字段、/healthz 实例字段、未认证 401、x-request-id 等响应头', async () => {
  const ctx = await setup();

  // 未认证 → 401，仍带可观测性响应头
  const anon = await pull(ctx, null, { protocol: 1, resources: [] }, { 'x-request-id': 'anon-req_1.2:3' });
  assert.equal(anon.status, 401);
  assert.equal(anon.body.error, 'unauthorized');
  assert.equal(anon.headers['x-request-id'], 'anon-req_1.2:3');
  assert.match(String(anon.headers['x-server-time']), ISO_UTC);
  assert.ok(Number.isFinite(Number(anon.headers['x-processing-ms'])) && Number(anon.headers['x-processing-ms']) >= 0);

  // /api/me：保留 member，追加 server_time/instance/generation/capabilities/perm_versions
  const me = await call(ctx.app, 'GET', '/api/me', ctx.a);
  assert.equal(me.status, 200);
  assert.equal(me.body.member.id, ctx.a.id);
  assert.equal(me.body.member.name, ctx.a.name);
  assert.equal(me.body.member.role, 'member');
  assert.match(me.body.server_time, ISO_UTC);
  assert.equal(typeof me.body.instance, 'string');
  assert.ok(me.body.instance.length > 0);
  assert.equal(me.body.generation, 1);
  assert.deepEqual(me.body.capabilities, { sync_pull: 1 });
  assert.deepEqual(me.body.perm_versions, { trips: 0 });

  // /healthz 最小化（§13.4 V7）：只保留 status/time，不再暴露成员数 / 实例 / 版本明细
  const hz = await call(ctx.app, 'GET', '/healthz', null);
  assert.equal(hz.status, 200);
  assert.equal(hz.body.status, 'ok');
  assert.equal(typeof hz.body.time, 'string');
  for (const hidden of ['db', 'members', 'version', 'instance', 'generation']) {
    assert.equal(hz.body[hidden], undefined, `/healthz 不应再返回 ${hidden}`);
  }
  assert.match(String(hz.headers['x-request-id']), /^[0-9a-f-]{36}$/);
  assert.match(String(hz.headers['x-server-time']), ISO_UTC);
  assert.ok(Number.isFinite(Number(hz.headers['x-processing-ms'])));

  // 鉴权诊断端：普通成员 403，管理员可取到实例代次/成员数/版本/备份状态等明细
  const diagMember = await call(ctx.app, 'GET', '/api/diagnostics/health', ctx.a);
  assert.equal(diagMember.status, 403);
  const diag = await call(ctx.app, 'GET', '/api/diagnostics/health', ctx.admin);
  assert.equal(diag.status, 200);
  assert.equal(diag.body.status, 'ok');
  assert.equal(diag.body.db, 'ok');
  assert.equal(diag.body.version, APP_VERSION_FOR_TEST);
  assert.equal(diag.body.instance, me.body.instance);
  assert.equal(diag.body.generation, 1);
  assert.equal(typeof diag.body.members, 'number');
  assert.equal(typeof diag.body.uptime_ms, 'number');
  assert.ok(diag.body.backup && typeof diag.body.backup.effective_keep === 'number');
  assert.equal(diag.body.backup.timezone, 'Asia/Shanghai');

  // x-request-id：合法头原样沿用（并回显在响应体 request_id）
  const okReq = await pull(ctx, ctx.a, { protocol: 1, resources: [] }, { 'x-request-id': 'client-req_ABC:123' });
  assert.equal(okReq.status, 200);
  assert.equal(okReq.headers['x-request-id'], 'client-req_ABC:123');
  assert.equal(okReq.body.request_id, 'client-req_ABC:123');
  assert.match(okReq.body.server_time, ISO_UTC);
  assert.equal(okReq.body.instance, me.body.instance);
  assert.equal(okReq.body.generation, 1);
  assert.equal(okReq.body.protocol, 1);
  assert.deepEqual(okReq.body.member, { id: ctx.a.id, name: ctx.a.name, role: ctx.a.role });
  assert.equal(typeof okReq.body.timings_ms.total, 'number');
  assert.equal(typeof okReq.body.timings_ms.sql, 'number');

  // x-request-id：非法头（空格/特殊字符/过长）不沿用，回退为生成 UUID
  for (const bad of ['bad id!', 'a'.repeat(81), 'bad/slash'] ) {
    const r = await pull(ctx, ctx.a, { protocol: 1, resources: [] }, { 'x-request-id': bad });
    assert.equal(r.status, 200);
    assert.notEqual(r.headers['x-request-id'], bad);
    assert.match(String(r.headers['x-request-id']), /^[0-9a-f-]{36}$/);
    assert.equal(r.body.request_id, r.headers['x-request-id']);
    assert.ok(Number.isFinite(Number(r.headers['x-processing-ms'])));
  }

  // 能力公告后实例 id 持久化：同库重启（closeDb 重建 app）实例不变
  const instBefore = me.body.instance;
  await ctx.app.close();
  closeDb();
  const app2 = await buildApp();
  ctx.app = app2;
  const me2 = await call(app2, 'GET', '/api/me', ctx.a);
  assert.equal(me2.body.instance, instBefore, '重启后实例 id 应保持持久化不变');
  assert.equal(me2.body.generation, 1);
});

test('稳定态 unchanged / 增量 after_seq / 软删除行携带 deleted_at / 私有可见性隔离', async () => {
  const ctx = await setup();

  // 0 行：unchanged，_next_seq = H
  const empty = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  assert.equal(empty.status, 200);
  let r = empty.body.results[0];
  assert.equal(r.resource, 'transactions');
  assert.equal(r.status, 'unchanged');
  assert.deepEqual(r.rows, []);
  assert.equal(r.has_more, false);
  assert.equal(r.next_cursor, null);
  assert.equal(r.next_seq, counterNow(ctx));
  assert.equal(r.upper_bound, counterNow(ctx));
  assert.equal(r.perm_changed, false);

  // 新增 2 条（POST /api/transactions 不支持，使用 PUT）
  const put1 = await call(ctx.app, 'PUT', '/api/transactions', ctx.a, {
    id: 'tx-1', amount: 12.5, type: 'expense', occurred_at: '2026-06-01T00:00:00.000Z',
  });
  const put2 = await call(ctx.app, 'PUT', '/api/transactions', ctx.a, {
    id: 'tx-2', amount: 30, type: 'expense', occurred_at: '2026-06-02T00:00:00.000Z',
  });
  assert.ok([200, 201].includes(put1.status) && [200, 201].includes(put2.status));
  const H1 = counterNow(ctx);

  const inc1 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  r = inc1.body.results[0];
  assert.equal(r.status, 'ok');
  assert.equal(r.rows.length, 2);
  assert.deepEqual(r.rows.map((x: any) => x.id).sort(), ['tx-1', 'tx-2']);
  assert.equal(r.next_seq, H1);
  assert.equal(r.has_more, false);
  assert.equal(r.next_cursor, null);
  assert.ok(r.rows.every((x: any) => typeof x.change_seq === 'number' && x.change_seq <= H1));

  // 水位到 H1 后再拉：unchanged
  const atH1 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: H1 }] });
  assert.equal(atH1.body.results[0].status, 'unchanged');
  assert.equal(atH1.body.results[0].next_seq, H1);

  // 其他成员看不到甲私有交易（可见性规则与旧接口一致）
  const other = await pull(ctx, ctx.b, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  assert.equal(other.body.results[0].status, 'unchanged');

  // 更新 tx-1 → 增量只返回 tx-1（新值）
  const upd = await call(ctx.app, 'PUT', '/api/transactions', ctx.a, {
    id: 'tx-1', amount: 99.9, type: 'expense', occurred_at: '2026-06-01T00:00:00.000Z',
    updated_at: '2099-01-01T00:00:00.000Z',
  });
  assert.ok([200, 201].includes(upd.status));
  const H2 = counterNow(ctx);
  assert.ok(H2 > H1);
  const inc2 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: H1 }] });
  r = inc2.body.results[0];
  assert.equal(r.status, 'ok');
  assert.equal(r.rows.length, 1);
  assert.equal(r.rows[0].id, 'tx-1');
  assert.equal(r.rows[0].amount, 99.9);
  assert.equal(r.next_seq, H2);

  // 软删除 tx-2 → 增量返回软删行（带 deleted_at，与旧 keyset 语义一致）
  const del = await call(ctx.app, 'DELETE', '/api/transactions/tx-2', ctx.a);
  assert.equal(del.status, 200);
  const H3 = counterNow(ctx);
  const inc3 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: H2 }] });
  r = inc3.body.results[0];
  assert.equal(r.status, 'ok');
  assert.equal(r.rows.length, 1);
  assert.equal(r.rows[0].id, 'tx-2');
  assert.equal(typeof r.rows[0].deleted_at, 'string');
  assert.ok(r.rows[0].deleted_at.length > 0);
  assert.equal(r.next_seq, H3);
});

test('分页：单资源 500 行上限 + next_cursor 续页；游标绑定校验；after_seq 回退重建；非法游标', async () => {
  const ctx = await setup();
  const ids = insertTxRows(ctx, ctx.a.id, 501);
  const H = counterNow(ctx);

  const p1 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  assert.equal(p1.status, 200);
  const r1 = p1.body.results[0];
  assert.equal(r1.status, 'ok');
  assert.equal(r1.rows.length, 500);
  assert.equal(r1.has_more, true);
  assert.equal(typeof r1.next_cursor, 'string');
  assert.ok(r1.next_cursor.startsWith('p1.'));
  assert.equal(r1.next_seq, H);
  assert.equal(r1.upper_bound, H);
  const cursor1: string = r1.next_cursor;
  assert.deepEqual(r1.rows.map((x: any) => x.id), ids.slice(0, 500).sort());

  // 续页：1 行收尾，has_more=false、next_cursor=null
  const p2 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: cursor1 }] });
  const r2 = p2.body.results[0];
  assert.equal(r2.status, 'ok');
  assert.equal(r2.rows.length, 1);
  assert.equal(r2.rows[0].id, 'tx-0500');
  assert.equal(r2.has_more, false);
  assert.equal(r2.next_cursor, null);
  assert.equal(r2.next_seq, H);

  // 游标绑定校验：instance / member / perm / H / resource 任一不匹配 → rebuild_required
  const wrongInstance = mutateCursor(cursor1, (arr) => { arr[1] = 'another-instance-id'; });
  const rInst = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: wrongInstance }] });
  assert.equal(rInst.body.results[0].status, 'rebuild_required');
  assert.deepEqual(rInst.body.results[0].rows, []);

  const rMember = await pull(ctx, ctx.b, { protocol: 1, resources: [{ resource: 'transactions', cursor: cursor1 }] });
  assert.equal(rMember.body.results[0].status, 'rebuild_required');

  const wrongPerm = mutateCursor(cursor1, (arr) => { arr[3] = 1; });
  const rPerm = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: wrongPerm }] });
  assert.equal(rPerm.body.results[0].status, 'rebuild_required');

  const wrongH = mutateCursor(cursor1, (arr) => { arr[4] = Number(arr[4]) + 50; });
  const rH = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: wrongH }] });
  assert.equal(rH.body.results[0].status, 'rebuild_required');

  // resource 不匹配：把 transactions 游标用于 goals（同为 id 单主键）
  const rRes = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'goals', cursor: cursor1 }] });
  assert.equal(rRes.body.results[0].status, 'rebuild_required');

  // 非法/旧格式游标 → 单资源 error invalid_cursor，不影响整批（200）
  for (const badCursor of ['p1.not-a-json', 'v1.' + Buffer.from(JSON.stringify(['transactions', 1, 'tx'])).toString('base64url')]) {
    const bad = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: badCursor }] });
    assert.equal(bad.status, 200);
    assert.equal(bad.body.results[0].status, 'error');
    assert.equal(bad.body.results[0].error.code, 'invalid_cursor');
    assert.equal(bad.body.results[0].has_more, false);
  }

  // after_seq > H（序号回退/恢复旧备份）→ rebuild_required
  const regress = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: H + 100 }] });
  assert.equal(regress.body.results[0].status, 'rebuild_required');
  assert.equal(regress.body.results[0].has_more, false);
  assert.equal(regress.body.results[0].next_seq, H);

  // 同序按主键稳定推进：501 行同 change_seq，跨页无重无漏
  const ctx2 = await setup();
  const ts = '2026-06-01T00:00:00.000Z';
  const ins = ctx2.db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at, change_seq)
     VALUES (?, ?, 1, 'expense', ?, ?, ?, 9000)`,
  );
  ctx2.db.transaction(() => {
    for (let i = 0; i < 501; i += 1) ins.run(`same-${String(i).padStart(4, '0')}`, ctx2.a.id, ts, ts, ts);
  })();
  ctx2.db.prepare('UPDATE sync_counter SET value = 9000 WHERE id = 1').run();
  const s1 = await pull(ctx2, ctx2.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 8999 }] });
  const sr1 = s1.body.results[0];
  assert.equal(sr1.status, 'ok');
  assert.equal(sr1.rows.length, 500);
  assert.equal(sr1.has_more, true);
  assert.equal(sr1.next_seq, 9000);
  const sids1 = sr1.rows.map((x: any) => x.id);
  assert.deepEqual(sids1, Array.from({ length: 500 }, (_, i) => `same-${String(i).padStart(4, '0')}`));
  const s2 = await pull(ctx2, ctx2.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: sr1.next_cursor }] });
  const sr2 = s2.body.results[0];
  assert.equal(sr2.status, 'ok');
  assert.equal(sr2.rows.length, 1);
  assert.equal(sr2.rows[0].id, 'same-0500');
  assert.equal(sr2.has_more, false);
  assert.equal(new Set([...sids1, sr2.rows[0].id]).size, 501);
});

test('预算：整包 1000 行上限（后续资源 deferred）；512KiB 字节预算截断续页；超大单行 too_large', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 600, { prefix: 'btx' });
  insertTodoRows(ctx, ctx.a.id, 600, 'btodo');
  insertTodoRows(ctx, ctx.a.id, 5, 'extra');

  const res = await pull(ctx, ctx.a, {
    protocol: 1,
    resources: [
      { resource: 'transactions', after_seq: 0 },
      { resource: 'todos', after_seq: 0 },
      { resource: 'goals', after_seq: 0 },
    ],
  });
  assert.equal(res.status, 200);
  const [rt, rtodo, rgoal] = res.body.results;
  assert.equal(rt.status, 'ok');
  assert.equal(rt.rows.length, 500);
  assert.equal(rt.has_more, true);
  assert.equal(typeof rt.next_cursor, 'string');
  assert.equal(rtodo.status, 'ok');
  assert.equal(rtodo.rows.length, 500, '第二资源只能用剩余 500 行预算');
  assert.equal(rtodo.has_more, true);
  assert.equal(typeof rtodo.next_cursor, 'string');
  assert.equal(rt.rows.length + rtodo.rows.length, 1000);
  assert.equal(rgoal.status, 'deferred');
  assert.deepEqual(rgoal.rows, []);
  assert.equal(rgoal.has_more, true);
  assert.equal(rgoal.next_cursor, null);
  assert.equal(rgoal.next_seq, rt.next_seq);

  // 512KiB 字节预算：6 行 × ~100KB → 首页按体积截断，续页收尾
  const ctx2 = await setup();
  const bigNote = 'x'.repeat(100_000);
  const bigIds = insertTxRows(ctx2, ctx2.a.id, 6, { prefix: 'big', note: bigNote });
  const bp1 = await pull(ctx2, ctx2.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  const br1 = bp1.body.results[0];
  assert.equal(br1.status, 'ok');
  assert.ok(br1.rows.length >= 1 && br1.rows.length < 6, `应因字节预算截断，实际 ${br1.rows.length}`);
  assert.equal(br1.has_more, true);
  assert.equal(typeof br1.next_cursor, 'string');
  assert.ok(Buffer.byteLength(JSON.stringify(br1.rows), 'utf8') <= 512 * 1024);
  const collected: string[] = br1.rows.map((x: any) => x.id);
  let cur: string | null = br1.next_cursor;
  let guard = 0;
  while (cur && guard < 10) {
    guard += 1;
    const page = await pull(ctx2, ctx2.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: cur }] });
    const rr = page.body.results[0];
    assert.equal(rr.status, 'ok');
    for (const row of rr.rows) {
      assert.ok(Buffer.byteLength(JSON.stringify(row), 'utf8') < 512 * 1024);
      collected.push(row.id);
    }
    cur = rr.has_more ? rr.next_cursor : null;
  }
  assert.deepEqual([...collected].sort(), [...bigIds].sort(), '按字节预算续页后应不重不漏拿到全部 6 行');
  assert.equal(new Set(collected).size, 6);

  // 超大单行（> 512KiB 序列化）：too_large，不返回行
  const ctx3 = await setup();
  insertTxRows(ctx3, ctx3.a.id, 1, { prefix: 'huge', note: 'y'.repeat(600_000) });
  const huge = await pull(ctx3, ctx3.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  const hr = huge.body.results[0];
  assert.equal(huge.status, 200);
  assert.equal(hr.status, 'too_large');
  assert.deepEqual(hr.rows, []);
  assert.equal(hr.has_more, false);
  assert.equal(hr.next_cursor, null);
  assert.equal(typeof hr.error?.code, 'string');
  assert.ok(hr.error.code.length > 0);
});

test('priority 顺序、未知资源 forbidden、单资源错误隔离、请求体校验 400', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 2);
  insertTodoRows(ctx, ctx.a.id, 2);

  // priority：todos 在请求中排第二，但响应/处理顺序提前
  const pr = await pull(ctx, ctx.a, {
    protocol: 1,
    priority: ['todos'],
    resources: [
      { resource: 'transactions', after_seq: 0 },
      { resource: 'todos', after_seq: 0 },
    ],
  });
  assert.equal(pr.status, 200);
  assert.deepEqual(pr.body.results.map((x: any) => x.resource), ['todos', 'transactions']);
  assert.equal(pr.body.results[0].status, 'ok');
  assert.equal(pr.body.results[0].rows.length, 2);
  assert.equal(pr.body.results[1].status, 'ok');
  assert.equal(pr.body.results[1].rows.length, 2);

  // 未知资源 → forbidden + unknown_resource，其他资源照常执行
  const unk = await pull(ctx, ctx.a, {
    protocol: 1,
    resources: [
      { resource: 'not_a_real_resource', after_seq: 0 },
      { resource: 'transactions', after_seq: 0 },
    ],
  });
  assert.equal(unk.status, 200);
  const ur = unk.body.results.find((x: any) => x.resource === 'not_a_real_resource');
  assert.equal(ur.status, 'forbidden');
  assert.equal(ur.error.code, 'unknown_resource');
  assert.deepEqual(ur.rows, []);
  assert.equal(unk.body.results.find((x: any) => x.resource === 'transactions').status, 'ok');

  // 单资源不可用（缺表）→ error resource_unavailable，不拖垮其他资源、不返回 500
  ctx.db.exec('ALTER TABLE todos RENAME TO todos__broken_tmp');
  try {
    const iso = await pull(ctx, ctx.a, {
      protocol: 1,
      resources: [
        { resource: 'todos', after_seq: 0 },
        { resource: 'transactions', after_seq: 0 },
      ],
    });
    assert.equal(iso.status, 200);
    const tr = iso.body.results.find((x: any) => x.resource === 'todos');
    assert.equal(tr.status, 'error');
    assert.equal(tr.error.code, 'resource_unavailable');
    assert.equal(tr.has_more, false);
    assert.equal(iso.body.results.find((x: any) => x.resource === 'transactions').status, 'ok');
  } finally {
    ctx.db.exec('ALTER TABLE todos__broken_tmp RENAME TO todos');
  }

  // 非法请求体 → 400 invalid_body
  for (const badBody of [
    {},
    { protocol: 2, resources: [] },
    { protocol: 1 },
    { protocol: 1, resources: [{ resource: 'transactions', after_seq: 1, cursor: 'p1.x' }] },
    { protocol: 1, resources: [{ resource: 'transactions', after_seq: -1 }] },
    { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }, { resource: 'transactions', after_seq: 1 }] },
    { protocol: 1, resources: 'transactions' },
  ]) {
    const bad = await pull(ctx, ctx.a, badBody);
    assert.equal(bad.status, 400, `应 400: ${JSON.stringify(badBody)} -> ${bad.status} ${JSON.stringify(bad.body)}`);
    assert.equal(bad.body.error, 'invalid_body');
  }
});

test('实例不匹配：全部 rebuild_required + instance_changed；rebuild 参数强制重建', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 2);
  insertTripRow(ctx, 'trip-1', ctx.a.id);
  const me = await call(ctx.app, 'GET', '/api/me', ctx.a);
  const currentInstance: string = me.body.instance;

  const mismatch = await pull(ctx, ctx.a, {
    protocol: 1,
    instance: 'stale-instance-id',
    resources: [
      { resource: 'transactions', after_seq: 0 },
      { resource: 'trips', after_seq: 0 },
    ],
  });
  assert.equal(mismatch.status, 200);
  assert.equal(mismatch.body.instance, currentInstance);
  assert.equal(mismatch.body.instance_changed, true);
  assert.equal(mismatch.body.results.length, 2);
  for (const r of mismatch.body.results) {
    assert.equal(r.status, 'rebuild_required');
    assert.deepEqual(r.rows, []);
    assert.equal(r.has_more, false);
    assert.equal(r.next_cursor, null);
  }

  // instance 为空或等于当前实例：正常增量，instance_changed=false
  for (const ping of ['', currentInstance]) {
    const ok = await pull(ctx, ctx.a, {
      protocol: 1,
      instance: ping,
      resources: [{ resource: 'transactions', after_seq: 0 }],
    });
    assert.equal(ok.body.instance_changed, false);
    assert.equal(ok.body.results[0].status, 'ok');
    assert.equal(ok.body.results[0].rows.length, 2);
  }

  // rebuild 参数：指定资源强制重建，其他资源照常
  const rb = await pull(ctx, ctx.a, {
    protocol: 1,
    rebuild: ['trips'],
    resources: [
      { resource: 'transactions', after_seq: 0 },
      { resource: 'trips', after_seq: 0 },
    ],
  });
  const rTrips = rb.body.results.find((x: any) => x.resource === 'trips');
  const rTx = rb.body.results.find((x: any) => x.resource === 'transactions');
  assert.equal(rTrips.status, 'rebuild_required');
  assert.deepEqual(rTrips.rows, []);
  assert.equal(rTx.status, 'ok');
  assert.equal(rTx.rows.length, 2);
});

test('权限版本：trips 可见性变化后 after_seq 全量快照带 perm_changed；旧游标被拒 rebuild_required', async () => {
  const ctx = await setup();
  // 甲创建家庭行程
  const created = await call(ctx.app, 'PUT', '/api/trips', ctx.a, {
    id: 'trip-perm', city_name: '西安', start_date: '2026-08-01', visibility: 'family',
  });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  assert.equal(created.body.row.rev, 1);

  // 收窄为 self：全员的 trips 权限版本 0 → 1
  const narrowed = await call(ctx.app, 'PUT', '/api/trips', ctx.a, {
    id: 'trip-perm', visibility: 'self', rev: 1,
  });
  assert.equal(narrowed.status, 200, JSON.stringify(narrowed.body));
  const meA = await call(ctx.app, 'GET', '/api/me', ctx.a);
  assert.equal(meA.body.perm_versions.trips, 1);
  const H2 = counterNow(ctx);

  // 旧端带 perm_versions.trips=0 + after_seq=H2（正常应 unchanged）→ 强制 after_seq=0 全量快照，perm_changed=true
  const forced = await pull(ctx, ctx.a, {
    protocol: 1,
    perm_versions: { trips: 0 },
    resources: [{ resource: 'trips', after_seq: H2 }],
  });
  assert.equal(forced.status, 200);
  assert.equal(forced.body.perm_versions.trips, 1);
  const fr = forced.body.results[0];
  assert.equal(fr.status, 'ok');
  assert.equal(fr.perm_changed, true);
  assert.equal(fr.rows.length, 1);
  assert.equal(fr.rows[0].id, 'trip-perm');
  assert.equal(fr.rows[0].visibility, 'self');
  assert.equal(fr.next_seq, H2);

  // 请求未提供 perm_versions（无已知基线）：不强制重建、perm_changed=false
  const noBaseline = await pull(ctx, ctx.a, {
    protocol: 1,
    resources: [{ resource: 'trips', after_seq: H2 }],
  });
  assert.equal(noBaseline.body.results[0].status, 'unchanged');
  assert.equal(noBaseline.body.results[0].perm_changed, false);

  // 已知版本等于当前版本：不强制，after_seq=H2 → unchanged，perm_changed=false
  const sameVer = await pull(ctx, ctx.a, {
    protocol: 1,
    perm_versions: { trips: 1 },
    resources: [{ resource: 'trips', after_seq: H2 }],
  });
  assert.equal(sameVer.body.results[0].status, 'unchanged');
  assert.equal(sameVer.body.results[0].perm_changed, false);

  // 批量插入 501 条家庭行程（当前成员可见），建立跨页游标
  const ins = ctx.db.prepare(
    `INSERT INTO trips (id, city_name, start_date, owner_id, visibility, rev, created_at, updated_at)
     VALUES (?, ?, '2026-07-01', ?, 'family', 1, ?, ?)`,
  );
  const ts = '2026-06-01T00:00:00.000Z';
  ctx.db.transaction(() => {
    for (let i = 0; i < 501; i += 1) ins.run(`bulk-${String(i).padStart(4, '0')}`, '城', ctx.a.id, ts, ts);
  })();
  const page1 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'trips', after_seq: 0 }] });
  const pr1 = page1.body.results[0];
  assert.equal(pr1.status, 'ok');
  assert.equal(pr1.rows.length, 500);
  assert.equal(pr1.has_more, true);
  const cursorBefore: string = pr1.next_cursor;
  assert.ok(cursorBefore.startsWith('p1.'));

  // 翻页中途权限变化：把一条批量行程改为 self（甲为 owner，仍可见自己）→ 全员 trips 版本 1 → 2
  const bump = await call(ctx.app, 'PUT', '/api/trips', ctx.a, {
    id: 'bulk-0000', visibility: 'self', rev: 1,
  });
  assert.equal(bump.status, 200, JSON.stringify(bump.body));
  assert.equal((await call(ctx.app, 'GET', '/api/me', ctx.a)).body.perm_versions.trips, 2);

  // 旧游标（绑定 permVersion=1）→ rebuild_required
  const stale = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'trips', cursor: cursorBefore }] });
  assert.equal(stale.body.results[0].status, 'rebuild_required');
  assert.deepEqual(stale.body.results[0].rows, []);

  // 同时携带旧 perm_versions 基线 + 游标（即使游标版本与当前一致）→ 仍 rebuild_required
  const page2 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'trips', after_seq: 0 }] });
  const cursorFresh: string = page2.body.results[0].next_cursor;
  assert.ok(page2.body.results[0].has_more === true && cursorFresh.startsWith('p1.'));
  const staleBaseline = await pull(ctx, ctx.a, {
    protocol: 1,
    perm_versions: { trips: 1 },
    resources: [{ resource: 'trips', cursor: cursorFresh }],
  });
  assert.equal(staleBaseline.body.results[0].status, 'rebuild_required');
});

test('H 上界快照：翻页期间新写入（change_seq > H）本轮不返回，下一轮 after_seq=H 才拿到', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 501);
  const p1 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: 0 }] });
  const r1 = p1.body.results[0];
  assert.equal(r1.status, 'ok');
  assert.equal(r1.rows.length, 500);
  assert.equal(r1.has_more, true);
  const H1: number = r1.next_seq;
  const cursor1: string = r1.next_cursor;

  // 翻页中途新增一行（change_seq = H1 + 1）
  insertTxRows(ctx, ctx.a.id, 1, { prefix: 'mid' });
  const H2 = counterNow(ctx);
  assert.ok(H2 > H1);

  // 续页仍绑定旧 H1：不返回 mid 新行，next_seq 保持 H1（不得用最新全局计数器替代 H）
  const p2 = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', cursor: cursor1 }] });
  const r2 = p2.body.results[0];
  assert.equal(r2.status, 'ok');
  assert.equal(r2.rows.length, 1);
  assert.equal(r2.rows[0].id, 'tx-0500');
  assert.equal(r2.has_more, false);
  assert.equal(r2.next_seq, H1);
  assert.equal(r2.upper_bound, H1);
  assert.ok(!r2.rows.some((x: any) => x.id === 'mid-0000'));

  // 下一轮：after_seq = H1（已提交水位）拿到 mid 新行
  const nextRound = await pull(ctx, ctx.a, { protocol: 1, resources: [{ resource: 'transactions', after_seq: H1 }] });
  const r3 = nextRound.body.results[0];
  assert.equal(r3.status, 'ok');
  assert.deepEqual(r3.rows.map((x: any) => x.id), ['mid-0000']);
  assert.equal(r3.next_seq, H2);
});

test('want_members + want_briefing：只读复用既有结果（不生成简报、不写库）；缺省 not_requested', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 1);

  const before = {
    counter: counterNow(ctx),
    briefings: (ctx.db.prepare('SELECT COUNT(*) AS c FROM daily_briefings').get() as { c: number }).c,
    permRows: (ctx.db.prepare('SELECT COUNT(*) AS c FROM resource_perm_versions').get() as { c: number }).c,
  };

  const res = await pull(ctx, ctx.a, {
    protocol: 1,
    want_members: true,
    want_briefing: true,
    resources: [{ resource: 'transactions', after_seq: 0 }],
  });
  assert.equal(res.status, 200);
  // members：与 GET /api/family/members 同形状
  assert.equal(res.body.members.status, 'ok');
  assert.ok(Array.isArray(res.body.members.items));
  const mIds = res.body.members.items.map((m: any) => m.id);
  assert.ok(mIds.includes(ctx.admin.id) && mIds.includes(ctx.a.id) && mIds.includes(ctx.b.id));
  for (const m of res.body.members.items) {
    assert.deepEqual(Object.keys(m).sort(), ['avatar_url', 'id', 'is_online', 'last_seen_at', 'name', 'role']);
    assert.equal(typeof m.is_online, 'boolean');
  }
  // briefing：无行 → not_found，不生成
  assert.equal(res.body.briefing.status, 'not_found');
  assert.equal(res.body.briefing.today, todayCnDate());
  assert.equal(res.body.briefing.is_today, false);
  assert.equal(res.body.briefing.is_shared, false);
  assert.equal(res.body.briefing.briefing, null);

  // 只读：未生成简报、未写权限版本、计数器不变
  assert.equal((ctx.db.prepare('SELECT COUNT(*) AS c FROM daily_briefings').get() as { c: number }).c, before.briefings);
  assert.equal((ctx.db.prepare('SELECT COUNT(*) AS c FROM resource_perm_versions').get() as { c: number }).c, before.permRows);
  assert.equal(counterNow(ctx), before.counter);

  // 已有简报行（直接写入）：只读返回同一结果，不修改 updated_at
  const today = todayCnDate();
  const ts = '2026-06-01T00:00:00.000Z';
  ctx.db
    .prepare(
      `INSERT INTO daily_briefings (id, owner_id, brief_date, weather_tip, status, created_at, updated_at)
       VALUES ('brief-ro', ?, ?, '晴', 'ok', ?, ?)`,
    )
    .run(ctx.a.id, today, ts, ts);
  const counterBeforeFetch = counterNow(ctx);
  const res2 = await pull(ctx, ctx.a, { protocol: 1, want_briefing: true, resources: [] });
  assert.equal(res2.status, 200);
  assert.equal(res2.body.members.status, 'not_requested');
  assert.equal(res2.body.briefing.status, 'ok');
  assert.equal(res2.body.briefing.today, today);
  assert.equal(res2.body.briefing.is_today, true);
  assert.equal(res2.body.briefing.is_shared, false);
  assert.equal(res2.body.briefing.briefing.id, 'brief-ro');
  assert.equal(res2.body.briefing.briefing.brief_date, today);
  const rowAfter = ctx.db.prepare(`SELECT updated_at FROM daily_briefings WHERE id = 'brief-ro'`).get() as { updated_at: string };
  assert.equal(rowAfter.updated_at, ts, '批量接口不得改写简报行');
  assert.equal(counterNow(ctx), counterBeforeFetch, '只读请求不得推进同步计数器');
  assert.equal(res2.body.results.length, 0);
});

test('旧 GET /api/:resource keyset 协议行为保持不变（v1. 游标互不混用，ETag/304 保留）', async () => {
  const ctx = await setup();
  insertTxRows(ctx, ctx.a.id, 3);

  const p1 = await call(ctx.app, 'GET', '/api/transactions?after_seq=0&limit=2', ctx.a);
  assert.equal(p1.status, 200);
  assert.equal(p1.body.rows.length, 2);
  assert.equal(typeof p1.body.next_cursor, 'string');
  assert.ok(p1.body.next_cursor.startsWith('v1.'));
  assert.equal(p1.body.has_more, true);
  assert.equal(typeof p1.body.next_seq, 'number');
  assert.equal(typeof p1.body.cursor, 'string');

  const p2 = await call(
    ctx.app,
    'GET',
    `/api/transactions?limit=2&cursor=${encodeURIComponent(p1.body.next_cursor)}`,
    ctx.a,
  );
  assert.equal(p2.status, 200);
  assert.equal(p2.body.rows.length, 1);
  assert.equal(p2.body.has_more, false);

  // 批量游标不能用于旧接口（旧接口仍要求 v1. 前缀）→ 400 invalid_cursor
  const batch = await call(ctx.app, 'GET', '/api/transactions?after_seq=0', ctx.a);
  // 单页无 has_more 时 next_cursor 仍为最后一行游标（v1.），此处直接构造 p1. 游标验证互不混用
  const fakeP1 = 'p1.' + Buffer.from(JSON.stringify(['transactions', 'inst', ctx.a.id, 0, 3, 1, 'tx-0000'])).toString('base64url');
  const cross = await call(ctx.app, 'GET', `/api/transactions?cursor=${encodeURIComponent(fakeP1)}`, ctx.a);
  assert.equal(cross.status, 400);
  assert.equal(cross.body.error, 'invalid_cursor');
  assert.equal(batch.status, 200);

  // ETag / If-None-Match 304 行为保留（且带可观测性响应头）
  const tag = String(p1.headers['etag'] ?? '');
  assert.ok(tag.length > 0);
  const notMod = await ctx.app.inject({
    method: 'GET',
    url: '/api/transactions?after_seq=0&limit=2',
    headers: { 'x-api-key': ctx.a.key, 'if-none-match': tag },
  });
  assert.equal(notMod.statusCode, 304);
  assert.equal(notMod.body, '');
  assert.match(String(notMod.headers['x-request-id']), /^[0-9a-f-]{36}$/);
  assert.match(String(notMod.headers['x-server-time']), ISO_UTC);
});
