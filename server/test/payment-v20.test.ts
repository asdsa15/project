/**
 * LifeOS v2.0 自动记账分类决策链 / 待核对联动集成测试
 * 运行：cd server && npx tsx --test test/payment-v20.test.ts
 *
 * 覆盖：
 *  - 用户规则覆盖解析器猜测（kind/counterparty/category_source='rule'）
 *  - category_source 流转（显式分类默认 user / parser 保留 / 用户修改→user）
 *  - 历史同类决策（同 counterparty 已确认可信分类 → history；不信任 parser 猜测）
 *  - 核对学习写规则 + category_learning_log 审计日志 + POST /api/txn-rules/learn
 *  - pending 自动待办（auto_bill / bill-pending:<txnId>）与确认/软删自动完成（幂等）
 *  - 真实/营销短信样例：模拟解析器输出入账（规则覆盖、事件 resolve 自动分类）
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-payment-v20-test-'));
const ADMIN_KEY = 'lof_pv20_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'payment-v20.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { shanghaiToday } = await import('../src/lib/recurring.js');
const textParse = await import('../src/lib/payment-text-parse.js');

type Member = { id: string; name: string; role: string; key: string };
type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const adminRow = findMemberByKey(ADMIN_KEY)!;
const admin: Member = { id: adminRow.id, name: adminRow.name, role: adminRow.role, key: ADMIN_KEY };

test.after(async () => {
  try {
    await app.close();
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

async function call(method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE', url: string, payload?: unknown): Promise<{ status: number; body: Json }> {
  const headers: Record<string, string> = { 'x-api-key': admin.key };
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({ method, url, headers, ...(payload !== undefined ? { payload: payload as Json } : {}) });
  let body: Json = null;
  try {
    body = res.body ? res.json() : null;
  } catch {
    body = res.body;
  }
  return { status: res.statusCode, body };
}

const txnRow = (id: string): Json => db.prepare('SELECT * FROM transactions WHERE id = ?').get(id) as Json;
const todosFor = (id: string): Json[] =>
  db.prepare('SELECT * FROM todos WHERE source_key = ? AND deleted_at IS NULL').all(`bill-pending:${id}`) as Json[];
let seq = 0;
const uid = (p: string): string => `${p}-${++seq}`;

test('规则覆盖解析器猜测：auto_notification + category_source=parser 被用户规则改写为 rule 并累加 hit_count', async () => {
  const ruleRes = await call('POST', '/api/txn-rules', {
    name: '星巴克',
    keyword: '星巴克',
    category: '餐饮·咖啡',
    match_field: 'counterparty',
    priority: 50,
  });
  assert.equal(ruleRes.status, 201, JSON.stringify(ruleRes.body));
  const ruleId = ruleRes.body.rule.id as string;

  const id = uid('parser-guess');
  const r = await call('PUT', '/api/transactions', {
    id,
    amount: 32.5,
    type: 'expense',
    kind: 'payment',
    counterparty: '星巴克(国贸店)',
    category: '购物',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'confirmed',
    occurred_at: '2026-12-21T02:00:00.000Z',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const row = txnRow(id);
  assert.equal(row.category, '餐饮·咖啡', '用户规则优先于解析器猜测');
  assert.equal(row.category_source, 'rule');
  assert.equal(row.kind, 'payment');
  assert.equal(row.counterparty, '星巴克(国贸店)');
  const rule = db.prepare('SELECT hit_count FROM transaction_rules WHERE id = ?').get(ruleId) as Json;
  assert.equal(rule.hit_count, 1);

  // 规则来源的分类不应被再次 apply 重复处理
  const apply = await call('POST', '/api/txn-rules/apply');
  assert.equal(apply.status, 200);
  assert.equal(apply.body.applied, 0);
});

test('category_source：显式分类默认 user 且不被规则覆盖；parser 来源保留；llm 保留', async () => {
  const id1 = uid('explicit');
  await call('PUT', '/api/transactions', {
    id: id1,
    amount: 18,
    type: 'expense',
    counterparty: '星巴克',
    category: '我的自选',
    occurred_at: '2026-12-21T03:00:00.000Z',
  });
  let row = txnRow(id1);
  assert.equal(row.category, '我的自选', '显式分类不得被规则覆盖');
  assert.equal(row.category_source, 'user');

  // 更新其他字段（不带 category）后仍保持 user 分类
  await call('PUT', '/api/transactions', { id: id1, note: '改个备注' });
  row = txnRow(id1);
  assert.equal(row.category, '我的自选');
  assert.equal(row.category_source, 'user');

  // 无规则命中时 parser 分类保留，来源保持 parser（允许未来规则覆盖）
  const id2 = uid('parser-keep');
  await call('PUT', '/api/transactions', {
    id: id2,
    amount: 12,
    type: 'expense',
    kind: 'payment',
    counterparty: '不存在的商户',
    category: '其他',
    category_source: 'parser',
    source: 'auto_notification',
    occurred_at: '2026-12-21T03:05:00.000Z',
  });
  row = txnRow(id2);
  assert.equal(row.category, '其他');
  assert.equal(row.category_source, 'parser');

  // 客户端显式 llm 来源保留
  const id3 = uid('llm-keep');
  await call('PUT', '/api/transactions', {
    id: id3,
    amount: 15,
    type: 'expense',
    kind: 'payment',
    counterparty: '不存在的商户B',
    category: '娱乐',
    category_source: 'llm',
    source: 'auto_notification',
    occurred_at: '2026-12-21T03:10:00.000Z',
  });
  row = txnRow(id3);
  assert.equal(row.category, '娱乐');
  assert.equal(row.category_source, 'llm');
});

test('规则不覆盖 history / rule / user / llm 等已有可信分类来源', async () => {
  const ruleRes = await call('POST', '/api/txn-rules', {
    name: '不覆盖检查商户',
    keyword: '不覆盖检查商户',
    category: '规则新分类',
    match_field: 'counterparty',
    priority: 90,
  });
  assert.equal(ruleRes.status, 201, JSON.stringify(ruleRes.body));
  const cases: Array<[string, string]> = [
    ['history', '历史分类'],
    ['rule', '已有规则分类'],
    ['user', '用户分类'],
    ['llm', '模型分类'],
  ];
  for (const [source, category] of cases) {
    const id = uid(`no-override-${source}`);
    await call('PUT', '/api/transactions', {
      id,
      amount: 21,
      type: 'expense',
      kind: 'payment',
      counterparty: '不覆盖检查商户',
      category,
      category_source: source,
      source: 'auto_notification',
      confirm_status: 'confirmed',
      occurred_at: '2026-12-21T03:20:00.000Z',
    });
    const row = txnRow(id);
    assert.equal(row.category, category, `${source} 来源分类不得被规则覆盖`);
    assert.equal(row.category_source, source, `${source} 来源保持不变`);
  }
});

test('历史同类：同 counterparty 已确认可信分类自动补到新交易；不信任 parser 猜测与 pending', async () => {
  // 先确认一笔 user 来源的历史交易（规则「瑞幸」不存在，因此走历史同类）
  const seedId = uid('history-seed');
  await call('PUT', '/api/transactions', {
    id: seedId,
    amount: 22,
    type: 'expense',
    kind: 'payment',
    counterparty: '瑞幸咖啡',
    category: '餐饮·咖啡',
    category_source: 'user',
    confirm_status: 'confirmed',
    occurred_at: '2026-12-20T02:00:00.000Z',
  });
  const newId = uid('history-new');
  await call('PUT', '/api/transactions', {
    id: newId,
    amount: 19.9,
    type: 'expense',
    kind: 'payment',
    counterparty: '瑞幸咖啡',
    category: '',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'pending',
    occurred_at: '2026-12-21T02:00:00.000Z',
  });
  let row = txnRow(newId);
  assert.equal(row.category, '餐饮·咖啡');
  assert.equal(row.category_source, 'history');

  // 不可信来源（parser）或未确认（pending）的同类交易不能作为历史依据
  const untrustedId = uid('untrusted-seed');
  await call('PUT', '/api/transactions', {
    id: untrustedId,
    amount: 30,
    type: 'expense',
    kind: 'payment',
    counterparty: '陌生小店',
    category: '猜测分类',
    category_source: 'parser',
    confirm_status: 'confirmed',
    occurred_at: '2026-12-20T04:00:00.000Z',
  });
  const pendingSeed = uid('pending-seed');
  await call('PUT', '/api/transactions', {
    id: pendingSeed,
    amount: 31,
    type: 'expense',
    kind: 'payment',
    counterparty: '另一小店',
    category: '待确认分类',
    category_source: 'user',
    confirm_status: 'pending',
    occurred_at: '2026-12-20T05:00:00.000Z',
  });
  const a = uid('untrusted-new');
  await call('PUT', '/api/transactions', {
    id: a,
    amount: 10,
    type: 'expense',
    kind: 'payment',
    counterparty: '陌生小店',
    category: '',
    category_source: 'parser',
    occurred_at: '2026-12-21T05:00:00.000Z',
  });
  row = txnRow(a);
  assert.equal(row.category, '', 'parser 来源历史不可用于自动归类');
  assert.equal(row.category_source, 'parser');

  const b = uid('pending-new');
  await call('PUT', '/api/transactions', {
    id: b,
    amount: 11,
    type: 'expense',
    kind: 'payment',
    counterparty: '另一小店',
    category: '',
    category_source: 'parser',
    occurred_at: '2026-12-21T05:10:00.000Z',
  });
  row = txnRow(b);
  assert.equal(row.category, '', 'pending 历史不可用于自动归类');
});

test('核对即学习：更新交易分类自动写/更新规则 + category_learning_log 审计；POST /api/txn-rules/learn', async () => {
  const id = uid('learn-tx');
  await call('PUT', '/api/transactions', {
    id,
    amount: 45,
    type: 'expense',
    kind: 'payment',
    counterparty: '海底捞',
    category: '',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'pending',
    occurred_at: '2026-12-21T06:00:00.000Z',
  });
  // 用户修改分类 → category_source=user + 学习规则（counterparty）
  const upd = await call('PUT', '/api/transactions', { id, category: '餐饮' });
  assert.ok(upd.status === 200 || upd.status === 201, JSON.stringify(upd.body));
  const row = txnRow(id);
  assert.equal(row.category, '餐饮');
  assert.equal(row.category_source, 'user');

  let rule = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = ?")
    .get(admin.id, '海底捞') as Json;
  assert.ok(rule, '应自动创建 counterparty 规则');
  assert.equal(rule.category, '餐饮');
  assert.equal(rule.enabled, 1);
  assert.ok(rule.priority >= 200, '学习规则优先级应高于默认 100');
  const logs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞' ORDER BY created_at ASC")
    .all(admin.id) as Json[];
  assert.ok(logs.length >= 1);
  assert.equal(logs[logs.length - 1].category, '餐饮');
  assert.equal(logs[logs.length - 1].txn_id, id);
  assert.equal(logs[logs.length - 1].source, 'correction');

  // 再次改分类：同名规则更新而不是新增，审计再写一条
  await call('PUT', '/api/transactions', { id, category: '娱乐' });
  const rules = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = '海底捞'")
    .all(admin.id) as Json[];
  assert.equal(rules.length, 1, '同名规则应更新而非重复创建');
  assert.equal(rules[0].category, '娱乐');
  const logs2 = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞'")
    .all(admin.id) as Json[];
  assert.equal(logs2.length, logs.length + 1);

  // 显式 learn 路由：校验 + 创建/更新 + 返回 rule
  const bad1 = await call('POST', '/api/txn-rules/learn', { counterparty: '某店' });
  assert.equal(bad1.status, 400);
  assert.equal(bad1.body.error, 'invalid_rule');
  const bad2 = await call('POST', '/api/txn-rules/learn', { category: '餐饮' });
  assert.equal(bad2.status, 400);
  const noteLearn = await call('POST', '/api/txn-rules/learn', { note: '微信支付 自动识别 · 喜茶', category: '餐饮' });
  assert.equal(noteLearn.status, 200, JSON.stringify(noteLearn.body));
  assert.equal(noteLearn.body.rule.match_field, 'note');
  assert.equal(noteLearn.body.rule.keyword, '喜茶');
  assert.equal(noteLearn.body.rule.category, '餐饮');
  assert.equal(noteLearn.body.created, true);
  // 已存在同名规则：更新
  rule = (await call('POST', '/api/txn-rules/learn', { note: '喜茶', category: '饮品' })).body.rule;
  assert.equal(rule.category, '饮品');
  const learnLogs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '喜茶'")
    .all(admin.id) as Json[];
  assert.equal(learnLogs.length >= 2, true);
  assert.equal(learnLogs[learnLogs.length - 1].source, 'learn');
});

test('pending 自动待办：source_type=auto_bill / source_key=bill-pending:<txnId>，确认与软删自动完成（幂等）', async () => {
  const id = uid('pending-todo');
  const r = await call('PUT', '/api/transactions', {
    id,
    amount: 25.5,
    type: 'expense',
    kind: 'payment',
    note: '拿铁',
    counterparty: '瑞幸咖啡',
    category: '',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'pending',
    occurred_at: '2026-12-21T07:00:00.000Z',
  });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  const todos = todosFor(id);
  assert.equal(todos.length, 1);
  const todo = todos[0];
  assert.equal(todo.source_type, 'auto_bill');
  assert.equal(todo.is_completed, 0);
  assert.equal(todo.owner_id, admin.id);
  assert.equal(todo.due_date, shanghaiToday(new Date()).ymd);
  assert.ok(String(todo.title).startsWith('核对账单'), `title=${todo.title}`);
  assert.ok(String(todo.title).includes('¥25.50'), `title=${todo.title}`);
  assert.ok(String(todo.title).includes('瑞幸咖啡'), `title=${todo.title}`);
  assert.ok([...String(todo.title)].length <= 60);

  // 重复 upsert（仍 pending）不产生第二条待办（幂等）
  await call('PUT', '/api/transactions', { id, note: '拿铁（更新）' });
  assert.equal(todosFor(id).length, 1);

  // 确认 → 待办完成；重复确认不报错且不重置 completed_at
  const c1 = await call('PUT', '/api/transactions', { id, confirm_status: 'confirmed' });
  assert.ok(c1.status === 200 || c1.status === 201, JSON.stringify(c1.body));
  let done = todosFor(id)[0];
  assert.equal(done.is_completed, 1);
  assert.ok(done.completed_at);
  const completedAt = done.completed_at;
  const c2 = await call('PUT', '/api/transactions', { id, confirm_status: 'confirmed' });
  assert.ok(c2.status === 200 || c2.status === 201, JSON.stringify(c2.body));
  done = todosFor(id)[0];
  assert.equal(done.is_completed, 1);
  assert.equal(done.completed_at, completedAt);

  // 软删 pending 交易 → 待办完成
  const delId = uid('pending-delete');
  await call('PUT', '/api/transactions', {
    id: delId,
    amount: 8,
    type: 'expense',
    kind: 'payment',
    note: '早餐',
    category: '',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'pending',
    occurred_at: '2026-12-21T08:00:00.000Z',
  });
  assert.equal(todosFor(delId).length, 1);
  const del = await call('DELETE', `/api/transactions/${delId}`);
  assert.equal(del.status, 200, JSON.stringify(del.body));
  assert.equal(todosFor(delId)[0].is_completed, 1);

  // 直接 confirmed 的自动记账交易不生成待办
  const confirmedId = uid('confirmed-no-todo');
  await call('PUT', '/api/transactions', {
    id: confirmedId,
    amount: 9,
    type: 'expense',
    kind: 'payment',
    note: '已确认',
    category: '餐饮',
    category_source: 'parser',
    source: 'auto_notification',
    confirm_status: 'confirmed',
    occurred_at: '2026-12-21T08:30:00.000Z',
  });
  assert.equal(todosFor(confirmedId).length, 0);
});

test('真实/营销短信样例：事件入账自动分类；LLM 文本归一返回候选分类', async () => {
  // 真实银行扣款短信经原生解析后上传的事件（结构化字段）
  const created = await call('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 2550,
    occurred_at: '2026-12-21T01:30:00.000Z',
    channel: 'sms',
    source: 'notification',
    package_name: 'com.android.mms',
    merchant: '星巴克',
    counterparty: '星巴克',
    note: '银行短信 自动识别（payment-rules-2026.12.21.1） · 星巴克',
    raw_summary: '【招商银行】您尾号1234的储蓄卡12月21日09:30消费25.50元，余额1000.00元。',
    rule_version: 'payment-rules-2026.12.21.1',
    dedup_key: uid('real-sms'),
    category_source: 'parser',
  });
  assert.equal(created.status, 201, JSON.stringify(created.body));
  const resolved = await call('POST', `/api/payment-events/${created.body.event.id}/resolve`, {});
  assert.equal(resolved.status, 200, JSON.stringify(resolved.body));
  const txn = resolved.body.transaction;
  assert.ok(txn, '补金额入账应生成交易');
  assert.equal(txn.kind, 'payment');
  const row = txnRow(txn.id);
  assert.equal(row.category, '餐饮·咖啡', '入账后按用户规则自动分类');
  assert.equal(row.category_source, 'rule');

  // 营销短信（即使被模型识别成结构化字段）不会在服务端被自动入账：parse-text 只返回建议
  const norm = textParse.normalizePaymentTextParse({
    kind: 'payment',
    direction: 'expense',
    amount_cents: 500000,
    category: '其他',
    note: '本期账单已出',
    confidence: 0.4,
  });
  assert.equal(norm.fields.category, '其他');
  assert.ok(norm.candidate_categories.includes('餐饮'));
  assert.ok(norm.candidate_categories.length > 1);
  const before = (db.prepare('SELECT COUNT(*) AS c FROM transactions').get() as Json).c as number;
  const parsed = textParse.normalizePaymentTextParse({ kind: 'payment', category: '餐饮', confidence: 0.9 });
  assert.equal(parsed.candidate_categories[0], '餐饮');
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM transactions').get() as Json).c as number, before, '归一函数绝不写库');
});
