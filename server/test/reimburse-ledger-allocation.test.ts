/**
 * LifeOS · 跨模块实际流水分配互斥（报销 settlement × 账本流水）集成测试
 * 运行：cd server && npx tsx --test test/reimburse-ledger-allocation.test.ts
 *
 * 覆盖（§3.3 D / §6.1：同一实际回款/退款流水不能同时抵报销和售后，也不能重复分配或超额分配）：
 *  - 合法到账成功并回写交易备注；同一 txn 再被另一张报销单 / 同一张报销单重复使用 → 409 txn_already_allocated；
 *  - 两张报销单用不同 txn、不关联 txn（txn_id 为空）仍可正常多次结算；
 *  - 本次分配金额（分）超过流水金额（元→分四舍五入）→ 409 txn_allocation_exceeds_amount；等额边界允许；
 *  - 售后退款先占用退款流水 → 报销结算 409 txn_already_allocated，且 settlement / 报销单字段 / 流水备注均无变化；
 *  - 原 404 txn_not_found、400 txn_not_income、400 amount_exceeds_remaining、409 reimbursement_settled 等旧错误保留且优先级不变；
 *  - 历史占用归属不一致 → 409 txn_allocation_owner_mismatch；
 *  - 并发同 txn 结算仅成功一个；同一报销单并发结算不超额；
 *  - INSERT 之后注入 SQLite 失败 → 整个写事务回滚（无 settlement / 报销单 / 备注半写入），移除故障后可重试成功；
 *  - 旧库已有重复 txn_id 时 ensureTxnAllocationIndexes 跳过建唯一索引且不改历史数据；新库补建部分唯一索引；
 *  - 共享校验本身：source 关联不算占用、缺 link 的历史退款行仍算占用（独立内存库单测）。
 * 原则：mkdtempSync 独立临时目录 + 空 SQLite，所有环境变量在动态 import 前写入，绝不触碰真实库。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-ledger-alloc-'));
const ADMIN_KEY = 'lof_la_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'ledger-alloc.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const {
  ensureTxnAllocationIndexes,
  findTxnAllocationConflict,
  inspectTxnAllocations,
  listTxnAllocations,
  ledgerAmountToCents,
} = await import('../src/lib/ledger-allocations.js');

type Member = { id: string; name: string; role: string; key: string };
type Res = { status: number; body: any };
type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

let app: Json;
let db: Json;
let admin: Member;
let bob: Member;
let txnSeq = 0;
let memberSeq = 0;

async function call(method: 'GET' | 'POST' | 'PATCH' | 'DELETE', url: string, who: Member | null, payload?: unknown): Promise<Res> {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as any } : {}) });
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

const createReimb = (who: Member, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', '/api/reimbursements', who, payload);
const getReimb = (who: Member | null, id: string): Promise<Res> => call('GET', `/api/reimbursements/${id}`, who);
const settle = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/reimbursements/${id}/settle`, who, payload);
const createCase = (who: Member, payload: Record<string, unknown>): Promise<Res> => call('POST', '/api/after-sales', who, payload);
const refund = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/after-sales/${id}/refunds`, who, payload);

/** 直接种一笔真实账本流水（账本由其他模块维护；本测试只关联/校验，不改流水金额或归属）。 */
function seedTxn(
  ownerId: string,
  amountYuan: number,
  opts: { type?: 'expense' | 'income'; kind?: string; note?: string; confirmStatus?: 'pending' | 'confirmed' } = {},
): string {
  const id = `la-txn-${++txnSeq}`;
  const ts = nowIso();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, kind, note, occurred_at, created_at, updated_at, confirm_status)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    amountYuan,
    opts.type ?? 'expense',
    opts.kind ?? 'payment',
    opts.note ?? null,
    ts,
    ts,
    ts,
    opts.confirmStatus ?? 'confirmed',
  );
  return id;
}

const countOf = (sql: string, ...params: unknown[]): number => (db.prepare(sql).get(...params) as { n: number }).n;
const txnNoteOf = (id: string): string | null => (db.prepare(`SELECT note FROM transactions WHERE id = ?`).get(id) as { note: string | null }).note;
const reimbRowOf = (id: string): Json => db.prepare(`SELECT * FROM reimbursements WHERE id = ?`).get(id);
const settlementsOf = (id: string): Json[] => db.prepare(`SELECT * FROM reimbursement_settlements WHERE reimbursement_id = ? ORDER BY settled_at, id`).all(id);
const occurrences = (haystack: string, needle: string): number => haystack.split(needle).length - 1;

async function newMember(name: string): Promise<Member> {
  const r = await call('POST', '/api/members', admin, { name });
  assert.equal(r.status, 201, `创建成员失败: ${JSON.stringify(r.body)}`);
  const row = findMemberByKey(r.body.api_key);
  assert.ok(row, '应能按 api_key 找到新成员');
  return { id: row!.id, name: row!.name, role: row!.role, key: r.body.api_key };
}

test.before(async () => {
  mkdirSync(join(TEST_ROOT, 'backups'), { recursive: true });
  bootstrapAdmin();
  app = await buildApp();
  db = getDb();

  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');
  admin = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };
  bob = await newMember('分配互斥测试成员B');
});

test.after(async () => {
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
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

test('合法报销到账成功并回写备注；同一 txn 被另一张报销单再用 → 409 txn_already_allocated 且无半写入', async () => {
  const txnA = seedTxn(admin.id, 150.0, { type: 'income', kind: 'payment', note: '公司打款-差旅' });

  let r = await createReimb(admin, { title: '差旅报销A', expected_amount_cents: 20000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const idA: string = r.body.id;
  r = await createReimb(admin, { title: '差旅报销B', expected_amount_cents: 20000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const idB: string = r.body.id;

  r = await settle(admin, idA, { amount_cents: 15000, txn_id: txnA, settled_at: '2026-12-20T10:00:00.000Z' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settlement.txn_id, txnA);
  assert.equal(r.body.settlement.amount_cents, 15000);
  assert.equal(r.body.settled_amount_cents, 15000);
  assert.equal(r.body.status, 'partial');
  assert.equal(r.body.settlements.length, 1);
  assert.ok(txnNoteOf(txnA)!.includes('【报销到账:差旅报销A】'), '到账流水应写入报销备注标记');
  const noteAfterFirst = txnNoteOf(txnA);
  const bBefore = reimbRowOf(idB);

  r = await settle(admin, idB, { amount_cents: 5000, txn_id: txnA });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(r.body.txn_id, txnA);
  assert.equal(r.body.txn_owner_id, admin.id);
  assert.equal(r.body.txn_amount_cents, 15000);
  assert.equal(r.body.requested_cents, 5000);
  assert.equal(r.body.allocated_cents, 15000);
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].module, 'reimbursement');
  assert.equal(r.body.allocations[0].reimbursement_id, idA);
  assert.equal(r.body.allocations[0].record_id, settlementsOf(idA)[0].id);
  assert.equal(r.body.allocations[0].amount_cents, 15000);

  // 被拒后：B 无 settlement、报销单字段/流水备注均不变
  assert.equal(settlementsOf(idB).length, 0);
  assert.deepEqual(reimbRowOf(idB), bBefore, '被拒的结算不得改动 B 的任何字段');
  assert.equal(settlementsOf(idA).length, 1, 'A 的合法 settlement 不受影响');
  assert.equal(txnNoteOf(txnA), noteAfterFirst, '被拒时不得给流水追加 B 的备注');
  assert.ok(!txnNoteOf(txnA)!.includes('差旅报销B'));

  // 共享唯一索引已惰性补建
  const idx = db
    .prepare(`SELECT name, sql FROM sqlite_master WHERE type = 'index' AND name = 'ux_reimbursement_settlements_txn'`)
    .get();
  assert.ok(idx, '应在首次结算后存在报销结算 txn 唯一索引');
  assert.ok(String(idx.sql).includes('UNIQUE INDEX'), '索引应为 UNIQUE');
  assert.ok(String(idx.sql).includes('WHERE txn_id IS NOT NULL'), '索引应忽略 txn_id IS NULL 的不关联结算');
});

test('同一报销单重复提交同一 txn 被拒；不同 txn 合法；不关联 txn 可多次结算', async () => {
  const txn1 = seedTxn(admin.id, 100.0, { type: 'income', kind: 'payment', note: '回款1' });
  const txn2 = seedTxn(admin.id, 60.0, { type: 'income', kind: 'payment', note: '回款2' });
  const txn3 = seedTxn(admin.id, 100.0, { type: 'income', kind: 'payment', note: '回款3' });

  let r = await createReimb(admin, { title: '重复同一流水测试单', expected_amount_cents: 20000 });
  const id1: string = r.body.id;
  r = await createReimb(admin, { title: '另一张报销单', expected_amount_cents: 10000 });
  const id2: string = r.body.id;

  // 首笔：部分结算成功
  r = await settle(admin, id1, { amount_cents: 10000, txn_id: txn1 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const rowAfterFirst = reimbRowOf(id1);
  const settlementCountAfterFirst = settlementsOf(id1).length;

  // 同一报销单再次提交同一 txn → 拒绝（无幂等键；不重复累加 settled、不改状态、不重复写备注）
  r = await settle(admin, id1, { amount_cents: 10000, txn_id: txn1 });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].reimbursement_id, id1);
  assert.equal(r.body.allocations[0].record_id, settlementsOf(id1)[0].id);
  assert.equal(settlementsOf(id1).length, settlementCountAfterFirst);
  assert.deepEqual(reimbRowOf(id1), rowAfterFirst, '重复提交不得第二次累加 settled_amount_cents / change_seq');
  assert.equal(occurrences(txnNoteOf(txn1)!, '【报销到账:重复同一流水测试单】'), 1, '备注标记只写一次');

  // 另一张报销单用不同 txn：成功
  r = await settle(admin, id2, { amount_cents: 6000, txn_id: txn2 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settled_amount_cents, 6000);
  assert.equal(r.body.status, 'partial');

  // 同一张报销单用另一个不同 txn 继续结算：成功并结清
  r = await settle(admin, id1, { amount_cents: 10000, txn_id: txn3 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settled_amount_cents, 20000);
  assert.equal(r.body.status, 'settled');
  assert.equal(r.body.settlements.length, 2);

  // 不关联 txn（txn_id 缺省/空串 → NULL）：不受互斥/唯一索引限制，可多次结算
  r = await createReimb(admin, { title: '不关联流水多次结算', expected_amount_cents: 5000 });
  const id3: string = r.body.id;
  r = await settle(admin, id3, { amount_cents: 2000 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  r = await settle(admin, id3, { amount_cents: 3000, txn_id: '' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.status, 'settled');
  assert.equal(r.body.settlements.length, 2);
  assert.ok(r.body.settlements.every((s: Json) => s.txn_id === null));
});

test('本次分配金额超过流水金额被拒（元→分四舍五入），等额边界允许', async () => {
  const small = seedTxn(admin.id, 99.99, { type: 'income', kind: 'payment', note: '99.99元回款' });
  assert.equal(ledgerAmountToCents(99.99), 9999, '99.99 元应四舍五入为 9999 分');

  let r = await createReimb(admin, { title: '超额分配测试单', expected_amount_cents: 20000 });
  const id: string = r.body.id;
  const before = reimbRowOf(id);

  r = await settle(admin, id, { amount_cents: 10000, txn_id: small });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_allocation_exceeds_amount');
  assert.equal(r.body.txn_id, small);
  assert.equal(r.body.txn_amount_cents, 9999);
  assert.equal(r.body.requested_cents, 10000);
  assert.equal(r.body.allocated_cents, 0);
  assert.deepEqual(r.body.allocations, []);
  assert.equal(settlementsOf(id).length, 0);
  assert.deepEqual(reimbRowOf(id), before, '超额被拒不得改动报销单');
  assert.equal(txnNoteOf(small), '99.99元回款', '被拒不得回写备注');

  // 等额边界允许
  r = await settle(admin, id, { amount_cents: 9999, txn_id: small });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settlement.amount_cents, 9999);
  assert.equal(r.body.settlements.length, 1);
});

test('旧错误保留且优先级不变：404 txn_not_found / 400 txn_not_income / 400 amount_exceeds_remaining / 409 reimbursement_settled', async () => {
  // 已被 A 占用的 txn（差旅报销A 的首笔），用来验证权限/状态/剩余应收校验仍先于跨模块分配校验
  const occupied: string = db
    .prepare(`SELECT txn_id FROM reimbursement_settlements WHERE txn_id IS NOT NULL ORDER BY settled_at, id LIMIT 1`)
    .get().txn_id;
  assert.ok(occupied, '前置测试应已存在被占用的 txn');

  let r = await createReimb(bob, { title: 'B的报销单-权限测试', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const bobReimb: string = r.body.id;
  const bobBefore = reimbRowOf(bobReimb);

  // 他人不能拿 admin 的流水（即便流水已被占用）：仍先报 404 txn_not_found，不泄露占用信息
  const bobTxn = seedTxn(bob.id, 100.0, { type: 'income', kind: 'payment', note: 'B的收入' });
  r = await settle(bob, bobReimb, { amount_cents: 5000, txn_id: occupied });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_not_found');

  // 支出流水关联报销到账 → 400 txn_not_income
  const expenseTxn = seedTxn(bob.id, 100.0, { note: '消费订单' });
  r = await settle(bob, bobReimb, { amount_cents: 5000, txn_id: expenseTxn });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_not_income');

  // 不存在 / 已删除的流水 → 404 txn_not_found
  r = await settle(bob, bobReimb, { amount_cents: 5000, txn_id: 'no-such-txn' });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_not_found');

  const deletedTxn = seedTxn(bob.id, 100.0, { type: 'income', kind: 'payment', note: '已删收入' });
  db.prepare(`UPDATE transactions SET deleted_at = ? WHERE id = ?`).run(nowIso(), deletedTxn);
  r = await settle(bob, bobReimb, { amount_cents: 5000, txn_id: deletedTxn });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_not_found');

  // 剩余应收校验仍在分配校验之前：金额超过剩余（bob 的剩余 10000）→ 旧 400 amount_exceeds_remaining
  r = await settle(bob, bobReimb, { amount_cents: 20000, txn_id: bobTxn });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'amount_exceeds_remaining');

  assert.deepEqual(reimbRowOf(bobReimb), bobBefore, '以上被拒请求不得改动报销单');
  assert.equal(settlementsOf(bobReimb).length, 0);
  assert.equal(txnNoteOf(bobTxn), 'B的收入', '被拒不得给 B 的流水写备注');

  // 已结清优先于分配校验：先用同 txn 正常结清 bob 的单，再用同一 txn 提交 → 409 reimbursement_settled
  r = await settle(bob, bobReimb, { amount_cents: 10000, txn_id: bobTxn });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.status, 'settled');
  r = await settle(bob, bobReimb, { amount_cents: 100, txn_id: bobTxn });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'reimbursement_settled');
  assert.equal(settlementsOf(bobReimb).length, 1);

  // 已结清的单换成他人的流水（admin 的 occupied）→ 仍先报 404 txn_not_found
  r = await settle(bob, bobReimb, { amount_cents: 100, txn_id: occupied });
  assert.equal(r.status, 404, JSON.stringify(r.body), '先校验流水归属 → txn_not_found');
  // 已结清优先于分配校验：admin 自己已结清的单再用自己已被占用的 txn（occupied）→ 仍先报 reimbursement_settled
  r = await createReimb(admin, { title: '已结清优先级-admin', expected_amount_cents: 1000 });
  const cleanId: string = r.body.id;
  r = await settle(admin, cleanId, { amount_cents: 1000 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  r = await settle(admin, cleanId, { amount_cents: 100, txn_id: occupied });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'reimbursement_settled');
});

test('售后退款先占用退款流水 → 报销结算 409 txn_already_allocated，且无 settlement / 字段变化', async () => {
  const src = seedTxn(admin.id, 300.0, { note: '售后互斥订单' });
  let r = await createCase(admin, { source_txn_id: src, items: [{ name: '售后互斥耳机', resolution: 'return', refundable_cents: 5000 }] });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;

  const refundTxn = seedTxn(admin.id, 50.0, { type: 'income', kind: 'refund', note: '商家退款-已到账' });
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 5000,
    expected_version: 1,
    idempotency_key: 'la-refund-first',
    txn_id: refundTxn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const refundRecordId: string = r.body.refund.id;
  assert.equal(r.body.refund.txn_id, refundTxn);

  r = await createReimb(admin, { title: '售后已占流水-报销', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const reimbId: string = r.body.id;
  const before = reimbRowOf(reimbId);
  const noteBefore = txnNoteOf(refundTxn);

  r = await settle(admin, reimbId, { amount_cents: 5000, txn_id: refundTxn });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(r.body.txn_id, refundTxn);
  assert.equal(r.body.txn_owner_id, admin.id);
  assert.equal(r.body.txn_amount_cents, 5000);
  assert.equal(r.body.requested_cents, 5000);
  assert.equal(r.body.allocated_cents, 5000);
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].module, 'after_sales_refund');
  assert.equal(r.body.allocations[0].case_id, caseId);
  assert.equal(r.body.allocations[0].refund_id, refundRecordId);
  assert.equal(r.body.allocations[0].record_id, refundRecordId);
  assert.equal(r.body.allocations[0].parent_id, caseId);
  assert.equal(r.body.allocations[0].amount_cents, 5000);

  // 被拒后：报销单无 settlement、字段不变、交易备注不变
  assert.equal(settlementsOf(reimbId).length, 0);
  assert.deepEqual(reimbRowOf(reimbId), before, '被拒的报销结算不得改动报销单任何字段');
  assert.equal(txnNoteOf(refundTxn), noteBefore, '被拒时不得回写报销备注');
  assert.ok(!txnNoteOf(refundTxn)!.includes('【报销到账'));

  // 同一退款流水换金额/换结算日期仍被拒，且不产生 settlement
  r = await settle(admin, reimbId, { amount_cents: 1000, txn_id: refundTxn, settled_at: '2026-12-21T00:00:00.000Z' });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(settlementsOf(reimbId).length, 0);
  assert.deepEqual(reimbRowOf(reimbId), before);
});

test('占用归属与流水不一致（历史脏数据）→ 409 txn_allocation_owner_mismatch，不改写', async () => {
  // B 的报销单先（脏数据）引用了 admin 的流水；通过直接插入 settlement 模拟历史跨归属占用
  const txnD = seedTxn(admin.id, 50.0, { type: 'income', kind: 'payment', note: 'admin 的回款-被脏数据占用' });
  let r = await createReimb(bob, { title: 'B的脏占用报销单', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const bobReimb: string = r.body.id;
  const ts = nowIso();
  db.prepare(
    `INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at) VALUES (?, ?, ?, ?, ?)`,
  ).run(`dirty-settlement-${Date.now()}`, bobReimb, txnD, 5000, ts);

  // 共享校验本身能看到归属不一致
  const conflict = findTxnAllocationConflict(db, { txnId: txnD, ownerId: admin.id, requestedCents: 5000 });
  assert.ok(conflict, '应识别历史脏占用');
  assert.equal(conflict!.code, 'txn_allocation_owner_mismatch');
  assert.equal(conflict!.extra.allocations.length, 1);
  assert.equal(conflict!.extra.allocations[0].owner_id, bob.id);
  assert.equal(conflict!.extra.txn_owner_id, admin.id);

  // admin 新报销单想用这笔流水 → 409 txn_allocation_owner_mismatch；无 settlement / 无备注变化
  r = await createReimb(admin, { title: 'admin-被脏占用流水', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const adminReimb: string = r.body.id;
  const before = reimbRowOf(adminReimb);
  const noteBefore = txnNoteOf(txnD);

  r = await settle(admin, adminReimb, { amount_cents: 5000, txn_id: txnD });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_allocation_owner_mismatch');
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].owner_id, bob.id);
  assert.equal(settlementsOf(adminReimb).length, 0);
  assert.deepEqual(reimbRowOf(adminReimb), before);
  assert.equal(txnNoteOf(txnD), noteBefore);
});

test('并发：同一 txn 同时结算两张报销单仅一个成功；同一报销单并发不同 txn 不超额', async () => {
  const shared = seedTxn(admin.id, 80.0, { type: 'income', kind: 'payment', note: '并发共享回款' });
  let r = await createReimb(admin, { title: '并发报销单1', expected_amount_cents: 10000 });
  const id1: string = r.body.id;
  r = await createReimb(admin, { title: '并发报销单2', expected_amount_cents: 10000 });
  const id2: string = r.body.id;

  const [a, b] = await Promise.all([
    settle(admin, id1, { amount_cents: 8000, txn_id: shared }),
    settle(admin, id2, { amount_cents: 8000, txn_id: shared }),
  ]);
  const statuses = [a.status, b.status].sort((x, y) => x - y);
  assert.deepEqual(statuses, [200, 409], `应恰好一个成功：a=${JSON.stringify(a.body)} b=${JSON.stringify(b.body)}`);
  const loser = a.status === 409 ? a : b;
  assert.equal(loser.body.error, 'txn_already_allocated');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE txn_id = ?`, shared), 1);
  assert.equal(settlementsOf(id1).length + settlementsOf(id2).length, 1);
  assert.equal(Number(reimbRowOf(id1).settled_amount_cents) + Number(reimbRowOf(id2).settled_amount_cents), 8000);
  assert.equal(occurrences(txnNoteOf(shared)!, '【报销到账:'), 1, '备注标记只能写一次');

  // 同一报销单并发两笔不同 txn，每笔 6000，但应收只有 10000 → 只能成功一笔，不超额
  const txX = seedTxn(admin.id, 60.0, { type: 'income', kind: 'payment', note: '并发回款X' });
  const txY = seedTxn(admin.id, 60.0, { type: 'income', kind: 'payment', note: '并发回款Y' });
  r = await createReimb(admin, { title: '并发同单报销', expected_amount_cents: 10000 });
  const id3: string = r.body.id;
  const [c, d] = await Promise.all([
    settle(admin, id3, { amount_cents: 6000, txn_id: txX }),
    settle(admin, id3, { amount_cents: 6000, txn_id: txY }),
  ]);
  const okCount = [c, d].filter((x) => x.status === 200).length;
  assert.equal(okCount, 1, `同单并发结算应只成功一笔：c=${JSON.stringify(c.body)} d=${JSON.stringify(d.body)}`);
  const rejected = c.status === 200 ? d : c;
  assert.ok(rejected.status === 400 || rejected.status === 409, `另一笔应被拒：${JSON.stringify(rejected.body)}`);
  assert.equal(settlementsOf(id3).length, 1);
  assert.equal(Number(reimbRowOf(id3).settled_amount_cents), 6000);
  assert.equal(reimbRowOf(id3).status, 'partial');
  const tagged = (txnNoteOf(txX)!.includes('【报销到账:并发同单报销】') ? 1 : 0) + (txnNoteOf(txY)!.includes('【报销到账:并发同单报销】') ? 1 : 0);
  assert.equal(tagged, 1, '只有成功的那笔回款会被写报销备注');
  // 失败那笔的 txn 仍未被占用，可用于其他报销单
  const leftover = txnNoteOf(txX)!.includes('【报销到账:并发同单报销】') ? txY : txX;
  r = await createReimb(admin, { title: '并发后复用未占用回款', expected_amount_cents: 6000 });
  const id4: string = r.body.id;
  r = await settle(admin, id4, { amount_cents: 6000, txn_id: leftover });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.status, 'settled');
});

test('事务中途失败整体回滚（无 settlement / 报销单 / 备注半写入），故障移除后可重试成功', async () => {
  const txnF = seedTxn(admin.id, 70.0, { type: 'income', kind: 'payment', note: '原始备注-不应被半写入' });
  let r = await createReimb(admin, { title: '事务回滚测试单', expected_amount_cents: 10000 });
  const id: string = r.body.id;
  const before = reimbRowOf(id);
  const noteBefore = txnNoteOf(txnF);

  // 在最后一步「回写交易备注」注入 SQLite 失败：此时 INSERT settlement、UPDATE reimbursements 已执行，必须一起回滚
  db.exec(
    `CREATE TRIGGER la_inject_txn_note_failure BEFORE UPDATE OF note ON transactions
       WHEN OLD.id = '${txnF}'
     BEGIN SELECT RAISE(ABORT, 'injected-txn-note-failure'); END`,
  );
  try {
    r = await settle(admin, id, { amount_cents: 7000, txn_id: txnF });
    assert.equal(r.status, 500, JSON.stringify(r.body));
    assert.equal(r.body.error, 'internal');
  } finally {
    db.exec(`DROP TRIGGER IF EXISTS la_inject_txn_note_failure`);
  }

  assert.equal(settlementsOf(id).length, 0, '先插入的 settlement 必须随事务回滚');
  assert.deepEqual(reimbRowOf(id), before, '报销单字段/状态/change_seq 必须回滚');
  assert.equal(txnNoteOf(txnF), noteBefore, '流水备注必须回滚');
  // 回滚后该 txn 未被占用
  assert.deepEqual(listTxnAllocations(db, txnF), []);

  // 故障移除后同一请求可重试成功
  r = await settle(admin, id, { amount_cents: 7000, txn_id: txnF });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settled_amount_cents, 7000);
  assert.equal(r.body.status, 'partial');
  assert.equal(settlementsOf(id).length, 1);
  assert.ok(txnNoteOf(txnF)!.includes('【报销到账:事务回滚测试单】'));
});

test('旧库已有重复 txn_id：ensure 跳过唯一索引且不改历史数据，应用层校验仍拦截新写入', () => {
  const mem = new Database(':memory:');
  try {
    mem.exec(`
      CREATE TABLE transactions (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, amount REAL NOT NULL, type TEXT NOT NULL, kind TEXT, deleted_at TEXT);
      CREATE TABLE reimbursements (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL);
      CREATE TABLE reimbursement_settlements (id TEXT PRIMARY KEY, reimbursement_id TEXT NOT NULL, txn_id TEXT, amount_cents INTEGER NOT NULL, settled_at TEXT NOT NULL);
      INSERT INTO transactions (id, owner_id, amount, type, kind, deleted_at) VALUES ('txn-dup', 'u1', 100.0, 'income', 'payment', NULL);
      INSERT INTO reimbursements (id, owner_id) VALUES ('r1', 'u1'), ('r2', 'u1');
      INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at)
        VALUES ('s1', 'r1', 'txn-dup', 3000, '2026-01-01T00:00:00.000Z'),
               ('s2', 'r2', 'txn-dup', 3000, '2026-01-02T00:00:00.000Z');
    `);
    const before = mem.prepare(`SELECT * FROM reimbursement_settlements ORDER BY id`).all();

    const res = ensureTxnAllocationIndexes(mem);
    assert.equal(res.reimbursement_txn_unique, false, '历史有重复 txn_id 时不得强行建唯一索引');
    const idx = mem.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'index' AND name = 'ux_reimbursement_settlements_txn'`).get();
    assert.equal(idx, undefined, '不应创建同名索引');
    assert.deepEqual(mem.prepare(`SELECT * FROM reimbursement_settlements ORDER BY id`).all(), before, '不得清理/改写历史数据');
    assert.equal((mem.prepare(`SELECT COUNT(*) AS n FROM reimbursement_settlements`).get() as { n: number }).n, 2);

    const snap = inspectTxnAllocations(mem, 'txn-dup');
    assert.equal(snap.txn_amount_cents, 10000);
    assert.equal(snap.allocations.length, 2);
    assert.equal(snap.allocated_cents, 6000);
    const conflict = findTxnAllocationConflict(mem, { txnId: 'txn-dup', ownerId: 'u1', requestedCents: 1000 });
    assert.ok(conflict);
    assert.equal(conflict!.code, 'txn_already_allocated');
    assert.equal(conflict!.extra.allocations.length, 2);

    // 新库（无重复）→ 创建部分唯一索引；之后直接 INSERT 重复 txn 被 SQLite 约束拒绝
    const fresh = new Database(':memory:');
    try {
      fresh.exec(`
        CREATE TABLE transactions (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, amount REAL NOT NULL, type TEXT NOT NULL, kind TEXT, deleted_at TEXT);
        CREATE TABLE reimbursements (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL);
        CREATE TABLE reimbursement_settlements (id TEXT PRIMARY KEY, reimbursement_id TEXT NOT NULL, txn_id TEXT, amount_cents INTEGER NOT NULL, settled_at TEXT NOT NULL);
        INSERT INTO transactions (id, owner_id, amount, type, kind, deleted_at) VALUES ('txn-f', 'u1', 100.0, 'income', 'payment', NULL);
        INSERT INTO reimbursements (id, owner_id) VALUES ('r1', 'u1'), ('r2', 'u1');
        INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at)
          VALUES ('s1', 'r1', 'txn-f', 3000, '2026-01-01T00:00:00.000Z');
      `);
      const resFresh = ensureTxnAllocationIndexes(fresh);
      assert.equal(resFresh.reimbursement_txn_unique, true);
      const idx2 = fresh.prepare(`SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'ux_reimbursement_settlements_txn'`).get();
      assert.ok(idx2 && String(idx2.sql).includes('WHERE txn_id IS NOT NULL'));
      assert.throws(
        () =>
          fresh
            .prepare(`INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at) VALUES ('s2', 'r2', 'txn-f', 1000, '2026-01-02T00:00:00.000Z')`)
            .run(),
        /UNIQUE constraint failed/,
        '部分唯一索引应阻止同一 txn_id 的第二次直接插入',
      );
      // NULL 不受部分唯一索引限制：不关联流水的结算可多条
      fresh
        .prepare(`INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at) VALUES ('s3', 'r1', NULL, 1000, '2026-01-03T00:00:00.000Z')`)
        .run();
      fresh
        .prepare(`INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at) VALUES ('s4', 'r2', NULL, 1000, '2026-01-04T00:00:00.000Z')`)
        .run();
      assert.equal((fresh.prepare(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE txn_id IS NULL`).get() as { n: number }).n, 2);
      // 再次调用幂等（已存在索引）
      assert.equal(ensureTxnAllocationIndexes(fresh).reimbursement_txn_unique, true);
    } finally {
      fresh.close();
    }
  } finally {
    mem.close();
  }
});

test('共享校验：after-sales source 关联不算占用；缺 link 的历史退款行仍算占用；跨模块只读汇总', () => {
  const mem = new Database(':memory:');
  try {
    mem.exec(`
      CREATE TABLE transactions (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, amount REAL NOT NULL, type TEXT NOT NULL, kind TEXT, deleted_at TEXT);
      CREATE TABLE reimbursements (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL);
      CREATE TABLE reimbursement_settlements (id TEXT PRIMARY KEY, reimbursement_id TEXT NOT NULL, txn_id TEXT, amount_cents INTEGER NOT NULL, settled_at TEXT NOT NULL);
      CREATE TABLE after_sales_refunds (id TEXT PRIMARY KEY, case_id TEXT NOT NULL, item_id TEXT NOT NULL, owner_id TEXT NOT NULL, amount_cents INTEGER NOT NULL, txn_id TEXT, created_at TEXT NOT NULL);
      CREATE TABLE after_sales_ledger_links (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, case_id TEXT NOT NULL, item_id TEXT, refund_id TEXT, relation_type TEXT NOT NULL, txn_id TEXT, receipt_id TEXT, amount_cents INTEGER, created_at TEXT NOT NULL);
      INSERT INTO transactions (id, owner_id, amount, type, kind, deleted_at) VALUES
        ('txn-src', 'u1', 100.0, 'income', 'payment', NULL),
        ('txn-legacy', 'u1', 40.0, 'income', 'refund', NULL);
      INSERT INTO after_sales_ledger_links (id, owner_id, case_id, item_id, refund_id, relation_type, txn_id, amount_cents, created_at)
        VALUES ('link-src', 'u1', 'c1', 'i1', NULL, 'source', 'txn-src', 10000, '2026-01-01T00:00:00.000Z');
      INSERT INTO after_sales_refunds (id, case_id, item_id, owner_id, amount_cents, txn_id, created_at)
        VALUES ('refund-legacy', 'c1', 'i1', 'u1', 4000, 'txn-legacy', '2026-01-02T00:00:00.000Z');
    `);

    // source 只表示「原消费流水」关联，不占退款/回款额度
    assert.deepEqual(listTxnAllocations(mem, 'txn-src'), []);
    assert.equal(findTxnAllocationConflict(mem, { txnId: 'txn-src', ownerId: 'u1', requestedCents: 5000 }), null);

    // 缺 link 的历史退款行（after_sales_refunds.txn_id 有值）仍算已占用
    const legacyAllocs = listTxnAllocations(mem, 'txn-legacy');
    assert.equal(legacyAllocs.length, 1);
    assert.equal(legacyAllocs[0].module, 'after_sales_refund');
    assert.equal(legacyAllocs[0].record_id, 'refund-legacy');
    assert.equal(legacyAllocs[0].parent_id, 'c1');
    assert.equal(legacyAllocs[0].amount_cents, 4000);
    const legacyConflict = findTxnAllocationConflict(mem, { txnId: 'txn-legacy', ownerId: 'u1', requestedCents: 1000 });
    assert.ok(legacyConflict);
    assert.equal(legacyConflict!.code, 'txn_already_allocated');

    // 报销占用 + 售后 link 占用汇总：不同模块各一笔互斥，同类不得复用
    mem.exec(`
      INSERT INTO reimbursements (id, owner_id) VALUES ('r1', 'u1');
      INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at)
        VALUES ('s1', 'r1', 'txn-reimb', 6000, '2026-01-03T00:00:00.000Z');
      INSERT INTO transactions (id, owner_id, amount, type, kind, deleted_at) VALUES ('txn-reimb', 'u1', 60.0, 'income', 'payment', NULL);
      INSERT INTO transactions (id, owner_id, amount, type, kind, deleted_at) VALUES ('txn-linked', 'u1', 30.0, 'income', 'refund', NULL);
      INSERT INTO after_sales_refunds (id, case_id, item_id, owner_id, amount_cents, txn_id, created_at)
        VALUES ('refund-linked', 'c2', 'i2', 'u1', 3000, 'txn-linked', '2026-01-04T00:00:00.000Z');
      INSERT INTO after_sales_ledger_links (id, owner_id, case_id, item_id, refund_id, relation_type, txn_id, amount_cents, created_at)
        VALUES ('link-refund', 'u1', 'c2', 'i2', 'refund-linked', 'refund', 'txn-linked', 3000, '2026-01-04T00:00:00.000Z');
    `);
    assert.equal(listTxnAllocations(mem, 'txn-reimb')[0].module, 'reimbursement');
    const linkedAllocs = listTxnAllocations(mem, 'txn-linked');
    assert.equal(linkedAllocs.length, 1, '已有 link 的退款不得再按无 link 兜底重复计入');
    assert.equal(linkedAllocs[0].module, 'after_sales_refund');
    assert.equal(linkedAllocs[0].record_id, 'refund-linked');
    assert.equal(linkedAllocs[0].refund_id, 'refund-linked');

    // 归属不一致：请求 owner 与流水 owner 不同 / 占用 owner 与流水 owner 不同
    const wrongOwner = findTxnAllocationConflict(mem, { txnId: 'txn-src', ownerId: 'u2', requestedCents: 1000 });
    assert.equal(wrongOwner!.code, 'txn_allocation_owner_mismatch');
    mem.exec(`UPDATE after_sales_refunds SET owner_id = 'u2' WHERE id = 'refund-legacy'`);
    const dirtyOwner = findTxnAllocationConflict(mem, { txnId: 'txn-legacy', ownerId: 'u1', requestedCents: 1000 });
    assert.equal(dirtyOwner!.code, 'txn_allocation_owner_mismatch');
  } finally {
    mem.close();
  }
});
