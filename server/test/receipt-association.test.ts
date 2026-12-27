/**
 * B1 关联规则纯函数测试（server/src/lib/receipt-association.ts）。
 * 不涉及 HTTP / 落库副作用：只验证「有可信指向 → 核对后复用或报差异」「无可靠编号 → 只给候选、必须显式选择」。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import {
  associateVoucher,
  checkAssociationCompatibility,
  claimsFromTxnRecord,
  type AssociationVoucher,
} from '../src/lib/receipt-association.ts';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA = readFileSync(path.join(HERE, '..', 'src', 'db', 'schema.sql'), 'utf8');

const NOW = '2026-12-20T02:00:00.000Z';
const DAY = '2026-12-20T04:30:00.000Z';

function makeDb() {
  const db = new Database(':memory:');
  db.exec(SCHEMA);
  for (const id of ['u1', 'u2']) {
    db.prepare(
      `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
    ).run(id, id, `hash-${id}`, NOW, NOW, NOW);
  }
  return db;
}

type TxnSeed = {
  id: string;
  owner?: string;
  amount?: number;
  type?: 'expense' | 'income';
  kind?: string;
  confirm_status?: 'pending' | 'confirmed';
  occurred_at?: string;
  channel_txn_no?: string | null;
  dedup_hash?: string | null;
  note?: string | null;
  deleted_at?: string | null;
  category?: string | null;
};

function addTxn(db: Database.Database, s: TxnSeed) {
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, kind, source, confirm_status, occurred_at, created_at, updated_at,
       channel_txn_no, dedup_hash, note, deleted_at, category)
     VALUES (?, ?, ?, ?, ?, 'manual', ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    s.id,
    s.owner ?? 'u1',
    s.amount ?? 25.5,
    s.type ?? 'expense',
    s.kind ?? 'payment',
    s.confirm_status ?? 'confirmed',
    s.occurred_at ?? DAY,
    NOW,
    NOW,
    s.channel_txn_no ?? null,
    s.dedup_hash ?? null,
    s.note ?? null,
    s.deleted_at ?? null,
    s.category ?? null,
  );
}

function addEvent(db: Database.Database, s: { id: string; owner?: string; status?: string; linked_txn_id?: string | null; transaction_no?: string | null; deleted_at?: string | null }) {
  db.prepare(
    `INSERT INTO payment_events (id, owner_id, status, linked_txn_id, transaction_no, occurred_at, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(s.id, s.owner ?? 'u1', s.status ?? 'resolved', s.linked_txn_id ?? null, s.transaction_no ?? null, DAY, NOW, NOW, s.deleted_at ?? null);
}

function voucher(over: Partial<AssociationVoucher> = {}): AssociationVoucher {
  return {
    source: 'receipt',
    voucherId: 'r1',
    ownerId: 'u1',
    amountCents: 2550,
    direction: 'expense',
    occurredAt: DAY,
    ...over,
  };
}

test('有可信渠道交易号且本人/方向/币种/金额/状态相符 → 复用原账', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', channel_txn_no: 'WX-001' });
  const res = associateVoucher(db, voucher({ transactionNo: 'WX-001' }));
  assert.equal(res.decision, 'reuse');
  assert.equal(res.reason, 'trusted_serial_match');
  assert.equal(res.transactionId, 't1');
  assert.equal(res.matchedBy, 'trusted_serial');
  assert.equal(res.candidates.length, 0);
});

test('可信渠道交易号指向的流水金额/方向/状态不符 → 差异，不覆盖也不新建', () => {
  for (const [name, seed, code] of [
    ['金额', { amount: 30 }, 'amount_mismatch'],
    ['方向', { type: 'income' as const }, 'direction_mismatch'],
    ['未确认', { confirm_status: 'pending' as const }, 'transaction_not_confirmed'],
  ] as const) {
    const db = makeDb();
    addTxn(db, { id: 't1', channel_txn_no: 'WX-001', ...seed });
    const res = associateVoucher(db, voucher({ transactionNo: 'WX-001' }));
    assert.equal(res.decision, 'conflict', name);
    assert.ok(res.conflicts.some((c) => c.code === code), `${name}: ${JSON.stringify(res.conflicts)}`);
    assert.equal(res.transactionId, null, name);
    assert.ok(res.candidates.length === 0, `${name}：可信指向冲突时不应改走候选`);
  }
});

test('已删除的流水不再是有效原账：渠道号查不到有效账 → 可新建；显式/事件指向已删账 → 报已删除差异', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', channel_txn_no: 'WX-001', deleted_at: NOW });
  // 渠道号只查未删除流水，已删账不会被复用，也不会成为同日同额候选
  const bySerial = associateVoucher(db, voucher({ transactionNo: 'WX-001' }));
  assert.equal(bySerial.decision, 'create');
  assert.equal(bySerial.transactionId, null);
  // 已确认关系/已 resolved 事件显式指向已删账 → 冲突不覆盖
  const byRelation = associateVoucher(db, voucher({ confirmedTransactionId: 't1' }));
  assert.equal(byRelation.decision, 'conflict');
  assert.ok(byRelation.conflicts.some((c) => c.code === 'transaction_deleted'));
  addTxn(db, { id: 't2', channel_txn_no: 'WX-002' });
  addEvent(db, { id: 'e1', linked_txn_id: 't2' });
  db.prepare(`UPDATE transactions SET deleted_at = ? WHERE id = 't2'`).run(NOW);
  const byEvent = associateVoucher(db, voucher({ paymentEventId: 'e1' }));
  assert.equal(byEvent.decision, 'conflict');
  assert.ok(byEvent.conflicts.some((c) => c.code === 'transaction_deleted'));
});

test('可信渠道交易号属于他人流水 → 不匹配他人账（只查本人）', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', owner: 'u2', channel_txn_no: 'WX-001' });
  const res = associateVoucher(db, voucher({ transactionNo: 'WX-001' }));
  // 他人在同日的同额账也不应成为候选
  assert.equal(res.decision, 'create');
  assert.equal(res.reason, 'no_candidate');
});

test('编号冲突：同额同日的流水带着另一交易号 → 不自动关联，即使唯一候选也只提示', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', channel_txn_no: 'WX-OTHER' });
  const res = associateVoucher(db, voucher({ transactionNo: 'WX-001' }));
  assert.notEqual(res.decision, 'reuse');
  assert.notEqual(res.transactionId, 't1');
  assert.equal(res.decision, 'needs_confirmation');
  assert.equal(res.candidates[0]?.transaction_id, 't1');
});

test('币种：非 CNY 凭证直接报不支持；交易方向/币种字段核对函数返回差异', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', channel_txn_no: 'WX-001' });
  const usd = associateVoucher(db, voucher({ transactionNo: 'WX-001', currency: 'USD' }));
  assert.equal(usd.decision, 'conflict');
  assert.ok(usd.conflicts.some((c) => c.code === 'unsupported_currency'));
  assert.equal(usd.transactionId, null);

  const diffs = checkAssociationCompatibility(
    { ownerId: 'u1', amountCents: 2550, direction: 'expense', currency: 'USD', transactionNo: 'WX-001' },
    { owner_id: 'u1', amount: 25.5, type: 'expense', confirm_status: 'confirmed', deleted_at: null, currency: 'CNY', channel_txn_no: 'WX-002' },
  );
  assert.ok(diffs.some((d) => d.field === 'currency'));
  assert.ok(diffs.some((d) => d.field === 'channel_txn_no'));
  const owner = checkAssociationCompatibility(
    { ownerId: 'u1', amountCents: 2550, direction: 'expense' },
    { owner_id: 'u2', amount: 25.5, type: 'expense', confirm_status: 'confirmed' },
  );
  assert.ok(owner.some((d) => d.field === 'owner_id'));
});

test('支付事件绑定已 resolved 流水：相符才复用，不符报差异；未绑定流水的 pending 事件不算可信指向', () => {
  const db = makeDb();
  addTxn(db, { id: 't1' });
  addEvent(db, { id: 'e1', linked_txn_id: 't1' });
  const ok = associateVoucher(db, voucher({ paymentEventId: 'e1', amountCents: 2550 }));
  assert.equal(ok.decision, 'reuse');
  assert.equal(ok.reason, 'payment_event_binding');
  assert.equal(ok.transactionId, 't1');

  const bad = associateVoucher(db, voucher({ paymentEventId: 'e1', amountCents: 9999 }));
  assert.equal(bad.decision, 'conflict');
  assert.ok(bad.conflicts.some((c) => c.code === 'amount_mismatch'));
  assert.equal(bad.transactionId, null);

  // 事件属他人 / 已删除 / 未 resolved 且无流水 → 冲突
  const db2 = makeDb();
  addTxn(db2, { id: 't2', owner: 'u2' });
  addEvent(db2, { id: 'e2', owner: 'u2', linked_txn_id: 't2' });
  addEvent(db2, { id: 'e3', deleted_at: NOW });
  addEvent(db2, { id: 'e4', status: 'pending', linked_txn_id: null });
  for (const [eventId, code] of [['e2', 'event_owner_mismatch'], ['e3', 'event_unavailable']] as const) {
    const res = associateVoucher(db2, voucher({ paymentEventId: eventId }));
    assert.equal(res.decision, 'conflict', eventId);
    assert.ok(res.conflicts.some((c) => c.code === code), `${eventId}: ${JSON.stringify(res.conflicts)}`);
  }
  // 未 resolved、未绑定流水的 pending 事件（例如正在被 resolve 的事件自身）没有可核对的流水：不算可信指向
  const pending = associateVoucher(db2, voucher({ paymentEventId: 'e4' }));
  assert.equal(pending.decision, 'create');
  assert.equal(pending.reason, 'no_candidate');
});

test('已确认凭证关系：关系指向的流水相符 → 复用；被同来源其他凭证占用 → 冲突', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', dedup_hash: 'receipt-txn:r0' });
  const ok = associateVoucher(db, voucher({ voucherId: 'r0', confirmedTransactionId: 't1' }));
  assert.equal(ok.decision, 'reuse');
  assert.equal(ok.reason, 'confirmed_relation');
  assert.equal(ok.transactionId, 't1');

  // t1 的 dedup 标记属于收据 r0；新收据 r1 想显式/隐式抢同一笔 → 占用冲突
  const occupied = associateVoucher(db, voucher({ voucherId: 'r1', explicit: { action: 'link', transactionId: 't1' } }));
  assert.equal(occupied.decision, 'conflict');
  assert.equal(occupied.reason, 'transaction_occupied');
  assert.ok(occupied.conflicts.some((c) => c.code === 'transaction_occupied'));

  const sameVoucherAgain = associateVoucher(db, voucher({ voucherId: 'r0', confirmedTransactionId: 't1' }));
  assert.equal(sameVoucherAgain.decision, 'reuse');

  // 关系指向不存在的流水 → 冲突
  const missing = associateVoucher(db, voucher({ confirmedTransactionId: 'nope' }));
  assert.equal(missing.decision, 'conflict');
  assert.ok(missing.conflicts.some((c) => c.code === 'transaction_not_found'));
});

test('不同来源类型的凭证可各自关联同一笔账（互不占用）', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', dedup_hash: 'pe-txn:e1', channel_txn_no: 'WX-001' });
  addEvent(db, { id: 'e1', linked_txn_id: 't1', transaction_no: 'WX-001' });
  const receipt = associateVoucher(db, voucher({ source: 'receipt', voucherId: 'r1', transactionNo: 'WX-001' }));
  assert.equal(receipt.decision, 'reuse');
  assert.equal(receipt.transactionId, 't1');
});

test('多可信指向中任一不符：不挑另一笔“恰好相符”的流水复用，报差异', () => {
  const db = makeDb();
  // 事件绑到金额不符的 A；B 带有相同渠道号且恰合同日同额
  addTxn(db, { id: 'A', amount: 99 });
  addTxn(db, { id: 'B', channel_txn_no: 'WX-001' });
  addEvent(db, { id: 'eA', linked_txn_id: 'A', transaction_no: 'WX-001' });
  const res = associateVoucher(db, voucher({ paymentEventId: 'eA', transactionNo: 'WX-001' }));
  assert.equal(res.decision, 'conflict');
  assert.equal(res.transactionId, null);
  assert.ok(res.conflicts.some((c) => c.code === 'amount_mismatch'));
});

test('无可靠编号：唯一同日同额候选也不自动关联，返回候选待显式选择', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', category: '餐饮' });
  const res = associateVoucher(db, voucher());
  assert.equal(res.decision, 'needs_confirmation');
  assert.equal(res.reason, 'single_candidate_needs_confirmation');
  assert.equal(res.transactionId, null);
  assert.equal(res.candidates.length, 1);
  assert.equal(res.candidates[0]!.transaction_id, 't1');
  assert.equal(res.candidates[0]!.category, '餐饮');
  assert.equal(res.candidates[0]!.amount_cents, 2550);
});

test('无可靠编号：两笔同额候选都列出，不误合并', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', occurred_at: '2026-12-20T01:00:00.000Z' });
  addTxn(db, { id: 't2', occurred_at: '2026-12-20T09:00:00.000Z' });
  const res = associateVoucher(db, voucher());
  assert.equal(res.decision, 'needs_confirmation');
  assert.equal(res.reason, 'multiple_candidates_need_confirmation');
  assert.deepEqual(res.candidates.map((c) => c.transaction_id).sort(), ['t1', 't2']);
  assert.equal(res.transactionId, null);
});

test('无可靠编号：孤立同额（不同日/不同额/他人账/未确认/已删/不同方向）不成为候选也不自动建', () => {
  const db = makeDb();
  addTxn(db, { id: 'other-day', occurred_at: '2026-12-19T04:00:00.000Z' });
  addTxn(db, { id: 'other-amount', amount: 30 });
  addTxn(db, { id: 'other-owner', owner: 'u2' });
  addTxn(db, { id: 'pending', confirm_status: 'pending' });
  addTxn(db, { id: 'deleted', deleted_at: NOW });
  addTxn(db, { id: 'income', type: 'income' });
  const res = associateVoucher(db, voucher());
  assert.equal(res.decision, 'create');
  assert.equal(res.reason, 'no_candidate');
  assert.equal(res.candidates.length, 0);
  assert.equal(res.transactionId, null);
});

test('显式选择：link 候选 → 复用；link 不符/他人账 → 差异不落账；new → 新建；skip → 跳过', () => {
  const db = makeDb();
  addTxn(db, { id: 't1' });
  addTxn(db, { id: 't2', amount: 30 });
  addTxn(db, { id: 't3', owner: 'u2' });

  const link = associateVoucher(db, voucher({ explicit: { action: 'link', transactionId: 't1' } }));
  assert.equal(link.decision, 'reuse');
  assert.equal(link.transactionId, 't1');
  assert.equal(link.matchedBy, 'explicit_choice');

  const mismatch = associateVoucher(db, voucher({ explicit: { action: 'link', transactionId: 't2' } }));
  assert.equal(mismatch.decision, 'conflict');
  assert.equal(mismatch.reason, 'explicit_choice_conflict');
  assert.ok(mismatch.conflicts.some((c) => c.code === 'amount_mismatch'));
  assert.equal(mismatch.transactionId, null);

  const otherOwner = associateVoucher(db, voucher({ explicit: { action: 'link', transactionId: 't3' } }));
  assert.equal(otherOwner.decision, 'conflict');
  assert.ok(otherOwner.conflicts.some((c) => c.code === 'transaction_owner_mismatch'));

  const missing = associateVoucher(db, voucher({ explicit: { action: 'link', transactionId: 'nope' } }));
  assert.equal(missing.decision, 'conflict');
  assert.ok(missing.conflicts.some((c) => c.code === 'transaction_not_found'));

  const created = associateVoucher(db, voucher({ explicit: { action: 'new' } }));
  assert.equal(created.decision, 'create');
  assert.equal(created.reason, 'explicit_new');
  assert.equal(created.candidates.length, 1);

  const skipped = associateVoucher(db, voucher({ explicit: { action: 'skip' } }));
  assert.equal(skipped.decision, 'skip');
  assert.equal(skipped.transactionId, null);

  // 显式 new 也不能越过可信编号指向的冲突
  const trustedConflict = associateVoucher(db, voucher({ transactionNo: 'WX-001', explicit: { action: 'new' } }));
  // 没有该编号的流水，也没有候选排除问题时走 create；此处仅验证不产生 reuse
  assert.notEqual(trustedConflict.decision, 'reuse');
});

test('同来源类型的另一凭证占用候选时，该流水不再作为候选', () => {
  const db = makeDb();
  addTxn(db, { id: 't1', dedup_hash: 'receipt-txn:r-other' });
  const res = associateVoucher(db, voucher({ voucherId: 'r-new' }));
  assert.equal(res.decision, 'create');
  assert.equal(res.reason, 'no_candidate');
  assert.equal(res.candidates.length, 0);
});

test('claimsFromTxnRecord 识别已确认凭证关系标记', () => {
  assert.deepEqual(claimsFromTxnRecord({ dedup_hash: 'pe-txn:e1' }).map((c) => c.key), ['payment_event:e1']);
  assert.deepEqual(claimsFromTxnRecord({ dedup_hash: 'receipt-txn:r1' }).map((c) => c.key), ['receipt:r1']);
  assert.deepEqual(claimsFromTxnRecord({ dedup_hash: 'ai-inbox:b1:s1' }).map((c) => c.key), ['ai_inbox:b1:s1']);
  assert.deepEqual(claimsFromTxnRecord({ dedup_hash: 'import:abc' }).map((c) => c.key), ['bill_import:import:abc']);
  assert.deepEqual(claimsFromTxnRecord({ note: '午餐 【小票:瑞幸咖啡 r-9】' }).map((c) => c.key), ['receipt:r-9']);
});
