/**
 * §13.5 每周维护报告（确定性统计 + 可选 AI 假设）
 *
 * 口径：
 *  - 先由 buildWeeklyStats 生成确定性统计：异常次数、最慢样本、积压、容量、费用（token 用量）、重复反馈、意见分类与样本充足度；
 *  - AI（如已配置且未暂停）只接收脱敏统计与成员主动提交的意见文本，输出「原因假设 / 证据 / 最小验证 / 已有功能 / 下周建议」；
 *  - AI 未配置、调用失败、超时或样本不足时回退确定性统计并写明原因（ai_error），不编造原因；
 *  - 报告落库（maintenance_reports），支持人工审阅（draft/reviewed）与暂停 AI 分析（maintenance_settings）；
 *  - 报告绝不包含成员交易、聊天正文、位置明细或任何密钥，也不会自动修改排期/配置。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { metrics } from './metrics.js';
import { scrubText } from './redact.js';
import { getBackupStatus } from './backup.js';
import {
  buildAdminDiagnostics,
  buildMetricsDiagnostics,
  collectPaymentStats,
  collectStorageStats,
  collectAiStats,
} from './admin-diagnostics.js';
import { logAdminAudit } from './audit.js';
import { extractJsonObject, isLlmConfigured, chatCompletion } from './llm.js';

export const WEEKLY_FEEDBACK_MIN_SAMPLES = 3;
export const WEEKLY_REQUEST_MIN_SAMPLES = 1;
export const WEEKLY_AI_TIMEOUT_MS = 15_000;

const BEIJING_OFFSET_MS = 8 * 3_600_000;

function beijingDateString(ms: number): string {
  return new Date(ms + BEIJING_OFFSET_MS).toISOString().slice(0, 10);
}

/** 归一 week_start：显式 YYYY-MM-DD 必须合法；缺省取北京时间当前周的周一。 */
export function normalizeWeekStart(raw?: string | null, nowMs: number = Date.now()): string {
  if (raw !== undefined && raw !== null && String(raw).trim() !== '') {
    const s = String(raw).trim();
    const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
    if (!m) throw new Error('week_start 必须是 YYYY-MM-DD');
    const ms = Date.parse(`${s}T00:00:00+08:00`);
    if (!Number.isFinite(ms) || beijingDateString(ms) !== s) throw new Error('week_start 不是合法日期');
    return s;
  }
  const shifted = new Date(nowMs + BEIJING_OFFSET_MS);
  const dow = shifted.getUTCDay(); // 0=周日
  const daysSinceMonday = (dow + 6) % 7;
  const mondayMs = Date.UTC(shifted.getUTCFullYear(), shifted.getUTCMonth(), shifted.getUTCDate() - daysSinceMonday) - BEIJING_OFFSET_MS;
  return beijingDateString(mondayMs);
}

export function weekWindow(weekStart: string): { window_start: string; window_end: string; week_end: string } {
  const startMs = Date.parse(`${weekStart}T00:00:00+08:00`);
  if (!Number.isFinite(startMs)) throw new Error('week_start 不是合法日期');
  const endMs = startMs + 7 * 24 * 3_600_000;
  return {
    window_start: new Date(startMs).toISOString(),
    window_end: new Date(endMs).toISOString(),
    week_end: beijingDateString(endMs - 1000),
  };
}

export function sanitizeFeedbackSample(text: unknown, maxLength = 120): string {
  const scrubbed = scrubText(typeof text === 'string' ? text : String(text ?? ''), maxLength).replace(/\s+/g, ' ').trim();
  return scrubbed;
}

type FeedbackRow = {
  id: string;
  owner_id: string;
  category: string;
  text: string;
  page: string | null;
  action: string | null;
  app_version: string | null;
  status: string;
  created_at: string;
};

export type WeeklyStats = {
  week_start: string;
  week_end: string;
  window_start: string;
  window_end: string;
  generated_at: string;
  privacy: string;
  anomalies: {
    http_5xx_process: number;
    audit_failures_week: number;
    audit_failures_samples: Array<{ action: string; module: string; result: string; summary: string | null; created_at: string }>;
    payment_pending_needs_amount: number;
    backup_last_status: 'ok' | 'error' | null;
    backup_error_count: number | null;
    count: number;
    note: string;
  };
  slowest: Array<{ route: string; method: string; p95_ms_approx: number | null; avg_ms: number | null; requests: number; errors_5xx: number }>;
  backlog: {
    payment_pending: number;
    payment_pending_needs_amount: number;
    feedback_open: number;
    feedback_triaged: number;
    backup_last_failed: boolean;
    backup_overdue: boolean | null;
  };
  capacity: {
    db_size_bytes: number;
    uploads_size_bytes: number;
    disk_free_bytes: number | null;
    disk_total_bytes: number | null;
    disk_used_pct: number | null;
    backup_count: number;
    backup_effective_keep: number | null;
    backup_last_at: string | null;
    backup_next_run_at: string | null;
    backup_timezone: string | null;
  };
  costs: {
    ai_tokens_week: number | null;
    ai_calls_week: number | null;
    ai_tokens_7d: number | null;
    llm_calls_week: number | null;
    llm_failures_week: number | null;
    llm_fallbacks_week: number | null;
    cost: null;
    note: string;
  } | null;
  feedback: {
    total_week: number;
    by_category_week: Record<string, number>;
    status_open_all: Record<string, number>;
    items_week: Array<{ category: string; text: string; status: string; created_at: string }>;
    repeated: Array<{ category: string; text_sample: string; count: number }>;
  };
  sample: {
    sufficient: boolean;
    sample_note: string;
    feedback_week_count: number;
    feedback_threshold: number;
    request_samples: number;
    request_threshold: number;
  };
};

function tableExists(db: Database.Database, name: string): boolean {
  try {
    return Boolean(db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name));
  } catch {
    return false;
  }
}

/**
 * 确定性每周统计（纯 DB 读取 + 进程指标快照）。
 * 不读取 transactions / family_messages / 位置等私密表；只读聚合表、意见箱与审计。
 */
export function buildWeeklyStats(
  db: Database.Database,
  opts: { weekStart?: string | null; nowMs?: number } = {},
): WeeklyStats {
  const nowMs = opts.nowMs ?? Date.now();
  const weekStart = normalizeWeekStart(opts.weekStart ?? null, nowMs);
  const { window_start, window_end, week_end } = weekWindow(weekStart);

  // 1) 指标快照（进程窗口）
  const metricsDiag = buildMetricsDiagnostics(metrics.snapshot());

  // 2) 本周审计失败（error / failed / denied）
  let auditFailuresWeek = 0;
  let auditFailureSamples: WeeklyStats['anomalies']['audit_failures_samples'] = [];
  if (tableExists(db, 'admin_audit_log')) {
    const rows = db
      .prepare(
        `SELECT action, module, result, summary, created_at FROM admin_audit_log
          WHERE created_at >= ? AND created_at < ? AND result IN ('error','failed','denied','blocked')
       ORDER BY created_at DESC LIMIT 5`,
      )
      .all(window_start, window_end) as Array<{ action: string; module: string; result: string; summary: string | null; created_at: string }>;
    auditFailureSamples = rows.map((r) => ({
      action: r.action,
      module: r.module,
      result: r.result,
      summary: r.summary ? sanitizeFeedbackSample(r.summary, 160) : null,
      created_at: r.created_at,
    }));
    auditFailuresWeek = (
      db
        .prepare(
          `SELECT COUNT(*) AS c FROM admin_audit_log
            WHERE created_at >= ? AND created_at < ? AND result IN ('error','failed','denied','blocked')`,
        )
        .get(window_start, window_end) as { c: number }
    ).c;
  }

  // 3) 支付/备份/容量
  const payments = collectPaymentStats(db);
  const storage = collectStorageStats();
  let backup: ReturnType<typeof getBackupStatus> | null = null;
  try {
    backup = getBackupStatus({}, { verifyLatest: false, now: new Date(nowMs) });
  } catch {
    backup = null;
  }
  const lastBackupAt = backup?.last_attempt?.success_at ?? backup?.last_backup?.created_at ?? null;
  let backupOverdue: boolean | null = null;
  if (lastBackupAt) {
    const t = Date.parse(lastBackupAt);
    if (Number.isFinite(t)) backupOverdue = nowMs - t > 30 * 3_600_000;
  }
  const backupLastFailed = backup?.last_attempt?.status === 'error';

  // 4) 意见箱（仅本周新建 + 全量重复文本；已软删不计）
  const feedbackWeekRows: FeedbackRow[] = tableExists(db, 'family_feedback')
    ? (db
        .prepare(
          `SELECT id, owner_id, category, text, page, action, app_version, status, created_at
             FROM family_feedback
            WHERE deleted_at IS NULL AND created_at >= ? AND created_at < ?
         ORDER BY created_at DESC LIMIT 200`,
        )
        .all(window_start, window_end) as FeedbackRow[])
    : [];
  const byCategoryWeek: Record<string, number> = {};
  for (const row of feedbackWeekRows) byCategoryWeek[row.category] = (byCategoryWeek[row.category] ?? 0) + 1;

  const statusOpenAll: Record<string, number> = {};
  const repeated: WeeklyStats['feedback']['repeated'] = [];
  if (tableExists(db, 'family_feedback')) {
    const statusRows = db
      .prepare(`SELECT status, COUNT(*) AS c FROM family_feedback WHERE deleted_at IS NULL GROUP BY status`)
      .all() as Array<{ status: string; c: number }>;
    for (const r of statusRows) statusOpenAll[r.status] = Number(r.c) || 0;
    const dupRows = db
      .prepare(
        `SELECT category, lower(trim(text)) AS norm, COUNT(*) AS c, MIN(text) AS sample
           FROM family_feedback WHERE deleted_at IS NULL
       GROUP BY category, lower(trim(text))
         HAVING COUNT(*) >= 2
       ORDER BY c DESC LIMIT 10`,
      )
      .all() as Array<{ category: string; c: number; sample: string }>;
    for (const d of dupRows) {
      repeated.push({
        category: d.category,
        text_sample: sanitizeFeedbackSample(d.sample, 100),
        count: Number(d.c) || 0,
      });
    }
  }

  const itemsWeek = feedbackWeekRows.slice(0, 50).map((r) => ({
    category: r.category,
    text: sanitizeFeedbackSample(r.text, 200),
    status: r.status,
    created_at: r.created_at,
  }));

  // 5) 费用（token 用量，仅聚合）
  let costs: WeeklyStats['costs'] = null;
  const hasModelUsage = tableExists(db, 'model_usage');
  const hasLlmAudit = tableExists(db, 'llm_call_audit');
  if (hasModelUsage || hasLlmAudit) {
    const aiStats = collectAiStats(db, nowMs);
    costs = {
      ai_tokens_week: null,
      ai_calls_week: null,
      ai_tokens_7d: aiStats?.tokens_7d ?? null,
      llm_calls_week: null,
      llm_failures_week: null,
      llm_fallbacks_week: null,
      cost: null,
      note: '仅统计 token 用量与调用次数；未配置模型单价，不做金额估算',
    };
    if (hasModelUsage) {
      const row = db
        .prepare(`SELECT COUNT(*) AS calls, COALESCE(SUM(total), 0) AS tokens FROM model_usage WHERE created_at >= ? AND created_at < ?`)
        .get(window_start, window_end) as { calls: number; tokens: number };
      costs.ai_calls_week = Number(row.calls) || 0;
      costs.ai_tokens_week = Number(row.tokens) || 0;
    }
    if (hasLlmAudit) {
      const row = db
        .prepare(
          `SELECT COUNT(*) AS calls,
                  COALESCE(SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END), 0) AS failures,
                  COALESCE(SUM(CASE WHEN fallback_used = 1 THEN 1 ELSE 0 END), 0) AS fallbacks
             FROM llm_call_audit WHERE created_at >= ? AND created_at < ?`,
        )
        .get(window_start, window_end) as { calls: number; failures: number; fallbacks: number };
      costs.llm_calls_week = Number(row.calls) || 0;
      costs.llm_failures_week = Number(row.failures) || 0;
      costs.llm_fallbacks_week = Number(row.fallbacks) || 0;
    }
  }

  // 6) 样本充足度
  const feedbackWeekCount = feedbackWeekRows.length;
  const requestSamples = metricsDiag.requests_total;
  const sufficient = feedbackWeekCount >= WEEKLY_FEEDBACK_MIN_SAMPLES && requestSamples >= WEEKLY_REQUEST_MIN_SAMPLES;
  const missingParts: string[] = [];
  if (feedbackWeekCount < WEEKLY_FEEDBACK_MIN_SAMPLES) {
    missingParts.push(`本周主动反馈 ${feedbackWeekCount} 条（阈值 ${WEEKLY_FEEDBACK_MIN_SAMPLES}）`);
  }
  if (requestSamples < WEEKLY_REQUEST_MIN_SAMPLES) {
    missingParts.push(`进程内请求样本 ${requestSamples} 条（阈值 ${WEEKLY_REQUEST_MIN_SAMPLES}，重启后清零）`);
  }
  const sampleNote = sufficient
    ? `样本充足：本周主动反馈 ${feedbackWeekCount} 条（阈值 ${WEEKLY_FEEDBACK_MIN_SAMPLES}），进程内请求样本 ${requestSamples} 条（阈值 ${WEEKLY_REQUEST_MIN_SAMPLES}）`
    : `样本不足：${missingParts.join('；')}。结论仅作参考，不据此推断原因或调整排期`;

  const auditFailures = auditFailuresWeek;
  const anomalies = {
    http_5xx_process: metricsDiag.errors_5xx_total,
    audit_failures_week: auditFailures,
    audit_failures_samples: auditFailureSamples,
    payment_pending_needs_amount: payments?.pending_needs_amount ?? 0,
    backup_last_status: backup?.last_attempt?.status ?? null,
    backup_error_count: backup?.last_attempt?.error_count ?? null,
    count: metricsDiag.errors_5xx_total + auditFailures,
    note: 'count = 进程内 HTTP 5xx 次数 + 本周审计失败（error/failed/denied/blocked）次数；进程指标重启后清零',
  };

  return {
    week_start: weekStart,
    week_end,
    window_start,
    window_end,
    generated_at: new Date(nowMs).toISOString(),
    privacy: '仅聚合统计与成员主动提交的意见文本；不含交易、聊天正文、位置明细或任何密钥',
    anomalies,
    slowest: metricsDiag.slowest.slice(0, 5),
    backlog: {
      payment_pending: payments?.pending ?? 0,
      payment_pending_needs_amount: payments?.pending_needs_amount ?? 0,
      feedback_open: statusOpenAll['open'] ?? 0,
      feedback_triaged: statusOpenAll['triaged'] ?? 0,
      backup_last_failed: backupLastFailed,
      backup_overdue: backupOverdue,
    },
    capacity: {
      db_size_bytes: storage.db_size_bytes,
      uploads_size_bytes: storage.uploads_size_bytes,
      disk_free_bytes: storage.disk_free_bytes,
      disk_total_bytes: storage.disk_total_bytes,
      disk_used_pct: storage.disk_used_pct,
      backup_count: backup?.count ?? 0,
      backup_effective_keep: backup?.effective_keep ?? null,
      backup_last_at: lastBackupAt,
      backup_next_run_at: backup?.next_run_at ?? null,
      backup_timezone: backup?.timezone ?? null,
    },
    costs,
    feedback: {
      total_week: feedbackWeekCount,
      by_category_week: byCategoryWeek,
      status_open_all: statusOpenAll,
      items_week: itemsWeek,
      repeated,
    },
    sample: {
      sufficient,
      sample_note: sampleNote,
      feedback_week_count: feedbackWeekCount,
      feedback_threshold: WEEKLY_FEEDBACK_MIN_SAMPLES,
      request_samples: requestSamples,
      request_threshold: WEEKLY_REQUEST_MIN_SAMPLES,
    },
  };
}

// ---------------------------------------------------------------------------
// AI 总结（可选；仅脱敏统计 + 主动反馈文本）
// ---------------------------------------------------------------------------

export type WeeklyAiSummary = {
  causes: string[];
  evidence: string[];
  minimal_validation: string[];
  existing_features: string[];
  next_week_suggestions: string[];
  confidence: 'low' | 'medium' | 'high';
  sample_note: string;
  model_used: string | null;
  source: 'llm';
};

function cleanStringList(value: unknown, maxItems = 6, maxLength = 300): string[] {
  if (!Array.isArray(value)) return [];
  return value
    .filter((v): v is string => typeof v === 'string' && v.trim().length > 0)
    .slice(0, maxItems)
    .map((v) => scrubText(v.replace(/\s+/g, ' ').trim(), maxLength));
}

export function sanitizeWeeklyAiSummary(raw: unknown, modelUsed: string | null): WeeklyAiSummary | null {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const o = raw as Record<string, unknown>;
  const confidenceRaw = typeof o['confidence'] === 'string' ? o['confidence'].toLowerCase() : '';
  const confidence: WeeklyAiSummary['confidence'] =
    confidenceRaw === 'high' ? 'high' : confidenceRaw === 'medium' ? 'medium' : 'low';
  const summary: WeeklyAiSummary = {
    causes: cleanStringList(o['causes']),
    evidence: cleanStringList(o['evidence']),
    minimal_validation: cleanStringList(o['minimal_validation']),
    existing_features: cleanStringList(o['existing_features']),
    next_week_suggestions: cleanStringList(o['next_week_suggestions']),
    confidence,
    sample_note: sanitizeFeedbackSample(typeof o['sample_note'] === 'string' ? o['sample_note'] : '', 200),
    model_used: modelUsed,
    source: 'llm',
  };
  const hasAny = summary.causes.length + summary.evidence.length + summary.minimal_validation.length + summary.next_week_suggestions.length > 0;
  return hasAny ? summary : null;
}

async function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<T>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error('AI 总结超时')), ms);
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}

export async function summarizeWeeklyWithAi(stats: WeeklyStats): Promise<WeeklyAiSummary | null> {
  const system = [
    '你是 LifeOS 家庭应用的单人维护助理。只能使用用户给出的脱敏统计与成员主动反馈文本；不得编造数据或猜测原因。',
    '若样本不足（sample.sufficient=false），必须在 sample_note 中明确写"样本不足"，且 causes/next_week_suggestions 留空或只给验证建议。',
    '禁止输出任何密钥、令牌、成员交易/聊天/位置明细。只输出一个 JSON 对象，字段：',
    'causes: string[]（原因假设，每条必须写明依据）, evidence: string[]（来自统计的证据）, minimal_validation: string[]（最小验证）, existing_features: string[]（已有功能可复用）, next_week_suggestions: string[]（下周建议）, confidence: "low"|"medium"|"high", sample_note: string。',
  ].join('\n');
  const payload = {
    week_start: stats.week_start,
    week_end: stats.week_end,
    sample: stats.sample,
    anomalies: stats.anomalies,
    slowest: stats.slowest,
    backlog: stats.backlog,
    capacity: stats.capacity,
    costs: stats.costs,
    feedback: stats.feedback,
  };
  const res = await withTimeout(
    chatCompletion(
      [
        { role: 'system', content: system },
        { role: 'user', content: JSON.stringify(payload) },
      ],
      { feature: 'weekly', temperature: 0.2, maxTokens: 900 },
    ),
    WEEKLY_AI_TIMEOUT_MS,
  );
  let parsed: unknown;
  try {
    parsed = extractJsonObject<Record<string, unknown>>(res.content);
  } catch {
    throw new Error('AI 输出不是有效 JSON');
  }
  const summary = sanitizeWeeklyAiSummary(parsed, res.model ?? null);
  if (!summary) throw new Error('AI 输出缺少可用字段');
  return summary;
}

// ---------------------------------------------------------------------------
// 设置 / 报告持久化
// ---------------------------------------------------------------------------

export type MaintenanceSettings = { paused: boolean; updated_by: string | null; updated_at: string | null };

export function getMaintenanceSettings(db: Database.Database): MaintenanceSettings {
  try {
    const row = db.prepare(`SELECT paused, updated_by, updated_at FROM maintenance_settings WHERE id = 1`).get() as
      | { paused: number; updated_by: string | null; updated_at: string }
      | undefined;
    if (row) return { paused: Number(row.paused) === 1, updated_by: row.updated_by, updated_at: row.updated_at };
  } catch {
    /* 表缺失按默认 */
  }
  return { paused: false, updated_by: null, updated_at: null };
}

export function setMaintenancePaused(
  db: Database.Database,
  paused: boolean,
  updatedBy: string,
  nowMs: number = Date.now(),
): MaintenanceSettings {
  const ts = new Date(nowMs).toISOString();
  db.prepare(
    `INSERT INTO maintenance_settings (id, paused, updated_by, updated_at) VALUES (1, ?, ?, ?)
     ON CONFLICT(id) DO UPDATE SET paused = excluded.paused, updated_by = excluded.updated_by, updated_at = excluded.updated_at`,
  ).run(paused ? 1 : 0, updatedBy, ts);
  return getMaintenanceSettings(db);
}

export type MaintenanceReportRow = {
  id: string;
  week_start: string;
  generated_at: string;
  generated_by: string | null;
  stats_json: string;
  ai_json: string | null;
  status: 'draft' | 'reviewed' | 'paused';
  ai_used: number;
  ai_error: string | null;
  notes: string | null;
};

export type WeeklyReportView = {
  id: string;
  week_start: string;
  week_end: string;
  generated_at: string;
  generated_by: string | null;
  status: 'draft' | 'reviewed' | 'paused';
  ai_used: boolean;
  ai_error: string | null;
  notes: string | null;
  stats: WeeklyStats;
  ai: WeeklyAiSummary | null;
};

export function presentMaintenanceReport(row: MaintenanceReportRow): WeeklyReportView {
  let stats = {} as WeeklyStats;
  try {
    stats = JSON.parse(row.stats_json) as WeeklyStats;
  } catch {
    stats = {} as WeeklyStats;
  }
  let ai: WeeklyAiSummary | null = null;
  if (row.ai_json) {
    try {
      ai = JSON.parse(row.ai_json) as WeeklyAiSummary;
    } catch {
      ai = null;
    }
  }
  return {
    id: row.id,
    week_start: row.week_start,
    week_end: stats.week_end ?? row.week_start,
    generated_at: row.generated_at,
    generated_by: row.generated_by,
    status: row.status,
    ai_used: Number(row.ai_used) === 1,
    ai_error: row.ai_error,
    notes: row.notes,
    stats,
    ai,
  };
}

export function getMaintenanceReport(db: Database.Database, id: string): MaintenanceReportRow | undefined {
  return db.prepare(`SELECT * FROM maintenance_reports WHERE id = ?`).get(id) as MaintenanceReportRow | undefined;
}

export function listMaintenanceReports(db: Database.Database, opts: { limit?: number; weekStart?: string | null } = {}): MaintenanceReportRow[] {
  const limit = Math.max(1, Math.min(100, Math.floor(opts.limit ?? 10)));
  if (opts.weekStart) {
    return db
      .prepare(`SELECT * FROM maintenance_reports WHERE week_start = ? ORDER BY generated_at DESC, id DESC LIMIT ?`)
      .all(opts.weekStart, limit) as MaintenanceReportRow[];
  }
  return db
    .prepare(`SELECT * FROM maintenance_reports ORDER BY generated_at DESC, id DESC LIMIT ?`)
    .all(limit) as MaintenanceReportRow[];
}

export function reviewMaintenanceReport(
  db: Database.Database,
  id: string,
  patch: { status?: unknown; notes?: unknown },
): MaintenanceReportRow {
  const row = getMaintenanceReport(db, id);
  if (!row) throw new Error('报告不存在');
  let status = row.status;
  if (patch.status !== undefined) {
    if (patch.status !== 'reviewed' && patch.status !== 'draft') {
      throw new Error('status 只能是 reviewed 或 draft');
    }
    status = patch.status;
  }
  let notes = row.notes;
  if (patch.notes !== undefined) {
    if (patch.notes === null) notes = null;
    else if (typeof patch.notes === 'string') notes = scrubText(patch.notes.trim(), 1000);
    else throw new Error('notes 必须是字符串或 null');
  }
  db.prepare(`UPDATE maintenance_reports SET status = ?, notes = ? WHERE id = ?`).run(status, notes, id);
  return getMaintenanceReport(db, id)!;
}

export type GenerateWeeklyOptions = {
  weekStart?: string | null;
  useAi?: boolean;
  generatedBy: string;
  elevationId?: string | null;
  nowMs?: number;
  /** 调用方已知的额外停用原因（例如功能实验 weekly_ai 未开放）；非空时跳过 AI 并记入 ai_error */
  skipAiReason?: string | null;
};

export type GenerateWeeklyResult = {
  report: WeeklyReportView;
  paused: boolean;
  ai_skipped_reason: string | null;
};

/**
 * 生成并落库一份每周维护报告（HTTP 路由与 CLI 共用）。
 * - useAi=false：只做确定性统计；
 * - useAi=true 且未暂停且样本充足且 LLM 已配置：调用 LLM 生成假设，失败回退确定性；
 * - 否则回退确定性并在 ai_error 写明原因；
 * - 同时写入 admin_audit_log（action=weekly.run）。
 */
export async function generateWeeklyReport(db: Database.Database, opts: GenerateWeeklyOptions): Promise<GenerateWeeklyResult> {
  const nowMs = opts.nowMs ?? Date.now();
  const weekStart = normalizeWeekStart(opts.weekStart ?? null, nowMs);
  const stats = buildWeeklyStats(db, { weekStart, nowMs });
  const settings = getMaintenanceSettings(db);
  const useAi = opts.useAi === true;

  let ai: WeeklyAiSummary | null = null;
  let aiUsed = false;
  let aiError: string | null = null;
  let aiSkippedReason: string | null = null;

  if (useAi) {
    if (opts.skipAiReason) {
      aiError = opts.skipAiReason;
      aiSkippedReason = 'feature_disabled';
    } else if (settings.paused) {
      aiError = '每周维护报告已暂停 AI 分析，仅输出确定性统计';
      aiSkippedReason = 'paused';
    } else if (!stats.sample.sufficient) {
      aiError = `样本不足，已跳过 AI 分析（${stats.sample.sample_note}）`;
      aiSkippedReason = 'insufficient_sample';
    } else if (!isLlmConfigured('weekly')) {
      aiError = 'LLM 未配置，已回退确定性统计';
      aiSkippedReason = 'llm_not_configured';
    } else {
      try {
        ai = await summarizeWeeklyWithAi(stats);
        if (ai) {
          aiUsed = true;
          aiSkippedReason = null;
        } else {
          aiError = 'AI 输出缺少可用字段，已回退确定性统计';
          aiSkippedReason = 'ai_invalid_output';
        }
      } catch (err) {
        const msg = scrubText(err instanceof Error ? err.message : String(err), 200);
        aiError = `AI 分析失败，已回退确定性统计：${msg}`;
        aiSkippedReason = 'ai_failed';
      }
    }
  }

  const id = randomUUID();
  const ts = new Date(nowMs).toISOString();
  db.prepare(
    `INSERT INTO maintenance_reports (id, week_start, generated_at, generated_by, stats_json, ai_json, status, ai_used, ai_error, notes)
     VALUES (?, ?, ?, ?, ?, ?, 'draft', ?, ?, NULL)`,
  ).run(
    id,
    weekStart,
    ts,
    opts.generatedBy,
    JSON.stringify(stats),
    ai ? JSON.stringify(ai) : null,
    aiUsed ? 1 : 0,
    aiError,
  );
  const row = getMaintenanceReport(db, id)!;
  logAdminAudit(db, {
    memberId: opts.generatedBy,
    elevationId: opts.elevationId ?? null,
    action: 'weekly.run',
    module: 'weekly',
    purpose: useAi ? 'weekly' : null,
    targetScope: `weekly:${weekStart}`,
    summary: `生成 ${weekStart} 周报（${id}）：AI ${aiUsed ? '已使用' : '未使用'}${aiError ? `（${aiError}）` : ''}；样本${stats.sample.sufficient ? '充足' : '不足'}`,
    changeSummary: `report_id=${id} status=draft`,
    result: 'ok',
    aiBasis: aiUsed ? `feature=weekly; sample=${stats.sample.sample_note}` : aiError,
    todo: stats.sample.sufficient ? '人工审阅并决定是否跟进下周建议（不自动改变排期）' : '样本不足：继续收集家庭反馈后再评估',
    createdAt: ts,
  });
  return { report: presentMaintenanceReport(row), paused: settings.paused, ai_skipped_reason: aiSkippedReason };
}

function fmtBytes(n: number | null | undefined): string {
  if (n === null || n === undefined) return '未知';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  if (n < 1024 * 1024 * 1024) return `${(n / 1024 / 1024).toFixed(1)} MB`;
  return `${(n / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

/** 将报告渲染为脱敏 Markdown（人工审阅 / 导出 / CLI 共用）。 */
export function renderWeeklyReportMarkdown(report: WeeklyReportView): string {
  const s = report.stats;
  const lines: string[] = [];
  lines.push(`# LifeOS 每周维护报告 · ${report.week_start} ~ ${report.week_end}`);
  lines.push('');
  lines.push(`- 报告 ID：${report.id}`);
  lines.push(`- 生成时间：${report.generated_at}`);
  lines.push(`- 生成者：${report.generated_by ?? '未知'}`);
  lines.push(`- 状态：${report.status}${report.status === 'reviewed' ? '（已人工审阅）' : '（草稿，待人工审阅）'}`);
  lines.push(`- AI 分析：${report.ai_used ? '已使用（仅基于脱敏统计与主动反馈）' : `未使用${report.ai_error ? `（${report.ai_error}）` : ''}`}`);
  lines.push(`- 私有边界：${s.privacy ?? '仅聚合统计与成员主动反馈'}`);
  lines.push('- 说明：本报告不自动改变排期、提醒或任何配置；AI 仅提供假设与建议，需人工审阅。');
  lines.push('');

  if (s.sample && !s.sample.sufficient) {
    lines.push('> **样本不足提示**：' + s.sample.sample_note);
    lines.push('');
  }

  lines.push('## 1. 样本充足度');
  lines.push('');
  lines.push(`- 是否充足：${s.sample?.sufficient ? '是' : '否'}`);
  lines.push(`- 说明：${s.sample?.sample_note ?? '未知'}`);
  lines.push('');

  lines.push('## 2. 异常次数');
  lines.push('');
  lines.push(`- 合计：${s.anomalies?.count ?? 0}`);
  lines.push(`- 进程内 HTTP 5xx：${s.anomalies?.http_5xx_process ?? 0}`);
  lines.push(`- 本周审计失败（error/failed/denied）：${s.anomalies?.audit_failures_week ?? 0}`);
  lines.push(`- 待补金额支付事件：${s.anomalies?.payment_pending_needs_amount ?? 0}`);
  lines.push(`- 最近备份尝试状态：${s.anomalies?.backup_last_status ?? '无记录'}（历史失败次数：${s.anomalies?.backup_error_count ?? '未知'}）`);
  if ((s.anomalies?.audit_failures_samples ?? []).length > 0) {
    lines.push('- 审计失败样本（脱敏）：');
    for (const a of s.anomalies.audit_failures_samples) {
      lines.push(`  - ${a.created_at} [${a.module}/${a.action}] ${a.result}：${a.summary ?? '—'}`);
    }
  }
  lines.push('');

  lines.push('## 3. 最慢样本（进程内窗口，p95 为直方图近似）');
  lines.push('');
  if ((s.slowest ?? []).length === 0) {
    lines.push('- 证据不足：当前进程窗口内无接口耗时样本');
  } else {
    for (const r of s.slowest) {
      lines.push(`- ${r.method} ${r.route}：p95≈${r.p95_ms_approx ?? '—'}ms，平均 ${r.avg_ms ?? '—'}ms，请求 ${r.requests}，5xx ${r.errors_5xx}`);
    }
  }
  lines.push('');

  lines.push('## 4. 积压（服务器已知当前值）');
  lines.push('');
  lines.push(`- 待处理支付事件：${s.backlog?.payment_pending ?? 0}（其中待补金额 ${s.backlog?.payment_pending_needs_amount ?? 0}）`);
  lines.push(`- 意见箱待处理：open ${s.backlog?.feedback_open ?? 0} / triaged ${s.backlog?.feedback_triaged ?? 0}`);
  lines.push(`- 最近备份失败：${s.backlog?.backup_last_failed ? '是' : '否'}；超过 30 小时无成功备份：${s.backlog?.backup_overdue === null ? '无记录' : s.backlog?.backup_overdue ? '是' : '否'}`);
  lines.push('- 客户端发件箱/待发队列在成员设备本地，服务器不可见，未计入本表。');
  lines.push('');

  lines.push('## 5. 容量');
  lines.push('');
  lines.push(`- 数据库：${fmtBytes(s.capacity?.db_size_bytes)}；附件：${fmtBytes(s.capacity?.uploads_size_bytes)}`);
  lines.push(`- 磁盘可用：${fmtBytes(s.capacity?.disk_free_bytes)} / ${fmtBytes(s.capacity?.disk_total_bytes)}（已用 ${s.capacity?.disk_used_pct ?? '未知'}%）`);
  lines.push(`- 备份：现有 ${s.capacity?.backup_count ?? 0} 份，有效保留 ${s.capacity?.backup_effective_keep ?? '未知'} 份，最近成功 ${s.capacity?.backup_last_at ?? '无'}，下次计划 ${s.capacity?.backup_next_run_at ?? '未知'}（${s.capacity?.backup_timezone ?? '未知时区'}）`);
  lines.push('');

  lines.push('## 6. 费用（token 用量）');
  lines.push('');
  if (!s.costs) {
    lines.push('- 证据不足：未找到 model_usage / llm_call_audit 表，无法统计 token 用量与降级');
  } else {
    lines.push(`- 本周 AI tokens：${s.costs.ai_tokens_week ?? '未知'}（调用 ${s.costs.ai_calls_week ?? '未知'} 次）；近 7 天 tokens：${s.costs.ai_tokens_7d ?? '未知'}`);
    lines.push(`- 本周 LLM 调用：${s.costs.llm_calls_week ?? '未知'} 次，失败 ${s.costs.llm_failures_week ?? '未知'}，降级 ${s.costs.llm_fallbacks_week ?? '未知'}`);
    lines.push(`- 金额：${s.costs.note}`);
  }
  lines.push('');

  lines.push('## 7. 家庭意见箱与重复反馈');
  lines.push('');
  lines.push(`- 本周新增反馈：${s.feedback?.total_week ?? 0} 条`);
  const cats = Object.entries(s.feedback?.by_category_week ?? {});
  lines.push(`- 分类（本周）：${cats.length > 0 ? cats.map(([k, v]) => `${k} ${v}`).join('，') : '无'}`);
  const statuses = Object.entries(s.feedback?.status_open_all ?? {});
  lines.push(`- 当前状态分布（全量未删）：${statuses.length > 0 ? statuses.map(([k, v]) => `${k} ${v}`).join('，') : '无'}`);
  if ((s.feedback?.repeated ?? []).length > 0) {
    lines.push('- 重复反馈（同类别同文本 >= 2 次）：');
    for (const d of s.feedback.repeated) {
      lines.push(`  - [${d.category}] ×${d.count}：${d.text_sample}`);
    }
  } else {
    lines.push('- 重复反馈：未发现');
  }
  if ((s.feedback?.items_week ?? []).length > 0) {
    lines.push('- 本周反馈摘录（已脱敏、截断）：');
    for (const it of s.feedback.items_week) {
      lines.push(`  - [${it.category}/${it.status}] ${it.text}`);
    }
  }
  lines.push('');

  lines.push('## 8. AI 假设与建议（仅脱敏统计与主动反馈）');
  lines.push('');
  if (report.ai) {
    const a = report.ai;
    lines.push(`- 置信度：${a.confidence}${a.model_used ? `（模型 ${a.model_used}）` : ''}`);
    if (a.sample_note) lines.push(`- 样本说明：${a.sample_note}`);
    const block = (title: string, items: string[]) => {
      lines.push(`- ${title}：`);
      if (items.length === 0) lines.push('  - （无）');
      else for (const it of items) lines.push(`  - ${it}`);
    };
    block('原因假设（含依据）', a.causes);
    block('证据', a.evidence);
    block('最小验证', a.minimal_validation);
    block('已有功能可复用', a.existing_features);
    block('下周建议', a.next_week_suggestions);
  } else {
    lines.push(`- 未使用 AI：${report.ai_error ?? '未请求 AI 分析'}`);
    lines.push('- 仅提供确定性统计；原因未知，不猜测。');
  }
  lines.push('');

  if (report.notes) {
    lines.push('## 9. 人工审阅备注');
    lines.push('');
    lines.push(report.notes);
    lines.push('');
  }
  lines.push('---');
  lines.push('导出：LifeOS 每周维护报告（脱敏）。报告进受控存储，不自动写入代码仓库。');
  lines.push('');
  return lines.join('\n');
}

/** 供诊断问答使用的便捷入口（避免循环依赖时按需调用）。 */
export function weeklyStatsSnapshotForDiagnostics(db: Database.Database, nowMs: number = Date.now()) {
  return buildAdminDiagnostics(db, { nowMs });
}
