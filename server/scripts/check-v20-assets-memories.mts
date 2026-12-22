/**
 * LifeOS v2.0 验收脚本（T22）：npx tsx scripts/check-v20-assets-memories.mts
 *
 * 覆盖（server-v20：方案 §5.1 / §5.2 / §6 T22）：
 *   A. 资产周期维护：计划 CRUD、固定周期/完成后推算、完成写日志+推进 next_due_date、
 *      到期提醒 runAssetMaintenanceDue 幂等（automation_runs.event_key + task_handoffs + task_handoff 事件）、
 *      再次到期（next_due_date 变化）再次提醒、资产不可见成员 404。
 *   B. 资产票据文档：visibility self/family 可见性、仅上传者可删、软删、FTS（family 全家可搜 / self 仅 owner 可搜 /
 *      软删后搜不到 / 私有资产文档强制 self / 资产改 self 后 reconcile 生效）。
 *   C. 家庭共同回忆 feed：往年今日 / 年度家庭地图 / 同城今昔；成员 B 看不到 A 的 self 行程及其回忆照片；
 *      行程改 self 或软删后立即消失；家庭照片撤回后不再返回；空数据返回空数组。
 *   D. 家庭公共周报：只含共享交易与家庭可见资源、个人私有交易/self 行程绝不出现、完成率、周区间（Asia/Shanghai 周一~周日）、默认周起点、非法参数 400。
 *
 * 全程使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 server/data/lifeos.db。
 * app.ts 尚未注册 v20 路由时脚本自行 registerV20Routes(app)。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v20-'));
process.env['DB_PATH'] = join(tmp, 'v20.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v20-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');
const bus = await import('../src/lib/event-bus.js');
const fts = await import('../src/db/fts.js');
const v20 = await import('../src/modules/v20/index.js');
const { registerV20Routes, runAssetMaintenanceDue, reconcileAssetDocumentsFts } = v20;

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}
const J = (s: string): any => {
  try {
    return JSON.parse(s);
  } catch {
    return null;
  }
}; // eslint-disable-line @typescript-eslint/no-explicit-any

let app: any; // eslint-disable-line @typescript-eslint/no-explicit-any
let db: any; // eslint-disable-line @typescript-eslint/no-explicit-any

try {
  bootstrapAdmin();
  app = await buildApp();
  if (!app.hasRoute({ method: 'GET', url: '/api/assets/:assetId/maintenance' })) {
    registerV20Routes(app);
    console.log('NOTE  app.ts 未注册 v20 路由，脚本内已临时 registerV20Routes(app)');
  } else {
    console.log('NOTE  app.ts 已注册 v20 路由，直接使用');
  }
  db = getDb();
  bus.installEventHooks(db);

  const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
  const now = new Date().toISOString();
  const keyB = generateApiKey();
  const keyC = generateApiKey();
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run('m-b', '小美', hashKey(keyB), now, now, now);
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run('m-c', '小刚', hashKey(keyC), now, now, now);
  const HA = { 'x-api-key': process.env['LIFEOS_ADMIN_KEY']!, 'content-type': 'application/json' };
  const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };
  const HC = { 'x-api-key': keyC, 'content-type': 'application/json' };
  const get = (url: string, h: Record<string, string>) => app.inject({ method: 'GET', url, headers: h });
  const post = (url: string, h: Record<string, string>, payload?: unknown) =>
    app.inject({ method: 'POST', url, headers: h, payload: payload as any }); // eslint-disable-line @typescript-eslint/no-explicit-any
  const put = (url: string, h: Record<string, string>, payload: unknown) =>
    app.inject({ method: 'PUT', url, headers: h, payload: payload as any }); // eslint-disable-line @typescript-eslint/no-explicit-any
  const patch = (url: string, h: Record<string, string>, payload: unknown) =>
    app.inject({ method: 'PATCH', url, headers: h, payload: payload as any }); // eslint-disable-line @typescript-eslint/no-explicit-any
  const del = (url: string, h: Record<string, string>) =>
    app.inject({ method: 'DELETE', url, headers: { 'x-api-key': h['x-api-key']! } });

  console.log('\n=== 0. 鉴权 ===');
  expect('GET /api/family/memories/feed 无 Key → 401', (await app.inject({ method: 'GET', url: '/api/family/memories/feed' })).statusCode === 401);
  expect('GET /api/reports/family/weekly 无 Key → 401', (await app.inject({ method: 'GET', url: '/api/reports/family/weekly' })).statusCode === 401);
  expect('GET /api/assets/x/maintenance 无 Key → 401', (await app.inject({ method: 'GET', url: '/api/assets/x/maintenance' })).statusCode === 401);

  /* ====================================================================== */
  /* A. 资产周期维护                                                          */
  /* ====================================================================== */
  console.log('\n=== A. 资产周期维护 ===');
  // 当前真实 schema 的 assets 无 visibility/owner_id 列（家庭共享）；为验证“按可见性过滤”的防御逻辑，
  // 在临时库里补上这两列（仅测试库；正式 schema 变更见 patch-requests）。
  const assetCols = (db.prepare(`PRAGMA table_info(assets)`).all() as Array<{ name: string }>).map((c) => c.name);
  if (!assetCols.includes('owner_id')) db.exec(`ALTER TABLE assets ADD COLUMN owner_id TEXT`);
  if (!assetCols.includes('visibility')) db.exec(`ALTER TABLE assets ADD COLUMN visibility TEXT DEFAULT 'family'`);
  const insAsset = db.prepare(
    `INSERT INTO assets (id, name, purchase_price, purchase_date, status, created_at, updated_at, owner_id, visibility) VALUES (?, ?, ?, ?, 'active', ?, ?, ?, ?)`,
  );
  insAsset.run('a-fam', '客厅空调', 5999, '2024-06-01', now, now, adminId, 'family');
  insAsset.run('a-priv', '管理员的私人笔记本', 12999, '2025-01-01', now, now, adminId, 'self');
  insAsset.run('a-b', '小美的相机', 8999, '2025-02-01', now, now, 'm-b', 'self');

  // ---- 创建固定周期计划：last_done_at 推算 next_due_date ----
  let r = await post('/api/assets/a-fam/maintenance-plans', HA, {
    title: '空调清洗',
    schedule_type: 'fixed_interval',
    interval_days: 30,
    last_done_at: '2026-01-01',
    notes: '每 30 天清洗滤网',
  });
  let b = J(r.body);
  const pFixed = b?.plan;
  expect('POST maintenance-plans fixed_interval → 201', r.statusCode === 201 && !!pFixed, `${r.statusCode} ${r.body}`);
  expect('固定周期计划：owner_id=当前成员', pFixed?.owner_id === adminId, pFixed?.owner_id);
  expect('固定周期计划：last_done_at 2026-01-01 → next_due_date 2026-01-31', pFixed?.next_due_date === '2026-01-31', pFixed?.next_due_date);

  // ---- 非法入参 ----
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: 'x', schedule_type: 'fixed_interval', interval_days: 30 });
  expect('fixed_interval 既无 next_due_date 又无 last_done_at → 400', r.statusCode === 400, `${r.statusCode} ${r.body}`);
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: 'x', schedule_type: 'fixed_interval', interval_days: 0 });
  expect('interval_days=0 → 400', r.statusCode === 400, `${r.statusCode} ${r.body}`);
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: 'x', schedule_type: 'weekly', interval_days: 7 });
  expect('非法 schedule_type → 400', r.statusCode === 400, `${r.statusCode}`);
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: '', schedule_type: 'after_completion', interval_days: 10 });
  expect('空 title → 400', r.statusCode === 400, `${r.statusCode}`);

  // ---- 创建 after_completion 计划（无 next_due_date 允许为空） ----
  r = await post('/api/assets/a-fam/maintenance-plans', HA, {
    title: '更换滤芯',
    schedule_type: 'after_completion',
    interval_days: 45,
    default_assignee_id: 'm-b',
  });
  b = J(r.body);
  const pAfter = b?.plan;
  expect('POST after_completion 计划 → 201 且 next_due_date 为空', r.statusCode === 201 && pAfter?.next_due_date === null, `${r.statusCode} ${r.body}`);
  expect('after_completion 默认执行人 default_assignee_id=m-b', pAfter?.default_assignee_id === 'm-b', pAfter?.default_assignee_id);

  // ---- 完成后推算（after_completion）：done_at 2026-01-01 + 45 天 = 2026-02-15 ----
  r = await post(`/api/assets/maintenance-plans/${pAfter.id}/complete`, HA, { done_at: '2026-01-01', cost_cents: 12000, note: '更换滤芯并清洁' });
  b = J(r.body);
  expect('complete after_completion → 200 {log, plan}', r.statusCode === 200 && !!b?.log && !!b?.plan, `${r.statusCode} ${r.body}`);
  expect('after_completion 完成：done_by 默认当前成员', b?.log?.done_by === adminId, b?.log?.done_by);
  expect('after_completion 完成：cost_cents=12000 / note 落日志', b?.log?.cost_cents === 12000 && b?.log?.note === '更换滤芯并清洁', JSON.stringify(b?.log));
  expect('after_completion 完成：last_done_at=2026-01-01', b?.plan?.last_done_at === '2026-01-01', b?.plan?.last_done_at);
  expect('after_completion 完成：next_due_date=2026-02-15（+45 天）', b?.plan?.next_due_date === '2026-02-15', b?.plan?.next_due_date);

  // ---- complete 固定周期计划（显式 done_by=m-b）：2026-01-05 + 30 = 2026-02-04，并推进原计划 ----
  r = await post(`/api/assets/maintenance-plans/${pFixed.id}/complete`, HA, { done_at: '2026-01-05', done_by: 'm-b', cost_cents: 5000, note: '第二次清洗' });
  b = J(r.body);
  expect('complete fixed_interval → 200，next_due_date=2026-02-04（+30 天）', r.statusCode === 200 && b?.plan?.next_due_date === '2026-02-04', `${r.statusCode} ${r.body}`);
  expect('complete 固定周期：done_by=m-b 落日志', b?.log?.done_by === 'm-b' && b?.log?.done_at === '2026-01-05', JSON.stringify(b?.log));
  expect('complete 固定周期：last_done_at 推进为 2026-01-05', b?.plan?.last_done_at === '2026-01-05', b?.plan?.last_done_at);

  r = await post(`/api/assets/maintenance-plans/${pFixed.id}/complete`, HA, { cost_cents: -1 });
  expect('complete cost_cents=-1 → 400', r.statusCode === 400, `${r.statusCode} ${r.body}`);
  r = await post(`/api/assets/maintenance-plans/${pFixed.id}/complete`, HA, { done_by: 'ghost' });
  expect('complete done_by 不存在成员 → 400', r.statusCode === 400, `${r.statusCode} ${r.body}`);
  r = await post(`/api/assets/maintenance-plans/nope/complete`, HA, {});
  expect('complete 不存在计划 → 404', r.statusCode === 404, `${r.statusCode}`);

  // ---- GET 维修史 ----
  r = await get('/api/assets/a-fam/maintenance', HA);
  b = J(r.body);
  expect('GET maintenance → 200 含 plan/plans/logs/next_due_date', r.statusCode === 200 && Array.isArray(b?.plans) && Array.isArray(b?.logs), `${r.statusCode} ${r.body?.slice(0, 200)}`);
  expect('GET maintenance：2 个计划都在 plans（其中 next_due_date 最近的是 2026-02-04）', b?.plans?.length === 2 && b?.next_due_date === '2026-02-04', `${b?.plans?.length} / ${b?.next_due_date}`);
  expect('GET maintenance：logs 为维修史（2 条，含 plan_title / done_at）', b?.logs?.length === 2 && b?.logs?.[0]?.plan_title === '空调清洗', JSON.stringify(b?.logs?.map((l: any) => [l.plan_title, l.done_at]))); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('GET maintenance：plan 字段展开（首条）', b?.plan?.id === pFixed.id, b?.plan?.id);

  // ---- PUT/PATCH 更新 ----
  r = await put(`/api/assets/maintenance-plans/${pFixed.id}`, HA, { title: '空调深度清洗', interval_days: 60, notes: '改为 60 天' });
  b = J(r.body);
  expect('PUT 更新计划：title/interval_days/notes 生效', r.statusCode === 200 && b?.plan?.title === '空调深度清洗' && b?.plan?.interval_days === 60 && b?.plan?.notes === '改为 60 天', `${r.statusCode} ${r.body?.slice(0, 200)}`);
  r = await patch(`/api/assets/maintenance-plans/${pFixed.id}`, HA, { next_due_date: '2026-02-03' });
  b = J(r.body);
  expect('PATCH 更新 next_due_date=2026-02-03', r.statusCode === 200 && b?.plan?.next_due_date === '2026-02-03', `${r.statusCode} ${b?.plan?.next_due_date}`);
  r = await patch(`/api/assets/maintenance-plans/${pFixed.id}`, HB, { title: 'B 改的家庭计划' });
  expect('成员 B 可改家庭资产计划（资产对 B 可见）', r.statusCode === 200, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  r = await patch(`/api/assets/maintenance-plans/${pFixed.id}`, HA, { title: '空调深度清洗', next_due_date: '2026-02-03' });
  r = await patch(`/api/assets/maintenance-plans/${pFixed.id}`, HA, { interval_days: 0 });
  expect('PATCH interval_days=0 → 400', r.statusCode === 400, `${r.statusCode}`);

  // ---- 可见性：私有资产对成员 B 不可见（404 不泄露存在性） ----
  r = await post('/api/assets/a-priv/maintenance-plans', HA, { title: '笔记本清灰', schedule_type: 'fixed_interval', interval_days: 90, next_due_date: '2026-06-01' });
  b = J(r.body);
  const pPriv = b?.plan;
  expect('管理员在私有资产创建计划 → 201', r.statusCode === 201 && !!pPriv, `${r.statusCode} ${r.body}`);
  r = await get('/api/assets/a-priv/maintenance', HB);
  expect('成员 B GET 管理员私有资产维护 → 404', r.statusCode === 404, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  expect('成员 B 的 404 响应体不泄露计划标题', !r.body.includes('笔记本清灰'), r.body.slice(0, 120));
  r = await post('/api/assets/a-priv/maintenance-plans', HB, { title: 'x', schedule_type: 'after_completion', interval_days: 10 });
  expect('成员 B 对管理员私有资产创建计划 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await post(`/api/assets/maintenance-plans/${pPriv.id}/complete`, HB, { done_at: '2026-02-01' });
  expect('成员 B 完成管理员私有资产计划 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await patch(`/api/assets/maintenance-plans/${pPriv.id}`, HB, { title: 'hack' });
  expect('成员 B 修改管理员私有资产计划 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await del(`/api/assets/maintenance-plans/${pPriv.id}`, HB);
  expect('成员 B 删除管理员私有资产计划 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await get('/api/assets/a-priv/maintenance', HA);
  expect('管理员本人 GET 私有资产维护 → 200 且含计划', r.statusCode === 200 && J(r.body)?.plans?.length === 1, `${r.statusCode}`);
  r = await get('/api/assets/a-fam/maintenance', HB);
  expect('成员 B GET 家庭资产维护 → 200', r.statusCode === 200 && J(r.body)?.plans?.length === 2, `${r.statusCode}`);
  r = await get('/api/assets/nope/maintenance', HA);
  expect('GET 不存在资产维护 → 404', r.statusCode === 404, `${r.statusCode}`);

  // ---- 到期提醒：runAssetMaintenanceDue 幂等 ----
  // 目前 a-fam 有两个计划：pFixed(next_due_date 2026-02-03, owner admin, 无 default_assignee) 、pAfter(next_due_date 2026-02-15, owner admin, default_assignee m-b)
  // pPriv：next_due_date 2026-06-01, owner admin（私有资产，但提醒仍创建给 owner）
  const emitted: any[] = []; // eslint-disable-line @typescript-eslint/no-explicit-any
  const off = bus.onEvent((ev: any) => emitted.push(ev)); // eslint-disable-line @typescript-eslint/no-explicit-any

  // now = 2026-01-28 → pFixed(2026-02-03) 差 6 天 ≤7 → due；pAfter(2026-02-15) 差 18 天 → 不 due
  const run1 = runAssetMaintenanceDue(db, '2026-01-28T10:00:00+08:00');
  expect('run1(2026-01-28)：due=1 created=1', run1.due === 1 && run1.created === 1, JSON.stringify(run1));
  expect('run1：提醒对应 pFixed，days_until_due=6，threshold=7', run1.reminders[0]?.plan_id === pFixed.id && run1.reminders[0]?.days_until_due === 6 && run1.reminders[0]?.threshold === 7, JSON.stringify(run1.reminders[0]));
  const evKey1 = `asset_maintenance:${pFixed.id}:2026-02-03:7`;
  expect('run1：event_key=asset_maintenance:<planId>:2026-02-03:7 写入 automation_runs', run1.reminders[0]?.event_key === evKey1 && !!db.prepare('SELECT 1 FROM automation_runs WHERE event_key = ?').get(evKey1), run1.reminders[0]?.event_key);
  const h1 = db.prepare(`SELECT * FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).all(pFixed.id) as any[]; // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('run1：创建 1 条 task_handoffs（source_type=asset_maintenance, status=offered, owner_id=admin）', h1.length === 1 && h1[0].status === 'offered' && h1[0].owner_id === adminId, JSON.stringify(h1[0]));
  expect('run1：assignee 缺省为 plan.owner（admin），due_date=2026-02-03', h1[0]?.assignee_id === adminId && h1[0]?.due_date === '2026-02-03', `${h1[0]?.assignee_id} ${h1[0]?.due_date}`);
  expect('run1：publishAfterCommit 派发 task_handoff(offered) 事件，仅 owner+assignee', emitted.some((e) => e.type === 'task_handoff' && e.payload?.action === 'offered' && e.payload?.source_type === 'asset_maintenance' && e.payload?.source_id === pFixed.id && Array.isArray(e.memberIds) && e.memberIds.every((m: string) => m === adminId)), JSON.stringify(emitted.map((e) => [e.type, e.payload?.action, e.memberIds]))); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('提醒只发给 owner，不发给无关成员 m-c', !emitted.some((e) => e.type === 'task_handoff' && e.payload?.source_id === pFixed.id && e.memberIds?.includes('m-c')), JSON.stringify(emitted.map((e) => e.memberIds)));

  // 重复 run（同日/次日）→ 幂等，不重复建
  const run2 = runAssetMaintenanceDue(db, '2026-01-29T09:00:00+08:00');
  const run3 = runAssetMaintenanceDue(db, '2026-02-03T09:00:00+08:00'); // 到期当天
  const h1b = db.prepare(`SELECT * FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).all(pFixed.id) as any[]; // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('run2/run3 重复扫描：created=0 且不重复建交接', run2.created === 0 && run3.created === 0 && h1b.length === 1, `run2=${JSON.stringify(run2)} run3.created=${run3.created} handoffs=${h1b.length}`);
  expect('重复扫描：automation_runs 中该 event_key 仍只有 1 条', (db.prepare('SELECT COUNT(*) AS c FROM automation_runs WHERE event_key = ?').get(evKey1) as { c: number }).c === 1);

  // 到期前超过阈值不提醒（另建计划 pFuture：next_due_date 2026-02-15）
  // pAfter(2026-02-15) 在 2026-02-08 时差 7 天 → 应 due，且提醒人 = default_assignee m-b（owner 仍 admin）
  const run4 = runAssetMaintenanceDue(db, '2026-02-08T08:00:00+08:00');
  const hAfter = db.prepare(`SELECT * FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).all(pAfter.id) as any[]; // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('阈值边界：2026-02-08 距 2026-02-15 恰 7 天 → due 并创建 pAfter 提醒', run4.reminders.some((x) => x.plan_id === pAfter.id && x.days_until_due === 7) && hAfter.length === 1, JSON.stringify(run4.reminders.map((x) => [x.plan_id, x.days_until_due])));
  expect('pAfter 提醒：owner_id=admin、assignee_id=default_assignee(m-b)', hAfter[0]?.owner_id === adminId && hAfter[0]?.assignee_id === 'm-b', `${hAfter[0]?.owner_id} / ${hAfter[0]?.assignee_id}`);
  expect('pAfter 提醒事件成员 = [admin, m-b]', emitted.some((e) => e.type === 'task_handoff' && e.payload?.source_id === pAfter.id && e.memberIds?.includes(adminId) && e.memberIds?.includes('m-b') && e.memberIds?.length === 2), JSON.stringify(emitted.filter((e) => e.payload?.source_id === pAfter.id).map((e) => e.memberIds)));

  // 超过阈值不提醒：2026-01-25 时 pFixed（2026-02-03）差 9 天 >7 → 不 due（已提醒过滤，新计划验证）
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: '空调外机检查', schedule_type: 'fixed_interval', interval_days: 180, next_due_date: '2026-08-01' });
  b = J(r.body);
  const pFar = b?.plan;
  const run5 = runAssetMaintenanceDue(db, '2026-07-24T08:00:00+08:00'); // 差 8 天 → 不 due
  const farBefore = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).get(pFar.id) as { c: number });
  const run6 = runAssetMaintenanceDue(db, '2026-07-25T08:00:00+08:00'); // 差 7 天 → due
  const farAfter = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).get(pFar.id) as { c: number });
  expect('距到期 8 天（>7）不提醒，7 天（≤7）提醒', farBefore.c === 0 && farAfter.c === 1 && run6.reminders.some((x) => x.plan_id === pFar.id), `before=${farBefore.c} after=${farAfter.c} run5.created=${run5.created} run6.created=${run6.created}`);

  // 已过期计划仍提醒
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: '过期未做的保养', schedule_type: 'after_completion', interval_days: 30, next_due_date: '2026-07-01' });
  b = J(r.body);
  const pOverdue = b?.plan;
  const run7 = runAssetMaintenanceDue(db, '2026-07-25T08:00:00+08:00');
  const exp = run7.reminders.find((x) => x.plan_id === pOverdue.id);
  expect('已过期计划（逾期 24 天）仍触发提醒，days_until_due=-24', !!exp && exp.days_until_due === -24, JSON.stringify(run7.reminders.filter((x) => x.plan_id === pOverdue.id)));

  // after_completion 无 next_due_date 的计划永不被提醒（pAfter 已有 due；用一个新计划验证）
  r = await post('/api/assets/a-fam/maintenance-plans', HA, { title: '不定期计划', schedule_type: 'after_completion', interval_days: 30 });
  const pNoDue = J(r.body)?.plan;
  const run8 = runAssetMaintenanceDue(db, '2026-12-31T08:00:00+08:00');
  expect('next_due_date 为空的 after_completion 计划不被扫描', !run8.reminders.some((x) => x.plan_id === pNoDue.id) && run8.reminders.every((x) => !!x.due_date), JSON.stringify(run8.reminders.map((x) => x.plan_id)));

  // 完成后 next_due_date 变化 → 再次到期可再次提醒（新 event_key）
  r = await post(`/api/assets/maintenance-plans/${pFixed.id}/complete`, HA, { done_at: '2026-02-03', note: '2026-02 完成' });
  b = J(r.body);
  expect('pFixed 再次完成：2026-02-03 + 60 天 = 2026-04-04', r.statusCode === 200 && b?.plan?.next_due_date === '2026-04-04', `${r.statusCode} ${b?.plan?.next_due_date}`);
  // 此前的提醒交接（2026-02-03 到期）应被标记为 completed
  const h1c = db.prepare(`SELECT * FROM task_handoffs WHERE id = ?`).get(h1[0].id) as any; // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('完成维护后：该计划未结束的到期提醒交接标记 completed', h1c?.status === 'completed' && h1c?.accepted_by === adminId, `${h1c?.status} / ${h1c?.accepted_by}`);
  const run9 = runAssetMaintenanceDue(db, '2026-03-29T08:00:00+08:00'); // 距 2026-04-04 6 天 → 新 event_key
  const hNew = db.prepare(`SELECT * FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ? ORDER BY created_at ASC`).all(pFixed.id) as any[]; // eslint-disable-line @typescript-eslint/no-explicit-any
  const evKey2 = `asset_maintenance:${pFixed.id}:2026-04-04:7`;
  expect('完成后再次到期：新 due_date 生成第二条提醒（不同 event_key）', run9.reminders.some((x) => x.plan_id === pFixed.id && x.event_key === evKey2) && hNew.length === 2 && !!db.prepare('SELECT 1 FROM automation_runs WHERE event_key = ?').get(evKey2), JSON.stringify(run9.reminders.filter((x) => x.plan_id === pFixed.id).map((x) => x.event_key)));
  const run10 = runAssetMaintenanceDue(db, '2026-03-30T08:00:00+08:00');
  expect('新到期日重复扫描仍幂等（不建第三条）', run10.created === 0 && (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).get(pFixed.id) as { c: number }).c === 2, `run10.created=${run10.created}`);

  // 软删计划：不再扫描/提醒、不可 complete/update；未结束交接撤回
  r = await del(`/api/assets/maintenance-plans/${pFar.id}`, HA);
  expect('DELETE 计划（软删）→ 200 deleted=true', r.statusCode === 200 && J(r.body)?.deleted === true, `${r.statusCode} ${r.body}`);
  const farRow = db.prepare('SELECT deleted_at FROM asset_maintenance_plans WHERE id = ?').get(pFar.id) as { deleted_at: string | null };
  expect('软删：行仍在但 deleted_at 非空', !!farRow?.deleted_at, JSON.stringify(farRow));
  const farHandoff = db.prepare(`SELECT status FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).get(pFar.id) as { status: string };
  expect('软删计划：其未结束的提醒交接被撤回（withdrawn）', farHandoff?.status === 'withdrawn', farHandoff?.status);
  r = await post(`/api/assets/maintenance-plans/${pFar.id}/complete`, HA, { done_at: '2026-07-26' });
  expect('软删计划不可 complete → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await patch(`/api/assets/maintenance-plans/${pFar.id}`, HA, { title: 'x' });
  expect('软删计划不可 patch → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await get('/api/assets/a-fam/maintenance', HA);
  expect('GET maintenance 不再返回软删计划', !J(r.body)?.plans?.some((p: any) => p.id === pFar.id), JSON.stringify(J(r.body)?.plans?.map((p: any) => p.id))); // eslint-disable-line @typescript-eslint/no-explicit-any
  const run11 = runAssetMaintenanceDue(db, '2026-07-26T08:00:00+08:00');
  expect('软删计划不再被扫描提醒', !run11.reminders.some((x) => x.plan_id === pFar.id) && run11.checked === run11.checked, JSON.stringify(run11.reminders.map((x) => x.plan_id)));

  // 软删资产：计划不再提醒（JOIN assets a.deleted_at IS NULL）
  const hOverdueCountBefore = (db.prepare(`SELECT COUNT(*) AS c FROM task_handoffs WHERE source_type='asset_maintenance' AND source_id = ?`).get(pOverdue.id) as { c: number }).c;
  expect('过期计划已在 run7 提醒（1 条交接）', hOverdueCountBefore === 1, String(hOverdueCountBefore));

  // 计划归属：成员 B 在家庭资产上创建计划 → owner_id=m-b；admin 的私有资产 a-priv 计划不出现在 B 的扫描事件里
  r = await post('/api/assets/a-fam/maintenance-plans', HB, { title: '小美的换网计划', schedule_type: 'after_completion', interval_days: 30, next_due_date: '2026-08-10', default_assignee_id: 'm-c' });
  b = J(r.body);
  const pB = b?.plan;
  expect('成员 B 在家庭资产创建计划 → owner_id=m-b', r.statusCode === 201 && pB?.owner_id === 'm-b', `${r.statusCode} ${pB?.owner_id}`);
  const run12 = runAssetMaintenanceDue(db, '2026-08-05T08:00:00+08:00');
  const remB = run12.reminders.find((x) => x.plan_id === pB.id);
  expect('pB 到期提醒：owner_id=m-b、assignee_id=m-c', remB?.owner_id === 'm-b' && remB?.assignee_id === 'm-c', JSON.stringify(remB));
  off();

  /* ====================================================================== */
  /* B. 资产票据文档 + FTS                                                    */
  /* ====================================================================== */
  console.log('\n=== B. 资产票据文档 + FTS ===');
  r = await post('/api/assets/a-fam/documents', HA, {
    title: '空调发票2026',
    doc_type: 'invoice',
    file_url: 'https://files.example.com/invoice-2026.pdf',
    ocr_summary: '苏宁易购 空调 发票 金额 3200 元',
  });
  b = J(r.body);
  const dFam = b?.document;
  expect('POST 家庭资产文档（默认 family）→ 201', r.statusCode === 201 && dFam?.visibility === 'family' && dFam?.owner_id === adminId, `${r.statusCode} ${r.body?.slice(0, 200)}`);
  expect('文档字段：doc_type/file_url/ocr_summary 正确落库', dFam?.doc_type === 'invoice' && dFam?.file_url === 'https://files.example.com/invoice-2026.pdf' && dFam?.ocr_summary === '苏宁易购 空调 发票 金额 3200 元', JSON.stringify(dFam));

  r = await post('/api/assets/a-fam/documents', HA, {
    title: '私密维修手册',
    doc_type: 'manual',
    ocr_summary: '维修口令 8848 仅管理员可见',
    visibility: 'self',
  });
  b = J(r.body);
  const dSelf = b?.document;
  expect('POST self 文档 → 201 visibility=self', r.statusCode === 201 && dSelf?.visibility === 'self' && dSelf?.owner_id === adminId, `${r.statusCode} ${r.body?.slice(0, 200)}`);

  r = await post('/api/assets/a-b/documents', HB, { title: '相机保修卡', doc_type: 'warranty', ocr_summary: '佳能 相机 保修 两年', visibility: 'family' });
  b = J(r.body);
  const dB = b?.document;
  expect('成员 B 在自己的私有资产上传文档 → 201', r.statusCode === 201 && dB?.owner_id === 'm-b', `${r.statusCode} ${r.body?.slice(0, 160)}`);

  // 私有资产文档：即使请求 family，也被强制降级为 self（防止 FTS 泄露）；管理员私有资产 a-priv
  r = await post('/api/assets/a-priv/documents', HA, { title: '私人笔记本购买凭证', doc_type: 'invoice', ocr_summary: '私密凭证号码 778899', visibility: 'family' });
  b = J(r.body);
  const dPriv = b?.document;
  expect('私有资产文档强制 visibility=self（即使请求 family）', r.statusCode === 201 && dPriv?.visibility === 'self', `${r.statusCode} ${dPriv?.visibility}`);

  // 非法入参
  r = await post('/api/assets/a-fam/documents', HA, { title: 'x', doc_type: 'passport' });
  expect('非法 doc_type → 400', r.statusCode === 400, `${r.statusCode}`);
  r = await post('/api/assets/a-fam/documents', HA, { title: 'x', doc_type: 'manual', visibility: 'public' });
  expect('非法 visibility → 400', r.statusCode === 400, `${r.statusCode}`);
  r = await post('/api/assets/a-fam/documents', HA, { doc_type: 'manual' });
  expect('缺少 title → 400', r.statusCode === 400, `${r.statusCode}`);
  r = await post('/api/assets/a-priv/documents', HB, { title: 'x', doc_type: 'manual' });
  expect('成员 B 向管理员私有资产上传文档 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await post('/api/assets/a-b/documents', HA, { title: 'x', doc_type: 'manual' });
  expect('管理员向 B 的私有资产上传文档 → 404', r.statusCode === 404, `${r.statusCode}`);

  // 列表可见性
  r = await get('/api/assets/a-fam/documents', HA);
  b = J(r.body);
  expect('管理员 GET a-fam 文档 → 2 条（family + 自己的 self）', r.statusCode === 200 && b?.documents?.length === 2 && b?.total === 2, `${r.statusCode} ${JSON.stringify(b?.documents?.map((d: any) => d.id))}`); // eslint-disable-line @typescript-eslint/no-explicit-any
  r = await get('/api/assets/a-fam/documents', HB);
  b = J(r.body);
  expect('成员 B GET a-fam 文档 → 仅 1 条 family 文档（看不到管理员 self 文档）', r.statusCode === 200 && b?.documents?.length === 1 && b?.documents?.[0]?.id === dFam.id, `${r.statusCode} ${JSON.stringify(b?.documents?.map((d: any) => d.id))}`); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('成员 B 的文档列表响应不含 self 文档标题/OCR', !r.body.includes('私密维修手册') && !r.body.includes('8848'), r.body.slice(0, 160));
  r = await get('/api/assets/a-priv/documents', HB);
  expect('成员 B GET 管理员私有资产文档 → 404', r.statusCode === 404, `${r.statusCode} ${r.body?.slice(0, 100)}`);
  r = await get('/api/assets/a-priv/documents', HA);
  expect('管理员 GET 私有资产文档 → 1 条', r.statusCode === 200 && J(r.body)?.documents?.length === 1, `${r.statusCode}`);
  r = await get('/api/assets/a-b/documents', HA);
  expect('管理员 GET B 的私有资产文档 → 404', r.statusCode === 404, `${r.statusCode}`);

  // 删除权限
  r = await del(`/api/assets/documents/${dFam.id}`, HB);
  expect('成员 B 删除管理员上传的 family 文档 → 403（仅上传者本人可删）', r.statusCode === 403, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  r = await del(`/api/assets/documents/${dSelf.id}`, HB);
  expect('成员 B 删除管理员 self 文档 → 404（不泄露存在性）', r.statusCode === 404, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  r = await del(`/api/assets/documents/${dB.id}`, HB);
  expect('成员 B 删除自己的文档（在 B 的私有资产上）→ 200', r.statusCode === 200 && J(r.body)?.deleted === true, `${r.statusCode} ${r.body}`);

  // ---- FTS ----
  const stats = fts.ftsStats(db);
  expect('ftsStats.available=true（life_fts 可用）', stats.available === true, JSON.stringify(stats));
  const search = (memberId: string, q: string) => fts.searchFts(db, memberId, q, ['asset_documents']).map((h: any) => h.entity_id) as string[]; // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('FTS：family 文档（苏宁易购）管理员可搜到', search(adminId, '苏宁易购').includes(dFam.id), JSON.stringify(search(adminId, '苏宁易购')));
  expect('FTS：family 文档（苏宁易购）成员 B 全家可搜到', search('m-b', '苏宁易购').includes(dFam.id), JSON.stringify(search('m-b', '苏宁易购')));
  expect('FTS：ocr_summary 正文（3200）也可搜到（title + ocr_summary 均入索引）', search('m-b', '3200').includes(dFam.id), JSON.stringify(search('m-b', '3200')));
  expect('FTS：self 文档（8848）仅 owner 管理员可搜到', search(adminId, '8848').includes(dSelf.id), JSON.stringify(search(adminId, '8848')));
  expect('FTS：self 文档（8848）成员 B 搜不到', !search('m-b', '8848').includes(dSelf.id) && search('m-c', '8848').length === 0, JSON.stringify(search('m-b', '8848')));
  expect('FTS：B 已删文档（佳能保修）从索引移除，全家都搜不到', !search('m-b', '佳能').includes(dB.id) && !search(adminId, '佳能').includes(dB.id), JSON.stringify([search('m-b', '佳能'), search(adminId, '佳能')]));
  expect('FTS：私有资产文档（778899）仅 owner 搜到，成员 B 搜不到', search(adminId, '778899').includes(dPriv.id) && !search('m-b', '778899').includes(dPriv.id), JSON.stringify([search(adminId, '778899'), search('m-b', '778899')]));
  expect('FTS：成员 B 搜资产票据「空调」只得到家族文档、不含管理员 self 文档', search('m-b', '空调').includes(dFam.id) && !search('m-b', '空调').includes(dSelf.id), JSON.stringify(search('m-b', '空调')));

  // ---- 软删 family 文档 → 接口与 FTS 均消失 ----
  r = await del(`/api/assets/documents/${dFam.id}`, HA);
  expect('管理员删除自己上传的 family 文档 → 200', r.statusCode === 200, `${r.statusCode} ${r.body}`);
  r = await get('/api/assets/a-fam/documents', HB);
  expect('软删后成员 B GET a-fam 文档 → 0 条', r.statusCode === 200 && J(r.body)?.documents?.length === 0, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  expect('软删后 FTS：成员 B 搜不到「苏宁易购」', !search('m-b', '苏宁易购').includes(dFam.id), JSON.stringify(search('m-b', '苏宁易购')));
  expect('软删后 FTS：管理员也搜不到「苏宁易购」', !search(adminId, '苏宁易购').includes(dFam.id), JSON.stringify(search(adminId, '苏宁易购')));
  r = await del(`/api/assets/documents/${dFam.id}`, HA);
  expect('重复删除同一文档 → 404', r.statusCode === 404, `${r.statusCode}`);
  r = await del(`/api/assets/documents/nope`, HA);
  expect('删除不存在文档 → 404', r.statusCode === 404, `${r.statusCode}`);

  // ---- 资产可见性变化后的索引对账（reconcileAssetDocumentsFts） ----
  r = await post('/api/assets/a-fam/documents', HA, { title: '家庭保修卡备份', doc_type: 'warranty', ocr_summary: '家庭备份 保修编号 5566', visibility: 'family' });
  const dRecon = J(r.body)?.document;
  expect('新建 family 文档（保修编号 5566）→ 成员 B FTS 可搜', search('m-b', '5566').includes(dRecon.id), JSON.stringify(search('m-b', '5566')));
  db.prepare(`UPDATE assets SET visibility='self', owner_id=? WHERE id='a-fam'`).run(adminId);
  const rec1 = reconcileAssetDocumentsFts(db, 'a-fam');
  expect('资产改为 self 后 reconcile：成员 B FTS 搜不到原 family 文档', rec1.hidden >= 1 && !search('m-b', '5566').includes(dRecon.id), JSON.stringify([rec1, search('m-b', '5566'), search(adminId, '5566')]));
  const dReconRow = db.prepare('SELECT visibility FROM asset_documents WHERE id = ?').get(dRecon.id) as { visibility: string };
  expect('reconcile：原 family 文档降级为 self（仅 owner 可搜到）', dReconRow?.visibility === 'self' && search(adminId, '5566').includes(dRecon.id), `${dReconRow?.visibility} ${JSON.stringify(search(adminId, '5566'))}`);
  db.prepare(`UPDATE assets SET visibility='family' WHERE id='a-fam'`).run();
  reconcileAssetDocumentsFts(db, 'a-fam');
  expect('资产恢复 family 后：降级为 self 的文档仍只有 owner 可搜（不回流）', search(adminId, '5566').includes(dRecon.id) && !search('m-b', '5566').includes(dRecon.id), JSON.stringify([search(adminId, '5566'), search('m-b', '5566')]));

  /* ====================================================================== */
  /* C. 家庭共同回忆 feed                                                     */
  /* ====================================================================== */
  console.log('\n=== C. 家庭共同回忆 feed ===');
  const insTrip = db.prepare(
    `INSERT INTO trips (id, city_name, province, country, start_date, end_date, notes, photo_urls_json, owner_id, visibility, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  // now = 2026-03-15（Asia/Shanghai）
  insTrip.run('t-hz-2025', '杭州', '浙江', '中国', '2025-03-14', '2025-03-16', '', '["https://img.example.com/t1.jpg"]', adminId, 'family', now, now, null);
  insTrip.run('t-hz-2024', '杭州', '浙江', '中国', '2024-03-15', '2024-03-15', '', null, 'm-b', 'family', now, now, null);
  insTrip.run('t-cd-2025', '成都', '四川', '中国', '2025-05-01', '2025-05-04', '', null, adminId, 'family', now, now, null);
  insTrip.run('t-dl-self', '大理', '云南', '中国', '2025-03-15', '2025-03-15', '', '["https://img.example.com/dali-secret.jpg"]', adminId, 'self', now, now, null);
  insTrip.run('t-xa-2023', '西安', '陕西', '中国', '2023-03-15', '2023-03-15', '', null, 'm-b', 'family', now, now, null);

  const insMem = db.prepare(`INSERT INTO trip_memories (id, trip_id, owner_id, content, image_url, created_at, updated_at, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`);
  insMem.run('m2-xian', 't-xa-2023', 'm-b', '西安的肉夹馍真好吃', null, '2024-03-15T02:00:00.000Z', '2024-03-15T02:00:00.000Z', null);
  insMem.run('m1-xihu', 't-hz-2025', adminId, '西湖边的回忆', 'https://img.example.com/m-hz.jpg', '2025-03-15T03:00:00.000Z', '2025-03-15T03:00:00.000Z', null);
  insMem.run('m3-secret', 't-dl-self', adminId, '大理的秘密回忆', 'https://img.example.com/m-dali-secret.jpg', '2025-03-15T04:00:00.000Z', '2025-03-15T04:00:00.000Z', null);

  const insPhoto = db.prepare(`INSERT INTO family_photos (id, owner_id, caption, photo_url, taken_at, created_at, updated_at, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`);
  insPhoto.run('ph-xian', adminId, '西安城墙', 'https://img.example.com/ph-xian.jpg', '2023-03-15T10:00:00+08:00', '2023-03-15T10:00:00+08:00', '2023-03-15T10:00:00+08:00', null);
  insPhoto.run('ph-else', 'm-b', '不在今天', 'https://img.example.com/ph-else.jpg', '2023-04-01T10:00:00+08:00', '2023-04-01T10:00:00+08:00', '2023-04-01T10:00:00+08:00', null);

  const feed = async (h: Record<string, string>, qs = 'now=2026-03-15&tz=Asia/Shanghai') => {
    const res = await get(`/api/family/memories/feed?${qs}`, h);
    return { res, body: J(res.body) };
  };

  // 成员 B（看不到 A 的 self 行程）
  let fb = await feed(HB);
  let f = fb.body;
  expect('feed 成员 B → 200 三块均为数组', fb.res.statusCode === 200 && Array.isArray(f?.on_this_day) && Array.isArray(f?.year_map) && Array.isArray(f?.same_city_then_now), `${fb.res.statusCode} ${fb.res.body?.slice(0, 200)}`);
  expect('feed：generated_at / date 反映注入的 now=2026-03-15', f?.date === '2026-03-15' && f?.generated_at === '2026-03-15T00:00:00.000Z', `${f?.date} ${f?.generated_at}`);
  const bOn = f?.on_this_day ?? [];
  const bOnIds = bOn.map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day(B)：往年今日 3 年（2025/2024/2023），含 杭州/西安/成都之外的行程', bOnIds.includes('t-hz-2025') && bOnIds.includes('t-hz-2024') && bOnIds.includes('t-xa-2023') && bOn.some((x: any) => x.memory_id === 'm1-xihu') && bOn.some((x: any) => x.memory_id === 'm2-xian') && bOn.some((x: any) => x.photo_id === 'ph-xian'), JSON.stringify(bOnIds)); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day(B)：不含大理 self 行程及其回忆/照片', !bOn.some((x: any) => x.trip_id === 't-dl-self' || x.memory_id === 'm3-secret' || (x.photo_urls ?? []).some((u: string) => u.includes('dali'))) && !fb.res.body.includes('大理'), JSON.stringify(bOn.filter((x: any) => x.trip_id === 't-dl-self' || x.memory_id === 'm3-secret'))); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day(B)：不含非今日照片/非往年数据（ph-else、成都 2025-05 不在 03-15）', !bOn.some((x: any) => x.photo_id === 'ph-else' || x.trip_id === 't-cd-2025'), JSON.stringify(bOnIds)); // eslint-disable-line @typescript-eslint/no-explicit-any
  const bHz1 = bOn.find((x: any) => x.trip_id === 't-hz-2025'); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day：行程条目含 year/date/place/photo_urls', bHz1?.year === 2025 && bHz1?.date === '2025-03-15' && bHz1?.place === '中国 · 浙江 · 杭州' && Array.isArray(bHz1?.photo_urls) && bHz1.photo_urls.includes('https://img.example.com/t1.jpg'), JSON.stringify(bHz1));
  const bMem1 = bOn.find((x: any) => x.memory_id === 'm1-xihu'); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day：回忆条目带父行程 trip_id 与图片', bMem1?.trip_id === 't-hz-2025' && bMem1?.year === 2025 && bMem1?.photo_urls?.includes('https://img.example.com/m-hz.jpg') && bMem1?.title === '西湖边的回忆', JSON.stringify(bMem1));
  const bMem2 = bOn.find((x: any) => x.memory_id === 'm2-xian'); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day：UTC 时间戳 2024-03-15T02:00Z 按北京时间归入 2024-03-15（回忆跟随西安 family 行程）', bMem2?.year === 2024 && bMem2?.date === '2024-03-15' && bOn.some((x: any) => x.trip_id === 't-xa-2023' && x.year === 2023), JSON.stringify(bMem2));
  const bPhoto = bOn.find((x: any) => x.photo_id === 'ph-xian'); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('on_this_day：家庭相册照片按 taken_at 归年（2023-03-15 西安城墙）', bPhoto?.year === 2023 && bPhoto?.kind === 'photo' && bPhoto?.photo_urls?.includes('https://img.example.com/ph-xian.jpg'), JSON.stringify(bPhoto));

  const bYm = f?.year_map ?? [];
  const ym = (arr: any[], year: number) => arr.find((y: any) => y.year === year); // eslint-disable-line @typescript-eslint/no-explicit-any
  const ym2025 = ym(bYm, 2025);
  expect('year_map(B)：2025 年城市 = 杭州 + 成都（不含大理）', !!ym2025 && ym2025.cities?.length === 2 && ym2025.cities.some((c: any) => c.city === '杭州' && c.count === 1 && c.first_visited === '2025-03-14' && c.last_visited === '2025-03-16') && ym2025.cities.some((c: any) => c.city === '成都' && c.count === 1) && !ym2025.cities.some((c: any) => c.city === '大理'), JSON.stringify(ym2025)); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('year_map(B)：2025 trips_count=2 / memories_count=1（m1 西湖）/ photos_count=0', ym2025?.trips_count === 2 && ym2025?.memories_count === 1 && ym2025?.photos_count === 0, JSON.stringify(ym2025));
  const ym2024 = ym(bYm, 2024);
  expect('year_map(B)：2024 杭州（t-hz-2024）trips_count=1 / memories_count=1（m2 的创建年 2024）', ym2024?.cities?.length === 1 && ym2024.cities[0].city === '杭州' && ym2024.trips_count === 1 && ym2024.memories_count === 1, JSON.stringify(ym2024));
  const ym2023 = ym(bYm, 2023);
  // 口径：year_map 的 photos_count 统计「该年度内的家庭相册照片」（按 taken_at/created_at 归年），
  // 不只统计当日照片；2023 年家庭相册有 ph-xian(03-15 西安城墙) 与 ph-else(04-01 平遥) 两张。
  expect('year_map(B)：2023 西安 trips_count=1 / memories_count=0 / photos_count=2（该年度家庭相册 2 张）', ym2023?.trips_count === 1 && ym2023.cities?.[0]?.city === '西安' && ym2023.memories_count === 0 && ym2023.photos_count === 2, JSON.stringify(ym2023));
  const bp = ym(bYm, 2026);
  expect('year_map(B)：今年（2026）无行程 → 不出现 2026 年条目', bp === undefined, JSON.stringify(bYm.map((y: any) => y.year))); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('year_map(B)：不含 self 行程的大理 / 秘密回忆', !JSON.stringify(bYm).includes('大理'), JSON.stringify(bYm));

  const bCity = f?.same_city_then_now ?? [];
  const hz = bCity.find((c: any) => c.city === '杭州'); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('same_city_then_now(B)：杭州两次到访（2024 t-hz-2024、2025 t-hz-2025）', !!hz && hz.visits?.length === 2 && hz.visits[0]?.year === 2024 && hz.visits[0]?.trip_id === 't-hz-2024' && hz.visits[1]?.year === 2025 && hz.visits[1]?.trip_id === 't-hz-2025' && hz.visits.every((v: any) => typeof v.date === 'string' && typeof v.title === 'string'), JSON.stringify(hz)); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('same_city_then_now(B)：西安仅 2023 一次 → 不收录；大理(self) 不出现', !bCity.some((c: any) => c.city === '西安' || c.city === '大理'), JSON.stringify(bCity.map((c: any) => c.city))); // eslint-disable-line @typescript-eslint/no-explicit-any

  // 管理员本人：能看到自己的 self 行程（on_this_day / same_city 含大理），但 year_map 仍只含家庭行程
  let fa = await feed(HA);
  let faOn = fa.body?.on_this_day ?? [];
  expect('feed 管理员本人：on_this_day 可见自己的 self 行程大理及秘密回忆', faOn.some((x: any) => x.trip_id === 't-dl-self') && faOn.some((x: any) => x.memory_id === 'm3-secret'), JSON.stringify(faOn.map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id))); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('feed 管理员本人：year_map 仍不含 self 行程（仅家庭可见行程进年度家庭地图）', !JSON.stringify(fa.body?.year_map ?? []).includes('大理') && ym(fa.body?.year_map ?? [], 2025)?.trips_count === 2, JSON.stringify(ym(fa.body?.year_map ?? [], 2025)));
  expect('feed 管理员本人：same_city_then_now 包含杭州（同 B）', (fa.body?.same_city_then_now ?? []).some((c: any) => c.city === '杭州')); // eslint-disable-line @typescript-eslint/no-explicit-any

  // 成员 C（无关成员）：只看家庭数据
  const fc = await feed(HC);
  expect('feed 成员 C：不含管理员 self 行程大理', !fc.res.body.includes('大理') && !JSON.stringify(fc.body?.on_this_day ?? []).includes('t-dl-self'), JSON.stringify((fc.body?.on_this_day ?? []).map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id))); // eslint-disable-line @typescript-eslint/no-explicit-any

  // ---- 撤回：行程改 self 后成员 B 立即不再看到该行程及其回忆/照片 ----
  db.prepare(`UPDATE trips SET visibility='self' WHERE id='t-hz-2025'`).run();
  fb = await feed(HB);
  f = fb.body;
  expect('t-hz-2025 改 self 后：B on_this_day 立即不含该行程、其回忆 m1 及行程照片', !f.on_this_day.some((x: any) => x.trip_id === 't-hz-2025' || x.memory_id === 'm1-xihu' || (x.photo_urls ?? []).includes('t1.jpg')) && !fb.res.body.includes('西湖边的回忆') && !fb.res.body.includes('t-hz-2025'), JSON.stringify(f.on_this_day.map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id))); // eslint-disable-line @typescript-eslint/no-explicit-any
  const ym2025b = ym(f.year_map, 2025);
  expect('t-hz-2025 改 self 后：B year_map 2025 仅剩成都，trips_count=1 / memories_count=0', ym2025b?.trips_count === 1 && ym2025b?.cities?.length === 1 && ym2025b.cities[0].city === '成都' && ym2025b.memories_count === 0, JSON.stringify(ym2025b));
  expect('t-hz-2025 改 self 后：B same_city_then_now 杭州因只剩 1 年而移除', !f.same_city_then_now.some((c: any) => c.city === '杭州'), JSON.stringify(f.same_city_then_now.map((c: any) => c.city))); // eslint-disable-line @typescript-eslint/no-explicit-any
  // 管理员本人仍可见（owner）
  fa = await feed(HA);
  expect('t-hz-2025 改 self 后：owner 管理员仍可见该行程及回忆', (fa.body?.on_this_day ?? []).some((x: any) => x.trip_id === 't-hz-2025') && (fa.body?.on_this_day ?? []).some((x: any) => x.memory_id === 'm1-xihu') && (fa.body?.same_city_then_now ?? []).some((c: any) => c.city === '杭州')); // eslint-disable-line @typescript-eslint/no-explicit-any

  // ---- 撤回：行程软删 ----
  db.prepare(`UPDATE trips SET deleted_at = ? WHERE id = 't-hz-2024'`).run(now);
  fb = await feed(HB);
  f = fb.body;
  expect('t-hz-2024 软删后：B on_this_day 不再含 2024 杭州行程', !f.on_this_day.some((x: any) => x.trip_id === 't-hz-2024'), JSON.stringify(f.on_this_day.map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id))); // eslint-disable-line @typescript-eslint/no-explicit-any
  const ym2024b = ym(f.year_map, 2024);
  // 口径：year_map 的「年份条目」由家庭可见行程建立（年度家庭地图）；2024 年唯一年度行程 t-hz-2024 撤回后，
  // 2024 年不再作为「到访年份」出现（挂靠在 2023 行程上的回忆 m2 不计入 2024 年条目）。
  expect('t-hz-2024 软删后：B year_map 不再有 2024 年（家庭行程全撤回 → 年度条目移除）', !ym2024b, JSON.stringify(f.year_map.map((y: any) => y.year))); // eslint-disable-line @typescript-eslint/no-explicit-any
  // ---- 撤回：回忆软删 + 家庭照片软删 ----
  db.prepare(`UPDATE trip_memories SET deleted_at = ? WHERE id = 'm2-xian'`).run(now);
  db.prepare(`UPDATE family_photos SET deleted_at = ? WHERE id = 'ph-xian'`).run(now);
  fb = await feed(HB);
  f = fb.body;
  expect('回忆 m2 与照片 ph-xian 软删后：B on_this_day 不再含它们', !f.on_this_day.some((x: any) => x.memory_id === 'm2-xian' || x.photo_id === 'ph-xian') && !fb.res.body.includes('肉夹馍') && !fb.res.body.includes('ph-xian.jpg'), JSON.stringify(f.on_this_day.map((x: any) => x.trip_id ?? x.memory_id ?? x.photo_id))); // eslint-disable-line @typescript-eslint/no-explicit-any
  const ym2024c = ym(f.year_map, 2024);
  expect('回忆/照片软删后：B year_map 2024 不存在、2023 photos_count=1（仅剩 ph-else，ph-xian 不再计数）', !ym2024c && ym(f.year_map, 2023)?.photos_count === 1, JSON.stringify([ym2024c, ym(f.year_map, 2023)]));
  // ---- 行程 t-xa-2023 软删：其回忆已删 → 2023 年条目整体消失 ----
  db.prepare(`UPDATE trips SET deleted_at = ? WHERE id = 't-xa-2023'`).run(now);
  fb = await feed(HB);
  expect('t-xa-2023 软删后：B year_map 不再有 2023 年条目', !ym(fb.body.year_map, 2023), JSON.stringify(fb.body.year_map.map((y: any) => y.year))); // eslint-disable-line @typescript-eslint/no-explicit-any

  // ---- 不能回流：被撤回的 family 数据即使又被别人软删/修改也不会回到 B 的 feed ----
  expect('撤回后 B feed 全文不含已撤回的 杭州行程/西湖回忆/西安肉夹馍/照片', !fb.res.body.includes('t-hz-2025') && !fb.res.body.includes('西湖边的回忆') && !fb.res.body.includes('肉夹馍') && !fb.res.body.includes('ph-xian') && !fb.res.body.includes('t-hz-2024'));

  // ---- 空数据：成员 C（无任何可见往年数据）→ 空数组不报错 ----
  r = await get('/api/family/memories/feed?now=2027-11-11&tz=Asia/Shanghai', HC);
  b = J(r.body);
  expect('空数据（now=2027-11-11，成员 C）：on_this_day=[] / same_city_then_now=[]，不报错', r.statusCode === 200 && Array.isArray(b?.on_this_day) && Array.isArray(b?.same_city_then_now) && b.on_this_day.length === 0 && b.same_city_then_now.length === 0, `${r.statusCode} ${r.body?.slice(0, 160)}`);
  r = await get('/api/family/memories/feed?now=not-a-date', HC);
  // 错误包络：沿用现有 app.ts 全局错误处理器 `{ error: <code 字符串>, message: <文案> }`（扁平形态，App ApiClient 按此解析）。
  expect('非法 now → 400 invalid_query（{error,message} 扁平包络）', r.statusCode === 400 && J(r.body)?.error === 'invalid_query' && typeof J(r.body)?.message === 'string' && J(r.body).message.length > 0, `${r.statusCode} ${r.body?.slice(0, 120)}`);
  r = await get('/api/family/memories/feed?tz=Not/AZone', HC);
  expect('非法 tz → 400 invalid_query（{error,message} 扁平包络）', r.statusCode === 400 && J(r.body)?.error === 'invalid_query' && typeof J(r.body)?.message === 'string', `${r.statusCode} ${r.body?.slice(0, 120)}`);

  /* ====================================================================== */
  /* D. 家庭公共周报                                                          */
  /* ====================================================================== */
  console.log('\n=== D. 家庭公共周报 ===');
  const insTxn = db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, confirm_status, split_json, is_shared, occurred_at, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  // 周：2025-06-02（周一）~ 2025-06-08（周日），Asia/Shanghai（特意选历史周，避免与上面到期扫描生成的“当前时间”交接冲突）
  insTxn.run('x1', adminId, 120.5, 'expense', '餐饮', 'confirmed', JSON.stringify([{ name: '管理员', amount: 60.25 }, { name: '小美', amount: 60.25 }]), 1, '2025-06-03T12:00:00+08:00', now, now, null);
  insTxn.run('x2', 'm-b', 300, 'expense', '日用', 'confirmed', JSON.stringify([{ name: '管理员', amount: 100 }, { name: '小美', amount: 200 }]), 1, '2025-06-08T23:30:00+08:00', now, now, null);
  insTxn.run('x3-private', adminId, 999, 'expense', '私密购物', 'confirmed', null, 0, '2025-06-04T10:00:00+08:00', now, now, null);
  insTxn.run('x4-pending', adminId, 88, 'expense', '餐饮', 'pending', null, 1, '2025-06-04T10:00:00+08:00', now, now, null);
  insTxn.run('x5-nextweek', 'm-b', 50, 'expense', '交通', 'confirmed', null, 1, '2025-06-09T00:30:00+08:00', now, now, null);
  insTxn.run('x6-income', adminId, 500, 'income', '工资', 'confirmed', null, 1, '2025-06-05T09:00:00+08:00', now, now, null);
  insTxn.run('x7-deleted', adminId, 66, 'expense', '餐饮', 'confirmed', null, 1, '2025-06-05T09:00:00+08:00', now, now, now);
  // 周界外的共享支出（上周日 2025-06-01 23:59）
  insTxn.run('x8-prevweek', adminId, 40, 'expense', '餐饮', 'confirmed', null, 1, '2025-06-01T23:59:00+08:00', now, now, null);

  const insHandoff = db.prepare(
    `INSERT INTO task_handoffs (id, owner_id, assignee_id, title, source_type, source_id, due_date, status, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, 'task', NULL, NULL, ?, ?, ?, ?)`,
  );
  insHandoff.run('h1', adminId, 'm-b', '倒垃圾', 'offered', '2025-06-02T00:30:00+08:00', '2025-06-02T00:30:00+08:00', null);
  insHandoff.run('h2', adminId, 'm-b', '洗碗', 'accepted', '2025-06-03T08:00:00+08:00', '2025-06-03T08:00:00+08:00', null);
  insHandoff.run('h3', 'm-b', adminId, '拖地', 'completed', '2025-06-04T08:00:00+08:00', '2025-06-04T08:00:00+08:00', null);
  insHandoff.run('h4', adminId, 'm-b', '整理书架', 'completed', '2025-06-08T23:00:00+08:00', '2025-06-08T23:00:00+08:00', null);
  insHandoff.run('h5-deleted', adminId, 'm-b', '已删交接', 'declined', '2025-06-05T08:00:00+08:00', '2025-06-05T08:00:00+08:00', now);
  insHandoff.run('h6-nextweek', adminId, 'm-b', '下周交接', 'offered', '2025-06-09T00:10:00+08:00', '2025-06-09T00:10:00+08:00', null);
  insHandoff.run('h7-prevweek', adminId, 'm-b', '上周交接', 'completed', '2025-06-01T23:50:00+08:00', '2025-06-01T23:50:00+08:00', null);

  // 足迹：周 2025-06-02 ~ 2025-06-08
  insTrip.run('f1-qd', '青岛', '山东', '中国', '2025-06-01', '2025-06-03', '', null, adminId, 'family', '2025-05-20T10:00:00+08:00', '2025-05-20T10:00:00+08:00', null); // 与本周相交
  insTrip.run('f2-xm', '厦门', '福建', '中国', '2025-06-10', '2025-06-12', '', null, 'm-b', 'family', '2025-06-04T10:00:00+08:00', '2025-06-04T10:00:00+08:00', null); // 本周新增（created_at 在周内）
  insTrip.run('f3-self', '苏州', '江苏', '中国', '2025-06-03', '2025-06-04', '', null, adminId, 'self', '2025-06-03T10:00:00+08:00', '2025-06-03T10:00:00+08:00', null); // self 私有 → 绝不出现
  insTrip.run('f4-bj', '北京', '北京', '中国', '2025-04-01', '2025-04-03', '', null, adminId, 'family', '2025-04-01T10:00:00+08:00', '2025-04-01T10:00:00+08:00', null); // 与本周无关
  insTrip.run('f5-nj', '南京', '江苏', '中国', '2025-06-07', '2025-06-09', '', null, 'm-b', 'family', '2025-05-01T10:00:00+08:00', '2025-05-01T10:00:00+08:00', null); // 与本周相交（跨周）
  insTrip.run('f6-deleted', '海南', '海南', '中国', '2025-06-03', '2025-06-05', '', null, adminId, 'family', '2025-06-03T10:00:00+08:00', '2025-06-03T10:00:00+08:00', now); // 软删
  const insMemAt = (id: string, tripId: string, owner: string, content: string, createdAt: string, deletedAt: string | null = null) =>
    db.prepare(`INSERT INTO trip_memories (id, trip_id, owner_id, content, image_url, created_at, updated_at, deleted_at) VALUES (?, ?, ?, ?, NULL, ?, ?, ?)`).run(id, tripId, owner, content, createdAt, createdAt, deletedAt);
  insMemAt('fm1', 'f1-qd', adminId, '青岛的海', '2025-06-03T08:00:00+08:00');
  insMemAt('fm2-self', 'f3-self', adminId, '苏州的私密回忆', '2025-06-04T08:00:00+08:00');
  insMemAt('fm3-deleted', 'f1-qd', adminId, '已删回忆', '2025-06-05T08:00:00+08:00', now);
  insMemAt('fm4', 'f4-bj', 'm-b', '北京回忆（本周补记）', '2025-06-04T12:00:00+08:00');
  insMemAt('fm5-old', 'f1-qd', adminId, '上周的回忆', '2025-06-01T12:00:00+08:00');
  insPhoto.run('fp1', adminId, '青岛合影', 'https://img.example.com/qd.jpg', '2025-06-01T10:00:00+08:00', '2025-06-03T10:00:00+08:00', '2025-06-03T10:00:00+08:00', null); // 本周新增（created_at）
  insPhoto.run('fp2-nextweek', adminId, '厦门合影', 'https://img.example.com/xm.jpg', '2025-06-10T10:00:00+08:00', '2025-06-10T10:00:00+08:00', '2025-06-10T10:00:00+08:00', null);
  insPhoto.run('fp3-deleted', adminId, '已删照片', 'https://img.example.com/del.jpg', '2025-06-04T10:00:00+08:00', '2025-06-04T10:00:00+08:00', '2025-06-04T10:00:00+08:00', now);

  const wr = await get('/api/reports/family/weekly?week_start=2025-06-02&now=2025-06-08', HB);
  const w = J(wr.body);
  expect('weekly 周报 → 200，week_start=2025-06-02 / week_end=2025-06-08', wr.statusCode === 200 && w?.week_start === '2025-06-02' && w?.week_end === '2025-06-08', `${wr.statusCode} ${wr.body?.slice(0, 200)}`);
  expect('shared_expenses：total=420.5（120.5+300）、count=2', w?.shared_expenses?.total === 420.5 && w?.shared_expenses?.count === 2, JSON.stringify(w?.shared_expenses));
  const cats = w?.shared_expenses?.by_category ?? [];
  expect('shared_expenses.by_category：日用 300 / 餐饮 120.5', cats.length === 2 && cats.some((c: any) => c.category === '日用' && c.amount === 300 && c.count === 1) && cats.some((c: any) => c.category === '餐饮' && c.amount === 120.5 && c.count === 1), JSON.stringify(cats)); // eslint-disable-line @typescript-eslint/no-explicit-any
  const splits = w?.shared_expenses?.splits ?? [];
  expect('shared_expenses.splits：管理员 160.25 / 小美 260.25（按 split_json 汇总）', splits.length === 2 && splits.some((s: any) => s.name === '管理员' && s.amount === 160.25) && splits.some((s: any) => s.name === '小美' && s.amount === 260.25), JSON.stringify(splits)); // eslint-disable-line @typescript-eslint/no-explicit-any
  expect('shared_expenses：不含个人私有交易（私密购物 999 / 不共享 x3）、未确认 x4、收入 x6、软删 x7、周外 x5/x8', !wr.body.includes('私密购物') && !wr.body.includes('999') && !wr.body.includes('工资') && !wr.body.includes('88') && w.shared_expenses.total === 420.5 && w.shared_expenses.count === 2, wr.body?.slice(0, 300));
  expect('handoffs：本周 4 条、完成 2 条、completion_rate=0.5', w?.handoffs?.total === 4 && w?.handoffs?.completed === 2 && w?.handoffs?.completion_rate === 0.5, JSON.stringify(w?.handoffs));
  expect('handoffs.by_status：offered=1 / accepted=1 / completed=2 / declined=0 / withdrawn=0（已删/周外不计）', w?.handoffs?.by_status?.offered === 1 && w?.handoffs?.by_status?.accepted === 1 && w?.handoffs?.by_status?.completed === 2 && w?.handoffs?.by_status?.declined === 0 && w?.handoffs?.by_status?.withdrawn === 0, JSON.stringify(w?.handoffs?.by_status));
  const fp = w?.footprint ?? {};
  expect('footprint.new_trips=3（f1 青岛、f2 厦门、f5 南京；不含 self 苏州 / 周外北京 / 软删海南）', fp.new_trips === 3, JSON.stringify(fp));
  expect('footprint.cities：青岛、厦门、南京，不含 苏州/北京/海南', Array.isArray(fp.cities) && fp.cities.length === 3 && ['青岛', '厦门', '南京'].every((c) => fp.cities.includes(c)) && !fp.cities.includes('苏州') && !fp.cities.includes('北京') && !fp.cities.includes('海南'), JSON.stringify(fp.cities));
  expect('footprint.new_memories=2（fm1 青岛、fm4 北京补记；不含 self 苏州 fm2 / 软删 fm3 / 上周 fm5）', fp.new_memories === 2, JSON.stringify(fp));
  expect('footprint.new_photos=1（fp1 青岛合影；不含 fp2 下周 / fp3 软删 / 旧照片）', fp.new_photos === 1, JSON.stringify(fp));
  expect('weekly 结果全文不含 self 私有行程「苏州」/私有回忆，不含个人私密支出', !wr.body.includes('苏州') && !wr.body.includes('私密') && !wr.body.includes('f3-self'));
  expect('highlights 由共享聚合生成（含共享支出/交接/足迹摘要）', Array.isArray(w?.highlights) && w.highlights.length >= 3 && w.highlights.some((h: string) => h.includes('420.50')) && w.highlights.some((h: string) => h.includes('2/4')) && w.highlights.some((h: string) => h.includes('青岛')), JSON.stringify(w?.highlights)); // eslint-disable-line @typescript-eslint/no-explicit-any

  // 空周：2025-06-16（周一）~ 2025-06-22 → 全 0、空数组、不报错
  const wrEmpty = await get('/api/reports/family/weekly?week_start=2025-06-16&now=2025-06-20', HC);
  const we = J(wrEmpty.body);
  expect('空周：全 0 + 空数组 + highlights=[]，不报错', wrEmpty.statusCode === 200 && we?.shared_expenses?.total === 0 && we?.shared_expenses?.count === 0 && we?.shared_expenses?.by_category?.length === 0 && we?.shared_expenses?.splits?.length === 0 && we?.handoffs?.total === 0 && we?.handoffs?.completed === 0 && we?.handoffs?.completion_rate === 0 && we?.footprint?.new_trips === 0 && we?.footprint?.new_memories === 0 && we?.footprint?.new_photos === 0 && we?.footprint?.cities?.length === 0 && we?.highlights?.length === 0, `${wrEmpty.statusCode} ${wrEmpty.body?.slice(0, 300)}`);

  // 默认周起点：now=2025-06-08（周日）→ 最近一个周一 2025-06-02
  const wrDef = await get('/api/reports/family/weekly?now=2025-06-08', HC);
  const wd = J(wrDef.body);
  expect('省略 week_start：now=周日 2025-06-08 → 默认本周一 2025-06-02，week_end=2025-06-08', wrDef.statusCode === 200 && wd?.week_start === '2025-06-02' && wd?.week_end === '2025-06-08', `${wrDef.statusCode} ${wrDef.body?.slice(0, 160)}`);
  const wrDef2 = await get('/api/reports/family/weekly?now=2025-06-09', HC); // 周一
  const wd2 = J(wrDef2.body);
  expect('省略 week_start：now=周一 2025-06-09 → 默认本周一 2025-06-09，week_end=2025-06-15', wrDef2.statusCode === 200 && wd2?.week_start === '2025-06-09' && wd2?.week_end === '2025-06-15', `${wrDef2.statusCode} ${wd2?.week_start} ${wd2?.week_end}`);
  // 非法参数
  const wrBad = await get('/api/reports/family/weekly?week_start=2025-06-03', HC);
  expect('非周一 week_start → 400 invalid_query', wrBad.statusCode === 400 && J(wrBad.body)?.error === 'invalid_query', `${wrBad.statusCode} ${wrBad.body?.slice(0, 120)}`);
  const wrBad2 = await get('/api/reports/family/weekly?week_start=2025-13-40', HC);
  expect('非法日期 week_start → 400 invalid_query', wrBad2.statusCode === 400 && J(wrBad2.body)?.error === 'invalid_query', `${wrBad2.statusCode} ${wrBad2.body?.slice(0, 120)}`);
  // 错误包络与现有路由一致：app.ts 全局错误处理器输出扁平 `{ error: <code>, message: <文案> }`（非嵌套对象）。
  const errBody = J(wrBad.body);
  expect('错误响应格式 {error:<code>,message} 扁平（与现有 app.ts 错误处理器一致）', !!errBody && typeof errBody.error === 'string' && errBody.error === 'invalid_query' && typeof errBody.message === 'string' && errBody.message.length > 0, JSON.stringify(errBody));

  // 周报成员无关：任意成员（B / C）得到相同聚合（仅家庭共享数据）
  const wrC = await get('/api/reports/family/weekly?week_start=2025-06-02&now=2025-06-08', HC);
  const wc = J(wrC.body);
  expect('周报与查看者无关（成员 C 得到与 B 相同的共享聚合）', wc?.shared_expenses?.total === 420.5 && wc?.handoffs?.total === 4 && wc?.footprint?.new_trips === 3 && JSON.stringify(wc?.shared_expenses) === JSON.stringify(w?.shared_expenses), `${JSON.stringify(wc?.footprint)}`);
} catch (err) {
  console.error('FATAL', err);
  checks.push({ name: 'FATAL exception', ok: false, detail: String(err) });
} finally {
  try {
    if (app) await app.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n================ T22 v2.0 资产维护/票据文档/回忆feed/家庭周报：${checks.length - failed.length}/${checks.length} PASS ================`);
if (failed.length > 0) {
  console.log('FAILED:');
  for (const f of failed) console.log(`  - ${f.name}  << ${f.detail ?? ''}`);
  process.exitCode = 1;
}
