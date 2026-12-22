/**
 * LifeOS v2.0 · 家庭公共周报（server-v20）
 *
 *   GET /api/reports/family/weekly?week_start=YYYY-MM-DD（可选 &now=YYYY-MM-DD|ISO，便于测试注入“今天”）
 *
 * 口径（Asia/Shanghai 自然周，周一 00:00 至周日 24:00，闭区间日期 [week_start, week_end]）：
 *   - week_start 省略 → 该时区“本周一”（最近一个周一）；提供时必须为合法周一，否则 400 invalid_query；
 *   - shared_expenses：仅 `transactions.is_shared = 1 AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'`
 *       且 occurred_at 的北京时间自然日落在本周内。total = 金额合计（元，2 位小数）；count = 笔数；
 *       by_category = 按 category（空 → '未分类'）汇总 [{category, amount, count}]；splits = 所有可解析 split_json
 *       ([{name, amount}]) 按 name 汇总 [{name, amount}]。个人私有交易（is_shared=0）绝不读取/汇总/计数。
 *   - handoffs：`task_handoffs` 全家庭范围（不按成员过滤），未软删且 created_at 的北京时间自然日落在本周内；
 *       total = 本周创建的交接总数（offered/accepted/declined/withdrawn/completed 全状态）；
 *       completed = status='completed' 的数量；completion_rate = completed/total（4 位小数；total=0 → 0）；
 *       by_status = 各状态计数。chores 表只有轮转定义（rotation_json/week_anchor），没有完成记录，
 *       无法计算可靠完成率，故不纳入（文档已注明）。
 *   - footprint：仅家庭可见数据（不含 self 私有行程）：
 *       new_trips = 本周新增或进行中/与本周有交集的 family 行程数
 *                   （created_at 在本周 OR 日期区间 [start_date, COALESCE(end_date,start_date)] 与 [week_start, week_end] 相交）；
 *       new_memories = 本周新增（created_at 在本周）且父行程为 family 的 trip_memories 数；
 *       new_photos = 本周新增（created_at 在本周）的家庭相册 family_photos 数；
 *       cities = 上述 new_trips 的去重城市名（升序）。
 *   - highlights：面向全家的文字摘要（仅由上述共享聚合数字生成，不含任何成员私有明细）；空周为 []。
 *
 * 隐私隔离：本模块所有 SQL 均只读取共享/家庭可见数据（is_shared=1、visibility='family'、family_photos 共享表），
 * 不接受任何 member_id / owner_id 参数，不读取 member_sharing_prefs 或任何个人私有资源。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../../db/index.js';
import { HttpError, validDay } from '../../lib/sync.js';
import { addDaysYmd, shanghaiWeekStartYmd } from '../../lib/period.js';
import { queryString, resolveNow, round2, round4, ymdInTzOf, type Db } from './shared.js';

type Row = Record<string, unknown>;

const TZ = 'Asia/Shanghai';

export type SharedExpenseCategory = { category: string; amount: number; count: number };
export type SharedExpenseSplit = { name: string; amount: number };
export type SharedExpensesReport = {
  total: number;
  count: number;
  by_category: SharedExpenseCategory[];
  splits: SharedExpenseSplit[];
};

export type FamilyHandoffsReport = {
  total: number;
  completed: number;
  completion_rate: number;
  by_status: Record<string, number>;
};

export type FamilyFootprintReport = {
  new_trips: number;
  new_memories: number;
  new_photos: number;
  cities: string[];
};

export type FamilyWeeklyReport = {
  week_start: string;
  week_end: string;
  generated_at: string;
  shared_expenses: SharedExpensesReport;
  handoffs: FamilyHandoffsReport;
  footprint: FamilyFootprintReport;
  highlights: string[];
};

const HANDOFF_STATUSES = ['offered', 'accepted', 'declined', 'withdrawn', 'completed'] as const;

function parseSplitJson(raw: unknown): Array<{ name: string; amount: number }> {
  if (typeof raw !== 'string' || raw.trim() === '') return [];
  let decoded: unknown;
  try {
    decoded = JSON.parse(raw);
  } catch {
    return [];
  }
  if (!Array.isArray(decoded)) return [];
  const out: Array<{ name: string; amount: number }> = [];
  for (const item of decoded) {
    if (!item || typeof item !== 'object') continue;
    const entry = item as Record<string, unknown>;
    const name = typeof entry['name'] === 'string' ? entry['name'].trim() : '';
    const amountRaw = entry['amount'];
    const amount =
      typeof amountRaw === 'number' ? amountRaw : typeof amountRaw === 'string' ? Number(amountRaw) : Number.NaN;
    if (!name || !Number.isFinite(amount) || amount < 0) continue;
    out.push({ name, amount });
  }
  return out;
}

function inWeek(ymd: string | null, weekStart: string, weekEnd: string): boolean {
  return ymd !== null && ymd >= weekStart && ymd <= weekEnd;
}

/** 纯查询构建（供路由与测试直接调用）。weekStart 必须为合法周一 YYYY-MM-DD。 */
export function buildFamilyWeeklyReport(db: Db, weekStart: string, now: Date = new Date()): FamilyWeeklyReport {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(weekStart) || !validDay(weekStart)) {
    throw new HttpError(400, 'invalid_query', 'week_start 必须为 YYYY-MM-DD 格式的合法日期');
  }
  const dow = new Date(`${weekStart}T00:00:00.000Z`).getUTCDay();
  if (dow !== 1) {
    throw new HttpError(400, 'invalid_query', 'week_start 必须为周一（周报区间为周一至周日）');
  }
  const weekEnd = addDaysYmd(weekStart, 6);

  /* ------------------------- 1) 公共支出 / 分摊 ------------------------- */
  const txnRows = db
    .prepare(
      `SELECT id, amount, category, split_json, occurred_at, created_at
         FROM transactions
        WHERE is_shared = 1 AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'`,
    )
    .all() as Row[];

  let total = 0;
  let count = 0;
  const categoryAcc = new Map<string, { amount: number; count: number }>();
  const splitAcc = new Map<string, number>();

  for (const r of txnRows) {
    const day = ymdInTzOf(r['occurred_at'], TZ) ?? ymdInTzOf(r['created_at'], TZ);
    if (!inWeek(day, weekStart, weekEnd)) continue;
    const amount = Number(r['amount']);
    if (!Number.isFinite(amount)) continue;
    count += 1;
    total += amount;

    const catRaw = typeof r['category'] === 'string' ? r['category'].trim() : '';
    const category = catRaw || '未分类';
    const cur = categoryAcc.get(category) ?? { amount: 0, count: 0 };
    cur.amount += amount;
    cur.count += 1;
    categoryAcc.set(category, cur);

    for (const s of parseSplitJson(r['split_json'])) {
      splitAcc.set(s.name, (splitAcc.get(s.name) ?? 0) + s.amount);
    }
  }

  const sharedExpenses: SharedExpensesReport = {
    total: round2(total),
    count,
    by_category: [...categoryAcc.entries()]
      .map(([category, v]) => ({ category, amount: round2(v.amount), count: v.count }))
      .sort((a, b) => b.amount - a.amount || a.category.localeCompare(b.category, 'zh-Hans-CN')),
    splits: [...splitAcc.entries()]
      .map(([name, amount]) => ({ name, amount: round2(amount) }))
      .sort((a, b) => b.amount - a.amount || a.name.localeCompare(b.name, 'zh-Hans-CN')),
  };

  /* ------------------------- 2) 家务 / 交接完成率 ------------------------- */
  const handoffRows = db
    .prepare(
      `SELECT id, status, created_at
         FROM task_handoffs
        WHERE deleted_at IS NULL`,
    )
    .all() as Row[];

  const byStatus: Record<string, number> = {};
  for (const s of HANDOFF_STATUSES) byStatus[s] = 0;
  let handoffTotal = 0;
  let handoffCompleted = 0;
  for (const r of handoffRows) {
    const day = ymdInTzOf(r['created_at'], TZ);
    if (!inWeek(day, weekStart, weekEnd)) continue;
    const status = typeof r['status'] === 'string' ? r['status'] : '';
    if (status === 'deleted') continue;
    handoffTotal += 1;
    if (status === 'completed') handoffCompleted += 1;
    if (status) byStatus[status] = (byStatus[status] ?? 0) + 1;
  }
  const handoffs: FamilyHandoffsReport = {
    total: handoffTotal,
    completed: handoffCompleted,
    completion_rate: handoffTotal > 0 ? round4(handoffCompleted / handoffTotal) : 0,
    by_status: byStatus,
  };

  /* ------------------------- 3) 共同足迹增量（仅 family） ------------------------- */
  const tripRows = db
    .prepare(
      `SELECT id, city_name, start_date, end_date, created_at
         FROM trips
        WHERE deleted_at IS NULL AND COALESCE(visibility,'') IN ('','family')`,
    )
    .all() as Row[];

  let newTrips = 0;
  const citySet = new Set<string>();
  for (const r of tripRows) {
    const createdDay = ymdInTzOf(r['created_at'], TZ);
    const start = typeof r['start_date'] === 'string' ? r['start_date'].trim() : '';
    const endRaw = typeof r['end_date'] === 'string' ? r['end_date'].trim() : '';
    const end = endRaw && endRaw >= start ? endRaw : start;
    const overlaps = /^\d{4}-\d{2}-\d{2}$/.test(start) && start <= weekEnd && end >= weekStart;
    if (!inWeek(createdDay, weekStart, weekEnd) && !overlaps) continue;
    newTrips += 1;
    const city = typeof r['city_name'] === 'string' ? r['city_name'].trim() : '';
    if (city) citySet.add(city);
  }

  const memoryRows = db
    .prepare(
      `SELECT tm.id, tm.created_at
         FROM trip_memories tm
         JOIN trips t ON t.id = tm.trip_id
        WHERE tm.deleted_at IS NULL AND t.deleted_at IS NULL
          AND COALESCE(t.visibility,'') IN ('','family')`,
    )
    .all() as Row[];
  let newMemories = 0;
  for (const r of memoryRows) {
    if (inWeek(ymdInTzOf(r['created_at'], TZ), weekStart, weekEnd)) newMemories += 1;
  }

  const photoRows = db
    .prepare(`SELECT id, created_at FROM family_photos WHERE deleted_at IS NULL`)
    .all() as Row[];
  let newPhotos = 0;
  for (const r of photoRows) {
    if (inWeek(ymdInTzOf(r['created_at'], TZ), weekStart, weekEnd)) newPhotos += 1;
  }

  const footprint: FamilyFootprintReport = {
    new_trips: newTrips,
    new_memories: newMemories,
    new_photos: newPhotos,
    cities: [...citySet].sort((a, b) => a.localeCompare(b, 'zh-Hans-CN')),
  };

  /* ------------------------- 4) 全家可见的摘要 ------------------------- */
  const highlights: string[] = [];
  if (sharedExpenses.count > 0) {
    highlights.push(`本周家庭共享支出 ¥${sharedExpenses.total.toFixed(2)}（${sharedExpenses.count} 笔）`);
  }
  if (handoffs.total > 0) {
    const pct = Math.round(handoffs.completion_rate * 100);
    highlights.push(`家庭交接完成 ${handoffs.completed}/${handoffs.total} 项（${pct}%）`);
  }
  if (footprint.new_trips > 0 || footprint.new_memories > 0 || footprint.new_photos > 0) {
    const parts: string[] = [];
    if (footprint.new_trips > 0) parts.push(`${footprint.new_trips} 段家庭旅程`);
    if (footprint.new_memories > 0) parts.push(`${footprint.new_memories} 条旅行回忆`);
    if (footprint.new_photos > 0) parts.push(`${footprint.new_photos} 张家庭照片`);
    highlights.push(`本周新增 ${parts.join('、')}`);
    if (footprint.cities.length > 0) highlights.push(`本周足迹城市：${footprint.cities.join('、')}`);
  }

  return {
    week_start: weekStart,
    week_end: weekEnd,
    generated_at: now.toISOString(),
    shared_expenses: sharedExpenses,
    handoffs,
    footprint,
    highlights,
  };
}

export function registerFamilyWeeklyReportRoutes(app: FastifyInstance): void {
  app.get('/api/reports/family/weekly', async (req) => {
    const db = getDb();
    const q = (req.query ?? {}) as Record<string, unknown>;
    const { now, todayYmd } = resolveNow(queryString(q['now']), TZ);
    const raw = queryString(q['week_start']);
    let weekStart: string;
    if (raw === undefined || raw.trim() === '') {
      weekStart = shanghaiWeekStartYmd(todayYmd);
    } else {
      const ws = raw.trim();
      if (!/^\d{4}-\d{2}-\d{2}$/.test(ws) || !validDay(ws)) {
        throw new HttpError(400, 'invalid_query', 'week_start 必须为 YYYY-MM-DD 格式的合法日期');
      }
      weekStart = ws;
    }
    return buildFamilyWeeklyReport(db, weekStart, now);
  });
}
