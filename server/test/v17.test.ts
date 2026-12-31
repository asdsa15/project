/**
 * LifeOS 1.7.0 服务端 v17 新端点集成测试
 * ---------------------------------------------------------------------------
 * 运行：cd server && npx tsx --test test/v17.test.ts
 *
 * 原则：
 *  - 真实走 Fastify app.inject，不 mock 路由/数据库；
 *  - 每个用例用 mkdtempSync 新建独立临时目录与临时 SQLite 库（DB_PATH），
 *    绝不触碰真实 server/data 或真实 .env 中的库；
 *  - 所有环境变量必须在动态 import 服务端模块之前写入 process.env
 *    （src/config.ts 在模块加载时读取并固化 env；getDb 额外优先读 process.env.DB_PATH）；
 *  - 用例结束后关闭 Fastify、关闭 DB、删除临时目录。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// 版本号从 app/pubspec.yaml 动态读取，避免每次发版改测试常量
const EXPECTED_APP_VERSION = (readFileSync(new URL('../../app/pubspec.yaml', import.meta.url), 'utf8').match(/^version:\s*([^+\s]+)/m)?.[1] ?? '');

// ---------------------------------------------------------------------------
// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-v17-test-'));
const ADMIN_KEY = 'lof_v17test_admin_key_0123456789abcdef';
const ADMIN_NAME = '测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
// 避免模块级限流桶（buckets）在大量 inject 用例间触发 429
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { shanghaiToday } = await import('../src/lib/recurring.js');

// ---------------------------------------------------------------------------
// 2) 公共工具
// ---------------------------------------------------------------------------
type Method = 'GET' | 'POST' | 'PUT' | 'DELETE';
type Member = { id: string; name: string; role: string; key: string };
type Ctx = { app: any; db: any; dir: string; admin: Member; b: Member; c: Member };
type Res = { status: number; body: any };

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
  return { status: res.statusCode, body };
}

function countRows(db: any, table: string): number {
  return (db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get() as { n: number }).n;
}

/** 每个用例：独立临时目录 + 空白 SQLite + 全新 buildApp + admin/B/C 三名成员 */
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
  const b = await mk('小美');
  const c = await mk('小刚');
  return { app, db, dir, admin, b, c };
}

/** 日期加减（YYYY-MM-DD，UTC 计算避免宿主时区干扰） */
function addDays(day: string, n: number): string {
  const d = new Date(`${day}T00:00:00.000Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

// 固定「今天」为 2026-12-20，作为 fixed-costs 的 today 查询参数，使边界断言确定可复现
const TODAY = '2026-12-20';

function upcoming(ctx: Ctx, who: Member, qs = ''): Promise<Res> {
  return call(ctx.app, 'GET', `/api/fixed-costs/upcoming${qs}`, who);
}

/** 按 source_id 汇总 [{due_date, status}]，便于精确断言窗口边界 */
function brief(body: any, sourceId: string): string[] {
  return (body.items as any[])
    .filter((i) => i.source_id === sourceId)
    .map((i) => `${i.due_date}:${i.status}`);
}

/**
 * 基础口径的汇总字段（expected / charged / overdue）。
 * 实现在后续迭代中可能往 summary 追加扩展字段（如 skipped_*、adjustments 等，另有专项测试覆盖），
 * 这里只取基础字段比较，避免把无关扩展误判为回归。
 */
function coreSummary(s: any) {
  return {
    expected_total: s.expected_total,
    charged_total: s.charged_total,
    overdue_total: s.overdue_total,
    overdue_count: s.overdue_count,
    expected_count: s.expected_count,
  };
}

// ---------------------------------------------------------------------------
// 3) 用例
// ---------------------------------------------------------------------------

test('认证：无 API Key / 错误 Key / 仅伪造 X-Member-Id → 401；身份只由 X-API-Key 决定', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;

  // 公开端点（§13.4 V7 最小化）：/healthz 只报 status/time；版本走公开的 /api/app/version
  const health = await call(app, 'GET', '/healthz');
  assert.equal(health.status, 200);
  assert.equal(health.body.status, 'ok');
  assert.equal(typeof health.body.time, 'string');
  assert.equal(health.body.version, undefined);
  assert.equal(health.body.members, undefined);
  const versionRes = await call(app, 'GET', '/api/app/version');
  assert.equal(versionRes.status, 200);
  assert.equal(versionRes.body.version, EXPECTED_APP_VERSION);

  // 无 Key
  const none = await call(app, 'GET', '/api/task-handoffs', null);
  assert.equal(none.status, 401);
  assert.equal(none.body.error, 'unauthorized');
  assert.equal(typeof none.body.message, 'string');

  // 错误 Key
  const wrong = await call(app, 'GET', '/api/task-handoffs', { id: 'x', name: 'x', role: 'admin', key: 'lof_not_a_real_key_1234567890' });
  assert.equal(wrong.status, 401);
  assert.equal(wrong.body.error, 'unauthorized');

  // 只带 X-Member-Id（或其它头）不构成身份
  const spoofHeaders: Array<Record<string, string>> = [
    { 'x-member-id': b.id },
    { 'x-member-id': admin.id, 'x-user-id': admin.id, 'x-role': 'admin' },
  ];
  for (const headers of spoofHeaders) {
    const r = await app.inject({ method: 'GET', url: '/api/task-handoffs', headers });
    assert.equal(r.statusCode, 401, `伪造头 ${JSON.stringify(headers)} 不应通过鉴权`);
  }

  // 写接口同样要求认证，且不落库
  for (const [method, url, payload] of [
    ['POST', '/api/task-handoffs', { title: '无认证创建', assignee_id: b.id }],
    ['POST', '/api/task-handoffs/ho-x/respond', { action: 'accept', expected_version: 1 }],
    ['GET', '/api/fixed-costs/upcoming', undefined],
    ['GET', '/api/reconcile/today', undefined],
    ['PUT', '/api/trips', { id: 'trip-x', city_name: '某地', start_date: '2026-12-24' }],
  ] as Array<[Method, string, unknown]>) {
    const r = await call(app, method, url, null, payload);
    assert.equal(r.status, 401, `${method} ${url} 未认证应 401`);
    assert.equal(r.body.error, 'unauthorized');
  }
  assert.equal(countRows(db, 'task_handoffs'), 0);
  assert.equal(countRows(db, 'trips'), 0);

  // 已认证成员读空库
  const okB = await call(app, 'GET', '/api/task-handoffs', b);
  assert.equal(okB.status, 200);
  assert.equal(okB.body.resource, 'task-handoffs');
  assert.deepEqual(okB.body.rows, []);

  // /api/me 返回的服务端身份与 Key 对应，忽略客户端可伪造的头
  const meB = await app.inject({ method: 'GET', url: '/api/me', headers: { 'x-api-key': b.key, 'x-member-id': admin.id, 'x-role': 'admin' } });
  assert.equal(meB.statusCode, 200);
  const meBody = meB.json();
  assert.equal(meBody.member.id, b.id);
  assert.equal(meBody.member.name, b.name);
  assert.equal(meBody.member.role, 'member');
  assert.equal(meBody.member.api_key, undefined);

  // 创建者身份取自 Key：admin 发起 → owner=admin；B 发起 → owner=B（payload 里的 owner_id 不被采信）
  const h1 = await call(app, 'POST', '/api/task-handoffs', admin, { title: '管理员发起', assignee_id: b.id, owner_id: c.id });
  assert.equal(h1.status, 201, JSON.stringify(h1.body));
  assert.equal(h1.body.row.owner_id, admin.id);
  const h2 = await call(app, 'POST', '/api/task-handoffs', b, { title: '小美发起', assignee_id: c.id, owner_id: admin.id });
  assert.equal(h2.status, 201, JSON.stringify(h2.body));
  assert.equal(h2.body.row.owner_id, b.id);

  // 普通成员不能调用管理员接口创建成员
  const forbidden = await call(app, 'POST', '/api/members', b, { name: '越权成员' });
  assert.equal(forbidden.status, 403);
});

test('task-handoffs 创建：服务端赋值字段、回执号格式、参数校验矩阵、id 冲突', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const create = (who: Member, body: Record<string, unknown>) => call(app, 'POST', '/api/task-handoffs', who, body);

  // 先放入一个「已删除成员」用于校验
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at, deleted_at)
     VALUES ('m-deleted', '已离开', 'hash-deleted', 'member', ?, 1, ?, ?, ?)`,
  ).run('2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');

  // --- 成功创建：最小字段，缺省值全部由服务端赋值 ---
  const created = await create(admin, { title: '  整理车库  ', assignee_id: b.id });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  const row = created.body.row;
  assert.equal(typeof row.id, 'string');
  assert.ok(row.id.length > 0 && row.id !== 'ho-explicit');
  assert.equal(row.owner_id, admin.id);
  assert.equal(row.assignee_id, b.id);
  assert.equal(row.title, '整理车库', 'title 应 trim');
  assert.equal(row.status, 'offered');
  assert.equal(row.version, 1);
  assert.equal(row.source_type, 'task');
  assert.equal(row.source_id, null);
  assert.equal(row.due_date, null);
  assert.equal(row.note, null);
  assert.equal(row.accepted_by, null);
  assert.equal(row.responded_at, null);
  assert.equal(row.deleted_at, null);
  assert.match(row.receipt_no, /^HO-\d{8}-[A-HJ-NP-Z2-9]{4}$/);
  assert.equal(typeof row.created_at, 'string');
  assert.equal(row.created_at, row.updated_at);
  assert.ok(Number.isFinite(Date.parse(row.created_at)));
  assert.ok(Number(row.change_seq) > 0, '插入后应有 change_seq（供增量同步）');

  // --- 显式 id / 全字段创建 ---
  const full = await create(b, {
    id: 'ho-explicit-1', title: '交水电费', assignee_id: c.id,
    source_type: 'bill', source_id: 'bill-001', due_date: '2026-12-31', note: '带上缴费单',
  });
  assert.equal(full.status, 201, JSON.stringify(full.body));
  assert.equal(full.body.row.id, 'ho-explicit-1');
  assert.equal(full.body.row.owner_id, b.id);
  assert.equal(full.body.row.assignee_id, c.id);
  assert.equal(full.body.row.source_type, 'bill');
  assert.equal(full.body.row.source_id, 'bill-001');
  assert.equal(full.body.row.due_date, '2026-12-31');
  assert.equal(full.body.row.note, '带上缴费单');

  // 自定义 id 重复 → 409 conflict（即使业务键不同）
  const idDup = await create(admin, { id: 'ho-explicit-1', title: '另一个任务', assignee_id: b.id, source_id: 'bill-other' });
  assert.equal(idDup.status, 409, JSON.stringify(idDup.body));
  assert.equal(idDup.body.error, 'conflict');
  assert.equal(idDup.body.row.id, 'ho-explicit-1');
  assert.equal(typeof idDup.body.message, 'string');

  // --- title 边界：500 可、501 拒；空/全空白拒 ---
  const t500 = await create(admin, { title: 'a'.repeat(500), assignee_id: b.id });
  assert.equal(t500.status, 201, JSON.stringify(t500.body));
  assert.equal(t500.body.row.title.length, 500);

  // --- 参数校验矩阵：一律 400 invalid_body，且不落库 ---
  const before = countRows(db, 'task_handoffs');
  const base = { title: '合法标题', assignee_id: b.id };
  const invalidBodies: Array<[string, Record<string, unknown>]> = [
    ['空对象', {}],
    ['缺 title', { assignee_id: b.id }],
    ['缺 assignee_id', { title: 'x' }],
    ['title 全空白', { ...base, title: '    ' }],
    ['title 超长 501', { ...base, title: 'a'.repeat(501) }],
    ['title 非字符串', { ...base, title: 123 }],
    ['title 为 null', { ...base, title: null }],
    ['assignee_id 非字符串', { ...base, assignee_id: 123 }],
    ['assignee_id 空串', { ...base, assignee_id: '' }],
    ['assignee 不存在', { ...base, assignee_id: 'm-ghost' }],
    ['assignee 为自己', { ...base, assignee_id: admin.id }],
    ['assignee 为已删除成员', { ...base, assignee_id: 'm-deleted' }],
    ['due_date 非法日历日', { ...base, due_date: '2026-02-30' }],
    ['due_date 月份越界', { ...base, due_date: '2026-13-01' }],
    ['due_date 格式错误', { ...base, due_date: '20261231' }],
    ['due_date 非字符串', { ...base, due_date: 20261231 }],
    ['source_type 超长', { ...base, source_type: 's'.repeat(51) }],
    ['source_id 超长', { ...base, source_id: 's'.repeat(201) }],
    ['note 超长', { ...base, note: 'n'.repeat(5001) }],
    ['note 非字符串', { ...base, note: { a: 1 } }],
  ];
  for (const [label, body] of invalidBodies) {
    const r = await create(admin, body);
    assert.equal(r.status, 400, `${label} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_body', label);
    assert.equal(typeof r.body.message, 'string', label);
  }
  // 普通成员把任务交给自己同样被拒（不依赖操作人是 admin）
  const selfByMember = await create(b, { title: 'x', assignee_id: b.id });
  assert.equal(selfByMember.status, 400, `普通成员把任务交给自己应 400: ${JSON.stringify(selfByMember.body)}`);
  assert.equal(selfByMember.body.error, 'invalid_body');
  assert.equal(countRows(db, 'task_handoffs'), before, '校验失败不应落库');

  // note 5000 字符边界可接受
  const noteMax = await create(admin, { title: '最长备注边界', assignee_id: b.id, note: 'n'.repeat(5000) });
  assert.equal(noteMax.status, 201, JSON.stringify(noteMax.body));
  assert.equal(noteMax.body.row.note.length, 5000);
});

test('task-handoffs 状态机：accept / complete 的角色、版本与回执', async () => {
  const ctx = await setup();
  const { app, admin, b, c } = ctx;
  const create = (who: Member, body: Record<string, unknown>) => call(app, 'POST', '/api/task-handoffs', who, body);
  const getRow = async (who: Member, id: string) => {
    const r = await call(app, 'GET', `/api/task-handoffs/${encodeURIComponent(id)}`, who);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    return r.body.row;
  };
  const respond = (who: Member, id: string, action: string, expected_version: unknown) =>
    call(app, 'POST', `/api/task-handoffs/${encodeURIComponent(id)}/respond`, who, { action, expected_version });

  const h = await create(admin, { title: '整理车库', assignee_id: b.id, note: '周末前', due_date: '2026-12-27' });
  assert.equal(h.status, 201, JSON.stringify(h.body));
  const id = h.body.row.id;
  const baseReceipt = h.body.row.receipt_no;
  // 注意：REST 的 GET 单条/列表行不含 change_seq，只有专用写路由（POST/respond）的 row 带 change_seq
  const change0 = Number(h.body.row.change_seq);
  assert.ok(change0 > 0, '创建响应应带 change_seq');
  assert.match(baseReceipt, /^HO-\d{8}-[A-HJ-NP-Z2-9]{4}$/);

  // 共享只读：交接三方之外的成员 C 也能读单条
  const row0 = await getRow(c, id);
  assert.equal(row0.status, 'offered');
  assert.equal(row0.version, 1);

  // 非 assignee（发起人 admin）accept → 403 invalid_transition，且无副作用
  const ownerAccept = await respond(admin, id, 'accept', 1);
  assert.equal(ownerAccept.status, 403);
  assert.equal(ownerAccept.body.error, 'invalid_transition');
  assert.equal(ownerAccept.body.row.id, id);
  assert.equal(ownerAccept.body.row.status, 'offered');
  assert.equal(ownerAccept.body.row.version, 1);
  assert.deepEqual(await getRow(admin, id), row0, '被拒的动作不得改动行（含 change_seq/updated_at）');

  // 第三人（即使是全局 admin）也不能 accept / withdraw
  for (const action of ['accept', 'withdraw', 'decline']) {
    const r = await respond(c, id, action, 1);
    const expect = action === 'withdraw' || action === 'accept' ? 403 : 403;
    assert.equal(r.status, expect, `C ${action} 应 403: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_transition');
  }
  // assignee 不能 withdraw；offered 状态不能直接 complete（与操作人无关）
  const bWithdraw = await respond(b, id, 'withdraw', 1);
  assert.equal(bWithdraw.status, 403);
  assert.equal(bWithdraw.body.error, 'invalid_transition');
  for (const who of [admin, b, c]) {
    const r = await respond(who, id, 'complete', 1);
    assert.equal(r.status, 409, `${who.name} 不应能直接完成 offered 交接: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_transition');
    assert.equal(r.body.row.status, 'offered');
    assert.equal(r.body.row.version, 1);
  }
  assert.deepEqual(await getRow(admin, id), row0, '上述被拒动作均不得改动行');

  // expected_version 不匹配 → 409 version_conflict，携带最新 row
  const stale = await respond(b, id, 'accept', 999);
  assert.equal(stale.status, 409);
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.row.id, id);
  assert.equal(stale.body.row.version, 1);
  assert.equal(stale.body.row.status, 'offered');
  assert.equal(typeof stale.body.message, 'string');
  // version_conflict 优先于角色/状态检查
  const staleAdmin = await respond(admin, id, 'accept', 2);
  assert.equal(staleAdmin.status, 409);
  assert.equal(staleAdmin.body.error, 'version_conflict');
  assert.equal(staleAdmin.body.row.version, 1);
  // expected_version 必须为正整数 → 400
  for (const bad of [0, -1, 1.5, '1', null]) {
    const r = await respond(findOwner(ctx, b), id, 'accept', bad);
    assert.equal(r.status, 400, `expected_version=${JSON.stringify(bad)} 应 400`);
    assert.equal(r.body.error, 'invalid_body');
  }

  // assignee 接受：offered → accepted，version+1，回执追加 -A
  const accepted = await respond(b, id, 'accept', 1);
  assert.equal(accepted.status, 200, JSON.stringify(accepted.body));
  const rowA = accepted.body.row;
  assert.equal(rowA.id, id);
  assert.equal(rowA.status, 'accepted');
  assert.equal(rowA.version, 2);
  assert.equal(rowA.accepted_by, b.id);
  assert.equal(rowA.owner_id, admin.id);
  assert.equal(rowA.assignee_id, b.id);
  assert.equal(rowA.receipt_no, `${baseReceipt}-A`);
  assert.equal(typeof rowA.responded_at, 'string');
  assert.ok(Number.isFinite(Date.parse(rowA.responded_at)));
  assert.equal(rowA.due_date, '2026-12-27');
  assert.equal(rowA.note, '周末前');
  assert.ok(Number(rowA.change_seq) > change0, '更新后 change_seq 应递增');

  // accepted 后不能再 accept / decline / withdraw；重复 accept 幂等保护 → 409 invalid_transition
  for (const [who, action] of [[b, 'accept'], [b, 'decline'], [admin, 'withdraw'], [c, 'accept']] as Array<[Member, string]>) {
    const r = await respond(who, id, action, 2);
    assert.equal(r.status, 409, `${who.name} 在 accepted 上 ${action} 应 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_transition');
    assert.equal(r.body.row.status, 'accepted');
    assert.equal(r.body.row.version, 2);
  }
  // 旧版本号做非法动作 → version_conflict 优先
  const oldVerIllegal = await respond(b, id, 'decline', 1);
  assert.equal(oldVerIllegal.status, 409);
  assert.equal(oldVerIllegal.body.error, 'version_conflict');
  assert.equal(oldVerIllegal.body.row.version, 2);

  // 只有 owner / assignee 能 complete；非参与人 C（即使是管理员也不是本单参与人）返回 403 invalid_transition
  const cComplete = await respond(c, id, 'complete', 2);
  assert.equal(cComplete.status, 403);
  assert.equal(cComplete.body.error, 'invalid_transition');
  assert.equal(cComplete.body.row.status, 'accepted');
  assert.equal(cComplete.body.row.version, 2);
  assert.equal((await getRow(admin, id)).status, 'accepted');

  // 发起人（owner）可以完成：accepted → completed，version+1，回执/接受人/接受时间保留。
  // 本单 owner 是管理员 admin，但完成权来自 owner 身份（而不是管理员角色）。
  const adminComplete = await respond(admin, id, 'complete', 2);
  assert.equal(adminComplete.status, 200, JSON.stringify(adminComplete.body));
  const rowC = adminComplete.body.row;
  assert.equal(rowC.status, 'completed');
  assert.equal(rowC.version, 3);
  assert.equal(rowC.owner_id, admin.id);
  assert.equal(rowC.accepted_by, b.id);
  assert.equal(rowC.receipt_no, `${baseReceipt}-A`);
  assert.equal(rowC.responded_at, rowA.responded_at);
  assert.ok(Number(rowC.change_seq) > Number(rowA.change_seq));

  // completed 是终态
  for (const who of [admin, b, c]) {
    for (const action of ['accept', 'decline', 'withdraw', 'complete']) {
      const r = await respond(who, id, action, 3);
      assert.equal(r.status, 409, `completed 后 ${who.name} ${action} 应被拒: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.error, 'invalid_transition');
      assert.equal(r.body.row.status, 'completed');
      assert.equal(r.body.row.version, 3);
    }
  }
  const finalRow = await getRow(admin, id);
  assert.equal(finalRow.status, 'completed');
  assert.equal(finalRow.version, 3);

  // assignee 也可以完成：admin → C，由 C 接受后 C 完成
  const h2 = await create(admin, { title: '取快递', assignee_id: c.id });
  assert.equal(h2.status, 201, JSON.stringify(h2.body));
  const id2 = h2.body.row.id;
  assert.equal((await respond(c, id2, 'accept', 1)).status, 200);
  const comp2 = await respond(c, id2, 'complete', 2);
  assert.equal(comp2.status, 200, JSON.stringify(comp2.body));
  assert.equal(comp2.body.row.status, 'completed');
  assert.equal(comp2.body.row.version, 3);
  assert.equal(comp2.body.row.accepted_by, c.id);
  assert.equal(comp2.body.row.receipt_no, `${h2.body.row.receipt_no}-A`);
  assert.equal(comp2.body.row.responded_at, (await getRow(admin, id2)).responded_at);

  // 普通成员作为 owner 也可以完成：B → C
  const h3 = await create(b, { title: '浇花', assignee_id: c.id });
  assert.equal(h3.status, 201, JSON.stringify(h3.body));
  assert.equal((await respond(c, h3.body.row.id, 'accept', 1)).status, 200);
  const comp3 = await respond(b, h3.body.row.id, 'complete', 2);
  assert.equal(comp3.status, 200, JSON.stringify(comp3.body));
  assert.equal(comp3.body.row.status, 'completed');
  assert.equal(comp3.body.row.version, 3);
  assert.equal(comp3.body.row.owner_id, b.id);
  assert.equal(comp3.body.row.accepted_by, c.id);

  // 并发 accept：两个请求都基于 expected_version=1，仅一个成功、另一个 version_conflict
  const h4 = await create(admin, { title: '并发接受', assignee_id: b.id });
  assert.equal(h4.status, 201);
  const id4 = h4.body.row.id;
  const [r1, r2] = await Promise.all([respond(b, id4, 'accept', 1), respond(b, id4, 'accept', 1)]);
  assert.deepEqual([r1.status, r2.status].sort(), [200, 409], `并发 accept 应恰好一成一败: ${JSON.stringify([r1.body, r2.body])}`);
  const loser = r1.status === 409 ? r1 : r2;
  const winner = r1.status === 200 ? r1 : r2;
  assert.equal(loser.body.error, 'version_conflict');
  assert.equal(loser.body.row.status, 'accepted');
  assert.equal(loser.body.row.version, 2);
  assert.equal(winner.body.row.version, 2);
  assert.equal(winner.body.row.receipt_no, `${h4.body.row.receipt_no}-A`);
  const row4 = await getRow(admin, id4);
  assert.equal(row4.status, 'accepted');
  assert.equal(row4.version, 2);
});

/** 小工具：仅测试 expected_version 类型校验时借用另一个合法成员身份（避免把 admin 自己当 assignee） */
function findOwner(_ctx: Ctx, fallback: Member): Member {
  return fallback;
}

test('task-handoffs：decline / withdraw 分支、终态与 404、请求校验', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const create = (who: Member, body: Record<string, unknown>) => call(app, 'POST', '/api/task-handoffs', who, body);
  const getRow = async (who: Member, id: string) => {
    const r = await call(app, 'GET', `/api/task-handoffs/${encodeURIComponent(id)}`, who);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    return r.body.row;
  };
  const respond = (who: Member, id: string, action: string, expected_version: unknown) =>
    call(app, 'POST', `/api/task-handoffs/${encodeURIComponent(id)}/respond`, who, { action, expected_version });

  // ---- withdraw：只有发起人能撤回 ----
  const hb = await create(b, { title: '替班', assignee_id: c.id });
  assert.equal(hb.status, 201, JSON.stringify(hb.body));
  const idb = hb.body.row.id;
  const adminW = await respond(admin, idb, 'withdraw', 1);
  assert.equal(adminW.status, 403);
  assert.equal(adminW.body.error, 'invalid_transition');
  assert.equal(adminW.body.row.status, 'offered');
  assert.equal((await respond(c, idb, 'withdraw', 1)).status, 403);
  const w = await respond(b, idb, 'withdraw', 1);
  assert.equal(w.status, 200, JSON.stringify(w.body));
  assert.equal(w.body.row.status, 'withdrawn');
  assert.equal(w.body.row.version, 2);
  assert.equal(w.body.row.accepted_by, null);
  assert.equal(w.body.row.receipt_no, hb.body.row.receipt_no);
  assert.equal(typeof w.body.row.responded_at, 'string');
  // withdraw 是终态
  for (const [who, action] of [[b, 'withdraw'], [c, 'accept'], [c, 'decline'], [b, 'complete'], [admin, 'accept']] as Array<[Member, string]>) {
    const r = await respond(who, idb, action, 2);
    assert.equal(r.status, 409, `withdrawn 后 ${action} 应 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_transition');
    assert.equal(r.body.row.status, 'withdrawn');
    assert.equal(r.body.row.version, 2);
  }

  // ---- decline：只有 assignee 能拒绝 ----
  const h = await create(admin, { title: '倒垃圾', assignee_id: b.id });
  assert.equal(h.status, 201);
  const id = h.body.row.id;
  const ownerDecline = await respond(admin, id, 'decline', 1);
  assert.equal(ownerDecline.status, 403);
  assert.equal(ownerDecline.body.error, 'invalid_transition');
  assert.equal((await respond(c, id, 'decline', 1)).status, 403);
  const declined = await respond(b, id, 'decline', 1);
  assert.equal(declined.status, 200, JSON.stringify(declined.body));
  assert.equal(declined.body.row.status, 'declined');
  assert.equal(declined.body.row.version, 2);
  assert.equal(declined.body.row.accepted_by, null);
  assert.equal(declined.body.row.receipt_no, h.body.row.receipt_no);
  assert.equal(typeof declined.body.row.responded_at, 'string');
  for (const [who, action] of [[b, 'accept'], [admin, 'withdraw'], [b, 'complete'], [b, 'decline']] as Array<[Member, string]>) {
    const r = await respond(who, id, action, 2);
    assert.equal(r.status, 409, `declined 后 ${action} 应 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_transition');
    assert.equal(r.body.row.status, 'declined');
  }

  // ---- 404：不存在 → not_found；软删除行 → not_found ----
  const nf = await respond(b, 'ho-does-not-exist', 'accept', 1);
  assert.equal(nf.status, 404);
  assert.equal(nf.body.error, 'not_found');
  const nfAdmin = await respond(admin, 'ho-does-not-exist', 'accept', 1);
  assert.equal(nfAdmin.status, 404);
  db.prepare(`UPDATE task_handoffs SET deleted_at = ? WHERE id = ?`).run(new Date().toISOString(), id);
  const gone = await respond(b, id, 'accept', 2);
  assert.equal(gone.status, 404, '已软删的交接不应再允许状态迁移');
  assert.equal(gone.body.error, 'not_found');
  // 通用 GET 单条沿用既有资源行为（不按 deleted_at 过滤），故直接查库确认状态迁移未生效
  const goneRow = db.prepare(`SELECT status, version, deleted_at FROM task_handoffs WHERE id = ?`).get(id) as any;
  assert.equal(goneRow.status, 'declined');
  assert.equal(goneRow.version, 2);
  assert.equal(typeof goneRow.deleted_at, 'string');

  // ---- 请求体校验矩阵：400 invalid_body，且不改变行 ----
  const h2 = await create(admin, { title: '校验样本', assignee_id: b.id });
  assert.equal(h2.status, 201);
  const id2 = h2.body.row.id;
  const invalidBodies: Array<[string, unknown]> = [
    ['空对象', {}],
    ['未知 action', { action: 'approve', expected_version: 1 }],
    ['action 大小写不匹配', { action: 'ACCEPT', expected_version: 1 }],
    ['缺 expected_version', { action: 'accept' }],
    ['expected_version=0', { action: 'accept', expected_version: 0 }],
    ['expected_version 负数', { action: 'accept', expected_version: -1 }],
    ['expected_version 小数', { action: 'accept', expected_version: 1.5 }],
    ['expected_version 字符串', { action: 'accept', expected_version: '1' }],
    ['expected_version null', { action: 'accept', expected_version: null }],
    ['action 非字符串', { action: 123, expected_version: 1 }],
  ];
  for (const [label, body] of invalidBodies) {
    const r = await call(app, 'POST', `/api/task-handoffs/${encodeURIComponent(id2)}/respond`, b, body);
    assert.equal(r.status, 400, `${label} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_body', label);
  }
  // 无 body（无 content-type）
  const noBody = await app.inject({ method: 'POST', url: `/api/task-handoffs/${encodeURIComponent(id2)}/respond`, headers: { 'x-api-key': b.key } });
  assert.equal(noBody.statusCode, 400);
  const still = await getRow(admin, id2);
  assert.equal(still.status, 'offered');
  assert.equal(still.version, 1);
});

test('task-handoffs 重复待交接：业务键 (source_type, source_id, due_date) 冲突 → 409 duplicate，终态/软删后放行', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const create = (who: Member, body: Record<string, unknown>) => call(app, 'POST', '/api/task-handoffs', who, body);
  const respond = (who: Member, id: string, action: string, expected_version: number) =>
    call(app, 'POST', `/api/task-handoffs/${encodeURIComponent(id)}/respond`, who, { action, expected_version });
  const baseKey = { source_type: 'task', source_id: 'task-dup-1', due_date: '2026-12-31' };

  // 1) 首次创建成功
  const h1 = await create(admin, { title: '重复键样本', assignee_id: b.id, ...baseKey });
  assert.equal(h1.status, 201, JSON.stringify(h1.body));
  const id1 = h1.body.row.id;

  // 2) 完全相同 → 409 duplicate，带已有 row
  const dup1 = await create(admin, { title: '重复键样本-再提一次', assignee_id: b.id, ...baseKey });
  assert.equal(dup1.status, 409, JSON.stringify(dup1.body));
  assert.equal(dup1.body.error, 'duplicate');
  assert.equal(dup1.body.row.id, id1);
  assert.equal(typeof dup1.body.message, 'string');

  // 3) 业务键不含 assignee：换 assignee / 换发起人仍命中去重（CONTRACT.md:60）
  const dupOtherAssignee = await create(b, { title: '换个人交接', assignee_id: c.id, ...baseKey });
  assert.equal(dupOtherAssignee.status, 409, JSON.stringify(dupOtherAssignee.body));
  assert.equal(dupOtherAssignee.body.error, 'duplicate');
  assert.equal(dupOtherAssignee.body.row.id, id1);

  // 4) 任一维度不同则放行：due_date / source_type / source_id
  const diffDue = await create(admin, { title: '不同到期日', assignee_id: b.id, ...baseKey, due_date: '2027-01-02' });
  assert.equal(diffDue.status, 201, JSON.stringify(diffDue.body));
  const diffType = await create(admin, { title: '不同来源类型', assignee_id: b.id, ...baseKey, source_type: 'homework' });
  assert.equal(diffType.status, 201, JSON.stringify(diffType.body));
  const diffSource = await create(admin, { title: '不同来源 id', assignee_id: b.id, ...baseKey, source_id: 'task-dup-2' });
  assert.equal(diffSource.status, 201, JSON.stringify(diffSource.body));

  // 5) 未命中软删检查前，条数不因冲突增加
  const cntAfterDups = countRows(db, 'task_handoffs');

  // 6) dueDate 为 null：同 source_type+source_id 且都为 null 也算重复
  const n1 = await create(admin, { title: '无到期日 1', assignee_id: b.id, source_type: 'task', source_id: 'task-nodue' });
  assert.equal(n1.status, 201, JSON.stringify(n1.body));
  const n2 = await create(admin, { title: '无到期日 2', assignee_id: b.id, source_id: 'task-nodue' });
  assert.equal(n2.status, 409, JSON.stringify(n2.body));
  assert.equal(n2.body.error, 'duplicate');
  assert.equal(n2.body.row.id, n1.body.row.id);
  assert.equal(n2.body.row.status, 'offered');

  // 7) source_id 为空/全空白被归一为 null：不参与去重（两次都能建）
  const nullSrc1 = await create(admin, { title: '无来源 1', assignee_id: b.id, source_id: '   ' });
  assert.equal(nullSrc1.status, 201, JSON.stringify(nullSrc1.body));
  assert.equal(nullSrc1.body.row.source_id, null);
  const nullSrc2 = await create(admin, { title: '无来源 2', assignee_id: b.id, source_id: null });
  assert.equal(nullSrc2.status, 201, JSON.stringify(nullSrc2.body));
  assert.equal(nullSrc2.body.row.source_id, null);
  // source_type 空串归一为 'task'
  const blankType = await create(admin, { title: '空来源类型', assignee_id: b.id, source_type: '  ', source_id: 'task-blank-type' });
  assert.equal(blankType.status, 201, JSON.stringify(blankType.body));
  assert.equal(blankType.body.row.source_type, 'task');
  const blankTypeDup = await create(admin, { title: '空来源类型重复', assignee_id: c.id, source_type: 'task', source_id: 'task-blank-type' });
  assert.equal(blankTypeDup.status, 409);
  assert.equal(blankTypeDup.body.error, 'duplicate');

  // 8) accepted / completed 仍处于「未完成」阻断集合
  const acc = await respond(b, id1, 'accept', 1);
  assert.equal(acc.status, 200, JSON.stringify(acc.body));
  const dupAccepted = await create(admin, { title: '已接受后重复', assignee_id: b.id, ...baseKey });
  assert.equal(dupAccepted.status, 409, JSON.stringify(dupAccepted.body));
  assert.equal(dupAccepted.body.error, 'duplicate');
  assert.equal(dupAccepted.body.row.id, id1);
  assert.equal(dupAccepted.body.row.status, 'accepted');
  const comp = await respond(b, id1, 'complete', 2);
  assert.equal(comp.status, 200, JSON.stringify(comp.body));
  const dupCompleted = await create(admin, { title: '已完成后再建', assignee_id: b.id, ...baseKey });
  assert.equal(dupCompleted.status, 409, JSON.stringify(dupCompleted.body));
  assert.equal(dupCompleted.body.error, 'duplicate');
  assert.equal(dupCompleted.body.row.id, id1);
  assert.equal(dupCompleted.body.row.status, 'completed');

  // 9) declined 之后可重建
  const dec = await respond(b, n1.body.row.id, 'decline', 1);
  assert.equal(dec.status, 200, JSON.stringify(dec.body));
  const rebuilt = await create(admin, { title: '拒绝后重建', assignee_id: c.id, source_type: 'task', source_id: 'task-nodue' });
  assert.equal(rebuilt.status, 201, JSON.stringify(rebuilt.body));
  assert.notEqual(rebuilt.body.row.id, n1.body.row.id);
  assert.equal(rebuilt.body.row.status, 'offered');
  assert.equal(rebuilt.body.row.version, 1);

  // 10) withdrawn 之后可重建
  const wd = await respond(admin, diffDue.body.row.id, 'withdraw', 1);
  assert.equal(wd.status, 200, JSON.stringify(wd.body));
  const rebuilt2 = await create(admin, { title: '撤回后重建', assignee_id: c.id, ...baseKey, due_date: '2027-01-02' });
  assert.equal(rebuilt2.status, 201, JSON.stringify(rebuilt2.body));
  assert.notEqual(rebuilt2.body.row.id, diffDue.body.row.id);

  // 11) 已软删的行不阻断
  const delSrc = await create(admin, { title: '将被软删', assignee_id: b.id, source_type: 'task', source_id: 'task-softdel', due_date: '2027-02-01' });
  assert.equal(delSrc.status, 201);
  db.prepare(`UPDATE task_handoffs SET deleted_at = ? WHERE id = ?`).run(new Date().toISOString(), delSrc.body.row.id);
  const afterDel = await create(admin, { title: '软删后重建', assignee_id: b.id, source_type: 'task', source_id: 'task-softdel', due_date: '2027-02-01' });
  assert.equal(afterDel.status, 201, JSON.stringify(afterDel.body));
  assert.notEqual(afterDel.body.row.id, delSrc.body.row.id);

  // 12) 冲突次数远多于成功次数：成功条数 = 初始 0 + 成功创建数
  const expectedSuccesses = 1 /*h1*/ + 3 /*diffDue/Type/Source*/ + 1 /*n1*/ + 2 /*nullSrc*/ + 1 /*blankType*/ + 1 /*rebuilt*/ + 1 /*rebuilt2*/ + 1 /*delSrc*/ + 1 /*afterDel*/;
  assert.equal(countRows(db, 'task_handoffs'), expectedSuccesses);
});

test('task-handoffs：通用 PUT/POST(sync)/DELETE/restore 一律 405；共享只读、/api 目录声明', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const h = await call(app, 'POST', '/api/task-handoffs', admin, { title: '共享可见性', assignee_id: b.id });
  assert.equal(h.status, 201, JSON.stringify(h.body));
  const hb = await call(app, 'POST', '/api/task-handoffs', b, {
    title: 'B 的交接', assignee_id: c.id, source_type: 'homework', source_id: 'hw-1', due_date: '2027-01-05', note: '带课本',
  });
  assert.equal(hb.status, 201, JSON.stringify(hb.body));
  const idA = h.body.row.id;
  const before = db.prepare(`SELECT * FROM task_handoffs ORDER BY id`).all() as any[];

  const writes: Array<[string, Method, string, unknown]> = [
    ['PUT 集合(伪造新 id)', 'PUT', '/api/task-handoffs', { id: 'ho-forged-new', title: '伪造', assignee_id: c.id, status: 'accepted', version: 1 }],
    ['PUT 单条(篡改状态/版本/owner)', 'PUT', '/api/task-handoffs', { id: idA, title: '改标题', status: 'completed', version: 99, owner_id: c.id }],
    ['POST sync 批量伪造', 'POST', '/api/task-handoffs/sync', { resource: 'task-handoffs', items: [{ id: 'ho-sync', title: '同步伪造', assignee_id: c.id, status: 'accepted' }] }],
    ['DELETE 软删', 'DELETE', `/api/task-handoffs/${encodeURIComponent(idA)}`, undefined],
    ['POST restore 恢复', 'POST', `/api/task-handoffs/${encodeURIComponent(idA)}/restore`, {}],
    ['POST 集合(非 respond 子路径)', 'POST', '/api/task-handoffs/ho-any/restore', {}],
  ];
  for (const [label, method, url, payload] of writes) {
    const r = await call(app, method, url, b, payload);
    assert.equal(r.status, 405, `${label} 应 405: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'readonly', label);
    assert.equal(typeof r.body.message, 'string', label);
  }
  // 管理员也不能绕过专用路由
  for (const [method, url, payload] of [
    ['PUT', '/api/task-handoffs', { id: 'ho-forged-admin', title: 'x', assignee_id: b.id }],
    ['POST', '/api/task-handoffs/sync', { resource: 'task-handoffs', items: [] }],
    ['DELETE', `/api/task-handoffs/${encodeURIComponent(idA)}`, undefined],
  ] as Array<[Method, string, unknown]>) {
    const r = await call(app, method, url, admin, payload);
    assert.equal(r.status, 405, `${method} ${url} (admin) 应 405`);
    assert.equal(r.body.error, 'readonly');
  }
  const after = db.prepare(`SELECT * FROM task_handoffs ORDER BY id`).all() as any[];
  assert.deepEqual(after, before, '被拒的通用写入不得改动 task_handoffs');
  // 行数仍为 2，伪造 id 未落库
  assert.equal(countRows(db, 'task_handoffs'), 2);
  assert.equal(db.prepare(`SELECT id FROM task_handoffs WHERE id IN ('ho-forged-new','ho-forged-admin','ho-sync')`).all().length, 0);

  // --- shared 只读：所有已认证成员（包括与交接无关的第三人 C）可读全部行 ---
  const allIds = [idA, hb.body.row.id].sort();
  for (const who of [admin, b, c]) {
    const l = await call(app, 'GET', '/api/task-handoffs', who);
    assert.equal(l.status, 200, JSON.stringify(l.body));
    assert.equal(l.body.resource, 'task-handoffs');
    assert.deepEqual((l.body.rows as any[]).map((r) => r.id).sort(), allIds, `${who.name} 应能读到共享的全部交接`);
    // 列表行不包含任何成员密钥
    assert.ok(!JSON.stringify(l.body).includes(who.key));
    assert.ok(!JSON.stringify(l.body).includes(b.key));
  }
  const cGet = await call(app, 'GET', `/api/task-handoffs/${encodeURIComponent(idA)}`, c);
  assert.equal(cGet.status, 200, JSON.stringify(cGet.body));
  assert.equal(cGet.body.row.title, '共享可见性');
  assert.equal(cGet.body.enums?.status?.length ?? 5, 5);

  // 返回字段至少覆盖契约字段
  for (const k of ['id', 'owner_id', 'assignee_id', 'title', 'source_type', 'source_id', 'due_date', 'note', 'status', 'version', 'accepted_by', 'receipt_no', 'responded_at', 'created_at', 'updated_at', 'deleted_at']) {
    assert.ok(k in hb.body.row, `创建响应缺少字段 ${k}`);
  }

  // --- 目录 /api 声明 task-handoffs 为 shared + 不可写 + 状态枚举 ---
  const catalog = await call(app, 'GET', '/api', c);
  assert.equal(catalog.status, 200, JSON.stringify(catalog.body));
  const def = (catalog.body.resources as any[]).find((r) => r.path === 'task-handoffs');
  assert.ok(def, '/api 目录应包含 task-handoffs');
  assert.equal(def.writable, false);
  assert.equal(def.visibility, 'shared');
  assert.deepEqual(def.enums.status, ['offered', 'accepted', 'declined', 'withdrawn', 'completed']);
  for (const f of ['status', 'version', 'receipt_no', 'accepted_by', 'responded_at', 'assignee_id', 'source_type', 'source_id', 'due_date']) {
    assert.ok(def.fields.includes(f), `目录缺字段 ${f}`);
  }
});

test('task-handoffs 列表：按 created_at DESC 排序（最新在前）', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const create = (who: Member, body: Record<string, unknown>) => call(app, 'POST', '/api/task-handoffs', who, body);

  // 显式 created_at 由服务端 nowIso() 生成，顺序创建并交错等待，避免同毫秒并列
  const ids: string[] = [];
  const specs: Array<[Member, Record<string, unknown>]> = [
    [admin, { id: 'ho-sort-1', title: '第一件', assignee_id: b.id }],
    [b, { id: 'ho-sort-2', title: '第二件', assignee_id: c.id }],
    [admin, { id: 'ho-sort-3', title: '第三件', assignee_id: c.id }],
    [c, { id: 'ho-sort-4', title: '第四件', assignee_id: admin.id }],
  ];
  for (const [who, body] of specs) {
    await new Promise((r) => setTimeout(r, 12));
    const r = await create(who, body);
    assert.equal(r.status, 201, JSON.stringify(r.body));
    ids.push(r.body.row.id);
  }
  const dbRows = db.prepare(`SELECT id, created_at FROM task_handoffs ORDER BY created_at DESC`).all() as any[];
  // 前提校验：四条记录的 created_at 互不相同，排序断言才有意义
  assert.equal(new Set(dbRows.map((r) => r.created_at)).size, 4);

  for (const who of [admin, b, c]) {
    const l = await call(app, 'GET', '/api/task-handoffs', who);
    assert.equal(l.status, 200);
    const rows = l.body.rows as any[];
    assert.equal(rows.length, 4);
    const gotIds = rows.map((r) => r.id);
    assert.deepEqual(gotIds, [...ids].reverse(), `列表应按 created_at DESC（最新在前）: ${JSON.stringify(rows.map((r) => [r.id, r.created_at]))}`);
    // 逐对验证 created_at 单调不增
    for (let i = 1; i < rows.length; i++) {
      assert.ok(String(rows[i - 1].created_at) >= String(rows[i].created_at), 'created_at 必须降序');
    }
  }

  // 再追加一条更新时间的记录，仍排在最前
  await new Promise((r) => setTimeout(r, 12));
  const last = await create(c, { id: 'ho-sort-5', title: '最新一件', assignee_id: b.id });
  assert.equal(last.status, 201, JSON.stringify(last.body));
  const l2 = await call(app, 'GET', '/api/task-handoffs', admin);
  assert.deepEqual((l2.body.rows as any[]).map((r) => r.id), ['ho-sort-5', ...ids.slice().reverse()]);
});

// ---------------------------------------------------------------------------
// 4) fixed-costs/upcoming
// ---------------------------------------------------------------------------

test('fixed-costs/upcoming：日期窗口边界（今天 / 第 N 天 / N+1 / 31 天回看 / 未来）与 days 校验', async () => {
  const ctx = await setup();
  const { app, db, admin, b } = ctx;
  const putSub = (body: Record<string, unknown>) => call(app, 'PUT', '/api/subscriptions', admin, body);

  // 订阅只从 next_billing_date 锚点起向后展开（不回溯到锚点之前的期次）：
  //  - s-today：monthly 锚点=今天（下一期 2027-01-20）
  //  - s-to / s-to-plus1：yearly 锚点在 days=30 的窗口末端 / 末端后一天
  //  - s-ancient：yearly 锚点很早，下一次到期在 2027-01-25（超出 days=90 之前的所有窗口）
  const sToday = await putSub({ id: 's-today', name: '本月到期', amount: 20, billing_cycle: 'monthly', next_billing_date: '2026-12-20' });
  assert.equal(sToday.status, 201, JSON.stringify(sToday.body));
  // 一年期：锚点 2027-01-18（days=30 的 to）、2027-01-19（to+1）
  const sTo = await putSub({ id: 's-to', name: '窗口末端', amount: 40, billing_cycle: 'yearly', next_billing_date: '2027-01-18' });
  assert.equal(sTo.status, 201, JSON.stringify(sTo.body));
  const sToPlus1 = await putSub({ id: 's-to-plus1', name: '窗口后一天', amount: 60, billing_cycle: 'yearly', next_billing_date: '2027-01-19' });
  assert.equal(sToPlus1.status, 201, JSON.stringify(sToPlus1.body));
  const sAncient = await putSub({ id: 's-ancient', name: '锚点很早', amount: 70, billing_cycle: 'yearly', next_billing_date: '2020-01-25' });
  assert.equal(sAncient.status, 201, JSON.stringify(sAncient.body));

  const txBefore = countRows(db, 'transactions');
  const subBefore = db.prepare(`SELECT * FROM subscriptions ORDER BY id`).all() as any[];

  // ---- 默认 days=30，显式 today ----
  const r30 = await upcoming(ctx, admin, `?today=${TODAY}`);
  assert.equal(r30.status, 200, JSON.stringify(r30.body));
  assert.equal(r30.body.from, '2026-12-20');
  assert.equal(r30.body.days, 30);
  // 窗口是半开区间 [今天, 今天+days-1]：30 天 → to = 2027-01-18（第 30 天），不含 2027-01-19（第 31 天 = N+1）
  assert.equal(r30.body.to, '2027-01-18');
  assert.deepEqual((r30.body.items as any[]).map((i) => i.key), [
    'subscription:s-today:2026-12-20', // 今天：边界包含，expected
    'subscription:s-to:2027-01-18', // 第 30 天 / 窗口最后一天：包含
  ]);
  const items30 = r30.body.items as any[];
  assert.equal(items30[0].status, 'expected');
  assert.equal(items30[1].status, 'expected');
  assert.equal(items30[0].kind, 'subscription');
  assert.equal(items30[0].source_id, 's-today');
  assert.equal(items30[0].title, '本月到期');
  assert.equal(items30[0].amount, 20);
  assert.equal(items30[0].due_date, '2026-12-20');
  assert.equal(items30[1].amount, 40);
  assert.deepEqual(coreSummary(r30.body.summary), { expected_total: 60, charged_total: 0, overdue_total: 0, overdue_count: 0, expected_count: 2 });
  // to+1（2027-01-19）锚定的订阅不出现；锚点很早的年度订阅下一次 2027-01-25 也超出窗口
  assert.equal(brief(r30.body, 's-to-plus1').length, 0);
  assert.equal(brief(r30.body, 's-ancient').length, 0);

  // ---- 显式 days=30 与默认一致 ----
  const r30b = await upcoming(ctx, admin, `?today=${TODAY}&days=30`);
  assert.equal(r30b.status, 200);
  assert.deepEqual(r30b.body, r30.body);

  // ---- days=31 → to 前进到 2027-01-19（原 N+1 变为窗口最后一天），新纳入 s-to-plus1 ----
  const r31 = await upcoming(ctx, admin, `?today=${TODAY}&days=31`);
  assert.equal(r31.status, 200, JSON.stringify(r31.body));
  assert.equal(r31.body.to, '2027-01-19');
  assert.equal(r31.body.days, 31);
  assert.deepEqual(brief(r31.body, 's-to-plus1'), ['2027-01-19:expected']);
  assert.deepEqual(brief(r31.body, 's-to'), ['2027-01-18:expected']);
  assert.deepEqual(coreSummary(r31.body.summary), { expected_total: 120, charged_total: 0, overdue_total: 0, overdue_count: 0, expected_count: 3 });
  // 再多一天（to=2027-01-20）：s-today 的下一期 2027-01-20 恰好落入窗口；s-ancient 的下一期 2027-01-25 仍不出现
  const r32 = await upcoming(ctx, admin, `?today=${TODAY}&days=32`);
  assert.equal(r32.status, 200);
  assert.equal(r32.body.to, '2027-01-20');
  assert.deepEqual(brief(r32.body, 's-today'), ['2026-12-20:expected', '2027-01-20:expected']);
  assert.deepEqual(brief(r32.body, 's-to'), ['2027-01-18:expected']);
  assert.deepEqual(brief(r32.body, 's-to-plus1'), ['2027-01-19:expected']);
  assert.deepEqual(brief(r32.body, 's-ancient'), []);

  // ---- days=1 → from == to == 今天；仅今天到期项 ----
  const r1 = await upcoming(ctx, admin, `?today=${TODAY}&days=1`);
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.from, '2026-12-20');
  assert.equal(r1.body.to, '2026-12-20');
  assert.equal(r1.body.days, 1);
  assert.deepEqual((r1.body.items as any[]).map((i) => `${i.key}:${i.status}`), [
    'subscription:s-today:2026-12-20:expected',
  ]);
  assert.deepEqual(coreSummary(r1.body.summary), { expected_total: 20, charged_total: 0, overdue_total: 0, overdue_count: 0, expected_count: 1 });

  // ---- days=90（上限）→ to = 2027-03-19；monthly 按锚点日展开多次，不越界 ----
  const r90 = await upcoming(ctx, admin, `?today=${TODAY}&days=90`);
  assert.equal(r90.status, 200, JSON.stringify(r90.body));
  assert.equal(r90.body.days, 90);
  assert.equal(r90.body.to, addDays(TODAY, 89));
  assert.equal(r90.body.to, '2027-03-19');
  assert.deepEqual(brief(r90.body, 's-today'), [
    '2026-12-20:expected',
    '2027-01-20:expected',
    '2027-02-20:expected',
  ]);
  assert.deepEqual(brief(r90.body, 's-to'), ['2027-01-18:expected']);
  assert.deepEqual(brief(r90.body, 's-to-plus1'), ['2027-01-19:expected']);
  assert.deepEqual(brief(r90.body, 's-ancient'), ['2027-01-25:expected']);
  // expected：s-today 3×20 + s-to 40 + s-to-plus1 60 + s-ancient 70 = 230
  assert.deepEqual(coreSummary(r90.body.summary), { expected_total: 230, charged_total: 0, overdue_total: 0, overdue_count: 0, expected_count: 6 });
  // 所有项 key 唯一
  const keys90 = (r90.body.items as any[]).map((i) => i.key);
  assert.equal(new Set(keys90).size, keys90.length);

  // ---- today 上下界检查（today 前移 / 后移均正确反映）----
  const nextDay = addDays(TODAY, 1);
  const rNext = await upcoming(ctx, admin, `?today=${nextDay}&days=30`);
  assert.equal(rNext.status, 200);
  assert.equal(rNext.body.from, '2026-12-21');
  assert.equal(rNext.body.to, '2027-01-19');
  // 原先的今天（12-20）今起变为过期未匹配（overdue）；下一次 01-20 已超出 to=2027-01-19
  assert.deepEqual(brief(rNext.body, 's-today'), ['2026-12-20:overdue']);
  assert.deepEqual(brief(rNext.body, 's-to'), ['2027-01-18:expected']);
  assert.deepEqual(brief(rNext.body, 's-to-plus1'), ['2027-01-19:expected']);
  assert.deepEqual(coreSummary(rNext.body.summary), { expected_total: 100, charged_total: 0, overdue_total: 20, overdue_count: 1, expected_count: 2 });

  // ---- days 校验：只接受 1..90 的十进制整数（实现会 trim 首尾空白，' 5 ' / ' 30 ' 等价于 5 / 30；见 parseDays） ----
  const badDays = ['0', '91', '92', '1000', '-1', '-30', '1.5', '1.0', 'abc', '', '1e2', '0x10', '030', '+5', '5abc', '1,2'];
  for (const d of badDays) {
    const r = await upcoming(ctx, admin, `?today=${TODAY}&days=${encodeURIComponent(d)}`);
    assert.equal(r.status, 400, `days=${JSON.stringify(d)} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_query', `days=${JSON.stringify(d)}`);
    assert.equal(typeof r.body.message, 'string');
  }
  // 重复 days 参数（数组）也拒
  const dupDays = await upcoming(ctx, admin, `?today=${TODAY}&days=1&days=2`);
  assert.equal(dupDays.status, 400);
  assert.equal(dupDays.body.error, 'invalid_query');
  // 极小 / 极大非法值
  for (const d of ['999999999999999999999', '-999999999999999999999', 'Infinity', 'NaN']) {
    const r = await upcoming(ctx, admin, `?today=${TODAY}&days=${encodeURIComponent(d)}`);
    assert.equal(r.status, 400, `days=${d} 应 400`);
    assert.equal(r.body.error, 'invalid_query');
  }
  // 合法边界值 1 / 90 可接受
  for (const d of ['1', '90', ' 30 ']) {
    const r = await upcoming(ctx, admin, `?today=${TODAY}&days=${encodeURIComponent(d)}`);
    assert.equal(r.status, 200, `days=${JSON.stringify(d)} 应 200: ${JSON.stringify(r.body)}`);
  }

  // ---- today 校验 ----
  for (const bad of ['2026-02-30', '2026-13-01', '20261220', '2026-12-1', '', 'today', '2026-12-20T00:00:00Z', 'abcd-ef-gh']) {
    const r = await upcoming(ctx, admin, `?days=30&today=${encodeURIComponent(bad)}`);
    assert.equal(r.status, 400, `today=${JSON.stringify(bad)} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid_query');
  }
  // 闰年合法日期可接受
  const leap = await upcoming(ctx, admin, `?today=2028-02-29&days=1`);
  assert.equal(leap.status, 200, JSON.stringify(leap.body));
  assert.equal(leap.body.from, '2028-02-29');
  assert.equal(leap.body.to, '2028-02-29');

  // ---- 不传 today 时使用服务端（北京时区）当天 ----
  const noToday = await upcoming(ctx, admin, '?days=1');
  assert.equal(noToday.status, 200);
  const srvToday = shanghaiToday(new Date()).ymd;
  assert.equal(noToday.body.from, srvToday);
  assert.equal(noToday.body.to, srvToday);

  // ---- 纯只读：不生成交易、不改订阅 ----
  assert.equal(countRows(db, 'transactions'), txBefore, 'fixed-costs 不得自动生成真实交易');
  assert.equal(countRows(db, 'payment_events'), 0);
  assert.deepEqual(db.prepare(`SELECT * FROM subscriptions ORDER BY id`).all(), subBefore, 'fixed-costs 不得修改订阅');

  // 其他已认证成员也能读（订阅为家庭共享）
  const asB = await upcoming(ctx, b, `?today=${TODAY}&days=30`);
  assert.equal(asB.status, 200);
  assert.equal((asB.body.items as any[]).length, 2);
});

test('fixed-costs/upcoming：周期展开（weekly / 月度月末夹取 / quarterly / yearly）、停用与删除、周期规则按成员隔离', async () => {
  const ctx = await setup();
  const { app, db, admin, b } = ctx;
  const putSub = (body: Record<string, unknown>) => call(app, 'PUT', '/api/subscriptions', admin, body);
  const putRule = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/recurring-rules', who, body);

  // ---- 订阅（家庭共享）----
  const subs: Array<Record<string, unknown>> = [
    { id: 's-weekly', name: '周卡', amount: 10, billing_cycle: 'weekly', next_billing_date: '2026-12-13' },
    { id: 's-monthend', name: '月末保险', amount: 30, billing_cycle: 'monthly', next_billing_date: '2026-01-31' },
    { id: 's-quarterly', name: '季度体检', amount: 60, billing_cycle: 'quarterly', next_billing_date: '2026-09-30' },
    { id: 's-yearly', name: '年度会员', amount: 120, billing_cycle: 'yearly', next_billing_date: '2025-12-21' },
    { id: 's-inactive', name: '停用订阅', amount: 1, billing_cycle: 'monthly', next_billing_date: '2026-12-21', is_active: 0 },
    { id: 's-deleted', name: '已删订阅', amount: 2, billing_cycle: 'monthly', next_billing_date: '2026-12-21' },
  ];
  for (const s of subs) {
    const r = await putSub(s);
    assert.equal(r.status, 201, `创建订阅 ${s.id} 失败: ${JSON.stringify(r.body)}`);
  }
  const delSub = await call(app, 'DELETE', '/api/subscriptions/s-deleted', admin);
  assert.equal(delSub.status, 200, JSON.stringify(delSub.body));

  // ---- 周期规则（private：只属于创建者）----
  // 通用 PUT 缺必填字段 → 400（不再有 POST /api/recurring-rules 路由）
  const failedRule = await putRule(admin, {});
  assert.equal(failedRule.status, 400, JSON.stringify(failedRule.body));
  assert.equal(typeof failedRule.body.error, 'string');
  const rules: Array<[Member, Record<string, unknown>]> = [
    // 每月 31 号：需要夹到 2 月 28 日
    [admin, { id: 'r-31', name: '房贷', amount: 5000, type: 'expense', day_of_month: 31, start_date: '2026-01-01' }],
    // 收入型周期规则不是固定开销
    [admin, { id: 'r-income', name: '工资', amount: 9999, type: 'income', day_of_month: 21, start_date: '2026-01-01' }],
    // 停用规则
    [admin, { id: 'r-inactive', name: '停用规则', amount: 3, type: 'expense', day_of_month: 21, start_date: '2026-01-01', is_active: 0 }],
    // 有起止日期范围
    [admin, { id: 'r-range', name: '限定区间', amount: 8, type: 'expense', day_of_month: 1, start_date: '2026-12-28', end_date: '2027-02-15' }],
    // 回看窗口下界边界：每月 19 日（= 今天-31 天所在日）
    [admin, { id: 'r-lower', name: '下界当日', amount: 1, type: 'expense', day_of_month: 19, start_date: '2026-01-01' }],
    // 回看窗口下界前一日：11-19 不应出现，12 月 / 1 月正常
    [admin, { id: 'r-before', name: '下界前一日', amount: 2, type: 'expense', day_of_month: 18, start_date: '2026-01-01' }],
    // 属于 B 的规则：admin 不应看到
    [b, { id: 'r-b', name: '小美话费', amount: 50, type: 'expense', day_of_month: 22, start_date: '2026-01-01' }],
  ];
  for (const [who, body] of rules) {
    const r = await putRule(who, body);
    assert.equal(r.status, 201, `创建周期规则 ${body.id} 失败: ${JSON.stringify(r.body)}`);
  }
  // 管理员帮 B 创建私有规则被拒（owner_id 不允许写成他人）
  const forged = await putRule(admin, { id: 'r-forged', name: '越权规则', amount: 5, type: 'expense', day_of_month: 22, start_date: '2026-01-01', owner_id: b.id });
  assert.equal(forged.status, 403, JSON.stringify(forged.body));

  // ================= days=30（默认）：[2026-12-20, 2027-01-18]，回看 lower=2026-11-19 =================
  const r30 = await upcoming(ctx, admin, `?today=${TODAY}&days=30`);
  assert.equal(r30.status, 200, JSON.stringify(r30.body));

  // weekly：只从锚点 12-13 起向后每 7 天展开（不回溯到 11 月）
  assert.deepEqual(brief(r30.body, 's-weekly'), [
    '2026-12-13:overdue', '2026-12-20:expected', '2026-12-27:expected',
    '2027-01-03:expected', '2027-01-10:expected', '2027-01-17:expected',
  ]);

  // monthly 月末锚点 2026-01-31 → 11-30、12-31（01-31 超出 to）
  assert.deepEqual(brief(r30.body, 's-monthend'), ['2026-11-30:overdue', '2026-12-31:expected']);
  // quarterly 锚点 2026-09-30 → 12-30（09-30 在 lower 之前）
  assert.deepEqual(brief(r30.body, 's-quarterly'), ['2026-12-30:expected']);
  // yearly 锚点 2025-12-21 → 2026-12-21（2025-12-21 在 lower 之前）
  assert.deepEqual(brief(r30.body, 's-yearly'), ['2026-12-21:expected']);
  // 停用 / 软删订阅不出现
  assert.deepEqual(brief(r30.body, 's-inactive'), []);
  assert.deepEqual(brief(r30.body, 's-deleted'), []);

  // recurring 每月 31 日：11-30、12-31 夹到月末
  assert.deepEqual(brief(r30.body, 'r-31'), ['2026-11-30:overdue', '2026-12-31:expected']);
  assert.deepEqual(brief(r30.body, 'r-income'), []);
  assert.deepEqual(brief(r30.body, 'r-inactive'), []);
  // r-range：start 12-28，12-01 早于 start 被排除；01-01 在窗口内
  assert.deepEqual(brief(r30.body, 'r-range'), ['2027-01-01:expected']);
  // r-lower：11-19 恰为 lower（含），12-19 逾期；01-19 超出 to（01-18）
  assert.deepEqual(brief(r30.body, 'r-lower'), ['2026-11-19:overdue', '2026-12-19:overdue']);
  // r-before：11-18 在 lower 之前被排除；12-18 逾期；01-18 恰为 to → expected
  assert.deepEqual(brief(r30.body, 'r-before'), ['2026-12-18:overdue', '2027-01-18:expected']);
  // r-b 是 B 的私有规则：admin 看不到
  assert.deepEqual(brief(r30.body, 'r-b'), []);
  assert.deepEqual(brief(r30.body, 'r-forged'), []);
  // 再确认一次：admin 视图中的 recurring 项只来自自己的规则
  const adminRecurringSources = new Set((r30.body.items as any[]).filter((i) => i.kind === 'recurring').map((i) => i.source_id));
  assert.deepEqual([...adminRecurringSources].sort(), ['r-31', 'r-before', 'r-lower', 'r-range']);

  // 字段形状：recurring 项
  const mortgage = (r30.body.items as any[]).find((i) => i.key === 'recurring:r-31:2026-12-31');
  assert.ok(mortgage);
  assert.equal(mortgage.kind, 'recurring');
  assert.equal(mortgage.source_id, 'r-31');
  assert.equal(mortgage.title, '房贷');
  assert.equal(mortgage.amount, 5000);
  assert.equal(mortgage.due_date, '2026-12-31');
  assert.equal(mortgage.status, 'expected');
  // 字段形状：subscription 项
  const weeklyItem = (r30.body.items as any[]).find((i) => i.key === 'subscription:s-weekly:2026-12-20');
  assert.ok(weeklyItem);
  assert.equal(weeklyItem.kind, 'subscription');
  assert.equal(weeklyItem.title, '周卡');
  assert.equal(weeklyItem.amount, 10);

  // 整体按 due_date 升序；key 唯一
  const all30 = r30.body.items as any[];
  for (let i = 1; i < len(all30); i++) assert.ok(String(all30[i - 1].due_date) <= String(all30[i].due_date), 'items 应按 due_date 升序');
  assert.equal(new Set(all30.map((i) => i.key)).size, all30.length);
  // 逐项重算 summary，防止汇总与明细不一致
  const expectSummary = (items: any[]) => {
    const cents = (st: string) => items.filter((i) => i.status === st).reduce((s, i) => s + Math.round(i.amount * 100), 0);
    return {
      expected_total: cents('expected') / 100,
      charged_total: cents('charged') / 100,
      overdue_total: cents('overdue') / 100,
      overdue_count: items.filter((i) => i.status === 'overdue').length,
      expected_count: items.filter((i) => i.status === 'expected').length,
    };
  };
  assert.deepEqual(coreSummary(r30.body.summary), expectSummary(all30));

  // ================= 其它窗口：验证边界只由 [lower, to] 决定 =================
  // days=8 → to = 12-27：weekly 最后一项是 12-27，之后 01-03 不在窗口内
  const r8 = await upcoming(ctx, admin, `?today=${TODAY}&days=8`);
  assert.equal(r8.status, 200, JSON.stringify(r8.body));
  assert.equal(r8.body.to, '2026-12-27');
  assert.deepEqual(brief(r8.body, 's-weekly'), [
    '2026-12-13:overdue', '2026-12-20:expected', '2026-12-27:expected',
  ]);
  // days=10 → to = 2026-12-29：quarterly 的 12-30 还不到 → 不出现；days=11 → to = 12-30 出现
  const r10 = await upcoming(ctx, admin, `?today=${TODAY}&days=10`);
  assert.equal(r10.body.to, '2026-12-29');
  assert.deepEqual(brief(r10.body, 's-quarterly'), []);
  const r11 = await upcoming(ctx, admin, `?today=${TODAY}&days=11`);
  assert.equal(r11.body.to, '2026-12-30');
  assert.deepEqual(brief(r11.body, 's-quarterly'), ['2026-12-30:expected']);

  // days=60 → to = 2027-02-17：r-range 纳入 02-01，但不含 03-01（end_date=02-15 且超出 to）
  const r60 = await upcoming(ctx, admin, `?today=${TODAY}&days=60`);
  assert.equal(r60.status, 200, JSON.stringify(r60.body));
  assert.equal(r60.body.to, '2027-02-17');
  assert.deepEqual(brief(r60.body, 'r-range'), ['2027-01-01:expected', '2027-02-01:expected']);

  // days=90 → to = 2027-03-19：月度 31 日夹到 2 月 28 日；r-range 03-01 超过 end_date 被排除
  const r90 = await upcoming(ctx, admin, `?today=${TODAY}&days=90`);
  assert.equal(r90.status, 200, JSON.stringify(r90.body));
  assert.equal(r90.body.to, '2027-03-19');
  assert.deepEqual(brief(r90.body, 's-monthend'), [
    '2026-11-30:overdue', '2026-12-31:expected', '2027-01-31:expected', '2027-02-28:expected',
  ]);
  assert.deepEqual(brief(r90.body, 'r-31'), [
    '2026-11-30:overdue', '2026-12-31:expected', '2027-01-31:expected', '2027-02-28:expected',
  ]);
  // 下一期 2027-03-30 超出 to=2027-03-19，不纳入
  assert.deepEqual(brief(r90.body, 's-quarterly'), ['2026-12-30:expected']);
  assert.deepEqual(brief(r90.body, 'r-range'), ['2027-01-01:expected', '2027-02-01:expected']);
  // 3 月 20 日超出 to，s-today 只展开到 2 月 20 日
  assert.deepEqual(brief(r90.body, 's-today'), []);
  assert.deepEqual(coreSummary(r90.body.summary), expectSummary(r90.body.items));

  // days=31 → to = 2027-01-19：r-lower 的 01-19、r-before 的 01-19（不存在，18 号）
  const r31 = await upcoming(ctx, admin, `?today=${TODAY}&days=31`);
  assert.equal(r31.body.to, '2027-01-19');
  assert.deepEqual(brief(r31.body, 'r-lower'), ['2026-11-19:overdue', '2026-12-19:overdue', '2027-01-19:expected']);
  assert.deepEqual(brief(r31.body, 'r-before'), ['2026-12-18:overdue', '2027-01-18:expected']);
  // 而 days=30 时 01-19 不出现（已在上方断言）

  // ================= B 的视角：自己的规则可见，admin 的规则不可见；订阅共享可见 =================
  const b30 = await upcoming(ctx, b, `?today=${TODAY}&days=30`);
  assert.equal(b30.status, 200, JSON.stringify(b30.body));
  assert.deepEqual(brief(b30.body, 'r-b'), ['2026-11-22:overdue', '2026-12-22:expected']);
  assert.deepEqual(brief(b30.body, 'r-31'), []);
  assert.deepEqual(brief(b30.body, 'r-range'), []);
  assert.deepEqual(brief(b30.body, 'r-lower'), []);
  assert.deepEqual([...new Set((b30.body.items as any[]).filter((i) => i.kind === 'recurring').map((i) => i.source_id))], ['r-b']);
  // 订阅是家庭共享：B 的视图里同样有周卡/月末保险等
  assert.deepEqual(brief(b30.body, 's-yearly'), ['2026-12-21:expected']);
  assert.deepEqual(brief(b30.body, 's-weekly'), brief(r30.body, 's-weekly'));
  assert.deepEqual(coreSummary(b30.body.summary), expectSummary(b30.body.items));

  // 再确认 B 视图不含 admin 的规则 key
  assert.ok(!(b30.body.items as any[]).some((i) => String(i.key).startsWith('recurring:r-31:') || String(i.key).startsWith('recurring:r-lower:')));

  // 全程不生成交易
  assert.equal(countRows(db, 'transactions'), 0, 'fixed-costs 不得自动生成真实交易');
  assert.equal(countRows(db, 'payment_events'), 0);

  // 规则上的起止日期被保留（没有被展开过程改写）
  const ruleRow = db.prepare(`SELECT * FROM recurring_rules WHERE id = 'r-range'`).get() as any;
  assert.equal(ruleRow.start_date, '2026-12-28');
  assert.equal(ruleRow.end_date, '2027-02-15');
  assert.equal(ruleRow.type, 'expense');
});

// 小工具：避免 TS 对 `let len` 之类未声明变量的意外依赖
const len = (arr: any[] | any) => (arr as any[]).length;

test('fixed-costs/upcoming：charged 匹配规则（±1 天 / 金额到分 / 仅本人 / 仅未删支出 / 排除 transfer）且不自动生成交易', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const putSub = (body: Record<string, unknown>) => call(app, 'PUT', '/api/subscriptions', admin, body);
  const putTx = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/transactions', who, body);

  const subs: Array<Record<string, unknown>> = [
    { id: 's-elec', name: '充电费', amount: 88.8, billing_cycle: 'monthly', next_billing_date: '2026-12-25' },
    { id: 's-water', name: '水费', amount: 12.34, billing_cycle: 'monthly', next_billing_date: '2026-12-10' },
    { id: 's-gap', name: '误差两天', amount: 7.77, billing_cycle: 'monthly', next_billing_date: '2026-12-28' },
    { id: 's-overdue', name: '已过期待核对', amount: 5, billing_cycle: 'monthly', next_billing_date: '2026-12-15' },
    { id: 's-income', name: '收入不计', amount: 66, billing_cycle: 'yearly', next_billing_date: '2026-12-22' },
    { id: 's-transfer', name: '内部划转不计', amount: 44, billing_cycle: 'yearly', next_billing_date: '2026-12-23' },
    { id: 's-del', name: '已删流水不计', amount: 33, billing_cycle: 'yearly', next_billing_date: '2026-12-24' },
    { id: 's-other', name: '他人代付', amount: 99, billing_cycle: 'yearly', next_billing_date: '2026-12-27' },
  ];
  for (const s of subs) {
    const r = await putSub(s);
    assert.equal(r.status, 201, `创建订阅 ${s.id} 失败: ${JSON.stringify(r.body)}`);
  }

  // ---- admin 的流水 ----
  // 充电费 12-25 到期：12-26 00:30(+08) 支出 88.80 → 北京日 12-26，+1 天 → charged
  let r = await putTx(admin, { id: 'tx-elec', amount: 88.8, type: 'expense', occurred_at: '2026-12-26T00:30:00+08:00', counterparty: '电力公司' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 水费 12-10 到期：12-09 23:59:59(+08) 支出 12.34 → 北京日 12-09，-1 天 → charged（临界时刻）
  r = await putTx(admin, { id: 'tx-water', amount: 12.34, type: 'expense', occurred_at: '2026-12-09T23:59:59+08:00', counterparty: '自来水' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 金额差 1 分（12.35）且日期更贴近 12-10：不得顶上 12-10 的水费
  r = await putTx(admin, { id: 'tx-water-cents', amount: 12.35, type: 'expense', occurred_at: '2026-12-10T08:00:00+08:00', counterparty: '自来水公司二' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 误差两天 12-28 到期：12-30 支出 7.77 → +2 天，不匹配
  r = await putTx(admin, { id: 'tx-gap', amount: 7.77, type: 'expense', occurred_at: '2026-12-30T10:00:00+08:00', counterparty: '摊位' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 收入 66 在 12-22：type=income 不算扣款
  r = await putTx(admin, { id: 'tx-income', amount: 66, type: 'income', occurred_at: '2026-12-22T10:00:00+08:00', counterparty: '退款' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 内部划转 44 在 12-23：kind=transfer 不算消费扣款
  r = await putTx(admin, { id: 'tx-transfer', amount: 44, type: 'expense', kind: 'transfer', occurred_at: '2026-12-23T10:00:00+08:00', counterparty: '转出' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 已软删的支出 33 在 12-24：不算
  r = await putTx(admin, { id: 'tx-del', amount: 33, type: 'expense', occurred_at: '2026-12-24T10:00:00+08:00', counterparty: '书店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const del = await call(app, 'DELETE', '/api/transactions/tx-del', admin);
  assert.equal(del.status, 200, JSON.stringify(del.body));

  // ---- B 的流水 ----
  // B 在 12-27 支出 99（s-other）：只应计入 B 的视图
  r = await putTx(b, { id: 'tx-other', amount: 99, type: 'expense', occurred_at: '2026-12-27T10:00:00+08:00', counterparty: '小美代付' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // B 在 12-25 支出 88.8（s-elec）：只应计入 B 的视图
  r = await putTx(b, { id: 'tx-b-elec', amount: 88.8, type: 'expense', occurred_at: '2026-12-25T09:00:00+08:00', counterparty: 'B 交电费' });
  assert.equal(r.status, 201, JSON.stringify(r.body));

  const txBefore = countRows(db, 'transactions');
  const peBefore = countRows(db, 'payment_events');

  // ================= admin 视图 =================
  const a = await upcoming(ctx, admin, `?today=${TODAY}&days=30`);
  assert.equal(a.status, 200, JSON.stringify(a.body));

  // 充电费：锚点 12-25（只向后展开，下一期 2027-01-25 超出窗口），被 12-26 的 88.8 支出核销
  assert.deepEqual(brief(a.body, 's-elec'), ['2026-12-25:charged']);
  // 水费：12-10 被 12-09 的 12.34 核销（-1 天，跨日）；01-10 无匹配（12-10 那笔 12.35 金额差 1 分）
  assert.deepEqual(brief(a.body, 's-water'), ['2026-12-10:charged', '2027-01-10:expected']);
  // 误差两天：12-30 的支出差 +2 天，不核销
  assert.deepEqual(brief(a.body, 's-gap'), ['2026-12-28:expected']);
  // 已过期未匹配
  assert.deepEqual(brief(a.body, 's-overdue'), ['2026-12-15:overdue', '2027-01-15:expected']);
  // 收入 / transfer / 已软删流水均不核销
  assert.deepEqual(brief(a.body, 's-income'), ['2026-12-22:expected']);
  assert.deepEqual(brief(a.body, 's-transfer'), ['2026-12-23:expected']);
  assert.deepEqual(brief(a.body, 's-del'), ['2026-12-24:expected']);
  // 他人（B）代付不核销 admin 的账
  assert.deepEqual(brief(a.body, 's-other'), ['2026-12-27:expected']);

  const aById = (src: string) => (a.body.items as any[]).filter((i) => i.source_id === src);
  assert.equal(aById('s-elec').length, 1);
  assert.equal(aById('s-water').length, 2);
  assert.equal(aById('s-other').length, 1);
  // 汇总：expected 12.34+7.77+5+66+44+33+99 = 267.11；charged 88.8+12.34 = 101.14；overdue 仅 s-overdue 12-15 = 5
  assert.deepEqual(coreSummary(a.body.summary), { expected_total: 267.11, charged_total: 101.14, overdue_total: 5, overdue_count: 1, expected_count: 7 });
  // 逐项重算核对汇总
  const recompute = (items: any[]) => {
    const sum = (st: string) => items.filter((i) => i.status === st).reduce((s, i) => s + Math.round(i.amount * 100), 0) / 100;
    return {
      expected_total: sum('expected'),
      charged_total: sum('charged'),
      overdue_total: sum('overdue'),
      overdue_count: items.filter((i) => i.status === 'overdue').length,
      expected_count: items.filter((i) => i.status === 'expected').length,
    };
  };
  assert.deepEqual(coreSummary(a.body.summary), recompute(a.body.items));
  // 明细按 due_date 升序、key 唯一
  for (let i = 1; i < a.body.items.length; i++) {
    assert.ok(String(a.body.items[i - 1].due_date) <= String(a.body.items[i].due_date), 'items 应按 due_date 升序');
  }
  assert.equal(new Set((a.body.items as any[]).map((i) => i.key)).size, (a.body.items as any[]).length);
  // 每个 charged 项都确实来自本人的未删支出流水记录（仅验证统计口径：charged 项不凭空产生交易）
  const chargedKeys = (a.body.items as any[]).filter((i) => i.status === 'charged').map((i) => i.key).sort();
  assert.deepEqual(chargedKeys, ['subscription:s-elec:2026-12-25', 'subscription:s-water:2026-12-10']);

  // ================= B 视图：自己的流水只核销自己的项；订阅共享 =================
  const bv = await upcoming(ctx, b, `?today=${TODAY}&days=30`);
  assert.equal(bv.status, 200, JSON.stringify(bv.body));
  // B 的 s-other（99）被自己的 tx-other 核销；admin 视图里它是 expected
  assert.deepEqual(brief(bv.body, 's-other'), ['2026-12-27:charged']);
  // B 的 s-elec 被自己的 tx-b-elec 核销，但仍为 charged（admin 的是自己那笔）
  assert.deepEqual(brief(bv.body, 's-elec'), ['2026-12-25:charged']);
  // B 没有 12.34 的支出：12-10 逾期；01-10 expected
  assert.deepEqual(brief(bv.body, 's-water'), ['2026-12-10:overdue', '2027-01-10:expected']);
  // B 没有 tx-gap：12-28 expected（admin 的 7.77 支出不跨成员匹配）
  assert.deepEqual(brief(bv.body, 's-gap'), ['2026-12-28:expected']);
  // B 没有收入/划转/已删流水：对应项均为 expected
  assert.deepEqual(brief(bv.body, 's-income'), ['2026-12-22:expected']);
  assert.deepEqual(brief(bv.body, 's-transfer'), ['2026-12-23:expected']);
  assert.deepEqual(brief(bv.body, 's-del'), ['2026-12-24:expected']);
  assert.deepEqual(brief(bv.body, 's-overdue'), ['2026-12-15:overdue', '2027-01-15:expected']);
  // B 汇总：expected 12.34+7.77+5+66+44+33 = 168.11；charged 88.8+99 = 187.8；overdue 12.34+5 = 17.34
  assert.deepEqual(coreSummary(bv.body.summary), { expected_total: 168.11, charged_total: 187.8, overdue_total: 17.34, overdue_count: 2, expected_count: 6 });
  assert.deepEqual(coreSummary(bv.body.summary), recompute(bv.body.items));

  // ================= C 视图：没有任何流水/订阅私有项 → 全部订阅依据“共享订阅 + 自己无流水”判定 =================
  const cv = await upcoming(ctx, c, `?today=${TODAY}&days=30`);
  assert.equal(cv.status, 200, JSON.stringify(cv.body));
  assert.deepEqual(brief(cv.body, 's-elec'), ['2026-12-25:expected']);
  assert.deepEqual(brief(cv.body, 's-water'), ['2026-12-10:overdue', '2027-01-10:expected']);
  assert.deepEqual(brief(cv.body, 's-other'), ['2026-12-27:expected']);
  assert.deepEqual(brief(cv.body, 's-gap'), ['2026-12-28:expected']);
  assert.equal(cv.body.summary.charged_total, 0);
  assert.equal(cv.body.summary.overdue_count, 2);
  assert.equal(cv.body.summary.expected_count, 8);

  // ================= 纯只读：行数不变；被删除的流水仍保持软删；流水本身未被改写 =================
  assert.equal(countRows(db, 'transactions'), txBefore, '查询 fixed-costs 前后交易行数必须一致');
  assert.equal(countRows(db, 'payment_events'), peBefore);
  const txDelRow = db.prepare(`SELECT deleted_at FROM transactions WHERE id = 'tx-del'`).get() as any;
  assert.ok(txDelRow.deleted_at !== null, '已删流水不应被 fixed-costs 复活');
  const txWater = db.prepare(`SELECT amount, type, occurred_at, deleted_at FROM transactions WHERE id = 'tx-water'`).get() as any;
  assert.equal(txWater.amount, 12.34);
  assert.equal(txWater.type, 'expense');
  assert.equal(txWater.deleted_at, null);
  assert.equal(txWater.occurred_at, '2026-12-09T15:59:59.000Z', '写入层将带时区时间归一为 UTC ISO');

  // ================= 交易是 private：成员之间互相读不到、改不了 =================
  // admin 读不到 B 的流水
  const adminTxList = await call(app, 'GET', '/api/transactions?limit=2000', admin);
  assert.equal(adminTxList.status, 200, JSON.stringify(adminTxList.body));
  const adminTxIds = (adminTxList.body.rows as any[]).map((t) => t.id);
  assert.ok(adminTxIds.includes('tx-elec'));
  assert.ok(!adminTxIds.includes('tx-b-elec'), 'admin 不应在列表里看到 B 的私有流水');
  assert.ok(!adminTxIds.includes('tx-other'));
  const adminReadB = await call(app, 'GET', '/api/transactions/tx-b-elec', admin);
  assert.equal(adminReadB.status, 404);
  assert.equal(adminReadB.body.error, 'not_found');
  // admin 也不能改写 B 的流水
  const adminHijack = await call(app, 'PUT', '/api/transactions', admin, {
    id: 'tx-b-elec', amount: 1, type: 'expense', occurred_at: '2026-12-25T09:00:00+08:00', counterparty: '篡改',
  });
  assert.equal(adminHijack.status, 403, JSON.stringify(adminHijack.body));
  const bElec = db.prepare(`SELECT amount, owner_id, counterparty FROM transactions WHERE id = 'tx-b-elec'`).get() as any;
  assert.equal(bElec.amount, 88.8);
  assert.equal(bElec.owner_id, b.id);
  assert.equal(bElec.counterparty, 'B 交电费');

  // B 读不到 admin 的流水
  const bTxList = await call(app, 'GET', '/api/transactions?limit=2000', b);
  assert.equal(bTxList.status, 200);
  const bTxIds = (bTxList.body.rows as any[]).map((t) => t.id);
  assert.ok(bTxIds.includes('tx-b-elec'));
  assert.ok(!bTxIds.includes('tx-elec'), 'B 不应看到 admin 的私有流水');
  const bReadAdmin = await call(app, 'GET', '/api/transactions/tx-elec', b);
  assert.equal(bReadAdmin.status, 404);
  const bHijack = await call(app, 'PUT', '/api/transactions', b, {
    id: 'tx-elec', amount: 1, type: 'expense', occurred_at: '2026-12-26T00:30:00+08:00', counterparty: '篡改',
  });
  assert.equal(bHijack.status, 403, JSON.stringify(bHijack.body));
  const aElec = db.prepare(`SELECT amount, owner_id, counterparty FROM transactions WHERE id = 'tx-elec'`).get() as any;
  assert.equal(aElec.amount, 88.8);
  assert.equal(aElec.owner_id, admin.id);
  assert.equal(aElec.counterparty, '电力公司');
});

// ---------------------------------------------------------------------------
// 5) reconcile/today
// ---------------------------------------------------------------------------

test('reconcile/today：支付事件 + 疑似重复 + 待确认账单的合并、排序、隔离与只读', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const putTx = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/transactions', who, body);

  const addEvent = (id: string, ownerId: string, f: Record<string, any>) => {
    const ts = new Date().toISOString();
    db.prepare(
      `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, merchant, counterparty, note, occurred_at, linked_txn_id, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      id, ownerId, f.kind ?? 'payment', f.direction ?? 'expense', f.status ?? 'pending',
      f.amount_cents ?? null, f.needs_amount ?? 0, f.merchant ?? null, f.counterparty ?? null, f.note ?? null,
      f.occurred_at, f.linked_txn_id ?? null, ts, ts, f.deleted_at ?? null,
    );
  };

  // ================= admin 的交易 =================
  // 1) 待确认 + 被 pending 支付事件关联 → 只由事件条目代表
  let r = await putTx(admin, { id: 'tx-linked', amount: 50, type: 'expense', occurred_at: '2026-12-15T02:00:00.000Z', counterparty: '超市', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 2) 普通待确认账单
  r = await putTx(admin, { id: 'tx-plain-pending', amount: 18.5, type: 'expense', occurred_at: '2026-12-18T10:00:00.000Z', counterparty: '出租车', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 3) 规则 A：同额同方向、恰好 10 分钟 → 只标记后一笔（且它是 pending：duplicate_suspect 优先于 bill_pending）
  r = await putTx(admin, { id: 'tx-dup-a1', amount: 77.7, type: 'expense', occurred_at: '2026-12-19T08:00:00.000Z', counterparty: 'A店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-dup-a2', amount: 77.7, type: 'expense', occurred_at: '2026-12-19T08:10:00.000Z', counterparty: 'B店', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 4) 规则 A：相差 10 分 1 秒 → 不触发
  r = await putTx(admin, { id: 'tx-dup-b1', amount: 55.5, type: 'expense', occurred_at: '2026-12-16T08:00:00.000Z', counterparty: '甲' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-dup-b2', amount: 55.5, type: 'expense', occurred_at: '2026-12-16T08:10:01.000Z', counterparty: '乙' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 5) 相邻但 type 不同（收入）→ 规则 A 不触发（与同额支出不互算）
  r = await putTx(admin, { id: 'tx-dup-c1', amount: 55.5, type: 'income', occurred_at: '2026-12-16T08:05:00.000Z', counterparty: '丙' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 6) 规则 B：同商户（trim 后）同一北京日 ≥2 笔 → 后一笔标记；跨北京日不算
  //    12-19 10:00 与 14:00（北京）同商户；12-20 01:00（北京）跨日不计入当天
  r = await putTx(admin, { id: 'tx-dup-m1', amount: 12, type: 'expense', occurred_at: '2026-12-19T02:00:00.000Z', counterparty: ' 星巴克 ' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-dup-m2', amount: 13, type: 'expense', occurred_at: '2026-12-19T06:00:00.000Z', counterparty: '星巴克' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-dup-m3', amount: 14, type: 'expense', occurred_at: '2026-12-19T17:00:00.000Z', counterparty: '星巴克' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 7) 双规则同时命中：x1/x2 同额同向 5 分钟内 + 同商户同日 → x2 两个原因都写入 detail
  r = await putTx(admin, { id: 'tx-x1', amount: 21.21, type: 'expense', occurred_at: '2026-12-14T05:00:00.000Z', counterparty: '同店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-x2', amount: 21.21, type: 'expense', occurred_at: '2026-12-14T05:05:00.000Z', counterparty: '同店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 8) kind=transfer 的流水即使同额同商户相邻也不参与重复判定
  r = await putTx(admin, { id: 'tx-tr1', amount: 31, type: 'expense', kind: 'transfer', occurred_at: '2026-12-19T09:00:00.000Z', counterparty: '还信用卡' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-tr2', amount: 31, type: 'expense', kind: 'transfer', occurred_at: '2026-12-19T09:03:00.000Z', counterparty: '还信用卡' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 9) 已软删的待确认账单不出现
  r = await putTx(admin, { id: 'tx-del', amount: 88, type: 'expense', occurred_at: '2026-12-17T01:00:00.000Z', counterparty: '已删账单', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const del = await call(app, 'DELETE', '/api/transactions/tx-del', admin);
  assert.equal(del.status, 200, JSON.stringify(del.body));
  // 10) 已确认且无重复迹象的普通流水不出现
  r = await putTx(admin, { id: 'tx-normal', amount: 3.5, type: 'expense', occurred_at: '2026-12-13T03:00:00.000Z', counterparty: '便利店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));

  // ================= admin 的支付收件箱事件 =================
  addEvent('pe-pending', admin.id, { amount_cents: 2345, merchant: '咖啡店', occurred_at: '2026-12-19T03:00:00.000Z' });
  addEvent('pe-needs-amount', admin.id, { kind: 'red_packet', needs_amount: 1, amount_cents: null, counterparty: '老王', occurred_at: '2026-12-20T01:00:00.000Z' });
  // 已关联交易 tx-linked 的 pending 事件：代表该交易出现；因为最早，所以不在 byMerchantDay 里与其它交易构成重复
  addEvent('pe-linked', admin.id, { amount_cents: 5000, merchant: '超市', occurred_at: '2026-12-15T02:00:00.000Z', linked_txn_id: 'tx-linked' });
  // 非待处理状态 / 软删事件均不出现
  addEvent('pe-ignored', admin.id, { status: 'ignored', amount_cents: 100, merchant: '忽略', occurred_at: '2026-12-19T01:00:00.000Z' });
  addEvent('pe-resolved', admin.id, { status: 'resolved', amount_cents: 200, merchant: '已解决', occurred_at: '2026-12-19T01:00:00.000Z' });
  addEvent('pe-recorded', admin.id, { status: 'recorded', amount_cents: 300, merchant: '已记录', occurred_at: '2026-12-19T01:00:00.000Z' });
  addEvent('pe-deleted', admin.id, { amount_cents: 400, merchant: '已删除', occurred_at: '2026-12-19T01:00:00.000Z', deleted_at: new Date().toISOString() });

  // ================= B 的交易与事件（用于隔离断言）=================
  r = await putTx(b, { id: 'tx-b-pending', amount: 6.6, type: 'expense', occurred_at: '2026-12-18T12:00:00.000Z', counterparty: 'B的账单', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  addEvent('pe-b-pending', b.id, { amount_cents: 6600, merchant: '小美的商户', occurred_at: '2026-12-18T01:00:00.000Z' });

  // 只读快照（在所有数据就绪后、调用接口前）
  const txSnapshotSql = `SELECT id, confirm_status, updated_at, deleted_at, amount FROM transactions ORDER BY id`;
  const peSnapshotSql = `SELECT id, status, linked_txn_id, needs_amount, updated_at, deleted_at FROM payment_events ORDER BY id`;
  const txSnapBefore = JSON.stringify(db.prepare(txSnapshotSql).all());
  const peSnapBefore = JSON.stringify(db.prepare(peSnapshotSql).all());

  // ================= admin 视图 =================
  const resA = await call(app, 'GET', '/api/reconcile/today', admin);
  assert.equal(resA.status, 200, JSON.stringify(resA.body));
  const bodyA = resA.body;
  // 响应只含服务端字段（不含 outbox / 客户端待发队列）
  // v1.9（统一财务口径，见 docs/v18/server-finance.md）：在原有 4 个字段之外追加只读财务摘要
  //   month / month_spent(净消费) / month_income(普通收入) / month_refund / month_cash_expense /
  //   month_reimbursed_offset / month_written_off_added / receivables / receivables_cents /
  //   receivables_count / finance_basis。仍为精确集合断言（不得混入客户端字段）。
  // v2.5.22 起响应新增 capabilities（如 ledger_merge 能力声明），供新客户端降级判断。
  assert.deepEqual(Object.keys(bodyA).sort(), [
    'capabilities', 'date', 'finance_basis', 'items', 'month', 'month_cash_expense', 'month_income', 'month_refund',
    'month_reimbursed_offset', 'month_spent', 'month_written_off_added', 'needs_me_count', 'receivables',
    'receivables_cents', 'receivables_count', 'retrying_count',
  ]);
  assert.equal(bodyA.date, shanghaiToday(new Date()).ymd);
  assert.equal(bodyA.retrying_count, 0, '当前 schema 无 retry 列/状态，retrying_count 恒 0');
  assert.equal(bodyA.needs_me_count, 7);

  const itemsA = bodyA.items as any[];
  assert.deepEqual(itemsA.map((i) => i.key), [
    'payment_event:pe-needs-amount', // 2026-12-20T01:00Z
    'transaction:tx-dup-a2', // 2026-12-19T08:10Z
    'transaction:tx-dup-m2', // 2026-12-19T06:00Z
    'payment_event:pe-pending', // 2026-12-19T03:00Z
    'transaction:tx-plain-pending', // 2026-12-18T10:00Z
    'payment_event:pe-linked', // 2026-12-15T02:00Z
    'transaction:tx-x2', // 2026-12-14T05:05Z
  ], `reconcile items 顺序不符合预期: ${JSON.stringify(itemsA.map((i) => [i.key, i.kind, i.occurred_at]))}`);

  const byKeyA = new Map(itemsA.map((i) => [i.key, i]));
  const expectItem = (key: string, exp: Record<string, any>) => {
    const item = byKeyA.get(key);
    assert.ok(item, `缺少 item ${key}`);
    for (const [k, v] of Object.entries(exp)) assert.equal(item[k], v, `${key}.${k}`);
    assert.equal(typeof item.detail, 'string');
    assert.ok(item.detail.length > 0, `${key}.detail 不应为空`);
    assert.equal(item.status, 'needs_me', `${key}.status`);
    assert.equal('owner_id' in item, false, '不应向客户端泄露 owner_id');
    return item;
  };

  // 1) 待补金额的支付事件：amount_cents 为 NULL → 不输出 amount 字段；kind=red_packet 默认标题逻辑走 counterparty
  const evNeeds = expectItem('payment_event:pe-needs-amount', {
    kind: 'payment_pending', title: '老王', occurred_at: '2026-12-20T01:00:00.000Z', source_id: 'pe-needs-amount',
  });
  assert.equal(Object.prototype.hasOwnProperty.call(evNeeds, 'amount'), false, '待补金额事件不应有 amount 字段');
  assert.ok(evNeeds.detail.includes('待补金额'));
  // 2) 普通支付事件：amount_cents/100
  const evPending = expectItem('payment_event:pe-pending', {
    kind: 'payment_pending', title: '咖啡店', amount: 23.45, occurred_at: '2026-12-19T03:00:00.000Z', source_id: 'pe-pending',
  });
  assert.ok(evPending.detail.includes('待确认'));
  // 3) 已关联交易的事件：用事件标题/金额，交易不重复出现
  expectItem('payment_event:pe-linked', {
    kind: 'payment_pending', title: '超市', amount: 50, occurred_at: '2026-12-15T02:00:00.000Z', source_id: 'pe-linked',
  });
  assert.equal(byKeyA.has('transaction:tx-linked'), false, '已被 pending 事件关联的交易不应再作为 transaction 项出现');
  // 4) 普通待确认账单
  const billPending = expectItem('transaction:tx-plain-pending', {
    kind: 'bill_pending', title: '出租车', amount: 18.5, occurred_at: '2026-12-18T10:00:00.000Z', source_id: 'tx-plain-pending',
  });
  assert.equal(billPending.detail, '账单待确认');
  assert.ok(billPending.detail.includes('待确认'));
  // 5) 规则 A 的疑似重复（pending 账单被 duplicate_suspect 覆盖）
  const dupA2 = expectItem('transaction:tx-dup-a2', {
    kind: 'duplicate_suspect', title: 'B店', amount: 77.7, occurred_at: '2026-12-19T08:10:00.000Z', source_id: 'tx-dup-a2',
  });
  assert.ok(dupA2.detail.includes('疑似重复'));
  assert.ok(dupA2.detail.includes('10 分钟'), `规则 A detail 应含 10 分钟: ${dupA2.detail}`);
  assert.ok(!dupA2.detail.includes('同商户'), '规则 B 不应命中（商户不同）');
  // 6) 规则 B 的疑似重复（金额不同，仅同商户同日）
  const dupM2 = expectItem('transaction:tx-dup-m2', {
    kind: 'duplicate_suspect', title: '星巴克', amount: 13, occurred_at: '2026-12-19T06:00:00.000Z', source_id: 'tx-dup-m2',
  });
  assert.ok(dupM2.detail.includes('疑似重复'));
  assert.ok(dupM2.detail.includes('同商户'), `规则 B detail 应含 同商户: ${dupM2.detail}`);
  assert.ok(!dupM2.detail.includes('10 分钟'), '规则 A 不应命中（金额不同）');
  // 7) 双规则同时命中
  const dupX2 = expectItem('transaction:tx-x2', {
    kind: 'duplicate_suspect', title: '同店', amount: 21.21, occurred_at: '2026-12-14T05:05:00.000Z', source_id: 'tx-x2',
  });
  assert.ok(dupX2.detail.includes('10 分钟') && dupX2.detail.includes('同商户'), `双原因 detail: ${dupX2.detail}`);

  // 未出现项：
  const keysA = new Set(itemsA.map((i) => i.key));
  for (const hidden of [
    'transaction:tx-linked', // 由 pe-linked 代表
    'transaction:tx-dup-a1', // 规则 A 只标记后一笔
    'transaction:tx-dup-b1', 'transaction:tx-dup-b2', // 10 分 1 秒不触发；商户/金额都不同
    'transaction:tx-dup-c1', // 收入且仅一笔
    'transaction:tx-dup-m1', 'transaction:tx-dup-m3', // 商户日组内保留最早；m3 跨北京日
    'transaction:tx-x1', // 只标记后一笔
    'transaction:tx-tr1', 'transaction:tx-tr2', // transfer 不参与
    'transaction:tx-del', // 已软删
    'transaction:tx-normal', // 已确认且无重复
    'payment_event:pe-ignored', 'payment_event:pe-resolved', 'payment_event:pe-recorded', 'payment_event:pe-deleted',
    'payment_event:pe-b-pending', 'transaction:tx-b-pending', // B 的私有数据
  ]) {
    assert.ok(!keysA.has(hidden), `不应出现 ${hidden}`);
  }
  // items 中不应出现任何非 admin 的 source_id
  assert.ok(!itemsA.some((i) => ['pe-b-pending', 'tx-b-pending', 'tx-b-elec', 'tx-other'].includes(i.source_id)));

  // ================= B 视图：只含自己的待处理项 =================
  const resB = await call(app, 'GET', '/api/reconcile/today', b);
  assert.equal(resB.status, 200, JSON.stringify(resB.body));
  assert.equal(resB.body.date, shanghaiToday(new Date()).ymd);
  assert.deepEqual((resB.body.items as any[]).map((i) => `${i.key}:${i.kind}`), [
    'transaction:tx-b-pending:bill_pending', // 2026-12-18T12:00Z 晚于事件
    'payment_event:pe-b-pending:payment_pending', // 2026-12-18T01:00Z
  ]);
  assert.equal(resB.body.needs_me_count, 2);
  assert.equal(resB.body.retrying_count, 0);
  assert.equal(resB.body.items[0].amount, 6.6);
  assert.equal(resB.body.items[0].title, 'B的账单');
  assert.equal(resB.body.items[1].amount, 66);
  assert.equal(resB.body.items[1].title, '小美的商户');
  assert.ok(!(resB.body.items as any[]).some((i) => String(i.source_id).startsWith('pe-pending') || i.source_id === 'tx-x2' || i.source_id === 'pe-needs-amount'));

  // ================= C 视图：空 =================
  const resC = await call(app, 'GET', '/api/reconcile/today', c);
  assert.equal(resC.status, 200, JSON.stringify(resC.body));
  // v1.9：空账本成员同样带出零值财务摘要（month_spent 等均为 0，receivables 全 0；不含任何他人数据）
  assert.deepEqual(resC.body, {
    date: shanghaiToday(new Date()).ymd,
    capabilities: { ledger_merge: true },
    items: [],
    needs_me_count: 0,
    retrying_count: 0,
    month: shanghaiToday(new Date()).ymd.slice(0, 7),
    month_spent: 0,
    month_income: 0,
    month_refund: 0,
    month_cash_expense: 0,
    month_reimbursed_offset: 0,
    month_written_off_added: 0,
    receivables: 0,
    receivables_cents: 0,
    receivables_count: 0,
    finance_basis: 'net_consumption',
  });

  // ================= 只读：两次调用响应一致、数据库无任何写入痕迹 =================
  assert.equal(JSON.stringify(db.prepare(txSnapshotSql).all()), txSnapBefore, 'reconcile 不得修改 transactions');
  assert.equal(JSON.stringify(db.prepare(peSnapshotSql).all()), peSnapBefore, 'reconcile 不得修改 payment_events');
  const resA2 = await call(app, 'GET', '/api/reconcile/today', admin);
  assert.deepEqual(resA2.body, bodyA, 'reconcile/today 应为纯只读、幂等返回');
  // pending 事件调用后仍为 pending（未被自动入账）
  assert.equal((db.prepare(`SELECT status FROM payment_events WHERE id = 'pe-pending'`).get() as any).status, 'pending');
  // 待确认交易调用后仍为 pending（未被自动确认）
  assert.equal((db.prepare(`SELECT confirm_status FROM transactions WHERE id = 'tx-plain-pending'`).get() as any).confirm_status, 'pending');

  // 身份必须来自 Key：C 带上 admin 的 X-Member-Id 伪造头仍只能看到自己的空视图
  const forged = await app.inject({ method: 'GET', url: '/api/reconcile/today', headers: { 'x-api-key': c.key, 'x-member-id': admin.id } });
  assert.equal(forged.statusCode, 200);
  assert.deepEqual(forged.json(), resC.body);
});

// ---------------------------------------------------------------------------
// 6) 共享 / 分人展示：trips / trip-participants / trip-memories
// ---------------------------------------------------------------------------

test('trips：self 行程对家人与管理员均不可见；family 行程共享可读、仅 owner/admin 可改；rev 冲突与同行人同步', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const putTrip = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/trips', who, body);
  const getTrip = (who: Member, id: string) => call(app, 'GET', `/api/trips/${encodeURIComponent(id)}`, who);
  const tripIds = (r: Res) => (r.body.rows as any[]).map((x) => x.id);

  // 1) B 创建私人行程
  const selfCreate = await putTrip(b, {
    id: 'trip-b-self', city_name: '大理', start_date: '2026-12-24', end_date: '2026-12-26', visibility: 'self', owner_id: admin.id, rev: 99,
  });
  assert.equal(selfCreate.status, 201, JSON.stringify(selfCreate.body));
  assert.equal(selfCreate.body.resource, 'trips');
  assert.equal(selfCreate.body.action, 'inserted');
  assert.equal(selfCreate.body.row.id, 'trip-b-self');
  assert.equal(selfCreate.body.row.owner_id, b.id, '新建时 owner_id 强制为当前成员');
  assert.equal(selfCreate.body.row.visibility, 'self');
  assert.equal(selfCreate.body.row.rev, 1, '新建时 rev 强制为 1');
  assert.equal(selfCreate.body.row.companion_ids_json, '[]');

  // 2) B 创建家庭行程，同行人 C（JSON 数组形式）
  const famCreate = await putTrip(b, {
    id: 'trip-b-family', city_name: '成都', start_date: '2026-12-28', end_date: '2026-12-30', companion_ids_json: [c.id],
  });
  assert.equal(famCreate.status, 201, JSON.stringify(famCreate.body));
  assert.equal(famCreate.body.row.owner_id, b.id);
  assert.equal(famCreate.body.row.visibility, 'family', '缺省 visibility 为 family');
  assert.equal(famCreate.body.row.rev, 1);
  assert.equal(famCreate.body.row.companion_ids_json, JSON.stringify([c.id]));
  const pC = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-b-family', c.id) as any;
  assert.ok(pC, '创建行程应同步生成同行人行');
  assert.equal(pC.status, 'confirmed');
  assert.equal(pC.hidden, 0);
  assert.equal(pC.updated_by, b.id);
  assert.equal(pC.deleted_at, null);

  // 3) 管理员创建家庭行程，同行人 B、C（JSON 字符串形式）
  const adminCreate = await putTrip(admin, {
    id: 'trip-a-family', city_name: '西安', start_date: '2027-01-02', companion_ids_json: JSON.stringify([b.id, c.id]),
  });
  assert.equal(adminCreate.status, 201, JSON.stringify(adminCreate.body));
  assert.equal(adminCreate.body.row.owner_id, admin.id);
  assert.equal(adminCreate.body.row.companion_ids_json, JSON.stringify([b.id, c.id]));
  const rowsA = db.prepare(`SELECT member_id, deleted_at, updated_by FROM trip_participants WHERE trip_id = ?`).all('trip-a-family') as any[];
  assert.deepEqual(rowsA.map((x) => x.member_id).sort(), [b.id, c.id].sort());
  assert.ok(rowsA.every((x) => x.updated_by === admin.id && x.deleted_at === null));

  // 4) 列表可见性：self 只对 owner 可见；family 全员可见（含 admin）
  const adminList = await call(app, 'GET', '/api/trips', admin);
  assert.equal(adminList.status, 200, JSON.stringify(adminList.body));
  assert.ok(tripIds(adminList).includes('trip-b-family'));
  assert.ok(tripIds(adminList).includes('trip-a-family'));
  assert.ok(!tripIds(adminList).includes('trip-b-self'), '管理员不应看到他人的 self 行程');
  const cList = await call(app, 'GET', '/api/trips', c);
  assert.equal(cList.status, 200);
  assert.ok(!tripIds(cList).includes('trip-b-self'), '家人不应看到 B 的 self 行程');
  assert.ok(tripIds(cList).includes('trip-b-family'));
  assert.ok(tripIds(cList).includes('trip-a-family'));
  const bList = await call(app, 'GET', '/api/trips', b);
  assert.equal(bList.status, 200);
  assert.deepEqual(tripIds(bList).sort(), ['trip-a-family', 'trip-b-family', 'trip-b-self']);

  // 5) keyset 协议与 includeDeleted 同样受可见性过滤
  const adminKeyset = await call(app, 'GET', '/api/trips?after_seq=0', admin);
  assert.equal(adminKeyset.status, 200, JSON.stringify(adminKeyset.body));
  assert.ok(!tripIds(adminKeyset).includes('trip-b-self'), 'keyset 列表不应泄露 self 行程');
  assert.ok(tripIds(adminKeyset).includes('trip-b-family'));
  const bKeyset = await call(app, 'GET', '/api/trips?after_seq=0', b);
  assert.equal(bKeyset.status, 200);
  assert.ok(tripIds(bKeyset).includes('trip-b-self'));
  const adminAll = await call(app, 'GET', '/api/trips?includeDeleted=1', admin);
  assert.ok(!tripIds(adminAll).includes('trip-b-self'));
  const bAll = await call(app, 'GET', '/api/trips?includeDeleted=1', b);
  assert.ok(tripIds(bAll).includes('trip-b-self'));
  const cAll = await call(app, 'GET', '/api/trips?includeDeleted=1', c);
  assert.ok(!tripIds(cAll).includes('trip-b-self'));

  // 6) 单条读取
  const bSelfGet = await getTrip(b, 'trip-b-self');
  assert.equal(bSelfGet.status, 200, JSON.stringify(bSelfGet.body));
  assert.equal(bSelfGet.body.row.id, 'trip-b-self');
  for (const who of [admin, c]) {
    const g = await getTrip(who, 'trip-b-self');
    assert.equal(g.status, 404, `${who.name} 读他人 self 行程应 404`);
    assert.equal(g.body.error, 'not_found');
  }
  assert.equal((await getTrip(c, 'trip-b-family')).status, 200);
  assert.equal((await getTrip(admin, 'trip-a-family')).status, 200);
  assert.equal((await getTrip(b, 'trip-a-family')).status, 200);

  // 7) 越权写 self 行程：家人与管理员都按 404 隐藏（不泄露存在性）
  for (const who of [admin, c]) {
    const u = await putTrip(who, { id: 'trip-b-self', city_name: '篡改', rev: 1 });
    assert.equal(u.status, 404, `${who.name} 不应能改他人私人行程: ${JSON.stringify(u.body)}`);
    assert.equal(u.body.error, 'not_found');
    const d = await call(app, 'DELETE', '/api/trips/trip-b-self', who);
    assert.equal(d.status, 404, `${who.name} 不应能删他人私人行程`);
    assert.equal(d.body.error, 'not_found');
  }
  let selfRow = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-self'`).get() as any;
  assert.equal(selfRow.city_name, '大理');
  assert.equal(selfRow.rev, 1);
  assert.equal(selfRow.deleted_at, null);
  assert.equal(selfRow.owner_id, b.id);

  // 8) B 自己修改私人行程 → rev+1；payload 的 owner_id 不生效，visibility 保持 self
  const selfUpdate = await putTrip(b, { id: 'trip-b-self', city_name: '大理古城', rev: 1, owner_id: admin.id });
  assert.equal(selfUpdate.status, 200, JSON.stringify(selfUpdate.body));
  assert.equal(selfUpdate.body.row.rev, 2);
  assert.equal(selfUpdate.body.row.city_name, '大理古城');
  assert.equal(selfUpdate.body.row.owner_id, b.id, 'owner_id 不应被 payload 覆盖');
  assert.equal(selfUpdate.body.row.visibility, 'self');
  assert.equal((await getTrip(admin, 'trip-b-self')).status, 404, '仍应为他人不可见');

  // 9) 非 owner 的普通成员改/删他人家庭行程 → 403 forbidden，数据不变
  const cPut = await putTrip(c, { id: 'trip-b-family', city_name: '篡改', rev: 1 });
  assert.equal(cPut.status, 403, JSON.stringify(cPut.body));
  assert.equal(cPut.body.error, 'forbidden');
  const cDel = await call(app, 'DELETE', '/api/trips/trip-b-family', c);
  assert.equal(cDel.status, 403, JSON.stringify(cDel.body));
  assert.equal(cDel.body.error, 'forbidden');
  let fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  assert.equal(fam.city_name, '成都');
  assert.equal(fam.rev, 1);
  assert.equal(fam.deleted_at, null);

  // 10) 管理员可编辑他人的家庭行程：owner 保持 B、rev+1
  const adminPut = await putTrip(admin, { id: 'trip-b-family', city_name: '成都+重庆', rev: 1, owner_id: admin.id });
  assert.equal(adminPut.status, 200, JSON.stringify(adminPut.body));
  assert.equal(adminPut.body.row.rev, 2);
  assert.equal(adminPut.body.row.city_name, '成都+重庆');
  assert.equal(adminPut.body.row.owner_id, b.id);
  fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  assert.equal(fam.owner_id, b.id);
  assert.equal(fam.rev, 2);

  // 11) rev 冲突 → 409 rev_conflict，携带最新 row；数据库不被覆盖
  const stale = await putTrip(admin, { id: 'trip-b-family', city_name: '旧版本覆盖', rev: 1 });
  assert.equal(stale.status, 409, JSON.stringify(stale.body));
  assert.equal(stale.body.error, 'rev_conflict');
  assert.equal(stale.body.row.id, 'trip-b-family');
  assert.equal(stale.body.row.rev, 2);
  assert.equal(stale.body.row.city_name, '成都+重庆');
  assert.equal(stale.body.row.owner_id, b.id);
  fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  assert.equal(fam.city_name, '成都+重庆');
  assert.equal(fam.rev, 2);
  // 普通成员 B 用旧 rev 改自己的行程同样 409
  const staleB = await putTrip(b, { id: 'trip-b-family', notes: '旧版本', rev: 1 });
  assert.equal(staleB.status, 409);
  assert.equal(staleB.body.error, 'rev_conflict');
  assert.equal(staleB.body.row.rev, 2);

  // 12) 已存在且 rev 非空的行：编辑必须带匹配的 rev；缺失 / 空串 / null rev → 409 rev_conflict（携带最新 row），数据不被覆盖
  fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  for (const [label, body] of [
    ['缺 rev', { id: 'trip-b-family', notes: '缺 rev 的编辑' }],
    ['空串 rev', { id: 'trip-b-family', notes: '空串 rev 的编辑', rev: '' }],
    ['null rev', { id: 'trip-b-family', notes: 'null rev 的编辑', rev: null }],
  ] as Array<[string, Record<string, unknown>]>) {
    const r = await putTrip(b, body);
    assert.equal(r.status, 409, `${label} 应 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'rev_conflict', label);
    assert.equal(r.body.row.id, 'trip-b-family', label);
    assert.equal(r.body.row.rev, 2, label);
    assert.equal(r.body.row.city_name, '成都+重庆', label);
    assert.equal(r.body.row.owner_id, b.id, label);
  }
  fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  assert.equal(fam.rev, 2, '缺 rev 的编辑不得改动行');
  assert.equal(fam.city_name, '成都+重庆');
  assert.equal(fam.notes, null, '缺 rev 的编辑不得写入 notes');

  // 带正确 rev 的部分编辑：rev+1，未提交字段保留
  const partial = await putTrip(b, { id: 'trip-b-family', notes: '带外套', rev: 2 });
  assert.equal(partial.status, 200, JSON.stringify(partial.body));
  assert.equal(partial.body.row.rev, 3);
  assert.equal(partial.body.row.notes, '带外套');
  assert.equal(partial.body.row.city_name, '成都+重庆');
  assert.equal(partial.body.row.owner_id, b.id);
  assert.equal(partial.body.row.companion_ids_json, JSON.stringify([c.id]));
  assert.equal(partial.body.row.start_date, '2026-12-28');

  // 13) companion_ids_json 校验：不存在成员 / 非法 JSON / 非数组 / 非字符串元素 → 400，不改变数据
  for (const bad of [[admin.id, 'm-ghost'], 'not-json', '{}', [123], ['  ']]) {
    const r = await putTrip(b, { id: 'trip-b-family', rev: 3, companion_ids_json: bad });
    assert.equal(r.status, 400, `companion_ids_json=${JSON.stringify(bad)} 应被拒绝: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid');
  }
  fam = db.prepare(`SELECT * FROM trips WHERE id = 'trip-b-family'`).get() as any;
  assert.equal(fam.rev, 3);
  assert.equal(fam.companion_ids_json, JSON.stringify([c.id]));

  // 14) 同行人同步：先标记 C 的状态，再移除 C → 软删；保留 B 的活跃行；再重新加入 C 与新增 admin → C 复活且保留 status/hidden
  db.prepare(`UPDATE trip_participants SET status = 'declined', hidden = 1 WHERE trip_id = ? AND member_id = ?`).run('trip-a-family', c.id);
  const shrink = await putTrip(admin, { id: 'trip-a-family', rev: 1, companion_ids_json: JSON.stringify([b.id]) });
  assert.equal(shrink.status, 200, JSON.stringify(shrink.body));
  assert.equal(shrink.body.row.rev, 2);
  assert.equal(shrink.body.row.companion_ids_json, JSON.stringify([b.id]));
  let pc = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-a-family', c.id) as any;
  let pb = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-a-family', b.id) as any;
  assert.ok(pc.deleted_at !== null, '被移除的同行人应软删');
  assert.equal(pb.deleted_at, null, '仍在同行列表的成员保持活跃');

  const regrow = await putTrip(admin, { id: 'trip-a-family', rev: 2, companion_ids_json: JSON.stringify([b.id, c.id, admin.id]) });
  assert.equal(regrow.status, 200, JSON.stringify(regrow.body));
  assert.equal(regrow.body.row.rev, 3);
  assert.equal(regrow.body.row.companion_ids_json, JSON.stringify([b.id, c.id, admin.id]));
  pc = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-a-family', c.id) as any;
  pb = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-a-family', b.id) as any;
  const pa = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = ? AND member_id = ?`).get('trip-a-family', admin.id) as any;
  assert.equal(pc.deleted_at, null, '重新加入应复活原行');
  assert.equal(pc.status, 'declined', '复活不应重置 status');
  assert.equal(pc.hidden, 1, '复活不应重置 hidden');
  assert.equal(pc.updated_by, admin.id);
  assert.equal(pb.status, 'confirmed', '活跃行保留原 status');
  assert.equal(pb.hidden, 0);
  assert.ok(pa, '新增同行人应生成确认行');
  assert.equal(pa.status, 'confirmed');
  assert.equal(pa.hidden, 0);
  assert.equal(pa.updated_by, admin.id);
  assert.equal(pa.deleted_at, null);

  // 15) 历史无主行程（owner_id 为空）：全员可见、任意成员可改，且不会被编辑者“认领”
  const legacyCreate = await putTrip(c, { id: 'trip-legacy', city_name: '老城', start_date: '2026-11-01' });
  assert.equal(legacyCreate.status, 201, JSON.stringify(legacyCreate.body));
  db.prepare(`UPDATE trips SET owner_id = NULL WHERE id = 'trip-legacy'`).run();
  for (const who of [b, admin, c]) {
    const g = await getTrip(who, 'trip-legacy');
    assert.equal(g.status, 200, `${who.name} 应能读历史无主行程`);
    assert.equal(g.body.row.owner_id, null);
  }
  const legacyKeyset = await call(app, 'GET', '/api/trips?after_seq=0', c);
  assert.ok(tripIds(legacyKeyset).includes('trip-legacy'));
  const legacyEdit = await putTrip(b, { id: 'trip-legacy', city_name: '老城·东门', rev: 1, owner_id: b.id });
  assert.equal(legacyEdit.status, 200, JSON.stringify(legacyEdit.body));
  assert.equal(legacyEdit.body.row.rev, 2);
  assert.equal(legacyEdit.body.row.owner_id, null, '历史无主行程不应被编辑者认领');
  assert.equal(legacyEdit.body.row.city_name, '老城·东门');
});

test('trip-participants / trip-memories：可见性跟随父行程；权限按 owner/admin 与记录作者控制；updated_by/owner_id 强制', async () => {
  const ctx = await setup();
  const { app, db, admin, b, c } = ctx;
  const putTrip = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/trips', who, body);
  const putP = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/trip-participants', who, body);
  const putM = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/trip-memories', who, body);
  const pid = (tripId: string, memberId: string) => encodeURIComponent(`${tripId}|${memberId}`);
  const rowIds = (r: Res) => (r.body.rows as any[]).map((x: any) => x.id);

  // 准备：B 的私人行程、B 的家庭行程（同行 C）、管理员的家庭行程（同行 B）
  const t1 = await putTrip(b, { id: 'trip-b-self', city_name: '大理', start_date: '2026-12-24', visibility: 'self' });
  assert.equal(t1.status, 201, JSON.stringify(t1.body));
  const t2 = await putTrip(b, { id: 'trip-b-family', city_name: '成都', start_date: '2026-12-28', companion_ids_json: [c.id] });
  assert.equal(t2.status, 201, JSON.stringify(t2.body));
  const t3 = await putTrip(admin, { id: 'trip-a-family', city_name: '西安', start_date: '2027-01-02', companion_ids_json: [b.id] });
  assert.equal(t3.status, 201, JSON.stringify(t3.body));

  // ================== trip-participants ==================
  // B 在私人行程里维护自己的同行信息（updated_by 试图伪造为 admin → 被强制为 B）
  const selfP = await putP(b, { trip_id: 'trip-b-self', member_id: b.id, updated_by: admin.id });
  assert.equal(selfP.status, 201, JSON.stringify(selfP.body));
  assert.equal(selfP.body.resource, 'trip-participants');
  assert.equal(selfP.body.action, 'inserted');
  assert.equal(selfP.body.row.trip_id, 'trip-b-self');
  assert.equal(selfP.body.row.member_id, b.id);
  assert.equal(selfP.body.row.status, 'confirmed');
  assert.equal(selfP.body.row.hidden, 0);
  assert.equal(selfP.body.row.updated_by, b.id, 'updated_by 必须强制为当前操作人');

  // 列表可见性：私人行程的同行行对 admin / C 隐藏，包括 keyset 与 includeDeleted
  for (const who of [admin, c]) {
    const l = await call(app, 'GET', '/api/trip-participants', who);
    assert.equal(l.status, 200, JSON.stringify(l.body));
    const rows = l.body.rows as any[];
    assert.ok(!rows.some((x) => x.trip_id === 'trip-b-self'), `${who.name} 不应看到 trip-b-self 的同行行`);
    assert.ok(rows.some((x) => x.trip_id === 'trip-b-family'));
    const k = await call(app, 'GET', '/api/trip-participants?after_seq=0', who);
    assert.equal(k.status, 200);
    assert.ok(!(k.body.rows as any[]).some((x) => x.trip_id === 'trip-b-self'), `${who.name} keyset 列表不应泄露私人行程同行行`);
    const alld = await call(app, 'GET', '/api/trip-participants?includeDeleted=1', who);
    assert.ok(!(alld.body.rows as any[]).some((x) => x.trip_id === 'trip-b-self'));
  }
  const bPL = await call(app, 'GET', '/api/trip-participants', b);
  assert.equal(bPL.status, 200);
  assert.ok((bPL.body.rows as any[]).some((x) => x.trip_id === 'trip-b-self' && x.member_id === b.id));
  const bPK = await call(app, 'GET', '/api/trip-participants?after_seq=0', b);
  assert.ok((bPK.body.rows as any[]).some((x) => x.trip_id === 'trip-b-self' && x.member_id === b.id));

  // 单条读取（复合主键 trip_id|member_id）
  const selfPid = pid('trip-b-self', b.id);
  for (const who of [admin, c]) {
    const g = await call(app, 'GET', `/api/trip-participants/${selfPid}`, who);
    assert.equal(g.status, 404, `${who.name} 读私人行程同行行应 404`);
    assert.equal(g.body.error, 'not_found');
  }
  const bPG = await call(app, 'GET', `/api/trip-participants/${selfPid}`, b);
  assert.equal(bPG.status, 200, JSON.stringify(bPG.body));
  assert.equal(bPG.body.row.trip_id, 'trip-b-self');
  assert.equal(bPG.body.row.member_id, b.id);
  const famPid = pid('trip-b-family', c.id);
  assert.equal((await call(app, 'GET', `/api/trip-participants/${famPid}`, admin)).status, 200);
  assert.equal((await call(app, 'GET', `/api/trip-participants/${famPid}`, c)).status, 200);

  // 越权写私人行程的同行行：admin 与 C 都被拒，且不产生数据变化
  const adminP = await putP(admin, { trip_id: 'trip-b-self', member_id: b.id, status: 'declined', hidden: 1 });
  assert.equal(adminP.status, 403, JSON.stringify(adminP.body));
  assert.equal(adminP.body.error, 'forbidden');
  const cP = await putP(c, { trip_id: 'trip-b-self', member_id: c.id });
  assert.equal(cP.status, 403, JSON.stringify(cP.body));
  assert.equal(cP.body.error, 'forbidden');
  assert.equal(db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-self' AND member_id = ?`).get(c.id), undefined, '越权新增不应落库');
  let selfRow = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-self' AND member_id = ?`).get(b.id) as any;
  assert.equal(selfRow.status, 'confirmed');
  assert.equal(selfRow.hidden, 0);
  assert.equal(selfRow.updated_by, b.id);
  for (const who of [admin, c]) {
    const d = await call(app, 'DELETE', `/api/trip-participants/${selfPid}`, who);
    assert.equal(d.status, 404, `${who.name} 删私人行程同行行应 404`);
    assert.equal(d.body.error, 'not_found');
  }
  selfRow = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-self' AND member_id = ?`).get(b.id) as any;
  assert.equal(selfRow.deleted_at, null);

  // 家庭行程：普通成员只能维护自己（updated_by 伪造无效）
  const cSelf = await putP(c, { trip_id: 'trip-b-family', member_id: c.id, hidden: 1, updated_by: 'm-hacker' });
  assert.equal(cSelf.status, 200, JSON.stringify(cSelf.body));
  assert.equal(cSelf.body.action, 'updated');
  assert.equal(cSelf.body.row.hidden, 1);
  assert.equal(cSelf.body.row.status, 'confirmed');
  assert.equal(cSelf.body.row.updated_by, c.id, 'updated_by 必须强制为当前操作人');
  // C 不能维护其他成员（无论其为行程 owner B 还是全局 admin）
  for (const target of [b.id, admin.id]) {
    const r = await putP(c, { trip_id: 'trip-b-family', member_id: target });
    assert.equal(r.status, 403, `普通成员 C 不应能维护成员 ${target} 的同行信息: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'forbidden');
    assert.equal(db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-family' AND member_id = ?`).get(target), undefined);
  }
  // 行程 owner（B）可 upsert 其他成员；updated_by 仍强制为 B
  const bForAdmin = await putP(b, { trip_id: 'trip-b-family', member_id: admin.id, status: 'declined', updated_by: c.id });
  assert.equal(bForAdmin.status, 201, JSON.stringify(bForAdmin.body));
  assert.equal(bForAdmin.body.action, 'inserted');
  assert.equal(bForAdmin.body.row.status, 'declined');
  assert.equal(bForAdmin.body.row.updated_by, b.id);
  const bForAdmin2 = await putP(b, { trip_id: 'trip-b-family', member_id: admin.id, status: 'confirmed' });
  assert.equal(bForAdmin2.status, 200, JSON.stringify(bForAdmin2.body));
  assert.equal(bForAdmin2.body.row.status, 'confirmed');
  assert.equal(bForAdmin2.body.row.updated_by, b.id);
  // 全局 admin 是任意可见行程的 manager：可维护 B 家庭行程中的其他成员
  const adminForB = await putP(admin, { trip_id: 'trip-b-family', member_id: b.id });
  assert.equal(adminForB.status, 201, JSON.stringify(adminForB.body));
  assert.equal(adminForB.body.row.updated_by, admin.id);
  assert.equal(adminForB.body.row.status, 'confirmed');
  // 普通成员 B 在管理员创建的家庭行程（同行）中可维护自己
  const bOnA = await putP(b, { trip_id: 'trip-a-family', member_id: b.id, hidden: 1 });
  assert.equal(bOnA.status, 200, JSON.stringify(bOnA.body));
  assert.equal(bOnA.body.row.hidden, 1);
  assert.equal(bOnA.body.row.updated_by, b.id);

  // 退出 / 删除：本人可软删自己的同行行；普通成员不能删他人行；owner/admin 可删任意行
  const cQuit = await call(app, 'DELETE', `/api/trip-participants/${famPid}`, c);
  assert.equal(cQuit.status, 200, JSON.stringify(cQuit.body));
  assert.equal(cQuit.body.deleted, true);
  let pcRow = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-family' AND member_id = ?`).get(c.id) as any;
  assert.ok(pcRow.deleted_at !== null);
  const cKick = await call(app, 'DELETE', `/api/trip-participants/${pid('trip-b-family', admin.id)}`, c);
  assert.equal(cKick.status, 403, JSON.stringify(cKick.body));
  assert.equal(cKick.body.error, 'forbidden');
  let adminRow = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-family' AND member_id = ?`).get(admin.id) as any;
  assert.equal(adminRow.deleted_at, null, '被拒的删除不得改动他人行');
  const bKick = await call(app, 'DELETE', `/api/trip-participants/${pid('trip-b-family', admin.id)}`, b);
  assert.equal(bKick.status, 200, JSON.stringify(bKick.body));
  adminRow = db.prepare(`SELECT * FROM trip_participants WHERE trip_id = 'trip-b-family' AND member_id = ?`).get(admin.id) as any;
  assert.ok(adminRow.deleted_at !== null);
  // admin 也可删任意可见行程中的他人行
  const adminKickB = await call(app, 'DELETE', `/api/trip-participants/${pid('trip-b-family', b.id)}`, admin);
  assert.equal(adminKickB.status, 200, JSON.stringify(adminKickB.body));
  assert.ok((db.prepare(`SELECT deleted_at FROM trip_participants WHERE trip_id = 'trip-b-family' AND member_id = ?`).get(b.id) as any).deleted_at !== null);
  // 指向不存在行程的写入 → 404（upsert 中父行程不存在）
  const ghost = await putP(admin, { trip_id: 'trip-ghost', member_id: admin.id });
  assert.equal(ghost.status, 404, JSON.stringify(ghost.body));

  // ================== trip-memories ==================
  // 私人行程的回忆：管理员与家人都读不到、改不了、删不了
  const memSelf = await putM(b, { id: 'mem-self-b', trip_id: 'trip-b-self', content: '私人回忆', owner_id: admin.id });
  assert.equal(memSelf.status, 201, JSON.stringify(memSelf.body));
  assert.equal(memSelf.body.resource, 'trip-memories');
  assert.equal(memSelf.body.row.owner_id, b.id, '新建回忆时 owner_id 强制为当前成员');
  assert.equal(memSelf.body.row.content, '私人回忆');
  assert.equal(memSelf.body.row.trip_id, 'trip-b-self');

  for (const who of [admin, c]) {
    const l = await call(app, 'GET', '/api/trip-memories', who);
    assert.equal(l.status, 200, JSON.stringify(l.body));
    assert.ok(!rowIds(l).includes('mem-self-b'), `${who.name} 列表不应含私人行程回忆`);
    const k = await call(app, 'GET', '/api/trip-memories?after_seq=0', who);
    assert.equal(k.status, 200);
    assert.ok(!rowIds(k).includes('mem-self-b'), `${who.name} keyset 列表不应含私人行程回忆`);
    const alld = await call(app, 'GET', '/api/trip-memories?includeDeleted=1', who);
    assert.ok(!rowIds(alld).includes('mem-self-b'), `${who.name} includeDeleted 列表不应含私人行程回忆`);

    const g = await call(app, 'GET', '/api/trip-memories/mem-self-b', who);
    assert.equal(g.status, 404, `${who.name} 读私人回忆应 404: ${JSON.stringify(g.body)}`);
    assert.equal(g.body.error, 'not_found');
    const u = await putM(who, { id: 'mem-self-b', content: '篡改' });
    assert.equal(u.status, 404, `${who.name} 改私人回忆应 404: ${JSON.stringify(u.body)}`);
    assert.equal(u.body.error, 'not_found');
    const d = await call(app, 'DELETE', '/api/trip-memories/mem-self-b', who);
    assert.equal(d.status, 404, `${who.name} 删私人回忆应 404: ${JSON.stringify(d.body)}`);
    assert.equal(d.body.error, 'not_found');
  }
  const bML = await call(app, 'GET', '/api/trip-memories', b);
  assert.ok(rowIds(bML).includes('mem-self-b'));
  const bMK = await call(app, 'GET', '/api/trip-memories?after_seq=0', b);
  assert.ok(rowIds(bMK).includes('mem-self-b'));
  const bMG = await call(app, 'GET', '/api/trip-memories/mem-self-b', b);
  assert.equal(bMG.status, 200, JSON.stringify(bMG.body));
  assert.equal(bMG.body.row.id, 'mem-self-b');
  let memRow = db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-self-b'`).get() as any;
  assert.equal(memRow.content, '私人回忆');
  assert.equal(memRow.deleted_at, null);
  assert.equal(memRow.owner_id, b.id);

  // 不能向不可见行程新增回忆
  const cAdd = await putM(c, { id: 'mem-c-on-self', trip_id: 'trip-b-self', content: '越权写入' });
  assert.equal(cAdd.status, 403, JSON.stringify(cAdd.body));
  assert.equal(cAdd.body.error, 'forbidden');
  assert.equal(db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-c-on-self'`).get(), undefined, '越权新增回忆不应落库');
  const adminAdd = await putM(admin, { id: 'mem-admin-on-self', trip_id: 'trip-b-self', content: '管理员越权写入' });
  assert.equal(adminAdd.status, 403, JSON.stringify(adminAdd.body));
  assert.equal(db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-admin-on-self'`).get(), undefined);

  // 不能把他人私人回忆“搬”到可见行程（按原父行程判定不可见 → 404），也不能被管理员搬走
  for (const who of [c, admin]) {
    const mv = await putM(who, { id: 'mem-self-b', trip_id: 'trip-b-family', content: '搬家' });
    assert.equal(mv.status, 404, `${who.name} 搬私人回忆应 404: ${JSON.stringify(mv.body)}`);
    assert.equal(mv.body.error, 'not_found');
  }
  memRow = db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-self-b'`).get() as any;
  assert.equal(memRow.trip_id, 'trip-b-self');
  assert.equal(memRow.content, '私人回忆');
  assert.equal(memRow.owner_id, b.id);

  // 家庭行程的回忆：可见成员可添加；修改/删除仅记录作者或 admin
  const memFam = await putM(c, { id: 'mem-fam-c', trip_id: 'trip-b-family', content: 'C 的回忆', image_url: 'https://example.invalid/a.jpg', owner_id: b.id });
  assert.equal(memFam.status, 201, JSON.stringify(memFam.body));
  assert.equal(memFam.body.action, 'inserted');
  assert.equal(memFam.body.row.owner_id, c.id, '新建回忆时 owner_id 强制为当前成员');
  assert.equal(memFam.body.row.content, 'C 的回忆');
  assert.equal(memFam.body.row.image_url, 'https://example.invalid/a.jpg');
  // 行程 owner B 不是该回忆作者也不是 admin → 403
  const bEditC = await putM(b, { id: 'mem-fam-c', content: 'B 乱改' });
  assert.equal(bEditC.status, 403, JSON.stringify(bEditC.body));
  assert.equal(bEditC.body.error, 'forbidden');
  const bDelC = await call(app, 'DELETE', '/api/trip-memories/mem-fam-c', b);
  assert.equal(bDelC.status, 403, JSON.stringify(bDelC.body));
  assert.equal(bDelC.body.error, 'forbidden');
  let famMem = db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-fam-c'`).get() as any;
  assert.equal(famMem.content, 'C 的回忆');
  assert.equal(famMem.owner_id, c.id);
  assert.equal(famMem.deleted_at, null);
  // 另一成员（含 admin 以外的普通成员）也不能改
  const otherMember = await putM(admin, { id: 'mem-fam-c', content: '待管理员改' });
  // 管理员可修改，owner_id 不变；B 依然不能改
  assert.equal(otherMember.status, 200, JSON.stringify(otherMember.body));
  assert.equal(otherMember.body.row.content, '待管理员改');
  assert.equal(otherMember.body.row.owner_id, c.id, '修改不应改变回忆作者');
  assert.equal(otherMember.body.row.image_url, 'https://example.invalid/a.jpg');
  // 其他可读成员也能在列表看到
  assert.ok(rowIds(await call(app, 'GET', '/api/trip-memories', b)).includes('mem-fam-c'));
  // 管理员可删除他人回忆
  const adminDel = await call(app, 'DELETE', '/api/trip-memories/mem-fam-c', admin);
  assert.equal(adminDel.status, 200, JSON.stringify(adminDel.body));
  assert.equal(adminDel.body.deleted, true);
  famMem = db.prepare(`SELECT * FROM trip_memories WHERE id = 'mem-fam-c'`).get() as any;
  assert.ok(famMem.deleted_at !== null);

  // 作者本人可修改并删除自己的回忆
  const memFam2 = await putM(c, { id: 'mem-fam-c2', trip_id: 'trip-b-family', content: '待自删' });
  assert.equal(memFam2.status, 201, JSON.stringify(memFam2.body));
  const cEditOwn = await putM(c, { id: 'mem-fam-c2', content: '改一下' });
  assert.equal(cEditOwn.status, 200, JSON.stringify(cEditOwn.body));
  assert.equal(cEditOwn.body.row.content, '改一下');
  const cDelOwn = await call(app, 'DELETE', '/api/trip-memories/mem-fam-c2', c);
  assert.equal(cDelOwn.status, 200, JSON.stringify(cDelOwn.body));
  assert.ok((db.prepare(`SELECT deleted_at FROM trip_memories WHERE id = 'mem-fam-c2'`).get() as any).deleted_at !== null);

  // 家庭可见行程（不要求是同行人）即可添加回忆：C 在管理员创建的 trip-a-family 中
  const cOnA = await putM(c, { id: 'mem-fam-a', trip_id: 'trip-a-family', content: '在管理员的家庭行程里' });
  assert.equal(cOnA.status, 201, JSON.stringify(cOnA.body));
  assert.equal(cOnA.body.row.owner_id, c.id);
  // 该行程的 owner（admin）不是作者但可改；普通成员 B 既不是作者也不是 admin → 403
  const bEditOnA = await putM(b, { id: 'mem-fam-a', content: 'B 乱改' });
  assert.equal(bEditOnA.status, 403, JSON.stringify(bEditOnA.body));
  assert.equal(bEditOnA.body.error, 'forbidden');
  const adminEditOnA = await putM(admin, { id: 'mem-fam-a', content: '管理员可改' });
  assert.equal(adminEditOnA.status, 200, JSON.stringify(adminEditOnA.body));
  assert.equal(adminEditOnA.body.row.content, '管理员可改');
  assert.equal(adminEditOnA.body.row.owner_id, c.id);
  // 作者 C 可把自己的回忆关联到另一条可见行程
  const moved = await putM(c, { id: 'mem-fam-a', trip_id: 'trip-b-family', content: '搬到 B 的家庭行程' });
  assert.equal(moved.status, 200, JSON.stringify(moved.body));
  assert.equal(moved.body.row.trip_id, 'trip-b-family');
  // 作者 C 不能把回忆关联到不可见行程（自己的 trip-b-self 是 B 的 → 403）
  const moveBad = await putM(c, { id: 'mem-fam-a', trip_id: 'trip-b-self' });
  assert.equal(moveBad.status, 403, JSON.stringify(moveBad.body));
  assert.equal((db.prepare(`SELECT trip_id FROM trip_memories WHERE id = 'mem-fam-a'`).get() as any).trip_id, 'trip-b-family');
  // 指向不存在行程的新回忆 → 404
  const ghostMem = await putM(c, { id: 'mem-ghost', trip_id: 'trip-ghost', content: 'x' });
  assert.equal(ghostMem.status, 404, JSON.stringify(ghostMem.body));
});
