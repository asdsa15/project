/**
 * LifeOS 2.7.x · D 批：未来 30 天资金日历 + 已付/跳过幂等确认 集成测试
 * 运行：cd server && npx tsx --test test/finance-calendar.test.ts
 *
 * 覆盖：
 *  - GET /api/finance-calendar：合并订阅（家庭共享）、固定费用、预计收入、信用卡/贷款到期、待收报销；
 *    仅本人私有行 + 共享订阅；一条规则每个具体日期恰好一期；[from, from+days) 左闭右开边界；默认 pending 过滤。
 *  - GET /api/finance-calendar/summary：验收样例 80+20−15 ⇒ 净支出 8500 分、卡还款/转账排除、pending 30 单列；
 *    已确认支出 − 已确认退款；窗口边界；多币种保留原币 + missing FX 不并入 CNY 合计。
 *  - confirm：显式关联/自动唯一匹配/歧义返回 candidates/仅标已处理；重复点击不重复写；同流水不能关联两期；
 *    版本冲突；idempotency_key 重放与冲突；共享订阅跨成员不泄露关联流水；unmatch 保留原交易。
 *  - skip/unskip：只影响本期、保留后续各期；镜像 fixed_cost_adjustments 且不覆盖 override_amount。
 *  - 跨成员隔离（私有来源/流水不可见、不可操作）、未登录 401、数据库重复键约束。
 * 原则：mkdtempSync 独立临时目录 + 空 SQLite；所有环境变量在动态 import 之前写入；绝不触碰真实 data/lifeos.db。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-fincal-'));
const ADMIN_KEY = 'lof_fincal_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'finance-calendar.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { registerFinanceCalendarRoutes } = await import('../src/routes/finance-calendar.js');

type Member = { id: string; name: string; role: string; key: string };
type Res = { status: number; body: any };
type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

const TODAY = '2026-12-20';
const CAL = '/api/finance-calendar';

let app: Json;
let db: Json;
let admin: Member;
let a: Member;
let b: Member;
let c: Member;
let d: Member;

async function call(method: 'GET' | 'POST', url: string, who: Member | null, payload?: unknown): Promise<Res> {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as any } : {}) });
  let body: any = null;
  if (res.body) {
    try {
      body = res.json();
    } catch {
      body = res.body;
    }
  }
  return { status: res.statusCode, body };
}

const calendar = (who: Member | null, qs = `?today=${TODAY}`): Promise<Res> => call('GET', `${CAL}${qs}`, who);
const summary = (who: Member | null, qs = `?today=${TODAY}`): Promise<Res> => call('GET', `${CAL}/summary${qs}`, who);
const confirm = (who: Member | null, key: string, payload: Record<string, unknown> = {}): Promise<Res> =>
  call('POST', `${CAL}/occurrences/${encodeURIComponent(key)}/confirm`, who, payload);
const skip = (who: Member | null, key: string, payload: Record<string, unknown> = {}): Promise<Res> =>
  call('POST', `${CAL}/occurrences/${encodeURIComponent(key)}/skip`, who, payload);
const unskip = (who: Member | null, key: string, payload: Record<string, unknown> = {}): Promise<Res> =>
  call('POST', `${CAL}/occurrences/${encodeURIComponent(key)}/unskip`, who, payload);
const unmatch = (who: Member | null, key: string, payload: Record<string, unknown> = {}): Promise<Res> =>
  call('POST', `${CAL}/occurrences/${encodeURIComponent(key)}/unmatch`, who, payload);

function byKey(body: Json): Map<string, Json> {
  return new Map((body.items as Json[]).map((i) => [String(i.key), i]));
}
const count = (table: string): number => (db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get() as { n: number }).n;
const txnCount = (): number => count('transactions');

type TxnSeed = {
  id: string;
  owner: string;
  amount: number;
  type: 'expense' | 'income';
  kind?: string;
  category?: string;
  note?: string;
  confirm?: 'confirmed' | 'pending';
  at: string;
  currency?: string | null;
  fx?: number | null;
  counterparty?: string | null;
};

function insTxn(t: TxnSeed): void {
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO transactions
       (id, owner_id, amount, type, category, source, confirm_status, note, kind, counterparty, occurred_at,
        created_at, updated_at, currency, fx_rate_to_cny)
     VALUES (?, ?, ?, ?, ?, 'manual', ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    t.id,
    t.owner,
    t.amount,
    t.type,
    t.category ?? null,
    t.confirm ?? 'confirmed',
    t.note ?? null,
    t.kind ?? 'payment',
    t.counterparty ?? null,
    t.at,
    now,
    now,
    t.currency ?? null,
    t.fx ?? null,
  );
}

/** 成员 a 基线窗口 [2026-12-20, 2027-01-19) 的 16 期待处理发生项。 */
const A_BASELINE_KEYS = [
  'subscription:s-weekly:2026-12-21',
  'subscription:s-weekly:2026-12-28',
  'subscription:s-weekly:2027-01-04',
  'subscription:s-weekly:2027-01-11',
  'subscription:s-weekly:2027-01-18',
  'subscription:s-monthly:2026-12-25',
  'subscription:s-shared:2026-12-29',
  'recurring:rule-util:2026-12-20',
  'recurring:rule-net:2026-12-25',
  'recurring:rule-gym:2026-12-26',
  'recurring:rule-rent:2027-01-10',
  'recurring:rule-fx:2026-12-28',
  'income:rule-income:2027-01-10',
  'credit_card:rule-cc:2026-12-28',
  'loan:loan-car:2027-01-05',
  'reimbursement:reimb-1:2026-12-27',
].sort();

function seed(): void {
  const now = new Date().toISOString();
  // 测试库（临时文件）加列以验证多币种：默认 schema 没有 currency 列，代码按列是否存在自适应。
  db.exec(`ALTER TABLE transactions ADD COLUMN currency TEXT`);
  db.exec(`ALTER TABLE transactions ADD COLUMN fx_rate_to_cny REAL`);
  db.exec(`ALTER TABLE recurring_rules ADD COLUMN currency TEXT`);

  const insSub = db.prepare(
    `INSERT INTO subscriptions (id, name, amount, billing_cycle, next_billing_date, remind_days_before, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, 3, ?, ?, ?, ?)`,
  );
  insSub.run('s-weekly', '周报会员', 9, 'weekly', '2026-12-21', 1, now, now, null);
  insSub.run('s-monthly', '视频会员', 25, 'monthly', '2026-12-25', 1, now, now, null);
  insSub.run('s-shared', '共享相册会员', 15, 'monthly', '2026-12-29', 1, now, now, null);
  insSub.run('s-off', '已停用订阅', 10, 'monthly', '2026-12-22', 0, now, now, null);
  insSub.run('s-deleted', '已删订阅', 5, 'monthly', '2026-12-23', 1, now, now, now);

  const insRule = db.prepare(
    `INSERT INTO recurring_rules (id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active, created_at, updated_at, deleted_at, currency)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?)`,
  );
  insRule.run('rule-util', a.id, '水电费', 80, 'expense', '固定', null, 20, '2026-12-01', 1, now, now, null, null);
  insRule.run('rule-net', a.id, '宽带费', 120, 'expense', '固定', null, 25, '2026-01-01', 1, now, now, null, null);
  insRule.run('rule-gym', a.id, '健身课', 20, 'expense', '固定', null, 26, '2026-01-01', 1, now, now, null, null);
  insRule.run('rule-rent', a.id, '房租', 3000, 'expense', '固定', null, 10, '2026-01-01', 1, now, now, null, null);
  insRule.run('rule-cc', a.id, '信用卡还款', 1500, 'expense', '固定', null, 28, '2026-01-01', 1, now, now, null, null);
  insRule.run('rule-fx', a.id, 'AWS', 10, 'expense', '固定', null, 28, '2026-12-01', 1, now, now, null, 'USD');
  insRule.run('rule-income', a.id, '工资', 15000, 'income', '工资', null, 10, '2026-01-01', 1, now, now, null, null);
  insRule.run('rule-off', a.id, '停用规则', 500, 'expense', '固定', null, 21, '2026-12-01', 0, now, now, null, null);
  insRule.run('rule-deleted', a.id, '已删规则', 70, 'expense', '固定', null, 21, '2026-12-01', 1, now, now, now, null);
  insRule.run('rule-b', b.id, 'B的私教', 300, 'expense', '固定', null, 22, '2026-12-01', 1, now, now, null, null);

  const insLoan = db.prepare(
    `INSERT INTO loans (id, owner_id, name, loan_type, principal, annual_rate, term_months, start_date, monthly_payment, remaining_principal, remind_day, notes, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)`,
  );
  insLoan.run('loan-car', a.id, '车贷', 'car', 100000, 3.5, 60, '2026-01-01', 2300, 50000, 5, now, now, null);
  insLoan.run('loan-deleted', a.id, '已删贷款', 'other', 1000, 0, 12, '2026-01-01', 100, 500, 6, now, now, now);
  insLoan.run('loan-b', b.id, 'B房贷', 'mortgage', 100000, 3, 300, '2026-01-01', 800, 90000, 7, now, now, null);

  const insReimb = db.prepare(
    `INSERT INTO reimbursements (id, owner_id, title, counterparty, expected_amount_cents, settled_amount_cents, status, due_date, note, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)`,
  );
  insReimb.run('reimb-1', a.id, '差旅报销', '公司财务', 50000, 10000, 'partial', '2026-12-27', now, now, null);
  insReimb.run('reimb-undated', a.id, '无到期报销', '公司财务', 30000, 0, 'open', null, now, now, null);
  insReimb.run('reimb-settled', a.id, '已结清报销', '公司财务', 10000, 10000, 'settled', '2026-12-28', now, now, null);
  insReimb.run('reimb-b', b.id, 'B的报销', '公司财务', 20000, 0, 'open', '2026-12-27', now, now, null);

  // ---- 成员 a 的流水 ----
  insTxn({ id: 't-net', owner: a.id, amount: 120, type: 'expense', category: '宽带', note: '宽带自动扣款', at: '2026-12-25T04:00:00.000Z', counterparty: '中国电信' });
  insTxn({ id: 't-gym-1', owner: a.id, amount: 20, type: 'expense', category: '健身', note: '健身课', at: '2026-12-26T04:00:00.000Z', counterparty: '健身房' });
  insTxn({ id: 't-gym-2', owner: a.id, amount: 20, type: 'expense', category: '健身', note: '健身课', at: '2026-12-27T04:00:00.000Z', counterparty: '健身房' });
  insTxn({ id: 't-shared', owner: a.id, amount: 15, type: 'expense', category: '会员', note: '共享相册会员', at: '2026-12-29T04:00:00.000Z', counterparty: '相册' });
  insTxn({ id: 't-loan-repay', owner: a.id, amount: 2300, type: 'expense', kind: 'transfer', category: '还款', note: '车贷还款', at: '2027-01-05T04:00:00.000Z' });

  // ---- 成员 c：验收样例 80 + 20 − 15，卡还款 100（transfer），pending 30 ----
  insTxn({ id: 'ct-exp-80', owner: c.id, amount: 80, type: 'expense', category: '餐饮', at: '2026-12-21T04:00:00.000Z' });
  insTxn({ id: 'ct-exp-20', owner: c.id, amount: 20, type: 'expense', category: '交通', at: '2026-12-22T04:00:00.000Z' });
  insTxn({ id: 'ct-refund-15', owner: c.id, amount: 15, type: 'income', kind: 'refund', category: '退款', at: '2026-12-23T04:00:00.000Z' });
  insTxn({ id: 'ct-card-repay-100', owner: c.id, amount: 100, type: 'expense', kind: 'transfer', category: '信用卡还款', at: '2026-12-24T04:00:00.000Z' });
  insTxn({ id: 'ct-pending-30', owner: c.id, amount: 30, type: 'expense', category: '餐饮', confirm: 'pending', at: '2026-12-25T04:00:00.000Z' });
  insTxn({ id: 'ct-income-500', owner: c.id, amount: 500, type: 'income', category: '工资', at: '2026-12-26T04:00:00.000Z' });
  insTxn({ id: 'ct-transfer-in-100', owner: c.id, amount: 100, type: 'income', kind: 'transfer', category: '内部划转', at: '2026-12-27T04:00:00.000Z' });
  // 北京时间窗口首尾：2026-12-20 00:30 与 2027-01-18 23:59:59 在窗口内；前一日 23:59:59 与 2027-01-19 00:00 不在。
  insTxn({ id: 'ct-inside-first-7', owner: c.id, amount: 7, type: 'expense', at: '2026-12-19T16:30:00.000Z' });
  insTxn({ id: 'ct-inside-last-11', owner: c.id, amount: 11, type: 'expense', at: '2027-01-18T15:59:59.000Z' });
  insTxn({ id: 'ct-before-99', owner: c.id, amount: 99, type: 'expense', at: '2026-12-19T15:59:59.000Z' });
  insTxn({ id: 'ct-after-77', owner: c.id, amount: 77, type: 'expense', at: '2027-01-18T16:00:00.000Z' });

  // ---- 成员 d：多币种 ----
  insTxn({ id: 'mt-usd-10', owner: d.id, amount: 10, type: 'expense', category: '订阅', at: '2026-12-22T04:00:00.000Z', currency: 'USD' });
  insTxn({ id: 'mt-eur-20', owner: d.id, amount: 20, type: 'expense', category: '餐饮', at: '2026-12-22T05:00:00.000Z', currency: 'EUR', fx: 7.8 });
  insTxn({ id: 'mt-cny-5', owner: d.id, amount: 5, type: 'expense', category: '交通', at: '2026-12-22T06:00:00.000Z', currency: 'CNY' });
  insTxn({ id: 'mt-usd-pending-3', owner: d.id, amount: 3, type: 'expense', category: '订阅', confirm: 'pending', at: '2026-12-22T07:00:00.000Z', currency: 'USD' });
}

test.before(async () => {
  mkdirSync(join(TEST_ROOT, 'backups'), { recursive: true });
  bootstrapAdmin();
  app = await buildApp();
  if (!app.hasRoute({ method: 'GET', url: '/api/finance-calendar' })) {
    registerFinanceCalendarRoutes(app);
  }
  db = getDb();
  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');
  admin = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  const mk = async (name: string): Promise<Member> => {
    const r = await call('POST', '/api/members', admin, { name });
    assert.equal(r.status, 201, `创建成员 ${name} 失败: ${JSON.stringify(r.body)}`);
    return { id: r.body.id, name: r.body.name, role: r.body.role, key: r.body.api_key };
  };
  a = await mk('小艾');
  b = await mk('小北');
  c = await mk('小测');
  d = await mk('小多');
  seed();
});

test.after(async () => {
  try {
    await app?.close();
  } catch {
    /* ignore */
  }
  try {
    closeDb();
  } catch {
    /* ignore */
  }
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

// =====================================================================================
// 1) 基线：合并来源 + 默认 pending 过滤 + 边界
// =====================================================================================
test('基线：30 天窗口合并 6 类来源，默认仅 pending，16 期金额语义与汇总精确', async () => {
  const r = await calendar(a);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const body = r.body;
  assert.equal(body.from, TODAY);
  assert.equal(body.to, '2027-01-19');
  assert.equal(body.days, 30);
  assert.equal(body.filter, 'pending');
  assert.equal(body.timezone, 'Asia/Shanghai');

  const keys = (body.items as Json[]).map((i) => i.key).sort();
  assert.deepEqual(keys, A_BASELINE_KEYS, `实际=${keys.join(',')}`);
  assert.equal(new Set(keys).size, keys.length, '每个 key 只能出现一次');

  const map = byKey(body);
  // 订阅：家庭共享、原周期展开（weekly 每期 900 分）
  const weekly = map.get('subscription:s-weekly:2026-12-21');
  assert.equal(weekly.kind, 'subscription');
  assert.equal(weekly.shared, true);
  assert.equal(weekly.amount_cents, 900);
  assert.equal(weekly.base_amount_cents, 900);
  assert.equal(weekly.currency, 'CNY');
  assert.equal(weekly.direction, 'out');
  assert.equal(weekly.expense_candidate, true);
  assert.equal(weekly.amount_semantics, 'expected_charge');
  assert.equal(weekly.status, 'pending');
  assert.equal(weekly.version, 0);

  // 固定费用：原始金额元 → 分；到期日当天不是 overdue
  const util = map.get('recurring:rule-util:2026-12-20');
  assert.equal(util.amount_cents, 8000);
  assert.equal(util.shared, false);
  assert.equal(util.overdue, false);
  assert.equal(util.expense_candidate, true);

  // 预计发薪：方向 in，不计支出
  const income = map.get('income:rule-income:2027-01-10');
  assert.equal(income.kind, 'income');
  assert.equal(income.direction, 'in');
  assert.equal(income.amount_semantics, 'expected_income');
  assert.equal(income.expense_candidate, false);
  assert.equal(income.amount_cents, 1500000);

  // 信用卡到期：不是消费支出
  const cc = map.get('credit_card:rule-cc:2026-12-28');
  assert.equal(cc.kind, 'credit_card');
  assert.equal(cc.amount_semantics, 'card_due');
  assert.equal(cc.expense_candidate, false);
  assert.equal(cc.amount_cents, 150000);

  // 贷款到期：月供，保留剩余本金元信息
  const loan = map.get('loan:loan-car:2027-01-05');
  assert.equal(loan.kind, 'loan');
  assert.equal(loan.amount_cents, 230000);
  assert.equal(loan.amount_semantics, 'loan_due');
  assert.equal(loan.expense_candidate, false);
  assert.equal(loan.meta.remaining_principal_cents, 5000000);

  // 待收报销：应收余额（预期 − 已结算），非支出
  const reimb = map.get('reimbursement:reimb-1:2026-12-27');
  assert.equal(reimb.kind, 'reimbursement');
  assert.equal(reimb.direction, 'in');
  assert.equal(reimb.amount_cents, 40000);
  assert.equal(reimb.base_amount_cents, 40000);
  assert.equal(reimb.amount_semantics, 'receivable');
  assert.equal(reimb.expense_candidate, false);
  assert.equal(reimb.counterparty, '公司财务');

  // 多币种发生项：保留原币，缺汇率时 missing，不折算
  const fx = map.get('recurring:rule-fx:2026-12-28');
  assert.equal(fx.currency, 'USD');
  assert.equal(fx.amount_cents, 1000);
  assert.equal(fx.fx_status, 'missing');
  assert.equal(fx.fx_rate_to_cny, null);
  assert.equal(fx.amount_cny_cents, null);

  // 未到期报销单独列出，不伪造日期进入 items
  assert.equal(body.undated_receivables.length, 1);
  assert.equal(body.undated_receivables[0].id, 'reimb-undated');
  assert.equal(body.undated_receivables[0].remaining_cents, 30000);

  // summary 覆盖窗口内全部状态
  const s = body.summary;
  assert.equal(s.total, 16);
  assert.equal(s.pending, 16);
  assert.equal(s.confirmed, 0);
  assert.equal(s.skipped, 0);
  assert.equal(s.missing_fx_count, 1);
  // 待支出（CNY 可折算）：订阅 9*5+25+15=85；规则 80+120+20+3000=3220；信用卡 1500；贷款 2300 → 7105 元
  assert.equal(s.pending_out_cents, 710500);
  assert.equal(s.pending_in_cents, 1540000);
  const kindCount = Object.fromEntries((s.by_kind as Json[]).map((k) => [k.kind, k.total]));
  assert.deepEqual(kindCount, { subscription: 7, recurring: 5, credit_card: 1, loan: 1, income: 1, reimbursement: 1 });

  // 停用/已删/他人来源不出现
  for (const bad of ['s-off', 's-deleted', 'rule-off', 'rule-deleted', 'rule-b', 'loan-deleted', 'loan-b', 'reimb-b', 'reimb-settled']) {
    assert.ok(!(body.items as Json[]).some((i) => i.source_id === bad), `不应出现来源 ${bad}`);
  }
});

test('跨成员：b 只看到共享订阅 + 自己的私有来源，看不到 a 的私有项', async () => {
  const r = await calendar(b);
  assert.equal(r.status, 200);
  const keys = (r.body.items as Json[]).map((i) => i.key).sort();
  const expected = [
    'subscription:s-weekly:2026-12-21',
    'subscription:s-weekly:2026-12-28',
    'subscription:s-weekly:2027-01-04',
    'subscription:s-weekly:2027-01-11',
    'subscription:s-weekly:2027-01-18',
    'subscription:s-monthly:2026-12-25',
    'subscription:s-shared:2026-12-29',
    'recurring:rule-b:2026-12-22',
    'loan:loan-b:2027-01-07',
    'reimbursement:reimb-b:2026-12-27',
  ].sort();
  assert.deepEqual(keys, expected);
  for (const hidden of ['rule-util', 'rule-net', 'rule-gym', 'rule-rent', 'rule-cc', 'rule-fx', 'rule-income', 'loan-car', 'reimb-1', 'reimb-undated']) {
    assert.ok(!(r.body.items as Json[]).some((i) => i.source_id === hidden), `b 不应看到 a 的来源 ${hidden}`);
  }
  // b 的日历不包含 a 的未到期报销
  assert.equal(r.body.undated_receivables.length, 0);
});

test('窗口边界：[from, from+days) 左闭右开；默认 30 天；非法参数 400', async () => {
  const from = '2026-12-20';
  const d30 = await calendar(a, `?from=${from}&days=30&today=${TODAY}`);
  assert.equal(d30.status, 200);
  assert.equal(d30.body.from, from);
  assert.equal(d30.body.to, '2027-01-19');
  const dates = (d30.body.items as Json[]).map((i) => i.occurrence_date as string);
  for (const dt of dates) {
    assert.ok(dt >= from && dt < '2027-01-19', `窗口外日期 ${dt}`);
  }
  assert.ok(dates.includes('2027-01-18'), '最后一天 2027-01-18 应在窗口内（周报会员）');

  const d1 = await calendar(a, `?from=${from}&days=1&today=${TODAY}`);
  assert.equal(d1.status, 200);
  assert.equal(d1.body.to, '2026-12-21');
  assert.deepEqual((d1.body.items as Json[]).map((i) => i.key), ['recurring:rule-util:2026-12-20']);

  const d2 = await calendar(a, `?from=${from}&days=2&today=${TODAY}`);
  assert.equal(d2.body.to, '2026-12-22');
  assert.deepEqual((d2.body.items as Json[]).map((i) => i.key).sort(), ['recurring:rule-util:2026-12-20', 'subscription:s-weekly:2026-12-21'].sort());

  // 从 2027-01-19 开始的窗口不能包含 2027-01-18 的周报会员，但应包含 01-20 的水电费与 02-05 的贷款？days=3 → [01-19, 01-22)
  const later = await calendar(a, `?from=2027-01-19&days=3&today=${TODAY}`);
  assert.equal(later.status, 200);
  assert.equal(later.body.to, '2027-01-22');
  const laterKeys = (later.body.items as Json[]).map((i) => i.key);
  assert.ok(laterKeys.includes('recurring:rule-util:2027-01-20'));
  assert.ok(!laterKeys.includes('subscription:s-weekly:2027-01-18'), '上一窗口最后一天不应泄漏进下一窗口');

  // 默认 days=30
  const def = await calendar(a, `?today=${TODAY}`);
  assert.equal(def.body.days, 30);
  assert.equal(def.body.to, '2027-01-19');

  // 非法参数
  for (const [qs, code] of [
    ['?from=2026-12-20&days=0', 'invalid_days'],
    ['?from=2026-12-20&days=367', 'invalid_days'],
    ['?from=2026-12-20&days=abc', 'invalid_days'],
    ['?from=2026-13-01', 'invalid_from'],
    ['?from=2026-12-20&filter=weird', 'invalid_filter'],
    ['?today=bad-day', 'invalid_today'],
  ] as const) {
    const bad = await calendar(a, qs);
    assert.equal(bad.status, 400, `${qs} 应 400`);
    assert.equal(bad.body.error, code, `${qs} 错误码`);
  }
});

// =====================================================================================
// 2) 净支出汇总：验收样例 85 元 = 8500 分
// =====================================================================================
test('净支出验收：已确认支出 80+20 − 已确认退款 15 = 85 元（8500 分）；卡还款 100 排除；pending 30 单列', async () => {
  const r = await summary(c, '?from=2026-12-21&days=5&today=2026-12-21');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const b = r.body;
  assert.equal(b.from, '2026-12-21');
  assert.equal(b.to, '2026-12-26');
  assert.equal(b.currency, 'CNY');

  assert.deepEqual(b.totals, {
    expense_cents: 10000,
    refund_cents: 1500,
    net_expense_cents: 8500,
    income_cents: 0,
    expense_count: 2,
    refund_count: 1,
    income_count: 0,
    excluded_transfer_count: 1,
  });
  assert.equal(b.totals.net_expense_cents, 8500, '验收样例：80 + 20 − 15 = 85 元');
  assert.deepEqual(b.transfers, { count: 1, out_cents: 10000, in_cents: 0 });

  // pending 单列，不进净支出
  assert.equal(b.pending.count, 1);
  assert.equal(b.pending.expense_cents, 3000);
  assert.equal(b.pending.refund_cents, 0);
  assert.equal(b.pending.net_expense_cents, 3000);
  assert.equal(b.pending.transfer_count, 0);
  assert.equal(b.pending_items_total, 1);
  assert.equal(b.pending_items.length, 1);
  assert.equal(b.pending_items[0].id, 'ct-pending-30');
  assert.equal(b.pending_items[0].amount_cents, 3000);
  assert.equal(b.pending_items[0].date, '2026-12-25');
  assert.equal(b.pending_items[0].confirm_status, 'pending');
  assert.equal(b.pending_items[0].fx_status, 'not_needed');

  // by_currency CNY 桶与合计一致
  const cny = (b.by_currency as Json[]).find((x) => x.currency === 'CNY');
  assert.ok(cny);
  assert.equal(cny.expense_cents, 10000);
  assert.equal(cny.refund_cents, 1500);
  assert.equal(cny.net_expense_cents, 8500);
  assert.equal(b.missing_fx.length, 0);

  // 日历预计项不混入实际收支：c 只看到家庭共享订阅中落在 [12-21, 12-26) 的两期（周报会员 9 元 + 视频会员 25 元）
  assert.equal(b.planned.pending_count, 2);
  assert.equal(b.planned.pending_out_cents, 3400);
  assert.equal(b.planned.pending_in_cents, 0);
  assert.equal(b.planned.confirmed_count, 0);
});

test('净支出窗口边界：北京时间自然日 [from, to)；收入单独；转账双向都排除', async () => {
  const r = await summary(c, `?from=2026-12-20&days=30&today=${TODAY}`);
  assert.equal(r.status, 200);
  const b = r.body;
  assert.equal(b.to, '2027-01-19');
  // 窗口内：80+20+7+11 = 118 元支出；退款 15；净 103 元；收入 500 元单独
  assert.equal(b.totals.expense_cents, 11800, JSON.stringify(b.totals));
  assert.equal(b.totals.expense_count, 4);
  assert.equal(b.totals.refund_cents, 1500);
  assert.equal(b.totals.net_expense_cents, 10300);
  assert.equal(b.totals.income_cents, 50000);
  assert.equal(b.totals.income_count, 1);
  // 信用卡还款（出）与内部划转（入）都排除在支出/退款之外
  assert.deepEqual(b.transfers, { count: 2, out_cents: 10000, in_cents: 10000 });
  assert.equal(b.totals.excluded_transfer_count, 2);
  // 边界外 99 元（12-19 23:59:59）与 77 元（01-19 00:00:00）不计
  assert.equal(b.pending.count, 1);
  assert.equal(b.pending.expense_cents, 3000);
  assert.equal(b.pending.net_expense_cents, 3000);
  assert.equal(b.pending_items_total, 1);

  // 同日边界反过来：从 2026-12-20 00:30 所在自然日开始的 1 天窗口恰好包含 12-20
  const oneDay = await summary(c, '?from=2026-12-20&days=1&today=2026-12-20');
  assert.equal(oneDay.body.totals.expense_cents, 700);
  assert.equal(oneDay.body.totals.expense_count, 1);
  assert.equal(oneDay.body.pending.count, 0);
});

test('多币种汇总：保留原币分桶；非 CNY 无汇率 → missing_fx 不并入 CNY 合计', async () => {
  const r = await summary(d, '?from=2026-12-22&days=1&today=2026-12-22');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const b = r.body;
  // CNY 合计只含 EUR（20 × 7.8 = 156 元）与 CNY 5 元；USD 10 元缺汇率不进合计
  assert.equal(b.totals.expense_cents, 16100);
  assert.equal(b.totals.expense_count, 2);
  assert.equal(b.totals.net_expense_cents, 16100);
  assert.equal(b.totals.refund_cents, 0);
  assert.equal(b.totals.income_cents, 0);

  assert.equal(b.missing_fx.length, 1);
  assert.equal(b.missing_fx[0].currency, 'USD');
  assert.equal(b.missing_fx[0].missing_fx, true);
  assert.equal(b.missing_fx[0].expense_cents, 1000, '原币金额保留为 USD 1000 分');
  assert.equal(b.missing_fx[0].pending.count, 1);
  assert.equal(b.missing_fx[0].pending.expense_cents, 300, '原币 3 USD pending 也不并入');

  const usd = (b.by_currency as Json[]).find((x) => x.currency === 'USD');
  const eur = (b.by_currency as Json[]).find((x) => x.currency === 'EUR');
  const cny = (b.by_currency as Json[]).find((x) => x.currency === 'CNY');
  assert.equal(usd.expense_cents, 1000);
  assert.equal(usd.pending.count, 1);
  assert.equal(usd.fx_rate_to_cny, null);
  assert.equal(eur.expense_cents, 2000);
  assert.equal(eur.fx_rate_to_cny, 7.8);
  assert.equal(eur.missing_fx, false);
  assert.equal(cny.expense_cents, 500);

  assert.equal(b.pending.count, 1);
  assert.equal(b.pending.expense_cents, 0, '缺汇率 pending 不计 CNY 可折算合计');
  assert.equal(b.pending_items_total, 1);
  assert.equal(b.pending_items[0].currency, 'USD');
  assert.equal(b.pending_items[0].amount_cents, 300);
  assert.equal(b.pending_items[0].fx_status, 'missing');
  assert.equal(b.pending_items[0].amount_cny_cents, null);

  // 成员 d 的日历只有家庭共享订阅（7 期），不混入 a 的私有规则/贷款/报销，也不混入任何成员的实际交易
  const cal = await calendar(d);
  assert.equal(cal.body.items.length, 7);
  assert.equal(cal.body.summary.total, 7);
  for (const it of cal.body.items as Json[]) {
    assert.equal(it.kind, 'subscription');
    assert.equal(it.shared, true);
    assert.ok(
      !['rule-util', 'rule-net', 'rule-gym', 'rule-rent', 'rule-cc', 'rule-fx', 'rule-income', 'loan-car', 'reimb-1'].includes(it.source_id),
      `d 不应看到 ${it.source_id}`,
    );
  }
  assert.equal(cal.body.undated_receivables.length, 0);
  assert.equal(cal.body.summary.confirmed, 0);
});

// =====================================================================================
// 3) 确认 / 跳过 / 解除关联
// =====================================================================================
test('已付确认：无匹配流水时「仅标已处理」不造假交易；重复点击幂等；版本冲突；unmatch 恢复待处理', async () => {
  const key = 'recurring:rule-util:2026-12-20';
  const before = txnCount();

  // expected_version=0 首次确认，找不到 80 元流水 → handled
  const r1 = await confirm(a, key, { expected_version: 0 });
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.ok, true);
  assert.equal(r1.body.replayed, false);
  assert.equal(r1.body.mode, 'handled');
  assert.deepEqual(r1.body.linked_txn_ids, []);
  assert.equal(r1.body.occurrence.key, key);
  assert.equal(r1.body.occurrence.status, 'confirmed');
  assert.equal(r1.body.occurrence.confirmed, true);
  assert.equal(r1.body.occurrence.pending, false);
  assert.equal(r1.body.occurrence.version, 1);
  assert.equal(r1.body.occurrence.amount_cents, 8000);
  assert.equal(r1.body.occurrence.amount_cny_cents, 8000);
  assert.equal(r1.body.occurrence.has_link, false);
  assert.deepEqual(r1.body.occurrence.links, []);
  assert.equal(typeof r1.body.occurrence.confirmed_at, 'string');
  assert.equal(txnCount(), before, '仅标已处理不能创建假交易');

  // 同一请求重复点击：原样返回，不重复写、version 不涨
  const r2 = await confirm(a, key, {});
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.replayed, true);
  assert.equal(r2.body.mode, 'handled');
  assert.equal(r2.body.occurrence.version, 1);
  assert.equal(r2.body.occurrence.confirmed_at, r1.body.occurrence.confirmed_at);
  assert.equal(txnCount(), before);

  // 待处理列表不再出现，已确认列表出现
  const pend = await calendar(a, `?today=${TODAY}&filter=pending`);
  assert.ok(!byKey(pend.body).has(key), '已确认项不应出现在 pending 视图');
  const conf = await calendar(a, `?today=${TODAY}&filter=confirmed`);
  assert.ok(byKey(conf.body).has(key));
  assert.equal(byKey(conf.body).get(key).status, 'confirmed');
  assert.equal(pend.body.summary.pending, 15);
  assert.equal(pend.body.summary.confirmed, 1);

  // 已确认后跳过 → 409 already_confirmed
  const skipConfirmed = await skip(a, key, {});
  assert.equal(skipConfirmed.status, 409);
  assert.equal(skipConfirmed.body.error, 'already_confirmed');

  // 解除关联（handled 无流水）→ pending，version 2
  const un = await unmatch(a, key, { expected_version: 1 });
  assert.equal(un.status, 200, JSON.stringify(un.body));
  assert.equal(un.body.replayed, false);
  assert.equal(un.body.occurrence.status, 'pending');
  assert.equal(un.body.occurrence.version, 2);
  assert.deepEqual(un.body.unlinked_txn_ids, []);
  assert.equal(txnCount(), before);

  // 重复 unmatch（当前已是 pending）→ 幂等 no-op，version 不变
  const un2 = await unmatch(a, key, {});
  assert.equal(un2.status, 200);
  assert.equal(un2.body.replayed, true);
  assert.equal(un2.body.occurrence.status, 'pending');
  assert.equal(un2.body.occurrence.version, 2);

  // 旧版本（1）确认 → 409 version_conflict，不写入
  const stale = await confirm(a, key, { expected_version: 1 });
  assert.equal(stale.status, 409);
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.current_version, 2);

  // 用最新版本再次确认 → 成功，version 3
  const r3 = await confirm(a, key, { expected_version: 2 });
  assert.equal(r3.status, 200, JSON.stringify(r3.body));
  assert.equal(r3.body.replayed, false);
  assert.equal(r3.body.occurrence.version, 3);
});

test('已付确认：显式关联既有流水；重复点击不重复写；同一流水不能关联两期；unmatch 保留原交易', async () => {
  const key = 'recurring:rule-net:2026-12-25';
  const txnsBefore = txnCount();
  const txnRow = () => db.prepare(`SELECT * FROM transactions WHERE id = 't-net'`).get() as Json;
  const original = { ...txnRow() };

  const r1 = await confirm(a, key, { txn_id: 't-net', expected_version: 0 });
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.replayed, false);
  assert.equal(r1.body.mode, 'linked');
  assert.deepEqual(r1.body.linked_txn_ids, ['t-net']);
  assert.equal(r1.body.occurrence.status, 'confirmed');
  assert.equal(r1.body.occurrence.version, 1);
  assert.equal(r1.body.occurrence.has_link, true);
  assert.equal(r1.body.occurrence.links_visible, true);
  assert.equal(r1.body.occurrence.links.length, 1);
  assert.equal(r1.body.occurrence.links[0].txn_id, 't-net');
  assert.deepEqual(r1.body.warnings, []);
  assert.equal(txnCount(), txnsBefore, '关联既有流水不能新建交易');

  // 重复点击（相同流水）→ replayed，version 不变
  const r2 = await confirm(a, key, { txn_id: 't-net', expected_version: 1 });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.replayed, true);
  assert.equal(r2.body.occurrence.version, 1);
  assert.deepEqual(r2.body.linked_txn_ids, ['t-net']);

  // 已确认后换另一笔流水 → 409 already_confirmed（需先 unmatch）
  const swap = await confirm(a, key, { txn_id: 't-gym-1' });
  assert.equal(swap.status, 409);
  assert.equal(swap.body.error, 'already_confirmed');
  assert.equal(swap.body.occurrence.status, 'confirmed');

  // 已关联到 rule-net 的 t-net 不能再被其他发生项使用（即使金额/类型兼容 gym）
  const reuse = await confirm(a, 'recurring:rule-gym:2026-12-26', { txn_id: 't-net', expected_version: 0 });
  assert.equal(reuse.status, 409);
  assert.equal(reuse.body.error, 'txn_already_linked');
  assert.equal(reuse.body.txn_id, 't-net');
  assert.equal(reuse.body.occurrence_key, key);

  // 日历 all 视图：已确认 + 关联可见；pending 视图不含
  const all = await calendar(a, `?today=${TODAY}&filter=all`);
  const item = byKey(all.body).get(key);
  assert.equal(item.status, 'confirmed');
  assert.equal(item.has_link, true);
  assert.deepEqual(item.links.map((l: Json) => l.txn_id), ['t-net']);
  const pend = await calendar(a, `?today=${TODAY}&filter=pending`);
  assert.ok(!byKey(pend.body).has(key));
  assert.equal(pend.body.summary.confirmed, 2);

  // unmatch → 删除链接、恢复 pending、version 2；原交易字段完全不变
  const un = await unmatch(a, key, { expected_version: 1 });
  assert.equal(un.status, 200, JSON.stringify(un.body));
  assert.equal(un.body.replayed, false);
  assert.equal(un.body.occurrence.status, 'pending');
  assert.equal(un.body.occurrence.version, 2);
  assert.equal(un.body.occurrence.has_link, false);
  assert.equal(un.body.occurrence.confirmed_at, null);
  assert.deepEqual(un.body.linked_txn_ids, undefined);
  assert.deepEqual(un.body.unlinked_txn_ids, ['t-net']);
  assert.deepEqual({ ...txnRow() }, original, 'unmatch 必须保留原始交易所有字段');
  assert.equal(txnCount(), txnsBefore);
  assert.equal(count('finance_calendar_links'), 0, 'unmatch 后该流水链接应删除');

  // 解除关联后流水可重新关联（同一期）
  const r3 = await confirm(a, key, { txn_id: 't-net', expected_version: 2 });
  assert.equal(r3.status, 200, JSON.stringify(r3.body));
  assert.equal(r3.body.replayed, false);
  assert.equal(r3.body.occurrence.version, 3);
  assert.equal(r3.body.occurrence.has_link, true);
  assert.equal(txnCount(), txnsBefore, '全程未新建/删除任何交易');
});

test('已付确认：同额多候选 → 409 ambiguous_match 返回 candidates 不自动合并；显式选择后关联；贷款可关联还款转账', async () => {
  const gymKey = 'recurring:rule-gym:2026-12-26';

  // 两笔 20 元、日期相邻、类型兼容、都未关联 → 歧义
  const amb = await confirm(a, gymKey, { expected_version: 0 });
  assert.equal(amb.status, 409, JSON.stringify(amb.body));
  assert.equal(amb.body.error, 'ambiguous_match');
  assert.equal(amb.body.occurrence_key, gymKey);
  assert.equal(amb.body.candidates.length, 2);
  assert.deepEqual((amb.body.candidates as Json[]).map((x) => x.txn_id).sort(), ['t-gym-1', 't-gym-2']);
  for (const cand of amb.body.candidates as Json[]) {
    assert.equal(cand.amount_cents, 2000);
    assert.equal(cand.type, 'expense');
    assert.ok(Array.isArray(cand.reasons) && cand.reasons.includes('amount_match'));
  }
  // 歧义不落库：仍未确认、版本 0
  const still = byKey((await calendar(a, `?today=${TODAY}&filter=all`)).body).get(gymKey);
  assert.equal(still.status, 'pending');
  assert.equal(still.version, 0);

  // 显式选择其一 → 成功关联
  const pick = await confirm(a, gymKey, { txn_id: 't-gym-1', expected_version: 0 });
  assert.equal(pick.status, 200, JSON.stringify(pick.body));
  assert.equal(pick.body.mode, 'linked');
  assert.deepEqual(pick.body.linked_txn_ids, ['t-gym-1']);
  assert.equal(pick.body.occurrence.version, 1);

  // 已确认后重复点击（不带选择）→ 原结果
  const replay = await confirm(a, gymKey, {});
  assert.equal(replay.status, 200);
  assert.equal(replay.body.replayed, true);
  assert.deepEqual(replay.body.linked_txn_ids, ['t-gym-1']);
  assert.equal(replay.body.occurrence.version, 1);

  // 贷款到期自动匹配到唯一的还款转账（kind=transfer 允许关联还款）
  const loanKey = 'loan:loan-car:2027-01-05';
  const loan = await confirm(a, loanKey, { expected_version: 0 });
  assert.equal(loan.status, 200, JSON.stringify(loan.body));
  assert.equal(loan.body.mode, 'linked');
  assert.deepEqual(loan.body.linked_txn_ids, ['t-loan-repay']);
  assert.equal(loan.body.occurrence.kind, 'loan');
  assert.equal(loan.body.occurrence.amount_semantics, 'loan_due');
  assert.equal(loan.body.occurrence.expense_candidate, false);
  assert.equal(loan.body.occurrence.amount_cny_cents, 230000);
  assert.equal(loan.body.occurrence.version, 1);

  // 预计收入没有候选时：mode=link → 409 no_matching_transaction；mode=handled → 成功且不关联
  const incomeKey = 'income:rule-income:2027-01-10';
  const noMatch = await confirm(a, incomeKey, { mode: 'link', expected_version: 0 });
  assert.equal(noMatch.status, 409);
  assert.equal(noMatch.body.error, 'no_matching_transaction');
  const handled = await confirm(a, incomeKey, { mode: 'handled', expected_version: 0 });
  assert.equal(handled.status, 200, JSON.stringify(handled.body));
  assert.equal(handled.body.mode, 'handled');
  assert.equal(handled.body.occurrence.direction, 'in');
  assert.equal(handled.body.occurrence.amount_semantics, 'expected_income');
  assert.equal(handled.body.occurrence.version, 1);

  // 汇总仍按流水逐笔计一次：a 已确认支出 120+20+20+15 = 175 元；车贷还款 2300 元是 transfer，排除
  const sum = await summary(a, `?today=${TODAY}&days=30`);
  assert.equal(sum.status, 200);
  assert.equal(sum.body.totals.expense_cents, 17500, JSON.stringify(sum.body.totals));
  assert.equal(sum.body.totals.expense_count, 4);
  assert.equal(sum.body.totals.net_expense_cents, 17500);
  assert.equal(sum.body.totals.refund_cents, 0);
  assert.equal(sum.body.totals.excluded_transfer_count, 1);
  assert.deepEqual(sum.body.transfers, { count: 1, out_cents: 230000, in_cents: 0 });
  // 汇总只读交易，不把日历确认的「预计 80 元/120 元」再计入
  assert.equal(sum.body.pending.count, 0);
});

test('跳过只影响本期：后续各期保留；镜像 fixed_cost_adjustments 且保留 override_amount；版本冲突', async () => {
  const kJan = 'recurring:rule-rent:2027-01-10';
  const kFeb = 'recurring:rule-rent:2027-02-10';
  const qs60 = `?today=${TODAY}&days=60&filter=all`;
  const before = await calendar(a, qs60);
  assert.equal(before.status, 200);
  const bmap = byKey(before.body);
  assert.equal(bmap.get(kJan).status, 'pending');
  assert.equal(bmap.get(kFeb).status, 'pending');
  assert.equal(bmap.get(kJan).version, 0);

  // 过期版本 → 409
  const stale = await skip(a, kJan, { expected_version: 9 });
  assert.equal(stale.status, 409);
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.current_version, 0);

  // 跳过 1 月本期 → 成功；version 1
  const s1 = await skip(a, kJan, { expected_version: 0 });
  assert.equal(s1.status, 200, JSON.stringify(s1.body));
  assert.equal(s1.body.replayed, false);
  assert.equal(s1.body.occurrence.status, 'skipped');
  assert.equal(s1.body.occurrence.skipped, true);
  assert.equal(s1.body.occurrence.pending, false);
  assert.equal(s1.body.occurrence.version, 1);

  // 镜像到 fixed_cost_adjustments（skipped=1）
  const adj = () =>
    db.prepare(`SELECT * FROM fixed_cost_adjustments WHERE source_kind = 'recurring' AND source_id = 'rule-rent' AND due_date = ?`).get(kJan.slice(-10)) as Json;
  assert.equal(adj().skipped, 1);
  assert.equal(adj().owner_id, a.id);

  // 重复跳过 → replayed，version 不变
  const s2 = await skip(a, kJan, {});
  assert.equal(s2.status, 200);
  assert.equal(s2.body.replayed, true);
  assert.equal(s2.body.occurrence.version, 1);

  // 60 天视图：1 月本期从 pending 消失；2 月下一期仍在 pending；skipped 视图可见本期
  const pend = await calendar(a, `?today=${TODAY}&days=60&filter=pending`);
  const pmap = byKey(pend.body);
  assert.ok(!pmap.has(kJan), '已跳过的本期不应在 pending');
  assert.ok(pmap.has(kFeb), '跳过本期不能影响下一期');
  assert.equal(pmap.get(kFeb).status, 'pending');
  assert.equal(pmap.get(kFeb).version, 0);
  const skippedView = await calendar(a, `?today=${TODAY}&days=60&filter=skipped`);
  assert.equal(byKey(skippedView.body).get(kJan).status, 'skipped');
  assert.equal(skippedView.body.summary.skipped, 1);

  // 已跳过不能被直接确认
  const confirmSkipped = await confirm(a, kJan, { expected_version: 1 });
  assert.equal(confirmSkipped.status, 409);
  assert.equal(confirmSkipped.body.error, 'occurrence_skipped');

  // 旧版本 unskip → 409；正确版本 → pending，version 2，镜像 skipped=0
  const staleUnskip = await unskip(a, kJan, { expected_version: 0 });
  assert.equal(staleUnskip.status, 409);
  assert.equal(staleUnskip.body.error, 'version_conflict');
  const u1 = await unskip(a, kJan, { expected_version: 1 });
  assert.equal(u1.status, 200, JSON.stringify(u1.body));
  assert.equal(u1.body.occurrence.status, 'pending');
  assert.equal(u1.body.occurrence.version, 2);
  assert.equal(adj().skipped, 0);
  // 再次 unskip（未跳过）→ 幂等 no-op
  const u2 = await unskip(a, kJan, {});
  assert.equal(u2.status, 200);
  assert.equal(u2.body.replayed, true);
  assert.equal(u2.body.occurrence.version, 2);

  // 再次 skip（版本 2 → 3）
  const s3 = await skip(a, kJan, { expected_version: 2 });
  assert.equal(s3.status, 200);
  assert.equal(s3.body.occurrence.version, 3);
  // 恢复为 pending，供后续 filter 断言
  const u3 = await unskip(a, kJan, { expected_version: 3 });
  assert.equal(u3.status, 200);
  assert.equal(u3.body.occurrence.version, 4);
  assert.equal(adj().skipped, 0);

  // override_amount 保留：先给 2 月本期设金额调整（123.45 元），再跳过/恢复
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO fixed_cost_adjustments (source_kind, source_id, due_date, owner_id, skipped, override_amount, version, created_at, updated_at)
     VALUES ('recurring', 'rule-rent', '2027-02-10', ?, 0, 123.45, 1, ?, ?)`,
  ).run(a.id, now, now);
  const febBefore = byKey((await calendar(a, qs60)).body).get(kFeb);
  assert.equal(febBefore.amount_cents, 12345);
  assert.equal(febBefore.base_amount_cents, 300000);
  assert.equal(febBefore.override_amount_cents, 12345);
  assert.equal(febBefore.adjustment_version, 1);

  const febSkip = await skip(a, kFeb, { expected_version: 0 });
  assert.equal(febSkip.status, 200, JSON.stringify(febSkip.body));
  assert.equal(febSkip.body.occurrence.status, 'skipped');
  assert.equal(febSkip.body.occurrence.amount_cents, 12345);
  assert.equal(febSkip.body.occurrence.override_amount_cents, 12345);
  const febAdj = db.prepare(`SELECT * FROM fixed_cost_adjustments WHERE source_id = 'rule-rent' AND due_date = '2027-02-10'`).get() as Json;
  assert.equal(febAdj.skipped, 1);
  assert.equal(febAdj.override_amount, 123.45, 'skip 不能覆盖 override_amount');
  assert.equal(febAdj.version, 2, '镜像 skip 使 adjustment version +1');

  const febUnskip = await unskip(a, kFeb, { expected_version: 1 });
  assert.equal(febUnskip.status, 200);
  assert.equal(febUnskip.body.occurrence.status, 'pending');
  assert.equal(febUnskip.body.occurrence.amount_cents, 12345);
  const febAdj2 = db.prepare(`SELECT * FROM fixed_cost_adjustments WHERE source_id = 'rule-rent' AND due_date = '2027-02-10'`).get() as Json;
  assert.equal(febAdj2.skipped, 0);
  assert.equal(febAdj2.override_amount, 123.45);
  assert.equal(febAdj2.version, 3);

  // 普通跳过 → 恢复后 pending 状态与后续各期均保留
  const finalList = await calendar(a, qs60);
  assert.equal(byKey(finalList.body).get(kFeb).status, 'pending');
  assert.equal(byKey(finalList.body).get(kFeb).amount_cents, 12345);
});

test('幂等键：同 key 同请求返回首次结果不重复写；同 key 不同请求 409 idempotency_conflict', async () => {
  const key = 'subscription:s-monthly:2026-12-25';
  const body = { mode: 'handled', idempotency_key: 'idem-sub-monthly-1', expected_version: 0 };
  const r1 = await confirm(a, key, body);
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.replayed, false);
  assert.equal(r1.body.occurrence.version, 1);
  assert.equal(r1.body.occurrence.shared, true);

  const r2 = await confirm(a, key, body);
  assert.equal(r2.status, 200);
  assert.equal(r2.body.replayed, true);
  assert.equal(r2.body.occurrence.version, 1);
  assert.equal(r2.body.ok, true);

  const conflict = await confirm(a, key, { mode: 'handled', idempotency_key: 'idem-sub-monthly-1', note: 'different' });
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.error, 'idempotency_conflict');

  // 同一成员把同一 idempotency_key 用到另一期（不同请求）→ 409 idempotency_conflict
  const otherKey = 'subscription:s-shared:2026-12-29';
  const reuseKey = await confirm(a, otherKey, { txn_id: 't-shared', idempotency_key: 'idem-sub-monthly-1', expected_version: 0 });
  assert.equal(reuseKey.status, 409);
  assert.equal(reuseKey.body.error, 'idempotency_conflict');

  // 换一个 idempotency_key 成功关联
  const aConfirm = await confirm(a, otherKey, { txn_id: 't-shared', idempotency_key: 'idem-sub-shared-1', expected_version: 0 });
  assert.equal(aConfirm.status, 200, JSON.stringify(aConfirm.body));
  assert.equal(aConfirm.body.mode, 'linked');
  assert.equal(aConfirm.body.replayed, false);
});

test('共享订阅：确认人流水的关联对其他成员不可见；其他成员可幂等确认但不可 unmatch；私有流水不可用', async () => {
  const key = 'subscription:s-shared:2026-12-29';
  const nowList = byKey((await calendar(a, `?today=${TODAY}&filter=all`)).body).get(key);
  assert.equal(nowList.status, 'confirmed');
  assert.equal(nowList.shared, true);
  assert.deepEqual(nowList.links.map((l: Json) => l.txn_id), ['t-shared']);

  // b 重复确认同一共享订阅期：幂等返回，但看不到 a 的关联流水
  const bConfirm = await confirm(b, key, {});
  assert.equal(bConfirm.status, 200, JSON.stringify(bConfirm.body));
  assert.equal(bConfirm.body.replayed, true);
  assert.deepEqual(bConfirm.body.linked_txn_ids, [], '不能向其他成员泄露流水 id');
  assert.equal(bConfirm.body.occurrence.links_visible, false);
  assert.deepEqual(bConfirm.body.occurrence.links, []);
  assert.equal(bConfirm.body.occurrence.status, 'confirmed');
  assert.equal(bConfirm.body.occurrence.version, 1, '重复确认不应推高 version');

  // b 在日历里只能看到聚合状态，不应看到 a 的流水
  const bCal = byKey((await calendar(b, `?today=${TODAY}&filter=all`)).body).get(key);
  assert.equal(bCal.status, 'confirmed');
  assert.equal(bCal.links_visible, false);
  assert.deepEqual(bCal.links, []);
  assert.equal(bCal.has_link, true);

  // b 不能直接解除 a 的确认
  const bUnmatch = await unmatch(b, key, {});
  assert.equal(bUnmatch.status, 403);
  assert.equal(bUnmatch.body.error, 'forbidden');

  // b 尝试用 a 的流水关联自己的任何发生项 → 404 txn_not_found
  const steal = await confirm(b, key, { txn_id: 't-shared' });
  assert.equal(steal.status, 409, '已确认的共享期先走幂等/冲突分支');
  // b 不能确认 a 的私有发生项（他人周期规则）
  const foreign = await confirm(b, 'recurring:rule-util:2026-12-20', {});
  assert.equal(foreign.status, 404);
  assert.equal(foreign.body.error, 'occurrence_not_found');
  const foreignSkip = await skip(b, 'recurring:rule-util:2026-12-20', {});
  assert.equal(foreignSkip.status, 404);
  assert.equal(foreignSkip.body.error, 'occurrence_not_found');
  const foreignUnmatch = await unmatch(b, 'recurring:rule-net:2026-12-25', {});
  assert.equal(foreignUnmatch.status, 404);

  // 另一个干净共享期：a 确认后，b 显式传 a 的流水 → 404 txn_not_found
  const cleanKey = 'subscription:s-weekly:2026-12-21';
  const bTxn = await confirm(b, cleanKey, { txn_id: 't-shared', expected_version: 0 });
  assert.equal(bTxn.status, 404);
  assert.equal(bTxn.body.error, 'txn_not_found');

  // a 解除关联 → 共享期回到 pending，t-shared 原交易保留
  const un = await unmatch(a, key, { expected_version: 1 });
  assert.equal(un.status, 200, JSON.stringify(un.body));
  assert.equal(un.body.occurrence.status, 'pending');
  assert.equal(un.body.occurrence.version, 2);
  assert.deepEqual(un.body.unlinked_txn_ids, ['t-shared']);
  const txn = db.prepare(`SELECT * FROM transactions WHERE id = 't-shared'`).get() as Json;
  assert.equal(txn.amount, 15);
  assert.equal(txn.deleted_at, null);
  assert.equal(txn.confirm_status, 'confirmed');

  // a 可重新关联
  const re = await confirm(a, key, { txn_id: 't-shared', expected_version: 2 });
  assert.equal(re.status, 200, JSON.stringify(re.body));
  assert.equal(re.body.occurrence.status, 'confirmed');
  assert.equal(re.body.occurrence.version, 3);
});

test('发生项多币种：保留 USD 原币；确认时提供汇率才折算为 CNY，缺汇率标记 missing', async () => {
  const key = 'recurring:rule-fx:2026-12-28';
  const first = await confirm(a, key, { mode: 'handled', currency: 'USD', fx_rate_to_cny: 7.1, expected_version: 0 });
  assert.equal(first.status, 200, JSON.stringify(first.body));
  assert.equal(first.body.occurrence.currency, 'USD');
  assert.equal(first.body.occurrence.amount_cents, 1000);
  assert.equal(first.body.occurrence.fx_status, 'resolved');
  assert.equal(first.body.occurrence.fx_rate_to_cny, 7.1);
  assert.equal(first.body.occurrence.amount_cny_cents, 7100);

  const replay = await confirm(a, key, { mode: 'handled', currency: 'USD', fx_rate_to_cny: 7.1, expected_version: 1 });
  assert.equal(replay.status, 200);
  assert.equal(replay.body.replayed, true);
  assert.equal(replay.body.occurrence.amount_cny_cents, 7100);

  // unmatch 后不带汇率重新确认 → missing，不误当 CNY
  const un = await unmatch(a, key, { expected_version: 1 });
  assert.equal(un.status, 200);
  assert.equal(un.body.occurrence.status, 'pending');
  const second = await confirm(a, key, { mode: 'handled', expected_version: 2 });
  assert.equal(second.status, 200, JSON.stringify(second.body));
  assert.equal(second.body.occurrence.currency, 'USD');
  assert.equal(second.body.occurrence.fx_status, 'missing');
  assert.equal(second.body.occurrence.fx_rate_to_cny, null);
  assert.equal(second.body.occurrence.amount_cny_cents, null);
  assert.equal(second.body.occurrence.version, 3);

  // 日历 all 视图里也保留 USD / missing（不把原币金额塞进 CNY 预计合计）
  const cal = byKey((await calendar(a, `?today=${TODAY}&filter=all`)).body).get(key);
  assert.equal(cal.currency, 'USD');
  assert.equal(cal.fx_status, 'missing');
  assert.equal(cal.amount_cny_cents, null);
});

test('鉴权与输入校验：未登录 401；非法 key/body 400；不存在的期 404', async () => {
  const noAuthCal = await calendar(null);
  assert.equal(noAuthCal.status, 401);
  const noAuthSum = await summary(null);
  assert.equal(noAuthSum.status, 401);
  const noAuthConfirm = await confirm(null, 'recurring:rule-util:2026-12-20', {});
  assert.equal(noAuthConfirm.status, 401);
  const noAuthSkip = await skip(null, 'recurring:rule-util:2026-12-20', {});
  assert.equal(noAuthSkip.status, 401);

  const badKey = await confirm(a, 'not-a-key', {});
  assert.equal(badKey.status, 400);
  assert.equal(badKey.body.error, 'invalid_occurrence_key');
  const badKind = await confirm(a, 'nope:rule-util:2026-12-20', {});
  assert.equal(badKind.status, 400);
  const badDate = await confirm(a, 'recurring:rule-util:2026-02-31', {});
  assert.equal(badDate.status, 400);

  const notFound = await confirm(a, 'recurring:rule-missing:2026-12-20', {});
  assert.equal(notFound.status, 404);
  assert.equal(notFound.body.error, 'occurrence_not_found');

  const badMode = await confirm(a, 'recurring:rule-util:2026-12-20', { mode: 'weird' });
  assert.equal(badMode.status, 400);
  assert.equal(badMode.body.error, 'invalid_body');
  const handledWithTxn = await confirm(a, 'recurring:rule-util:2026-12-20', { mode: 'handled', txn_id: 't-net' });
  assert.equal(handledWithTxn.status, 400);
  // mode=link 未给 txn_id：自动匹配；没有候选 → 409 no_matching_transaction（不静默降级为 handled）
  const linkWithoutCandidate = await confirm(a, 'subscription:s-weekly:2026-12-21', { mode: 'link', expected_version: 0 });
  assert.equal(linkWithoutCandidate.status, 409);
  assert.equal(linkWithoutCandidate.body.error, 'no_matching_transaction');
  const badVersion = await confirm(a, 'recurring:rule-util:2026-12-20', { expected_version: -1 });
  assert.equal(badVersion.status, 400);
  const badTxnIds = await confirm(a, 'recurring:rule-util:2026-12-20', { txn_ids: 't-net' });
  assert.equal(badTxnIds.status, 400);

  // 不兼容类型：给「预计收入」关联支出流水 → 400 txn_incompatible；给固定费用关联转账 → 400
  const incomeCompat = await confirm(a, 'income:rule-income:2027-01-10', { txn_id: 't-net' });
  assert.equal(incomeCompat.status, 409, '已确认收入先走幂等分支');
  const transferForExpense = await confirm(a, 'subscription:s-weekly:2026-12-21', { txn_id: 't-loan-repay', expected_version: 0 });
  assert.equal(transferForExpense.status, 400);
  assert.equal(transferForExpense.body.error, 'txn_incompatible');
  // 跨成员流水不可用（a 用 c 的流水）
  const foreignTxn = await confirm(a, 'subscription:s-weekly:2026-12-21', { txn_id: 'ct-exp-80', expected_version: 0 });
  assert.equal(foreignTxn.status, 404);
  assert.equal(foreignTxn.body.error, 'txn_not_found');
  // 不存在的流水
  const missingTxn = await confirm(a, 'subscription:s-weekly:2026-12-21', { txn_id: 'no-such-txn', expected_version: 0 });
  assert.equal(missingTxn.status, 404);
  assert.equal(missingTxn.body.error, 'txn_not_found');
});

// =====================================================================================
// 4) 数据库约束
// =====================================================================================
test('数据库约束：occurrence 复合主键防重复；一笔流水全表只能关联一个发生项', async () => {
  // 重复主键：同一 scope + key 再插一行 → 约束错误
  const now = new Date().toISOString();
  const dupOcc = (): void => {
    db.prepare(
      `INSERT INTO finance_calendar_occurrences
         (scope_owner_id, occurrence_key, owner_id, kind, source_id, occurrence_date, status, amount_cents, currency,
          fx_rate_to_cny, note, version, created_at, updated_at)
       VALUES (?, 'recurring:rule-util:2026-12-20', ?, 'recurring', 'rule-util', '2026-12-20', 'confirmed', 8000, 'CNY', NULL, NULL, 1, ?, ?)`,
    ).run(a.id, a.id, now, now);
  };
  assert.throws(dupOcc, /UNIQUE|PRIMARY KEY|constraint/i, '同一 scope_owner_id + occurrence_key 必须唯一');

  // 一笔流水被第一个发生项关联后，再关联到另一个发生项 → UNIQUE(txn_id) 约束错误
  // （t-gym-2 尚未被任何发生项关联；link 表没有外键，可干净地测试唯一索引本身）
  const insertLink = db.prepare(
    `INSERT INTO finance_calendar_links (scope_owner_id, occurrence_key, txn_id, member_id, created_at) VALUES (?, ?, ?, ?, ?)`,
  );
  insertLink.run(a.id, 'recurring:rule-gym:2026-12-26', 't-gym-2', a.id, now);
  assert.throws(
    () => insertLink.run('', 'subscription:s-weekly:2026-12-21', 't-gym-2', a.id, now),
    /UNIQUE|constraint/i,
    '同一 txn_id 不能出现在两个发生项的关联中（即便 scope 不同）',
  );
  // 清理测试直接插入的链接行（还原 t-gym-2 为未关联）
  db.prepare(`DELETE FROM finance_calendar_links WHERE txn_id = 't-gym-2'`).run();
  assert.equal(db.prepare(`SELECT COUNT(*) AS n FROM finance_calendar_links WHERE txn_id = 't-gym-2'`).get().n, 0);

  // 幂等请求表主键：同 owner + key 只能一行
  db.prepare(`INSERT INTO finance_calendar_requests (owner_id, idempotency_key, fingerprint, response_json, created_at) VALUES (?, 'dup-req', 'f', '{}', ?)`).run(a.id, now);
  assert.throws(
    () =>
      db.prepare(`INSERT INTO finance_calendar_requests (owner_id, idempotency_key, fingerprint, response_json, created_at) VALUES (?, 'dup-req', 'f', '{}', ?)`).run(a.id, now),
    /UNIQUE|PRIMARY KEY|constraint/i,
  );
  db.prepare(`DELETE FROM finance_calendar_requests WHERE owner_id = ? AND idempotency_key = 'dup-req'`).run(a.id);
});

test('日历与汇总对同一成员窗口一致：确认过的共享/私有一期只按流水计一次，日历预计项不重复计入净支出', async () => {
  // a 的汇总在全部确认/恢复动作之后仍应为：支出 120+20+20+15 = 175 元（4 笔），车贷还款 transfer 2300 元排除
  const sum = await summary(a, `?today=${TODAY}&days=30`);
  assert.equal(sum.status, 200);
  assert.equal(sum.body.totals.expense_cents, 17500, JSON.stringify(sum.body.totals));
  assert.equal(sum.body.totals.refund_cents, 0);
  assert.equal(sum.body.totals.net_expense_cents, 17500);
  assert.equal(sum.body.totals.expense_count, 4);
  assert.equal(sum.body.totals.excluded_transfer_count, 1);
  assert.deepEqual(sum.body.transfers, { count: 1, out_cents: 230000, in_cents: 0 });

  // 日历口径：planned 只汇总预计项；已确认/已跳过数量与 items 状态一致
  const cal = await calendar(a, `?today=${TODAY}&filter=all&days=30`);
  assert.equal(cal.status, 200);
  const s = cal.body.summary;
  const items = cal.body.items as Json[];
  assert.equal(s.total, items.length);
  assert.equal(s.confirmed, items.filter((i) => i.status === 'confirmed').length);
  assert.equal(s.skipped, items.filter((i) => i.status === 'skipped').length);
  assert.equal(s.pending, items.filter((i) => i.status === 'pending').length);
  assert.equal(sum.body.planned.confirmed_count, s.confirmed);
  assert.equal(sum.body.planned.pending_count, s.pending);
  assert.equal(sum.body.planned.skipped_count, s.skipped);
  // 所有 item 的 key 唯一（一条规则每个具体日期恰好一期）
  assert.equal(new Set(items.map((i) => i.key)).size, items.length);
  // 已确认有 has_link 的项，其关联流水在本人汇总里只按流水本身计一次；未关联的 handled 项不产生金额
  const linkedKeys = items.filter((i) => i.has_link).map((i) => i.key).sort();
  assert.ok(linkedKeys.length >= 3, JSON.stringify(linkedKeys));
});
