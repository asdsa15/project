/**
 * 周期账生成（LifeOS 1.5.1）：
 *  - 以北京时间（UTC+8）的“今天”为准，每天只为当天应触发的规则生成一笔交易；
 *  - 触发日 = min(day_of_month, 当月天数)，例如每月 31 日的规则在 2 月夹取到 28/29 日；
 *  - 仅生成 active 且未删除、start_date <= today <= end_date（或 end_date 为空）的规则；
 *  - 幂等：dedup_hash = recurring:<ruleId>:<yyyyMMdd>，INSERT OR IGNORE，已存在计 skipped。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';

export type RecurringRunResult = { created: number; skipped: number };

type RecurringRuleRow = {
  id: string;
  owner_id: string;
  name: string;
  amount: number;
  type: 'expense' | 'income';
  category: string | null;
  note: string | null;
  day_of_month: number;
  start_date: string;
  end_date: string | null;
  is_active: number;
};

/** 北京时间（固定 UTC+8，无夏令时）的年月日与 YYYY-MM-DD。 */
export function shanghaiToday(now: Date): { y: number; m: number; d: number; ymd: string } {
  const cn = new Date(now.getTime() + 8 * 3600_000);
  const y = cn.getUTCFullYear();
  const m = cn.getUTCMonth() + 1;
  const d = cn.getUTCDate();
  return { y, m, d, ymd: `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}` };
}

/** 周期账去重键：recurring:<ruleId>:<yyyymmdd>（日期去横线）。 */
export function recurringDedupHash(ruleId: string, ymd: string): string {
  return `recurring:${ruleId}:${ymd.replace(/-/g, '')}`;
}

export function runRecurringGeneration(db: Database.Database, now: Date = new Date()): RecurringRunResult {
  const { y, m, d, ymd } = shanghaiToday(now);
  const daysInMonth = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const ts = nowIso();

  const rules = db
    .prepare(
      `SELECT id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active
         FROM recurring_rules
        WHERE deleted_at IS NULL
          AND is_active = 1
          AND start_date <= ?
          AND (end_date IS NULL OR end_date = '' OR end_date >= ?)`,
    )
    .all(ymd, ymd) as RecurringRuleRow[];

  const insert = db.prepare(
    `INSERT OR IGNORE INTO transactions
       (id, owner_id, amount, type, category, note, source, dedup_hash, confirm_status, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, 'recurring', ?, 'confirmed', ?, ?, ?)`,
  );

  let created = 0;
  let skipped = 0;
  const run = db.transaction(() => {
    for (const rule of rules) {
      const triggerDay = Math.min(Math.max(1, Number(rule.day_of_month) || 1), daysInMonth);
      if (d !== triggerDay) continue;
      const dedup = recurringDedupHash(rule.id, ymd);
      const ruleNote = (rule.note ?? '').trim();
      const note = ruleNote ? `${rule.name} · ${ruleNote}` : rule.name;
      // 北京时间当天 08:00（= 当天 00:00Z）落账：日期前缀与北京时间自然日一致，且与写层 UTC ISO 归一保持一致
      const occurredAt = new Date(`${ymd}T08:00:00+08:00`).toISOString();
      const info = insert.run(
        randomUUID(),
        rule.owner_id,
        rule.amount,
        rule.type,
        rule.category ?? null,
        note,
        dedup,
        occurredAt,
        ts,
        ts,
      );
      if (info.changes > 0) created += 1;
      else skipped += 1;
    }
  });
  run();
  return { created, skipped };
}
