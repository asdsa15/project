/**
 * 模型抽象层持久化：运行时路由状态（单行 JSON）+ 调用审计表。
 * 所有数据库访问都吞异常，落库失败（旧库未迁移/只读）不影响模型调用本身；
 * 状态热更始终先写内存，再尽力持久化。
 */
import { getDb } from '../../db/index.js';
import { redactSecrets } from './redact.js';
import type { LlmAuditRecord, LlmAttempt, LlmRouteState, LlmStateStore, LlmUsage } from './types.js';

type StateRow = { state_json?: string; updated_at?: string };
type AuditRow = {
  id: number;
  created_at: string;
  owner_id: string | null;
  feature: string;
  prompt_version: string;
  profile_id: string;
  requested_profile: string | null;
  model: string | null;
  stream: number;
  ok: number;
  fallback_used: number;
  shadow: number;
  shadow_of: string | null;
  source: string | null;
  elapsed_ms: number | null;
  prompt_tokens: number | null;
  completion_tokens: number | null;
  total_tokens: number | null;
  degraded_json: string | null;
  attempts_json: string | null;
  error: string | null;
};

function safeParse<T>(raw: string | null | undefined, fallback: T): T {
  if (!raw) return fallback;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return fallback;
  }
}

function mapAuditRow(row: AuditRow): LlmAuditRecord {
  const usage: LlmUsage | null =
    typeof row.total_tokens === 'number'
      ? {
          prompt_tokens: row.prompt_tokens ?? 0,
          completion_tokens: row.completion_tokens ?? 0,
          total_tokens: row.total_tokens,
        }
      : null;
  const record: LlmAuditRecord = {
    id: row.id,
    createdAt: row.created_at,
    ownerId: row.owner_id,
    feature: row.feature,
    promptVersion: row.prompt_version,
    profileId: row.profile_id,
    requestedProfileId: row.requested_profile,
    model: row.model,
    stream: row.stream === 1,
    ok: row.ok === 1,
    fallbackUsed: row.fallback_used === 1,
    shadow: row.shadow === 1,
    shadowOf: row.shadow_of,
    source: row.source,
    elapsedMs: row.elapsed_ms,
    usage,
    degraded: safeParse<string[] | null>(row.degraded_json, null),
    attempts: safeParse<LlmAttempt[] | null>(row.attempts_json, null),
    error: row.error,
  };
  return record;
}

export class DbLlmStateStore implements LlmStateStore {
  load(): LlmRouteState | null {
    try {
      const db = getDb();
      const row = db.prepare(`SELECT state_json FROM llm_runtime_state WHERE id = 1`).get() as StateRow | undefined;
      if (!row?.state_json) return null;
      const parsed = JSON.parse(row.state_json) as unknown;
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
      return parsed as LlmRouteState;
    } catch {
      return null;
    }
  }

  save(state: LlmRouteState): boolean {
    try {
      const db = getDb();
      db.prepare(
        `INSERT INTO llm_runtime_state (id, state_json, updated_at) VALUES (1, ?, ?)
         ON CONFLICT(id) DO UPDATE SET state_json = excluded.state_json, updated_at = excluded.updated_at`,
      ).run(JSON.stringify(state), state.updatedAt);
      return true;
    } catch {
      return false;
    }
  }

  appendAudit(record: LlmAuditRecord): void {
    try {
      const db = getDb();
      const error = record.error ? redactSecrets(record.error).slice(0, 600) : null;
      db.prepare(
        `INSERT INTO llm_call_audit (
           created_at, owner_id, feature, prompt_version, profile_id, requested_profile, model,
           stream, ok, fallback_used, shadow, shadow_of, source, elapsed_ms,
           prompt_tokens, completion_tokens, total_tokens, degraded_json, attempts_json, error
         ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      ).run(
        record.createdAt,
        record.ownerId ?? null,
        record.feature,
        record.promptVersion,
        record.profileId,
        record.requestedProfileId ?? null,
        record.model ?? null,
        record.stream ? 1 : 0,
        record.ok ? 1 : 0,
        record.fallbackUsed ? 1 : 0,
        record.shadow ? 1 : 0,
        record.shadowOf ?? null,
        record.source ?? null,
        record.elapsedMs ?? null,
        record.usage?.prompt_tokens ?? null,
        record.usage?.completion_tokens ?? null,
        record.usage?.total_tokens ?? null,
        record.degraded ? JSON.stringify(record.degraded) : null,
        record.attempts ? JSON.stringify(record.attempts) : null,
        error,
      );
    } catch {
      // 审计落库失败不影响调用；内存缓冲仍保留最近记录
    }
  }

  listAudit(limit: number, feature?: string): LlmAuditRecord[] {
    try {
      const db = getDb();
      const safeLimit = Math.max(1, Math.min(500, Math.floor(limit)));
      const rows = feature
        ? (db
            .prepare(`SELECT * FROM llm_call_audit WHERE feature = ? ORDER BY id DESC LIMIT ?`)
            .all(feature, safeLimit) as AuditRow[])
        : (db.prepare(`SELECT * FROM llm_call_audit ORDER BY id DESC LIMIT ?`).all(safeLimit) as AuditRow[]);
      return rows.map(mapAuditRow);
    } catch {
      return [];
    }
  }
}

/** 内存版 store：测试或 LLM_STATE_PERSIST=0 时使用 */
export class MemoryLlmStateStore implements LlmStateStore {
  state: LlmRouteState | null = null;
  audits: LlmAuditRecord[] = [];
  seq = 0;

  load(): LlmRouteState | null {
    return this.state ? (JSON.parse(JSON.stringify(this.state)) as LlmRouteState) : null;
  }

  save(state: LlmRouteState): boolean {
    this.state = JSON.parse(JSON.stringify(state)) as LlmRouteState;
    return true;
  }

  appendAudit(record: LlmAuditRecord): void {
    this.audits.unshift({ ...record, id: ++this.seq });
    if (this.audits.length > 500) this.audits.length = 500;
  }

  listAudit(limit: number, feature?: string): LlmAuditRecord[] {
    const rows = feature ? this.audits.filter((r) => r.feature === feature) : this.audits;
    return rows.slice(0, Math.max(1, Math.min(500, limit)));
  }
}
