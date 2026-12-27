/**
 * B1：账单导入（CSV）补导预览与提交的关联规则测试。
 * 预览只读、逐行给出 import/duplicate/needs_confirmation/conflict；
 * 提交时无可靠编号不得自动关联，需 associations 显式 link/new/skip；编号冲突不覆盖不新建。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import { importTransactions, previewImportTransactions } from '../src/lib/import-csv.js';
import { createRule } from '../src/lib/txn-rules.js';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCHEMA = readFileSync(path.join(HERE, '..', 'src', 'db', 'schema.sql'), 'utf8');
const NOW = '2026-12-25T02:00:00.000Z';
const member = { id: 'u1' };
const member2 = { id: 'u2' };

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

function addTxn(
  db: Database.Database,
  s: {
    id: string;
    owner?: string;
    amount?: number;
    type?: 'expense' | 'income';
    occurred_at?: string;
    channel_txn_no?: string | null;
    category?: string | null;
    confirm_status?: string;
    deleted_at?: string | null;
  },
) {
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, kind, channel_txn_no, deleted_at)
     VALUES (?, ?, ?, ?, ?, 'manual', ?, ?, '2026-12-24T00:00:00.000Z', '2026-12-24T00:00:00.000Z', 'payment', ?, ?)`,
  ).run(
    s.id,
    s.owner ?? 'u1',
    s.amount ?? 25.5,
    s.type ?? 'expense',
    s.category ?? '手工分类',
    s.confirm_status ?? 'confirmed',
    s.occurred_at ?? '2026-11-10',
    s.channel_txn_no ?? null,
    s.deleted_at ?? null,
  );
}

function csv(...rows: string[]): string {
  return ['date,amount,type,category,note,serial,kind', ...rows].join('\n');
}

function txnCount(db: Database.Database): number {
  return (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as { c: number }).c;
}

test('导入预览只读：无候选 → import；提交后才新建并回填渠道交易号', () => {
  const db = makeDb();
  const text = csv(['2026-11-10,25.50,支出,餐饮,瑞幸咖啡,WX-IMPORT-1,']);
  const before = txnCount(db);
  const pv = previewImportTransactions(db, member, text);
  assert.equal(pv.summary.importable, 1);
  assert.equal(pv.rows[0]?.action, 'import');
  assert.equal(txnCount(db), before, '预览不得写库');

  const res = importTransactions(db, member, text);
  assert.equal(res.imported, 1);
  assert.equal(res.skipped, 0);
  assert.equal(res.pending_confirmation ?? 0, 0);
  assert.equal(txnCount(db), before + 1);
  const row = db.prepare(`SELECT amount, channel_txn_no, category, occurred_at, confirm_status FROM transactions ORDER BY created_at DESC LIMIT 1`).get() as {
    amount: number;
    channel_txn_no: string | null;
    category: string | null;
    occurred_at: string;
    confirm_status: string;
  };
  assert.equal(row.amount, 25.5);
  assert.equal(row.channel_txn_no, 'WX-IMPORT-1');
  assert.equal(row.category, '餐饮');
  assert.equal(row.occurred_at, '2026-11-10');
  assert.equal(row.confirm_status, 'confirmed');
});

test('导入：无可靠编号且只有一笔同日同额候选 → 预览 needs_confirmation，提交不自动关联不新建', () => {
  const db = makeDb();
  addTxn(db, { id: 'same-1', occurred_at: '2026-11-10' });
  const text = csv(['2026-11-10,25.50,支出,餐饮,瑞幸咖啡,,']);
  const pv = previewImportTransactions(db, member, text);
  assert.equal(pv.summary.needs_confirmation, 1);
  assert.equal(pv.summary.importable, 0);
  assert.equal(pv.rows[0]?.action, 'needs_confirmation');
  assert.equal(pv.rows[0]?.reason, 'single_candidate_needs_confirmation');
  assert.deepEqual((pv.rows[0]?.candidates ?? []).map((c) => c.transaction_id), ['same-1']);

  const res = importTransactions(db, member, text);
  assert.equal(res.imported, 0);
  assert.equal(res.skipped, 0);
  assert.equal(res.pending_confirmation, 1);
  assert.equal(res.reused ?? 0, 0);
  assert.equal(res.associations?.[0]?.row, 2);
  assert.equal(res.associations?.[0]?.action, 'needs_confirmation');
  assert.deepEqual((res.associations?.[0]?.candidates ?? []).map((c) => c.transaction_id), ['same-1']);
  assert.equal(txnCount(db), 1, '未显式选择不得新建或合并');
});

test('导入：无编号两笔同日同额候选都列出；显式 link 选一笔不误合并，显式 new 才新建，skip 跳过', () => {
  const db = makeDb();
  addTxn(db, { id: 'cand-a', occurred_at: '2026-11-11T01:00:00.000Z' });
  addTxn(db, { id: 'cand-b', occurred_at: '2026-11-11T08:00:00.000Z' });
  const text = csv(['2026-11-11,25.50,支出,餐饮,瑞幸咖啡,,']);
  const pv = previewImportTransactions(db, member, text);
  assert.equal(pv.rows[0]?.action, 'needs_confirmation');
  assert.equal(pv.rows[0]?.reason, 'multiple_candidates_need_confirmation');
  assert.deepEqual((pv.rows[0]?.candidates ?? []).map((c) => c.transaction_id).sort(), ['cand-a', 'cand-b']);

  const linked = importTransactions(db, member, text, { associations: [{ row: 2, action: 'link', transaction_id: 'cand-b' }] });
  assert.equal(linked.imported, 0);
  assert.equal(linked.skipped, 1);
  assert.equal(linked.reused, 1);
  assert.equal(linked.associations?.[0]?.action, 'linked');
  assert.equal(linked.associations?.[0]?.transaction_id, 'cand-b');
  assert.equal(linked.associations?.[0]?.matched_by, 'explicit_choice');
  assert.equal(txnCount(db), 2, '显式关联不新建');
  // 原账不被改写
  const kept = db.prepare(`SELECT amount, category FROM transactions WHERE id = 'cand-b'`).get() as { amount: number; category: string };
  assert.equal(kept.amount, 25.5);
  assert.equal(kept.category, '手工分类');

  const skipped = importTransactions(db, member, text, { associations: [{ row: 2, action: 'skip' }] });
  assert.equal(skipped.imported, 0);
  assert.equal(skipped.skipped, 1);
  assert.equal(skipped.associations?.[0]?.action, 'skipped');
  assert.equal(txnCount(db), 2);

  const created = importTransactions(db, member, text, { associations: [{ row: 2, action: 'new' }] });
  assert.equal(created.imported, 1);
  assert.equal(created.reused ?? 0, 0);
  assert.equal(created.associations?.[0]?.action, 'linked');
  assert.equal(created.associations?.[0]?.matched_by, 'explicit_new');
  assert.equal(txnCount(db), 3, '显式 new 才新建');
  assert.notEqual(created.associations?.[0]?.transaction_id, 'cand-a');
  assert.notEqual(created.associations?.[0]?.transaction_id, 'cand-b');
});

test('导入：可信交易号唯一匹配且相符 → 预览 duplicate、提交复用（只补写空的 channel_txn_no），不新建', () => {
  const db = makeDb();
  addTxn(db, { id: 'trusted-1', channel_txn_no: 'WX-IMPORT-2', category: '手工分类' });
  const text = csv(['2026-11-10,25.50,支出,餐饮,瑞幸咖啡,WX-IMPORT-2,']);
  const pv = previewImportTransactions(db, member, text);
  assert.equal(pv.rows[0]?.action, 'duplicate');
  assert.equal(pv.rows[0]?.reason, 'trusted_serial_match');
  assert.equal(pv.rows[0]?.transaction_id, 'trusted-1');
  assert.equal(pv.summary.duplicates, 1);

  const res = importTransactions(db, member, text);
  assert.equal(res.imported, 0);
  assert.equal(res.skipped, 1);
  assert.equal(res.reused, 1);
  assert.equal(res.associations?.[0]?.action, 'linked');
  assert.equal(res.associations?.[0]?.transaction_id, 'trusted-1');
  assert.equal(res.associations?.[0]?.matched_by, 'trusted_serial');
  assert.equal(txnCount(db), 1);
  const kept = db.prepare(`SELECT category, channel_txn_no FROM transactions WHERE id = 'trusted-1'`).get() as {
    category: string;
    channel_txn_no: string;
  };
  assert.equal(kept.category, '手工分类', '不改原账已有分类');
  assert.equal(kept.channel_txn_no, 'WX-IMPORT-2');
});

test('导入：可信交易号指向的原账金额不符/未确认 → conflict，不覆盖、不新建、不误报候选', () => {
  for (const [name, seed, code] of [
    ['金额不符', { amount: 99 }, 'amount_mismatch'],
    ['未确认', { confirm_status: 'pending' }, 'transaction_not_confirmed'],
  ] as const) {
    const db = makeDb();
    addTxn(db, { id: 't1', channel_txn_no: 'WX-IMPORT-3', ...seed });
    const text = csv(['2026-11-10,25.50,支出,餐饮,瑞幸咖啡,WX-IMPORT-3,']);
    const pv = previewImportTransactions(db, member, text);
    assert.equal(pv.rows[0]?.action, 'conflict', name);
    assert.equal(pv.summary.conflicts, 1, name);
    assert.ok((pv.rows[0]?.conflicts ?? []).some((c) => c.code === code), name);
    assert.deepEqual((pv.rows[0]?.candidates ?? []).length, 0, name);

    const res = importTransactions(db, member, text);
    assert.equal(res.imported, 0, name);
    assert.equal(res.conflict_count, 1, name);
    assert.equal(res.associations?.[0]?.action, 'conflict', name);
    assert.equal(txnCount(db), 1, name);
    const kept = db.prepare(`SELECT amount, confirm_status FROM transactions WHERE id = 't1'`).get() as {
      amount: number;
      confirm_status: string;
    };
    assert.equal(kept.amount, seed.amount ?? 25.5, name);
    assert.equal(kept.confirm_status, seed.confirm_status ?? 'confirmed', name);
  }
});

test('导入：显式 link 他人流水或金额不符流水 → conflict；孤立同额（不同日/不同额/他人账/未确认）不误合并', () => {
  const db = makeDb();
  addTxn(db, { id: 'other-owner', owner: 'u2' });
  addTxn(db, { id: 'other-amount', amount: 30 });
  addTxn(db, { id: 'other-day', occurred_at: '2026-11-09' });
  addTxn(db, { id: 'pending', confirm_status: 'pending' });
  const text = csv(['2026-11-10,25.50,支出,餐饮,瑞幸咖啡,,']);

  const pv = previewImportTransactions(db, member, text);
  assert.equal(pv.rows[0]?.action, 'import', '孤立同额都不是候选');
  assert.equal(pv.summary.importable, 1);

  for (const [target, code] of [['other-owner', 'transaction_owner_mismatch'], ['other-amount', 'amount_mismatch'], ['pending', 'transaction_not_confirmed']] as const) {
    const res = importTransactions(db, member, text, { associations: [{ row: 2, action: 'link', transaction_id: target }] });
    assert.equal(res.imported, 0, target);
    assert.equal(res.conflict_count, 1, target);
    assert.equal(res.associations?.[0]?.action, 'conflict', target);
    assert.ok((res.associations?.[0]?.conflicts ?? []).some((c) => c.code === code), `${target}: ${JSON.stringify(res.associations?.[0]?.conflicts)}`);
  }
  assert.equal(txnCount(db), 4, '冲突不新建不删除');

  const ok = importTransactions(db, member, text);
  assert.equal(ok.imported, 1);
  assert.equal(txnCount(db), 5);
});

test('导入：只补空分类——已有分类的行保持原样，空分类的行按轻量规则自动补', () => {
  const db = makeDb();
  createRule('u1', { match_field: 'note', keyword: '瑞幸咖啡', category: '餐饮·咖啡' }, db);
  const text = csv(['2026-11-12,23.00,支出,,瑞幸咖啡,,'], ['2026-11-13,31.00,支出,原分类,瑞幸咖啡,,']);
  const res = importTransactions(db, member, text);
  assert.equal(res.imported, 2);
  const rows = db.prepare(`SELECT occurred_at, category, category_source FROM transactions ORDER BY occurred_at ASC`).all() as Array<{
    occurred_at: string;
    category: string | null;
    category_source: string | null;
  }>;
  assert.equal(rows.length, 2);
  assert.equal(rows[0]?.category, '餐饮·咖啡', '空分类补为规则分类');
  assert.equal(rows[0]?.category_source, 'rule');
  assert.equal(rows[1]?.category, '原分类', '已有分类不改');
});
