/**
 * C 批「家庭任务扩展」集成测试（LifeOS 2.6.x）
 * 运行：cd server && npx tsx --test test/family-tasks.test.ts
 *
 * 覆盖：
 *  - 家务轮值冲突检测（模板 + 例外 override/cancel、跨天班次）；冲突只见于当次轮值人
 *  - 家庭视图不出现排班名称/备注/私人原因
 *  - 单次换班：发起/接受/拒绝/撤回/超时；只改当次 occurrence，rotation_json 不变，后续周仍按原轮值
 *  - 重复 accept、expected_version 冲突、跨成员越权
 *  - 车辆共享跑腿：候选条目、只共享显式选择的备注、不泄露车牌/其他备注、开放池认领并发仅一个成功
 *  - 完成：关联车主本人支出、推进下一次维护日期；取消保留原到期日与私有维护记录
 *  - 提醒去重助手：同 object+stage 单 pending；claim/complete 取消 pending；到期列表权限
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-family-tasks-test-'));
const ADMIN_KEY = 'lof_ft_admin_key_0123456789abcdef0123';
process.env.DB_PATH = join(TEST_ROOT, 'family-tasks.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { registerFamilyTasksRoutes } = await import('../src/routes/family-tasks.js');
const { HttpError } = await import('../src/lib/sync.js');
const ft = await import('../src/lib/family-tasks.js');
const { shanghaiYmd, shanghaiWeekStartYmd, addDaysYmd } = await import('../src/lib/period.js');

type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any
type Member = { id: string; name: string; role: string; key: string };

bootstrapAdmin();
const app = await buildApp();
if (!app.hasRoute({ method: 'GET', url: '/api/family-tasks/chores' })) {
  registerFamilyTasksRoutes(app);
}
await app.ready();
const db = getDb();
const adminRow = findMemberByKey(ADMIN_KEY)!;

const TODAY = shanghaiYmd();
const MONDAY = shanghaiWeekStartYmd(TODAY);
const NEXT_MONDAY = addDaysYmd(MONDAY, 7);
const WEEK2_MONDAY = addDaysYmd(MONDAY, 14);
const NOW_ISO = new Date().toISOString();

test.after(async () => {
  try {
    await app.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

async function call(key: string, method: string, url: string, payload?: unknown): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method: method as Json,
    url,
    headers,
    ...(payload !== undefined ? { payload: payload as Json } : {}),
  });
  let body: Json = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, raw: res.body };
}

async function createMember(name: string): Promise<Member> {
  const res = await call(ADMIN_KEY, 'POST', '/api/members', { name });
  assert.equal(res.status, 201, res.raw);
  return { id: res.body.id, name: res.body.name, role: res.body.role, key: res.body.api_key };
}

// ---------------------------------------------------------------------------
// 种子数据小工具
// ---------------------------------------------------------------------------

function insertChore(title: string, rotation: string[], anchor: string): string {
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO chores (id, title, rotation_json, week_anchor, notes, created_at, updated_at, deleted_at, change_seq)
     VALUES (?, ?, ?, ?, NULL, ?, ?, NULL, 0)`,
  ).run(id, title, JSON.stringify(rotation), anchor, ts, ts);
  return id;
}

function insertShiftTemplate(
  ownerId: string,
  p: { name: string; start_time: string; end_time: string; start_date: string; cycle_days?: number; notes?: string | null; is_active?: number; cross_day?: number },
): string {
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO shift_templates
       (id, owner_id, name, start_time, end_time, cross_day, start_date, cycle_days, color, notes, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, NULL)`,
  ).run(
    id,
    ownerId,
    p.name,
    p.start_time,
    p.end_time,
    p.cross_day ?? 0,
    p.start_date,
    p.cycle_days ?? 7,
    p.notes ?? null,
    p.is_active ?? 1,
    ts,
    ts,
  );
  return id;
}

function insertShiftException(
  ownerId: string,
  templateId: string,
  date: string,
  kind: 'override' | 'cancel' | 'swap',
  overrideStart: string | null = null,
  overrideEnd: string | null = null,
  note: string | null = null,
): void {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO shift_exceptions (id, owner_id, template_id, date, kind, override_start, override_end, note, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
  ).run(randomUUID(), ownerId, templateId, date, kind, overrideStart, overrideEnd, note, ts, ts);
}

function insertVehicle(ownerId: string, p: Record<string, any>): string { // eslint-disable-line @typescript-eslint/no-explicit-any
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO vehicles
       (id, owner_id, name, plate_no, purchase_date, insurance_expiry, inspection_expiry, etc_expiry, maintenance_next_km, maintenance_next_date,
        current_km, violations_notes, notes, created_at, updated_at, deleted_at, change_seq)
     VALUES (?, ?, ?, ?, NULL, ?, ?, ?, NULL, ?, NULL, ?, ?, ?, ?, NULL, 0)`,
  ).run(
    id,
    ownerId,
    p.name,
    p.plate_no ?? null,
    p.insurance_expiry ?? null,
    p.inspection_expiry ?? null,
    p.etc_expiry ?? null,
    p.maintenance_next_date ?? null,
    p.violations_notes ?? null,
    p.notes ?? null,
    ts,
    ts,
  );
  return id;
}

function insertPlan(
  ownerId: string,
  assetId: string,
  title: string,
  p: { interval_days: number; next_due_date: string | null; notes?: string | null; schedule_type?: string },
): string {
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO asset_maintenance_plans
       (id, asset_id, owner_id, title, schedule_type, interval_days, next_due_date, last_done_at, default_assignee_id, notes, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, NULL)`,
  ).run(id, assetId, ownerId, title, p.schedule_type ?? 'fixed_interval', p.interval_days, p.next_due_date, p.notes ?? null, ts, ts);
  return id;
}

function insertMaintenanceLog(planId: string, assetId: string, doneAt: string): void {
  db.prepare(
    `INSERT INTO asset_maintenance_logs (id, plan_id, asset_id, done_at, done_by, cost_cents, note, created_at)
     VALUES (?, ?, ?, ?, NULL, NULL, NULL, ?)`,
  ).run(randomUUID(), planId, assetId, doneAt, new Date().toISOString());
}

function insertTransaction(ownerId: string, amount: number, type: 'expense' | 'income' = 'expense'): string {
  const id = randomUUID();
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, source, confirm_status, kind, is_shared, occurred_at, created_at, updated_at, change_seq)
     VALUES (?, ?, ?, ?, 'manual', 'confirmed', 'payment', 0, ?, ?, ?, 0)`,
  ).run(id, ownerId, amount, type, ts, ts, ts);
  return id;
}

function reminderRows(objectType: string, objectId?: string): Json[] {
  if (objectId !== undefined) {
    return db
      .prepare('SELECT * FROM family_task_reminders WHERE object_type = ? AND object_id = ? ORDER BY created_at ASC, id ASC')
      .all(objectType, objectId) as Json[];
  }
  return db.prepare('SELECT * FROM family_task_reminders WHERE object_type = ? ORDER BY created_at ASC, id ASC').all(objectType) as Json[];
}

const alice = await createMember('Alice');
const bob = await createMember('Bob');
const carol = await createMember('Carol');

// ===========================================================================
// 1. 冲突检测 + 家庭视图隐私 + 轮值计算
// ===========================================================================
test('chore conflict: detected from template+exception, only assignee sees flag/time, no shift reason leaks', async () => {
  const chore = insertChore('洗碗轮值', [`id:${alice.id}`, `id:${bob.id}`], MONDAY);
  // T1: 08:00-16:00，当周被 override 成 09:30-11:00
  const t1 = insertShiftTemplate(alice.id, {
    name: '夜班-机密岗位A',
    start_time: '08:00',
    end_time: '16:00',
    start_date: MONDAY,
    cycle_days: 30,
    notes: '私人原因：离婚庭审',
  });
  insertShiftException(alice.id, t1, MONDAY, 'override', '09:30', '11:00', '隐私例外备注');
  // T2: 跨天 22:00-次日06:00
  insertShiftTemplate(alice.id, {
    name: '深夜安保-隐私原因',
    start_time: '22:00',
    end_time: '06:00',
    start_date: MONDAY,
    cycle_days: 30,
    notes: '私人排班备注-工资卡',
  });
  // T3: 当周被 cancel 的班次，不应出现在冲突时段中
  const t3 = insertShiftTemplate(alice.id, {
    name: '已取消班次',
    start_time: '12:00',
    end_time: '13:00',
    start_date: MONDAY,
    cycle_days: 30,
  });
  insertShiftException(alice.id, t3, MONDAY, 'cancel', null, null, '取消原因-隐私');

  // 当次轮值人 Alice：冲突 flag + 两个时间段（override 生效、cancel 被排除、跨天结束为次日）
  let r = await call(alice.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.conflict, true);
  assert.equal(r.body.shifts.length, 2, r.raw);
  assert.deepEqual(r.body.shifts[0], {
    start: '09:30',
    end: '11:00',
    start_at: `${MONDAY}T09:30:00+08:00`,
    end_at: `${MONDAY}T11:00:00+08:00`,
  });
  assert.deepEqual(r.body.shifts[1], {
    start: '22:00',
    end: '06:00',
    start_at: `${MONDAY}T22:00:00+08:00`,
    end_at: `${addDaysYmd(MONDAY, 1)}T06:00:00+08:00`,
  });
  for (const leaked of ['私人原因', '隐私例外备注', '私人排班备注', '工资卡', '夜班-机密岗位A', '深夜安保', '取消原因', '离婚庭审']) {
    assert.ok(!r.raw.includes(leaked), `conflict response leaked: ${leaked}`);
  }

  // 无班次的日期（两周后仍是 Alice 轮值）：conflict=false, shifts=[]
  r = await call(alice.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${WEEK2_MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.conflict, false);
  assert.deepEqual(r.body.shifts, []);
  // 轮值人不是自己的周：无权重看（下周轮值人是 Bob）
  r = await call(alice.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${NEXT_MONDAY}`);
  assert.equal(r.status, 403);
  r = await call(bob.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${NEXT_MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.conflict, false);

  // 当次轮值人 Alice 在家务列表里看到 conflict；不含任何私人排班文本
  r = await call(alice.key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.occurrences.length, 1);
  const own = r.body.occurrences[0];
  assert.equal(own.assignee_id, alice.id);
  assert.equal(own.assignee_name, 'Alice');
  assert.equal(own.conflict.conflict, true);
  assert.equal(own.conflict.shifts.length, 2);
  for (const leaked of ['私人原因', '隐私例外备注', '私人排班备注', '工资卡', '夜班-机密岗位A', '深夜安保', '取消原因', '离婚庭审']) {
    assert.ok(!r.raw.includes(leaked), `assignee view leaked: ${leaked}`);
  }

  // 其他家庭成员 Bob：看到 task+slot，但完全没有 conflict 字段，也没有任何时间段/排班文本
  r = await call(bob.key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.occurrences.length, 1);
  const fam = r.body.occurrences[0];
  assert.equal(fam.assignee_id, alice.id);
  assert.equal(fam.assignee_name, 'Alice');
  assert.equal(fam.date, MONDAY);
  assert.equal(fam.title, '洗碗轮值');
  assert.ok(!('conflict' in fam), 'family payload must not contain conflict key');
  for (const leaked of ['09:30', '11:00', '22:00', '06:00', '私人原因', '夜班-机密岗位A', '深夜安保']) {
    assert.ok(!r.raw.includes(leaked), `family view leaked: ${leaked}`);
  }

  // 管理员（不是当次轮值人）同样看不到冲突
  r = await call(ADMIN_KEY, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.ok(!('conflict' in r.body.occurrences[0]));

  // 非当次轮值人查冲突接口：403（包括管理员）
  r = await call(bob.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${MONDAY}`);
  assert.equal(r.status, 403);
  assert.equal(r.body.error, 'forbidden');
  r = await call(ADMIN_KEY, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${MONDAY}`);
  assert.equal(r.status, 403);
  // 非法日期
  r = await call(alice.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=2026-02-30`);
  assert.equal(r.status, 400);

  // 轮值计算：week0 Alice，week1 Bob，week2 Alice；周内任意一天同一人
  r = await call(carol.key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${WEEK2_MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  const byDate = new Map<string, Json>(r.body.occurrences.map((o: Json) => [o.date, o]));
  assert.equal(byDate.get(MONDAY)!.assignee_id, alice.id);
  assert.equal(byDate.get(addDaysYmd(MONDAY, 6))!.assignee_id, alice.id);
  assert.equal(byDate.get(NEXT_MONDAY)!.assignee_id, bob.id);
  assert.equal(byDate.get(addDaysYmd(NEXT_MONDAY, 6))!.assignee_id, bob.id);
  assert.equal(byDate.get(WEEK2_MONDAY)!.assignee_id, alice.id);
  assert.equal(byDate.get(MONDAY)!.week_start, MONDAY);
  assert.equal(byDate.get(NEXT_MONDAY)!.week_start, NEXT_MONDAY);

  // 范围校验
  r = await call(carol.key, 'GET', `/api/family-tasks/chores?from=${MONDAY}&to=${addDaysYmd(MONDAY, 63)}`);
  assert.equal(r.status, 400);
  r = await call(carol.key, 'GET', `/api/family-tasks/chores?from=${NEXT_MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 400);
  // 未认证请求由全局钩子 401
  r = await call('bogus-key', 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 401);
  // 不存在的 chore
  r = await call(alice.key, 'GET', `/api/family-tasks/chores?chore_id=${randomUUID()}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.status, 404);
});

// ===========================================================================
// 2. 单次换班：接受只改当次 occurrence；重复 accept / 版本冲突 / 越权
// ===========================================================================
test('chore swap: accept changes only this occurrence, rotation_json and later weeks stay original', async () => {
  const chore = insertChore('倒垃圾轮值', [`id:${alice.id}`, `id:${bob.id}`, `id:${carol.id}`], MONDAY);

  // 非当次轮值人不能发起
  let r = await call(bob.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: carol.id, expected_version: 1 });
  assert.equal(r.status, 403, r.raw);
  assert.equal(r.body.error, 'forbidden');

  // expected_version 冲突
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: carol.id, expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'version_conflict');
  assert.equal(r.body.current_version, 1);

  // 校验：非法日期 / 不存在日期 / 目标是自己 / 目标不是成员
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: '2026-02-30', target_id: carol.id, expected_version: 1 });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: alice.id, expected_version: 1 });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: randomUUID(), expected_version: 1 });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: carol.id, expected_version: 1, hack: true });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${randomUUID()}/swaps`, { date: MONDAY, target_id: carol.id, expected_version: 1 });
  assert.equal(r.status, 404);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: NEXT_MONDAY, target_id: carol.id, expected_version: 1 });
  assert.equal(r.status, 403, 'next week is Bob occurrence, Alice cannot swap it');

  // 以上失败尝试均未留下换班记录
  r = await call(alice.key, 'GET', `/api/family-tasks/chores/swaps?chore_id=${chore}`);
  assert.equal(r.status, 200);
  assert.equal(r.body.swaps.length, 0);

  // 发起有效换班
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: carol.id, expected_version: 1 });
  assert.equal(r.status, 201, r.raw);
  const swap1 = r.body.swap;
  assert.equal(swap1.chore_id, chore);
  assert.equal(swap1.occurrence_date, MONDAY);
  assert.equal(swap1.proposer_id, alice.id);
  assert.equal(swap1.from_assignee_id, alice.id);
  assert.equal(swap1.target_id, carol.id);
  assert.equal(swap1.status, 'proposed');
  assert.equal(swap1.version, 1);
  assert.equal(swap1.occurrence_version, 1);
  assert.ok(swap1.expires_at && !Number.isNaN(Date.parse(swap1.expires_at)));
  assert.equal(r.body.occurrence.assignee_id, alice.id);
  assert.equal(r.body.occurrence.version, 1);
  assert.equal(r.body.occurrence.pending_swap.id, swap1.id);
  assert.equal(r.body.occurrence.swapped, false);

  // 换班提醒：目标成员一条 pending
  let rem = reminderRows('chore_swap', swap1.id);
  assert.equal(rem.length, 1);
  assert.equal(rem[0].stage, 'swap_requested');
  assert.equal(rem[0].status, 'pending');
  assert.equal(rem[0].recipient_id, carol.id);
  assert.ok(rem[0].due_at);

  // 同时只能有一个 pending 换班
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: bob.id, expected_version: 1 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'swap_pending');

  // 越权：非目标不能 accept/decline；非发起人不能 withdraw
  for (const [who, expected] of [
    [alice, 403],
    [bob, 403],
    [adminRow, 403],
  ] as const) {
    const res = await call(who.key === undefined ? ADMIN_KEY : (who as Member).key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 1 });
    assert.equal(res.status, expected, JSON.stringify(res.body));
  }
  r = await call(ADMIN_KEY, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 403);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/decline`, { expected_version: 1 });
  assert.equal(r.status, 403);
  r = await call(carol.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/withdraw`, { expected_version: 1 });
  assert.equal(r.status, 403);
  // 发起人自己的旧 version
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/withdraw`, { expected_version: 2 });
  assert.equal(r.status, 409);
  assert.equal(r.body.error, 'version_conflict');

  // 目标成员接受（expected_version=1 唯一成功的一次）
  r = await call(carol.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.swap.status, 'accepted');
  assert.equal(r.body.swap.version, 2);
  assert.equal(r.body.occurrence.chore_id, chore);
  assert.equal(r.body.occurrence.date, MONDAY);
  assert.equal(r.body.occurrence.assignee_id, carol.id);
  assert.equal(r.body.occurrence.assignee_name, 'Carol');
  assert.equal(r.body.occurrence.source, 'swap');
  assert.equal(r.body.occurrence.swapped, true);
  assert.equal(r.body.occurrence.version, 2);
  assert.equal(r.body.occurrence.pending_swap, null);

  // 重复 accept / 旧 version / 迟到的其他人 accept → 全部 409 或 403，只有一个 accepted
  r = await call(carol.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'version_conflict');
  r = await call(carol.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'invalid_transition');
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 403);
  r = await call(carol.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/decline`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap1.id}/withdraw`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  const acceptedCount = (db
    .prepare(`SELECT COUNT(*) AS c FROM family_task_chore_swaps WHERE chore_id = ? AND occurrence_date = ? AND status = 'accepted'`)
    .get(chore, MONDAY) as Json).c;
  assert.equal(acceptedCount, 1);
  // 请求提醒已结束（无 pending / claimed 残留）
  rem = reminderRows('chore_swap', swap1.id);
  assert.equal(rem.filter((x: Json) => x.status === 'pending' || x.status === 'claimed').length, 0);

  // occurrence 覆盖行：只此一条、只改当次；rotation_json 原样
  const occRow = db.prepare('SELECT * FROM family_task_chore_occurrences WHERE chore_id = ? AND occurrence_date = ?').get(chore, MONDAY) as Json;
  assert.equal(occRow.source, 'swap');
  assert.equal(occRow.assignee_id, carol.id);
  assert.equal(occRow.assignee_ref, `id:${carol.id}`);
  assert.equal(occRow.base_assignee_id, alice.id);
  assert.equal(occRow.base_assignee_ref, `id:${alice.id}`);
  assert.equal(occRow.version, 2);
  assert.equal(occRow.swap_id, swap1.id);
  const occDates = (db.prepare('SELECT occurrence_date FROM family_task_chore_occurrences WHERE chore_id = ?').all(chore) as Json[]).map(
    (x: Json) => x.occurrence_date,
  );
  assert.deepEqual(occDates, [MONDAY]);
  const choreRow = db.prepare('SELECT rotation_json FROM chores WHERE id = ?').get(chore) as Json;
  assert.deepEqual(JSON.parse(choreRow.rotation_json), [`id:${alice.id}`, `id:${bob.id}`, `id:${carol.id}`]);

  // 查询家庭视图：当周为 Carol（swap），后续周仍按原 rotation（Bob、Carol）
  r = await call(carol.key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${WEEK2_MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  const byDate = new Map<string, Json>(r.body.occurrences.map((o: Json) => [o.date, o]));
  assert.equal(byDate.get(MONDAY)!.assignee_id, carol.id);
  assert.equal(byDate.get(MONDAY)!.source, 'swap');
  assert.equal(byDate.get(MONDAY)!.swapped, true);
  assert.equal(byDate.get(MONDAY)!.version, 2);
  assert.equal(byDate.get(addDaysYmd(MONDAY, 1))!.assignee_id, carol.id, 'same week occurrence uses override');
  assert.equal(byDate.get(addDaysYmd(MONDAY, 6))!.assignee_id, carol.id);
  assert.equal(byDate.get(NEXT_MONDAY)!.assignee_id, bob.id);
  assert.equal(byDate.get(NEXT_MONDAY)!.source, 'rotation');
  assert.equal(byDate.get(NEXT_MONDAY)!.swapped, false);
  assert.equal(byDate.get(NEXT_MONDAY)!.version, 1);
  assert.equal(byDate.get(WEEK2_MONDAY)!.assignee_id, carol.id);
  assert.equal(byDate.get(WEEK2_MONDAY)!.source, 'rotation');

  // 换班后：Alice 不再有冲突字段/无权查冲突；Carol 成为当次轮值人后可见自己的 conflict flag
  r = await call(alice.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${MONDAY}`);
  assert.equal(r.status, 403);
  r = await call(carol.key, 'GET', `/api/family-tasks/chores/conflict?chore_id=${chore}&date=${MONDAY}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.conflict, false);

  // 列表过滤 status/date
  r = await call(bob.key, 'GET', `/api/family-tasks/chores/swaps?chore_id=${chore}&status=accepted&date=${MONDAY}`);
  assert.equal(r.status, 200);
  assert.equal(r.body.swaps.length, 1);
  assert.equal(r.body.swaps[0].id, swap1.id);
  r = await call(bob.key, 'GET', `/api/family-tasks/chores/swaps?chore_id=${chore}&status=proposed`);
  assert.equal(r.body.swaps.length, 0);
  r = await call(bob.key, 'GET', `/api/family-tasks/chores/swaps?date=bad-date`);
  assert.equal(r.status, 400);
});

// ===========================================================================
// 3. 拒绝 / 撤回 / 版本冲突后原轮值人保持；可重新发起，后续周不受影响
// ===========================================================================
test('chore swap: decline and withdraw keep original assignee, retry works, later weeks unchanged', async () => {
  const chore = insertChore('拖地轮值', [`id:${alice.id}`, `id:${carol.id}`], MONDAY);
  const getOcc = async (key: string, date: string): Promise<Json> => {
    const res = await call(key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${date}&to=${date}`);
    assert.equal(res.status, 200, res.raw);
    return res.body.occurrences[0];
  };

  let occ = await getOcc(alice.key, MONDAY);
  assert.equal(occ.assignee_id, alice.id);
  assert.equal(occ.source, 'rotation');
  assert.equal(occ.version, 1);
  assert.equal(occ.pending_swap, null);

  // ---- 拒绝 ----
  let r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: bob.id, expected_version: 1 });
  assert.equal(r.status, 201, r.raw);
  let swap = r.body.swap;
  // 发起人不能替目标拒绝
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/decline`, { expected_version: 1 });
  assert.equal(r.status, 403);
  // 目标拒绝
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/decline`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.swap.status, 'declined');
  assert.equal(r.body.swap.version, 2);
  assert.equal(r.body.occurrence.assignee_id, alice.id);
  assert.equal(r.body.occurrence.source, 'rotation');
  assert.equal(r.body.occurrence.version, 1);
  assert.equal(r.body.occurrence.pending_swap, null);
  assert.equal(reminderRows('chore_swap', swap.id).filter((x: Json) => x.status === 'pending').length, 0);
  // 拒绝后再 accept → 409
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);

  // ---- 撤回 ----
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: bob.id, expected_version: 1 });
  assert.equal(r.status, 201, r.raw);
  swap = r.body.swap;
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/withdraw`, { expected_version: 1 });
  assert.equal(r.status, 403);
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/withdraw`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'version_conflict');
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/withdraw`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.swap.status, 'withdrawn');
  assert.equal(r.body.occurrence.assignee_id, alice.id);
  assert.equal(r.body.occurrence.source, 'rotation');
  assert.equal(reminderRows('chore_swap', swap.id).filter((x: Json) => x.status === 'pending').length, 0);
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  // 目标不能撤回
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: bob.id, expected_version: 1 });
  assert.equal(r.status, 201, r.raw);
  const swap3 = r.body.swap;
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap3.id}/withdraw`, { expected_version: 1 });
  assert.equal(r.status, 403);

  // 旧请求仍 pending，但用错误 expected_version 接受会 409 且不改变任何东西
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap3.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'version_conflict');
  occ = await getOcc(alice.key, MONDAY);
  assert.equal(occ.assignee_id, alice.id);
  assert.equal(occ.pending_swap.id, swap3.id);

  // 正确接受
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap3.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.occurrence.assignee_id, bob.id);
  assert.equal(r.body.occurrence.source, 'swap');

  // 当周归 Bob；后续周保持原轮值 [Alice, Carol]
  occ = await getOcc(bob.key, addDaysYmd(MONDAY, 1));
  assert.equal(occ.assignee_id, bob.id);
  assert.equal(occ.source, 'swap');
  occ = await getOcc(alice.key, NEXT_MONDAY);
  assert.equal(occ.assignee_id, carol.id, 'week 1 must still follow original rotation');
  assert.equal(occ.source, 'rotation');
  assert.equal(occ.swapped, false);
  occ = await getOcc(alice.key, WEEK2_MONDAY);
  assert.equal(occ.assignee_id, alice.id, 'week 2 must still follow original rotation');
  assert.equal(occ.source, 'rotation');

  const choreRow = db.prepare('SELECT rotation_json FROM chores WHERE id = ?').get(chore) as Json;
  assert.deepEqual(JSON.parse(choreRow.rotation_json), [`id:${alice.id}`, `id:${carol.id}`]);
  // 只有被 swap 过的 occurrence 才物化：只存在 MONDAY 一行
  const occDates = (db.prepare('SELECT occurrence_date FROM family_task_chore_occurrences WHERE chore_id = ?').all(chore) as Json[]).map(
    (x: Json) => x.occurrence_date,
  );
  assert.deepEqual(occDates, [MONDAY]);
});

// ===========================================================================
// 4. 超时：原轮值人保持、提醒取消、expired 后允许重新发起
// ===========================================================================
test('chore swap: timeout (expires_at passed) leaves original assignee and cancels reminder', async () => {
  const chore = insertChore('擦窗户轮值', [`id:${alice.id}`, `id:${bob.id}`], MONDAY);
  const base = new Date(Date.now() + 100);
  const expiresAt = new Date(base.getTime() + 60_000).toISOString();
  const proposed = ft.proposeChoreSwap(
    db,
    { id: alice.id },
    chore,
    { date: MONDAY, target_id: bob.id, expected_version: 1, expires_at: expiresAt },
    base,
  );
  const swap = proposed.swap;
  assert.equal(swap.status, 'proposed');
  assert.equal(swap.expires_at, expiresAt);

  // 超时后目标才 accept：事务内标记 expired → 抛 swap_expired；原轮值人不变
  let thrown: unknown = null;
  try {
    ft.respondChoreSwap(db, { id: bob.id }, swap.id, 'accept', 1, new Date(base.getTime() + 120_000));
  } catch (err) {
    thrown = err;
  }
  assert.ok(thrown instanceof HttpError, 'timeout must throw HttpError');
  assert.equal((thrown as Json).statusCode, 409);
  assert.equal((thrown as Json).code, 'swap_expired');
  assert.equal((thrown as Json).extra.swap.status, 'expired');
  assert.equal((thrown as Json).extra.swap.version, 2);
  assert.equal((thrown as Json).extra.occurrence.assignee_id, alice.id);
  assert.equal((thrown as Json).extra.occurrence.source, 'rotation');

  const swRow = db.prepare('SELECT * FROM family_task_chore_swaps WHERE id = ?').get(swap.id) as Json;
  assert.equal(swRow.status, 'expired');
  assert.equal(swRow.version, 2);
  const occ = db.prepare('SELECT * FROM family_task_chore_occurrences WHERE chore_id = ? AND occurrence_date = ?').get(chore, MONDAY) as Json;
  assert.equal(occ.assignee_id, alice.id);
  assert.equal(occ.source, 'rotation');
  assert.equal(occ.version, 1);
  assert.equal(occ.swap_id, null);
  const rem = reminderRows('chore_swap', swap.id);
  assert.equal(rem.length, 1);
  assert.equal(rem[0].status, 'cancelled');
  // 已经过期后再次调用 respond 仍 409；再次扫描不会重复计数
  assert.throws(() => ft.respondChoreSwap(db, { id: bob.id }, swap.id, 'accept', 2, new Date(base.getTime() + 120_000)));
  assert.equal(ft.expireStaleSwaps(db, new Date(base.getTime() + 120_000)), 0);

  // HTTP 视图：已过期请求仍可查；晚到的 accept 不得生效
  let r = await call(alice.key, 'GET', `/api/family-tasks/chores/swaps?chore_id=${chore}&status=expired`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.swaps.length, 1);
  assert.equal(r.body.swaps[0].id, swap.id);
  r = await call(bob.key, 'POST', `/api/family-tasks/chores/swaps/${swap.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  r = await call(alice.key, 'GET', `/api/family-tasks/chores?chore_id=${chore}&from=${MONDAY}&to=${MONDAY}`);
  assert.equal(r.body.occurrences[0].assignee_id, alice.id);
  assert.equal(r.body.occurrences[0].pending_swap, null);

  // 过期后同一 occurrence 可重新发起
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, { date: MONDAY, target_id: bob.id, expected_version: 1 });
  assert.equal(r.status, 201, r.raw);
  assert.notEqual(r.body.swap.id, swap.id);
  // 过去时间 / 非法 expires_at 被拒
  r = await call(alice.key, 'POST', `/api/family-tasks/chores/${chore}/swaps`, {
    date: NEXT_MONDAY,
    target_id: alice.id,
    expected_version: 1,
    expires_at: new Date(Date.now() - 1000).toISOString(),
  });
  assert.ok(r.status === 400 || r.status === 403 || r.status === 409, r.raw);
});

// ===========================================================================
// 5. 车辆共享跑腿
// ===========================================================================
test('vehicle errands: selected note only, privacy, family accept/complete/cancel, owner-owned expense', async () => {
  const vehicle = insertVehicle(alice.id, {
    name: '家庭用车',
    plate_no: '沪A12345',
    insurance_expiry: addDaysYmd(MONDAY, 5),
    inspection_expiry: addDaysYmd(MONDAY, 10),
    maintenance_next_date: addDaysYmd(MONDAY, 20),
    violations_notes: '私人违章记录-不可外泄',
    notes: '私人车辆备注：停在B2-117，银行卡尾号8899',
  });
  const bobVehicle = insertVehicle(bob.id, { name: 'Bob的车', plate_no: '沪B67890', notes: 'Bob的私人备注' });
  const planDue = addDaysYmd(MONDAY, 30);
  const plan = insertPlan(alice.id, vehicle, '更换机油', { interval_days: 180, next_due_date: planDue, notes: '私人计划备注：4S店暗号XYZ' });
  insertMaintenanceLog(plan, vehicle, `${addDaysYmd(MONDAY, -100)}T10:00:00+08:00`);
  const bobPlan = insertPlan(bob.id, bobVehicle, 'Bob的保养', {
    interval_days: 90,
    next_due_date: addDaysYmd(MONDAY, 8),
    notes: 'Bob计划备注',
  });
  // 无 next_due_date：由最近维护记录 done_at(02:00 本地) + interval_days 推算
  const derivedPlan = insertPlan(alice.id, vehicle, '空调滤芯', { interval_days: 30, next_due_date: null, notes: '私人滤芯备注' });
  insertMaintenanceLog(derivedPlan, vehicle, `${MONDAY}T02:00:00+08:00`);
  const derivedDue = addDaysYmd(MONDAY, 30);
  const INS_DUE = addDaysYmd(MONDAY, 5);
  const INSP_DUE = addDaysYmd(MONDAY, 10);
  const PRIVATE = ['沪A12345', '私人车辆备注', '私人违章记录', '私人计划备注', '4S店暗号XYZ', '私人滤芯备注', 'B2-117', '8899', '沪B67890', 'Bob的私人备注'];

  // ---- 候选条目：仅车主本人（管理员也不是车主） ----
  let r = await call(bob.key, 'GET', `/api/family-tasks/vehicles/${vehicle}/errand-items`);
  assert.equal(r.status, 404);
  r = await call(ADMIN_KEY, 'GET', `/api/family-tasks/vehicles/${vehicle}/errand-items`);
  assert.equal(r.status, 404);
  r = await call(alice.key, 'GET', `/api/family-tasks/vehicles/${vehicle}/errand-items`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.vehicle.id, vehicle);
  const refs = (r.body.items as Json[]).map((i) => `${i.source_type}:${i.source_ref}`);
  for (const expected of [
    'vehicle_field:insurance_expiry',
    'vehicle_field:inspection_expiry',
    'vehicle_field:maintenance_next_date',
    `maintenance_plan:${plan}`,
    `maintenance_plan:${derivedPlan}`,
  ]) {
    assert.ok(refs.includes(expected), `missing candidate ${expected}`);
  }
  assert.ok(!refs.includes('vehicle_field:etc_expiry'), 'empty date field must not be offered');
  const itemPlan = (r.body.items as Json[]).find((i) => i.source_ref === plan);
  assert.equal(itemPlan.due_date, planDue);
  assert.equal(itemPlan.note, '私人计划备注：4S店暗号XYZ');
  const itemDerived = (r.body.items as Json[]).find((i) => i.source_ref === derivedPlan);
  assert.equal(itemDerived.due_date, derivedDue);
  assert.equal(itemDerived.note, '私人滤芯备注');

  // ---- 创建 E1：显式 shared_note，开放池 ----
  const SHARED_NOTE = '周六上午去，麻烦带行驶证';
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'maintenance_plan',
    source_ref: plan,
    name: '帮家里换机油',
    shared_note: SHARED_NOTE,
  });
  assert.equal(r.status, 201, r.raw);
  const e1 = r.body.errand;
  assert.equal(e1.kind, 'vehicle_errand');
  assert.equal(e1.title, '帮家里换机油');
  assert.equal(e1.note, SHARED_NOTE, 'only the explicitly selected note is shared');
  assert.equal(e1.due_date, planDue);
  assert.equal(e1.original_due_date, planDue);
  assert.equal(e1.owner_id, alice.id);
  assert.equal(e1.assignee_id, null);
  assert.equal(e1.is_open_pool, true);
  assert.equal(e1.status, 'open');
  assert.equal(e1.version, 1);
  assert.equal(e1.has_linked_expense, false);
  for (const leaked of [...PRIVATE, 'source_vehicle_id', 'source_ref', 'plate_no', 'vehicle_id']) {
    assert.ok(!r.raw.includes(leaked), `owner create leaked: ${leaked}`);
  }

  // 禁止整批上传 / 任意字段 / 篡改到期日 / 非法来源字段
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'maintenance_next_date',
    notes: '批量上传全部车辆备注',
  });
  assert.equal(r.status, 400, r.raw);
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'plate_no',
  });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'maintenance_next_date',
    due_date: addDaysYmd(MONDAY, 99),
  });
  assert.equal(r.status, 400);
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'maintenance_next_date',
    assignee_id: alice.id,
  });
  assert.equal(r.status, 400);

  // ---- 创建 E2：未选择备注 → note=null；指定 Bob ----
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'inspection_expiry',
    assignee_id: bob.id,
  });
  assert.equal(r.status, 201, r.raw);
  const e2 = r.body.errand;
  assert.equal(e2.title, '年检');
  assert.equal(e2.note, null, 'source note must not be shared unless explicitly selected');
  assert.equal(e2.assignee_id, bob.id);
  assert.equal(e2.is_open_pool, false);
  assert.equal(e2.due_date, INSP_DUE);
  for (const leaked of PRIVATE) assert.ok(!r.raw.includes(leaked), `E2 create leaked: ${leaked}`);

  // ---- 家庭视图：Bob / Carol 可见任务与已选备注，但看不到车牌/其他备注/来源 id/关联支出 id ----
  r = await call(bob.key, 'GET', '/api/family-tasks/vehicle-errands');
  assert.equal(r.status, 200, r.raw);
  const ids = (r.body.errands as Json[]).map((e) => e.id);
  assert.ok(ids.includes(e1.id));
  assert.ok(ids.includes(e2.id));
  assert.ok(!ids.includes(bobPlan));
  const famE1 = (r.body.errands as Json[]).find((e) => e.id === e1.id);
  assert.equal(famE1.note, SHARED_NOTE);
  assert.ok(!('linked_transaction_id' in famE1), 'non-owner family must not see linked_transaction_id');
  assert.equal(famE1.has_linked_expense, false);
  for (const leaked of [...PRIVATE, plan, derivedPlan, vehicle, '私人车辆', '私人计划']) {
    assert.ok(!r.raw.includes(leaked), `family list leaked: ${leaked}`);
  }
  r = await call(carol.key, 'GET', `/api/family-tasks/vehicle-errands/${e1.id}`);
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.note, SHARED_NOTE);
  assert.equal(r.body.errand.due_date, planDue);
  assert.ok(!('linked_transaction_id' in r.body.errand));
  for (const leaked of [...PRIVATE, 'source_vehicle_id', 'source_ref']) assert.ok(!r.raw.includes(leaked), `family detail leaked: ${leaked}`);
  r = await call(carol.key, 'GET', `/api/family-tasks/vehicle-errands/${randomUUID()}`);
  assert.equal(r.status, 404);

  // ---- 开放池认领：Carol 成功；重复 accept / 迟到的 Bob → 409 ----
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.status, 'accepted');
  assert.equal(r.body.errand.assignee_id, carol.id);
  assert.equal(r.body.errand.version, 2);
  assert.equal(r.body.errand.is_open_pool, false);
  assert.ok(!('linked_transaction_id' in r.body.errand));
  let vrem = reminderRows('vehicle_errand', e1.id);
  assert.equal(vrem.length, 1);
  assert.equal(vrem[0].status, 'claimed');
  assert.equal(vrem[0].claimed_by, carol.id);

  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 409, r.raw);
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 409, r.raw);
  const e1row = db.prepare('SELECT * FROM family_task_vehicle_errands WHERE id = ?').get(e1.id) as Json;
  assert.equal(e1row.assignee_id, carol.id);
  assert.equal(e1row.version, 2);

  // E2 已指定给 Bob：Carol 不能抢；Bob 可以接受
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e2.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 403, r.raw);
  assert.equal(r.body.error, 'forbidden');
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e2.id}/accept`, { expected_version: 2 });
  assert.equal(r.status, 409, r.raw);
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e2.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.assignee_id, bob.id);

  // ---- 完成 E1：关联车主本人的支出 + 下一次维护日期 ----
  const txnAlice = insertTransaction(alice.id, 199.5, 'expense');
  const txnAliceIncome = insertTransaction(alice.id, 500, 'income');
  const txnBob = insertTransaction(bob.id, 88, 'expense');
  const txnBefore = db.prepare('SELECT * FROM transactions WHERE id = ?').get(txnAlice) as Json;

  // 非车主支出（Bob 的）/ 收入类型 → 404，不泄露存在性；任务仍未完成
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 2, transaction_id: txnBob });
  assert.equal(r.status, 404, r.raw);
  assert.equal(r.body.error, 'transaction_not_found');
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 2, transaction_id: txnAliceIncome });
  assert.equal(r.status, 404, r.raw);
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 2, transaction_id: randomUUID() });
  assert.equal(r.status, 404, r.raw);
  // 版本冲突
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 1, transaction_id: txnAlice });
  assert.equal(r.status, 409, r.raw);
  // 无权完成的成员
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 2, transaction_id: txnAlice });
  assert.equal(r.status, 403, r.raw);

  const next1 = addDaysYmd(MONDAY, 200);
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, {
    expected_version: 2,
    transaction_id: txnAlice,
    next_due_date: next1,
  });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.source_updated, true);
  assert.equal(r.body.errand.status, 'completed');
  assert.equal(r.body.errand.version, 3);
  assert.equal(r.body.errand.completed_by, carol.id);
  assert.equal(r.body.errand.next_due_date, next1);
  assert.equal(r.body.errand.due_date, planDue, 'original due date snapshot stays');
  assert.equal(r.body.errand.original_due_date, planDue);
  // 完成人是 Carol（非车主）：响应沿用同一视图规则，不暴露关联支出 id，只给 has_linked_expense
  assert.ok(!('linked_transaction_id' in r.body.errand));
  assert.ok(!r.raw.includes(txnAlice));
  assert.equal(r.body.errand.has_linked_expense, true);
  const e1RowAfter = db.prepare('SELECT * FROM family_task_vehicle_errands WHERE id = ?').get(e1.id) as Json;
  assert.equal(e1RowAfter.linked_transaction_id, txnAlice);
  assert.equal(e1RowAfter.next_due_date, next1);
  assert.equal(e1RowAfter.due_date, planDue);
  assert.equal(e1RowAfter.original_due_date, planDue);
  // 支出记录本身不被修改
  assert.deepEqual(db.prepare('SELECT * FROM transactions WHERE id = ?').get(txnAlice), txnBefore);
  // 维护计划推进到下一次，原备注/历史不动
  const planRow = db.prepare('SELECT * FROM asset_maintenance_plans WHERE id = ?').get(plan) as Json;
  assert.equal(planRow.next_due_date, next1);
  assert.ok(planRow.last_done_at);
  assert.equal(planRow.notes, '私人计划备注：4S店暗号XYZ');
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM asset_maintenance_logs WHERE plan_id = ?').get(plan) as Json).c, 1);
  // 提醒：claimed → completed，无 pending
  vrem = reminderRows('vehicle_errand', e1.id);
  assert.equal(vrem.length, 1);
  assert.equal(vrem[0].status, 'completed');
  assert.equal(vrem[0].completed_by, carol.id);

  // 关联支出 id 只给车主；家庭其他人只见 has_linked_expense
  r = await call(carol.key, 'GET', `/api/family-tasks/vehicle-errands/${e1.id}`);
  assert.equal(r.status, 200);
  assert.ok(!('linked_transaction_id' in r.body.errand));
  assert.equal(r.body.errand.has_linked_expense, true);
  assert.ok(!r.raw.includes(txnAlice), 'family detail must not contain transaction id');
  r = await call(bob.key, 'GET', `/api/family-tasks/vehicle-errands/${e1.id}`);
  assert.ok(!('linked_transaction_id' in r.body.errand));
  assert.ok(!r.raw.includes(txnAlice));
  r = await call(alice.key, 'GET', `/api/family-tasks/vehicle-errands/${e1.id}`);
  assert.equal(r.body.errand.linked_transaction_id, txnAlice);
  assert.equal(r.body.errand.has_linked_expense, true);
  // 已完成后不能重复完成 / 其他人完成 403
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 3 });
  assert.equal(r.status, 409, r.raw);
  assert.equal(r.body.error, 'invalid_transition');
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e1.id}/complete`, { expected_version: 3 });
  assert.equal(r.status, 403);

  // ---- 完成 E2：Bob 不能关联自己的支出（必须是任务车主的） ----
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e2.id}/complete`, { expected_version: 2, transaction_id: txnBob });
  assert.equal(r.status, 404, r.raw);
  assert.equal(r.body.error, 'transaction_not_found');
  const next2 = addDaysYmd(MONDAY, 365);
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e2.id}/complete`, {
    expected_version: 2,
    next_due_date: next2,
    transaction_id: txnAlice,
  });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.status, 'completed');
  assert.equal(r.body.errand.assignee_id, bob.id);
  assert.ok(!('linked_transaction_id' in r.body.errand), 'non-owner completer response hides transaction id');
  assert.ok(!r.raw.includes(txnAlice));
  assert.equal((db.prepare('SELECT linked_transaction_id FROM family_task_vehicle_errands WHERE id = ?').get(e2.id) as Json).linked_transaction_id, txnAlice);
  assert.equal(r.body.errand.due_date, INSP_DUE);
  assert.equal(r.body.errand.next_due_date, next2);
  assert.equal(r.body.source_updated, true);
  const vehAfterE2 = db.prepare('SELECT * FROM vehicles WHERE id = ?').get(vehicle) as Json;
  assert.equal(vehAfterE2.inspection_expiry, next2, 'vehicle_field completion advances that field');
  assert.equal(vehAfterE2.insurance_expiry, INS_DUE);
  assert.equal(vehAfterE2.maintenance_next_date, addDaysYmd(MONDAY, 20));
  assert.equal(vehAfterE2.notes, '私人车辆备注：停在B2-117，银行卡尾号8899');
  assert.equal(vehAfterE2.plate_no, '沪A12345');
  assert.equal(vehAfterE2.violations_notes, '私人违章记录-不可外泄');
  r = await call(bob.key, 'GET', `/api/family-tasks/vehicle-errands/${e2.id}`);
  assert.ok(!('linked_transaction_id' in r.body.errand));
  assert.equal(r.body.errand.has_linked_expense, true);

  // ---- 取消 E3（vehicle_field, 已接受）：保留原到期日与全部私有车辆记录 ----
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'insurance_expiry',
    shared_note: '顺路交保险材料',
    assignee_id: bob.id,
  });
  assert.equal(r.status, 201, r.raw);
  const e3 = r.body.errand;
  assert.equal(e3.due_date, INS_DUE);
  assert.equal(e3.note, '顺路交保险材料');
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);

  const snapshotVehicles = db
    .prepare('SELECT id, owner_id, name, plate_no, insurance_expiry, inspection_expiry, maintenance_next_date, violations_notes, notes, updated_at FROM vehicles ORDER BY id')
    .all();
  const snapshotPlans = db.prepare('SELECT id, title, next_due_date, last_done_at, notes, updated_at FROM asset_maintenance_plans ORDER BY id').all();
  const snapshotLogs = db.prepare('SELECT * FROM asset_maintenance_logs ORDER BY id').all();

  // 只有车主能取消；非车主（接手人 / 管理员）403
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/cancel`, { expected_version: 2 });
  assert.equal(r.status, 403, r.raw);
  r = await call(ADMIN_KEY, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/cancel`, { expected_version: 2 });
  assert.equal(r.status, 403, r.raw);
  // 车主版本冲突
  r = await call(alice.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/cancel`, { expected_version: 1 });
  assert.equal(r.status, 409, r.raw);
  // 车主正确取消
  r = await call(alice.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/cancel`, { expected_version: 2 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.status, 'cancelled');
  assert.equal(r.body.errand.version, 3);
  assert.equal(r.body.errand.cancelled_by, alice.id);
  assert.ok(r.body.errand.cancelled_at);
  assert.equal(r.body.errand.due_date, INS_DUE, 'cancel keeps original due date');
  assert.equal(r.body.errand.original_due_date, INS_DUE);
  assert.equal(r.body.errand.assignee_id, bob.id, 'cancel keeps who had accepted');
  // 私有车辆 / 维护计划 / 维护记录一条不动
  assert.deepEqual(
    db
      .prepare('SELECT id, owner_id, name, plate_no, insurance_expiry, inspection_expiry, maintenance_next_date, violations_notes, notes, updated_at FROM vehicles ORDER BY id')
      .all(),
    snapshotVehicles,
  );
  assert.deepEqual(db.prepare('SELECT id, title, next_due_date, last_done_at, notes, updated_at FROM asset_maintenance_plans ORDER BY id').all(), snapshotPlans);
  assert.deepEqual(db.prepare('SELECT * FROM asset_maintenance_logs ORDER BY id').all(), snapshotLogs);
  const vehAfterCancel = db.prepare('SELECT * FROM vehicles WHERE id = ?').get(vehicle) as Json;
  assert.equal(vehAfterCancel.insurance_expiry, INS_DUE);
  assert.equal(vehAfterCancel.notes, '私人车辆备注：停在B2-117，银行卡尾号8899');
  // 取消后：不能再接受 / 再取消 / 完成
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/accept`, { expected_version: 3 });
  assert.equal(r.status, 409, r.raw);
  r = await call(alice.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/cancel`, { expected_version: 3 });
  assert.equal(r.status, 409, r.raw);
  r = await call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e3.id}/complete`, { expected_version: 3 });
  assert.equal(r.status, 409, r.raw);

  // ---- 取消 E4（maintenance_plan，已接受）：原到期日（推算值）保留，计划与日志不动 ----
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'maintenance_plan',
    source_ref: derivedPlan,
    assignee_id: carol.id,
  });
  assert.equal(r.status, 201, r.raw);
  const e4 = r.body.errand;
  assert.equal(e4.title, '空调滤芯');
  assert.equal(e4.due_date, derivedDue, 'due date derived from latest maintenance log + interval');
  assert.equal(e4.note, null);
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e4.id}/accept`, { expected_version: 1 });
  assert.equal(r.status, 200, r.raw);
  r = await call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e4.id}/cancel`, { expected_version: 2 });
  assert.equal(r.status, 403, r.raw);
  r = await call(alice.key, 'POST', `/api/family-tasks/vehicle-errands/${e4.id}/cancel`, { expected_version: 2 });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.errand.status, 'cancelled');
  assert.equal(r.body.errand.due_date, derivedDue);
  assert.equal(r.body.errand.original_due_date, derivedDue);
  assert.equal(r.body.errand.next_due_date, null);
  const planRow2 = db.prepare('SELECT * FROM asset_maintenance_plans WHERE id = ?').get(derivedPlan) as Json;
  assert.equal(planRow2.next_due_date, null);
  assert.equal(planRow2.last_done_at, null);
  assert.equal(planRow2.notes, '私人滤芯备注');
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM asset_maintenance_logs WHERE plan_id = ?').get(derivedPlan) as Json).c, 1);
  // 提醒在取消后无 pending/claimed
  assert.equal(reminderRows('vehicle_errand', e4.id).filter((x: Json) => x.status === 'pending' || x.status === 'claimed').length, 0);

  // ---- 跨成员 / 跨车主授权 ----
  r = await call(bob.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'vehicle_field',
    source_ref: 'insurance_expiry',
  });
  assert.equal(r.status, 404, r.raw);
  r = await call(bob.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: bobVehicle,
    source_type: 'maintenance_plan',
    source_ref: plan,
  });
  assert.equal(r.status, 404, r.raw);
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'maintenance_plan',
    source_ref: bobPlan,
  });
  assert.equal(r.status, 404, r.raw);
  // 无备注来源时也不会把来源备注泄漏进错误响应
  assert.ok(!r.raw.includes('Bob计划备注'));

  // ---- 并发/重复认领（开放池）：恰好一个 200，一个 409 ----
  r = await call(alice.key, 'POST', '/api/family-tasks/vehicle-errands', {
    vehicle_id: vehicle,
    source_type: 'maintenance_plan',
    source_ref: derivedPlan,
    name: '空调滤芯二轮',
  });
  assert.equal(r.status, 201, r.raw);
  const e5 = r.body.errand;
  const [ra, rb] = await Promise.all([
    call(carol.key, 'POST', `/api/family-tasks/vehicle-errands/${e5.id}/accept`, { expected_version: 1 }),
    call(bob.key, 'POST', `/api/family-tasks/vehicle-errands/${e5.id}/accept`, { expected_version: 1 }),
  ]);
  assert.deepEqual([ra.status, rb.status].sort((x, y) => x - y), [200, 409], `${ra.raw} | ${rb.raw}`);
  const e5row = db.prepare('SELECT * FROM family_task_vehicle_errands WHERE id = ?').get(e5.id) as Json;
  assert.equal(e5row.status, 'accepted');
  assert.equal(e5row.version, 2);
  const winner = [ra, rb].find((x) => x.status === 200)!;
  assert.equal(winner.body.errand.assignee_id, e5row.assignee_id);
  assert.equal(
    (db.prepare(`SELECT COUNT(*) AS c FROM family_task_reminders WHERE object_type = 'vehicle_errand' AND object_id = ? AND status = 'claimed'`).get(e5.id) as Json).c,
    1,
  );

  // 列表过滤 status
  r = await call(carol.key, 'GET', '/api/family-tasks/vehicle-errands?status=cancelled');
  assert.equal(r.status, 200, r.raw);
  assert.ok((r.body.errands as Json[]).every((e) => e.status === 'cancelled'));
  assert.ok((r.body.errands as Json[]).some((e) => e.id === e3.id));
  assert.ok((r.body.errands as Json[]).some((e) => e.id === e4.id));
});

// ===========================================================================
// 6. 提醒去重助手
// ===========================================================================
test('reminders: one pending per object+stage, claim/complete cancel pending, due-list permissions', async () => {
  // 非管理员不能创建提醒
  let r = await call(bob.key, 'POST', '/api/family-tasks/reminders', {
    object_type: 'test_obj',
    object_id: 'o-1',
    stage: 'open',
    recipient_id: bob.id,
  });
  assert.equal(r.status, 403);
  // 非法 due_at
  r = await call(ADMIN_KEY, 'POST', '/api/family-tasks/reminders', {
    object_type: 'test_obj',
    object_id: 'o-bad',
    stage: 'open',
    due_at: 'not-a-date',
  });
  assert.equal(r.status, 400, r.raw);
  assert.equal(r.body.error, 'invalid_body');

  const duePast = new Date(Date.now() - 3600_000).toISOString();
  // 管理员创建
  r = await call(ADMIN_KEY, 'POST', '/api/family-tasks/reminders', {
    object_type: 'test_obj',
    object_id: 'o-1',
    stage: 'open',
    recipient_id: bob.id,
    title: '第一次',
    due_at: duePast,
  });
  assert.equal(r.status, 201, r.raw);
  const rem1 = r.body.reminder;
  assert.equal(r.body.created, true);
  assert.equal(rem1.status, 'pending');
  assert.equal(rem1.recipient_id, bob.id);
  assert.equal(rem1.due_at, duePast);
  assert.equal(rem1.title, '第一次');

  // 同 object+stage 再建：即使 recipient/title 不同也返回同一条，不再新增
  r = await call(ADMIN_KEY, 'POST', '/api/family-tasks/reminders', {
    object_type: 'test_obj',
    object_id: 'o-1',
    stage: 'open',
    recipient_id: carol.id,
    title: '第二次',
  });
  assert.equal(r.status, 200, r.raw);
  assert.equal(r.body.created, false);
  assert.equal(r.body.reminder.id, rem1.id);
  assert.equal(r.body.reminder.recipient_id, bob.id, 'existing pending reminder is returned unchanged');
  const pend = (db
    .prepare(`SELECT COUNT(*) AS c FROM family_task_reminders WHERE object_type = 'test_obj' AND object_id = 'o-1' AND stage = 'open' AND status = 'pending'`)
    .get() as Json).c;
  assert.equal(pend, 1);
  // lib 层同样幂等
  const dupLib = ft.createReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'open', recipient_id: alice.id });
  assert.equal(dupLib.created, false);
  assert.equal(dupLib.reminder.id, rem1.id);
  // 不同 stage 可以是另一条 pending
  const otherStage = ft.createReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'due_soon', recipient_id: bob.id, due_at: duePast });
  assert.equal(otherStage.created, true);
  assert.notEqual(otherStage.reminder.id, rem1.id);

  // 到期列表：成员只看自己的 + 开放池
  r = await call(bob.key, 'GET', '/api/family-tasks/reminders/due?limit=500');
  assert.equal(r.status, 200, r.raw);
  let ids = (r.body.reminders as Json[]).map((x) => x.id);
  assert.ok(ids.includes(rem1.id));
  assert.ok(ids.includes(otherStage.reminder.id));
  r = await call(carol.key, 'GET', '/api/family-tasks/reminders/due?limit=500');
  ids = (r.body.reminders as Json[]).map((x) => x.id);
  assert.ok(!ids.includes(rem1.id), 'carol must not see reminders addressed to bob');
  r = await call(alice.key, 'GET', '/api/family-tasks/reminders/due?limit=500');
  ids = (r.body.reminders as Json[]).map((x) => x.id);
  assert.ok(!ids.includes(rem1.id));
  // 成员不能看别人的
  r = await call(bob.key, 'GET', `/api/family-tasks/reminders/due?recipient_id=${carol.id}`);
  assert.equal(r.status, 403);
  // 管理员可按 recipient 过滤，也可看全部
  r = await call(ADMIN_KEY, 'GET', `/api/family-tasks/reminders/due?recipient_id=${bob.id}&limit=500`);
  assert.equal(r.status, 200, r.raw);
  ids = (r.body.reminders as Json[]).map((x) => x.id);
  assert.ok(ids.includes(rem1.id));
  r = await call(ADMIN_KEY, 'GET', `/api/family-tasks/reminders/due?recipient_id=${carol.id}&limit=500`);
  ids = (r.body.reminders as Json[]).map((x) => x.id);
  assert.ok(!ids.includes(rem1.id));
  r = await call(ADMIN_KEY, 'GET', '/api/family-tasks/reminders/due?limit=1');
  assert.equal(r.status, 200, r.raw);
  assert.ok(r.body.reminders.length <= 1);
  // 参数校验
  r = await call(ADMIN_KEY, 'GET', '/api/family-tasks/reminders/due?limit=0');
  assert.equal(r.status, 400);

  // ---- 认领：非收件人失败；收件人认领成功，且取消同对象其它 stage 的 pending ----
  assert.equal(ft.claimReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'open', actor_id: carol.id }), null);
  const claimed = ft.claimReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'open', actor_id: bob.id });
  assert.ok(claimed);
  assert.equal(claimed!.status, 'claimed');
  assert.equal(claimed!.claimed_by, bob.id);
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM family_task_reminders WHERE object_type = 'test_obj' AND object_id = 'o-1' AND status = 'pending'`).get() as Json).c, 0);
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(otherStage.reminder.id) as Json).status, 'cancelled');
  // 再次认领同 stage：已无 pending → null
  assert.equal(ft.claimReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'open', actor_id: bob.id }), null);
  // 认领后该 object+stage 不再有 pending，因此可以建新的一条
  const second = ft.createReminder(db, { object_type: 'test_obj', object_id: 'o-1', stage: 'open', recipient_id: carol.id, due_at: duePast });
  assert.equal(second.created, true);
  assert.notEqual(second.reminder.id, rem1.id);

  // ---- 完成：pending → cancelled，claimed → completed ----
  const cres = ft.completeReminder(db, { object_type: 'test_obj', object_id: 'o-1', actor_id: bob.id });
  assert.equal(cres.completed, 1);
  assert.equal(cres.cancelled, 1);
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(rem1.id) as Json).status, 'completed');
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(second.reminder.id) as Json).status, 'cancelled');
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(otherStage.reminder.id) as Json).status, 'cancelled');

  // ---- lib：到期过滤、stage 维度取消、开放池可认领 ----
  const t0 = new Date('2026-01-01T00:00:00.000Z');
  assert.throws(() => ft.createReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'open', due_at: 'not-a-date' }, t0), HttpError);
  const a1 = ft.createReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'open', due_at: '2026-01-02T00:00:00Z' }, t0);
  const a2 = ft.createReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'due', due_at: '2026-01-02T00:00:00Z' }, t0);
  const future = ft.createReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'later', due_at: '2026-01-05T00:00:00Z' }, t0);
  // 同 object+stage 重复创建（即使 due_at 不同）返回原来那条
  const dup2 = ft.createReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'due', recipient_id: alice.id, due_at: '2030-01-01T00:00:00Z' }, t0);
  assert.equal(dup2.created, false);
  assert.equal(dup2.reminder.id, a2.reminder.id);
  assert.equal(dup2.reminder.due_at, '2026-01-02T00:00:00.000Z');

  let due = ft.listDueReminders(db, new Date('2026-01-03T00:00:00.000Z')).filter((x) => x.object_type === 'test_obj2');
  assert.deepEqual(due.map((x) => x.id).sort(), [a1.reminder.id, a2.reminder.id].sort(), 'future reminder not due yet');
  due = ft.listDueReminders(db, new Date('2026-01-01T12:00:00.000Z')).filter((x) => x.object_type === 'test_obj2');
  assert.equal(due.length, 0, 'nothing due before due_at');
  // 按 stage 取消 pending
  assert.equal(ft.cancelPendingReminders(db, 'test_obj2', 'o-2', 'open', t0), 1);
  due = ft.listDueReminders(db, new Date('2026-01-03T00:00:00.000Z')).filter((x) => x.object_type === 'test_obj2');
  assert.deepEqual(due.map((x) => x.id), [a2.reminder.id]);
  // 认领某个 stage：同对象其它 pending（future）被取消
  const claimed2 = ft.claimReminder(db, { object_type: 'test_obj2', object_id: 'o-2', stage: 'due', actor_id: bob.id }, t0);
  assert.ok(claimed2);
  assert.equal(claimed2!.status, 'claimed');
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(future.reminder.id) as Json).status, 'cancelled');
  assert.equal((db.prepare('SELECT status FROM family_task_reminders WHERE id = ?').get(a1.reminder.id) as Json).status, 'cancelled');
  // 无收件人（开放池）的 pending 任何成员可认领
  const pool = ft.createReminder(db, { object_type: 'test_obj3', object_id: 'o-3', stage: 'open', due_at: '2026-01-01T00:00:00Z' }, t0);
  const poolClaimed = ft.claimReminder(db, { object_type: 'test_obj3', object_id: 'o-3', stage: 'open', actor_id: carol.id }, t0);
  assert.ok(poolClaimed);
  assert.equal(poolClaimed!.claimed_by, carol.id);
  assert.equal(poolClaimed!.status, 'claimed');
  // 开放池提醒在 due 列表中对该成员可见
  const dueForCarol = ft.listDueReminders(db, new Date('2026-01-03T00:00:00.000Z'), { recipient_id: carol.id }).filter((x) =>
    x.id === pool.reminder.id
  );
  assert.equal(dueForCarol.length, 0, 'claimed reminder no longer pending/due');
  // 列表 limit 生效
  assert.equal(ft.listDueReminders(db, new Date('2030-01-01T00:00:00.000Z'), { limit: 1 }).length, 1);
});
