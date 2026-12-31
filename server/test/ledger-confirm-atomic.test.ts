/**
 * v2.5.23 待确认流水原子确认契约测试（POST /api/ledger/transactions/:id/confirm）
 * 覆盖：仅本人未删 pending 可确认；版本冲突 409；疑似重复 409；已处理 409；他人记录 404；
 * 并发两次只有一次成功；确认后行变为 confirmed 且 change_seq 前进。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-txn-confirm-test-'));
const ADMIN_KEY = 'lof_v2523_confirm_admin_key_0123456789abcdef';
const OTHER_KEY = 'lof_v2523_confirm_other_key_abcdef0123456789';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap.db');
delete process.env.LIFEOS_DB_PATH;
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey, hashKey } = await import('../src/auth/index.js');

type Db = ReturnType<typeof getDb>;
const cleanups: Array<() => Promise<void> | void> = [];
let seq = 0;

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* ignore */
    }
  }
});

test.after(() => {
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  rmSync(TEST_ROOT, { recursive: true, force: true });
});

async function setupEnv() {
  closeDb();
  seq += 1;
  const dir = join(TEST_ROOT, `case-${seq}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'test.db');
  delete process.env.LIFEOS_DB_PATH;
  const db = getDb();
  bootstrapAdmin();
  const admin = findMemberByKey(ADMIN_KEY)!;
  const app = await buildApp();
  cleanups.push(async () => {
    await app.close();
    closeDb();
  });
  return { db, admin, app };
}

function createMember(db: Db, id: string, apiKey: string, name = '另一成员'): void {
  const ts = '2026-01-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run(id, name, hashKey(apiKey), ts, ts, ts);
}

const TS = '2026-01-01T00:00:00.000Z';

function seedTxn(
  db: Db,
  t: {
    id: string;
    ownerId: string;
    amount: number;
    type?: string;
    confirmStatus?: string;
    counterparty?: string;
    occurredAt?: string;
    deletedAt?: string | null;
    kind?: string;
  },
): void {
  db.prepare(
    `INSERT INTO transactions
       (id, owner_id, amount, type, category, note, counterparty, source, confirm_status, kind, is_shared, occurred_at, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, '餐饮', NULL, ?, 'manual', ?, ?, 0, ?, ?, ?, ?)`,
  ).run(
    t.id,
    t.ownerId,
    t.amount,
    t.type ?? 'expense',
    t.counterparty ?? `商户-${t.id}`,
    t.confirmStatus ?? 'pending',
    t.kind ?? 'payment',
    t.occurredAt ?? '2026-03-01T04:00:00.000Z',
    TS,
    TS,
    t.deletedAt ?? null,
  );
}

test('v2.5.23 原子确认：未登录 401；本人 pending 确认成功并推进 change_seq', async () => {
  const { db, admin, app } = await setupEnv();
  seedTxn(db, { id: 'p1', ownerId: admin.id, amount: 20 });
  const before = db.prepare(`SELECT change_seq FROM transactions WHERE id = 'p1'`).get() as {
    change_seq: number;
  };

  const unauth = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/p1/confirm',
    payload: {},
  });
  assert.equal(unauth.statusCode, 401);

  const res = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/p1/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: { expected_updated_at: TS },
  });
  assert.equal(res.statusCode, 200);
  const body = res.json();
  assert.equal(body.ok, true);
  assert.equal(body.confirm_status, 'confirmed');
  const row = db
    .prepare(`SELECT confirm_status, updated_at, change_seq FROM transactions WHERE id = 'p1'`)
    .get() as { confirm_status: string; updated_at: string; change_seq: number };
  assert.equal(row.confirm_status, 'confirmed');
  assert.notEqual(row.updated_at, TS);
  assert.ok(row.change_seq > before.change_seq, '确认后 change_seq 应向前推进供同步拉取');

  // 再次确认（已处理）→ 409 already_processed，不重复写入
  const again = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/p1/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: {},
  });
  assert.equal(again.statusCode, 409);
  assert.equal(again.json().error, 'already_processed');
});

test('v2.5.23 原子确认：版本不一致、他人记录与并发冲突均被拒绝', async () => {
  const { db, admin, app } = await setupEnv();
  createMember(db, 'm-other', OTHER_KEY);
  seedTxn(db, { id: 'v1', ownerId: admin.id, amount: 12, occurredAt: '2026-04-01T04:00:00.000Z' });
  seedTxn(db, { id: 'other-1', ownerId: 'm-other', amount: 12, counterparty: '另一人商户', occurredAt: '2026-05-02T04:00:00.000Z' });
  seedTxn(db, { id: 'gone', ownerId: admin.id, amount: 8, occurredAt: '2026-06-03T04:00:00.000Z', deletedAt: '2026-06-04T00:00:00.000Z' });

  const stale = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/v1/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: { expected_updated_at: '2025-01-01T00:00:00.000Z' },
  });
  assert.equal(stale.statusCode, 409);
  assert.equal(stale.json().error, 'version_conflict');
  const stillPending = db.prepare(`SELECT confirm_status FROM transactions WHERE id = 'v1'`).get() as {
    confirm_status: string;
  };
  assert.equal(stillPending.confirm_status, 'pending');

  const other = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/other-1/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: {},
  });
  assert.equal(other.statusCode, 404);

  const deleted = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/gone/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: {},
  });
  assert.equal(deleted.statusCode, 404);

  const [a, b] = await Promise.all([
    app.inject({
      method: 'POST',
      url: '/api/ledger/transactions/v1/confirm',
      headers: { 'x-api-key': ADMIN_KEY },
      payload: {},
    }),
    app.inject({
      method: 'POST',
      url: '/api/ledger/transactions/v1/confirm',
      headers: { 'x-api-key': ADMIN_KEY },
      payload: {},
    }),
  ]);
  const codes = [a.statusCode, b.statusCode].sort((x, y) => x - y);
  assert.deepEqual(codes, [200, 409]);
});

test('v2.5.23 原子确认：服务端疑似重复结论优先，拒绝批量确认转入正式账', async () => {
  const { db, admin, app } = await setupEnv();
  // 同成员、同金额、同方向、10 分钟内两笔：后发生的一笔被标记 duplicate_suspect。
  seedTxn(db, { id: 'dup-old', ownerId: admin.id, amount: 28, counterparty: '同一店', occurredAt: '2026-07-01T04:00:00.000Z' });
  seedTxn(db, { id: 'dup-new', ownerId: admin.id, amount: 28, counterparty: '同一店', occurredAt: '2026-07-01T04:05:00.000Z' });
  const res = await app.inject({
    method: 'POST',
    url: '/api/ledger/transactions/dup-new/confirm',
    headers: { 'x-api-key': ADMIN_KEY },
    payload: {},
  });
  assert.equal(res.statusCode, 409);
  const body = res.json();
  assert.equal(body.error, 'duplicate_suspect');
  assert.ok(Array.isArray(body.candidate_ids) && body.candidate_ids.includes('dup-old'));
  const row = db.prepare(`SELECT confirm_status FROM transactions WHERE id = 'dup-new'`).get() as {
    confirm_status: string;
  };
  assert.equal(row.confirm_status, 'pending');
});
