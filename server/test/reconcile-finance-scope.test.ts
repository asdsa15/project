/**
 * 统一口径回归：真实收支 vs 内部划转（kind='transfer'），以及每日摘要待核对数
 * 与 /api/reconcile/today needs_me 的一致性（含跨日积压 / 待确认账单 / 疑似重复 / 已关联事件去重 / 成员隔离）。
 * 运行：cd server && npx tsx --test test/reconcile-finance-scope.test.ts
 * 每个用例独立临时 SQLite（DB_PATH），不触碰真实数据。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-finance-scope-test-'));
const ADMIN_KEY = 'lof_fintest_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { shanghaiToday } = await import('../src/lib/recurring.js');
const { shanghaiMonthRangeUtc } = await import('../src/lib/period.js');
const { computePeriodFinance } = await import('../src/modules/v19/reimburse.js');
const { collectReportFacts, resolveReportPeriod } = await import('../src/lib/reports.js');
const { collectPersonalDigestContext } = await import('../src/lib/briefing.js');

type Member = { id: string; name: string; role: string; key: string };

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
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

async function call(app: any, method: string, url: string, who?: Member | null, payload?: unknown) {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as any } : {}) });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body };
}

test('汇总口径：内部划转（kind=transfer）不计入今日/本月收支、疑似重复与报表，真实收支与退款仍计', async () => {
  const dir = join(TEST_ROOT, `case-${++seq}-${Date.now()}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'lifeos.db');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  const db = getDb();
  cleanups.push(async () => {
    await app.close();
    closeDb();
    rmSync(dir, { recursive: true, force: true });
  });
  const row = findMemberByKey(ADMIN_KEY)!;
  const admin: Member = { id: row.id, name: row.name, role: row.role, key: ADMIN_KEY };
  const putTx = (body: Record<string, unknown>) => call(app, 'PUT', '/api/transactions', admin, body);

  const now = new Date();
  const todayYmd = shanghaiToday(now).ymd;
  const monthKey = todayYmd.slice(0, 7);
  const [mFrom, mTo] = shanghaiMonthRangeUtc(monthKey);
  const at = (ymd: string, h: number, m: number) => new Date(`${ymd}T${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}:00+08:00`).toISOString();

  // 内部划转（还信用卡 / 自己账户互转）：两笔 6000 同额 3 分钟内，若未排除还会被疑似重复与月度报表大额/重复统计命中
  let r = await putTx({ id: 'tr-out-1', amount: 6000, type: 'expense', kind: 'transfer', category: '转账', counterparty: '还信用卡', note: '还信用卡', occurred_at: at(todayYmd, 10, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx({ id: 'tr-out-2', amount: 6000, type: 'expense', kind: 'transfer', category: '转账', counterparty: '还信用卡', note: '还信用卡', occurred_at: at(todayYmd, 10, 3) });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx({ id: 'tr-in-1', amount: 3000, type: 'income', kind: 'transfer', category: '转账', counterparty: '本人储蓄卡', occurred_at: at(todayYmd, 11, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));

  // 真实收支 + 真实退款（kind='refund' 的 income 行应继续冲减支出，而不是被排除）
  r = await putTx({ id: 'real-exp-today', amount: 100, type: 'expense', kind: 'payment', category: '餐饮', counterparty: '食堂', occurred_at: at(todayYmd, 12, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx({ id: 'real-exp-1st', amount: 40, type: 'expense', kind: 'payment', category: '交通', counterparty: '地铁', occurred_at: at(`${monthKey}-01`, 12, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx({ id: 'real-income-today', amount: 200, type: 'income', kind: 'payment', category: '工资', counterparty: '公司', occurred_at: at(todayYmd, 13, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx({ id: 'real-refund-today', amount: 30, type: 'income', kind: 'refund', category: '餐饮', note: '外卖退款', occurred_at: at(todayYmd, 14, 0) });
  assert.equal(r.status, 201, JSON.stringify(r.body));

  // 1) 统一聚合：本月净消费 = 100 + 40 − 30 = 110；普通收入 = 200；现金口径不含划转
  const fin = computePeriodFinance(db, admin.id, mFrom, mTo);
  assert.equal(fin.expense, 110, '净消费应排除 transfer 且保留退款冲减');
  assert.equal(fin.income, 200, '普通收入应排除 transfer 且不把退款当收入');
  assert.equal(fin.refund_total, 30);
  assert.equal(fin.cash_expense, 140, '现金支出口径也不应包含内部划转');
  assert.equal(fin.cash_income, 230, '现金收入口径 = 普通收入 200 + 退款 30，不含 transfer');
  assert.deepEqual(
    fin.categories.map((c) => [c.category, c.amount]),
    [['餐饮', 70], ['交通', 40]],
  );

  // 2) /api/reconcile/today：month_finance 同口径；transfer 不产生疑似重复条目
  const rec = await call(app, 'GET', '/api/reconcile/today', admin);
  assert.equal(rec.status, 200, JSON.stringify(rec.body));
  // month_finance 字段平铺在响应顶层（month_spent / month_income / month_cash_expense / month_refund ...）
  assert.equal(rec.body.month_spent, 110);
  assert.equal(rec.body.month_income, 200);
  assert.equal(rec.body.month_cash_expense, 140);
  assert.equal(rec.body.month_refund, 30);
  assert.equal(rec.body.finance_basis, 'net_consumption');
  assert.equal(rec.body.needs_me_count, 0, `transfer 不应进入待核对：${JSON.stringify(rec.body.items)}`);
  assert.ok(!rec.body.items.some((i: any) => ['tr-out-1', 'tr-out-2', 'tr-in-1'].includes(i.source_id)));

  // 3) 月度报表事实：转账金额/大额/重复统计不得出现内部划转
  const period = resolveReportPeriod('monthly', { date: todayYmd }, now);
  const facts = collectReportFacts(db, admin.id, period, now);
  const factsJson = JSON.stringify(facts);
  for (const banned of ['tr-out-1', 'tr-out-2', 'tr-in-1', '6000', '3000']) {
    assert.ok(!factsJson.includes(banned), `月度报表事实不应包含内部划转痕迹 ${banned}`);
  }
  assert.ok(factsJson.includes('110'), '月度报表事实应仍包含真实净消费 110');
  assert.ok(factsJson.includes('200'), '月度报表事实应仍包含真实收入 200');

  // 4) 报表趋势（day/net 与 day/cash）同样不含划转：12000 的转账支出若计入会出现在点位里
  const trends = await import('../src/lib/reports.js').then((m) => m.getReportTrendsForMember(admin.id, { granularity: 'day', anchor: todayYmd, view: 'net', now }));
  const trendsJson = JSON.stringify(trends);
  assert.ok(!trendsJson.includes('6000') && !trendsJson.includes('12000') && !trendsJson.includes('3000'), '趋势聚合不应计入内部划转');
});

test('pending_reconcile_count 与 /api/reconcile/today needs_me 同口径：含跨日积压/待确认账单/疑似重复，去重且隔离成员', async () => {
  const dir = join(TEST_ROOT, `case-${++seq}-${Date.now()}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'lifeos.db');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  const db = getDb();
  cleanups.push(async () => {
    await app.close();
    closeDb();
    rmSync(dir, { recursive: true, force: true });
  });
  const row = findMemberByKey(ADMIN_KEY)!;
  const admin: Member = { id: row.id, name: row.name, role: row.role, key: ADMIN_KEY };
  const mk = await call(app, 'POST', '/api/members', admin, { name: '其他成员' });
  assert.equal(mk.status, 201, JSON.stringify(mk.body));
  const other: Member = { id: mk.body.id, name: mk.body.name, role: mk.body.role, key: mk.body.api_key };
  const putTx = (who: Member, body: Record<string, unknown>) => call(app, 'PUT', '/api/transactions', who, body);
  const addEvent = (id: string, ownerId: string, f: Record<string, any>) => {
    const ts = new Date().toISOString();
    db.prepare(
      `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, merchant, counterparty, note, occurred_at, linked_txn_id, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      id, ownerId, f.kind ?? 'payment', f.direction ?? 'expense', f.status ?? 'pending',
      f.amount_cents ?? null, f.needs_amount ?? 0, f.merchant ?? null, f.counterparty ?? null, f.note ?? null,
      f.occurred_at, f.linked_txn_id ?? null, ts, ts, f.deleted_at ?? null,
    );
  };
  const now = new Date();
  const todayYmd = shanghaiToday(now).ymd;
  const daysAgoIso = (n: number) => new Date(now.getTime() - n * 24 * 3600 * 1000).toISOString();

  // 1) 跨日积压：10 天前的待补金额事件（旧实现限定「东八区今日」会漏掉）
  addEvent('ev-backlog', admin.id, { amount_cents: 8800, occurred_at: daysAgoIso(10), merchant: '十天前的超市' });
  // 2) 已关联到待处理事件的待确认交易：只由事件代表，只计 1 条
  let r = await putTx(admin, { id: 'tx-linked-pending', amount: 15.5, type: 'expense', occurred_at: '2025-01-07T08:00:00.000Z', counterparty: '加油站', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  addEvent('ev-linked', admin.id, { amount_cents: 1550, occurred_at: daysAgoIso(2), merchant: '加油站', linked_txn_id: 'tx-linked-pending' });
  // 3) 普通待确认账单（不限今日；旧实现完全不统计 bill_pending）
  r = await putTx(admin, { id: 'tx-plain-pending', amount: 18.5, type: 'expense', occurred_at: '2025-01-05T10:00:00.000Z', counterparty: '出租车', confirm_status: 'pending' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 4) 疑似重复：同额同向 5 分钟内 → 仅后一笔成为 duplicate_suspect（旧实现完全不统计）
  r = await putTx(admin, { id: 'tx-dup-1', amount: 66.6, type: 'expense', occurred_at: '2025-01-06T08:00:00.000Z', counterparty: '甲店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  r = await putTx(admin, { id: 'tx-dup-2', amount: 66.6, type: 'expense', occurred_at: '2025-01-06T08:05:00.000Z', counterparty: '乙店' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  // 5) 不该计入：已解决 / 已忽略 / 已删除 / 他人
  addEvent('ev-resolved', admin.id, { status: 'resolved', amount_cents: 100, occurred_at: daysAgoIso(1), merchant: '已解决' });
  addEvent('ev-ignored', admin.id, { status: 'ignored', amount_cents: 100, occurred_at: daysAgoIso(1), merchant: '已忽略' });
  addEvent('ev-deleted', admin.id, { amount_cents: 100, occurred_at: daysAgoIso(1), merchant: '已删除', deleted_at: new Date().toISOString() });
  addEvent('ev-other', other.id, { amount_cents: 999, occurred_at: daysAgoIso(1), merchant: '他人事件' });

  const rec = await call(app, 'GET', '/api/reconcile/today', admin);
  assert.equal(rec.status, 200, JSON.stringify(rec.body));
  const needs = rec.body.items.filter((i: any) => i.status === 'needs_me');
  const keys = needs.map((i: any) => i.key).sort();
  assert.deepEqual(keys, ['payment_event:ev-backlog', 'payment_event:ev-linked', 'transaction:tx-dup-2', 'transaction:tx-plain-pending']);
  assert.equal(rec.body.needs_me_count, 4);
  const dupItem = needs.find((i: any) => i.key === 'transaction:tx-dup-2');
  assert.equal(dupItem.kind, 'duplicate_suspect');
  const pendingBill = needs.find((i: any) => i.key === 'transaction:tx-plain-pending');
  assert.equal(pendingBill.kind, 'bill_pending');

  const digest = collectPersonalDigestContext(admin.id, todayYmd);
  assert.equal(digest.pending_reconcile_count, 4, '每日摘要待核对数应与 reconcile needs_me 同口径（积压+待确认+疑似重复，且去重）');
  assert.equal(digest.pending_reconcile_count, rec.body.needs_me_count);

  // 成员隔离：other 只看到自己的 1 条待处理事件（admin 的 4 条与已解决项均不可见）
  const digestOther = collectPersonalDigestContext(other.id, todayYmd);
  assert.equal(digestOther.pending_reconcile_count, 1);
  const recOther = await call(app, 'GET', '/api/reconcile/today', other);
  assert.equal(recOther.body.needs_me_count, 1);
  assert.equal(recOther.body.items[0].key, 'payment_event:ev-other');
  assert.ok(!JSON.stringify(recOther.body).includes('ev-backlog'));
});
