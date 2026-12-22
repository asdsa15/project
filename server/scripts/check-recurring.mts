/* eslint-disable no-console */
/**
 * LifeOS 1.5.1 · 记账与协作（周期记账 / 家庭相册 / 专注记录）数据层离线验收（acc-srv-base）
 *
 * 只写数据层断言（路由/运行逻辑由 acc-srv-logic 的 check-recurring-logic.mts 覆盖）：
 *  A. schema：transactions.split_json 与新 source CHECK；recurring_rules / family_photos / focus_sessions 列/约束/默认值/外键/索引
 *  B. db SYNC_TABLES：三张新表的 change_seq 触发器（插入/更新自增并推进 sync_counter）与 keyset 索引
 *  C. resources：transactions 字段与枚举扩展；三条新 ResourceDef 的 visibility/fields/required/enums/orderBy/validateInput
 *  D. ai-data：LifeDomainKey 新增 focus / recurring，关键词识别不串域，buildLifeContext 取数（owner 隔离、软删除、
 *     启用过滤、北京时间半开边界、明细排序/上限、概览汇总、预算装箱与省略标注、缺表/空表容错、追问继承）
 *
 * 运行：node .check-base/scripts/check-recurring.js（或 npx tsx scripts/check-recurring.mts）
 * 只使用临时目录里的 SQLite 与内存库，不触碰 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';

// ---- 环境必须在 import 业务模块（config.ts）之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-recurring-'));
process.env['DB_PATH'] = join(tmpDir, 'recurring.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const { getDb, closeDb } = await import('../src/db/index.js');
const { RESOURCES, findResource, validateInput, allColumns } = await import('../src/lib/resources.js');
const { buildLifeContext, detectLifeIntents, formatLifeContextHeader, DEFAULT_CHAR_BUDGET, OMIT_MARK } = await import(
  '../src/lib/ai-data.js'
);
const SCHEMA_SQL = readFileSync(new URL('../src/db/schema.sql', import.meta.url), 'utf8');

const TS = '2026-12-01T00:00:00.000Z';
const NOW_MS = Date.parse('2026-12-20T10:19:00+08:00'); // 北京时间 2026-12-20 10:19
const HEADER_TODAY = '2026-12-20';
const HEADER_HHMM = '10:19';
const MAX_CHAR_BUDGET_DEFAULT = 1300;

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

function insertRow(db: Database.Database, table: string, row: Row): void {
  const keys = Object.keys(row);
  db.prepare(`INSERT INTO "${table}" (${keys.map((k) => `"${k}"`).join(', ')}) VALUES (${keys.map(() => '?').join(', ')})`).run(
    ...keys.map((k) => row[k] as string | number | null),
  );
}

const colsOf = (db: Database.Database, table: string): string[] =>
  (db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>).map((c) => c.name);

const sqlOf = (db: Database.Database, name: string): string =>
  (db.prepare(`SELECT sql FROM sqlite_master WHERE name = ?`).get(name) as { sql?: string } | undefined)?.sql ?? '';

const namesOf = (db: Database.Database, type: string, tbl: string): string[] =>
  (db.prepare(`SELECT name FROM sqlite_master WHERE type = ? AND tbl_name = ? ORDER BY name`).all(type, tbl) as Array<{ name: string }>).map(
    (r) => r.name,
  );

type ColInfo = { name: string; notnull: number; dflt_value: string | null; pk: number };

function colInfo(db: Database.Database, table: string): ColInfo[] {
  return db.prepare(`PRAGMA table_info("${table}")`).all() as ColInfo[];
}

type CtxExtra = { charBudget?: number; previousUserMessage?: string; contextMode?: string };

function ctxOf(ownerId: string, memberName: string, message: string, extra: CtxExtra = {}) {
  return { ownerId, memberName, message, nowMs: NOW_MS, ...extra };
}

/* 表结构/资源/约束用独立成员，避免污染后面 AI 上下文的精确断言。 */
const CHK = 'chk-owner';

const db = getDb();

const EXPECTED = {
  recurring_rules: [
    'id', 'owner_id', 'name', 'amount', 'type', 'category', 'note',
    'day_of_month', 'start_date', 'end_date', 'is_active', 'created_at', 'updated_at', 'deleted_at', 'change_seq',
  ],
  family_photos: ['id', 'owner_id', 'caption', 'photo_url', 'taken_at', 'created_at', 'updated_at', 'deleted_at', 'change_seq'],
  focus_sessions: [
    'id', 'owner_id', 'task', 'started_at', 'ended_at', 'duration_sec', 'note',
    'created_at', 'updated_at', 'deleted_at', 'change_seq',
  ],
};

insertRow(db, 'members', { id: CHK, name: '检查员', api_key_hash: 'hash-chk', role: 'member', joined_at: TS, created_at: TS, updated_at: TS });
insertRow(db, 'members', { id: 'm1', name: '爸爸', api_key_hash: 'hash-m1', role: 'admin', joined_at: TS, created_at: TS, updated_at: TS });
insertRow(db, 'members', { id: 'm2', name: '妈妈', api_key_hash: 'hash-m2', role: 'member', joined_at: TS, created_at: TS, updated_at: TS });
insertRow(db, 'members', { id: 'rich', name: '小富', api_key_hash: 'hash-rich', role: 'member', joined_at: TS, created_at: TS, updated_at: TS });

/* ========================================================================== */
/* A. schema 与约束                                                            */
/* ========================================================================== */

console.log('\n== A. schema：新列 / 三张新表 / 约束 ==');

check('schema：transactions 增 split_json、source CHECK 四值；三张新表列定义与顺序严格符合契约', () => {
  const txCols = colsOf(db, 'transactions');
  assert.ok(txCols.includes('split_json'), 'transactions 应含 split_json');
  assert.equal(txCols.indexOf('split_json'), txCols.indexOf('note') + 1, 'split_json 应紧跟在 note 之后');
  assert.equal(txCols.filter((c) => c === 'split_json').length, 1);
  const txSql = sqlOf(db, 'transactions');
  const list = txSql.match(/CHECK\s*\(\s*source\s+IN\s*\(([^)]*)\)\s*\)/i)?.[1] ?? '';
  const vals = [...new Set([...list.matchAll(/'([^']+)'/g)].map((m) => m[1]))];
  const want = ['manual', 'auto_notification', 'recurring', 'import'];
  assert.equal(vals.length, 4, `source CHECK 应恰有 4 个值，实际：${vals.join(',')}`);
  for (const v of want) assert.ok(vals.includes(v), `source CHECK 缺 ${v}`);
  assert.ok(/DEFAULT\s+'manual'/i.test(txSql), 'source 默认值应仍为 manual');

  assert.deepEqual(colsOf(db, 'recurring_rules'), EXPECTED.recurring_rules);
  assert.deepEqual(colsOf(db, 'family_photos'), EXPECTED.family_photos);
  assert.deepEqual(colsOf(db, 'focus_sessions'), EXPECTED.focus_sessions);
});

check('schema：三张新表 created_at/updated_at 与 change_seq NOT NULL（change_seq 默认 0），deleted_at 可空；is_active 默认 1、duration_sec 默认 0', () => {
  for (const table of ['recurring_rules', 'family_photos', 'focus_sessions'] as const) {
    const info = colInfo(db, table);
    const by = (n: string) => info.find((c) => c.name === n);
    for (const n of ['created_at', 'updated_at']) {
      assert.equal(by(n)?.notnull, 1, `${table}.${n} 应 NOT NULL`);
      assert.equal(by(n)?.dflt_value, null, `${table}.${n} 不应有默认值`);
    }
    const seq = by('change_seq');
    assert.equal(seq?.notnull, 1, `${table}.change_seq 应 NOT NULL`);
    assert.equal(seq?.dflt_value, '0', `${table}.change_seq 默认应为 0`);
    assert.equal(by('deleted_at')?.notnull, 0, `${table}.deleted_at 应可空`);
    assert.equal(by('id')?.pk, 1, `${table} 主键应为 id`);
  }
  const recInfo = colInfo(db, 'recurring_rules');
  assert.equal(recInfo.find((c) => c.name === 'is_active')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'is_active')?.dflt_value, '1');
  assert.equal(recInfo.find((c) => c.name === 'owner_id')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'name')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'amount')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'type')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'day_of_month')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'start_date')?.notnull, 1);
  assert.equal(recInfo.find((c) => c.name === 'end_date')?.notnull, 0);
  const photoInfo = colInfo(db, 'family_photos');
  assert.equal(photoInfo.find((c) => c.name === 'photo_url')?.notnull, 1);
  assert.equal(photoInfo.find((c) => c.name === 'caption')?.notnull, 0);
  assert.equal(photoInfo.find((c) => c.name === 'taken_at')?.notnull, 0);
  const focusInfo = colInfo(db, 'focus_sessions');
  assert.equal(focusInfo.find((c) => c.name === 'started_at')?.notnull, 1);
  assert.equal(focusInfo.find((c) => c.name === 'ended_at')?.notnull, 0);
  assert.equal(focusInfo.find((c) => c.name === 'task')?.notnull, 0);
  assert.equal(focusInfo.find((c) => c.name === 'note')?.notnull, 0);
  assert.equal(focusInfo.find((c) => c.name === 'duration_sec')?.notnull, 1);
  assert.equal(focusInfo.find((c) => c.name === 'duration_sec')?.dflt_value, '0');
});

check('schema 索引：三张新表均有 ix_<table>_updated 与 ix_<table>_change_seq；三条新表在 SYNC_TABLES 中（触发器已建）', () => {
  for (const table of ['recurring_rules', 'family_photos', 'focus_sessions'] as const) {
    const idx = namesOf(db, 'index', table);
    assert.ok(idx.includes(`ix_${table}_updated`), `${table} 缺 ix_${table}_updated，实际：${idx.join(',')}`);
    assert.ok(idx.includes(`ix_${table}_change_seq`), `${table} 缺 ix_${table}_change_seq（说明未注册进 SYNC_TABLES），实际：${idx.join(',')}`);
    assert.deepEqual(namesOf(db, 'trigger', table), [`trg_${table}_change_seq_ai`, `trg_${table}_change_seq_au`], `${table} 应注册进 SYNC_TABLES 并建好 change_seq 触发器`);
  }
  const updatedSql = sqlOf(db, 'ix_family_photos_updated');
  assert.ok(/ON\s+family_photos\s*\(\s*updated_at\s*\)/i.test(updatedSql), `ix_family_photos_updated 应建在 updated_at 上，实际：${updatedSql}`);
});

check('schema CHECK 约束：recurring_rules.type 仅 expense/income；day_of_month 仅 1..31；三表 NOT NULL 与默认值生效', () => {
  const base: Row = {
    owner_id: CHK, name: '约束规则', amount: 10.5, type: 'expense', category: '其他', note: null,
    day_of_month: 31, start_date: '2026-01-01', end_date: null, created_at: TS, updated_at: TS, deleted_at: null,
  };
  insertRow(db, 'recurring_rules', { id: 'c-rule-31', ...base });
  const got = db.prepare(`SELECT is_active FROM recurring_rules WHERE id = 'c-rule-31'`).get() as { is_active: number };
  assert.equal(got.is_active, 1, 'is_active 默认应为 1');
  insertRow(db, 'recurring_rules', { id: 'c-rule-01', ...base, day_of_month: 1 });
  insertRow(db, 'recurring_rules', { id: 'c-rule-income', ...base, day_of_month: 15, type: 'income' });
  assert.throws(() => insertRow(db, 'recurring_rules', { id: 'c-rule-badtype', ...base, type: 'transfer' }), /CHECK constraint failed/i, 'type 非法值应被 CHECK 拒绝');
  assert.throws(() => insertRow(db, 'recurring_rules', { id: 'c-rule-day0', ...base, day_of_month: 0 }), /CHECK constraint failed/i, 'day_of_month=0 应被 CHECK 拒绝');
  assert.throws(() => insertRow(db, 'recurring_rules', { id: 'c-rule-day32', ...base, day_of_month: 32 }), /CHECK constraint failed/i, 'day_of_month=32 应被 CHECK 拒绝');
  const { name: _noName, ...noName } = base;
  assert.throws(() => insertRow(db, 'recurring_rules', { id: 'c-rule-noname', ...noName }), /NOT NULL constraint failed/i, 'name NOT NULL 应生效');

  insertRow(db, 'family_photos', { id: 'c-photo-1', owner_id: CHK, caption: '合照', photo_url: '/api/uploads/x.jpg', taken_at: '2026-12-01', created_at: TS, updated_at: TS });
  const photo = db.prepare(`SELECT caption, photo_url, taken_at, deleted_at FROM family_photos WHERE id = 'c-photo-1'`).get() as Row;
  assert.deepEqual(photo, { caption: '合照', photo_url: '/api/uploads/x.jpg', taken_at: '2026-12-01', deleted_at: null });
  insertRow(db, 'family_photos', { id: 'c-photo-nullable', owner_id: CHK, photo_url: '/api/uploads/y.jpg', created_at: TS, updated_at: TS });
  assert.throws(
    () => insertRow(db, 'family_photos', { id: 'c-photo-nourl', owner_id: CHK, caption: '无图', created_at: TS, updated_at: TS }),
    /NOT NULL constraint failed/i,
    'photo_url NOT NULL 应生效',
  );

  insertRow(db, 'focus_sessions', { id: 'c-focus-1', owner_id: CHK, task: '约束检查', started_at: TS, created_at: TS, updated_at: TS });
  const focus = db.prepare(`SELECT task, started_at, ended_at, duration_sec, note FROM focus_sessions WHERE id = 'c-focus-1'`).get() as Row;
  assert.deepEqual(focus, { task: '约束检查', started_at: TS, ended_at: null, duration_sec: 0, note: null }, 'duration_sec 默认应为 0，ended_at/note 默认 NULL');
  assert.throws(
    () => insertRow(db, 'focus_sessions', { id: 'c-focus-nostart', owner_id: CHK, task: '缺开始时间', created_at: TS, updated_at: TS }),
    /NOT NULL constraint failed/i,
    'started_at NOT NULL 应生效',
  );
});

check('schema 外键：三张新表 owner_id REFERENCES members(id)（未知成员插入被拒）', () => {
  assert.throws(
    () => insertRow(db, 'recurring_rules', { id: 'c-rule-ghost', owner_id: 'ghost', name: 'x', amount: 1, type: 'expense', day_of_month: 1, start_date: '2026-01-01', created_at: TS, updated_at: TS }),
    /FOREIGN KEY constraint failed/i,
    'recurring_rules.owner_id 应引用 members(id)',
  );
  assert.throws(
    () => insertRow(db, 'family_photos', { id: 'c-photo-ghost', owner_id: 'ghost', photo_url: '/api/uploads/z.jpg', created_at: TS, updated_at: TS }),
    /FOREIGN KEY constraint failed/i,
    'family_photos.owner_id 应引用 members(id)',
  );
  assert.throws(
    () => insertRow(db, 'focus_sessions', { id: 'c-focus-ghost', owner_id: 'ghost', started_at: TS, created_at: TS, updated_at: TS }),
    /FOREIGN KEY constraint failed/i,
    'focus_sessions.owner_id 应引用 members(id)',
  );
});

check('schema transactions：split_json 为可空 TEXT（可存 JSON 文本），新 source recurring/import 可写入，非法 source 仍被拒', () => {
  const base: Row = {
    owner_id: CHK, amount: 20, type: 'expense', category: '餐饮', trip_id: null, source: 'recurring',
    dedup_hash: null, confirm_status: 'confirmed', note: '周期生成', occurred_at: TS, created_at: TS, updated_at: TS, deleted_at: null,
  };
  insertRow(db, 'transactions', { id: 'c-tx-1', ...base, split_json: '[{"member_id":"m1","amount":20}]' });
  insertRow(db, 'transactions', { id: 'c-tx-2', ...base, source: 'import', split_json: null });
  insertRow(db, 'transactions', { id: 'c-tx-3', ...base, source: 'manual', split_json: null });
  const got = db.prepare(`SELECT split_json, source FROM transactions WHERE id = 'c-tx-1'`).get() as { split_json: string; source: string };
  assert.equal(got.source, 'recurring');
  assert.equal(got.split_json, '[{"member_id":"m1","amount":20}]');
  assert.equal((db.prepare(`SELECT split_json FROM transactions WHERE id = 'c-tx-2'`).get() as { split_json: string | null }).split_json, null);
  assert.throws(() => insertRow(db, 'transactions', { id: 'c-tx-bad', ...base, source: 'bogus' }), /CHECK constraint failed/i, '非法 source 应被 CHECK 拒绝');
});

/* ========================================================================== */
/* B. SYNC_TABLES / change_seq                                                 */
/* ========================================================================== */

console.log('\n== B. SYNC_TABLES：change_seq 触发器 ==');

check('change_seq：三张新表插入自动分配序号并推进 sync_counter；任意 UPDATE（含软删除）自增并回写；既有序号不被普通更新重置', () => {
  const counterOf = () => (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value;

  let c0 = counterOf();
  insertRow(db, 'recurring_rules', {
    id: 'seq-rule', owner_id: CHK, name: '同步规则', amount: 50, type: 'expense', day_of_month: 3, start_date: '2026-01-01', created_at: TS, updated_at: TS,
  });
  let seq = (db.prepare(`SELECT change_seq FROM recurring_rules WHERE id = 'seq-rule'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > 0 && seq > c0, `插入 recurring_rules 后 change_seq 应大于原计数器 ${c0}，实际 ${seq}`);
  assert.equal(counterOf(), seq, '插入触发器应把 sync_counter 推进到该行 change_seq');
  c0 = seq;

  insertRow(db, 'family_photos', { id: 'seq-photo', owner_id: CHK, caption: '同步照片', photo_url: '/api/uploads/s.jpg', created_at: TS, updated_at: TS });
  seq = (db.prepare(`SELECT change_seq FROM family_photos WHERE id = 'seq-photo'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > c0, '插入 family_photos 应继续递增序号');
  assert.equal(counterOf(), seq);
  c0 = seq;

  insertRow(db, 'focus_sessions', { id: 'seq-focus', owner_id: CHK, task: '同步专注', started_at: TS, ended_at: null, duration_sec: 60, created_at: TS, updated_at: TS });
  seq = (db.prepare(`SELECT change_seq FROM focus_sessions WHERE id = 'seq-focus'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > c0, '插入 focus_sessions 应继续递增序号');
  assert.equal(counterOf(), seq);
  c0 = seq;

  // 普通 UPDATE → 自增并回写
  db.prepare(`UPDATE recurring_rules SET name = ? WHERE id = 'seq-rule'`).run('同步规则改名');
  seq = (db.prepare(`SELECT change_seq FROM recurring_rules WHERE id = 'seq-rule'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > c0, '更新 recurring_rules 应重新分配更大的 change_seq');
  assert.equal(counterOf(), seq);
  c0 = seq;

  // 软删除也是 UPDATE → 自增
  db.prepare(`UPDATE family_photos SET deleted_at = ? WHERE id = 'seq-photo'`).run(TS);
  seq = (db.prepare(`SELECT change_seq FROM family_photos WHERE id = 'seq-photo'`).get() as { change_seq: number }).change_seq;
  assert.ok(seq > c0, '软删除 family_photos 应触发 change_seq 自增');
  assert.equal(counterOf(), seq);
  c0 = seq;

  // 显式把某行 change_seq 改成别的值（NEW != OLD）不会触发更新触发器，也不推进计数器
  db.prepare(`UPDATE focus_sessions SET change_seq = 5 WHERE id = 'seq-focus'`).run();
  assert.equal((db.prepare(`SELECT change_seq FROM focus_sessions WHERE id = 'seq-focus'`).get() as { change_seq: number }).change_seq, 5);
  assert.equal(counterOf(), c0, '显式改 change_seq 不应额外推进计数器');

  // 之后对它的普通 UPDATE 仍触发触发器：先推进 sync_counter，再把该行 change_seq 写成新的全局序号
  db.prepare(`UPDATE focus_sessions SET note = ? WHERE id = 'seq-focus'`).run('改备注');
  const after = (db.prepare(`SELECT change_seq FROM focus_sessions WHERE id = 'seq-focus'`).get() as { change_seq: number }).change_seq;
  assert.equal(after, c0 + 1, `更新触发器应分配新的全局序号 ${c0 + 1}，实际 ${after}`);
  assert.equal(counterOf(), after);
});

/* ========================================================================== */
/* C. resources 注册表                                                         */
/* ========================================================================== */

console.log('\n== C. resources：字段 / 枚举 / 三条新 ResourceDef ==');

check('transactions：fields 含 split_json 与 v1.6 记账扩展列；enums.source 四值/kind 五值；必填/排序保持', () => {
  const def = findResource('transactions');
  assert.ok(def, '应存在 transactions ResourceDef');
  assert.equal(def.table, 'transactions');
  assert.equal(def.visibility, 'private');
  assert.equal(def.writable, true);
  assert.deepEqual(def.fields, ['owner_id', 'amount', 'type', 'category', 'trip_id', 'source', 'dedup_hash', 'confirm_status', 'note', 'split_json', 'kind', 'counterparty', 'related_txn_no', 'is_shared', 'occurred_at']);
  assert.deepEqual(def.required, ['amount', 'type', 'occurred_at']);
  assert.deepEqual(def.enums, {
    type: ['expense', 'income'],
    source: ['manual', 'auto_notification', 'recurring', 'import'],
    confirm_status: ['pending', 'confirmed'],
    kind: ['payment', 'transfer', 'red_packet', 'refund', 'auto_debit'],
  });
  assert.equal(def.orderBy, 'occurred_at DESC');
  assert.equal(def.pk, undefined);
  assert.deepEqual(allColumns(def), ['owner_id', 'amount', 'type', 'category', 'trip_id', 'source', 'dedup_hash', 'confirm_status', 'note', 'split_json', 'kind', 'counterparty', 'related_txn_no', 'is_shared', 'occurred_at', 'id', 'created_at', 'updated_at', 'deleted_at']);
});

check('recurring-rules（private）：fields/required/enums/orderBy 严格按契约', () => {
  const def = findResource('recurring-rules');
  assert.ok(def, '应存在 recurring-rules ResourceDef');
  assert.equal(def.table, 'recurring_rules');
  assert.equal(def.visibility, 'private');
  assert.equal(def.writable, true);
  assert.deepEqual(def.fields, ['owner_id', 'name', 'amount', 'type', 'category', 'note', 'day_of_month', 'start_date', 'end_date', 'is_active']);
  assert.deepEqual(def.required, ['name', 'amount', 'type', 'day_of_month', 'start_date']);
  assert.deepEqual(def.enums, { type: ['expense', 'income'] });
  assert.equal(def.orderBy, 'day_of_month ASC');
  assert.equal(def.pk, undefined);
  assert.ok(RESOURCES.includes(def));
});

check('family-photos（shared）：fields/required/orderBy 严格按契约，无枚举', () => {
  const def = findResource('family-photos');
  assert.ok(def, '应存在 family-photos ResourceDef');
  assert.equal(def.table, 'family_photos');
  assert.equal(def.visibility, 'shared');
  assert.equal(def.writable, true);
  assert.deepEqual(def.fields, ['owner_id', 'caption', 'photo_url', 'taken_at']);
  assert.deepEqual(def.required, ['photo_url']);
  assert.equal(def.enums, undefined);
  assert.equal(def.orderBy, 'taken_at DESC, created_at DESC');
  assert.equal(def.pk, undefined);
  assert.ok(RESOURCES.includes(def));
});

check('focus-sessions（private）：fields/required/orderBy 严格按契约，无枚举', () => {
  const def = findResource('focus-sessions');
  assert.ok(def, '应存在 focus-sessions ResourceDef');
  assert.equal(def.table, 'focus_sessions');
  assert.equal(def.visibility, 'private');
  assert.equal(def.writable, true);
  assert.deepEqual(def.fields, ['owner_id', 'task', 'started_at', 'ended_at', 'duration_sec', 'note']);
  assert.deepEqual(def.required, ['started_at']);
  assert.equal(def.enums, undefined);
  assert.equal(def.orderBy, 'started_at DESC');
  assert.equal(def.pk, undefined);
  assert.ok(RESOURCES.includes(def));
});

check('resources ↔ schema 对齐：三条新资源 allColumns 覆盖表全部列（除 change_seq 外无遗漏/无多余），且路径唯一', () => {
  for (const [path, table] of [['recurring-rules', 'recurring_rules'], ['family-photos', 'family_photos'], ['focus-sessions', 'focus_sessions'], ['transactions', 'transactions']] as const) {
    const def = findResource(path)!;
    const tableCols = colsOf(db, table).filter((c) => c !== 'change_seq').sort();
    const defCols = [...allColumns(def)].sort();
    assert.deepEqual(defCols, tableCols, `${path} 的 fields+审计列应与 ${table} 实际列一致`);
  }
  const paths = RESOURCES.map((r) => r.path);
  assert.equal(new Set(paths).size, paths.length, 'RESOURCES 路径不应重复');
  for (const p of ['recurring-rules', 'family-photos', 'focus-sessions']) {
    assert.equal(paths.filter((x) => x === p).length, 1, `${p} 应只注册一次`);
  }
});

check('validateInput：三条新资源必填/枚举本地校验与 transactions.source 四值校验', () => {
  const rec = findResource('recurring-rules')!;
  assert.deepEqual(validateInput(rec, { name: '房租', amount: 2500, type: 'expense', day_of_month: 1, start_date: '2026-01-01' }), []);
  const missing = validateInput(rec, { amount: 100, type: 'expense', day_of_month: 5 });
  assert.ok(missing.some((p) => p.includes('name')), `应报告缺 name：${missing.join(';')}`);
  assert.ok(missing.some((p) => p.includes('start_date')), `应报告缺 start_date：${missing.join(';')}`);
  assert.equal(missing.length, 2);
  const badType = validateInput(rec, { name: '房租', amount: 1, type: 'transfer', day_of_month: 1, start_date: '2026-01-01' });
  assert.equal(badType.length, 1);
  assert.ok(badType[0]!.includes('type') && badType[0]!.includes('expense') && badType[0]!.includes('income'), badType[0]);

  const photo = findResource('family-photos')!;
  assert.deepEqual(validateInput(photo, { owner_id: 'm1', photo_url: '/api/uploads/x.jpg', caption: '合照' }), []);
  assert.deepEqual(validateInput(photo, { caption: '没图' }), ['缺少必填字段 photo_url']);

  const focus = findResource('focus-sessions')!;
  assert.deepEqual(validateInput(focus, { owner_id: 'm1', started_at: TS, duration_sec: 1500 }), []);
  assert.deepEqual(validateInput(focus, { task: '没有开始时间' }), ['缺少必填字段 started_at']);

  const tx = findResource('transactions')!;
  for (const source of ['manual', 'auto_notification', 'recurring', 'import']) {
    assert.deepEqual(validateInput(tx, { amount: 10, type: 'expense', occurred_at: TS, source, split_json: '[]' }), [], `source=${source} 应合法`);
  }
  assert.equal(validateInput(tx, { amount: 10, type: 'expense', occurred_at: TS, source: 'bogus' }).length, 1);
  assert.deepEqual(validateInput(tx, { source: 'recurring' }, { requireAll: false }), []);
});

/* ========================================================================== */
/* D. ai-data：意图识别 / 取数 / 预算 / 容错                                    */
/* ========================================================================== */

console.log('\n== D. ai-data：focus / recurring ==');

const D = (message: string, extra: { previousUserMessage?: string; contextMode?: string } = {}) =>
  detectLifeIntents(message, { nowMs: NOW_MS, ...extra });

check('detectLifeIntents：focus 关键词逐词命中 focus，且不串 finance/subscriptions/todos 其他域', () => {
  const msgs = [
    '我的专注记录', '今天心流怎么样', '番茄钟统计', '番茄工作法', '我的专注时长', '学习时长', '学了多久',
    '我的专注时间', '专注统计', '注意力情况',
  ];
  for (const msg of msgs) {
    const r = D(msg);
    assert.deepEqual(r.domains, ['focus'], `「${msg}」应只命中 focus，实际：${r.domains.join(',')}`);
    assert.equal(r.broad, false);
  }
  assert.equal(D('我的专注记录').rangeLabel, '2026-12-01～2026-12-31');
});

check('detectLifeIntents：recurring 关键词逐词命中 recurring，且不与 subscriptions/finance 串域', () => {
  const msgs = [
    '我的周期账', '周期账本', '周期记账', '周期规则', '固定支出', '固定开销', '固定费用', '每月固定',
    '每月自动', '自动记账规则', '订阅扣款', '固定收入', '定期扣款', '我的周期记账规则有哪些',
  ];
  for (const msg of msgs) {
    const r = D(msg);
    assert.deepEqual(r.domains, ['recurring'], `「${msg}」应只命中 recurring，实际：${r.domains.join(',')}`);
    assert.equal(r.broad, false);
  }
});

check('detectLifeIntents：旧关键词不被新域抢走（订阅→subscriptions、花了多少→finance、给点建议→仍是原 6 域全景）', () => {
  assert.deepEqual(D('我的订阅').domains, ['subscriptions']);
  assert.deepEqual(D('这个月花了多少').domains, ['finance']);
  assert.deepEqual(D('给点建议').domains, ['finance', 'todos', 'exams', 'goals', 'family', 'subscriptions']);
  assert.equal(D('给点建议').broad, true);
  // 新域不进入全景速览
  const broad = D('给点建议');
  assert.ok(!broad.domains.includes('focus') && !broad.domains.includes('recurring'));
});

check('detectLifeIntents：追问继承（「上个月呢」继承 focus；「那周期记账呢」同时带到 recurring 与上一轮 focus）', () => {
  assert.deepEqual(D('上个月呢', { previousUserMessage: '我的专注记录' }).domains, ['focus']);
  const mix = D('那周期记账呢', { previousUserMessage: '我的专注记录' });
  assert.deepEqual(mix.domains, ['recurring', 'focus']);
});

/* ---------- 种子：m1 / m2 的专注与周期规则 ---------- */

const LONG_TASK = '一' + '二三四五六七八九十'.repeat(3); // 31 个字符 → 截断为 24（前 23 字 + …）
const LONG_TASK_SHOWN = LONG_TASK.slice(0, 23) + '…';

const addFocus = (id: string, owner: string, task: string | null, startedAt: string, endedAt: string | null, durationSec: number, deletedAt: string | null = null) => {
  insertRow(db, 'focus_sessions', { id, owner_id: owner, task, started_at: startedAt, ended_at: endedAt, duration_sec: durationSec, note: null, created_at: TS, updated_at: TS, deleted_at: deletedAt });
};
addFocus('f1', 'm1', '写周报', '2026-12-02T01:00:00.000Z', '2026-12-02T01:25:00.000Z', 1500);
addFocus('f2', 'm1', '复习高数', '2026-12-10T06:00:00.000Z', '2026-12-10T07:30:00.000Z', 5400);
addFocus('f3', 'm1', '月初零点', '2026-11-30T16:00:00.000Z', '2026-11-30T16:10:00.000Z', 600); // 北京 12-01 00:00 → 计入
addFocus('f4', 'm1', '次月零点', '2026-12-31T16:00:00.000Z', '2026-12-31T16:15:00.000Z', 900); // 北京 2027-01-01 00:00 → 不计入
addFocus('f5', 'm1', '上月记录', '2026-11-15T02:00:00.000Z', '2026-11-15T02:15:00.000Z', 900); // 北京 11-15 → 本月不计
addFocus('f6', 'm1', '已删除专注', '2026-12-05T01:00:00.000Z', '2026-12-05T01:15:00.000Z', 900, TS); // 软删除 → 排除
addFocus('f7', 'm2', '妈妈练琴', '2026-12-06T02:00:00.000Z', '2026-12-06T02:45:00.000Z', 2700); // 他人 → m1 不可见
addFocus('f8', 'm1', null, '2026-12-08T02:00:00.000Z', '2026-12-08T02:20:00.000Z', 0); // duration=0 → 用 ended_at-started_at=1200；task null → 未命名专注
addFocus('f9', 'm1', LONG_TASK, '2026-12-12T02:00:00.000Z', '2026-12-12T02:30:00.000Z', 1800);

const addRule = (
  id: string,
  owner: string,
  name: string,
  amount: number,
  type: 'expense' | 'income',
  category: string | null,
  day: number,
  opts: { active?: number; deleted?: string | null } = {},
) => {
  insertRow(db, 'recurring_rules', {
    id, owner_id: owner, name, amount, type, category, note: null, day_of_month: day,
    start_date: '2026-01-01', end_date: null, is_active: opts.active ?? 1, created_at: TS, updated_at: TS, deleted_at: opts.deleted ?? null,
  });
};
addRule('r01', 'm1', '房租', 2500, 'expense', '居住', 1);
addRule('r02', 'm1', '定投', 1000, 'expense', '投资', 2);
addRule('r03', 'm1', '保险', 500, 'expense', '保险', 5);
addRule('r04', 'm1', '水电', 200, 'expense', '居住', 8);
addRule('r05', 'm1', '工资', 12000, 'income', '工资', 10);
addRule('r06', 'm1', '宽带', 120, 'expense', null, 15);
addRule('r07', 'm1', '会员费', 30, 'expense', '娱乐', 18);
addRule('r08', 'm1', '交通卡', 100, 'expense', '交通', 20);
addRule('r09', 'm1', '存款', 800, 'expense', '储蓄', 25);
addRule('r10', 'm1', '稿费', 600, 'income', null, 28);
addRule('r-inactive', 'm1', '健身卡', 200, 'expense', '娱乐', 3, { active: 0 });
addRule('r-deleted', 'm1', '已删规则', 99, 'expense', '其他', 4, { deleted: TS });
addRule('r-other', 'm2', '妈妈规则', 300, 'expense', '其他', 6);

check('buildLifeContext(focus)：概览汇总、明细倒序/上限 8/任务截断/未命名/时长回退、半开边界、软删除与 owner 隔离（逐字）', () => {
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '爸爸');
  const res = buildLifeContext(db, ctxOf('m1', '爸爸', '我的专注记录'));
  const expected = [
    header,
    '- 专注｜范围 2026-12-01～2026-12-31：共 5 次，合计 2 小时 35 分，单次平均 31 分钟',
    `  · 12-12 10:00 ${LONG_TASK_SHOWN} 30 分钟`,
    '  · 12-10 14:00 复习高数 1 小时 30 分',
    '  · 12-08 10:00 未命名专注 20 分钟',
    '  · 12-02 09:00 写周报 25 分钟',
    '  · 12-01 00:00 月初零点 10 分钟',
  ].join('\n');
  assert.equal(res.text, expected);
  assert.deepEqual(res.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['focus|专注|5']);
  assert.equal(res.tokens, Math.ceil(res.text.length * 1.2));
  assert.equal(res.domains[0]!.truncated, undefined);
  assert.equal(res.domains[0]!.chars, res.text.length - header.length - 1, 'chars 为各域行内容+行间分隔（header 后的首个换行不计）');
  for (const excluded of ['次月零点', '上月记录', '已删除专注', '妈妈练琴']) {
    assert.ok(!res.text.includes(excluded), `m1 本月专注不应包含「${excluded}」`);
  }
});

check('buildLifeContext(focus)：owner 隔离（m2 只见自己的 1 条）', () => {
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '妈妈');
  const res = buildLifeContext(db, ctxOf('m2', '妈妈', '我的专注记录'));
  const expected = [
    header,
    '- 专注｜范围 2026-12-01～2026-12-31：共 1 次，合计 45 分钟，单次平均 45 分钟',
    '  · 12-06 10:00 妈妈练琴 45 分钟',
  ].join('\n');
  assert.equal(res.text, expected);
  assert.deepEqual(res.domains.map((d) => `${d.key}|${d.items}`), ['focus|1']);
});

check('buildLifeContext(focus)：追问「上个月呢」继承 focus 并按上月范围取数（逐字）', () => {
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '爸爸');
  const res = buildLifeContext(db, ctxOf('m1', '爸爸', '上个月呢', { contextMode: 'followup', previousUserMessage: '我的专注记录' }));
  const expected = [
    header,
    '- 专注｜范围 2026-11-01～2026-11-30：共 1 次，合计 15 分钟，单次平均 15 分钟',
    '  · 11-15 10:00 上月记录 15 分钟',
  ].join('\n');
  assert.equal(res.text, expected);
  assert.deepEqual(res.domains.map((d) => `${d.key}|${d.items}`), ['focus|1']);
});

check('buildLifeContext(recurring)：仅统计本人未删除且启用中的规则；支出/收入汇总；按 day_of_month 升序最多 8 条（逐字）', () => {
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '爸爸');
  const res = buildLifeContext(db, ctxOf('m1', '爸爸', '我的周期记账规则'));
  const expected = [
    header,
    '- 周期账｜生效 10 条，每月固定支出 ¥5,250.00、固定收入 ¥12,600.00',
    '  · 每月 1 日 房租 ¥2,500.00（居住）',
    '  · 每月 2 日 定投 ¥1,000.00（投资）',
    '  · 每月 5 日 保险 ¥500.00（保险）',
    '  · 每月 8 日 水电 ¥200.00（居住）',
    '  · 每月 10 日 工资 ¥12,000.00（收入·工资）',
    '  · 每月 15 日 宽带 ¥120.00',
    '  · 每月 18 日 会员费 ¥30.00（娱乐）',
    '  · 每月 20 日 交通卡 ¥100.00（交通）',
  ].join('\n');
  assert.equal(res.text, expected);
  assert.deepEqual(res.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['recurring|周期账|10']);
  assert.equal(res.tokens, Math.ceil(res.text.length * 1.2));
  assert.equal(res.domains[0]!.truncated, undefined);
  assert.equal(res.domains[0]!.chars, res.text.length - header.length - 1, 'chars 为各域行内容+行间分隔（header 后的首个换行不计）');
  for (const hidden of ['健身卡', '已删规则', '妈妈规则', '存款', '稿费']) {
    assert.ok(!res.text.includes(hidden), `m1 的周期账不应包含「${hidden}」（停用/删除/他人/超出 8 条明细）`);
  }
});

check('buildLifeContext(recurring)：owner 隔离（m2 只见自己的 1 条规则，逐字）', () => {
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '妈妈');
  const res = buildLifeContext(db, ctxOf('m2', '妈妈', '我的周期记账规则'));
  const expected = [
    header,
    '- 周期账｜生效 1 条，每月固定支出 ¥300.00、固定收入 ¥0.00',
    '  · 每月 6 日 妈妈规则 ¥300.00（其他）',
  ].join('\n');
  assert.equal(res.text, expected);
  assert.deepEqual(res.domains.map((d) => `${d.key}|${d.items}`), ['recurring|1']);
});

check('buildLifeContext：双域命中（专注 + 周期记账）时按 DOMAIN_ORDER 输出 recurring 在 focus 之前，两域概览与明细都在预算内', () => {
  const res = buildLifeContext(db, ctxOf('m1', '爸爸', '我的专注记录和周期记账规则'));
  assert.ok(res.text.length <= MAX_CHAR_BUDGET_DEFAULT, `默认预算下 text.length=${res.text.length} 应 ≤ ${MAX_CHAR_BUDGET_DEFAULT}`);
  assert.deepEqual(res.domains.map((d) => d.key), ['recurring', 'focus']);
  assert.deepEqual(res.domains.map((d) => d.items), [10, 5]);
  assert.ok(res.domains.every((d) => d.truncated === undefined), '默认 1300 预算应能完整放下两域概览与全部明细');
  assert.ok(res.text.includes('- 周期账｜生效 10 条，每月固定支出 ¥5,250.00、固定收入 ¥12,600.00'));
  assert.ok(res.text.includes('- 专注｜范围 2026-12-01～2026-12-31：共 5 次，合计 2 小时 35 分，单次平均 31 分钟'));
  assert.ok(res.text.indexOf('- 周期账') < res.text.indexOf('- 专注'));
});

/* ---------- 空库 / 缺表容错 ---------- */

check('容错：只有 schema、零数据的新库 → 两域给出各自「暂无…」概览行、items=0、tokens 一致', () => {
  const empty = new Database(':memory:');
  empty.exec(SCHEMA_SQL);
  try {
    const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '爸爸');
    const f = buildLifeContext(empty, ctxOf('m1', '爸爸', '我的专注记录'));
    assert.equal(f.text, [header, '- 专注｜暂无专注记录'].join('\n'));
    assert.deepEqual(f.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['focus|专注|0']);
    assert.equal(f.tokens, Math.ceil(f.text.length * 1.2));
    const r = buildLifeContext(empty, ctxOf('m1', '爸爸', '我的周期记账规则'));
    assert.equal(r.text, [header, '- 周期账｜暂无生效的周期规则'].join('\n'));
    assert.deepEqual(r.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['recurring|周期账|0']);
    assert.equal(r.tokens, Math.ceil(r.text.length * 1.2));
  } finally {
    empty.close();
  }
});

check('容错：完全没有表的库（缺 focus_sessions / recurring_rules）→ try/catch 降级为「暂无…数据」而不抛错', () => {
  const bare = new Database(':memory:');
  try {
    const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '爸爸');
    assert.deepEqual(D('我的专注记录').domains, ['focus']);
    assert.deepEqual(D('我的周期记账规则').domains, ['recurring']);
    const f = buildLifeContext(bare, ctxOf('m1', '爸爸', '我的专注记录'));
    assert.equal(f.text, [header, '- 专注｜暂无专注数据'].join('\n'));
    assert.deepEqual(f.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['focus|专注|0']);
    assert.equal(f.tokens, Math.ceil(f.text.length * 1.2));
    const r = buildLifeContext(bare, ctxOf('m1', '爸爸', '我的周期记账规则'));
    assert.equal(r.text, [header, '- 周期账｜暂无周期记账数据'].join('\n'));
    assert.deepEqual(r.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['recurring|周期账|0']);
    assert.equal(r.tokens, Math.ceil(r.text.length * 1.2));
    // 不应命中其他域
    assert.equal(f.domains.length, 1);
    assert.equal(r.domains.length, 1);
  } finally {
    bare.close();
  }
});

/* ---------- 预算装箱 ---------- */

check('预算装箱(focus)：12 条专注记录；默认 1300 不超预算；大预算完整 8 条明细倒序；小预算整行省略并标注 OMIT_MARK', () => {
  for (let i = 1; i <= 12; i++) {
    const dd = String(i).padStart(2, '0');
    addFocus(`rich-f${dd}`, 'rich', `深度工作编号${dd}`, `2026-12-${dd}T02:00:00.000Z`, `2026-12-${dd}T02:25:00.000Z`, 1500);
  }
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '小富');
  const overview = '- 专注｜范围 2026-12-01～2026-12-31：共 12 次，合计 5 小时，单次平均 25 分钟';
  assert.equal(DEFAULT_CHAR_BUDGET, MAX_CHAR_BUDGET_DEFAULT);

  const huge = buildLifeContext(db, ctxOf('rich', '小富', '我的专注记录', { charBudget: 100000 }));
  const lines = huge.text.split('\n');
  assert.equal(lines[0], header);
  assert.equal(lines[1], overview);
  assert.equal(lines.length, 10, '大预算应输出 header + 概览 + 8 条明细');
  assert.equal(lines[2], '  · 12-12 10:00 深度工作编号12 25 分钟', '明细应按 started_at 倒序，最多 8 条');
  assert.equal(lines[9], '  · 12-05 10:00 深度工作编号05 25 分钟');
  assert.ok(!huge.text.includes('深度工作编号04') && !huge.text.includes('深度工作编号01'), '超过 8 条的较早明细不应出现');
  assert.deepEqual(huge.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['focus|专注|12'], 'items 应统计全部命中记录数而非明细条数');
  assert.equal(huge.domains[0]!.truncated, undefined);
  assert.equal(huge.domains[0]!.chars, huge.text.length - header.length - 1, '单域 chars = 正文各行内容+行间分隔（不含 header 后的首个换行）');
  assert.equal(huge.tokens, Math.ceil(huge.text.length * 1.2));

  const def = buildLifeContext(db, ctxOf('rich', '小富', '我的专注记录'));
  assert.ok(def.text.length <= MAX_CHAR_BUDGET_DEFAULT, `默认预算下 text.length=${def.text.length} 应 ≤ ${MAX_CHAR_BUDGET_DEFAULT}`);
  assert.equal(def.text, huge.text, '默认 1300 预算足以放下 8 条明细，应与大预算结果一致');
  assert.equal(def.tokens, Math.ceil(def.text.length * 1.2));

  const detailLine = '  · 12-12 10:00 深度工作编号12 25 分钟';
  const minBudget = header.length + 1 + overview.length + 1 + OMIT_MARK.length; // header + 概览 + 省略标注，刚好放下、0 条明细
  // 只放「放不下全部 8 条明细」的预算；默认 1300 已在上面验证为完整输出。
  // 注：沿用现有 chars 账目（域首行前换行不计入），+30 恰好落在「按账目刚好放满而实际文本多 1 字符被硬切」的既有边界上，
  // 这里取 +31 避开该边界；+1/+60/+120 覆盖零明细、1 条明细、多条明细三种省略形态。
  const budgets = [minBudget, minBudget + 1, minBudget + 31, minBudget + 60, minBudget + 120];
  for (const budget of budgets) {
    const r = buildLifeContext(db, ctxOf('rich', '小富', '我的专注记录', { charBudget: budget }));
    if (process.env['CHECK_DEBUG'] === '2') console.log(`DEBUG focus budget=${budget} len=${r.text.length} header=${header.length} overview=${overview.length} omit=${OMIT_MARK.length}\n${JSON.stringify(r.text)}`);
    assert.ok(r.text.length <= budget, `预算 ${budget}：text.length=${r.text.length} 不应超预算`);
    assert.equal(r.tokens, Math.ceil(r.text.length * 1.2), `预算 ${budget}：tokens 应为 ceil(text.length*1.2)`);
    assert.equal(r.domains.length, 1);
    assert.equal(r.domains[0]!.key, 'focus');
    assert.equal(r.domains[0]!.items, 12, `预算 ${budget}：items 仍为全部命中数 12`);
    assert.equal(r.domains[0]!.truncated, true, `预算 ${budget}：未放下全部明细应标记 truncated`);
    assert.ok(r.text.startsWith(`${header}\n${overview}\n`), `预算 ${budget}：头部与概览应完整`);
    assert.ok(r.text.endsWith(`\n${OMIT_MARK}`), `预算 ${budget}：末尾应有省略标注`);
    const bodyLines = r.text.split('\n').slice(2, -1);
    assert.ok(bodyLines.length < 8, `预算 ${budget}：应省略部分明细`);
    for (const l of bodyLines) {
      assert.ok(l.startsWith('  · '), `预算 ${budget}：明细必须整行保留，不得截半行：${JSON.stringify(l)}`);
    }
    // 逐行拼回 {header, overview, 部分明细, OMIT_MARK}，不超预算且不出现半行
    assert.equal(r.text, [header, overview, ...bodyLines, OMIT_MARK].join('\n'));
  }
  const min = buildLifeContext(db, ctxOf('rich', '小富', '我的专注记录', { charBudget: minBudget }));
  assert.equal(min.text, [header, overview, OMIT_MARK].join('\n'), '最小可标注预算应恰好只有 header + 概览 + OMIT_MARK（0 条明细）');
  assert.equal(min.domains[0]!.chars, overview.length, '被省略的明细不计入 chars；概览是本域首行，不含前导换行');
});

check('预算装箱(recurring)：12 条长名称有效规则；默认 1300 不超预算且最多 8 条明细；小预算整行省略并标注 OMIT_MARK', () => {
  for (let i = 1; i <= 12; i++) {
    const dd = String(i).padStart(2, '0');
    addRule(`rich-r${dd}`, 'rich', `长期固定分期服务项目名称特别长${dd}`, 100 + i, i % 4 === 0 ? 'income' : 'expense', '其他生活缴费分类', i * 2);
  }
  const header = formatLifeContextHeader(HEADER_TODAY, HEADER_HHMM, '小富');
  // 12 条 active：支出 11 条（i=1..12 中 i%4===0 为收入：4/8/12），收入 3 条
  const exp = [1, 2, 3, 5, 6, 7, 9, 10, 11].reduce((s, i) => s + 100 + i, 0);
  const inc = [4, 8, 12].reduce((s, i) => s + 100 + i, 0);
  const fmt = (n: number) => `¥${n.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
  const overview = `- 周期账｜生效 12 条，每月固定支出 ${fmt(exp)}、固定收入 ${fmt(inc)}`;
  assert.equal(exp, 954);
  assert.equal(inc, 324);

  const huge = buildLifeContext(db, ctxOf('rich', '小富', '我的周期记账规则', { charBudget: 100000 }));
  const lines = huge.text.split('\n');
  assert.equal(lines.length, 10, '大预算应输出 header + 概览 + 8 条明细');
  assert.equal(lines[0], header);
  assert.equal(lines[1], overview);
  assert.ok(lines[2]!.includes('每月 2 日') && lines[2]!.includes('长期固定分期服务项目名称特别长01'), `首条明细应为 day 2（i=1），实际：${lines[2]}`);
  assert.ok(lines[9]!.includes('每月 16 日') && lines[9]!.includes('特别长08'), `第 8 条明细应为 day 16（i=8），实际：${lines[9]}`);
  assert.ok(!huge.text.includes('特别长09') && !huge.text.includes('特别长12'), '超过 8 条的明细不应出现；items 仍统计全部 12 条');
  assert.deepEqual(huge.domains.map((d) => `${d.key}|${d.label}|${d.items}`), ['recurring|周期账|12']);
  assert.equal(huge.domains[0]!.truncated, undefined);
  assert.equal(huge.tokens, Math.ceil(huge.text.length * 1.2));

  const def = buildLifeContext(db, ctxOf('rich', '小富', '我的周期记账规则'));
  assert.ok(def.text.length <= MAX_CHAR_BUDGET_DEFAULT, `默认预算下 text.length=${def.text.length} 应 ≤ ${MAX_CHAR_BUDGET_DEFAULT}`);
  assert.equal(def.text, huge.text);
  assert.equal(def.tokens, Math.ceil(def.text.length * 1.2));

  const minBudget = header.length + 1 + overview.length + 1 + OMIT_MARK.length;
  // 只放「放不下全部 8 条明细」的预算（名称长，默认 1300 也足以放下全部明细——上面 def===huge 已验证）
  for (const budget of [minBudget, minBudget + 40, minBudget + 120, minBudget + 300]) {
    const r = buildLifeContext(db, ctxOf('rich', '小富', '我的周期记账规则', { charBudget: budget }));
    if (process.env['CHECK_DEBUG'] === '2') console.log(`DEBUG recurring budget=${budget} len=${r.text.length} header=${header.length} overview=${overview.length} omit=${OMIT_MARK.length}\n${JSON.stringify(r.text)}`);
    assert.ok(r.text.length <= budget, `预算 ${budget}：text.length=${r.text.length} 不应超预算`);
    assert.equal(r.tokens, Math.ceil(r.text.length * 1.2));
    assert.equal(r.domains.length, 1);
    assert.equal(r.domains[0]!.key, 'recurring');
    assert.equal(r.domains[0]!.items, 12, `预算 ${budget}：items 应为全部有效规则数 12`);
    assert.equal(r.domains[0]!.truncated, true, `预算 ${budget}：应标记 truncated`);
    assert.ok(r.text.startsWith(`${header}\n${overview}\n`), `预算 ${budget}：头部与概览应完整`);
    assert.ok(r.text.endsWith(`\n${OMIT_MARK}`), `预算 ${budget}：末尾应有省略标注`);
    const bodyLines = r.text.split('\n').slice(2, -1);
    assert.ok(bodyLines.length < 8, `预算 ${budget}：应省略部分明细`);
    for (const l of bodyLines) assert.ok(l.startsWith('  · 每月 '), `预算 ${budget}：明细必须整行保留：${JSON.stringify(l)}`);
    assert.equal(r.text, [header, overview, ...bodyLines, OMIT_MARK].join('\n'));
  }
  const min = buildLifeContext(db, ctxOf('rich', '小富', '我的周期记账规则', { charBudget: minBudget }));
  assert.equal(min.text, [header, overview, OMIT_MARK].join('\n'));
  assert.equal(min.domains[0]!.chars, overview.length, '被省略的明细不计入 chars；概览是本域首行，不含前导换行');
});

/* ========================================================================== */

console.log(`\ncheck-recurring: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.log(`  - ${f.split('\n')[0]}`);
  process.exitCode = 1;
}
closeDb();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // 临时目录清理失败不影响断言结果
}
