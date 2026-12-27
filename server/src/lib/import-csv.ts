/**
 * CSV 账单导入（LifeOS 1.5.1）：
 *  - parseImportCsv 为纯函数：RFC4180 解析（BOM/CRLF/引号/内嵌逗号与换行）、表头别名映射、
 *    方向与负数金额推断、金额清洗、日期归一、逐行校验（错误进 errors[]，不阻塞其它行）；
 *  - importTransactions 做入库：source='import'、confirm_status='confirmed'，
 *    dedup_hash = 'import:' + owner_id + ':' + (单号 || sha1(occurred_at|amount|type|category|note))；
 *    已存在同 dedup_hash 的活跃行（deleted_at IS NULL）→ skipped++，整批在 better-sqlite3 同步事务内完成。
 *
 * errors[].row 为 CSV 记录行号（1-based，表头为第 1 行，首条数据为第 2 行；空行也占行号）。
 */
import { createHash, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import { autoCategorizeTransactionRow } from './txn-rules.js';
import {
  associateVoucher,
  type AssociationCandidate,
  type AssociationChoice,
  type AssociationConflict,
  type AssociationDifference,
  type AssociationVoucher,
} from './receipt-association.js';

export const MAX_IMPORT_ROWS = 2000;

export type ImportError = { row: number; message: string };

/** v1.6 A：支付事件类型（与 Kotlin PaymentParser.Kind / payment_events.kind 对齐） */
export type PaymentKind = 'payment' | 'transfer' | 'red_packet' | 'refund' | 'auto_debit' | 'internal_move';

export type ParsedImportRow = {
  /** CSV 记录行号（表头为 1） */
  row: number;
  occurred_at: string;
  amount: number;
  type: 'expense' | 'income';
  category: string | null;
  note: string | null;
  serial: string | null;
  /**
   * v1.6 A：仅「非 payment 的支付事件行」（转账/红包/退款/自动扣款/内部划转）附加下列字段。
   * 普通 payment 行不出现这些键 —— 保持 v1.5 返回形状，旧断言 assert.deepEqual(row, {7 字段}) 不受影响。
   */
  kind?: Exclude<PaymentKind, 'payment'>;
  direction?: 'expense' | 'income' | 'refund' | 'unknown';
  /** 金额（分）；红包缺金额时为 null（needsAmount=true） */
  amountCents?: number | null;
  needsAmount?: boolean;
  excludeFromLedger?: boolean;
  counterparty?: string | null;
  relatedTxnNo?: string | null;
};

export type ParsedImportCsv = {
  rows: ParsedImportRow[];
  errors: ImportError[];
  /** 非空数据行数（不含表头与空行） */
  dataRows: number;
  tooManyRows: boolean;
  /** 整份文件级别的错误（空文件/缺日期或金额表头） */
  fatal: string | null;
};

type CanonicalField = 'date' | 'amount' | 'type' | 'category' | 'note' | 'serial' | 'kind' | 'related';

const HEADER_ALIASES: Record<CanonicalField, string[]> = {
  date: ['date', 'time', 'occurred_at', '交易时间', '交易日期', '日期', '时间', '付款时间', '交易创建时间'],
  amount: ['amount', '金额', '金额(元)', '金额（元）'],
  type: ['type', '收支', '收支类型', '方向', '收/支'],
  category: ['category', '分类', '交易分类'],
  note: ['note', '备注', '商品说明', '交易对方', '商品', '商品名称'],
  serial: ['serial', 'dedup', '交易单号', '交易流水号', '流水号', '订单号', '交易号', '交易订单号', '商家订单号'],
  kind: ['kind', '场景', '支付场景', '交易场景', '交易类型', '支付类型', '业务类型'],
  related: ['related_txn_no', '相关单号', '原交易单号', '原订单号', '原商户订单号', '原支付单号', '原交易号', '原单号', '原流水号'],
};

const HEADER_INDEX: Record<string, CanonicalField> = (() => {
  const map: Record<string, CanonicalField> = {};
  for (const [field, aliases] of Object.entries(HEADER_ALIASES) as Array<[CanonicalField, string[]]>) {
    for (const alias of aliases) map[alias] = field;
  }
  return map;
})();

function normalizeHeaderCell(raw: string): string {
  return raw.replace(/^\uFEFF/, '').trim().toLowerCase().replace(/\s+/g, '');
}

/** RFC4180 记录解析：返回按记录分组的字段数组（保留引号内的逗号与换行，"" 还原为 "）。 */
export function parseCsvRecords(input: string): string[][] {
  let text = input;
  if (text.charCodeAt(0) === 0xfeff) text = text.slice(1);
  const records: string[][] = [];
  let record: string[] = [];
  let field = '';
  let fieldQuoted = false;
  let inQuotes = false;
  let i = 0;
  const n = text.length;
  const endField = (): void => {
    record.push(field);
    field = '';
    fieldQuoted = false;
  };
  const endRecord = (): void => {
    endField();
    records.push(record);
    record = [];
  };
  while (i < n) {
    const ch = text[i]!;
    if (inQuotes) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          field += '"';
          i += 2;
          continue;
        }
        inQuotes = false;
        i += 1;
        continue;
      }
      field += ch;
      i += 1;
      continue;
    }
    if (ch === '"' && field === '' && !fieldQuoted) {
      inQuotes = true;
      fieldQuoted = true;
      i += 1;
      continue;
    }
    if (ch === ',') {
      endField();
      i += 1;
      continue;
    }
    if (ch === '\r' || ch === '\n') {
      endRecord();
      i += ch === '\r' && text[i + 1] === '\n' ? 2 : 1;
      continue;
    }
    field += ch;
    i += 1;
  }
  // 末尾没有换行时补上最后一条记录；以换行结尾则不产生额外的空记录
  if (inQuotes || field !== '' || record.length > 0 || fieldQuoted) endRecord();
  return records;
}

function isEmptyRecord(rec: string[]): boolean {
  return rec.every((cell) => cell.trim() === '');
}

function validYmd(y: number, m: number, d: number): boolean {
  if (m < 1 || m > 12 || d < 1 || d > 31) return false;
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

/**
 * 日期归一：
 *  - 纯日期（YYYY-MM-DD / YYYY/MM/DD / YYYYMMDD）→ 'YYYY-MM-DD'；
 *  - 无时区的日期时间（YYYY-MM-DD HH:mm[:ss]、YYYY/MM/DD HH:mm[:ss]、YYYY-MM-DDTHH:mm[:ss]）按北京时间（+08:00）→ UTC ISO；
 *  - 带时区的 ISO 字符串 → UTC ISO。
 * 非法日期/时间返回 null。
 */
export function normalizeImportDate(raw: string): string | null {
  const s = raw.trim();
  if (!s) return null;
  let m = /^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$/.exec(s);
  if (m) {
    const y = Number(m[1]);
    const mo = Number(m[2]);
    const d = Number(m[3]);
    if (!validYmd(y, mo, d)) return null;
    return `${y}-${String(mo).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
  }
  m = /^(\d{4})(\d{2})(\d{2})$/.exec(s);
  if (m) {
    const y = Number(m[1]);
    const mo = Number(m[2]);
    const d = Number(m[3]);
    if (!validYmd(y, mo, d)) return null;
    return `${y}-${String(mo).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
  }
  // 无时区的日期时间：按北京时间理解
  m = /^(\d{4})[-/](\d{1,2})[-/](\d{1,2})[ T](\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,3}))?)?$/.exec(s);
  if (m) {
    const y = Number(m[1]);
    const mo = Number(m[2]);
    const d = Number(m[3]);
    const h = Number(m[4]);
    const mi = Number(m[5]);
    const sec = m[6] ? Number(m[6]) : 0;
    const ms = m[7] ? Number(m[7].padEnd(3, '0')) : 0;
    if (!validYmd(y, mo, d) || h > 23 || mi > 59 || sec > 59) return null;
    const t = Date.UTC(y, mo - 1, d, h, mi, sec, ms) - 8 * 3600_000;
    return new Date(t).toISOString();
  }
  // 带 Z 或 ±hh:mm 的 ISO 日期时间
  m = /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(Z|[+-]\d{2}:?\d{2})$/i.exec(s);
  if (m) {
    const y = Number(m[1]);
    const mo = Number(m[2]);
    const d = Number(m[3]);
    const h = Number(m[4]);
    const mi = Number(m[5]);
    const sec = m[6] ? Number(m[6]) : 0;
    if (!validYmd(y, mo, d) || h > 23 || mi > 59 || sec > 59) return null;
    const t = Date.parse(s);
    return Number.isFinite(t) ? new Date(t).toISOString() : null;
  }
  return null;
}

function parseAmount(raw: string): { abs: number; sign: -1 | 0 | 1 } | null {
  const cleaned = raw.replace(/[¥￥,，\s\u3000]/g, '');
  if (cleaned === '' || !/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/.test(cleaned)) return null;
  const n = Number(cleaned);
  if (!Number.isFinite(n)) return null;
  return { abs: Math.abs(n), sign: n < 0 ? -1 : n > 0 ? 1 : 0 };
}

function parseType(raw: string): 'expense' | 'income' | null {
  const t = raw.trim().toLowerCase().replace(/\s+/g, '');
  if (t === '') return null;
  if (t === '支出' || t === 'expense' || t === '支') return 'expense';
  if (t === '收入' || t === 'income' || t === '收') return 'income';
  return null;
}

/**
 * v1.6 A：交易场景列（kind / 交易类型 / 交易场景…）→ PaymentKind。
 * 顺序很重要：退款 > 内部划转 > 红包 > 自动扣款 > 转账 > 普通支付。
 * 无法识别（如微信「扫二维码付款」）回退 payment；空值也回退 payment（由调用方按普通账单处理）。
 */
export function parseImportKind(raw: string): PaymentKind {
  const t = raw.trim().toLowerCase().replace(/\s+/g, '');
  if (t === '') return 'payment';
  const exact: Record<string, PaymentKind> = {
    payment: 'payment',
    transfer: 'transfer',
    red_packet: 'red_packet',
    redpacket: 'red_packet',
    refund: 'refund',
    auto_debit: 'auto_debit',
    autodebit: 'auto_debit',
    internal_move: 'internal_move',
    internalmove: 'internal_move',
  };
  if (exact[t]) return exact[t]!;
  // 退款（含「部分退款」「商户消费-退款」「微信红包-退款」）
  if (/退款|退回|退还/.test(t)) return 'refund';
  // 内部划转：只有明确属于自己账户间搬移的词才归此列（「话费充值」等真实消费不算）
  if (/内部划转|内部转账|内部搬移|不计收支|还款|提现|零钱通|余额宝|理财|转入零钱|零钱充值|资金归集/.test(t)) {
    return 'internal_move';
  }
  if (/红包|拼手气/.test(t)) return 'red_packet';
  if (/自动扣款|免密支付|自动续费|代扣|自动缴费/.test(t)) return 'auto_debit';
  if (/转账|aa收款|群收款|aa制/.test(t)) return 'transfer';
  return 'payment';
}

const NEUTRAL_TYPE_TOKENS = new Set(['不计收支', '中性交易', '/', 'neutral', 'none']);
const UNKNOWN_TYPE_TOKENS = new Set(['未知', '待确认', 'unknown', '?', '？']);

/**
 * 解析并逐行校验 CSV（纯函数，不访问数据库）。
 * 列别名不区分大小写、忽略空白；空行跳过；单行错误进 errors[]，其它有效行照常返回。
 */
export function parseImportCsv(csv: string): ParsedImportCsv {
  const empty = (fatal: string | null, tooManyRows = false): ParsedImportCsv => ({
    rows: [],
    errors: [],
    dataRows: 0,
    tooManyRows,
    fatal,
  });
  if (typeof csv !== 'string' || csv.replace(/^\uFEFF/, '').trim() === '') return empty('CSV 内容为空');

  const records = parseCsvRecords(csv);
  if (records.length === 0 || isEmptyRecord(records[0]!)) return empty('CSV 缺少表头');

  const header = records[0]!;
  const col: Partial<Record<CanonicalField, number>> = {};
  for (let idx = 0; idx < header.length; idx += 1) {
    const field = HEADER_INDEX[normalizeHeaderCell(header[idx] ?? '')];
    if (field && col[field] === undefined) col[field] = idx;
  }
  if (col.date === undefined || col.amount === undefined) {
    return empty('CSV 表头需包含日期与金额列（日期/交易时间/date/time 与 金额/amount）');
  }

  const dataRecords: Array<{ rec: string[]; row: number }> = [];
  for (let idx = 1; idx < records.length; idx += 1) {
    const rec = records[idx]!;
    if (isEmptyRecord(rec)) continue;
    dataRecords.push({ rec, row: idx + 1 }); // 记录行号：表头 = 1
  }
  if (dataRecords.length > MAX_IMPORT_ROWS) {
    return { rows: [], errors: [], dataRows: dataRecords.length, tooManyRows: true, fatal: null };
  }

  const rows: ParsedImportRow[] = [];
  const errors: ImportError[] = [];
  const cell = (rec: string[], index: number | undefined): string =>
    index === undefined ? '' : (rec[index] ?? '').trim();

  for (const { rec, row } of dataRecords) {
    const rawDate = cell(rec, col.date);
    const rawAmount = cell(rec, col.amount);
    const rawType = cell(rec, col.type);
    const rawCategory = cell(rec, col.category);
    const rawNote = cell(rec, col.note);
    const rawSerial = cell(rec, col.serial);
    const rawKind = cell(rec, col.kind);
    const rawRelated = cell(rec, col.related);

    if (rawDate === '') {
      errors.push({ row, message: '缺少日期' });
      continue;
    }
    const occurredAt = normalizeImportDate(rawDate);
    if (occurredAt === null) {
      errors.push({ row, message: `日期格式不正确：${rawDate}` });
      continue;
    }
    // v1.6 A：先判场景。收/支列写「不计收支」→ 内部划转；红包允许缺金额（待补金额）。
    let kind = parseImportKind(rawKind);
    const rawTypeNorm = rawType.trim().toLowerCase().replace(/\s+/g, '');
    const neutralType = NEUTRAL_TYPE_TOKENS.has(rawTypeNorm);
    if (neutralType) kind = 'internal_move';
    const missingAmount = rawAmount === '';
    let amount: { abs: number; sign: number } | null = null;
    if (missingAmount) {
      // 只有红包允许缺金额：进入收件箱 needsAmount=true，补金额后才计入收入
      if (kind !== 'red_packet') {
        errors.push({ row, message: '缺少金额' });
        continue;
      }
    } else {
      amount = parseAmount(rawAmount);
      if (amount === null) {
        errors.push({ row, message: `金额格式不正确：${rawAmount}` });
        continue;
      }
      if (amount.abs === 0 || amount.sign === 0) {
        errors.push({ row, message: '金额不能为零' });
        continue;
      }
    }
    let type: 'expense' | 'income';
    let unknownDirection = false;
    if (UNKNOWN_TYPE_TOKENS.has(rawTypeNorm)) {
      unknownDirection = true;
      type = amount !== null && amount.sign < 0 ? 'expense' : 'income';
    } else if (rawType === '' || neutralType) {
      // 缺省方向：金额为负 → 支出，正 → 收入
      // 红包缺金额且未写方向：按「收红包」默认收入；发出红包请写「支出」或负数金额
      if (amount === null) type = kind === 'red_packet' ? 'income' : 'expense';
      else type = amount.sign < 0 ? 'expense' : 'income';
    } else {
      const parsed = parseType(rawType);
      if (parsed === null) {
        errors.push({ row, message: `收支类型无法识别：${rawType}（应为 支出/收入/expense/income）` });
        continue;
      }
      type = parsed;
    }
    const serial = rawSerial === '' ? null : rawSerial;
    if (kind === 'payment' && !unknownDirection) {
      // 普通支付流水：保持 v1.5 的 7 字段形状（供既有导入/断言兼容）
      rows.push({
        row,
        occurred_at: occurredAt,
        amount: amount!.abs,
        type,
        category: rawCategory === '' ? null : rawCategory,
        note: rawNote === '' ? null : rawNote,
        serial,
      });
      continue;
    }
    // 非 payment 场景或方向不明行：附带场景/方向/对方/相关单号等元数据
    const amountCents = amount === null ? null : Math.round(amount.abs * 100);
    const direction: 'expense' | 'income' | 'refund' | 'unknown' =
      unknownDirection || neutralType ? 'unknown' : kind === 'refund' ? 'refund' : type;
    const counterparty = rawNote === '' ? null : rawNote;
    rows.push({
      row,
      occurred_at: occurredAt,
      amount: amount === null ? 0 : amount.abs,
      type,
      category: rawCategory === '' ? null : rawCategory,
      note: rawNote === '' ? null : rawNote,
      serial,
      kind: (kind === 'payment' ? 'transfer' : kind) as Exclude<PaymentKind, 'payment'>,
      direction,
      amountCents,
      needsAmount: amountCents === null,
      excludeFromLedger: kind === 'internal_move',
      counterparty,
      relatedTxnNo: rawRelated === '' ? null : rawRelated,
    });
  }

  return { rows, errors, dataRows: dataRecords.length, tooManyRows: false, fatal: null };
}

/** 导入去重键：import:<owner_id>:<单号 || sha1(occurred_at|amount|type|category|note)>。 */
export function importDedupHash(ownerId: string, row: Pick<ParsedImportRow, 'serial' | 'occurred_at' | 'amount' | 'type' | 'category' | 'note'>): string {
  const key =
    row.serial ??
    createHash('sha1')
      .update(`${row.occurred_at}|${row.amount}|${row.type}|${row.category ?? ''}|${row.note ?? ''}`, 'utf8')
      .digest('hex');
  return `import:${ownerId}:${key}`;
}

/** v1.6 A：CSV 支付事件去重键：pe:<owner_id>:<交易单号 || sha1(occurred_at|kind|direction|amountCents|counterparty|note)> */
export function paymentEventImportDedupHash(
  ownerId: string,
  row: Pick<ParsedImportRow, 'serial' | 'occurred_at' | 'kind' | 'direction' | 'amountCents' | 'counterparty' | 'note'>,
): string {
  const key =
    row.serial ??
    createHash('sha1')
      .update(
        `${row.occurred_at}|${row.kind ?? ''}|${row.direction ?? ''}|${row.amountCents ?? ''}|${row.counterparty ?? ''}|${row.note ?? ''}`,
        'utf8',
      )
      .digest('hex');
  return `pe:${ownerId}:${key}`;
}

export type PaymentEventImportStats = { created: number; skipped: number };

export type PendingReviewStats = {
  count: number;
  needs_amount: number;
  unknown_direction: number;
};

export type ImportTransactionsResult = {
  imported: number;
  skipped: number;
  errors: ImportError[];
  /** v1.6 A：仅当 CSV 含非入账支付事件行时出现（保持旧返回形状兼容） */
  payment_events?: PaymentEventImportStats;
  /** v2.5.15：进入待核对的数量及原因明细（仅缺金额或方向不明） */
  pending_review?: PendingReviewStats;
  /** v2.5.15：内部划转已记录条数（不计收支） */
  recorded_internal?: number;
  /** B1：按可信编号/已确认关系复用既有流水而未新建的导入行数 */
  reused?: number;
  /** B1：无可靠编号但存在同日同额候选、需用户显式选择（未自动关联、未入账）的行数 */
  pending_confirmation?: number;
  /** B1：编号/金额/方向等冲突未入账的行数 */
  conflict_count?: number;
  /** B1：本次导入中发生关联判断的行（复用/新建/待确认/冲突/显式跳过），供调用方展示 */
  associations?: ImportAssociationIssue[];
};

/** CSV 写入 payment_events 时记录的规则版本 */
export const PAYMENT_EVENT_IMPORT_RULE_VERSION = 'csv-import-2026.12.21.1';

/** B1：导入行的显式关联选择（row = CSV 记录行号，表头为 1）。 */
export type ImportAssociationChoice = {
  row: number;
  action: 'link' | 'new' | 'skip';
  /** action='link' 时必填：要关联的既有流水 id（须为本人、已确认、方向/币种/金额一致且未被同来源占用） */
  transaction_id?: string;
};

export type ImportAssociationIssue = {
  row: number;
  action: 'linked' | 'needs_confirmation' | 'conflict' | 'skipped';
  message?: string;
  transaction_id?: string | null;
  matched_by?: string | null;
  candidates?: AssociationCandidate[];
  differences?: AssociationDifference[];
  conflicts?: AssociationConflict[];
};

export type ImportPreviewRow = {
  row: number;
  occurred_at: string;
  amount: number;
  type: 'expense' | 'income';
  kind: string;
  direction: string;
  serial: string | null;
  category: string | null;
  note: string | null;
  counterparty: string | null;
  related_txn_no: string | null;
  /**
   * 提交时将执行的动作：
   *  import（可入账）| duplicate（重复/已由可信关系入账，将跳过）| event（记为支付事件）|
   *  ignored（命中历史已忽略事件，可用 /restore 恢复）| needs_confirmation（需显式选择关联/新建）| conflict（编号或原账冲突）
   */
  action: 'import' | 'duplicate' | 'event' | 'ignored' | 'needs_confirmation' | 'conflict';
  reason: string;
  needs_amount: boolean;
  exclude_from_ledger: boolean;
  event_id?: string;
  event_status?: string;
  linked_txn_id?: string | null;
  can_restore: boolean;
  can_unlink: boolean;
  candidates?: AssociationCandidate[];
  differences?: AssociationDifference[];
  conflicts?: AssociationConflict[];
  transaction_id?: string | null;
  matched_by?: string | null;
};

export type ImportPreviewResult = {
  summary: {
    total: number;
    importable: number;
    duplicates: number;
    events: number;
    ignored: number;
    needs_confirmation: number;
    conflicts: number;
  };
  rows: ImportPreviewRow[];
};

function importLedgerKind(row: ParsedImportRow): Exclude<PaymentKind, 'internal_move'> {
  return (row.kind as Exclude<PaymentKind, 'internal_move'> | undefined) ?? 'payment';
}

function importLedgerType(row: ParsedImportRow): 'expense' | 'income' {
  return importLedgerKind(row) === 'refund' ? 'income' : row.type;
}

function importLedgerSerial(row: ParsedImportRow): string | null {
  return typeof row.serial === 'string' && row.serial.trim() !== '' ? row.serial.trim() : null;
}

/** B1：把一行「金额方向明确的 CSV 行」变成关联规则凭证（source=bill_import，voucherId=导入去重键）。 */
function importLedgerVoucher(ownerId: string, row: ParsedImportRow, choice?: ImportAssociationChoice | null): AssociationVoucher {
  const txnKind = importLedgerKind(row);
  const txnType = importLedgerType(row);
  const dedup = importDedupHash(ownerId, {
    serial: row.serial,
    occurred_at: row.occurred_at,
    amount: row.amount,
    type: txnType,
    category: row.category,
    note: row.note,
  });
  let explicit: AssociationChoice | null = null;
  if (choice) {
    if (choice.action === 'link' && typeof choice.transaction_id === 'string' && choice.transaction_id.trim() !== '') {
      explicit = { action: 'link', transactionId: choice.transaction_id.trim() };
    } else if (choice.action === 'new') {
      explicit = { action: 'new' };
    } else if (choice.action === 'skip') {
      explicit = { action: 'skip' };
    }
  }
  return {
    source: 'bill_import',
    voucherId: dedup,
    ownerId,
    amountCents: Math.round(row.amount * 100),
    direction: txnType,
    occurredAt: row.occurred_at,
    currency: 'CNY',
    kind: txnKind,
    transactionNo: importLedgerSerial(row),
    explicit,
  };
}

function parseImportCsvOrThrow(csv: string): ParsedImportCsv {
  const parsed = parseImportCsv(csv);
  if (parsed.tooManyRows) {
    throw new HttpError(400, 'too_many_rows', `单次最多导入 ${MAX_IMPORT_ROWS} 行（当前 ${parsed.dataRows} 行），请拆分文件后重试`);
  }
  if (parsed.fatal) {
    throw new HttpError(400, 'invalid_csv', parsed.fatal);
  }
  return parsed;
}

/**
 * B1 账单补导预览（只读，不写库）：逐行分类「入账 / 重复 / 支付事件 / 已忽略 / 需确认关联 / 冲突」，
 * 对将入账的行用与提交一致的关联规则判断（可信编号→复用；无编号有同日同额候选→needs_confirmation），
 * 并给出事件行的 event_id/status/linked_txn_id 及 can_restore/can_unlink，便于客户端直接调用
 * POST /api/payment-events/:id/restore 或 /unlink。
 */
export function previewImportTransactions(db: Database.Database, member: { id: string }, csv: string): ImportPreviewResult {
  const parsed = parseImportCsvOrThrow(csv);
  const ownerId = member.id;
  const txnExists = db.prepare(`SELECT id FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1`);
  const eventByDedup = db.prepare(
    `SELECT id, status, linked_txn_id, needs_amount, exclude_from_ledger FROM payment_events
      WHERE owner_id = ? AND dedup_hash = ? AND deleted_at IS NULL LIMIT 1`,
  );
  const rows: ImportPreviewRow[] = [];
  const summary = { total: parsed.rows.length, importable: 0, duplicates: 0, events: 0, ignored: 0, needs_confirmation: 0, conflicts: 0 };

  for (const row of parsed.rows) {
    const isInternalMove = row.kind === 'internal_move';
    const missingAmount = Boolean(row.needsAmount) || (row.kind !== undefined && (row.amountCents === null || row.amountCents === undefined || row.amount <= 0));
    const unknownDir = row.direction === 'unknown' && !isInternalMove;
    const base: ImportPreviewRow = {
      row: row.row,
      occurred_at: row.occurred_at,
      amount: row.amount,
      type: row.type,
      kind: row.kind ?? 'payment',
      direction: row.direction ?? row.type,
      serial: row.serial ?? null,
      category: row.category ?? null,
      note: row.note ?? null,
      counterparty: row.counterparty ?? null,
      related_txn_no: row.relatedTxnNo ?? null,
      action: 'import',
      reason: 'ok',
      needs_amount: missingAmount,
      exclude_from_ledger: isInternalMove,
      can_restore: false,
      can_unlink: false,
    };

    if (isInternalMove || missingAmount || unknownDir) {
      const eventDedup = paymentEventImportDedupHash(ownerId, row);
      const ev = eventByDedup.get(ownerId, eventDedup) as
        | { id: string; status: string; linked_txn_id: string | null; needs_amount: number; exclude_from_ledger: number }
        | undefined;
      if (ev) {
        const ignored = ev.status === 'ignored';
        rows.push({
          ...base,
          action: ignored ? 'ignored' : 'duplicate',
          reason: ignored ? 'ignored_event' : 'duplicate_event',
          event_id: ev.id,
          event_status: ev.status,
          linked_txn_id: ev.linked_txn_id,
          can_restore: ignored,
          can_unlink: ev.status === 'resolved' && Boolean(ev.linked_txn_id),
          needs_amount: Boolean(ev.needs_amount),
          exclude_from_ledger: Boolean(ev.exclude_from_ledger),
        });
        if (ignored) {
          summary.ignored += 1;
          summary.events += 1;
        } else summary.duplicates += 1;
      } else {
        rows.push({
          ...base,
          action: 'event',
          reason: isInternalMove ? 'non_ledger' : missingAmount ? 'missing_amount' : 'unknown_direction',
        });
        summary.events += 1;
      }
      continue;
    }

    const txnKind = importLedgerKind(row);
    const txnType = importLedgerType(row);
    const dedup = importDedupHash(ownerId, {
      serial: row.serial,
      occurred_at: row.occurred_at,
      amount: row.amount,
      type: txnType,
      category: row.category,
      note: row.note,
    });
    const existingTxn = txnExists.get(dedup) as { id: string } | undefined;
    if (existingTxn) {
      rows.push({ ...base, action: 'duplicate', reason: 'duplicate_txn', transaction_id: existingTxn.id });
      summary.duplicates += 1;
      continue;
    }
    const assoc = associateVoucher(db, importLedgerVoucher(ownerId, row));
    if (assoc.decision === 'reuse') {
      rows.push({
        ...base,
        action: 'duplicate',
        reason: assoc.reason,
        transaction_id: assoc.transactionId,
        matched_by: assoc.matchedBy,
      });
      summary.duplicates += 1;
    } else if (assoc.decision === 'conflict') {
      rows.push({ ...base, action: 'conflict', reason: assoc.reason, differences: assoc.differences, conflicts: assoc.conflicts, candidates: [] });
      summary.conflicts += 1;
    } else if (assoc.decision === 'needs_confirmation') {
      rows.push({ ...base, action: 'needs_confirmation', reason: assoc.reason, candidates: assoc.candidates });
      summary.needs_confirmation += 1;
    } else {
      rows.push({ ...base, action: 'import', reason: 'ok' });
      summary.importable += 1;
    }
  }
  return { summary, rows };
}

export type ImportTransactionsOptions = {
  /**
   * B1：逐行显式关联选择（仅对「金额方向明确、且未命中导入去重」的行生效）：
   *  - {action:'link', transaction_id} → 关联/复用该既有流水（不新建、不覆盖原账；导入行带交易单号时只补写空的 channel_txn_no）；
   *  - {action:'new'} → 明确选择新建（即使存在同日同额候选）；
   *  - {action:'skip'} → 本行跳过不入账。
   */
  associations?: ImportAssociationChoice[];
};

/**
 * 导入 CSV（同步事务）。数据行 > 2000 抛 HttpError(400, 'too_many_rows')。
 * v1.5：普通支付行 → transactions；v1.6 A：非 payment 场景（转账/红包/退款/自动扣款/内部划转）
 * → payment_events（去重后入收件箱，红包缺金额只入事件不计收入；内部划转 exclude_from_ledger=1 永不计收支）。
 * 返回 { imported, skipped, errors }，errors[].row 为 CSV 记录行号（表头 = 1）；
 * 含事件行时额外带 payment_events: { created, skipped }（imported/skipped 只统计 transactions）。
 */
export function importTransactions(
  db: Database.Database,
  member: { id: string },
  csv: string,
  options?: ImportTransactionsOptions,
): ImportTransactionsResult {
  const parsed = parseImportCsvOrThrow(csv);

  const ownerId = member.id;
  const ts = nowIso();
  const choiceByRow = new Map<number, ImportAssociationChoice>();
  for (const choice of options?.associations ?? []) {
    if (choice && typeof choice.row === 'number' && Number.isFinite(choice.row)) choiceByRow.set(choice.row, choice);
  }
  const exists = db.prepare(`SELECT 1 AS ok FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1`);
  const insert = db.prepare(
    `INSERT OR IGNORE INTO transactions
       (id, owner_id, amount, type, category, note, source, dedup_hash, confirm_status,
        occurred_at, created_at, updated_at, kind, counterparty, related_txn_no, channel_txn_no)
     VALUES (?, ?, ?, ?, ?, ?, 'import', ?, 'confirmed', ?, ?, ?, ?, ?, ?, ?)`,
  );
  const eventExists = db.prepare(
    `SELECT 1 AS ok FROM payment_events WHERE owner_id = ? AND dedup_hash = ? AND deleted_at IS NULL LIMIT 1`,
  );
  const insertEvent = db.prepare(
    `INSERT OR IGNORE INTO payment_events
       (id, owner_id, kind, direction, status, amount_cents, needs_amount, exclude_from_ledger, channel, source,
        merchant, counterparty, note, transaction_no, related_txn_no, dedup_hash, rule_version, raw_text,
        occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'csv', 'csv', NULL, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)`,
  );

  let imported = 0;
  let skipped = 0;
  let eventsCreated = 0;
  let eventsSkipped = 0;
  let hasEventRows = false;
  let recordedInternal = 0;
  let pendingNeedsAmount = 0;
  let pendingUnknownDirection = 0;
  let reused = 0;
  let pendingConfirmation = 0;
  let conflictCount = 0;
  const associations: ImportAssociationIssue[] = [];
  const run = db.transaction(() => {
    for (const row of parsed.rows) {
      const isInternalMove = row.kind === 'internal_move';
      const missingAmount = Boolean(row.needsAmount) || (row.kind !== undefined && (row.amountCents === null || row.amountCents === undefined || row.amount <= 0));
      const unknownDir = row.direction === 'unknown' && !isInternalMove;

      if (isInternalMove || missingAmount || unknownDir) {
        hasEventRows = true;
        const eventDedup = paymentEventImportDedupHash(ownerId, row);
        if (eventExists.get(ownerId, eventDedup)) {
          eventsSkipped += 1;
          continue;
        }
        // 内部划转保持 recorded 不计收支；只有缺金额或方向不明的行进待核对（pending）
        const status = isInternalMove ? 'recorded' : 'pending';
        const info = insertEvent.run(
          randomUUID(),
          ownerId,
          row.kind ?? 'transfer',
          row.direction ?? 'unknown',
          status,
          row.amountCents ?? null,
          missingAmount ? 1 : 0,
          isInternalMove ? 1 : 0,
          row.counterparty ?? null,
          row.note ?? null,
          row.serial ?? null,
          row.relatedTxnNo ?? null,
          eventDedup,
          PAYMENT_EVENT_IMPORT_RULE_VERSION,
          row.occurred_at,
          ts,
          ts,
        );
        if (info.changes > 0) {
          eventsCreated += 1;
          if (isInternalMove) recordedInternal += 1;
          else if (missingAmount) pendingNeedsAmount += 1;
          else pendingUnknownDirection += 1;
        } else {
          eventsSkipped += 1;
        }
        continue;
      }

      // 金额与方向明确的导入行（普通消费/退款/转账/自动扣款/红包）一律直接 confirmed 入账
      const txnKind: Exclude<PaymentKind, 'internal_move'> = (row.kind as Exclude<PaymentKind, 'internal_move'> | undefined) ?? 'payment';
      const txnType: 'expense' | 'income' = txnKind === 'refund' ? 'income' : row.type;
      let txnCategory = row.category;
      if (!txnCategory) {
        if (txnKind === 'refund') txnCategory = '退款';
        else if (txnKind === 'transfer') txnCategory = '转账';
        else if (txnKind === 'red_packet') txnCategory = '红包';
      }
      const dedup = importDedupHash(ownerId, {
        serial: row.serial,
        occurred_at: row.occurred_at,
        amount: row.amount,
        type: txnType,
        category: row.category,
        note: row.note,
      });
      // 唯一索引是 partial（WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL）：已软删的旧行不阻止重新导入
      if (exists.get(dedup)) {
        skipped += 1;
        continue;
      }
      // B1：金额方向明确的导入行先过关联规则——
      // 可信渠道号命中既有流水且本人/方向/币种/金额/有效状态相符 → 复用（不新建、不覆盖原账）；
      // 编号冲突或原账已被同来源占用 → 差异上报，不新建不覆盖；
      // 无可靠编号但存在同日同额候选 → needs_confirmation（不自动关联），需 options.associations 显式选择。
      const choice = choiceByRow.get(row.row) ?? null;
      const assoc = associateVoucher(db, importLedgerVoucher(ownerId, row, choice));
      if (assoc.decision === 'skip') {
        skipped += 1;
        associations.push({ row: row.row, action: 'skipped', message: '用户选择跳过该行' });
        continue;
      }
      if (assoc.decision === 'conflict') {
        conflictCount += 1;
        associations.push({
          row: row.row,
          action: 'conflict',
          message: assoc.reason,
          differences: assoc.differences,
          conflicts: assoc.conflicts,
          candidates: [],
        });
        continue;
      }
      if (assoc.decision === 'needs_confirmation') {
        pendingConfirmation += 1;
        associations.push({
          row: row.row,
          action: 'needs_confirmation',
          message: '存在同日同额候选流水，需用户明确选择关联既有流水还是新建',
          candidates: assoc.candidates,
        });
        continue;
      }
      if (assoc.decision === 'reuse') {
        reused += 1;
        skipped += 1;
        // 关联：导入行带可信交易单号且被选中的既有流水尚未记录渠道号时，只补写 channel_txn_no（不覆盖其他字段）
        const serial = importLedgerSerial(row);
        if (serial) {
          db.prepare(
            `UPDATE transactions SET channel_txn_no = ?
              WHERE id = ? AND owner_id = ? AND deleted_at IS NULL
                AND (channel_txn_no IS NULL OR TRIM(channel_txn_no) = '')`,
          ).run(serial, assoc.transactionId, ownerId);
        }
        associations.push({
          row: row.row,
          action: 'linked',
          transaction_id: assoc.transactionId,
          matched_by: assoc.matchedBy,
          message: '已关联既有流水，未新建',
        });
        continue;
      }
      const insertedId = randomUUID();
      const info = insert.run(
        insertedId,
        ownerId,
        row.amount,
        txnType,
        txnCategory,
        row.note,
        dedup,
        row.occurred_at,
        ts,
        ts,
        txnKind,
        row.counterparty ?? null,
        row.relatedTxnNo ?? null,
        importLedgerSerial(row),
      );
      if (info.changes > 0) {
        imported += 1;
        if (assoc.decision === 'create' && assoc.reason === 'explicit_new') {
          associations.push({ row: row.row, action: 'linked', transaction_id: insertedId, matched_by: 'explicit_new', message: '按用户选择新建' });
        }
        // 导入入账后未分类的流水自动套用轻量规则
        if (!txnCategory) {
          autoCategorizeTransactionRow(insertedId, db);
        }
      } else skipped += 1;
    }
  });
  run();

  const result: ImportTransactionsResult = { imported, skipped, errors: parsed.errors };
  if (hasEventRows) result.payment_events = { created: eventsCreated, skipped: eventsSkipped };
  const pendingCount = pendingNeedsAmount + pendingUnknownDirection;
  if (pendingCount > 0) {
    result.pending_review = {
      count: pendingCount,
      needs_amount: pendingNeedsAmount,
      unknown_direction: pendingUnknownDirection,
    };
  }
  if (recordedInternal > 0) result.recorded_internal = recordedInternal;
  if (reused > 0) result.reused = reused;
  if (pendingConfirmation > 0) result.pending_confirmation = pendingConfirmation;
  if (conflictCount > 0) result.conflict_count = conflictCount;
  if (associations.length > 0) result.associations = associations;
  return result;
}
