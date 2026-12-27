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

/* ========================================================================== */
/* P1 F1「改一处先看影响」：确认寄回前的影响清单 / 调整库存 / 重新待购 / 更正        */
/* ========================================================================== */

let impactSeq = 0;

function receiptItem(name: string, qty: string, extra: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    name,
    qty,
    unit: null,
    unit_price: null,
    line_total: null,
    is_food: true,
    est_shelf_days: 3,
    selected: true,
    save_pantry: true,
    record_price: false,
    price_note: null,
    discount_allocated: false,
    category: null,
    ...extra,
  };
}

function seedReceiptCommit(ownerId: string, receiptId: string, items: Array<Record<string, unknown>>): void {
  const ts = nowIso();
  const payload = {
    receipt_id: receiptId,
    merchant: '测试超市',
    occurred_at: ts,
    occurred_date_bj: shanghaiYmd(),
    subtotal: 100,
    discount: 0,
    paid_amount: 100,
    matched_payment_event_id: null,
    matched_shopping_ids: [],
    receipt_url: null,
    note: null,
    category: null,
    steps: ['transaction', 'shopping', 'pantry', 'prices'],
    items,
  };
  db.prepare(
    `INSERT INTO receipt_commits (receipt_id, owner_id, payload_json, payload_hash, result_json, created_at, updated_at) VALUES (?, ?, ?, 'h', ?, ?, ?)`,
  ).run(receiptId, ownerId, JSON.stringify(payload), JSON.stringify({ ok: true, steps: {} }), ts, ts);
}

function seedPantryRow(ownerId: string, row: { id: string; name: string; qty: string; note: string }): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO pantry_items (id, owner_id, name, qty, note, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
  ).run(row.id, ownerId, row.name, row.qty, row.note, ts, ts);
}

function seedShoppingRow(row: {
  id: string;
  ownerId: string;
  title: string;
  qty: string | null;
  claimedBy?: string | null;
  addedBy?: string | null;
}): void {
  const ts = nowIso();
  db.prepare(
    `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, claimed_by, is_done, from_pantry, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, ?)`,
  ).run(row.id, row.ownerId, row.title, row.qty, row.addedBy ?? '测试管理员', row.claimedBy ?? null, ts, ts);
}

function pantryOf(id: string): any {
  return db.prepare(`SELECT * FROM pantry_items WHERE id = ?`).get(id);
}

function shoppingOf(id: string): any {
  return db.prepare(`SELECT * FROM shopping_items WHERE id = ?`).get(id);
}

function countOf(sql: string, ...args: unknown[]): number {
  return (db.prepare(sql).get(...args) as { n: number }).n;
}

/** 售后测试共用一个数据库：清掉前一个 F1 用例留下的同名待购条目，避免互相干扰。 */
function clearImpactShopping(): void {
  db.prepare(`DELETE FROM shopping_items WHERE title IN ('鲜牛奶', '酸奶', '整单鲜牛奶')`).run();
}

const impactGet = (who: Member | null, caseId: string, itemId: string, mode?: string) =>
  call(
    'GET',
    `/api/after-sales/${caseId}/impact?item_id=${encodeURIComponent(itemId)}${mode ? `&mode=${mode}` : ''}`,
    who,
  );

const impactPost = (who: Member | null, caseId: string, payload: Record<string, unknown>) =>
  call('POST', `/api/after-sales/${caseId}/impact`, who, payload);

async function newImpactCase(who: Member, receiptId: string, items: Array<Record<string, unknown>>) {
  const r = await createCase(who, { receipt_id: receiptId, title: 'F1 影响清单', items });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  return { caseId: r.body.id as string, view: r.body, ids: (r.body.items as any[]).map((i) => i.id as string) };
}

test('F1 影响清单只读且三栏齐全、两个选项默认不勾选；只确认寄回时只写寄回回执，库存/清单/退款/账本都不动', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  const rid = `rcpt-f1-a-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' })]);
  const pantryId = `pan-f1-a-${n}`;
  seedPantryRow(admin.id, { id: pantryId, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  const { caseId, view, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 2, paid_cents: 2000, refundable_cents: 2000, resolution: 'return' },
    { name: '洗洁精', quantity: 1, paid_cents: 1500, refundable_cents: 1500, resolution: 'return' },
  ]);
  const milkId = ids[0]!;
  const soapId = ids[1]!;
  const pantryBefore = pantryOf(pantryId);
  const txnCount = countOf(`SELECT COUNT(*) AS n FROM transactions`);
  const eventsBase = countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId);

  const r = await impactGet(admin, caseId, milkId);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const pv = r.body;
  assert.equal(pv.phase, 'confirm');
  assert.equal(pv.mode, 'return');
  assert.equal(pv.item_id, milkId);
  assert.equal(pv.item_status, 'opened');
  assert.equal(pv.case_version, view.version);
  // 三栏：本次将改 / 保留不动 / 需核对
  assert.ok(pv.sections.will_change.some((x: any) => x.key === 'return_shipped' && /待处理 → 已寄回/.test(x.detail)));
  assert.ok(pv.sections.keep.some((x: any) => x.key === 'refund'));
  assert.ok(pv.sections.keep.some((x: any) => x.key === 'other_items'));
  assert.ok(pv.sections.keep.some((x: any) => x.key === 'claims'));
  assert.deepEqual(pv.sections.manual_check, []);
  // 两个选项：默认都不勾选
  const adjust = pv.options.find((o: any) => o.key === 'adjust_inventory');
  const readd = pv.options.find((o: any) => o.key === 'readd_shopping');
  assert.ok(adjust && readd);
  assert.equal(adjust.default_checked, false);
  assert.equal(readd.default_checked, false);
  assert.equal(adjust.available, true);
  assert.equal(readd.available, true);
  assert.equal(adjust.snapshot.id, pantryId);
  assert.equal(adjust.snapshot.qty_text, '3');
  assert.match(adjust.effect.detail, /3 → 1/);
  assert.match(readd.effect.detail, /在共享待购清单新增「鲜牛奶」2瓶/);
  assert.equal(readd.snapshot, null);
  // 预览零写入
  assert.deepEqual(pantryOf(pantryId), pantryBefore);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId), eventsBase);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '鲜牛奶' AND deleted_at IS NULL`), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM transactions`), txnCount);

  // 两个选项都不勾：只确认寄回
  const key = `f1-a-${n}`;
  const done = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: milkId,
    expected_version: pv.case_version,
    idempotency_key: key,
  });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  assert.equal(done.body.version, pv.case_version + 1);
  assert.equal(itemOf(done.body, milkId).status, 'return_shipped');
  assert.equal(itemOf(done.body, soapId).status, 'opened');
  assert.equal(done.body.results.length, 1);
  assert.equal(done.body.results[0].action, 'return_shipped');
  assert.equal(done.body.results[0].status, 'ok');
  assert.ok(done.body.results[0].receipt_id);
  assert.equal(done.body.impact_receipts.length, 1);
  assert.equal(done.body.impact_receipts[0].action, 'return_shipped');
  assert.deepEqual(done.body.impact_receipts[0].result.options, []);
  assert.equal(done.body.refunds.length, 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM transactions`), txnCount);
  assert.deepEqual(pantryOf(pantryId), pantryBefore);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '鲜牛奶' AND deleted_at IS NULL`), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, caseId), 1);

  // 同键重放：不重复写事件、不重复递增版本、不重复记回执
  const replay = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: milkId,
    expected_version: pv.case_version,
    idempotency_key: key,
  });
  assert.equal(replay.status, 200, JSON.stringify(replay.body));
  assert.equal(replay.body.idempotent, true);
  assert.equal(replay.body.version, done.body.version);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 1);

  // 已寄回且当时没勾任何选项：影响清单提示没有待重试项
  const after = await impactGet(admin, caseId, milkId);
  assert.equal(after.status, 200, JSON.stringify(after.body));
  assert.equal(after.body.phase, 'retry');
  assert.deepEqual(after.body.options, []);
  assert.match(after.body.message, /没有需要重试/);

  // 另一台设备带着旧版本再次「确认寄回」：先被版本检查拦下，并拿到最新状态
  const stale = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: milkId,
    expected_version: pv.case_version,
    idempotency_key: `${key}-other-device`,
    options: { adjust_inventory: true },
    expected: { inventory: adjust.snapshot },
  });
  assert.equal(stale.status, 409, JSON.stringify(stale.body));
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.current_version, done.body.version);
  assert.equal(itemOf(stale.body.latest, milkId).status, 'return_shipped');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, caseId), 1);
  assert.deepEqual(pantryOf(pantryId), pantryBefore);
});

test('F1 寄回成功但库存冲突：寄回回执保留，只重试库存与待购；不重复寄回、不产生退款、不改账本', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  const rid = `rcpt-f1-b-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' })]);
  const pantryId = `pan-f1-b-${n}`;
  seedPantryRow(admin.id, { id: pantryId, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  const { caseId, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 2, paid_cents: 2000, refundable_cents: 2000, resolution: 'return' },
  ]);
  const itemId = ids[0]!;
  const pv = (await impactGet(admin, caseId, itemId)).body;
  const adjust = pv.options.find((o: any) => o.key === 'adjust_inventory');
  const readd = pv.options.find((o: any) => o.key === 'readd_shopping');

  // 模拟家人同时改了库存行（数量没变但版本时间变了）：预览快照失配
  db.prepare(`UPDATE pantry_items SET updated_at = ? WHERE id = ?`).run('2099-01-01T00:00:00.000Z', pantryId);
  const key = `f1-b-${n}`;
  const payload = {
    mode: 'return',
    item_id: itemId,
    expected_version: pv.case_version,
    idempotency_key: key,
    options: { adjust_inventory: true, readd_shopping: true },
    expected: { inventory: adjust.snapshot, shopping: readd.snapshot },
  };
  const first = await impactPost(admin, caseId, payload);
  assert.equal(first.status, 409, JSON.stringify(first.body));
  assert.equal(first.body.error, 'inventory_conflict');
  // 寄回已经成功落库并且是独立回执；库存与待购都还没动
  assert.equal(itemOf(first.body.latest, itemId).status, 'return_shipped');
  assert.equal(first.body.latest.version, pv.case_version + 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 1);
  assert.equal(pantryOf(pantryId).qty, '3');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '鲜牛奶'`), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  assert.equal(first.body.preview.phase, 'retry');
  assert.match(first.body.preview.message, /只需重新确认未完成的库存处理/);
  const retryAdjust = first.body.preview.options.find((o: any) => o.key === 'adjust_inventory');
  const retryReadd = first.body.preview.options.find((o: any) => o.key === 'readd_shopping');
  assert.ok(retryAdjust && retryReadd);
  assert.equal(retryAdjust.available, true);
  assert.equal(retryAdjust.snapshot.updated_at, '2099-01-01T00:00:00.000Z');
  assert.equal(retryReadd.available, true);
  assert.equal(first.body.results.find((x: any) => x.action === 'return_shipped').status, 'ok');
  const conflictRow = first.body.results.find((x: any) => x.action === 'adjust_inventory');
  assert.equal(conflictRow.status, 'conflict');
  assert.equal(conflictRow.receipt_id, null);

  // 同键重试（带最新版本与最新快照）：只补库存与待购，不再走寄回
  const retryPayload = {
    ...payload,
    expected_version: first.body.latest.version,
    expected: { inventory: retryAdjust.snapshot, shopping: retryReadd.snapshot },
  };
  const retry = await impactPost(admin, caseId, retryPayload);
  assert.equal(retry.status, 200, JSON.stringify(retry.body));
  assert.equal(pantryOf(pantryId).qty, '1');
  const shops = db
    .prepare(`SELECT * FROM shopping_items WHERE title = '鲜牛奶' AND deleted_at IS NULL`)
    .all() as any[];
  assert.equal(shops.length, 1);
  assert.equal(shops[0].qty, '2瓶');
  assert.equal(shops[0].owner_id, admin.id);
  assert.equal(shops[0].claimed_by, null);
  assert.equal(shops[0].is_done, 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 3);
  assert.deepEqual(
    retry.body.impact_receipts.map((x: any) => x.action).sort(),
    ['adjust_inventory', 'readd_shopping', 'return_shipped'],
  );
  assert.equal(retry.body.version, first.body.latest.version, '选项不改售后单版本');
  assert.equal(retry.body.refunds.length, 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  const adjustReceipt = retry.body.impact_receipts.find((x: any) => x.action === 'adjust_inventory');
  assert.equal(adjustReceipt.result.delta, -2);
  assert.equal(adjustReceipt.result.after_text, '1');

  // 同键同载荷再次重放：完全幂等，不再扣第二次
  const replay = await impactPost(admin, caseId, retryPayload);
  assert.equal(replay.status, 200, JSON.stringify(replay.body));
  assert.equal(replay.body.idempotent, true);
  assert.equal(pantryOf(pantryId).qty, '1');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '鲜牛奶' AND deleted_at IS NULL`), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 3);

  // 同键但改了选择 → 409 idempotency_conflict，零写入
  const tampered = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: retry.body.version,
    idempotency_key: key,
    options: { adjust_inventory: true },
    expected: { inventory: retryAdjust.snapshot },
  });
  assert.equal(tampered.status, 409, JSON.stringify(tampered.body));
  assert.equal(tampered.body.error, 'idempotency_conflict');
  assert.equal(pantryOf(pantryId).qty, '1');
  assert.equal(shoppingOf(shops[0].id).qty, '2瓶');
});

test('F1 重新待购：清单已有同规格只补差额并保留家人认领；数量已够只记 skipped 回执、清单零改动', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  const rid = `rcpt-f1-c-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' }), receiptItem('酸奶', '2', { unit: '盒' })]);
  const pantryMilk = `pan-f1-c-m-${n}`;
  const pantryYogurt = `pan-f1-c-y-${n}`;
  seedPantryRow(admin.id, { id: pantryMilk, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  seedPantryRow(admin.id, { id: pantryYogurt, name: '酸奶', qty: '2', note: `小票:${rid}` });
  const shopMilk = `shop-f1-c-m-${n}`;
  const shopYogurt = `shop-f1-c-y-${n}`;
  seedShoppingRow({ id: shopMilk, ownerId: bob.id, title: '鲜牛奶', qty: '1瓶', claimedBy: bob.id, addedBy: bob.name });
  seedShoppingRow({ id: shopYogurt, ownerId: bob.id, title: '酸奶', qty: '5盒', claimedBy: admin.id, addedBy: bob.name });
  const { caseId, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 2, paid_cents: 2000, resolution: 'return', refundable_cents: 2000 },
    { name: '酸奶', quantity: 2, paid_cents: 1000, resolution: 'return', refundable_cents: 1000 },
  ]);
  const milkId = ids[0]!;
  const yogurtId = ids[1]!;

  // —— 已有同规格：只补差额，并提示认领人
  const pvMilk = (await impactGet(admin, caseId, milkId)).body;
  const readdMilk = pvMilk.options.find((o: any) => o.key === 'readd_shopping');
  assert.equal(readdMilk.available, true);
  assert.equal(readdMilk.default_checked, false);
  assert.equal(readdMilk.snapshot.id, shopMilk);
  assert.equal(readdMilk.snapshot.qty_text, '1瓶');
  assert.equal(readdMilk.snapshot.claimed_by, bob.id);
  assert.match(readdMilk.effect.detail, new RegExp(`${bob.name} 已认领`));
  assert.match(readdMilk.effect.detail, /本次只补差额 1瓶：1瓶 → 2瓶/);

  const r1 = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: milkId,
    expected_version: pvMilk.case_version,
    idempotency_key: `f1-c-m-${n}`,
    options: { readd_shopping: true },
    expected: { shopping: readdMilk.snapshot },
  });
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(pantryOf(pantryMilk).qty, '3', '未勾选调整库存时库存不动');
  assert.equal(pantryOf(pantryYogurt).qty, '2');
  const shopAfter = shoppingOf(shopMilk);
  assert.equal(shopAfter.qty, '2瓶');
  assert.equal(shopAfter.claimed_by, bob.id, '家人认领不得被覆盖');
  assert.equal(shopAfter.owner_id, bob.id, '条目的成员归属不变');
  assert.equal(shopAfter.title, '鲜牛奶');
  assert.equal(shopAfter.is_done, 0);
  assert.equal(shopAfter.deleted_at, null);
  const readdReceipt = r1.body.impact_receipts.find((x: any) => x.action === 'readd_shopping' && x.item_id === milkId);
  assert.equal(readdReceipt.status, 'ok');
  assert.equal(readdReceipt.result.mode, 'increment');
  assert.equal(readdReceipt.result.delta, 1);
  assert.equal(readdReceipt.result.after_text, '2瓶');
  assert.equal(readdReceipt.result.before_text, '1瓶');

  // —— 数量已够：可勾选，但只记「无需处理」回执，清单一字不改
  const pvYogurt = (await impactGet(admin, caseId, yogurtId)).body;
  const readdYogurt = pvYogurt.options.find((o: any) => o.key === 'readd_shopping');
  assert.equal(readdYogurt.available, true);
  assert.equal(readdYogurt.snapshot.id, shopYogurt);
  assert.equal(readdYogurt.snapshot.claimed_by, admin.id);
  assert.match(readdYogurt.effect.detail, /数量已够，不新增也不改动/);
  const yogurtBefore = shoppingOf(shopYogurt);
  const r2 = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: yogurtId,
    expected_version: pvYogurt.case_version,
    idempotency_key: `f1-c-y-${n}`,
    options: { readd_shopping: true },
    expected: { shopping: readdYogurt.snapshot },
  });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(itemOf(r2.body, yogurtId).status, 'return_shipped');
  assert.deepEqual(shoppingOf(shopYogurt), yogurtBefore);
  assert.equal(pantryOf(pantryYogurt).qty, '2', '未勾选调整库存时库存不动');
  const skipped = r2.body.impact_receipts.find((x: any) => x.action === 'readd_shopping' && x.item_id === yogurtId);
  assert.equal(skipped.status, 'skipped');
  assert.equal(skipped.result.mode, 'enough');
  assert.equal(skipped.result.delta, 0);
  // 没有写入过清单 → 没有可更正的项目
  const c = await impactGet(admin, caseId, yogurtId, 'correct');
  assert.equal(c.status, 409, JSON.stringify(c.body));
  assert.equal(c.body.error, 'nothing_to_correct');
});

test('F1 手工核对：整单来源、按重量/容量、同名多行、入库后已消耗、通用商品名、未入库都不可勾选并列入需核对', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  // 1) 整单来源（只有交易流水，没有来源小票）
  const txn = seedTxn(admin.id, 66.6, { note: 'F1 整单' });
  let r = await createCase(admin, {
    source_txn_id: txn,
    items: [{ name: '整单鲜牛奶', quantity: 2, resolution: 'return', paid_cents: 3000, refundable_cents: 3000 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const wholeCaseId = r.body.id as string;
  const wholeItemId = r.body.items[0].id as string;
  let pv = (await impactGet(admin, wholeCaseId, wholeItemId)).body;
  assert.equal(pv.options.length, 2);
  for (const opt of pv.options) {
    assert.equal(opt.available, false);
    assert.equal(opt.default_checked, false);
    assert.equal(opt.snapshot, null);
    assert.equal(opt.effect, null);
    assert.match(opt.reason, /整单来源/);
  }
  assert.deepEqual(pv.sections.manual_check.map((x: any) => x.key).sort(), ['adjust_inventory', 'readd_shopping']);
  assert.deepEqual(pv.sections.will_change.map((x: any) => x.key), ['return_shipped']);
  // 硬勾不可用项：寄回先成功并留回执，库存项 409 要求手工核对（不写库存/清单）
  r = await impactPost(admin, wholeCaseId, {
    mode: 'return',
    item_id: wholeItemId,
    expected_version: pv.case_version,
    idempotency_key: `f1-d1-${n}`,
    options: { adjust_inventory: true },
    expected: { inventory: null },
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'inventory_needs_check');
  assert.equal(itemOf(r.body.latest, wholeItemId).status, 'return_shipped');
  assert.equal(r.body.preview.phase, 'retry');
  assert.deepEqual(r.body.preview.options.map((o: any) => o.key), ['adjust_inventory']);
  assert.equal(r.body.preview.options[0].available, false);
  assert.equal(r.body.preview.options[0].default_checked, false);
  assert.equal(r.body.results.find((x: any) => x.action === 'return_shipped').status, 'ok');
  assert.equal(r.body.results.find((x: any) => x.action === 'adjust_inventory').status, 'conflict');
  assert.equal(r.body.results.find((x: any) => x.action === 'adjust_inventory').receipt_id, null);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ? AND type = 'return_shipped'`, wholeCaseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, wholeCaseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '整单鲜牛奶'`), 0);

  // 2) 按重量计：无法按件扣减
  const ridWeight = `rcpt-f1-d-weight-${n}`;
  seedReceiptCommit(admin.id, ridWeight, [receiptItem('苹果', '500g')]);
  r = await createCase(admin, {
    receipt_id: ridWeight,
    items: [{ name: '苹果', quantity: 1, resolution: 'return', paid_cents: 800, refundable_cents: 800 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  pv = (await impactGet(admin, r.body.id, r.body.items[0].id)).body;
  for (const opt of pv.options) {
    assert.equal(opt.available, false);
    assert.match(opt.reason, /按重量\/容量计（g）/);
  }
  assert.equal(pv.sections.manual_check.length, 2);

  // 3) 来源小票里同名多行：规格不明
  const ridMulti = `rcpt-f1-d-multi-${n}`;
  seedReceiptCommit(admin.id, ridMulti, [receiptItem('酸奶', '2', { unit: '盒' }), receiptItem('酸奶', '4', { unit: '盒' })]);
  r = await createCase(admin, {
    receipt_id: ridMulti,
    items: [{ name: '酸奶', quantity: 1, resolution: 'return', paid_cents: 600, refundable_cents: 600 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  pv = (await impactGet(admin, r.body.id, r.body.items[0].id)).body;
  for (const opt of pv.options) {
    assert.equal(opt.available, false);
    assert.match(opt.reason, /多个同名商品行/);
  }
  assert.equal(pv.sections.manual_check.length, 2);

  // 4) 入库后已消耗/调整：只提示手工核对，不按现在的数量硬扣
  const ridEgg = `rcpt-f1-d-egg-${n}`;
  seedReceiptCommit(admin.id, ridEgg, [receiptItem('鸡蛋', '10', { unit: '个' })]);
  const eggPantry = `pan-f1-d-egg-${n}`;
  seedPantryRow(admin.id, { id: eggPantry, name: '鸡蛋', qty: '6', note: `小票:${ridEgg}` });
  r = await createCase(admin, {
    receipt_id: ridEgg,
    items: [{ name: '鸡蛋', quantity: 4, resolution: 'return', paid_cents: 1200, refundable_cents: 1200 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  pv = (await impactGet(admin, r.body.id, r.body.items[0].id)).body;
  const eggAdjust = pv.options.find((o: any) => o.key === 'adjust_inventory');
  assert.equal(eggAdjust.available, false);
  assert.match(eggAdjust.reason, /入库后数量已变化（购入 10，现为 6）/);
  assert.equal(pv.options.find((o: any) => o.key === 'readd_shopping').available, true, '待购清单不受库存消耗影响');
  assert.deepEqual(pv.sections.manual_check.map((x: any) => x.key), ['adjust_inventory']);
  // 只勾手工核对的库存项（不勾待购）→ 409，库存原样
  r = await impactPost(admin, r.body.id, {
    mode: 'return',
    item_id: r.body.items[0].id,
    expected_version: pv.case_version,
    idempotency_key: `f1-d-egg-${n}`,
    options: { adjust_inventory: true },
    expected: { inventory: null },
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'inventory_needs_check');
  assert.equal(pantryOf(eggPantry).qty, '6');

  // 5) 通用商品名：不按名字模糊匹配
  const ridGeneric = `rcpt-f1-d-generic-${n}`;
  seedReceiptCommit(admin.id, ridGeneric, [receiptItem('日用品', '1')]);
  r = await createCase(admin, {
    receipt_id: ridGeneric,
    items: [{ name: '日用品', quantity: 1, resolution: 'return', paid_cents: 500, refundable_cents: 500 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  pv = (await impactGet(admin, r.body.id, r.body.items[0].id)).body;
  for (const opt of pv.options) {
    assert.equal(opt.available, false);
    assert.match(opt.reason, /不是具体商品名/);
  }

  // 6) 购买时未勾选加入库存：没有授权的入库行，只提示手工核对
  const ridNoPantry = `rcpt-f1-d-nopantry-${n}`;
  seedReceiptCommit(admin.id, ridNoPantry, [receiptItem('洗洁精', '1', { unit: '瓶', save_pantry: false })]);
  r = await createCase(admin, {
    receipt_id: ridNoPantry,
    items: [{ name: '洗洁精', quantity: 1, resolution: 'return', paid_cents: 1500, refundable_cents: 1500 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  pv = (await impactGet(admin, r.body.id, r.body.items[0].id)).body;
  assert.equal(pv.options.find((o: any) => o.key === 'adjust_inventory').available, false);
  assert.match(pv.options.find((o: any) => o.key === 'adjust_inventory').reason, /未勾选「加入库存」/);
  assert.equal(pv.options.find((o: any) => o.key === 'readd_shopping').available, true);
  assert.deepEqual(pv.sections.manual_check.map((x: any) => x.key), ['adjust_inventory']);
});

test('F1 更正：只抵消本次新增差额——库存加回差额并保留后来消耗，待购减回差额并保留后来修改与认领，不回滚寄回与退款', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  const rid = `rcpt-f1-e-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' })]);
  const pantryId = `pan-f1-e-${n}`;
  seedPantryRow(admin.id, { id: pantryId, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  const shopId = `shop-f1-e-${n}`;
  seedShoppingRow({ id: shopId, ownerId: bob.id, title: '鲜牛奶', qty: '1瓶', claimedBy: bob.id, addedBy: bob.name });
  const { caseId, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 2, paid_cents: 2000, resolution: 'return', refundable_cents: 2000 },
  ]);
  const itemId = ids[0]!;
  const pv = (await impactGet(admin, caseId, itemId)).body;
  const adjust = pv.options.find((o: any) => o.key === 'adjust_inventory');
  const readd = pv.options.find((o: any) => o.key === 'readd_shopping');
  const eventsBase = countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId);
  const key = `f1-e-${n}`;
  const done = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: pv.case_version,
    idempotency_key: key,
    options: { adjust_inventory: true, readd_shopping: true },
    expected: { inventory: adjust.snapshot, shopping: readd.snapshot },
  });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  assert.equal(pantryOf(pantryId).qty, '1');
  assert.equal(shoppingOf(shopId).qty, '2瓶');
  const versionAfterDone = done.body.version;
  const adjustOrig = done.body.impact_receipts.find((x: any) => x.action === 'adjust_inventory');
  const readdOrig = done.body.impact_receipts.find((x: any) => x.action === 'readd_shopping');

  // 后来：家人又消耗了库存（1 → 0.5），又改了待购数量（2瓶 → 5瓶）
  db.prepare(`UPDATE pantry_items SET qty = ?, updated_at = ? WHERE id = ?`).run('0.5', '2099-02-01T00:00:00.000Z', pantryId);
  db.prepare(`UPDATE shopping_items SET qty = ?, updated_at = ? WHERE id = ?`).run('5瓶', '2099-02-01T00:00:00.000Z', shopId);

  const cp = await impactGet(admin, caseId, itemId, 'correct');
  assert.equal(cp.status, 200, JSON.stringify(cp.body));
  assert.equal(cp.body.phase, 'correct');
  assert.equal(cp.body.case_version, versionAfterDone);
  const invOpt = cp.body.options.find((o: any) => o.key === 'inventory_correct');
  const shopOpt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
  assert.ok(invOpt && shopOpt);
  assert.equal(invOpt.default_checked, false);
  assert.equal(shopOpt.default_checked, false);
  assert.equal(invOpt.available, true);
  assert.match(invOpt.effect.detail, /0\.5 → 2\.5/);
  assert.equal(invOpt.snapshot.qty_text, '0.5');
  assert.equal(invOpt.snapshot.id, pantryId);
  assert.equal(shopOpt.available, true);
  assert.equal(shopOpt.snapshot.qty_text, '5瓶');
  assert.equal(shopOpt.snapshot.claimed_by, bob.id);
  assert.match(shopOpt.effect.detail, /5瓶 → 4瓶/);
  assert.ok(cp.body.sections.keep.some((x: any) => x.key === 'case_progress'));
  assert.ok(cp.body.sections.keep.some((x: any) => x.key === 'later_changes'));
  assert.ok(cp.body.sections.keep.some((x: any) => x.key === 'refund'));
  // 预览零写入
  assert.equal(pantryOf(pantryId).qty, '0.5');
  assert.equal(shoppingOf(shopId).qty, '5瓶');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 3);

  // 先只更正库存：只加回当时扣减的 2 瓶（0.5 → 2.5），不是回到 3；待购不动
  const ckey = `f1-e-correct-${n}`;
  const c1 = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: cp.body.case_version,
    idempotency_key: ckey,
    options: { inventory_correct: true },
    expected: { inventory: invOpt.snapshot },
  });
  assert.equal(c1.status, 200, JSON.stringify(c1.body));
  assert.equal(pantryOf(pantryId).qty, '2.5');
  assert.equal(shoppingOf(shopId).qty, '5瓶');
  assert.equal(itemOf(c1.body, itemId).status, 'return_shipped');
  assert.equal(c1.body.version, versionAfterDone, '更正不改售后单版本，也不回滚寄回状态');
  const invCorr = c1.body.impact_receipts.find((x: any) => x.action === 'inventory_correct');
  assert.equal(invCorr.status, 'ok');
  assert.equal(invCorr.source_receipt_id, adjustOrig.id);
  assert.equal(invCorr.result.original_receipt_id, adjustOrig.id);
  assert.equal(invCorr.result.original_action, 'adjust_inventory');
  assert.equal(invCorr.result.mode, 'add_back');
  assert.equal(invCorr.result.delta, 2);
  assert.equal(invCorr.result.after_text, '2.5');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId), eventsBase + 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);

  // 再用一组新的选择更正待购（每个幂等键绑定一组选择，换选择要换键）：5瓶 → 4瓶，只减去当时新增的 1 瓶，认领人与归属保留
  const ckey2 = `f1-e-correct2-${n}`;
  const c2 = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: versionAfterDone,
    idempotency_key: ckey2,
    options: { shopping_correct: true },
    expected: { shopping: shopOpt.snapshot },
  });
  assert.equal(c2.status, 200, JSON.stringify(c2.body));
  const shopAfter = shoppingOf(shopId);
  assert.equal(shopAfter.qty, '4瓶');
  assert.equal(shopAfter.claimed_by, bob.id, '更正不得覆盖家人认领');
  assert.equal(shopAfter.owner_id, bob.id);
  assert.equal(shopAfter.is_done, 0);
  assert.equal(shopAfter.deleted_at, null);
  assert.equal(pantryOf(pantryId).qty, '2.5');
  assert.equal(itemOf(c2.body, itemId).status, 'return_shipped');
  const shopCorr = c2.body.impact_receipts.find((x: any) => x.action === 'shopping_correct');
  assert.equal(shopCorr.status, 'ok');
  assert.equal(shopCorr.source_receipt_id, readdOrig.id);
  assert.equal(shopCorr.result.original_receipt_id, readdOrig.id);
  assert.equal(shopCorr.result.mode, 'subtract');
  assert.equal(shopCorr.result.before_text, '5瓶');
  assert.equal(shopCorr.result.after_text, '4瓶');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 5);

  // 同键重放第一次更正的载荷：幂等返回，不再加回第二次
  const replay = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: cp.body.case_version,
    idempotency_key: ckey,
    options: { inventory_correct: true },
    expected: { inventory: invOpt.snapshot },
  });
  assert.equal(replay.status, 200, JSON.stringify(replay.body));
  assert.equal(replay.body.idempotent, true);
  assert.equal(pantryOf(pantryId).qty, '2.5');
  assert.equal(shoppingOf(shopId).qty, '4瓶');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 5);

  // 全部更正后再看：没有可再更正的项目；再提一次 → already_corrected
  const again = await impactGet(admin, caseId, itemId, 'correct');
  assert.equal(again.status, 200, JSON.stringify(again.body));
  assert.deepEqual(again.body.options, []);
  assert.match(again.body.message, /都已更正/);
  const dup = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: versionAfterDone,
    idempotency_key: `f1-e-again-${n}`,
    options: { inventory_correct: true },
    expected: { inventory: { id: pantryId, qty_text: '2.5', updated_at: 'x' } },
  });
  assert.equal(dup.status, 409, JSON.stringify(dup.body));
  assert.equal(dup.body.error, 'already_corrected');
  assert.equal(pantryOf(pantryId).qty, '2.5');
  assert.equal(shoppingOf(shopId).qty, '4瓶');
});

/** 建一张「鲜牛奶 3 瓶、退 2 瓶、已确认寄回并勾选重新待购」的售后单。 */
async function readdedCase(n: number, shop: { qty: string; claimedBy?: string | null } | null) {
  clearImpactShopping();
  const rid = `rcpt-f1-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' })]);
  const pantryId = `pan-f1-${n}`;
  seedPantryRow(admin.id, { id: pantryId, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  let shopId: string | null = null;
  if (shop) {
    shopId = `shop-f1-${n}`;
    seedShoppingRow({ id: shopId, ownerId: bob.id, title: '鲜牛奶', qty: shop.qty, claimedBy: shop.claimedBy ?? null });
  }
  const { caseId, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 2, paid_cents: 2000, resolution: 'return', refundable_cents: 2000 },
  ]);
  const itemId = ids[0]!;
  const pv = (await impactGet(admin, caseId, itemId)).body;
  const readd = pv.options.find((o: any) => o.key === 'readd_shopping');
  const done = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: pv.case_version,
    idempotency_key: `f1-${n}-key`,
    options: { readd_shopping: true },
    expected: { shopping: readd.snapshot },
  });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  return { caseId, itemId, pantryId, shopId };
}

test('F1 更正重新待购：未被动过的「当时新增」直接删除，未被动过的「补差额」退回原数量；家人后来认领/修改/已购买都只手工核对', async () => {
  // 1) 本次新建、之后没动过 → 软删除，不再出现在清单里，is_done 不变 0
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, null);
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    assert.equal(cp.status, 200, JSON.stringify(cp.body));
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, true);
    assert.match(opt.effect.detail, /删除当时新增的共享待购条目「鲜牛奶」2瓶/);
    const rowBefore = db.prepare(`SELECT id FROM shopping_items WHERE title = '鲜牛奶' AND owner_id = ? AND deleted_at IS NULL`).get(admin.id);
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const row = shoppingOf(rowBefore.id);
    assert.ok(row.deleted_at, '未被认领或修改的本次新增条目应被软删除');
    assert.equal(row.is_done, 0);
    assert.equal(row.claimed_by, null);
    assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE owner_id = ? AND title = '鲜牛奶' AND deleted_at IS NULL`, admin.id), 0);
    const rec = r.body.impact_receipts.find((x: any) => x.action === 'shopping_correct');
    assert.equal(rec.result.mode, 'delete');
    assert.equal(rec.result.original_action, 'readd_shopping');
    assert.equal(r.body.version, cp.body.case_version);
    // 再更正一次 → already_corrected
    const dup = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct-again`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(dup.status, 409, JSON.stringify(dup.body));
    assert.equal(dup.body.error, 'already_corrected');
  }

  // 2) 本次只补差额（1瓶 → 2瓶），之后没动过 → 退回到原数量 1瓶，认领人仍在
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, { qty: '1瓶', claimedBy: bob.id });
    assert.equal(shoppingOf(c.shopId!).qty, '2瓶');
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, true);
    assert.match(opt.effect.detail, /2瓶 改回 1瓶/);
    assert.match(opt.effect.detail, new RegExp(`${bob.name} 已认领`));
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const row = shoppingOf(c.shopId!);
    assert.equal(row.qty, '1瓶');
    assert.equal(row.claimed_by, bob.id);
    assert.equal(row.owner_id, bob.id);
    assert.equal(row.deleted_at, null);
    assert.equal(r.body.impact_receipts.find((x: any) => x.action === 'shopping_correct').result.mode, 'restore');
  }

  // 3) 之后被家人改了数量（2瓶 → 5瓶）并认领 → 只减回本次新增的 1 瓶（4瓶），保留修改与认领
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, { qty: '1瓶', claimedBy: null });
    db.prepare(`UPDATE shopping_items SET qty = ?, claimed_by = ?, updated_at = ? WHERE id = ?`).run('5瓶', bob.id, '2099-03-01T00:00:00.000Z', c.shopId);
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, true);
    assert.equal(opt.snapshot.qty_text, '5瓶');
    assert.equal(opt.snapshot.claimed_by, bob.id);
    assert.match(opt.effect.detail, /5瓶 → 4瓶/);
    assert.match(opt.effect.detail, /保留后来修改与认领/);
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const row = shoppingOf(c.shopId!);
    assert.equal(row.qty, '4瓶');
    assert.equal(row.claimed_by, bob.id, '家人后来认领不得被覆盖');
    assert.equal(row.owner_id, bob.id);
    assert.equal(r.body.impact_receipts.find((x: any) => x.action === 'shopping_correct').result.mode, 'subtract');
  }

  // 4) 本次补差额后只被家人认领（数量没变）→ 仍只减差额，认领人保持不变
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, { qty: '1瓶', claimedBy: null });
    db.prepare(`UPDATE shopping_items SET claimed_by = ? WHERE id = ?`).run(bob.id, c.shopId);
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, true);
    assert.equal(opt.snapshot.claimed_by, bob.id);
    assert.match(opt.effect.detail, /2瓶 → 1瓶/);
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(shoppingOf(c.shopId!).qty, '1瓶');
    assert.equal(shoppingOf(c.shopId!).claimed_by, bob.id);
  }

  // 5) 本次新建后被家人认领 → 减到 0 会删掉别人认领的条目，必须手工核对
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, null);
    const created = db.prepare(`SELECT id FROM shopping_items WHERE owner_id = ? AND title = '鲜牛奶' AND deleted_at IS NULL`).get(admin.id) as { id: string };
    db.prepare(`UPDATE shopping_items SET claimed_by = ? WHERE id = ?`).run(admin.id, created.id);
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, false);
    assert.match(opt.reason, /已被认领或修改，请手工核对清单/);
    assert.deepEqual(cp.body.sections.manual_check.map((x: any) => x.key), ['shopping_correct']);
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 409, JSON.stringify(r.body));
    assert.equal(r.body.error, 'shopping_needs_check');
    const row = shoppingOf(created.id);
    assert.equal(row.deleted_at, null, '家人认领的条目不能被更正删掉');
    assert.equal(row.claimed_by, admin.id);
    assert.equal(row.qty, '2瓶');
  }

  // 6) 后来已被勾选完成（已购买）→ 手工核对，清单不动
  {
    const n = ++impactSeq;
  clearImpactShopping();
    const c = await readdedCase(n, { qty: '1瓶', claimedBy: bob.id });
    db.prepare(`UPDATE shopping_items SET is_done = 1 WHERE id = ?`).run(c.shopId);
    const before = shoppingOf(c.shopId!);
    const cp = await impactGet(admin, c.caseId, c.itemId, 'correct');
    const opt = cp.body.options.find((o: any) => o.key === 'shopping_correct');
    assert.equal(opt.available, false);
    assert.match(opt.reason, /已被家人勾选完成（已购买）/);
    const r = await impactPost(admin, c.caseId, {
      mode: 'correct',
      item_id: c.itemId,
      expected_version: cp.body.case_version,
      idempotency_key: `f1-${n}-correct`,
      options: { shopping_correct: true },
      expected: { shopping: opt.snapshot },
    });
    assert.equal(r.status, 409, JSON.stringify(r.body));
    assert.equal(r.body.error, 'shopping_needs_check');
    assert.deepEqual(shoppingOf(c.shopId!), before);
  }
});

test('F1 影响清单的权限与输入边界：他人 403、缺参 400、跨单条目 404、仅退货条目可操作、错误版本 409 零写入', async () => {
  const n = ++impactSeq;
  clearImpactShopping();
  const rid = `rcpt-f1-g-${n}`;
  seedReceiptCommit(admin.id, rid, [receiptItem('鲜牛奶', '3', { unit: '瓶' })]);
  seedPantryRow(admin.id, { id: `pan-f1-g-${n}`, name: '鲜牛奶', qty: '3', note: `小票:${rid}` });
  const { caseId, view, ids } = await newImpactCase(admin, rid, [
    { name: '鲜牛奶', quantity: 1, paid_cents: 1000, resolution: 'return', refundable_cents: 1000 },
    { name: '拖把', quantity: 1, paid_cents: 3000, resolution: 'warranty' },
  ]);
  const itemId = ids[0]!;
  const warrantyId = ids[1]!;
  const eventsBase = countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId);

  // 他人不可预览或提交
  let r = await impactGet(bob, caseId, itemId);
  assert.equal(r.status, 403, JSON.stringify(r.body));
  r = await impactPost(bob, caseId, { mode: 'return', item_id: itemId, expected_version: view.version, idempotency_key: `f1-g-bob-${n}` });
  assert.equal(r.status, 403, JSON.stringify(r.body));
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId), eventsBase);

  // 未登录
  r = await impactGet(null, caseId, itemId);
  assert.equal(r.status, 401);

  // 缺参 / 未知模式 / 不存在的条目
  r = await call('GET', `/api/after-sales/${caseId}/impact`, admin);
  assert.equal(r.status, 400);
  r = await impactGet(admin, caseId, itemId, 'bogus');
  assert.equal(r.status, 400);
  r = await impactGet(admin, caseId, 'no-such-item');
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'item_not_found');
  r = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: 'no-such-item',
    expected_version: view.version,
    idempotency_key: `f1-g-noitem-${n}`,
  });
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'item_not_found');

  // 非退货条目（保修）不可确认寄回或调整库存
  r = await impactGet(admin, caseId, warrantyId);
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'invalid_transition');

  // 更正：未选任何选项 → 400；没有可更正记录 → 409 nothing_to_correct
  r = await impactPost(admin, caseId, { mode: 'correct', item_id: itemId, expected_version: view.version, idempotency_key: `f1-g-c0-${n}`, options: {} });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  r = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: view.version,
    idempotency_key: `f1-g-c1-${n}`,
    options: { shopping_correct: true },
    expected: { shopping: null },
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'nothing_to_correct');

  // 选项键必须与模式匹配
  r = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: view.version,
    idempotency_key: `f1-g-x-${n}`,
    options: { inventory_correct: true },
  });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'invalid_options');
  r = await impactPost(admin, caseId, {
    mode: 'correct',
    item_id: itemId,
    expected_version: view.version,
    idempotency_key: `f1-g-y-${n}`,
    options: { adjust_inventory: true },
  });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(r.body.error, 'invalid_options');

  // 缺幂等键 → 400
  r = await impactPost(admin, caseId, { mode: 'return', item_id: itemId, expected_version: view.version });
  assert.equal(r.status, 400, JSON.stringify(r.body));

  // 过期版本（还没寄回）：409 version_conflict，不写任何东西
  r = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: view.version + 5,
    idempotency_key: `f1-g-v-${n}`,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'version_conflict');
  assert.equal(r.body.current_version, view.version);
  assert.equal(itemOf(r.body.latest, itemId).status, 'opened');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId), eventsBase);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_impact_receipts WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);

  // 勾了库存/待购但没给快照：寄回成功、选项 409，不按未核对的内容硬改
  r = await impactPost(admin, caseId, {
    mode: 'return',
    item_id: itemId,
    expected_version: view.version,
    idempotency_key: `f1-g-nosnap-${n}`,
    options: { adjust_inventory: true, readd_shopping: true },
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'inventory_conflict');
  assert.equal(itemOf(r.body.latest, itemId).status, 'return_shipped');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM shopping_items WHERE title = '鲜牛奶'`), 0);
  assert.equal(pantryOf(`pan-f1-g-${n}`).qty, '3');
});

// ─────────────────────────────────────────────────────────────────────────────
// 账本分配互斥（§3.3 实际流水分配 / §6.1 按交易去重）
// 同一笔实际回款/退款流水在报销到账与售后退款之间互斥，同类内也不可复用；
// 与 reimburse-ledger-allocation.test.ts 共用 server/src/lib/ledger-allocations.ts。
// ─────────────────────────────────────────────────────────────────────────────

const createReimb = (who: Member, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', '/api/reimbursements', who, payload);
const settleReimb = (who: Member, id: string, payload: Record<string, unknown>): Promise<Res> =>
  call('POST', `/api/reimbursements/${id}/settle`, who, payload);
const txnNoteOfId = (txnId: string): string | null =>
  (db.prepare(`SELECT note FROM transactions WHERE id = ?`).get(txnId) as { note: string | null } | undefined)?.note ?? null;
const reimbSnapshot = (id: string): { row: Json; settlements: number } => ({
  row: db.prepare(`SELECT * FROM reimbursements WHERE id = ?`).get(id),
  settlements: countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE reimbursement_id = ?`, id),
});

test('分配互斥：报销先占收入流水 → 售后登记退款 409 且零写入，换独立退款流水成功', async () => {
  const src = seedTxn(admin.id, 300.0, { note: '售后互斥-报销先占订单' });
  let r = await createCase(admin, {
    source_txn_id: src,
    items: [{ name: '报销先占-退款耳机', resolution: 'return', refundable_cents: 8000 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  const viewBefore = (await getCase(admin, caseId)).body;
  const eventsBefore = countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId);

  // 报销先结算：收入流水 120 元（12000 分）中先分配 6000 分
  const incomeTxn = seedTxn(admin.id, 120.0, { type: 'income', kind: 'refund', note: '报销到账流水' });
  r = await createReimb(admin, { title: '售后互斥-先占报销单', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const reimbId: string = r.body.id;
  r = await settleReimb(admin, reimbId, { amount_cents: 6000, txn_id: incomeTxn });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const settlement = db.prepare(`SELECT id FROM reimbursement_settlements WHERE reimbursement_id = ?`).get(reimbId) as {
    id: string;
  };
  const noteAfterSettle = txnNoteOfId(incomeTxn);
  assert.ok(noteAfterSettle && noteAfterSettle.includes('报销到账'), '前置：报销结算已回写备注');

  // 售后想把这笔已报销到账的流水再当退款到账 → 409 txn_already_allocated
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 5000,
    expected_version: viewBefore.version,
    idempotency_key: 'as-cross-reimb-first',
    txn_id: incomeTxn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(r.body.txn_id, incomeTxn);
  assert.equal(r.body.txn_owner_id, admin.id);
  assert.equal(r.body.txn_amount_cents, 12000);
  assert.equal(r.body.allocated_cents, 6000);
  assert.equal(r.body.requested_cents, 5000);
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].module, 'reimbursement');
  assert.equal(r.body.allocations[0].reimbursement_id, reimbId);
  assert.equal(r.body.allocations[0].parent_id, reimbId);
  assert.equal(r.body.allocations[0].record_id, settlement.id);
  assert.equal(r.body.allocations[0].amount_cents, 6000);
  assert.equal(r.body.allocations[0].owner_id, admin.id);

  // 零写入：退款记录/占用链接/事件/售后单与条目版本/报销单与流水备注全部不变
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ?`, incomeTxn), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_events WHERE case_id = ?`, caseId), eventsBefore);
  assert.deepEqual((await getCase(admin, caseId)).body, viewBefore, '被拒后售后单与条目完全不变');
  assert.equal(txnNoteOfId(incomeTxn), noteAfterSettle, '被拒的售后不得改写流水备注');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE reimbursement_id = ?`, reimbId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE txn_id = ?`, incomeTxn), 1);

  // 换一笔独立的退款流水 → 售后合法登记成功，且不动已报销的那笔
  const refundTxn = seedTxn(admin.id, 50.0, { type: 'income', kind: 'refund', note: '独立退款到账' });
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 5000,
    expected_version: viewBefore.version,
    idempotency_key: 'as-cross-reimb-second',
    txn_id: refundTxn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.refund.txn_id, refundTxn);
  assert.equal(r.body.refund.amount_cents, 5000);
  assert.equal(itemOf(r.body, itemId).status, 'partially_refunded');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ?`, refundTxn), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE txn_id = ?`, incomeTxn), 1);
});

test('分配互斥：售后退款先占退款流水 → 报销结算 409 且无 settlement/字段变化，换独立收入流水成功', async () => {
  const src = seedTxn(admin.id, 260.0, { note: '售后互斥-售后退款先占订单' });
  let r = await createCase(admin, {
    source_txn_id: src,
    items: [{ name: '售后退款先占-耳机', resolution: 'return', refundable_cents: 8000 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  const refundTxn = seedTxn(admin.id, 50.0, { type: 'income', kind: 'refund', note: '售后退款到账流水' });
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 5000,
    expected_version: r.body.version,
    idempotency_key: 'as-cross-refund-first',
    txn_id: refundTxn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const refundRecordId: string = r.body.refund.id;
  assert.equal(
    countOf(
      `SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE refund_id = ? AND relation_type = 'refund' AND txn_id = ?`,
      refundRecordId,
      refundTxn,
    ),
    1,
  );

  r = await createReimb(admin, { title: '售后已占流水-报销单', expected_amount_cents: 10000 });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const reimbId: string = r.body.id;
  const before = reimbSnapshot(reimbId);
  const noteBefore = txnNoteOfId(refundTxn);

  r = await settleReimb(admin, reimbId, { amount_cents: 5000, txn_id: refundTxn });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_already_allocated');
  assert.equal(r.body.txn_id, refundTxn);
  assert.equal(r.body.txn_owner_id, admin.id);
  assert.equal(r.body.txn_amount_cents, 5000);
  assert.equal(r.body.allocated_cents, 5000);
  assert.equal(r.body.requested_cents, 5000);
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].module, 'after_sales_refund');
  assert.equal(r.body.allocations[0].case_id, caseId);
  assert.equal(r.body.allocations[0].parent_id, caseId);
  assert.equal(r.body.allocations[0].item_id, itemId);
  assert.equal(r.body.allocations[0].refund_id, refundRecordId);
  assert.equal(r.body.allocations[0].record_id, refundRecordId);
  assert.equal(r.body.allocations[0].amount_cents, 5000);
  assert.equal(r.body.allocations[0].owner_id, admin.id);

  // 被拒后报销单与 settlement 数完全不变、流水备注不变、售后占用仍只有一条
  assert.deepEqual(reimbSnapshot(reimbId), before, '被拒后报销单与 settlement 数完全不变');
  assert.equal(before.settlements, 0);
  assert.equal(txnNoteOfId(refundTxn), noteBefore, '被拒的报销结算不得回写流水备注');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ? AND relation_type = 'refund'`, refundTxn), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 1);

  // 换一笔独立的收入流水（非退款 kind 也可作报销到账）→ 结算成功
  const incomeTxn = seedTxn(admin.id, 100.0, { type: 'income', kind: 'payment', note: '独立收入到账' });
  r = await settleReimb(admin, reimbId, { amount_cents: 5000, txn_id: incomeTxn });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.settled_amount_cents, 5000);
  assert.equal(r.body.status, 'partial');
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE reimbursement_id = ?`, reimbId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM reimbursement_settlements WHERE txn_id = ?`, refundTxn), 0);
});

test('同一退款流水不可用于第二个退款记录（保留旧错误码）；同一退款记录同幂等键重放仍幂等', async () => {
  const src = seedTxn(admin.id, 280.0, { note: '售后互斥-同流水多用订单' });
  let r = await createCase(admin, {
    source_txn_id: src,
    items: [
      { name: '多用-退款耳机A', resolution: 'return', refundable_cents: 10000 },
      { name: '多用-退款耳机B', resolution: 'return', refundable_cents: 10000 },
    ],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemA: string = r.body.items[0].id;
  const itemB: string = r.body.items[1].id;
  const version = r.body.version;
  const txn = seedTxn(admin.id, 100.0, { type: 'income', kind: 'refund', note: '商家退款100元' });

  r = await refund(admin, caseId, {
    item_id: itemA,
    amount_cents: 5000,
    expected_version: version,
    idempotency_key: 'as-dup-refund-A',
    txn_id: txn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const firstRefundId: string = r.body.refund.id;
  const viewAfterFirst = (await getCase(admin, caseId)).body;

  // 同一条目、另一个幂等键、同一 txn → 仍判重复占用（同一退款流水不能对应第二条退款记录）
  r = await refund(admin, caseId, {
    item_id: itemA,
    amount_cents: 1000,
    expected_version: viewAfterFirst.version,
    idempotency_key: 'as-dup-refund-A2',
    txn_id: txn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'refund_transaction_already_linked');
  assert.equal(r.body.linked_case_id, caseId);
  assert.equal(r.body.linked_item_id, itemA);
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].module, 'after_sales_refund');
  assert.equal(r.body.allocations[0].refund_id, firstRefundId);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ? AND relation_type = 'refund'`, txn), 1);

  // 同案另一条目用同一 txn → 旧错误码 refund_transaction_already_linked，链接/退款数不增
  r = await refund(admin, caseId, {
    item_id: itemB,
    amount_cents: 5000,
    expected_version: viewAfterFirst.version,
    idempotency_key: 'as-dup-refund-B',
    txn_id: txn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'refund_transaction_already_linked');
  assert.equal(r.body.linked_case_id, caseId);
  assert.equal(r.body.linked_item_id, itemA);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ? AND relation_type = 'refund'`, txn), 1);
  const viewAfterRejects = (await getCase(admin, caseId)).body;
  assert.equal(itemOf(viewAfterRejects, itemA).status, itemOf(viewAfterFirst, itemA).status);
  assert.equal(itemOf(viewAfterRejects, itemB).status, itemOf(viewAfterFirst, itemB).status);
  assert.equal(viewAfterRejects.version, viewAfterFirst.version, '被拒请求不得改动售后单版本');

  // 同一退款记录、同一幂等键、原 expected_version 重放 → 取回首次结果，不重复插入
  r = await refund(admin, caseId, {
    item_id: itemA,
    amount_cents: 5000,
    expected_version: version,
    idempotency_key: 'as-dup-refund-A',
    txn_id: txn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.idempotent, true);
  assert.equal(r.body.refund.id, firstRefundId);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ? AND relation_type = 'refund'`, txn), 1);
  assert.equal(txnNoteOfId(txn), '商家退款100元', '退款关联不改写账本流水备注');
});

test('金额上限：退款金额超过关联流水金额 409 txn_allocation_exceeds_amount；部分占用后流水对第二条退款仍独占', async () => {
  const src = seedTxn(admin.id, 150.0, { note: '售后互斥-金额上限订单' });
  let r = await createCase(admin, {
    source_txn_id: src,
    items: [{ name: '金额上限-耳机', resolution: 'return', refundable_cents: 10000 }],
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const caseId: string = r.body.id;
  const itemId: string = r.body.items[0].id;
  const viewBefore = (await getCase(admin, caseId)).body;
  const txn = seedTxn(admin.id, 30.0, { type: 'income', kind: 'refund', note: '部分退款30元' });

  // 本次 5000 分 > 流水 3000 分 → 拒绝，无半写入
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 5000,
    expected_version: viewBefore.version,
    idempotency_key: 'as-amount-big',
    txn_id: txn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'txn_allocation_exceeds_amount');
  assert.equal(r.body.txn_id, txn);
  assert.equal(r.body.txn_amount_cents, 3000);
  assert.equal(r.body.requested_cents, 5000);
  assert.equal(r.body.allocated_cents, 0);
  assert.deepEqual(r.body.allocations, []);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 0);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ?`, txn), 0);
  assert.deepEqual((await getCase(admin, caseId)).body, viewBefore, '超额被拒不得改动售后单/条目/版本');

  // 1000 分 ≤ 流水 3000 分 → 成功（部分占用）；条目剩 9000 可退
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 1000,
    expected_version: viewBefore.version,
    idempotency_key: 'as-amount-ok',
    txn_id: txn,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.refund.amount_cents, 1000);
  assert.equal(r.body.refund.txn_id, txn);
  assert.equal(itemOf(r.body, itemId).status, 'partially_refunded');
  const versionAfter = r.body.version;
  assert.equal(
    countOf(
      `SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE refund_id = ? AND txn_id = ? AND amount_cents = 1000`,
      r.body.refund.id,
      txn,
    ),
    1,
  );

  // 同一 txn 仍有 2000 分未用，但单笔流水独占：对同一条目再登记 1000 分 → 被拒（旧码）
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 1000,
    expected_version: versionAfter,
    idempotency_key: 'as-amount-second',
    txn_id: txn,
  });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(r.body.error, 'refund_transaction_already_linked');
  assert.equal(r.body.allocations.length, 1);
  assert.equal(r.body.allocations[0].amount_cents, 1000);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?`, caseId), 1);
  assert.equal(countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE txn_id = ? AND relation_type = 'refund'`, txn), 1);

  // 换独立退款流水（90 元）退剩余 9000 分 → 成功结清
  const txn2 = seedTxn(admin.id, 90.0, { type: 'income', kind: 'refund', note: '剩余退款90元' });
  r = await refund(admin, caseId, {
    item_id: itemId,
    amount_cents: 9000,
    expected_version: versionAfter,
    idempotency_key: 'as-amount-rest',
    txn_id: txn2,
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(itemOf(r.body, itemId).status, 'settled');
  assert.equal(
    countOf(`SELECT COUNT(*) AS n FROM after_sales_ledger_links WHERE relation_type = 'refund' AND txn_id IN (?, ?)`, txn, txn2),
    2,
  );
});
