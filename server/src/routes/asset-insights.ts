/**
 * LifeOS v1.6 资产洞察路由：GET /api/asset-insights
 *
 * 只读汇总当前成员可见的全部未删除资产：逐项折旧计划 + 保修状态 + 家庭汇总。
 * 权限完全沿用资源层：通过 listRows(RESOURCES.assets, req.member) 读取，
 * 与 GET /api/assets 使用同一套可见性规则（assets 为 shared → 所有已登录成员可见；
 * 若后续改为 owner/家庭可见，按资源定义自动收窄），本路由不接收任何 owner 参数。
 * 鉴权由 app.ts 的全局 onRequest 钩子完成（req.member）。
 */
import type { FastifyInstance } from 'fastify';
import type { Member } from '../auth/index.js';
import { getDb } from '../db/index.js';
import { findResource } from '../lib/resources.js';
import { HttpError, listRows } from '../lib/sync.js';
import {
  DEPRECIATION_METHODS,
  WARRANTY_STATUSES,
  computeAssetInsight,
  normalizeYmd,
  resolveTodayYmd,
  round2,
  type DepreciationMethod,
  type DepreciationResult,
  type WarrantyResult,
  type WarrantyStatus,
} from '../lib/asset-insights.js';

const PAGE_SIZE = 2000;
const MAX_PAGES = 25;

type AssetRow = Record<string, unknown>;

type AssetInsightItem = Record<string, unknown> & {
  depreciation_method: DepreciationMethod;
  purchase_date: string | null;
  warranty_expiry: string | null;
  warranty_remind_days: number;
  warranty_notes: string | null;
  warranty_status: WarrantyStatus;
  depreciation: DepreciationResult;
  warranty: WarrantyResult;
};

/** 与 GET /api/assets 相同的可见性过滤；按页取完（避免超过单页 2000 上限被静默截断）。 */
function loadVisibleAssets(member: Member): AssetRow[] {
  const def = findResource('assets');
  if (!def) throw new HttpError(500, 'resource_missing', 'assets 资源未注册');
  const rows: AssetRow[] = [];
  for (let page = 0; page < MAX_PAGES; page += 1) {
    const result = listRows(def, member, { offset: page * PAGE_SIZE, limit: PAGE_SIZE, includeDeleted: false });
    rows.push(...result.rows);
    if (result.rows.length < PAGE_SIZE) break;
  }
  return rows;
}

/** 校验查询串：today 可选，必须是严格有效的 YYYY-MM-DD（不接受带时间后缀或非补零写法）。 */
function parseToday(query: unknown): string {
  const q = (query ?? {}) as Record<string, unknown>;
  const raw = q['today'];
  if (raw === undefined || raw === '') return resolveTodayYmd(null);
  if (typeof raw !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(raw)) {
    throw new HttpError(400, 'invalid_query', 'today 需为 YYYY-MM-DD 格式的有效日期');
  }
  const normalized = normalizeYmd(raw);
  if (!normalized) throw new HttpError(400, 'invalid_query', 'today 需为 YYYY-MM-DD 格式的有效日期');
  return normalized;
}

export function registerAssetInsightsRoutes(app: FastifyInstance): void {
  app.get('/api/asset-insights', async (req) => {
    const asOf = parseToday(req.query);

    // 触发一次“库可用”检查，保证迁移已执行、错误以统一方式返回
    getDb();

    const rows = loadVisibleAssets(req.member);
    const assets: AssetInsightItem[] = rows.map((row) => {
      const insight = computeAssetInsight({ ...row, today: asOf });
      const item: AssetInsightItem = {
        ...row,
        // 规整后的关键字段（原始列仍保留在上层，便于兼容旧客户端）
        depreciation_method: insight.depreciation.method,
        purchase_date: insight.depreciation.purchase_date || null,
        warranty_expiry: insight.warranty.expiry,
        warranty_remind_days: insight.warranty.remind_days,
        warranty_notes: insight.warranty_notes,
        warranty_status: insight.warranty.status,
        depreciation: insight.depreciation,
        warranty: insight.warranty,
      };
      return item;
    });

    let totalPurchasePrice = 0;
    let totalCurrentBookValue = 0;
    let totalAccumulatedDepreciation = 0;
    let totalThisMonthDepreciation = 0;
    let totalDailyCost = 0;
    const byMethod = Object.fromEntries(DEPRECIATION_METHODS.map((m) => [m, 0])) as Record<DepreciationMethod, number>;
    const warrantyCounts = Object.fromEntries(WARRANTY_STATUSES.map((s) => [s, 0])) as Record<WarrantyStatus, number>;
    const reminders: Array<{
      id: unknown;
      name: unknown;
      status: WarrantyStatus;
      expiry: string | null;
      days_remaining: number | null;
      days_overdue: number | null;
      warranty_notes: string | null;
    }> = [];

    for (const a of assets) {
      const d = a.depreciation;
      const w = a.warranty;
      totalPurchasePrice += d.purchase_price;
      totalCurrentBookValue += d.current_book_value;
      totalAccumulatedDepreciation += d.accumulated_depreciation;
      totalThisMonthDepreciation += d.this_month_depreciation;
      totalDailyCost += d.daily_cost;
      byMethod[d.method] += 1;
      warrantyCounts[w.status] += 1;
      if (w.status === 'upcoming' || w.status === 'expired') {
        reminders.push({
          id: a['id'],
          name: a['name'],
          status: w.status,
          expiry: w.expiry,
          days_remaining: w.days_remaining,
          days_overdue: w.days_overdue,
          warranty_notes: a.warranty_notes,
        });
      }
    }

    // 最紧急在前：已过期（负数最小）→ 即将到期（剩余天数升序）；相同天数按名称稳定排序
    reminders.sort((x, y) => {
      const diff = (x.days_remaining ?? 0) - (y.days_remaining ?? 0);
      if (diff !== 0) return diff;
      return String(x.name ?? '').localeCompare(String(y.name ?? ''), 'zh-Hans-CN');
    });

    return {
      as_of: asOf,
      count: assets.length,
      assets,
      summary: {
        total_purchase_price: round2(totalPurchasePrice),
        total_current_book_value: round2(totalCurrentBookValue),
        total_accumulated_depreciation: round2(totalAccumulatedDepreciation),
        total_this_month_depreciation: round2(totalThisMonthDepreciation),
        total_daily_cost: round2(totalDailyCost),
        by_method: byMethod,
        warranty: warrantyCounts,
        reminders,
      },
    };
  });
}
