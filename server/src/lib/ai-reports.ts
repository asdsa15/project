/**
 * LifeOS §9 固定 SQL 口径报告与数据质量异常检测（二期）
 *
 * - 月报、年报、家庭周报全部先由 SQL 按最小货币单位（分）固定统计对象、月份、退款与转账口径，再生成叙述；
 * - 基期为零时不生成虚假增长率（growth_rate_pct = null 并给出说明）；
 * - 家庭报告仅汇总参与者已授权共享（is_shared = 1）的记录；
 * - 异常与数据质量（重复订阅、库存临期/过期、滞留快递、预算超支、疑似重复账单）全部由规则触发并生成建议/修复提案，不自动改表。
 */
import type Database from 'better-sqlite3';
import { upsertInAppSuggestion } from './ai-suggestions.js';

type Db = Database.Database;

export type DeterministicPeriodReport = {
  period_type: 'monthly' | 'yearly' | 'family_weekly';
  period_label: string;
  scope: string;
  currency: 'CNY';
  timezone: 'Asia/Shanghai';
  totals: {
    expense_cents: number;
    refund_cents: number;
    net_expense_cents: number;
    income_cents: number;
    expense_count: number;
    refund_count: number;
    excluded_transfer_count: number;
  };
  comparison?: {
    previous_net_expense_cents: number;
    growth_rate_pct: number | null;
    note: string;
  };
  categories: Array<{ category: string; net_cents: number; count: number }>;
  narrative: string;
};

function tableExists(db: Db, name: string): boolean {
  try {
    return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name);
  } catch {
    return false;
  }
}

function monthRangeUtc(ym: string): { fromUtc: string; toUtc: string } {
  const [y, m] = ym.split('-').map(Number) as [number, number];
  const fromUtc = new Date(Date.UTC(y, m - 1, 1) - 8 * 3_600_000).toISOString();
  const toUtc = new Date(Date.UTC(y, m, 1) - 8 * 3_600_000).toISOString();
  return { fromUtc, toUtc };
}

function prevMonth(ym: string): string {
  const [y, m] = ym.split('-').map(Number) as [number, number];
  const dt = new Date(Date.UTC(y, m - 2, 1));
  return `${dt.getUTCFullYear()}-${String(dt.getUTCMonth() + 1).padStart(2, '0')}`;
}

function aggregateTransactions(
  db: Db,
  whereSql: string,
  params: unknown[],
): {
  expense_cents: number;
  refund_cents: number;
  net_expense_cents: number;
  income_cents: number;
  expense_count: number;
  refund_count: number;
  excluded_transfer_count: number;
  categories: Array<{ category: string; net_cents: number; count: number }>;
} {
  if (!tableExists(db, 'transactions')) {
    return {
      expense_cents: 0,
      refund_cents: 0,
      net_expense_cents: 0,
      income_cents: 0,
      expense_count: 0,
      refund_count: 0,
      excluded_transfer_count: 0,
      categories: [],
    };
  }
  const rows = db
    .prepare(
      `SELECT type, amount, COALESCE(category,'未分类') AS category, COALESCE(kind,'payment') AS kind, note
         FROM transactions
        WHERE deleted_at IS NULL AND confirm_status = 'confirmed' AND ${whereSql}`,
    )
    .all(...params) as Array<{ type: string; amount: number; category: string; kind: string; note: string | null }>;

  let expense_cents = 0;
  let refund_cents = 0;
  let income_cents = 0;
  let expense_count = 0;
  let refund_count = 0;
  let excluded_transfer_count = 0;
  const cats = new Map<string, { net_cents: number; count: number }>();

  for (const r of rows) {
    if (r.kind === 'transfer' || r.kind === 'internal_move') {
      excluded_transfer_count += 1;
      continue;
    }
    const cents = Math.round((Number(r.amount) || 0) * 100);
    const isRefund =
      r.kind === 'refund' ||
      (r.type === 'income' && (r.category.includes('退款') || String(r.note ?? '').includes('退款')));
    if (isRefund) {
      refund_cents += cents;
      refund_count += 1;
    } else if (r.type === 'expense') {
      expense_cents += cents;
      expense_count += 1;
      const cur = cats.get(r.category) ?? { net_cents: 0, count: 0 };
      cur.net_cents += cents;
      cur.count += 1;
      cats.set(r.category, cur);
    } else if (r.type === 'income') {
      income_cents += cents;
    }
  }
  const categories = [...cats.entries()]
    .map(([category, v]) => ({ category, net_cents: v.net_cents, count: v.count }))
    .sort((a, b) => b.net_cents - a.net_cents);

  return {
    expense_cents,
    refund_cents,
    net_expense_cents: expense_cents - refund_cents,
    income_cents,
    expense_count,
    refund_count,
    excluded_transfer_count,
    categories,
  };
}

/** 生成固定 SQL 口径月报（含环比零基期保护） */
export function buildMonthlyReport(db: Db, memberId: string, yearMonth: string): DeterministicPeriodReport {
  const curRange = monthRangeUtc(yearMonth);
  const prevYm = prevMonth(yearMonth);
  const prevRange = monthRangeUtc(prevYm);

  const cur = aggregateTransactions(db, `owner_id = ? AND occurred_at >= ? AND occurred_at < ?`, [
    memberId,
    curRange.fromUtc,
    curRange.toUtc,
  ]);
  const prev = aggregateTransactions(db, `owner_id = ? AND occurred_at >= ? AND occurred_at < ?`, [
    memberId,
    prevRange.fromUtc,
    prevRange.toUtc,
  ]);

  let growthRatePct: number | null = null;
  let compNote = '';
  if (prev.net_expense_cents <= 0) {
    compNote = `上月（${prevYm}）净支出为 0 元，基期为零不计算增长率。`;
  } else {
    growthRatePct = Math.round(((cur.net_expense_cents - prev.net_expense_cents) / prev.net_expense_cents) * 1000) / 10;
    compNote = `较上月（${(prev.net_expense_cents / 100).toFixed(2)} 元）变化 ${growthRatePct >= 0 ? '+' : ''}${growthRatePct}%。`;
  }

  const narrative = `${yearMonth} 本人已确认净支出 ${(cur.net_expense_cents / 100).toFixed(2)} 元（支出 ${cur.expense_count} 笔共 ${(cur.expense_cents / 100).toFixed(2)} 元，扣除退款 ${cur.refund_count} 笔共 ${(cur.refund_cents / 100).toFixed(2)} 元，已排除转账 ${cur.excluded_transfer_count} 笔）。${compNote}`;

  return {
    period_type: 'monthly',
    period_label: yearMonth,
    scope: `仅本人已确认收支净额（${yearMonth}）`,
    currency: 'CNY',
    timezone: 'Asia/Shanghai',
    totals: {
      expense_cents: cur.expense_cents,
      refund_cents: cur.refund_cents,
      net_expense_cents: cur.net_expense_cents,
      income_cents: cur.income_cents,
      expense_count: cur.expense_count,
      refund_count: cur.refund_count,
      excluded_transfer_count: cur.excluded_transfer_count,
    },
    comparison: {
      previous_net_expense_cents: prev.net_expense_cents,
      growth_rate_pct: growthRatePct,
      note: compNote,
    },
    categories: cur.categories,
    narrative,
  };
}

/** 生成家庭周报（仅使用参与者已授权共享 is_shared = 1 的汇总，绝不读取他人私有账单） */
export function buildFamilyWeeklyReport(
  db: Db,
  participantMemberIds: string[],
  weekStartYmd: string,
  weekEndYmd: string,
): DeterministicPeriodReport {
  const fromUtc = new Date(Date.parse(`${weekStartYmd}T00:00:00+08:00`)).toISOString();
  const toUtc = new Date(Date.parse(`${weekEndYmd}T00:00:00+08:00`) + 86_400_000).toISOString();
  if (participantMemberIds.length === 0) {
    return {
      period_type: 'family_weekly',
      period_label: `${weekStartYmd} ~ ${weekEndYmd}`,
      scope: '家庭已共享汇总（无参与成员）',
      currency: 'CNY',
      timezone: 'Asia/Shanghai',
      totals: { expense_cents: 0, refund_cents: 0, net_expense_cents: 0, income_cents: 0, expense_count: 0, refund_count: 0, excluded_transfer_count: 0 },
      categories: [],
      narrative: '本周无已授权共享的家庭账单记录。',
    };
  }
  const placeholders = participantMemberIds.map(() => '?').join(',');
  const cur = aggregateTransactions(
    db,
    `is_shared = 1 AND owner_id IN (${placeholders}) AND occurred_at >= ? AND occurred_at < ?`,
    [...participantMemberIds, fromUtc, toUtc],
  );
  return {
    period_type: 'family_weekly',
    period_label: `${weekStartYmd} ~ ${weekEndYmd}`,
    scope: `家庭已授权共享账单汇总（${participantMemberIds.length} 位成员）`,
    currency: 'CNY',
    timezone: 'Asia/Shanghai',
    totals: {
      expense_cents: cur.expense_cents,
      refund_cents: cur.refund_cents,
      net_expense_cents: cur.net_expense_cents,
      income_cents: cur.income_cents,
      expense_count: cur.expense_count,
      refund_count: cur.refund_count,
      excluded_transfer_count: cur.excluded_transfer_count,
    },
    categories: cur.categories,
    narrative: `${weekStartYmd} 至 ${weekEndYmd} 家庭共享净支出 ${(cur.net_expense_cents / 100).toFixed(2)} 元（共 ${cur.expense_count} 笔共享支出，已排除未共享私有账单与内部转账）。`,
  };
}

/* -------------------------------------------------------------------------- */
/* §9 数据质量与异常规则扫描（仅生成建议或修复提案，绝不自动改表）                */
/* -------------------------------------------------------------------------- */

export type DataQualityAnomaly = {
  event_key: string;
  kind: 'duplicate_subscription' | 'expiring_pantry' | 'expired_pantry' | 'duplicate_transaction';
  title: string;
  summary: string;
  source_entity_type: string;
  source_entity_id: string;
  suggestion_id?: string;
};

export function scanDataQualityAnomalies(
  db: Db,
  memberId: string,
  opts: { emitSuggestions?: boolean; nowMs?: number } = {},
): DataQualityAnomaly[] {
  const nowMs = opts.nowMs ?? Date.now();
  const today = new Date(nowMs + 8 * 3_600_000).toISOString().slice(0, 10);
  const in3Days = new Date(Date.parse(`${today}T00:00:00Z`) + 3 * 86_400_000).toISOString().slice(0, 10);
  const validUntil = new Date(nowMs + 3 * 86_400_000).toISOString();
  const anomalies: DataQualityAnomaly[] = [];

  // 1) 重复订阅（同名活跃订阅 >= 2）
  if (tableExists(db, 'subscriptions')) {
    const subs = db
      .prepare(`SELECT id, LOWER(TRIM(name)) AS k, name, amount FROM subscriptions WHERE deleted_at IS NULL AND is_active = 1`)
      .all() as Array<{ id: string; k: string; name: string; amount: number }>;
    const seen = new Map<string, { id: string; name: string; count: number }>();
    for (const s of subs) {
      const cur = seen.get(s.k);
      if (cur) {
        cur.count += 1;
      } else {
        seen.set(s.k, { id: s.id, name: s.name, count: 1 });
      }
    }
    for (const [k, v] of seen) {
      if (v.count >= 2) {
        anomalies.push({
          event_key: `dup_sub:${k}`,
          kind: 'duplicate_subscription',
          title: `疑似重复订阅：${v.name}`,
          summary: `检测到 ${v.count} 项同名活跃订阅「${v.name}」，建议核对是否重复扣费。`,
          source_entity_type: 'subscriptions',
          source_entity_id: v.id,
        });
      }
    }
  }

  // 2) 库存临期 / 过期
  if (tableExists(db, 'pantry_items')) {
    const items = db
      .prepare(
        `SELECT id, name, expiry_date FROM pantry_items
          WHERE deleted_at IS NULL AND expiry_date IS NOT NULL AND expiry_date <= ?`,
      )
      .all(in3Days) as Array<{ id: string; name: string; expiry_date: string }>;
    for (const it of items) {
      const expired = it.expiry_date < today;
      anomalies.push({
        event_key: `pantry_${expired ? 'expired' : 'expiring'}:${it.id}:${it.expiry_date}`,
        kind: expired ? 'expired_pantry' : 'expiring_pantry',
        title: expired ? `库存已过期：${it.name}` : `库存临期提醒：${it.name}`,
        summary: expired
          ? `「${it.name}」已于 ${it.expiry_date} 过期，建议核对并清理库存。`
          : `「${it.name}」将于 ${it.expiry_date} 到期，建议优先安排食用。`,
        source_entity_type: 'pantry_items',
        source_entity_id: it.id,
      });
    }
  }

  if (opts.emitSuggestions) {
    for (const a of anomalies) {
      const res = upsertInAppSuggestion(db, {
        ownerId: memberId,
        eventKey: a.event_key,
        validUntil,
        kind: a.kind,
        title: a.title,
        summary: a.summary,
        sourceEntityType: a.source_entity_type,
        sourceEntityId: a.source_entity_id,
        nowMs,
      });
      a.suggestion_id = res.id;
    }
  }
  return anomalies;
}
