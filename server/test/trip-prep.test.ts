/**
 * E2 行前清单与旅后整理回归测试（自包含临时 SQLite，不触碰真实库）
 *
 * 运行：cd server && npx tsx --test test/trip-prep.test.ts
 *
 * 覆盖：
 *  - 同一车票（ticket_no）/ source_key 重复导入只对应一个行程，任务不重复，预览不落库；
 *  - 改期只移动 pending 任务到期日，已完成任务到期日与状态不动；重导不复活/不移动已完成任务；
 *  - 取消预览区分 incomplete(可丢弃) 与 completed(始终保留)；apply 必须显式 keep_task_ids；
 *    只丢弃未保留的 pending；completed 永不删除；重复 apply 幂等；
 *  - 共享行程只有 confirmed 同行可见；非同行成员和 private 行程一律 404；owner-only 操作对同行 403；
 *  - 旅后候选：仅 owner 本人照片/账目 + 时间窗 + 地点证据；重复 URL 只算一个候选；返程前不推荐；
 *  - 私人照片/账目默认不共享（家庭预览无照片、无金额）；显式 select 后才进入摘要且账目才写 trip_id；
 *    重复 select 幂等；unselect 仅撤销关系（原记录保留），重新生成候选不再包含，家庭预览同步移除；
 *  - 家庭预览/导出不含经纬度、私人备注、未选照片与未选金额。
 */
import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createHash } from 'node:crypto';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-trip-prep-test-'));
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.RATE_LIMIT_PER_MIN = '1000000';
process.env.LIFEOS_ADMIN_KEY = 'lof_trip_prep_admin_unused_0123456789abcdef';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const Fastify = (await import('fastify')).default;
const { getDb, closeDb } = await import('../src/db/index.js');
const { HttpError } = await import('../src/lib/sync.js');
const { registerTripPrepRoutes } = await import('../src/routes/trip-prep.js');

const db = getDb();
const BASE_TS = '2026-01-01T00:00:00.000Z';

const sha = (s: string) => createHash('sha256').update(s, 'utf8').digest('hex');
const KEYS = {
  a: 'lof_trip_prep_test_a_0123456789abcdef',
  b: 'lof_trip_prep_test_b_0123456789abcdef',
  c: 'lof_trip_prep_test_c_0123456789abcdef',
};

function addMember(id: string, name: string, key: string): void {
  db.prepare(`INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`).run(
    id,
    name,
    sha(key),
    BASE_TS,
    BASE_TS,
    BASE_TS,
  );
}
addMember('m_trip_a', '甲', KEYS.a);
addMember('m_trip_b', '乙', KEYS.b);
addMember('m_trip_c', '丙', KEYS.c);

const app = Fastify();
app.addHook('onRequest', async (req: any) => {
  const key = req.headers['x-api-key'];
  if (typeof key !== 'string') return;
  const row = db.prepare(`SELECT id, name, role FROM members WHERE api_key_hash = ? AND is_active = 1 AND deleted_at IS NULL`).get(sha(key)) as any;
  if (row) req.member = row;
});
app.setErrorHandler((err: any, _req: any, reply: any) => {
  if (err instanceof HttpError) {
    reply.code(err.statusCode).send({ error: err.code, message: err.message, ...(err.extra ?? {}) });
    return;
  }
  reply.code(500).send({ error: 'internal', message: err instanceof Error ? err.message : String(err) });
});
registerTripPrepRoutes(app);
await app.ready();

after(async () => {
  await app.close();
  closeDb();
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

type Json = Record<string, any>;

async function call(method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE', url: string, key: string, payload?: unknown): Promise<{ status: number; body: Json; raw: string; headers: Record<string, any> }> {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload } : {}) });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body, headers: res.headers as Record<string, any> };
}

function countRows(table: string, where = '', ...params: unknown[]): number {
  const row = db.prepare(`SELECT COUNT(*) AS c FROM ${table} ${where}`).get(...params) as { c: number };
  return Number(row.c);
}

const dateFmt = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' });
const TODAY = dateFmt.format(new Date());
function addDays(date: string, days: number): string {
  const [y, m, d] = date.split('-').map((n) => Number(n));
  return new Date(Date.UTC(y ?? 1970, (m ?? 1) - 1, (d ?? 1) + days)).toISOString().slice(0, 10);
}
const DEP = addDays(TODAY, -12);
const RET = addDays(TODAY, -8);

function addPhoto(id: string, ownerId: string, url: string, takenAt: string, caption: string | null): void {
  db.prepare(`INSERT INTO family_photos (id, owner_id, caption, photo_url, taken_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`).run(id, ownerId, caption, url, takenAt, BASE_TS, BASE_TS);
}

function addTxn(
  id: string,
  ownerId: string,
  amount: number,
  occurredAt: string,
  note: string | null,
  opts: { category?: string; counterparty?: string; tripId?: string | null; kind?: string; type?: string } = {},
): void {
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, trip_id, source, note, counterparty, kind, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, 'manual', ?, ?, ?, ?, ?, ?)`,
  ).run(id, ownerId, amount, opts.type ?? 'expense', opts.category ?? '餐饮', opts.tripId ?? null, note, opts.counterparty ?? null, opts.kind ?? 'payment', occurredAt, BASE_TS, BASE_TS);
}

// ---------------------------------------------------------------------------
// 1) 预览不落库 + 同一车票重复导入只对应一个行程
// ---------------------------------------------------------------------------
let tripId = '';
let checklistIds: string[] = [];

test('导入预览不落库；同一车票重复导入只更新一个行程，任务 id 稳定不重复', async () => {
  const tripsBefore = countRows('trips');
  const stateBefore = countRows('trip_prep_state');
  const ticketPayload = {
    ticket_no: 'G1234',
    city_name: '成都',
    province: '四川',
    country: '中国',
    departure_date: DEP,
    return_date: RET,
    participant_ids: ['m_trip_b'],
    template: 'general',
  };

  const preview = await call('POST', '/api/trip-prep/preview', KEYS.a, ticketPayload);
  assert.equal(preview.status, 200, preview.raw);
  assert.equal(preview.body.existing, false);
  assert.equal(preview.body.action, 'would_create');
  assert.equal(preview.body.tasks.length, 4);
  assert.deepEqual(
    preview.body.tasks.map((t: Json) => t.due_date),
    [addDays(DEP, -7), addDays(DEP, -3), addDays(DEP, -1), DEP],
  );
  assertEqualsNoWrite();

  function assertEqualsNoWrite(): void {
    assert.equal(countRows('trips'), tripsBefore, '预览不得新建行程');
    assert.equal(countRows('trip_prep_state'), stateBefore, '预览不得新建准备状态');
  }

  const created = await call('POST', '/api/trip-prep', KEYS.a, ticketPayload);
  assert.equal(created.status, 201, created.raw);
  assert.equal(created.body.action, 'created');
  assert.equal(created.body.role, 'owner');
  tripId = String(created.body.trip_id);
  assert.match(tripId, /^trp_/);
  // 未传 visibility 时默认私人行程
  assert.equal(created.body.trip.visibility, 'self');
  assert.equal(created.body.checklist.length, 4);
  checklistIds = created.body.checklist.map((t: Json) => String(t.id));
  assert.equal(new Set(checklistIds).size, 4);
  assert.deepEqual(
    created.body.checklist.map((t: Json) => t.status),
    ['pending', 'pending', 'pending', 'pending'],
  );
  // 同行成员已确认（B 并未被默认授予可见性——行程仍是 private）
  assert.equal(countRows('trip_participants', `WHERE trip_id = ? AND member_id = ? AND status = 'confirmed' AND deleted_at IS NULL`, tripId, 'm_trip_b'), 1);
  assert.equal(countRows('trips'), tripsBefore + 1);
  assert.equal(countRows('trip_prep_state'), stateBefore + 1);

  // 同一 ticket_no 换一个 source_key 再导入 → 仍是同一个行程，只更新
  const again = await call('POST', '/api/trip-prep', KEYS.a, { ...ticketPayload, source_key: 'another-source-key-for-same-ticket', notes: '第二次导入更新' });
  assert.equal(again.status, 200, again.raw);
  assert.equal(again.body.action, 'updated');
  assert.equal(again.body.trip_id, tripId);
  assert.equal(countRows('trips'), tripsBefore + 1, '同一车票不得产生第二个行程');
  assert.equal(countRows('trip_prep_state'), stateBefore + 1);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4, '任务不得重复');
  assert.deepEqual(
    again.body.checklist.map((t: Json) => String(t.id)),
    checklistIds,
    '任务 id 必须稳定',
  );
  // 同一 source_key 再导入也幂等
  const againBySource = await call('POST', '/api/trip-prep', KEYS.a, { ...ticketPayload, source_key: 'another-source-key-for-same-ticket' });
  assert.equal(againBySource.status, 200, againBySource.raw);
  assert.equal(againBySource.body.trip_id, tripId);
  assert.equal(countRows('trips'), tripsBefore + 1);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4);

  // 预览已存在 → 标示 existing 并给出稳定计划
  const preview2 = await call('POST', '/api/trip-prep/preview', KEYS.a, ticketPayload);
  assert.equal(preview2.status, 200, preview2.raw);
  assert.equal(preview2.body.existing, true);
  assert.equal(preview2.body.trip.id, tripId);
  assert.equal(preview2.body.tasks.length, 4);
  assert.equal(preview2.body.changes.tasks_created, 0);
});

// ---------------------------------------------------------------------------
// 2) 勾选 + 改期：只移动 pending，已完成不动，重复导入不重复
// ---------------------------------------------------------------------------
test('改期预览/应用只移动 pending 任务；已完成任务到期日、状态不动；重导不重复', async () => {
  const [t0, t1, t2, t3] = checklistIds;
  assert.ok(t0 && t1 && t2 && t3);

  // 勾选第二个任务（出发前 3 天）
  const toggled = await call('POST', `/api/trip-prep/${tripId}/checklist/${t1}/toggle`, KEYS.a, { completed: true });
  assert.equal(toggled.status, 200, toggled.raw);
  assert.equal(toggled.body.task.status, 'completed');
  assert.equal(toggled.body.task.completed, true);
  const completedAtBefore = toggled.body.task.completed_at;
  const completedDueBefore = addDays(DEP, -3);
  assert.equal(toggled.body.task.due_date, completedDueBefore);

  // 已完成后再导入同一车票：状态与到期日均保持，任务数仍为 4
  const reimport = await call('POST', '/api/trip-prep', KEYS.a, {
    ticket_no: 'G1234',
    city_name: '成都',
    province: '四川',
    return_date: RET,
    departure_date: DEP,
    template: 'general',
  });
  assert.equal(reimport.status, 200, reimport.raw);
  const reimportedT1 = reimport.body.checklist.find((t: Json) => t.id === t1);
  assert.equal(reimportedT1.status, 'completed');
  assert.equal(reimportedT1.due_date, completedDueBefore);
  assert.equal(reimport.body.checklist.length, 4);

  // 预览改期到 DEP+5（不传 return_date → 返程同日顺延 5 天）
  const newDep = addDays(DEP, 5);
  const preview = await call('POST', `/api/trip-prep/${tripId}/reschedule/preview`, KEYS.a, { departure_date: newDep });
  assert.equal(preview.status, 200, preview.raw);
  assert.equal(preview.body.from.departure_date, DEP);
  assert.equal(preview.body.to.departure_date, newDep);
  assert.equal(preview.body.to.return_date, addDays(RET, 5));
  assert.equal(preview.body.counts.pending_total, 3);
  assert.equal(preview.body.counts.pending_moving, 3);
  assert.equal(preview.body.counts.completed_untouched, 1);
  const previewCompleted = preview.body.completed_unchanged.find((t: Json) => t.id === t1);
  assert.equal(previewCompleted.due_date, completedDueBefore, '已完成任务不参与改期移动');
  // 预览不落库
  const before = db.prepare(`SELECT start_date, end_date FROM trips WHERE id = ?`).get(tripId) as { start_date: string; end_date: string };
  assert.equal(before.start_date, DEP);
  assert.equal(before.end_date, RET);

  const applied = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, { departure_date: newDep });
  assert.equal(applied.status, 200, applied.raw);
  assert.equal(applied.body.ok, true);
  assert.equal(applied.body.applied, true);
  assert.equal(applied.body.to.return_date, addDays(RET, 5));

  const detail = await call('GET', `/api/trip-prep/${tripId}`, KEYS.a);
  assert.equal(detail.status, 200, detail.raw);
  assert.equal(detail.body.trip.start_date, newDep);
  assert.equal(detail.body.trip.end_date, addDays(RET, 5));
  assert.equal(detail.body.checklist.length, 4, '改期不得新增/复制任务');
  assert.deepEqual(
    detail.body.checklist.map((t: Json) => String(t.id)),
    checklistIds,
  );
  const byId = new Map<string, Json>(detail.body.checklist.map((t: Json) => [String(t.id), t]));
  const d0 = byId.get(t0)!;
  const d1 = byId.get(t1)!;
  const d2 = byId.get(t2)!;
  const d3 = byId.get(t3)!;
  assert.equal(d0.due_date, addDays(newDep, -7));
  assert.equal(d2.due_date, addDays(newDep, -1));
  assert.equal(d3.due_date, addDays(newDep, 0));
  assert.equal(d0.status, 'pending');
  assert.equal(d2.status, 'pending');
  assert.equal(d3.status, 'pending');
  // 已完成任务：到期日、完成时间、状态全部保持
  assert.equal(d1.status, 'completed');
  assert.equal(d1.due_date, completedDueBefore);
  assert.equal(d1.completed_at, completedAtBefore);

  // 重复 apply 同一日期：不再移动任何 pending，完成任务仍不变
  const reapply = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, { departure_date: newDep });
  assert.equal(reapply.status, 200, reapply.raw);
  assert.equal(reapply.body.counts.pending_moving, 0);
  assert.equal(reapply.body.counts.completed_untouched, 1);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4);

  // 显式传 return_date 也可用；返程早于出发必须 400
  const bad = await call('POST', `/api/trip-prep/${tripId}/reschedule/preview`, KEYS.a, { departure_date: newDep, return_date: addDays(newDep, -1) });
  assert.equal(bad.status, 400, bad.raw);
  assert.equal(bad.body.error, 'invalid_date_range');
});

// ---------------------------------------------------------------------------
// 2b) T13 改签确认复查版本：旧版本 409 零写入，按最新版本重试幂等
// ---------------------------------------------------------------------------
test('T13 改签版本复查：旧版本 409 带最新影响且零写入；同版本重试不重复写；旧客户端不带版本仍兼容', async () => {
  type TripRow = { start_date: string; end_date: string; rev: number };
  const readTrip = () => db.prepare(`SELECT start_date, end_date, rev FROM trips WHERE id = ?`).get(tripId) as TripRow;
  const before = readTrip();
  const currentVersion = Number(before.rev);
  assert.ok(currentVersion >= 1, '改期成功后 rev 至少为 1');

  const nextDep = addDays(before.start_date, 2);
  const preview = await call('POST', `/api/trip-prep/${tripId}/reschedule/preview`, KEYS.a, { departure_date: nextDep });
  assert.equal(preview.status, 200, preview.raw);
  assert.equal(preview.body.version, currentVersion, '预览返回当前行程版本供确认时复查');
  assert.equal(preview.body.counts.pending_moving, 3);
  assert.equal(preview.body.counts.completed_untouched, 1);
  // 预览零写入
  assert.deepEqual(readTrip(), before);

  // 过期版本：409 version_conflict，带最新 version 与最新只读预览；行程与任务都不变。
  const stale = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, {
    departure_date: nextDep,
    expected_version: currentVersion - 1,
  });
  assert.equal(stale.status, 409, stale.raw);
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.current_version, currentVersion);
  assert.equal(stale.body.latest.version, currentVersion);
  assert.equal(stale.body.latest.to.departure_date, nextDep);
  assert.equal(stale.body.latest.counts.pending_moving, 3);
  assert.deepEqual(readTrip(), before);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ? AND due_date = ?`, tripId, addDays(before.start_date, -7)), 1, '过期版本不得移动任何 pending 到期日');

  // 非正整数版本 → 400 invalid_body，零写入。
  for (const badVersion of [0, -1, 1.5, '3']) {
    const invalid = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, {
      departure_date: nextDep,
      expected_version: badVersion,
    });
    assert.equal(invalid.status, 400, `expected_version=${String(badVersion)} 应被拒: ${invalid.raw}`);
    assert.equal(invalid.body.error, 'invalid_body');
    assert.deepEqual(readTrip(), before);
  }

  // 同行者即使带正确版本也 403（owner-only 在版本校验之前），零写入。
  const bForbidden = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.b, {
    departure_date: nextDep,
    expected_version: currentVersion,
  });
  assert.ok([403, 404].includes(bForbidden.status), `非车主不应成功: ${bForbidden.raw}`);
  assert.deepEqual(readTrip(), before);

  // 带当前版本确认：成功，rev + 1，只移动 pending。
  const applied = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, {
    departure_date: nextDep,
    expected_version: currentVersion,
  });
  assert.equal(applied.status, 200, applied.raw);
  assert.equal(applied.body.ok, true);
  assert.equal(applied.body.applied, true);
  assert.equal(applied.body.already_applied, false);
  assert.equal(applied.body.version, currentVersion + 1);
  assert.equal(applied.body.to.departure_date, nextDep);
  const after = readTrip();
  assert.equal(after.start_date, nextDep);
  assert.equal(after.end_date, applied.body.to.return_date);
  assert.equal(Number(after.rev), currentVersion + 1);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4, '改期不得新增/复制任务');

  // 同一请求（旧版本）重试：409，latest 显示已无需再移动；不重复写。
  const retryOld = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, {
    departure_date: nextDep,
    expected_version: currentVersion,
  });
  assert.equal(retryOld.status, 409, retryOld.raw);
  assert.equal(retryOld.body.error, 'version_conflict');
  assert.equal(retryOld.body.current_version, currentVersion + 1);
  assert.equal(retryOld.body.latest.counts.pending_moving, 0);
  assert.equal(retryOld.body.latest.to.departure_date, nextDep);
  assert.deepEqual(readTrip(), after);

  // 按最新版本再次确认同一改期：已无需改动 → 200 applied:false already_applied:true，不再递增版本。
  const again = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, {
    departure_date: nextDep,
    expected_version: currentVersion + 1,
  });
  assert.equal(again.status, 200, again.raw);
  assert.equal(again.body.ok, true);
  assert.equal(again.body.applied, false);
  assert.equal(again.body.already_applied, true);
  assert.equal(again.body.version, currentVersion + 1);
  assert.equal(again.body.counts.pending_moving, 0);
  assert.equal(again.body.counts.completed_untouched, 1);
  assert.deepEqual(readTrip(), after);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4);

  // 旧客户端（不带 expected_version）重复 apply 仍 200，且不重复写（向后兼容）。
  const legacy = await call('POST', `/api/trip-prep/${tripId}/reschedule/apply`, KEYS.a, { departure_date: nextDep });
  assert.equal(legacy.status, 200, legacy.raw);
  assert.equal(legacy.body.already_applied, true);
  assert.equal(legacy.body.version, currentVersion + 1);
  assert.deepEqual(readTrip(), after);

  // 预览也不得写库。
  const previewAgain = await call('POST', `/api/trip-prep/${tripId}/reschedule/preview`, KEYS.a, { departure_date: addDays(nextDep, 1) });
  assert.equal(previewAgain.status, 200, previewAgain.raw);
  assert.equal(previewAgain.body.version, currentVersion + 1);
  assert.deepEqual(readTrip(), after);
});

// ---------------------------------------------------------------------------
// 3) 取消/退票：先预览；显式 keep_task_ids；只丢弃未完成未保留；已完成永不删除
// ---------------------------------------------------------------------------
test('退票/取消：预览区分可丢弃/始终保留；apply 显式 keep 列表；已完成任务即使不在 keep 中也保留', async () => {
  const [t0, t1, t2, t3] = checklistIds;
  assert.ok(t0 && t1 && t2 && t3);

  const preview = await call('POST', `/api/trip-prep/${tripId}/cancel/preview`, KEYS.a);
  assert.equal(preview.status, 200, preview.raw);
  assert.equal(preview.body.requires_keep_list, true);
  assert.equal(preview.body.pending.length, 3);
  assert.equal(preview.body.completed.length, 1);
  assert.deepEqual([...preview.body.droppable_task_ids].sort(), [t0, t2, t3].sort());
  assert.deepEqual(preview.body.always_retained_ids, [t1]);
  // 预览不落库
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ? AND status = 'pending'`, tripId), 3);

  // 未显式提供 keep 列表 → 400
  const missing = await call('POST', `/api/trip-prep/${tripId}/cancel/apply`, KEYS.a, {});
  assert.equal(missing.status, 400, missing.raw);
  assert.equal(missing.body.error, 'invalid_body');
  // 未知 task id → 400 且不产生任何丢弃
  const unknown = await call('POST', `/api/trip-prep/${tripId}/cancel/apply`, KEYS.a, { keep_task_ids: ['tpt_not_a_task'] });
  assert.equal(unknown.status, 400, unknown.raw);
  assert.equal(unknown.body.error, 'invalid_keep_ids');
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ? AND status = 'pending'`, tripId), 3);

  // 只保留 t2；t1 已完成也不在 keep 中 → 仍必须保留；t0/t3 丢弃
  const applied = await call('POST', `/api/trip-prep/${tripId}/cancel/apply`, KEYS.a, { keep_task_ids: [t2] });
  assert.equal(applied.status, 200, applied.raw);
  assert.equal(applied.body.ok, true);
  assert.deepEqual([...applied.body.newly_dropped_ids].sort(), [t0, t3].sort());
  assert.deepEqual(applied.body.kept_pending_ids, [t2]);
  assert.deepEqual(applied.body.retained_completed_ids, [t1]);
  assert.ok(applied.body.dropped_task_ids.includes(t0));
  assert.ok(applied.body.dropped_task_ids.includes(t3));
  assert.ok(typeof applied.body.cancelled_at === 'string');

  const detail = await call('GET', `/api/trip-prep/${tripId}`, KEYS.a);
  assert.equal(detail.status, 200, detail.raw);
  const byId = new Map<string, Json>(detail.body.checklist.map((t: Json) => [String(t.id), t]));
  assert.equal(byId.get(t0)!.status, 'dropped');
  assert.equal(byId.get(t3)!.status, 'dropped');
  assert.equal(byId.get(t2)!.status, 'pending');
  assert.equal(byId.get(t1)!.status, 'completed', '已完成任务即使不在 keep 列表中也不得删除或丢弃');
  assert.ok(byId.get(t1)!.completed_at, '已完成时间必须保留');
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, tripId), 4, '任务行只改状态，不物理删除');

  // 已丢弃任务不能通过勾选接口恢复
  const revive = await call('POST', `/api/trip-prep/${tripId}/checklist/${t0}/toggle`, KEYS.a, { completed: true });
  assert.equal(revive.status, 409, revive.raw);
  assert.equal(revive.body.error, 'task_dropped');

  // 同一 keep 列表重复 apply：幂等，不重复丢弃、不碰已完成
  const again = await call('POST', `/api/trip-prep/${tripId}/cancel/apply`, KEYS.a, { keep_task_ids: [t2] });
  assert.equal(again.status, 200, again.raw);
  assert.deepEqual(again.body.newly_dropped_ids, []);
  assert.deepEqual(again.body.kept_pending_ids, [t2]);
  assert.deepEqual(again.body.retained_completed_ids, [t1]);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ? AND status = 'completed'`, tripId), 1);

  // 列表包含该行程且计数一致
  const listA = await call('GET', '/api/trip-prep', KEYS.a);
  assert.equal(listA.status, 200, listA.raw);
  const item = (listA.body.trips as Json[]).find((t) => t.trip_id === tripId);
  assert.ok(item, 'owner 列表应包含自己的行程');
  assert.equal(item.role, 'owner');
  assert.equal(item.counts.completed, 1);
  assert.equal(item.counts.dropped, 2);
  assert.equal(item.counts.pending, 1);
  assert.equal(item.cancelled, true);
  assert.equal(item.source_key, 'ticket:g1234');
});

// ---------------------------------------------------------------------------
// 4) 可见性：private 他人不可见；共享只给 confirmed 同行；owner-only 操作对同行 403
// ---------------------------------------------------------------------------
let sharedTripId = '';
let sharedTaskIds: string[] = [];

test('可见性：private 行程同行也不可见；共享行程仅 confirmed 同行可见；越权操作被拒绝', async () => {
  // private 行程（tripId）即便有 B 的 participant 行，B 也不可见
  const bPrivateDetail = await call('GET', `/api/trip-prep/${tripId}`, KEYS.b);
  assert.equal(bPrivateDetail.status, 404, bPrivateDetail.raw);
  const bPrivatePreview = await call('GET', `/api/trip-prep/${tripId}/family-preview`, KEYS.b);
  assert.equal(bPrivatePreview.status, 404, bPrivatePreview.raw);
  const bPrivateList = await call('GET', '/api/trip-prep', KEYS.b);
  assert.equal(bPrivateList.status, 200, bPrivateList.raw);
  assert.equal((bPrivateList.body.trips as Json[]).some((t) => t.trip_id === tripId), false, 'private 行程不得出现在他人列表');

  // 创建共享家庭行程（visibility: family，同行 B）
  const shared = await call('POST', '/api/trip-prep', KEYS.a, {
    ticket_no: 'SHARED-001',
    city_name: '杭州',
    province: '浙江',
    departure_date: DEP,
    return_date: RET,
    visibility: 'family',
    participant_ids: ['m_trip_b'],
    template: 'business',
  });
  assert.equal(shared.status, 201, shared.raw);
  sharedTripId = String(shared.body.trip_id);
  sharedTaskIds = shared.body.checklist.map((t: Json) => String(t.id));
  assert.equal(shared.body.trip.visibility, 'family');

  // 同行 B：可看详情/摘要，角色 participant；不暴露 source_key/ticket_no/精确坐标/备注
  const bDetail = await call('GET', `/api/trip-prep/${sharedTripId}`, KEYS.b);
  assert.equal(bDetail.status, 200, bDetail.raw);
  assert.equal(bDetail.body.role, 'participant');
  assert.equal(bDetail.body.trip.visibility, 'family');
  assert.equal(bDetail.body.trip.lat, undefined);
  assert.equal(bDetail.body.trip.lng, undefined);
  assert.equal(bDetail.body.prep.source_key, undefined);
  assert.equal(bDetail.body.prep.ticket_no, undefined);
  assert.equal(bDetail.body.checklist.length, 4);
  assert.ok(!bDetail.raw.includes('SHARED-001'), '同行摘要不应包含票号');

  // B 的列表包含共享行程，且不带 source_key
  const bList = await call('GET', '/api/trip-prep', KEYS.b);
  const bItem = (bList.body.trips as Json[]).find((t) => t.trip_id === sharedTripId);
  assert.ok(bItem);
  assert.equal(bItem.role, 'participant');
  assert.equal(bItem.source_key, undefined);

  // 非同行 C 对 family 行程也不可见（共享摘要只给 confirmed 同行）
  const cDetail = await call('GET', `/api/trip-prep/${sharedTripId}`, KEYS.c);
  assert.equal(cDetail.status, 404, cDetail.raw);
  const cPreview = await call('GET', `/api/trip-prep/${sharedTripId}/family-preview`, KEYS.c);
  assert.equal(cPreview.status, 404, cPreview.raw);
  const cToggle = await call('POST', `/api/trip-prep/${sharedTripId}/checklist/${sharedTaskIds[0]}/toggle`, KEYS.c, { completed: true });
  assert.equal(cToggle.status, 404, cToggle.raw);
  const cList = await call('GET', '/api/trip-prep', KEYS.c);
  assert.equal((cList.body.trips as Json[]).some((t) => t.trip_id === sharedTripId), false);

  // 同行 B 可勾选共享清单（分工）
  const bToggle = await call('POST', `/api/trip-prep/${sharedTripId}/checklist/${sharedTaskIds[1]}/toggle`, KEYS.b, {});
  assert.equal(bToggle.status, 200, bToggle.raw);
  assert.equal(bToggle.body.task.status, 'completed');

  // owner-only 操作对同行返回 403
  const bReschedule = await call('POST', `/api/trip-prep/${sharedTripId}/reschedule/apply`, KEYS.b, { departure_date: addDays(DEP, 1) });
  assert.equal(bReschedule.status, 403, bReschedule.raw);
  const bCancel = await call('POST', `/api/trip-prep/${sharedTripId}/cancel/apply`, KEYS.b, { keep_task_ids: [] });
  assert.equal(bCancel.status, 403, bCancel.raw);
  const bCandidates = await call('GET', `/api/trip-prep/${sharedTripId}/post-trip/candidates`, KEYS.b);
  assert.equal(bCandidates.status, 403, bCandidates.raw);
  // 未登录/无身份 → 401
  const anon = await call('GET', `/api/trip-prep/${sharedTripId}`, 'lof_not_a_real_key');
  assert.equal(anon.status, 401, anon.raw);
  // 未知 trip → 404（不泄露存在性）
  const missing = await call('GET', '/api/trip-prep/trp_does_not_exist', KEYS.a);
  assert.equal(missing.status, 404, missing.raw);
});

// ---------------------------------------------------------------------------
// 5) 旅后候选：仅 owner、同时间窗 + 地点证据；去重；默认不共享
// ---------------------------------------------------------------------------
let postTripId = '';
let p1Cand = '';
let p2Cand = '';
let t1Cand = '';
let p1SourceId = '';
let t1SourceId = '';

test('旅后候选：私人照片/账目默认不共享；重复 URL 只一个候选；只有时间窗 + 可信地点才推荐', async () => {
  const tripNotes = '私人备注-不要出现在家庭摘要';
  const created = await call('POST', '/api/trip-prep', KEYS.a, {
    ticket_no: 'POST-001',
    city_name: '成都',
    province: '四川',
    country: '中国',
    lat: 30.67,
    lng: 104.06,
    departure_date: DEP,
    return_date: RET,
    visibility: 'family',
    participant_ids: ['m_trip_b'],
    template: 'general',
    notes: tripNotes,
  });
  assert.equal(created.status, 201, created.raw);
  postTripId = String(created.body.trip_id);

  // 甲的私人照片：时间窗内 + 说明文字含地点
  p1SourceId = 'fp_trip_p1';
  const p1Url = '/api/uploads/11111111-1111-4111-8111-111111111111.jpg';
  addPhoto(p1SourceId, 'm_trip_a', p1Url, `${DEP}T10:00:00.000Z`, '成都·宽窄巷子');
  addPhoto('fp_trip_p2', 'm_trip_a', '/api/uploads/22222222-2222-4222-8222-222222222222.jpg', `${RET}T18:00:00.000Z`, '成都 火锅');
  // 与 p1 同 URL 的重复导入行 → 只应有一个候选
  addPhoto('fp_trip_p1_dup', 'm_trip_a', p1Url, `${DEP}T10:05:00.000Z`, '成都 宽窄巷子 重复导入');
  // 时间窗外
  addPhoto('fp_trip_out', 'm_trip_a', '/api/uploads/33333333-3333-4333-8333-333333333333.jpg', `${addDays(DEP, -3)}T10:00:00.000Z`, '成都');
  // 时间窗内但没有可信地点证据（说明不含目的地）
  addPhoto('fp_trip_noloc', 'm_trip_a', '/api/uploads/44444444-4444-4444-8444-444444444444.jpg', `${DEP}T11:00:00.000Z`, '路边随手拍');
  // 其它城市
  addPhoto('fp_trip_other', 'm_trip_a', '/api/uploads/55555555-5555-4555-8555-555555555555.jpg', `${DEP}T12:00:00.000Z`, '杭州西湖');
  // 乙的照片（同一时间/地点）→ 不得进入甲的候选
  addPhoto('fp_trip_b', 'm_trip_b', '/api/uploads/66666666-6666-4666-8666-666666666666.jpg', `${DEP}T13:00:00.000Z`, '成都 人民公园');

  t1SourceId = 'txn_trip_t1';
  addTxn(t1SourceId, 'm_trip_a', 88.5, `${DEP}T12:00:00.000Z`, '成都火锅', { category: '餐饮' });
  addTxn('txn_trip_t2', 'm_trip_a', 20, `${DEP}T13:00:00.000Z`, '杭州咖啡');
  addTxn('txn_trip_t3', 'm_trip_a', 30, `${addDays(DEP, -4)}T12:00:00.000Z`, '成都地铁');
  addTxn('txn_trip_t4', 'm_trip_a', 60, `${DEP}T14:00:00.000Z`, '宽窄巷子门票'); // 无城市关键词且未关联行程 → 不推荐
  addTxn('txn_trip_t5', 'm_trip_a', 12, `${DEP}T15:00:00.000Z`, '成都', { tripId: tripId }); // 已关联其它行程 → 不抢
  addTxn('txn_trip_transfer', 'm_trip_a', 100, `${DEP}T16:00:00.000Z`, '成都转账', { kind: 'transfer' }); // 非消费
  addTxn('txn_trip_b', 'm_trip_b', 66, `${DEP}T12:00:00.000Z`, '成都 乙的消费');

  const cand = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.a);
  assert.equal(cand.status, 200, cand.raw);
  assert.equal(cand.body.available, true, cand.raw);
  assert.equal(cand.body.reason, null);
  assert.equal(cand.body.window.start_date, DEP);
  assert.equal(cand.body.window.end_date, RET);

  const photoIds: string[] = cand.body.photos.map((p: Json) => String(p.candidate_id));
  assert.equal(photoIds.length, 2, `应只推荐 p1（去重后）与 p2，实际：${JSON.stringify(photoIds)}`);
  assert.equal(new Set(photoIds).size, 2);
  assert.ok(photoIds.every((id) => id.startsWith('photo:')));
  const p1 = cand.body.photos.find((p: Json) => p.source_id === p1SourceId) ?? cand.body.photos[0];
  assert.ok(p1);
  p1Cand = String(p1.candidate_id);
  p2Cand = String(cand.body.photos.find((p: Json) => p.source_id === 'fp_trip_p2')?.candidate_id ?? '');
  assert.ok(p1Cand && p2Cand && p1Cand !== p2Cand);
  assert.equal(cand.body.photos.some((p: Json) => p.source_id === 'fp_trip_p1_dup'), false, '重复 URL 不得产生第二个候选');
  assert.equal(cand.body.photos.some((p: Json) => p.source_id === 'fp_trip_out'), false);
  assert.equal(cand.body.photos.some((p: Json) => p.source_id === 'fp_trip_noloc'), false);
  assert.equal(cand.body.photos.some((p: Json) => p.source_id === 'fp_trip_other'), false);
  assert.equal(cand.body.photos.some((p: Json) => p.source_id === 'fp_trip_b'), false);
  assert.equal(cand.body.photos.every((p: Json) => p.selected === false), true);

  const txnIds: string[] = cand.body.transactions.map((t: Json) => String(t.candidate_id));
  assert.deepEqual(txnIds, [`txn:${t1SourceId}`], `只应推荐甲的时间窗内带地点证据的消费，实际：${JSON.stringify(txnIds)}`);
  t1Cand = txnIds[0]!;
  assert.equal(cand.body.transactions[0].amount, 88.5);
  assert.equal(cand.body.transactions[0].selected, false);
  assert.equal(cand.body.transactions[0].linked_to_trip, false);
  assert.equal(cand.body.selected.photos.length, 0);
  assert.equal(cand.body.selected.transactions.length, 0);

  // 重复请求候选：同一结果（不会因重新生成多出候选）
  const candAgain = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.a);
  assert.deepEqual(
    candAgain.body.photos.map((p: Json) => p.candidate_id),
    photoIds,
  );
  assert.deepEqual(
    candAgain.body.transactions.map((t: Json) => t.candidate_id),
    txnIds,
  );

  // 默认不共享：生成候选后，账目仍未关联行程；家庭预览里没有任何照片/消费/金额/坐标/备注
  const txnRow = db.prepare(`SELECT trip_id, amount FROM transactions WHERE id = ?`).get(t1SourceId) as { trip_id: string | null; amount: number };
  assert.equal(txnRow.trip_id, null, '仅在生成候选时不得修改交易 trip_id');
  assert.equal(countRows('trip_prep_selections', `WHERE trip_id = ?`, postTripId), 0);
  const familyPreview = await call('GET', `/api/trip-prep/${postTripId}/family-preview`, KEYS.b);
  assert.equal(familyPreview.status, 200, familyPreview.raw);
  assert.equal(familyPreview.body.shared.photos.length, 0);
  assert.equal(familyPreview.body.shared.transactions.length, 0);
  assert.ok(!familyPreview.raw.includes(p1Url), '未选择的照片 URL 不得出现在家庭预览');
  assert.ok(!familyPreview.raw.includes('成都火锅'), '未选择的消费备注不得出现在家庭预览');
  assert.ok(!familyPreview.raw.includes('88.5'), '未选择的消费金额不得出现在家庭预览');
  assert.ok(!familyPreview.raw.includes('30.67') && !familyPreview.raw.includes('104.06'), '精确坐标不得出现在家庭预览');
  assert.ok(!familyPreview.raw.includes(tripNotes), '私密行程备注不得出现在家庭预览');
  assert.equal((familyPreview.body.trip as Json).lat, undefined);
  assert.equal((familyPreview.body.trip as Json).lng, undefined);
  assert.equal(JSON.stringify(familyPreview.body).includes('"lat"'), false);

  // 跨成员：同行 B 不能读候选/选择；非同行 C 连行程都看不到
  const bCand = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.b);
  assert.equal(bCand.status, 403, bCand.raw);
  const bSelect = await call('POST', `/api/trip-prep/${postTripId}/post-trip/select`, KEYS.b, { candidate_ids: [p1Cand] });
  assert.equal(bSelect.status, 403, bSelect.raw);
  const cCand = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.c);
  assert.equal(cCand.status, 404, cCand.raw);
  // 甲的候选里不能选到乙的账目
  const selectB = await call('POST', `/api/trip-prep/${postTripId}/post-trip/select`, KEYS.a, { candidate_ids: ['txn:txn_trip_b'] });
  assert.equal(selectB.status, 400, selectB.raw);
  assert.equal(selectB.body.error, 'invalid_candidate');
  // 乙的交易保持原样
  const bTxn = db.prepare(`SELECT trip_id FROM transactions WHERE id = 'txn_trip_b'`).get() as { trip_id: string | null };
  assert.equal(bTxn.trip_id, null);

  // 返程日之前不推荐候选
  const future = await call('POST', '/api/trip-prep', KEYS.a, {
    ticket_no: 'FUTURE-001',
    city_name: '成都',
    departure_date: addDays(TODAY, 3),
    return_date: addDays(TODAY, 5),
    template: 'general',
  });
  assert.equal(future.status, 201, future.raw);
  const futureCand = await call('GET', `/api/trip-prep/${future.body.trip_id}/post-trip/candidates`, KEYS.a);
  assert.equal(futureCand.status, 200, futureCand.raw);
  assert.equal(futureCand.body.available, false);
  assert.equal(futureCand.body.reason, 'trip_not_returned');
  assert.equal(futureCand.body.photos.length, 0);
  assert.equal(futureCand.body.transactions.length, 0);
});

// ---------------------------------------------------------------------------
// 6) 显式 select 才写入；重复选择幂等；unselect 只去关系，重生成不再出现
// ---------------------------------------------------------------------------
test('显式 select：只选中的照片/消费进入摘要；重复幂等；unselect 仅撤销关系且重新生成不再出现', async () => {
  const p1Url = '/api/uploads/11111111-1111-4111-8111-111111111111.jpg';
  const photosBefore = countRows('family_photos', `WHERE owner_id = ?`, 'm_trip_a');
  const txnRowBefore = db.prepare(`SELECT amount, note, trip_id FROM transactions WHERE id = ?`).get(t1SourceId) as { amount: number; note: string | null; trip_id: string | null };
  assert.equal(txnRowBefore.trip_id, null);

  // 第一次显式选择（只选 p1 与 t1，不选 p2）
  const sel1 = await call('POST', `/api/trip-prep/${postTripId}/post-trip/select`, KEYS.a, { candidate_ids: [p1Cand, t1Cand] });
  assert.equal(sel1.status, 200, sel1.raw);
  assert.equal(sel1.body.ok, true);
  assert.deepEqual([...sel1.body.selected_ids].sort(), [p1Cand, t1Cand].sort());
  assert.equal(sel1.body.selected.photos.length, 1);
  assert.equal(sel1.body.selected.transactions.length, 1);

  // 账目此时才写 trip_id；照片原记录不变、不增行
  const txnLinked = db.prepare(`SELECT trip_id, amount, note FROM transactions WHERE id = ?`).get(t1SourceId) as { trip_id: string | null; amount: number; note: string | null };
  assert.equal(txnLinked.trip_id, postTripId);
  assert.equal(Number(txnLinked.amount), 88.5);
  assert.equal(countRows('trip_prep_selections', `WHERE trip_id = ? AND status = 'selected'`, postTripId), 2);
  assert.equal(countRows('family_photos', `WHERE owner_id = ?`, 'm_trip_a'), photosBefore);
  assert.equal(countRows('transactions', `WHERE id = ?`, t1SourceId), 1);

  // 重复选择：幂等（关系数不变，不重复写入）
  const sel2 = await call('POST', `/api/trip-prep/${postTripId}/post-trip/select`, KEYS.a, { candidate_ids: [p1Cand, t1Cand] });
  assert.equal(sel2.status, 200, sel2.raw);
  assert.equal(sel2.body.changed, 0, '重复 select 应为幂等无变化');
  assert.equal(countRows('trip_prep_selections', `WHERE trip_id = ? AND status = 'selected'`, postTripId), 2);
  assert.deepEqual([...sel2.body.selected_ids].sort(), [p1Cand, t1Cand].sort());

  // 家庭预览：仅出现已选择的 p1 与 t1；p2 未选不出现；坐标/备注仍不出现
  const previewB = await call('GET', `/api/trip-prep/${postTripId}/family-preview`, KEYS.b);
  assert.equal(previewB.status, 200, previewB.raw);
  assert.equal(previewB.body.shared.photos.length, 1);
  assert.equal(previewB.body.shared.photos[0].photo_url, p1Url);
  assert.equal(previewB.body.shared.transactions.length, 1);
  assert.equal(Number(previewB.body.shared.transactions[0].amount), 88.5);
  assert.ok(previewB.raw.includes(p1Url));
  assert.ok(!previewB.raw.includes('/api/uploads/22222222-2222-4222-8222-222222222222.jpg'), '未选中的 p2 不得出现');
  assert.ok(!previewB.raw.includes('宽窄巷子门票'), '未选中的消费不得出现');
  assert.ok(!previewB.raw.includes('30.67') && !previewB.raw.includes('104.06'));
  assert.ok(!previewB.raw.includes('私人备注-不要出现在家庭摘要'));

  // 同行 B 详情中的 selected 与家庭预览一致（仍不含 private 字段）
  const detailB = await call('GET', `/api/trip-prep/${postTripId}`, KEYS.b);
  assert.equal(detailB.status, 200, detailB.raw);
  assert.equal(detailB.body.selected.photos.length, 1);
  assert.equal(detailB.body.selected.transactions.length, 1);
  assert.equal(detailB.body.prep.source_key, undefined);

  // 导出 Markdown：只含已选择共享项
  const md = await call('GET', `/api/trip-prep/${postTripId}/export?format=markdown`, KEYS.b);
  assert.equal(md.status, 200, md.raw);
  assert.ok(String(md.headers['content-type'] ?? '').includes('text/markdown'), String(md.headers['content-type']));
  assert.ok(md.raw.includes(p1Url));
  assert.ok(md.raw.includes('88.50'));
  assert.ok(!md.raw.includes('22222222-2222-4222-8222-222222222222.jpg'));
  assert.ok(!md.raw.includes('30.67') && !md.raw.includes('104.06'));
  assert.ok(!md.raw.includes('私人备注-不要出现在家庭摘要'));

  // 取消分享 p1：只删关系，照片原记录保留；家庭预览立即移除；重新生成候选不含 p1
  const unselP = await call('POST', `/api/trip-prep/${postTripId}/post-trip/unselect`, KEYS.a, { candidate_ids: [p1Cand] });
  assert.equal(unselP.status, 200, unselP.raw);
  assert.deepEqual(unselP.body.selected_ids, [t1Cand]);
  assert.equal(unselP.body.selected.photos.length, 0);
  assert.equal(countRows('trip_prep_selections', `WHERE trip_id = ? AND candidate_key = ? AND status = 'selected'`, postTripId, p1Cand), 0);
  assert.equal(countRows('family_photos', `WHERE id = ? AND deleted_at IS NULL`, p1SourceId), 1, 'unselect 不得删除原始照片');
  assert.equal(countRows('family_photos', `WHERE owner_id = ?`, 'm_trip_a'), photosBefore);

  const familyAfterP = await call('GET', `/api/trip-prep/${postTripId}/family-preview`, KEYS.b);
  assert.equal(familyAfterP.status, 200, familyAfterP.raw);
  assert.equal(familyAfterP.body.shared.photos.length, 0);
  assert.ok(!familyAfterP.raw.includes(p1Url), '取消分享后家庭预览不得再包含该照片');
  assert.equal(familyAfterP.body.shared.transactions.length, 1, '未取消的消费分享不受影响');

  const candAfterP = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.a);
  assert.equal(candAfterP.status, 200, candAfterP.raw);
  const photoIdsAfterP: string[] = candAfterP.body.photos.map((p: Json) => String(p.candidate_id));
  assert.equal(photoIdsAfterP.includes(p1Cand), false, '取消分享后重新生成候选应排除该照片');
  assert.equal(photoIdsAfterP.includes(p2Cand), true, '其它未取消的候选仍在');
  assert.equal(candAfterP.body.selected.photos.length, 0);
  assert.equal(candAfterP.body.selected.transactions.length, 1);

  // 取消分享 t1：账目 trip_id 恢复空（不删除原交易/金额/备注），家庭预览同步移除
  const unselT = await call('POST', `/api/trip-prep/${postTripId}/post-trip/unselect`, KEYS.a, { candidate_ids: [t1Cand] });
  assert.equal(unselT.status, 200, unselT.raw);
  assert.deepEqual(unselT.body.selected_ids, []);
  assert.equal(countRows('trip_prep_selections', `WHERE trip_id = ? AND status = 'selected'`, postTripId), 0);
  const txnUnlinked = db.prepare(`SELECT trip_id, amount, note FROM transactions WHERE id = ?`).get(t1SourceId) as { trip_id: string | null; amount: number; note: string | null };
  assert.equal(txnUnlinked.trip_id, null);
  assert.equal(Number(txnUnlinked.amount), 88.5);
  assert.equal(txnUnlinked.note, '成都火锅');
  assert.equal(countRows('transactions', `WHERE id = ? AND deleted_at IS NULL`, t1SourceId), 1, 'unselect 不得删除原交易');

  const familyAfterT = await call('GET', `/api/trip-prep/${postTripId}/family-preview`, KEYS.b);
  assert.equal(familyAfterT.status, 200, familyAfterT.raw);
  assert.equal(familyAfterT.body.shared.transactions.length, 0);
  assert.ok(!familyAfterT.raw.includes('88.5'), '取消分享后家庭预览不得再包含该金额');
  const mdAfter = await call('GET', `/api/trip-prep/${postTripId}/export?format=markdown`, KEYS.b);
  assert.ok(mdAfter.raw.includes('未选择分享照片'));
  assert.ok(mdAfter.raw.includes('未选择分享消费'));
  assert.ok(!mdAfter.raw.includes(p1Url));
  assert.ok(!mdAfter.raw.includes('88.50'));

  const candAfterT = await call('GET', `/api/trip-prep/${postTripId}/post-trip/candidates`, KEYS.a);
  assert.equal(candAfterT.status, 200, candAfterT.raw);
  const txnIdsAfterT: string[] = candAfterT.body.transactions.map((t: Json) => String(t.candidate_id));
  assert.equal(txnIdsAfterT.includes(t1Cand), false, '取消分享后重新生成候选应排除该消费');
  assert.equal(txnIdsAfterT.includes(`txn:txn_trip_t4`), false);

  // 重复 unselect 幂等：无变化、不报错
  const unselAgain = await call('POST', `/api/trip-prep/${postTripId}/post-trip/unselect`, KEYS.a, { candidate_ids: [p1Cand, t1Cand] });
  assert.equal(unselAgain.status, 200, unselAgain.raw);
  assert.equal(unselAgain.body.changed, 0);
  assert.deepEqual(unselAgain.body.removed_ids, []);
  assert.equal(countRows('trip_prep_tasks', `WHERE trip_id = ?`, postTripId), 4, '旅后整理过程不得改动清单任务');
});
