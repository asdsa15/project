/**
 * 动作提交/撤销接口离线验收（LifeOS 1.4.7 契约 §5.3）。
 * 运行：cd server && npx tsx scripts/check-actions-batch.mts
 *
 * 全程使用独立临时 SQLite（os.tmpdir），不触碰真实 data/lifeos.db，不发外网、不调用真实模型。
 * 覆盖：
 *  1. POST /api/actions/commit 批量 {items:[...]}：3 条提案（含 2 条同类型）各自带 proposal_id 一次全部成功；
 *  2. 同一批重复提交：全部 repeated=true、返回原 result id，不重复创建资源；
 *  3. 撤销其中 1 条：只软删该条创建物并更新对应 ai_actions，其余保持 committed / 未删；重复撤销幂等；
 *  4. 批量中混入 1 条非法 proposal：仅该条失败（error.code=invalid），其余 2 条照常提交；
 *  5. 批量信封校验（空/非数组/超 20 条 → 400）；单条 schema 不合法只失败自身；
 *  6. 带 proposal_id 的严格校验：不存在/跨成员/消息不符/会话不符/类型不符/非 proposed → 400 invalid，
 *     不创建资源、不写回执、不改提案状态；纯文本（无 :::action 正文）也能按 proposal_id 成功提交；
 *  7. shopping：提交（added_by=提交人姓名、数字 qty 归一为文本）→ 撤销（软删 + 回执 undo）闭环；
 *  8. 无 proposal_id 的旧客户端：仍按 ai_messages 正文 :::action 校验；重复提交幂等；撤销按回执软删 shopping；
 *     消息已有 ai_actions.proposed 行时仍按旧逻辑匹配并联动 committed。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-actions-batch-'));
process.env['DB_PATH'] = join(tmpDir, 'actions-batch.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-actions-batch-check-0123456789';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';
process.env['LIFEOS_SECRET_KEY'] = '';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');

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
    console.error(`  FAIL  ${name}\n        ${msg}`);
  }
}

type Json = Record<string, any>;

bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const admin = db.prepare('SELECT id, name FROM members ORDER BY rowid ASC LIMIT 1').get() as { id: string; name: string };
assert.ok(admin?.id && admin.name, 'bootstrapAdmin 应创建管理员成员');

async function api(
  method: 'GET' | 'POST' | 'PUT' | 'DELETE',
  url: string,
  apiKey: string,
  payload?: unknown,
): Promise<{ status: number; body: any; text: string }> {
  const res = await app.inject({
    method,
    url,
    headers: { 'x-api-key': apiKey },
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

const createdB = await api('POST', '/api/members', ADMIN_KEY, { name: '成员B', role: 'member' });
assert.equal(createdB.status, 201, `创建成员B失败：${createdB.text.slice(0, 200)}`);
const memberB = createdB.body as { id: string; api_key: string };
assert.ok(memberB.id && memberB.api_key, '创建成员应返回 id 与 api_key');

const ts = nowIso();
const addMsgStmt = db.prepare(
  `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, tokens_used, created_at, updated_at)
   VALUES (?, ?, ?, ?, ?, 0, ?, ?)`,
);
function addMessage(id: string, ownerId: string, conversationId: string, role: 'user' | 'assistant', content: string): void {
  addMsgStmt.run(id, ownerId, conversationId, role, content, ts, ts);
}
function addProposal(p: {
  id?: string;
  memberId: string;
  conversationId: string;
  messageId: string;
  type: string;
  payload: Json;
  status?: string;
}): string {
  const id = p.id ?? randomUUID();
  db.prepare(
    `INSERT INTO ai_actions (id, member_id, conversation_id, message_id, type, payload_json, original_text, user_tz,
       generated_at, status, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    p.memberId,
    p.conversationId,
    p.messageId,
    p.type,
    JSON.stringify(p.payload),
    '离线验收原始请求',
    'Asia/Shanghai',
    ts,
    p.status ?? 'proposed',
    ts,
    ts,
  );
  return id;
}
function proposalRow(id: string): any {
  return db.prepare('SELECT * FROM ai_actions WHERE id=?').get(id);
}
function activeCount(table: string): number {
  return (db.prepare(`SELECT COUNT(*) AS c FROM ${table} WHERE deleted_at IS NULL`).get() as { c: number }).c;
}
function rowCount(table: string): number {
  return (db.prepare(`SELECT COUNT(*) AS c FROM ${table}`).get() as { c: number }).c;
}
function aiItem(id: string, conversation: string, action: Json, proposalId?: string): Json {
  return proposalId
    ? { kind: 'ai', id, conversation, proposal_id: proposalId, action }
    : { kind: 'ai', id, conversation, action };
}

console.log('== A. 批量提交（proposal_id）：全部成功 / 重复提交幂等 / 单条撤销 ==');

const conv1 = 'conv-batch-1';
const msg1 = 'msg-batch-1';
const txOne = { type: 'transaction', amount: 28, occurred_at: '2026-12-19', tx_type: 'expense', category: '餐饮', note: '午饭' };
const txTwo = { type: 'transaction', amount: 12.5, occurred_at: '2026-12-20', tx_type: 'expense', category: '餐饮', note: '奶茶' };
const shopMilk = { type: 'shopping', title: '牛奶', qty: '2箱' };
let p1 = '';
let p2 = '';
let p3 = '';
let r1 = '';
let r2 = '';
let r3 = '';

await check('批量提交 3 条提案（含 2 条同类型 transaction）一次全部成功：各自建资源、ai_actions→committed', async () => {
  assert.equal(activeCount('transactions'), 0, '初始无交易');
  // 正文刻意不含 :::action 块：带 proposal_id 时不应依赖正文正则
  addMessage(msg1, admin.id, conv1, 'assistant', '已整理 3 个提案，请确认。');
  p1 = addProposal({ memberId: admin.id, conversationId: conv1, messageId: msg1, type: 'transaction', payload: txOne });
  p2 = addProposal({ memberId: admin.id, conversationId: conv1, messageId: msg1, type: 'transaction', payload: txTwo });
  p3 = addProposal({ memberId: admin.id, conversationId: conv1, messageId: msg1, type: 'shopping', payload: shopMilk });
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [aiItem(msg1, conv1, txOne, p1), aiItem(msg1, conv1, txTwo, p2), aiItem(msg1, conv1, shopMilk, p3)],
  });
  assert.equal(res.status, 200, `批量提交应 200，实际 ${res.status}：${res.text.slice(0, 300)}`);
  assert.equal(res.body.succeeded, 3);
  assert.equal(res.body.failed, 0);
  assert.equal(res.body.results.length, 3);
  res.body.results.forEach((r: any, i: number) => {
    assert.equal(r.index, i);
    assert.equal(r.ok, true);
    assert.equal(r.repeated, false);
    assert.ok(typeof r.id === 'string' && r.id.length > 0, `第 ${i} 条应返回 result id`);
  });
  r1 = res.body.results[0].id;
  r2 = res.body.results[1].id;
  r3 = res.body.results[2].id;
  assert.equal(new Set([r1, r2, r3]).size, 3, '3 条提案应各自生成不同 result id');

  // 资源落库
  const row1 = db.prepare('SELECT * FROM transactions WHERE id=?').get(r1) as any;
  assert.ok(row1, '应创建第 1 条 transaction');
  assert.equal(row1.owner_id, admin.id);
  assert.equal(row1.amount, 28);
  assert.equal(row1.type, 'expense');
  assert.equal(row1.category, '餐饮');
  assert.equal(row1.note, '午饭');
  assert.equal(row1.source, 'manual');
  assert.equal(row1.confirm_status, 'confirmed');
  assert.equal(row1.occurred_at, '2026-12-19T04:00:00.000Z');
  assert.equal(row1.deleted_at, null);
  const row2 = db.prepare('SELECT * FROM transactions WHERE id=?').get(r2) as any;
  assert.ok(row2);
  assert.equal(row2.owner_id, admin.id);
  assert.equal(row2.amount, 12.5);
  assert.equal(row2.note, '奶茶');
  assert.equal(row2.deleted_at, null);
  const row3 = db.prepare('SELECT * FROM shopping_items WHERE id=?').get(r3) as any;
  assert.ok(row3, '应创建 shopping_items 行');
  assert.equal(row3.owner_id, admin.id);
  assert.equal(row3.title, '牛奶');
  assert.equal(row3.qty, '2箱');
  assert.equal(row3.added_by, admin.name, 'added_by 应为提交人姓名');
  assert.equal(row3.deleted_at, null);

  // ai_actions 联动
  for (const [pid, rid, action, type] of [
    [p1, r1, txOne, 'transaction'],
    [p2, r2, txTwo, 'transaction'],
    [p3, r3, shopMilk, 'shopping'],
  ] as Array<[string, string, Json, string]>) {
    const row = proposalRow(pid);
    assert.equal(row.status, 'committed', `${pid} 应为 committed`);
    assert.equal(row.result_id, rid);
    assert.equal(row.type, type);
    assert.deepEqual(JSON.parse(row.modified_json), action, 'modified_json 应保存确认后的 action');
    assert.ok(row.committed_at, '应写 committed_at');
    const receipt = JSON.parse(row.receipt_json);
    assert.equal(receipt.result_id, rid);
    assert.equal(receipt.kind, 'ai');
    assert.equal(receipt.type, type);
    assert.ok(receipt.at);
    assert.equal(receipt.undo, undefined);
  }
  assert.equal(activeCount('transactions'), 2, '同类型 2 条各自入账');
  assert.equal(activeCount('shopping_items'), 1);
});

await check('同一批 proposal_id 重复提交：全部 repeated=true 且返回原 id，不重复创建资源', async () => {
  const before = {
    tx: activeCount('transactions'),
    txAll: rowCount('transactions'),
    shop: activeCount('shopping_items'),
    receipts: rowCount('action_receipts'),
  };
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [aiItem(msg1, conv1, txOne, p1), aiItem(msg1, conv1, txTwo, p2), aiItem(msg1, conv1, shopMilk, p3)],
  });
  assert.equal(res.status, 200);
  assert.equal(res.body.succeeded, 3);
  assert.equal(res.body.failed, 0);
  assert.deepEqual(
    res.body.results.map((r: any) => [r.index, r.ok, r.repeated, r.id]),
    [
      [0, true, true, r1],
      [1, true, true, r2],
      [2, true, true, r3],
    ],
  );
  assert.equal(activeCount('transactions'), before.tx);
  assert.equal(rowCount('transactions'), before.txAll);
  assert.equal(activeCount('shopping_items'), before.shop);
  assert.equal(rowCount('action_receipts'), before.receipts, '幂等命中不应新增回执');
  assert.equal(proposalRow(p1).status, 'committed');
});

await check('撤销其中 1 条：仅该条软删 + 对应 ai_actions→undone，其余仍 committed 且资源未删；重复撤销幂等', async () => {
  const before = {
    tx: activeCount('transactions'),
    shop: activeCount('shopping_items'),
    receipts: rowCount('action_receipts'),
  };
  const res = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: r1 });
  assert.equal(res.status, 200, `撤销应 200，实际 ${res.status}：${res.text.slice(0, 300)}`);
  assert.deepEqual(res.body, { undone: true, repeated: false });

  const deleted = db.prepare('SELECT * FROM transactions WHERE id=?').get(r1) as any;
  assert.ok(deleted.deleted_at, '被撤销的 transaction 应软删');
  assert.ok(deleted.updated_at);
  const kept = db.prepare('SELECT * FROM transactions WHERE id=?').get(r2) as any;
  assert.equal(kept.deleted_at, null, '同一消息的另一条 transaction 不应被删');
  assert.equal((db.prepare('SELECT * FROM shopping_items WHERE id=?').get(r3) as any).deleted_at, null);
  assert.equal(activeCount('transactions'), before.tx - 1);
  assert.equal(activeCount('shopping_items'), before.shop);

  const undone = proposalRow(p1);
  assert.equal(undone.status, 'undone');
  assert.ok(undone.undone_at);
  assert.equal(undone.result_id, r1);
  const receipt = JSON.parse(undone.receipt_json);
  assert.equal(receipt.result_id, r1, '回执应保留原 result');
  assert.equal(receipt.kind, 'ai');
  assert.equal(receipt.undo.status, 'undone');
  assert.equal(receipt.undo.by, admin.id);
  assert.equal(proposalRow(p2).status, 'committed');
  assert.equal(proposalRow(p3).status, 'committed');

  // 重复撤销幂等
  const again = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: r1 });
  assert.equal(again.status, 200);
  assert.deepEqual(again.body, { undone: true, repeated: true });
  assert.equal(activeCount('transactions'), before.tx - 1);
  assert.equal(rowCount('action_receipts'), before.receipts);
});

console.log('== B. 批量部分失败 / 信封校验 / 严格归属校验 ==');

const conv2 = 'conv-batch-2';
const msg2 = 'msg-batch-2';
const todoUmbrella = { type: 'todo', title: '带伞', due_date: '2026-12-21' };
const todoParcel = { type: 'todo', title: '取快递', due_date: null };
let q1 = '';
let q2 = '';

await check('批量中混入 1 条非法 proposal：仅该条失败（error.code=invalid），其余 2 条照常提交', async () => {
  addMessage(msg2, admin.id, conv2, 'assistant', '已整理 3 个提案，请确认。');
  q1 = addProposal({ memberId: admin.id, conversationId: conv2, messageId: msg2, type: 'todo', payload: todoUmbrella });
  q2 = addProposal({ memberId: admin.id, conversationId: conv2, messageId: msg2, type: 'todo', payload: todoParcel });
  const before = { tx: rowCount('transactions'), todos: activeCount('todos'), receipts: rowCount('action_receipts') };
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [
      aiItem(msg2, conv2, todoUmbrella, q1),
      aiItem(msg2, conv2, { type: 'todo', title: '不应创建' }, 'proposal-not-exist'),
      aiItem(msg2, conv2, todoParcel, q2),
    ],
  });
  assert.equal(res.status, 200, `部分失败仍应 200，实际 ${res.status}：${res.text.slice(0, 300)}`);
  assert.equal(res.body.results.length, 3);
  assert.equal(res.body.succeeded, 2);
  assert.equal(res.body.failed, 1);
  const [a, bad, b] = res.body.results;
  assert.deepEqual([a.index, a.ok, a.repeated], [0, true, false]);
  assert.ok(typeof a.id === 'string' && a.id.length > 0);
  assert.equal(bad.index, 1);
  assert.equal(bad.ok, false);
  assert.equal(bad.error.code, 'invalid');
  assert.ok(String(bad.error.message).includes('提案归属校验失败'));
  assert.equal('id' in bad, false, '失败条目不返回 result id');
  assert.deepEqual([b.index, b.ok, b.repeated], [2, true, false]);
  assert.ok(typeof b.id === 'string' && b.id.length > 0);
  assert.notEqual(a.id, b.id);

  // 成功的 2 条落库
  const t1 = db.prepare('SELECT * FROM todos WHERE id=?').get(a.id) as any;
  assert.ok(t1);
  assert.equal(t1.title, '带伞');
  assert.equal(t1.due_date, '2026-12-21');
  assert.equal(t1.source_type, 'manual');
  assert.equal(t1.owner_id, admin.id);
  assert.equal(t1.deleted_at, null);
  const t2 = db.prepare('SELECT * FROM todos WHERE id=?').get(b.id) as any;
  assert.ok(t2);
  assert.equal(t2.title, '取快递');
  assert.equal(t2.due_date, null);
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM todos WHERE title=?').get('不应创建') as any).c, 0);
  assert.equal(proposalRow(q1).status, 'committed');
  assert.equal(proposalRow(q1).result_id, a.id);
  assert.equal(proposalRow(q2).status, 'committed');
  assert.equal(proposalRow(q2).result_id, b.id);
  // 坏条目没有副作用：不新增回执、不影响其它表
  assert.equal(rowCount('transactions'), before.tx);
  assert.equal(activeCount('todos'), 2);
  assert.equal(rowCount('action_receipts'), before.receipts + 2, '只新增成功条目的回执');
});

await check('批量信封校验：items 空/非数组/超 20 条 → 400 invalid；单条 schema 不合法只失败自身', async () => {
  const before = { receipts: rowCount('action_receipts'), todos: activeCount('todos'), tx: rowCount('transactions') };
  for (const payload of [
    { items: [] },
    { items: 'not-array' },
    { items: Array.from({ length: 21 }, () => ({ kind: 'ai' })) },
    { items: null },
  ]) {
    const res = await api('POST', '/api/actions/commit', ADMIN_KEY, payload);
    assert.equal(res.status, 400, `非法信封应 400（${JSON.stringify(payload).slice(0, 60)}），实际 ${res.status}`);
    assert.equal(res.body.error, 'invalid');
  }
  // 数组内元素不是对象：信封合法，逐条 safeParse 失败（不影响其它条目的部分成功语义），全部记 failed
  const nonObjects = await api('POST', '/api/actions/commit', ADMIN_KEY, { items: [1, 2, 3] });
  assert.equal(nonObjects.status, 200);
  assert.equal(nonObjects.body.succeeded, 0);
  assert.equal(nonObjects.body.failed, 3);
  assert.equal(nonObjects.body.results.length, 3);
  for (const r of nonObjects.body.results) {
    assert.equal(r.ok, false);
    assert.equal(r.error.code, 'invalid');
  }
  assert.equal(rowCount('action_receipts'), before.receipts, '信封错误不应写入回执');

  // 批量中一条 action schema 不合法（金额为负）：该条失败，另一条正常提交
  const conv3 = 'conv-batch-3';
  const msg3 = 'msg-batch-3';
  addMessage(msg3, admin.id, conv3, 'assistant', '已整理 2 个提案，请确认。');
  const txGood = { type: 'transaction', amount: 9.9, occurred_at: '2026-12-20', tx_type: 'expense', category: '交通', note: '地铁' };
  const todoGood = { type: 'todo', title: '交电费', due_date: null };
  const s1 = addProposal({ memberId: admin.id, conversationId: conv3, messageId: msg3, type: 'transaction', payload: txGood });
  const s2 = addProposal({ memberId: admin.id, conversationId: conv3, messageId: msg3, type: 'todo', payload: todoGood });
  const badAction = { type: 'transaction', amount: -1, occurred_at: '2026-12-20', tx_type: 'expense', category: '交通', note: '非法金额' };
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [aiItem(msg3, conv3, badAction, s1), aiItem(msg3, conv3, todoGood, s2)],
  });
  assert.equal(res.status, 200);
  assert.equal(res.body.succeeded, 1);
  assert.equal(res.body.failed, 1);
  const [bad, good] = res.body.results;
  assert.equal(bad.ok, false);
  assert.equal(bad.error.code, 'invalid');
  assert.ok(typeof bad.error.message === 'string' && bad.error.message.length > 0);
  assert.equal(good.ok, true);
  assert.equal(good.repeated, false);
  assert.equal(rowCount('transactions'), before.tx, 'schema 失败的条目不创建 transaction');
  assert.equal(proposalRow(s1).status, 'proposed', 'schema 失败不改提案状态');
  assert.equal(proposalRow(s2).status, 'committed');
  const todoRow = db.prepare('SELECT * FROM todos WHERE id=?').get(good.id) as any;
  assert.equal(todoRow.title, '交电费');
  assert.equal(activeCount('todos'), before.todos + 1);
});

const convOwner = 'conv-owner';
const msgOwner = 'msg-owner';
const ownerAction = { type: 'todo', title: '续费会员', due_date: '2026-12-25' };
const convB = 'conv-member-b';
const msgB = 'msg-member-b';
const bAction = { type: 'todo', title: 'B 的待办', due_date: null };
let pOwner = '';
let pB = '';
const msgCancelled = 'msg-cancelled';
const convCancelled = 'conv-cancelled';
let pCancelled = '';

await check('带 proposal_id 严格校验：不存在/消息不符/会话不符/类型不符/非 proposed → 400 invalid 且无任何副作用', async () => {
  addMessage(msgOwner, admin.id, convOwner, 'assistant', '已整理 1 个提案，请确认。');
  pOwner = addProposal({ memberId: admin.id, conversationId: convOwner, messageId: msgOwner, type: 'todo', payload: ownerAction });
  addMessage(msgCancelled, admin.id, convCancelled, 'assistant', '已整理 1 个提案，请确认。');
  pCancelled = addProposal({
    memberId: admin.id,
    conversationId: convCancelled,
    messageId: msgCancelled,
    type: 'todo',
    payload: ownerAction,
    status: 'cancelled',
  });
  addMessage(msgB, memberB.id, convB, 'assistant', '已整理 1 个提案，请确认。');
  pB = addProposal({ memberId: memberB.id, conversationId: convB, messageId: msgB, type: 'todo', payload: bAction });

  const before = {
    tx: rowCount('transactions'),
    todos: activeCount('todos'),
    todoAll: rowCount('todos'),
    shop: rowCount('shopping_items'),
    receipts: rowCount('action_receipts'),
  };
  const cases: Array<{ label: string; body: Json }> = [
    { label: '不存在的 proposal_id', body: aiItem(msgOwner, convOwner, ownerAction, 'proposal-not-exist') },
    { label: '跨成员（B 的 key 提交管理员的提案）', body: aiItem(msgOwner, convOwner, ownerAction, pOwner) },
    { label: '跨成员（管理员的 key 提交 B 的提案）', body: aiItem(msgB, convB, bAction, pB) },
    { label: 'message_id 不符', body: aiItem('msg-other', convOwner, ownerAction, pOwner) },
    { label: 'conversation_id 不符', body: aiItem(msgOwner, 'conv-other', ownerAction, pOwner) },
    { label: 'type 不符（todo 提案提交成 shopping）', body: aiItem(msgOwner, convOwner, { type: 'shopping', title: '牛奶', qty: '1箱' }, pOwner) },
    { label: 'type 不符（todo 提案提交成 transaction）', body: aiItem(msgOwner, convOwner, { type: 'transaction', amount: 5, occurred_at: '2026-12-20', tx_type: 'expense', category: '餐饮', note: 'x' }, pOwner) },
    { label: '状态为 cancelled（非 proposed）', body: aiItem(msgCancelled, convCancelled, ownerAction, pCancelled) },
  ];
  for (const c of cases) {
    const key = c.label.includes('B 的 key') ? memberB.api_key : ADMIN_KEY;
    const res = await api('POST', '/api/actions/commit', key, c.body);
    assert.equal(res.status, 400, `${c.label}：应 400，实际 ${res.status}：${res.text.slice(0, 200)}`);
    assert.equal(res.body.error, 'invalid', `${c.label}：error 应为 invalid`);
    assert.ok(String(res.body.message).includes('提案归属校验失败'), `${c.label}：message 应含归属校验失败，实际「${res.body.message}」`);
  }
  // 全部拒绝：无新资源、无新回执、提案状态不变
  assert.equal(rowCount('transactions'), before.tx);
  assert.equal(activeCount('todos'), before.todos);
  assert.equal(rowCount('todos'), before.todoAll);
  assert.equal(rowCount('shopping_items'), before.shop);
  assert.equal(rowCount('action_receipts'), before.receipts, '被拒请求不得写回执（否则会占住幂等键）');
  assert.equal(proposalRow(pOwner).status, 'proposed');
  assert.equal(proposalRow(pOwner).result_id, null);
  assert.equal(proposalRow(pB).status, 'proposed');
  assert.equal(proposalRow(pCancelled).status, 'cancelled');
  assert.equal(proposalRow(pCancelled).result_id, null);
});

await check('批量混合跨成员坏条目：只失败该条，管理员的有效提案照常成功（且正文无 :::action 也能提交）', async () => {
  const before = activeCount('todos');
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    items: [aiItem(msgB, convB, bAction, pB), aiItem(msgOwner, convOwner, ownerAction, pOwner)],
  });
  assert.equal(res.status, 200);
  assert.equal(res.body.succeeded, 1);
  assert.equal(res.body.failed, 1);
  const [bad, good] = res.body.results;
  assert.equal(bad.ok, false);
  assert.equal(bad.error.code, 'invalid');
  assert.ok(String(bad.error.message).includes('提案归属校验失败'));
  assert.equal(good.ok, true);
  assert.equal(good.repeated, false);
  // 坏条目：B 的提案与资源都不受影响
  assert.equal(proposalRow(pB).status, 'proposed');
  assert.equal(proposalRow(pB).result_id, null);
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM todos WHERE title=?').get('B 的待办') as any).c, 0);
  // 好条目：正文没有 :::action 块，仅凭 proposal_id 严格校验通过并提交
  assert.equal(activeCount('todos'), before + 1);
  const todo = db.prepare('SELECT * FROM todos WHERE id=?').get(good.id) as any;
  assert.ok(todo);
  assert.equal(todo.title, '续费会员');
  assert.equal(todo.due_date, '2026-12-25');
  assert.equal(todo.owner_id, admin.id);
  assert.equal(proposalRow(pOwner).status, 'committed');
  assert.equal(proposalRow(pOwner).result_id, good.id);
  assert.ok(proposalRow(pOwner).committed_at);
});

console.log('== C. shopping 闭环与无 proposal_id 旧客户端兼容 ==');

await check('shopping 提交→撤销闭环：added_by=提交人姓名、数字 qty 归一为文本；撤销软删该条并写入回执 undo', async () => {
  const convS = 'conv-shop-own';
  const msgS = 'msg-shop-own';
  addMessage(msgS, admin.id, convS, 'assistant', '已整理 1 个购物提案，请确认。');
  const action = { type: 'shopping', title: '鸡蛋', qty: 6 };
  const pS = addProposal({
    memberId: admin.id,
    conversationId: convS,
    messageId: msgS,
    type: 'shopping',
    payload: { type: 'shopping', title: '鸡蛋', qty: '6' },
  });
  const before = activeCount('shopping_items');
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    kind: 'ai',
    id: msgS,
    conversation: convS,
    proposal_id: pS,
    action,
  });
  assert.equal(res.status, 200, `单条提交应保持 200：${res.text.slice(0, 200)}`);
  assert.equal(res.body.repeated, false);
  assert.ok(typeof res.body.id === 'string' && res.body.id.length > 0);
  assert.equal('results' in res.body, false, '单条提交响应形状保持 {repeated,id}');
  const row = db.prepare('SELECT * FROM shopping_items WHERE id=?').get(res.body.id) as any;
  assert.ok(row);
  assert.equal(row.title, '鸡蛋');
  assert.equal(row.qty, '6', '数字 qty 应归一为文本写入 TEXT 列');
  assert.equal(row.added_by, admin.name);
  assert.equal(row.owner_id, admin.id);
  assert.equal(row.deleted_at, null);
  assert.equal(activeCount('shopping_items'), before + 1);
  const pRow = proposalRow(pS);
  assert.equal(pRow.status, 'committed');
  assert.deepEqual(JSON.parse(pRow.modified_json), { type: 'shopping', title: '鸡蛋', qty: '6' });
  assert.equal(pRow.type, 'shopping');

  // 提交后：他人不能撤销
  const otherUndo = await api('POST', '/api/actions/undo', memberB.api_key, { id: res.body.id });
  assert.equal(otherUndo.status, 404);
  assert.equal(activeCount('shopping_items'), before + 1, '他人撤销失败不得软删');
  assert.equal(proposalRow(pS).status, 'committed');

  // 本人撤销
  const undo = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: res.body.id });
  assert.equal(undo.status, 200);
  assert.deepEqual(undo.body, { undone: true, repeated: false });
  const rowAfter = db.prepare('SELECT * FROM shopping_items WHERE id=?').get(res.body.id) as any;
  assert.ok(rowAfter.deleted_at, '撤销后 shopping_items 应软删');
  assert.ok(rowAfter.updated_at);
  assert.equal(rowAfter.title, '鸡蛋', '软删保留原行');
  assert.equal(activeCount('shopping_items'), before);
  const pAfter = proposalRow(pS);
  assert.equal(pAfter.status, 'undone');
  assert.ok(pAfter.undone_at);
  assert.equal(pAfter.result_id, res.body.id);
  const receipt = JSON.parse(pAfter.receipt_json);
  assert.equal(receipt.result_id, res.body.id);
  assert.equal(receipt.type, 'shopping');
  assert.equal(receipt.undo.status, 'undone');
  assert.equal(receipt.undo.by, admin.id);

  // 重复撤销幂等
  const again = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: res.body.id });
  assert.equal(again.status, 200);
  assert.deepEqual(again.body, { undone: true, repeated: true });
  assert.equal(activeCount('shopping_items'), before);
});

await check('无 proposal_id 旧客户端：按正文 :::action 校验、重复提交幂等、类型不符拒绝；撤销按回执软删 shopping', async () => {
  const convL = 'conv-legacy';
  const msgL = 'msg-legacy';
  const legacyAction = { type: 'shopping', title: '面包', qty: '1袋' };
  addMessage(msgL, admin.id, convL, 'assistant', `好的。\n:::action ${JSON.stringify(legacyAction)}:::\n请确认。`);
  const before = activeCount('shopping_items');
  const body = { kind: 'ai', id: msgL, conversation: convL, action: legacyAction };
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, body);
  assert.equal(res.status, 200, `旧客户端提交应 200：${res.text.slice(0, 200)}`);
  assert.equal(res.body.repeated, false);
  assert.ok(typeof res.body.id === 'string' && res.body.id.length > 0);
  assert.equal(activeCount('shopping_items'), before + 1);
  const row = db.prepare('SELECT * FROM shopping_items WHERE id=?').get(res.body.id) as any;
  assert.ok(row);
  assert.equal(row.title, '面包');
  assert.equal(row.qty, '1袋');
  assert.equal(row.added_by, admin.name);
  assert.equal(row.owner_id, admin.id);
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM ai_actions WHERE message_id=?').get(msgL) as any).c, 0, '老消息没有 ai_actions 行');

  // 重复提交：幂等返回原 id
  const again = await api('POST', '/api/actions/commit', ADMIN_KEY, body);
  assert.equal(again.status, 200);
  assert.deepEqual(again.body, { repeated: true, id: res.body.id });
  assert.equal(activeCount('shopping_items'), before + 1);

  // 旧逻辑仍按消息正文第一个 :::action 的 type 校验；不符则 400 且不建资源
  // （用另一条尚无回执的老消息，避免与上面已提交消息的幂等键相同而直接 repeated）
  const msgL3 = 'msg-legacy-3';
  addMessage(msgL3, admin.id, convL, 'assistant', '好的。\n:::action {"type":"shopping","title":"果酱","qty":"1瓶"}:::\n请确认。');
  const mismatched = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    kind: 'ai',
    id: msgL3,
    conversation: convL,
    action: { type: 'todo', title: '果酱' },
  });
  assert.equal(mismatched.status, 400);
  assert.equal(mismatched.body.error, 'invalid');
  assert.ok(String(mismatched.body.message).includes('未找到匹配的本人提案'));
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM todos WHERE title=?').get('果酱') as any).c, 0);
  assert.equal((db.prepare('SELECT COUNT(*) AS c FROM shopping_items WHERE title=?').get('果酱') as any).c, 0);

  // 不存在的消息 / 非本人消息
  const missing = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    kind: 'ai',
    id: 'msg-missing',
    conversation: convL,
    action: legacyAction,
  });
  assert.equal(missing.status, 400);
  assert.equal(missing.body.error, 'invalid');

  // 撤销：无 ai_actions 行可关联，走 action_receipts + shopping_items 软删
  const undo = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: res.body.id });
  assert.equal(undo.status, 200);
  assert.deepEqual(undo.body, { undone: true, repeated: false });
  const rowAfter = db.prepare('SELECT * FROM shopping_items WHERE id=?').get(res.body.id) as any;
  assert.ok(rowAfter.deleted_at, '旧 AI 动作撤销也应软删购物项');
  assert.equal(activeCount('shopping_items'), before);
  const undoAgain = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: res.body.id });
  assert.equal(undoAgain.status, 200);
  assert.deepEqual(undoAgain.body, { undone: true, repeated: true });
  assert.equal(activeCount('shopping_items'), before);
});

await check('无 proposal_id 但消息已有 proposed 提案：仍按旧逻辑匹配该消息最早同类型提案并联动 committed', async () => {
  const convL2 = 'conv-legacy-2';
  const msgL2 = 'msg-legacy-2';
  const legacyTodo = { type: 'todo', title: '旧客户端兼容待办', due_date: null };
  addMessage(msgL2, admin.id, convL2, 'assistant', `好的。\n:::action ${JSON.stringify(legacyTodo)}:::\n请确认。`);
  const pOld = addProposal({ memberId: admin.id, conversationId: convL2, messageId: msgL2, type: 'todo', payload: legacyTodo });
  const before = activeCount('todos');
  const res = await api('POST', '/api/actions/commit', ADMIN_KEY, {
    kind: 'ai',
    id: msgL2,
    conversation: convL2,
    action: legacyTodo,
  });
  assert.equal(res.status, 200, `旧客户端提交应 200：${res.text.slice(0, 200)}`);
  assert.equal(res.body.repeated, false);
  assert.ok(typeof res.body.id === 'string' && res.body.id.length > 0);
  assert.equal(activeCount('todos'), before + 1);
  const todo = db.prepare('SELECT * FROM todos WHERE id=?').get(res.body.id) as any;
  assert.ok(todo);
  assert.equal(todo.title, '旧客户端兼容待办');
  assert.equal(todo.due_date, null);
  assert.equal(todo.owner_id, admin.id);
  assert.equal(proposalRow(pOld).status, 'committed');
  assert.equal(proposalRow(pOld).result_id, res.body.id);
  assert.ok(proposalRow(pOld).receipt_json);

  // 撤销后旧回执路径仍可用
  const undo = await api('POST', '/api/actions/undo', ADMIN_KEY, { id: res.body.id });
  assert.equal(undo.status, 200);
  assert.deepEqual(undo.body, { undone: true, repeated: false });
  assert.equal(activeCount('todos'), before);
  assert.equal(proposalRow(pOld).status, 'undone');
});

console.log(`\n结果：${passed} 项通过，${failures.length} 项失败`);
if (failures.length > 0) {
  console.error('失败项：');
  for (const f of failures) console.error(' - ' + f.split('\n')[0]);
  process.exitCode = 1;
}

await app.close();
closeDb();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // 临时目录清理失败不影响结果
}
