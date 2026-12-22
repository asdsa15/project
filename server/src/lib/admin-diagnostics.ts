/**
 * §13.3 / §13.4 管理员诊断聚合（只读，聚合口径）
 *
 * 提供：
 *  - 进程内请求指标快照（路由计数 / 5xx 错误 / 最慢路由与 p95 近似，窗口 = 进程启动以来）；
 *  - 支付事件解析统计（pending/recorded/resolved/ignored、缺金额待补数量）；
 *  - AI 用量/调用/降级原因（model_usage / ai_messages / llm_call_audit，近 7 天 + 当前配额窗口）；
 *  - 备份状态（复用 lib/backup 的 getBackupStatus）、库/附件/磁盘容量、意见箱计数、遥测开关；
 *  - AI 诊断只读问答（确定性答案：仅用上面这些聚合数据；证据不足就回答未知/证据不足，绝不猜测）。
 *
 * 隐私边界：只输出计数、耗时与状态，不包含成员私密交易、聊天正文、位置明细或任何密钥。
 */
import { readdirSync, statfsSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';
import type Database from 'better-sqlite3';
import { env } from '../config.js';
import { nowIso } from '../db/index.js';
import { getBackupStatus, type BackupStatus } from './backup.js';
import { histogramQuantileMs, metrics, type MetricsSnapshot } from './metrics.js';
import { getTelemetry } from './telemetry.js';
import { getUploadsDir } from '../routes/media.js';
import { getExpressApiHealth, type ExpressApiHealth } from './express-track.js';

function dirSizeRecursive(dir: string): number {
  let total = 0;
  try {
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, ent.name);
      try {
        if (ent.isDirectory()) total += dirSizeRecursive(full);
        else if (ent.isFile()) total += statSync(full).size;
      } catch {
        /* 单个条目失败忽略 */
      }
    }
  } catch {
    /* 目录不存在/无权限 */
  }
  return total;
}

function currentDbFile(): string {
  return resolve((process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim());
}

export type RouteMetric = {
  route: string;
  method: string;
  requests: number;
  errors_5xx: number;
  error_rate: number;
  avg_ms: number | null;
  p95_ms_approx: number | null;
};

export type MetricsDiagnostics = {
  window: { kind: 'process'; note: string; taken_at: string; uptime_ms: number };
  requests_total: number;
  errors_5xx_total: number;
  success_rate: number | null;
  slowest: RouteMetric[];
  routes: RouteMetric[];
};

/** 由指标快照推导路由计数 / 错误 / p95 近似（纯函数，便于测试）。 */
export function buildMetricsDiagnostics(
  snapshot: MetricsSnapshot = metrics.snapshot(),
  uptimeMs: number = Math.round(process.uptime() * 1000),
): MetricsDiagnostics {
  const requestCounters = snapshot.counters['lifeos_http_requests_total'] ?? [];
  const errorCounters = snapshot.counters['lifeos_errors_total'] ?? [];
  const histograms = snapshot.histograms['lifeos_http_request_duration_ms'] ?? [];

  type Acc = { route: string; method: string; requests: number; errors_5xx: number; hist?: (typeof histograms)[number] };
  const map = new Map<string, Acc>();
  let requestsTotal = 0;
  for (const c of requestCounters) {
    const route = c.labels['route'] ?? 'unmatched';
    const method = (c.labels['method'] ?? 'GET').toUpperCase();
    const status = c.labels['status'] ?? '';
    const key = `${method} ${route}`;
    const acc = map.get(key) ?? { route, method, requests: 0, errors_5xx: 0 };
    acc.requests += c.value;
    requestsTotal += c.value;
    if (status.startsWith('5')) acc.errors_5xx += c.value;
    map.set(key, acc);
  }
  // 若 counters 缺失但 errors 存在，用 errors 计数补 5xx（不重复累加）
  let errorsTotal = [...map.values()].reduce((s, a) => s + a.errors_5xx, 0);
  if (errorsTotal === 0 && errorCounters.length > 0) {
    for (const e of errorCounters) {
      const route = e.labels['route'] ?? 'unmatched';
      const method = 'ANY';
      const key = `${method} ${route}`;
      const acc = map.get(key) ?? { route, method, requests: 0, errors_5xx: 0 };
      acc.errors_5xx += e.value;
      errorsTotal += e.value;
      map.set(key, acc);
    }
  }
  for (const h of histograms) {
    const route = h.labels['route'] ?? 'unmatched';
    const method = (h.labels['method'] ?? 'GET').toUpperCase();
    const key = `${method} ${route}`;
    const acc = map.get(key) ?? { route, method, requests: 0, errors_5xx: 0 };
    acc.hist = h;
    map.set(key, acc);
  }
  const routes: RouteMetric[] = [...map.values()]
    .map((a) => ({
      route: a.route,
      method: a.method,
      requests: a.requests,
      errors_5xx: a.errors_5xx,
      error_rate: a.requests > 0 ? Math.round((a.errors_5xx / a.requests) * 10000) / 10000 : 0,
      avg_ms: a.hist && a.hist.count > 0 ? Math.round((a.hist.sum / a.hist.count) * 10) / 10 : null,
      p95_ms_approx: a.hist ? histogramQuantileMs(a.hist, 0.95) : null,
    }))
    .filter((r) => r.requests > 0 || r.errors_5xx > 0 || (r.avg_ms !== null && r.avg_ms >= 0))
    .sort((a, b) => b.requests - a.requests || a.route.localeCompare(b.route));
  const slowest = [...routes]
    .filter((r) => r.requests > 0 || r.avg_ms !== null)
    .sort((a, b) => (b.p95_ms_approx ?? -1) - (a.p95_ms_approx ?? -1) || (b.avg_ms ?? -1) - (a.avg_ms ?? -1))
    .slice(0, 5);
  return {
    window: {
      kind: 'process',
      note: '进程内自启动（或上次指标重置）以来的累计样本，重启后清零；p95 由直方图分桶近似',
      taken_at: snapshot.taken_at,
      uptime_ms: uptimeMs,
    },
    requests_total: requestsTotal,
    errors_5xx_total: errorsTotal,
    success_rate: requestsTotal > 0 ? Math.round(((requestsTotal - errorsTotal) / requestsTotal) * 10000) / 10000 : null,
    slowest,
    routes: routes.slice(0, 20),
  };
}

export type PaymentStats = {
  total: number;
  pending: number;
  recorded: number;
  resolved: number;
  ignored: number;
  pending_needs_amount: number;
  parse_issues: number;
  parse_issue_note: string;
};

export function collectPaymentStats(db: Database.Database): PaymentStats | null {
  try {
    const rows = db
      .prepare(
        `SELECT status, COUNT(*) AS c,
                COALESCE(SUM(CASE WHEN status = 'pending' AND needs_amount = 1 THEN 1 ELSE 0 END), 0) AS needs_amount
           FROM payment_events
          WHERE deleted_at IS NULL
       GROUP BY status`,
      )
      .all() as Array<{ status: string; c: number; needs_amount: number }>;
    const out: PaymentStats = {
      total: 0,
      pending: 0,
      recorded: 0,
      resolved: 0,
      ignored: 0,
      pending_needs_amount: 0,
      parse_issues: 0,
      parse_issue_note: '解析问题计数 = 待补金额(pending 且 needs_amount=1) 的事件数；聚合计数不含任何交易明细',
    };
    for (const r of rows) {
      const c = Number(r.c) || 0;
      out.total += c;
      if (r.status === 'pending') out.pending = c;
      else if (r.status === 'recorded') out.recorded = c;
      else if (r.status === 'resolved') out.resolved = c;
      else if (r.status === 'ignored') out.ignored = c;
      out.pending_needs_amount += Number(r.needs_amount) || 0;
    }
    out.parse_issues = out.pending_needs_amount;
    return out;
  } catch {
    return null;
  }
}

export type AiStats = {
  window_hours: number;
  window_tokens: number | null;
  window_calls: number | null;
  tokens_7d: number | null;
  ai_messages_tokens_7d: number;
  llm_calls_7d: number;
  llm_failures_7d: number;
  llm_fallbacks_7d: number;
  llm_degraded_7d: number;
  llm_avg_elapsed_ms_7d: number | null;
  by_feature: Array<{ feature: string; calls: number; failures: number; fallbacks: number; avg_elapsed_ms: number | null; tokens: number | null }>;
  cost: null;
  cost_note: string;
  tables_found: string[];
  note?: string;
};

export function collectAiStats(db: Database.Database, nowMs: number = Date.now()): AiStats | null {
  const tablesFound: string[] = [];
  const tableExists = (name: string): boolean => {
    try {
      return Boolean(db.prepare(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name));
    } catch {
      return false;
    }
  };
  const hasModelUsage = tableExists('model_usage');
  const hasAiMessages = tableExists('ai_messages');
  const hasLlmAudit = tableExists('llm_call_audit');
  if (hasModelUsage) tablesFound.push('model_usage');
  if (hasAiMessages) tablesFound.push('ai_messages');
  if (hasLlmAudit) tablesFound.push('llm_call_audit');
  if (tablesFound.length === 0) return null;

  const windowHours = env.AI_WINDOW_HOURS;
  const windowStart = new Date(nowMs - windowHours * 3_600_000).toISOString();
  const since7d = new Date(nowMs - 7 * 24 * 3_600_000).toISOString();
  const out: AiStats = {
    window_hours: windowHours,
    window_tokens: null,
    window_calls: null,
    tokens_7d: null,
    ai_messages_tokens_7d: 0,
    llm_calls_7d: 0,
    llm_failures_7d: 0,
    llm_fallbacks_7d: 0,
    llm_degraded_7d: 0,
    llm_avg_elapsed_ms_7d: null,
    by_feature: [],
    cost: null,
    cost_note: '未接入模型单价配置，仅统计 token 用量与调用次数，不估算金额',
    tables_found: tablesFound,
  };
  try {
    if (hasModelUsage) {
      const w = db
        .prepare(`SELECT COUNT(*) AS calls, COALESCE(SUM(total), 0) AS tokens FROM model_usage WHERE created_at >= ?`)
        .get(windowStart) as { calls: number; tokens: number };
      const d = db
        .prepare(`SELECT COALESCE(SUM(total), 0) AS tokens FROM model_usage WHERE created_at >= ?`)
        .get(since7d) as { tokens: number };
      out.window_calls = Number(w.calls) || 0;
      out.window_tokens = Number(w.tokens) || 0;
      out.tokens_7d = Number(d.tokens) || 0;
    }
  } catch {
    /* 表结构差异：保底 null */
  }
  try {
    if (hasAiMessages) {
      const row = db
        .prepare(`SELECT COALESCE(SUM(tokens_used), 0) AS t FROM ai_messages WHERE created_at >= ?`)
        .get(since7d) as { t: number };
      out.ai_messages_tokens_7d = Number(row.t) || 0;
    }
  } catch {
    /* ignore */
  }
  try {
    if (hasLlmAudit) {
      const agg = db
        .prepare(
          `SELECT COUNT(*) AS calls,
                  COALESCE(SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END), 0) AS failures,
                  COALESCE(SUM(CASE WHEN fallback_used = 1 THEN 1 ELSE 0 END), 0) AS fallbacks,
                  COALESCE(SUM(CASE WHEN degraded_json IS NOT NULL AND degraded_json != '' AND degraded_json != '[]' THEN 1 ELSE 0 END), 0) AS degraded,
                  AVG(elapsed_ms) AS avg_ms
             FROM llm_call_audit WHERE created_at >= ?`,
        )
        .get(since7d) as { calls: number; failures: number; fallbacks: number; degraded: number; avg_ms: number | null };
      out.llm_calls_7d = Number(agg.calls) || 0;
      out.llm_failures_7d = Number(agg.failures) || 0;
      out.llm_fallbacks_7d = Number(agg.fallbacks) || 0;
      out.llm_degraded_7d = Number(agg.degraded) || 0;
      out.llm_avg_elapsed_ms_7d = agg.avg_ms === null || agg.avg_ms === undefined ? null : Math.round(Number(agg.avg_ms) * 10) / 10;
      const byFeature = db
        .prepare(
          `SELECT feature, COUNT(*) AS calls,
                  COALESCE(SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END), 0) AS failures,
                  COALESCE(SUM(CASE WHEN fallback_used = 1 THEN 1 ELSE 0 END), 0) AS fallbacks,
                  AVG(elapsed_ms) AS avg_ms,
                  COALESCE(SUM(total_tokens), 0) AS tokens
             FROM llm_call_audit WHERE created_at >= ?
         GROUP BY feature ORDER BY calls DESC LIMIT 10`,
        )
        .all(since7d) as Array<{ feature: string; calls: number; failures: number; fallbacks: number; avg_ms: number | null; tokens: number }>;
      out.by_feature = byFeature.map((f) => ({
        feature: f.feature,
        calls: Number(f.calls) || 0,
        failures: Number(f.failures) || 0,
        fallbacks: Number(f.fallbacks) || 0,
        avg_elapsed_ms: f.avg_ms === null || f.avg_ms === undefined ? null : Math.round(Number(f.avg_ms) * 10) / 10,
        tokens: f.tokens === null || f.tokens === undefined ? null : Number(f.tokens) || 0,
      }));
    }
  } catch {
    /* ignore */
  }
  if (tablesFound.length === 1 && tablesFound[0] === 'ai_messages') {
    out.note = '未找到 model_usage / llm_call_audit，仅有 ai_messages 触发统计';
  }
  return out;
}

export type FeedbackCounts = {
  total: number;
  open: number;
  triaged: number;
  done: number;
  wontfix: number;
  by_category: Record<string, number>;
};

export function collectFeedbackCounts(db: Database.Database): FeedbackCounts {
  const out: FeedbackCounts = { total: 0, open: 0, triaged: 0, done: 0, wontfix: 0, by_category: {} };
  try {
    const rows = db
      .prepare(`SELECT status, category, COUNT(*) AS c FROM family_feedback WHERE deleted_at IS NULL GROUP BY status, category`)
      .all() as Array<{ status: string; category: string; c: number }>;
    for (const r of rows) {
      const c = Number(r.c) || 0;
      out.total += c;
      if (r.status === 'open' || r.status === 'triaged' || r.status === 'done' || r.status === 'wontfix') out[r.status] += c;
      out.by_category[r.category] = (out.by_category[r.category] ?? 0) + c;
    }
  } catch {
    /* 表缺失：保持零值 */
  }
  return out;
}

export type StorageStats = {
  db_size_bytes: number;
  uploads_size_bytes: number;
  disk_free_bytes: number | null;
  disk_total_bytes: number | null;
  disk_used_pct: number | null;
};

export function collectStorageStats(): StorageStats {
  let dbSize = 0;
  try {
    dbSize = statSync(currentDbFile()).size;
  } catch {
    dbSize = 0;
  }
  let uploadsSize = 0;
  try {
    uploadsSize = dirSizeRecursive(getUploadsDir());
  } catch {
    uploadsSize = 0;
  }
  let diskFree: number | null = null;
  let diskTotal: number | null = null;
  try {
    const fsStat = statfsSync(resolve(currentDbFile(), '..'));
    diskFree = Number(fsStat.bavail) * Number(fsStat.bsize);
    diskTotal = Number(fsStat.blocks) * Number(fsStat.bsize);
  } catch {
    diskFree = null;
    diskTotal = null;
  }
  return {
    db_size_bytes: dbSize,
    uploads_size_bytes: uploadsSize,
    disk_free_bytes: diskFree,
    disk_total_bytes: diskTotal,
    disk_used_pct:
      diskFree !== null && diskTotal !== null && diskTotal > 0
        ? Math.round(((diskTotal - diskFree) / diskTotal) * 1000) / 10
        : null,
  };
}

export type AdminDiagnostics = {
  generated_at: string;
  metrics: MetricsDiagnostics;
  payments: PaymentStats | null;
  ai: AiStats | null;
  backup: BackupStatus | null;
  storage: StorageStats;
  feedback: FeedbackCounts;
  telemetry_flags: {
    otel_enabled: boolean;
    error_reporter_enabled: boolean;
    metrics_token_configured: boolean;
  };
  express: ExpressApiHealth;
};

export function buildAdminDiagnostics(
  db: Database.Database,
  opts: { nowMs?: number; snapshot?: MetricsSnapshot; backup?: BackupStatus | null; uptimeMs?: number } = {},
): AdminDiagnostics {
  const nowMs = opts.nowMs ?? Date.now();
  const telemetry = getTelemetry();
  let backup: BackupStatus | null;
  if (opts.backup !== undefined) {
    backup = opts.backup;
  } else {
    try {
      backup = getBackupStatus({}, { verifyLatest: false, now: new Date(nowMs) });
    } catch {
      backup = null;
    }
  }
  return {
    generated_at: new Date(nowMs).toISOString(),
    metrics: buildMetricsDiagnostics(opts.snapshot ?? metrics.snapshot(), opts.uptimeMs),
    payments: collectPaymentStats(db),
    ai: collectAiStats(db, nowMs),
    backup,
    storage: collectStorageStats(),
    feedback: collectFeedbackCounts(db),
    telemetry_flags: {
      otel_enabled: telemetry.otelEnabled,
      error_reporter_enabled: telemetry.sentryEnabled,
      metrics_token_configured: (process.env['METRICS_TOKEN'] ?? '').trim().length > 0,
    },
    express: getExpressApiHealth(env.EXPRESS_API_APPCODE),
  };
}

// ---------------------------------------------------------------------------
// AI 诊断只读问答（确定性，仅用聚合数据）
// ---------------------------------------------------------------------------

export type DiagnosticAnswer = {
  question: string;
  topic: 'sync' | 'slowest' | 'backup' | 'ai' | 'feedback' | null;
  supported: boolean;
  evidence_status: 'ok' | 'insufficient' | 'unsupported';
  answer: string;
  evidence: string[];
  summary: Record<string, unknown>;
};

function unsupportedAnswer(question: string): DiagnosticAnswer {
  return {
    question,
    topic: null,
    supported: false,
    evidence_status: 'unsupported',
    answer:
      '未知：证据不足，暂不支持该问题。当前仅支持询问「哪项同步失败」「最慢接口」「备份状态」「模型降级/用量」「意见反馈」；请补充明确对象，不会在证据不足时猜测原因。',
    evidence: [],
    summary: { supported_topics: ['哪项同步失败', '最慢接口', '备份状态', '模型降级/用量', '意见反馈'] },
  };
}

export function detectDiagnosticTopic(question: string): DiagnosticAnswer['topic'] {
  const q = question.toLowerCase();
  if (/同步|sync/.test(q)) return 'sync';
  if (/最慢|慢接口|耗时|延迟|slow|latency/.test(q)) return 'slowest';
  if (/备份|backup/.test(q)) return 'backup';
  if (/模型|降级|用量|token|llm|ai/.test(q)) return 'ai';
  if (/反馈|意见|feedback/.test(q)) return 'feedback';
  return null;
}

/** 确定性问答：只用 buildAdminDiagnostics 的聚合数据，证据不足返回 insufficient，不猜测。 */
export function answerDiagnosticQuestion(question: string, diag: AdminDiagnostics): DiagnosticAnswer {
  const q = question.trim();
  const topic = detectDiagnosticTopic(q);
  if (!topic) return unsupportedAnswer(q);

  if (topic === 'sync') {
    const syncRoutes = diag.metrics.routes.filter((r) => /sync/i.test(r.route));
    const syncSlowest = diag.metrics.slowest.filter((r) => /sync/i.test(r.route));
    const evidence = syncRoutes.map(
      (r) => `${r.method} ${r.route}: 请求 ${r.requests}，5xx ${r.errors_5xx}，p95≈${r.p95_ms_approx ?? '—'}ms`,
    );
    const total = syncRoutes.reduce((s, r) => s + r.requests, 0);
    const failed = syncRoutes.filter((r) => r.errors_5xx > 0);
    if (total === 0) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：当前进程窗口中尚未记录到同步接口（/api/sync/*）请求样本，无法判断哪项同步失败。',
        evidence: [],
        summary: { sync_requests: 0, failed_routes: [] },
      };
    }
    if (failed.length === 0) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'ok',
        answer: `证据：进程窗口内同步接口共 ${total} 次请求，未记录到 5xx 失败。${syncSlowest[0] ? `最慢同步路由 ${syncSlowest[0].method} ${syncSlowest[0].route}（p95≈${syncSlowest[0].p95_ms_approx ?? '—'}ms）。` : ''}成员端单资源失败请查看其诊断页（服务器不记录成员私密明细）。`,
        evidence,
        summary: { sync_requests: total, failed_routes: [], slowest: syncSlowest.slice(0, 3) },
      };
    }
    const worst = [...failed].sort((a, b) => b.errors_5xx - a.errors_5xx)[0]!;
    return {
      question: q,
      topic,
      supported: true,
      evidence_status: 'ok',
      answer: `证据：同步接口共 ${total} 次请求，其中 ${failed.length} 个路由出现 5xx。最突出的是 ${worst.method} ${worst.route}：请求 ${worst.requests} 次，5xx ${worst.errors_5xx} 次（错误率 ${(worst.error_rate * 100).toFixed(1)}%）。`,
      evidence,
      summary: { sync_requests: total, failed_routes: failed.slice(0, 5) },
    };
  }

  if (topic === 'slowest') {
    if (diag.metrics.slowest.length === 0) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：当前进程窗口内没有任何接口耗时样本，无法给出最慢接口。',
        evidence: [],
        summary: { slowest: [] },
      };
    }
    const top = diag.metrics.slowest.slice(0, 3);
    const first = top[0]!;
    return {
      question: q,
      topic,
      supported: true,
      evidence_status: 'ok',
      answer: `证据：进程窗口内最慢接口为 ${first.method} ${first.route}，p95≈${first.p95_ms_approx ?? '—'}ms（平均 ${first.avg_ms ?? '—'}ms，样本 ${first.requests} 次）。`,
      evidence: top.map(
        (r) => `${r.method} ${r.route}: p95≈${r.p95_ms_approx ?? '—'}ms，平均 ${r.avg_ms ?? '—'}ms，请求 ${r.requests}，5xx ${r.errors_5xx}`,
      ),
      summary: { slowest: top, window: diag.metrics.window },
    };
  }

  if (topic === 'backup') {
    const b = diag.backup;
    if (!b) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：无法读取备份状态（备份配置或目录不可用）。',
        evidence: [],
        summary: { backup: null },
      };
    }
    const evidence: string[] = [
      `effective_keep=${b.effective_keep}（来源 ${b.keep_source}），现有 ${b.count} 份`,
      `时区 ${b.timezone}，计划 ${b.schedule}，下次 ${b.next_run_at}`,
      `最近备份 ${b.last_backup ? `${b.last_backup.batch}（verified=${b.last_backup.verified}）` : '无'}`,
    ];
    if (b.last_attempt) {
      evidence.push(
        `最近尝试 ${b.last_attempt.status ?? '无'} @ ${b.last_attempt.at ?? '—'}，成功 ${b.last_attempt.success_count} 次 / 失败 ${b.last_attempt.error_count} 次`,
      );
    }
    if (!b.last_backup && (!b.last_attempt || b.last_attempt.status === null)) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：尚无任何备份或备份尝试记录。',
        evidence,
        summary: { backup: { count: b.count, last_backup: null, last_attempt: b.last_attempt } },
      };
    }
    const statusText = b.last_attempt?.status === 'error' ? '最近一次备份尝试失败' : '最近未记录到备份失败';
    return {
      question: q,
      topic,
      supported: true,
      evidence_status: 'ok',
      answer: `证据：${statusText}；现有 ${b.count} 份（有效保留 ${b.effective_keep} 份），最近备份 ${b.last_backup ? `${b.last_backup.batch}，校验 ${b.last_backup.verified ? '通过' : '未通过'}` : '无'}；下次计划 ${b.next_run_local}（${b.timezone}）。`,
      evidence,
      summary: {
        backup: {
          count: b.count,
          effective_keep: b.effective_keep,
          last_backup: b.last_backup,
          last_attempt: b.last_attempt,
          next_run_at: b.next_run_at,
          timezone: b.timezone,
        },
      },
    };
  }

  if (topic === 'ai') {
    const a = diag.ai;
    if (!a) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：数据库中没有可用的 AI 用量/调用记录表（model_usage / ai_messages / llm_call_audit），无法回答模型降级或用量。',
        evidence: [],
        summary: { ai: null },
      };
    }
    const evidence: string[] = [`tables=${a.tables_found.join(',') || '无'}`];
    if (a.llm_calls_7d === 0 && (a.window_calls ?? 0) === 0 && a.ai_messages_tokens_7d === 0) {
      return {
        question: q,
        topic,
        supported: true,
        evidence_status: 'insufficient',
        answer: '证据不足：近 7 天没有 AI 调用或用量记录，暂无降级统计可回答。',
        evidence,
        summary: { ai: { llm_calls_7d: a.llm_calls_7d, window_calls: a.window_calls, window_tokens: a.window_tokens } },
      };
    }
    evidence.push(
      `近 7 天 LLM 调用 ${a.llm_calls_7d} 次，失败 ${a.llm_failures_7d}，降级 ${a.llm_fallbacks_7d}，含降级原因记录 ${a.llm_degraded_7d}，平均耗时 ${a.llm_avg_elapsed_ms_7d ?? '—'}ms`,
      `近 7 天 tokens=${a.tokens_7d ?? 0}（model_usage）+ ${a.ai_messages_tokens_7d}（ai_messages）；当前 ${a.window_hours} 小时窗口调用 ${a.window_calls ?? 0} 次 / tokens ${a.window_tokens ?? 0}`,
    );
    const degradedFeatures = a.by_feature.filter((f) => f.fallbacks > 0 || f.failures > 0);
    const answer =
      `证据：近 7 天 LLM 调用 ${a.llm_calls_7d} 次，失败 ${a.llm_failures_7d} 次，发生降级/回退 ${a.llm_fallbacks_7d} 次（带降级原因记录 ${a.llm_degraded_7d} 条），平均耗时 ${a.llm_avg_elapsed_ms_7d ?? '—'}ms；当前 ${a.window_hours} 小时窗口用量 ${a.window_tokens ?? 0} tokens / ${a.window_calls ?? 0} 次调用。` +
      (degradedFeatures.length > 0
        ? `涉及功能：${degradedFeatures.map((f) => `${f.feature}（降级 ${f.fallbacks} / 失败 ${f.failures}）`).join('、')}。`
        : '按功能统计未发现降级或失败记录。') +
      '成本口径：未配置模型单价，不做金额估算。';
    return {
      question: q,
      topic,
      supported: true,
      evidence_status: 'ok',
      answer,
      evidence,
      summary: { ai: { ...a, by_feature: a.by_feature } },
    };
  }

  // feedback
  const f = diag.feedback;
  if (f.total === 0) {
    return {
      question: q,
      topic: 'feedback',
      supported: true,
      evidence_status: 'insufficient',
      answer: '证据不足：家庭意见箱暂无反馈记录。',
      evidence: [],
      summary: { feedback: f },
    };
  }
  return {
    question: q,
    topic: 'feedback',
    supported: true,
    evidence_status: 'ok',
    answer: `证据：意见箱共 ${f.total} 条有效反馈（待处理 ${f.open}、已归类 ${f.triaged}、已完成 ${f.done}、不处理 ${f.wontfix}）；按类别：${Object.entries(f.by_category)
      .map(([k, v]) => `${k} ${v}`)
      .join('、')}。`,
    evidence: [`total=${f.total}`, `open=${f.open}`, `triaged=${f.triaged}`, `done=${f.done}`, `wontfix=${f.wontfix}`],
    summary: { feedback: f },
  };
}
