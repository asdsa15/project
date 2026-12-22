/**
 * 独立监控探针与合并告警（v1.6 §13.4 V7）
 * ---------------------------------------------------------------------------
 * 设计为独立于主服务运行的脚本库（由 cron / systemd timer / 外部探测点每分钟调用一次）：
 *   - 健康探测：GET health URL（可带 API Key，仅放请求头、绝不写日志/状态/告警正文）；
 *     连续 failure_threshold（默认 3）次失败才触发 health_down，恢复后只报一次恢复。
 *   - 磁盘：>85%（可配）且相对上次采样仍在增长才告警（避免一次性高水位噪音）。
 *   - 备份：读取本服务的备份状态文件（last_status=error → backup_failed；最近成功超过 30 小时 → backup_stale），
 *     以及异地副本状态文件（offsite_backup_failed / offsite_backup_stale）。
 *   - 告警合并：同一轮多个告警合并为一条通知；按键去重 + cooldown_minutes 冷却；恢复合并为一条恢复通知。
 *   - 通道：通用 JSON webhook（可多个）、ntfy、可选本机 sendmail 邮件；凭据只从 env 读取，输出只显示脱敏目标。
 *   - 状态文件记录连续失败数、磁盘上次采样、告警冷却时间，保证跨进程去重。
 *
 * 典型 crontab（每分钟一次；连续 3 次不可用才告警）：
 *   * * * * * cd /opt/lifeos && node /opt/lifeos/server/dist/scripts/monitor-probe.mjs --once >> /var/log/lifeos-monitor.log 2>&1
 * 每月试发（验证通道可用）：
 *   0 9 1 * * cd /opt/lifeos && node /opt/lifeos/server/dist/scripts/monitor-probe.mjs --test >> /var/log/lifeos-monitor.log 2>&1
 *
 * 环境变量（也支持 MONITOR_CONFIG_FILE 指向 JSON，env 优先）：
 *   MONITOR_HEALTH_URL              默认 http://127.0.0.1:3000/healthz
 *   MONITOR_HEALTH_API_KEY          ？健康端点需要鉴权时填写（/healthz 本身免鉴权，可留空）
 *   MONITOR_TIMEOUT_MS              默认 5000
 *   MONITOR_FAILURE_THRESHOLD       默认 3
 *   MONITOR_DISK_PATHS              逗号分隔的目录列表（留空不检查磁盘）
 *   MONITOR_DISK_USAGE_THRESHOLD    0..1，默认 0.85
 *   MONITOR_DISK_GROWTH_MIN_BYTES   默认 1048576（1 MiB）
 *   MONITOR_BACKUP_STATE_FILE       默认 <DB 目录>/.lifeos-backup-state.json（或 LIFEOS_BACKUP_STATE_FILE）
 *   MONITOR_OFFSITE_STATE_FILE      默认取 LIFEOS_OFFSITE_STATE_FILE；未配置异地仓库时留空不检查
 *   MONITOR_BACKUP_MAX_AGE_HOURS    默认 30
 *   MONITOR_COOLDOWN_MINUTES        默认 60
 *   ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS（逗号分隔）通用 JSON webhook
 *   NTFY_TOPIC / NTFY_SERVER（默认 https://ntfy.sh）/ NTFY_TOKEN
 *   ALERT_EMAIL_TO                  可选；通过本机 sendmail 命令发送
 *   MONITOR_STATE_FILE              默认 <DB 目录>/.lifeos-monitor-state.json
 */
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, renameSync, statfsSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { backupStatePath, envText, resolveBackupConfig } from './backup.js';
import { maskSecretUrl, scrubText } from './redact.js';

export type MonitorConfig = {
  health_url: string | null;
  health_api_key: string | null;
  timeout_ms: number;
  failure_threshold: number;
  disk_paths: string[];
  disk_usage_threshold: number;
  disk_growth_min_bytes: number;
  backup_state_file: string | null;
  offsite_state_file: string | null;
  backup_max_age_hours: number;
  cooldown_minutes: number;
  webhooks: string[];
  ntfy_server: string;
  ntfy_topic: string | null;
  ntfy_token: string | null;
  email_to: string | null;
  sendmail_bin: string;
  state_file: string;
  service_name: string;
};

export type MonitorAlert = {
  key: string;
  message: string;
  severity: 'warning' | 'critical';
};

export type AlertStateEntry = {
  active: boolean;
  since: string | null;
  last_sent_at: string | null;
  last_message: string | null;
};

export type MonitorState = {
  updated_at: string | null;
  health: {
    consecutive_failures: number;
    last_ok_at: string | null;
    last_check_at: string | null;
    last_error: string | null;
    last_status: number | null;
    last_elapsed_ms: number | null;
  };
  disks: Record<string, { used_bytes: number; total_bytes: number; used_ratio: number; at: string }>;
  alerts: Record<string, AlertStateEntry>;
  last_notification_at: string | null;
  last_test_at: string | null;
};

export type NotificationResult = {
  channel: 'webhook' | 'ntfy' | 'email';
  target: string;
  ok: boolean;
  error?: string;
};

export type NotificationEvent = {
  type: 'alert' | 'recovery' | 'test';
  title: string;
  text: string;
  service: string;
  time: string;
  alerts: MonitorAlert[];
  recovered: string[];
};

export type MonitorDeps = {
  fetchImpl?: typeof fetch;
  now?: () => number;
  statfs?: (path: string) => { usedBytes: number; totalBytes: number };
  sendmail?: (bin: string, to: string, subject: string, text: string) => boolean;
};

export type ProbeResult = {
  ok: boolean;
  checked_at: string;
  health: {
    configured: boolean;
    ok: boolean;
    status: number | null;
    elapsed_ms: number;
    error: string | null;
    consecutive_failures: number;
  };
  alerts: MonitorAlert[];
  recovered: string[];
  notifications: NotificationResult[];
  notified: boolean;
  warning: string | null;
  state_file: string;
};

function defaultState(): MonitorState {
  return {
    updated_at: null,
    health: {
      consecutive_failures: 0,
      last_ok_at: null,
      last_check_at: null,
      last_error: null,
      last_status: null,
      last_elapsed_ms: null,
    },
    disks: {},
    alerts: {},
    last_notification_at: null,
    last_test_at: null,
  };
}

function defaultBackupStateFile(): string {
  try {
    return backupStatePath();
  } catch {
    try {
      const cfg = resolveBackupConfig();
      return join(dirname(cfg.dbPath), '.lifeos-backup-state.json');
    } catch {
      return join(process.cwd(), '.lifeos-backup-state.json');
    }
  }
}

function defaultStateFile(): string {
  try {
    const cfg = resolveBackupConfig();
    return join(dirname(cfg.dbPath), '.lifeos-monitor-state.json');
  } catch {
    return join(process.cwd(), '.lifeos-monitor-state.json');
  }
}

function parseNum(raw: string | undefined, fallback: number, min = 0): number {
  if (raw === undefined) return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= min ? n : fallback;
}

/** 解析监控配置：env 优先，其次 MONITOR_CONFIG_FILE（JSON），最后默认值 */
export function loadMonitorConfig(env: NodeJS.ProcessEnv = process.env): MonitorConfig {
  let fileCfg: Record<string, unknown> = {};
  const cfgFile = envText('MONITOR_CONFIG_FILE', env);
  if (cfgFile && existsSync(cfgFile)) {
    try {
      const raw = JSON.parse(readFileSync(cfgFile, 'utf8'));
      if (typeof raw === 'object' && raw !== null && !Array.isArray(raw)) fileCfg = raw as Record<string, unknown>;
    } catch {
      /* 配置文件损坏时退回 env/默认值 */
    }
  }
  const pick = (envKey: string, fileKey: string): string | undefined => envText(envKey, env) ?? (typeof fileCfg[fileKey] === 'string' ? (fileCfg[fileKey] as string) : undefined);
  const pickList = (envKey: string, fileKey: string): string[] => {
    const e = envText(envKey, env);
    if (e) return e.split(',').map((s) => s.trim()).filter((s) => s.length > 0);
    const f = fileCfg[fileKey];
    if (Array.isArray(f)) return f.filter((x): x is string => typeof x === 'string' && x.trim().length > 0);
    return [];
  };
  const port = envText('PORT', env) ?? '3000';
  const healthUrl = pick('MONITOR_HEALTH_URL', 'health_url') ?? `http://127.0.0.1:${port}/healthz`;
  const diskPaths = pickList('MONITOR_DISK_PATHS', 'disk_paths');
  const webhookEnv = envText('MONITOR_WEBHOOKS', env);
  const webhooks = [
    ...(envText('ALERT_WEBHOOK_URL', env) ? [envText('ALERT_WEBHOOK_URL', env)!] : []),
    ...(webhookEnv ? webhookEnv.split(',').map((s) => s.trim()).filter((s) => s.length > 0) : []),
  ];
  // 兼容 JSON 文件里的 webhooks 数组
  if (webhooks.length === 0 && Array.isArray(fileCfg['webhooks'])) {
    for (const w of fileCfg['webhooks']) if (typeof w === 'string' && w.trim()) webhooks.push(w.trim());
  }
  const ntfyTopic = pick('NTFY_TOPIC', 'ntfy_topic') ?? null;
  const offsiteEnv = pick('MONITOR_OFFSITE_STATE_FILE', 'offsite_state_file') ?? envText('LIFEOS_OFFSITE_STATE_FILE', env);
  let offsiteStateFile: string | null = offsiteEnv ? resolve(offsiteEnv) : null;
  if (!offsiteStateFile && envText('RESTIC_REPOSITORY', env)) {
    // 配置了异地仓库但没显式给状态文件 → 用与 backup-offsite 相同的默认路径
    try {
      const cfg = resolveBackupConfig();
      offsiteStateFile = join(dirname(cfg.dbPath), '.lifeos-offsite-state.json');
    } catch {
      offsiteStateFile = join(process.cwd(), '.lifeos-offsite-state.json');
    }
  }
  const backupStateEnv = pick('MONITOR_BACKUP_STATE_FILE', 'backup_state_file');
  const stateEnv = pick('MONITOR_STATE_FILE', 'state_file');
  // 默认状态文件按传入的 env（而不是仅 process.env）计算，便于测试/嵌入使用
  const dbFromEnv = envText('LIFEOS_DB_PATH', env) ?? envText('DB_PATH', env);
  const dbDir = dbFromEnv ? dirname(resolve(dbFromEnv)) : null;
  const defaultBackupState =
    backupStateEnv ??
    envText('LIFEOS_BACKUP_STATE_FILE', env) ??
    (dbDir ? join(dbDir, '.lifeos-backup-state.json') : defaultBackupStateFile());
  const defaultMonitorState = stateEnv ?? (dbDir ? join(dbDir, '.lifeos-monitor-state.json') : defaultStateFile());
  let offsiteDefault: string | null = offsiteEnv ?? envText('LIFEOS_OFFSITE_STATE_FILE', env) ?? null;
  if (!offsiteDefault && envText('RESTIC_REPOSITORY', env)) {
    offsiteDefault = dbDir ? join(dbDir, '.lifeos-offsite-state.json') : join(process.cwd(), '.lifeos-offsite-state.json');
  }
  offsiteStateFile = offsiteDefault ? resolve(offsiteDefault) : null;
  return {
    health_url: healthUrl,
    health_api_key: pick('MONITOR_HEALTH_API_KEY', 'health_api_key') ?? null,
    timeout_ms: Math.max(500, parseNum(pick('MONITOR_TIMEOUT_MS', 'timeout_ms'), 5000, 100)),
    failure_threshold: Math.max(1, Math.round(parseNum(pick('MONITOR_FAILURE_THRESHOLD', 'failure_threshold'), 3, 1))),
    disk_paths: diskPaths.length > 0 ? diskPaths : Array.isArray(fileCfg['disk_paths']) ? (fileCfg['disk_paths'] as string[]) : [],
    disk_usage_threshold: Math.min(1, Math.max(0, parseNum(pick('MONITOR_DISK_USAGE_THRESHOLD', 'disk_usage_threshold'), 0.85, 0))),
    disk_growth_min_bytes: parseNum(pick('MONITOR_DISK_GROWTH_MIN_BYTES', 'disk_growth_min_bytes'), 1024 * 1024, 0),
    backup_state_file: resolve(defaultBackupState),
    offsite_state_file: offsiteStateFile,
    backup_max_age_hours: parseNum(pick('MONITOR_BACKUP_MAX_AGE_HOURS', 'backup_max_age_hours'), 30, 1),
    cooldown_minutes: parseNum(pick('MONITOR_COOLDOWN_MINUTES', 'cooldown_minutes'), 60, 0),
    webhooks,
    ntfy_server: pick('NTFY_SERVER', 'ntfy_server') ?? 'https://ntfy.sh',
    ntfy_topic: ntfyTopic,
    ntfy_token: pick('NTFY_TOKEN', 'ntfy_token') ?? null,
    email_to: pick('ALERT_EMAIL_TO', 'email_to') ?? null,
    sendmail_bin: pick('MONITOR_SENDMAIL', 'sendmail_bin') ?? 'sendmail',
    state_file: resolve(defaultMonitorState),
    service_name: pick('MONITOR_SERVICE_NAME', 'service_name') ?? 'lifeos',
  };
}

// ---------------------------------------------------------------------------
// 状态文件
// ---------------------------------------------------------------------------
function normalizeState(raw: unknown): MonitorState {
  const base = defaultState();
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return base;
  const o = raw as Record<string, unknown>;
  if (typeof o['updated_at'] === 'string') base.updated_at = o['updated_at'];
  if (typeof o['last_notification_at'] === 'string') base.last_notification_at = o['last_notification_at'];
  if (typeof o['last_test_at'] === 'string') base.last_test_at = o['last_test_at'];
  const h = o['health'];
  if (typeof h === 'object' && h !== null) {
    const hh = h as Record<string, unknown>;
    base.health = {
      consecutive_failures: typeof hh['consecutive_failures'] === 'number' ? hh['consecutive_failures'] : 0,
      last_ok_at: typeof hh['last_ok_at'] === 'string' ? hh['last_ok_at'] : null,
      last_check_at: typeof hh['last_check_at'] === 'string' ? hh['last_check_at'] : null,
      last_error: typeof hh['last_error'] === 'string' ? hh['last_error'] : null,
      last_status: typeof hh['last_status'] === 'number' ? hh['last_status'] : null,
      last_elapsed_ms: typeof hh['last_elapsed_ms'] === 'number' ? hh['last_elapsed_ms'] : null,
    };
  }
  if (typeof o['disks'] === 'object' && o['disks'] !== null && !Array.isArray(o['disks'])) {
    for (const [k, v] of Object.entries(o['disks'] as Record<string, unknown>)) {
      if (typeof v === 'object' && v !== null) {
        const vv = v as Record<string, unknown>;
        if (typeof vv['used_bytes'] === 'number' && typeof vv['total_bytes'] === 'number' && typeof vv['used_ratio'] === 'number') {
          base.disks[k] = {
            used_bytes: vv['used_bytes'],
            total_bytes: vv['total_bytes'],
            used_ratio: vv['used_ratio'],
            at: typeof vv['at'] === 'string' ? vv['at'] : '',
          };
        }
      }
    }
  }
  if (typeof o['alerts'] === 'object' && o['alerts'] !== null && !Array.isArray(o['alerts'])) {
    for (const [k, v] of Object.entries(o['alerts'] as Record<string, unknown>)) {
      if (typeof v === 'object' && v !== null) {
        const vv = v as Record<string, unknown>;
        base.alerts[k] = {
          active: vv['active'] === true,
          since: typeof vv['since'] === 'string' ? vv['since'] : null,
          last_sent_at: typeof vv['last_sent_at'] === 'string' ? vv['last_sent_at'] : null,
          last_message: typeof vv['last_message'] === 'string' ? vv['last_message'] : null,
        };
      }
    }
  }
  return base;
}

export function readMonitorState(statePath: string): MonitorState {
  if (!existsSync(statePath)) return defaultState();
  try {
    return normalizeState(JSON.parse(readFileSync(statePath, 'utf8')));
  } catch {
    return defaultState();
  }
}

export function writeMonitorState(statePath: string, state: MonitorState): void {
  try {
    mkdirSync(dirname(statePath), { recursive: true });
    const tmp = `${statePath}.tmp-${process.pid}`;
    writeFileSync(tmp, `${JSON.stringify(state, null, 2)}\n`, 'utf8');
    renameSync(tmp, statePath);
  } catch {
    /* 状态写入失败不阻断探测/告警 */
  }
}

// ---------------------------------------------------------------------------
// 通知发送
// ---------------------------------------------------------------------------
function maskEmail(to: string): string {
  const at = to.indexOf('@');
  if (at <= 0) return 'email';
  return `${to.slice(0, Math.min(2, at))}***${to.slice(at)}`;
}

function defaultSendmail(bin: string, to: string, subject: string, text: string): boolean {
  try {
    const input = `To: ${to}\nSubject: ${subject}\nContent-Type: text/plain; charset=utf-8\n\n${text}\n`;
    const res = spawnSync(bin, ['-t'], { input, encoding: 'utf8', timeout: 10_000 });
    return res.status === 0;
  } catch {
    return false;
  }
}

/** 向所有已配置通道发送一条通知；从不抛错，返回每个通道的结果（目标已脱敏） */
export async function dispatchNotifications(
  config: MonitorConfig,
  event: NotificationEvent,
  deps: MonitorDeps = {},
): Promise<NotificationResult[]> {
  const f = deps.fetchImpl ?? (typeof fetch === 'function' ? fetch.bind(globalThis) : undefined);
  const results: NotificationResult[] = [];
  const jsonPayload = JSON.stringify({
    type: event.type,
    service: event.service,
    time: event.time,
    title: event.title,
    text: event.text,
    alerts: event.alerts.map((a) => ({ key: a.key, severity: a.severity, message: a.message })),
    recovered: event.recovered,
  });
  for (const url of config.webhooks) {
    const target = maskSecretUrl(url);
    if (!f) {
      results.push({ channel: 'webhook', target, ok: false, error: 'fetch unavailable' });
      continue;
    }
    try {
      const res = await f(url, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: jsonPayload,
        signal: AbortSignal.timeout(config.timeout_ms),
      });
      results.push({ channel: 'webhook', target, ok: res.ok, ...(res.ok ? {} : { error: `HTTP ${res.status}` }) });
    } catch (err) {
      results.push({ channel: 'webhook', target, ok: false, error: scrubText(err instanceof Error ? err.message : err, 120) });
    }
  }
  if (config.ntfy_topic) {
    const base = config.ntfy_server.replace(/\/+$/, '');
    const url = `${base}/${encodeURIComponent(config.ntfy_topic)}`;
    const target = `${maskSecretUrl(base)}/${config.ntfy_topic.slice(0, 2)}***`;
    if (!f) {
      results.push({ channel: 'ntfy', target, ok: false, error: 'fetch unavailable' });
    } else {
      try {
        const headers: Record<string, string> = {
          'content-type': 'text/plain; charset=utf-8',
          Title: encodeURIComponent(event.title).replace(/%20/g, ' ').slice(0, 200),
          Priority: event.type === 'alert' ? 'high' : 'default',
          Tags: event.type === 'recovery' ? 'white_check_mark' : event.type === 'test' ? 'bell' : 'rotating_light',
        };
        if (config.ntfy_token) headers['Authorization'] = `Bearer ${config.ntfy_token}`;
        const res = await f(url, {
          method: 'POST',
          headers,
          body: `${event.title}\n\n${event.text}`,
          signal: AbortSignal.timeout(config.timeout_ms),
        });
        results.push({ channel: 'ntfy', target, ok: res.ok, ...(res.ok ? {} : { error: `HTTP ${res.status}` }) });
      } catch (err) {
        results.push({ channel: 'ntfy', target, ok: false, error: scrubText(err instanceof Error ? err.message : err, 120) });
      }
    }
  }
  if (config.email_to) {
    const target = maskEmail(config.email_to);
    try {
      const send = deps.sendmail ?? defaultSendmail;
      const ok = send(config.sendmail_bin, config.email_to, event.title, event.text);
      results.push({ channel: 'email', target, ok, ...(ok ? {} : { error: 'sendmail 执行失败或不可用' }) });
    } catch (err) {
      results.push({ channel: 'email', target, ok: false, error: scrubText(err instanceof Error ? err.message : err, 120) });
    }
  }
  return results;
}

export function buildNotificationEvent(
  config: MonitorConfig,
  type: 'alert' | 'recovery' | 'test',
  alerts: MonitorAlert[],
  recovered: string[],
  nowMs: number,
): NotificationEvent {
  const time = new Date(nowMs).toISOString();
  if (type === 'test') {
    return {
      type: 'test',
      title: '[LifeOS 告警测试]',
      text: `这是一条来自 ${config.service_name} 的测试告警（${time}）。收到说明告警通道可用。`,
      service: config.service_name,
      time,
      alerts: [],
      recovered: [],
    };
  }
  const lines: string[] = [];
  if (alerts.length > 0) {
    lines.push(`触发告警（${alerts.length} 项）：`);
    for (const a of alerts) lines.push(`- [${a.severity}] ${a.message}`);
  }
  if (recovered.length > 0) {
    lines.push(`已恢复（${recovered.length} 项）：${recovered.join(', ')}`);
  }
  const title =
    alerts.length > 0
      ? `[LifeOS 告警] ${alerts.length} 项异常${recovered.length > 0 ? ` / ${recovered.length} 项恢复` : ''}`
      : `[LifeOS 恢复] ${recovered.length} 项已恢复`;
  return {
    type: alerts.length > 0 ? 'alert' : 'recovery',
    title,
    text: `${lines.join('\n')}\n服务：${config.service_name}，时间：${time}`,
    service: config.service_name,
    time,
    alerts,
    recovered,
  };
}

/** 发送一条测试通知（--test）；返回各通道结果 */
export async function sendTestNotification(
  config: MonitorConfig,
  deps: MonitorDeps = {},
): Promise<{ event: NotificationEvent; results: NotificationResult[]; ok: boolean }> {
  const nowMs = (deps.now ?? (() => Date.now()))();
  const event = buildNotificationEvent(config, 'test', [], [], nowMs);
  const results = await dispatchNotifications(config, event, deps);
  const state = readMonitorState(config.state_file);
  state.last_test_at = new Date(nowMs).toISOString();
  state.updated_at = new Date(nowMs).toISOString();
  writeMonitorState(config.state_file, state);
  return { event, results, ok: results.some((r) => r.ok) };
}

// ---------------------------------------------------------------------------
// 探测主流程
// ---------------------------------------------------------------------------
type StateFileLike = {
  last_status?: unknown;
  last_error?: unknown;
  last_success_at?: unknown;
  last_run_at?: unknown;
};

function readJsonObject(path: string): Record<string, unknown> | null {
  if (!existsSync(path)) return null;
  try {
    const raw = JSON.parse(readFileSync(path, 'utf8'));
    if (typeof raw === 'object' && raw !== null && !Array.isArray(raw)) return raw as Record<string, unknown>;
  } catch {
    /* ignore */
  }
  return null;
}

function defaultStatfs(path: string): { usedBytes: number; totalBytes: number } {
  const st = statfsSync(path);
  const total = Number(st.blocks) * Number(st.bsize);
  const free = Number(st.bavail) * Number(st.bsize);
  return { usedBytes: Math.max(0, total - free), totalBytes: total };
}

export async function runMonitorProbe(config: MonitorConfig, deps: MonitorDeps = {}): Promise<ProbeResult> {
  const now = deps.now ?? (() => Date.now());
  const nowMs = now();
  const iso = new Date(nowMs).toISOString();
  const state = readMonitorState(config.state_file);
  const alerts: MonitorAlert[] = [];
  const warnings: string[] = [];
  const f = deps.fetchImpl ?? (typeof fetch === 'function' ? fetch.bind(globalThis) : undefined);

  // ---- 1. 健康探测 ----
  const health: ProbeResult['health'] = {
    configured: !!config.health_url,
    ok: false,
    status: null,
    elapsed_ms: 0,
    error: null,
    consecutive_failures: state.health.consecutive_failures,
  };
  if (config.health_url) {
    const t0 = now();
    try {
      if (!f) throw new Error('fetch unavailable');
      const headers: Record<string, string> = {};
      if (config.health_api_key) headers['x-api-key'] = config.health_api_key;
      const res = await f(config.health_url, {
        method: 'GET',
        headers,
        signal: AbortSignal.timeout(config.timeout_ms),
      });
      health.status = res.status;
      let bodyOk = res.ok;
      try {
        const json = (await res.json()) as Record<string, unknown> | null;
        if (json && typeof json === 'object' && typeof json['status'] === 'string') {
          bodyOk = res.ok && json['status'] === 'ok';
        }
      } catch {
        /* 非 JSON 响应按 HTTP 状态判断 */
      }
      health.ok = bodyOk;
      if (!bodyOk) health.error = res.ok ? '健康接口返回非 ok 状态' : `HTTP ${res.status}`;
    } catch (err) {
      health.ok = false;
      const name = err instanceof Error && err.name === 'TimeoutError' ? '超时' : '网络错误';
      health.error = `${name}：${scrubText(err instanceof Error ? err.message : err, 160)}`;
    }
    health.elapsed_ms = Math.max(0, now() - t0);
  } else {
    health.error = '未配置健康检查 URL';
  }
  if (config.health_url) {
    const failures = health.ok ? 0 : state.health.consecutive_failures + 1;
    health.consecutive_failures = failures;
    state.health = {
      consecutive_failures: failures,
      last_ok_at: health.ok ? iso : state.health.last_ok_at,
      last_check_at: iso,
      last_error: health.ok ? null : health.error,
      last_status: health.status,
      last_elapsed_ms: health.elapsed_ms,
    };
    if (failures >= config.failure_threshold) {
      alerts.push({
        key: 'health_down',
        severity: 'critical',
        message: `健康检查连续 ${failures} 次失败（阈值 ${config.failure_threshold}）：${health.error ?? '未知错误'}`,
      });
    }
  }

  // ---- 2. 磁盘占用（>阈值且增长才告警） ----
  if (config.disk_paths.length > 0) {
    const statfsFn = deps.statfs ?? defaultStatfs;
    for (const p of config.disk_paths) {
      try {
        const { usedBytes, totalBytes } = statfsFn(p);
        if (totalBytes <= 0) throw new Error('total=0');
        const ratio = usedBytes / totalBytes;
        const prev = state.disks[p];
        const grew = !!prev && usedBytes >= prev.used_bytes + config.disk_growth_min_bytes;
        const atThreshold = ratio >= config.disk_usage_threshold;
        if (atThreshold && grew) {
          alerts.push({
            key: `disk_pressure:${p}`,
            severity: 'warning',
            message: `磁盘 ${p} 使用率 ${(ratio * 100).toFixed(1)}%（阈值 ${(config.disk_usage_threshold * 100).toFixed(0)}%）且仍在增长（+${usedBytes - (prev?.used_bytes ?? usedBytes)} 字节）`,
          });
        }
        state.disks[p] = { used_bytes: usedBytes, total_bytes: totalBytes, used_ratio: ratio, at: iso };
      } catch (err) {
        warnings.push(`磁盘检查失败 ${p}：${scrubText(err instanceof Error ? err.message : err, 120)}`);
      }
    }
  }

  // ---- 3. 备份 / 异地副本状态 ----
  const maxAgeMs = config.backup_max_age_hours * 3600_000;
  if (config.backup_state_file) {
    const bs = readJsonObject(config.backup_state_file) as StateFileLike | null;
    if (bs) {
      if (bs.last_status === 'error') {
        alerts.push({
          key: 'backup_failed',
          severity: 'critical',
          message: `本地备份最近一次失败：${scrubText(bs.last_error ?? '未知错误', 160)}`,
        });
      }
      const lastOk = typeof bs.last_success_at === 'string' ? Date.parse(bs.last_success_at) : NaN;
      if (Number.isFinite(lastOk) && nowMs - lastOk > maxAgeMs) {
        alerts.push({
          key: 'backup_stale',
          severity: 'warning',
          message: `本地备份超过 ${config.backup_max_age_hours} 小时无成功（最近成功：${new Date(lastOk).toISOString()}）`,
        });
      }
    }
  }
  if (config.offsite_state_file) {
    const os = readJsonObject(config.offsite_state_file) as StateFileLike | null;
    if (!os) {
      alerts.push({
        key: 'offsite_backup_stale',
        severity: 'warning',
        message: `异地备份尚无成功记录（状态文件不存在：${config.offsite_state_file}）`,
      });
    } else {
      if (os.last_status === 'error') {
        alerts.push({
          key: 'offsite_backup_failed',
          severity: 'critical',
          message: `异地备份最近一次失败：${scrubText(os.last_error ?? '未知错误', 160)}`,
        });
      }
      const lastOk = typeof os.last_success_at === 'string' ? Date.parse(os.last_success_at) : NaN;
      if (!Number.isFinite(lastOk) || nowMs - lastOk > maxAgeMs) {
        alerts.push({
          key: 'offsite_backup_stale',
          severity: 'warning',
          message:
            `异地备份超过 ${config.backup_max_age_hours} 小时无成功` +
            (Number.isFinite(lastOk) ? `（最近成功：${new Date(lastOk).toISOString()}）` : '（无成功记录）'),
        });
      }
    }
  }

  // ---- 4. 合并 / 冷却 / 恢复 ----
  const prevAlerts = state.alerts ?? {};
  const activeKeys = new Set(alerts.map((a) => a.key));
  const cooldownMs = config.cooldown_minutes * 60_000;
  const toSend: MonitorAlert[] = [];
  const recovered: string[] = [];
  for (const a of alerts) {
    const prev = prevAlerts[a.key];
    if (!prev || !prev.active) {
      toSend.push(a);
    } else if (!prev.last_sent_at || nowMs - Date.parse(prev.last_sent_at) >= cooldownMs) {
      toSend.push(a);
    }
  }
  for (const [key, prev] of Object.entries(prevAlerts)) {
    if (prev.active && !activeKeys.has(key)) recovered.push(key);
  }

  let notifications: NotificationResult[] = [];
  let notified = false;
  let warning: string | null = warnings.length > 0 ? warnings.join('；') : null;

  if (toSend.length > 0 || recovered.length > 0) {
    const event = buildNotificationEvent(config, toSend.length > 0 ? 'alert' : 'recovery', toSend, recovered, nowMs);
    notifications = await dispatchNotifications(config, event, deps);
    const channelsConfigured = notifications.length > 0;
    const anyOk = notifications.some((r) => r.ok);
    if (!channelsConfigured) {
      warning = warning ? `${warning}；未配置任何告警通道` : '未配置任何告警通道';
    }
    // 没有通道时仍推进状态（避免每分钟重复计算同一批）；有通道但全部失败则保留状态，下一轮重试
    if (anyOk || !channelsConfigured) {
      notified = anyOk;
      for (const a of toSend) {
        const prev = prevAlerts[a.key];
        state.alerts[a.key] = {
          active: true,
          since: prev?.active && prev.since ? prev.since : iso,
          last_sent_at: iso,
          last_message: a.message,
        };
      }
      for (const key of recovered) {
        const prev = prevAlerts[key];
        state.alerts[key] = {
          active: false,
          since: null,
          last_sent_at: iso,
          last_message: prev?.last_message ?? null,
        };
      }
      if (anyOk) state.last_notification_at = iso;
    } else {
      warning = warning ? `${warning}；告警通道发送失败` : '告警通道发送失败';
    }
  }

  state.updated_at = iso;
  writeMonitorState(config.state_file, state);

  return {
    ok: alerts.length === 0,
    checked_at: iso,
    health,
    alerts,
    recovered,
    notifications,
    notified,
    warning,
    state_file: config.state_file,
  };
}
