/**
 * LifeOS 2.7.x · 退换货与保修跟踪（after-sales）集成测试
 * 运行：cd server && npx tsx --test test/after-sales.test.ts
 *
 * 覆盖：
 *  - 一单两件只退一件、分两次退款后仅 item1 结清，item2 保修仍 active（T7）；
 *  - 实际退款到账写 after_sales_refunds，并通过 after_sales_ledger_links 关联原账本（不改写 transactions）；
 *  - 超额退款 409 over_refund（含 latest），未到账不自动结清；
 *  - 换货 replacement_shipped → replacement_received，不产生退款，也不能登记退款；
 *  - 期限未知保持 null，绝不编造；显式 PATCH 才更新/清空；默认按条目继承 case deadline；
 *  - 退款幂等键重放取回原结果、同键异载荷 409；case 版本冲突 409 + latest；
 *  - 跨成员读写拒绝；无 Key 401；不能从他人交易建单；
 *  - 提醒候选（临期期限 / 等待退款）、超期优先、key 去重 helper；
 *  - 资产/资产文档关联，保修剩余天数回落至资产保修期；期限未知时剩余天数为 null。
 * 原则：mkdtempSync 独立临时目录 + 空 SQLite，所有环境变量在动态 import 前写入，绝不触碰真实库。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-after-sales-'));
const ADMIN_KEY = 'lof_as_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'after-sales.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { addDaysYmd, shanghaiYmd } = await import('../src/lib/period.js');
const { dedupeAfterSalesReminders } = await import('../src/lib/after-sales.js');

type Member = { id: string; name: string; role: string; key: string };
type Res = { status: number; body: any };
type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

let app: Json;
let db: Json;
let admin: Member;
let bob: Member;
let txnSeq = 0;

async function call(method: 'GET' | 'POST' | 'PATCH', url: string, who: Member | null, payload?: unknown): Promise<Res> {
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

const createCase = (who: Member, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', '/api/after-sales', who, payload);
const getCase = (who: Member | null, id: string): Promise<Res> => call('GET', `/api/after-sales/${id}`, who);
const patchCase = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('PATCH', `/api/after-sales/${id}`, who, payload);
const refund = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/after-sales/${id}/refunds`, who, payload);
const event = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/after-sales/${id}/events`, who, payload);
const linkAsset = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/after-sales/${id}/link-asset`, who, payload);

/** 直接种一笔真实账本流水（原账本由其他模块维护；本模块只关联不改写）。 */
function seedTxn(
  ownerId: string,
  amountYuan: number,
  opts: { type?: 'expense' | 'income'; kind?: string; note?: string } = {},
): string {
  const id = `as-txn-${++txnSeq}`;
  const ts = nowIso();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, kind, note, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    ownerId,
    amountYuan,
    opts.type ?? 'expense',
    opts.kind ?? (opts.type === 'income' ? 'refund' : 'payment'),
    opts.note ?? null,
    ts,
    ts,
    ts,
  );
  return id;
}

function seedAsset(id: string, name: string, warrantyExpiry: string | null): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO assets (id, name, purchase_price, purchase_date, warranty_expiry, status, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, 'active', ?, ?)`,
  ).run(id, name, 399, '2026-01-01', warrantyExpiry, ts, ts);
}

function seedAssetDoc(id: string, assetId: string, ownerId: string, visibility: 'family' | 'self'): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO asset_documents (id, asset_id, owner_id, title, doc_type, visibility, created_at, updated_at)
     VALUES (?, ?, ?, ?, 'warranty', ?, ?, ?)`,
  ).run(id, assetId, ownerId, '保修凭证', visibility, ts, ts);
}

const itemOf = (view: Json, itemId: string): Json => (view.items as Json[]).find((i) => i.id === itemId);

test.before(async () => {
  mkdirSync(join(TEST_ROOT, 'backups'), { recursive: true });
  bootstrapAdmin();
  app = await buildApp();
  // 路由与建表由 app.ts buildApp() 统一注册，测试不再手动注册
  db = getDb();

  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');
  admin = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  const r = await call('POST', '/api/members', admin, { name: '售后测试成员B' });
  assert.equal(r.status, 201, `创建成员 B 失败: ${JSON.stringify(r.body)}`);
  const bobRow = findMemberByKey(r.body.api_key);
  assert.ok(bobRow, '应能按 api_key 找到成员 B');
  bob = { id: bobRow!.id, name: bobRow!.name, role: bobRow!.role, key: r.body.api_key };
});

test.after(async () => {
  try {
    if (app) await app.close();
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

test('一单两件只退一件：分两次到账后 item1 结清，item2 保修仍 active；原账本不被改写', async () => {
  const today = shanghaiYmd();
  const deadline = addDaysYmd(today, 5);
  const warranty = addDaysYmd(today, 365);

  const srcTxn = seedTxn(admin.id, 259.0, { note: '耳机套装' });
  const srcBefore = db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(srcTxn);
  const refundTxn1 = seedTxn(admin.id, 40.0, { type: 'income', kind: 'refund', note: '第一笔退款' });
  const refundTxn2 = seedTxn(admin.id, 60.0, { type: 'income', kind: 'refund', note: '第二笔退款' });
  const refundTxn1Before = db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(refundTxn1);

  let r = await createCase(admin, {
    source_txn_id: srcTxn,
    title: '耳机套装售后',
    items: [
      { name: '左耳耳机', paid_cents: 12000, refundable_cents: 10000, resolution: 'return', deadline },
      { name: '充电盒（保修）', paid_cents: 13900, resolution: 'warranty', warranty_expiry: warranty },
    ],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  let view = r.body;
  assert.equal(view.version, 1);
  assert.equal(view.status, 'open');
  assert.equal(view.items.length, 2);
  assert.equal(view.source_txn_id, srcTxn);
  assert.equal(view.totals.refundable_cents, 10000);
  assert.equal(view.totals.remaining_cents, 10000);
  const item1 = view.items[0];
  const item2 = view.items[1];
  assert.equal(item1.status, 'opened');
  assert.equal(item1.deadline, deadline);
  assert.equal(item1.deadline_state, 'upcoming');
  assert.equal(item1.refundable_cents, 10000);
  assert.equal(item1.remaining_cents, 10000);
  // 未填期限/保修截止日：保持 null，绝不编造
  assert.equal(item2.status, 'warranty_active');
  assert.equal(item2.deadline, null);
  assert.equal(item2.warranty_expiry, warranty);
  assert.equal(item2.warranty_remaining_days, 365);
  assert.equal(item2.warranty_active, true);
  assert.equal(item2.refundable_cents, 0);
  assert.equal(item2.remaining_cents, 0);
  // 源交易已在新关系表登记，但原账本行完全没动
  assert.deepEqual(view.links.map((l: Json) => l.relation_type), ['source']);
  assert.equal(view.links[0].txn_id, srcTxn);
  assert.equal(view.links[0].amount_cents, 25900);

  // 记录寄回（仅用户填写物流才存占位，不外部查询）
  r = await event(admin, caseId, {
    item_id: item1.id,
    type: 'return_shipped',
    expected_version: 1,
    note: '顺丰上门取件',
    shipment: { carrier: '顺丰', tracking_no: 'SF1000000001' },
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  view = r.body;
  assert.equal(view.version, 2);
  assert.equal(itemOf(view, item1.id).status, 'return_shipped');
  assert.deepEqual(itemOf(view, item1.id).shipment, { carrier: '顺丰', tracking_no: 'SF1000000001' });
  assert.equal(itemOf(view, item1.id).note ?? null, null);

  r = await event(admin, caseId, { item_id: item1.id, type: 'awaiting_refund', expected_version: 2 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  view = r.body;
  assert.equal(view.version, 3);
  assert.equal(itemOf(view, item1.id).status, 'awaiting_refund');

  // 第一笔真实到账：4000 分
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 4000,
    expected_version: 3,
    idempotency_key: 'refund-k1',
    txn_id: refundTxn1,
    note: '第一笔到账',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  view = r.body;
  assert.equal(view.idempotent, false);
  assert.equal(view.version, 4);
  assert.equal(itemOf(view, item1.id).status, 'partially_refunded');
  assert.equal(itemOf(view, item1.id).refunded_cents, 4000);
  assert.equal(itemOf(view, item1.id).remaining_cents, 6000);
  // 只退一件：item1 尚未结清（还差 6000），案件仍 open；item2 保修条目原样保持
  assert.equal(view.status, 'open');
  assert.equal(itemOf(view, item2.id).status, 'warranty_active');
  assert.equal(itemOf(view, item2.id).warranty_remaining_days, 365);
  assert.equal(view.refunds.length, 1);
  assert.equal(view.refunds[0].amount_cents, 4000);
  assert.equal(view.refunds[0].txn_id, refundTxn1);

  // 超额退款被拒：应退 7000 > 剩余 6000；不写退款、不动版本，并返回最新视图
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 7000,
    expected_version: 4,
    idempotency_key: 'refund-over',
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'over_refund');
  assert.equal(r.body.remaining_cents, 6000);
  assert.equal(r.body.latest.version, 4);
  assert.equal(itemOf(r.body.latest, item1.id).remaining_cents, 6000);
  assert.equal(
    (db.prepare(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE item_id = ?`).get(item1.id) as Json).n,
    1,
    '被拒的超额退款不得落库',
  );

  // 幂等重放：响应丢失后仍用旧的 expected_version 重试首笔 → 取回原结果，不重复加钱
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 4000,
    expected_version: 3,
    idempotency_key: 'refund-k1',
    txn_id: refundTxn1,
    note: '第一笔到账',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.idempotent, true);
  assert.ok(r.body.refund.id, '重放应返回原退款记录');
  assert.equal(r.body.version, 4, '重放不应再次涨版本');
  assert.equal(r.body.refunds.length, 1, '重放不应重复写退款');
  assert.equal(itemOf(r.body, item1.id).refunded_cents, 4000);
  assert.equal(r.body.refund.txn_id, refundTxn1);

  // 同幂等键但载荷不同：409 idempotency_conflict
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 5000,
    expected_version: 4,
    idempotency_key: 'refund-k1',
    txn_id: refundTxn1,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'idempotency_conflict');
  assert.equal(r.body.latest.version, 4);
  assert.equal(r.body.latest.refunds.length, 1);

  // 第二笔到账 6000 分 → 恰好等于确认可退 10000，item1 才结清
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 6000,
    expected_version: 4,
    idempotency_key: 'refund-k2',
    txn_id: refundTxn2,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  view = r.body;
  assert.equal(view.version, 5);
  assert.equal(itemOf(view, item1.id).status, 'settled');
  assert.equal(itemOf(view, item1.id).refunded_cents, 10000);
  assert.equal(itemOf(view, item1.id).remaining_cents, 0);
  assert.ok(itemOf(view, item1.id).settled_at, '结清应写入 settled_at');
  assert.equal(view.totals.refunded_cents, 10000);
  assert.equal(view.totals.remaining_cents, 0);
  // 关键：仅 item1 结清；item2 保修仍 active，案件不是全部 settled
  assert.equal(view.status, 'partially_settled');
  assert.equal(itemOf(view, item2.id).status, 'warranty_active');
  assert.equal(itemOf(view, item2.id).warranty_remaining_days, 365);
  assert.equal(itemOf(view, item2.id).refunded_cents, 0);
  assert.equal(view.totals.settled_item_count, 1);
  assert.equal(view.totals.item_count, 2);

  // 时间线：shipped / waiting / partial / settled 都在，按发生顺序
  assert.deepEqual(
    view.events.map((e: Json) => e.type),
    ['case_created', 'item_opened', 'item_opened', 'return_shipped', 'awaiting_refund', 'partially_refunded', 'settled'],
  );
  const settledEvent = view.events[view.events.length - 1];
  assert.equal(settledEvent.item_id, item1.id);
  assert.equal(settledEvent.from_status, 'partially_refunded');
  assert.equal(settledEvent.to_status, 'settled');
  assert.equal(settledEvent.meta.amount_cents, 6000);
  assert.equal(settledEvent.meta.refunded_cents, 10000);
  assert.equal(settledEvent.meta.remaining_cents, 0);
  assert.equal(settledEvent.meta.installment, 2);
  assert.ok(settledEvent.meta.refund_id);

  // 关系表：1 条 source + 2 条 refund；退款流水已关联，原账本行未被改写
  assert.equal(view.links.length, 3);
  const refundLinks = view.links.filter((l: Json) => l.relation_type === 'refund');
  assert.equal(refundLinks.length, 2);
  assert.deepEqual(
    refundLinks.map((l: Json) => [l.txn_id, l.amount_cents]).sort(),
    [
      [refundTxn1, 4000],
      [refundTxn2, 6000],
    ].sort(),
  );
  for (const l of refundLinks) {
    assert.equal(l.item_id, item1.id);
    assert.ok(view.refunds.some((rf: Json) => rf.id === l.refund_id));
  }
  assert.deepEqual(db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(srcTxn), srcBefore, '原消费交易不得被改写');
  assert.deepEqual(
    db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(refundTxn1),
    refundTxn1Before,
    '已关联退款流水不得被改写',
  );
  // 本模块不新增任何交易：初始 3 笔 + 之后各测试自己种的流水
  assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM transactions`).get() as Json).n, 3);

  // 已结清条目不能再收 1 分钱：409 over_refund + latest
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 1,
    expected_version: 5,
    idempotency_key: 'refund-k4',
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'over_refund');
  assert.equal(r.body.remaining_cents, 0);
  assert.equal(r.body.latest.version, 5);
  assert.equal(r.body.latest.refunds.length, 2);

  // 版本冲突：旧 expected_version 的退款 → 409 version_conflict + latest（当前 v5）
  r = await refund(admin, caseId, {
    item_id: item1.id,
    amount_cents: 1,
    expected_version: 4,
    idempotency_key: 'refund-stale',
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'version_conflict');
  assert.equal(r.body.current_version, 5);
  assert.equal(r.body.latest.version, 5);
  assert.equal(r.body.latest.status, 'partially_settled');
  assert.equal(r.body.latest.refunds.length, 2);

  // PATCH 版本冲突同样 409 + latest
  r = await patchCase(admin, caseId, { expected_version: 4, note: '不应覆盖' });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'version_conflict');
  assert.equal(r.body.latest.version, 5);
  assert.equal(r.body.latest.note, null);
  // 未结清的可退金额也没有被多收
  assert.equal(
    (db.prepare(`SELECT IFNULL(SUM(amount_cents),0) AS s FROM after_sales_refunds WHERE item_id = ?`).get(item1.id) as Json).s,
    10000,
  );

  // 列表过滤：status=partially_settled / resolution=warranty 都能命中本单
  r = await call('GET', '/api/after-sales?status=partially_settled', admin);
  assert.equal(r.status, 200);
  assert.ok(r.body.items.some((c: Json) => c.id === caseId));
  assert.equal(r.body.summary.total >= 1, true);
  r = await call('GET', '/api/after-sales?resolution=warranty', admin);
  assert.equal(r.status, 200);
  assert.ok(r.body.items.some((c: Json) => c.id === caseId));
  r = await call('GET', '/api/after-sales?status=bogus', admin);
  assert.equal(r.status, 400);
});

test('换货不虚构退款：replacement_shipped → replacement_received；不可登记退款，也不允许填可退金额', async () => {
  const srcTxn = seedTxn(admin.id, 199.0, { note: '换货订单' });

  // 换货条目带 refundable_cents → 400，不得创建
  let r = await createCase(admin, {
    source_txn_id: srcTxn,
    items: [{ name: '替换款耳机', paid_cents: 19900, refundable_cents: 100, resolution: 'exchange' }],
  });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'non_return_refundable');
  assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM after_sales_cases WHERE source_txn_id = ?`).get(srcTxn) as Json).n, 0);

  r = await createCase(admin, {
    source_txn_id: srcTxn,
    title: '换货测试',
    items: [{ name: '替换款耳机', paid_cents: 19900, resolution: 'exchange' }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  assert.equal(r.body.items[0].status, 'opened');
  assert.equal(r.body.items[0].refundable_cents, 0);
  assert.equal(r.body.items[0].remaining_cents, 0);
  assert.equal(r.body.totals.refundable_cents, 0);
  assert.equal(r.body.status, 'open');

  r = await event(admin, caseId, {
    item_id: itemId,
    type: 'replacement_shipped',
    expected_version: 1,
    shipment: { carrier: '京东物流', tracking_no: 'JD0000000001' },
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.version, 2);
  assert.equal(r.body.items[0].status, 'replacement_shipped');
  assert.equal(r.body.items[0].settled_at, null);
  assert.deepEqual(r.body.items[0].shipment, { carrier: '京东物流', tracking_no: 'JD0000000001' });
  assert.equal(r.body.refunds.length, 0);

  // 换货 / 资产 / 保修条目都不能登记退款（不产生假回款）
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 100,
    expected_version: 2,
    idempotency_key: 'exchange-no-refund',
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'not_refundable');
  assert.equal(r.body.latest.version, 2);
  assert.equal(r.body.latest.refunds.length, 0);

  // 换货不走退款状态机
  r = await event(admin, caseId, { item_id: itemId, type: 'awaiting_refund', expected_version: 2 });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'invalid_transition');
  assert.equal(r.body.latest.version, 2);

  r = await event(admin, caseId, { item_id: itemId, type: 'replacement_received', expected_version: 2 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.version, 3);
  assert.equal(r.body.items[0].status, 'replacement_received');
  assert.ok(r.body.items[0].settled_at);
  assert.equal(r.body.status, 'settled');
  assert.equal(r.body.refunds.length, 0, '换货全程不得产生任何退款记录');
  assert.deepEqual(
    r.body.events.map((e: Json) => e.type),
    ['case_created', 'item_opened', 'replacement_shipped', 'replacement_received'],
  );

  // 换货已收到后再次尝试退款仍拒绝，且不涨版本
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 1,
    expected_version: 3,
    idempotency_key: 'exchange-no-refund-2',
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'not_refundable');
  assert.equal(r.body.latest.version, 3);
  assert.equal((db.prepare(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`).get(caseId) as Json).n, 0);

  // 全额退款不允许挂到非法状态：awaiting_refund 在不是 return 的条目上被拒
  r = await event(admin, caseId, { item_id: itemId, type: 'settled', expected_version: 3 });
  assert.equal(r.status, 400, '非白名单事件类型应为 400');
});

test('期限只取用户确认值：未知保持 null；显式 PATCH 才更新/清空；条目默认继承本次 case deadline', async () => {
  const today = shanghaiYmd();
  const srcTxn = seedTxn(admin.id, 88.0, { note: '保修卡' });
  let r = await createCase(admin, {
    source_txn_id: srcTxn,
    items: [{ name: '保修卡（期限未知）', resolution: 'warranty' }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  assert.equal(r.body.deadline, null);
  assert.equal(r.body.items[0].deadline, null);
  assert.equal(r.body.items[0].deadline_state, 'unknown');
  assert.equal(r.body.items[0].days_until_deadline, null);
  assert.equal(r.body.items[0].warranty_expiry, null);
  assert.equal(r.body.items[0].warranty_expiry_effective, null);
  assert.equal(r.body.items[0].warranty_remaining_days, null, '保修期限未知时剩余天数应为 null，而不是 0 或编造值');
  assert.equal(r.body.items[0].warranty_active, true);
  assert.equal(r.body.version, 1);

  // 显式把 null 再写一遍：无变化、不涨版本、不产生编造日期
  r = await patchCase(admin, caseId, { expected_version: 1, deadline: null });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.changed, false);
  assert.equal(r.body.version, 1);
  assert.equal(r.body.deadline, null);
  assert.equal(r.body.items[0].deadline, null);
  assert.equal(r.body.events.length, 2);

  // 显式更新条目期限与保修截止日 → 事件可追溯
  const d10 = addDaysYmd(today, 10);
  const w400 = addDaysYmd(today, 400);
  r = await patchCase(admin, caseId, {
    expected_version: 1,
    items: [{ id: itemId, deadline: d10, warranty_expiry: w400 }],
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.changed, true);
  assert.equal(r.body.version, 2);
  assert.equal(r.body.items[0].deadline, d10);
  assert.equal(r.body.items[0].days_until_deadline, 10);
  assert.equal(r.body.items[0].deadline_state, 'upcoming');
  assert.equal(r.body.items[0].warranty_expiry, w400);
  assert.equal(r.body.items[0].warranty_remaining_days, 400);
  assert.deepEqual(
    r.body.events.slice(-2).map((e: Json) => e.type).sort(),
    ['deadline_updated', 'warranty_updated'],
  );
  const deadlineEv = r.body.events.find((e: Json) => e.type === 'deadline_updated');
  assert.equal(deadlineEv.item_id, itemId);
  assert.equal(deadlineEv.meta.from, null);
  assert.equal(deadlineEv.meta.to, d10);

  // 用户显式清空 → 回到 null（未知），不是 0 或旧值
  r = await patchCase(admin, caseId, {
    expected_version: 2,
    items: [{ id: itemId, deadline: null, warranty_expiry: null }],
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.version, 3);
  assert.equal(r.body.items[0].deadline, null);
  assert.equal(r.body.items[0].deadline_state, 'unknown');
  assert.equal(r.body.items[0].warranty_expiry, null);
  assert.equal(r.body.items[0].warranty_remaining_days, null);

  // 非法日期拒绝（不默默改成今天或 null）
  r = await patchCase(admin, caseId, { expected_version: 3, deadline: '2026-02-30' });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'invalid_body');
  assert.equal((await getCase(admin, caseId)).body.version, 3);
  assert.equal((await getCase(admin, caseId)).body.deadline, null);

  // 备注：事件方式，带或不带 item 都可写；空备注 400
  r = await event(admin, caseId, { item_id: itemId, type: 'note', note: '已联系客服，等回电', expected_version: 3 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.version, 4);
  assert.equal(r.body.items[0].note, '已联系客服，等回电');
  assert.equal(r.body.events[r.body.events.length - 1].type, 'note_added');
  assert.equal(r.body.events[r.body.events.length - 1].note, '已联系客服，等回电');

  r = await event(admin, caseId, { type: 'note', note: '整单备注', expected_version: 4 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.version, 5);
  assert.equal(r.body.events[r.body.events.length - 1].note, '整单备注');
  assert.equal(r.body.events[r.body.events.length - 1].item_id, null);

  r = await event(admin, caseId, { type: 'note', note: '   ', expected_version: 5 });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'note_required');

  // 条目默认期限：case deadline 只作为条目未给出 deadline 时的默认值；显式 null 应保持 null
  const d5 = addDaysYmd(today, 5);
  r = await createCase(admin, {
    source_txn_id: srcTxn,
    deadline: d5,
    items: [
      { name: '默认继承期限', resolution: 'warranty' },
      { name: '显式未知期限', resolution: 'warranty', deadline: null },
    ],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.equal(r.body.deadline, d5);
  assert.equal(r.body.items[0].deadline, d5);
  assert.equal(r.body.items[0].days_until_deadline, 5);
  assert.equal(r.body.items[1].deadline, null, '条目显式 null 优先，不应继承 case deadline');
  assert.equal(r.body.items[1].deadline_state, 'unknown');
});

test('权限：仅 owner 可读写；跨成员 403、不能拿他人交易建单；无 Key 401', async () => {
  const adminTxn = seedTxn(admin.id, 66.0, { note: '管理员的订单' });
  let r = await createCase(admin, {
    source_txn_id: adminTxn,
    items: [{ name: '管理员退货', refundable_cents: 6600, resolution: 'return' }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;

  // 成员 B 不能读 / 写
  r = await getCase(bob, caseId);
  assert.equal(r.status, 403, JSON.stringify(r.body));
  assert.equal(r.body.error, 'forbidden');

  r = await patchCase(bob, caseId, { expected_version: 1, note: '越权修改' });
  assert.equal(r.status, 403);
  r = await refund(bob, caseId, {
    item_id: itemId,
    amount_cents: 100,
    expected_version: 1,
    idempotency_key: 'bob-forbidden-refund',
  });
  assert.equal(r.status, 403);
  r = await event(bob, caseId, { item_id: itemId, type: 'return_shipped', expected_version: 1 });
  assert.equal(r.status, 403);
  r = await linkAsset(bob, caseId, { item_id: itemId, asset_id: 'whatever', expected_version: 1 });
  assert.equal(r.status, 403);

  // 列表只返回本人：B 的列表里没有 A 的单
  r = await call('GET', '/api/after-sales', bob);
  assert.equal(r.status, 200);
  assert.ok(!r.body.items.some((c: Json) => c.id === caseId), 'B 的列表不应出现 A 的售后单');
  assert.equal(r.body.summary.total, 0);

  // B 不能拿 A 的交易建单（404 不泄露存在性），也不能无来源建单
  r = await createCase(bob, { source_txn_id: adminTxn, items: [{ name: '偷来的退货', refundable_cents: 100, resolution: 'return' }] });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'source_transaction_not_found');
  r = await createCase(bob, { items: [{ name: '无来源', refundable_cents: 100, resolution: 'return' }] });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'source_required');

  // B 用退款流水关联他人售后单也被拒
  const bobTxn = seedTxn(bob.id, 66.0, { note: 'B 的订单' });
  r = await createCase(bob, { source_txn_id: bobTxn, items: [{ name: 'B 的退货', refundable_cents: 6600, resolution: 'return' }] });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const bobCaseId: string = r.body.id;
  r = await getCase(admin, bobCaseId);
  assert.equal(r.status, 403, '管理员也不能读成员的私账售后单（非共享）');

  // 无 Key / 无效 Key 401
  r = await getCase(null, caseId);
  assert.equal(r.status, 401, JSON.stringify(r.body));
  r = await call('GET', '/api/after-sales', { id: 'x', name: 'x', role: 'member', key: 'invalid-key' });
  assert.equal(r.status, 401);

  // A 的单在越权尝试后原样未动
  r = await getCase(admin, caseId);
  assert.equal(r.status, 200);
  assert.equal(r.body.version, 1);
  assert.equal(r.body.note, null);
  assert.equal(r.body.refunds.length, 0);
  assert.equal(r.body.items[0].status, 'opened');
});

test('提醒候选与资产关联：临期/超期期限和等待退款可去重；资产保修期可用于剩余天数', async () => {
  const today = shanghaiYmd();
  const d2 = addDaysYmd(today, 2);
  const d100 = addDaysYmd(today, 100);
  const srcTxn = seedTxn(admin.id, 500.0, { note: '提醒测试订单' });

  let r = await createCase(admin, {
    source_txn_id: srcTxn,
    title: '提醒测试',
    items: [
      { name: '提醒退货件', refundable_cents: 5000, resolution: 'return', deadline: d2 },
      { name: '提醒保修件', resolution: 'warranty' },
    ],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const item1: string = r.body.items[0].id;
  const item2: string = r.body.items[1].id;

  // 还在 opened：有临期期限提醒，但还没有等待退款提醒
  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=7`, admin);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.items.some((c: Json) => c.kind === 'deadline' && c.item_id === item1 && c.key === `after-sales:deadline:${item1}:${d2}`));
  assert.ok(!r.body.items.some((c: Json) => c.kind === 'waiting_refund' && c.item_id === item1));
  // 保修件期限未知：不产生 deadline 候选
  assert.ok(!r.body.items.some((c: Json) => c.item_id === item2 && c.kind === 'deadline'));

  // 进入等待退款
  r = await event(admin, caseId, { item_id: item1, type: 'return_shipped', expected_version: 1 });
  assert.equal(r.status, 200);
  r = await event(admin, caseId, { item_id: item1, type: 'awaiting_refund', expected_version: 2 });
  assert.equal(r.status, 200);
  const v3 = r.body.version;
  assert.equal(v3, 3);

  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=7`, admin);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const waiting = r.body.items.find((c: Json) => c.kind === 'waiting_refund' && c.item_id === item1);
  assert.ok(waiting, 'awaiting_refund 应产生等待退款候选');
  assert.equal(waiting.priority, 'waiting_refund');
  assert.equal(waiting.remaining_cents, 5000);
  assert.equal(waiting.case_id, caseId);
  assert.equal(waiting.key, `after-sales:refund:${item1}:awaiting_refund:5000`);
  assert.ok(waiting.message.includes('50.00'));
  const deadlineCand = r.body.items.find((c: Json) => c.kind === 'deadline' && c.item_id === item1);
  assert.ok(deadlineCand);
  assert.equal(deadlineCand.days_until, 2);
  assert.equal(deadlineCand.priority, 'upcoming');

  // 去重 helper：同 key 只保留一个
  const doubled = [...r.body.items, ...r.body.items];
  const unique = dedupeAfterSalesReminders(doubled);
  assert.equal(unique.length, r.body.items.length);
  assert.equal(new Set(unique.map((c: Json) => c.key)).size, unique.length);

  // within_days=0 只保留今天/超期，临期 2 天的 deadline 候选被过滤，但等待退款仍在
  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=0`, admin);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(!r.body.items.some((c: Json) => c.kind === 'deadline' && c.item_id === item1));
  assert.ok(r.body.items.some((c: Json) => c.kind === 'waiting_refund' && c.item_id === item1));

  // 部分到账 2000 → 等待退款候选剩余变为 3000，key 随剩余额变化（新一轮可提醒）
  r = await refund(admin, caseId, {
    item_id: item1,
    amount_cents: 2000,
    expected_version: v3,
    idempotency_key: 'reminder-k1',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const v4 = r.body.version;
  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=7`, admin);
  assert.ok(!r.body.items.some((c: Json) => c.key === `after-sales:refund:${item1}:awaiting_refund:5000`), '旧剩余额候选不应再出现');
  const waiting2 = r.body.items.find((c: Json) => c.kind === 'waiting_refund' && c.item_id === item1);
  assert.ok(waiting2);
  assert.equal(waiting2.remaining_cents, 3000);
  assert.equal(waiting2.key, `after-sales:refund:${item1}:partially_refunded:3000`);

  // 超期期限提醒排在最前（新造一单昨天到期的退货）
  const overdueSrc = seedTxn(admin.id, 30.0, { note: '超期订单' });
  r = await createCase(admin, {
    source_txn_id: overdueSrc,
    items: [{ name: '超期退货件', refundable_cents: 3000, resolution: 'return', deadline: addDaysYmd(today, -1) }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const overdueItem: string = r.body.items[0].id;
  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=7`, admin);
  assert.equal(r.status, 200);
  assert.equal(r.body.items[0].priority, 'overdue', '超期应优先于等待退款和临期');
  assert.equal(r.body.items[0].item_id, overdueItem);
  assert.equal(r.body.items[0].days_until, -1);
  assert.equal(r.body.items[0].key, `after-sales:deadline:${overdueItem}:${addDaysYmd(today, -1)}`);

  // 非法 today 查询 → 400
  r = await call('GET', `/api/after-sales/reminders?today=2026-02-30`, admin);
  assert.equal(r.status, 400);

  // ---- 资产关联：可选关联 assets / asset_documents，保修剩余天数回落资产保修期 ----
  const assetId = 'as-asset-1';
  seedAsset(assetId, '提醒测试保修资产', d100);
  r = await linkAsset(admin, caseId, {
    item_id: item2,
    asset_id: assetId,
    expected_version: v4,
    note: '关联保修资产',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.changed, true);
  const v5 = r.body.version;
  assert.equal(v5, v4 + 1);
  let item2View = itemOf(r.body, item2);
  assert.equal(item2View.asset_id, assetId);
  assert.equal(item2View.warranty_expiry, null, '条目自身未填保修期仍保持 null，不把资产日期写回改写原值');
  assert.equal(item2View.warranty_expiry_effective, d100);
  assert.equal(item2View.warranty_remaining_days, 100);
  assert.equal(item2View.warranty_active, true);
  const assetEv = r.body.events[r.body.events.length - 1];
  assert.equal(assetEv.type, 'asset_linked');
  assert.equal(assetEv.meta.asset_id, assetId);
  assert.equal(assetEv.meta.previous_asset_id, null);

  // 重复关联同一资产为幂等 no-op：不涨版本、不重复事件
  r = await linkAsset(admin, caseId, { item_id: item2, asset_id: assetId, expected_version: v5 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.changed, false);
  assert.equal(r.body.version, v5);
  assert.equal(r.body.events.filter((e: Json) => e.type === 'asset_linked').length, 1);

  // 关联资产文档（self 文档仅本人可关联；管理员本人可关联）
  const docId = 'as-asset-doc-1';
  seedAssetDoc(docId, assetId, admin.id, 'self');
  r = await linkAsset(admin, caseId, {
    item_id: item2,
    asset_id: assetId,
    asset_document_id: docId,
    expected_version: v5,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.changed, true);
  const v6 = r.body.version;
  item2View = itemOf(r.body, item2);
  assert.equal(item2View.asset_document_id, docId);
  assert.equal(r.body.events[r.body.events.length - 1].meta.asset_document_id, docId);

  // 不存在的资产 → 404 asset_not_found，版本不动
  r = await linkAsset(admin, caseId, { item_id: item2, asset_id: 'no-such-asset', expected_version: v6 });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'asset_not_found');
  assert.equal((await getCase(admin, caseId)).body.version, v6);

  // 他人的 self 资产文档不可见 → 404，版本不动
  const bobAsset = 'as-asset-bob';
  seedAsset(bobAsset, 'B 的资产', d100);
  const bobDoc = 'as-asset-doc-bob';
  seedAssetDoc(bobDoc, bobAsset, bob.id, 'self');
  r = await linkAsset(admin, caseId, {
    item_id: item2,
    asset_id: bobAsset,
    asset_document_id: bobDoc,
    expected_version: v6,
  });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'asset_document_not_found');
  assert.equal((await getCase(admin, caseId)).body.version, v6);

  // 日期非法/缺版本等入参错误不会写库
  r = await linkAsset(admin, caseId, { item_id: item2, asset_id: assetId, expected_version: 'x' });
  assert.equal(r.status, 400);
  assert.equal((await getCase(admin, caseId)).body.version, v6);

  // 全部完成的退货条目不再出现在提醒里；换货/资产/保修不产生等待退款候选
  const doneSrc = seedTxn(admin.id, 12.0, { note: '结清提醒订单' });
  r = await createCase(admin, {
    source_txn_id: doneSrc,
    items: [{ name: '已结清退货件', refundable_cents: 1200, resolution: 'return', deadline: d2 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const doneCaseId: string = r.body.id;
  const doneItem: string = r.body.items[0].id;
  r = await refund(admin, doneCaseId, {
    item_id: doneItem,
    amount_cents: 1200,
    expected_version: 1,
    idempotency_key: 'reminder-done-k1',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.items[0].status, 'settled');
  r = await call('GET', `/api/after-sales/reminders?today=${today}&within_days=30`, admin);
  assert.equal(r.status, 200);
  assert.ok(!r.body.items.some((c: Json) => c.item_id === doneItem), '已结清条目不应再产生提醒');
  assert.ok(!r.body.items.some((c: Json) => c.item_id === item2), '保修件本身不产生等待退款/未知期限提醒');
});

test('从收入交易建单（最小请求体）：income 流水可作来源，并可作为实际退款到账的 txn_id 关联；同一退款流水不得重复关联', async () => {
  // 一笔已入账的退款收入流水（type=income, kind=refund）：发起售后时只有它可用
  const incomeTxn = seedTxn(admin.id, 45.0, { type: 'income', kind: 'refund', note: '已到账的退款' });
  const before = db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(incomeTxn);

  // 最小请求体：source_txn_id + items[].name/resolution/refundable_cents（退货必填可退金额）
  let r = await createCase(admin, {
    source_txn_id: incomeTxn,
    items: [{ name: '退款到账条目', resolution: 'return', refundable_cents: 4500 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  assert.equal(r.body.source_txn_id, incomeTxn);
  assert.equal(r.body.title, '已到账的退款', '未传 title 时回落到来源流水备注');
  assert.equal(r.body.items[0].deadline, null, '未传 deadline 时应为 null，不按收入日期编造');
  assert.equal(r.body.links.length, 1);
  assert.equal(r.body.links[0].relation_type, 'source');
  assert.equal(r.body.links[0].txn_id, incomeTxn);
  assert.equal(r.body.links[0].amount_cents, 4500);
  assert.equal(r.body.version, 1);

  // 同一笔 income 流水作为真实到账凭据登记（txn_id）：不新增、不改写 transactions，只加 refund 关系
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 4500,
    expected_version: 1,
    idempotency_key: 'income-src-k1',
    txn_id: incomeTxn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.items[0].status, 'settled');
  assert.equal(r.body.status, 'settled');
  assert.equal(r.body.refunds.length, 1);
  assert.equal(r.body.refunds[0].txn_id, incomeTxn);
  assert.equal(r.body.refunds[0].amount_cents, 4500);
  const refundLinks = r.body.links.filter((l: Json) => l.relation_type === 'refund');
  assert.equal(refundLinks.length, 1);
  assert.equal(refundLinks[0].txn_id, incomeTxn);
  assert.equal(refundLinks[0].refund_id, r.body.refunds[0].id);
  assert.equal(r.body.links.length, 2, '同一收入流水可同时是 source 与 refund 关系，各一条链接');
  assert.deepEqual(
    db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(incomeTxn),
    before,
    'income 流水不得被改写或删除',
  );

  // 另一张退货单不能重复把同一退款流水记作到账 → 409 refund_transaction_already_linked + latest
  const src2 = seedTxn(admin.id, 45.0);
  r = await createCase(admin, {
    source_txn_id: src2,
    items: [{ name: '重复关联测试', resolution: 'return', refundable_cents: 4500 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId2: string = r.body.id;
  r = await refund(admin, caseId2, {
    item_id: r.body.items[0].id,
    amount_cents: 4500,
    expected_version: 1,
    idempotency_key: 'income-src-k2',
    txn_id: incomeTxn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'refund_transaction_already_linked');
  assert.equal(r.body.linked_case_id, caseId);
  assert.equal(r.body.latest.version, 1);
  assert.equal(r.body.latest.refunds.length, 0);
  assert.equal(r.body.latest.items[0].status, 'opened');

  // 非退款收入流水不能作为退款到账凭据 → 400 refund_transaction_invalid
  const salaryTxn = seedTxn(admin.id, 5000.0, { type: 'income', kind: 'payment', note: '工资' });
  r = await refund(admin, caseId2, {
    item_id: r.body.latest.items[0].id,
    amount_cents: 100,
    expected_version: 1,
    idempotency_key: 'income-src-k3',
    txn_id: salaryTxn,
  });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'refund_transaction_invalid');
  assert.equal((await getCase(admin, caseId2)).body.version, 1);

  // 非退货类最小请求体：只需 name + resolution（不得填 refundable_cents）
  r = await createCase(admin, {
    source_txn_id: salaryTxn,
    items: [{ name: '工资购入物品（保修）', resolution: 'warranty' }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.equal(r.body.items[0].refundable_cents, 0);
  assert.equal(r.body.items[0].status, 'warranty_active');
  assert.equal(r.body.items[0].warranty_expiry, null);
  assert.equal(r.body.items[0].warranty_remaining_days, null);
});
