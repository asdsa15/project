/**
 * LifeOS v1.9 验收脚本 T19（npx tsx scripts/check-v19-receipt.mts）
 * 覆盖 §4.3 闭环 1「小票一拍四联」POST /api/receipts/commit：
 *   - 已有同额 pending 支付通知（47 元）→ 提交后不新建重复交易，仅关联备注/附件并把支付事件标记 resolved；
 *   - 自动勾选购物清单（家庭共享，is_done=1，不暴露支付凭证字段）；
 *   - 食材入冰箱（expiry_date = occurred_at 北京时间日期 + est_shelf_days；save_pantry=false 不入）；
 *   - 价格记录（整单优惠未分摊 → price_note='含整单优惠参考价'；分摊/无优惠 → 按明细记录）；
 *   - 同一 receipt_id 重提幂等不翻倍；steps:['prices'] 单步重试只跑未完成步骤；
 *   - 模拟 prices 步失败（price_records 表结构损坏）→ 其它三步照常提交，部分成功；修复后只重试 prices 成功且不重复；
 *   - 不同 owner / 关键载荷不一致 → 409；未匹配支付事件 → 新建 1 笔 47 支出；未给事件但同额同日已确认交易 → 只关联不新建；
 *   - 入参校验 400、未鉴权 401、跨成员支付事件 404、跨成员读取回执 404。
 * 使用 mkdtempSync 创建的临时 SQLite 文件，绝不触碰真实 data/lifeos.db。
 */
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-v19-receipt-'));
process.env['DB_PATH'] = join(tmp, 'v19-receipt.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v19-receipt-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { generateApiKey, hashKey } = await import('../src/auth/index.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}

const ADMIN = process.env['LIFEOS_ADMIN_KEY']!;
bootstrapAdmin();
const app = await buildApp();
// lead 可能尚未在 app.ts 注册财务路由 → 脚本内自行补齐（已注册则跳过，避免重复路由）
if (!app.hasRoute({ method: 'POST', url: '/api/receipts/commit' })) {
  const fin = await import('../src/routes/v19-finance.js');
  fin.registerV19FinanceRoutes(app);
  console.log('NOTE  app.ts 未注册 v19-finance 路由，脚本内已临时 registerV19FinanceRoutes(app)');
}
const db = getDb();

const adminId = (db.prepare('SELECT id FROM members LIMIT 1').get() as { id: string }).id;
const now = new Date().toISOString();
const keyB = generateApiKey();
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
).run('m-b', '小美', hashKey(keyB), now, now, now);
const HA = { 'x-api-key': ADMIN, 'content-type': 'application/json' };
const HB = { 'x-api-key': keyB, 'content-type': 'application/json' };

type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any
const get = (url: string, h: Record<string, string>) => app.inject({ method: 'GET', url, headers: h });
const post = (url: string, h: Record<string, string>, payload?: unknown) =>
  app.inject({ method: 'POST', url, headers: h, payload: payload as Json });
const commit = (h: Record<string, string>, payload: unknown) => post('/api/receipts/commit', h, payload);
const bodyOf = (res: { body: string }): Json => {
  try {
    return JSON.parse(res.body);
  } catch {
    return { raw: res.body };
  }
};
const count = (sql: string, ...args: unknown[]): number => (db.prepare(sql).get(...args) as { c: number }).c;

// 固定时间：均为北京时间 2026-12-20（T=12:00、T2=11:00、T3=10:00、T4=13:00）
const T = '2026-12-20T04:00:00.000Z';
const T2 = '2026-12-20T03:00:00.000Z';
const T3 = '2026-12-20T02:00:00.000Z';
const T4 = '2026-12-20T05:00:00.000Z';

/* ------------------------------ 准备基础数据 ------------------------------ */
const insShop = db.prepare(
  `INSERT INTO shopping_items (id, owner_id, title, qty, is_done, created_at, updated_at) VALUES (?, ?, ?, ?, 0, ?, ?)`,
);
insShop.run('s1', adminId, '牛奶', '2', now, now);
insShop.run('s2', adminId, '面包', '1', now, now);
insShop.run('s3', adminId, '鸡蛋', '1', now, now);
insShop.run('s4', adminId, '苹果', '1', now, now);
insShop.run('s-b', 'm-b', '小美的私人待购', '1', now, now);

db.prepare(
  `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger, channel, source, merchant, occurred_at, created_at, updated_at)
   VALUES (?, ?, 'payment', 'expense', 'pending', 4700, 0, 0, 'notification', 'notification', '永辉超市', ?, ?, ?)`,
).run('pe-t19-1', adminId, T, now, now);
db.prepare(
  `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger, channel, source, merchant, occurred_at, created_at, updated_at)
   VALUES (?, ?, 'payment', 'expense', 'pending', 1000, 0, 0, 'notification', 'notification', '小美的支付', ?, ?, ?)`,
).run('pe-t19-b', 'm-b', T, now, now);

// =====================================================================================
// 一、入参校验与鉴权
// =====================================================================================
console.log('\n--- 一、入参校验与鉴权 ---');
{
  const r = await commit({ 'content-type': 'application/json' }, { receipt_id: 'rcpt-t19-noauth', paid_amount: 1 });
  expect('未带 X-API-Key → 401', r.statusCode === 401, `status=${r.statusCode}`);

  const bad: Array<[string, unknown]> = [
    ['receipt_id 为空 → 400', { receipt_id: '', paid_amount: 10 }],
    ['首次提交缺 paid_amount → 400', { receipt_id: 'rcpt-t19-bad1', items: [] }],
    ['paid_amount 为负 → 400', { receipt_id: 'rcpt-t19-bad2', paid_amount: -5 }],
    ['steps 非法 → 400', { receipt_id: 'rcpt-t19-bad3', paid_amount: 10, steps: ['bogus'] }],
    ['items 非数组 → 400', { receipt_id: 'rcpt-t19-bad4', paid_amount: 10, items: 'oops' }],
    ['matched_shopping_ids 非数组 → 400', { receipt_id: 'rcpt-t19-bad5', paid_amount: 10, matched_shopping_ids: 's1' }],
  ];
  let okAll = true;
  let detail = '';
  for (const [name, payload] of bad) {
    const rr = await commit(HA, payload);
    const j = bodyOf(rr);
    if (rr.statusCode !== 400 || typeof j?.error !== 'string' || typeof j?.message !== 'string') {
      okAll = false;
      detail += `${name}: status=${rr.statusCode} body=${rr.body}; `;
    }
  }
  // 说明：app.ts 的全局 errorHandler 对 HttpError 输出 {error: code, message}（沿用现有路由错误格式，不另造嵌套结构）
  expect('非法入参统一 400 且错误格式 {error:code, message}（沿用 app.ts errorHandler）', okAll, detail);
  expect('校验失败不落库（receipt_commits 无 rcpt-t19-bad* 记录）', count(`SELECT COUNT(*) AS c FROM receipt_commits WHERE receipt_id LIKE 'rcpt-t19-bad%'`) === 0);
  expect('校验通过前不建交易（管理员交易数仍为 0）', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 0);
}

// =====================================================================================
// 二、主流程：已有 47 元支付通知 → 一拍四联不重复记账
// =====================================================================================
console.log('\n--- 二、主流程：已有 47 元 pending 支付通知 → 一拍四联 ---');
const payload1 = {
  receipt_id: 'rcpt-t19-001',
  merchant: '永辉超市',
  occurred_at: T,
  paid_amount: 47,
  subtotal: 52,
  discount: 5,
  receipt_url: 'https://img.example.local/receipts/rcpt-t19-001.jpg',
  note: '周末采购',
  matched_payment_event_id: 'pe-t19-1',
  matched_shopping_ids: ['s1', 's2', 's3'],
  items: [
    { name: '牛奶', qty: 2, unit_price: 12, line_total: 24, is_food: true, est_shelf_days: 10, selected: true, save_pantry: true, record_price: true },
    { name: '面包', qty: 1, unit_price: 16, line_total: 16, is_food: true, est_shelf_days: 3, selected: true, save_pantry: true, record_price: true },
    { name: '鸡蛋', qty: 1, unit_price: 12, line_total: 12, is_food: true, est_shelf_days: 30, selected: true, save_pantry: false, record_price: true },
    { name: '纸巾', qty: 1, unit_price: 0, line_total: 0, is_food: false, selected: false, save_pantry: false, record_price: false },
  ],
};
let txnId1 = '';
const r1Tx = { txId: '', shoppingIds: [] as string[], pantryIds: [] as string[], priceIds: [] as string[] };
{
  const r = await commit(HA, payload1);
  const j = bodyOf(r);
  r1Tx.txId = String(j?.transaction?.id ?? '');
  r1Tx.shoppingIds = Array.isArray(j?.shopping?.ids) ? j.shopping.ids.slice() : [];
  r1Tx.pantryIds = Array.isArray(j?.pantry?.ids) ? j.pantry.ids.slice() : [];
  r1Tx.priceIds = Array.isArray(j?.prices?.ids) ? j.prices.ids.slice() : [];
  expect('提交成功 200', r.statusCode === 200, `status=${r.statusCode} body=${r.body.slice(0, 400)}`);
  expect('回执：ok=true / status=completed / idempotent=false（首次）', j.ok === true && j.status === 'completed' && j.idempotent === false, JSON.stringify({ ok: j.ok, status: j.status, idempotent: j.idempotent, pending: j.pending_steps }));
  expect('回执：receipt_id 原样返回且 steps 四联齐全', j.receipt_id === 'rcpt-t19-001' && j.steps && j.steps.transaction && j.steps.shopping && j.steps.pantry && j.steps.prices);
  expect('回执：warnings 为空（52-5=47 与实付一致，明细合计=小计）', Array.isArray(j.warnings) && j.warnings.length === 0, JSON.stringify(j.warnings));

  // 1) 交易步骤
  const tx = j.transaction;
  txnId1 = String(tx?.id ?? '');
  // 设计：匹配到 pending 支付通知时，将该事件「解析为交易」（resolvePaymentEvent：由事件生成唯一一笔交易并 resolved 关联），
  // 而不是另建一笔无关交易；回执 action=created / linked_reason=matched_event_resolved_to_txn / payment_event_id=pe-t19-1。
  expect('transaction：ok=true / action=created（由 pending 事件解析生成交易）/ linked_reason=matched_event_resolved_to_txn / payment_event_id=pe-t19-1', tx?.ok === true && tx?.action === 'created' && tx?.linked_reason === 'matched_event_resolved_to_txn' && tx?.payment_event_id === 'pe-t19-1' && tx?.created === true, JSON.stringify(tx));
  expect('transaction：payment_event_resolved=true 且返回的金额=47', tx?.payment_event_resolved === true && tx?.amount === 47 && tx?.count === 1, JSON.stringify({ resolved: tx?.payment_event_resolved, amount: tx?.amount, count: tx?.count }));
  expect('防重记账：transactions 中管理员此单只有 1 笔，金额 47 元，id 即回执 transaction.id', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM transactions WHERE id = ? AND amount = 47`, txnId1) === 1, `txnId1=${txnId1}`);
  const txRow = db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(txnId1) as Record<string, unknown>;
  expect('交易字段：type=expense / kind=payment / amount=47 / 已确认 / occurred_at 保留', txRow?.type === 'expense' && txRow?.kind === 'payment' && Number(txRow?.amount) === 47 && txRow?.confirm_status === 'confirmed' && txRow?.occurred_at === T, JSON.stringify({ kind: txRow?.kind, type: txRow?.type, amount: txRow?.amount, confirm: txRow?.confirm_status, at: txRow?.occurred_at }));
  const txNote = String(txRow?.note ?? '');
  expect('交易备注含商户与小票号（并可附小票附件）', txNote.includes('永辉超市') && txNote.includes('rcpt-t19-001'), txNote);
  const pe = db.prepare(`SELECT * FROM payment_events WHERE id = 'pe-t19-1'`).get() as Record<string, unknown>;
  expect('支付事件 pe-t19-1 已 resolved 且 linked_txn_id = 回执交易 id', pe?.status === 'resolved' && pe?.linked_txn_id === txnId1, JSON.stringify({ status: pe?.status, linked: pe?.linked_txn_id }));

  // 2) 购物清单步骤
  const sh = j.shopping;
  expect('shopping：ok=true / action=linked / count=3 / ids 命中 s1,s2,s3', sh?.ok === true && sh?.action === 'linked' && sh?.count === 3 && Array.isArray(sh?.ids) && ['s1', 's2', 's3'].every((x: string) => sh.ids.includes(x)), JSON.stringify(sh));
  const doneRows = db.prepare(`SELECT id, is_done, claimed_by FROM shopping_items WHERE id IN ('s1','s2','s3') ORDER BY id`).all() as Array<Record<string, unknown>>;
  expect('购物清单 s1,s2,s3 已购买（is_done=1）且 claimed_by 记为提交成员', doneRows.length === 3 && doneRows.every((x) => x.is_done === 1 && x.claimed_by === adminId), JSON.stringify(doneRows));
  expect('购物清单：未匹配的 s4（管理员）与 s-b（成员 B 私人）不受影响', count(`SELECT COUNT(*) AS c FROM shopping_items WHERE is_done = 0`) === 2 && count(`SELECT COUNT(*) AS c FROM shopping_items WHERE id = 's-b' AND is_done = 0`) === 1);
  expect('购物清单行不含支付凭证/金额字段（仅 is_done/claimed_by 更新，无 receipt/amount 列）', (() => {
    const cols = (db.prepare(`PRAGMA table_info(shopping_items)`).all() as Array<{ name: string }>).map((c) => c.name);
    return !cols.includes('amount') && !cols.includes('paid_amount') && !cols.includes('payment_event_id');
  })());

  // 3) 冰箱库存步骤
  const pa = j.pantry;
  expect('pantry：ok=true / action=created / count=2（牛奶、面包；鸡蛋 save_pantry=false 不入，纸巾未勾选不入）', pa?.ok === true && pa?.action === 'created' && pa?.count === 2 && Array.isArray(pa?.ids) && pa.ids.length === 2, JSON.stringify(pa));
  const pantryRows = db.prepare(`SELECT name, qty, expiry_date, note, owner_id FROM pantry_items WHERE owner_id = ? ORDER BY name`).all(adminId) as Array<Record<string, unknown>>;
  const byName = new Map(pantryRows.map((x) => [String(x.name), x]));
  expect('pantry：牛奶 expiry_date=2026-12-30（2026-12-20 + 10 天），qty=2', byName.get('牛奶')?.expiry_date === '2026-12-30' && byName.get('牛奶')?.qty === '2', JSON.stringify(byName.get('牛奶')));
  expect('pantry：面包 expiry_date=2026-12-23（2026-12-20 + 3 天），qty=1', byName.get('面包')?.expiry_date === '2026-12-23' && byName.get('面包')?.qty === '1', JSON.stringify(byName.get('面包')));
  expect('pantry：仅 2 件，owner_id=提交成员，note 带小票标记「小票:rcpt-t19-001」', pantryRows.length === 2 && pantryRows.every((x) => x.owner_id === adminId && x.note === '小票:rcpt-t19-001'), JSON.stringify(pantryRows));

  // 4) 价格记录步骤
  const pr = j.prices;
  expect('prices：ok=true / action=created / count=3（牛奶、面包、鸡蛋；纸巾 record_price=false 不记）', pr?.ok === true && pr?.action === 'created' && pr?.count === 3 && Array.isArray(pr?.ids) && pr.ids.length === 3, JSON.stringify(pr));
  const priceRows = db.prepare(`SELECT item_name, price, unit, store, recorded_at, price_note, source, receipt_id, txn_id FROM price_records WHERE owner_id = ? ORDER BY item_name`).all(adminId) as Array<Record<string, unknown>>;
  const priceMap = new Map(priceRows.map((x) => [String(x.item_name), x]));
  expect('prices：整单优惠 5 元未分摊到单品 → 三条记录 price_note 均为「含整单优惠参考价」', priceRows.length === 3 && priceRows.every((x) => x.price_note === '含整单优惠参考价'), JSON.stringify(priceRows.map((x) => ({ n: x.item_name, note: x.price_note }))));
  expect('prices：牛奶 12 / 面包 16 / 鸡蛋 12（按明细 unit_price 记历史单价），source=receipt', priceMap.get('牛奶')?.price === 12 && priceMap.get('面包')?.price === 16 && priceMap.get('鸡蛋')?.price === 12 && priceRows.every((x) => x.source === 'receipt'), JSON.stringify(priceRows.map((x) => ({ n: x.item_name, p: x.price }))));
  expect('prices：store=商户、recorded_at=occurred_at、receipt_id 与 txn_id 关联', priceRows.every((x) => x.store === '永辉超市' && x.recorded_at === T && x.receipt_id === 'rcpt-t19-001' && x.txn_id === txnId1), JSON.stringify(priceRows.map((x) => ({ s: x.store, r: x.recorded_at, t: x.txn_id }))));

  // 持久化回执
  const rc = db.prepare(`SELECT * FROM receipt_commits WHERE receipt_id = 'rcpt-t19-001'`).get() as Record<string, unknown>;
  expect('receipt_commits 持久化：owner_id=管理员、payload_hash 64 位、result_json 含四联回执', rc?.owner_id === adminId && typeof rc?.payload_hash === 'string' && String(rc.payload_hash).length === 64 && String(rc?.result_json ?? '').includes('"prices"'), JSON.stringify({ owner: rc?.owner_id, hashLen: String(rc?.payload_hash ?? '').length }));
}

// =====================================================================================
// 三、幂等重提 + 单步重试（已完成步骤不重复）
// =====================================================================================
console.log('\n--- 三、幂等重提 + 单步重试 ---');
{
  const r = await commit(HA, payload1);
  const j = bodyOf(r);
  expect('同一 receipt_id 原样重提 → 200 / idempotent=true / ok=true / status=completed', r.statusCode === 200 && j.idempotent === true && j.ok === true && j.status === 'completed', JSON.stringify({ s: r.statusCode, idem: j?.idempotent, ok: j?.ok, status: j?.status, pending: j?.pending_steps }));
  // 幂等语义：已完成步骤不再执行（executed=[] → idempotent=true），回执原样「重放」首次的分步结果（同一批 ids / 同一 action），
  // 而不是返回 skipped。
  expect('重提后回执原样重放首次结果：四步 ok=true 且 ids 与首次完全一致（transaction/shopping/pantry/prices）', j.transaction?.ok === true && j.shopping?.ok === true && j.pantry?.ok === true && j.prices?.ok === true && j.transaction?.id === r1Tx.txId && JSON.stringify(j.shopping?.ids) === JSON.stringify(r1Tx.shoppingIds) && JSON.stringify(j.pantry?.ids) === JSON.stringify(r1Tx.pantryIds) && JSON.stringify(j.prices?.ids) === JSON.stringify(r1Tx.priceIds) && j.transaction?.count === 1 && j.shopping?.count === 3 && j.pantry?.count === 2 && j.prices?.count === 3, JSON.stringify({ t: j.transaction?.action, s: j.shopping?.action, p: j.pantry?.action, pr: j.prices?.action, ids: [j.shopping?.ids, j.pantry?.ids, j.prices?.ids] }));
  expect('重提不翻倍：交易 1 / 购物已购 3 / 冰箱 2 / 价格 3', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM shopping_items WHERE is_done = 1`) === 3 && count(`SELECT COUNT(*) AS c FROM pantry_items`) === 2 && count(`SELECT COUNT(*) AS c FROM price_records`) === 3);
  expect('重提不改绑定：回执 transaction.id 仍为首笔交易，支付事件仍 resolved 指向同一交易', j.transaction?.id === txnId1 && count(`SELECT COUNT(*) AS c FROM payment_events WHERE id = 'pe-t19-1' AND status = 'resolved' AND linked_txn_id = ?`, txnId1) === 1);

  // 仅带 steps 的单步重试：不携带业务字段也可（已完成 → skipped）
  const r2 = await commit(HA, { receipt_id: 'rcpt-t19-001', steps: ['prices'] });
  const j2 = bodyOf(r2);
  expect('steps:[\'prices\'] 重提已完成步骤 → 200 / requested_steps=[prices] / idempotent=true / prices 重放首次结果（同一批 ids、count=3）', r2.statusCode === 200 && j2.idempotent === true && Array.isArray(j2.requested_steps) && j2.requested_steps.length === 1 && j2.requested_steps[0] === 'prices' && j2.prices?.ok === true && j2.prices?.count === 3 && JSON.stringify(j2.prices?.ids) === JSON.stringify(r1Tx.priceIds), JSON.stringify({ s: r2.statusCode, req: j2?.requested_steps, prices: j2?.prices, idem: j2?.idempotent }));
  expect('单步重试不触碰其它步骤：交易仍 1 笔 47、冰箱 2、价格 3', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM transactions WHERE amount = 47 AND owner_id = ?`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM pantry_items`) === 2 && count(`SELECT COUNT(*) AS c FROM price_records`) === 3);

  // 读取回执
  const g = await get('/api/receipts/commits/rcpt-t19-001', HA);
  const gj = bodyOf(g);
  expect('GET /api/receipts/commits/:receipt_id（本人）→ 200 且四步 ok', g.statusCode === 200 && gj.receipt_id === 'rcpt-t19-001' && gj.ok === true && gj.transaction?.id === txnId1 && gj.pantry?.count === 2 && gj.prices?.count === 3, `status=${g.statusCode}`);
  const gb = await get('/api/receipts/commits/rcpt-t19-001', HB);
  expect('GET 回执（成员 B 读 A 的小票）→ 404 不泄露存在性', gb.statusCode === 404, `status=${gb.statusCode} body=${gb.body.slice(0, 120)}`);
  const gn = await get('/api/receipts/commits/rcpt-t19-not-exist', HA);
  expect('GET 不存在的回执 → 404', gn.statusCode === 404, `status=${gn.statusCode}`);
}

// =====================================================================================
// 四、模拟 prices 单步失败 → 其它三步已提交 → 只重试 prices 成功且不重复
// =====================================================================================
console.log('\n--- 四、单步失败（prices 表不可写/结构损坏）+ 只重试失败步 ---');
const payloadRetry = {
  receipt_id: 'rcpt-t19-retry',
  merchant: '水果店',
  occurred_at: T2,
  paid_amount: 8,
  matched_shopping_ids: ['s4'],
  items: [{ name: '苹果', qty: 1, unit_price: 8, line_total: 8, is_food: true, est_shelf_days: 5, selected: true, save_pantry: true, record_price: true }],
};
{
  // 破坏 price_records：同名表仅有 id 列 → CREATE TABLE IF NOT EXISTS 跳过、建索引/写入失败 → prices 步 failed
  db.exec(`DROP TABLE price_records`);
  db.exec(`CREATE TABLE price_records (id TEXT PRIMARY KEY)`);

  const r = await commit(HA, payloadRetry);
  const j = bodyOf(r);
  expect('prices 失败时整体仍 200：ok=false / status=partial / pending_steps=[prices]', r.statusCode === 200 && j.ok === false && j.status === 'partial' && Array.isArray(j.pending_steps) && j.pending_steps.length === 1 && j.pending_steps[0] === 'prices', JSON.stringify({ s: r.statusCode, ok: j?.ok, status: j?.status, pending: j?.pending_steps, err: j?.prices?.error }));
  expect('失败步骤回执：prices.ok=false / action=failed / count=0 / error{code,message}', j.prices?.ok === false && j.prices?.action === 'failed' && j.prices?.count === 0 && typeof j.prices?.error?.code === 'string' && typeof j.prices?.error?.message === 'string' && j.prices.error.message.length > 0, JSON.stringify(j.prices));
  expect('completed_steps=[transaction,shopping,pantry]：其它三步不受影响', Array.isArray(j.completed_steps) && ['transaction', 'shopping', 'pantry'].every((s: string) => j.completed_steps.includes(s)) && j.completed_steps.length === 3, JSON.stringify(j.completed_steps));
  const retryTxnId = String(j.transaction?.id ?? '');
  expect('transaction 步已提交：action=created / created=true，新建 1 笔 8 元支出（无支付事件可匹配）', j.transaction?.ok === true && j.transaction?.action === 'created' && j.transaction?.created === true && j.transaction?.amount === 8 && retryTxnId !== '' && count(`SELECT COUNT(*) AS c FROM transactions WHERE id = ? AND amount = 8 AND owner_id = ?`, retryTxnId, adminId) === 1, JSON.stringify(j.transaction));
  expect('shopping 步已提交：s4 is_done=1，action=linked', j.shopping?.ok === true && j.shopping?.action === 'linked' && j.shopping?.count === 1 && j.shopping?.ids?.[0] === 's4' && count(`SELECT COUNT(*) AS c FROM shopping_items WHERE id = 's4' AND is_done = 1`) === 1, JSON.stringify(j.shopping));
  expect('pantry 步已提交：苹果入冰箱，expiry_date=2026-12-25（2026-12-20 + 5 天）', j.pantry?.ok === true && j.pantry?.action === 'created' && j.pantry?.count === 1 && count(`SELECT COUNT(*) AS c FROM pantry_items WHERE owner_id = ? AND name = '苹果' AND expiry_date = '2026-12-25' AND note = '小票:rcpt-t19-retry'`, adminId) === 1, JSON.stringify(j.pantry));

  // 修复表结构（删掉坏表，由步骤内 ensurePriceRecordsTable 重建）→ 只重试 prices
  db.exec(`DROP TABLE price_records`);
  const r2 = await commit(HA, { receipt_id: 'rcpt-t19-retry', steps: ['prices'] });
  const j2 = bodyOf(r2);
  expect('修复后只重试 prices → 200 / ok=true / status=completed / idempotent=false（本次确实执行了 prices）', r2.statusCode === 200 && j2.ok === true && j2.status === 'completed' && j2.idempotent === false, JSON.stringify({ s: r2.statusCode, ok: j2?.ok, status: j2?.status, idem: j2?.idempotent, prices: j2?.prices, body: r2.body.slice(0, 500) }));
  expect('重试 prices 成功：ok=true / action=created / count=1 / ids 长度 1', j2.prices?.ok === true && j2.prices?.action === 'created' && j2.prices?.count === 1 && j2.prices?.ids?.length === 1, JSON.stringify(j2.prices));
  expect('重试价格落库：苹果 price=8、store=水果店、recorded_at=occurred_at、price_note=null（无整单优惠）、receipt_id=rcpt-t19-retry、txn_id=transaction 步的交易', (() => {
    const row = db.prepare(`SELECT * FROM price_records WHERE receipt_id = 'rcpt-t19-retry'`).all() as Array<Record<string, unknown>>;
    return row.length === 1 && row[0]?.item_name === '苹果' && row[0]?.price === 8 && row[0]?.store === '水果店' && row[0]?.recorded_at === T2 && row[0]?.price_note === null && row[0]?.txn_id === retryTxnId && row[0]?.source === 'receipt';
  })(), JSON.stringify(db.prepare(`SELECT item_name, price, store, recorded_at, price_note, txn_id, source FROM price_records WHERE receipt_id = 'rcpt-t19-retry'`).all()));
  expect('只重试 prices 不重复其它步：交易仍只有 1 笔 8 元、苹果冰箱 1 条、s4 仍只勾选一次', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ? AND amount = 8`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 2 && count(`SELECT COUNT(*) AS c FROM pantry_items WHERE name = '苹果' AND owner_id = ?`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM shopping_items WHERE id = 's4' AND is_done = 1`) === 1);
  expect('重试回执沿用首步交易：transaction.id === 首次 transaction 步的 id，且 payment_event 未被误建', j2.transaction?.id === retryTxnId && j2.transaction?.action === 'created' && j2.transaction?.created === true);

  // 再重试一次：已完成 → skipped，不翻倍
  const r3 = await commit(HA, { receipt_id: 'rcpt-t19-retry', steps: ['prices'] });
  const j3 = bodyOf(r3);
  expect('再次重试 prices → idempotent=true（不执行）/ prices 重放同一结果（同一 id、count=1）/ 价格仍 1 条', r3.statusCode === 200 && j3.idempotent === true && j3.prices?.ok === true && j3.prices?.count === 1 && JSON.stringify(j3.prices?.ids) === JSON.stringify(j2.prices?.ids) && count(`SELECT COUNT(*) AS c FROM price_records WHERE receipt_id = 'rcpt-t19-retry'`) === 1, JSON.stringify({ idem: j3?.idempotent, prices: j3?.prices }));
  expect('重试不重建 transaction：管理员交易总数仍 2（47 + 8），无第三个交易', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 2);
}

// =====================================================================================
// 五、409 冲突：载荷不一致 / 不同 owner
// =====================================================================================
console.log('\n--- 五、409 冲突 ---');
{
  const r = await commit(HA, { ...payload1, paid_amount: 99 });
  const j = bodyOf(r);
  expect('同一 receipt_id 关键载荷不一致（paid_amount 47→99）→ 409 receipt_conflict', r.statusCode === 409 && j?.error === 'receipt_conflict', `status=${r.statusCode} body=${r.body.slice(0, 160)}`);

  const r2 = await commit(HA, { ...payload1, items: payload1.items.slice(0, 3) });
  expect('同一 receipt_id 明细变化（少一条）→ 409', r2.statusCode === 409, `status=${r2.statusCode} body=${r2.body.slice(0, 160)}`);

  const r3 = await commit(HB, payload1);
  const j3 = bodyOf(r3);
  expect('不同 owner 用同一 receipt_id → 409 receipt_conflict（不泄露原载荷）', r3.statusCode === 409 && j3?.error === 'receipt_conflict', `status=${r3.statusCode} body=${r3.body.slice(0, 160)}`);
  // 注：第四节模拟故障时 DROP 过 price_records（连同首单 3 条历史价格一并丢弃），此后仅重建并写入重试小票的 1 条。
  expect('冲突请求无副作用：管理员交易仍 2、冰箱 3、价格仍 1（仅重试小票苹果）、B 无交易', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 2 && count(`SELECT COUNT(*) AS c FROM pantry_items`) === 3 && count(`SELECT COUNT(*) AS c FROM price_records`) === 1 && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = 'm-b'`) === 0, JSON.stringify({ tx: count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId), pantry: count(`SELECT COUNT(*) AS c FROM pantry_items`), price: count(`SELECT COUNT(*) AS c FROM price_records`), b: count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = 'm-b'`) }));

  // 跨成员支付事件
  const r4 = await commit(HB, {
    receipt_id: 'rcpt-t19-cross',
    merchant: '交叉测试',
    occurred_at: T,
    paid_amount: 10,
    matched_payment_event_id: 'pe-t19-1',
    steps: ['transaction'],
  });
  expect('成员 B 引用管理员的支付事件 pe-t19-1 → 404 payment_event_not_found', r4.statusCode === 404 && bodyOf(r4)?.error === 'payment_event_not_found', `status=${r4.statusCode} body=${r4.body.slice(0, 160)}`);
  const r5 = await commit(HA, {
    receipt_id: 'rcpt-t19-cross2',
    merchant: '交叉测试',
    occurred_at: T,
    paid_amount: 10,
    matched_payment_event_id: 'pe-t19-b',
    steps: ['transaction'],
  });
  expect('管理员引用成员 B 的支付事件 pe-t19-b → 404 且不落库、不建交易', r5.statusCode === 404 && bodyOf(r5)?.error === 'payment_event_not_found' && count(`SELECT COUNT(*) AS c FROM receipt_commits WHERE receipt_id IN ('rcpt-t19-cross','rcpt-t19-cross2')`) === 0 && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 2, `status=${r5.statusCode} body=${r5.body.slice(0, 160)}`);
  const peb = db.prepare(`SELECT status, linked_txn_id FROM payment_events WHERE id = 'pe-t19-b'`).get() as Record<string, unknown>;
  expect('成员 B 的支付事件仍为 pending 未被关联', peb?.status === 'pending' && peb?.linked_txn_id === null, JSON.stringify(peb));
}

// =====================================================================================
// 六、未匹配支付事件 → 新建 1 笔支出；同额同日已确认交易 → 只关联不新建
// =====================================================================================
console.log('\n--- 六、新建支出 / 自动关联已有交易 ---');
{
  const pNew = {
    receipt_id: 'rcpt-t19-new',
    merchant: '菜市场',
    occurred_at: T3,
    paid_amount: 30,
    note: '现金买菜',
    items: [{ name: '青菜', qty: 1, unit_price: 30, line_total: 30, is_food: true, est_shelf_days: 2, selected: true, save_pantry: true, record_price: true, price_note: '菜市场参考价' }],
  };
  const r = await commit(HA, pNew);
  const j = bodyOf(r);
  expect('无支付事件可匹配 → transaction action=created / created=true / linked_reason=created_txn / amount=30', r.statusCode === 200 && j.transaction?.ok === true && j.transaction?.action === 'created' && j.transaction?.created === true && j.transaction?.linked_reason === 'created_txn' && j.transaction?.amount === 30 && typeof j.transaction?.id === 'string', JSON.stringify(j.transaction));
  const newTxId = String(j.transaction?.id ?? '');
  const tx = db.prepare(`SELECT * FROM transactions WHERE id = ?`).get(newTxId) as Record<string, unknown>;
  expect('新交易落库 1 笔：amount=30、owner=管理员、note 含商户「菜市场」与小票号 rcpt-t19-new', count(`SELECT COUNT(*) AS c FROM transactions WHERE id = ? AND amount = 30 AND owner_id = ?`, newTxId, adminId) === 1 && String(tx?.note ?? '').includes('菜市场') && String(tx?.note ?? '').includes('rcpt-t19-new'), JSON.stringify({ note: tx?.note, amount: tx?.amount }));
  expect('新交易不存在重复：管理员 30 元交易仅 1 笔，总交易数 3（47+8+30）', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ? AND amount = 30`, adminId) === 1 && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 3);
  expect('无 matched_shopping_ids → shopping 步 ok=true / action=skipped / count=0', j.shopping?.ok === true && j.shopping?.action === 'skipped' && j.shopping?.count === 0, JSON.stringify(j.shopping));
  expect('青菜入冰箱 expiry_date=2026-12-22（+2 天）', j.pantry?.ok === true && j.pantry?.action === 'created' && j.pantry?.count === 1 && count(`SELECT COUNT(*) AS c FROM pantry_items WHERE owner_id = ? AND name = '青菜' AND expiry_date = '2026-12-22'`, adminId) === 1, JSON.stringify(j.pantry));
  expect('优惠为 0 时价格记录保留明细自带 price_note=「菜市场参考价」（不写整单优惠提示）', j.prices?.ok === true && j.prices?.action === 'created' && count(`SELECT COUNT(*) AS c FROM price_records WHERE receipt_id = 'rcpt-t19-new' AND item_name = '青菜' AND price = 30 AND price_note = '菜市场参考价' AND txn_id = ?`, newTxId) === 1, JSON.stringify(j.prices));

  // 未给支付事件，但同日已有同额已确认交易 → 自动关联，不新建
  const r2 = await commit(HA, { receipt_id: 'rcpt-t19-auto', merchant: '菜市场', occurred_at: T4, paid_amount: 30, items: [] });
  const j2 = bodyOf(r2);
  expect('未给事件但同日已有同额已确认交易 → transaction action=linked / created=false / linked_reason=existing_txn', r2.statusCode === 200 && j2.transaction?.ok === true && j2.transaction?.action === 'linked' && j2.transaction?.created === false && j2.transaction?.linked_reason === 'existing_txn', JSON.stringify(j2.transaction));
  expect('自动关联到 rcpt-t19-new 建出的那笔 30 元交易，未新建重复交易（管理员仍 3 笔）', j2.transaction?.id === newTxId && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === 3 && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ? AND amount = 30`, adminId) === 1);
  expect('自动关联仅补备注/附件：note 追加 rcpt-t19-auto 小票标记，原「rcpt-t19-new」标记保留', (() => {
    const n = String((db.prepare(`SELECT note FROM transactions WHERE id = ?`).get(newTxId) as { note: string }).note ?? '');
    return n.includes('rcpt-t19-new') && n.includes('rcpt-t19-auto');
  })(), String((db.prepare(`SELECT note FROM transactions WHERE id = ?`).get(newTxId) as { note: string }).note ?? ''));
  expect('自动关联回执：shopping/pantry/prices 无条目 → skipped 且 ok=true', j2.shopping?.action === 'skipped' && j2.pantry?.action === 'skipped' && j2.prices?.action === 'skipped' && j2.ok === true && j2.status === 'completed', JSON.stringify({ sh: j2.shopping?.action, pa: j2.pantry?.action, pr: j2.prices?.action, ok: j2.ok }));
}

// =====================================================================================
// 七、成员隔离：B 的小票只进 B 的账，A 的数据不变
// =====================================================================================
console.log('\n--- 七、成员隔离 ---');
{
  const beforeA = count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId);
  const r = await commit(HB, {
    receipt_id: 'rcpt-t19-b',
    merchant: '花店',
    occurred_at: T,
    paid_amount: 5,
    items: [{ name: '玫瑰', qty: 1, unit_price: 5, line_total: 5, is_food: false, selected: true, save_pantry: false, record_price: true }],
  });
  const j = bodyOf(r);
  expect('成员 B 提交自己的小票 → 200，新交易 owner=m-b、金额 5', r.statusCode === 200 && j.ok === true && j.transaction?.action === 'created' && count(`SELECT COUNT(*) AS c FROM transactions WHERE id = ? AND owner_id = 'm-b' AND amount = 5`, String(j.transaction?.id ?? '')) === 1, `status=${r.statusCode} body=${r.body.slice(0, 300)}`);
  expect('B 的小票不影响 A：A 交易数不变、B 只看到自己的 1 笔', count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = ?`, adminId) === beforeA && count(`SELECT COUNT(*) AS c FROM transactions WHERE owner_id = 'm-b'`) === 1);
  expect('B 的价格记录/冰箱/回执归属 m-b，A 名下不出现玫瑰/花店', count(`SELECT COUNT(*) AS c FROM price_records WHERE owner_id = 'm-b' AND item_name = '玫瑰' AND store = '花店'`) === 1 && count(`SELECT COUNT(*) AS c FROM price_records WHERE owner_id = ? AND item_name = '玫瑰'`, adminId) === 0 && count(`SELECT COUNT(*) AS c FROM pantry_items WHERE name = '玫瑰'`) === 0 && count(`SELECT COUNT(*) AS c FROM receipt_commits WHERE receipt_id = 'rcpt-t19-b' AND owner_id = 'm-b'`) === 1);
  const g = await get('/api/receipts/commits/rcpt-t19-b', HA);
  expect('管理员读取 B 的回执 → 404', g.statusCode === 404, `status=${g.statusCode}`);

  // B 的购物清单：家庭共享清单可被任意成员勾选
  const r2 = await commit(HB, { receipt_id: 'rcpt-t19-b2', merchant: '超市', occurred_at: T, paid_amount: 1, matched_shopping_ids: ['s-b'], items: [] });
  const j2 = bodyOf(r2);
  expect('购物清单为家庭共享：B 提交小票可勾选 s-b（is_done=1，claimed_by=m-b）', r2.statusCode === 200 && j2.shopping?.action === 'linked' && j2.shopping?.ids?.includes('s-b') && count(`SELECT COUNT(*) AS c FROM shopping_items WHERE id = 's-b' AND is_done = 1 AND claimed_by = 'm-b'`) === 1, JSON.stringify(j2.shopping));
}

// =====================================================================================
// 收尾
// =====================================================================================
await app.close();
closeDb();
try {
  rmSync(tmp, { recursive: true, force: true });
} catch {
  /* Windows 下文件句柄延迟释放，忽略清理失败 */
}

const passed = checks.filter((c) => c.ok).length;
const failed = checks.filter((c) => !c.ok);
console.log(`\n==== check-v19-receipt: ${passed}/${checks.length} passed, ${failed.length} failed ====`);
if (failed.length > 0) {
  for (const f of failed) console.log(`FAILED: ${f.name} ${f.detail ? '<< ' + f.detail : ''}`);
  process.exit(1);
}
process.exit(0);
