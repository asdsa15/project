/**
 * 异地加密副本（v1.6 §13.1「异地副本」/ §13.4 V7）：基于 restic 的推送、校验与每月恢复演练。
 * ---------------------------------------------------------------------------
 * 做什么：
 *   - push：把「已通过 verifyBackup 的最新批次（DB + uploads + manifest）」、配置模板（不含 .env 等密钥）、
 *     构建清单（build-manifest.json）暂存到独立临时目录，用 restic backup 推送到独立加密仓库；
 *     再执行 restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --prune 作为保留策略。
 *   - check：restic snapshots + restic check --read-data-subset 校验仓库与最新快照可读。
 *   - drill：把最新快照恢复到隔离临时目录，跑 verifyBackup + restoreDrill（完整性、外键、关键表、附件数量），
 *     报告耗时与丢失窗口（now - 备份 created_at）。不启动应用，因此不会触发通知/支付/外部写入。
 *
 * 凭据与边界：
 *   - 只从环境变量读取 RESTIC_REPOSITORY / RESTIC_PASSWORD_FILE（不把口令放命令行参数，不写日志/状态）；
 *   - 密钥与备份分离：仓库密码文件不在备份目录内由运维保证；日志/错误中的 restic 输出会先脱敏截断；
 *   - 未安装 restic 或未配置仓库/密码文件时返回 status='skipped'（CLI 退出码 3），绝不假成功；
 *   - 本模块只封装可测试的规划/执行逻辑，网络与云端仓库不在本机验证范围内（环境边界）。
 *
 * 环境变量：
 *   RESTIC_REPOSITORY                  必填（仓库路径或 s3:... / rest:... 等）
 *   RESTIC_PASSWORD_FILE               必填（仓库密码文件；也可由 restic 自身读取同名 env）
 *   LIFEOS_OFFSITE_RESTIC              restic 可执行文件，默认 restic
 *   LIFEOS_OFFSITE_KEEP_DAILY          默认 7
 *   LIFEOS_OFFSITE_KEEP_WEEKLY         默认 4
 *   LIFEOS_OFFSITE_KEEP_MONTHLY        默认 12
 *   LIFEOS_OFFSITE_STATE_FILE          默认 <DB 目录>/.lifeos-offsite-state.json（监控探针也读它）
 *   LIFEOS_OFFSITE_PROJECT_ROOT        默认 server 的上一级（lifeos/），用于收集配置模板
 *   LIFEOS_OFFSITE_CONFIG_FILES        可选：逗号分隔的额外模板文件（默认 docker-compose.yml、server/.env.example、deploy/offline/compose.patch.yml）
 *   LIFEOS_OFFSITE_CHECK_SUBSET        默认 1/10（restic check --read-data-subset）
 */
import { spawnSync } from 'node:child_process';
import {
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  envText,
  listBackups,
  resolveBackupConfig,
  restoreDrill,
  sha256File,
  verifyBackup,
  type DrillReport,
  type VerifyResult,
} from './backup.js';
import { scrubText } from './redact.js';
import { loadMonitorConfig, sendTestNotification, type NotificationResult } from './monitor.js';

const HERE = dirname(fileURLToPath(import.meta.url));
/** src/lib → server */
const SERVER_ROOT = resolve(HERE, '..', '..');

export type OffsiteConfig = {
  repository: string | null;
  password_file: string | null;
  restic_bin: string;
  keep_daily: number;
  keep_weekly: number;
  keep_monthly: number;
  state_file: string;
  backup_dir: string;
  db_path: string;
  uploads_dir: string;
  project_root: string;
  config_templates: string[];
  check_subset: string;
};

export type OffsiteFile = { dest: string; source: string; size: number; sha256: string };

export type OffsitePlan = {
  ok: boolean;
  errors: string[];
  warnings: string[];
  latest_backup: {
    batch: string;
    path: string;
    created_at: string | null;
    db_file: string;
    db_size: number;
    uploads_files: number;
    uploads_total_bytes: number;
    verified: boolean;
  } | null;
  files: OffsiteFile[];
  total_bytes: number;
  retention: { daily: number; weekly: number; monthly: number };
  restic: { bin: string; available: boolean; version: string | null };
  configured: { repository: boolean; password_file: boolean; ready: boolean };
  build_manifest: Record<string, unknown> | null;
};

export type OffsiteRuntimeState = {
  last_run_at: string | null;
  last_status: 'ok' | 'error' | null;
  last_success_at: string | null;
  last_error: string | null;
  last_snapshot_id: string | null;
  last_backup_batch: string | null;
  last_drill_at: string | null;
  last_drill_ok: boolean | null;
  last_drill_missing_window_seconds: number | null;
  updated_at: string | null;
};

export type ResticRunResult = { status: number | null; stdout: string; stderr: string; error?: string };

export type OffsiteDeps = {
  now?: () => number;
  findRestic?: (bin: string) => { available: boolean; version: string | null };
  runRestic?: (config: OffsiteConfig, args: string[]) => ResticRunResult;
  stageRoot?: string;
};

export type OffsitePushResult = {
  ok: boolean;
  status: 'ok' | 'error' | 'skipped';
  reason?: string;
  plan?: Pick<OffsitePlan, 'latest_backup' | 'total_bytes' | 'retention' | 'restic' | 'configured'>;
  snapshot_id?: string | null;
  retention_ok?: boolean;
  warnings: string[];
  errors: string[];
  duration_ms: number;
};

export type OffsiteCheckResult = {
  ok: boolean;
  status: 'ok' | 'error' | 'skipped';
  reason?: string;
  snapshots?: number;
  latest_snapshot?: { id: string | null; short_id: string | null; time: string | null } | null;
  check_subset?: string;
  warnings: string[];
  errors: string[];
};

export type OffsiteDrillResult = {
  ok: boolean;
  status: 'ok' | 'error' | 'skipped';
  reason?: string;
  snapshot_id?: string | null;
  backup?: {
    batch: string | null;
    created_at: string | null;
    manifest_path: string | null;
  };
  verify?: VerifyResult;
  drill?: DrillReport | null;
  restore_seconds?: number;
  missing_window_seconds?: number | null;
  missing_window_hours?: number | null;
  temp_dir_cleaned?: boolean;
  warnings: string[];
  errors: string[];
};

function positiveIntEnv(env: NodeJS.ProcessEnv, name: string, fallback: number): number {
  const t = envText(name, env);
  if (t === undefined) return fallback;
  if (!/^\d+$/.test(t) || Number(t) < 1) throw new Error(`${name} 必须是正整数，当前值：${t}`);
  return Number(t);
}

export function resolveOffsiteConfig(env: NodeJS.ProcessEnv = process.env): OffsiteConfig {
  const base = resolveBackupConfig();
  // resolveBackupConfig 读取 process.env；显式传入 env（测试）时按同样优先级重算路径
  const rawDb = envText('LIFEOS_DB_PATH', env) ?? envText('DB_PATH', env);
  const dbPath = rawDb ? resolve(rawDb) : base.dbPath;
  const rawBackup = envText('LIFEOS_BACKUP_DIR', env) ?? envText('BACKUP_DIR', env);
  const backupDir = rawBackup ? resolve(rawBackup) : base.backupDir;
  const rawUploads = envText('LIFEOS_UPLOADS_DIR', env) ?? envText('UPLOAD_DIR', env);
  const uploadsDir = rawUploads ? resolve(rawUploads) : join(dirname(dbPath), 'uploads');
  const passwordEnv = envText('RESTIC_PASSWORD_FILE', env);
  const stateEnv = envText('LIFEOS_OFFSITE_STATE_FILE', env);
  const projectRoot = envText('LIFEOS_OFFSITE_PROJECT_ROOT', env)
    ? resolve(envText('LIFEOS_OFFSITE_PROJECT_ROOT', env)!)
    : resolve(SERVER_ROOT, '..');
  const templateEnv = envText('LIFEOS_OFFSITE_CONFIG_FILES', env);
  const templates = templateEnv
    ? templateEnv.split(',').map((s) => resolve(s.trim())).filter((p) => p.length > 0 && existsSync(p))
    : [
        join(projectRoot, 'docker-compose.yml'),
        join(projectRoot, 'deploy', 'offline', 'compose.patch.yml'),
        join(projectRoot, 'server', '.env.example'),
      ].filter((p) => existsSync(p));
  return {
    repository: envText('RESTIC_REPOSITORY', env) ?? null,
    password_file: passwordEnv ? resolve(passwordEnv) : null,
    restic_bin: envText('LIFEOS_OFFSITE_RESTIC', env) ?? 'restic',
    keep_daily: positiveIntEnv(env, 'LIFEOS_OFFSITE_KEEP_DAILY', 7),
    keep_weekly: positiveIntEnv(env, 'LIFEOS_OFFSITE_KEEP_WEEKLY', 4),
    keep_monthly: positiveIntEnv(env, 'LIFEOS_OFFSITE_KEEP_MONTHLY', 12),
    state_file: stateEnv ? resolve(stateEnv) : join(dirname(dbPath), '.lifeos-offsite-state.json'),
    backup_dir: backupDir,
    db_path: dbPath,
    uploads_dir: uploadsDir,
    project_root: projectRoot,
    config_templates: templates,
    check_subset: envText('LIFEOS_OFFSITE_CHECK_SUBSET', env) ?? '1/10',
  };
}

export function findRestic(bin: string): { available: boolean; version: string | null } {
  try {
    const res = spawnSync(bin, ['version'], { encoding: 'utf8', timeout: 5000 });
    if (res.error || res.status !== 0) return { available: false, version: null };
    const first = (res.stdout ?? '').split('\n')[0]?.trim() ?? '';
    return { available: true, version: first || null };
  } catch {
    return { available: false, version: null };
  }
}

/** 默认 restic 执行器：密码/仓库只通过环境变量传递，不出现在命令行参数里 */
export function defaultRunRestic(config: OffsiteConfig, args: string[]): ResticRunResult {
  try {
    const env: NodeJS.ProcessEnv = { ...process.env };
    if (config.repository) env['RESTIC_REPOSITORY'] = config.repository;
    if (config.password_file) env['RESTIC_PASSWORD_FILE'] = config.password_file;
    const res = spawnSync(config.restic_bin, args, { encoding: 'utf8', env, timeout: 3_600_000, maxBuffer: 16 * 1024 * 1024 });
    return {
      status: res.status,
      stdout: res.stdout ?? '',
      stderr: res.stderr ?? '',
      ...(res.error ? { error: res.error.message } : {}),
    };
  } catch (err) {
    return { status: null, stdout: '', stderr: '', error: err instanceof Error ? err.message : String(err) };
  }
}

export function buildBackupArgs(stageDir: string): string[] {
  return ['backup', stageDir, '--tag', 'lifeos-backup', '--tag', 'lifeos', '--host', 'lifeos'];
}

export function buildForgetArgs(config: OffsiteConfig): string[] {
  return [
    'forget',
    '--tag',
    'lifeos-backup',
    '--keep-daily',
    String(config.keep_daily),
    '--keep-weekly',
    String(config.keep_weekly),
    '--keep-monthly',
    String(config.keep_monthly),
    '--prune',
  ];
}

export function buildCheckArgs(config: OffsiteConfig): string[] {
  return ['check', '--read-data-subset', config.check_subset];
}

export function buildSnapshotsArgs(): string[] {
  return ['snapshots', '--tag', 'lifeos-backup', '--json'];
}

export function buildRestoreLatestArgs(target: string): string[] {
  return ['restore', 'latest', '--tag', 'lifeos-backup', '--target', target];
}

// ---------------------------------------------------------------------------
// 构建清单 / 文件规划
// ---------------------------------------------------------------------------
function readServerPkg(): { name: string; version: string } {
  try {
    const pkg = JSON.parse(readFileSync(join(SERVER_ROOT, 'package.json'), 'utf8')) as Record<string, unknown>;
    return {
      name: typeof pkg['name'] === 'string' ? pkg['name'] : '@lifeos/server',
      version: typeof pkg['version'] === 'string' ? pkg['version'] : 'unknown',
    };
  } catch {
    return { name: '@lifeos/server', version: 'unknown' };
  }
}

function readAppVersion(): string | null {
  try {
    const pubspec = readFileSync(resolve(SERVER_ROOT, '..', 'app', 'pubspec.yaml'), 'utf8');
    const m = /^version:\s*([^+\s]+)/m.exec(pubspec);
    return m?.[1] ?? null;
  } catch {
    return null;
  }
}

function walkFiles(root: string, relPrefix = ''): Array<{ rel: string; full: string; size: number }> {
  const out: Array<{ rel: string; full: string; size: number }> = [];
  for (const ent of readdirSync(root, { withFileTypes: true })) {
    const full = join(root, ent.name);
    const rel = relPrefix ? `${relPrefix}/${ent.name}` : ent.name;
    const st = lstatSync(full);
    if (st.isSymbolicLink()) continue;
    if (st.isDirectory()) {
      out.push(...walkFiles(full, rel));
    } else if (st.isFile()) {
      out.push({ rel, full, size: st.size });
    }
  }
  out.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
  return out;
}

export function planOffsite(
  config: OffsiteConfig,
  options: { dryRun?: boolean; deps?: OffsiteDeps } = {},
): OffsitePlan {
  const deps = options.deps ?? {};
  const errors: string[] = [];
  const warnings: string[] = [];

  const resticInfo = (deps.findRestic ?? findRestic)(config.restic_bin);
  const passOk = !!config.password_file && existsSync(config.password_file);
  if (config.password_file && !passOk) errors.push(`RESTIC_PASSWORD_FILE 指向的文件不存在：${config.password_file}`);
  const ready = !!config.repository && passOk && resticInfo.available;

  // 最新已校验批次
  let latest: OffsitePlan['latest_backup'] = null;
  let batchDir: string | null = null;
  const items = listBackups(config.backup_dir);
  for (const it of items) {
    if (!it.valid_manifest) continue;
    const v = verifyBackup(it.path);
    if (!v.ok || !v.manifest) {
      warnings.push(`跳过校验失败的批次 ${it.batch}：${v.errors.slice(0, 2).join('；')}`);
      continue;
    }
    const m = v.manifest;
    latest = {
      batch: it.batch,
      path: it.path,
      created_at: m.created_at,
      db_file: m.db.file,
      db_size: m.db.size,
      uploads_files: m.uploads.file_count,
      uploads_total_bytes: m.uploads.total_bytes,
      verified: true,
    };
    batchDir = it.path;
    break;
  }
  if (!latest || !batchDir) {
    errors.push(`未找到通过校验的备份批次（备份目录：${config.backup_dir}），请先运行备份`);
  }

  const files: OffsiteFile[] = [];
  if (latest && batchDir) {
    // 批次内文件：db/uploads 的 sha256 直接取自已校验 manifest，manifest.json 现算
    const manifestPath = join(batchDir, 'manifest.json');
    const batchName = basename(batchDir);
    files.push({
      dest: `backup/${batchName}/manifest.json`,
      source: manifestPath,
      size: statSync(manifestPath).size,
      sha256: sha256File(manifestPath),
    });
    files.push({
      dest: `backup/${batchName}/${latest.db_file}`,
      source: join(batchDir, latest.db_file),
      size: latest.db_size,
      sha256: sha256File(join(batchDir, latest.db_file)),
    });
    // uploads：按目录遍历（verifyBackup 已校验无 symlink/多余文件）
    const uploadsRoot = join(batchDir, 'uploads');
    if (existsSync(uploadsRoot)) {
      for (const f of walkFiles(uploadsRoot)) {
        files.push({
          dest: `backup/${batchName}/uploads/${f.rel}`,
          source: f.full,
          size: f.size,
          sha256: sha256File(f.full),
        });
      }
    }
  }
  // 配置模板（不含 .env / 密钥）
  const usedNames = new Set<string>();
  config.config_templates.forEach((src, idx) => {
    if (!existsSync(src)) return;
    let name = basename(src);
    if (name === '.env.example') name = 'server.env.example';
    if (usedNames.has(name)) name = `${idx}-${name}`;
    usedNames.add(name);
    files.push({
      dest: `config/${name}`,
      source: src,
      size: statSync(src).size,
      sha256: sha256File(src),
    });
  });

  const pkg = readServerPkg();
  const nowMs = (deps.now ?? (() => Date.now()))();
  const buildManifest: Record<string, unknown> = {
    generated_at: new Date(nowMs).toISOString(),
    tool: 'lifeos-offsite',
    server: pkg,
    app_version: readAppVersion(),
    node: process.version,
    retention: { daily: config.keep_daily, weekly: config.keep_weekly, monthly: config.keep_monthly },
    backup: latest
      ? {
          batch: latest.batch,
          created_at: latest.created_at,
          db_file: latest.db_file,
          db_size: latest.db_size,
          uploads_files: latest.uploads_files,
          uploads_total_bytes: latest.uploads_total_bytes,
          verified: true,
        }
      : null,
    config_templates: files.filter((f) => f.dest.startsWith('config/')).map((f) => f.dest),
    files: files.map((f) => ({ path: f.dest, size: f.size, sha256: f.sha256 })),
  };
  const buildManifestBuf = Buffer.from(`${JSON.stringify(buildManifest, null, 2)}\n`, 'utf8');
  const totalBytes = files.reduce((s, f) => s + f.size, 0) + buildManifestBuf.length;

  return {
    ok: errors.length === 0,
    errors,
    warnings,
    latest_backup: latest,
    files,
    total_bytes: totalBytes,
    retention: { daily: config.keep_daily, weekly: config.keep_weekly, monthly: config.keep_monthly },
    restic: { bin: config.restic_bin, available: resticInfo.available, version: resticInfo.version },
    configured: { repository: !!config.repository, password_file: passOk, ready },
    build_manifest: buildManifest,
  };
}

export function stageOffsite(plan: OffsitePlan, config: OffsiteConfig, deps: OffsiteDeps = {}): { stageDir: string; files: number } {
  const root = deps.stageRoot ?? tmpdir();
  mkdirSync(root, { recursive: true });
  const stageDir = mkdtempSync(join(root, 'lifeos-offsite-'));
  try {
    for (const f of plan.files) {
      const dest = join(stageDir, ...f.dest.split('/'));
      mkdirSync(dirname(dest), { recursive: true });
      copyFileSync(f.source, dest);
    }
    const manifestDest = join(stageDir, 'build-manifest.json');
    writeFileSync(manifestDest, `${JSON.stringify(plan.build_manifest, null, 2)}\n`, 'utf8');
    return { stageDir, files: plan.files.length + 1 };
  } catch (err) {
    rmSync(stageDir, { recursive: true, force: true });
    throw err;
  }
}

// ---------------------------------------------------------------------------
// 状态文件
// ---------------------------------------------------------------------------
function emptyState(): OffsiteRuntimeState {
  return {
    last_run_at: null,
    last_status: null,
    last_success_at: null,
    last_error: null,
    last_snapshot_id: null,
    last_backup_batch: null,
    last_drill_at: null,
    last_drill_ok: null,
    last_drill_missing_window_seconds: null,
    updated_at: null,
  };
}

export function readOffsiteState(statePath: string): OffsiteRuntimeState {
  if (!existsSync(statePath)) return emptyState();
  try {
    const raw = JSON.parse(readFileSync(statePath, 'utf8')) as Record<string, unknown>;
    if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return emptyState();
    const str = (k: string): string | null => (typeof raw[k] === 'string' ? (raw[k] as string) : null);
    const num = (k: string): number | null => (typeof raw[k] === 'number' ? (raw[k] as number) : null);
    return {
      last_run_at: str('last_run_at'),
      last_status: raw['last_status'] === 'ok' || raw['last_status'] === 'error' ? (raw['last_status'] as 'ok' | 'error') : null,
      last_success_at: str('last_success_at'),
      last_error: str('last_error'),
      last_snapshot_id: str('last_snapshot_id'),
      last_backup_batch: str('last_backup_batch'),
      last_drill_at: str('last_drill_at'),
      last_drill_ok: typeof raw['last_drill_ok'] === 'boolean' ? (raw['last_drill_ok'] as boolean) : null,
      last_drill_missing_window_seconds: num('last_drill_missing_window_seconds'),
      updated_at: str('updated_at'),
    };
  } catch {
    return emptyState();
  }
}

export function writeOffsiteState(statePath: string, state: OffsiteRuntimeState): void {
  try {
    mkdirSync(dirname(statePath), { recursive: true });
    const tmp = `${statePath}.tmp-${process.pid}`;
    writeFileSync(tmp, `${JSON.stringify(state, null, 2)}\n`, 'utf8');
    renameSync(tmp, statePath);
  } catch {
    /* 状态写入失败不影响主流程 */
  }
}

function resticFailureText(res: ResticRunResult, what: string): string {
  const detail = scrubText((res.stderr || res.stdout || res.error || '').trim(), 400);
  return `${what} 失败（restic 退出码 ${res.status ?? 'n/a'}）${detail ? `：${detail}` : ''}`;
}

// ---------------------------------------------------------------------------
// push
// ---------------------------------------------------------------------------
export async function runOffsitePush(
  config: OffsiteConfig,
  deps: OffsiteDeps = {},
): Promise<OffsitePushResult> {
  const now = deps.now ?? (() => Date.now());
  const start = now();
  const warnings: string[] = [];
  const errors: string[] = [];
  const plan = planOffsite(config, { deps });
  warnings.push(...plan.warnings);
  const summary = {
    latest_backup: plan.latest_backup,
    total_bytes: plan.total_bytes,
    retention: plan.retention,
    restic: plan.restic,
    configured: plan.configured,
  };
  if (!plan.configured.repository || !plan.configured.password_file || !plan.configured.ready) {
    const missing: string[] = [];
    if (!plan.configured.repository) missing.push('RESTIC_REPOSITORY 未配置');
    if (!plan.configured.password_file) missing.push('RESTIC_PASSWORD_FILE 未配置或文件不存在');
    if (!plan.restic.available) missing.push(`未找到 restic 可执行文件（${config.restic_bin}）`);
    return {
      ok: false,
      status: 'skipped',
      reason: `异地副本未就绪：${missing.join('；')}`,
      plan: summary,
      warnings,
      errors: plan.errors,
      duration_ms: Math.max(0, now() - start),
    };
  }
  if (!plan.ok) {
    errors.push(...plan.errors);
    const state = readOffsiteState(config.state_file);
    state.last_run_at = new Date(now()).toISOString();
    state.last_status = 'error';
    state.last_error = scrubText(errors.join('；'), 600);
    state.updated_at = state.last_run_at;
    writeOffsiteState(config.state_file, state);
    return { ok: false, status: 'error', plan: summary, warnings, errors, duration_ms: Math.max(0, now() - start) };
  }

  const run = deps.runRestic ?? defaultRunRestic;
  let stageDir: string | null = null;
  let snapshotId: string | null = null;
  let retentionOk = false;
  try {
    const staged = stageOffsite(plan, config, deps);
    stageDir = staged.stageDir;
    const backupRes = run(config, buildBackupArgs(stageDir));
    if (backupRes.status !== 0) throw new Error(resticFailureText(backupRes, 'restic backup'));
    const forgetRes = run(config, buildForgetArgs(config));
    if (forgetRes.status !== 0) {
      errors.push(resticFailureText(forgetRes, 'restic forget --prune'));
    } else {
      retentionOk = true;
    }
    const snapRes = run(config, buildSnapshotsArgs());
    if (snapRes.status === 0) {
      const parsed = parseSnapshots(snapRes.stdout);
      snapshotId = parsed.latest?.id ?? null;
    } else {
      warnings.push(resticFailureText(snapRes, 'restic snapshots'));
    }
    if (errors.length > 0) {
      const state = readOffsiteState(config.state_file);
      state.last_run_at = new Date(now()).toISOString();
      state.last_status = 'error';
      state.last_error = scrubText(errors.join('；'), 600);
      state.updated_at = state.last_run_at;
      writeOffsiteState(config.state_file, state);
      return { ok: false, status: 'error', plan: summary, snapshot_id: snapshotId, retention_ok: retentionOk, warnings, errors, duration_ms: Math.max(0, now() - start) };
    }
    const finishedAt = new Date(now()).toISOString();
    const state = readOffsiteState(config.state_file);
    state.last_run_at = finishedAt;
    state.last_status = 'ok';
    state.last_success_at = finishedAt;
    state.last_error = null;
    state.last_snapshot_id = snapshotId;
    state.last_backup_batch = plan.latest_backup?.batch ?? state.last_backup_batch;
    state.updated_at = finishedAt;
    writeOffsiteState(config.state_file, state);
    return {
      ok: true,
      status: 'ok',
      plan: summary,
      snapshot_id: snapshotId,
      retention_ok: retentionOk,
      warnings,
      errors: [],
      duration_ms: Math.max(0, now() - start),
    };
  } catch (err) {
    const msg = scrubText(err instanceof Error ? err.message : err, 500);
    const state = readOffsiteState(config.state_file);
    state.last_run_at = new Date(now()).toISOString();
    state.last_status = 'error';
    state.last_error = msg;
    state.updated_at = state.last_run_at;
    writeOffsiteState(config.state_file, state);
    return { ok: false, status: 'error', plan: summary, warnings, errors: [msg], duration_ms: Math.max(0, now() - start) };
  } finally {
    if (stageDir) {
      try {
        rmSync(stageDir, { recursive: true, force: true });
      } catch {
        /* ignore */
      }
    }
  }
}

type ParsedSnapshot = { id: string | null; short_id: string | null; time: string | null };

export function parseSnapshots(stdout: string): { snapshots: ParsedSnapshot[]; latest: ParsedSnapshot | null } {
  try {
    const raw = JSON.parse(stdout) as unknown;
    if (!Array.isArray(raw)) return { snapshots: [], latest: null };
    const snaps: ParsedSnapshot[] = [];
    for (const item of raw) {
      if (typeof item !== 'object' || item === null) continue;
      const o = item as Record<string, unknown>;
      snaps.push({
        id: typeof o['id'] === 'string' ? o['id'] : null,
        short_id: typeof o['short_id'] === 'string' ? o['short_id'] : null,
        time: typeof o['time'] === 'string' ? o['time'] : null,
      });
    }
    snaps.sort((a, b) => (b.time ?? '').localeCompare(a.time ?? ''));
    return { snapshots: snaps, latest: snaps[0] ?? null };
  } catch {
    return { snapshots: [], latest: null };
  }
}

// ---------------------------------------------------------------------------
// check
// ---------------------------------------------------------------------------
export async function runOffsiteCheck(config: OffsiteConfig, deps: OffsiteDeps = {}): Promise<OffsiteCheckResult> {
  const warnings: string[] = [];
  const errors: string[] = [];
  const resticInfo = (deps.findRestic ?? findRestic)(config.restic_bin);
  const passOk = !!config.password_file && existsSync(config.password_file);
  if (!config.repository || !passOk || !resticInfo.available) {
    const missing: string[] = [];
    if (!config.repository) missing.push('RESTIC_REPOSITORY 未配置');
    if (!passOk) missing.push('RESTIC_PASSWORD_FILE 未配置或文件不存在');
    if (!resticInfo.available) missing.push(`未找到 restic 可执行文件（${config.restic_bin}）`);
    return {
      ok: false,
      status: 'skipped',
      reason: `异地副本未就绪：${missing.join('；')}`,
      warnings,
      errors: [`异地副本未就绪：${missing.join('；')}`],
    };
  }
  const run = deps.runRestic ?? defaultRunRestic;
  const snapRes = run(config, buildSnapshotsArgs());
  if (snapRes.status !== 0) {
    return {
      ok: false,
      status: 'error',
      warnings,
      errors: [resticFailureText(snapRes, 'restic snapshots')],
    };
  }
  const parsed = parseSnapshots(snapRes.stdout);
  if (parsed.snapshots.length === 0) {
    return {
      ok: false,
      status: 'error',
      snapshots: 0,
      latest_snapshot: null,
      check_subset: config.check_subset,
      warnings,
      errors: ['异地仓库中没有 lifeos-backup 快照'],
    };
  }
  const checkRes = run(config, buildCheckArgs(config));
  if (checkRes.status !== 0) {
    errors.push(resticFailureText(checkRes, 'restic check'));
  }
  return {
    ok: errors.length === 0,
    status: errors.length === 0 ? 'ok' : 'error',
    snapshots: parsed.snapshots.length,
    latest_snapshot: parsed.latest,
    check_subset: config.check_subset,
    warnings,
    errors,
  };
}

// ---------------------------------------------------------------------------
// drill（恢复到隔离临时目录，不启动应用）
// ---------------------------------------------------------------------------
export async function runOffsiteDrill(config: OffsiteConfig, deps: OffsiteDeps = {}): Promise<OffsiteDrillResult> {
  const now = deps.now ?? (() => Date.now());
  const warnings: string[] = [];
  const errors: string[] = [];
  const resticInfo = (deps.findRestic ?? findRestic)(config.restic_bin);
  const passOk = !!config.password_file && existsSync(config.password_file);
  if (!config.repository || !passOk || !resticInfo.available) {
    const missing: string[] = [];
    if (!config.repository) missing.push('RESTIC_REPOSITORY 未配置');
    if (!passOk) missing.push('RESTIC_PASSWORD_FILE 未配置或文件不存在');
    if (!resticInfo.available) missing.push(`未找到 restic 可执行文件（${config.restic_bin}）`);
    return { ok: false, status: 'skipped', reason: `异地副本未就绪：${missing.join('；')}`, warnings, errors: [`异地副本未就绪：${missing.join('；')}`] };
  }
  const run = deps.runRestic ?? defaultRunRestic;
  const tmp = mkdtempSync(join(tmpdir(), 'lifeos-offsite-drill-'));
  let result: OffsiteDrillResult;
  try {
    result = await drillRestoredSnapshot(config, run, tmp, now, warnings, errors);
  } catch (err) {
    errors.push(scrubText(err instanceof Error ? err.message : err, 500));
    result = { ok: false, status: 'error', warnings, errors, temp_dir_cleaned: false };
  }
  let cleaned = true;
  try {
    rmSync(tmp, { recursive: true, force: true });
    cleaned = !existsSync(tmp);
  } catch {
    cleaned = false;
  }
  result.temp_dir_cleaned = cleaned;
  return result;
}

async function drillRestoredSnapshot(
  config: OffsiteConfig,
  run: (config: OffsiteConfig, args: string[]) => ResticRunResult,
  tmp: string,
  now: () => number,
  warnings: string[],
  errors: string[],
): Promise<OffsiteDrillResult> {
  const t0 = now();
  const restoreRes = run(config, buildRestoreLatestArgs(tmp));
  if (restoreRes.status !== 0) {
    return {
      ok: false,
      status: 'error',
      warnings,
      errors: [resticFailureText(restoreRes, 'restic restore latest')],
      temp_dir_cleaned: false,
    };
  }
  const restoreSeconds = Math.max(0, (now() - t0) / 1000);

  // 恢复出来的目录结构：<tmp>/backup/<batch>/manifest.json
  let batchDir: string | null = null;
  const backupRoot = join(tmp, 'backup');
  if (existsSync(backupRoot)) {
    for (const ent of readdirSync(backupRoot, { withFileTypes: true })) {
      if (ent.isDirectory() && existsSync(join(backupRoot, ent.name, 'manifest.json'))) {
        batchDir = join(backupRoot, ent.name);
        break;
      }
    }
  }
  if (!batchDir) {
    return {
      ok: false,
      status: 'error',
      warnings,
      errors: [`恢复快照中未找到 backup/<batch>/manifest.json（目标目录：${tmp}）`],
      restore_seconds: restoreSeconds,
      temp_dir_cleaned: false,
    };
  }
  const verify = verifyBackup(batchDir);
  const drill = restoreDrill(batchDir);
  let createdAt: string | null = null;
  let missingWindowSeconds: number | null = null;
  if (verify.manifest?.created_at) {
    createdAt = verify.manifest.created_at;
    const ts = Date.parse(createdAt);
    if (Number.isFinite(ts)) missingWindowSeconds = Math.max(0, (now() - ts) / 1000);
  }
  if (!verify.ok) errors.push('恢复出的备份未通过 verifyBackup');
  if (!drill.ok) errors.push('恢复出的备份未通过 restoreDrill');
  const ok = verify.ok && drill.ok && missingWindowSeconds !== null;
  const finishedAt = new Date(now()).toISOString();
  const state = readOffsiteState(config.state_file);
  state.last_drill_at = finishedAt;
  state.last_drill_ok = ok;
  state.last_drill_missing_window_seconds = missingWindowSeconds;
  state.updated_at = finishedAt;
  writeOffsiteState(config.state_file, state);
  return {
    ok,
    status: ok ? 'ok' : 'error',
    backup: {
      batch: basename(batchDir),
      created_at: createdAt,
      manifest_path: verify.manifest_path,
    },
    verify,
    drill,
    restore_seconds: restoreSeconds,
    missing_window_seconds: missingWindowSeconds,
    missing_window_hours: missingWindowSeconds === null ? null : Math.round((missingWindowSeconds / 3600) * 100) / 100,
    temp_dir_cleaned: false,
    warnings,
    errors: [...errors, ...verify.errors, ...drill.errors],
  };
}

/** 每月试发告警（--test-alert）：复用监控模块的通知通道与测试事件 */
export async function runOffsiteTestAlert(
  env: NodeJS.ProcessEnv = process.env,
  deps: { fetchImpl?: typeof fetch; now?: () => number } = {},
): Promise<{ ok: boolean; results: NotificationResult[]; errors: string[] }> {
  const config = loadMonitorConfig(env);
  const errors: string[] = [];
  const channels = config.webhooks.length + (config.ntfy_topic ? 1 : 0) + (config.email_to ? 1 : 0);
  if (channels === 0) {
    const msg = '未配置告警通道（ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS / NTFY_TOPIC / ALERT_EMAIL_TO）';
    return { ok: false, results: [], errors: [msg] };
  }
  const { results } = await sendTestNotification(config, deps);
  const ok = results.some((r) => r.ok);
  if (!ok) errors.push('测试通知发送失败（所有通道均失败）');
  return { ok, results, errors };
}

// ---------------------------------------------------------------------------
// CLI 参数解析（供 scripts/backup-offsite.mts 与单测共用）
// ---------------------------------------------------------------------------
export type OffsiteActionKind = 'push' | 'check' | 'drill' | 'test-alert' | 'help';

export function parseOffsiteCliArgs(argv: string[]): {
  action: OffsiteActionKind | null;
  json: boolean;
  dryRun: boolean;
  errors: string[];
} {
  let action: OffsiteActionKind | null = null;
  let json = false;
  let dryRun = false;
  const errors: string[] = [];
  const setAction = (a: OffsiteActionKind): void => {
    if (action) errors.push('一次只能执行一个动作（--push / --check / --drill / --test-alert）');
    else action = a;
  };
  for (const arg of argv) {
    switch (arg) {
      case '--push':
        setAction('push');
        break;
      case '--check':
        setAction('check');
        break;
      case '--drill':
        setAction('drill');
        break;
      case '--test-alert':
        setAction('test-alert');
        break;
      case '--dry-run':
        dryRun = true;
        break;
      case '--json':
        json = true;
        break;
      case '--help':
      case '-h':
        return { action: 'help', json, dryRun, errors: [] };
      default:
        errors.push(`未知参数：${arg}`);
    }
  }
  if (action && action !== 'help' && !['push', 'check', 'drill', 'test-alert'].includes(action)) {
    errors.push(`未知动作：${action}`);
  }
  if (!action && !json && errors.length === 0) {
    errors.push('缺少动作参数（--push / --check / --drill / --test-alert）');
  }
  return { action, json, dryRun, errors };
}
