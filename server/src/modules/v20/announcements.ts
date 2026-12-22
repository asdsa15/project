/**
 * LifeOS v2.0 · 管理员公告（server-v20）
 *
 * 管理端（管理员专属，显式 requireAdmin + app.ts 统一 /api/admin/* 守卫双保险）：
 *   GET    /api/admin/announcements               全部公告（默认不含已删；?include_deleted=1 含软删），
 *                                                 pinned DESC, created_at DESC，附 read_count（已读人数）
 *   POST   /api/admin/announcements               创建公告（201）→ { ok, announcement }
 *   PATCH  /api/admin/announcements/:id           更新（部分字段）→ { ok, announcement }
 *   DELETE /api/admin/announcements/:id           软删（deleted_at）→ { ok, id }
 *
 * 客户端（所有已登录成员）：
 *   GET  /api/announcements                       时间窗内、未删、目标范围命中当前成员的公告（含已读/已关闭状态）
 *                                                 + server_time；pinned DESC, starts_at/created_at DESC
 *   POST /api/announcements/:id/read              标记已读 / upsert 状态（body.dismissed 可传 true/false）
 *   POST /api/announcements/:id/dismiss           标记已关闭（等价 read + dismissed=true，幂等）
 *
 * 时间窗：starts_at 为空或 <= now；ends_at 为空或 >= now（均为归一后的 UTC ISO 字符串）。
 * 目标范围：all / role（命中 req.member.role）/ members（命中 req.member.id）。
 */
import { randomUUID } from 'node:crypto';
import type { FastifyInstance, FastifyReply } from 'fastify';
import { getDb, nowIso } from '../../db/index.js';
import { requireAdmin } from '../../auth/index.js';
import { HttpError } from '../../lib/sync.js';
import { logAdminAudit } from '../../lib/audit.js';
import { queryString } from './shared.js';

type Row = Record<string, unknown>;

const KINDS = new Set(['info', 'maintenance', 'important']);
const DISPLAY_MODES = new Set(['banner', 'popup', 'message']);
const TARGET_SCOPES = new Set(['all', 'role', 'members']);

function badRequest(message: string): HttpError {
  return new HttpError(400, 'invalid_body', message);
}

function parseJsonArray(raw: unknown): string[] {
  if (Array.isArray(raw)) {
    return raw.map((v) => (typeof v === 'string' ? v.trim() : '')).filter((v) => v.length > 0);
  }
  if (typeof raw !== 'string' || raw.trim() === '') return [];
  try {
    const decoded = JSON.parse(raw);
    if (!Array.isArray(decoded)) return [];
    return decoded.map((v) => (typeof v === 'string' ? v.trim() : '')).filter((v) => v.length > 0);
  } catch {
    return [];
  }
}

/** 归一字符串数组（接受数组或 JSON 数组字符串；去重保序）。 */
function normalizeJsonArrayString(raw: unknown, field: string): string {
  let arr: unknown[];
  if (raw === undefined || raw === null || raw === '') {
    arr = [];
  } else if (Array.isArray(raw)) {
    arr = raw;
  } else if (typeof raw === 'string') {
    let decoded: unknown;
    try {
      decoded = JSON.parse(raw);
    } catch {
      throw badRequest(`${field} 必须是 JSON 字符串数组`);
    }
    if (!Array.isArray(decoded)) throw badRequest(`${field} 必须是 JSON 字符串数组`);
    arr = decoded;
  } else {
    throw badRequest(`${field} 必须是 JSON 字符串数组`);
  }
  const out: string[] = [];
  for (const v of arr) {
    if (typeof v !== 'string') throw badRequest(`${field} 只能包含字符串`);
    const t = v.trim();
    if (t && !out.includes(t)) out.push(t);
  }
  return JSON.stringify(out);
}

function parseBoolFlag(raw: unknown, field: string, fallback: 0 | 1): 0 | 1 {
  if (raw === undefined) return fallback;
  if (typeof raw === 'boolean') return raw ? 1 : 0;
  if (typeof raw === 'number') return raw !== 0 ? 1 : 0;
  if (typeof raw === 'string') {
    const s = raw.trim().toLowerCase();
    if (s === 'true' || s === '1') return 1;
    if (s === 'false' || s === '0') return 0;
  }
  throw badRequest(`${field} 必须为布尔值`);
}

/** ISO 时间或空：空/ null → null；合法 → 归一 UTC ISO；非法 → 400。 */
function normalizeTime(raw: unknown, field: string): string | null {
  if (raw === undefined || raw === null) return null;
  if (typeof raw !== 'string') throw badRequest(`${field} 必须为 ISO 时间字符串或留空`);
  const s = raw.trim();
  if (s === '') return null;
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) throw badRequest(`${field} 必须为合法的 ISO 时间或留空`);
  return new Date(ms).toISOString();
}

function assertWindow(startsAt: string | null, endsAt: string | null): void {
  if (startsAt && endsAt) {
    const s = Date.parse(startsAt);
    const e = Date.parse(endsAt);
    if (Number.isFinite(s) && Number.isFinite(e) && e <= s) {
      throw badRequest('结束时间必须晚于开始时间');
    }
  }
}

function serializeRow(row: Row, extra?: Record<string, unknown>): Record<string, unknown> {
  const roles = parseJsonArray(row['target_roles_json']);
  const members = parseJsonArray(row['target_member_ids_json']);
  return {
    id: String(row['id'] ?? ''),
    title: String(row['title'] ?? ''),
    body: String(row['body'] ?? ''),
    kind: String(row['kind'] ?? 'info'),
    starts_at: row['starts_at'] ?? null,
    ends_at: row['ends_at'] ?? null,
    target_scope: String(row['target_scope'] ?? 'all'),
    target_roles_json: JSON.stringify(roles),
    target_member_ids_json: JSON.stringify(members),
    target_roles: roles,
    target_member_ids: members,
    display_mode: String(row['display_mode'] ?? 'banner'),
    dismissible: Number(row['dismissible'] ?? 1) ? 1 : 0,
    pinned: Number(row['pinned'] ?? 0) ? 1 : 0,
    created_by: row['created_by'] ?? null,
    created_at: String(row['created_at'] ?? ''),
    updated_at: String(row['updated_at'] ?? ''),
    deleted_at: row['deleted_at'] ?? null,
    ...(extra ?? {}),
  };
}

function normalizeKind(raw: unknown, fallback: string): string {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'string' || !KINDS.has(raw.trim())) {
    throw badRequest('kind 必须是 info / maintenance / important');
  }
  return raw.trim();
}

function normalizeDisplayMode(raw: unknown, fallback: string): string {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'string' || !DISPLAY_MODES.has(raw.trim())) {
    throw badRequest('display_mode 必须是 banner / popup / message');
  }
  return raw.trim();
}

function normalizeTargetScope(raw: unknown, fallback: string): string {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'string' || !TARGET_SCOPES.has(raw.trim())) {
    throw badRequest('target_scope 必须是 all / role / members');
  }
  return raw.trim();
}

function isValidWindow(row: Row, nowMs: number): boolean {
  const startRaw = row['starts_at'];
  const endRaw = row['ends_at'];
  if (typeof startRaw === 'string' && startRaw.trim() !== '') {
    const s = Date.parse(startRaw);
    if (!Number.isFinite(s) || s > nowMs) return false;
  }
  if (typeof endRaw === 'string' && endRaw.trim() !== '') {
    const e = Date.parse(endRaw);
    if (!Number.isFinite(e) || e < nowMs) return false;
  }
  return true;
}

function targetsMember(row: Row, member: { id: string; role: string }): boolean {
  const scope = String(row['target_scope'] ?? 'all');
  if (scope === 'all') return true;
  if (scope === 'role') return parseJsonArray(row['target_roles_json']).includes(member.role);
  if (scope === 'members') return parseJsonArray(row['target_member_ids_json']).includes(member.id);
  return false;
}

function findAnnouncement(id: string, opts?: { includeDeleted?: boolean }): Row | undefined {
  const db = getDb();
  const row = db.prepare('SELECT * FROM announcements WHERE id = ?').get(id) as Row | undefined;
  if (!row) return undefined;
  if (!opts?.includeDeleted && row['deleted_at']) return undefined;
  return row;
}

function compareDesc(a: unknown, b: unknown): number {
  return String(b ?? '').localeCompare(String(a ?? ''));
}

function sortForAdmin(rows: Row[]): Row[] {
  return rows.sort((a, b) => {
    const pin = Number(b['pinned'] ?? 0) - Number(a['pinned'] ?? 0);
    if (pin !== 0) return pin;
    const t = compareDesc(a['created_at'], b['created_at']);
    if (t !== 0) return t;
    return String(a['id']).localeCompare(String(b['id']));
  });
}

function sortForClient(rows: Row[]): Row[] {
  return rows.sort((a, b) => {
    const pin = Number(b['pinned'] ?? 0) - Number(a['pinned'] ?? 0);
    if (pin !== 0) return pin;
    const ta = a['starts_at'] ?? a['created_at'];
    const tb = b['starts_at'] ?? b['created_at'];
    const t = compareDesc(ta, tb);
    if (t !== 0) return t;
    return compareDesc(a['created_at'], b['created_at']);
  });
}

/** 创建/更新共用字段归一结果。 */
type AnnouncementFields = {
  title: string;
  body: string;
  kind: string;
  starts_at: string | null;
  ends_at: string | null;
  target_scope: string;
  target_roles_json: string;
  target_member_ids_json: string;
  display_mode: string;
  dismissible: 0 | 1;
  pinned: 0 | 1;
};

function buildCreateFields(body: Record<string, unknown>): AnnouncementFields {
  const rawTitle = body['title'];
  const title = typeof rawTitle === 'string' ? rawTitle.trim() : '';
  if (!title) throw badRequest('公告标题不能为空');
  if (title.length > 200) throw badRequest('公告标题不能超过 200 个字符');
  const startsAt = normalizeTime(body['starts_at'], 'starts_at');
  const endsAt = normalizeTime(body['ends_at'], 'ends_at');
  assertWindow(startsAt, endsAt);
  return {
    title,
    body: body['body'] === undefined || body['body'] === null ? '' : String(body['body']),
    kind: normalizeKind(body['kind'], 'info'),
    starts_at: startsAt,
    ends_at: endsAt,
    target_scope: normalizeTargetScope(body['target_scope'], 'all'),
    target_roles_json: normalizeJsonArrayString(body['target_roles_json'] ?? body['target_roles'], 'target_roles_json'),
    target_member_ids_json: normalizeJsonArrayString(
      body['target_member_ids_json'] ?? body['target_member_ids'],
      'target_member_ids_json',
    ),
    display_mode: normalizeDisplayMode(body['display_mode'], 'banner'),
    dismissible: parseBoolFlag(body['dismissible'], 'dismissible', 1),
    pinned: parseBoolFlag(body['pinned'], 'pinned', 0),
  };
}

function buildPatchFields(existing: Row, body: Record<string, unknown>): AnnouncementFields {
  let title = String(existing['title'] ?? '');
  if (body['title'] !== undefined) {
    const t = typeof body['title'] === 'string' ? body['title'].trim() : '';
    if (!t) throw badRequest('公告标题不能为空');
    if (t.length > 200) throw badRequest('公告标题不能超过 200 个字符');
    title = t;
  }
  const hasStarts = Object.prototype.hasOwnProperty.call(body, 'starts_at');
  const hasEnds = Object.prototype.hasOwnProperty.call(body, 'ends_at');
  const startsAt = hasStarts
    ? normalizeTime(body['starts_at'], 'starts_at')
    : (existing['starts_at'] as string | null) ?? null;
  const endsAt = hasEnds
    ? normalizeTime(body['ends_at'], 'ends_at')
    : (existing['ends_at'] as string | null) ?? null;
  assertWindow(startsAt, endsAt);
  const hasRoles =
    Object.prototype.hasOwnProperty.call(body, 'target_roles_json') ||
    Object.prototype.hasOwnProperty.call(body, 'target_roles');
  const hasMembers =
    Object.prototype.hasOwnProperty.call(body, 'target_member_ids_json') ||
    Object.prototype.hasOwnProperty.call(body, 'target_member_ids');
  return {
    title,
    body: body['body'] === undefined ? String(existing['body'] ?? '') : body['body'] === null ? '' : String(body['body']),
    kind: normalizeKind(body['kind'], String(existing['kind'] ?? 'info')),
    starts_at: startsAt,
    ends_at: endsAt,
    target_scope: normalizeTargetScope(body['target_scope'], String(existing['target_scope'] ?? 'all')),
    target_roles_json: hasRoles
      ? normalizeJsonArrayString(
          body['target_roles_json'] ?? body['target_roles'],
          'target_roles_json',
        )
      : JSON.stringify(parseJsonArray(existing['target_roles_json'])),
    target_member_ids_json: hasMembers
      ? normalizeJsonArrayString(
          body['target_member_ids_json'] ?? body['target_member_ids'],
          'target_member_ids_json',
        )
      : JSON.stringify(parseJsonArray(existing['target_member_ids_json'])),
    display_mode: normalizeDisplayMode(body['display_mode'], String(existing['display_mode'] ?? 'banner')),
    dismissible: parseBoolFlag(body['dismissible'], 'dismissible', Number(existing['dismissible'] ?? 1) ? 1 : 0),
    pinned: parseBoolFlag(body['pinned'], 'pinned', Number(existing['pinned'] ?? 0) ? 1 : 0),
  };
}

function upsertRead(announcementId: string, memberId: string, dismissed: boolean | undefined, reply?: FastifyReply) {
  const db = getDb();
  const existing = db
    .prepare('SELECT read_at, dismissed_at FROM announcement_reads WHERE announcement_id = ? AND member_id = ?')
    .get(announcementId, memberId) as { read_at: string; dismissed_at: string | null } | undefined;
  const now = nowIso();
  let readAt: string;
  let dismissedAt: string | null;
  if (existing) {
    readAt = now;
    dismissedAt = existing.dismissed_at;
    if (dismissed === true && dismissedAt === null) dismissedAt = now;
    else if (dismissed === false) dismissedAt = null;
    db.prepare('UPDATE announcement_reads SET read_at = ?, dismissed_at = ? WHERE announcement_id = ? AND member_id = ?').run(
      readAt,
      dismissedAt,
      announcementId,
      memberId,
    );
  } else {
    readAt = now;
    dismissedAt = dismissed === true ? now : null;
    db.prepare(
      'INSERT INTO announcement_reads (announcement_id, member_id, read_at, dismissed_at) VALUES (?, ?, ?, ?)',
    ).run(announcementId, memberId, readAt, dismissedAt);
  }
  if (reply) reply.code(200);
  return {
    ok: true,
    announcement_id: announcementId,
    member_id: memberId,
    read_at: readAt,
    dismissed_at: dismissedAt,
    is_read: true,
    is_dismissed: dismissedAt !== null,
  };
}

export function registerAnnouncementRoutes(app: FastifyInstance): void {
  /* ------------------------------ 管理端 ------------------------------ */

  app.get('/api/admin/announcements', async (req) => {
    requireAdmin(req, '仅管理员可查看公告');
    const includeDeleted = ['1', 'true', 'yes'].includes((queryString((req.query as Record<string, unknown>)['include_deleted']) ?? '').toLowerCase());
    const db = getDb();
    const sql = `SELECT a.*,
                        (SELECT COUNT(*) FROM announcement_reads r WHERE r.announcement_id = a.id) AS read_count
                   FROM announcements a
                  ${includeDeleted ? '' : 'WHERE a.deleted_at IS NULL'}`;
    const rows = db.prepare(sql).all() as Row[];
    const sorted = sortForAdmin(rows);
    return {
      announcements: sorted.map((r) => serializeRow(r, { read_count: Number(r['read_count'] ?? 0) })),
    };
  });

  app.post('/api/admin/announcements', async (req, reply) => {
    requireAdmin(req, '仅管理员可发布公告');
    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    const fields = buildCreateFields(body);
    const db = getDb();
    const id = randomUUID();
    const now = nowIso();
    db.prepare(
      `INSERT INTO announcements
         (id, title, body, kind, starts_at, ends_at, target_scope, target_roles_json, target_member_ids_json,
          display_mode, dismissible, pinned, created_by, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
    ).run(
      id,
      fields.title,
      fields.body,
      fields.kind,
      fields.starts_at,
      fields.ends_at,
      fields.target_scope,
      fields.target_roles_json,
      fields.target_member_ids_json,
      fields.display_mode,
      fields.dismissible,
      fields.pinned,
      req.member.id,
      now,
      now,
    );
    const row = findAnnouncement(id)!;
    logAdminAudit(db, {
      memberId: req.member.id,
      action: 'announcement.create',
      module: 'announcements',
      purpose: 'announcements',
      targetScope: `announcement:${id}`,
      summary: `发布公告「${fields.title.slice(0, 60)}」（kind=${fields.kind}，scope=${fields.target_scope}）`,
      changeSummary: `announcement_id=${id}; kind=${fields.kind}; target_scope=${fields.target_scope}; pinned=${fields.pinned}`,
      result: 'ok',
    });
    reply.code(201);
    return { ok: true, announcement: serializeRow(row, { read_count: 0 }) };
  });

  app.patch('/api/admin/announcements/:id', async (req) => {
    requireAdmin(req, '仅管理员可修改公告');
    const { id } = req.params as { id: string };
    const existing = findAnnouncement(id);
    if (!existing) throw new HttpError(404, 'not_found', '公告不存在');
    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    const fields = buildPatchFields(existing, body);
    const now = nowIso();
    getDb()
      .prepare(
        `UPDATE announcements
            SET title = ?, body = ?, kind = ?, starts_at = ?, ends_at = ?, target_scope = ?,
                target_roles_json = ?, target_member_ids_json = ?, display_mode = ?,
                dismissible = ?, pinned = ?, updated_at = ?
          WHERE id = ?`,
      )
      .run(
        fields.title,
        fields.body,
        fields.kind,
        fields.starts_at,
        fields.ends_at,
        fields.target_scope,
        fields.target_roles_json,
        fields.target_member_ids_json,
        fields.display_mode,
        fields.dismissible,
        fields.pinned,
        now,
        id,
      );
    const updated = findAnnouncement(id)!;
    const readCount = (
      getDb().prepare('SELECT COUNT(*) AS c FROM announcement_reads WHERE announcement_id = ?').get(id) as { c: number }
    ).c;
    logAdminAudit(getDb(), {
      memberId: req.member.id,
      action: 'announcement.update',
      module: 'announcements',
      purpose: 'announcements',
      targetScope: `announcement:${id}`,
      summary: `修改公告「${fields.title.slice(0, 60)}」（kind=${fields.kind}，scope=${fields.target_scope}）`,
      changeSummary: `announcement_id=${id}; fields=${Object.keys(body).slice(0, 12).join(',')}`,
      result: 'ok',
    });
    return { ok: true, announcement: serializeRow(updated, { read_count: Number(readCount) || 0 }) };
  });

  app.delete('/api/admin/announcements/:id', async (req) => {
    requireAdmin(req, '仅管理员可删除公告');
    const { id } = req.params as { id: string };
    const existing = findAnnouncement(id, { includeDeleted: true });
    if (!existing) throw new HttpError(404, 'not_found', '公告不存在');
    if (!existing['deleted_at']) {
      const now = nowIso();
      getDb()
        .prepare('UPDATE announcements SET deleted_at = ?, updated_at = ? WHERE id = ?')
        .run(now, now, id);
      logAdminAudit(getDb(), {
        memberId: req.member.id,
        action: 'announcement.delete',
        module: 'announcements',
        purpose: 'announcements',
        targetScope: `announcement:${id}`,
        summary: `软删公告「${String(existing['title'] ?? '').slice(0, 60)}」`,
        changeSummary: `announcement_id=${id}; deleted_at=${now}`,
        result: 'ok',
      });
    }
    return { ok: true, id };
  });

  /* ------------------------------ 客户端 ------------------------------ */

  app.get('/api/announcements', async (req) => {
    const member = req.member;
    const db = getDb();
    const now = new Date();
    const nowMs = now.getTime();
    const rows = db
      .prepare(
        `SELECT a.*,
                r.read_at AS read_at,
                r.dismissed_at AS dismissed_at
           FROM announcements a
           LEFT JOIN announcement_reads r
             ON r.announcement_id = a.id AND r.member_id = ?
          WHERE a.deleted_at IS NULL`,
      )
      .all(member.id) as Row[];
    const visible = rows.filter((row) => isValidWindow(row, nowMs) && targetsMember(row, member));
    const sorted = sortForClient(visible);
    return {
      announcements: sorted.map((row) =>
        serializeRow(row, {
          read_at: row['read_at'] ?? null,
          dismissed_at: row['dismissed_at'] ?? null,
          is_read: row['read_at'] != null,
          is_dismissed: row['dismissed_at'] != null,
        }),
      ),
      server_time: now.toISOString(),
    };
  });

  app.post('/api/announcements/:id/read', async (req) => {
    const { id } = req.params as { id: string };
    const row = findAnnouncement(id);
    if (!row) throw new HttpError(404, 'not_found', '公告不存在或已删除');
    const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
    let dismissed: boolean | undefined;
    if (body['dismissed'] !== undefined) {
      dismissed = parseBoolFlag(body['dismissed'], 'dismissed', 0) === 1;
    }
    return upsertRead(id, req.member.id, dismissed);
  });

  app.post('/api/announcements/:id/dismiss', async (req) => {
    const { id } = req.params as { id: string };
    const row = findAnnouncement(id);
    if (!row) throw new HttpError(404, 'not_found', '公告不存在或已删除');
    return upsertRead(id, req.member.id, true);
  });
}
