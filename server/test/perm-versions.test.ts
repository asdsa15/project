/**
 * LifeOS 1.7.0 权限版本号 MVP 回归测试（自包含：临时目录 + 空白 SQLite + 临时上传目录，不触碰真实库、不联网）
 * ---------------------------------------------------------------------------
 * 运行：cd server && npx tsx --test test/perm-versions.test.ts
 *
 * 语义（v1.7 §4.3，详见 docs/v17/perm-versions.md）：
 *  - resource_perm_versions(member_id, resource, version, updated_at)，无行视为 0；
 *  - 行程 visibility 变化（family ↔ self）、owner_id 变化、软删 / 恢复 → 当前全体成员（含操作者）各自 trips +1；
 *  - 仅改标题等无关编辑、同行 / 回忆写入、新建行程、写入失败（409 / 403 / 400 / 404 / 事务回滚）→ 不 bump；
 *  - GET /api/perm-versions 只返回当前 API Key 对应成员自己的版本；未认证 401；只读。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-permver-test-'));
const ADMIN_KEY = 'lof_permver_admin_key_0123456789abcdef';
const ADMIN_NAME = '权限版本测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { applyTripPermissionChange, bumpPermVersions, tripPermissionChanged } = await import('../src/lib/perm-versions.js');

// ---------------------------------------------------------------------------
// 2) 公共工具
// ---------------------------------------------------------------------------
type Method = 'GET' | 'POST' | 'PUT' | 'DELETE';
type Member = { id: string; name: string; role: string; key: string };
type Ctx = { app: any; db: any; dir: string; admin: Member; a: Member; b: Member; c: Member };
type Res = { status: number; body: any; headers: Record<string, unknown> };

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
  return { status: res.statusCode, body, headers: res.headers as Record<string, unknown> };
}

/** 每个用例：独立临时目录 + 空白 SQLite + 全新 buildApp + admin / 甲 / 乙 / 丙 四名成员 */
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
  const c = await mk('丙');
  return { app, db, dir, admin, a, b, c };
}

const getVersions = (ctx: Ctx, who: Member | null, query = '') => call(ctx.app, 'GET', `/api/perm-versions${query}`, who);
const putTrip = (ctx: Ctx, who: Member, body: Record<string, unknown>) => call(ctx.app, 'PUT', '/api/trips', who, body);
const deleteTrip = (ctx: Ctx, who: Member, id: string) => call(ctx.app, 'DELETE', `/api/trips/${encodeURIComponent(id)}`, who);
const restoreTrip = (ctx: Ctx, who: Member, id: string) => call(ctx.app, 'POST', `/api/trips/${encodeURIComponent(id)}/restore`, who, {});

/** 读取某个成员当前 trips 版本号（同时校验契约形状）。 */
async function tripsVersion(ctx: Ctx, who: Member): Promise<number> {
  const r = await getVersions(ctx, who);
  assert.equal(r.status, 200, `GET /api/perm-versions 失败: ${JSON.stringify(r.body)}`);
  assert.equal(typeof r.body.versions?.trips, 'number');
  assert.ok('trips' in (r.body.updated_at ?? {}), '响应应包含 updated_at.trips');
  return r.body.versions.trips;
}

/** 断言当前全体成员（含操作者）的 trips 版本都等于 expected；返回各自版本便于进一步断言。 */
async function expectAllVersions(ctx: Ctx, expected: number, label: string): Promise<Record<string, number>> {
  const out: Record<string, number> = {};
  for (const [name, who] of Object.entries({ admin: ctx.admin, a: ctx.a, b: ctx.b, c: ctx.c })) {
    out[name] = await tripsVersion(ctx, who);
    assert.equal(out[name], expected, `${label} 后 ${name} 的 trips 版本应为 ${expected}`);
  }
  return out;
}

const ISO_UTC = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/;

// ---------------------------------------------------------------------------
// 3) 用例
// ---------------------------------------------------------------------------
test('初始版本为 0 且 updated_at 为 null；未认证 401；只读不可写', async () => {
  const ctx = await setup();

  const noAuth = await getVersions(ctx, null);
  assert.equal(noAuth.status, 401, '未认证访问 /api/perm-versions 应返回 401');
  const badKey = await call(ctx.app, 'GET', '/api/perm-versions', { id: 'x', name: 'x', role: 'member', key: 'lof_invalid_key_xxx' });
  assert.equal(badKey.status, 401, '无效 API Key 应返回 401');

  for (const who of [ctx.admin, ctx.a, ctx.b, ctx.c]) {
    const r = await getVersions(ctx, who);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body, { versions: { trips: 0 }, updated_at: { trips: null } });
  }

  // 只读：写方法不应被该路由接受（Fastify 对未注册方法返回 404）
  for (const method of ['POST', 'PUT', 'DELETE'] as const) {
    const r = await call(ctx.app, method, '/api/perm-versions', ctx.a, method === 'DELETE' ? undefined : { trips: 99 });
    assert.ok([404, 405].includes(r.status), `${method} /api/perm-versions 应为只读（404/405），实际 ${r.status}`);
  }
  // 写尝试之后版本仍为 0
  await expectAllVersions(ctx, 0, '只读写入尝试');
});

test('visibility family→self 与 self→family：全员（含操作者）+1；仅改标题不 bump；新建不 bump', async () => {
  const ctx = await setup();

  // 新建：family 缺省。返回 201，版本保持 0
  const created = await putTrip(ctx, ctx.a, { id: 'trip-a-family', city_name: '杭州', start_date: '2026-10-01' });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  assert.equal(created.body.row.visibility, 'family');
  assert.equal(created.body.row.rev, 1);
  await expectAllVersions(ctx, 0, '新建 family 行程');

  // 无关编辑（改标题，带正确 rev）：rev 递增但权限版本不变
  const rename = await putTrip(ctx, ctx.a, { id: 'trip-a-family', city_name: '杭州西湖', rev: 1 });
  assert.equal(rename.status, 200, JSON.stringify(rename.body));
  assert.equal(rename.body.row.rev, 2);
  assert.equal(rename.body.row.visibility, 'family');
  await expectAllVersions(ctx, 0, '仅改标题');

  // 显式传相同 visibility='family' 也不 bump
  const sameVis = await putTrip(ctx, ctx.a, { id: 'trip-a-family', visibility: 'family', notes: '仅备注', rev: 2 });
  assert.equal(sameVis.status, 200, JSON.stringify(sameVis.body));
  await expectAllVersions(ctx, 0, '显式传相同 visibility');

  // family → self（收窄）：全员 +1（含操作者甲本人；其他成员看到他人权限变化也 +1）
  const narrow = await putTrip(ctx, ctx.a, { id: 'trip-a-family', visibility: 'self', rev: 3 });
  assert.equal(narrow.status, 200, JSON.stringify(narrow.body));
  assert.equal(narrow.body.row.visibility, 'self');
  assert.equal(narrow.body.row.rev, 4);
  const afterNarrow = await expectAllVersions(ctx, 1, 'family→self');
  assert.equal(afterNarrow.a, 1, '操作者本人也 bump');
  assert.equal(afterNarrow.b, 1, '其他成员也 bump');
  const v = await getVersions(ctx, ctx.a);
  assert.equal(typeof v.body.updated_at.trips, 'string');
  assert.match(v.body.updated_at.trips, ISO_UTC, 'updated_at 应为 ISO8601 UTC 字符串');

  // self → family（放宽）：全员 +1
  const widen = await putTrip(ctx, ctx.a, { id: 'trip-a-family', visibility: 'family', rev: 4 });
  assert.equal(widen.status, 200, JSON.stringify(widen.body));
  assert.equal(widen.body.row.visibility, 'family');
  await expectAllVersions(ctx, 2, 'self→family');

  // 再次 self（甲继续编辑自己的私人行程：owner 可见、admin 不可见）→ 全员 +1
  const narrowAgain = await putTrip(ctx, ctx.a, { id: 'trip-a-family', visibility: 'self', rev: 5 });
  assert.equal(narrowAgain.status, 200, JSON.stringify(narrowAgain.body));
  await expectAllVersions(ctx, 3, 'family→self（再次）');

  // 乙在甲 private(self) 行程上尝试把 visibility 改回 family：不可见 → 404，且不 bump
  const bAttack = await putTrip(ctx, ctx.b, { id: 'trip-a-family', visibility: 'family', rev: 6 });
  assert.equal(bAttack.status, 404, JSON.stringify(bAttack.body));
  await expectAllVersions(ctx, 3, '乙越权放宽甲的私人行程（失败）');

  // 乙新建自己的 family 行程并收窄为 self：版本继续 +1
  const bCreate = await putTrip(ctx, ctx.b, { id: 'trip-b-family', city_name: '成都', start_date: '2026-11-01', visibility: 'family' });
  assert.equal(bCreate.status, 201);
  await expectAllVersions(ctx, 3, '乙新建家庭行程');
  const bNarrow = await putTrip(ctx, ctx.b, { id: 'trip-b-family', visibility: 'self', rev: 1 });
  assert.equal(bNarrow.status, 200, JSON.stringify(bNarrow.body));
  await expectAllVersions(ctx, 4, '乙 family→self');
});

test('历史无 owner 的 family 行（v1.7 迁移补默认 visibility/rev）：等价写入不 bump；首次收窄 self 时全员 +1', async () => {
  const ctx = await setup();
  const ts = '2026-01-01T00:00:00.000Z';
  // 模拟 v1.7 迁移后的历史行：owner_id=NULL，visibility/rev 取迁移补的默认值（family / 1）。
  // （空/缺失 visibility 与 NULL owner 的等价判定由 lib/perm-versions.ts 的纯函数与 trip-visibility.ts 覆盖。）
  ctx.db.prepare(
    `INSERT INTO trips (id, city_name, start_date, owner_id, visibility, rev, created_at, updated_at) VALUES (?, ?, ?, NULL, 'family', 1, ?, ?)`,
  ).run('legacy-trip', '旧城', '2025-05-01', ts, ts);

  // 历史行对家庭所有成员可见（与 trip-visibility.ts 一致）
  const listB = await call(ctx.app, 'GET', '/api/trips', ctx.b);
  assert.equal(listB.status, 200);
  assert.ok(listB.body.rows.some((r: any) => r.id === 'legacy-trip'), '历史无 owner 行应对家人可见');

  // 乙仅补备注（不带 visibility，沿用原值；owner_id 保持 NULL）→ 不 bump
  const same = await putTrip(ctx, ctx.b, { id: 'legacy-trip', notes: '补全历史行', rev: 1 });
  assert.equal(same.status, 200, JSON.stringify(same.body));
  assert.equal(same.body.row.owner_id, null, '历史行 owner_id 不应被写入覆盖');
  assert.equal(same.body.row.visibility, 'family', '未传 visibility 应沿用原值 family');
  await expectAllVersions(ctx, 0, '历史行仅补备注');

  // 乙把历史家庭行收窄为 self（owner 仍为 NULL，fail-closed 仅 owner 可见 → 实际无人可见）：全员 +1
  const narrow = await putTrip(ctx, ctx.b, { id: 'legacy-trip', visibility: 'self', rev: 2 });
  assert.equal(narrow.status, 200, JSON.stringify(narrow.body));
  await expectAllVersions(ctx, 1, '历史行 family→self');
  const listA = await call(ctx.app, 'GET', '/api/trips', ctx.a);
  assert.ok(!listA.body.rows.some((r: any) => r.id === 'legacy-trip'), '无 owner 的 self 行对任何人都不可见');
});

test('纯函数与 owner 变更：旧 owner / 新 owner 两边（全员）都 +1', async () => {
  // 纯函数边界
  assert.equal(tripPermissionChanged({ visibility: null, owner_id: null }, { visibility: 'family', owner_id: null }), false);
  assert.equal(tripPermissionChanged({ visibility: '', owner_id: undefined }, { visibility: 'family', owner_id: null }), false);
  assert.equal(tripPermissionChanged({ visibility: 'family', owner_id: 'u1' }, { visibility: 'family', owner_id: 'u1' }), false);
  assert.equal(tripPermissionChanged({ visibility: 'family', owner_id: 'u1' }, { visibility: 'self', owner_id: 'u1' }), true);
  assert.equal(tripPermissionChanged({ visibility: 'self', owner_id: 'u1' }, { visibility: 'family', owner_id: 'u1' }), true);
  assert.equal(tripPermissionChanged({ visibility: 'family', owner_id: 'u1' }, { visibility: 'family', owner_id: 'u2' }), true);
  assert.equal(tripPermissionChanged({ visibility: 'family', owner_id: null }, { visibility: 'family', owner_id: 'u2' }), true);
  assert.equal(tripPermissionChanged(null, { visibility: 'family', owner_id: null }), true);
  assert.equal(tripPermissionChanged({ visibility: 'weird', owner_id: 'u1' }, { visibility: 'family', owner_id: 'u1' }), true, '未知取值与 family 不等价');

  const ctx = await setup();
  // 甲创建家庭行程（乙可见）
  const created = await putTrip(ctx, ctx.a, { id: 'trip-owner', city_name: '西安', start_date: '2026-08-01', visibility: 'family' });
  assert.equal(created.status, 201);
  assert.equal(created.body.row.owner_id, ctx.a.id);
  await expectAllVersions(ctx, 0, '新建');

  // 目前没有公开 API 能改 trips.owner_id（owner_id 永不被请求体覆盖）；模拟未来的 owner 转让写路径：
  // 同一事务内 UPDATE owner_id 后调用 applyTripPermissionChange(before, after)。
  const readRow = () => ctx.db.prepare(`SELECT * FROM trips WHERE id = ?`).get('trip-owner');
  const before = readRow();
  let bumped = false;
  ctx.db.transaction(() => {
    ctx.db.prepare(`UPDATE trips SET owner_id = ?, updated_at = ? WHERE id = ?`).run(ctx.b.id, '2026-12-20T00:00:00.000Z', 'trip-owner');
    const after = readRow();
    bumped = applyTripPermissionChange(ctx.db, before, after);
  })();
  assert.equal(bumped, true, 'owner_id 从甲变为乙应触发 bump');
  const versions = await expectAllVersions(ctx, 1, 'owner 从甲变更为乙');
  assert.equal(versions.a, 1, '旧 owner（甲）版本 +1');
  assert.equal(versions.b, 1, '新 owner（乙）版本 +1');
  assert.equal(versions.c, 1, '其他成员（丙）版本 +1');
  assert.equal(readRow().owner_id, ctx.b.id, 'owner_id 已更新为新 owner');

  // 通过 HTTP：旧 owner 甲不再是 owner，不能编辑/删除；新 owner 乙可改标题但不 bump
  const oldOwnerEdit = await putTrip(ctx, ctx.a, { id: 'trip-owner', notes: '旧 owner 回写', rev: 1 });
  assert.equal(oldOwnerEdit.status, 403, JSON.stringify(oldOwnerEdit.body));
  await expectAllVersions(ctx, 1, '旧 owner 被拒（不 bump）');
  const newOwnerEdit = await putTrip(ctx, ctx.b, { id: 'trip-owner', notes: '新 owner 编辑', rev: 1 });
  assert.equal(newOwnerEdit.status, 200, JSON.stringify(newOwnerEdit.body));
  await expectAllVersions(ctx, 1, '新 owner 仅改备注（不 bump）');
});

test('软删 / 恢复行程：每次真实写库全员 +1；重复恢复幂等不 bump；同行/回忆写入不 bump', async () => {
  const ctx = await setup();
  const created = await putTrip(ctx, ctx.a, { id: 'trip-del', city_name: '厦门', start_date: '2026-09-01', visibility: 'family' });
  assert.equal(created.status, 201);
  await expectAllVersions(ctx, 0, '新建');

  // 同行 / 回忆写入（不改父行程 visibility/owner）→ 不 bump
  const mem = await call(ctx.app, 'PUT', '/api/trip-memories', ctx.b, { id: 'mem-1', trip_id: 'trip-del', content: '海风很好' });
  assert.ok([200, 201].includes(mem.status), `家人给家庭行程写回忆应成功: ${JSON.stringify(mem.body)}`);
  const part = await call(ctx.app, 'PUT', '/api/trip-participants', ctx.a, { trip_id: 'trip-del', member_id: ctx.b.id, status: 'confirmed' });
  assert.ok([200, 201].includes(part.status), `owner 维护同行应成功: ${JSON.stringify(part.body)}`);
  await expectAllVersions(ctx, 0, '同行/回忆写入');

  // 乙（非 owner）删甲的家庭行程 → 403，不 bump
  const delForbidden = await deleteTrip(ctx, ctx.b, 'trip-del');
  assert.equal(delForbidden.status, 403, JSON.stringify(delForbidden.body));
  await expectAllVersions(ctx, 0, '乙越权软删（失败）');

  // 甲软删自己的行程 → 全员 +1
  const del = await deleteTrip(ctx, ctx.a, 'trip-del');
  assert.equal(del.status, 200, JSON.stringify(del.body));
  await expectAllVersions(ctx, 1, '软删行程');

  // 已软删行对乙不可见：乙恢复 → 404，不 bump；乙再次删除 → 404，不 bump
  const restoreForbidden = await restoreTrip(ctx, ctx.b, 'trip-del');
  assert.equal(restoreForbidden.status, 404, JSON.stringify(restoreForbidden.body));
  await expectAllVersions(ctx, 1, '乙越权恢复（失败）');
  const delAgain = await deleteTrip(ctx, ctx.b, 'trip-del');
  // 既有 403 规则：软删行对非 owner 仍先命中「仅创建者或管理员可删除」→ 403（同样不写库、不 bump）
  assert.ok([403, 404].includes(delAgain.status), JSON.stringify(delAgain.body));
  await expectAllVersions(ctx, 1, '乙重复删除已删行（失败）');

  // 甲恢复 → 全员 +1
  const restore = await restoreTrip(ctx, ctx.a, 'trip-del');
  assert.equal(restore.status, 200, JSON.stringify(restore.body));
  assert.equal(restore.body.restored, true);
  await expectAllVersions(ctx, 2, '恢复行程');

  // 再次恢复活跃行：幂等 restored=false，不写库 → 不 bump
  const restoreAgain = await restoreTrip(ctx, ctx.a, 'trip-del');
  assert.equal(restoreAgain.status, 200, JSON.stringify(restoreAgain.body));
  assert.equal(restoreAgain.body.restored, false);
  await expectAllVersions(ctx, 2, '重复恢复活跃行程（幂等）');

  // 乙现在又能看到该家庭行程
  const listB = await call(ctx.app, 'GET', '/api/trips', ctx.b);
  assert.ok(listB.body.rows.some((r: any) => r.id === 'trip-del'), '恢复后家庭行程应重新对家人可见');
});

test('写失败不 bump：缺失/过期/非法 rev → 409/400；非法 visibility → 400；不可见 / 非 owner → 404/403；事务回滚不留痕', async () => {
  const ctx = await setup();
  const created = await putTrip(ctx, ctx.a, { id: 'trip-fail', city_name: '苏州', start_date: '2026-07-01', visibility: 'family' });
  assert.equal(created.status, 201);
  await expectAllVersions(ctx, 0, '新建');

  // 缺失 rev / 空 rev / 非整数 rev / 过期 rev：409 rev_conflict，不 bump（且 visibility 不被改写）
  for (const [label, body] of [
    ['缺失 rev', { id: 'trip-fail', visibility: 'self', city_name: '被旧端覆盖' }],
    ['rev=null', { id: 'trip-fail', visibility: 'self', rev: null }],
    ['rev=""', { id: 'trip-fail', visibility: 'self', rev: '' }],
    ['rev 非整数', { id: 'trip-fail', visibility: 'self', rev: 'abc' }],
    ['过期 rev', { id: 'trip-fail', visibility: 'self', rev: 99 }],
  ] as Array<[string, Record<string, unknown>]>) {
    const r = await putTrip(ctx, ctx.a, body);
    assert.equal(r.status, 409, `${label} 应返回 409: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'rev_conflict', `${label} 应使用 rev_conflict 错误码`);
    await expectAllVersions(ctx, 0, `${label}（失败）`);
  }
  const still = await call(ctx.app, 'GET', '/api/trips/trip-fail', ctx.a);
  assert.equal(still.body.row.visibility, 'family', '失败请求不得改写 visibility');
  assert.equal(still.body.row.rev, 1, '失败请求不得改写 rev');

  // 非法 visibility 值（带正确 rev）：400，不 bump，不落库
  for (const badVis of ['public', 'private', 'shared', 'FAMILY', '']) {
    const r = await putTrip(ctx, ctx.a, { id: 'trip-fail', visibility: badVis, rev: 1 });
    assert.equal(r.status, 400, `visibility=${JSON.stringify(badVis)} 应被拒: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid');
    await expectAllVersions(ctx, 0, `visibility=${JSON.stringify(badVis)} 尝试`);
  }
  // 失败的校验不得推进 rev；刷新当前 rev 供后续使用
  const cur = await call(ctx.app, 'GET', '/api/trips/trip-fail', ctx.a);
  const revNow = cur.body.row.rev as number;
  assert.equal(revNow, 1, '失败的更新不得改写 rev');

  // 乙（家人，非 owner/非 admin）对可见的家庭行程改 visibility → 403，不 bump
  const bTry = await putTrip(ctx, ctx.b, { id: 'trip-fail', visibility: 'self', rev: revNow });
  assert.equal(bTry.status, 403, JSON.stringify(bTry.body));
  await expectAllVersions(ctx, 0, '非 owner 改范围（失败）');
  // 乙删除甲的行程 → 403，不 bump
  const bDel = await deleteTrip(ctx, ctx.b, 'trip-fail');
  assert.equal(bDel.status, 403);
  await expectAllVersions(ctx, 0, '非 owner 删除（失败）');

  // 事务回滚：UPDATE + bump 同事务，后段抛错 → visibility 与版本号都回到原状
  const before = ctx.db.prepare(`SELECT * FROM trips WHERE id = ?`).get('trip-fail');
  assert.throws(() => {
    ctx.db.transaction(() => {
      ctx.db.prepare(`UPDATE trips SET visibility = 'self', updated_at = ? WHERE id = ?`).run('2026-12-20T00:00:00.000Z', 'trip-fail');
      bumpPermVersions(ctx.db, 'trips');
      throw new Error('simulated failure after bump');
    })();
  }, /simulated failure after bump/);
  const after = ctx.db.prepare(`SELECT * FROM trips WHERE id = ?`).get('trip-fail');
  assert.equal(after.visibility, 'family', '事务回滚后 visibility 应保持 family');
  assert.deepEqual(after, before, '事务回滚后 trips 行应完全恢复');
  await expectAllVersions(ctx, 0, '事务回滚');
  const versionRows = ctx.db.prepare(`SELECT * FROM resource_perm_versions`).all();
  assert.equal(versionRows.length, 0, '回滚后不应残留任何版本行');
});

test('成员版本行彼此独立：全员口径下各成员各有一行；定向 bump 只影响指定成员；未知/新成员默认 0', async () => {
  const ctx = await setup();

  // 全员口径：一次权限变化 → admin / 甲 / 乙 / 丙 各一行，各自 version=1
  const created = await putTrip(ctx, ctx.a, { id: 'trip-indep', city_name: '青岛', start_date: '2026-06-01', visibility: 'family' });
  assert.equal(created.status, 201);
  const narrowed = await putTrip(ctx, ctx.a, { id: 'trip-indep', visibility: 'self', rev: 1 });
  assert.equal(narrowed.status, 200, JSON.stringify(narrowed.body));
  await expectAllVersions(ctx, 1, '全员 bump');
  const rows = ctx.db.prepare(`SELECT member_id, resource, version FROM resource_perm_versions WHERE resource = 'trips' ORDER BY member_id`).all() as Array<{ member_id: string; resource: string; version: number }>;
  assert.equal(rows.length, 4, '应有 admin/甲/乙/丙 四条独立版本行');
  assert.deepEqual(new Set(rows.map((r) => r.member_id)), new Set([ctx.admin.id, ctx.a.id, ctx.b.id, ctx.c.id]));
  assert.ok(rows.every((r) => r.version === 1));

  // 定向 bump（扩展点：只给指定成员 +1）：只影响甲，不影响乙/丙/admin
  bumpPermVersions(ctx.db, 'trips', [ctx.a.id]);
  assert.equal(await tripsVersion(ctx, ctx.a), 2, '定向 bump 后甲应为 2');
  assert.equal(await tripsVersion(ctx, ctx.b), 1, '定向 bump 不应影响乙自己的行');
  assert.equal(await tripsVersion(ctx, ctx.c), 1, '定向 bump 不应影响丙自己的行');
  assert.equal(await tripsVersion(ctx, ctx.admin), 1, '定向 bump 不应影响 admin');

  // 查询参数不能越权读取他人版本：甲带 ?member_id=乙 仍返回甲自己的 2
  const spoof = await getVersions(ctx, ctx.a, `?member_id=${encodeURIComponent(ctx.b.id)}&resource=trips`);
  assert.equal(spoof.status, 200);
  assert.equal(spoof.body.versions.trips, 2, 'GET /api/perm-versions 只能返回当前 API Key 对应成员的版本');
  assert.equal(spoof.body.member_id, undefined, '响应不应回显/接受他人 member_id');
  assert.equal(await tripsVersion(ctx, ctx.b), 1, '乙的版本仍应为 1');

  // 新加入成员：没有历史行 → 默认 0 / null
  const dRes = await call(ctx.app, 'POST', '/api/members', ctx.admin, { name: '丁' });
  assert.equal(dRes.status, 201);
  const d: Member = { id: dRes.body.id, name: dRes.body.name, role: dRes.body.role, key: dRes.body.api_key };
  const d0 = await getVersions(ctx, d);
  assert.equal(d0.status, 200);
  assert.deepEqual(d0.body, { versions: { trips: 0 }, updated_at: { trips: null } }, '新成员初始版本应为 0');
  // 新成员加入后不发生 bump；下一次权限变化时全体（含新成员）一起到 1（已有成员从 2/1 各自 +1）
  const widen = await putTrip(ctx, ctx.a, { id: 'trip-indep', visibility: 'family', rev: 2 });
  assert.equal(widen.status, 200, JSON.stringify(widen.body));
  assert.equal(await tripsVersion(ctx, ctx.a), 3);
  assert.equal(await tripsVersion(ctx, ctx.b), 2);
  assert.equal(await tripsVersion(ctx, ctx.c), 2);
  assert.equal(await tripsVersion(ctx, ctx.admin), 2);
  assert.equal(await tripsVersion(ctx, d), 1, '新成员加入后的首次权限变化应为 1');
});
