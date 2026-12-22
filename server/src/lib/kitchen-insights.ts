/**
 * LifeOS v1.6 食材库存智能预警（纯逻辑，无 IO，可独立单测）
 *
 * 口径（与前端 app/lib/utils/kitchen_insights.dart 保持一致）：
 *  - 日期一律按北京时间（UTC+8，无夏令时）的 YYYY-MM-DD 计算；非法/缺失到期日归为 no_expiry，不抛错。
 *  - status：expiry_days < 0 → expired；0..3 → soon（含今天，soon ≤ 3 天）；> 3 → fresh；无有效日期 → no_expiry。
 *    expiry_days = 到期日 - today（天）；已过期时为负（已过期 N 天）；无有效日期为 null。
 *  - 低库存：min_qty > 0，且 qty 自由文本能安全提取出正数且 当前数量 < min_qty。
 *    qty 无法解析 / 为 0 / 为负 → 一律不算低库存（min_qty 为 0/缺失/非法同理不算）。
 *  - 风险分 risk（0-100 整数，确定性）：
 *      已过期  90 + min(10, 过期天数)           → 91..100（越久越高，封顶 100）
 *      临期    80 - 剩余天数 * 5                → 今天 80 / 1天 75 / 2天 70 / 3天 65
 *      新鲜    60 - (剩余天数 - 4) * 2，下限 10 → 4天 60，逐日 -2，第 29 天起 10
 *      无到期  5（固定较低）
 *  - 建议采购：低库存 / 已过期 / 即将过期 的未删除条目（“未消耗”在本模型里即库存仍存在且未软删）；
 *    同名（NFKC + 去首尾空白 + 合并空白 + 小写）去重合并，原因取并集；
 *    单条建议数量：低库存且可算出数量时 = round2(min_qty * 2 - 当前数量)，结果 <= 0 时取 1；否则取 1；
 *    同名多条的建议数量相加（round2）。排序：max_risk 降序 → 名称码点升序（稳定确定）。
 */
export const PANTRY_SOON_DAYS = 3;
export const RISK_FRESH_FLOOR = 10;
export const RISK_NO_EXPIRY = 5;

export type PantryStatus = 'expired' | 'soon' | 'fresh' | 'no_expiry';
export type SuggestionReason = 'expired' | 'soon' | 'low_stock';

export const PANTRY_STATUSES: PantryStatus[] = ['expired', 'soon', 'fresh', 'no_expiry'];
export const SUGGESTION_REASONS: SuggestionReason[] = ['expired', 'soon', 'low_stock'];
export const SUGGESTION_REASON_LABELS: Record<SuggestionReason, string> = {
  expired: '已过期',
  soon: '即将过期',
  low_stock: '库存不足',
};

export interface KitchenInsightsOptions {
  /** 指定“今天”：严格 YYYY-MM-DD 字符串 / Date / 毫秒时间戳；非法或缺失时回退到当前北京时间日期。 */
  today?: string | Date | number | null;
}

/** 原始食材行 + 洞察字段（原字段全部保留）。 */
export type PantryInsightItem = Record<string, unknown> & {
  status: PantryStatus;
  expiry_days: number | null;
  low_stock: boolean;
  risk: number;
  min_qty: number;
};

export interface ShoppingSuggestion {
  /** 展示名（合并组内首条原始名称去首尾空白）。 */
  name: string;
  /** 归一化名称（去重键）。 */
  normalized_name: string;
  /** 建议购买数量（数字，最多两位小数；同名合并组内相加）。 */
  suggested_qty: number;
  /** 从原 qty 文本中提取的单位文本（可空，仅展示参考）。 */
  unit: string | null;
  /** 可直接写入购物项的文本，如 "8 个" / "1.5 kg" / "1"。 */
  qty_text: string;
  /** 触发原因（固定顺序：expired, soon, low_stock）。 */
  reasons: SuggestionReason[];
  /** 原因中文标签（与 reasons 一一对应）。 */
  reason_labels: string[];
  /** 合并进本建议的食材 id 列表。 */
  item_ids: string[];
  /** 合并的食材条数。 */
  source_count: number;
  /** 合并组内最大到期风险分。 */
  max_risk: number;
}

export interface KitchenSummary {
  total: number;
  expired: number;
  soon: number;
  low_stock: number;
}

export interface KitchenInsightsResult {
  today: string;
  items: PantryInsightItem[];
  summary: KitchenSummary;
  shopping_suggestions: ShoppingSuggestion[];
}

/* ------------------------------ 日期工具（北京时间） ------------------------------ */

const BEIJING_OFFSET_MS = 8 * 60 * 60 * 1000;

/** 北京时间“今天” YYYY-MM-DD。`now` 非法时回退到当前时刻，永不抛错。 */
export function todayYmdBeijing(now: Date | number = new Date()): string {
  let ms = typeof now === 'number' ? now : now instanceof Date ? now.getTime() : Number.NaN;
  if (!Number.isFinite(ms)) ms = Date.now();
  return new Date(ms + BEIJING_OFFSET_MS).toISOString().slice(0, 10);
}

function daysInMonth(year: number, month: number): number {
  if (month === 2) {
    const leap = (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0;
    return leap ? 29 : 28;
  }
  return [4, 6, 9, 11].includes(month) ? 30 : 31;
}

/** 严格 YYYY-MM-DD（四位年/两位月日 + 真实日历日）；其它一律返回 null。容忍首尾空白。 */
export function normalizeYmd(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const s = value.trim();
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return null;
  const year = Number(s.slice(0, 4));
  const month = Number(s.slice(5, 7));
  const day = Number(s.slice(8, 10));
  if (month < 1 || month > 12) return null;
  if (day < 1 || day > daysInMonth(year, month)) return null;
  return s;
}

/** 公历日期 → 自 1970-01-01 起的天数（Howard Hinnant civil 算法；对 0000-9999 年稳定）。 */
function daysFromCivil(year: number, month: number, day: number): number {
  const y = month <= 2 ? year - 1 : year;
  const era = Math.floor(y / 400);
  const yoe = y - era * 400;
  const doy = Math.floor((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5) + day - 1;
  const doe = yoe * 365 + Math.floor(yoe / 4) - Math.floor(yoe / 100) + doy;
  return era * 146097 + doe;
}

function ymdToDayNumber(ymd: string): number {
  return daysFromCivil(Number(ymd.slice(0, 4)), Number(ymd.slice(5, 7)), Number(ymd.slice(8, 10)));
}

/** to - from 的天数差（两者均需是有效 YYYY-MM-DD）。 */
export function diffDaysYmd(from: string, to: string): number {
  return ymdToDayNumber(to) - ymdToDayNumber(from);
}

/** 把可选的 today 入参解析成有效 YYYY-MM-DD：非法/缺失回退到当前北京时间日期。 */
export function resolveTodayYmd(input?: string | Date | number | null): string {
  if (typeof input === 'string') {
    const normalized = normalizeYmd(input);
    if (normalized) return normalized;
    return todayYmdBeijing();
  }
  if (input instanceof Date) return todayYmdBeijing(input);
  if (typeof input === 'number') return todayYmdBeijing(input);
  return todayYmdBeijing();
}

/* ------------------------------ 数量解析与低库存 ------------------------------ */

function toHalfWidthDigits(text: string): string {
  return text
    .replace(/[０-９]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0xfee0))
    .replace(/．/g, '.')
    .replace(/[＋]/g, '+')
    .replace(/[－−﹣]/g, '-');
}

/**
 * 从自由文本数量中安全提取第一个正数：`"2个"→2`、`"500 g"→500`、`"1.5kg"→1.5`、`"约 3 瓶"→3`。
 * 千分位逗号（"1,000g"）、全角数字/小数点可识别；无法解析 / 为 0 / 为负 → null。
 */
export function parseQtyNumber(qty: unknown): number | null {
  if (typeof qty === 'number') return Number.isFinite(qty) && qty > 0 ? qty : null;
  if (typeof qty !== 'string') return null;
  let text = toHalfWidthDigits(qty);
  // 去掉数字千分位逗号（"1,000,000g" → "1000000g"）
  let prev = '';
  while (prev !== text) {
    prev = text;
    text = text.replace(/(\d)[,，](?=\d{3}(?:\D|$))/g, '$1');
  }
  const m = /[+-]?\d+(?:\.\d+)?/.exec(text);
  if (!m) return null;
  const n = Number(m[0]);
  if (!Number.isFinite(n) || n <= 0) return null;
  return n;
}

/** 从自由文本数量中提取单位文本（仅展示用，如 "个"/"g"/"kg"/"瓶"）；无单位返回 null。 */
export function extractQtyUnit(qty: unknown): string | null {
  if (typeof qty !== 'string') return null;
  const normalized = toHalfWidthDigits(qty.trim());
  if (!normalized) return null;
  const m = /\d+(?:\.\d+)?/.exec(normalized);
  if (!m) return null;
  let rest = normalized.slice(m.index + m[0].length).trim();
  rest = rest.replace(/^[约大約大约xX×*:：\s]+/, '');
  const unit = rest.split(/[\s,，、;；/（(]+/)[0] ?? '';
  return unit ? unit.slice(0, 12) : null;
}

/** 规整 min_qty：仅接受有限正数（数字或数字字符串），其余（缺失/0/负/非法）统一为 0。 */
export function normalizeMinQty(value: unknown): number {
  let n = Number.NaN;
  if (typeof value === 'number') n = value;
  else if (typeof value === 'string' && value.trim() !== '') n = Number(value.trim());
  return Number.isFinite(n) && n > 0 ? n : 0;
}

/** 低库存判定：min_qty > 0 且能解析出正数当前数量且 当前数量 < min_qty。 */
export function evaluateLowStock(qty: unknown, minQty: unknown): boolean {
  const min = normalizeMinQty(minQty);
  if (min <= 0) return false;
  const current = parseQtyNumber(qty);
  return current !== null && current > 0 && current < min;
}

/* ------------------------------ 到期状态与风险分 ------------------------------ */

/** 按状态与 expiry_days 计算 0-100 整数风险分（见文件头公式）。 */
export function expiryRisk(status: PantryStatus, expiryDays: number | null): number {
  switch (status) {
    case 'expired': {
      const overdue = Math.max(1, Math.abs(expiryDays ?? 1));
      return Math.min(100, 90 + overdue);
    }
    case 'soon': {
      const d = Math.max(0, Math.min(PANTRY_SOON_DAYS, expiryDays ?? 0));
      return 80 - d * 5;
    }
    case 'fresh': {
      const d = Math.max(PANTRY_SOON_DAYS + 1, expiryDays ?? PANTRY_SOON_DAYS + 1);
      return Math.max(RISK_FRESH_FLOOR, 60 - (d - (PANTRY_SOON_DAYS + 1)) * 2);
    }
    case 'no_expiry':
    default:
      return RISK_NO_EXPIRY;
  }
}

export function classifyExpiry(
  expiryRaw: unknown,
  todayYmd: string,
): { status: PantryStatus; expiry_days: number | null; risk: number; expiry_date: string | null } {
  const expiry = normalizeYmd(expiryRaw);
  if (!expiry) {
    return { status: 'no_expiry', expiry_days: null, risk: expiryRisk('no_expiry', null), expiry_date: null };
  }
  const days = diffDaysYmd(todayYmd, expiry);
  let status: PantryStatus;
  if (days < 0) status = 'expired';
  else if (days <= PANTRY_SOON_DAYS) status = 'soon';
  else status = 'fresh';
  return { status, expiry_days: days, risk: expiryRisk(status, days), expiry_date: expiry };
}

/** 名称归一化（去重键）：NFKC → 去首尾空白 → 合并连续空白 → 小写。 */
export function normalizePantryName(name: unknown): string {
  if (typeof name !== 'string') return '';
  return name.normalize('NFKC').trim().replace(/\s+/g, ' ').toLowerCase();
}

function roundQty(n: number): number {
  return Math.round(n * 100) / 100;
}

/** 计算单条食材的洞察（原字段保留 + status/expiry_days/low_stock/risk/min_qty）。 */
export function computePantryItem(row: Record<string, unknown>, todayYmd: string): PantryInsightItem {
  const expiry = classifyExpiry(row['expiry_date'], todayYmd);
  const minQty = normalizeMinQty(row['min_qty']);
  const lowStock = evaluateLowStock(row['qty'], minQty);
  return {
    ...row,
    min_qty: minQty,
    status: expiry.status,
    expiry_days: expiry.expiry_days,
    low_stock: lowStock,
    risk: expiry.risk,
  };
}

/* ------------------------------ 建议采购聚合 ------------------------------ */

interface SuggestionAcc {
  normalized_name: string;
  name: string;
  qty_raw: number;
  unit: string | null;
  reasons: Set<SuggestionReason>;
  item_ids: string[];
  source_count: number;
  max_risk: number;
}

/**
 * 单条食材的建议采购数量：低库存且可算 → max(1, round2(min*2 - 当前))；否则 1。
 * 传入已计算洞察的条目时以其 low_stock 为准（显式布尔）；未带 low_stock 时按 qty/min_qty 现算。
 */
export function suggestedQtyForItem(item: Record<string, unknown>): number {
  const min = normalizeMinQty(item['min_qty']);
  const current = parseQtyNumber(item['qty']);
  const low = typeof item['low_stock'] === 'boolean' ? item['low_stock'] : evaluateLowStock(item['qty'], min);
  if (low && min > 0 && current !== null && current > 0) {
    const need = roundQty(min * 2 - current);
    return need > 0 ? need : 1;
  }
  return 1;
}

/**
 * 由已计算洞察的食材条目生成去重合并后的建议采购清单。
 * “未消耗”在本模型里即库存仍存在（调用方已排除软删）；无消耗流水字段。
 */
export function buildShoppingSuggestions(items: PantryInsightItem[]): ShoppingSuggestion[] {
  const accs = new Map<string, SuggestionAcc>();

  for (const item of items) {
    const reasons: SuggestionReason[] = [];
    if (item.status === 'expired') reasons.push('expired');
    else if (item.status === 'soon') reasons.push('soon');
    if (item.low_stock) reasons.push('low_stock');
    if (reasons.length === 0) continue;

    const displayName = typeof item['name'] === 'string' ? item['name'].trim() : '';
    const key = normalizePantryName(displayName);
    if (!key) continue;

    let acc = accs.get(key);
    if (!acc) {
      acc = {
        normalized_name: key,
        name: displayName,
        qty_raw: 0,
        unit: null,
        reasons: new Set<SuggestionReason>(),
        item_ids: [],
        source_count: 0,
        max_risk: 0,
      };
      accs.set(key, acc);
    }
    for (const r of reasons) acc.reasons.add(r);
    acc.qty_raw += suggestedQtyForItem(item);
    if (acc.unit === null) {
      const unit = extractQtyUnit(item['qty']);
      if (unit) acc.unit = unit;
    }
    const id = item['id'];
    if (typeof id === 'string' && id) acc.item_ids.push(id);
    acc.source_count += 1;
    acc.max_risk = Math.max(acc.max_risk, typeof item.risk === 'number' ? item.risk : 0);
  }

  const out: ShoppingSuggestion[] = [];
  for (const acc of accs.values()) {
    const suggestedQty = roundQty(acc.qty_raw);
    const reasons = SUGGESTION_REASONS.filter((r) => acc.reasons.has(r));
    out.push({
      name: acc.name,
      normalized_name: acc.normalized_name,
      suggested_qty: suggestedQty,
      unit: acc.unit,
      qty_text: acc.unit ? `${suggestedQty} ${acc.unit}` : `${suggestedQty}`,
      reasons,
      reason_labels: reasons.map((r) => SUGGESTION_REASON_LABELS[r]),
      item_ids: acc.item_ids,
      source_count: acc.source_count,
      max_risk: acc.max_risk,
    });
  }

  out.sort((a, b) => {
    if (b.max_risk !== a.max_risk) return b.max_risk - a.max_risk;
    if (a.normalized_name < b.normalized_name) return -1;
    if (a.normalized_name > b.normalized_name) return 1;
    return 0;
  });
  return out;
}

/* ------------------------------ 汇总入口 ------------------------------ */

export function computeKitchenInsights(
  rows: Array<Record<string, unknown>>,
  options: KitchenInsightsOptions = {},
): KitchenInsightsResult {
  const today = resolveTodayYmd(options.today ?? null);
  const items = rows.map((row) => computePantryItem(row, today));
  const summary: KitchenSummary = { total: items.length, expired: 0, soon: 0, low_stock: 0 };
  for (const item of items) {
    if (item.status === 'expired') summary.expired += 1;
    else if (item.status === 'soon') summary.soon += 1;
    if (item.low_stock) summary.low_stock += 1;
  }
  const shopping_suggestions = buildShoppingSuggestions(items);
  return { today, items, summary, shopping_suggestions };
}
