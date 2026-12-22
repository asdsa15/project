/**
 * LifeOS v1.7 P1.3 · 未来 N 天固定开销（GET /api/fixed-costs/upcoming?days=30）与「本次扣款调整」
 *
 * 口径（与 docs/v17/CONTRACT.md §二.3、方案 §7.5 对齐）：
 *  - 窗口：from = 北京今日，to = from + (days-1)，闭区间；days 默认 30，取值 1..90。
 *  - 来源：全部启用中的订阅（subscriptions 为家庭共享表、无 owner_id 列；若将来按成员归属则只取
 *    owner_id = 当前成员或 NULL 的行）+ 当前成员自己的启用中「支出」周期规则（recurring_rules，type='expense'）。
 *    周期收入规则不是固定开销，不列入。
 *  - 展开：订阅按 billing_cycle（weekly +7 天；monthly/quarterly/yearly 按锚点日加 1/3/12 个月，短月夹到月末，
 *    例如锚点 31 日 → 2 月取 28/29 日，3 月仍回到 31 日，不漂移）；周期规则按月、day_of_month 同样短月夹到月末。
 *    无法解析的周期（未知 billing_cycle / day_of_month 非 1..31 整数 / 无法解析的日期）直接跳过，不做猜测。
 *  - 逾期回看：除窗口内到期项外，还包含 [today-31 天, today-1] 内尚未匹配到账的发生项（用于 overdue 状态与
 *    短月/补缴核对）；回看固定 31 天，不随 days 变化，避免 days=1 时丢逾期项，也避免陈旧锚点刷屏。
 *  - status：先看调整：被「跳过一次」→ skipped（不计入 expected/charged/overdue 合计）；
 *    否则该到期日存在「同成员(owner_id=当前成员)、未删除、type='expense'、非内部划转(kind='transfer')、
 *    北京发生日与到期日相差 ≤1 天、金额（分）等于生效金额（覆盖金额 ?? 默认金额）」的流水 → charged；
 *    否则 due_date < 今天 → overdue；否则 expected。
 *  - 金额：分四舍五入后以元为单位输出（两位小数精度；JSON number 不保留末尾 0）。item.amount = 生效金额，
 *    item.base_amount = 规则默认金额。
 *  - 可选 today=YYYY-MM-DD：仅供离线验收固定“今天”，App 不传。
 *
 * 「某一次扣款」的调整（v1.7 P1.3 追加，POST /api/fixed-costs/adjustments）：
 *  - 稳定 occurrence 键 = `<subscription|recurring>:<source_id>:<YYYY-MM-DD 扣款日>`（即 item.key）。
 *  - 只写预测调整表 fixed_cost_adjustments（跳过本次 skipped / 改当次金额 override_amount / 撤销恢复默认），
 *    绝不修改 subscriptions、recurring_rules 的默认金额，绝不向 transactions / ledger 插入真实交易。
 *  - 乐观锁：每次写必须带 expected_version（= 当前 adjustment_version，无调整=0），不符 → 409 version_conflict。
 *  - 幂等：可带 idempotency_key；首次成功响应存 fixed_cost_adjustment_requests，同 key 同请求重放返回首次结果
 *    （replayed=true），不重复写/不重复递增 version；同 key 不同请求 → 409 idempotency_conflict。
 *  - 归属：订阅为家庭共享，任一成员可调且全家庭可见；周期规则仅 owner 本人可调（他人 403）。
 *  - 「两规则命中同一扣款」：GET upcoming 对同一天到期且金额相同或标题相近的非跳过项标注 possible_duplicates，
 *    并在顶层 duplicate_groups 给出提示；只提示、不自动合并、不改变合计。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb, nowIso } from '../../db/index.js';
import { HttpError, validDay } from '../../lib/sync.js';
import { shanghaiToday } from '../../lib/recurring.js';

const DAY_MS = 86_400_000;
/** 逾期回看天数（固定值，见文件头注释）。 */
const OVERDUE_LOOKBACK_DAYS = 31;
/** 当次改价上限：9,999,999.99 元。 */
const MAX_AMOUNT_CENTS = 999_999_999;

type SourceKind = 'subscription' | 'recurring';
type FixedCostStatus = 'expected' | 'charged' | 'overdue' | 'skipped';
type FixedCostItem = {
  key: string;
  kind: SourceKind;
  source_id: string;
  title: string;
  /** 生效金额（元）：改当次金额后为覆盖值，否则为规则默认金额。 */
  amount: number;
  /** 规则默认金额（元）。 */
  base_amount: number;
  due_date: string;
  status: FixedCostStatus;
  skipped: boolean;
  adjustment_version: number;
  possible_duplicate: boolean;
  possible_duplicates: string[];
};

type PendingItem = { key: string; kind: SourceKind; sourceId: string; title: string; baseCents: number; due: string };

type DuplicateGroup = {
  due_date: string;
  keys: [string, string];
  reason: 'same_amount' | 'similar_title' | 'same_amount_and_title';
  message: string;
};

type SubscriptionRow = {
  id: string;
  name: string;
  amount: number;
  billing_cycle: string;
  next_billing_date: string;
  is_active: number;
  deleted_at: string | null;
};
type RecurringRuleRow = {
  id: string;
  owner_id: string;
  name: string;
  amount: number;
  type: string;
  day_of_month: number;
  start_date: string;
  end_date: string | null;
  is_active: number;
  deleted_at: string | null;
};

type AdjustmentRow = {
  source_kind: SourceKind;
  source_id: string;
  due_date: string;
  owner_id: string;
  skipped: number;
  override_amount: number | null;
  version: number;
  created_at: string;
  updated_at: string;
};

type AdjustmentView = {
  key: string;
  kind: SourceKind;
  source_id: string;
  due_date: string;
  skipped: boolean;
  override_amount: number | null;
  default_amount: number;
  effective_amount: number;
  version: number;
  updated_at: string;
};

type AdjustResult = { adjustment: AdjustmentView; replayed: boolean };

function ymdUtc(ymd: string): number {
  return Date.parse(`${ymd}T00:00:00.000Z`);
}
function addDays(ymd: string, n: number): string {
  return new Date(ymdUtc(ymd) + n * DAY_MS).toISOString().slice(0, 10);
}
function dayDiff(a: string, b: string): number {
  return Math.round((ymdUtc(a) - ymdUtc(b)) / DAY_MS);
}
function pad2(n: number): string {
  return String(n).padStart(2, '0');
}
function daysInMonth(y: number, m: number): number {
  // m 为 1..12；Date.UTC 的第 0 日为上月最后一天
  return new Date(Date.UTC(y, m, 0)).getUTCDate();
}
/** 锚点日 + N 个月（短月夹到月末；每期都从锚点计算，保持锚点日）。 */
function addMonthsClamped(anchor: string, months: number): string {
  const y0 = Number(anchor.slice(0, 4));
  const m0 = Number(anchor.slice(5, 7));
  const d0 = Number(anchor.slice(8, 10));
  const total = y0 * 12 + (m0 - 1) + months;
  const y = Math.floor(total / 12);
  const m = (total - y * 12) + 1;
  const d = Math.min(d0, daysInMonth(y, m));
  return `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
}

/** 分（整数）。非有限/非法金额返回 null → 该来源跳过。 */
function toCents(amount: unknown): number | null {
  const n = Number(amount);
  if (!Number.isFinite(n)) return null;
  return Math.round(n * 100);
}

const BILLING_CYCLES: Record<string, { days?: number; months?: number }> = {
  weekly: { days: 7 },
  monthly: { months: 1 },
  quarterly: { months: 3 },
  yearly: { months: 12 },
};

/** 订阅按锚点 next_billing_date 与 billing_cycle 展开，产出 [lower, to] 内的到期日。无法解析的周期不产出任何项。 */
function subscriptionOccurrences(anchor: string, cycle: string, lower: string, to: string): string[] {
  const spec = BILLING_CYCLES[cycle];
  if (!spec) return []; // 未知周期：跳过（不猜测）
  const out: string[] = [];
  if (spec.days) {
    // 从 lower 前最近的一期开始，最多再走 600 期（覆盖 90 天窗口绰绰有余）
    let k = Math.max(0, Math.floor(dayDiff(lower, anchor) / spec.days));
    for (let n = 0; n < 600; n++, k++) {
      const due = addDays(anchor, spec.days * k);
      if (due > to) break;
      if (due >= lower) out.push(due);
    }
  } else {
    const months = spec.months as number;
    const ay = Number(anchor.slice(0, 4));
    const am = Number(anchor.slice(5, 7));
    const ly = Number(lower.slice(0, 4));
    const lm = Number(lower.slice(5, 7));
    // 从 lower 所在月的前一期开始（最多再走 600 期）
    let k = Math.max(0, Math.ceil(((ly - ay) * 12 + (lm - am)) / months) - 1);
    for (let n = 0; n < 600; n++, k++) {
      const due = addMonthsClamped(anchor, months * k);
      if (due > to) break;
      if (due >= lower) out.push(due);
    }
  }
  return out;
}

/** 周期规则：每月 day_of_month（短月夹到月末），限定在 start_date..end_date 内。无法解析的规则不产出任何项。 */
function recurringOccurrences(rule: RecurringRuleRow, lower: string, to: string): string[] {
  const dom = Number(rule.day_of_month);
  if (!Number.isInteger(dom) || dom < 1 || dom > 31) return []; // 无法解析的 day_of_month：跳过
  if (typeof rule.start_date !== 'string' || !validDay(rule.start_date)) return [];
  if (rule.end_date !== null && rule.end_date !== '' && !validDay(rule.end_date)) return [];
  const end = rule.end_date && rule.end_date !== '' ? rule.end_date : null;
  const out: string[] = [];
  // 起始月 = max(start_date, lower) 所在月；更早的月份不可能产出 >= lower 且在有效期内的项。
  const begin = rule.start_date > lower ? rule.start_date : lower;
  let y = Number(begin.slice(0, 4));
  let m = Number(begin.slice(5, 7));
  for (let i = 0; i < 240; i++) {
    const d = Math.min(dom, daysInMonth(y, m));
    const due = `${String(y).padStart(4, '0')}-${pad2(m)}-${pad2(d)}`;
    if (due > to) break;
    if (due >= lower && due >= rule.start_date && (end === null || due <= end)) out.push(due);
    m++;
    if (m > 12) {
      m = 1;
      y++;
    }
  }
  return out;
}

/** 判断 due 是否为该订阅按锚点/周期展开出的某一期（用于写接口校验 occurrence 键真实存在）。 */
function subscriptionDueExists(sub: SubscriptionRow, due: string): boolean {
  const anchor = sub.next_billing_date;
  if (typeof anchor !== 'string' || !validDay(anchor) || due < anchor) return false;
  const spec = BILLING_CYCLES[String(sub.billing_cycle ?? '').trim().toLowerCase()];
  if (!spec) return false;
  if (spec.days) return dayDiff(due, anchor) % spec.days === 0;
  const months = spec.months as number;
  const ay = Number(anchor.slice(0, 4));
  const am = Number(anchor.slice(5, 7));
  const dy = Number(due.slice(0, 4));
  const dm = Number(due.slice(5, 7));
  const k0 = Math.floor(((dy - ay) * 12 + (dm - am)) / months);
  for (let k = Math.max(0, k0 - 2); k <= k0 + 2; k++) {
    if (addMonthsClamped(anchor, months * k) === due) return true;
  }
  return false;
}

/** 判断 due 是否为该周期规则（day_of_month 夹月末、start/end 范围内）的一期。 */
function recurringDueExists(rule: RecurringRuleRow, due: string): boolean {
  const dom = Number(rule.day_of_month);
  if (!Number.isInteger(dom) || dom < 1 || dom > 31) return false;
  if (typeof rule.start_date !== 'string' || !validDay(rule.start_date) || due < rule.start_date) return false;
  if (rule.end_date !== null && rule.end_date !== '' && (!validDay(rule.end_date) || due > rule.end_date)) return false;
  const y = Number(due.slice(0, 4));
  const m = Number(due.slice(5, 7));
  const d = Number(due.slice(8, 10));
  return d === Math.min(dom, daysInMonth(y, m));
}

/** 解析 occurrence 键 `<subscription|recurring>:<source_id>:<YYYY-MM-DD>`；source_id 允许含冒号。 */
function parseOccurrenceKey(raw: string): { kind: SourceKind; sourceId: string; due: string } | null {
  const first = raw.indexOf(':');
  const last = raw.lastIndexOf(':');
  if (first <= 0 || last <= first + 1) return null;
  const kind = raw.slice(0, first);
  if (kind !== 'subscription' && kind !== 'recurring') return null;
  const sourceId = raw.slice(first + 1, last);
  const due = raw.slice(last + 1);
  if (!sourceId || !validDay(due)) return null;
  return { kind, sourceId, due };
}

function tableColumns(table: string): Set<string> {
  const rows = getDb().prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
  return new Set(rows.map((r) => r.name));
}

function parseDays(raw: unknown): number | null {
  if (raw === undefined) return 30;
  let n: number;
  if (typeof raw === 'number') n = raw;
  else if (typeof raw === 'string' && /^[1-9]\d*$/.test(raw.trim())) n = Number(raw.trim());
  else return null;
  return Number.isInteger(n) && n >= 1 && n <= 90 ? n : null;
}

/** 标题归一化：小写、去掉空白/标点/符号，用于“相近标题”判定。 */
function normalizeTitle(s: string): string {
  return s.toLowerCase().replace(/[\s\p{P}\p{S}]/gu, '');
}
function bigrams(s: string): Set<string> {
  const out = new Set<string>();
  for (let i = 0; i + 1 < s.length; i++) out.add(s.slice(i, i + 2));
  return out;
}
function dice(a: Set<string>, b: Set<string>): number {
  if (a.size === 0 || b.size === 0) return 0;
  let inter = 0;
  for (const g of a) if (b.has(g)) inter++;
  return (2 * inter) / (a.size + b.size);
}
/** 标题相近：归一化后相等 / 短串被长串包含（≥2 字，如“视频会员”⊂“视频会员自动续费”）/ 字符二元组 Dice ≥ 0.6。 */
function titleSimilar(a: string, b: string): boolean {
  const na = normalizeTitle(a);
  const nb = normalizeTitle(b);
  if (!na || !nb) return false;
  if (na === nb) return true;
  const short = na.length <= nb.length ? na : nb;
  const long = na.length <= nb.length ? nb : na;
  if (short.length >= 2 && long.includes(short)) return true;
  return dice(bigrams(na), bigrams(nb)) >= 0.6;
}

/**
 * 「两规则命中同一扣款」提示：同一天到期，且生效金额（分）相等 或 标题相近；只标注、不合并、不改合计。
 * skipped 项不参与提示。返回 pair 形式的 duplicate_groups，并在每个 item 上写 possible_duplicates。
 */
function markDuplicateHints(items: FixedCostItem[]): DuplicateGroup[] {
  const groups: DuplicateGroup[] = [];
  const dupMap = new Map<string, string[]>();
  const addDup = (k: string, other: string): void => {
    const arr = dupMap.get(k);
    if (arr) arr.push(other);
    else dupMap.set(k, [other]);
  };
  for (let i = 0; i < items.length; i++) {
    const a = items[i] as FixedCostItem;
    if (a.skipped) continue;
    for (let j = i + 1; j < items.length; j++) {
      const b = items[j] as FixedCostItem;
      if (b.skipped) continue;
      if (a.due_date !== b.due_date) continue;
      const sameAmount = toCents(a.amount) === toCents(b.amount);
      const sameTitle = titleSimilar(a.title, b.title);
      if (!sameAmount && !sameTitle) continue;
      const reason = sameAmount && sameTitle ? 'same_amount_and_title' : sameAmount ? 'same_amount' : 'similar_title';
      const basis = sameAmount && sameTitle ? '金额相同且标题相近' : sameAmount ? '金额相同' : '标题相近';
      groups.push({
        due_date: a.due_date,
        keys: [a.key, b.key],
        reason,
        message: `${a.due_date} 可能命中同一笔扣款：「${a.title}」与「${b.title}」${basis}，请确认是否只算一次（清单不自动合并）`,
      });
      addDup(a.key, b.key);
      addDup(b.key, a.key);
    }
  }
  for (const item of items) {
    const arr = dupMap.get(item.key) ?? [];
    item.possible_duplicates = arr;
    item.possible_duplicate = arr.length > 0;
  }
  return groups;
}

/** 幂等建表：与 schema.sql 中的定义一致（老库即使未重新执行最新 schema 也能自洽）。 */
function ensureAdjustmentTables(): void {
  getDb().exec(`
    CREATE TABLE IF NOT EXISTS fixed_cost_adjustments (
      source_kind      TEXT NOT NULL CHECK (source_kind IN ('subscription','recurring')),
      source_id        TEXT NOT NULL,
      due_date         TEXT NOT NULL,
      owner_id         TEXT NOT NULL,
      skipped          INTEGER NOT NULL DEFAULT 0 CHECK (skipped IN (0,1)),
      override_amount  REAL,
      version          INTEGER NOT NULL DEFAULT 1,
      created_at       TEXT NOT NULL,
      updated_at       TEXT NOT NULL,
      PRIMARY KEY (source_kind, source_id, due_date)
    );
    CREATE INDEX IF NOT EXISTS ix_fixed_cost_adjustments_owner ON fixed_cost_adjustments(owner_id);
    CREATE TABLE IF NOT EXISTS fixed_cost_adjustment_requests (
      owner_id         TEXT NOT NULL,
      idempotency_key  TEXT NOT NULL,
      fingerprint      TEXT NOT NULL,
      response_json    TEXT NOT NULL,
      created_at       TEXT NOT NULL,
      PRIMARY KEY (owner_id, idempotency_key)
    );
  `);
}

function adjustmentView(row: AdjustmentRow, defaultCents: number): AdjustmentView {
  const overrideCents = row.override_amount === null || row.override_amount === undefined ? null : toCents(row.override_amount);
  const effectiveCents = overrideCents !== null ? overrideCents : defaultCents;
  return {
    key: `${row.source_kind}:${row.source_id}:${row.due_date}`,
    kind: row.source_kind,
    source_id: row.source_id,
    due_date: row.due_date,
    skipped: row.skipped === 1,
    override_amount: overrideCents === null ? null : overrideCents / 100,
    default_amount: defaultCents / 100,
    effective_amount: effectiveCents / 100,
    version: row.version,
    updated_at: row.updated_at,
  };
}

const adjustBodySchema = z.object({
  key: z.string({ required_error: 'key 不能为空', invalid_type_error: 'key 必须为字符串' }).trim().min(1, 'key 不能为空').max(200, 'key 过长'),
  action: z.enum(['skip', 'set_amount', 'restore'], {
    errorMap: () => ({ message: 'action 只能为 skip / set_amount / restore' }),
  }),
  amount: z
    .number({ invalid_type_error: 'amount 必须为数字（单位：元）' })
    .finite('amount 必须为有限数字')
    .optional(),
  expected_version: z
    .number({ required_error: 'expected_version 不能为空', invalid_type_error: 'expected_version 必须为整数' })
    .int('expected_version 必须为整数')
    .min(0, 'expected_version 不能小于 0'),
  idempotency_key: z.string({ invalid_type_error: 'idempotency_key 必须为字符串' }).trim().min(1, 'idempotency_key 不能为空').max(128, 'idempotency_key 过长').optional(),
});

export function registerFixedCostRoutes(app: FastifyInstance): void {
  // ===================================================================================
  // GET /api/fixed-costs/upcoming?days=30[&today=YYYY-MM-DD]
  // ===================================================================================
  app.get('/api/fixed-costs/upcoming', async (req) => {
    const member = req.member;
    const q = (req.query ?? {}) as Record<string, unknown>;

    const days = parseDays(q.days);
    if (days === null) throw new HttpError(400, 'invalid_query', 'days 必须为 1..90 的整数');
    let today = shanghaiToday(new Date()).ymd;
    if (q.today !== undefined) {
      if (typeof q.today !== 'string' || !validDay(q.today)) {
        throw new HttpError(400, 'invalid_query', 'today 必须为 YYYY-MM-DD 格式的合法日期');
      }
      today = q.today;
    }
    const from = today;
    const to = addDays(today, days - 1);
    const lower = addDays(today, -OVERDUE_LOOKBACK_DAYS);

    const db = getDb();
    ensureAdjustmentTables();
    const pending: PendingItem[] = [];

    // ---- 1) 订阅（家庭共享；若将来有 owner_id 列，则取自己的 + 历史无主共享行） ----
    const subCols = tableColumns('subscriptions');
    const subOwnerFilter = subCols.has('owner_id') ? ' AND (owner_id = ? OR owner_id IS NULL)' : '';
    const subRows = db
      .prepare(`SELECT * FROM subscriptions WHERE deleted_at IS NULL AND is_active = 1${subOwnerFilter}`)
      .all(...(subCols.has('owner_id') ? [member.id] : [])) as SubscriptionRow[];
    for (const sub of subRows) {
      const cents = toCents(sub.amount);
      if (cents === null) continue;
      if (typeof sub.next_billing_date !== 'string' || !validDay(sub.next_billing_date)) continue;
      const cycle = String(sub.billing_cycle ?? '').trim().toLowerCase();
      for (const due of subscriptionOccurrences(sub.next_billing_date, cycle, lower, to)) {
        pending.push({
          baseCents: cents,
          key: `subscription:${sub.id}:${due}`,
          kind: 'subscription',
          sourceId: sub.id,
          title: sub.name,
          due,
        });
      }
    }

    // ---- 2) 当前成员自己的周期规则（仅支出；周期收入不是固定开销） ----
    const ruleRows = db
      .prepare(
        `SELECT * FROM recurring_rules
          WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1 AND type = 'expense'`,
      )
      .all(member.id) as RecurringRuleRow[];
    for (const rule of ruleRows) {
      const cents = toCents(rule.amount);
      if (cents === null) continue;
      for (const due of recurringOccurrences(rule, lower, to)) {
        pending.push({
          baseCents: cents,
          key: `recurring:${rule.id}:${due}`,
          kind: 'recurring',
          sourceId: rule.id,
          title: rule.name,
          due,
        });
      }
    }

    // ---- 3) 读取本次调整（订阅=家庭共享；周期规则=仅自己的规则） ----
    const subIds = new Set(subRows.map((s) => s.id));
    const ownRuleIds = new Set(ruleRows.map((r) => r.id));
    const adjRows = db.prepare('SELECT * FROM fixed_cost_adjustments').all() as AdjustmentRow[];
    const adjByKey = new Map<string, AdjustmentRow>();
    for (const a of adjRows) {
      const visible = a.source_kind === 'subscription' ? subIds.has(a.source_id) : ownRuleIds.has(a.source_id);
      if (visible) adjByKey.set(`${a.source_kind}:${a.source_id}:${a.due_date}`, a);
    }

    // ---- 4) 匹配实际支出流水 → charged / overdue / skipped ----
    // 北京发生日 = date(occurred_at, '+8 hours')（与 reports.ts 等既有口径一致）。
    // 同成员、未删除、type='expense'；kind='transfer'（内部划转/还信用卡）不是消费扣款，排除。
    const txRows = db
      .prepare(
        `SELECT id, amount, date(occurred_at, '+8 hours') AS bj_day
           FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL AND type = 'expense' AND kind <> 'transfer'
            AND date(occurred_at, '+8 hours') BETWEEN date(?, '-1 day') AND date(?, '+1 day')`,
      )
      .all(member.id, lower, to) as Array<{ id: string; amount: number; bj_day: string }>;
    const txCents = txRows
      .map((t) => ({ cents: toCents(t.amount), day: t.bj_day }))
      .filter((t): t is { cents: number; day: string } => t.cents !== null && typeof t.day === 'string');

    const items: FixedCostItem[] = [];
    let expectedCents = 0;
    let chargedCents = 0;
    let overdueCents = 0;
    let skippedCents = 0;
    let overdueCount = 0;
    let expectedCount = 0;
    let skippedCount = 0;

    for (const p of pending) {
      const adj = adjByKey.get(p.key);
      const overrideCents = adj && adj.override_amount !== null && adj.override_amount !== undefined ? toCents(adj.override_amount) : null;
      const effectiveCents = overrideCents !== null ? overrideCents : p.baseCents;
      const skipped = adj?.skipped === 1;
      const matched = txCents.some((t) => t.cents === effectiveCents && Math.abs(dayDiff(t.day, p.due)) <= 1);
      const status: FixedCostStatus = skipped ? 'skipped' : matched ? 'charged' : p.due < today ? 'overdue' : 'expected';
      const item: FixedCostItem = {
        key: p.key,
        kind: p.kind,
        source_id: p.sourceId,
        title: p.title,
        amount: effectiveCents / 100,
        base_amount: p.baseCents / 100,
        due_date: p.due,
        status,
        skipped,
        adjustment_version: adj?.version ?? 0,
        possible_duplicate: false,
        possible_duplicates: [],
      };
      items.push(item);
      if (status === 'skipped') {
        skippedCents += effectiveCents;
        skippedCount++;
      } else if (status === 'charged') chargedCents += effectiveCents;
      else if (status === 'overdue') {
        overdueCents += effectiveCents;
        overdueCount++;
      } else {
        expectedCents += effectiveCents;
        expectedCount++;
      }
    }

    items.sort(
      (a, b) =>
        a.due_date.localeCompare(b.due_date) ||
        a.kind.localeCompare(b.kind) ||
        a.title.localeCompare(b.title, 'zh-CN') ||
        a.key.localeCompare(b.key),
    );
    // 「两规则命中同一扣款」提示：排在排序之后，保证 possible_duplicates / duplicate_groups 顺序稳定。
    const duplicateGroups = markDuplicateHints(items);

    return {
      from,
      to,
      days,
      items,
      summary: {
        expected_total: expectedCents / 100,
        charged_total: chargedCents / 100,
        overdue_total: overdueCents / 100,
        overdue_count: overdueCount,
        expected_count: expectedCount,
        skipped_total: skippedCents / 100,
        skipped_count: skippedCount,
      },
      duplicate_groups: duplicateGroups,
    };
  });

  // ===================================================================================
  // POST /api/fixed-costs/adjustments —— 对「某一次」预期扣款：skip / set_amount / restore
  // 只写预测调整表，不写 transactions/ledger、不改规则默认金额。
  // ===================================================================================
  app.post('/api/fixed-costs/adjustments', async (req) => {
    const member = req.member;
    const parsed = adjustBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues[0]?.message ?? '请求体不合法');
    }
    const body = parsed.data;

    // ---- 金额校验（仅 set_amount 必须且只允许带 amount） ----
    let overrideCents: number | null = null;
    if (body.action === 'set_amount') {
      if (body.amount === undefined) {
        throw new HttpError(400, 'invalid_amount', 'action=set_amount 时 amount 必填（单位：元）');
      }
      const cents = Math.round(body.amount * 100);
      if (!Number.isFinite(cents) || cents <= 0 || cents > MAX_AMOUNT_CENTS) {
        throw new HttpError(400, 'invalid_amount', 'amount 必须大于 0 且不超过 9999999.99 元');
      }
      if (Math.abs(body.amount * 100 - cents) > 1e-6) {
        throw new HttpError(400, 'invalid_amount', 'amount 最多两位小数（单位：元）');
      }
      overrideCents = cents;
    } else if (body.amount !== undefined) {
      throw new HttpError(400, 'invalid_body', 'amount 仅在 action=set_amount 时允许携带');
    }

    const occ = parseOccurrenceKey(body.key);
    if (!occ) {
      throw new HttpError(400, 'invalid_key', 'key 格式非法，应为 <subscription|recurring>:<source_id>:<YYYY-MM-DD>');
    }

    const db = getDb();
    ensureAdjustmentTables();
    const idemKey = body.idempotency_key ?? null;
    const fingerprint = `${member.id}|${occ.kind}|${occ.sourceId}|${occ.due}|${body.action}|${overrideCents ?? ''}`;

    // ---- 幂等重放：同 key 同请求直接返回首次结果，不再校验版本/不再写 ----
    if (idemKey !== null) {
      const hit = db
        .prepare('SELECT fingerprint, response_json FROM fixed_cost_adjustment_requests WHERE owner_id = ? AND idempotency_key = ?')
        .get(member.id, idemKey) as { fingerprint: string; response_json: string } | undefined;
      if (hit) {
        if (hit.fingerprint !== fingerprint) {
          throw new HttpError(409, 'idempotency_conflict', '同一 idempotency_key 已被用于不同的调整请求');
        }
        const stored = JSON.parse(hit.response_json) as AdjustResult;
        return { ...stored, replayed: true };
      }
    }

    // ---- 来源存在性 / 归属 / 到期日真实性校验 ----
    let defaultCents: number;
    if (occ.kind === 'subscription') {
      const sub = db.prepare('SELECT * FROM subscriptions WHERE id = ? AND deleted_at IS NULL').get(occ.sourceId) as SubscriptionRow | undefined;
      if (!sub) throw new HttpError(404, 'occurrence_not_found', '该订阅不存在或已删除');
      // 兼容未来可能的按成员归属列：非空且不是当前成员 → 403；无 owner_id 列（当前）即家庭共享。
      const ownerCol = (sub as unknown as Record<string, unknown>)['owner_id'];
      if (typeof ownerCol === 'string' && ownerCol !== '' && ownerCol !== member.id) {
        throw new HttpError(403, 'forbidden', '只能操作自己家庭的共享订阅');
      }
      if (!subscriptionDueExists(sub, occ.due)) {
        throw new HttpError(404, 'occurrence_not_found', '该到期日不是此订阅的扣款日');
      }
      const cents = toCents(sub.amount);
      if (cents === null) throw new HttpError(404, 'occurrence_not_found', '订阅金额无效，无法调整');
      defaultCents = cents;
    } else {
      const rule = db.prepare('SELECT * FROM recurring_rules WHERE id = ? AND deleted_at IS NULL').get(occ.sourceId) as RecurringRuleRow | undefined;
      if (!rule) throw new HttpError(404, 'occurrence_not_found', '该周期规则不存在或已删除');
      if (rule.owner_id !== member.id) throw new HttpError(403, 'forbidden', '只能调整自己的周期扣款规则');
      if (!recurringDueExists(rule, occ.due)) {
        throw new HttpError(404, 'occurrence_not_found', '该到期日不是此周期规则的扣款日');
      }
      const cents = toCents(rule.amount);
      if (cents === null) throw new HttpError(404, 'occurrence_not_found', '规则金额无效，无法调整');
      defaultCents = cents;
    }

    // ---- 乐观锁 + 写入（事务内完成，任何一步失败整体回滚） ----
    const run = db.transaction((): AdjustResult => {
      const cur = db
        .prepare('SELECT * FROM fixed_cost_adjustments WHERE source_kind = ? AND source_id = ? AND due_date = ?')
        .get(occ.kind, occ.sourceId, occ.due) as AdjustmentRow | undefined;
      const curVersion = cur?.version ?? 0;
      if (body.expected_version !== curVersion) {
        throw new HttpError(409, 'version_conflict', `该次扣款已被调整（当前版本 ${curVersion}），请刷新后重试`, {
          version: curVersion,
          current: cur ? adjustmentView(cur, defaultCents) : null,
        });
      }

      const now = nowIso();
      let skipped = cur ? cur.skipped : 0;
      let overrideAmount: number | null = cur ? cur.override_amount : null;
      if (body.action === 'skip') {
        skipped = 1; // 只影响本期；override_amount 保留原值（若之前改过本次金额）
      } else if (body.action === 'restore') {
        skipped = 0;
        overrideAmount = null;
      } else {
        overrideAmount = (overrideCents as number) / 100; // 仅覆盖本期；不改规则默认金额
      }
      const version = curVersion + 1;

      if (cur) {
        const res = db
          .prepare(
            `UPDATE fixed_cost_adjustments
                SET owner_id = ?, skipped = ?, override_amount = ?, version = ?, updated_at = ?
              WHERE source_kind = ? AND source_id = ? AND due_date = ? AND version = ?`,
          )
          .run(member.id, skipped, overrideAmount, version, now, occ.kind, occ.sourceId, occ.due, curVersion);
        if (res.changes !== 1) throw new HttpError(409, 'version_conflict', '该次扣款已被调整，请刷新后重试', { version: curVersion });
      } else {
        db.prepare(
          `INSERT INTO fixed_cost_adjustments
             (source_kind, source_id, due_date, owner_id, skipped, override_amount, version, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(occ.kind, occ.sourceId, occ.due, member.id, skipped, overrideAmount, version, now, now);
      }

      const row: AdjustmentRow = {
        source_kind: occ.kind,
        source_id: occ.sourceId,
        due_date: occ.due,
        owner_id: member.id,
        skipped,
        override_amount: overrideAmount,
        version,
        created_at: cur ? cur.created_at : now,
        updated_at: now,
      };
      const response: AdjustResult = { adjustment: adjustmentView(row, defaultCents), replayed: false };
      if (idemKey !== null) {
        db.prepare(
          `INSERT INTO fixed_cost_adjustment_requests (owner_id, idempotency_key, fingerprint, response_json, created_at)
           VALUES (?, ?, ?, ?, ?)`,
        ).run(member.id, idemKey, fingerprint, JSON.stringify(response), now);
      }
      return response;
    });

    return run();
  });
}
