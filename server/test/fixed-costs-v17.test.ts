/**
 * LifeOS v1.7 P1.3 · 固定开销预测与「本次扣款调整」集成测试
 * 运行：cd server && npx tsx --test test/fixed-costs-v17.test.ts
 *
 * 覆盖：
 *  - GET /api/fixed-costs/upcoming 基线（三态汇总、向后兼容新增字段、重复扣款提示）
 *  - POST /api/fixed-costs/adjustments：skip（只影响本期、下期照常、家庭共享可见）、set_amount（仅本期、规则默认金额不变）、
 *    restore（回到默认、version 不归零）、越权 403、不存在/非扣款日 404、参数错误 400、版本冲突 409、
 *    idempotency_key 重放与冲突、并发同 key 只写一次、不产生真实交易、charged 匹配
 * 原则：mkdtempSync 新建独立临时目录 + 空 SQLite 文件，绝不触碰真实 data/lifeos.db；所有环境变量在动态 import 之前写入。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const TEST_ROOT = mkdtempSync(join(tmpdir(), 'lifeos-fixed-costs-v17-'));
const ADMIN_KEY = 'lof_fc17_admin_key_0123456789abcdef';
process.env.DB_PATH = join(TEST_ROOT, 'fixed-costs.db');
process.env.BACKUP_DIR = join(TEST_ROOT, 'backups');
process.env.LOG_LEVEL = 'error';
process.env.LIFEOS_ADMIN_KEY = ADMIN_KEY;
process.env.LIFEOS_ADMIN_NAME = '测试管理员';
process.env.RATE_LIMIT_PER_MIN = '1000000';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) delete process.env[k];

const { buildApp } = await import('../src/app.js');
const { getDb, closeDb } = await import('../src/db/index.js');
const { bootstrapAdmin, findMemberByKey } = await import('../src/auth/index.js');

type Member = { id: string; name: string; role: string; key: string };
type Res = { status: number; body: any };
type Json = any; // eslint-disable-line @typescript-eslint/no-explicit-any

const TODAY = '2026-12-20'; // 固定「今天」，使窗口与边界断言确定可复现
const todayQuery = `?days=30&today=${TODAY}`;

let app: Json;
let db: Json;
let admin: Member;
let b: Member;
let c: Member;

async function call(method: 'GET' | 'POST', url: string, who: Member | null, payload?: unknown): Promise<Res> {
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
const upcoming = (who: Member, qs = todayQuery): Promise<Res> => call('GET', `/api/fixed-costs/upcoming${qs}`, who);
const adjust = (who: Member | null, payload: Record<string, unknown>): Promise<Res> => call('POST', '/api/fixed-costs/adjustments', who, payload);

const count = (table: string): number => (db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get() as { n: number }).n;
function byKey(body: Json): Map<string, Json> {
  return new Map((body.items as Json[]).map((i) => [String(i.key), i]));
}

/** 基线（管理员，days=30，today=2026-12-20）：17 项 = 8 项订阅 + 9 项自己的周期规则 */
const BASELINE: Record<string, { status: string; amount: number }> = {
  'recurring:rule-g:2026-11-30': { status: 'overdue', amount: 80 },
  'recurring:rule-b:2026-11-25': { status: 'overdue', amount: 199 },
  'recurring:rule-a:2026-12-10': { status: 'overdue', amount: 3000 },
  'recurring:rule-d:2026-12-20': { status: 'expected', amount: 50 },
  'recurring:rule-f:2026-12-20': { status: 'expected', amount: 51 },
  'recurring:rule-e:2026-12-20': { status: 'expected', amount: 50 },
  'subscription:s-week:2026-12-21': { status: 'expected', amount: 9 },
  'subscription:s-month:2026-12-22': { status: 'expected', amount: 30 },
  'subscription:s-video:2026-12-25': { status: 'expected', amount: 25 },
  'recurring:rule-b:2026-12-25': { status: 'expected', amount: 199 },
  'subscription:s-week:2026-12-28': { status: 'expected', amount: 9 },
  'recurring:rule-g:2026-12-31': { status: 'expected', amount: 80 },
  'subscription:s-cloud:2027-01-01': { status: 'expected', amount: 68 },
  'subscription:s-week:2027-01-04': { status: 'expected', amount: 9 },
  'recurring:rule-a:2027-01-10': { status: 'expected', amount: 3000 },
  'subscription:s-week:2027-01-11': { status: 'expected', amount: 9 },
  'subscription:s-week:2027-01-18': { status: 'expected', amount: 9 },
};
const BASE_SUMMARY = {
  expected_total: 3598,
  charged_total: 0,
  overdue_total: 3279,
  overdue_count: 3,
  expected_count: 14,
  skipped_total: 0,
  skipped_count: 0,
};

function seed(): void {
  const now = new Date().toISOString();
  const insSub = db.prepare(
    `INSERT INTO subscriptions (id, name, amount, billing_cycle, next_billing_date, remind_days_before, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, 3, ?, ?, ?, ?)`,
  );
  insSub.run('s-video', '视频会员', 25, 'monthly', '2026-12-25', 1, now, now, null);
  insSub.run('s-cloud', '云盘年费', 68, 'yearly', '2027-01-01', 1, now, now, null);
  insSub.run('s-week', '周报会员', 9, 'weekly', '2026-12-21', 1, now, now, null);
  insSub.run('s-month', '月度会员', 30, 'monthly', '2026-12-22', 1, now, now, null);
  insSub.run('s-off', '已停用订阅', 10, 'monthly', '2026-12-22', 0, now, now, null);
  insSub.run('s-deleted', '已删订阅', 5, 'monthly', '2026-12-23', 1, now, now, now);

  const insRule = db.prepare(
    `INSERT INTO recurring_rules (id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, 'expense', '固定', NULL, ?, ?, NULL, ?, ?, ?, ?)`,
  );
  insRule.run('rule-a', admin.id, '房租', 3000, 10, '2026-01-01', 1, now, now, null);
  insRule.run('rule-b', admin.id, '健身课', 199, 25, '2026-01-01', 1, now, now, null);
  insRule.run('rule-c', b.id, 'B的私教', 300, 26, '2026-12-01', 1, now, now, null);
  // 同一天（12-20）到期：d 与 e 金额相同（50）、d 与 f 标题相近（“水电费” ⊂ “水电费自动扣款”）、e 与 f 既不同额也不相近
  insRule.run('rule-d', admin.id, '水电费', 50, 20, '2026-12-01', 1, now, now, null);
  insRule.run('rule-e', admin.id, '物业费', 50, 20, '2026-12-01', 1, now, now, null);
  insRule.run('rule-f', admin.id, '水电费自动扣款', 51, 20, '2026-12-01', 1, now, now, null);
  insRule.run('rule-g', admin.id, '月末房租', 80, 31, '2026-01-01', 1, now, now, null);
  insRule.run('rule-off', admin.id, '停用规则', 500, 21, '2026-12-01', 0, now, now, null);
  insRule.run('rule-deleted', admin.id, '已删规则', 70, 21, '2026-12-01', 1, now, now, now);
  // 与订阅 s-video 同名同额、但规则属于其他成员（到期日不同，不构成 B 自己的重复提示）：不能进入管理员的预测或重复提示。
  insRule.run('rule-b-dup', b.id, '视频会员', 25, 27, '2026-12-01', 1, now, now, null);
}

test.before(async () => {
  mkdirSync(join(TEST_ROOT, 'backups'), { recursive: true });
  bootstrapAdmin();
  app = await buildApp();
  db = getDb();
  const adminRow = findMemberByKey(ADMIN_KEY);
  assert.ok(adminRow, 'bootstrapAdmin 应创建 admin');
  admin = { id: adminRow!.id, name: adminRow!.name, role: adminRow!.role, key: ADMIN_KEY };

  const mk = async (name: string): Promise<Member> => {
    const r = await call('POST', '/api/members', admin, { name });
    assert.equal(r.status, 201, `创建成员 ${name} 失败: ${JSON.stringify(r.body)}`);
    assert.equal(typeof r.body.api_key, 'string');
    return { id: r.body.id, name: r.body.name, role: r.body.role, key: r.body.api_key };
  };
  b = await mk('小美');
  c = await mk('小刚');
  seed();
});

test.after(async () => {
  try {
    await app?.close();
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

// =====================================================================================
// 1) 基线：GET upcoming（结构与旧字段向后兼容）
// =====================================================================================
test('基线：GET upcoming 结构向后兼容，17 项三态与汇总精确匹配', async () => {
  const r = await upcoming(admin);
  assert.equal(r.status, 200);
  const body = r.body;
  assert.equal(body.from, TODAY);
  assert.equal(body.to, '2027-01-18');
  assert.equal(body.days, 30);
  assert.equal(body.items.length, Object.keys(BASELINE).length, `items=${body.items.map((i: Json) => i.key).join(',')}`);

  for (const item of body.items as Json[]) {
    // 旧字段
    for (const f of ['key', 'kind', 'source_id', 'title', 'amount', 'due_date', 'status']) {
      assert.ok(item[f] !== undefined, `缺旧字段 ${f}: ${JSON.stringify(item)}`);
    }
    // 仅新增字段
    assert.equal(typeof item.base_amount, 'number');
    assert.equal(typeof item.skipped, 'boolean');
    assert.equal(typeof item.adjustment_version, 'number');
    assert.equal(typeof item.possible_duplicate, 'boolean');
    assert.ok(Array.isArray(item.possible_duplicates));
    assert.equal(item.amount, item.base_amount, '未调整时 amount === base_amount');
    assert.equal(item.skipped, false);
    assert.equal(item.adjustment_version, 0);
    const exp = BASELINE[item.key];
    assert.ok(exp, `出现非预期 occurrence: ${item.key}`);
    assert.equal(item.status, exp.status, `${item.key} 状态`);
    assert.equal(item.amount, exp.amount, `${item.key} 金额`);
  }
  // 旧 summary 5 字段语义不变；新增 skipped_*
  assert.deepEqual(body.summary, BASE_SUMMARY);
  // 已停用/已删除来源、非支出、他人规则、他人规则撞名都不出现
  for (const bad of ['s-off', 's-deleted', 'rule-off', 'rule-deleted', 'rule-c', 'rule-b-dup']) {
    assert.ok(!(body.items as Json[]).some((i) => i.source_id === bad), `不应出现来源 ${bad}`);
  }
  assert.ok(Array.isArray(body.duplicate_groups));
  // 排序：due_date 升序
  const dues = (body.items as Json[]).map((i) => i.due_date as string);
  assert.deepEqual(dues, [...dues].sort());
});

test('基线：重复扣款提示（同日到期 + 同额 或 相近标题），只提示不合并', async () => {
  const r = await upcoming(admin);
  const body = r.body;
  const map = byKey(body);
  const D = 'recurring:rule-d:2026-12-20';
  const E = 'recurring:rule-e:2026-12-20';
  const F = 'recurring:rule-f:2026-12-20';

  assert.equal(body.duplicate_groups.length, 2, JSON.stringify(body.duplicate_groups));
  const gDF = (body.duplicate_groups as Json[]).find((g) => g.keys.includes(D) && g.keys.includes(F));
  const gDE = (body.duplicate_groups as Json[]).find((g) => g.keys.includes(D) && g.keys.includes(E));
  assert.ok(gDF, 'd 与 f 应给出提示');
  assert.ok(gDE, 'd 与 e 应给出提示');
  assert.equal(gDF.reason, 'similar_title');
  assert.equal(gDE.reason, 'same_amount');
  assert.equal(gDF.due_date, '2026-12-20');
  assert.equal(gDF.keys.length, 2);
  assert.ok(typeof gDF.message === 'string' && gDF.message.length > 0);
  assert.ok(!(body.duplicate_groups as Json[]).some((g) => g.keys.includes(E) && g.keys.includes(F)), 'e 与 f 既不同额也不相近，不应提示');

  assert.equal(map.get(D).possible_duplicate, true);
  assert.deepEqual([...map.get(D).possible_duplicates].sort(), [E, F].sort());
  assert.equal(map.get(E).possible_duplicate, true);
  assert.deepEqual(map.get(E).possible_duplicates, [D]);
  assert.equal(map.get(F).possible_duplicate, true);
  assert.deepEqual(map.get(F).possible_duplicates, [D]);
  for (const [key, item] of map) {
    if ([D, E, F].includes(key)) continue;
    assert.equal(item.possible_duplicate, false, `${key} 不应有重复提示`);
    assert.deepEqual(item.possible_duplicates, []);
  }
  // 只提示不合并：三项都保留并正常计入合计（50 + 50 + 51 = 151 已包含在 expected_total 中）
  assert.ok(map.has(D) && map.has(E) && map.has(F));
  assert.equal(body.summary.expected_total, 3598);
  // 其他成员的规则（rule-b-dup“视频会员”25，与订阅 s-video 同日同额）不会出现在管理员的提示里
  assert.ok(!(body.items as Json[]).some((i) => i.source_id === 'rule-b-dup'));
});

test('基线：成员 B 只看共享订阅 + 自己的规则（10 项，无重复提示）', async () => {
  const r = await upcoming(b);
  assert.equal(r.status, 200);
  const body = r.body;
  const map = byKey(body);
  assert.equal(body.items.length, 10, `keys=${(body.items as Json[]).map((i: Json) => i.key).join(',')}`);
  assert.equal(map.get('recurring:rule-c:2026-12-26')?.status, 'expected');
  assert.equal(map.get('recurring:rule-c:2026-12-26')?.amount, 300);
  assert.equal(map.get('recurring:rule-b-dup:2026-12-27')?.status, 'expected');
  assert.equal(map.get('recurring:rule-b-dup:2026-12-27')?.amount, 25);
  assert.equal(map.get('subscription:s-video:2026-12-25')?.amount, 25);
  for (const hidden of ['rule-a', 'rule-b', 'rule-d', 'rule-e', 'rule-f', 'rule-g']) {
    assert.ok(!(body.items as Json[]).some((i) => i.source_id === hidden), `B 不应看到 ${hidden}`);
  }
  assert.deepEqual(body.summary, {
    expected_total: 493,
    charged_total: 0,
    overdue_total: 0,
    overdue_count: 0,
    expected_count: 10,
    skipped_total: 0,
    skipped_count: 0,
  });
  assert.deepEqual(body.duplicate_groups, []);
});

// =====================================================================================
// 2) 跳过一次：只影响本期，下期照常；家庭共享可见；撤销后恢复
// =====================================================================================
test('跳过一次：本期标注 skipped 且不计入合计，下一周期照常；乐观锁与撤销', async () => {
  const KEY = 'subscription:s-month:2026-12-22';
  const tx0 = count('transactions');

  const r = await adjust(admin, { key: KEY, action: 'skip', expected_version: 0 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.replayed, false);
  assert.deepEqual(
    { ...r.body.adjustment, updated_at: typeof r.body.adjustment.updated_at },
    {
      key: KEY,
      kind: 'subscription',
      source_id: 's-month',
      due_date: '2026-12-22',
      skipped: true,
      override_amount: null,
      default_amount: 30,
      effective_amount: 30,
      version: 1,
      updated_at: 'string',
    },
  );

  // 本期：仍在清单中但标注 skipped，不计入 expected
  const after = await upcoming(admin);
  const map = byKey(after.body);
  const item = map.get(KEY);
  assert.equal(item.status, 'skipped');
  assert.equal(item.skipped, true);
  assert.equal(item.adjustment_version, 1);
  assert.equal(item.amount, 30);
  assert.equal(item.base_amount, 30);
  assert.deepEqual(after.body.summary, {
    ...BASE_SUMMARY,
    expected_total: BASE_SUMMARY.expected_total - 30,
    expected_count: BASE_SUMMARY.expected_count - 1,
    skipped_total: 30,
    skipped_count: 1,
  });
  // 其他项不受影响
  assert.equal(map.get('subscription:s-video:2026-12-25')?.status, 'expected');

  // 下一周期照常：days=60（to=2027-02-17）时 2027-01-22 仍为 expected、未调整
  const wider = await upcoming(admin, `?days=60&today=${TODAY}`);
  assert.equal(wider.body.to, '2027-02-17');
  const wmap = byKey(wider.body);
  const next = wmap.get('subscription:s-month:2027-01-22');
  assert.ok(next, '下期 2027-01-22 应仍在清单');
  assert.equal(next.status, 'expected');
  assert.equal(next.skipped, false);
  assert.equal(next.adjustment_version, 0);
  assert.equal(next.amount, 30);

  // 订阅是家庭共享：成员 B 也看到该次被跳过（同一 occurrence 键的调整全家庭生效）
  const bView = await upcoming(b);
  assert.equal(byKey(bView.body).get(KEY)?.status, 'skipped');
  assert.equal(byKey(bView.body).get(KEY)?.skipped, true);

  // 过期版本（不带 idempotency_key）→ 409 version_conflict，携带当前 version 与 current，不产生写入
  const stale = await adjust(b, { key: KEY, action: 'skip', expected_version: 0 });
  assert.equal(stale.status, 409, JSON.stringify(stale.body));
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.version, 1);
  assert.equal(stale.body.current?.version, 1);
  assert.equal(stale.body.current?.skipped, true);
  assert.equal((db.prepare('SELECT version FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?').get('subscription', 's-month', '2026-12-22') as { version: number }).version, 1);

  // 撤销（由另一名家庭成员操作）：恢复默认，version 继续 +1
  const undo = await adjust(b, { key: KEY, action: 'restore', expected_version: 1 });
  assert.equal(undo.status, 200, JSON.stringify(undo.body));
  assert.equal(undo.body.adjustment.skipped, false);
  assert.equal(undo.body.adjustment.override_amount, null);
  assert.equal(undo.body.adjustment.effective_amount, 30);
  assert.equal(undo.body.adjustment.version, 2);

  const restored = await upcoming(admin);
  const ritem = byKey(restored.body).get(KEY);
  assert.equal(ritem.status, 'expected');
  assert.equal(ritem.skipped, false);
  assert.equal(ritem.amount, 30);
  assert.equal(ritem.adjustment_version, 2, '撤销后版本不归零，仍带在 item 上');
  assert.deepEqual(restored.body.summary, { ...BASE_SUMMARY });
  assert.equal(count('transactions'), tx0, '调整不得产生真实交易');
});

// =====================================================================================
// 3) 改当次金额：仅覆盖本期，规则/订阅默认金额不变；撤销回到默认；参数与存在性校验
// =====================================================================================
test('改当次金额：仅本期生效（默认金额不变），与跳过叠加、撤销回到默认', async () => {
  const KEY = 'subscription:s-week:2026-12-21';
  const before = await upcoming(admin);
  const bm = byKey(before.body);
  assert.equal(bm.get(KEY)?.amount, 9);
  const tx0 = count('transactions');

  // 改当次金额 9 → 12.5（元）
  const r = await adjust(admin, { key: KEY, action: 'set_amount', amount: 12.5, expected_version: 0 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.adjustment.skipped, false);
  assert.equal(r.body.adjustment.override_amount, 12.5);
  assert.equal(r.body.adjustment.default_amount, 9);
  assert.equal(r.body.adjustment.effective_amount, 12.5);
  assert.equal(r.body.adjustment.version, 1);

  const after = await upcoming(admin);
  const map = byKey(after.body);
  const item = map.get(KEY);
  assert.equal(item.amount, 12.5, '本期生效金额 = 覆盖金额');
  assert.equal(item.base_amount, 9);
  assert.equal(item.status, 'expected');
  assert.equal(item.skipped, false);
  assert.equal(item.adjustment_version, 1);
  // 同一订阅后续各期仍按默认金额 9、未调整
  for (const k of ['subscription:s-week:2026-12-28', 'subscription:s-week:2027-01-04', 'subscription:s-week:2027-01-11', 'subscription:s-week:2027-01-18']) {
    const other = map.get(k);
    assert.equal(other.amount, 9, `${k} 应仍为默认金额`);
    assert.equal(other.base_amount, 9);
    assert.equal(other.adjustment_version, 0);
    assert.equal(other.skipped, false);
  }
  // 合计：仅本期 +3.5
  assert.deepEqual(after.body.summary, {
    ...BASE_SUMMARY,
    expected_total: BASE_SUMMARY.expected_total + 3.5,
  });
  // 订阅表默认金额不变
  assert.equal((db.prepare('SELECT amount FROM subscriptions WHERE id = ?').get('s-week') as { amount: number }).amount, 9);
  // 家庭共享：B 看到的该订阅本期也是覆盖后的金额
  const bItem = byKey((await upcoming(b)).body).get(KEY);
  assert.equal(bItem.amount, 12.5);
  assert.equal(bItem.adjustment_version, 1);
  assert.equal(bItem.base_amount, 9);

  // 在已改价的期上再「跳过本次」：跳过优先，仍保留覆盖金额；skipped 计入 skipped_total 而非 expected
  const skip = await adjust(admin, { key: KEY, action: 'skip', expected_version: 1 });
  assert.equal(skip.status, 200, JSON.stringify(skip.body));
  assert.equal(skip.body.adjustment.skipped, true);
  assert.equal(skip.body.adjustment.override_amount, 12.5);
  assert.equal(skip.body.adjustment.version, 2);
  const skipped = await upcoming(admin);
  const sm = byKey(skipped.body).get(KEY);
  assert.equal(sm.status, 'skipped');
  assert.equal(sm.amount, 12.5);
  assert.equal(sm.skipped, true);
  assert.deepEqual(skipped.body.summary, {
    ...BASE_SUMMARY,
    expected_total: BASE_SUMMARY.expected_total + 3.5 - 12.5,
    expected_count: BASE_SUMMARY.expected_count - 1,
    skipped_total: 12.5,
    skipped_count: 1,
  });

  // 撤销：跳过与当次金额覆盖一并清除，回到规则默认 9；version → 3
  const undo = await adjust(admin, { key: KEY, action: 'restore', expected_version: 2 });
  assert.equal(undo.status, 200, JSON.stringify(undo.body));
  assert.equal(undo.body.adjustment.skipped, false);
  assert.equal(undo.body.adjustment.override_amount, null);
  assert.equal(undo.body.adjustment.effective_amount, 9);
  assert.equal(undo.body.adjustment.version, 3);
  const done = await upcoming(admin);
  const dm = byKey(done.body).get(KEY);
  assert.equal(dm.amount, 9);
  assert.equal(dm.base_amount, 9);
  assert.equal(dm.status, 'expected');
  assert.equal(dm.skipped, false);
  assert.equal(dm.adjustment_version, 3);
  assert.deepEqual(done.body.summary, { ...BASE_SUMMARY });
  assert.equal(count('transactions'), tx0, '改当次金额不得产生真实交易');
});

test('写接口参数校验：invalid_body / invalid_amount / invalid_key', async () => {
  const RULE_KEY = 'recurring:rule-a:2027-01-10';
  const cases: Array<{ name: string; payload: Record<string, unknown>; status: number; error: string }> = [
    { name: '未知 action', payload: { key: RULE_KEY, action: 'delete', expected_version: 0 }, status: 400, error: 'invalid_body' },
    { name: '缺 expected_version', payload: { key: RULE_KEY, action: 'skip' }, status: 400, error: 'invalid_body' },
    { name: 'expected_version 为负', payload: { key: RULE_KEY, action: 'skip', expected_version: -1 }, status: 400, error: 'invalid_body' },
    { name: 'expected_version 非整数', payload: { key: RULE_KEY, action: 'skip', expected_version: 0.5 }, status: 400, error: 'invalid_body' },
    { name: 'key 为空', payload: { key: '   ', action: 'skip', expected_version: 0 }, status: 400, error: 'invalid_body' },
    { name: 'skip 却带 amount', payload: { key: RULE_KEY, action: 'skip', amount: 10, expected_version: 0 }, status: 400, error: 'invalid_body' },
    { name: 'restore 却带 amount', payload: { key: RULE_KEY, action: 'restore', amount: 10, expected_version: 0 }, status: 400, error: 'invalid_body' },
    { name: 'set_amount 缺 amount', payload: { key: RULE_KEY, action: 'set_amount', expected_version: 0 }, status: 400, error: 'invalid_amount' },
    { name: 'amount=0', payload: { key: RULE_KEY, action: 'set_amount', amount: 0, expected_version: 0 }, status: 400, error: 'invalid_amount' },
    { name: 'amount 为负', payload: { key: RULE_KEY, action: 'set_amount', amount: -5, expected_version: 0 }, status: 400, error: 'invalid_amount' },
    { name: 'amount 超过两位小数', payload: { key: RULE_KEY, action: 'set_amount', amount: 1.234, expected_version: 0 }, status: 400, error: 'invalid_amount' },
    { name: 'amount 超上限', payload: { key: RULE_KEY, action: 'set_amount', amount: 10000000, expected_version: 0 }, status: 400, error: 'invalid_amount' },
    { name: 'amount 为字符串', payload: { key: RULE_KEY, action: 'set_amount', amount: '12.5', expected_version: 0 }, status: 400, error: 'invalid_body' },
    { name: 'key 前缀非法', payload: { key: 'unknown:x:2027-01-10', action: 'skip', expected_version: 0 }, status: 400, error: 'invalid_key' },
    { name: 'key 日期非法', payload: { key: 'recurring:rule-a:2027-02-30', action: 'skip', expected_version: 0 }, status: 400, error: 'invalid_key' },
    { name: 'key 缺段', payload: { key: 'recurring:rule-a', action: 'skip', expected_version: 0 }, status: 400, error: 'invalid_key' },
    { name: 'key 不是扣款日', payload: { key: 'recurring:rule-a:2027-01-11', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: '订阅不是扣款日', payload: { key: 'subscription:s-week:2026-12-22', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: '订阅不存在', payload: { key: 'subscription:no-such-sub:2026-12-22', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: '订阅已删除', payload: { key: 'subscription:s-deleted:2026-12-23', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: '规则不存在', payload: { key: 'recurring:no-such-rule:2026-12-10', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: '规则已删除', payload: { key: 'recurring:rule-deleted:2026-12-21', action: 'skip', expected_version: 0 }, status: 404, error: 'occurrence_not_found' },
    { name: 'idempotency_key 为空串', payload: { key: RULE_KEY, action: 'skip', expected_version: 0, idempotency_key: '   ' }, status: 400, error: 'invalid_body' },
  ];
  for (const tc of cases) {
    const r = await adjust(admin, tc.payload);
    assert.equal(r.status, tc.status, `${tc.name}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.error, tc.error, `${tc.name}: ${JSON.stringify(r.body)}`);
  }
  // 全部失败请求都不得落库
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM fixed_cost_adjustments WHERE source_id = ?').get('rule-a') as { n: number }).n, 0);
  assert.equal(count('fixed_cost_adjustment_requests'), 0);
});

// =====================================================================================
// 4) 周期规则：改当次金额只影响本期；越权 403；撤销
// =====================================================================================
test('周期规则改当次金额：仅本期覆盖、规则默认金额不变；他人不可调整', async () => {
  const KEY = 'recurring:rule-a:2027-01-10';
  const tx0 = count('transactions');

  // 他人（成员 B）不能调整管理员的周期规则：skip / set_amount / restore 一律 403
  for (const payload of [
    { key: KEY, action: 'skip', expected_version: 0 },
    { key: KEY, action: 'set_amount', amount: 1, expected_version: 0 },
    { key: KEY, action: 'restore', expected_version: 0 },
  ]) {
    const denied = await adjust(b, payload);
    assert.equal(denied.status, 403, JSON.stringify(denied.body));
    assert.equal(denied.body.error, 'forbidden');
  }
  const deniedC = await adjust(c, { key: KEY, action: 'skip', expected_version: 0 });
  assert.equal(deniedC.status, 403);
  // 管理员同样不能调整 B 的规则（admin 也无特权）
  const otherRule = await adjust(admin, { key: 'recurring:rule-c:2026-12-26', action: 'skip', expected_version: 0 });
  assert.equal(otherRule.status, 403, JSON.stringify(otherRule.body));
  assert.equal(otherRule.body.error, 'forbidden');
  // 越权失败不落库
  assert.equal((db.prepare('SELECT COUNT(*) AS n FROM fixed_cost_adjustments WHERE source_id IN (?, ?)').get('rule-a', 'rule-c') as { n: number }).n, 0);

  // 管理员改本期金额 3000 → 2800
  const r = await adjust(admin, { key: KEY, action: 'set_amount', amount: 2800, expected_version: 0 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.adjustment.kind, 'recurring');
  assert.equal(r.body.adjustment.default_amount, 3000);
  assert.equal(r.body.adjustment.override_amount, 2800);
  assert.equal(r.body.adjustment.effective_amount, 2800);
  assert.equal(r.body.adjustment.version, 1);

  const after = await upcoming(admin);
  const map = byKey(after.body);
  const item = map.get(KEY);
  assert.equal(item.amount, 2800);
  assert.equal(item.base_amount, 3000);
  assert.equal(item.status, 'expected');
  assert.equal(item.adjustment_version, 1);
  // 上月那期（overdue）仍为默认金额，不受影响
  const prev = map.get('recurring:rule-a:2026-12-10');
  assert.equal(prev.status, 'overdue');
  assert.equal(prev.amount, 3000);
  assert.equal(prev.adjustment_version, 0);
  // 合计：expected 减 200，overdue 不变
  assert.deepEqual(after.body.summary, {
    ...BASE_SUMMARY,
    expected_total: BASE_SUMMARY.expected_total - 200,
  });
  // recurring_rules 默认金额不变
  assert.equal((db.prepare('SELECT amount FROM recurring_rules WHERE id = ?').get('rule-a') as { amount: number }).amount, 3000);
  // B 既看不到该规则，也不会看到管理员的调整
  const bView = await upcoming(b);
  assert.ok(!(bView.body.items as Json[]).some((i) => i.key === KEY));
  assert.equal(bView.body.summary.expected_total, 493);

  // 撤销：回到默认 3000，version → 2
  const undo = await adjust(admin, { key: KEY, action: 'restore', expected_version: 1 });
  assert.equal(undo.status, 200, JSON.stringify(undo.body));
  assert.equal(undo.body.adjustment.override_amount, null);
  assert.equal(undo.body.adjustment.effective_amount, 3000);
  assert.equal(undo.body.adjustment.version, 2);
  const done = await upcoming(admin);
  const dm = byKey(done.body).get(KEY);
  assert.equal(dm.amount, 3000);
  assert.equal(dm.base_amount, 3000);
  assert.equal(dm.adjustment_version, 2);
  assert.deepEqual(done.body.summary, { ...BASE_SUMMARY });
  assert.equal(count('transactions'), tx0);
});

// =====================================================================================
// 5) 幂等键与并发
// =====================================================================================
test('幂等：同 idempotency_key 同请求重放返回首次结果、不重复写；不同请求 → 409 idempotency_conflict', async () => {
  const KEY = 'recurring:rule-b:2026-12-25';
  const idem = 'idem-rule-b-skip-1';
  const req = { key: KEY, action: 'skip', expected_version: 0, idempotency_key: idem };

  const first = await adjust(admin, req);
  assert.equal(first.status, 200, JSON.stringify(first.body));
  assert.equal(first.body.replayed, false);
  assert.equal(first.body.adjustment.skipped, true);
  assert.equal(first.body.adjustment.version, 1);
  const row1 = db.prepare('SELECT * FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?').get('recurring', 'rule-b', '2026-12-25') as Json;
  assert.equal(row1.version, 1);
  assert.equal(count('fixed_cost_adjustment_requests'), 1);

  // 重复提交（即便 now 已变）：返回首次结果，replayed=true，不再递增 version
  const second = await adjust(admin, req);
  assert.equal(second.status, 200, JSON.stringify(second.body));
  assert.equal(second.body.replayed, true);
  assert.deepEqual(second.body.adjustment, first.body.adjustment);
  const row2 = db.prepare('SELECT * FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?').get('recurring', 'rule-b', '2026-12-25') as Json;
  assert.equal(row2.version, 1);
  assert.equal(row2.updated_at, row1.updated_at);
  assert.equal(count('fixed_cost_adjustment_requests'), 1);

  // 同一 idempotency_key 用于不同请求（不同 action / 不同 amount）→ 409 idempotency_conflict，状态不变
  const conflictAction = await adjust(admin, { key: KEY, action: 'restore', expected_version: 1, idempotency_key: idem });
  assert.equal(conflictAction.status, 409, JSON.stringify(conflictAction.body));
  assert.equal(conflictAction.body.error, 'idempotency_conflict');
  const conflictAmount = await adjust(admin, { key: KEY, action: 'set_amount', amount: 100, expected_version: 1, idempotency_key: idem });
  assert.equal(conflictAmount.status, 409, JSON.stringify(conflictAmount.body));
  assert.equal(conflictAmount.body.error, 'idempotency_conflict');
  const row3 = db.prepare('SELECT * FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?').get('recurring', 'rule-b', '2026-12-25') as Json;
  assert.equal(row3.version, 1);
  assert.equal(row3.skipped, 1);
  assert.equal(row3.override_amount, null);

  // 不带 idempotency_key 重放旧 expected_version → 409 version_conflict
  const stale = await adjust(admin, { key: KEY, action: 'skip', expected_version: 0 });
  assert.equal(stale.status, 409);
  assert.equal(stale.body.error, 'version_conflict');
  assert.equal(stale.body.version, 1);

  // 跳过生效：被跳过项不计入 expected
  const view = await upcoming(admin);
  const item = byKey(view.body).get(KEY);
  assert.equal(item.status, 'skipped');
  assert.equal(item.skipped, true);
  assert.equal(item.adjustment_version, 1);
  assert.equal(view.body.summary.skipped_count, 1);
  assert.equal(view.body.summary.skipped_total, 199);
  assert.equal(view.body.summary.expected_total, BASE_SUMMARY.expected_total - 199);
  assert.equal(view.body.summary.expected_count, BASE_SUMMARY.expected_count - 1);

  // 恢复默认
  const undo = await adjust(admin, { key: KEY, action: 'restore', expected_version: 1 });
  assert.equal(undo.status, 200, JSON.stringify(undo.body));
  assert.equal(undo.body.adjustment.version, 2);
  assert.equal((await upcoming(admin)).body.summary.expected_total, BASE_SUMMARY.expected_total);
});

test('幂等：并发两次相同 idempotency_key 请求，只落一次状态与一条幂等记录', async () => {
  const KEY = 'recurring:rule-g:2026-12-31';
  const idem = 'idem-rule-g-skip-1';
  const payload = { key: KEY, action: 'skip', expected_version: 0, idempotency_key: idem };
  const [r1, r2] = await Promise.all([adjust(admin, payload), adjust(admin, payload)]);
  assert.equal(r1.status, 200, JSON.stringify(r1.body));
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  // 一个首次执行（replayed=false），一个幂等重放（replayed=true），结果同一版本
  const flags = [r1.body.replayed, r2.body.replayed].sort();
  assert.deepEqual(flags, [false, true]);
  assert.deepEqual(r1.body.adjustment, r2.body.adjustment);
  assert.equal(r1.body.adjustment.version, 1);
  assert.equal(r1.body.adjustment.skipped, true);
  const row = db.prepare('SELECT * FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?').get('recurring', 'rule-g', '2026-12-31') as Json;
  assert.equal(row.version, 1);
  assert.equal(row.skipped, 1);
  const logs = db.prepare('SELECT COUNT(*) AS n FROM fixed_cost_adjustment_requests WHERE owner_id = ? AND idempotency_key = ?').get(admin.id, idem) as { n: number };
  assert.equal(logs.n, 1);

  const view = await upcoming(admin);
  assert.equal(byKey(view.body).get(KEY)?.status, 'skipped');
  assert.equal(view.body.summary.skipped_count, 1);
  assert.equal(view.body.summary.skipped_total, 80);

  // 恢复默认，回到基线
  const undo = await adjust(admin, { key: KEY, action: 'restore', expected_version: 1 });
  assert.equal(undo.status, 200, JSON.stringify(undo.body));
  assert.equal(undo.body.adjustment.version, 2);
  assert.deepEqual((await upcoming(admin)).body.summary, { ...BASE_SUMMARY });
});

// =====================================================================================
// 6) 预测不产生真实交易；默认金额与来源不变；未鉴权 401
// =====================================================================================
test('不产生真实交易：全程 transactions 为 0，来源默认金额不变，多次 GET 只读', async () => {
  assert.equal(count('transactions'), 0, '调整与预测都不得写入真实交易');
  // 来源默认金额从未被修改
  const subs = Object.fromEntries((db.prepare('SELECT id, amount FROM subscriptions').all() as Json[]).map((r) => [r.id, r.amount]));
  assert.deepEqual(subs, { 's-video': 25, 's-cloud': 68, 's-week': 9, 's-month': 30, 's-off': 10, 's-deleted': 5 });
  const rules = Object.fromEntries((db.prepare('SELECT id, amount FROM recurring_rules').all() as Json[]).map((r) => [r.id, r.amount]));
  assert.deepEqual(rules, {
    'rule-a': 3000,
    'rule-b': 199,
    'rule-c': 300,
    'rule-d': 50,
    'rule-e': 50,
    'rule-f': 51,
    'rule-g': 80,
    'rule-off': 500,
    'rule-deleted': 70,
    'rule-b-dup': 25,
  });
  // 多次 GET 前后，真实交易表与调整表都不被 GET 改变
  const adjBefore = JSON.stringify(db.prepare('SELECT source_kind, source_id, due_date, skipped, override_amount, version, updated_at FROM fixed_cost_adjustments ORDER BY source_kind, source_id, due_date').all());
  for (let i = 0; i < 3; i++) {
    const r = await upcoming(admin);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.summary, { ...BASE_SUMMARY });
  }
  const adjAfter = JSON.stringify(db.prepare('SELECT source_kind, source_id, due_date, skipped, override_amount, version, updated_at FROM fixed_cost_adjustments ORDER BY source_kind, source_id, due_date').all());
  assert.equal(adjAfter, adjBefore);
  assert.equal(count('transactions'), 0);
  // 撤销后的调整行均为“无跳过、无覆盖金额”，只保留版本号
  const active = db.prepare('SELECT COUNT(*) AS n FROM fixed_cost_adjustments WHERE skipped = 1 OR override_amount IS NOT NULL').get() as { n: number };
  assert.equal(active.n, 0);
});

test('未鉴权：GET upcoming / POST adjustments 无 API Key → 401', async () => {
  const g = await upcoming(null as unknown as Member);
  assert.equal(g.status, 401, JSON.stringify(g.body));
  const p = await adjust(null, { key: 'recurring:rule-a:2027-01-10', action: 'skip', expected_version: 0 });
  assert.equal(p.status, 401, JSON.stringify(p.body));
  assert.equal(count('transactions'), 0);
});

// =====================================================================================
// 7) charged 匹配仍走真实流水（放在最后：插入临时流水后删除，不影响其他断言）
// =====================================================================================
test('charged：真实支出流水（±1 天、同额）→ charged，从 expected 转入 charged 合计，不重复计入', async () => {
  assert.equal(count('transactions'), 0);
  const now = new Date().toISOString();
  db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, kind, counterparty, occurred_at, created_at, updated_at, deleted_at)
     VALUES ('tx-video-charge', ?, 25, 'expense', '固定', 'manual', 'confirmed', NULL, 'payment', '视频', '2026-12-25T00:30:00', ?, ?, NULL)`,
  ).run(admin.id, now, now);
  try {
    const r = await upcoming(admin);
    const item = byKey(r.body).get('subscription:s-video:2026-12-25');
    assert.equal(item.status, 'charged', JSON.stringify(item));
    assert.equal(item.amount, 25);
    assert.deepEqual(r.body.summary, {
      ...BASE_SUMMARY,
      expected_total: BASE_SUMMARY.expected_total - 25,
      charged_total: 25,
      expected_count: BASE_SUMMARY.expected_count - 1,
    });
    // 同额但属于订阅项，不影响其他金额不同的项；重复扣款提示不受影响
    assert.equal(byKey(r.body).get('recurring:rule-b:2026-12-25')?.status, 'expected');
    assert.equal(r.body.duplicate_groups.length, 2);
  } finally {
    db.prepare('DELETE FROM transactions WHERE id = ?').run('tx-video-charge');
  }
  const back = await upcoming(admin);
  assert.equal(byKey(back.body).get('subscription:s-video:2026-12-25')?.status, 'expected');
  assert.deepEqual(back.body.summary, { ...BASE_SUMMARY });
});
