/**
 * LifeOS 2.7.x · 未来 30 天资金日历与「已付 / 跳过」确认（D 批）
 *
 * 设计（对齐 docs/01-当前方案/LifeOS-优化总方案-合并版.md §3.3、§6.1、§7 T1/T7）：
 *  - 只读聚合既有事实表，不复制账本： subscriptions（家庭共享订阅）、recurring_rules（本人周期规则：
 *    支出 → 固定费用，收入 → 预计发薪/收入）、loans（本人贷款月供）、reimbursements（本人待收报销）。
 *    信用卡/花呗类「支出」周期规则（名称或分类含信用卡/还卡/花呗/白条等）单列为 credit_card 债务到期，
 *    不再计为消费支出——实际还款流水（kind='transfer'）在净支出口径中永远排除。
 *  - 发生项键：`<kind>:<source_id>:<YYYY-MM-DD>`；同一规则在同一具体日期只产生一期（Map 去重）。
 *  - 窗口 [from, from+days) 左闭右开，from 默认北京时间今天，days 默认 30（1..366）。
 *    默认 filter=pending 只返回待处理项（已确认、已跳过均不返回）；filter=all 返回全部。
 *  - 状态与确认/跳过/解除关联写入本模块自有表（不改 transactions / subscriptions / recurring_rules 的默认值）：
 *      finance_calendar_occurrences  (scope_owner_id, occurrence_key) 主键；version 每次真实变更 +1（不归零）
 *      finance_calendar_links        每个 transaction 全表唯一，一笔流水只能关联一个发生项
 *      finance_calendar_requests     (owner_id, idempotency_key) 幂等重放
 *    scope_owner_id='' 表示家庭共享来源（订阅），其余为成员 id（私有来源，仅本人可见可写）。
 *  - 订阅/固定费用/信用卡规则的「跳过」同时镜像到 fixed_cost_adjustments（兼容 v1.7 /api/fixed-costs/upcoming），
 *    只改 skipped，不覆盖 override_amount；行状态仍以本模块 occurrences 为准。
 *  - 「已付」确认：可显式传 txn_id/txn_ids 关联既有流水；不传时自动在同一周期（到期日 ±5 天，同成员、同金额、
 *    类型兼容、未被其他发生项关联）内找候选——恰好一笔才自动关联，多于一笔返回 409 ambiguous_match + candidates，
 *    不自动合并；没有候选则默认「仅标已处理」（links 为空，不写任何假交易）。mode='handled' 可强制仅标已处理。
 *  - 重复点击：已确认且未指定新的流水集合 → 原样返回 replayed=true（version 不变、不新增链接/流水）。
 *    携带 expected_version 且与当前 version 不符 → 409 version_conflict。
 *  - /unmatch 仅解除关联并把该期恢复为 pending，原交易行（金额、删除标记、confirm_status）完全不动。
 *  - 净支出汇总（GET /api/finance-calendar/summary）：仅本人、已确认（confirm_status='confirmed'）交易：
 *      净支出 = 已确认支出 − 已确认退款；转账/内部划转（含信用卡还款 kind='transfer'）不计支出也不抵退款；
 *      pending 交易单列，不进净支出；收入单独汇总（发薪确认到账才计收入，发生项本身从不入账）。
 *      退款口径与 lib/ai-reports.ts 月报一致：kind='refund' 或（income 且 category/note 含「退款」）。
 *  - 多币种：保留原币 amount_cents。交易表若已有 currency / fx_rate_to_cny（或 fx_rate）列则按币种分桶，
 *    非 CNY 且无汇率 → missing_fx，不并入 CNY 合计；发生项确认可传 currency / fx_rate_to_cny，
 *    缺汇率时 fx_status='missing'、amount_cny_cents=null。默认 schema 无币种列时均视为 CNY。
 */
import { createHash } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError, validDay } from './sync.js';
import { addDaysYmd, shanghaiDayRangeUtc, shanghaiYmd } from './period.js';

type Db = Database.Database;

/* -------------------------------------------------------------------------- */
/* 常量与类型                                                                  */
/* -------------------------------------------------------------------------- */

const DAY_MS = 86_400_000;
export const FINANCE_CALENDAR_DEFAULT_DAYS = 30;
export const FINANCE_CALENDAR_MAX_DAYS = 366;
export const FINANCE_CALENDAR_KINDS = [
  'subscription',
  'recurring',
  'income',
  'credit_card',
  'loan',
  'reimbursement',
] as const;
export type FinanceCalendarKind = (typeof FINANCE_CALENDAR_KINDS)[number];

/** 家庭共享来源（订阅）的 scope_owner_id。 */
const SHARED_SCOPE = '';
/** 自动匹配候选的日期窗口（到期日 ±N 个北京时间自然日）。 */
const CANDIDATE_WINDOW_DAYS = 5;
const MAX_TXN_IDS = 20;
const MAX_PENDING_ITEMS = 200;
const MAX_DAY_MS = 366 * DAY_MS;

const KIND_ORDER: Record<FinanceCalendarKind, number> = {
  subscription: 0,
  recurring: 1,
  credit_card: 2,
  loan: 3,
  income: 4,
  reimbursement: 5,
};

export type FinanceCalendarStatus = 'pending' | 'confirmed' | 'skipped';
export type FinanceCalendarFilter = 'pending' | 'all' | 'confirmed' | 'skipped';
export type AmountSemantics = 'expected_charge' | 'expected_income' | 'loan_due' | 'card_due' | 'receivable';
export type FxStatus = 'not_needed' | 'resolved' | 'missing';
export type LinkMode = 'auto' | 'handled' | 'link';

export type MatchCandidate = {
  txn_id: string;
  amount_cents: number;
  currency: string;
  confirm_status: string;
  occurred_at: string;
  date: string;
  type: string;
  kind: string;
  category: string;
  note: string;
  counterparty: string;
  merchant: string;
  score: number;
  reasons: string[];
};

export type FinanceCalendarOccurrence = {
  key: string;
  kind: FinanceCalendarKind;
  source_id: string;
  title: string;
  occurrence_date: string;
  /** 原币金额（分）：确认后为该期确认金额，否则为生效金额（调整覆盖 ?? 来源默认）。 */
  amount_cents: number;
  base_amount_cents: number;
  override_amount_cents: number | null;
  currency: string;
  fx_rate_to_cny: number | null;
  fx_status: FxStatus;
  amount_cny_cents: number | null;
  direction: 'in' | 'out';
  amount_semantics: AmountSemantics;
  /** 是否属于消费支出（订阅/固定费用 true；贷款/信用卡到期、预计收入、应收报销 false）。 */
  expense_candidate: boolean;
  shared: boolean;
  status: FinanceCalendarStatus;
  pending: boolean;
  overdue: boolean;
  skipped: boolean;
  confirmed: boolean;
  version: number;
  adjustment_version: number;
  confirmed_at: string | null;
  updated_at: string | null;
  note: string | null;
  category: string | null;
  counterparty: string | null;
  remind_days_before: number | null;
  auto_renew: boolean | null;
  billing_cycle: string | null;
  has_link: boolean;
  /** 仅确认人本人可见；其他成员（仅共享订阅可能出现）恒为空数组且 links_visible=false。 */
  links: Array<{ txn_id: string; linked_at: string }>;
  links_visible: boolean;
  meta: Record<string, unknown>;
  candidates?: MatchCandidate[];
};

export type CalendarSummary = {
  total: number;
  pending: number;
  confirmed: number;
  skipped: number;
  pending_out_cents: number;
  pending_in_cents: number;
  confirmed_out_cents: number;
  confirmed_in_cents: number;
  missing_fx_count: number;
  by_kind: Array<{
    kind: FinanceCalendarKind;
    total: number;
    pending: number;
    confirmed: number;
    skipped: number;
    pending_out_cents: number;
    pending_in_cents: number;
  }>;
};

export type FinanceCalendarView = {
  from: string;
  to: string;
  days: number;
  timezone: 'Asia/Shanghai';
  filter: FinanceCalendarFilter;
  today: string;
  generated_at: string;
  items: FinanceCalendarOccurrence[];
  summary: CalendarSummary;
  /** 没有到期日的待收报销（不伪造日期，单独列出，不进入 items）。 */
  undated_receivables: Array<{
    id: string;
    title: string;
    counterparty: string | null;
    remaining_cents: number;
    expected_amount_cents: number;
    settled_amount_cents: number;
    status: string;
  }>;
};

export type CurrencyBucket = {
  currency: string;
  fx_rate_to_cny: number | null;
  missing_fx: boolean;
  /** 原币分。 */
  expense_cents: number;
  refund_cents: number;
  net_expense_cents: number;
  income_cents: number;
  expense_count: number;
  refund_count: number;
  income_count: number;
  pending: {
    count: number;
    expense_cents: number;
    refund_cents: number;
    income_cents: number;
    net_expense_cents: number;
    transfer_count: number;
    transfer_cents: number;
  };
};

export type PendingTxnView = {
  id: string;
  amount_cents: number;
  currency: string;
  fx_status: FxStatus;
  amount_cny_cents: number | null;
  type: string;
  kind: string;
  category: string;
  note: string;
  counterparty: string;
  occurred_at: string;
  date: string;
  confirm_status: 'pending';
};

export type FinanceSummaryView = {
  from: string;
  to: string;
  days: number;
  timezone: 'Asia/Shanghai';
  generated_at: string;
  currency: 'CNY';
  /** 已确认本人交易的 CNY 净支出口径（缺失汇率的非 CNY 交易不计入）。 */
  totals: {
    expense_cents: number;
    refund_cents: number;
    net_expense_cents: number;
    income_cents: number;
    expense_count: number;
    refund_count: number;
    income_count: number;
    excluded_transfer_count: number;
  };
  /** 已确认的转账/内部划转（含信用卡还款）：只影响现金流，不计支出。 */
  transfers: { count: number; out_cents: number; in_cents: number };
  /** 待核对交易（不进 totals，单列）。 */
  pending: {
    count: number;
    expense_cents: number;
    refund_cents: number;
    income_cents: number;
    net_expense_cents: number;
    transfer_count: number;
    transfer_cents: number;
  };
  pending_items: PendingTxnView[];
  pending_items_total: number;
  pending_items_truncated: boolean;
  by_currency: CurrencyBucket[];
  missing_fx: CurrencyBucket[];
  /** 未来日历口径（预计项，不进入 above 的实际收支）。 */
  planned: {
    pending_count: number;
    pending_out_cents: number;
    pending_in_cents: number;
    confirmed_count: number;
    confirmed_out_cents: number;
    confirmed_in_cents: number;
    skipped_count: number;
    missing_fx_count: number;
  };
};

export type OccurrenceActionResult = {
  ok: true;
  replayed: boolean;
  occurrence: FinanceCalendarOccurrence;
  linked_txn_ids?: string[];
  unlinked_txn_ids?: string[];
  mode?: 'linked' | 'handled';
  warnings?: string[];
};

/* -------------------------------------------------------------------------- */
/* Schema                                                                      */
/* -------------------------------------------------------------------------- */

const ensuredDbs = new WeakSet<object>();

export function ensureFinanceCalendarSchema(db: Db): void {
  if (ensuredDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS finance_calendar_occurrences (
      scope_owner_id  TEXT NOT NULL,                -- '' = 家庭共享来源（订阅），否则为成员 id
      occurrence_key  TEXT NOT NULL,                -- <kind>:<source_id>:<YYYY-MM-DD>
      owner_id        TEXT NOT NULL,                -- 最近一次操作的成员（共享订阅时即确认人）
      kind            TEXT NOT NULL,
      source_id       TEXT NOT NULL,
      occurrence_date TEXT NOT NULL,                -- YYYY-MM-DD
      status          TEXT NOT NULL CHECK (status IN ('pending','confirmed','skipped')),
      amount_cents    INTEGER,                      -- 确认时的生效金额（原币分）
      currency        TEXT NOT NULL DEFAULT 'CNY',
      fx_rate_to_cny  REAL,
      note            TEXT,
      version         INTEGER NOT NULL DEFAULT 1,   -- 乐观锁：每次真实变更 +1，不归零
      created_at      TEXT NOT NULL,
      updated_at      TEXT NOT NULL,
      PRIMARY KEY (scope_owner_id, occurrence_key)
    );
    CREATE INDEX IF NOT EXISTS ix_fin_cal_occ_owner ON finance_calendar_occurrences(owner_id, occurrence_date);
    CREATE INDEX IF NOT EXISTS ix_fin_cal_occ_date ON finance_calendar_occurrences(occurrence_date);

    CREATE TABLE IF NOT EXISTS finance_calendar_links (
      scope_owner_id  TEXT NOT NULL,
      occurrence_key  TEXT NOT NULL,
      txn_id          TEXT NOT NULL,
      member_id       TEXT NOT NULL,
      created_at      TEXT NOT NULL,
      PRIMARY KEY (scope_owner_id, occurrence_key, txn_id)
    );
    -- 一笔流水全表只能被一个发生项关联（解除关联时删除该行后可复用）。
    CREATE UNIQUE INDEX IF NOT EXISTS ux_fin_cal_links_txn ON finance_calendar_links(txn_id);
    CREATE INDEX IF NOT EXISTS ix_fin_cal_links_member ON finance_calendar_links(member_id);

    CREATE TABLE IF NOT EXISTS finance_calendar_requests (
      owner_id        TEXT NOT NULL,
      idempotency_key TEXT NOT NULL,
      fingerprint     TEXT NOT NULL,
      response_json   TEXT NOT NULL,
      created_at      TEXT NOT NULL,
      PRIMARY KEY (owner_id, idempotency_key)
    );
  `);
  ensuredDbs.add(db);
}

/* -------------------------------------------------------------------------- */
/* 基础工具                                                                    */
/* -------------------------------------------------------------------------- */

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}
function ymdUtcMs(ymd: string): number {
  const y = Number(ymd.slice(0, 4));
  const m = Number(ymd.slice(5, 7));
  const d = Number(ymd.slice(8, 10));
  return Date.UTC(y, m - 1, d);
}
function dayDiff(a: string, b: string): number {
  return Math.round((ymdUtcMs(a) - ymdUtcMs(b)) / DAY_MS);
}
function daysInMonth(y: number, m: number): number {
  return new Date(Date.UTC(y, m, 0)).getUTCDate();
}
/** 锚点 + N 个月（短月夹到月末；每期都从锚点计算，保持锚点日）。 */
function addMonthsClamped(anchor: string, months: number): string {
  const y0 = Number(anchor.slice(0, 4));
  const m0 = Number(anchor.slice(5, 7));
  const d0 = Number(anchor.slice(8, 10));
  const total = y0 * 12 + (m0 - 1) + months;
  const y = Math.floor(total / 12);
  const m = total - y * 12 + 1;
  const d = Math.min(d0, daysInMonth(y, m));
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

function toCentsOrNull(value: unknown): number | null {
  const n = Number(value);
  if (!Number.isFinite(n)) return null;
  return Math.round(n * 100);
}
function normalizeCurrency(raw: unknown): string {
  const s = typeof raw === 'string' ? raw.trim().toUpperCase() : '';
  return /^[A-Z]{3}$/.test(s) ? s : 'CNY';
}
function resolveFxRate(currency: string, raw: unknown): number | null {
  if (currency === 'CNY') return null;
  const n = Number(raw);
  return Number.isFinite(n) && n > 0 ? n : null;
}
function fxStatusOf(currency: string, rate: number | null): FxStatus {
  if (currency === 'CNY') return 'not_needed';
  return rate !== null && rate > 0 ? 'resolved' : 'missing';
}
function toCnyCents(cents: number, currency: string, rate: number | null): number | null {
  if (currency === 'CNY') return cents;
  if (rate === null || !(rate > 0)) return null;
  return Math.round(cents * rate);
}
function tableColumns(db: Db, table: string): Set<string> {
  try {
    const rows = db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
    return new Set(rows.map((r) => r.name));
  } catch {
    return new Set();
  }
}
function optionalColumn(columns: Set<string>, name: string): string {
  return columns.has(name) ? name : `NULL AS ${name}`;
}
function txnYmd(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const s = raw.trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return validDay(s) ? s : null;
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) return null;
  return shanghaiYmd(new Date(ms));
}

/* -------------------------------------------------------------------------- */
/* 周期展开（与 modules/v17/fixedCosts.ts 的日期语义一致）                     */
/* -------------------------------------------------------------------------- */

const BILLING_CYCLES: Record<string, { days?: number; months?: number }> = {
  weekly: { days: 7 },
  monthly: { months: 1 },
  quarterly: { months: 3 },
  yearly: { months: 12 },
};

/** 订阅按锚点 next_billing_date 与 billing_cycle 展开，产出 [lower, upper]（闭区间）内的到期日。 */
function subscriptionDates(anchor: string, cycle: string, lower: string, upper: string): string[] {
  const spec = BILLING_CYCLES[String(cycle ?? '').trim().toLowerCase()];
  if (!spec || !validDay(anchor)) return [];
  const out: string[] = [];
  if (spec.days) {
    let k = Math.max(0, Math.floor(dayDiff(lower, anchor) / spec.days));
    for (let n = 0; n < 600; n++, k++) {
      const due = addDaysYmd(anchor, spec.days * k);
      if (due > upper) break;
      if (due >= lower) out.push(due);
    }
  } else {
    const months = spec.months as number;
    const ay = Number(anchor.slice(0, 4));
    const am = Number(anchor.slice(5, 7));
    const ly = Number(lower.slice(0, 4));
    const lm = Number(lower.slice(5, 7));
    let k = Math.max(0, Math.ceil(((ly - ay) * 12 + (lm - am)) / months) - 1);
    for (let n = 0; n < 600; n++, k++) {
      const due = addMonthsClamped(anchor, months * k);
      if (due > upper) break;
      if (due >= lower) out.push(due);
    }
  }
  return out;
}

type DayOfMonthSource = { day_of_month: number; start_date: string; end_date: string | null };

/** 周期规则：每月 day_of_month（短月夹到月末），限定在 start_date..end_date 内；[lower, upper] 闭区间。 */
function recurringDates(rule: DayOfMonthSource, lower: string, upper: string): string[] {
  const dom = Number(rule.day_of_month);
  if (!Number.isInteger(dom) || dom < 1 || dom > 31) return [];
  if (typeof rule.start_date !== 'string' || !validDay(rule.start_date)) return [];
  if (rule.end_date !== null && rule.end_date !== '' && !validDay(rule.end_date)) return [];
  const end = rule.end_date && rule.end_date !== '' ? rule.end_date : null;
  const begin = rule.start_date > lower ? rule.start_date : lower;
  let y = Number(begin.slice(0, 4));
  let m = Number(begin.slice(5, 7));
  const out: string[] = [];
  for (let i = 0; i < 240; i++) {
    const d = Math.min(dom, daysInMonth(y, m));
    const due = `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
    if (due > upper) break;
    if (due >= lower && due >= rule.start_date && (end === null || due <= end)) out.push(due);
    m++;
    if (m > 12) {
      m = 1;
      y++;
    }
  }
  return out;
}

/** 贷款：每月 remind_day（缺省取 start_date 的日，短月夹月末）；[lower, upper] 闭区间；term_months 限制。 */
function loanDates(
  loan: { remind_day: number | null; start_date: string | null; term_months: number },
  lower: string,
  upper: string,
): string[] {
  const start = typeof loan.start_date === 'string' && validDay(loan.start_date) ? loan.start_date : null;
  let dom = Number(loan.remind_day);
  if (!Number.isInteger(dom) || dom < 1 || dom > 31) {
    dom = start ? Number(start.slice(8, 10)) : 0;
  }
  if (!dom) return [];
  const term = Number.isInteger(loan.term_months) && loan.term_months > 0 ? loan.term_months : 0;
  const begin = start && start > lower ? start : lower;
  let y = Number(begin.slice(0, 4));
  let m = Number(begin.slice(5, 7));
  let lastAbs: number | null = null;
  if (start && term > 0) {
    lastAbs = Number(start.slice(0, 4)) * 12 + (Number(start.slice(5, 7)) - 1) + term - 1;
  }
  const out: string[] = [];
  for (let i = 0; i < 720; i++) {
    const abs = y * 12 + (m - 1);
    if (lastAbs !== null && abs > lastAbs) break;
    const d = Math.min(dom, daysInMonth(y, m));
    const due = `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
    if (due > upper) break;
    if (due >= lower && (!start || due >= start)) out.push(due);
    m++;
    if (m > 12) {
      m = 1;
      y++;
    }
  }
  return out;
}

/* -------------------------------------------------------------------------- */
/* 来源行与发生项描述符                                                        */
/* -------------------------------------------------------------------------- */

type SubRow = {
  id: string;
  name: string;
  amount: number;
  billing_cycle: string;
  next_billing_date: string;
  remind_days_before: number | null;
  is_active: number;
  category: string | null;
  trial_end_date: string | null;
  auto_renew: number | null;
  notes: string | null;
  currency?: string | null;
};
type RuleRow = {
  id: string;
  owner_id: string;
  name: string;
  amount: number;
  type: string;
  category: string | null;
  note: string | null;
  day_of_month: number;
  start_date: string;
  end_date: string | null;
  is_active: number;
  currency?: string | null;
};
type LoanRow = {
  id: string;
  owner_id: string;
  name: string;
  loan_type: string;
  annual_rate: number;
  term_months: number;
  start_date: string | null;
  monthly_payment: number;
  remaining_principal: number;
  remind_day: number | null;
  notes: string | null;
  currency?: string | null;
};
type ReimbRow = {
  id: string;
  owner_id: string;
  source_txn_id: string | null;
  title: string;
  counterparty: string | null;
  expected_amount_cents: number;
  settled_amount_cents: number;
  status: string;
  due_date: string | null;
  note: string | null;
  currency?: string | null;
};

type SourceOccurrence = {
  key: string;
  kind: FinanceCalendarKind;
  source_id: string;
  title: string;
  occurrence_date: string;
  base_amount_cents: number;
  currency: string;
  direction: 'in' | 'out';
  amount_semantics: AmountSemantics;
  expense_candidate: boolean;
  shared: boolean;
  category: string | null;
  note: string | null;
  counterparty: string | null;
  remind_days_before: number | null;
  auto_renew: boolean | null;
  billing_cycle: string | null;
  meta: Record<string, unknown>;
};

function recurringKindOf(rule: { type: string; name: string; category: string | null }): 'recurring' | 'income' | 'credit_card' {
  if (rule.type === 'income') return 'income';
  const text = `${rule.name ?? ''} ${rule.category ?? ''}`;
  return /信用卡|还卡|还呗|花呗|白条|credit[\s_-]*card/i.test(text) ? 'credit_card' : 'recurring';
}

/**
 * 汇总某人可见的全部来源在 [lower, upper]（闭区间，YYYY-MM-DD）内的发生项。
 * 订阅为家庭共享（shared=true）；其余来源仅 owner_id=memberId 的行。
 * 同一 key（kind:source_id:date）只保留一条 → 一条规则每个具体日期恰好一期。
 */
function collectSourceOccurrences(db: Db, memberId: string, lower: string, upper: string): Map<string, SourceOccurrence> {
  const out = new Map<string, SourceOccurrence>();
  const put = (occ: SourceOccurrence): void => {
    if (!out.has(occ.key)) out.set(occ.key, occ);
  };

  /* ---------------- 订阅（家庭共享，无 owner_id） ---------------- */
  try {
    const cols = tableColumns(db, 'subscriptions');
    const rows = db
      .prepare(
        `SELECT id, name, amount, billing_cycle, next_billing_date, remind_days_before, is_active,
                category, trial_end_date, auto_renew, notes, ${optionalColumn(cols, 'currency')}
           FROM subscriptions WHERE deleted_at IS NULL AND is_active = 1`,
      )
      .all() as SubRow[];
    for (const s of rows) {
      const cents = toCentsOrNull(s.amount);
      if (cents === null || cents < 0) continue;
      for (const due of subscriptionDates(s.next_billing_date, s.billing_cycle, lower, upper)) {
        put({
          key: `subscription:${s.id}:${due}`,
          kind: 'subscription',
          source_id: s.id,
          title: s.name,
          occurrence_date: due,
          base_amount_cents: cents,
          currency: normalizeCurrency(s.currency),
          direction: 'out',
          amount_semantics: 'expected_charge',
          expense_candidate: true,
          shared: true,
          category: s.category,
          note: s.notes,
          counterparty: null,
          remind_days_before: s.remind_days_before ?? null,
          auto_renew: s.auto_renew === null || s.auto_renew === undefined ? null : !!s.auto_renew,
          billing_cycle: String(s.billing_cycle ?? '').toLowerCase(),
          meta: {
            next_billing_date: s.next_billing_date,
            trial_end_date: s.trial_end_date ?? null,
          },
        });
      }
    }
  } catch {
    /* 旧库缺表/缺列：该来源为空，不阻塞其他来源 */
  }

  /* ---------------- 周期规则（本人）：支出 → 固定费用 / 信用卡；收入 → 预计发薪 ---------------- */
  try {
    const cols = tableColumns(db, 'recurring_rules');
    const rules = db
      .prepare(
        `SELECT id, owner_id, name, amount, type, category, note, day_of_month, start_date, end_date, is_active,
                ${optionalColumn(cols, 'currency')}
           FROM recurring_rules
          WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1
            AND start_date <= ? AND (end_date IS NULL OR end_date = '' OR end_date >= ?)`,
      )
      .all(memberId, upper, lower) as RuleRow[];
    for (const r of rules) {
      const cents = toCentsOrNull(r.amount);
      if (cents === null || cents < 0) continue;
      const kind = recurringKindOf(r);
      for (const due of recurringDates(r, lower, upper)) {
        const semantics: AmountSemantics =
          kind === 'income' ? 'expected_income' : kind === 'credit_card' ? 'card_due' : 'expected_charge';
        put({
          key: `${kind}:${r.id}:${due}`,
          kind,
          source_id: r.id,
          title: r.name,
          occurrence_date: due,
          base_amount_cents: cents,
          currency: normalizeCurrency(r.currency),
          direction: kind === 'income' ? 'in' : 'out',
          amount_semantics: semantics,
          expense_candidate: kind === 'recurring',
          shared: false,
          category: r.category,
          note: r.note,
          counterparty: null,
          remind_days_before: null,
          auto_renew: null,
          billing_cycle: 'monthly',
          meta: {
            rule_type: r.type,
            day_of_month: r.day_of_month,
            start_date: r.start_date,
            end_date: r.end_date ?? null,
          },
        });
      }
    }
  } catch {
    /* ignore */
  }

  /* ---------------- 贷款（本人） ---------------- */
  try {
    const cols = tableColumns(db, 'loans');
    const loans = db
      .prepare(
        `SELECT id, owner_id, name, loan_type, annual_rate, term_months, start_date, monthly_payment,
                remaining_principal, remind_day, notes, ${optionalColumn(cols, 'currency')}
           FROM loans WHERE owner_id = ? AND deleted_at IS NULL`,
      )
      .all(memberId) as LoanRow[];
    for (const l of loans) {
      const cents = toCentsOrNull(l.monthly_payment);
      if (cents === null || cents <= 0) continue;
      for (const due of loanDates(l, lower, upper)) {
        put({
          key: `loan:${l.id}:${due}`,
          kind: 'loan',
          source_id: l.id,
          title: l.name,
          occurrence_date: due,
          base_amount_cents: cents,
          currency: normalizeCurrency(l.currency),
          direction: 'out',
          amount_semantics: 'loan_due',
          expense_candidate: false,
          shared: false,
          category: '贷款',
          note: l.notes,
          counterparty: null,
          remind_days_before: null,
          auto_renew: null,
          billing_cycle: 'monthly',
          meta: {
            loan_type: l.loan_type,
            remaining_principal_cents: toCentsOrNull(l.remaining_principal) ?? 0,
            annual_rate: l.annual_rate,
            term_months: l.term_months,
            repay_day: l.remind_day ?? null,
          },
        });
      }
    }
  } catch {
    /* ignore */
  }

  /* ---------------- 待收报销（本人） ---------------- */
  try {
    const cols = tableColumns(db, 'reimbursements');
    const rows = db
      .prepare(
        `SELECT id, owner_id, source_txn_id, title, counterparty, expected_amount_cents, settled_amount_cents,
                status, due_date, note, ${optionalColumn(cols, 'currency')}
           FROM reimbursements
          WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('open','partial')
            AND due_date IS NOT NULL AND due_date >= ? AND due_date <= ?`,
      )
      .all(memberId, lower, upper) as ReimbRow[];
    for (const r of rows) {
      const expected = Math.max(0, Math.round(Number(r.expected_amount_cents) || 0));
      const settled = Math.max(0, Math.min(expected, Math.round(Number(r.settled_amount_cents) || 0)));
      const remaining = expected - settled;
      if (remaining <= 0 || !r.due_date || !validDay(r.due_date)) continue;
      put({
        key: `reimbursement:${r.id}:${r.due_date}`,
        kind: 'reimbursement',
        source_id: r.id,
        title: r.title,
        occurrence_date: r.due_date,
        base_amount_cents: remaining,
        currency: normalizeCurrency(r.currency),
        direction: 'in',
        amount_semantics: 'receivable',
        expense_candidate: false,
        shared: false,
        category: '报销',
        note: r.note,
        counterparty: r.counterparty,
        remind_days_before: null,
        auto_renew: null,
        billing_cycle: null,
        meta: {
          expected_amount_cents: expected,
          settled_amount_cents: settled,
          remaining_cents: remaining,
          status: r.status,
          source_txn_id: r.source_txn_id ?? null,
        },
      });
    }
  } catch {
    /* ignore */
  }

  return out;
}

/* -------------------------------------------------------------------------- */
/* 发生项状态、调整、关联                                                      */
/* -------------------------------------------------------------------------- */

type OccurrenceRow = {
  scope_owner_id: string;
  occurrence_key: string;
  owner_id: string;
  kind: string;
  source_id: string;
  occurrence_date: string;
  status: 'pending' | 'confirmed' | 'skipped';
  amount_cents: number | null;
  currency: string;
  fx_rate_to_cny: number | null;
  note: string | null;
  version: number;
  created_at: string;
  updated_at: string;
};
type LinkRow = { scope_owner_id: string; occurrence_key: string; txn_id: string; member_id: string; created_at: string };
type AdjustmentInfo = { skipped: boolean; override_amount: number | null; version: number };

function getOccurrenceRow(db: Db, scopeOwner: string, key: string): OccurrenceRow | null {
  const row = db
    .prepare(`SELECT * FROM finance_calendar_occurrences WHERE scope_owner_id = ? AND occurrence_key = ?`)
    .get(scopeOwner, key) as OccurrenceRow | undefined;
  return row ?? null;
}
function getLinks(db: Db, scopeOwner: string, key: string): LinkRow[] {
  return db
    .prepare(`SELECT * FROM finance_calendar_links WHERE scope_owner_id = ? AND occurrence_key = ? ORDER BY created_at ASC, txn_id ASC`)
    .all(scopeOwner, key) as LinkRow[];
}

function adjustmentSourceKind(kind: FinanceCalendarKind): 'subscription' | 'recurring' | null {
  if (kind === 'subscription') return 'subscription';
  if (kind === 'recurring' || kind === 'credit_card') return 'recurring';
  return null;
}

function loadAdjustment(db: Db, kind: FinanceCalendarKind, sourceId: string, due: string): AdjustmentInfo | null {
  const sk = adjustmentSourceKind(kind);
  if (!sk) return null;
  try {
    const row = db
      .prepare(`SELECT skipped, override_amount, version FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?`)
      .get(sk, sourceId, due) as { skipped: number; override_amount: number | null; version: number } | undefined;
    if (!row) return null;
    return { skipped: !!row.skipped, override_amount: row.override_amount, version: row.version };
  } catch {
    return null;
  }
}

function overrideCentsOf(adjustment: AdjustmentInfo | null): number | null {
  if (!adjustment || adjustment.override_amount === null || adjustment.override_amount === undefined) return null;
  const n = toCentsOrNull(adjustment.override_amount);
  return n !== null && n >= 0 ? n : null;
}
function effectiveCents(descriptor: SourceOccurrence, adjustment: AdjustmentInfo | null): number {
  return overrideCentsOf(adjustment) ?? descriptor.base_amount_cents;
}

function buildOccurrenceView(args: {
  descriptor: SourceOccurrence | null;
  row: OccurrenceRow | null;
  adjustment: AdjustmentInfo | null;
  links: LinkRow[];
  memberId: string;
  today: string;
}): FinanceCalendarOccurrence {
  const { descriptor, row, adjustment, links, memberId, today } = args;
  const shared = descriptor ? descriptor.shared : row?.scope_owner_id === SHARED_SCOPE;
  const kind = (descriptor?.kind ?? row?.kind ?? 'recurring') as FinanceCalendarKind;
  const baseCents = descriptor?.base_amount_cents ?? (row?.amount_cents ?? 0);
  const overrideCents = overrideCentsOf(adjustment);
  const eff = overrideCents ?? baseCents;
  const status: FinanceCalendarStatus = row ? row.status : adjustment?.skipped ? 'skipped' : 'pending';
  const confirmed = status === 'confirmed';
  const amountCents = confirmed && row && row.amount_cents !== null ? row.amount_cents : eff;
  const currency = confirmed && row ? normalizeCurrency(row.currency) : descriptor?.currency ?? 'CNY';
  const fxRate = confirmed && row ? row.fx_rate_to_cny : null;
  const fxStatus = fxStatusOf(currency, fxRate);
  const linksVisible = !!row && confirmed && row.owner_id === memberId;
  const visibleLinks = linksVisible ? links : [];
  const due = descriptor?.occurrence_date ?? row?.occurrence_date ?? '';
  const direction = descriptor?.direction ?? (kind === 'income' || kind === 'reimbursement' ? 'in' : 'out');
  const semantics: AmountSemantics =
    descriptor?.amount_semantics ??
    (kind === 'income'
      ? 'expected_income'
      : kind === 'credit_card'
        ? 'card_due'
        : kind === 'loan'
          ? 'loan_due'
          : kind === 'reimbursement'
            ? 'receivable'
            : 'expected_charge');

  return {
    key: descriptor?.key ?? row?.occurrence_key ?? '',
    kind,
    source_id: descriptor?.source_id ?? row?.source_id ?? '',
    title: descriptor?.title ?? row?.source_id ?? row?.occurrence_key ?? '',
    occurrence_date: due,
    amount_cents: amountCents,
    base_amount_cents: baseCents,
    override_amount_cents: overrideCents,
    currency,
    fx_rate_to_cny: fxRate,
    fx_status: fxStatus,
    amount_cny_cents: toCnyCents(amountCents, currency, fxRate),
    direction,
    amount_semantics: semantics,
    expense_candidate: descriptor?.expense_candidate ?? (kind === 'subscription' || kind === 'recurring'),
    shared,
    status,
    pending: status === 'pending',
    overdue: status === 'pending' && due < today,
    skipped: status === 'skipped',
    confirmed,
    version: row?.version ?? 0,
    adjustment_version: adjustment?.version ?? 0,
    confirmed_at: confirmed && row ? row.updated_at : null,
    updated_at: row?.updated_at ?? null,
    note: row?.note ?? descriptor?.note ?? null,
    category: descriptor?.category ?? null,
    counterparty: descriptor?.counterparty ?? null,
    remind_days_before: descriptor?.remind_days_before ?? null,
    auto_renew: descriptor?.auto_renew ?? null,
    billing_cycle: descriptor?.billing_cycle ?? null,
    has_link: links.length > 0,
    links: visibleLinks.map((l) => ({ txn_id: l.txn_id, linked_at: l.created_at })),
    links_visible: linksVisible,
    meta: descriptor?.meta ?? {},
  };
}

function summarizeOccurrenceViews(views: FinanceCalendarOccurrence[]): CalendarSummary {
  const summary: CalendarSummary = {
    total: views.length,
    pending: 0,
    confirmed: 0,
    skipped: 0,
    pending_out_cents: 0,
    pending_in_cents: 0,
    confirmed_out_cents: 0,
    confirmed_in_cents: 0,
    missing_fx_count: 0,
    by_kind: FINANCE_CALENDAR_KINDS.map((kind) => ({
      kind,
      total: 0,
      pending: 0,
      confirmed: 0,
      skipped: 0,
      pending_out_cents: 0,
      pending_in_cents: 0,
    })),
  };
  const byKind = new Map(summary.by_kind.map((k) => [k.kind, k]));
  for (const v of views) {
    summary[v.status] += 1;
    const k = byKind.get(v.kind);
    if (k) {
      k.total += 1;
      k[v.status] += 1;
    }
    const cny = v.amount_cny_cents;
    if (cny === null) {
      if (v.status === 'pending') summary.missing_fx_count += 1;
      continue;
    }
    if (v.status === 'pending') {
      if (v.direction === 'out') {
        summary.pending_out_cents += cny;
        if (k) k.pending_out_cents += cny;
      } else {
        summary.pending_in_cents += cny;
        if (k) k.pending_in_cents += cny;
      }
    } else if (v.status === 'confirmed') {
      if (v.direction === 'out') summary.confirmed_out_cents += cny;
      else summary.confirmed_in_cents += cny;
    }
  }
  return summary;
}

/* -------------------------------------------------------------------------- */
/* 窗口与日历查询                                                              */
/* -------------------------------------------------------------------------- */

export type CalendarRange = { from: string; days: number; to: string; today: string };

export function resolveCalendarRange(input: { from?: unknown; days?: unknown; today?: unknown } = {}): CalendarRange {
  let today = shanghaiYmd();
  if (input.today !== undefined && input.today !== null && String(input.today).trim() !== '') {
    const raw = String(input.today).trim();
    if (!validDay(raw)) throw new HttpError(400, 'invalid_today', 'today 需为 YYYY-MM-DD');
    today = raw;
  }
  let from = today;
  if (input.from !== undefined && input.from !== null && String(input.from).trim() !== '') {
    const raw = String(input.from).trim();
    if (!validDay(raw)) throw new HttpError(400, 'invalid_from', 'from 需为 YYYY-MM-DD');
    from = raw;
  }
  let days = FINANCE_CALENDAR_DEFAULT_DAYS;
  if (input.days !== undefined && input.days !== null && String(input.days).trim() !== '') {
    const n = Number(input.days);
    if (!Number.isInteger(n) || n < 1 || n > FINANCE_CALENDAR_MAX_DAYS) {
      throw new HttpError(400, 'invalid_days', `days 需为 1..${FINANCE_CALENDAR_MAX_DAYS} 的整数`);
    }
    days = n;
  }
  return { from, days, to: addDaysYmd(from, days), today };
}

function normalizeFilter(raw: unknown): FinanceCalendarFilter {
  if (raw === undefined || raw === null || raw === '') return 'pending';
  const s = String(raw);
  if (s === 'pending' || s === 'all' || s === 'confirmed' || s === 'skipped') return s;
  throw new HttpError(400, 'invalid_filter', 'filter 仅支持 pending | all | confirmed | skipped');
}

function truthyQuery(raw: unknown): boolean {
  if (raw === true || raw === 1) return true;
  const s = String(raw ?? '').trim().toLowerCase();
  return s === '1' || s === 'true' || s === 'yes';
}

function buildCalendar(
  db: Db,
  memberId: string,
  range: CalendarRange,
  includeCandidates: boolean,
): { all: FinanceCalendarOccurrence[]; summary: CalendarSummary } {
  const upper = addDaysYmd(range.to, -1);
  const descriptors = collectSourceOccurrences(db, memberId, range.from, upper);
  const all: FinanceCalendarOccurrence[] = [];
  for (const d of descriptors.values()) {
    const scopeOwner = d.shared ? SHARED_SCOPE : memberId;
    const row = getOccurrenceRow(db, scopeOwner, d.key);
    const adjustment = loadAdjustment(db, d.kind, d.source_id, d.occurrence_date);
    const links = row ? getLinks(db, scopeOwner, d.key) : [];
    const view = buildOccurrenceView({ descriptor: d, row, adjustment, links, memberId, today: range.today });
    if (includeCandidates && view.status === 'pending') {
      const cny = view.amount_cny_cents;
      const candidates = cny === null ? [] : findCandidates(db, memberId, d, effectiveCents(d, adjustment), d.key, scopeOwner);
      view.candidates = candidates;
    }
    all.push(view);
  }
  all.sort(
    (a, b) =>
      a.occurrence_date.localeCompare(b.occurrence_date) ||
      KIND_ORDER[a.kind] - KIND_ORDER[b.kind] ||
      a.key.localeCompare(b.key),
  );
  return { all, summary: summarizeOccurrenceViews(all) };
}

function loadUndatedReceivables(db: Db, memberId: string): FinanceCalendarView['undated_receivables'] {
  try {
    const rows = db
      .prepare(
        `SELECT id, title, counterparty, expected_amount_cents, settled_amount_cents, status
           FROM reimbursements
          WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('open','partial')
            AND (due_date IS NULL OR due_date = '')
          ORDER BY created_at ASC`,
      )
      .all(memberId) as Array<{
      id: string;
      title: string;
      counterparty: string | null;
      expected_amount_cents: number;
      settled_amount_cents: number;
      status: string;
    }>;
    const out: FinanceCalendarView['undated_receivables'] = [];
    for (const r of rows) {
      const expected = Math.max(0, Math.round(Number(r.expected_amount_cents) || 0));
      const settled = Math.max(0, Math.min(expected, Math.round(Number(r.settled_amount_cents) || 0)));
      const remaining = expected - settled;
      if (remaining <= 0) continue;
      out.push({
        id: r.id,
        title: r.title,
        counterparty: r.counterparty ?? null,
        remaining_cents: remaining,
        expected_amount_cents: expected,
        settled_amount_cents: settled,
        status: r.status,
      });
    }
    return out;
  } catch {
    return [];
  }
}

/**
 * GET /api/finance-calendar：合并订阅、固定费用、预计收入、贷款/信用卡到期、待收报销。
 * 默认 filter='pending'（仅待处理）；返回 summary 覆盖窗口内全部状态。
 */
export function getFinanceCalendar(
  db: Db,
  memberId: string,
  input: { from?: unknown; days?: unknown; filter?: unknown; today?: unknown; include_candidates?: unknown } = {},
): FinanceCalendarView {
  ensureFinanceCalendarSchema(db);
  const range = resolveCalendarRange(input);
  const filter = normalizeFilter(input.filter);
  const includeCandidates = truthyQuery(input.include_candidates);
  const { all, summary } = buildCalendar(db, memberId, range, includeCandidates);
  const items = filter === 'all' ? all : all.filter((v) => v.status === filter);
  return {
    from: range.from,
    to: range.to,
    days: range.days,
    timezone: 'Asia/Shanghai',
    filter,
    today: range.today,
    generated_at: nowIso(),
    items,
    summary,
    undated_receivables: loadUndatedReceivables(db, memberId),
  };
}

/* -------------------------------------------------------------------------- */
/* 净支出汇总                                                                  */
/* -------------------------------------------------------------------------- */

export type TxnLedgerRow = {
  id: string;
  amount: number;
  type: string;
  category: string | null;
  kind: string | null;
  note: string | null;
  counterparty: string | null;
  confirm_status: string;
  occurred_at: string;
  currency?: string | null;
  fx_rate_to_cny?: number | null;
  fx_rate?: number | null;
};

function isRefundRow(r: Pick<TxnLedgerRow, 'kind' | 'type' | 'category' | 'note'>): boolean {
  const kind = r.kind ?? 'payment';
  if (kind === 'refund') return true;
  const cat = r.category ?? '';
  const note = r.note ?? '';
  return r.type === 'income' && (cat.includes('退款') || note.includes('退款'));
}
function isTransferRow(r: Pick<TxnLedgerRow, 'kind'>): boolean {
  const kind = r.kind ?? 'payment';
  return kind === 'transfer' || kind === 'internal_move';
}

/**
 * GET /api/finance-calendar/summary：某成员在 [from, from+days) 的确定性净支出汇总。
 * 口径：已确认支出 − 已确认退款；转账（含信用卡还款）排除；pending 单列；仅本人交易。
 */
export function getFinanceSummary(
  db: Db,
  memberId: string,
  input: { from?: unknown; days?: unknown; today?: unknown } = {},
): FinanceSummaryView {
  ensureFinanceCalendarSchema(db);
  const range = resolveCalendarRange(input);
  const txCols = tableColumns(db, 'transactions');
  const fxExpr = txCols.has('fx_rate_to_cny') ? 'fx_rate_to_cny' : txCols.has('fx_rate') ? 'fx_rate' : null;

  let rows: TxnLedgerRow[] = [];
  try {
    // SQL 预筛窗口前后各多取一天（兼容 date-only / 偏移格式），最终按北京时间自然日精确判定。
    const sqlFrom = shanghaiDayRangeUtc(addDaysYmd(range.from, -1))[0];
    const sqlTo = shanghaiDayRangeUtc(addDaysYmd(range.to, 1))[0];
    rows = db
      .prepare(
        `SELECT id, amount, type, category, kind, note, counterparty, confirm_status, occurred_at,
                ${optionalColumn(txCols, 'currency')}${fxExpr ? `, ${fxExpr} AS fx_rate_to_cny` : ', NULL AS fx_rate_to_cny'}
           FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?
          ORDER BY occurred_at ASC, id ASC`,
      )
      .all(memberId, sqlFrom, sqlTo) as TxnLedgerRow[];
  } catch {
    rows = [];
  }

  const totals = {
    expense_cents: 0,
    refund_cents: 0,
    net_expense_cents: 0,
    income_cents: 0,
    expense_count: 0,
    refund_count: 0,
    income_count: 0,
    excluded_transfer_count: 0,
  };
  const transfers = { count: 0, out_cents: 0, in_cents: 0 };
  const pending = {
    count: 0,
    expense_cents: 0,
    refund_cents: 0,
    income_cents: 0,
    net_expense_cents: 0,
    transfer_count: 0,
    transfer_cents: 0,
  };
  const pendingItems: PendingTxnView[] = [];
  const buckets = new Map<string, CurrencyBucket>();

  const bucketOf = (currency: string, rate: number | null): CurrencyBucket => {
    let b = buckets.get(currency);
    if (!b) {
      b = {
        currency,
        fx_rate_to_cny: rate,
        missing_fx: false,
        expense_cents: 0,
        refund_cents: 0,
        net_expense_cents: 0,
        income_cents: 0,
        expense_count: 0,
        refund_count: 0,
        income_count: 0,
        pending: {
          count: 0,
          expense_cents: 0,
          refund_cents: 0,
          income_cents: 0,
          net_expense_cents: 0,
          transfer_count: 0,
          transfer_cents: 0,
        },
      };
      buckets.set(currency, b);
    }
    if (b.fx_rate_to_cny === null && rate !== null) b.fx_rate_to_cny = rate;
    return b;
  };

  for (const row of rows) {
    const date = txnYmd(row.occurred_at);
    if (!date || date < range.from || date >= range.to) continue;
    const cents = Math.round((Number(row.amount) || 0) * 100);
    const currency = normalizeCurrency(row.currency);
    const rate = resolveFxRate(currency, row.fx_rate_to_cny ?? row.fx_rate);
    const fxStatus = fxStatusOf(currency, rate);
    const cny = toCnyCents(cents, currency, rate);
    const b = bucketOf(currency, rate);
    if (fxStatus === 'missing') b.missing_fx = true;
    const kind = row.kind ?? 'payment';
    const category = row.category ?? '';
    const note = row.note ?? '';
    const transfer = isTransferRow(row);
    const refund = !transfer && isRefundRow(row);

    if (row.confirm_status === 'confirmed') {
      if (transfer) {
        totals.excluded_transfer_count += 1;
        transfers.count += 1;
        if (cny !== null) {
          if (row.type === 'income') transfers.in_cents += cny;
          else transfers.out_cents += cny;
        }
        continue;
      }
      if (refund) {
        b.refund_cents += cents;
        b.refund_count += 1;
        if (cny !== null) {
          totals.refund_cents += cny;
          totals.refund_count += 1;
        }
      } else if (row.type === 'expense') {
        b.expense_cents += cents;
        b.expense_count += 1;
        if (cny !== null) {
          totals.expense_cents += cny;
          totals.expense_count += 1;
        }
      } else if (row.type === 'income') {
        b.income_cents += cents;
        b.income_count += 1;
        if (cny !== null) {
          totals.income_cents += cny;
          totals.income_count += 1;
        }
      }
    } else if (row.confirm_status === 'pending') {
      pending.count += 1;
      b.pending.count += 1;
      if (transfer) {
        b.pending.transfer_count += 1;
        if (cny !== null) {
          pending.transfer_count += 1;
          pending.transfer_cents += cny;
          b.pending.transfer_cents += cents;
        }
      } else if (refund) {
        b.pending.refund_cents += cents;
        if (cny !== null) pending.refund_cents += cny;
      } else if (row.type === 'expense') {
        b.pending.expense_cents += cents;
        if (cny !== null) pending.expense_cents += cny;
      } else if (row.type === 'income') {
        b.pending.income_cents += cents;
        if (cny !== null) pending.income_cents += cny;
      }
      pendingItems.push({
        id: row.id,
        amount_cents: cents,
        currency,
        fx_status: fxStatus,
        amount_cny_cents: cny,
        type: row.type,
        kind,
        category,
        note,
        counterparty: row.counterparty ?? '',
        occurred_at: row.occurred_at,
        date,
        confirm_status: 'pending',
      });
    }
  }

  totals.net_expense_cents = totals.expense_cents - totals.refund_cents;
  pending.net_expense_cents = pending.expense_cents - pending.refund_cents;

  const byCurrency = [...buckets.values()]
    .map((b) => {
      b.net_expense_cents = b.expense_cents - b.refund_cents;
      b.pending.net_expense_cents = b.pending.expense_cents - b.pending.refund_cents;
      return b;
    })
    .sort((a, c) => (a.currency === 'CNY' ? -1 : c.currency === 'CNY' ? 1 : a.currency.localeCompare(c.currency)));
  const missingFx = byCurrency.filter((b) => b.missing_fx);

  const plannedFromCalendar = buildCalendar(db, memberId, range, false).summary;
  const planned = {
    pending_count: plannedFromCalendar.pending,
    pending_out_cents: plannedFromCalendar.pending_out_cents,
    pending_in_cents: plannedFromCalendar.pending_in_cents,
    confirmed_count: plannedFromCalendar.confirmed,
    confirmed_out_cents: plannedFromCalendar.confirmed_out_cents,
    confirmed_in_cents: plannedFromCalendar.confirmed_in_cents,
    skipped_count: plannedFromCalendar.skipped,
    missing_fx_count: plannedFromCalendar.missing_fx_count,
  };

  return {
    from: range.from,
    to: range.to,
    days: range.days,
    timezone: 'Asia/Shanghai',
    generated_at: nowIso(),
    currency: 'CNY',
    totals,
    transfers,
    pending,
    pending_items: pendingItems.slice(0, MAX_PENDING_ITEMS),
    pending_items_total: pendingItems.length,
    pending_items_truncated: pendingItems.length > MAX_PENDING_ITEMS,
    by_currency: byCurrency,
    missing_fx: missingFx,
    planned,
  };
}

/* -------------------------------------------------------------------------- */
/* 候选流水匹配                                                                */
/* -------------------------------------------------------------------------- */

type TxnRow = {
  id: string;
  owner_id: string;
  amount: number;
  type: string;
  category: string | null;
  kind: string | null;
  note: string | null;
  counterparty: string | null;
  confirm_status: string;
  occurred_at: string;
  deleted_at?: string | null;
};

function txnCompatible(kind: FinanceCalendarKind, txn: Pick<TxnRow, 'type' | 'kind'>): { ok: boolean; message: string } {
  const k = txn.kind ?? 'payment';
  if (kind === 'subscription' || kind === 'recurring') {
    if (txn.type !== 'expense' || k === 'transfer' || k === 'internal_move' || k === 'refund') {
      return { ok: false, message: '订阅/固定费用的确认只能关联支出流水（不能是转账或退款）' };
    }
    return { ok: true, message: '' };
  }
  if (kind === 'income' || kind === 'reimbursement') {
    if (txn.type !== 'income' || k === 'refund' || k === 'transfer' || k === 'internal_move') {
      return { ok: false, message: '预计收入/应收报销的确认只能关联收入流水（不能是退款或转账）' };
    }
    return { ok: true, message: '' };
  }
  // loan / credit_card：还款通常是账户间转移（transfer），也允许普通支出流水
  if (k === 'refund') return { ok: false, message: '还款/信用卡到期不能关联退款流水' };
  if (txn.type !== 'expense' && k !== 'transfer') {
    return { ok: false, message: '还款/信用卡到期只能关联还款支出或转账流水' };
  }
  return { ok: true, message: '' };
}

function merchantText(txn: Pick<TxnRow, 'counterparty' | 'note' | 'category'>): string {
  return (txn.counterparty || txn.note || txn.category || '').trim();
}

function findCandidates(
  db: Db,
  memberId: string,
  descriptor: SourceOccurrence,
  amountCents: number,
  occurrenceKey: string,
  scopeOwner: string,
): MatchCandidate[] {
  const from = addDaysYmd(descriptor.occurrence_date, -CANDIDATE_WINDOW_DAYS);
  const to = addDaysYmd(descriptor.occurrence_date, CANDIDATE_WINDOW_DAYS);
  const sqlFrom = shanghaiDayRangeUtc(from)[0];
  const sqlTo = shanghaiDayRangeUtc(addDaysYmd(to, 1))[0];
  let rows: TxnRow[] = [];
  try {
    rows = db
      .prepare(
        `SELECT t.id, t.owner_id, t.amount, t.type, t.category, t.kind, t.note, t.counterparty,
                t.confirm_status, t.occurred_at
           FROM transactions t
          WHERE t.owner_id = ? AND t.deleted_at IS NULL
            AND t.occurred_at >= ? AND t.occurred_at < ?
            AND NOT EXISTS (SELECT 1 FROM finance_calendar_links l WHERE l.txn_id = t.id)
          ORDER BY t.occurred_at ASC, t.id ASC`,
      )
      .all(memberId, sqlFrom, sqlTo) as TxnRow[];
  } catch {
    rows = [];
  }
  const title = descriptor.title.trim().toLowerCase();
  const out: Array<MatchCandidate & { _scopeMatch: number; _key: string }> = [];
  for (const t of rows) {
    const date = txnYmd(t.occurred_at);
    if (!date || date < from || date > to) continue;
    // 防御：绝不把属于本项目其他发生项已确认的流水当作候选
    if (t.id === occurrenceKey) continue;
    void scopeOwner;
    const compat = txnCompatible(descriptor.kind, t);
    if (!compat.ok) continue;
    const cents = Math.round((Number(t.amount) || 0) * 100);
    if (cents !== amountCents) continue;
    const diff = Math.abs(dayDiff(date, descriptor.occurrence_date));
    const reasons: string[] = ['amount_match', diff === 0 ? 'same_day' : `within_${diff}_days`];
    let score = 50;
    score += diff === 0 ? 30 : diff === 1 ? 24 : diff === 2 ? 16 : diff <= 3 ? 10 : 5;
    const merchant = merchantText(t);
    const m = merchant.toLowerCase();
    if (title && m && (m.includes(title) || title.includes(m) || (title.length >= 2 && m.includes(title.slice(0, 2))))) {
      score += 15;
      reasons.push('merchant_or_title_similar');
    }
    if (t.confirm_status === 'confirmed') score += 3;
    if (descriptor.expense_candidate && (t.kind === 'auto_debit' || (t.note ?? '').includes(descriptor.title))) {
      score += 7;
      reasons.push('source_hint');
    }
    out.push({
      txn_id: t.id,
      amount_cents: cents,
      currency: 'CNY',
      confirm_status: t.confirm_status,
      occurred_at: t.occurred_at,
      date,
      type: t.type,
      kind: t.kind ?? 'payment',
      category: t.category ?? '',
      note: t.note ?? '',
      counterparty: t.counterparty ?? '',
      merchant,
      score,
      reasons,
      _scopeMatch: 0,
      _key: occurrenceKey,
    });
  }
  out.sort((a, b) => b.score - a.score || a.date.localeCompare(b.date) || a.txn_id.localeCompare(b.txn_id));
  return out.map(({ _scopeMatch, _key, ...rest }) => rest);
}

/* -------------------------------------------------------------------------- */
/* 请求体解析、幂等与版本                                                      */
/* -------------------------------------------------------------------------- */

function asObject(body: unknown): Record<string, unknown> {
  if (body === null || body === undefined) return {};
  if (typeof body === 'object' && !Array.isArray(body)) return body as Record<string, unknown>;
  throw new HttpError(400, 'invalid_body', '请求体需为 JSON 对象');
}

type ParsedActionBody = {
  mode: LinkMode;
  txnIds: string[];
  hasExplicitTxn: boolean;
  expectedVersion: number | undefined;
  idempotencyKey: string | undefined;
  note: string | undefined;
  currency: string | undefined;
  fxRate: number | undefined;
};

function parseConfirmBody(raw: unknown): ParsedActionBody {
  const b = asObject(raw);
  const modeRaw = b.mode === undefined || b.mode === null || b.mode === '' ? 'auto' : String(b.mode);
  if (modeRaw !== 'auto' && modeRaw !== 'handled' && modeRaw !== 'link') {
    throw new HttpError(400, 'invalid_body', 'mode 仅支持 auto | handled | link');
  }
  const mode = modeRaw as LinkMode;
  const ids: string[] = [];
  if (b.txn_id !== undefined && b.txn_id !== null && b.txn_id !== '') {
    if (typeof b.txn_id !== 'string' || b.txn_id.trim() === '') throw new HttpError(400, 'invalid_body', 'txn_id 需为非空字符串');
    ids.push(b.txn_id.trim());
  }
  if (b.txn_ids !== undefined && b.txn_ids !== null) {
    if (!Array.isArray(b.txn_ids) || b.txn_ids.length > MAX_TXN_IDS || b.txn_ids.some((x) => typeof x !== 'string' || x.trim() === '')) {
      throw new HttpError(400, 'invalid_body', `txn_ids 需为不超过 ${MAX_TXN_IDS} 个非空字符串的数组`);
    }
    for (const id of b.txn_ids as string[]) ids.push(id.trim());
  }
  const txnIds = [...new Set(ids)];
  const hasExplicitTxn = txnIds.length > 0;
  // mode=link 且未给 txn_id 时：自动匹配，找不到唯一候选则 409 no_matching_transaction（不会静默降级为只标已处理）。
  if (mode === 'handled' && hasExplicitTxn) throw new HttpError(400, 'invalid_body', 'mode=handled 不能同时提供 txn_id/txn_ids');

  let expectedVersion: number | undefined;
  if (b.expected_version !== undefined && b.expected_version !== null) {
    const n = Number(b.expected_version);
    if (!Number.isInteger(n) || n < 0) throw new HttpError(400, 'invalid_body', 'expected_version 需为非负整数');
    expectedVersion = n;
  }
  let idempotencyKey: string | undefined;
  if (b.idempotency_key !== undefined && b.idempotency_key !== null && String(b.idempotency_key).trim() !== '') {
    if (typeof b.idempotency_key !== 'string' || b.idempotency_key.trim().length > 200) {
      throw new HttpError(400, 'invalid_body', 'idempotency_key 需为不超过 200 字符的字符串');
    }
    idempotencyKey = b.idempotency_key.trim();
  }
  let note: string | undefined;
  if (b.note !== undefined && b.note !== null) {
    if (typeof b.note !== 'string' || b.note.length > 500) throw new HttpError(400, 'invalid_body', 'note 需为不超过 500 字符的字符串');
    note = b.note;
  }
  let currency: string | undefined;
  if (b.currency !== undefined && b.currency !== null && b.currency !== '') {
    const c = normalizeCurrency(b.currency);
    if (typeof b.currency !== 'string' || !/^[A-Za-z]{3}$/.test(b.currency.trim())) {
      throw new HttpError(400, 'invalid_body', 'currency 需为 3 位字母代码');
    }
    currency = c;
  }
  const fxRaw = b.fx_rate_to_cny !== undefined ? b.fx_rate_to_cny : b.fx_rate;
  let fxRate: number | undefined;
  if (fxRaw !== undefined && fxRaw !== null && fxRaw !== '') {
    const n = Number(fxRaw);
    if (!Number.isFinite(n) || n <= 0) throw new HttpError(400, 'invalid_body', 'fx_rate_to_cny 需为正数');
    fxRate = n;
  }
  return { mode, txnIds, hasExplicitTxn, expectedVersion, idempotencyKey, note, currency, fxRate };
}

type ParsedStateBody = { expectedVersion: number | undefined; idempotencyKey: string | undefined };

function parseStateBody(raw: unknown): ParsedStateBody {
  const b = asObject(raw);
  let expectedVersion: number | undefined;
  if (b.expected_version !== undefined && b.expected_version !== null) {
    const n = Number(b.expected_version);
    if (!Number.isInteger(n) || n < 0) throw new HttpError(400, 'invalid_body', 'expected_version 需为非负整数');
    expectedVersion = n;
  }
  let idempotencyKey: string | undefined;
  if (b.idempotency_key !== undefined && b.idempotency_key !== null && String(b.idempotency_key).trim() !== '') {
    if (typeof b.idempotency_key !== 'string' || b.idempotency_key.trim().length > 200) {
      throw new HttpError(400, 'invalid_body', 'idempotency_key 需为不超过 200 字符的字符串');
    }
    idempotencyKey = b.idempotency_key.trim();
  }
  return { expectedVersion, idempotencyKey };
}

function stableStringify(value: unknown): string {
  if (value === null || typeof value !== 'object') return JSON.stringify(value) ?? 'null';
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(',')}]`;
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj)
    .filter((k) => obj[k] !== undefined)
    .sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${stableStringify(obj[k])}`).join(',')}}`;
}

function fingerprintOf(action: string, memberId: string, key: string, body: Record<string, unknown>): string {
  const clone: Record<string, unknown> = { ...body };
  delete clone.idempotency_key;
  return createHash('sha256').update(`${action}|${memberId}|${key}|${stableStringify(clone)}`, 'utf8').digest('hex');
}

function lookupIdempotent(db: Db, memberId: string, key: string | undefined, fingerprint: string): unknown | null {
  if (!key) return null;
  const row = db
    .prepare(`SELECT fingerprint, response_json FROM finance_calendar_requests WHERE owner_id = ? AND idempotency_key = ?`)
    .get(memberId, key) as { fingerprint: string; response_json: string } | undefined;
  if (!row) return null;
  if (row.fingerprint !== fingerprint) {
    throw new HttpError(409, 'idempotency_conflict', '同一 idempotency_key 的请求内容不一致');
  }
  return JSON.parse(row.response_json) as unknown;
}

function saveIdempotent(db: Db, memberId: string, key: string | undefined, fingerprint: string, response: unknown): void {
  if (!key) return;
  db.prepare(
    `INSERT OR IGNORE INTO finance_calendar_requests (owner_id, idempotency_key, fingerprint, response_json, created_at)
     VALUES (?, ?, ?, ?, ?)`,
  ).run(memberId, key, fingerprint, JSON.stringify(response), nowIso());
}

function assertExpectedVersion(row: OccurrenceRow | null, expected: number | undefined): void {
  const current = row?.version ?? 0;
  if (expected !== undefined && expected !== current) {
    throw new HttpError(409, 'version_conflict', '该期已被其他操作修改，请刷新后重试', {
      current_version: current,
      occurrence_key: row?.occurrence_key ?? null,
    });
  }
}

/* -------------------------------------------------------------------------- */
/* 目标解析与写入                                                              */
/* -------------------------------------------------------------------------- */

type ParsedKey = { kind: FinanceCalendarKind; sourceId: string; due: string };

function parseOccurrenceKey(raw: string): ParsedKey | null {
  const key = String(raw ?? '');
  const first = key.indexOf(':');
  const last = key.lastIndexOf(':');
  if (first <= 0 || last <= first + 1) return null;
  const kind = key.slice(0, first) as FinanceCalendarKind;
  if (!(FINANCE_CALENDAR_KINDS as readonly string[]).includes(kind)) return null;
  const sourceId = key.slice(first + 1, last);
  const due = key.slice(last + 1);
  if (!sourceId || !validDay(due)) return null;
  return { kind, sourceId, due };
}

type ActionTarget = {
  key: string;
  kind: FinanceCalendarKind;
  sourceId: string;
  due: string;
  scopeOwner: string;
  descriptor: SourceOccurrence | null;
  storedRow: OccurrenceRow | null;
};

function resolveActionTarget(db: Db, memberId: string, rawKey: string): ActionTarget {
  const parsed = parseOccurrenceKey(rawKey);
  if (!parsed) throw new HttpError(400, 'invalid_occurrence_key', '发生项键需为 <kind>:<source_id>:<YYYY-MM-DD>');
  const key = `${parsed.kind}:${parsed.sourceId}:${parsed.due}`;
  const scopeOwner = parsed.kind === 'subscription' ? SHARED_SCOPE : memberId;
  // 只在到期日当天展开：确认该键确实属于一条真实存在的规则/来源（且对私有的仅限本人）。
  const descriptor = collectSourceOccurrences(db, memberId, parsed.due, parsed.due).get(key) ?? null;
  const storedRow = getOccurrenceRow(db, scopeOwner, key);
  if (!descriptor && !storedRow) throw new HttpError(404, 'occurrence_not_found', '未找到该期发生项');
  return {
    key,
    kind: parsed.kind,
    sourceId: parsed.sourceId,
    due: parsed.due,
    scopeOwner,
    descriptor: descriptor && descriptor.kind === parsed.kind ? descriptor : null,
    storedRow,
  };
}

function upsertOccurrence(
  db: Db,
  args: {
    scopeOwner: string;
    key: string;
    memberId: string;
    kind: FinanceCalendarKind;
    sourceId: string;
    due: string;
    status: FinanceCalendarStatus;
    amountCents: number | null;
    currency: string;
    fxRate: number | null;
    note: string | null;
    now: string;
  },
): void {
  db.prepare(
    `INSERT INTO finance_calendar_occurrences
       (scope_owner_id, occurrence_key, owner_id, kind, source_id, occurrence_date, status, amount_cents, currency,
        fx_rate_to_cny, note, version, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
     ON CONFLICT(scope_owner_id, occurrence_key) DO UPDATE SET
       owner_id = excluded.owner_id,
       status = excluded.status,
       amount_cents = excluded.amount_cents,
       currency = excluded.currency,
       fx_rate_to_cny = excluded.fx_rate_to_cny,
       note = excluded.note,
       version = finance_calendar_occurrences.version + 1,
       updated_at = excluded.updated_at`,
  ).run(
    args.scopeOwner,
    args.key,
    args.memberId,
    args.kind,
    args.sourceId,
    args.due,
    args.status,
    args.amountCents,
    args.currency,
    args.fxRate,
    args.note,
    args.now,
    args.now,
  );
}

/** 兼容 v1.7：把订阅/固定费用/信用卡规则的本期跳过状态镜像到 fixed_cost_adjustments（不覆盖 override_amount）。 */
function mirrorAdjustmentSkipped(db: Db, target: ActionTarget, skipped: boolean, memberId: string, now: string): void {
  const sk = adjustmentSourceKind(target.kind);
  if (!sk) return;
  try {
    const existing = db
      .prepare(`SELECT skipped FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?`)
      .get(sk, target.sourceId, target.due) as { skipped: number } | undefined;
    if (existing) {
      if (!!existing.skipped === skipped) return;
      db.prepare(
        `UPDATE fixed_cost_adjustments SET skipped = ?, owner_id = ?, version = version + 1, updated_at = ?
          WHERE source_kind = ? AND source_id = ? AND due_date = ?`,
      ).run(skipped ? 1 : 0, memberId, now, sk, target.sourceId, target.due);
    } else if (skipped) {
      db.prepare(
        `INSERT INTO fixed_cost_adjustments
           (source_kind, source_id, due_date, owner_id, skipped, override_amount, version, created_at, updated_at)
         VALUES (?, ?, ?, ?, 1, NULL, 1, ?, ?)`,
      ).run(sk, target.sourceId, target.due, memberId, now, now);
    }
  } catch {
    /* 旧库缺 fixed_cost_adjustments：镜像失败不影响本模块状态 */
  }
}

function actionView(
  db: Db,
  target: ActionTarget,
  memberId: string,
  row: OccurrenceRow | null,
): FinanceCalendarOccurrence {
  const adjustment = target.descriptor
    ? loadAdjustment(db, target.descriptor.kind, target.descriptor.source_id, target.descriptor.occurrence_date)
    : null;
  const links = row ? getLinks(db, target.scopeOwner, target.key) : [];
  return buildOccurrenceView({
    descriptor: target.descriptor,
    row,
    adjustment,
    links,
    memberId,
    today: shanghaiYmd(),
  });
}

function currentConfirmedResult(
  db: Db,
  target: ActionTarget,
  memberId: string,
  row: OccurrenceRow,
  replayed: boolean,
  warnings: string[] = [],
): OccurrenceActionResult {
  const links = getLinks(db, target.scopeOwner, target.key);
  const visibleLinks = row.owner_id === memberId ? links.map((l) => l.txn_id) : [];
  return {
    ok: true,
    replayed,
    occurrence: actionView(db, target, memberId, row),
    linked_txn_ids: visibleLinks,
    mode: links.length > 0 ? 'linked' : 'handled',
    warnings,
  };
}

function validateLinkIds(
  db: Db,
  memberId: string,
  target: ActionTarget,
  ids: string[],
  descriptor: SourceOccurrence,
): TxnRow[] {
  const txns: TxnRow[] = [];
  for (const id of ids) {
    const txn = db
      .prepare(
        `SELECT id, owner_id, amount, type, category, kind, note, counterparty, confirm_status, occurred_at
           FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
      )
      .get(id, memberId) as TxnRow | undefined;
    if (!txn) throw new HttpError(404, 'txn_not_found', '流水不存在或不属于当前成员', { txn_id: id });
    const compat = txnCompatible(descriptor.kind, txn);
    if (!compat.ok) throw new HttpError(400, 'txn_incompatible', compat.message, { txn_id: id });
    const link = db
      .prepare(`SELECT scope_owner_id, occurrence_key FROM finance_calendar_links WHERE txn_id = ?`)
      .get(id) as { scope_owner_id: string; occurrence_key: string } | undefined;
    if (link && !(link.scope_owner_id === target.scopeOwner && link.occurrence_key === target.key)) {
      throw new HttpError(409, 'txn_already_linked', '该流水已关联到另一期发生项，不能重复使用', {
        txn_id: id,
        occurrence_key: link.occurrence_key,
      });
    }
    txns.push(txn);
  }
  return txns;
}

function linkWarnings(txns: TxnRow[], descriptor: SourceOccurrence, effective: number): string[] {
  const warnings: string[] = [];
  if (txns.length === 0) return warnings;
  const sum = txns.reduce((acc, t) => acc + Math.round((Number(t.amount) || 0) * 100), 0);
  if (sum !== effective) warnings.push('amount_mismatch');
  const outOfCycle = txns.some((t) => {
    const date = txnYmd(t.occurred_at);
    return !date || Math.abs(dayDiff(date, descriptor.occurrence_date)) > CANDIDATE_WINDOW_DAYS;
  });
  if (outOfCycle) warnings.push('outside_cycle');
  if (txns.some((t) => t.confirm_status !== 'confirmed')) warnings.push('linked_txn_pending');
  return warnings;
}

function sameIdSet(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false;
  const sa = [...a].sort();
  const sb = [...b].sort();
  return sa.every((v, i) => v === sb[i]);
}

/* -------------------------------------------------------------------------- */
/* 动作：确认（已付）/ 跳过 / 恢复 / 解除关联                                  */
/* -------------------------------------------------------------------------- */

/** POST /api/finance-calendar/occurrences/:key/confirm —— 确认一期「已付/已到账」。 */
export function confirmOccurrence(db: Db, memberId: string, rawKey: string, rawBody: unknown): OccurrenceActionResult {
  ensureFinanceCalendarSchema(db);
  const target = resolveActionTarget(db, memberId, rawKey);
  const body = parseConfirmBody(rawBody);
  const fingerprint = fingerprintOf('confirm', memberId, target.key, asObject(rawBody));
  const cached = lookupIdempotent(db, memberId, body.idempotencyKey, fingerprint);
  if (cached) return { ...(cached as OccurrenceActionResult), replayed: true };

  const descriptor = target.descriptor;
  if (!descriptor) throw new HttpError(409, 'source_unavailable', '来源已停用或删除，不能确认；已有确认可解除关联');
  const adjustment = loadAdjustment(db, descriptor.kind, descriptor.source_id, descriptor.occurrence_date);
  const row = target.storedRow;
  const links = row ? getLinks(db, target.scopeOwner, target.key) : [];
  const existingIds = links.map((l) => l.txn_id);
  const eff = effectiveCents(descriptor, adjustment);

  if (!row && adjustment?.skipped) {
    throw new HttpError(409, 'occurrence_skipped', '本期已被跳过，请先恢复（unskip）再确认', {
      occurrence: actionView(db, target, memberId, null),
    });
  }

  if (row?.status === 'confirmed') {
    if (row.owner_id === memberId) {
      // 重复点击：不带新流水集合，或显式流水集合与已关联完全一致 → 原样返回，不重复写。
      if (!body.hasExplicitTxn || sameIdSet(body.txnIds, existingIds)) {
        return currentConfirmedResult(db, target, memberId, row, true);
      }
      throw new HttpError(409, 'already_confirmed', '本期已确认；如需更换或追加关联流水，请先调用 unmatch', {
        occurrence: actionView(db, target, memberId, row),
      });
    }
    // 共享订阅期已被其他成员确认：本人无显式流水时幂等返回（看不到对方的流水）；
    // 带显式流水时一律 409，既不追加关联，也不对他人流水做存在性探测。
    if (!body.hasExplicitTxn) return currentConfirmedResult(db, target, memberId, row, true);
    throw new HttpError(409, 'already_confirmed', '本期已由其他成员确认，不能再关联或更换流水', {
      occurrence: actionView(db, target, memberId, row),
    });
  }
  if (row?.status === 'skipped') {
    throw new HttpError(409, 'occurrence_skipped', '本期已被跳过，请先恢复（unskip）再确认', {
      occurrence: actionView(db, target, memberId, row),
    });
  }
  assertExpectedVersion(row, body.expectedVersion);

  /* ---- 解析要关联的流水 ---- */
  let linkIds: string[] = [];
  let mode: 'linked' | 'handled' = 'handled';
  let linkedTxns: TxnRow[] = [];
  if (body.hasExplicitTxn) {
    linkedTxns = validateLinkIds(db, memberId, target, body.txnIds, descriptor);
    linkIds = body.txnIds;
    mode = 'linked';
  } else if (body.mode === 'handled') {
    linkIds = [];
    mode = 'handled';
  } else {
    const candidates = findCandidates(db, memberId, descriptor, eff, target.key, target.scopeOwner);
    if (candidates.length > 1) {
      throw new HttpError(409, 'ambiguous_match', '找到多笔可能的流水，请明确选择一笔，或选择「仅标已处理」', {
        occurrence_key: target.key,
        candidates,
      });
    }
    if (candidates.length === 1) {
      const only = candidates[0]!.txn_id;
      linkedTxns = validateLinkIds(db, memberId, target, [only], descriptor);
      linkIds = [only];
      mode = 'linked';
    } else if (body.mode === 'link') {
      throw new HttpError(409, 'no_matching_transaction', '未找到可匹配的流水', { occurrence_key: target.key });
    } else {
      linkIds = [];
      mode = 'handled';
    }
  }
  const warnings = linkWarnings(linkedTxns, descriptor, eff);

  /* ---- 币种：保留原币；非 CNY 缺汇率则标记 missing ---- */
  const currency = body.currency ?? descriptor.currency;
  let fxRate = body.fxRate ?? null;
  if (currency === 'CNY') fxRate = null;
  else if (body.currency === undefined && currency !== 'CNY' && fxRate === null) fxRate = null;

  const now = nowIso();
  const tx = db.transaction((): OccurrenceActionResult => {
    upsertOccurrence(db, {
      scopeOwner: target.scopeOwner,
      key: target.key,
      memberId,
      kind: descriptor.kind,
      sourceId: descriptor.source_id,
      due: descriptor.occurrence_date,
      status: 'confirmed',
      amountCents: eff,
      currency,
      fxRate,
      note: body.note ?? null,
      now,
    });
    for (const txnId of linkIds) {
      db.prepare(
        `INSERT INTO finance_calendar_links (scope_owner_id, occurrence_key, txn_id, member_id, created_at)
         VALUES (?, ?, ?, ?, ?)`,
      ).run(target.scopeOwner, target.key, txnId, memberId, now);
    }
    const updated = getOccurrenceRow(db, target.scopeOwner, target.key);
    if (!updated) throw new HttpError(500, 'internal', '确认写入失败');
    const result: OccurrenceActionResult = {
      ok: true,
      replayed: false,
      occurrence: actionView(db, target, memberId, updated),
      linked_txn_ids: linkIds,
      mode,
      warnings,
    };
    saveIdempotent(db, memberId, body.idempotencyKey, fingerprint, result);
    return result;
  });
  return tx();
}

/** POST /api/finance-calendar/occurrences/:key/skip —— 跳过本期（后续各期不受影响）。 */
export function skipOccurrence(db: Db, memberId: string, rawKey: string, rawBody: unknown): OccurrenceActionResult {
  ensureFinanceCalendarSchema(db);
  const target = resolveActionTarget(db, memberId, rawKey);
  const body = parseStateBody(rawBody);
  const fingerprint = fingerprintOf('skip', memberId, target.key, asObject(rawBody));
  const cached = lookupIdempotent(db, memberId, body.idempotencyKey, fingerprint);
  if (cached) return { ...(cached as OccurrenceActionResult), replayed: true };

  const descriptor = target.descriptor;
  const adjustment = descriptor ? loadAdjustment(db, descriptor.kind, descriptor.source_id, descriptor.occurrence_date) : null;
  const row = target.storedRow;
  const status: FinanceCalendarStatus = row ? row.status : adjustment?.skipped ? 'skipped' : 'pending';

  if (status === 'confirmed') {
    throw new HttpError(409, 'already_confirmed', '本期已确认，不能跳过；如需跳过请先解除关联（unmatch）', {
      occurrence: actionView(db, target, memberId, row),
    });
  }
  if (status === 'skipped') {
    const current = actionView(db, target, memberId, row);
    return { ok: true, replayed: true, occurrence: current };
  }
  if (!descriptor) throw new HttpError(409, 'source_unavailable', '来源已停用或删除，不能跳过');
  assertExpectedVersion(row, body.expectedVersion);

  const eff = effectiveCents(descriptor, adjustment);
  const now = nowIso();
  const tx = db.transaction((): OccurrenceActionResult => {
    upsertOccurrence(db, {
      scopeOwner: target.scopeOwner,
      key: target.key,
      memberId,
      kind: descriptor.kind,
      sourceId: descriptor.source_id,
      due: descriptor.occurrence_date,
      status: 'skipped',
      amountCents: eff,
      currency: descriptor.currency,
      fxRate: null,
      note: null,
      now,
    });
    mirrorAdjustmentSkipped(db, target, true, memberId, now);
    const updated = getOccurrenceRow(db, target.scopeOwner, target.key);
    if (!updated) throw new HttpError(500, 'internal', '跳过写入失败');
    const result: OccurrenceActionResult = { ok: true, replayed: false, occurrence: actionView(db, target, memberId, updated) };
    saveIdempotent(db, memberId, body.idempotencyKey, fingerprint, result);
    return result;
  });
  return tx();
}

/** POST /api/finance-calendar/occurrences/:key/unskip —— 恢复本期为待处理。 */
export function unskipOccurrence(db: Db, memberId: string, rawKey: string, rawBody: unknown): OccurrenceActionResult {
  ensureFinanceCalendarSchema(db);
  const target = resolveActionTarget(db, memberId, rawKey);
  const body = parseStateBody(rawBody);
  const fingerprint = fingerprintOf('unskip', memberId, target.key, asObject(rawBody));
  const cached = lookupIdempotent(db, memberId, body.idempotencyKey, fingerprint);
  if (cached) return { ...(cached as OccurrenceActionResult), replayed: true };

  const descriptor = target.descriptor;
  const adjustment = descriptor ? loadAdjustment(db, descriptor.kind, descriptor.source_id, descriptor.occurrence_date) : null;
  const row = target.storedRow;
  const status: FinanceCalendarStatus = row ? row.status : adjustment?.skipped ? 'skipped' : 'pending';
  const adjSkipped = !!adjustment?.skipped;

  if (status !== 'skipped' && !adjSkipped) {
    if (!descriptor) throw new HttpError(404, 'occurrence_not_found', '未找到该期发生项');
    return { ok: true, replayed: true, occurrence: actionView(db, target, memberId, row) };
  }
  if (!descriptor) throw new HttpError(409, 'source_unavailable', '来源已停用或删除，无法恢复');
  assertExpectedVersion(row, body.expectedVersion);

  const eff = effectiveCents(descriptor, adjustment);
  const now = nowIso();
  const tx = db.transaction((): OccurrenceActionResult => {
    upsertOccurrence(db, {
      scopeOwner: target.scopeOwner,
      key: target.key,
      memberId,
      kind: descriptor.kind,
      sourceId: descriptor.source_id,
      due: descriptor.occurrence_date,
      status: 'pending',
      amountCents: eff,
      currency: descriptor.currency,
      fxRate: null,
      note: null,
      now,
    });
    mirrorAdjustmentSkipped(db, target, false, memberId, now);
    const updated = getOccurrenceRow(db, target.scopeOwner, target.key);
    if (!updated) throw new HttpError(500, 'internal', '恢复写入失败');
    const result: OccurrenceActionResult = { ok: true, replayed: false, occurrence: actionView(db, target, memberId, updated) };
    saveIdempotent(db, memberId, body.idempotencyKey, fingerprint, result);
    return result;
  });
  return tx();
}

/** POST /api/finance-calendar/occurrences/:key/unmatch —— 解除本期全部关联并恢复待处理；原交易完全不动。 */
export function unmatchOccurrence(db: Db, memberId: string, rawKey: string, rawBody: unknown): OccurrenceActionResult {
  ensureFinanceCalendarSchema(db);
  const target = resolveActionTarget(db, memberId, rawKey);
  const body = parseStateBody(rawBody);
  const fingerprint = fingerprintOf('unmatch', memberId, target.key, asObject(rawBody));
  const cached = lookupIdempotent(db, memberId, body.idempotencyKey, fingerprint);
  if (cached) return { ...(cached as OccurrenceActionResult), replayed: true };

  const row = target.storedRow;
  if (!row || row.status !== 'confirmed') {
    if (!target.descriptor) throw new HttpError(404, 'occurrence_not_found', '未找到该期发生项');
    return { ok: true, replayed: true, occurrence: actionView(db, target, memberId, row), unlinked_txn_ids: [] };
  }
  if (row.scope_owner_id === SHARED_SCOPE && row.owner_id !== memberId) {
    throw new HttpError(403, 'forbidden', '仅确认该共享订阅期的成员可以解除关联');
  }
  assertExpectedVersion(row, body.expectedVersion);

  const oldLinks = getLinks(db, target.scopeOwner, target.key);
  const unlinked = oldLinks.map((l) => l.txn_id);
  const now = nowIso();
  const tx = db.transaction((): OccurrenceActionResult => {
    db.prepare(`DELETE FROM finance_calendar_links WHERE scope_owner_id = ? AND occurrence_key = ?`).run(
      target.scopeOwner,
      target.key,
    );
    upsertOccurrence(db, {
      scopeOwner: target.scopeOwner,
      key: target.key,
      memberId,
      kind: target.kind,
      sourceId: target.sourceId,
      due: target.due,
      status: 'pending',
      amountCents: null,
      currency: 'CNY',
      fxRate: null,
      note: null,
      now,
    });
    const updated = getOccurrenceRow(db, target.scopeOwner, target.key);
    if (!updated) throw new HttpError(500, 'internal', '解除关联写入失败');
    const result: OccurrenceActionResult = {
      ok: true,
      replayed: false,
      occurrence: actionView(db, target, memberId, updated),
      unlinked_txn_ids: unlinked,
    };
    saveIdempotent(db, memberId, body.idempotencyKey, fingerprint, result);
    return result;
  });
  return tx();
}

/* 供测试/其他模块引用的纯函数与常量 */
export const __internals = {
  addMonthsClamped,
  subscriptionDates,
  recurringDates,
  loanDates,
  recurringKindOf,
  isRefundRow,
  isTransferRow,
  CANDIDATE_WINDOW_DAYS,
};
