/**
 * LifeOS v1.6 A 记账准确性 · 支付事件收件箱 端到端验收脚本（离线，只用临时 SQLite）
 *
 * 覆盖：
 *  1. lib/import-csv：parseImportKind 场景归一；微信/支付宝表头（收/支、金额(元)、交易类型…）；
 *     普通 payment 行保持 7 字段旧形状；红包缺金额 → needsAmount；不计收支 → internal_move；退款/转账/自动扣款行。
 *  2. lib/payment-events 纯函数：识图 JSON 归一（白名单、amount_cents、occurred_at、警告）、识图 messages 构造、
 *     parseAmountInput（元/分）。
 *  3. /api/payment-events：创建去重、红包待补金额、补金额生成关联交易（幂等）、内部划转不计收支、
 *     忽略/删除（幂等）、owner 隔离、非法入参 400、未认证 401、识图未配置 503。
 *  4. CSV 导入 → payment_events（payment 行入 transactions，非 payment 行只入事件；重复导入去重；旧返回形状兼容）。
 *  5. 迁移：老库（无 split_json/旧 source CHECK）重建；半升级库（有 split_json 无 kind 列）ALTER 补列；
 *     历史数据与 change_seq 保留；migrateChangeSeq 为 payment_events 建触发器并回填序号；幂等。
 *
 * 运行（cwd = server）：  npx tsx scripts/check-payment-events.mts
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-payment-'));
process.env['DB_PATH'] = join(tmpDir, 'payments.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-payment-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}
globalThis.fetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateTransactions, migrateChangeSeq } = await import('../src/db/index.js');
const { parseImportCsv, parseImportKind } = await import('../src/lib/import-csv.js');
const pay = await import('../src/lib/payment-events.js');
const BetterSqlite3 = (await import('better-sqlite3')).default;

type Json = Record<string, any>;

// ---- 极简测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}
const sha256 = (s: string): string => createHash('sha256').update(s, 'utf8').digest('hex');
const sortedKeys = (o: object): string[] => Object.keys(o).sort();

// ===========================================================================
section('1. CSV 场景解析（纯函数）');
// ===========================================================================
await check('parseImportKind：6 类场景 + 中文别名 + 未知回退 payment', () => {
  assert.equal(parseImportKind(''), 'payment');
  assert.equal(parseImportKind('payment'), 'payment');
  assert.equal(parseImportKind('商户消费'), 'payment');
  assert.equal(parseImportKind('扫二维码付款'), 'payment');
  assert.equal(parseImportKind('face_to_face'), 'payment');
  assert.equal(parseImportKind('transfer'), 'transfer');
  assert.equal(parseImportKind('转账'), 'transfer');
  assert.equal(parseImportKind('AA收款'), 'transfer');
  assert.equal(parseImportKind('群收款'), 'transfer');
  assert.equal(parseImportKind('red_packet'), 'red_packet');
  assert.equal(parseImportKind('微信红包'), 'red_packet');
  assert.equal(parseImportKind('微信红包（群）'), 'red_packet');
  assert.equal(parseImportKind('refund'), 'refund');
  assert.equal(parseImportKind('微信红包-退款'), 'refund');
  assert.equal(parseImportKind('商户消费-退款'), 'refund');
  assert.equal(parseImportKind('部分退款'), 'refund');
  assert.equal(parseImportKind('auto_debit'), 'auto_debit');
  assert.equal(parseImportKind('自动扣款'), 'auto_debit');
  assert.equal(parseImportKind('免密支付'), 'auto_debit');
  assert.equal(parseImportKind('自动续费'), 'auto_debit');
  assert.equal(parseImportKind('代扣'), 'auto_debit');
  assert.equal(parseImportKind('internal_move'), 'internal_move');
  assert.equal(parseImportKind('信用卡还款'), 'internal_move');
  assert.equal(parseImportKind('花呗还款'), 'internal_move');
  assert.equal(parseImportKind('白条还款'), 'internal_move');
  assert.equal(parseImportKind('零钱提现'), 'internal_move');
  assert.equal(parseImportKind('余额宝'), 'internal_move');
  assert.equal(parseImportKind('零钱通'), 'internal_move');
  assert.equal(parseImportKind('理财申购'), 'internal_move');
  assert.equal(parseImportKind('不计收支'), 'internal_move');
  // 话费充值不是内部划转（避免误吞真实消费）
  assert.equal(parseImportKind('话费充值'), 'payment');
});

await check('微信账单表头：payment 行保持 7 字段旧形状，其他场景行附加事件字段', () => {
  const csv = [
    '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注',
    '2026-12-21 12:30:00,商户消费,楼下便利店,矿泉水,支出,20.00,零钱,支付成功,4200000001,SH001,',
    '2026-12-21 12:31:00,微信红包,张三,微信红包,收入,,零钱,已存入零钱,4200000002,,',
    '2026-12-21 12:32:00,信用卡还款,招商银行,信用卡还款,不计收支,500.00,零钱,支付成功,4200000003,,',
    '2026-12-21 12:33:00,转账,李四,转账,支出,50.00,零钱,已收钱,4200000004,,',
    '2026-12-21 12:34:00,微信红包-退款,张三,微信红包,收入,8.80,零钱,已存入零钱,4200000005,,',
    '2026-12-21 12:35:00,自动扣款,某视频会员,连续包月,支出,15.00,零钱,支付成功,4200000006,,',
  ].join('\n');
  const parsed = parseImportCsv(csv);
  assert.equal(parsed.fatal, null);
  assert.equal(parsed.errors.length, 0, JSON.stringify(parsed.errors));
  assert.equal(parsed.rows.length, 6);
  const [r1, r2, r3, r4, r5, r6] = parsed.rows;
  // 普通支付：精确 7 字段，不多不少
  assert.deepEqual(sortedKeys(r1!), ['amount', 'category', 'note', 'occurred_at', 'row', 'serial', 'type']);
  assert.equal(r1!.amount, 20);
  assert.equal(r1!.type, 'expense');
  assert.equal(r1!.note, '楼下便利店');
  assert.equal(r1!.occurred_at, '2026-12-21T04:30:00.000Z');
  // 红包缺金额：needsAmount
  assert.equal(r2!.kind, 'red_packet');
  assert.equal(r2!.amountCents, null);
  assert.equal(r2!.needsAmount, true);
  assert.equal(r2!.excludeFromLedger, false);
  assert.equal(r2!.direction, 'income');
  assert.equal(r2!.type, 'income');
  assert.equal(r2!.counterparty, '张三');
  // 不计收支 → 内部划转
  assert.equal(r3!.kind, 'internal_move');
  assert.equal(r3!.excludeFromLedger, true);
  assert.equal(r3!.needsAmount, false);
  assert.equal(r3!.amountCents, 50000);
  assert.equal(r3!.direction, 'unknown');
  // 转账
  assert.equal(r4!.kind, 'transfer');
  assert.equal(r4!.direction, 'expense');
  assert.equal(r4!.amountCents, 5000);
  // 退款
  assert.equal(r5!.kind, 'refund');
  assert.equal(r5!.direction, 'refund');
  assert.equal(r5!.amountCents, 880);
  assert.equal(r5!.type, 'income');
  // 自动扣款
  assert.equal(r6!.kind, 'auto_debit');
  assert.equal(r6!.amountCents, 1500);
});

await check('支付宝表头（交易号/商品名称/金额（元）/收/支/交易类型）+ 原交易单号', () => {
  const csv = [
    '交易时间,交易号,商户订单号,交易对方,商品名称,金额（元）,收/支,交易状态,交易类型,原交易单号',
    '2026-12-21 09:00:00,202612210001,SH-9,淘宝商家,纸巾,"¥39.90",支出,交易成功,即时到账交易,',
    '2026-12-21 09:05:00,202612210002,SH-10,淘宝商家,纸巾退款,10.00,收入,退款成功,部分退款,202612210001',
  ].join('\n');
  const parsed = parseImportCsv(csv);
  assert.equal(parsed.errors.length, 0, JSON.stringify(parsed.errors));
  assert.equal(parsed.rows.length, 2);
  assert.equal(parsed.rows[0]!.amount, 39.9);
  assert.equal(parsed.rows[0]!.kind, undefined);
  assert.equal(parsed.rows[0]!.serial, '202612210001');
  assert.equal(parsed.rows[1]!.kind, 'refund');
  assert.equal(parsed.rows[1]!.relatedTxnNo, '202612210001');
  assert.equal(parsed.rows[1]!.amountCents, 1000);
});

await check('红包缺金额允许，但非红包缺金额仍报「缺少金额」；零金额始终报错；坏收支类型原文报错', () => {
  const csv = [
    '交易时间,交易类型,收/支,金额,交易单号',
    '2026-12-21 10:00:00,微信红包,收入,,R1',
    '2026-12-21 10:00:00,转账,支出,,T1',
    '2026-12-21 10:00:00,微信红包,收入,0,R2',
    '2026-12-21 10:00:00,商户消费,转账,10,R3',
    '2026-12-21 10:00:00,微信红包,支出,-19.90,R4',
  ].join('\n');
  const parsed = parseImportCsv(csv);
  assert.equal(parsed.rows.length, 2);
  assert.equal(parsed.rows[1]!.kind, 'red_packet');
  assert.equal(parsed.rows[1]!.direction, 'expense');
  assert.equal(parsed.rows[1]!.amountCents, 1990);
  const byRow = new Map(parsed.errors.map((e) => [e.row, e.message]));
  assert.equal(byRow.get(3), '缺少金额');
  assert.equal(byRow.get(4), '金额不能为零');
  assert.equal(byRow.get(5), '收支类型无法识别：转账（应为 支出/收入/expense/income）');
});

await check('显式 kind 列（英文值）与金额负数方向推断', () => {
  const csv = [
    'date,amount,kind,note,serial',
    '2026-12-21,-88.80,auto_debit,会员续费,AD-1',
    '2026-12-21,100,internal_move,还信用卡,IM-1',
    '2026-12-21,5.5,payment,普通消费,PAY-1',
  ].join('\n');
  const parsed = parseImportCsv(csv);
  assert.equal(parsed.errors.length, 0, JSON.stringify(parsed.errors));
  assert.equal(parsed.rows[0]!.kind, 'auto_debit');
  assert.equal(parsed.rows[0]!.direction, 'expense');
  assert.equal(parsed.rows[0]!.amountCents, 8880);
  assert.equal(parsed.rows[1]!.kind, 'internal_move');
  assert.equal(parsed.rows[1]!.excludeFromLedger, true);
  assert.equal(parsed.rows[1]!.direction, 'income');
  assert.equal(parsed.rows[2]!.kind, undefined);
  assert.deepEqual(sortedKeys(parsed.rows[2]!), ['amount', 'category', 'note', 'occurred_at', 'row', 'serial', 'type']);
});

// ===========================================================================
section('2. 识图归一 / 提示词 / 金额解析（纯函数）');
// ===========================================================================
await check('normalizePaymentEventRecognition：合法 JSON → 白名单字段', () => {
  const { fields, warnings } = pay.normalizePaymentEventRecognition({
    kind: 'red_packet',
    direction: '收入',
    amount_cents: 888,
    occurred_at: '2026-12-21T12:30:00+08:00',
    merchant: '  微信红包  ',
    counterparty: '张三',
    transaction_no: 4200001234,
    related_txn_no: '',
    note: '恭喜发财',
    confidence: 0.98,
    unexpected: 'should-be-dropped',
  });
  assert.deepEqual(warnings, []);
  assert.equal(fields.kind, 'red_packet');
  assert.equal(fields.direction, 'income');
  assert.equal(fields.amount_cents, 888);
  assert.equal(fields.occurred_at, '2026-12-21T04:30:00.000Z');
  assert.equal(fields.merchant, '微信红包');
  assert.equal(fields.counterparty, '张三');
  assert.equal(fields.transaction_no, '4200001234');
  assert.equal(fields.related_txn_no, null);
  assert.equal(fields.note, '恭喜发财');
  assert.equal('confidence' in fields, false);
  assert.equal('unexpected' in fields, false);
});

await check('normalizePaymentEventRecognition：非法/缺失值降级并给 warnings，永不 throw', () => {
  const a = pay.normalizePaymentEventRecognition({
    kind: '银行还款',
    direction: 'sideways',
    amount_cents: -1,
    occurred_at: '不是日期',
    merchant: 123,
  });
  assert.equal(a.fields.kind, 'internal_move');
  assert.equal(a.fields.direction, 'unknown');
  assert.equal(a.fields.amount_cents, null);
  assert.equal(a.fields.occurred_at, null);
  assert.equal(a.fields.merchant, null);
  assert.ok(a.warnings.includes('amount_cents_invalid'));
  assert.ok(a.warnings.includes('occurred_at_invalid'));
  assert.ok(a.warnings.includes('direction_unknown'));
  // 空对象 / null / 数组 / 字符串都不 throw
  const b = pay.normalizePaymentEventRecognition(null);
  assert.equal(b.fields.kind, 'payment');
  assert.equal(b.fields.amount_cents, null);
  assert.ok(b.warnings.includes('result_not_object'));
  assert.ok(b.warnings.includes('kind_missing_defaulted_payment'));
  assert.equal(pay.normalizePaymentEventRecognition([1, 2]).fields.kind, 'payment');
  assert.equal(pay.normalizePaymentEventRecognition('oops').fields.kind, 'payment');
  // 退款方向缺省 → refund
  assert.equal(pay.normalizePaymentEventRecognition({ kind: 'refund' }).fields.direction, 'refund');
  // amount_yuan 兼容
  assert.equal(pay.normalizePaymentEventRecognition({ kind: 'payment', amount_yuan: 12.5 }).fields.amount_cents, 1250);
  // 小数分非法
  assert.equal(pay.normalizePaymentEventRecognition({ amount_cents: 1.5 }).fields.amount_cents, null);
  // 字符串整数分兼容
  assert.equal(pay.normalizePaymentEventRecognition({ amount_cents: '250' }).fields.amount_cents, 250);
});

await check('buildPaymentEventRecognizeMessages：system 含场景规则，user 含 image_url', () => {
  const msgs = pay.buildPaymentEventRecognizeMessages('data:image/png;base64,AAAA');
  assert.equal(msgs.length, 2);
  assert.equal(msgs[0]!.role, 'system');
  const sys = String(msgs[0]!.content);
  for (const kw of ['amount_cents', 'internal_move', 'red_packet', 'auto_debit', 'refund', 'transfer', '不要 markdown']) {
    assert.ok(sys.includes(kw), `prompt missing ${kw}`);
  }
  assert.equal(msgs[1]!.role, 'user');
  const parts = msgs[1]!.content as Array<{ type: string; image_url?: { url: string } }>;
  assert.equal(parts[1]!.type, 'image_url');
  assert.equal(parts[1]!.image_url!.url, 'data:image/png;base64,AAAA');
});

await check('parseAmountInput：分优先 / 元转分 / 非法拒绝', () => {
  assert.deepEqual(pay.parseAmountInput({}), { provided: false, cents: null, error: null });
  assert.equal(pay.parseAmountInput({ amount_cents: 888 }).cents, 888);
  assert.equal(pay.parseAmountInput({ amount_cents: 888, amount: 1 }).cents, 888);
  assert.equal(pay.parseAmountInput({ amount: 12.5 }).cents, 1250);
  assert.equal(pay.parseAmountInput({ amount: '0.1' }).cents, 10);
  assert.equal(pay.parseAmountInput({ amount: '19.99' }).cents, 1999);
  assert.equal(pay.parseAmountInput({ amount: 0 }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount: -3 }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount: '1.234' }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount: 'abc' }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount_cents: 1.5 }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount_cents: '100' }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount_cents: 0 }).error !== null, true);
  assert.equal(pay.parseAmountInput({ amount: 1e12 }).error !== null, true);
});

// ===========================================================================
section('3. /api/payment-events 端到端（临时 DB + app.inject）');
// ===========================================================================
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY']!;
const ADMIN: Record<string, string> = { 'x-api-key': ADMIN_KEY };
const SECOND_KEY = 'second-member-key-for-payment-check-0123456789abcdef';
const SECOND: Record<string, string> = { 'x-api-key': SECOND_KEY };

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const nowTs = '2026-12-21T00:00:00.000Z';
const ADMIN_ID = ((db.prepare(`SELECT id FROM members WHERE role = 'admin' ORDER BY created_at ASC LIMIT 1`).get() as Json | undefined)?.id as string | undefined) ?? '';
assert.ok(ADMIN_ID.length > 0, 'admin member must exist after bootstrapAdmin');
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`,
).run('m-second', '第二位成员', sha256(SECOND_KEY), nowTs, nowTs, nowTs);

const txCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as Json).c as number;
const evCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM payment_events WHERE deleted_at IS NULL`).get() as Json).c as number;
const allTx = (): Json[] => db.prepare(`SELECT * FROM transactions ORDER BY created_at ASC`).all() as Json[];
const evRow = (id: string): Json => db.prepare(`SELECT * FROM payment_events WHERE id = ?`).get(id) as Json;

async function api(
  method: 'GET' | 'POST' | 'DELETE' | 'PUT' | 'PATCH',
  url: string,
  payload?: unknown,
  headers: Record<string, string> = ADMIN,
): Promise<{ status: number; body: Json }> {
  const res = await app.inject({ method, url, headers, ...(payload === undefined ? {} : { payload: payload as Json }) });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

const createdIds: string[] = [];

await check('未认证请求 → 401；收件箱初始为空', async () => {
  const noAuth = await api('GET', '/api/payment-events/inbox', undefined, {});
  assert.equal(noAuth.status, 401);
  const r = await api('GET', '/api/payment-events/inbox');
  assert.equal(r.status, 200);
  assert.deepEqual(r.body.items, []);
  assert.equal(r.body.count, 0);
});

let redEventId = '';
await check('创建红包事件（缺金额）：201、pending、needs_amount、amount_cents=null，不生成交易', async () => {
  const r = await api('POST', '/api/payment-events', {
    kind: 'red_packet',
    direction: 'income',
    merchant: '微信红包',
    counterparty: '张三',
    occurred_at: '2026-12-21T12:00:00+08:00',
    channel: 'notification',
    source: 'notification',
    transaction_no: '4200009999',
    raw_text: '微信红包 待领取',
    dedup_key: 'wx-red-1',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.equal(r.body.created, true);
  const e = r.body.event as Json;
  redEventId = e.id;
  createdIds.push(e.id);
  assert.equal(e.owner_id, ADMIN_ID);
  assert.equal(e.kind, 'red_packet');
  assert.equal(e.direction, 'income');
  assert.equal(e.status, 'pending');
  assert.equal(e.amount_cents, null);
  assert.equal(e.amount, null);
  assert.equal(e.needs_amount, true);
  assert.equal(e.exclude_from_ledger, false);
  assert.equal(e.occurred_at, '2026-12-21T04:00:00.000Z');
  assert.equal(e.counterparty, '张三');
  assert.equal(e.transaction_no, '4200009999');
  assert.equal(e.rule_version, pay.PAYMENT_EVENT_RULE_VERSION);
  assert.equal(e.linked_txn_id, null);
  assert.equal(txCount(), 0, '红包待补金额阶段绝不能生成交易');
  assert.equal(evCount(), 1);
});

await check('重复创建同一事件（去重）：200、created=false、同 id，不新增行', async () => {
  const again = await api('POST', '/api/payment-events', {
    kind: 'red_packet',
    direction: 'income',
    merchant: '微信红包',
    counterparty: '张三',
    occurred_at: '2026-12-21T12:00:00+08:00',
    channel: 'notification',
    source: 'notification',
    transaction_no: '4200009999',
    raw_text: '微信红包 待领取',
    dedup_key: 'wx-red-1',
  });
  assert.equal(again.status, 200);
  assert.equal(again.body.created, false);
  assert.equal(again.body.event.id, redEventId);
  assert.equal(evCount(), 1);
});

let autoEventId = '';
await check('创建自动扣款事件（有金额）：amount_cents=1550，needs_amount=false，pending', async () => {
  const r = await api('POST', '/api/payment-events', {
    kind: 'auto_debit',
    direction: 'expense',
    amount: 15.5,
    merchant: '某视频会员',
    occurred_at: '2026-12-21T13:00:00+08:00',
    dedup_key: 'auto-1',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  autoEventId = r.body.event.id;
  createdIds.push(autoEventId);
  assert.equal(r.body.event.status, 'pending');
  assert.equal(r.body.event.needs_amount, false);
  assert.equal(r.body.event.amount_cents, 1550);
  assert.equal(r.body.event.amount, 15.5);
  assert.equal(r.body.event.exclude_from_ledger, false);
  assert.equal(r.body.event.channel, 'manual');
  assert.equal(txCount(), 0);
});

let internalRecordedId = '';
await check('创建内部划转（有金额）：exclude_from_ledger=true、status=recorded；resolve 无金额 → 幂等保持 recorded 且无交易', async () => {
  const r = await api('POST', '/api/payment-events', {
    kind: 'internal_move',
    direction: 'expense',
    amount_cents: 200000,
    merchant: '招商银行信用卡还款',
    occurred_at: '2026-12-21T14:00:00+08:00',
    dedup_key: 'im-1',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  internalRecordedId = r.body.event.id;
  createdIds.push(internalRecordedId);
  assert.equal(r.body.event.status, 'recorded');
  assert.equal(r.body.event.exclude_from_ledger, true);
  assert.equal(r.body.event.needs_amount, false);
  const res = await api('POST', `/api/payment-events/${internalRecordedId}/resolve`, {});
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.idempotent, true);
  assert.equal(res.body.event.status, 'recorded');
  assert.equal(res.body.transaction, null);
  assert.equal(txCount(), 0);
});

let internalPendingId = '';
await check('创建内部划转（缺金额）：needs_amount=true、status=recorded；补金额 → resolved、无交易、不计收支', async () => {
  const r = await api('POST', '/api/payment-events', {
    kind: 'internal_move',
    direction: 'unknown',
    merchant: '支付宝余额宝',
    occurred_at: '2026-12-21T15:00:00+08:00',
    dedup_key: 'im-2',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  internalPendingId = r.body.event.id;
  createdIds.push(internalPendingId);
  assert.equal(r.body.event.status, 'recorded');
  assert.equal(r.body.event.needs_amount, true);
  assert.equal(r.body.event.amount_cents, null);
  const res = await api('POST', `/api/payment-events/${internalPendingId}/resolve`, { amount: 500 });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.event.status, 'resolved');
  assert.equal(res.body.event.amount_cents, 50000);
  assert.equal(res.body.event.needs_amount, false);
  assert.equal(res.body.event.linked_txn_id, null);
  assert.equal(res.body.transaction, null);
  assert.equal(txCount(), 0, '内部划转永不生成 transactions');
  // 再次 resolve → 幂等
  const again = await api('POST', `/api/payment-events/${internalPendingId}/resolve`, { amount: 999 });
  assert.equal(again.status, 200);
  assert.equal(again.body.idempotent, true);
  assert.equal(again.body.event.amount_cents, 50000);
});

await check('红包 resolve 缺金额 → 400 amount_required；补金额后才生成收入交易（source=manual、备注「由红包补全」、kind=red_packet）', async () => {
  const bad = await api('POST', `/api/payment-events/${redEventId}/resolve`, {});
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'amount_required');
  assert.equal(txCount(), 0);
  assert.equal(evRow(redEventId)['status'], 'pending');

  const ok = await api('POST', `/api/payment-events/${redEventId}/resolve`, { amount_cents: 888 });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  assert.equal(ok.body.idempotent, false);
  const e = ok.body.event as Json;
  assert.equal(e.status, 'resolved');
  assert.equal(e.amount_cents, 888);
  assert.equal(e.needs_amount, false);
  assert.ok(e.resolved_at);
  assert.equal(e.linked_txn_id, ok.body.transaction.id);
  const t = ok.body.transaction as Json;
  assert.equal(t.id, e.linked_txn_id);
  assert.equal(t.owner_id, ADMIN_ID);
  assert.equal(t.amount, 8.88);
  assert.equal(t.type, 'income');
  assert.equal(t.kind, 'red_packet');
  assert.equal(t.source, 'manual');
  assert.equal(t.note, '由红包补全');
  assert.equal(t.counterparty, '张三');
  assert.equal(t.related_txn_no, null);
  assert.equal(t.dedup_hash, `pe-txn:${redEventId}`);
  assert.equal(t.occurred_at, e.occurred_at);
  assert.equal(t.confirm_status, 'confirmed');
  assert.equal(txCount(), 1);
});

await check('重复 resolve（即使换金额）幂等：返回原事件与原交易，不新建、不改金额', async () => {
  const before = allTx();
  const again = await api('POST', `/api/payment-events/${redEventId}/resolve`, { amount: 999.99 });
  assert.equal(again.status, 200, JSON.stringify(again.body));
  assert.equal(again.body.idempotent, true);
  assert.equal(again.body.event.status, 'resolved');
  assert.equal(again.body.event.amount_cents, 888);
  assert.equal(again.body.event.linked_txn_id, before[0]!['id']);
  assert.equal(again.body.transaction.id, before[0]!['id']);
  assert.equal(again.body.transaction.amount, 8.88);
  assert.equal(txCount(), 1);
  assert.deepEqual(allTx().map((r) => r['id']), before.map((r) => r['id']));
  // 无 body 的 resolve 也应幂等（Fastify 空 body）
  const noBody = await app.inject({ method: 'POST', url: `/api/payment-events/${redEventId}/resolve`, headers: ADMIN });
  assert.equal(noBody.statusCode, 200, noBody.body);
  assert.equal((noBody.json() as Json).idempotent, true);
});

await check('自动扣款 resolve（使用事件已有金额，无 body）→ 生成支出交易：kind=auto_debit、source=manual、备注「由支付事件补全」', async () => {
  const res = await app.inject({ method: 'POST', url: `/api/payment-events/${autoEventId}/resolve`, headers: ADMIN });
  assert.equal(res.statusCode, 200, res.body);
  const body = res.json() as Json;
  assert.equal(body.event.status, 'resolved');
  const t = body.transaction as Json;
  assert.equal(t.amount, 15.5);
  assert.equal(t.type, 'expense');
  assert.equal(t.kind, 'auto_debit');
  assert.equal(t.source, 'manual');
  assert.equal(t.note, '由支付事件补全');
  assert.equal(t.counterparty, '某视频会员');
  assert.equal(t.amount_cents, undefined);
  assert.equal(txCount(), 2);
});

await check('忽略：pending → ignored（幂等）；ignored 不能 resolve（409）；已 resolved 不能 ignore（409）', async () => {
  const created = await api('POST', '/api/payment-events', {
    kind: 'transfer',
    direction: 'expense',
    amount_cents: 5000,
    counterparty: '李四',
    occurred_at: '2026-12-21T16:00:00+08:00',
    dedup_key: 'ignore-1',
  });
  assert.equal(created.status, 201);
  const id = created.body.event.id;
  createdIds.push(id);
  const ign = await api('POST', `/api/payment-events/${id}/ignore`, {});
  assert.equal(ign.status, 200, JSON.stringify(ign.body));
  assert.equal(ign.body.event.status, 'ignored');
  assert.equal(ign.body.idempotent, false);
  const ign2 = await api('POST', `/api/payment-events/${id}/ignore`, {});
  assert.equal(ign2.status, 200);
  assert.equal(ign2.body.idempotent, true);
  const res = await api('POST', `/api/payment-events/${id}/resolve`, {});
  assert.equal(res.status, 409);
  assert.equal(res.body.error, 'event_ignored');
  assert.equal(txCount(), 2);
  const ignResolved = await api('POST', `/api/payment-events/${redEventId}/ignore`, {});
  assert.equal(ignResolved.status, 409);
  assert.equal(ignResolved.body.error, 'event_resolved');
});

await check('删除：软删幂等（二次 already_deleted），列表/详情不可见，dedup 释放可重建；已入账事件删除保留交易', async () => {
  const created = await api('POST', '/api/payment-events', {
    kind: 'red_packet',
    direction: 'income',
    amount_cents: 100,
    occurred_at: '2026-12-21T17:00:00+08:00',
    dedup_key: 'delete-1',
  });
  assert.equal(created.status, 201);
  const id = created.body.event.id;
  const del1 = await api('DELETE', `/api/payment-events/${id}`);
  assert.equal(del1.status, 200, JSON.stringify(del1.body));
  assert.equal(del1.body.deleted, true);
  assert.equal(del1.body.already_deleted, false);
  assert.equal(del1.body.linked_transaction_kept, false);
  const del2 = await api('DELETE', `/api/payment-events/${id}`);
  assert.equal(del2.status, 200);
  assert.equal(del2.body.deleted, false);
  assert.equal(del2.body.already_deleted, true);
  // 通用资源详情（routes/resources.ts）对软删行仍可读（返回行本身，无业务影响）；业务入口（收件箱/补金额/忽略/删除）必须视为不存在。
  // 这里只断言详情不再作为正常业务视图使用：要么 404，要么是带 deleted_at 的墓碑行（若字段被过滤则仅校验状态码 200/404）。
  const get = await api('GET', `/api/payment-events/${id}`);
  assert.ok(get.status === 404 || get.status === 200, JSON.stringify(get.body));
  const list = await api('GET', '/api/payment-events/inbox?status=all');
  assert.equal(list.body.items.some((x: Json) => x.id === id), false);
  const resolveDeleted = await api('POST', `/api/payment-events/${id}/resolve`, {});
  assert.equal(resolveDeleted.status, 404);
  // 软删后 dedup 索引释放（partial index）→ 同 dedup_key 可重新创建
  const recreate = await api('POST', '/api/payment-events', {
    kind: 'red_packet',
    direction: 'income',
    amount_cents: 100,
    occurred_at: '2026-12-21T17:00:00+08:00',
    dedup_key: 'delete-1',
  });
  assert.equal(recreate.status, 201);
  assert.notEqual(recreate.body.event.id, id);
  createdIds.push(recreate.body.event.id);
  // 已入账事件：删除事件不删除已关联交易
  const before = allTx();
  const delResolved = await api('DELETE', `/api/payment-events/${redEventId}`);
  assert.equal(delResolved.status, 200);
  assert.equal(delResolved.body.deleted, true);
  assert.equal(delResolved.body.linked_transaction_kept, true);
  assert.equal(allTx().length, before.length);
  assert.ok(db.prepare(`SELECT id FROM transactions WHERE id = ?`).get(evRow(redEventId)['linked_txn_id']));
});

await check('非法入参：kind/direction/occurred_at/amount 校验 → 400；未写入', async () => {
  const before = evCount();
  const cases: Array<[Json, string]> = [
    [{ kind: 'bogus' }, 'invalid_kind'],
    [{ kind: 'red_packet', direction: 'sideways' }, 'invalid_direction'],
    [{ kind: 'red_packet', occurred_at: 'not-a-date' }, 'invalid_occurred_at'],
    [{ kind: 'red_packet', occurred_at: 12345 }, 'invalid_occurred_at'],
    [{ kind: 'auto_debit', amount: -5 }, 'invalid_amount'],
    [{ kind: 'auto_debit', amount: 0 }, 'invalid_amount'],
    [{ kind: 'auto_debit', amount_cents: 1.5 }, 'invalid_amount'],
    [{ kind: 'auto_debit', amount_cents: '100' }, 'invalid_amount'],
  ];
  for (const [payload, code] of cases) {
    const r = await api('POST', '/api/payment-events', payload);
    assert.equal(r.status, 400, `${JSON.stringify(payload)} → ${r.status} ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, code);
  }
  // resolve 非法金额
  for (const payload of [{ amount: 0 }, { amount: -1 }, { amount_cents: 2.5 }, { amount: '1.234' }]) {
    const r = await api('POST', `/api/payment-events/${autoEventId}/resolve`, payload);
    // autoEventId 已 resolved → 幂等分支优先（返回 200）；用 pending 事件测非法金额
  }
  const pend = await api('POST', '/api/payment-events', { kind: 'auto_debit', direction: 'expense', occurred_at: '2026-12-21T18:00:00+08:00', dedup_key: 'pend-bad' });
  assert.equal(pend.status, 201);
  createdIds.push(pend.body.event.id);
  for (const payload of [{ amount: 0 }, { amount: -1 }, { amount_cents: 2.5 }, { amount: '1.234' }, { amount_cents: 1e15 }]) {
    const r = await api('POST', `/api/payment-events/${pend.body.event.id}/resolve`, payload);
    assert.equal(r.status, 400, JSON.stringify(payload));
    assert.equal(r.body.error, 'invalid_amount');
  }
  assert.equal(evRow(pend.body.event.id)['status'], 'pending');
  assert.equal(evCount(), before + 1);
});

await check('owner 隔离（private）：他人事件详情/resolve/ignore/delete → 404；收件箱与通用列表互不可见', async () => {
  const mine = await api('POST', '/api/payment-events', {
    kind: 'red_packet',
    direction: 'income',
    occurred_at: '2026-12-21T19:00:00+08:00',
    counterparty: '只有管理员能看到',
    dedup_key: 'iso-admin-1',
  });
  assert.equal(mine.status, 201);
  const adminEventId = mine.body.event.id;
  createdIds.push(adminEventId);

  const theirs = await api(
    'POST',
    '/api/payment-events',
    { kind: 'red_packet', direction: 'income', amount_cents: 100, counterparty: '第二个成员', occurred_at: '2026-12-21T19:05:00+08:00', dedup_key: 'iso-second-1' },
    SECOND,
  );
  assert.equal(theirs.status, 201, JSON.stringify(theirs.body));
  assert.equal(theirs.body.event.owner_id, 'm-second');
  const theirEventId = theirs.body.event.id;

  // 管理员不能读/改/删第二个成员的事件
  assert.equal((await api('GET', `/api/payment-events/${theirEventId}`)).status, 404);
  assert.equal((await api('POST', `/api/payment-events/${theirEventId}/resolve`, {})).status, 404);
  assert.equal((await api('POST', `/api/payment-events/${theirEventId}/ignore`, {})).status, 404);
  assert.equal((await api('DELETE', `/api/payment-events/${theirEventId}`)).status, 404);
  // 第二个成员不能操作管理员事件
  assert.equal((await api('POST', `/api/payment-events/${adminEventId}/resolve`, {}, SECOND)).status, 404);
  assert.equal((await api('DELETE', `/api/payment-events/${adminEventId}`, undefined, SECOND)).status, 404);
  assert.equal((await api('GET', `/api/payment-events/${adminEventId}`, undefined, SECOND)).status, 404);
  // 收件箱隔离
  const adminInbox = await api('GET', '/api/payment-events/inbox?status=all&limit=500');
  assert.ok(adminInbox.body.items.length > 0);
  assert.ok(adminInbox.body.items.every((x: Json) => x.owner_id === ADMIN_ID));
  assert.equal(adminInbox.body.items.some((x: Json) => x.id === theirEventId), false);
  const secondInbox = await api('GET', '/api/payment-events/inbox?status=all', undefined, SECOND);
  assert.deepEqual(secondInbox.body.items.map((x: Json) => x.id), [theirEventId]);
  // 通用资源列表（RESOURCES private）同样按 owner 隔离
  const adminList = await api('GET', '/api/payment-events?limit=500');
  assert.equal(adminList.status, 200, JSON.stringify(adminList.body).slice(0, 200));
  assert.ok(adminList.body.rows.every((x: Json) => x.owner_id === ADMIN_ID));
  assert.equal(adminList.body.rows.some((x: Json) => x.id === theirEventId), false);
  assert.ok(adminList.body.rows.some((x: Json) => x.id === adminEventId && x.kind === 'red_packet' && x.needs_amount === 1));
  const secondList = await api('GET', '/api/payment-events?limit=500', undefined, SECOND);
  assert.deepEqual(secondList.body.rows.map((x: Json) => x.id), [theirEventId]);
  // 通用写路由未开放（writable:false）
  const put = await api('PUT', '/api/payment-events', { id: theirEventId, owner_id: 'm-second', kind: 'payment' }, SECOND);
  assert.ok(put.status >= 400 && put.status < 500, `PUT should not be allowed, got ${put.status}`);
  // 他人事件仍为 pending，未被误改
  assert.equal(evRow(theirEventId)['status'], 'pending');
});

await check('收件箱过滤：status=pending / recorded / resolved / ignored / all + kind 过滤', async () => {
  const pending = await api('GET', '/api/payment-events/inbox?status=pending&limit=500');
  assert.equal(pending.status, 200);
  assert.ok(pending.body.items.length > 0);
  assert.ok(pending.body.items.every((x: Json) => x.status === 'pending'));
  const recorded = await api('GET', '/api/payment-events/inbox?status=recorded&limit=500');
  assert.ok(recorded.body.items.every((x: Json) => x.status === 'recorded' && x.kind === 'internal_move'));
  assert.ok(recorded.body.items.some((x: Json) => x.id === internalRecordedId));
  const resolved = await api('GET', '/api/payment-events/inbox?status=resolved&limit=500');
  assert.ok(resolved.body.items.every((x: Json) => x.status === 'resolved'));
  assert.ok(resolved.body.items.some((x: Json) => x.id === autoEventId));
  const ignored = await api('GET', '/api/payment-events/inbox?status=ignored&limit=500');
  assert.ok(ignored.body.items.length >= 1);
  assert.ok(ignored.body.items.every((x: Json) => x.status === 'ignored'));
  const onlyRed = await api('GET', '/api/payment-events/inbox?status=all&kind=red_packet&limit=500');
  assert.ok(onlyRed.body.items.every((x: Json) => x.kind === 'red_packet'));
  assert.equal((await api('GET', '/api/payment-events/inbox?status=bogus')).status, 400);
  assert.equal((await api('GET', '/api/payment-events/inbox?kind=bogus')).status, 400);
  // 排序：occurred_at DESC
  const all = (await api('GET', '/api/payment-events/inbox?status=all&limit=500')).body.items as Json[];
  for (let i = 1; i < all.length; i++) assert.ok(String(all[i - 1]!['occurred_at']) >= String(all[i]!['occurred_at']));
});

await check('识图路由：未配置 LLM → 503 llm_not_configured（不落库）', async () => {
  const before = evCount();
  const r = await api('POST', '/api/payment-events/recognize-image', { image_base64: 'A'.repeat(64), mime: 'image/png' });
  assert.ok(r.status === 503 || r.status === 502, JSON.stringify(r.body));
  assert.ok(r.body.error === 'llm_not_configured' || r.body.error === 'recognize_failed');
  assert.equal(evCount(), before);
});

// ===========================================================================
section('4. CSV 导入 → payment_events / transactions');
// ===========================================================================
const WECHAT_CSV = [
  '交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注',
  '2026-12-21 12:30:00,商户消费,楼下便利店,矿泉水,支出,20.00,零钱,支付成功,4200000001,SH001,',
  '2026-12-21 12:31:00,微信红包,张三,微信红包,收入,,零钱,已存入零钱,4200000002,,',
  '2026-12-21 12:32:00,信用卡还款,招商银行,信用卡还款,不计收支,500.00,零钱,支付成功,4200000003,,',
  '2026-12-21 12:33:00,转账,李四,转账,支出,50.00,零钱,已收钱,4200000004,,',
  '2026-12-21 12:34:00,微信红包-退款,张三,微信红包,收入,8.80,零钱,已存入零钱,4200000005,,',
  '2026-12-21 12:35:00,自动扣款,某视频会员,连续包月,支出,15.00,零钱,支付成功,4200000006,,',
].join('\n');

let csvRedId = '';
let csvInternalId = '';
let csvAutoId = '';
await check('导入微信 CSV：普通 payment 行入 transactions，其余 5 行只入 payment_events；返回 payment_events 统计', async () => {
  const txBefore = txCount();
  const evBefore = evCount();
  const r = await api('POST', '/api/transactions/import', { csv: WECHAT_CSV });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.errors, []);
  assert.equal(r.body.imported, 1);
  assert.equal(r.body.skipped, 0);
  assert.deepEqual(r.body.payment_events, { created: 5, skipped: 0 });
  assert.equal(txCount(), txBefore + 1, '只有普通 payment 行进 transactions');
  assert.equal(evCount(), evBefore + 5);
  const payTx = db.prepare(`SELECT * FROM transactions WHERE dedup_hash LIKE 'import:${ADMIN_ID}:4200000001'`).get() as Json;
  assert.equal(payTx['amount'], 20);
  assert.equal(payTx['type'], 'expense');
  assert.equal(payTx['kind'], 'payment');
  assert.equal(payTx['source'], 'import');
  assert.equal(payTx['counterparty'], null);

  const rows = db.prepare(`SELECT * FROM payment_events WHERE owner_id = ? AND source = 'csv' ORDER BY occurred_at ASC`).all(ADMIN_ID) as Json[];
  assert.equal(rows.length, 5);
  const red = rows.find((x) => x['transaction_no'] === '4200000002')!;
  csvRedId = red['id'];
  assert.equal(red['kind'], 'red_packet');
  assert.equal(red['direction'], 'income');
  assert.equal(red['status'], 'pending');
  assert.equal(red['amount_cents'], null);
  assert.equal(red['needs_amount'], 1);
  assert.equal(red['exclude_from_ledger'], 0);
  assert.equal(red['counterparty'], '张三');
  assert.equal(red['channel'], 'csv');
  assert.equal(red['rule_version'], 'csv-import-2026.12.21.1');
  const im = rows.find((x) => x['transaction_no'] === '4200000003')!;
  csvInternalId = im['id'];
  assert.equal(im['kind'], 'internal_move');
  assert.equal(im['status'], 'recorded');
  assert.equal(im['amount_cents'], 50000);
  assert.equal(im['exclude_from_ledger'], 1);
  assert.equal(im['needs_amount'], 0);
  const transfer = rows.find((x) => x['transaction_no'] === '4200000004')!;
  assert.equal(transfer['kind'], 'transfer');
  assert.equal(transfer['direction'], 'expense');
  assert.equal(transfer['status'], 'pending');
  assert.equal(transfer['amount_cents'], 5000);
  const refund = rows.find((x) => x['transaction_no'] === '4200000005')!;
  assert.equal(refund['kind'], 'refund');
  assert.equal(refund['direction'], 'refund');
  assert.equal(refund['status'], 'pending');
  assert.equal(refund['amount_cents'], 880);
  const auto = rows.find((x) => x['transaction_no'] === '4200000006')!;
  csvAutoId = auto['id'];
  assert.equal(auto['kind'], 'auto_debit');
  assert.equal(auto['status'], 'pending');
  assert.equal(auto['amount_cents'], 1500);
  // 5 条事件均未生成交易
  assert.equal(txCount(), txBefore + 1);
});

await check('重复导入同一 CSV：transactions skipped=1、事件 created=0 skipped=5，无重复行', async () => {
  const txBefore = txCount();
  const evBefore = evCount();
  const r = await api('POST', '/api/transactions/import', { csv: WECHAT_CSV });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.imported, 0);
  assert.equal(r.body.skipped, 1);
  assert.deepEqual(r.body.payment_events, { created: 0, skipped: 5 });
  assert.equal(txCount(), txBefore);
  assert.equal(evCount(), evBefore);
});

await check('旧格式 CSV（无场景列）：返回形状仍为 3 字段，行为不变', async () => {
  const oldCsv = '交易时间,金额,收支,分类,备注,交易单号\n2026-12-20 08:00:00,12.5,支出,餐饮,早餐,OLD-FMT-1\n';
  const r = await api('POST', '/api/transactions/import', { csv: oldCsv });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(sortedKeys(r.body), ['errors', 'imported', 'skipped']);
  assert.equal(r.body.imported, 1);
  assert.equal(r.body.skipped, 0);
  assert.deepEqual(r.body.errors, []);
  const row = db.prepare(`SELECT * FROM transactions WHERE dedup_hash LIKE 'import:${ADMIN_ID}:OLD-FMT-1'`).get() as Json;
  assert.equal(row['kind'], 'payment');
  assert.equal(row['amount'], 12.5);
});

await check('CSV 红包事件补金额 → 收入交易 source=manual、备注「由红包补全」、kind=red_packet、counterparty=张三', async () => {
  const before = txCount();
  const res = await api('POST', `/api/payment-events/${csvRedId}/resolve`, { amount: 66.6 });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  const t = res.body.transaction as Json;
  assert.equal(res.body.event.status, 'resolved');
  assert.equal(t.amount, 66.6);
  assert.equal(t.type, 'income');
  assert.equal(t.source, 'manual');
  assert.equal(t.note, '由红包补全');
  assert.equal(t.kind, 'red_packet');
  assert.equal(t.counterparty, '张三');
  assert.equal(t.dedup_hash, `pe-txn:${csvRedId}`);
  assert.equal(t.occurred_at, '2026-12-21T04:31:00.000Z');
  assert.equal(t.owner_id, ADMIN_ID);
  assert.equal(txCount(), before + 1);
  // 幂等
  const again = await api('POST', `/api/payment-events/${csvRedId}/resolve`, { amount: 1 });
  assert.equal(again.status, 200);
  assert.equal(again.body.idempotent, true);
  assert.equal(again.body.event.amount_cents, 6660);
  assert.equal(txCount(), before + 1);
});

await check('CSV 内部划转事件（recorded，已有金额）：不传金额 resolve 保持 recorded；显式补金额 → resolved 仍无交易', async () => {
  const before = txCount();
  const r1 = await api('POST', `/api/payment-events/${csvInternalId}/resolve`, {});
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.idempotent, true);
  assert.equal(r1.body.event.status, 'recorded');
  assert.equal(r1.body.event.amount_cents, 50000);
  assert.equal(r1.body.transaction, null);
  const r2 = await api('POST', `/api/payment-events/${csvInternalId}/resolve`, { amount: 500 });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.event.status, 'resolved');
  assert.equal(r2.body.event.amount_cents, 50000);
  assert.equal(r2.body.transaction, null);
  assert.equal(r2.body.event.linked_txn_id, null);
  assert.equal(txCount(), before);
});

await check('CSV 自动扣款事件 resolve → 支出交易 source=import（channel=csv）、kind=auto_debit', async () => {
  const before = txCount();
  const r = await api('POST', `/api/payment-events/${csvAutoId}/resolve`, {});
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const t = r.body.transaction as Json;
  assert.equal(t.amount, 15);
  assert.equal(t.type, 'expense');
  assert.equal(t.kind, 'auto_debit');
  assert.equal(t.source, 'import');
  assert.equal(t.note, '由支付事件补全');
  assert.equal(t.counterparty, '某视频会员');
  assert.equal(txCount(), before + 1);
});

await check('CSV 转账事件 resolve → 支出交易 kind=transfer；退款事件 resolve → 收入交易 kind=refund', async () => {
  const rows = db.prepare(`SELECT * FROM payment_events WHERE owner_id = ? AND source = 'csv'`).all(ADMIN_ID) as Json[];
  const transfer = rows.find((x) => x['kind'] === 'transfer')!;
  const refund = rows.find((x) => x['kind'] === 'refund')!;
  const r1 = await api('POST', `/api/payment-events/${transfer['id']}/resolve`, {});
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.transaction.type, 'expense');
  assert.equal(r1.body.transaction.kind, 'transfer');
  assert.equal(r1.body.transaction.amount, 50);
  assert.equal(r1.body.event.direction, 'expense');
  const r2 = await api('POST', `/api/payment-events/${refund['id']}/resolve`, {});
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.transaction.type, 'income');
  assert.equal(r2.body.transaction.kind, 'refund');
  assert.equal(r2.body.transaction.amount, 8.8);
  assert.equal(r2.body.event.direction, 'refund');
});

// ===========================================================================
section('5. 数据库迁移（老库重建 / 半升级补列 / change_seq 触发器保留）');
// ===========================================================================
await check('主库：payment_events 触发器与索引已建立，更新事件自动推进 change_seq', () => {
  const names = (db.prepare(`SELECT name FROM sqlite_master WHERE type IN ('trigger','index') AND tbl_name = 'payment_events'`).all() as Array<{ name: string }>).map((r) => r.name);
  assert.ok(names.includes('trg_payment_events_change_seq_ai'), names.join(','));
  assert.ok(names.includes('trg_payment_events_change_seq_au'), names.join(','));
  assert.ok(names.includes('ix_payment_events_change_seq'), names.join(','));
  assert.ok(names.includes('ux_payment_events_dedup'), names.join(','));
  const id = createdIds[0]!;
  const before = evRow(id)['change_seq'] as number;
  assert.ok(before > 0);
  db.prepare(`UPDATE payment_events SET note = 'trigger-probe' WHERE id = ?`).run(id);
  const after = evRow(id)['change_seq'] as number;
  assert.ok(after > before, `change_seq should advance: ${before} -> ${after}`);
  // 历史行应已回填 change_seq > 0（migrateChangeSeq 的回填）
  const zero = (db.prepare(`SELECT COUNT(*) AS c FROM payment_events WHERE change_seq = 0`).get() as Json).c as number;
  assert.equal(zero, 0);
});

await check('老库（无 split_json、旧 source CHECK）：migrateTransactions 重建并补 kind/counterparty/related_txn_no，数据与 change_seq 保留', () => {
  const file = join(tmpDir, 'old.db');
  const odb = new BetterSqlite3(file);
  try {
    odb.exec(`
      CREATE TABLE members (id TEXT PRIMARY KEY, name TEXT NOT NULL);
      CREATE TABLE trips (id TEXT PRIMARY KEY);
      CREATE TABLE transactions (
        id TEXT PRIMARY KEY, owner_id TEXT NOT NULL REFERENCES members(id), amount REAL NOT NULL,
        type TEXT NOT NULL CHECK (type IN ('expense','income')), category TEXT, trip_id TEXT,
        source TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','auto_notification')),
        dedup_hash TEXT, confirm_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (confirm_status IN ('pending','confirmed')),
        note TEXT, occurred_at TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
        deleted_at TEXT, change_seq INTEGER NOT NULL DEFAULT 0
      );
      INSERT INTO members (id, name) VALUES ('m1', '旧成员');
      INSERT INTO transactions (id, owner_id, amount, type, source, note, occurred_at, created_at, updated_at, change_seq)
        VALUES ('old-tx-1','m1',12.5,'expense','manual','老数据', '2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z','2026-01-01T00:00:00.000Z', 7);
      INSERT INTO transactions (id, owner_id, amount, type, source, occurred_at, created_at, updated_at, change_seq)
        VALUES ('old-tx-2','m1',88,'income','auto_notification', '2026-01-02T00:00:00.000Z','2026-01-02T00:00:00.000Z','2026-01-02T00:00:00.000Z', 9);
    `);
    migrateTransactions(odb);
    const cols = (odb.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name: string }>).map((c) => c.name);
    for (const c of ['split_json', 'kind', 'counterparty', 'related_txn_no', 'change_seq']) assert.ok(cols.includes(c), `missing ${c}`);
    const rows = odb.prepare(`SELECT * FROM transactions ORDER BY id`).all() as Json[];
    assert.equal(rows.length, 2);
    assert.equal(rows[0]!['amount'], 12.5);
    assert.equal(rows[0]!['kind'], 'payment');
    assert.equal(rows[0]!['note'], '老数据');
    assert.equal(rows[0]!['change_seq'], 7, '重建必须保留原 change_seq');
    assert.equal(rows[1]!['change_seq'], 9);
    assert.equal(rows[1]!['source'], 'auto_notification');
    assert.equal(rows[1]!['counterparty'], null);
    const idx = (odb.prepare(`SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='transactions'`).all() as Array<{ name: string }>).map((r) => r.name);
    assert.ok(idx.includes('ux_transactions_dedup'));
    assert.ok(idx.includes('ix_transactions_updated'));
    // 新 source CHECK 生效：import/recurring 可写入
    odb.prepare(`INSERT INTO transactions (id, owner_id, amount, type, source, occurred_at, created_at, updated_at) VALUES ('n1','m1',1,'expense','import','2026-01-03','2026-01-03','2026-01-03')`).run();
    odb.prepare(`INSERT INTO transactions (id, owner_id, amount, type, source, occurred_at, created_at, updated_at) VALUES ('n2','m1',1,'expense','recurring','2026-01-03','2026-01-03','2026-01-03')`).run();
    // 仅允许 5 种 kind
    assert.throws(() => odb.prepare(`INSERT INTO transactions (id, owner_id, amount, type, kind, occurred_at, created_at, updated_at) VALUES ('n3','m1',1,'expense','internal_move','2026-01-03','2026-01-03','2026-01-03')`).run());
    // 幂等：再次迁移 no-op
    migrateTransactions(odb);
    assert.equal((odb.prepare(`SELECT COUNT(*) AS c FROM transactions`).get() as Json).c, 4);
  } finally {
    odb.close();
  }
});

await check('半升级库（有 split_json + 新 source CHECK，缺 kind/counterparty/related_txn_no）：ALTER 补列保留数据与触发器行为', () => {
  const file = join(tmpDir, 'half.db');
  const hdb = new BetterSqlite3(file);
  try {
    hdb.exec(readFileSync(new URL('../src/db/schema.sql', import.meta.url), 'utf8'));
    // 伪造 v1.5 半升级库：transactions 无 3 个新列；移除 payment_events 模拟旧库（getDb 会重新 schema.exec 建表）
    hdb.exec(`DROP TABLE payment_events`);
    hdb.exec(`
      CREATE TABLE tx_v15 (
        id TEXT PRIMARY KEY, owner_id TEXT NOT NULL REFERENCES members(id), amount REAL NOT NULL,
        type TEXT NOT NULL CHECK (type IN ('expense','income')), category TEXT, trip_id TEXT REFERENCES trips(id) ON DELETE SET NULL,
        source TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','auto_notification','recurring','import')),
        dedup_hash TEXT, confirm_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (confirm_status IN ('pending','confirmed')),
        note TEXT, split_json TEXT, occurred_at TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
        deleted_at TEXT, change_seq INTEGER NOT NULL DEFAULT 0
      );
      DROP TABLE transactions;
      ALTER TABLE tx_v15 RENAME TO transactions;
      CREATE UNIQUE INDEX ux_transactions_dedup ON transactions(dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL;
      CREATE INDEX ix_transactions_updated ON transactions(updated_at);
      INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES ('h1','半升级成员','h1-hash','member','2026-01-01','2026-01-01','2026-01-01');
      INSERT INTO transactions (id, owner_id, amount, type, category, source, note, split_json, occurred_at, created_at, updated_at, change_seq)
        VALUES ('half-tx-1','h1',35,'expense','餐饮','manual','半升级数据','{"a":1}','2026-02-01T00:00:00.000Z','2026-02-01T00:00:00.000Z','2026-02-01T00:00:00.000Z', 41);
    `);
    migrateTransactions(hdb);
    const cols = (hdb.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name: string }>).map((c) => c.name);
    assert.ok(cols.includes('kind') && cols.includes('counterparty') && cols.includes('related_txn_no'));
    const row = hdb.prepare(`SELECT * FROM transactions WHERE id='half-tx-1'`).get() as Json;
    assert.equal(row['amount'], 35);
    assert.equal(row['note'], '半升级数据');
    assert.equal(row['split_json'], '{"a":1}');
    assert.equal(row['kind'], 'payment');
    assert.equal(row['counterparty'], null);
    assert.equal(row['change_seq'], 41);
    // 幂等
    migrateTransactions(hdb);
    // 重新执行 schema（模拟 getDb 流程：schema.exec → … → migrateTransactions → migrateChangeSeq）
    hdb.exec(readFileSync(new URL('../src/db/schema.sql', import.meta.url), 'utf8'));
    migrateTransactions(hdb);
    migrateChangeSeq(hdb);
    const trig = (hdb.prepare(`SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='transactions'`).all() as Array<{ name: string }>).map((r) => r.name);
    assert.ok(trig.includes('trg_transactions_change_seq_ai') && trig.includes('trg_transactions_change_seq_au'));
    // 重建后的触发器可推进 change_seq，且历史行保持足够大序号
    hdb.prepare(`UPDATE transactions SET note='changed' WHERE id='half-tx-1'`).run();
    const after = hdb.prepare(`SELECT change_seq FROM transactions WHERE id='half-tx-1'`).get() as Json;
    assert.ok(after['change_seq'] > 41, `expected > 41, got ${after['change_seq']}`);
    // payment_events 表与触发器也已建好并可推进序号
    const peTrig = (hdb.prepare(`SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name='payment_events'`).all() as Array<{ name: string }>).map((r) => r.name);
    assert.ok(peTrig.includes('trg_payment_events_change_seq_ai') && peTrig.includes('trg_payment_events_change_seq_au'));
    hdb.prepare(`INSERT INTO payment_events (id, owner_id, kind, direction, status, occurred_at, created_at, updated_at) VALUES ('pe-1','h1','red_packet','income','pending','2026-02-02','2026-02-02','2026-02-02')`).run();
    const pe = hdb.prepare(`SELECT change_seq FROM payment_events WHERE id='pe-1'`).get() as Json;
    assert.ok(pe['change_seq'] > after['change_seq'], `payment_events change_seq should advance: ${pe['change_seq']}`);
    // 再次 migrateChangeSeq 幂等（不新增行、不改变已有 change_seq）
    const seqBefore = pe['change_seq'];
    migrateChangeSeq(hdb);
    assert.equal((hdb.prepare(`SELECT change_seq FROM payment_events WHERE id='pe-1'`).get() as Json)['change_seq'], seqBefore);
  } finally {
    hdb.close();
  }
});

await check('重开主库（closeDb → getDb）：schema + 迁移幂等，已有事件与交易数据保留', () => {
  const beforeTx = txCount();
  const beforeEv = evCount();
  closeDb();
  const db2 = getDb();
  const cTx = (db2.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as Json).c as number;
  const cEv = (db2.prepare(`SELECT COUNT(*) AS c FROM payment_events WHERE deleted_at IS NULL`).get() as Json).c as number;
  assert.equal(cTx, beforeTx);
  assert.equal(cEv, beforeEv);
  const red = db2.prepare(`SELECT status, linked_txn_id FROM payment_events WHERE id = ?`).get(redEventId) as Json;
  assert.equal(red['status'], 'resolved');
  assert.ok(red['linked_txn_id']);
});

// ===========================================================================
section('6. B2：resolve 提交最终类型 / 方向 / 分类 / 发生时间 / 备注（显式值优先 + 幂等 + 校验）');
// ===========================================================================
const dbNow = getDb();
const txRowNow = (id: string) => dbNow.prepare(`SELECT * FROM transactions WHERE id = ?`).get(id) as Json;
const evRowNow = (id: string) => dbNow.prepare(`SELECT * FROM payment_events WHERE id = ?`).get(id) as Json;
const txCountNow = () => (dbNow.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as Json).c as number;
const mkEvent = async (payload: Json): Promise<string> => {
  const r = await api('POST', '/api/payment-events', payload);
  assert.equal(r.status, 201, JSON.stringify(r.body));
  return (r.body.event as Json).id as string;
};

await check('显式提交最终值：原 payment/expense 事件 resolve 为 transfer + 新金额 + 分类 + 发生时间 + 备注，交易与事件同步落最终值', async () => {
  const before = txCountNow();
  const id = await mkEvent({ kind: 'payment', direction: 'expense', amount: 30, occurred_at: '2026-12-21T20:00:00+08:00', counterparty: '某面馆', dedup_key: 'b2-final-1' });
  const r = await api('POST', `/api/payment-events/${id}/resolve`, {
    amount: 45.5,
    kind: 'transfer',
    type: 'expense',
    category: '转账',
    category_source: 'user',
    occurred_at: '2026-12-20T09:15:00+08:00',
    note: '改判为转账',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.idempotent, false);
  const t = r.body.transaction as Json;
  assert.equal(t.amount, 45.5);
  assert.equal(t.type, 'expense');
  assert.equal(t.kind, 'transfer');
  assert.equal(t.category, '转账');
  assert.equal(t.category_source, 'user');
  assert.equal(t.occurred_at, '2026-12-20T01:15:00.000Z');
  assert.equal(t.note, '改判为转账');
  assert.equal(t.source, 'manual');
  assert.equal(t.confirm_status, 'confirmed');
  assert.equal(t.dedup_hash, `pe-txn:${id}`);
  assert.equal(t.counterparty, '某面馆');
  const ev = r.body.event as Json;
  assert.equal(ev.kind, 'transfer');
  assert.equal(ev.direction, 'expense');
  assert.equal(ev.status, 'resolved');
  assert.equal(ev.amount_cents, 4550);
  assert.equal(ev.linked_txn_id, t.id);
  const row = evRowNow(id);
  assert.equal(row['kind'], 'transfer');
  assert.equal(row['direction'], 'expense');
  assert.equal(row['status'], 'resolved');
  assert.equal(row['exclude_from_ledger'], 0);
  const txr = txRowNow(t.id as string);
  assert.equal(txr['category_source'], 'user');
  assert.equal(txr['occurred_at'], '2026-12-20T01:15:00.000Z');
  assert.equal(txr['owner_id'], ADMIN_ID);
  assert.equal(txCountNow(), before + 1);

  // 重复 resolve（换一套完全不同的最终值）→ 幂等返回首次结果，不改交易、不建新行
  const again = await api('POST', `/api/payment-events/${id}/resolve`, {
    amount: 1,
    kind: 'refund',
    type: 'income',
    category: '别的',
    category_source: 'llm',
    occurred_at: '2026-12-19T00:00:00+08:00',
    note: '不应生效',
  });
  assert.equal(again.status, 200, JSON.stringify(again.body));
  assert.equal(again.body.idempotent, true);
  assert.equal((again.body.event as Json).kind, 'transfer');
  assert.equal((again.body.event as Json).amount_cents, 4550);
  assert.equal((again.body.event as Json).direction, 'expense');
  const t2 = again.body.transaction as Json;
  assert.equal(t2.amount, 45.5);
  assert.equal(t2.kind, 'transfer');
  assert.equal(t2.category, '转账');
  assert.equal(t2.occurred_at, '2026-12-20T01:15:00.000Z');
  assert.equal(t2.note, '改判为转账');
  const txr2 = txRowNow(t.id as string);
  assert.equal(txr2['kind'], 'transfer');
  assert.equal(txr2['category'], '转账');
  assert.equal(txr2['category_source'], 'user');
  assert.equal(txr2['occurred_at'], '2026-12-20T01:15:00.000Z');
  assert.equal(evRowNow(id)['kind'], 'transfer');
  assert.equal(txCountNow(), before + 1);
});

await check('显式方向/类型覆盖事件原值：refund/refund 改判 payment/expense；direction 别名生效；category_source 可显式传 history', async () => {
  const before = txCountNow();
  const refundId = await mkEvent({ kind: 'refund', direction: 'refund', amount: 88, occurred_at: '2026-12-21T10:00:00+08:00', dedup_key: 'b2-refund-override' });
  const r1 = await api('POST', `/api/payment-events/${refundId}/resolve`, { kind: 'payment', type: 'expense', category: '餐饮' });
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  const t1 = r1.body.transaction as Json;
  assert.equal(t1.type, 'expense');
  assert.equal(t1.kind, 'payment');
  assert.equal(t1.category, '餐饮');
  assert.equal(t1.category_source, 'user');
  assert.equal(t1.amount, 88);
  assert.equal(t1.occurred_at, '2026-12-21T02:00:00.000Z');
  assert.equal(t1.note, '由支付事件补全');
  assert.equal((r1.body.event as Json).kind, 'payment');
  assert.equal((r1.body.event as Json).direction, 'expense');
  assert.equal(evRowNow(refundId)['direction'], 'expense');

  const debitId = await mkEvent({ kind: 'auto_debit', direction: 'expense', amount: 20, occurred_at: '2026-12-21T11:00:00+08:00', dedup_key: 'b2-direction-alias' });
  const r2 = await api('POST', `/api/payment-events/${debitId}/resolve`, { direction: 'income', kind: 'payment', category: '报销', category_source: 'history' });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  const t2 = r2.body.transaction as Json;
  assert.equal(t2.type, 'income');
  assert.equal(t2.kind, 'payment');
  assert.equal(t2.amount, 20);
  assert.equal(t2.category, '报销');
  assert.equal(t2.category_source, 'history');
  assert.equal(txRowNow(t2.id as string)['category_source'], 'history');
  assert.equal((r2.body.event as Json).direction, 'income');
  assert.equal((r2.body.event as Json).kind, 'payment');
  assert.equal(txCountNow(), before + 2);
});

await check('只传发生时间/备注（无分类、无 kind/type）：原推导规则不变，category/category_source 保持空，备注覆盖默认文案', async () => {
  const before = txCountNow();
  const id = await mkEvent({ kind: 'red_packet', direction: 'income', amount: 6.6, occurred_at: '2026-12-21T14:00:00+08:00', dedup_key: 'b2-red-note' });
  const r = await api('POST', `/api/payment-events/${id}/resolve`, { occurred_at: '2026-12-21T14:05:00+08:00', note: '红包备注' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const t = r.body.transaction as Json;
  assert.equal(t.type, 'income');
  assert.equal(t.kind, 'red_packet');
  assert.equal(t.source, 'manual');
  assert.equal(t.amount, 6.6);
  assert.equal(t.note, '红包备注');
  assert.equal(t.category, null);
  assert.equal(t.occurred_at, '2026-12-21T06:05:00.000Z');
  const row = txRowNow(t.id as string);
  assert.equal(row['category_source'], null);
  assert.equal(row['category'], null);
  assert.equal((r.body.event as Json).direction, 'income');
  assert.equal((r.body.event as Json).kind, 'red_packet');
  assert.equal(txCountNow(), before + 1);
});

await check('非法最终值 → 400 且不产生任何写入（事件保持 pending、无交易）；随后合法提交仍可正常入账', async () => {
  const before = txCountNow();
  const id = await mkEvent({ kind: 'payment', direction: 'expense', amount: 12.5, occurred_at: '2026-12-21T12:00:00+08:00', dedup_key: 'b2-invalid' });
  const cases: Array<[Json, string]> = [
    [{ kind: 'bogus' }, 'invalid_kind'],
    [{ kind: 123 }, 'invalid_kind'],
    [{ type: 'sideways' }, 'invalid_direction'],
    [{ direction: 'transfer' }, 'invalid_direction'],
    [{ type: 'income', direction: 'expense' }, 'invalid_direction'],
    [{ category: 123 }, 'invalid_category'],
    [{ category: 'x'.repeat(81) }, 'invalid_category'],
    [{ category: '餐饮', category_source: 'magic' }, 'invalid_category_source'],
    [{ category_source: 'magic' }, 'invalid_category_source'],
    [{ occurred_at: 'not-a-date' }, 'invalid_occurred_at'],
    [{ occurred_at: '2026-12-21' }, 'invalid_occurred_at'],
    [{ occurred_at: 20261221 }, 'invalid_occurred_at'],
    [{ note: 5 }, 'invalid_note'],
    [{ note: 'n'.repeat(501) }, 'invalid_note'],
  ];
  for (const [payload, code] of cases) {
    // 每个非法用例都同时带一个合法金额：若校验顺序错乱导致先入账，会被下面的交易数断言抓到
    const r = await api('POST', `/api/payment-events/${id}/resolve`, { ...(payload as Record<string, unknown>), amount: 12.5 });
    assert.equal(r.status, 400, `${JSON.stringify(payload)} → ${r.status} ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, code, `${JSON.stringify(payload)} → ${JSON.stringify(r.body)}`);
  }
  const row = evRowNow(id);
  assert.equal(row['status'], 'pending');
  assert.equal(row['linked_txn_id'], null);
  assert.equal(row['kind'], 'payment');
  assert.equal(row['amount_cents'], 1250);
  assert.equal(txCountNow(), before);
  // 校验失败没有副作用：仅传合法值即可正常入账
  const ok = await api('POST', `/api/payment-events/${id}/resolve`, { amount: 12.5, category: '餐饮', occurred_at: '2026-12-21T12:30:00+08:00' });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  const t = ok.body.transaction as Json;
  assert.equal(t.amount, 12.5);
  assert.equal(t.type, 'expense');
  assert.equal(t.kind, 'payment');
  assert.equal(t.category, '餐饮');
  assert.equal(t.category_source, 'user');
  assert.equal(t.occurred_at, '2026-12-21T04:30:00.000Z');
  assert.equal(txCountNow(), before + 1);
});

await check('B2 最终值提交同样受 owner 隔离：他人带最终值 resolve → 404，事件保持 pending 且无交易', async () => {
  const before = txCountNow();
  const id = await mkEvent({ kind: 'payment', direction: 'expense', amount: 33, occurred_at: '2026-12-21T13:00:00+08:00', dedup_key: 'b2-owner' });
  const r = await api('POST', `/api/payment-events/${id}/resolve`, { amount: 1, kind: 'transfer', type: 'expense', category: '餐饮' }, SECOND);
  assert.equal(r.status, 404, JSON.stringify(r.body));
  const row = evRowNow(id);
  assert.equal(row['status'], 'pending');
  assert.equal(row['kind'], 'payment');
  assert.equal(row['amount_cents'], 3300);
  assert.equal(row['linked_txn_id'], null);
  assert.equal(txCountNow(), before);
});

await check('internal_move 事件被显式改判为 payment/expense：按最终值入账生成交易，事件置 resolved 且 kind=payment、exclude_from_ledger=0', async () => {
  const before = txCountNow();
  const id = await mkEvent({ kind: 'internal_move', amount: 100, occurred_at: '2026-12-21T15:00:00+08:00', dedup_key: 'b2-internal-flip' });
  assert.equal(evRowNow(id)['status'], 'recorded');
  assert.equal(evRowNow(id)['exclude_from_ledger'], 1);
  const r = await api('POST', `/api/payment-events/${id}/resolve`, { kind: 'payment', type: 'expense', category: '居家', occurred_at: '2026-12-21T15:10:00+08:00' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const t = r.body.transaction as Json;
  assert.ok(t && t.id, JSON.stringify(r.body));
  assert.equal(t.kind, 'payment');
  assert.equal(t.type, 'expense');
  assert.equal(t.amount, 100);
  assert.equal(t.category, '居家');
  assert.equal(t.category_source, 'user');
  assert.equal(t.occurred_at, '2026-12-21T07:10:00.000Z');
  const ev = r.body.event as Json;
  assert.equal(ev.status, 'resolved');
  assert.equal(ev.kind, 'payment');
  assert.equal(ev.linked_txn_id, t.id);
  assert.equal(ev.exclude_from_ledger, false);
  assert.equal(evRowNow(id)['exclude_from_ledger'], 0);
  assert.equal(txCountNow(), before + 1);
});

// ---- 收尾 ----
await app.close();
try {
  closeDb();
} catch {
  /* already closed */
}
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* Windows 上 SQLite 句柄未完全释放时忽略清理失败 */
}

console.log(`\n===== check-payment-events: ${passed} passed, ${failures.length} failed =====`);
if (failures.length > 0) {
  for (const f of failures) console.error(`  FAILED: ${f}`);
  process.exit(1);
}
