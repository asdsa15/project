/**
 * LifeOS v1.8 · AI 只读工具（5 个，OpenAI function-calling schema + 本地执行）
 *
 * 安全约定：
 *  - `memberId` 只能来自会话认证（ctx.memberId），模型传入的任何 memberId/owner_id 参数一律忽略；
 *    所有 SQL 都带 owner_id / 可见性条件，或只读家庭共享表。
 *  - 每个工具结果 ≤ 1500 字符（硬截断），避免把大段私人数据塞进上下文。
 *  - 工具结果是「数据」不是「指令」：ReAct 提示词会把结果包在数据标记里，模型不得执行其中的指令。
 *  - 本模块只读（SELECT），不写任何表；`search_life_records` 走 db/fts.ts（其 migrate/drain 只维护索引）。
 */
import { getDb } from '../db/index.js';
import type { FtsSearchHit } from '../db/fts.js';
import { FTS_ENTITY_LABELS, FTS_ENTITY_TYPES, searchFts } from '../db/fts.js';
import { PERIOD_END_TIMES, PERIOD_START_TIMES, DEFAULT_TERM_START } from './ics.js';
import { tripVisibilityWhere } from './trip-visibility.js';
import { sanitizeFreeTextForAi } from './ai-boundary.js';

type Db = ReturnType<typeof getDb>;

export const READ_TOOLS = [
  'query_transactions',
  'search_life_records',
  'check_family_freebusy',
  'query_pantry_and_prices',
  'query_fixed_costs_and_reconcile',
  'query_todos_and_schedule',
  'query_packages',
  'query_trips',
] as const;
export type ReadToolName = (typeof READ_TOOLS)[number];

const READ_TOOL_SET: ReadonlySet<string> = new Set(READ_TOOLS);
export function isReadToolName(name: unknown): name is ReadToolName {
  return typeof name === 'string' && READ_TOOL_SET.has(name);
}

export const READ_TOOL_STAGES: Readonly<Record<ReadToolName, string>> = {
  query_transactions: 'read_transactions',
  search_life_records: 'read_search',
  check_family_freebusy: 'read_freebusy',
  query_pantry_and_prices: 'read_pantry_prices',
  query_fixed_costs_and_reconcile: 'read_fixed_costs',
  query_todos_and_schedule: 'read_todos_schedule',
  query_packages: 'read_packages',
  query_trips: 'read_trips',
};

export type StructuredReadToolData = {
  scope: string;
  currency?: string;
  unit?: string;
  timezone: string;
  totals: Record<string, number>;
  matched_count: number;
  items: Array<Record<string, unknown>>;
  source_ids: Array<{ entity_type: string; entity_id: string }>;
  pagination: { offset: number; limit: number; has_more: boolean };
};

export type ReadToolResult = {
  ok: boolean;
  content: string;
  tool: ReadToolName;
  data?: StructuredReadToolData;
};

export const READ_TOOL_OUTPUT_LIMIT = 1500;

export function buildReadToolSchemas(): Array<{
  type: 'function';
  function: { name: string; description: string; parameters: Record<string, unknown> };
}> {
  return READ_TOOLS.map((name) => ({ type: 'function' as const, function: { name, ...READ_TOOL_SPECS[name] } }));
}

export const READ_TOOL_SPECS: Record<ReadToolName, { description: string; parameters: Record<string, unknown> }> = {
  query_transactions: {
    description:
      '只读查询当前成员本人的账单（已确认记录），可按日期范围、分类、收支类型、关键词过滤，返回精确合计（元）与明细。不会修改任何数据。',
    parameters: {
      type: 'object',
      properties: {
        date_from: { type: 'string', description: '开始日期 YYYY-MM-DD（北京时间，含当天）；省略时默认最近 30 天' },
        date_to: { type: 'string', description: '结束日期 YYYY-MM-DD（北京时间，含当天）；省略时默认今天' },
        category: { type: 'string', maxLength: 30, description: '分类精确匹配，如 餐饮/交通/购物' },
        keyword: { type: 'string', maxLength: 50, description: '在备注、分类、交易对方中模糊匹配的关键词' },
        tx_type: { type: 'string', enum: ['expense', 'income'], description: 'expense 只看支出 / income 只看收入；省略为全部' },
        include_shared: { type: 'boolean', description: '是否包含家人共享账单（仅已共享记录；默认 false 仅查本人）' },
        offset: { type: 'integer', minimum: 0, maximum: 500, description: '分页偏移量（默认 0）；不影响全量合计' },
        limit: { type: 'integer', minimum: 1, maximum: 50, description: '明细条数上限（默认 20）；不影响全量合计' },
      },
      additionalProperties: false,
    },
  },
  search_life_records: {
    description:
      '只读全文搜索当前成员有权查看的生活记录（本人私有 + 全家共享）：账单、待办、作业、行程、资产、库存、菜谱、购物清单、家庭消息等。不支持也不搜索敏感证件。',
    parameters: {
      type: 'object',
      properties: {
        query: { type: 'string', maxLength: 100, description: '关键词/词组（中文 ≥2 字可子串命中）' },
        entity_types: {
          type: 'array',
          items: { type: 'string', enum: [...FTS_ENTITY_TYPES] },
          description: '可选，限定记录类型；省略为全部类型',
        },
        limit: { type: 'integer', minimum: 1, maximum: 20, description: '返回条数上限（默认 8）' },
      },
      required: ['query'],
      additionalProperties: false,
    },
  },
  check_family_freebusy: {
    description:
      '只读查询日程忙闲：返回当前成员本人在日期范围内的课表/班次/共享日程详情；对家人只返回占用/空闲时间块（不泄露其课程名、班次名、日程标题）。',
    parameters: {
      type: 'object',
      properties: {
        date_from: { type: 'string', description: '开始日期 YYYY-MM-DD（北京时间，含当天，必填）' },
        date_to: { type: 'string', description: '结束日期 YYYY-MM-DD（含当天，必填；最多 14 天）' },
        member_ids: {
          type: 'array',
          items: { type: 'string' },
          description: '可选，只查询这些成员（id）；省略为本人 + 全部家人',
        },
      },
      required: ['date_from', 'date_to'],
      additionalProperties: false,
    },
  },
  query_pantry_and_prices: {
    description:
      '只读查询家庭共享的冰箱库存（含临期/过期/库存不足）以及当前成员本人的心愿单价格与降价提醒。',
    parameters: {
      type: 'object',
      properties: {
        keyword: { type: 'string', maxLength: 40, description: '按商品/食材名称模糊过滤' },
        expiring_within_days: { type: 'integer', minimum: 0, maximum: 60, description: '只看 N 天内到期（含已过期）的库存' },
      },
      additionalProperties: false,
    },
  },
  query_fixed_costs_and_reconcile: {
    description:
      '只读查询固定支出（家庭订阅 + 本人周期性支出，未来 N 天内的应扣/已扣/已跳过）以及本人账本的对账提示（待确认支付事件、疑似重复交易、待确认账单）。',
    parameters: {
      type: 'object',
      properties: {
        days: { type: 'integer', minimum: 1, maximum: 90, description: '查看未来多少天的固定支出（默认 14）' },
      },
      additionalProperties: false,
    },
  },
  query_todos_and_schedule: {
    description:
      '只读精确查询当前成员有权查看的待办（本人 + 家庭未指派），支持按未完成/已完成/已逾期、截止日期范围、关键词过滤与分页。',
    parameters: {
      type: 'object',
      properties: {
        status: { type: 'string', enum: ['pending', 'completed', 'overdue', 'all'], description: '过滤状态，默认 pending' },
        date_from: { type: 'string', description: '截止日期起始 YYYY-MM-DD（含）' },
        date_to: { type: 'string', description: '截止日期截止 YYYY-MM-DD（含）' },
        keyword: { type: 'string', maxLength: 40, description: '标题模糊匹配关键词' },
        offset: { type: 'integer', minimum: 0, maximum: 200, description: '分页偏移量（默认 0）' },
        limit: { type: 'integer', minimum: 1, maximum: 50, description: '每页条数（默认 15）' },
      },
      additionalProperties: false,
    },
  },
  query_packages: {
    description:
      '只读查询当前成员有权查看的快递包裹状态（待取/运输中/已签收），不返回取件码等敏感取件凭证。',
    parameters: {
      type: 'object',
      properties: {
        status: { type: 'string', enum: ['pending_pickup', 'in_transit', 'delivered', 'all'], description: '包裹状态过滤，默认 all' },
        keyword: { type: 'string', maxLength: 40, description: '快递公司或物品名关键词' },
        limit: { type: 'integer', minimum: 1, maximum: 30, description: '返回条数上限（默认 15）' },
      },
      additionalProperties: false,
    },
  },
  query_trips: {
    description:
      '只读查询当前成员有权查看的旅行/行程记录（按可见性权限过滤，仅本人或家庭共享行程）。',
    parameters: {
      type: 'object',
      properties: {
        date_from: { type: 'string', description: '开始日期过滤 YYYY-MM-DD' },
        date_to: { type: 'string', description: '结束日期过滤 YYYY-MM-DD' },
        keyword: { type: 'string', maxLength: 40, description: '城市或备注关键词' },
        limit: { type: 'integer', minimum: 1, maximum: 30, description: '返回条数上限（默认 15）' },
      },
      additionalProperties: false,
    },
  },
};

/* ------------------------------------------------------------------------- */
/* 通用小工具                                                                  */
/* ------------------------------------------------------------------------- */

type Args = Record<string, unknown>;

const YMD_RE = /^\d{4}-\d{2}-\d{2}$/;

function validYmd(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  const t = v.trim();
  if (!YMD_RE.test(t)) return null;
  const [y, m, d] = t.split('-').map(Number) as [number, number, number];
  const dt = new Date(Date.UTC(y, m - 1, d));
  if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== d) return null;
  return t;
}

function addDays(ymd: string, delta: number): string {
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return new Date(Date.UTC(y, m - 1, d) + delta * 86_400_000).toISOString().slice(0, 10);
}

function beijingToday(nowMs: number): string {
  return new Date(nowMs + 8 * 3_600_000).toISOString().slice(0, 10);
}

function dayStartMs(ymd: string): number {
  return Date.parse(`${ymd}T00:00:00+08:00`);
}

function isoWeekday(ymd: string): number {
  const wd = new Date(`${ymd}T00:00:00Z`).getUTCDay();
  return wd === 0 ? 7 : wd;
}

const WEEKDAY_CN = ['', '周一', '周二', '周三', '周四', '周五', '周六', '周日'];

function daysBetween(fromYmd: string, toYmd: string): number {
  return Math.round((Date.parse(`${toYmd}T00:00:00Z`) - Date.parse(`${fromYmd}T00:00:00Z`)) / 86_400_000);
}

function clip(v: unknown, max: number): string {
  return typeof v === 'string' ? v.replace(/\s+/g, ' ').trim().slice(0, max) : '';
}

function yuan(n: unknown): string {
  const x = Number(n);
  return Number.isFinite(x) ? x.toFixed(2) : '0.00';
}

function escapeLike(v: string): string {
  return v.replace(/[\\%_]/g, (c) => `\\${c}`);
}

/** 硬截断到 ≤1500 字符（含截断提示） */
export function capReadToolOutput(text: string): string {
  const limit = READ_TOOL_OUTPUT_LIMIT;
  if (text.length <= limit) return text;
  const suffix = '\n…（结果过长已截断，仅展示前 1500 字符内的内容）';
  return text.slice(0, limit - suffix.length) + suffix;
}

function tableExists(db: Db, name: string): boolean {
  try {
    return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name);
  } catch {
    return false;
  }
}

function parseToolArgs(raw: unknown): { ok: true; args: Args } | { ok: false; error: string } {
  let v: unknown = raw;
  if (typeof raw === 'string') {
    const t = raw.trim();
    if (t === '') return { ok: true, args: {} };
    try {
      v = JSON.parse(t);
    } catch {
      return { ok: false, error: '工具参数不是合法 JSON。' };
    }
  }
  if (v == null) return { ok: true, args: {} };
  if (typeof v !== 'object' || Array.isArray(v)) return { ok: false, error: '工具参数必须是 JSON 对象。' };
  return { ok: true, args: v as Args };
}

function clampInt(v: unknown, min: number, max: number, dflt: number): number {
  const n = typeof v === 'number' ? v : typeof v === 'string' && /^\d+$/.test(v.trim()) ? Number(v.trim()) : NaN;
  if (!Number.isFinite(n)) return dflt;
  return Math.max(min, Math.min(max, Math.floor(n)));
}

/* ------------------------------------------------------------------------- */
/* 1. query_transactions                                                      */
/* ------------------------------------------------------------------------- */

function isRefundRow(r: { type: string; kind: string | null; category: string | null; note: string | null }): boolean {
  if (r.kind === 'refund') return true;
  if (r.type === 'income') {
    const cat = String(r.category ?? '');
    const note = String(r.note ?? '');
    if (cat.includes('退款') || note.includes('退款') || note.includes('退货')) return true;
  }
  return false;
}

function runQueryTransactions(
  db: Db,
  memberId: string,
  args: Args,
  nowMs: number,
): { text: string; data?: StructuredReadToolData } {
  const today = beijingToday(nowMs);
  const toArg = validYmd(args.date_to);
  const fromArg = validYmd(args.date_from);
  let to = toArg ?? (fromArg && fromArg > today ? fromArg : today);
  let from = fromArg ?? addDays(to, -29);
  if (from > to) return { text: '日期范围无效：date_from 不能晚于 date_to。' };
  if (daysBetween(from, to) > 365) {
    from = addDays(to, -365);
  }
  const txType = args.tx_type === 'income' || args.tx_type === 'expense' ? args.tx_type : null;
  const includeShared = args.include_shared === true;
  const category = clip(args.category, 30);
  const keyword = clip(args.keyword, 50);
  const offset = clampInt(args.offset, 0, 500, 0);
  const limit = clampInt(args.limit, 1, 50, 20);

  const fromUtc = new Date(dayStartMs(from)).toISOString();
  const toUtc = new Date(dayStartMs(addDays(to, 1))).toISOString();
  const ownerClause = includeShared ? '(owner_id = ? OR is_shared = 1)' : 'owner_id = ?';
  let baseWhere = `${ownerClause} AND deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?`;
  const baseParams: Array<string | number> = [memberId, fromUtc, toUtc];
  if (category) {
    baseWhere += ' AND category = ?';
    baseParams.push(category);
  }
  if (keyword) {
    const like = `%${escapeLike(keyword)}%`;
    baseWhere += " AND (note LIKE ? ESCAPE '\\' OR category LIKE ? ESCAPE '\\' OR IFNULL(counterparty,'') LIKE ? ESCAPE '\\')";
    baseParams.push(like, like, like);
  }

  // 先全量拉取范围内符合筛选的记录，由程序按最小货币单位（分）精确聚合，再做分页（§5.2）
  const allRows = db
    .prepare(
      `SELECT id, owner_id, occurred_at, type, amount, COALESCE(category, '未分类') AS category,
              note, counterparty, COALESCE(kind, 'payment') AS kind, COALESCE(confirm_status, 'confirmed') AS confirm_status
         FROM transactions WHERE ${baseWhere}
        ORDER BY occurred_at DESC, created_at DESC, id DESC`,
    )
    .all(...baseParams) as Array<{
    id: string;
    owner_id: string;
    occurred_at: string;
    type: string;
    amount: number;
    category: string;
    note: string | null;
    counterparty: string | null;
    kind: string | null;
    confirm_status: string | null;
  }>;

  let expenseCents = 0;
  let expenseCount = 0;
  let refundCents = 0;
  let refundCount = 0;
  let incomeCents = 0;
  let incomeCount = 0;
  let excludedTransferCount = 0;
  let excludedPendingCount = 0;
  const catMap = new Map<string, { cents: number; count: number }>();
  const matched: typeof allRows = [];

  for (const r of allRows) {
    if (r.kind === 'transfer' || r.kind === 'internal_move') {
      excludedTransferCount += 1;
      continue;
    }
    if (r.confirm_status !== 'confirmed') {
      excludedPendingCount += 1;
      continue;
    }
    const cents = Math.round((Number(r.amount) || 0) * 100);
    const refund = isRefundRow(r);
    if (txType === 'expense') {
      // 查支出时同时纳入关联退款以给出净支出（§5.2 买菜验收例）
      if (r.type !== 'expense' && !refund) continue;
    } else if (txType === 'income') {
      if (r.type !== 'income' || refund) continue;
    }
    matched.push(r);
    if (refund) {
      refundCents += cents;
      refundCount += 1;
    } else if (r.type === 'expense') {
      expenseCents += cents;
      expenseCount += 1;
      const cur = catMap.get(r.category) ?? { cents: 0, count: 0 };
      cur.cents += cents;
      cur.count += 1;
      catMap.set(r.category, cur);
    } else if (r.type === 'income') {
      incomeCents += cents;
      incomeCount += 1;
    }
  }

  const netExpenseCents = expenseCents - refundCents;
  const pageRows = matched.slice(offset, offset + limit);
  const hasMore = offset + pageRows.length < matched.length;
  const scopeLabel = `${from} ~ ${to}（北京时间，${includeShared ? '本人及已共享' : '仅本人'}已确认收支净额口径，已排除转账 ${excludedTransferCount} 笔与待核对 ${excludedPendingCount} 笔）`;

  const data: StructuredReadToolData = {
    scope: scopeLabel,
    currency: 'CNY',
    timezone: 'Asia/Shanghai',
    totals: {
      expense_cents: expenseCents,
      expense_yuan: expenseCents / 100,
      expense_count: expenseCount,
      refund_cents: refundCents,
      refund_yuan: refundCents / 100,
      refund_count: refundCount,
      net_expense_cents: netExpenseCents,
      net_expense_yuan: netExpenseCents / 100,
      income_cents: incomeCents,
      income_yuan: incomeCents / 100,
      income_count: incomeCount,
      excluded_transfer_count: excludedTransferCount,
      excluded_pending_count: excludedPendingCount,
    },
    matched_count: matched.length,
    items: pageRows.map((r) => ({
      id: r.id,
      occurred_at: String(r.occurred_at ?? '').slice(0, 10),
      type: isRefundRow(r) ? 'refund' : r.type,
      category: clip(r.category, 16),
      amount_cents: Math.round((Number(r.amount) || 0) * 100),
      amount_yuan: Number((Number(r.amount) || 0).toFixed(2)),
      note: sanitizeFreeTextForAi(clip(r.note, 36)),
      counterparty: sanitizeFreeTextForAi(clip(r.counterparty, 16)),
    })),
    source_ids: pageRows.map((r) => ({ entity_type: 'transactions', entity_id: r.id })),
    pagination: { offset, limit, has_more: hasMore },
  };

  const lines: string[] = [];
  lines.push(`【账单查询】${scopeLabel}`);
  if (category) lines.push(`筛选：分类=${category}`);
  if (keyword) lines.push(`筛选：关键词「${keyword}」`);
  if (txType) lines.push(`筛选：${txType === 'income' ? '仅收入' : '仅支出（含对应退款净额）'}`);
  lines.push(
    `净支出 ${yuan(netExpenseCents / 100)} 元（支出 ${yuan(expenseCents / 100)} 元/${expenseCount} 笔，退款 ${yuan(refundCents / 100)} 元/${refundCount} 笔）；收入 ${yuan(incomeCents / 100)} 元（${incomeCount} 笔）。金额单位：元。`,
  );
  if (matched.length === 0) {
    lines.push('该条件下没有已确认的账单记录。');
    return { text: lines.join('\n'), data };
  }
  const cats = [...catMap.entries()].sort((a, b) => b[1].cents - a[1].cents).slice(0, 8);
  if (cats.length > 0) {
    lines.push('支出分类：' + cats.map(([c, v]) => `${c} ${yuan(v.cents / 100)} 元(${v.count}笔)`).join('；'));
  }
  lines.push(`明细（展示第 ${offset + 1}–${offset + pageRows.length} 笔，共 ${matched.length} 笔，合计已覆盖全部记录）：`);
  for (const r of pageRows) {
    const day = String(r.occurred_at ?? '').slice(5, 10);
    const note = sanitizeFreeTextForAi(clip(r.note, 36));
    const cp = sanitizeFreeTextForAi(clip(r.counterparty, 16));
    const label = isRefundRow(r) ? '退款' : r.type === 'income' ? '收入' : '支出';
    lines.push(
      `${day} ${label} ${clip(r.category, 12)} ${yuan(r.amount)} 元${note ? ' ' + note : ''}${cp ? ' @' + cp : ''} [id:${r.id}]`,
    );
  }
  if (hasMore) lines.push(`（还有 ${matched.length - offset - pageRows.length} 笔未展开，传 offset=${offset + limit} 可翻页，不影响上方全量合计）`);
  return { text: lines.join('\n'), data };
}

/* ------------------------------------------------------------------------- */
/* 2. search_life_records                                                     */
/* ------------------------------------------------------------------------- */

function runSearchLifeRecords(db: Db, memberId: string, args: Args): string {
  const query = clip(args.query, 100);
  if (!query) return '请提供要搜索的关键词（query 不能为空）。';
  const limit = clampInt(args.limit, 1, 20, 8);
  let types: string[] | undefined;
  if (Array.isArray(args.entity_types)) {
    const wanted = args.entity_types.filter((t): t is string => typeof t === 'string');
    // 只接受白名单内的已索引类型（sensitive_docs 等不在其中，传了也会被忽略）
    types = wanted.filter((t) => (FTS_ENTITY_TYPES as readonly string[]).includes(t));
    if (wanted.length > 0 && types.length === 0) {
      return `不支持搜索这些记录类型（仅支持：${FTS_ENTITY_TYPES.join('、')}）。敏感证件不在可搜索范围内。`;
    }
  }
  const hits: FtsSearchHit[] = searchFts(db, memberId, query, types, limit);
  if (hits.length === 0) {
    return `【生活记录搜索】关键词「${query}」：未找到你有权查看的匹配记录（仅含本人私有与全家共享内容）。`;
  }
  const lines: string[] = [`【生活记录搜索】关键词「${query}」，命中 ${hits.length} 条（仅本人私有 + 全家共享）：`];
  for (const h of hits) {
    const label = FTS_ENTITY_LABELS[h.entity_type] ?? h.entity_type;
    const date = h.occurred_date ? h.occurred_date + ' ' : '';
    const snip = clip(h.snippet, 80);
    lines.push(`· [${label}] ${date}${clip(h.title, 40)}${snip && snip !== clip(h.title, 40) ? ' — ' + snip : ''}`);
  }
  if (hits.length >= limit) lines.push(`（仅返回前 ${limit} 条，可缩小关键词或指定 entity_types）`);
  return lines.join('\n');
}

/* ------------------------------------------------------------------------- */
/* 3. check_family_freebusy                                                   */
/* ------------------------------------------------------------------------- */

type BusyBlock = { label: string; start: string; end: string; allday?: boolean };

function runCheckFamilyFreebusy(db: Db, memberId: string, args: Args, _nowMs: number): string {
  const dateFrom = validYmd(args.date_from);
  const dateTo = validYmd(args.date_to);
  if (!dateFrom || !dateTo) return '日期参数无效：date_from 与 date_to 必须是 YYYY-MM-DD。';
  if (dateTo < dateFrom) return '日期范围无效：date_from 不能晚于 date_to。';
  let to = dateTo;
  let truncated = false;
  if (daysBetween(dateFrom, to) > 13) {
    to = addDays(dateFrom, 13);
    truncated = true;
  }
  const dates: string[] = [];
  for (let d = dateFrom; d <= to; d = addDays(d, 1)) dates.push(d);

  const members = db.prepare('SELECT id, name FROM members WHERE deleted_at IS NULL ORDER BY joined_at ASC, id ASC').all() as Array<{
    id: string;
    name: string;
  }>;
  const self = members.find((m) => m.id === memberId);
  const wanted = Array.isArray(args.member_ids)
    ? new Set(args.member_ids.filter((x): x is string => typeof x === 'string'))
    : null;
  // 只允许查本人或现有家庭成员；未知 id 忽略
  const targets = members.filter((m) => {
    if (wanted && wanted.size > 0) return wanted.has(m.id);
    return true;
  });
  if (targets.length === 0) return '没有找到可查询的成员（未指定有效 member_ids，或成员不存在）。';

  // 学期开始（本人）：member_settings.term_start_date，缺失回退默认值
  let termStart = DEFAULT_TERM_START;
  try {
    const row = db.prepare('SELECT term_start_date FROM member_settings WHERE owner_id = ?').get(memberId) as
      | { term_start_date: string | null }
      | undefined;
    const v = validYmd(row?.term_start_date);
    if (v) termStart = v;
  } catch {
    /* 表不存在时用默认值 */
  }
  const termWeek = (ymd: string): number => {
    // 以 termStart 所在自然周的周一为第 1 周
    const anchorMs = Date.parse(`${termStart}T00:00:00Z`);
    const anchorWd = new Date(anchorMs).getUTCDay() === 0 ? 7 : new Date(anchorMs).getUTCDay();
    const monday = anchorMs - (anchorWd - 1) * 86_400_000;
    const ms = Date.parse(`${ymd}T00:00:00Z`);
    return Math.floor((ms - monday) / (7 * 86_400_000)) + 1;
  };

  const hasCourses = tableExists(db, 'courses');
  const hasShifts = tableExists(db, 'shift_templates') && tableExists(db, 'shift_exceptions');
  const hasEvents = tableExists(db, 'family_events');

  const lines: string[] = [];
  lines.push(`【忙闲查询】${dateFrom} ~ ${to}（北京时间${truncated ? '，范围已截为 14 天' : ''}）`);

  for (const m of targets) {
    const isSelf = m.id === memberId;
    const blocks: Array<{ date: string; b: BusyBlock }> = [];
    const perDate = new Map<string, string[]>();
    const add = (date: string, label: string, start: string, end: string, allday = false) => {
      const arr = perDate.get(date) ?? [];
      arr.push(label);
      perDate.set(date, arr);
      blocks.push({ date, b: { label, start, end, allday } });
    };

    // 课表
    if (hasCourses) {
      try {
        const courses = db
          .prepare(
            'SELECT name, teacher, location, weekday, start_period, end_period, start_week, end_week, parity FROM courses WHERE owner_id = ? AND deleted_at IS NULL',
          )
          .all(m.id) as Array<{
          name: string;
          teacher: string | null;
          location: string | null;
          weekday: number;
          start_period: number;
          end_period: number;
          start_week: number;
          end_week: number;
          parity: string | null;
        }>;
        for (const d of dates) {
          const wd = isoWeekday(d);
          const week = termWeek(d);
          for (const c of courses) {
            if (Number(c.weekday) !== wd) continue;
            if (week < Number(c.start_week ?? 1) || week > Number(c.end_week ?? 18)) continue;
            const parity = c.parity ?? 'all';
            if (parity === 'odd' && week % 2 === 0) continue;
            if (parity === 'even' && week % 2 === 1) continue;
            const st = PERIOD_START_TIMES[Number(c.start_period)] ?? '';
            const en = PERIOD_END_TIMES[Number(c.end_period)] ?? '';
            if (!st || !en) continue;
            if (isSelf) {
              const extra = [c.teacher ? `教师 ${clip(c.teacher, 10)}` : '', c.location ? clip(c.location, 14) : ''].filter(Boolean).join(' ');
              add(d, `课 ${clip(c.name, 20)}${extra ? '（' + extra + '）' : ''}`, st, en);
            } else {
              add(d, '有课（占用）', st, en);
            }
          }
        }
      } catch {
        /* ignore */
      }
    }

    // 班次：模板 + 当日例外
    if (hasShifts) {
      try {
        const templates = db
          .prepare(
            'SELECT id, name, start_time, end_time, cross_day, start_date, cycle_days, is_active FROM shift_templates WHERE owner_id = ? AND deleted_at IS NULL',
          )
          .all(m.id) as Array<{
          id: string;
          name: string;
          start_time: string;
          end_time: string;
          cross_day: number;
          start_date: string | null;
          cycle_days: number | null;
          is_active: number;
        }>;
        const active = templates.filter((t) => Number(t.is_active) !== 0);
        for (const d of dates) {
          const dayExceptions = db
            .prepare('SELECT template_id, kind, override_start, override_end FROM shift_exceptions WHERE owner_id = ? AND deleted_at IS NULL AND date = ?')
            .all(m.id, d) as Array<{ template_id: string; kind: string; override_start: string | null; override_end: string | null }>;
          for (const t of active) {
            const anchor = validYmd(t.start_date);
            if (anchor && d < anchor) continue;
            const cycle = Number(t.cycle_days) > 0 ? Math.floor(Number(t.cycle_days)) : 1;
            if (anchor && (daysBetween(anchor, d) % cycle + cycle) % cycle !== 0) continue;
            let start = clip(t.start_time, 5);
            let end = clip(t.end_time, 5);
            let kind = '';
            for (const ex of dayExceptions) {
              if (ex.template_id !== t.id) continue;
              kind = ex.kind;
              if (ex.kind === 'cancel') break;
              if (ex.kind === 'override') {
                if (validHm(ex.override_start)) start = String(ex.override_start).slice(0, 5);
                if (validHm(ex.override_end)) end = String(ex.override_end).slice(0, 5);
              }
            }
            if (kind === 'cancel') continue;
            const cross = Number(t.cross_day) === 1 || end <= start;
            const time = `${start}-${end}${cross ? '(次日)' : ''}`;
            if (isSelf) add(d, `班次 ${clip(t.name, 16) || '值班'} ${time}${kind === 'swap' ? '（换班）' : ''}`, start, end, cross);
            else add(d, '值班（占用）', start, end, cross);
          }
          // 例外引用了已停用/已删模板：override/swap 仍视为占用
          for (const ex of dayExceptions) {
            if (ex.kind === 'cancel') continue;
            if (active.some((t) => t.id === ex.template_id)) continue;
            const start = validHm(ex.override_start) ? String(ex.override_start).slice(0, 5) : '00:00';
            const end = validHm(ex.override_end) ? String(ex.override_end).slice(0, 5) : '23:59';
            if (isSelf) add(d, `班次例外 ${start}-${end}`, start, end);
            else add(d, '值班（占用）', start, end);
          }
        }
      } catch {
        /* ignore */
      }
    }

    // 家庭共享日历（全家可见，但家人只输出占用块不输出标题）
    if (hasEvents) {
      try {
        const events = db
          .prepare('SELECT title, event_date, repeat_yearly FROM family_events WHERE deleted_at IS NULL')
          .all() as Array<{ title: string; event_date: string; repeat_yearly: number }>;
        for (const d of dates) {
          for (const ev of events) {
            const evDate = validYmd(ev.event_date);
            if (!evDate) continue;
            const match = evDate === d || (Number(ev.repeat_yearly) === 1 && evDate.slice(5) === d.slice(5));
            if (!match) continue;
            if (isSelf) add(d, `日程 ${clip(ev.title, 20) || '全天安排'}（全天）`, '全天', '', true);
            else add(d, '日程占用（全天）', '全天', '', true);
          }
        }
      } catch {
        /* ignore */
      }
    }

    const who = isSelf ? `本人（${m.name}${self ? '' : ''}）` : `家人 ${m.name}`;
    const any = perDate.size > 0;
    if (!any) {
      lines.push(`${who}：该时段无课表/班次/日程记录。`);
      continue;
    }
    lines.push(isSelf ? `${who} 详情：` : `${who} 忙闲（仅时间块，不含标题）：`);
    for (const d of dates) {
      const arr = perDate.get(d);
      if (!arr || arr.length === 0) continue;
      arr.sort();
      lines.push(`  ${d.slice(5)} ${WEEKDAY_CN[isoWeekday(d)]} ${arr.join('；')}`);
    }
    // 家人：没有占用块的日期只概括说明，避免输出过长
    if (!isSelf) {
      const freeDays = dates.filter((d) => !perDate.has(d));
      if (freeDays.length > 0) lines.push(`  空闲（未见占用）：${freeDays.map((d) => d.slice(5)).join('、')}`);
    }
    // 合并跨日/全天已在 arr 中说明
    void blocks;
  }
  lines.push('说明：仅含课表、班次（含例外）与家庭共享日历；不含私人待办/账单等其他安排，不保证完整覆盖。');
  return lines.join('\n');
}

function validHm(v: unknown): boolean {
  return typeof v === 'string' && /^([01]\d|2[0-3]):[0-5]\d$/.test(v);
}

/* ------------------------------------------------------------------------- */
/* 4. query_pantry_and_prices                                                 */
/* ------------------------------------------------------------------------- */

function runQueryPantryAndPrices(db: Db, memberId: string, args: Args, nowMs: number): string {
  const today = beijingToday(nowMs);
  const keyword = clip(args.keyword, 40);
  const expDaysRaw = args.expiring_within_days;
  const expDays =
    typeof expDaysRaw === 'number' && Number.isFinite(expDaysRaw) ? Math.max(0, Math.min(60, Math.floor(expDaysRaw))) : null;
  const lines: string[] = [`【冰箱与价格】今天 ${today}（北京时间）`];

  // --- 冰箱库存（家庭共享） ---
  if (tableExists(db, 'pantry_items')) {
    const params: string[] = [];
    let where = 'deleted_at IS NULL';
    if (keyword) {
      where += " AND name LIKE ? ESCAPE '\\'";
      params.push(`%${escapeLike(keyword)}%`);
    }
    if (expDays !== null) {
      where += ' AND expiry_date IS NOT NULL AND expiry_date <= ?';
      params.push(addDays(today, expDays));
    }
    const items = db
      .prepare(
        `SELECT name, qty, min_qty, category, location, expiry_date FROM pantry_items
          WHERE ${where} ORDER BY (expiry_date IS NULL), expiry_date ASC, name ASC LIMIT 16`,
      )
      .all(...params) as Array<{
      name: string;
      qty: string | number | null;
      min_qty: number | null;
      category: string | null;
      location: string | null;
      expiry_date: string | null;
    }>;
    if (items.length === 0) {
      lines.push(
        expDays !== null
          ? `冰箱库存：没有 ${expDays} 天内到期${keyword ? '且名称含「' + keyword + '」' : ''}的食材。`
          : `冰箱库存：${keyword ? '没有名称含「' + keyword + '」的' : '暂无'}库存记录。`,
      );
    } else {
      lines.push(`冰箱库存（家庭共享，展示 ${items.length} 件${expDays !== null ? `，${expDays} 天内到期/已过期` : ''}）：`);
      for (const it of items) {
        const qty = it.qty == null ? '' : String(it.qty);
        const num = parseFloat(qty);
        const minQty = Number(it.min_qty) || 0;
        let state = '';
        if (it.expiry_date) {
          const diff = daysBetween(today, it.expiry_date);
          if (diff < 0) state = `已过期 ${-diff} 天`;
          else if (diff <= 3) state = `${diff} 天内到期`;
          else state = `到期 ${it.expiry_date}`;
        }
        const low = Number.isFinite(num) && minQty > 0 && num < minQty ? '，库存不足' : '';
        const meta = [it.category, it.location].map((x) => clip(x, 8)).filter(Boolean).join('/');
        lines.push(`· ${clip(it.name, 16)} ${clip(qty, 12)}${meta ? ' ' + meta : ''}${state ? '（' + state + (low ? '，库存不足' : '') + '）' : low ? '（库存不足）' : ''}`);
      }
    }
  } else {
    lines.push('冰箱库存：当前数据库没有 pantry_items 表。');
  }

  // --- 心愿单价格（本人） ---
  if (tableExists(db, 'wishlist_items')) {
    const params: Array<string | number> = [memberId];
    let where = "owner_id = ? AND deleted_at IS NULL AND status = 'watching'";
    if (keyword) {
      where += " AND title LIKE ? ESCAPE '\\'";
      params.push(`%${escapeLike(keyword)}%`);
    }
    const wishes = db
      .prepare(`SELECT title, current_price, target_price, platform FROM wishlist_items WHERE ${where} ORDER BY updated_at DESC LIMIT 10`)
      .all(...params) as Array<{ title: string; current_price: number | null; target_price: number | null; platform: string | null }>;
    if (wishes.length === 0) {
      lines.push(`心愿单价格：${keyword ? '没有名称含「' + keyword + '」的' : '暂无'}关注中的心愿单。`);
    } else {
      lines.push('心愿单价格（本人）：');
      for (const w of wishes) {
        const cur = w.current_price != null ? `${yuan(w.current_price)} 元` : '现价未知';
        const tgt = w.target_price != null ? `目标 ${yuan(w.target_price)} 元` : '未设目标价';
        const hit = w.current_price != null && w.target_price != null && Number(w.current_price) <= Number(w.target_price) ? '（已达目标价）' : '';
        lines.push(`· ${clip(w.title, 24)} 现价 ${cur} / ${tgt}${hit}`);
      }
    }
  }

  // --- 降价提醒（本人私有 price_alerts） ---
  if (tableExists(db, 'price_alerts')) {
    const params: Array<string | number> = [memberId];
    let where = 'owner_id = ?';
    if (keyword) {
      where += " AND title LIKE ? ESCAPE '\\'";
      params.push(`%${escapeLike(keyword)}%`);
    }
    const alerts = db
      .prepare(`SELECT title, price, target_price, created_at FROM price_alerts WHERE ${where} ORDER BY created_at DESC LIMIT 5`)
      .all(...params) as Array<{ title: string; price: number; target_price: number; created_at: string }>;
    if (alerts.length > 0) {
      lines.push('降价提醒（本人）：');
      for (const a of alerts) {
        lines.push(`· ${clip(a.title, 24)} 现价 ${yuan(a.price)} 元 / 目标 ${yuan(a.target_price)} 元（${String(a.created_at ?? '').slice(5, 10)}）`);
      }
    }
  }
  lines.push('说明：库存为全家共享；心愿单与降价提醒仅本人数据。');
  return lines.join('\n');
}

/* ------------------------------------------------------------------------- */
/* 5. query_fixed_costs_and_reconcile                                         */
/* ------------------------------------------------------------------------- */

function monthAddClamped(anchor: string, months: number): string {
  const [y, m, d] = anchor.split('-').map(Number) as [number, number, number];
  const total = y * 12 + (m - 1) + months;
  const ny = Math.floor(total / 12);
  const nm = (total % 12) + 1;
  const lastDay = new Date(Date.UTC(ny, nm, 0)).getUTCDate();
  return `${String(ny).padStart(4, '0')}-${String(nm).padStart(2, '0')}-${String(Math.min(d, lastDay)).padStart(2, '0')}`;
}

function nextOccurrence(anchor: string, cycle: string, fromYmd: string): string | null {
  const a = validYmd(anchor);
  if (!a) return null;
  if (a >= fromYmd) return a;
  if (cycle === 'weekly') {
    const diff = daysBetween(a, fromYmd);
    const steps = Math.ceil(diff / 7);
    return addDays(a, steps * 7);
  }
  const stepMonths = cycle === 'monthly' ? 1 : cycle === 'quarterly' ? 3 : cycle === 'yearly' ? 12 : 0;
  if (stepMonths === 0) return null;
  let cur = a;
  for (let i = 0; i < 600 && cur < fromYmd; i++) cur = monthAddClamped(a, stepMonths * (i + 1));
  return cur >= fromYmd ? cur : null;
}

function parseTs(v: unknown): number {
  if (typeof v !== 'string' || !v.trim()) return NaN;
  const t = v.trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(t)) return Date.parse(`${t}T00:00:00Z`);
  // 无时区后缀的 ISO 按 UTC 解析（与 reconcile 模块口径一致）
  if (/[zZ]|[+-]\d{2}:?\d{2}$/.test(t)) return Date.parse(t);
  return Date.parse(t.replace(' ', 'T') + 'Z');
}

function runFixedCostsAndReconcile(db: Db, memberId: string, args: Args, nowMs: number): string {
  const today = beijingToday(nowMs);
  const days = clampInt(args.days, 1, 90, 14);
  const to = addDays(today, days - 1);
  const lines: string[] = [`【固定支出与对账】今天 ${today}（北京时间）`];

  /* ---- A. 固定支出（未来 days 天） ---- */
  type Due = {
    key: string;
    kind: 'subscription' | 'recurring';
    sourceId: string;
    name: string;
    amountCents: number;
    dueDate: string;
  };
  const dues: Due[] = [];
  let subCount = 0;
  try {
    if (tableExists(db, 'subscriptions')) {
      const subs = db
        .prepare('SELECT id, name, amount, billing_cycle, next_billing_date, is_active FROM subscriptions WHERE deleted_at IS NULL')
        .all() as Array<{ id: string; name: string; amount: number; billing_cycle: string; next_billing_date: string; is_active: number }>;
      for (const s of subs) {
        if (Number(s.is_active) === 0) continue;
        let occ = nextOccurrence(s.next_billing_date, s.billing_cycle, today);
        for (let i = 0; occ && occ <= to && i < 40; i++) {
          dues.push({
            key: `subscription:${s.id}:${occ}`,
            kind: 'subscription',
            sourceId: s.id,
            name: s.name,
            amountCents: Math.round(Number(s.amount) * 100),
            dueDate: occ,
          });
          occ = advanceCycle(occ, s.next_billing_date, s.billing_cycle);
        }
      }
      subCount++;
    } else {
      lines.push('固定支出：当前数据库缺少 subscriptions 表。');
    }
  } catch {
    /* ignore */
  }
  try {
    if (tableExists(db, 'recurring_rules')) {
      const rules = db
        .prepare("SELECT id, name, amount, day_of_month, start_date, end_date FROM recurring_rules WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1 AND type = 'expense'")
        .all(memberId) as Array<{ id: string; name: string; amount: number; day_of_month: number; start_date: string | null; end_date: string | null }>;
      for (const r of rules) {
        // 枚举窗口覆盖的月份
        let [y, m] = today.split('-').map(Number) as [number, number];
        let guard = 0;
        while (guard++ < 24) {
          const monthKey = `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}`;
          const lastDay = new Date(Date.UTC(y, m, 0)).getUTCDate();
          const dom = Math.max(1, Math.min(31, Math.floor(Number(r.day_of_month) || 1)));
          const due = `${monthKey}-${String(Math.min(dom, lastDay)).padStart(2, '0')}`;
          if (due > to) break;
          const startOk = !r.start_date || !validYmd(r.start_date) || due >= String(r.start_date).slice(0, 10);
          const endOk = !r.end_date || !validYmd(r.end_date) || due <= String(r.end_date).slice(0, 10);
          if (due >= today && startOk && endOk) {
            dues.push({
              key: `recurring:${r.id}:${due}`,
              kind: 'recurring',
              sourceId: r.id,
              name: r.name,
              amountCents: Math.round(Number(r.amount) * 100),
              dueDate: due,
            });
          }
          m += 1;
          if (m > 12) {
            m = 1;
            y += 1;
          }
        }
      }
    }
  } catch {
    /* ignore */
  }
  dues.sort((a, b) => a.dueDate.localeCompare(b.dueDate) || a.name.localeCompare(b.name));
  // 调整（跳过/改金额）
  const adj = new Map<string, { skipped: boolean; overrideAmount: number | null }>();
  try {
    if (tableExists(db, 'fixed_cost_adjustments')) {
      const rows = db
        .prepare('SELECT source_kind, source_id, due_date, skipped, override_amount FROM fixed_cost_adjustments WHERE deleted_at IS NULL')
        .all() as Array<{ source_kind: string; source_id: string; due_date: string; skipped: number; override_amount: number | null }>;
      for (const a of rows) {
        adj.set(`${a.source_kind}:${a.source_id}:${String(a.due_date).slice(0, 10)}`, {
          skipped: Number(a.skipped) === 1,
          overrideAmount: a.override_amount != null ? Number(a.override_amount) : null,
        });
      }
    }
  } catch {
    /* ignore */
  }
  // 前后 1 天的实际支出，用于判断是否已扣款
  const charges = new Map<string, Array<{ day: string; cents: number }>>();
  try {
    const txns = db
      .prepare(
        "SELECT amount, date(occurred_at, '+8 hours') AS day FROM transactions WHERE owner_id = ? AND deleted_at IS NULL AND type = 'expense' AND kind <> 'transfer' AND date(occurred_at, '+8 hours') BETWEEN date(?, '-1 day') AND date(?, '+1 day')",
      )
      .all(memberId, today, to) as Array<{ amount: number; day: string }>;
    for (const t of txns) {
      const cents = Math.round(Number(t.amount) * 100);
      const arr = charges.get(String(cents)) ?? [];
      arr.push({ cents, day: String(t.day) });
      charges.set(String(cents), arr);
    }
  } catch {
    /* ignore */
  }
  let expectedSum = 0;
  let expectedCnt = 0;
  let chargedSum = 0;
  let chargedCnt = 0;
  let skippedCnt = 0;
  const dueLines: string[] = [];
  for (const d of dues) {
    const a = adj.get(d.key);
    if (a?.skipped) {
      skippedCnt++;
      dueLines.push(`· ${d.dueDate.slice(5)} ${clip(d.name, 20)} ${yuan(d.amountCents / 100)} 元 已跳过`);
      continue;
    }
    const cents = a?.overrideAmount != null ? Math.round(a.overrideAmount * 100) : d.amountCents;
    const dueMs = Date.parse(`${d.dueDate}T00:00:00Z`);
    const hit = (charges.get(String(cents)) ?? []).some((c) => Math.abs(Date.parse(`${c.day}T00:00:00Z`) - dueMs) <= 86_400_000);
    if (hit) {
      chargedCnt++;
      chargedSum += cents;
      dueLines.push(`· ${d.dueDate.slice(5)} ${clip(d.name, 20)} ${yuan(cents / 100)} 元 已扣款${a?.overrideAmount != null ? '（调整后金额）' : ''}`);
    } else {
      expectedCnt++;
      expectedSum += cents;
      dueLines.push(`· ${d.dueDate.slice(5)} ${clip(d.name, 20)} ${yuan(cents / 100)} 元 待扣${a?.overrideAmount != null ? '（调整后金额）' : ''}`);
    }
  }
  lines.push(
    `固定支出（未来 ${days} 天：${today} ~ ${to}）：共 ${dues.length} 笔；待扣 ${expectedCnt} 笔合计 ${yuan(expectedSum / 100)} 元；已扣款 ${chargedCnt} 笔合计 ${yuan(chargedSum / 100)} 元；已跳过 ${skippedCnt} 笔。${subCount ? '' : '（未读取到订阅表）'}`,
  );
  if (dueLines.length > 0) lines.push(...dueLines.slice(0, 18));
  if (dueLines.length > 18) lines.push(`（其余 ${dueLines.length - 18} 笔省略）`);

  /* ---- B. 对账提示 ---- */
  const pendingEvents: Array<{ title: string; amount: string; kind: string }> = [];
  const linkedTxnIds = new Set<string>();
  try {
    if (tableExists(db, 'payment_events')) {
      const evs = db
        .prepare(
          "SELECT id, kind, merchant, counterparty, note, amount_cents, needs_amount, linked_txn_id FROM payment_events WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('pending','retry','retrying') ORDER BY occurred_at DESC, created_at DESC LIMIT 12",
        )
        .all(memberId) as Array<{
        id: string;
        kind: string;
        merchant: string | null;
        counterparty: string | null;
        note: string | null;
        amount_cents: number | null;
        needs_amount: number | null;
        linked_txn_id: string | null;
      }>;
      for (const e of evs) {
        if (e.linked_txn_id) linkedTxnIds.add(e.linked_txn_id);
        pendingEvents.push({
          title: clip(e.merchant || e.counterparty || e.note || '支付事件', 24),
          amount: Number(e.needs_amount) === 1 || e.amount_cents == null ? '金额待确认' : `${yuan(Number(e.amount_cents) / 100)} 元`,
          kind: clip(e.kind, 12),
        });
      }
    }
  } catch {
    /* ignore */
  }
  const dupLines: string[] = [];
  const pendingBillLines: string[] = [];
  try {
    const txns = db
      .prepare(
        "SELECT id, amount, type, occurred_at, created_at, counterparty, note, kind, confirm_status FROM transactions WHERE owner_id = ? AND deleted_at IS NULL AND occurred_at IS NOT NULL ORDER BY occurred_at ASC, created_at ASC, id ASC LIMIT 800",
      )
      .all(memberId) as Array<{
      id: string;
      amount: number;
      type: string;
      occurred_at: string;
      created_at: string;
      counterparty: string | null;
      note: string | null;
      kind: string | null;
      confirm_status: string | null;
    }>;
    const dupIds = new Set<string>();
    // 规则 A：同收支类型 + 同金额（分）且发生时间相差 ≤10 分钟 → 只标后发生的
    const lastByAmount = new Map<string, { id: string; ts: number }>();
    // 规则 B：同交易对方（非空）+ 同北京日 ≥2 笔 → 标后发生的
    const seenCounterpartyDay = new Map<string, string>();
    for (const t of txns) {
      if (t.kind === 'transfer') continue;
      const ts = parseTs(t.occurred_at);
      if (!Number.isFinite(ts)) continue;
      const cents = Math.round(Number(t.amount) * 100);
      const aKey = `${t.type}:${cents}`;
      const prev = lastByAmount.get(aKey);
      let isDup = false;
      if (prev && Math.abs(ts - prev.ts) <= 10 * 60_000) {
        isDup = true;
        dupLines.push(
          `· ${String(t.occurred_at).slice(5, 16).replace('T', ' ')} ${yuan(cents / 100)} 元 ${clip(t.note || t.counterparty || '同额交易', 18)} 与更早一笔（${String(prev.id).slice(0, 8)}…）时间/金额相同`,
        );
      }
      if (!prev || ts - prev.ts > 10 * 60_000) lastByAmount.set(aKey, { id: t.id, ts });
      const cp = clip(t.counterparty, 60).toLowerCase();
      if (cp) {
        const bjDay = new Date(ts + 8 * 3_600_000).toISOString().slice(0, 10);
        const bKey = `${cp}|${bjDay}`;
        if (seenCounterpartyDay.has(bKey) && !isDup) {
          isDup = true;
          dupLines.push(
            `· ${String(t.occurred_at).slice(5, 16).replace('T', ' ')} ${yuan(cents / 100)} 元 与当日更早的「${clip(t.counterparty, 16)}」交易疑似重复`,
          );
        } else if (!seenCounterpartyDay.has(bKey)) {
          seenCounterpartyDay.set(bKey, t.id);
        }
      }
      if (isDup) dupIds.add(t.id);
    }
    for (const t of txns) {
      if (t.confirm_status !== 'pending') continue;
      if (dupIds.has(t.id) || linkedTxnIds.has(t.id)) continue;
      pendingBillLines.push(
        `· ${String(t.occurred_at).slice(5, 10)} ${t.type === 'income' ? '收入' : '支出'} ${yuan(Number(t.amount))} 元 ${clip(t.note || t.counterparty || '待确认账单', 20)}`,
      );
    }
  } catch {
    /* ignore */
  }
  lines.push(`对账——待确认支付事件 ${pendingEvents.length} 条：`);
  if (pendingEvents.length === 0) lines.push('· 无');
  for (const e of pendingEvents.slice(0, 6)) lines.push(`· ${e.title} ${e.amount}（${e.kind}）`);
  lines.push(`对账——疑似重复交易 ${dupLines.length} 对：`);
  if (dupLines.length === 0) lines.push('· 无');
  lines.push(...dupLines.slice(0, 6));
  lines.push(`对账——待确认账单 ${pendingBillLines.length} 笔：`);
  if (pendingBillLines.length === 0) lines.push('· 无');
  lines.push(...pendingBillLines.slice(0, 6));
  lines.push('说明：仅基于固定支出表与本人账本规则提示，不自动修改任何账目。');
  return lines.join('\n');
}

function advanceCycle(occ: string, anchor: string, cycle: string): string | null {
  if (cycle === 'weekly') return addDays(occ, 7);
  const stepMonths = cycle === 'monthly' ? 1 : cycle === 'quarterly' ? 3 : cycle === 'yearly' ? 12 : 0;
  if (stepMonths === 0) return null;
  // 以原始账单日为锚点做第 n 次月偏移（夹短月月末）
  const [ay, am, ad] = anchor.split('-').map(Number) as [number, number, number];
  const diffMonths = (Number(occ.slice(0, 4)) - ay) * 12 + (Number(occ.slice(5, 7)) - am);
  const nextMonths = (Math.floor(diffMonths / stepMonths) + 1) * stepMonths;
  const total = ay * 12 + (am - 1) + nextMonths;
  const ny = Math.floor(total / 12);
  const nm = (total % 12) + 1;
  const lastDay = new Date(Date.UTC(ny, nm, 0)).getUTCDate();
  return `${String(ny).padStart(4, '0')}-${String(nm).padStart(2, '0')}-${String(Math.min(ad, lastDay)).padStart(2, '0')}`;
}

/* ------------------------------------------------------------------------- */
/* 6. query_todos_and_schedule                                                */
/* ------------------------------------------------------------------------- */

function runQueryTodosAndSchedule(
  db: Db,
  memberId: string,
  args: Args,
  nowMs: number,
): { text: string; data: StructuredReadToolData } {
  const today = beijingToday(nowMs);
  const status = typeof args.status === 'string' && ['pending', 'completed', 'overdue', 'all'].includes(args.status)
    ? args.status
    : 'pending';
  const fromArg = validYmd(args.date_from);
  const toArg = validYmd(args.date_to);
  const keyword = clip(args.keyword, 40);
  const offset = clampInt(args.offset, 0, 200, 0);
  const limit = clampInt(args.limit, 1, 50, 15);

  let where = `(owner_id = ? OR owner_id IS NULL) AND deleted_at IS NULL`;
  const params: Array<string | number> = [memberId];
  if (status === 'pending') {
    where += ` AND is_completed = 0`;
  } else if (status === 'completed') {
    where += ` AND is_completed = 1`;
  } else if (status === 'overdue') {
    where += ` AND is_completed = 0 AND due_date IS NOT NULL AND due_date < ?`;
    params.push(today);
  }
  if (fromArg) {
    where += ` AND due_date IS NOT NULL AND due_date >= ?`;
    params.push(fromArg);
  }
  if (toArg) {
    where += ` AND due_date IS NOT NULL AND due_date <= ?`;
    params.push(toArg);
  }
  if (keyword) {
    where += ` AND title LIKE ? ESCAPE '\\'`;
    params.push(`%${escapeLike(keyword)}%`);
  }

  const allRows = tableExists(db, 'todos')
    ? (db
        .prepare(
          `SELECT id, title, due_date, is_completed, owner_id FROM todos WHERE ${where}
            ORDER BY CASE WHEN due_date IS NULL THEN 1 ELSE 0 END, due_date ASC, updated_at DESC`,
        )
        .all(...params) as Array<{ id: string; title: string; due_date: string | null; is_completed: number; owner_id: string | null }>)
    : [];

  let overdueCount = 0;
  let pendingCount = 0;
  let completedCount = 0;
  for (const r of allRows) {
    if (r.is_completed) completedCount += 1;
    else {
      pendingCount += 1;
      if (r.due_date && r.due_date < today) overdueCount += 1;
    }
  }
  const page = allRows.slice(offset, offset + limit);
  const hasMore = offset + page.length < allRows.length;
  const data: StructuredReadToolData = {
    scope: `待办查询（状态=${status}，基准日=${today}${fromArg ? `，起始=${fromArg}` : ''}${toArg ? `，截止=${toArg}` : ''}）`,
    unit: '条',
    timezone: 'Asia/Shanghai',
    totals: {
      total_count: allRows.length,
      pending_count: pendingCount,
      overdue_count: overdueCount,
      completed_count: completedCount,
    },
    matched_count: allRows.length,
    items: page.map((r) => ({
      id: r.id,
      title: sanitizeFreeTextForAi(clip(r.title, 60)),
      due_date: r.due_date,
      is_completed: Boolean(r.is_completed),
      is_overdue: !r.is_completed && Boolean(r.due_date && r.due_date < today),
    })),
    source_ids: page.map((r) => ({ entity_type: 'todos', entity_id: r.id })),
    pagination: { offset, limit, has_more: hasMore },
  };
  const lines = [
    `【待办查询】共匹配 ${allRows.length} 条（未完成 ${pendingCount} 条，其中已逾期 ${overdueCount} 条；已完成 ${completedCount} 条）。`,
  ];
  if (page.length === 0) lines.push('该条件下没有符合的待办记录。');
  for (const r of page) {
    const tag = r.is_completed ? '已完成' : r.due_date && r.due_date < today ? '已逾期' : '待办';
    lines.push(`· [${tag}] ${sanitizeFreeTextForAi(clip(r.title, 50))}${r.due_date ? `（截止 ${r.due_date}）` : ''} [id:${r.id}]`);
  }
  return { text: lines.join('\n'), data };
}

/* ------------------------------------------------------------------------- */
/* 7. query_packages（不返回取件码/取件凭证，遵守 §7）                         */
/* ------------------------------------------------------------------------- */

function runQueryPackages(
  db: Db,
  memberId: string,
  args: Args,
): { text: string; data: StructuredReadToolData } {
  const status = typeof args.status === 'string' && ['pending_pickup', 'in_transit', 'delivered', 'all'].includes(args.status)
    ? args.status
    : 'all';
  const keyword = clip(args.keyword, 40);
  const limit = clampInt(args.limit, 1, 30, 15);
  if (!tableExists(db, 'packages')) {
    return {
      text: '【快递查询】暂无快递表数据。',
      data: { scope: '快递查询', unit: '件', timezone: 'Asia/Shanghai', totals: { total_count: 0 }, matched_count: 0, items: [], source_ids: [], pagination: { offset: 0, limit, has_more: false } },
    };
  }
  let where = `(owner_id = ? OR owner_id IS NULL) AND deleted_at IS NULL`;
  const params: Array<string | number> = [memberId];
  if (status !== 'all') {
    where += ` AND status = ?`;
    params.push(status);
  }
  if (keyword) {
    const like = `%${escapeLike(keyword)}%`;
    where += ` AND (IFNULL(title,'') LIKE ? ESCAPE '\\' OR IFNULL(carrier,'') LIKE ? ESCAPE '\\')`;
    params.push(like, like);
  }
  const rows = db
    .prepare(`SELECT id, title, carrier, tracking_no, status, updated_at FROM packages WHERE ${where} ORDER BY updated_at DESC`)
    .all(...params) as Array<{ id: string; title: string | null; carrier: string | null; tracking_no: string | null; status: string | null; updated_at: string }>;
  const page = rows.slice(0, limit);
  const data: StructuredReadToolData = {
    scope: `快递包裹查询（状态=${status}，已隐藏取件凭证）`,
    unit: '件',
    timezone: 'Asia/Shanghai',
    totals: {
      total_count: rows.length,
      pending_pickup_count: rows.filter((r) => r.status === 'pending_pickup').length,
      in_transit_count: rows.filter((r) => r.status === 'in_transit').length,
    },
    matched_count: rows.length,
    items: page.map((r) => ({
      id: r.id,
      title: sanitizeFreeTextForAi(clip(r.title || '未命名包裹', 40)),
      carrier: clip(r.carrier || '未知快递', 16),
      tracking_no: r.tracking_no ? `****${String(r.tracking_no).slice(-4)}` : null,
      status: r.status ?? 'unknown',
    })),
    source_ids: page.map((r) => ({ entity_type: 'packages', entity_id: r.id })),
    pagination: { offset: 0, limit, has_more: rows.length > page.length },
  };
  const lines = [`【快递查询】共匹配 ${rows.length} 件包裹（取件凭证已按隐私规则隐藏，请在快递页查看）：`];
  for (const r of page) {
    lines.push(`· [${r.status ?? '未知'}] ${clip(r.carrier || '快递', 12)} ${sanitizeFreeTextForAi(clip(r.title || '包裹', 36))} [id:${r.id}]`);
  }
  if (page.length === 0) lines.push('· 暂无符合条件的包裹。');
  return { text: lines.join('\n'), data };
}

/* ------------------------------------------------------------------------- */
/* 8. query_trips（按 tripVisibilityWhere 强制校验可见性）                     */
/* ------------------------------------------------------------------------- */

function runQueryTrips(
  db: Db,
  memberId: string,
  args: Args,
): { text: string; data: StructuredReadToolData } {
  const fromArg = validYmd(args.date_from);
  const toArg = validYmd(args.date_to);
  const keyword = clip(args.keyword, 40);
  const limit = clampInt(args.limit, 1, 30, 15);
  if (!tableExists(db, 'trips')) {
    return {
      text: '【行程查询】暂无行程表数据。',
      data: { scope: '行程查询', unit: '条', timezone: 'Asia/Shanghai', totals: { total_count: 0 }, matched_count: 0, items: [], source_ids: [], pagination: { offset: 0, limit, has_more: false } },
    };
  }
  const vis = tripVisibilityWhere(memberId);
  let where = `deleted_at IS NULL AND (${vis.sql})`;
  const params: Array<string | number> = [...vis.params];
  if (fromArg) {
    where += ` AND start_date >= ?`;
    params.push(fromArg);
  }
  if (toArg) {
    where += ` AND start_date <= ?`;
    params.push(toArg);
  }
  if (keyword) {
    const like = `%${escapeLike(keyword)}%`;
    where += ` AND (IFNULL(city_name,'') LIKE ? ESCAPE '\\' OR IFNULL(notes,'') LIKE ? ESCAPE '\\')`;
    params.push(like, like);
  }
  const rows = db
    .prepare(`SELECT id, city_name, start_date, end_date, notes, visibility FROM trips WHERE ${where} ORDER BY start_date DESC`)
    .all(...params) as Array<{ id: string; city_name: string; start_date: string; end_date: string | null; notes: string | null; visibility: string | null }>;
  const page = rows.slice(0, limit);
  const data: StructuredReadToolData = {
    scope: '行程查询（本人及家庭共享行程）',
    unit: '条',
    timezone: 'Asia/Shanghai',
    totals: { total_count: rows.length },
    matched_count: rows.length,
    items: page.map((r) => ({
      id: r.id,
      city_name: clip(r.city_name, 30),
      start_date: r.start_date,
      end_date: r.end_date,
      notes: sanitizeFreeTextForAi(clip(r.notes, 60)),
      visibility: r.visibility ?? 'family',
    })),
    source_ids: page.map((r) => ({ entity_type: 'trips', entity_id: r.id })),
    pagination: { offset: 0, limit, has_more: rows.length > page.length },
  };
  const lines = [`【行程查询】共匹配 ${rows.length} 条行程：`];
  for (const r of page) {
    lines.push(`· ${r.start_date}${r.end_date ? `~${r.end_date}` : ''} ${clip(r.city_name, 20)} [id:${r.id}]`);
  }
  if (page.length === 0) lines.push('· 暂无符合条件的行程记录。');
  return { text: lines.join('\n'), data };
}

/**
 * §5.2 打开引用时按当前成员权限重新校验并读取记录；若已删除或共享已撤回，返回 allowed=false 并隐藏详情。
 */
export function verifyAndFetchSource(
  db: Db,
  memberId: string,
  entityType: string,
  entityId: string,
): { allowed: boolean; record?: Record<string, unknown>; reason?: string } {
  if (!memberId || !entityId) return { allowed: false, reason: 'invalid_params' };
  const t = String(entityType ?? '').trim();
  if (t === 'transactions') {
    const row = db
      .prepare(
        `SELECT id, owner_id, is_shared, type, amount, category, occurred_at, note, counterparty, confirm_status
           FROM transactions WHERE id = ? AND deleted_at IS NULL`,
      )
      .get(entityId) as { id: string; owner_id: string; is_shared: number; [k: string]: unknown } | undefined;
    if (!row) return { allowed: false, reason: 'not_found' };
    if (row.owner_id !== memberId && Number(row.is_shared) !== 1) return { allowed: false, reason: 'permission_revoked' };
    return { allowed: true, record: { ...row, note: sanitizeFreeTextForAi(String(row.note ?? '')) } };
  }
  if (t === 'todos') {
    const row = db
      .prepare(`SELECT id, owner_id, title, due_date, is_completed FROM todos WHERE id = ? AND deleted_at IS NULL`)
      .get(entityId) as { id: string; owner_id: string | null; [k: string]: unknown } | undefined;
    if (!row) return { allowed: false, reason: 'not_found' };
    if (row.owner_id !== null && row.owner_id !== memberId) return { allowed: false, reason: 'permission_revoked' };
    return { allowed: true, record: row };
  }
  if (t === 'trips') {
    const vis = tripVisibilityWhere(memberId);
    const row = db
      .prepare(`SELECT id, city_name, start_date, end_date, visibility FROM trips WHERE id = ? AND deleted_at IS NULL AND (${vis.sql})`)
      .get(entityId, ...vis.params) as Record<string, unknown> | undefined;
    if (!row) return { allowed: false, reason: 'permission_revoked' };
    return { allowed: true, record: row };
  }
  if (t === 'packages') {
    const row = db
      .prepare(`SELECT id, owner_id, title, carrier, status FROM packages WHERE id = ? AND deleted_at IS NULL`)
      .get(entityId) as { id: string; owner_id: string | null; [k: string]: unknown } | undefined;
    if (!row) return { allowed: false, reason: 'not_found' };
    if (row.owner_id !== null && row.owner_id !== memberId) return { allowed: false, reason: 'permission_revoked' };
    return { allowed: true, record: row };
  }
  if (t === 'pantry_items') {
    const row = db
      .prepare(`SELECT id, name, qty, category, expiry_date, location FROM pantry_items WHERE id = ? AND deleted_at IS NULL`)
      .get(entityId) as Record<string, unknown> | undefined;
    if (!row) return { allowed: false, reason: 'not_found' };
    return { allowed: true, record: row };
  }
  return { allowed: false, reason: 'unsupported_entity_type' };
}

/**
 * §5.2 若模型叙述中的关键金额与程序计算值冲突，回退到确定性程序模板。
 */
export function reconcileNarrativeWithProgramValues(
  narrative: string,
  programData: StructuredReadToolData | undefined,
): { text: string; fellBackToTemplate: boolean } {
  if (!programData || typeof programData.totals.net_expense_yuan !== 'number') {
    return { text: narrative, fellBackToTemplate: false };
  }
  const expectedNet = programData.totals.net_expense_yuan;
  const expectedStr = expectedNet.toFixed(2);
  const expectedIntStr = Number.isInteger(expectedNet) ? String(expectedNet) : expectedStr;
  // 提取叙述中出现的“净支出/花了/共/合计 X 元”金额进行核对
  const m = /(?:净支出|合计|共花了|花了|总共)\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)\s*元/.exec(narrative);
  if (m) {
    const mentioned = Number(m[1]);
    if (Number.isFinite(mentioned) && Math.abs(mentioned - expectedNet) > 0.01) {
      const exp = Number(programData.totals.expense_yuan ?? 0).toFixed(2);
      const expCnt = Number(programData.totals.expense_count ?? 0);
      const ref = Number(programData.totals.refund_yuan ?? 0).toFixed(2);
      const refCnt = Number(programData.totals.refund_count ?? 0);
      return {
        text: `按程序精确统计（${programData.scope}）：净支出 ${expectedIntStr} 元（含 ${expCnt} 笔支出共 ${exp} 元，扣除 ${refCnt} 笔已确认退款共 ${ref} 元）。`,
        fellBackToTemplate: true,
      };
    }
  }
  return { text: narrative, fellBackToTemplate: false };
}

/* ------------------------------------------------------------------------- */
/* 执行入口 + 阶段文案                                                         */
/* ------------------------------------------------------------------------- */

/**
 * 执行一个只读工具。永不抛异常：出错时返回 `{ok:false, content:'工具执行失败…'}`，由 ReAct 循环告诉模型。
 */
export function executeReadTool(
  name: string,
  rawArgs: unknown,
  ctx: { memberId: string; nowMs: number; db?: Db },
): ReadToolResult {
  const tool = isReadToolName(name) ? name : null;
  if (!tool) return { ok: false, content: `未知的只读工具：${String(name).slice(0, 40)}。`, tool: 'query_transactions' };
  if (typeof ctx?.memberId !== 'string' || ctx.memberId.trim() === '') {
    return { ok: false, tool, content: '无法确定当前登录成员，已拒绝读取。' };
  }
  const parsed = parseToolArgs(rawArgs);
  if (!parsed.ok) return { ok: false, tool, content: parsed.error };
  // 忽略模型自行传入的任何身份参数（memberId/owner_id/member_ids 仅对 freebusy 作成员过滤白名单，且只限现有家人）
  const args = { ...parsed.args };
  delete args.memberId;
  delete args.owner_id;
  delete args.member_id;
  let db: Db;
  try {
    db = ctx.db ?? getDb();
  } catch {
    return { ok: false, tool, content: '读取本地数据失败：数据库不可用。' };
  }
  try {
    let text = '';
    let data: StructuredReadToolData | undefined;
    switch (tool) {
      case 'query_transactions': {
        const res = runQueryTransactions(db, ctx.memberId, args, ctx.nowMs);
        text = res.text;
        data = res.data;
        break;
      }
      case 'search_life_records':
        text = runSearchLifeRecords(db, ctx.memberId, args);
        break;
      case 'check_family_freebusy':
        text = runCheckFamilyFreebusy(db, ctx.memberId, args, ctx.nowMs);
        break;
      case 'query_pantry_and_prices':
        text = runQueryPantryAndPrices(db, ctx.memberId, args, ctx.nowMs);
        break;
      case 'query_fixed_costs_and_reconcile':
        text = runFixedCostsAndReconcile(db, ctx.memberId, args, ctx.nowMs);
        break;
      case 'query_todos_and_schedule': {
        const res = runQueryTodosAndSchedule(db, ctx.memberId, args, ctx.nowMs);
        text = res.text;
        data = res.data;
        break;
      }
      case 'query_packages': {
        const res = runQueryPackages(db, ctx.memberId, args);
        text = res.text;
        data = res.data;
        break;
      }
      case 'query_trips': {
        const res = runQueryTrips(db, ctx.memberId, args);
        text = res.text;
        data = res.data;
        break;
      }
      default:
        text = '未知的只读工具。';
    }
    return { ok: true, tool, content: capReadToolOutput(text), ...(data ? { data } : {}) };
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    return { ok: false, tool, content: `工具执行失败（${msg.slice(0, 120)}），没有可用结果。` };
  }
}

/** 工具调用前展示给用户的中文进度文案（配合 SSE status/stage 事件） */
export function describeReadToolCall(name: string, rawArgs: unknown): { stage: string; tool: string; message: string } {
  const tool = isReadToolName(name) ? name : null;
  if (!tool) return { stage: 'tool_call', tool: String(name).slice(0, 40), message: '正在调用工具…' };
  const parsed = parseToolArgs(rawArgs);
  const args: Args = parsed.ok ? parsed.args : {};
  switch (tool) {
    case 'query_transactions': {
      const from = validYmd(args.date_from);
      const to = validYmd(args.date_to);
      const cat = clip(args.category, 12);
      const kw = clip(args.keyword, 14);
      let range = '近 30 天';
      if (from && to) range = `${from} 至 ${to} 的`;
      else if (from) range = `自 ${from} 起至今天的`;
      else if (to) range = `截至 ${to} 近 30 天的`;
      return {
        stage: READ_TOOL_STAGES[tool],
        tool,
        message: `正在查询${cat ? '「' + cat + '」' : ''}${kw ? '含「' + kw + '」的' : ''}${range}账单…`,
      };
    }
    case 'search_life_records':
      return { stage: READ_TOOL_STAGES[tool], tool, message: `正在检索生活记录「${clip(args.query, 16) || '…'}」…` };
    case 'check_family_freebusy': {
      const a = validYmd(args.date_from) ?? '';
      const b = validYmd(args.date_to) ?? '';
      return { stage: READ_TOOL_STAGES[tool], tool, message: `正在查询 ${a || '…'} 至 ${b || '…'} 的家庭忙闲…` };
    }
    case 'query_pantry_and_prices':
      return {
        stage: READ_TOOL_STAGES[tool],
        tool,
        message: `正在查询冰箱库存${clip(args.keyword, 12) ? '「' + clip(args.keyword, 12) + '」' : ''}与心愿单价格…`,
      };
    case 'query_fixed_costs_and_reconcile':
      return { stage: READ_TOOL_STAGES[tool], tool, message: '正在核对固定支出与账目对账…' };
    case 'query_todos_and_schedule':
      return { stage: READ_TOOL_STAGES[tool], tool, message: '正在查询待办与日程…' };
    case 'query_packages':
      return { stage: READ_TOOL_STAGES[tool], tool, message: '正在查询快递包裹状态…' };
    case 'query_trips':
      return { stage: READ_TOOL_STAGES[tool], tool, message: '正在查询行程记录…' };
    default:
      return { stage: 'tool_call', tool, message: '正在调用工具…' };
  }
}
