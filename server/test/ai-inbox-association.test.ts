/**
 * B1：AI 收件箱入账与支付事件 / 账单 / 小票共用关联规则。
 * 覆盖：无可靠编号只返回候选待显式选择、显式 link/new、可信编号复用、编号冲突不覆盖、
 *       两笔同额不误合并、孤立同额不误合并、他人账不参与，以及撤销复用的流水只解除关联不删原账。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import { commitInboxItems, ingestInboxInput, undoInboxItem } from '../src/lib/ai-inbox.js';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA = readFileSync(path.join(HERE, '..', 'src', 'db', 'schema.sql'), 'utf8');
const NOW = '2026-12-25T02:00:00.000Z';
const DAY = '2026-12-25';
const NOW_MS = Date.parse('2026-12-25T10:00:00+08:00');
const member1 = { id: 'm1', name: '张三', role: 'admin' as const, is_active: 1 };
const otherMember = { id: 'm2', name: '李四', role: 'member' as const, is_active: 1 };

function makeDb() {
  const db = new Database(':memory:');
  db.exec(SCHEMA);
  for (const [id, name] of [['m1', '张三'], ['m2', '李四']] as const) {
    db.prepare(
      `INSERT INTO members (id, name, role, api_key_hash, joined_at, created_at, updated_at) VALUES (?, ?, 'member', ?, ?, ?, ?)`,
    ).run(id, name, `hash-${id}`, NOW, NOW, NOW);
  }
  return db;
}

function addTxn(
  db: Database.Database,
  s: { id: string; owner?: string; amount?: number; occurred_at?: string; channel_txn_no?: string | null; category?: string | null; confirm_status?: string; deleted_at?: string | null },
) {
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, kind, channel_txn_no, deleted_at)
     VALUES (?, ?, ?, 'expense', ?, 'manual', ?, ?, '2026-12-24T00:00:00.000Z', '2026-12-24T00:00:00.000Z', 'payment', ?, ?)`,
  ).run(
    s.id,
    s.owner ?? 'm1',
    s.amount ?? 25.5,
    s.category ?? '餐饮',
    s.confirm_status ?? 'confirmed',
    s.occurred_at ?? DAY,
    s.channel_txn_no ?? null,
    s.deleted_at ?? null,
  );
}

function receiptBatch(db: Database.Database, merchant = '瑞幸咖啡', paidCents = 2550, owner = 'm1') {
  return ingestInboxInput(db, owner, {
    text: '小票',
    structuredReceipt: {
      merchant,
      occurred_at: DAY,
      paid_amount_cents: paidCents,
      items: [{ name: '拿铁', qty: '1杯', is_food: false }],
    },
    nowMs: NOW_MS,
  });
}

function txnCount(db: Database.Database): number {
  return (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as { c: number }).c;
}

test('AI 收件箱：无可靠编号时唯一同日同额候选也不自动入账，返回候选待显式选择', () => {
  const db = makeDb();
  addTxn(db, { id: 'old-1' });
  const batch = receiptBatch(db);
  assert.equal(batch.items[0]?.action_type, 'transaction');

  const res = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(res.results[0]?.ok, false);
  assert.equal(res.results[0]?.error, 'association_needs_confirmation');
  assert.equal((res.results[0]?.candidates as Array<{ transaction_id: string }>)[0]?.transaction_id, 'old-1');
  assert.equal(txnCount(db), 1, '未显式选择前不得新建或合并');
  const stored = db.prepare(`SELECT status FROM ai_inbox_items WHERE batch_id = ? AND sub_item_id = 'tx_1'`).get(batch.batch_id) as { status: string };
  assert.notEqual(stored.status, 'committed');
});

test('AI 收件箱：两笔同额候选都返回，不误合并；显式 new 才新建', () => {
  const db = makeDb();
  addTxn(db, { id: 'c-1' });
  addTxn(db, { id: 'c-2', occurred_at: '2026-12-25T09:00:00.000Z' });
  const batch = receiptBatch(db);
  const first = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(first.results[0]?.ok, false);
  assert.equal(first.results[0]?.error, 'association_needs_confirmation');
  assert.deepEqual((first.results[0]?.candidates as Array<{ transaction_id: string }>).map((c) => c.transaction_id).sort(), ['c-1', 'c-2']);
  assert.equal(txnCount(db), 2);

  const created = commitInboxItems(db, member1, batch.batch_id, ['tx_1'], { tx_1: { associate_new: true } });
  assert.equal(created.results[0]?.ok, true);
  assert.equal(txnCount(db), 3);
  const made = db.prepare(`SELECT id, dedup_hash, channel_txn_no FROM transactions WHERE id = ?`).get(created.results[0]!.result_id) as {
    id: string;
    dedup_hash: string | null;
    channel_txn_no: string | null;
  };
  assert.equal(made.dedup_hash, `ai-inbox:${batch.batch_id}:tx_1`);
  assert.equal(made.channel_txn_no, null);
});

test('AI 收件箱：孤立同额（不同日/不同额/他人账）不误合并，无候选直接入账', () => {
  const db = makeDb();
  addTxn(db, { id: 'other-day', occurred_at: '2026-12-24' });
  addTxn(db, { id: 'other-amount', amount: 30 });
  addTxn(db, { id: 'other-owner', owner: 'm2' });
  const batch = receiptBatch(db);
  const res = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(res.results[0]?.ok, true);
  assert.equal(txnCount(db), 4, '孤立同额不合并：应新建自己的流水');
  assert.notEqual(res.results[0]?.result_id, 'other-day');
  assert.notEqual(res.results[0]?.result_id, 'other-amount');
  assert.notEqual(res.results[0]?.result_id, 'other-owner');
});

test('AI 收件箱：可信渠道号可复用相符的原账，且不覆盖原账字段', () => {
  const db = makeDb();
  addTxn(db, { id: 'trusted-1', channel_txn_no: 'WX-777', category: '手工分类' });
  const batch = receiptBatch(db);
  const res = commitInboxItems(db, member1, batch.batch_id, ['tx_1'], { tx_1: { transaction_no: 'WX-777' } });
  assert.equal(res.results[0]?.ok, true);
  assert.equal(res.results[0]?.result_id, 'trusted-1');
  assert.equal(txnCount(db), 1);
  const kept = db.prepare(`SELECT category, amount FROM transactions WHERE id = 'trusted-1'`).get() as { category: string; amount: number };
  assert.equal(kept.category, '手工分类');
  assert.equal(kept.amount, 25.5);
});

test('AI 收件箱：可信编号指向的原账金额/状态不符 → 差异不覆盖也不新建', () => {
  for (const [name, seed, code] of [
    ['金额', { amount: 99 }, 'amount_mismatch'],
    ['未确认', { confirm_status: 'pending' }, 'transaction_not_confirmed'],
  ] as const) {
    const db = makeDb();
    addTxn(db, { id: 't1', channel_txn_no: 'WX-777', ...seed });
    const batch = receiptBatch(db);
    const res = commitInboxItems(db, member1, batch.batch_id, ['tx_1'], { tx_1: { transaction_no: 'WX-777' } });
    assert.equal(res.results[0]?.ok, false, name);
    assert.equal(res.results[0]?.error, 'association_conflict', name);
    assert.ok((res.results[0]?.conflicts as Array<{ code: string }>).some((c) => c.code === code), name);
    assert.equal(txnCount(db), 1, name);
    const kept = db.prepare(`SELECT amount FROM transactions WHERE id = 't1'`).get() as { amount: number };
    assert.equal(kept.amount, seed.amount ?? 25.5, name);
  }
});

test('AI 收件箱：显式 link 复用原账，撤销只解除关联不软删原账；新建的流水撤销仍正常软删', () => {
  const db = makeDb();
  addTxn(db, { id: 'linked-1' });
  const batch = receiptBatch(db);
  // 无候选时直接链接也可以；有候选时显式 link 复用
  const res = commitInboxItems(db, member1, batch.batch_id, ['tx_1'], { tx_1: { associate_transaction_id: 'linked-1' } });
  assert.equal(res.results[0]?.ok, true);
  assert.equal(res.results[0]?.result_id, 'linked-1');
  assert.equal(txnCount(db), 1);

  const undone = undoInboxItem(db, 'm1', batch.batch_id, 'tx_1');
  assert.equal(undone.undone, true);
  const kept = db.prepare(`SELECT deleted_at FROM transactions WHERE id = 'linked-1'`).get() as { deleted_at: string | null };
  assert.equal(kept.deleted_at, null, '撤销复用的收件箱项不得删除原账');
  const item = db.prepare(`SELECT status FROM ai_inbox_items WHERE batch_id = ? AND sub_item_id = 'tx_1'`).get(batch.batch_id) as { status: string };
  assert.equal(item.status, 'undone');
  assert.equal(txnCount(db), 1);

  // 新建路径：撤销仍按原契约软删本项创建的流水
  const batch2 = receiptBatch(db, '喜茶', 1800);
  const created = commitInboxItems(db, member1, batch2.batch_id, ['tx_1']);
  assert.equal(created.results[0]?.ok, true);
  const newId = created.results[0]!.result_id!;
  const undoNew = undoInboxItem(db, 'm1', batch2.batch_id, 'tx_1');
  assert.equal(undoNew.undone, true);
  const gone = db.prepare(`SELECT deleted_at FROM transactions WHERE id = ?`).get(newId) as { deleted_at: string | null };
  assert.notEqual(gone.deleted_at, null);
});

test('AI 收件箱：显式 link 他人账/金额不符 → 冲突，不跨成员合并', () => {
  const db = makeDb();
  addTxn(db, { id: 'm2-txn', owner: 'm2' });
  const batch = receiptBatch(db);
  const foreign = commitInboxItems(db, member1, batch.batch_id, ['tx_1'], { tx_1: { associate_transaction_id: 'm2-txn' } });
  assert.equal(foreign.results[0]?.ok, false);
  assert.equal(foreign.results[0]?.error, 'association_conflict');
  assert.ok((foreign.results[0]?.conflicts as Array<{ code: string }>).some((c) => c.code === 'transaction_owner_mismatch'));
  assert.equal(txnCount(db), 1);

  // m1 自己再记一笔同额账：只属于 m1，m2 的同额收件箱项看不到它
  const m1Created = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(m1Created.results[0]?.ok, true);
  assert.equal(txnCount(db), 2);
  const otherBatch = receiptBatch(db, '另一家', 2550, 'm2');
  const res = commitInboxItems(db, otherMember, otherBatch.batch_id, ['tx_1']);
  assert.equal(res.results[0]?.ok, false);
  assert.equal(res.results[0]?.error, 'association_needs_confirmation');
  const ids = (res.results[0]?.candidates as Array<{ transaction_id: string }>).map((c) => c.transaction_id);
  assert.deepEqual(ids, ['m2-txn'], '只看到自己的同额候选，不会被 m1 的同额账影响');
});

test('AI 收件箱：已提交项重复提交仍幂等，不因关联规则重复入账', () => {
  const db = makeDb();
  const batch = receiptBatch(db);
  const c1 = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(c1.results[0]?.ok, true);
  const c2 = commitInboxItems(db, member1, batch.batch_id, ['tx_1']);
  assert.equal(c2.results[0]?.ok, true);
  assert.equal(c2.results[0]?.repeated, true);
  assert.equal(c2.results[0]?.result_id, c1.results[0]?.result_id);
  assert.equal(txnCount(db), 1);
});
