import { meteredCompletion } from '../lib/quota.js';
/**
 * 按成员生成 AI 个人周报（方案 2.1 + 2.3）与月度深度洞察：
 *  - 仅汇总该成员自己可见的私有数据（待办完成情况、目标进度、作息与屏幕时长）；
 *  - 所有时间窗统一为账本时区 Asia/Shanghai 的左闭右开区间（见 period.ts），
 *    交易/待办按 UTC 时间戳列（occurred_at / created_at / completed_at）筛选，
 *    作息按北京时间自然日列 metric_date 筛选；
 *  - 金额、完成数、完成率、环比变化比例全部由代码计算并写入 Markdown，
 *    模型只输出「模型解读」，不得改写数字；
 *  - 完成数优先使用 todos.completed_at；旧库无该列时退回 updated_at 并在报告中标注；
 *  - 周报落库后再次生成默认直接返回历史原文（不再重算），只有显式 force 才重算。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import { isLlmConfigured } from './llm.js';
import {
  addDaysYmd,
  listYmdRange,
  previousMonth,
  previousWeekRangeUtc,
  shanghaiMonthRangeUtc,
  shanghaiMonthYmdRange,
  shanghaiWeekRangeUtc,
  shanghaiWeekStartYmd,
  shanghaiWeekYmdRange,
  shanghaiYmd,
} from './period.js';
import {
  allowedNumberSet,
  hasCurrentReportSnapshot,
  recordLegacySnapshot,
  sanitizeNarrativeNumbers,
  type ReportSnapshotView,
} from './reports.js';

// ---------------------------------------------------------------------------
// 纯计算辅助（可单测）
// ---------------------------------------------------------------------------

/** 金额四舍五入到分，避免 0.1+0.2 之类的浮点尾差进入报告。 */
export function round2(n: number): number {
  return Math.round((n + Number.EPSILON) * 100) / 100;
}

export type ChangeSummary = {
  current: number;
  previous: number;
  delta: number;
  /** 上期为 0 时无意义，返回 null；其余为百分比（保留 1 位小数）。 */
  ratioPct: number | null;
  /** 可直接拼进 Markdown 的展示文案：如 "+12.5%"、"新增"、"持平"。 */
  label: string;
};

/**
 * 金额环比：上期为 0 且本期 > 0 → 「新增」；两期均为 0 → 「持平」；
 * 上期 > 0 → 按 (本期-上期)/上期 计算百分比（上期为负数不适用于消费/收入场景，仍按公式给出）。
 */
export function describeChange(currentRaw: number, previousRaw: number): ChangeSummary {
  const current = round2(currentRaw);
  const previous = round2(previousRaw);
  const delta = round2(current - previous);
  if (previous === 0) {
    if (current > 0) return { current, previous, delta, ratioPct: null, label: '新增' };
    return { current, previous, delta, ratioPct: null, label: '持平（两期均为 0）' };
  }
  const ratioPct = Math.round(((current - previous) / previous) * 1000) / 10;
  const sign = ratioPct > 0 ? '+' : '';
  return { current, previous, delta, ratioPct, label: `${sign}${ratioPct.toFixed(1)}%` };
}

/** 完成率（百分比，保留 1 位小数）；本周/本月没有新建待办时返回 null（报告写「暂无」）。 */
export function completionRatePct(done: number, created: number): number | null {
  if (created <= 0) return null;
  return Math.round((done / created) * 1000) / 10;
}

/**
 * 结余（可为负）的跨期变化文案：基期为 0 或负数时百分比没有意义，改用「新增 / 由负转正 / 减亏 / 亏损扩大」等描述。
 */
export function describeNetChange(currentRaw: number, previousRaw: number): string {
  const current = round2(currentRaw);
  const previous = round2(previousRaw);
  const delta = round2(current - previous);
  if (previous === 0) {
    if (current === 0) return '持平（两期均为 0）';
    return current > 0 ? '新增' : '由 0 转负';
  }
  if (previous < 0) {
    if (current >= 0) return '由负转正';
    if (delta > 0) return `减亏 ${money(delta)}`;
    if (delta < 0) return `亏损扩大 ${money(-delta)}`;
    return '持平';
  }
  if (current < 0) return '由正转负';
  return describeChange(current, previous).label;
}

function money(n: number): string {
  return `¥${round2(n).toFixed(2)}`;
}

function changePhrase(cur: number, prev: number): string {
  const c = describeChange(cur, prev);
  if (c.label === '新增') return `新增（上期 ${money(c.previous)}）`;
  if (c.ratioPct === null) return `${c.label}`;
  return `${c.label}（上期 ${money(c.previous)}，${c.delta >= 0 ? '增加' : '减少'} ${money(Math.abs(c.delta))}）`;
}

function fmtHours(min: number): string {
  return (min / 60).toFixed(1);
}

function avgOf(values: Array<number | null | undefined>): { avg: number; days: number } {
  const present = values.filter((v): v is number => v != null && Number.isFinite(v));
  if (present.length === 0) return { avg: 0, days: 0 };
  return { avg: present.reduce((s, v) => s + v, 0) / present.length, days: present.length };
}

// ---------------------------------------------------------------------------
// 数据访问辅助
// ---------------------------------------------------------------------------

/** todos 是否已有 completed_at 列（旧库尚无，由同步层迁移补充）。 */
function todosCompletionColumn(db: Database.Database): 'completed_at' | 'updated_at' {
  const cols = db.prepare(`PRAGMA table_info(todos)`).all() as Array<{ name: string }>;
  return cols.some((c) => c.name === 'completed_at') ? 'completed_at' : 'updated_at';
}

type FinanceRow = { type: string; category: string | null; total: number; cnt: number };

function queryFinance(db: Database.Database, ownerId: string, range: [string, string]): FinanceRow[] {
  return db
    .prepare(
      `SELECT type, category, SUM(amount) AS total, COUNT(*) AS cnt
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
          AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')
          AND occurred_at >= ? AND occurred_at < ?
        GROUP BY type, category
        ORDER BY type ASC, total DESC`,
    )
    .all(ownerId, range[0], range[1]) as FinanceRow[];
}

function sumType(rows: FinanceRow[], type: 'expense' | 'income'): number {
  return round2(rows.filter((r) => r.type === type).reduce((s, r) => s + r.total, 0));
}

function categoryBreakdown(rows: FinanceRow[], type: 'expense' | 'income'): string {
  const list = rows
    .filter((r) => r.type === type)
    .map((r) => ({ category: r.category ?? '未分类', amount: round2(r.total) }))
    .sort((a, b) => b.amount - a.amount);
  if (list.length === 0) return '无';
  const total = round2(list.reduce((s, r) => s + r.amount, 0));
  return list
    .map((r) => `${r.category} ${money(r.amount)}（${total > 0 ? ((r.amount / total) * 100).toFixed(1) : '0.0'}%）`)
    .join('、');
}

/**
 * LifeOS 1.5.1：本周专注摘要（仅本人、未删除、started_at 落在 [windowUtc[0], windowUtc[1]) 的记录）。
 * - started_at 可能来自不同客户端：带 Z/偏移的 ISO 直接按 UTC 解析；无时区的本地时间按北京时间（+08:00）理解；纯日期按北京时间当日 00:00。
 * - 旧库/旧测试库可能还没有 focus_sessions 表：异常时返回 null，周报其它部分照常生成。
 */
type FocusSummary = { sessions: number; minutes: number; seconds: number };

function parseStartedAtMs(raw: string): number | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const t = Date.parse(`${s}T00:00:00+08:00`);
    return Number.isFinite(t) ? t : null;
  }
  if (/^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(s)) {
    const t = Date.parse(`${s.replace(' ', 'T')}+08:00`);
    return Number.isFinite(t) ? t : null;
  }
  const t = Date.parse(s);
  return Number.isFinite(t) ? t : null;
}

function queryFocusSummary(db: Database.Database, ownerId: string, range: [string, string]): FocusSummary | null {
  try {
    const rows = db
      .prepare(`SELECT started_at, duration_sec FROM focus_sessions WHERE owner_id = ? AND deleted_at IS NULL`)
      .all(ownerId) as Array<{ started_at: string; duration_sec: number | null }>;
    const from = Date.parse(range[0]);
    const to = Date.parse(range[1]);
    if (!Number.isFinite(from) || !Number.isFinite(to)) return null;
    let sessions = 0;
    let seconds = 0;
    for (const row of rows) {
      const ms = parseStartedAtMs(row.started_at);
      if (ms === null || ms < from || ms >= to) continue;
      sessions += 1;
      seconds += Math.max(0, Number(row.duration_sec) || 0);
    }
    return { sessions, minutes: Math.round(seconds / 60), seconds };
  } catch {
    return null;
  }
}

type MetricRow = { metric_date: string; sleep_duration_min: number | null; screen_time_min: number | null };

function queryMetrics(db: Database.Database, ownerId: string, ymdStart: string, ymdEndExclusive: string): MetricRow[] {
  return db
    .prepare(
      `SELECT metric_date, sleep_duration_min, screen_time_min
         FROM daily_metrics
        WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ?
        ORDER BY metric_date ASC`,
    )
    .all(ownerId, ymdStart, ymdEndExclusive) as MetricRow[];
}

function missingDatesLabel(allDates: string[], rows: Array<{ metric_date: string }>): string {
  if (allDates.length === 0) return '统计区间尚未开始';
  const recorded = new Set(rows.map((r) => r.metric_date));
  const missing = allDates.filter((d) => !recorded.has(d));
  if (missing.length === 0) return '无';
  return `${missing.join('、')}（共 ${missing.length} 天，未记录的日子不按 0 计入平均）`;
}

// ---------------------------------------------------------------------------
// 周报
// ---------------------------------------------------------------------------

type WeeklyStoredRow = { id: string; summary_markdown: string };

export async function generateWeeklyReportForMember(
  member: Member,
  opts: { weekStart?: string; skipLlm?: boolean; force?: boolean; now?: Date } = {},
): Promise<{
  id: string;
  week_start_date: string;
  summary_markdown: string;
  llm_used: boolean;
  from_store?: boolean;
  window_utc?: [string, string];
  snapshot?: ReportSnapshotView;
}> {
  const db = getDb();
  const weekStart = opts.weekStart ? shanghaiWeekStartYmd(opts.weekStart) : shanghaiWeekStartYmd(opts.now ?? new Date());
  const weekEndYmd = addDaysYmd(weekStart, 7);
  const todayYmd = shanghaiYmd(opts.now ?? new Date());
  const ts = nowIso();

  // 历史周报落库后即为快照：默认直接返回原文，不因之后新增/修改交易、待办或作息而重算。
  const existing = db
    .prepare(`SELECT id, summary_markdown FROM weekly_reports WHERE owner_id = ? AND week_start_date = ? AND deleted_at IS NULL`)
    .get(member.id, weekStart) as WeeklyStoredRow | undefined;
  if (existing && !opts.force) {
    // v1.6：旧库已有的周报原文首次被读取时，补录一条降级结构化快照（best-effort，不修改 weekly_reports 原文）。
    let snapshot: ReportSnapshotView | undefined;
    try {
      if (!hasCurrentReportSnapshot(member.id, 'weekly', weekStart)) {
        const m = existing.summary_markdown.match(/###\s*模型解读\s*\n+([\s\S]*?)\s*$/);
        const legacyInterp = m?.[1]?.trim() ?? '';
        snapshot = await recordLegacySnapshot(member, {
          type: 'weekly',
          periodKey: weekStart,
          summaryMarkdown: existing.summary_markdown,
          interpretationText: legacyInterp,
          llmUsed: legacyInterp.length > 0,
          now: opts.now,
          generatedBy: 'legacy_import',
          source: 'legacy_import',
        });
      }
    } catch {
      snapshot = undefined;
    }
    return {
      id: existing.id,
      week_start_date: weekStart,
      summary_markdown: existing.summary_markdown,
      llm_used: false,
      from_store: true,
      window_utc: shanghaiWeekRangeUtc(weekStart),
      ...(snapshot ? { snapshot } : {}),
    };
  }

  const windowUtc = shanghaiWeekRangeUtc(weekStart); // [周一00:00, 下周一00:00) 北京时间
  const prevWindowUtc = previousWeekRangeUtc(weekStart);
  const [ymdStart, ymdEndExclusive] = shanghaiWeekYmdRange(weekStart);
  // 已过去的日子（用于标注缺失）；本周未到的日子不算缺失
  const elapsedEndExclusive = todayYmd < ymdStart ? ymdStart : todayYmd >= weekEndYmd ? weekEndYmd : addDaysYmd(todayYmd, 1);
  const elapsedDates = listYmdRange(ymdStart, elapsedEndExclusive);

  // 1. 作息与屏幕：按北京时间自然日 [周一, 下周一) 闭开区间
  const metrics = queryMetrics(db, member.id, ymdStart, ymdEndExclusive);

  // 2. 待办：新建/更新按 UTC 时间戳半开区间；完成按完成时间 completed_at 归属
  const completedCol = todosCompletionColumn(db);
  const todoScope = `deleted_at IS NULL AND (owner_id = ? OR owner_id IS NULL)`;
  const countTodo = (col: string, extra = ''): number =>
    (
      db
        .prepare(
          `SELECT COUNT(*) AS c FROM todos
            WHERE ${todoScope} AND ${col} >= ? AND ${col} < ?${extra}`,
        )
        .get(member.id, windowUtc[0], windowUtc[1]) as { c: number }
    ).c;
  const todoCreated = countTodo('created_at');
  const todoUpdated = countTodo('updated_at');
  const todoDone = countTodo(completedCol, ` AND is_completed = 1`);
  const todosSample = db
    .prepare(
      `SELECT title, is_completed FROM todos
        WHERE ${todoScope} AND updated_at >= ? AND updated_at < ?
        ORDER BY updated_at DESC LIMIT 10`,
    )
    .all(member.id, windowUtc[0], windowUtc[1]) as Array<{ title: string; is_completed: number }>;
  const completedColNote =
    completedCol === 'completed_at'
      ? '完成数按 completed_at 归属本周'
      : '完成数暂以 updated_at 近似（todos 表缺少 completed_at 列，编辑待办也可能改变完成时间，需同步层补列）';

  const goals = db
    .prepare(
      `SELECT title, goal_type, current_value, target_value, unit
         FROM goals
        WHERE owner_id = ? AND deleted_at IS NULL AND status = 'active'`,
    )
    .all(member.id) as Array<{
      title: string;
      goal_type: string;
      current_value: number;
      target_value: number;
      unit: string | null;
    }>;

  // 3. 本人私人消费小节（仅统计该成员自己记录的账单）：本周 [周一, 下周一) 与上周同窗
  const myTx = queryFinance(db, member.id, windowUtc);
  const prevTx = queryFinance(db, member.id, prevWindowUtc);
  const totalExpense = sumType(myTx, 'expense');
  const totalIncome = sumType(myTx, 'income');
  const prevExpense = sumType(prevTx, 'expense');
  const prevIncome = sumType(prevTx, 'income');
  const net = round2(totalIncome - totalExpense);
  const prevNet = round2(prevIncome - prevExpense);
  const doneRate = completionRatePct(todoDone, todoCreated);
  const sleep = avgOf(metrics.map((m) => m.sleep_duration_min));
  const screen = avgOf(metrics.map((m) => m.screen_time_min));
  const recordedDays = metrics.length;
  // LifeOS 1.5.1：本周专注记录摘要（本人、活跃、started_at 落窗）；旧库无表时返回 null，不输出该行
  const focus = queryFocusSummary(db, member.id, windowUtc);

  const stats = {
    week_start: weekStart,
    week_end_exclusive: weekEndYmd,
    window_utc: windowUtc,
    timezone: 'Asia/Shanghai',
    todos: {
      created: todoCreated,
      updated: todoUpdated,
      completed: todoDone,
      completion_rate_pct: doneRate,
      completion_basis: completedCol,
    },
    metrics: {
      recorded_days: recordedDays,
      elapsed_days: elapsedDates.length,
      missing_dates: elapsedDates.filter((d) => !metrics.some((m) => m.metric_date === d)),
      avg_sleep_hours: sleep.days > 0 ? Number(fmtHours(sleep.avg)) : null,
      sleep_days: sleep.days,
      avg_screen_hours: screen.days > 0 ? Number(fmtHours(screen.avg)) : null,
      screen_days: screen.days,
    },
    personal_finance: {
      expense: totalExpense,
      income: totalIncome,
      net,
      prev_expense: prevExpense,
      prev_income: prevIncome,
      prev_net: prevNet,
      expense_change_pct: describeChange(totalExpense, prevExpense).ratioPct,
      income_change_pct: describeChange(totalIncome, prevIncome).ratioPct,
      breakdown: myTx,
    },
    focus: focus ? { sessions: focus.sessions, minutes: focus.minutes } : null,
  };

  // 4. 代码生成的确定性统计块：所有金额、数量、比例只在这里出现
  let markdown =
    `## ${member.name} 的个人周报（${weekStart} 起）\n\n` +
    `> 统计区间：${weekStart} 00:00 至 ${weekEndYmd} 00:00（北京时间，左闭右开）；对比区间为上一周；金额单位：人民币元。\n\n` +
    `### 数据摘要（由程序计算）\n\n` +
    `- **行动完成**：本周完成待办 **${todoDone}** 条，新建 ${todoCreated} 条，有更新 ${todoUpdated} 条；` +
    `完成率（本周完成 ÷ 本周新建）${doneRate === null ? '暂无（本周无新建待办）' : `**${doneRate.toFixed(1)}%**`}` +
    `（${completedColNote}）\n` +
    `- **作息与屏幕**：已过去 ${elapsedDates.length} 天中记录 ${recordedDays} 天，缺失日期：${missingDatesLabel(elapsedDates, metrics)}\n` +
    `  - 平均睡眠：${sleep.days > 0 ? `${fmtHours(sleep.avg)} 小时（${sleep.days} 天有数据）` : '暂无有效记录'}\n` +
    `  - 平均屏幕：${screen.days > 0 ? `${fmtHours(screen.avg)} 小时（${screen.days} 天有数据）` : '暂无有效记录'}\n` +
    `- **个人消费小节（仅本人账单）**\n` +
    `  - 本周支出 **${money(totalExpense)}**，较上周${changePhrase(totalExpense, prevExpense)}\n` +
    `  - 本周收入 **${money(totalIncome)}**，较上周${changePhrase(totalIncome, prevIncome)}\n` +
    `  - 本周结余 **${money(net)}**（上周 ${money(prevNet)}；${describeNetChange(net, prevNet)}）\n` +
    `  - 支出分类：${categoryBreakdown(myTx, 'expense')}\n` +
    `  - 收入分类：${categoryBreakdown(myTx, 'income')}\n`;

  if (focus && focus.sessions > 0) {
    markdown += `- **专注**：本周专注 ${focus.sessions} 次，共 ${focus.minutes} 分钟\n`;
  }

  if (goals.length > 0) {
    markdown += `- **进行中目标**：${goals.map((g) => `${g.title} ${g.current_value}/${g.target_value}${g.unit ?? ''}`).join('；')}\n`;
  }

  let llmUsed = false;
  let interpretationText = '';
  if (!opts.skipLlm && isLlmConfigured()) {
    try {
      const llmRes = await meteredCompletion(member.id, 'weekly',
        [
          {
            role: 'system',
            content:
              '你是个人生活复盘助手。下面给出的是程序已核算好的本周统计数据（JSON）。你只负责解读：输出简洁、温和、有洞察的中文 Markdown，包含 1) 本周亮点与行动复盘；2) 睡眠与屏幕习惯建议（只做相关描述，不写因果）；3) 个人收支解读；4) 下周 2 条具体改进建议。严禁重新计算、修改或编造任何金额、数量、比例；只能引用给定数字；数据缺失时如实说明，不把未记录当作 0。只输出解读正文，不要重复数据摘要，不要输出一级/二级标题。',
          },
          {
            role: 'user',
            content: JSON.stringify({
              member: member.name,
              week_start: weekStart,
              stats,
              goals,
              todos_sample: todosSample,
            }),
          },
        ],
        { temperature: 0.4, maxTokens: 1000 },
      );
      // 统计块始终保留，模型内容只作为解读追加，不能覆盖代码算出的数字；
      // v1.6：模型解读中与统计事实不一致的数字句会被剔除（定性句子保留）。
      const cleaned = sanitizeNarrativeNumbers(llmRes.content.trim(), allowedNumberSet(stats));
      if (cleaned.text) {
        markdown += `\n### 模型解读\n\n${cleaned.text}\n`;
        interpretationText = cleaned.text;
        llmUsed = true;
      }
    } catch {
      // 降级保留统计版周报
    }
  }

  const id = existing?.id ?? randomUUID();
  if (existing) {
    db.prepare(`UPDATE weekly_reports SET summary_markdown = ?, updated_at = ? WHERE id = ?`).run(markdown, ts, id);
  } else {
    db.prepare(
      `INSERT INTO weekly_reports (id, owner_id, week_start_date, summary_markdown, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    ).run(id, member.id, weekStart, markdown, ts, ts);
  }

  // v1.6：同步写入结构化快照（新体系）。重复生成默认在上面直接返回历史；force 时新版本落库、旧版本保留。
  let snapshot: ReportSnapshotView | undefined;
  try {
    snapshot = await recordLegacySnapshot(member, {
      type: 'weekly',
      periodKey: weekStart,
      summaryMarkdown: markdown,
      interpretationText,
      llmUsed,
      now: opts.now,
      generatedBy: opts.force ? 'legacy_force' : 'legacy',
    });
  } catch {
    // 快照落库失败不应破坏旧版周报返回（旧调用方仍可读取 weekly_reports 原文）
    snapshot = undefined;
  }
  return {
    id,
    week_start_date: weekStart,
    summary_markdown: markdown,
    llm_used: llmUsed,
    window_utc: windowUtc,
    ...(snapshot ? { snapshot } : {}),
  };
}

// ---------------------------------------------------------------------------
// 月度深度洞察
// ---------------------------------------------------------------------------

const TOTAL_BUDGET_LABELS = new Set(['总预算', '总', '合计', '全部', 'total', 'TOTAL', 'all', 'ALL']);

export async function generateMonthlyInsightForMember(
  member: Member,
  opts: { month?: string; skipLlm?: boolean; now?: Date } = {},
): Promise<{
  month: string;
  summary_markdown: string;
  llm_used: boolean;
  window_utc?: [string, string];
  snapshot?: ReportSnapshotView;
}> {
  const db = getDb();
  const now = opts.now ?? new Date();
  const todayYmd = shanghaiYmd(now);
  const month = opts.month ?? todayYmd.slice(0, 7);
  const windowUtc = shanghaiMonthRangeUtc(month); // 校验月份格式，非法月份抛 RangeError
  const [monthStartYmd, nextMonthStartYmd] = shanghaiMonthYmdRange(month);
  const prevMonth = previousMonth(month);
  const prevWindowUtc = shanghaiMonthRangeUtc(prevMonth);

  // 1. 本月交易：occurred_at ∈ [本月月初, 下月月初) UTC
  const txRows = queryFinance(db, member.id, windowUtc);
  const prevTxRows = queryFinance(db, member.id, prevWindowUtc);
  const totalExpense = sumType(txRows, 'expense');
  const totalIncome = sumType(txRows, 'income');
  const prevExpense = sumType(prevTxRows, 'expense');
  const prevIncome = sumType(prevTxRows, 'income');
  const net = round2(totalIncome - totalExpense);
  const prevNet = round2(prevIncome - prevExpense);

  // 2. 预算按月份字符串列 month 精确匹配
  const budgets = db
    .prepare(`SELECT category, amount FROM budgets WHERE owner_id = ? AND month = ? AND deleted_at IS NULL`)
    .all(member.id, month) as Array<{ category: string; amount: number }>;
  const spentByCategory = new Map<string, number>();
  for (const r of txRows) {
    if (r.type !== 'expense') continue;
    const key = r.category ?? '未分类';
    spentByCategory.set(key, round2((spentByCategory.get(key) ?? 0) + r.total));
  }
  const budgetRows = budgets.map((b) => {
    const isTotal = TOTAL_BUDGET_LABELS.has(b.category);
    const spent = isTotal ? totalExpense : (spentByCategory.get(b.category) ?? 0);
    const amount = round2(b.amount);
    const remaining = round2(amount - spent);
    const usedPct = amount > 0 ? Math.round((spent / amount) * 1000) / 10 : null;
    const status =
      amount > 0 && spent > amount
        ? '超支'
        : amount > 0 && spent === amount
          ? '已用尽'
          : usedPct !== null && usedPct >= 80
            ? '接近上限'
            : '正常';
    return { category: b.category, amount, spent, remaining, usedPct, status, isTotal };
  });

  // 3. 作息：metric_date ∈ [月初, 下月初)；缺失日期只统计已过去的日子
  const metrics = queryMetrics(db, member.id, monthStartYmd, nextMonthStartYmd);
  const elapsedEndExclusive =
    todayYmd < monthStartYmd ? monthStartYmd : todayYmd >= nextMonthStartYmd ? nextMonthStartYmd : addDaysYmd(todayYmd, 1);
  const elapsedDates = listYmdRange(monthStartYmd, elapsedEndExclusive);

  // 4. 待办：新建按 created_at 归属本月；完成按 completed_at（缺失时 updated_at 近似）归属本月
  const completedCol = todosCompletionColumn(db);
  const todoCreated = (
    db
      .prepare(
        `SELECT COUNT(*) AS c FROM todos
          WHERE owner_id = ? AND deleted_at IS NULL AND created_at >= ? AND created_at < ?`,
      )
      .get(member.id, windowUtc[0], windowUtc[1]) as { c: number }
  ).c;
  const todoDone = (
    db
      .prepare(
        `SELECT COUNT(*) AS c FROM todos
          WHERE owner_id = ? AND deleted_at IS NULL AND is_completed = 1 AND ${completedCol} >= ? AND ${completedCol} < ?`,
      )
      .get(member.id, windowUtc[0], windowUtc[1]) as { c: number }
  ).c;
  const doneRate = completionRatePct(todoDone, todoCreated);
  const completedColNote =
    completedCol === 'completed_at'
      ? '完成数按 completed_at 归属本月'
      : '完成数暂以 updated_at 近似（todos 表缺少 completed_at 列，需同步层补列）';

  const sleep = avgOf(metrics.map((m) => m.sleep_duration_min));
  const screen = avgOf(metrics.map((m) => m.screen_time_min));
  const avgSleepH = sleep.days > 0 ? fmtHours(sleep.avg) : '暂无';
  const avgScreenH = screen.days > 0 ? fmtHours(screen.avg) : '暂无';

  const stats = {
    month,
    window_utc: windowUtc,
    timezone: 'Asia/Shanghai',
    prev_month: prevMonth,
    totalExpense,
    totalIncome,
    net,
    prevExpense,
    prevIncome,
    prevNet,
    expense_change_pct: describeChange(totalExpense, prevExpense).ratioPct,
    income_change_pct: describeChange(totalIncome, prevIncome).ratioPct,
    byCategory: txRows,
    budgets: budgetRows,
    recordedDays: metrics.length,
    elapsedDays: elapsedDates.length,
    missingDates: elapsedDates.filter((d) => !metrics.some((m) => m.metric_date === d)),
    avgSleepH,
    avgScreenH,
    todoTotal: todoCreated,
    todoDone,
    todoCompletionRatePct: doneRate,
    completionBasis: completedCol,
  };

  let markdown =
    `## ${member.name} 的 ${month} 月度深度洞察\n\n` +
    `> 统计区间：${monthStartYmd} 00:00 至 ${nextMonthStartYmd} 00:00（北京时间，左闭右开）；对比区间为 ${prevMonth}；金额单位：人民币元。\n\n` +
    `### 数据摘要（由程序计算）\n\n` +
    `- **收支概览**：本月个人支出 **${money(totalExpense)}**，较上月${changePhrase(totalExpense, prevExpense)}；` +
    `收入 **${money(totalIncome)}**，较上月${changePhrase(totalIncome, prevIncome)}；结余 **${money(net)}**（上月 ${money(prevNet)}，${describeNetChange(net, prevNet)}）\n` +
    `  - 支出分类：${categoryBreakdown(txRows, 'expense')}\n` +
    `  - 收入分类：${categoryBreakdown(txRows, 'income')}\n` +
    `- **预算执行**：\n` +
    (budgetRows.length === 0
      ? `  - 本月未设置预算\n`
      : budgetRows
          .map(
            (b) =>
              `  - ${b.category}：预算 ${money(b.amount)}，已用 ${money(b.spent)}，剩余 ${money(b.remaining)}，` +
              `使用率 ${b.usedPct === null ? '—（预算为 0）' : `${b.usedPct.toFixed(1)}%`}，${b.status}`,
          )
          .join('\n') + '\n') +
    `- **作息记录**：已过去 ${elapsedDates.length} 天中打卡 ${metrics.length} 天，缺失日期：${missingDatesLabel(elapsedDates, metrics)}；` +
    `平均睡眠 ${sleep.days > 0 ? `${avgSleepH} 小时（${sleep.days} 天有数据）` : '暂无有效记录'}，` +
    `平均屏幕 ${screen.days > 0 ? `${avgScreenH} 小时（${screen.days} 天有数据）` : '暂无有效记录'}\n` +
    `- **执行力**：本月新建待办 ${todoCreated} 条，已完成 **${todoDone}** 条，` +
    `完成率（本月完成 ÷ 本月新建）${doneRate === null ? '暂无（本月无新建待办）' : `**${doneRate.toFixed(1)}%**`}（${completedColNote}）\n`;

  let llmUsed = false;
  let interpretationText = '';
  if (!opts.skipLlm && isLlmConfigured()) {
    try {
      const llmRes = await meteredCompletion(member.id, 'monthly',
        [
          {
            role: 'system',
            content:
              '你是 LifeOS 个人月度复盘顾问。下面给出的是程序已核算好的月度统计数据（JSON）。你只负责解读：生成一份 300~500 字的中文 Markdown 月度深度洞察，包含 1) 财务与预算点评；2) 精力与作息规律（只做相关描述，不写因果）；3) 下月 3 条具体可落地优化建议。语气真诚务实。严禁重新计算、修改或编造任何金额、数量、比例；只能引用给定数字；数据缺失时如实说明，不把未记录当作 0。只输出解读正文，不要重复数据摘要，不要输出一级/二级标题。',
          },
          {
            role: 'user',
            content: JSON.stringify({ member: member.name, month, stats }),
          },
        ],
        { temperature: 0.4, maxTokens: 1200 },
      );
      // 统计块始终保留，模型内容只作为解读追加；与统计事实不一致的数字句剔除
      const cleaned = sanitizeNarrativeNumbers(llmRes.content.trim(), allowedNumberSet(stats));
      if (cleaned.text) {
        markdown += `\n### 模型解读\n\n${cleaned.text}\n`;
        interpretationText = cleaned.text;
        llmUsed = true;
      }
    } catch {
      // 降级保留统计版
    }
  }

  let snapshot: ReportSnapshotView | undefined;
  try {
    snapshot = await recordLegacySnapshot(member, {
      type: 'monthly',
      periodKey: month,
      summaryMarkdown: markdown,
      interpretationText,
      llmUsed,
      now,
      generatedBy: 'legacy_monthly',
    });
  } catch {
    snapshot = undefined;
  }
  return {
    month,
    summary_markdown: markdown,
    llm_used: llmUsed,
    window_utc: windowUtc,
    ...(snapshot ? { snapshot } : {}),
  };
}
