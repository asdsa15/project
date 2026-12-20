/**
 * 账期/时间窗离线自检（不联网、不依赖真实数据库、固定时钟）：
 *   npx tsx scripts/check-period.mts
 * 覆盖：北京时间 3/1 00:15 归 3 月、跨月/跨年周、左闭右开边界、0 基期「新增」、
 *       数据缺失日期标注、完成数按 completed_at 归属、历史周报不随新交易变化、规则 30 天窗口。
 */
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const tempDir = mkdtempSync(join(tmpdir(), 'lifeos-period-'));
process.env.DB_PATH = join(tempDir, 'test.db');
process.env.LLM_API_KEY = '';
process.env.LLM_BASE_URL = '';
process.env.LLM_MODEL = '';
process.env.SHARED_WEBHOOK_URL = '';

const period = await import('../src/lib/period.js');
const { describeChange, completionRatePct, generateWeeklyReportForMember, generateMonthlyInsightForMember } = await import(
  '../src/lib/weekly-report.js'
);
const { getDb, closeDb } = await import('../src/db/index.js');
const { runAutomationRules } = await import('../src/lib/rules.js');
const { todayCnDate } = await import('../src/lib/briefing.js');

let passed = 0;
let failed = 0;
function check(name: string, fn: () => void | Promise<void>): void {
  // 同步执行；异步用例单独 await
  try {
    const r = fn();
    if (r instanceof Promise) throw new Error('use checkAsync');
    passed += 1;
    console.log(`  ok   ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`  FAIL ${name}\n       ${(err as Error).message.split('\n').join('\n       ')}`);
  }
}
async function checkAsync(name: string, fn: () => Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
    console.log(`  ok   ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`  FAIL ${name}\n       ${(err as Error).message.split('\n').join('\n       ')}`);
  }
}

// ---------------------------------------------------------------------------
console.log('\n[1] period.ts 区间工具');
// ---------------------------------------------------------------------------
const MAR = period.shanghaiMonthRangeUtc('2027-03');
check('2027-03 月初/下月初（UTC）为 2027-02-28T16:00Z 与 2027-03-31T16:00Z', () => {
  assert.deepEqual(MAR, ['2027-02-28T16:00:00.000Z', '2027-03-31T16:00:00.000Z']);
});
check('北京时间 2027-03-01 00:15（=2027-02-28T16:15Z）归入 2027-03', () => {
  const beijing0301 = new Date('2027-03-01T00:15:00+08:00').toISOString();
  assert.equal(beijing0301, '2027-02-28T16:15:00.000Z');
  assert.equal(period.inUtcRange(beijing0301, MAR), true);
  assert.equal(period.inUtcRange('2027-02-28T16:15:00Z', MAR), true, '无毫秒 Z 字符串也应命中');
  assert.equal(period.inUtcRange('2027-02-28T15:59:59.999Z', MAR), false, '北京时间 2/28 23:59:59.999 属 2 月');
});
check('左闭右开边界：start 含、end 不含、end-1ms 含', () => {
  assert.equal(period.inUtcRange('2027-02-28T16:00:00.000Z', MAR), true, 'start 含');
  assert.equal(period.inUtcRange('2027-02-28T16:00:00Z', MAR), true, 'start 无毫秒含');
  assert.equal(period.inUtcRange('2027-03-31T16:00:00.000Z', MAR), false, 'end 不含（北京时间 4/1 00:00）');
  assert.equal(period.inUtcRange('2027-03-31T16:00:00Z', MAR), false, 'end 无毫秒不含');
  assert.equal(period.inUtcRange('2027-03-31T15:59:59.999Z', MAR), true, 'end-1ms 含');
});
check('跨年 12 月：2026-12 → [2026-11-30T16:00Z, 2026-12-31T16:00Z)', () => {
  assert.deepEqual(period.shanghaiMonthRangeUtc('2026-12'), ['2026-11-30T16:00:00.000Z', '2026-12-31T16:00:00.000Z']);
  assert.equal(period.previousMonth('2027-01'), '2026-12');
  assert.equal(period.previousMonth('2027-03'), '2027-02');
});
check('闰年 2 月：2028-02 → 下月初 2028-02-29T16:00Z', () => {
  assert.deepEqual(period.shanghaiMonthRangeUtc('2028-02'), ['2028-01-31T16:00:00.000Z', '2028-02-29T16:00:00.000Z']);
});
check('自然日：2027-03-01 → [2027-02-28T16:00Z, 2027-03-01T16:00Z)', () => {
  assert.deepEqual(period.shanghaiDayRangeUtc('2027-03-01'), ['2027-02-28T16:00:00.000Z', '2027-03-01T16:00:00.000Z']);
});
check('跨年周：2026-12-30（周三）→ 周一 2026-12-28，至 2027-01-04 00:00 北京', () => {
  assert.equal(period.shanghaiWeekStartYmd('2026-12-30'), '2026-12-28');
  const W = period.shanghaiWeekRangeUtc('2026-12-30');
  assert.deepEqual(W, ['2026-12-27T16:00:00.000Z', '2027-01-03T16:00:00.000Z']);
  assert.equal(period.inUtcRange('2026-12-27T16:00:00.000Z', W), true, '周一 00:00 含');
  assert.equal(period.inUtcRange('2026-12-27T15:59:59.999Z', W), false, '周日 23:59:59.999 不含');
  assert.equal(period.inUtcRange('2027-01-03T15:59:59.999Z', W), true, '周日 23:59:59.999（北京）含');
  assert.equal(period.inUtcRange('2027-01-03T16:00:00.000Z', W), false, '下周一 00:00 不含');
});
check('跨月周：2027-03-31（周三）→ [2027-03-28T16:00Z, 2027-04-04T16:00Z)', () => {
  assert.deepEqual(period.shanghaiWeekRangeUtc('2027-03-31'), ['2027-03-28T16:00:00.000Z', '2027-04-04T16:00:00.000Z']);
});
check('Date 锚点：2027-02-28T16:15Z（北京 3/1 周一 00:15）归 3/1 起的那一周', () => {
  const W = period.shanghaiWeekRangeUtc(new Date('2027-02-28T16:15:00.000Z'));
  assert.deepEqual(W, ['2027-02-28T16:00:00.000Z', '2027-03-07T16:00:00.000Z']);
  assert.equal(period.shanghaiWeekStartYmd(new Date('2027-02-28T16:15:00.000Z')), '2027-03-01');
});
check('周日 23:59 北京仍属当周，周一 00:00 北京进入新周', () => {
  assert.equal(period.shanghaiWeekStartYmd('2027-03-07'), '2027-03-01');
  assert.equal(period.shanghaiWeekStartYmd('2027-03-08'), '2027-03-08');
  assert.deepEqual(period.previousWeekRangeUtc('2027-03-08'), ['2027-02-28T16:00:00.000Z', '2027-03-07T16:00:00.000Z']);
});
check('非法输入抛 RangeError；todayCnDate 与 shanghaiYmd 一致', () => {
  assert.throws(() => period.shanghaiMonthRangeUtc('2027-13'), RangeError);
  assert.throws(() => period.shanghaiMonthRangeUtc('2027-3'), RangeError);
  assert.throws(() => period.shanghaiDayRangeUtc('2027-02-30'), RangeError);
  const fixed = new Date('2027-02-28T16:15:00.000Z');
  assert.equal(period.shanghaiYmd(fixed), '2027-03-01');
  assert.equal(todayCnDate(fixed), '2027-03-01');
});

// ---------------------------------------------------------------------------
console.log('\n[2] 金额环比与完成率纯函数');
// ---------------------------------------------------------------------------
check('0 基期显示「新增」；两期均 0 显示持平', () => {
  const c = describeChange(150, 0);
  assert.equal(c.label, '新增');
  assert.equal(c.ratioPct, null);
  assert.equal(c.delta, 150);
  assert.equal(describeChange(0, 0).label, '持平（两期均为 0）');
  assert.equal(describeChange(0, 0).ratioPct, null);
});
check('非 0 基期按 (本期-上期)/上期 计算并保留 1 位小数', () => {
  assert.equal(describeChange(150, 120).label, '+25.0%');
  assert.equal(describeChange(90, 120).label, '-25.0%');
  assert.equal(describeChange(0, 120).label, '-100.0%');
  assert.equal(describeChange(0.1 + 0.2, 0.3).delta, 0, '浮点尾差归零到分');
});
check('完成率：新建为 0 → null（暂无），否则 done/created', () => {
  assert.equal(completionRatePct(1, 0), null);
  assert.equal(completionRatePct(3, 4), 75);
  assert.equal(completionRatePct(0, 2), 0);
});

// ---------------------------------------------------------------------------
console.log('\n[3] 数据库集成（临时 DB，固定时钟）');
// ---------------------------------------------------------------------------
const db = getDb();
const schemaHasCompletedAt = (db.prepare(`PRAGMA table_info(todos)`).all() as Array<{ name: string }>).some(
  (c) => c.name === 'completed_at',
);
console.log(`  info todos.completed_at 在 schema.sql 中${schemaHasCompletedAt ? '已存在' : '不存在（走 updated_at 降级分支）'}`);

const MEMBER = { id: 'm-period-test', name: '周期测试', role: 'member' as const };
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
).run(
  MEMBER.id,
  MEMBER.name,
  'period-test-hash',
  MEMBER.role,
  '2027-01-01T00:00:00.000Z',
  '2027-01-01T00:00:00.000Z',
  '2027-01-01T00:00:00.000Z',
);

const insTx = db.prepare(
  `INSERT INTO transactions (id, owner_id, amount, type, category, confirm_status, occurred_at, created_at, updated_at, deleted_at)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
);
const tx = (id: string, amount: number, type: 'expense' | 'income', category: string, occurredAt: string, extra: { status?: string; deletedAt?: string | null } = {}) =>
  insTx.run(id, MEMBER.id, amount, type, category, extra.status ?? 'confirmed', occurredAt, '2027-01-01T00:00:00.000Z', '2027-01-01T00:00:00.000Z', extra.deletedAt ?? null);

// 2027-03 账期（北京时间）
tx('mar-1', 100, 'expense', '餐饮', '2027-02-28T16:15:00.000Z'); // 北京 3/1 00:15 → 3 月
tx('feb-1', 50, 'expense', '餐饮', '2027-02-28T15:59:00.000Z'); // 北京 2/28 23:59 → 2 月
tx('mar-2', 20, 'expense', '交通', '2027-03-31T15:59:59.999Z'); // 北京 3/31 23:59:59.999 → 3 月
tx('apr-1', 999, 'expense', '交通', '2027-03-31T16:00:00.000Z'); // 北京 4/1 00:00 → 4 月，排除
tx('mar-income', 1000, 'income', '工资', '2027-03-10T02:00:00.000Z');
tx('mar-pending', 7, 'expense', '餐饮', '2027-03-15T02:00:00.000Z', { status: 'pending' });
tx('mar-deleted', 8, 'expense', '餐饮', '2027-03-15T02:00:00.000Z', { deletedAt: '2027-03-16T00:00:00.000Z' });

const insMetric = db.prepare(
  `INSERT INTO daily_metrics (owner_id, metric_date, sleep_duration_min, screen_time_min, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)`,
);
insMetric.run(MEMBER.id, '2027-03-01', 420, 120, '2027-03-02T00:00:00.000Z', '2027-03-02T00:00:00.000Z');
insMetric.run(MEMBER.id, '2027-02-28', 999, 999, '2027-03-01T00:00:00.000Z', '2027-03-01T00:00:00.000Z'); // 2 月，排除

const insBudget = db.prepare(
  `INSERT INTO budgets (id, owner_id, month, category, amount, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)`,
);
const budget = (id: string, month: string, category: string, amount: number) =>
  insBudget.run(id, MEMBER.id, month, category, amount, '2027-01-01T00:00:00.000Z', '2027-01-01T00:00:00.000Z');
budget('b-mar-food', '2027-03', '餐饮', 100);
budget('b-mar-traffic', '2027-03', '交通', 10);
budget('b-mar-total', '2027-03', '总预算', 200);
budget('b-feb-food', '2027-02', '餐饮', 1); // 2 月预算，不应混入

const insTodo = db.prepare(
  `INSERT INTO todos (id, owner_id, title, is_completed, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)`,
);
insTodo.run('todo-mar-done', MEMBER.id, '三月完成（四月又被编辑）', 1, '2027-03-05T02:00:00.000Z', '2027-04-05T02:00:00.000Z');
insTodo.run('todo-apr-done', MEMBER.id, '四月完成', 1, '2027-03-06T02:00:00.000Z', '2027-03-30T02:00:00.000Z');
insTodo.run('todo-mar-open', MEMBER.id, '三月未完成', 0, '2027-03-07T02:00:00.000Z', '2027-03-08T02:00:00.000Z');

const FIXED_NOW = new Date('2027-04-02T04:00:00.000Z'); // 北京时间 2027-04-02 12:00

await checkAsync('月度洞察：3 月交易只含 [2027-02-28T16:00Z, 2027-03-31T16:00Z)，金额与环比由代码计算', async () => {
  const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-03', skipLlm: true, now: FIXED_NOW });
  const md = r.summary_markdown;
  assert.deepEqual(r.window_utc, ['2027-02-28T16:00:00.000Z', '2027-03-31T16:00:00.000Z']);
  assert.ok(md.includes('本月个人支出 **¥120.00**'), '支出应为 100+20=120（排除 2 月 50、4 月 999、pending、deleted）');
  assert.ok(md.includes('较上月+140.0%（上期 ¥50.00，增加 ¥70.00）'), '支出环比：120 vs 50 → +140.0%');
  assert.ok(md.includes('收入 **¥1000.00**，较上月新增（上期 ¥0.00）'), '收入上期为 0 → 新增');
  assert.ok(md.includes('结余 **¥880.00**（上月 ¥-50.00，由负转正）'), '结余 = 1000-120，上期为负不计算百分比');
  assert.ok(md.includes('餐饮 ¥100.00（83.3%）、交通 ¥20.00（16.7%）'), '分类占比由代码算');
  assert.ok(!md.includes('999') && !md.includes('¥58.00'), '不得混入 3 月区间之外的交易');
});
await checkAsync('月度洞察：预算执行（超支/正常/总预算不重复累加）', async () => {
  const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-03', skipLlm: true, now: FIXED_NOW });
  const md = r.summary_markdown;
  assert.ok(md.includes('餐饮：预算 ¥100.00，已用 ¥100.00，剩余 ¥0.00，使用率 100.0%，已用尽'), '恰好用满算已用尽，不算超支');
  assert.ok(md.includes('交通：预算 ¥10.00，已用 ¥20.00，剩余 ¥-10.00，使用率 200.0%，超支'), '超支');
  assert.ok(md.includes('总预算：预算 ¥200.00，已用 ¥120.00，剩余 ¥80.00，使用率 60.0%，正常'), '总预算按总支出，不再叠加分类');
  assert.ok(!md.includes('¥1.00'), '2 月预算不得混入');
});
await checkAsync('月度洞察：作息按 [月初, 下月初) 自然日，缺失日期逐一列出，未记录不按 0 计', async () => {
  const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-03', skipLlm: true, now: FIXED_NOW });
  const md = r.summary_markdown;
  assert.ok(md.includes('已过去 31 天中打卡 1 天'), '3 月 31 天只记录 1 天');
  assert.ok(md.includes('缺失日期：2027-03-02、2027-03-03'), '缺失日期应列出');
  assert.ok(md.includes('共 30 天，未记录的日子不按 0 计入平均'), '2 月记录（999 分钟）不得计入');
  assert.ok(md.includes('平均睡眠 7.0 小时（1 天有数据）'), '仅按有数据的 1 天求平均');
  assert.ok(md.includes('平均屏幕 2.0 小时（1 天有数据）'));
});

if (!schemaHasCompletedAt) {
  await checkAsync('完成数降级：schema 无 completed_at 时退回 updated_at 并在报告标注需补列', async () => {
    const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-03', skipLlm: true, now: FIXED_NOW });
    const md = r.summary_markdown;
    assert.ok(md.includes('本月新建待办 3 条，已完成 **1** 条'), '降级时按 updated_at：3/30 被编辑的 todo-apr-done 被误计为 3 月完成');
    assert.ok(md.includes('缺少 completed_at 列，需同步层补列'), '必须明示完成时间不准确');
  });
  // 之后模拟同步层迁移补列
  db.exec(`ALTER TABLE todos ADD COLUMN completed_at TEXT`);
}
// 无论 schema 是否自带 completed_at，都要写入真实的完成时间（schema 带列时上面的 if 不执行）
db.prepare(`UPDATE todos SET completed_at = ? WHERE id = ?`).run('2027-03-20T03:00:00.000Z', 'todo-mar-done'); // 3 月完成、4 月编辑
db.prepare(`UPDATE todos SET completed_at = ? WHERE id = ?`).run('2027-04-02T03:00:00.000Z', 'todo-apr-done'); // 4 月完成、3 月更新
db.prepare(`UPDATE todos SET completed_at = NULL WHERE id = ?`).run('todo-mar-open');
await checkAsync('完成数按 completed_at 归属：4 月编辑不计入 3 月，3 月完成 4 月编辑仍计入 3 月', async () => {
  const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-03', skipLlm: true, now: FIXED_NOW });
  const md = r.summary_markdown;
  assert.ok(md.includes('本月新建待办 3 条，已完成 **1** 条'), '改用 completed_at 后计入的是 3 月完成的 todo-mar-done，而非 3 月被编辑的 todo-apr-done');
  assert.ok(md.includes('完成数按 completed_at 归属本月'), '使用 completed_at 时注明口径');
  assert.ok(md.includes('完成率（本月完成 ÷ 本月新建）**33.3%**'), '1/3 = 33.3%');
  assert.ok(!md.includes('需同步层补列'), '已有 completed_at 列不再提示补列');
});

// ---- 周报：跨年周 + 历史快照不变 ----
// 历史周：2026-12-28（周一）~ 2027-01-04（周一），UTC [2026-12-27T16:00Z, 2027-01-03T16:00Z)
tx('hist-in-1', 88, 'expense', '餐饮', '2026-12-31T16:30:00.000Z'); // 北京 2027-01-01 00:30 → 在周内
tx('hist-before', 11, 'expense', '餐饮', '2026-12-20T15:59:59.999Z'); // 再上一周周日 23:59:59.999 北京 → 上周与本週均不在
tx('hist-start', 12, 'expense', '餐饮', '2026-12-27T16:00:00.000Z'); // 周一 00:00 北京（左闭）→ 在周内
tx('hist-after', 22, 'expense', '餐饮', '2027-01-03T16:00:00.000Z'); // 下周一 00:00 北京 → 不在
insTodo.run('todo-hist-done', MEMBER.id, '历史周完成（上周创建、4 天后被编辑）', 1, '2026-12-22T02:00:00.000Z', '2027-01-05T02:00:00.000Z'); // completed_at 稍后设
db.prepare(`UPDATE todos SET completed_at = ?, updated_at = ? WHERE id = ?`).run('2026-12-31T10:00:00.000Z', '2027-01-05T02:00:00.000Z', 'todo-hist-done');
insTodo.run('todo-hist-created', MEMBER.id, '历史周新建未完成', 0, '2026-12-29T03:00:00.000Z', '2026-12-29T03:00:00.000Z');
insTodo.run('todo-thisweek-done', MEMBER.id, '本周完成', 1, '2027-01-04T02:00:00.000Z', '2027-01-04T02:00:00.000Z');
db.prepare(`UPDATE todos SET completed_at = ? WHERE id = ?`).run('2027-01-04T02:00:00.000Z', 'todo-thisweek-done');
insMetric.run(MEMBER.id, '2026-12-31', 450, 180, '2027-01-01T00:00:00.000Z', '2027-01-01T00:00:00.000Z');
insMetric.run(MEMBER.id, '2027-01-01', null, null, '2027-01-02T00:00:00.000Z', '2027-01-02T00:00:00.000Z'); // 记录在案但无睡眠/屏幕值

const HIST_WEEK_NOW = new Date('2027-01-06T04:00:00.000Z'); // 北京时间 2027-01-06（周三）
let histMarkdown = '';
let histId = '';

await checkAsync('周报：跨年周 [2026-12-27T16:00Z, 2027-01-03T16:00Z)，左闭右开、上周为 0 → 新增', async () => {
  const r = await generateWeeklyReportForMember(MEMBER, { weekStart: '2026-12-30', skipLlm: true, now: HIST_WEEK_NOW });
  histMarkdown = r.summary_markdown;
  histId = r.id;
  assert.deepEqual(r.window_utc, ['2026-12-27T16:00:00.000Z', '2027-01-03T16:00:00.000Z']);
  assert.equal(r.from_store, undefined);
  assert.ok(histMarkdown.includes('2026-12-28 00:00 至 2027-01-04 00:00（北京时间，左闭右开）'), '锚点周三归到当年最后一周的周一');
  assert.ok(histMarkdown.includes('本周支出 **¥100.00**，较上周新增（上期 ¥0.00）'), '含左边界 12 + 周内 88 = 100；上周为 0 → 新增');
  assert.ok(!histMarkdown.includes('¥11.00') && !histMarkdown.includes('¥22.00'), '边界外交易不得计入');
  assert.ok(histMarkdown.includes('本周收入 **¥0.00**，较上周持平（两期均为 0）'), '两期均 0 → 持平');
  assert.ok(histMarkdown.includes('本周结余 **¥-100.00**（上周 ¥0.00；由 0 转负）'), '负结余相对 0 基期不计算百分比');
  assert.ok(histMarkdown.includes('餐饮 ¥100.00（100.0%）'));
});
await checkAsync('周报：完成数按 completed_at（4 天后被编辑仍归历史周，本周完成的待办不计入）', async () => {
  assert.ok(histMarkdown.includes('本周完成待办 **1** 条，新建 1 条，有更新 1 条'), '完成 1（completed_at 在周内，尽管 updated_at 落在下一周）、新建 1、updated 在周内 1');
  assert.ok(histMarkdown.includes('完成率（本周完成 ÷ 本周新建）**100.0%**'));
  assert.ok(histMarkdown.includes('完成数按 completed_at 归属本周'));
});
await checkAsync('周报：作息缺失日期标注，未记录不按 0 计入平均', async () => {
  assert.ok(
    histMarkdown.includes('已过去 7 天中记录 2 天，缺失日期：2026-12-28、2026-12-29、2026-12-30、2027-01-02、2027-01-03（共 5 天'),
    '12-31 有记录不应列为缺失；1/1 有行但无睡眠值仍算已记录',
  );
  assert.ok(histMarkdown.includes('平均睡眠：7.5 小时（1 天有数据）'), '仅 12-31 有睡眠 450 分钟 → 7.5h');
  assert.ok(histMarkdown.includes('平均屏幕：3.0 小时（1 天有数据）'));
});

// 历史周报落库后：追加本周交易、甚至回填历史周交易，默认再次生成必须返回原快照
const storedBefore = (db.prepare(`SELECT summary_markdown, updated_at FROM weekly_reports WHERE id = ?`).get(histId)) as {
  summary_markdown: string;
  updated_at: string;
};
tx('thisweek-new', 500, 'expense', '购物', '2027-01-04T03:00:00.000Z'); // 本周新增交易
tx('hist-backfill', 1000, 'expense', '购物', '2026-12-30T03:00:00.000Z'); // 事后回填历史周交易
await checkAsync('历史周报不变：回看上周并追加本周交易/回填，默认再次生成返回落库原文且不重写', async () => {
  const r = await generateWeeklyReportForMember(MEMBER, { weekStart: '2026-12-28', skipLlm: true, now: new Date('2027-01-08T04:00:00.000Z') });
  assert.equal(r.from_store, true, '应直接返回历史快照');
  assert.equal(r.id, histId);
  assert.equal(r.summary_markdown, storedBefore.summary_markdown, '内容与落库原文逐字一致');
  assert.ok(r.summary_markdown.includes('本周支出 **¥100.00**'));
  assert.ok(!r.summary_markdown.includes('¥500.00') && !r.summary_markdown.includes('¥1100.00'));
  const after = db.prepare(`SELECT summary_markdown, updated_at FROM weekly_reports WHERE id = ?`).get(histId) as {
    summary_markdown: string;
    updated_at: string;
  };
  assert.equal(after.summary_markdown, storedBefore.summary_markdown, '库内原文未被改写');
  assert.equal(after.updated_at, storedBefore.updated_at, '未发生 UPDATE');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM weekly_reports WHERE owner_id = ? AND week_start_date = ?`).get(MEMBER.id, '2026-12-28') as { c: number }).c, 1, '不产生重复行');
});
await checkAsync('显式 force 重算仍按周区间：只纳入该周交易，不吸收本周新增 500', async () => {
  const r = await generateWeeklyReportForMember(MEMBER, { weekStart: '2026-12-28', skipLlm: true, force: true, now: new Date('2027-01-08T04:00:00.000Z') });
  assert.equal(r.from_store, undefined);
  assert.equal(r.id, histId, '同周复用同一行 id（唯一键）');
  assert.ok(r.summary_markdown.includes('本周支出 **¥1100.00**'), '12 + 88 + 事后回填 1000');
  assert.ok(!r.summary_markdown.includes('¥500.00'), '本周（1/4 起）新增的 500 不得进入 12/28 周');
  assert.ok(r.summary_markdown.includes('已过去 7 天中记录 2 天'), '历史周缺失日期按整周 7 天判断，不受当前日期影响');
  const n = db.prepare(`SELECT COUNT(*) AS c FROM weekly_reports WHERE owner_id = ? AND week_start_date = ?`).get(MEMBER.id, '2026-12-28') as { c: number };
  assert.equal(n.c, 1);
});
await checkAsync('本周周报：左边界 1/4 00:00 北京的 22 归本周、新交易 500 计入，上周 1100 作为环比基期', async () => {
  const r = await generateWeeklyReportForMember(MEMBER, { weekStart: '2027-01-04', skipLlm: true, now: new Date('2027-01-08T04:00:00.000Z') });
  const md = r.summary_markdown;
  assert.deepEqual(r.window_utc, ['2027-01-03T16:00:00.000Z', '2027-01-10T16:00:00.000Z']);
  assert.ok(
    md.includes('本周支出 **¥522.00**，较上周-52.5%（上期 ¥1100.00，减少 ¥578.00）'),
    `本周 = 500 + 左边界 22 = 522，上周 1100，比例由代码计算；实际：${md.match(/本周支出[^\n]*/)?.[0]}`,
  );
  assert.ok(md.includes('本周完成待办 **1** 条，新建 1 条'), '本周完成的 todo-thisweek-done 计入');
});
await checkAsync('当前月缺失日期只统计已过去的日子（今天不列缺失）', async () => {
  const r = await generateMonthlyInsightForMember(MEMBER, { month: '2027-04', skipLlm: true, now: new Date('2027-04-02T04:00:00.000Z') });
  assert.ok(r.summary_markdown.includes('已过去 2 天中打卡 0 天，缺失日期：2027-04-01、2027-04-02'), '4/1、4/2 已过去；4/3 及以后不列缺失');
  assert.ok(r.summary_markdown.includes('平均睡眠 暂无有效记录'), '无记录不写 0.0 小时');
  assert.ok(r.summary_markdown.includes('本月个人支出 **¥999.00**'), '4 月交易 999 计入 4 月');
});
await checkAsync('非法月份被拒绝', async () => {
  await assert.rejects(() => generateMonthlyInsightForMember(MEMBER, { month: '2027-3', skipLlm: true }), RangeError);
});

// ---- rules.ts：近 30 天窗口左闭右开 ----
console.log('\n[4] rules.ts 时间窗');
db.prepare(`INSERT INTO goals (id, owner_id, title, goal_type, target_value, current_value, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`).run(
  'goal-sleep', MEMBER.id, '睡眠达标', 'sleep', 10, 0, '2027-01-01T00:00:00.000Z', '2027-01-01T00:00:00.000Z',
);
db.prepare(`INSERT INTO goals (id, owner_id, title, goal_type, target_value, current_value, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`).run(
  'goal-screen', MEMBER.id, '屏幕达标', 'screen', 10, 0, '2027-01-01T00:00:00.000Z', '2027-01-01T00:00:00.000Z',
);
// 以 2027-03-01 为“今天”：窗口应为 [2027-01-31, 2027-03-02)
insMetric.run(MEMBER.id, '2027-01-31', 500, 100, '2027-02-01T00:00:00.000Z', '2027-02-01T00:00:00.000Z'); // 第 30 天，含
insMetric.run(MEMBER.id, '2027-01-30', 500, 100, '2027-01-30T00:00:00.000Z', '2027-01-30T00:00:00.000Z'); // date-30，不含
insMetric.run(MEMBER.id, '2027-02-25', 500, 100, '2027-02-25T00:00:00.000Z', '2027-02-25T00:00:00.000Z'); // 窗口内
insMetric.run(MEMBER.id, '2027-03-02', 500, 100, '2027-03-02T00:00:00.000Z', '2027-03-02T00:00:00.000Z'); // 未来，不含
check('rules.ts 睡眠/屏幕 30 天窗口为 [date-29, date+1)，排除 date-30 与未来日期', () => {
  const res = runAutomationRules('2027-03-01');
  const sleep = db.prepare(`SELECT current_value FROM goals WHERE id = 'goal-sleep'`).get() as { current_value: number };
  const screen = db.prepare(`SELECT current_value FROM goals WHERE id = 'goal-screen'`).get() as { current_value: number };
  // 窗口 [2027-01-31, 2027-03-02) 内：01-31(500/100)、02-25(500/100)、02-28(999/999)、03-01(420/120)
  assert.equal(sleep.current_value, 4, '排除 01-30（date-30）与 03-02（未来）');
  assert.equal(screen.current_value, 3, '02-28 屏幕 999 分钟不达标，03-01 屏幕 120 分钟达标');
  assert.ok(res.goalsUpdated >= 2);
});

// ---------------------------------------------------------------------------
closeDb();
try {
  rmSync(tempDir, { recursive: true, force: true });
} catch {
  /* 临时目录清理失败不影响结果 */
}

console.log(`\n结果：通过 ${passed} 项，失败 ${failed} 项`);
if (failed > 0) process.exit(1);
