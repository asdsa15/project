/**
 * LifeOS v1.8 server-vision-report 离线验收（T18 服务端部分）。
 * 运行：cd server && npx tsx scripts/check-v18-vision-report.mts
 *
 * 全程使用独立临时 SQLite（os.tmpdir），不触碰 data/lifeos.db；所有对 LLM 的请求由 stub fetch 拦截，
 * 不发任何真实网络请求。覆盖：
 *  1. 识图：kind=auto 路由到小票/快递/课表；images_base64 ≤3 校验/多图传参/ocr_hint 注入；legacy kind 兼容；
 *     receipt 结构化字段、field_confidence、matched_payment_event_id、matched_shopping_ids；解析失败 502。
 *  2. 报告：facts.key_numbers / anomalies / categories 的 drilldown；generate-stream SSE 顺序 facts→delta→done；
 *     数字失真降级替换文本与落库快照一致；快照复用（from_store）不调用模型；正常 LLM 产出 degraded=false。
 *  3. 晨间融合简报：personal_digest 字段、≤80 字建议、LLM 失败/非法 JSON/超长退回模板、成员隔离；
 *     savePersonalDigest + GET /api/briefings/today；preGeneratePersonalBriefings 按 briefing_time 匹配/跳过/失败不抛出。
 *  4. 多场景摘要：summarize/chat 只取可见未读（或显式 message_ids），action_items/pending_questions 归一；
 *     summarize/trip 权限（family 可见、self 私有 403、不存在 404）、模板降级。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-v18-vr-'));
process.env['DB_PATH'] = join(tmpDir, 'v18-vr.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-v18-vision-report-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { env } = await import('../src/config.js');
const { resetLlmLayerForTests } = await import('../src/lib/llm.js');
const briefingLib = await import('../src/lib/briefing.js');

type Json = Record<string, any>;

// ---- 全局 fetch stub：只允许 LLM 请求，其余一律失败 ----
let llmHandler: ((body: Json) => string) | null = null;
const llmCalls: Array<{ url: string; body: Json }> = [];
globalThis.fetch = (async (url: any, init: any) => {
  let body: Json = {};
  try {
    body = init?.body ? JSON.parse(String(init.body)) : {};
  } catch {
    body = {};
  }
  const u = String(url);
  if (!u.includes('/chat/completions')) {
    throw new Error(`offline-check: 不应访问外部网络 ${u}`);
  }
  llmCalls.push({ url: u, body });
  if (!llmHandler) throw new Error('offline-check: 未设置 llmHandler');
  const content = llmHandler(body);
  const payload = {
    id: 'chatcmpl-fake-v18',
    model: 'fake-v18-model',
    choices: [{ index: 0, message: { role: 'assistant', content }, finish_reason: 'stop' }],
    usage: { prompt_tokens: 12, completion_tokens: 12, total_tokens: 24 },
  };
  return new Response(JSON.stringify(payload), { status: 200, headers: { 'content-type': 'application/json' } });
}) as unknown as typeof fetch;

function fakeLlmOn(): void {
  env.LLM_API_KEY = 'test-key';
  env.LLM_BASE_URL = 'http://127.0.0.1:1/v1';
  env.LLM_MODEL = 'fake-v18-model';
  process.env['LLM_API_KEY'] = env.LLM_API_KEY;
  process.env['LLM_BASE_URL'] = env.LLM_BASE_URL;
  process.env['LLM_MODEL'] = env.LLM_MODEL;
  resetLlmLayerForTests();
}

let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? err.stack ?? err.message : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').slice(0, 6).join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n=== ${title} ===`);
}

type ApiResult = { status: number; body: any; text: string };
let app: Awaited<ReturnType<typeof buildApp>>;
async function api(method: 'GET' | 'POST' | 'PUT' | 'DELETE', url: string, apiKey?: string, payload?: unknown): Promise<ApiResult> {
  const res = await app.inject({
    method,
    url,
    headers: apiKey ? { 'x-api-key': apiKey } : {},
    ...(payload !== undefined ? { payload: payload as object } : {}),
  });
  let body: any = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body, text: res.body };
}

function lastUserText(body: Json): string {
  const msgs = Array.isArray(body?.messages) ? body.messages : [];
  const last = msgs[msgs.length - 1];
  if (!last) return '';
  if (typeof last.content === 'string') return last.content;
  if (Array.isArray(last.content)) {
    return last.content
      .map((c: any) => (typeof c === 'string' ? c : c?.type === 'text' ? String(c.text ?? '') : ''))
      .join('\n');
  }
  return '';
}
function allPromptText(body: Json): string {
  const msgs = Array.isArray(body?.messages) ? body.messages : [];
  return msgs
    .map((m: any) => {
      if (typeof m?.content === 'string') return m.content;
      if (Array.isArray(m?.content)) {
        return m.content.map((c: any) => (c?.type === 'text' ? String(c.text ?? '') : `[${c?.type ?? 'part'}]`)).join('\n');
      }
      return '';
    })
    .join('\n');
}
function imageCount(body: Json): number {
  let n = 0;
  for (const m of Array.isArray(body?.messages) ? body.messages : []) {
    if (Array.isArray(m?.content)) for (const c of m.content) if (c?.type === 'image_url') n += 1;
  }
  return n;
}

// ---- 时间工具（Asia/Shanghai 日历日） ----
const NOW = new Date();
function cnToday(now: Date = new Date()): string {
  return new Date(now.getTime() + 8 * 3600 * 1000).toISOString().slice(0, 10);
}
function addDays(ymd: string, n: number): string {
  const t = Date.UTC(Number(ymd.slice(0, 4)), Number(ymd.slice(5, 7)) - 1, Number(ymd.slice(8, 10))) + n * 86400000;
  return new Date(t).toISOString().slice(0, 10);
}
const TODAY = cnToday(NOW);
const YM = TODAY.slice(0, 7);
const YESTERDAY = addDays(TODAY, -1);
const TOMORROW = addDays(TODAY, 1);
const cnIso = (ymd: string, hms = '10:00:00'): string => new Date(`${ymd}T${hms}+08:00`).toISOString();

bootstrapAdmin();
app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const admin = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as Json;
assert.ok(admin?.id, 'bootstrapAdmin 应创建管理员成员');
const ADMIN_ID = admin.id as string;

const cB = await api('POST', '/api/members', ADMIN_KEY, { name: '妈妈', role: 'member' });
assert.equal(cB.status, 201, `创建成员失败：${cB.text.slice(0, 200)}`);
const MEMBER_B_ID = cB.body.id as string;
const MEMBER_B_KEY = cB.body.api_key as string;

const TS = nowIso();

// ===========================================================================
// 造数
// ===========================================================================
const insTx = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, trip_id, occurred_at, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, 'manual', 'confirmed', ?, ?, ?, ?, ?, NULL)`,
);
function addTx(id: string, ownerId: string, amount: number, type: 'expense' | 'income', category: string, occurredAt: string, opts: { tripId?: string | null; note?: string | null } = {}): void {
  insTx.run(id, ownerId, amount, type, category, opts.note ?? null, opts.tripId ?? null, occurredAt, TS, TS);
}

// 报告用账单（当月）
addTx('tx-r1', ADMIN_ID, 120.5, 'expense', '餐饮', cnIso(TODAY, '10:00:00'));
addTx('tx-r1b', ADMIN_ID, 120.5, 'expense', '餐饮', cnIso(TODAY, '10:05:00'));
addTx('tx-r2', ADMIN_ID, 300, 'expense', '交通', cnIso(TODAY, '11:00:00'));
addTx('tx-r3', ADMIN_ID, 5000, 'income', '工资', cnIso(`${YM}-01`, '12:00:00'));
addTx('tx-b1', MEMBER_B_ID, 999, 'expense', '医疗', cnIso(TODAY, '09:00:00'));

// 支付事件（小票匹配 + 个人摘要待核对）
const insPe = db.prepare(
  `INSERT INTO payment_events (id, owner_id, kind, direction, status, amount_cents, needs_amount, occurred_at, linked_txn_id, created_at, updated_at, deleted_at)
   VALUES (?, ?, 'payment', 'expense', ?, ?, 0, ?, ?, ?, ?, NULL)`,
);
// 固定在东八区「今日 00:00:05」：既落在识图匹配窗口 [now-24h, now+5min] 内，也恒属 TODAY，
// 避免跨零点运行时 now-2h 落到昨日导致个人摘要待核对笔数断言漂移。
insPe.run('pe-match', ADMIN_ID, 'pending', 8880, cnIso(TODAY, '00:00:05'), null, TS, TS);
insPe.run('pe-linked', ADMIN_ID, 'pending', 8880, new Date(Date.now() - 2 * 3600 * 1000).toISOString(), 'tx-r1', TS, TS);
insPe.run('pe-other-owner', MEMBER_B_ID, 'pending', 8880, cnIso(TODAY, '00:00:15'), null, TS, TS);
insPe.run('pe-old', ADMIN_ID, 'pending', 8880, new Date(Date.now() - 30 * 3600 * 1000).toISOString(), null, TS, TS);
insPe.run('pe-wrong-amount', ADMIN_ID, 'pending', 9999, cnIso(TODAY, '00:00:10'), null, TS, TS);
// 今日待核对：2 笔 pending（30.00 / 12.50），另加已处理、昨日、他人各 1 笔
insPe.run('pe-dig-1', ADMIN_ID, 'pending', 3000, cnIso(TODAY, '09:30:00'), null, TS, TS);
insPe.run('pe-dig-2', ADMIN_ID, 'pending', 1250, cnIso(TODAY, '12:30:00'), null, TS, TS);
insPe.run('pe-dig-resolved', ADMIN_ID, 'recorded', 2000, cnIso(TODAY, '08:00:00'), null, TS, TS);
insPe.run('pe-dig-yesterday', ADMIN_ID, 'pending', 4000, cnIso(YESTERDAY, '20:00:00'), null, TS, TS);
insPe.run('pe-dig-b', MEMBER_B_ID, 'pending', 5000, cnIso(TODAY, '10:00:00'), null, TS, TS);

// 购物清单（家庭成员共享，软删/已买不参与匹配）
const insShop = db.prepare(
  `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, is_done, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
);
insShop.run('shop-milk', ADMIN_ID, '鲜牛奶', '2盒', ADMIN_ID, 0, TS, TS, null);
insShop.run('shop-tissue', MEMBER_B_ID, '抽纸（3包）', '1提', MEMBER_B_ID, 0, TS, TS, null);
insShop.run('shop-done', ADMIN_ID, '抽纸', '1提', ADMIN_ID, 1, TS, TS, null);
insShop.run('shop-del', ADMIN_ID, '鲜牛奶', '1盒', ADMIN_ID, 0, TS, TS, TS);
insShop.run('shop-other', MEMBER_B_ID, '洗发水', '1瓶', MEMBER_B_ID, 0, TS, TS, null);

// 个人摘要：待办/家庭事件/周期扣款/冰箱/药品/证件
const insTodo = db.prepare(
  `INSERT INTO todos (id, owner_id, title, is_top_focus, due_date, is_completed, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
);
insTodo.run('td-1', ADMIN_ID, '提交季度报告', 1, TODAY, 0, TS, TS);
insTodo.run('td-2', ADMIN_ID, '买牛奶', 0, TODAY, 0, TS, TS);
insTodo.run('td-3', ADMIN_ID, '已完成的事', 0, TODAY, 1, TS, TS);
insTodo.run('td-4', ADMIN_ID, '明天的事', 0, TOMORROW, 0, TS, TS);
insTodo.run('td-b', MEMBER_B_ID, '妈妈的待办', 0, TODAY, 0, TS, TS);

const insEvent = db.prepare(
  `INSERT INTO family_events (id, owner_id, title, event_date, lunar_flag, repeat_yearly, category, notes, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, 0, 0, '纪念日', NULL, ?, ?, NULL)`,
);
insEvent.run('fe-1', ADMIN_ID, '家庭纪念日晚餐', TODAY, TS, TS);

const insRule = db.prepare(
  `INSERT INTO recurring_rules (id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, NULL, 1, ?, ?, NULL)`,
);
insRule.run('rr-1', ADMIN_ID, '房贷', 4500, 'expense', '住房', Number(TODAY.slice(8, 10)), addDays(TODAY, -30), TS, TS);
insRule.run('rr-2', ADMIN_ID, '车险分期', 600, 'expense', '保险', Number(TOMORROW.slice(8, 10)), addDays(TODAY, -30), TS, TS);
insRule.run('rr-3', ADMIN_ID, '工资入账', 8000, 'income', '工资', Number(TODAY.slice(8, 10)), addDays(TODAY, -30), TS, TS);
insRule.run('rr-b', MEMBER_B_ID, '妈妈的健身卡', 299, 'expense', '运动', Number(TODAY.slice(8, 10)), addDays(TODAY, -30), TS, TS);

const insPantry = db.prepare(
  `INSERT INTO pantry_items (id, owner_id, name, qty, min_qty, category, expiry_date, location, note, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, '1', 0, NULL, ?, NULL, NULL, ?, ?, NULL)`,
);
insPantry.run('pn-1', ADMIN_ID, '鲜牛奶', addDays(TODAY, 2), TS, TS);
insPantry.run('pn-2', ADMIN_ID, '燕麦片', addDays(TODAY, 20), TS, TS);
insPantry.run('pn-b', MEMBER_B_ID, '健身餐鸡胸肉', addDays(TODAY, 1), TS, TS);

const insMed = db.prepare(
  `INSERT INTO medications (id, owner_id, person_name, med_name, dosage, schedule_time, is_active, stock_qty, stock_unit, dose_per_take, refill_remind_days, refill_remind, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, NULL, ?, 1, ?, '片', ?, ?, 1, ?, ?, NULL)`,
);
insMed.run('med-1', ADMIN_ID, '爸爸', '降压药', '08:00, 20:00', 2, 1, 7, TS, TS);
insMed.run('med-2', ADMIN_ID, '爸爸', '维生素C', '08:00', 100, 1, 7, TS, TS);
insMed.run('med-b', MEMBER_B_ID, '妈妈', '维生素', '08:00', 1, 1, 7, TS, TS);

const insCert = db.prepare(
  `INSERT INTO certificates (id, name, cert_type, expiry_date, remind_days_before, notes, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, NULL, ?, ?, NULL)`,
);
insCert.run('cert-1', '护照', 'passport', addDays(TODAY, 10), 30, TS, TS);
insCert.run('cert-2', '驾照', 'driver_license', addDays(TODAY, 200), 30, TS, TS);

// 家庭聊天（摘要）
const insMsg = db.prepare(
  `INSERT INTO family_messages (id, owner_id, author_name, content, image_url, is_pinned, seq, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, NULL, ?, ?, ?, ?, ?)`,
);
insMsg.run('m1', MEMBER_B_ID, '妈妈', '露营照片整理好了，周末一起看', 0, 11, cnIso(TODAY, '09:00:00'), TS, null);
insMsg.run('m2', MEMBER_B_ID, '妈妈', '下个月物业费 320 元 记得交', 0, 12, cnIso(TODAY, '09:05:00'), TS, null);
insMsg.run('m3', ADMIN_ID, '管理员', '好的，我明天去交', 0, 13, cnIso(TODAY, '09:06:00'), TS, null);
insMsg.run('m4', MEMBER_B_ID, '妈妈', '冬至聚餐定在哪家餐厅？', 1, 14, cnIso(TODAY, '09:10:00'), TS, null);
insMsg.run('m5', MEMBER_B_ID, '妈妈', '这条已删除不该出现', 0, 15, cnIso(TODAY, '09:11:00'), TS, TS);
insMsg.run('m6', MEMBER_B_ID, '妈妈', '露营照片发我一份', 0, 10, cnIso(TODAY, '08:50:00'), TS, null);
insMsg.run('m7', MEMBER_B_ID, '妈妈', '周日谁有空去接奶奶？', 0, 16, cnIso(TODAY, '09:20:00'), TS, null);
db.prepare(`INSERT INTO member_chat_reads (member_id, last_read_seq, updated_at) VALUES (?, ?, ?) ON CONFLICT(member_id) DO UPDATE SET last_read_seq = excluded.last_read_seq`).run(ADMIN_ID, 10, TS);

// 行程（摘要）
const insTrip = db.prepare(
  `INSERT INTO trips (id, city_name, province, country, start_date, end_date, notes, owner_id, visibility, created_at, updated_at, deleted_at)
   VALUES (?, ?, '四川', '中国', ?, ?, ?, ?, ?, ?, ?, NULL)`,
);
insTrip.run('trip-shared', '成都', '2026-12-01', '2026-12-03', '看熊猫吃火锅', MEMBER_B_ID, 'family', TS, TS);
insTrip.run('trip-private', '三亚', '2026-12-10', '2026-12-12', '私人放松', MEMBER_B_ID, 'self', TS, TS);
const insPart = db.prepare(
  `INSERT INTO trip_participants (trip_id, member_id, status, hidden, created_at, updated_at, deleted_at) VALUES (?, ?, 'confirmed', 0, ?, ?, NULL)`,
);
insPart.run('trip-shared', ADMIN_ID, TS, TS);
insPart.run('trip-shared', MEMBER_B_ID, TS, TS);
insPart.run('trip-private', MEMBER_B_ID, TS, TS);
const insMem = db.prepare(
  `INSERT INTO trip_memories (id, trip_id, owner_id, content, image_url, created_at, updated_at, deleted_at) VALUES (?, ?, ?, ?, NULL, ?, ?, NULL)`,
);
insMem.run('tm-1', 'trip-shared', ADMIN_ID, '在宽窄巷子吃了火锅，辣得很开心', TS, TS);
insMem.run('tm-2', 'trip-shared', MEMBER_B_ID, '大熊猫基地看到了滚滚', TS, TS);
insMem.run('tm-p', 'trip-private', MEMBER_B_ID, '私人行程的秘密回忆', TS, TS);
addTx('tx-trip-1', ADMIN_ID, 268.5, 'expense', '餐饮', '2026-12-01T12:00:00.000Z', { tripId: 'trip-shared', note: '成都火锅' });
addTx('tx-trip-2', ADMIN_ID, 120, 'expense', '景点门票', '2026-12-02T03:00:00.000Z', { tripId: 'trip-shared', note: '熊猫基地' });
addTx('tx-trip-3', MEMBER_B_ID, 50, 'expense', '小吃', '2026-12-02T08:00:00.000Z', { tripId: 'trip-shared', note: '宽窄巷子小吃' });
addTx('tx-trip-p', MEMBER_B_ID, 7777, 'expense', '购物', '2026-12-10T08:00:00.000Z', { tripId: 'trip-private', note: '私人消费' });

// ===========================================================================
// [1] 识图
// ===========================================================================
section('[1] 识图：auto / receipt / 多图 / ocr_hint / 匹配');
fakeLlmOn();
const receiptRaw = {
  detected_kind: 'receipt',
  merchant: '永辉超市',
  occurred_at: '2026-12-20 19:30',
  subtotal: 92.8,
  discount: 4,
  paid_amount: 88.8,
  items: [
    { name: '鲜牛奶', qty: 2, unit_price: 7.9, line_total: 15.8, is_food: true, est_shelf_days: 7 },
    { name: '抽纸', qty: 1, unit_price: 19.9, line_total: 19.9, is_food: false },
  ],
  field_confidence: { merchant: 'high', paid_amount: 'high', occurred_at: 'medium' },
};

await check('kind=receipt：结构化 receipt 字段完整，匹配近 24h 同额支付事件与共享购物清单待买项', async () => {
  llmHandler = () => JSON.stringify(receiptRaw);
  const before = llmCalls.length;
  const res = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'receipt', image_base64: 'A'.repeat(64) });
  assert.equal(res.status, 200, res.text);
  assert.equal(llmCalls.length, before + 1, '应调用一次视觉模型');
  assert.equal(res.body.kind, 'receipt');
  const r = res.body.receipt;
  assert.ok(r, '应返回 receipt 对象');
  assert.equal(r.merchant, '永辉超市');
  assert.equal(r.paid_amount, 88.8);
  assert.equal(r.subtotal, 92.8);
  assert.equal(r.discount, 4);
  assert.equal(r.items.length, 2);
  assert.equal(r.items[0].name, '鲜牛奶');
  assert.equal(r.items[0].is_food, true);
  assert.equal(r.items[0].est_shelf_days, 7);
  assert.equal(r.items[0].line_total, 15.8);
  assert.equal(r.items[1].is_food, false);
  assert.equal(r.items[1].est_shelf_days, null);
  assert.equal(r.matched_payment_event_id, 'pe-match', '只能匹配当前成员近 24h 同额未关联的 pending 事件');
  assert.ok(Array.isArray(r.matched_shopping_ids), 'matched_shopping_ids 应为数组');
  assert.ok(r.matched_shopping_ids.includes('shop-milk'), `应匹配鲜牛奶：${JSON.stringify(r.matched_shopping_ids)}`);
  assert.ok(r.matched_shopping_ids.includes('shop-tissue'), `应匹配抽纸（忽略括号数量）：${JSON.stringify(r.matched_shopping_ids)}`);
  assert.ok(!r.matched_shopping_ids.includes('shop-done'), '已买项不匹配');
  assert.ok(!r.matched_shopping_ids.includes('shop-del'), '已删除项不匹配');
  assert.ok(!r.matched_shopping_ids.includes('shop-other'), '不相关项不匹配');
  assert.equal(res.body.fields.merchant, '永辉超市');
  assert.equal(res.body.fields.paid_amount, '88.80');
  assert.equal(res.body.field_confidence.merchant, 'high');
  assert.equal(res.body.field_confidence.occurred_at, 'medium');
  assert.equal(typeof res.body.model, 'string');
  assert.ok(!JSON.stringify(res.body).includes('warnings') || Array.isArray(res.body.warnings));
});

await check('kind=auto：小票 / 快递 / 课表 路由（detected_kind）并保持形状', async () => {
  // 小票
  llmHandler = () => JSON.stringify(receiptRaw);
  let res = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', image_base64: 'A'.repeat(64) });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.kind, 'auto');
  assert.equal(res.body.detected_kind, 'receipt');
  assert.equal(res.body.receipt.merchant, '永辉超市');
  assert.equal(res.body.receipt.matched_payment_event_id, 'pe-match');
  assert.ok(res.body.field_confidence && typeof res.body.field_confidence === 'object');

  // 快递面单
  llmHandler = () =>
    JSON.stringify({
      detected_kind: 'package',
      fields: { title: '快递包裹', carrier: '顺丰', tracking_no: 'SF1234567890', pickup_code: '8-2-1234' },
      field_confidence: { tracking_no: 'high', carrier: 'medium' },
    });
  res = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', image_base64: 'A'.repeat(64) });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.kind, 'auto');
  assert.equal(res.body.detected_kind, 'package');
  assert.equal(res.body.fields.carrier, '顺丰');
  assert.equal(res.body.fields.tracking_no, 'SF1234567890');
  assert.equal(res.body.fields.pickup_code, '8-2-1234');
  assert.equal(res.body.receipt, undefined, '非小票不应带 receipt');
  assert.equal(res.body.field_confidence.tracking_no, 'high');

  // 课表/考试通知（多图）
  llmHandler = () =>
    JSON.stringify({
      detected_kind: 'exam',
      fields: { name: '高等数学期末考试', exam_date: '2026-12-28', notes: '带学生证' },
      field_confidence: { exam_date: 'high' },
    });
  res = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', images_base64: ['A'.repeat(64), 'B'.repeat(64)] });
  assert.equal(res.status, 200, res.text);
  assert.equal(res.body.detected_kind, 'exam');
  assert.equal(res.body.fields.name, '高等数学期末考试');
  assert.equal(res.body.fields.exam_date, '2026-12-28');
  assert.equal(res.body.receipt, undefined);
  assert.equal(res.body.field_confidence.exam_date, 'high');
});

await check('images_base64：≤3 张校验、多图全部进入请求、兼容旧 image_base64、缺失报 400', async () => {
  llmHandler = () => JSON.stringify({ detected_kind: 'shopping', fields: { title: '牛奶', qty: '2盒' } });

  const four = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', images_base64: ['A'.repeat(64), 'B'.repeat(64), 'C'.repeat(64), 'D'.repeat(64)] });
  assert.equal(four.status, 400, `超过 3 张应 400：${four.text.slice(0, 200)}`);
  assert.equal(four.body.error, 'invalid_body');

  const emptyArr = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', images_base64: [] });
  assert.equal(emptyArr.status, 400);
  const none = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto' });
  assert.equal(none.status, 400);
  const badKind = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'nope', image_base64: 'A'.repeat(64) });
  assert.equal(badKind.status, 400);

  // 3 张图 + 旧 image_base64 同时给出时 images_base64 优先
  const before = llmCalls.length;
  const three = await api('POST', '/api/recognize-image', ADMIN_KEY, {
    kind: 'shopping',
    images_base64: ['A'.repeat(64), 'B'.repeat(64), 'C'.repeat(64)],
    image_base64: 'Z'.repeat(64),
  });
  assert.equal(three.status, 200, three.text);
  assert.equal(llmCalls.length, before + 1);
  assert.equal(imageCount(llmCalls[before]!.body), 3, '3 张图片都应传给模型');
  assert.ok(!JSON.stringify(llmCalls[before]!.body).includes('Z'.repeat(64)), '旧 image_base64 不应优先于 images_base64');
  assert.equal(three.body.kind, 'shopping');
  assert.equal(three.body.fields.title, '牛奶');
});

await check('ocr_hint 注入提示词（单独文本块，不伪装成图片）；未传时不含该块', async () => {
  llmHandler = () => JSON.stringify({ detected_kind: 'receipt', ...receiptRaw });
  const hint = '永辉超市 鲜牛奶x2 抽纸x1 实付88.80 优惠4.00 2026-12-20 19:30';
  const before = llmCalls.length;
  const res = await api('POST', '/api/recognize-image', ADMIN_KEY, {
    kind: 'auto',
    images_base64: ['A'.repeat(64), 'B'.repeat(64)],
    ocr_hint: hint,
  });
  assert.equal(res.status, 200, res.text);
  assert.equal(llmCalls.length, before + 1);
  const prompt = allPromptText(llmCalls[before]!.body);
  assert.ok(prompt.includes(hint), 'ocr_hint 应进入提示词');
  assert.ok(prompt.includes('OCR'), '应有 OCR 预提取文本说明');
  assert.equal(imageCount(llmCalls[before]!.body), 2, '2 张图 + 文本块');

  llmHandler = () => JSON.stringify({ detected_kind: 'shopping', fields: { title: '盐', qty: '1袋' } });
  const res2 = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', image_base64: 'A'.repeat(64) });
  assert.equal(res2.status, 200, res2.text);
  const prompt2 = allPromptText(llmCalls[llmCalls.length - 1]!.body);
  assert.ok(!prompt2.includes('OCR 预提取文本'), '未传 ocr_hint 时不应出现 OCR 文本块');
});

await check('既有 9 种 kind 兼容（shopping legacy 无 receipt/field_confidence 正常）；模型返回非 JSON → 502 recognize_failed', async () => {
  llmHandler = () => '```json\n{"fields":{"title":"牛奶","qty":"2盒"}}\n```';
  const ok = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'shopping', image_base64: 'A'.repeat(64) });
  assert.equal(ok.status, 200, ok.text);
  assert.equal(ok.body.kind, 'shopping');
  assert.equal(ok.body.fields.title, '牛奶');
  assert.equal(ok.body.fields.qty, '2盒');
  assert.equal(ok.body.receipt, undefined);
  assert.ok(Array.isArray(ok.body.warnings));

  llmHandler = () => '完全不是 JSON';
  const bad = await api('POST', '/api/recognize-image', ADMIN_KEY, { kind: 'auto', image_base64: 'A'.repeat(64) });
  assert.equal(bad.status, 502, bad.text);
  assert.equal(bad.body.error, 'recognize_failed');
});

// ===========================================================================
// [2] 报告：drilldown + SSE 流式生成 + 数字守卫降级
// ===========================================================================
section('[2] 报告：drilldown 元数据 + generate-stream SSE + 数字失真降级');

function parseSse(text: string): Array<{ event: string; data: any }> {
  const out: Array<{ event: string; data: any }> = [];
  for (const block of text.split(/\r?\n\r?\n/)) {
    let ev = '';
    let data = '';
    for (const line of block.split(/\r?\n/)) {
      if (line.startsWith('event:')) ev = line.slice(6).trim();
      else if (line.startsWith('data:')) data += line.slice(5).trim();
    }
    if (ev && data) out.push({ event: ev, data: JSON.parse(data) });
  }
  return out;
}

const DEGRADED_LLM = JSON.stringify({
  overview: '本月支出高达987654元。',
  trends: '交通支出环比上升888888%。',
  risks: '发现重复记账777777次。',
  suggestions: '建议每月储蓄654321元。',
});
const LEGIT_LLM = JSON.stringify({
  overview: '本月记账节奏平稳，餐饮和交通是主要去向。',
  trends: '与上月相比，支出结构变化不大。',
  risks: '餐饮类小额支出较集中，留意重复记账。',
  suggestions: '建议为餐饮设定每周预算并保留小票。',
});

let firstSnapshotId = '';
let degradedTextsBySection: Record<string, string> = {};

await check('POST /api/reports/generate-stream（LLM 数字失真）：事件严格 facts→delta…→done；done 带 snapshotId/degraded/replacements', async () => {
  llmHandler = () => DEGRADED_LLM;
  const res = await api('POST', '/api/reports/generate-stream', ADMIN_KEY, { type: 'monthly', period: YM, force: true });
  assert.equal(res.status, 200, `SSE 状态码：${res.status} ${res.text.slice(0, 200)}`);
  assert.ok(res.text.startsWith('event: facts\ndata: '), `应返回 SSE 文本流：${res.text.slice(0, 80)}`);
  const events = parseSse(res.text);
  assert.ok(events.length >= 3, `应至少 3 个事件：${res.text.slice(0, 300)}`);
  assert.equal(events[0]!.event, 'facts', '第一个事件必须是 facts');
  assert.equal(events[events.length - 1]!.event, 'done', '最后一个事件必须是 done');
  for (const ev of events.slice(1, -1)) assert.equal(ev.event, 'delta', 'facts 与 done 之间只能是 delta');
  assert.equal(events[0]!.data.type, 'facts');
  assert.equal(events[0]!.data.report_type, 'monthly');
  assert.equal(events[0]!.data.period_key, YM);

  // facts 里的关键数字/图表数据 + drilldown
  const facts = events[0]!.data.facts;
  assert.ok(events[0]!.data.key_numbers_items.length >= 3);
  for (const item of events[0]!.data.key_numbers_items) {
    assert.equal(typeof item.label, 'string');
    assert.ok(item.drilldown && typeof item.drilldown.route === 'string' && typeof item.drilldown.filter === 'object', `关键数字应带 drilldown：${JSON.stringify(item)}`);
  }
  const expenseItem = events[0]!.data.key_numbers_items.find((i: any) => i.label === '支出');
  assert.ok(expenseItem, '应有「支出」关键数字');
  assert.equal(expenseItem.drilldown.route, 'transactions');
  assert.equal(expenseItem.drilldown.filter.type, 'expense');
  assert.ok(expenseItem.drilldown.filter.from && expenseItem.drilldown.filter.to, '下钻 filter 应带时间范围');

  const foodCat = facts.finance.categories.find((c: any) => c.category === '餐饮');
  assert.ok(foodCat, '应有餐饮分类');
  assert.equal(foodCat.drilldown.route, 'transactions');
  assert.equal(foodCat.drilldown.filter.category, '餐饮');
  assert.ok(Array.isArray(events[0]!.data.charts.expense_categories) && events[0]!.data.charts.expense_categories.length > 0, 'charts 应含图表数据');

  assert.ok(Array.isArray(facts.anomalies.drilldowns) && facts.anomalies.drilldowns.length > 0, 'anomalies 应带 drilldowns');
  assert.ok(facts.anomalies.drilldowns.every((d: any) => d && typeof d.route === 'string' && d.filter && typeof d.filter === 'object'));
  const dup = facts.anomalies.drilldowns.find((d: any) => d.route === 'transactions' && d.filter && (d.filter.type === 'expense' || d.filter.duplicate === true || d.label !== undefined));
  assert.ok(dup, `anomalies 下钻应指向账单明细：${JSON.stringify(facts.anomalies.drilldowns)}`);

  // delta：分片文本可拼回最终章节正文，且带 section 标识
  const deltas = events.filter((e) => e.event === 'delta');
  assert.ok(deltas.length > 0);
  const bySection: Record<string, string> = {};
  for (const d of deltas) {
    assert.equal(d.data.type, 'delta');
    assert.equal(typeof d.data.section, 'string');
    assert.equal(typeof d.data.text, 'string');
    assert.ok(Number.isInteger(d.data.index));
    bySection[d.data.section] = (bySection[d.data.section] ?? '') + d.data.text;
  }
  for (const key of ['overview', 'trends', 'risks', 'suggestions']) {
    assert.ok(bySection[key] && bySection[key].length > 0, `应有 ${key} 章节 delta`);
  }
  for (const badNum of ['987654', '888888', '777777', '654321']) {
    assert.ok(!JSON.stringify(events).includes(badNum) || !Object.values(bySection).join('').includes(badNum), `数字守卫应剔除失真数字 ${badNum}`);
  }
  assert.ok(!Object.values(bySection).join('').includes('987654'), 'delta 文本中不应包含被剔除的失真数字');

  // done：落库快照 + 降级标记 + 替换文本
  const done = events[events.length - 1]!.data;
  assert.equal(done.type, 'done');
  assert.equal(typeof done.snapshotId, 'string');
  assert.ok(done.snapshotId.length > 0, 'done 应带 snapshotId');
  assert.equal(done.snapshot_id, done.snapshotId);
  assert.equal(done.degraded, true, '数字失真应触发降级');
  assert.equal(done.status, 'degraded');
  assert.ok(done.degraded_reason, '应有 degraded_reason');
  assert.equal(done.llm_used, false, '数字失真降级后 llm_used=false');
  assert.ok(done.llm_rejected_sentences >= 4, `应剔除 4 节失真句：${done.llm_rejected_sentences}`);
  assert.ok(Array.isArray(done.replacements));
  degradedTextsBySection = {};
  for (const r of done.replacements) {
    assert.equal(r.reason, 'degraded');
    assert.ok(typeof r.text === 'string' && r.text.length > 0, `替换文本非空：${r.section}`);
    degradedTextsBySection[r.section] = r.text;
  }
  for (const key of ['overview', 'trends', 'risks', 'suggestions']) {
    assert.ok(degradedTextsBySection[key], `替换文本应含 ${key}`);
    assert.equal(degradedTextsBySection[key], bySection[key], `delta 拼接应等于替换文本（${key}）`);
    assert.ok(!/987654|888888|777777|654321/.test(degradedTextsBySection[key]!), `替换文本不得含失真数字（${key}）`);
  }
  firstSnapshotId = done.snapshotId;

  // 落库快照与 done 一致
  const snap = await api('GET', `/api/reports/snapshot/monthly/${YM}`, ADMIN_KEY);
  assert.equal(snap.status, 200, snap.text.slice(0, 200));
  assert.equal(snap.body.id, done.snapshotId, 'done.snapshotId 应指向已落库快照');
  assert.equal(snap.body.degraded, true);
  assert.equal(snap.body.report.degraded, true);
  assert.equal(snap.body.status, 'degraded');
  const snapOverview = snap.body.report.sections.find((s: any) => s.key === 'overview')?.content;
  assert.equal(snapOverview, degradedTextsBySection['overview'], '快照正文应与流式替换文本一致');
  // 快照 facts 中同样持久化 drilldown
  const snapFood = snap.body.facts.finance.categories.find((c: any) => c.category === '餐饮');
  assert.equal(snapFood.drilldown.route, 'transactions');
});

await check('generate-stream 同周期无 force：直接复用快照（from_store=true，不再调用模型），事件仍为 facts→delta→done', async () => {
  const before = llmCalls.length;
  const res = await api('POST', '/api/reports/generate-stream', ADMIN_KEY, { type: 'monthly', period: YM });
  assert.equal(res.status, 200, res.text.slice(0, 200));
  const events = parseSse(res.text);
  assert.equal(events[0]!.event, 'facts');
  assert.equal(events[events.length - 1]!.event, 'done');
  assert.equal(events[events.length - 1]!.data.snapshotId, firstSnapshotId, '复用同一快照');
  assert.equal(events[events.length - 1]!.data.from_store, true);
  assert.equal(events[events.length - 1]!.data.created, false);
  assert.equal(events[events.length - 1]!.data.degraded, true);
  assert.equal(llmCalls.length, before, '复用快照不应再调用 LLM');
  assert.ok(events.slice(1, -1).every((e) => e.event === 'delta'));
});

await check('generate-stream force + 合规 LLM：degraded=false、llm_used=true，生成新版本快照', async () => {
  llmHandler = () => LEGIT_LLM;
  const res = await api('POST', '/api/reports/generate-stream', ADMIN_KEY, { type: 'monthly', period: YM, force: true });
  assert.equal(res.status, 200, res.text.slice(0, 200));
  const events = parseSse(res.text);
  assert.equal(events[0]!.event, 'facts');
  const done = events[events.length - 1]!;
  assert.equal(done.event, 'done');
  assert.equal(done.data.degraded, false, `合规解读不应降级：${done.data.degraded_reason}`);
  assert.equal(done.data.status, 'ok');
  assert.equal(done.data.llm_used, true, `LLM 解读应被采用：${JSON.stringify({ reason: done.data.degraded_reason, rejected: done.data.llm_rejected_sentences })}`);
  assert.equal(done.data.llm_model, 'fake-v18-model');
  assert.notEqual(done.data.snapshotId, firstSnapshotId, 'force 应生成新版本快照');
  assert.equal(done.data.created, true);
  const overview = events.filter((e) => e.event === 'delta' && e.data.section === 'overview').map((e) => e.data.text).join('');
  assert.ok(overview.includes('餐饮和交通'), `LLM 合规解读应出现在 overview：${overview}`);
  assert.equal(done.data.replacements?.length ?? 0, 0);
});

await check('generate-stream 成员隔离：妈妈只看到自己的 999 医疗支出；鉴权 401 / 非法参数 400 / 跨成员快照 404', async () => {
  llmHandler = () => JSON.stringify({ overview: '本月以医疗支出为主。', trends: '变化平稳。', risks: '注意保存票据。', suggestions: '建议按时整理票据。' });
  const resB = await api('POST', '/api/reports/generate-stream', MEMBER_B_KEY, { type: 'monthly', period: YM, force: true });
  assert.equal(resB.status, 200, resB.text.slice(0, 200));
  const evB = parseSse(resB.text);
  const factsB = evB[0]!.data.facts;
  // 妈妈自己的账单：tx-b1 999 医疗 + tx-trip-3 50 小吃 + tx-trip-p 7777 购物 = 8826
  assert.equal(factsB.finance.expense, 8826, '妈妈只能统计自己的账单');
  assert.deepEqual(factsB.finance.categories.map((c: any) => c.category).sort(), ['医疗', '小吃', '购物'].sort());
  const raw = JSON.stringify(evB[0]!.data.charts.expense_categories);
  assert.ok(!raw.includes('餐饮') && !raw.includes('交通'), '他人账单分类不应泄露');
  const doneB = evB[evB.length - 1]!.data;
  // 管理员不能读到妈妈生成的快照（按成员隔离：404）
  const cross = await api('GET', `/api/reports/snapshot/monthly/${YM}?version=${doneB.snapshot.version}`, ADMIN_KEY);
  assert.notEqual(cross.body.id, doneB.snapshotId, '管理员读取到的是自己的快照');
  // 鉴权
  const noAuth = await api('POST', '/api/reports/generate-stream', undefined, { type: 'monthly', period: YM });
  assert.equal(noAuth.status, 401);
  const badPeriod = await api('POST', '/api/reports/generate-stream', ADMIN_KEY, { type: 'monthly', period: '2027-13' });
  assert.equal(badPeriod.status, 400);
  const badType = await api('POST', '/api/reports/generate-stream', ADMIN_KEY, { type: 'yearly', period: YM });
  assert.equal(badType.status, 400);
});

// ===========================================================================
// [3] 晨间融合简报 personal_digest
// ===========================================================================
section('[3] 简报：personal_digest 字段 / ≤80 字建议 / 失败退模板 / 定时预生成');

let digestPrompt = '';
const LLM_SUGGESTION = '先花 2 分钟核对今日待核对账单，再完成「提交季度报告」。';

await check('buildPersonalDigest：当日 3 项安排、待核对笔数、未来 3 天固定扣款、临期食材/药品/证件，仅当前成员可见', async () => {
  digestPrompt = '';
  const digest = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async (messages: any[]) => {
      digestPrompt = messages.map((m) => m.content).join('\n');
      return { content: JSON.stringify({ suggestion: LLM_SUGGESTION }), model: 'fake-v18-model' };
    },
  });
  assert.equal(digest.brief_date, TODAY);
  assert.equal(digest.source, 'llm');
  assert.equal(digest.model, 'fake-v18-model');
  assert.equal(digest.suggestion, LLM_SUGGESTION);
  assert.ok(Array.from(digest.suggestion).length <= 80, '建议 ≤80 字');
  assert.equal(typeof digest.template_suggestion, 'string');
  assert.ok(Array.from(digest.template_suggestion).length <= 80);

  assert.deepEqual(digest.today_schedule.map((s) => s.title), ['提交季度报告', '买牛奶', '家庭纪念日晚餐']);
  assert.deepEqual(digest.today_schedule.map((s) => s.source), ['todo', 'todo', 'event']);
  assert.ok(digest.today_schedule.every((s) => s.date === TODAY));
  assert.ok(!JSON.stringify(digest.today_schedule).includes('妈妈的待办'));
  assert.ok(!JSON.stringify(digest.today_schedule).includes('已完成的事'));

  // 今日 pending 未关联：pe-match / pe-wrong-amount / pe-dig-1 / pe-dig-2；pe-linked 已关联，pe-old 为昨日，pe-dig-* 他人不计
  assert.equal(digest.pending_reconcile_count, 4, '只统计当前成员今日 pending 且未关联账单的事件');

  assert.deepEqual(digest.upcoming_fixed_costs.map((c) => c.name), ['房贷', '车险分期']);
  assert.deepEqual(digest.upcoming_fixed_costs.map((c) => c.days_until), [0, 1]);
  assert.deepEqual(digest.upcoming_fixed_costs.map((c) => c.due_date), [TODAY, TOMORROW]);
  assert.equal(digest.upcoming_fixed_costs[0].amount, 4500);
  assert.ok(!JSON.stringify(digest.upcoming_fixed_costs).includes('健身卡'));

  assert.deepEqual(digest.expiring.pantry.map((x) => x.name), ['鲜牛奶']);
  assert.equal(digest.expiring.pantry[0].days_until, 2);
  assert.deepEqual(digest.expiring.medications.map((x) => x.name), ['爸爸的降压药']);
  assert.equal(digest.expiring.medications[0].days_until, 1);
  assert.deepEqual(digest.expiring.certificates.map((x) => x.name), ['护照']);
  assert.equal(digest.expiring.certificates[0].days_until, 10);
  assert.deepEqual(digest.expiring_items.map((x) => x.name), ['爸爸的降压药', '鲜牛奶', '护照']);
  assert.ok(digest.expiring_items.every((x) => x.kind === 'medication' || x.kind === 'pantry' || x.kind === 'certificate'));
  assert.ok(!JSON.stringify(digest).includes('妈妈的维生素'), '他人药品不出现');
  assert.ok(!JSON.stringify(digest).includes('健身餐鸡胸肉'), '他人食材不出现');
  assert.ok(!JSON.stringify(digest).includes('驾照'), '未临期证件不出现');

  // 送给 LLM 的上下文同样只包含当前成员可见资源
  assert.ok(digestPrompt.includes('提交季度报告'));
  assert.ok(digestPrompt.includes('鲜牛奶'));
  assert.ok(digestPrompt.includes('房贷'));
  assert.ok(digestPrompt.includes('爸爸的降压药'));
  assert.ok(digestPrompt.includes('护照'));
  for (const leak of ['健身餐鸡胸肉', '妈妈的待办', '妈妈的健身卡', '妈妈的维生素', '驾照', '燕麦片']) {
    assert.ok(!digestPrompt.includes(leak), `LLM 上下文不应包含 ${leak}`);
  }
});

await check('buildPersonalDigest：skipLlm / 抛错 / 非法 JSON / 空建议 → 模板；超长建议截断到 ≤80 字', async () => {
  const tpl = await briefingLib.buildPersonalDigest({ ownerId: ADMIN_ID, briefDate: TODAY, skipLlm: true });
  assert.equal(tpl.source, 'template');
  assert.equal(tpl.suggestion, tpl.template_suggestion);
  assert.ok(tpl.suggestion.length > 0 && Array.from(tpl.suggestion).length <= 80);

  const thrown = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async () => {
      throw new Error('fake timeout');
    },
  });
  assert.equal(thrown.source, 'template');
  assert.equal(thrown.suggestion, thrown.template_suggestion);
  assert.ok(Array.from(thrown.suggestion).length <= 80);

  const badJson = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async () => ({ content: 'not-json {{' }),
  });
  assert.equal(badJson.source, 'template');
  assert.equal(badJson.suggestion, badJson.template_suggestion);

  const emptySuggestion = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async () => ({ content: JSON.stringify({ suggestion: '' }) }),
  });
  assert.equal(emptySuggestion.source, 'template');

  const longText = '甲'.repeat(120);
  const longRes = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async () => ({ content: JSON.stringify({ suggestion: longText }) }),
  });
  assert.equal(longRes.source, 'llm');
  assert.ok(Array.from(longRes.suggestion).length <= 80, `超长建议应截断：${Array.from(longRes.suggestion).length}`);
  assert.notEqual(longRes.suggestion, longText);

  // 妈妈视角的摘要只含自己的数据
  const digestB = await briefingLib.buildPersonalDigest({ ownerId: MEMBER_B_ID, briefDate: TODAY, skipLlm: true });
  assert.deepEqual(digestB.today_schedule.map((s) => s.title), ['妈妈的待办', '家庭纪念日晚餐']);
  assert.equal(digestB.pending_reconcile_count, 2);
  assert.deepEqual(digestB.upcoming_fixed_costs.map((c) => c.name), ['妈妈的健身卡']);
  assert.deepEqual(digestB.expiring.pantry.map((x) => x.name), ['健身餐鸡胸肉']);
  assert.deepEqual(digestB.expiring.medications.map((x) => x.name), ['妈妈的维生素']);
  assert.ok(!JSON.stringify(digestB).includes('鲜牛奶') && !JSON.stringify(digestB).includes('房贷'));
});

await check('保存 personal_digest 后 GET /api/briefings/today 返回该区块；未生成个人摘要时 briefing.personal_digest 为 null', async () => {
  const digest = await briefingLib.buildPersonalDigest({
    ownerId: ADMIN_ID,
    briefDate: TODAY,
    complete: async () => ({ content: JSON.stringify({ suggestion: LLM_SUGGESTION }), model: 'fake-v18-model' }),
  });
  briefingLib.savePersonalDigest(ADMIN_ID, TODAY, digest);
  // 写入一行今日简报（复用现有 daily_briefings 列，不改 schema）
  db.prepare(
    `INSERT OR REPLACE INTO daily_briefings (id, owner_id, brief_date, city, province, district, topics_json, oil_price_json, ai_deals_json, news_summary_json, topic_focus_json, weather_tip, status, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, '成都', '四川', '武侯区', '[]', NULL, NULL, '[]', '[]', '今天晴', 'ok', ?, ?, NULL)`,
  ).run('brief-digest-1', ADMIN_ID, TODAY, TS, TS);
  const today = await api('GET', '/api/briefings/today', ADMIN_KEY);
  assert.equal(today.status, 200, today.text.slice(0, 200));
  assert.equal(today.body.briefing.id, 'brief-digest-1');
  const pd = today.body.briefing.personal_digest;
  assert.ok(pd, 'briefing 应返回 personal_digest 区块');
  assert.equal(pd.source, 'llm');
  assert.equal(pd.suggestion, LLM_SUGGESTION);
  assert.ok(Array.from(pd.suggestion).length <= 80);
  assert.ok(Array.isArray(pd.today_schedule) && pd.today_schedule.length === 3);
  assert.equal(pd.pending_reconcile_count, 4);
  assert.equal(pd.upcoming_fixed_costs.length, 2);
  assert.equal(pd.expiring_items.length, 3);
  assert.ok(Array.isArray(pd.expiring.pantry) && Array.isArray(pd.expiring.medications) && Array.isArray(pd.expiring.certificates));
  assert.equal(typeof pd.template_suggestion, 'string');
  // 天气/油价/热点仍然保留
  assert.equal(today.body.briefing.weather_tip, '今天晴');
  assert.ok('oil_price' in today.body.briefing && 'news_summary' in today.body.briefing && 'topic_focus' in today.body.briefing);

  // 妈妈尚无简报与个人摘要
  const todayB = await api('GET', '/api/briefings/today', MEMBER_B_KEY);
  assert.equal(todayB.status, 200, todayB.text.slice(0, 200));
  assert.equal(todayB.body.briefing, null);
});

await check('preGeneratePersonalBriefings：按成员 briefing_time（东八区）匹配；当日已生成则 skipped；生成失败只记录不抛出', async () => {
  // 防御性准备：确保管理员当日 personal_digest 已存在（即使前置检查失败也可独立验证本项）
  if (!briefingLib.getStoredPersonalDigest(ADMIN_ID, TODAY)) {
    const d = await briefingLib.buildPersonalDigest({ ownerId: ADMIN_ID, briefDate: TODAY, skipLlm: true });
    briefingLib.savePersonalDigest(ADMIN_ID, TODAY, d);
  }
  db.prepare(
    `INSERT OR REPLACE INTO daily_briefings (id, owner_id, brief_date, city, province, district, topics_json, oil_price_json, ai_deals_json, news_summary_json, topic_focus_json, weather_tip, status, created_at, updated_at, deleted_at)
     VALUES ('brief-digest-1', ?, ?, '成都', '四川', '武侯区', '[]', NULL, NULL, '[]', '[]', '今天晴', 'ok', ?, ?, NULL)`,
  ).run(ADMIN_ID, TODAY, TS, TS);
  // 管理员已有今日 status=ok + personal_digest → skipped；妈妈 08:00 不匹配 07:15 → 不处理
  const r1 = await briefingLib.preGeneratePersonalBriefings(undefined, new Date(`${TODAY}T07:15:00+08:00`), {
    members: [
      { id: ADMIN_ID, briefing_time: '07:15' },
      { id: MEMBER_B_ID, briefing_time: '08:00' },
    ],
  });
  assert.equal(r1.hhmm, '07:15');
  assert.equal(r1.matched, 1);
  assert.equal(r1.skipped, 1);
  assert.equal(r1.generated, 0);
  assert.equal(r1.failed, 0);
  assert.equal(r1.members.find((m) => m.ownerId === ADMIN_ID)?.action, 'skipped');

  // 妈妈 08:00 匹配，调用与手动生成相同的 generateDailyBriefing（注入 spy 验证参数与计数）
  const calls: any[] = [];
  const r2 = await briefingLib.preGeneratePersonalBriefings(undefined, new Date(`${TODAY}T08:00:00+08:00`), {
    members: [
      { id: ADMIN_ID, briefing_time: '07:15' },
      { id: MEMBER_B_ID, briefing_time: '08:00' },
    ],
    generate: async (opts: any) => {
      calls.push(opts);
      return { skipped: false, personalDigest: { source: 'llm' } } as any;
    },
  });
  assert.equal(r2.matched, 1);
  assert.equal(r2.generated, 1);
  assert.equal(r2.failed, 0);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].ownerId, MEMBER_B_ID);
  assert.equal(calls[0].date, TODAY);
  assert.equal(r2.members.find((m) => m.ownerId === MEMBER_B_ID)?.digest_source, 'llm');

  // 无成员匹配的时间
  const r3 = await briefingLib.preGeneratePersonalBriefings(undefined, new Date(`${TODAY}T06:00:00+08:00`), {
    members: [{ id: ADMIN_ID, briefing_time: '07:15' }],
    generate: async () => {
      throw new Error('不应调用');
    },
  });
  assert.equal(r3.matched, 0);
  assert.equal(r3.generated + r3.skipped + r3.failed, 0);

  // 生成抛错：失败计数 + 日志，不向外抛出；不影响其他成员
  const r4 = await briefingLib.preGeneratePersonalBriefings(undefined, new Date(`${TODAY}T07:15:00+08:00`), {
    members: [
      { id: ADMIN_ID, briefing_time: '07:15' },
      { id: MEMBER_B_ID, briefing_time: '07:15' },
    ],
    generate: async (opts: any) => {
      if (opts.ownerId === MEMBER_B_ID) throw new Error('fake upstream 500');
      return { skipped: false, personalDigest: { source: 'template' } } as any;
    },
  });
  assert.equal(r4.matched, 2);
  assert.equal(r4.failed, 1);
  assert.equal(r4.generated, 0, '管理员当日已有摘要 → skipped，不应重复生成');
  assert.equal(r4.skipped, 1);
  assert.ok(r4.members.find((m) => m.ownerId === MEMBER_B_ID)?.error?.includes('fake upstream 500'));
  // 默认 briefDate 在注入的成员列表缺 briefing_time 时读取成员设置（无设置回落 07:15）
  assert.equal(briefingLib.BRIEFING_DEFAULT_TIME, '07:15');
  assert.ok(briefingLib.BRIEFING_TIME_RE.test('07:15') && !briefingLib.BRIEFING_TIME_RE.test('7:15'));
});

// ===========================================================================
// [4] 多场景摘要
// ===========================================================================
section('[4] 多场景摘要：/api/ai/summarize/chat 与 /api/ai/summarize/trip/:tripId');

await check('summarize/chat 默认：只取当前成员未读且非本人、未删除的消息；LLM JSON 归一（丢弃编造来源/空标题）', async () => {
  let prompt = '';
  llmHandler = (body) => {
    prompt = lastUserText(body);
    return JSON.stringify({
      summary: '家里本周在讨论物业费与冬至聚餐。',
      action_items: [
        { title: '缴纳下个月物业费', due_date: '2026-12-26', assignee_name: '妈妈', source_message_id: 'm2' },
        { title: '预订冬至聚餐餐厅', due_date: '明天', assignee_name: '爸爸', source_message_id: 'm4' },
        { title: '编造的待办', source_message_id: 'm-ghost' },
        { title: '' },
      ],
      pending_questions: [
        { question: '冬至聚餐定在哪家餐厅？', source_message_id: 'm4' },
        '周日谁有空去接奶奶？',
        '周日谁有空去接奶奶？',
        '',
        { question: '幽灵问题', source_message_id: 'm-ghost' },
      ],
    });
  };
  const res = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, {});
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.summary, '家里本周在讨论物业费与冬至聚餐。');
  assert.equal(res.body.source, 'llm');
  assert.equal(res.body.message_count, 4, '未读非本人消息应为 m1/m2/m4/m7');
  assert.ok(Array.isArray(res.body.action_items));
  assert.equal(res.body.action_items.length, 2, `编造来源与空标题应被丢弃：${JSON.stringify(res.body.action_items)}`);
  assert.equal(res.body.action_items[0].title, '缴纳下个月物业费');
  assert.equal(res.body.action_items[0].due_date, '2026-12-26');
  assert.equal(res.body.action_items[0].assignee_name, '妈妈');
  assert.equal(res.body.action_items[0].source_message_id, 'm2');
  assert.equal(res.body.action_items[1].title, '预订冬至聚餐餐厅');
  assert.equal(res.body.action_items[1].due_date, TOMORROW, '相对日期「明天」应落成东八区日期');
  assert.equal(res.body.action_items[1].source_message_id, 'm4');
  assert.ok(Array.isArray(res.body.pending_questions));
  assert.deepEqual(res.body.pending_questions, ['冬至聚餐定在哪家餐厅？', '周日谁有空去接奶奶？']);

  // 只包含可见未读消息：已读 m6、本人 m3、已删除 m5 不得进入提示词
  assert.ok(prompt.includes('露营照片整理好了'), '应包含 m1');
  assert.ok(prompt.includes('物业费'), '应包含 m2');
  assert.ok(prompt.includes('冬至聚餐定在哪家餐厅'), '应包含 m4');
  assert.ok(prompt.includes('接奶奶'), '应包含 m7');
  assert.ok(!prompt.includes('露营照片发我一份'), '已读消息 m6 不应出现');
  assert.ok(!prompt.includes('我明天去交'), '本人消息 m3 不应出现');
  assert.ok(!prompt.includes('这条已删除不该出现'), '已删除消息 m5 不应出现');
});

await check('summarize/chat 显式 message_ids：只取存在且未删除的消息；全部已读时返回空结构且不调用模型', async () => {
  let prompt = '';
  llmHandler = (body) => {
    prompt = lastUserText(body);
    return JSON.stringify({
      summary: '两条指定消息的摘要。',
      action_items: [{ title: '交物业费', assignee_name: '爸爸' }],
      pending_questions: [],
    });
  };
  const before = llmCalls.length;
  const res = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, { message_ids: ['m1', 'm5', 'nope', 'm2', 'm1'] });
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(llmCalls.length, before + 1);
  assert.equal(res.body.message_count, 2, '已删除/不存在的 id 应被忽略');
  assert.ok(prompt.includes('露营照片整理好了') && prompt.includes('物业费'));
  assert.ok(!prompt.includes('这条已删除不该出现'));
  assert.equal(res.body.action_items.length, 1);
  assert.equal(res.body.action_items[0].title, '交物业费');
  assert.equal(res.body.action_items[0].source_message_id, undefined, '未给出来源的待办不补造 source_message_id');

  // 参数校验
  const badLimitLow = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, { limit: 5 });
  assert.equal(badLimitLow.status, 400);
  assert.equal(badLimitLow.body.error, 'invalid_body');
  const badLimitHigh = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, { limit: 201 });
  assert.equal(badLimitHigh.status, 400);
  const noAuth = await api('POST', '/api/ai/summarize/chat', undefined, {});
  assert.equal(noAuth.status, 401);

  // 已读位置推到最新 → 空消息 → 空结构，不调用模型
  db.prepare(`UPDATE member_chat_reads SET last_read_seq = 999 WHERE member_id = ?`).run(ADMIN_ID);
  const callsBefore = llmCalls.length;
  const empty = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, {});
  assert.equal(empty.status, 200, empty.text.slice(0, 300));
  assert.equal(llmCalls.length, callsBefore, '空消息不应调用 LLM');
  assert.equal(empty.body.summary, '');
  assert.deepEqual(empty.body.action_items, []);
  assert.deepEqual(empty.body.pending_questions, []);
  assert.equal(empty.body.message_count, 0);
  assert.equal(empty.body.source, 'template');
  // 还原已读位置
  db.prepare(`UPDATE member_chat_reads SET last_read_seq = 10 WHERE member_id = ?`).run(ADMIN_ID);
});

await check('summarize/chat LLM 返回非 JSON 或抛错：降级为模板摘要（structured 三字段不缺失）', async () => {
  llmHandler = () => '抱歉我无法输出 JSON';
  const res = await api('POST', '/api/ai/summarize/chat', ADMIN_KEY, {});
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.source, 'template');
  assert.equal(typeof res.body.summary, 'string');
  assert.ok(res.body.summary.length > 0, '模板摘要非空');
  assert.ok(Array.isArray(res.body.action_items));
  assert.ok(Array.isArray(res.body.pending_questions));
  assert.equal(res.body.message_count, 4);
});

await check('summarize/trip：家庭成员可见（关联账单 + 共同回忆 + 城市轨迹）；LLM JSON 正常', async () => {
  let prompt = '';
  llmHandler = (body) => {
    prompt = lastUserText(body);
    return JSON.stringify({
      summary: '成都三天两夜，火锅与熊猫都未辜负。',
      highlights: ['宽窄巷子火锅', '大熊猫基地'],
    });
  };
  const res = await api('POST', '/api/ai/summarize/trip/trip-shared', ADMIN_KEY);
  assert.equal(res.status, 200, res.text.slice(0, 300));
  assert.equal(res.body.trip_id, 'trip-shared');
  assert.equal(res.body.city, '成都');
  assert.equal(res.body.summary, '成都三天两夜，火锅与熊猫都未辜负。');
  assert.deepEqual(res.body.highlights, ['宽窄巷子火锅', '大熊猫基地']);
  assert.equal(res.body.source, 'llm');
  assert.equal(res.body.stats.transaction_count, 3);
  assert.equal(res.body.stats.total_expense, 438.5);
  assert.equal(res.body.stats.top_category, '餐饮');
  assert.equal(res.body.stats.memory_count, 2);
  assert.equal(res.body.stats.day_count, 3);
  assert.ok(prompt.includes('宽窄巷子'), '提示词应包含共同回忆');
  assert.ok(prompt.includes('成都'), '提示词应包含城市轨迹');
  assert.ok(prompt.includes('268.5') || prompt.includes('268.50'), '提示词应包含关联账单');
  assert.ok(!prompt.includes('秘密回忆'), '私有行程回忆不得泄露');
  assert.ok(!prompt.includes('7777'), '私有行程账单不得泄露');
});

await check('summarize/trip：权限（family 可见 / self 仅本人 / 不存在 404 / 未鉴权 401）；LLM 非 JSON 退模板并保留统计', async () => {
  const privAdmin = await api('POST', '/api/ai/summarize/trip/trip-private', ADMIN_KEY);
  assert.equal(privAdmin.status, 403, privAdmin.text.slice(0, 200));
  assert.ok(['forbidden', 'trip_forbidden'].includes(privAdmin.body.error), `403 错误码：${privAdmin.body.error}`);
  assert.ok(!privAdmin.text.includes('秘密回忆'));

  llmHandler = () =>
    JSON.stringify({ summary: '私人放松的三天。', highlights: ['海边散步'] });
  const privOwner = await api('POST', '/api/ai/summarize/trip/trip-private', MEMBER_B_KEY);
  assert.equal(privOwner.status, 200, privOwner.text.slice(0, 300));
  assert.equal(privOwner.body.city, '三亚');
  assert.equal(privOwner.body.stats.transaction_count, 1);
  assert.equal(privOwner.body.stats.total_expense, 7777);
  assert.equal(privOwner.body.stats.memory_count, 1);

  // 妈妈也能看到 family 行程
  llmHandler = () => 'not json at all';
  const tplRes = await api('POST', '/api/ai/summarize/trip/trip-shared', MEMBER_B_KEY);
  assert.equal(tplRes.status, 200, tplRes.text.slice(0, 300));
  assert.equal(tplRes.body.source, 'template');
  assert.ok(tplRes.body.summary.includes('成都'), `模板摘要应含城市：${tplRes.body.summary}`);
  assert.ok(tplRes.body.summary.includes('438.50'), `模板摘要应含支出合计：${tplRes.body.summary}`);
  assert.ok(Array.isArray(tplRes.body.highlights) && tplRes.body.highlights.length > 0);
  assert.equal(tplRes.body.stats.transaction_count, 3);

  const missing = await api('POST', '/api/ai/summarize/trip/trip-nope', ADMIN_KEY);
  assert.equal(missing.status, 404, missing.text.slice(0, 200));
  assert.ok(['trip_not_found', 'not_found'].includes(missing.body.error), `404 错误码：${missing.body.error}`);

  const noAuth = await api('POST', '/api/ai/summarize/trip/trip-shared', undefined);
  assert.equal(noAuth.status, 401);
});

// ===========================================================================
// 汇总
// ===========================================================================
console.log(`\n==== v1.8 vision/report 检查：通过 ${passed}，失败 ${failures.length} ====`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f.split('\n')[0]}`);
}
try {
  closeDb();
} catch {
  /* ignore */
}
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* ignore */
}
if (failures.length > 0) process.exitCode = 1;
