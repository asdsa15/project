/**
 * LifeOS §11 应用内建议送达（首页与收件箱共用同一建议 ID）
 *
 * - 按 (owner_id, event_key, valid_until) 唯一约束去重；
 * - 支持每日上限与免打扰时段（默认 22:00–07:00，北京时间）；
 * - 支持 done / snooze / dismiss，过期或已处理后两处同步消失；无新依据不反复展示被忽略的建议；
 * - 查看详情时按当前权限重新校验（verifyAndFetchSource），权限撤回后隐藏详情；
 * - 按唯一建议 ID 统计展示、采纳、忽略、推迟指标。
 */
import type Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { verifyAndFetchSource } from './ai-read-tools.js';

type Db = Database.Database;

export type SuggestionStatus = 'active' | 'done' | 'snoozed' | 'dismissed' | 'expired';

export type SuggestionRow = {
  id: string;
  owner_id: string;
  event_key: string;
  valid_until: string;
  kind: string;
  title: string;
  summary: string;
  evidence_json: string;
  source_entity_type: string | null;
  source_entity_id: string | null;
  status: SuggestionStatus;
  snooze_until: string | null;
  shown_count: number;
  created_at: string;
  updated_at: string;
};

const readyDbs = new WeakSet<object>();

export function ensureSuggestionsTable(db: Db): void {
  if (readyDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS ai_suggestions (
      id                 TEXT PRIMARY KEY,
      owner_id           TEXT NOT NULL,
      event_key          TEXT NOT NULL,
      valid_until        TEXT NOT NULL,
      kind               TEXT NOT NULL,
      title              TEXT NOT NULL,
      summary            TEXT NOT NULL,
      evidence_json      TEXT NOT NULL DEFAULT '{}',
      source_entity_type TEXT,
      source_entity_id   TEXT,
      status             TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','done','snoozed','dismissed','expired')),
      snooze_until       TEXT,
      shown_count        INTEGER NOT NULL DEFAULT 0,
      created_at         TEXT NOT NULL,
      updated_at         TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS ux_ai_suggestions_dedup
      ON ai_suggestions(owner_id, event_key, valid_until);
    CREATE INDEX IF NOT EXISTS ix_ai_suggestions_owner_status
      ON ai_suggestions(owner_id, status, valid_until);
  `);
  readyDbs.add(db);
}

/** 幂等创建或复用建议（同一事件+有效期不重复生成；已被 dismiss/done 不会复活） */
export function upsertInAppSuggestion(
  db: Db,
  input: {
    ownerId: string;
    eventKey: string;
    validUntil: string;
    kind: string;
    title: string;
    summary: string;
    evidence?: Record<string, unknown>;
    sourceEntityType?: string | null;
    sourceEntityId?: string | null;
    nowMs?: number;
  },
): { id: string; created: boolean; status: SuggestionStatus } {
  ensureSuggestionsTable(db);
  const now = new Date(input.nowMs ?? Date.now()).toISOString();
  const existing = db
    .prepare(`SELECT id, status FROM ai_suggestions WHERE owner_id = ? AND event_key = ? AND valid_until = ?`)
    .get(input.ownerId, input.eventKey, input.validUntil) as { id: string; status: SuggestionStatus } | undefined;
  if (existing) {
    return { id: existing.id, created: false, status: existing.status };
  }
  const id = randomUUID();
  db.prepare(
    `INSERT INTO ai_suggestions (
      id, owner_id, event_key, valid_until, kind, title, summary, evidence_json,
      source_entity_type, source_entity_id, status, snooze_until, shown_count, created_at, updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', NULL, 0, ?, ?)`,
  ).run(
    id,
    input.ownerId,
    input.eventKey,
    input.validUntil,
    input.kind,
    input.title.slice(0, 120),
    input.summary.slice(0, 400),
    JSON.stringify(input.evidence ?? {}),
    input.sourceEntityType ?? null,
    input.sourceEntityId ?? null,
    now,
    now,
  );
  return { id, created: true, status: 'active' };
}

/** 判断北京时间当前小时是否在免打扰时段内（默认 22:00–07:00） */
export function isQuietHoursBeijing(nowMs: number, startHour = 22, endHour = 7): boolean {
  const hour = new Date(nowMs + 8 * 3_600_000).getUTCHours();
  if (startHour > endHour) {
    return hour >= startHour || hour < endHour;
  }
  return hour >= startHour && hour < endHour;
}

/**
 * 列出当前可见建议（首页与收件箱共用此查询，确保两处同步显示/消失）。
 * 免打扰时段且 surface='home' 时不主动展示；超过 dailyLimit 时裁剪。
 */
export function listActiveSuggestions(
  db: Db,
  ownerId: string,
  opts: {
    surface?: 'home' | 'inbox';
    dailyLimit?: number;
    quietStartHour?: number;
    quietEndHour?: number;
    nowMs?: number;
  } = {},
): { items: SuggestionRow[]; suppressedByQuietHours: boolean } {
  ensureSuggestionsTable(db);
  const nowMs = opts.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const surface = opts.surface ?? 'inbox';

  if (surface === 'home' && isQuietHoursBeijing(nowMs, opts.quietStartHour ?? 22, opts.quietEndHour ?? 7)) {
    return { items: [], suppressedByQuietHours: true };
  }

  // 自动将已过期的 active/snoozed 标记为 expired
  db.prepare(
    `UPDATE ai_suggestions SET status = 'expired', updated_at = ?
      WHERE owner_id = ? AND status IN ('active','snoozed') AND valid_until <= ?`,
  ).run(now, ownerId, now);

  // 到点的 snoozed 恢复为 active
  db.prepare(
    `UPDATE ai_suggestions SET status = 'active', snooze_until = NULL, updated_at = ?
      WHERE owner_id = ? AND status = 'snoozed' AND snooze_until IS NOT NULL AND snooze_until <= ?`,
  ).run(now, ownerId, now);

  const limit = Math.max(1, Math.min(20, opts.dailyLimit ?? 5));
  const rows = db
    .prepare(
      `SELECT * FROM ai_suggestions
        WHERE owner_id = ? AND status = 'active' AND valid_until > ?
        ORDER BY created_at DESC LIMIT ?`,
    )
    .all(ownerId, now, limit) as SuggestionRow[];

  // 过滤已撤回权限的关联记录，避免在首页/收件箱暴露无权查看的详情
  const visible: SuggestionRow[] = [];
  for (const r of rows) {
    if (r.source_entity_type && r.source_entity_id) {
      const check = verifyAndFetchSource(db, ownerId, r.source_entity_type, r.source_entity_id);
      if (!check.allowed) continue;
    }
    visible.push(r);
  }
  return { items: visible, suppressedByQuietHours: false };
}

/** 反馈操作：完成 / 稍后处理 / 不感兴趣（同一建议 ID 跨端幂等） */
export function actOnSuggestion(
  db: Db,
  ownerId: string,
  suggestionId: string,
  action: 'done' | 'snooze' | 'dismiss',
  opts: { snoozeHours?: number; nowMs?: number } = {},
): { ok: boolean; status?: SuggestionStatus } {
  ensureSuggestionsTable(db);
  const nowMs = opts.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const nextStatus: SuggestionStatus = action === 'done' ? 'done' : action === 'dismiss' ? 'dismissed' : 'snoozed';
  const snoozeUntil =
    action === 'snooze' ? new Date(nowMs + Math.max(1, opts.snoozeHours ?? 4) * 3_600_000).toISOString() : null;
  const res = db
    .prepare(
      `UPDATE ai_suggestions SET status = ?, snooze_until = ?, updated_at = ?
        WHERE id = ? AND owner_id = ?`,
    )
    .run(nextStatus, snoozeUntil, now, suggestionId, ownerId);
  return res.changes > 0 ? { ok: true, status: nextStatus } : { ok: false };
}

/** 查看建议详情（再次核对关联记录权限，失效后隐藏详情） */
export function getSuggestionDetail(
  db: Db,
  ownerId: string,
  suggestionId: string,
): { allowed: boolean; suggestion?: SuggestionRow; sourceRecord?: Record<string, unknown>; reason?: string } {
  ensureSuggestionsTable(db);
  const row = db
    .prepare(`SELECT * FROM ai_suggestions WHERE id = ? AND owner_id = ?`)
    .get(suggestionId, ownerId) as SuggestionRow | undefined;
  if (!row) return { allowed: false, reason: 'not_found' };
  if (row.source_entity_type && row.source_entity_id) {
    const check = verifyAndFetchSource(db, ownerId, row.source_entity_type, row.source_entity_id);
    if (!check.allowed) {
      return { allowed: false, reason: check.reason ?? 'permission_revoked' };
    }
    return { allowed: true, suggestion: row, sourceRecord: check.record };
  }
  return { allowed: true, suggestion: row };
}

/** 按唯一建议 ID 统计触达与反馈指标（§11） */
export function getSuggestionMetrics(db: Db, ownerId: string): Record<string, number> {
  ensureSuggestionsTable(db);
  const rows = db
    .prepare(`SELECT status, COUNT(*) AS c FROM ai_suggestions WHERE owner_id = ? GROUP BY status`)
    .all(ownerId) as Array<{ status: SuggestionStatus; c: number }>;
  const out: { total: number; active: number; done: number; snoozed: number; dismissed: number; expired: number } = {
    total: 0,
    active: 0,
    done: 0,
    snoozed: 0,
    dismissed: 0,
    expired: 0,
  };
  for (const r of rows) {
    out[r.status] = Number(r.c ?? 0);
    out.total += Number(r.c ?? 0);
  }
  return out;
}
