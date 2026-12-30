/**
 * v2.5.20 服务端账本汇总与检索专项测试：
 * 1) parseLedgerSearchQuery 纯函数与索引幂等 DDL；
 * 2) GET /api/ledger/summary：收支/结余、family/personal/all 范围、独立家庭个人拆分、12 个月序列、from/to 窗口、confirmed/未删过滤；
 * 3) GET /api/ledger/transactions：keyset 分页（含同 occurred_at 平局）、无效游标 400、金额/区间/模糊/退款搜索、scope/type/min/max；
 * 4) 多成员严格隔离（即便对方 is_shared=1 也不泄露，cursor 不跨 owner 泄露）。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-v2520-test-'));
const ADMIN_KEY = 'lof_v2520_admin_key_0123456789abcdef';
const SECOND_KEY = 'lof_v2520_second_key_abcdef0123456789';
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
const { parseLedgerSearchQuery } = await import('../src/routes/ledger.js');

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

type TxnSeed = {
  id: string;
  ownerId: string;
  amount: number | string;
  type: 'expense' | 'income';
  category?: string | null;
  note?: string | null;
  counterparty?: string | null;
  kind?: string;
  confirmStatus?: 'pending' | 'confirmed';
  isShared?: number;
  occurredAt: string;
  deletedAt?: string | null;
};

function seedTxn(db: Db, t: TxnSeed): void {
  const ts = '2026-01-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO transactions
       (id, owner_id, amount, type, category, note, counterparty, source, confirm_status, kind, is_shared, occurred_at, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'manual', ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    t.id,
    t.ownerId,
    t.amount,
    t.type,
    t.category ?? null,
    t.note ?? null,
    t.counterparty ?? null,
    t.confirmStatus ?? 'confirmed',
    t.kind ?? 'payment',
    t.isShared ?? 0,
    t.occurredAt,
    ts,
    ts,
    t.deletedAt ?? null,
  );
}

function assertIds(body: { items: Array<{ id: string }> }, expected: string[]): void {
  const actual = body.items.map((i) => i.id).sort();
  assert.deepEqual(actual, [...expected].sort());
}

test('v2.5.20 parseLedgerSearchQuery 纯函数、索引 DDL 与未登录 401', async () => {
  assert.deepEqual(parseLedgerSearchQuery('100-250'), { minAmount: 100, maxAmount: 250 });
  assert.deepEqual(parseLedgerSearchQuery('100~250'), { minAmount: 100, maxAmount: 250 });
  assert.deepEqual(parseLedgerSearchQuery('186.6'), { amount: 186.6 });
  assert.deepEqual(parseLedgerSearchQuery('18'), { amount: 18 });
  assert.equal(parseLedgerSearchQuery('永辉'), null);
  assert.equal(parseLedgerSearchQuery('退款'), null);
  assert.equal(parseLedgerSearchQuery(''), null);

  const { db, app } = await setupEnv();
  const indexes = db
    .prepare(`SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'transactions'`)
    .all() as Array<{ name: string }>;
  const names = indexes.map((i) => i.name);
  assert.ok(names.includes('ix_transactions_owner_shared_occurred'), '缺少 is_shared 复合索引');
  assert.ok(names.includes('ix_transactions_owner_amount_occurred'), '缺少 amount 复合索引');

  const unauthSummary = await app.inject({ method: 'GET', url: '/api/ledger/summary' });
  assert.equal(unauthSummary.statusCode, 401);
  const unauthList = await app.inject({ method: 'GET', url: '/api/ledger/transactions' });
  assert.equal(unauthList.statusCode, 401);
});

test('v2.5.20 summary：收支结余、scope、独立拆分、12 个月、from/to 与 confirmed/软删过滤', async () => {
  const { db, admin, app } = await setupEnv();
  createMember(db, 'm-other', 'key-for-m-other-0123456789abcdef');

  seedTxn(db, { id: 's-f-exp', ownerId: admin.id, amount: 100, type: 'expense', category: '超市', note: '采购', isShared: 1, occurredAt: '2026-01-05T02:00:00.000Z' });
  seedTxn(db, { id: 's-p-exp', ownerId: admin.id, amount: 50.5, type: 'expense', category: '餐饮', note: '午餐', isShared: 0, occurredAt: '2026-01-10T03:00:00.000Z' });
  seedTxn(db, { id: 's-reimb', ownerId: admin.id, amount: 20, type: 'expense', category: '差旅报销', note: '高铁票', isShared: 0, occurredAt: '2026-02-01T04:00:00.000Z' });
  seedTxn(db, { id: 's-f-inc', ownerId: admin.id, amount: 200, type: 'income', category: '工资', note: '月薪', isShared: 1, occurredAt: '2026-03-01T05:00:00.000Z' });
  seedTxn(db, { id: 's-p-inc', ownerId: admin.id, amount: 80, type: 'income', category: '红包', note: '红包', isShared: 0, occurredAt: '2026-03-02T05:00:00.000Z' });
  seedTxn(db, { id: 's-refund', ownerId: admin.id, amount: 30, type: 'income', kind: 'refund', category: '退款', note: '退款到账', isShared: 0, occurredAt: '2026-03-03T05:00:00.000Z' });
  // 不应计入 summary（pending / 去年 / 软删）
  seedTxn(db, { id: 's-pending', ownerId: admin.id, amount: 10, type: 'expense', note: '待确认', isShared: 0, confirmStatus: 'pending', occurredAt: '2026-03-04T05:00:00.000Z' });
  seedTxn(db, { id: 's-prev-year', ownerId: admin.id, amount: 999, type: 'expense', isShared: 0, occurredAt: '2025-12-15T05:00:00.000Z' });
  seedTxn(db, { id: 's-deleted', ownerId: admin.id, amount: 777, type: 'expense', isShared: 1, occurredAt: '2026-01-20T05:00:00.000Z', deletedAt: '2026-01-21T00:00:00.000Z' });
  // 他人 is_shared=1 也不能进入个人 summary
  seedTxn(db, { id: 's-other-f', ownerId: 'm-other', amount: 888, type: 'expense', isShared: 1, occurredAt: '2026-01-05T02:00:00.000Z' });

  const auth = { 'x-api-key': ADMIN_KEY };
  const resAll = await app.inject({
    method: 'GET',
    url: '/api/ledger/summary?from=2026-01-01&to=2026-04-01&year=2026',
    headers: auth,
  });
  assert.equal(resAll.statusCode, 200);
  const all = resAll.json();
  assert.equal(all.expense, 170.5);
  assert.equal(all.income, 310);
  assert.equal(all.balance, 139.5);
  assert.equal(all.count, 6);
  assert.equal(all.family_expense, 100);
  assert.equal(all.personal_expense, 70.5);
  assert.equal(all.family_income, 200);
  assert.equal(all.personal_income, 110);
  assert.equal(all.refund_amount, 30);
  assert.equal(all.reimbursement_amount, 20);
  assert.equal(all.year, 2026);
  assert.equal(all.monthly.length, 12);
  assert.deepEqual(all.monthly[0], { month: '2026-01', expense: 150.5, income: 0 });
  assert.deepEqual(all.monthly[1], { month: '2026-02', expense: 20, income: 0 });
  assert.deepEqual(all.monthly[2], { month: '2026-03', expense: 0, income: 310 });
  assert.deepEqual(all.monthly[11], { month: '2026-12', expense: 0, income: 0 });
  const mSumExp = all.monthly.reduce((s: number, m: { expense: number }) => s + m.expense, 0);
  assert.equal(Math.round(mSumExp * 100) / 100, 170.5);

  const resFamily = await app.inject({
    method: 'GET',
    url: '/api/ledger/summary?from=2026-01-01&to=2026-04-01&year=2026&scope=family',
    headers: auth,
  });
  const fam = resFamily.json();
  assert.equal(fam.expense, 100);
  assert.equal(fam.income, 200);
  assert.equal(fam.balance, 100);
  assert.equal(fam.count, 2);
  // 家庭/个人拆分不受 scope 影响
  assert.equal(fam.family_expense, 100);
  assert.equal(fam.personal_expense, 70.5);
  assert.equal(fam.refund_amount, 0);
  assert.deepEqual(fam.monthly[0], { month: '2026-01', expense: 100, income: 0 });
  assert.deepEqual(fam.monthly[2], { month: '2026-03', expense: 0, income: 200 });

  const resPersonal = await app.inject({
    method: 'GET',
    url: '/api/ledger/summary?from=2026-01-01&to=2026-04-01&year=2026&scope=personal',
    headers: auth,
  });
  const per = resPersonal.json();
  assert.equal(per.expense, 70.5);
  assert.equal(per.income, 110);
  assert.equal(per.balance, 39.5);
  assert.equal(per.count, 4);
  assert.equal(per.refund_amount, 30);
  assert.deepEqual(per.monthly[2], { month: '2026-03', expense: 0, income: 110 });

  // 纯日期 from/to 归一化 + 左闭右开
  const resJan = await app.inject({
    method: 'GET',
    url: '/api/ledger/summary?from=2026-01-01&to=2026-02-01&year=2026',
    headers: auth,
  });
  assert.equal(resJan.json().expense, 150.5);
  assert.equal(resJan.json().income, 0);
  assert.equal(resJan.json().count, 2);

  // 完整 ISO 时间边界原样比较
  const resIso = await app.inject({
    method: 'GET',
    url: '/api/ledger/summary?from=2026-01-10T00:00:00.000Z&to=2026-01-11T00:00:00.000Z&year=2026',
    headers: auth,
  });
  assert.equal(resIso.json().expense, 50.5);
  assert.equal(resIso.json().count, 1);

  // 缺省 year 为当前上海年份
  const resDefaultYear = await app.inject({ method: 'GET', url: '/api/ledger/summary', headers: auth });
  const expectedYear = new Date(Date.now() + 8 * 3600 * 1000).getUTCFullYear();
  assert.equal(resDefaultYear.json().year, expectedYear);
  assert.equal(resDefaultYear.json().monthly.length, 12);
});

test('v2.5.20 transactions keyset 分页：35 行 limit 30、同时间平局、无重复无遗漏、游标校验', async () => {
  const { db, admin, app } = await setupEnv();
  createMember(db, 'm-other', 'key-for-m-other-0123456789abcdef');

  const expectedOrder: Array<{ id: string; occurredAt: string }> = [];
  for (let i = 0; i < 35; i += 1) {
    const id = `pg-${String(i).padStart(3, '0')}`;
    // 两两共享同一 occurred_at，验证 (occurred_at, id) 复合游标平局推进
    const occurredAt = `2026-06-01T08:00:${String(Math.floor(i / 2)).padStart(2, '0')}.000Z`;
    seedTxn(db, {
      id,
      ownerId: admin.id,
      amount: i + 1,
      type: i % 3 === 0 ? 'income' : 'expense',
      confirmStatus: i % 5 === 0 ? 'pending' : 'confirmed',
      occurredAt,
    });
    expectedOrder.push({ id, occurredAt });
  }
  // 穿插他人记录，绝不可出现在分页中
  for (let j = 0; j < 5; j += 1) {
    seedTxn(db, {
      id: `pg-other-${j}`,
      ownerId: 'm-other',
      amount: 999,
      type: 'expense',
      occurredAt: `2026-06-01T08:00:${String(j * 3).padStart(2, '0')}.500Z`,
    });
  }

  expectedOrder.sort((a, b) => {
    if (a.occurredAt !== b.occurredAt) return a.occurredAt < b.occurredAt ? 1 : -1;
    return a.id < b.id ? 1 : a.id > b.id ? -1 : 0;
  });

  const auth = { 'x-api-key': ADMIN_KEY };
  // 默认 limit=30
  const p1Res = await app.inject({ method: 'GET', url: '/api/ledger/transactions', headers: auth });
  assert.equal(p1Res.statusCode, 200);
  const p1 = p1Res.json();
  assert.equal(p1.items.length, 30);
  assert.equal(p1.has_more, true);
  assert.equal(p1.total_count, 35);
  assert.equal(typeof p1.next_cursor, 'string');
  assert.ok(p1.items.every((r: { owner_id: string }) => r.owner_id === admin.id));
  // /transactions 不过滤 confirm_status，包含 pending
  assert.ok(p1.items.some((r: { confirm_status: string }) => r.confirm_status === 'pending'));

  const p2Res = await app.inject({
    method: 'GET',
    url: `/api/ledger/transactions?limit=30&cursor=${encodeURIComponent(p1.next_cursor)}`,
    headers: auth,
  });
  assert.equal(p2Res.statusCode, 200);
  const p2 = p2Res.json();
  assert.equal(p2.items.length, 5);
  assert.equal(p2.has_more, false);
  assert.equal(p2.total_count, 35);
  assert.ok(p2.items.every((r: { owner_id: string }) => r.owner_id === admin.id));

  const gotIds = [...p1.items, ...p2.items].map((r: { id: string }) => r.id);
  assert.deepEqual(gotIds, expectedOrder.map((r) => r.id));
  assert.equal(new Set(gotIds).size, 35);

  // limit 夹取：0 -> 1，200 -> 100（数据只有 35 条，全部返回）
  const clampMin = await app.inject({ method: 'GET', url: '/api/ledger/transactions?limit=0', headers: auth });
  assert.equal(clampMin.json().items.length, 1);
  assert.equal(clampMin.json().has_more, true);

  const clampMax = await app.inject({ method: 'GET', url: '/api/ledger/transactions?limit=200', headers: auth });
  assert.equal(clampMax.json().items.length, 35);
  assert.equal(clampMax.json().has_more, false);

  // 非法游标 -> 400 invalid_cursor
  const bad1 = await app.inject({
    method: 'GET',
    url: '/api/ledger/transactions?cursor=not-a-valid-cursor!!!',
    headers: auth,
  });
  assert.equal(bad1.statusCode, 400);
  assert.equal(bad1.json().error, 'invalid_cursor');

  const badPayload = Buffer.from(JSON.stringify({ foo: 1 }), 'utf8').toString('base64url');
  const bad2 = await app.inject({
    method: 'GET',
    url: `/api/ledger/transactions?cursor=${encodeURIComponent(badPayload)}`,
    headers: auth,
  });
  assert.equal(bad2.statusCode, 400);
  assert.equal(bad2.json().error, 'invalid_cursor');
});

test('v2.5.20 transactions 搜索与过滤：精确金额、区间 q、模糊、退款、scope/type/min/max、total_count', async () => {
  const { db, admin, app } = await setupEnv();
  createMember(db, 'm-other', 'key-for-m-other-0123456789abcdef');

  seedTxn(db, { id: 'k-1866a', ownerId: admin.id, amount: 186.6, type: 'expense', category: '超市', counterparty: '永辉超市', note: '周末采购', occurredAt: '2026-08-01T10:00:00.000Z', isShared: 0 });
  seedTxn(db, { id: 'k-1866b', ownerId: admin.id, amount: '186.60', type: 'expense', category: '超市', counterparty: '山姆', note: '采购', occurredAt: '2026-08-02T10:00:00.000Z', isShared: 1 });
  seedTxn(db, { id: 'k-18661', ownerId: admin.id, amount: 186.61, type: 'expense', category: '便利', counterparty: '便利店', note: '水', occurredAt: '2026-08-03T10:00:00.000Z', isShared: 0 });
  seedTxn(db, { id: 'k-18', ownerId: admin.id, amount: 18, type: 'expense', category: '餐饮', counterparty: '早餐店', note: '包子', occurredAt: '2026-08-04T10:00:00.000Z', isShared: 0 });
  seedTxn(db, { id: 'k-100-ref', ownerId: admin.id, amount: 100, type: 'income', kind: 'refund', category: '退款', note: '退款', occurredAt: '2026-08-05T10:00:00.000Z', isShared: 0 });
  seedTxn(db, { id: 'k-250-ref', ownerId: admin.id, amount: 250, type: 'income', kind: 'refund', category: '售后', note: null, counterparty: '京东售后', occurredAt: '2026-08-06T10:00:00.000Z', isShared: 1 });
  seedTxn(db, { id: 'k-99', ownerId: admin.id, amount: 99, type: 'expense', category: '餐饮', note: '工作餐', occurredAt: '2026-08-07T10:00:00.000Z', isShared: 1 });
  seedTxn(db, { id: 'k-251', ownerId: admin.id, amount: 251, type: 'expense', category: '餐饮', note: '聚餐', occurredAt: '2026-08-08T10:00:00.000Z', isShared: 0 });
  seedTxn(db, { id: 'k-note-yh', ownerId: admin.id, amount: 66, type: 'expense', category: '日用', note: '永辉购物卡', counterparty: null, occurredAt: '2026-08-09T10:00:00.000Z', isShared: 0, confirmStatus: 'pending' });
  seedTxn(db, { id: 'k-other-1866', ownerId: 'm-other', amount: 186.6, type: 'expense', category: '超市', counterparty: '永辉超市', occurredAt: '2026-08-10T10:00:00.000Z', isShared: 1 });

  const auth = { 'x-api-key': ADMIN_KEY };
  const get = async (qs: string) => {
    const r = await app.inject({ method: 'GET', url: `/api/ledger/transactions?${qs}`, headers: auth });
    assert.equal(r.statusCode, 200, `${qs} -> ${r.body}`);
    return r.json();
  };

  assertIds(await get('amount=186.6'), ['k-1866a', 'k-1866b']);
  assertIds(await get('amount=18'), ['k-18']);

  const expectedRange = ['k-100-ref', 'k-18661', 'k-1866a', 'k-1866b', 'k-250-ref'];
  assertIds(await get('q=100-250'), expectedRange);
  assertIds(await get('q=100~250'), expectedRange);

  // q 纯小数金额同样走精确金额匹配，排除 186.61
  assertIds(await get('q=186.6'), ['k-1866a', 'k-1866b']);

  assertIds(await get(`q=${encodeURIComponent('永辉')}`), ['k-1866a', 'k-note-yh']);
  // 退款/ refund 关键字可通过 kind='refund' 命中（k-250-ref 分类/备注无「退款」）
  assertIds(await get(`q=${encodeURIComponent('退款')}`), ['k-100-ref', 'k-250-ref']);
  assertIds(await get('q=refund'), ['k-100-ref', 'k-250-ref']);

  const fam = await get('scope=family&limit=100');
  assert.ok(fam.items.every((r: { is_shared: number }) => r.is_shared === 1));
  assertIds(fam, ['k-1866b', 'k-250-ref', 'k-99']);

  const per = await get('scope=personal&limit=100');
  assert.ok(per.items.every((r: { is_shared: number | null }) => r.is_shared === 0 || r.is_shared === null));
  assertIds(per, ['k-18', 'k-18661', 'k-1866a', 'k-100-ref', 'k-251', 'k-note-yh']);

  assertIds(await get('type=income'), ['k-100-ref', 'k-250-ref']);
  assert.equal((await get('type=expense&limit=100')).total_count, 7);

  assertIds(await get('min_amount=100&max_amount=250'), expectedRange);

  // total_count 不受 cursor 影响，仅随筛选条件变化
  const s1 = await get('q=100-250&limit=2');
  assert.equal(s1.items.length, 2);
  assert.equal(s1.has_more, true);
  assert.equal(s1.total_count, expectedRange.length);
  const s2 = await get(`q=100-250&limit=10&cursor=${encodeURIComponent(s1.next_cursor)}`);
  assert.equal(s2.items.length, 3);
  assert.equal(s2.has_more, false);
  assert.equal(s2.total_count, expectedRange.length);
  assert.deepEqual([...s1.items, ...s2.items].map((i: { id: string }) => i.id).sort(), [...expectedRange].sort());
});

test('v2.5.20 严格成员隔离：他人 summary/列表/共享标记记录均不可见，游标不跨成员泄露', async () => {
  const { db, admin, app } = await setupEnv();
  createMember(db, 'm-b', SECOND_KEY, '成员B');

  seedTxn(db, { id: 'iso-a1', ownerId: admin.id, amount: 500, type: 'expense', isShared: 1, occurredAt: '2026-07-01T10:00:00.000Z' });
  seedTxn(db, { id: 'iso-a2', ownerId: admin.id, amount: 200, type: 'income', isShared: 0, occurredAt: '2026-07-02T10:00:00.000Z' });
  seedTxn(db, { id: 'iso-b1', ownerId: 'm-b', amount: 30, type: 'expense', isShared: 1, occurredAt: '2026-07-03T10:00:00.000Z' });
  seedTxn(db, { id: 'iso-b2', ownerId: 'm-b', amount: 40, type: 'expense', isShared: 0, occurredAt: '2026-07-04T10:00:00.000Z' });

  const qs = 'from=2026-07-01&to=2026-08-01&year=2026';
  const aSum = (await app.inject({ method: 'GET', url: `/api/ledger/summary?${qs}`, headers: { 'x-api-key': ADMIN_KEY } })).json();
  const bSum = (await app.inject({ method: 'GET', url: `/api/ledger/summary?${qs}`, headers: { 'x-api-key': SECOND_KEY } })).json();

  assert.deepEqual(
    { expense: aSum.expense, income: aSum.income, count: aSum.count, fe: aSum.family_expense, pe: aSum.personal_expense },
    { expense: 500, income: 200, count: 2, fe: 500, pe: 0 },
  );
  assert.deepEqual(
    { expense: bSum.expense, income: bSum.income, count: bSum.count, fe: bSum.family_expense, pe: bSum.personal_expense },
    { expense: 70, income: 0, count: 2, fe: 30, pe: 40 },
  );

  const aList = (await app.inject({ method: 'GET', url: '/api/ledger/transactions', headers: { 'x-api-key': ADMIN_KEY } })).json();
  const bList = (await app.inject({ method: 'GET', url: '/api/ledger/transactions', headers: { 'x-api-key': SECOND_KEY } })).json();
  assertIds(aList, ['iso-a1', 'iso-a2']);
  assertIds(bList, ['iso-b1', 'iso-b2']);
  assert.equal(aList.total_count, 2);
  assert.equal(bList.total_count, 2);

  // 他人游标传给自己只影响自己的 keyset 起点，不返回他人行
  const crossCursor = await app.inject({
    method: 'GET',
    url: `/api/ledger/transactions?limit=10&cursor=${encodeURIComponent(bList.next_cursor)}`,
    headers: { 'x-api-key': ADMIN_KEY },
  });
  assert.equal(crossCursor.statusCode, 200);
  assert.ok(crossCursor.json().items.every((r: { owner_id: string }) => r.owner_id === admin.id));

  // scope=family 也只返回本人 is_shared=1 的记录
  const aFam = (await app.inject({
    method: 'GET',
    url: '/api/ledger/transactions?scope=family',
    headers: { 'x-api-key': ADMIN_KEY },
  })).json();
  assertIds(aFam, ['iso-a1']);
});

test('已确认账本按分聚合，跨页同日小计与归属一致', async () => {
  const {db,admin,app} = await setupEnv();
  const base = {ownerId:admin.id,occurredAt:'2026-12-28T16:00:00.000Z',type:'expense' as const};
  seedTxn(db,{...base,id:'family',amount:80,isShared:1});
  seedTxn(db,{...base,id:'personal',amount:20});
  seedTxn(db,{...base,id:'refund',amount:15,isShared:1,type:'income',kind:'refund'});
  seedTxn(db,{...base,id:'repayment',amount:100,kind:'transfer',category:'信用卡还款'});
  seedTxn(db,{...base,id:'pending',amount:30,confirmStatus:'pending'});
  const list = async (filter = '') => (await app.inject({
    method:'GET', url:'/api/ledger/transactions?confirmed=1&offset_minutes=480'+filter,
    headers:{'x-api-key':ADMIN_KEY},
  })).json();
  for (const [scope, expected] of [['all',8500],['family',6500],['personal',2000]]) {
    const result = await list('&scope='+scope);
    assert.equal(result.net_cents,expected);
  }
  seedTxn(db,{...base,id:'salary',amount:8000,type:'income'});
  seedTxn(db,{...base,id:'deleted',amount:99,deletedAt:base.occurredAt});
  for(let i=0;i<60;i++) seedTxn(db,{...base,id:'row'+i,amount:1,type:'income'});
  const ids = new Set<string>();
  let cursor = '';
  for (const n of [30,30,5]) {
    const page = await list(cursor);
    assert.equal(page.items.length,n);
    assert.equal(page.total_count,65);
    assert.equal(page.net_cents,8500);
    assert.equal(page.income_cents,806000);
    assert.equal(page.days['2026-12-29'].net_cents,8500);
    assert.equal(page.days['2026-12-29'].count,65);
    for(const item of page.items) ids.add(item.id);
    cursor = '&cursor='+encodeURIComponent(page.next_cursor);
  }
  assert.equal(ids.size,65);
  assert.equal(ids.has('pending'),false);
  assert.equal(ids.has('deleted'),false);
});

test('500 与 10000 笔确认流水的同日分页和索引计划', async () => {
  const {db,admin,app} = await setupEnv();
  const seed = db.transaction((start:number,end:number)=>{
    for(let i=start;i<end;i++) seedTxn(db,{id:'batch-'+i,ownerId:admin.id,amount:1.01,type:'expense',occurredAt:'2026-12-01T15:59:59.000Z'});
  });
  for(const size of [500,10000]){
    seed(size===500 ? 0 : 500,size);
    const first:number[] = [], next:number[] = [];
    const ids = new Set<string>();
    let cursor = '';
    for(let page=0;page<10;page++){
      const start = performance.now();
      const result = (await app.inject({method:'GET',url:'/api/ledger/transactions?confirmed=1&offset_minutes=480'+cursor,headers:{'x-api-key':ADMIN_KEY}})).json();
      (cursor ? next : first).push(performance.now()-start);
      assert.equal(result.total_count,size);
      assert.equal(result.net_cents,size*101);
      assert.equal(result.days['2026-12-01'].count,size);
      assert.equal(result.items.length,30);
      for(const row of result.items) ids.add(row.id);
      cursor='&cursor='+encodeURIComponent(result.next_cursor);
    }
    assert.equal(ids.size,300);
    console.log('ledger',size,'first ms',first,'next ms',next);
  }
  console.log('plan',db.prepare("EXPLAIN QUERY PLAN SELECT * FROM transactions WHERE owner_id=? AND deleted_at IS NULL AND confirm_status='confirmed' ORDER BY occurred_at DESC,id DESC LIMIT 31").all(admin.id));
});

test('合并保留双源、跨成员拒绝、失败原子回滚与恢复', async () => {
  const {db,admin,app} = await setupEnv();
  createMember(db,'other',SECOND_KEY);
  const row = {ownerId:admin.id,amount:50,type:'expense' as const,occurredAt:'2026-12-01T12:00:00.000Z'};
  seedTxn(db,{...row,id:'a'});
  seedTxn(db,{...row,id:'b'});
  seedTxn(db,{...row,id:'c',ownerId:'other'});
  db.prepare("UPDATE transactions SET source='import' WHERE id='b'").run();
  const call = (method:'GET'|'POST',path:string,key=ADMIN_KEY,payload?:object)=>app.inject({method,url:'/api/ledger/merges'+path,headers:{'x-api-key':key},payload});
  assert.equal((await call('POST','',ADMIN_KEY,{keep:'b',remove:['a','c']})).statusCode,409);
  assert.equal((await call('GET','')).json().items.length,0);
  assert.equal((await call('POST','',ADMIN_KEY,{keep:'b',remove:['a']})).statusCode,200);
  const [source] = (await call('GET','')).json().items;
  assert.equal(source.kept_source,'import');
  assert.equal(source.removed_source,'manual');
  assert.equal((await call('GET','',SECOND_KEY)).json().items.length,0);
  assert.equal((await call('POST','/a/restore',SECOND_KEY)).statusCode,404);
  assert.equal((await call('POST','/a/restore')).statusCode,200);
  assert.equal((await call('GET','')).json().items.length,0);
  assert.equal((await app.inject({method:'GET',url:'/api/ledger/transactions?confirmed=1',headers:{'x-api-key':ADMIN_KEY}})).json().total_count,2);
});

test('2.5.22 硬性验收：两笔 28 元合并为 1 笔 28 元并幂等撤销、三笔合两笔剩两笔、非法组合禁止合并与候选输出', async () => {
  const { db, admin, app } = await setupEnv();
  const auth = { 'x-api-key': ADMIN_KEY };
  const mergeCall = (payload: object) =>
    app.inject({ method: 'POST', url: '/api/ledger/merges', headers: auth, payload });

  // 1) 两笔 28 元：合并前 2 笔 56 元 → 合并后 1 笔 28 元（保留原 ID）→ 幂等重放不二次扣减 → 撤销回到 2 笔 56 元
  seedTxn(db, {
    id: 'm28-a',
    ownerId: admin.id,
    amount: 28,
    type: 'expense',
    counterparty: '小满餐厅',
    category: '餐饮',
    occurredAt: '2026-12-30T04:03:00.000Z',
  });
  seedTxn(db, {
    id: 'm28-b',
    ownerId: admin.id,
    amount: 28,
    type: 'expense',
    counterparty: '小满餐厅',
    category: '餐饮',
    occurredAt: '2026-12-30T04:04:00.000Z',
  });
  db.prepare("UPDATE transactions SET source='import' WHERE id='m28-a'").run();
  db.prepare("UPDATE transactions SET source='auto_notification' WHERE id='m28-b'").run();

  // /api/reconcile/today 返回明确候选与可合并能力
  const recBefore = (await app.inject({ method: 'GET', url: '/api/reconcile/today', headers: auth })).json();
  assert.equal(recBefore.capabilities?.ledger_merge, true);
  const dupItem = recBefore.items.find((i: { key: string }) => i.key === 'transaction:m28-b');
  assert.ok(dupItem, '应检出 m28-b 疑似重复');
  assert.equal(dupItem.can_merge, true);
  assert.deepEqual(dupItem.candidate_ids, ['m28-a', 'm28-b']);
  assert.equal(dupItem.candidates.length, 2);

  const beforeSummary = (await app.inject({ method: 'GET', url: '/api/ledger/summary?year=2026', headers: auth })).json();
  assert.equal(beforeSummary.count, 2);
  assert.equal(beforeSummary.expense, 56);

  const mergedRes = await mergeCall({ keep: 'm28-a', remove: ['m28-b'] });
  assert.equal(mergedRes.statusCode, 200);
  assert.equal(mergedRes.json().kept_id, 'm28-a');

  // 重复提交同一合并请求（超时重试）必须幂等成功，不二次扣减
  const replayRes = await mergeCall({ keep: 'm28-a', remove: ['m28-b'] });
  assert.equal(replayRes.statusCode, 200);
  assert.equal(replayRes.json().idempotent, true);

  const afterSummary = (await app.inject({ method: 'GET', url: '/api/ledger/summary?year=2026', headers: auth })).json();
  assert.equal(afterSummary.count, 1);
  assert.equal(afterSummary.expense, 28);

  // 合并历史按 kept_id 查询可追溯双源
  const hist = (await app.inject({ method: 'GET', url: '/api/ledger/merges?kept_id=m28-a', headers: auth })).json();
  assert.equal(hist.items.length, 1);
  assert.equal(hist.items[0].kept_source, 'import');
  assert.equal(hist.items[0].removed_source, 'auto_notification');

  // 撤销恢复回到 2 笔 56 元
  const restoreRes = await app.inject({ method: 'POST', url: '/api/ledger/merges/m28-b/restore', headers: auth });
  assert.equal(restoreRes.statusCode, 200);
  const restoredSummary = (await app.inject({ method: 'GET', url: '/api/ledger/summary?year=2026', headers: auth })).json();
  assert.equal(restoredSummary.count, 2);
  assert.equal(restoredSummary.expense, 56);

  // 2) 三笔只合其中两笔，必须剩两笔（未勾选的第 3 笔不动）
  seedTxn(db, {
    id: 'm28-c',
    ownerId: admin.id,
    amount: 28,
    type: 'expense',
    counterparty: '小满餐厅',
    category: '餐饮',
    occurredAt: '2026-12-30T04:05:00.000Z',
  });
  assert.equal((await mergeCall({ keep: 'm28-a', remove: ['m28-b'] })).statusCode, 200);
  const threeSummary = (await app.inject({ method: 'GET', url: '/api/ledger/summary?year=2026', headers: auth })).json();
  assert.equal(threeSummary.count, 2);
  assert.equal(threeSummary.expense, 56);

  // 3) 跨归属、收支相反、退款与消费、AA 分摊禁止直接合并
  seedTxn(db, { id: 'fam-1', ownerId: admin.id, amount: 40, type: 'expense', isShared: 1, occurredAt: '2026-12-30T05:00:00.000Z' });
  seedTxn(db, { id: 'per-1', ownerId: admin.id, amount: 40, type: 'expense', isShared: 0, occurredAt: '2026-12-30T05:01:00.000Z' });
  assert.equal((await mergeCall({ keep: 'fam-1', remove: ['per-1'] })).statusCode, 409);

  seedTxn(db, { id: 'inc-1', ownerId: admin.id, amount: 40, type: 'income', isShared: 0, occurredAt: '2026-12-30T05:02:00.000Z' });
  assert.equal((await mergeCall({ keep: 'per-1', remove: ['inc-1'] })).statusCode, 409);

  seedTxn(db, { id: 'ref-1', ownerId: admin.id, amount: 40, type: 'expense', kind: 'refund', isShared: 0, occurredAt: '2026-12-30T05:02:00.000Z' });
  assert.equal((await mergeCall({ keep: 'per-1', remove: ['ref-1'] })).statusCode, 409);

  // 同额不同商户在 reconcile/today 中标记 same_amount_diff_merchant
  seedTxn(db, { id: 'diff-a', ownerId: admin.id, amount: 35, type: 'expense', counterparty: '甲店', occurredAt: '2026-12-30T06:00:00.000Z' });
  seedTxn(db, { id: 'diff-b', ownerId: admin.id, amount: 35, type: 'expense', counterparty: '乙店', occurredAt: '2026-12-30T06:02:00.000Z' });
  const recDiff = (await app.inject({ method: 'GET', url: '/api/reconcile/today', headers: auth })).json();
  const diffItem = recDiff.items.find((i: { key: string }) => i.key === 'transaction:diff-b');
  assert.ok(diffItem);
  assert.equal(diffItem.same_amount_diff_merchant, true);
});
