/**
 * B1：旧扫描小票提交（receipt-commit）的关联行为测试。
 * 与支付事件/账单导入/AI 收件箱共用 receipt-association 纯规则：
 *  - 有可信关系（已确认小票关系 / 支付事件绑定 / 可信渠道号）且核对相符才复用；
 *  - 无可靠编号时即使只有一笔同日同额候选也不自动关联（409 association_needs_confirmation，带候选）；
 *  - 显式 link / new / skip 才推进；编号冲突 / 原账被占用 / 金额不符返回差异，不覆盖不新建；
 *  - 候选可被显式选择，两笔同额、孤立同额不误合并。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import { commitReceipt, parseReceiptAssociationChoice } from '../src/modules/v19/receipt-commit.js';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA = readFileSync(path.join(HERE, '..', 'src', 'db', 'schema.sql'), 'utf8');
const NOW = '2026-12-25T02:00:00.000Z';
const OWNER = 'u1';
const OCCURRED = '2026-11-10T01:00:00.000Z'; // 北京时间 2026-11-10 09:00

function makeDb() {
  const db = new Database(':memory:');
  db.exec(SCHEMA);
  for (const [id, name] of [['u1', '张三'], ['u2', '李四']] as const) {
    db.prepare(
      `INSERT INTO members (id, name, role, api_key_hash, joined_at, created_at, updated_at) VALUES (?, ?, 'member', ?, ?, ?, ?)`,
    ).run(id, name, `hash-${id}`, NOW, NOW, NOW);
  }
  return db;
}

type TxnSeed = {
  id: string;
  owner?: string;
  amount?: number;
  type?: 'expense' | 'income';
  occurred_at?: string;
  channel_txn_no?: string | null;
  dedup_hash?: string | null;
  note?: string | null;
  category?: string | null;
  confirm_status?: string;
  deleted_at?: string | null;
  kind?: string;
};

function addTxn(db: Database.Database, s: TxnSeed) {
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, kind, channel_txn_no, dedup_hash, note, deleted_at)
     VALUES (?, ?, ?, ?, ?, 'manual', ?, ?, '2026-12-24T00:00:00.000Z', '2026-12-24T00:00:00.000Z', ?, ?, ?, ?, ?)`,
  ).run(
    s.id,
    s.owner ?? OWNER,
    s.amount ?? 25.5,
    s.type ?? 'expense',
    s.category ?? '手工分类',
    s.confirm_status ?? 'confirmed',
    s.occurred_at ?? OCCURRED,
    s.kind ?? 'payment',
    s.channel_txn_no ?? null,
    s.dedup_hash ?? null,
    s.note ?? null,
    s.deleted_at ?? null,
  );
}

function addEvent(
  db: Database.Database,
  s: {
    id: string;
    owner?: string;
    status?: string;
    kind?: string;
    direction?: string;
    amount_cents?: number | null;
    occurred_at?: string;
    transaction_no?: string | null;
    linked_txn_id?: string | null;
    deleted_at?: string | null;
  },
) {
  db.prepare(
    `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, channel, source, merchant, transaction_no, occurred_at, linked_txn_id, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, 0, 'sms', 'notification', '瑞幸咖啡', ?, ?, ?, '2026-12-24T00:00:00.000Z', '2026-12-24T00:00:00.000Z', ?)`,
  ).run(
    s.id,
    s.owner ?? OWNER,
    s.kind ?? 'payment',
    s.direction ?? 'expense',
    s.status ?? 'pending',
    s.amount_cents === undefined ? 2550 : s.amount_cents,
    s.transaction_no ?? null,
    s.occurred_at ?? OCCURRED,
    s.linked_txn_id ?? null,
    s.deleted_at ?? null,
  );
}

function body(extra: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    receipt_id: 'r-1',
    paid_amount: 25.5,
    merchant: '瑞幸咖啡',
    occurred_at: OCCURRED,
    steps: ['transaction'],
    ...extra,
  };
}

/** 捕获 commitReceipt 抛出的顶层业务错误（HttpError 形状：statusCode/code/extra）。 */
function capture(fn: () => unknown): { statusCode: number; code: string; message: string; extra?: Record<string, any> } {
  try {
    fn();
  } catch (e: any) {
    if (typeof e?.statusCode === 'number' && typeof e?.code === 'string') {
      return { statusCode: e.statusCode, code: e.code, message: String(e.message), extra: e.extra };
    }
    throw e;
  }
  assert.fail('预期抛出业务错误，但提交成功');
}

function txnCount(db: Database.Database): number {
  return (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as { c: number }).c;
}

function txn(id: string, db: Database.Database): { amount: number; category: string | null; confirm_status: string; channel_txn_no: string | null; deleted_at: string | null } {
  return db.prepare(`SELECT amount, category, confirm_status, channel_txn_no, deleted_at FROM transactions WHERE id = ?`).get(id) as never;
}

test('小票提交：无候选无可靠关系 → 正常新建（保持旧流程）', () => {
  const db = makeDb();
  const res = commitReceipt(db, OWNER, body());
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'created');
  assert.equal(res.transaction.created, true);
  assert.equal(typeof res.transaction.id, 'string');
  assert.equal(txnCount(db), 1);
  const t = txn(res.transaction.id as string, db);
  assert.equal(t.amount, 25.5);
  assert.equal(t.confirm_status, 'confirmed');
  const dedup = db.prepare(`SELECT dedup_hash FROM transactions WHERE id = ?`).get(res.transaction.id as string) as { dedup_hash: string };
  assert.equal(dedup.dedup_hash, 'receipt-txn:r-1');
});

test('小票提交：无可靠编号只有一笔同日同额候选 → 409 候选需确认，不自动关联不新建；显式 new 才新建', () => {
  const db = makeDb();
  addTxn(db, { id: 'cand-only', amount: 25.5, occurred_at: '2026-11-10', category: '手工分类' });
  const err = capture(() => commitReceipt(db, OWNER, body()));
  assert.equal(err.statusCode, 409);
  assert.equal(err.code, 'association_needs_confirmation');
  assert.equal(err.extra?.association?.decision, 'needs_confirmation');
  assert.equal(err.extra?.association?.reason, 'single_candidate_needs_confirmation');
  assert.deepEqual((err.extra?.candidates ?? []).map((c: any) => c.transaction_id), ['cand-only']);
  assert.equal(txnCount(db), 1, '未确认不得新建');
  assert.equal(txn('cand-only', db).category, '手工分类', '原账不被改写');

  // 显式 new：才新建第二笔
  const res = commitReceipt(db, OWNER, body({ association: { action: 'new' } }));
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'created');
  assert.notEqual(res.transaction.id, 'cand-only');
  assert.equal(txnCount(db), 2);

  // 显式 skip：不记账、不新建
  const skip = commitReceipt(db, OWNER, body({ receipt_id: 'r-skip', association: { action: 'skip' } }));
  assert.equal(skip.transaction.ok, true);
  assert.equal(skip.transaction.action, 'skipped');
  assert.equal(skip.transaction.id, null);
  assert.equal(txnCount(db), 2);
});

test('小票提交：两笔同日同额候选都列出；显式 link 选一笔复用且不合并另一笔；显式 link 非候选金额 → 冲突', () => {
  const db = makeDb();
  addTxn(db, { id: 'cand-a', amount: 25.5, occurred_at: '2026-11-10T02:00:00.000Z' });
  addTxn(db, { id: 'cand-b', amount: 25.5, occurred_at: '2026-11-10T06:00:00.000Z' });
  const err = capture(() => commitReceipt(db, OWNER, body()));
  assert.equal(err.code, 'association_needs_confirmation');
  assert.equal(err.extra?.association?.reason, 'multiple_candidates_need_confirmation');
  assert.deepEqual((err.extra?.candidates ?? []).map((c: any) => c.transaction_id).sort(), ['cand-a', 'cand-b']);

  const res = commitReceipt(db, OWNER, body({ association: { action: 'link', transaction_id: 'cand-b' } }));
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'linked');
  assert.equal(res.transaction.id, 'cand-b');
  assert.equal(res.transaction.linked, true);
  assert.equal(txnCount(db), 2, '显式关联不新建');
  assert.equal(txn('cand-b', db).category, '手工分类', '不改原账分类');
  assert.equal(txn('cand-a', db).deleted_at, null, '不误删另一笔同额账');

  // 显式 link 到金额不符的孤立同额账 → 差异，不覆盖不新建
  addTxn(db, { id: 'isolated-diff', amount: 30, occurred_at: '2026-11-10' });
  const conflict = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-link-bad', association: { action: 'link', transaction_id: 'isolated-diff' } })));
  assert.equal(conflict.statusCode, 409);
  assert.equal(conflict.code, 'association_conflict');
  assert.ok((conflict.extra?.conflicts ?? []).some((c: any) => c.code === 'amount_mismatch'));
  assert.equal(txnCount(db), 3);
  assert.equal(Number(txn('isolated-diff', db).amount), 30);
});

test('小票提交：已确认的小票关系（dedup/备注带小票标记）相符才复用；指向金额不符 → 冲突，不覆盖不新建', () => {
  const db = makeDb();
  addTxn(db, { id: 'receipt-confirmed', amount: 25.5, dedup_hash: 'receipt-txn:r-1', category: '手工分类' });
  const res = commitReceipt(db, OWNER, body());
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'linked');
  assert.equal(res.transaction.id, 'receipt-confirmed');
  assert.equal(res.transaction.linked, true);
  assert.equal(txnCount(db), 1);
  assert.equal(txn('receipt-confirmed', db).category, '手工分类');

  // 已确认关系指向的账金额不一致：冲突而非复用/新建
  addTxn(db, { id: 'receipt-bad-amount', amount: 99, dedup_hash: 'receipt-txn:r-bad', note: '【小票:瑞幸咖啡 r-bad】' });
  const err = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-bad' })));
  assert.equal(err.statusCode, 409);
  assert.equal(err.code, 'association_conflict');
  assert.ok((err.extra?.conflicts ?? []).some((c: any) => c.code === 'amount_mismatch'));
  assert.equal(Number(txn('receipt-bad-amount', db).amount), 99, '原账不被覆盖');
  assert.equal(txnCount(db), 2, '不新建');

  // 已确认关系属于另一张凭证的账不会被本凭证当作可信关系复用；显式 link 占用中的原账 → 冲突
  addTxn(db, { id: 'claimed-by-other', amount: 25.5, note: '【小票:瑞幸咖啡 r-claimed】' });
  const fresh = commitReceipt(db, OWNER, body({ receipt_id: 'r-new-after-claims' }));
  assert.equal(fresh.transaction.ok, true);
  assert.equal(fresh.transaction.action, 'created', '别人的已确认凭证关系不是本凭证的可信关系，也不作为候选');
  assert.equal(txnCount(db), 4);
  const occupied = capture(() =>
    commitReceipt(db, OWNER, { ...body({ receipt_id: 'r-new-after-claims-2' }), association: { action: 'link', transaction_id: 'claimed-by-other' } }),
  );
  assert.equal(occupied.statusCode, 409);
  assert.equal(occupied.code, 'association_conflict');
  assert.ok((occupied.extra?.conflicts ?? []).some((c: any) => c.code === 'transaction_occupied'));
  assert.equal(txnCount(db), 4, '占用冲突不新建不删除');
  assert.equal(txn('claimed-by-other', db).deleted_at, null);
});

test('小票提交：支付事件绑定可信指向——相符则复用并落事件绑定；金额不符 → 冲突不覆盖；pending 事件按共用规则，不自动关联合并', () => {
  const db = makeDb();
  // resolved 事件绑定到原账（可信）
  addTxn(db, { id: 'evt-bound', amount: 25.5, occurred_at: '2026-11-10' });
  addEvent(db, { id: 'ev-1', status: 'resolved', linked_txn_id: 'evt-bound', transaction_no: 'WX-EVT-1' });
  const res = commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-1', matched_payment_event_id: 'ev-1' }));
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'linked');
  assert.equal(res.transaction.id, 'evt-bound');
  assert.equal(res.transaction.payment_event_id, 'ev-1');
  assert.equal(txnCount(db), 1);

  // resolved 事件绑定的原账金额与事件/小票不一致：保留顶层 400 payment_event_amount_mismatch 契约，不覆盖不新建
  addTxn(db, { id: 'evt-bad', amount: 88, occurred_at: '2026-11-10' });
  addEvent(db, { id: 'ev-2', status: 'resolved', linked_txn_id: 'evt-bad', transaction_no: 'WX-EVT-2' });
  const amountErr = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-2', matched_payment_event_id: 'ev-2' })));
  assert.equal(amountErr.statusCode, 400);
  assert.equal(amountErr.code, 'payment_event_amount_mismatch');
  assert.equal(Number(txn('evt-bad', db).amount), 88);
  assert.equal(txnCount(db), 2);

  // resolved 事件绑定的原账金额相符但已被另一张已确认小票占用 → 409 冲突，不复用不新绑
  addTxn(db, { id: 'evt-occupied', amount: 25.5, occurred_at: '2026-11-10', note: '【小票:瑞幸咖啡 r-other】' });
  addEvent(db, { id: 'ev-2b', status: 'resolved', linked_txn_id: 'evt-occupied', transaction_no: 'WX-EVT-2B' });
  const err = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-2b', matched_payment_event_id: 'ev-2b' })));
  assert.equal(err.statusCode, 409);
  assert.equal(err.code, 'association_conflict');
  assert.ok((err.extra?.conflicts ?? []).some((c: any) => c.code === 'transaction_occupied'));
  assert.equal(txnCount(db), 3);
  assert.equal(txn('evt-occupied', db).deleted_at, null);

  // pending 事件带可信渠道交易号，指向已存在的相符原账 → 复用并 resolve 事件
  addTxn(db, { id: 'serial-matched', amount: 25.5, channel_txn_no: 'WX-EVT-3', occurred_at: '2026-11-10' });
  addEvent(db, { id: 'ev-3', status: 'pending', transaction_no: 'WX-EVT-3' });
  const ok3 = commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-3', matched_payment_event_id: 'ev-3' }));
  assert.equal(ok3.transaction.ok, true);
  assert.equal(ok3.transaction.id, 'serial-matched');
  assert.equal(txnCount(db), 4);
  const ev3 = db.prepare(`SELECT status, linked_txn_id FROM payment_events WHERE id = 'ev-3'`).get() as { status: string; linked_txn_id: string | null };
  assert.equal(ev3.status, 'resolved');
  assert.equal(ev3.linked_txn_id, 'serial-matched');

  // pending 事件无编号、无候选 → 新建并绑定事件
  addEvent(db, { id: 'ev-4', status: 'pending', transaction_no: null });
  const ok4 = commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-4', matched_payment_event_id: 'ev-4' }));
  assert.equal(ok4.transaction.ok, true);
  assert.equal(ok4.transaction.action, 'created');
  assert.equal(txnCount(db), 5);
  const ev4 = db.prepare(`SELECT status, linked_txn_id FROM payment_events WHERE id = 'ev-4'`).get() as { status: string; linked_txn_id: string | null };
  assert.equal(ev4.status, 'resolved');
  assert.equal(ev4.linked_txn_id, ok4.transaction.id);

  // pending 事件带可信编号但指向的原账金额不符 → 409 冲突，不覆盖不新建，事件仍 pending
  addTxn(db, { id: 'serial-bad', amount: 77, channel_txn_no: 'WX-EVT-5', occurred_at: '2026-11-10' });
  addEvent(db, { id: 'ev-5', status: 'pending', transaction_no: 'WX-EVT-5' });
  const bad5 = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-5', matched_payment_event_id: 'ev-5' })));
  assert.equal(bad5.statusCode, 409);
  assert.equal(bad5.code, 'association_conflict');
  assert.equal(Number(txn('serial-bad', db).amount), 77);
  assert.equal(txnCount(db), 6);
  const ev5 = db.prepare(`SELECT status FROM payment_events WHERE id = 'ev-5'`).get() as { status: string };
  assert.equal(ev5.status, 'pending');

  // pending 事件无编号、只有同日同额候选 → 409 需确认，不自动关联，事件保持 pending
  addTxn(db, { id: 'loose-1', amount: 25.5, occurred_at: '2026-11-10' });
  addEvent(db, { id: 'ev-6', status: 'pending', transaction_no: null });
  const err6 = capture(() => commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-6', matched_payment_event_id: 'ev-6' })));
  assert.equal(err6.statusCode, 409);
  assert.equal(err6.code, 'association_needs_confirmation');
  assert.ok((err6.extra?.candidates ?? []).some((c: any) => c.transaction_id === 'loose-1'));
  assert.equal(txnCount(db), 7, '未确认不新建');
  const ev6 = db.prepare(`SELECT status FROM payment_events WHERE id = 'ev-6'`).get() as { status: string };
  assert.equal(ev6.status, 'pending');
  // 显式 link 候选 → 复用并绑定
  const ok6 = commitReceipt(db, OWNER, body({ receipt_id: 'r-ev-6', matched_payment_event_id: 'ev-6', association: { action: 'link', transaction_id: 'loose-1' } }));
  assert.equal(ok6.transaction.ok, true);
  assert.equal(ok6.transaction.id, 'loose-1');
  assert.equal(txnCount(db), 7);
  const ev6b = db.prepare(`SELECT status, linked_txn_id FROM payment_events WHERE id = 'ev-6'`).get() as { status: string; linked_txn_id: string | null };
  assert.equal(ev6b.status, 'resolved');
  assert.equal(ev6b.linked_txn_id, 'loose-1');
});

test('小票提交：显式 link 他人流水 → 冲突且不改他人账；孤立同额（不同日/不同额/他人账/未确认）不算候选', () => {
  const db = makeDb();
  addTxn(db, { id: 'other-owner', owner: 'u2', amount: 25.5, occurred_at: '2026-11-10' });
  addTxn(db, { id: 'other-day', amount: 25.5, occurred_at: '2026-11-09' });
  addTxn(db, { id: 'other-amount', amount: 30, occurred_at: '2026-11-10' });
  addTxn(db, { id: 'pending-txn', amount: 25.5, occurred_at: '2026-11-10', confirm_status: 'pending' });
  const res = commitReceipt(db, OWNER, body());
  assert.equal(res.transaction.ok, true);
  assert.equal(res.transaction.action, 'created', '孤立同额账都不是候选 → 正常新建');
  assert.equal(txnCount(db), 5);

  const other = capture(() =>
    commitReceipt(db, OWNER, body({ receipt_id: 'r-other', association: { action: 'link', transaction_id: 'other-owner' } })),
  );
  assert.equal(other.statusCode, 409);
  assert.equal(other.code, 'association_conflict');
  assert.ok((other.extra?.conflicts ?? []).some((c: any) => c.code === 'transaction_owner_mismatch'));
  assert.equal(txnCount(db), 5, '不新建不删除');
  assert.equal(txn('other-owner', db).deleted_at, null);
});

test('小票关联选择解析：association 对象与顶层兼容写法；不写入 payload 哈希', () => {
  assert.deepEqual(parseReceiptAssociationChoice({ association: { action: 'link', transaction_id: 't1' } }), {
    action: 'link',
    transactionId: 't1',
  });
  assert.deepEqual(parseReceiptAssociationChoice({ association: { action: 'new' } }), { action: 'new' });
  assert.deepEqual(parseReceiptAssociationChoice({ association: { action: 'skip' } }), { action: 'skip' });
  assert.deepEqual(parseReceiptAssociationChoice({ transaction_id: ' t2 ' }), { action: 'link', transactionId: 't2' });
  assert.deepEqual(parseReceiptAssociationChoice({ create_new: true }), { action: 'new' });
  assert.deepEqual(parseReceiptAssociationChoice({ associate_action: 'skip' }), { action: 'skip' });
  assert.equal(parseReceiptAssociationChoice({}), null);
  assert.throws(() => parseReceiptAssociationChoice({ association: { action: 'link' } }), (e: any) => e?.code === 'invalid_association');
  assert.throws(() => parseReceiptAssociationChoice({ association: { action: 'merge' } }), (e: any) => e?.code === 'invalid_association');

  // 携带关联选择重放同一凭证：不触发 payload 哈希冲突（选择不参与哈希）
  const db = makeDb();
  addTxn(db, { id: 'c1', amount: 25.5, occurred_at: '2026-11-10' });
  commitReceipt(db, OWNER, body({ association: { action: 'new' } }));
  const again = commitReceipt(db, OWNER, body({ association: { action: 'skip' } }));
  assert.equal(again.transaction.ok, true);
  assert.equal(txnCount(db), 2, '幂等重放不重复新建');
});
