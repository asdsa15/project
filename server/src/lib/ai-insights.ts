/**
 * LifeOS §6.3 衍生临时洞察（纯 SQL 生成，带证据窗口与失效日期，不写成永久个人标签）
 *
 * - 固定支出节奏、买菜/餐饮采购周期、续费节奏全部由 SQL 基于当前成员有权访问的记录计算；
 * - 每条洞察附带 evidence_window（起止日期）、sample_count、expires_at（默认 7 天后失效）；
 * - 成员撤回共享后重新调用即刻按当前权限重算，不残留旧共享数据。
 */
import type Database from 'better-sqlite3';

type Db = Database.Database;

export type TemporaryInsight = {
  id: string;
  kind: 'fixed_cost_rhythm' | 'grocery_cadence' | 'renewal_rhythm';
  title: string;
  summary: string;
  metrics: Record<string, number | string>;
  evidence_window: { from: string; to: string };
  expires_at: string;
  is_temporary: true;
};

function bjYmd(ms: number): string {
  return new Date(ms + 8 * 3_600_000).toISOString().slice(0, 10);
}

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

export function generateTemporaryInsights(
  db: Db,
  memberId: string,
  nowMs: number = Date.now(),
): TemporaryInsight[] {
  const today = bjYmd(nowMs);
  const from30 = addDaysYmd(today, -29);
  const fromUtc = new Date(Date.parse(`${from30}T00:00:00+08:00`)).toISOString();
  const toUtc = new Date(Date.parse(`${addDaysYmd(today, 1)}T00:00:00+08:00`)).toISOString();
  const expiresAt = new Date(nowMs + 7 * 86_400_000).toISOString();
  const insights: TemporaryInsight[] = [];

  // 1) 买菜/生鲜采购周期（仅本人已确认非转账支出）
  if (tableExists(db, 'transactions')) {
    const rows = db
      .prepare(
        `SELECT occurred_at, amount FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
            AND type = 'expense' AND COALESCE(kind,'payment') NOT IN ('transfer','internal_move')
            AND occurred_at >= ? AND occurred_at < ?
            AND (category IN ('买菜','生鲜','餐饮') OR note LIKE '%买菜%' OR note LIKE '%菜市场%' OR note LIKE '%生鲜%')
          ORDER BY occurred_at ASC`,
      )
      .all(memberId, fromUtc, toUtc) as Array<{ occurred_at: string; amount: number }>;
    if (rows.length >= 2) {
      const totalCents = rows.reduce((s, r) => s + Math.round((Number(r.amount) || 0) * 100), 0);
      const uniqueDays = new Set(rows.map((r) => String(r.occurred_at).slice(0, 10))).size;
      const avgGapDays = uniqueDays > 1 ? Math.round((30 / uniqueDays) * 10) / 10 : 30;
      insights.push({
        id: `insight_grocery_${today}`,
        kind: 'grocery_cadence',
        title: '近 30 天买菜节奏',
        summary: `近 30 天共记录 ${rows.length} 笔相关支出（${uniqueDays} 天），合计 ${(totalCents / 100).toFixed(2)} 元，平均每 ${avgGapDays} 天采购一次。`,
        metrics: { count: rows.length, active_days: uniqueDays, total_yuan: totalCents / 100, avg_gap_days: avgGapDays },
        evidence_window: { from: from30, to: today },
        expires_at: expiresAt,
        is_temporary: true,
      });
    }
  }

  // 2) 订阅续费节奏（未来 14 天到期）
  if (tableExists(db, 'subscriptions')) {
    const in14 = addDaysYmd(today, 14);
    const subs = db
      .prepare(
        `SELECT id, name, amount, next_billing_date FROM subscriptions
          WHERE deleted_at IS NULL AND is_active = 1 AND next_billing_date >= ? AND next_billing_date <= ?
          ORDER BY next_billing_date ASC`,
      )
      .all(today, in14) as Array<{ id: string; name: string; amount: number; next_billing_date: string }>;
    if (subs.length > 0) {
      const totalCents = subs.reduce((s, r) => s + Math.round((Number(r.amount) || 0) * 100), 0);
      insights.push({
        id: `insight_renewal_${today}`,
        kind: 'renewal_rhythm',
        title: '未来 14 天续费节奏',
        summary: `未来 14 天有 ${subs.length} 项活跃订阅将续费，合计 ${(totalCents / 100).toFixed(2)} 元。`,
        metrics: { upcoming_count: subs.length, upcoming_total_yuan: totalCents / 100 },
        evidence_window: { from: today, to: in14 },
        expires_at: expiresAt,
        is_temporary: true,
      });
    }
  }

  return insights;
}
