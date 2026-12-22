/**
 * LifeOS v1.6 大件资产洞察（纯函数，不依赖数据库/时钟/网络；所有结果对同一输入确定）。
 *
 * 折旧方法（useful_life_months 以「月」为寿命单位，金额四舍五入到分）：
 *  - straight_line     直线法：每月 (原价 - 残值) / 寿命月数；最后一个月吸收分位尾差。
 *  - double_declining  双倍余额递减法：月折旧率 2 / 寿命月数，按月初账面净值计提；
 *                      当「剩余可折旧额 / 剩余月数」大于当月双倍余额折旧时切换为直线摊销
 *                      （国内会计准则「到期前两年内改为直线法」的通用化），保证期末恰好到残值。
 *  - sum_of_years      年数总和法：按年权重（寿命年数、寿命年数-1、…、1）分摊可折旧额；
 *                      不足整年的最后一年按实际月数均摊该年权重。例：36 个月 → 权重 3:2:1，
 *                      首年每月 = 可折旧额 × 3/6 ÷ 12。
 *
 * 口径：
 *  - 购入当月起按月计提；「已折旧/账面净值」截至上一个已结束月份（elapsed = 当前月 - 购入月，
 *    夹取到 [0, 寿命]）；「本月折旧」是当前自然月的计划折旧额（未开始/已提完为 0）。
 *  - 购入日期晚于 asOf → 未开始：账面净值 = 原价，累计折旧 = 0，本月折旧 = 0。
 *  - 寿命为空/<=0/非数 → 视为无效寿命：不生成计划、不计提（账面净值 = 原价），warnings 标注。
 *  - 残值 < 0 → 夹取为 0；残值 > 原价 → 夹取为原价（可折旧额为 0）；warnings 标注。
 *  - 价格非数/负数 → 视为 0。方法缺失/为空 → 默认直线法（旧数据兼容，不算错误）；非空但非法 → 回退直线法并在 warnings 标注。
 *
 * 保修状态（warranty_expiry + warranty_remind_days）：
 *  - none     未填保修到期日或日期非法
 *  - expired  warranty_expiry < asOf（days_remaining 为负，days_overdue 为已过天数）
 *  - upcoming asOf <= warranty_expiry <= asOf + N 天（到期当日剩余 0 天，仍算 upcoming）
 *  - ok       warranty_expiry > asOf + N 天
 *  - N = warranty_remind_days：空/非数 → 默认 30；负数 → 0；天数向下取整。
 */
import { shanghaiToday } from './recurring.js';

export const DEPRECIATION_METHODS = ['straight_line', 'double_declining', 'sum_of_years'] as const;
export type DepreciationMethod = (typeof DEPRECIATION_METHODS)[number];

export const DEPRECIATION_METHOD_LABELS: Readonly<Record<DepreciationMethod, string>> = {
  straight_line: '直线法',
  double_declining: '双倍余额递减法',
  sum_of_years: '年数总和法',
};

export const WARRANTY_STATUSES = ['upcoming', 'expired', 'ok', 'none'] as const;
export type WarrantyStatus = (typeof WARRANTY_STATUSES)[number];

export const WARRANTY_STATUS_LABELS: Readonly<Record<WarrantyStatus, string>> = {
  upcoming: '即将到期',
  expired: '已过期',
  ok: '保修中',
  none: '无保修',
};

export const DEFAULT_DEPRECIATION_METHOD: DepreciationMethod = 'straight_line';
export const DEFAULT_WARRANTY_REMIND_DAYS = 30;

const DAY_MS = 86_400_000;
const YMD_RE = /^(\d{4})-(\d{2})-(\d{2})$/;

export type Ymd = { y: number; m: number; d: number };

/** 严格解析 YYYY-MM-DD（允许带时间后缀的 ISO 字符串，取前 10 位）；非法日期返回 null。 */
export function parseYmd(value: unknown): Ymd | null {
  if (typeof value !== 'string') return null;
  const m = YMD_RE.exec(value.trim().slice(0, 10));
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (y < 1900 || y > 9999 || mo < 1 || mo > 12 || d < 1) return null;
  const daysInMonth = new Date(Date.UTC(y, mo, 0)).getUTCDate();
  if (d > daysInMonth) return null;
  return { y, m: mo, d };
}

export function formatYmd(value: Ymd): string {
  return `${String(value.y).padStart(4, '0')}-${String(value.m).padStart(2, '0')}-${String(value.d).padStart(2, '0')}`;
}

function ymdToUtcMs(value: Ymd): number {
  return Date.UTC(value.y, value.m - 1, value.d);
}

/** 把 YYYY-MM-DD 规整为规范字符串；非法返回 null。 */
export function normalizeYmd(value: unknown): string | null {
  const parsed = parseYmd(value);
  return parsed ? formatYmd(parsed) : null;
}

/** 北京时间的今天（YYYY-MM-DD），与服务端其它日界逻辑（recurring.shanghaiToday）一致。 */
export function todayYmdShanghai(now: Date = new Date()): string {
  return shanghaiToday(now).ymd;
}

/**
 * 解析 asOf/today：合法 YYYY-MM-DD 原样返回；Date 按北京时间（UTC+8）取日期；
 * 其它/缺省 → 当前北京时间日期。
 */
export function resolveTodayYmd(value?: string | Date | null, now: Date = new Date()): string {
  if (typeof value === 'string') {
    const normalized = normalizeYmd(value);
    if (normalized) return normalized;
  } else if (value instanceof Date && Number.isFinite(value.getTime())) {
    return shanghaiToday(value).ymd;
  }
  return shanghaiToday(now).ymd;
}

/** 两个年月之间相差的月数（to - from）。 */
export function monthDiff(from: Ymd, to: Ymd): number {
  return (to.y - from.y) * 12 + (to.m - from.m);
}

function toFiniteNumber(value: unknown, fallback = 0): number {
  if (typeof value === 'number') return Number.isFinite(value) ? value : fallback;
  if (typeof value === 'string' && value.trim() !== '') {
    const n = Number(value.trim());
    return Number.isFinite(n) ? n : fallback;
  }
  return fallback;
}

/** 四舍五入到分，消除 -0。 */
export function round2(value: number): number {
  if (!Number.isFinite(value)) return 0;
  const r = Math.round((value + Number.EPSILON) * 100) / 100;
  return Object.is(r, -0) ? 0 : r;
}

function clamp(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value));
}

/** 规整折旧方法；缺失/为空默认直线法（不算回退）；非空但非法回退直线法并标记 fallback。 */
export function normalizeDepreciationMethod(value: unknown): {
  method: DepreciationMethod;
  requested: string;
  fallback: boolean;
} {
  const requested = typeof value === 'string' ? value.trim() : '';
  if (requested === '') {
    return { method: DEFAULT_DEPRECIATION_METHOD, requested: '', fallback: false };
  }
  if ((DEPRECIATION_METHODS as readonly string[]).includes(requested)) {
    return { method: requested as DepreciationMethod, requested, fallback: false };
  }
  return { method: DEFAULT_DEPRECIATION_METHOD, requested, fallback: true };
}

export type DepreciationMonth = {
  /** 第几个折旧月，从 1 开始 */
  month: number;
  /** 该折旧月所属自然月 YYYY-MM */
  period: string;
  opening_value: number;
  depreciation: number;
  accumulated_depreciation: number;
  closing_value: number;
};

export type DepreciationInput = {
  purchase_price?: unknown;
  purchase_date?: unknown;
  useful_life_months?: unknown;
  salvage_value?: unknown;
  depreciation_method?: unknown;
  /** 评估日（YYYY-MM-DD 或 Date；缺省为当前北京时间日期） */
  today?: string | Date | null;
};

export type DepreciationResult = {
  /** 实际采用的方法（非法输入时为回退后的 straight_line） */
  method: DepreciationMethod;
  requested_method: string;
  method_fallback: boolean;
  purchase_price: number;
  salvage_value: number;
  useful_life_months: number;
  purchase_date: string;
  as_of: string;
  started: boolean;
  months_elapsed: number;
  months_remaining: number;
  total_depreciable: number;
  accumulated_depreciation: number;
  current_book_value: number;
  this_month_depreciation: number;
  /** 已折旧进度 0..1（可折旧额为 0 时为 0） */
  progress: number;
  /** 已持有天数（含首日，至少 1、最多 36500） */
  days_used: number;
  /** 日均成本（沿用旧页面口径：(原价 - 残值) / 已持有天数） */
  daily_cost: number;
  schedule: DepreciationMonth[];
  warnings: string[];
};

function addMonthsToYm(y: number, m: number, offset: number): { y: number; m: number } {
  const total = y * 12 + (m - 1) + offset;
  return { y: Math.floor(total / 12), m: (total % 12) + 1 };
}

function ymString(y: number, m: number): string {
  return `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}`;
}

/**
 * 计算月度折旧计划。约束：返回的 schedule 长度恒为有效寿命月数；
 * 每月折旧 >= 0，closing_value 逐月不增且恒 >= 残值；最后一个月 closing_value == 残值。
 */
export function computeDepreciation(input: DepreciationInput): DepreciationResult {
  const warnings: string[] = [];

  const methodInfo = normalizeDepreciationMethod(input.depreciation_method);
  if (methodInfo.fallback) warnings.push('invalid_method');

  const rawPrice = toFiniteNumber(input.purchase_price, NaN);
  let price = 0;
  if (!Number.isFinite(rawPrice) || rawPrice < 0) {
    warnings.push('invalid_price');
    price = 0;
  } else {
    price = round2(rawPrice);
  }

  const rawSalvage = toFiniteNumber(input.salvage_value, 0);
  const clampedSalvage = clamp(round2(rawSalvage), 0, price);
  if (rawSalvage < 0 || rawSalvage > price) warnings.push('salvage_clamped');
  const salvage = clampedSalvage;
  const base = round2(price - salvage);

  const rawLife = toFiniteNumber(input.useful_life_months, NaN);
  let life = 0;
  if (!Number.isFinite(rawLife) || rawLife < 1) {
    if (input.useful_life_months !== undefined && input.useful_life_months !== null && input.useful_life_months !== '') {
      warnings.push('invalid_life');
    } else {
      warnings.push('missing_life');
    }
    life = 0;
  } else {
    life = Math.floor(rawLife);
  }

  const purchase = parseYmd(input.purchase_date);
  if (!purchase) warnings.push('invalid_purchase_date');
  const purchaseDate = purchase ? formatYmd(purchase) : '';

  const asOfStr = resolveTodayYmd(input.today ?? null);
  const asOf = parseYmd(asOfStr)!;

  let isFuture = false;
  if (purchase && ymdToUtcMs(purchase) > ymdToUtcMs(asOf)) {
    isFuture = true;
    warnings.push('future_purchase_date');
  }

  // ---- 生成计划 ----
  const schedule: DepreciationMonth[] = [];
  if (purchase && life > 0) {
    const perMonth = computeWeightedMonthly(methodInfo.method, price, salvage, life);
    let accumulated = 0;
    for (let i = 0; i < life; i += 1) {
      const opening = round2(price - accumulated);
      let dep = i === life - 1 ? round2(base - accumulated) : round2(perMonth[i] ?? 0);
      dep = clamp(dep, 0, round2(base - accumulated));
      dep = round2(dep);
      accumulated = round2(accumulated + dep);
      const ym = addMonthsToYm(purchase.y, purchase.m, i);
      schedule.push({
        month: i + 1,
        period: ymString(ym.y, ym.m),
        opening_value: opening,
        depreciation: dep,
        accumulated_depreciation: accumulated,
        closing_value: round2(price - accumulated),
      });
    }
  }

  // ---- 截至 asOf 的账面状态 ----
  const rawElapsed = purchase ? monthDiff(purchase, asOf) : 0;
  const started = !!purchase && !isFuture;
  const monthsElapsed = started && life > 0 ? clamp(rawElapsed, 0, life) : 0;
  const accumulatedDepreciation = monthsElapsed > 0 ? (schedule[monthsElapsed - 1]?.accumulated_depreciation ?? 0) : 0;
  const currentBookValue = round2(price - accumulatedDepreciation);
  const thisMonthDepreciation = started && monthsElapsed < life ? (schedule[monthsElapsed]?.depreciation ?? 0) : 0;
  const monthsRemaining = started && life > 0 ? Math.max(0, life - monthsElapsed) : life;

  const rawDays = purchase ? Math.floor((ymdToUtcMs(asOf) - ymdToUtcMs(purchase)) / DAY_MS) : 0;
  const daysUsed = clamp(rawDays, 1, 36500);
  const dailyCost = round2((price - salvage) / daysUsed);
  const progress = base > 0 ? clamp(accumulatedDepreciation / base, 0, 1) : 0;

  return {
    method: methodInfo.method,
    requested_method: methodInfo.requested,
    method_fallback: methodInfo.fallback,
    purchase_price: price,
    salvage_value: salvage,
    useful_life_months: life,
    purchase_date: purchaseDate,
    as_of: asOfStr,
    started,
    months_elapsed: monthsElapsed,
    months_remaining: monthsRemaining,
    total_depreciable: base,
    accumulated_depreciation: accumulatedDepreciation,
    current_book_value: currentBookValue,
    this_month_depreciation: thisMonthDepreciation,
    progress: round2(progress * 10000) / 10000,
    days_used: daysUsed,
    daily_cost: dailyCost,
    schedule,
    warnings,
  };
}

/**
 * 返回每个折旧月的「未取整」折旧额（长度 = life）。
 * 取整与尾差吸收在 computeDepreciation 中统一处理。
 */
function computeWeightedMonthly(method: DepreciationMethod, price: number, salvage: number, life: number): number[] {
  const base = round2(price - salvage);
  const out: number[] = new Array(life).fill(0);
  if (base <= 0) return out;

  if (method === 'straight_line') {
    out.fill(base / life);
    return out;
  }

  if (method === 'double_declining') {
    let opening = price;
    for (let i = 0; i < life; i += 1) {
      const remainingMonths = life - i;
      const remainingDep = Math.max(0, opening - salvage);
      if (remainingDep <= 0) {
        out[i] = 0;
        continue;
      }
      const ddb = opening * (2 / life);
      const straight = remainingDep / remainingMonths;
      const dep = Math.min(remainingDep, Math.max(ddb, straight));
      // 用与 computeDepreciation 相同的「分位取整 + 尾差吸收」推进 opening，保证计划一致
      const rounded = i === life - 1 ? remainingDep : round2(dep);
      out[i] = rounded;
      opening = round2(opening - rounded);
    }
    return out;
  }

  // sum_of_years：年权重按整年/最后不足一年分摊
  const years = life / 12;
  const weights: number[] = [];
  let remaining = life;
  let yearIndex = 0;
  while (remaining > 0) {
    const count = Math.min(12, remaining);
    const yearWeight = years - yearIndex;
    for (let k = 0; k < count; k += 1) weights.push(yearWeight / count);
    remaining -= count;
    yearIndex += 1;
  }
  const sumWeights = weights.reduce((s, w) => s + w, 0);
  for (let i = 0; i < life; i += 1) {
    out[i] = sumWeights > 0 ? (base * (weights[i] ?? 0)) / sumWeights : 0;
  }
  return out;
}

// ============================================================
// 保修 / 到期状态
// ============================================================

export type WarrantyInput = {
  warranty_expiry?: unknown;
  warranty_remind_days?: unknown;
  today?: string | Date | null;
};

export type WarrantyResult = {
  status: WarrantyStatus;
  expiry: string | null;
  remind_days: number;
  /** 距到期天数：正数=还剩，0=今天到期，负数=已过期；none 时为 null */
  days_remaining: number | null;
  /** 已过期天数（未过期为 0；none 时为 null） */
  days_overdue: number | null;
  label: string;
};

/** 规整提前提醒天数：空/非数 → 30；负数 → 0；向下取整。 */
export function normalizeRemindDays(value: unknown): number {
  const raw = toFiniteNumber(value, NaN);
  if (!Number.isFinite(raw)) return DEFAULT_WARRANTY_REMIND_DAYS;
  return Math.max(0, Math.floor(raw));
}

export function computeWarrantyStatus(input: WarrantyInput): WarrantyResult {
  const remindDays = normalizeRemindDays(input.warranty_remind_days);
  const expiry = parseYmd(input.warranty_expiry);
  if (!expiry) {
    return {
      status: 'none',
      expiry: null,
      remind_days: remindDays,
      days_remaining: null,
      days_overdue: null,
      label: WARRANTY_STATUS_LABELS.none,
    };
  }
  const today = parseYmd(resolveTodayYmd(input.today ?? null))!;
  const diffDays = Math.round((ymdToUtcMs(expiry) - ymdToUtcMs(today)) / DAY_MS);
  let status: WarrantyStatus;
  if (diffDays < 0) status = 'expired';
  else if (diffDays <= remindDays) status = 'upcoming';
  else status = 'ok';
  return {
    status,
    expiry: formatYmd(expiry),
    remind_days: remindDays,
    days_remaining: diffDays,
    days_overdue: diffDays < 0 ? -diffDays : 0,
    label: WARRANTY_STATUS_LABELS[status],
  };
}

// ============================================================
// 组合：单资产洞察（路由与测试共用）
// ============================================================

export type AssetInsightInput = {
  purchase_price?: unknown;
  purchase_date?: unknown;
  useful_life_months?: unknown;
  salvage_value?: unknown;
  depreciation_method?: unknown;
  warranty_expiry?: unknown;
  warranty_remind_days?: unknown;
  warranty_notes?: unknown;
  today?: string | Date | null;
};

export type AssetInsight = {
  depreciation: DepreciationResult;
  warranty: WarrantyResult;
  warranty_notes: string | null;
};

export function computeAssetInsight(asset: AssetInsightInput): AssetInsight {
  const today = asset.today ?? null;
  const notes = typeof asset.warranty_notes === 'string' && asset.warranty_notes.trim() !== ''
    ? asset.warranty_notes.trim()
    : null;
  return {
    depreciation: computeDepreciation({
      purchase_price: asset.purchase_price,
      purchase_date: asset.purchase_date,
      useful_life_months: asset.useful_life_months,
      salvage_value: asset.salvage_value,
      depreciation_method: asset.depreciation_method,
      today,
    }),
    warranty: computeWarrantyStatus({
      warranty_expiry: asset.warranty_expiry,
      warranty_remind_days: asset.warranty_remind_days,
      today,
    }),
    warranty_notes: notes,
  };
}
