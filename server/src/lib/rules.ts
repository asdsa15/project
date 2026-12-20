/**
 * 自动化规则引擎（方案第 3 节 #2、#5）：
 *  1. 扫描临期周期订阅（subscriptions）与证件/保单（certificates），
 *     自动生成全家共享待办（按 source_key 去重）并推送家庭群 Webhook。
 *  2. 重算所有活跃目标（goals.current_value 派生缓存）：
 *     - finance   → 家庭账本已确认净结余（收入 - 支出，或正值）
 *     - sleep     → 本人近 30 天睡眠 ≥ 7h（420 分钟）的达标天数
 *     - screen    → 本人近 30 天屏幕时长 ≤ 4h（240 分钟）的达标天数
 *     - milestone → 绑定该 goal_id 的已完成待办数
 */
import { randomUUID } from 'node:crypto';
import { getDb, nowIso } from '../db/index.js';
import { todayCnDate } from './briefing.js';
import { sendSharedWebhook } from './notify.js';
import { addDaysYmd } from './period.js';

export type RulesRunSummary = {
  date: string;
  subTodosCreated: number;
  certTodosCreated: number;
  goalsUpdated: number;
};

function daysBetween(fromYmd: string, toYmd: string): number {
  const a = Date.parse(`${fromYmd}T00:00:00Z`);
  const b = Date.parse(`${toYmd}T00:00:00Z`);
  return Math.floor((b - a) / 86_400_000);
}

export function runAutomationRules(date = todayCnDate()): RulesRunSummary {
  const db = getDb();
  const ts = nowIso();
  let subTodosCreated = 0;
  let certTodosCreated = 0;

  // 1. 订阅临期扫描
  const subs = db
    .prepare(
      `SELECT id, name, amount, next_billing_date, remind_days_before
         FROM subscriptions
        WHERE deleted_at IS NULL AND is_active = 1`,
    )
    .all() as Array<{
      id: string;
      name: string;
      amount: number;
      next_billing_date: string;
      remind_days_before: number;
    }>;

  const insertAutoTodo = db.prepare(
    `INSERT OR IGNORE INTO todos
      (id, owner_id, title, source_type, source_key, is_top_focus, due_date, is_completed, created_at, updated_at)
     VALUES (?, NULL, ?, ?, ?, 1, ?, 0, ?, ?)`,
  );

  for (const s of subs) {
    const diff = daysBetween(date, s.next_billing_date);
    if (diff >= 0 && diff <= s.remind_days_before) {
      const sourceKey = `sub-${s.id}-${s.next_billing_date}`;
      const title = `订阅临期：${s.name}（¥${s.amount}，${diff === 0 ? '今日' : `${diff}天后`}扣费）`;
      const info = insertAutoTodo.run(randomUUID(), title, 'auto_sub', sourceKey, s.next_billing_date, ts, ts);
      if (info.changes > 0) {
        subTodosCreated += 1;
        void sendSharedWebhook('订阅扣费提醒', `> ${title}\n已自动置顶全家首页待办，如需取消请及时处理。`);
      }
    }
  }

  // 2. 证件/保单到期扫描
  const certs = db
    .prepare(
      `SELECT id, name, expiry_date, remind_days_before
         FROM certificates
        WHERE deleted_at IS NULL`,
    )
    .all() as Array<{
      id: string;
      name: string;
      expiry_date: string;
      remind_days_before: number;
    }>;

  for (const c of certs) {
    const diff = daysBetween(date, c.expiry_date);
    if (diff >= 0 && diff <= c.remind_days_before) {
      const sourceKey = `cert-${c.id}-${c.expiry_date}`;
      const title = `证件/保单临期：${c.name}（${diff === 0 ? '今日' : `${diff}天后`}到期）`;
      const info = insertAutoTodo.run(randomUUID(), title, 'auto_cert', sourceKey, c.expiry_date, ts, ts);
      if (info.changes > 0) {
        certTodosCreated += 1;
        void sendSharedWebhook('证件/保单到期提醒', `> ${title}\n已自动置顶全家首页待办，请及时续期。`);
      }
    }
  }

  // 3. 目标派生缓存重算（goals.current_value）
  const goals = db
    .prepare(
      `SELECT id, owner_id, goal_type, current_value
         FROM goals
        WHERE deleted_at IS NULL AND status = 'active'`,
    )
    .all() as Array<{ id: string; owner_id: string; goal_type: string; current_value: number }>;

  // 近 30 天（含当天）统一为北京时间自然日左闭右开区间 [date-29, date+1)；
  // 原实现只写 metric_date >= date-30 且无上界，会把未来日期也计入。
  // 说明：本文件目前没有按月份筛选的规则（月预算/月支出规则尚不存在，月度统计在 weekly-report.ts 与 routes/ai.ts），
  // 一旦新增月规则必须通过 period.ts 的 shanghaiMonthRangeUtc / shanghaiMonthYmdRange 构造区间。
  const since30d = addDaysYmd(date, -29);
  const until30dExclusive = addDaysYmd(date, 1);
  const updateGoalStmt = db.prepare(`UPDATE goals SET current_value = ?, updated_at = ? WHERE id = ?`);
  let goalsUpdated = 0;

  for (const g of goals) {
    let computed = g.current_value;
    if (g.goal_type === 'finance') {
      const r = db
        .prepare(
          `SELECT COALESCE(SUM(CASE WHEN type = 'income' THEN amount ELSE -amount END), 0) AS bal
             FROM transactions
            WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'`,
        )
        .get(g.owner_id) as { bal: number };
      computed = Number(r.bal.toFixed(2));
    } else if (g.goal_type === 'sleep') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM daily_metrics
            WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ? AND sleep_duration_min >= 420`,
        )
        .get(g.owner_id, since30d, until30dExclusive) as { c: number };
      computed = r.c;
    } else if (g.goal_type === 'screen') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM daily_metrics
            WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ? AND screen_time_min IS NOT NULL AND screen_time_min <= 240`,
        )
        .get(g.owner_id, since30d, until30dExclusive) as { c: number };
      computed = r.c;
    } else if (g.goal_type === 'milestone') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM todos
            WHERE goal_id = ? AND deleted_at IS NULL AND is_completed = 1`,
        )
        .get(g.id) as { c: number };
      computed = r.c;
    }

    if (computed !== g.current_value) {
      updateGoalStmt.run(computed, ts, g.id);
      goalsUpdated += 1;
    }
  }

  return { date, subTodosCreated, certTodosCreated, goalsUpdated };
}
