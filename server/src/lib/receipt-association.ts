/**
 * 凭证 ↔ 交易 关联规则（B1 账单判断共用）：
 *  - 支付事件 resolve / 账单 CSV 导入 / 小票 receipt-commit / AI 收件箱 commit / 采购小票（后续接入）
 *    共用同一套「可信编号 / 支付事件绑定 / 已确认凭证关系 → 核对本人、方向、币种、金额、有效状态 → 复用或报差异」
 *    以及「无可靠编号 → 即使只有一笔同日同额也只返回候选，必须用户显式选择」的规则。
 *  - 纯读取 + 纯判断：本模块不写库、不抛 HttpError，调用方按 decision 落库。
 *  - 一笔多来源：同一笔流水可同时被 支付事件 / 小票 / AI 收件箱 各一条凭证关联（不同来源类型互不占用）；
 *    但同一来源类型（如另一张不同小票、另一个支付事件、另一条 AI 收件箱项）不得抢占同一流水 → 占用冲突。
 *  - 编号冲突 / 原账被占用 → decision='conflict'，绝不覆盖原账，调用方应返回差异而非新建或改写。
 */
import type Database from 'better-sqlite3';

export type AssociationSourceKind = 'payment_event' | 'bill_import' | 'receipt' | 'ai_inbox' | 'purchase_flow';
export type AssociationDirection = 'expense' | 'income';
export type AssociationChoice =
  | { action: 'link'; transactionId: string }
  | { action: 'new' }
  | { action: 'skip' };

export type AssociationVoucher = {
  source: AssociationSourceKind;
  /** 凭证自身 id（小票 receipt_id / 支付事件 id / AI 收件箱项 `${batchId}:${subItemId}` / 导入行 hash） */
  voucherId: string;
  ownerId: string;
  amountCents: number;
  direction: AssociationDirection;
  occurredAt: string;
  /** 币种，缺省 CNY；账本目前只支持 CNY */
  currency?: string | null;
  kind?: string | null;
  /** 可信渠道交易号（微信/支付宝交易单号、银行流水号等） */
  transactionNo?: string | null;
  /** 已绑定的支付事件 id（该事件若已 resolved 则指向其关联流水） */
  paymentEventId?: string | null;
  /** 已确认的凭证关系（该凭证此前已关联的流水 id） */
  confirmedTransactionId?: string | null;
  /** 用户显式选择：link 指定流水 / new 新建（仅在没有可信编号指向的冲突时生效）/ skip 本次不处理 */
  explicit?: AssociationChoice | null;
};

export type AssociationTxn = {
  id: string;
  owner_id: string;
  amount: number;
  type: string;
  kind: string;
  source?: string | null;
  confirm_status: string;
  occurred_at: string;
  category?: string | null;
  note?: string | null;
  counterparty?: string | null;
  dedup_hash?: string | null;
  deleted_at?: string | null;
  channel_txn_no?: string | null;
};

export type AssociationDifference = {
  field: string;
  expected?: string | number | null;
  actual?: string | number | null;
  message: string;
};

export type AssociationConflictCode =
  | 'unsupported_currency'
  | 'invalid_voucher'
  | 'transaction_not_found'
  | 'transaction_owner_mismatch'
  | 'transaction_deleted'
  | 'transaction_not_confirmed'
  | 'direction_mismatch'
  | 'currency_mismatch'
  | 'amount_mismatch'
  | 'transaction_no_conflict'
  | 'transaction_occupied'
  | 'event_unavailable'
  | 'event_owner_mismatch';

export type AssociationConflict = {
  code: AssociationConflictCode;
  message: string;
  transactionId?: string;
  claimedBy?: string;
};

export type AssociationClaim = { kind: AssociationSourceKind; id: string; key: string };

export type AssociationCandidate = {
  transaction_id: string;
  amount_cents: number;
  type: string;
  kind: string;
  occurred_at: string;
  category: string | null;
  note: string | null;
  counterparty: string | null;
  source: string | null;
};

export type AssociationMatchedBy = 'existing_relation' | 'payment_event' | 'trusted_serial' | 'explicit_choice';
export type AssociationDecision = 'reuse' | 'create' | 'conflict' | 'needs_confirmation' | 'skip';

export type AssociationResult = {
  decision: AssociationDecision;
  reason: string;
  transactionId: string | null;
  matchedBy: AssociationMatchedBy | null;
  candidates: AssociationCandidate[];
  differences: AssociationDifference[];
  conflicts: AssociationConflict[];
  currency: string;
};

export function normalizeCurrency(c: unknown): string {
  const s = typeof c === 'string' ? c.trim().toUpperCase() : '';
  return s || 'CNY';
}

/** 北京自然日 YYYY-MM-DD（纯日期原样返回；ISO 时间按 UTC+8 折算）。 */
export function beijingDay(value: string | null | undefined): string | null {
  if (!value) return null;
  const s = String(value).trim();
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
  const t = Date.parse(s);
  if (Number.isNaN(t)) return null;
  return new Date(t + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

export function centsOf(amountYuan: unknown): number | null {
  const n = Number(amountYuan);
  if (!Number.isFinite(n)) return null;
  return Math.round(n * 100);
}

export function associationClaimKey(source: AssociationSourceKind, voucherId: string): string {
  return `${source}:${voucherId}`;
}

const LEDGER_SOURCES: AssociationSourceKind[] = ['payment_event', 'bill_import', 'receipt', 'ai_inbox', 'purchase_flow'];

/**
 * 从一条交易记录本身识别「已确认凭证关系」（不需要额外关联表）：
 *  - dedup_hash = pe-txn:<eventId>            → payment_event:<eventId>
 *  - dedup_hash = receipt-txn:<receiptId>     → receipt:<receiptId>
 *  - dedup_hash = ai-inbox:<batchId>:<subId>  → ai_inbox:<batchId>:<subId>
 *  - note 含 【小票:<商户> <receiptId>】        → receipt:<receiptId>
 * 注意：导入来源(import:*)的流水不算被某张凭证占用，仍可被可信编号/显式选择复用。
 */
export function claimsFromTxnRecord(row: { dedup_hash?: string | null; note?: string | null }): AssociationClaim[] {
  const out: AssociationClaim[] = [];
  const seen = new Set<string>();
  const add = (kind: AssociationSourceKind, id: string) => {
    const key = associationClaimKey(kind, id);
    if (!id || seen.has(key)) return;
    seen.add(key);
    out.push({ kind, id, key });
  };
  const dedup = typeof row.dedup_hash === 'string' ? row.dedup_hash : '';
  let m = /^pe-txn:(.+)$/.exec(dedup);
  if (m) add('payment_event', m[1]!);
  m = /^receipt-txn:(.+)$/.exec(dedup);
  if (m) add('receipt', m[1]!);
  m = /^ai-inbox:(.+)$/.exec(dedup);
  if (m) add('ai_inbox', m[1]!);
  // 导入来源的流水：记录为 bill_import 凭证占用，避免「同来源再导入一行同额」被误当候选/被抢占；
  // 不影响其他来源（支付事件/小票/AI 收件箱）按可信编号或显式选择复用该流水。
  if (dedup.startsWith('import:')) add('bill_import', dedup);
  const note = typeof row.note === 'string' ? row.note : '';
  const tag = /【小票[:：]([^】]*)】/.exec(note);
  if (tag) {
    const parts = tag[1]!.trim().split(/\s+/).filter((p) => p.length > 0);
    const receiptId = parts[parts.length - 1];
    if (receiptId) add('receipt', receiptId);
  }
  return out;
}

/** 纯规则：核对 凭证 vs 已有流水（本人 / 未删 / 已确认 / 方向 / 币种 / 金额）。 */
export function checkAssociationCompatibility(
  voucher: Pick<AssociationVoucher, 'ownerId' | 'amountCents' | 'direction' | 'currency'> & { transactionNo?: string | null },
  txn: Partial<AssociationTxn> & { amount?: unknown; owner_id?: string; type?: string; confirm_status?: string; deleted_at?: string | null; currency?: unknown },
): AssociationDifference[] {
  const diffs: AssociationDifference[] = [];
  const cur = normalizeCurrency(voucher.currency);
  if (txn.owner_id !== voucher.ownerId) {
    diffs.push({ field: 'owner_id', expected: voucher.ownerId, actual: txn.owner_id ?? null, message: '该流水不属于当前成员' });
  }
  if (txn.deleted_at) {
    diffs.push({ field: 'deleted_at', expected: null, actual: txn.deleted_at, message: '该流水已删除' });
  }
  if (txn.confirm_status !== 'confirmed') {
    diffs.push({ field: 'confirm_status', expected: 'confirmed', actual: txn.confirm_status ?? null, message: '该流水尚未确认，不能自动关联' });
  }
  if (txn.type !== voucher.direction) {
    diffs.push({ field: 'direction', expected: voucher.direction, actual: txn.type ?? null, message: '收支方向不一致' });
  }
  const txnCur = normalizeCurrency((txn as { currency?: unknown }).currency);
  if (txnCur !== cur) {
    diffs.push({ field: 'currency', expected: cur, actual: txnCur, message: '币种不一致' });
  }
  const txnCents = centsOf(txn.amount);
  if (txnCents === null || txnCents !== voucher.amountCents) {
    diffs.push({
      field: 'amount',
      expected: voucher.amountCents / 100,
      actual: typeof txn.amount === 'number' ? txn.amount : null,
      message: '金额不一致',
    });
  }
  const serial = typeof voucher.transactionNo === 'string' ? voucher.transactionNo.trim() : '';
  const txnSerial = typeof txn.channel_txn_no === 'string' ? txn.channel_txn_no.trim() : '';
  if (serial && txnSerial && serial !== txnSerial) {
    diffs.push({ field: 'channel_txn_no', expected: serial, actual: txnSerial, message: '交易单号不一致' });
  }
  return diffs;
}

const FIELD_TO_CONFLICT: Record<string, AssociationConflictCode> = {
  owner_id: 'transaction_owner_mismatch',
  deleted_at: 'transaction_deleted',
  confirm_status: 'transaction_not_confirmed',
  direction: 'direction_mismatch',
  currency: 'currency_mismatch',
  amount: 'amount_mismatch',
  channel_txn_no: 'transaction_no_conflict',
};

const TXN_COLS_BASE =
  'id, owner_id, amount, type, kind, source, confirm_status, occurred_at, category, note, counterparty, dedup_hash, deleted_at';

type DbLike = Database.Database;

const txnShapeCache = new WeakMap<object, { channel: boolean; events: boolean; inbox: boolean }>();

function dbShape(db: DbLike): { channel: boolean; events: boolean; inbox: boolean } {
  const hit = txnShapeCache.get(db as object);
  if (hit) return hit;
  const has = (name: string) =>
    Boolean(db.prepare(`SELECT 1 AS ok FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name));
  let channel = false;
  if (has('transactions')) {
    const cols = db.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name?: string }>;
    channel = cols.some((c) => c.name === 'channel_txn_no');
  }
  const shape = { channel, events: has('payment_events'), inbox: has('ai_inbox_items') };
  txnShapeCache.set(db as object, shape);
  return shape;
}

function txnCols(db: DbLike): string {
  return dbShape(db).channel ? `${TXN_COLS_BASE}, channel_txn_no` : TXN_COLS_BASE;
}

function loadTxnById(db: DbLike, id: string): AssociationTxn | undefined {
  return db.prepare(`SELECT ${txnCols(db)} FROM transactions WHERE id = ?`).get(id) as AssociationTxn | undefined;
}

/** 该流水当前被哪些凭证占用（来源表 + 交易自身 dedup/note 标记）。 */
export function claimsOfTransaction(db: DbLike, txn: { id: string; dedup_hash?: string | null; note?: string | null }): AssociationClaim[] {
  const out = claimsFromTxnRecord(txn);
  const seen = new Set(out.map((c) => c.key));
  const add = (kind: AssociationSourceKind, id: string) => {
    const key = associationClaimKey(kind, id);
    if (!id || seen.has(key)) return;
    seen.add(key);
    out.push({ kind, id, key });
  };
  const shape = dbShape(db);
  if (shape.events) {
    const rows = db
      .prepare(`SELECT id FROM payment_events WHERE linked_txn_id = ? AND status = 'resolved' AND deleted_at IS NULL`)
      .all(txn.id) as Array<{ id: string }>;
    for (const r of rows) add('payment_event', r.id);
  }
  if (shape.inbox) {
    const rows = db
      .prepare(`SELECT batch_id, sub_item_id FROM ai_inbox_items WHERE result_id = ? AND status = 'committed' AND action_type = 'transaction'`)
      .all(txn.id) as Array<{ batch_id: string; sub_item_id: string }>;
    for (const r of rows) add('ai_inbox', `${r.batch_id}:${r.sub_item_id}`);
  }
  return out;
}

type Evaluated = {
  txn: AssociationTxn;
  matchedBy: AssociationMatchedBy;
  differences: AssociationDifference[];
  occupiedBy: AssociationClaim | null;
};

function evaluateTarget(db: DbLike, voucher: AssociationVoucher, txn: AssociationTxn, matchedBy: AssociationMatchedBy): Evaluated {
  const differences = checkAssociationCompatibility(voucher, txn as unknown as Record<string, unknown>);
  const ownKey = associationClaimKey(voucher.source, voucher.voucherId);
  let occupiedBy: AssociationClaim | null = null;
  if (txn.owner_id === voucher.ownerId) {
    const claims = claimsOfTransaction(db, txn);
    occupiedBy = claims.find((c) => c.kind === voucher.source && c.key !== ownKey) ?? null;
  }
  return { txn, matchedBy, differences, occupiedBy };
}

function toCandidate(db: DbLike, txn: AssociationTxn): AssociationCandidate {
  void db;
  return {
    transaction_id: txn.id,
    amount_cents: centsOf(txn.amount) ?? 0,
    type: txn.type,
    kind: txn.kind,
    occurred_at: txn.occurred_at,
    category: txn.category ?? null,
    note: txn.note ?? null,
    counterparty: txn.counterparty ?? null,
    source: txn.source ?? null,
  };
}

/**
 * 无可靠编号时的候选：同一成员、未删、已确认、方向/币种/金额一致、同一北京自然日，且未被同来源类型的其他凭证占用。
 * 不做任何自动选择或写入。
 */
export function findAssociationCandidates(db: DbLike, voucher: AssociationVoucher): AssociationCandidate[] {
  const currency = normalizeCurrency(voucher.currency);
  if (currency !== 'CNY' || !Number.isFinite(voucher.amountCents) || voucher.amountCents <= 0) return [];
  const day = beijingDay(voucher.occurredAt);
  if (!day) return [];
  const rows = db
    .prepare(
      `SELECT ${txnCols(db)} FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = ?
        ORDER BY occurred_at DESC, created_at DESC, id ASC`,
    )
    .all(voucher.ownerId, voucher.direction) as AssociationTxn[];
  const out: AssociationCandidate[] = [];
  for (const txn of rows) {
    if (centsOf(txn.amount) !== voucher.amountCents) continue;
    if (beijingDay(txn.occurred_at) !== day) continue;
    const ownKey = associationClaimKey(voucher.source, voucher.voucherId);
    const claims = claimsOfTransaction(db, txn);
    if (claims.some((c) => c.kind === voucher.source && c.key !== ownKey)) continue;
    out.push(toCandidate(db, txn));
  }
  return out;
}

function emptyResult(currency: string): AssociationResult {
  return {
    decision: 'create',
    reason: '',
    transactionId: null,
    matchedBy: null,
    candidates: [],
    differences: [],
    conflicts: [],
    currency,
  };
}

function conflictResult(currency: string, reason: string, conflicts: AssociationConflict[], differences: AssociationDifference[]): AssociationResult {
  return { ...emptyResult(currency), decision: 'conflict', reason, conflicts, differences };
}

function conflictsFromEvaluation(ev: Evaluated): { conflicts: AssociationConflict[]; differences: AssociationDifference[] } {
  const conflicts: AssociationConflict[] = [];
  const differences: AssociationDifference[] = [];
  for (const d of ev.differences) {
    differences.push(d);
    conflicts.push({
      code: FIELD_TO_CONFLICT[d.field] ?? 'invalid_voucher',
      message: d.message,
      transactionId: ev.txn.id,
    });
  }
  if (ev.occupiedBy) {
    conflicts.push({
      code: 'transaction_occupied',
      message: '该流水已被另一条同来源凭证占用，未覆盖原关联',
      transactionId: ev.txn.id,
      claimedBy: ev.occupiedBy.key,
    });
  }
  return { conflicts, differences };
}

/**
 * 关联判断（不写库）：
 *  1) 显式 skip → skip；
 *  2) 显式 link → 核对指定流水（不符/被占用 → conflict）；
 *  3) 可信编号 / 支付事件绑定 / 已确认关系 → 只复用「本人+未删+已确认+方向+币种+金额」全部相符且未被同来源占用的流水；
 *     存在可信指向但不符 → conflict（返回差异，不覆盖、不新建）；
 *  4) 无可靠编号 → 有候选也绝不自动关联：有同日同额候选 → needs_confirmation（候选列表）；用户显式 new → create；
 *     无候选 → create。
 */
export function associateVoucher(db: DbLike, voucher: AssociationVoucher): AssociationResult {
  const currency = normalizeCurrency(voucher.currency);
  const base = emptyResult(currency);

  if (!Number.isFinite(voucher.amountCents) || voucher.amountCents <= 0 || !beijingDay(voucher.occurredAt)) {
    return conflictResult(currency, 'invalid_voucher', [
      { code: 'invalid_voucher', message: '凭证金额或发生时间无效，无法关联' },
    ], []);
  }
  if (voucher.direction !== 'expense' && voucher.direction !== 'income') {
    return conflictResult(currency, 'invalid_voucher', [{ code: 'direction_mismatch', message: '凭证收支方向无效' }], []);
  }
  if (currency !== 'CNY') {
    return conflictResult(currency, 'unsupported_currency', [
      { code: 'unsupported_currency', message: '账本目前仅支持人民币（CNY）流水，不能关联外币凭证' },
    ], [{ field: 'currency', expected: 'CNY', actual: currency, message: '币种不在账本支持范围内' }]);
  }

  const explicit = voucher.explicit ?? null;
  if (explicit && explicit.action === 'skip') {
    return { ...base, decision: 'skip', reason: 'explicit_skip' };
  }
  if (explicit && explicit.action === 'link') {
    const txn = loadTxnById(db, explicit.transactionId);
    if (!txn) {
      return conflictResult(currency, 'transaction_not_found', [
        { code: 'transaction_not_found', message: '要关联的流水不存在', transactionId: explicit.transactionId },
      ], []);
    }
    const ev = evaluateTarget(db, voucher, txn, 'explicit_choice');
    if (ev.differences.length === 0 && !ev.occupiedBy) {
      return { ...base, decision: 'reuse', reason: 'explicit_choice', transactionId: txn.id, matchedBy: 'explicit_choice' };
    }
    const merged = conflictsFromEvaluation(ev);
    return conflictResult(currency, ev.occupiedBy ? 'transaction_occupied' : 'explicit_choice_conflict', merged.conflicts, merged.differences);
  }

  // ---- 可信指向 ----
  const trusted: Array<{ txn: AssociationTxn; matchedBy: AssociationMatchedBy }> = [];
  const preConflicts: AssociationConflict[] = [];
  const shape = dbShape(db);
  const seenTxn = new Set<string>();
  const pushTrusted = (txn: AssociationTxn | undefined, matchedBy: AssociationMatchedBy) => {
    if (!txn || seenTxn.has(txn.id)) return;
    seenTxn.add(txn.id);
    trusted.push({ txn, matchedBy });
  };
  const loadEvent = (eventId: string): Record<string, unknown> | undefined =>
    shape.events
      ? (db.prepare(`SELECT id, owner_id, status, linked_txn_id, deleted_at, transaction_no FROM payment_events WHERE id = ?`).get(eventId) as
          | Record<string, unknown>
          | undefined)
      : undefined;

  if (voucher.confirmedTransactionId) {
    const txn = loadTxnById(db, voucher.confirmedTransactionId);
    if (txn) pushTrusted(txn, 'existing_relation');
    else preConflicts.push({ code: 'transaction_not_found', message: '已确认关联的流水不存在', transactionId: voucher.confirmedTransactionId });
  }

  if (voucher.paymentEventId) {
    const ev = loadEvent(voucher.paymentEventId);
    if (!ev || ev.deleted_at) {
      preConflicts.push({ code: 'event_unavailable', message: '绑定的支付事件不存在或已删除' });
    } else if (ev.owner_id !== voucher.ownerId) {
      preConflicts.push({ code: 'event_owner_mismatch', message: '绑定的支付事件不属于当前成员' });
    } else if (ev.status === 'resolved' && typeof ev.linked_txn_id === 'string' && ev.linked_txn_id) {
      const txn = loadTxnById(db, ev.linked_txn_id);
      if (txn) pushTrusted(txn, 'payment_event');
      else preConflicts.push({ code: 'transaction_not_found', message: '支付事件关联的流水不存在', transactionId: ev.linked_txn_id });
    }
  }

  const serial = typeof voucher.transactionNo === 'string' ? voucher.transactionNo.trim() : '';
  if (serial) {
    if (shape.channel) {
      const rows = db
        .prepare(
          `SELECT ${txnCols(db)} FROM transactions
            WHERE owner_id = ? AND deleted_at IS NULL AND TRIM(COALESCE(channel_txn_no, '')) = ?
            ORDER BY created_at ASC, id ASC`,
        )
        .all(voucher.ownerId, serial) as AssociationTxn[];
      for (const t of rows) pushTrusted(t, 'trusted_serial');
    }
    if (shape.events) {
      const evs = db
        .prepare(
          `SELECT id, linked_txn_id FROM payment_events
            WHERE owner_id = ? AND deleted_at IS NULL AND status = 'resolved'
              AND linked_txn_id IS NOT NULL AND TRIM(COALESCE(transaction_no, '')) = ?`,
        )
        .all(voucher.ownerId, serial) as Array<{ id: string; linked_txn_id: string }>;
      for (const ev of evs) {
        if (voucher.paymentEventId && ev.id === voucher.paymentEventId) continue;
        const txn = loadTxnById(db, ev.linked_txn_id);
        if (txn) pushTrusted(txn, 'payment_event');
      }
    }
  }

  if (trusted.length > 0) {
    const evaluated = trusted.map((t) => evaluateTarget(db, voucher, t.txn, t.matchedBy));
    // B1：可信指向必须全部相符才复用。任一绑定/编号指向的流水本人/方向/币种/金额/状态不符或被占用，
    // 都返回差异与冲突，绝不忽略该指向去挑另一笔「恰好相符」的流水（否则事件仍绑旧账而小票挂到新账）。
    const incompatible = evaluated.filter((e) => e.differences.length > 0 || e.occupiedBy);
    if (incompatible.length === 0) {
      const reusable = evaluated[0]!;
      const reason =
        reusable.matchedBy === 'existing_relation'
          ? 'confirmed_relation'
          : reusable.matchedBy === 'payment_event'
            ? 'payment_event_binding'
            : 'trusted_serial_match';
      return { ...base, decision: 'reuse', reason, transactionId: reusable.txn.id, matchedBy: reusable.matchedBy };
    }
    const allConflicts: AssociationConflict[] = [];
    const allDifferences: AssociationDifference[] = [];
    const seenConf = new Set<string>();
    for (const ev of evaluated) {
      const c = conflictsFromEvaluation(ev);
      for (const con of c.conflicts) {
        const k = `${con.code}|${con.transactionId ?? ''}|${con.claimedBy ?? ''}`;
        if (seenConf.has(k)) continue;
        seenConf.add(k);
        allConflicts.push(con);
      }
      for (const d of c.differences) {
        if (!allDifferences.some((x) => x.field === d.field && x.actual === d.actual)) allDifferences.push(d);
      }
    }
    const hasOccupied = allConflicts.some((c) => c.code === 'transaction_occupied');
    return conflictResult(currency, hasOccupied ? 'transaction_occupied' : 'trusted_reference_conflict', allConflicts, allDifferences);
  }

  if (preConflicts.length > 0) {
    return conflictResult(currency, 'trusted_reference_unavailable', preConflicts, []);
  }

  // ---- 无可靠指向：只给候选，绝不自动关联 ----
  const candidates = findAssociationCandidates(db, voucher);
  if (explicit && explicit.action === 'new') {
    return { ...base, decision: 'create', reason: 'explicit_new', candidates };
  }
  if (candidates.length > 0) {
    return {
      ...base,
      decision: 'needs_confirmation',
      reason: candidates.length === 1 ? 'single_candidate_needs_confirmation' : 'multiple_candidates_need_confirmation',
      candidates,
    };
  }
  return { ...base, decision: 'create', reason: 'no_candidate' };
}

/** 供路由/领域层转成 HttpError(409, code, message, extra) 的统一载荷。 */
export function associationFailure(result: AssociationResult): { code: 'association_needs_confirmation' | 'association_conflict'; message: string; extra: Record<string, unknown> } {
  const needs = result.decision === 'needs_confirmation';
  const message = needs
    ? `发现 ${result.candidates.length} 笔同日同额候选流水，需明确选择关联哪一笔或新建，不会自动合并`
    : result.conflicts.map((c) => c.message).filter((v, i, a) => a.indexOf(v) === i).join('；') || '关联冲突';
  return {
    code: needs ? 'association_needs_confirmation' : 'association_conflict',
    message,
    extra: {
      association: result,
      differences: result.differences,
      conflicts: result.conflicts,
      candidates: result.candidates,
    },
  };
}

export const ASSOCIATION_LEDGER_SOURCES = LEDGER_SOURCES;
