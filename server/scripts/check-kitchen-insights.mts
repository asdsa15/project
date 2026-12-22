/**
 * LifeOS v1.6 食材库存智能预警 + 购物清单联动 · 离线验收脚本
 *
 * 覆盖：
 *  1. 数量解析（自由文本安全提取数字/单位、千分位/全角、0/负/不可解析）
 *  2. 到期状态边界（北京时间的今天、-1/0/+3/+4 天、非法/缺失日期兜底）
 *  3. 风险分单调性与范围（expired > soon > fresh > no_expiry，确定性）
 *  4. 低库存（min_qty 阈值、等于不算、0/负/不可解析不算、小数）
 *  5. 建议采购聚合（低库存+过期+临期、同名合并、原因并集、数量公式、单位、排序、确定性）
 *  6. 数据库：schema 新建库带 min_qty；旧库 DROP COLUMN 模拟 → migrateExtraColumns 幂等补列、旧行回填 0 且旧字段不变
 *  7. 资源层：resources.ts pantry-items.fields 含 min_qty；PUT /api/pantry-items 可写 min_qty，缺省默认 0
 *  8. GET /api/kitchen-insights：401、today 严格校验 400、共享可见性、软删排除、汇总、逐项洞察、建议清单
 *  9. POST /api/shopping/from-kitchen：401、参数校验 400、默认按建议写入、幂等、去重、owner_id=调用人
 *
 * 运行：cd server && npx tsx scripts/check-kitchen-insights.mts
 * 只使用临时目录里的 SQLite，不触碰真实 data/lifeos.db，全程不联网。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

// ---- 环境必须在 import 业务模块之前设置好 ----
const tmpDir = mkdtempSync(join(tmpdir(), 'lifeos-check-kitchen-insights-'));
process.env['DB_PATH'] = join(tmpDir, 'kitchen-insights.db');
process.env['LOG_LEVEL'] = 'error';
process.env['LIFEOS_ADMIN_KEY'] = 'admin-key-for-kitchen-insights-check-0123456789abcdef';
process.env['LIFEOS_ADMIN_NAME'] = '管理员';
process.env['RATE_LIMIT_PER_MIN'] = '100000';
process.env['LIFEOS_SECRET_KEY'] = '';
for (const k of ['LLM_API_KEY', 'LLM_BASE_URL', 'LLM_MODEL', 'OPENAI_API_KEY', 'DEEPSEEK_API_KEY']) {
  delete process.env[k];
}

const offlineFetch = (async () => {
  throw new Error('offline-check: 不应访问网络');
}) as unknown as typeof fetch;
globalThis.fetch = offlineFetch;

const { buildApp, bootstrapAdmin } = await import('../src/app.js');
const { getDb, closeDb, migrateExtraColumns } = await import('../src/db/index.js');
const { findResource } = await import('../src/lib/resources.js');
const ki = await import('../src/lib/kitchen-insights.js');

type Json = Record<string, any>;
type Res = { status: number; body: Json };

// ---- 迷你测试框架 ----
let passed = 0;
const failures: string[] = [];
async function check(name: string, fn: () => void | Promise<void>): Promise<void> {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    const msg = err instanceof Error ? `${err.message}` : String(err);
    failures.push(`${name}: ${msg}`);
    console.error(`  FAIL  ${name}\n        ${msg.split('\n').join('\n        ')}`);
  }
}
function section(title: string): void {
  console.log(`\n### ${title}`);
}

const sha256 = (s: string): string => createHash('sha256').update(s, 'utf8').digest('hex');
const TODAY = '2026-12-20';

// ===========================================================================
section('1. 数量解析与单位提取');
// ===========================================================================
await check('parseQtyNumber：常见自由文本 → 正数', () => {
  assert.equal(ki.parseQtyNumber('2个'), 2);
  assert.equal(ki.parseQtyNumber('500 g'), 500);
  assert.equal(ki.parseQtyNumber('1.5kg'), 1.5);
  assert.equal(ki.parseQtyNumber('约 3 瓶'), 3);
  assert.equal(ki.parseQtyNumber('半瓶装 2 袋'), 2);
  assert.equal(ki.parseQtyNumber('1,000g'), 1000);
  assert.equal(ki.parseQtyNumber('1,000,000 g'), 1000000);
  assert.equal(ki.parseQtyNumber('０．５'), 0.5); // 全角数字/小数点
  assert.equal(ki.parseQtyNumber('2-3个'), 2); // 区间取第一个数字
  assert.equal(ki.parseQtyNumber('+2个'), 2);
  assert.equal(ki.parseQtyNumber(3), 3);
});
await check('parseQtyNumber：无法解析 / 为 0 / 为负 / 空值 → null', () => {
  for (const bad of ['', '   ', '半瓶', '两盒', '适量', '若干', '0个', '0', '0.0kg', '-2个', '−3袋', '-0.5', null, undefined, {}, [], 0, -1, Number.NaN, Number.POSITIVE_INFINITY]) {
    assert.equal(ki.parseQtyNumber(bad), null, `应无法解析：${JSON.stringify(bad)}`);
  }
});
await check('extractQtyUnit：从数量文本提取单位（仅展示）；无单位 → null', () => {
  assert.equal(ki.extractQtyUnit('2个'), '个');
  assert.equal(ki.extractQtyUnit('500 g'), 'g');
  assert.equal(ki.extractQtyUnit('1.5kg'), 'kg');
  assert.equal(ki.extractQtyUnit('约 3 瓶'), '瓶');
  assert.equal(ki.extractQtyUnit('2 盒装'), '盒装');
  assert.equal(ki.extractQtyUnit('3'), null);
  assert.equal(ki.extractQtyUnit('半块'), null);
  assert.equal(ki.extractQtyUnit(''), null);
  assert.equal(ki.extractQtyUnit(null), null);
  assert.equal(ki.extractQtyUnit(2), null);
});
await check('normalizePantryName：NFKC/空白折叠/小写，去重键稳定', () => {
  assert.equal(ki.normalizePantryName('  牛奶  '), '牛奶');
  assert.equal(ki.normalizePantryName('Milk  Powder'), 'milk powder');
  assert.equal(ki.normalizePantryName('ＭＩＬＫ　粉'), 'milk 粉');
  assert.equal(ki.normalizePantryName(''), '');
  assert.equal(ki.normalizePantryName(null), '');
});

// ===========================================================================
section('2. 日期（北京时间）与到期状态边界');
// ===========================================================================
await check('todayYmdBeijing：UTC 16:00 是北京次日 00:00；UTC 15:59:59 仍是北京当天', () => {
  assert.equal(ki.todayYmdBeijing(new Date('2026-12-20T15:59:59.999Z')), '2026-12-20');
  assert.equal(ki.todayYmdBeijing(new Date('2026-12-20T16:00:00.000Z')), '2026-12-21');
  assert.equal(ki.todayYmdBeijing(new Date('2026-12-20T23:30:00.000+08:00')), '2026-12-20');
  assert.equal(ki.todayYmdBeijing(Number.NaN), ki.todayYmdBeijing()); // 非法入参回退当前，不抛错
});
await check('normalizeYmd 严格校验：真实日历日（含闰年）才通过', () => {
  assert.equal(ki.normalizeYmd('2026-12-20'), '2026-12-20');
  assert.equal(ki.normalizeYmd(' 2026-12-20 '), '2026-12-20');
  assert.equal(ki.normalizeYmd('2028-02-29'), '2028-02-29'); // 闰年
  for (const bad of ['2027-02-29', '2026-02-30', '2026-13-01', '2026-00-10', '2026-04-31', '2026-12-1', '2026-1-01', '20261220', '2026-12-20T00:00:00Z', 'abc', '', '   ', null, undefined, 20261220, new Date()]) {
    assert.equal(ki.normalizeYmd(bad), null, `应非法：${String(bad)}`);
  }
});
await check('resolveTodayYmd：合法字符串原样使用；非法/缺失回退当前北京时间日期', () => {
  assert.equal(ki.resolveTodayYmd('2026-12-20'), '2026-12-20');
  assert.equal(ki.resolveTodayYmd(new Date('2026-12-20T16:30:00.000Z')), '2026-12-21');
  assert.equal(ki.resolveTodayYmd('2026-02-30'), ki.todayYmdBeijing());
  assert.equal(ki.resolveTodayYmd(null), ki.todayYmdBeijing());
  assert.equal(ki.resolveTodayYmd(''), ki.todayYmdBeijing());
});
await check('到期边界：-2→expired、-1→expired、0/1/2/3→soon、4→fresh；expiry_days 与 risk 对应', () => {
  const statusAt = (expiry: string | null) => ki.classifyExpiry(expiry, TODAY);
  assert.deepEqual(statusAt('2026-12-18'), { status: 'expired', expiry_days: -2, risk: 92, expiry_date: '2026-12-18' });
  assert.deepEqual(statusAt('2026-12-19'), { status: 'expired', expiry_days: -1, risk: 91, expiry_date: '2026-12-19' });
  assert.deepEqual(statusAt('2026-12-20'), { status: 'soon', expiry_days: 0, risk: 80, expiry_date: '2026-12-20' });
  assert.deepEqual(statusAt('2026-12-21'), { status: 'soon', expiry_days: 1, risk: 75, expiry_date: '2026-12-21' });
  assert.deepEqual(statusAt('2026-12-22'), { status: 'soon', expiry_days: 2, risk: 70, expiry_date: '2026-12-22' });
  assert.deepEqual(statusAt('2026-12-23'), { status: 'soon', expiry_days: 3, risk: 65, expiry_date: '2026-12-23' });
  assert.deepEqual(statusAt('2026-12-24'), { status: 'fresh', expiry_days: 4, risk: 60, expiry_date: '2026-12-24' });
  assert.deepEqual(statusAt('2026-12-25'), { status: 'fresh', expiry_days: 5, risk: 58, expiry_date: '2026-12-25' });
});
await check('到期缺失/非法（2026-02-30、abc、带时间后缀）→ no_expiry，expiry_days=null，risk=5，不崩溃；原 expiry_date 保留', () => {
  for (const raw of [null, undefined, '', '   ', 'abc', '2026-02-30', '2026-13-01', '2026-12-20T00:00:00Z', 20261220]) {
    const r = ki.classifyExpiry(raw, TODAY);
    assert.deepEqual(r, { status: 'no_expiry', expiry_days: null, risk: 5, expiry_date: null }, `raw=${String(raw)}`);
    const item = ki.computePantryItem({ id: 'x', name: 'x', qty: '1个', expiry_date: raw, min_qty: 0 }, TODAY);
    assert.equal(item.status, 'no_expiry');
    assert.equal(item.expiry_days, null);
    assert.equal(item.risk, 5);
    assert.equal(item.expiry_date, raw); // 原字段保留
  }
});
await check('跨年/跨月计算正确：2026-12-31 与 2027-01-03 相隔 3 天；闰年 2028-02-28 → 2028-03-01 为 2 天', () => {
  assert.equal(ki.diffDaysYmd('2026-12-31', '2027-01-03'), 3);
  assert.equal(ki.diffDaysYmd('2028-02-28', '2028-03-01'), 2);
  assert.equal(ki.diffDaysYmd('2027-02-28', '2027-03-01'), 1);
  assert.equal(ki.classifyExpiry('2027-01-03', '2026-12-31').status, 'soon');
  assert.equal(ki.classifyExpiry('2027-01-04', '2026-12-31').status, 'fresh');
});

// ===========================================================================
section('3. 风险分：范围、单调性与确定性');
// ===========================================================================
await check('expired 91..100 封顶；过期越久越高；soon 65/70/75/80；fresh 逐日 -2 下限 10；no_expiry 5', () => {
  assert.equal(ki.expiryRisk('expired', -1), 91);
  assert.equal(ki.expiryRisk('expired', -2), 92);
  assert.equal(ki.expiryRisk('expired', -9), 99);
  assert.equal(ki.expiryRisk('expired', -10), 100);
  assert.equal(ki.expiryRisk('expired', -400), 100);
  assert.equal(ki.expiryRisk('soon', 0), 80);
  assert.equal(ki.expiryRisk('soon', 1), 75);
  assert.equal(ki.expiryRisk('soon', 2), 70);
  assert.equal(ki.expiryRisk('soon', 3), 65);
  assert.equal(ki.expiryRisk('fresh', 4), 60);
  assert.equal(ki.expiryRisk('fresh', 25), 18);
  assert.equal(ki.expiryRisk('fresh', 29), 10);
  assert.equal(ki.expiryRisk('fresh', 5000), 10);
  assert.equal(ki.expiryRisk('no_expiry', null), 5);
});
await check('跨状态严格有序：任何 expired > 任何 soon > 任何 fresh > no_expiry；全部为 0-100 整数', () => {
  const expiredScores = [-1, -2, -3, -10, -50, -999].map((d) => ki.expiryRisk('expired', d));
  const soonScores = [0, 1, 2, 3].map((d) => ki.expiryRisk('soon', d));
  const freshScores = [4, 5, 6, 10, 20, 28, 29, 30, 100, 10000].map((d) => ki.expiryRisk('fresh', d));
  const all = [...expiredScores, ...soonScores, ...freshScores, ki.expiryRisk('no_expiry', null)];
  for (const s of all) {
    assert.ok(Number.isInteger(s) && s >= 0 && s <= 100, `风险分应为 0-100 整数，得到 ${s}`);
  }
  assert.ok(Math.min(...expiredScores) > Math.max(...soonScores));
  assert.ok(Math.min(...soonScores) > Math.max(...freshScores));
  assert.ok(Math.min(...freshScores) > ki.expiryRisk('no_expiry', null));
  // 各自区间内单调：过期越久越高，soon/fresh 越近越高
  assert.deepEqual(expiredScores, [...expiredScores].sort((a, b) => a - b));
  assert.deepEqual(soonScores, [...soonScores].sort((a, b) => b - a));
  assert.deepEqual(freshScores, [...freshScores].sort((a, b) => b - a));
});
await check('确定性：同一输入多次计算（含非法日期）结果完全一致', () => {
  const rows = [
    { id: 'a', name: '牛奶', qty: '2盒', expiry_date: '2026-12-23', min_qty: 5 },
    { id: 'b', name: '大米', qty: '0.5 kg', expiry_date: '2027-01-10', min_qty: 2 },
    { id: 'c', name: '蜂蜜', qty: '2瓶', expiry_date: '2026-02-30', min_qty: 0 },
  ];
  const one = ki.computeKitchenInsights(rows, { today: TODAY });
  const two = ki.computeKitchenInsights(rows.map((r) => ({ ...r })), { today: TODAY });
  assert.deepEqual(two, one);
  assert.equal(JSON.stringify(two), JSON.stringify(one));
});

// ===========================================================================
section('4. 低库存');
// ===========================================================================
await check('evaluateLowStock：当前数量 < min_qty 才算；等于/高于不算；阈值 0/负数/缺失不算', () => {
  assert.equal(ki.evaluateLowStock('2个', 5), true);
  assert.equal(ki.evaluateLowStock('0.5 kg', 2), true);
  assert.equal(ki.evaluateLowStock('500g', 501), true);
  assert.equal(ki.evaluateLowStock('5个', 5), false); // 等于不算
  assert.equal(ki.evaluateLowStock('6个', 5), false);
  assert.equal(ki.evaluateLowStock('2个', 0), false);
  assert.equal(ki.evaluateLowStock('2个', undefined), false);
  assert.equal(ki.evaluateLowStock('2个', null), false);
  assert.equal(ki.evaluateLowStock('2个', -3), false);
  assert.equal(ki.evaluateLowStock('2个', 'abc'), false);
  assert.equal(ki.evaluateLowStock('2个', Number.NaN), false);
});
await check('qty 无法解析 / 为 0 / 为负 → 不算低库存（即使 min_qty > 0）', () => {
  for (const qty of ['', '   ', '半瓶', '适量', '0个', '-2个', '−1袋', null, undefined]) {
    assert.equal(ki.evaluateLowStock(qty, 5), false, `qty=${String(qty)}`);
  }
});
await check('computePantryItem：缺 min_qty 归一为 0；min_qty 为字符串数字可容忍；原字段保留', () => {
  const a = ki.computePantryItem({ id: 'a', name: 'A', qty: '1个', expiry_date: '2026-12-23', extra: 'keep' }, TODAY);
  assert.equal(a.min_qty, 0);
  assert.equal(a.low_stock, false);
  assert.equal(a.status, 'soon');
  assert.equal(a.expiry_days, 3);
  assert.equal(a.extra, 'keep');
  const b = ki.computePantryItem({ id: 'b', name: 'B', qty: '1个', min_qty: '3' }, TODAY);
  assert.equal(b.min_qty, 3);
  assert.equal(b.low_stock, true);
  const c = ki.computePantryItem({ id: 'c', name: 'C', qty: '1个', min_qty: -2 }, TODAY);
  assert.equal(c.min_qty, 0);
  assert.equal(c.low_stock, false);
});

// ===========================================================================
section('5. 建议采购聚合（纯逻辑）');
// ===========================================================================
await check('单条建议数量：低库存 = min_qty*2 - 当前数量（小数/两位）；非低库存或异常 = 1', () => {
  assert.equal(ki.suggestedQtyForItem({ low_stock: true, min_qty: 5, qty: '2个' }), 8);
  assert.equal(ki.suggestedQtyForItem({ low_stock: true, min_qty: 2, qty: '0.5 kg' }), 3.5);
  assert.equal(ki.suggestedQtyForItem({ low_stock: true, min_qty: 0.3, qty: '0.1kg' }), 0.5);
  assert.equal(ki.suggestedQtyForItem({ low_stock: false, min_qty: 5, qty: '2个' }), 1);
  assert.equal(ki.suggestedQtyForItem({ low_stock: false, min_qty: 0, qty: '2个' }), 1);
  assert.equal(ki.suggestedQtyForItem({ low_stock: true, min_qty: 0, qty: '2个' }), 1);
});
await check('聚合：仅低库存/过期/临期入列；新鲜且不低库存、无到期且不低库存不入列', () => {
  const rows = [
    { id: 'fresh', name: '鸡蛋', qty: '10个', expiry_date: '2026-12-25', min_qty: 0 },
    { id: 'noexp', name: '盐', qty: '5袋', expiry_date: null, min_qty: 0 },
    { id: 'low-fresh', name: '大米', qty: '0.5 kg', expiry_date: '2027-01-10', min_qty: 2 },
    { id: 'exp', name: '酸奶', qty: '2盒', expiry_date: '2026-12-18', min_qty: 0 },
    { id: 'soon', name: '豆腐', qty: '半块', expiry_date: '2026-12-22', min_qty: 2 },
  ];
  const r = ki.computeKitchenInsights(rows, { today: TODAY });
  const names = r.shopping_suggestions.map((s) => s.name);
  assert.deepEqual(names, ['酸奶', '豆腐', '大米']);
  const byName = Object.fromEntries(r.shopping_suggestions.map((s) => [s.name, s]));
  assert.deepEqual(byName['酸奶']!.reasons, ['expired']);
  assert.deepEqual(byName['酸奶']!.reason_labels, ['已过期']);
  assert.equal(byName['酸奶']!.suggested_qty, 1);
  assert.equal(byName['酸奶']!.qty_text, '1 盒');
  assert.deepEqual(byName['豆腐']!.reasons, ['soon']);
  assert.equal(byName['豆腐']!.suggested_qty, 1);
  assert.equal(byName['豆腐']!.unit, null);
  assert.equal(byName['豆腐']!.qty_text, '1');
  assert.deepEqual(byName['大米']!.reasons, ['low_stock']);
  assert.equal(byName['大米']!.suggested_qty, 3.5);
  assert.equal(byName['大米']!.unit, 'kg');
  assert.equal(byName['大米']!.qty_text, '3.5 kg');
});
await check('同名合并：忽略首尾空白/大小写差异，原因并集、数量相加、item_ids 合并、max_risk 取最大', () => {
  const rows = [
    { id: 'm1', name: 'Milk ', qty: '2盒', expiry_date: '2026-12-23', min_qty: 5 }, // soon 65 + low → 8
    { id: 'm2', name: ' milk', qty: '1盒', expiry_date: '2027-01-10', min_qty: 2 }, // fresh 48 + low → 3
    { id: 'm3', name: 'MILK', qty: '10盒', expiry_date: '2026-12-19', min_qty: 0 }, // expired 91 → 1
  ];
  const r = ki.computeKitchenInsights(rows, { today: TODAY });
  assert.equal(r.shopping_suggestions.length, 1);
  const s = r.shopping_suggestions[0]!;
  assert.equal(s.name, 'Milk');
  assert.equal(s.normalized_name, 'milk');
  assert.equal(s.suggested_qty, 12);
  assert.equal(s.qty_text, '12 盒');
  assert.equal(s.source_count, 3);
  assert.deepEqual(s.item_ids, ['m1', 'm2', 'm3']);
  assert.deepEqual(s.reasons, ['expired', 'soon', 'low_stock']);
  assert.deepEqual(s.reason_labels, ['已过期', '即将过期', '库存不足']);
  assert.equal(s.max_risk, 91);
});
await check('排序：max_risk 降序，同分按归一化名称码点升序；输出确定性', () => {
  const rows = [
    { id: '1', name: '低风险', qty: '1', expiry_date: null, min_qty: 2 }, // low risk 5
    { id: '2', name: '中风险', qty: '1', expiry_date: '2027-01-10', min_qty: 2 }, // fresh low risk 26
    { id: '3', name: '高风险', qty: '1', expiry_date: '2026-12-18', min_qty: 0 }, // expired risk 92
    { id: '4', name: '乙', qty: '1', expiry_date: '2026-12-23', min_qty: 0 }, // soon risk 65
    { id: '5', name: '甲', qty: '1', expiry_date: '2026-12-23', min_qty: 0 }, // soon risk 65
  ];
  const r = ki.computeKitchenInsights(rows, { today: TODAY });
  // 码点序：乙(U+4E59) < 甲(U+7532)
  assert.deepEqual(r.shopping_suggestions.map((s) => s.name), ['高风险', '乙', '甲', '中风险', '低风险']);
  assert.equal(JSON.stringify(ki.computeKitchenInsights(rows, { today: TODAY })), JSON.stringify(r));
});
await check('汇总：total/expired/soon/low_stock 计数正确（低库存与到期状态相互独立）', () => {
  const r = ki.computeKitchenInsights(
    [
      { id: '1', name: '过期又低库存', qty: '1', expiry_date: '2026-12-18', min_qty: 3 },
      { id: '2', name: '临期且低库存', qty: '2', expiry_date: '2026-12-23', min_qty: 5 },
      { id: '3', name: '临期不低库存', qty: '9', expiry_date: '2026-12-23', min_qty: 5 },
      { id: '4', name: '新鲜低库存', qty: '1', expiry_date: '2026-12-24', min_qty: 2 },
      { id: '5', name: '新鲜', qty: '5', expiry_date: '2026-12-25', min_qty: 0 },
      { id: '6', name: '无到期低库存', qty: '1', expiry_date: null, min_qty: 2 },
      { id: '7', name: '无到期', qty: '5', expiry_date: 'bad', min_qty: 0 },
    ],
    { today: TODAY },
  );
  assert.deepEqual(r.summary, { total: 7, expired: 1, soon: 2, low_stock: 4 });
  // 汇总只包含约定字段
  assert.deepEqual(Object.keys(r.summary).sort(), ['expired', 'low_stock', 'soon', 'total']);
});

// ===========================================================================
// 集成部分：真实 Fastify + 临时 SQLite
// ===========================================================================
bootstrapAdmin();
const app = await buildApp();
const db = getDb();
const ADMIN_KEY = process.env['LIFEOS_ADMIN_KEY'] as string;
const ADMIN: Record<string, string> = { 'x-api-key': ADMIN_KEY };
const SECOND_KEY = 'second-member-key-for-kitchen-insights-check-0123456789abcdef';
const SECOND: Record<string, string> = { 'x-api-key': SECOND_KEY };
const adminRow = db.prepare(`SELECT id, name, role FROM members ORDER BY rowid ASC LIMIT 1`).get() as Json;
assert.ok(adminRow?.id, '管理员账号应已创建');

async function api(method: string, url: string, payload?: unknown, headers: Record<string, string> = ADMIN): Promise<Res> {
  const opts: Record<string, unknown> = { method, url, headers };
  if (payload !== undefined) opts['payload'] = payload;
  const res = await app.inject(opts as never);
  let body: Json = {};
  try {
    body = res.body ? (res.json() as Json) : {};
  } catch {
    body = { raw: res.body };
  }
  return { status: res.statusCode, body };
}

// ===========================================================================
section('6. 数据库：schema 新列 + 旧库幂等迁移');
// ===========================================================================
const pantryColInfo = (): Array<{ name: string; type: string; notnull: number; dflt_value: string | null }> =>
  db.prepare(`PRAGMA table_info(pantry_items)`).all() as Array<{ name: string; type: string; notnull: number; dflt_value: string | null }>;
const pantryColNames = (): string[] => pantryColInfo().map((c) => c.name);
const getPantry = (id: string): Json => db.prepare(`SELECT * FROM pantry_items WHERE id = ?`).get(id) as Json;

await check('schema.sql 新建库：pantry_items.min_qty 为 REAL NOT NULL DEFAULT 0', () => {
  const c = pantryColInfo().find((x) => x.name === 'min_qty');
  assert.ok(c, '应存在 min_qty 列');
  assert.equal(String(c!.type).toUpperCase(), 'REAL');
  assert.equal(c!.notnull, 1);
  assert.equal(String(c!.dflt_value), '0');
});

await check('旧库迁移：先删 min_qty 模拟旧表 + 旧列集合插入历史行 → migrateExtraColumns 补列；旧行保留、min_qty 回填 0', () => {
  db.exec(`ALTER TABLE pantry_items DROP COLUMN min_qty`);
  assert.ok(!pantryColNames().includes('min_qty'), '应已移除 min_qty，模拟旧库');
  const ts = '2025-06-01T00:00:00.000Z';
  db.prepare(
    `INSERT INTO pantry_items(id, owner_id, name, qty, category, expiry_date, location, note, created_at, updated_at)
     VALUES('pantry-legacy-1', ?, '旧库牛奶', '2盒', '乳品', '2026-12-22', '冷藏', '旧数据', ?, ?)`,
  ).run(adminRow.id, ts, ts);
  migrateExtraColumns(db);
  assert.ok(pantryColNames().includes('min_qty'), '迁移后应补出 min_qty');
  const legacy = getPantry('pantry-legacy-1');
  assert.equal(legacy.min_qty, 0);
  assert.equal(legacy.name, '旧库牛奶');
  assert.equal(legacy.qty, '2盒');
  assert.equal(legacy.category, '乳品');
  assert.equal(legacy.expiry_date, '2026-12-22');
  assert.equal(legacy.location, '冷藏');
  assert.equal(legacy.note, '旧数据');
  assert.equal(legacy.owner_id, adminRow.id);
  assert.equal(legacy.created_at, ts);
  assert.equal(legacy.updated_at, ts);
  assert.equal(legacy.deleted_at, null);
});

await check('迁移幂等：再次 migrateExtraColumns 不报错、不重复加列、不覆盖已有值、行数不变', () => {
  db.prepare(`UPDATE pantry_items SET min_qty = 4 WHERE id = 'pantry-legacy-1'`).run();
  const before = (db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c;
  migrateExtraColumns(db);
  migrateExtraColumns(db);
  assert.equal(pantryColInfo().filter((c) => c.name === 'min_qty').length, 1, 'min_qty 只能有一列');
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c, before);
  assert.equal(getPantry('pantry-legacy-1').min_qty, 4, '已有显式值不应被迁移覆盖');
  db.prepare(`DELETE FROM pantry_items WHERE id = 'pantry-legacy-1'`).run();
});

// ===========================================================================
section('7. 资源层：pantry-items 可写 min_qty');
// ===========================================================================
await check('resources.ts：pantry-items.fields 包含 min_qty（且保留原有 owner_id 留痕字段）', () => {
  const def = findResource('pantry-items');
  assert.ok(def, '应已注册 pantry-items');
  assert.ok(def!.fields.includes('min_qty'));
  assert.ok(def!.fields.includes('owner_id'));
  assert.equal(def!.visibility, 'shared', '不改变既有厨房共享可见性');
});

await check('PUT /api/pantry-items 写入 min_qty=3 → 落库；缺省 min_qty 的写入 → 默认 0', async () => {
  const ts = '2026-12-01T00:00:00.000Z';
  const put1 = await api('PUT', '/api/pantry-items', {
    id: 'pantry-res-1', name: '资源写入食材', qty: '1个', min_qty: 3, expiry_date: '2026-12-22', category: '乳品', location: '冷藏', note: 'n', updated_at: ts,
  });
  try {
    assert.ok([200, 201].includes(put1.status), JSON.stringify(put1.body));
    const row1 = getPantry('pantry-res-1');
    assert.equal(row1.min_qty, 3);
    assert.equal(row1.owner_id, adminRow.id);
    const put2 = await api('PUT', '/api/pantry-items', {
      id: 'pantry-res-2', name: '未填阈值食材', qty: '1个', updated_at: ts,
    });
    assert.ok([200, 201].includes(put2.status), JSON.stringify(put2.body));
    assert.equal(getPantry('pantry-res-2').min_qty, 0);
  } finally {
    db.prepare(`DELETE FROM pantry_items WHERE id IN ('pantry-res-1', 'pantry-res-2')`).run();
  }
});

// ===========================================================================
section('8. GET /api/kitchen-insights（鉴权、校验、共享可见性、汇总与建议）');
// ===========================================================================
// 第二成员（普通成员）：直接写入 members（api_key_hash = sha256(key)）
db.prepare(
  `INSERT INTO members (id, name, api_key_hash, role, joined_at, created_at, updated_at) VALUES (?, ?, ?, 'member', ?, ?, ?)`,
).run('m-second', '第二位成员', sha256(SECOND_KEY), '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z');
const SECOND_ID = 'm-second';

type Seed = {
  id: string;
  owner_id: string;
  name: string;
  qty: string | null;
  expiry_date: string | null;
  min_qty: number;
  category?: string | null;
  location?: string | null;
  note?: string | null;
  deleted_at?: string | null;
};
const SEEDS: Seed[] = [
  { id: 'p-expired', owner_id: adminRow.id, name: '酸奶', qty: '2盒', expiry_date: '2026-12-18', min_qty: 0, category: '乳品', location: '冷藏', note: '先喝' },
  { id: 'p-today', owner_id: adminRow.id, name: '菠菜', qty: '1把', expiry_date: '2026-12-20', min_qty: 3, category: '蔬菜' },
  { id: 'p-soon3', owner_id: SECOND_ID, name: '牛奶', qty: '2盒', expiry_date: '2026-12-23', min_qty: 5, category: '乳品', location: '冷藏' },
  { id: 'p-soon2', owner_id: SECOND_ID, name: '豆腐', qty: '半块', expiry_date: '2026-12-22', min_qty: 2, category: '豆制品' },
  { id: 'p-fresh', owner_id: adminRow.id, name: '鸡蛋', qty: '10个', expiry_date: '2026-12-25', min_qty: 0 },
  { id: 'p-low-fresh', owner_id: adminRow.id, name: '大米', qty: '0.5 kg', expiry_date: '2027-01-10', min_qty: 2, category: '主食' },
  { id: 'p-noexp', owner_id: adminRow.id, name: '盐', qty: '1袋', expiry_date: null, min_qty: 3, category: '调料' },
  { id: 'p-invalid-date', owner_id: adminRow.id, name: '蜂蜜', qty: '2瓶', expiry_date: '2026-02-30', min_qty: 0 },
  { id: 'p-zero', owner_id: adminRow.id, name: '白糖', qty: '0袋', expiry_date: '2026-12-22', min_qty: 4 },
  { id: 'p-neg', owner_id: adminRow.id, name: '醋', qty: '-2瓶', expiry_date: null, min_qty: 5 },
  { id: 'p-same-name-1', owner_id: SECOND_ID, name: '牛奶 ', qty: '1盒', expiry_date: '2026-12-30', min_qty: 2 },
  { id: 'p-boundary4', owner_id: adminRow.id, name: '面包', qty: '1个', expiry_date: '2026-12-24', min_qty: 0 },
  { id: 'p-deleted', owner_id: adminRow.id, name: '软删食材', qty: '0个', expiry_date: '2026-12-01', min_qty: 5, deleted_at: '2026-12-19T00:00:00.000Z' },
];
const seedTs = '2026-12-01T00:00:00.000Z';
for (const s of SEEDS) {
  db.prepare(
    `INSERT INTO pantry_items(id, owner_id, name, qty, min_qty, category, expiry_date, location, note, created_at, updated_at, deleted_at)
     VALUES(?,?,?,?,?,?,?,?,?,?,?,?)`,
  ).run(s.id, s.owner_id, s.name, s.qty, s.min_qty, s.category ?? null, s.expiry_date, s.location ?? null, s.note ?? null, seedTs, seedTs, s.deleted_at ?? null);
}
const LIVE_COUNT = SEEDS.filter((s) => !s.deleted_at).length; // 12

await check('鉴权：无 Key → 401；错误 Key → 401；GET 不写库', async () => {
  const countBefore = (db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c;
  const noKey = await api('GET', `/api/kitchen-insights?today=${TODAY}`, undefined, {});
  assert.equal(noKey.status, 401, JSON.stringify(noKey.body));
  const badKey = await api('GET', `/api/kitchen-insights?today=${TODAY}`, undefined, { 'x-api-key': 'wrong-key-0123456789' });
  assert.equal(badKey.status, 401, JSON.stringify(badKey.body));
  assert.equal((db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c, countBefore);
});

const R1 = await api('GET', `/api/kitchen-insights?today=${TODAY}`);
const R2 = await api('GET', `/api/kitchen-insights?today=${TODAY}`, undefined, SECOND);
const byId = (res: Res, id: string): Json => res.body.items.find((i: Json) => i.id === id);

await check('GET（管理员）→ 200：today 回显，items=12（软删排除），原字段完整保留并追加洞察字段', () => {
  assert.equal(R1.status, 200, JSON.stringify(R1.body));
  assert.equal(R1.body.today, TODAY);
  assert.equal(R1.body.items.length, LIVE_COUNT);
  assert.ok(!R1.body.items.some((i: Json) => i.id === 'p-deleted'), '软删食材不应出现');
  assert.ok(!R1.body.items.some((i: Json) => i.name === '软删食材'));
  const ids = R1.body.items.map((i: Json) => i.id).sort();
  assert.deepEqual(ids, SEEDS.filter((s) => !s.deleted_at).map((s) => s.id).sort());
  for (const it of R1.body.items) {
    assert.ok(['expired', 'soon', 'fresh', 'no_expiry'].includes(it.status), `status 非法：${it.id} ${it.status}`);
    assert.ok(it.expiry_days === null || Number.isInteger(it.expiry_days), `expiry_days 应为整数或 null：${it.id}`);
    assert.equal(typeof it.low_stock, 'boolean');
    assert.ok(Number.isInteger(it.risk) && it.risk >= 0 && it.risk <= 100, `risk 非法：${it.id} ${it.risk}`);
    assert.equal(typeof it.min_qty, 'number');
    // 旧协议 listRows 返回的资源字段（change_seq 仅新游标协议下发）
    for (const k of ['id', 'owner_id', 'name', 'qty', 'min_qty', 'category', 'expiry_date', 'location', 'note', 'created_at', 'updated_at', 'deleted_at']) {
      assert.ok(k in it, `${it.id} 缺原字段 ${k}`);
    }
  }
  const a = byId(R1, 'p-expired');
  assert.equal(a.name, '酸奶');
  assert.equal(a.qty, '2盒');
  assert.equal(a.category, '乳品');
  assert.equal(a.location, '冷藏');
  assert.equal(a.note, '先喝');
  assert.equal(a.expiry_date, '2026-12-18');
  assert.equal(a.owner_id, adminRow.id);
  assert.equal(a.status, 'expired');
  assert.equal(a.expiry_days, -2);
  assert.equal(a.risk, 92);
  assert.equal(a.low_stock, false);
});

await check('逐项断言：边界 0 天/3 天 soon、4 天 fresh、非法日期 no_expiry、0 与负数 qty 不算低库存', () => {
  const expectMap: Record<string, { status: string; days: number | null; risk: number; low: boolean }> = {
    'p-expired': { status: 'expired', days: -2, risk: 92, low: false },
    'p-today': { status: 'soon', days: 0, risk: 80, low: true },
    'p-soon3': { status: 'soon', days: 3, risk: 65, low: true },
    'p-soon2': { status: 'soon', days: 2, risk: 70, low: false },
    'p-fresh': { status: 'fresh', days: 5, risk: 58, low: false },
    'p-low-fresh': { status: 'fresh', days: 21, risk: 26, low: true },
    'p-noexp': { status: 'no_expiry', days: null, risk: 5, low: true },
    'p-invalid-date': { status: 'no_expiry', days: null, risk: 5, low: false },
    'p-zero': { status: 'soon', days: 2, risk: 70, low: false },
    'p-neg': { status: 'no_expiry', days: null, risk: 5, low: false },
    'p-same-name-1': { status: 'fresh', days: 10, risk: 48, low: true },
    'p-boundary4': { status: 'fresh', days: 4, risk: 60, low: false },
  };
  for (const [id, e] of Object.entries(expectMap)) {
    const it = byId(R1, id);
    assert.ok(it, `缺条目 ${id}`);
    assert.equal(it.status, e.status, `${id} status`);
    assert.equal(it.expiry_days, e.days, `${id} expiry_days`);
    assert.equal(it.risk, e.risk, `${id} risk`);
    assert.equal(it.low_stock, e.low, `${id} low_stock`);
  }
  assert.equal(byId(R1, 'p-invalid-date').expiry_date, '2026-02-30', '非法原值保留给客户端');
  assert.equal(byId(R1, 'p-neg').qty, '-2瓶');
});

await check('summary：{total:12, expired:1, soon:4, low_stock:5}', () => {
  assert.deepEqual(R1.body.summary, { total: 12, expired: 1, soon: 4, low_stock: 5 });
});

await check('第二成员（普通成员）与管理员看到同一批 shared 食材（含双方 owner 的记录），汇总一致', async () => {
  assert.equal(R2.status, 200, JSON.stringify(R2.body));
  assert.equal(R2.body.today, TODAY);
  assert.deepEqual(R2.body.summary, R1.body.summary);
  assert.deepEqual(R2.body.items.map((i: Json) => i.id).sort(), R1.body.items.map((i: Json) => i.id).sort());
  assert.deepEqual(R2.body.shopping_suggestions, R1.body.shopping_suggestions);
  // owner_id 只是留痕：双方记录均可见
  assert.ok(R2.body.items.some((i: Json) => i.id === 'p-expired' && i.owner_id === adminRow.id));
  assert.ok(R2.body.items.some((i: Json) => i.id === 'p-soon3' && i.owner_id === SECOND_ID));
  // 传 owner_id 查询参数不改变共享结果（不按 owner 过滤、也不泄漏额外数据）
  const spoof = await api('GET', `/api/kitchen-insights?today=${TODAY}&owner_id=${SECOND_ID}`, undefined, ADMIN);
  assert.equal(spoof.status, 200, JSON.stringify(spoof.body));
  assert.deepEqual(spoof.body.items.map((i: Json) => i.id).sort(), R1.body.items.map((i: Json) => i.id).sort());
});

await check('today 严格校验：缺省 → 当前北京时间日期；以下非法值全部 400 invalid_query', async () => {
  const noToday = await api('GET', '/api/kitchen-insights');
  assert.equal(noToday.status, 200, JSON.stringify(noToday.body));
  assert.equal(noToday.body.today, ki.todayYmdBeijing());
  assert.match(noToday.body.today, /^\d{4}-\d{2}-\d{2}$/);
  const bads = ['2026-02-30', '2026-13-01', '2026-12-1', '2026-1-01', 'abc', '', '2026-12-20T00:00:00Z', '20261220', '2026-12-20%20', '2027-02-29'];
  for (const bad of bads) {
    const res = await api('GET', `/api/kitchen-insights?today=${bad}`);
    assert.equal(res.status, 400, `today=${bad} → ${JSON.stringify(res.body)}`);
    assert.ok(JSON.stringify(res.body).includes('invalid_query'), `today=${bad} 应返回 invalid_query`);
  }
  // 重复查询参数（数组）也拒绝
  const dup = await api('GET', `/api/kitchen-insights?today=2026-12-20&today=2026-12-21`);
  assert.equal(dup.status, 400, JSON.stringify(dup.body));
  // 闰年合法日期接受
  const leap = await api('GET', '/api/kitchen-insights?today=2028-02-29');
  assert.equal(leap.status, 200, JSON.stringify(leap.body));
  assert.equal(leap.body.today, '2028-02-29');
  // 相对边界随 today 变化：以 2026-12-23 为今天 → 牛奶(12-23) 为当天临期（80），菠菜(12-20) 已过期 3 天（93）
  const shifted = await api('GET', '/api/kitchen-insights?today=2026-12-23');
  assert.equal(shifted.status, 200, JSON.stringify(shifted.body));
  assert.equal(byId(shifted, 'p-today').status, 'expired');
  assert.equal(byId(shifted, 'p-today').expiry_days, -3);
  assert.equal(byId(shifted, 'p-today').risk, 93);
  assert.equal(byId(shifted, 'p-soon3').status, 'soon');
  assert.equal(byId(shifted, 'p-soon3').expiry_days, 0);
  assert.equal(byId(shifted, 'p-soon3').risk, 80);
  assert.equal(byId(shifted, 'p-boundary4').status, 'soon');
  assert.equal(byId(shifted, 'p-boundary4').expiry_days, 1);
});

await check('shopping_suggestions：7 条，顺序按 max_risk 降序（同分按名称码点）；牛奶同名合并 8+3=11 盒，原因并集', () => {
  const s = R1.body.shopping_suggestions as Json[];
  assert.equal(s.length, 7);
  assert.deepEqual(s.map((x) => x.name), ['酸奶', '菠菜', '白糖', '豆腐', '牛奶', '大米', '盐']);
  assert.deepEqual(s.map((x) => x.max_risk), [92, 80, 70, 70, 65, 26, 5]);
  const get = (name: string): Json => s.find((x) => x.name === name)!;
  assert.deepEqual(get('酸奶'), {
    name: '酸奶', normalized_name: '酸奶', suggested_qty: 1, unit: '盒', qty_text: '1 盒',
    reasons: ['expired'], reason_labels: ['已过期'], item_ids: ['p-expired'], source_count: 1, max_risk: 92,
  });
  assert.deepEqual(get('菠菜').reasons, ['soon', 'low_stock']);
  assert.deepEqual(get('菠菜').reason_labels, ['即将过期', '库存不足']);
  assert.equal(get('菠菜').suggested_qty, 5); // 3*2 - 1
  assert.equal(get('菠菜').qty_text, '5 把');
  assert.equal(get('菠菜').max_risk, 80);
  assert.deepEqual(get('白糖').reasons, ['soon']); // qty=0 → 非低库存，但临期仍建议 1
  assert.equal(get('白糖').suggested_qty, 1);
  assert.equal(get('白糖').qty_text, '1 袋');
  assert.equal(get('白糖').unit, '袋');
  assert.deepEqual(get('豆腐').reasons, ['soon']); // qty='半块' 无法解析 → 非低库存
  assert.equal(get('豆腐').suggested_qty, 1);
  assert.equal(get('豆腐').unit, null);
  assert.equal(get('豆腐').qty_text, '1');
  assert.equal(get('牛奶').suggested_qty, 11); // (5*2-2) + (2*2-1) = 8 + 3
  assert.equal(get('牛奶').qty_text, '11 盒');
  assert.equal(get('牛奶').unit, '盒');
  assert.deepEqual([...get('牛奶').item_ids].sort(), ['p-same-name-1', 'p-soon3']);
  assert.equal(get('牛奶').source_count, 2);
  assert.deepEqual(get('牛奶').reasons, ['soon', 'low_stock']);
  assert.equal(get('牛奶').normalized_name, '牛奶');
  assert.equal(get('牛奶').max_risk, 65);
  assert.equal(get('大米').suggested_qty, 3.5); // 2*2 - 0.5
  assert.equal(get('大米').qty_text, '3.5 kg');
  assert.deepEqual(get('大米').reasons, ['low_stock']);
  assert.equal(get('盐').suggested_qty, 5); // 3*2 - 1
  assert.equal(get('盐').qty_text, '5 袋');
  assert.equal(get('盐').max_risk, 5);
  // 新鲜不低库存 / 无到期不低库存 / qty 为负且无到期 / 0 库存且不临期 都不入列
  for (const excluded of ['鸡蛋', '蜂蜜', '醋', '面包']) {
    assert.ok(!s.some((x) => x.name === excluded), `${excluded} 不应进入建议清单`);
  }
});

// ===========================================================================
section('9. POST /api/shopping/from-kitchen（参数校验、幂等、owner_id 留痕）');
// ===========================================================================
const shoppingRows = (): Json[] => db.prepare(`SELECT * FROM shopping_items ORDER BY rowid ASC`).all() as Json[];
const shopCount = (): number => (db.prepare(`SELECT COUNT(*) AS c FROM shopping_items`).get() as Json).c;

await check('鉴权：无 Key → 401；错误 Key → 401；未写库', async () => {
  const before = shopCount();
  const a = await api('POST', '/api/shopping/from-kitchen', { today: TODAY }, {});
  assert.equal(a.status, 401, JSON.stringify(a.body));
  const b = await api('POST', '/api/shopping/from-kitchen', { today: TODAY }, { 'x-api-key': 'wrong-key-0123456789' });
  assert.equal(b.status, 401, JSON.stringify(b.body));
  assert.equal(shopCount(), before);
});

await check('参数校验：非法 items/today/body → 400 invalid_body，且不写入任何购物项', async () => {
  const before = shopCount();
  const badBodies: unknown[] = [
    { items: [] },
    { items: 'not-array' },
    { items: [{}] },
    { items: [{ name: '' }] },
    { items: [{ name: '   ' }] },
    { items: [{ name: 'x'.repeat(201) }] },
    { items: [{ name: '合法', qty: { bad: 1 } }] },
    { items: [{ name: '合法', qty: 'x'.repeat(31) }] },
    { items: Array.from({ length: 101 }, (_, i) => ({ name: `批量${i}` })) },
    { items: [{ name: '合法' }], today: '2026-02-30' },
    { items: [{ name: '合法' }], today: '' },
    { items: [{ name: '合法' }], today: 20261220 },
    { items: [{ name: '合法' }], today: '2026-12-20T00:00:00Z' },
    { today: TODAY, items: null },
    [],
  ];
  for (const body of badBodies) {
    const res = await api('POST', '/api/shopping/from-kitchen', body);
    assert.equal(res.status, 400, `body=${JSON.stringify(body).slice(0, 80)} → ${JSON.stringify(res.body)}`);
    assert.ok(JSON.stringify(res.body).includes('invalid_body'), `应返回 invalid_body：${JSON.stringify(res.body)}`);
  }
  assert.equal(shopCount(), before, '校验失败不应写入购物项');
});

await check('默认（body 仅 today）：把 7 条建议写入共享 shopping_items，owner_id=管理员、added_by=管理员姓名、from_pantry=1、is_done=0、source_recipe_id=NULL', async () => {
  const res = await api('POST', '/api/shopping/from-kitchen', { today: TODAY });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.today, TODAY);
  assert.equal(res.body.added_count, 7);
  assert.equal(res.body.skipped_count, 0);
  assert.deepEqual(res.body.added.map((a: Json) => a.title), ['酸奶', '菠菜', '白糖', '豆腐', '牛奶', '大米', '盐']);
  assert.deepEqual(res.body.added.map((a: Json) => a.qty), ['1 盒', '5 把', '1 袋', '1', '11 盒', '3.5 kg', '5 袋']);
  const rows = shoppingRows();
  assert.equal(rows.length, 7);
  for (const row of rows) {
    assert.equal(row.owner_id, adminRow.id, `${row.title} owner_id 应为调用人`);
    assert.equal(row.added_by, adminRow.name);
    assert.equal(row.from_pantry, 1);
    assert.equal(row.is_done, 0);
    assert.equal(row.source_recipe_id, null);
    assert.equal(row.claimed_by, null);
    assert.equal(row.deleted_at, null);
    assert.ok(row.created_at && row.updated_at);
  }
  const milk = rows.find((r) => r.title === '牛奶')!;
  assert.equal(milk.qty, '11 盒');
  // 家庭共享：第二成员通过资源接口也能看到这些购物项
  const list = await api('GET', '/api/shopping', undefined, SECOND);
  assert.equal(list.status, 200, JSON.stringify(list.body));
  assert.equal(list.body.rows.length, 7);
});

await check('幂等：再次 POST 同样的 today → added_count=0、skipped_count=7（全部 already_in_shopping），购物表不增行', async () => {
  const before = shopCount();
  const res = await api('POST', '/api/shopping/from-kitchen', { today: TODAY });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.added_count, 0);
  assert.equal(res.body.skipped_count, 7);
  assert.deepEqual(res.body.added, []);
  assert.ok(res.body.skipped.every((s: Json) => s.reason === 'already_in_shopping'));
  assert.equal(shopCount(), before);
});

await check('显式 items：与已有未完成项同名（含空白/大小写）跳过、批内同名去重、新名称写入；qty 文本/数字规整', async () => {
  const res = await api('POST', '/api/shopping/from-kitchen', {
    items: [
      { name: '  酸奶 ' },
      { name: '苹果', qty: '3个' },
      { name: ' 苹果 ', qty: '5个' },
      { name: 'Banana', qty: 2 },
      { name: 'banana', qty: '1把' },
    ],
  });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.added_count, 2);
  assert.equal(res.body.skipped_count, 3);
  assert.deepEqual(res.body.added.map((a: Json) => a.title), ['苹果', 'Banana']);
  const rows = shoppingRows().filter((r) => ['苹果', 'Banana'].includes(r.title));
  assert.equal(rows.length, 2);
  const apple = rows.find((r) => r.title === '苹果')!;
  assert.equal(apple.qty, '3个');
  assert.equal(apple.from_pantry, 1);
  assert.equal(apple.owner_id, adminRow.id);
  const banana = rows.find((r) => r.title === 'Banana')!;
  assert.equal(banana.qty, '2'); // 数字 → 文本
  // 购物清单资源可见新项
  const list = await api('GET', '/api/shopping', undefined, ADMIN);
  assert.equal(list.status, 200, JSON.stringify(list.body));
  assert.ok(list.body.rows.some((i: Json) => i.title === '苹果'));
});

await check('已完成/已软删的购物项不阻塞：香蕉（done）与橙子（软删）可再次加入', async () => {
  const ts = '2026-12-19T00:00:00.000Z';
  db.prepare(
    `INSERT INTO shopping_items(id, owner_id, title, qty, added_by, is_done, from_pantry, created_at, updated_at) VALUES('shop-done', ?, '香蕉', '1把', ?, 1, 0, ?, ?)`,
  ).run(adminRow.id, adminRow.name, ts, ts);
  db.prepare(
    `INSERT INTO shopping_items(id, owner_id, title, qty, added_by, is_done, from_pantry, created_at, updated_at, deleted_at) VALUES('shop-del', ?, '橙子', '2个', ?, 0, 0, ?, ?, ?)`,
  ).run(adminRow.id, adminRow.name, ts, ts, ts);
  const res = await api('POST', '/api/shopping/from-kitchen', {
    today: TODAY,
    items: [{ name: '香蕉', qty: '2把' }, { name: '橙子' }, { name: '葡萄' }],
  });
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.added_count, 3);
  assert.equal(res.body.skipped_count, 0);
  const activeBanana = db.prepare(`SELECT * FROM shopping_items WHERE title='香蕉' AND is_done=0 AND deleted_at IS NULL`).all() as Json[];
  assert.equal(activeBanana.length, 1);
  assert.equal(activeBanana[0]!.qty, '2把');
  assert.equal(activeBanana[0]!.from_pantry, 1);
  const activeOrange = db.prepare(`SELECT * FROM shopping_items WHERE title='橙子' AND deleted_at IS NULL`).all() as Json[];
  assert.equal(activeOrange.length, 1, '软删的橙子不阻塞新加入');
});

await check('第二成员写入：owner_id 强制 = req.member.id（即使请求体伪造 owner_id），added_by 为调用人姓名；管理员可见该共享项', async () => {
  const res = await api(
    'POST',
    '/api/shopping/from-kitchen',
    { today: TODAY, items: [{ name: '成员二的购物项', qty: '2瓶', owner_id: adminRow.id, added_by: '伪造' }] },
    SECOND,
  );
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.added_count, 1);
  const row = db.prepare(`SELECT * FROM shopping_items WHERE title = '成员二的购物项'`).get() as Json;
  assert.ok(row, '应已写入');
  assert.equal(row.owner_id, SECOND_ID, 'owner_id 必须是调用人，不能由请求体指定');
  assert.equal(row.added_by, '第二位成员');
  assert.equal(row.qty, '2瓶');
  assert.equal(row.from_pantry, 1);
  const list = await api('GET', '/api/shopping', undefined, ADMIN);
  assert.equal(list.status, 200, JSON.stringify(list.body));
  assert.ok(list.body.rows.some((i: Json) => i.title === '成员二的购物项' && i.owner_id === SECOND_ID));
});

await check('POST 后 GET /api/kitchen-insights 不受购物清单影响（食材库存未被改写）', async () => {
  const before = {
    total: (db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c,
    minQtySum: (db.prepare(`SELECT COALESCE(SUM(min_qty), 0) AS s FROM pantry_items`).get() as Json).s,
  };
  const res = await api('GET', `/api/kitchen-insights?today=${TODAY}`);
  assert.equal(res.status, 200, JSON.stringify(res.body));
  assert.equal(res.body.items.length, LIVE_COUNT);
  assert.equal(res.body.summary.total, LIVE_COUNT);
  assert.deepEqual(
    {
      total: (db.prepare(`SELECT COUNT(*) AS c FROM pantry_items`).get() as Json).c,
      minQtySum: (db.prepare(`SELECT COALESCE(SUM(min_qty), 0) AS s FROM pantry_items`).get() as Json).s,
    },
    before,
  );
});

// ---- 收尾 ----
await app.close();
closeDb();
try {
  rmSync(tmpDir, { recursive: true, force: true });
} catch {
  /* 临时目录清理失败不影响结果 */
}

console.log(`\n=== 结果：${passed} 项通过，${failures.length} 项失败 ===`);
if (failures.length > 0) {
  for (const f of failures) console.error(`  - ${f}`);
}
process.exit(failures.length > 0 ? 1 : 0);
