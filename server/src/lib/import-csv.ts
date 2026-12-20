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

export const MAX_IMPORT_ROWS = 2000;

export type ImportError = { row: number; message: string };

export type ParsedImportRow = {
  /** CSV 记录行号（表头为 1） */
  row: number;
  occurred_at: string;
  amount: number;
  type: 'expense' | 'income';
  category: string | null;
  note: string | null;
  serial: string | null;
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

type CanonicalField = 'date' | 'amount' | 'type' | 'category' | 'note' | 'serial';

const HEADER_ALIASES: Record<CanonicalField, string[]> = {
  date: ['date', 'time', 'occurred_at', '交易时间', '交易日期', '日期', '时间'],
  amount: ['amount', '金额'],
  type: ['type', '收支', '收支类型', '方向'],
  category: ['category', '分类', '交易分类'],
  note: ['note', '备注', '商品说明', '交易对方'],
  serial: ['serial', 'dedup', '交易单号', '交易流水号', '流水号', '订单号'],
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

    if (rawDate === '') {
      errors.push({ row, message: '缺少日期' });
      continue;
    }
    const occurredAt = normalizeImportDate(rawDate);
    if (occurredAt === null) {
      errors.push({ row, message: `日期格式不正确：${rawDate}` });
      continue;
    }
    if (rawAmount === '') {
      errors.push({ row, message: '缺少金额' });
      continue;
    }
    const amount = parseAmount(rawAmount);
    if (amount === null) {
      errors.push({ row, message: `金额格式不正确：${rawAmount}` });
      continue;
    }
    if (amount.abs === 0 || amount.sign === 0) {
      errors.push({ row, message: '金额不能为零' });
      continue;
    }
    let type: 'expense' | 'income';
    if (rawType === '') {
      // 缺省方向：金额为负 → 支出，正 → 收入
      type = amount.sign < 0 ? 'expense' : 'income';
    } else {
      const parsed = parseType(rawType);
      if (parsed === null) {
        errors.push({ row, message: `收支类型无法识别：${rawType}（应为 支出/收入/expense/income）` });
        continue;
      }
      type = parsed;
    }
    const serial = rawSerial === '' ? null : rawSerial;
    rows.push({
      row,
      occurred_at: occurredAt,
      amount: amount.abs,
      type,
      category: rawCategory === '' ? null : rawCategory,
      note: rawNote === '' ? null : rawNote,
      serial,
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

/**
 * 导入 CSV 到 transactions（同步事务）。数据行 > 2000 抛 HttpError(400, 'too_many_rows')。
 * 返回 { imported, skipped, errors }；errors[].row 为 CSV 记录行号（表头 = 1）。
 */
export function importTransactions(
  db: Database.Database,
  member: { id: string },
  csv: string,
): { imported: number; skipped: number; errors: ImportError[] } {
  const parsed = parseImportCsv(csv);
  if (parsed.tooManyRows) {
    throw new HttpError(400, 'too_many_rows', `单次最多导入 ${MAX_IMPORT_ROWS} 行（当前 ${parsed.dataRows} 行），请拆分文件后重试`);
  }
  if (parsed.fatal) {
    throw new HttpError(400, 'invalid_csv', parsed.fatal);
  }

  const ownerId = member.id;
  const ts = nowIso();
  const exists = db.prepare(`SELECT 1 AS ok FROM transactions WHERE dedup_hash = ? AND deleted_at IS NULL LIMIT 1`);
  const insert = db.prepare(
    `INSERT OR IGNORE INTO transactions
       (id, owner_id, amount, type, category, note, source, dedup_hash, confirm_status, occurred_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, 'import', ?, 'confirmed', ?, ?, ?)`,
  );

  let imported = 0;
  let skipped = 0;
  const run = db.transaction(() => {
    for (const row of parsed.rows) {
      const dedup = importDedupHash(ownerId, row);
      // 唯一索引是 partial（WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL）：已软删的旧行不阻止重新导入
      if (exists.get(dedup)) {
        skipped += 1;
        continue;
      }
      const info = insert.run(
        randomUUID(),
        ownerId,
        row.amount,
        row.type,
        row.category,
        row.note,
        dedup,
        row.occurred_at,
        ts,
        ts,
      );
      if (info.changes > 0) imported += 1;
      else skipped += 1;
    }
  });
  run();

  return { imported, skipped, errors: parsed.errors };
}
