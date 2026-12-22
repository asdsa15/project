/**
 * LifeOS v1.6 大件资产折旧方法 + 保修/到期提醒 · 离线验收脚本
 *
 * 运行：npx tsx scripts/check-asset-insights.mts
 * 只使用临时目录里的 SQLite（不触碰真实 data/lifeos.db），不联网；固定 today 参数，结果确定。
 *
 * 覆盖：
 *  1. 直线法：月度计划、累计/账面净值/本月折旧、购入当月、未来购入、到期日边界、分位尾差、确定性
 *  2. 双倍余额递减：按月率 2/寿命、剩余可折旧额封顶、切换直线摊销、精准手算样例、期末到残值
 *  3. 年数总和：3:2:1 年权重、不足整年（18/6/1 个月）、尾差、期末到残值
 *  4. 残值与非法输入边界：负残值/残值>原价/残值=原价、零/负/非数寿命、负/非数价格、非法日期、非法方法
 *  5. 时区日界：Date 形式的 today 按北京时间（UTC+8）取日
 *  6. 保修状态：none/ok/upcoming/expired、剩余天数/逾期天数、remind_days 默认/0/负/字符串/小数、跨年/闰年边界
 *  7. 旧库迁移：DROP 新列模拟旧表 → migrateExtraColumns 幂等补列 → 旧行回填默认值且旧字段不变
 *  8. 资源层：PUT /api/assets 写入新字段、枚举校验拒绝非法方法、缺省字段走默认值
 *  9. 路由 GET /api/asset-insights：鉴权 401、today 校验 400、共享可见性（第二成员）、软删排除、汇总与提醒排序
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-asset-insights-'));
process.env['DB_PATH'] = join(tmpDir, 'asset-insights.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-asset-insights-check-0123456789abcdef';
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
const { getDb, closeDb, migrateExtraColumns } = await import('../src/db/index.js');
const ai = await import('../src/lib/asset-insights.js');
const { findResource } = await import('../src/lib/resources.js');

type Json = Record<string, any>;

// ---- 迷你测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed += 1;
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
const round2 = ai.round2;

/** 金额必须落在「分」上（容忍浮点表示误差），且不是 NaN/Infinity。 */
function expectCents(n: unknown, label: string): void {
  assert.equal(typeof n, 'number', `${label}: 应为数字`);
  assert.ok(Number.isFinite(n as number), `${label}: 应为有限数`);
  const scaled = (n as number) * 100;
  assert.ok(Math.abs(scaled - Math.round(scaled)) < 1e-6, `${label}: ${n} 不是分位金额`);
}

/** 检查月度计划不变量：长度、非负、逐月不增、不低于残值、累计一致、期末到残值、总额一致。 */
function assertScheduleInvariants(r: ai.DepreciationResult, label: string): void {
  assert.equal(r.schedule.length, r.useful_life_months, `${label}: 计划长度应等于寿命月数`);
  let acc = 0;
  let prevClosing = r.purchase_price;
  for (let i = 0; i < r.schedule.length; i += 1) {
    const m = r.schedule[i]!;
    assert.equal(m.month, i + 1, `${label}: month 序号`);
    assert.ok(m.depreciation >= 0, `${label}: 第 ${m.month} 月折旧不能为负`);
    expectCents(m.opening_value, `${label} m${m.month}.opening_value`);
    expectCents(m.depreciation, `${label} m${m.month}.depreciation`);
    expectCents(m.accumulated_depreciation, `${label} m${m.month}.accumulated`);
    expectCents(m.closing_value, `${label} m${m.month}.closing`);
    assert.equal(m.opening_value, round2(r.purchase_price - acc), `${label}: m${m.month} opening 应等于原价-已累计`);
    assert.equal(m.accumulated_depreciation, round2(acc + m.depreciation), `${label}: m${m.month} 累计累加一致`);
    assert.equal(m.closing_value, round2(r.purchase_price - m.accumulated_depreciation), `${label}: m${m.month} 期末=原价-累计`);
    assert.ok(m.closing_value <= prevClosing, `${label}: m${m.month} 账面净值不应回升`);
    assert.ok(m.closing_value >= r.salvage_value - 1e-9, `${label}: m${m.month} 账面净值不得低于残值`);
    acc = m.accumulated_depreciation;
    prevClosing = m.closing_value;
  }
  if (r.schedule.length > 0) {
    const last = r.schedule[r.schedule.length - 1]!;
    assert.equal(last.closing_value, r.salvage_value, `${label}: 期末账面净值应恰为残值`);
    assert.equal(last.accumulated_depreciation, r.total_depreciable, `${label}: 累计折旧应恰为可折旧额`);
    const total = round2(r.schedule.reduce((s, m) => s + m.depreciation, 0));
    assert.equal(total, r.total_depreciable, `${label}: 各月折旧之和应恰为可折旧额`);
  }
}

/** 基础样例：原价 12000、残值 1000、寿命 36 个月、2026-01-01 购入。 */
function sample(method: string, today: string, extra: Json = {}) {
  return ai.computeDepreciation({
    purchase_price: 12000,
    salvage_value: 1000,
    useful_life_months: 36,
    purchase_date: '2026-01-01',
    depreciation_method: method,
    today,
    ...extra,
  });
}

// ===========================================================================
section('1. 直线法（straight_line）');
// ===========================================================================
const line = sample('straight_line', '2026-12-20');
await check('基本信息与计划长度：36 个月，可折旧额 11000，无 warnings', () => {
  assert.equal(line.method, 'straight_line');
  assert.equal(line.method_fallback, false);
  assert.equal(line.purchase_price, 12000);
  assert.equal(line.salvage_value, 1000);
  assert.equal(line.useful_life_months, 36);
  assert.equal(line.purchase_date, '2026-01-01');
  assert.equal(line.as_of, '2026-12-20');
  assert.equal(line.total_depreciable, 11000);
  assert.equal(line.schedule.length, 36);
  assert.deepEqual(line.warnings, []);
  assertScheduleInvariants(line, '直线法 36 月');
});
await check('每月 305.56（前 35 个月），最后一个月吸收尾差 305.40，期末账面 1000', () => {
  assert.equal(line.schedule[0]!.depreciation, 305.56);
  assert.equal(line.schedule[34]!.depreciation, 305.56);
  assert.equal(line.schedule[35]!.depreciation, 305.4);
  assert.equal(line.schedule[0]!.opening_value, 12000);
  assert.equal(line.schedule[0]!.closing_value, 11694.44);
  assert.equal(line.schedule[35]!.closing_value, 1000);
});
await check('折旧月标签跨年正确：m1=2026-01，m12=2026-12，m13=2027-01，m36=2028-12', () => {
  assert.equal(line.schedule[0]!.period, '2026-01');
  assert.equal(line.schedule[11]!.period, '2026-12');
  assert.equal(line.schedule[12]!.period, '2027-01');
  assert.equal(line.schedule[35]!.period, '2028-12');
});
await check('2026-12-20：已折旧 11 个月 = 3361.16，账面 8638.84，本月折旧 305.56，剩余 25 个月', () => {
  assert.equal(line.started, true);
  assert.equal(line.months_elapsed, 11);
  assert.equal(line.months_remaining, 25);
  assert.equal(line.accumulated_depreciation, 3361.16);
  assert.equal(line.current_book_value, 8638.84);
  assert.equal(line.this_month_depreciation, 305.56);
  assert.equal(line.progress, 0.30556);
  assert.equal(line.days_used, 353);
  assert.equal(line.daily_cost, 31.16);
});
await check('购入当月（2026-01-15）：已折旧 0、账面仍为原价，但本月折旧为第 1 个月计划额 305.56', () => {
  const r = sample('straight_line', '2026-01-15');
  assert.equal(r.started, true);
  assert.equal(r.months_elapsed, 0);
  assert.equal(r.months_remaining, 36);
  assert.equal(r.accumulated_depreciation, 0);
  assert.equal(r.current_book_value, 12000);
  assert.equal(r.this_month_depreciation, 305.56);
  assert.equal(r.days_used, 14);
});
await check('到期前最后一个月（2028-12-31）：已折旧 35 个月，本月折旧 305.40，本月提完后到残值', () => {
  const r = sample('straight_line', '2028-12-31');
  assert.equal(r.months_elapsed, 35);
  assert.equal(r.months_remaining, 1);
  assert.equal(r.accumulated_depreciation, 10694.6);
  assert.equal(r.current_book_value, 1305.4);
  assert.equal(r.this_month_depreciation, 305.4);
});
await check('寿命期满（2029-01-01 及以后）：已折旧 36、账面=残值 1000、本月折旧 0、进度 1、剩余 0', () => {
  for (const today of ['2029-01-01', '2030-06-15']) {
    const r = sample('straight_line', today);
    assert.equal(r.months_elapsed, 36);
    assert.equal(r.months_remaining, 0);
    assert.equal(r.accumulated_depreciation, 11000);
    assert.equal(r.current_book_value, 1000);
    assert.equal(r.this_month_depreciation, 0);
    assert.equal(r.progress, 1);
  }
});
await check('购入日在未来（2025-12-31）：未开始，账面=原价、累计 0、本月折旧 0、warnings 标注', () => {
  const r = sample('straight_line', '2025-12-31');
  assert.equal(r.started, false);
  assert.equal(r.months_elapsed, 0);
  assert.equal(r.months_remaining, 36);
  assert.equal(r.accumulated_depreciation, 0);
  assert.equal(r.current_book_value, 12000);
  assert.equal(r.this_month_depreciation, 0);
  assert.ok(r.warnings.includes('future_purchase_date'));
  assert.equal(r.days_used, 1);
  assert.equal(r.daily_cost, 11000);
});
await check('确定性与纯函数：同输入重复调用结果 JSON 完全一致，且不修改入参', () => {
  const input = { purchase_price: 12000, salvage_value: 1000, useful_life_months: 36, purchase_date: '2026-01-01', depreciation_method: 'straight_line', today: '2026-12-20' };
  const snapshot = JSON.stringify(input);
  const a = ai.computeDepreciation(input);
  const b = ai.computeDepreciation(input);
  assert.equal(JSON.stringify(a), JSON.stringify(b));
  assert.equal(JSON.stringify(input), snapshot);
});
await check('方法缺省/null/空串 → 默认直线法，不产生 invalid_method 警告', () => {
  for (const method of [undefined, null, '', '   ']) {
    const r = sample(method as any, '2026-12-20');
    assert.equal(r.method, 'straight_line');
    assert.equal(r.method_fallback, false);
    assert.ok(!r.warnings.includes('invalid_method'));
    assert.deepEqual(r.schedule, line.schedule);
  }
});

// ===========================================================================
section('2. 双倍余额递减（double_declining）');
// ===========================================================================
const ddb = sample('double_declining', '2026-12-20');
await check('双倍余额 36 个月：余额恒为正、逐月不增、期末恰为残值 1000，不变量全部成立', () => {
  assert.equal(ddb.method, 'double_declining');
  assert.equal(ddb.method_fallback, false);
  assert.deepEqual(ddb.warnings, []);
  assertScheduleInvariants(ddb, '双倍余额 36 月');
  assert.equal(ddb.schedule[35]!.closing_value, 1000);
  assert.equal(ddb.accumulated_depreciation, round2(ddb.schedule.slice(0, 11).reduce((s, m) => s + m.depreciation, 0)));
  assert.equal(ddb.current_book_value, round2(12000 - ddb.accumulated_depreciation));
});
await check('前三个月手算：666.67 → 629.63 → 594.65（月率 2/36 按月初账面净值）', () => {
  // m1: 12000*2/36 = 666.6667 → 666.67，余额 11333.33
  assert.equal(ddb.schedule[0]!.opening_value, 12000);
  assert.equal(ddb.schedule[0]!.depreciation, 666.67);
  assert.equal(ddb.schedule[0]!.closing_value, 11333.33);
  // m2: 11333.33*2/36 = 629.6294 → 629.63，余额 10703.70
  assert.equal(ddb.schedule[1]!.opening_value, 11333.33);
  assert.equal(ddb.schedule[1]!.depreciation, 629.63);
  assert.equal(ddb.schedule[1]!.closing_value, 10703.7);
  // m3: 10703.70*2/36 = 594.65，余额 10109.05
  assert.equal(ddb.schedule[2]!.opening_value, 10703.7);
  assert.equal(ddb.schedule[2]!.depreciation, 594.65);
  assert.equal(ddb.schedule[2]!.closing_value, 10109.05);
});
await check('前期折旧快于年数总和与直线法：首月 666.67 > 458.33 > 305.56', () => {
  const syd = sample('sum_of_years', '2026-12-20');
  assert.ok(ddb.schedule[0]!.depreciation > syd.schedule[0]!.depreciation);
  assert.ok(syd.schedule[0]!.depreciation > line.schedule[0]!.depreciation);
});
await check('后期切换为直线摊销：存在月份直线额高于双倍余额额（否则账面净值永远停在残值之上）', () => {
  const switched = ddb.schedule.filter((m) => m.depreciation > round2(m.opening_value * (2 / 36)) + 0.001);
  assert.ok(switched.length > 0, '应切换到直线摊销');
  // 切换后每个非末月折旧 = 剩余可折旧额 / 剩余月数（四舍五入到分），直至最后一个月
  for (const m of switched) {
    if (m.month < 36) {
      assert.equal(m.depreciation, round2((m.opening_value - 1000) / (36 - m.month + 1)), `第 ${m.month} 月`);
    }
  }
  // 切换后的最后一个月精确提完
  assert.equal(ddb.schedule[35]!.depreciation, round2(ddb.schedule[35]!.opening_value - 1000));
  assert.equal(ddb.schedule[35]!.closing_value, 1000);
});
await check('残值为 0 的双倍余额：期末账面也恰为 0，总额 = 原价', () => {
  const r = sample('double_declining', '2026-12-20', { salvage_value: 0 });
  assertScheduleInvariants(r, '双倍余额 残值 0');
  assert.equal(r.total_depreciable, 12000);
  assert.equal(r.schedule[35]!.closing_value, 0);
  assert.equal(r.schedule[0]!.depreciation, 666.67);
});
await check('5 个月精准样例（1000/残值 100/寿命 5）：[400, 240, 144, 86.4, 29.6]，期末 100', () => {
  const r = ai.computeDepreciation({ purchase_price: 1000, salvage_value: 100, useful_life_months: 5, purchase_date: '2026-01-01', depreciation_method: 'double_declining', today: '2026-01-01' });
  assert.deepEqual(r.schedule.map((m) => m.depreciation), [400, 240, 144, 86.4, 29.6]);
  assert.deepEqual(r.schedule.map((m) => m.closing_value), [600, 360, 216, 129.6, 100]);
  assertScheduleInvariants(r, '双倍余额 5 月');
});
await check('寿命 1 个月：一次提完到残值（不退化为 200% 超提）', () => {
  const r = ai.computeDepreciation({ purchase_price: 1000, salvage_value: 100, useful_life_months: 1, purchase_date: '2026-01-01', depreciation_method: 'double_declining', today: '2026-01-01' });
  assert.deepEqual(r.schedule.map((m) => m.depreciation), [900]);
  assert.equal(r.schedule[0]!.closing_value, 100);
  assertScheduleInvariants(r, '双倍余额 1 月');
});

// ===========================================================================
section('3. 年数总和（sum_of_years）');
// ===========================================================================
const syd = sample('sum_of_years', '2026-12-20');
await check('36 个月：年权重 3:2:1 → 首年每月 458.33、次年 305.56、第三年 152.78，末期尾差 152.74', () => {
  assert.equal(syd.method, 'sum_of_years');
  assert.equal(syd.method_fallback, false);
  assertScheduleInvariants(syd, '年数总和 36 月');
  for (let i = 0; i < 12; i += 1) assert.equal(syd.schedule[i]!.depreciation, 458.33, `m${i + 1}`);
  for (let i = 12; i < 24; i += 1) assert.equal(syd.schedule[i]!.depreciation, 305.56, `m${i + 1}`);
  for (let i = 24; i < 35; i += 1) assert.equal(syd.schedule[i]!.depreciation, 152.78, `m${i + 1}`);
  assert.equal(syd.schedule[35]!.depreciation, 152.74);
  assert.equal(syd.schedule[35]!.closing_value, 1000);
});
await check('年数总和 12 个月：每月 916.67，末月 916.63，合计 11000', () => {
  const r = sample('sum_of_years', '2026-01-01', { useful_life_months: 12 });
  assertScheduleInvariants(r, '年数总和 12 月');
  assert.equal(r.schedule[0]!.depreciation, 916.67);
  assert.equal(r.schedule[10]!.depreciation, 916.67);
  assert.equal(r.schedule[11]!.depreciation, 916.63);
});
await check('年数总和 18 个月：整年权重 1.5、余 6 个月权重 0.5 → 前 12 个月 687.50，随后 458.33，末月 458.35', () => {
  const r = sample('sum_of_years', '2026-01-01', { useful_life_months: 18 });
  assertScheduleInvariants(r, '年数总和 18 月');
  assert.equal(r.schedule.length, 18);
  assert.equal(r.schedule[0]!.depreciation, 687.5);
  assert.equal(r.schedule[11]!.depreciation, 687.5);
  assert.equal(r.schedule[12]!.depreciation, 458.33);
  assert.equal(r.schedule[16]!.depreciation, 458.33);
  assert.equal(r.schedule[17]!.depreciation, 458.35);
});
await check('年数总和 6 个月：不足一年按 6 个月均摊 → 每月 1833.33，末月 1833.35', () => {
  const r = sample('sum_of_years', '2026-01-01', { useful_life_months: 6 });
  assertScheduleInvariants(r, '年数总和 6 月');
  assert.deepEqual(r.schedule.map((m) => m.depreciation), [1833.33, 1833.33, 1833.33, 1833.33, 1833.33, 1833.35]);
});
await check('年数总和 1 个月：一次提完 11000 到残值', () => {
  const r = sample('sum_of_years', '2026-01-01', { useful_life_months: 1 });
  assert.deepEqual(r.schedule.map((m) => m.depreciation), [11000]);
  assert.equal(r.schedule[0]!.closing_value, 1000);
  assertScheduleInvariants(r, '年数总和 1 月');
});
await check('三种方法 36 个月累计折旧额均恰为 11000，且首月折旧 DDB > SYD > 直线', () => {
  for (const r of [line, ddb, syd]) assert.equal(r.schedule.reduce((s, m) => round2(s + m.depreciation), 0), 11000);
  assert.deepEqual(
    [ddb.schedule[0]!.depreciation, syd.schedule[0]!.depreciation, line.schedule[0]!.depreciation],
    [666.67, 458.33, 305.56],
  );
});

// ===========================================================================
section('4. 残值、零/负寿命、非法输入边界');
// ===========================================================================
await check('负残值 -500 → 夹取为 0 并 warning；可折旧额=原价，期末账面 0', () => {
  const r = ai.computeDepreciation({ purchase_price: 12000, salvage_value: -500, useful_life_months: 12, purchase_date: '2026-01-01', depreciation_method: 'straight_line', today: '2026-06-30' });
  assert.equal(r.salvage_value, 0);
  assert.ok(r.warnings.includes('salvage_clamped'));
  assert.equal(r.total_depreciable, 12000);
  assert.equal(r.schedule[0]!.depreciation, 1000);
  assert.equal(r.schedule[11]!.closing_value, 0);
  assertScheduleInvariants(r, '负残值夹取');
});
await check('残值 15000 > 原价 12000 → 夹取为原价并 warning；可折旧额 0，各月折旧 0，账面恒为 12000', () => {
  for (const method of ['straight_line', 'double_declining', 'sum_of_years']) {
    const r = sample(method, '2026-06-30', { salvage_value: 15000 });
    assert.equal(r.salvage_value, 12000, method);
    assert.ok(r.warnings.includes('salvage_clamped'), method);
    assert.equal(r.total_depreciable, 0, method);
    assert.equal(r.schedule.length, 36, method);
    assert.ok(r.schedule.every((m) => m.depreciation === 0 && m.closing_value === 12000), method);
    assert.equal(r.accumulated_depreciation, 0);
    assert.equal(r.current_book_value, 12000);
    assert.equal(r.this_month_depreciation, 0);
    assert.equal(r.progress, 0);
  }
});
await check('残值 = 原价 → 可折旧额 0，无 clamp 警告，计划全 0', () => {
  const r = sample('straight_line', '2026-06-30', { salvage_value: 12000 });
  assert.ok(!r.warnings.includes('salvage_clamped'));
  assert.equal(r.total_depreciable, 0);
  assert.equal(r.salvage_value, 12000);
  assert.ok(r.schedule.every((m) => m.depreciation === 0));
  assert.equal(r.current_book_value, 12000);
});
await check('寿命 0 / 负数 / 非数 / 0.5（向下取整为 0）→ 无效寿命：无计划、不计提、账面=原价，warning invalid_life', () => {
  for (const life of [0, -12, 'abc', 0.5, NaN]) {
    const r = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: life, purchase_date: '2026-01-01', depreciation_method: 'double_declining', today: '2026-10-01' });
    assert.equal(r.useful_life_months, 0, `life=${String(life)}`);
    assert.deepEqual(r.schedule, [], `life=${String(life)}`);
    assert.ok(r.warnings.includes('invalid_life'), `life=${String(life)}`);
    assert.equal(r.accumulated_depreciation, 0);
    assert.equal(r.current_book_value, 12000);
    assert.equal(r.this_month_depreciation, 0);
    assert.equal(r.months_elapsed, 0);
    assert.equal(r.months_remaining, 0);
    assert.equal(r.progress, 0);
  }
});
await check('寿命缺省/null/空串 → warning missing_life，无计划不计提；字符串数字 "24" 可正常使用', () => {
  for (const life of [undefined, null, '']) {
    const r = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: life, purchase_date: '2026-01-01', today: '2026-10-01' });
    assert.ok(r.warnings.includes('missing_life'));
    assert.deepEqual(r.schedule, []);
    assert.equal(r.current_book_value, 12000);
  }
  const okLife = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: '24', purchase_date: '2026-01-01', today: '2026-10-01' });
  assert.equal(okLife.useful_life_months, 24);
  assert.equal(okLife.schedule.length, 24);
  assert.deepEqual(okLife.warnings, []);
});
await check('价格 0 → 计划全 0；负价格/非数价格 → 视为 0 并 warning invalid_price', () => {
  const zero = ai.computeDepreciation({ purchase_price: 0, salvage_value: 0, useful_life_months: 12, purchase_date: '2026-01-01', today: '2026-06-01' });
  assert.equal(zero.purchase_price, 0);
  assert.ok(zero.schedule.every((m) => m.depreciation === 0));
  assert.equal(zero.current_book_value, 0);
  for (const price of [-100, 'abc', NaN]) {
    const r = ai.computeDepreciation({ purchase_price: price, salvage_value: 0, useful_life_months: 12, purchase_date: '2026-01-01', today: '2026-06-01' });
    assert.equal(r.purchase_price, 0, `price=${String(price)}`);
    assert.ok(r.warnings.includes('invalid_price'), `price=${String(price)}`);
    assert.equal(r.current_book_value, 0);
  }
});
await check('非法/缺失购入日期（2026-02-30、2026-13-01、abc、null）→ 无计划、账面=原价、started=false、warning', () => {
  for (const d of ['2026-02-30', '2026-13-01', 'abc', null, undefined, '']) {
    const r = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: 36, purchase_date: d, today: '2026-06-30' });
    assert.ok(r.warnings.includes('invalid_purchase_date'), `date=${String(d)}`);
    assert.deepEqual(r.schedule, []);
    assert.equal(r.purchase_date, '');
    assert.equal(r.started, false);
    assert.equal(r.accumulated_depreciation, 0);
    assert.equal(r.current_book_value, 12000);
    assert.equal(r.this_month_depreciation, 0);
    assert.equal(r.days_used, 1);
  }
});
await check('日期解析：闰年 2028-02-29 合法，平年 2026-02-29 非法；parseYmd 拒绝非补零格式', () => {
  assert.ok(ai.parseYmd('2028-02-29'));
  assert.equal(ai.parseYmd('2026-02-29'), null);
  assert.equal(ai.parseYmd('2026-2-3'), null);
  assert.equal(ai.parseYmd('2026-00-10'), null);
  assert.equal(ai.parseYmd('2026-04-31'), null);
  const r = ai.computeDepreciation({ purchase_price: 1200, salvage_value: 0, useful_life_months: 2, purchase_date: '2028-02-29', today: '2028-02-29' });
  assert.equal(r.purchase_date, '2028-02-29');
  assert.deepEqual(r.schedule.map((m) => m.period), ['2028-02', '2028-03']);
  assert.deepEqual(r.warnings, []);
  assert.equal(ai.normalizeYmd('2026-12-20T10:00:00Z'), '2026-12-20');
  assert.equal(ai.normalizeYmd('2026-12-20 10:00:00'), '2026-12-20');
  assert.equal(ai.normalizeYmd('not-a-date'), null);
});
await check('非法方法 "macrs" → 回退直线法、method_fallback=true、warning invalid_method，计划与直线法一致', () => {
  const r = sample('macrs', '2026-12-20');
  assert.equal(r.method, 'straight_line');
  assert.equal(r.requested_method, 'macrs');
  assert.equal(r.method_fallback, true);
  assert.ok(r.warnings.includes('invalid_method'));
  assert.deepEqual(r.schedule, line.schedule);
  assert.equal(r.current_book_value, line.current_book_value);
});
await check('合法方法两端空白会被 trim（" sum_of_years " → sum_of_years，无警告）', () => {
  const r = sample(' sum_of_years ', '2026-12-20');
  assert.equal(r.method, 'sum_of_years');
  assert.equal(r.method_fallback, false);
  assert.deepEqual(r.warnings, []);
});
await check('round2 无 -0、分位四舍五入正确（1.005→1.01 类浮点边界不产生 -0）', () => {
  assert.ok(Object.is(ai.round2(-0.001), 0));
  assert.ok(Object.is(ai.round2(-0), 0));
  assert.equal(ai.round2(305.55555555555554), 305.56);
  assert.equal(ai.round2(1.005), 1.01);
  assert.equal(ai.round2(2.675), 2.68);
  assert.equal(ai.round2(-3.456), -3.46);
});
await check('today 为 Date 时按北京时间（UTC+8）取日：16:30Z=次日，15:59Z=当日', () => {
  // 北京时间 2026-03-01 00:30（= 2026-02-28T16:30Z）→ 已折旧 2 个月
  const mar = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: 36, purchase_date: '2026-01-01', depreciation_method: 'straight_line', today: new Date('2026-02-28T16:30:00.000Z') });
  assert.equal(mar.as_of, '2026-03-01');
  assert.equal(mar.months_elapsed, 2);
  // 北京时间 2026-02-28 23:59:59 → 仍是 2026-02 → 已折旧 1 个月
  const feb = ai.computeDepreciation({ purchase_price: 12000, salvage_value: 1000, useful_life_months: 36, purchase_date: '2026-01-01', depreciation_method: 'straight_line', today: new Date('2026-02-28T15:59:59.000Z') });
  assert.equal(feb.as_of, '2026-02-28');
  assert.equal(feb.months_elapsed, 1);
  // 非法字符串 today 回退到 now 的北京时间日期
  assert.equal(ai.resolveTodayYmd('bad-date', new Date('2026-12-20T16:30:00.000Z')), '2026-12-21');
  assert.equal(ai.resolveTodayYmd('2026-12-20', new Date('2026-12-20T16:30:00.000Z')), '2026-12-20');
});

// ===========================================================================
section('5. 保修 / 到期状态（computeWarrantyStatus）');
// ===========================================================================
const w = (expiry: unknown, remind?: unknown) =>
  ai.computeWarrantyStatus({ warranty_expiry: expiry, warranty_remind_days: remind, today: '2026-12-20' });
await check('无保修：缺省/null/空串/非法日期 → none、expiry null、天数 null、label 无保修、remind_days 默认 30', () => {
  for (const expiry of [undefined, null, '', '   ', 'someday', '2026-02-30', '2026-13-01']) {
    const r = w(expiry);
    assert.equal(r.status, 'none', `expiry=${String(expiry)}`);
    assert.equal(r.expiry, null);
    assert.equal(r.days_remaining, null);
    assert.equal(r.days_overdue, null);
    assert.equal(r.remind_days, 30);
    assert.equal(r.label, '无保修');
  }
});
await check('到期日在 30 天内：+1 天 upcoming(剩 1)、+21 天 upcoming(剩 21)', () => {
  const a = w('2026-12-21');
  assert.deepEqual(a, { status: 'upcoming', expiry: '2026-12-21', remind_days: 30, days_remaining: 1, days_overdue: 0, label: '即将到期' });
  const b = w('2027-01-10');
  assert.equal(b.status, 'upcoming');
  assert.equal(b.days_remaining, 21);
  assert.equal(b.days_overdue, 0);
});
await check('边界：到期当日 → upcoming 剩 0 天（不算已过期）；+30 天 → upcoming；+31 天 → ok', () => {
  const todayExpiry = w('2026-12-20');
  assert.equal(todayExpiry.status, 'upcoming');
  assert.equal(todayExpiry.days_remaining, 0);
  assert.equal(todayExpiry.days_overdue, 0);
  const d30 = w('2027-01-19');
  assert.equal(d30.status, 'upcoming');
  assert.equal(d30.days_remaining, 30);
  const d31 = w('2027-01-20');
  assert.equal(d31.status, 'ok');
  assert.equal(d31.days_remaining, 31);
  assert.equal(d31.days_overdue, 0);
  assert.equal(d31.label, '保修中');
});
await check('已过期：昨天 → expired 剩 -1、逾期 1；' + '2026-12-01' + ' → 逾期 19', () => {
  const y = w('2026-12-19');
  assert.equal(y.status, 'expired');
  assert.equal(y.days_remaining, -1);
  assert.equal(y.days_overdue, 1);
  assert.equal(y.label, '已过期');
  const old = w('2026-12-01');
  assert.equal(old.status, 'expired');
  assert.equal(old.days_remaining, -19);
  assert.equal(old.days_overdue, 19);
});
await check('提前提醒天数可配置：remind=0（当天 upcoming、明天 ok）；remind=60（+45 天 upcoming）；remind=7（+10 天 ok）', () => {
  assert.equal(w('2026-12-20', 0).status, 'upcoming');
  assert.equal(w('2026-12-21', 0).status, 'ok');
  assert.equal(w('2026-12-21', 60).status, 'upcoming');
  assert.equal(w('2027-02-03', 60).days_remaining, 45);
  assert.equal(w('2027-02-03', 60).status, 'upcoming');
  assert.equal(w('2026-12-30', 60).status, 'upcoming');
  assert.equal(w('2026-12-30', 7).status, 'ok');
  // 大 reminder 也无法把已过期变成 upcoming
  assert.equal(w('2026-12-19', 3650).status, 'expired');
});
await check('remind_days 规整：null/undefined/非数 → 30；负数 → 0；小数向下取整；数字字符串可用', () => {
  assert.equal(ai.normalizeRemindDays(undefined), 30);
  assert.equal(ai.normalizeRemindDays(null), 30);
  assert.equal(ai.normalizeRemindDays(''), 30);
  assert.equal(ai.normalizeRemindDays('abc'), 30);
  assert.equal(ai.normalizeRemindDays(NaN), 30);
  assert.equal(ai.normalizeRemindDays(-5), 0);
  assert.equal(ai.normalizeRemindDays(7.9), 7);
  assert.equal(ai.normalizeRemindDays('15'), 15);
  assert.equal(w('2026-12-21', -5).remind_days, 0);
  assert.equal(w('2026-12-21', -5).status, 'ok');
  assert.equal(w('2026-12-20', -5).status, 'upcoming');
  assert.equal(w('2027-01-20', '15').status, 'ok');
  assert.equal(w('2027-01-20', 19).status, 'ok');
  assert.equal(w('2027-01-20', 30).status, 'ok');
  assert.equal(w('2027-01-20', 31).status, 'upcoming');
  assert.equal(w('2027-01-10', 21.9).remind_days, 21);
  assert.equal(w('2027-01-10', 21.9).status, 'upcoming');
  assert.equal(w('2027-01-10', 20.9).status, 'ok');
});
await check('跨年/闰年天数：12-31→01-01 剩 1；2028-02-28→02-29 剩 1；2028-02-29→03-01 剩 1；2027-02-28→03-01 剩 1', () => {
  const d1 = ai.computeWarrantyStatus({ warranty_expiry: '2027-01-01', warranty_remind_days: 30, today: '2026-12-31' });
  assert.equal(d1.days_remaining, 1);
  assert.equal(d1.status, 'upcoming');
  const d2 = ai.computeWarrantyStatus({ warranty_expiry: '2028-02-29', warranty_remind_days: 30, today: '2028-02-28' });
  assert.equal(d2.days_remaining, 1);
  const d3 = ai.computeWarrantyStatus({ warranty_expiry: '2028-03-01', warranty_remind_days: 30, today: '2028-02-29' });
  assert.equal(d3.days_remaining, 1);
  const d4 = ai.computeWarrantyStatus({ warranty_expiry: '2027-03-01', warranty_remind_days: 30, today: '2027-02-28' });
  assert.equal(d4.days_remaining, 1);
  const invalidLeap = ai.computeWarrantyStatus({ warranty_expiry: '2027-02-29', warranty_remind_days: 30, today: '2027-02-28' });
  assert.equal(invalidLeap.status, 'none');
});
await check('today 为 Date 时保修天数按北京时间：2026-12-20T16:30Z=北京 12-21 → 到期 12-21 剩 0 天 upcoming', () => {
  const r = ai.computeWarrantyStatus({ warranty_expiry: '2026-12-21', warranty_remind_days: 30, today: new Date('2026-12-20T16:30:00.000Z') });
  assert.equal(r.days_remaining, 0);
  assert.equal(r.status, 'upcoming');
  const before = ai.computeWarrantyStatus({ warranty_expiry: '2026-12-21', warranty_remind_days: 30, today: new Date('2026-12-20T15:59:59.000Z') });
  assert.equal(before.days_remaining, 1);
});
await check('computeAssetInsight 组合：折旧+保修+备注 trim；空备注→null；ISO 时间后缀的日期被取前 10 位', () => {
  const r = ai.computeAssetInsight({
    purchase_price: 12000, purchase_date: '2026-01-01T08:00:00.000Z', useful_life_months: 36, salvage_value: 1000,
    depreciation_method: 'straight_line', warranty_expiry: '2027-01-10T00:00:00+08:00', warranty_remind_days: null, warranty_notes: '  AppleCare+ 延长保修  ', today: '2026-12-20',
  });
  assert.equal(r.depreciation.current_book_value, 8638.84);
  assert.equal(r.warranty.status, 'upcoming');
  assert.equal(r.warranty.expiry, '2027-01-10');
  assert.equal(r.warranty.remind_days, 30);
  assert.equal(r.warranty_notes, 'AppleCare+ 延长保修');
  const blank = ai.computeAssetInsight({ purchase_price: 100, purchase_date: '2026-01-01', useful_life_months: 12, warranty_notes: '   ', today: '2026-01-01' });
  assert.equal(blank.warranty_notes, null);
  assert.equal(blank.depreciation.method, 'straight_line');
  assert.equal(blank.warranty.status, 'none');
});

// ===========================================================================
section('6. 数据库迁移（旧库幂等补列 + 旧数据回填）');
// ===========================================================================
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const ADMIN: Record<string, string> = { 'x-api-key': ADMIN_KEY };
const SECOND_KEY = 'second-member-key-for-asset-insights-check-0123456789abcdef';
const SECOND: Record<string, string> = { 'x-api-key': SECOND_KEY };
const adminRow = db.prepare(`SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1`).get() as Json;
assert.ok(adminRow?.id, '管理员账号应已创建');
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`,
).run('m-second', '第二位成员', sha256(SECOND_KEY), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');

const NEW_COLS = ['depreciation_method', 'warranty_expiry', 'warranty_remind_days', 'warranty_notes'];
const assetColNames = (): string[] => (db.prepare(`PRAGMA table_info(assets)`).all() as Array<{ name: string }>).map((c) => c.name);
const getRow = (id: string): Json => db.prepare(`SELECT * FROM assets WHERE id = ?`).get(id) as Json;

await check('schema.sql 新建库：assets 自带 4 个新列（类型/默认值正确）', () => {
  const info = db.prepare(`PRAGMA table_info(assets)`).all() as Array<{ name: string; type: string; dflt_value: string | null; notnull: number }>;
  const byName = Object.fromEntries(info.map((c) => [c.name, c]));
  for (const c of NEW_COLS) assert.ok(byName[c], `缺列 ${c}`);
  assert.equal(byName.depreciation_method!.type, 'TEXT');
  assert.equal(byName.depreciation_method!.notnull, 0);
  assert.equal(String(byName.depreciation_method!.dflt_value), "'straight_line'");
  assert.equal(byName.warranty_expiry!.type, 'TEXT');
  assert.equal(byName.warranty_expiry!.dflt_value, null);
  assert.equal(byName.warranty_remind_days!.type, 'INTEGER');
  assert.equal(byName.warranty_remind_days!.dflt_value, '30');
  assert.equal(byName.warranty_notes!.type, 'TEXT');
});
await check('resources.assets.fields 含 4 个新列且枚举登记 depreciation_method', () => {
  const def = findResource('assets');
  assert.ok(def, 'assets 资源应已注册');
  for (const c of NEW_COLS) assert.ok(def!.fields.includes(c), `fields 缺 ${c}`);
  assert.deepEqual(def!.enums?.['depreciation_method'], ['straight_line', 'double_declining', 'sum_of_years']);
  assert.deepEqual(def!.enums?.['status'], ['active', 'retired', 'sold']);
  assert.equal(def!.visibility, 'shared');
});
await check('旧表迁移：先写入只有旧列的旧数据，再 DROP 新列还原旧库 → migrateExtraColumns 补齐 4 列并回填默认值', () => {
  // 用旧列集合直接 INSERT，模拟升级前的历史行（不触碰新列）
  db.prepare(
    `INSERT INTO assets (id, name, purchase_price, purchase_date, useful_life_months, salvage_value, status, created_at, updated_at)
     VALUES ('legacy-old-1', '旧相机', 3000, '2025-06-01', 24, 100, 'active', '2025-06-01T00:00:00.000Z', '2025-06-01T00:00:00.000Z')`,
  ).run();
  // 还原旧库结构：删除新列（确认真的缺失）
  for (const c of NEW_COLS) db.exec(`ALTER TABLE assets DROP COLUMN ${c}`);
  for (const c of NEW_COLS) assert.ok(!assetColNames().includes(c), `应已移除 ${c}`);
  const legacyBefore = db.prepare(`SELECT id, name, purchase_price, purchase_date, useful_life_months, salvage_value, status FROM assets WHERE id = 'legacy-old-1'`).get() as Json;
  assert.equal(legacyBefore.purchase_price, 3000);

  migrateExtraColumns(db);

  for (const c of NEW_COLS) assert.ok(assetColNames().includes(c), `迁移后应补回 ${c}`);
  const row = getRow('legacy-old-1');
  assert.equal(row.name, '旧相机');
  assert.equal(row.purchase_price, 3000);
  assert.equal(row.purchase_date, '2025-06-01');
  assert.equal(row.useful_life_months, 24);
  assert.equal(row.salvage_value, 100);
  assert.equal(row.status, 'active');
  assert.equal(row.depreciation_method, 'straight_line');
  assert.equal(row.warranty_expiry, null);
  assert.equal(row.warranty_remind_days, 30);
  assert.equal(row.warranty_notes, null);
});
await check('migrateExtraColumns 再次调用幂等：不抛错、列不重复、旧行默认值/旧字段保持不变', () => {
  migrateExtraColumns(db);
  migrateExtraColumns(db);
  const cols = assetColNames();
  for (const c of NEW_COLS) assert.equal(cols.filter((x) => x === c).length, 1, `${c} 只应出现一次`);
  const row = getRow('legacy-old-1');
  assert.equal(row.purchase_price, 3000);
  assert.equal(row.depreciation_method, 'straight_line');
  assert.equal(row.warranty_remind_days, 30);
  assert.equal(row.warranty_expiry, null);
  assert.equal(row.warranty_notes, null);
});
await check('旧行洞察：沿用旧列值 → 直线法、寿命 24、月折旧 120.83、累计 2174.94、账面 825.06、保修 none', () => {
  const row = getRow('legacy-old-1');
  const r = ai.computeAssetInsight({ ...row, today: '2026-12-20' });
  assert.equal(r.depreciation.method, 'straight_line');
  assert.equal(r.depreciation.total_depreciable, 2900);
  assert.equal(r.depreciation.schedule[0]!.depreciation, 120.83);
  assert.equal(r.depreciation.months_elapsed, 18);
  assert.equal(r.depreciation.accumulated_depreciation, 2174.94);
  assert.equal(r.depreciation.current_book_value, 825.06);
  assert.equal(r.depreciation.this_month_depreciation, 120.83);
  assert.equal(r.warranty.status, 'none');
  assertScheduleInvariants(r.depreciation, '旧行直线法');
});

// ===========================================================================
section('7. 资源层：PUT /api/assets 写入新字段与枚举校验');
// ===========================================================================
type Res = { status: number; body: Json };
async function api(method: 'GET' | 'POST' | 'PUT' | 'DELETE' | 'PATCH', url: string, payload?: unknown, headers: Record<string, string> = ADMIN): Promise<Res> {
  const res = await app.inject({ method, url, headers, ...(payload === undefined ? {} : { payload: payload as Json }) });
  let body: Json = {};
  try {
    body = res.json() as Json;
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

const linePayload = {
  id: 'asset-line', name: 'MacBook', purchase_price: 12000, purchase_date: '2026-01-01', useful_life_months: 36, salvage_value: 1000,
  status: 'active', depreciation_method: 'straight_line', warranty_expiry: '2027-01-10', warranty_remind_days: 30, warranty_notes: '  AppleCare+ 延长保修  ',
};
const ddbPayload = { id: 'asset-ddb', name: '相机', purchase_price: 8000, purchase_date: '2026-03-15', useful_life_months: 24, salvage_value: 800, depreciation_method: 'double_declining' };
const sydPayload = { id: 'asset-syd', name: '空调', purchase_price: 6000, purchase_date: '2025-11-20', useful_life_months: 60, salvage_value: 600, depreciation_method: 'sum_of_years', warranty_expiry: '2026-12-01', warranty_remind_days: 30 };
const okPayload = { id: 'asset-ok', name: '洗碗机', purchase_price: 5000, purchase_date: '2026-06-01', useful_life_months: 96, salvage_value: 500, depreciation_method: 'straight_line', warranty_expiry: '2027-06-30', warranty_remind_days: 30, warranty_notes: '整机延保' };
const badDatePayload = { id: 'asset-baddate', name: '旧音箱', purchase_price: 1000, purchase_date: '2026-01-01', useful_life_months: 12, salvage_value: 100, warranty_expiry: 'someday' };
const delPayload = { id: 'asset-del', name: '已卖电视', purchase_price: 4000, purchase_date: '2024-01-01', useful_life_months: 60, salvage_value: 200 };

await check('PUT /api/assets 写入完整新字段 → 201，DB 行含四列原值', async () => {
  const res = await api('PUT', '/api/assets', linePayload);
  assert.equal(res.status, 201, JSON.stringify(res.body));
  const row = getRow('asset-line');
  assert.equal(row.depreciation_method, 'straight_line');
  assert.equal(row.warranty_expiry, '2027-01-10');
  assert.equal(row.warranty_remind_days, 30);
  assert.equal(row.warranty_notes, '  AppleCare+ 延长保修  ');
});
await check('PUT /api/assets 旧客户端载荷（不带新字段）→ 201，DB 默认 straight_line / null / 30 / null', async () => {
  const res = await api('PUT', '/api/assets', { id: 'asset-old-client', name: '旧客户端资产', purchase_price: 2400, purchase_date: '2026-02-01', useful_life_months: 24, salvage_value: 0 });
  assert.equal(res.status, 201, JSON.stringify(res.body));
  const row = getRow('asset-old-client');
  assert.equal(row.depreciation_method, 'straight_line');
  assert.equal(row.warranty_expiry, null);
  assert.equal(row.warranty_remind_days, 30);
  assert.equal(row.warranty_notes, null);
  // 用完即软删，避免影响后面的汇总计数
  const del = await api('DELETE', '/api/assets/asset-old-client');
  assert.equal(del.status, 200, JSON.stringify(del.body));
});
await check('PUT /api/assets 非法折旧方法 "macrs" → 400（资源层枚举校验拒绝），不落库', async () => {
  const res = await api('PUT', '/api/assets', { id: 'asset-bad', name: '非法方法', purchase_price: 1000, purchase_date: '2026-01-01', useful_life_months: 12, salvage_value: 0, depreciation_method: 'macrs' });
  assert.equal(res.status, 400, JSON.stringify(res.body));
  assert.equal(getRow('asset-bad'), undefined);
});
await check('PUT 其余合法资产（double_declining / sum_of_years / 保修中 / 非法日期文本 / 待删）均 201', async () => {
  for (const p of [ddbPayload, sydPayload, okPayload, badDatePayload, delPayload]) {
    const res = await api('PUT', '/api/assets', p);
    assert.equal(res.status, 201, `${p.id}: ${JSON.stringify(res.body)}`);
  }
  const badDateRow = getRow('asset-baddate');
  assert.equal(badDateRow.warranty_expiry, 'someday');
});

// ===========================================================================
section('8. GET /api/asset-insights 端到端（鉴权、校验、共享可见性、汇总、提醒）');
// ===========================================================================
await check('未认证 → 401', async () => {
  const res = await app.inject({ method: 'GET', url: '/api/asset-insights?today=2026-12-20' });
  assert.equal(res.statusCode, 401);
});
await check('today 非法（2026-02-30 / abc / 2026-12-20T10:00:00Z）→ 400 invalid_query', async () => {
  for (const bad of ['2026-02-30', 'abc', '2026-12-20T10:00:00Z', '2026-2-1']) {
    const res = await api('GET', `/api/asset-insights?today=${encodeURIComponent(bad)}`);
    assert.equal(res.status, 400, `${bad}: ${JSON.stringify(res.body)}`);
    assert.ok(JSON.stringify(res.body).includes('invalid_query'), `${bad}: 错误码 invalid_query`);
  }
});
await check('DELETE 软删 asset-del 后，列表不含软删行', async () => {
  const del = await api('DELETE', '/api/assets/asset-del');
  assert.equal(del.status, 200, JSON.stringify(del.body));
  assert.ok(getRow('asset-del').deleted_at, '应已软删');
});

const R1 = await api('GET', '/api/asset-insights?today=2026-12-20');
const R2 = await api('GET', '/api/asset-insights?today=2026-12-20', undefined, SECOND);
await check('GET（管理员）→ 200：as_of=2026-12-20，count=6，全部带 depreciation + warranty + warranty_status', () => {
  assert.equal(R1.status, 200, JSON.stringify(R1.body));
  assert.equal(R1.body.as_of, '2026-12-20');
  assert.equal(R1.body.count, 6);
  assert.equal(R1.body.assets.length, 6);
  for (const a of R1.body.assets) {
    assert.ok(a.depreciation && typeof a.depreciation === 'object', `${a.id} 缺 depreciation`);
    assert.ok(a.warranty && typeof a.warranty === 'object', `${a.id} 缺 warranty`);
    assert.equal(a.warranty_status, a.warranty.status);
    assert.equal(a.depreciation.as_of, '2026-12-20');
    assert.equal(a.depreciation_method, a.depreciation.method);
  }
});
await check('按资源 orderBy（purchase_date DESC）返回；软删的已卖电视不在列表中', () => {
  const dates = R1.body.assets.map((a: Json) => String(a.purchase_date));
  for (let i = 1; i < dates.length; i += 1) assert.ok(dates[i - 1]! >= dates[i]!, `应按购入日倒序：${dates.join(',')}`);
  assert.ok(!R1.body.assets.some((a: Json) => a.id === 'asset-del'));
  assert.ok(!R1.body.assets.some((a: Json) => a.id === 'asset-old-client'));
  assert.ok(!R1.body.assets.some((a: Json) => a.id === 'asset-bad'));
});
await check('第二成员（普通成员）同样可见 shared 资产：200、相同 count 与 id 集合', () => {
  assert.equal(typeof SECOND_KEY, 'string');
  assert.equal(R2.status, 200, JSON.stringify(R2.body));
  assert.equal(R2.body.count, R1.body.count);
  const ids1 = R1.body.assets.map((a: Json) => a.id).sort();
  const ids2 = R2.body.assets.map((a: Json) => a.id).sort();
  assert.deepEqual(ids2, ids1);
});
const byId = (res: Res, id: string): Json => res.body.assets.find((a: Json) => a.id === id);
await check('asset-line：直线法、已折旧 11 月 → 累计 3361.16、账面 8638.84、本月 305.56；保修 upcoming 剩 21 天、备注已 trim', () => {
  const a = byId(R1, 'asset-line');
  assert.ok(a, '应有 asset-line');
  assert.equal(a.depreciation_method, 'straight_line');
  assert.equal(a.depreciation.method, 'straight_line');
  assert.equal(a.depreciation.schedule.length, 36);
  assert.equal(a.depreciation.months_elapsed, 11);
  assert.equal(a.depreciation.accumulated_depreciation, 3361.16);
  assert.equal(a.depreciation.current_book_value, 8638.84);
  assert.equal(a.depreciation.this_month_depreciation, 305.56);
  assertScheduleInvariants(a.depreciation, '路由 asset-line');
  assert.equal(a.warranty_status, 'upcoming');
  assert.equal(a.warranty.status, 'upcoming');
  assert.equal(a.warranty.expiry, '2027-01-10');
  assert.equal(a.warranty.days_remaining, 21);
  assert.equal(a.warranty.days_overdue, 0);
  assert.equal(a.warranty.remind_days, 30);
  assert.equal(a.warranty.notes, undefined);
  assert.equal(a.warranty_notes, 'AppleCare+ 延长保修');
});
await check('asset-ddb：double_declining，从 2026-03 起已折旧 9 个月；首月 666.67；无保修 → none/天数 null', () => {
  const a = byId(R1, 'asset-ddb');
  assert.equal(a.depreciation.method, 'double_declining');
  assert.equal(a.depreciation_method, 'double_declining');
  assert.equal(a.depreciation.months_elapsed, 9);
  assert.equal(a.depreciation.schedule[0]!.depreciation, 666.67);
  assert.equal(a.depreciation.accumulated_depreciation, round2(a.depreciation.schedule.slice(0, 9).reduce((s: number, m: Json) => s + m.depreciation, 0)));
  assert.equal(a.depreciation.current_book_value, round2(8000 - a.depreciation.accumulated_depreciation));
  assertScheduleInvariants(a.depreciation, '路由 asset-ddb');
  assert.equal(a.warranty_status, 'none');
  assert.equal(a.warranty.expiry, null);
  assert.equal(a.warranty.days_remaining, null);
  assert.equal(a.warranty.days_overdue, null);
  assert.equal(a.warranty.remind_days, 30);
  assert.equal(a.warranty_notes, null);
});
await check('asset-syd：sum_of_years，2025-11 购入 → 已折旧 13 个月；保修 expired（2026-12-01，逾期 19 天）', () => {
  const a = byId(R1, 'asset-syd');
  assert.equal(a.depreciation.method, 'sum_of_years');
  assert.equal(a.depreciation.useful_life_months, 60);
  assert.equal(a.depreciation.schedule.length, 60);
  assert.equal(a.depreciation.months_elapsed, 13);
  assert.equal(a.depreciation.months_remaining, 47);
  assertScheduleInvariants(a.depreciation, '路由 asset-syd');
  assert.equal(a.warranty_status, 'expired');
  assert.equal(a.warranty.expiry, '2026-12-01');
  assert.equal(a.warranty.days_remaining, -19);
  assert.equal(a.warranty.days_overdue, 19);
  assert.equal(a.warranty.label, '已过期');
});
await check('asset-ok：保修中 ok，剩 192 天（跨半年）；asset-baddate：非法日期文本 → none/expiry null', () => {
  const ok = byId(R1, 'asset-ok');
  assert.equal(ok.warranty_status, 'ok');
  assert.equal(ok.warranty.expiry, '2027-06-30');
  assert.equal(ok.warranty.days_remaining, 192);
  assert.equal(ok.warranty.days_overdue, 0);
  assert.equal(ok.warranty.label, '保修中');
  assert.equal(ok.warranty_notes, '整机延保');
  assert.equal(ok.depreciation.months_elapsed, 6);
  const bad = byId(R1, 'asset-baddate');
  assert.equal(bad.warranty_status, 'none');
  assert.equal(bad.warranty.expiry, null);
  assert.equal(bad.warranty.days_remaining, null);
  assert.equal(bad.warranty.remind_days, 30);
  assert.equal(bad.depreciation.method, 'straight_line');
});
await check('legacy-old-1：迁移后的旧行经路由输出直线法、账面 825.06、保修 none、默认提醒 30', () => {
  const a = byId(R1, 'legacy-old-1');
  assert.ok(a, '旧行应出现在汇总中');
  assert.equal(a.depreciation_method, 'straight_line');
  assert.equal(a.depreciation.months_elapsed, 18);
  assert.equal(a.depreciation.accumulated_depreciation, 2174.94);
  assert.equal(a.depreciation.current_book_value, 825.06);
  assert.equal(a.warranty_status, 'none');
  assert.equal(a.warranty.remind_days, 30);
  assert.equal(a.warranty_expiry, null);
  assert.equal(a.warranty_notes, null);
});
await check('summary：合计/方法计数/保修计数与逐项重算一致（按分四舍五入）', () => {
  const s = R1.body.summary;
  const assets = R1.body.assets as Json[];
  const sum = (fn: (a: Json) => number) => round2(assets.reduce((acc, a) => acc + fn(a), 0));
  assert.equal(s.total_purchase_price, sum((a) => a.depreciation.purchase_price));
  assert.equal(s.total_current_book_value, sum((a) => a.depreciation.current_book_value));
  assert.equal(s.total_accumulated_depreciation, sum((a) => a.depreciation.accumulated_depreciation));
  assert.equal(s.total_this_month_depreciation, sum((a) => a.depreciation.this_month_depreciation));
  assert.equal(s.total_daily_cost, sum((a) => a.depreciation.daily_cost));
  // 手算锚点：总原价 = 12000+8000+6000+5000+1000+3000 = 35000；总账面 = 8638.84+...+1050.06
  assert.equal(s.total_purchase_price, 35000);
  assert.equal(s.total_current_book_value, sum((a) => a.depreciation.current_book_value));
  // 账面 + 累计 = 原价 对每个资产成立 → 合计也成立
  assert.equal(round2(s.total_current_book_value + s.total_accumulated_depreciation), s.total_purchase_price);
  assert.deepEqual(s.by_method, { straight_line: 4, double_declining: 1, sum_of_years: 1 });
  assert.deepEqual(s.warranty, { upcoming: 1, expired: 1, ok: 1, none: 3 });
  assert.equal(Object.values(s.by_method).reduce((x: number, y) => x + (y as number), 0), R1.body.count);
  assert.equal(Object.values(s.warranty).reduce((x: number, y) => x + (y as number), 0), R1.body.count);
  for (const a of assets) assertScheduleInvariants(a.depreciation, `路由 ${a.id}`);
});
await check('summary.reminders：仅含 upcoming/expired，共 2 条，最紧急在前（已过期 19 天 → 剩 21 天）', () => {
  const rem = R1.body.summary.reminders as Json[];
  assert.equal(rem.length, 2);
  assert.deepEqual(rem.map((r) => r.id), ['asset-syd', 'asset-line']);
  assert.deepEqual(rem.map((r) => r.status), ['expired', 'upcoming']);
  assert.deepEqual(rem.map((r) => r.days_remaining), [-19, 21]);
  assert.equal(rem[0]!.days_overdue, 19);
  assert.equal(rem[1]!.expiry, '2027-01-10');
  assert.equal(rem[1]!.warranty_notes, 'AppleCare+ 延长保修');
  for (const r of rem) assert.ok(r.status === 'upcoming' || r.status === 'expired');
});
await check('更换 today 后状态随时间变化：today=2027-01-05 → asset-line 剩 5 天 upcoming、asset-ok 剩 176 天 ok、过期资产逾期 35 天', async () => {
  const res = await api('GET', '/api/asset-insights?today=2027-01-05');
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.as_of, '2027-01-05');
  const a = byId(res, 'asset-line');
  assert.equal(a.warranty_status, 'upcoming');
  assert.equal(a.warranty.days_remaining, 5);
  assert.equal(a.depreciation.months_elapsed, 12);
  assert.equal(a.depreciation.accumulated_depreciation, 3666.72);
  assert.equal(a.depreciation.current_book_value, 8333.28);
  const ok = byId(res, 'asset-ok');
  assert.equal(ok.warranty.days_remaining, 176);
  assert.equal(ok.warranty.status, 'ok');
  const old = byId(res, 'asset-syd');
  assert.equal(old.warranty.days_remaining, -35);
  assert.equal(old.warranty.days_overdue, 35);
  assert.equal(byId(res, 'asset-line').depreciation.purchase_price, 12000);
});
await check('today=2027-01-10（asset-line 到期当日）→ 仍为 upcoming 剩 0 天；today=2027-01-11 → expired 逾期 1 天', async () => {
  const onDay = await api('GET', '/api/asset-insights?today=2027-01-10');
  assert.equal(byId(onDay, 'asset-line').warranty.status, 'upcoming');
  assert.equal(byId(onDay, 'asset-line').warranty.days_remaining, 0);
  assert.equal(byId(onDay, 'asset-line').warranty.days_overdue, 0);
  const after = await api('GET', '/api/asset-insights?today=2027-01-11');
  assert.equal(byId(after, 'asset-line').warranty.status, 'expired');
  assert.equal(byId(after, 'asset-line').warranty.days_remaining, -1);
  assert.equal(byId(after, 'asset-line').warranty.days_overdue, 1);
  // 同一天过期后，提醒排序：asset-syd(-41) 仍在 asset-line(-1) 之前
  assert.deepEqual((after.body.summary.reminders as Json[]).map((r) => r.id), ['asset-syd', 'asset-line']);
});
await check('GET 不带 today → 200，as_of 为当前北京时间日期（YYYY-MM-DD）且所有资产按其计算', async () => {
  const res = await api('GET', '/api/asset-insights');
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.match(res.body.as_of, /^\d{4}-\d{2}-\d{2}$/);
  assert.equal(res.body.as_of, ai.todayYmdShanghai(new Date()));
  for (const a of res.body.assets) assert.equal(a.depreciation.as_of, res.body.as_of);
});
await check('GET /api/assets（资源列表）也返回新字段且不破坏旧客户端（含默认值）', async () => {
  const res = await api('GET', '/api/assets?limit=2000');
  assert.equal(res.status, 200, JSON.stringify(res.body).slice(0, 200));
  const rows = (res.body.rows ?? []) as Json[];
  const lineRow = rows.find((r) => r.id === 'asset-line');
  assert.ok(lineRow, '资源列表应含 asset-line');
  assert.equal(lineRow.depreciation_method, 'straight_line');
  assert.equal(lineRow.warranty_expiry, '2027-01-10');
  assert.equal(lineRow.warranty_remind_days, 30);
  assert.equal(lineRow.warranty_notes, '  AppleCare+ 延长保修  ');
});

// ---- 收尾 ----
await app.close();
closeDb();
rmSync(tmpDir, { recursive: true, force: true });

console.log(`\nRESULT: ${passed} passed, ${failures.length} failed`);
if (failures.length > 0) {
  for (const f of failures) console.error(` - ${f}`);
  process.exit(1);
}
process.exit(0);
