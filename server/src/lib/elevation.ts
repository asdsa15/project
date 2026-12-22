/**
 * §13.3 管理员临时提权（admin_elevations）
 *
 * 设计要点：
 *  - 提权仅管理员可申请，必须提供非空原因 + 用途 + 可选目标范围，并以当前成员自己的 API Key 二次确认；
 *  - 默认建议 30 分钟，最长 30 分钟；可续期（从当前时刻重新计算，仍 <= 30 分钟）；退出 / 撤销 / 过期立即失效；
 *  - 服务器逐次校验：角色（requireAdmin）、会话归属、未撤销/未结束、当前时间 < expires_at、用途匹配、目标范围匹配；
 *  - 每次生命周期操作（申请/续期/撤销/结束/摘要生成）都写入 admin_audit_log；
 *  - 会话结束时自动生成脱敏 Markdown 摘要（记录操作者、原因、范围、读取摘要、变更、结果、AI 依据、待办），
 *    摘要另存为 admin_audit_log 的 elevation.summary 条目。
 *
 * 纯函数 effectiveElevationStatus / scopeAllows / normalizeTtlMinutes 可单独测试；
 * 所有时间操作接受可注入 nowMs，便于测试过期边界。
 */
import { randomUUID, timingSafeEqual } from 'node:crypto';
import type Database from 'better-sqlite3';
import type { FastifyRequest } from 'fastify';
import { getDb, nowIso } from '../db/index.js';
import { hashKey, requireAdmin } from '../auth/index.js';
import { HttpError } from './sync.js';
import { buildAuditMarkdown, listAdminAudit, logAdminAudit, sanitizeAuditField, sanitizeAuditMultiline } from './audit.js';

export const ELEVATION_PURPOSES = [
  'diagnostics',
  'audit',
  'backup',
  'vault',
  'members',
  'announcements',
  'sources',
  'weekly',
  'restore',
] as const;

export type ElevationPurpose = (typeof ELEVATION_PURPOSES)[number];

export const ELEVATION_HEADER = 'x-elevation-id';
export const ELEVATION_DEFAULT_TTL_MINUTES = 30;
export const ELEVATION_MAX_TTL_MINUTES = 30;

export type ElevationRow = {
  id: string;
  member_id: string;
  purpose: string;
  target_scope: string;
  reason: string;
  issued_at: string;
  expires_at: string;
  revoked_at: string | null;
  ended_at: string | null;
  status: string;
  confirm_method: string;
};

export type EffectiveElevationStatus = 'active' | 'expired' | 'revoked' | 'ended';

export type ElevationErrorCode =
  | 'elevation_required'
  | 'elevation_expired'
  | 'elevation_revoked'
  | 'elevation_scope_mismatch';

/** 动态计算提权会话有效状态（不依赖定时任务；过期在读取时即时判定）。 */
export function effectiveElevationStatus(
  row: Pick<ElevationRow, 'status' | 'expires_at' | 'revoked_at' | 'ended_at'>,
  nowMs: number = Date.now(),
): EffectiveElevationStatus {
  if (row.status === 'revoked' || row.revoked_at) return 'revoked';
  if (row.status === 'ended' || row.ended_at) return 'ended';
  const exp = Date.parse(row.expires_at);
  if (!Number.isFinite(exp) || nowMs >= exp) return 'expired';
  return 'active';
}

/** TTL 归一：缺省 30；仅接受整数分钟 1..30（超过 30 直接拒绝，不静默截断）。 */
export function normalizeTtlMinutes(raw: unknown, fallback = ELEVATION_DEFAULT_TTL_MINUTES): number {
  if (raw === undefined || raw === null) return fallback;
  const n = typeof raw === 'number' ? raw : typeof raw === 'string' && raw.trim() !== '' ? Number(raw) : NaN;
  if (!Number.isFinite(n) || !Number.isInteger(n) || n < 1 || n > ELEVATION_MAX_TTL_MINUTES) {
    throw new HttpError(400, 'invalid_body', `ttl_minutes 必须是 1..${ELEVATION_MAX_TTL_MINUTES} 的整数（默认 ${ELEVATION_DEFAULT_TTL_MINUTES}）`);
  }
  return n;
}

/** 用途必须命中已知枚举。 */
export function normalizeElevationPurpose(raw: unknown): ElevationPurpose {
  if (typeof raw === 'string' && (ELEVATION_PURPOSES as readonly string[]).includes(raw.trim())) {
    return raw.trim() as ElevationPurpose;
  }
  throw new HttpError(400, 'invalid_body', `purpose 必须是 ${ELEVATION_PURPOSES.join(' / ')} 之一`);
}

/** 目标范围归一：缺省 'all'；仅允许小写字母数字与 . _ : - , * 空格，最长 200。 */
export function normalizeTargetScope(raw: unknown): string {
  if (raw === undefined || raw === null) return 'all';
  if (typeof raw !== 'string') throw new HttpError(400, 'invalid_body', 'target_scope 必须是字符串');
  const s = raw.trim().toLowerCase();
  if (s === '') return 'all';
  if (s.length > 200) throw new HttpError(400, 'invalid_body', 'target_scope 过长');
  if (!/^[a-z0-9_.:,\-* ]+$/.test(s)) {
    throw new HttpError(400, 'invalid_body', 'target_scope 只能包含字母、数字与 . _ : - , * 空格');
  }
  return s;
}

/**
 * 目标范围匹配：
 *  - 提权范围为空或包含 all → 允许任意请求目标；
 *  - 请求未指定目标（空）时，只有 all 范围允许；
 *  - 支持逗号分隔多个范围、精确匹配，以及模块前缀：
 *    `audit` 允许 `audit` / `audit.xxx` / `audit:xxx`；`audit.*` 允许 `audit.*` 子目标。
 */
export function scopeAllows(elevationScope: string | null | undefined, requestTarget: string | null | undefined): boolean {
  const scope = (elevationScope ?? '').trim().toLowerCase();
  if (scope === '' || scope === 'all') return true;
  const target = (requestTarget ?? '').trim().toLowerCase();
  if (target === '') return false;
  const tokens = scope
    .split(',')
    .map((t) => t.trim())
    .filter((t) => t.length > 0);
  if (tokens.includes('all')) return true;
  for (const token of tokens) {
    if (token === target) return true;
    if (token === '*') return true;
    if (token.endsWith('.*')) {
      const prefix = token.slice(0, -1); // 保留结尾的点，如 'audit.'
      if (target === token.slice(0, -2) || target.startsWith(prefix)) return true;
      continue;
    }
    if (target.startsWith(`${token}.`) || target.startsWith(`${token}:`)) return true;
  }
  return false;
}

/** 二次确认：确认 Key 必须等于当前成员自己的 API Key（比较哈希，不保存明文）。 */
export function verifyConfirmApiKey(db: Database.Database, memberId: string, confirmKey: unknown): boolean {
  if (typeof confirmKey !== 'string' || confirmKey.trim() === '') return false;
  const row = db
    .prepare(`SELECT api_key_hash FROM members WHERE id = ? AND deleted_at IS NULL AND is_active = 1`)
    .get(memberId) as { api_key_hash?: string } | undefined;
  if (!row?.api_key_hash) return false;
  const a = Buffer.from(hashKey(confirmKey.trim()), 'utf8');
  const b = Buffer.from(row.api_key_hash, 'utf8');
  return a.length === b.length && timingSafeEqual(a, b);
}

export function findElevation(db: Database.Database, id: string): ElevationRow | undefined {
  return db.prepare(`SELECT * FROM admin_elevations WHERE id = ?`).get(id) as ElevationRow | undefined;
}

export type CreateElevationInput = {
  memberId: string;
  purpose: unknown;
  reason: unknown;
  targetScope?: unknown;
  ttlMinutes?: unknown;
  confirmMethod?: string;
};

/** 创建提权会话（调用方已完成管理员角色 + 二次确认校验）。 */
export function createElevation(
  db: Database.Database,
  input: CreateElevationInput,
  nowMs: number = Date.now(),
): ElevationRow {
  const purpose = normalizeElevationPurpose(input.purpose);
  const reason = typeof input.reason === 'string' ? input.reason.trim() : '';
  if (reason.length === 0) throw new HttpError(400, 'invalid_body', 'reason 不能为空：请说明提权原因');
  if (reason.length > 300) throw new HttpError(400, 'invalid_body', 'reason 最长 300 字');
  const targetScope = normalizeTargetScope(input.targetScope);
  const ttlMinutes = normalizeTtlMinutes(input.ttlMinutes);
  const id = randomUUID();
  const issuedAt = new Date(nowMs).toISOString();
  const expiresAt = new Date(nowMs + ttlMinutes * 60_000).toISOString();
  db.prepare(
    `INSERT INTO admin_elevations
       (id, member_id, purpose, target_scope, reason, issued_at, expires_at, revoked_at, ended_at, status, confirm_method)
     VALUES (?, ?, ?, ?, ?, ?, ?, NULL, NULL, 'active', ?)`,
  ).run(id, input.memberId, purpose, targetScope, reason, issuedAt, expiresAt, input.confirmMethod ?? 'api_key');
  logAdminAudit(db, {
    memberId: input.memberId,
    elevationId: id,
    action: 'elevation.create',
    module: 'elevation',
    purpose,
    targetScope,
    summary: `申请临时提权：用途 ${purpose}，范围 ${targetScope}，TTL ${ttlMinutes} 分钟`,
    changeSummary: `expires_at=${expiresAt}`,
    result: 'ok',
    createdAt: issuedAt,
  });
  return findElevation(db, id)!;
}

export type ElevationValidation =
  | { ok: true; elevation: ElevationRow }
  | { ok: false; code: ElevationErrorCode; message: string };

/** 校验提权会话（纯 DB + 时间；不抛异常，方便单元测试与逐次校验复用）。 */
export function validateElevation(
  db: Database.Database,
  params: { memberId: string; elevationId: string | null | undefined; purpose: ElevationPurpose; target?: string | null; nowMs?: number },
): ElevationValidation {
  const nowMs = params.nowMs ?? Date.now();
  const elevationId = (params.elevationId ?? '').trim();
  if (!elevationId) {
    return { ok: false, code: 'elevation_required', message: `敏感操作需要先申请临时提权，并在请求头 ${ELEVATION_HEADER} 携带会话 ID` };
  }
  const row = findElevation(db, elevationId);
  if (!row || row.member_id !== params.memberId) {
    return { ok: false, code: 'elevation_required', message: '提权会话不存在或不属于当前成员' };
  }
  const status = effectiveElevationStatus(row, nowMs);
  if (status === 'revoked') {
    return { ok: false, code: 'elevation_revoked', message: '提权会话已撤销，请重新申请' };
  }
  if (status === 'ended') {
    return { ok: false, code: 'elevation_revoked', message: '提权会话已结束，请重新申请' };
  }
  if (status === 'expired') {
    if (row.status === 'active') {
      try {
        db.prepare(`UPDATE admin_elevations SET status = 'expired' WHERE id = ? AND status = 'active'`).run(row.id);
      } catch {
        /* 状态回写失败不影响拒绝 */
      }
    }
    return { ok: false, code: 'elevation_expired', message: '提权会话已过期，请重新申请或续期' };
  }
  if (row.purpose !== params.purpose) {
    return {
      ok: false,
      code: 'elevation_scope_mismatch',
      message: `提权用途不符：当前操作需要用途 ${params.purpose}，该会话用途为 ${row.purpose}`,
    };
  }
  if (!scopeAllows(row.target_scope, params.target ?? null)) {
    return {
      ok: false,
      code: 'elevation_scope_mismatch',
      message: `提权目标范围不符：会话范围 ${row.target_scope}，请求目标 ${params.target ?? '未指定'}`,
    };
  }
  return { ok: true, elevation: row };
}

function headerValue(req: FastifyRequest, name: string): string | null {
  const raw = req.headers[name];
  if (Array.isArray(raw)) return typeof raw[0] === 'string' ? raw[0] : null;
  return typeof raw === 'string' ? raw : null;
}

/**
 * 路由级守卫：校验管理员角色 + 本次请求的提权（X-Elevation-Id 头）。
 * 失败抛 HttpError(403, code, message)，错误码：elevation_required / elevation_expired / elevation_revoked / elevation_scope_mismatch。
 */
export function requireElevation(
  req: Pick<FastifyRequest, 'member' | 'headers'>,
  opts: { purpose: ElevationPurpose; target?: string | null },
): ElevationRow {
  requireAdmin(req as Pick<FastifyRequest, 'member'>, '仅管理员可执行此操作');
  const db = getDb();
  const res = validateElevation(db, {
    memberId: req.member.id,
    elevationId: headerValue(req as FastifyRequest, ELEVATION_HEADER),
    purpose: opts.purpose,
    target: opts.target ?? null,
  });
  if (!res.ok) throw new HttpError(403, res.code, res.message);
  return res.elevation;
}

/** 续期：仅会话所属成员，未撤销/未结束（过期可续期）→ 从现在起延长 ttl <= 30 分钟；记录审计。 */
export function renewElevationSession(
  db: Database.Database,
  id: string,
  memberId: string,
  ttlMinutesRaw: unknown,
  nowMs: number = Date.now(),
): ElevationRow {
  const ttlMinutes = normalizeTtlMinutes(ttlMinutesRaw);
  const row = findElevation(db, id);
  if (!row || row.member_id !== memberId) throw new HttpError(404, 'not_found', '提权会话不存在');
  const status = effectiveElevationStatus(row, nowMs);
  if (status === 'revoked' || status === 'ended') {
    throw new HttpError(409, 'elevation_revoked', '提权会话已撤销或结束，不能续期，请重新申请');
  }
  const expiresAt = new Date(nowMs + ttlMinutes * 60_000).toISOString();
  db.prepare(`UPDATE admin_elevations SET expires_at = ?, status = 'active' WHERE id = ?`).run(expiresAt, id);
  logAdminAudit(db, {
    memberId,
    elevationId: id,
    action: 'elevation.renew',
    module: 'elevation',
    purpose: row.purpose,
    targetScope: row.target_scope,
    summary: `续期提权会话 ${id}：TTL ${ttlMinutes} 分钟（${status === 'expired' ? '过期后续期' : '有效期内续期'}）`,
    changeSummary: `expires_at: ${row.expires_at} → ${expiresAt}`,
    result: 'ok',
    createdAt: new Date(nowMs).toISOString(),
  });
  return findElevation(db, id)!;
}

/** 会话审计条目（用于生成摘要；排除摘要条目自身）。 */
export function listElevationAudit(db: Database.Database, elevationId: string) {
  const rows = listAdminAudit(db, { elevationId, limit: 500, offset: 0 });
  return rows
    .filter((r) => r.action !== 'elevation.summary')
    .sort((a, b) => (a.id > b.id ? 1 : a.id < b.id ? -1 : 0));
}

function operatorName(db: Database.Database, memberId: string): string {
  try {
    const row = db.prepare(`SELECT name FROM members WHERE id = ?`).get(memberId) as { name?: string } | undefined;
    return row?.name ?? '';
  } catch {
    return '';
  }
}

/** 生成脱敏会话 Markdown 摘要（操作者 / 原因 / 范围 / 读取摘要 / 变更 / 结果 / AI 依据 / 待办）。 */
export function buildElevationSummaryMarkdown(
  db: Database.Database,
  elevation: ElevationRow,
  nowMs: number = Date.now(),
): string {
  const entries = listElevationAudit(db, elevation.id);
  const status = effectiveElevationStatus(elevation, nowMs);
  const name = operatorName(db, elevation.member_id);
  const md = buildAuditMarkdown(entries, {
    title: `管理员提权会话摘要（脱敏）· ${elevation.purpose}`,
    operator: name ? `${name}（${elevation.member_id}）` : elevation.member_id,
    operatorId: elevation.member_id,
    elevation: {
      id: elevation.id,
      purpose: elevation.purpose,
      target_scope: elevation.target_scope,
      reason: elevation.reason,
    },
    exportedAt: new Date(nowMs).toISOString(),
  });
  const header = [
    '',
    '## 会话生命周期',
    '',
    `- 会话 ID：${elevation.id}`,
    `- 用途：${elevation.purpose}`,
    `- 目标范围：${elevation.target_scope}`,
    `- 申请原因：${elevation.reason}`,
    `- 签发时间：${elevation.issued_at}`,
    `- 到期时间：${elevation.expires_at}`,
    `- 撤销时间：${elevation.revoked_at ?? '—'}`,
    `- 结束时间：${elevation.ended_at ?? '—'}`,
    `- 当前状态：${status}`,
    `- 二次确认方式：${elevation.confirm_method}`,
    '',
  ].join('\n');
  return `${md}${header}`;
}

/** 将摘要存入审计日志（action=elevation.summary，多行脱敏）。 */
export function storeElevationSummary(db: Database.Database, elevation: ElevationRow, md: string, nowMs: number = Date.now()): number {
  const info = db
    .prepare(
      `INSERT INTO admin_audit_log
         (member_id, elevation_id, action, module, purpose, target_scope, summary, change_summary, result, ai_basis, todo, created_at)
       VALUES (?, ?, 'elevation.summary', 'elevation', ?, ?, ?, ?, 'ok', NULL, NULL, ?)`,
    )
    .run(
      elevation.member_id,
      elevation.id,
      sanitizeAuditField(elevation.purpose, 60),
      sanitizeAuditField(elevation.target_scope, 200),
      sanitizeAuditMultiline(md, 8000),
      `会话状态=${elevation.status}`,
      new Date(nowMs).toISOString(),
    );
  return Number(info.lastInsertRowid);
}

/** 立即撤销提权（无需当前会话有效）。返回撤销后的行与 Markdown 摘要。 */
export function revokeElevationSession(
  db: Database.Database,
  id: string,
  memberId: string,
  nowMs: number = Date.now(),
): { elevation: ElevationRow; summary_md: string } {
  const row = findElevation(db, id);
  if (!row || row.member_id !== memberId) throw new HttpError(404, 'not_found', '提权会话不存在');
  if (effectiveElevationStatus(row, nowMs) !== 'revoked') {
    const ts = new Date(nowMs).toISOString();
    db.prepare(`UPDATE admin_elevations SET revoked_at = ?, status = 'revoked' WHERE id = ?`).run(ts, id);
    logAdminAudit(db, {
      memberId,
      elevationId: id,
      action: 'elevation.revoke',
      module: 'elevation',
      purpose: row.purpose,
      targetScope: row.target_scope,
      summary: `撤销提权会话 ${id}（用途 ${row.purpose}，范围 ${row.target_scope}）`,
      result: 'ok',
      createdAt: ts,
    });
  }
  const updated = findElevation(db, id)!;
  const summary_md = buildElevationSummaryMarkdown(db, updated, nowMs);
  storeElevationSummary(db, updated, summary_md, nowMs);
  return { elevation: updated, summary_md };
}

/** 结束提权会话：自动生成脱敏 Markdown 摘要并存储。 */
export function endElevationSession(
  db: Database.Database,
  id: string,
  memberId: string,
  nowMs: number = Date.now(),
): { elevation: ElevationRow; summary_md: string } {
  const row = findElevation(db, id);
  if (!row || row.member_id !== memberId) throw new HttpError(404, 'not_found', '提权会话不存在');
  const ts = new Date(nowMs).toISOString();
  if (effectiveElevationStatus(row, nowMs) !== 'ended' && effectiveElevationStatus(row, nowMs) !== 'revoked') {
    db.prepare(`UPDATE admin_elevations SET ended_at = ?, status = 'ended' WHERE id = ?`).run(ts, id);
    logAdminAudit(db, {
      memberId,
      elevationId: id,
      action: 'elevation.end',
      module: 'elevation',
      purpose: row.purpose,
      targetScope: row.target_scope,
      summary: `结束提权会话 ${id}，自动生成脱敏摘要`,
      result: 'ok',
      createdAt: ts,
    });
  }
  const updated = findElevation(db, id)!;
  const summary_md = buildElevationSummaryMarkdown(db, updated, nowMs);
  storeElevationSummary(db, updated, summary_md, nowMs);
  return { elevation: updated, summary_md };
}

/** 提权会话对外视图（动态状态；不包含任何确认凭据）。 */
export function presentElevation(row: ElevationRow, nowMs: number = Date.now()): Record<string, unknown> {
  const ttlMinutes = Math.max(0, Math.round((Date.parse(row.expires_at) - nowMs) / 60_000));
  return {
    id: row.id,
    member_id: row.member_id,
    purpose: row.purpose,
    target_scope: row.target_scope,
    reason: row.reason,
    issued_at: row.issued_at,
    expires_at: row.expires_at,
    revoked_at: row.revoked_at,
    ended_at: row.ended_at,
    status: effectiveElevationStatus(row, nowMs),
    confirm_method: row.confirm_method,
    remaining_minutes: ttlMinutes,
  };
}

/** 列出当前管理员自己的提权会话（活动与最近记录，新在前）。 */
export function listMemberElevations(db: Database.Database, memberId: string, limit = 50): ElevationRow[] {
  const lim = Math.max(1, Math.min(200, Math.floor(limit)));
  return db
    .prepare(`SELECT * FROM admin_elevations WHERE member_id = ? ORDER BY issued_at DESC, id DESC LIMIT ?`)
    .all(memberId, lim) as ElevationRow[];
}

export function nowIsoForElevation(nowMs: number = Date.now()): string {
  return nowMs === Date.now() ? nowIso() : new Date(nowMs).toISOString();
}
