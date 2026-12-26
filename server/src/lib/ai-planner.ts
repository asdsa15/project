/**
 * LifeOS §10 跨模块计划与厨房规划（二期）
 *
 * - 跨模块计划（旅行、搬家、入学）：输出步骤、日期、依赖、预算依据与待确认提案；
 *   预算金额严格由 SQL 按允许的同类历史支出计算，没有可比历史数据时留空并明确说明。
 * - 厨房计划：综合库存、临期食材、价格与家人主动共享的普通口味（严禁推断或调用任何健康/过敏/医疗信息）；
 *   程序扣除已有库存后生成购物清单，单位无法换算时标记 needs_unit_confirmation 提示人工确认。
 */
import type Database from 'better-sqlite3';
import { checkOutboundBoundary } from './ai-boundary.js';

type Db = Database.Database;

export type PlanScenario = 'trip' | 'moving' | 'enrollment';

export type CrossModulePlan = {
  scenario: PlanScenario;
  title: string;
  target_date: string;
  estimated_budget_yuan: number | null;
  budget_basis: string;
  steps: Array<{
    step_id: string;
    title: string;
    due_date: string;
    depends_on: string[];
  }>;
  proposed_actions: Array<{
    action_type: 'todo';
    title: string;
    due_date: string;
  }>;
};

function addDaysYmd(ymd: string, delta: number): string {
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return new Date(Date.UTC(y, m - 1, d) + delta * 86_400_000).toISOString().slice(0, 10);
}

function tableExists(db: Db, name: string): boolean {
  try {
    return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name);
  } catch {
    return false;
  }
}

/** §10 跨模块计划生成（预算由 SQL 同类历史支出推算，无可比数据时留空并说明） */
export function buildCrossModulePlan(
  db: Db,
  memberId: string,
  input: { scenario: PlanScenario; title: string; targetDate: string },
): CrossModulePlan {
  const kwMap: Record<PlanScenario, string[]> = {
    trip: ['旅行', '旅游', '机票', '酒店', '高铁'],
    moving: ['搬家', '物流', '纸箱', '保洁'],
    enrollment: ['入学', '学费', '教材', '校服'],
  };
  let estimatedBudgetYuan: number | null = null;
  let budgetBasis = '暂无同类历史支出记录，预算留空请人工填写。';

  if (tableExists(db, 'transactions')) {
    const kws = kwMap[input.scenario];
    const cond = kws.map(() => `(category LIKE ? OR note LIKE ?)`).join(' OR ');
    const params: unknown[] = [memberId];
    for (const k of kws) params.push(`%${k}%`, `%${k}%`);
    const rows = db
      .prepare(
        `SELECT amount FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
            AND type = 'expense' AND COALESCE(kind,'payment') NOT IN ('transfer','internal_move')
            AND (${cond})`,
      )
      .all(...params) as Array<{ amount: number }>;
    if (rows.length > 0) {
      const totalCents = rows.reduce((s, r) => s + Math.round((Number(r.amount) || 0) * 100), 0);
      estimatedBudgetYuan = Math.round(totalCents / rows.length) / 100;
      budgetBasis = `基于本人 ${rows.length} 笔同类历史支出均价计算（总计 ${(totalCents / 100).toFixed(2)} 元）。`;
    }
  }

  const templates: Record<PlanScenario, Array<{ id: string; title: string; offsetDays: number; deps: string[] }>> = {
    trip: [
      { id: 's1', title: '确认出行日期与同行人空闲时间', offsetDays: -14, deps: [] },
      { id: 's2', title: '预订交通与住宿', offsetDays: -10, deps: ['s1'] },
      { id: 's3', title: '整理行李清单并检查物品', offsetDays: -2, deps: ['s2'] },
    ],
    moving: [
      { id: 's1', title: '清点家具与打包物料', offsetDays: -10, deps: [] },
      { id: 's2', title: '预约搬家车辆与时间', offsetDays: -7, deps: ['s1'] },
      { id: 's3', title: '办理水电燃气与宽带迁移', offsetDays: -3, deps: ['s2'] },
    ],
    enrollment: [
      { id: 's1', title: '核对学校通知与所需日常文具清单', offsetDays: -14, deps: [] },
      { id: 's2', title: '采购书包文具与生活用品', offsetDays: -7, deps: ['s1'] },
      { id: 's3', title: '确认报到日程与交通路线', offsetDays: -2, deps: ['s2'] },
    ],
  };

  const steps = templates[input.scenario].map((t) => ({
    step_id: t.id,
    title: `${input.title}：${t.title}`,
    due_date: addDaysYmd(input.targetDate, t.offsetDays),
    depends_on: t.deps,
  }));

  return {
    scenario: input.scenario,
    title: input.title,
    target_date: input.targetDate,
    estimated_budget_yuan: estimatedBudgetYuan,
    budget_basis: budgetBasis,
    steps,
    proposed_actions: steps.map((s) => ({
      action_type: 'todo' as const,
      title: s.title,
      due_date: s.due_date,
    })),
  };
}

/* -------------------------------------------------------------------------- */
/* §10 厨房计划：扣除已有库存 + 不可换算单位人工确认 + 零健康数据              */
/* -------------------------------------------------------------------------- */

export type IngredientRequirement = {
  name: string;
  qty: number;
  unit: string;
};

export type ShoppingListEntry = {
  name: string;
  need_qty: number | null;
  unit: string;
  in_pantry_raw: string | null;
  needs_unit_confirmation: boolean;
  reason: string;
};

const WEIGHT_TO_G: Record<string, number> = { g: 1, 克: 1, kg: 1000, 千克: 1000, 斤: 500 };
const VOL_TO_ML: Record<string, number> = { ml: 1, 毫升: 1, l: 1000, 升: 1000 };
const COUNT_UNITS = new Set(['个', '只', '颗', '根', '袋', '盒', '瓶', '把', '份']);

function parseQtyUnit(raw: string | null | undefined): { qty: number; unit: string } | null {
  const s = String(raw ?? '').trim();
  const m = /^(\d+(?:\.\d+)?)\s*([^\d\s]+)$/.exec(s);
  if (!m) return null;
  const qty = Number(m[1]);
  const unit = m[2]!.toLowerCase();
  return Number.isFinite(qty) && qty >= 0 ? { qty, unit } : null;
}

function convertUnit(qty: number, fromUnit: string, toUnit: string): number | null {
  const f = fromUnit.toLowerCase();
  const t = toUnit.toLowerCase();
  if (f === t) return qty;
  if (WEIGHT_TO_G[f] && WEIGHT_TO_G[t]) return (qty * WEIGHT_TO_G[f]!) / WEIGHT_TO_G[t]!;
  if (VOL_TO_ML[f] && VOL_TO_ML[t]) return (qty * VOL_TO_ML[f]!) / VOL_TO_ML[t]!;
  if (COUNT_UNITS.has(f) && COUNT_UNITS.has(t) && f === t) return qty;
  return null;
}

export function buildKitchenPlan(
  db: Db,
  input: {
    requiredIngredients: IngredientRequirement[];
    sharedOrdinaryTastes?: string[];
    nowMs?: number;
  },
): {
  expiring_priority: Array<{ name: string; expiry_date: string }>;
  applied_tastes: string[];
  shopping_list: ShoppingListEntry[];
} {
  const nowMs = input.nowMs ?? Date.now();
  const today = new Date(nowMs + 8 * 3_600_000).toISOString().slice(0, 10);
  const in3 = addDaysYmd(today, 3);

  // 严禁任何健康/过敏/医疗内容进入厨房规划（仅保留普通口味）
  const appliedTastes = (input.sharedOrdinaryTastes ?? []).filter((t) => checkOutboundBoundary(t).allowed);

  const pantryRows = tableExists(db, 'pantry_items')
    ? (db
        .prepare(`SELECT name, qty, expiry_date FROM pantry_items WHERE deleted_at IS NULL`)
        .all() as Array<{ name: string; qty: string | null; expiry_date: string | null }>)
    : [];

  const expiringPriority = pantryRows
    .filter((p) => p.expiry_date && p.expiry_date >= today && p.expiry_date <= in3)
    .map((p) => ({ name: p.name, expiry_date: p.expiry_date! }));

  const shoppingList: ShoppingListEntry[] = [];
  for (const req of input.requiredIngredients) {
    const match = pantryRows.find((p) => p.name.trim().toLowerCase() === req.name.trim().toLowerCase());
    if (!match) {
      shoppingList.push({
        name: req.name,
        need_qty: req.qty,
        unit: req.unit,
        in_pantry_raw: null,
        needs_unit_confirmation: false,
        reason: '库存无此食材，需采购',
      });
      continue;
    }
    const parsed = parseQtyUnit(match.qty);
    if (!parsed) {
      shoppingList.push({
        name: req.name,
        need_qty: req.qty,
        unit: req.unit,
        in_pantry_raw: match.qty,
        needs_unit_confirmation: true,
        reason: `已有库存「${match.qty ?? '未标数量'}」无法自动解析单位，请人工确认需补购数量`,
      });
      continue;
    }
    const converted = convertUnit(parsed.qty, parsed.unit, req.unit);
    if (converted === null) {
      shoppingList.push({
        name: req.name,
        need_qty: req.qty,
        unit: req.unit,
        in_pantry_raw: match.qty,
        needs_unit_confirmation: true,
        reason: `库存单位（${parsed.unit}）与需求单位（${req.unit}）无法换算，请人工确认`,
      });
      continue;
    }
    const remaining = Math.round((req.qty - converted) * 100) / 100;
    if (remaining > 0) {
      shoppingList.push({
        name: req.name,
        need_qty: remaining,
        unit: req.unit,
        in_pantry_raw: match.qty,
        needs_unit_confirmation: false,
        reason: `已扣除库存 ${match.qty}，还需补购 ${remaining}${req.unit}`,
      });
    }
  }

  return {
    expiring_priority: expiringPriority,
    applied_tastes: appliedTastes,
    shopping_list: shoppingList,
  };
}
