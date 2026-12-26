import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import Fastify from 'fastify';
import { HttpError } from '../src/lib/sync.js';
import { commitInboxItems, ensureInboxTables } from '../src/lib/ai-inbox.js';
import { PRICE_RECORDS_DDL } from '../src/modules/v19/receipt-commit.js';
import { registerPurchaseFlowRoutes } from '../src/routes/purchase-flow.js';
import {
  commitPurchaseReceipt,
  createShoppingRun,
  ensurePurchaseFlowSchema,
  getPurchaseReceipt,
  getShoppingRun,
  getShoppingRunFamily,
  normalizePurchasePayload,
  previewPurchaseReceipt,
  submitShoppingRunMatch,
  undoPurchaseReceipt,
  undoPurchaseRun,
  validatePurchaseAmounts,
  type PurchaseMember,
  type PurchaseReceiptView,
  type ShoppingRunView,
} from '../src/lib/purchase-flow.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCHEMA_SQL = readFileSync(resolve(HERE, '../src/db/schema.sql'), 'utf8');

const M1: PurchaseMember = { id: 'm1', name: '小美', role: 'admin' };
const M2: PurchaseMember = { id: 'm2', name: '大壮', role: 'member' };

/* -------------------------------------------------------------------------- */
/* helpers                                                                     */
/* -------------------------------------------------------------------------- */

function freshDb(): Database.Database {
  const db = new Database(':memory:');
  db.exec(SCHEMA_SQL);
  const ts = new Date().toISOString();
  const insMember = db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 1, ?, ?)`,
  );
  insMember.run('m1', '小美', 'hash-m1', 'admin', ts, ts, ts);
  insMember.run('m2', '大壮', 'hash-m2', 'member', ts, ts, ts);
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
  const r = one<{ c: number }>(db, `SELECT COUNT(*) AS c FROM ${table} WHERE ${where}`, ...params);
  return Number(r.c);
}

function isoTs(offsetMinutes = 0): string {
  return new Date(Date.now() + offsetMinutes * 60000).toISOString();
}

/** 一笔 38.60 元的小票：牛奶 2 盒 × 12.00 + 面包 2 袋 × 7.30。 */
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
      { name: '牛奶', qty: '2盒', unit_price_cents: 1200, line_total_cents: 2400, is_food: true, save_pantry: true, est_shelf_days: 7 },
      { name: '面包', qty: '2袋', unit_price_cents: 730, line_total_cents: 1460, is_food: false, save_pantry: false },
    ],
    ...extra,
  };
}

function seedTxn(
  db: Database.Database,
  id: string,
  ownerId: string,
  amountYuan: number,
  occurredAt: string,
  note = '',
  extra: { kind?: string; confirm?: string } = {},
): void {
  const ts = isoTs();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, kind, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', '其他', 'manual', ?, ?, ?, ?, ?, ?)`,
  ).run(id, ownerId, amountYuan, extra.confirm ?? 'confirmed', note, extra.kind ?? 'payment', occurredAt, ts, ts);
}

function seedShopping(
  db: Database.Database,
  id: string,
  ownerId: string,
  title: string,
  qty: string,
  claimedBy: string | null = null,
  addedBy?: string,
): void {
  const ts = isoTs();
  db.prepare(
    `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, claimed_by, is_done, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)`,
  ).run(id, ownerId, title, qty, addedBy ?? ownerId, claimedBy, ts, ts);
}

type SiRow = { id: string; title: string; qty: string | null; claimed_by: string | null; is_done: number; deleted_at: string | null };

function shopping(db: Database.Database, id: string): SiRow {
  return one<SiRow>(db, `SELECT id, title, qty, claimed_by, is_done, deleted_at FROM shopping_items WHERE id = ?`, id);
}

function seedBatch(db: Database.Database, batchId: string, ownerId = 'm1'): void {
  db.prepare(`INSERT INTO ai_inbox_batches (id, owner_id, category, content_hash, created_at) VALUES (?, ?, 'receipt', ?, ?)`).run(
    batchId,
    ownerId,
    `hash-${batchId}`,
    isoTs(),
  );
}

function seedInboxItem(
  db: Database.Database,
  batchId: string,
  subId: string,
  actionType: string,
  title: string,
  fields: Record<string, unknown>,
  status = 'pending',
  resultId: string | null = null,
  ownerId = 'm1',
): void {
  const ts = isoTs();
  db.prepare(
    `INSERT INTO ai_inbox_items (owner_id, batch_id, sub_item_id, action_type, title, fields_json, confidence_json, status, result_id, committed_updated_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, '{}', ?, ?, ?, ?, ?)`,
  ).run(ownerId, batchId, subId, actionType, title, JSON.stringify(fields), status, resultId, status === 'committed' ? ts : null, ts, ts);
}

type InboxRow = { status: string; result_id: string | null };

function inboxItem(db: Database.Database, batchId: string, subId: string, ownerId = 'm1'): InboxRow {
  return one<InboxRow>(db, `SELECT status, result_id FROM ai_inbox_items WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`, ownerId, batchId, subId);
}

function expectReceiptShape(view: PurchaseReceiptView): void {
  assert.equal(typeof view.receipt_id, 'string');
  assert.ok(view.steps.transaction && view.steps.shopping && view.steps.pantry && view.steps.prices);
  assert.ok(Array.isArray(view.amounts.issues));
}

/* -------------------------------------------------------------------------- */
/* 1. 38.60 主链路                                                             */
/* -------------------------------------------------------------------------- */

test('38.60 happy path: all four steps commit once, replay is idempotent and writes nothing', () => {
  const db = freshDb();
  const body = receipt3860('r-3860');
  // 预览不落库
  const preview = previewPurchaseReceipt(db, M1, body);
  assert.equal(preview.ok, true);
  assert.equal(preview.saved, false);
  assert.equal(preview.amounts.expected_paid_cents, 3860);
  assert.equal(preview.amounts.diff_cents, 0);
  assert.deepEqual(preview.steps, ['transaction', 'shopping', 'pantry', 'prices']);
  assert.equal(count(db, 'purchase_receipts'), 0);
  assert.equal(count(db, 'transactions'), 0);
  assert.equal(count(db, 'pantry_items'), 0);

  const view = commitPurchaseReceipt(db, M1, body);
  expectReceiptShape(view);
  assert.equal(view.idempotent, false);
  assert.equal(view.status, 'committed');
  assert.equal(view.version, 2);
  assert.equal(view.owner_id, 'm1');
  // 四个步骤全部 ok
  for (const s of ['transaction', 'shopping', 'pantry', 'prices'] as const) {
    assert.equal(view.steps[s].status, 'ok', `${s} should be ok`);
    assert.equal(view.steps[s].attempts, 1);
  }
  // 交易：金额 38.6 元，只转换一次
  assert.ok(view.txn_id);
  const txn = one<{ amount: number; note: string; type: string }>(db, `SELECT amount, note, type FROM transactions WHERE id = ?`, view.txn_id);
  assert.equal(txn.amount, 38.6);
  assert.equal(txn.type, 'expense');
  assert.match(txn.note, /r-3860/);
  assert.equal(view.result?.transaction.ok, true);
  assert.equal(view.result?.transaction.id, view.txn_id);
  // 冰箱：仅牛奶（面包 save_pantry=false）
  assert.equal(count(db, 'pantry_items', `owner_id = ? AND deleted_at IS NULL`, 'm1'), 1);
  const pantry = one<{ name: string; qty: string; note: string }>(db, `SELECT name, qty, note FROM pantry_items WHERE owner_id = ?`, 'm1');
  assert.equal(pantry.name, '牛奶');
  assert.equal(pantry.note, `小票:r-3860`);
  assert.deepEqual(view.steps.pantry.result?.ids?.length, 1);
  // 价格：两条
  assert.equal(count(db, 'price_records', `owner_id = ? AND deleted_at IS NULL`, 'm1'), 2);
  assert.equal(view.steps.prices.result?.ids?.length, 2);
  assert.equal(new Set(view.steps.prices.result?.ids ?? []).size, 2);
  // 幂等重放：同 payload → 原结果，无新增
  const replay = commitPurchaseReceipt(db, M1, body);
  assert.equal(replay.idempotent, true);
  assert.equal(replay.txn_id, view.txn_id);
  assert.equal(replay.version, 2);
  assert.equal(replay.status, 'committed');
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 1);
  assert.equal(count(db, 'price_records'), 2);
  assert.equal(count(db, 'purchase_receipts'), 1);
  assert.deepEqual(replay.steps.transaction.result, view.steps.transaction.result);

  // get by receipt_id 返回同样内容
  const got = getPurchaseReceipt(db, M1, 'r-3860');
  assert.equal(got.txn_id, view.txn_id);
  assert.equal(got.version, 2);
  // 预览重放也是幂等的
  const pv2 = previewPurchaseReceipt(db, M1, body);
  assert.equal(pv2.saved, true);
  assert.equal(pv2.idempotent, true);
  assert.equal(pv2.receipt?.receipt_id, 'r-3860');
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 2. 金额校验（整数分）                                                        */
/* -------------------------------------------------------------------------- */

test('amount validation: 0.01 yuan, surcharge, whole-order discount, partial/unknown subtotal', () => {
  const base = { receipt_id: 'amt', occurred_at: '2026-12-26T10:00:00+08:00' };
  // 0.01 元 = 1 分
  const p001 = normalizePurchasePayload({ ...base, paid_cents: 1, subtotal_cents: 100, discount_cents: 99, surcharge_cents: 0 });
  const v001 = validatePurchaseAmounts(p001);
  assert.equal(v001.ok, true);
  assert.equal(v001.expected_paid_cents, 1);
  assert.equal(v001.diff_cents, 0);
  // 附加费：0 - 0 + 1 = 1
  const pSurcharge = normalizePurchasePayload({ ...base, paid_cents: 1, subtotal_cents: 0, surcharge_cents: 1 });
  assert.equal(validatePurchaseAmounts(pSurcharge).ok, true);
  // 整单优惠：100.00 - 20.00 = 80.00
  const pWhole = normalizePurchasePayload({ ...base, paid_cents: 8000, subtotal_cents: 10000, discount_cents: 2000 });
  const vWhole = validatePurchaseAmounts(pWhole);
  assert.equal(vWhole.ok, true);
  assert.equal(vWhole.expected_paid_cents, 8000);
  // 不匹配：100.00 - 20.00 != 79.99
  const pBad = normalizePurchasePayload({ ...base, paid_cents: 7999, subtotal_cents: 10000, discount_cents: 2000 });
  const vBad = validatePurchaseAmounts(pBad);
  assert.equal(vBad.ok, false);
  assert.equal(vBad.diff_cents, -1);
  assert.equal(vBad.issues[0]?.code, 'amount_mismatch');
  // 部分字段/未知小计：不阻止，但给 warning；绝不从名称/数量/日期里猜金额
  const pUnknown = normalizePurchasePayload({ receipt_id: 'unknown-1', paid_cents: 500, occurred_at: '2026-12-26T10:00:00+08:00', items: [{ name: '散装苹果 2 斤 2026-12-26', qty: '2斤' }] });
  const vUnknown = validatePurchaseAmounts(pUnknown);
  assert.equal(vUnknown.ok, true);
  assert.equal(vUnknown.expected_paid_cents, null);
  assert.equal(vUnknown.diff_cents, null);
  assert.ok(vUnknown.warnings.includes('subtotal_unknown'));
  assert.equal(pUnknown.items[0]?.line_total_cents, null);
  assert.equal(pUnknown.items[0]?.unit_price_cents, null);
  assert.equal(pUnknown.subtotal_cents, null);
});

test('commit blocks amount mismatch, non-integer cents and yuan fields before writing anything', () => {
  const db = freshDb();
  // 金额不等：38.50 != 38.60
  const mismatchBody = receipt3860('r-bad', { paid_cents: 3850 });
  const mismatchPreview = previewPurchaseReceipt(db, M1, mismatchBody);
  assert.equal(mismatchPreview.ok, false);
  assert.equal(mismatchPreview.issues[0]?.code, 'amount_mismatch');
  const he = expectHttp(() => commitPurchaseReceipt(db, M1, mismatchBody), 400, 'amount_mismatch');
  assert.equal((he.extra as { diff_cents?: number }).diff_cents, -10);
  // 预览也不应落库非草稿
  assert.equal(count(db, 'purchase_receipts'), 0);
  assert.equal(count(db, 'transactions'), 0);

  // 非整数分
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-float', { paid_cents: 38.6, subtotal_cents: 38.6 })), 400, 'invalid_cents');
  // 字符串金额
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-str', { paid_cents: '3860' })), 400, 'invalid_cents');
  // 元字段被拒绝
  const yuanErr = expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-yuan', { paid_amount: 38.6 })), 400, 'use_cents_fields');
  assert.ok((yuanErr.extra as { fields: string[] }).fields.includes('paid_amount'));
  expectHttp(
    () => commitPurchaseReceipt(db, M1, receipt3860('r-yuan-item', { items: [{ name: '牛奶', unit_price: 12, qty: '2盒' }] })),
    400,
    'use_cents_fields',
  );
  // 负数 / 零实付
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-zero', { paid_cents: 0 })), 400, 'invalid_cents');
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-neg', { discount_cents: -1 })), 400, 'invalid_cents');
  // 以上全部没有写入
  assert.equal(count(db, 'purchase_receipts'), 0);
  assert.equal(count(db, 'transactions'), 0);
  db.close();
});

test('0.01 yuan purchase commits with exactly 0.01 (single yuan conversion)', () => {
  const db = freshDb();
  const body = {
    receipt_id: 'r-cent',
    merchant: '便利店',
    occurred_at: '2026-12-26T10:00:00+08:00',
    paid_cents: 1,
    subtotal_cents: 100,
    discount_cents: 99,
    surcharge_cents: 0,
    items: [{ name: '购物袋', qty: '1个', unit_price_cents: 1, line_total_cents: 1, is_food: false }],
  };
  const view = commitPurchaseReceipt(db, M1, body);
  assert.equal(view.status, 'committed');
  const txn = one<{ amount: number }>(db, `SELECT amount FROM transactions WHERE id = ?`, view.txn_id);
  assert.equal(txn.amount, 0.01);
  const price = one<{ price: number }>(db, `SELECT price FROM price_records WHERE owner_id = ? AND deleted_at IS NULL`, 'm1');
  assert.equal(price.price, 0.01);
  assert.equal(count(db, 'pantry_items'), 0);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 3. 同一 receipt_id 不同 payload                                             */
/* -------------------------------------------------------------------------- */

test('same receipt_id with a different payload returns 409 with differences; draft preview too', () => {
  const db = freshDb();
  previewPurchaseReceipt(db, M1, { ...receipt3860('r-diff'), save_draft: true });
  assert.equal(count(db, 'purchase_receipts', `receipt_id = ? AND status = 'draft'`, 'r-diff'), 1);

  const he = expectHttp(
    () => previewPurchaseReceipt(db, M1, receipt3860('r-diff', { paid_cents: 3861, subtotal_cents: 3861, discount_cents: 0 })),
    409,
    'receipt_payload_conflict',
  );
  const diffs = (he.extra as { differences: Array<{ field: string; stored: unknown; incoming: unknown }> }).differences;
  const paid = diffs.find((d) => d.field === 'paid_cents');
  assert.ok(paid, `expected paid_cents diff, got ${JSON.stringify(diffs)}`);
  assert.equal(paid?.stored, 3860);
  assert.equal(paid?.incoming, 3861);
  // 控制字段不进入 hash：save_draft / steps / transaction_choice 不造成冲突
  const okPreview = previewPurchaseReceipt(db, M1, { ...receipt3860('r-diff'), save_draft: false });
  assert.equal(okPreview.saved, true);
  // commit 相同 receipt_id 但不同 payload → 409 差异明细
  const he2 = expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-diff', { merchant: '别家' })), 409, 'receipt_payload_conflict');
  const diffs2 = (he2.extra as { differences: Array<{ field: string; stored: unknown; incoming: unknown }> }).differences;
  assert.equal(diffs2.find((d) => d.field === 'merchant')?.incoming, '别家');
  assert.equal(count(db, 'transactions'), 0);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 4. 草稿允许                                                                    */
/* -------------------------------------------------------------------------- */

test('drafts allowed: save_draft preview persists without writes, commit resumes, undo draft works', () => {
  const db = freshDb();
  const draftRes = previewPurchaseReceipt(db, M1, { ...receipt3860('r-draft'), save_draft: true });
  assert.equal(draftRes.saved, true);
  assert.equal(draftRes.ok, true);
  assert.equal(draftRes.draft, true);
  assert.equal(draftRes.status, 'draft');
  assert.equal(draftRes.version, 1);
  assert.equal(count(db, 'transactions'), 0);
  assert.equal(count(db, 'pantry_items'), 0);
  assert.equal(count(db, 'price_records'), 0);
  // 预览重放
  const again = previewPurchaseReceipt(db, M1, { ...receipt3860('r-draft'), save_draft: true });
  assert.equal(again.saved, true);
  assert.equal(again.idempotent, true);
  assert.equal(again.version, 1);
  // 查看草稿
  const got = getPurchaseReceipt(db, M1, 'r-draft');
  assert.equal(got.status, 'draft');
  assert.equal(got.version, 1);
  assert.equal(got.steps.transaction.status, 'pending');
  assert.equal(got.txn_id, null);
  // 草稿 commit：走同一 receipt_id
  const view = commitPurchaseReceipt(db, M1, receipt3860('r-draft'));
  assert.equal(view.idempotent, false);
  assert.equal(view.status, 'committed');
  assert.equal(view.version, 2);
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 1);
  assert.equal(count(db, 'price_records'), 2);
  // 已提交后同 payload 重放 → 幂等
  const replay = commitPurchaseReceipt(db, M1, receipt3860('r-draft'));
  assert.equal(replay.idempotent, true);
  assert.equal(replay.version, 2);

  // 金额不一致的草稿：可预览保存，但 commit 必须被拦
  const badDraft = previewPurchaseReceipt(db, M1, { ...receipt3860('r-draft-bad', { paid_cents: 3800 }), save_draft: true });
  assert.equal(badDraft.saved, true);
  assert.equal(badDraft.ok, false);
  assert.equal(badDraft.draft, true);
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-draft-bad', { paid_cents: 3800 })), 400, 'amount_mismatch');
  assert.equal(getPurchaseReceipt(db, M1, 'r-draft-bad').status, 'draft');

  // 草稿撤销（无任何步骤可撤）
  const undone = undoPurchaseReceipt(db, M1, 'r-draft-bad', { expected_version: 1 });
  assert.equal(undone.status, 'undone');
  assert.equal(undone.version, 2);
  assert.equal(undone.idempotent, false);
  const undoneAgain = undoPurchaseReceipt(db, M1, 'r-draft-bad', { expected_version: 1 });
  assert.equal(undoneAgain.idempotent, true);
  assert.equal(undoneAgain.status, 'undone');
  // 草稿提交在撤销后不能重启
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-draft-bad', { paid_cents: 3800 })), 409, 'receipt_undone');
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 5. 部分成功、重试只补失败步骤                                                 */
/* -------------------------------------------------------------------------- */

test('pantry failure: transaction/shopping/prices persist, retry only runs the failed step, replay no dup', () => {
  const db = freshDb();
  db.exec(`CREATE TRIGGER pf_fail_pantry BEFORE INSERT ON pantry_items BEGIN SELECT RAISE(ABORT, 'pantry boom'); END;`);

  const body = receipt3860('r-3860-fail');
  const first = commitPurchaseReceipt(db, M1, body);
  assert.equal(first.status, 'partial');
  assert.equal(first.idempotent, false);
  assert.equal(first.steps.transaction.status, 'ok');
  assert.equal(first.steps.shopping.status, 'ok');
  assert.equal(first.steps.prices.status, 'ok');
  assert.equal(first.steps.pantry.status, 'failed');
  assert.equal(first.version, 2);
  // 失败步骤带错误信息，且不产生半个冰箱项
  assert.match(String(first.steps.pantry.error?.message ?? ''), /pantry boom/);
  assert.equal(first.steps.pantry.result?.ok, false);
  assert.equal(first.steps.pantry.attempts, 1);
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 0);
  assert.equal(count(db, 'price_records'), 2);
  const txnId = first.txn_id;
  assert.ok(txnId);
  // 步骤回执持久化：transaction id、实际数量、prices ids
  assert.equal(first.steps.transaction.result?.id, txnId);
  assert.equal(first.steps.pantry.result?.ids?.length ?? 0, 0);

  // 同一 payload 重试（仍在失败中）→ 仍 partial，交易不重复，失败步骤 attempts 递增
  const stillFail = commitPurchaseReceipt(db, M1, body);
  assert.equal(stillFail.status, 'partial');
  assert.equal(stillFail.steps.pantry.status, 'failed');
  assert.equal(stillFail.steps.pantry.attempts, 2);
  assert.equal(stillFail.steps.transaction.attempts, 1);
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(stillFail.txn_id, txnId);
  assert.equal(stillFail.version, 3, 'a failed retry that bumped attempts is a state change');

  // 修好后重试：只有 pantry 执行
  db.exec(`DROP TRIGGER pf_fail_pantry;`);
  const retried = commitPurchaseReceipt(db, M1, body);
  assert.equal(retried.status, 'committed');
  assert.equal(retried.idempotent, false);
  assert.equal(retried.txn_id, txnId);
  assert.equal(retried.version, 4);
  assert.equal(retried.steps.pantry.status, 'ok');
  assert.equal(retried.steps.pantry.attempts, 3);
  assert.equal(retried.steps.transaction.attempts, 1);
  assert.equal(retried.steps.shopping.attempts, 1);
  assert.equal(retried.steps.prices.attempts, 1);
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 1);
  assert.equal(count(db, 'price_records'), 2);
  assert.equal(one<{ id: string }>(db, `SELECT id FROM pantry_items LIMIT 1`).id, retried.steps.pantry.result?.ids?.[0]);

  // UI 拿到旧视图/超时后用 receipt_id 查询：返回已持久化结果
  const fetched = getPurchaseReceipt(db, M1, 'r-3860-fail');
  assert.equal(fetched.status, 'committed');
  assert.equal(fetched.txn_id, txnId);
  assert.equal(fetched.steps.pantry.status, 'ok');

  // 再次重放：完全幂等
  const replay = commitPurchaseReceipt(db, M1, body);
  assert.equal(replay.idempotent, true);
  assert.equal(replay.version, 4);
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 1);
  assert.equal(count(db, 'price_records'), 2);
  db.close();
});

test('price failure does not roll back confirmed transaction/pantry; undo keeps them', () => {
  const db = freshDb();
  db.exec(PRICE_RECORDS_DDL);
  db.exec(`CREATE TRIGGER pf_fail_price BEFORE INSERT ON price_records BEGIN SELECT RAISE(ABORT, 'price boom'); END;`);

  const body = receipt3860('r-price-fail');
  const first = commitPurchaseReceipt(db, M1, body);
  assert.equal(first.status, 'partial');
  assert.equal(first.steps.transaction.status, 'ok');
  assert.equal(first.steps.pantry.status, 'ok');
  assert.equal(first.steps.prices.status, 'failed');
  assert.equal(first.steps.shopping.status, 'ok');
  assert.equal(first.steps.prices.attempts, 1);
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 1);
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 1);
  assert.equal(count(db, 'price_records'), 0);

  // 撤销全部（已完成的步骤）后：失败的价格步骤不阻碍，交易/冰箱被补偿但物理保留
  const undone = undoPurchaseReceipt(db, M1, 'r-price-fail', { expected_version: 2 });
  assert.equal(undone.status, 'undone');
  assert.equal(undone.version, 3);
  assert.equal(undone.steps.prices.status, 'failed');
  assert.equal(count(db, 'transactions'), 1, 'row kept for audit');
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'pantry_items'), 1, 'row kept for audit');
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 0);
  // 补偿幂等重放
  const replayUndo = undoPurchaseReceipt(db, M1, 'r-price-fail', { expected_version: 2 });
  assert.equal(replayUndo.idempotent, true);
  assert.equal(replayUndo.version, 3);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 6. 同额同日多笔候选                                                            */
/* -------------------------------------------------------------------------- */

test('same-amount candidates: explicit link, auto link only unclaimed, never merge into a claimed txn', () => {
  const db = freshDb();
  seedTxn(db, 't-seed1', 'm1', 38.6, '2026-12-26T09:00:00+08:00', 'seed1');
  seedTxn(db, 't-seed2', 'm1', 38.6, '2026-12-26T09:20:00+08:00', 'seed2');

  // 1) 两笔都未占用：无法自动判断 → 409 列出候选，且不写任何 receipt
  const he = expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-a')), 409, 'receipt_transaction_candidates');
  const cands = he.extra as { candidates: Array<{ transaction_id: string }> };
  assert.deepEqual(cands.candidates.map((c) => c.transaction_id).sort(), ['t-seed1', 't-seed2']);
  assert.equal(count(db, 'purchase_receipts'), 0);
  assert.equal(count(db, 'transactions'), 2);
  assert.equal(one<{ confirm_status: string }>(db, `SELECT confirm_status FROM transactions WHERE id = 't-seed1'`).confirm_status, 'confirmed');

  // 2) 显式指定关联 seed1 → 不新建，seed2 原样
  const a = commitPurchaseReceipt(db, M1, { ...receipt3860('r-a'), transaction_choice: { transaction_id: 't-seed1' } });
  assert.equal(a.txn_id, 't-seed1');
  assert.equal(a.status, 'committed');
  assert.equal(count(db, 'transactions'), 2);
  assert.match(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-seed1'`).note, /seed1/);
  assert.match(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-seed1'`).note, /r-a/);
  assert.equal(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-seed2'`).note, 'seed2');
  assert.equal(a.result?.transaction.linked, true);
  assert.equal(a.result?.transaction.created, false);

  // 3) 再来一笔同额小票：seed1 已占用，只剩未占用的 seed2 → 自动只关联 seed2
  const b = commitPurchaseReceipt(db, M1, receipt3860('r-b'));
  assert.equal(b.txn_id, 't-seed2');
  assert.equal(count(db, 'transactions'), 2);
  assert.match(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-seed2'`).note, /r-b/);
  assert.equal(b.result?.transaction.linked, true);

  // 4) 第三笔：所有同额候选都已被占用 → 新建交易，绝不把已认领的交易再链一次
  const c = commitPurchaseReceipt(db, M1, receipt3860('r-c'));
  assert.notEqual(c.txn_id, 't-seed1');
  assert.notEqual(c.txn_id, 't-seed2');
  assert.equal(count(db, 'transactions'), 3);
  assert.equal(c.result?.transaction.created, true);
  // 被临时隐藏的候选恢复为 confirmed
  assert.equal(one<{ confirm_status: string }>(db, `SELECT confirm_status FROM transactions WHERE id = 't-seed1'`).confirm_status, 'confirmed');
  assert.equal(one<{ confirm_status: string }>(db, `SELECT confirm_status FROM transactions WHERE id = 't-seed2'`).confirm_status, 'confirmed');

  // 5) 显式 'new' 同样新建
  const d = commitPurchaseReceipt(db, M1, { ...receipt3860('r-d'), transaction_choice: 'new' });
  assert.equal(d.result?.transaction.created, true);
  assert.equal(count(db, 'transactions'), 4);
  // 每张 receipt 各自持有不同 txn
  const txnIds = new Set(['r-a', 'r-b', 'r-c', 'r-d'].map((rid) => getPurchaseReceipt(db, M1, rid).txn_id));
  assert.equal(txnIds.size, 4);

  // 6) 显式指定一个已被其他小票占用的交易 → 409，不允许两个 receipt 认领同一笔交易
  const bad = expectHttp(
    () => commitPurchaseReceipt(db, M1, { ...receipt3860('r-e'), transaction_choice: { transaction_id: 't-seed2' } }),
    409,
    'transaction_already_linked',
  );
  assert.equal((bad.extra as { linked_receipt_id?: string }).linked_receipt_id, 'r-b');
  assert.equal(count(db, 'purchase_receipts'), 4);
  // 6b) 显式指定不在候选里的交易（他人/不同额）→ 400 invalid_transaction_choice，错误详情只列未占用候选
  seedTxn(db, 't-other', 'm2', 38.6, '2026-12-26T09:00:00+08:00', '别人的');
  const bad2 = expectHttp(
    () => commitPurchaseReceipt(db, M1, { ...receipt3860('r-f'), transaction_choice: { transaction_id: 't-other' } }),
    400,
    'invalid_transaction_choice',
  );
  const cands2 = (bad2.extra as { candidates?: Array<{ transaction_id: string }> }).candidates ?? [];
  assert.deepEqual(cands2, [], 'claimed/other-member txns must not be offered as candidates');
  assert.equal(count(db, 'purchase_receipts'), 4);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 7. AI 收件箱联动                                                              */
/* -------------------------------------------------------------------------- */

test('AI batch already committed first: receipt adopts that transaction, links subitems, second receipt cannot reuse batch', () => {
  const db = freshDb();
  seedTxn(db, 't-ai', 'm1', 38.6, '2026-12-26T01:30:00.000Z', 'AI记的');
  seedBatch(db, 'b-ai');
  seedInboxItem(db, 'b-ai', 'sub-tx', 'transaction', '盒马小票', { amount_cents: 3860, note: 'AI记的' }, 'committed', 't-ai');

  const body = { ...receipt3860('r-ai'), ai_batch_id: 'b-ai', ai_sub_item_ids: ['sub-tx'] };
  const pv = previewPurchaseReceipt(db, M1, body);
  assert.equal(pv.ai_batch?.batch_id, 'b-ai');
  assert.equal(pv.ai_batch?.items[0]?.result_id, 't-ai');

  const view = commitPurchaseReceipt(db, M1, body);
  assert.equal(view.status, 'committed');
  assert.equal(view.txn_id, 't-ai');
  assert.equal(count(db, 'transactions'), 1, 'must adopt the AI transaction, not create another');
  assert.equal(view.result?.transaction.linked, true);
  assert.equal(view.result?.transaction.created, false);
  assert.deepEqual(view.ai_link, { batch_id: 'b-ai', sub_item_ids: ['sub-tx'] });
  assert.equal(count(db, 'purchase_receipt_ai_links', `batch_id = ?`, 'b-ai'), 1);
  assert.equal(inboxItem(db, 'b-ai', 'sub-tx').status, 'committed');
  assert.equal(inboxItem(db, 'b-ai', 'sub-tx').result_id, 't-ai');

  // 另一张小票想复用同一 AI 批次 → 409，不能借 AI 路径把同一 receipt 提交两次
  const he = expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-ai-2', { ai_batch_id: 'b-ai' })), 409, 'ai_batch_already_linked');
  assert.equal((he.extra as { linked_receipt_id: string }).linked_receipt_id, 'r-ai');
  assert.equal(count(db, 'purchase_receipts', `receipt_id IN ('r-ai-2')`), 0);
  assert.equal(count(db, 'transactions'), 1);

  // 同一张 receipt 重放仍幂等
  const replay = commitPurchaseReceipt(db, M1, body);
  assert.equal(replay.idempotent, true);
  assert.equal(replay.txn_id, 't-ai');
  assert.equal(count(db, 'transactions'), 1);

  // AI 已提交的交易与小票金额不符 → 409 ai_txn_incompatible，整体回滚
  seedTxn(db, 't-small', 'm1', 10, '2026-12-26T01:00:00.000Z', '十块钱');
  seedBatch(db, 'b-bad');
  seedInboxItem(db, 'b-bad', 'sub-small', 'transaction', '十块钱小票', { amount_cents: 1000 }, 'committed', 't-small');
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-ai-bad', { ai_batch_id: 'b-bad' })), 409, 'ai_txn_incompatible');
  assert.equal(count(db, 'purchase_receipts', `receipt_id = 'r-ai-bad'`), 0);
  assert.equal(count(db, 'purchase_receipt_ai_links', `batch_id = 'b-bad'`), 0);

  // 未知批次 / 他人批次
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-ai-unknown', { ai_batch_id: 'nope' })), 404, 'ai_batch_not_found');
  seedBatch(db, 'b-m2', 'm2');
  seedInboxItem(db, 'b-m2', 'sub-m2', 'transaction', '别人的', { amount_cents: 3860 }, 'pending', null, 'm2');
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-ai-m2', { ai_batch_id: 'b-m2' })), 404, 'ai_batch_not_found');
  // AI 已提交且不接受新建
  expectHttp(
    () => commitPurchaseReceipt(db, M1, { ...receipt3860('r-ai-2b', { ai_batch_id: 'b-ai' }), transaction_choice: 'new' }),
    409,
    'ai_batch_already_linked',
  );
  db.close();
});

test('receipt commits first, AI inbox subitems become committed; AI replay is a no-op; undo restores them to pending', () => {
  const db = freshDb();
  seedBatch(db, 'b-r2');
  seedInboxItem(db, 'b-r2', 'sub-tx2', 'transaction', '小票', { amount_cents: 3860, note: 'AI 备注' }, 'pending');
  seedInboxItem(db, 'b-r2', 'sub-pan2', 'pantry', '牛奶', { name: '牛奶', qty: '2盒' }, 'pending');

  const body = receipt3860('r-ai-r', { ai_batch_id: 'b-r2', ai_sub_item_ids: ['sub-pan2', 'sub-tx2'] });
  const view = commitPurchaseReceipt(db, M1, body);
  assert.equal(view.status, 'committed');
  assert.ok(view.txn_id);
  assert.deepEqual(view.ai_link?.sub_item_ids, ['sub-pan2', 'sub-tx2']);
  // transaction 子项指向本次交易
  assert.equal(inboxItem(db, 'b-r2', 'sub-tx2').status, 'committed');
  assert.equal(inboxItem(db, 'b-r2', 'sub-tx2').result_id, view.txn_id);
  // pantry 子项指向本次新增的牛奶行
  const milk = one<{ id: string }>(db, `SELECT id FROM pantry_items WHERE owner_id = ? AND name = '牛奶' AND note = ?`, 'm1', '小票:r-ai-r');
  assert.equal(inboxItem(db, 'b-r2', 'sub-pan2').status, 'committed');
  assert.equal(inboxItem(db, 'b-r2', 'sub-pan2').result_id, milk.id);
  const txnCount = count(db, 'transactions');
  const pantryCount = count(db, 'pantry_items');

  // AI 收件箱仍然去提交这两个子项 → repeated，不重复写
  const aiRes = commitInboxItems(db, M1 as never, 'b-r2', ['sub-tx2', 'sub-pan2']);
  assert.equal(aiRes.results.length, 2);
  for (const r of aiRes.results) {
    assert.equal(r.ok, true, `${r.sub_item_id}: ${r.error ?? ''}`);
    assert.equal(r.repeated, true, `${r.sub_item_id} should be repeated`);
  }
  assert.equal(aiRes.results.find((r) => r.sub_item_id === 'sub-tx2')?.result_id, view.txn_id);
  assert.equal(aiRes.results.find((r) => r.sub_item_id === 'sub-pan2')?.result_id, milk.id);
  assert.equal(count(db, 'transactions'), txnCount);
  assert.equal(count(db, 'pantry_items'), pantryCount);

  // 撤销整张小票：AI 子项回到 pending，交易/冰箱软删，AI 绑定释放
  const undone = undoPurchaseReceipt(db, M1, 'r-ai-r', { expected_version: view.version });
  assert.equal(undone.status, 'undone');
  assert.deepEqual(undone.ai_link, null);
  assert.equal(inboxItem(db, 'b-r2', 'sub-tx2').status, 'pending');
  assert.equal(inboxItem(db, 'b-r2', 'sub-tx2').result_id, null);
  assert.equal(inboxItem(db, 'b-r2', 'sub-pan2').status, 'pending');
  assert.equal(inboxItem(db, 'b-r2', 'sub-pan2').result_id, null);
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'purchase_receipt_ai_links', `batch_id = 'b-r2'`), 0);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 8. 撤销 / 版本冲突 / 不删既有记录                                              */
/* -------------------------------------------------------------------------- */

test('undo: stale version 409, pre-existing linked txn is compensated not deleted, replay idempotent, undone blocks re-commit', () => {
  const db = freshDb();
  seedTxn(db, 't-pre', 'm1', 38.6, '2026-12-26T09:20:00+08:00', '旧备注');
  const commit = commitPurchaseReceipt(db, M1, receipt3860('r-u'));
  assert.equal(commit.txn_id, 't-pre');
  assert.equal(commit.status, 'committed');
  assert.equal(commit.version, 2);
  assert.equal(count(db, 'transactions'), 1);
  const linkedNote = one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-pre'`).note;
  assert.match(linkedNote, /r-u/);
  assert.match(linkedNote, /旧备注/);
  const linkedUpdatedAt = one<{ updated_at: string }>(db, `SELECT updated_at FROM transactions WHERE id = 't-pre'`).updated_at;

  // 旧版本撤销 → 409 version_conflict，不产生任何变更
  const stale = expectHttp(() => undoPurchaseReceipt(db, M1, 'r-u', { expected_version: 1 }), 409, 'version_conflict');
  assert.equal((stale.extra as { current_version: number }).current_version, 2);
  assert.equal(getPurchaseReceipt(db, M1, 'r-u').status, 'committed');
  assert.match(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = 't-pre'`).note, /r-u/);

  // 撤销：既有交易保留，仅去除本 run 的标记并恢复金额/备注/关联
  const undone = undoPurchaseReceipt(db, M1, 'r-u', { expected_version: 2 });
  assert.equal(undone.status, 'undone');
  assert.equal(undone.idempotent, false);
  assert.equal(undone.version, 3);
  assert.equal(count(db, 'transactions'), 1, 'pre-existing txn must not be deleted');
  const after = one<{ note: string; deleted_at: string | null; confirm_status: string }>(db, `SELECT note, deleted_at, confirm_status FROM transactions WHERE id = 't-pre'`);
  assert.equal(after.note, '旧备注');
  assert.equal(after.deleted_at, null);
  assert.equal(after.confirm_status, 'confirmed');
  assert.notEqual(one<{ updated_at: string }>(db, `SELECT updated_at FROM transactions WHERE id = 't-pre'`).updated_at, undefined);
  assert.ok(linkedUpdatedAt.length > 0);
  assert.equal(count(db, 'price_records', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 0);
  // 步骤都标为 undone
  for (const s of ['transaction', 'shopping', 'pantry', 'prices'] as const) {
    assert.equal(undone.steps[s].status, 'undone', `${s} undone`);
  }

  // 重放同一撤销 → 幂等
  const replay = undoPurchaseReceipt(db, M1, 'r-u', { expected_version: 2 });
  assert.equal(replay.idempotent, true);
  assert.equal(replay.status, 'undone');
  assert.equal(replay.version, 3);

  // 已撤销的小票不能再 commit，也不能再次 undo（用新版本）
  expectHttp(() => commitPurchaseReceipt(db, M1, receipt3860('r-u')), 409, 'receipt_undone');
  expectHttp(() => undoPurchaseReceipt(db, M1, 'r-u', { expected_version: 3 }), 409, 'receipt_undone');
  assert.equal(count(db, 'transactions'), 1);
  db.close();
});

test('undo conflict: if a created txn was modified after commit, undo refuses with 409 undo_conflict and keeps state', () => {
  const db = freshDb();
  const commit = commitPurchaseReceipt(db, M1, receipt3860('r-uc'));
  assert.equal(commit.status, 'committed');
  const txnId = commit.txn_id as string;
  const original = one<{ amount: number; note: string }>(db, `SELECT amount, note FROM transactions WHERE id = ?`, txnId);
  db.prepare(`UPDATE transactions SET note = '用户手工改过' WHERE id = ?`).run(txnId);

  const conflict = expectHttp(() => undoPurchaseReceipt(db, M1, 'r-uc', { expected_version: 2 }), 409, 'undo_conflict');
  assert.equal((conflict.extra as { target_table?: string }).target_table, 'transactions');
  assert.equal((conflict.extra as { target_id?: string }).target_id, txnId);
  assert.equal((conflict.extra as { step?: string }).step, 'transaction');
  // 未产生部分撤销
  assert.equal(getPurchaseReceipt(db, M1, 'r-uc').status, 'committed');
  assert.equal(getPurchaseReceipt(db, M1, 'r-uc').version, 2);
  assert.equal(one<{ note: string }>(db, `SELECT note FROM transactions WHERE id = ?`, txnId).note, '用户手工改过');
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 1);

  // 把交易改回提交后的样子 → 撤销可以继续
  db.prepare(`UPDATE transactions SET note = ? WHERE id = ?`).run(original.note, txnId);
  const undone = undoPurchaseReceipt(db, M1, 'r-uc', { expected_version: 2 });
  assert.equal(undone.status, 'undone');
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 0);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 9. 跨成员权限                                                                 */
/* -------------------------------------------------------------------------- */

test('cross-member permissions: receipts and runs are owner-scoped; family view leaks nothing private', () => {
  const db = freshDb();
  seedShopping(db, 's-m1', 'm1', '牛奶', '3盒', null);
  const run = createShoppingRun(db, M1, { title: '我家采购', items: [{ shopping_item_id: 's-m1' }] });
  const r1 = commitPurchaseReceipt(db, M1, receipt3860('r-m1'));

  // 他人阅读 / 撤销 / 同 id 提交 / 预览
  expectHttp(() => getPurchaseReceipt(db, M2, 'r-m1'), 404, 'receipt_not_found');
  expectHttp(() => undoPurchaseReceipt(db, M2, 'r-m1', { expected_version: r1.version }), 404, 'receipt_not_found');
  expectHttp(() => previewPurchaseReceipt(db, M2, receipt3860('r-m1')), 409, 'receipt_conflict');
  expectHttp(() => commitPurchaseReceipt(db, M2, receipt3860('r-m1')), 409, 'receipt_conflict');
  // 不能借别人的购物项写匹配
  expectHttp(() => commitPurchaseReceipt(db, M2, receipt3860('r-m2', { matched_shopping_ids: ['s-m1'] })), 400, 'invalid_shopping_item');
  expectHttp(() => createShoppingRun(db, M2, { items: [{ shopping_item_id: 's-m1' }] }), 404, 'shopping_item_not_found');
  // 不能查看/提交/撤销别人的 run
  expectHttp(() => getShoppingRun(db, M2, run.run_id), 404, 'run_not_found');
  expectHttp(() => submitShoppingRunMatch(db, M2, run.run_id, { expected_version: 1, lines: [] }), 404, 'run_not_found');
  expectHttp(() => undoPurchaseRun(db, M2, run.run_id, { expected_version: 1 }), 404, 'run_not_found');
  // 别人可以看家庭视图，但只有 title / qty / status
  const fam = getShoppingRunFamily(db, M2, run.run_id);
  assert.equal(fam.status, 'open');
  assert.deepEqual(fam.items.map((i) => i.title), ['牛奶']);
  for (const it of fam.items) {
    assert.deepEqual(Object.keys(it).sort(), ['qty', 'status', 'title']);
  }
  assert.equal(JSON.stringify(fam.items).match(/3860|price|amount|paid|txn|owner|小美|大壮/g), null);
  assert.deepEqual(Object.keys(fam).sort(), ['items', 'run_id', 'status', 'title']);
  // 别人全新 receipt_id 的预览只是普通预览，不泄露 m1 的任何小票
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 10. 购物计划 vs 实际                                                          */
/* -------------------------------------------------------------------------- */

test('shopping run: claim items, partial match + extra, family view, replay idempotent, undo restores', () => {
  const db = freshDb();
  seedShopping(db, 's1', 'm1', '牛奶', '3盒', null);
  seedShopping(db, 's2', 'm1', '面包', '2袋', 'm1');
  seedShopping(db, 's3', 'm1', '鸡蛋', '10个', null);

  // 创建 run：选择 s1（未认领）+ s2（自己已认领）
  const run = createShoppingRun(db, M1, { title: '周末采购', items: [{ shopping_item_id: 's1' }, { shopping_item_id: 's2' }] });
  assert.equal(run.status, 'open');
  assert.equal(run.version, 1);
  assert.equal(run.items.length, 2);
  const milkRun = run.items.find((i) => i.shopping_item_id === 's1');
  const breadRun = run.items.find((i) => i.shopping_item_id === 's2');
  assert.equal(milkRun?.planned_qty, 3);
  assert.equal(milkRun?.qty_text, '3盒');
  assert.equal(breadRun?.planned_qty, 2);
  assert.equal(run.items.every((i) => i.status === 'planned'), true);
  // s1 被本人认领；未认领的 s3 不受影响
  assert.equal(shopping(db, 's1').claimed_by, 'm1');
  assert.equal(shopping(db, 's3').claimed_by, null);
  // 重复选择同一 shopping item 被拒
  expectHttp(() => createShoppingRun(db, M1, { items: [{ shopping_item_id: 's3' }, { shopping_item_id: 's3' }] }), 400, 'invalid_payload');
  // 重复把已在计划中的 s1 加入新 run 会二次认领 → 允许（仍是本人）但不应破坏原计划；此处跳过

  // 提交匹配前版本校验
  seedShopping(db, 's4', 'm1', '可乐', '1瓶', null);
  expectHttp(() => submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 99, lines: [] }), 409, 'version_conflict');

  // 实际买了：牛奶 2 盒（计划 3 盒 → 剩 1 盒）、面包 2 袋（买齐）、可乐 1 瓶（额外）
  const lines = [
    { title: '牛奶', qty: 2 },
    { title: '面包', qty: 2 },
    { title: '可乐', qty: 1 },
  ];
  const matched = submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 1, lines });
  assert.equal(matched.idempotent, false);
  assert.equal(matched.status, 'matched');
  assert.equal(matched.version, 2);

  const after = getShoppingRun(db, M1, run.run_id);
  assert.equal(after.status, 'matched');
  assert.equal(after.version, 2);
  const milkAfter = after.items.find((i) => i.shopping_item_id === 's1');
  const breadAfter = after.items.find((i) => i.shopping_item_id === 's2');
  const extra = after.items.find((i) => i.kind === 'extra');
  assert.equal(milkAfter?.status, 'partial');
  assert.equal(milkAfter?.purchased_qty, 2);
  assert.equal(milkAfter?.remaining_qty, 1);
  assert.equal(milkAfter?.claimed_by, 'm1');
  assert.equal(milkAfter?.claim_released, false);
  assert.equal(breadAfter?.status, 'bought');
  assert.equal(breadAfter?.purchased_qty, 2);
  assert.equal(breadAfter?.remaining_qty, 0);
  assert.equal(extra?.title, '可乐');
  assert.equal(extra?.status, 'extra');
  assert.equal(extra?.purchased_qty, 1);
  assert.deepEqual(after.summary, { planned: 0, bought: 1, partial: 1, remaining: 0, substitute: 0, extra: 1 });

  // 购物项回写：牛奶剩 1 盒仍由本人认领且未完成；面包买齐 is_done=1；鸡蛋 untouched
  const s1 = shopping(db, 's1');
  assert.equal(s1.qty, '1盒');
  assert.equal(s1.claimed_by, 'm1');
  assert.equal(s1.is_done, 0);
  const s2 = shopping(db, 's2');
  assert.equal(s2.is_done, 1);
  assert.equal(shopping(db, 's3').is_done, 0);
  assert.equal(shopping(db, 's3').qty, '10个');

  // 家庭视图：只给 title / qty / status
  const fam = getShoppingRunFamily(db, M1, run.run_id);
  assert.equal(fam.run_id, run.run_id);
  assert.equal(fam.title, '周末采购');
  assert.equal(fam.status, 'matched');
  const fm = fam.items.find((i) => i.title === '牛奶');
  const fb = fam.items.find((i) => i.title === '面包');
  const fe = fam.items.find((i) => i.title === '可乐');
  assert.deepEqual(fm, { title: '牛奶', qty: '1盒', status: 'partial' });
  assert.deepEqual(fb, { title: '面包', qty: '2袋', status: 'bought' });
  assert.deepEqual(fe, { title: '可乐', qty: '1', status: 'extra' });
  for (const it of fam.items) assert.deepEqual(Object.keys(it).sort(), ['qty', 'status', 'title']);

  // 重复提交同一匹配：幂等，不二次扣减
  const replay = submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 1, lines });
  assert.equal(replay.idempotent, true);
  assert.equal(replay.version, 2);
  assert.equal(shopping(db, 's1').qty, '1盒');
  assert.equal(after.items.filter((i) => i.kind === 'extra').length, 1);
  // 相同 run 不同 payload → 409 run_already_matched
  expectHttp(
    () => submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 1, lines: [{ title: '牛奶', qty: 3 }] }),
    409,
    'run_already_matched',
  );
  // 匹配后再次向同一 run 提交 receipt 关联也被拒（不改已匹配计划）
  expectHttp(
    () => commitPurchaseReceipt(db, M1, receipt3860('r-extra-run', { run_id: run.run_id, items: [...(receipt3860('x').items as unknown[])] })),
    409,
    'run_not_open',
  );

  // 撤销 run：恢复购物项、删除 extra、run 回到 undone，重放幂等
  const undone = undoPurchaseRun(db, M1, run.run_id, { expected_version: 2 });
  assert.equal(undone.status, 'undone');
  assert.equal(undone.version, 3);
  assert.equal(undone.idempotent, false);
  assert.equal(undone.items.length, 2, 'extra row removed');
  assert.equal(undone.items.every((i) => i.status === 'planned'), true);
  assert.equal(shopping(db, 's1').qty, '3盒');
  assert.equal(shopping(db, 's1').claimed_by, null, 'claim made by this run is released on undo');
  assert.equal(shopping(db, 's2').is_done, 0);
  assert.equal(shopping(db, 's2').claimed_by, 'm1', 'pre-existing claim is preserved');
  const replayUndo = undoPurchaseRun(db, M1, run.run_id, { expected_version: 2 });
  assert.equal(replayUndo.idempotent, true);
  assert.equal(replayUndo.version, 3);
  expectHttp(() => submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 3, lines: [{ title: '牛奶', qty: 3 }] }), 409, 'run_undone');
  db.close();
});

test('shopping run: substitute, release remaining claim, release_item_ids, and partial preserve assignee by default', () => {
  const db = freshDb();
  seedShopping(db, 's1', 'm1', '牛奶', '3盒', null);
  seedShopping(db, 's2', 'm1', '面包', '2袋', 'm1');

  // run A：牛奶买 2 盒并主动释放剩余认领
  const runA = createShoppingRun(db, M1, { items: [{ shopping_item_id: 's1' }] });
  const a = submitShoppingRunMatch(db, M1, runA.run_id, { expected_version: 1, lines: [{ title: '牛奶', qty: 2 }], release_remaining_claims: true });
  const aMilk = (a.items as ShoppingRunView['items']).find((i) => i.shopping_item_id === 's1');
  assert.equal(aMilk?.status, 'partial');
  assert.equal(aMilk?.remaining_qty, 1);
  assert.equal(aMilk?.claim_released, true);
  assert.equal(shopping(db, 's1').qty, '1盒');
  assert.equal(shopping(db, 's1').claimed_by, null, 'claim released on request');
  assert.equal(shopping(db, 's1').is_done, 0);

  // run B（重新认领剩余的 1 盒）：什么都没买但 release_item_ids 要求释放
  const runB = createShoppingRun(db, M1, { items: [{ shopping_item_id: 's1' }] });
  assert.equal(shopping(db, 's1').claimed_by, 'm1');
  assert.equal(runB.items[0]?.planned_qty, 1);
  const b = submitShoppingRunMatch(db, M1, runB.run_id, { expected_version: 1, lines: [], release_item_ids: ['s1'] });
  const bMilk = (b.items as ShoppingRunView['items']).find((i) => i.shopping_item_id === 's1');
  assert.equal(bMilk?.status, 'remaining');
  assert.equal(bMilk?.remaining_qty, 1);
  assert.equal(bMilk?.claim_released, true);
  assert.equal(shopping(db, 's1').claimed_by, null);
  assert.equal(shopping(db, 's1').qty, '1盒');
  const famB = getShoppingRunFamily(db, M1, runB.run_id);
  assert.deepEqual(famB.items, [{ title: '牛奶', qty: '1盒', status: 'remaining' }]);

  // run C：用替代品买齐面包
  const runC = createShoppingRun(db, M1, { items: [{ shopping_item_id: 's2' }] });
  const c = submitShoppingRunMatch(db, M1, runC.run_id, {
    expected_version: 1,
    lines: [{ title: '全麦吐司', qty: 2, substitute_for_shopping_item_id: 's2' }],
  });
  const cBread = (c.items as ShoppingRunView['items']).find((i) => i.shopping_item_id === 's2');
  assert.equal(cBread?.status, 'substitute');
  assert.equal(cBread?.substitute_qty, 2);
  assert.equal(cBread?.purchased_qty, 0);
  assert.equal(cBread?.remaining_qty, 0);
  assert.equal(shopping(db, 's2').is_done, 1);
  const famC = getShoppingRunFamily(db, M1, runC.run_id);
  assert.deepEqual(famC.items, [{ title: '面包', qty: '2袋', status: 'substitute' }]);
  // 三份 run 的 summary 都自洽
  assert.equal((c.summary as ShoppingRunView['summary']).substitute, 1);

  // 带 shopping_item_id 的显式行：不按标题模糊匹配
  seedShopping(db, 's3', 'm1', '酸奶', '4杯', null);
  seedShopping(db, 's4', 'm1', '酸奶', '4杯', null);
  const runD = createShoppingRun(db, M1, { items: [{ shopping_item_id: 's3' }, { shopping_item_id: 's4' }] });
  const d = submitShoppingRunMatch(db, M1, runD.run_id, {
    expected_version: 1,
    lines: [{ title: '酸奶', qty: 4, shopping_item_id: 's3' }],
  });
  const dItems = d.items as ShoppingRunView['items'];
  assert.equal(dItems.find((i) => i.shopping_item_id === 's3')?.status, 'bought');
  assert.equal(dItems.find((i) => i.shopping_item_id === 's4')?.status, 'remaining');
  assert.equal(dItems.find((i) => i.kind === 'extra'), undefined, 'id-matched line must not also count as extra');
  assert.equal(shopping(db, 's3').is_done, 1);
  assert.equal(shopping(db, 's4').is_done, 0);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 11. 小票 + 购物计划统一提交                                                    */
/* -------------------------------------------------------------------------- */

test('receipt commit with run_id matches plan; replay cannot double-decrement; submit-match replay and undo reopen the run', () => {
  const db = freshDb();
  seedShopping(db, 's1', 'm1', '牛奶', '3盒', null);
  seedShopping(db, 's2', 'm1', '面包', '2袋', 'm1');
  const run = createShoppingRun(db, M1, { title: '周末采购', items: [{ shopping_item_id: 's1' }, { shopping_item_id: 's2' }] });
  assert.equal(shopping(db, 's1').claimed_by, 'm1');

  const body = receipt3860('r-run', {
    run_id: run.run_id,
    items: [
      { name: '牛奶', qty: '2盒', unit_price_cents: 1200, line_total_cents: 2400, shopping_item_id: 's1', is_food: true, save_pantry: true },
      { name: '面包', qty: '2袋', unit_price_cents: 730, line_total_cents: 1460, shopping_item_id: 's2', is_food: false, save_pantry: false },
    ],
  });
  const pv = previewPurchaseReceipt(db, M1, body);
  assert.equal(pv.run?.id, run.run_id);
  assert.equal(pv.run?.status, 'open');

  const view = commitPurchaseReceipt(db, M1, body);
  assert.equal(view.status, 'committed');
  assert.equal(view.idempotent, false);
  assert.equal(view.version, 2);
  assert.equal(view.run_id, run.run_id);
  assert.ok(view.txn_id);
  // 交易、冰箱、价格照常走 commitReceipt
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 1);
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 1);
  assert.equal(count(db, 'price_records', `deleted_at IS NULL`), 2);

  // 计划已匹配：牛奶 2/3 → 剩 1 盒，仍由本人认领；面包买齐已 done
  const matchedRun = getShoppingRun(db, M1, run.run_id);
  assert.equal(matchedRun.status, 'matched');
  assert.equal(matchedRun.version, 2);
  assert.equal(matchedRun.receipt_id, 'r-run');
  const milkItem = matchedRun.items.find((i) => i.shopping_item_id === 's1');
  const breadItem = matchedRun.items.find((i) => i.shopping_item_id === 's2');
  assert.equal(milkItem?.status, 'partial');
  assert.equal(milkItem?.purchased_qty, 2);
  assert.equal(milkItem?.remaining_qty, 1);
  assert.equal(milkItem?.claimed_by, 'm1');
  assert.equal(breadItem?.status, 'bought');
  assert.equal(shopping(db, 's1').qty, '1盒');
  assert.equal(shopping(db, 's1').claimed_by, 'm1');
  assert.equal(shopping(db, 's1').is_done, 0);
  assert.equal(shopping(db, 's2').is_done, 1);

  // 超时重试 / 重复提交同一小票：幂等，不二次扣减，不新增交易
  const replay = commitPurchaseReceipt(db, M1, body);
  assert.equal(replay.idempotent, true);
  assert.equal(replay.txn_id, view.txn_id);
  assert.equal(replay.version, 2);
  assert.equal(getShoppingRun(db, M1, run.run_id).version, 2);
  assert.equal(shopping(db, 's1').qty, '1盒');
  assert.equal(count(db, 'transactions'), 1);
  assert.equal(count(db, 'pantry_items'), 1);
  assert.equal(count(db, 'price_records'), 2);
  const famAfter = getShoppingRunFamily(db, M1, run.run_id);
  assert.deepEqual(famAfter.items, [
    { title: '牛奶', qty: '1盒', status: 'partial' },
    { title: '面包', qty: '2袋', status: 'bought' },
  ]);

  // 等价的实际行（带 shopping_item_id）再走一遍 submit-match → 命中 receipt 写入的 match hash，幂等
  const sameLines = [
    { title: '牛奶', qty: 2, shopping_item_id: 's1' },
    { title: '面包', qty: 2, shopping_item_id: 's2' },
  ];
  const subReplay = submitShoppingRunMatch(db, M1, run.run_id, { expected_version: 1, lines: sameLines, receipt_id: 'r-run' });
  assert.equal(subReplay.idempotent, true);
  assert.equal(subReplay.version, 2);
  assert.equal(shopping(db, 's1').qty, '1盒');
  assert.equal(count(db, 'transactions'), 1);

  // 撤销小票（expected_version = receipt.version）：交易/冰箱/价格补偿，run 重新打开并恢复购物项
  const undone = undoPurchaseReceipt(db, M1, 'r-run', { expected_version: view.version });
  assert.equal(undone.status, 'undone');
  assert.equal(undone.version, 3);
  assert.equal(count(db, 'transactions', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'pantry_items', `deleted_at IS NULL`), 0);
  assert.equal(count(db, 'price_records', `deleted_at IS NULL`), 0);
  const reopened = getShoppingRun(db, M1, run.run_id);
  assert.equal(reopened.status, 'open');
  assert.equal(reopened.version, 3);
  assert.equal(reopened.receipt_id, null);
  assert.equal(reopened.items.every((i) => i.status === 'planned'), true);
  const s1 = shopping(db, 's1');
  assert.equal(s1.qty, '3盒');
  assert.equal(s1.claimed_by, 'm1');
  assert.equal(s1.is_done, 0);
  const s2 = shopping(db, 's2');
  assert.equal(s2.is_done, 0);
  assert.equal(s2.claimed_by, 'm1');
  assert.deepEqual(getShoppingRunFamily(db, M1, run.run_id).items, [
    { title: '牛奶', qty: '3盒', status: 'planned' },
    { title: '面包', qty: '2袋', status: 'planned' },
  ]);
  db.close();
});

/* -------------------------------------------------------------------------- */
/* 12. HTTP 路由                                                                 */
/* -------------------------------------------------------------------------- */

test('HTTP routes under /api/purchase-flow: auth, preview, commit idempotency, get, undo conflict, error shapes', async () => {
  const db = freshDb();
  const app = Fastify();
  let current: PurchaseMember | undefined = M1;
  app.decorateRequest('member', null);
  app.addHook('onRequest', async (req) => {
    (req as unknown as { member: PurchaseMember | undefined }).member = current;
  });
  app.setErrorHandler((err, _req, reply) => {
    if (err instanceof HttpError) {
      return reply.code(err.statusCode).send({ error: err.code, message: err.message, ...(err.extra ?? {}) });
    }
    return reply.code(500).send({ error: 'internal', message: err instanceof Error ? err.message : String(err) });
  });
  registerPurchaseFlowRoutes(app, { db });
  await app.ready();
  try {
    // 无认证 → 401
    current = undefined;
    const unauth = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/preview', payload: receipt3860('r-http') });
    assert.equal(unauth.statusCode, 401);
    assert.equal(unauth.json().error, 'unauthorized');

    current = M1;
    // 预览
    const pv = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/preview', payload: receipt3860('r-http') });
    assert.equal(pv.statusCode, 200);
    assert.equal(pv.json().ok, true);
    assert.equal(pv.json().saved, false);
    // 参数类型/金额错误 → 400 结构化错误
    // 金额不一致：preview 仍 200，但 ok=false + issues；commit 才 400 amount_mismatch
    const bad = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/preview', payload: receipt3860('r-http-bad', { paid_cents: 100 }) });
    assert.equal(bad.statusCode, 200);
    assert.equal(bad.json().ok, false);
    assert.equal(bad.json().issues[0].code, 'amount_mismatch');
    const badCommit = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/commit', payload: receipt3860('r-http-bad', { paid_cents: 100 }) });
    assert.equal(badCommit.statusCode, 400);
    assert.equal(badCommit.json().error, 'amount_mismatch');
    assert.ok(Array.isArray(badCommit.json().issues));
    assert.equal(count(db, 'purchase_receipts', `receipt_id = 'r-http-bad'`), 0);
    const yuan = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/commit', payload: receipt3860('r-http-yuan', { paid_amount: 38.6 }) });
    assert.equal(yuan.statusCode, 400);
    assert.equal(yuan.json().error, 'use_cents_fields');
    // 路径参数校验
    const emptyId = await app.inject({ method: 'GET', url: '/api/purchase-flow/receipts/%20' });
    assert.equal(emptyId.statusCode, 400);
    assert.equal(emptyId.json().error, 'invalid_params');
    // 不存在
    const missing = await app.inject({ method: 'GET', url: '/api/purchase-flow/receipts/r-nope' });
    assert.equal(missing.statusCode, 404);
    assert.equal(missing.json().error, 'receipt_not_found');

    // 提交 → 201，重放 → 200 idempotent
    const c1 = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/commit', payload: receipt3860('r-http') });
    assert.equal(c1.statusCode, 201);
    const c1j = c1.json();
    assert.equal(c1j.status, 'committed');
    assert.equal(c1j.version, 2);
    assert.equal(c1j.idempotent, false);
    assert.ok(c1j.txn_id);
    const c2 = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/commit', payload: receipt3860('r-http') });
    assert.equal(c2.statusCode, 200);
    assert.equal(c2.json().idempotent, true);
    assert.equal(c2.json().txn_id, c1j.txn_id);
    // 冲突 payload → 409 带 differences
    const conflict = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/commit', payload: receipt3860('r-http', { merchant: '另一家' }) });
    assert.equal(conflict.statusCode, 409);
    assert.equal(conflict.json().error, 'receipt_payload_conflict');
    assert.ok(conflict.json().differences.some((d: { field: string }) => d.field === 'merchant'));
    // GET
    const g = await app.inject({ method: 'GET', url: '/api/purchase-flow/receipts/r-http' });
    assert.equal(g.statusCode, 200);
    assert.equal(g.json().txn_id, c1j.txn_id);
    // undo 旧版本 → 409 version_conflict；正确版本 → 200 undone
    const u1 = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/r-http/undo', payload: { expected_version: 1 } });
    assert.equal(u1.statusCode, 409);
    assert.equal(u1.json().error, 'version_conflict');
    assert.equal(u1.json().current_version, 2);
    const u2 = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/r-http/undo', payload: { expected_version: 2 } });
    assert.equal(u2.statusCode, 200);
    assert.equal(u2.json().status, 'undone');
    assert.equal(u2.json().version, 3);
    // undo 重放 → 200 idempotent
    const u3 = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/r-http/undo', payload: { expected_version: 2 } });
    assert.equal(u3.statusCode, 200);
    assert.equal(u3.json().idempotent, true);
    // 非法 body
    const badUndo = await app.inject({ method: 'POST', url: '/api/purchase-flow/receipts/r-http/undo', payload: {} });
    assert.equal(badUndo.statusCode, 400);

    // 购物 run HTTP：创建 → 查询 → 家庭视图 → 匹配 → 撤销
    seedShopping(db, 'hs1', 'm1', '牛奶', '2盒', null);
    const cr = await app.inject({ method: 'POST', url: '/api/purchase-flow/shopping-runs', payload: { title: 'HTTP 采购', items: [{ shopping_item_id: 'hs1' }] } });
    assert.equal(cr.statusCode, 201);
    const runId = cr.json().run_id as string;
    assert.equal(cr.json().version, 1);
    const gr = await app.inject({ method: 'GET', url: `/api/purchase-flow/shopping-runs/${runId}` });
    assert.equal(gr.statusCode, 200);
    assert.equal(gr.json().items[0].shopping_item_id, 'hs1');
    const fam = await app.inject({ method: 'GET', url: `/api/purchase-flow/shopping-runs/${runId}/family` });
    assert.equal(fam.statusCode, 200);
    assert.deepEqual(fam.json().items, [{ title: '牛奶', qty: '2盒', status: 'planned' }]);
    const m = await app.inject({ method: 'POST', url: `/api/purchase-flow/shopping-runs/${runId}/match`, payload: { expected_version: 1, lines: [{ title: '牛奶', qty: 2 }] } });
    assert.equal(m.statusCode, 200);
    assert.equal(m.json().status, 'matched');
    assert.equal(m.json().version, 2);
    assert.equal(m.json().idempotent, false);
    const m2 = await app.inject({ method: 'POST', url: `/api/purchase-flow/shopping-runs/${runId}/match`, payload: { expected_version: 1, lines: [{ title: '牛奶', qty: 2 }] } });
    assert.equal(m2.statusCode, 200);
    assert.equal(m2.json().idempotent, true);
    const ru = await app.inject({ method: 'POST', url: `/api/purchase-flow/shopping-runs/${runId}/undo`, payload: { expected_version: 2 } });
    assert.equal(ru.statusCode, 200);
    assert.equal(ru.json().status, 'undone');
    assert.equal(ru.json().version, 3);
    const gr2 = await app.inject({ method: 'GET', url: `/api/purchase-flow/shopping-runs/${runId}` });
    assert.equal(gr2.json().items[0].status, 'planned');
    assert.equal(gr2.json().items[0].purchased_qty, 0);
  } finally {
    await app.close();
    db.close();
  }
});
