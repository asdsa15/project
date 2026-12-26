/**
 * v2.5.15 服务端专项测试：
 * 1) 疑似重复账单服务端持久化忽略（duplicate_ignore 表、内容指纹过滤、不误杀同额不同时间）；
 * 2) 账单导入金额与方向明确行直接 confirmed 入账（消费/转账/退款/自动扣款/红包），
 *    内部划转保持 recorded，仅缺金额或方向不明进 pending，重复导入幂等 skipped；
 * 3) 历史积压导入 pending 事件一次性批量入账（batchResolvePendingPaymentEvents）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-v2515-test-'));
const ADMIN_KEY = 'lof_v2515_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const {
  collectReconcileItems,
  duplicateContentFingerprint,
  addIgnoredDuplicateFingerprints,
  removeIgnoredDuplicateFingerprints,
} = await import('../src/modules/v17/reconcile.js');
const { importTransactions } = await import('../src/lib/import-csv.js');
const { batchResolvePendingPaymentEvents } = await import('../src/lib/payment-events.js');

const cleanups: Array<() => Promise<void> | void> = [];
let seq = 0;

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
    closeDb();
  } catch {
    /* ignore */
  }
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

async function setupEnv() {
  closeDb();
  seq += 1;
  const dir = join(TEST_ROOT, `case-${seq}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'test.db');
  const db = getDb();
  bootstrapAdmin();
  const admin = findMemberByKey(ADMIN_KEY)!;
  const app = await buildApp();
  cleanups.push(async () => {
    await app.close();
    closeDb();
  });
  return { db, admin, app };
}

test('v2.5.15 疑似重复忽略：写入指纹后过滤该组，同金额不同时间另一组不误杀', async () => {
  const { db, admin, app } = await setupEnv();
  const ts = '2026-12-25T08:00:00.000Z';

  // 第 1 组：08:00 与 08:03 两笔 25 元咖啡（10 分钟内疑似重复）
  const idA1 = randomUUID();
  const idA2 = randomUUID();
  // 第 2 组：14:00 与 14:04 另两笔同金额 25 元咖啡（不同时间，不应被误杀）
  const idB1 = randomUUID();
  const idB2 = randomUUID();

  const insertTxn = db.prepare(
    `INSERT INTO transactions
       (id, owner_id, amount, type, category, note, counterparty, source, confirm_status, occurred_at, created_at, updated_at)
     VALUES (?, ?, 25, 'expense', '餐饮', '瑞幸咖啡', '瑞幸咖啡', 'manual', 'confirmed', ?, ?, ?)`,
  );
  insertTxn.run(idA1, admin.id, '2026-12-25T08:00:00.000Z', ts, ts);
  insertTxn.run(idA2, admin.id, '2026-12-25T08:03:00.000Z', ts, ts);
  insertTxn.run(idB1, admin.id, '2026-12-25T14:00:00.000Z', ts, ts);
  insertTxn.run(idB2, admin.id, '2026-12-25T14:04:00.000Z', ts, ts);

  const before = collectReconcileItems(db, admin.id).filter((i) => i.kind === 'duplicate_suspect');
  assert.ok(before.some((i) => i.source_id === idA2), '未忽略前应提示第 1 组后笔');
  assert.ok(before.some((i) => i.source_id === idB2), '未忽略前应提示第 2 组后笔');

  // 通过接口写入第 1 组后笔内容指纹
  const fpA2 = duplicateContentFingerprint(admin.id, {
    type: 'expense',
    amount: 25,
    occurred_at: '2026-12-25T08:03:00.000Z',
    counterparty: '瑞幸咖啡',
    note: '瑞幸咖啡',
  });
  const postRes = await app.inject({
    method: 'POST',
    url: '/api/reconcile/duplicate-ignores',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: { fingerprints: [fpA2] },
  });
  assert.equal(postRes.statusCode, 200);
  assert.equal(postRes.json().added, 1);

  const after = collectReconcileItems(db, admin.id).filter((i) => i.kind === 'duplicate_suspect');
  assert.equal(after.some((i) => i.source_id === idA2), false, '已忽略的第 1 组不再返回');
  assert.equal(after.some((i) => i.source_id === idB2), true, '同金额不同时间的第 2 组仍应提示（不误杀）');

  // 验证幂等写入
  const dupAdded = addIgnoredDuplicateFingerprints(db, admin.id, [fpA2]);
  assert.equal(dupAdded, 0);
});

test('v2.5.15 取消疑似重复忽略：DELETE 按成员作用域幂等恢复，不影响其他成员或同额另一组', async () => {
  const { db, admin, app } = await setupEnv();
  const ts = '2026-12-26T09:00:00.000Z';

  // 另一成员（不同 owner 的相同内容不会与管理员共用一个忽略指纹）。
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES ('m-other', '另一成员', 'hash-other', 'member', ?, 1, ?, ?)`,
  ).run(ts, ts, ts);
  const insertTxn = db.prepare(
    `INSERT INTO transactions
       (id, owner_id, amount, type, category, note, counterparty, source, confirm_status, occurred_at, created_at, updated_at)
     VALUES (?, ?, 25, 'expense', '餐饮', ?, ?, 'manual', 'confirmed', ?, ?, ?)`,
  );
  const idA1 = randomUUID();
  const idA2 = randomUUID();
  const idB1 = randomUUID();
  const idB2 = randomUUID();
  insertTxn.run(idA1, admin.id, '瑞幸咖啡', '瑞幸咖啡', '2026-12-26T08:00:00.000Z', ts, ts);
  insertTxn.run(idA2, admin.id, '瑞幸咖啡', '瑞幸咖啡', '2026-12-26T08:03:00.000Z', ts, ts);
  // 第 2 组：同额不同商户/时间，单独一组，忽略第 1 组不应影响它。
  insertTxn.run(idB1, admin.id, '星巴克', '星巴克', '2026-12-26T14:00:00.000Z', ts, ts);
  insertTxn.run(idB2, admin.id, '星巴克', '星巴克', '2026-12-26T14:04:00.000Z', ts, ts);
  insertTxn.run('o-1', 'm-other', '瑞幸咖啡', '瑞幸咖啡', '2026-12-26T08:00:00.000Z', ts, ts);
  insertTxn.run('o-2', 'm-other', '瑞幸咖啡', '瑞幸咖啡', '2026-12-26T08:03:00.000Z', ts, ts);

  const fpA2 = duplicateContentFingerprint(admin.id, {
    type: 'expense',
    amount: 25,
    occurred_at: '2026-12-26T08:03:00.000Z',
    counterparty: '瑞幸咖啡',
    note: '瑞幸咖啡',
  });
  const fpB2 = duplicateContentFingerprint(admin.id, {
    type: 'expense',
    amount: 25,
    occurred_at: '2026-12-26T14:04:00.000Z',
    counterparty: '星巴克',
    note: '星巴克',
  });
  const fpO2 = duplicateContentFingerprint('m-other', {
    type: 'expense',
    amount: 25,
    occurred_at: '2026-12-26T08:03:00.000Z',
    counterparty: '瑞幸咖啡',
    note: '瑞幸咖啡',
  });
  const auth = { 'x-api-key': ADMIN_KEY };
  const postRes = await app.inject({
    method: 'POST',
    url: '/api/reconcile/duplicate-ignores',
    headers: auth,
    payload: { fingerprints: [fpA2, fpB2] },
  });
  assert.equal(postRes.statusCode, 200);
  assert.equal(postRes.json().added, 2);
  // 另一成员自己的忽略记录（只属于 m-other）
  addIgnoredDuplicateFingerprints(db, 'm-other', [fpO2]);
  const dupsBefore = collectReconcileItems(db, admin.id).filter((i) => i.kind === 'duplicate_suspect');
  assert.deepEqual(dupsBefore.map((i) => i.source_id).sort(), []);

  // 管理员尝试一起取消「别的成员」的指纹：只删自己的 fpA2，fpO2 不动；同额另一组 fpB2 保留。
  const del1 = await app.inject({
    method: 'DELETE',
    url: `/api/reconcile/duplicate-ignores?fingerprints=${encodeURIComponent(fpA2)}&fingerprints=${encodeURIComponent(fpO2)}`,
    headers: auth,
  });
  assert.equal(del1.statusCode, 200);
  assert.equal(del1.json().removed, 1);
  assert.deepEqual(del1.json().fingerprints, [fpB2]);

  const dupsAfter = collectReconcileItems(db, admin.id).filter((i) => i.kind === 'duplicate_suspect');
  assert.deepEqual(dupsAfter.map((i) => i.source_id), [idA2], '取消忽略的第 1 组后笔恢复提示，仍忽略的第 2 组不恢复');
  const otherRow = db
    .prepare(`SELECT COUNT(*) AS n FROM duplicate_ignore WHERE owner_id = 'm-other' AND fingerprint = ?`)
    .get(fpO2) as { n: number };
  assert.equal(otherRow.n, 1, '其他成员的忽略记录不能被管理员删除');
  const otherDups = collectReconcileItems(db, 'm-other').filter((i) => i.kind === 'duplicate_suspect');
  assert.deepEqual(otherDups.map((i) => i.source_id), []);

  // 幂等：再次取消同一指纹，removed=0 且不报错。
  const del2 = await app.inject({
    method: 'DELETE',
    url: `/api/reconcile/duplicate-ignores?fingerprints=${encodeURIComponent(fpA2)}`,
    headers: auth,
  });
  assert.equal(del2.statusCode, 200);
  assert.equal(del2.json().removed, 0);
  assert.deepEqual(del2.json().fingerprints, [fpB2]);

  // 空参数不误删任何记录。
  const delEmpty = await app.inject({
    method: 'DELETE',
    url: '/api/reconcile/duplicate-ignores',
    headers: auth,
  });
  assert.equal(delEmpty.statusCode, 200);
  assert.equal(delEmpty.json().removed, 0);
  assert.deepEqual(delEmpty.json().fingerprints, [fpB2]);

  // 取消最后一个忽略后列表清空：两组都重新提示。
  const del3 = await app.inject({
    method: 'DELETE',
    url: `/api/reconcile/duplicate-ignores?fp=${encodeURIComponent(fpB2)}`,
    headers: auth,
  });
  assert.equal(del3.statusCode, 200);
  assert.equal(del3.json().removed, 0, '未知 query 参数不会删除记录');
  const del4 = await app.inject({
    method: 'DELETE',
    url: `/api/reconcile/duplicate-ignores?fingerprints=${encodeURIComponent(fpB2)}`,
    headers: auth,
  });
  assert.equal(del4.statusCode, 200);
  assert.equal(del4.json().removed, 1);
  assert.deepEqual(del4.json().fingerprints, []);
  const finalDups = collectReconcileItems(db, admin.id).filter((i) => i.kind === 'duplicate_suspect');
  assert.deepEqual(finalDups.map((i) => i.source_id).sort(), [idA2, idB2].sort());

  // 另一成员自己的指纹可被自己作用域取消（辅助函数直测）。
  assert.equal(removeIgnoredDuplicateFingerprints(db, 'm-other', [fpO2]), 1);
  const restoredOther = collectReconcileItems(db, 'm-other').filter((i) => i.kind === 'duplicate_suspect');
  assert.deepEqual(restoredOther.map((i) => i.source_id), ['o-2']);
});

test('v2.5.15 账单导入直入：四类明确行直接 confirmed 入账，仅缺金额/方向不明进 pending，重复导入跳过', async () => {
  const { db, admin } = await setupEnv();
  const csv = [
    '交易时间,交易类型,交易对方,收/支,金额(元),交易单号',
    '2026-12-24 11:19:00,商户消费,美团外卖,支出,¥16.00,SN001',
    '2026-12-24 12:00:00,转账,张三,支出,¥100.00,SN002',
    '2026-12-24 13:00:00,商户消费-退款,淘宝退款,收入,¥30.50,SN003',
    '2026-12-24 14:00:00,自动扣款,微信云存储,支出,¥12.00,SN004',
    '2026-12-24 15:00:00,微信红包,李四,收入,¥8.88,SN005',
    '2026-12-24 16:00:00,零钱通转入,零钱通,不计收支,¥500.00,SN006',
    '2026-12-24 17:00:00,微信红包,王五,收入,,SN007',
    '2026-12-24 18:00:00,转账,赵六,未知,¥20.00,SN008',
  ].join('\n');

  const res1 = importTransactions(db, admin, csv);
  assert.equal(res1.errors.length, 0);
  // 5 条金额与方向明确行全部直接入账（消费/转账/退款/自动扣款/有金额红包）
  assert.equal(res1.imported, 5);
  assert.equal(res1.skipped, 0);
  assert.equal(res1.recorded_internal, 1);
  assert.equal(res1.pending_review?.count, 2);
  assert.equal(res1.pending_review?.needs_amount, 1);
  assert.equal(res1.pending_review?.unknown_direction, 1);

  const txns = db
    .prepare(`SELECT amount, type, kind, category, confirm_status FROM transactions WHERE owner_id = ? AND deleted_at IS NULL`)
    .all(admin.id) as Array<{ amount: number; type: string; kind: string; category: string | null; confirm_status: string }>;
  assert.equal(txns.length, 5);
  assert.ok(txns.every((t) => t.confirm_status === 'confirmed'));

  const expenseSum = txns.filter((t) => t.type === 'expense').reduce((s, t) => s + t.amount, 0);
  const incomeSum = txns.filter((t) => t.type === 'income').reduce((s, t) => s + t.amount, 0);
  assert.equal(Math.round(expenseSum * 100), Math.round((16 + 100 + 12) * 100));
  assert.equal(Math.round(incomeSum * 100), Math.round((30.5 + 8.88) * 100));

  const refundRow = txns.find((t) => t.kind === 'refund');
  assert.equal(refundRow?.type, 'income');
  assert.equal(refundRow?.category, '退款');

  const events = db
    .prepare(`SELECT kind, status, exclude_from_ledger, needs_amount FROM payment_events WHERE owner_id = ? AND deleted_at IS NULL`)
    .all(admin.id) as Array<{ kind: string; status: string; exclude_from_ledger: number; needs_amount: number }>;
  assert.equal(events.length, 3);
  assert.equal(events.filter((e) => e.status === 'recorded' && e.exclude_from_ledger === 1).length, 1);
  assert.equal(events.filter((e) => e.status === 'pending').length, 2);

  // 同文件重复导入：全部跳过，不重复入账
  const res2 = importTransactions(db, admin, csv);
  assert.equal(res2.imported, 0);
  assert.equal(res2.skipped, 5);
  assert.equal(res2.payment_events?.created, 0);
  assert.equal(res2.payment_events?.skipped, 3);
});

test('v2.5.15 历史积压导入 pending 事件一次性批量入账（保留缺金额项）', async () => {
  const { db, admin, app } = await setupEnv();
  const ts = '2026-12-25T09:00:00.000Z';
  const ins = db.prepare(
    `INSERT INTO payment_events
       (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger,
        channel, source, counterparty, note, dedup_hash, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, 'pending', ?, ?, 0, 'csv', 'csv', ?, ?, ?, ?, ?, ?)`,
  );
  // 2 条历史积压明确金额事件
  ins.run(randomUUID(), admin.id, 'transfer', 'expense', 5000, 0, '小明', 'AA 聚餐', 'legacy-1', ts, ts, ts);
  ins.run(randomUUID(), admin.id, 'refund', 'refund', 1800, 0, '美团', '订单退款', 'legacy-2', ts, ts, ts);
  // 1 条缺金额红包（不应被盲目入账）
  ins.run(randomUUID(), admin.id, 'red_packet', 'income', null, 1, '大姑', '红包', 'legacy-3', ts, ts, ts);

  const res = await app.inject({
    method: 'POST',
    url: '/api/payment-events/batch-resolve',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: { source: 'csv' },
  });
  assert.equal(res.statusCode, 200);
  const body = res.json();
  assert.equal(body.resolved, 2);
  assert.equal(body.skipped, 1);
  assert.equal(body.remaining_pending, 1);

  // 再次调用幂等
  const res2 = batchResolvePendingPaymentEvents(db, admin, { source: 'csv' });
  assert.equal(res2.resolved, 0);
  assert.equal(res2.remaining_pending, 1);
});
