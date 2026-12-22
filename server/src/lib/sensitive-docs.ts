// LifeOS v1.6 敏感证件/保单：独立建表 + 字段级加密存储 + 脱敏视图 + 访问审计。
//
// 设计要点：
//  - 不修改 schema.sql；本模块 ensureSensitiveDocsSchema(db) 在首次访问时 CREATE TABLE IF NOT EXISTS，
//    并通过 PRAGMA table_info 补齐缺失列（只 ADD COLUMN，不破坏已有数据）。
//  - 证件号 / 保单号 / 安全备注 仅以 AES-256-GCM 密文落库（*_enc 列）；列表与详情只返回脱敏串和存在标记。
//  - 明文只在 revealSensitiveDoc() 中短暂解密，并写入访问审计（不含明文）。
//  - 所有 SQL 参数化；所有读写都带 owner_id 条件（除管理员显式跨 owner 查询）。

import { randomBytes } from 'node:crypto';
import type Database from 'better-sqlite3';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from './sync.js';
import {
  decryptField,
  encryptField,
  VaultConfigError,
  VaultDecryptError,
  VaultUnavailableError,
} from './vault-crypto.js';

export const SENSITIVE_DOC_TYPES = ['id_card', 'passport', 'insurance_policy', 'other'] as const;
export type SensitiveDocType = (typeof SENSITIVE_DOC_TYPES)[number];
export const SENSITIVE_DOC_REMIND_DAYS = [30, 60, 90] as const;
export const SENSITIVE_DOC_REVEAL_AUTO_HIDE_SECONDS = 30;

const LIMITS = {
  title: 100,
  docNo: 80,
  policyNo: 80,
  holder: 100,
  issuer: 120,
  note: 5000,
  purpose: 120,
  attachments: 10,
  attachmentName: 200,
  attachmentMime: 100,
  attachmentRef: 500,
  attachmentMaxBytes: 100 * 1024 * 1024,
} as const;

export interface SensitiveDocView {
  id: string;
  owner_id: string;
  title: string;
  doc_type: SensitiveDocType;
  doc_no_masked: string;
  has_doc_no: boolean;
  policy_no_masked: string;
  has_policy_no: boolean;
  has_note: boolean;
  holder: string;
  issuer: string;
  issued_at: string | null;
  expiry_date: string | null;
  attachments: AttachmentMeta[];
  remind_days: number;
  expiry_status: 'none' | 'ok' | 'expiring' | 'expired';
  days_to_expiry: number | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
}

export interface AttachmentMeta {
  name: string;
  mime: string;
  size: number;
  local_ref: string;
}

interface SensitiveDocRow {
  id: string;
  owner_id: string;
  title: string;
  doc_type: string;
  doc_no_enc: string | null;
  doc_no_masked: string;
  has_doc_no: number;
  policy_no_enc: string | null;
  policy_no_masked: string;
  has_policy_no: number;
  has_note: number;
  holder: string;
  issuer: string;
  issued_at: string | null;
  expiry_date: string | null;
  note_enc: string | null;
  attachments_json: string;
  remind_days: number;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
}

interface AuditRow {
  id: string;
  doc_id: string;
  owner_id: string;
  actor_id: string;
  actor_name: string;
  action: string;
  purpose: string;
  at: string;
}

let _ensuredDb: Database.Database | null = null;

/** 幂等建表 + 补列。不触碰 schema.sql / db/index.ts。 */
export function ensureSensitiveDocsSchema(db?: Database.Database): Database.Database {
  const d = db ?? getDb();
  if (!d) throw new HttpError(500, 'internal', '数据库尚未初始化');
  if (_ensuredDb === d) return d;
  d.exec(`
    CREATE TABLE IF NOT EXISTS sensitive_docs (
      id TEXT PRIMARY KEY,
      owner_id TEXT NOT NULL,
      title TEXT NOT NULL,
      doc_type TEXT NOT NULL,
      doc_no_enc TEXT,
      doc_no_masked TEXT NOT NULL DEFAULT '',
      has_doc_no INTEGER NOT NULL DEFAULT 0,
      policy_no_enc TEXT,
      policy_no_masked TEXT NOT NULL DEFAULT '',
      has_policy_no INTEGER NOT NULL DEFAULT 0,
      has_note INTEGER NOT NULL DEFAULT 0,
      holder TEXT NOT NULL DEFAULT '',
      issuer TEXT NOT NULL DEFAULT '',
      issued_at TEXT,
      expiry_date TEXT,
      note_enc TEXT,
      attachments_json TEXT NOT NULL DEFAULT '[]',
      remind_days INTEGER NOT NULL DEFAULT 30,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      deleted_at TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_sensitive_docs_owner ON sensitive_docs(owner_id, deleted_at);
    CREATE INDEX IF NOT EXISTS ix_sensitive_docs_owner_expiry ON sensitive_docs(owner_id, expiry_date);
    CREATE TABLE IF NOT EXISTS sensitive_doc_access_audits (
      id TEXT PRIMARY KEY,
      doc_id TEXT NOT NULL,
      owner_id TEXT NOT NULL,
      actor_id TEXT NOT NULL,
      actor_name TEXT NOT NULL DEFAULT '',
      action TEXT NOT NULL,
      purpose TEXT NOT NULL DEFAULT '',
      at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_sensitive_doc_audits_doc ON sensitive_doc_access_audits(doc_id, at);
    CREATE INDEX IF NOT EXISTS ix_sensitive_doc_audits_owner ON sensitive_doc_access_audits(owner_id, at);
  `);
  const existing = new Set(
    (d.prepare(`PRAGMA table_info(sensitive_docs)`).all() as Array<{ name: string }>).map((c) => c.name),
  );
  const columns: Array<[string, string]> = [
    ['doc_no_masked', `TEXT NOT NULL DEFAULT ''`],
    ['has_doc_no', 'INTEGER NOT NULL DEFAULT 0'],
    ['policy_no_enc', 'TEXT'],
    ['policy_no_masked', `TEXT NOT NULL DEFAULT ''`],
    ['has_policy_no', 'INTEGER NOT NULL DEFAULT 0'],
    ['has_note', 'INTEGER NOT NULL DEFAULT 0'],
    ['issuer', `TEXT NOT NULL DEFAULT ''`],
    ['note_enc', 'TEXT'],
    ['attachments_json', `TEXT NOT NULL DEFAULT '[]'`],
    ['remind_days', 'INTEGER NOT NULL DEFAULT 30'],
    ['deleted_at', 'TEXT'],
  ];
  for (const [name, ddl] of columns) {
    if (!existing.has(name)) d.exec(`ALTER TABLE sensitive_docs ADD COLUMN ${name} ${ddl}`);
  }
  _ensuredDb = d;
  return d;
}

// ---------------------------------------------------------------------------
// 输入校验
// ---------------------------------------------------------------------------

function bad(message: string): never {
  throw new HttpError(400, 'bad_request', message);
}

function optionalText(value: unknown, field: string, max: number): string | undefined {
  if (value === undefined) return undefined;
  if (value === null) return '';
  if (typeof value !== 'string') bad(`${field} 必须是字符串`);
  const s = value.trim();
  if (s.length > max) bad(`${field} 长度不能超过 ${max} 个字符`);
  if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/.test(s)) bad(`${field} 包含非法控制字符`);
  return s;
}

function requiredText(value: unknown, field: string, max: number): string {
  const s = optionalText(value, field, max);
  if (!s) bad(`${field} 不能为空`);
  return s;
}

function optionalDate(value: unknown, field: string): string | null | undefined {
  if (value === undefined) return undefined;
  if (value === null) return null;
  if (typeof value !== 'string') bad(`${field} 必须是 YYYY-MM-DD 字符串`);
  const s = value.trim();
  if (!s) return null;
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) bad(`${field} 必须是 YYYY-MM-DD`);
  const [y = NaN, m = NaN, dd = NaN] = s.split('-').map(Number);
  const dt = new Date(Date.UTC(y, m - 1, dd));
  if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== m - 1 || dt.getUTCDate() !== dd) {
    bad(`${field} 不是有效日期`);
  }
  if (y < 1900 || y > 2200) bad(`${field} 年份超出范围`);
  return s;
}

function optionalDocType(value: unknown): SensitiveDocType | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== 'string' || !(SENSITIVE_DOC_TYPES as readonly string[]).includes(value)) {
    bad(`doc_type 必须是 ${SENSITIVE_DOC_TYPES.join(' / ')} 之一`);
  }
  return value as SensitiveDocType;
}

function optionalRemindDays(value: unknown): number | undefined {
  if (value === undefined) return undefined;
  if (value === null) return 30;
  const n = typeof value === 'number' ? value : typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : NaN;
  if (!Number.isInteger(n) || !(SENSITIVE_DOC_REMIND_DAYS as readonly number[]).includes(n)) {
    bad(`remind_days 只能是 ${SENSITIVE_DOC_REMIND_DAYS.join(' / ')}`);
  }
  return n;
}

function isForbiddenUrlLike(ref: string): boolean {
  // file:/// 本机绝对路径允许；file://host 之类远程形式与其他网络/脚本协议一律拒绝
  return /^(https?|ftp|data|ws|wss|javascript):/i.test(ref) || /^file:\/\/(?!\/)/i.test(ref) || ref.startsWith('//');
}

/** 仅允许附件元数据；拒绝第三方 URL、脚本式协议、路径穿越控制字符。 */
export function parseAttachments(value: unknown): AttachmentMeta[] | undefined {
  if (value === undefined) return undefined;
  if (value === null) return [];
  if (!Array.isArray(value)) bad('attachments 必须是数组');
  if (value.length > LIMITS.attachments) bad(`附件最多 ${LIMITS.attachments} 个`);
  const out: AttachmentMeta[] = [];
  for (let i = 0; i < value.length; i++) {
    const raw = value[i];
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) bad(`attachments[${i}] 必须是对象`);
    const r = raw as Record<string, unknown>;
    const name = requiredText(r.name, `attachments[${i}].name`, LIMITS.attachmentName);
    if (/[\\/:*?"<>|]/.test(name) || name === '.' || name === '..') bad(`attachments[${i}].name 不能包含路径分隔符或特殊字符`);
    const mime = optionalText(r.mime, `attachments[${i}].mime`, LIMITS.attachmentMime) ?? '';
    if (mime && !/^[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*$/i.test(mime)) bad(`attachments[${i}].mime 格式无效`);
    const sizeRaw = r.size;
    const size = typeof sizeRaw === 'number' ? sizeRaw : typeof sizeRaw === 'string' && /^\d+$/.test(sizeRaw) ? Number(sizeRaw) : NaN;
    if (!Number.isInteger(size) || size < 0 || size > LIMITS.attachmentMaxBytes) bad(`attachments[${i}].size 超出范围`);
    const localRef = requiredText(r.local_ref, `attachments[${i}].local_ref`, LIMITS.attachmentRef);
    if (/[\u0000-\u001f\u007f]/.test(localRef)) bad(`attachments[${i}].local_ref 包含控制字符`);
    if (isForbiddenUrlLike(localRef) || /(https?:|ftp:|data:)/i.test(localRef)) {
      bad(`attachments[${i}].local_ref 只允许本机引用，不接受第三方 URL`);
    }
    if (localRef.includes('..')) bad(`attachments[${i}].local_ref 不能包含 ..`);
    out.push({ name, mime: mime.toLowerCase(), size, local_ref: localRef });
  }
  return out;
}

/** 脱敏：保留头部少量字符与末 4 位，中间固定 6 个星号（不按长度透露完整号码）。 */
export function maskNumber(value: string): string {
  const s = (value ?? '').trim();
  if (!s) return '';
  if (s.length <= 4) return '****';
  const tail = s.slice(-4);
  const headLen = Math.min(3, Math.max(0, s.length - 4));
  return `${s.slice(0, headLen)}******${tail}`;
}

function shanghaiToday(): string {
  return new Date(Date.now() + 8 * 3600 * 1000).toISOString().slice(0, 10);
}

function addDays(date: string, days: number): string {
  const [y = 0, m = 1, d = 1] = date.split('-').map(Number);
  return new Date(Date.UTC(y, m - 1, d + days)).toISOString().slice(0, 10);
}

function daysBetween(from: string, to: string): number {
  const a = Date.parse(`${from}T00:00:00Z`);
  const b = Date.parse(`${to}T00:00:00Z`);
  return Math.round((b - a) / 86400000);
}

function expiryInfo(expiry: string | null, remindDays: number): Pick<SensitiveDocView, 'expiry_status' | 'days_to_expiry'> {
  if (!expiry) return { expiry_status: 'none', days_to_expiry: null };
  const left = daysBetween(shanghaiToday(), expiry);
  if (left < 0) return { expiry_status: 'expired', days_to_expiry: left };
  if (left <= remindDays) return { expiry_status: 'expiring', days_to_expiry: left };
  return { expiry_status: 'ok', days_to_expiry: left };
}

function parseAttachmentsJson(raw: string): AttachmentMeta[] {
  try {
    const v = JSON.parse(raw || '[]');
    return Array.isArray(v) ? (v as AttachmentMeta[]) : [];
  } catch {
    return [];
  }
}

// ---------------------------------------------------------------------------
// 视图
// ---------------------------------------------------------------------------

function toView(row: SensitiveDocRow): SensitiveDocView {
  return {
    id: row.id,
    owner_id: row.owner_id,
    title: row.title,
    doc_type: (SENSITIVE_DOC_TYPES as readonly string[]).includes(row.doc_type)
      ? (row.doc_type as SensitiveDocType)
      : 'other',
    doc_no_masked: row.doc_no_masked || '',
    has_doc_no: row.has_doc_no === 1,
    policy_no_masked: row.policy_no_masked || '',
    has_policy_no: row.has_policy_no === 1,
    has_note: row.has_note === 1,
    holder: row.holder || '',
    issuer: row.issuer || '',
    issued_at: row.issued_at ?? null,
    expiry_date: row.expiry_date ?? null,
    attachments: parseAttachmentsJson(row.attachments_json),
    remind_days: row.remind_days,
    ...expiryInfo(row.expiry_date ?? null, row.remind_days),
    created_at: row.created_at,
    updated_at: row.updated_at,
    deleted_at: row.deleted_at ?? null,
  };
}

export interface ListOptions {
  ownerId: string | null; // null = 管理员查看全部
  docType?: string;
  q?: string;
  expiryStatus?: 'expired' | 'expiring' | 'ok' | 'none';
  limit?: number;
}

export function listSensitiveDocs(opts: ListOptions): SensitiveDocView[] {
  const db = ensureSensitiveDocsSchema();
  const where: string[] = ['deleted_at IS NULL'];
  const params: unknown[] = [];
  if (opts.ownerId !== null) {
    where.push('owner_id = ?');
    params.push(opts.ownerId);
  }
  if (opts.docType) {
    if (!(SENSITIVE_DOC_TYPES as readonly string[]).includes(opts.docType)) bad('doc_type 过滤值无效');
    where.push('doc_type = ?');
    params.push(opts.docType);
  }
  if (opts.q) {
    const q = opts.q.trim();
    if (q.length > 60) bad('q 搜索词过长');
    where.push(`(title LIKE ? ESCAPE '\\' OR holder LIKE ? ESCAPE '\\' OR issuer LIKE ? ESCAPE '\\')`);
    const like = `%${q.replace(/[\\%_]/g, (m) => `\\${m}`)}%`;
    params.push(like, like, like);
  }
  const limit = Math.min(Math.max(Math.trunc(opts.limit ?? 100), 1), 200);
  params.push(limit);
  // 排序：有到期日的优先按到期日升序（最紧急在前），无到期日的按更新时间倒序
  const rows = db
    .prepare(
      `SELECT * FROM sensitive_docs WHERE ${where.join(' AND ')}
       ORDER BY CASE WHEN expiry_date IS NULL OR expiry_date = '' THEN 1 ELSE 0 END,
                expiry_date ASC, updated_at DESC
       LIMIT ?`,
    )
    .all(...params) as SensitiveDocRow[];
  let views = rows.map(toView);
  if (opts.expiryStatus) views = views.filter((v) => v.expiry_status === opts.expiryStatus);
  return views;
}

/** 到期/已过期查询：返回 expiry_date <= today+days 的未删记录（含已过期），按到期日升序。 */
export function expiringSensitiveDocs(opts: { ownerId: string | null; days: number }): SensitiveDocView[] {
  const db = ensureSensitiveDocsSchema();
  const days = Math.min(Math.max(Math.trunc(opts.days), 1), 365);
  const cutoff = addDays(shanghaiToday(), days);
  const params: unknown[] = [cutoff];
  let ownerClause = '';
  if (opts.ownerId !== null) {
    ownerClause = ' AND owner_id = ?';
    params.push(opts.ownerId);
  }
  const rows = db
    .prepare(
      `SELECT * FROM sensitive_docs
       WHERE deleted_at IS NULL AND expiry_date IS NOT NULL AND expiry_date <> '' AND expiry_date <= ?${ownerClause}
       ORDER BY expiry_date ASC, updated_at DESC
       LIMIT 500`,
    )
    .all(...params) as SensitiveDocRow[];
  return rows.map(toView);
}

export function getSensitiveDocRow(id: string): SensitiveDocRow | null {
  const db = ensureSensitiveDocsSchema();
  const row = db.prepare(`SELECT * FROM sensitive_docs WHERE id = ? AND deleted_at IS NULL`).get(id) as
    | SensitiveDocRow
    | undefined;
  return row ?? null;
}

export function getSensitiveDocView(id: string): SensitiveDocView | null {
  const row = getSensitiveDocRow(id);
  return row ? toView(row) : null;
}

// ---------------------------------------------------------------------------
// 写入
// ---------------------------------------------------------------------------

export interface SensitiveDocInput {
  title?: unknown;
  doc_type?: unknown;
  doc_no?: unknown;
  policy_no?: unknown;
  holder?: unknown;
  issuer?: unknown;
  issued_at?: unknown;
  expiry_date?: unknown;
  note?: unknown;
  attachments?: unknown;
  remind_days?: unknown;
  [key: string]: unknown;
}

function encryptOrThrow(plain: string, ctx: { recordId: string; field: string }): string {
  try {
    return encryptField(plain, ctx);
  } catch (e) {
    rethrowVault(e);
  }
}

function rethrowVault(e: unknown): never {
  if (e instanceof VaultUnavailableError || e instanceof VaultConfigError) {
    throw new HttpError(503, e.code, e.message);
  }
  throw e;
}

export function createSensitiveDoc(ownerId: string, input: SensitiveDocInput): SensitiveDocView {
  if (!input || typeof input !== 'object' || Array.isArray(input)) bad('请求体必须是 JSON 对象');
  const title = requiredText(input.title, 'title', LIMITS.title);
  const docType = optionalDocType(input.doc_type) ?? 'other';
  const docNo = requiredText(input.doc_no, 'doc_no', LIMITS.docNo);
  const policyNo = optionalText(input.policy_no, 'policy_no', LIMITS.policyNo) ?? '';
  const holder = optionalText(input.holder, 'holder', LIMITS.holder) ?? '';
  const issuer = optionalText(input.issuer, 'issuer', LIMITS.issuer) ?? '';
  const issuedAt = optionalDate(input.issued_at, 'issued_at') ?? null;
  const expiryDate = optionalDate(input.expiry_date, 'expiry_date') ?? null;
  if (issuedAt && expiryDate && expiryDate < issuedAt) bad('expiry_date 不能早于 issued_at');
  const note = optionalText(input.note, 'note', LIMITS.note) ?? '';
  const attachments = parseAttachments(input.attachments) ?? [];
  const remindDays = optionalRemindDays(input.remind_days) ?? 30;

  // 先确认密钥可用，再做任何写入（无密钥时 503，绝不落明文）
  const id = `sd_${randomBytes(9).toString('hex')}`;
  const docNoEnc = encryptOrThrow(docNo, { recordId: id, field: 'doc_no' });
  const policyNoEnc = policyNo ? encryptOrThrow(policyNo, { recordId: id, field: 'policy_no' }) : null;
  const noteEnc = note ? encryptOrThrow(note, { recordId: id, field: 'note' }) : null;

  const db = ensureSensitiveDocsSchema();
  const now = nowIso();
  db.prepare(
    `INSERT INTO sensitive_docs
      (id, owner_id, title, doc_type, doc_no_enc, doc_no_masked, has_doc_no,
       policy_no_enc, policy_no_masked, has_policy_no, has_note,
       holder, issuer, issued_at, expiry_date, note_enc, attachments_json, remind_days,
       created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
  ).run(
    id,
    ownerId,
    title,
    docType,
    docNoEnc,
    maskNumber(docNo),
    policyNoEnc,
    policyNo ? maskNumber(policyNo) : '',
    policyNo ? 1 : 0,
    note ? 1 : 0,
    holder,
    issuer,
    issuedAt,
    expiryDate,
    noteEnc,
    JSON.stringify(attachments),
    remindDays,
    now,
    now,
  );
  const view = getSensitiveDocView(id);
  if (!view) throw new HttpError(500, 'internal', '证件保存后读取失败');
  return view;
}

/** 更新：仅更新请求中出现的字段；加密字段传空串表示清除；其他字段传 null 表示清空。 */
export function updateSensitiveDoc(id: string, ownerId: string, input: SensitiveDocInput): SensitiveDocView | null {
  if (!input || typeof input !== 'object' || Array.isArray(input)) bad('请求体必须是 JSON 对象');
  const db = ensureSensitiveDocsSchema();
  const row = db.prepare(`SELECT * FROM sensitive_docs WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).get(id, ownerId) as
    | SensitiveDocRow
    | undefined;
  if (!row) return null;

  const sets: string[] = [];
  const params: unknown[] = [];
  const set = (col: string, value: unknown) => {
    sets.push(`${col} = ?`);
    params.push(value);
  };

  if (input.title !== undefined) set('title', requiredText(input.title, 'title', LIMITS.title));
  if (input.doc_type !== undefined) set('doc_type', optionalDocType(input.doc_type) ?? 'other');
  if (input.holder !== undefined) set('holder', optionalText(input.holder, 'holder', LIMITS.holder) ?? '');
  if (input.issuer !== undefined) set('issuer', optionalText(input.issuer, 'issuer', LIMITS.issuer) ?? '');
  if (input.issued_at !== undefined) set('issued_at', optionalDate(input.issued_at, 'issued_at') ?? null);
  if (input.expiry_date !== undefined) set('expiry_date', optionalDate(input.expiry_date, 'expiry_date') ?? null);
  if (input.remind_days !== undefined) set('remind_days', optionalRemindDays(input.remind_days) ?? 30);
  if (input.attachments !== undefined) {
    const atts = parseAttachments(input.attachments) ?? [];
    set('attachments_json', JSON.stringify(atts));
  }

  if (input.doc_no !== undefined) {
    const docNo = requiredText(input.doc_no, 'doc_no', LIMITS.docNo);
    set('doc_no_enc', encryptOrThrow(docNo, { recordId: id, field: 'doc_no' }));
    set('doc_no_masked', maskNumber(docNo));
    set('has_doc_no', 1);
  }
  if (input.policy_no !== undefined) {
    const policyNo = optionalText(input.policy_no, 'policy_no', LIMITS.policyNo) ?? '';
    set('policy_no_enc', policyNo ? encryptOrThrow(policyNo, { recordId: id, field: 'policy_no' }) : null);
    set('policy_no_masked', policyNo ? maskNumber(policyNo) : '');
    set('has_policy_no', policyNo ? 1 : 0);
  }
  if (input.note !== undefined) {
    const note = optionalText(input.note, 'note', LIMITS.note) ?? '';
    set('note_enc', note ? encryptOrThrow(note, { recordId: id, field: 'note' }) : null);
    set('has_note', note ? 1 : 0);
  }

  // 日期交叉校验（合并后的值）
  const nextIssued = input.issued_at !== undefined ? (optionalDate(input.issued_at, 'issued_at') ?? null) : row.issued_at;
  const nextExpiry = input.expiry_date !== undefined ? (optionalDate(input.expiry_date, 'expiry_date') ?? null) : row.expiry_date;
  if (nextIssued && nextExpiry && nextExpiry < nextIssued) bad('expiry_date 不能早于 issued_at');

  if (sets.length > 0) {
    set('updated_at', nowIso());
    params.push(id, ownerId);
    db.prepare(`UPDATE sensitive_docs SET ${sets.join(', ')} WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).run(
      ...params,
    );
  }
  return getSensitiveDocView(id);
}

/** 软删：保留行（audit 仍可追溯），同时抹掉密文与脱敏串，避免删除后仍可解密。 */
export function deleteSensitiveDoc(id: string, ownerId: string): boolean {
  const db = ensureSensitiveDocsSchema();
  const now = nowIso();
  const res = db
    .prepare(
      `UPDATE sensitive_docs
       SET deleted_at = ?, updated_at = ?,
           doc_no_enc = NULL, doc_no_masked = '', has_doc_no = 0,
           policy_no_enc = NULL, policy_no_masked = '', has_policy_no = 0,
           note_enc = NULL, has_note = 0
       WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
    )
    .run(now, now, id, ownerId);
  return res.changes > 0;
}

// ---------------------------------------------------------------------------
// 明文查看 + 审计
// ---------------------------------------------------------------------------

export interface RevealResult {
  id: string;
  doc_no: string;
  policy_no: string | null;
  note: string | null;
  revealed_at: string;
  auto_hide_seconds: number;
  audit_id: string;
}

/**
 * 解密并返回单条明文，同时写入访问审计（审计只记谁/何时/哪条/用途，不记明文）。
 * 解密失败（篡改/换绑/密钥不匹配）抛 VaultDecryptError，且不写"成功"审计、不返回明文。
 */
export function revealSensitiveDoc(
  id: string,
  actor: { id: string; name?: string | null },
  purposeRaw: unknown,
): RevealResult | null {
  const db = ensureSensitiveDocsSchema();
  const row = db.prepare(`SELECT * FROM sensitive_docs WHERE id = ? AND deleted_at IS NULL`).get(id) as
    | SensitiveDocRow
    | undefined;
  if (!row) return null;
  if (!row.doc_no_enc) throw new VaultDecryptError('记录缺少密文字段');
  let purpose = optionalText(purposeRaw, 'purpose', LIMITS.purpose) ?? '';
  if (!purpose) purpose = '查看证件明文';
  let docNo: string;
  let policyNo: string | null = null;
  let note: string | null = null;
  try {
    docNo = decryptField(row.doc_no_enc, { recordId: row.id, field: 'doc_no' });
    if (row.policy_no_enc) policyNo = decryptField(row.policy_no_enc, { recordId: row.id, field: 'policy_no' });
    if (row.note_enc) note = decryptField(row.note_enc, { recordId: row.id, field: 'note' });
  } catch (e) {
    if (e instanceof VaultUnavailableError || e instanceof VaultConfigError) rethrowVault(e);
    throw e;
  }
  const at = nowIso();
  const auditId = `sda_${randomBytes(9).toString('hex')}`;
  db.prepare(
    `INSERT INTO sensitive_doc_access_audits (id, doc_id, owner_id, actor_id, actor_name, action, purpose, at)
     VALUES (?, ?, ?, ?, ?, 'reveal', ?, ?)`,
  ).run(auditId, row.id, row.owner_id, actor.id, (actor.name ?? '').slice(0, 80), purpose, at);
  return {
    id: row.id,
    doc_no: docNo,
    policy_no: policyNo,
    note,
    revealed_at: at,
    auto_hide_seconds: SENSITIVE_DOC_REVEAL_AUTO_HIDE_SECONDS,
    audit_id: auditId,
  };
}

export interface AuditView {
  id: string;
  doc_id: string;
  actor_id: string;
  actor_name: string;
  action: string;
  purpose: string;
  at: string;
}

/** 审计记录：仅本人或管理员可看；按时间倒序。 */
export function listSensitiveDocAudits(docId: string, limit = 100): AuditView[] {
  const db = ensureSensitiveDocsSchema();
  const lim = Math.min(Math.max(Math.trunc(limit), 1), 500);
  const rows = db
    .prepare(
      `SELECT id, doc_id, owner_id, actor_id, actor_name, action, purpose, at
       FROM sensitive_doc_access_audits WHERE doc_id = ? ORDER BY at DESC, rowid DESC LIMIT ?`,
    )
    .all(docId, lim) as AuditRow[];
  return rows.map((r) => ({
    id: r.id,
    doc_id: r.doc_id,
    actor_id: r.actor_id,
    actor_name: r.actor_name,
    action: r.action,
    purpose: r.purpose,
    at: r.at,
  }));
}

/** 给路由用：记录归属是否属于 actor；管理员可访问全部。 */
export function canAccessDoc(actor: { id: string; role: string }, ownerId: string): boolean {
  return actor.role === 'admin' || actor.id === ownerId;
}
