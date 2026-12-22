/* eslint-disable no-console */
/**
 * LifeOS 1.5.1 · transactions 三态迁移离线验收（数据层 acc-srv-base）
 *
 * 覆盖：
 *  1. 新库（schema.sql 已带 split_json / 新 CHECK）：迁移 no-op，四种 source 可写、非法 source 被拒、split_json 原样存取
 *  2. 旧库（无 split_json + 旧 CHECK + 有 change_seq）：重建复制全部历史行，split_json=NULL，change_seq 原值保留，
 *     新 CHECK 生效，ux_transactions_dedup / ix_transactions_updated 恢复，migrateChangeSeq 重建触发器与 change_seq 索引
 *  3. 半升级库（已有 split_json + 旧 CHECK）：保留 split_json 原值，仅放宽 CHECK，重复执行幂等
 *  4. 早期旧库（无 split_json / 无 change_seq / 无 trip_id）：重建不因 NOT NULL 失败，缺列按默认值补齐，随后 migrateChangeSeq 回填
 *  5. 幂等：重复 migrateTransactions / migrateChangeSeq 不改表定义、不改已有序号；无 transactions 的最小库直接跳过
 *  6. getDb 真实启动路径（旧库文件）：schema.sql → migrateTransactions → migrateChangeSeq 后旧数据保留且索引/触发器齐全
 *
 * 运行：node .check-base/scripts/check-tx-migrate.js（或 npx tsx scripts/check-tx-migrate.mts）
 * 仅使用内存库与临时目录里的 SQLite 文件，不触碰 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';

// ---- 环境必须在 import 业务模块（config.ts）之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-tx-migrate-'));
process.env['DB_PATH'] = join(tmpDir, 'upgrade.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const { migrateTransactions, migrateChangeSeq, getDb, closeDb } = await import('../src/db/index.js');
const SCHEMA_SQL = readFileSync(new URL('../src/db/schema.sql', import.meta.url), 'utf8');

const TS = '2026-12-01T00:00:00.000Z';
const TS2 = '2026-12-02T00:00:00.000Z';
const NEW_TX_COLS = [
  'id', 'owner_id', 'amount', 'type', 'category', 'trip_id', 'source', 'dedup_hash', 'confirm_status', 'note',
  'split_json', 'kind', 'counterparty', 'related_txn_no',
  'occurred_at', 'created_at', 'updated_at', 'deleted_at', 'change_seq',
];

let passed = 0;
const failures: string[] = [];

function check(name: string, fn: () => void): void {
  try {
    fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    failures.push(`${name}: ${msg}`);
    console.log(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
    if (process.env['CHECK_DEBUG'] && e instanceof Error) console.log(e.stack);
  }
}

type Row = Record<string, string | number | null>;

const colsOf = (db: Database.Database, table: string): string[] =>
  (db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>).map((c) => c.name);

const sqlOf = (db: Database.Database, name: string): string =>
  (db.prepare(`SELECT sql FROM sqlite_master WHERE name = ?`).get(name) as { sql?: string } | undefined)?.sql ?? '';

const namesOf = (db: Database.Database, type: string, tbl: string): string[] =>
  (db.prepare(`SELECT name FROM sqlite_master WHERE type = ? AND tbl_name = ? ORDER BY name`).all(type, tbl) as Array<{ name: string }>).map(
    (r) => r.name,
  );

const hasNewSourceCheck = (sql: string): boolean => {
  const list = sql.match(/CHECK\s*\(\s*source\s+IN\s*\(([^)]*)\)\s*\)/i)?.[1] ?? '';
  const vals = [...new Set([...list.matchAll(/'([^']+)'/g)].map((m) => m[1]))];
  const want = ['manual', 'auto_notification', 'recurring', 'import'];
  return vals.length === want.length && want.every((v) => vals.includes(v));
};

function insertRow(db: Database.Database, table: string, row: Row): void {
  const keys = Object.keys(row);
  db.prepare(`INSERT INTO "${table}" (${keys.map((k) => `"${k}"`).join(', ')}) VALUES (${keys.map(() => '?').join(', ')})`).run(
    ...keys.map((k) => row[k] as string | number | null),
  );
}

function newTxRow(id: string, source: string, extra: Row = {}): Row {
  return {
    id,
    owner_id: 'm1',
    amount: 10,
    type: 'expense',
    category: '餐饮',
    trip_id: null,
    source,
    dedup_hash: null,
    confirm_status: 'confirmed',
    note: null,
    split_json: null,
    occurred_at: TS,
    created_at: TS,
    updated_at: TS,
    deleted_at: null,
    change_seq: 0,
    ...extra,
  };
}

/** 旧版 transactions 建表 SQL（带旧 CHECK：只允许 manual / auto_notification）。 */
function oldTransactionsSql(opts: { split?: boolean; seq?: boolean; trip?: boolean } = {}): string {
  const cols = [
    'id TEXT PRIMARY KEY',
    'owner_id TEXT NOT NULL REFERENCES members(id)',
    'amount REAL NOT NULL',
    "type TEXT NOT NULL CHECK (type IN ('expense','income'))",
    'category TEXT',
    ...(opts.trip === false ? [] : ['trip_id TEXT REFERENCES trips(id) ON DELETE SET NULL']),
    "source TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','auto_notification'))",
    'dedup_hash TEXT',
    "confirm_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (confirm_status IN ('pending','confirmed'))",
    'note TEXT',
    ...(opts.split ? ['split_json TEXT'] : []),
    'occurred_at TEXT NOT NULL',
    'created_at TEXT NOT NULL',
    'updated_at TEXT NOT NULL',
    'deleted_at TEXT',
    ...(opts.seq === false ? [] : ['change_seq INTEGER NOT NULL DEFAULT 0']),
  ];
  return `
    CREATE TABLE transactions (${cols.join(', ')});
    CREATE UNIQUE INDEX ux_transactions_dedup ON transactions(dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL;
    CREATE INDEX ix_transactions_updated ON transactions(updated_at);
  `;
}

function makeOldDb(opts: { split?: boolean; hasChangeSeq?: boolean; hasTrip?: boolean } = {}): Database.Database {
  // 用当前 schema 建出其余表（模拟老库升级时 migrateChangeSeq 需要遍历全部 SYNC_TABLES），
  // 再把 transactions 换成旧版定义：无 split_json、旧 CHECK。
  const db = new Database(':memory:');
  db.pragma('foreign_keys = ON');
  db.exec(SCHEMA_SQL);
  db.exec(`DROP TABLE transactions`);
  db.exec(oldTransactionsSql({ split: opts.split, seq: opts.hasChangeSeq, trip: opts.hasTrip }));
  insertRow(db, 'members', { id: 'm1', name: '爸爸', api_key_hash: 'hash-m1', role: 'admin', joined_at: TS, created_at: TS, updated_at: TS });
  insertRow(db, 'trips', { id: 't1', city_name: '成都', start_date: '2026-11-01', created_at: TS, updated_at: TS });
  return db;
}

/* ========================================================================== */
/* 1. 新库：no-op                                                              */
/* ========================================================================== */

check('新库（schema.sql 已带 split_json + 新 CHECK）：migrateTransactions 为 no-op；四种 source 可写、非法 source 被拒、split_json 原样读写', () => {
  const db = new Database(':memory:');
  db.pragma('foreign_keys = ON');
  db.exec(SCHEMA_SQL);
  insertRow(db, 'members', { id: 'm1', name: '爸爸', api_key_hash: 'hash-m1', role: 'admin', joined_at: TS, created_at: TS, updated_at: TS });
  // 模拟 getDb：先建好触发器与 change_seq 索引
  migrateChangeSeq(db);

  assert.deepEqual(colsOf(db, 'transactions'), NEW_TX_COLS, '新库 transactions 列定义应与新 schema 完全一致');
  const sqlBefore = sqlOf(db, 'transactions');
  assert.ok(hasNewSourceCheck(sqlBefore), `新库 source CHECK 应含四个值：${sqlBefore}`);
  assert.ok(!/CHECK\s*\(\s*source\s+IN\s*\(\s*'manual'\s*,\s*'auto_notification'\s*\)\s*\)/i.test(sqlBefore));

  migrateTransactions(db);
  migrateTransactions(db);
  assert.equal(sqlOf(db, 'transactions'), sqlBefore, '新库两次迁移都应是 no-op，不改写表定义');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM transactions`).get() as { c: number }).c, 0);

  const sources = ['manual', 'auto_notification', 'recurring', 'import'];
  for (const [i, source] of sources.entries()) {
    const split = source === 'recurring' ? JSON.stringify([{ member_id: 'm1', amount: 7.5 }, { member_id: 'm2', amount: 2.5 }]) : null;
    insertRow(db, 'transactions', newTxRow(`new-${i}`, source, { split_json: split }));
    const got = db.prepare(`SELECT source, split_json, change_seq FROM transactions WHERE id = ?`).get(`new-${i}`) as {
      source: string;
      split_json: string | null;
      change_seq: number;
    };
    assert.equal(got.source, source);
    assert.equal(got.split_json, split);
    assert.ok(got.change_seq > 0, '新库触发器应为新行分配 change_seq');
  }
  assert.deepEqual(JSON.parse((db.prepare(`SELECT split_json FROM transactions WHERE id = 'new-2'`).get() as { split_json: string }).split_json), [
    { member_id: 'm1', amount: 7.5 },
    { member_id: 'm2', amount: 2.5 },
  ]);
  assert.throws(() => insertRow(db, 'transactions', newTxRow('bad', 'bogus')), /CHECK constraint failed/i, '非法 source 应被新 CHECK 拒绝');

  const idx = namesOf(db, 'index', 'transactions');
  for (const n of ['ux_transactions_dedup', 'ix_transactions_updated', 'ix_transactions_change_seq']) {
    assert.ok(idx.includes(n), `新库应存在索引 ${n}，实际：${idx.join(',')}`);
  }
  assert.deepEqual(namesOf(db, 'trigger', 'transactions'), ['trg_transactions_change_seq_ai', 'trg_transactions_change_seq_au']);
  db.close();
});

/* ========================================================================== */
/* 2. 旧库：无 split_json + 旧 CHECK（有 change_seq）                          */
/* ========================================================================== */

check('旧库（无 split_json + 旧 CHECK）：重建复制历史行，split_json=NULL，change_seq 原值保留，新 CHECK 与索引/触发器恢复', () => {
  const db = makeOldDb();
  insertRow(db, 'transactions', {
    id: 'tx1', owner_id: 'm1', amount: 12.5, type: 'expense', category: '餐饮', trip_id: 't1', source: 'manual',
    dedup_hash: 'h1', confirm_status: 'pending', note: '旧备注', occurred_at: '2026-11-01T00:00:00.000Z',
    created_at: '2026-11-01T00:00:00.000Z', updated_at: '2026-11-02T00:00:00.000Z', deleted_at: null, change_seq: 7,
  });
  insertRow(db, 'transactions', {
    id: 'tx2', owner_id: 'm1', amount: 88, type: 'income', category: '工资', trip_id: null, source: 'auto_notification',
    dedup_hash: 'h2', confirm_status: 'confirmed', note: null, occurred_at: '2026-11-03T00:00:00.000Z',
    created_at: TS, updated_at: TS2, deleted_at: '2026-11-04T00:00:00.000Z', change_seq: 42,
  });
  insertRow(db, 'transactions', {
    id: 'tx3', owner_id: 'm1', amount: 3, type: 'expense', category: null, trip_id: null, source: 'manual',
    dedup_hash: null, confirm_status: 'confirmed', note: '待回填序号', occurred_at: '2026-11-05T00:00:00.000Z',
    created_at: TS, updated_at: TS2, deleted_at: null, change_seq: 0,
  });

  // 迁移前：旧 CHECK 拒绝新 source（旧表没有 split_json 列，探测行只写旧列）
  const preRow = (id: string, source: string): Row => ({ id, owner_id: 'm1', amount: 1, type: 'expense', source, occurred_at: TS, created_at: TS, updated_at: TS });
  assert.throws(() => insertRow(db, 'transactions', preRow('pre-r', 'recurring')), /CHECK constraint failed/i, '旧 CHECK 应拒绝 recurring');
  assert.throws(() => insertRow(db, 'transactions', preRow('pre-i', 'import')), /CHECK constraint failed/i, '旧 CHECK 应拒绝 import');
  const oldSql = sqlOf(db, 'transactions');
  assert.ok(!/recurring/.test(oldSql) && !/split_json/.test(oldSql));
  assert.ok(!/split_json/.test(colsOf(db, 'transactions').join(',')));

  migrateTransactions(db);

  assert.deepEqual(colsOf(db, 'transactions'), NEW_TX_COLS, '迁移后列应与新 schema 完全一致（split_json 在 note 之后）');
  assert.ok(hasNewSourceCheck(sqlOf(db, 'transactions')), '迁移后 source CHECK 应放宽为四个值');
  assert.ok(!/transactions_new/.test(sqlOf(db, 'transactions')) && sqlOf(db, 'transactions').includes('transactions'));

  // 索引在 migrateTransactions 后就应恢复（不等 migrateChangeSeq）
  let idx = namesOf(db, 'index', 'transactions');
  for (const n of ['ux_transactions_dedup', 'ix_transactions_updated']) {
    assert.ok(idx.includes(n), `重建后应立即恢复索引 ${n}，实际：${idx.join(',')}`);
  }
  const dedupSql = sqlOf(db, 'ux_transactions_dedup');
  assert.ok(/UNIQUE/i.test(dedupSql) && /dedup_hash/.test(dedupSql) && /deleted_at IS NULL/.test(dedupSql), 'ux_transactions_dedup 应为部分唯一索引');
  assert.ok(/updated_at/.test(sqlOf(db, 'ix_transactions_updated')));

  // 历史行原样保留
  const rows = db.prepare(`SELECT * FROM transactions ORDER BY id ASC`).all() as Array<Record<string, unknown>>;
  assert.equal(rows.length, 3, '历史行数应保持 3');
  const tx1 = rows.find((r) => r.id === 'tx1')!;
  const { split_json: tx1Split, ...tx1Rest } = tx1;
  assert.deepEqual(tx1Rest, {
    id: 'tx1', owner_id: 'm1', amount: 12.5, type: 'expense', category: '餐饮', trip_id: 't1', source: 'manual',
    dedup_hash: 'h1', confirm_status: 'pending', note: '旧备注', kind: 'payment', counterparty: null, related_txn_no: null,
    occurred_at: '2026-11-01T00:00:00.000Z',
    created_at: '2026-11-01T00:00:00.000Z', updated_at: '2026-11-02T00:00:00.000Z', deleted_at: null, change_seq: 7,
  });
  assert.equal(tx1Split, null, '旧库行 split_json 应为 NULL');
  const tx2 = rows.find((r) => r.id === 'tx2')!;
  assert.equal(tx2.amount, 88);
  assert.equal(tx2.type, 'income');
  assert.equal(tx2.source, 'auto_notification');
  assert.equal(tx2.dedup_hash, 'h2');
  assert.equal(tx2.confirm_status, 'confirmed');
  assert.equal(tx2.deleted_at, '2026-11-04T00:00:00.000Z');
  assert.equal(tx2.change_seq, 42, '显式 change_seq 必须原值保留');
  assert.equal(tx2.split_json, null);
  const tx3 = rows.find((r) => r.id === 'tx3')!;
  assert.equal(tx3.change_seq, 0, 'migrateTransactions 自身不应改动未分配的 0 序号');
  assert.equal(tx3.trip_id, null);
  assert.equal(tx3.category, null);
  assert.equal(tx3.split_json, null);

  // 随后 migrateChangeSeq：回填 0 序号、计数器追平、重建触发器与 change_seq 索引
  migrateChangeSeq(db);
  idx = namesOf(db, 'index', 'transactions');
  assert.ok(idx.includes('ix_transactions_change_seq'), `应重建 ix_transactions_change_seq，实际：${idx.join(',')}`);
  assert.deepEqual(namesOf(db, 'trigger', 'transactions'), ['trg_transactions_change_seq_ai', 'trg_transactions_change_seq_au'], '重建表后触发器应由 migrateChangeSeq 重建');
  const seq3 = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'tx3'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq3 > 42, `tx3 的 0 序号应被回填且大于历史最大值 42，实际 ${seq3}`);
  const counter0 = (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value;
  assert.ok(counter0 >= seq3, 'sync_counter 应追平回填后的最大序号');
  const maxPreserved = (db.prepare(`SELECT MAX(change_seq) AS m FROM transactions WHERE id IN ('tx1','tx2')`).get() as { m: number }).m;
  assert.equal(maxPreserved, 42, '已有 7/42 在 migrateChangeSeq 后仍保持不变');

  // 迁移后新 source 可写、split_json 可写、非法 source 仍被拒
  insertRow(db, 'transactions', newTxRow('post-recurring', 'recurring', { split_json: '[{"member_id":"m1","amount":10}]' }));
  insertRow(db, 'transactions', newTxRow('post-import', 'import'));
  const pr = db.prepare(`SELECT source, split_json, change_seq FROM transactions WHERE id = 'post-recurring'`).get() as {
    source: string;
    split_json: string;
    change_seq: number;
  };
  assert.equal(pr.source, 'recurring');
  assert.equal(pr.split_json, '[{"member_id":"m1","amount":10}]');
  assert.ok(pr.change_seq > counter0, '插入触发器应自增并回写 change_seq');
  assert.equal(pr.change_seq, counter0 + 1, '恢复后的插入触发器应按 sync_counter 连续分配序号');
  const pi = db.prepare(`SELECT change_seq FROM transactions WHERE id = 'post-import'`).get() as { change_seq: number };
  assert.equal(pi.change_seq, counter0 + 2);
  assert.equal((db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value, pi.change_seq, 'sync_counter 应等于最后一次分配的序号');
  assert.throws(() => insertRow(db, 'transactions', newTxRow('bad', 'bogus')), /CHECK constraint failed/i);
  db.prepare(`UPDATE transactions SET split_json = ? WHERE id = 'tx1'`).run('[{"member_id":"m1","amount":12.5}]');
  assert.equal((db.prepare(`SELECT split_json FROM transactions WHERE id = 'tx1'`).get() as { split_json: string }).split_json, '[{"member_id":"m1","amount":12.5}]');

  // 唯一索引仍然生效：未删除行 dedup_hash 冲突 → UNIQUE；已删除行同 hash 允许；NULL 可重复
  assert.throws(
    () => insertRow(db, 'transactions', newTxRow('dup', 'manual', { dedup_hash: 'h1' })),
    /UNIQUE constraint failed/i,
    'ux_transactions_dedup 应继续阻止未删除行的重复 dedup_hash',
  );
  insertRow(db, 'transactions', newTxRow('dup-deleted', 'manual', { dedup_hash: 'h1', deleted_at: TS2 }));
  insertRow(db, 'transactions', newTxRow('null-a', 'manual', { dedup_hash: null }));
  insertRow(db, 'transactions', newTxRow('null-b', 'manual', { dedup_hash: null }));

  // 更新触发器：普通 UPDATE 自增并回写 change_seq
  const seqBeforeUpdate = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'tx1'`).get() as { change_seq: number }).change_seq;
  const counterBeforeUpdate = (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value;
  db.prepare(`UPDATE transactions SET note = ? WHERE id = 'tx1'`).run('迁移后改备注');
  const afterUpdate = db.prepare(`SELECT note, change_seq FROM transactions WHERE id = 'tx1'`).get() as { note: string; change_seq: number };
  assert.equal(afterUpdate.note, '迁移后改备注');
  assert.ok(afterUpdate.change_seq > Math.max(seqBeforeUpdate, counterBeforeUpdate), '更新触发器应重新分配 change_seq');
  assert.equal((db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value, afterUpdate.change_seq);
  db.close();
});

/* ========================================================================== */
/* 3. 半升级库：有 split_json + 旧 CHECK                                       */
/* ========================================================================== */

check('半升级库（已有 split_json + 旧 CHECK）：保留 split_json 原值与全部字段，仅放宽 CHECK，重复迁移幂等', () => {
  const db = makeOldDb({ split: true });
  insertRow(db, 'transactions', {
    id: 'half1', owner_id: 'm1', amount: 20, type: 'expense', category: '交通', trip_id: 't1', source: 'manual',
    dedup_hash: 'hh1', confirm_status: 'confirmed', note: '已拆分旧行', split_json: '[{"member_id":"m1","amount":12},{"member_id":"m2","amount":8}]',
    occurred_at: TS, created_at: TS, updated_at: TS2, deleted_at: null, change_seq: 11,
  });
  insertRow(db, 'transactions', {
    id: 'half2', owner_id: 'm1', amount: 5, type: 'expense', category: null, trip_id: null, source: 'auto_notification',
    dedup_hash: null, confirm_status: 'confirmed', note: null, split_json: null,
    occurred_at: TS, created_at: TS, updated_at: TS, deleted_at: null, change_seq: 12,
  });
  assert.throws(() => insertRow(db, 'transactions', newTxRow('pre-r', 'recurring')), /CHECK constraint failed/i, '半升级库迁移前旧 CHECK 仍应拒绝 recurring');
  const oldSql = sqlOf(db, 'transactions');
  assert.ok(oldSql.includes('split_json') && !/CHECK\s*\(\s*source\s+IN\s*\([^)]*recurring/i.test(oldSql));

  migrateTransactions(db);

  const newSql = sqlOf(db, 'transactions');
assert.deepEqual(colsOf(db, 'transactions'), NEW_TX_COLS, '半升级库迁移后列应保持 19 列新定义');
  assert.ok(hasNewSourceCheck(newSql), '半升级库迁移后 CHECK 应含四个值');
  assert.notEqual(newSql, oldSql, '半升级库应真正重建表定义');
  const rows = db.prepare(`SELECT * FROM transactions ORDER BY id ASC`).all() as Array<Record<string, unknown>>;
  assert.equal(rows.length, 2);
  assert.equal(rows[0]!.id, 'half1');
  assert.equal(rows[0]!.split_json, '[{"member_id":"m1","amount":12},{"member_id":"m2","amount":8}]', '已有 split_json 必须原值保留');
  assert.equal(rows[0]!.change_seq, 11);
  assert.equal(rows[0]!.trip_id, 't1');
  assert.equal(rows[0]!.dedup_hash, 'hh1');
  assert.equal(rows[1]!.split_json, null);
  assert.equal(rows[1]!.change_seq, 12);
  assert.ok(namesOf(db, 'index', 'transactions').includes('ux_transactions_dedup'), '唯一索引应恢复');
  assert.ok(namesOf(db, 'index', 'transactions').includes('ix_transactions_updated'), '更新时间索引应恢复');

  insertRow(db, 'transactions', newTxRow('half-recurring', 'recurring'));
  insertRow(db, 'transactions', newTxRow('half-import', 'import'));
  assert.throws(() => insertRow(db, 'transactions', newTxRow('half-bad', 'bogus')), /CHECK constraint failed/i);

  const sqlAfter = sqlOf(db, 'transactions');
  migrateTransactions(db);
  migrateTransactions(db);
  assert.equal(sqlOf(db, 'transactions'), sqlAfter, '半升级库已修好后重复迁移应 no-op');
  assert.equal((db.prepare(`SELECT split_json FROM transactions WHERE id = 'half1'`).get() as { split_json: string }).split_json, '[{"member_id":"m1","amount":12},{"member_id":"m2","amount":8}]');
  db.close();
});

/* ========================================================================== */
/* 4. 早期旧库：无 split_json / 无 change_seq / 无 trip_id                      */
/* ========================================================================== */

check('早期旧库（缺 split_json、change_seq、trip_id）：重建不因 NOT NULL 失败，缺列按默认补齐（change_seq=0、trip_id=NULL），随后 migrateChangeSeq 回填', () => {
  const db = makeOldDb({ hasChangeSeq: false, hasTrip: false });
  insertRow(db, 'transactions', {
    id: 'legacy1', owner_id: 'm1', amount: 6.5, type: 'expense', category: '餐饮', source: 'auto_notification',
    dedup_hash: 'lh1', confirm_status: 'confirmed', note: '远古行', occurred_at: TS, created_at: TS, updated_at: TS2, deleted_at: null,
  });
  assert.deepEqual(colsOf(db, 'transactions'), ['id', 'owner_id', 'amount', 'type', 'category', 'source', 'dedup_hash', 'confirm_status', 'note', 'occurred_at', 'created_at', 'updated_at', 'deleted_at']);

  assert.doesNotThrow(() => migrateTransactions(db), '缺 change_seq / trip_id 的旧表重建不应抛出 NOT NULL 或 no such column');
  assert.deepEqual(colsOf(db, 'transactions'), NEW_TX_COLS);
  const row = db.prepare(`SELECT * FROM transactions WHERE id = 'legacy1'`).get() as Record<string, unknown>;
  assert.equal(row.amount, 6.5);
  assert.equal(row.source, 'auto_notification');
  assert.equal(row.dedup_hash, 'lh1');
  assert.equal(row.note, '远古行');
  assert.equal(row.trip_id, null, '缺失的 trip_id 应补 NULL');
  assert.equal(row.split_json, null, '缺失的 split_json 应补 NULL');
  assert.equal(row.change_seq, 0, '缺失的 change_seq 应补 0（列默认值）');
  assert.ok(hasNewSourceCheck(sqlOf(db, 'transactions')));
  assert.ok(namesOf(db, 'index', 'transactions').includes('ux_transactions_dedup'));

  migrateChangeSeq(db);
  const seq = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'legacy1'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > 0, 'migrateChangeSeq 应为补齐的 0 序号回填');
  const counterAfter = (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value;
  assert.ok(counterAfter >= seq, 'sync_counter 应不小于回填后的序号');
  insertRow(db, 'transactions', newTxRow('legacy-new', 'recurring'));
  const newSeq = (db.prepare(`SELECT change_seq FROM transactions WHERE id = 'legacy-new'`).get() as { change_seq: number }).change_seq;
  assert.ok(newSeq > seq, '回填后新插入行的 change_seq 应大于旧行回填值');
  assert.equal(newSeq, counterAfter + 1, '新插入行应取迁移结束时 sync_counter + 1');
  db.close();
});

/* ========================================================================== */
/* 5. 幂等 & 最小库跳过                                                         */
/* ========================================================================== */

check('幂等：重复 migrateTransactions + migrateChangeSeq 不改表定义、行数据、已有序号与计数器；无 transactions 的最小库直接跳过', () => {
  const db = makeOldDb();
  insertRow(db, 'transactions', {
    id: 'i1', owner_id: 'm1', amount: 1, type: 'expense', category: null, trip_id: null, source: 'manual',
    dedup_hash: null, confirm_status: 'confirmed', note: null, occurred_at: TS, created_at: TS, updated_at: TS, deleted_at: null, change_seq: 21,
  });
  migrateTransactions(db);
  migrateChangeSeq(db);
  insertRow(db, 'transactions', newTxRow('i2', 'import'));
  const snap = () => ({
    sql: sqlOf(db, 'transactions'),
    rows: db.prepare(`SELECT * FROM transactions ORDER BY id ASC`).all(),
    counter: (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value,
    indexes: namesOf(db, 'index', 'transactions'),
    triggers: namesOf(db, 'trigger', 'transactions'),
  });
  const before = snap();
  migrateTransactions(db);
  migrateChangeSeq(db);
  migrateTransactions(db);
  migrateTransactions(db);
  migrateChangeSeq(db);
  migrateChangeSeq(db);
  assert.deepEqual(snap(), before, '重复迁移后表定义/数据/序号/计数器/索引/触发器应完全不变');

  const bare = new Database(':memory:');
  assert.doesNotThrow(() => migrateTransactions(bare), '无 transactions 表的最小库应直接跳过');
  assert.equal(sqlOf(bare, 'transactions'), '', '跳过时不应强行创建 transactions 表');
  bare.close();
  db.close();
});

/* ========================================================================== */
/* 6. getDb 真实启动路径（旧库文件）                                           */
/* ========================================================================== */

check('getDb 真实启动路径（旧库文件）：schema.sql → migrateTransactions → migrateChangeSeq 后旧数据保留、触发器和索引齐全、新表已建', () => {
  const upgradePath = process.env['DB_PATH'] as string;
  // 预置旧库文件：最小 members/trips + 旧版 transactions（旧 CHECK、无 split_json、有 change_seq）
  const oldFile = new Database(upgradePath);
  // 老库的 members / trips 必须带 updated_at（schema.sql 的 ix_trips_updated 等索引依赖它）
  oldFile.exec(`
    CREATE TABLE members (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, api_key_hash TEXT NOT NULL UNIQUE,
      role TEXT NOT NULL CHECK (role IN ('admin','member')), joined_at TEXT NOT NULL,
      last_seen_at TEXT, is_active INTEGER NOT NULL DEFAULT 1,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT
    );
    CREATE TABLE trips (
      id TEXT PRIMARY KEY, city_name TEXT NOT NULL, province TEXT, country TEXT, lat REAL, lng REAL,
      start_date TEXT NOT NULL, end_date TEXT, notes TEXT, photo_urls_json TEXT,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT, change_seq INTEGER NOT NULL DEFAULT 0
    );
  `);
  insertRow(oldFile, 'members', { id: 'm1', name: '爸爸', api_key_hash: 'hash-m1', role: 'admin', joined_at: TS, created_at: TS, updated_at: TS });
  insertRow(oldFile, 'trips', { id: 't1', city_name: '成都', start_date: '2026-11-01', created_at: TS, updated_at: TS });
  oldFile.exec(oldTransactionsSql());
  insertRow(oldFile, 'transactions', {
    id: 'boot1', owner_id: 'm1', amount: 30.5, type: 'expense', category: '餐饮', trip_id: 't1', source: 'manual',
    dedup_hash: 'boot-h1', confirm_status: 'confirmed', note: '升级前账单', occurred_at: '2026-11-20T00:00:00.000Z',
    created_at: '2026-11-20T00:00:00.000Z', updated_at: '2026-11-20T01:00:00.000Z', deleted_at: null, change_seq: 5,
  });
  insertRow(oldFile, 'transactions', {
    id: 'boot2', owner_id: 'm1', amount: 9.9, type: 'expense', category: null, trip_id: null, source: 'auto_notification',
    dedup_hash: null, confirm_status: 'pending', note: null, occurred_at: '2026-11-21T00:00:00.000Z',
    created_at: '2026-11-21T00:00:00.000Z', updated_at: '2026-11-21T00:00:00.000Z', deleted_at: null, change_seq: 9,
  });
  oldFile.close();

  const db = getDb();
  try {
assert.deepEqual(colsOf(db, 'transactions'), NEW_TX_COLS, 'getDb 启动后 transactions 应为新 19 列');
    assert.ok(hasNewSourceCheck(sqlOf(db, 'transactions')), 'getDb 启动后 source CHECK 应为四个值');
    const rows = db.prepare(`SELECT * FROM transactions ORDER BY id ASC`).all() as Array<Record<string, unknown>>;
    assert.equal(rows.length, 2);
    assert.equal(rows[0]!.id, 'boot1');
    assert.equal(rows[0]!.amount, 30.5);
    assert.equal(rows[0]!.trip_id, 't1');
    assert.equal(rows[0]!.dedup_hash, 'boot-h1');
    assert.equal(rows[0]!.note, '升级前账单');
    assert.equal(rows[0]!.split_json, null);
    assert.equal(rows[0]!.change_seq, 5, '启动迁移后旧行 change_seq 5 应保留');
    assert.equal(rows[1]!.source, 'auto_notification');
    assert.equal(rows[1]!.change_seq, 9, '启动迁移后旧行 change_seq 9 应保留');

    const idx = namesOf(db, 'index', 'transactions');
    for (const n of ['ux_transactions_dedup', 'ix_transactions_updated', 'ix_transactions_change_seq']) {
      assert.ok(idx.includes(n), `getDb 启动后应存在索引 ${n}，实际：${idx.join(',')}`);
    }
    assert.deepEqual(namesOf(db, 'trigger', 'transactions'), ['trg_transactions_change_seq_ai', 'trg_transactions_change_seq_au'], 'getDb 启动后应重建 change_seq 触发器');

    for (const t of ['recurring_rules', 'family_photos', 'focus_sessions']) {
      const cols = colsOf(db, t);
      for (const c of ['created_at', 'updated_at', 'deleted_at', 'change_seq']) {
        assert.ok(cols.includes(c), `新表 ${t} 应含列 ${c}`);
      }
      assert.ok(namesOf(db, 'trigger', t).includes(`trg_${t}_change_seq_ai`), `新表 ${t} 应有 change_seq 插入触发器`);
      assert.ok(namesOf(db, 'trigger', t).includes(`trg_${t}_change_seq_au`), `新表 ${t} 应有 change_seq 更新触发器`);
      assert.ok(namesOf(db, 'index', t).includes(`ix_${t}_change_seq`), `新表 ${t} 应有 change_seq 索引`);
    }

    insertRow(db, 'transactions', newTxRow('boot-recurring', 'recurring', { split_json: '[{"member_id":"m1","amount":10}]' }));
    const nr = db.prepare(`SELECT change_seq, split_json FROM transactions WHERE id = 'boot-recurring'`).get() as { change_seq: number; split_json: string };
    assert.ok(nr.change_seq > 9, 'getDb 启动后插入触发器应分配大于历史最大值的 change_seq');
    assert.equal(nr.split_json, '[{"member_id":"m1","amount":10}]');
    assert.throws(() => insertRow(db, 'transactions', newTxRow('boot-bad', 'bogus')), /CHECK constraint failed/i);
  } finally {
    closeDb();
  }
});

/* ========================================================================== */

console.log(`\ncheck-tx-migrate: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.log(`  - ${f.split('\n')[0]}`);
  process.exitCode = 1;
}
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // 临时目录清理失败不影响断言结果
}
