/**
 * B1：购物小票（purchase-flow）接入 lib/receipt-association.ts 纯规则后的「可信指向必须相符」行为。
 * 这些用例覆盖与旧实现不同的新约束：绑定 pending 支付事件带的渠道交易号指向的原账若已被占用 / 与凭证不符，
 * 必须返回差异与冲突，不得忽略该指向另建或另链；原账、支付事件、小票表均保持原样。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import { HttpError } from '../src/lib/sync.js';
import { ensureInboxTables } from '../src/lib/ai-inbox.js';
import { ensurePurchaseFlowSchema, previewPurchaseReceipt, commitPurchaseReceipt, type PurchaseMember } from '../src/lib/purchase-flow.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCHEMA_SQL = readFileSync(resolve(HERE, '../src/db/schema.sql'), 'utf8');
const M1: PurchaseMember = { id: 'm1', name: '小美', role: 'admin' };

function freshDb(): Database.Database {
  const db = new Database(':memory:');
  db.exec(SCHEMA_SQL);
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
  ).run('m1', '小美', 'hash-m1', 'admin', ts, ts, ts);
  ensurePurchaseFlowSchema(db);
  ensureInboxTables(db);
  return db;
}

function expectHttp(fn: () => unknown, status: number, code?: string): HttpError {
  let thrown: unknown;
  try {
    fn();
  } catch (err) {
    thrown = err;
  }
  assert.ok(thrown instanceof HttpError, `expected HttpError(${status} ${code ?? ''}), got: ${String(thrown)}`);
  const he = thrown as HttpError;
  assert.equal(he.statusCode, status, `status mismatch for ${code ?? ''}: ${he.message}`);
  if (code) assert.equal(he.code, code, `code mismatch: ${he.message}`);
  return he;
}

function one<T = Record<string, unknown>>(db: Database.Database, sql: string, ...params: unknown[]): T {
  return db.prepare(sql).get(...params) as T;
}

function count(db: Database.Database, table: string, where = '1=1', ...params: unknown[]): number {
  return Number(one<{ c: number }>(db, `SELECT COUNT(*) AS c FROM ${table} WHERE ${where}`, ...params).c);
}

function receipt3860(receiptId: string, extra: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    receipt_id: receiptId,
    merchant: '盒马',
    occurred_at: '2026-12-26T10:00:00+08:00',
    subtotal_cents: 3860,
    discount_cents: 0,
    surcharge_cents: 0,
    paid_cents: 3860,
    items: [
      { name: '牛奶', qty: '2盒', unit_price_cents: 1200, line_total_cents: 2400, is_food: true, save_pantry: false },
      { name: '面包', qty: '2袋', unit_price_cents: 730, line_total_cents: 1460, is_food: false, save_pantry: false },
    ],
    ...extra,
  };
}

function seedTxnWithSerial(db: Database.Database, id: string, amountYuan: number, occurredAt: string, note: string, serial: string): void {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, kind, occurred_at, channel_txn_no, created_at, updated_at)
     VALUES (?, 'm1', ?, 'expense', '其他', 'manual', 'confirmed', ?, 'payment', ?, ?, ?, ?)`,
  ).run(id, amountYuan, note, occurredAt, serial, ts, ts);
}

function seedPendingEvent(db: Database.Database, id: string, amountCents: number, occurredAt: string, serial: string): void {
  const ts = new Date().toISOString();
  db.prepare(
    `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, channel, source, merchant, occurred_at, transaction_no, created_at, updated_at)
     VALUES (?, 'm1', 'payment', 'expense', 'pending', ?, 'wechat', 'chat', '盒马', ?, ?, ?, ?)`,
  ).run(id, amountCents, occurredAt, serial, ts, ts);
}

test('purchase-flow shared rule: trusted serial pointing to a txn already claimed by another receipt returns already_linked and never overwrites', () => {
  const db = freshDb();
  seedTxnWithSerial(db, 't-claim', 38.6, '2026-12-26T09:10:00+08:00', '渠道交易号原账', 'WX-CLAIM-0001');
  seedTxnWithSerial(db, 't-free', 38.6, '2026-12-26T09:20:00+08:00', '另一笔同额流水', 'WX-FREE-0002');

  // 第一张小票显式关联 t-claim（它带渠道交易号），该原账从此被 r-occupy 占用
  const first = commitPurchaseReceipt(db, M1, { ...receipt3860('r-occupy'), transaction_choice: { transaction_id: 't-claim' } });
  assert.equal(first.status, 'committed');
  assert.equal(first.txn_id, 't-claim');
  const claimedBefore = one<{ note: string; updated_at: string }>(db, `SELECT note, updated_at FROM transactions WHERE id = 't-claim'`);
  assert.match(claimedBefore.note, /r-occupy/);

  // 第二张小票绑定一个 pending 支付事件：事件的可信渠道交易号正指向已被占用的 t-claim
  seedPendingEvent(db, 'ev-claim', 3860, '2026-12-26T09:11:00+08:00', 'WX-CLAIM-0001');
  const body = { ...receipt3860('r-claim'), matched_payment_event_id: 'ev-claim' };
  const pv = previewPurchaseReceipt(db, M1, body);
  assert.equal(pv.transaction_choice_required, false, 'a trusted pointer conflict is resolved by差异, not by choosing another txn');
  assert.equal(pv.transaction_association.decision, 'conflict', 'preview must surface the trusted-pointer conflict (additive transaction_association field)');
  assert.ok(
    pv.transaction_association.conflicts.some((c) => c.code === 'transaction_occupied' && c.transactionId === 't-claim' && c.claimedBy === 'receipt:r-occupy'),
    'preview conflict names the occupying receipt',
  );

  const err = expectHttp(() => commitPurchaseReceipt(db, M1, body), 409, 'transaction_already_linked');
  const extra = err.extra as { linked_receipt_id?: string; transaction_id?: string };
  assert.equal(extra.linked_receipt_id, 'r-occupy');
  assert.equal(extra.transaction_id, 't-claim');

  // 不新建、不改链、不吸收事件、不碰另一笔未占用同额流水
  assert.equal(count(db, 'purchase_receipts'), 1);
  assert.equal(count(db, 'purchase_receipts', `receipt_id = 'r-claim'`), 0);
  assert.equal(count(db, 'transactions'), 2);
  assert.deepEqual(one(db, `SELECT status, linked_txn_id FROM payment_events WHERE id = 'ev-claim'`), { status: 'pending', linked_txn_id: null });
  assert.deepEqual(one<{ note: string; updated_at: string }>(db, `SELECT note, updated_at FROM transactions WHERE id = 't-claim'`), claimedBefore);
  assert.equal(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-free'`).note, '另一笔同额流水');
  db.close();
});

test('purchase-flow shared rule: a trusted serial pointing to a txn with a different amount returns association_conflict differences and never overwrites', () => {
  const db = freshDb();
  // 渠道交易号确实指向一笔流水，但该流水金额（30.00）与小票 / 事件（38.60）不符
  seedTxnWithSerial(db, 't-mismatch', 30.0, '2026-12-26T09:10:00+08:00', '渠道交易号对不上的原账', 'WX-MISMATCH-0001');
  seedTxnWithSerial(db, 't-lookalike', 38.6, '2026-12-26T09:30:00+08:00', '恰好同额的另一笔', 'WX-LOOKALIKE-0002');
  const before = one<{ note: string; updated_at: string }>(db, `SELECT note, updated_at FROM transactions WHERE id = 't-mismatch'`);

  seedPendingEvent(db, 'ev-mismatch', 3860, '2026-12-26T09:12:00+08:00', 'WX-MISMATCH-0001');
  const body = { ...receipt3860('r-mismatch'), matched_payment_event_id: 'ev-mismatch' };
  const pv = previewPurchaseReceipt(db, M1, body);
  assert.equal(pv.transaction_choice_required, false);
  assert.equal(pv.transaction_association.decision, 'conflict');
  assert.ok(
    pv.transaction_association.conflicts.some((c) => c.code === 'amount_mismatch' && c.transactionId === 't-mismatch'),
    'preview conflict names the amount mismatch on the trusted-pointer txn',
  );
  assert.ok(pv.transaction_association.differences.some((d) => d.field === 'amount' && d.expected === 38.6 && d.actual === 30));

  const err = expectHttp(() => commitPurchaseReceipt(db, M1, body), 409, 'association_conflict');
  const extra = err.extra as {
    differences?: Array<{ field: string; expected?: unknown; actual?: unknown }>;
    conflicts?: Array<{ code: string; transactionId?: string }>;
  };
  assert.ok(
    (extra.conflicts ?? []).some((c) => c.code === 'amount_mismatch' && c.transactionId === 't-mismatch'),
    'must report the amount conflict on the trusted-pointer txn',
  );
  assert.ok(
    (extra.differences ?? []).some((d) => d.field === 'amount' && d.expected === 38.6 && d.actual === 30),
    'must carry the amount difference (expected 38.6 / actual 30)',
  );

  // 不得改为吸收「恰好同额」的 t-lookalike / 另建：原账、事件、小票表保持原样
  assert.equal(count(db, 'purchase_receipts'), 0);
  assert.equal(count(db, 'transactions'), 2);
  assert.deepEqual(one(db, `SELECT status, linked_txn_id FROM payment_events WHERE id = 'ev-mismatch'`), { status: 'pending', linked_txn_id: null });
  assert.deepEqual(one<{ note: string; updated_at: string }>(db, `SELECT note, updated_at FROM transactions WHERE id = 't-mismatch'`), before);
  assert.equal(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-lookalike'`).note, '恰好同额的另一笔');
  db.close();
});
