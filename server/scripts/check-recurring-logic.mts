/**
 * LifeOS 1.5.1 周期账 · 离线验收脚本
 *
 * 覆盖：
 *  1. runRecurringGeneration 纯逻辑：北京时间日界、day_of_month=31 在 2 月夹取到 28/29、15 日触达、
 *     停用/已结束/未开始/软删不生成、end_date 当日可生成、闰年 2 月 29 与平年 2 月 28
 *  2. dedup 格式 recurring:<ruleId>:<yyyymmdd>、生成行字段（source/confirm_status/occurred_at/owner/amount/type/category/note）
 *  3. 同日重复运行幂等（created/skipped）、删除/停用后不再生成
 *  4. POST /api/recurring/run 路由（真实 Fastify + inject）200 幂等、未认证 401、query token 不被该路径接受
 *
 * 运行：npx tsx scripts/check-recurring-logic.mts （或编译到临时目录后 node 执行）
 * 只使用临时目录里的 SQLite，不触碰真实 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-recurring-'));
process.env['DB_PATH'] = join(tmpDir, 'recurring.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-recurring-check-0123456789abcdef';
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
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { runRecurringGeneration, recurringDedupHash, shanghaiToday } = await import('../src/lib/recurring.js');

type Json = Record<string, any>;

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, '管理员账号应已创建');
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const OWNER = admin.id as string;

// ---- 迷你测试框架 ----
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

// ---- 夹具 ----
function insertRule(o: {
  id: string;
  name?: string;
  amount?: number;
  type?: 'expense' | 'income';
  category?: string | null;
  note?: string | null;
  day: number;
  start?: string;
  end?: string | null;
  active?: 0 | 1;
  deleted?: boolean;
  owner?: string;
}): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO recurring_rules
       (id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    o.id,
    o.owner ?? OWNER,
    o.name ?? o.id,
    o.amount ?? 100,
    o.type ?? 'expense',
    o.category ?? null,
    o.note ?? null,
    o.day,
    o.start ?? '2026-01-01',
    o.end ?? null,
    o.active ?? 1,
    ts,
    ts,
    o.deleted ? ts : null,
  );
}
const rowsOfRule = (ruleId: string): Json[] =>
  db.prepare(`SELECT * FROM transactions WHERE dedup_hash LIKE ? ORDER BY occurred_at ASC`).all(`recurring:${ruleId}:%`) as Json[];
const txCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM transactions`).get() as Json).c as number;

// ===========================================================================
section('1. 日期工具：北京时间日界与 dedup 格式');
await check('shanghaiToday 按 UTC+8 取日期（UTC 16:00 后即次日）', () => {
  assert.equal(shanghaiToday(new Date('2026-02-28T04:00:00Z')).ymd, '2026-02-28');
  assert.equal(shanghaiToday(new Date('2026-02-27T15:59:59Z')).ymd, '2026-02-27');
  assert.equal(shanghaiToday(new Date('2026-02-27T16:00:00Z')).ymd, '2026-02-28');
});
await check('recurringDedupHash = recurring:<ruleId>:<yyyymmdd>', () => {
  assert.equal(recurringDedupHash('rule-31', '2026-02-28'), 'recurring:rule-31:20260228');
  assert.equal(recurringDedupHash('abc', '20280229'), 'recurring:abc:20280229');
});

// ===========================================================================
section('2. 多条规则在 2026-02-28（非闰年 2 月）生成');
insertRule({ id: 'rule-31', name: '房租', amount: 2500, type: 'expense', category: '居住', note: '每月 31 日', day: 31 });
insertRule({ id: 'rule-15', name: '工资', amount: 12345.67, type: 'income', category: '工资', day: 15 });
insertRule({ id: 'rule-inactive', day: 28, active: 0 });
insertRule({ id: 'rule-ended', day: 28, end: '2026-02-27' });
insertRule({ id: 'rule-future', day: 28, start: '2026-03-01' });
insertRule({ id: 'rule-lastday', day: 28, end: '2026-02-28' });
insertRule({ id: 'rule-deleted', day: 28, deleted: true });

const NOW_0228 = new Date('2026-02-28T04:00:00Z');
await check('2026-02-28：仅 rule-31（夹取到 28 日）与 rule-lastday（end_date 当日）生成 → {created:2, skipped:0}', () => {
  const res = runRecurringGeneration(db, NOW_0228);
  assert.deepEqual(res, { created: 2, skipped: 0 });
});
await check('生成行字段：source=recurring / confirmed / occurred_at UTC ISO 当日零点 / owner / amount / type / category', () => {
  const r = rowsOfRule('rule-31');
  assert.equal(r.length, 1);
  const row = r[0]!;
  assert.equal(row.owner_id, OWNER);
  assert.equal(row.source, 'recurring');
  assert.equal(row.confirm_status, 'confirmed');
  assert.equal(row.dedup_hash, 'recurring:rule-31:20260228');
  assert.equal(row.amount, 2500);
  assert.equal(row.type, 'expense');
  assert.equal(row.category, '居住');
  assert.ok(String(row.note).includes('房租') && String(row.note).includes('每月 31 日'), 'note 应含规则名与备注');
  assert.equal(row.occurred_at, '2026-02-28T00:00:00.000Z');
  assert.ok(row.created_at && row.updated_at, 'created_at/updated_at 应写入');
  const r2 = rowsOfRule('rule-lastday')[0]!;
  assert.equal(r2.dedup_hash, 'recurring:rule-lastday:20260228');
  assert.equal(r2.occurred_at, '2026-02-28T00:00:00.000Z');
});
await check('未触达/停用/已结束/未开始/软删规则均未生成', () => {
  for (const id of ['rule-15', 'rule-inactive', 'rule-ended', 'rule-future', 'rule-deleted']) {
    assert.equal(rowsOfRule(id).length, 0, `${id} 不应生成`);
  }
});

await check('同日再次运行幂等 → {created:0, skipped:2}，行数不变', () => {
  const before = txCount();
  const res = runRecurringGeneration(db, NOW_0228);
  assert.deepEqual(res, { created: 0, skipped: 2 });
  assert.equal(txCount(), before);
});
await check('同一天不同时刻再次运行仍幂等（created:0）', () => {
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-02-28T15:59:00Z')), { created: 0, skipped: 2 });
});

// ===========================================================================
section('3. 其它日期：15 日、31 日、平年/闰年 2 月、已结束/未开始');
await check('2026-03-15：rule-15 生成，rule-31 不动', () => {
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-03-15T04:00:00Z')), { created: 1, skipped: 0 });
  const r = rowsOfRule('rule-15');
  assert.equal(r.length, 1);
  assert.equal(r[0]!.dedup_hash, 'recurring:rule-15:20260315');
  assert.equal(r[0]!.type, 'income');
  assert.equal(r[0]!.amount, 12345.67);
  assert.equal(r[0]!.occurred_at, '2026-03-15T00:00:00.000Z');
  assert.equal(rowsOfRule('rule-31').length, 1);
});
await check('2026-03-28：rule-lastday 已过期不再生成；rule-future 已开始 → 只生成 rule-future', () => {
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-03-28T04:00:00Z')), { created: 1, skipped: 0 });
  assert.equal(rowsOfRule('rule-lastday').length, 1);
  assert.equal(rowsOfRule('rule-future').length, 1);
  assert.equal(rowsOfRule('rule-future')[0]!.dedup_hash, 'recurring:rule-future:20260328');
});
await check('2026-03-31：rule-31 在 31 日当天生成 → recurring:rule-31:20260331', () => {
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-03-31T04:00:00Z')), { created: 1, skipped: 0 });
  assert.equal(rowsOfRule('rule-31').length, 2);
  assert.ok(db.prepare(`SELECT 1 FROM transactions WHERE dedup_hash = 'recurring:rule-31:20260331'`).get());
});
await check('2027-02-28（平年）：rule-31 夹取到 28 日 → recurring:rule-31:20270228；rule-future 同日 28 也生成', () => {
  const res = runRecurringGeneration(db, new Date('2027-02-28T04:00:00Z'));
  assert.deepEqual(res, { created: 2, skipped: 0 });
  assert.ok(db.prepare(`SELECT 1 FROM transactions WHERE dedup_hash = 'recurring:rule-31:20270228'`).get());
  assert.equal(rowsOfRule('rule-future').length, 2);
});
await check('2028-02-29（闰年）：rule-31 夹取到 29 日 → recurring:rule-31:20280229；28 日规则当天不触发', () => {
  const beforeFuture = rowsOfRule('rule-future').length;
  assert.deepEqual(runRecurringGeneration(db, new Date('2028-02-29T04:00:00Z')), { created: 1, skipped: 0 });
  assert.ok(db.prepare(`SELECT 1 FROM transactions WHERE dedup_hash = 'recurring:rule-31:20280229'`).get());
  assert.equal(rowsOfRule('rule-future').length, beforeFuture);
});
await check('2028-02-28：28 日规则正常触发，31 日规则不触发（夹取只在当月最后一天）', () => {
  const before31 = rowsOfRule('rule-31').length;
  assert.deepEqual(runRecurringGeneration(db, new Date('2028-02-28T04:00:00Z')), { created: 1, skipped: 0 });
  assert.equal(rowsOfRule('rule-31').length, before31);
  assert.equal(rowsOfRule('rule-future').length, 3);
});

// ===========================================================================
section('4. 北京时间日界');
await check('UTC 2028-03-30T15:59Z（北京 3/30 23:59）不生成；16:05Z（北京 3/31 00:05）生成 rule-31 :20280331', () => {
  const before = rowsOfRule('rule-31').length;
  assert.deepEqual(runRecurringGeneration(db, new Date('2028-03-30T15:59:00Z')), { created: 0, skipped: 0 });
  assert.equal(rowsOfRule('rule-31').length, before);
  assert.deepEqual(runRecurringGeneration(db, new Date('2028-03-30T16:05:00Z')), { created: 1, skipped: 0 });
  assert.ok(db.prepare(`SELECT 1 FROM transactions WHERE dedup_hash = 'recurring:rule-31:20280331'`).get());
});

// ===========================================================================
section('5. 删除/停用后不再生成');
insertRule({ id: 'rule-off', day: 10 });
insertRule({ id: 'rule-toggle', day: 10 });
insertRule({ id: 'rule-del', day: 10 });
await check('2026-04-10：rule-off / rule-toggle / rule-del 三条 day=10 规则生成', () => {
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-04-10T04:00:00Z')), { created: 3, skipped: 0 });
  for (const id of ['rule-off', 'rule-toggle', 'rule-del']) assert.equal(rowsOfRule(id).length, 1);
});
await check('停用 rule-toggle、软删 rule-del 后，2026-05-10 只生成 rule-off', () => {
  db.prepare(`UPDATE recurring_rules SET is_active = 0 WHERE id = 'rule-toggle'`).run();
  db.prepare(`UPDATE recurring_rules SET deleted_at = ? WHERE id = 'rule-del'`).run(nowIso());
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-05-10T04:00:00Z')), { created: 1, skipped: 0 });
  assert.equal(rowsOfRule('rule-off').length, 2);
  assert.equal(rowsOfRule('rule-toggle').length, 1);
  assert.equal(rowsOfRule('rule-del').length, 1);
});
await check('再停用 rule-off 后，2026-06-10 不生成任何行 → {created:0, skipped:0}', () => {
  db.prepare(`UPDATE recurring_rules SET is_active = 0 WHERE id = 'rule-off'`).run();
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-06-10T04:00:00Z')), { created: 0, skipped: 0 });
  assert.equal(rowsOfRule('rule-off').length, 2);
});
await check('软删 rule-off 后重新启用也不生成', () => {
  db.prepare(`UPDATE recurring_rules SET deleted_at = ? WHERE id = 'rule-off'`).run(nowIso());
  db.prepare(`UPDATE recurring_rules SET is_active = 1 WHERE id = 'rule-off'`).run();
  assert.deepEqual(runRecurringGeneration(db, new Date('2026-07-10T04:00:00Z')), { created: 0, skipped: 0 });
  assert.equal(rowsOfRule('rule-off').length, 2);
});

// ===========================================================================
section('6. POST /api/recurring/run 路由（今日 = 真实北京时间）');
db.prepare(`UPDATE recurring_rules SET is_active = 0 WHERE 1 = 1`).run();
const today = shanghaiToday(new Date());
insertRule({ id: 'rule-today', name: '路由测试', day: Number(today.ymd.slice(8, 10)), start: '2000-01-01' });
const todayDedup = `recurring:rule-today:${today.ymd.replace(/-/g, '')}`;

await check('未携带认证 → 401（POST /api/recurring/run）', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/recurring/run' });
  assert.equal(res.statusCode, 401);
});
await check('query token 不被 /api/recurring/run 接受 → 401', async () => {
  const res = await app.inject({ method: 'POST', url: `/api/recurring/run?token=${ADMIN_KEY}` });
  assert.equal(res.statusCode, 401);
});
await check('首次 POST /api/recurring/run（x-api-key）→ 200 {created:1, skipped:0}', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/recurring/run', headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(res.statusCode, 200, res.body);
  assert.deepEqual(res.json(), { created: 1, skipped: 0 });
  const row = db.prepare(`SELECT * FROM transactions WHERE dedup_hash = ?`).get(todayDedup) as Json;
  assert.ok(row, '应生成今日周期账行');
  assert.equal(row.source, 'recurring');
  assert.equal(row.confirm_status, 'confirmed');
  assert.equal(row.owner_id, OWNER);
});
await check('再次 POST /api/recurring/run → 200 {created:0, skipped:1} 幂等', async () => {
  const res = await app.inject({ method: 'POST', url: '/api/recurring/run', headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(res.statusCode, 200, res.body);
  assert.deepEqual(res.json(), { created: 0, skipped: 1 });
});
await check('停用 rule-today 后 POST → {created:0, skipped:0}', async () => {
  db.prepare(`UPDATE recurring_rules SET is_active = 0 WHERE id = 'rule-today'`).run();
  const res = await app.inject({ method: 'POST', url: '/api/recurring/run', headers: { 'x-api-key': ADMIN_KEY } });
  assert.equal(res.statusCode, 200, res.body);
  assert.deepEqual(res.json(), { created: 0, skipped: 0 });
});

// ===========================================================================
section('7. app.ts query-token 钩子：仅 GET 的 /api/export/ics 与 /dashboard 前缀');
await check('GET /api/me?token=<key> 不接受 query token → 401', async () => {
  const res = await app.inject({ method: 'GET', url: `/api/me?token=${ADMIN_KEY}` });
  assert.equal(res.statusCode, 401);
});
await check('GET /api/export/ics?token=<key> 通过鉴权钩子（非 401）', async () => {
  const res = await app.inject({ method: 'GET', url: `/api/export/ics?token=${ADMIN_KEY}` });
  assert.notEqual(res.statusCode, 401, res.body);
});
await check('GET /dashboard?token=<key> 通过鉴权钩子（非 401）；无 token → 401', async () => {
  const ok = await app.inject({ method: 'GET', url: `/dashboard?token=${ADMIN_KEY}` });
  assert.notEqual(ok.statusCode, 401, ok.body);
  const bad = await app.inject({ method: 'GET', url: '/dashboard' });
  assert.equal(bad.statusCode, 401);
});
await check('POST /api/export/ics?token=<key> 不接受 query token → 401', async () => {
  const res = await app.inject({ method: 'POST', url: `/api/export/ics?token=${ADMIN_KEY}` });
  assert.equal(res.statusCode, 401);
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
