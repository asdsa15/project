/**
 * LifeOS 1.7.0 §4.1 家庭共享分人展示 / 历史分享收回 / 管理员账单只读共享 回归测试
 * （自包含：临时目录 + 空白 SQLite + 临时上传目录，不触碰真实库、不联网）
 * ---------------------------------------------------------------------------
 * 运行：cd server && npx tsx --test test/sharing.test.ts
 *
 * 覆盖：
 *  - 分享偏好：默认值（16 模块 × 3 开关）、局部 PATCH 深合并、未知字段/未知模块保留、默认值不写死进存储、
 *    expected_version 409 version_conflict（附 version + preferences）、类型非法 400 validation_error、
 *    旧客户端写 member-settings 不冲掉新偏好；
 *  - 历史分享收回（仅 trips）：预览计数（照片/回忆/可能减少的点亮城市/by_year）、only own family + 年份命中、
 *    他人 / legacy(owner_id IS NULL) / self / 已删除 / 范围外行程不动、rev+1/updated_at/change_seq、
 *    同行确认保留但对方不可见、全员（含操作者）perm versions +1、sync 拉取不可见、operation_id 幂等与冲突；
 *  - 管理员家庭账单：新交易默认私有不出现、is_shared=1 才出现、rows 无 note、非 admin 403、
 *    preview 差值、excluded_private_count、共享开关仅 owner 可改；
 *  - 旧库迁移：transactions 缺 is_shared 时启动自动补列（含 v1.6 重建路径），既有数据保留、默认 0、幂等。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-sharing-test-'));
const ADMIN_KEY = 'lof_sharing_admin_key_0123456789abcdef';
const ADMIN_NAME = '分享测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');

// ---------------------------------------------------------------------------
// 2) 公共工具（与 test/perm-versions.test.ts 同款起 app/db 方式）
// ---------------------------------------------------------------------------
type Method = 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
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

const ISO_UTC = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/;

const getPrefs = (ctx: Ctx, who: Member | null) => call(ctx.app, 'GET', '/api/sharing/preferences', who);
const patchPrefs = (ctx: Ctx, who: Member | null, body: unknown) => call(ctx.app, 'PATCH', '/api/sharing/preferences', who, body);
const reclaimPreview = (ctx: Ctx, who: Member | null, body: unknown) => call(ctx.app, 'POST', '/api/sharing/reclaim/preview', who, body);
const reclaim = (ctx: Ctx, who: Member | null, body: unknown) => call(ctx.app, 'POST', '/api/sharing/reclaim', who, body);
const putTrip = (ctx: Ctx, who: Member, body: Record<string, unknown>) => call(ctx.app, 'PUT', '/api/trips', who, body);
const deleteTrip = (ctx: Ctx, who: Member, id: string) => call(ctx.app, 'DELETE', `/api/trips/${encodeURIComponent(id)}`, who);
const putTxn = (ctx: Ctx, who: Member, body: Record<string, unknown>) => call(ctx.app, 'PUT', '/api/transactions', who, body);
const patchTxnSharing = (ctx: Ctx, who: Member | null, id: string, body: unknown) =>
  call(ctx.app, 'PATCH', `/api/transactions/${encodeURIComponent(id)}/sharing`, who, body);

async function tripsVersion(ctx: Ctx, who: Member): Promise<number> {
  const r = await call(ctx.app, 'GET', '/api/perm-versions', who);
  assert.equal(r.status, 200, `GET /api/perm-versions 失败: ${JSON.stringify(r.body)}`);
  assert.equal(typeof r.body.versions?.trips, 'number');
  return r.body.versions.trips;
}

/** 断言当前全体成员（含操作者）的 trips 版本都等于 expected。 */
async function expectAllVersions(ctx: Ctx, expected: number, label: string): Promise<void> {
  for (const [name, who] of Object.entries({ admin: ctx.admin, a: ctx.a, b: ctx.b, c: ctx.c })) {
    assert.equal(await tripsVersion(ctx, who), expected, `${label} 后 ${name} 的 trips 版本应为 ${expected}`);
  }
}

const syncCounter = (db: any): number => Number(db.prepare('SELECT value FROM sync_counter WHERE id = 1').get().value);

// 默认模块表（方案 §4.1）
const DEFAULT_ON = [
  'trips', 'albums', 'anniversaries', 'shopping', 'kitchen', 'chores', 'schedule',
  'courses', 'shifts', 'assets', 'subscriptions', 'shared_expenses',
];
const DEFAULT_OFF = ['ledger', 'grades', 'health', 'ai'];
const ALL_MODULES = [
  'trips', 'albums', 'anniversaries', 'shopping', 'kitchen', 'chores', 'schedule', 'courses',
  'shifts', 'assets', 'subscriptions', 'shared_expenses', 'ledger', 'grades', 'health', 'ai',
];
function expectedDefaults(): { modules: Record<string, { share_new: boolean; show_on_home: boolean; notify: boolean }> } {
  const modules: Record<string, { share_new: boolean; show_on_home: boolean; notify: boolean }> = {};
  for (const m of DEFAULT_ON) modules[m] = { share_new: true, show_on_home: true, notify: true };
  for (const m of DEFAULT_OFF) modules[m] = { share_new: false, show_on_home: false, notify: false };
  return { modules };
}

const notesWithTitle = (title: string, body = ''): string => `〔LifeOS足迹〕${JSON.stringify({ title })}\n${body}`;

// ---------------------------------------------------------------------------
// 3) 分享偏好
// ---------------------------------------------------------------------------
test('分享偏好：默认值 / 响应形状 / 未登录 401 / effective_scope 按 joined_at 升序且排除已删除成员', async () => {
  const ctx = await setup();

  // 未登录 → 401
  const unauthGet = await getPrefs(ctx, null);
  assert.equal(unauthGet.status, 401);
  const unauthPatch = await patchPrefs(ctx, null, { patch: {} });
  assert.equal(unauthPatch.status, 401);

  // 固定 joined_at，验证排序按 joined_at 升序而非创建/查询顺序：admin(01) < b(02) < c(03) < a(04)
  ctx.db.prepare('UPDATE members SET joined_at = ? WHERE id = ?').run('2026-01-01T00:00:00.000Z', ctx.admin.id);
  ctx.db.prepare('UPDATE members SET joined_at = ? WHERE id = ?').run('2026-01-04T00:00:00.000Z', ctx.a.id);
  ctx.db.prepare('UPDATE members SET joined_at = ? WHERE id = ?').run('2026-01-02T00:00:00.000Z', ctx.b.id);
  ctx.db.prepare('UPDATE members SET joined_at = ? WHERE id = ?').run('2026-01-03T00:00:00.000Z', ctx.c.id);

  const r = await getPrefs(ctx, ctx.a);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(Object.keys(r.body).sort(), ['defaults', 'effective_scope', 'member_id', 'preferences', 'version']);
  assert.equal(r.body.member_id, ctx.a.id);
  assert.equal(r.body.version, 0);
  assert.deepEqual(r.body.effective_scope, { kind: 'family', member_ids: [ctx.admin.id, ctx.b.id, ctx.c.id, ctx.a.id] });
  assert.deepEqual(Object.keys(r.body.defaults.modules).sort(), [...ALL_MODULES].sort());
  assert.deepEqual(r.body.defaults, expectedDefaults());
  assert.deepEqual(r.body.preferences, r.body.defaults, '未存偏好时 preferences 应与 defaults 完全一致（16 模块 × 3 布尔）');
  for (const m of ALL_MODULES) {
    assert.deepEqual(Object.keys(r.body.preferences.modules[m]).sort(), ['notify', 'share_new', 'show_on_home'], `${m} 应只有三个布尔开关`);
  }

  // 仅读取默认值不落库
  assert.equal(ctx.db.prepare('SELECT COUNT(*) AS c FROM member_sharing_prefs').get().c, 0, 'GET 默认值不应预写偏好行');

  // 软删除成员不进入 effective_scope
  ctx.db.prepare('UPDATE members SET deleted_at = ? WHERE id = ?').run('2026-02-01T00:00:00.000Z', ctx.c.id);
  const r2 = await getPrefs(ctx, ctx.a);
  assert.deepEqual(r2.body.effective_scope.member_ids, [ctx.admin.id, ctx.b.id, ctx.a.id]);

  // 每个成员读自己的偏好；admin 也可以读
  const rb = await getPrefs(ctx, ctx.b);
  assert.equal(rb.body.member_id, ctx.b.id);
  assert.equal(rb.body.version, 0);
});

test('分享偏好：局部 PATCH 深合并、version+1、未知字段/未知模块保留、存储不写死默认值', async () => {
  const ctx = await setup();

  // 第一次 patch：已知模块局部改一个开关 + 未知模块 + 未知顶层字段 + 未知模块内的非布尔值
  const p1 = await patchPrefs(ctx, ctx.a, {
    patch: {
      modules: {
        trips: { share_new: false },
        grades: { share_new: true },
        custom_widget: { enabled: true, note: '未知模块' },
        trips_future: [1, 2],
      },
      future_top: { a: 1 },
    },
    expected_version: 0,
  });
  assert.equal(p1.status, 200, JSON.stringify(p1.body));
  assert.deepEqual(Object.keys(p1.body).sort(), ['defaults', 'effective_scope', 'member_id', 'preferences', 'version']);
  assert.equal(p1.body.member_id, ctx.a.id);
  assert.equal(p1.body.version, 1);
  // 已知模块：缺省开关用默认回退
  assert.deepEqual(p1.body.preferences.modules.trips, { share_new: false, show_on_home: true, notify: true });
  assert.deepEqual(p1.body.preferences.modules.grades, { share_new: true, show_on_home: false, notify: false }, 'grades 默认全 false，只覆盖 share_new');
  assert.deepEqual(p1.body.preferences.modules.ledger, { share_new: false, show_on_home: false, notify: false });
  assert.deepEqual(p1.body.preferences.modules.albums, { share_new: true, show_on_home: true, notify: true });
  // 未知模块 / 未知顶层字段原样保留
  assert.deepEqual(p1.body.preferences.modules.custom_widget, { enabled: true, note: '未知模块' });
  assert.deepEqual(p1.body.preferences.modules.trips_future, [1, 2]);
  assert.deepEqual(p1.body.preferences.future_top, { a: 1 });
  // defaults 永远是纯默认值，不受 patch 影响
  assert.deepEqual(p1.body.defaults, expectedDefaults());

  // 存储里只有补丁 + 未知字段，不预写未修改模块（默认值只作缺省回退）
  const stored1 = JSON.parse(ctx.db.prepare('SELECT prefs_json FROM member_sharing_prefs WHERE member_id = ?').get(ctx.a.id).prefs_json);
  assert.deepEqual(stored1, {
    modules: {
      trips: { share_new: false },
      grades: { share_new: true },
      custom_widget: { enabled: true, note: '未知模块' },
      trips_future: [1, 2],
    },
    future_top: { a: 1 },
  });
  assert.ok(!('albums' in stored1.modules), '未修改模块不应写入存储');
  assert.ok(!('show_on_home' in stored1.modules.trips), '未修改开关不应展开写入存储');

  // 第二次 patch（省略 expected_version）：同一模块深合并，旧字段与未知字段不丢；已知模块新增未知字段原样保留
  const p2 = await patchPrefs(ctx, ctx.a, {
    patch: { modules: { trips: { notify: false, extra_flag: 'keep-me', nested: { x: 1 } } } },
  });
  assert.equal(p2.status, 200, JSON.stringify(p2.body));
  assert.equal(p2.body.version, 2);
  assert.deepEqual(p2.body.preferences.modules.trips, {
    share_new: false, show_on_home: true, notify: false, extra_flag: 'keep-me', nested: { x: 1 },
  });
  assert.deepEqual(p2.body.preferences.modules.grades, { share_new: true, show_on_home: false, notify: false }, '未提及的模块保持不变');
  assert.deepEqual(p2.body.preferences.modules.custom_widget, { enabled: true, note: '未知模块' });
  assert.deepEqual(p2.body.preferences.future_top, { a: 1 });

  // 第三次：对已有未知字段的模块再补一个开关（expected_version=2 命中）→ 只合并，不丢 extra_flag
  const p3 = await patchPrefs(ctx, ctx.a, {
    patch: { modules: { trips: { nested: { y: 2 }, show_on_home: false }, grades: { show_on_home: true } } },
    expected_version: 2,
  });
  assert.equal(p3.status, 200, JSON.stringify(p3.body));
  assert.equal(p3.body.version, 3);
  assert.deepEqual(p3.body.preferences.modules.trips, {
    share_new: false, show_on_home: false, notify: false, extra_flag: 'keep-me', nested: { x: 1, y: 2 },
  });
  assert.deepEqual(p3.body.preferences.modules.grades, { share_new: true, show_on_home: true, notify: false });

  // GET 与最后一次 PATCH 响应完全一致
  const g = await getPrefs(ctx, ctx.a);
  assert.equal(g.status, 200);
  assert.deepEqual(g.body, p3.body);

  // 其他成员不受影响，仍是默认值 + version 0
  const gb = await getPrefs(ctx, ctx.b);
  assert.equal(gb.body.version, 0);
  assert.deepEqual(gb.body.preferences, gb.body.defaults);

  // 空补丁 {}：内容不变，version 仍 +1
  const p4 = await patchPrefs(ctx, ctx.a, { patch: {}, expected_version: 3 });
  assert.equal(p4.status, 200, JSON.stringify(p4.body));
  assert.equal(p4.body.version, 4);
  assert.deepEqual(p4.body.preferences, p3.body.preferences);

  // updated_at 已记录
  const row = ctx.db.prepare('SELECT version, updated_at FROM member_sharing_prefs WHERE member_id = ?').get(ctx.a.id);
  assert.equal(row.version, 4);
  assert.match(row.updated_at, ISO_UTC);
});

test('分享偏好：expected_version 冲突 409 version_conflict（附 version + preferences）、非法类型 400 validation_error、旧客户端 member-settings 写入不冲掉新偏好', async () => {
  const ctx = await setup();
  const p1 = await patchPrefs(ctx, ctx.a, {
    patch: { modules: { trips: { share_new: false }, ledger: { share_new: true } } },
    expected_version: 0,
  });
  assert.equal(p1.status, 200, JSON.stringify(p1.body));
  assert.equal(p1.body.version, 1);

  // 冲突：expected_version=0 ≠ 当前 1 → 409 version_conflict，响应带 error/message/version/preferences
  const conflict = await patchPrefs(ctx, ctx.a, { patch: { modules: { trips: { notify: false } } }, expected_version: 0 });
  assert.equal(conflict.status, 409, JSON.stringify(conflict.body));
  assert.equal(conflict.body.error, 'version_conflict');
  assert.equal(typeof conflict.body.message, 'string');
  assert.ok(conflict.body.message.length > 0);
  assert.equal(conflict.body.version, 1);
  assert.deepEqual(conflict.body.preferences, p1.body.preferences, '冲突响应应附带当前生效 preferences');

  // 冲突不产生任何写入
  const after = await getPrefs(ctx, ctx.a);
  assert.equal(after.body.version, 1);
  assert.deepEqual(after.body.preferences, p1.body.preferences);

  // expected_version 超前同样冲突
  const conflict2 = await patchPrefs(ctx, ctx.a, { patch: {}, expected_version: 99 });
  assert.equal(conflict2.status, 409);
  assert.equal(conflict2.body.error, 'version_conflict');
  assert.equal(conflict2.body.version, 1);
  assert.deepEqual(conflict2.body.preferences, p1.body.preferences);

  // 校验失败 400 validation_error：只允许已知模块的 share_new/show_on_home/notify 为布尔
  const bads: unknown[] = [
    { patch: { modules: { trips: { share_new: 'yes' } } } },
    { patch: { modules: { trips: { show_on_home: 1 } } } },
    { patch: { modules: { trips: { notify: null } } } },
    { patch: { modules: { ledger: { share_new: 'true' } }, expected_version: 1 } },
    { patch: { modules: { health: { notify: 0 } } } },
    { patch: { modules: { ai: { show_on_home: [] } } } },
    { patch: { modules: { trips: 'all' } } },
    { patch: { modules: { trips: null } } },
    { patch: { modules: [] } },
    { patch: { modules: null } },
    { patch: 'nope' },
    { patch: null },
    {},
    { patch: {}, expected_version: '1' },
    { patch: {}, expected_version: 1.5 },
    { patch: {}, expected_version: -1 },
    { patch: {}, expected_version: null },
  ];
  for (const bad of bads) {
    const r = await patchPrefs(ctx, ctx.a, bad);
    assert.equal(r.status, 400, `应 400 validation_error: ${JSON.stringify(bad)} → ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'validation_error');
    assert.equal(typeof r.body.message, 'string');
  }
  // 失败的写入不改变版本与内容
  const afterBad = await getPrefs(ctx, ctx.a);
  assert.equal(afterBad.body.version, 1);
  assert.deepEqual(afterBad.body.preferences, p1.body.preferences);

  // 未知模块 / 未知字段不校验类型、原样保存；已知模块的未知字段也允许
  const unknownOk = await patchPrefs(ctx, ctx.a, {
    patch: {
      modules: {
        hidden_future: { share_new: 'whatever', n: 1 },
        trips: { future_toggle: { deep: [1, 2, 3] } },
      },
      top_unknown: 'ok',
    },
    expected_version: 1,
  });
  assert.equal(unknownOk.status, 200, JSON.stringify(unknownOk.body));
  assert.equal(unknownOk.body.version, 2);
  assert.deepEqual(unknownOk.body.preferences.modules.hidden_future, { share_new: 'whatever', n: 1 });
  assert.deepEqual(unknownOk.body.preferences.modules.trips.future_toggle, { deep: [1, 2, 3] });
  assert.equal(unknownOk.body.preferences.top_unknown, 'ok');
  assert.deepEqual(unknownOk.body.preferences.modules.trips, { share_new: false, show_on_home: true, notify: true, future_toggle: { deep: [1, 2, 3] } });

  // 其他成员的版本独立：乙用 expected_version=0 成功，不影响甲
  const pb = await patchPrefs(ctx, ctx.b, { patch: { modules: { trips: { notify: false } } }, expected_version: 0 });
  assert.equal(pb.status, 200, JSON.stringify(pb.body));
  assert.equal(pb.body.version, 1);
  assert.equal(pb.body.member_id, ctx.b.id);
  const ga = await getPrefs(ctx, ctx.a);
  assert.equal(ga.body.version, 2, '乙的写入不应改变甲的 version');
  assert.deepEqual(ga.body.preferences, unknownOk.body.preferences);

  // 旧客户端通过通用 member-settings 资源写 home_json / ai_caps_json / persona_json（甚至塞入类似偏好结构）→ 不得冲掉新偏好
  const legacyHome = JSON.stringify({
    modules: { trips: { share_new: true, show_on_home: false, notify: true }, ledger: { share_new: false } },
    layout: 'legacy-grid',
  });
  const legacyCaps = JSON.stringify({ sharing: { modules: { trips: { share_new: 'legacy-should-not-win' }, ai: { share_new: true } } } });
  const legacyPersona = JSON.stringify({ name: '旧版人设', sharingPrefs: { trips: { notify: false } } });
  const legacyWrite = await call(ctx.app, 'PUT', '/api/member-settings', ctx.a, {
    owner_id: ctx.a.id,
    home_json: legacyHome,
    ai_caps_json: legacyCaps,
    persona_json: legacyPersona,
    theme: 'dark',
  });
  assert.ok([200, 201].includes(legacyWrite.status), `旧客户端写 member-settings 应成功: ${JSON.stringify(legacyWrite.body)}`);
  // home_json 确实被通用资源同步接收（旧客户端行为不变）
  const settingsRow = ctx.db.prepare('SELECT home_json, ai_caps_json FROM member_settings WHERE owner_id = ?').get(ctx.a.id);
  assert.equal(settingsRow.home_json, legacyHome, 'member_settings.home_json 仍由旧客户端同步');

  // 新偏好完全不受影响
  const afterLegacy = await getPrefs(ctx, ctx.a);
  assert.equal(afterLegacy.status, 200);
  assert.equal(afterLegacy.body.version, 2);
  assert.deepEqual(afterLegacy.body.preferences, unknownOk.body.preferences);
  // 通用资源读回 member-settings 也不含新偏好
  const legacyRead = await call(ctx.app, 'GET', '/api/member-settings', ctx.a);
  assert.equal(legacyRead.status, 200);
  assert.ok(!JSON.stringify(legacyRead.body).includes('member_sharing_prefs'));

  // 旧客户端写入之后，新接口仍可基于 version=2 正常推进：3
  const pNext = await patchPrefs(ctx, ctx.a, { patch: { modules: { trips: { notify: false } } }, expected_version: 2 });
  assert.equal(pNext.status, 200, JSON.stringify(pNext.body));
  assert.equal(pNext.body.version, 3);
  assert.deepEqual(pNext.body.preferences.modules.trips, {
    share_new: false, show_on_home: true, notify: false, future_toggle: { deep: [1, 2, 3] },
  });
});

// ---------------------------------------------------------------------------
// 4) 历史分享按年预览
// ---------------------------------------------------------------------------
test('历史分享预览（trips）：照片/回忆/城市/年份分桶口径、保留行程排除、仅本人 family、参数校验', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;

  const mkTrip = async (id: string, body: Record<string, unknown>): Promise<void> => {
    const r = await putTrip(ctx, a, { id, ...body });
    assert.equal(r.status, 201, `创建行程 ${id} 失败: ${JSON.stringify(r.body)}`);
  };

  // —— 甲 2024：成都（家庭，2 张有效照片：一条重复、一条空白将被去重/忽略；1 条回忆）——
  await mkTrip('p-cd-2024', {
    city_name: '成都市', province: '四川省', start_date: '2024-03-01', visibility: 'family',
    notes: notesWithTitle('成都春游', '正文不应影响标题'), photo_urls_json: JSON.stringify(['https://img/p1.jpg', 'https://img/p2.jpg', ' https://img/p1.jpg ', '  ', 42]),
  });
  // —— 甲 2024：重庆（省份留空 → 由城市推断「重庆」；1 张照片；1 条回忆）——
  await mkTrip('p-cq-2024', {
    city_name: '重庆', province: '', start_date: '2024-06-01', visibility: 'family',
    photo_urls_json: JSON.stringify(['https://img/cq.jpg']),
  });
  // —— 甲 2025：成都（province 留空 → 推断四川；无照片；1 条回忆，由家人乙写）——
  await mkTrip('p-cd-2025', { city_name: '成都', province: '', start_date: '2025-01-10', visibility: 'family' });
  // —— 甲 2024：西安 family + 2026 西安 self（保留行程覆盖同城 → 西安不计入 affected_cities）——
  await mkTrip('p-xa-2024', { city_name: '西安市', province: '陕西省', start_date: '2024-04-01', visibility: 'family' });
  await mkTrip('p-xa-2026-self', { city_name: '西安市', province: '陕西省', start_date: '2026-04-01', visibility: 'self' });
  // —— 甲 2025：杭州 family + 2023 杭州 family（范围外年份的保留行程覆盖同城 → 杭州不计入）——
  await mkTrip('p-hz-2025', { city_name: '杭州市', province: '浙江省', start_date: '2025-02-02', visibility: 'family' });
  await mkTrip('p-hz-2023', { city_name: '杭州市', province: '浙江省', start_date: '2023-02-02', visibility: 'family' });
  // —— 甲 2024：已删除的 family 行程（南京）→ 不计入任何统计，也不保留城市 ——
  await mkTrip('p-nj-deleted', { city_name: '南京', province: '江苏省', start_date: '2024-07-01', visibility: 'family' });
  const delRes = await deleteTrip(ctx, a, 'p-nj-deleted');
  assert.equal(delRes.status, 200, JSON.stringify(delRes.body));

  // —— 乙 2026：成都 family（他人行程不计入甲，也不为甲保留成都）——
  const bTrip = await putTrip(ctx, b, { id: 'b-cd-2026', city_name: '成都', province: '四川省', start_date: '2026-05-01', visibility: 'family' });
  assert.equal(bTrip.status, 201, JSON.stringify(bTrip.body));

  // —— legacy 家庭历史（owner_id IS NULL）2024 成都：不计入甲，也不为甲保留成都 ——
  const ts = '2026-01-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO trips (id, city_name, province, start_date, owner_id, visibility, rev, created_at, updated_at) VALUES (?, ?, ?, ?, NULL, 'family', 1, ?, ?)`,
  ).run('legacy-cd-2024', '成都', '四川', '2024-02-02', ts, ts);

  // —— 甲 2024：城市为空的行程（直接入库模拟极端数据：仍计 eligible/照片，但不计入任何城市；标题回退「未命名行程」）——
  db.prepare(
    `INSERT INTO trips (id, city_name, province, start_date, owner_id, visibility, rev, notes, photo_urls_json, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, 'family', 1, ?, ?, ?, ?)`,
  ).run('p-nocity-2024', '', '', '2024-08-08', a.id, '', JSON.stringify(['https://img/unknown.jpg']), ts, ts);

  // —— 回忆：p-cd-2024 1 条（甲）+ 1 条已删；p-cq-2024 1 条；p-cd-2025 1 条（乙写）；p-hz-2023 1 条（保留行程的回忆不计）；b-cd-2026 1 条（他人行程不计）——
  const mkMem = async (who: Member, id: string, tripId: string): Promise<void> => {
    const r = await call(ctx.app, 'PUT', '/api/trip-memories', who, { id, trip_id: tripId, content: `回忆 ${id}` });
    assert.ok([200, 201].includes(r.status), `写回忆 ${id} 失败: ${JSON.stringify(r.body)}`);
  };
  await mkMem(a, 'm-cd-1', 'p-cd-2024');
  await mkMem(a, 'm-cd-deleted', 'p-cd-2024');
  const memDel = await call(ctx.app, 'DELETE', '/api/trip-memories/m-cd-deleted', a);
  assert.equal(memDel.status, 200, JSON.stringify(memDel.body));
  await mkMem(a, 'm-cq-1', 'p-cq-2024');
  await mkMem(b, 'm-cd-2025-b', 'p-cd-2025');
  await mkMem(a, 'm-hz-2023', 'p-hz-2023');
  await mkMem(b, 'm-b-2026', 'b-cd-2026');

  // 未登录 401
  const unauth = await reclaimPreview(ctx, null, { resource: 'trips', years: [2024] });
  assert.equal(unauth.status, 401);

  // 主预览：years 故意乱序 + 重复 → 归一为 [2024, 2025]
  const r = await reclaimPreview(ctx, a, { resource: 'trips', years: [2025, 2024, 2025] });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(Object.keys(r.body).sort(), ['affected_cities', 'by_year', 'can_reclaim', 'eligible_count', 'memory_count', 'photo_count', 'resource', 'years']);
  assert.equal(r.body.resource, 'trips');
  assert.deepEqual(r.body.years, [2024, 2025]);
  // eligible：p-cd-2024、p-cq-2024、p-xa-2024、p-hz-2025、p-cd-2025、p-nocity-2024 = 6
  assert.equal(r.body.eligible_count, 6);
  // 照片：p-cd-2024 2 张（去重/忽略空白与非字符串后）+ p-cq-2024 1 + p-nocity-2024 1 = 4
  assert.equal(r.body.photo_count, 4);
  // 回忆：p-cd-2024 1（已删不计）+ p-cq-2024 1 + p-cd-2025 1（乙写仍计）= 3
  assert.equal(r.body.memory_count, 3);
  // 可能减少的点亮城市：成都（2 条：2024+2025）、重庆（1 条）；西安（self 保留）、杭州（2023 family 保留）不计
  assert.deepEqual(r.body.affected_cities, [
    { city: '成都', province: '四川', trip_count: 2 },
    { city: '重庆', province: '重庆', trip_count: 1 },
  ]);
  assert.equal(r.body.can_reclaim, true);

  assert.equal(r.body.by_year.length, 2);
  assert.deepEqual(r.body.by_year[0], {
    year: 2024,
    eligible_count: 4,
    photo_count: 4,
    memory_count: 2,
    affected_cities: [
      { city: '成都', province: '四川', trip_count: 1 },
      { city: '重庆', province: '重庆', trip_count: 1 },
    ],
  });
  assert.deepEqual(r.body.by_year[1], {
    year: 2025,
    eligible_count: 2,
    photo_count: 0,
    memory_count: 1,
    affected_cities: [{ city: '成都', province: '四川', trip_count: 1 }],
  });

  // 预览是只读的：不创建操作记录、不改行程、不 bump
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM sharing_operations').get().c, 0);
  assert.equal(db.prepare(`SELECT visibility FROM trips WHERE id = 'p-cd-2024'`).get().visibility, 'family');
  // 基线：前面软删 p-nj-deleted 已触发一次全员 trips 版本 +1 → 当前为 1；预览不得再 bump
  await expectAllVersions(ctx, 1, '仅预览');

  // 只选 2024：2024 的成都行程待收回，但 2025 的成都 family 行程仍保留并覆盖成都 → 成都不计入；
  // 重庆（1 条）、以及无城市行程不计入；西安/杭州仍有保留行程覆盖
  const only2024 = await reclaimPreview(ctx, a, { resource: 'trips', years: [2024] });
  assert.equal(only2024.status, 200, JSON.stringify(only2024.body));
  assert.equal(only2024.body.eligible_count, 4);
  assert.equal(only2024.body.photo_count, 4);
  assert.equal(only2024.body.memory_count, 2);
  assert.deepEqual(only2024.body.affected_cities, [{ city: '重庆', province: '重庆', trip_count: 1 }]);
  assert.equal(only2024.body.by_year.length, 1);
  assert.deepEqual(only2024.body.by_year[0].affected_cities, [{ city: '重庆', province: '重庆', trip_count: 1 }]);
  // 只选 2025：成都 2025 待收回、2024 的成都仍保留 → 成都不计入；2025 无其他待收回城市 → 空
  const only2025 = await reclaimPreview(ctx, a, { resource: 'trips', years: [2025] });
  assert.equal(only2025.status, 200, JSON.stringify(only2025.body));
  assert.equal(only2025.body.eligible_count, 2);
  assert.equal(only2025.body.photo_count, 0);
  assert.equal(only2025.body.memory_count, 1);
  assert.deepEqual(only2025.body.affected_cities, []);

  // 范围外年份：没有任何命中 → can_reclaim=false，全 0
  const none = await reclaimPreview(ctx, a, { resource: 'trips', years: [2030] });
  assert.equal(none.status, 200, JSON.stringify(none.body));
  assert.deepEqual(none.body, {
    resource: 'trips',
    years: [2030],
    eligible_count: 0,
    photo_count: 0,
    memory_count: 0,
    affected_cities: [],
    by_year: [{ year: 2030, eligible_count: 0, photo_count: 0, memory_count: 0, affected_cities: [] }],
    can_reclaim: false,
  });

  // 仅本人：乙的预览只统计乙自己的行程（2026 成都 1 条），不混入甲的行程
  const rb = await reclaimPreview(ctx, b, { resource: 'trips', years: [2024, 2025, 2026] });
  assert.equal(rb.status, 200, JSON.stringify(rb.body));
  assert.equal(rb.body.eligible_count, 1);
  assert.equal(rb.body.photo_count, 0);
  assert.equal(rb.body.memory_count, 1);
  assert.deepEqual(rb.body.affected_cities, [{ city: '成都', province: '四川', trip_count: 1 }]);
  assert.equal(rb.body.by_year[0].eligible_count, 0);
  assert.equal(rb.body.by_year[1].eligible_count, 0);
  assert.equal(rb.body.by_year[2].eligible_count, 1);

  // 参数校验
  const badBodyCases: Array<[unknown, string]> = [
    [{ resource: 'trips', years: [] }, 'validation_error'],
    [{ resource: 'trips' }, 'validation_error'],
    [{ resource: 'trips', years: '2024' }, 'validation_error'],
    [{ resource: 'trips', years: 2024 }, 'validation_error'],
    [{ resource: 'trips', years: [1999] }, 'validation_error'],
    [{ resource: 'trips', years: [2101] }, 'validation_error'],
    [{ resource: 'trips', years: [2024.5] }, 'validation_error'],
    [{ resource: 'trips', years: ['2024'] }, 'validation_error'],
    [{ resource: 'trips', years: [null] }, 'validation_error'],
    [{ resource: 'trips', years: [2024, 1999] }, 'validation_error'],
    [{ resource: 'albums', years: [2024] }, 'unsupported_resource'],
    [{ resource: 'ledger', years: [2024] }, 'unsupported_resource'],
    [{ resource: '', years: [2024] }, 'unsupported_resource'],
    [{ years: [2024] }, 'unsupported_resource'],
    [{}, 'unsupported_resource'],
  ];
  for (const [body, code] of badBodyCases) {
    const bad = await reclaimPreview(ctx, a, body);
    assert.equal(bad.status, 400, `应 400: ${JSON.stringify(body)} → ${JSON.stringify(bad.body)}`);
    assert.equal(bad.body.error, code, `错误码应为 ${code}: ${JSON.stringify(bad.body)}`);
  }
  // 边界年份 2000 / 2100 合法（只是没有命中）
  const edges = await reclaimPreview(ctx, a, { resource: 'trips', years: [2100, 2000] });
  assert.equal(edges.status, 200, JSON.stringify(edges.body));
  assert.deepEqual(edges.body.years, [2000, 2100]);
  assert.equal(edges.body.can_reclaim, false);
  assert.deepEqual(edges.body.by_year.map((y: any) => y.year), [2000, 2100]);
});

// ---------------------------------------------------------------------------
// 5) 历史分享按年收回
// ---------------------------------------------------------------------------
test('历史分享收回（trips）：只改本人 family 命中行程、全员（含操作者）perm versions +1、同行确认保留但对他人不可见、sync 不可见', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;
  const ts = '2026-01-01T00:00:00.000Z';

  // 甲的行程：4 条 family 命中；self / 已删除 / 范围外年份各 1 条不应被改动
  const create = async (id: string, body: Record<string, unknown>): Promise<void> => {
    const r = await putTrip(ctx, a, { id, ...body });
    assert.equal(r.status, 201, `创建 ${id} 失败: ${JSON.stringify(r.body)}`);
  };
  await create('f-cd-2024', {
    city_name: '成都', province: '四川', start_date: '2024-03-01', visibility: 'family',
    notes: notesWithTitle('成都春游'), photo_urls_json: JSON.stringify(['https://img/1.jpg', 'https://img/2.jpg']),
  });
  await create('f-cq-2024', { city_name: '重庆', province: '', start_date: '2024-05-01', visibility: 'family' });
  await create('f-hz-2025a', { city_name: '杭州', province: '浙江', start_date: '2025-02-01', visibility: 'family' });
  await create('f-hz-2025b', { city_name: '杭州', province: '浙江', start_date: '2025-09-01', visibility: 'family' });
  await create('keep-self-2024', { city_name: '成都', start_date: '2024-04-04', visibility: 'self' });
  await create('keep-2023', { city_name: '北京', start_date: '2023-01-01', visibility: 'family' });
  await create('keep-deleted-2024', { city_name: '南京', start_date: '2024-06-06', visibility: 'family' });
  const del = await deleteTrip(ctx, a, 'keep-deleted-2024');
  assert.equal(del.status, 200, JSON.stringify(del.body));

  // 乙的 family 行程、legacy(owner_id IS NULL) 行程
  const bTrip = await putTrip(ctx, b, { id: 'b-cd-2024', city_name: '成都', province: '四川', start_date: '2024-03-03', visibility: 'family' });
  assert.equal(bTrip.status, 201, JSON.stringify(bTrip.body));
  db.prepare(
    `INSERT INTO trips (id, city_name, province, start_date, owner_id, visibility, rev, created_at, updated_at) VALUES (?, ?, ?, ?, NULL, 'family', 1, ?, ?)`,
  ).run('legacy-cd-2024', '成都', '四川', '2024-03-09', ts, ts);

  // 回忆 + 同行确认（乙 confirmed 到甲的 f-cd-2024 / f-cq-2024）
  const mem = await call(ctx.app, 'PUT', '/api/trip-memories', a, { id: 'mem-f-cd', trip_id: 'f-cd-2024', content: '春游回忆' });
  assert.ok([200, 201].includes(mem.status), JSON.stringify(mem.body));
  await call(ctx.app, 'PUT', '/api/trip-memories', a, { id: 'mem-f-cq', trip_id: 'f-cq-2024', content: '重庆回忆' });
  for (const tripId of ['f-cd-2024', 'f-cq-2024']) {
    const part = await call(ctx.app, 'PUT', '/api/trip-participants', a, { trip_id: tripId, member_id: b.id, status: 'confirmed' });
    assert.ok([200, 201].includes(part.status), `同行确认 ${tripId} 失败: ${JSON.stringify(part.body)}`);
  }

  // 收回前甲先改一次分享偏好：version 0 → 1（用于校验 reclaim 返回的 version 含义）
  const p0 = await patchPrefs(ctx, a, { patch: { modules: { trips: { notify: false } } }, expected_version: 0 });
  assert.equal(p0.status, 200, JSON.stringify(p0.body));
  assert.equal(p0.body.version, 1);

  // 收回前：乙可见甲的 family 行程（列表 + 增量拉取 after_seq + 单条）
  const bListBefore = await call(ctx.app, 'GET', '/api/trips', b);
  assert.ok(bListBefore.body.rows.some((row: any) => row.id === 'f-cd-2024'));
  const bSingleBefore = await call(ctx.app, 'GET', '/api/trips/f-cd-2024', b);
  assert.equal(bSingleBefore.status, 200, JSON.stringify(bSingleBefore.body));
  const bPullBefore = await call(ctx.app, 'GET', '/api/trips?after_seq=0&limit=1000', b);
  assert.equal(bPullBefore.status, 200, JSON.stringify(bPullBefore.body));
  assert.ok(bPullBefore.body.rows.some((row: any) => row.id === 'f-cd-2024'), '收回前乙的增量拉取应能看到该行程');
  // 基线：前面软删 keep-deleted-2024 已触发一次全员 trips 版本 +1 → 当前为 1
  await expectAllVersions(ctx, 1, '收回前');

  // 固定可观察的旧 updated_at，并快照全部行
  const snapshot = () => {
    const rows = db.prepare('SELECT id, owner_id, visibility, rev, updated_at, change_seq, deleted_at FROM trips').all() as any[];
    return new Map(rows.map((row) => [row.id, row]));
  };
  const fixedOld = '2020-01-01T00:00:00.000Z';
  for (const id of ['f-cd-2024', 'f-cq-2024', 'f-hz-2025a', 'f-hz-2025b']) {
    db.prepare('UPDATE trips SET updated_at = ? WHERE id = ?').run(fixedOld, id);
  }
  const before = snapshot();
  const counterBefore = syncCounter(db);
  const partBefore = db.prepare(`SELECT trip_id, member_id, status, hidden, updated_at, deleted_at FROM trip_participants ORDER BY trip_id, member_id`).all();

  // 未登录 → 401
  const unauth = await reclaim(ctx, null, { resource: 'trips', years: [2024, 2025], confirm: true, operation_id: 'op-unauth' });
  assert.equal(unauth.status, 401);

  // 正式收回：years 乱序+重复 → 归一 [2024, 2025]
  const r = await reclaim(ctx, a, { resource: 'trips', years: [2025, 2024, 2024], confirm: true, operation_id: 'op-1' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(Object.keys(r.body).sort(), ['operation_id', 'reclaimed_count', 'resource', 'results', 'skipped_count', 'version', 'years']);
  assert.equal(r.body.operation_id, 'op-1');
  assert.equal(r.body.resource, 'trips');
  assert.deepEqual(r.body.years, [2024, 2025]);
  assert.equal(r.body.version, 1, 'version 应为操作后当前成员的分享偏好 version');
  assert.equal(r.body.reclaimed_count, 4);
  assert.equal(r.body.skipped_count, 0);
  assert.deepEqual(r.body.results, [
    { trip_id: 'f-cd-2024', title: '成都春游', year: 2024, status: 'reclaimed', reason: null },
    { trip_id: 'f-cq-2024', title: '重庆', year: 2024, status: 'reclaimed', reason: null },
    { trip_id: 'f-hz-2025a', title: '杭州', year: 2025, status: 'reclaimed', reason: null },
    { trip_id: 'f-hz-2025b', title: '杭州', year: 2025, status: 'reclaimed', reason: null },
  ]);

  // 收回后的行状态
  const after = snapshot();
  const reclaimedIds = ['f-cd-2024', 'f-cq-2024', 'f-hz-2025a', 'f-hz-2025b'];
  for (const id of reclaimedIds) {
    const oldRow = before.get(id);
    const newRow = after.get(id);
    assert.equal(newRow.visibility, 'self', `${id} 应变 self`);
    assert.equal(newRow.rev, oldRow.rev + 1, `${id} rev 应 +1`);
    assert.equal(newRow.owner_id, a.id, `${id} owner 不变`);
    assert.notEqual(newRow.updated_at, fixedOld, `${id} updated_at 应刷新`);
    assert.match(newRow.updated_at, ISO_UTC);
    assert.ok(newRow.change_seq > oldRow.change_seq, `${id} change_seq 应递增`);
    assert.equal(newRow.deleted_at, null);
  }
  // 其余行程（self / 已删除 / 范围外 family / 他人 / legacy）逐字段不变
  for (const id of ['keep-self-2024', 'keep-2023', 'keep-deleted-2024', 'b-cd-2024', 'legacy-cd-2024']) {
    assert.deepEqual(after.get(id), before.get(id), `${id} 不应被收回改动`);
  }
  assert.equal(after.get('keep-self-2024').visibility, 'self');
  assert.equal(after.get('keep-deleted-2024').deleted_at, del.body?.row?.deleted_at ?? after.get('keep-deleted-2024').deleted_at);
  assert.equal(after.get('b-cd-2024').visibility, 'family');
  assert.equal(after.get('legacy-cd-2024').owner_id, null);
  assert.equal(after.get('legacy-cd-2024').visibility, 'family');

  // sync_counter 前进（4 次行程更新 + 1 次 perm version 更新或其他内部写入）
  assert.ok(syncCounter(db) > counterBefore);

  // 全员（含操作者甲本人）trips 权限版本 +1（1 → 2），updated_at 为 ISO UTC
  await expectAllVersions(ctx, 2, '收回 4 条行程');
  const va = await call(ctx.app, 'GET', '/api/perm-versions', a);
  assert.match(va.body.updated_at.trips, ISO_UTC);

  // 同行确认行原样保留（不删同行关系），但乙已看不到行程
  const partAfter = db.prepare(`SELECT trip_id, member_id, status, hidden, updated_at, deleted_at FROM trip_participants ORDER BY trip_id, member_id`).all();
  assert.deepEqual(partAfter, partBefore, '收回不应改动同行确认记录');
  assert.equal(partAfter.length, 2);
  // 回忆也保留
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM trip_memories WHERE deleted_at IS NULL').get().c, 2);

  // 乙：列表、增量拉取、单条均不再能看到被收回行程；仍能看到甲的 2023 家庭行程与 legacy 行
  const bListAfter = await call(ctx.app, 'GET', '/api/trips', b);
  assert.equal(bListAfter.status, 200);
  for (const id of reclaimedIds) {
    assert.ok(!bListAfter.body.rows.some((row: any) => row.id === id), `乙的 GET /api/trips 不应再包含 ${id}`);
    const single = await call(ctx.app, 'GET', `/api/trips/${id}`, b);
    assert.equal(single.status, 404, `乙的 GET /api/trips/${id} 应 404: ${JSON.stringify(single.body)}`);
  }
  assert.ok(bListAfter.body.rows.some((row: any) => row.id === 'keep-2023'), '范围外 family 行程仍对家人可见');
  assert.ok(bListAfter.body.rows.some((row: any) => row.id === 'legacy-cd-2024'), 'legacy 家庭历史仍对家人可见');
  assert.ok(!bListAfter.body.rows.some((row: any) => row.id === 'keep-self-2024'), '甲的 self 行程对乙不可见');
  const bPullAfter = await call(ctx.app, 'GET', '/api/trips?after_seq=0&limit=1000', b);
  assert.equal(bPullAfter.status, 200, JSON.stringify(bPullAfter.body));
  for (const id of reclaimedIds) {
    assert.ok(!bPullAfter.body.rows.some((row: any) => row.id === id), `乙的增量拉取（sync 拉取）不应再包含 ${id}`);
  }
  // 同行的乙不能通过重新写同行/回忆把行程“捞回来”
  const memAttack = await call(ctx.app, 'PUT', '/api/trip-memories', b, { id: 'mem-attack', trip_id: 'f-cd-2024', content: '越权' });
  assert.ok([403, 404].includes(memAttack.status), `乙对已收回行程写回忆应被拒: ${JSON.stringify(memAttack.body)}`);
  const partAttack = await call(ctx.app, 'PUT', '/api/trip-participants', b, { trip_id: 'f-cd-2024', member_id: b.id, status: 'confirmed', hidden: false });
  assert.ok([403, 404].includes(partAttack.status), `乙对已收回行程写同行应被拒: ${JSON.stringify(partAttack.body)}`);

  // 甲本人：仍能看到自己的全部未删行程（含已变 self 的 4 条）
  const aList = await call(ctx.app, 'GET', '/api/trips', a);
  assert.equal(aList.status, 200);
  for (const id of [...reclaimedIds, 'keep-self-2024', 'keep-2023', 'b-cd-2024', 'legacy-cd-2024']) {
    assert.ok(aList.body.rows.some((row: any) => row.id === id), `甲应仍能看到 ${id}`);
  }
  assert.ok(!aList.body.rows.some((row: any) => row.id === 'keep-deleted-2024'), '已删行程不在列表');
  // 甲仍能编辑自己的已收回行程（owner 可见）
  const editAfter = await putTrip(ctx, a, { id: 'f-cd-2024', notes: notesWithTitle('成都春游'), rev: before.get('f-cd-2024').rev + 1 });
  assert.equal(editAfter.status, 200, JSON.stringify(editAfter.body));

  // 收回后预览：无剩余命中
  const previewAfter = await reclaimPreview(ctx, a, { resource: 'trips', years: [2024, 2025] });
  assert.equal(previewAfter.body.eligible_count, 0);
  assert.equal(previewAfter.body.can_reclaim, false);
});

test('历史分享收回：operation_id 幂等（同请求原样返回、不再 bump/写入）、不同请求或不同成员复用 409 operation_conflict、参数校验', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;
  for (const [id, date] of [['i-1', '2024-01-05'], ['i-2', '2024-02-05'], ['i-3', '2025-03-05']] as Array<[string, string]>) {
    const r = await putTrip(ctx, a, { id, city_name: '苏州', province: '江苏', start_date: date, visibility: 'family' });
    assert.equal(r.status, 201, JSON.stringify(r.body));
  }
  // 乙自己的 2024 行程（用于“不同成员复用同一 operation_id”与“乙自己的幂等”）
  const bTrip = await putTrip(ctx, b, { id: 'ib-1', city_name: '扬州', province: '江苏', start_date: '2024-04-05', visibility: 'family' });
  assert.equal(bTrip.status, 201, JSON.stringify(bTrip.body));
  // 甲的偏好 version 先推进到 2
  await patchPrefs(ctx, a, { patch: { modules: { trips: { share_new: false } } } });
  await patchPrefs(ctx, a, { patch: { modules: { trips: { notify: false } } } });
  assert.equal((await getPrefs(ctx, a)).body.version, 2);
  await expectAllVersions(ctx, 0, '收回前');

  // 参数校验：全部 400 且不产生任何写入/不 bump
  const bads: Array<[unknown, string]> = [
    [{ resource: 'trips', years: [2024], operation_id: 'bad-1' }, 'validation_error'], // 缺 confirm
    [{ resource: 'trips', years: [2024], confirm: false, operation_id: 'bad-2' }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: 'true', operation_id: 'bad-3' }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: 1, operation_id: 'bad-4' }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: true }, 'validation_error'], // 缺 operation_id
    [{ resource: 'trips', years: [2024], confirm: true, operation_id: '' }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: true, operation_id: '   ' }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: true, operation_id: 12345 }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: true, operation_id: null }, 'validation_error'],
    [{ resource: 'trips', years: [2024], confirm: true, operation_id: 'x'.repeat(129) }, 'validation_error'],
    [{ resource: 'trips', years: [], confirm: true, operation_id: 'bad-5' }, 'validation_error'],
    [{ resource: 'trips', years: [1999], confirm: true, operation_id: 'bad-6' }, 'validation_error'],
    [{ resource: 'trips', years: [2101], confirm: true, operation_id: 'bad-7' }, 'validation_error'],
    [{ resource: 'trips', years: ['2024'], confirm: true, operation_id: 'bad-8' }, 'validation_error'],
    [{ resource: 'albums', years: [2024], confirm: true, operation_id: 'bad-9' }, 'unsupported_resource'],
    [{ resource: 'ledger', years: [2024], confirm: true, operation_id: 'bad-10' }, 'unsupported_resource'],
    [{ years: [2024], confirm: true, operation_id: 'bad-11' }, 'unsupported_resource'],
  ];
  const counter0 = syncCounter(db);
  for (const [body, code] of bads) {
    const r = await reclaim(ctx, a, body);
    assert.equal(r.status, 400, `应 400: ${JSON.stringify(body)} → ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, code, `错误码应为 ${code}: ${JSON.stringify(r.body)}`);
  }
  assert.equal(db.prepare('SELECT COUNT(*) AS c FROM sharing_operations').get().c, 0, '校验失败不应写入操作记录');
  assert.equal(db.prepare(`SELECT COUNT(*) AS c FROM trips WHERE visibility = 'family'`).get().c, 4, '校验失败不应改动任何行程');
  await expectAllVersions(ctx, 0, '校验失败后');
  assert.ok(syncCounter(db) >= counter0);

  // 正式第一次：收回 2024 的两条（i-1、i-2）
  const first = await reclaim(ctx, a, { resource: 'trips', years: [2024], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(first.status, 200, JSON.stringify(first.body));
  assert.equal(first.body.reclaimed_count, 2);
  assert.equal(first.body.skipped_count, 0);
  assert.equal(first.body.version, 2);
  assert.deepEqual(first.body.results.map((x: any) => x.trip_id), ['i-1', 'i-2']);
  await expectAllVersions(ctx, 1, '第一次收回');

  const snapshotTrips = () => db.prepare('SELECT id, visibility, rev, updated_at, change_seq, deleted_at FROM trips ORDER BY id').all();
  const snapshotOps = () => db.prepare('SELECT operation_id, member_id, resource, request_json, result_json, created_at FROM sharing_operations ORDER BY operation_id').all();
  const tripsAfterFirst = snapshotTrips();
  const opsAfterFirst = snapshotOps();
  const counterAfterFirst = syncCounter(db);
  assert.equal(opsAfterFirst.length, 1);

  // 重复请求（完全相同 body）→ 原样返回首次结果；不再 bump、不再改动、不新增操作记录
  const replay1 = await reclaim(ctx, a, { resource: 'trips', years: [2024], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(replay1.status, 200, JSON.stringify(replay1.body));
  assert.deepEqual(replay1.body, first.body, '重复调用应返回与首次完全相同的响应体');
  // 归一化后相同的请求（years 顺序/重复不同）也视为同一请求 → 同一份首次结果（years 仍是首次保存的 [2024]）
  const replay2 = await reclaim(ctx, a, { resource: 'trips', years: [2024, 2024], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(replay2.status, 200, JSON.stringify(replay2.body));
  assert.deepEqual(replay2.body, first.body);
  assert.deepEqual(snapshotTrips(), tripsAfterFirst, '幂等重放不应再改动任何行程');
  assert.deepEqual(snapshotOps(), opsAfterFirst, '幂等重放不应新增/改写操作记录');
  assert.equal(syncCounter(db), counterAfterFirst, '幂等重放不应有任何写入（sync_counter 不变）');
  await expectAllVersions(ctx, 1, '幂等重放后');

  // 不同请求体（years 不同）复用同一 operation_id → 409 operation_conflict；不写入、不 bump
  const conflictYears = await reclaim(ctx, a, { resource: 'trips', years: [2025], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(conflictYears.status, 409, JSON.stringify(conflictYears.body));
  assert.equal(conflictYears.body.error, 'operation_conflict');
  assert.equal(typeof conflictYears.body.message, 'string');
  assert.ok(!('results' in conflictYears.body), '冲突响应不应带任何行程明细');
  // 即使扩大年份集合（本会多收回 2025 的 i-3）也必须整体拒绝
  const conflictWider = await reclaim(ctx, a, { resource: 'trips', years: [2024, 2025], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(conflictWider.status, 409, JSON.stringify(conflictWider.body));
  assert.equal(conflictWider.body.error, 'operation_conflict');
  assert.equal(db.prepare(`SELECT visibility FROM trips WHERE id = 'i-3'`).get().visibility, 'family', '冲突请求不得部分执行');
  // 不同成员（乙）复用同一 operation_id → 409 operation_conflict
  const conflictMember = await reclaim(ctx, b, { resource: 'trips', years: [2024], confirm: true, operation_id: 'op-reclaim-2024' });
  assert.equal(conflictMember.status, 409, JSON.stringify(conflictMember.body));
  assert.equal(conflictMember.body.error, 'operation_conflict');
  assert.equal(db.prepare(`SELECT visibility FROM trips WHERE id = 'ib-1'`).get().visibility, 'family', '冲突请求不得改动其他成员的行程');
  assert.deepEqual(snapshotTrips(), tripsAfterFirst);
  assert.deepEqual(snapshotOps(), opsAfterFirst);
  await expectAllVersions(ctx, 1, '冲突请求后');

  // 新 operation_id 再次收回同一范围 → 200，无命中可收回（幂等空操作），不 bump、不写 trips
  const again = await reclaim(ctx, a, { resource: 'trips', years: [2024], confirm: true, operation_id: 'op-reclaim-2024-again' });
  assert.equal(again.status, 200, JSON.stringify(again.body));
  assert.equal(again.body.operation_id, 'op-reclaim-2024-again');
  assert.equal(again.body.reclaimed_count, 0);
  assert.equal(again.body.skipped_count, 0);
  assert.deepEqual(again.body.results, []);
  assert.equal(again.body.version, 2);
  assert.deepEqual(snapshotTrips(), tripsAfterFirst, '无命中的收回不应改动行程');
  await expectAllVersions(ctx, 1, '无命中的收回');

  // 乙用自己的 operation_id（且从未改过偏好 → version 0）收回自己的 2024 行程 → 成功，全员再 +1
  const bReclaim = await reclaim(ctx, b, { resource: 'trips', years: [2024], confirm: true, operation_id: 'op-b-2024' });
  assert.equal(bReclaim.status, 200, JSON.stringify(bReclaim.body));
  assert.equal(bReclaim.body.version, 0, '乙从未改偏好 → version 0');
  assert.equal(bReclaim.body.reclaimed_count, 1);
  assert.deepEqual(bReclaim.body.results, [{ trip_id: 'ib-1', title: '扬州', year: 2024, status: 'reclaimed', reason: null }]);
  assert.equal(db.prepare(`SELECT visibility FROM trips WHERE id = 'ib-1'`).get().visibility, 'self');
  assert.equal(db.prepare(`SELECT visibility FROM trips WHERE id = 'i-3'`).get().visibility, 'family', '乙的收回不影响甲的行程');
  await expectAllVersions(ctx, 2, '乙收回自己的行程');

  // operation_id 恰为 128 字符合法（trim 后作为幂等键）；前后空白被去除
  const id128 = 'o'.repeat(128);
  const edge = await reclaim(ctx, a, { resource: 'trips', years: [2030], confirm: true, operation_id: `  ${id128}  ` });
  assert.equal(edge.status, 200, JSON.stringify(edge.body));
  assert.equal(edge.body.operation_id, id128);
  assert.equal(edge.body.reclaimed_count, 0);
  // 带首尾空白的同一 op 与不带空白视为同一 operation_id
  const edgeReplay = await reclaim(ctx, a, { resource: 'trips', years: [2030], confirm: true, operation_id: id128 });
  assert.equal(edgeReplay.status, 200, JSON.stringify(edgeReplay.body));
  assert.deepEqual(edgeReplay.body, edge.body);
});

// ---------------------------------------------------------------------------
// 6) 管理员家庭账单（只读、仅主动共享）
// ---------------------------------------------------------------------------
test('管理员家庭账单：默认新交易私有不出现、共享后出现且无 note、非 admin 403、preview 差值正确、共享开关仅 owner 可改', async () => {
  const ctx = await setup();
  const { db, a, b, c, admin } = ctx;

  const txn = async (who: Member, id: string, body: Record<string, unknown>): Promise<void> => {
    const r = await putTxn(ctx, who, { id, ...body });
    assert.equal(r.status, 201, `创建交易 ${id} 失败: ${JSON.stringify(r.body)}`);
  };
  // 甲：私有（默认，不带 is_shared）；共享支出（is_shared=true）；共享收入（is_shared=1）；待确认共享；已删共享；已删私有
  await txn(a, 'a-priv', { amount: 100, type: 'expense', category: '餐饮', occurred_at: '2026-12-01T10:00:00.000Z', note: '私人备注-甲' });
  await txn(a, 'a-shared', { amount: 50, type: 'expense', category: '交通', occurred_at: '2026-12-03T10:00:00.000Z', note: '共享备注-甲', is_shared: true, confirm_status: 'confirmed' });
  await txn(a, 'a-inc-shared', { amount: 200, type: 'income', category: '奖金', occurred_at: '2026-12-02T10:00:00.000Z', note: '奖金备注-甲', is_shared: 1 });
  await txn(a, 'a-pending-shared', { amount: 30, type: 'expense', occurred_at: '2026-12-06T10:00:00.000Z', note: '待确认备注', is_shared: true, confirm_status: 'pending' });
  await txn(a, 'a-deleted-shared', { amount: 20, type: 'expense', occurred_at: '2026-12-07T10:00:00.000Z', note: '已删共享备注', is_shared: true });
  await txn(a, 'a-deleted-priv', { amount: 10, type: 'expense', occurred_at: '2026-12-08T10:00:00.000Z', note: '已删私有备注' });
  for (const id of ['a-deleted-shared', 'a-deleted-priv']) {
    const d = await call(ctx.app, 'DELETE', `/api/transactions/${id}`, a);
    assert.equal(d.status, 200, `删除交易 ${id} 失败: ${JSON.stringify(d.body)}`);
  }
  // 乙：私有；通过 PATCH /sharing 显式共享支出
  await txn(b, 'b-priv', { amount: 70, type: 'expense', category: '娱乐', occurred_at: '2026-12-04T10:00:00.000Z', note: '乙私密备注' });
  await txn(b, 'b-shared', { amount: 40, type: 'expense', category: '购物', occurred_at: '2026-12-05T10:00:00.000Z', note: '乙共享备注' });

  // 新记录默认私有（is_shared = 0）
  const privRow = db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get();
  assert.equal(privRow.is_shared, 0, '新交易默认 is_shared=0');
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-shared'`).get().is_shared, 1, 'PUT is_shared=true → 1');
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-inc-shared'`).get().is_shared, 1, 'PUT is_shared=1 → 1');

  // —— 共享开关：仅 owner 本人可改 ——
  // 非 owner（乙）改甲的私有交易 → 403，is_shared 不变
  const byOther = await patchTxnSharing(ctx, b, 'a-priv', { shared: true });
  assert.equal(byOther.status, 403, JSON.stringify(byOther.body));
  assert.equal(byOther.body.error, 'forbidden');
  // 管理员也不能代改他人交易 → 403
  const byAdmin = await patchTxnSharing(ctx, admin, 'b-priv', { shared: true });
  assert.equal(byAdmin.status, 403, JSON.stringify(byAdmin.body));
  assert.equal(byAdmin.body.error, 'forbidden');
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get().is_shared, 0);
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'b-priv'`).get().is_shared, 0);
  // 不存在 / 已删除 → 404
  const missing = await patchTxnSharing(ctx, a, 'no-such-txn', { shared: true });
  assert.equal(missing.status, 404, JSON.stringify(missing.body));
  assert.equal(missing.body.error, 'not_found');
  const deleted = await patchTxnSharing(ctx, a, 'a-deleted-priv', { shared: true });
  assert.equal(deleted.status, 404, JSON.stringify(deleted.body));
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-deleted-priv'`).get().is_shared, 0, '已删交易不可共享');
  // 非法入参 → 400 validation_error
  for (const bad of [{ shared: 'yes' }, { shared: 1 }, { shared: null }, {}, { shared: true, extra: 1 as any } as any]) {
    if (bad.shared === true) continue; // 带未知字段的合法体不在非法之列
    const r = await patchTxnSharing(ctx, a, 'a-priv', bad);
    assert.equal(r.status, 400, `应 400: ${JSON.stringify(bad)} → ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'validation_error');
  }
  // 未登录 → 401
  assert.equal((await patchTxnSharing(ctx, null, 'a-priv', { shared: true })).status, 401);
  // 通用 PUT 的 is_shared 类型校验：仅布尔或 0/1
  for (const badShared of ['yes', 2, -1, null, {}, []]) {
    const r = await putTxn(ctx, a, { id: 'bad-shared', amount: 5, type: 'expense', occurred_at: '2026-12-09T10:00:00.000Z', is_shared: badShared });
    assert.equal(r.status, 400, `is_shared=${JSON.stringify(badShared)} 应 400: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'invalid');
  }
  assert.equal(db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE id = 'bad-shared'`).get().c, 0);

  // owner 本人通过 PATCH 共享乙的 b-shared
  const sharedOk = await patchTxnSharing(ctx, b, 'b-shared', { shared: true });
  assert.equal(sharedOk.status, 200, JSON.stringify(sharedOk.body));
  assert.equal(sharedOk.body.id, 'b-shared');
  assert.equal(sharedOk.body.is_shared, 1);
  assert.equal(sharedOk.body.shared, true);
  assert.match(sharedOk.body.updated_at, ISO_UTC);

  // —— 普通成员无权访问家庭账单与预览 ——
  for (const who of [a, b, c]) {
    const r = await call(ctx.app, 'GET', '/api/admin/family-transactions', who);
    assert.equal(r.status, 403, `普通成员访问家庭账单应 403: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, 'forbidden');
    const p = await call(ctx.app, 'GET', '/api/admin/family-transactions/preview', who);
    assert.equal(p.status, 403, `普通成员访问家庭账单预览应 403: ${JSON.stringify(p.body)}`);
    assert.equal(p.body.error, 'forbidden');
  }
  assert.equal((await call(ctx.app, 'GET', '/api/admin/family-transactions', null)).status, 401);
  assert.equal((await call(ctx.app, 'GET', '/api/admin/family-transactions/preview', null)).status, 401);

  // —— 管理员家庭账单（只读、仅共享）——
  const r = await call(ctx.app, 'GET', '/api/admin/family-transactions', admin);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(Object.keys(r.body).sort(), ['by_member', 'excluded_private_count', 'rows', 'shared_only', 'total_expense', 'total_income']);
  assert.equal(r.body.shared_only, true);
  // 共享交易：a-shared 50 支出、a-inc-shared 200 收入、b-shared 40 支出 → 支出 90、收入 200
  assert.equal(r.body.total_expense, 90);
  assert.equal(r.body.total_income, 200);
  // 私有且未删已确认：a-priv、b-priv → 2（待确认/已删除不计）
  assert.equal(r.body.excluded_private_count, 2);

  // rows：只含共享交易，occurred_at DESC；字段仅 id/owner_id/owner_name/amount/type/category/occurred_at（绝不含 note）
  assert.deepEqual(r.body.rows.map((row: any) => row.id), ['b-shared', 'a-shared', 'a-inc-shared']);
  for (const row of r.body.rows) {
    assert.deepEqual(Object.keys(row).sort(), ['amount', 'category', 'id', 'occurred_at', 'owner_id', 'owner_name', 'type']);
    assert.ok(!('note' in row), 'rows 不得包含 note');
  }
  assert.deepEqual(r.body.rows[0], { id: 'b-shared', owner_id: b.id, owner_name: '乙', amount: 40, type: 'expense', category: '购物', occurred_at: '2026-12-05T10:00:00.000Z' });
  assert.deepEqual(r.body.rows[1], { id: 'a-shared', owner_id: a.id, owner_name: '甲', amount: 50, type: 'expense', category: '交通', occurred_at: '2026-12-03T10:00:00.000Z' });
  assert.deepEqual(r.body.rows[2], { id: 'a-inc-shared', owner_id: a.id, owner_name: '甲', amount: 200, type: 'income', category: '奖金', occurred_at: '2026-12-02T10:00:00.000Z' });

  // by_member：所有未删除成员都有行；只统计共享交易，无共享的成员全 0
  assert.equal(r.body.by_member.length, 4);
  const byId: Record<string, any> = {};
  for (const row of r.body.by_member) {
    assert.deepEqual(Object.keys(row).sort(), ['count', 'expense', 'income', 'member_id', 'member_name']);
    byId[row.member_id] = row;
  }
  assert.deepEqual(byId[a.id], { member_id: a.id, member_name: '甲', expense: 50, income: 200, count: 2 });
  assert.deepEqual(byId[b.id], { member_id: b.id, member_name: '乙', expense: 40, income: 0, count: 1 });
  assert.deepEqual(byId[admin.id], { member_id: admin.id, member_name: admin.name, expense: 0, income: 0, count: 0 });
  assert.deepEqual(byId[c.id], { member_id: c.id, member_name: '丙', expense: 0, income: 0, count: 0 });

  // 隐私边界：响应里不得出现任何私有交易的 id / 备注 / 分类；共享交易的备注同样不带出
  const raw = JSON.stringify(r.body);
  for (const secret of ['a-priv', 'b-priv', 'a-pending-shared', 'a-deleted-shared', 'a-deleted-priv', '私人备注-甲', '乙私密备注', '共享备注-甲', '奖金备注-甲', '待确认备注', '已删共享备注', '已删私有备注', '餐饮', '娱乐']) {
    assert.ok(!raw.includes(secret), `家庭账单响应不应泄露「${secret}」`);
  }
  assert.ok(!raw.includes('"note"'));

  // —— 改造前后差异预览（仅汇总数字，不含任何明细）——
  const preview = await call(ctx.app, 'GET', '/api/admin/family-transactions/preview', admin);
  assert.equal(preview.status, 200, JSON.stringify(preview.body));
  assert.deepEqual(Object.keys(preview.body).sort(), ['difference', 'legacy', 'shared_only']);
  // legacy：未删且已确认的全部交易 a-priv 100 + a-shared 50 + a-inc-shared 200 + b-priv 70 + b-shared 40 = 5 条，支出 260，收入 200
  assert.deepEqual(preview.body.legacy, { count: 5, total_expense: 260, total_income: 200 });
  assert.deepEqual(preview.body.shared_only, { count: 3, total_expense: 90, total_income: 200 });
  assert.deepEqual(preview.body.difference, { count: 2, total_expense: 170, total_income: 0 });
  for (const key of ['legacy', 'shared_only', 'difference']) {
    assert.deepEqual(Object.keys(preview.body[key]).sort(), ['count', 'total_expense', 'total_income']);
  }
  const previewRaw = JSON.stringify(preview.body);
  for (const secret of ['a-priv', 'b-priv', '私人备注', '乙私密', '甲', '乙', '丙', '餐饮', '娱乐', 'rows', 'by_member', a.id, b.id]) {
    assert.ok(!previewRaw.includes(secret), `preview 不应包含明细「${secret}」`);
  }

  // —— owner 本人 PATCH 关闭/开启共享后，家庭账单实时变化 ——
  const sharePriv = await patchTxnSharing(ctx, a, 'a-priv', { shared: true });
  assert.equal(sharePriv.status, 200, JSON.stringify(sharePriv.body));
  assert.equal(sharePriv.body.is_shared, 1);
  const r2 = await call(ctx.app, 'GET', '/api/admin/family-transactions', admin);
  assert.equal(r2.body.total_expense, 190);
  assert.equal(r2.body.total_income, 200);
  assert.equal(r2.body.excluded_private_count, 1);
  assert.deepEqual(r2.body.rows.map((row: any) => row.id), ['b-shared', 'a-shared', 'a-inc-shared', 'a-priv']);
  assert.ok(r2.body.rows.some((row: any) => row.id === 'a-priv' && row.category === '餐饮' && !('note' in row)), '共享后出现但仍不带 note');
  assert.deepEqual(r2.body.by_member.find((row: any) => row.member_id === a.id), { member_id: a.id, member_name: '甲', expense: 150, income: 200, count: 3 });
  const p2 = await call(ctx.app, 'GET', '/api/admin/family-transactions/preview', admin);
  assert.deepEqual(p2.body.legacy, { count: 5, total_expense: 260, total_income: 200 });
  assert.deepEqual(p2.body.shared_only, { count: 4, total_expense: 190, total_income: 200 });
  assert.deepEqual(p2.body.difference, { count: 1, total_expense: 70, total_income: 0 });

  // 关闭共享 → 回到只读共享视图（恢复私有）
  const unshare = await patchTxnSharing(ctx, a, 'a-priv', { shared: false });
  assert.equal(unshare.status, 200, JSON.stringify(unshare.body));
  assert.equal(unshare.body.is_shared, 0);
  assert.equal(unshare.body.shared, false);
  const r3 = await call(ctx.app, 'GET', '/api/admin/family-transactions', admin);
  assert.equal(r3.body.total_expense, 90);
  assert.equal(r3.body.excluded_private_count, 2);
  assert.ok(!r3.body.rows.some((row: any) => row.id === 'a-priv'));
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get().is_shared, 0);

  // 通用 PUT 更新路径也支持 is_shared（布尔/0/1）切换，且非 owner 不能改他人交易的共享状态
  const viaPut = await putTxn(ctx, a, { id: 'a-priv', is_shared: true });
  assert.equal(viaPut.status, 200, JSON.stringify(viaPut.body));
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get().is_shared, 1);
  const r4 = await call(ctx.app, 'GET', '/api/admin/family-transactions', admin);
  assert.equal(r4.body.total_expense, 190);
  const viaPutOff = await putTxn(ctx, a, { id: 'a-priv', is_shared: 0 });
  assert.equal(viaPutOff.status, 200, JSON.stringify(viaPutOff.body));
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get().is_shared, 0);
  const otherPut = await putTxn(ctx, b, { id: 'a-priv', is_shared: true });
  assert.ok([403, 404].includes(otherPut.status), `乙不应能改甲的私有交易: ${JSON.stringify(otherPut.body)}`);
  assert.equal(db.prepare(`SELECT is_shared FROM transactions WHERE id = 'a-priv'`).get().is_shared, 0);

  // 无任何共享交易的成员口径：丙的视图外交易不存在；把乙的 b-shared 关掉后乙也全 0
  const bOff = await patchTxnSharing(ctx, b, 'b-shared', { shared: false });
  assert.equal(bOff.status, 200, JSON.stringify(bOff.body));
  const r5 = await call(ctx.app, 'GET', '/api/admin/family-transactions', admin);
  assert.deepEqual(r5.body.by_member.find((row: any) => row.member_id === b.id), { member_id: b.id, member_name: '乙', expense: 0, income: 0, count: 0 });
  assert.equal(r5.body.total_expense, 50);
  assert.equal(r5.body.excluded_private_count, 3);
  assert.deepEqual(r5.body.rows.map((row: any) => row.id), ['a-shared', 'a-inc-shared']);
});

// ---------------------------------------------------------------------------
// 7) 旧库迁移兼容
// ---------------------------------------------------------------------------
test('旧库迁移：transactions 缺 is_shared 时启动自动补列（ALTER 与 v1.6 重建两条路径）、数据保留且默认 0、重复启动幂等', async () => {
  const ctx = await setup();
  const { db, a } = ctx;
  const ts = '2026-11-01T00:00:00.000Z';
  const created = await putTxn(ctx, a, { id: 'old-txn', amount: 12.5, type: 'expense', occurred_at: ts, note: '旧库交易', category: '餐饮', is_shared: true });
  assert.equal(created.status, 201, JSON.stringify(created.body));

  // 模拟 v1.6 旧库：transactions 有全部 v1.6 列（kind 等），但没有 is_shared
  db.exec(`
    CREATE TABLE transactions_old (
      id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, amount REAL NOT NULL, type TEXT NOT NULL,
      category TEXT, trip_id TEXT, source TEXT NOT NULL DEFAULT 'manual', dedup_hash TEXT,
      confirm_status TEXT NOT NULL DEFAULT 'confirmed', note TEXT, split_json TEXT,
      kind TEXT NOT NULL DEFAULT 'payment', counterparty TEXT, related_txn_no TEXT,
      occurred_at TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT,
      change_seq INTEGER NOT NULL DEFAULT 0
    );
    INSERT INTO transactions_old (id, owner_id, amount, type, category, source, confirm_status, note, kind, occurred_at, created_at, updated_at, change_seq)
      SELECT id, owner_id, amount, type, category, source, confirm_status, note, kind, occurred_at, created_at, updated_at, change_seq FROM transactions;
    DROP TABLE transactions;
    ALTER TABLE transactions_old RENAME TO transactions;
  `);
  let cols = (db.prepare('PRAGMA table_info(transactions)').all() as Array<{ name: string }>).map((c) => c.name);
  assert.ok(!cols.includes('is_shared'), '前置条件：模拟旧库暂无 is_shared');

  // 重启（closeDb → getDb 重新跑幂等迁移）→ ALTER TABLE 补列
  closeDb();
  const db2 = getDb();
  cols = (db2.prepare('PRAGMA table_info(transactions)').all() as Array<{ name: string }>).map((c) => c.name);
  assert.ok(cols.includes('is_shared'), '旧库启动后应自动补 is_shared 列');
  const preserved = db2.prepare(`SELECT id, amount, note, category, confirm_status, is_shared FROM transactions WHERE id = 'old-txn'`).get();
  assert.deepEqual(preserved, { id: 'old-txn', amount: 12.5, note: '旧库交易', category: '餐饮', confirm_status: 'confirmed', is_shared: 0 }, '既有交易保留，新列默认 0（私有）');
  // 新列默认 0 且约束生效
  db2.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES ('new-after-alter', ?, 3, 'expense', ?, ?, ?)`,
  ).run(a.id, ts, ts, ts);
  assert.equal(db2.prepare(`SELECT is_shared FROM transactions WHERE id = 'new-after-alter'`).get().is_shared, 0);
  assert.throws(() => db2.prepare(`UPDATE transactions SET is_shared = 2 WHERE id = 'new-after-alter'`).run(), /CHECK/i);
  // 新表存在
  assert.ok(db2.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'member_sharing_prefs'`).get());
  assert.ok(db2.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sharing_operations'`).get());

  // 再次重启：幂等（不报 duplicate column / table exists）
  closeDb();
  const db3 = getDb();
  assert.equal(db3.prepare(`SELECT COUNT(*) AS c FROM transactions`).get().c, 2);
  // 变更触发器恢复：更新后 change_seq 自增
  const csBefore = db3.prepare(`SELECT change_seq FROM transactions WHERE id = 'old-txn'`).get().change_seq;
  db3.prepare(`UPDATE transactions SET is_shared = 1 WHERE id = 'old-txn'`).run();
  const csAfter = db3.prepare(`SELECT change_seq FROM transactions WHERE id = 'old-txn'`).get().change_seq;
  assert.ok(csAfter > csBefore, '重启后 change_seq 触发器应仍生效');

  // 模拟更老的 v1.5 库：transactions 缺少 v1.6 列（split_json/kind/counterparty/related_txn_no）且缺 is_shared → 走重建路径
  db3.exec(`
    CREATE TABLE transactions_ancient (
      id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, amount REAL NOT NULL, type TEXT NOT NULL,
      category TEXT, trip_id TEXT, source TEXT NOT NULL DEFAULT 'manual', dedup_hash TEXT,
      confirm_status TEXT NOT NULL DEFAULT 'confirmed', note TEXT,
      occurred_at TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT,
      change_seq INTEGER NOT NULL DEFAULT 0
    );
    INSERT INTO transactions_ancient (id, owner_id, amount, type, category, occurred_at, created_at, updated_at, change_seq)
      VALUES ('ancient-txn', '${a.id}', 8.8, 'expense', '旧分类', '${ts}', '${ts}', '${ts}', 0);
    DROP TABLE transactions;
    ALTER TABLE transactions_ancient RENAME TO transactions;
  `);
  closeDb();
  const db4 = getDb();
  cols = (db4.prepare('PRAGMA table_info(transactions)').all() as Array<{ name: string }>).map((c) => c.name);
  for (const col of ['is_shared', 'split_json', 'kind', 'counterparty', 'related_txn_no']) {
    assert.ok(cols.includes(col), `v1.5 旧库重建后应包含 ${col}`);
  }
  const ancient = db4.prepare(`SELECT id, amount, note, is_shared, kind FROM transactions WHERE id = 'ancient-txn'`).get();
  assert.deepEqual(ancient, { id: 'ancient-txn', amount: 8.8, note: null, is_shared: 0, kind: 'payment' });
  // 重建后新列约束/索引可用
  db4.prepare(`UPDATE transactions SET is_shared = 1 WHERE id = 'ancient-txn'`).run();
  assert.equal(db4.prepare(`SELECT is_shared FROM transactions WHERE id = 'ancient-txn'`).get().is_shared, 1);
});
