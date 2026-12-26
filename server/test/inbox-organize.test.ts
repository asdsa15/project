/**
 * 收集箱整理状态（organize_status）回归测试（自包含临时 SQLite）
 *
 * 覆盖：
 *  - /api 资源目录声明 organize_status 字段与枚举；
 *  - 通用 PUT 可写 pending / processing / done，且可清空 processed_at（重新整理）；
 *  - 局部更新不丢 content；非法枚举返回 400 且不覆盖已有状态；
 *  - 未传 organize_status 的行保持 NULL（旧客户端/历史数据由客户端按 processed_at 推导）；
 *  - /api/inbox/sync 批量路径同样接受该字段；
 *  - 旧库升级时幂等补列，历史行不回填“待整理”。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Database from 'better-sqlite3';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-inbox-organize-test-'));
const ADMIN_KEY = 'lof_inbox_organize_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'lifeos.db');
delete process.env.LIFEOS_DB_PATH;
delete process.env.LIFEOS_UPLOADS_DIR;
process.env.LIFEOS_BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '收集箱管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'LLM_PROFILES', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  process.env[k] = '';
}

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin } = await import('../src/auth/index.js');

type Json = Record<string, any>;

async function call(
  app: any,
  method: 'GET' | 'POST' | 'PUT' | 'DELETE',
  url: string,
  key: string,
  payload?: unknown,
): Promise<{ status: number; body: Json; raw: string }> {
  const headers: Record<string, string> = { 'x-api-key': key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload !== undefined ? { payload } : {}),
  });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body, raw: res.body };
}

test.after(() => {
  closeDb();
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

test('inbox organize_status：目录声明、写入枚举、清空 processed_at、旧数据保持 NULL', async () => {
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  try {
    // 1) 资源目录：字段与枚举
    const catalog = await call(app, 'GET', '/api', ADMIN_KEY);
    assert.equal(catalog.status, 200, catalog.raw);
    const inbox = (catalog.body.resources as Json[]).find((r) => r.path === 'inbox');
    assert.ok(inbox, '资源目录缺少 inbox');
    assert.ok(inbox.fields.includes('organize_status'));
    assert.deepEqual(inbox.enums.organize_status, ['pending', 'processing', 'done']);

    // 2) 新建：显式待整理，processed_at 为空
    const id1 = 'inbox-organize-1';
    let r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, {
      id: id1,
      content: '记一下',
      organize_status: 'pending',
      processed_at: null,
    });
    assert.equal(r.status, 201, r.raw);
    let row = (await call(app, 'GET', `/api/inbox/${id1}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'pending');
    assert.equal(row.processed_at, null);

    // 3) 待整理 → 处理中：局部更新保留 content，processed_at 仍为空
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, { id: id1, organize_status: 'processing' });
    assert.equal(r.status, 200, r.raw);
    row = (await call(app, 'GET', `/api/inbox/${id1}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'processing');
    assert.equal(row.content, '记一下');
    assert.equal(row.processed_at, null);

    // 4) 处理中 → 已处理：同时写入 processed_at
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, {
      id: id1,
      organize_status: 'done',
      processed_at: '2026-12-26T15:00:00.000Z',
    });
    assert.equal(r.status, 200, r.raw);
    row = (await call(app, 'GET', `/api/inbox/${id1}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'done');
    assert.equal(row.processed_at, '2026-12-26T15:00:00.000Z');

    // 5) 已处理 → 重新整理（待整理）：清空 processed_at
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, {
      id: id1,
      organize_status: 'pending',
      processed_at: null,
    });
    assert.equal(r.status, 200, r.raw);
    row = (await call(app, 'GET', `/api/inbox/${id1}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'pending');
    assert.equal(row.processed_at, null);

    // 6) 非法枚举：400，且不会覆盖已有状态
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, { id: id1, organize_status: 'archived' });
    assert.equal(r.status, 400, r.raw);
    assert.match(r.raw, /organize_status/);
    row = (await call(app, 'GET', `/api/inbox/${id1}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'pending');

    // 7) 向后兼容：不传 organize_status 的行保持 NULL；旧式只写 processed_at 仍可用
    const id2 = 'inbox-organize-legacy';
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, { id: id2, content: '旧版条目' });
    assert.equal(r.status, 201, r.raw);
    row = (await call(app, 'GET', `/api/inbox/${id2}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, null);
    assert.equal(row.processed_at, null);
    r = await call(app, 'PUT', '/api/inbox', ADMIN_KEY, {
      id: id2,
      processed_at: '2026-12-26T15:01:00.000Z',
    });
    assert.equal(r.status, 200, r.raw);
    row = (await call(app, 'GET', `/api/inbox/${id2}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, null);
    assert.equal(row.processed_at, '2026-12-26T15:01:00.000Z');

    // 8) 批量 sync 路径同样接受该字段
    const id3 = 'inbox-organize-sync';
    r = await call(app, 'POST', '/api/inbox/sync', ADMIN_KEY, {
      rows: [{ id: id3, content: '批量路径', organize_status: 'processing', processed_at: null }],
    });
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.body.applied, 1);
    row = (await call(app, 'GET', `/api/inbox/${id3}`, ADMIN_KEY)).body.row;
    assert.equal(row.organize_status, 'processing');

    // 9) SQLite CHECK 兜底：绕过接口直接写非法值也会被拒
    assert.throws(() => getDb().prepare(`UPDATE inbox SET organize_status = 'weird' WHERE id = ?`).run(id1));
  } finally {
    await app.close();
  }
});

test('旧库升级：幂等补 organize_status 列，历史行保持 NULL 不误标为待整理', () => {
  closeDb();
  const dir = join(TEST_ROOT, 'legacy-db');
  mkdirSync(dir, { recursive: true });
  const dbPath = join(dir, 'lifeos.db');
  process.env.DB_PATH = dbPath;
  process.env.LIFEOS_BACKUP_DIR = join(dir, 'backups');

  // 构造“上线前”的 inbox 表：除 organize_status 外与 schema.sql 一致
  const old = new Database(dbPath);
  old.exec(`
    CREATE TABLE inbox (
      id           TEXT PRIMARY KEY,
      owner_id     TEXT NOT NULL,
      content      TEXT NOT NULL,
      source       TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('share','manual')),
      kind         TEXT NOT NULL DEFAULT 'text' CHECK (kind IN ('text','link','image_ref')),
      image_url    TEXT,
      url          TEXT,
      processed_at TEXT,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL,
      deleted_at   TEXT,
      change_seq   INTEGER NOT NULL DEFAULT 0
    );
    INSERT INTO inbox (id, owner_id, content, created_at, updated_at, processed_at)
    VALUES ('legacy-done', 'owner-1', '旧版已处理', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z', '2026-12-02T00:00:00.000Z'),
           ('legacy-pending', 'owner-1', '旧版未处理', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z', NULL);
  `);
  old.close();

  const db = getDb();
  const cols = db.prepare(`PRAGMA table_info(inbox)`).all() as Array<{ name: string }>;
  assert.ok(cols.some((c) => c.name === 'organize_status'), '升级后缺少 organize_status 列');
  const doneRow = db.prepare(`SELECT organize_status, processed_at FROM inbox WHERE id = 'legacy-done'`).get() as Json;
  const pendingRow = db.prepare(`SELECT organize_status, processed_at FROM inbox WHERE id = 'legacy-pending'`).get() as Json;
  // 历史行不自动打上 pending：NULL + processed_at 交给客户端推导（非空 → 已处理）
  assert.equal(doneRow.organize_status, null);
  assert.equal(doneRow.processed_at, '2026-12-02T00:00:00.000Z');
  assert.equal(pendingRow.organize_status, null);
  assert.equal(pendingRow.processed_at, null);

  // 迁移幂等：再次启动不重复报错，数据仍在
  closeDb();
  const again = getDb();
  const count = again.prepare(`SELECT COUNT(*) AS c FROM inbox`).get() as Json;
  assert.equal(count.c, 2);
  const upgraded = again.prepare(`PRAGMA table_info(inbox)`).all() as Array<{ name: string }>;
  assert.equal(upgraded.filter((c) => c.name === 'organize_status').length, 1);
});
