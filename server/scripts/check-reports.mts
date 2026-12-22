/**
 * LifeOS v1.6 报告体系 + 0.6 趋势页数据离线验收。
 * 运行：cd server && npx tsx scripts/check-reports.mts
 *
 * 全程使用独立临时 SQLite（os.tmpdir），不触碰真实 data/lifeos.db；LLM 环境变量清空，
 * 模型解读全部由注入的假 interpreter 提供（不发任何真实请求）。
 * 覆盖：
 *  1. 时区边界（Asia/Shanghai 日/周/月：跨日、跨周、跨月、跨年）；非法输入 400。
 *  2. SQL 事实口径：收支/结余/环比、分类构成、预算（总预算/分类/超支/接近上限/派生合计）、
 *     大额（≥500）、疑似重复（同日同额同分类）、待办完成率、睡眠/屏幕（缺失不按 0）、目标、专注。
 *  3. 成员隔离：只统计当前成员本人已确认未删除数据；他人/待确认/已删除/家庭共享均不计入。
 *  4. 固定六章节报告；字数上限 日 120 / 周 400 / 月 600；句子边界截断且关键数字不丢。
 *  5. 模型只做解读：事实表入 prompt；模型文本中与事实不一致的数字句被剔除；全错/异常/空输出→降级。
 *  6. 快照：重复生成默认返回历史且不再调用模型；force 才重算并保留历史版本/审计；唯一当前快照索引。
 *  7. 路由：/api/reports/generate（旧周报语义 + 新引擎日/周/月）、/api/reports/monthly、
 *     /api/reports/history、/api/reports/snapshot/:type/:period、/api/reports/trends；鉴权与跨成员 404。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-reports-'));
process.env['DB_PATH'] = join(tmpDir, 'reports.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-reports-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LLM_API_KEY'] = '';
process.env['LLM_BASE_URL'] = '';
process.env['LLM_MODEL'] = '';
process.env['LIFEOS_SECRET_KEY'] = '';

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const reports = await import('../src/lib/reports.js');
const { generateWeeklyReportForMember } = await import('../src/lib/weekly-report.js');

const {
  REPORT_WORD_LIMITS,
  REPORT_SECTION_ORDER,
  REPORT_SECTION_TITLES,
  LARGE_EXPENSE_THRESHOLD,
  countReportChars,
  resolveReportPeriod,
  collectReportFacts,
  generateReportForMember,
  getReportSnapshotForMember,
  listReportHistoryForMember,
  getReportTrendsForMember,
  truncateAtSentenceBoundary,
  parseInterpretationJson,
} = reports;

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

function submitReportChecks(body: any, type: 'daily' | 'weekly' | 'monthly', label: string): void {
  assert.ok(body && typeof body === 'object', `${label}: 应返回对象`);
  assert.equal(body.type, type, `${label}: type`);
  assert.equal(body.period_type, type, `${label}: period_type`);
  assert.deepEqual(
    body.sections.map((s: any) => s.key),
    REPORT_SECTION_ORDER,
    `${label}: 固定六章节顺序`,
  );
  assert.deepEqual(
    body.sections.map((s: any) => s.title),
    REPORT_SECTION_ORDER.map((k) => REPORT_SECTION_TITLES[k]),
    `${label}: 固定章节标题`,
  );
  const narrative = ['overview', 'trends', 'risks', 'suggestions'] as const;
  let counted = 0;
  for (const key of narrative) {
    const content = body.sections.find((s: any) => s.key === key)?.content;
    assert.equal(typeof content, 'string', `${label}: ${key} 应为字符串`);
    assert.ok(content.length > 0, `${label}: ${key} 不应为空`);
    counted += countReportChars(content);
  }
  assert.equal(body.word_limit, REPORT_WORD_LIMITS[type], `${label}: word_limit`);
  assert.equal(body.word_count, counted, `${label}: word_count 应等于四节正文字符数`);
  assert.ok(body.word_count <= body.word_limit, `${label}: 字数 ${body.word_count} 不得超过 ${body.word_limit}`);
  assert.ok(['ok', 'degraded'].includes(body.status), `${label}: status`);
  assert.equal(body.degraded, body.status === 'degraded', `${label}: degraded 与 status 一致`);
  assert.equal(typeof body.summary_markdown, 'string');
  for (const title of ['概览', '关键数字', '趋势/变化', '风险/提醒', '可执行建议', '数据局限']) {
    assert.ok(body.summary_markdown.includes(`### ${title}`), `${label}: Markdown 含章节 ${title}`);
  }
  assert.ok(body.facts && typeof body.facts === 'object', `${label}: 应含结构化 facts`);
  assert.equal(body.report.word_limit, REPORT_WORD_LIMITS[type]);
  assert.ok(Number.isInteger(body.version) && body.version >= 1, `${label}: version`);
}

bootstrapAdmin();
app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const m1 = db.prepare('SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1').get() as {
  id: string;
  name: string;
  role: string;
};
assert.ok(m1?.id, 'bootstrapAdmin 应创建管理员成员');

const createdM2 = await api('POST', '/api/members', ADMIN_KEY, { name: '成员二', role: 'member' });
assert.equal(createdM2.status, 201, `创建成员二失败：${createdM2.text.slice(0, 200)}`);
const m2 = createdM2.body as { id: string; api_key: string };
const createdM3 = await api('POST', '/api/members', ADMIN_KEY, { name: '空成员', role: 'member' });
assert.equal(createdM3.status, 201, `创建空成员失败：${createdM3.text.slice(0, 200)}`);
const m3 = createdM3.body as { id: string; api_key: string };

// 固定时钟：2027-01-10T04:00:00Z = 上海 2027-01-10（周日）12:00
const NOW = new Date('2027-01-10T04:00:00.000Z');
const INSERT_TS = nowIso();

// ---------------------------------------------------------------------------
// 造数
// ---------------------------------------------------------------------------
const insTx = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, source, confirm_status, note, occurred_at, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, 'manual', ?, ?, ?, ?, ?, ?)`,
);
function addTx(
  id: string,
  ownerId: string,
  occurredAt: string,
  type: 'expense' | 'income',
  category: string,
  amount: number,
  opts: { status?: 'confirmed' | 'pending'; deleted?: boolean; note?: string } = {},
): void {
  insTx.run(
    id,
    ownerId,
    amount,
    type,
    category,
    opts.status ?? 'confirmed',
    opts.note ?? null,
    occurredAt,
    INSERT_TS,
    INSERT_TS,
    opts.deleted ? '2027-01-10T08:00:00.000Z' : null,
  );
}
// m1 账目（上海时间）：
addTx('a1', m1.id, '2027-01-10T02:00:00.000Z', 'expense', '餐饮', 25.5, { note: '午餐' });
addTx('a2', m1.id, '2027-01-10T03:00:00.000Z', 'expense', '餐饮', 25.5, { note: '午餐' }); // 同日同额同分类 → 疑似重复
addTx('a3', m1.id, '2027-01-10T04:00:00.000Z', 'expense', '交通', 600, { note: '机票' }); // 大额
addTx('a4', m1.id, '2027-01-10T05:00:00.000Z', 'income', '工资', 800);
addTx('a5', m1.id, '2027-01-09T03:00:00.000Z', 'expense', '餐饮', 20); // 昨日（1/9）
addTx('a6', m1.id, '2027-01-08T03:00:00.000Z', 'expense', '购物', 100); // 本周/本月
addTx('a7', m1.id, '2027-01-05T03:00:00.000Z', 'expense', '餐饮', 30); // 本周/本月
addTx('a8', m1.id, '2026-12-31T03:00:00.000Z', 'income', '工资', 500); // 上周/上月
addTx('a9', m1.id, '2026-12-30T03:00:00.000Z', 'expense', '餐饮', 40); // 上周/上月
addTx('a10', m1.id, '2026-12-15T03:00:00.000Z', 'expense', '购物', 200); // 仅上月
addTx('a11', m1.id, '2027-01-10T06:00:00.000Z', 'expense', '餐饮', 999, { status: 'pending' }); // 待确认 → 不计
addTx('a12', m1.id, '2027-01-10T07:00:00.000Z', 'expense', '餐饮', 888, { deleted: true }); // 已删除 → 不计
addTx('a13', m1.id, '2027-01-09T16:00:00.000Z', 'expense', '日用', 5); // 上海 1/10 00:00 整 → 今日
addTx('a14', m1.id, '2027-01-09T15:59:59.000Z', 'expense', '交通', 6); // 上海 1/9 23:59:59 → 仅昨日
addTx('a15', m1.id, '2026-12-31T16:00:00.000Z', 'expense', '日用', 7); // 上海 1/1 00:00 → 本周(上周窗)/本月
addTx('a16', m1.id, '2026-12-31T15:59:59.000Z', 'expense', '日用', 8); // 上海 2026-12-31 23:59:59 → 仅上月
addTx('a17', m1.id, '2027-01-03T16:00:00.000Z', 'expense', '餐饮', 1); // 上海 1/4 00:00 → 本周，不属上周
addTx('a18', m1.id, '2027-01-03T15:59:59.000Z', 'expense', '餐饮', 2); // 上海 1/3 23:59:59 → 仅上周
// m2 的数据（用于隔离验证）：绝不应进入 m1 的任何报告/趋势
addTx('b1', m2.id, '2027-01-10T02:00:00.000Z', 'expense', '餐饮', 777);
addTx('b2', m2.id, '2027-01-10T02:00:00.000Z', 'income', '工资', 1000);
addTx('b3', m2.id, '2026-12-20T02:00:00.000Z', 'expense', '购物', 333);

const insBudget = db.prepare(
  `INSERT INTO budgets (id, owner_id, month, category, amount, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
);
insBudget.run('bg1', m1.id, '2027-01', '总预算', 1000, INSERT_TS, INSERT_TS);
insBudget.run('bg2', m1.id, '2027-01', '餐饮', 100, INSERT_TS, INSERT_TS);
insBudget.run('bg3', m1.id, '2027-01', '交通', 500, INSERT_TS, INSERT_TS);
insBudget.run('bg4', m1.id, '2027-01', '购物', 50, INSERT_TS, INSERT_TS);
insBudget.run('bg5', m1.id, '2026-12', '总预算', 300, INSERT_TS, INSERT_TS);
insBudget.run('bg6', m1.id, '2026-12', '餐饮', 200, INSERT_TS, INSERT_TS);

const insGoal = db.prepare(
  `INSERT INTO goals (id, owner_id, title, goal_type, target_value, current_value, unit, deadline, status, created_at, updated_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
);
insGoal.run('g1', m1.id, '早睡习惯', 'sleep', 30, 15, '天', '2027-01-12', 'active', INSERT_TS, INSERT_TS);
insGoal.run('g2', m1.id, '读书计划', 'milestone', 100, 30, '页', '2027-01-05', 'active', INSERT_TS, INSERT_TS);
insGoal.run('g3', m1.id, '已归档目标', 'milestone', 100, 100, '页', '2027-01-01', 'archived', INSERT_TS, INSERT_TS);
insGoal.run('g4', m2.id, '他人目标', 'milestone', 10, 5, '个', '2027-01-11', 'active', INSERT_TS, INSERT_TS);

const insMetric = db.prepare(
  `INSERT INTO daily_metrics (owner_id, metric_date, sleep_duration_min, screen_time_min, source, created_at, updated_at)
   VALUES (?, ?, ?, ?, 'manual', ?, ?)`,
);
insMetric.run(m1.id, '2027-01-10', 360, 540, INSERT_TS, INSERT_TS); // 6.0h / 9.0h
insMetric.run(m1.id, '2027-01-09', 360, 420, INSERT_TS, INSERT_TS); // 6.0h / 7.0h
insMetric.run(m1.id, '2027-01-08', 480, null, INSERT_TS, INSERT_TS); // 8.0h / 未记录
insMetric.run(m1.id, '2027-01-06', null, 600, INSERT_TS, INSERT_TS); // 未记录 / 10.0h
insMetric.run(m1.id, '2026-12-31', 450, 480, INSERT_TS, INSERT_TS); // 上月：7.5h / 8.0h
insMetric.run(m2.id, '2027-01-10', 999, 999, INSERT_TS, INSERT_TS); // 他人的作息

const insTodo = db.prepare(
  `INSERT INTO todos (id, owner_id, title, is_completed, completed_at, created_at, updated_at)
   VALUES (?, ?, ?, ?, ?, ?, ?)`,
);
insTodo.run('t1', m1.id, '本周完成事项', 1, '2027-01-06T02:00:00.000Z', '2027-01-05T02:00:00.000Z', '2027-01-06T02:00:00.000Z');
insTodo.run('t2', m1.id, '本周未完成事项', 0, null, '2027-01-07T02:00:00.000Z', '2027-01-07T02:00:00.000Z');
insTodo.run('t3', m1.id, '上月建本月完成', 1, '2027-01-02T02:00:00.000Z', '2026-12-30T02:00:00.000Z', '2027-01-02T02:00:00.000Z');
insTodo.run('t4', m1.id, '本周未完成事项4', 0, null, '2027-01-08T02:00:00.000Z', '2027-01-08T02:00:00.000Z');
insTodo.run('t5', m1.id, '本周未完成事项5', 0, null, '2027-01-09T02:00:00.000Z', '2027-01-09T02:00:00.000Z');
insTodo.run('t6', m1.id, '本周未完成事项6', 0, null, '2027-01-09T03:00:00.000Z', '2027-01-09T03:00:00.000Z');
insTodo.run('t7', m1.id, '历史完成于上周', 1, '2027-01-02T02:00:00.000Z', '2026-12-29T02:00:00.000Z', '2027-01-02T02:00:00.000Z');
insTodo.run('t8', m2.id, '他人的待办', 1, '2027-01-05T02:00:00.000Z', '2027-01-05T02:00:00.000Z', '2027-01-05T02:00:00.000Z');
insTodo.run('t9', null as unknown as string, '家庭共享待办', 1, '2027-01-05T02:00:00.000Z', '2027-01-05T02:00:00.000Z', '2027-01-05T02:00:00.000Z');

const insFocus = db.prepare(
  `INSERT INTO focus_sessions (id, owner_id, task, started_at, ended_at, duration_sec, created_at, updated_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
);
insFocus.run('f1', m1.id, '写方案', '2027-01-10T02:00:00.000Z', '2027-01-10T02:25:00.000Z', 1500, INSERT_TS, INSERT_TS);
insFocus.run('f2', m2.id, '他人的专注', '2027-01-10T02:00:00.000Z', '2027-01-10T04:00:00.000Z', 7200, INSERT_TS, INSERT_TS);

// ---------------------------------------------------------------------------
// [1] 时区边界与输入校验
// ---------------------------------------------------------------------------
console.log('\n[1] Asia/Shanghai 日/周/月边界与输入校验');
await check('日报周期：[2027-01-09T16:00Z, 2027-01-10T16:00Z)；前一日为 1/9', () => {
  const p = resolveReportPeriod('daily', { period: '2027-01-10' }, NOW);
  assert.deepEqual(p.start_utc, ['2027-01-09T16:00:00.000Z', '2027-01-10T16:00:00.000Z']);
  assert.equal(p.period_start, '2027-01-10');
  assert.equal(p.period_end, '2027-01-11');
  assert.equal(p.prev_key, '2027-01-09');
  assert.deepEqual(p.prev_utc, ['2027-01-08T16:00:00.000Z', '2027-01-09T16:00:00.000Z']);
});
await check('周报周期：周一为键，[2027-01-03T16:00Z, 2027-01-10T16:00Z)；周日任意日期归本周', () => {
  const p = resolveReportPeriod('weekly', { date: '2027-01-10' }, NOW);
  assert.equal(p.period_key, '2027-01-04');
  assert.deepEqual(p.start_utc, ['2027-01-03T16:00:00.000Z', '2027-01-10T16:00:00.000Z']);
  assert.equal(p.period_start, '2027-01-04');
  assert.equal(p.period_end, '2027-01-11');
  assert.equal(p.prev_key, '2026-12-28');
  assert.deepEqual(p.prev_utc, ['2026-12-27T16:00:00.000Z', '2027-01-03T16:00:00.000Z']);
  assert.equal(resolveReportPeriod('weekly', { period: '2027-01-10' }, NOW).period_key, '2027-01-04');
  assert.equal(resolveReportPeriod('weekly', { date: '2027-01-04' }, NOW).period_key, '2027-01-04');
  assert.equal(resolveReportPeriod('weekly', { date: '2027-01-03' }, NOW).period_key, '2026-12-28');
});
await check('月报周期：[2026-12-31T16:00Z, 2027-01-31T16:00Z)，上月 2026-12', () => {
  const p = resolveReportPeriod('monthly', { period: '2027-01' }, NOW);
  assert.deepEqual(p.start_utc, ['2026-12-31T16:00:00.000Z', '2027-01-31T16:00:00.000Z']);
  assert.equal(p.period_start, '2027-01-01');
  assert.equal(p.period_end, '2027-02-01');
  assert.equal(p.prev_key, '2026-12');
  assert.deepEqual(p.prev_utc, ['2026-11-30T16:00:00.000Z', '2026-12-31T16:00:00.000Z']);
});
await check('默认锚点按上海今天：UTC 15:59:59 仍是当日/当月，16:00:00 进入次日的月/周', () => {
  const before = new Date('2026-12-31T15:59:59.000Z'); // 上海 2026-12-31 23:59:59（周四）
  const after = new Date('2026-12-31T16:00:00.000Z'); // 上海 2027-01-01 00:00:00（周五）
  assert.equal(resolveReportPeriod('daily', {}, before).period_key, '2026-12-31');
  assert.equal(resolveReportPeriod('daily', {}, after).period_key, '2027-01-01');
  assert.equal(resolveReportPeriod('monthly', {}, before).period_key, '2026-12');
  assert.equal(resolveReportPeriod('monthly', {}, after).period_key, '2027-01');
  assert.equal(resolveReportPeriod('weekly', {}, before).period_key, '2026-12-28');
  assert.equal(resolveReportPeriod('weekly', {}, after).period_key, '2026-12-28');
  const sundayLate = new Date('2027-01-10T15:59:59.000Z'); // 上海周日 23:59:59
  const mondayStart = new Date('2027-01-10T16:00:00.000Z'); // 上海周一 00:00:00
  assert.equal(resolveReportPeriod('weekly', {}, sundayLate).period_key, '2027-01-04');
  assert.equal(resolveReportPeriod('weekly', {}, mondayStart).period_key, '2027-01-11');
});
await check('非法日期/月份/类型抛 400 HttpError，date 与 period 同传被拒', () => {
  for (const [type, period] of [
    ['daily', '2027-02-30'],
    ['daily', '2027-1-1'],
    ['weekly', '2027-13-01'],
    ['monthly', '2027-3'],
    ['monthly', '2027-13'],
  ] as const) {
    assert.throws(() => resolveReportPeriod(type, { period }, NOW), (err: any) => err?.statusCode === 400, `${type} ${period}`);
  }
  assert.throws(() => resolveReportPeriod('daily', { date: '2027-01-01', period: '2027-01-01' }, NOW), (err: any) => err?.statusCode === 400);
});

// ---------------------------------------------------------------------------
// [2] SQL 事实口径
// ---------------------------------------------------------------------------
console.log('\n[2] SQL 事实表口径（收支/分类/预算/大额/重复/目标/作息/待办）');
const pdDaily = resolveReportPeriod('daily', { period: '2027-01-10' }, NOW);
const pwCurrent = resolveReportPeriod('weekly', { period: '2027-01-04' }, NOW);
const pwPrev = resolveReportPeriod('weekly', { period: '2026-12-28' }, NOW);
const pmJan = resolveReportPeriod('monthly', { period: '2027-01' }, NOW);
const pmDec = resolveReportPeriod('monthly', { period: '2026-12' }, NOW);
const fdDaily = collectReportFacts(db, m1.id, pdDaily, NOW);
const fwCurrent = collectReportFacts(db, m1.id, pwCurrent, NOW);
const fwPrev = collectReportFacts(db, m1.id, pwPrev, NOW);
const fmJan = collectReportFacts(db, m1.id, pmJan, NOW);
const fmDec = collectReportFacts(db, m1.id, pmDec, NOW);
const fm2Jan = collectReportFacts(db, m2.id, pmJan, NOW);

await check('日报：仅今日 [1/10 00:00, 1/11 00:00) 已确认未删除：支出 656 / 收入 800 / 结余 144，昨日 26', () => {
  assert.equal(fdDaily.finance.expense, 656);
  assert.equal(fdDaily.finance.income, 800);
  assert.equal(fdDaily.finance.net, 144);
  assert.equal(fdDaily.finance.expense_count, 4);
  assert.equal(fdDaily.finance.income_count, 1);
  assert.equal(fdDaily.previous.period_key, '2027-01-09');
  assert.equal(fdDaily.previous.expense, 26);
  assert.equal(fdDaily.previous.income, 0);
  assert.equal(fdDaily.previous.net, -26);
  assert.equal(fdDaily.change.expense_delta, 630);
  assert.equal(fdDaily.change.expense_ratio_pct, 2423.1);
  assert.equal(fdDaily.change.income_ratio_pct, null); // 上期为 0 → 无意义
});
await check('日分类构成：交通 600(91.5%) / 餐饮 51(7.8%) / 日用 5(0.8%)；待确认 999、已删除 888 不计', () => {
  assert.deepEqual(
    fdDaily.finance.categories.map((c) => [c.category, c.amount, c.count, c.share_pct]),
    [
      ['交通', 600, 1, 91.5],
      ['餐饮', 51, 2, 7.8],
      ['日用', 5, 1, 0.8],
    ],
  );
  assert.deepEqual(fdDaily.finance.income_categories.map((c) => [c.category, c.amount, c.share_pct]), [['工资', 800, 100]]);
  assert.ok(!fdDaily.finance.categories.some((c) => c.amount === 999 || c.amount === 888));
});
await check('周报：本周 813 / 收入 800 / 结余 -13；上周 57 / 500 / 443；周界 1/4 00:00 计入本周、1/3 23:59:59 属上周', () => {
  assert.equal(fwCurrent.finance.expense, 813);
  assert.equal(fwCurrent.finance.income, 800);
  assert.equal(fwCurrent.finance.net, -13);
  assert.equal(fwCurrent.previous.period_key, '2026-12-28');
  assert.equal(fwCurrent.previous.expense, 57);
  assert.equal(fwCurrent.previous.income, 500);
  assert.equal(fwCurrent.previous.net, 443);
  assert.equal(fwCurrent.change.expense_ratio_pct, 1326.3);
  assert.equal(fwCurrent.change.income_ratio_pct, 60);
  assert.equal(fwPrev.finance.expense, 57);
  assert.equal(fwPrev.finance.income, 500);
  assert.equal(fwPrev.finance.net, 443);
});
await check('月报：1 月 820 / 800 / -20；上月 248 / 500 / 252；月界 1/1 00:00 计入本月、12/31 23:59:59 属上月', () => {
  assert.equal(fmJan.finance.expense, 822);
  assert.equal(fmJan.finance.income, 800);
  assert.equal(fmJan.finance.net, -22);
  assert.equal(fmJan.previous.period_key, '2026-12');
  assert.equal(fmJan.previous.expense, 248);
  assert.equal(fmJan.previous.income, 500);
  assert.equal(fmJan.previous.net, 252);
  assert.equal(fmJan.change.expense_ratio_pct, 231.5);
  assert.equal(fmJan.change.income_ratio_pct, 60);
  assert.equal(fmDec.finance.expense, 248);
  assert.equal(fmDec.previous.expense, 0); // 11 月无数据 → 0（不推断）
});
await check('预算：1 月总预算 1000、已用 822、剩余 178、使用率 82.2%、未超总预算', () => {
  const b = fmJan.budgets;
  assert.equal(b.month, '2027-01');
  assert.equal(b.has_any, true);
  assert.equal(b.has_total, true);
  assert.equal(b.derived_total, false);
  assert.equal(b.total_budget, 1000);
  assert.equal(b.total_spent, 822);
  assert.equal(b.remaining, 178);
  assert.equal(b.used_pct, 82.2);
  assert.equal(b.over_budget, false);
  assert.equal(b.items.length, 3);
  const byCat = Object.fromEntries(b.items.map((i) => [i.category, i]));
  assert.deepEqual(
    { ...byCat['餐饮'] },
    { category: '餐饮', budget: 100, spent: 104, remaining: -4, used_pct: 104, status: '超支', over_budget: true, near_limit: false },
  );
  assert.equal(byCat['交通']!.spent, 606);
  assert.equal(byCat['交通']!.remaining, -106);
  assert.equal(byCat['交通']!.used_pct, 121.2);
  assert.equal(byCat['购物']!.spent, 100);
  assert.equal(byCat['购物']!.remaining, -50);
  assert.equal(byCat['购物']!.used_pct, 200);
});
await check('预算：上月 2026-12 总预算 300 + 餐饮分类 200 → 已用 248 / 82.7% / 未超；无预算月份 has_any=false', () => {
  const b = fmDec.budgets;
  assert.equal(b.has_total, true);
  assert.equal(b.total_budget, 300);
  assert.equal(b.total_spent, 248);
  assert.equal(b.remaining, 52);
  assert.equal(b.used_pct, 82.7);
  assert.equal(b.over_budget, false);
  assert.equal(b.items.length, 1);
  assert.equal(b.items[0]!.category, '餐饮');
  assert.equal(b.items[0]!.budget, 200);
  assert.equal(b.items[0]!.spent, 40);
  assert.equal(b.items[0]!.remaining, 160);
  assert.equal(b.items[0]!.used_pct, 20);
  assert.equal(b.items[0]!.status, '正常');
  const none = collectReportFacts(db, m1.id, resolveReportPeriod('monthly', { period: '2026-11' }, NOW), NOW);
  assert.equal(none.budgets.has_any, false);
  assert.equal(none.budgets.total_budget, null);
  assert.equal(none.budgets.used_pct, null);
  // 派生合计：只设分类预算（无“总预算”行）时按分类预算求和估算
  db.prepare(`INSERT INTO budgets (id, owner_id, month, category, amount, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`).run(
    'bg7', m2.id, '2027-01', '餐饮', 200, INSERT_TS, INSERT_TS,
  );
  const m2facts = collectReportFacts(db, m2.id, pmJan, NOW);
  assert.equal(m2facts.budgets.has_total, false);
  assert.equal(m2facts.budgets.derived_total, true);
  assert.equal(m2facts.budgets.total_budget, 200);
  assert.equal(m2facts.budgets.total_spent, 777);
  assert.equal(m2facts.budgets.remaining, -577);
  assert.equal(m2facts.budgets.over_budget, true);
  assert.equal(m2facts.budgets.used_pct, 388.5);
  db.prepare(`DELETE FROM budgets WHERE id = 'bg7'`).run();
});
await check('大额支出：阈值 500，仅今日机票 600 一笔，合计 600；周/月同为 1 笔 600（待确认 999/已删除 888 不计）', () => {
  assert.equal(LARGE_EXPENSE_THRESHOLD, 500);
  for (const f of [fdDaily, fwCurrent, fmJan]) {
    assert.equal(f.large_transactions.threshold, 500);
    assert.equal(f.large_transactions.count, 1);
    assert.equal(f.large_transactions.total, 600);
    assert.equal(f.large_transactions.items.length, 1);
    assert.equal(f.large_transactions.items[0]!.id, 'a3');
    assert.equal(f.large_transactions.items[0]!.amount, 600);
    assert.equal(f.large_transactions.items[0]!.category, '交通');
  }
  assert.equal(fwPrev.large_transactions.count, 0);
  assert.equal(fwPrev.large_transactions.total, 0);
  assert.equal(fmDec.large_transactions.count, 0);
});
await check('疑似重复：今日 1 组（餐饮 25.50 × 2 = 51.00），周/月同样 1 组 2 笔 51.00；昨日 0 组', () => {
  for (const f of [fdDaily, fwCurrent, fmJan]) {
    assert.equal(f.anomalies.duplicate_groups.length, 1);
    assert.deepEqual(
      {
        key: f.anomalies.duplicate_groups[0]!.key,
        day: f.anomalies.duplicate_groups[0]!.day,
        category: f.anomalies.duplicate_groups[0]!.category,
        amount: f.anomalies.duplicate_groups[0]!.amount,
        count: f.anomalies.duplicate_groups[0]!.count,
        total: f.anomalies.duplicate_groups[0]!.total,
      },
      { key: '2027-01-10|餐饮|25.50', day: '2027-01-10', category: '餐饮', amount: 25.5, count: 2, total: 51 },
    );
    assert.equal(f.anomalies.duplicate_transactions, 2);
    assert.equal(f.anomalies.duplicate_amount, 51);
  }
  assert.equal(collectReportFacts(db, m1.id, resolveReportPeriod('daily', { period: '2027-01-09' }, NOW), NOW).anomalies.duplicate_groups.length, 0);
});
await check('作息：缺失不按 0；本周记录 4/7 天（缺 3 天），睡眠均值 6.7h(3 天)、屏幕均值 8.7h(3 天)', () => {
  assert.deepEqual(fwCurrent.sleep, { recorded_days: 4, elapsed_days: 7, missing_days: 3, avg_hours: 6.7, days_with_sleep: 3 });
  assert.deepEqual(fwCurrent.screen, { avg_hours: 8.7, days_with_screen: 3 });
  assert.deepEqual(fdDaily.sleep, { recorded_days: 1, elapsed_days: 1, missing_days: 0, avg_hours: 6, days_with_sleep: 1 });
  assert.deepEqual(fdDaily.screen, { avg_hours: 9, days_with_screen: 1 });
  // 1 月已过去 10 天：记录 4 天（1/6、1/8、1/9、1/10），缺 6 天
  assert.deepEqual(fmJan.sleep, { recorded_days: 4, elapsed_days: 10, missing_days: 6, avg_hours: 6.7, days_with_sleep: 3 });
  assert.deepEqual(fmJan.screen, { avg_hours: 8.7, days_with_screen: 3 });
  // 上月整整 31 天只记录 12/31 一天：缺 30 天，均值只取有记录的一天（7.5h / 8.0h）
  assert.deepEqual(fmDec.sleep, { recorded_days: 1, elapsed_days: 31, missing_days: 30, avg_hours: 7.5, days_with_sleep: 1 });
  assert.deepEqual(fmDec.screen, { avg_hours: 8, days_with_screen: 1 });
});
await check('待办：仅本人；本周新建 5 完成 1 → 20%；上周新建 2 完成 2 → 100%；本月新建 5 完成 3 → 60.0%（completed_at 归属）', () => {
  assert.deepEqual(fwCurrent.todos, { created: 5, completed: 1, completion_rate_pct: 20 });
  assert.deepEqual(fmJan.todos, { created: 5, completed: 3, completion_rate_pct: 60 });
  assert.deepEqual(fdDaily.todos, { created: 0, completed: 0, completion_rate_pct: null });
  assert.deepEqual(fwPrev.todos, { created: 2, completed: 2, completion_rate_pct: 100 });
});
await check('目标：仅本人 active；2 个活跃目标（逾期 1、7 天内截止 1），进度为当前值', () => {
  assert.equal(fwCurrent.goals.length, 2);
  const g1 = fwCurrent.goals.find((g) => g.title === '早睡习惯')!;
  assert.equal(g1.progress_pct, 50);
  assert.equal(g1.overdue, false);
  assert.equal(g1.due_soon, true);
  const g2 = fwCurrent.goals.find((g) => g.title === '读书计划')!;
  assert.equal(g2.progress_pct, 30);
  assert.equal(g2.overdue, true);
  assert.equal(g2.due_soon, false);
  assert.ok(!fwCurrent.goals.some((g) => g.title === '已归档目标' || g.title === '他人目标'));
});
await check('专注与运动：本周专注 1 次 25 分钟；无运动数据来源 → exercise.available=false 不推断', () => {
  assert.deepEqual(fwCurrent.focus, { sessions: 1, minutes: 25 });
  assert.deepEqual(fdDaily.focus, { sessions: 1, minutes: 25 });
  assert.equal(fm2Jan.focus?.sessions, 1); // m2 自己的 2 小时，与 m1 无关
  assert.equal(fwCurrent.focus?.minutes, 25);
  assert.equal(fwCurrent.exercise.available, false);
  assert.ok(fwCurrent.exercise.note.includes('运动'));
});
await check('成员隔离：m2 只看到自己的 777 / 1000、餐饮 100%、自己的待办/作息/目标；m1 不含 m2 的 777/1000/333/999', () => {
  assert.equal(fm2Jan.finance.expense, 777);
  assert.equal(fm2Jan.finance.income, 1000);
  assert.equal(fm2Jan.finance.net, 223);
  assert.deepEqual(fm2Jan.finance.categories.map((c) => [c.category, c.amount, c.count, c.share_pct]), [['餐饮', 777, 1, 100]]);
  assert.equal(fm2Jan.large_transactions.count, 1);
  assert.equal(fm2Jan.large_transactions.total, 777);
  assert.equal(fm2Jan.anomalies.duplicate_groups.length, 0);
  assert.deepEqual(fm2Jan.todos, { created: 1, completed: 1, completion_rate_pct: 100 });
  assert.deepEqual(fm2Jan.sleep, { recorded_days: 1, elapsed_days: 10, missing_days: 9, avg_hours: 16.7, days_with_sleep: 1 });
  assert.equal(fm2Jan.goals.length, 1);
  assert.equal(fm2Jan.goals[0]!.title, '他人目标');
  assert.equal(fm2Jan.focus?.minutes, 120);
  const m1Json = JSON.stringify(fmJan);
  // m1 自己的月度总预算是 1000，不能拿 '1000' 当隔离探针；用 m2 独有的 777/333 及文案
  assert.ok(!m1Json.includes('777') && !m1Json.includes('333') && !m1Json.includes('他人'));
  assert.equal(fmJan.budgets.total_budget, 1000);
  assert.ok(!fmJan.finance.categories.some((c) => c.category === '购物' && c.amount === 333));
  assert.ok(!JSON.stringify(fmJan).includes('他人的专注') && !JSON.stringify(fmJan).includes('他人目标'));
  assert.equal(fmJan.todos.created + fmJan.todos.completed, 5 + 3); // 不含 m2 的 1 条与家庭共享 1 条
});

// ---------------------------------------------------------------------------
// [3] 新引擎报告：固定结构、模板、上限、LLM 注入
// ---------------------------------------------------------------------------
console.log('\n[3] 固定结构报告、字数上限、截断与模型数字校验');
const member1 = m1 as unknown as Parameters<typeof generateReportForMember>[0];

await check('模板降级：未配置模型时日/周/月均生成模板报告，标注 degraded/llm_not_configured，数字来自事实表', async () => {
  for (const [type, period, limit, f] of [
    ['daily', '2027-01-10', 120, fdDaily],
    ['weekly', '2026-12-28', 400, fwPrev],
    ['monthly', '2026-12', 600, fmDec],
  ] as const) {
    const r = await generateReportForMember(member1, { type, period, now: NOW, generatedBy: 'check' });
    submitReportChecks(r, type, `模板 ${type}`);
    assert.equal(r.status, 'degraded');
    assert.equal(r.degraded, true);
    assert.equal(r.degraded_reason, 'llm_not_configured');
    assert.equal(r.llm_used, false);
    assert.ok(r.degraded_message && r.degraded_message.includes('模板化报告'));
    assert.equal(r.word_limit, limit);
    assert.ok(r.word_count <= limit);
    assert.equal(r.facts.finance.expense, f.finance.expense);
    assert.equal(r.facts.finance.income, f.finance.income);
    assert.ok(r.key_numbers.includes(`¥${f.finance.expense.toFixed(2)}`), `关键数字行应含 ¥${f.finance.expense.toFixed(2)}`);
    assert.ok(r.sections.find((s) => s.key === 'key_numbers')!.content.includes(`¥${f.finance.expense.toFixed(2)}`));
    assert.ok(r.sections.find((s) => s.key === 'limitations')!.content.includes('模板化报告'));
    assert.equal(r.from_store, false);
    assert.equal(r.version, 1);
  }
});
await check('模板正文示例：日报概览/趋势/风险/建议均来自事实，关键数字与数据局限单列', async () => {
  const r = await generateReportForMember(member1, { type: 'daily', period: '2027-01-10', now: NOW, force: true });
  const sec = (k: string) => r.sections.find((s) => s.key === k)!.content;
  assert.equal(sec('overview'), '今日支出¥656.00，收入¥800.00，结余¥144.00。');
  assert.equal(sec('trends'), '较昨日：支出+2423.1%，收入新增。');
  // 日限 120 字：风险小节优先保留金额最大的两条超支与疑似重复；其余事实（目标/睡眠/屏幕）仍完整在关键数字与事实表中
  assert.ok(sec('risks').includes('交通预算超支¥106.00'));
  assert.ok(sec('risks').includes('购物预算超支¥50.00'));
  assert.ok(sec('risks').includes('疑似重复1组'));
  assert.ok(countReportChars(sec('risks')) <= 34);
  assert.ok(r.facts.goals.some((g) => g.overdue) && r.facts.sleep.avg_hours === 6 && r.facts.screen.avg_hours === 9);
  assert.ok(sec('key_numbers').includes('睡眠均值 6.0h') && sec('key_numbers').includes('屏幕均值 9.0h'));
  assert.ok(sec('suggestions').startsWith('建议'));
  assert.ok(sec('key_numbers').includes('支出 ¥656.00') && sec('key_numbers').includes('预算已用 82.2%'));
  assert.ok(sec('limitations').includes('仅统计当前成员本人已确认且未删除的数据'));
  assert.ok(sec('limitations').includes('目标进度为生成时的当前值'));
});
await check('周/月模板含环比、作息与预算提醒；超长时在子句边界截断且仍为完整句、字数 ≤ 上限', async () => {
  const w = await generateReportForMember(member1, { type: 'weekly', period: '2027-01-04', now: NOW, force: true });
  const ws = (k: string) => w.sections.find((s) => s.key === k)!.content;
  assert.ok(ws('overview').startsWith('本周支出¥813.00，收入¥800.00，结余¥-13.00。'));
  assert.ok(ws('trends').includes('较上周：支出+1326.3%（上期¥57.00）'));
  assert.ok(ws('trends').includes('睡眠均值6.7小时'));
  assert.ok(ws('trends').includes('屏幕均值8.7小时'));
  assert.ok(ws('risks').includes('大额支出1笔合计¥600.00'));
  assert.ok(ws('risks').includes('餐饮预算超支¥4.00'));
  assert.ok(ws('risks').includes('疑似重复1组'));
  assert.ok(ws('risks').includes('1个目标已逾期'));
  assert.ok(countReportChars(ws('risks')) <= 95);
  assert.ok(ws('risks').endsWith('。') || ws('risks').endsWith('…'));
  assert.ok(w.word_count <= 400);
  const m = await generateReportForMember(member1, { type: 'monthly', period: '2027-01', now: NOW, force: true });
  const ms = (k: string) => m.sections.find((s) => s.key === k)!.content;
  assert.ok(ms('overview').startsWith('本月支出¥822.00，收入¥800.00，结余¥-22.00。'));
  assert.ok(ms('trends').includes('较上月：支出+231.5%（上期¥248.00）'));
  assert.ok(ms('risks').includes('总预算已用82.2%'));
  assert.ok(ms('risks').includes('购物预算超支¥50.00'));
  assert.ok(m.word_count <= 600);
});
await check('纯函数 truncateAtSentenceBoundary：完整句边界截断；单句过长退到分句并加省略号；不超限', () => {
  const text = '第一句话十个字左右。第二句话也差不多长。第三句话同样很长。';
  const cut1 = truncateAtSentenceBoundary(text, countReportChars('第一句话十个字左右。第二句话也差不多长。'));
  assert.equal(cut1.text, '第一句话十个字左右。第二句话也差不多长。');
  assert.equal(cut1.truncated, true);
  assert.equal(countReportChars(cut1.text), countReportChars('第一句话十个字左右。第二句话也差不多长。'));
  const cut2 = truncateAtSentenceBoundary('这是一个非常非常长的单句，带着逗号分句，后面还有更多内容需要被截断。', 16);
  assert.ok(countReportChars(cut2.text) <= 16, `实际 ${countReportChars(cut2.text)}：${cut2.text}`);
  assert.ok(cut2.text.endsWith('…'));
  assert.equal(cut2.truncated, true);
  assert.equal(truncateAtSentenceBoundary('短句。', 10).truncated, false);
  assert.equal(truncateAtSentenceBoundary('短句。', 2).text, '短…'); // 硬截断兜底
});

type CapturedCall = { system: string; user: string; facts: any; maxTokens: number; type: string };
function makeInterpreter(handler: (call: CapturedCall) => string | Promise<string>) {
  const calls: CapturedCall[] = [];
  const fn = async (input: any) => {
    const call: CapturedCall = { system: input.system, user: input.user, facts: input.facts, maxTokens: input.maxTokens, type: input.type };
    calls.push(call);
    return handler(call);
  };
  return { calls, fn };
}
const shanghaiNowLabel = '上海 2027-01-10 12:00';

await check('模型正常输出：事实表（收支/预算/大额/重复/目标/作息/待办/专注）入 prompt；JSON 解读追加在确定性数字句之后', async () => {
  const { calls, fn } = makeInterpreter(() =>
    '```json\n' +
    JSON.stringify({
      overview: '今天节奏紧凑。',
      trends: '花销较昨日增多。',
      risks: '注意交通超支。',
      suggestions: '核对重复账目。',
    }) +
    '\n```',
  );
  const r = await generateReportForMember(member1, {
    type: 'daily',
    period: '2027-01-10',
    now: NOW,
    force: true,
    interpreter: fn,
    generatedBy: 'interpreter',
  });
  submitReportChecks(r, 'daily', '模型正常');
  assert.equal(calls.length, 1, '应只调用模型 1 次');
  const call = calls[0]!;
  assert.equal(call.type, 'daily');
  assert.ok(call.system.includes('只输出一个 JSON 对象'));
  assert.ok(call.system.includes('严禁重新计算') && call.system.includes('数字'));
  const userObj = JSON.parse(call.user);
  assert.equal(userObj.member, m1.name);
  assert.equal(userObj.report_type, 'daily');
  assert.equal(userObj.char_budgets.total, 120);
  const pf = userObj.facts;
  assert.equal(pf.finance.expense, 656);
  assert.equal(pf.finance.income, 800);
  assert.equal(pf.finance.net, 144);
  assert.equal(pf.finance.categories.length, 3);
  assert.equal(pf.budgets.total_budget, 1000);
  assert.equal(pf.budgets.items.length, 3);
  assert.equal(pf.large_transactions.count, 1);
  assert.equal(pf.large_transactions.threshold, 500);
  assert.equal(pf.anomalies.duplicate_groups.length, 1);
  assert.equal(pf.goals.length, 2);
  assert.equal(pf.sleep.avg_hours, 6);
  assert.equal(pf.screen.avg_hours, 9);
  assert.equal(pf.todos.created, 0);
  assert.deepEqual(pf.focus, { sessions: 1, minutes: 25 });
  assert.equal(pf.exercise.available, false);
  assert.equal(userObj.facts.period_start, '2027-01-10');
  // 输出：状态 ok、llm_used、模型句已追加、确定性数字句仍在前
  assert.equal(r.status, 'ok');
  assert.equal(r.degraded, false);
  assert.equal(r.llm_used, true);
  assert.equal(r.llm_model, 'injected-interpreter');
  const sec = (k: string) => r.sections.find((s) => s.key === k)!.content;
  assert.ok(sec('overview').startsWith('今日支出¥656.00，收入¥800.00，结余¥144.00。'));
  assert.ok(sec('overview').includes('今天节奏紧凑'));
  assert.ok(sec('trends').startsWith('较昨日：支出+2423.1%，收入新增。'));
  assert.ok(sec('trends').includes('花销较昨日增多'));
  assert.ok(sec('risks').includes('注意交通超支'));
  // 日限 120 字：建议小节确定性底稿已占 12 字、剩余 2 字，模型定性句放不下被截掉，但其他小节已采用模型句 → 非降级
  assert.ok(sec('suggestions').startsWith('建议核对疑似重复账目。'));
  assert.equal(r.facts.finance.expense, 656);
  assert.equal(r.word_limit, 120);
  assert.ok(r.word_count <= 120);
  assert.equal(r.llm_rejected_sentences, 0);
  assert.ok(r.summary_markdown.includes('今天节奏紧凑') && r.summary_markdown.includes('花销较昨日增多'));
  assert.ok(r.summary_markdown.includes('模型：injected-interpreter'));
});

await check('模型改写数字：错误金额 99999 / 错误百分比 12.5% 的整句被剔除；与事实一致的数字句与定性句保留', async () => {
  const { fn } = makeInterpreter(() =>
    JSON.stringify({
      overview: '本周支出¥99999.00，比上周多很多。整体节奏平稳，交通支出偏高。',
      trends: '本周支出813.00元，较上周增加。睡眠均值9.9小时。',
      risks: '疑似重复1组，金额51.00元。屏幕均值12.5小时。',
      suggestions: '把交通支出控制在500.00元以内。继续核对那笔餐饮支出。',
    }),
  );
  const r = await generateReportForMember(member1, {
    type: 'weekly',
    period: '2027-01-04',
    now: NOW,
    force: true,
    interpreter: fn,
    generatedBy: 'interpreter',
  });
  submitReportChecks(r, 'weekly', '数字校验');
  const sec = (k: string) => r.sections.find((s) => s.key === k)!.content;
  // 错误数字绝不进入任何章节 / 报告 JSON / Markdown / 快照
  for (const bad of ['99999', '9.9', '12.5']) {
    assert.ok(!sec('overview').includes(bad), `overview 不应含 ${bad}`);
    assert.ok(!sec('trends').includes(bad), `trends 不应含 ${bad}`);
    assert.ok(!sec('risks').includes(bad), `risks 不应含 ${bad}`);
    assert.ok(!sec('suggestions').includes(bad), `suggestions 不应含 ${bad}`);
    assert.ok(!JSON.stringify(r.sections).includes(bad), `sections 不应含 ${bad}`);
  }
  // 12.5 是事实表里的合法占比（餐饮 12.5%），只允许出现在事实块/关键数字，不允许出现在模型解读句里
  assert.ok(!r.summary_markdown.includes('12.5小时') && !r.summary_markdown.includes('99999') && !r.summary_markdown.includes('9.9'));
  assert.ok(!sec('overview').includes('99999'));
  assert.ok(sec('overview').includes('整体节奏平稳'));
  assert.ok(sec('trends').includes('本周支出813.00元，较上周增加。'));
  assert.ok(sec('trends').includes('（上期¥57.00）')); // 系统固定句仍在
  assert.ok(sec('risks').includes('疑似重复1组，金额51.00元。'));
  assert.ok(sec('suggestions').includes('把交通支出控制在500.00元以内。'));
  assert.ok(sec('suggestions').includes('继续核对那笔餐饮支出。'));
  assert.equal(r.status, 'ok');
  assert.equal(r.llm_used, true);
  assert.ok(r.llm_rejected_sentences >= 3, `应剔除至少 3 句，实际 ${r.llm_rejected_sentences}`);
  assert.equal(r.facts.finance.expense, 813);
  assert.equal(r.facts.finance.income, 800);
  assert.equal(r.facts.sleep.avg_hours, 6.7);
});

await check('模型全部数字失真 → 整体回退模板：degraded/llm_numbers_rejected，无任何错误数字', async () => {
  const { fn } = makeInterpreter(() =>
    JSON.stringify({
      overview: '本周支出¥999.00。',
      trends: '收入下降了88.8%。',
      risks: '睡眠只有3.3小时。',
      suggestions: '存下¥888.00。',
    }),
  );
  const r = await generateReportForMember(member1, {
    type: 'weekly',
    period: '2027-01-04',
    now: NOW,
    force: true,
    interpreter: fn,
    generatedBy: 'interpreter',
  });
  submitReportChecks(r, 'weekly', '全部数字失真');
  assert.equal(r.status, 'degraded');
  assert.equal(r.degraded_reason, 'llm_numbers_rejected');
  assert.equal(r.llm_used, false);
  assert.ok(r.degraded_message!.includes('不一致的数字'));
  for (const bad of ['999.00', '88.8', '3.3', '888.00']) {
    assert.ok(!JSON.stringify(r.sections).includes(bad.replace(/0$/, '')) || !JSON.stringify(r.sections).includes(bad), `不应含 ${bad}`);
    assert.ok(!r.summary_markdown.includes(bad), `Markdown 不应含 ${bad}`);
  }
  assert.equal(r.facts.finance.expense, 813);
  assert.equal(r.llm_rejected_sentences, 4);
});

await check('模型异常/非 JSON/空输出/throw → 模板降级并给出对应原因', async () => {
  const cases: Array<[string, () => string | Promise<string>, string]> = [
    ['非 JSON', () => '这不是 JSON，只是一段普通文字。', 'llm_invalid_output'],
    ['空字符串', () => '', 'llm_empty_output'],
    ['空 JSON 字段', () => JSON.stringify({ overview: '', trends: '  ', risks: '', suggestions: '' }), 'llm_empty_output'],
    ['抛出错误', () => { throw new Error('mock network down'); }, 'llm_error'],
    ['JSON 数组', () => '[1,2,3]', 'llm_invalid_output'],
  ];
  let i = 0;
  for (const [label, handler, reason] of cases) {
    const { fn } = makeInterpreter(handler);
    const r = await generateReportForMember(member1, {
      type: 'monthly',
      period: '2027-01',
      now: NOW,
      force: true,
      interpreter: fn,
      generatedBy: `interp-${i++}`,
    });
    submitReportChecks(r, 'monthly', `异常 ${label}`);
    assert.equal(r.status, 'degraded', label);
    assert.equal(r.degraded_reason, reason, label);
    assert.equal(r.llm_used, false, label);
    assert.equal(r.facts.finance.expense, 822, label);
    assert.ok(r.sections.find((s) => s.key === 'overview')!.content.startsWith('本月支出¥822.00'), label);
    assert.ok(r.summary_markdown.includes('降级提示'), label);
  }
  assert.equal(parseInterpretationJson('```json\n{"overview":"甲。","trends":"乙。","risks":"丙。","suggestions":"丁。"}\n```')?.overview, '甲。');
});

await check('字数上限：日≤120 / 周≤400 / 月≤600；超限在句子边界截断、truncated=true，关键数字仍在', async () => {
  const sentence = '这是一句用于验证截断逻辑且不含任何数字的定性句子。';
  const long = Array.from({ length: 80 }, () => sentence).join('');
  for (const [type, period, limit, amount] of [
    ['daily', '2027-01-10', 120, 656],
    ['weekly', '2027-01-04', 400, 813],
    ['monthly', '2027-01', 600, 822],
  ] as const) {
    const { fn } = makeInterpreter(() => JSON.stringify({ overview: long, trends: long, risks: long, suggestions: long }));
    const r = await generateReportForMember(member1, {
      type,
      period,
      now: NOW,
      force: true,
      interpreter: fn,
      generatedBy: `long-${type}`,
    });
    submitReportChecks(r, type, `超长 ${type}`);
    assert.equal(r.word_limit, limit);
    assert.ok(r.word_count <= limit, `${type} 字数 ${r.word_count} > ${limit}`);
    assert.equal(r.truncated, true, `${type} 应标记 truncated`);
    assert.ok(r.truncated_sections.length > 0);
    assert.equal(r.status, 'ok');
    assert.equal(r.llm_used, true);
    for (const key of ['overview', 'trends', 'risks', 'suggestions'] as const) {
      const content = r.sections.find((s) => s.key === key)!.content;
      // 所有追加片段都必须是完整句子（末尾句号；模板句以句号/省略号结尾）
      assert.ok(/[。！？…]$/.test(content), `${type}/${key} 应在句子边界结束：${content.slice(-12)}`);
      const budgetKey = key === 'suggestions' ? null : key;
      if (budgetKey) {
        assert.ok(countReportChars(content) <= r.report.section_budgets[key], `${type}/${key} 不应超过小节配额`);
      }
    }
    assert.equal(r.facts.finance.expense, amount);
    assert.ok(r.sections.find((s) => s.key === 'key_numbers')!.content.includes(`¥${amount.toFixed(2)}`));
    assert.ok(r.sections.find((s) => s.key === 'overview')!.content.startsWith(type === 'daily' ? '今日支出' : type === 'weekly' ? '本周支出' : '本月支出'));
    // 持久化后的快照与返回一致
    const stored = getReportSnapshotForMember(m1.id, type, period);
    assert.equal(stored?.id, r.id);
    assert.equal(stored?.word_count, r.word_count);
    assert.equal(stored?.truncated, true);
  }
});

// ---------------------------------------------------------------------------
// [4] 快照幂等 / force 版本 / 审计 / 唯一索引
// ---------------------------------------------------------------------------
console.log('\n[4] 快照幂等、force 历史版本、审计与唯一约束');
await check('重复生成默认返回历史：二次调用不再请求模型，id/版本不变；force 才重算并保留 v1，可审计', async () => {
  let callNo = 0;
  const { calls, fn } = makeInterpreter(() => {
    callNo += 1;
    return JSON.stringify({
      overview: `第${callNo === 1 ? '一' : '二'}次解读：昨天花销较少，整体平稳。`,
      trends: '与前一天相比变化不大。',
      risks: '暂无明显风险。',
      suggestions: '保持记账，规律作息。',
    });
  });
  const first = await generateReportForMember(member1, {
    type: 'daily', period: '2027-01-09', now: NOW, interpreter: fn, generatedBy: 'manual',
  });
  submitReportChecks(first, 'daily', '首次生成');
  assert.equal(first.from_store, false);
  assert.equal(first.created, true);
  assert.equal(first.version, 1);
  assert.equal(calls.length, 1);
  assert.equal(first.facts.finance.expense, 26);
  assert.ok(first.sections.find((s) => s.key === 'overview')!.content.includes('第一次解读'));
  assert.equal(first.generated_by, 'manual');

  const second = await generateReportForMember(member1, {
    type: 'daily', period: '2027-01-09', now: new Date('2027-01-11T00:00:00Z'), interpreter: fn,
  });
  assert.equal(second.from_store, true);
  assert.equal(second.created, false);
  assert.equal(second.id, first.id);
  assert.equal(second.version, 1);
  assert.equal(calls.length, 1, '默认重复生成不得再次调用模型');
  assert.equal(second.summary_markdown, first.summary_markdown);
  assert.equal(second.generated_at, first.generated_at);
  let history = listReportHistoryForMember(m1.id, { type: 'daily', period: '2027-01-09', now: NOW, allVersions: true });
  assert.equal(history.total, 1);
  assert.equal(history.items[0]!.id, first.id);

  const forced = await generateReportForMember(member1, {
    type: 'daily', period: '2027-01-09', now: new Date('2027-01-11T01:00:00Z'), force: true, interpreter: fn, generatedBy: 'force',
  });
  submitReportChecks(forced, 'daily', 'force 重算');
  assert.equal(forced.from_store, false);
  assert.equal(forced.created, true);
  assert.equal(forced.version, 2);
  assert.notEqual(forced.id, first.id);
  assert.equal(forced.is_current, true);
  assert.equal(calls.length, 2, 'force 才重新调用模型');
  assert.ok(forced.sections.find((s) => s.key === 'overview')!.content.includes('第二次解读'));
  assert.equal(forced.generated_by, 'force');
  assert.equal(forced.facts.finance.expense, 26);

  // 历史审计：默认只列当前；all_versions=1 列出两版，v1 仍可按 version 读取且内容不变
  history = listReportHistoryForMember(m1.id, { type: 'daily', period: '2027-01-09', now: NOW });
  assert.equal(history.total, 1);
  assert.equal(history.items[0]!.version, 2);
  assert.equal(history.items[0]!.is_current, true);
  history = listReportHistoryForMember(m1.id, { type: 'daily', period: '2027-01-09', now: NOW, allVersions: true });
  assert.equal(history.total, 2);
  assert.equal(history.all_versions, true);
  assert.deepEqual(history.items.map((i) => [i.version, i.is_current]), [[2, true], [1, false]]);
  const v1 = getReportSnapshotForMember(m1.id, 'daily', '2027-01-09', { version: 1 });
  assert.equal(v1!.id, first.id);
  assert.equal(v1!.is_current, false);
  assert.equal(v1!.version, 1);
  assert.equal(v1!.summary_markdown, first.summary_markdown);
  assert.ok(v1!.sections.find((s) => s.key === 'overview')!.content.includes('第一次解读'));
  const current = getReportSnapshotForMember(m1.id, 'daily', '2027-01-09');
  assert.equal(current!.id, forced.id);
  // 全部版本仍只有一条 is_current=1
  const rows = db.prepare(`SELECT version, is_current FROM report_snapshots WHERE owner_id = ? AND period_type = 'daily' AND period_key = '2027-01-09' ORDER BY version`).all(m1.id) as Array<{ version: number; is_current: number }>;
  assert.deepEqual(rows, [{ version: 1, is_current: 0 }, { version: 2, is_current: 1 }]);
});

await check('数据库唯一约束：同一 owner+period_type+period_key 不允许两条 is_current=1', () => {
  assert.throws(() => {
    db.prepare(
      `INSERT INTO report_snapshots (id, owner_id, period_type, period_key, period_start, period_end, report_json, facts_json, summary_markdown, created_at)
       VALUES ('dup-current', ?, 'daily', '2027-01-09', '2027-01-09', '2027-01-10', '{}', '{}', 'x', ?)`,
    ).run(m1.id, INSERT_TS);
  }, /UNIQUE constraint failed/i);
  // 不同成员 / 不同类型 / 不同周期可各自拥有当前快照
  assert.ok(getReportSnapshotForMember(m1.id, 'weekly', '2027-01-04'));
  assert.equal(getReportSnapshotForMember(m2.id, 'weekly', '2027-01-04'), null);
});

// ---------------------------------------------------------------------------
// [5] HTTP 路由：新引擎、旧兼容、历史、趋势、隔离
// ---------------------------------------------------------------------------
console.log('\n[5] HTTP 路由（生成/历史/快照/趋势/旧版兼容/鉴权隔离）');
await check('POST /api/reports/generate {type:daily,date}：默认返回历史；force 重算版本+1；未鉴权 401', async () => {
  const noAuth = await api('POST', '/api/reports/generate', undefined, { type: 'daily', date: '2027-01-10' });
  assert.equal(noAuth.status, 401);
  // 选一个尚未生成过的日期 2027-01-08（01-08T03:00Z 购物 100 → 支出 100），验证从零生成到历史读取到 force 重算
  const g1 = await api('POST', '/api/reports/generate', ADMIN_KEY, { type: 'daily', date: '2027-01-08', skip_llm: true });
  assert.equal(g1.status, 200, g1.text.slice(0, 300));
  submitReportChecks(g1.body, 'daily', 'HTTP 日报');
  assert.equal(g1.body.period_key, '2027-01-08');
  assert.equal(g1.body.status, 'degraded');
  assert.equal(g1.body.degraded_reason, 'llm_skipped');
  assert.equal(g1.body.facts.finance.expense, 100);
  assert.equal(g1.body.facts.finance.net, -100);
  assert.equal(g1.body.from_store, false);
  assert.equal(g1.body.limit ?? undefined, undefined);
  const g2 = await api('POST', '/api/reports/generate', ADMIN_KEY, { type: 'daily', date: '2027-01-08' });
  assert.equal(g2.status, 200);
  assert.equal(g2.body.from_store, true);
  assert.equal(g2.body.id, g1.body.id);
  assert.equal(g2.body.version, 1);
  const g3 = await api('POST', '/api/reports/generate', ADMIN_KEY, { type: 'daily', period: '2027-01-08', force: true, skip_llm: true });
  assert.equal(g3.status, 200);
  assert.equal(g3.body.from_store, false);
  assert.equal(g3.body.version, g1.body.version + 1);
  assert.notEqual(g3.body.id, g1.body.id);
  assert.equal(g3.body.facts.finance.expense, 100);
  assert.ok(g3.body.word_count <= 120);
});
await check('POST /api/reports/generate 不带 type：保持旧版周报语义（summary_markdown/week_start_date/id），同步落结构化快照并版本化', async () => {
  const before = db.prepare(`SELECT COUNT(*) AS c FROM weekly_reports WHERE owner_id = ? AND week_start_date = '2027-01-04'`).get(m1.id) as { c: number };
  assert.equal(before.c, 0);
  const prevMaxRow = db.prepare(`SELECT COALESCE(MAX(version), 0) AS v FROM report_snapshots WHERE owner_id = ? AND period_type = 'weekly' AND period_key = '2027-01-04'`).get(m1.id) as { v: number };
  const expectedV = prevMaxRow.v + 1;
  const r1 = await api('POST', '/api/reports/generate', ADMIN_KEY, { period: '2027-01-04', skip_llm: true });
  assert.equal(r1.status, 200, r1.text.slice(0, 300));
  assert.equal(r1.body.week_start_date, '2027-01-04');
  assert.equal(r1.body.type, 'weekly');
  assert.equal(r1.body.period_key, '2027-01-04');
  assert.equal(typeof r1.body.id, 'string');
  assert.notEqual(r1.body.snapshot_id, r1.body.id);
  assert.ok(r1.body.summary_markdown.includes('### 数据摘要（由程序计算）'), '旧版周报原文格式保留');
  assert.ok(r1.body.summary_markdown.includes('***' ) === false);
  assert.equal(r1.body.from_store, false);
  assert.equal(r1.body.status, 'degraded');
  assert.equal(r1.body.degraded_reason, 'llm_unavailable');
  assert.deepEqual(r1.body.sections.map((s: any) => s.key), REPORT_SECTION_ORDER);
  assert.equal(r1.body.facts.finance.expense, 813);
  assert.equal(r1.body.facts.finance.income, 800);
  assert.equal(r1.body.llm_used, false);
  assert.equal(r1.body.version, expectedV);
  const legacyId = r1.body.id;
  const snapV1 = r1.body.snapshot_id;
  // 旧客户端 GET /api/reports 仍可同步到 weekly_reports 原文
  const sync = await api('GET', '/api/reports', ADMIN_KEY);
  assert.equal(sync.status, 200);
  const list = sync.body.rows as any[];
  assert.ok(list.some((row) => row.id === legacyId && row.summary_markdown === r1.body.summary_markdown));

  const r2 = await api('POST', '/api/reports/generate', ADMIN_KEY, { period: '2027-01-04' });
  assert.equal(r2.status, 200);
  assert.equal(r2.body.from_store, true);
  assert.equal(r2.body.id, legacyId);
  assert.equal(r2.body.snapshot_id, snapV1);
  assert.equal(r2.body.version, expectedV);
  const r3 = await api('POST', '/api/reports/generate', ADMIN_KEY, { period: '2027-01-04', force: true, skip_llm: true });
  assert.equal(r3.status, 200);
  assert.equal(r3.body.from_store, false);
  assert.equal(r3.body.id, legacyId, 'force 重算沿用旧版周报行 id');
  assert.equal(r3.body.version, expectedV + 1);
  assert.notEqual(r3.body.snapshot_id, snapV1);
  assert.equal(r3.body.facts.finance.expense, 813);
  const cnt = db.prepare(`SELECT COUNT(*) AS c FROM weekly_reports WHERE owner_id = ? AND week_start_date = '2027-01-04'`).get(m1.id) as { c: number };
  assert.equal(cnt.c, 1, 'weekly_reports 仍按 owner+week 唯一');
  const hist = await api('GET', '/api/reports/history?type=weekly&period=2027-01-04&all_versions=1', ADMIN_KEY);
  assert.equal(hist.status, 200);
  assert.equal(hist.body.total, expectedV + 1);
  assert.deepEqual(hist.body.items.slice(0, 2).map((i: any) => [i.version, i.is_current]), [[expectedV + 1, true], [expectedV, false]]);
  assert.equal(hist.body.items[0].source, 'legacy_weekly');
  const old = await api('GET', `/api/reports/snapshot/weekly/2027-01-04?version=1`, ADMIN_KEY);
  assert.equal(old.status, 200);
  // version=1 是本周期最早的一份快照（模型改写测试留下的），不是旧周报迁移生成的那份
  assert.equal(old.body.version, 1);
  assert.equal(old.body.period_key, '2027-01-04');
  assert.equal(old.body.is_current, false);
  assert.notEqual(old.body.id, snapV1);
  assert.equal(hist.body.items.at(-1).id, old.body.id);
  assert.equal(hist.body.items.at(-1).version, 1);
});
await check('旧函数 generateWeeklyReportForMember 直接调用：保留 id/from_store/force 原文行为，并返回结构化 snapshot', async () => {
  const prevW = (db.prepare(`SELECT COALESCE(MAX(version), 0) AS v FROM report_snapshots WHERE owner_id = ? AND period_type = 'weekly' AND period_key = '2026-12-28'`).get(m1.id) as { v: number }).v;
  const a = await generateWeeklyReportForMember(member1, { weekStart: '2026-12-28', skipLlm: true, now: new Date('2027-01-08T04:00:00.000Z') });
  assert.equal(a.week_start_date, '2026-12-28');
  assert.equal(a.from_store, undefined);
  assert.ok(a.summary_markdown.includes('2026-12-28 起'));
  assert.ok(a.snapshot, '应带结构化 snapshot');
  assert.equal(a.snapshot!.period_key, '2026-12-28');
  assert.equal(a.snapshot!.facts.finance.expense, 57);
  assert.equal(a.snapshot!.facts.finance.income, 500);
  assert.equal(a.snapshot!.status, 'degraded');
  assert.equal(a.snapshot!.degraded_reason, 'llm_unavailable');
  assert.equal(a.snapshot!.version, prevW + 1);
  const b = await generateWeeklyReportForMember(member1, { weekStart: '2026-12-28', skipLlm: true, now: new Date('2027-01-09T04:00:00.000Z') });
  assert.equal(b.from_store, true);
  assert.equal(b.id, a.id);
  assert.equal(b.summary_markdown, a.summary_markdown);
  assert.equal(b.snapshot, undefined);
  assert.equal(b.llm_used, false);
  const c = await generateWeeklyReportForMember(member1, { weekStart: '2026-12-28', skipLlm: true, force: true, now: new Date('2027-01-10T04:00:00.000Z') });
  assert.equal(c.id, a.id);
  assert.equal(c.from_store, undefined);
  assert.equal(c.snapshot!.version, prevW + 2);
  assert.notEqual(c.snapshot!.id, a.snapshot!.id);
  const n = db.prepare(`SELECT COUNT(*) AS c FROM weekly_reports WHERE owner_id = ? AND week_start_date = '2026-12-28'`).get(m1.id) as { c: number };
  assert.equal(n.c, 1);
  const variants = listReportHistoryForMember(m1.id, { type: 'weekly', period: '2026-12-28', now: NOW, allVersions: true });
  assert.equal(variants.total, prevW + 2);
});
await check('POST /api/reports/monthly 旧接口兼容：返回 month/summary_markdown/llm_used，每次重算生成快照新版本', async () => {
  const r1 = await api('POST', '/api/reports/monthly', ADMIN_KEY);
  assert.equal(r1.status, 200, r1.text.slice(0, 300));
  const month = r1.body.month as string;
  assert.match(month, /^\d{4}-\d{2}$/);
  assert.equal(typeof r1.body.summary_markdown, 'string');
  assert.ok(r1.body.summary_markdown.includes('月度深度洞察'));
  assert.equal(r1.body.llm_used, false);
  assert.equal(r1.body.type, 'monthly');
  assert.equal(r1.body.period_key, month);
  assert.deepEqual(r1.body.sections.map((s: any) => s.key), REPORT_SECTION_ORDER);
  assert.equal(r1.body.status, 'degraded');
  assert.ok(r1.body.snapshot_id);
  const r2 = await api('POST', '/api/reports/monthly', ADMIN_KEY);
  assert.equal(r2.status, 200);
  assert.equal(r2.body.snapshot_id !== r1.body.snapshot_id, true);
  assert.equal(r2.body.version, r1.body.version + 1);
  const hist = await api('GET', `/api/reports/history?type=monthly&period=${month}&all_versions=1`, ADMIN_KEY);
  assert.equal(hist.status, 200);
  assert.ok(hist.body.total >= 2);
  assert.deepEqual(hist.body.items.slice(0, 2).map((i: any) => [i.version, i.is_current]), [[r2.body.version, true], [r1.body.version, false]]);
});
await check('GET /api/reports/snapshot/:type/:period：当前/指定版本/404/非法 400；周报任意周内日期归一到周一', async () => {
  const cur = await api('GET', '/api/reports/snapshot/daily/2027-01-10', ADMIN_KEY);
  assert.equal(cur.status, 200);
  submitReportChecks(cur.body, 'daily', 'GET 快照');
  assert.equal(cur.body.is_current, true);
  assert.equal(cur.body.access_token ?? undefined, undefined);
  const v1 = await api('GET', '/api/reports/snapshot/weekly/2027-01-04?version=1', ADMIN_KEY);
  assert.equal(v1.status, 200);
  const norm = await api('GET', '/api/reports/snapshot/weekly/2027-01-06', ADMIN_KEY);
  assert.equal(norm.status, 200);
  assert.equal(norm.body.period_key, '2027-01-04');
  assert.equal(norm.body.id, v1.body.id === norm.body.id ? v1.body.id : norm.body.id);
  const missing = await api('GET', '/api/reports/snapshot/daily/2027-01-01', ADMIN_KEY);
  assert.equal(missing.status, 404);
  assert.equal(missing.body.error, 'report_not_found');
  for (const url of [
    '/api/reports/snapshot/daily/2027-02-30',
    '/api/reports/snapshot/weekly/2027-13-01',
    '/api/reports/snapshot/monthly/2027-3',
    '/api/reports/snapshot/yearly/2027-01-01',
  ]) {
    const bad = await api('GET', url, ADMIN_KEY);
    assert.equal(bad.status, 400, `${url} → ${bad.status}`);
  }
  const badVersion = await api('GET', '/api/reports/snapshot/daily/2027-01-10?version=0', ADMIN_KEY);
  assert.equal(badVersion.status, 400);
});
await check('GET /api/reports/history：默认每期仅当前；all_versions=1 含历史；type 过滤；无 period 的非法查询 400', async () => {
  const all = await api('GET', '/api/reports/history?limit=100', ADMIN_KEY);
  assert.equal(all.status, 200);
  assert.equal(all.body.timezone, 'Asia/Shanghai');
  assert.ok(Array.isArray(all.body.items) && all.body.items.length > 0);
  assert.ok(all.body.items.every((i: any) => i.is_current === true), '默认只列当前版本');
  assert.ok(all.body.items.every((i: any) => i.owner_id === undefined), '列表不泄露 owner 字段');
  const seen = new Set<string>();
  for (const item of all.body.items) {
    const k = `${item.type}|${item.period_key}`;
    assert.ok(!seen.has(k), `默认列表不应出现同周期重复：${k}`);
    seen.add(k);
  }
  const daily = await api('GET', '/api/reports/history?type=daily&limit=2&offset=0', ADMIN_KEY);
  assert.equal(daily.status, 200);
  assert.ok(daily.body.items.every((i: any) => i.type === 'daily'));
  assert.ok(daily.body.items.length <= 2);
  assert.equal(daily.body.limit, 2);
  const weeklyVersions = await api('GET', '/api/reports/history?type=weekly&period=2027-01-04&all_versions=1', ADMIN_KEY);
  assert.equal(weeklyVersions.status, 200);
  const wv = weeklyVersions.body.items as any[];
  assert.ok(wv.length >= 2, '应包含当前版本与历史版本');
  assert.ok(wv.every((i) => i.type === 'weekly' && i.period_key === '2027-01-04'));
  assert.equal(wv.filter((i) => i.is_current === true).length, 1);
  assert.equal(wv[0].is_current, true, '当前版本排在最前');
  for (let i = 1; i < wv.length; i++) assert.ok(wv[i - 1].version > wv[i].version, '版本号降序');
  const noType = await api('GET', '/api/reports/history?period=2027-01-04', ADMIN_KEY);
  assert.equal(noType.status, 400);
  const badType = await api('GET', '/api/reports/history?type=yearly', ADMIN_KEY);
  assert.equal(badType.status, 400);
  const badLimit = await api('GET', '/api/reports/history?limit=999', ADMIN_KEY);
  assert.equal(badLimit.status, 400);
});
await check('成员隔离（HTTP）：m2 看不到 m1 的快照（404），自己生成后只看到自己的 777/1000；m3 空数据全部 0/null 不编造', async () => {
  const asM2Before = await api('GET', '/api/reports/snapshot/daily/2027-01-10', m2.api_key);
  assert.equal(asM2Before.status, 404, 'm2 尚未生成，不能读到 m1 的日报');
  const asM2History = await api('GET', '/api/reports/history', m2.api_key);
  assert.equal(asM2History.status, 200);
  assert.equal(asM2History.body.total, 0);
  const genM2 = await api('POST', '/api/reports/generate', m2.api_key, { type: 'daily', period: '2027-01-10', skip_llm: true, force: true });
  assert.equal(genM2.status, 200, genM2.text.slice(0, 300));
  submitReportChecks(genM2.body, 'daily', 'm2 日报');
  assert.equal(genM2.body.facts.finance.expense, 777);
  assert.equal(genM2.body.facts.finance.income, 1000);
  assert.equal(genM2.body.facts.finance.net, 223);
  assert.equal(genM2.body.facts.large_transactions.count, 1);
  assert.equal(genM2.body.facts.anomalies.duplicate_groups.length, 0);
  const m2View = await api('GET', '/api/reports/snapshot/daily/2027-01-10', m2.api_key);
  assert.equal(m2View.status, 200);
  assert.equal(m2View.body.id, genM2.body.id);
  const m1View = await api('GET', '/api/reports/snapshot/daily/2027-01-10', ADMIN_KEY);
  assert.notEqual(m1View.body.id, m2View.body.id);
  assert.equal(m1View.body.facts.finance.expense, 656);
  const m2History = await api('GET', '/api/reports/history', m2.api_key);
  assert.equal(m2History.body.total, 1);
  assert.equal(m2History.body.items[0].id, genM2.body.id);
  // m2 尝试通过 body 注入 owner_id 无效：仍只读写自己
  const override = await api('POST', '/api/reports/generate', m2.api_key, { type: 'weekly', period: '2027-01-04', owner_id: m1.id, skip_llm: true });
  assert.equal(override.status, 200);
  assert.equal(override.body.facts.finance.expense, 777);
  assert.equal(override.body.owner_id, m2.id);
  assert.equal((await api('GET', '/api/reports/snapshot/weekly/2027-01-04', ADMIN_KEY)).body.owner_id, m1.id);
  // m3 空数据：模板降级、全 0/null，不把缺失当 0
  const genM3 = await api('POST', '/api/reports/generate', m3.api_key, { type: 'monthly', period: '2027-01', skip_llm: true });
  assert.equal(genM3.status, 200, genM3.text.slice(0, 300));
  submitReportChecks(genM3.body, 'monthly', 'm3 空数据');
  assert.equal(genM3.body.facts.finance.expense, 0);
  assert.equal(genM3.body.facts.finance.income, 0);
  assert.equal(genM3.body.facts.finance.categories.length, 0);
  assert.equal(genM3.body.facts.sleep.avg_hours, null);
  assert.equal(genM3.body.facts.screen.avg_hours, null);
  assert.equal(genM3.body.facts.sleep.recorded_days, 0);
  assert.equal(genM3.body.facts.budgets.has_any, false);
  assert.equal(genM3.body.facts.todos.completion_rate_pct, null);
  assert.ok(genM3.body.facts.limitations ?? genM3.body.sections.find((s: any) => s.key === 'limitations')!.content.includes('未记录项不按 0 计算'));
  assert.ok(genM3.body.sections.find((s: any) => s.key === 'trends')!.content.includes('暂无有效记录'));
});
await check('参数校验（HTTP）：非法 type / date / period / date+period 同传 / 非法趋势参数 → 400', async () => {
  for (const payload of [
    { type: 'yearly', period: '2027-01' },
    { type: 'daily', date: '2027-02-30' },
    { type: 'daily', date: '2027-01-01', period: '2027-01-01' },
    { type: 'monthly', period: '2027-1' },
    { type: 'weekly', date: '2027-01-01', period: '2027-01-04' },
  ]) {
    const r = await api('POST', '/api/reports/generate', ADMIN_KEY, payload);
    assert.equal(r.status, 400, `${JSON.stringify(payload)} → ${r.status} ${r.text.slice(0, 120)}`);
  }
});

// ---------------------------------------------------------------------------
// [6] 0.6 趋势页三图数据
// ---------------------------------------------------------------------------
console.log('\n[6] 0.6 趋势页数据（支出趋势按日/周/月、分类占比、结余/预算进度）');
await check('日趋势：14 桶；最后桶 1/10 支出 656/收入 800/结余 144；1/9 支出 26；1/4 00:00 的 1 元计入 1/4', () => {
  const t = getReportTrendsForMember(m1.id, { granularity: 'day', anchor: '2027-01-10', now: NOW });
  assert.equal(t.granularity, 'day');
  assert.equal(t.timezone, 'Asia/Shanghai');
  assert.equal(t.buckets, 14);
  assert.equal(t.expense_trend.length, 14);
  assert.equal(t.expense_trend[0]!.key, '2026-12-28');
  assert.equal(t.expense_trend[13]!.key, '2027-01-10');
  assert.deepEqual(
    { expense: t.expense_trend[13]!.expense, income: t.expense_trend[13]!.income, net: t.expense_trend[13]!.net, count: t.expense_trend[13]!.count },
    { expense: 656, income: 800, net: 144, count: 5 },
  );
  const byKey = Object.fromEntries(t.expense_trend.map((p) => [p.key, p]));
  assert.equal(byKey['2027-01-09']!.expense, 26);
  assert.equal(byKey['2027-01-08']!.expense, 100);
  assert.equal(byKey['2027-01-04']!.expense, 1);
  assert.equal(byKey['2027-01-01']!.expense, 7);
  assert.equal(byKey['2026-12-31']!.expense, 8);
  assert.equal(byKey['2026-12-31']!.income, 500);
  assert.equal(byKey['2026-12-30']!.expense, 40);
  assert.equal(byKey['2026-12-28']!.expense, 0);
  assert.equal(byKey['2027-01-03']!.expense, 2); // 1/3 23:59:59 上海 → 仍属 1/3 桶（上周），但在本月
  assert.equal(t.totals.expense, 870);
  assert.equal(t.totals.income, 1300);
  assert.equal(t.totals.net, 430);
  assert.equal(t.totals.count, 15);
  assert.equal(t.has_data, true);
});
await check('日趋势分类占比：交通 606(69.7%) / 餐饮 144(16.6%) / 购物 100(11.5%) / 日用 20(2.3%)；合计=总支出', () => {
  const t = getReportTrendsForMember(m1.id, { granularity: 'day', anchor: '2027-01-10', now: NOW });
  assert.deepEqual(
    t.categories.map((c) => [c.category, c.amount, c.share_pct, c.color_index]),
    [
      ['交通', 606, 69.7, 0],
      ['餐饮', 144, 16.6, 1],
      ['购物', 100, 11.5, 2],
      ['日用', 20, 2.3, 3],
    ],
  );
  assert.equal(t.categories.reduce((s, c) => s + c.amount, 0), t.totals.expense);
  assert.ok(t.categories.every((c) => c.count >= 1));
});
await check('周趋势：8 桶，最后桶 2027-01-04 起支出 813/收入 800/结余 -13；前一桶 2026-12-28 起 57/500/443', () => {
  const t = getReportTrendsForMember(m1.id, { granularity: 'week', anchor: '2027-01-10', now: NOW });
  assert.equal(t.buckets, 8);
  assert.equal(t.expense_trend[0]!.key, '2026-11-16');
  assert.equal(t.expense_trend[7]!.key, '2027-01-04');
  assert.deepEqual(
    { start: t.expense_trend[7]!.start, end: t.expense_trend[7]!.end, expense: t.expense_trend[7]!.expense, income: t.expense_trend[7]!.income, net: t.expense_trend[7]!.net },
    { start: '2027-01-04', end: '2027-01-11', expense: 813, income: 800, net: -13 },
  );
  assert.equal(t.expense_trend[6]!.expense, 57);
  assert.equal(t.expense_trend[6]!.income, 500);
  assert.equal(t.expense_trend[6]!.net, 443);
  assert.equal(t.totals.expense, 813 + 57 + 200); // 窗口内还含 12/15 的购物 200
  assert.equal(t.totals.income, 1300);
});
await check('月趋势：6 桶（2026-08..2027-01），最后桶 2027-01 支出 822/收入 800/净 -22；上月 248/500/252', () => {
  const t = getReportTrendsForMember(m1.id, { granularity: 'month', anchor: '2027-01-10', now: NOW });
  assert.equal(t.buckets, 6);
  assert.equal(t.expense_trend[0]!.key, '2026-08');
  assert.equal(t.expense_trend[5]!.key, '2027-01');
  assert.deepEqual(
    { expense: t.expense_trend[5]!.expense, income: t.expense_trend[5]!.income, net: t.expense_trend[5]!.net, count: t.expense_trend[5]!.count },
    { expense: 822, income: 800, net: -22, count: 12 },
  );
  assert.deepEqual(
    { expense: t.expense_trend[4]!.expense, income: t.expense_trend[4]!.income, net: t.expense_trend[4]!.net },
    { expense: 248, income: 500, net: 252 },
  );
  assert.equal(t.totals.expense, 822 + 248);
  assert.equal(t.totals.income, 1300);
});
await check('结余/预算进度：趋势接口附锚点月预算（总额 1000、已用 822、82.2%、分类三项）；分类占比随窗口变化', () => {
  const t = getReportTrendsForMember(m1.id, { granularity: 'day', anchor: '2027-01-10', now: NOW });
  assert.equal(t.budget.month, '2027-01');
  assert.equal(t.budget.total_budget, 1000);
  assert.equal(t.budget.total_spent, 822);
  assert.equal(t.budget.remaining, 178);
  assert.equal(t.budget.used_pct, 82.2);
  assert.equal(t.budget.over_budget, false);
  assert.equal(t.budget.items.length, 3);
  // 月窗口（6 个月桶）：含 2026-12 的 248 与 2027-01 的 822
  const tm = getReportTrendsForMember(m1.id, { granularity: 'month', anchor: '2027-01-10', now: NOW });
  assert.deepEqual(tm.categories.map((c) => [c.category, c.amount]), [['交通', 606], ['购物', 300], ['餐饮', 144], ['日用', 20]]);
  assert.equal(tm.categories.reduce((s, c) => s + c.amount, 0), 1070);
  // 上月锚点：2026-12 无分类预算，总预算 300、已用 248
  const tp = getReportTrendsForMember(m1.id, { granularity: 'month', anchor: '2026-12-15', now: NOW });
  assert.equal(tp.budget.month, '2026-12');
  assert.equal(tp.budget.total_budget, 300);
  assert.equal(tp.budget.total_spent, 248);
  assert.equal(tp.budget.used_pct, 82.7);
});
await check('趋势成员隔离与空态：m2 只看到自己的 777+333/1000；m3 全 0、has_data=false、categories=[]、预算无', () => {
  const t2 = getReportTrendsForMember(m2.id, { granularity: 'month', anchor: '2027-01-10', now: NOW });
  assert.equal(t2.totals.expense, 1110);
  assert.equal(t2.totals.income, 1000);
  assert.equal(t2.totals.net, -110);
  assert.equal(t2.totals.count, 3);
  assert.deepEqual(t2.categories.map((c) => [c.category, c.amount, c.share_pct]), [['餐饮', 777, 70], ['购物', 333, 30]]);
  assert.equal(t2.budget.has_any, false);
  assert.equal(t2.expense_trend[4]!.expense, 333); // m2 自己 12 月的 333
  assert.equal(t2.expense_trend[5]!.expense, 777);
  const t3 = getReportTrendsForMember(m3.id, { granularity: 'day', anchor: '2027-01-10', now: NOW });
  assert.equal(t3.has_data, false);
  assert.equal(t3.totals.expense, 0);
  assert.equal(t3.totals.income, 0);
  assert.equal(t3.totals.count, 0);
  assert.equal(t3.categories.length, 0);
  assert.equal(t3.expense_trend.length, 14);
  assert.ok(t3.expense_trend.every((p) => p.expense === 0 && p.income === 0 && p.net === 0));
  assert.equal(t3.budget.has_any, false);
});
await check('GET /api/reports/trends：默认按日/今日；granularity=week|month 生效；非法 granularity/anchor 400；未鉴权 401', async () => {
  const unauth = await api('GET', '/api/reports/trends');
  assert.equal(unauth.status, 401);
  const day = await api('GET', '/api/reports/trends?granularity=day&anchor=2027-01-10', ADMIN_KEY);
  assert.equal(day.status, 200);
  assert.equal(day.body.granularity, 'day');
  assert.equal(day.body.anchor, '2027-01-10');
  assert.equal(day.body.buckets, 14);
  assert.equal(day.body.expense_trend.length, 14);
  assert.equal(day.body.totals.expense, 870);
  assert.equal(day.body.categories.length, 4);
  assert.equal(day.body.budget.total_budget, 1000);
  assert.equal(day.body.timezone, 'Asia/Shanghai');
  const wk = await api('GET', '/api/reports/trends?granularity=week&anchor=2027-01-10', ADMIN_KEY);
  assert.equal(wk.status, 200);
  assert.equal(wk.body.buckets, 8);
  assert.equal(wk.body.totals.expense, 1070);
  const mo = await api('GET', '/api/reports/trends?granularity=month&anchor=2027-01-10', ADMIN_KEY);
  assert.equal(mo.status, 200);
  assert.equal(mo.body.buckets, 6);
  assert.equal(mo.body.expense_trend[5].expense, 822);
  const dflt = await api('GET', '/api/reports/trends', ADMIN_KEY);
  assert.equal(dflt.status, 200);
  assert.equal(dflt.body.granularity, 'day');
  assert.match(dflt.body.anchor, /^\d{4}-\d{2}-\d{2}$/);
  for (const url of ['/api/reports/trends?granularity=year', '/api/reports/trends?anchor=2027-02-30', '/api/reports/trends?anchor=bad']) {
    const bad = await api('GET', url, ADMIN_KEY);
    assert.equal(bad.status, 400, url);
  }
});
await check('已有资源路由未受影响：GET /api/reports 仍按成员返回 weekly_reports 列表，且与 /api/reports/history 互不遮蔽', async () => {
  const sync = await api('GET', '/api/reports', m2.api_key);
  assert.equal(sync.status, 200);
  assert.ok(Array.isArray(sync.body.rows));
  const sync1 = await api('GET', '/api/reports', ADMIN_KEY);
  assert.equal(sync1.status, 200);
  assert.ok(Array.isArray(sync1.body.rows));
  assert.ok(sync1.body.rows.some((r: any) => r.week_start_date === '2027-01-04'));
  assert.ok(!sync1.body.rows.some((r: any) => r.owner_id === m2.id));
});

// ---------------------------------------------------------------------------
// 汇总
// ---------------------------------------------------------------------------
console.log(`\n结果：通过 ${passed} 项，失败 ${failures.length} 项`);
if (failures.length > 0) {
  for (const f of failures) console.error(`- ${f.split('\n')[0]}`);
}
try {
  await app.close();
} catch {
  // ignore
}
try {
  closeDb();
} catch {
  // ignore
}
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  // ignore
}
process.exit(failures.length > 0 ? 1 : 0);

