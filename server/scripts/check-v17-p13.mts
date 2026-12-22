/**
 * LifeOS v1.7 P1.3 验收脚本（npx tsx scripts/check-v17-p13.mts）
 * 覆盖：POST /api/task-handoffs、POST /api/task-handoffs/:id/respond（版本冲突/权限/并发双接受）、
 *       GET /api/fixed-costs/upcoming（三类状态 + 汇总）、GET /api/reconcile/today。
 * 使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 data/lifeos.db。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v17-p13-'));
process.env['DB_PATH'] = join(tmp, 'p13.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-p13-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');

type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = process.env['LIFEOS_ADMIN_KEY']!;
const HA = { 'x-api-key': ADMIN, 'content-type': 'application/json' };
bootstrapAdmin();
const app = await buildApp();
const db = getDb();

const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
const now = new Date().toISOString();

// ---- 两个普通成员 B / C ----
const keyB = generateApiKey();
const keyC = generateApiKey();
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-b', '小美', hashKey(keyB), now, now, now);
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-c', '小刚', hashKey(keyC), now, now, now);
const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };
const HC = { 'x-api-key': keyC, 'content-type': 'application/json' };

const sanity = await app.inject({ method: 'GET', url: '/api/reconcile/today', headers: HB });
expect('鉴权：成员 B 的 X-API-Key 可用（GET /api/reconcile/today → 200）', sanity.statusCode === 200 && sanity.json()?.date === new Date(Date.now() + 8 * 3600 * 1000).toISOString().slice(0, 10), `status=${sanity.statusCode} body=${sanity.body.slice(0, 160)}`);

// =====================================================================================
// 一、交接：create / duplicate / respond
// =====================================================================================
const postHandoff = (headers: Record<string, string>, payload: Record<string, unknown>) =>
  app.inject({ method: 'POST', url: '/api/task-handoffs', headers, payload });
const respond = (headers: Record<string, string>, id: string, payload: Record<string, unknown>) =>
  app.inject({ method: 'POST', url: `/api/task-handoffs/${id}/respond`, headers, payload });

// ---- 创建校验 ----
{
  const r1 = await postHandoff(HA, { title: '   ', assignee_id: 'm-b' });
  expect('create：空白 title → 400', r1.statusCode === 400, `status=${r1.statusCode} body=${r1.body.slice(0, 200)}`);
  const r2 = await postHandoff(HA, { title: '给自己', assignee_id: adminId });
  expect('create：assignee 不能是创建人自己 → 400', r2.statusCode === 400, `status=${r2.statusCode} body=${r2.body.slice(0, 200)}`);
  const r3 = await postHandoff(HA, { title: '给不存在的人', assignee_id: 'no-such-member' });
  expect('create：assignee 不存在 → 400', r3.statusCode === 400, `status=${r3.statusCode} body=${r3.body.slice(0, 200)}`);
  const r4 = await postHandoff(HA, { title: '缺指派人' });
  expect('create：缺少 assignee_id → 400', r4.statusCode === 400, `status=${r4.statusCode} body=${r4.body.slice(0, 200)}`);
}

// ---- 创建成功 ----
let h1: Json;
{
  const r = await postHandoff(HA, {
    title: '接孩子放学',
    note: '周五 17:30 校门口',
    source_type: 'task',
    source_id: 'task-1001',
    due_date: '2026-12-21',
    assignee_id: 'm-b',
  });
  const body = r.json();
  h1 = body?.row;
  expect('create：成功 → 201 {row}', r.statusCode === 201 && Boolean(h1), `status=${r.statusCode} body=${r.body.slice(0, 300)}`);
  if (h1) {
    expect('create：owner_id=当前成员、assignee_id=被指派人', h1.owner_id === adminId && h1.assignee_id === 'm-b', JSON.stringify({ o: h1.owner_id, a: h1.assignee_id }));
    expect('create：status=offered、version=1', h1.status === 'offered' && h1.version === 1, JSON.stringify({ s: h1.status, v: h1.version }));
    expect('create：回执号形如 HO-YYYYMMDD-XXXX（北京日期）', /^HO-\d{8}-[A-Z0-9]{4}$/.test(String(h1.receipt_no)), String(h1.receipt_no));
    expect('create：字段落库 title/note/source_type/source_id/due_date 正确', h1.title === '接孩子放学' && h1.note === '周五 17:30 校门口' && h1.source_type === 'task' && h1.source_id === 'task-1001' && h1.due_date === '2026-12-21', JSON.stringify(h1).slice(0, 300));
    expect('create：accepted_by/responded_at 为空、created_at/updated_at 已写、change_seq 已填', (h1.accepted_by ?? null) === null && (h1.responded_at ?? null) === null && Boolean(h1.created_at) && Boolean(h1.updated_at) && Number(h1.change_seq) > 0, JSON.stringify({ ab: h1.accepted_by, ra: h1.responded_at, cs: h1.change_seq }));
  }
  const d = await postHandoff(HA, { title: '重复交接', source_type: 'task', source_id: 'task-1001', due_date: '2026-12-21', assignee_id: 'm-c' });
  const db_ = d.json();
  expect('create：同 source 且 blocked 状态 → 409 {error:"duplicate", row}', d.statusCode === 409 && db_?.error === 'duplicate' && db_?.row?.id === h1?.id, `status=${d.statusCode} body=${d.body.slice(0, 240)}`);
}

// ---- respond 校验 ----
{
  const bad = await respond(HB, h1.id, { action: 'fly', expected_version: 1 });
  expect('respond：非法 action → 400', bad.statusCode === 400, `status=${bad.statusCode} body=${bad.body.slice(0, 160)}`);
  const nf = await respond(HB, 'no-such-handoff', { action: 'accept', expected_version: 1 });
  expect('respond：交接不存在 → 404', nf.statusCode === 404, `status=${nf.statusCode} body=${nf.body.slice(0, 160)}`);

  // 权限：创建人（即便 admin）不能替被指派人 accept
  const byCreator = await respond(HA, h1.id, { action: 'accept', expected_version: 1 });
  const cb = byCreator.json();
  expect('respond：创建人（admin）accept 自己发出的交接 → 403 invalid_transition（带 row）', (byCreator.statusCode === 403 || byCreator.statusCode === 409) && cb?.error === 'invalid_transition' && cb?.row?.version === 1 && cb?.row?.status === 'offered', `status=${byCreator.statusCode} body=${byCreator.body.slice(0, 240)}`);
  // 无关成员不能 accept
  const byOther = await respond(HC, h1.id, { action: 'accept', expected_version: 1 });
  const ob = byOther.json();
  expect('respond：无关成员 accept → 拒绝（403/409 invalid_transition）且状态不变', (byOther.statusCode === 403 || byOther.statusCode === 409) && ob?.error === 'invalid_transition' && ob?.row?.status === 'offered' && ob?.row?.version === 1, `status=${byOther.statusCode} body=${byOther.body.slice(0, 240)}`);
  // 无关成员也不能 withdraw
  const wOther = await respond(HC, h1.id, { action: 'withdraw', expected_version: 1 });
  expect('respond：无关成员 withdraw → 拒绝', (wOther.statusCode === 403 || wOther.statusCode === 409) && wOther.json()?.error === 'invalid_transition', `status=${wOther.statusCode} body=${wOther.body.slice(0, 200)}`);
  // 版本冲突
  const stale = await respond(HB, h1.id, { action: 'accept', expected_version: 99 });
  const sb = stale.json();
  expect('respond：expected_version 不符 → 409 {error:"version_conflict", row}', stale.statusCode === 409 && sb?.error === 'version_conflict' && sb?.row?.id === h1.id && sb?.row?.version === 1, `status=${stale.statusCode} body=${stale.body.slice(0, 240)}`);
  // 缺 expected_version
  const miss = await respond(HB, h1.id, { action: 'accept' });
  expect('respond：缺 expected_version → 400', miss.statusCode === 400, `status=${miss.statusCode} body=${miss.body.slice(0, 160)}`);
}

// ---- accept 成功 ----
let accepted: Json;
{
  const r = await respond(HB, h1.id, { action: 'accept', expected_version: 1 });
  accepted = r.json()?.row;
  expect('respond：被指派人 accept → 200，status=accepted、version=2', r.statusCode === 200 && accepted?.status === 'accepted' && accepted?.version === 2, `status=${r.statusCode} body=${r.body.slice(0, 240)}`);
  if (accepted) {
    expect('accept：accepted_by=当前成员、responded_at 已写、回执号保留原号并加 -A', accepted.accepted_by === 'm-b' && Boolean(accepted.responded_at) && accepted.receipt_no === `${h1.receipt_no}-A`, JSON.stringify({ ab: accepted.accepted_by, ra: accepted.responded_at, rc: accepted.receipt_no }));
  }
  // 已 accepted 后：无关成员 complete 被拒；创建人旧版本被拒；创建人新版本 complete 成功
  const cOther = await respond(HC, h1.id, { action: 'complete', expected_version: 2 });
  expect('complete：无关成员 → 403 invalid_transition（带最新 row）', cOther.statusCode === 403 && cOther.json()?.error === 'invalid_transition' && cOther.json()?.row?.status === 'accepted', `status=${cOther.statusCode} body=${cOther.body.slice(0, 200)}`);
  const cStale = await respond(HA, h1.id, { action: 'complete', expected_version: 1 });
  expect('complete：旧 expected_version → 409 version_conflict', cStale.statusCode === 409 && cStale.json()?.error === 'version_conflict', `status=${cStale.statusCode} body=${cStale.body.slice(0, 200)}`);
  const cOk = await respond(HA, h1.id, { action: 'complete', expected_version: 2 });
  const cr = cOk.json()?.row;
  expect('complete：创建人 → 200，status=completed、version=3，保留 accepted_by/回执/responded_at', cOk.statusCode === 200 && cr?.status === 'completed' && cr?.version === 3 && cr?.accepted_by === 'm-b' && cr?.receipt_no === accepted.receipt_no && cr?.responded_at === accepted.responded_at, `status=${cOk.statusCode} body=${cOk.body.slice(0, 260)}`);
  const again = await respond(HB, h1.id, { action: 'accept', expected_version: 3 });
  expect('respond：completed 后再 accept（版本正确）→ 拒绝 invalid_transition', (again.statusCode === 403 || again.statusCode === 409) && again.json()?.error === 'invalid_transition' && again.json()?.row?.status === 'completed', `status=${again.statusCode} body=${again.body.slice(0, 200)}`);
  // 完成后同 source 仍算 duplicate
  const d2 = await postHandoff(HA, { title: '完成后重复', source_type: 'task', source_id: 'task-1001', due_date: '2026-12-21', assignee_id: 'm-c' });
  expect('create：completed 的同 source 仍视为重复 → 409 duplicate', d2.statusCode === 409 && d2.json()?.error === 'duplicate', `status=${d2.statusCode} body=${d2.body.slice(0, 200)}`);
}

// ---- decline → 不可再 complete；decline 后不算 duplicate ----
{
  const c = await postHandoff(HA, { title: '倒垃圾', source_id: 'src-decline', assignee_id: 'm-b' });
  const id = c.json()?.row?.id;
  expect('create：无 due_date 的交接可创建 → 201', c.statusCode === 201 && Boolean(id), `status=${c.statusCode} body=${c.body.slice(0, 200)}`);
  const byCreator = await respond(HA, id, { action: 'decline', expected_version: 1 });
  expect('decline：创建人不能替被指派人拒绝 → 拒绝 invalid_transition', (byCreator.statusCode === 403 || byCreator.statusCode === 409) && byCreator.json()?.error === 'invalid_transition', `status=${byCreator.statusCode} body=${byCreator.body.slice(0, 160)}`);
  const dec = await respond(HB, id, { action: 'decline', expected_version: 1 });
  const dr = dec.json()?.row;
  expect('decline：被指派人 → 200，status=declined、version=2、responded_at 已写、无 accepted_by', dec.statusCode === 200 && dr?.status === 'declined' && dr?.version === 2 && Boolean(dr?.responded_at) && (dr?.accepted_by ?? null) === null, `status=${dec.statusCode} body=${dec.body.slice(0, 240)}`);
  const after = await respond(HA, id, { action: 'complete', expected_version: 2 });
  expect('respond：declined 后 complete → 拒绝 invalid_transition', (after.statusCode === 403 || after.statusCode === 409) && after.json()?.error === 'invalid_transition' && after.json()?.row?.status === 'declined', `status=${after.statusCode} body=${after.body.slice(0, 200)}`);
  const again = await postHandoff(HA, { title: '倒垃圾（重发）', source_id: 'src-decline', assignee_id: 'm-b' });
  expect('create：declined 的同 source 可重新发起 → 201', again.statusCode === 201, `status=${again.statusCode} body=${again.body.slice(0, 200)}`);
}

// ---- withdraw ----
{
  const c = await postHandoff(HA, { title: '取快递', source_id: 'src-withdraw', assignee_id: 'm-b', due_date: '2026-12-22' });
  const id = c.json()?.row?.id;
  const byAssignee = await respond(HB, id, { action: 'withdraw', expected_version: 1 });
  expect('withdraw：被指派人不能撤回 → 拒绝 invalid_transition', (byAssignee.statusCode === 403 || byAssignee.statusCode === 409) && byAssignee.json()?.error === 'invalid_transition', `status=${byAssignee.statusCode} body=${byAssignee.body.slice(0, 160)}`);
  const w = await respond(HA, id, { action: 'withdraw', expected_version: 1 });
  const wr = w.json()?.row;
  expect('withdraw：创建人 → 200，status=withdrawn、version=2', w.statusCode === 200 && wr?.status === 'withdrawn' && wr?.version === 2, `status=${w.statusCode} body=${w.body.slice(0, 240)}`);
  const after = await respond(HB, id, { action: 'accept', expected_version: 2 });
  expect('respond：withdrawn 后 accept → 拒绝 invalid_transition', (after.statusCode === 403 || after.statusCode === 409) && after.json()?.error === 'invalid_transition' && after.json()?.row?.status === 'withdrawn', `status=${after.statusCode} body=${after.body.slice(0, 200)}`);
  const again = await postHandoff(HA, { title: '取快递（重发）', source_id: 'src-withdraw', assignee_id: 'm-b', due_date: '2026-12-22' });
  expect('create：withdrawn 的同 source 可重新发起 → 201', again.statusCode === 201, `status=${again.statusCode} body=${again.body.slice(0, 200)}`);
}

// ---- 并发：两个 accept 同时到达，只能一个成功 ----
for (let round = 0; round < 5; round++) {
  const c = await postHandoff(HA, { title: `并发接受-${round}`, source_id: `src-race-${round}`, assignee_id: 'm-b' });
  const id = c.json()?.row?.id;
  const [r1, r2] = await Promise.all([
    respond(HB, id, { action: 'accept', expected_version: 1 }),
    respond(HB, id, { action: 'accept', expected_version: 1 }),
  ]);
  const statuses = [r1.statusCode, r2.statusCode].sort();
  const winner = r1.statusCode === 200 ? r1 : r2;
  const loser = r1.statusCode === 200 ? r2 : r1;
  const row = (db.prepare('SELECT status, version, accepted_by FROM task_handoffs WHERE id = ?').get(id) as Json);
  expect(
    `并发双 accept 第 ${round + 1} 轮：恰 1 个 200、1 个 409 version_conflict，DB 最终 version=2`,
    statuses[0] === 200 && statuses[1] === 409 && loser.json()?.error === 'version_conflict' && loser.json()?.row?.version === 2 && row.status === 'accepted' && row.version === 2 && row.accepted_by === 'm-b' && winner.json()?.row?.version === 2,
    JSON.stringify({ s: statuses, loser: loser.body.slice(0, 160), row }),
  );
}

// ---- 并发：被指派人 accept 与创建人 withdraw 竞争，只能一个成功 ----
for (let round = 0; round < 3; round++) {
  const c = await postHandoff(HA, { title: `并发接受撤回-${round}`, source_id: `src-race-w-${round}`, assignee_id: 'm-b' });
  const id = c.json()?.row?.id;
  const [r1, r2] = await Promise.all([
    respond(HB, id, { action: 'accept', expected_version: 1 }),
    respond(HA, id, { action: 'withdraw', expected_version: 1 }),
  ]);
  const statuses = [r1.statusCode, r2.statusCode].sort();
  const loser = r1.statusCode === 200 ? r2 : r1;
  const row = (db.prepare('SELECT status, version FROM task_handoffs WHERE id = ?').get(id) as Json);
  expect(
    `并发 accept vs withdraw 第 ${round + 1} 轮：恰 1 个 200、1 个 409，DB 最终 version=2 且状态与赢家一致`,
    statuses[0] === 200 && statuses[1] === 409 && loser.json()?.error === 'version_conflict' && row.version === 2 && ['accepted', 'withdrawn'].includes(row.status),
    JSON.stringify({ s: statuses, loser: loser.body.slice(0, 160), row }),
  );
}

// ---- 列表：server-core 的通用资源路由能看到新表（信息性检查） ----
{
  const list = await app.inject({ method: 'GET', url: '/api/task-handoffs', headers: HA });
  const body = list.json();
  const rows = Array.isArray(body) ? body : Array.isArray(body?.rows) ? body.rows : Array.isArray(body?.items) ? body.items : Array.isArray(body?.data) ? body.data : [];
  const all = db.prepare('SELECT COUNT(*) AS n FROM task_handoffs').get() as { n: number };
  console.log(`INFO  GET /api/task-handoffs → status=${list.statusCode} rows=${rows.length} dbTotal=${all.n}`);
}

// =====================================================================================
// 二、固定开销：GET /api/fixed-costs/upcoming
// =====================================================================================
const TODAY = '2026-12-20';
const getUpcoming = (headers: Record<string, string>, query = '') =>
  app.inject({ method: 'GET', url: `/api/fixed-costs/upcoming${query}`, headers });

const insSub = db.prepare(
  `INSERT INTO subscriptions (id, name, amount, billing_cycle, next_billing_date, remind_days_before, is_active, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, 3, ?, ?, ?, ?)`,
);
const sub = (id: string, name: string, amount: number, cycle: string, next: string, active = 1, deletedAt: string | null = null): void => {
  insSub.run(id, name, amount, cycle, next, active, now, now, deletedAt);
};
const insRule = db.prepare(
  `INSERT INTO recurring_rules (id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, '固定', NULL, ?, ?, ?, ?, ?, ?, ?)`,
);
const rule = (id: string, owner: string, name: string, amount: number, type: string, day: number, start: string, end: string | null, active = 1, deletedAt: string | null = null): void => {
  insRule.run(id, owner, name, amount, type, day, start, end, active, now, now, deletedAt);
};
const insTxn = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, kind, counterparty, occurred_at, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, '固定', 'manual', 'confirmed', ?, ?, ?, ?, ?, ?, ?)`,
);
const txn = (id: string, owner: string, amount: number, type: string, kind: string, counterparty: string, occurredAt: string, deletedAt: string | null = null): void => {
  insTxn.run(id, owner, amount, type, null, kind, counterparty, occurredAt, now, now, deletedAt);
};

// 订阅（家庭共享）
sub('s1', '视频会员', 25, 'monthly', '2026-12-25'); // expected
sub('s2', '云盘年费', 68, 'yearly', '2026-01-01'); // → 2027-01-01 expected
sub('s3', '健身月卡', 100, 'monthly', '2026-12-05'); // 12-05 overdue、01-05 expected
sub('s4', '物业费', 180, 'monthly', '2026-12-15'); // 由 12-16 的 180 支出 → charged
sub('s5', '已停用订阅', 10, 'monthly', '2026-12-22', 0);
sub('s6', '坏日期订阅', 10, 'weekly', 'not-a-date');
sub('s7', '周刊', 9, 'weekly', '2026-12-18'); // 12-18 overdue + 12-25/01-01/01-08/01-15 expected
sub('s8', '季度保洁', 300, 'quarterly', '2026-11-30'); // 11-30 overdue（回看 31 天内）；下次 2027-02-28 出窗
sub('s9', '月租会员', 40, 'monthly', '2026-01-31'); // 锚点夹月：11-30 overdue、12-31 expected
sub('s10', '宽带', 99, 'monthly', '2026-12-10'); // 有 12-08 的 99 → 相差 2 天不算 → 12-10 overdue、01-10 expected
sub('s11', '精确金额会员', 59.99, 'monthly', '2026-12-22'); // 有 59.90 → 金额不等 → expected
sub('s12', '共享订阅X', 33, 'monthly', '2026-12-23'); // admin 无匹配 → expected；B 有同日 33 → charged
sub('s13', '转账不计', 77, 'monthly', '2026-12-28'); // 只有 kind=transfer → expected
sub('s14', '已删除订阅', 1, 'monthly', '2026-12-24', 1, now);

// 周期规则（按 owner 隔离）
rule('r1', adminId, '房租', 3000, 'expense', 1, '2026-01-01', null); // 12-01 overdue、01-01 expected
rule('r2', 'm-b', 'B的健身课', 50, 'expense', 25, '2026-01-01', null); // 仅 B 可见：11-25 overdue、12-25 expected
rule('r3', adminId, '工资', 8000, 'income', 1, '2026-01-01', null); // income → 跳过
rule('r4', adminId, '停用规则', 500, 'expense', 22, '2026-01-01', null, 0); // inactive → 跳过
rule('r5', adminId, '月末规则', 120, 'expense', 31, '2026-01-01', null); // 11-30 overdue、12-31 expected
rule('r6', adminId, '中途开始', 88, 'expense', 10, '2026-12-10', null); // 12-10 overdue、01-10 expected
rule('r7', adminId, '年底结束', 66, 'expense', 5, '2026-01-01', '2026-12-31'); // 12-05 overdue；01-05 已过 end_date
rule('r8', adminId, '已删除规则', 7, 'expense', 23, '2026-01-01', null, 1, now);

// 交易
txn('t-s4', adminId, 180, 'expense', 'payment', '物业', '2026-12-16T00:30:00'); // 北京日 12-16，距 12-15 一天 → charged
txn('t-s10', adminId, 99, 'expense', 'payment', '宽带', '2026-12-08T10:00:00'); // 距 12-10 两天 → 不匹配
txn('t-s11', adminId, 59.9, 'expense', 'payment', '会员', '2026-12-22T10:00:00'); // 金额不等
txn('t-s12-b', 'm-b', 33, 'expense', 'payment', '共享订阅X', '2026-12-23T10:00:00'); // 仅 B 的流水
txn('t-s13', adminId, 77, 'expense', 'transfer', '还款', '2026-12-28T10:00:00'); // transfer 不算

// 期望的 admin 清单（独立硬编码，用于核对 items 与 summary）
const expectedAdmin: Array<{ key: string; amount: number; status: 'expected' | 'charged' | 'overdue' }> = [
  { key: 'subscription:s1:2026-12-25', amount: 25, status: 'expected' },
  { key: 'subscription:s2:2027-01-01', amount: 68, status: 'expected' },
  { key: 'subscription:s3:2026-12-05', amount: 100, status: 'overdue' },
  { key: 'subscription:s3:2027-01-05', amount: 100, status: 'expected' },
  { key: 'subscription:s4:2026-12-15', amount: 180, status: 'charged' },
  { key: 'subscription:s4:2027-01-15', amount: 180, status: 'expected' },
  { key: 'subscription:s7:2026-12-18', amount: 9, status: 'overdue' },
  { key: 'subscription:s7:2026-12-25', amount: 9, status: 'expected' },
  { key: 'subscription:s7:2027-01-01', amount: 9, status: 'expected' },
  { key: 'subscription:s7:2027-01-08', amount: 9, status: 'expected' },
  { key: 'subscription:s7:2027-01-15', amount: 9, status: 'expected' },
  { key: 'subscription:s8:2026-11-30', amount: 300, status: 'overdue' },
  { key: 'subscription:s9:2026-11-30', amount: 40, status: 'overdue' },
  { key: 'subscription:s9:2026-12-31', amount: 40, status: 'expected' },
  { key: 'subscription:s10:2026-12-10', amount: 99, status: 'overdue' },
  { key: 'subscription:s10:2027-01-10', amount: 99, status: 'expected' },
  { key: 'subscription:s11:2026-12-22', amount: 59.99, status: 'expected' },
  { key: 'subscription:s12:2026-12-23', amount: 33, status: 'expected' },
  { key: 'subscription:s13:2026-12-28', amount: 77, status: 'expected' },
  { key: 'recurring:r1:2026-12-01', amount: 3000, status: 'overdue' },
  { key: 'recurring:r1:2027-01-01', amount: 3000, status: 'expected' },
  { key: 'recurring:r5:2026-11-30', amount: 120, status: 'overdue' },
  { key: 'recurring:r5:2026-12-31', amount: 120, status: 'expected' },
  { key: 'recurring:r6:2026-12-10', amount: 88, status: 'overdue' },
  { key: 'recurring:r6:2027-01-10', amount: 88, status: 'expected' },
  { key: 'recurring:r7:2026-12-05', amount: 66, status: 'overdue' },
];

{
  // 参数校验
  for (const bad of ['0', '91', 'abc', '-3', '1.5']) {
    const r = await getUpcoming(HA, `?days=${bad}&today=${TODAY}`);
    expect(`upcoming：days=${bad} 越界/非法 → 400`, r.statusCode === 400, `status=${r.statusCode} body=${r.body.slice(0, 160)}`);
  }
  const r14 = await getUpcoming(HA, `?days=14&today=${TODAY}`);
  const b14 = r14.json();
  expect('upcoming：days=14 → {from:"2026-12-20", to:"2027-01-02", days:14}', r14.statusCode === 200 && b14?.from === '2026-12-20' && b14?.to === '2027-01-02' && b14?.days === 14, `status=${r14.statusCode} body=${r14.body.slice(0, 200)}`);
  const keys14 = new Set<string>((b14?.items ?? []).map((i: Json) => String(i.key)));
  expect('upcoming：days=14 时 s2 的 2027-01-01 在窗内、r1 的 2027-01-01 在窗内、s3 的 2027-01-05 出窗', keys14.has('subscription:s2:2027-01-01') && keys14.has('recurring:r1:2027-01-01') && !keys14.has('subscription:s3:2027-01-05'), JSON.stringify([...keys14].filter((k) => k.includes('2027-01'))));
  const r1d = await getUpcoming(HA, `?days=1&today=${TODAY}`);
  const b1d = r1d.json();
  expect('upcoming：days=1 → from=to=今天，无 expected 项', r1d.statusCode === 200 && b1d?.from === TODAY && b1d?.to === TODAY && (b1d?.items ?? []).every((i: Json) => i.status !== 'expected'), `status=${r1d.statusCode} items=${(b1d?.items ?? []).map((i: Json) => i.key + ':' + i.status).join(',')}`);
}

{
  const res = await getUpcoming(HA, `?today=${TODAY}`);
  const body = res.json();
  expect('upcoming：默认 days=30 → {from:"2026-12-20", to:"2027-01-18", days:30}', res.statusCode === 200 && body?.from === '2026-12-20' && body?.to === '2027-01-18' && body?.days === 30, `status=${res.statusCode} body=${res.body.slice(0, 200)}`);
  const items: Json[] = body?.items ?? [];
  const byKey = new Map(items.map((i) => [i.key, i]));
  expect(`upcoming：item 数量与独立期望一致（${expectedAdmin.length} 项）`, items.length === expectedAdmin.length, `got=${items.length} keys=${items.map((i) => i.key).join(',')}`);
  expect('upcoming：每个 key 唯一', new Set(items.map((i: Json) => i.key)).size === items.length);
  let statusMismatch: string[] = [];
  for (const e of expectedAdmin) {
    const got = byKey.get(e.key);
    if (!got) {
      statusMismatch.push(`${e.key} 缺失`);
      continue;
    }
    if (got.status !== e.status || got.due_date !== e.key.split(':')[2] || Math.abs(Number(got.amount) - e.amount) > 1e-9 || !['subscription', 'recurring'].includes(got.kind) || !got.title) {
      statusMismatch.push(`${e.key} → ${JSON.stringify({ s: got.status, a: got.amount, d: got.due_date, k: got.kind })} 期望 ${JSON.stringify(e)}`);
    }
  }
  expect('upcoming：26 项的状态/到期日/金额/类型/标题逐项正确（含 overdue 回看、夹月、周/季/年展开、金额与日期容差、transfer 不计、owner 隔离、income/停用/删除/坏日期跳过）', statusMismatch.length === 0, statusMismatch.slice(0, 6).join(' | '));
  expect('upcoming：billing_cycle/income 被跳过的来源不出现', !items.some((i) => ['s5', 's6', 's14', 'r3', 'r4', 'r8', 'r2'].some((id) => String(i.key).includes(`:${id}:`))), items.filter((i) => /:(s5|s6|s14|r3|r4|r8|r2):/.test(i.key)).map((i) => i.key).join(','));
  expect('upcoming：s12 对 admin 为 expected（B 的流水不算）', byKey.get('subscription:s12:2026-12-23')?.status === 'expected', JSON.stringify(byKey.get('subscription:s12:2026-12-23')));

  // 汇总
  const exp: { expected: { total: number; count: number }; charged: { total: number; count: number }; overdue: { total: number; count: number } } = { expected: { total: 0, count: 0 }, charged: { total: 0, count: 0 }, overdue: { total: 0, count: 0 } };
  for (const e of expectedAdmin) {
    exp[e.status].total += e.amount;
    exp[e.status].count += 1;
  }
  const sum = body?.summary ?? {};
  const near = (a: unknown, b: number) => typeof a === 'number' && Math.abs(a - b) < 0.005;
  expect(
    `upcoming：summary = {expected_total:${exp.expected.total.toFixed(2)}, charged_total:${exp.charged.total.toFixed(2)}, overdue_total:${exp.overdue.total.toFixed(2)}, overdue_count:${exp.overdue.count}, expected_count:${exp.expected.count}}`,
    near(sum.expected_total, exp.expected.total) && near(sum.charged_total, exp.charged.total) && near(sum.overdue_total, exp.overdue.total) && sum.overdue_count === exp.overdue.count && sum.expected_count === exp.expected.count,
    JSON.stringify(sum),
  );
  expect('upcoming：summary.total 如存在则等于三类合计', sum.total === undefined || near(sum.total, exp.expected.total + exp.charged.total + exp.overdue.total), JSON.stringify(sum));
  // 金额两位小数以内
  expect('upcoming：所有 item.amount 为数字且最多两位小数', items.every((i) => typeof i.amount === 'number' && Number.isFinite(i.amount) && Math.abs(i.amount * 100 - Math.round(i.amount * 100)) < 1e-6));
  // 排序：按 due_date 升序（同日内 kind/title 稳定）
  const dues = items.map((i) => String(i.due_date));
  expect('upcoming：items 按 due_date 升序排列', dues.every((d, i) => i === 0 || dues[i - 1]! <= d), dues.join(','));
}

{
  // 成员 B：看到全部共享订阅 + 自己的 r2（不含 admin 的周期规则）；s12 被自己的流水标记为 charged；r2 的 11-25 为 overdue
  const res = await getUpcoming(HB, `?today=${TODAY}`);
  const body = res.json();
  const items: Json[] = body?.items ?? [];
  const byKey = new Map(items.map((i) => [i.key, i]));
  expect('upcoming(B)：200，包含共享订阅 s1 与自己的 r2（11-25 overdue、12-25 expected）', res.statusCode === 200 && byKey.get('subscription:s1:2026-12-25')?.status === 'expected' && byKey.get('recurring:r2:2026-11-25')?.status === 'overdue' && byKey.get('recurring:r2:2026-12-25')?.status === 'expected', `status=${res.statusCode} body=${res.body.slice(0, 240)}`);
  expect('upcoming(B)：s12 被 B 自己的 33 元支出标记为 charged', byKey.get('subscription:s12:2026-12-23')?.status === 'charged', JSON.stringify(byKey.get('subscription:s12:2026-12-23')));
  expect('upcoming(B)：看不到管理员自己的周期规则 r1/r5/r6/r7', !items.some((i) => /:(r1|r5|r6|r7):/.test(i.key)), items.filter((i) => /:(r1|r5|r6|r7):/.test(i.key)).map((i) => i.key).join(','));
  expect('upcoming(B)：admin 的物业费流水不会把 s4 标成 charged（s4 对 B 仍是 overdue）', byKey.get('subscription:s4:2026-12-15')?.status === 'overdue', JSON.stringify(byKey.get('subscription:s4:2026-12-15')));
  const summary = body?.summary ?? {};
  expect('upcoming(B)：summary 与 B 自己的 items 一致', summary.overdue_count === items.filter((i) => i.status === 'overdue').length && summary.expected_count === items.filter((i) => i.status === 'expected').length && Math.abs(summary.charged_total - 33) < 0.005, JSON.stringify(summary));
}

{
  // 未鉴权
  const res = await app.inject({ method: 'GET', url: '/api/fixed-costs/upcoming' });
  expect('upcoming：无 API Key → 401', res.statusCode === 401, `status=${res.statusCode} body=${res.body.slice(0, 120)}`);
}

// =====================================================================================
// 三、今日待核对：GET /api/reconcile/today
// =====================================================================================
const bjToday = new Date(Date.now() + 8 * 3600 * 1000).toISOString().slice(0, 10);
const bjAt = (hhmm: string): string => `${bjToday}T${hhmm}:00+08:00`;

const insPe = db.prepare(
  `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger, channel, source, merchant, counterparty, note, occurred_at, linked_txn_id, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, 0, 'manual', 'manual', ?, ?, ?, ?, ?, ?, ?, ?)`,
);
insPe.run('e1', adminId, 'payment', 'expense', 'pending', 2340, 0, '滴滴出行', null, null, bjAt('08:00'), null, now, now, null);
insPe.run('e2', adminId, 'red_packet', 'income', 'pending', null, 1, null, null, '来自小明', bjAt('08:30'), null, now, now, null);
insPe.run('e3', adminId, 'payment', 'expense', 'pending', 5000, 0, '京东', null, null, bjAt('11:00'), 't-linked', now, now, null);
insPe.run('e4', 'm-b', 'payment', 'expense', 'pending', 2000, 0, '美团', null, null, bjAt('09:00'), null, now, now, null);
insPe.run('e5', adminId, 'payment', 'expense', 'recorded', 1000, 0, '已入账', null, null, bjAt('07:00'), null, now, now, null);
insPe.run('e6', adminId, 'payment', 'expense', 'pending', 800, 0, '已删事件', null, null, bjAt('07:30'), null, now, now, now);

txn('t-pending', adminId, 45.5, 'expense', 'payment', '便利店', bjAt('09:00'));
db.prepare(`UPDATE transactions SET confirm_status = 'pending' WHERE id = 't-pending'`).run();
txn('t-linked', adminId, 50, 'expense', 'payment', '支付订单', bjAt('10:59'));
txn('t-dupA1', adminId, 68, 'expense', 'payment', '餐厅A', bjAt('12:00'));
txn('t-dupA2', adminId, 68, 'expense', 'payment', '餐厅B', bjAt('12:05'));
txn('t-income', adminId, 68, 'income', 'refund', '退款', bjAt('12:06'));
txn('t-dupB1', adminId, 12.5, 'expense', 'payment', ' Same Shop ', bjAt('14:00'));
txn('t-dupB2', adminId, 13, 'expense', 'payment', 'same shop', bjAt('15:00'));
txn('t-both1', adminId, 30, 'expense', 'payment', '超市X', bjAt('16:00'));
txn('t-both2', adminId, 30, 'expense', 'payment', '超市X', bjAt('16:03'));
db.prepare(`UPDATE transactions SET confirm_status = 'pending' WHERE id IN ('t-both1','t-both2')`).run();
txn('t-pay', adminId, 500, 'expense', 'payment', '信用卡还款', bjAt('13:00'));
txn('t-transfer', adminId, 500, 'expense', 'transfer', '信用卡还款', bjAt('13:00'));
txn('t-del1', adminId, 77, 'expense', 'payment', '已删店', bjAt('17:00'));
txn('t-del2', adminId, 77, 'expense', 'payment', '已删店', bjAt('17:02'), now);
txn('t-b-pending', 'm-b', 20, 'expense', 'payment', 'B的待确认', bjAt('10:00'));
db.prepare(`UPDATE transactions SET confirm_status = 'pending' WHERE id = 't-b-pending'`).run();
const getReconcile = (headers: Record<string, string>) => app.inject({ method: 'GET', url: '/api/reconcile/today', headers });

{
  const res = await getReconcile(HA);
  const body = res.json();
  const items: Json[] = body?.items ?? [];
  const byKey = new Map(items.map((i) => [i.key, i]));
  expect('reconcile：200 {date=北京今日, items, needs_me_count, retrying_count}', res.statusCode === 200 && body?.date === bjToday && Array.isArray(body?.items) && typeof body?.needs_me_count === 'number' && typeof body?.retrying_count === 'number', `status=${res.statusCode} date=${body?.date} expected=${bjToday} body=${res.body.slice(0, 240)}`);
  const keys = items.map((i) => i.key);
  expect('reconcile：admin items key 集合精确匹配（8 条待我处理）', items.length === 8 && new Set(keys).size === 8 && ['payment_event:e1', 'payment_event:e2', 'payment_event:e3', 'transaction:t-pending', 'transaction:t-both1', 'transaction:t-dupA2', 'transaction:t-dupB2', 'transaction:t-both2'].every((k) => byKey.has(k)), `got=${keys.join(',')}`);
  expect('reconcile：needs_me_count=8、retrying_count=0（当前 schema 无系统重试态）', body?.needs_me_count === 8 && body?.retrying_count === 0, JSON.stringify({ n: body?.needs_me_count, r: body?.retrying_count }));

  const e1 = byKey.get('payment_event:e1');
  expect('reconcile：待处理支付事件 → kind=payment_pending、status=needs_me、amount=23.4、title=滴滴出行、source_id=e1', e1?.kind === 'payment_pending' && e1?.status === 'needs_me' && e1?.amount === 23.4 && e1?.title === '滴滴出行' && e1?.source_id === 'e1' && Boolean(e1?.occurred_at), JSON.stringify(e1));
  const e2 = byKey.get('payment_event:e2');
  expect('reconcile：待补金额事件 → payment_pending、needs_me、无 amount、title 回退到备注“来自小明”', e2?.kind === 'payment_pending' && e2?.status === 'needs_me' && e2?.amount === undefined && e2?.title === '来自小明', JSON.stringify(e2));
  const e3 = byKey.get('payment_event:e3');
  expect('reconcile：待处理事件 → amount=50；其 linked_txn_id 指向的 t-linked 不单独列出', e3?.kind === 'payment_pending' && e3?.amount === 50 && !byKey.has('transaction:t-linked'), JSON.stringify(e3));
  const tp = byKey.get('transaction:t-pending');
  expect('reconcile：confirm_status=pending 的交易 → kind=bill_pending、status=needs_me、amount=45.5', tp?.kind === 'bill_pending' && tp?.status === 'needs_me' && tp?.amount === 45.5 && tp?.source_id === 't-pending' && tp?.title === '便利店', JSON.stringify(tp));
  const da = byKey.get('transaction:t-dupA2');
  expect('reconcile：10 分钟内同额同方向 → 仅后发生的 t-dupA2 为 duplicate_suspect（t-dupA1 不列）', da?.kind === 'duplicate_suspect' && da?.status === 'needs_me' && da?.amount === 68 && da?.source_id === 't-dupA2' && !byKey.has('transaction:t-dupA1'), JSON.stringify(da));
  const db2 = byKey.get('transaction:t-dupB2');
  expect('reconcile：同商户（去空白/忽略大小写）同日多笔 → 仅后发生的 t-dupB2 为 duplicate_suspect（t-dupB1 不列）', db2?.kind === 'duplicate_suspect' && db2?.status === 'needs_me' && db2?.source_id === 't-dupB2' && !byKey.has('transaction:t-dupB1'), JSON.stringify(db2));
  const tb1 = byKey.get('transaction:t-both1');
  const tb2 = byKey.get('transaction:t-both2');
  expect('reconcile：既待确认又疑似重复 → 最早一笔为 bill_pending，后一笔只出一条 duplicate_suspect', tb1?.kind === 'bill_pending' && tb2?.kind === 'duplicate_suspect' && !keys.includes('transaction:t-both2#pending'), JSON.stringify({ tb1, tb2 }));
  expect('reconcile：transfer（还信用卡）不参与疑似重复（t-pay 不列）、income 不与 expense 撞单（t-income 不列）、已删除交易不列（t-del1 不列）、recorded/已删事件不列', !byKey.has('transaction:t-pay') && !byKey.has('transaction:t-income') && !byKey.has('transaction:t-del1') && !byKey.has('payment_event:e5') && !byKey.has('payment_event:e6'), ['t-pay', 't-income', 't-del1', 'e5', 'e6'].filter((id) => keys.some((k) => k.endsWith(':' + id))).join(','));
  expect('reconcile：所有条目含 key/kind/title/status，金额为两位小数以内数字', items.every((i) => typeof i.key === 'string' && typeof i.kind === 'string' && typeof i.title === 'string' && ['needs_me', 'system_retrying'].includes(i.status) && (i.amount === undefined || (typeof i.amount === 'number' && Math.abs(i.amount * 100 - Math.round(i.amount * 100)) < 1e-6))));
  const firstRetry = items.findIndex((i) => i.status === 'system_retrying');
  const lastNeeds = items.map((i) => i.status).lastIndexOf('needs_me');
  expect('reconcile：needs_me 排在 system_retrying 之前', firstRetry === -1 || lastNeeds < firstRetry);

  // 幂等：再调一次结果相同
  const again = await getReconcile(HA);
  expect('reconcile：只读幂等（连续两次结果完全一致）', again.statusCode === 200 && JSON.stringify(again.json()) === JSON.stringify(body));

  // 成员 B：只看到自己的 2 条（e4 + t-b-pending）
  const rb = await getReconcile(HB);
  const bb = rb.json();
  const kb = (bb?.items ?? []).map((i: Json) => i.key);
  expect('reconcile(B)：只返回自己的待办 → payment_event:e4、transaction:t-b-pending，共 2 条 needs_me', rb.statusCode === 200 && kb.length === 2 && kb.includes('payment_event:e4') && kb.includes('transaction:t-b-pending') && kb.includes('transaction:t-b-pending') && bb?.needs_me_count === 2 && bb?.retrying_count === 0, `keys=${kb.join(',')} counts=${JSON.stringify({ n: bb?.needs_me_count, r: bb?.retrying_count })}`);
  expect('reconcile(B)：看不到 admin 的任何条目', !kb.some((k: string) => ['payment_event:e1', 'transaction:t-pending', 'transaction:t-dupA2'].includes(k)), kb.join(','));

  // 未鉴权
  const noAuth = await app.inject({ method: 'GET', url: '/api/reconcile/today' });
  expect('reconcile：无 API Key → 401', noAuth.statusCode === 401, `status=${noAuth.statusCode}`);
}

// =====================================================================================
const failed = checks.filter((c) => !c.ok).length;
console.log(`\n${checks.length - failed}/${checks.length} passed`);
await app.close();
closeDb();
rmSync(tmp, { recursive: true, force: true });
process.exit(failed ? 1 : 0);
