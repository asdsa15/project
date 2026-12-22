// 临时冒烟：验证 migrateV18 新建与旧库升级两种路径（配合 DB_PATH 指向临时文件）。
const path = require('path');
const fs = require('fs');
const Database = require(path.join(__dirname, '..', '..', 'node_modules', 'better-sqlite3'));
const dbPath = process.env.DB_PATH;
const mode = process.argv[2] || 'fresh';

if (mode === 'fresh') {
  const { getDb } = require('../../server/dist/db/index.js');
  const db = getDb();
  const has = (n) => !!db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name=?").get(n);
  const tables = ['member_chat_reads', 'automation_runs', 'reimbursements', 'reimbursement_settlements', 'asset_maintenance_plans', 'asset_maintenance_logs', 'asset_documents'];
  for (const t of tables) if (!has(t)) throw new Error('missing table ' + t);
  const cols = (t) => db.prepare('PRAGMA table_info(' + t + ')').all().map((c) => c.name);
  for (const c of ['reply_to_id', 'mentions_json', 'linked_entity_type', 'linked_entity_id']) if (!cols('family_messages').includes(c)) throw new Error('missing fm col ' + c);
  for (const c of ['source_type', 'source_id']) if (!cols('task_handoffs').includes(c)) throw new Error('missing th col ' + c);
  db.close();
  console.log('FRESH OK');
} else if (mode === 'old') {
  // 造一个「v1.7 老库」：只有旧列，没有 v18 新表/列
  const old = new Database(dbPath);
  old.exec(`
    CREATE TABLE members (id TEXT PRIMARY KEY, name TEXT NOT NULL);
    CREATE TABLE family_messages (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, author_name TEXT NOT NULL, content TEXT NOT NULL, image_url TEXT, is_pinned INTEGER NOT NULL DEFAULT 0, seq INTEGER, pinned_by TEXT, pinned_at TEXT, edited_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT, change_seq INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE task_handoffs (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, assignee_id TEXT NOT NULL, title TEXT NOT NULL, due_date TEXT, note TEXT, status TEXT DEFAULT 'offered', version INTEGER DEFAULT 1, accepted_by TEXT, receipt_no TEXT, responded_at TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT);
    INSERT INTO members VALUES ('m1','A');
    INSERT INTO family_messages (id,owner_id,author_name,content,created_at,updated_at) VALUES ('f1','m1','A','hi','2026-01-01','2026-01-01');
  `);
  old.close();
  const { migrateV18 } = require('../../server/dist/db/index.js');
  const db = new Database(dbPath);
  migrateV18(db);
  migrateV18(db); // 幂等
  const cols = (t) => db.prepare('PRAGMA table_info(' + t + ')').all().map((c) => c.name);
  for (const c of ['reply_to_id', 'mentions_json', 'linked_entity_type', 'linked_entity_id']) if (!cols('family_messages').includes(c)) throw new Error('missing fm col ' + c);
  const row = db.prepare("SELECT * FROM family_messages WHERE id='f1'").get();
  if (row.content !== 'hi' || row.mentions_json !== '[]') throw new Error('old row not preserved/default');
  const idx = db.prepare("SELECT name FROM sqlite_master WHERE type='index' AND name='ux_task_handoffs_source'").get();
  if (!idx) throw new Error('missing unique source idx');
  db.close();
  console.log('UPGRADE OK');
}
