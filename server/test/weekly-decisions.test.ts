/**
 * LifeOS 2.8.x E3 · 本周还要决定什么（weekly decisions）回归测试
 * ---------------------------------------------------------------------------
 * 运行：cd server && npx tsx --test test/weekly-decisions.test.ts
 * 全部用内存外的临时 SQLite + app.inject，不需要真实等待：所有时间都通过显式 at 时钟注入。
 *
 * 覆盖：
 *  - 空队列 → items=[] / should_notify=false（调用方不推送）
 *  - 排序确定性：交接(有人等) > 逾期待办 > 待退款 > 7 天内续费/扣款；同优先级到期越早越靠前
 *  - 最多 3 条；稳定 id、source_type/source_id、due/when、摘要、route/route_hint、api_path
 *  - 同一底层来源被交接与待办同时引用/被多个交接引用 → 只出现一次
 *  - done：待办就地完成（is_completed/completed_at 落库）、交接就地接受（accepted/version+1/回执-A）并消失
 *  - snooze：显式 until 到点前隐藏、到点重现；缺 until / until<=at → 400
 *  - ignore：仅当前自然周（北京时间周一）隐藏，下一周重现；显式 week_start 查询旧周仍隐藏
 *  - 个人/家庭状态隔离；权限撤销（成员停用、来源完成/停用）后重算即省略；reimbursements 表缺失时静默跳过
 *  - 私有待办/报销/周期规则/金额永不进入家庭 scope；引用私有来源的交接在家庭 scope 被省略；
 *    家庭 scope 只给聚合数字 family_counts；非接手人不能对家庭交接执行 done
 *  - 全程不调用 fetch（AI/网络禁用时照常工作）；无鉴权 401、非法参数 400、不存在事项 404
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---------------------------------------------------------------------------
// 1) 隔离环境：必须在任何服务端模块被 import 之前设置
// ---------------------------------------------------------------------------
const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-weekly-decisions-test-'));
const ADMIN_KEY = 'lof_weekly_decisions_admin_key_0123456789abcdef';
const ADMIN_NAME = '周决策测试管理员';

process.env.DB_PATH = join(TEST_ROOT, 'bootstrap-placeholder.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = ADMIN_NAME;
process.env.RATE_LIMIT_PER_MIN = '1000000';

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');
const { registerWeeklyDecisionsRoutes } = await import('../src/routes/weekly-decisions.js');
const { ensureWeeklyDecisionsSchema, buildWeeklyDecisionQueue, getWeeklyDecisionReport, applyWeeklyDecisionAction } = await import(
  '../src/lib/weekly-decisions.js'
);

// ---------------------------------------------------------------------------
// 2) 公共工具
// ---------------------------------------------------------------------------
type Method = 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
type Member = { id: string; name: string; role: string; key: string };
type Ctx = { app: any; db: any; admin: Member; a: Member; b: Member; c: Member };
type Res = { status: number; body: any };

const cleanups: Array<() => Promise<void> | void> = [];
let caseSeq = 0;

test.afterEach(async () => {
  while (cleanups.length > 0) {
    const fn = cleanups.pop()!;
    try {
      await fn();
    } catch {
      /* 清理失败不覆盖用例结论 */
    }
  }
});

test.after(() => {
  try {
    rmSync(TEST_ROOT, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

async function call(app: any, method: Method, url: string, who?: Member | null, payload?: unknown): Promise<Res> {
  const headers: Record<string, string> = {};
  if (who) headers['x-api-key'] = who.key;
  if (payload !== undefined) headers['content-type'] = 'application/json';
  const res = await app.inject({
    method,
    url,
    headers,
    ...(payload !== undefined ? { payload: payload as any } : {}),
  });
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

/** 每个用例：独立临时 SQLite + 全新 buildApp + 注册周决策路由 + admin/甲/乙/丙 */
async function setup(): Promise<Ctx> {
  const dir = join(TEST_ROOT, `case-${++caseSeq}-${Date.now()}`);
  mkdirSync(dir, { recursive: true });
  process.env.DB_PATH = join(dir, 'lifeos.db');
  closeDb();
  bootstrapAdmin();
  const app = await buildApp();
  if (!app.hasRoute({ method: 'GET', url: '/api/weekly-decisions' })) {
    registerWeeklyDecisionsRoutes(app);
  }
  const db = getDb();
  ensureWeeklyDecisionsSchema(db);
  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应使用 LIFEOS_ADMIN_KEY 创建 admin');
  const admin: Member = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  cleanups.push(async () => {
    await app.close();
    closeDb();
    rmSync(dir, { recursive: true, force: true });
  });

  const mk = async (name: string): Promise<Member> => {
    const r = await call(app, 'POST', '/api/members', admin, { name });
    assert.equal(r.status, 201, `创建成员 ${name} 失败: ${JSON.stringify(r.body)}`);
    return { id: r.body.id, name: r.body.name, role: r.body.role, key: r.body.api_key };
  };
  const a = await mk('甲');
  const b = await mk('乙');
  const c = await mk('丙');
  return { app, db, admin, a, b, c };
}

// 北京时间周一 10:00
const AT_MON = '2026-12-28T02:00:00.000Z';
const T_CREATED = '2026-12-20T00:00:00.000Z';

function addHandoff(
  db: any,
  h: { id: string; owner: string; assignee: string; title: string; due?: string | null; sourceType?: string; sourceId?: string | null; createdAt?: string },
): void {
  db.prepare(
    `INSERT INTO task_handoffs (id, owner_id, assignee_id, title, source_type, source_id, due_date, note, status, version, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'offered', 1, ?, ?)`,
  ).run(
    h.id,
    h.owner,
    h.assignee,
    h.title,
    h.sourceType ?? 'task',
    h.sourceId ?? null,
    h.due ?? null,
    '交接备注-不应出现在队列摘要里',
    h.createdAt ?? T_CREATED,
    h.createdAt ?? T_CREATED,
  );
}

function addTodo(
  db: any,
  t: { id: string; owner?: string | null; assignee?: string | null; title: string; due: string; completed?: boolean },
): void {
  db.prepare(
    `INSERT INTO todos (id, owner_id, assignee_id, title, due_date, is_completed, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(t.id, t.owner ?? null, t.assignee ?? null, t.title, t.due, t.completed ? 1 : 0, T_CREATED, T_CREATED);
}

function addSubscription(
  db: any,
  s: { id: string; name: string; due: string; active?: boolean; deleted?: boolean },
): void {
  db.prepare(
    `INSERT INTO subscriptions (id, name, amount, billing_cycle, next_billing_date, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, 9.9, 'monthly', ?, ?, ?, ?, ?)`,
  ).run(s.id, s.name, s.due, s.active === false ? 0 : 1, T_CREATED, T_CREATED, s.deleted ? T_CREATED : null);
}

function addReimbursement(
  db: any,
  r: { id: string; owner: string; title: string; status: string; due?: string | null; amountCents?: number; settledCents?: number },
): void {
  db.prepare(
    `INSERT INTO reimbursements (id, owner_id, title, expected_amount_cents, settled_amount_cents, status, due_date, note, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    r.id,
    r.owner,
    r.title,
    r.amountCents ?? 5000,
    r.settledCents ?? 0,
    r.status,
    r.due ?? null,
    '报销备注-私有',
    T_CREATED,
    T_CREATED,
  );
}

function addAfterSalesCase(
  db: any,
  c: { id: string; owner: string; title: string; status?: string; deadline?: string | null },
): void {
  db.prepare(
    `INSERT INTO after_sales_cases (id, owner_id, title, note, status, deadline, version, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)`,
  ).run(
    c.id,
    c.owner,
    c.title,
    '售后备注-私有',
    c.status ?? 'open',
    c.deadline ?? null,
    T_CREATED,
    T_CREATED,
  );
}

function addAfterSalesItem(
  db: any,
  i: {
    id: string;
    caseId: string;
    owner: string;
    name: string;
    status: string;
    resolution?: string;
    refundableCents: number;
    deadline?: string | null;
    lineNo?: number;
  },
): void {
  db.prepare(
    `INSERT INTO after_sales_items (id, case_id, owner_id, line_no, name, paid_cents, refundable_cents, resolution, status, deadline, note, version, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, 1, ?, ?)`,
  ).run(
    i.id,
    i.caseId,
    i.owner,
    i.lineNo ?? 1,
    i.name,
    i.refundableCents,
    i.resolution ?? 'return',
    i.status,
    i.deadline ?? null,
    '售后条目备注-私有',
    T_CREATED,
    T_CREATED,
  );
}

function addAfterSalesRefund(
  db: any,
  r: { id: string; caseId: string; itemId: string; owner: string; amountCents: number; occurredAt?: string },
): void {
  db.prepare(
    `INSERT INTO after_sales_refunds (id, case_id, item_id, owner_id, amount_cents, txn_id, occurred_at, note, idempotency_key, created_at)
     VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, ?)`,
  ).run(
    r.id,
    r.caseId,
    r.itemId,
    r.owner,
    r.amountCents,
    r.occurredAt ?? '2026-12-21',
    '售后退款备注-私有',
    r.id,
    T_CREATED,
  );
}

function addRecurring(
  db: any,
  r: { id: string; owner: string; name: string; dayOfMonth: number; start?: string; active?: boolean; amount?: number },
): void {
  db.prepare(
    `INSERT INTO recurring_rules (id, owner_id, name, amount, type, day_of_month, start_date, is_active, created_at, updated_at)
     VALUES (?, ?, ?, ?, 'expense', ?, ?, ?, ?, ?)`,
  ).run(r.id, r.owner, r.name, r.amount ?? 1234, r.dayOfMonth, r.start ?? '2026-01-01', r.active === false ? 0 : 1, T_CREATED, T_CREATED);
}

async function getQueue(ctx: Ctx, who: Member, scope: 'personal' | 'family' = 'personal', at: string = AT_MON): Promise<any> {
  const r = await call(ctx.app, 'GET', `/api/weekly-decisions?scope=${scope}&at=${encodeURIComponent(at)}`, who);
  assert.equal(r.status, 200, `GET queue 失败: ${JSON.stringify(r.body)}`);
  return r.body;
}

async function act(ctx: Ctx, who: Member, id: string, payload: Record<string, unknown>): Promise<Res> {
  return call(ctx.app, 'POST', `/api/weekly-decisions/${encodeURIComponent(id)}/action`, who, payload);
}

// ---------------------------------------------------------------------------
// 3) 用例
// ---------------------------------------------------------------------------

test('空队列：items=[]、should_notify=false、家庭计数为 0（没有可推送内容）', async () => {
  const ctx = await setup();
  for (const scope of ['personal', 'family'] as const) {
    const q = await getQueue(ctx, ctx.a, scope);
    assert.deepEqual(q.items, []);
    assert.equal(q.should_notify, false);
    assert.equal(q.scope, scope);
    assert.equal(q.counts.visible, 0);
    assert.equal(q.counts.shown, 0);
    assert.equal(q.at, AT_MON);
    assert.equal(q.week_start, '2026-12-28');
    assert.equal(q.week_end, '2027-01-03');
  }
  const w = await call(ctx.app, 'GET', `/api/weekly-decisions/weekly?scope=family&at=${encodeURIComponent(AT_MON)}`, ctx.a);
  assert.equal(w.status, 200);
  assert.deepEqual(w.body.queue, []);
  assert.deepEqual(w.body.family_counts, { waiting_handoffs: 0, overdue_shared_todos: 0, upcoming_subscriptions: 0, total: 0 });
  assert.equal(w.body.should_notify, false);
});

test('排序确定性 + 最多 3 条 + 来源链接字段', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;

  // 交接（有人等）：到期越早越靠前
  addHandoff(db, { id: 'h_late', owner: b.id, assignee: a.id, title: '晚到交接', due: '2026-12-30', createdAt: '2026-12-26T00:00:00.000Z' });
  addHandoff(db, { id: 'h_early', owner: b.id, assignee: a.id, title: '早到交接', due: '2026-12-29', createdAt: '2026-12-25T00:00:00.000Z' });
  // 逾期待办（A 私有）
  addTodo(db, { id: 't_old', owner: a.id, title: '最早已逾期待办', due: '2026-12-20' });
  addTodo(db, { id: 't_new', owner: a.id, title: '较晚逾期待办', due: '2026-12-26' });
  addTodo(db, { id: 't_today', owner: a.id, title: '今天到期不算逾期', due: '2026-12-28' });
  addTodo(db, { id: 't_future', owner: a.id, title: '未来到期', due: '2026-12-29' });
  addTodo(db, { id: 't_done', owner: a.id, title: '已完成待办', due: '2026-12-01', completed: true });
  addTodo(db, { id: 't_other', owner: b.id, title: '乙的私有待办', due: '2026-12-01' });

  // 订阅：今天 ~ 今天+7 天（含边界）且 active 才进入
  addSubscription(db, { id: 's_in', name: '本周会员', due: '2026-12-29' });
  addSubscription(db, { id: 's_edge', name: '边界续费', due: '2027-01-04' });
  addSubscription(db, { id: 's_out', name: '超出 7 天', due: '2027-01-05' });
  addSubscription(db, { id: 's_inactive', name: '停用订阅', due: '2026-12-29', active: false });
  addSubscription(db, { id: 's_deleted', name: '已删订阅', due: '2026-12-29', deleted: true });

  // 待退款待办：open / partial 算；settled 不算；别人的不算
  addReimbursement(db, { id: 'r_open', owner: a.id, title: '待到账退款', status: 'open', due: '2026-12-22' });
  addReimbursement(db, { id: 'r_settled', owner: a.id, title: '已到账退款', status: 'settled', due: '2026-12-22' });
  addReimbursement(db, { id: 'r_other', owner: b.id, title: '乙的退款', status: 'partial', due: '2026-12-22' });

  // 周期规则：仅个人，7 天内触发（12-31 在范围内）
  addRecurring(db, { id: 'rr_a', owner: a.id, name: '每月定投', dayOfMonth: 31 });

  const q = await getQueue(ctx, a, 'personal');
  assert.equal(q.should_notify, true);
  assert.equal(q.counts.visible, 8, `可见候选应为 8，实际 ${q.counts.visible}`);
  assert.equal(q.counts.shown, 3);
  assert.deepEqual(q.counts.by_kind, { handoff: 2, todo: 2, renewal: 3, refund: 1 });

  // 排序：交接 > 逾期待办 > 待退款 > 续费/扣款；同桶按到期日升序
  assert.deepEqual(
    q.items.map((i: any) => i.id),
    ['personal:task_handoff:h_early', 'personal:task_handoff:h_late', 'personal:todo:t_old'],
  );
  assert.deepEqual(
    q.items.map((i: any) => i.rank),
    [1, 2, 3],
  );

  const first = q.items[0];
  assert.equal(first.kind, 'handoff');
  assert.equal(first.source_type, 'task_handoff');
  assert.equal(first.source_id, 'h_early');
  assert.equal(first.due, '2026-12-29');
  assert.equal(first.when, '2026-12-29');
  assert.equal(first.summary, '待你接手：早到交接');
  assert.equal(first.route, '/task-handoffs/h_early');
  assert.equal(first.route_hint, '/task-handoffs/h_early');
  assert.equal(first.api_path, '/api/task-handoffs/h_early');
  assert.equal(first.actionable, true);
  assert.deepEqual(first.actions, ['done', 'snooze', 'ignore']);
  assert.equal(first.done_meaning, 'accept_handoff');

  const second = q.items[1];
  assert.equal(second.summary, '待你接手：晚到交接');

  const third = q.items[2];
  assert.equal(third.kind, 'todo');
  assert.equal(third.source_type, 'todo');
  assert.equal(third.due, '2026-12-20');
  assert.match(third.summary, /^已逾期\d+天：最早已逾期待办$/);
  assert.equal(third.route_hint, '/todos/t_old');
  assert.equal(third.api_path, '/api/todos/t_old');
  assert.equal(third.done_meaning, 'complete_todo');

  // 摘要不含 note 等私有备注
  assert.ok(!JSON.stringify(q).includes('交接备注'));
  assert.ok(!JSON.stringify(q).includes('报销备注'));

  // 停用边界订阅后再算：不再计入
  db.prepare('UPDATE subscriptions SET is_active = 0 WHERE id = ?').run('s_edge');
  const q2 = await getQueue(ctx, a, 'personal');
  assert.equal(q2.counts.by_kind.renewal, 2);
});

test('同一底层来源被交接与待办/多个交接引用只出现一次', async () => {
  const ctx = await setup();
  const { db, a, b, c } = ctx;
  addTodo(db, { id: 'tdup', owner: a.id, title: '重复来源待办', due: '2026-12-20' });
  addHandoff(db, { id: 'h_dup1', owner: b.id, assignee: a.id, title: '交接一', sourceType: 'todo', sourceId: 'tdup', due: '2026-12-29', createdAt: '2026-12-20T00:00:00.000Z' });
  addHandoff(db, { id: 'h_dup2', owner: c.id, assignee: a.id, title: '交接二', sourceType: 'todo', sourceId: 'tdup', due: '2026-12-30', createdAt: '2026-12-21T00:00:00.000Z' });

  const q = await getQueue(ctx, a, 'personal');
  assert.equal(q.counts.visible, 1, '同一 todo 来源应只保留排名最高的一条');
  assert.equal(q.items.length, 1);
  assert.equal(q.items[0].id, 'personal:task_handoff:h_dup1');
  assert.equal(q.items[0].source_id, 'h_dup1');
  assert.ok(!q.items.some((i: any) => i.id === 'personal:todo:tdup'));
  assert.ok(!q.items.some((i: any) => i.source_id === 'h_dup2'));
  assert.equal(q.counts.by_kind.todo, 0);
  // 底层待办仍在，未被动过
  const todo = db.prepare('SELECT is_completed FROM todos WHERE id = ?').get('tdup') as any;
  assert.equal(todo.is_completed, 0);
});

test('done：待办就地完成、交接就地接受，随后消失；重复处理 404', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;
  addHandoff(db, { id: 'h1', owner: b.id, assignee: a.id, title: '待接受交接', due: '2026-12-29' });
  addTodo(db, { id: 't1', owner: a.id, title: '待完成待办', due: '2026-12-20' });

  const before = await getQueue(ctx, a, 'personal');
  assert.deepEqual(before.items.map((i: any) => i.id), ['personal:task_handoff:h1', 'personal:todo:t1']);

  // 1) done 待办 → 原表真实完成
  const rTodo = await act(ctx, a, 'personal:todo:t1', { action: 'done', at: AT_MON });
  assert.equal(rTodo.status, 200, JSON.stringify(rTodo.body));
  assert.equal(rTodo.body.ok, true);
  assert.equal(rTodo.body.action, 'done');
  assert.equal(rTodo.body.handled, true);
  assert.equal(rTodo.body.source_mutated, true);
  assert.equal(rTodo.body.done_meaning, 'complete_todo');
  const todoRow = db.prepare('SELECT is_completed, completed_at FROM todos WHERE id = ?').get('t1') as any;
  assert.equal(todoRow.is_completed, 1);
  assert.equal(todoRow.completed_at, AT_MON);

  const mid = await getQueue(ctx, a, 'personal');
  assert.deepEqual(mid.items.map((i: any) => i.id), ['personal:task_handoff:h1']);
  assert.equal(mid.counts.hidden_done, 1);

  // 2) done 交接 → 走既有接受语义：accepted / version+1 / accepted_by / 回执 -A
  const rHandoff = await act(ctx, a, 'personal:task_handoff:h1', { action: 'done', at: AT_MON });
  assert.equal(rHandoff.status, 200, JSON.stringify(rHandoff.body));
  assert.equal(rHandoff.body.source_mutated, true);
  assert.equal(rHandoff.body.done_meaning, 'accept_handoff');
  assert.equal(rHandoff.body.source.status, 'accepted');
  assert.equal(rHandoff.body.source.accepted_by, a.id);
  assert.equal(rHandoff.body.source.version, 2);
  assert.match(String(rHandoff.body.source.receipt_no), /-A$/);
  const hRow = db.prepare('SELECT status, accepted_by, version, receipt_no, responded_at FROM task_handoffs WHERE id = ?').get('h1') as any;
  assert.equal(hRow.status, 'accepted');
  assert.equal(hRow.accepted_by, a.id);
  assert.equal(hRow.version, 2);
  assert.equal(hRow.receipt_no, rHandoff.body.source.receipt_no);
  assert.equal(hRow.responded_at, AT_MON);

  // 3) 完成后不再出现，空队列不通知
  const after = await getQueue(ctx, a, 'personal');
  assert.deepEqual(after.items, []);
  assert.equal(after.should_notify, false);
  assert.equal(after.counts.visible, 0);
  assert.equal(after.counts.hidden_done, 2);

  // 4) 对已完成事项重复 done → 404，不再改原记录
  const again = await act(ctx, a, 'personal:todo:t1', { action: 'done', at: AT_MON });
  assert.equal(again.status, 404);
  const again2 = await act(ctx, a, 'personal:task_handoff:h1', { action: 'done', at: AT_MON });
  assert.equal(again2.status, 404);

  // 5) 家庭周报 empty + counts 0
  const w = await call(ctx.app, 'GET', `/api/weekly-decisions/weekly?scope=personal&at=${encodeURIComponent(AT_MON)}`, a);
  assert.equal(w.status, 200);
  assert.deepEqual(w.body.queue, []);
  assert.equal(w.body.family_counts.total, 0);
});

test('snooze：显式 until 前隐藏、到点重现（只认注入时钟，不真实等待）', async () => {
  const ctx = await setup();
  const { db, a } = ctx;
  addTodo(db, { id: 't_snooze', owner: a.id, title: '稍后处理待办', due: '2026-12-20' });

  const q0 = await getQueue(ctx, a, 'personal', AT_MON);
  assert.equal(q0.items.length, 1);

  // 缺 until / until<=at 均拒绝
  const missing = await act(ctx, a, 'personal:todo:t_snooze', { action: 'snooze', at: AT_MON });
  assert.equal(missing.status, 400);
  const past = await act(ctx, a, 'personal:todo:t_snooze', { action: 'snooze', until: AT_MON, at: AT_MON });
  assert.equal(past.status, 400);

  const until = '2026-12-30T02:00:00.000Z';
  const r = await act(ctx, a, 'personal:todo:t_snooze', { action: 'snooze', until, at: AT_MON });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.action, 'snooze');
  assert.equal(r.body.handled, true);
  assert.equal(r.body.source_mutated, false);
  assert.equal(r.body.until, until);
  // snooze 不改原待办状态
  const todoRow = db.prepare('SELECT is_completed FROM todos WHERE id = ?').get('t_snooze') as any;
  assert.equal(todoRow.is_completed, 0);

  // 到点前 1 毫秒仍隐藏
  const before = await getQueue(ctx, a, 'personal', '2026-12-30T01:59:59.999Z');
  assert.deepEqual(before.items, []);
  assert.equal(before.should_notify, false);
  assert.equal(before.counts.hidden_snoozed, 1);

  // 到点即重现
  const due = await getQueue(ctx, a, 'personal', until);
  assert.deepEqual(due.items.map((i: any) => i.id), ['personal:todo:t_snooze']);
  assert.equal(due.should_notify, true);
  assert.equal(due.counts.hidden_snoozed, 0);

  // 纯日期 until 按北京时间当天 00:00 解释
  const atNow = '2026-12-30T02:00:00.000Z';
  const r2 = await act(ctx, a, 'personal:todo:t_snooze', { action: 'snooze', until: '2026-12-31', at: atNow });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.until, '2026-12-30T16:00:00.000Z');
  assert.equal((await getQueue(ctx, a, 'personal', '2026-12-30T15:59:59.999Z')).items.length, 0);
  assert.equal((await getQueue(ctx, a, 'personal', '2026-12-30T16:00:00.000Z')).items.length, 1);
});

test('ignore：仅本周隐藏，下周一重现；个人/家庭状态互相隔离', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;
  addTodo(db, { id: 't_ign', owner: a.id, title: '本周不处理的私事', due: '2026-12-20' });
  addTodo(db, { id: 't_shared_ign', owner: null, title: '本周不处理的共享事', due: '2026-12-20' });

  // 北京时间周四
  const AT_THU = '2026-12-31T02:00:00.000Z';
  const r = await act(ctx, a, 'personal:todo:t_ign', { action: 'ignore', at: AT_THU });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.action, 'ignore');
  assert.equal(r.body.source_mutated, false);
  assert.equal(r.body.week_start, '2026-12-28');
  assert.equal(r.body.reappears_on, '2027-01-04');

  // 同周内（周日 23:59:59 北京时间）仍隐藏
  const sameWeek = await getQueue(ctx, a, 'personal', '2027-01-03T15:59:59.999Z');
  assert.deepEqual(sameWeek.items.map((i: any) => i.id), ['personal:todo:t_shared_ign']);
  assert.equal(sameWeek.counts.hidden_ignored, 1);
  // 显式查询旧周 week_start=2026-12-28：即使时钟已到新周，旧周仍隐藏
  const oldWeek = await call(
    ctx.app,
    'GET',
    `/api/weekly-decisions/weekly?scope=personal&week_start=2026-12-28&at=${encodeURIComponent('2027-01-04T02:00:00.000Z')}`,
    a,
  );
  assert.equal(oldWeek.status, 200);
  assert.ok(!oldWeek.body.queue.some((i: any) => i.id === 'personal:todo:t_ign'));
  assert.equal(oldWeek.body.week_start, '2026-12-28');

  // 北京时间下周一 00:00（UTC 周日 16:00）→ 自动重现
  const nextWeek = await getQueue(ctx, a, 'personal', '2027-01-03T16:00:00.000Z');
  assert.deepEqual(nextWeek.items.map((i: any) => i.id).sort(), ['personal:todo:t_ign', 'personal:todo:t_shared_ign']);
  assert.equal(nextWeek.counts.hidden_ignored, 0);

  // 状态隔离：A 在 personal 忽略共享事，不影响 A 的 family，也不影响 B
  const rShared = await act(ctx, a, 'personal:todo:t_shared_ign', { action: 'ignore', at: AT_THU });
  assert.equal(rShared.status, 200, JSON.stringify(rShared.body));
  const aFamily = await getQueue(ctx, a, 'family', AT_THU);
  assert.ok(aFamily.items.some((i: any) => i.id === 'family:todo:t_shared_ign'), '家庭 scope 不应被个人 ignore 影响');
  const bFamily = await getQueue(ctx, b, 'family', AT_THU);
  assert.ok(bFamily.items.some((i: any) => i.id === 'family:todo:t_shared_ign'));
  // A 在 family 忽略后，A 的 family 隐藏，但 B 的 family 仍可见
  const rFam = await act(ctx, a, 'family:todo:t_shared_ign', { action: 'ignore', at: AT_THU });
  assert.equal(rFam.status, 200, JSON.stringify(rFam.body));
  const aFamily2 = await getQueue(ctx, a, 'family', AT_THU);
  assert.equal(aFamily2.items.length, 0);
  assert.equal(aFamily2.counts.hidden_ignored, 1);
  const bFamily2 = await getQueue(ctx, b, 'family', AT_THU);
  assert.ok(bFamily2.items.some((i: any) => i.id === 'family:todo:t_shared_ign'));
  // 下周 A 的 family 重现
  const aFamilyNext = await getQueue(ctx, a, 'family', '2027-01-04T02:00:00.000Z');
  assert.ok(aFamilyNext.items.some((i: any) => i.id === 'family:todo:t_shared_ign'));

  // ignore 指定不存在的 until 字段被忽略（只影响本周）
  const rr = await act(ctx, a, 'personal:todo:t_ign', { action: 'ignore', until: '2030-01-01T00:00:00.000Z', at: AT_THU });
  assert.equal(rr.status, 200);
  assert.equal((await getQueue(ctx, a, 'personal', '2027-01-04T02:00:00.000Z')).items.length, 2);
});

test('撤销/失效后重算即省略：成员停用、来源完成、订阅停用；reimbursements 表缺失不硬依赖', async () => {
  const ctx = await setup();
  const { db, a, b, c } = ctx;
  addHandoff(db, { id: 'h_rev', owner: b.id, assignee: a.id, title: '乙交接给甲', due: '2026-12-29' });
  addTodo(db, { id: 't_src', owner: a.id, title: '交接引用的待办', due: '2026-12-20', completed: true });
  addHandoff(db, { id: 'h_src_done', owner: c.id, assignee: a.id, title: '引用已完成待办的交接', sourceType: 'todo', sourceId: 't_src', due: '2026-12-28' });
  addSubscription(db, { id: 's_cancel', name: '已取消订阅', due: '2026-12-29', active: false });
  addHandoff(db, { id: 'h_src_cancel', owner: c.id, assignee: a.id, title: '引用已取消订阅的交接', sourceType: 'subscription', sourceId: 's_cancel', due: '2026-12-29' });
  addReimbursement(db, { id: 'r_drop', owner: a.id, title: '退款将被删表', status: 'open', due: '2026-12-22' });

  const before = await getQueue(ctx, a, 'personal');
  assert.deepEqual(before.items.map((i: any) => i.id), ['personal:task_handoff:h_rev', 'personal:reimbursement:r_drop']);
  assert.equal(before.counts.by_kind.refund, 1);

  // 1) 撤销乙的成员资格（停用 + 软删）→ 乙发给甲的交接不再出现
  db.prepare('UPDATE members SET is_active = 0, deleted_at = ? WHERE id = ?').run('2026-12-28T03:00:00.000Z', b.id);
  // 2) reimbursements 表不存在（模块表未装）→ 静默跳过，不报错
  db.exec('DROP TABLE reimbursements');
  const after = await getQueue(ctx, a, 'personal');
  assert.deepEqual(after.items, []);
  assert.equal(after.should_notify, false);
  assert.equal(after.counts.visible, 0);

  // 3) 家庭 scope 同样看不到被撤销成员相关的交接
  const fam = await getQueue(ctx, a, 'family');
  assert.ok(!fam.items.some((i: any) => i.source_id === 'h_rev'));

  // 4) 纯函数直接调用同样安全（表缺失也不抛）
  const direct = buildWeeklyDecisionQueue(db, { id: a.id }, { scope: 'personal', at: AT_MON });
  assert.equal(direct.items.length, 0);
});

test('私有/家庭隔离：家庭 scope 不泄露私有待办、报销、周期账与金额；引用私有来源的交接被省略；仅给安全聚合计数', async () => {
  const ctx = await setup();
  const { app, db, a, b, c } = ctx;

  // 甲私有
  addTodo(db, { id: 't_priv', owner: a.id, title: '甲私密待办X', due: '2026-12-20' });
  addReimbursement(db, { id: 'r_priv', owner: a.id, title: '甲私密报销金额8888', status: 'open', due: '2026-12-22', amountCents: 888800 });
  addRecurring(db, { id: 'rr_priv', owner: a.id, name: '甲私密周期账8888', dayOfMonth: 31, amount: 12345 });
  // 乙私有
  addTodo(db, { id: 't_b_priv', owner: b.id, assignee: b.id, title: '乙私密待办', due: '2026-12-20' });
  // 共享
  addTodo(db, { id: 't_family_shared', owner: null, title: '全家共享待办', due: '2026-12-20' });
  addSubscription(db, { id: 's_family', name: '家庭会员', due: '2026-12-30' });
  // 交接：一个索引私有 todo（应只在甲个人出现，家庭省略）；一个是纯任务交接
  addHandoff(db, { id: 'h_private_src', owner: c.id, assignee: a.id, title: '交接涉及甲私密待办', sourceType: 'todo', sourceId: 't_priv', due: '2026-12-28', createdAt: '2026-12-24T00:00:00.000Z' });
  addHandoff(db, { id: 'h_family', owner: b.id, assignee: a.id, title: '家庭交接给甲', due: '2026-12-29', createdAt: '2026-12-25T00:00:00.000Z' });

  // ---- 甲的个人：交接去重后私有 todo 不再单独出现；私有退款/周期账计入候选 ----
  const aPersonal = await getQueue(ctx, a, 'personal');
  assert.equal(aPersonal.counts.visible, 6);
  assert.deepEqual(aPersonal.counts.by_kind, { handoff: 2, todo: 1, renewal: 2, refund: 1 });
  assert.deepEqual(
    aPersonal.items.map((i: any) => i.id),
    ['personal:task_handoff:h_private_src', 'personal:task_handoff:h_family', 'personal:todo:t_family_shared'],
  );
  assert.ok(!aPersonal.items.some((i: any) => i.id === 'personal:todo:t_priv'), '底层 todo 被交接引用，只出现一次');
  assert.equal(aPersonal.items.filter((i: any) => i.source_type === 'todo' && i.source_id === 't_priv').length, 0);
  assert.equal(aPersonal.items[0].source_id, 'h_private_src');

  // ---- 甲的 family：只保留共享交接/共享待办/订阅；私有来源交接被省略 ----
  const aFamily = await getQueue(ctx, a, 'family');
  assert.deepEqual(
    aFamily.items.map((i: any) => i.id),
    ['family:task_handoff:h_family', 'family:todo:t_family_shared', 'family:subscription:s_family:2026-12-30'],
  );
  assert.equal(aFamily.counts.visible, 3);
  assert.deepEqual(aFamily.counts.by_kind, { handoff: 1, todo: 1, renewal: 1, refund: 0 });
  const aFamilyJson = JSON.stringify(aFamily);
  for (const secret of ['甲私密待办X', '甲私密报销金额8888', '甲私密周期账8888', '乙私密待办', '8888', '12345', 'r_priv', 'rr_priv', 't_priv', 'h_private_src', '报销备注', '交接备注', 'expected_amount_cents']) {
    assert.ok(!aFamilyJson.includes(secret), `家庭 scope 不应包含私有内容: ${secret}`);
  }
  // 摘要字段逐个检查
  for (const item of aFamily.items) {
    assert.ok(!JSON.stringify(item.summary).includes('私密'), '家庭摘要不得包含私有事项');
  }

  // ---- 家庭周报：queue 别名 + 仅聚合计数 ----
  const w = await call(app, 'GET', `/api/weekly-decisions/weekly?scope=family&at=${encodeURIComponent(AT_MON)}`, a);
  assert.equal(w.status, 200, JSON.stringify(w.body));
  assert.deepEqual(w.body.queue, w.body.items);
  assert.deepEqual(w.body.family_counts, { waiting_handoffs: 1, overdue_shared_todos: 1, upcoming_subscriptions: 1, total: 3 });
  const wJson = JSON.stringify(w.body);
  for (const secret of ['甲私密待办X', '甲私密报销金额8888', '甲私密周期账8888', '乙私密待办', '8888', '12345', 'r_priv', 'rr_priv', 't_priv']) {
    assert.ok(!wJson.includes(secret), `家庭周报不应包含私有内容: ${secret}`);
  }
  // 个人周报同样带安全家庭计数（与 scope 无关的共享聚合）
  const wPersonal = await call(app, 'GET', `/api/weekly-decisions/weekly?scope=personal&at=${encodeURIComponent(AT_MON)}`, a);
  assert.equal(wPersonal.status, 200);
  assert.deepEqual(wPersonal.body.family_counts, { waiting_handoffs: 1, overdue_shared_todos: 1, upcoming_subscriptions: 1, total: 3 });

  // ---- 乙的家庭视图：看得到共享交接，但不是接手人 → 不可 done，摘要为“待甲接手” ----
  const bFamily = await getQueue(ctx, b, 'family');
  assert.deepEqual(
    bFamily.items.map((i: any) => i.id),
    ['family:task_handoff:h_family', 'family:todo:t_family_shared', 'family:subscription:s_family:2026-12-30'],
  );
  const bHandoff = bFamily.items[0];
  assert.equal(bHandoff.actionable, false);
  assert.deepEqual(bHandoff.actions, ['snooze', 'ignore']);
  assert.equal(bHandoff.summary, '待甲接手：家庭交接给甲');
  const bDone = await act(ctx, b, 'family:task_handoff:h_family', { action: 'done', at: AT_MON });
  assert.equal(bDone.status, 403, JSON.stringify(bDone.body));
  const still = db.prepare('SELECT status FROM task_handoffs WHERE id = ?').get('h_family') as any;
  assert.equal(still.status, 'offered', '无权的 done 不得改写原记录');

  // ---- 乙的个人视图：只看到自己的私有项 + 共享项，绝不出现甲的私有内容 ----
  const bPersonal = await getQueue(ctx, b, 'personal');
  const bJson = JSON.stringify(bPersonal);
  for (const secret of ['甲私密待办X', '甲私密报销金额8888', '甲私密周期账8888', 't_priv', 'r_priv', 'rr_priv']) {
    assert.ok(!bJson.includes(secret), `乙的个人队列不应包含甲的私有内容: ${secret}`);
  }
  assert.ok(bPersonal.items.some((i: any) => i.id === 'personal:todo:t_b_priv'));

  // ---- 家庭共享待办：任一成员都可 done，且原表真实完成、随后双方都看不到 ----
  const sharedDone = await act(ctx, b, 'family:todo:t_family_shared', { action: 'done', at: AT_MON });
  assert.equal(sharedDone.status, 200, JSON.stringify(sharedDone.body));
  assert.equal(sharedDone.body.source_mutated, true);
  const sharedRow = db.prepare('SELECT is_completed FROM todos WHERE id = ?').get('t_family_shared') as any;
  assert.equal(sharedRow.is_completed, 1);
  const aFamilyAfter = await getQueue(ctx, a, 'family');
  assert.ok(!aFamilyAfter.items.some((i: any) => i.id === 'family:todo:t_family_shared'));
  const bFamilyAfter = await getQueue(ctx, b, 'family');
  assert.ok(!bFamilyAfter.items.some((i: any) => i.id === 'family:todo:t_family_shared'));

  // ---- 无 AI / 无网络：把 globalThis.fetch 换成直接抛错的哨兵，所有接口仍照常工作 ----
  const originalFetch = globalThis.fetch;
  let fetchCalls = 0;
  globalThis.fetch = (async () => {
    fetchCalls += 1;
    throw new Error('weekly-decisions 不应发起任何网络/AI 调用');
  }) as typeof fetch;
  try {
    const q1 = await getQueue(ctx, a, 'personal');
    const q2 = await getQueue(ctx, a, 'family');
    const q3 = await getQueue(ctx, b, 'personal');
    const w1 = await call(app, 'GET', `/api/weekly-decisions/weekly?week_start=2026-12-28&at=${encodeURIComponent(AT_MON)}`, a);
    assert.equal(q1.items.length > 0, true);
    assert.equal(q2.items.length > 0, true);
    assert.equal(q3.items.length > 0, true);
    assert.equal(w1.status, 200);
    assert.equal(fetchCalls, 0, '队列/周报接口不得调用 fetch');
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('参数校验与鉴权：401、非法 scope/at/week_start、非法 action、未知事项 404', async () => {
  const ctx = await setup();
  const { app, db, a } = ctx;

  const noAuth = await call(app, 'GET', `/api/weekly-decisions?scope=personal&at=${encodeURIComponent(AT_MON)}`, null);
  assert.equal(noAuth.status, 401);
  const noAuthWeekly = await call(app, 'GET', '/api/weekly-decisions/weekly', null);
  assert.equal(noAuthWeekly.status, 401);

  assert.equal((await call(app, 'GET', '/api/weekly-decisions?scope=team', a)).status, 400);
  assert.equal((await call(app, 'GET', '/api/weekly-decisions?at=not-a-date', a)).status, 400);
  assert.equal((await call(app, 'GET', '/api/weekly-decisions?at=2026-02-30', a)).status, 400);
  // week_start 必须是周一
  assert.equal((await call(app, 'GET', '/api/weekly-decisions/weekly?week_start=2026-12-29', a)).status, 400);
  assert.equal((await call(app, 'GET', '/api/weekly-decisions/weekly?week_start=bad', a)).status, 400);
  assert.equal((await call(app, 'GET', '/api/weekly-decisions/weekly?week_start=2026-12-28', a)).status, 200);

  // 纯日期 at 按北京时间解释
  addTodo(db, { id: 't_date', owner: a.id, title: '日期时钟待办', due: '2026-12-20' });
  const rDate = await call(app, 'GET', '/api/weekly-decisions?scope=personal&at=2026-12-28', a);
  assert.equal(rDate.status, 200);
  assert.equal(rDate.body.at, '2026-12-27T16:00:00.000Z');
  assert.equal(rDate.body.items.length, 1);

  assert.equal((await act(ctx, a, 'personal:todo:t_date', { action: 'nope' })).status, 400);
  assert.equal((await act(ctx, a, 'personal:todo:missing', { action: 'done', at: AT_MON })).status, 404);
  assert.equal((await act(ctx, a, 'family:todo:t_date', { action: 'done', at: AT_MON })).status, 404, 'scope 不一致不能跨 scope 处理');
  assert.equal((await act(ctx, a, 'personal:todo:t_date', { action: 'ignore', scope: 'family', at: AT_MON })).status, 400);
  assert.equal((await act(ctx, a, 'personal:todo:t_date', { action: 'snooze', until: 'bad-date', at: AT_MON })).status, 400);

  // 不带 scope 的纯函数调用默认 personal
  const directQueue = buildWeeklyDecisionQueue(db, { id: a.id }, { at: AT_MON });
  assert.equal(directQueue.scope, 'personal');
  assert.equal(directQueue.items.length, 1);
  const directReport = getWeeklyDecisionReport(db, { id: a.id }, { at: AT_MON });
  assert.equal(directReport.queue.length, 1);
  assert.equal(directReport.family_counts.total, 0, '私有待办不计入家庭公共计数');
  const directAction = applyWeeklyDecisionAction(db, { id: a.id }, { id: 'personal:todo:t_date', action: 'done', at: AT_MON });
  assert.equal(directAction.source_mutated, true);
  // 停用成员不能读取队列
  db.prepare('UPDATE members SET is_active = 0 WHERE id = ?').run(a.id);
  assert.throws(() => buildWeeklyDecisionQueue(db, { id: a.id }, { at: AT_MON }), /成员不存在或已停用/);
});

test('报销文案：待处理改称“报销待到账”，部分到账显示剩余；知道了不结款，知道了/延后/忽略互不影响', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;

  addReimbursement(db, { id: 'r_open', owner: a.id, title: '差旅报销', status: 'open', due: '2026-12-22', amountCents: 8800 });
  addReimbursement(db, { id: 'r_part', owner: a.id, title: '部分到账的差旅费', status: 'partial', due: '2026-12-23', amountCents: 5000, settledCents: 2000 });
  addReimbursement(db, { id: 'r_zero', owner: a.id, title: '状态异常的部分到账', status: 'partial', due: '2026-12-24', amountCents: 5000, settledCents: 5000 });
  // 已结清的不出现；别人的报销（即便 partial）也不出现在甲这里
  addReimbursement(db, { id: 'r_settled', owner: a.id, title: '已结清报销', status: 'settled', due: '2026-12-22' });
  addReimbursement(db, { id: 'r_other', owner: b.id, title: '乙的报销', status: 'partial', due: '2026-12-22', amountCents: 5000, settledCents: 2500 });

  const q = await getQueue(ctx, a, 'personal');
  assert.equal(q.counts.visible, 3);
  assert.equal(q.counts.shown, 3);
  assert.deepEqual(q.counts.by_kind, { handoff: 0, todo: 0, renewal: 0, refund: 3 });
  assert.deepEqual(
    q.items.map((i: any) => i.id),
    ['personal:reimbursement:r_open', 'personal:reimbursement:r_part', 'personal:reimbursement:r_zero'],
  );
  const [open, part, zero] = q.items;
  assert.equal(open.source_type, 'reimbursement', '报销来源仍是 reimbursement（不是售后）');
  assert.equal(open.kind, 'refund');
  assert.equal(open.summary, '报销待到账：差旅报销');
  assert.equal(open.due, '2026-12-22');
  assert.equal(open.when, '2026-12-22');
  assert.equal(open.route, '/reimbursements/r_open');
  assert.equal(open.route_hint, '/reimbursements/r_open');
  assert.equal(open.api_path, '/api/reimbursements/r_open');
  assert.equal(open.done_meaning, 'acknowledge');
  assert.deepEqual(open.actions, ['done', 'snooze', 'ignore']);

  assert.equal(part.summary, '报销待到账（部分到账，剩余 30.00 元）：部分到账的差旅费');
  assert.equal(part.route_hint, '/reimbursements/r_part');
  assert.equal(zero.summary, '报销待到账（部分到账）：状态异常的部分到账');
  const qJson = JSON.stringify(q);
  assert.ok(!qJson.includes('退款待到账'), '报销不再写成“退款待到账”');
  assert.ok(!qJson.includes('r_other'), '乙的报销不得进入甲的队列');
  assert.ok(!qJson.includes('r_settled'), '已结清报销不得进入队列');
  assert.ok(!qJson.includes('报销备注-私有'), '摘要不得带出私有备注');
  assert.ok(!qJson.includes('乙的报销'));

  // 知道了：只记录状态，不改报销单状态与已到账金额。
  const done = await act(ctx, a, 'personal:reimbursement:r_part', { action: 'done', at: AT_MON });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  assert.equal(done.body.source_mutated, false);
  assert.equal(done.body.done_meaning, 'acknowledge');
  const partRow = db.prepare('SELECT status, settled_amount_cents, expected_amount_cents FROM reimbursements WHERE id = ?').get('r_part') as any;
  assert.equal(partRow.status, 'partial');
  assert.equal(partRow.settled_amount_cents, 2000);
  assert.equal(partRow.expected_amount_cents, 5000);

  // 延后、忽略分别独立：从同一时点看各隐藏各的，互不覆盖。
  const until = '2026-12-30T02:00:00.000Z';
  const snoozed = await act(ctx, a, 'personal:reimbursement:r_open', { action: 'snooze', until, at: AT_MON });
  assert.equal(snoozed.status, 200, JSON.stringify(snoozed.body));
  assert.equal(snoozed.body.source_mutated, false);
  const ignored = await act(ctx, a, 'personal:reimbursement:r_zero', { action: 'ignore', at: AT_MON });
  assert.equal(ignored.status, 200, JSON.stringify(ignored.body));
  assert.equal(ignored.body.source_mutated, false);

  const after = await getQueue(ctx, a, 'personal');
  assert.deepEqual(after.items, []);
  assert.equal(after.counts.hidden_done, 1);
  assert.equal(after.counts.hidden_snoozed, 1);
  assert.equal(after.counts.hidden_ignored, 1);
  assert.equal(after.counts.visible, 0);
  const openRow = db.prepare('SELECT status, settled_amount_cents FROM reimbursements WHERE id = ?').get('r_open') as any;
  const zeroRow = db.prepare('SELECT status, settled_amount_cents FROM reimbursements WHERE id = ?').get('r_zero') as any;
  assert.deepEqual([openRow.status, openRow.settled_amount_cents], ['open', 0]);
  assert.deepEqual([zeroRow.status, zeroRow.settled_amount_cents], ['partial', 5000]);

  // 延后到点后只重现 r_open；done/ignore 的仍各自隐藏。
  const dueAgain = await getQueue(ctx, a, 'personal', until);
  assert.deepEqual(dueAgain.items.map((i: any) => i.id), ['personal:reimbursement:r_open']);
  assert.equal(dueAgain.counts.hidden_done, 1);
  assert.equal(dueAgain.counts.hidden_ignored, 1);

  // 私人报销不进家庭队列/周报，也不泄露给乙。
  const fam = await getQueue(ctx, a, 'family');
  assert.deepEqual(fam.items, []);
  assert.equal(fam.counts.by_kind.refund, 0);
  for (const secret of ['r_open', 'r_part', 'r_zero', '差旅报销', '部分到账的差旅费', '报销备注-私有']) {
    assert.ok(!JSON.stringify(fam).includes(secret), `家庭队列不得出现私有报销: ${secret}`);
  }
  const bQueue = await getQueue(ctx, b, 'personal');
  assert.deepEqual(bQueue.items.map((i: any) => i.id), ['personal:reimbursement:r_other']);
});

test('售后条目：仅本人退货的待退款/部分到账进入个人队列；寄回/换货/保修不算退款；期限未知留空', async () => {
  const ctx = await setup();
  const { db, a, b } = ctx;

  addAfterSalesCase(db, { id: 'c_a', owner: a.id, title: '甲的售后单' });
  addAfterSalesCase(db, { id: 'c_b', owner: b.id, title: '乙的售后单' });

  // 甲：应进入的三条
  addAfterSalesItem(db, {
    id: 'i_await', caseId: 'c_a', owner: a.id, name: '降噪耳机', status: 'awaiting_refund', refundableCents: 3000, deadline: '2027-01-05',
  });
  addAfterSalesItem(db, {
    id: 'i_part', caseId: 'c_a', owner: a.id, name: '机械键盘', status: 'partially_refunded', refundableCents: 3000, deadline: null, lineNo: 2,
  });
  addAfterSalesRefund(db, { id: 'rf_part_1', caseId: 'c_a', itemId: 'i_part', owner: a.id, amountCents: 1200 });
  addAfterSalesItem(db, {
    id: 'i_bad_day', caseId: 'c_a', owner: a.id, name: '期限非法的充电线', status: 'awaiting_refund', refundableCents: 600, deadline: '2027-02-30', lineNo: 3,
  });

  // 甲：不符合退货待到账口径的条目（寄回、换货、资产、保修、已结清、已退完、一笔退超了）
  addAfterSalesItem(db, {
    id: 'i_shipped', caseId: 'c_a', owner: a.id, name: '只寄回未退款的耳机', status: 'return_shipped', refundableCents: 3000, deadline: '2027-01-05', lineNo: 4,
  });
  addAfterSalesItem(db, {
    id: 'i_exchange', caseId: 'c_a', owner: a.id, name: '换货条目', resolution: 'exchange', status: 'awaiting_refund', refundableCents: 3000, deadline: '2027-01-05', lineNo: 5,
  });
  addAfterSalesItem(db, {
    id: 'i_asset', caseId: 'c_a', owner: a.id, name: '转资产条目', resolution: 'asset', status: 'awaiting_refund', refundableCents: 3000, deadline: '2027-01-05', lineNo: 6,
  });
  addAfterSalesItem(db, {
    id: 'i_warranty', caseId: 'c_a', owner: a.id, name: '保修条目', resolution: 'warranty', status: 'warranty_active', refundableCents: 3000, deadline: '2027-01-05', lineNo: 7,
  });
  addAfterSalesItem(db, {
    id: 'i_warranty2', caseId: 'c_a', owner: a.id, name: '保修中伪造待到账', resolution: 'warranty', status: 'awaiting_refund', refundableCents: 3000, deadline: '2027-01-05', lineNo: 8,
  });
  addAfterSalesItem(db, {
    id: 'i_settled', caseId: 'c_a', owner: a.id, name: '已结清条目', status: 'settled', refundableCents: 3000, deadline: '2027-01-05', lineNo: 9,
  });
  addAfterSalesItem(db, {
    id: 'i_full', caseId: 'c_a', owner: a.id, name: '已退完的条目', status: 'partially_refunded', refundableCents: 1000, deadline: '2027-01-05', lineNo: 10,
  });
  addAfterSalesRefund(db, { id: 'rf_full_1', caseId: 'c_a', itemId: 'i_full', owner: a.id, amountCents: 1000 });
  addAfterSalesItem(db, {
    id: 'i_over', caseId: 'c_a', owner: a.id, name: '退款超可退额的条目', status: 'partially_refunded', refundableCents: 1000, deadline: '2027-01-05', lineNo: 11,
  });
  addAfterSalesRefund(db, { id: 'rf_over_1', caseId: 'c_a', itemId: 'i_over', owner: a.id, amountCents: 1500 });

  // 归属不一致的脏数据：条目写甲但挂在乙的售后单下，不能算甲也不能算乙。
  addAfterSalesItem(db, {
    id: 'i_cross', caseId: 'c_b', owner: a.id, name: '跨归属脏条目', status: 'awaiting_refund', refundableCents: 700, deadline: '2027-01-06',
  });
  // 乙自己的退货条目（只在乙个人队列出现）。
  addAfterSalesItem(db, {
    id: 'i_b', caseId: 'c_b', owner: b.id, name: '乙的退货', status: 'awaiting_refund', refundableCents: 800, deadline: '2027-01-07',
  });

  const q = await getQueue(ctx, a, 'personal');
  assert.equal(q.counts.visible, 3, '只有甲本人三名退货条目符合口径');
  assert.equal(q.counts.shown, 3);
  assert.deepEqual(q.counts.by_kind, { handoff: 0, todo: 0, renewal: 0, refund: 3 });
  assert.deepEqual(q.items.map((i: any) => i.source_type), ['after_sales_item', 'after_sales_item', 'after_sales_item']);
  // 排序：有期限的 i_await 在前；期限未知的按 id 稳定排序。
  const awaitItem = q.items[0];
  const badDayItem = q.items[1];
  const partItem = q.items[2];
  assert.deepEqual([awaitItem.source_id, badDayItem.source_id, partItem.source_id], ['c_a:i_await', 'c_a:i_bad_day', 'c_a:i_part']);

  assert.equal(awaitItem.kind, 'refund');
  assert.equal(awaitItem.id, 'personal:after_sales_item:c_a:i_await');
  assert.equal(awaitItem.summary, '售后退货待到账：降噪耳机');
  assert.equal(awaitItem.due, '2027-01-05');
  assert.equal(awaitItem.when, '2027-01-05');
  assert.equal(awaitItem.route, '/after-sales/c_a/i_await');
  assert.equal(awaitItem.route_hint, '/after-sales/c_a/i_await');
  assert.equal(awaitItem.api_path, '/api/after-sales/c_a');
  assert.equal(awaitItem.actionable, true);
  assert.deepEqual(awaitItem.actions, ['done', 'snooze', 'ignore']);
  assert.equal(awaitItem.done_meaning, 'acknowledge');

  assert.equal(partItem.id, 'personal:after_sales_item:c_a:i_part');
  assert.equal(partItem.summary, '售后退货部分到账（剩余 18.00 元）：机械键盘');
  assert.equal(partItem.due, null, '期限未知必须留空，不能用今天兜底');
  assert.equal(partItem.when, null);
  assert.equal(partItem.route_hint, '/after-sales/c_a/i_part');
  assert.ok(partItem.summary.includes('18.00'), '部分到账显示剩余 3000-1200 分 = 18.00 元');

  assert.equal(badDayItem.id, 'personal:after_sales_item:c_a:i_bad_day');
  assert.equal(badDayItem.summary, '售后退货待到账：期限非法的充电线');
  assert.equal(badDayItem.due, null, '非法期限按未知留空');

  const qJson = JSON.stringify(q);
  for (const excluded of [
    'i_shipped', 'i_exchange', 'i_asset', 'i_warranty', 'i_warranty2', 'i_settled', 'i_full', 'i_over', 'i_cross', 'c_b:i_b',
    '只寄回未退款的耳机', '换货条目', '转资产条目', '保修条目', '保修中伪造待到账', '已结清条目', '已退完的条目', '跨归属脏条目', '乙的退货',
    '售后备注-私有', '售后条目备注-私有', '售后退款备注-私有',
  ]) {
    assert.ok(!qJson.includes(excluded), `不符合口径/不属本人/私有内容不应出现: ${excluded}`);
  }
  // 不能把售后条目叫成“报销”或沿用“退款待到账”旧文案。
  assert.ok(!qJson.includes('报销'));
  assert.ok(!qJson.includes('退款待到账'));

  // 乙只看到自己的退货条目，看不到甲的单据/条目；也不把脏数据 i_cross 算给乙。
  const bq = await getQueue(ctx, b, 'personal');
  assert.deepEqual(bq.items.map((i: any) => i.source_type), ['after_sales_item']);
  assert.equal(bq.items[0].id, 'personal:after_sales_item:c_b:i_b');
  assert.equal(bq.items[0].summary, '售后退货待到账：乙的退货');
  const bJson = JSON.stringify(bq);
  for (const secret of ['c_a', 'i_await', 'i_part', 'i_cross', '降噪耳机', '机械键盘', '跨归属脏条目']) {
    assert.ok(!bJson.includes(secret), `乙的个人队列不得出现甲的售后内容: ${secret}`);
  }

  // 私人售后绝不进入家庭队列/周报。
  const fam = await getQueue(ctx, a, 'family');
  assert.deepEqual(fam.items, []);
  assert.equal(fam.counts.by_kind.refund, 0);
  const famJson = JSON.stringify(fam);
  for (const secret of ['c_a', 'c_b', 'i_await', 'i_part', 'i_bad_day', '降噪耳机', '机械键盘', '售后退货待到账', '售后单']) {
    assert.ok(!famJson.includes(secret), `家庭队列不得出现私人售后: ${secret}`);
  }

  // 售后表缺失时静默跳过（不硬依赖模块表），不影响其它来源。
  db.exec('DROP TABLE after_sales_refunds; DROP TABLE after_sales_items;');
  const afterDrop = await getQueue(ctx, a, 'personal');
  assert.deepEqual(afterDrop.items, []);
  assert.equal(afterDrop.counts.visible, 0);
  assert.equal(afterDrop.should_notify, false);
});

test('售后条目：每队列最多 3 项；知道了只写周决策状态不改售后/退款记录，延后/忽略独立；退完即消失', async () => {
  const ctx = await setup();
  const { db, a } = ctx;
  addAfterSalesCase(db, { id: 'c1', owner: a.id, title: '甲的一单多件退货' });
  addAfterSalesItem(db, { id: 'as_1', caseId: 'c1', owner: a.id, name: '退货一', status: 'awaiting_refund', refundableCents: 1000, deadline: '2027-01-02', lineNo: 1 });
  addAfterSalesItem(db, { id: 'as_2', caseId: 'c1', owner: a.id, name: '退货二', status: 'awaiting_refund', refundableCents: 2000, deadline: '2027-01-03', lineNo: 2 });
  addAfterSalesItem(db, { id: 'as_3', caseId: 'c1', owner: a.id, name: '退货三', status: 'partially_refunded', refundableCents: 3000, deadline: '2027-01-04', lineNo: 3 });
  addAfterSalesRefund(db, { id: 'r3_1', caseId: 'c1', itemId: 'as_3', owner: a.id, amountCents: 1200 });
  addAfterSalesItem(db, { id: 'as_4', caseId: 'c1', owner: a.id, name: '退货四', status: 'awaiting_refund', refundableCents: 4000, deadline: '2027-01-05', lineNo: 4 });

  const q = await getQueue(ctx, a, 'personal');
  assert.equal(q.counts.visible, 4);
  assert.equal(q.counts.shown, 3, '每个队列最多返回 3 项');
  assert.equal(q.items.length, 3);
  assert.deepEqual(q.items.map((i: any) => i.id), [
    'personal:after_sales_item:c1:as_1',
    'personal:after_sales_item:c1:as_2',
    'personal:after_sales_item:c1:as_3',
  ]);
  assert.equal(q.items[2].summary, '售后退货部分到账（剩余 18.00 元）：退货三');
  assert.ok(!JSON.stringify(q).includes('as_4'), '第 4 项不返回');

  const snapshot = () => db.prepare('SELECT id, status, settled_at, version FROM after_sales_items WHERE case_id = ? ORDER BY id').all('c1');
  const before = snapshot();
  const beforeRefunds = db.prepare('SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?').get('c1') as any;
  const beforeCase = db.prepare('SELECT status, version FROM after_sales_cases WHERE id = ?').get('c1') as any;

  // 知道了（as_3）：只写周决策状态，不改售后条目状态版本、不写退款流水。
  const done = await act(ctx, a, 'personal:after_sales_item:c1:as_3', { action: 'done', at: AT_MON });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  assert.equal(done.body.source_mutated, false);
  assert.equal(done.body.done_meaning, 'acknowledge');
  assert.equal(done.body.kind, 'refund');
  assert.equal(done.body.source_type, 'after_sales_item');
  assert.equal(done.body.source_id, 'c1:as_3');
  assert.deepEqual(snapshot(), before, '知道了不得改写售后条目');
  assert.deepEqual(db.prepare('SELECT status, version FROM after_sales_cases WHERE id = ?').get('c1'), beforeCase, '知道了不得改写售后单');
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM after_sales_refunds WHERE case_id = ?').get('c1') as any).n, beforeRefunds.n);

  // 延后 as_2、忽略 as_1：三个动作各管各的状态。
  const until = '2026-12-30T02:00:00.000Z';
  const snoozed = await act(ctx, a, 'personal:after_sales_item:c1:as_2', { action: 'snooze', until, at: AT_MON });
  assert.equal(snoozed.status, 200, JSON.stringify(snoozed.body));
  assert.equal(snoozed.body.source_mutated, false);
  const ignored = await act(ctx, a, 'personal:after_sales_item:c1:as_1', { action: 'ignore', at: AT_MON });
  assert.equal(ignored.status, 200, JSON.stringify(ignored.body));
  assert.equal(ignored.body.source_mutated, false);
  assert.deepEqual(snapshot(), before, '延后/忽略不得改写售后条目');

  const afterActions = await getQueue(ctx, a, 'personal');
  assert.deepEqual(afterActions.items.map((i: any) => i.id), ['personal:after_sales_item:c1:as_4']);
  assert.equal(afterActions.counts.visible, 1);
  assert.equal(afterActions.counts.hidden_done, 1);
  assert.equal(afterActions.counts.hidden_snoozed, 1);
  assert.equal(afterActions.counts.hidden_ignored, 1);

  // 延后到点只重现 as_2；知道了/忽略的仍隐藏（done 是永久记录，不代表结款）。
  const dueAgain = await getQueue(ctx, a, 'personal', until);
  assert.deepEqual(dueAgain.items.map((i: any) => i.id), [
    'personal:after_sales_item:c1:as_2',
    'personal:after_sales_item:c1:as_4',
  ]);
  assert.equal(dueAgain.counts.hidden_done, 1);
  assert.equal(dueAgain.counts.hidden_ignored, 1);

  // 实际到账：只把退款登记为已发生，剩余的 as_4 退完后自动从队列消失。
  addAfterSalesRefund(db, { id: 'r4_1', caseId: 'c1', itemId: 'as_4', owner: a.id, amountCents: 4000 });
  const afterRefund = await getQueue(ctx, a, 'personal', until);
  assert.ok(!afterRefund.items.some((i: any) => i.source_id === 'c1:as_4'), '剩余为 0 的售后条目不再提醒');
  assert.equal(afterRefund.counts.visible, 1, '只剩延后的 as_2');
  // 退款只来自售后登记；未登记的 as_2 仍然待到账，没有被“当作已退”。
  assert.equal(afterRefund.items[0].source_id, 'c1:as_2');

  // 结清 as_2 后（登记全额），延后中点也不再出现。
  addAfterSalesRefund(db, { id: 'r2_1', caseId: 'c1', itemId: 'as_2', owner: a.id, amountCents: 2000 });
  const allDone = await getQueue(ctx, a, 'personal', until);
  assert.deepEqual(allDone.items, []);
  assert.equal(allDone.should_notify, false);
  // 知道了的 as_3 仍然只隐藏，期间没有自动结款：真实到了 1200 分，剩余 1800 分仍待收。
  const as3Row = db.prepare('SELECT status, refundable_cents FROM after_sales_items WHERE id = ?').get('as_3') as any;
  assert.equal(as3Row.status, 'partially_refunded');
  assert.equal(as3Row.refundable_cents, 3000);
  const refunded3 = db.prepare('SELECT COALESCE(SUM(amount_cents), 0) AS n FROM after_sales_refunds WHERE item_id = ?').get('as_3') as any;
  assert.equal(refunded3.n, 1200, '知道了/延后/忽略都没有新增退款到账');
});
