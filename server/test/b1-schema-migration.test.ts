/**
 * B1：schema 增量列的新/旧库兼容测试。
 *  - 旧库（缺 channel_txn_no / ignored_prev_status）：migrateExtraColumns 幂等 ADD COLUMN，旧数据保留且不回填（新列为 NULL）。
 *  - 新库（schema.sql）：两列存在且可空（不带 NOT NULL），插入时不提供这两列成功。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import Database from 'better-sqlite3';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { migrateExtraColumns } from '../src/db/index.js';

const here = dirname(fileURLToPath(import.meta.url));
const schemaPath = join(here, '..', 'src', 'db', 'schema.sql');
const fullSchema = readFileSync(schemaPath, 'utf8');

type Col = { name: string; notnull: number };

test('B1 旧库幂等迁移：缺列才 ADD COLUMN，保留旧数据、不回填，重复执行安全', () => {
  // 构造旧库：schema.sql 去掉 B1 新增的两列
  // 注意：只吃掉本行行尾换行（[ \t] 而非 \s，避免把上一行注释的换行一并删掉导致下一列被注释吞掉）
  const oldSchema = fullSchema
    .replace(/^[ \t]*channel_txn_no\s+TEXT,[^\r\n]*\r?\n/m, '')
    .replace(/^[ \t]*ignored_prev_status\s+TEXT,[^\r\n]*\r?\n/m, '');
  assert.ok(!/^\s*channel_txn_no\s+TEXT/m.test(oldSchema), '旧库 schema 不应含 channel_txn_no');
  assert.ok(!/^\s*ignored_prev_status\s+TEXT/m.test(oldSchema), '旧库 schema 不应含 ignored_prev_status');

  const db = new Database(':memory:');
  db.exec(oldSchema);

  // 旧库结构确实没有这两列
  const beforeTxnCols = db.prepare('PRAGMA table_info(transactions)').all() as Col[];
  const beforePeCols = db.prepare('PRAGMA table_info(payment_events)').all() as Col[];
  assert.ok(!beforeTxnCols.some((c) => c.name === 'channel_txn_no'));
  assert.ok(!beforePeCols.some((c) => c.name === 'ignored_prev_status'));

  // 写入旧数据（成员 + 流水 + 事件）
  const now = '2026-01-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at)
     VALUES ('m-old', '旧成员', 'hash-old', 'admin', ?, ?, ?)`,
  ).run(now, now, now);
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, deleted_at)
     VALUES ('old-txn', 'm-old', 12.5, 'expense', '旧分类', 'manual', 'confirmed', ?, ?, ?, NULL)`,
  ).run(now, now, now);
  db.prepare(
    `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, occurred_at, created_at, updated_at)
     VALUES ('old-ev', 'm-old', 'payment', 'expense', 'pending', 1250, 0, ?, ?, ?)`,
  ).run(now, now, now);

  // 旧库幂等迁移（两次）
  migrateExtraColumns(db);
  migrateExtraColumns(db);

  const txnCols = db.prepare('PRAGMA table_info(transactions)').all() as Col[];
  const peCols = db.prepare('PRAGMA table_info(payment_events)').all() as Col[];
  const txnCol = txnCols.find((c) => c.name === 'channel_txn_no');
  const peCol = peCols.find((c) => c.name === 'ignored_prev_status');
  assert.ok(txnCol, '旧库迁移后应有 transactions.channel_txn_no');
  assert.ok(peCol, '旧库迁移后应有 payment_events.ignored_prev_status');
  assert.equal(txnCol!.notnull, 0, 'channel_txn_no 必须可空');
  assert.equal(peCol!.notnull, 0, 'ignored_prev_status 必须可空');

  // 旧数据保留，新列为 NULL（不批量回填/重算）
  const oldTxn = db.prepare(`SELECT * FROM transactions WHERE id = 'old-txn'`).get() as Record<string, unknown>;
  assert.equal(oldTxn.amount, 12.5);
  assert.equal(oldTxn.category, '旧分类');
  assert.equal(oldTxn.channel_txn_no, null);
  const oldEv = db.prepare(`SELECT * FROM payment_events WHERE id = 'old-ev'`).get() as Record<string, unknown>;
  assert.equal(oldEv.status, 'pending');
  assert.equal(oldEv.amount_cents, 1250);
  assert.equal(oldEv.ignored_prev_status, null);

  // 迁移后可写入带/不带 channel_txn_no 的新流水
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, source, confirm_status, occurred_at, created_at, updated_at)
     VALUES ('new-null', 'm-old', 3.5, 'expense', 'import', 'confirmed', ?, ?, ?)`,
  ).run(now, now, now);
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, source, confirm_status, occurred_at, created_at, updated_at, channel_txn_no)
     VALUES ('new-serial', 'm-old', 4.5, 'expense', 'import', 'confirmed', ?, ?, ?, 'WX-B1-MIGRATE')`,
  ).run(now, now, now);
  const withSerial = db.prepare(`SELECT channel_txn_no FROM transactions WHERE id = 'new-serial'`).get() as { channel_txn_no: string | null };
  assert.equal(withSerial.channel_txn_no, 'WX-B1-MIGRATE');
  db.close();
});

test('B1 新库 schema：两列存在、可空，未提供新列的插入成功', () => {
  const db = new Database(':memory:');
  db.exec(fullSchema);

  const txnCols = db.prepare('PRAGMA table_info(transactions)').all() as Col[];
  const peCols = db.prepare('PRAGMA table_info(payment_events)').all() as Col[];
  const txnCol = txnCols.find((c) => c.name === 'channel_txn_no');
  const peCol = peCols.find((c) => c.name === 'ignored_prev_status');
  assert.ok(txnCol, '新库 schema 应声明 channel_txn_no');
  assert.ok(peCol, '新库 schema 应声明 ignored_prev_status');
  assert.equal(txnCol!.notnull, 0);
  assert.equal(peCol!.notnull, 0);

  const now = '2026-01-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at)
     VALUES ('m-new', '新成员', 'hash-new', 'admin', ?, ?, ?)`,
  ).run(now, now, now);
  // 不提供 channel_txn_no 的插入成功
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, source, confirm_status, occurred_at, created_at, updated_at)
     VALUES ('fresh-txn', 'm-new', 9.9, 'expense', 'manual', 'confirmed', ?, ?, ?)`,
  ).run(now, now, now);
  assert.equal(
    (db.prepare(`SELECT channel_txn_no FROM transactions WHERE id = 'fresh-txn'`).get() as { channel_txn_no: string | null }).channel_txn_no,
    null,
  );
  // 不提供 ignored_prev_status 的插入成功
  db.prepare(
    `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, occurred_at, created_at, updated_at)
     VALUES ('fresh-ev', 'm-new', 'payment', 'expense', 'recorded', 990, 0, ?, ?, ?)`,
  ).run(now, now, now);
  assert.equal(
    (db.prepare(`SELECT ignored_prev_status FROM payment_events WHERE id = 'fresh-ev'`).get() as { ignored_prev_status: string | null }).ignored_prev_status,
    null,
  );
  // 新库上再次执行迁移应为 no-op（不报错）
  migrateExtraColumns(db);
  db.close();
});
