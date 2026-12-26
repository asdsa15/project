/**
 * LifeOS §4.3 轻任务队列（SQLite `ai_jobs`）
 *
 * 设计要点：
 *  - 字段：id, owner_id, job_type, source_ref, source_version, status, attempts, max_attempts,
 *    run_after, lease_until, lease_id, idempotency_key, last_error, created_at, updated_at。
 *  - 避免复制消息正文：仅保存来源引用（source_ref）与版本（source_version）。
 *  - 唯一约束：UNIQUE(owner_id, job_type, idempotency_key)，天然幂等去重。
 *  - 事务内领取（claimNextJob），网络调用在事务外，提交结果前复查租约、权限与版本（completeJob）。
 *  - 2G 服务器约束：后台并发默认 1，前台请求优先（foregroundInFlight > 0 时暂停领取），
 *    整机可用内存或进程 RSS 越界时自动暂停后台任务。
 *  - 超过重试上限进入 failed 列表；手动重跑（retryFailedJob）仍走幂等去重与租约校验。
 */
import type Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { freemem } from 'node:os';
import { nowIso } from '../db/index.js';
import { isAiFeatureEnabled } from './ai-boundary.js';

type Db = Database.Database;

export type AiJobStatus = 'queued' | 'running' | 'done' | 'failed' | 'cancelled';

export type AiJobRow = {
  id: string;
  owner_id: string;
  job_type: string;
  source_ref: string;
  source_version: string;
  status: AiJobStatus;
  attempts: number;
  max_attempts: number;
  run_after: string;
  lease_until: string | null;
  lease_id: string | null;
  idempotency_key: string;
  last_error: string | null;
  created_at: string;
  updated_at: string;
};

export type EnqueueJobInput = {
  ownerId: string;
  jobType: string;
  sourceRef: string;
  sourceVersion?: string;
  idempotencyKey: string;
  runAfter?: string;
  maxAttempts?: number;
};

export type MemoryGuardConfig = {
  /** 进程 RSS 上限（MB），默认 768MB（适应整机 2G 上限） */
  maxRssMb?: number;
  /** 系统最小可用内存（MB），默认 192MB */
  minFreeSystemMb?: number;
  /** 注入测试用内存读数 */
  rssMbOverride?: number;
  freeSystemMbOverride?: number;
};

const readyDbs = new WeakSet<object>();
let foregroundInFlight = 0;

/** 标记前台请求进入/退出，保证后台模型任务让路前台请求 */
export function enterForegroundRequest(): () => void {
  foregroundInFlight += 1;
  let released = false;
  return () => {
    if (released) return;
    released = true;
    foregroundInFlight = Math.max(0, foregroundInFlight - 1);
  };
}

export function getForegroundInFlightCount(): number {
  return foregroundInFlight;
}

/** 幂等建表与索引 */
export function ensureAiJobsTable(db: Db): void {
  if (readyDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS ai_jobs (
      id              TEXT PRIMARY KEY,
      owner_id        TEXT NOT NULL,
      job_type        TEXT NOT NULL,
      source_ref      TEXT NOT NULL,
      source_version  TEXT NOT NULL DEFAULT '1',
      status          TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','done','failed','cancelled')),
      attempts        INTEGER NOT NULL DEFAULT 0,
      max_attempts    INTEGER NOT NULL DEFAULT 3,
      run_after       TEXT NOT NULL,
      lease_until     TEXT,
      lease_id        TEXT,
      idempotency_key TEXT NOT NULL,
      last_error      TEXT,
      created_at      TEXT NOT NULL,
      updated_at      TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS ux_ai_jobs_owner_type_idem
      ON ai_jobs(owner_id, job_type, idempotency_key);
    CREATE INDEX IF NOT EXISTS ix_ai_jobs_poll
      ON ai_jobs(status, run_after, lease_until);
    CREATE INDEX IF NOT EXISTS ix_ai_jobs_owner_status
      ON ai_jobs(owner_id, status, updated_at);
  `);
  readyDbs.add(db);
}

/** 2G 环境内存水位检查：不足时返回 paused=true */
export function checkMemoryGuard(cfg: MemoryGuardConfig = {}): {
  ok: boolean;
  rssMb: number;
  freeSystemMb: number;
  reason?: string;
} {
  const maxRssMb = cfg.maxRssMb ?? Number(process.env.AI_JOBS_MAX_RSS_MB ?? 768);
  const minFreeMb = cfg.minFreeSystemMb ?? Number(process.env.AI_JOBS_MIN_FREE_MB ?? 192);
  const rssMb = cfg.rssMbOverride ?? Math.round((process.memoryUsage().rss / (1024 * 1024)) * 10) / 10;
  const freeSystemMb = cfg.freeSystemMbOverride ?? Math.round((freemem() / (1024 * 1024)) * 10) / 10;
  if (rssMb > maxRssMb) {
    return { ok: false, rssMb, freeSystemMb, reason: `进程内存 ${rssMb}MB 超过上限 ${maxRssMb}MB，暂停后台任务` };
  }
  if (freeSystemMb < minFreeMb) {
    return { ok: false, rssMb, freeSystemMb, reason: `系统可用内存 ${freeSystemMb}MB 低于阈值 ${minFreeMb}MB，暂停后台任务` };
  }
  return { ok: true, rssMb, freeSystemMb };
}

/** 入队（按 owner_id + job_type + idempotency_key 幂等去重） */
export function enqueueAiJob(
  db: Db,
  input: EnqueueJobInput,
  nowMs: number = Date.now(),
): { job: AiJobRow; created: boolean } {
  ensureAiJobsTable(db);
  const now = new Date(nowMs).toISOString();
  const runAfter = input.runAfter ?? now;
  const maxAttempts = Math.max(1, Math.min(10, Math.floor(input.maxAttempts ?? 3)));
  const sourceVersion = String(input.sourceVersion ?? '1');
  const id = randomUUID();

  const existing = db
    .prepare(
      `SELECT * FROM ai_jobs WHERE owner_id = ? AND job_type = ? AND idempotency_key = ?`,
    )
    .get(input.ownerId, input.jobType, input.idempotencyKey) as AiJobRow | undefined;

  if (existing) {
    return { job: existing, created: false };
  }

  db.prepare(
    `INSERT INTO ai_jobs (
      id, owner_id, job_type, source_ref, source_version, status,
      attempts, max_attempts, run_after, lease_until, lease_id,
      idempotency_key, last_error, created_at, updated_at
    ) VALUES (?, ?, ?, ?, ?, 'queued', 0, ?, ?, NULL, NULL, ?, NULL, ?, ?)`,
  ).run(
    id,
    input.ownerId,
    input.jobType,
    input.sourceRef,
    sourceVersion,
    maxAttempts,
    runAfter,
    input.idempotencyKey,
    now,
    now,
  );

  const job = db.prepare(`SELECT * FROM ai_jobs WHERE id = ?`).get(id) as AiJobRow;
  return { job, created: true };
}

/**
 * 事务内领取下一条可执行任务（同时回收租约过期的 running 任务）。
 * 并发上限默认 1；前台请求进行中或内存紧张或开关关闭时返回 null。
 */
export function claimNextAiJob(
  db: Db,
  opts: {
    jobTypes?: string[];
    leaseMs?: number;
    maxConcurrency?: number;
    nowMs?: number;
    memoryGuard?: MemoryGuardConfig;
    ignoreForeground?: boolean;
  } = {},
): AiJobRow | null {
  ensureAiJobsTable(db);
  if (!isAiFeatureEnabled('background_jobs')) return null;
  if (!opts.ignoreForeground && foregroundInFlight > 0) return null;
  const mem = checkMemoryGuard(opts.memoryGuard);
  if (!mem.ok) return null;

  const nowMs = opts.nowMs ?? Date.now();
  const now = new Date(nowMs).toISOString();
  const leaseMs = Math.max(5_000, Math.min(300_000, opts.leaseMs ?? 60_000));
  const leaseUntil = new Date(nowMs + leaseMs).toISOString();
  const maxConcurrency = Math.max(1, Math.min(4, opts.maxConcurrency ?? 1));
  const leaseId = randomUUID();

  return db.transaction((): AiJobRow | null => {
    // 1) 回收已过期租约（崩溃恢复：重试未超限回 queued，超限标 failed）
    db.prepare(
      `UPDATE ai_jobs
         SET status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'queued' END,
             lease_until = NULL,
             lease_id = NULL,
             last_error = COALESCE(last_error, 'lease_expired'),
             updated_at = ?
       WHERE status = 'running' AND lease_until IS NOT NULL AND lease_until <= ?`,
    ).run(now, now);

    // 2) 检查当前活跃并发数
    const running = db
      .prepare(`SELECT COUNT(*) AS c FROM ai_jobs WHERE status = 'running'`)
      .get() as { c: number };
    if (Number(running?.c ?? 0) >= maxConcurrency) return null;

    // 3) 选取最早可执行的 queued 任务
    let sql = `SELECT * FROM ai_jobs WHERE status = 'queued' AND run_after <= ?`;
    const params: unknown[] = [now];
    if (opts.jobTypes && opts.jobTypes.length > 0) {
      sql += ` AND job_type IN (${opts.jobTypes.map(() => '?').join(',')})`;
      params.push(...opts.jobTypes);
    }
    sql += ` ORDER BY run_after ASC, created_at ASC LIMIT 1`;

    const candidate = db.prepare(sql).get(...params) as AiJobRow | undefined;
    if (!candidate) return null;

    const updated = db
      .prepare(
        `UPDATE ai_jobs
            SET status = 'running',
                attempts = attempts + 1,
                lease_until = ?,
                lease_id = ?,
                updated_at = ?
          WHERE id = ? AND status = 'queued'`,
      )
      .run(leaseUntil, leaseId, now, candidate.id);

    if (updated.changes === 0) return null;
    return db.prepare(`SELECT * FROM ai_jobs WHERE id = ?`).get(candidate.id) as AiJobRow;
  })();
}

/**
 * 提交前复查租约、权限与版本（§4.3）：
 * 仅当租约未过期、lease_id 匹配、source_version 未变且 verifyGuard() 返回 true 时才标记 done。
 */
export function commitAiJobResult(
  db: Db,
  jobId: string,
  leaseId: string,
  opts: {
    expectedVersion?: string;
    verifyPermission?: () => boolean;
    onPersist?: () => void;
    nowMs?: number;
  } = {},
): { committed: boolean; reason?: string } {
  ensureAiJobsTable(db);
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();

  return db.transaction((): { committed: boolean; reason?: string } => {
    const row = db.prepare(`SELECT * FROM ai_jobs WHERE id = ?`).get(jobId) as AiJobRow | undefined;
    if (!row) return { committed: false, reason: 'job_not_found' };
    if (row.status !== 'running' || row.lease_id !== leaseId) {
      return { committed: false, reason: 'lease_mismatch' };
    }
    if (row.lease_until && row.lease_until <= now) {
      return { committed: false, reason: 'lease_expired' };
    }
    if (opts.expectedVersion !== undefined && row.source_version !== opts.expectedVersion) {
      db.prepare(
        `UPDATE ai_jobs SET status = 'cancelled', lease_until = NULL, lease_id = NULL, last_error = 'source_version_changed', updated_at = ? WHERE id = ?`,
      ).run(now, jobId);
      return { committed: false, reason: 'source_version_changed' };
    }
    if (opts.verifyPermission && !opts.verifyPermission()) {
      db.prepare(
        `UPDATE ai_jobs SET status = 'cancelled', lease_until = NULL, lease_id = NULL, last_error = 'permission_revoked', updated_at = ? WHERE id = ?`,
      ).run(now, jobId);
      return { committed: false, reason: 'permission_revoked' };
    }

    // 结果持久化与任务完成在同一事务内，确保只在结果落库后推进状态
    opts.onPersist?.();
    db.prepare(
      `UPDATE ai_jobs SET status = 'done', lease_until = NULL, lease_id = NULL, last_error = NULL, updated_at = ? WHERE id = ?`,
    ).run(now, jobId);
    return { committed: true };
  })();
}

/** 标记任务失败：未达 max_attempts 则指数退避重排 queued，否则进入 failed 死信列表 */
export function failAiJob(
  db: Db,
  jobId: string,
  leaseId: string,
  errorMessage: string,
  nowMs: number = Date.now(),
): { status: AiJobStatus; retryAt: string | null } {
  ensureAiJobsTable(db);
  const now = new Date(nowMs).toISOString();
  const safeErr = String(errorMessage ?? 'unknown_error').slice(0, 300);

  return db.transaction(() => {
    const row = db.prepare(`SELECT * FROM ai_jobs WHERE id = ? AND lease_id = ?`).get(jobId, leaseId) as
      | AiJobRow
      | undefined;
    if (!row) return { status: 'cancelled' as AiJobStatus, retryAt: null };
    if (row.attempts >= row.max_attempts) {
      db.prepare(
        `UPDATE ai_jobs SET status = 'failed', lease_until = NULL, lease_id = NULL, last_error = ?, updated_at = ? WHERE id = ?`,
      ).run(safeErr, now, jobId);
      return { status: 'failed' as AiJobStatus, retryAt: null };
    }
    const backoffMs = Math.min(30 * 60_000, 60_000 * Math.pow(2, Math.max(0, row.attempts - 1)));
    const retryAt = new Date(nowMs + backoffMs).toISOString();
    db.prepare(
      `UPDATE ai_jobs SET status = 'queued', run_after = ?, lease_until = NULL, lease_id = NULL, last_error = ?, updated_at = ? WHERE id = ?`,
    ).run(retryAt, safeErr, now, jobId);
    return { status: 'queued' as AiJobStatus, retryAt };
  })();
}

/** 关闭功能/撤权时取消该成员排队或运行中的任务（§2.2.4 / §6.2） */
export function cancelOwnerJobs(
  db: Db,
  ownerId: string,
  opts: { jobType?: string; sourceRef?: string; reason?: string; nowMs?: number } = {},
): number {
  ensureAiJobsTable(db);
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();
  let sql = `UPDATE ai_jobs SET status = 'cancelled', lease_until = NULL, lease_id = NULL, last_error = ?, updated_at = ?
             WHERE owner_id = ? AND status IN ('queued','running')`;
  const params: unknown[] = [opts.reason ?? 'cancelled_by_policy', now, ownerId];
  if (opts.jobType) {
    sql += ` AND job_type = ?`;
    params.push(opts.jobType);
  }
  if (opts.sourceRef) {
    sql += ` AND source_ref = ?`;
    params.push(opts.sourceRef);
  }
  return db.prepare(sql).run(...params).changes;
}

/** 列出失败任务（供管理/诊断查看） */
export function listFailedAiJobs(db: Db, ownerId?: string, limit = 50): AiJobRow[] {
  ensureAiJobsTable(db);
  if (ownerId) {
    return db
      .prepare(`SELECT * FROM ai_jobs WHERE owner_id = ? AND status = 'failed' ORDER BY updated_at DESC LIMIT ?`)
      .all(ownerId, limit) as AiJobRow[];
  }
  return db
    .prepare(`SELECT * FROM ai_jobs WHERE status = 'failed' ORDER BY updated_at DESC LIMIT ?`)
    .all(limit) as AiJobRow[];
}

/** 手动重跑失败任务（保留同一幂等键，重置状态为 queued，不会产生重复任务行） */
export function retryFailedAiJob(
  db: Db,
  jobId: string,
  ownerId: string,
  nowMs: number = Date.now(),
): boolean {
  ensureAiJobsTable(db);
  const now = new Date(nowMs).toISOString();
  const res = db
    .prepare(
      `UPDATE ai_jobs
          SET status = 'queued',
              attempts = 0,
              run_after = ?,
              lease_until = NULL,
              lease_id = NULL,
              last_error = NULL,
              updated_at = ?
        WHERE id = ? AND owner_id = ? AND status = 'failed'`,
    )
    .run(now, now, jobId, ownerId);
  return res.changes > 0;
}

export function getAiJobsStats(db: Db): {
  queued: number;
  running: number;
  done: number;
  failed: number;
  cancelled: number;
  rssMb: number;
  freeSystemMb: number;
  foregroundInFlight: number;
} {
  ensureAiJobsTable(db);
  const rows = db
    .prepare(`SELECT status, COUNT(*) AS c FROM ai_jobs GROUP BY status`)
    .all() as Array<{ status: AiJobStatus; c: number }>;
  const counts: Record<AiJobStatus, number> = { queued: 0, running: 0, done: 0, failed: 0, cancelled: 0 };
  for (const r of rows) counts[r.status] = Number(r.c ?? 0);
  const mem = checkMemoryGuard();
  return {
    ...counts,
    rssMb: mem.rssMb,
    freeSystemMb: mem.freeSystemMb,
    foregroundInFlight,
  };
}
