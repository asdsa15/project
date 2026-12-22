/**
 * LifeOS v1.9 转账识别与 LLM 文本兜底 · 服务端验收脚本（离线，只用临时 SQLite + 本机 mock 上游）
 *
 * 覆盖：
 *  1. lib/payment-text-parse 纯函数：提示词、messages、LLM JSON 归一（白名单字段、amount_cents、
 *     direction 三态、confidence 0..1、occurred_at 归一、超长截断、非法值 warnings、永不 throw）；
 *  2. POST /api/payment-events/parse-text：
 *     - 未认证 401；空/仅空白/超长(>800)/非字符串/非对象 body → 400 invalid_body；
 *     - 未配置 LLM → 503 llm_not_configured（中文提示，不打上游、不写事件/交易/用量）；
 *     - 配置本机 mock 上游后：200 返回 fields/confidence/warnings/model/usage/source='llm'/
 *       requires_confirmation=true；绝不自动创建 payment_event 或 transaction；
 *     - 上游返回非 JSON → 502 parse_failed（中文，不崩溃）；异常字段被归一；
 *  3. POST /api/payment-events 兼容原生新字段：raw_summary（脱敏 ≤200 写入 raw_text / note 兜底）、
 *     auto_imported=true → status=recorded、重复上传按 dedup 去重、pending 列表不含/recorded 列表含、
 *     resolve 只标记 resolved 绝不生成第二笔交易（幂等）；普通 pending 事件 resolve 仍正常入账；
 *     auto_imported 字符串布尔兼容；dedup_hash 兜底去重。
 *
 * 运行（cwd = server）：  npx tsx scripts/check-payment-transfer.mts
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好（清空可能从 .env / shell 继承的大模型配置）----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-payment-transfer-'));
process.env['DB_PATH'] = join(tmpDir, 'payment-transfer.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-payment-transfer-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
process.env['AI_FEATURE_TOKEN_LIMITS'] = '';
for (const k of [
  'LLM_API_KEY',
  'LLM_BASE_URL',
  'LLM_MODEL',
  'LLM_PROFILES',
  'OPENAI_API_KEY',
  'DEEPSEEK_API_KEY',
  'FEATURE_MODEL_MAP',
  'LLM_STATE_PERSIST',
]) {
  process.env[k] = '';
}

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');
const pay = await import('../src/lib/payment-events.js');
const textParse = await import('../src/lib/payment-text-parse.js');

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

// ===========================================================================
section('1. lib/payment-text-parse 纯函数');
// ===========================================================================

await check('提示词与 messages：system 含字段与规则，user 含通知文本', () => {
  const sys = textParse.PAYMENT_TEXT_PARSE_PROMPT as string;
  for (const kw of ['amount_cents', 'kind', 'direction', 'counterparty', 'category', 'note', 'occurred_at', 'confidence', 'transfer', 'red_packet', 'internal_move', '不要 markdown']) {
    assert.ok(sys.includes(kw), `prompt missing ${kw}`);
  }
  const msgs = textParse.buildPaymentTextParseMessages('微信转账 100.00 已收款');
  assert.equal(msgs.length, 2);
  assert.equal(msgs[0]!.role, 'system');
  assert.equal(msgs[1]!.role, 'user');
  assert.ok(String(msgs[1]!.content).includes('微信转账 100.00 已收款'));
});

await check('正常 JSON 归一：字段白名单、金额整数分、退款方向→income、时间归一', () => {
  const out = textParse.normalizePaymentTextParse({
    kind: 'transfer',
    direction: 'income',
    amount_cents: 12345,
    counterparty: ' 张三 ',
    category: '转账',
    note: '  已收款 ',
    occurred_at: '2026-12-21T12:30:00+08:00',
    confidence: 0.92,
    merchant: '不应出现',
    unrelated: 'x',
  });
  assert.deepEqual(out.fields, {
    kind: 'transfer',
    direction: 'income',
    amount_cents: 12345,
    counterparty: '张三',
    category: '转账',
    note: '已收款',
    occurred_at: '2026-12-21T04:30:00.000Z',
  });
  assert.equal(out.confidence, 0.92);
  assert.deepEqual(out.warnings, []);
  assert.equal((out.fields as Json)['merchant'], undefined, '只输出白名单字段');

  const refund = textParse.normalizePaymentTextParse({ kind: 'refund', direction: 'refund', amount_cents: 800 });
  assert.equal(refund.fields.kind, 'refund');
  assert.equal(refund.fields.direction, 'income', '对外 direction 只有 expense/income/unknown');
  assert.equal(refund.fields.category, '退款');
  assert.equal(refund.fields.counterparty, null);
  assert.equal(refund.fields.note, '');

  const strAmount = textParse.normalizePaymentTextParse({ kind: 'payment', amount_cents: '250', confidence: 2.5 });
  assert.equal(strAmount.fields.amount_cents, 250);
  assert.equal(strAmount.confidence, 1, 'confidence 超出 1 被裁剪');

  const yuan = textParse.normalizePaymentTextParse({ kind: 'payment', amount_yuan: 12.5, occurred_at: '2026-13-99' });
  assert.equal(yuan.fields.amount_cents, 1250);
  assert.equal(yuan.fields.occurred_at, null);
  assert.ok(yuan.warnings.includes('occurred_at_invalid'));
});

await check('异常输入归一：null/数组/字符串/非法金额/超长截断，永不 throw', () => {
  for (const bad of [null, undefined, [1, 2], 'oops', 42]) {
    const out = textParse.normalizePaymentTextParse(bad);
    assert.equal(out.fields.kind, 'payment');
    assert.equal(out.fields.direction, 'unknown');
    assert.equal(out.fields.amount_cents, null);
    assert.equal(out.confidence, 0);
    assert.ok(out.warnings.includes('result_not_object'));
  }
  const weird = textParse.normalizePaymentTextParse({
    kind: 'unknown_kind_xyz',
    direction: 'sideways',
    amount_cents: -5,
    counterparty: 'a'.repeat(300),
    category: 'b'.repeat(100),
    note: 'c'.repeat(300),
    confidence: 'high',
  });
  assert.equal(weird.fields.kind, 'payment');
  assert.equal(weird.fields.direction, 'unknown');
  assert.equal(weird.fields.amount_cents, null);
  assert.equal(weird.confidence, 0.5);
  assert.ok(weird.warnings.includes('kind_unknown_defaulted_payment'));
  assert.ok(weird.warnings.includes('direction_unknown'));
  assert.ok(weird.warnings.includes('amount_cents_invalid'));
  assert.ok(weird.warnings.includes('confidence_defaulted'));
  assert.equal(weird.fields.counterparty!.length, 120);
  assert.equal(weird.fields.category.length, 40);
  assert.equal(weird.fields.note.length, 120);

  const decimal = textParse.normalizePaymentTextParse({ amount_cents: 1.5 });
  assert.equal(decimal.fields.amount_cents, null);
  assert.ok(decimal.warnings.includes('amount_cents_invalid'));

  const negYuan = textParse.normalizePaymentTextParse({ kind: 'payment', amount_yuan: -3 });
  assert.equal(negYuan.fields.amount_cents, null);

  const zero = textParse.normalizePaymentTextParse({ kind: 'payment', amount_cents: 0 });
  assert.equal(zero.fields.amount_cents, 0, '≥0 整数分允许');

  const internal = textParse.normalizePaymentTextParse({ kind: 'internal_move', direction: 'unknown', amount_cents: 50000 });
  assert.equal(internal.fields.kind, 'internal_move');
  assert.equal(internal.fields.category, '其他');

  // auto_imported / raw_summary 兜底纯函数
  assert.equal(pay.sanitizeRawSummary('  a\u0000b\n\n  c  '), 'a b c');
  assert.equal(pay.sanitizeRawSummary('x'.repeat(260))!.length, 200);
  assert.ok(pay.sanitizeRawSummary('x'.repeat(260))!.endsWith('…'));
  assert.equal(pay.sanitizeRawSummary(123), null);
  assert.equal(pay.sanitizeRawSummary('   '), null);
});

// ===========================================================================
section('2. 本机 mock LLM 上游 + /api/payment-events/parse-text');
// ===========================================================================

type Captured = { url: string; auth: string; body: Json };
const captured: Captured[] = [];
let upstreamMode: 'normal' | 'garbage' | 'weird' = 'normal';

const NORMAL_REPLY = JSON.stringify({
  kind: 'transfer',
  direction: 'income',
  amount_cents: 12850,
  counterparty: '李四',
  category: '转账',
  note: '收到转账',
  occurred_at: '2026-12-21T09:15:00+08:00',
  confidence: 0.88,
});
const WEIRD_REPLY = JSON.stringify({
  kind: 'not_a_kind',
  direction: 'refund',
  amount_cents: 1.5,
  counterparty: 'x'.repeat(200),
  category: '转账',
  note: 123,
  occurred_at: 'not-a-date',
  confidence: 9,
});

const upstream = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => {
    raw += c;
  });
  req.on('end', () => {
    let body: Json = {};
    try {
      body = JSON.parse(raw) as Json;
    } catch {
      body = {};
    }
    captured.push({ url: req.url ?? '', auth: String(req.headers['authorization'] ?? ''), body });
    const content = upstreamMode === 'garbage' ? '这不是 JSON' : upstreamMode === 'weird' ? WEIRD_REPLY : NORMAL_REPLY;
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    res.end(
      JSON.stringify({
        id: 'cmpl-payment-text',
        object: 'chat.completion',
        model: 'mock-payment-text-model',
        choices: [{ index: 0, message: { role: 'assistant', content }, finish_reason: 'stop' }],
        usage: { prompt_tokens: 50, completion_tokens: 30, total_tokens: 80 },
      }),
    );
  });
});
await new Promise<void>((resolve) => upstream.listen(0, '127.0.0.1', () => resolve()));
const upstreamBase = `http://127.0.0.1:${(upstream.address() as AddressInfo).port}/v1`;

const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY']!;
const ADMIN: Record<string, string> = { 'x-api-key': ADMIN_KEY };
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const txCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL`).get() as Json).c as number;
const evCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM payment_events WHERE deleted_at IS NULL`).get() as Json).c as number;
const usageCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM model_usage WHERE feature = 'payment-text'`).get() as Json).c as number;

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

await check('未认证 401；body 校验：空/仅空白/超长/非字符串/非对象 → 400 invalid_body（无需 LLM 配置）', async () => {
  const noAuth = await api('POST', '/api/payment-events/parse-text', { text: '微信转账 100 元' }, {});
  assert.equal(noAuth.status, 401);

  const cases: Array<[unknown, string]> = [
    [undefined, '无 body'],
    [{}, '缺 text'],
    [{ text: '' }, '空字符串'],
    [{ text: '    ' }, '仅空白'],
    [{ text: 'x'.repeat(801) }, '超长 801'],
    [{ text: 123 }, '非字符串'],
    [{ text: ['a'] }, '数组 text'],
    [['text'], '非对象 body'],
  ];
  for (const [payload, label] of cases) {
    const r = await api('POST', '/api/payment-events/parse-text', payload);
    assert.equal(r.status, 400, `${label} 应 400，实际 ${r.status}: ${JSON.stringify(r.body).slice(0, 160)}`);
    assert.equal(r.body.error, 'invalid_body', label);
  }
  // 边界：恰好 800 字通过校验（此时 LLM 未配置 → 503）
  const edge = await api('POST', '/api/payment-events/parse-text', { text: 'x'.repeat(800) });
  assert.equal(edge.status, 503, `800 字应通过校验进入 503，实际 ${edge.status}`);
});

await check('未配置 LLM：503 llm_not_configured（中文提示），不打上游、不写事件/交易/用量', async () => {
  const before = captured.length;
  const r = await api('POST', '/api/payment-events/parse-text', { text: '微信 [转账] 100.00' });
  assert.equal(r.status, 503);
  assert.equal(r.body.error, 'llm_not_configured');
  assert.ok(String(r.body.message).includes('尚未配置大模型'), `中文提示，实际：${r.body.message}`);
  assert.equal(captured.length, before, '未配置时不应调用上游');
  assert.equal(evCount(), 0);
  assert.equal(txCount(), 0);
  assert.equal(usageCount(), 0);
});

// 配置本机 mock 上游
env.LLM_API_KEY = 'sk-payment-transfer-check';
env.LLM_BASE_URL = upstreamBase;
env.LLM_MODEL = 'mock-payment-text-model';
process.env['LLM_API_KEY'] = env.LLM_API_KEY;
process.env['LLM_BASE_URL'] = env.LLM_BASE_URL;
process.env['LLM_MODEL'] = env.LLM_MODEL;
env.LLM_PROFILES = '';
env.LLM_STATE_PERSIST = '0';
process.env['LLM_STATE_PERSIST'] = '0';
resetLlmLayerForTests();

await check('配置 LLM 后 parse-text：200 返回建议字段/置信度/source/requires_confirmation，不自动建事件或交易', async () => {
  upstreamMode = 'normal';
  const before = captured.length;
  const r = await api('POST', '/api/payment-events/parse-text', { text: '  [转账] 李四 已收款 ¥128.50  ' });
  assert.equal(r.status, 200, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.ok, true);
  assert.deepEqual(r.body.fields, {
    kind: 'transfer',
    direction: 'income',
    amount_cents: 12850,
    counterparty: '李四',
    category: '转账',
    note: '收到转账',
    occurred_at: '2026-12-21T01:15:00.000Z',
  });
  assert.equal(r.body.confidence, 0.88);
  assert.deepEqual(r.body.warnings, []);
  assert.equal(r.body.model, 'mock-payment-text-model');
  assert.equal(r.body.source, 'llm');
  assert.equal(r.body.category_source, 'llm', 'v2.0：LLM 识别结果来源标记为 llm');
  assert.ok(Array.isArray(r.body.candidate_categories), 'v2.0：返回候选分类');
  assert.equal(r.body.candidate_categories[0], '转账');
  assert.equal(r.body.requires_confirmation, true);
  assert.ok(r.body.usage && typeof r.body.usage.total_tokens === 'number');

  assert.equal(captured.length, before + 1, '应调用上游一次');
  const up = captured[captured.length - 1]!;
  assert.equal(up.auth, 'Bearer sk-payment-transfer-check');
  assert.equal(up.body['model'], 'mock-payment-text-model');
  assert.equal(up.body['temperature'], 0.1);
  assert.equal(up.body['max_tokens'], 800);
  assert.equal(up.body['response_format']?.['type'], 'json_object');
  const msgs = up.body['messages'] as Array<Json>;
  assert.ok(String(msgs[0]!['content']).includes('amount_cents'), 'system 为文本识别提示词');
  assert.ok(String(msgs[msgs.length - 1]!['content']).includes('李四 已收款 ¥128.50'), 'user 含通知文本');

  assert.equal(evCount(), 0, 'parse-text 绝不自动创建 payment_event');
  assert.equal(txCount(), 0, 'parse-text 绝不自动创建 transaction');
  assert.equal(usageCount(), 1, '按 payment-text 记录用量');
});

await check('上游输出非 JSON → 502 parse_failed（中文，不崩溃，不写事件/交易）', async () => {
  upstreamMode = 'garbage';
  const r = await api('POST', '/api/payment-events/parse-text', { text: '转账给王五 50' });
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'parse_failed');
  assert.ok(String(r.body.message).includes('识别失败'), `中文提示，实际：${r.body.message}`);
  assert.equal(evCount(), 0);
  assert.equal(txCount(), 0);
});

await check('上游输出异常字段 → 200 且白名单归一（confidence 裁剪、非法金额/时间置 null、超长截断）', async () => {
  upstreamMode = 'weird';
  const r = await api('POST', '/api/payment-events/parse-text', { text: '奇怪的通知文本' });
  assert.equal(r.status, 200, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.fields.kind, 'payment');
  assert.equal(r.body.fields.direction, 'income', 'refund → income');
  assert.equal(r.body.fields.amount_cents, null);
  assert.equal(r.body.fields.occurred_at, null);
  assert.equal(r.body.fields.note, '');
  assert.equal(r.body.fields.counterparty.length, 120);
  assert.equal(r.body.confidence, 1);
  assert.ok(r.body.warnings.includes('amount_cents_invalid'));
  assert.ok(r.body.warnings.includes('occurred_at_invalid'));
  assert.equal(r.body.requires_confirmation, true);
  assert.equal(evCount(), 0);
  assert.equal(txCount(), 0);
  upstreamMode = 'normal';
});

// ===========================================================================
section('3. createPaymentEvent 兼容 raw_summary / auto_imported（去重 / 留痕 / 不重复入账）');
// ===========================================================================

const longSummary = `微信转账通知：${'张三 向你转账 100.00 元 '.repeat(12)}`;
let autoEventId = '';

await check('auto_imported=true + raw_summary：201、recorded、raw_text 脱敏 ≤200、note 兜底、不生成交易', async () => {
  const r = await api('POST', '/api/payment-events', {
    kind: 'transfer',
    direction: 'income',
    amount_cents: 10000,
    counterparty: '张三',
    package_name: 'com.tencent.mm',
    channel: 'notification',
    source: 'notification',
    occurred_at: '2026-12-21T10:00:00+08:00',
    raw_summary: `  ${longSummary}\u0000\u0007  `,
    auto_imported: true,
    rule_version: 'payment-rules-2026.12.21.1',
    dedup_key: 'native-transfer-1',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.created, true);
  const e = r.body.event as Json;
  autoEventId = e.id;
  assert.equal(e.kind, 'transfer');
  assert.equal(e.status, 'recorded', '自动导入留痕事件应为 recorded（已记录），不是 pending');
  assert.equal(e.needs_amount, false);
  assert.equal(e.exclude_from_ledger, false);
  assert.equal(e.amount_cents, 10000);
  assert.equal(e.amount, 100);
  assert.equal(e.linked_txn_id, null);
  assert.equal(typeof e.raw_text, 'string');
  assert.ok(e.raw_text.length <= 200, `raw_text 应 ≤200，实际 ${e.raw_text.length}`);
  assert.ok(!/[\u0000\u0007]/.test(e.raw_text), '控制字符应被清除');
  assert.ok(e.note.length <= 200 && e.note === e.raw_text, 'note 缺省取 raw_summary 兜底');
  assert.equal(txCount(), 0, '创建事件不生成交易');
});

await check('重复上传同一 auto_imported 事件（同 dedup_key / 同 dedup_hash）：200 created=false，不新增行', async () => {
  const base = {
    kind: 'transfer',
    direction: 'income',
    amount_cents: 10000,
    counterparty: '张三',
    package_name: 'com.tencent.mm',
    channel: 'notification',
    source: 'notification',
    occurred_at: '2026-12-21T10:00:00+08:00',
    raw_summary: longSummary,
    auto_imported: true,
    dedup_key: 'native-transfer-1',
  };
  const again = await api('POST', '/api/payment-events', base);
  assert.equal(again.status, 200);
  assert.equal(again.body.created, false);
  assert.equal(again.body.event.id, autoEventId);
  assert.equal(evCount(), 1);

  // dedup_hash 兜底：原生只带 dedup_hash、不带 dedup_key 时同样去重
  const firstHash = await api('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 2500,
    merchant: '便利店',
    occurred_at: '2026-12-21T11:00:00+08:00',
    dedup_hash: 'native-sha256-abc',
    auto_imported: true,
  });
  assert.equal(firstHash.status, 201);
  const secondHash = await api('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 2500,
    merchant: '便利店',
    occurred_at: '2026-12-21T11:00:00+08:00',
    dedup_hash: 'native-sha256-abc',
    auto_imported: true,
  });
  assert.equal(secondHash.status, 200);
  assert.equal(secondHash.body.created, false);
  assert.equal(secondHash.body.event.id, firstHash.body.event.id);
  assert.equal(evCount(), 2);
  assert.equal(txCount(), 0);
});

await check('收件箱列表：pending 不含 auto_imported 留痕事件，recorded 列表可见', async () => {
  const pending = await api('GET', '/api/payment-events/inbox?status=pending');
  assert.equal(pending.status, 200);
  assert.ok(!(pending.body.items as Json[]).some((e) => e['id'] === autoEventId), 'pending 列表不应出现留痕事件');
  const recorded = await api('GET', '/api/payment-events/inbox?status=recorded');
  assert.equal(recorded.status, 200);
  const item = (recorded.body.items as Json[]).find((e) => e['id'] === autoEventId);
  assert.ok(item, 'recorded 列表应包含留痕事件');
  assert.equal(item!['status'], 'recorded');
  assert.equal(item!['kind'], 'transfer');
});

await check('resolve auto_imported 留痕事件：只标记 resolved，绝不生成第二笔交易（重复 resolve 幂等）', async () => {
  const before = txCount();
  const r = await api('POST', `/api/payment-events/${autoEventId}/resolve`, {});
  assert.equal(r.status, 200, JSON.stringify(r.body).slice(0, 300));
  assert.equal(r.body.event.status, 'resolved');
  assert.equal(r.body.event.linked_txn_id, null);
  assert.equal(r.body.transaction, null);
  assert.equal(r.body.idempotent, true);
  assert.equal(txCount(), before, '不得生成新交易');
  const again = await api('POST', `/api/payment-events/${autoEventId}/resolve`, { amount_cents: 10000 });
  assert.equal(again.status, 200);
  assert.equal(again.body.transaction, null);
  assert.equal(txCount(), before, '重复 resolve 仍不得生成交易');
});

await check('普通 pending 事件（含 raw_summary）仍正常 resolve 入账且仅生成一笔交易（回归）', async () => {
  const created = await api('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 1880,
    merchant: '咖啡店',
    occurred_at: '2026-12-21T12:00:00+08:00',
    raw_summary: '  支付宝付款 18.80 元\n商户：咖啡店  ',
    dedup_key: 'normal-1',
  });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  const e = created.body.event as Json;
  assert.equal(e.status, 'pending');
  assert.equal(e.raw_text, '支付宝付款 18.80 元 商户：咖啡店');
  assert.equal(e.needs_amount, false);
  const before = txCount();
  const resolved = await api('POST', `/api/payment-events/${e.id}/resolve`, {});
  assert.equal(resolved.status, 200);
  assert.equal(resolved.body.event.status, 'resolved');
  assert.ok(resolved.body.transaction && resolved.body.transaction.id);
  assert.equal(txCount(), before + 1);
  // 幂等：重复 resolve 不新增第二笔
  const second = await api('POST', `/api/payment-events/${e.id}/resolve`, {});
  assert.equal(second.body.idempotent, true);
  assert.equal(txCount(), before + 1);
});

await check('auto_imported 字符串布尔兼容 + 缺金额留痕事件可安全 resolve（不生成交易）', async () => {
  const s = await api('POST', '/api/payment-events', {
    kind: 'transfer',
    direction: 'expense',
    amount_cents: 6600,
    occurred_at: '2026-12-21T13:00:00+08:00',
    auto_imported: 'true',
    dedup_key: 'str-true',
  });
  assert.equal(s.status, 201);
  assert.equal(s.body.event.status, 'recorded');
  const f = await api('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 700,
    occurred_at: '2026-12-21T13:05:00+08:00',
    auto_imported: 'false',
    dedup_key: 'str-false',
  });
  assert.equal(f.status, 201);
  assert.equal(f.body.event.status, 'pending');

  const noAmount = await api('POST', '/api/payment-events', {
    kind: 'transfer',
    direction: 'unknown',
    occurred_at: '2026-12-21T13:10:00+08:00',
    raw_summary: '转账通知（金额未显示）',
    auto_imported: true,
    dedup_key: 'recorded-no-amount',
  });
  assert.equal(noAmount.status, 201, JSON.stringify(noAmount.body));
  assert.equal(noAmount.body.event.status, 'recorded');
  assert.equal(noAmount.body.event.needs_amount, true);
  const before = txCount();
  const resolved = await api('POST', `/api/payment-events/${noAmount.body.event.id}/resolve`, {});
  assert.equal(resolved.status, 200, JSON.stringify(resolved.body));
  assert.equal(resolved.body.event.status, 'resolved');
  assert.equal(resolved.body.transaction, null);
  assert.equal(txCount(), before);
});

// ---- 收尾 ----
await app.close();
try {
  closeDb();
} catch {
  /* already closed */
}
try {
  await new Promise<void>((resolve) => upstream.close(() => resolve()));
} catch {
  /* ignore */
}
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* Windows 上 SQLite 句柄未完全释放时忽略清理失败 */
}

console.log(`\n===== check-payment-transfer: ${passed} passed, ${failures.length} failed =====`);
if (failures.length > 0) {
  for (const f of failures) console.error(`  FAILED: ${f}`);
  process.exit(1);
}
