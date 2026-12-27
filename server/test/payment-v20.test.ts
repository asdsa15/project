/**
 * LifeOS v2.0 自动记账分类决策链 / 待核对联动集成测试
 * 运行：cd server && npx tsx --test test/payment-v20.test.ts
 *
 * 覆盖：
 *  - 用户规则覆盖解析器猜测（kind/counterparty/category_source='rule'）
 *  - category_source 流转（显式分类默认 user / parser 保留 / 用户修改→user）
 *  - 历史同类决策（同 counterparty 已确认可信分类 → history；不信任 parser 猜测）
 *  - B1 分类纠正：单笔改分类不写规则；显式 POST /api/txn-rules/learn 才保存规则并只补空/parser 分类（不改手工/他人/停用）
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
const { bootstrapAdmin, findMemberByKey, hashKey } = await import('../src/auth/index.js');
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

test('B1 分类纠正：单笔只改本笔不写规则；显式 learn 才保存规则并仅补其他空/parser 分类', async () => {
  const id = uid('learn-tx');
  const mk = async (tid: string, extra: Json) => {
    const res = await call('PUT', '/api/transactions', {
      id: tid,
      amount: 45,
      type: 'expense',
      kind: 'payment',
      source: 'auto_notification',
      occurred_at: '2026-12-21T06:00:00.000Z',
      ...extra,
    });
    assert.ok(res.status === 200 || res.status === 201, JSON.stringify(res.body));
  };
  // 先建好同商户的空/parser 流水（此时还没有任何可信历史分类，历史同类不会介入）
  await mk(id, { counterparty: '海底捞', category: '', category_source: 'parser', confirm_status: 'pending' });
  const emptyTwin = uid('learn-empty');
  await mk(emptyTwin, { counterparty: '海底捞', category: '', category_source: 'parser', confirm_status: 'pending' });
  const parserTwin = uid('learn-parser');
  await mk(parserTwin, { counterparty: '海底捞', category: '旧猜测', category_source: 'parser', confirm_status: 'confirmed' });
  const manualTwin = uid('learn-manual');
  await mk(manualTwin, { counterparty: '海底捞', category: '手工分类', category_source: 'user', confirm_status: 'confirmed' });
  // 他人流水（直接落库）：learn 与自动分类都不得改
  const otherId = 'other-b1-member';
  const ts = '2026-12-20T00:00:00.000Z';
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, 1, ?, ?)`,
  ).run(otherId, '他人', hashKey('lof_other_b1_key_0123456789abcdef'), ts, ts, ts);
  const otherTxn = uid('learn-other');
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, source, confirm_status, note, kind, counterparty, category, category_source, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, 'expense', 'auto_notification', 'confirmed', NULL, 'payment', '海底捞', '', 'parser', ?, ?, ?)`,
  ).run(otherTxn, otherId, 45, ts, ts, ts);

  // 单笔纠正：只改本笔（user），不创建/更新规则、不写学习日志、不扩散到其他流水
  const upd = await call('PUT', '/api/transactions', { id, category: '餐饮' });
  assert.ok(upd.status === 200 || upd.status === 201, JSON.stringify(upd.body));
  let row = txnRow(id);
  assert.equal(row.category, '餐饮');
  assert.equal(row.category_source, 'user');
  let rules = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = ?")
    .all(admin.id, '海底捞') as Json[];
  assert.equal(rules.length, 0, '单笔纠正不得自动写规则');
  let logs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞'")
    .all(admin.id) as Json[];
  assert.equal(logs.length, 0, '单笔纠正不得写学习日志');
  assert.equal(txnRow(emptyTwin).category, '', '单笔纠正不得扩散到其他空分类流水');
  assert.equal(txnRow(emptyTwin).category_source, 'parser');
  assert.equal(txnRow(parserTwin).category, '旧猜测', '单笔纠正不得扩散到其他 parser 猜测流水');
  assert.equal(txnRow(parserTwin).category_source, 'parser');
  assert.equal(txnRow(manualTwin).category, '手工分类');
  assert.equal(txnRow(manualTwin).category_source, 'user');
  assert.equal(txnRow(otherTxn).category, '');

  // 参数校验：分类/关键词缺失 → 400 invalid_rule
  const bad1 = await call('POST', '/api/txn-rules/learn', { counterparty: '某店' });
  assert.equal(bad1.status, 400);
  assert.equal(bad1.body.error, 'invalid_rule');
  const bad2 = await call('POST', '/api/txn-rules/learn', { category: '餐饮' });
  assert.equal(bad2.status, 400);

  // 显式「以后同类也这样分」：保存本人规则（counterparty 海底捞），只补其他空/parser 分类
  const learn = await call('POST', '/api/txn-rules/learn', { txn_id: id, counterparty: '海底捞', category: '餐饮' });
  assert.equal(learn.status, 200, JSON.stringify(learn.body));
  assert.equal(learn.body.created, true);
  assert.equal(learn.body.match_field, 'counterparty');
  assert.equal(learn.body.keyword, '海底捞');
  assert.equal(learn.body.rule.category, '餐饮');
  assert.equal(learn.body.rule.enabled, 1);
  assert.ok(learn.body.rule.priority >= 200, '学习规则优先级应高于默认 100');
  assert.equal(learn.body.applied, 2, '只补空分类与 parser 猜测两条');
  rules = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = ?")
    .all(admin.id, '海底捞') as Json[];
  assert.equal(rules.length, 1);
  assert.equal(rules[0].hit_count, 2);
  row = txnRow(emptyTwin);
  assert.equal(row.category, '餐饮');
  assert.equal(row.category_source, 'rule');
  row = txnRow(parserTwin);
  assert.equal(row.category, '餐饮', 'parser 猜测仍可被本人规则补齐（既有契约）');
  assert.equal(row.category_source, 'rule');
  row = txnRow(id);
  assert.equal(row.category, '餐饮');
  assert.equal(row.category_source, 'user', '本次纠正的一笔保持 user 来源');
  row = txnRow(manualTwin);
  assert.equal(row.category, '手工分类', '手工分类不得被规则覆盖');
  assert.equal(row.category_source, 'user');
  assert.equal(txnRow(otherTxn).category, '', '他人账不得被规则补分类');
  assert.equal(txnRow(otherTxn).category_source, 'parser');
  logs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞' ORDER BY created_at ASC")
    .all(admin.id) as Json[];
  assert.equal(logs.length, 1);
  assert.equal(logs[0].source, 'learn');
  assert.equal(logs[0].txn_id, id);
  assert.equal(logs[0].category, '餐饮');

  // 再次单笔纠正：规则不变、日志不增；显式 learn 才更新同名规则（不新增）
  await call('PUT', '/api/transactions', { id, category: '娱乐' });
  row = txnRow(id);
  assert.equal(row.category, '娱乐');
  assert.equal(row.category_source, 'user');
  rules = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = ?")
    .all(admin.id, '海底捞') as Json[];
  assert.equal(rules.length, 1);
  assert.equal(rules[0].category, '餐饮', '单笔纠正不改已保存规则');
  logs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞'")
    .all(admin.id) as Json[];
  assert.equal(logs.length, 1);
  const learn2 = await call('POST', '/api/txn-rules/learn', { txn_id: id, counterparty: '海底捞', category: '娱乐' });
  assert.equal(learn2.status, 200, JSON.stringify(learn2.body));
  assert.equal(learn2.body.created, false, '同名规则更新而非新增');
  assert.equal(learn2.body.applied, 0, '已被规则/手工补过的流水不再改');
  rules = db
    .prepare("SELECT * FROM transaction_rules WHERE owner_id = ? AND match_field = 'counterparty' AND keyword = ?")
    .all(admin.id, '海底捞') as Json[];
  assert.equal(rules.length, 1);
  assert.equal(rules[0].category, '娱乐');
  logs = db
    .prepare("SELECT * FROM category_learning_log WHERE owner_id = ? AND keyword = '海底捞' ORDER BY created_at ASC")
    .all(admin.id) as Json[];
  assert.equal(logs.length, 2);
  assert.equal(logs[logs.length - 1].source, 'learn');
  assert.equal(logs[logs.length - 1].category, '娱乐');

  // note 关键词学习：保留既有契约（多段备注取最后一段）
  const noteLearn = await call('POST', '/api/txn-rules/learn', { note: '微信支付 自动识别 · 喜茶', category: '餐饮' });
  assert.equal(noteLearn.status, 200, JSON.stringify(noteLearn.body));
  assert.equal(noteLearn.body.rule.match_field, 'note');
  assert.equal(noteLearn.body.rule.keyword, '喜茶');
  assert.equal(noteLearn.body.rule.category, '餐饮');
  assert.equal(noteLearn.body.created, true);
  const secondNote = await call('POST', '/api/txn-rules/learn', { note: '喜茶', category: '饮品' });
  assert.equal(secondNote.body.rule.category, '饮品');

  // 停用的规则：新流水不被自动补分类（不得改手工/他人账由上面已断言）
  const xibeiRule = await call('POST', '/api/txn-rules/learn', { counterparty: '西贝', category: '餐饮' });
  assert.equal(xibeiRule.status, 200, JSON.stringify(xibeiRule.body));
  const xibeiRuleId = xibeiRule.body.rule.id;
  const off = await call('PATCH', `/api/txn-rules/${xibeiRuleId}`, { enabled: false });
  assert.equal(off.status, 200, JSON.stringify(off.body));
  assert.equal(off.body.rule.enabled, 0);
  const xibeiNew = uid('learn-disabled');
  await mk(xibeiNew, { counterparty: '西贝', category: '', category_source: 'parser' });
  row = txnRow(xibeiNew);
  assert.equal(row.category, '', '停用规则不得给新流水补分类');
  assert.equal(row.category_source, 'parser');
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
  // §6.3：本用例的“明确选择这是另一笔”（create_new）属于新增关联能力，需显式开启 payment_events.write。
  const enabled = await call('PUT', '/api/admin/features/payment_events.write/experiment', { scope: 'family' });
  assert.equal(enabled.status, 200, JSON.stringify(enabled.body));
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
  // 该事件没有银行流水号，同日已有同额候选流水：不得自动合并，先返回候选待用户选择。
  const needsChoice = await call('POST', `/api/payment-events/${created.body.event.id}/resolve`, {});
  assert.equal(needsChoice.status, 409, JSON.stringify(needsChoice.body));
  assert.equal(needsChoice.body.error, 'association_needs_confirmation');
  assert.equal(needsChoice.body.association.decision, 'needs_confirmation');
  assert.ok(needsChoice.body.association.candidates.length >= 1);
  // 用户明确选择「这是另一笔」后才入账，后续断言保持原样。
  const resolved = await call('POST', `/api/payment-events/${created.body.event.id}/resolve`, { create_new: true });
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

test('B1 支付事件 resolve：可信交易号复用相符原账 / 编号不符报差异 / 无编号两笔同额候选须显式选择', async () => {
  // §6.3：本用例使用 transaction_id 显式关联选择（新增能力），需显式开启 payment_events.write。
  const enabled = await call('PUT', '/api/admin/features/payment_events.write/experiment', { scope: 'family' });
  assert.equal(enabled.status, 200, JSON.stringify(enabled.body));
  const now = new Date().toISOString();
  const insertTxn = (o: { id: string; amount: number; occurred_at: string; channel_txn_no?: string | null }) => {
    db.prepare(
      `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, kind, channel_txn_no)
       VALUES (?, ?, ?, 'expense', '餐饮', 'manual', 'confirmed', ?, ?, ?, 'payment', ?)`,
    ).run(o.id, admin.id, o.amount, o.occurred_at, now, now, o.channel_txn_no ?? null);
  };
  const makeEvent = async (o: { amount_cents: number; occurred_at: string; transaction_no?: string; merchant?: string }) => {
    const created = await call('POST', '/api/payment-events', {
      kind: 'payment',
      direction: 'expense',
      amount_cents: o.amount_cents,
      occurred_at: o.occurred_at,
      channel: 'sms',
      source: 'notification',
      package_name: 'com.android.mms',
      merchant: o.merchant ?? 'B1测试商户',
      counterparty: o.merchant ?? 'B1测试商户',
      note: 'B1 测试事件',
      dedup_key: uid('b1-event'),
      ...(o.transaction_no ? { transaction_no: o.transaction_no } : {}),
    });
    assert.equal(created.status, 201, JSON.stringify(created.body));
    return created.body.event.id as string;
  };
  const count = () => (db.prepare('SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL').get() as Json).c as number;

  // 1) 可信交易号唯一匹配且本人/方向/金额/日期/状态相符 → 复用，不新建
  const serial = uid('WX-B1');
  insertTxn({ id: uid('b1-txn'), amount: 61.25, occurred_at: '2026-11-01T03:00:00.000Z', channel_txn_no: serial });
  const beforeTrusted = count();
  const e1 = await makeEvent({ amount_cents: 6125, occurred_at: '2026-11-01T03:00:00.000Z', transaction_no: serial });
  const r1 = await call('POST', `/api/payment-events/${e1}/resolve`, {});
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r1.body.transaction.id, (db.prepare('SELECT id FROM transactions WHERE channel_txn_no = ?').get(serial) as Json).id);
  assert.equal(count(), beforeTrusted, '可信编号复用不应新增流水');
  const ev1 = db.prepare('SELECT status, linked_txn_id FROM payment_events WHERE id = ?').get(e1) as Json;
  assert.equal(ev1.status, 'resolved');
  assert.equal(ev1.linked_txn_id, r1.body.transaction.id);

  // 2) 可信交易号指向的原账金额不符 → 409 差异，不覆盖、不新建、事件不 resolve
  const serial2 = uid('WX-B1');
  const txn2 = uid('b1-txn');
  insertTxn({ id: txn2, amount: 88.8, occurred_at: '2026-11-02T03:00:00.000Z', channel_txn_no: serial2 });
  const beforeConflict = count();
  const e2 = await makeEvent({ amount_cents: 6125, occurred_at: '2026-11-02T03:00:00.000Z', transaction_no: serial2 });
  const r2 = await call('POST', `/api/payment-events/${e2}/resolve`, {});
  assert.equal(r2.status, 409, JSON.stringify(r2.body));
  assert.equal(r2.body.error, 'association_conflict');
  const conflicts2 = (r2.body.conflicts ?? []) as Json[];
  assert.ok(conflicts2.some((c) => c.code === 'amount_mismatch'), JSON.stringify(conflicts2));
  assert.equal(count(), beforeConflict, '编号冲突不新建');
  assert.equal((txnRow(txn2) as Json).amount, 88.8, '编号冲突不覆盖原账');
  assert.equal((db.prepare('SELECT status FROM payment_events WHERE id = ?').get(e2) as Json).status, 'pending');

  // 3) 无可靠编号，两笔同日同额候选 → 409 两条候选，不自动合并
  const day3 = '2026-11-03T04:00:00.000Z';
  const c1 = uid('b1-cand');
  const c2 = uid('b1-cand');
  insertTxn({ id: c1, amount: 43.21, occurred_at: '2026-11-03T01:00:00.000Z' });
  insertTxn({ id: c2, amount: 43.21, occurred_at: '2026-11-03T08:00:00.000Z' });
  const beforeCandidates = count();
  const e3 = await makeEvent({ amount_cents: 4321, occurred_at: day3 });
  const r3 = await call('POST', `/api/payment-events/${e3}/resolve`, {});
  assert.equal(r3.status, 409, JSON.stringify(r3.body));
  assert.equal(r3.body.error, 'association_needs_confirmation');
  const cands = (r3.body.association.candidates ?? []) as Json[];
  assert.deepEqual(cands.map((c) => c.transaction_id).sort(), [c1, c2].sort());
  assert.equal(count(), beforeCandidates);

  // 4) 显式选择其中一笔 → 复用所选，不新建
  const r4 = await call('POST', `/api/payment-events/${e3}/resolve`, { transaction_id: c2 });
  assert.equal(r4.status, 200, JSON.stringify(r4.body));
  assert.equal(r4.body.transaction.id, c2);
  assert.equal(count(), beforeCandidates);
  const ev3 = db.prepare('SELECT status, linked_txn_id FROM payment_events WHERE id = ?').get(e3) as Json;
  assert.equal(ev3.status, 'resolved');
  assert.equal(ev3.linked_txn_id, c2);

  // 5) 无编号 + 两笔同额候选，但显式选择「新建另一笔」→ 才新建
  const e4 = await makeEvent({ amount_cents: 4321, occurred_at: day3 });
  const r5 = await call('POST', `/api/payment-events/${e4}/resolve`, { create_new: true });
  assert.equal(r5.status, 200, JSON.stringify(r5.body));
  assert.ok(![c1, c2].includes(r5.body.transaction.id), '显式 new 应新建而不是关联候选');
  assert.equal(count(), beforeCandidates + 1);
});

test('B1 支付事件：解除错误关联（unlink）与取消忽略（restore）契约', async () => {
  // §6.3：写入口统一实验开关默认关闭；本用例验证纠错路径本身，显式开启 payment_events.write
  const enabled = await call('PUT', '/api/admin/features/payment_events.write/experiment', { scope: 'family' });
  assert.equal(enabled.status, 200, JSON.stringify(enabled.body));
  const makeEv = async (o: { amount_cents: number; occurred_at: string; transaction_no?: string }) => {
    const created = await call('POST', '/api/payment-events', {
      kind: 'payment',
      direction: 'expense',
      amount_cents: o.amount_cents,
      occurred_at: o.occurred_at,
      channel: 'sms',
      source: 'notification',
      package_name: 'com.android.mms',
      merchant: 'B1解除关联商户',
      counterparty: 'B1解除关联商户',
      note: 'B1 unlink/restore 测试',
      dedup_key: uid('b1-unlink'),
      ...(o.transaction_no ? { transaction_no: o.transaction_no } : {}),
    });
    assert.equal(created.status, 201, JSON.stringify(created.body));
    return created.body.event.id as string;
  };
  const active = () => (db.prepare('SELECT COUNT(*) AS c FROM transactions WHERE deleted_at IS NULL').get() as Json).c as number;
  const base = active();

  // 1) 事件自动生成的流水：unlink 软删该流水、事件回到 recorded；重新 resolve 可再入账
  const e1 = await makeEv({ amount_cents: 7111, occurred_at: '2026-12-20T03:00:00.000Z' });
  const r1 = await call('POST', `/api/payment-events/${e1}/resolve`, {});
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  const t1 = r1.body.transaction.id as string;
  assert.equal((db.prepare('SELECT status FROM payment_events WHERE id = ?').get(e1) as Json).status, 'resolved');
  assert.equal(active(), base + 1);

  const u1 = await call('POST', `/api/payment-events/${e1}/unlink`, {});
  assert.equal(u1.status, 200, JSON.stringify(u1.body));
  assert.equal(u1.body.ok, true);
  assert.equal(u1.body.removed_transaction_id, t1);
  assert.equal(typeof u1.body.note, 'string');
  assert.equal(u1.body.event.status, 'pending', '解除后回到待入账，再次 resolve 才会重新入账');
  assert.equal((db.prepare('SELECT status FROM payment_events WHERE id = ?').get(e1) as Json).status, 'pending');
  assert.equal((db.prepare('SELECT linked_txn_id FROM payment_events WHERE id = ?').get(e1) as Json).linked_txn_id, null);
  assert.ok((txnRow(t1) as Json).deleted_at, '事件自动生成的流水被软删');
  assert.equal(active(), base);
  // 解除后可再次入账（软删流水的 dedup 不阻挡）
  const r2 = await call('POST', `/api/payment-events/${e1}/resolve`, {});
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.event.status, 'resolved');
  assert.notEqual(r2.body.transaction.id, t1);
  assert.equal(active(), base + 1);

  // 2) 复用的既有原账：unlink 只解绑，不删除不改写原账
  const serial = uid('WX-B1-UNLINK');
  const original = uid('b1-orig');
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, occurred_at, created_at, updated_at, kind, channel_txn_no)
     VALUES (?, ?, ?, 'expense', '手工分类', 'manual', 'confirmed', ?, ?, ?, 'payment', ?)`,
  ).run(original, admin.id, 72.22, '2026-12-21T03:00:00.000Z', now, now, serial);
  const e2 = await makeEv({ amount_cents: 7222, occurred_at: '2026-12-21T03:00:00.000Z', transaction_no: serial });
  const r3 = await call('POST', `/api/payment-events/${e2}/resolve`, {});
  assert.equal(r3.status, 200, JSON.stringify(r3.body));
  assert.equal(r3.body.transaction.id, original);
  const u2 = await call('POST', `/api/payment-events/${e2}/unlink`, {});
  assert.equal(u2.status, 200, JSON.stringify(u2.body));
  assert.equal(u2.body.removed_transaction_id, null, '既有原账不随解除关联删除');
  assert.equal(u2.body.event.status, 'pending');
  const kept = txnRow(original) as Json;
  assert.equal(kept.deleted_at, null);
  assert.equal(kept.amount, 72.22);
  assert.equal(kept.category, '手工分类');

  // 3) 只有 resolved 可 unlink；只有 ignored 可 restore
  const e3 = await makeEv({ amount_cents: 7333, occurred_at: '2026-12-22T03:00:00.000Z' });
  const u3 = await call('POST', `/api/payment-events/${e3}/unlink`, {});
  assert.equal(u3.status, 409, JSON.stringify(u3.body));
  assert.equal(u3.body.error, 'event_not_resolved');

  const ig = await call('POST', `/api/payment-events/${e3}/ignore`, {});
  assert.equal(ig.status, 200, JSON.stringify(ig.body));
  assert.equal(ig.body.event.status, 'ignored');
  const rs = await call('POST', `/api/payment-events/${e3}/restore`, {});
  assert.equal(rs.status, 200, JSON.stringify(rs.body));
  assert.equal(rs.body.ok, true);
  assert.equal(rs.body.event.status, 'pending');
  const rs2 = await call('POST', `/api/payment-events/${e3}/restore`, {});
  assert.equal(rs2.status, 409, JSON.stringify(rs2.body));
  assert.equal(rs2.body.error, 'event_not_ignored');

  // 4) 旧队列留痕事件（recorded）：忽略后取消忽略仍回到 recorded，再 resolve 不会重复入账
  const trailCreated = await call('POST', '/api/payment-events', {
    kind: 'payment',
    direction: 'expense',
    amount_cents: 7444,
    occurred_at: '2026-12-23T03:00:00.000Z',
    channel: 'notification',
    source: 'auto_notification',
    package_name: 'com.android.mms',
    merchant: 'B1旧队列留痕',
    note: '已由旧队列入账',
    dedup_key: uid('b1-unlink-trail'),
    auto_imported: true,
  });
  assert.equal(trailCreated.status, 201, JSON.stringify(trailCreated.body));
  const e4 = trailCreated.body.event.id as string;
  assert.equal(trailCreated.body.event.status, 'recorded');
  assert.equal((await call('POST', `/api/payment-events/${e4}/ignore`, {})).status, 200);
  const rs4 = await call('POST', `/api/payment-events/${e4}/restore`, {});
  assert.equal(rs4.status, 200, JSON.stringify(rs4.body));
  assert.equal(rs4.body.event.status, 'recorded', '取消忽略按忽略前状态精确还原');
  const beforeTrail = active();
  const rt = await call('POST', `/api/payment-events/${e4}/resolve`, {});
  assert.equal(rt.status, 200, JSON.stringify(rt.body));
  assert.equal(rt.body.transaction, null);
  assert.equal(rt.body.idempotent, true);
  assert.equal(active(), beforeTrail, '旧队列留痕事件不重复生成流水');

  // 不存在的/他人的事件仍 404（不泄露存在性）
  const nf = await call('POST', '/api/payment-events/not-exist/unlink', {});
  assert.equal(nf.status, 404);
});
