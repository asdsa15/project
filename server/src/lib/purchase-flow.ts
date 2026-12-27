/**
 * LifeOS 2.6.0 B-batch · 小票 + 购物计划 → 实际购买 的端到端服务层。
 *
 * 设计要点：
 *  - API 边界一律使用「整数分」的 *_cents 字段；只在调用既有 commitReceipt 前一次性换算成元。
 *  - 真正写账/购物/冰箱/价格仍由 modules/v19/receipt-commit.ts 的 commitReceipt 完成，这里不新建平行写路径。
 *  - 本模块只维护 purchase_* 流程表与补偿日志（purchase_mutations），在 commitReceipt 前后做：
 *      幂等校验、金额校验（subtotal - discount + surcharge == paid）、重复同额交易隔离、
 *      购物计划匹配（bought/remaining/substitute/extra）、分步回执、撤销补偿。
 *  - 「同一 receipt_id」在本模块与 receipt_commits 中全局唯一；步骤回执落在 purchase_receipt_steps。
 *  - 撤销只补偿本 receipt/run 自己写下的变更（补偿日志里记录 before/after 快照），
 *      不删除先前已存在的关联交易；记录在提交后被改动时返回 409 undo_conflict。
 */
import { createHash, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { z } from 'zod';
import { HttpError } from './sync.js';
import { ensureInboxTables } from './ai-inbox.js';
import {
  associateVoucher,
  associationFailure,
  type AssociationChoice,
  type AssociationResult,
  type AssociationVoucher,
} from './receipt-association.js';
import {
  RECEIPT_STEPS,
  commitReceipt,
  ensureV19FinanceTables,
  type ReceiptCommitResult,
  type ReceiptStep,
  type StepResult,
} from '../modules/v19/receipt-commit.js';

/* -------------------------------------------------------------------------- */
/* 常量与基础工具                                                              */
/* -------------------------------------------------------------------------- */

const BJ_OFFSET_MS = 8 * 3600 * 1000;
const MAX_CENTS = 10_000_000_000; // 1 亿元，防御异常大数
const MAX_ITEMS = 200;
const DEFAULT_SHELF_DAYS = 3;

export type PurchaseMember = { id: string; name?: string; role?: string };

function nowIso(): string {
  return new Date().toISOString();
}

function sha256(text: string): string {
  return createHash('sha256').update(text).digest('hex');
}

function beijingDayOfIso(iso: string): string {
  const t = new Date(iso).getTime();
  if (Number.isFinite(t)) return new Date(t + BJ_OFFSET_MS).toISOString().slice(0, 10);
  const m = /^(\d{4}-\d{2}-\d{2})/.exec(iso);
  return m && m[1] ? m[1] : '';
}

function roundQty(n: number): number {
  if (!Number.isFinite(n)) return 0;
  return Math.round((n + Number.EPSILON) * 1000) / 1000;
}

function formatQtyNumber(n: number): string {
  const v = roundQty(n);
  return Number.isInteger(v) ? String(v) : String(v);
}

/** 从自由文本数量（"2盒" / "500g" / "1.5"）里只取「数量」前缀，绝不涉及金额解析。 */
export function parseQtyNumber(raw: unknown, fallback = 1): number {
  if (typeof raw === 'number') return Number.isFinite(raw) && raw > 0 ? roundQty(raw) : fallback;
  if (typeof raw === 'string') {
    const m = /^\s*(\d+(?:\.\d+)?)/.exec(raw);
    if (m && m[1]) {
      const v = Number(m[1]);
      if (Number.isFinite(v) && v > 0) return roundQty(v);
    }
  }
  return fallback;
}

function parseLineQty(raw: unknown, label: string): number {
  if (typeof raw === 'number') {
    if (Number.isFinite(raw) && raw > 0) return roundQty(raw);
  } else if (typeof raw === 'string') {
    const m = /^\s*(\d+(?:\.\d+)?)/.exec(raw);
    if (m && m[1]) {
      const v = Number(m[1]);
      if (Number.isFinite(v) && v > 0) return roundQty(v);
    }
  }
  throw new HttpError(400, 'invalid_qty', `${label} 的数量必须为正数（可带单位，如 "2盒"）`);
}

function qtyWithSuffix(remaining: number, originalQtyText: unknown): string {
  const text = typeof originalQtyText === 'string' ? originalQtyText : '';
  const m = /^\s*\d+(?:\.\d+)?\s*(.*)$/.exec(text);
  const suffix = m && m[1] ? m[1].trim() : '';
  return `${formatQtyNumber(remaining)}${suffix}`;
}

function stableStringify(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map((v) => stableStringify(v)).join(',')}]`;
  if (value !== null && typeof value === 'object') {
    const obj = value as Record<string, unknown>;
    return `{${Object.keys(obj)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${stableStringify(obj[k])}`)
      .join(',')}}`;
  }
  return JSON.stringify(value ?? null);
}

/* -------------------------------------------------------------------------- */
/* 表结构（幂等；可在路由注册或测试里直接调用）                                  */
/* -------------------------------------------------------------------------- */

export const PURCHASE_FLOW_DDL = `
CREATE TABLE IF NOT EXISTS purchase_receipts (
  receipt_id            TEXT PRIMARY KEY,
  owner_id              TEXT NOT NULL,
  status                TEXT NOT NULL DEFAULT 'draft',
  version               INTEGER NOT NULL DEFAULT 1,
  payload_json          TEXT NOT NULL,
  payload_hash          TEXT NOT NULL,
  paid_cents            INTEGER NOT NULL,
  subtotal_cents        INTEGER,
  discount_cents        INTEGER NOT NULL DEFAULT 0,
  surcharge_cents       INTEGER NOT NULL DEFAULT 0,
  merchant              TEXT,
  occurred_at           TEXT NOT NULL,
  occurred_date_bj      TEXT NOT NULL,
  run_id                TEXT,
  txn_id                TEXT,
  ai_batch_id           TEXT,
  validation_json       TEXT,
  commit_result_json    TEXT,
  last_undo_from_version INTEGER,
  last_undo_result_json TEXT,
  created_at            TEXT NOT NULL,
  updated_at            TEXT NOT NULL,
  committed_at          TEXT,
  undone_at             TEXT
);
CREATE INDEX IF NOT EXISTS ix_purchase_receipts_owner ON purchase_receipts(owner_id, created_at DESC);
CREATE INDEX IF NOT EXISTS ix_purchase_receipts_txn ON purchase_receipts(txn_id);

CREATE TABLE IF NOT EXISTS purchase_receipt_steps (
  receipt_id    TEXT NOT NULL,
  step          TEXT NOT NULL,
  status        TEXT NOT NULL DEFAULT 'pending',
  request_hash  TEXT,
  result_json   TEXT,
  error_json    TEXT,
  attempts      INTEGER NOT NULL DEFAULT 0,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  PRIMARY KEY (receipt_id, step)
);

CREATE TABLE IF NOT EXISTS purchase_mutations (
  id            TEXT PRIMARY KEY,
  owner_id      TEXT NOT NULL,
  receipt_id    TEXT,
  run_id        TEXT,
  step          TEXT NOT NULL,
  target_table  TEXT NOT NULL,
  target_id     TEXT NOT NULL,
  action        TEXT NOT NULL,
  before_json   TEXT,
  after_json    TEXT NOT NULL,
  undone        INTEGER NOT NULL DEFAULT 0,
  undone_at     TEXT,
  created_at    TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_purchase_mutations_receipt ON purchase_mutations(receipt_id, step, undone);
CREATE INDEX IF NOT EXISTS ix_purchase_mutations_run ON purchase_mutations(run_id, undone);

CREATE TABLE IF NOT EXISTS purchase_receipt_ai_links (
  receipt_id         TEXT NOT NULL,
  owner_id           TEXT NOT NULL,
  batch_id           TEXT NOT NULL,
  sub_item_ids_json  TEXT NOT NULL,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  PRIMARY KEY (receipt_id, batch_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_purchase_receipt_ai_batch ON purchase_receipt_ai_links(batch_id);

CREATE TABLE IF NOT EXISTS purchase_runs (
  id                 TEXT PRIMARY KEY,
  owner_id           TEXT NOT NULL,
  title              TEXT NOT NULL,
  status             TEXT NOT NULL DEFAULT 'open',
  version            INTEGER NOT NULL DEFAULT 1,
  instance_id        TEXT,
  receipt_id         TEXT,
  match_payload_hash TEXT,
  last_match_json    TEXT,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  matched_at         TEXT,
  undone_at          TEXT
);
CREATE INDEX IF NOT EXISTS ix_purchase_runs_owner ON purchase_runs(owner_id, created_at DESC);

CREATE TABLE IF NOT EXISTS purchase_run_items (
  id               TEXT PRIMARY KEY,
  run_id           TEXT NOT NULL,
  owner_id         TEXT NOT NULL,
  kind             TEXT NOT NULL DEFAULT 'planned',
  shopping_item_id TEXT,
  title            TEXT NOT NULL,
  qty_text         TEXT,
  unit             TEXT,
  planned_qty      REAL NOT NULL DEFAULT 0,
  purchased_qty    REAL NOT NULL DEFAULT 0,
  substitute_qty   REAL NOT NULL DEFAULT 0,
  remaining_qty    REAL NOT NULL DEFAULT 0,
  status           TEXT NOT NULL DEFAULT 'planned',
  claim_released   INTEGER NOT NULL DEFAULT 0,
  claimed_by       TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_purchase_run_items_run ON purchase_run_items(run_id, kind);

-- 家庭视图的显式共享授权：默认私有；只有 owner 显式授予且仍有效的授权才能被其他成员读取摘要。
-- 每次读取都会重新核对查看者/被共享者是否仍为当前实例的活跃成员、授权是否被撤销或过期。
CREATE TABLE IF NOT EXISTS purchase_run_shares (
  id          TEXT PRIMARY KEY,
  run_id      TEXT NOT NULL,
  owner_id    TEXT NOT NULL,
  scope       TEXT NOT NULL,             -- 'family'（当前实例全家） | 'member'（指定成员）
  viewer_id   TEXT,                      -- family 为 NULL；member 为被授权成员 id
  grant_key   TEXT NOT NULL,             -- 'family' | 'member:<viewer_id>'（唯一键，撤销后重新授予复用同一行）
  instance_id TEXT NOT NULL,
  status      TEXT NOT NULL DEFAULT 'active',  -- 'active' | 'revoked'
  granted_by  TEXT NOT NULL,
  granted_at  TEXT NOT NULL,
  expires_at  TEXT,
  revoked_at  TEXT,
  revoked_by  TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_purchase_run_shares_grant ON purchase_run_shares(run_id, grant_key);
CREATE INDEX IF NOT EXISTS ix_purchase_run_shares_viewer ON purchase_run_shares(viewer_id, status);
`;

function ensureColumn(db: Database.Database, table: string, column: string, ddl: string): void {
  const cols = (db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>).map((c) => c.name);
  if (!cols.includes(column)) db.exec(`ALTER TABLE "${table}" ADD COLUMN ${ddl}`);
}

/** 路由注册与测试共用：保证 receipt_commits / price_records / AI 收件箱 / 本模块表都存在（幂等）。 */
export function ensurePurchaseFlowSchema(db: Database.Database): void {
  ensureV19FinanceTables(db);
  try {
    ensureInboxTables(db);
  } catch {
    /* AI 收件箱表不可建时仍允许纯小票流程；提交带 ai_batch_id 时再报错 */
  }
  db.exec(PURCHASE_FLOW_DDL);
  // ALTER-safe：旧版本半建表时补齐后加的列
  ensureColumn(db, 'purchase_receipts', 'validation_json', 'validation_json TEXT');
  ensureColumn(db, 'purchase_receipts', 'commit_result_json', 'commit_result_json TEXT');
  ensureColumn(db, 'purchase_receipts', 'last_undo_from_version', 'last_undo_from_version INTEGER');
  ensureColumn(db, 'purchase_receipts', 'last_undo_result_json', 'last_undo_result_json TEXT');
  ensureColumn(db, 'purchase_receipts', 'ai_batch_id', 'ai_batch_id TEXT');
  ensureColumn(db, 'purchase_receipts', 'run_id', 'run_id TEXT');
  ensureColumn(db, 'purchase_receipts', 'txn_id', 'txn_id TEXT');
  ensureColumn(db, 'purchase_run_items', 'substitute_qty', 'substitute_qty REAL NOT NULL DEFAULT 0');
  ensureColumn(db, 'purchase_run_items', 'claim_released', 'claim_released INTEGER NOT NULL DEFAULT 0');
  ensureColumn(db, 'purchase_runs', 'instance_id', 'instance_id TEXT');
  // 旧库本机运行记录归属当前实例；授权与读取都带 instance_id，迁移/复制来的其他实例数据不会被当成本实例数据。
  const instanceId = currentInstanceId(db);
  db.prepare(`UPDATE purchase_runs SET instance_id = ? WHERE instance_id IS NULL OR TRIM(instance_id) = ''`).run(instanceId);
  db.prepare(`UPDATE purchase_run_shares SET instance_id = ? WHERE instance_id IS NULL OR TRIM(instance_id) = ''`).run(instanceId);
}

/** 当前服务端实例 id（持久化在 server_meta.instance_id，首次缺失时就地补建；与 db/index.ts 的保存约定一致）。 */
function currentInstanceId(db: Database.Database): string {
  db.exec(`CREATE TABLE IF NOT EXISTS server_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`);
  const read = (): string => {
    const row = db.prepare(`SELECT value FROM server_meta WHERE key = 'instance_id'`).get() as { value?: string } | undefined;
    return typeof row?.value === 'string' ? row.value.trim() : '';
  };
  let id = read();
  if (id === '') {
    db.prepare(`INSERT OR IGNORE INTO server_meta (key, value) VALUES ('instance_id', ?)`).run(randomUUID());
    id = read();
  }
  if (id === '') throw new Error('无法读取当前服务端实例标识');
  return id;
}

type MemberStateRow = { id: string; is_active: number; deleted_at: string | null };

/** 当前实例里仍然有效（未停用、未删除）的成员；仅凭请求里携带的成员编号不算有效身份。 */
function loadLiveMember(db: Database.Database, memberId: unknown): MemberStateRow | undefined {
  if (typeof memberId !== 'string' || memberId.trim() === '') return undefined;
  const row = db
    .prepare(`SELECT id, is_active, deleted_at FROM members WHERE id = ?`)
    .get(memberId.trim()) as MemberStateRow | undefined;
  if (!row || Number(row.is_active) !== 1 || row.deleted_at) return undefined;
  return row;
}

/* -------------------------------------------------------------------------- */
/* 类型                                                                        */
/* -------------------------------------------------------------------------- */

export type PurchasePayloadItem = {
  name: string;
  qty: string;
  unit: string | null;
  unit_price_cents: number | null;
  line_total_cents: number | null;
  is_food: boolean;
  est_shelf_days: number | null;
  selected: boolean;
  save_pantry: boolean;
  record_price: boolean;
  price_note: string | null;
  discount_allocated: boolean;
  category: string | null;
  shopping_item_id: string | null;
  substitute_for_shopping_item_id: string | null;
};

export type PurchasePayload = {
  v: 1;
  receipt_id: string;
  merchant: string | null;
  occurred_at: string;
  subtotal_cents: number | null;
  discount_cents: number;
  surcharge_cents: number;
  paid_cents: number;
  items: PurchasePayloadItem[];
  matched_payment_event_id: string | null;
  matched_shopping_ids: string[];
  receipt_url: string | null;
  note: string | null;
  category: string | null;
  run_id: string | null;
  ai_batch_id: string | null;
  ai_sub_item_ids: string[] | null;
  release_remaining_claims: boolean;
  release_item_ids: string[];
};

export type PurchaseIssue = {
  code: string;
  message: string;
  subtotal_cents?: number | null;
  discount_cents?: number;
  surcharge_cents?: number;
  paid_cents?: number;
  expected_paid_cents?: number | null;
  diff_cents?: number | null;
};

export type AmountValidation = {
  ok: boolean;
  subtotal_cents: number | null;
  discount_cents: number;
  surcharge_cents: number;
  paid_cents: number;
  expected_paid_cents: number | null;
  diff_cents: number | null;
  issues: PurchaseIssue[];
  warnings: string[];
};

export type PurchasePayloadDiff = { field: string; stored: unknown; incoming: unknown };

type Row = Record<string, unknown>;
type MutationRow = {
  id: string;
  owner_id: string;
  receipt_id: string | null;
  run_id: string | null;
  step: string;
  target_table: string;
  target_id: string;
  action: string;
  before_json: string | null;
  after_json: string;
  undone: number;
  undone_at: string | null;
  created_at: string;
};

type ReceiptRow = {
  receipt_id: string;
  owner_id: string;
  status: string;
  version: number;
  payload_json: string;
  payload_hash: string;
  paid_cents: number;
  subtotal_cents: number | null;
  discount_cents: number;
  surcharge_cents: number;
  merchant: string | null;
  occurred_at: string;
  occurred_date_bj: string;
  run_id: string | null;
  txn_id: string | null;
  ai_batch_id: string | null;
  validation_json: string | null;
  commit_result_json: string | null;
  last_undo_from_version: number | null;
  last_undo_result_json: string | null;
  created_at: string;
  updated_at: string;
  committed_at: string | null;
  undone_at: string | null;
};

type StepRow = {
  receipt_id: string;
  step: ReceiptStep;
  status: string;
  request_hash: string | null;
  result_json: string | null;
  error_json: string | null;
  attempts: number;
  created_at: string;
  updated_at: string;
};

type RunRow = {
  id: string;
  owner_id: string;
  title: string;
  status: string;
  version: number;
  instance_id?: string | null;
  receipt_id: string | null;
  match_payload_hash: string | null;
  last_match_json: string | null;
  created_at: string;
  updated_at: string;
  matched_at: string | null;
  undone_at: string | null;
};

type RunItemRow = {
  id: string;
  run_id: string;
  owner_id: string;
  kind: string;
  shopping_item_id: string | null;
  title: string;
  qty_text: string | null;
  unit: string | null;
  planned_qty: number;
  purchased_qty: number;
  substitute_qty: number;
  remaining_qty: number;
  status: string;
  claim_released: number;
  claimed_by: string | null;
  created_at: string;
  updated_at: string;
};

type ActualLine = {
  title: string;
  qty: number;
  shopping_item_id: string | null;
  substitute_for_shopping_item_id: string | null;
};

/* -------------------------------------------------------------------------- */
/* 入参规范化（整数分）                                                        */
/* -------------------------------------------------------------------------- */

const flexBool = z.union([z.boolean(), z.number(), z.string()]);

const centsItemSchema = z.object({
  name: z.string().nullish(),
  title: z.string().nullish(),
  qty: z.union([z.string(), z.number()]).nullish(),
  unit: z.string().nullish(),
  unit_price_cents: z.number().nullish(),
  line_total_cents: z.number().nullish(),
  is_food: flexBool.nullish(),
  est_shelf_days: z.union([z.number(), z.string()]).nullish(),
  selected: flexBool.nullish(),
  save_pantry: flexBool.nullish(),
  record_price: flexBool.nullish(),
  price_note: z.string().nullish(),
  discount_allocated: flexBool.nullish(),
  category: z.string().nullish(),
  shopping_item_id: z.string().nullish(),
  substitute_for_shopping_item_id: z.string().nullish(),
});

const centsBodySchema = z.object({
  receipt_id: z.string(),
  merchant: z.string().nullish(),
  occurred_at: z.string().nullish(),
  paid_cents: z.number(),
  subtotal_cents: z.number().nullish(),
  discount_cents: z.number().nullish(),
  surcharge_cents: z.number().nullish(),
  items: z.array(centsItemSchema).nullish(),
  matched_payment_event_id: z.string().nullish(),
  matched_shopping_ids: z.array(z.string()).nullish(),
  receipt_url: z.string().nullish(),
  note: z.string().nullish(),
  category: z.string().nullish(),
  run_id: z.string().nullish(),
  ai_batch_id: z.string().nullish(),
  ai_sub_item_ids: z.array(z.string()).nullish(),
  release_remaining_claims: z.boolean().nullish(),
  release_item_ids: z.array(z.string()).nullish(),
  // 以下仅提交/预览控制用，不进入 payload 哈希
  steps: z.array(z.string()).nullish(),
  transaction_choice: z.unknown().optional(),
  save_draft: z.boolean().nullish(),
  draft: z.boolean().nullish(),
});

const FORBIDDEN_MONEY_KEYS = [
  'paid_amount',
  'subtotal',
  'discount',
  'surcharge',
  'total',
  'amount',
  'paid',
  'amount_yuan',
  'paid_yuan',
  'unit_price',
  'line_total',
  'price',
];

function asRecord(raw: unknown, what = '请求体'): Record<string, unknown> {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new HttpError(400, 'invalid_payload', `${what}必须为 JSON 对象`);
  }
  return raw as Record<string, unknown>;
}

function assertNoYuanMoney(obj: Record<string, unknown>, where: string): void {
  const hits: string[] = [];
  for (const k of FORBIDDEN_MONEY_KEYS) {
    const v = obj[k];
    if (v !== undefined && v !== null && v !== '') hits.push(where ? `${where}.${k}` : k);
  }
  if (hits.length > 0) {
    throw new HttpError(400, 'use_cents_fields', `金额必须以整数分 *_cents 字段传递，本接口不接受元金额字段: ${hits.join(', ')}`, {
      fields: hits,
    });
  }
}

function throwZod(err: z.ZodError, fallbackCode: string): never {
  const first = err.issues[0];
  const path = first && first.path.length > 0 ? first.path.join('.') : '';
  const code = path.includes('_cents') || path === 'paid_cents' ? 'invalid_cents' : fallbackCode;
  throw new HttpError(400, code, first ? `${path ? `${path}: ` : ''}${first.message}` : '请求体格式不正确', {
    issues: err.issues.slice(0, 10).map((i) => ({ path: i.path.join('.'), message: i.message })),
  });
}

function optString(v: unknown, max: number): string | null {
  if (typeof v !== 'string') return null;
  const t = v.trim();
  return t === '' ? null : t.slice(0, max);
}

function boolOf(v: unknown, fallback: boolean): boolean {
  if (typeof v === 'boolean') return v;
  if (typeof v === 'number') return v !== 0;
  if (typeof v === 'string') {
    const t = v.trim().toLowerCase();
    if (t === 'true' || t === '1' || t === 'yes') return true;
    if (t === 'false' || t === '0' || t === 'no') return false;
  }
  return fallback;
}

function requireCentsInt(v: unknown, field: string, opts: { min: number; max?: number } = { min: 0 }): number {
  if (typeof v !== 'number' || !Number.isSafeInteger(v) || v < opts.min || v > (opts.max ?? MAX_CENTS)) {
    throw new HttpError(400, 'invalid_cents', `${field} 必须为整数分（>= ${opts.min}），不接受小数/字符串/元单位`, {
      field,
      value: v,
    });
  }
  return v;
}

function normalizeOccurredAt(raw: string): string {
  const s = raw.trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const d = new Date(`${s}T12:00:00+08:00`);
    if (!Number.isNaN(d.getTime())) return d.toISOString();
  }
  const d = new Date(s);
  if (Number.isNaN(d.getTime())) throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 不是可解析的时间');
  return d.toISOString();
}

function normalizeStringList(raw: unknown, field: string, opts: { sort?: boolean; max?: number } = {}): string[] {
  if (raw === undefined || raw === null) return [];
  if (!Array.isArray(raw)) throw new HttpError(400, 'invalid_payload', `${field} 必须为字符串数组`);
  const out: string[] = [];
  for (const x of raw) {
    if (typeof x !== 'string') throw new HttpError(400, 'invalid_payload', `${field} 必须为字符串数组`);
    const t = x.trim();
    if (t !== '' && !out.includes(t)) out.push(t);
  }
  if (opts.sort) out.sort();
  return out.slice(0, opts.max ?? 500);
}

/**
 * 把 API 的「分」载荷规范化为稳定、可哈希的 cents payload。
 *  - 拒绝元金额字段；拒绝非整数分；不从不认识的字段/数量/日期里推断金额。
 *  - 允许 subtotal/单价/行小计缺失（partial/unknown fields）。
 */
export function normalizePurchasePayload(
  raw: unknown,
  opts: { defaultOccurredAt?: string; now?: string } = {},
): PurchasePayload {
  const obj = asRecord(raw);
  assertNoYuanMoney(obj, '');
  if (Array.isArray(obj.items)) {
    obj.items.forEach((it, i) => {
      if (it !== null && typeof it === 'object' && !Array.isArray(it)) {
        assertNoYuanMoney(it as Record<string, unknown>, `items[${i}]`);
      }
    });
  }
  const parsed = centsBodySchema.safeParse(obj);
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const b = parsed.data;

  const receiptId = b.receipt_id.trim();
  if (receiptId === '' || receiptId.length > 200) {
    throw new HttpError(400, 'invalid_receipt_id', 'receipt_id 必填且不超过 200 字符');
  }

  const paidCents = requireCentsInt(b.paid_cents, 'paid_cents', { min: 1 });
  const subtotalCents = b.subtotal_cents === undefined || b.subtotal_cents === null
    ? null
    : requireCentsInt(b.subtotal_cents, 'subtotal_cents', { min: 0 });
  const discountCents = b.discount_cents === undefined || b.discount_cents === null
    ? 0
    : requireCentsInt(b.discount_cents, 'discount_cents', { min: 0 });
  const surchargeCents = b.surcharge_cents === undefined || b.surcharge_cents === null
    ? 0
    : requireCentsInt(b.surcharge_cents, 'surcharge_cents', { min: 0 });

  const rawOccurred = typeof b.occurred_at === 'string' ? b.occurred_at.trim() : '';
  const occurred_at = normalizeOccurredAt(rawOccurred !== '' ? rawOccurred : (opts.defaultOccurredAt ?? opts.now ?? nowIso()));

  const rawItems = b.items ?? [];
  if (rawItems.length > MAX_ITEMS) {
    throw new HttpError(400, 'invalid_items', `items 最多 ${MAX_ITEMS} 条`);
  }
  const items: PurchasePayloadItem[] = rawItems.map((it, index) => {
    const name = optString(it.name ?? it.title, 120);
    if (!name) throw new HttpError(400, 'invalid_items', `items[${index}].name 必填`);
    let qty = '1';
    if (typeof it.qty === 'number') {
      if (!Number.isFinite(it.qty) || it.qty <= 0) {
        throw new HttpError(400, 'invalid_items', `items[${index}].qty 必须为正数`);
      }
      qty = formatQtyNumber(it.qty);
    } else if (typeof it.qty === 'string' && it.qty.trim() !== '') {
      qty = it.qty.trim().slice(0, 30);
    }
    const unitPrice = it.unit_price_cents === undefined || it.unit_price_cents === null
      ? null
      : requireCentsInt(it.unit_price_cents, `items[${index}].unit_price_cents`, { min: 0 });
    const lineTotal = it.line_total_cents === undefined || it.line_total_cents === null
      ? null
      : requireCentsInt(it.line_total_cents, `items[${index}].line_total_cents`, { min: 0 });
    const is_food = boolOf(it.is_food, true);
    let estShelf: number | null = null;
    if (it.est_shelf_days !== undefined && it.est_shelf_days !== null && it.est_shelf_days !== '') {
      const n = Number(it.est_shelf_days);
      if (Number.isFinite(n)) estShelf = Math.min(3650, Math.max(0, Math.round(n)));
    }
    const selected = boolOf(it.selected, true);
    const save_pantry = it.save_pantry === undefined || it.save_pantry === null ? is_food : boolOf(it.save_pantry, is_food);
    const record_price = it.record_price === undefined || it.record_price === null
      ? unitPrice !== null || lineTotal !== null
      : boolOf(it.record_price, unitPrice !== null || lineTotal !== null);
    const shoppingItemId = optString(it.shopping_item_id, 80);
    const substituteFor = optString(it.substitute_for_shopping_item_id, 80);
    return {
      name,
      qty,
      unit: optString(it.unit, 20),
      unit_price_cents: unitPrice !== null && unitPrice > 0 ? unitPrice : null,
      line_total_cents: lineTotal,
      is_food,
      est_shelf_days: estShelf,
      selected,
      save_pantry,
      record_price,
      price_note: optString(it.price_note, 200),
      discount_allocated: boolOf(it.discount_allocated, false),
      category: optString(it.category, 40),
      shopping_item_id: shoppingItemId,
      substitute_for_shopping_item_id: substituteFor,
    };
  });

  const aiBatchId = optString(b.ai_batch_id, 200);
  let aiSubItemIds: string[] | null = null;
  if (aiBatchId !== null && b.ai_sub_item_ids !== undefined && b.ai_sub_item_ids !== null) {
    const list = normalizeStringList(b.ai_sub_item_ids, 'ai_sub_item_ids', { sort: true });
    aiSubItemIds = list.length > 0 ? list : null;
  }

  return {
    v: 1,
    receipt_id: receiptId,
    merchant: optString(b.merchant, 120),
    occurred_at,
    subtotal_cents: subtotalCents,
    discount_cents: discountCents,
    surcharge_cents: surchargeCents,
    paid_cents: paidCents,
    items,
    matched_payment_event_id: optString(b.matched_payment_event_id, 200),
    matched_shopping_ids: normalizeStringList(b.matched_shopping_ids, 'matched_shopping_ids', { sort: true, max: MAX_ITEMS }),
    receipt_url: optString(b.receipt_url, 500),
    note: optString(b.note, 2000),
    category: optString(b.category, 40),
    run_id: optString(b.run_id, 80),
    ai_batch_id: aiBatchId,
    ai_sub_item_ids: aiSubItemIds,
    release_remaining_claims: b.release_remaining_claims === true,
    release_item_ids: normalizeStringList(b.release_item_ids, 'release_item_ids', { sort: true, max: MAX_ITEMS }),
  };
}

export function computePayloadHash(payload: PurchasePayload): string {
  return sha256(JSON.stringify(payload));
}

/** 金额闭环校验：subtotal - discount + surcharge === paid（全部整数分）。 */
export function validatePurchaseAmounts(payload: PurchasePayload): AmountValidation {
  const warnings: string[] = [];
  const issues: PurchaseIssue[] = [];
  let expected: number | null = null;
  let diff: number | null = null;
  if (payload.subtotal_cents !== null) {
    expected = payload.subtotal_cents - payload.discount_cents + payload.surcharge_cents;
    diff = payload.paid_cents - expected;
    if (diff !== 0) {
      issues.push({
        code: 'amount_mismatch',
        message: `小计 ${payload.subtotal_cents} 分 - 优惠 ${payload.discount_cents} 分 + 附加费 ${payload.surcharge_cents} 分 = ${expected} 分，与实付 ${payload.paid_cents} 分不一致（差 ${diff} 分）`,
        subtotal_cents: payload.subtotal_cents,
        discount_cents: payload.discount_cents,
        surcharge_cents: payload.surcharge_cents,
        paid_cents: payload.paid_cents,
        expected_paid_cents: expected,
        diff_cents: diff,
      });
    }
    const withLine = payload.items.filter((it) => it.line_total_cents !== null);
    if (payload.items.length > 0) {
      if (withLine.length === 0) {
        warnings.push('items_amounts_unknown');
      } else if (withLine.length < payload.items.length) {
        warnings.push('items_amounts_partial');
      } else {
        const sum = payload.items.reduce((s, it) => s + (it.line_total_cents ?? 0), 0);
        if (sum !== payload.subtotal_cents) {
          warnings.push(`items_sum_mismatch: items.line_total_cents 合计 ${sum} 分 ≠ subtotal_cents ${payload.subtotal_cents} 分`);
        }
      }
    }
  } else {
    warnings.push('subtotal_unknown');
  }
  if (payload.discount_cents > 0 && payload.subtotal_cents === null) warnings.push('discount_without_subtotal');
  if (payload.surcharge_cents > 0 && payload.subtotal_cents === null) warnings.push('surcharge_without_subtotal');
  return {
    ok: issues.length === 0,
    subtotal_cents: payload.subtotal_cents,
    discount_cents: payload.discount_cents,
    surcharge_cents: payload.surcharge_cents,
    paid_cents: payload.paid_cents,
    expected_paid_cents: expected,
    diff_cents: diff,
    issues,
    warnings,
  };
}

/** 同一 receipt_id 不同载荷时列出逐字段差异（顶层 + items[i].*）。 */
export function diffPurchasePayloads(stored: PurchasePayload, incoming: PurchasePayload): PurchasePayloadDiff[] {
  const diffs: PurchasePayloadDiff[] = [];
  const topKeys: Array<keyof PurchasePayload> = [
    'merchant',
    'occurred_at',
    'subtotal_cents',
    'discount_cents',
    'surcharge_cents',
    'paid_cents',
    'matched_payment_event_id',
    'matched_shopping_ids',
    'receipt_url',
    'note',
    'category',
    'run_id',
    'ai_batch_id',
    'ai_sub_item_ids',
    'release_remaining_claims',
    'release_item_ids',
  ];
  const same = (a: unknown, b: unknown) => stableStringify(a) === stableStringify(b);
  for (const k of topKeys) {
    if (!same(stored[k], incoming[k])) diffs.push({ field: k, stored: stored[k], incoming: incoming[k] });
  }
  const maxItems = Math.max(stored.items.length, incoming.items.length);
  if (stored.items.length !== incoming.items.length) {
    diffs.push({ field: 'items.length', stored: stored.items.length, incoming: incoming.items.length });
  }
  for (let i = 0; i < maxItems && diffs.length < 60; i += 1) {
    const a = stored.items[i];
    const b = incoming.items[i];
    if (!a || !b) {
      diffs.push({ field: `items[${i}]`, stored: a ?? null, incoming: b ?? null });
      continue;
    }
    const keys = Object.keys(b) as Array<keyof PurchasePayloadItem>;
    for (const k of keys) {
      if (diffs.length >= 60) break;
      if (!same(a[k], b[k])) diffs.push({ field: `items[${i}].${k}`, stored: a[k], incoming: b[k] });
    }
  }
  return diffs;
}

/* -------------------------------------------------------------------------- */
/* 步骤参数                                                                    */
/* -------------------------------------------------------------------------- */

function parseRequestedSteps(raw: unknown): ReceiptStep[] {
  if (raw === undefined || raw === null) return [...RECEIPT_STEPS];
  if (!Array.isArray(raw)) throw new HttpError(400, 'invalid_steps', 'steps 必须为数组（transaction/shopping/pantry/prices 的子集）');
  const out: ReceiptStep[] = [];
  for (const s of raw) {
    if (typeof s !== 'string' || !(RECEIPT_STEPS as readonly string[]).includes(s)) {
      throw new HttpError(400, 'invalid_steps', `未知步骤: ${String(s)}`);
    }
    const step = s as ReceiptStep;
    if (!out.includes(step)) out.push(step);
  }
  return out;
}

/**
 * 交易归属的用户显式选择：
 *   auto  —— 只在「没有任何同额同日候选/待绑定支付事件」时直接新建；存在候选时服务端返回 409 候选清单，
 *            绝不因为只剩一笔就自动关联。
 *   link  —— 关联原账（指定 transaction_id）。
 *   new   —— 这是另一笔：新建交易，既有流水与待核对支付事件都不动。
 *   later —— 稍后核对：本次不调用入账引擎，不写账本/清单/食材/价格/AI 子项，只保留小票草稿。
 */
type TransactionChoice =
  | { mode: 'auto' }
  | { mode: 'new' }
  | { mode: 'link'; transaction_id: string }
  | { mode: 'later' };

function parseTransactionChoice(raw: unknown): TransactionChoice {
  if (raw === undefined || raw === null || raw === '' || raw === 'auto') return { mode: 'auto' };
  if (raw === 'new' || raw === 'create') return { mode: 'new' };
  if (raw === 'later' || raw === 'postpone' || raw === 'defer') return { mode: 'later' };
  if (typeof raw === 'string') throw new HttpError(400, 'invalid_transaction_choice', "transaction_choice 只能是 new / later / {transaction_id}（auto 仅为兼容缺省值，有候选时不会自动关联）");
  if (typeof raw === 'object' && !Array.isArray(raw)) {
    const o = raw as Record<string, unknown>;
    const tid = typeof o.transaction_id === 'string' ? o.transaction_id.trim() : typeof o.link_transaction_id === 'string' ? o.link_transaction_id.trim() : '';
    if (tid !== '') return { mode: 'link', transaction_id: tid };
    if (o.mode === 'new') return { mode: 'new' };
    if (o.mode === 'later' || o.mode === 'postpone' || o.mode === 'defer') return { mode: 'later' };
    if (o.mode === 'auto' || o.mode === undefined) return { mode: 'auto' };
  }
  throw new HttpError(400, 'invalid_transaction_choice', "transaction_choice 只能是 new / later / {transaction_id}（auto 仅为兼容缺省值，有候选时不会自动关联）");
}

/* -------------------------------------------------------------------------- */
/* 通用 DB 小工具                                                              */
/* -------------------------------------------------------------------------- */

const SAFE_TABLES = new Set([
  'transactions',
  'payment_events',
  'shopping_items',
  'pantry_items',
  'price_records',
  'purchase_run_items',
]);

function cleanRow(row: Row | undefined | null): Row | null {
  if (!row) return null;
  const out: Row = { ...row };
  delete out.change_seq;
  return out;
}

function loadRow(db: Database.Database, table: string, id: string): Row | undefined {
  if (!SAFE_TABLES.has(table)) throw new Error(`unsupported table: ${table}`);
  return db.prepare(`SELECT * FROM "${table}" WHERE id = ?`).get(id) as Row | undefined;
}

function loadCleanRow(db: Database.Database, table: string, id: string): Row | null {
  return cleanRow(loadRow(db, table, id));
}

function tableColumns(db: Database.Database, table: string): string[] {
  if (!SAFE_TABLES.has(table)) throw new Error(`unsupported table: ${table}`);
  return (db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>).map((c) => c.name);
}

function sameRow(a: Row | null, b: Row | null): boolean {
  return stableStringify(cleanRow(a)) === stableStringify(cleanRow(b));
}

function restoreRow(db: Database.Database, table: string, before: Row): void {
  if (!SAFE_TABLES.has(table)) throw new Error(`unsupported table: ${table}`);
  const cols = Object.keys(before).filter((c) => c !== 'change_seq' && c !== 'id');
  const sql = `UPDATE "${table}" SET ${cols.map((c) => `"${c}" = ?`).join(', ')} WHERE id = ?`;
  db.prepare(sql).run(...cols.map((c) => before[c] as never), before.id as string);
}

function loadInboxRow(db: Database.Database, ownerId: string, batchId: string, subItemId: string): Row | undefined {
  return db
    .prepare(`SELECT * FROM ai_inbox_items WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`)
    .get(ownerId, batchId, subItemId) as Row | undefined;
}

function restoreInboxRow(db: Database.Database, before: Row): void {
  db.prepare(
    `UPDATE ai_inbox_items SET status = ?, result_id = ?, committed_updated_at = ?, last_error = ?, updated_at = ?
      WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
  ).run(
    (before.status ?? 'pending') as string,
    (before.result_id ?? null) as string | null,
    (before.committed_updated_at ?? null) as string | null,
    (before.last_error ?? null) as string | null,
    before.updated_at as string,
    before.owner_id as string,
    before.batch_id as string,
    before.sub_item_id as string,
  );
}

function tableHasColumn(db: Database.Database, table: string, column: string): boolean {
  return tableColumns(db, table).includes(column);
}

/* -------------------------------------------------------------------------- */
/* 补偿日志                                                                    */
/* -------------------------------------------------------------------------- */

type JournalCtx = { ownerId: string; receiptId: string | null; runId: string | null; step: string };

function mutationId(ctx: JournalCtx, table: string, targetId: string): string {
  return `${ctx.receiptId ?? ctx.runId ?? 'x'}::${ctx.step}::${table}::${targetId}`;
}

function recordMutation(
  db: Database.Database,
  ctx: JournalCtx,
  table: string,
  targetId: string,
  action: 'created' | 'updated',
  before: Row | null,
  after: Row,
  now: string,
): void {
  const id = mutationId(ctx, table, targetId);
  db.prepare(
    `INSERT INTO purchase_mutations
       (id, owner_id, receipt_id, run_id, step, target_table, target_id, action, before_json, after_json, undone, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)
     ON CONFLICT(id) DO UPDATE SET
       action = excluded.action, before_json = excluded.before_json, after_json = excluded.after_json,
       undone = 0, undone_at = NULL, created_at = excluded.created_at`,
  ).run(
    id,
    ctx.ownerId,
    ctx.receiptId,
    ctx.runId,
    ctx.step,
    table,
    targetId,
    action,
    before ? JSON.stringify(before) : null,
    JSON.stringify(after),
    now,
  );
}

/** 对一组 id 比较前后快照并写补偿日志（只记录实际变化的行）。 */
function journalDiff(
  db: Database.Database,
  ctx: JournalCtx,
  table: string,
  beforeById: Map<string, Row | null>,
  ids: string[],
  now: string,
): { created: string[]; updated: string[] } {
  const created: string[] = [];
  const updated: string[] = [];
  const seen = new Set<string>();
  for (const id of ids) {
    if (seen.has(id)) continue;
    seen.add(id);
    const before = beforeById.get(id) ?? null;
    const after = loadCleanRow(db, table, id);
    if (!before && after) {
      recordMutation(db, ctx, table, id, 'created', null, after, now);
      created.push(id);
    } else if (before && after && !sameRow(before, after)) {
      recordMutation(db, ctx, table, id, 'updated', before, after, now);
      updated.push(id);
    }
  }
  return { created, updated };
}

function undoConflict(m: MutationRow): HttpError {
  return new HttpError(409, 'undo_conflict', '目标记录在小票提交后已被修改，无法自动撤销', {
    step: m.step,
    target_table: m.target_table,
    target_id: m.target_id,
  });
}

function reverseOneMutation(db: Database.Database, m: MutationRow, now: string): void {
  let after: Row | null = null;
  let before: Row | null = null;
  try {
    after = JSON.parse(m.after_json) as Row;
    before = m.before_json ? (JSON.parse(m.before_json) as Row) : null;
  } catch {
    throw new HttpError(500, 'corrupt_mutation', '补偿日志损坏');
  }
  if (!after) throw new HttpError(500, 'corrupt_mutation', '补偿日志缺少 after 快照');

  if (m.target_table === 'ai_inbox_items') {
    const cur = loadInboxRow(db, String(after.owner_id), String(after.batch_id), String(after.sub_item_id));
    if (!cur || !sameRow(cur, after)) throw undoConflict(m);
    if (!before) throw undoConflict(m);
    restoreInboxRow(db, before);
    return;
  }
  if (!SAFE_TABLES.has(m.target_table)) throw new HttpError(500, 'corrupt_mutation', `不支持的补偿表: ${m.target_table}`);
  const cur = loadRow(db, m.target_table, m.target_id);
  if (!cur) throw undoConflict(m);
  if (m.action === 'created') {
    if (!sameRow(cur, after)) throw undoConflict(m);
    if (tableHasColumn(db, m.target_table, 'deleted_at')) {
      if (cur.deleted_at) throw undoConflict(m);
      db.prepare(`UPDATE "${m.target_table}" SET deleted_at = ?, updated_at = ? WHERE id = ?`).run(now, now, m.target_id);
    } else {
      db.prepare(`DELETE FROM "${m.target_table}" WHERE id = ?`).run(m.target_id);
    }
    return;
  }
  // updated：只恢复本次改动的字段快照；绝不删除先前已存在的记录
  if (!sameRow(cur, after)) throw undoConflict(m);
  if (!before) throw undoConflict(m);
  restoreRow(db, m.target_table, before);
}

/* -------------------------------------------------------------------------- */
/* 行加载 / 视图                                                               */
/* -------------------------------------------------------------------------- */

function loadReceipt(db: Database.Database, receiptId: string): ReceiptRow | undefined {
  return db.prepare(`SELECT * FROM purchase_receipts WHERE receipt_id = ?`).get(receiptId) as ReceiptRow | undefined;
}

function loadStepRows(db: Database.Database, receiptId: string): Map<ReceiptStep, StepRow> {
  const rows = db.prepare(`SELECT * FROM purchase_receipt_steps WHERE receipt_id = ?`).all(receiptId) as StepRow[];
  const map = new Map<ReceiptStep, StepRow>();
  for (const r of rows) map.set(r.step, r);
  return map;
}

function parsePayloadOf(row: ReceiptRow): PurchasePayload {
  try {
    return JSON.parse(row.payload_json) as PurchasePayload;
  } catch {
    throw new HttpError(500, 'corrupt_receipt', '小票记录损坏');
  }
}

export type ReceiptStepView = {
  status: 'pending' | 'ok' | 'failed' | 'undone';
  attempts: number;
  result: StepResult | null;
  error: { code?: string; message?: string } | null;
  updated_at: string | null;
};

export type PurchaseReceiptView = {
  receipt_id: string;
  owner_id: string;
  status: string;
  version: number;
  payload: PurchasePayload;
  payload_hash: string;
  amounts: AmountValidation;
  steps: Record<ReceiptStep, ReceiptStepView>;
  completed_steps: ReceiptStep[];
  pending_steps: ReceiptStep[];
  failed_steps: ReceiptStep[];
  undone_steps: ReceiptStep[];
  result: ReceiptCommitResult | null;
  txn_id: string | null;
  run_id: string | null;
  ai_batch_id: string | null;
  ai_link: { batch_id: string; sub_item_ids: string[] } | null;
  created_at: string;
  updated_at: string;
  committed_at: string | null;
  undone_at: string | null;
  idempotent: boolean;
};

function buildReceiptView(db: Database.Database, row: ReceiptRow): PurchaseReceiptView {
  const payload = parsePayloadOf(row);
  const stepRows = loadStepRows(db, row.receipt_id);
  const steps = {} as Record<ReceiptStep, ReceiptStepView>;
  for (const step of RECEIPT_STEPS) {
    const sr = stepRows.get(step);
    let result: StepResult | null = null;
    let error: { code?: string; message?: string } | null = null;
    try {
      if (sr?.result_json) result = JSON.parse(sr.result_json) as StepResult;
      if (sr?.error_json) error = JSON.parse(sr.error_json) as { code?: string; message?: string };
    } catch {
      /* 损坏的回执不影响视图 */
    }
    steps[step] = {
      status: (sr?.status ?? 'pending') as ReceiptStepView['status'],
      attempts: sr?.attempts ?? 0,
      result,
      error: error ?? (result && result.ok === false && result.error ? result.error : null),
      updated_at: sr?.updated_at ?? null,
    };
  }
  const completed = RECEIPT_STEPS.filter((s) => steps[s].status === 'ok');
  const pending = RECEIPT_STEPS.filter((s) => steps[s].status === 'pending');
  const failed = RECEIPT_STEPS.filter((s) => steps[s].status === 'failed');
  const undone = RECEIPT_STEPS.filter((s) => steps[s].status === 'undone');
  let result: ReceiptCommitResult | null = null;
  if (row.commit_result_json) {
    try {
      result = JSON.parse(row.commit_result_json) as ReceiptCommitResult;
    } catch {
      result = null;
    }
  }
  let aiLink: { batch_id: string; sub_item_ids: string[] } | null = null;
  if (row.ai_batch_id) {
    const link = db.prepare(`SELECT * FROM purchase_receipt_ai_links WHERE receipt_id = ? AND batch_id = ?`).get(row.receipt_id, row.ai_batch_id) as
      | { batch_id: string; sub_item_ids_json: string }
      | undefined;
    if (link) {
      let ids: string[] = [];
      try {
        ids = JSON.parse(link.sub_item_ids_json) as string[];
      } catch {
        ids = [];
      }
      aiLink = { batch_id: link.batch_id, sub_item_ids: ids };
    }
  }
  return {
    receipt_id: row.receipt_id,
    owner_id: row.owner_id,
    status: row.status,
    version: row.version,
    payload,
    payload_hash: row.payload_hash,
    amounts: validatePurchaseAmounts(payload),
    steps,
    completed_steps: completed,
    pending_steps: pending,
    failed_steps: failed,
    undone_steps: undone,
    result,
    txn_id: row.txn_id,
    run_id: row.run_id,
    ai_batch_id: row.ai_batch_id,
    ai_link: aiLink,
    created_at: row.created_at,
    updated_at: row.updated_at,
    committed_at: row.committed_at,
    undone_at: row.undone_at,
    idempotent: false,
  };
}

function requireReceiptId(raw: unknown): string {
  const id = typeof raw === 'string' ? raw.trim() : '';
  if (id === '' || id.length > 200) throw new HttpError(400, 'invalid_receipt_id', 'receipt_id 无效');
  return id;
}

/* -------------------------------------------------------------------------- */
/* 同额同日交易候选 / 支付事件候选                                              */
/* -------------------------------------------------------------------------- */

type TxnCandidate = {
  id: string;
  amount: number;
  type: string;
  kind: string | null;
  note: string | null;
  occurred_at: string;
  confirm_status: string | null;
  counterparty?: string | null;
  category?: string | null;
  source?: string | null;
  /** B1 可信渠道交易号（旧库可能没有该列，此时恒为 null）。 */
  channel_txn_no?: string | null;
  claimed_by_receipt_id: string | null;
};

function listSameAmountDayTxns(db: Database.Database, ownerId: string, paidCents: number, dayBj: string): TxnCandidate[] {
  const channelCol = tableHasColumn(db, 'transactions', 'channel_txn_no') ? 'channel_txn_no' : 'NULL AS channel_txn_no';
  const rows = db
    .prepare(
      `SELECT id, ROUND(amount, 2) AS amount, type, kind, note, occurred_at, confirm_status, counterparty, category, source, ${channelCol}
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND type = 'expense'
          AND kind IN ('payment', 'auto_debit') AND confirm_status = 'confirmed'
          AND CAST(ROUND(ROUND(amount, 2) * 100) AS INTEGER) = ?
        ORDER BY occurred_at ASC, id ASC`,
    )
    .all(ownerId, paidCents) as Array<Omit<TxnCandidate, 'claimed_by_receipt_id'>>;
  return rows
    .filter((r) => beijingDayOfIso(r.occurred_at) === dayBj)
    .map((r) => ({ ...r, claimed_by_receipt_id: null }));
}

/** 某个 receipt 是否仍「占用」着它的 txn_id（未整体撤销、transaction 步骤未 undone）。 */
function receiptTxnStillActive(db: Database.Database, receiptId: string): boolean {
  const row = loadReceipt(db, receiptId);
  if (!row || row.status === 'undone') return false;
  const sr = db.prepare(`SELECT status FROM purchase_receipt_steps WHERE receipt_id = ? AND step = 'transaction'`).get(receiptId) as
    | { status: string }
    | undefined;
  return sr?.status !== 'undone';
}

/** 其他仍有效 receipt 已认领的 txn_id 集合。 */
function txnClaimedByOtherReceipts(db: Database.Database, ownerId: string, selfReceiptId: string): Map<string, string> {
  const rows = db
    .prepare(`SELECT receipt_id, txn_id FROM purchase_receipts WHERE owner_id = ? AND txn_id IS NOT NULL AND receipt_id <> ?`)
    .all(ownerId, selfReceiptId) as Array<{ receipt_id: string; txn_id: string }>;
  const map = new Map<string, string>();
  for (const r of rows) {
    if (receiptTxnStillActive(db, r.receipt_id)) map.set(r.txn_id, r.receipt_id);
  }
  return map;
}

function pendingPaymentEventsFor(
  db: Database.Database,
  ownerId: string,
  paidCents: number,
  dayBj: string,
): Array<{ id: string; amount_cents: number; occurred_at: string; merchant: string | null; transaction_no: string | null }> {
  const hasTable = !!db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = 'payment_events'`).get();
  if (!hasTable) return [];
  const transactionNoCol = tableHasColumn(db, 'payment_events', 'transaction_no') ? 'transaction_no' : 'NULL AS transaction_no';
  const rows = db
    .prepare(
      `SELECT id, amount_cents, direction, occurred_at, merchant, ${transactionNoCol}
         FROM payment_events
        WHERE owner_id = ? AND deleted_at IS NULL AND status IN ('pending', 'recorded')
          AND kind IN ('payment', 'auto_debit')
        ORDER BY occurred_at ASC, id ASC`,
    )
    .all(ownerId) as Array<{
    id: string;
    amount_cents: number | null;
    direction: string | null;
    occurred_at: string;
    merchant: string | null;
    transaction_no: string | null;
  }>;
  return rows
    .filter((e) => e.amount_cents !== null && e.amount_cents !== undefined && Number(e.amount_cents) === paidCents)
    .filter((e) => e.direction !== 'income' && e.direction !== 'refund')
    .filter((e) => beijingDayOfIso(e.occurred_at) === dayBj)
    .map((e) => ({
      id: e.id,
      amount_cents: Number(e.amount_cents),
      occurred_at: e.occurred_at,
      merchant: e.merchant,
      transaction_no: typeof e.transaction_no === 'string' && e.transaction_no.trim() ? e.transaction_no.trim() : null,
    }));
}

/**
 * B1：把购物小票的事实整理成与支付事件 / 账单导入 / 旧扫描 receipt-commit / AI 收件箱共用的关联凭证。
 * 只填「可信」关系：
 *  - `paymentEventId`：仅本人绑定且仍存在的事件；
 *  - `transactionNo`：仅「本人绑定且处于待核对 / 已记录」的事件自带的渠道交易号（已 resolved 的事件以它指向的流水为准）；
 *  - `confirmedTransactionId`：仅当 AI 收件箱恰好已落账一笔交易（已确认的凭证关系）。
 * 其余情况 transactionNo / confirmedTransactionId 留空 → 即使只有一笔同日同额候选也只返回 needs_confirmation。
 */
function purchaseAssociationVoucher(
  db: Database.Database,
  ownerId: string,
  receiptId: string,
  payload: PurchasePayload,
  aiCommittedTxnIds: string[],
  explicit?: AssociationChoice | null,
): AssociationVoucher {
  const boundEvent = payload.matched_payment_event_id ? loadRow(db, 'payment_events', payload.matched_payment_event_id) : undefined;
  const owned = !!boundEvent && boundEvent.owner_id === ownerId && !boundEvent.deleted_at;
  const pendingBound = owned && (boundEvent!.status === 'pending' || boundEvent!.status === 'recorded');
  const serial = pendingBound && typeof boundEvent!.transaction_no === 'string' ? boundEvent!.transaction_no.trim() : '';
  return {
    source: 'receipt',
    voucherId: receiptId,
    ownerId,
    amountCents: payload.paid_cents,
    direction: 'expense',
    currency: 'CNY',
    occurredAt: payload.occurred_at,
    kind: 'payment',
    transactionNo: serial || null,
    paymentEventId: owned ? payload.matched_payment_event_id : null,
    confirmedTransactionId: aiCommittedTxnIds.length === 1 ? (aiCommittedTxnIds[0] ?? null) : null,
    explicit: explicit ?? null,
  };
}

function ensureMatchedShoppingIdsValid(db: Database.Database, ownerId: string, ids: string[]): void {
  for (const id of ids) {
    const row = db.prepare(`SELECT id, owner_id, deleted_at FROM shopping_items WHERE id = ?`).get(id) as
      | { id: string; owner_id: string; deleted_at: string | null }
      | undefined;
    if (!row || row.deleted_at || row.owner_id !== ownerId) {
      throw new HttpError(400, 'invalid_shopping_item', `matched_shopping_ids 含无效或不属于当前成员的购物项: ${id}`, { shopping_item_id: id });
    }
  }
}

/* -------------------------------------------------------------------------- */
/* AI 收件箱联动                                                               */
/* -------------------------------------------------------------------------- */

type InboxRow = {
  owner_id: string;
  batch_id: string;
  sub_item_id: string;
  action_type: string;
  title: string;
  fields_json: string;
  status: string;
  result_id: string | null;
  committed_updated_at: string | null;
  last_error: string | null;
  updated_at: string;
};

type AiBinding = {
  batchId: string;
  targetIds: string[];
  items: InboxRow[];
  committedTransactionIds: { sub_item_id: string; transaction_id: string }[];
};

function loadAiBatchItems(db: Database.Database, ownerId: string, batchId: string): InboxRow[] {
  return db
    .prepare(`SELECT owner_id, batch_id, sub_item_id, action_type, title, fields_json, status, result_id, committed_updated_at, last_error, updated_at
                FROM ai_inbox_items WHERE owner_id = ? AND batch_id = ? ORDER BY sub_item_id ASC`)
    .all(ownerId, batchId) as InboxRow[];
}

/** 校验并绑定 AI 批次到本 receipt（一 batch 同时只能被一个有效 receipt 占用；已撤销的 receipt 释放）。 */
function bindAiBatch(db: Database.Database, ownerId: string, receiptId: string, batchId: string, requestedSubIds: string[] | null, now: string): AiBinding {
  const batch = db.prepare(`SELECT id, owner_id FROM ai_inbox_batches WHERE id = ?`).get(batchId) as { id: string; owner_id: string } | undefined;
  if (!batch || batch.owner_id !== ownerId) throw new HttpError(404, 'ai_batch_not_found', 'AI 批次不存在或无权访问');
  const all = loadAiBatchItems(db, ownerId, batchId);
  if (all.length === 0) throw new HttpError(400, 'ai_batch_empty', 'AI 批次没有可关联的子项');
  let targetIds: string[];
  if (requestedSubIds === null) {
    targetIds = all.map((i) => i.sub_item_id);
  } else {
    const set = new Set(all.map((i) => i.sub_item_id));
    for (const id of requestedSubIds) {
      if (!set.has(id)) throw new HttpError(400, 'ai_sub_item_not_found', `AI 子项不在该批次中: ${id}`, { sub_item_id: id });
    }
    targetIds = requestedSubIds;
  }
  const link = db.prepare(`SELECT * FROM purchase_receipt_ai_links WHERE batch_id = ?`).get(batchId) as
    | { receipt_id: string; owner_id: string; batch_id: string; sub_item_ids_json: string }
    | undefined;
  if (link) {
    if (link.receipt_id !== receiptId) {
      const owner = loadReceipt(db, link.receipt_id);
      if (owner && owner.status === 'undone') {
        db.prepare(`DELETE FROM purchase_receipt_ai_links WHERE batch_id = ?`).run(batchId);
      } else {
        throw new HttpError(409, 'ai_batch_already_linked', '该 AI 批次已关联到另一张小票', {
          batch_id: batchId,
          linked_receipt_id: link.receipt_id,
        });
      }
    } else if (requestedSubIds !== null) {
      let stored: string[] = [];
      try {
        stored = JSON.parse(link.sub_item_ids_json) as string[];
      } catch {
        stored = [];
      }
      const a = [...stored].sort().join('\u0000');
      const b = [...targetIds].sort().join('\u0000');
      if (a !== b) {
        throw new HttpError(409, 'ai_batch_link_conflict', '同一批次此前关联的子项列表与本次不一致', {
          batch_id: batchId,
          stored_sub_item_ids: stored,
          incoming_sub_item_ids: targetIds,
        });
      }
    }
  } else {
    const existingLink = db.prepare(`SELECT receipt_id FROM purchase_receipt_ai_links WHERE receipt_id = ? AND batch_id = ?`).get(receiptId, batchId);
    if (!existingLink) {
      db.prepare(
        `INSERT INTO purchase_receipt_ai_links (receipt_id, owner_id, batch_id, sub_item_ids_json, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?)`,
      ).run(receiptId, ownerId, batchId, JSON.stringify(targetIds), now, now);
    }
  }
  const targetSet = new Set(targetIds);
  const items = all.filter((i) => targetSet.has(i.sub_item_id));
  const committedTransactionIds: { sub_item_id: string; transaction_id: string }[] = [];
  for (const it of items) {
    if (it.action_type === 'transaction' && it.status === 'committed' && it.result_id) {
      committedTransactionIds.push({ sub_item_id: it.sub_item_id, transaction_id: it.result_id });
    }
  }
  return { batchId, targetIds, items, committedTransactionIds };
}

function aiPantryName(it: InboxRow): string {
  try {
    const f = JSON.parse(it.fields_json) as Record<string, unknown>;
    const n = f.name ?? f.title ?? it.title;
    if (typeof n === 'string' && n.trim() !== '') return n.trim();
  } catch {
    /* ignore */
  }
  return it.title.trim();
}

/**
 * AI 批次此前已通过 ai-inbox 直接落库的冰箱项，没有 `小票:<receipt_id>` 备注标记；
 * 这里把它们「领养」进本次小票（补上 marker），使 commitReceipt 的 pantry 步骤按既有规则 skipped_existing，不重复入库。
 */
function adoptAiPantryRows(db: Database.Database, ownerId: string, receiptId: string, items: InboxRow[], now: string): Map<string, Row | null> {
  const before = new Map<string, Row | null>();
  const marker = `小票:${receiptId}`;
  for (const it of items) {
    if (it.action_type !== 'pantry' || it.status !== 'committed' || !it.result_id) continue;
    const cur = loadRow(db, 'pantry_items', it.result_id);
    if (!cur || cur.owner_id !== ownerId || cur.deleted_at) continue;
    before.set(it.result_id, cleanRow(cur));
    if (cur.note !== marker) {
      db.prepare(`UPDATE pantry_items SET note = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(marker, now, it.result_id, ownerId);
    }
  }
  return before;
}

/** 将本 receipt 已成功的 transaction / pantry 步骤回写到关联的 AI 子项（避免 AI 收件箱再提交一次）。 */
function syncAiItemsFromReceipt(
  db: Database.Database,
  ownerId: string,
  receiptId: string,
  binding: AiBinding,
  result: ReceiptCommitResult,
  now: string,
  journal: JournalCtx,
): void {
  const marker = `小票:${receiptId}`;
  const txnId = result.transaction.ok && result.transaction.id ? result.transaction.id : null;
  for (const it of binding.items) {
    if (it.action_type === 'transaction' && txnId) {
      if (it.status === 'committed' && it.result_id === txnId) continue;
      const cur = loadInboxRow(db, ownerId, it.batch_id, it.sub_item_id);
      if (!cur) continue;
      recordMutation(db, journal, 'ai_inbox_items', `${it.batch_id}/${it.sub_item_id}`, 'updated', cleanRow(cur), { ...cleanRow(cur), status: 'committed', result_id: txnId, committed_updated_at: now, last_error: null, updated_at: now } as Row, now);
      db.prepare(
        `UPDATE ai_inbox_items SET status = 'committed', result_id = ?, committed_updated_at = ?, last_error = NULL, updated_at = ?
          WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
      ).run(txnId, now, now, ownerId, it.batch_id, it.sub_item_id);
    } else if (it.action_type === 'pantry' && result.pantry.ok) {
      const name = aiPantryName(it);
      const row = db
        .prepare(`SELECT id FROM pantry_items WHERE owner_id = ? AND deleted_at IS NULL AND note = ? AND name = ? ORDER BY created_at ASC LIMIT 1`)
        .get(ownerId, marker, name) as { id: string } | undefined;
      if (!row) continue;
      if (it.status === 'committed' && it.result_id === row.id) continue;
      const cur = loadInboxRow(db, ownerId, it.batch_id, it.sub_item_id);
      if (!cur) continue;
      recordMutation(db, journal, 'ai_inbox_items', `${it.batch_id}/${it.sub_item_id}`, 'updated', cleanRow(cur), { ...cleanRow(cur), status: 'committed', result_id: row.id, committed_updated_at: now, last_error: null, updated_at: now } as Row, now);
      db.prepare(
        `UPDATE ai_inbox_items SET status = 'committed', result_id = ?, committed_updated_at = ?, last_error = NULL, updated_at = ?
          WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
      ).run(row.id, now, now, ownerId, it.batch_id, it.sub_item_id);
    }
  }
}

/* -------------------------------------------------------------------------- */
/* 购物计划匹配（纯函数部分）                                                   */
/* -------------------------------------------------------------------------- */

export type MatchOptions = { releaseAll?: boolean; releaseIds?: string[] };

export type PlannedOutcome = {
  id: string;
  shopping_item_id: string | null;
  title: string;
  qty_text: string | null;
  planned_qty: number;
  purchased_qty: number;
  substitute_qty: number;
  remaining_qty: number;
  status: 'bought' | 'partial' | 'remaining' | 'substitute';
  claim_released: boolean;
};

export type ExtraOutcome = { title: string; qty: number };

export type RunMatchPlan = {
  planned: PlannedOutcome[];
  extras: ExtraOutcome[];
};

function normTitle(s: string): string {
  return s.trim().toLowerCase().replace(/\s+/g, ' ');
}

/**
 * 把实际买到的小票行匹配到计划项：
 *  - 直接匹配：显式 shopping_item_id，或同名（trim/大小写/空白归一）；
 *  - 替代品：显式 substitute_for_shopping_item_id（其值可为计划项 id 或 shopping_item_id）；
 *  - 其余归为 extra（按标题聚合）。
 * 结果状态：full → bought（含替代品则 substitute）；0<已买<计划 → partial（保留剩余数量）；
 * 0 → remaining。剩余数量 >0 且请求释放认领时 claim_released=true。
 * 只按数量比较，不解析金额/重量/日期为钱。
 */
export function computeRunMatch(
  plannedItems: Array<Pick<RunItemRow, 'id' | 'shopping_item_id' | 'title' | 'qty_text' | 'planned_qty' | 'status'>>,
  lines: ActualLine[],
  opts: MatchOptions = {},
): RunMatchPlan {
  const planned = plannedItems.filter((p) => p.status !== 'extra');
  const byId = new Map<string, (typeof planned)[number]>();
  const byShopping = new Map<string, (typeof planned)[number]>();
  const byTitle = new Map<string, (typeof planned)[number]>();
  for (const p of planned) {
    byId.set(p.id, p);
    if (p.shopping_item_id) byShopping.set(p.shopping_item_id, p);
    const k = normTitle(p.title);
    if (!byTitle.has(k)) byTitle.set(k, p);
  }
  const acc = new Map<string, { direct: number; sub: number }>();
  for (const p of planned) acc.set(p.id, { direct: 0, sub: 0 });
  const extras = new Map<string, { title: string; qty: number }>();

  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (!line) continue;
    const title = line.title.trim();
    if (title === '') throw new HttpError(400, 'invalid_lines', `lines[${i}].title 必填`);
    const qty = Number(line.qty);
    if (!Number.isFinite(qty) || qty <= 0) throw new HttpError(400, 'invalid_qty', `lines[${i}].qty 必须为正数`);
    let hit: (typeof planned)[number] | undefined;
    let isSub = false;
    if (line.substitute_for_shopping_item_id) {
      hit = byShopping.get(line.substitute_for_shopping_item_id) ?? byId.get(line.substitute_for_shopping_item_id);
      if (!hit) {
        throw new HttpError(400, 'unknown_run_item', `lines[${i}].substitute_for_shopping_item_id 不在本次购物计划中`, {
          shopping_item_id: line.substitute_for_shopping_item_id,
        });
      }
      isSub = true;
    } else if (line.shopping_item_id) {
      hit = byShopping.get(line.shopping_item_id) ?? byId.get(line.shopping_item_id);
      if (!hit) {
        throw new HttpError(400, 'unknown_run_item', `lines[${i}].shopping_item_id 不在本次购物计划中`, {
          shopping_item_id: line.shopping_item_id,
        });
      }
    } else {
      hit = byTitle.get(normTitle(title));
    }
    if (hit) {
      const a = acc.get(hit.id);
      if (a) {
        if (isSub) a.sub += qty;
        else a.direct += qty;
      }
    } else {
      const key = normTitle(title);
      const prev = extras.get(key);
      if (prev) prev.qty += qty;
      else extras.set(key, { title, qty });
    }
  }

  const releaseSet = new Set(opts.releaseIds ?? []);
  const plannedOut: PlannedOutcome[] = planned.map((p) => {
    const a = acc.get(p.id) ?? { direct: 0, sub: 0 };
    const direct = roundQty(a.direct);
    const sub = roundQty(a.sub);
    const fulfilled = roundQty(direct + sub);
    const target = roundQty(Number(p.planned_qty) || 0);
    let status: PlannedOutcome['status'];
    let remaining = 0;
    if (fulfilled <= 0) {
      status = 'remaining';
      remaining = target;
    } else if (fulfilled + 1e-9 >= target) {
      status = sub > 0 ? 'substitute' : 'bought';
      remaining = 0;
    } else {
      status = 'partial';
      remaining = roundQty(target - fulfilled);
    }
    const release = remaining > 0 && (opts.releaseAll === true || (p.shopping_item_id !== null && releaseSet.has(p.shopping_item_id)) || releaseSet.has(p.id));
    return {
      id: p.id,
      shopping_item_id: p.shopping_item_id,
      title: p.title,
      qty_text: p.qty_text,
      planned_qty: target,
      purchased_qty: direct,
      substitute_qty: sub,
      remaining_qty: remaining,
      status,
      claim_released: release,
    };
  });

  return { planned: plannedOut, extras: [...extras.values()].map((e) => ({ title: e.title, qty: roundQty(e.qty) })) };
}

/* -------------------------------------------------------------------------- */
/* 运行匹配应用 + 补偿日志                                                     */
/* -------------------------------------------------------------------------- */

type JournalRunState = {
  shoppingBefore: Map<string, Row | null>;
  runItemBefore: Map<string, Row | null>;
};

function captureRunJournalState(db: Database.Database, plannedIds: string[], shoppingIds: string[]): JournalRunState {
  const shoppingBefore = new Map<string, Row | null>();
  const runItemBefore = new Map<string, Row | null>();
  for (const id of plannedIds) runItemBefore.set(id, loadCleanRow(db, 'purchase_run_items', id));
  for (const id of shoppingIds) shoppingBefore.set(id, loadRow(db, 'shopping_items', id) ? cleanRow(loadRow(db, 'shopping_items', id) ?? null) : null);
  return { shoppingBefore, runItemBefore };
}

/**
 * 应用匹配结果（会写 shopping_items 与 purchase_run_items）。
 *  - manual（submit-match）：markFullDone=true —— 满额项在这里置 is_done=1；
 *  - receipt commit：commitReceipt 的 shopping 步骤已把满额项置 is_done=1（markFullDone=false），
 *    这里只处理 partial/remaining 的剩余数量写回、认领释放与 run item/extra 行。
 *  - 所有 DB 变更由调用方的外层事务包裹；本函数只写 run items 与 shopping 行，不改 run 行。
 */
function applyRunPlan(
  db: Database.Database,
  ctx: JournalCtx,
  runId: string,
  ownerId: string,
  plan: RunMatchPlan,
  opts: { markFullDone: boolean; now: string },
): { shoppingIds: string[]; runItemIds: string[] } {
  const { now } = opts;
  const planned = plan.planned;
  const plannedIds = planned.map((p) => p.id);
  const shoppingIds = planned.map((p) => p.shopping_item_id).filter((x): x is string => !!x);
  const state = captureRunJournalState(db, plannedIds, shoppingIds);

  const updRunItem = db.prepare(
    `UPDATE purchase_run_items
        SET purchased_qty = ?, substitute_qty = ?, remaining_qty = ?, status = ?, claim_released = ?, updated_at = ?
      WHERE id = ? AND run_id = ?`,
  );
  const selShop = db.prepare(`SELECT id, owner_id, qty, is_done, claimed_by, deleted_at FROM shopping_items WHERE id = ?`);
  const doneShop = db.prepare(`UPDATE shopping_items SET is_done = 1, claimed_by = COALESCE(claimed_by, ?), updated_at = ? WHERE id = ? AND deleted_at IS NULL AND is_done = 0`);
  const partialShop = db.prepare(`UPDATE shopping_items SET qty = ?, claimed_by = CASE WHEN ? = 1 THEN NULL ELSE claimed_by END, updated_at = ? WHERE id = ? AND deleted_at IS NULL AND is_done = 0`);
  const releaseShop = db.prepare(`UPDATE shopping_items SET claimed_by = NULL, updated_at = ? WHERE id = ? AND deleted_at IS NULL AND is_done = 0`);

  for (const p of planned) {
    updRunItem.run(p.purchased_qty, p.substitute_qty, p.remaining_qty, p.status, p.claim_released ? 1 : 0, now, p.id, runId);
    if (!p.shopping_item_id) continue;
    const shop = selShop.get(p.shopping_item_id) as { id: string; owner_id: string; qty: string | null; is_done: number; claimed_by: string | null; deleted_at: string | null } | undefined;
    if (!shop || shop.deleted_at || shop.owner_id !== ownerId || shop.is_done === 1) continue;
    if (p.remaining_qty <= 0) {
      if (opts.markFullDone) doneShop.run(ownerId, now, shop.id);
    } else if (p.status === 'partial') {
      partialShop.run(qtyWithSuffix(p.remaining_qty, shop.qty), p.claim_released ? 1 : 0, now, shop.id);
    } else if (p.claim_released) {
      releaseShop.run(now, shop.id);
    }
  }

  const extraIds: string[] = [];
  const insExtra = db.prepare(
    `INSERT INTO purchase_run_items (id, run_id, owner_id, kind, shopping_item_id, title, qty_text, unit, planned_qty, purchased_qty, substitute_qty, remaining_qty, status, claim_released, claimed_by, created_at, updated_at)
     VALUES (?, ?, ?, 'extra', NULL, ?, ?, NULL, 0, ?, 0, 0, 'extra', 0, NULL, ?, ?)`,
  );
  for (const e of plan.extras) {
    const id = randomUUID();
    insExtra.run(id, runId, ownerId, e.title, formatQtyNumber(e.qty), e.qty, now, now);
    extraIds.push(id);
  }

  // 写补偿日志：shopping_items（仅变化行）+ purchase_run_items（更新 + 新建 extra）
  for (const sid of shoppingIds) {
    const before = state.shoppingBefore.get(sid) ?? null;
    const after = loadCleanRow(db, 'shopping_items', sid);
    if (!before && after) recordMutation(db, ctx, 'shopping_items', sid, 'created', null, after, now);
    else if (before && after && !sameRow(before, after)) recordMutation(db, ctx, 'shopping_items', sid, 'updated', before, after, now);
  }
  for (const rid of plannedIds) {
    const before = state.runItemBefore.get(rid) ?? null;
    const after = loadCleanRow(db, 'purchase_run_items', rid);
    if (before && after && !sameRow(before, after)) recordMutation(db, ctx, 'purchase_run_items', rid, 'updated', before, after, now);
  }
  for (const eid of extraIds) {
    const after = loadCleanRow(db, 'purchase_run_items', eid);
    if (after) recordMutation(db, ctx, 'purchase_run_items', eid, 'created', null, after, now);
  }
  return { shoppingIds, runItemIds: [...plannedIds, ...extraIds] };
}

/* -------------------------------------------------------------------------- */
/* 小票预览                                                                    */
/* -------------------------------------------------------------------------- */

export type PurchasePreviewResult = {
  receipt_id: string;
  saved: boolean;
  idempotent: boolean;
  draft: boolean;
  ok: boolean;
  issues: PurchaseIssue[];
  warnings: string[];
  amounts: AmountValidation;
  payload: PurchasePayload;
  payload_hash: string;
  steps: ReceiptStep[];
  version: number | null;
  status: string | null;
  transaction_candidates: Array<TxnCandidate & { claimed_by_receipt_id: string | null; selectable: boolean }>;
  pending_payment_events: Array<{
    id: string;
    amount_cents: number;
    occurred_at: string;
    merchant: string | null;
    transaction_no: string | null;
  }>;
  /** true = 提交时必须带显式 transaction_choice（关联原账 / 这是另一笔 / 稍后核对），不会自动关联。 */
  transaction_choice_required: boolean;
  /**
   * B1 关联纯规则的预览结果（与提交层同一口径；additive，不改变既有字段语义）：
   * - decision='reuse'：提交将复用 transactionId（可信关系：AI 唯一已落账 / 本人已 resolved 绑定事件 / 可信渠道交易号唯一匹配同号原账）；
   * - decision='create'：提交将新建；
   * - decision='needs_confirmation'：无可靠编号，candidates 为同日同额候选，必须带显式 transaction_choice（'new' 或 { transaction_id }），不会自动关联；
   * - decision='conflict'：可信关系不符或被占用，differences / conflicts 说明原因；此情形 transaction_choice_required=false，
   *   因为提交会直接 409（association_conflict / transaction_already_linked），不能用「选择另一笔」绕过。
   */
  transaction_association: AssociationResult;
  receipt: PurchaseReceiptView | null;
  ai_batch: { batch_id: string; items: Array<{ sub_item_id: string; action_type: string; title: string; status: string; result_id: string | null }> } | null;
  run: { id: string; status: string; version: number } | null;
};

export function previewPurchaseReceipt(db: Database.Database, member: PurchaseMember, rawBody: unknown): PurchasePreviewResult {
  ensurePurchaseFlowSchema(db);
  const raw = asRecord(rawBody);
  const receiptId = requireReceiptId(raw.receipt_id);
  const existing = loadReceipt(db, receiptId);
  if (existing && existing.owner_id !== member.id) {
    throw new HttpError(409, 'receipt_conflict', '该小票凭证 receipt_id 已被其他成员占用');
  }
  const payload = normalizePurchasePayload(rawBody, { defaultOccurredAt: existing?.occurred_at });
  const hash = computePayloadHash(payload);
  if (existing && existing.payload_hash !== hash) {
    const diffs = diffPurchasePayloads(parsePayloadOf(existing), payload);
    throw new HttpError(409, 'receipt_payload_conflict', '同一 receipt_id 的小票内容与首次提交不一致', {
      receipt_id: receiptId,
      differences: diffs,
    });
  }
  const validation = validatePurchaseAmounts(payload);
  const wantDraft = raw.save_draft === true || raw.draft === true;
  let row = existing;
  let saved = false;
  if (!row && wantDraft) {
    const now = nowIso();
    db.prepare(
      `INSERT INTO purchase_receipts
         (receipt_id, owner_id, status, version, payload_json, payload_hash, paid_cents, subtotal_cents, discount_cents, surcharge_cents,
          merchant, occurred_at, occurred_date_bj, run_id, ai_batch_id, validation_json, created_at, updated_at)
       VALUES (?, ?, 'draft', 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      receiptId,
      member.id,
      JSON.stringify(payload),
      hash,
      payload.paid_cents,
      payload.subtotal_cents,
      payload.discount_cents,
      payload.surcharge_cents,
      payload.merchant,
      payload.occurred_at,
      beijingDayOfIso(payload.occurred_at),
      payload.run_id,
      payload.ai_batch_id,
      JSON.stringify(validation),
      now,
      now,
    );
    row = loadReceipt(db, receiptId);
    saved = true;
  }
  if (existing) saved = true;

  const claimedMap = txnClaimedByOtherReceipts(db, member.id, receiptId);
  const candidates = listSameAmountDayTxns(db, member.id, payload.paid_cents, beijingDayOfIso(payload.occurred_at))
    .map((c) => ({
      ...c,
      claimed_by_receipt_id: claimedMap.get(c.id) ?? null,
      selectable: !claimedMap.has(c.id),
    }));
  const events = pendingPaymentEventsFor(db, member.id, payload.paid_cents, beijingDayOfIso(payload.occurred_at));

  let aiBatch: PurchasePreviewResult['ai_batch'] = null;
  if (payload.ai_batch_id) {
    const batch = db.prepare(`SELECT id, owner_id FROM ai_inbox_batches WHERE id = ?`).get(payload.ai_batch_id) as { id: string; owner_id: string } | undefined;
    if (batch && batch.owner_id === member.id) {
      const items = loadAiBatchItems(db, member.id, payload.ai_batch_id).map((i) => ({
        sub_item_id: i.sub_item_id,
        action_type: i.action_type,
        title: i.title,
        status: i.status,
        result_id: i.result_id,
      }));
      aiBatch = { batch_id: payload.ai_batch_id, items };
    }
  }
  let run: PurchasePreviewResult['run'] = null;
  if (payload.run_id) {
    const r = loadRun(db, payload.run_id);
    if (r && r.owner_id === member.id) run = { id: r.id, status: r.status, version: r.version };
  }

  // 是否需要用户显式选择：与提交层同一口径，统一交给 lib/receipt-association.ts 的纯规则判断。
  // 可信关系：AI 已落账的唯一一笔交易 / 本人已 resolved 的绑定事件 / 绑定事件带可信渠道交易号且恰好匹配唯一候选。
  const aiCommittedTxnIds = aiBatch
    ? [...new Set(aiBatch.items.filter((i) => i.action_type === 'transaction' && i.status === 'committed' && i.result_id).map((i) => i.result_id as string))]
    : [];
  const previewBoundEvent = payload.matched_payment_event_id ? loadRow(db, 'payment_events', payload.matched_payment_event_id) : undefined;
  const previewBoundOwned = !!previewBoundEvent && previewBoundEvent.owner_id === member.id && !previewBoundEvent.deleted_at;
  const previewAssoc = associateVoucher(db, purchaseAssociationVoucher(db, member.id, receiptId, payload, aiCommittedTxnIds));
  let transactionChoiceRequired: boolean;
  if (previewAssoc.decision === 'needs_confirmation') {
    transactionChoiceRequired = true;
  } else if (previewAssoc.decision === 'conflict') {
    // 可信关系与候选不符 / 原账被占用：提交时会返回差异，不由「选择关联哪一笔」解决
    transactionChoiceRequired = false;
  } else if (previewAssoc.decision === 'create') {
    // 新建：没有绑定本人事件、但存在同日同额待核对支付事件时仍需用户确认（“这是另一笔”）
    transactionChoiceRequired = !previewBoundOwned && events.length > 0;
  } else {
    transactionChoiceRequired = false;
  }

  return {
    receipt_id: receiptId,
    saved,
    idempotent: !!existing,
    draft: row ? row.status === 'draft' : false,
    ok: validation.ok,
    issues: validation.issues,
    warnings: validation.warnings,
    amounts: validation,
    payload,
    payload_hash: hash,
    steps: [...RECEIPT_STEPS],
    version: row?.version ?? null,
    status: row?.status ?? null,
    transaction_candidates: candidates,
    pending_payment_events: events,
    transaction_choice_required: transactionChoiceRequired,
    transaction_association: previewAssoc,
    receipt: existing ? buildReceiptView(db, existing) : null,
    ai_batch: aiBatch,
    run,
  };
}

/* -------------------------------------------------------------------------- */
/* 提交小票                                                                    */
/* -------------------------------------------------------------------------- */

function yuanItems(payload: PurchasePayload) {
  return payload.items.map((it) => ({
    name: it.name,
    qty: it.qty,
    unit: it.unit,
    unit_price: it.unit_price_cents === null ? null : it.unit_price_cents / 100,
    line_total: it.line_total_cents === null ? null : it.line_total_cents / 100,
    is_food: it.is_food,
    est_shelf_days: it.est_shelf_days,
    selected: it.selected,
    save_pantry: it.save_pantry,
    record_price: it.record_price,
    price_note: it.price_note,
    discount_allocated: it.discount_allocated,
    category: it.category,
  }));
}

/**
 * 与 receipt-commit 约定的交易关联选择（仅在用户显式选择、且没有可信支付事件/ AI 已确认关系时透传）：
 *   { action: 'link', transaction_id } = 关联原账；{ action: 'new' } = 这是另一笔；{ action: 'skip' } = 暂不处理交易。
 */
export type ReceiptAssociationInput =
  | { action: 'link'; transaction_id: string }
  | { action: 'new' }
  | { action: 'skip' };

/** 唯一一次「分 → 元」换算；subtotal 纳入 surcharge 使既有 commitReceipt 的等式告警保持成立。 */
export function buildReceiptYuanPayload(
  payload: PurchasePayload,
  matchedShoppingIds: string[],
  steps: ReceiptStep[],
  association?: ReceiptAssociationInput,
): Record<string, unknown> {
  const subtotalYuan = payload.subtotal_cents === null ? null : (payload.subtotal_cents + payload.surcharge_cents) / 100;
  return {
    receipt_id: payload.receipt_id,
    merchant: payload.merchant,
    occurred_at: payload.occurred_at,
    subtotal: subtotalYuan,
    discount: payload.discount_cents / 100,
    paid_amount: payload.paid_cents / 100,
    items: yuanItems(payload),
    matched_payment_event_id: payload.matched_payment_event_id,
    matched_shopping_ids: matchedShoppingIds,
    receipt_url: payload.receipt_url,
    note: payload.note,
    category: payload.category,
    ...(association ? { association } : {}),
    steps,
  };
}

function hideCandidates(db: Database.Database, ids: string[]): string[] {
  const upd = db.prepare(`UPDATE transactions SET confirm_status = 'pending' WHERE id = ? AND owner_id IS NOT NULL AND confirm_status = 'confirmed'`);
  const hidden: string[] = [];
  for (const id of ids) {
    const info = upd.run(id);
    if (info.changes > 0) hidden.push(id);
  }
  return hidden;
}

function restoreHiddenCandidates(db: Database.Database, ids: string[]): void {
  const upd = db.prepare(`UPDATE transactions SET confirm_status = 'confirmed' WHERE id = ?`);
  for (const id of ids) upd.run(id);
}

type SuppressedEvent = { id: string; status: string };

/**
 * 在本次提交期间临时让「同日同额待核对支付事件」不满足 commitReceipt 的自动匹配条件
 * （status IN pending/recorded）。用户选择「这是另一笔」或显式关联某笔原账时，绝不能顺带把
 * 一笔待核对支付事件自动吸收进本次入账。提交结束（无论成功失败）立即恢复原状态，不产生净变更；
 * 显式绑定 matched_payment_event_id 时不需要也不能调用本函数。
 */
function suppressPendingEventsForCommit(db: Database.Database, events: Array<{ id: string }>): SuppressedEvent[] {
  const sel = db.prepare(`SELECT id, status FROM payment_events WHERE id = ? AND owner_id IS NOT NULL`);
  const upd = db.prepare(`UPDATE payment_events SET status = 'ignored' WHERE id = ? AND status IN ('pending', 'recorded')`);
  const suppressed: SuppressedEvent[] = [];
  for (const e of events) {
    const row = sel.get(e.id) as { id: string; status: string } | undefined;
    if (!row) continue;
    const info = upd.run(row.id);
    if (info.changes > 0) suppressed.push({ id: row.id, status: row.status });
  }
  return suppressed;
}

function restoreSuppressedEvents(db: Database.Database, suppressed: SuppressedEvent[]): void {
  const upd = db.prepare(`UPDATE payment_events SET status = ? WHERE id = ? AND status = 'ignored'`);
  for (const e of suppressed) upd.run(e.status, e.id);
}

function actualLinesFromPayloadItems(payload: PurchasePayload): ActualLine[] {
  const out: ActualLine[] = [];
  for (const it of payload.items) {
    out.push({
      title: it.name,
      qty: parseQtyNumber(it.qty, 1),
      shopping_item_id: it.shopping_item_id,
      substitute_for_shopping_item_id: it.substitute_for_shopping_item_id,
    });
  }
  return out;
}

function canonicalActualLines(raw: unknown): ActualLine[] {
  if (!Array.isArray(raw)) throw new HttpError(400, 'invalid_lines', 'lines 必须为数组');
  if (raw.length > 500) throw new HttpError(400, 'invalid_lines', 'lines 最多 500 条');
  return raw.map((r, i) => {
    if (r === null || typeof r !== 'object' || Array.isArray(r)) throw new HttpError(400, 'invalid_lines', `lines[${i}] 必须为对象`);
    const o = r as Record<string, unknown>;
    const title = typeof o.title === 'string' ? o.title.trim() : typeof o.name === 'string' ? o.name.trim() : '';
    if (title === '') throw new HttpError(400, 'invalid_lines', `lines[${i}].title 必填`);
    if (title.length > 120) throw new HttpError(400, 'invalid_lines', `lines[${i}].title 过长`);
    const qty = parseLineQty(o.qty, `lines[${i}]`);
    const sid = typeof o.shopping_item_id === 'string' && o.shopping_item_id.trim() !== '' ? o.shopping_item_id.trim() : null;
    const sub = typeof o.substitute_for_shopping_item_id === 'string' && o.substitute_for_shopping_item_id.trim() !== ''
      ? o.substitute_for_shopping_item_id.trim()
      : null;
    return { title, qty, shopping_item_id: sid, substitute_for_shopping_item_id: sub };
  });
}

function computeMatchHash(runId: string, receiptId: string | null, releaseAll: boolean, releaseItemIds: string[], lines: ActualLine[]): string {
  return sha256(
    JSON.stringify({
      run_id: runId,
      receipt_id: receiptId,
      release_remaining_claims: releaseAll,
      release_item_ids: [...releaseItemIds].sort(),
      lines: lines.map((l) => ({
        title: l.title,
        qty: roundQty(l.qty),
        shopping_item_id: l.shopping_item_id,
        substitute_for_shopping_item_id: l.substitute_for_shopping_item_id,
      })),
    }),
  );
}

export function commitPurchaseReceipt(
  db: Database.Database,
  member: PurchaseMember,
  rawBody: unknown,
): PurchaseReceiptView & { idempotent: boolean; deferred?: boolean } {
  ensurePurchaseFlowSchema(db);
  const raw = asRecord(rawBody);
  const receiptId = requireReceiptId(raw.receipt_id);
  const requestedSteps = parseRequestedSteps(raw.steps);
  const choice = parseTransactionChoice(raw.transaction_choice);

  const existingBefore = loadReceipt(db, receiptId);
  if (existingBefore && existingBefore.owner_id !== member.id) {
    throw new HttpError(409, 'receipt_conflict', '该小票凭证 receipt_id 已被其他成员占用');
  }
  const payload = normalizePurchasePayload(rawBody, { defaultOccurredAt: existingBefore?.occurred_at });
  const hash = computePayloadHash(payload);
  if (existingBefore) {
    if (existingBefore.payload_hash !== hash) {
      const diffs = diffPurchasePayloads(parsePayloadOf(existingBefore), payload);
      throw new HttpError(409, 'receipt_payload_conflict', '同一 receipt_id 的小票内容与首次提交不一致', {
        receipt_id: receiptId,
        differences: diffs,
      });
    }
    if (existingBefore.status === 'undone') {
      throw new HttpError(409, 'receipt_undone', '该小票已整体撤销，不能再次提交；请新建 receipt_id', { receipt_id: receiptId });
    }
  }
  const validation = validatePurchaseAmounts(payload);
  if (!validation.ok) {
    const first = validation.issues[0];
    throw new HttpError(400, 'amount_mismatch', first ? first.message : '小票金额不一致', {
      receipt_id: receiptId,
      ...validation,
    });
  }
  if (existingBefore) {
    const prevSteps = loadStepRows(db, receiptId);
    const undoneSteps = RECEIPT_STEPS.filter((s) => prevSteps.get(s)?.status === 'undone');
    if (undoneSteps.length > 0) {
      throw new HttpError(409, 'receipt_has_undone_steps', '该小票已有撤销步骤，不能继续提交；请新建 receipt_id', {
        receipt_id: receiptId,
        undone_steps: undoneSteps,
      });
    }
  }

  return db.transaction(() => {
    const now = nowIso();
    let row = loadReceipt(db, receiptId);
    const existedBefore = !!row;
    if (row) {
      if (row.owner_id !== member.id) throw new HttpError(409, 'receipt_conflict', '该小票凭证 receipt_id 已被其他成员占用');
      if (row.payload_hash !== hash) {
        const diffs = diffPurchasePayloads(parsePayloadOf(row), payload);
        throw new HttpError(409, 'receipt_payload_conflict', '同一 receipt_id 的小票内容与首次提交不一致', {
          receipt_id: receiptId,
          differences: diffs,
        });
      }
    } else {
      db.prepare(
        `INSERT INTO purchase_receipts
           (receipt_id, owner_id, status, version, payload_json, payload_hash, paid_cents, subtotal_cents, discount_cents, surcharge_cents,
            merchant, occurred_at, occurred_date_bj, run_id, ai_batch_id, validation_json, created_at, updated_at)
         VALUES (?, ?, 'draft', 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      ).run(
        receiptId,
        member.id,
        JSON.stringify(payload),
        hash,
        payload.paid_cents,
        payload.subtotal_cents,
        payload.discount_cents,
        payload.surcharge_cents,
        payload.merchant,
        payload.occurred_at,
        beijingDayOfIso(payload.occurred_at),
        payload.run_id,
        payload.ai_batch_id,
        JSON.stringify(validation),
        now,
        now,
      );
      row = loadReceipt(db, receiptId);
      if (!row) throw new Error('purchase_receipts 写入失败');
    }
    db.prepare(`UPDATE purchase_receipts SET validation_json = ?, updated_at = ? WHERE receipt_id = ?`).run(JSON.stringify(validation), now, receiptId);

    // 「稍后核对」：本次只保存/校验小票草稿，不调用入账引擎，不写账本、清单、食材、价格与 AI 子项。
    // 这样用户之后补充支付事件绑定或选择原账时，不会撞上 commitReceipt 首次提交的 payload 哈希锁。
    if (choice.mode === 'later') {
      const progressedSteps = [...loadStepRows(db, receiptId).values()].filter((s) => s.status === 'ok' || s.status === 'failed');
      if (progressedSteps.length > 0) {
        // 已有入账（或失败重试中）步骤的小票不能再退回「稍后核对」，否则会把半提交小票当草稿返回。
        throw new HttpError(409, 'receipt_in_progress', '该小票已有入账步骤，不能改为稍后核对；请继续原提交或先撤销', {
          receipt_id: receiptId,
          steps: progressedSteps.map((s) => s.step),
        });
      }
      const draftFresh = loadReceipt(db, receiptId);
      if (!draftFresh) throw new Error('purchase_receipts 读取失败');
      return { ...buildReceiptView(db, draftFresh), idempotent: existedBefore, deferred: true };
    }

    const prevSteps = loadStepRows(db, receiptId);
    const transactionAlreadyOk = prevSteps.get('transaction')?.status === 'ok';
    const txRequested = requestedSteps.includes('transaction');
    const shoppingRequested = requestedSteps.includes('shopping');

    /* ---------- 1) AI 批次绑定（先校验，失败整体回滚） ---------- */
    let aiBinding: AiBinding | null = null;
    if (payload.ai_batch_id) {
      aiBinding = bindAiBatch(db, member.id, receiptId, payload.ai_batch_id, payload.ai_sub_item_ids, now);
    }

    /* ---------- 2) 购物计划校验 / 匹配计划 ---------- */
    let runRow: RunRow | null = null;
    let runPlan: RunMatchPlan | null = null;
    let runLines: ActualLine[] = [];
    let runReleaseAll = false;
    let runReleaseIds: string[] = [];
    if (payload.run_id) {
      const r = loadRun(db, payload.run_id);
      if (!r || r.owner_id !== member.id || !r.instance_id || r.instance_id !== currentInstanceId(db)) {
        throw new HttpError(404, 'run_not_found', '购物计划不存在或无权访问');
      }
      if (r.status === 'undone') throw new HttpError(409, 'run_undone', '购物计划已撤销，不能关联小票', { run_id: r.id });
      if (r.status === 'matched' && r.receipt_id !== receiptId) {
        throw new HttpError(409, 'run_not_open', '购物计划已匹配其他小票或已提交实际清单；如需重新关联请先撤销', {
          run_id: r.id,
          receipt_id: r.receipt_id ?? null,
          status: r.status,
        });
      }
      if (r.receipt_id && r.receipt_id !== receiptId) {
        throw new HttpError(409, 'run_linked_other_receipt', '该购物计划已关联另一张小票', { run_id: r.id, receipt_id: r.receipt_id });
      }
      if (row.run_id && row.run_id !== r.id) {
        throw new HttpError(409, 'receipt_run_conflict', '该小票已关联另一份购物计划', { run_id: row.run_id });
      }
      runRow = r;
      if (r.status === 'open' && shoppingRequested) {
        const runItems = loadRunItems(db, r.id);
        runLines = actualLinesFromPayloadItems(payload);
        runReleaseAll = payload.release_remaining_claims;
        runReleaseIds = payload.release_item_ids;
        runPlan = computeRunMatch(
          runItems.filter((i) => i.kind === 'planned'),
          runLines,
          { releaseAll: runReleaseAll, releaseIds: runReleaseIds },
        );
      }
      // 关联（登记）；真正 status=matched 在步骤成功后写
      if (!r.receipt_id) db.prepare(`UPDATE purchase_runs SET receipt_id = ?, updated_at = ? WHERE id = ?`).run(receiptId, now, r.id);
      if (row.run_id !== r.id) db.prepare(`UPDATE purchase_receipts SET run_id = ?, updated_at = ? WHERE receipt_id = ?`).run(r.id, now, receiptId);
    }

    const runFullShoppingIds = runPlan ? runPlan.planned.filter((p) => p.remaining_qty <= 0 && p.shopping_item_id).map((p) => p.shopping_item_id as string) : [];
    // 重放 / 失败后重试（run 已是 matched，runPlan 为 null）：从已落库的 run items 还原首次提交时
    // 由「买齐的 planned 项」推导出的 matched_shopping_ids，保证传给 commitReceipt 的 payload 与首次完全一致。
    const runAlreadyMatchedIds = runRow && !runPlan && runRow.status === 'matched' && runRow.receipt_id === receiptId
      ? loadRunItems(db, runRow.id)
          .filter((i) => i.kind === 'planned' && (i.status === 'bought' || i.status === 'substitute') && Number(i.remaining_qty) <= 0 && i.shopping_item_id)
          .map((i) => i.shopping_item_id as string)
      : [];
    const matchedShoppingIds = [...new Set([...payload.matched_shopping_ids, ...runFullShoppingIds, ...runAlreadyMatchedIds])];
    ensureMatchedShoppingIdsValid(db, member.id, matchedShoppingIds);

    /* ---------- 3) 快照 before（用于补偿日志） ---------- */
    const journalBase: JournalCtx = { ownerId: member.id, receiptId, runId: null, step: '' };
    const shoppingWatch = new Set<string>(matchedShoppingIds);
    if (runPlan) {
      for (const p of runPlan.planned) if (p.shopping_item_id) shoppingWatch.add(p.shopping_item_id);
    }
    const shopBefore = new Map<string, Row | null>();
    for (const id of shoppingWatch) shopBefore.set(id, loadCleanRow(db, 'shopping_items', id));

    const txCandidates = listSameAmountDayTxns(db, member.id, payload.paid_cents, beijingDayOfIso(payload.occurred_at));
    const claimedByOther = txnClaimedByOtherReceipts(db, member.id, receiptId);
    const txnBefore = new Map<string, Row | null>();
    for (const c of txCandidates) txnBefore.set(c.id, loadCleanRow(db, 'transactions', c.id));
    if (payload.matched_payment_event_id) {
      const ev = loadRow(db, 'payment_events', payload.matched_payment_event_id);
      if (ev && typeof ev.linked_txn_id === 'string' && ev.linked_txn_id) {
        if (!txnBefore.has(ev.linked_txn_id)) txnBefore.set(ev.linked_txn_id, loadCleanRow(db, 'transactions', ev.linked_txn_id));
      }
    }
    // 只有用户显式绑定的支付事件才算可靠关系；不再预选「第一笔待核对支付事件」去自动关联。
    const eventIdForUndo: string | null = payload.matched_payment_event_id ?? null;
    const eventBefore = eventIdForUndo ? loadCleanRow(db, 'payment_events', eventIdForUndo) : null;

    /* ---------- 4) 同额交易隔离决策（仅当 transaction 步骤本次要执行） ----------
     * 原则：没有任何可靠关系（显式选定的原账 / 显式绑定的支付事件 / AI 收件箱已落账交易）时，
     * 即使只剩一笔同日同额候选或待核对支付事件，也不自动关联，而是 409 返回候选让用户明确选择：
     *   {transaction_id} = 关联原账；'new' = 这是另一笔；'later' = 稍后核对（已在上方提前返回）。
     * 「这是另一笔」和「关联原账」期间临时屏蔽待核对支付事件，避免 commitReceipt 内部自动吸收。
     */
    let hiddenIds: string[] = [];
    let suppressedEvents: SuppressedEvent[] = [];
    /** 共用关联规则判定为「可信复用」的原账 id（由下面的关联决策写入，供透传给 commitReceipt）。 */
    let autoLinkTxnId: string | null = null;
    let operationError: unknown = null;
    let result: ReceiptCommitResult | null = null;
    let aiPantryBefore: Map<string, Row | null> = new Map();
    try {
      if (txRequested && !transactionAlreadyOk) {
        const aiTxnIds = aiBinding ? aiBinding.committedTransactionIds : [];
        const aiTargetIds = [...new Set(aiTxnIds.map((x) => x.transaction_id))];
        const boundEvent = payload.matched_payment_event_id ? loadRow(db, 'payment_events', payload.matched_payment_event_id) : undefined;
        const boundEventOwned = !!boundEvent && boundEvent.owner_id === member.id && !boundEvent.deleted_at;
        const boundEventResolvedTxnId =
          boundEventOwned && boundEvent.status === 'resolved' && typeof boundEvent.linked_txn_id === 'string' && boundEvent.linked_txn_id
            ? boundEvent.linked_txn_id
            : null;
        const boundEventPending = boundEventOwned && (boundEvent.status === 'pending' || boundEvent.status === 'recorded');
        const unclaimed = txCandidates.filter((c) => !claimedByOther.has(c.id));
        const pendingEvents = pendingPaymentEventsFor(db, member.id, payload.paid_cents, beijingDayOfIso(payload.occurred_at));
        const candidateError = (assoc?: AssociationResult): HttpError => {
          const candidateList: Array<Record<string, unknown>> = assoc
            ? assoc.candidates.map((c) => ({
                transaction_id: c.transaction_id,
                id: c.transaction_id,
                occurred_at: c.occurred_at,
                note: c.note,
                counterparty: c.counterparty ?? null,
                claimed_by_receipt_id: null,
              }))
            : unclaimed.map((c) => ({
                transaction_id: c.id,
                id: c.id,
                occurred_at: c.occurred_at,
                note: c.note,
                counterparty: c.counterparty ?? null,
                claimed_by_receipt_id: null,
              }));
          return new HttpError(
            409,
            'receipt_transaction_candidates',
            candidateList.length + pendingEvents.length > 1
              ? '存在同额同日的交易候选或待核对支付事件，无法自动判断是否同一笔；请明确选择关联原账、这是另一笔或稍后核对'
              : '有一笔同额同日的交易候选或待核对支付事件，系统不会自动关联；请明确选择关联原账、这是另一笔或稍后核对',
            {
              receipt_id: receiptId,
              candidates: candidateList,
              pending_payment_events: pendingEvents,
              choices: {
                link_existing: "transaction_choice: { transaction_id: '<候选 transaction_id>' }（关联原账）",
                another: "transaction_choice: 'new'（这是另一笔，新建交易）",
                later: "transaction_choice: 'later'（稍后核对，本次不入账）",
              },
              hint: "请明确选择：关联原账 / 这是另一笔('new') / 稍后核对('later')；金额日期相同本身不构成自动关联授权",
            },
          );
        };
        const requireLinkCandidate = (transactionId: string): TxnCandidate => {
          const target = txCandidates.find((c) => c.id === transactionId);
          if (!target) {
            // 指定了不可用的交易编号：返回与候选的差异（不修改任何交易/小票），而不是静默落到新建或别的流水
            const chosenRow = loadRow(db, 'transactions', transactionId);
            const differences: Array<Record<string, unknown>> = [];
            if (!chosenRow || chosenRow.owner_id !== member.id) {
              differences.push({ field: 'transaction_id', chosen: transactionId, reason: 'not_found_or_not_owned' });
            } else {
              if (chosenRow.deleted_at) differences.push({ field: 'deleted_at', chosen: chosenRow.deleted_at, expected: null });
              if (chosenRow.type !== 'expense') differences.push({ field: 'type', chosen: chosenRow.type, expected: 'expense' });
              if (chosenRow.kind !== 'payment' && chosenRow.kind !== 'auto_debit') {
                differences.push({ field: 'kind', chosen: chosenRow.kind, expected: ['payment', 'auto_debit'] });
              }
              if (chosenRow.confirm_status !== 'confirmed') {
                differences.push({ field: 'confirm_status', chosen: chosenRow.confirm_status, expected: 'confirmed' });
              }
              const chosenCents = Math.round(Number(chosenRow.amount) * 100);
              if (chosenCents !== payload.paid_cents) {
                differences.push({ field: 'amount_cents', chosen: chosenCents, expected: payload.paid_cents });
              }
              const chosenDay = beijingDayOfIso(String(chosenRow.occurred_at ?? ''));
              const expectedDay = beijingDayOfIso(payload.occurred_at);
              if (chosenDay !== expectedDay) differences.push({ field: 'occurred_date_bj', chosen: chosenDay, expected: expectedDay });
            }
            throw new HttpError(400, 'invalid_transaction_choice', 'transaction_choice 指定的交易不在同成员、同额、同日、已确认的可关联支出候选中（未关联、未覆盖）', {
              transaction_id: transactionId,
              candidates: unclaimed.map((c) => ({ transaction_id: c.id, occurred_at: c.occurred_at })),
              differences,
            });
          }
          const claimedBy = claimedByOther.get(target.id);
          if (claimedBy) {
            throw new HttpError(409, 'transaction_already_linked', '该交易已被另一张仍有效的小票占用，不能再次关联（原账未被覆盖）', {
              transaction_id: target.id,
              linked_receipt_id: claimedBy,
              differences: [{ field: 'txn_id', chosen: target.id, occupied_by: claimedBy }],
            });
          }
          return target;
        };
        const associationConflict = (linkedTxnId: string, explicitChoice: string): HttpError =>
          new HttpError(409, 'transaction_association_conflict', '支付事件已关联的原账与 transaction_choice 不一致；保留原关联，不覆盖', {
            receipt_id: receiptId,
            matched_payment_event_id: payload.matched_payment_event_id,
            payment_event_linked_transaction_id: linkedTxnId,
            transaction_choice: explicitChoice,
            differences: [
              { field: 'transaction_choice', chosen: explicitChoice, expected: linkedTxnId },
              { field: 'payment_event.linked_txn_id', chosen: linkedTxnId, expected: explicitChoice },
            ],
          });

        // ---- B1：关联判断统一交给 lib/receipt-association.ts 的纯规则（与支付事件 / 账单导入 / 旧扫描 / AI 收件箱同源）----
        const associationChoice: AssociationChoice | null =
          choice.mode === 'link' ? { action: 'link', transactionId: choice.transaction_id } : choice.mode === 'new' ? { action: 'new' } : null;
        const assoc = associateVoucher(db, purchaseAssociationVoucher(db, member.id, receiptId, payload, aiTargetIds, associationChoice));

        // 绑定事件不存在 / 属于他人 / 已忽略 / 状态不可用：沿用 commitReceipt 的既有校验报错，不自动关联任何东西
        const deferBoundEventError =
          !!payload.matched_payment_event_id && aiTargetIds.length === 0 && !boundEventResolvedTxnId && !boundEventPending;

        // 旧契约适配：把共用规则的冲突翻译为原有错误码与字段（只读核对，不新增写操作、不覆盖原账）
        const conflictError = (result: AssociationResult): HttpError => {
          const occupied = result.conflicts.find((c) => c.code === 'transaction_occupied');
          if (aiTargetIds.length > 0) {
            // AI 收件箱此前已直接落账的交易：已确认的凭证关系，必须领养它，不能另建/另链
            if (occupied && occupied.transactionId && claimedByOther.has(occupied.transactionId)) {
              const claimedBy = claimedByOther.get(occupied.transactionId);
              return new HttpError(409, 'transaction_already_linked', 'AI 收件箱已落账的原账已被另一张仍有效的小票占用，不能覆盖', {
                transaction_id: occupied.transactionId,
                linked_receipt_id: claimedBy,
                differences: [{ field: 'txn_id', chosen: occupied.transactionId, occupied_by: claimedBy }],
              });
            }
            if (boundEventResolvedTxnId && !aiTargetIds.includes(boundEventResolvedTxnId)) {
              return associationConflict(boundEventResolvedTxnId, aiTargetIds.join(','));
            }
            if (choice.mode === 'new' || (choice.mode === 'link' && !aiTargetIds.includes(choice.transaction_id))) {
              return new HttpError(409, 'ai_txn_already_committed', 'AI 收件箱已为该小票落账，请关联该交易（或先在 AI 收件箱撤销）', {
                transaction_ids: aiTargetIds,
              });
            }
            return new HttpError(409, 'ai_txn_incompatible', 'AI 收件箱已提交的交易与小票金额/日期/类型不一致，无法安全关联', {
              transaction_id: result.transactionId ?? aiTargetIds[0] ?? null,
              paid_cents: payload.paid_cents,
              occurred_at: payload.occurred_at,
              differences: result.differences,
              conflicts: result.conflicts,
            });
          }
          // 已 resolved 的支付事件绑定：显式 new / 改指其他流水 → 沿用 transaction_association_conflict，保留原关联
          if (boundEventResolvedTxnId && (choice.mode === 'new' || (choice.mode === 'link' && choice.transaction_id !== boundEventResolvedTxnId))) {
            return associationConflict(boundEventResolvedTxnId, choice.mode === 'new' ? 'new' : choice.transaction_id);
          }
          // 显式 link：目标不可用（400 invalid_transaction_choice）或被占用（409 transaction_already_linked）→ 沿用原有错误与差异
          if (choice.mode === 'link') {
            try {
              requireLinkCandidate(choice.transaction_id);
            } catch (e) {
              if (e instanceof HttpError) return e;
              throw e;
            }
          }
          // 原账被另一张仍有效的小票 / 已确认凭证占用 → transaction_already_linked（附占用方与差异）
          if (occupied) {
            const occTxnId = occupied.transactionId ?? result.transactionId ?? null;
            const occClaimed = occupied.claimedBy ?? null;
            const linkedReceiptId = occClaimed && occClaimed.startsWith('receipt:') ? occClaimed.slice('receipt:'.length) : null;
            return new HttpError(409, 'transaction_already_linked', '该交易已被另一张仍有效的小票或凭证占用，不能再次关联（原账未被覆盖）', {
              receipt_id: receiptId,
              transaction_id: occTxnId,
              linked_receipt_id: linkedReceiptId,
              ...(payload.matched_payment_event_id ? { matched_payment_event_id: payload.matched_payment_event_id } : {}),
              differences: [{ field: 'txn_id', chosen: occTxnId, occupied_by: occClaimed }, ...result.differences],
            });
          }
          // 其余（可信编号 / 事件绑定 / 已确认凭证关系与候选或所选流水不符）→ association_conflict，附差异与冲突，不覆盖
          const failure = associationFailure(result);
          return new HttpError(409, failure.code, failure.message, {
            receipt_id: receiptId,
            ...(payload.matched_payment_event_id ? { matched_payment_event_id: payload.matched_payment_event_id } : {}),
            ...failure.extra,
          });
        };

        if (deferBoundEventError) {
          // 无效 / 他人 / 已忽略的绑定事件：不自动关联，交 commitReceipt 的既有校验报错
          hiddenIds = [];
        } else if (assoc.decision === 'needs_confirmation') {
          // 无可靠关系时即使只有一笔同日同额候选也不自动关联：返回候选，要求用户明确选择
          throw candidateError(assoc);
        } else if (assoc.decision === 'conflict') {
          // 可信关系 / 显式选择与候选不符，或原账已被占用：返回差异，不覆盖
          throw conflictError(assoc);
        } else if (aiTargetIds.length > 0) {
          // AI 收件箱此前已直接落账的交易：已确认的凭证关系，必须领养它，不能另建/另链（规则已核对一致，这里保留旧错误码）
          for (const t of aiTargetIds) {
            const c = txCandidates.find((x) => x.id === t);
            const txn = c ? loadRow(db, 'transactions', t) : undefined;
            if (!c || !txn) {
              throw new HttpError(409, 'ai_txn_incompatible', 'AI 收件箱已提交的交易与小票金额/日期/类型不一致，无法安全关联', {
                transaction_id: t,
                paid_cents: payload.paid_cents,
                occurred_at: payload.occurred_at,
              });
            }
            const claimedBy = claimedByOther.get(t);
            if (claimedBy) {
              throw new HttpError(409, 'transaction_already_linked', 'AI 收件箱已落账的原账已被另一张仍有效的小票占用，不能覆盖', {
                transaction_id: t,
                linked_receipt_id: claimedBy,
                differences: [{ field: 'txn_id', chosen: t, occupied_by: claimedBy }],
              });
            }
          }
          if (boundEventResolvedTxnId && !aiTargetIds.includes(boundEventResolvedTxnId)) {
            throw associationConflict(boundEventResolvedTxnId, aiTargetIds.join(','));
          }
          if (choice.mode === 'new' || (choice.mode === 'link' && !aiTargetIds.includes(choice.transaction_id))) {
            throw new HttpError(409, 'ai_txn_already_committed', 'AI 收件箱已为该小票落账，请关联该交易（或先在 AI 收件箱撤销）', {
              transaction_ids: aiTargetIds,
            });
          }
          hiddenIds = txCandidates.filter((c) => !aiTargetIds.includes(c.id)).map((c) => c.id);
          if (assoc.decision === 'reuse' && assoc.transactionId) autoLinkTxnId = assoc.transactionId;
          if (!(boundEventOwned && !boundEventResolvedTxnId)) {
            // 没有可用的显式支付事件绑定：屏蔽自动事件匹配，确保领养的是 AI 已落账的交易
            suppressedEvents = suppressPendingEventsForCommit(db, pendingEvents);
          }
        } else if (boundEventResolvedTxnId) {
          // 显式绑定的支付事件已关联到一笔已确认交易：它是权威原账；规则已核对本人 / 方向 / 币种 / 金额 / 状态 / 占用
          if (choice.mode === 'new') throw associationConflict(boundEventResolvedTxnId, 'new');
          if (choice.mode === 'link' && choice.transaction_id !== boundEventResolvedTxnId) {
            throw associationConflict(boundEventResolvedTxnId, choice.transaction_id);
          }
          hiddenIds = [];
          if (assoc.decision === 'reuse' && assoc.transactionId) autoLinkTxnId = assoc.transactionId;
        } else if (boundEventPending) {
          // 显式绑定的是尚未关联交易的支付事件：事件本身是可靠来源，但尚未指向任何已有流水。
          // 只有「事件带可信渠道交易号 且 与唯一一笔候选的 channel_txn_no 完全相同」才允许自动复用（由共用规则判断）；
          // 其余只要有未占用候选（哪怕只有一笔），都必须由用户明确选择「关联原账 / 这是另一笔」，不自动合并。
          if (choice.mode === 'new') {
            hiddenIds = txCandidates.map((c) => c.id);
          } else if (choice.mode === 'link') {
            const target = requireLinkCandidate(choice.transaction_id);
            hiddenIds = txCandidates.filter((c) => c.id !== target.id).map((c) => c.id);
          } else if (assoc.decision === 'reuse' && assoc.transactionId) {
            const trustedTxnId = assoc.transactionId;
            hiddenIds = txCandidates.filter((c) => c.id !== trustedTxnId).map((c) => c.id);
            autoLinkTxnId = trustedTxnId;
          } else {
            hiddenIds = txCandidates.map((c) => c.id);
          }
        } else if (payload.matched_payment_event_id) {
          // 已由 deferBoundEventError 处理：交给 commitReceipt 的既有校验报错，这里不自动关联任何东西
          hiddenIds = [];
        } else if (choice.mode === 'new') {
          hiddenIds = txCandidates.map((c) => c.id);
          suppressedEvents = suppressPendingEventsForCommit(db, pendingEvents);
        } else if (choice.mode === 'link') {
          const target = requireLinkCandidate(choice.transaction_id);
          hiddenIds = txCandidates.filter((c) => c.id !== target.id).map((c) => c.id);
          suppressedEvents = suppressPendingEventsForCommit(db, pendingEvents);
        } else if (assoc.decision === 'reuse' && assoc.transactionId) {
          hiddenIds = txCandidates.filter((c) => c.id !== assoc.transactionId).map((c) => c.id);
          autoLinkTxnId = assoc.transactionId;
        } else {
          // 没有任何可靠关系：不自动关联。只要存在待核对支付事件，就要求用户显式选择（“这是另一笔”）
          if (pendingEvents.length > 0) throw candidateError();
          // 无候选：正常新建交易（其余已占用候选临时隐藏，避免误链到别人已认领的流水）
          hiddenIds = txCandidates.map((c) => c.id);
        }
        if (hiddenIds.length > 0) {
          const actuallyHidden = hideCandidates(db, hiddenIds);
          hiddenIds = actuallyHidden;
        }
      }

      /* ---------- 5) AI 已提交的 pantry 项预先领养（补 marker，防重复入库） ---------- */
      if (aiBinding) {
        aiPantryBefore = adoptAiPantryRows(db, member.id, receiptId, aiBinding.items, now);
      }

      /* ---------- 6) 调既有 commitReceipt ---------- */
      // 把本层已核实的关联决定按 receipt-commit 的新约定透传给入账层（association 不参与 payload hash）：
      //  - 用户显式 link/new：即使同时带 matched_payment_event_id 也透传（link=复用所选原账并让待处理事件指向它；new=另建一笔）；
      //  - 共用规则判定为可信复用（AI 已落账交易 / 已 resolved 绑定事件 / 可信渠道交易号）：显式 link 该原账，由 commitReceipt 再做一次同样的核对；
      //  - 无可靠关系且无候选：不传，由 receipt-commit 共用关联规则再核对一次后新建。
      const associationForCommit: ReceiptAssociationInput | undefined =
        txRequested && !transactionAlreadyOk
          ? choice.mode === 'link'
            ? { action: 'link', transaction_id: choice.transaction_id }
            : choice.mode === 'new'
              ? { action: 'new' }
              : autoLinkTxnId
                ? { action: 'link', transaction_id: autoLinkTxnId }
                : undefined
          : undefined;
      const yuanBody = buildReceiptYuanPayload(payload, matchedShoppingIds, requestedSteps, associationForCommit);
      result = commitReceipt(db, member.id, yuanBody);
    } catch (err) {
      operationError = err;
    } finally {
      if (hiddenIds.length > 0) {
        restoreHiddenCandidates(db, hiddenIds);
        hiddenIds = [];
      }
      if (suppressedEvents.length > 0) {
        restoreSuppressedEvents(db, suppressedEvents);
        suppressedEvents = [];
      }
    }
    if (operationError) throw operationError;
    if (!result) throw new Error('commitReceipt 未返回结果');

    /* ---------- 7) 应用购物计划匹配（仅 shopping 步骤成功时） ---------- */
    let runAppliedShoppingIds: string[] = [];
    let runAppliedItemIds: string[] = [];
    const shoppingJournalCtx: JournalCtx = { ...journalBase, step: 'shopping' };
    if (runPlan && runRow && result.shopping.ok) {
      const applied = applyRunPlan(db, shoppingJournalCtx, runRow.id, member.id, runPlan, { markFullDone: false, now });
      runAppliedShoppingIds = applied.shoppingIds;
      runAppliedItemIds = applied.runItemIds;
      // 记录 run 状态 + match hash（供 submit-match 幂等回放）
      const matchHash = computeMatchHash(runRow.id, receiptId, runReleaseAll, runReleaseIds, runLines);
      const nextVersion = runRow.version + 1;
      const matchResult = buildMatchResult(db, runRow.id, receiptId, nextVersion, false);
      db.prepare(
        `UPDATE purchase_runs SET status = 'matched', version = ?, match_payload_hash = ?, last_match_json = ?, matched_at = ?, receipt_id = ?, updated_at = ?
          WHERE id = ?`,
      ).run(nextVersion, matchHash, JSON.stringify(matchResult), now, receiptId, now, runRow.id);
    }

    /* ---------- 8) 同步步骤回执 ---------- */
    assertNoUndoneOverwrite(prevSteps);
    syncStepsFromResult(db, receiptId, result, hash, prevSteps, now);

    /* ---------- 9) 记录补偿日志 ---------- */
    if (result.transaction.ok || result.transaction.error) {
      // transaction 相关：交易（created/updated）+ 支付事件（updated）
      const txAfterIds = [...txnBefore.keys(), ...(result.transaction.id ? [result.transaction.id] : [])];
      journalDiff(db, { ...journalBase, step: 'transaction' }, 'transactions', txnBefore, txAfterIds, now);
      if (eventIdForUndo && eventBefore) {
        const eAfter = loadCleanRow(db, 'payment_events', eventIdForUndo);
        if (eAfter && !sameRow(eventBefore, eAfter)) {
          recordMutation(db, { ...journalBase, step: 'transaction' }, 'payment_events', eventIdForUndo, 'updated', eventBefore, eAfter, now);
        }
      }
    }
    if (result.shopping.ok) {
      const ids = [...shoppingWatch];
      journalDiff(db, shoppingJournalCtx, 'shopping_items', shopBefore, ids, now);
    }
    if (result.pantry.ok) {
      for (const pid of result.pantry.ids) {
        const after = loadCleanRow(db, 'pantry_items', pid);
        if (after) recordMutation(db, { ...journalBase, step: 'pantry' }, 'pantry_items', pid, 'created', null, after, now);
      }
      // 领养的 AI pantry 行：note 改动记 updated（before 为补 marker 前快照）
      for (const [pid, before] of aiPantryBefore) {
        const after = loadCleanRow(db, 'pantry_items', pid);
        if (before && after && !sameRow(before, after)) recordMutation(db, { ...journalBase, step: 'pantry' }, 'pantry_items', pid, 'updated', before, after, now);
      }
    } else {
      // pantry 步骤失败：回滚我们对 AI pantry 行补的 marker，保持无副作用
      for (const [pid, before] of aiPantryBefore) {
        if (before) restoreRow(db, 'pantry_items', before);
      }
    }
    if (result.prices.ok) {
      for (const prid of result.prices.ids) {
        const after = loadCleanRow(db, 'price_records', prid);
        if (after) recordMutation(db, { ...journalBase, step: 'prices' }, 'price_records', prid, 'created', null, after, now);
      }
    }

    /* ---------- 10) 回写 AI 子项 ---------- */
    if (aiBinding) {
      const aiJournal: JournalCtx = { ...journalBase, step: result.transaction.ok ? 'transaction' : result.pantry.ok ? 'pantry' : 'transaction' };
      // 注意：上面的单一 step 用于记录所有 AI 子项变更；撤销时按 step 逆序恢复。
      // 为避免 transaction 未成功而 pantry 成功时把 AI 变更记到错误 step，这里逐个子项按类型取 step。
      syncAiItemsFromReceiptPerStep(db, member.id, receiptId, aiBinding, result, now);
      void aiJournal;
    }

    /* ---------- 11) 汇总 receipt 行 ---------- */
    const stepsAfter = loadStepRows(db, receiptId);
    const allOk = RECEIPT_STEPS.every((s) => stepsAfter.get(s)?.status === 'ok');
    const anyProgress = RECEIPT_STEPS.some((s) => {
      const st = stepsAfter.get(s)?.status;
      return st === 'ok' || st === 'failed';
    });
    const newStatus = allOk ? 'committed' : anyProgress ? 'partial' : 'draft';
    const executedSomething = !result.idempotent;
    const newVersion = executedSomething ? row.version + 1 : row.version;
    const txnId = result.transaction.ok && result.transaction.id ? result.transaction.id : row.txn_id;
    db.prepare(
      `UPDATE purchase_receipts
          SET status = ?, version = ?, txn_id = ?, commit_result_json = ?, committed_at = ?,
              updated_at = ?
        WHERE receipt_id = ?`,
    ).run(
      newStatus,
      newVersion,
      txnId,
      JSON.stringify(result),
      newStatus === 'committed' ? (row.committed_at ?? now) : row.committed_at,
      now,
      receiptId,
    );
    const fresh = loadReceipt(db, receiptId);
    if (!fresh) throw new Error('purchase_receipts 读取失败');
    const view = buildReceiptView(db, fresh);
    return { ...view, idempotent: existedBefore && result.idempotent };
  })();
}

function assertNoUndoneOverwrite(prev: Map<ReceiptStep, StepRow>): void {
  for (const s of RECEIPT_STEPS) {
    if (prev.get(s)?.status === 'undone') {
      throw new HttpError(409, 'receipt_has_undone_steps', '该小票已有撤销步骤，不能继续提交；请新建 receipt_id', { undone_step: s });
    }
  }
}

function syncStepsFromResult(
  db: Database.Database,
  receiptId: string,
  result: ReceiptCommitResult,
  hash: string,
  prev: Map<ReceiptStep, StepRow>,
  now: string,
): void {
  const requested = new Set(result.requested_steps);
  const upsert = db.prepare(
    `INSERT INTO purchase_receipt_steps (receipt_id, step, status, request_hash, result_json, error_json, attempts, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(receipt_id, step) DO UPDATE SET
       status = excluded.status, request_hash = excluded.request_hash, result_json = excluded.result_json,
       error_json = excluded.error_json, attempts = excluded.attempts, updated_at = excluded.updated_at`,
  );
  for (const step of RECEIPT_STEPS) {
    const p = prev.get(step);
    const prevStatus = p?.status ?? 'pending';
    if (prevStatus === 'undone') continue;
    const r = result.steps[step];
    let status: string = prevStatus;
    let attempts = p?.attempts ?? 0;
    if (requested.has(step) && prevStatus !== 'ok') attempts += 1;
    if (r.ok === false) {
      status = 'failed';
    } else if (r.ok === true) {
      if (requested.has(step) || prevStatus === 'ok' || r.status !== 'skipped') status = 'ok';
    }
    const createdAt = p?.created_at ?? now;
    upsert.run(
      receiptId,
      step,
      status,
      hash,
      JSON.stringify(r),
      r.error ? JSON.stringify(r.error) : null,
      attempts,
      createdAt,
      now,
    );
  }
}

/** 回写 AI 子项：按子项类型分别记录到对应 receipt step 的补偿日志。 */
function syncAiItemsFromReceiptPerStep(
  db: Database.Database,
  ownerId: string,
  receiptId: string,
  binding: AiBinding,
  result: ReceiptCommitResult,
  now: string,
): void {
  const txnId = result.transaction.ok && result.transaction.id ? result.transaction.id : null;
  const marker = `小票:${receiptId}`;
  const curRow = (it: InboxRow): Row | null => cleanRow(loadInboxRow(db, ownerId, it.batch_id, it.sub_item_id));
  const applyUpdate = (it: InboxRow, fieldResultId: string, step: JournalCtx['step']): void => {
    if (it.status === 'committed' && it.result_id === fieldResultId) return;
    const cur = curRow(it);
    if (!cur) return;
    const after: Row = { ...cur, status: 'committed', result_id: fieldResultId, committed_updated_at: now, last_error: null, updated_at: now };
    recordMutation(db, { ownerId, receiptId, runId: null, step }, 'ai_inbox_items', `${it.batch_id}/${it.sub_item_id}`, 'updated', cur, after, now);
    db.prepare(
      `UPDATE ai_inbox_items SET status = 'committed', result_id = ?, committed_updated_at = ?, last_error = NULL, updated_at = ?
        WHERE owner_id = ? AND batch_id = ? AND sub_item_id = ?`,
    ).run(fieldResultId, now, now, ownerId, it.batch_id, it.sub_item_id);
  };
  for (const it of binding.items) {
    if (it.action_type === 'transaction' && txnId) {
      applyUpdate(it, txnId, 'transaction');
    } else if (it.action_type === 'pantry' && result.pantry.ok) {
      const name = aiPantryName(it);
      const row = db
        .prepare(`SELECT id FROM pantry_items WHERE owner_id = ? AND deleted_at IS NULL AND note = ? AND name = ? ORDER BY created_at ASC LIMIT 1`)
        .get(ownerId, marker, name) as { id: string } | undefined;
      if (row) applyUpdate(it, row.id, 'pantry');
    }
  }
}

/* -------------------------------------------------------------------------- */
/* 读取 / 撤销小票                                                             */
/* -------------------------------------------------------------------------- */

export function getPurchaseReceipt(db: Database.Database, member: PurchaseMember, rawReceiptId: unknown): PurchaseReceiptView {
  ensurePurchaseFlowSchema(db);
  const receiptId = requireReceiptId(rawReceiptId);
  const row = loadReceipt(db, receiptId);
  if (!row || row.owner_id !== member.id) throw new HttpError(404, 'receipt_not_found', '小票不存在或无权访问');
  return buildReceiptView(db, row);
}

const undoBodySchema = z.object({
  expected_version: z.number(),
  steps: z.array(z.string()).nullish(),
});

export function undoPurchaseReceipt(
  db: Database.Database,
  member: PurchaseMember,
  rawReceiptId: unknown,
  rawBody: unknown,
): PurchaseReceiptView & { idempotent: boolean } {
  ensurePurchaseFlowSchema(db);
  const receiptId = requireReceiptId(rawReceiptId);
  const parsed = undoBodySchema.safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const expected = parsed.data.expected_version;
  if (typeof expected !== 'number' || !Number.isInteger(expected)) throw new HttpError(400, 'invalid_version', 'expected_version 必须为整数');
  const requested: ReceiptStep[] | null = parsed.data.steps === undefined || parsed.data.steps === null ? null : parseRequestedSteps(parsed.data.steps);

  return db.transaction(() => {
    const row = loadReceipt(db, receiptId);
    if (!row || row.owner_id !== member.id) throw new HttpError(404, 'receipt_not_found', '小票不存在或无权访问');
    const prevSteps = loadStepRows(db, receiptId);
    if (row.last_undo_from_version === expected && row.last_undo_result_json) {
      const allRequestedUndone = requested === null ? row.status === 'undone' : requested.every((s) => prevSteps.get(s)?.status === 'undone');
      if (allRequestedUndone) {
        try {
          return { ...(JSON.parse(row.last_undo_result_json) as PurchaseReceiptView), idempotent: true };
        } catch {
          /* fallthrough */
        }
      }
    }
    if (row.status === 'undone') {
      throw new HttpError(409, 'receipt_undone', '该小票已整体撤销，无法再次撤销', { receipt_id: receiptId, version: row.version });
    }
    if (row.version !== expected) {
      throw new HttpError(409, 'version_conflict', '小票版本已变化，请刷新后重试', {
        receipt_id: receiptId,
        current_version: row.version,
        expected_version: expected,
      });
    }
    const now = nowIso();
    const stepsToUndo: ReceiptStep[] = requested ?? RECEIPT_STEPS.filter((s) => prevSteps.get(s)?.status === 'ok');
    const undoneNow: ReceiptStep[] = [];
    for (const step of stepsToUndo) {
      const sr = prevSteps.get(step);
      if (sr?.status === 'undone') continue;
      const muts = db
        .prepare(`SELECT * FROM purchase_mutations WHERE owner_id = ? AND receipt_id = ? AND step = ? AND undone = 0 ORDER BY rowid DESC`)
        .all(member.id, receiptId, step) as MutationRow[];
      for (const m of muts) {
        reverseOneMutation(db, m, now);
        db.prepare(`UPDATE purchase_mutations SET undone = 1, undone_at = ? WHERE id = ?`).run(now, m.id);
      }
      if (sr) {
        db.prepare(`UPDATE purchase_receipt_steps SET status = 'undone', updated_at = ? WHERE receipt_id = ? AND step = ?`).run(now, receiptId, step);
      } else {
        // 该步骤从未执行（pending/failed）也要落 undone，后续禁止再提交
        db.prepare(
          `INSERT INTO purchase_receipt_steps (receipt_id, step, status, request_hash, result_json, error_json, attempts, created_at, updated_at)
           VALUES (?, ?, 'undone', NULL, NULL, NULL, 0, ?, ?)
           ON CONFLICT(receipt_id, step) DO UPDATE SET status = 'undone', updated_at = excluded.updated_at`,
        ).run(receiptId, step, now, now);
      }
      if (step === 'shopping' && row.run_id) {
        // 本次小票的购物步骤被撤销：把由它匹配成 matched 的购物计划重新打开（计划项数量/认领已由补偿日志恢复）
        const run = loadRun(db, row.run_id);
        if (run && run.receipt_id === receiptId && run.status === 'matched') {
          db.prepare(
            `UPDATE purchase_runs
                SET status = 'open', version = version + 1, matched_at = NULL, match_payload_hash = NULL, last_match_json = NULL, receipt_id = NULL, updated_at = ?
              WHERE id = ?`,
          ).run(now, run.id);
        }
      }
      undoneNow.push(step);
    }
    const afterSteps = loadStepRows(db, receiptId);
    const okCount = RECEIPT_STEPS.filter((s) => afterSteps.get(s)?.status === 'ok').length;
    const status = okCount === RECEIPT_STEPS.length ? 'committed' : okCount === 0 ? 'undone' : 'partial';
    const newVersion = row.version + 1;
    if (status === 'undone') {
      db.prepare(`DELETE FROM purchase_receipt_ai_links WHERE receipt_id = ? AND owner_id = ?`).run(receiptId, member.id);
    }
    db.prepare(
      `UPDATE purchase_receipts
          SET status = ?, version = ?, updated_at = ?, undone_at = CASE WHEN ? = 'undone' THEN ? ELSE undone_at END,
              last_undo_from_version = ?, last_undo_result_json = NULL
        WHERE receipt_id = ?`,
    ).run(status, newVersion, now, status, now, expected, receiptId);
    const fresh = loadReceipt(db, receiptId);
    if (!fresh) throw new Error('purchase_receipts 读取失败');
    const view: PurchaseReceiptView & { idempotent: boolean } = {
      ...buildReceiptView(db, fresh),
      idempotent: false,
    };
    (view as PurchaseReceiptView & { undone_this_call?: ReceiptStep[] }).undone_this_call = undoneNow;
    db.prepare(`UPDATE purchase_receipts SET last_undo_result_json = ? WHERE receipt_id = ?`).run(JSON.stringify(view), receiptId);
    return view;
  })();
}

/* -------------------------------------------------------------------------- */
/* 购物计划（shopping run）                                                    */
/* -------------------------------------------------------------------------- */

function loadRun(db: Database.Database, runId: string): RunRow | undefined {
  return db.prepare(`SELECT * FROM purchase_runs WHERE id = ?`).get(runId) as RunRow | undefined;
}

function loadRunItems(db: Database.Database, runId: string): RunItemRow[] {
  return db.prepare(`SELECT * FROM purchase_run_items WHERE run_id = ? ORDER BY rowid ASC`).all(runId) as RunItemRow[];
}

export type ShoppingRunItemView = {
  id: string;
  kind: string;
  shopping_item_id: string | null;
  title: string;
  qty_text: string | null;
  unit: string | null;
  planned_qty: number;
  purchased_qty: number;
  substitute_qty: number;
  remaining_qty: number;
  status: string;
  claim_released: boolean;
  claimed_by: string | null;
};

export type ShoppingRunView = {
  run_id: string;
  title: string;
  status: string;
  version: number;
  receipt_id: string | null;
  items: ShoppingRunItemView[];
  summary: { planned: number; bought: number; partial: number; remaining: number; substitute: number; extra: number };
  created_at: string;
  updated_at: string;
  matched_at: string | null;
  undone_at: string | null;
};

function buildRunView(db: Database.Database, row: RunRow): ShoppingRunView {
  const items = loadRunItems(db, row.id).map((i) => ({
    id: i.id,
    kind: i.kind,
    shopping_item_id: i.shopping_item_id,
    title: i.title,
    qty_text: i.qty_text,
    unit: i.unit,
    planned_qty: i.planned_qty,
    purchased_qty: i.purchased_qty,
    substitute_qty: i.substitute_qty,
    remaining_qty: i.remaining_qty,
    status: i.status,
    claim_released: i.claim_released === 1,
    claimed_by: i.claimed_by,
  }));
  const count = (s: string) => items.filter((i) => i.status === s).length;
  return {
    run_id: row.id,
    title: row.title,
    status: row.status,
    version: row.version,
    receipt_id: row.receipt_id,
    items,
    summary: {
      planned: count('planned'),
      bought: count('bought'),
      partial: count('partial'),
      remaining: count('remaining'),
      substitute: count('substitute'),
      extra: count('extra'),
    },
    created_at: row.created_at,
    updated_at: row.updated_at,
    matched_at: row.matched_at,
    undone_at: row.undone_at,
  };
}

const createRunSchema = z.object({
  title: z.string().nullish(),
  items: z
    .array(
      z.object({
        shopping_item_id: z.string(),
        qty: z.union([z.string(), z.number()]).nullish(),
        unit: z.string().nullish(),
      }),
    )
    .min(1)
    .max(100),
});

export function createShoppingRun(db: Database.Database, member: PurchaseMember, rawBody: unknown): ShoppingRunView {
  ensurePurchaseFlowSchema(db);
  const parsed = createRunSchema.safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const rawItems = parsed.data.items;
  const ids = rawItems.map((i) => i.shopping_item_id.trim());
  if (ids.some((x) => x === '')) throw new HttpError(400, 'invalid_payload', 'shopping_item_id 必填');
  if (new Set(ids).size !== ids.length) throw new HttpError(400, 'invalid_payload', 'items 中 shopping_item_id 不能重复');
  const title = optString(parsed.data.title, 120) ?? '购物计划';

  return db.transaction(() => {
    const now = nowIso();
    const runId = randomUUID();
    db.prepare(
      `INSERT INTO purchase_runs (id, owner_id, title, status, version, instance_id, created_at, updated_at) VALUES (?, ?, ?, 'open', 1, ?, ?, ?)`,
    ).run(runId, member.id, title, currentInstanceId(db), now, now);
    const journalCtx: JournalCtx = { ownerId: member.id, receiptId: null, runId, step: 'claim' };
    const sel = db.prepare(`SELECT * FROM shopping_items WHERE id = ?`);
    for (let i = 0; i < rawItems.length; i += 1) {
      const inp = rawItems[i];
      if (!inp) continue;
      const shop = sel.get(ids[i]) as
        | { id: string; owner_id: string; title: string; qty: string | null; claimed_by: string | null; is_done: number; deleted_at: string | null }
        | undefined;
      if (!shop || shop.deleted_at || shop.owner_id !== member.id) {
        throw new HttpError(404, 'shopping_item_not_found', '购物项不存在或无权认领', { shopping_item_id: ids[i] });
      }
      if (shop.is_done === 1) {
        throw new HttpError(409, 'shopping_item_already_done', '该购物项已标记完成，不能加入新的购物计划', { shopping_item_id: shop.id });
      }
      const claimer = shop.claimed_by;
      const claimedByMe = claimer === null || claimer === '' || claimer === member.id || (member.name !== undefined && claimer === member.name);
      if (!claimedByMe) {
        throw new HttpError(409, 'shopping_item_claimed_by_other', '该购物项已被其他成员认领', { shopping_item_id: shop.id, claimed_by: claimer });
      }
      if (claimer === null || claimer === '') {
        const before = cleanRow(shop);
        db.prepare(`UPDATE shopping_items SET claimed_by = ?, updated_at = ? WHERE id = ?`).run(member.id, now, shop.id);
        const after = loadCleanRow(db, 'shopping_items', shop.id);
        if (before && after) recordMutation(db, journalCtx, 'shopping_items', shop.id, 'updated', before, after, now);
      }
      const plannedQty = inp.qty !== undefined && inp.qty !== null
        ? parseLineQty(inp.qty, `items[${i}]`)
        : parseQtyNumber(shop.qty, 1);
      const qtyText = inp.qty !== undefined && inp.qty !== null ? String(inp.qty) : (shop.qty ?? '1');
      db.prepare(
        `INSERT INTO purchase_run_items
           (id, run_id, owner_id, kind, shopping_item_id, title, qty_text, unit, planned_qty, purchased_qty, substitute_qty, remaining_qty, status, claim_released, claimed_by, created_at, updated_at)
         VALUES (?, ?, ?, 'planned', ?, ?, ?, ?, ?, 0, 0, ?, 'planned', 0, ?, ?, ?)`,
      ).run(
        randomUUID(),
        runId,
        member.id,
        shop.id,
        shop.title,
        qtyText,
        optString(inp.unit, 20),
        plannedQty,
        plannedQty,
        member.id,
        now,
        now,
      );
    }
    const row = loadRun(db, runId);
    if (!row) throw new Error('purchase_runs 写入失败');
    return buildRunView(db, row);
  })();
}

export function getShoppingRun(db: Database.Database, member: PurchaseMember, rawRunId: unknown): ShoppingRunView {
  ensurePurchaseFlowSchema(db);
  const runId = typeof rawRunId === 'string' ? rawRunId.trim() : '';
  const row = runId ? loadRun(db, runId) : undefined;
  if (!row || row.owner_id !== member.id || !runBelongsToCurrentInstance(db, row) || !loadLiveMember(db, member?.id)) {
    throw new HttpError(404, 'run_not_found', '购物计划不存在或无权访问');
  }
  return buildRunView(db, row);
}

/**
 * 「照上次买」：只读返回当前成员本人最近一份「已核对且未撤销」的购物清单。
 *  - 仅本人（owner_id）、当前实例（instance_id 一致）、当前仍有效的成员可读；
 *  - 仅 status='matched' 且 undone_at 为空；open/draft/undone 及其他成员、其他实例清单一律不可见；
 *  - 按 matched_at 倒序（缺失时退到 updated_at，再以 rowid 保证确定性）取 1 份；
 *  - 返回完整 ShoppingRunView（沿用 buildRunView），不包含小票金额、支付或凭证字段。
 * 无可返回清单时返回 { run: null }，不抛错、不写任何数据。
 */
export function getRecentMatchedShoppingRun(db: Database.Database, member: PurchaseMember): { run: ShoppingRunView | null } {
  ensurePurchaseFlowSchema(db);
  const memberId = typeof member?.id === 'string' ? member.id.trim() : '';
  const live = loadLiveMember(db, memberId);
  if (!live) return { run: null };
  const instanceId = currentInstanceId(db);
  const row = db
    .prepare(
      `SELECT * FROM purchase_runs
        WHERE owner_id = ?
          AND status = 'matched'
          AND (undone_at IS NULL OR TRIM(undone_at) = '')
          AND instance_id = ?
        ORDER BY CASE WHEN matched_at IS NULL OR TRIM(matched_at) = '' THEN 1 ELSE 0 END ASC,
                 matched_at DESC,
                 updated_at DESC,
                 rowid DESC
        LIMIT 1`,
    )
    .get(live.id, instanceId) as RunRow | undefined;
  if (
    !row ||
    row.owner_id !== live.id ||
    row.status !== 'matched' ||
    row.undone_at !== null ||
    !runBelongsToCurrentInstance(db, row)
  ) {
    return { run: null };
  }
  return { run: buildRunView(db, row) };
}

export type FamilyRunResult = {
  run_id: string;
  title: string;
  status: string;
  items: Array<{ title: string; qty: string; status: string }>;
};

function runBelongsToCurrentInstance(db: Database.Database, row: RunRow): boolean {
  return typeof row.instance_id === 'string' && row.instance_id !== '' && row.instance_id === currentInstanceId(db);
}

type RunShareRow = {
  id: string;
  run_id: string;
  owner_id: string;
  scope: string;
  viewer_id: string | null;
  grant_key: string;
  instance_id: string;
  status: string;
  granted_by: string;
  granted_at: string;
  expires_at: string | null;
  revoked_at: string | null;
  revoked_by: string | null;
  created_at: string;
  updated_at: string;
};

function shareStillActive(share: RunShareRow, nowMs = Date.now()): boolean {
  if (share.status !== 'active' || share.revoked_at) return false;
  if (share.expires_at) {
    const t = Date.parse(share.expires_at);
    if (!Number.isFinite(t) || t <= nowMs) return false;
  }
  return true;
}

/**
 * 逐次核对家庭视图读取权限（不缓存、不信任请求里自带的角色/共享范围）：
 *   1. 查看者必须是当前实例里仍有效（is_active=1 且未删除/未退出）的成员；仅登录或知道 run id 不算授权；
 *   2. 清单必须属于当前实例（instance_id 一致），避免另一实例里同编号成员看到本实例/迁移来的数据；
 *   3. owner 本人可读（仍要求 1、2）；其他成员必须有一条仍有效（active、未撤销、未过期、同实例、同 owner）的授权，
 *      且授权范围在本次读取时仍然覆盖该查看者（family=当前实例全部活跃成员；member=被指定的那个成员）；
 *   4. owner 已停用/删除或清单已撤销时，其他成员一律不能再看；
 *   5. 每次读取都重新查 members 与 purchase_run_shares，撤权/停用/过期/退出即时生效。
 */
function authorizeFamilyRunRead(db: Database.Database, rawMember: PurchaseMember | null | undefined, row: RunRow): boolean {
  const viewer = rawMember && typeof rawMember === 'object' ? rawMember : undefined;
  const viewerRow = viewer ? loadLiveMember(db, viewer.id) : undefined;
  if (!viewerRow) return false;
  if (!runBelongsToCurrentInstance(db, row)) return false;
  if (row.owner_id === viewerRow.id) return true;
  if (row.status === 'undone') return false;
  const ownerRow = loadLiveMember(db, row.owner_id);
  if (!ownerRow) return false;
  const instanceId = currentInstanceId(db);
  const nowMs = Date.now();
  const shares = db
    .prepare(`SELECT * FROM purchase_run_shares WHERE run_id = ? AND status = 'active' AND revoked_at IS NULL`)
    .all(row.id) as RunShareRow[];
  for (const share of shares) {
    if (share.instance_id !== instanceId || share.instance_id !== row.instance_id) continue;
    if (share.owner_id !== row.owner_id) continue;
    if (!shareStillActive(share, nowMs)) continue;
    if (share.scope === 'family') {
      // 有效范围 = 授权所属实例内的全部当前活跃成员（查看者已在上方核对为活跃成员）
      return true;
    }
    if (share.scope === 'member' && share.viewer_id === viewerRow.id) {
      // 被授权成员本身也必须仍是活跃成员（上方已核对），停用/退出后立即失效
      return true;
    }
  }
  return false;
}

/**
 * 家庭视图：只返回 title、数量、状态；绝不包含价格/支付/账本/认领人/成员/授权等私有信息。
 * 未获授权（含仅登录、仅知道 run id、授权已撤销/过期、查看者或 owner 已停用）统一按不存在处理，避免枚举。
 */
export function getShoppingRunFamily(db: Database.Database, member: PurchaseMember, rawRunId: unknown): FamilyRunResult {
  ensurePurchaseFlowSchema(db);
  const runId = typeof rawRunId === 'string' ? rawRunId.trim() : '';
  const row = runId ? loadRun(db, runId) : undefined;
  if (!row) throw new HttpError(404, 'run_not_found', '购物计划不存在或未获共享授权');
  if (!authorizeFamilyRunRead(db, member, row)) {
    throw new HttpError(404, 'run_not_found', '购物计划不存在或未获共享授权');
  }
  const items = loadRunItems(db, row.id);
  return {
    run_id: row.id,
    title: row.title,
    status: row.status,
    items: items.map((i) => {
      let qty: string;
      if (i.kind === 'extra') qty = i.qty_text ?? formatQtyNumber(i.purchased_qty);
      else if (i.status === 'bought') qty = i.qty_text ?? formatQtyNumber(i.planned_qty);
      else if (i.status === 'substitute') qty = `${formatQtyNumber(i.substitute_qty)}${qtySuffix(i.qty_text)}`;
      else if (i.status === 'partial' || i.status === 'remaining') qty = qtyWithSuffix(i.remaining_qty, i.qty_text);
      else qty = i.qty_text ?? formatQtyNumber(i.planned_qty);
      return { title: i.title, qty, status: i.status };
    }),
  };
}

function qtySuffix(text: string | null): string {
  if (!text) return '';
  const m = /^\s*\d+(?:\.\d+)?\s*(.*)$/.exec(text);
  return m && m[1] ? m[1].trim() : '';
}

/* -------------------------------------------------------------------------- */
/* 家庭视图的共享授权管理（仅清单 owner 可管理；读取授权见 authorizeFamilyRunRead） */
/* -------------------------------------------------------------------------- */

export type ShoppingRunShareView = {
  share_id: string;
  run_id: string;
  scope: 'family' | 'member';
  viewer_id: string | null;
  status: 'active' | 'revoked' | 'expired';
  active: boolean;
  granted_by: string;
  granted_at: string;
  expires_at: string | null;
  revoked_at: string | null;
  revoked_by: string | null;
  updated_at: string;
};

export type ShoppingRunShareList = { run_id: string; shares: ShoppingRunShareView[] };
export type ShoppingRunShareRevokeResult = ShoppingRunShareList & { revoked_count: number };

function toShareView(share: RunShareRow): ShoppingRunShareView {
  const expired = share.status === 'active' && !!share.expires_at && !(Date.parse(share.expires_at) > Date.now());
  return {
    share_id: share.id,
    run_id: share.run_id,
    scope: share.scope === 'family' ? 'family' : 'member',
    viewer_id: share.viewer_id ?? null,
    status: share.status === 'revoked' ? 'revoked' : expired ? 'expired' : 'active',
    active: shareStillActive(share),
    granted_by: share.granted_by,
    granted_at: share.granted_at,
    expires_at: share.expires_at,
    revoked_at: share.revoked_at,
    revoked_by: share.revoked_by,
    updated_at: share.updated_at,
  };
}

function loadRunShares(db: Database.Database, runId: string): RunShareRow[] {
  return db
    .prepare(`SELECT * FROM purchase_run_shares WHERE run_id = ? ORDER BY created_at ASC, id ASC`)
    .all(runId) as RunShareRow[];
}

/** 授权管理入口：必须是当前实例里仍有效的清单 owner；已撤销的清单不允许再新增授权（但允许撤销旧授权）。 */
function requireOwnedRunForShareAdmin(
  db: Database.Database,
  member: PurchaseMember,
  rawRunId: unknown,
  opts: { allowUndone: boolean },
): RunRow {
  const runId = typeof rawRunId === 'string' ? rawRunId.trim() : '';
  const row = runId ? loadRun(db, runId) : undefined;
  const viewer = loadLiveMember(db, member && typeof member === 'object' ? member.id : '');
  if (!row || !viewer || row.owner_id !== viewer.id || !runBelongsToCurrentInstance(db, row)) {
    throw new HttpError(404, 'run_not_found', '购物计划不存在或无权访问');
  }
  if (row.status === 'undone' && !opts.allowUndone) {
    throw new HttpError(409, 'run_undone', '购物计划已撤销，不能再新增共享授权', { run_id: row.id });
  }
  return row;
}

function normalizeShareExpiresAt(raw: unknown): string | null {
  if (raw === undefined || raw === null || raw === '') return null;
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_expires_at', 'expires_at 必须为 ISO 8601 时间字符串或 null');
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) throw new HttpError(400, 'invalid_expires_at', 'expires_at 不是有效的时间');
  if (ms <= Date.now()) throw new HttpError(400, 'share_expiry_in_past', 'expires_at 必须晚于当前时间');
  return new Date(ms).toISOString();
}

const shareRunBodySchema = z.object({
  scope: z.enum(['family', 'member']).nullish(),
  viewer_id: z.string().nullish(),
  member_id: z.string().nullish(),
  member_ids: z.array(z.string()).nullish(),
  expires_at: z.string().nullish(),
});

/**
 * 显式共享家庭视图摘要。默认私有：不调用本函数就没有任何其他成员能看到该清单。
 * - scope='family'：共享给当前实例内所有仍活跃的成员（新成员/退出成员在读取时按实时成员状态核对）；
 * - scope='member' + viewer_id/member_id/member_ids：只共享给指定成员（必须是本实例活跃成员）；
 * - expires_at：可选到期时间（ISO 8601，必须晚于当前时间），到期后读取即拒绝；
 * - 重复授予同一范围/成员会复用同一条授权并重新激活（撤销后可再次授予）；
 * - 每次调用都重新核对调用者仍是本实例活跃 owner。
 */
export function shareShoppingRun(
  db: Database.Database,
  member: PurchaseMember,
  rawRunId: unknown,
  rawBody: unknown,
): ShoppingRunShareList {
  ensurePurchaseFlowSchema(db);
  const row = requireOwnedRunForShareAdmin(db, member, rawRunId, { allowUndone: false });
  const parsed = shareRunBodySchema.safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const b = parsed.data;
  const explicitTargets = [b.viewer_id, b.member_id, ...(b.member_ids ?? [])]
    .filter((x): x is string => typeof x === 'string' && x.trim() !== '')
    .map((x) => x.trim());
  const scope: 'family' | 'member' = b.scope ?? (explicitTargets.length > 0 ? 'member' : 'family');
  const expiresAt = normalizeShareExpiresAt(b.expires_at);
  let targets: Array<{ scope: 'family' | 'member'; viewerId: string | null; grantKey: string }>;
  if (scope === 'family') {
    if (explicitTargets.length > 0) {
      throw new HttpError(400, 'invalid_share_scope', 'scope=family 时不能同时指定 viewer_id/member_id/member_ids');
    }
    targets = [{ scope: 'family', viewerId: null, grantKey: 'family' }];
  } else {
    const ids = [...new Set(explicitTargets)];
    if (ids.length === 0) {
      throw new HttpError(400, 'invalid_share_target', 'scope=member 时必须指定至少一个成员编号（viewer_id / member_id / member_ids）');
    }
    if (ids.length > 50) throw new HttpError(400, 'too_many_share_targets', '一次最多共享给 50 个成员');
    for (const id of ids) {
      if (id === row.owner_id) {
        throw new HttpError(400, 'invalid_share_target', '不能把购物计划共享给自己（owner 默认可见）', { member_id: id });
      }
      if (!loadLiveMember(db, id)) {
        throw new HttpError(404, 'share_target_not_found', '共享对象不存在或已停用/退出当前实例', { member_id: id });
      }
    }
    targets = ids.map((id) => ({ scope: 'member' as const, viewerId: id, grantKey: `member:${id}` }));
  }
  const now = nowIso();
  const instanceId = currentInstanceId(db);
  const upsert = db.prepare(
    `INSERT INTO purchase_run_shares
       (id, run_id, owner_id, scope, viewer_id, grant_key, instance_id, status, granted_by, granted_at, expires_at,
        revoked_at, revoked_by, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?, NULL, NULL, ?, ?)
     ON CONFLICT(run_id, grant_key) DO UPDATE SET
       owner_id = excluded.owner_id, scope = excluded.scope, viewer_id = excluded.viewer_id,
       instance_id = excluded.instance_id, status = 'active', granted_by = excluded.granted_by,
       granted_at = excluded.granted_at, expires_at = excluded.expires_at,
       revoked_at = NULL, revoked_by = NULL, updated_at = excluded.updated_at`,
  );
  for (const t of targets) {
    upsert.run(randomUUID(), row.id, row.owner_id, t.scope, t.viewerId, t.grantKey, instanceId, member.id, now, expiresAt, now, now);
  }
  return { run_id: row.id, shares: loadRunShares(db, row.id).map(toShareView) };
}

/** 列出某清单的全部共享授权（含已撤销/已过期，便于 owner 审计）；仅当前实例活跃 owner 可读。 */
export function listShoppingRunShares(db: Database.Database, member: PurchaseMember, rawRunId: unknown): ShoppingRunShareList {
  ensurePurchaseFlowSchema(db);
  const row = requireOwnedRunForShareAdmin(db, member, rawRunId, { allowUndone: true });
  return { run_id: row.id, shares: loadRunShares(db, row.id).map(toShareView) };
}

const revokeShareBodySchema = z.object({
  share_id: z.string().nullish(),
  scope: z.enum(['family', 'member']).nullish(),
  viewer_id: z.string().nullish(),
  member_id: z.string().nullish(),
  all: z.boolean().nullish(),
});

/**
 * 撤销共享授权（仅当前实例活跃 owner；已撤销清单也允许清理旧授权）：
 *   { share_id } | { scope: 'family' } | { scope: 'member', viewer_id } | { all: true }
 * 撤销立即生效：下一次家庭视图读取就会重新查 purchase_run_shares 并拒绝。重复撤销幂等。
 */
export function revokeShoppingRunShare(
  db: Database.Database,
  member: PurchaseMember,
  rawRunId: unknown,
  rawBody: unknown,
): ShoppingRunShareRevokeResult {
  ensurePurchaseFlowSchema(db);
  const row = requireOwnedRunForShareAdmin(db, member, rawRunId, { allowUndone: true });
  const parsed = revokeShareBodySchema.safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const b = parsed.data;
  const shares = loadRunShares(db, row.id);
  const shareId = typeof b.share_id === 'string' ? b.share_id.trim() : '';
  let targets: RunShareRow[];
  if (shareId !== '') {
    targets = shares.filter((s) => s.id === shareId);
    if (targets.length === 0) throw new HttpError(404, 'share_not_found', '没有找到对应的共享授权', { share_id: shareId });
  } else if (b.all === true) {
    targets = shares.filter((s) => s.status === 'active' && !s.revoked_at);
  } else {
    const scope = b.scope ?? (typeof (b.viewer_id ?? b.member_id) === 'string' && (b.viewer_id ?? b.member_id ?? '').trim() !== '' ? 'member' : undefined);
    if (scope === 'family') {
      targets = shares.filter((s) => s.scope === 'family' && s.status === 'active' && !s.revoked_at);
    } else if (scope === 'member') {
      const vid = String(b.viewer_id ?? b.member_id ?? '').trim();
      if (vid === '') throw new HttpError(400, 'invalid_payload', '撤销指定成员的共享授权时必须提供 viewer_id（或 member_id）');
      targets = shares.filter((s) => s.scope === 'member' && s.viewer_id === vid && s.status === 'active' && !s.revoked_at);
    } else {
      throw new HttpError(400, 'invalid_payload', "撤销共享需要 share_id，或 scope:'family' / scope:'member' + viewer_id / all:true");
    }
    if (targets.length === 0) throw new HttpError(404, 'share_not_found', '没有找到可撤销的共享授权');
  }
  const now = nowIso();
  const upd = db.prepare(
    `UPDATE purchase_run_shares
        SET status = 'revoked', revoked_at = ?, revoked_by = ?, updated_at = ?
      WHERE id = ? AND status = 'active' AND revoked_at IS NULL`,
  );
  let revokedCount = 0;
  for (const t of targets) {
    const info = upd.run(now, member.id, now, t.id);
    if (info.changes > 0) revokedCount += 1;
  }
  return { run_id: row.id, shares: loadRunShares(db, row.id).map(toShareView), revoked_count: revokedCount };
}

function buildMatchResult(db: Database.Database, runId: string, receiptId: string | null, version: number, idempotent: boolean): Record<string, unknown> {
  const view = buildRunView(db, loadRun(db, runId) as RunRow);
  return {
    run_id: runId,
    receipt_id: receiptId,
    version,
    idempotent,
    status: 'matched',
    items: view.items,
    summary: view.summary,
  };
}

const matchBodySchema = z.object({
  expected_version: z.number(),
  lines: z.array(z.unknown()).nullish(),
  actual_lines: z.array(z.unknown()).nullish(),
  release_remaining_claims: z.boolean().nullish(),
  release_item_ids: z.array(z.string()).nullish(),
  receipt_id: z.string().nullish(),
});

export type ShoppingMatchResult = Record<string, unknown> & { run_id: string; idempotent: boolean };

export function submitShoppingRunMatch(
  db: Database.Database,
  member: PurchaseMember,
  rawRunId: unknown,
  rawBody: unknown,
): ShoppingMatchResult {
  ensurePurchaseFlowSchema(db);
  const runId = typeof rawRunId === 'string' ? rawRunId.trim() : '';
  const row = runId ? loadRun(db, runId) : undefined;
  if (!row || row.owner_id !== member.id || !runBelongsToCurrentInstance(db, row) || !loadLiveMember(db, member?.id)) {
    throw new HttpError(404, 'run_not_found', '购物计划不存在或无权访问');
  }
  const parsed = matchBodySchema.safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const b = parsed.data;
  if (!Number.isInteger(b.expected_version)) throw new HttpError(400, 'invalid_version', 'expected_version 必须为整数');
  const expected = b.expected_version;
  const rawLines = b.lines ?? b.actual_lines ?? [];
  const lines = canonicalActualLines(rawLines);
  const releaseAll = b.release_remaining_claims === true;
  const releaseIds = normalizeStringList(b.release_item_ids ?? [], 'release_item_ids', { sort: true, max: MAX_ITEMS });
  const receiptId = optString(b.receipt_id, 200);
  const hash = computeMatchHash(runId, receiptId, releaseAll, releaseIds, lines);

  if (row.status === 'matched') {
    if (row.match_payload_hash === hash && row.last_match_json) {
      try {
        const stored = JSON.parse(row.last_match_json) as Record<string, unknown>;
        return { ...stored, run_id: runId, idempotent: true } as ShoppingMatchResult;
      } catch {
        /* fallthrough */
      }
    }
    throw new HttpError(409, 'run_already_matched', '该购物计划已提交过匹配且内容不同；如需重试请先撤销', {
      run_id: runId,
      version: row.version,
    });
  }
  if (row.status === 'undone') {
    throw new HttpError(409, 'run_undone', '该购物计划已撤销，不能再提交匹配', { run_id: runId });
  }
  if (row.version !== expected) {
    throw new HttpError(409, 'version_conflict', '购物计划版本已变化，请刷新后重试', {
      run_id: runId,
      current_version: row.version,
      expected_version: expected,
    });
  }
  let receiptRow: ReceiptRow | null = null;
  if (receiptId) {
    const rr = loadReceipt(db, receiptId);
    if (!rr || rr.owner_id !== member.id) throw new HttpError(404, 'receipt_not_found', '小票不存在或无权访问');
    if (rr.status === 'undone') throw new HttpError(409, 'receipt_undone', '小票已撤销', { receipt_id: receiptId });
    if (rr.status !== 'draft') {
      throw new HttpError(409, 'receipt_not_draft', '只有草稿小票才能通过 submit-match 关联；已提交小票请直接用 run_id 提交小票', {
        receipt_id: receiptId,
        receipt_status: rr.status,
      });
    }
    if (rr.run_id && rr.run_id !== runId) throw new HttpError(409, 'receipt_run_conflict', '该小票已关联另一份购物计划', { run_id: rr.run_id });
    if (row.receipt_id && row.receipt_id !== receiptId) {
      throw new HttpError(409, 'run_linked_other_receipt', '该购物计划已关联另一张小票', { receipt_id: row.receipt_id });
    }
    receiptRow = rr;
  }

  return db.transaction(() => {
    const now = nowIso();
    const items = loadRunItems(db, runId);
    const plan = computeRunMatch(items.filter((i) => i.kind === 'planned'), lines, { releaseAll, releaseIds });
    const ctx: JournalCtx = { ownerId: member.id, receiptId: null, runId, step: 'run_match' };
    applyRunPlan(db, ctx, runId, member.id, plan, { markFullDone: true, now });
    const nextVersion = row.version + 1;
    if (receiptId) {
      if (!row.receipt_id) db.prepare(`UPDATE purchase_runs SET receipt_id = ?, updated_at = ? WHERE id = ?`).run(receiptId, now, runId);
      if (receiptRow && receiptRow.run_id !== runId) {
        db.prepare(`UPDATE purchase_receipts SET run_id = ?, updated_at = ? WHERE receipt_id = ?`).run(runId, now, receiptId);
      }
    }
    // 先写 matched（buildMatchResult 读取最新 items/status）
    const matchResult = buildMatchResult(db, runId, receiptId, nextVersion, false);
    db.prepare(
      `UPDATE purchase_runs SET status = 'matched', version = ?, match_payload_hash = ?, last_match_json = ?, matched_at = ?, receipt_id = COALESCE(receipt_id, ?), updated_at = ?
        WHERE id = ?`,
    ).run(nextVersion, hash, JSON.stringify(matchResult), now, receiptId, now, runId);
    return { ...matchResult, run_id: runId, idempotent: false } as ShoppingMatchResult;
  })();
}

export function undoPurchaseRun(
  db: Database.Database,
  member: PurchaseMember,
  rawRunId: unknown,
  rawBody: unknown,
): ShoppingRunView & { idempotent: boolean } {
  ensurePurchaseFlowSchema(db);
  const runId = typeof rawRunId === 'string' ? rawRunId.trim() : '';
  const parsed = z.object({ expected_version: z.number() }).safeParse(rawBody ?? {});
  if (!parsed.success) throwZod(parsed.error, 'invalid_payload');
  const expected = parsed.data.expected_version;
  if (!Number.isInteger(expected)) throw new HttpError(400, 'invalid_version', 'expected_version 必须为整数');
  return db.transaction(() => {
    const row = runId ? loadRun(db, runId) : undefined;
    if (!row || row.owner_id !== member.id || !runBelongsToCurrentInstance(db, row) || !loadLiveMember(db, member?.id)) {
      throw new HttpError(404, 'run_not_found', '购物计划不存在或无权访问');
    }
    if (row.status === 'undone' && expected === row.version - 1) {
      return { ...buildRunView(db, row), idempotent: true };
    }
    if (row.version !== expected) {
      throw new HttpError(409, 'version_conflict', '购物计划版本已变化，请刷新后重试', {
        run_id: runId,
        current_version: row.version,
        expected_version: expected,
      });
    }
    const now = nowIso();
    const muts = db
      .prepare(`SELECT * FROM purchase_mutations WHERE owner_id = ? AND run_id = ? AND undone = 0 ORDER BY rowid DESC`)
      .all(member.id, runId) as MutationRow[];
    for (const m of muts) {
      reverseOneMutation(db, m, now);
      db.prepare(`UPDATE purchase_mutations SET undone = 1, undone_at = ? WHERE id = ?`).run(now, m.id);
    }
    // 撤销后回到计划态：清掉匹配派生出的 extra 行与全部实际数量
    db.prepare(`DELETE FROM purchase_run_items WHERE run_id = ? AND kind = 'extra'`).run(runId);
    db.prepare(
      `UPDATE purchase_run_items
          SET purchased_qty = 0, substitute_qty = 0, remaining_qty = planned_qty, status = 'planned', claim_released = 0, updated_at = ?
        WHERE run_id = ? AND kind = 'planned'`,
    ).run(now, runId);
    db.prepare(
      `UPDATE purchase_runs SET status = 'undone', version = ?, undone_at = ?, updated_at = ? WHERE id = ?`,
    ).run(row.version + 1, now, now, runId);
    const fresh = loadRun(db, runId);
    if (!fresh) throw new Error('purchase_runs 读取失败');
    return { ...buildRunView(db, fresh), idempotent: false };
  })();
}
