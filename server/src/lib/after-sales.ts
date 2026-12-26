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
      const linked = db
        .prepare(`SELECT id, case_id, item_id FROM after_sales_ledger_links WHERE relation_type = 'refund' AND txn_id = ?`)
        .get(txnId) as { id: string; case_id: string; item_id: string | null } | undefined;
      if (linked) {
        throw new HttpError(409, 'refund_transaction_already_linked', '该退款流水已关联到其它退款记录', {
          latest: buildCaseView(db, caseRow),
          linked_case_id: linked.case_id,
          linked_item_id: linked.item_id,
        });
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
