/**
 * LifeOS 2.7.x · 退换货与保修跟踪（售后，after-sales）
 *
 * 对应总方案 §4 D「退换货与保修跟踪」、§3.3「退货、报销和垫付」、§6.1/§6.2、§7 T7：
 *  - 售后单必须来源于本人名下的交易或已提交小票（receipt_commits），一单可含多个条目；
 *  - 每个条目独立选择 resolution：return（退货）/ exchange（换货）/ asset（留作资产）/ warranty（保修）；
 *  - 退货生命周期：opened → return_shipped → awaiting_refund → partially_refunded → settled；
 *    exchange 单独走 opened → replacement_shipped → replacement_received，不允许登记退款；
 *    asset / warranty 初始 warranty_active，保留保修期限和剩余天数；
 *  - 期限只取用户确认值：条目未给 deadline 时继承本次请求的截止日，否则保持 null；
 *    绝不按购买日/收货日推算，warranty_expiry 未给也保持 null（剩余天数为 null）；
 *  - 退款只记录真实到账（POST refund），金额全部用「分」；累计到账 >= 已确认可退金额才 settled，
 *    超出剩余可退金额一律 409 over_refund；换货/资产/保修条目不可登记退款；
 *  - 原账本 transactions 只读：源交易与退款流水通过 after_sales_ledger_links 关联，
 *    本模块不新增、不修改、不删除任何 transactions 行，也不自动伪造退款；
 *  - 跨模块流水分配互斥（见 ledger-allocations.ts）：一笔实际退款流水只能占用一次，已被报销到账 settlement
 *    或其它退款记录占用的流水一律拒绝新写入，本次退款金额也不得超过流水金额；同一幂等键的合法重试仍先返回原结果；
 *  - 所有写操作带 case.version 乐观锁（expected_version），冲突返回 409 + latest；
 *    退款另有 (owner_id, idempotency_key) 幂等：同键同载荷重放原结果，同键异载荷 409；
 *  - 仅 owner 可读写；其他成员对已存在售后单返回 403，列表只返回本人数据。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { z } from 'zod';
import { nowIso } from '../db/index.js';
import { HttpError, validDay } from './sync.js';
import { shanghaiYmd } from './period.js';
import { ensureTxnAllocationIndexes, findTxnAllocationConflict, throwTxnAllocationConflict } from './ledger-allocations.js';

/* -------------------------------------------------------------------------- */
/* 常量与类型                                                                  */
/* -------------------------------------------------------------------------- */

export const AFTER_SALES_RESOLUTIONS = ['return', 'exchange', 'asset', 'warranty'] as const;
export type AfterSalesResolution = (typeof AFTER_SALES_RESOLUTIONS)[number];

export const AFTER_SALES_ITEM_STATUSES = [
  'opened',
  'return_shipped',
  'awaiting_refund',
  'partially_refunded',
  'settled',
  'replacement_shipped',
  'replacement_received',
  'warranty_active',
] as const;
export type AfterSalesItemStatus = (typeof AFTER_SALES_ITEM_STATUSES)[number];

export const AFTER_SALES_CASE_STATUSES = ['open', 'partially_settled', 'settled'] as const;
export type AfterSalesCaseStatus = (typeof AFTER_SALES_CASE_STATUSES)[number];

export const AFTER_SALES_EVENT_TYPES = [
  'case_created',
  'item_opened',
  'return_shipped',
  'awaiting_refund',
  'partially_refunded',
  'settled',
  'replacement_shipped',
  'replacement_received',
  'warranty_active',
  'note_added',
  'deadline_updated',
  'warranty_updated',
  'shipment_updated',
  'asset_linked',
  'case_updated',
] as const;
export type AfterSalesEventType = (typeof AFTER_SALES_EVENT_TYPES)[number];

/** 单笔金额上限（分）：与报销/支付事件一致，防脏数据溢出。 */
export const MAX_AFTER_SALES_CENTS = 100_000_000_000;

const TERMINAL_ITEM_STATUSES = new Set<string>(['settled', 'replacement_received']);

export function isTerminalAfterSalesStatus(status: string): boolean {
  return TERMINAL_ITEM_STATUSES.has(status);
}

/** 售后单状态由条目状态派生：全部终结 = settled；部分终结 = partially_settled；否则 open。 */
export function deriveCaseStatus(items: Array<{ status: string }>): AfterSalesCaseStatus {
  if (items.length === 0) return 'open';
  const done = items.filter((i) => isTerminalAfterSalesStatus(i.status)).length;
  if (done === items.length) return 'settled';
  if (done > 0) return 'partially_settled';
  return 'open';
}

function utcMsOfYmd(ymd: string): number {
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return Date.UTC(y, m - 1, d);
}

/** fromYmd → toYmd 的整天数（正数表示 to 在 from 之后）。 */
export function daysBetweenYmd(fromYmd: string, toYmd: string): number {
  return Math.round((utcMsOfYmd(toYmd) - utcMsOfYmd(fromYmd)) / 86_400_000);
}

export type WarrantyState = {
  /** 条目自身填写的保修截止日；未填写为 null。 */
  warranty_expiry: string | null;
  /** 条目未填写时回落到已关联资产的 warranty_expiry；都没有为 null。 */
  warranty_expiry_effective: string | null;
  /** 距今天数；期限未知为 null（绝不编造）。已过期为负数。 */
  warranty_remaining_days: number | null;
  warranty_active: boolean;
};

export function computeWarrantyState(
  item: { warranty_expiry?: string | null; status?: string | null; resolution?: string | null },
  assetWarrantyExpiry: string | null | undefined = null,
  today: string = shanghaiYmd(),
): WarrantyState {
  const own = item.warranty_expiry ?? null;
  const effective = own ?? assetWarrantyExpiry ?? null;
  const days = effective ? daysBetweenYmd(today, effective) : null;
  const statusActive = item.status === 'warranty_active';
  const active = statusActive ? days === null || days >= 0 : days !== null && days >= 0;
  return {
    warranty_expiry: own,
    warranty_expiry_effective: effective,
    warranty_remaining_days: days,
    warranty_active: active,
  };
}

export function computeAfterSalesItemMoney(
  item: { resolution: string; refundable_cents: number },
  refundedRaw: number,
): { refundable_cents: number; refunded_cents: number; remaining_cents: number } {
  const refundable = item.resolution === 'return' ? Math.max(0, Math.round(item.refundable_cents || 0)) : 0;
  const refunded = Math.min(refundable, Math.max(0, Math.round(refundedRaw || 0)));
  return { refundable_cents: refundable, refunded_cents: refunded, remaining_cents: refundable - refunded };
}

export type DeadlineState = 'unknown' | 'upcoming' | 'due_today' | 'overdue';

export function deadlineStateOf(deadline: string | null | undefined, today: string = shanghaiYmd()): DeadlineState {
  if (!deadline) return 'unknown';
  const days = daysBetweenYmd(today, deadline);
  if (days < 0) return 'overdue';
  if (days === 0) return 'due_today';
  return 'upcoming';
}

/* -------------------------------------------------------------------------- */
/* 行类型                                                                      */
/* -------------------------------------------------------------------------- */

type CaseRow = {
  id: string;
  owner_id: string;
  source_txn_id: string | null;
  receipt_id: string | null;
  title: string;
  note: string | null;
  status: string;
  deadline: string | null;
  version: number;
  created_at: string;
  updated_at: string;
};

type ItemRow = {
  id: string;
  case_id: string;
  owner_id: string;
  line_no: number;
  name: string;
  quantity: number;
  paid_cents: number | null;
  refundable_cents: number;
  resolution: AfterSalesResolution;
  status: AfterSalesItemStatus;
  deadline: string | null;
  warranty_expiry: string | null;
  asset_id: string | null;
  asset_document_id: string | null;
  shipment_json: string | null;
  note: string | null;
  settled_at: string | null;
  version: number;
  created_at: string;
  updated_at: string;
};

type RefundRow = {
  id: string;
  case_id: string;
  item_id: string;
  owner_id: string;
  amount_cents: number;
  txn_id: string | null;
  occurred_at: string;
  note: string | null;
  idempotency_key: string;
  created_at: string;
};

type EventRow = {
  id: string;
  case_id: string;
  item_id: string | null;
  owner_id: string;
  type: string;
  from_status: string | null;
  to_status: string | null;
  note: string | null;
  meta_json: string | null;
  occurred_at: string;
  created_at: string;
};

type LinkRow = {
  id: string;
  owner_id: string;
  case_id: string;
  item_id: string | null;
  refund_id: string | null;
  relation_type: 'source' | 'refund';
  txn_id: string | null;
  receipt_id: string | null;
  amount_cents: number | null;
  created_at: string;
};

type TxnRow = {
  id: string;
  owner_id: string;
  amount: number;
  type: string;
  kind: string | null;
  confirm_status: string | null;
  note: string | null;
  counterparty: string | null;
  deleted_at: string | null;
};

export type AfterSalesItemView = {
  id: string;
  case_id: string;
  line_no: number;
  name: string;
  quantity: number;
  paid_cents: number | null;
  refundable_cents: number;
  refunded_cents: number;
  remaining_cents: number;
  resolution: AfterSalesResolution;
  status: AfterSalesItemStatus;
  deadline: string | null;
  deadline_state: DeadlineState;
  days_until_deadline: number | null;
  warranty_expiry: string | null;
  warranty_expiry_effective: string | null;
  warranty_remaining_days: number | null;
  warranty_active: boolean;
  asset_id: string | null;
  asset_document_id: string | null;
  shipment: Record<string, unknown> | null;
  note: string | null;
  settled_at: string | null;
  version: number;
  created_at: string;
  updated_at: string;
};

export type AfterSalesRefundView = {
  id: string;
  case_id: string;
  item_id: string;
  amount_cents: number;
  txn_id: string | null;
  occurred_at: string;
  note: string | null;
  idempotency_key: string;
  created_at: string;
};

export type AfterSalesEventView = {
  id: string;
  case_id: string;
  item_id: string | null;
  type: string;
  from_status: string | null;
  to_status: string | null;
  note: string | null;
  meta: Record<string, unknown> | null;
  occurred_at: string;
  created_at: string;
};

export type AfterSalesLinkView = {
  id: string;
  case_id: string;
  item_id: string | null;
  refund_id: string | null;
  relation_type: 'source' | 'refund';
  txn_id: string | null;
  receipt_id: string | null;
  amount_cents: number | null;
  created_at: string;
};

export type AfterSalesImpactAction =
  | 'return_shipped'
  | 'adjust_inventory'
  | 'readd_shopping'
  | 'inventory_correct'
  | 'shopping_correct';

/** 「改一处先看影响」逐项回执：每个选择独立一条，重试时据此跳过已完成项。 */
export type AfterSalesImpactReceiptView = {
  id: string;
  case_id: string;
  item_id: string;
  action: AfterSalesImpactAction;
  status: 'ok' | 'skipped';
  result: Record<string, unknown> | null;
  source_receipt_id: string | null;
  created_at: string;
  updated_at: string;
};

export type AfterSalesCaseView = {
  id: string;
  owner_id: string;
  title: string;
  note: string | null;
  status: AfterSalesCaseStatus;
  deadline: string | null;
  source_txn_id: string | null;
  receipt_id: string | null;
  version: number;
  created_at: string;
  updated_at: string;
  items: AfterSalesItemView[];
  refunds: AfterSalesRefundView[];
  events: AfterSalesEventView[];
  links: AfterSalesLinkView[];
  impact_receipts: AfterSalesImpactReceiptView[];
  totals: {
    item_count: number;
    settled_item_count: number;
    refundable_cents: number;
    refunded_cents: number;
    remaining_cents: number;
  };
};

export type AfterSalesReminder = {
  key: string;
  kind: 'deadline' | 'waiting_refund';
  priority: 'overdue' | 'waiting_refund' | 'upcoming';
  case_id: string;
  item_id: string;
  case_title: string;
  item_name: string;
  resolution: AfterSalesResolution;
  status: AfterSalesItemStatus;
  deadline: string | null;
  days_until: number | null;
  remaining_cents: number;
  message: string;
};

/* -------------------------------------------------------------------------- */
/* Schema                                                                      */
/* -------------------------------------------------------------------------- */

export const AFTER_SALES_SCHEMA_SQL = `
CREATE TABLE IF NOT EXISTS after_sales_cases (
  id             TEXT PRIMARY KEY,
  owner_id       TEXT NOT NULL,
  source_txn_id  TEXT,
  receipt_id     TEXT,
  title          TEXT NOT NULL,
  note           TEXT,
  status         TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','partially_settled','settled')),
  deadline       TEXT,
  version        INTEGER NOT NULL DEFAULT 1,
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_after_sales_cases_owner ON after_sales_cases(owner_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS after_sales_items (
  id                 TEXT PRIMARY KEY,
  case_id            TEXT NOT NULL REFERENCES after_sales_cases(id) ON DELETE CASCADE,
  owner_id           TEXT NOT NULL,
  line_no            INTEGER NOT NULL,
  name               TEXT NOT NULL,
  quantity           REAL NOT NULL DEFAULT 1,
  paid_cents         INTEGER,
  refundable_cents   INTEGER NOT NULL DEFAULT 0 CHECK (refundable_cents >= 0),
  resolution         TEXT NOT NULL CHECK (resolution IN ('return','exchange','asset','warranty')),
  status             TEXT NOT NULL CHECK (status IN ('opened','return_shipped','awaiting_refund','partially_refunded','settled','replacement_shipped','replacement_received','warranty_active')),
  deadline           TEXT,
  warranty_expiry    TEXT,
  asset_id           TEXT,
  asset_document_id  TEXT,
  shipment_json      TEXT,
  note               TEXT,
  settled_at         TEXT,
  version            INTEGER NOT NULL DEFAULT 1,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_after_sales_items_case ON after_sales_items(case_id, line_no);
CREATE INDEX IF NOT EXISTS ix_after_sales_items_owner ON after_sales_items(owner_id);

CREATE TABLE IF NOT EXISTS after_sales_refunds (
  id               TEXT PRIMARY KEY,
  case_id          TEXT NOT NULL REFERENCES after_sales_cases(id) ON DELETE CASCADE,
  item_id          TEXT NOT NULL REFERENCES after_sales_items(id) ON DELETE CASCADE,
  owner_id         TEXT NOT NULL,
  amount_cents     INTEGER NOT NULL CHECK (amount_cents > 0),
  txn_id           TEXT,
  occurred_at      TEXT NOT NULL,
  note             TEXT,
  idempotency_key  TEXT NOT NULL,
  created_at       TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_after_sales_refunds_idem ON after_sales_refunds(owner_id, idempotency_key);
CREATE INDEX IF NOT EXISTS ix_after_sales_refunds_item ON after_sales_refunds(item_id, created_at);

CREATE TABLE IF NOT EXISTS after_sales_events (
  id           TEXT PRIMARY KEY,
  case_id      TEXT NOT NULL REFERENCES after_sales_cases(id) ON DELETE CASCADE,
  item_id      TEXT,
  owner_id     TEXT NOT NULL,
  type         TEXT NOT NULL,
  from_status  TEXT,
  to_status    TEXT,
  note         TEXT,
  meta_json    TEXT,
  occurred_at  TEXT NOT NULL,
  created_at   TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_after_sales_events_case ON after_sales_events(case_id, created_at);

CREATE TABLE IF NOT EXISTS after_sales_ledger_links (
  id             TEXT PRIMARY KEY,
  owner_id       TEXT NOT NULL,
  case_id        TEXT NOT NULL REFERENCES after_sales_cases(id) ON DELETE CASCADE,
  item_id        TEXT,
  refund_id      TEXT,
  relation_type  TEXT NOT NULL CHECK (relation_type IN ('source','refund')),
  txn_id         TEXT,
  receipt_id     TEXT,
  amount_cents   INTEGER,
  created_at     TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_after_sales_links_refund_txn
  ON after_sales_ledger_links(txn_id) WHERE relation_type = 'refund' AND txn_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS ux_after_sales_links_refund
  ON after_sales_ledger_links(refund_id) WHERE refund_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_after_sales_links_case ON after_sales_ledger_links(case_id);

CREATE TABLE IF NOT EXISTS after_sales_impact_receipts (
  id                TEXT PRIMARY KEY,
  owner_id          TEXT NOT NULL,
  case_id           TEXT NOT NULL REFERENCES after_sales_cases(id) ON DELETE CASCADE,
  item_id           TEXT NOT NULL,
  action            TEXT NOT NULL,
  idempotency_key   TEXT NOT NULL,
  fingerprint       TEXT NOT NULL,
  status            TEXT NOT NULL CHECK (status IN ('ok','skipped')),
  result_json       TEXT,
  source_receipt_id TEXT,
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_after_sales_impact_idem
  ON after_sales_impact_receipts(owner_id, idempotency_key, action);
CREATE UNIQUE INDEX IF NOT EXISTS ux_after_sales_impact_correction
  ON after_sales_impact_receipts(owner_id, source_receipt_id, action) WHERE source_receipt_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_after_sales_impact_case
  ON after_sales_impact_receipts(case_id, item_id, created_at);
`;

/** 幂等建表（不触碰任何既有表；旧库升级时可直接调用）。 */
export function ensureAfterSalesSchema(db: Database.Database): void {
  db.exec(AFTER_SALES_SCHEMA_SQL);
}

/* -------------------------------------------------------------------------- */
/* 通用小工具                                                                  */
/* -------------------------------------------------------------------------- */

function tableExists(db: Database.Database, name: string): boolean {
  const row = db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name) as
    | { x: number }
    | undefined;
  return !!row;
}

function parseJsonObject(raw: string | null | undefined): Record<string, unknown> | null {
  if (!raw) return null;
  try {
    const v = JSON.parse(raw) as unknown;
    return v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

function invalidBody(error: z.ZodError): HttpError {
  const issue = error.issues[0];
  const p = issue && issue.path.length ? issue.path.join('.') : '';
  return new HttpError(400, 'invalid_body', `参数无效${p ? `（${p}）` : ''}：${issue?.message ?? '格式错误'}`);
}

function yuan(cents: number): string {
  return (Math.max(0, cents) / 100).toFixed(2);
}

/* -------------------------------------------------------------------------- */
/* Zod 入参                                                                    */
/* -------------------------------------------------------------------------- */

const idSchema = z.string().trim().min(1).max(128);
const centsSchema = z.number().int().min(0).max(MAX_AFTER_SALES_CENTS);

/** 可空日期：'' / null 归一为 null（显式清空未知期限），其余必须是真实 YYYY-MM-DD。 */
const nullableDay = z.preprocess(
  (v) => (typeof v === 'string' ? (v.trim() === '' ? null : v.trim()) : v),
  z
    .string()
    .refine((s) => validDay(s), '日期格式须为 YYYY-MM-DD')
    .nullable(),
);
const optionalDay = nullableDay.optional();

const optionalText = (max: number) => z.string().trim().max(max);

const shipmentSchema = z
  .object({
    carrier: optionalText(60).optional(),
    tracking_no: optionalText(120).optional(),
    tracking_url: optionalText(500).optional(),
    note: optionalText(300).optional(),
  })
  .strict();

function cleanShipment(value: z.infer<typeof shipmentSchema> | null | undefined): Record<string, unknown> | null {
  if (!value) return null;
  const out: Record<string, unknown> = {};
  for (const k of ['carrier', 'tracking_no', 'tracking_url', 'note'] as const) {
    const v = value[k];
    if (typeof v === 'string' && v.trim() !== '') out[k] = v.trim();
  }
  return Object.keys(out).length ? out : null;
}

const createItemSchema = z.object({
  name: z.string().trim().min(1).max(200),
  quantity: z.number().finite().positive().max(100_000).optional(),
  paid_cents: centsSchema.optional(),
  refundable_cents: centsSchema.optional(),
  resolution: z.enum(AFTER_SALES_RESOLUTIONS).optional(),
  deadline: optionalDay,
  warranty_expiry: optionalDay,
  asset_id: idSchema.nullable().optional(),
  asset_document_id: idSchema.nullable().optional(),
  note: optionalText(1000).nullable().optional(),
});

const createCaseSchema = z.object({
  source_txn_id: idSchema.optional(),
  transaction_id: idSchema.optional(),
  txn_id: idSchema.optional(),
  receipt_id: idSchema.optional(),
  title: optionalText(200).optional(),
  note: optionalText(4000).nullable().optional(),
  deadline: optionalDay,
  resolution: z.enum(AFTER_SALES_RESOLUTIONS).optional(),
  items: z.array(createItemSchema).min(1).max(50),
});

const refundSchema = z.object({
  item_id: idSchema,
  amount_cents: z.number().int().positive().max(MAX_AFTER_SALES_CENTS),
  expected_version: z.number().int().positive(),
  idempotency_key: z.string().trim().min(1).max(128),
  txn_id: idSchema.nullable().optional(),
  transaction_id: idSchema.nullable().optional(),
  occurred_at: z
    .string()
    .trim()
    .max(40)
    .refine((s) => Number.isFinite(Date.parse(s)), '时间格式无效')
    .optional(),
  note: optionalText(500).nullable().optional(),
});

const eventSchema = z.object({
  item_id: idSchema.nullable().optional(),
  type: z.enum([
    'return_shipped',
    'awaiting_refund',
    'replacement_shipped',
    'replacement_received',
    'note',
    'note_added',
  ]),
  note: optionalText(2000).nullable().optional(),
  shipment: shipmentSchema.nullable().optional(),
  occurred_at: z
    .string()
    .trim()
    .max(40)
    .refine((s) => Number.isFinite(Date.parse(s)), '时间格式无效')
    .optional(),
  expected_version: z.number().int().positive().optional(),
});

const updateItemSchema = z.object({
  id: idSchema,
  expected_version: z.number().int().positive().optional(),
  deadline: optionalDay,
  warranty_expiry: optionalDay,
  note: optionalText(2000).nullable().optional(),
  shipment: shipmentSchema.nullable().optional(),
});

const updateCaseSchema = z.object({
  expected_version: z.number().int().positive().optional(),
  title: optionalText(200).optional(),
  note: optionalText(4000).nullable().optional(),
  deadline: optionalDay,
  items: z.array(updateItemSchema).max(50).optional(),
});

const linkAssetSchema = z.object({
  item_id: idSchema,
  asset_id: idSchema,
  asset_document_id: idSchema.nullable().optional(),
  expected_version: z.number().int().positive().optional(),
  warranty_expiry: optionalDay,
  note: optionalText(500).nullable().optional(),
});

/* -------------------------------------------------------------------------- */
/* 归属校验                                                                    */
/* -------------------------------------------------------------------------- */

function getOwnCaseRow(db: Database.Database, ownerId: string, caseId: string): CaseRow {
  const row = db.prepare(`SELECT * FROM after_sales_cases WHERE id = ?`).get(caseId) as CaseRow | undefined;
  if (!row) throw new HttpError(404, 'after_sales_not_found', '售后单不存在');
  if (row.owner_id !== ownerId) throw new HttpError(403, 'forbidden', '仅本人可查看或操作该售后单');
  return row;
}

function loadItems(db: Database.Database, caseId: string): ItemRow[] {
  return db
    .prepare(`SELECT * FROM after_sales_items WHERE case_id = ? ORDER BY line_no ASC, rowid ASC`)
    .all(caseId) as ItemRow[];
}

function loadItem(db: Database.Database, caseId: string, itemId: string): ItemRow {
  const row = db.prepare(`SELECT * FROM after_sales_items WHERE id = ? AND case_id = ?`).get(itemId, caseId) as
    | ItemRow
    | undefined;
  if (!row) throw new HttpError(404, 'item_not_found', '售后条目不存在', { item_id: itemId });
  return row;
}

function assertCaseVersion(db: Database.Database, row: CaseRow, expected: number | undefined | null): void {
  if (expected === undefined || expected === null) return;
  if (expected !== row.version) {
    throw new HttpError(409, 'version_conflict', '售后单已被修改，请按最新状态重试', {
      latest: buildCaseView(db, row),
      current_version: row.version,
      expected_version: expected,
    });
  }
}

function requireOwnedTransaction(
  db: Database.Database,
  ownerId: string,
  txnId: string,
  notFoundCode = 'transaction_not_found',
): TxnRow {
  const row = db
    .prepare(
      `SELECT id, owner_id, amount, type, kind, confirm_status, note, counterparty, deleted_at
         FROM transactions WHERE id = ?`,
    )
    .get(txnId) as TxnRow | undefined;
  if (!row || row.deleted_at || row.owner_id !== ownerId) {
    throw new HttpError(404, notFoundCode, '关联的交易不存在或不属于当前成员');
  }
  return row;
}

function requireOwnedReceipt(db: Database.Database, ownerId: string, receiptId: string): { receiptId: string; txnId: string | null } {
  if (!tableExists(db, 'receipt_commits')) {
    throw new HttpError(404, 'receipt_not_found', '小票不存在或不属于当前成员');
  }
  const row = db
    .prepare(`SELECT receipt_id, owner_id, result_json FROM receipt_commits WHERE receipt_id = ? AND owner_id = ?`)
    .get(receiptId, ownerId) as { receipt_id: string; owner_id: string; result_json: string } | undefined;
  if (!row) throw new HttpError(404, 'receipt_not_found', '小票不存在或不属于当前成员');
  let txnId: string | null = null;
  try {
    const result = JSON.parse(row.result_json) as {
      steps?: { transaction?: { transaction_id?: unknown; id?: unknown } };
    };
    const t = result?.steps?.transaction;
    if (t && typeof t.transaction_id === 'string' && t.transaction_id) txnId = t.transaction_id;
    else if (t && typeof t.id === 'string' && t.id) txnId = t.id;
  } catch {
    // 损坏的回执不阻断：只丢失自动识别源交易的便利，仍可凭 receipt_id 建立售后单
  }
  return { receiptId: row.receipt_id, txnId };
}

type AssetRow = { id: string; name: string | null; warranty_expiry: string | null; status: string | null };

function requireAsset(db: Database.Database, assetId: string): AssetRow {
  if (!tableExists(db, 'assets')) throw new HttpError(404, 'asset_not_found', '关联的资产不存在');
  const row = db
    .prepare(`SELECT id, name, warranty_expiry, status, deleted_at FROM assets WHERE id = ?`)
    .get(assetId) as (AssetRow & { deleted_at: string | null }) | undefined;
  if (!row || row.deleted_at) throw new HttpError(404, 'asset_not_found', '关联的资产不存在');
  return row;
}

function requireAssetDocument(
  db: Database.Database,
  ownerId: string,
  docId: string,
  expectedAssetId: string | null,
): { id: string; asset_id: string } {
  if (!tableExists(db, 'asset_documents')) {
    throw new HttpError(404, 'asset_document_not_found', '关联的资产文档不存在');
  }
  const row = db
    .prepare(`SELECT id, asset_id, owner_id, visibility, deleted_at FROM asset_documents WHERE id = ?`)
    .get(docId) as
    | { id: string; asset_id: string; owner_id: string; visibility: string | null; deleted_at: string | null }
    | undefined;
  if (!row || row.deleted_at) throw new HttpError(404, 'asset_document_not_found', '关联的资产文档不存在');
  if (row.visibility === 'self' && row.owner_id !== ownerId) {
    throw new HttpError(404, 'asset_document_not_found', '关联的资产文档不存在');
  }
  if (expectedAssetId && row.asset_id !== expectedAssetId) {
    throw new HttpError(400, 'asset_document_mismatch', '资产文档不属于所选资产');
  }
  return { id: row.id, asset_id: row.asset_id };
}

/* -------------------------------------------------------------------------- */
/* 视图构建                                                                    */
/* -------------------------------------------------------------------------- */

export function buildCaseView(db: Database.Database, caseRow: CaseRow, today: string = shanghaiYmd()): AfterSalesCaseView {
  const items = loadItems(db, caseRow.id);
  const refunds = db
    .prepare(`SELECT * FROM after_sales_refunds WHERE case_id = ? ORDER BY created_at ASC, rowid ASC`)
    .all(caseRow.id) as RefundRow[];
  const events = db
    .prepare(`SELECT * FROM after_sales_events WHERE case_id = ? ORDER BY created_at ASC, rowid ASC`)
    .all(caseRow.id) as EventRow[];
  const links = db
    .prepare(`SELECT * FROM after_sales_ledger_links WHERE case_id = ? ORDER BY created_at ASC, rowid ASC`)
    .all(caseRow.id) as LinkRow[];

  const refundedByItem = new Map<string, number>();
  for (const r of refunds) refundedByItem.set(r.item_id, (refundedByItem.get(r.item_id) ?? 0) + r.amount_cents);

  const assetWarranty = new Map<string, string | null>();
  const assetIds = [...new Set(items.map((i) => i.asset_id).filter((v): v is string => !!v))];
  if (assetIds.length > 0 && tableExists(db, 'assets')) {
    const placeholders = assetIds.map(() => '?').join(',');
    try {
      const rows = db
        .prepare(`SELECT id, warranty_expiry FROM assets WHERE id IN (${placeholders})`)
        .all(...assetIds) as Array<{ id: string; warranty_expiry: string | null }>;
      for (const r of rows) assetWarranty.set(r.id, r.warranty_expiry ?? null);
    } catch {
      // 资产表结构异常时不影响售后视图：保修期限按条目自身值展示
    }
  }

  let totalRefundable = 0;
  let totalRefunded = 0;
  let settledCount = 0;

  const itemViews: AfterSalesItemView[] = items.map((item) => {
    const money = computeAfterSalesItemMoney(item, refundedByItem.get(item.id) ?? 0);
    totalRefundable += money.refundable_cents;
    totalRefunded += money.refunded_cents;
    if (isTerminalAfterSalesStatus(item.status)) settledCount += 1;

    const deadlineDays = item.deadline ? daysBetweenYmd(today, item.deadline) : null;
    const warranty = computeWarrantyState(item, item.asset_id ? assetWarranty.get(item.asset_id) ?? null : null, today);
    return {
      id: item.id,
      case_id: item.case_id,
      line_no: item.line_no,
      name: item.name,
      quantity: item.quantity,
      paid_cents: item.paid_cents ?? null,
      refundable_cents: money.refundable_cents,
      refunded_cents: money.refunded_cents,
      remaining_cents: money.remaining_cents,
      resolution: item.resolution,
      status: item.status,
      deadline: item.deadline ?? null,
      deadline_state: deadlineStateOf(item.deadline, today),
      days_until_deadline: deadlineDays,
      warranty_expiry: warranty.warranty_expiry,
      warranty_expiry_effective: warranty.warranty_expiry_effective,
      warranty_remaining_days: warranty.warranty_remaining_days,
      warranty_active: warranty.warranty_active,
      asset_id: item.asset_id ?? null,
      asset_document_id: item.asset_document_id ?? null,
      shipment: parseJsonObject(item.shipment_json),
      note: item.note ?? null,
      settled_at: item.settled_at ?? null,
      version: item.version,
      created_at: item.created_at,
      updated_at: item.updated_at,
    };
  });

  return {
    id: caseRow.id,
    owner_id: caseRow.owner_id,
    title: caseRow.title,
    note: caseRow.note ?? null,
    status: deriveCaseStatus(itemViews),
    deadline: caseRow.deadline ?? null,
    source_txn_id: caseRow.source_txn_id ?? null,
    receipt_id: caseRow.receipt_id ?? null,
    version: caseRow.version,
    created_at: caseRow.created_at,
    updated_at: caseRow.updated_at,
    items: itemViews,
    refunds: refunds.map((r) => ({
      id: r.id,
      case_id: r.case_id,
      item_id: r.item_id,
      amount_cents: r.amount_cents,
      txn_id: r.txn_id ?? null,
      occurred_at: r.occurred_at,
      note: r.note ?? null,
      idempotency_key: r.idempotency_key,
      created_at: r.created_at,
    })),
    events: events.map((e) => ({
      id: e.id,
      case_id: e.case_id,
      item_id: e.item_id ?? null,
      type: e.type,
      from_status: e.from_status ?? null,
      to_status: e.to_status ?? null,
      note: e.note ?? null,
      meta: parseJsonObject(e.meta_json),
      occurred_at: e.occurred_at,
      created_at: e.created_at,
    })),
    links: links.map((l) => ({
      id: l.id,
      case_id: l.case_id,
      item_id: l.item_id ?? null,
      refund_id: l.refund_id ?? null,
      relation_type: l.relation_type,
      txn_id: l.txn_id ?? null,
      receipt_id: l.receipt_id ?? null,
      amount_cents: l.amount_cents ?? null,
      created_at: l.created_at,
    })),
    impact_receipts: loadImpactReceipts(db, caseRow.id),
    totals: {
      item_count: itemViews.length,
      settled_item_count: settledCount,
      refundable_cents: totalRefundable,
      refunded_cents: totalRefunded,
      remaining_cents: totalRefundable - totalRefunded,
    },
  };
}

function reloadCaseView(db: Database.Database, caseId: string): AfterSalesCaseView {
  const fresh = db.prepare(`SELECT * FROM after_sales_cases WHERE id = ?`).get(caseId) as CaseRow;
  return buildCaseView(db, fresh);
}

function refreshCaseStatus(db: Database.Database, caseId: string, ts: string): void {
  const status = deriveCaseStatus(loadItems(db, caseId));
  db.prepare(`UPDATE after_sales_cases SET status = ? WHERE id = ?`).run(status, caseId);
}

/* -------------------------------------------------------------------------- */
/* 事件写入                                                                    */
/* -------------------------------------------------------------------------- */

type PendingEvent = {
  itemId: string | null;
  type: AfterSalesEventType;
  fromStatus?: string | null;
  toStatus?: string | null;
  note?: string | null;
  meta?: Record<string, unknown> | null;
  occurredAt?: string | null;
};

function insertEvent(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  ts: string,
  ev: PendingEvent,
): AfterSalesEventView {
  const id = randomUUID();
  const occurredAt = ev.occurredAt ?? ts;
  db.prepare(
    `INSERT INTO after_sales_events
       (id, case_id, item_id, owner_id, type, from_status, to_status, note, meta_json, occurred_at, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    id,
    caseId,
    ev.itemId ?? null,
    ownerId,
    ev.type,
    ev.fromStatus ?? null,
    ev.toStatus ?? null,
    ev.note ?? null,
    ev.meta ? JSON.stringify(ev.meta) : null,
    occurredAt,
    ts,
  );
  return {
    id,
    case_id: caseId,
    item_id: ev.itemId ?? null,
    type: ev.type,
    from_status: ev.fromStatus ?? null,
    to_status: ev.toStatus ?? null,
    note: ev.note ?? null,
    meta: ev.meta ?? null,
    occurred_at: occurredAt,
    created_at: ts,
  };
}

function normalizeOccurredAt(raw: string | undefined, fallback: string): string {
  if (!raw) return fallback;
  const ms = Date.parse(raw);
  return Number.isFinite(ms) ? new Date(ms).toISOString() : fallback;
}

/* -------------------------------------------------------------------------- */
/* 创建                                                                        */
/* -------------------------------------------------------------------------- */

const initialStatusOf = (resolution: AfterSalesResolution): AfterSalesItemStatus =>
  resolution === 'asset' || resolution === 'warranty' ? 'warranty_active' : 'opened';

export function createAfterSalesCase(db: Database.Database, ownerId: string, rawBody: unknown): AfterSalesCaseView {
  const parsed = createCaseSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;

  const run = db.transaction((): AfterSalesCaseView => {
    const inputTxnId = body.source_txn_id ?? body.transaction_id ?? body.txn_id ?? null;
    const receiptId = body.receipt_id ?? null;
    if (!inputTxnId && !receiptId) {
      throw new HttpError(400, 'source_required', '售后单必须关联本人名下的交易或小票');
    }

    let sourceTxn: TxnRow | null = null;
    if (inputTxnId) sourceTxn = requireOwnedTransaction(db, ownerId, inputTxnId, 'source_transaction_not_found');

    let receipt: { receiptId: string; txnId: string | null } | null = null;
    if (receiptId) {
      receipt = requireOwnedReceipt(db, ownerId, receiptId);
      if (!sourceTxn && receipt.txnId) {
        sourceTxn = requireOwnedTransaction(db, ownerId, receipt.txnId, 'source_transaction_not_found');
      }
    }

    const ts = nowIso();
    const caseId = randomUUID();

    type NormalizedItem = {
      id: string;
      name: string;
      quantity: number;
      paidCents: number | null;
      refundableCents: number;
      resolution: AfterSalesResolution;
      status: AfterSalesItemStatus;
      deadline: string | null;
      warrantyExpiry: string | null;
      assetId: string | null;
      assetDocId: string | null;
      note: string | null;
    };

    const normalized: NormalizedItem[] = body.items.map((it, idx) => {
      const resolution = it.resolution ?? body.resolution;
      if (!resolution) {
        throw new HttpError(400, 'invalid_body', `第 ${idx + 1} 项缺少 resolution（return / exchange / asset / warranty）`);
      }
      const refundableCents = it.refundable_cents ?? 0;
      if (resolution === 'return') {
        if (refundableCents <= 0) {
          throw new HttpError(400, 'invalid_refundable', `第 ${idx + 1} 项为退货，须填写用户确认可退金额 refundable_cents（正整数，单位分）`);
        }
      } else if (refundableCents > 0) {
        throw new HttpError(400, 'non_return_refundable', `第 ${idx + 1} 项为 ${resolution}，不可填写可退金额（不得虚构退款）`);
      }

      let assetId: string | null = it.asset_id ?? null;
      let assetDocId: string | null = it.asset_document_id ?? null;
      if (assetDocId) {
        const doc = requireAssetDocument(db, ownerId, assetDocId, assetId);
        if (!assetId) assetId = doc.asset_id;
      }
      if (assetId) requireAsset(db, assetId);

      // 期限只取用户确认值：条目显式给出（含 null）优先，否则继承本次请求的 deadline，再否则 null。
      const deadline = it.deadline !== undefined ? it.deadline : body.deadline ?? null;
      const warrantyExpiry = it.warranty_expiry !== undefined ? it.warranty_expiry : null;

      return {
        id: randomUUID(),
        name: it.name,
        quantity: it.quantity ?? 1,
        paidCents: it.paid_cents ?? null,
        refundableCents,
        resolution,
        status: initialStatusOf(resolution),
        deadline,
        warrantyExpiry,
        assetId,
        assetDocId,
        note: it.note ?? null,
      };
    });

    const first = normalized[0]!;
    const fallbackTitle = `售后 · ${first.name}`;
    const rawTitle = body.title ?? sourceTxn?.note ?? sourceTxn?.counterparty ?? fallbackTitle;
    const title = (rawTitle ?? '').trim().slice(0, 200) || fallbackTitle;
    const note = body.note ?? null;
    const caseStatus = deriveCaseStatus(normalized);

    db.prepare(
      `INSERT INTO after_sales_cases
         (id, owner_id, source_txn_id, receipt_id, title, note, status, deadline, version, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)`,
    ).run(caseId, ownerId, sourceTxn?.id ?? null, receipt?.receiptId ?? null, title, note, caseStatus, body.deadline ?? null, ts, ts);

    const insertItem = db.prepare(
      `INSERT INTO after_sales_items
         (id, case_id, owner_id, line_no, name, quantity, paid_cents, refundable_cents, resolution, status,
          deadline, warranty_expiry, asset_id, asset_document_id, shipment_json, note, settled_at, version, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)`,
    );
    normalized.forEach((it, idx) => {
      insertItem.run(
        it.id,
        caseId,
        ownerId,
        idx + 1,
        it.name,
        it.quantity,
        it.paidCents,
        it.refundableCents,
        it.resolution,
        it.status,
        it.deadline,
        it.warrantyExpiry,
        it.assetId,
        it.assetDocId,
        null,
        it.note,
        null,
        ts,
        ts,
      );
    });

    // 新关系表：源交易/小票 ↔ 售后单（不改写原账本）
    db.prepare(
      `INSERT INTO after_sales_ledger_links
         (id, owner_id, case_id, item_id, refund_id, relation_type, txn_id, receipt_id, amount_cents, created_at)
       VALUES (?, ?, ?, NULL, NULL, 'source', ?, ?, ?, ?)`,
    ).run(
      randomUUID(),
      ownerId,
      caseId,
      sourceTxn?.id ?? null,
      receipt?.receiptId ?? null,
      sourceTxn ? Math.round(Number(sourceTxn.amount) * 100) : null,
      ts,
    );

    insertEvent(db, ownerId, caseId, ts, {
      itemId: null,
      type: 'case_created',
      note: body.note ?? null,
      meta: {
        source_txn_id: sourceTxn?.id ?? null,
        receipt_id: receipt?.receiptId ?? null,
        item_count: normalized.length,
      },
    });
    for (const it of normalized) {
      insertEvent(db, ownerId, caseId, ts, {
        itemId: it.id,
        type: 'item_opened',
        fromStatus: null,
        toStatus: it.status,
        note: it.note,
        meta: {
          resolution: it.resolution,
          refundable_cents: it.refundableCents,
          deadline: it.deadline,
          warranty_expiry: it.warrantyExpiry,
        },
      });
    }

    const caseRow = db.prepare(`SELECT * FROM after_sales_cases WHERE id = ?`).get(caseId) as CaseRow;
    return buildCaseView(db, caseRow);
  });

  return run.immediate();
}

/* -------------------------------------------------------------------------- */
/* 列表 / 详情                                                                 */
/* -------------------------------------------------------------------------- */

export type AfterSalesSummary = {
  total: number;
  open: number;
  partially_settled: number;
  settled: number;
  refundable_cents: number;
  refunded_cents: number;
  remaining_cents: number;
};

export type ListAfterSalesOptions = {
  status?: unknown;
  resolution?: unknown;
  limit?: unknown;
  offset?: unknown;
};

function parseListInt(raw: unknown, fallback: number, min: number, max: number, label: string): number {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const n = typeof raw === 'number' ? raw : typeof raw === 'string' ? Number(raw) : NaN;
  if (!Number.isFinite(n) || !Number.isInteger(n) || n < min || n > max) {
    throw new HttpError(400, 'invalid_query', `${label} 须为 ${min}..${max} 的整数`);
  }
  return n;
}

export function listAfterSalesCases(
  db: Database.Database,
  ownerId: string,
  opts: ListAfterSalesOptions = {},
): { items: AfterSalesCaseView[]; count: number; summary: AfterSalesSummary } {
  let statusFilter: AfterSalesCaseStatus | null = null;
  if (opts.status !== undefined && opts.status !== null && opts.status !== '' && opts.status !== 'all') {
    if (typeof opts.status !== 'string' || !(AFTER_SALES_CASE_STATUSES as readonly string[]).includes(opts.status)) {
      throw new HttpError(400, 'invalid_query', `status 仅支持 all / ${AFTER_SALES_CASE_STATUSES.join(' / ')}`);
    }
    statusFilter = opts.status as AfterSalesCaseStatus;
  }
  let resolutionFilter: AfterSalesResolution | null = null;
  if (
    opts.resolution !== undefined &&
    opts.resolution !== null &&
    opts.resolution !== '' &&
    opts.resolution !== 'all'
  ) {
    if (
      typeof opts.resolution !== 'string' ||
      !(AFTER_SALES_RESOLUTIONS as readonly string[]).includes(opts.resolution)
    ) {
      throw new HttpError(400, 'invalid_query', `resolution 仅支持 all / ${AFTER_SALES_RESOLUTIONS.join(' / ')}`);
    }
    resolutionFilter = opts.resolution as AfterSalesResolution;
  }
  const limit = parseListInt(opts.limit, 50, 1, 200, 'limit');
  const offset = parseListInt(opts.offset, 0, 0, 1_000_000, 'offset');

  const rows = db
    .prepare(`SELECT * FROM after_sales_cases WHERE owner_id = ? ORDER BY updated_at DESC, rowid DESC`)
    .all(ownerId) as CaseRow[];
  const all = rows.map((r) => buildCaseView(db, r));

  const summary: AfterSalesSummary = {
    total: all.length,
    open: 0,
    partially_settled: 0,
    settled: 0,
    refundable_cents: 0,
    refunded_cents: 0,
    remaining_cents: 0,
  };
  for (const v of all) {
    summary[v.status] += 1;
    summary.refundable_cents += v.totals.refundable_cents;
    summary.refunded_cents += v.totals.refunded_cents;
    summary.remaining_cents += v.totals.remaining_cents;
  }

  let filtered = all;
  if (statusFilter) filtered = filtered.filter((v) => v.status === statusFilter);
  if (resolutionFilter) filtered = filtered.filter((v) => v.items.some((i) => i.resolution === resolutionFilter));
  return { items: filtered.slice(offset, offset + limit), count: filtered.length, summary };
}

export function getAfterSalesCase(db: Database.Database, ownerId: string, caseId: string): AfterSalesCaseView {
  const row = getOwnCaseRow(db, ownerId, caseId);
  return buildCaseView(db, row);
}

/* -------------------------------------------------------------------------- */
/* 更新（期限 / 备注 / 物流占位 / 标题）                                        */
/* -------------------------------------------------------------------------- */

export function updateAfterSalesCase(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawBody: unknown,
): AfterSalesCaseView & { changed: boolean } {
  const parsed = updateCaseSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;

  const run = db.transaction((): AfterSalesCaseView & { changed: boolean } => {
    const caseRow = getOwnCaseRow(db, ownerId, caseId);
    assertCaseVersion(db, caseRow, body.expected_version);

    const ts = nowIso();
    const pendingEvents: PendingEvent[] = [];
    let changed = false;

    let nextTitle = caseRow.title;
    let nextNote = caseRow.note ?? null;
    let nextDeadline = caseRow.deadline ?? null;

    if (body.title !== undefined && body.title !== caseRow.title) {
      nextTitle = body.title;
      changed = true;
      pendingEvents.push({
        itemId: null,
        type: 'case_updated',
        note: null,
        meta: { field: 'title', from: caseRow.title, to: body.title },
      });
    }
    if (body.note !== undefined) {
      const noteValue = body.note ?? null;
      if (noteValue !== (caseRow.note ?? null)) {
        nextNote = noteValue;
        changed = true;
        pendingEvents.push({
          itemId: null,
          type: noteValue ? 'note_added' : 'case_updated',
          note: noteValue,
          meta: noteValue ? { scope: 'case' } : { field: 'note', from: caseRow.note ?? null, to: null },
        });
      }
    }
    if (body.deadline !== undefined) {
      const deadlineValue = body.deadline ?? null;
      if (deadlineValue !== (caseRow.deadline ?? null)) {
        nextDeadline = deadlineValue;
        changed = true;
        pendingEvents.push({
          itemId: null,
          type: 'deadline_updated',
          note: null,
          meta: { scope: 'case', from: caseRow.deadline ?? null, to: deadlineValue },
        });
      }
    }

    for (const patch of body.items ?? []) {
      const item = loadItem(db, caseId, patch.id);
      if (patch.expected_version !== undefined && patch.expected_version !== item.version) {
        throw new HttpError(409, 'version_conflict', '售后条目已被修改，请按最新状态重试', {
          latest: buildCaseView(db, caseRow),
          current_version: item.version,
          current_case_version: caseRow.version,
          expected_version: patch.expected_version,
          item_id: item.id,
        });
      }

      let itemChanged = false;
      let nextItemDeadline = item.deadline ?? null;
      let nextWarranty = item.warranty_expiry ?? null;
      let nextItemNote = item.note ?? null;
      let nextShipmentJson = item.shipment_json ?? null;

      if (patch.deadline !== undefined) {
        const value = patch.deadline ?? null;
        if (value !== (item.deadline ?? null)) {
          nextItemDeadline = value;
          itemChanged = true;
          pendingEvents.push({
            itemId: item.id,
            type: 'deadline_updated',
            note: null,
            meta: { scope: 'item', from: item.deadline ?? null, to: value },
          });
        }
      }
      if (patch.warranty_expiry !== undefined) {
        const value = patch.warranty_expiry ?? null;
        if (value !== (item.warranty_expiry ?? null)) {
          nextWarranty = value;
          itemChanged = true;
          pendingEvents.push({
            itemId: item.id,
            type: 'warranty_updated',
            note: null,
            meta: { from: item.warranty_expiry ?? null, to: value },
          });
        }
      }
      if (patch.note !== undefined) {
        const value = patch.note ?? null;
        if (value !== (item.note ?? null)) {
          nextItemNote = value;
          itemChanged = true;
          pendingEvents.push({
            itemId: item.id,
            type: value ? 'note_added' : 'case_updated',
            note: value,
            meta: value ? { scope: 'item' } : { field: 'item_note', from: item.note ?? null, to: null },
          });
        }
      }
      if (patch.shipment !== undefined) {
        const cleaned = cleanShipment(patch.shipment);
        const nextJson = cleaned ? JSON.stringify(cleaned) : null;
        if (nextJson !== (item.shipment_json ?? null)) {
          nextShipmentJson = nextJson;
          itemChanged = true;
          pendingEvents.push({
            itemId: item.id,
            type: 'shipment_updated',
            note: null,
            meta: { from: parseJsonObject(item.shipment_json), to: cleaned },
          });
        }
      }

      if (itemChanged) {
        changed = true;
        db.prepare(
          `UPDATE after_sales_items
              SET deadline = ?, warranty_expiry = ?, note = ?, shipment_json = ?, version = version + 1, updated_at = ?
            WHERE id = ? AND case_id = ?`,
        ).run(nextItemDeadline, nextWarranty, nextItemNote, nextShipmentJson, ts, item.id, caseId);
      }
    }

    if (changed) {
      const status = deriveCaseStatus(loadItems(db, caseId));
      db.prepare(
        `UPDATE after_sales_cases
            SET title = ?, note = ?, deadline = ?, status = ?, version = version + 1, updated_at = ?
          WHERE id = ?`,
      ).run(nextTitle, nextNote, nextDeadline, status, ts, caseId);
      for (const ev of pendingEvents) insertEvent(db, ownerId, caseId, ts, ev);
    }

    return { ...reloadCaseView(db, caseId), changed };
  });

  return run.immediate();
}

/* -------------------------------------------------------------------------- */
/* 记录实际退款到账（幂等 + 乐观锁）                                           */
/* -------------------------------------------------------------------------- */

export function recordAfterSalesRefund(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawBody: unknown,
): AfterSalesCaseView & { refund: AfterSalesRefundView; idempotent: boolean } {
  const parsed = refundSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;
  const txnId = body.txn_id ?? body.transaction_id ?? null;

  const run = db.transaction((): AfterSalesCaseView & { refund: AfterSalesRefundView; idempotent: boolean } => {
    const caseRow = getOwnCaseRow(db, ownerId, caseId);

    // 幂等键先于版本校验：首笔成功但响应丢失时，客户端仍用旧 expected_version 重试应取回原结果。
    const existing = db
      .prepare(`SELECT * FROM after_sales_refunds WHERE owner_id = ? AND idempotency_key = ?`)
      .get(ownerId, body.idempotency_key) as RefundRow | undefined;
    if (existing) {
      const same =
        existing.case_id === caseId &&
        existing.item_id === body.item_id &&
        existing.amount_cents === body.amount_cents &&
        (existing.txn_id ?? null) === (txnId ?? null);
      if (!same) {
        throw new HttpError(409, 'idempotency_conflict', '该幂等键已用于另一笔退款记录，请核对后更换幂等键', {
          latest: buildCaseView(db, caseRow),
          existing_refund: mapRefund(existing),
          existing_case_id: existing.case_id,
        });
      }
      return { ...buildCaseView(db, caseRow), refund: mapRefund(existing), idempotent: true };
    }

    assertCaseVersion(db, caseRow, body.expected_version);

    const item = loadItem(db, caseId, body.item_id);
    if (item.resolution !== 'return') {
      throw new HttpError(409, 'not_refundable', '换货 / 留作资产 / 保修条目不产生退款，不能登记退款到账', {
        latest: buildCaseView(db, caseRow),
        item_id: item.id,
        resolution: item.resolution,
      });
    }

    const refundedRaw = (
      db.prepare(`SELECT IFNULL(SUM(amount_cents), 0) AS s FROM after_sales_refunds WHERE item_id = ?`).get(item.id) as {
        s: number;
      }
    ).s;
    const money = computeAfterSalesItemMoney(item, refundedRaw);
    if (body.amount_cents > money.remaining_cents) {
      throw new HttpError(
        409,
        'over_refund',
        money.remaining_cents <= 0
          ? '该条目已结清，不能再登记退款到账'
          : `退款金额超过剩余可退金额（剩余 ${yuan(money.remaining_cents)} 元）`,
        {
          latest: buildCaseView(db, caseRow),
          item_id: item.id,
          refundable_cents: money.refundable_cents,
          refunded_cents: money.refunded_cents,
          remaining_cents: money.remaining_cents,
          requested_cents: body.amount_cents,
        },
      );
    }

    let refundTxn: TxnRow | null = null;
    if (txnId) {
      refundTxn = requireOwnedTransaction(db, ownerId, txnId, 'refund_transaction_not_found');
      if (refundTxn.kind !== 'refund' || refundTxn.type !== 'income') {
        throw new HttpError(400, 'refund_transaction_invalid', '关联流水须为已记入账本的退款收入交易（kind=refund, type=income）');
      }
      // 统一分配校验（同一写事务内、INSERT 退款记录之前）：
      //  - 已被其它售后退款占用：保留旧错误码 refund_transaction_already_linked + latest / linked_*；
      //  - 已被报销 settlement 占用、归属不一致、或本次金额超过流水金额：409 txn_already_allocated /
      //    txn_allocation_owner_mismatch / txn_allocation_exceeds_amount；
      //  - 同一幂等键重试在上方已提前返回原结果，不会走到这里被误判为重复占用。
      ensureTxnAllocationIndexes(db);
      const conflict = findTxnAllocationConflict(db, { txnId, ownerId, requestedCents: body.amount_cents });
      if (conflict) {
        const refundAllocs = conflict.extra.allocations.filter((a) => a.module === 'after_sales_refund');
        if (conflict.code === 'txn_already_allocated' && refundAllocs.length > 0) {
          const linked = refundAllocs[0]!;
          throw new HttpError(409, 'refund_transaction_already_linked', '该退款流水已关联到其它退款记录', {
            latest: buildCaseView(db, caseRow),
            linked_case_id: linked.case_id ?? linked.parent_id,
            linked_item_id: linked.item_id ?? null,
            allocations: conflict.extra.allocations,
          });
        }
        throwTxnAllocationConflict(conflict);
      }
    }

    const ts = nowIso();
    const occurredAt = normalizeOccurredAt(body.occurred_at, ts);
    const refundId = randomUUID();
    const newRefunded = money.refunded_cents + body.amount_cents;
    const newRemaining = money.refundable_cents - newRefunded;
    const newStatus: AfterSalesItemStatus = newRemaining <= 0 ? 'settled' : 'partially_refunded';
    const installment =
      (
        db.prepare(`SELECT COUNT(*) AS c FROM after_sales_refunds WHERE item_id = ?`).get(item.id) as { c: number }
      ).c + 1;

    db.prepare(
      `INSERT INTO after_sales_refunds
         (id, case_id, item_id, owner_id, amount_cents, txn_id, occurred_at, note, idempotency_key, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      refundId,
      caseId,
      item.id,
      ownerId,
      body.amount_cents,
      txnId,
      occurredAt,
      body.note ?? null,
      body.idempotency_key,
      ts,
    );

    if (txnId) {
      db.prepare(
        `INSERT INTO after_sales_ledger_links
           (id, owner_id, case_id, item_id, refund_id, relation_type, txn_id, receipt_id, amount_cents, created_at)
         VALUES (?, ?, ?, ?, ?, 'refund', ?, NULL, ?, ?)`,
      ).run(randomUUID(), ownerId, caseId, item.id, refundId, txnId, body.amount_cents, ts);
    }

    db.prepare(
      `UPDATE after_sales_items
          SET status = ?, settled_at = ?, version = version + 1, updated_at = ?
        WHERE id = ?`,
    ).run(newStatus, newStatus === 'settled' ? ts : null, ts, item.id);

    insertEvent(db, ownerId, caseId, ts, {
      itemId: item.id,
      type: newStatus,
      fromStatus: item.status,
      toStatus: newStatus,
      note: body.note ?? null,
      occurredAt,
      meta: {
        refund_id: refundId,
        amount_cents: body.amount_cents,
        installment,
        refunded_cents: newRefunded,
        remaining_cents: newRemaining,
        txn_id: txnId,
      },
    });

    const status = deriveCaseStatus(loadItems(db, caseId));
    db.prepare(`UPDATE after_sales_cases SET status = ?, version = version + 1, updated_at = ? WHERE id = ?`).run(
      status,
      ts,
      caseId,
    );

    const view = reloadCaseView(db, caseId);
    const refund = view.refunds.find((r) => r.id === refundId);
    if (!refund) throw new HttpError(500, 'internal_error', '退款记录写入后无法读取');
    return { ...view, refund, idempotent: false };
  });

  return run.immediate();
}

function mapRefund(r: RefundRow): AfterSalesRefundView {
  return {
    id: r.id,
    case_id: r.case_id,
    item_id: r.item_id,
    amount_cents: r.amount_cents,
    txn_id: r.txn_id ?? null,
    occurred_at: r.occurred_at,
    note: r.note ?? null,
    idempotency_key: r.idempotency_key,
    created_at: r.created_at,
  };
}

/* -------------------------------------------------------------------------- */
/* 事件：寄回 / 等待退款 / 换货寄出与收到 / 备注                               */
/* -------------------------------------------------------------------------- */

export function addAfterSalesEvent(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawBody: unknown,
): AfterSalesCaseView & { event: AfterSalesEventView } {
  const parsed = eventSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;

  const run = db.transaction((): AfterSalesCaseView & { event: AfterSalesEventView } => {
    const caseRow = getOwnCaseRow(db, ownerId, caseId);
    assertCaseVersion(db, caseRow, body.expected_version);

    const ts = nowIso();
    const occurredAt = normalizeOccurredAt(body.occurred_at, ts);
    const item = body.item_id ? loadItem(db, caseId, body.item_id) : null;

    const invalidTransition = (message: string, currentStatus: string | null): never => {
      throw new HttpError(409, 'invalid_transition', message, {
        latest: buildCaseView(db, caseRow),
        item_id: item?.id ?? null,
        current_status: currentStatus,
        event_type: body.type,
      });
    };

    if (body.type === 'note' || body.type === 'note_added') {
      const noteText = (body.note ?? '').trim();
      if (!noteText) throw new HttpError(400, 'note_required', '备注内容不能为空');
      if (item) {
        const nextNote = item.note ? `${item.note}\n${noteText}` : noteText;
        db.prepare(
          `UPDATE after_sales_items SET note = ?, version = version + 1, updated_at = ? WHERE id = ? AND case_id = ?`,
        ).run(nextNote.slice(0, 2000), ts, item.id, caseId);
      }
      const event = insertEvent(db, ownerId, caseId, ts, {
        itemId: item?.id ?? null,
        type: 'note_added',
        fromStatus: item?.status ?? null,
        toStatus: item?.status ?? null,
        note: noteText,
        occurredAt,
      });
      refreshCaseStatus(db, caseId, ts);
      db.prepare(`UPDATE after_sales_cases SET version = version + 1, updated_at = ? WHERE id = ?`).run(ts, caseId);
      return { ...reloadCaseView(db, caseId), event };
    }

    // 状态迁移事件必须指定条目
    if (!item) {
      throw new HttpError(400, 'item_required', `事件 ${body.type} 必须指定 item_id`);
    }

    let nextStatus: AfterSalesItemStatus | null = null;
    let nextSettledAt = item.settled_at ?? null;
    let nextShipmentJson = item.shipment_json ?? null;

    if (body.type === 'return_shipped') {
      if (item.resolution !== 'return') invalidTransition('仅退货条目可登记寄回', item.status);
      if (item.status !== 'opened') invalidTransition('当前状态不可登记寄回（需为 opened）', item.status);
      nextStatus = 'return_shipped';
      if (body.shipment !== undefined) {
        const cleaned = cleanShipment(body.shipment);
        nextShipmentJson = cleaned ? JSON.stringify(cleaned) : null;
      }
    } else if (body.type === 'awaiting_refund') {
      if (item.resolution !== 'return') invalidTransition('仅退货条目可进入等待退款', item.status);
      if (item.status !== 'return_shipped') invalidTransition('需先登记寄回（return_shipped）才能进入等待退款', item.status);
      nextStatus = 'awaiting_refund';
    } else if (body.type === 'replacement_shipped') {
      if (item.resolution !== 'exchange') invalidTransition('仅换货条目可登记换货寄出', item.status);
      if (item.status !== 'opened') invalidTransition('当前状态不可登记换货寄出（需为 opened）', item.status);
      nextStatus = 'replacement_shipped';
      if (body.shipment !== undefined) {
        const cleaned = cleanShipment(body.shipment);
        nextShipmentJson = cleaned ? JSON.stringify(cleaned) : null;
      }
    } else if (body.type === 'replacement_received') {
      if (item.resolution !== 'exchange') invalidTransition('仅换货条目可登记换货收到', item.status);
      if (item.status !== 'replacement_shipped') invalidTransition('需先登记换货寄出（replacement_shipped）才能登记收到', item.status);
      nextStatus = 'replacement_received';
      nextSettledAt = ts;
    } else {
      throw new HttpError(400, 'invalid_event_type', '不支持的事件类型');
    }

    db.prepare(
      `UPDATE after_sales_items
          SET status = ?, shipment_json = ?, settled_at = ?, version = version + 1, updated_at = ?
        WHERE id = ? AND case_id = ?`,
    ).run(nextStatus, nextShipmentJson, nextSettledAt, ts, item.id, caseId);

    const event = insertEvent(db, ownerId, caseId, ts, {
      itemId: item.id,
      type: nextStatus,
      fromStatus: item.status,
      toStatus: nextStatus,
      note: body.note ?? null,
      occurredAt,
      meta: body.shipment !== undefined ? { shipment: parseJsonObject(nextShipmentJson) } : null,
    });

    const status = deriveCaseStatus(loadItems(db, caseId));
    db.prepare(`UPDATE after_sales_cases SET status = ?, version = version + 1, updated_at = ? WHERE id = ?`).run(
      status,
      ts,
      caseId,
    );
    return { ...reloadCaseView(db, caseId), event };
  });

  return run.immediate();
}

/* -------------------------------------------------------------------------- */
/* 关联资产（可选）                                                            */
/* -------------------------------------------------------------------------- */

export function linkAfterSalesAsset(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawBody: unknown,
): AfterSalesCaseView & { changed: boolean } {
  const parsed = linkAssetSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;

  const run = db.transaction((): AfterSalesCaseView & { changed: boolean } => {
    const caseRow = getOwnCaseRow(db, ownerId, caseId);
    assertCaseVersion(db, caseRow, body.expected_version);
    const item = loadItem(db, caseId, body.item_id);

    const asset = requireAsset(db, body.asset_id);
    let nextDocId: string | null = body.asset_document_id ?? null;
    if (nextDocId) {
      const doc = requireAssetDocument(db, ownerId, nextDocId, asset.id);
      nextDocId = doc.id;
    }
    const nextWarranty = body.warranty_expiry !== undefined ? body.warranty_expiry : item.warranty_expiry ?? null;

    const changed =
      (item.asset_id ?? null) !== asset.id ||
      (item.asset_document_id ?? null) !== nextDocId ||
      (item.warranty_expiry ?? null) !== (nextWarranty ?? null);
    if (!changed) return { ...buildCaseView(db, caseRow), changed: false };

    const ts = nowIso();
    db.prepare(
      `UPDATE after_sales_items
          SET asset_id = ?, asset_document_id = ?, warranty_expiry = ?, version = version + 1, updated_at = ?
        WHERE id = ? AND case_id = ?`,
    ).run(asset.id, nextDocId, nextWarranty, ts, item.id, caseId);

    insertEvent(db, ownerId, caseId, ts, {
      itemId: item.id,
      type: 'asset_linked',
      fromStatus: item.status,
      toStatus: item.status,
      note: body.note ?? null,
      meta: {
        asset_id: asset.id,
        asset_document_id: nextDocId,
        previous_asset_id: item.asset_id ?? null,
        previous_asset_document_id: item.asset_document_id ?? null,
        warranty_expiry_from: item.warranty_expiry ?? null,
        warranty_expiry_to: nextWarranty,
      },
    });

    const status = deriveCaseStatus(loadItems(db, caseId));
    db.prepare(`UPDATE after_sales_cases SET status = ?, version = version + 1, updated_at = ? WHERE id = ?`).run(
      status,
      ts,
      caseId,
    );
    return { ...reloadCaseView(db, caseId), changed: true };
  });

  return run.immediate();
}

/* -------------------------------------------------------------------------- */
/* 提醒候选（未到期期限 / 等待退款）                                           */
/* -------------------------------------------------------------------------- */

export function afterSalesReminderKey(r: Pick<AfterSalesReminder, 'kind' | 'item_id' | 'deadline' | 'status' | 'remaining_cents'>): string {
  if (r.kind === 'deadline') return `after-sales:deadline:${r.item_id}:${r.deadline ?? 'unknown'}`;
  return `after-sales:refund:${r.item_id}:${r.status}:${r.remaining_cents}`;
}

/** 按 key 去重提醒候选（保持首次出现顺序）。 */
export function dedupeAfterSalesReminders<T extends { key: string }>(candidates: T[]): T[] {
  const seen = new Set<string>();
  const out: T[] = [];
  for (const c of candidates) {
    if (seen.has(c.key)) continue;
    seen.add(c.key);
    out.push(c);
  }
  return out;
}

export type AfterSalesReminderOptions = { today?: unknown; withinDays?: unknown };

export function listAfterSalesReminders(
  db: Database.Database,
  ownerId: string,
  opts: AfterSalesReminderOptions = {},
): { items: AfterSalesReminder[]; count: number; today: string; within_days: number } {
  let today = shanghaiYmd();
  if (opts.today !== undefined && opts.today !== null && opts.today !== '') {
    if (typeof opts.today !== 'string' || !validDay(opts.today)) {
      throw new HttpError(400, 'invalid_query', 'today 须为 YYYY-MM-DD');
    }
    today = opts.today;
  }
  let withinDays = 7;
  if (opts.withinDays !== undefined && opts.withinDays !== null && opts.withinDays !== '') {
    const n = typeof opts.withinDays === 'number' ? opts.withinDays : Number(opts.withinDays);
    if (!Number.isFinite(n) || !Number.isInteger(n) || n < 0 || n > 365) {
      throw new HttpError(400, 'invalid_query', 'within_days 须为 0..365 的整数');
    }
    withinDays = n;
  }

  const rows = db
    .prepare(`SELECT * FROM after_sales_cases WHERE owner_id = ? ORDER BY updated_at DESC, rowid DESC`)
    .all(ownerId) as CaseRow[];

  const candidates: AfterSalesReminder[] = [];
  for (const row of rows) {
    const view = buildCaseView(db, row, today);
    for (const item of view.items) {
      if (isTerminalAfterSalesStatus(item.status)) continue;

      if (item.deadline) {
        const days = daysBetweenYmd(today, item.deadline);
        if (days <= withinDays) {
          const overdue = days < 0;
          const when = overdue ? `已过期 ${Math.abs(days)} 天` : days === 0 ? '今天到期' : `还有 ${days} 天到期`;
          const base: Omit<AfterSalesReminder, 'key' | 'priority' | 'message'> = {
            kind: 'deadline',
            case_id: view.id,
            item_id: item.id,
            case_title: view.title,
            item_name: item.name,
            resolution: item.resolution,
            status: item.status,
            deadline: item.deadline,
            days_until: days,
            remaining_cents: item.remaining_cents,
          };
          candidates.push({
            ...base,
            key: afterSalesReminderKey({ ...base, kind: 'deadline' }),
            priority: overdue ? 'overdue' : 'upcoming',
            message: `${item.name}：${overdue ? '售后期限' : '售后期限'}${when}`,
          });
        }
      }

      if (
        item.resolution === 'return' &&
        (item.status === 'awaiting_refund' || item.status === 'partially_refunded') &&
        item.remaining_cents > 0
      ) {
        const base: Omit<AfterSalesReminder, 'key' | 'priority' | 'message'> = {
          kind: 'waiting_refund',
          case_id: view.id,
          item_id: item.id,
          case_title: view.title,
          item_name: item.name,
          resolution: item.resolution,
          status: item.status,
          deadline: item.deadline,
          days_until: item.deadline ? daysBetweenYmd(today, item.deadline) : null,
          remaining_cents: item.remaining_cents,
        };
        candidates.push({
          ...base,
          key: afterSalesReminderKey({ ...base, kind: 'waiting_refund' }),
          priority: 'waiting_refund',
          message: `${item.name}：待收退款 ¥${yuan(item.remaining_cents)}`,
        });
      }
    }
  }

  const rank = (r: AfterSalesReminder): number =>
    r.priority === 'overdue' ? 0 : r.priority === 'waiting_refund' ? 1 : 2;
  candidates.sort((a, b) => {
    const d = rank(a) - rank(b);
    if (d !== 0) return d;
    const da = a.days_until ?? Number.POSITIVE_INFINITY;
    const db_ = b.days_until ?? Number.POSITIVE_INFINITY;
    if (da !== db_) return da - db_;
    return a.key.localeCompare(b.key);
  });

  const deduped = dedupeAfterSalesReminders(candidates);
  return { items: deduped, count: deduped.length, today, within_days: withinDays };
}

/* ========================================================================== */
/* P1 F1「改一处先看影响」：确认寄回前的影响清单 / 库存调整 / 重新待购 / 更正        */
/* ========================================================================== */
/*
 * 设计要点：
 *  - 影响清单（GET /impact）只读：按售后条目的具体商品名回到授权的 receipt_commits 小票行，
 *    再看 note = '小票:<receiptId>' 的本人 pantry_items 行与共享 shopping_items 未完成行；
 *    只接受“具体商品名 + 可计件单位 + 入库后未被改动”的单一匹配，其余一律提示手工核对；
 *  - 提交（POST /impact）每一步各用一个事务并各写一条回执（after_sales_impact_receipts）：
 *    return_shipped（确认寄回）先独立提交，选项 adjust_inventory / readd_shopping 随后各自独立；
 *    某选项冲突只回滚它自己，已成功的步骤保留回执，客户端用同一幂等键只重试未完成项；
 *  - 本模块从不写 after_sales_refunds，也不改 transactions；确认寄回与库存调整都不产生退款；
 *  - 更正（mode=correct）只把“当时新增的差额”反向抵消：库存加回、待购减回/还原/软删，
 *    不回滚售后状态、不碰退款与其他商品，保留后来消耗后的现状与家人认领；
 *  - 幂等键 (owner, idempotency_key, action) 唯一：同键同载荷重放跳过已完成项，同键异载荷 409。
 */

type ImpactReceiptRow = {
  id: string;
  owner_id: string;
  case_id: string;
  item_id: string;
  action: AfterSalesImpactAction;
  idempotency_key: string;
  fingerprint: string;
  status: 'ok' | 'skipped';
  result_json: string | null;
  source_receipt_id: string | null;
  created_at: string;
  updated_at: string;
};

export type ImpactRow = { key: string; title: string; detail: string };

export type ImpactOptionKey = 'adjust_inventory' | 'readd_shopping' | 'inventory_correct' | 'shopping_correct';

export type AfterSalesImpactOption = {
  key: ImpactOptionKey;
  label: string;
  description: string;
  available: boolean;
  reason: string | null;
  default_checked: boolean;
  effect: ImpactRow | null;
  snapshot: Record<string, unknown> | null;
};

export type AfterSalesImpactPreview = {
  mode: 'return' | 'correct';
  phase: 'confirm' | 'retry' | 'correct';
  case_id: string;
  item_id: string;
  item_name: string;
  item_quantity: number;
  case_version: number;
  item_status: string;
  sections: { will_change: ImpactRow[]; keep: ImpactRow[]; manual_check: ImpactRow[] };
  options: AfterSalesImpactOption[];
  receipts: AfterSalesImpactReceiptView[];
  message: string | null;
};

export type AfterSalesImpactOutcome = {
  action: AfterSalesImpactAction;
  status: 'ok' | 'skipped' | 'conflict';
  detail: string | null;
  receipt_id: string | null;
};

export type AfterSalesImpactSubmitResult = AfterSalesCaseView & {
  results: AfterSalesImpactOutcome[];
  receipts: AfterSalesImpactReceiptView[];
  completed: boolean;
  idempotent: boolean;
};

function impactReceiptView(r: ImpactReceiptRow): AfterSalesImpactReceiptView {
  return {
    id: r.id,
    case_id: r.case_id,
    item_id: r.item_id,
    action: r.action,
    status: r.status,
    result: parseJsonObject(r.result_json),
    source_receipt_id: r.source_receipt_id ?? null,
    created_at: r.created_at,
    updated_at: r.updated_at,
  };
}

function loadImpactReceipts(db: Database.Database, caseId: string): AfterSalesImpactReceiptView[] {
  try {
    const rows = db
      .prepare(`SELECT * FROM after_sales_impact_receipts WHERE case_id = ? ORDER BY created_at ASC, rowid ASC`)
      .all(caseId) as ImpactReceiptRow[];
    return rows.map(impactReceiptView);
  } catch {
    return [];
  }
}

function insertImpactReceipt(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  itemId: string,
  action: AfterSalesImpactAction,
  idempotencyKey: string,
  fingerprint: string,
  status: 'ok' | 'skipped',
  result: Record<string, unknown>,
  sourceReceiptId: string | null,
  ts: string,
): AfterSalesImpactReceiptView {
  const row: ImpactReceiptRow = {
    id: randomUUID(),
    owner_id: ownerId,
    case_id: caseId,
    item_id: itemId,
    action,
    idempotency_key: idempotencyKey,
    fingerprint,
    status,
    result_json: JSON.stringify(result),
    source_receipt_id: sourceReceiptId,
    created_at: ts,
    updated_at: ts,
  };
  db.prepare(
    `INSERT INTO after_sales_impact_receipts
       (id, owner_id, case_id, item_id, action, idempotency_key, fingerprint, status, result_json, source_receipt_id, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    row.id,
    row.owner_id,
    row.case_id,
    row.item_id,
    row.action,
    row.idempotency_key,
    row.fingerprint,
    row.status,
    row.result_json,
    row.source_receipt_id,
    row.created_at,
    row.updated_at,
  );
  return impactReceiptView(row);
}

/* ------------------------------ 数量与名称解析 ------------------------------ */

type ParsedQty = { num: number; unit: string };

const COUNT_UNITS = new Set<string>([
  '个', '件', '盒', '瓶', '袋', '包', '罐', '支', '条', '桶', '箱', '提', '组', '卷', '张', '片', '只', '双', '套',
  '对', '枚', '颗', '粒', '根', '棵', '把', '束', '杯', '碗', '听', '板', '排', '块', '本', '台', '部', '顶', '份',
  '斤装', '袋装', '盒装', '瓶装',
]);

const WEIGHT_VOLUME_RE = /^(kg|g|mg|ml|l|oz|lb|斤|两|克|千克|公斤|毫升|升|盎司|磅)$/i;
const GENERIC_ITEM_RE = /^(商品|物品|东西|杂项|其他|其它|未知|不详|日用品|用品|配件|零食|饮料|食品|水果|蔬菜|食材|百货)$/;

function roundQtyNum(n: number): number {
  return Math.round(n * 1000) / 1000;
}

function impactNum(n: number): string {
  return String(roundQtyNum(n));
}

function impactQty(n: number, unit: string): string {
  return `${impactNum(n)}${unit}`;
}

function parseQtyText(raw: unknown): ParsedQty | null {
  if (raw === null || raw === undefined) return null;
  const s = String(raw).trim();
  if (!s) return null;
  const m = /^(\d+(?:\.\d+)?)\s*(.*)$/.exec(s);
  if (!m) return null;
  const num = Number(m[1]);
  if (!Number.isFinite(num) || num < 0) return null;
  return { num, unit: (m[2] ?? '').trim() };
}

function countUnitOf(parsed: ParsedQty, metaUnit: string | null | undefined): { ok: true; unit: string } | { ok: false; reason: string } {
  const textUnit = parsed.unit;
  const meta = (metaUnit ?? '').trim();
  if (textUnit) {
    if (WEIGHT_VOLUME_RE.test(textUnit)) return { ok: false, reason: `按重量/容量计（${textUnit}），无法按件扣减` };
    if (!COUNT_UNITS.has(textUnit)) return { ok: false, reason: `单位「${textUnit}」无法确认为可计件单位` };
    return { ok: true, unit: textUnit };
  }
  if (meta) {
    if (WEIGHT_VOLUME_RE.test(meta)) return { ok: false, reason: `按重量/容量计（${meta}），无法按件扣减` };
    if (!COUNT_UNITS.has(meta)) return { ok: false, reason: `单位「${meta}」无法确认为可计件单位` };
    return { ok: true, unit: meta };
  }
  return { ok: true, unit: '' };
}

function normItemName(s: string): string {
  return s.normalize('NFKC').toLowerCase().replace(/\s+/g, '');
}

function memberDisplayName(db: Database.Database, id: string): string | null {
  if (!tableExists(db, 'members')) return null;
  try {
    const r = db.prepare(`SELECT name FROM members WHERE id = ?`).get(id) as { name: string } | undefined;
    return r?.name ?? null;
  } catch {
    return null;
  }
}

/* ------------------------------ 来源小票行定位 ------------------------------ */

type ReceiptLineInfo = { receiptId: string; qtyText: string; unit: string };
type ReceiptLineLocate = { ok: true; info: ReceiptLineInfo } | { ok: false; reason: string };

function locateReceiptLine(
  db: Database.Database,
  ownerId: string,
  caseRow: CaseRow,
  itemName: string,
  forPantry: boolean,
): ReceiptLineLocate {
  if (!caseRow.receipt_id) {
    return { ok: false, reason: '整单来源或未关联小票，无法定位具体商品的购买行，请手工核对库存与待购清单' };
  }
  if (!tableExists(db, 'receipt_commits')) {
    return { ok: false, reason: '小票提交记录不存在，无法按商品行核对，请手工核对' };
  }
  const row = db
    .prepare(`SELECT owner_id, payload_json FROM receipt_commits WHERE receipt_id = ?`)
    .get(caseRow.receipt_id) as { owner_id: string; payload_json: string } | undefined;
  if (!row || row.owner_id !== ownerId) {
    return { ok: false, reason: '来源小票不存在或不属于当前成员，无法按商品行核对，请手工核对' };
  }
  let payload: { items?: unknown } | null = null;
  try {
    payload = JSON.parse(row.payload_json) as { items?: unknown };
  } catch {
    payload = null;
  }
  const items = Array.isArray(payload?.items) ? (payload!.items as Array<Record<string, unknown>>) : [];
  const key = normItemName(itemName);
  if (key.length <= 1 || GENERIC_ITEM_RE.test(key)) {
    return { ok: false, reason: `「${itemName}」不是具体商品名，无法按商品行匹配，请手工核对` };
  }
  const lines = items.filter((it) => it && typeof it.name === 'string' && normItemName(it.name) === key);
  if (lines.length === 0) {
    return { ok: false, reason: '来源小票里没有同名商品行，无法确认规格与数量，请手工核对' };
  }
  if (lines.length > 1) {
    return { ok: false, reason: '来源小票里有多个同名商品行，规格不明，请手工核对' };
  }
  const line = lines[0]!;
  if (line.selected === false) {
    return { ok: false, reason: '该商品购买时未纳入本张小票，无法确认实际购买，请手工核对' };
  }
  if (forPantry && line.save_pantry === false) {
    return { ok: false, reason: '购买时未勾选「加入库存」，没有对应的授权入库行，请手工核对' };
  }
  const parsed = parseQtyText(line.qty);
  if (!parsed) return { ok: false, reason: '购买数量无法识别，请手工核对' };
  const unitRes = countUnitOf(parsed, typeof line.unit === 'string' ? line.unit : null);
  if (!unitRes.ok) return { ok: false, reason: `${unitRes.reason}，请手工核对库存与待购清单` };
  return { ok: true, info: { receiptId: caseRow.receipt_id, qtyText: String(line.qty).trim(), unit: unitRes.unit } };
}

/* ------------------------------ 调整库存计划 ------------------------------ */

type InvAdjustPlan =
  | {
      state: 'ready';
      pantry_id: string;
      before_text: string;
      before_num: number;
      after_num: number;
      after_text: string;
      unit: string;
      delta: number;
      updated_at: string;
    }
  | { state: 'manual'; reason: string };

function planInventoryAdjust(db: Database.Database, ownerId: string, caseRow: CaseRow, item: ItemRow): InvAdjustPlan {
  const loc = locateReceiptLine(db, ownerId, caseRow, item.name, true);
  if (!loc.ok) return { state: 'manual', reason: loc.reason };
  const info = loc.info;
  const need = roundQtyNum(Number(item.quantity) || 0);
  if (!(need > 0)) return { state: 'manual', reason: '售后条目数量无效，请手工核对' };
  if (!tableExists(db, 'pantry_items')) return { state: 'manual', reason: '冰箱库存表不存在，请手工核对' };
  const rows = db
    .prepare(`SELECT id, name, qty, updated_at FROM pantry_items WHERE owner_id = ? AND deleted_at IS NULL AND note = ?`)
    .all(ownerId, `小票:${info.receiptId}`) as Array<{ id: string; name: string; qty: string | null; updated_at: string }>;
  const hits = rows.filter((r) => normItemName(r.name) === normItemName(item.name));
  if (hits.length === 0) {
    return { state: 'manual', reason: '对应的授权入库行已不存在（可能已删除或消耗完），请手工核对库存' };
  }
  if (hits.length > 1) {
    return { state: 'manual', reason: '有多条同名入库行，无法确定扣减哪一条，请手工核对' };
  }
  const p = hits[0]!;
  const parsed = parseQtyText(p.qty);
  if (!parsed) return { state: 'manual', reason: '当前库存数量无法识别，请手工核对' };
  if ((parsed.unit || '') !== '' && info.unit && parsed.unit !== info.unit) {
    return { state: 'manual', reason: `当前库存单位（${parsed.unit}）与购入单位（${info.unit}）不一致，请手工核对` };
  }
  if (String(p.qty ?? '').trim() !== info.qtyText) {
    return {
      state: 'manual',
      reason: `入库后数量已变化（购入 ${info.qtyText}，现为 ${String(p.qty ?? '—').trim()}），可能已消耗或调整，请手工核对`,
    };
  }
  if (parsed.num + 1e-9 < need) {
    return {
      state: 'manual',
      reason: `当前库存只有 ${String(p.qty ?? '').trim()}，少于本次退回数量 ${impactQty(need, info.unit)}，请手工核对`,
    };
  }
  const afterNum = roundQtyNum(parsed.num - need);
  const suffix = parsed.unit || '';
  return {
    state: 'ready',
    pantry_id: p.id,
    before_text: String(p.qty ?? '').trim(),
    before_num: parsed.num,
    after_num: afterNum,
    after_text: impactQty(afterNum, suffix),
    unit: suffix || info.unit,
    delta: -need,
    updated_at: p.updated_at,
  };
}

/* ------------------------------ 重新待购计划 ------------------------------ */

type ShopPlan =
  | {
      state: 'ready';
      mode: 'create';
      shopping_id: null;
      title: string;
      before_text: null;
      qty_text: string;
      claimed_by: null;
      claimed_by_name: null;
      updated_at: null;
      diff: number;
      unit: string;
    }
  | {
      state: 'ready';
      mode: 'increment' | 'enough';
      shopping_id: string;
      title: string;
      before_text: string;
      qty_text: string;
      claimed_by: string | null;
      claimed_by_name: string | null;
      updated_at: string;
      diff: number;
      unit: string;
    }
  | { state: 'manual'; reason: string };

function planReaddShopping(db: Database.Database, ownerId: string, caseRow: CaseRow, item: ItemRow): ShopPlan {
  const loc = locateReceiptLine(db, ownerId, caseRow, item.name, false);
  if (!loc.ok) return { state: 'manual', reason: loc.reason };
  const info = loc.info;
  const need = roundQtyNum(Number(item.quantity) || 0);
  if (!(need > 0)) return { state: 'manual', reason: '售后条目数量无效，请手工核对' };
  if (!tableExists(db, 'shopping_items')) return { state: 'manual', reason: '共享待购清单不可用，请手工核对' };
  const rows = db
    .prepare(`SELECT id, title, qty, claimed_by, updated_at FROM shopping_items WHERE deleted_at IS NULL AND is_done = 0`)
    .all() as Array<{ id: string; title: string; qty: string | null; claimed_by: string | null; updated_at: string }>;
  const hits = rows.filter((r) => normItemName(r.title) === normItemName(item.name));
  if (hits.length > 1) {
    return { state: 'manual', reason: '共享待购清单里有多条同名条目，无法确定更新哪一条，请手工核对' };
  }
  if (hits.length === 0) {
    return {
      state: 'ready',
      mode: 'create',
      shopping_id: null,
      title: item.name,
      before_text: null,
      qty_text: impactQty(need, info.unit),
      claimed_by: null,
      claimed_by_name: null,
      updated_at: null,
      diff: need,
      unit: info.unit,
    };
  }
  const s = hits[0]!;
  const parsed = parseQtyText(s.qty);
  if (!parsed) {
    return { state: 'manual', reason: `共享待购清单已有「${item.name}」但数量无法识别，请手工核对（不会覆盖家人认领）` };
  }
  const curUnit = parsed.unit || '';
  if (curUnit !== info.unit && (curUnit !== '' || info.unit !== '')) {
    return {
      state: 'manual',
      reason: `共享待购清单已有同规格条目但单位不一致（清单 ${curUnit || '未写单位'}，本次 ${info.unit || '未写单位'}），请手工核对`,
    };
  }
  const claimedBy = s.claimed_by ?? null;
  const claimedName = claimedBy ? memberDisplayName(db, claimedBy) : null;
  const beforeText = String(s.qty ?? '').trim();
  const afterText = impactQty(need, curUnit || info.unit);
  if (parsed.num + 1e-9 >= need) {
    return {
      state: 'ready',
      mode: 'enough',
      shopping_id: s.id,
      title: s.title,
      before_text: beforeText,
      qty_text: afterText,
      claimed_by: claimedBy,
      claimed_by_name: claimedName,
      updated_at: s.updated_at,
      diff: 0,
      unit: curUnit || info.unit,
    };
  }
  return {
    state: 'ready',
    mode: 'increment',
    shopping_id: s.id,
    title: s.title,
    before_text: beforeText,
    qty_text: afterText,
    claimed_by: claimedBy,
    claimed_by_name: claimedName,
    updated_at: s.updated_at,
    diff: roundQtyNum(need - parsed.num),
    unit: curUnit || info.unit,
  };
}

/* ------------------------------ 更正计划 ------------------------------ */

type InvCorrectPlan =
  | {
      state: 'ready';
      pantry_id: string;
      current_text: string;
      current_num: number;
      after_text: string;
      updated_at: string;
      back: number;
      unit: string;
    }
  | { state: 'manual'; reason: string };

function planInventoryCorrect(db: Database.Database, ownerId: string, receipt: AfterSalesImpactReceiptView): InvCorrectPlan {
  const res = receipt.result ?? {};
  const pantryId = typeof res.pantry_id === 'string' ? res.pantry_id : null;
  const delta = typeof res.delta === 'number' ? res.delta : null;
  if (!pantryId || delta === null || delta >= 0) {
    return { state: 'manual', reason: '当时的库存调整回执不完整，请手工核对' };
  }
  const row = db
    .prepare(`SELECT id, qty, updated_at FROM pantry_items WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
    .get(pantryId, ownerId) as { id: string; qty: string | null; updated_at: string } | undefined;
  if (!row) return { state: 'manual', reason: '当时调整的库存行已不存在（可能已删除或消耗完），请手工核对' };
  const parsed = parseQtyText(row.qty);
  if (!parsed) return { state: 'manual', reason: '当前库存数量无法识别，请手工核对' };
  const prevParsed = parseQtyText(res.after_text);
  const prevUnit = prevParsed?.unit ?? '';
  if ((parsed.unit || '') !== prevUnit) {
    return { state: 'manual', reason: '当前库存单位与当时调整后的写法不一致（可能已被修改），请手工核对' };
  }
  const back = roundQtyNum(Math.abs(delta));
  const afterNum = roundQtyNum(parsed.num + back);
  return {
    state: 'ready',
    pantry_id: pantryId,
    current_text: String(row.qty ?? '').trim(),
    current_num: parsed.num,
    after_text: impactQty(afterNum, parsed.unit || ''),
    updated_at: row.updated_at,
    back,
    unit: parsed.unit || '',
  };
}

type ShopCorrectPlan =
  | {
      state: 'ready';
      shopping_id: string;
      mode: 'restore' | 'delete' | 'subtract';
      title: string;
      current_text: string;
      updated_at: string;
      claimed_by: string | null;
      claimed_by_name: string | null;
      next_qty_text: string | null;
      unit: string;
    }
  | { state: 'manual'; reason: string };

function planShoppingCorrect(db: Database.Database, receipt: AfterSalesImpactReceiptView): ShopCorrectPlan {
  const res = receipt.result ?? {};
  const shoppingId = typeof res.shopping_id === 'string' ? res.shopping_id : null;
  const delta = typeof res.delta === 'number' ? res.delta : null;
  if (
    !shoppingId ||
    delta === null ||
    delta <= 0 ||
    (res.mode !== 'create' && res.mode !== 'increment')
  ) {
    return { state: 'manual', reason: '当时的重新待购回执不完整，请手工核对' };
  }
  if (!tableExists(db, 'shopping_items')) return { state: 'manual', reason: '共享待购清单不可用，请手工核对' };
  const row = db
    .prepare(`SELECT id, title, qty, claimed_by, is_done, deleted_at, updated_at FROM shopping_items WHERE id = ?`)
    .get(shoppingId) as
    | { id: string; title: string; qty: string | null; claimed_by: string | null; is_done: number; deleted_at: string | null; updated_at: string }
    | undefined;
  if (!row || row.deleted_at) {
    return { state: 'manual', reason: '当时新增/更新的待购条目已被删除，请手工核对清单' };
  }
  if (row.is_done === 1) {
    return { state: 'manual', reason: '待购条目已被家人勾选完成（已购买），请手工核对清单' };
  }
  const parsed = parseQtyText(row.qty);
  if (!parsed) return { state: 'manual', reason: '待购条目当前数量无法识别，请手工核对' };
  const origUnit = typeof res.unit === 'string' ? res.unit : '';
  if ((parsed.unit || '') !== origUnit) {
    return { state: 'manual', reason: '待购条目的单位已变化（可能被家人修改），请手工核对' };
  }
  const claimed = row.claimed_by ?? null;
  const claimedName = claimed ? memberDisplayName(db, claimed) : null;
  const currentText = String(row.qty ?? '').trim();
  const afterText = typeof res.after_text === 'string' ? res.after_text : null;
  const afterUpdatedAt = typeof res.after_updated_at === 'string' ? res.after_updated_at : null;
  const claimedBefore = res.claimed_by === null || res.claimed_by === undefined ? null : String(res.claimed_by);
  const untouched = afterText !== null && currentText === afterText && row.updated_at === afterUpdatedAt && claimed === claimedBefore;
  const base = {
    state: 'ready' as const,
    shopping_id: shoppingId,
    title: row.title,
    current_text: currentText,
    updated_at: row.updated_at,
    claimed_by: claimed,
    claimed_by_name: claimedName,
    unit: origUnit,
  };
  if (untouched) {
    if (res.mode === 'create') return { ...base, mode: 'delete', next_qty_text: null };
    const beforeText = typeof res.before_text === 'string' ? res.before_text : null;
    if (!beforeText) return { state: 'manual', reason: '当时的重新待购回执缺少原数量，请手工核对' };
    return { ...base, mode: 'restore', next_qty_text: beforeText };
  }
  const newNum = roundQtyNum(parsed.num - delta);
  if (newNum < -1e-9) {
    return {
      state: 'manual',
      reason: `待购条目当前数量（${currentText}）小于当时新增的差额 ${impactQty(delta, origUnit)}，可能已被购买/修改，请手工核对`,
    };
  }
  if (newNum <= 1e-9) {
    if (res.mode === 'create' && claimed === null) return { ...base, mode: 'delete', next_qty_text: null };
    return { state: 'manual', reason: '更正后数量会减到 0 且待购条目已被认领或修改，请手工核对清单' };
  }
  return { ...base, mode: 'subtract', next_qty_text: impactQty(newNum, parsed.unit || origUnit) };
}

/* ------------------------------ 选项构建 ------------------------------ */

function claimHint(name: string | null): string {
  return name ? `（${name} 已认领）` : '';
}

function inventoryAdjustOption(plan: InvAdjustPlan, item: ItemRow): AfterSalesImpactOption {
  if (plan.state === 'manual') {
    return {
      key: 'adjust_inventory',
      label: '调整库存',
      description: '按商品行从本次购买对应的冰箱入库行扣减退回数量。',
      available: false,
      reason: plan.reason,
      default_checked: false,
      effect: null,
      snapshot: null,
    };
  }
  return {
    key: 'adjust_inventory',
    label: '调整库存',
    description: '从本次购买对应的冰箱入库行扣减退回数量；只动这一条具体商品的库存行。',
    available: true,
    reason: null,
    default_checked: false,
    effect: {
      key: 'adjust_inventory',
      title: '调整库存',
      detail: `「${item.name}」冰箱库存：${plan.before_text} → ${plan.after_text}（扣减 ${impactQty(-plan.delta, plan.unit)}）`,
    },
    snapshot: { id: plan.pantry_id, qty_text: plan.before_text, updated_at: plan.updated_at },
  };
}

function readdShoppingOption(plan: ShopPlan, item: ItemRow): AfterSalesImpactOption {
  if (plan.state === 'manual') {
    return {
      key: 'readd_shopping',
      label: '重新待购',
      description: '把这次退回的商品重新放回共享待购清单（只补差额）。',
      available: false,
      reason: plan.reason,
      default_checked: false,
      effect: null,
      snapshot: null,
    };
  }
  if (plan.mode === 'create') {
    return {
      key: 'readd_shopping',
      label: '重新待购',
      description: '在共享待购清单新增这一具体商品（全家可见，未认领）。',
      available: true,
      reason: null,
      default_checked: false,
      effect: {
        key: 'readd_shopping',
        title: '重新待购',
        detail: `在共享待购清单新增「${item.name}」${plan.qty_text}`,
      },
      snapshot: null,
    };
  }
  const hint = claimHint(plan.claimed_by_name);
  if (plan.mode === 'enough') {
    return {
      key: 'readd_shopping',
      label: '重新待购',
      description: '共享待购清单已有同规格条目且数量足够；勾选后只记录「无需处理」的回执，不写清单。',
      available: true,
      reason: null,
      default_checked: false,
      effect: {
        key: 'readd_shopping',
        title: '重新待购（无需增加）',
        detail: `共享待购清单已有「${item.name}」${plan.before_text}${hint}，数量已够，不新增也不改动`,
      },
      snapshot: {
        id: plan.shopping_id,
        qty_text: plan.before_text,
        updated_at: plan.updated_at,
        claimed_by: plan.claimed_by,
      },
    };
  }
  return {
    key: 'readd_shopping',
    label: '重新待购',
    description: '共享待购清单已有同规格条目，只补数量差，不改标题、不覆盖家人认领。',
    available: true,
    reason: null,
    default_checked: false,
    effect: {
      key: 'readd_shopping',
      title: '重新待购',
      detail: `共享待购清单已有「${item.name}」${plan.before_text}${hint}，本次只补差额 ${impactQty(plan.diff, plan.unit)}：${plan.before_text} → ${plan.qty_text}（保留认领人）`,
    },
    snapshot: {
      id: plan.shopping_id,
      qty_text: plan.before_text,
      updated_at: plan.updated_at,
      claimed_by: plan.claimed_by,
    },
  };
}

function inventoryCorrectOption(plan: InvCorrectPlan, item: ItemRow): AfterSalesImpactOption {
  if (plan.state === 'manual') {
    return {
      key: 'inventory_correct',
      label: '更正库存调整',
      description: '把当时扣减的库存差额加回去，保留后来消耗后的现状。',
      available: false,
      reason: plan.reason,
      default_checked: false,
      effect: null,
      snapshot: null,
    };
  }
  const unit = plan.unit;
  return {
    key: 'inventory_correct',
    label: '更正库存调整',
    description: '只把当时扣减的库存差额加回去；保留后来消耗与调整后的现状，不回滚售后状态。',
    available: true,
    reason: null,
    default_checked: false,
    effect: {
      key: 'inventory_correct',
      title: '更正库存',
      detail: `「${item.name}」冰箱库存：${plan.current_text} → ${plan.after_text}（只加回当时扣减的 ${impactQty(plan.back, unit)}）`,
    },
    snapshot: { id: plan.pantry_id, qty_text: plan.current_text, updated_at: plan.updated_at },
  };
}

function shoppingCorrectOption(plan: ShopCorrectPlan): AfterSalesImpactOption {
  const desc = '只抵消当时补进待购清单的差额，保留后来修改与家人认领，不回滚售后状态。';
  if (plan.state === 'manual') {
    return {
      key: 'shopping_correct',
      label: '更正重新待购',
      description: desc,
      available: false,
      reason: plan.reason,
      default_checked: false,
      effect: null,
      snapshot: null,
    };
  }
  const hint = claimHint(plan.claimed_by_name);
  let detail: string;
  if (plan.mode === 'restore') {
    detail = `把共享待购清单「${plan.title}」${plan.current_text} 改回 ${plan.next_qty_text}${hint}（抵消当时新增的差额）`;
  } else if (plan.mode === 'delete') {
    detail = `删除当时新增的共享待购条目「${plan.title}」${plan.current_text}（未被认领或修改）`;
  } else {
    detail = `共享待购清单「${plan.title}」：${plan.current_text} → ${plan.next_qty_text}（只减去当时新增的差额，保留后来修改与认领${plan.claimed_by_name ? `：${plan.claimed_by_name}` : ''}）`;
  }
  return {
    key: 'shopping_correct',
    label: '更正重新待购',
    description: desc,
    available: true,
    reason: null,
    default_checked: false,
    effect: { key: 'shopping_correct', title: '更正待购清单', detail },
    snapshot: {
      id: plan.shopping_id,
      qty_text: plan.current_text,
      updated_at: plan.updated_at,
      claimed_by: plan.claimed_by,
    },
  };
}

/* ------------------------------ 预览（只读） ------------------------------ */

const impactPreviewQuerySchema = z.object({
  item_id: idSchema,
  mode: z.enum(['return', 'correct']).optional(),
});

export function previewAfterSalesImpact(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawQuery: unknown,
): AfterSalesImpactPreview {
  const parsed = impactPreviewQuerySchema.safeParse(rawQuery ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const mode = parsed.data.mode ?? 'return';
  const caseRow = getOwnCaseRow(db, ownerId, caseId);
  const item = loadItem(db, caseId, parsed.data.item_id);
  const receipts = loadImpactReceipts(db, caseId).filter((r) => r.item_id === item.id);
  const validReceipts = receipts.filter((r) => r.status === 'ok' || r.status === 'skipped');
  const handledActions = new Set(validReceipts.map((r) => r.action as string));
  const shippedReceipts = validReceipts.filter((r) => r.action === 'return_shipped' && r.status === 'ok');
  const sections: AfterSalesImpactPreview['sections'] = { will_change: [], keep: [], manual_check: [] };
  const options: AfterSalesImpactOption[] = [];

  if (item.resolution !== 'return') {
    throw new HttpError(409, 'invalid_transition', '仅退货条目可确认寄回或调整库存', {
      latest: buildCaseView(db, caseRow),
      item_id: item.id,
      current_status: item.status,
    });
  }

  const pushCommonKeep = (): void => {
    sections.keep.push({
      key: 'refund',
      title: '退款与原账本',
      detail: '不会自动登记退款到账，也不改动原交易、退款流水或其他账本记录；退款仍需之后单独登记。',
    });
    sections.keep.push({
      key: 'other_items',
      title: '同一售后单的其他商品',
      detail: '只影响本商品条目，其他商品的进度与金额不变。',
    });
    sections.keep.push({
      key: 'claims',
      title: '家人认领与清单其他条目',
      detail: '共享待购清单里已有条目的认领人、标题与其他条目保持原样。',
    });
  };

  let phase: AfterSalesImpactPreview['phase'];
  let message: string | null = null;

  if (mode === 'return') {
    if (item.status === 'opened') {
      phase = 'confirm';
      sections.will_change.push({
        key: 'return_shipped',
        title: '确认寄回',
        detail: `「${item.name}」：待处理 → 已寄回（只登记寄回，不登记退款到账）`,
      });
      pushCommonKeep();
      sections.keep.push({
        key: 'timeline',
        title: '寄回事件与版本',
        detail: '寄回事件写入售后时间线并递增售后单版本，避免与家人的同时操作互相覆盖。',
      });
      for (const action of ['adjust_inventory', 'readd_shopping'] as const) {
        if (handledActions.has(action)) continue;
        if (action === 'adjust_inventory') {
          const plan = planInventoryAdjust(db, ownerId, caseRow, item);
          const opt = inventoryAdjustOption(plan, item);
          options.push(opt);
          if (!opt.available) sections.manual_check.push({ key: action, title: opt.label, detail: opt.reason ?? '请手工核对' });
        } else {
          const plan = planReaddShopping(db, ownerId, caseRow, item);
          const opt = readdShoppingOption(plan, item);
          options.push(opt);
          if (!opt.available) sections.manual_check.push({ key: action, title: opt.label, detail: opt.reason ?? '请手工核对' });
        }
      }
    } else if (shippedReceipts.length > 0) {
      phase = 'retry';
      const chosen: string[] = [];
      for (const r of shippedReceipts) {
        const arr = r.result?.options;
        if (Array.isArray(arr)) {
          for (const a of arr) if (typeof a === 'string' && !chosen.includes(a)) chosen.push(a);
        }
      }
      const pending = chosen.filter(
        (a): a is 'adjust_inventory' | 'readd_shopping' =>
          (a === 'adjust_inventory' || a === 'readd_shopping') && !handledActions.has(a),
      );
      pushCommonKeep();
      message =
        pending.length > 0
          ? '寄回已经成功登记，不会重复登记或重做退款；只需重新确认未完成的库存处理。'
          : '寄回已经成功登记，当时勾选的库存处理均已完成，没有需要重试的项目。';
      for (const action of pending) {
        if (action === 'adjust_inventory') {
          const plan = planInventoryAdjust(db, ownerId, caseRow, item);
          const opt = inventoryAdjustOption(plan, item);
          options.push(opt);
          if (!opt.available) sections.manual_check.push({ key: action, title: opt.label, detail: opt.reason ?? '请手工核对' });
        } else {
          const plan = planReaddShopping(db, ownerId, caseRow, item);
          const opt = readdShoppingOption(plan, item);
          options.push(opt);
          if (!opt.available) sections.manual_check.push({ key: action, title: opt.label, detail: opt.reason ?? '请手工核对' });
        }
      }
    } else {
      throw new HttpError(409, 'invalid_transition', '当前状态不可确认寄回（需为待处理 opened）', {
        latest: buildCaseView(db, caseRow),
        item_id: item.id,
        current_status: item.status,
      });
    }
  } else {
    phase = 'correct';
    const originals = validReceipts.filter(
      (r) => r.status === 'ok' && (r.action === 'adjust_inventory' || r.action === 'readd_shopping'),
    );
    if (originals.length === 0) {
      throw new HttpError(409, 'nothing_to_correct', '该条目没有可更正的库存调整记录', {
        latest: buildCaseView(db, caseRow),
        item_id: item.id,
      });
    }
    const correctedSources = new Set(
      validReceipts
        .filter((r) => (r.action === 'inventory_correct' || r.action === 'shopping_correct') && r.source_receipt_id)
        .map((r) => r.source_receipt_id as string),
    );
    sections.keep.push({
      key: 'case_progress',
      title: '售后状态与进展',
      detail: '已寄回等状态、寄回事件与退款进度保持不动；更正只处理冰箱库存与共享待购清单。',
    });
    pushCommonKeep();
    sections.keep.push({
      key: 'later_changes',
      title: '后来消耗与修改',
      detail: '只抵消本次新增的差额，保留后来消耗、家人修改与其他商品。',
    });
    const pendingOriginals = originals
      .filter((r) => !correctedSources.has(r.id))
      .sort((a, b) => (a.created_at < b.created_at ? 1 : a.created_at > b.created_at ? -1 : 0));
    for (const orig of pendingOriginals) {
      if (orig.action === 'adjust_inventory') {
        const plan = planInventoryCorrect(db, ownerId, orig);
        const opt = inventoryCorrectOption(plan, item);
        options.push(opt);
        if (!opt.available) sections.manual_check.push({ key: opt.key, title: opt.label, detail: opt.reason ?? '请手工核对' });
      } else {
        const plan = planShoppingCorrect(db, orig);
        const opt = shoppingCorrectOption(plan);
        options.push(opt);
        if (!opt.available) sections.manual_check.push({ key: opt.key, title: opt.label, detail: opt.reason ?? '请手工核对' });
      }
    }
    if (options.length === 0) message = '当时的库存调整都已更正，没有可再更正的项目。';
  }

  return {
    mode,
    phase,
    case_id: caseId,
    item_id: item.id,
    item_name: item.name,
    item_quantity: item.quantity,
    case_version: caseRow.version,
    item_status: item.status,
    sections,
    options,
    receipts,
    message,
  };
}

/* ------------------------------ 提交 ------------------------------ */

const impactSnapshotSchema = z
  .object({
    id: idSchema,
    qty_text: z.string().max(80).nullable().optional(),
    updated_at: z.string().max(80).nullable().optional(),
    claimed_by: idSchema.nullable().optional(),
  })
  .strict();

const impactSubmitSchema = z
  .object({
    mode: z.enum(['return', 'correct']),
    item_id: idSchema,
    expected_version: z.number().int().positive(),
    idempotency_key: z.string().trim().min(1).max(128),
    options: z
      .object({
        adjust_inventory: z.boolean().optional(),
        readd_shopping: z.boolean().optional(),
        inventory_correct: z.boolean().optional(),
        shopping_correct: z.boolean().optional(),
      })
      .strict()
      .optional(),
    expected: z
      .object({
        inventory: impactSnapshotSchema.nullable().optional(),
        shopping: impactSnapshotSchema.nullable().optional(),
      })
      .strict()
      .optional(),
    note: optionalText(2000).nullable().optional(),
    shipment: shipmentSchema.nullable().optional(),
    occurred_at: z
      .string()
      .trim()
      .max(40)
      .refine((s) => Number.isFinite(Date.parse(s)), '时间格式无效')
      .optional(),
  })
  .strict();

function snapshotMatches(exp: unknown, want: { id: string; qty_text: string; updated_at: string; claimed_by?: string | null }): boolean {
  if (!exp || typeof exp !== 'object') return false;
  const e = exp as Record<string, unknown>;
  if (e.id !== want.id) return false;
  if ((e.qty_text ?? null) !== want.qty_text) return false;
  if ((e.updated_at ?? null) !== want.updated_at) return false;
  if (want.claimed_by !== undefined && (e.claimed_by ?? null) !== want.claimed_by) return false;
  return true;
}

type ConflictInfo = { action: AfterSalesImpactAction; code: string; reason: string };
type AttemptResult = { ok: true; outcome: AfterSalesImpactOutcome } | { ok: false; conflict: ConflictInfo };

export function submitAfterSalesImpact(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  rawBody: unknown,
): AfterSalesImpactSubmitResult {
  const parsed = impactSubmitSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throw invalidBody(parsed.error);
  const body = parsed.data;
  const mode = body.mode;
  const itemId = body.item_id;
  const RETURN_OPTIONS = ['adjust_inventory', 'readd_shopping'] as const;
  const CORRECT_OPTIONS = ['inventory_correct', 'shopping_correct'] as const;
  const selectedReturn = RETURN_OPTIONS.filter((k) => body.options?.[k] === true);
  const selectedCorrect = CORRECT_OPTIONS.filter((k) => body.options?.[k] === true);
  if (mode === 'return' && selectedCorrect.length > 0) {
    throw new HttpError(400, 'invalid_options', '确认寄回时只能选择「调整库存」或「重新待购」');
  }
  if (mode === 'correct' && selectedReturn.length > 0) {
    throw new HttpError(400, 'invalid_options', '更正时只能选择「更正库存调整」或「更正重新待购」');
  }
  if (mode === 'correct' && selectedCorrect.length === 0) {
    throw new HttpError(400, 'invalid_options', '更正至少需要选择一项');
  }
  const selected: ImpactOptionKey[] = [...(mode === 'return' ? selectedReturn : selectedCorrect)] as ImpactOptionKey[];
  const shipmentForFp = mode === 'return' && body.shipment !== undefined ? cleanShipment(body.shipment ?? null) : null;
  const fingerprint = JSON.stringify({
    v: 1,
    mode,
    item_id: itemId,
    options: [...selected].sort(),
    note: mode === 'return' ? (body.note ?? null) : null,
    shipment: shipmentForFp,
  });

  let caseRow = getOwnCaseRow(db, ownerId, caseId);
  if (!tableExists(db, 'after_sales_impact_receipts')) {
    throw new HttpError(500, 'after_sales_impact_unavailable', '库存影响回执表不可用');
  }

  // 同键重放 / 同键异载荷
  const existingForKey = db
    .prepare(`SELECT * FROM after_sales_impact_receipts WHERE owner_id = ? AND idempotency_key = ?`)
    .all(ownerId, body.idempotency_key) as ImpactReceiptRow[];
  for (const r of existingForKey) {
    if (r.fingerprint !== fingerprint || r.case_id !== caseId) {
      throw new HttpError(409, 'idempotency_conflict', '该幂等键已用于另一组库存处理选择；请关闭后重新打开影响清单再确认', {
        latest: buildCaseView(db, caseRow),
      });
    }
  }
  const doneActions = (): Set<string> => new Set(existingOrAll().map((r) => r.action as string));
  const existingOrAll = (): AfterSalesImpactReceiptView[] =>
    loadImpactReceipts(db, caseId).filter((r) => r.item_id === itemId);

  const versionConflict = (): HttpError =>
    new HttpError(409, 'version_conflict', '售后单已被其他操作更新，请载入最新状态后重试', {
      latest: buildCaseView(db, caseRow),
      current_version: caseRow.version,
      expected_version: body.expected_version,
    });

  const results: AfterSalesImpactOutcome[] = [];
  let idempotent = false;
  let didAnything = false;

  const item0 = loadItem(db, caseId, itemId);
  if (item0.resolution !== 'return') {
    throw new HttpError(409, 'invalid_transition', '仅退货条目可确认寄回或调整库存', {
      latest: buildCaseView(db, caseRow),
      item_id: item0.id,
      current_status: item0.status,
    });
  }

  /* ---------------------------- 确认寄回（基础事件） ---------------------------- */
  if (mode === 'return') {
    const anyShipped = existingOrAll().some((r) => r.action === 'return_shipped' && r.status === 'ok');
    if (!anyShipped) {
      if (item0.status !== 'opened') {
        throw new HttpError(409, 'invalid_transition', '当前状态不可确认寄回（需为待处理 opened）', {
          latest: buildCaseView(db, caseRow),
          item_id: item0.id,
          current_status: item0.status,
        });
      }
      if (body.expected_version !== caseRow.version) throw versionConflict();
      const baseTx = db.transaction(() => {
        const ts = nowIso();
        const row = getOwnCaseRow(db, ownerId, caseId);
        if (row.version !== body.expected_version) {
          throw new HttpError(409, 'version_conflict', '售后单已被其他操作更新，请载入最新状态后重试', {
            latest: buildCaseView(db, row),
            current_version: row.version,
            expected_version: body.expected_version,
          });
        }
        const fresh = loadItem(db, caseId, itemId);
        if (fresh.status !== 'opened') {
          throw new HttpError(409, 'invalid_transition', '该条目已不是待处理状态，请刷新后核对', {
            latest: buildCaseView(db, row),
            item_id: fresh.id,
            current_status: fresh.status,
          });
        }
        const cleanedShipment = body.shipment !== undefined ? cleanShipment(body.shipment ?? null) : null;
        const nextShipmentJson =
          body.shipment !== undefined ? (cleanedShipment ? JSON.stringify(cleanedShipment) : null) : fresh.shipment_json ?? null;
        db.prepare(
          `UPDATE after_sales_items SET status = 'return_shipped', shipment_json = ?, version = version + 1, updated_at = ?
            WHERE id = ? AND case_id = ?`,
        ).run(nextShipmentJson, ts, fresh.id, caseId);
        const ev = insertEvent(db, ownerId, caseId, ts, {
          itemId: fresh.id,
          type: 'return_shipped',
          fromStatus: 'opened',
          toStatus: 'return_shipped',
          note: body.note ?? null,
          occurredAt: normalizeOccurredAt(body.occurred_at, ts),
          meta: { shipment: parseJsonObject(nextShipmentJson), options: [...selected], source: 'impact' },
        });
        const status = deriveCaseStatus(loadItems(db, caseId));
        db.prepare(`UPDATE after_sales_cases SET status = ?, version = version + 1, updated_at = ? WHERE id = ?`).run(status, ts, caseId);
        const after = getOwnCaseRow(db, ownerId, caseId);
        insertImpactReceipt(
          db,
          ownerId,
          caseId,
          itemId,
          'return_shipped',
          body.idempotency_key,
          fingerprint,
          'ok',
          { event_id: ev.id, case_version_after: after.version, options: [...selected], note: body.note ?? null, detail: '已确认寄回' },
          null,
          ts,
        );
        const receiptRow = db
          .prepare(
            `SELECT id FROM after_sales_impact_receipts WHERE owner_id = ? AND idempotency_key = ? AND action = 'return_shipped'`,
          )
          .get(ownerId, body.idempotency_key) as { id: string } | undefined;
        return { version: after.version, receiptId: receiptRow?.id ?? null };
      });
      const baseDone = baseTx.immediate();
      didAnything = true;
      caseRow = getOwnCaseRow(db, ownerId, caseId);
      results.push({ action: 'return_shipped', status: 'ok', detail: '已确认寄回', receipt_id: baseDone.receiptId });
    } else {
      caseRow = getOwnCaseRow(db, ownerId, caseId);
      idempotent = true;
    }
  }

  /* ---------------------------- 选项：调整库存 / 重新待购 ---------------------------- */
  const handledAfterBase = doneActions();
  const pendingReturn = selectedReturn.filter((k) => !handledAfterBase.has(k));
  if (mode === 'return' && pendingReturn.length > 0) {
    // 若刚才是本请求完成的寄回（版本 +1），以新版本为准；否则要求客户端带上最新版本
    const freshCase = getOwnCaseRow(db, ownerId, caseId);
    const baseWasDoneByThisRequest = didAnything && results.some((r) => r.action === 'return_shipped');
    if (!baseWasDoneByThisRequest && body.expected_version !== freshCase.version) {
      caseRow = freshCase;
      throw new HttpError(409, 'version_conflict', '售后单已被其他操作更新，请载入最新状态后重试', {
        latest: buildCaseView(db, caseRow),
        current_version: caseRow.version,
        expected_version: body.expected_version,
        results,
      });
    }
  }

  for (const action of pendingReturn) {
    let outcome: AttemptResult;
    if (action === 'adjust_inventory') {
      const tx = db.transaction((): AttemptResult => {
        const ts = nowIso();
        const freshCase = getOwnCaseRow(db, ownerId, caseId);
        const freshItem = loadItem(db, caseId, itemId);
        const plan = planInventoryAdjust(db, ownerId, freshCase, freshItem);
        if (plan.state === 'manual') {
          return { ok: false, conflict: { action: 'adjust_inventory', code: 'inventory_needs_check', reason: plan.reason } };
        }
        const exp = body.expected?.inventory ?? null;
        if (!snapshotMatches(exp, { id: plan.pantry_id, qty_text: plan.before_text, updated_at: plan.updated_at })) {
          return {
            ok: false,
            conflict: {
              action: 'adjust_inventory',
              code: 'inventory_conflict',
              reason: `冰箱库存与核对时不一致（现为 ${plan.before_text}），请按最新库存重新确认`,
            },
          };
        }
        const upd = db
          .prepare(
            `UPDATE pantry_items SET qty = ?, updated_at = ?
              WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND qty IS ? AND updated_at = ?`,
          )
          .run(plan.after_text, ts, plan.pantry_id, ownerId, plan.before_text, plan.updated_at);
        if (upd.changes !== 1) {
          return {
            ok: false,
            conflict: { action: 'adjust_inventory', code: 'inventory_conflict', reason: '冰箱库存刚被其他操作修改，请按最新库存重新确认' },
          };
        }
        const detail = `「${freshItem.name}」冰箱库存：${plan.before_text} → ${plan.after_text}`;
        const receipt = insertImpactReceipt(
          db,
          ownerId,
          caseId,
          itemId,
          'adjust_inventory',
          body.idempotency_key,
          fingerprint,
          'ok',
          { pantry_id: plan.pantry_id, unit: plan.unit, delta: plan.delta, before_text: plan.before_text, after_text: plan.after_text, detail },
          null,
          ts,
        );
        return { ok: true, outcome: { action: 'adjust_inventory', status: 'ok', detail, receipt_id: receipt.id } };
      });
      outcome = tx.immediate();
    } else {
      const tx = db.transaction((): AttemptResult => {
        const ts = nowIso();
        const freshCase = getOwnCaseRow(db, ownerId, caseId);
        const freshItem = loadItem(db, caseId, itemId);
        const plan = planReaddShopping(db, ownerId, freshCase, freshItem);
        if (plan.state === 'manual') {
          return { ok: false, conflict: { action: 'readd_shopping', code: 'shopping_needs_check', reason: plan.reason } };
        }
        if (plan.mode === 'create') {
          if (body.expected?.shopping !== null) {
            return {
              ok: false,
              conflict: {
                action: 'readd_shopping',
                code: 'shopping_conflict',
                reason: '共享待购清单与核对时不一致（出现了同名条目），请按最新清单重新确认',
              },
            };
          }
          const sid = randomUUID();
          db.prepare(
            `INSERT INTO shopping_items (id, owner_id, title, qty, added_by, claimed_by, is_done, from_pantry, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, NULL, 0, 0, ?, ?)`,
          ).run(sid, ownerId, freshItem.name, plan.qty_text, memberDisplayName(db, ownerId), ts, ts);
          const detail = `在共享待购清单新增「${freshItem.name}」${plan.qty_text}`;
          const receipt = insertImpactReceipt(
            db,
            ownerId,
            caseId,
            itemId,
            'readd_shopping',
            body.idempotency_key,
            fingerprint,
            'ok',
            {
              shopping_id: sid,
              mode: 'create',
              title: freshItem.name,
              before_text: null,
              after_text: plan.qty_text,
              after_updated_at: ts,
              claimed_by: null,
              unit: plan.unit,
              delta: plan.diff,
              detail,
            },
            null,
            ts,
          );
          return { ok: true, outcome: { action: 'readd_shopping', status: 'ok', detail, receipt_id: receipt.id } };
        }
        const exp = body.expected?.shopping ?? null;
        if (
          !snapshotMatches(exp, {
            id: plan.shopping_id,
            qty_text: plan.before_text,
            updated_at: plan.updated_at,
            claimed_by: plan.claimed_by,
          })
        ) {
          return {
            ok: false,
            conflict: {
              action: 'readd_shopping',
              code: 'shopping_conflict',
              reason: `共享待购清单与核对时不一致（现为 ${plan.before_text}${claimHint(plan.claimed_by_name)}），请按最新清单重新确认`,
            },
          };
        }
        if (plan.mode === 'enough') {
          const detail = `共享待购清单已有「${freshItem.name}」${plan.before_text}，数量已够，未改动清单`;
          const receipt = insertImpactReceipt(
            db,
            ownerId,
            caseId,
            itemId,
            'readd_shopping',
            body.idempotency_key,
            fingerprint,
            'skipped',
            {
              shopping_id: plan.shopping_id,
              mode: 'enough',
              title: plan.title,
              before_text: plan.before_text,
              after_text: plan.before_text,
              after_updated_at: plan.updated_at,
              claimed_by: plan.claimed_by,
              unit: plan.unit,
              delta: 0,
              detail,
            },
            null,
            ts,
          );
          return { ok: true, outcome: { action: 'readd_shopping', status: 'skipped', detail, receipt_id: receipt.id } };
        }
        const upd = db
          .prepare(
            `UPDATE shopping_items SET qty = ?, updated_at = ?
              WHERE id = ? AND deleted_at IS NULL AND is_done = 0 AND qty IS ? AND updated_at = ? AND claimed_by IS ?`,
          )
          .run(plan.qty_text, ts, plan.shopping_id, plan.before_text, plan.updated_at, plan.claimed_by);
        if (upd.changes !== 1) {
          return {
            ok: false,
            conflict: { action: 'readd_shopping', code: 'shopping_conflict', reason: '共享待购清单刚被其他操作修改，请按最新清单重新确认' },
          };
        }
        const detail = `共享待购清单「${freshItem.name}」：${plan.before_text} → ${plan.qty_text}（仅补差额 ${impactQty(plan.diff, plan.unit)}，保留认领人）`;
        const receipt = insertImpactReceipt(
          db,
          ownerId,
          caseId,
          itemId,
          'readd_shopping',
          body.idempotency_key,
          fingerprint,
          'ok',
          {
            shopping_id: plan.shopping_id,
            mode: 'increment',
            title: plan.title,
            before_text: plan.before_text,
            after_text: plan.qty_text,
            after_updated_at: ts,
            claimed_by: plan.claimed_by,
            unit: plan.unit,
            delta: plan.diff,
            detail,
          },
          null,
          ts,
        );
        return { ok: true, outcome: { action: 'readd_shopping', status: 'ok', detail, receipt_id: receipt.id } };
      });
      outcome = tx.immediate();
    }
    if (!outcome.ok) {
      throwImpactConflict(db, ownerId, caseId, itemId, mode, outcome.conflict, body.idempotency_key, results);
    }
    results.push(outcome.outcome);
    didAnything = true;
  }

  /* ---------------------------- 更正：只抵消本次新增差额 ---------------------------- */
  if (mode === 'correct') {
    const handledForCorrect = doneActions();
    const pendingCorrect = selectedCorrect.filter((k) => !handledForCorrect.has(k));
    if (pendingCorrect.length === 0) {
      // 同键重放（已核对过指纹）原样返回；换一个新键再点一次更正必须明确告知「已经更正过」，
      // 不能伪装成成功，否则界面会让人以为又抵消了一次。
      if (existingForKey.length > 0) {
        return finishImpact(db, ownerId, caseId, itemId, results, body.idempotency_key, true, true);
      }
      caseRow = getOwnCaseRow(db, ownerId, caseId);
      throw new HttpError(409, 'already_corrected', '这次库存调整已被更正过，请刷新查看', {
        latest: buildCaseView(db, caseRow),
        item_id: itemId,
        actions: selectedCorrect,
      });
    }
    caseRow = getOwnCaseRow(db, ownerId, caseId);
    if (body.expected_version !== caseRow.version) throw versionConflict();

    for (const action of pendingCorrect) {
      const tx = db.transaction((): AttemptResult => {
        const ts = nowIso();
        const all = loadImpactReceipts(db, caseId).filter((r) => r.item_id === itemId);
        const originalAction: AfterSalesImpactAction = action === 'inventory_correct' ? 'adjust_inventory' : 'readd_shopping';
        const orig = [...all].reverse().find((r) => r.action === originalAction && r.status === 'ok');
        if (!orig) {
          return {
            ok: false,
            conflict: { action, code: 'nothing_to_correct', reason: '该条目没有可更正的库存调整记录' },
          };
        }
        const already = all.find((r) => r.action === action && r.source_receipt_id === orig.id);
        if (already) {
          return {
            ok: false,
            conflict: { action, code: 'already_corrected', reason: '这次库存调整已被更正过，请刷新查看' },
          };
        }
        if (action === 'inventory_correct') {
          const plan = planInventoryCorrect(db, ownerId, orig);
          if (plan.state === 'manual') {
            return { ok: false, conflict: { action, code: 'inventory_needs_check', reason: plan.reason } };
          }
          const exp = body.expected?.inventory ?? null;
          if (!snapshotMatches(exp, { id: plan.pantry_id, qty_text: plan.current_text, updated_at: plan.updated_at })) {
            return {
              ok: false,
              conflict: {
                action,
                code: 'inventory_conflict',
                reason: `冰箱库存与核对时不一致（现为 ${plan.current_text}），请按最新库存重新确认`,
              },
            };
          }
          const upd = db
            .prepare(
              `UPDATE pantry_items SET qty = ?, updated_at = ?
                WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND qty IS ? AND updated_at = ?`,
            )
            .run(plan.after_text, ts, plan.pantry_id, ownerId, plan.current_text, plan.updated_at);
          if (upd.changes !== 1) {
            return {
              ok: false,
              conflict: { action, code: 'inventory_conflict', reason: '冰箱库存刚被其他操作修改，请按最新库存重新确认' },
            };
          }
          const item = loadItem(db, caseId, itemId);
          const detail = `「${item.name}」冰箱库存：${plan.current_text} → ${plan.after_text}（只加回当时扣减的 ${impactQty(plan.back, plan.unit)}）`;
          const receipt = insertImpactReceipt(
            db,
            ownerId,
            caseId,
            itemId,
            'inventory_correct',
            body.idempotency_key,
            fingerprint,
            'ok',
            {
              original_receipt_id: orig.id,
              original_action: originalAction,
              original_idempotency_key: null,
              pantry_id: plan.pantry_id,
              delta: plan.back,
              before_text: plan.current_text,
              after_text: plan.after_text,
              unit: plan.unit,
              mode: 'add_back',
              detail,
            },
            orig.id,
            ts,
          );
          return { ok: true, outcome: { action, status: 'ok', detail, receipt_id: receipt.id } };
        }
        const plan = planShoppingCorrect(db, orig);
        if (plan.state === 'manual') {
          return { ok: false, conflict: { action, code: 'shopping_needs_check', reason: plan.reason } };
        }
        const exp = body.expected?.shopping ?? null;
        if (
          !snapshotMatches(exp, {
            id: plan.shopping_id,
            qty_text: plan.current_text,
            updated_at: plan.updated_at,
            claimed_by: plan.claimed_by,
          })
        ) {
          return {
            ok: false,
            conflict: {
              action,
              code: 'shopping_conflict',
              reason: `共享待购清单与核对时不一致（现为 ${plan.current_text}${claimHint(plan.claimed_by_name)}），请按最新清单重新确认`,
            },
          };
        }
        if (plan.mode === 'delete') {
          const upd = db
            .prepare(
              `UPDATE shopping_items SET deleted_at = ?, updated_at = ?
                WHERE id = ? AND deleted_at IS NULL AND is_done = 0 AND qty IS ? AND updated_at = ? AND claimed_by IS ?`,
            )
            .run(ts, ts, plan.shopping_id, plan.current_text, plan.updated_at, plan.claimed_by);
          if (upd.changes !== 1) {
            return {
              ok: false,
              conflict: { action, code: 'shopping_conflict', reason: '共享待购清单刚被其他操作修改，请按最新清单重新确认' },
            };
          }
          const detail = `删除当时新增的共享待购条目「${plan.title}」${plan.current_text}（未被认领或修改）`;
          const receipt = insertImpactReceipt(
            db,
            ownerId,
            caseId,
            itemId,
            'shopping_correct',
            body.idempotency_key,
            fingerprint,
            'ok',
            {
              original_receipt_id: orig.id,
              original_action: originalAction,
              original_idempotency_key: null,
              shopping_id: plan.shopping_id,
              title: plan.title,
              mode: 'delete',
              delta: 0,
              before_text: plan.current_text,
              after_text: null,
              unit: plan.unit,
              detail,
            },
            orig.id,
            ts,
          );
          return { ok: true, outcome: { action, status: 'ok', detail, receipt_id: receipt.id } };
        }
        const nextQty = plan.next_qty_text ?? plan.current_text;
        const upd = db
          .prepare(
            `UPDATE shopping_items SET qty = ?, updated_at = ?
              WHERE id = ? AND deleted_at IS NULL AND is_done = 0 AND qty IS ? AND updated_at = ? AND claimed_by IS ?`,
          )
          .run(nextQty, ts, plan.shopping_id, plan.current_text, plan.updated_at, plan.claimed_by);
        if (upd.changes !== 1) {
          return {
            ok: false,
            conflict: { action, code: 'shopping_conflict', reason: '共享待购清单刚被其他操作修改，请按最新清单重新确认' },
          };
        }
        const detail = `共享待购清单「${plan.title}」：${plan.current_text} → ${nextQty}`;
        const receipt = insertImpactReceipt(
          db,
          ownerId,
          caseId,
          itemId,
          'shopping_correct',
          body.idempotency_key,
          fingerprint,
          'ok',
          {
            original_receipt_id: orig.id,
            original_action: originalAction,
            original_idempotency_key: null,
            shopping_id: plan.shopping_id,
            title: plan.title,
            mode: plan.mode,
            delta: 0,
            before_text: plan.current_text,
            after_text: nextQty,
            unit: plan.unit,
            detail,
          },
          orig.id,
          ts,
        );
        return { ok: true, outcome: { action, status: 'ok', detail, receipt_id: receipt.id } };
      });
      const outcome = tx.immediate();
      if (!outcome.ok) {
        throwImpactConflict(db, ownerId, caseId, itemId, mode, outcome.conflict, body.idempotency_key, results);
      }
      results.push(outcome.outcome);
      didAnything = true;
    }
  }

  return finishImpact(db, ownerId, caseId, itemId, results, body.idempotency_key, true, idempotent || !didAnything);
}

function finishImpact(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  itemId: string,
  results: AfterSalesImpactOutcome[],
  idempotencyKey: string,
  completed: boolean,
  idempotent: boolean,
): AfterSalesImpactSubmitResult {
  const view = reloadCaseView(db, caseId);
  const rows = db
    .prepare(
      `SELECT * FROM after_sales_impact_receipts WHERE case_id = ? AND item_id = ? AND idempotency_key = ? ORDER BY created_at ASC, rowid ASC`,
    )
    .all(caseId, itemId, idempotencyKey) as ImpactReceiptRow[];
  const receipts = rows.map(impactReceiptView);
  const merged: AfterSalesImpactOutcome[] = [...results];
  for (const r of receipts) {
    if (!merged.some((m) => m.action === r.action)) {
      merged.push({
        action: r.action,
        status: r.status,
        detail: typeof r.result?.detail === 'string' ? (r.result.detail as string) : null,
        receipt_id: r.id,
      });
    }
  }
  merged.sort((a, b) => a.action.localeCompare(b.action));
  return {
    ...view,
    impact_receipts: view.impact_receipts,
    results: merged,
    receipts,
    completed,
    idempotent,
  };
}

function throwImpactConflict(
  db: Database.Database,
  ownerId: string,
  caseId: string,
  itemId: string,
  mode: 'return' | 'correct',
  conflict: ConflictInfo,
  idempotencyKey: string,
  results: AfterSalesImpactOutcome[],
): never {
  let latest: AfterSalesCaseView;
  let preview: AfterSalesImpactPreview | null = null;
  try {
    latest = reloadCaseView(db, caseId);
  } catch {
    latest = buildCaseView(db, getOwnCaseRow(db, ownerId, caseId));
  }
  try {
    preview = previewAfterSalesImpact(db, ownerId, caseId, { item_id: itemId, mode });
  } catch {
    preview = null;
  }
  const own = loadImpactReceipts(db, caseId).filter((r) => r.item_id === itemId);
  const resultsOut = [...results];
  for (const r of own.filter((x) => x.action === conflict.action)) {
    if (!resultsOut.some((m) => m.action === r.action)) {
      resultsOut.push({
        action: r.action,
        status: r.status,
        detail: typeof r.result?.detail === 'string' ? (r.result.detail as string) : null,
        receipt_id: r.id,
      });
    }
  }
  resultsOut.push({ action: conflict.action, status: 'conflict', detail: conflict.reason, receipt_id: null });
  throw new HttpError(409, conflict.code, conflict.reason, {
    latest,
    preview,
    results: resultsOut,
    receipts: db
      .prepare(`SELECT * FROM after_sales_impact_receipts WHERE case_id = ? AND item_id = ? ORDER BY created_at ASC, rowid ASC`)
      .all(caseId, itemId)
      .map((r) => impactReceiptView(r as ImpactReceiptRow)),
    idempotency_key: idempotencyKey,
    conflict,
    item_id: itemId,
    mode,
  });
}
