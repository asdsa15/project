/**
 * LifeOS v1.6 A 记账准确性：支付事件（payment_events）领域逻辑。
 *
 * 设计要点（与方案 A.1 场景矩阵 / Android PaymentParser.Kind 对齐）：
 *  - kind: payment（普通支付）/ transfer（转账、AA/群收款）/ red_packet（红包，收/发）/
 *          refund（退款，含部分退款）/ auto_debit（自动扣款、免密支付、自动续费）/
 *          internal_move（内部划转：还款、提现、余额宝/零钱通/理财等，只记事件不计收支）。
 *  - 红包/缺金额项：needs_amount=1、amount_cents 可为 null，status='pending'；补金额前绝不生成 transactions。
 *  - internal_move：exclude_from_ledger=1、status='recorded'，resolve 只补金额并置 resolved，不生成 transactions
 *    （仅当 resolve 显式提交其他最终 kind 时按最终 kind 入账）。
 *  - 补金额（resolve）：生成关联 transactions（dedup_hash = pe-txn:<event.id>）并置 status='resolved'；
 *    重复请求幂等（已 resolved 直接返回原关联交易）；红包补金额后才计入收入（direction 未知按 income）。
 *  - 核对提交最终值（B2）：resolve 可选提交 kind / type(或 direction) / category / category_source /
 *    occurred_at / note，显式值优先于事件原值；只传金额的老调用行为不变；已 resolved 事件再次 resolve 原样返回首次结果。
 *  - 忽略：status='ignored'；删除：软删事件（deleted_at），不删除已关联的交易。
 *  - 识图：仅提供提示词/解析/回填，不自动入账；事件必须由用户确认（resolve）才生成交易。
 *  - 全部读写按 owner_id 隔离（private），访问他人事件按 404 处理，不泄露存在性。
 */
import { createHash, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import { normalizeImportDate } from './import-csv.js';
import { publishAfterCommit } from './event-bus.js';
import { autoCategorizeTransactionRow } from './txn-rules.js';
import {
  associateVoucher,
  associationFailure,
  type AssociationChoice,
  type AssociationVoucher,
} from './receipt-association.js';

export const PAYMENT_EVENT_KINDS = [
  'payment',
  'transfer',
  'red_packet',
  'refund',
  'auto_debit',
  'internal_move',
] as const;
export type PaymentEventKind = (typeof PAYMENT_EVENT_KINDS)[number];

export const PAYMENT_EVENT_DIRECTIONS = ['expense', 'income', 'refund', 'unknown'] as const;
export type PaymentEventDirection = (typeof PAYMENT_EVENT_DIRECTIONS)[number];

export const PAYMENT_EVENT_STATUSES = ['pending', 'recorded', 'resolved', 'ignored'] as const;
export type PaymentEventStatus = (typeof PAYMENT_EVENT_STATUSES)[number];

/** 服务端创建/识图事件的规则版本（Android 本地解析为 payment-rules-2026.12.21.2） */
export const PAYMENT_EVENT_RULE_VERSION = 'payment-events-2026.12.21.1';

/** 金额上限：1e11 分 = 10 亿元，防脏数据 */
export const MAX_AMOUNT_CENTS = 100_000_000_000;

export function isPaymentEventKind(v: unknown): v is PaymentEventKind {
  return typeof v === 'string' && (PAYMENT_EVENT_KINDS as readonly string[]).includes(v);
}

export function isPaymentEventDirection(v: unknown): v is PaymentEventDirection {
  return typeof v === 'string' && (PAYMENT_EVENT_DIRECTIONS as readonly string[]).includes(v);
}

export function isPaymentEventStatus(v: unknown): v is PaymentEventStatus {
  return typeof v === 'string' && (PAYMENT_EVENT_STATUSES as readonly string[]).includes(v);
}

/** 宽松方向归一（识图/文本 → expense/income/refund/unknown），永不 throw */
export function normalizePaymentEventDirection(raw: unknown): PaymentEventDirection {
  if (typeof raw !== 'string') return 'unknown';
  const t = raw.trim().toLowerCase().replace(/\s+/g, '');
  if (t === '') return 'unknown';
  if (['expense', '支出', '付款', '支付', '消费', '扣款', 'out', 'debit'].includes(t)) return 'expense';
  if (['income', '收入', '收款', '入账', '到账', '收到', 'in', 'credit'].includes(t)) return 'income';
  if (['refund', '退款', '退回', '退还', '已退款'].includes(t)) return 'refund';
  return 'unknown';
}

/** 宽松场景归一（识图 → PaymentEventKind），无法识别回退 payment */
export function normalizePaymentEventKind(raw: unknown): PaymentEventKind {
  if (typeof raw !== 'string') return 'payment';
  const t = raw.trim().toLowerCase().replace(/\s+/g, '');
  if (t === '') return 'payment';
  if ((PAYMENT_EVENT_KINDS as readonly string[]).includes(t)) return t as PaymentEventKind;
  if (t === 'redpacket') return 'red_packet';
  if (t === 'autodebit') return 'auto_debit';
  if (t === 'internalmove') return 'internal_move';
  if (/退款|退回|退还/.test(t)) return 'refund';
  if (/内部划转|内部转账|内部搬移|不计收支|还款|提现|零钱通|余额宝|理财|转入零钱|零钱充值|资金归集/.test(t)) {
    return 'internal_move';
  }
  if (/红包|拼手气/.test(t)) return 'red_packet';
  if (/自动扣款|免密支付|自动续费|代扣|自动缴费/.test(t)) return 'auto_debit';
  if (/转账|aa收款|群收款/.test(t)) return 'transfer';
  return 'payment';
}

function sha256(input: string): string {
  return createHash('sha256').update(input, 'utf8').digest('hex');
}

function cleanStr(v: unknown, maxLen: number): string | null {
  if (typeof v !== 'string') return null;
  const s = v.trim();
  if (s === '') return null;
  return s.length > maxLen ? s.slice(0, maxLen) : s;
}

/** 通知脱敏摘要：去掉控制字符、压缩空白、最多 200 字（超长以省略号截断，总长 ≤ 200）。 */
export function sanitizeRawSummary(v: unknown): string | null {
  if (typeof v !== 'string') return null;
  const cleaned = v
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (cleaned === '') return null;
  return cleaned.length > 200 ? `${cleaned.slice(0, 199)}…` : cleaned;
}

/** auto_imported 宽松布尔：true / 1 / 'true' / '1' / 'yes'。 */
function parseAutoImportedFlag(v: unknown): boolean {
  if (v === true || v === 1) return true;
  if (typeof v === 'string') {
    const s = v.trim().toLowerCase();
    return s === 'true' || s === '1' || s === 'yes';
  }
  return false;
}

/** 单号/订单号：模型偶尔把纯数字单号直接输出成 number（如 4200001234），安全转成字符串。 */
function cleanTxnNo(v: unknown, maxLen: number): string | null {
  if (typeof v === 'number' && Number.isFinite(v)) {
    const s = Number.isInteger(v) ? v.toFixed(0) : String(v);
    return s.length > maxLen ? s.slice(0, maxLen) : s;
  }
  return cleanStr(v, maxLen);
}

// ---------------------------------------------------------------------------
// 识图：提示词 + 结果归一（纯函数，可离线单测；不改现有 lib/recognize.ts）
// ---------------------------------------------------------------------------

export const PAYMENT_EVENT_RECOGNIZE_PROMPT = [
  '你是 LifeOS 的支付截图识别助手。请从这张支付/账单截图中提取结构化信息，只输出一个 JSON 对象，不要 markdown 代码块，不要解释。',
  'JSON 字段（全部必填，不确定或截图里没有的用 null，严禁臆造）：',
  '{',
  '  "kind": "payment | transfer | red_packet | refund | auto_debit | internal_move",',
  '  "direction": "expense | income | refund | unknown",',
  '  "amount_cents": 实付金额（单位：分，正整数；优惠券/红包抵扣不算实付；红包未显示金额或看不到实付金额时为 null）,',
  '  "occurred_at": "ISO 8601 时间（带时区，如 2026-12-21T12:30:00+08:00）；看不到时为 null",',
  '  "merchant": "商户名称或 null",',
  '  "counterparty": "交易对方/收款人/付款人昵称或 null",',
  '  "transaction_no": "交易单号/订单号（纯数字或原样字符串）或 null",',
  '  "related_txn_no": "退款/部分退款对应的原交易单号，没有则 null",',
  '  "note": "商品说明或备注，简短，或 null",',
  '  "confidence": 0 到 1 之间的小数',
  '}',
  'kind 判定规则：',
  '- payment：普通消费/商户付款/收款码/面对面收款；',
  '- transfer：转账、AA 收款、群收款；',
  '- red_packet：微信红包/拼手气红包（收或发）；',
  '- refund：退款（含部分退款）；',
  '- auto_debit：自动扣款、免密支付、自动续费、代扣；',
  '- internal_move：信用卡/花呗/白条还款、提现、余额宝/零钱通/理财等自己账户间划转（不计收支）。',
].join('\n');

export type PaymentEventRecognizeMessage =
  | { role: 'system'; content: string }
  | { role: 'user'; content: Array<{ type: 'text'; text: string } | { type: 'image_url'; image_url: { url: string } }> };

/** 构造识图 messages（与 lib/recognize.ts 的 buildRecognizeMessages 同构，可被现有识图路径/独立路由复用） */
export function buildPaymentEventRecognizeMessages(dataUrl: string): PaymentEventRecognizeMessage[] {
  return [
    { role: 'system', content: PAYMENT_EVENT_RECOGNIZE_PROMPT },
    {
      role: 'user',
      content: [
        { type: 'text', text: '请识别这张图片，按要求返回 JSON。' },
        { type: 'image_url', image_url: { url: dataUrl } },
      ],
    },
  ];
}

export type NormalizedPaymentEventFields = {
  kind: PaymentEventKind;
  direction: PaymentEventDirection;
  amount_cents: number | null;
  occurred_at: string | null;
  merchant: string | null;
  counterparty: string | null;
  transaction_no: string | null;
  related_txn_no: string | null;
  note: string | null;
};

function parseAmountCentsLoose(v: unknown): number | null {
  if (typeof v === 'number') {
    return Number.isInteger(v) && v > 0 && v <= MAX_AMOUNT_CENTS ? v : null;
  }
  if (typeof v === 'string') {
    const s = v.trim().replace(/[¥￥,，\s]/g, '');
    if (!/^\d+$/.test(s)) return null;
    const n = Number(s);
    return Number.isInteger(n) && n > 0 && n <= MAX_AMOUNT_CENTS ? n : null;
  }
  return null;
}

/**
 * 识图 JSON → 白名单字段（永不 throw）。amount_cents 必须是正整数分；
 * occurred_at 用 normalizeImportDate 归一（无时区按北京时间）；非法值置 null 并附 warnings。
 */
export function normalizePaymentEventRecognition(raw: unknown): {
  fields: NormalizedPaymentEventFields;
  warnings: string[];
} {
  const warnings: string[] = [];
  const src = raw !== null && typeof raw === 'object' && !Array.isArray(raw) ? (raw as Record<string, unknown>) : {};
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) warnings.push('result_not_object');

  let kind: PaymentEventKind = 'payment';
  if (typeof src.kind === 'string' && isPaymentEventKind(src.kind.trim().toLowerCase())) {
    kind = src.kind.trim().toLowerCase() as PaymentEventKind;
  } else if (typeof src.kind === 'string' && src.kind.trim() !== '') {
    kind = normalizePaymentEventKind(src.kind);
    if (kind === 'payment') warnings.push('kind_unknown_defaulted_payment');
  } else {
    warnings.push('kind_missing_defaulted_payment');
  }

  let direction: PaymentEventDirection = normalizePaymentEventDirection(src.direction);
  if (direction === 'unknown' && typeof src.direction === 'string' && src.direction.trim() !== '') {
    warnings.push('direction_unknown');
  }
  if (direction === 'unknown' && kind === 'refund') direction = 'refund';

  let amount: number | null = null;
  if (src.amount_cents !== undefined && src.amount_cents !== null) {
    amount = parseAmountCentsLoose(src.amount_cents);
    if (amount === null) warnings.push('amount_cents_invalid');
  } else if (typeof src.amount_yuan === 'number' || typeof src.amount_yuan === 'string') {
    // 兼容模型误用「元」：只接受正数，转成分
    const n = typeof src.amount_yuan === 'number' ? src.amount_yuan : Number(String(src.amount_yuan).replace(/[¥￥,，\s]/g, ''));
    if (Number.isFinite(n) && n > 0) {
      const cents = Math.round(n * 100);
      if (cents > 0 && cents <= MAX_AMOUNT_CENTS) amount = cents;
      else warnings.push('amount_cents_invalid');
    } else if (String(src.amount_yuan).trim() !== '') {
      warnings.push('amount_cents_invalid');
    }
  }

  let occurredAt: string | null = null;
  if (typeof src.occurred_at === 'string' && src.occurred_at.trim() !== '') {
    occurredAt = normalizeImportDate(src.occurred_at);
    if (occurredAt === null) warnings.push('occurred_at_invalid');
  }

  const fields: NormalizedPaymentEventFields = {
    kind,
    direction,
    amount_cents: amount,
    occurred_at: occurredAt,
    merchant: cleanStr(src.merchant, 120),
    counterparty: cleanStr(src.counterparty, 120),
    transaction_no: cleanTxnNo(src.transaction_no, 80),
    related_txn_no: cleanTxnNo(src.related_txn_no, 80),
    note: cleanStr(src.note, 300),
  };
  return { fields, warnings };
}

// ---------------------------------------------------------------------------
// 行类型 / 去重 / 视图
// ---------------------------------------------------------------------------

export type PaymentEventRow = {
  id: string;
  owner_id: string;
  kind: PaymentEventKind;
  direction: PaymentEventDirection;
  status: PaymentEventStatus;
  amount_cents: number | null;
  needs_amount: number;
  exclude_from_ledger: number;
  channel: string;
  source: string;
  package_name: string | null;
  merchant: string | null;
  counterparty: string | null;
  note: string | null;
  transaction_no: string | null;
  related_txn_no: string | null;
  dedup_hash: string | null;
  rule_version: string | null;
  raw_text: string | null;
  occurred_at: string;
  resolved_at: string | null;
  linked_txn_id: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  change_seq: number;
};

export type PaymentEventView = Omit<PaymentEventRow, 'needs_amount' | 'exclude_from_ledger'> & {
  needs_amount: boolean;
  exclude_from_ledger: boolean;
  /** 元（amount_cents/100），缺金额为 null */
  amount: number | null;
};

const EVENT_COLS = [
  'id', 'owner_id', 'kind', 'direction', 'status', 'amount_cents', 'needs_amount', 'exclude_from_ledger',
  'channel', 'source', 'package_name', 'merchant', 'counterparty', 'note', 'transaction_no', 'related_txn_no',
  'dedup_hash', 'rule_version', 'raw_text', 'occurred_at', 'resolved_at', 'linked_txn_id',
  'created_at', 'updated_at', 'deleted_at', 'change_seq',
].join(', ');

export function toPaymentEventView(row: PaymentEventRow): PaymentEventView {
  return {
    ...row,
    needs_amount: row.needs_amount === 1,
    exclude_from_ledger: row.exclude_from_ledger === 1,
    amount: row.amount_cents === null ? null : row.amount_cents / 100,
  };
}

export type PaymentEventDedupParts = {
  kind: PaymentEventKind;
  direction: PaymentEventDirection;
  amount_cents: number | null;
  occurred_at: string;
  transaction_no: string | null;
  merchant: string | null;
  counterparty: string | null;
  note: string | null;
  dedup_key?: string | null;
};

/** 去重键：owner 隔离 + 场景/方向/金额/时间/单号/商户/对方/备注/dedup_key 的 sha256 */
export function paymentEventDedupHash(ownerId: string, parts: PaymentEventDedupParts): string {
  const basis = [
    ownerId,
    parts.kind,
    parts.direction,
    parts.amount_cents ?? '',
    parts.occurred_at,
    parts.transaction_no ?? '',
    parts.merchant ?? '',
    parts.counterparty ?? '',
    parts.note ?? '',
    parts.dedup_key ?? '',
  ].join('|');
  return `pe:${sha256(basis)}`;
}

/** 元/分输入解析：{ amount_cents } 优先于 { amount }（元，可带两位小数） */
export function parseAmountInput(body: Record<string, unknown>): { provided: boolean; cents: number | null; error: string | null } {
  const hasCents = body.amount_cents !== undefined && body.amount_cents !== null;
  const hasYuan = body.amount !== undefined && body.amount !== null;
  if (!hasCents && !hasYuan) return { provided: false, cents: null, error: null };
  if (hasCents) {
    const v = body.amount_cents;
    if (typeof v !== 'number' || !Number.isInteger(v) || v <= 0 || v > MAX_AMOUNT_CENTS) {
      return { provided: true, cents: null, error: 'amount_cents 必须为正整数（单位：分）' };
    }
    return { provided: true, cents: v, error: null };
  }
  const raw = body.amount;
  let n: number;
  if (typeof raw === 'number') n = raw;
  else if (typeof raw === 'string' && /^\s*[+]?\d+(?:\.\d{1,2})?\s*$/.test(raw)) n = Number(raw);
  else return { provided: true, cents: null, error: 'amount 必须为最多两位小数的正数（单位：元）' };
  if (!Number.isFinite(n) || n <= 0) return { provided: true, cents: null, error: 'amount 必须为最多两位小数的正数（单位：元）' };
  const cents = Math.round(n * 100);
  if (cents <= 0 || cents > MAX_AMOUNT_CENTS) {
    return { provided: true, cents: null, error: 'amount 超出允许范围' };
  }
  return { provided: true, cents, error: null };
}

// ---------------------------------------------------------------------------
// DB 操作（全部 owner 隔离）
// ---------------------------------------------------------------------------

function getEventById(db: Database.Database, ownerId: string, id: string): PaymentEventRow | undefined {
  return db
    .prepare(`SELECT ${EVENT_COLS} FROM payment_events WHERE id = ? AND owner_id = ?`)
    .get(id, ownerId) as PaymentEventRow | undefined;
}

/** 查看单条（软删的视为不存在 → 404） */
export function findPaymentEvent(db: Database.Database, ownerId: string, id: string): PaymentEventRow {
  const row = getEventById(db, ownerId, id);
  if (!row || row.deleted_at !== null) {
    throw new HttpError(404, 'payment_event_not_found', '支付事件不存在或无权访问');
  }
  return row;
}

export function listPaymentEvents(
  db: Database.Database,
  ownerId: string,
  opts: { status?: string; kind?: string; limit?: number; includeDeleted?: boolean } = {},
): PaymentEventView[] {
  const where: string[] = ['owner_id = ?'];
  const params: unknown[] = [ownerId];
  if (!opts.includeDeleted) where.push('deleted_at IS NULL');
  if (opts.status && opts.status !== 'all') {
    if (!isPaymentEventStatus(opts.status)) throw new HttpError(400, 'invalid_status', 'status 不合法');
    where.push('status = ?');
    params.push(opts.status);
  }
  if (opts.kind && opts.kind !== 'all') {
    if (!isPaymentEventKind(opts.kind)) throw new HttpError(400, 'invalid_kind', 'kind 不合法');
    where.push('kind = ?');
    params.push(opts.kind);
  }
  const limit = Math.min(Math.max(Math.trunc(opts.limit ?? 100) || 100, 1), 500);
  const rows = db
    .prepare(
      `SELECT ${EVENT_COLS} FROM payment_events WHERE ${where.join(' AND ')} ORDER BY occurred_at DESC, created_at DESC, id DESC LIMIT ?`,
    )
    .all(...params, limit) as PaymentEventRow[];
  return rows.map(toPaymentEventView);
}

export type CreatePaymentEventInput = {
  kind?: unknown;
  direction?: unknown;
  amount?: unknown;
  amount_cents?: unknown;
  occurred_at?: unknown;
  merchant?: unknown;
  counterparty?: unknown;
  transaction_no?: unknown;
  related_txn_no?: unknown;
  note?: unknown;
  raw_text?: unknown;
  /** v1.9：原生上传的脱敏通知摘要（≤200 字）；无 raw_text 时写入 raw_text 列 */
  raw_summary?: unknown;
  /** v1.9：原生已通过旧队列入账的留痕事件；status=recorded，resolve 绝不生成第二笔交易 */
  auto_imported?: unknown;
  /** v1.9：部分原生上传直接带 dedup_hash；无 dedup_key 时作为去重键兜底 */
  dedup_hash?: unknown;
  /** v2.0：兼容客户端分类来源标记（事件表不落库该列，仅接收不报错） */
  category_source?: unknown;
  package_name?: unknown;
  channel?: unknown;
  source?: unknown;
  rule_version?: unknown;
  dedup_key?: unknown;
};

/**
 * 创建支付事件（去重）：同 owner 下 dedup_hash 相同的活跃事件直接返回已有记录（created=false）。
 * 红包/任何缺金额事件 needs_amount=true；internal_move 强制 exclude_from_ledger=true、默认 status='recorded'。
 */
export function createPaymentEvent(
  db: Database.Database,
  member: { id: string },
  input: CreatePaymentEventInput,
): { created: boolean; event: PaymentEventView } {
  const ownerId = member.id;
  const kindRaw = input.kind === undefined || input.kind === null || input.kind === '' ? 'payment' : input.kind;
  if (!isPaymentEventKind(kindRaw)) throw new HttpError(400, 'invalid_kind', 'kind 不合法');
  const kind = kindRaw;

  const amountParsed = parseAmountInput(input as Record<string, unknown>);
  if (amountParsed.error) throw new HttpError(400, 'invalid_amount', amountParsed.error);
  const amountCents = amountParsed.cents;

  let direction: PaymentEventDirection;
  if (input.direction === undefined || input.direction === null || input.direction === '') {
    direction = kind === 'refund' ? 'refund' : 'unknown';
  } else if (isPaymentEventDirection(input.direction)) {
    direction = input.direction;
  } else {
    throw new HttpError(400, 'invalid_direction', 'direction 不合法');
  }

  let occurredAt: string;
  if (input.occurred_at === undefined || input.occurred_at === null || input.occurred_at === '') {
    occurredAt = nowIso();
  } else if (typeof input.occurred_at === 'string') {
    const normalized = normalizeImportDate(input.occurred_at);
    if (normalized === null) throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 不是可识别的日期时间');
    occurredAt = normalized;
  } else {
    throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 必须是字符串');
  }

  const needsAmount = amountCents === null ? 1 : 0;
  const excludeFromLedger = kind === 'internal_move' ? 1 : 0;
  const autoImported = parseAutoImportedFlag(input.auto_imported);
  // 自动导入留痕：交易已由原生旧队列入账，事件置 recorded（已记录），不会再走 pending 重复确认；
  // resolve 对 recorded 的非内部划转事件只标记 resolved、绝不生成第二笔交易。
  const status: PaymentEventStatus = kind === 'internal_move' || autoImported ? 'recorded' : 'pending';
  const channel = cleanStr(input.channel, 32) ?? 'manual';
  const source = cleanStr(input.source, 32) ?? 'manual';
  const merchant = cleanStr(input.merchant, 120);
  const counterparty = cleanStr(input.counterparty, 120);
  const transactionNo = cleanStr(input.transaction_no, 80);
  const relatedTxnNo = cleanStr(input.related_txn_no, 80);
  const rawSummary = sanitizeRawSummary(input.raw_summary);
  const note = cleanStr(input.note, 300) ?? (autoImported ? rawSummary : null);
  const rawText = cleanStr(input.raw_text, 2000) ?? rawSummary;
  const packageName = cleanStr(input.package_name, 120);
  const ruleVersion = cleanStr(input.rule_version, 64) ?? PAYMENT_EVENT_RULE_VERSION;
  const dedup = paymentEventDedupHash(ownerId, {
    kind,
    direction,
    amount_cents: amountCents,
    occurred_at: occurredAt,
    transaction_no: transactionNo,
    merchant,
    counterparty,
    note,
    dedup_key: cleanStr(input.dedup_key, 120) ?? cleanStr(input.dedup_hash, 160),
  });

  const existing = db
    .prepare(`SELECT ${EVENT_COLS} FROM payment_events WHERE owner_id = ? AND dedup_hash = ? AND deleted_at IS NULL LIMIT 1`)
    .get(ownerId, dedup) as PaymentEventRow | undefined;
  if (existing) return { created: false, event: toPaymentEventView(existing) };

  const id = randomUUID();
  const ts = nowIso();
  const info = db
    .prepare(
      `INSERT OR IGNORE INTO payment_events
         (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger, channel, source,
          package_name, merchant, counterparty, note, transaction_no, related_txn_no, dedup_hash, rule_version,
          raw_text, occurred_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .run(
      id, ownerId, kind, direction, status, amountCents, needsAmount, excludeFromLedger, channel, source,
      packageName, merchant, counterparty, note, transactionNo, relatedTxnNo, dedup, ruleVersion,
      rawText, occurredAt, ts, ts,
    );
  if (info.changes === 0) {
    // 并发兜底：唯一索引命中 → 返回已有
    const again = db
      .prepare(`SELECT ${EVENT_COLS} FROM payment_events WHERE owner_id = ? AND dedup_hash = ? AND deleted_at IS NULL LIMIT 1`)
      .get(ownerId, dedup) as PaymentEventRow | undefined;
    if (again) return { created: false, event: toPaymentEventView(again) };
  }
  const createdEvent = toPaymentEventView(getEventById(db, ownerId, id)!);
  if (createdEvent.status === 'pending' || createdEvent.status === 'recorded') {
    publishAfterCommit(db, {
      type: 'reconcile_update',
      memberIds: [ownerId],
      resourceType: 'payment_event',
      resourceId: id,
      version: 1,
      payload: { status: createdEvent.status, kind: createdEvent.kind },
    });
  }
  return { created: true, event: createdEvent };
}

export type TransactionRow = Record<string, unknown> & {
  id: string;
  owner_id: string;
  amount: number;
  type: 'expense' | 'income';
  kind: string;
  source: string;
  dedup_hash: string | null;
  occurred_at: string;
};

const TXN_COLS =
  'id, owner_id, amount, type, category, category_source, trip_id, source, dedup_hash, confirm_status, note, split_json, kind, counterparty, related_txn_no, channel_txn_no, occurred_at, created_at, updated_at, deleted_at, change_seq';

function getTxnById(db: Database.Database, id: string): TransactionRow | undefined {
  return db.prepare(`SELECT ${TXN_COLS} FROM transactions WHERE id = ?`).get(id) as TransactionRow | undefined;
}

export type ResolvePaymentEventResult = {
  event: PaymentEventView;
  /** 关联生成的 transactions 行；内部划转/无需记账时为 null */
  transaction: TransactionRow | null;
  /** true = 重复请求命中已 resolved 事件，未新建任何记录 */
  idempotent: boolean;
};

const FINAL_CATEGORY_SOURCES = ['user', 'llm', 'rule', 'history', 'parser'] as const;

type ResolveFinalFields = {
  /** 调用方显式提交的最终类型（含 internal_move）；未提交时沿用事件的 kind */
  kind?: PaymentEventKind;
  /** 最终收支方向；未提交时沿用事件的推导规则 */
  type?: 'expense' | 'income';
  category?: string;
  categorySource?: string;
  occurredAt?: string;
  note?: string;
};

/**
 * B2：解析 resolve 可选的最终值（收件箱 / 核对页提交用户手选的最终类型、方向、分类、发生时间、备注）。
 * 全部缺省时返回空对象，老调用方（只传 amount / amount_cents）行为完全不变；非法值一律 400，不产生任何写入。
 */
function parseResolveFinalFields(input: Record<string, unknown>): ResolveFinalFields {
  const out: ResolveFinalFields = {};

  const rawKind = input.kind;
  if (rawKind !== undefined && rawKind !== null && rawKind !== '') {
    const k = typeof rawKind === 'string' ? rawKind.trim().toLowerCase() : '';
    if (!isPaymentEventKind(k)) {
      throw new HttpError(400, 'invalid_kind', `kind 必须为 ${PAYMENT_EVENT_KINDS.join(' / ')} 之一`);
    }
    out.kind = k;
  }

  const readDirection = (v: unknown, field: string): 'expense' | 'income' | undefined => {
    if (v === undefined || v === null || v === '') return undefined;
    if (v !== 'expense' && v !== 'income') {
      throw new HttpError(400, 'invalid_direction', `${field} 必须为 expense 或 income 之一`);
    }
    return v;
  };
  const typeFromType = readDirection(input.type, 'type');
  const typeFromDirection = readDirection(input.direction, 'direction');
  if (typeFromType && typeFromDirection && typeFromType !== typeFromDirection) {
    throw new HttpError(400, 'invalid_direction', 'type 与 direction 不一致');
  }
  const explicitType = typeFromType ?? typeFromDirection;
  if (explicitType) out.type = explicitType;

  if (input.category !== undefined && input.category !== null) {
    if (typeof input.category !== 'string') {
      throw new HttpError(400, 'invalid_category', 'category 必须为字符串');
    }
    const cat = input.category.trim();
    if (cat.length > 80) throw new HttpError(400, 'invalid_category', 'category 过长（最多 80 字符）');
    if (cat !== '') out.category = cat;
  }
  if (input.category_source !== undefined && input.category_source !== null && input.category_source !== '') {
    if (
      typeof input.category_source !== 'string' ||
      !(FINAL_CATEGORY_SOURCES as readonly string[]).includes(input.category_source)
    ) {
      throw new HttpError(400, 'invalid_category_source', `category_source 必须为 ${FINAL_CATEGORY_SOURCES.join(' / ')} 之一`);
    }
    // 只有显式提交了分类才接受来源；否则来源由服务端自动分类链路决定
    if (out.category !== undefined) out.categorySource = input.category_source;
  }
  if (out.category !== undefined && out.categorySource === undefined) out.categorySource = 'user';

  if (input.occurred_at !== undefined && input.occurred_at !== null && input.occurred_at !== '') {
    if (typeof input.occurred_at !== 'string') {
      throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 必须为 ISO 时间字符串');
    }
    const normalized = normalizeImportDate(input.occurred_at);
    if (!normalized || !normalized.includes('T')) {
      throw new HttpError(400, 'invalid_occurred_at', 'occurred_at 必须为有效的 ISO 日期时间（含时分）');
    }
    out.occurredAt = normalized;
  }

  if (input.note !== undefined && input.note !== null) {
    if (typeof input.note !== 'string') throw new HttpError(400, 'invalid_note', 'note 必须为字符串');
    const n = input.note.trim();
    if (n.length > 500) throw new HttpError(400, 'invalid_note', 'note 过长（最多 500 字符）');
    if (n !== '') out.note = n;
  }

  return out;
}

/**
 * B1：resolve 的显式关联选择。
 *  - transaction_id（或 associate_transaction_id）/ association={action:'link',transaction_id} → 关联指定已有流水；
 *  - create_new / force_new / associate_new / associate_action='new'（或 association={action:'new'}）→ 明确选择新建；
 *  - 缺省 → 无显式选择（走可信编号复用；无编号时遇到同日同额候选只返回 needs_confirmation）。
 */
function parsePaymentEventAssociationChoice(input: Record<string, unknown>): AssociationChoice | null {
  const raw = input.association ?? input.associate;
  if (raw && typeof raw === 'object') {
    const obj = raw as Record<string, unknown>;
    const action = typeof obj.action === 'string' ? obj.action.trim() : '';
    const tidRaw = obj.transaction_id ?? obj.transactionId;
    if (action === 'link' && typeof tidRaw === 'string' && tidRaw.trim() !== '') {
      return { action: 'link', transactionId: tidRaw.trim() };
    }
    if (action === 'new') return { action: 'new' };
    if (action === 'skip') return { action: 'skip' };
  }
  const tid = input.associate_transaction_id ?? input.transaction_id;
  if (typeof tid === 'string' && tid.trim() !== '') return { action: 'link', transactionId: tid.trim() };
  if (
    input.associate_new === true ||
    input.create_new === true ||
    input.force_new === true ||
    input.associate_action === 'new'
  ) {
    return { action: 'new' };
  }
  if (input.associate_action === 'skip') return { action: 'skip' };
  return null;
}

/**
 * 补金额 / 确认入账（幂等）：
 *  - 已 resolved → 原样返回事件与关联交易（idempotent=true），绝不重复生成交易；
 *  - ignored → 409；金额缺失（body 未给且事件也无金额）→ 400 amount_required；
 *  - 最终 kind 为 internal_move（未显式指定时继承事件）→ 只补金额并置 resolved，不生成 transactions（永不计收支）；
 *  - 其余场景 → 生成关联 transactions（kind 继承事件，红包补金额后才计收入），事件置 resolved 并写 linked_txn_id；
 *  - B2：body 可显式提交最终值 kind / type（或 direction）/ category / category_source / occurred_at / note，
 *    显式值优先于事件原值（只传 amount / amount_cents 的老调用行为不变）；已 resolved 事件再次 resolve 仍原样返回首次结果，
 *    绝不按新 body 改值（幂等）。非法最终值 → 400，不产生任何写入。
 */
export function resolvePaymentEvent(
  db: Database.Database,
  member: { id: string },
  id: string,
  input: Record<string, unknown>,
): ResolvePaymentEventResult {
  const ownerId = member.id;
  const event = findPaymentEvent(db, ownerId, id);

  if (event.status === 'resolved') {
    return {
      event: toPaymentEventView(event),
      transaction: event.linked_txn_id ? (getTxnById(db, event.linked_txn_id) ?? null) : null,
      idempotent: true,
    };
  }
  if (event.status === 'ignored') {
    throw new HttpError(409, 'event_ignored', '该支付事件已被忽略，不能补金额');
  }

  // B2：解析可选的最终值（缺省时为空对象）；非法值在写入前直接 400。
  const final = parseResolveFinalFields(input ?? {});
  const finalKind: PaymentEventKind = final.kind ?? event.kind;

  // v1.9 自动导入留痕事件（非内部划转、status='recorded'）：对应交易已由原生旧队列在账本中入账，
  // 这里只把事件标记为 resolved，绝不生成第二笔交易（幂等，无关联交易；缺金额也安全）。
  if (event.kind !== 'internal_move' && event.status === 'recorded') {
    const resolvedTs = nowIso();
    db.prepare(
      `UPDATE payment_events SET status = 'resolved', resolved_at = ?, updated_at = ?
       WHERE id = ? AND owner_id = ? AND status = 'recorded' AND deleted_at IS NULL`,
    ).run(resolvedTs, resolvedTs, id, ownerId);
    return { event: toPaymentEventView(getEventById(db, ownerId, id)!), transaction: null, idempotent: true };
  }

  const parsed = parseAmountInput(input ?? {});
  if (parsed.error) throw new HttpError(400, 'invalid_amount', parsed.error);
  const amountCents = parsed.provided ? parsed.cents : event.amount_cents;
  if (amountCents === null || amountCents === undefined) {
    throw new HttpError(400, 'amount_required', '该支付事件缺少金额，请提供 amount（元）或 amount_cents（分）');
  }

  const ts = nowIso();

  // 内部划转（最终 kind 为 internal_move，或事件本身是 internal_move 且未改类型）：只记录事件，不计收支；补金额后直接 resolved
  if (finalKind === 'internal_move') {
    if (event.status === 'recorded' && event.needs_amount === 0 && !parsed.provided) {
      // 已有金额且无需补：幂等返回，不改状态（保持 recorded：已记录不计收支）
      return { event: toPaymentEventView(event), transaction: null, idempotent: true };
    }
    db.prepare(
      `UPDATE payment_events SET kind = ?, amount_cents = ?, needs_amount = 0, status = 'resolved', resolved_at = ?, updated_at = ?
       WHERE id = ? AND owner_id = ? AND status IN ('pending','recorded') AND deleted_at IS NULL`,
    ).run(finalKind, amountCents, ts, ts, id, ownerId);
    return { event: toPaymentEventView(getEventById(db, ownerId, id)!), transaction: null, idempotent: false };
  }

  // 入账类型：调用方显式提交的最终方向优先；否则红包按事件方向（未知按收入，补金额后才计收入）、退款恒为收入、其余按方向（未知按支出）
  let type: 'expense' | 'income';
  if (final.type) type = final.type;
  else if (finalKind === 'red_packet') type = event.direction === 'expense' ? 'expense' : 'income';
  else if (finalKind === 'refund') type = 'income';
  else type = event.direction === 'income' ? 'income' : 'expense';

  let source: 'manual' | 'auto_notification' | 'import';
  if (finalKind === 'red_packet') source = 'manual';
  else if (event.channel === 'notification') source = 'auto_notification';
  else if (event.channel === 'csv') source = 'import';
  else source = 'manual';

  const note = final.note ?? (finalKind === 'red_packet' ? '由红包补全' : '由支付事件补全');
  const newDirection: PaymentEventDirection =
    final.type ?? (event.direction !== 'unknown' ? event.direction : type === 'income' ? 'income' : 'expense');
  const occurredAt = final.occurredAt ?? event.occurred_at;
  const finalCategory = final.category ?? null;
  const finalCategorySource = final.category !== undefined ? (final.categorySource ?? 'user') : null;
  const associationChoice = parsePaymentEventAssociationChoice(input ?? {});
  if (associationChoice && associationChoice.action === 'skip') {
    return {
      event: toPaymentEventView(event),
      transaction: event.linked_txn_id ? (getTxnById(db, event.linked_txn_id) ?? null) : null,
      idempotent: false,
    };
  }

  const txnId = randomUUID();
  const txnDedup = `pe-txn:${event.id}`;

  const run = db.transaction(() => {
    // 幂等保护：同一事件只允许一条关联交易（dedup_hash 唯一索引 + 先查后插）
    let linkedId = event.linked_txn_id;
    const existingByDedup = db.prepare(`SELECT id FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1`).get(txnDedup) as
      | { id: string }
      | undefined;
    if (existingByDedup) {
      linkedId = existingByDedup.id;
    } else if (!linkedId) {
      // B1 账单判断：可信渠道交易号 / 支付事件绑定 / 已确认关系 → 核对本人、方向、币种、金额、有效状态后复用；
      // 编号冲突或原账被占用 → 409 差异；无可靠编号 → 即使只有一笔同日同额候选也只返回候选，需用户显式选择。
      const voucher: AssociationVoucher = {
        source: 'payment_event',
        voucherId: event.id,
        ownerId,
        amountCents,
        direction: type,
        occurredAt,
        kind: finalKind,
        transactionNo: event.transaction_no,
        paymentEventId: event.id,
        explicit: associationChoice,
      };
      const assoc = associateVoucher(db, voucher);
      if (assoc.decision === 'conflict' || assoc.decision === 'needs_confirmation') {
        const failure = associationFailure(assoc);
        throw new HttpError(409, failure.code, failure.message, failure.extra);
      }
      if (assoc.decision === 'reuse' && assoc.transactionId) {
        linkedId = assoc.transactionId;
      } else {
        const channelNo = typeof event.transaction_no === 'string' && event.transaction_no.trim() !== '' ? event.transaction_no.trim() : null;
        const info = db
          .prepare(
            `INSERT OR IGNORE INTO transactions
               (id, owner_id, amount, type, category, category_source, source, dedup_hash, confirm_status, note,
                occurred_at, created_at, updated_at, kind, counterparty, related_txn_no, channel_txn_no)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'confirmed', ?, ?, ?, ?, ?, ?, ?, ?)`,
          )
          .run(
            txnId,
            ownerId,
            amountCents / 100,
            type,
            finalCategory,
            finalCategorySource,
            source,
            txnDedup,
            note,
            occurredAt,
            ts,
            ts,
            finalKind,
            event.counterparty ?? event.merchant ?? null,
            event.related_txn_no,
            channelNo,
          );
        if (info.changes > 0) {
          linkedId = txnId;
          // v2.0：补全入账的交易按「规则 → 历史同类」自动补分类（不覆盖用户分类）
          try {
            autoCategorizeTransactionRow(txnId, db);
          } catch {
            /* 自动分类失败不影响补金额入账 */
          }
        } else {
          const again = db.prepare(`SELECT id FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1`).get(txnDedup) as
            | { id: string }
            | undefined;
          linkedId = again?.id ?? linkedId;
        }
      }
    }
    db.prepare(
      `UPDATE payment_events
          SET kind = ?, exclude_from_ledger = 0, status = 'resolved', amount_cents = ?, needs_amount = 0, direction = ?, resolved_at = ?,
              linked_txn_id = ?, updated_at = ?
        WHERE id = ? AND owner_id = ? AND status IN ('pending','recorded') AND deleted_at IS NULL`,
    ).run(finalKind, amountCents, newDirection, ts, linkedId ?? null, ts, id, ownerId);
  });
  run();

  const finalEvent = toPaymentEventView(getEventById(db, ownerId, id)!);
  if (finalEvent.status === 'resolved') {
    return {
      event: finalEvent,
      transaction: finalEvent.linked_txn_id ? (getTxnById(db, finalEvent.linked_txn_id) ?? null) : null,
      idempotent: false,
    };
  }
  return { event: finalEvent, transaction: null, idempotent: false };
}

export type IgnorePaymentEventResult = { event: PaymentEventView; idempotent: boolean };

export type BatchResolvePaymentEventsResult = {
  resolved: number;
  skipped: number;
  remaining_pending: number;
  /** 因存在同日同额候选流水、需要用户显式选择而未自动入账的事件数（B1） */
  needs_confirmation?: number;
};

/**
 * v2.5.15：一次性批量入账已积压的 pending 支付事件（默认仅 source='csv' 导入积压，也可传 'all'）。
 * 仅处理金额明确（amount_cents > 0 且 needs_amount = 0）且方向明确（expense/income/refund）的事件；
 * 缺金额或方向不明的事件保留在待核对中，绝不盲目入账。
 */
export function batchResolvePendingPaymentEvents(
  db: Database.Database,
  member: { id: string },
  opts?: { source?: 'csv' | 'all' },
): BatchResolvePaymentEventsResult {
  const ownerId = member.id;
  const sourceFilter = opts?.source === 'all' ? '' : ` AND source = 'csv'`;
  const rows = db
    .prepare(
      `SELECT id, kind, direction, amount_cents, needs_amount, note, counterparty
         FROM payment_events
        WHERE owner_id = ? AND deleted_at IS NULL AND status = 'pending'${sourceFilter}
        ORDER BY occurred_at ASC, id ASC`,
    )
    .all(ownerId) as Array<{
    id: string;
    kind: PaymentEventKind;
    direction: PaymentEventDirection;
    amount_cents: number | null;
    needs_amount: number;
    note: string | null;
    counterparty: string | null;
  }>;

  let resolved = 0;
  let skipped = 0;
  let needsConfirmation = 0;
  const run = db.transaction(() => {
    for (const row of rows) {
      if (row.kind === 'internal_move') {
        resolvePaymentEvent(db, member, row.id, {});
        resolved += 1;
        continue;
      }
      const hasAmount = row.needs_amount === 0 && row.amount_cents !== null && row.amount_cents > 0;
      const hasDirection = row.direction === 'expense' || row.direction === 'income' || row.direction === 'refund';
      if (!hasAmount || !hasDirection) {
        skipped += 1;
        continue;
      }
      const finalInput: Record<string, unknown> = {};
      if (row.kind === 'refund') finalInput.category = '退款';
      else if (row.kind === 'transfer') finalInput.category = '转账';
      else if (row.kind === 'red_packet') finalInput.category = '红包';
      if (row.note && row.note.trim() !== '') finalInput.note = row.note.trim();
      else if (row.counterparty && row.counterparty.trim() !== '') finalInput.note = row.counterparty.trim();
      try {
        resolvePaymentEvent(db, member, row.id, finalInput);
        resolved += 1;
      } catch (err) {
        // B1：存在同日同额候选但无可靠编号时绝不自动关联，批量入账跳过该事件、留给用户逐笔选择。
        if (err instanceof HttpError && err.code === 'association_needs_confirmation') {
          skipped += 1;
          needsConfirmation += 1;
          continue;
        }
        throw err;
      }
    }
  });
  run();

  const remainingRow = db
    .prepare(
      `SELECT COUNT(1) AS cnt FROM payment_events
        WHERE owner_id = ? AND deleted_at IS NULL AND status = 'pending'`,
    )
    .get(ownerId) as { cnt: number } | undefined;

  return {
    resolved,
    skipped,
    remaining_pending: Number(remainingRow?.cnt ?? 0),
    ...(needsConfirmation > 0 ? { needs_confirmation: needsConfirmation } : {}),
  };
}

/** 忽略事件：pending/recorded → ignored（幂等）；已 resolved 不可忽略（409，需先处理关联交易/删除事件） */
export function ignorePaymentEvent(db: Database.Database, member: { id: string }, id: string): IgnorePaymentEventResult {
  const ownerId = member.id;
  const event = findPaymentEvent(db, ownerId, id);
  if (event.status === 'resolved') {
    throw new HttpError(409, 'event_resolved', '该支付事件已入账（resolved），不能忽略');
  }
  if (event.status === 'ignored') return { event: toPaymentEventView(event), idempotent: true };
  const ts = nowIso();
  // B1：记住忽略前状态（pending/recorded），取消忽略时精确还原，避免把旧「已按旧队列入账」的 recorded 事件误当 pending 再入账。
  db.prepare(
    `UPDATE payment_events SET status = 'ignored', ignored_prev_status = status, updated_at = ? WHERE id = ? AND owner_id = ? AND status IN ('pending','recorded') AND deleted_at IS NULL`,
  ).run(ts, id, ownerId);
  return { event: toPaymentEventView(getEventById(db, ownerId, id)!), idempotent: false };
}

/** B1：解除已入账支付事件与流水的错误关联（仅 resolved 可解除；幂等：未关联时也可调用）。 */
export type UnlinkPaymentEventResult = {
  ok: true;
  event: PaymentEventView;
  /** 本事件自动生成、随解除关联一起软删的流水 id；复用既有原账时为 null（原账不删不改）。 */
  removed_transaction_id: string | null;
  note: string;
};

export function unlinkPaymentEvent(db: Database.Database, member: { id: string }, id: string): UnlinkPaymentEventResult {
  const ownerId = member.id;
  const event = findPaymentEvent(db, ownerId, id);
  if (event.status !== 'resolved') {
    throw new HttpError(409, 'event_not_resolved', '只有已入账（resolved）的支付事件才能解除关联');
  }
  if (event.kind !== 'internal_move' && !event.linked_txn_id) {
    // v1.9 自动导入留痕事件：resolved 但从未由本接口生成/关联交易，不能回到 pending（否则会重复入账）
    throw new HttpError(409, 'event_not_unlinkable', '该事件没有可解除的关联流水');
  }
  const ts = nowIso();
  let removed: string | null = null;
  const run = db.transaction(() => {
    const linkedId = event.linked_txn_id;
    if (linkedId) {
      const txn = db
        .prepare(`SELECT id, owner_id, dedup_hash, deleted_at FROM transactions WHERE id = ?`)
        .get(linkedId) as { id: string; owner_id: string; dedup_hash: string | null; deleted_at: string | null } | undefined;
      // 只有「由本事件自动生成」的流水才随解除关联软删（dedup_hash = pe-txn:<event.id>）。
      // 复用的手工账/其他凭证已确认的原账绝不删除、不改写，只解除事件绑定，避免误伤同额其他账。
      if (txn && txn.owner_id === ownerId && txn.deleted_at === null && txn.dedup_hash === `pe-txn:${event.id}`) {
        db.prepare(`UPDATE transactions SET deleted_at = ?, updated_at = ? WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).run(
          ts,
          ts,
          linkedId,
          ownerId,
        );
        removed = linkedId;
      }
    }
    // 非内部划转事件回到 pending（待入账/待选候选）；只有 internal_move 回到 recorded（不计收支的已记录态）。
    // 不能回 recorded：非 internal_move 的 recorded 在 resolvePaymentEvent 中是「旧队列已入账的留痕事件」，再次 resolve 只会被标记 resolved 而不生成交易。
    const nextStatus: PaymentEventStatus = event.kind === 'internal_move' ? 'recorded' : 'pending';
    db.prepare(
      `UPDATE payment_events SET status = ?, linked_txn_id = NULL, resolved_at = NULL, updated_at = ?
        WHERE id = ? AND owner_id = ? AND status = 'resolved' AND deleted_at IS NULL`,
    ).run(nextStatus, ts, id, ownerId);
  });
  run();
  const finalEvent = toPaymentEventView(getEventById(db, ownerId, id)!);
  return {
    ok: true,
    event: finalEvent,
    removed_transaction_id: removed,
    note: removed
      ? '已解除关联并删除本事件自动生成的流水，事件回到待入账状态'
      : '已解除关联；原流水保留不变，事件回到待入账状态',
  };
}

/** B1：取消忽略（仅 ignored → pending/recorded；幂等：未忽略时拒绝）。 */
export function restorePaymentEvent(db: Database.Database, member: { id: string }, id: string): { ok: true; event: PaymentEventView } {
  const ownerId = member.id;
  const event = findPaymentEvent(db, ownerId, id);
  if (event.status !== 'ignored') {
    throw new HttpError(409, 'event_not_ignored', '只有已忽略（ignored）的支付事件才能取消忽略');
  }
  const prev = (db.prepare(`SELECT ignored_prev_status FROM payment_events WHERE id = ? AND owner_id = ?`).get(id, ownerId) as
    | { ignored_prev_status: string | null }
    | undefined)?.ignored_prev_status;
  // 新数据按忽略前状态精确还原；旧数据（无记录）保守回 pending（internal_move 回 recorded 不影响账本）
  const nextStatus: PaymentEventStatus = prev === 'recorded' || prev === 'pending' ? prev : event.kind === 'internal_move' ? 'recorded' : 'pending';
  db.prepare(
    `UPDATE payment_events SET status = ?, ignored_prev_status = NULL, updated_at = ? WHERE id = ? AND owner_id = ? AND status = 'ignored' AND deleted_at IS NULL`,
  ).run(nextStatus, nowIso(), id, ownerId);
  return { ok: true, event: toPaymentEventView(getEventById(db, ownerId, id)!) };
}

export type DeletePaymentEventResult = {
  deleted: boolean;
  already_deleted: boolean;
  /** 已有关联交易时删除事件不删除交易（交易由用户自行在账单里处理） */
  linked_transaction_kept: boolean;
  event: PaymentEventView;
};

/** 删除事件（软删，幂等）：不删除已关联的 transactions 行 */
export function deletePaymentEvent(db: Database.Database, member: { id: string }, id: string): DeletePaymentEventResult {
  const ownerId = member.id;
  const event = getEventById(db, ownerId, id);
  if (!event) throw new HttpError(404, 'payment_event_not_found', '支付事件不存在或无权访问');
  if (event.deleted_at !== null) {
    return { deleted: false, already_deleted: true, linked_transaction_kept: event.linked_txn_id !== null, event: toPaymentEventView(event) };
  }
  const ts = nowIso();
  db.prepare(`UPDATE payment_events SET deleted_at = ?, updated_at = ? WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).run(
    ts,
    ts,
    id,
    ownerId,
  );
  const row = getEventById(db, ownerId, id)!;
  const hasTxn = row.linked_txn_id !== null && getTxnById(db, row.linked_txn_id) !== undefined;
  return { deleted: true, already_deleted: false, linked_transaction_kept: hasTxn, event: toPaymentEventView(row) };
}

/**
 * 识图回填（不自动入账）：把识别到的字段只填入事件当前为空/unknown 的位置，
 * 绝不创建 transactions、绝不改 status 为 resolved。返回更新后的事件。
 */
export function fillPaymentEventFromRecognition(
  db: Database.Database,
  member: { id: string },
  eventId: string,
  fields: NormalizedPaymentEventFields,
): PaymentEventView {
  const ownerId = member.id;
  const event = findPaymentEvent(db, ownerId, eventId);
  if (event.status === 'ignored' || event.status === 'resolved' || event.deleted_at !== null) {
    return toPaymentEventView(event);
  }
  const ts = nowIso();
  const kind: PaymentEventKind = event.kind === 'payment' && fields.kind !== 'payment' ? fields.kind : event.kind;
  const amountCents = event.amount_cents ?? fields.amount_cents;
  let direction: PaymentEventDirection = event.direction;
  if (direction === 'unknown' && fields.direction !== 'unknown') direction = fields.direction;
  if (direction === 'unknown' && kind === 'refund') direction = 'refund';
  const excludeFromLedger = kind === 'internal_move' ? 1 : event.exclude_from_ledger;
  const status: PaymentEventStatus = kind === 'internal_move' && event.status === 'pending' ? 'recorded' : event.status;
  const needsAmount = amountCents === null ? 1 : 0;
  db.prepare(
    `UPDATE payment_events
        SET kind = ?, direction = ?, amount_cents = ?, needs_amount = ?, exclude_from_ledger = ?, status = ?,
            merchant = COALESCE(merchant, ?), counterparty = COALESCE(counterparty, ?),
            transaction_no = COALESCE(transaction_no, ?), related_txn_no = COALESCE(related_txn_no, ?),
            note = COALESCE(note, ?), updated_at = ?
      WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
  ).run(
    kind,
    direction,
    amountCents,
    needsAmount,
    excludeFromLedger,
    status,
    fields.merchant,
    fields.counterparty,
    fields.transaction_no,
    fields.related_txn_no,
    fields.note,
    ts,
    eventId,
    ownerId,
  );
  return toPaymentEventView(getEventById(db, ownerId, eventId)!);
}

/** 识图结果 → 新建 pending 支付事件（不入账；用户确认/补金额后才生成交易） */
export function createPaymentEventFromRecognition(
  db: Database.Database,
  member: { id: string },
  fields: NormalizedPaymentEventFields,
): { created: boolean; event: PaymentEventView } {
  const direction: PaymentEventDirection =
    fields.direction !== 'unknown' ? fields.direction : fields.kind === 'refund' ? 'refund' : 'unknown';
  return createPaymentEvent(db, member, {
    kind: fields.kind,
    direction,
    amount_cents: fields.amount_cents ?? undefined,
    occurred_at: fields.occurred_at ?? nowIso(),
    merchant: fields.merchant ?? undefined,
    counterparty: fields.counterparty ?? undefined,
    transaction_no: fields.transaction_no ?? undefined,
    related_txn_no: fields.related_txn_no ?? undefined,
    note: fields.note ?? undefined,
    channel: 'screenshot',
    source: 'recognize',
    rule_version: PAYMENT_EVENT_RULE_VERSION,
  });
}
