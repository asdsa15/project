/**
 * LifeOS v1.9 财务闭环（闭环 1）：小票「一拍四联」POST /api/receipts/commit。
 *
 * 一次提交、四步入账（每步独立事务 + 分步回执 + 单步重试，幂等键 receipt_id）：
 *   1. transaction —— 防重记账：关联支付事件 / 已有同额交易，或新建 1 笔支出交易（绝不重复记账）
 *   2. shopping    —— 把 matched_shopping_ids 标为已购买（shopping_items.is_done = 1）
 *   3. pantry      —— 把 is_food 且 save_pantry 的食材写入 pantry_items（expiry_date = occurred_at 当天 + est_shelf_days）
 *   4. prices      —— 把 record_price 且有明确单价的条目写入 price_records（整单优惠未分摊 → price_note='含整单优惠参考价'）
 *
 * 金额单位：
 *   - 小票请求与回执里的小票金额（paid_amount / subtotal / discount / unit_price / line_total）一律「元」（可带 2 位小数）；
 *   - 支付事件、price_records.price 同样以「元」存储；transactions.amount 为「元」；
 *   - 注意与报销单的「分」（expected_amount_cents 等）区分。
 *
 * 幂等：
 *   - receipt_commits(receipt_id PK, owner_id, payload_json, payload_hash, result_json, created_at, updated_at)
 *   - 同一 receipt_id 由不同成员提交 → 409 receipt_conflict；同一成员但关键载荷（归一化后）不一致 → 409 receipt_conflict。
 *   - 重试可只带 { receipt_id, steps?: [...] }（不带任何业务字段）→ 沿用已存载荷；带任一业务字段则视为完整载荷（必须含 paid_amount）。
 *   - 指定 steps 时：只执行「被指定 且 尚无成功结果」的步骤；已成功的步骤直接返回缓存结果，不重复写入。
 *   - 任一步骤失败只回滚该步骤自身，其余步骤照常落库；失败步骤 ok=false、action='failed'、error={code,message}，
 *     之后再次提交（steps 省略时也会自动重跑失败步骤）只重试失败步骤。
 *   - 已成功的步骤不会被后续重试覆盖（即使不带 steps 再次提交完整载荷，也全部命中缓存，不翻倍）。
 */
import { createHash, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../../db/index.js';
import { HttpError } from '../../lib/sync.js';
import { findPaymentEvent, resolvePaymentEvent } from '../../lib/payment-events.js';

/* -------------------------------------------------------------------------- */
/* 常量与 DDL                                                                  */
/* -------------------------------------------------------------------------- */

export const RECEIPT_STEPS = ['transaction', 'shopping', 'pantry', 'prices'] as const;
export type ReceiptStep = (typeof RECEIPT_STEPS)[number];

export type ReceiptStepAction = 'created' | 'linked' | 'skipped' | 'failed';

/** 食材未给 est_shelf_days 时的保守默认保质天数。 */
export const DEFAULT_SHELF_DAYS = 3;
/** 单张罚单最多条目数。 */
export const MAX_RECEIPT_ITEMS = 200;
/** 小票金额上限（元）。 */
export const MAX_RECEIPT_YUAN = 100_000_000;
/** 整单优惠未分摊到单品时的参考价备注（固定文案，不污染纯历史单价）。 */
export const RECEIPT_DISCOUNT_PRICE_NOTE = '含整单优惠参考价';
/** 价格记录 source 值。 */
export const RECEIPT_PRICE_SOURCE = 'receipt';

export const RECEIPT_COMMITS_DDL = `
CREATE TABLE IF NOT EXISTS receipt_commits (
  receipt_id   TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  payload_hash TEXT NOT NULL,
  result_json  TEXT NOT NULL,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_receipt_commits_owner ON receipt_commits(owner_id, updated_at DESC);
`;

/**
 * price_records 目前不在 schema.sql / migrateV18 中（server-vision 的 fts 仅把它当可选表）。
 * 这里给出建议 DDL（模块内 CREATE TABLE IF NOT EXISTS 保底；patch-request 建议并入 schema.sql）。
 * 尽量沿用旧项目的列（item_name/price/unit/store/recorded_at/price_note/source/owner_id）。
 */
export const PRICE_RECORDS_DDL = `
CREATE TABLE IF NOT EXISTS price_records (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT NOT NULL,
  item_name        TEXT NOT NULL,
  price            REAL NOT NULL,
  unit             TEXT,
  qty              TEXT,
  store            TEXT,
  recorded_at      TEXT NOT NULL,
  price_note       TEXT,
  source           TEXT NOT NULL DEFAULT 'receipt',
  receipt_id       TEXT,
  receipt_item_key TEXT,
  txn_id           TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  deleted_at       TEXT,
  change_seq       INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_price_records_owner_item ON price_records(owner_id, item_name, recorded_at DESC);
CREATE INDEX IF NOT EXISTS idx_price_records_receipt ON price_records(receipt_id, receipt_item_key);
`;

/* -------------------------------------------------------------------------- */
/* 类型                                                                        */
/* -------------------------------------------------------------------------- */

export type NormalizedReceiptItem = {
  name: string;
  qty: string;
  unit: string | null;
  unit_price: number | null;
  line_total: number | null;
  is_food: boolean;
  est_shelf_days: number | null;
  selected: boolean;
  save_pantry: boolean;
  record_price: boolean;
  price_note: string | null;
  discount_allocated: boolean;
  category: string | null;
};

export type NormalizedReceipt = {
  receipt_id: string;
  merchant: string | null;
  occurred_at: string;
  occurred_date_bj: string;
  subtotal: number | null;
  discount: number;
  paid_amount: number;
  items: NormalizedReceiptItem[];
  matched_payment_event_id: string | null;
  matched_shopping_ids: string[];
  receipt_url: string | null;
  note: string | null;
  category: string | null;
  /** 首次提交时请求的步骤（缺省=全部）；仅作记录，重试时以当次 body.steps 为准。 */
  steps: ReceiptStep[];
};

export type StepError = { code: string; message: string };

export type StepResult = {
  ok: boolean;
  action: ReceiptStepAction;
  status: ReceiptStepAction;
  count: number;
  ids: string[];
  error?: StepError;
};

export type TransactionStepResult = StepResult & {
  id?: string | null;
  transaction_id?: string | null;
  amount?: number;
  paid_amount?: number;
  created?: boolean;
  linked?: boolean;
  duplicate?: boolean;
  payment_event_id?: string | null;
  linked_reason?: string;
  payment_event_resolved?: boolean;
};

export type ShoppingStepResult = StepResult & {
  marked?: number;
  requested_ids?: string[];
  already_done_ids?: string[];
  missing_ids?: string[];
};

export type PantryStepResult = StepResult & {
  added?: number;
  skipped_existing?: number;
  skipped_not_selected?: number;
};

export type PricesStepResult = StepResult & {
  recorded?: number;
  skipped_no_price?: number;
};

export type StoredReceiptResult = {
  receipt_id: string;
  steps: Partial<Record<ReceiptStep, StepResult>>;
  created_at: string;
  updated_at: string;
};

export type ReceiptCommitResult = {
  receipt_id: string;
  ok: boolean;
  status: 'completed' | 'partial';
  requested_steps: ReceiptStep[];
  completed_steps: ReceiptStep[];
  pending_steps: ReceiptStep[];
  /** true = 本次请求没有执行任何步骤（全部命中缓存或未被请求） */
  idempotent: boolean;
  transaction: TransactionStepResult;
  shopping: ShoppingStepResult;
  pantry: PantryStepResult;
  prices: PricesStepResult;
  steps: {
    transaction: TransactionStepResult;
    shopping: ShoppingStepResult;
    pantry: PantryStepResult;
    prices: PricesStepResult;
  };
  payload_hash: string;
  created_at: string;
  updated_at: string;
  warnings: string[];
};

/* -------------------------------------------------------------------------- */
/* 表保底创建                                                                  */
/* -------------------------------------------------------------------------- */

function ensureReceiptCommitsTable(db: Database.Database): void {
  db.exec(RECEIPT_COMMITS_DDL);
}

export function ensurePriceRecordsTable(db: Database.Database): void {
  db.exec(PRICE_RECORDS_DDL);
}

/** 路由注册时调用：尽力创建模块自有的两张表（receipt_commits 必须成功；price_records 失败留给 prices 步骤报错）。 */
export function ensureV19FinanceTables(db: Database.Database): void {
  ensureReceiptCommitsTable(db);
  try {
    ensurePriceRecordsTable(db);
  } catch {
    /* 留给 prices 步骤报错（可单步重试） */
  }
}

function tableExists(db: Database.Database, name: string): boolean {
  return !!db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name);
}

/* -------------------------------------------------------------------------- */
/* 小工具：数值/日期/哈希                                                       */
/* -------------------------------------------------------------------------- */

const BJ_OFFSET_MS = 8 * 3600 * 1000;

function round2(n: number): number {
  if (!Number.isFinite(n)) return 0;
  const v = Math.round((n + Number.EPSILON) * 100) / 100;
  return v === 0 ? 0 : v;
}

function beijingYmd(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) {
    const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
    if (m) return `${m[1]}-${m[2]}-${m[3]}`;
    return new Date(Date.now() + BJ_OFFSET_MS).toISOString().slice(0, 10);
  }
  return new Date(d.getTime() + BJ_OFFSET_MS).toISOString().slice(0, 10);
}

function beijingDayOfIso(raw: unknown): string | null {
  if (typeof raw !== 'string' || raw.trim() === '') return null;
  const s = raw.trim();
  const d = new Date(s);
  if (!Number.isNaN(d.getTime())) {
    // 只有日期没有时间/时区的字符串（YYYY-MM-DD）被 JS 当作 UTC 零点，这里直接取字面日期
    if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
    return new Date(d.getTime() + BJ_OFFSET_MS).toISOString().slice(0, 10);
  }
  const m = /^(\d{4}-\d{2}-\d{2})/.exec(s);
  return m && m[1] ? m[1] : null;
}

function addDaysYmd(ymd: string, days: number): string {
  const [y, m, d] = ymd.split('-').map((x) => Number(x));
  const dt = new Date(Date.UTC(y ?? 1970, (m ?? 1) - 1, d ?? 1));
  dt.setUTCDate(dt.getUTCDate() + days);
  return dt.toISOString().slice(0, 10);
}

function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map((v) => canonicalJson(v)).join(',')}]`;
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(obj[k])}`).join(',')}}`;
}

function sha256Hex(text: string): string {
  return createHash('sha256').update(text, 'utf8').digest('hex');
}

/* -------------------------------------------------------------------------- */
/* 请求归一化                                                                  */
/* -------------------------------------------------------------------------- */

function objectBody(raw: unknown): Record<string, unknown> {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new HttpError(400, 'invalid_body', '请求体必须为 JSON 对象');
  }
  return raw as Record<string, unknown>;
}

/** 宽容读取金额字符串："¥1,234.50" / " 47 " / 62 → number；空/非法 → null。 */
function readMoneyLoose(raw: unknown): number | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw === 'number') return Number.isFinite(raw) ? round2(raw) : null;
  if (typeof raw !== 'string') return null;
  const s = raw.replace(/[¥￥,，\s元]/g, '').trim();
  if (s === '' || !/^-?\d+(\.\d+)?$/.test(s)) return null;
  const n = Number(s);
  return Number.isFinite(n) ? round2(n) : null;
}

function readMoneyRequired(raw: unknown, field: string, opts: { allowZero?: boolean } = {}): number {
  const n = readMoneyLoose(raw);
  if (n === null) throw new HttpError(400, 'invalid_amount', `${field} 必须为数字（元）`);
  if (n < 0 || (!opts.allowZero && n <= 0)) {
    throw new HttpError(400, 'invalid_amount', `${field} 必须为${opts.allowZero ? '非负' : '正'}数（元）`);
  }
  if (n > MAX_RECEIPT_YUAN) throw new HttpError(400, 'invalid_amount', `${field} 超出上限（元）`);
  return n;
}

function readBoolLoose(raw: unknown, dflt: boolean): boolean {
  if (raw === undefined || raw === null) return dflt;
  if (typeof raw === 'boolean') return raw;
  if (typeof raw === 'number') return raw !== 0;
  if (typeof raw === 'string') {
    const s = raw.trim().toLowerCase();
    if (['false', '0', 'no', 'off', ''].includes(s)) return false;
    if (['true', '1', 'yes', 'on'].includes(s)) return true;
  }
  return Boolean(raw);
}

function readOptString(raw: unknown, maxLen: number): string | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== 'string') return null;
  const s = raw.trim();
  if (s === '') return null;
  return s.slice(0, maxLen);
}

function normalizeOccurredAt(raw: unknown): string {
  if (raw === undefined || raw === null || raw === '') return nowIso();
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 必须为 ISO 时间字符串');
  const s = raw.trim();
  let d: Date;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) d = new Date(`${s}T12:00:00+08:00`);
  else if (/^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(s)) d = new Date(`${s.replace(' ', 'T')}+08:00`);
  else d = new Date(s);
  if (Number.isNaN(d.getTime())) throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 不是有效时间');
  return d.toISOString();
}

export function parseSteps(raw: unknown): ReceiptStep[] | null {
  if (raw === undefined || raw === null) return null;
  if (!Array.isArray(raw)) throw new HttpError(400, 'invalid_steps', `steps 必须为数组，可选值：${RECEIPT_STEPS.join(' / ')}`);
  const out: ReceiptStep[] = [];
  for (const s of raw) {
    if (typeof s !== 'string' || !(RECEIPT_STEPS as readonly string[]).includes(s)) {
      throw new HttpError(400, 'invalid_steps', `steps 含非法步骤 ${JSON.stringify(s)}，可选值：${RECEIPT_STEPS.join(' / ')}`);
    }
    const step = s as ReceiptStep;
    if (!out.includes(step)) out.push(step);
  }
  return out.length > 0 ? out : null;
}

const CRITICAL_KEYS = [
  'merchant',
  'occurred_at',
  'paid_amount',
  'items',
  'subtotal',
  'discount',
  'matched_payment_event_id',
  'matched_shopping_ids',
  'receipt_url',
  'note',
  'category',
] as const;

function hasAnyBusinessField(body: Record<string, unknown>): boolean {
  return CRITICAL_KEYS.some((k) => body[k] !== undefined);
}

function normalizeItem(raw: unknown): NormalizedReceiptItem | null {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const it = raw as Record<string, unknown>;
  const name = readOptString(it.name ?? it.title, 120);
  if (!name) return null;
  let qty = '1';
  if (typeof it.qty === 'number' && Number.isFinite(it.qty) && it.qty > 0) qty = String(round2(it.qty));
  else if (typeof it.qty === 'string' && it.qty.trim() !== '') qty = it.qty.trim().slice(0, 30);
  const unit = readOptString(it.unit, 20);
  const unitPriceRaw = readMoneyLoose(it.unit_price);
  const unit_price = unitPriceRaw !== null && unitPriceRaw > 0 ? round2(unitPriceRaw) : null;
  const lineRaw = readMoneyLoose(it.line_total);
  const line_total = lineRaw !== null && lineRaw >= 0 ? round2(lineRaw) : null;
  const is_food = readBoolLoose(it.is_food, true);
  let estShelf: number | null = null;
  if (it.est_shelf_days !== undefined && it.est_shelf_days !== null && it.est_shelf_days !== '') {
    const n = typeof it.est_shelf_days === 'string' ? Number(it.est_shelf_days) : Number(it.est_shelf_days);
    if (Number.isFinite(n)) estShelf = Math.min(3650, Math.max(0, Math.round(n)));
  }
  const selected = readBoolLoose(it.selected, true);
  const save_pantry = readBoolLoose(it.save_pantry, is_food);
  const record_price = readBoolLoose(it.record_price, unit_price !== null || line_total !== null);
  const price_note = readOptString(it.price_note, 200);
  const discount_allocated = it.discount_allocated === true || it.discount_allocated === 'true' || it.discount_allocated === 1;
  const category = readOptString(it.category, 40);
  return {
    name,
    qty,
    unit,
    unit_price,
    line_total,
    is_food,
    est_shelf_days: estShelf,
    selected,
    save_pantry,
    record_price,
    price_note,
    discount_allocated,
    category,
  };
}

export function normalizeReceiptPayload(rawBody: unknown, receiptId: string): NormalizedReceipt {
  const body = objectBody(rawBody);
  const paid_amount = readMoneyRequired(body.paid_amount, 'paid_amount');
  let discount = 0;
  if (body.discount !== undefined && body.discount !== null && body.discount !== '') {
    discount = readMoneyRequired(body.discount, 'discount', { allowZero: true });
  }
  let subtotal: number | null = null;
  if (body.subtotal !== undefined && body.subtotal !== null && body.subtotal !== '') {
    subtotal = readMoneyRequired(body.subtotal, 'subtotal', { allowZero: true });
  }
  let items: NormalizedReceiptItem[] = [];
  if (body.items !== undefined && body.items !== null) {
    if (!Array.isArray(body.items)) throw new HttpError(400, 'invalid_items', 'items 必须为数组');
    if (body.items.length > MAX_RECEIPT_ITEMS) throw new HttpError(400, 'invalid_items', `items 最多 ${MAX_RECEIPT_ITEMS} 条`);
    items = body.items.map((x) => normalizeItem(x)).filter((x): x is NormalizedReceiptItem => x !== null);
  }
  let matched_shopping_ids: string[] = [];
  if (body.matched_shopping_ids !== undefined && body.matched_shopping_ids !== null) {
    if (!Array.isArray(body.matched_shopping_ids)) {
      throw new HttpError(400, 'invalid_body', 'matched_shopping_ids 必须为字符串数组');
    }
    const seen = new Set<string>();
    for (const x of body.matched_shopping_ids) {
      if (typeof x !== 'string') continue;
      const v = x.trim();
      if (v === '' || seen.has(v)) continue;
      seen.add(v);
      matched_shopping_ids.push(v);
      if (matched_shopping_ids.length >= 200) break;
    }
  }
  let matched_payment_event_id: string | null = null;
  if (body.matched_payment_event_id !== undefined && body.matched_payment_event_id !== null && body.matched_payment_event_id !== '') {
    if (typeof body.matched_payment_event_id !== 'string') {
      throw new HttpError(400, 'invalid_body', 'matched_payment_event_id 必须为字符串');
    }
    matched_payment_event_id = body.matched_payment_event_id.trim() || null;
  }
  const occurred_at = normalizeOccurredAt(body.occurred_at);
  const merchant = readOptString(body.merchant, 120);
  const receipt_url = readOptString(body.receipt_url, 1000);
  const note = readOptString(body.note, 500);
  const category = readOptString(body.category, 40);
  const steps = parseSteps(body.steps) ?? [...RECEIPT_STEPS];
  return {
    receipt_id: receiptId,
    merchant,
    occurred_at,
    occurred_date_bj: beijingYmd(occurred_at),
    subtotal,
    discount,
    paid_amount,
    items,
    matched_payment_event_id,
    matched_shopping_ids: matched_shopping_ids.slice().sort(),
    receipt_url,
    note,
    category,
    steps,
  };
}

function receiptHash(payload: NormalizedReceipt): string {
  const critical = {
    merchant: payload.merchant,
    occurred_at: payload.occurred_at,
    subtotal: payload.subtotal,
    discount: payload.discount,
    paid_amount_cents: Math.round(payload.paid_amount * 100),
    items: payload.items.map((it) => ({
      name: it.name,
      qty: it.qty,
      unit: it.unit,
      unit_price: it.unit_price,
      line_total: it.line_total,
      is_food: it.is_food,
      est_shelf_days: it.est_shelf_days,
      selected: it.selected,
      save_pantry: it.save_pantry,
      record_price: it.record_price,
      price_note: it.price_note,
      discount_allocated: it.discount_allocated,
      category: it.category,
    })),
    matched_payment_event_id: payload.matched_payment_event_id,
    matched_shopping_ids: payload.matched_shopping_ids,
    receipt_url: payload.receipt_url,
    note: payload.note,
    category: payload.category,
  };
  return sha256Hex(canonicalJson(critical));
}

/* -------------------------------------------------------------------------- */
/* 步骤结果小工具                                                              */
/* -------------------------------------------------------------------------- */

function skippedStep(reason: string): StepResult {
  return { ok: true, action: 'skipped', status: 'skipped', count: 0, ids: [], error: undefined, ...(reason ? {} : {}) };
}

function emptyAlias(step: ReceiptStep): StepResult {
  const base = skippedStep('not_requested');
  if (step === 'transaction') {
    return { ...base, created: false, linked: false, duplicate: false, id: null, transaction_id: null, payment_event_id: null } as TransactionStepResult;
  }
  if (step === 'shopping') {
    return { ...base, marked: 0, requested_ids: [], already_done_ids: [], missing_ids: [] } as ShoppingStepResult;
  }
  if (step === 'pantry') {
    return { ...base, added: 0, skipped_existing: 0 } as PantryStepResult;
  }
  return { ...base, recorded: 0 } as PricesStepResult;
}

/* -------------------------------------------------------------------------- */
/* 步骤 1：transaction —— 防重记账                                             */
/* -------------------------------------------------------------------------- */

type TxnRowLite = {
  id: string;
  amount: number;
  type: string;
  kind: string | null;
  note: string | null;
  occurred_at: string;
  confirm_status: string | null;
};

function getOwnExpenseTxn(db: Database.Database, ownerId: string, id: string): TxnRowLite | undefined {
  return db
    .prepare(
      `SELECT id, ROUND(amount, 2) AS amount, type, kind, note, occurred_at, confirm_status
         FROM transactions
        WHERE id = ? AND owner_id = ? AND deleted_at IS NULL AND type = 'expense'
          AND kind IN ('payment', 'auto_debit') AND confirm_status = 'confirmed'
        LIMIT 1`,
    )
    .get(id, ownerId) as TxnRowLite | undefined;
}

function receiptTag(p: NormalizedReceipt): string {
  return `【小票:${p.merchant ?? '未命名商户'} ${p.receipt_id}】`;
}

/** 给小票附件写进交易备注（按 receipt_id 幂等，不重复追加）。 */
function attachReceiptNote(db: Database.Database, ownerId: string, txnId: string, p: NormalizedReceipt): void {
  const row = db.prepare(`SELECT note FROM transactions WHERE id = ? AND owner_id = ?`).get(txnId, ownerId) as
    | { note: string | null }
    | undefined;
  if (!row) return;
  const note = row.note ?? '';
  if (note.includes(p.receipt_id)) return;
  const parts: string[] = [];
  if (note.trim() !== '') parts.push(note.trim());
  let tag = receiptTag(p);
  if (p.receipt_url && !note.includes(p.receipt_url)) tag += ` 附件:${p.receipt_url}`;
  parts.push(tag);
  db.prepare(`UPDATE transactions SET note = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(
    parts.join(' ').slice(0, 4000),
    nowIso(),
    txnId,
    ownerId,
  );
}

function txnResultFromExisting(
  txn: TxnRowLite,
  action: 'created' | 'linked',
  base: { reason: string; eventId?: string | null; duplicate: boolean; paymentEventResolved?: boolean },
): TransactionStepResult {
  const amount = round2(Number(txn.amount));
  return {
    ok: true,
    action,
    status: action,
    count: 1,
    ids: [txn.id],
    id: txn.id,
    transaction_id: txn.id,
    amount,
    paid_amount: amount,
    created: action === 'created',
    linked: action === 'linked',
    duplicate: base.duplicate,
    payment_event_id: base.eventId ?? null,
    linked_reason: base.reason,
    payment_event_resolved: base.paymentEventResolved ?? false,
  };
}

/** 找同成员、同额（分）、同一北京自然日、已确认的支出交易（排除小票流程外的转账/退款/红包）。 */
function findExistingMatchingTxn(
  db: Database.Database,
  ownerId: string,
  paidCents: number,
  dayBj: string,
  nearIso: string,
): TxnRowLite | undefined {
  const rows = db
    .prepare(
      `SELECT id, ROUND(amount, 2) AS amount, type, kind, note, occurred_at, confirm_status
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND type = 'expense'
          AND kind IN ('payment', 'auto_debit') AND confirm_status = 'confirmed'
          AND CAST(ROUND(ROUND(amount, 2) * 100) AS INTEGER) = ?
        ORDER BY occurred_at ASC, id ASC`,
    )
    .all(ownerId, paidCents) as TxnRowLite[];
  const candidates = rows.filter((r) => beijingDayOfIso(r.occurred_at) === dayBj);
  if (candidates.length === 0) return undefined;
  const near = new Date(nearIso).getTime();
  candidates.sort((a, b) => {
    const da = Math.abs(new Date(a.occurred_at).getTime() - near);
    const dbb = Math.abs(new Date(b.occurred_at).getTime() - near);
    const fa = Number.isFinite(da) ? da : Number.MAX_SAFE_INTEGER;
    const fb = Number.isFinite(dbb) ? dbb : Number.MAX_SAFE_INTEGER;
    return fa - fb || a.id.localeCompare(b.id);
  });
  return candidates[0];
}

/**
 * 显式 matched_payment_event_id 的前置校验（顶层 4xx，不泄露他人事件存在性）：
 *   - 不存在/已删/非本人 → 404 payment_event_not_found；
 *   - 已忽略 → 409 payment_event_ignored；
 *   - 类型非 payment/auto_debit 或方向 income/refund → 400 invalid_payment_event；
 *   - 事件金额（若已知）≠ 小票实付 → 400 payment_event_amount_mismatch；
 *   - 已 resolved 但无可用支出交易 → 409 payment_event_unavailable。
 */
function prevalidateMatchedEvent(db: Database.Database, ownerId: string, p: NormalizedReceipt): void {
  if (!p.matched_payment_event_id) return;
  if (!tableExists(db, 'payment_events')) throw new HttpError(404, 'payment_event_not_found', '支付事件不存在或无权访问');
  const event = findPaymentEvent(db, ownerId, p.matched_payment_event_id);
  if (event.status === 'ignored') throw new HttpError(409, 'payment_event_ignored', '该支付事件已被忽略，不能关联小票');
  if (event.kind !== 'payment' && event.kind !== 'auto_debit') {
    throw new HttpError(400, 'invalid_payment_event', '仅消费类支付事件（payment/auto_debit）可关联小票');
  }
  if (event.direction === 'income' || event.direction === 'refund') {
    throw new HttpError(400, 'invalid_payment_event', '收入方向的支付事件不能关联消费小票');
  }
  const paidCents = Math.round(p.paid_amount * 100);
  if (event.amount_cents !== null && event.amount_cents !== undefined && Number(event.amount_cents) !== paidCents) {
    throw new HttpError(400, 'payment_event_amount_mismatch', '匹配的支付事件金额与小票实付金额不一致');
  }
  if (event.status === 'resolved') {
    const linked = event.linked_txn_id ? getOwnExpenseTxn(db, ownerId, event.linked_txn_id) : undefined;
    if (!linked) throw new HttpError(409, 'payment_event_unavailable', '该支付事件已处理但没有可关联的支出交易');
    if (Math.round(Number(linked.amount) * 100) !== paidCents) {
      throw new HttpError(400, 'payment_event_amount_mismatch', '匹配的支付事件关联交易金额与小票实付金额不一致');
    }
  }
}

/**
 * 把支付事件关联到已有同额交易，或通过 payment-events 现有 resolvePaymentEvent 生成唯一一笔交易。
 * 返回 action='created'（本次由事件生成新交易）或 'linked'（复用已有交易，不新建）。
 */
function linkReceiptToPaymentEvent(
  db: Database.Database,
  ownerId: string,
  p: NormalizedReceipt,
  eventId: string,
  reasonPrefix: string,
): TransactionStepResult {
  const event = findPaymentEvent(db, ownerId, eventId);
  const paidCents = Math.round(p.paid_amount * 100);
  const ts = nowIso();

  if (event.status === 'resolved') {
    const linked = event.linked_txn_id ? getOwnExpenseTxn(db, ownerId, event.linked_txn_id) : undefined;
    if (!linked) throw new HttpError(409, 'payment_event_unavailable', '该支付事件已处理但没有可关联的支出交易');
    attachReceiptNote(db, ownerId, linked.id, p);
    return txnResultFromExisting(linked, 'linked', {
      reason: `${reasonPrefix}_resolved_event`,
      eventId,
      duplicate: true,
      paymentEventResolved: true,
    });
  }
  if (event.status === 'ignored') {
    throw new HttpError(409, 'payment_event_ignored', '该支付事件已被忽略，不能关联小票');
  }
  if (event.amount_cents !== null && event.amount_cents !== undefined && Number(event.amount_cents) !== paidCents) {
    throw new HttpError(400, 'payment_event_amount_mismatch', '匹配的支付事件金额与小票实付金额不一致');
  }

  // 已有同额同已确认支出交易 → 只关联事件与备注，不新建交易
  const existing = findExistingMatchingTxn(db, ownerId, paidCents, p.occurred_date_bj, p.occurred_at);
  if (existing) {
    db.prepare(
      `UPDATE payment_events
          SET status = 'resolved', resolved_at = ?, linked_txn_id = ?, amount_cents = ?, needs_amount = 0,
              updated_at = ?, change_seq = change_seq + 1
        WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
    ).run(ts, existing.id, paidCents, ts, eventId, ownerId);
    attachReceiptNote(db, ownerId, existing.id, p);
    return txnResultFromExisting(existing, 'linked', {
      reason: `${reasonPrefix}_existing_txn`,
      eventId,
      duplicate: true,
      paymentEventResolved: true,
    });
  }

  // 否则走 payment-events 现有 resolve 逻辑：生成唯一 1 笔交易（dedup_hash = pe-txn:<eventId>）并置 resolved
  const resolved = resolvePaymentEvent(db, { id: ownerId }, eventId, { amount_cents: paidCents });
  const txn = resolved.transaction;
  if (!txn || txn.type !== 'expense') {
    throw new HttpError(409, 'payment_event_unavailable', '该支付事件未能生成支出交易');
  }
  // 补上小票信息：商户作为交易对手（若原为空）、备注附小票标记与附件
  db.prepare(
    `UPDATE transactions
        SET counterparty = COALESCE(NULLIF(TRIM(counterparty), ''), ?),
            occurred_at = CASE WHEN ? THEN occurred_at ELSE occurred_at END
      WHERE id = ? AND owner_id = ?`,
  ).run(p.merchant, p.occurred_at, txn.id, ownerId);
  attachReceiptNote(db, ownerId, txn.id, p);
  const fresh = getOwnExpenseTxn(db, ownerId, txn.id);
  if (!fresh) throw new HttpError(409, 'payment_event_unavailable', '该支付事件生成的交易不可用');
  return txnResultFromExisting(fresh, 'created', {
    reason: `${reasonPrefix}_resolved_to_txn`,
    eventId,
    duplicate: false,
    paymentEventResolved: true,
  });
}

function runTransactionStep(db: Database.Database, ownerId: string, p: NormalizedReceipt): TransactionStepResult {
  const paidCents = Math.round(p.paid_amount * 100);
  const ts = nowIso();

  // 1) 显式 matched_payment_event_id：只关联/补备注，绝不重复创建交易
  if (p.matched_payment_event_id) {
    return linkReceiptToPaymentEvent(db, ownerId, p, p.matched_payment_event_id, 'matched_event');
  }

  // 2) 未显式指定：自动匹配同成员、同额、同一北京自然日、待处理的支付事件
  if (tableExists(db, 'payment_events')) {
    const events = db
      .prepare(
        `SELECT id, amount_cents, direction, occurred_at
           FROM payment_events
          WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('pending', 'recorded')
            AND kind IN ('payment', 'auto_debit')
          ORDER BY occurred_at ASC, id ASC`,
      )
      .all(ownerId) as Array<{ id: string; amount_cents: number | null; direction: string | null; occurred_at: string }>;
    const eventHit = events.find((e) => {
      if (e.amount_cents === null || e.amount_cents === undefined) return false;
      if (Number(e.amount_cents) !== paidCents) return false;
      if (e.direction === 'income' || e.direction === 'refund') return false;
      return beijingDayOfIso(e.occurred_at) === p.occurred_date_bj;
    });
    if (eventHit) {
      return linkReceiptToPaymentEvent(db, ownerId, p, eventHit.id, 'auto_event');
    }
  }

  // 3) 已有同额同日的已确认支出交易（无待处理事件）→ 只关联备注/附件
  const existingTxn = findExistingMatchingTxn(db, ownerId, paidCents, p.occurred_date_bj, p.occurred_at);
  if (existingTxn) {
    attachReceiptNote(db, ownerId, existingTxn.id, p);
    return txnResultFromExisting(existingTxn, 'linked', {
      reason: 'existing_txn',
      eventId: null,
      duplicate: true,
    });
  }

  // 4) 新建 1 笔支出交易
  const id = randomUUID();
  const noteParts: string[] = [];
  const tag = receiptTag(p);
  noteParts.push(p.note ? `${tag} ${p.note}` : tag);
  if (p.receipt_url) noteParts.push(`附件:${p.receipt_url}`);
  if (p.subtotal !== null || p.discount > 0) {
    const sub = p.subtotal !== null ? p.subtotal : round2(p.paid_amount + p.discount);
    noteParts.push(`小计 ¥${sub.toFixed(2)}${p.discount > 0 ? ` 优惠 ¥${p.discount.toFixed(2)}` : ''} 实付 ¥${p.paid_amount.toFixed(2)}`);
  }
  const note = noteParts.join(' ').slice(0, 4000);
  const dedup = `receipt-txn:${p.receipt_id}`;
  const info = db
    .prepare(
      `INSERT OR IGNORE INTO transactions
         (id, owner_id, amount, type, category, source, dedup_hash, confirm_status, note, kind, counterparty, occurred_at, created_at, updated_at)
       VALUES (?, ?, ?, 'expense', ?, 'manual', ?, 'confirmed', ?, 'payment', ?, ?, ?, ?)`,
    )
    .run(id, ownerId, p.paid_amount, p.category ?? '其他', dedup, note, p.merchant, p.occurred_at, ts, ts);
  let finalId: string = id;
  if (info.changes === 0) {
    const hit = db.prepare(`SELECT id FROM transactions WHERE dedup_hash = ? AND owner_id = ? LIMIT 1`).get(dedup, ownerId) as
      | { id: string }
      | undefined;
    if (!hit) throw new Error('小票交易写入失败');
    finalId = hit.id;
  }
  const fresh = getOwnExpenseTxn(db, ownerId, finalId);
  if (!fresh) throw new Error('小票交易写入后不可读');
  return txnResultFromExisting(fresh, info.changes > 0 ? 'created' : 'linked', {
    reason: info.changes > 0 ? 'created_txn' : 'existing_receipt_txn',
    eventId: null,
    duplicate: info.changes === 0,
  });
}

/* -------------------------------------------------------------------------- */
/* 步骤 2：shopping —— 消购物清单                                              */
/* -------------------------------------------------------------------------- */

function runShoppingStep(db: Database.Database, ownerId: string, p: NormalizedReceipt): ShoppingStepResult {
  const requested = p.matched_shopping_ids;
  if (requested.length === 0) {
    return {
      ok: true,
      action: 'skipped',
      status: 'skipped',
      count: 0,
      ids: [],
      marked: 0,
      requested_ids: [],
      already_done_ids: [],
      missing_ids: [],
    };
  }
  if (!tableExists(db, 'shopping_items')) {
    throw new Error('shopping_items 表不存在');
  }
  const ts = nowIso();
  const updated: string[] = [];
  const already: string[] = [];
  const missing: string[] = [];
  const sel = db.prepare(`SELECT id, is_done FROM shopping_items WHERE id = ? AND deleted_at IS NULL`);
  const upd = db.prepare(
    `UPDATE shopping_items
        SET is_done = 1, claimed_by = COALESCE(claimed_by, ?), updated_at = ?
      WHERE id = ? AND deleted_at IS NULL AND is_done = 0`,
  );
  const touch = db.prepare(`UPDATE shopping_items SET updated_at = ? WHERE id = ?`);
  for (const id of requested) {
    const row = sel.get(id) as { id: string; is_done: number } | undefined;
    if (!row) {
      missing.push(id);
      continue;
    }
    if (row.is_done === 1) {
      already.push(id);
      continue;
    }
    const info = upd.run(ownerId, ts, id);
    if (info.changes > 0) updated.push(id);
    else already.push(id);
  }
  void touch;
  const action: ReceiptStepAction = updated.length > 0 ? 'linked' : 'skipped';
  return {
    ok: true,
    action,
    status: action,
    count: updated.length,
    ids: updated,
    marked: updated.length,
    requested_ids: requested,
    already_done_ids: already,
    missing_ids: missing,
  };
}

/* -------------------------------------------------------------------------- */
/* 步骤 3：pantry —— 入冰箱库存                                                */
/* -------------------------------------------------------------------------- */

function runPantryStep(db: Database.Database, ownerId: string, p: NormalizedReceipt): PantryStepResult {
  const eligible = p.items.filter((it) => it.selected && it.save_pantry && it.name.trim() !== '');
  if (eligible.length === 0) {
    return {
      ok: true,
      action: 'skipped',
      status: 'skipped',
      count: 0,
      ids: [],
      added: 0,
      skipped_existing: 0,
      skipped_not_selected: p.items.length,
    };
  }
  if (!tableExists(db, 'pantry_items')) throw new Error('pantry_items 表不存在');
  const ts = nowIso();
  const exists = db.prepare(
    `SELECT id FROM pantry_items WHERE owner_id = ? AND deleted_at IS NULL AND name = ? AND note = ? LIMIT 1`,
  );
  const ins = db.prepare(
    `INSERT INTO pantry_items (id, owner_id, name, qty, category, expiry_date, note, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  const ids: string[] = [];
  let skippedExisting = 0;
  const marker = `小票:${p.receipt_id}`;
  for (const it of eligible) {
    const days = it.est_shelf_days === null ? DEFAULT_SHELF_DAYS : Math.min(3650, Math.max(0, it.est_shelf_days));
    const expiry = addDaysYmd(p.occurred_date_bj, days);
    if (exists.get(ownerId, it.name, marker)) {
      skippedExisting += 1;
      continue;
    }
    const id = randomUUID();
    ins.run(id, ownerId, it.name, it.qty, it.category, expiry, marker, ts, ts);
    ids.push(id);
  }
  const action: ReceiptStepAction = ids.length > 0 ? 'created' : 'skipped';
  return {
    ok: true,
    action,
    status: action,
    count: ids.length,
    ids,
    added: ids.length,
    skipped_existing: skippedExisting,
  };
}

/* -------------------------------------------------------------------------- */
/* 步骤 4：prices —— 记商品价格                                                */
/* -------------------------------------------------------------------------- */

function runPricesStep(db: Database.Database, ownerId: string, p: NormalizedReceipt, txnId: string | null): PricesStepResult {
  // 每次执行都确保表存在（被删/权限问题会在此抛出 → 该步 failed，可单步重试）
  ensurePriceRecordsTable(db);
  const ts = nowIso();
  type Row = { key: string; name: string; price: number; unit: string | null; qty: string; note: string | null };
  const rows: Row[] = [];
  let skippedNoPrice = 0;
  p.items.forEach((it, idx) => {
    if (!it.selected || !it.record_price) return;
    let price: number | null = it.unit_price !== null && it.unit_price > 0 ? round2(it.unit_price) : null;
    if (price === null) {
      const qtyNum = Number(String(it.qty).replace(/[xX×*]/g, '').trim());
      if (it.line_total !== null && it.line_total > 0) {
        price = qtyNum > 0 ? round2(it.line_total / qtyNum) : round2(it.line_total);
      }
    }
    if (price === null || price <= 0) {
      skippedNoPrice += 1;
      return;
    }
    const wholeDiscountUnallocated = p.discount > 0 && it.discount_allocated !== true;
    const note = wholeDiscountUnallocated ? RECEIPT_DISCOUNT_PRICE_NOTE : it.price_note;
    rows.push({ key: String(idx), name: it.name, price, unit: it.unit, qty: it.qty, note });
  });
  if (rows.length === 0) {
    return {
      ok: true,
      action: 'skipped',
      status: 'skipped',
      count: 0,
      ids: [],
      recorded: 0,
      skipped_no_price: skippedNoPrice,
    };
  }
  const exists = db.prepare(
    `SELECT id FROM price_records WHERE receipt_id = ? AND receipt_item_key = ? AND owner_id = ? AND deleted_at IS NULL LIMIT 1`,
  );
  const ins = db.prepare(
    `INSERT INTO price_records
       (id, owner_id, item_name, price, unit, qty, store, recorded_at, price_note, source, receipt_id, receipt_item_key, txn_id, created_at, updated_at, deleted_at, change_seq)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 0)`,
  );
  const ids: string[] = [];
  let skippedExisting = 0;
  for (const r of rows) {
    if (exists.get(p.receipt_id, r.key, ownerId)) {
      skippedExisting += 1;
      continue;
    }
    const id = randomUUID();
    ins.run(
      id,
      ownerId,
      r.name,
      r.price,
      r.unit,
      r.qty,
      p.merchant,
      p.occurred_at,
      r.note,
      RECEIPT_PRICE_SOURCE,
      p.receipt_id,
      r.key,
      txnId,
      ts,
      ts,
    );
    ids.push(id);
  }
  const action: ReceiptStepAction = ids.length > 0 ? 'created' : 'skipped';
  return {
    ok: true,
    action,
    status: action,
    count: ids.length,
    ids,
    recorded: ids.length,
    skipped_no_price: skippedNoPrice + skippedExisting,
  };
}

/* -------------------------------------------------------------------------- */
/* 主流程：commitReceipt                                                      */
/* -------------------------------------------------------------------------- */

type ReceiptCommitRow = {
  receipt_id: string;
  owner_id: string;
  payload_json: string;
  payload_hash: string;
  result_json: string;
  created_at: string;
  updated_at: string;
};

function readStored(row: ReceiptCommitRow): { payload: NormalizedReceipt; result: StoredReceiptResult } {
  let payload: NormalizedReceipt;
  let result: StoredReceiptResult;
  try {
    payload = JSON.parse(row.payload_json) as NormalizedReceipt;
    result = JSON.parse(row.result_json) as StoredReceiptResult;
  } catch {
    throw new Error('receipt_commits 中的历史记录损坏');
  }
  if (!result.steps || typeof result.steps !== 'object') result.steps = {};
  return { payload, result };
}

function saveStoredResult(db: Database.Database, row: ReceiptCommitRow, result: StoredReceiptResult): void {
  const ts = nowIso();
  result.updated_at = ts;
  db.prepare(`UPDATE receipt_commits SET result_json = ?, updated_at = ? WHERE receipt_id = ? AND owner_id = ?`).run(
    JSON.stringify(result),
    ts,
    row.receipt_id,
    row.owner_id,
  );
}

/**
 * 小票一拍四联提交（幂等）。
 * 抛出的顶层错误：400 invalid_body/invalid_receipt_id/invalid_amount/invalid_items/invalid_steps/invalid_occurred_at/
 *   invalid_payment_event/payment_event_amount_mismatch；404 payment_event_not_found；
 *   409 receipt_conflict / payment_event_ignored / payment_event_unavailable。
 * 步骤内部错误（不会抛出，写入分步回执）：transaction/shopping/pantry/prices 的 ok=false。
 */
export function commitReceipt(db: Database.Database, ownerId: string, rawBody: unknown): ReceiptCommitResult {
  const body = objectBody(rawBody);
  if (typeof body.receipt_id !== 'string' || body.receipt_id.trim() === '') {
    throw new HttpError(400, 'invalid_receipt_id', 'receipt_id 必填（字符串，幂等键）');
  }
  const receiptId = body.receipt_id.trim();
  if (receiptId.length > 200) throw new HttpError(400, 'invalid_receipt_id', 'receipt_id 过长（最多 200 字符）');
  const rawSteps = parseSteps(body.steps);

  ensureReceiptCommitsTable(db);
  try {
    ensurePriceRecordsTable(db);
  } catch {
    /* 交给 prices 步骤报错 */
  }

  let row = db.prepare(`SELECT * FROM receipt_commits WHERE receipt_id = ?`).get(receiptId) as ReceiptCommitRow | undefined;
  let payload: NormalizedReceipt;
  let stored: StoredReceiptResult;
  let hash: string;

  if (row) {
    if (row.owner_id !== ownerId) {
      throw new HttpError(409, 'receipt_conflict', '该小票凭证 receipt_id 已被其他成员占用');
    }
    const parsed = readStored(row);
    if (hasAnyBusinessField(body)) {
      const incoming = normalizeReceiptPayload(body, receiptId);
      const incomingHash = receiptHash(incoming);
      if (incomingHash !== row.payload_hash) {
        throw new HttpError(409, 'receipt_conflict', '同一 receipt_id 的小票关键内容与首次提交不一致');
      }
      payload = parsed.payload;
      hash = row.payload_hash;
    } else {
      payload = parsed.payload;
      hash = row.payload_hash;
    }
    stored = parsed.result;
  } else {
    if (!hasAnyBusinessField(body) || body.paid_amount === undefined || body.paid_amount === null || body.paid_amount === '') {
      throw new HttpError(400, 'invalid_amount', '首次提交必须包含 paid_amount（实付金额，元）');
    }
    payload = normalizeReceiptPayload(body, receiptId);
    hash = receiptHash(payload);
    prevalidateMatchedEvent(db, ownerId, payload);
    const ts = nowIso();
    stored = { receipt_id: receiptId, steps: {}, created_at: ts, updated_at: ts };
    db.prepare(
      `INSERT INTO receipt_commits (receipt_id, owner_id, payload_json, payload_hash, result_json, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(receipt_id) DO NOTHING`,
    ).run(receiptId, ownerId, JSON.stringify(payload), hash, JSON.stringify(stored), ts, ts);
    row = db.prepare(`SELECT * FROM receipt_commits WHERE receipt_id = ?`).get(receiptId) as ReceiptCommitRow;
    if (row.owner_id !== ownerId) {
      throw new HttpError(409, 'receipt_conflict', '该小票凭证 receipt_id 已被其他成员占用');
    }
    if (row.payload_hash !== hash) {
      throw new HttpError(409, 'receipt_conflict', '同一 receipt_id 的小票关键内容与首次提交不一致');
    }
    stored = readStored(row).result;
  }

  // 已有记录但本次带了 matched_payment_event_id：也要校验（幂等缓存命中时仍保持一致的错误语义）
  if (hasAnyBusinessField(body)) prevalidateMatchedEvent(db, ownerId, payload);
  void hash;

  const requested: ReceiptStep[] = rawSteps ?? [...RECEIPT_STEPS];
  const executed: ReceiptStep[] = [];
  const warnings: string[] = [];
  if (payload.subtotal !== null) {
    const itemsSum = round2(payload.items.reduce((s, it) => s + (it.line_total ?? 0), 0));
    if (Math.abs(round2(payload.subtotal - payload.discount) - payload.paid_amount) > 0.005) {
      warnings.push('subtotal - discount 与 paid_amount 不一致（已按 paid_amount 入账）');
    }
    if (itemsSum > 0 && Math.abs(itemsSum - payload.subtotal) > 0.005) {
      warnings.push('items.line_total 合计与 subtotal 不一致');
    }
  }

  for (const step of RECEIPT_STEPS) {
    if (!requested.includes(step)) continue;
    const prev = stored.steps[step];
    if (prev && prev.ok === true) continue; // 已完成步骤不重复执行
    executed.push(step);
    try {
      const stepResult = db.transaction((): StepResult => {
        let r: StepResult;
        if (step === 'transaction') {
          r = runTransactionStep(db, ownerId, payload);
        } else if (step === 'shopping') {
          r = runShoppingStep(db, ownerId, payload);
        } else if (step === 'pantry') {
          r = runPantryStep(db, ownerId, payload);
        } else {
          const txPrev = stored.steps.transaction as TransactionStepResult | undefined;
          const txnId = txPrev && txPrev.ok && typeof txPrev.id === 'string' ? txPrev.id : null;
          r = runPricesStep(db, ownerId, payload, txnId);
        }
        stored.steps[step] = r;
        saveStoredResult(db, row as ReceiptCommitRow, stored);
        return r;
      })();
      void stepResult;
    } catch (err) {
      const code = err instanceof HttpError ? err.code : 'step_failed';
      const message = err instanceof Error ? err.message : String(err);
      const failed: StepResult = {
        ok: false,
        action: 'failed',
        status: 'failed',
        count: 0,
        ids: [],
        error: { code, message },
        ...(step === 'transaction' ? { created: false, linked: false, duplicate: false, id: null, transaction_id: null, payment_event_id: null } : {}),
        ...(step === 'shopping' ? { marked: 0, requested_ids: payload.matched_shopping_ids, missing_ids: [] } : {}),
        ...(step === 'pantry' ? { added: 0 } : {}),
        ...(step === 'prices' ? { recorded: 0 } : {}),
      };
      stored.steps[step] = failed;
      saveStoredResult(db, row as ReceiptCommitRow, stored);
    }
  }

  const finalStep = (step: ReceiptStep): StepResult => {
    const s = stored.steps[step];
    if (!s) return emptyAlias(step);
    if (s.ok === false) {
      return {
        ...s,
        ...(step === 'transaction' ? { created: false, linked: false, duplicate: false, id: null } : {}),
      };
    }
    return s;
  };

  const transaction = finalStep('transaction') as TransactionStepResult;
  const shopping = finalStep('shopping') as ShoppingStepResult;
  const pantry = finalStep('pantry') as PantryStepResult;
  const prices = finalStep('prices') as PricesStepResult;
  if (transaction.ok && !requested.includes('transaction') && !stored.steps.transaction) {
    // 未被请求且从未执行：回执中不携带金额，避免客户端误以为已入账
    delete transaction.amount;
    delete transaction.paid_amount;
  }

  const completed_steps = RECEIPT_STEPS.filter((s) => stored.steps[s]?.ok === true);
  const pending_steps = RECEIPT_STEPS.filter((s) => stored.steps[s]?.ok !== true);

  return {
    receipt_id: receiptId,
    ok: pending_steps.length === 0,
    status: pending_steps.length === 0 ? 'completed' : 'partial',
    requested_steps: requested,
    completed_steps,
    pending_steps,
    idempotent: executed.length === 0,
    transaction,
    shopping,
    pantry,
    prices,
    steps: { transaction, shopping, pantry, prices },
    payload_hash: row.payload_hash,
    created_at: stored.created_at,
    updated_at: stored.updated_at,
    warnings,
  };
}

/** 读取已存的小票提交回执（轻量查询；不存在/非本人 → 404）。 */
export function getReceiptCommit(db: Database.Database, ownerId: string, rawReceiptId: unknown): ReceiptCommitResult | { receipt_id: string; exists: false } {
  if (typeof rawReceiptId !== 'string' || rawReceiptId.trim() === '') {
    throw new HttpError(400, 'invalid_receipt_id', 'receipt_id 无效');
  }
  const receiptId = rawReceiptId.trim();
  if (!tableExists(db, 'receipt_commits')) throw new HttpError(404, 'receipt_not_found', '小票提交记录不存在');
  const row = db.prepare(`SELECT * FROM receipt_commits WHERE receipt_id = ? AND owner_id = ? LIMIT 1`).get(receiptId, ownerId) as
    | ReceiptCommitRow
    | undefined;
  if (!row) throw new HttpError(404, 'receipt_not_found', '小票提交记录不存在');
  const { result: stored } = readStored(row);
  const finalStep = (step: ReceiptStep): StepResult => stored.steps[step] ?? emptyAlias(step);
  const transaction = finalStep('transaction') as TransactionStepResult;
  const shopping = finalStep('shopping') as ShoppingStepResult;
  const pantry = finalStep('pantry') as PantryStepResult;
  const prices = finalStep('prices') as PricesStepResult;
  const completed_steps = RECEIPT_STEPS.filter((s) => stored.steps[s]?.ok === true);
  const pending_steps = RECEIPT_STEPS.filter((s) => stored.steps[s]?.ok !== true);
  return {
    receipt_id: receiptId,
    ok: pending_steps.length === 0,
    status: pending_steps.length === 0 ? 'completed' : 'partial',
    requested_steps: [...RECEIPT_STEPS],
    completed_steps,
    pending_steps,
    idempotent: true,
    transaction,
    shopping,
    pantry,
    prices,
    steps: { transaction, shopping, pantry, prices },
    payload_hash: row.payload_hash,
    created_at: stored.created_at,
    updated_at: stored.updated_at,
    warnings: [],
  };
}
