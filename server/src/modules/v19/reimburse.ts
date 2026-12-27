/**
 * LifeOS v1.9 财务闭环（闭环 3）：垫付 / 报销 / 退款 / 售后 —— 统一财务口径 + 报销单 SQL 操作。
 *
 * 设计要点（方案 §4.3 闭环 3、§6 T21）：
 *  - 账本 `transactions` 仍是现金流事实表（金额元、kind 含 payment/transfer/red_packet/refund/auto_debit）；
 *    报销单/结算单是独立表（`reimbursements` / `reimbursement_settlements`，private 按 owner_id 隔离）。
 *  - 「净消费」口径（个人真实消费）：
 *      支出交易 T（金额 A 元）被报销单 R（source_txn_id = T.id，expected_amount_cents = E 分）关联：
 *        个人真实消费 = A − E/100 + W/100
 *        其中 W = 已核销转个人承担的金额（分）：status='written_off' 时 W = E − S，否则 W = 0；
 *        S = 已结算到账（settlements 合计，封顶 E）。
 *        待报销应收 = E − S − W。
 *      退款（type='income' 且 kind='refund'）：冲减其指向分类的净消费（净消费视角 = 支出 − 退款）；
 *        现金流视角保留原始支出与退款（退款在现金流里是一条收入）。
 *      报销到账（settlement.txn_id 指向的 income 交易）不计入普通收入（只是把垫付的钱收回来）。
 *  - 旧数据（无报销单、无退款）时所有数字与旧口径完全一致。
 *  - 本文件导出纯函数（reimbursementEffect / personalConsumptionOfTxn / isRefundTxn / summarizeReceivables）
 *    与 SQL 聚合（loadOwnerReimbLedger / computePeriodFinance），reports.ts、ai-data.ts、reconcile.ts 共用同一处口径。
 *  - 金额约定：交易/预算/报告用「元」（REAL），报销单/结算单用「分」（INTEGER）；视图同时给出 *_cents 与 *_amount（元）。
 *  - 权限：所有报销单读写按 owner_id = 当前成员；非本人 id 一律 404（不泄露存在性）；软删行不出现在详情。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../../db/index.js';
import { HttpError } from '../../lib/sync.js';
import { ensureTxnAllocationIndexes, findTxnAllocationConflict, throwTxnAllocationConflict } from '../../lib/ledger-allocations.js';

/* -------------------------------------------------------------------------- */
/* 常量与类型                                                                  */
/* -------------------------------------------------------------------------- */

export const REIMBURSEMENT_STATUSES = ['open', 'partial', 'settled', 'written_off'] as const;
export type ReimbursementStatus = (typeof REIMBURSEMENT_STATUSES)[number];

/** 列表过滤：open = 未结清（status IN open/partial）；all = 全部未删。 */
export const REIMBURSEMENT_STATUS_FILTERS = ['open', 'partial', 'settled', 'written_off', 'all'] as const;
export type ReimbursementStatusFilter = (typeof REIMBURSEMENT_STATUS_FILTERS)[number];

/** 单笔金额上限（分）：10 亿元，与 payment-events 的 MAX_AMOUNT_CENTS 一致，防脏数据溢出。 */
export const MAX_REIMBURSEMENT_CENTS = 100_000_000_000;

export type ReimbursementRow = {
  id: string;
  owner_id: string;
  source_txn_id: string | null;
  title: string;
  counterparty: string | null;
  expected_amount_cents: number;
  settled_amount_cents: number;
  status: ReimbursementStatus;
  due_date: string | null;
  note: string | null;
  attachment_url: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  change_seq: number;
};

export type SettlementRow = {
  id: string;
  reimbursement_id: string;
  txn_id: string | null;
  amount_cents: number;
  settled_at: string;
};

export type ReimbursementEffect = {
  expected_cents: number;
  settled_cents: number;
  /** 转个人承担的核销金额（分）：仅 status='written_off' 时 = expected − settled。 */
  written_off_cents: number;
  /** 待报销应收（分）= expected − settled − written_off。 */
  remaining_cents: number;
  expected_yuan: number;
  settled_yuan: number;
  written_off_yuan: number;
  remaining_yuan: number;
  status: ReimbursementStatus;
};

/** 计算口径所需的最小报销单字段（纯函数入参，便于单测）。 */
export type ReimbEffectInput = {
  id?: string | null;
  source_txn_id?: string | null;
  expected_amount_cents: number;
  settled_amount_cents?: number | null;
  status?: string | null;
  deleted_at?: string | null;
  settlements?: Array<Pick<SettlementRow, 'amount_cents'>> | null;
};

export type LedgerTxn = {
  id: string;
  amount: number;
  type?: string | null;
  category?: string | null;
  kind?: string | null;
  related_txn_no?: string | null;
  occurred_at?: string | null;
};

/* -------------------------------------------------------------------------- */
/* 纯函数：统一口径                                                            */
/* -------------------------------------------------------------------------- */

export function round2(n: number): number {
  if (!Number.isFinite(n)) return 0;
  const v = Math.round((n + Number.EPSILON) * 100) / 100;
  return v === 0 ? 0 : v;
}

export function normalizeCategoryName(raw: unknown): string {
  const s = typeof raw === 'string' ? raw.trim() : '';
  return s === '' ? '未分类' : s;
}

/** 退款：收入方向的 refund 交易（冲减净消费，不是普通收入）。 */
export function isRefundTxn(txn: { type?: string | null; kind?: string | null }): boolean {
  return txn.kind === 'refund' && txn.type === 'income';
}

/**
 * 报销单效果（纯函数）：
 *  - settled = settlements 合计（未给 settlements 时用行上的 settled_amount_cents），封顶 expected；
 *  - written_off = status='written_off' ? max(0, expected − settled) : 0（核销语义 = 把当前剩余全部转个人承担）；
 *  - remaining = max(0, expected − settled − written_off)。
 *  - status 归一：written_off 保持；否则按金额推导 open / partial / settled。
 */
export function reimbursementEffect(
  reimb: ReimbEffectInput,
  settlements?: Array<Pick<SettlementRow, 'amount_cents'>> | null,
): ReimbursementEffect {
  const expected = Math.max(0, Math.round(Number(reimb.expected_amount_cents) || 0));
  const list = settlements ?? reimb.settlements ?? null;
  let settled: number;
  if (list) {
    settled = list.reduce((s, x) => s + Math.max(0, Math.round(Number(x?.amount_cents) || 0)), 0);
  } else {
    settled = Math.max(0, Math.round(Number(reimb.settled_amount_cents) || 0));
  }
  settled = Math.min(expected, settled);
  const rawStatus = typeof reimb.status === 'string' ? reimb.status : '';
  const isWrittenOff = rawStatus === 'written_off';
  const writtenOff = isWrittenOff ? Math.max(0, expected - settled) : 0;
  const remaining = Math.max(0, expected - settled - writtenOff);
  let status: ReimbursementStatus;
  if (isWrittenOff) status = 'written_off';
  else if (settled <= 0) status = 'open';
  else if (settled >= expected) status = 'settled';
  else status = 'partial';
  return {
    expected_cents: expected,
    settled_cents: settled,
    written_off_cents: writtenOff,
    remaining_cents: remaining,
    expected_yuan: round2(expected / 100),
    settled_yuan: round2(settled / 100),
    written_off_yuan: round2(writtenOff / 100),
    remaining_yuan: round2(remaining / 100),
    status,
  };
}

/**
 * 单笔支出交易的个人真实消费（元）：
 *    A − Σ(E/100) + Σ(W/100)
 *  - 非支出交易返回 0；
 *  - 入参可为单张报销单或报销单数组；数组形式只统计 source_txn_id === txn.id 的未删报销单；
 *    单张形式在双方都带 source_txn_id 时要求指向同一交易；
 *  - 已软删（deleted_at 非空）的报销单不参与。
 */
export type ReimbLike = ReimbEffectInput | ReimbursementEffect;

function toReimbEffect(r: ReimbLike): ReimbursementEffect {
  if (typeof (r as ReimbEffectInput).expected_amount_cents === 'number') return reimbursementEffect(r as ReimbEffectInput);
  return r as ReimbursementEffect;
}

export function personalConsumptionOfTxn(
  txn: { id?: string | null; amount: number; type?: string | null },
  reimb?: ReimbLike | ReimbLike[] | null,
): number {
  if (txn.type && txn.type !== 'expense') return 0;
  const raw = Number(txn.amount) || 0;
  if (raw === 0) return 0;
  const list: ReimbLike[] = reimb == null ? [] : Array.isArray(reimb) ? reimb : [reimb];
  let personal = raw;
  for (const r of list) {
    if (!r) continue;
    const input = r as ReimbEffectInput;
    if (input.deleted_at) continue;
    // 已带 source_txn_id 的报销单/效果必须指向当前交易；未带（例如已按交易归组的效果列表）视为已归属当前交易
    const src = typeof input.source_txn_id === 'string' ? input.source_txn_id : null;
    if (src !== null && txn.id != null && src !== txn.id) continue;
    const eff = toReimbEffect(r);
    personal = personal - eff.expected_yuan + eff.written_off_yuan;
  }
  return round2(personal);
}

/**
 * 退款归属分类（纯函数）：
 *  - related_txn_no 命中同成员未删交易 → 该交易的分类（空→未分类）；
 *  - 否则把 related_txn_no 当作分类名（指向分类）；
 *  - 否则用退款交易自己的 category（空→未分类）。
 */
export function resolveRefundCategory(
  refund: { category?: string | null; related_txn_no?: string | null },
  lookupTxnCategory: (idOrCategory: string) => string | null | undefined,
): string {
  const rel = typeof refund.related_txn_no === 'string' ? refund.related_txn_no.trim() : '';
  if (rel !== '') {
    const hit = lookupTxnCategory(rel);
    if (hit !== null && hit !== undefined && String(hit).trim() !== '') return normalizeCategoryName(hit);
    return normalizeCategoryName(rel);
  }
  return normalizeCategoryName(refund.category);
}

/* -------------------------------------------------------------------------- */
/* SQL 账本：按成员加载报销单/结算，计算期间聚合                                 */
/* -------------------------------------------------------------------------- */

export type ReceivableItem = {
  id: string;
  title: string;
  counterparty: string | null;
  status: ReimbursementStatus;
  due_date: string | null;
  source_txn_id: string | null;
  expected_amount_cents: number;
  settled_amount_cents: number;
  written_off_cents: number;
  remaining_cents: number;
  created_at?: string | null;
};

export type ReceivablesSummary = {
  /** 待报销应收合计（分 / 元）：所有未删报销单的 remaining_cents 之和（已结清/已核销为 0）。 */
  total_cents: number;
  total: number;
  /** 未删报销单总笔数（含已结清/已核销，便于对账）。 */
  count: number;
  /** 仍有应收余额的笔数。 */
  outstanding_count: number;
  open_count: number;
  partial_count: number;
  settled_count: number;
  written_off_count: number;
  items: ReceivableItem[];
};

export type OwnerReimbLedger = {
  reimbs: ReimbursementRow[];
  settlements: SettlementRow[];
  /** source_txn_id → 该交易关联的未删报销单效果列表 */
  effectsBySourceTxn: Map<string, ReimbursementEffect[]>;
  /** 已关联结算的到账交易 id（这些 income 交易不计入普通收入） */
  settlementTxnIds: Set<string>;
  /** 待报销应收合计（分） */
  receivableTotalCents: number;
};

function tableExists(db: Database.Database, name: string): boolean {
  try {
    return !!db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name);
  } catch {
    return false;
  }
}

function emptyLedger(): OwnerReimbLedger {
  return {
    reimbs: [],
    settlements: [],
    effectsBySourceTxn: new Map(),
    settlementTxnIds: new Set(),
    receivableTotalCents: 0,
  };
}

const REIMB_COLS =
  'id, owner_id, source_txn_id, title, counterparty, expected_amount_cents, settled_amount_cents, status, due_date, note, attachment_url, created_at, updated_at, deleted_at, change_seq';
const SETTLEMENT_COLS = 'id, reimbursement_id, txn_id, amount_cents, settled_at';

/** 加载某成员的全部未删报销单与结算单（缺表时安全返回空账本）。 */
export function loadOwnerReimbLedger(db: Database.Database, ownerId: string): OwnerReimbLedger {
  if (!tableExists(db, 'reimbursements')) return emptyLedger();
  let reimbs: ReimbursementRow[];
  try {
    reimbs = db
      .prepare(`SELECT ${REIMB_COLS} FROM reimbursements WHERE owner_id = ? AND deleted_at IS NULL ORDER BY created_at DESC, id DESC`)
      .all(ownerId) as ReimbursementRow[];
  } catch {
    return emptyLedger();
  }
  let settlements: SettlementRow[] = [];
  if (reimbs.length > 0 && tableExists(db, 'reimbursement_settlements')) {
    try {
      settlements = db
        .prepare(
          `SELECT ${SETTLEMENT_COLS.split(', ')
            .map((c) => `s.${c}`)
            .join(', ')}
             FROM reimbursement_settlements s
             JOIN reimbursements r ON r.id = s.reimbursement_id
            WHERE r.owner_id = ? AND r.deleted_at IS NULL
            ORDER BY s.settled_at ASC, s.id ASC`,
        )
        .all(ownerId) as SettlementRow[];
    } catch {
      settlements = [];
    }
  }
  const byReimb = new Map<string, SettlementRow[]>();
  for (const s of settlements) {
    const arr = byReimb.get(s.reimbursement_id);
    if (arr) arr.push(s);
    else byReimb.set(s.reimbursement_id, [s]);
  }
  const ledger = emptyLedger();
  ledger.reimbs = reimbs;
  ledger.settlements = settlements;
  for (const r of reimbs) {
    const eff = reimbursementEffect(r, byReimb.get(r.id) ?? []);
    ledger.receivableTotalCents += eff.remaining_cents;
    if (r.source_txn_id) {
      const list = ledger.effectsBySourceTxn.get(r.source_txn_id);
      if (list) list.push(eff);
      else ledger.effectsBySourceTxn.set(r.source_txn_id, [eff]);
    }
  }
  for (const s of settlements) {
    if (s.txn_id) ledger.settlementTxnIds.add(s.txn_id);
  }
  return ledger;
}

/** 待报销应收汇总（纯函数）。 */
export function summarizeReceivables(ledger: Pick<OwnerReimbLedger, 'reimbs' | 'settlements'>): ReceivablesSummary {
  const byReimb = new Map<string, SettlementRow[]>();
  for (const s of ledger.settlements) {
    const arr = byReimb.get(s.reimbursement_id);
    if (arr) arr.push(s);
    else byReimb.set(s.reimbursement_id, [s]);
  }
  const items: ReceivableItem[] = [];
  let totalCents = 0;
  let outstanding = 0;
  let open = 0;
  let partial = 0;
  let settled = 0;
  let writtenOff = 0;
  for (const r of ledger.reimbs) {
    const eff = reimbursementEffect(r, byReimb.get(r.id) ?? []);
    totalCents += eff.remaining_cents;
    if (eff.remaining_cents > 0) outstanding += 1;
    if (eff.status === 'open') open += 1;
    else if (eff.status === 'partial') partial += 1;
    else if (eff.status === 'settled') settled += 1;
    else writtenOff += 1;
    items.push({
      id: r.id,
      title: r.title,
      counterparty: r.counterparty ?? null,
      status: eff.status,
      due_date: r.due_date ?? null,
      source_txn_id: r.source_txn_id ?? null,
      expected_amount_cents: eff.expected_cents,
      settled_amount_cents: eff.settled_cents,
      written_off_cents: eff.written_off_cents,
      remaining_cents: eff.remaining_cents,
      created_at: r.created_at ?? null,
    });
  }
  return {
    total_cents: totalCents,
    total: round2(totalCents / 100),
    count: ledger.reimbs.length,
    outstanding_count: outstanding,
    open_count: open,
    partial_count: partial,
    settled_count: settled,
    written_off_count: writtenOff,
    items,
  };
}

export type CategoryTotal = { category: string; amount: number; count: number };

export type PeriodFinance = {
  /** 净消费口径支出（元）：个人真实消费 = Σ个人消费(支出) − Σ退款。 */
  expense: number;
  /** 普通收入（元）：排除退款收入与报销到账（settlement.txn_id 关联的 income 交易）。 */
  income: number;
  /** 净消费笔数（贡献非零净消费的支出交易 + 退款交易）。 */
  expense_count: number;
  /** 普通收入笔数。 */
  income_count: number;
  /** 现金流视角：原始支出合计（元，不扣退款/报销/核销）。 */
  cash_expense: number;
  /** 现金流视角：原始支出笔数。 */
  cash_expense_count: number;
  /** 现金流视角：原始收入合计（元，含退款收入与报销到账）。 */
  cash_income: number;
  cash_income_count: number;
  /** 现金流视角（元）：原始支出按分类（不扣退款/报销/核销）。 */
  cash_categories: CategoryTotal[];
  /** 净消费口径（元）：支出按分类（已扣可报销、加回核销、减退款；金额为 0 的分类不返回）。 */
  categories: CategoryTotal[];
  /** 普通收入（元）：按分类（不含退款、不含报销到账）。 */
  income_categories: CategoryTotal[];
  /** 期间退款合计（元）。 */
  refund_total: number;
  /** 期间支出交易被报销单抵扣的可报销部分合计（元，ΣE/100）。 */
  reimbursed_offset: number;
  /** 期间支出交易关联报销单的核销转个人承担合计（元，ΣW/100）。 */
  written_off_added: number;
  /** 报销到账（不计普通收入）金额合计（元）。 */
  settlement_income_excluded: number;
};

function addCat(map: Map<string, { amount: number; count: number }>, category: string, delta: number, countDelta: number): void {
  const cur = map.get(category) ?? { amount: 0, count: 0 };
  cur.amount = round2(cur.amount + delta);
  cur.count += countDelta;
  map.set(category, cur);
}

function mapToCategories(map: Map<string, { amount: number; count: number }>): CategoryTotal[] {
  return [...map.entries()]
    .filter(([, v]) => v.amount !== 0)
    .map(([category, v]) => ({ category, amount: round2(v.amount), count: v.count }))
    .sort((a, b) => b.amount - a.amount || a.category.localeCompare(b.category));
}

/**
 * 计算某成员在 [fromUtc, toUtc)（半开区间，ISO UTC 字符串比较，口径同 transactions.occurred_at）内的统一财务聚合。
 * 旧数据（无报销单、无退款、无结算到账）时 expense/income/categories 与旧 SQL 直接求和完全一致。
 */
export function computePeriodFinance(
  db: Database.Database,
  ownerId: string,
  fromUtc: string,
  toUtc: string,
): PeriodFinance {
  const ledger = loadOwnerReimbLedger(db, ownerId);
  let rows: Array<{
    id: string;
    amount: number;
    type: string;
    category: string;
    kind: string | null;
    related_txn_no: string | null;
  }> = [];
  try {
    rows = db
      .prepare(
        `SELECT id, ROUND(amount, 2) AS amount, type, COALESCE(NULLIF(TRIM(category), ''), '未分类') AS category, kind, related_txn_no
           FROM transactions
          WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
            AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')
            AND occurred_at >= ? AND occurred_at < ?`,
      )
      .all(ownerId, fromUtc, toUtc) as typeof rows;
  } catch {
    rows = [];
  }

  const expCats = new Map<string, { amount: number; count: number }>();
  const cashCats = new Map<string, { amount: number; count: number }>();
  const incCats = new Map<string, { amount: number; count: number }>();
  let expense = 0;
  let income = 0;
  let expenseCount = 0;
  let incomeCount = 0;
  let cashExpense = 0;
  let cashExpenseCount = 0;
  let cashIncome = 0;
  let cashIncomeCount = 0;
  let refundTotal = 0;
  let reimbursedOffset = 0;
  let writtenOffAdded = 0;
  let settlementIncomeExcluded = 0;

  const relatedCache = new Map<string, string | null>();
  const lookupTxnCategory = (idOrCategory: string): string | null => {
    if (relatedCache.has(idOrCategory)) return relatedCache.get(idOrCategory) ?? null;
    let value: string | null = null;
    try {
      const hit = db
        .prepare(
          `SELECT COALESCE(NULLIF(TRIM(category), ''), '未分类') AS category
             FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL LIMIT 1`,
        )
        .get(idOrCategory, ownerId) as { category: string } | undefined;
      value = hit ? hit.category : null;
    } catch {
      value = null;
    }
    relatedCache.set(idOrCategory, value);
    return value;
  };

  for (const row of rows) {
    const amt = round2(Number(row.amount) || 0);
    const type = row.type;
    if (type === 'expense') {
      cashExpense = round2(cashExpense + amt);
      cashExpenseCount += 1;
      addCat(cashCats, normalizeCategoryName(row.category), amt, 1);
      const effects = ledger.effectsBySourceTxn.get(row.id) ?? null;
      const personal = personalConsumptionOfTxn(
        { id: row.id, amount: amt, type: 'expense' },
        effects,
      );
      if (effects) {
        for (const e of effects) {
          reimbursedOffset = round2(reimbursedOffset + e.expected_yuan);
          writtenOffAdded = round2(writtenOffAdded + e.written_off_yuan);
        }
      }
      if (personal !== 0 || (amt === 0 && !effects)) {
        expense = round2(expense + personal);
        if (personal !== 0) {
          expenseCount += 1;
          addCat(expCats, normalizeCategoryName(row.category), personal, 1);
        }
      }
    } else if (type === 'income') {
      cashIncome = round2(cashIncome + amt);
      cashIncomeCount += 1;
      if (isRefundTxn(row)) {
        refundTotal = round2(refundTotal + amt);
        const target = resolveRefundCategory(row, lookupTxnCategory);
        expense = round2(expense - amt);
        expenseCount += 1;
        addCat(expCats, target, -amt, 1);
      } else if (ledger.settlementTxnIds.has(row.id)) {
        settlementIncomeExcluded = round2(settlementIncomeExcluded + amt);
      } else {
        income = round2(income + amt);
        incomeCount += 1;
        addCat(incCats, normalizeCategoryName(row.category), amt, 1);
      }
    }
  }

  return {
    expense,
    income,
    expense_count: expenseCount,
    income_count: incomeCount,
    cash_expense: cashExpense,
    cash_expense_count: cashExpenseCount,
    cash_income: cashIncome,
    cash_income_count: cashIncomeCount,
    cash_categories: mapToCategories(cashCats),
    categories: mapToCategories(expCats),
    income_categories: mapToCategories(incCats),
    refund_total: refundTotal,
    reimbursed_offset: reimbursedOffset,
    written_off_added: writtenOffAdded,
    settlement_income_excluded: settlementIncomeExcluded,
  };
}

/* -------------------------------------------------------------------------- */
/* SQL 操作：报销单 CRUD / 结算 / 核销                                          */
/* -------------------------------------------------------------------------- */

export type TxnBrief = {
  id: string;
  amount: number;
  type: string;
  category: string | null;
  kind: string | null;
  note: string | null;
  counterparty: string | null;
  occurred_at: string | null;
  confirm_status: string | null;
  deleted_at: string | null;
};

export type SettlementView = {
  id: string;
  reimbursement_id: string;
  txn_id: string | null;
  amount_cents: number;
  amount: number;
  settled_at: string;
};

export type ReimbursementView = {
  id: string;
  title: string;
  counterparty: string | null;
  due_date: string | null;
  note: string | null;
  attachment_url: string | null;
  source_txn_id: string | null;
  expected_amount_cents: number;
  settled_amount_cents: number;
  written_off_cents: number;
  remaining_cents: number;
  status: ReimbursementStatus;
  expected_amount: number;
  settled_amount: number;
  written_off_amount: number;
  remaining_amount: number;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  change_seq: number;
  settlements: SettlementView[];
  source_txn: TxnBrief | null;
};

export type ReimbursementsListResult = {
  items: ReimbursementView[];
  count: number;
  summary: {
    all: number;
    open: number;
    partial: number;
    settled: number;
    written_off: number;
    outstanding: number;
    receivable_total_cents: number;
    receivable_total: number;
  };
  receivables: ReceivablesSummary;
};

function objectBody(raw: unknown): Record<string, unknown> {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new HttpError(400, 'invalid_body', '请求体必须为 JSON 对象');
  }
  return raw as Record<string, unknown>;
}

function readOptionalString(raw: unknown, field: string, maxLen = 2000): string | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_body', `${field} 必须为字符串`);
  const s = raw.trim();
  if (s.length > maxLen) throw new HttpError(400, 'invalid_body', `${field} 过长（最多 ${maxLen} 字符）`);
  return s === '' ? null : s;
}

function parseCents(raw: unknown, field: string, opts: { allowNull?: boolean } = {}): number | null {
  if (raw === undefined || raw === null || raw === '') {
    if (opts.allowNull) return null;
    throw new HttpError(400, 'invalid_amount', `${field} 必填，且应为正整数（分）`);
  }
  let n: number;
  if (typeof raw === 'number') n = raw;
  else if (typeof raw === 'string' && /^-?\d+(\.\d+)?$/.test(raw.trim())) n = Number(raw.trim());
  else throw new HttpError(400, 'invalid_amount', `${field} 必须为整数（分）`);
  if (!Number.isFinite(n) || !Number.isInteger(n)) {
    throw new HttpError(400, 'invalid_amount', `${field} 必须为整数（分）`);
  }
  if (n <= 0) throw new HttpError(400, 'invalid_amount', `${field} 必须大于 0（分）`);
  if (n > MAX_REIMBURSEMENT_CENTS) throw new HttpError(400, 'invalid_amount', `${field} 超出上限（分）`);
  return n;
}

function isValidYmd(s: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
  const [y, m, d] = s.split('-').map((x) => Number(x));
  if (y === undefined || m === undefined || d === undefined) return false;
  if (m < 1 || m > 12 || d < 1 || d > 31) return false;
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

function readOptionalDate(raw: unknown, field: string): string | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_due_date', `${field} 必须为 YYYY-MM-DD 字符串`);
  const s = raw.trim();
  if (s === '') return null;
  if (!isValidYmd(s)) throw new HttpError(400, 'invalid_due_date', `${field} 必须为有效日期 YYYY-MM-DD`);
  return s;
}

function normalizeIsoOrNow(raw: unknown, field: string): string {
  if (raw === undefined || raw === null || raw === '') return nowIso();
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_body', `${field} 必须为 ISO 时间字符串`);
  const s = raw.trim();
  let parsed: Date;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) parsed = new Date(`${s}T12:00:00+08:00`);
  else if (/^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(s)) parsed = new Date(`${s.replace(' ', 'T')}+08:00`);
  else parsed = new Date(s);
  if (Number.isNaN(parsed.getTime())) throw new HttpError(400, 'invalid_body', `${field} 不是有效时间`);
  return parsed.toISOString();
}

function requireTitle(raw: unknown): string {
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_body', 'title 必填（字符串）');
  const s = raw.trim();
  if (s === '') throw new HttpError(400, 'invalid_body', 'title 不能为空');
  if (s.length > 200) throw new HttpError(400, 'invalid_body', 'title 过长（最多 200 字符）');
  return s;
}

function readOptionalUrl(raw: unknown): string | null {
  const s = readOptionalString(raw, 'attachment_url', 2000);
  if (s === null) return null;
  if (!/^https?:\/\//i.test(s) && !s.startsWith('/')) {
    throw new HttpError(400, 'invalid_body', 'attachment_url 需为 http(s) URL 或站内相对路径');
  }
  return s;
}

function getTxnBrief(db: Database.Database, ownerId: string, txnId: string | null): TxnBrief | null {
  if (!txnId) return null;
  try {
    const row = db
      .prepare(
        `SELECT id, ROUND(amount, 2) AS amount, type, category, kind, note, counterparty, occurred_at, confirm_status, deleted_at
           FROM transactions WHERE id = ? AND owner_id = ? LIMIT 1`,
      )
      .get(txnId, ownerId) as TxnBrief | undefined;
    return row ?? null;
  } catch {
    return null;
  }
}

function settlementView(s: SettlementRow): SettlementView {
  return {
    id: s.id,
    reimbursement_id: s.reimbursement_id,
    txn_id: s.txn_id ?? null,
    amount_cents: Number(s.amount_cents),
    amount: round2(Number(s.amount_cents) / 100),
    settled_at: s.settled_at,
  };
}

function buildView(
  db: Database.Database,
  ownerId: string,
  row: ReimbursementRow,
  settlements: SettlementRow[],
): ReimbursementView {
  const eff = reimbursementEffect(row, settlements);
  return {
    id: row.id,
    title: row.title,
    counterparty: row.counterparty ?? null,
    due_date: row.due_date ?? null,
    note: row.note ?? null,
    attachment_url: row.attachment_url ?? null,
    source_txn_id: row.source_txn_id ?? null,
    expected_amount_cents: eff.expected_cents,
    settled_amount_cents: eff.settled_cents,
    written_off_cents: eff.written_off_cents,
    remaining_cents: eff.remaining_cents,
    status: eff.status,
    expected_amount: eff.expected_yuan,
    settled_amount: eff.settled_yuan,
    written_off_amount: eff.written_off_yuan,
    remaining_amount: eff.remaining_yuan,
    created_at: row.created_at,
    updated_at: row.updated_at,
    deleted_at: row.deleted_at ?? null,
    change_seq: Number(row.change_seq ?? 0),
    settlements: settlements.map(settlementView),
    source_txn: row.deleted_at ? null : getTxnBrief(db, ownerId, row.source_txn_id),
  };
}

function loadSettlementsFor(db: Database.Database, reimbursementId: string): SettlementRow[] {
  if (!tableExists(db, 'reimbursement_settlements')) return [];
  return db
    .prepare(`SELECT ${SETTLEMENT_COLS} FROM reimbursement_settlements WHERE reimbursement_id = ? ORDER BY settled_at ASC, id ASC`)
    .all(reimbursementId) as SettlementRow[];
}

function findOwnRow(
  db: Database.Database,
  ownerId: string,
  id: string,
  opts: { includeDeleted?: boolean } = {},
): ReimbursementRow | undefined {
  const sql = opts.includeDeleted
    ? `SELECT ${REIMB_COLS} FROM reimbursements WHERE id = ? AND owner_id = ? LIMIT 1`
    : `SELECT ${REIMB_COLS} FROM reimbursements WHERE id = ? AND owner_id = ? AND deleted_at IS NULL LIMIT 1`;
  return db.prepare(sql).get(id, ownerId) as ReimbursementRow | undefined;
}

function requireIdParam(raw: unknown): string {
  if (typeof raw !== 'string' || raw.trim() === '' || raw.length > 128) {
    throw new HttpError(400, 'invalid_id', '报销单 id 无效');
  }
  return raw.trim();
}

/** 列表：仅当前成员；status 过滤 + includeDeleted；附每笔结算与应收汇总。 */
export function listReimbursements(
  db: Database.Database,
  ownerId: string,
  opts: { status?: unknown; includeDeleted?: unknown } = {},
): ReimbursementsListResult {
  let status: ReimbursementStatusFilter = 'all';
  if (opts.status !== undefined && opts.status !== null && opts.status !== '') {
    if (typeof opts.status !== 'string' || !(REIMBURSEMENT_STATUS_FILTERS as readonly string[]).includes(opts.status)) {
      throw new HttpError(400, 'invalid_query', `status 仅支持 ${REIMBURSEMENT_STATUS_FILTERS.join(' / ')}`);
    }
    status = opts.status as ReimbursementStatusFilter;
  }
  let includeDeleted = false;
  const rawDel = opts.includeDeleted;
  if (rawDel !== undefined && rawDel !== null && rawDel !== '') {
    if (rawDel === true || rawDel === 'true' || rawDel === '1' || rawDel === 1) includeDeleted = true;
    else if (rawDel === false || rawDel === 'false' || rawDel === '0' || rawDel === 0) includeDeleted = false;
    else throw new HttpError(400, 'invalid_query', 'include_deleted 仅支持 true/false/1/0');
  }
  if (!tableExists(db, 'reimbursements')) {
    const empty = emptyLedger();
    return {
      items: [],
      count: 0,
      summary: { all: 0, open: 0, partial: 0, settled: 0, written_off: 0, outstanding: 0, receivable_total_cents: 0, receivable_total: 0 },
      receivables: summarizeReceivables(empty),
    };
  }

  const ledger = loadOwnerReimbLedger(db, ownerId);
  const settByReimb = new Map<string, SettlementRow[]>();
  for (const s of ledger.settlements) {
    const arr = settByReimb.get(s.reimbursement_id);
    if (arr) arr.push(s);
    else settByReimb.set(s.reimbursement_id, [s]);
  }

  const where: string[] = ['owner_id = ?'];
  const params: unknown[] = [ownerId];
  if (!includeDeleted) where.push('deleted_at IS NULL');
  if (status === 'open') where.push(`status IN ('open','partial')`);
  else if (status !== 'all') {
    where.push('status = ?');
    params.push(status);
  }
  const rows = db
    .prepare(`SELECT ${REIMB_COLS} FROM reimbursements WHERE ${where.join(' AND ')} ORDER BY created_at DESC, id DESC`)
    .all(...params) as ReimbursementRow[];

  const items = rows.map((row) => {
    const list = settByReimb.get(row.id) ?? loadSettlementsFor(db, row.id);
    return buildView(db, ownerId, row, list);
  });

  const summary = {
    all: ledger.reimbs.length,
    open: 0,
    partial: 0,
    settled: 0,
    written_off: 0,
    outstanding: 0,
    receivable_total_cents: ledger.receivableTotalCents,
    receivable_total: round2(ledger.receivableTotalCents / 100),
  };
  for (const r of ledger.reimbs) {
    const eff = reimbursementEffect(r, settByReimb.get(r.id) ?? []);
    if (eff.status === 'open') summary.open += 1;
    else if (eff.status === 'partial') summary.partial += 1;
    else if (eff.status === 'settled') summary.settled += 1;
    else summary.written_off += 1;
    if (eff.remaining_cents > 0) summary.outstanding += 1;
  }
  return { items, count: items.length, summary, receivables: summarizeReceivables(ledger) };
}

/** 详情：仅本人未删报销单；否则 404。 */
export function getReimbursement(db: Database.Database, ownerId: string, rawId: unknown): ReimbursementView {
  const id = requireIdParam(rawId);
  const row = findOwnRow(db, ownerId, id);
  if (!row) throw new HttpError(404, 'reimbursement_not_found', '报销单不存在');
  return buildView(db, ownerId, row, loadSettlementsFor(db, id));
}

/** 创建：owner_id = 当前成员，status = 'open'；source_txn_id 可选，但给了必须属于本人且未删。 */
export function createReimbursement(
  db: Database.Database,
  ownerId: string,
  rawBody: unknown,
): ReimbursementView {
  const body = objectBody(rawBody);
  const title = requireTitle(body.title);
  const expected = parseCents(body.expected_amount_cents, 'expected_amount_cents') as number;
  let sourceTxnId: string | null = null;
  if (body.source_txn_id !== undefined && body.source_txn_id !== null && body.source_txn_id !== '') {
    if (typeof body.source_txn_id !== 'string' || body.source_txn_id.trim() === '') {
      throw new HttpError(400, 'invalid_body', 'source_txn_id 必须为非空字符串');
    }
    sourceTxnId = body.source_txn_id.trim();
    const txn = db
      .prepare(`SELECT id FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL LIMIT 1`)
      .get(sourceTxnId, ownerId) as { id: string } | undefined;
    if (!txn) throw new HttpError(404, 'source_txn_not_found', '关联的源交易不存在');
  }
  const counterparty = readOptionalString(body.counterparty, 'counterparty', 120);
  const dueDate = readOptionalDate(body.due_date, 'due_date');
  const note = readOptionalString(body.note, 'note', 2000);
  const attachmentUrl = readOptionalUrl(body.attachment_url);
  const ts = nowIso();
  const id = randomUUID();
  db.prepare(
    `INSERT INTO reimbursements
       (id, owner_id, source_txn_id, title, counterparty, expected_amount_cents, settled_amount_cents, status,
        due_date, note, attachment_url, created_at, updated_at, deleted_at, change_seq)
     VALUES (?, ?, ?, ?, ?, ?, 0, 'open', ?, ?, ?, ?, ?, NULL, 1)`,
  ).run(id, ownerId, sourceTxnId, title, counterparty, expected, dueDate, note, attachmentUrl, ts, ts);
  return getReimbursement(db, ownerId, id);
}

/**
 * 更新：
 *  - title / counterparty / due_date / note / attachment_url：任意状态（未删）均可改；
 *  - expected_amount_cents：仅「尚未发生任何结算」且状态为 open（无核销）时可改；已有结算记录或已核销 → 409 reimbursement_locked；
 *  - 不会修改 owner_id / source_txn_id / status / settled_amount_cents。
 */
export function updateReimbursement(
  db: Database.Database,
  ownerId: string,
  rawId: unknown,
  rawBody: unknown,
): ReimbursementView {
  const id = requireIdParam(rawId);
  const body = objectBody(rawBody);
  const row = findOwnRow(db, ownerId, id);
  if (!row) throw new HttpError(404, 'reimbursement_not_found', '报销单不存在');
  const sets: string[] = [];
  const vals: unknown[] = [];
  if ('title' in body) {
    sets.push('title = ?');
    vals.push(requireTitle(body.title));
  }
  if ('counterparty' in body) {
    sets.push('counterparty = ?');
    vals.push(readOptionalString(body.counterparty, 'counterparty', 120));
  }
  if ('due_date' in body) {
    sets.push('due_date = ?');
    vals.push(readOptionalDate(body.due_date, 'due_date'));
  }
  if ('note' in body) {
    sets.push('note = ?');
    vals.push(readOptionalString(body.note, 'note', 2000));
  }
  if ('attachment_url' in body) {
    sets.push('attachment_url = ?');
    vals.push(readOptionalUrl(body.attachment_url));
  }
  if ('expected_amount_cents' in body) {
    const nextExpected = parseCents(body.expected_amount_cents, 'expected_amount_cents') as number;
    if (nextExpected !== Number(row.expected_amount_cents)) {
      const settles = loadSettlementsFor(db, id);
      const settledTotal = settles.reduce((s, x) => s + Number(x.amount_cents || 0), 0);
      const locked =
        row.status === 'written_off' ||
        settles.length > 0 ||
        settledTotal > 0 ||
        Number(row.settled_amount_cents || 0) > 0 ||
        row.status === 'partial' ||
        row.status === 'settled';
      if (locked) {
        throw new HttpError(409, 'reimbursement_locked', '已发生结算或核销的报销单不可修改预计金额');
      }
      sets.push('expected_amount_cents = ?');
      vals.push(nextExpected);
    }
  }
  if (sets.length === 0) return buildView(db, ownerId, row, loadSettlementsFor(db, id));
  const ts = nowIso();
  sets.push('updated_at = ?', 'change_seq = change_seq + 1');
  vals.push(ts);
  db.prepare(`UPDATE reimbursements SET ${sets.join(', ')} WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).run(
    ...vals,
    id,
    ownerId,
  );
  return getReimbursement(db, ownerId, id);
}

/**
 * 软删：已有任何结算记录（settlements 行存在）→ 409 reimbursement_has_settlements（不级联删结算单/不改交易）；
 * 否则置 deleted_at（幂等：重复删除第二次 404）。软删后不再计入应收与消费口径（源交易恢复全额个人消费）。
 */
export function deleteReimbursement(
  db: Database.Database,
  ownerId: string,
  rawId: unknown,
): { ok: true; id: string; deleted_at: string; already_deleted?: boolean } {
  const id = requireIdParam(rawId);
  const row = findOwnRow(db, ownerId, id);
  if (!row) {
    // 幂等语义：本人已软删的再次删除 → 返回原 deleted_at（不泄露他人存在性：他人一律 404）
    const deletedRow = findOwnRow(db, ownerId, id, { includeDeleted: true });
    if (deletedRow && deletedRow.deleted_at) {
      return { ok: true, id: deletedRow.id, deleted_at: deletedRow.deleted_at, already_deleted: true };
    }
    throw new HttpError(404, 'reimbursement_not_found', '报销单不存在');
  }
  const settles = loadSettlementsFor(db, id);
  if (settles.length > 0 || Number(row.settled_amount_cents || 0) > 0) {
    throw new HttpError(409, 'reimbursement_has_settlements', '该报销单已有结算记录，不能删除（如仅需放弃剩余应收请使用核销）');
  }
  const ts = nowIso();
  db.prepare(
    `UPDATE reimbursements SET deleted_at = ?, updated_at = ?, change_seq = change_seq + 1 WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
  ).run(ts, ts, id, ownerId);
  return { ok: true, id, deleted_at: ts };
}

/**
 * 结算到账：插入 reimbursement_settlements 并累加 settled_amount_cents。
 *  - amount_cents 必须为正整数分，且 ≤ 当前剩余应收（超过 → 400 amount_exceeds_remaining）；
 *  - 已结清 → 409 reimbursement_settled；已核销 → 409 reimbursement_written_off；
 *  - 0 < settled < expected → partial；settled ≥ expected → settled；
 *  - txn_id 给了必须属于当前成员且未删且 type='income'（不存在/非本人 → 404 txn_not_found；非收入 → 400 txn_not_income），
 *    该到账交易会写入备注标记并在统一口径中不计入普通收入（按 settlement.txn_id 反查）。
 *  - 跨模块分配互斥（ledger-allocations）：txn_id 已被任一报销结算或售后退款占用 → 409 txn_already_allocated；
 *    本次金额超过流水金额（分） → 409 txn_allocation_exceeds_amount；归属不一致 → 409 txn_allocation_owner_mismatch。
 *    校验与 INSERT settlement / 累加 settled_amount / 回写交易备注在同一个 BEGIN IMMEDIATE 写事务内完成，防并发重复占用。
 */
export function settleReimbursement(
  db: Database.Database,
  ownerId: string,
  rawId: unknown,
  rawBody: unknown,
): ReimbursementView & { settlement: SettlementView; idempotent?: boolean } {
  const id = requireIdParam(rawId);
  const body = objectBody(rawBody);
  const amount = parseCents(body.amount_cents, 'amount_cents') as number;
  const settledAt = normalizeIsoOrNow(body.settled_at, 'settled_at');
  let txnId: string | null = null;
  if (body.txn_id !== undefined && body.txn_id !== null && body.txn_id !== '') {
    if (typeof body.txn_id !== 'string') throw new HttpError(400, 'invalid_body', 'txn_id 必须为字符串');
    txnId = body.txn_id.trim();
    if (txnId === '') txnId = null;
  }
  const ts = nowIso();
  const settlementId = randomUUID();
  const run = db.transaction(() => {
    // 共享分配校验需要的唯一索引：惰性补建，旧库有重复数据时跳过且不改历史
    ensureTxnAllocationIndexes(db);

    if (txnId) {
      const txn = db
        .prepare(`SELECT id, type, note FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL LIMIT 1`)
        .get(txnId, ownerId) as { id: string; type: string; note: string | null } | undefined;
      if (!txn) throw new HttpError(404, 'txn_not_found', '关联的到账交易不存在或不属于当前成员');
      if (txn.type !== 'income') throw new HttpError(400, 'txn_not_income', '仅收入方向的交易可关联报销到账');
    }

    const row = findOwnRow(db, ownerId, id);
    if (!row) throw new HttpError(404, 'reimbursement_not_found', '报销单不存在');
    const settles = loadSettlementsFor(db, id);
    const eff = reimbursementEffect(row, settles);
    if (row.status === 'settled' || eff.status === 'settled') {
      throw new HttpError(409, 'reimbursement_settled', '报销单已结清，不能继续结算');
    }
    if (row.status === 'written_off' || eff.status === 'written_off') {
      throw new HttpError(409, 'reimbursement_written_off', '报销单已核销，不能继续结算');
    }
    if (amount > eff.remaining_cents) {
      throw new HttpError(
        400,
        'amount_exceeds_remaining',
        `结算金额超过剩余应收：剩余 ${eff.remaining_yuan.toFixed(2)} 元（${eff.remaining_cents} 分），本次 ${round2(amount / 100).toFixed(2)} 元`,
        { remaining_cents: eff.remaining_cents, expected_amount_cents: eff.expected_cents, settled_amount_cents: eff.settled_cents },
      );
    }

    // 跨模块占用互斥：在权限/状态/剩余应收校验之后、INSERT settlement 之前；同一写事务内先查后写
    if (txnId) {
      const conflict = findTxnAllocationConflict(db, { txnId, ownerId, requestedCents: amount });
      if (conflict) throwTxnAllocationConflict(conflict);
    }

    const newSettled = eff.settled_cents + amount;
    const newStatus: ReimbursementStatus = newSettled >= eff.expected_cents ? 'settled' : 'partial';
    db.prepare(
      `INSERT INTO reimbursement_settlements (id, reimbursement_id, txn_id, amount_cents, settled_at) VALUES (?, ?, ?, ?, ?)`,
    ).run(settlementId, id, txnId, amount, settledAt);
    const info = db
      .prepare(
        `UPDATE reimbursements
            SET settled_amount_cents = settled_amount_cents + ?, status = ?, updated_at = ?, change_seq = change_seq + 1
          WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND status IN ('open','partial')`,
      )
      .run(amount, newStatus, ts, id, ownerId);
    if (info.changes === 0) throw new HttpError(409, 'reimbursement_state_changed', '报销单状态已变化，请刷新后重试');
    if (txnId) {
      const txn = db.prepare(`SELECT note FROM transactions WHERE id = ? AND owner_id = ?`).get(txnId, ownerId) as
        | { note: string | null }
        | undefined;
      const tag = `【报销到账:${row.title}】`;
      if (txn && !(txn.note ?? '').includes(tag)) {
        const nextNote = txn.note && txn.note.trim() !== '' ? `${txn.note} ${tag}` : tag;
        db.prepare(`UPDATE transactions SET note = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(nextNote, ts, txnId, ownerId);
      }
    }
  });
  run.immediate();
  const view = getReimbursement(db, ownerId, id);
  const settlement = view.settlements.find((s) => s.id === settlementId) ?? {
    id: settlementId,
    reimbursement_id: id,
    txn_id: txnId,
    amount_cents: amount,
    amount: round2(amount / 100),
    settled_at: settledAt,
  };
  return { ...view, settlement };
}

/**
 * 核销（放弃报销 / 转个人承担）：
 *  - 表无 written_off 列：status='written_off' 即表示「把当前剩余应收（expected − settled）全部核销转个人承担」，
 *    核销金额 W = expected − settled 由口径函数推导；若已有部分结算，status='written_off' 语义 = 剩余全部核销；
 *  - body.amount_cents 可省略（缺省 = 当前剩余）；若提供必须等于当前剩余（仅支持全额核销剩余）→ 否则 400 amount_must_equal_remaining；
 *  - 已核销再次调用 → 幂等返回当前结果（idempotent: true）；已结清 → 409 reimbursement_settled；无可核销金额 → 409。
 *  - 核销后剩余应收不再计入 receivables，W 计入个人真实消费（净消费）。
 */
export function writeOffReimbursement(
  db: Database.Database,
  ownerId: string,
  rawId: unknown,
  rawBody?: unknown,
): ReimbursementView & { idempotent?: boolean } {
  const id = requireIdParam(rawId);
  const body = rawBody === undefined || rawBody === null ? {} : objectBody(rawBody);
  const row = findOwnRow(db, ownerId, id);
  if (!row) throw new HttpError(404, 'reimbursement_not_found', '报销单不存在');
  const settles = loadSettlementsFor(db, id);
  const eff = reimbursementEffect(row, settles);
  if (row.status === 'written_off' || eff.status === 'written_off') {
    return { ...buildView(db, ownerId, row, settles), idempotent: true };
  }
  if (row.status === 'settled' || eff.status === 'settled' || eff.remaining_cents <= 0) {
    throw new HttpError(409, 'reimbursement_settled', '报销单已结清，无可核销金额');
  }
  let requested: number | null = null;
  if (body.amount_cents !== undefined && body.amount_cents !== null && body.amount_cents !== '') {
    requested = parseCents(body.amount_cents, 'amount_cents') as number;
  }
  if (requested !== null && requested !== eff.remaining_cents) {
    throw new HttpError(
      400,
      'amount_must_equal_remaining',
      `仅支持将当前剩余应收全额核销：剩余 ${eff.remaining_yuan.toFixed(2)} 元（${eff.remaining_cents} 分）`,
      { remaining_cents: eff.remaining_cents },
    );
  }
  const ts = nowIso();
  const note = row.note && row.note.trim() !== '' ? row.note : '';
  const marker = `【核销】剩余 ${eff.remaining_yuan.toFixed(2)} 元转个人承担`;
  const nextNote = note.includes('【核销】') ? note : note === '' ? marker : `${note} ${marker}`;
  const info = db
    .prepare(
      `UPDATE reimbursements SET status = 'written_off', note = ?, updated_at = ?, change_seq = change_seq + 1
        WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND status IN ('open','partial')`,
    )
    .run(nextNote, ts, id, ownerId);
  if (info.changes === 0) throw new HttpError(409, 'reimbursement_state_changed', '报销单状态已变化，请刷新后重试');
  const view = getReimbursement(db, ownerId, id);
  return { ...view, idempotent: false };
}
