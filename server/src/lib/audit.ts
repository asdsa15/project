/**
 * §13.3 管理员操作审计（admin_audit_log）
 *
 * - 所有管理员高风险/治理操作统一走 logAdminAudit 落库；
 * - 写入前对 summary / change_summary / ai_basis / todo 做脱敏（token/api_key/lof_ 等不留原值）并限制长度；
 * - 只记录操作者、动作、模块、用途、对象范围、脱敏摘要、结果、AI 依据与待办；不写成员私密交易/聊天/位置明细；
 * - 提供按时间 / 模块 / 动作 / 提权会话的查询与脱敏 Markdown 导出。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { scrubText } from './redact.js';

export type AdminAuditEntryInput = {
  memberId: string;
  elevationId?: string | null;
  action: string;
  module: string;
  purpose?: string | null;
  targetScope?: string | null;
  summary?: string | null;
  changeSummary?: string | null;
  result?: string | null;
  aiBasis?: string | null;
  todo?: string | null;
  createdAt?: string;
};

export type AdminAuditRow = {
  id: number;
  member_id: string;
  elevation_id: string | null;
  action: string;
  module: string;
  purpose: string | null;
  target_scope: string | null;
  summary: string | null;
  change_summary: string | null;
  result: string;
  ai_basis: string | null;
  todo: string | null;
  created_at: string;
};

/** 单行审计字段：脱敏 + 压平换行 + 截断 */
export function sanitizeAuditField(value: unknown, maxLength = 500): string | null {
  if (value === undefined || value === null) return null;
  const raw = typeof value === 'string' ? value : String(value);
  const scrubbed = scrubText(raw, maxLength).replace(/[\r\n\t]+/g, ' ').trim();
  return scrubbed.length > 0 ? scrubbed : null;
}

/** 多行字段（如会话 Markdown 摘要）：脱敏但保留换行 */
export function sanitizeAuditMultiline(value: unknown, maxLength = 8000): string | null {
  if (value === undefined || value === null) return null;
  const raw = typeof value === 'string' ? value : String(value);
  const scrubbed = scrubText(raw, maxLength).trim();
  return scrubbed.length > 0 ? scrubbed : null;
}

/** 写入一条审计记录（已脱敏）。返回自增 id。 */
export function logAdminAudit(db: Database.Database, entry: AdminAuditEntryInput): number {
  const info = db
    .prepare(
      `INSERT INTO admin_audit_log
         (member_id, elevation_id, action, module, purpose, target_scope, summary, change_summary, result, ai_basis, todo, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .run(
      entry.memberId,
      entry.elevationId ?? null,
      sanitizeAuditField(entry.action, 80) ?? 'unknown',
      sanitizeAuditField(entry.module, 60) ?? 'general',
      sanitizeAuditField(entry.purpose, 60),
      sanitizeAuditField(entry.targetScope, 200),
      sanitizeAuditField(entry.summary, 600),
      sanitizeAuditField(entry.changeSummary, 1000),
      sanitizeAuditField(entry.result, 40) ?? 'ok',
      sanitizeAuditField(entry.aiBasis, 800),
      sanitizeAuditField(entry.todo, 500),
      entry.createdAt ?? nowIso(),
    );
  return Number(info.lastInsertRowid);
}

export type AdminAuditFilters = {
  from?: string | null;
  to?: string | null;
  module?: string | null;
  action?: string | null;
  memberId?: string | null;
  elevationId?: string | null;
  limit?: number;
  offset?: number;
};

function normalizeIsoFilter(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const s = raw.trim();
  if (!s) return null;
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

/** 查询审计记录（按时间倒序，新在前）。所有过滤字段均为可选。 */
export function listAdminAudit(db: Database.Database, filters: AdminAuditFilters = {}): AdminAuditRow[] {
  const where: string[] = [];
  const args: unknown[] = [];
  const from = normalizeIsoFilter(filters.from);
  const to = normalizeIsoFilter(filters.to);
  if (from) {
    where.push('created_at >= ?');
    args.push(from);
  }
  if (to) {
    where.push('created_at <= ?');
    args.push(to);
  }
  if (filters.module) {
    where.push('module = ?');
    args.push(filters.module);
  }
  if (filters.action) {
    where.push('action = ?');
    args.push(filters.action);
  }
  if (filters.memberId) {
    where.push('member_id = ?');
    args.push(filters.memberId);
  }
  if (filters.elevationId) {
    where.push('elevation_id = ?');
    args.push(filters.elevationId);
  }
  const limit = Math.max(1, Math.min(500, Math.floor(filters.limit ?? 50)));
  const offset = Math.max(0, Math.floor(filters.offset ?? 0));
  const sql = `SELECT id, member_id, elevation_id, action, module, purpose, target_scope, summary, change_summary,
                      result, ai_basis, todo, created_at
                 FROM admin_audit_log
                ${where.length > 0 ? `WHERE ${where.join(' AND ')}` : ''}
             ORDER BY created_at DESC, id DESC
                LIMIT ? OFFSET ?`;
  return db.prepare(sql).all(...args, limit, offset) as AdminAuditRow[];
}

/** 审计记录对外呈现前再过一遍脱敏（防御旧数据/手工写入的未脱敏行）。 */
export function presentAuditRow(row: AdminAuditRow): AdminAuditRow {
  return {
    ...row,
    summary: sanitizeAuditField(row.summary, 600),
    change_summary: sanitizeAuditField(row.change_summary, 1000),
    ai_basis: sanitizeAuditField(row.ai_basis, 800),
    todo: sanitizeAuditField(row.todo, 500),
    target_scope: sanitizeAuditField(row.target_scope, 200),
  };
}

function mdCell(value: string | null | undefined): string {
  if (value === undefined || value === null || value === '') return '—';
  return value.replace(/\|/g, '\\|').replace(/\r?\n/g, ' ');
}

export type AuditMarkdownMeta = {
  operator?: string | null;
  operatorId?: string | null;
  elevation?: { id: string; purpose: string; target_scope?: string | null; reason?: string | null } | null;
  filters?: { from?: string | null; to?: string | null; module?: string | null; action?: string | null };
  exportedAt?: string;
  title?: string;
};

/** 脱敏 Markdown 导出：操作者 / 原因 / 范围 / 读取摘要 / 变更 / 结果 / AI 依据 / 待办。 */
export function buildAuditMarkdown(entries: AdminAuditRow[], meta: AuditMarkdownMeta = {}): string {
  const lines: string[] = [];
  lines.push(`# ${meta.title ?? '管理员审计导出（脱敏）'}`);
  lines.push('');
  lines.push(`- 导出时间：${meta.exportedAt ?? nowIso()}`);
  lines.push(`- 操作者：${mdCell(meta.operator ?? '未知')}${meta.operatorId ? `（${mdCell(meta.operatorId)}）` : ''}`);
  if (meta.elevation) {
    lines.push(`- 提权会话：${meta.elevation.id}`);
    lines.push(`- 提权用途：${mdCell(meta.elevation.purpose)}`);
    lines.push(`- 提权范围：${mdCell(meta.elevation.target_scope ?? 'all')}`);
    lines.push(`- 提权原因：${mdCell(meta.elevation.reason)}`);
  }
  const f = meta.filters ?? {};
  const filterParts: string[] = [];
  if (f.from) filterParts.push(`from=${f.from}`);
  if (f.to) filterParts.push(`to=${f.to}`);
  if (f.module) filterParts.push(`module=${f.module}`);
  if (f.action) filterParts.push(`action=${f.action}`);
  lines.push(`- 筛选条件：${filterParts.length > 0 ? filterParts.join('，') : '全部'}`);
  lines.push(`- 记录数：${entries.length}`);
  lines.push('- 脱敏说明：已移除 API Key / 令牌 / 密码与 URL 凭据；不含成员私密交易、聊天正文与位置明细。');
  lines.push('');
  if (entries.length === 0) {
    lines.push('（无匹配的审计记录）');
    lines.push('');
    return lines.join('\n');
  }
  for (const e of entries) {
    lines.push(`## ${e.created_at} · ${e.action}（${e.module}）`);
    lines.push('');
    lines.push(`- 操作者：${mdCell(e.member_id)}`);
    if (e.elevation_id) lines.push(`- 提权会话：${mdCell(e.elevation_id)}`);
    if (e.purpose) lines.push(`- 用途：${mdCell(e.purpose)}`);
    if (e.target_scope) lines.push(`- 对象范围：${mdCell(e.target_scope)}`);
    lines.push(`- 结果：${mdCell(e.result)}`);
    if (e.summary) lines.push(`- 摘要：${mdCell(e.summary)}`);
    if (e.change_summary) lines.push(`- 变更：${mdCell(e.change_summary)}`);
    if (e.ai_basis) lines.push(`- AI 依据：${mdCell(e.ai_basis)}`);
    if (e.todo) lines.push(`- 待办：${mdCell(e.todo)}`);
    lines.push('');
  }
  return lines.join('\n');
}
