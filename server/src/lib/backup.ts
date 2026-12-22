/**
 * LifeOS v1.6 批次 0.9：应用层一致性备份 + uploads 覆盖 + manifest 校验 + 恢复演练。
 *
 * 与历史实现 `src/db/backup.ts`（lifeos-<UTC>.db + -uploads.tar.gz）并存且互不影响：
 * 本模块每次备份在备份目录下生成一个批次目录（先写临时目录，再原子 rename）：
 *
 *   lifeos-YYYYMMDD-HHMMSS/
 *     lifeos-YYYYMMDD-HHMMSS.db   SQLite 一致性快照（VACUUM INTO，含 WAL 中最新已提交数据）
 *     uploads/                    uploads 源目录的递归副本（空目录也会生成；不跟随 symlink）
 *     manifest.json               文件大小 / sha256 / 数量 / 应用与 schema 信息
 *
 * 安全边界：只做应用层快照 + 保留策略 + 演练；**没有** Litestream 连续 WAL 复制、时间点恢复、
 * LTX 压缩或远端对象存储上传。恢复演练只读备份副本并写入系统临时目录，不触碰线上库与 uploads。
 */
import Database from 'better-sqlite3';
import { createHash, randomBytes } from 'node:crypto';
import {
  closeSync,
  constants as fsConstants,
  copyFileSync,
  existsSync,
  fstatSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  readdirSync,
  readSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
  writeSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
/** src/lib → server；dist/lib → server */
const SERVER_ROOT = resolve(HERE, '..', '..');

export const BACKUP_TOOL = 'lifeos-backup';
export const BACKUP_FORMAT = 1;
export const DEFAULT_BACKUP_KEEP = 7;
/** 旧默认/旧配置常用份数（§13.1 V3）：默认配置下发现的既有 14 份备份不主动缩减 */
export const LEGACY_MIN_BACKUP_KEEP = 14;
/** 定时备份显式时区与时间（§13.1 V5）：每日 03:00 Asia/Shanghai */
export const BACKUP_TIMEZONE = 'Asia/Shanghai';
export const BACKUP_CRON = '0 3 * * *';
/** 本工具生成的批次目录：lifeos-YYYYMMDD-HHMMSS */
export const BATCH_DIR_RE = /^lifeos-\d{8}-\d{6}$/;
/** 本工具生成的数据库快照文件名 */
export const BACKUP_DB_FILE_RE = /^lifeos-\d{8}-\d{6}\.db$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
const STAMP_RE = /^\d{8}-\d{6}$/;
const READ_CHUNK = 1024 * 1024;

/** 恢复演练检查的关键业务表（存在则统计行数；旧库缺表只记录不误判为损坏） */
export const KEY_TABLES = [
  'members',
  'transactions',
  'payment_events',
  'todos',
  'subscriptions',
  'assets',
  'budgets',
  'medications',
  'medication_logs',
  'family_photos',
  'report_snapshots',
] as const;

export type KeepSource = 'override' | 'env' | 'legacy_env' | 'default';

export type BackupConfig = {
  dbPath: string;
  uploadsDir: string;
  backupDir: string;
  keep: number;
  /** keep 的来源：显式覆盖 / LIFEOS_BACKUP_KEEP / 旧变量 BACKUP_KEEP / 默认 7 */
  keepSource: KeepSource;
};

export type BackupFileEntry = { path: string; size: number; sha256: string };
export type BackupSkippedEntry = { path: string; reason: string };

export type BackupManifest = {
  tool: typeof BACKUP_TOOL;
  format: number;
  created_at: string;
  timestamp: string;
  db: { file: string; size: number; sha256: string };
  uploads: {
    dir: 'uploads';
    source_present: boolean;
    file_count: number;
    total_bytes: number;
    files: BackupFileEntry[];
    skipped: BackupSkippedEntry[];
  };
  app: { name: string; version: string };
  schema: { user_version: number; table_count: number; schema_hash: string };
};

export type BackupResult = {
  ok: true;
  backupDir: string;
  backupPath: string;
  manifestPath: string;
  manifest: BackupManifest;
  pruned: string[];
  prune_error?: string;
};

export type VerifyResult = {
  ok: boolean;
  manifest_path: string;
  backup_dir: string;
  verified_at: string;
  errors: string[];
  manifest: BackupManifest | null;
};

export type DrillKeyTable = { name: string; exists: boolean; rows: number | null };

export type DrillReport = {
  ok: boolean;
  created_at: string;
  backup: { manifest_path: string; backup_dir: string; timestamp: string | null; db_file: string | null };
  verify: { ok: boolean; errors: string[] };
  db: {
    integrity_check: string;
    integrity_ok: boolean;
    foreign_key_check_rows: number;
    foreign_key_violations: Array<Record<string, unknown>>;
    row_counts: Record<string, number>;
    key_tables: DrillKeyTable[];
    missing_key_tables: string[];
  } | null;
  uploads: { file_count: number; total_bytes: number; matched: boolean; mismatches: string[] } | null;
  temp_dir_cleaned: boolean;
  errors: string[];
};

export type BackupListItem = {
  batch: string;
  path: string;
  manifestPath: string;
  valid_manifest: boolean;
  created_at: string | null;
  timestamp: string | null;
  db_file: string | null;
  db_size: number | null;
  db_sha256: string | null;
  uploads_file_count: number | null;
  uploads_total_bytes: number | null;
  error: string | null;
};

// ---------------------------------------------------------------------------
// 配置解析
// ---------------------------------------------------------------------------

function positiveInt(raw: string | undefined, fallback: number, name: string): number {
  if (raw === undefined || raw.trim() === '') return fallback;
  const text = raw.trim();
  if (!/^\d+$/.test(text)) throw new Error(`${name} 必须是正整数，当前值：${raw}`);
  const n = Number(text);
  if (!Number.isSafeInteger(n) || n < 1) throw new Error(`${name} 必须是正整数，当前值：${raw}`);
  return n;
}

export function defaultBackupDir(): string {
  return join(SERVER_ROOT, 'data', 'backups');
}

/** 读取非空环境变量（空串/纯空白视为未设置，便于 compose 透传空值） */
export function envText(name: string, env: NodeJS.ProcessEnv = process.env): string | undefined {
  const v = env[name];
  if (v === undefined) return undefined;
  const t = v.trim();
  return t === '' ? undefined : t;
}

/**
 * 懒读取 env（便于测试在导入后覆盖）：
 * - DB 路径：LIFEOS_DB_PATH > DB_PATH（旧名）> <server>/data/lifeos.db
 * - 备份目录：LIFEOS_BACKUP_DIR > BACKUP_DIR（旧名）> <server>/data/backups
 * - uploads：LIFEOS_UPLOADS_DIR > UPLOAD_DIR（旧名）> <数据库所在目录>/uploads
 * - 保留份数：overrides.keep > LIFEOS_BACKUP_KEEP > BACKUP_KEEP（旧名）> 默认 7
 *   旧配置（BACKUP_KEEP=14）继续按 14 生效；两者都未配置才是新默认 7。
 */
export function resolveBackupConfig(overrides: Partial<BackupConfig> = {}): BackupConfig {
  const rawDb = overrides.dbPath ?? envText('LIFEOS_DB_PATH') ?? envText('DB_PATH');
  const dbPath = rawDb && rawDb.trim() ? resolve(rawDb) : join(SERVER_ROOT, 'data', 'lifeos.db');

  const rawBackup = overrides.backupDir ?? envText('LIFEOS_BACKUP_DIR') ?? envText('BACKUP_DIR');
  const backupDir = rawBackup && rawBackup.trim() ? resolve(rawBackup) : defaultBackupDir();

  const rawUploads = overrides.uploadsDir ?? envText('LIFEOS_UPLOADS_DIR') ?? envText('UPLOAD_DIR');
  const uploadsDir = rawUploads && rawUploads.trim() ? resolve(rawUploads) : join(dirname(dbPath), 'uploads');

  let keep: number;
  let keepSource: KeepSource;
  if (overrides.keep !== undefined) {
    keep = overrides.keep;
    if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
    keepSource = 'override';
  } else if (envText('LIFEOS_BACKUP_KEEP') !== undefined) {
    keep = positiveInt(envText('LIFEOS_BACKUP_KEEP'), DEFAULT_BACKUP_KEEP, 'LIFEOS_BACKUP_KEEP');
    keepSource = 'env';
  } else if (envText('BACKUP_KEEP') !== undefined) {
    keep = positiveInt(envText('BACKUP_KEEP'), DEFAULT_BACKUP_KEEP, 'BACKUP_KEEP');
    keepSource = 'legacy_env';
  } else {
    keep = DEFAULT_BACKUP_KEEP;
    keepSource = 'default';
  }
  if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
  return { dbPath, uploadsDir, backupDir, keep, keepSource };
}

// ---------------------------------------------------------------------------
// 通用小工具
// ---------------------------------------------------------------------------

function pathsEqual(a: string, b: string): boolean {
  const ra = resolve(a);
  const rb = resolve(b);
  return process.platform === 'win32' ? ra.toLowerCase() === rb.toLowerCase() : ra === rb;
}

/** child 是否位于 parent 之内（或等于 parent） */
function isInside(parent: string, child: string): boolean {
  const rel = relative(resolve(parent), resolve(child));
  return rel === '' || (!rel.startsWith('..') && !isAbsolute(rel));
}

/** manifest 中的相对路径必须是无穿越的 POSIX 相对路径 */
function isSafeRelPath(rel: string): boolean {
  if (!rel || rel.includes('\0') || rel.includes('\\') || rel.startsWith('/') || /^[A-Za-z]:/.test(rel)) return false;
  const parts = rel.split('/');
  return parts.every((p) => p !== '' && p !== '.' && p !== '..');
}

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

/** 本地时间 YYYYMMDD-HHMMSS（文件名用） */
export function formatStamp(date: Date): string {
  return (
    `${date.getFullYear()}${pad2(date.getMonth() + 1)}${pad2(date.getDate())}` +
    `-${pad2(date.getHours())}${pad2(date.getMinutes())}${pad2(date.getSeconds())}`
  );
}

function errText(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/** 流式 sha256（不把整个数据库读进内存） */
export function sha256File(filePath: string): string {
  const hash = createHash('sha256');
  const fd = openSync(filePath, 'r');
  try {
    const buf = Buffer.allocUnsafe(READ_CHUNK);
    for (;;) {
      const n = readSync(fd, buf, 0, buf.length, null);
      if (n <= 0) break;
      hash.update(n === buf.length ? buf : buf.subarray(0, n));
    }
  } finally {
    closeSync(fd);
  }
  return hash.digest('hex');
}

/** 复制单个常规文件到目标并同步计算 sha256；O_NOFOLLOW 尽量避免复制期间被换成符号链接 */
function copyRegularFileWithHash(srcFull: string, destFull: string): { size: number; sha256: string } {
  const flags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0);
  const sfd = openSync(srcFull, flags);
  try {
    const st = fstatSync(sfd);
    if (!st.isFile()) throw new Error(`不是常规文件：${srcFull}`);
    mkdirSync(dirname(destFull), { recursive: true });
    const dfd = openSync(destFull, 'w');
    try {
      const hash = createHash('sha256');
      const buf = Buffer.allocUnsafe(READ_CHUNK);
      let total = 0;
      for (;;) {
        const n = readSync(sfd, buf, 0, buf.length, null);
        if (n <= 0) break;
        const chunk = n === buf.length ? buf : buf.subarray(0, n);
        hash.update(chunk);
        let off = 0;
        while (off < n) off += writeSync(dfd, chunk, off, n - off);
        total += n;
      }
      return { size: total, sha256: hash.digest('hex') };
    } finally {
      closeSync(dfd);
    }
  } finally {
    closeSync(sfd);
  }
}

type WalkedFile = { rel: string; full: string; size: number };
type SourceWalk = { files: WalkedFile[]; skipped: BackupSkippedEntry[] };

/**
 * 备份源 uploads：递归收集常规文件。
 * 每项先用 lstat 判断：符号链接 / junction 等一律跳过、不跟随；非常规文件跳过。
 */
function walkUploadsSource(root: string): SourceWalk {
  const files: WalkedFile[] = [];
  const skipped: BackupSkippedEntry[] = [];
  const walk = (dir: string, prefix: string): void => {
    const entries = readdirSync(dir, { withFileTypes: true });
    entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const ent of entries) {
      const full = join(dir, ent.name);
      const rel = prefix ? `${prefix}/${ent.name}` : ent.name;
      let st;
      try {
        st = lstatSync(full);
      } catch {
        skipped.push({ path: rel, reason: '无法访问（跳过）' });
        continue;
      }
      if (st.isSymbolicLink()) {
        skipped.push({ path: rel, reason: '符号链接（不跟随）' });
        continue;
      }
      if (st.isDirectory()) {
        walk(full, rel);
        continue;
      }
      if (!st.isFile()) {
        skipped.push({ path: rel, reason: '非常规文件（跳过）' });
        continue;
      }
      if (!isSafeRelPath(rel)) {
        skipped.push({ path: rel.replace(/\\/g, '?'), reason: '相对路径含不安全字符（跳过）' });
        continue;
      }
      files.push({ rel, full, size: st.size });
    }
  };
  walk(root, '');
  files.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
  return { files, skipped };
}

type VerifyWalk = { files: WalkedFile[]; unsafe: string[] };

/** 校验备份内 uploads：符号链接 / 非常规文件不忽略，而是记为不安全条目 */
function walkUploadsStrict(root: string): VerifyWalk {
  const files: WalkedFile[] = [];
  const unsafe: string[] = [];
  const walk = (dir: string, prefix: string): void => {
    const entries = readdirSync(dir, { withFileTypes: true });
    entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const ent of entries) {
      const full = join(dir, ent.name);
      const rel = prefix ? `${prefix}/${ent.name}` : ent.name;
      const st = lstatSync(full);
      if (st.isSymbolicLink()) {
        unsafe.push(`${rel}（符号链接）`);
        continue;
      }
      if (st.isDirectory()) {
        walk(full, rel);
        continue;
      }
      if (!st.isFile()) {
        unsafe.push(`${rel}（非常规文件）`);
        continue;
      }
      if (!isSafeRelPath(rel)) {
        unsafe.push(`${rel.replace(/\\/g, '?')}（路径含不安全字符）`);
        continue;
      }
      files.push({ rel, full, size: st.size });
    }
  };
  walk(root, '');
  files.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
  return { files, unsafe };
}

// ---------------------------------------------------------------------------
// 数据库快照
// ---------------------------------------------------------------------------

function quickCheckFile(dbFile: string): string {
  const db = new Database(dbFile, { readonly: true, fileMustExist: true });
  try {
    const rows = db.pragma('quick_check') as Array<Record<string, unknown>>;
    return rows.map((r) => String(Object.values(r)[0])).join('; ');
  } finally {
    db.close();
  }
}

/**
 * 用 `VACUUM INTO` 把源库一致性快照写到 destDb（随后由 runBackup 原子 rename 整个批次目录）。
 * 只读打开源库：WAL 模式下会读取 -wal 中已提交的最新事务；目标快照是独立单文件。
 * 源与目标解析为同一路径时直接拒绝。
 */
export function snapshotDatabase(sourceDb: string, destDb: string): { size: number; sha256: string } {
  const src = resolve(sourceDb);
  const dest = resolve(destDb);
  if (pathsEqual(src, dest)) throw new Error('源数据库与备份目标不能是同一路径');
  if (!existsSync(src)) throw new Error(`源数据库不存在：${src}`);
  if (!lstatSync(src).isFile()) throw new Error(`源数据库不是常规文件：${src}`);
  if (existsSync(dest)) throw new Error(`备份目标已存在，拒绝覆盖：${dest}`);
  mkdirSync(dirname(dest), { recursive: true });
  // 防符号链接 / 大小写 / 8.3 短路径绕过
  try {
    const realSrc = realpathSync(src);
    const realDest = join(realpathSync(dirname(dest)), basename(dest));
    if (pathsEqual(realSrc, realDest)) throw new Error('源数据库与备份目标不能是同一路径');
  } catch (err) {
    if (errText(err).includes('同一路径')) throw err;
    // realpath 不可用时忽略（resolve 比较仍然生效）
  }

  const db = new Database(src, { readonly: true, fileMustExist: true });
  try {
    db.exec(`VACUUM INTO '${dest.replace(/'/g, "''")}'`);
  } finally {
    db.close();
  }

  let check: string;
  try {
    check = quickCheckFile(dest);
  } catch (err) {
    rmSync(dest, { force: true });
    throw new Error(`备份快照自检失败：${errText(err)}`);
  }
  if (check !== 'ok') {
    rmSync(dest, { force: true });
    throw new Error(`备份快照 quick_check 未通过：${check}`);
  }
  const st = statSync(dest);
  return { size: st.size, sha256: sha256File(dest) };
}

function readAppInfo(): { name: string; version: string } {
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

function readSchemaInfo(dbFile: string): BackupManifest['schema'] {
  const db = new Database(dbFile, { readonly: true, fileMustExist: true });
  try {
    const uv = db.pragma('user_version', { simple: true });
    const userVersion = typeof uv === 'number' ? uv : Number(uv) || 0;
    const tables = db
      .prepare(`SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name`)
      .all() as Array<{ name: string; sql: string | null }>;
    const hash = createHash('sha256');
    for (const t of tables) {
      hash.update(t.name).update('\0').update(t.sql ?? '').update('\n');
    }
    return { user_version: userVersion, table_count: tables.length, schema_hash: hash.digest('hex') };
  } finally {
    db.close();
  }
}

// ---------------------------------------------------------------------------
// 备份主流程
// ---------------------------------------------------------------------------

/**
 * 校验目录可写（§13.1 V2）：目录不存在则创建；失败时给出含路径与修复提示的中文错误。
 * 容器内以 node(uid 1000) 运行，宿主机绑定目录若属 root 会写入失败，需要 chown 1000:1000。
 */
export function assertWritableDir(dir: string, label = '目录'): void {
  const target = resolve(dir);
  try {
    mkdirSync(target, { recursive: true });
    const st = statSync(target);
    if (!st.isDirectory()) throw new Error('路径已存在但不是目录');
  } catch (err) {
    throw new Error(
      `${label}无法创建或访问：${target}（${errText(err)}）。请检查宿主机挂载与目录权限（容器内以 uid 1000 运行，可执行 chown 1000:1000 <宿主机目录>）`,
    );
  }
  const probe = join(target, `.lifeos-write-test-${process.pid}-${randomBytes(4).toString('hex')}`);
  try {
    writeFileSync(probe, 'ok');
  } catch (err) {
    throw new Error(
      `${label}不可写：${target}（${errText(err)}）。请检查宿主机挂载与目录权限（容器内以 uid 1000 运行，可执行 chown 1000:1000 <宿主机目录>）`,
    );
  } finally {
    try {
      rmSync(probe, { force: true });
    } catch {
      /* 清理探针失败不影响结论 */
    }
  }
}

/** 只检查不抛错（供 check-backup-paths 脚本汇总展示） */
export function checkDirWritable(dir: string, label = '目录'): { ok: boolean; detail: string } {
  try {
    assertWritableDir(dir, label);
    return { ok: true, detail: '可写' };
  } catch (err) {
    return { ok: false, detail: errText(err) };
  }
}

// ---------------------------------------------------------------------------
// 最近一次备份运行状态（供管理接口 / 监控探针 / 指标读取）
// ---------------------------------------------------------------------------

export type BackupRuntimeState = {
  last_run_at: string;
  last_status: 'ok' | 'error';
  last_success_at: string | null;
  last_error: string | null;
  last_backup_path: string | null;
  last_manifest_path: string | null;
  last_pruned: number | null;
  success_count: number;
  error_count: number;
  updated_at: string;
};

/** 状态文件路径：LIFEOS_BACKUP_STATE_FILE > <数据库目录>/.lifeos-backup-state.json */
export function backupStatePath(overrides: Partial<BackupConfig> = {}, env: NodeJS.ProcessEnv = process.env): string {
  const envPath = envText('LIFEOS_BACKUP_STATE_FILE', env);
  if (envPath) return resolve(envPath);
  const cfg = resolveBackupConfig(overrides);
  return join(dirname(cfg.dbPath), '.lifeos-backup-state.json');
}

function parseRuntimeState(raw: unknown): BackupRuntimeState | null {
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) return null;
  const o = raw as Record<string, unknown>;
  const status = o['last_status'] === 'ok' || o['last_status'] === 'error' ? o['last_status'] : null;
  if (!status || typeof o['last_run_at'] !== 'string') return null;
  return {
    last_run_at: o['last_run_at'],
    last_status: status,
    last_success_at: typeof o['last_success_at'] === 'string' ? o['last_success_at'] : null,
    last_error: typeof o['last_error'] === 'string' ? o['last_error'] : null,
    last_backup_path: typeof o['last_backup_path'] === 'string' ? o['last_backup_path'] : null,
    last_manifest_path: typeof o['last_manifest_path'] === 'string' ? o['last_manifest_path'] : null,
    last_pruned: typeof o['last_pruned'] === 'number' ? o['last_pruned'] : null,
    success_count: typeof o['success_count'] === 'number' ? o['success_count'] : 0,
    error_count: typeof o['error_count'] === 'number' ? o['error_count'] : 0,
    updated_at: typeof o['updated_at'] === 'string' ? o['updated_at'] : o['last_run_at'],
  };
}

export function readBackupRuntimeState(statePath?: string, env: NodeJS.ProcessEnv = process.env): BackupRuntimeState | null {
  let p: string;
  try {
    p = statePath ? resolve(statePath) : backupStatePath({}, env);
  } catch {
    return null;
  }
  if (!existsSync(p)) return null;
  try {
    return parseRuntimeState(JSON.parse(readFileSync(p, 'utf8')));
  } catch {
    return null;
  }
}

function writeBackupRuntimeState(
  statePath: string,
  outcome: { ok: true; result: BackupResult } | { ok: false; error: string },
): void {
  try {
    const prev = readBackupRuntimeState(statePath);
    const now = new Date().toISOString();
    const next: BackupRuntimeState = {
      last_run_at: now,
      last_status: outcome.ok ? 'ok' : 'error',
      last_success_at: outcome.ok ? now : (prev?.last_success_at ?? null),
      last_error: outcome.ok ? null : outcome.error,
      last_backup_path: outcome.ok ? outcome.result.backupPath : (prev?.last_backup_path ?? null),
      last_manifest_path: outcome.ok ? outcome.result.manifestPath : (prev?.last_manifest_path ?? null),
      last_pruned: outcome.ok ? outcome.result.pruned.length : (prev?.last_pruned ?? null),
      success_count: (prev?.success_count ?? 0) + (outcome.ok ? 1 : 0),
      error_count: (prev?.error_count ?? 0) + (outcome.ok ? 0 : 1),
      updated_at: now,
    };
    mkdirSync(dirname(statePath), { recursive: true });
    const tmp = `${statePath}.tmp-${process.pid}-${randomBytes(3).toString('hex')}`;
    writeFileSync(tmp, `${JSON.stringify(next, null, 2)}\n`, 'utf8');
    renameSync(tmp, statePath);
  } catch {
    /* 状态记录是辅助信息，写入失败不影响备份结果 */
  }
}

/**
 * 执行一次完整备份：DB 快照 + uploads 目录副本 + manifest.json，先写临时目录再原子 rename；
 * 成功后按保留策略清理更早的“本工具批次目录”。失败时清理临时目录并抛错。
 * 每次运行（成功或失败）都会把结果写入状态文件，供诊断接口与独立监控探针读取。
 */
export function runBackup(overrides: Partial<BackupConfig> = {}): BackupResult {
  const cfg = resolveBackupConfig(overrides);
  let statePath: string | null = null;
  try {
    statePath = backupStatePath(cfg);
  } catch {
    statePath = null;
  }
  try {
    const result = runBackupCore(cfg, overrides.keep !== undefined || cfg.keepSource !== 'default');
    if (statePath) writeBackupRuntimeState(statePath, { ok: true, result });
    return result;
  } catch (err) {
    if (statePath) writeBackupRuntimeState(statePath, { ok: false, error: errText(err) });
    throw err;
  }
}

function runBackupCore(cfg: BackupConfig, keepExplicit: boolean): BackupResult {
  const { dbPath, uploadsDir, backupDir, keep } = cfg;

  if (!existsSync(dbPath)) throw new Error(`源数据库不存在：${dbPath}`);
  if (pathsEqual(dbPath, backupDir)) throw new Error('备份目录不能与源数据库是同一路径');
  if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
  if (isInside(uploadsDir, backupDir)) {
    throw new Error('备份目录不能位于 uploads 源目录内（否则会递归备份自身）');
  }
  if (existsSync(uploadsDir)) {
    const ust = lstatSync(uploadsDir);
    if (ust.isSymbolicLink()) throw new Error(`uploads 源目录是符号链接，拒绝备份：${uploadsDir}`);
    if (!ust.isDirectory()) throw new Error(`uploads 源路径不是目录：${uploadsDir}`);
  }

  assertWritableDir(backupDir, '备份目录');

  // 本地时间秒级时间戳；同一秒内已有批次则顺延到下一秒，始终保持 lifeos-YYYYMMDD-HHMMSS 严格模式
  let when = new Date();
  let stamp = formatStamp(when);
  while (existsSync(join(backupDir, `lifeos-${stamp}`))) {
    when = new Date(when.getTime() + 1000);
    stamp = formatStamp(when);
  }
  const finalDir = join(backupDir, `lifeos-${stamp}`);
  const tmpDir = join(backupDir, `.lifeos-tmp-${stamp}-${process.pid}-${randomBytes(4).toString('hex')}`);
  if (!isInside(backupDir, tmpDir) || !isInside(backupDir, finalDir)) {
    throw new Error('备份目标路径越出备份目录，已拒绝');
  }
  mkdirSync(tmpDir);

  let renamed = false;
  let manifest: BackupManifest;
  let manifestPath = '';
  try {
    const dbFile = `lifeos-${stamp}.db`;
    const dbDest = join(tmpDir, dbFile);
    const dbInfo = snapshotDatabase(dbPath, dbDest);
    const schemaInfo = readSchemaInfo(dbDest);

    // uploads：无论源目录存在与否都生成 uploads/ 空目录并记录
    const uploadsOut = join(tmpDir, 'uploads');
    mkdirSync(uploadsOut);
    const sourcePresent = existsSync(uploadsDir);
    const files: BackupFileEntry[] = [];
    const skipped: BackupSkippedEntry[] = [];
    let totalBytes = 0;
    if (sourcePresent) {
      const walked = walkUploadsSource(uploadsDir);
      skipped.push(...walked.skipped);
      for (const f of walked.files) {
        const destFull = join(uploadsOut, ...f.rel.split('/'));
        if (!isInside(uploadsOut, destFull)) throw new Error(`uploads 相对路径越界，已拒绝：${f.rel}`);
        const copied = copyRegularFileWithHash(f.full, destFull);
        files.push({ path: f.rel, size: copied.size, sha256: copied.sha256 });
        totalBytes += copied.size;
      }
    }
    files.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
    skipped.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));

    manifest = {
      tool: BACKUP_TOOL,
      format: BACKUP_FORMAT,
      created_at: new Date().toISOString(),
      timestamp: stamp,
      db: { file: dbFile, size: dbInfo.size, sha256: dbInfo.sha256 },
      uploads: {
        dir: 'uploads',
        source_present: sourcePresent,
        file_count: files.length,
        total_bytes: totalBytes,
        files,
        skipped,
      },
      app: readAppInfo(),
      schema: schemaInfo,
    };
    manifestPath = join(tmpDir, 'manifest.json');
    writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');

    renameSync(tmpDir, finalDir);
    renamed = true;
    manifestPath = join(finalDir, 'manifest.json');
  } catch (err) {
    if (!renamed) rmSync(tmpDir, { recursive: true, force: true });
    throw err;
  }

  let pruned: string[] = [];
  let pruneError: string | undefined;
  try {
    pruned = pruneBackupsInternal(backupDir, keep, keepExplicit);
  } catch (err) {
    pruned = [];
    pruneError = errText(err);
  }

  return {
    ok: true,
    backupDir,
    backupPath: finalDir,
    manifestPath,
    manifest,
    pruned,
    ...(pruneError !== undefined ? { prune_error: pruneError } : {}),
  };
}

// ---------------------------------------------------------------------------
// 保留策略 / 列表
// ---------------------------------------------------------------------------

function readManifestRaw(manifestPath: string): { manifest: Record<string, unknown> | null; error: string | null } {
  if (!existsSync(manifestPath)) return { manifest: null, error: 'manifest.json 不存在' };
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(manifestPath, 'utf8'));
  } catch (err) {
    return { manifest: null, error: `manifest.json 不是合法 JSON：${errText(err)}` };
  }
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) {
    return { manifest: null, error: 'manifest.json 结构非法：应为 JSON 对象' };
  }
  return { manifest: raw as Record<string, unknown>, error: null };
}

function isOwnedBatchDir(dir: string): boolean {
  const { manifest } = readManifestRaw(join(dir, 'manifest.json'));
  return !!manifest && manifest['tool'] === BACKUP_TOOL && manifest['format'] === BACKUP_FORMAT;
}

/** 生效的清理目标份数（§13.1 V3/V5 保留规则，详见 pruneBackupsInternal 注释） */
export function effectivePruneKeep(ownedCount: number, keep: number, explicit: boolean): number {
  if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
  // 规则：
  // 1) 显式配置（runBackup({keep}) / LIFEOS_BACKUP_KEEP / 旧变量 BACKUP_KEEP）→ 严格按配置值清理；
  // 2) 走新默认 7 且没有任何显式配置时：
  //    - 新实例/少量备份：按 7 滚动清理；
  //    - 若发现已有 >= 14 份（旧默认 14 或旧配置遗留），不主动缩减：按 14 份滚动（只清理超过 14 的部分），
  //      这样升级后不会把既有 14 份一次删到 7 份。
  if (!explicit && keep < LEGACY_MIN_BACKUP_KEEP && ownedCount >= LEGACY_MIN_BACKUP_KEEP) {
    return Math.max(keep, LEGACY_MIN_BACKUP_KEEP);
  }
  return keep;
}

function pruneBackupsInternal(dirInput: string, keep: number, explicit: boolean): string[] {
  const dir = resolve(dirInput);
  if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
  if (!existsSync(dir)) return [];

  const owned: string[] = [];
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    if (!ent.isDirectory() || !BATCH_DIR_RE.test(ent.name)) continue;
    const full = join(dir, ent.name);
    let st;
    try {
      st = lstatSync(full);
    } catch {
      continue;
    }
    if (!st.isDirectory() || st.isSymbolicLink()) continue;
    if (!isOwnedBatchDir(full)) continue;
    owned.push(ent.name);
  }
  owned.sort((a, b) => (a < b ? 1 : a > b ? -1 : 0)); // 新 → 旧（时间戳定长且字典序 = 时间序）
  const targetKeep = effectivePruneKeep(owned.length, keep, explicit);
  const remove = owned.slice(targetKeep).sort();
  const removed: string[] = [];
  for (const name of remove) {
    const full = join(dir, name);
    if (!isInside(dir, full) || basename(full) !== name) continue;
    if (!isOwnedBatchDir(full)) continue; // 删除前二次确认归属
    rmSync(full, { recursive: true, force: true });
    removed.push(name);
  }
  return removed;
}

/**
 * 只清理“本工具生成”的批次目录：目录名严格匹配 lifeos-YYYYMMDD-HHMMSS，
 * 且目录内 manifest.json 的 tool/format 为本工具标识。其他文件、旧格式备份、陌生目录一律不动。
 * 返回被删除的批次目录名（从旧到新）。
 * keepArg 显式传入 → 按它清理；否则读取有效配置（LIFEOS_BACKUP_KEEP > BACKUP_KEEP > 默认 7），
 * 默认配置下发现的既有 14 份不会被缩减（见 effectivePruneKeep）。
 */
export function pruneBackups(backupDir?: string, keepArg?: number): string[] {
  const dir = backupDir ? resolve(backupDir) : resolveBackupConfig().backupDir;
  let keep: number;
  let explicit: boolean;
  if (keepArg !== undefined) {
    keep = keepArg;
    explicit = true;
    if (!Number.isSafeInteger(keep) || keep < 1) throw new Error(`备份保留份数必须是正整数，当前值：${keep}`);
  } else {
    const cfg = resolveBackupConfig({ backupDir: dir });
    keep = cfg.keep;
    explicit = cfg.keepSource !== 'default';
  }
  return pruneBackupsInternal(dir, keep, explicit);
}

/** 只读列出本工具批次（不创建目录、不计算文件哈希） */
export function listBackups(backupDir?: string): BackupListItem[] {
  const dir = backupDir ? resolve(backupDir) : resolveBackupConfig().backupDir;
  if (!existsSync(dir)) return [];
  const items: BackupListItem[] = [];
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    if (!ent.isDirectory() || !BATCH_DIR_RE.test(ent.name)) continue;
    const batchPath = join(dir, ent.name);
    const manifestPath = join(batchPath, 'manifest.json');
    const { manifest: m, error } = readManifestRaw(manifestPath);
    if (m && m['tool'] !== undefined && m['tool'] !== BACKUP_TOOL) continue; // 其他工具的目录不列出
    const db = m && typeof m['db'] === 'object' && m['db'] !== null ? (m['db'] as Record<string, unknown>) : null;
    const up =
      m && typeof m['uploads'] === 'object' && m['uploads'] !== null ? (m['uploads'] as Record<string, unknown>) : null;
    items.push({
      batch: ent.name,
      path: batchPath,
      manifestPath,
      valid_manifest: !error && !!m && m['tool'] === BACKUP_TOOL && m['format'] === BACKUP_FORMAT,
      created_at: typeof m?.['created_at'] === 'string' ? (m['created_at'] as string) : null,
      timestamp: typeof m?.['timestamp'] === 'string' ? (m['timestamp'] as string) : null,
      db_file: typeof db?.['file'] === 'string' ? (db['file'] as string) : null,
      db_size: typeof db?.['size'] === 'number' ? (db['size'] as number) : null,
      db_sha256: typeof db?.['sha256'] === 'string' ? (db['sha256'] as string) : null,
      uploads_file_count: typeof up?.['file_count'] === 'number' ? (up['file_count'] as number) : null,
      uploads_total_bytes: typeof up?.['total_bytes'] === 'number' ? (up['total_bytes'] as number) : null,
      error: error ?? (m && m['tool'] !== BACKUP_TOOL ? '不是本工具的 manifest（tool 不匹配）' : null),
    });
  }
  items.sort((a, b) => (a.batch < b.batch ? 1 : a.batch > b.batch ? -1 : 0));
  return items;
}

// ---------------------------------------------------------------------------
// 校验
// ---------------------------------------------------------------------------

const isRecord = (v: unknown): v is Record<string, unknown> =>
  typeof v === 'object' && v !== null && !Array.isArray(v);
const isNonNegInt = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 0;
const isSha = (v: unknown): v is string => typeof v === 'string' && SHA256_RE.test(v);

/**
 * 校验备份：manifest 结构、db 与 uploads 目录存在性、大小、sha256、upload 文件清单（含多余/缺失）。
 * 参数可以是 manifest.json 路径，也可以是备份批次目录。只读，不修改备份。
 */
export function verifyBackup(manifestOrDir: string): VerifyResult {
  const target = resolve(manifestOrDir);
  let isDir = false;
  try {
    isDir = existsSync(target) && lstatSync(target).isDirectory();
  } catch {
    isDir = false;
  }
  const backupDir = isDir ? target : dirname(target);
  const manifestPath = isDir ? join(target, 'manifest.json') : target;
  const verifiedAt = new Date().toISOString();
  const errors: string[] = [];
  const result = (manifest: BackupManifest | null): VerifyResult => ({
    ok: errors.length === 0,
    manifest_path: manifestPath,
    backup_dir: backupDir,
    verified_at: verifiedAt,
    errors: [...errors],
    manifest,
  });

  if (!existsSync(manifestPath)) {
    errors.push(`manifest 不存在：${manifestPath}`);
    return result(null);
  }
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(manifestPath, 'utf8'));
  } catch (err) {
    errors.push(`manifest 不是合法 JSON：${errText(err)}`);
    return result(null);
  }
  if (!isRecord(raw)) {
    errors.push('manifest 结构非法：应为 JSON 对象');
    return result(null);
  }

  if (raw['tool'] !== BACKUP_TOOL) errors.push(`manifest.tool 不是本工具标识（应为 ${BACKUP_TOOL}）`);
  if (raw['format'] !== BACKUP_FORMAT) errors.push(`manifest.format 不受支持（应为 ${BACKUP_FORMAT}）`);
  if (typeof raw['created_at'] !== 'string' || Number.isNaN(Date.parse(raw['created_at']))) {
    errors.push('manifest.created_at 不是合法时间');
  }
  const timestamp = typeof raw['timestamp'] === 'string' ? raw['timestamp'] : '';
  if (!STAMP_RE.test(timestamp)) errors.push('manifest.timestamp 不是 YYYYMMDD-HHMMSS 格式');

  // db 段
  const db = raw['db'];
  let dbFile = '';
  let dbSize = -1;
  let dbSha = '';
  if (!isRecord(db)) {
    errors.push('manifest.db 缺失或不是对象');
  } else {
    if (typeof db['file'] !== 'string') {
      errors.push('manifest.db.file 缺失');
    } else {
      dbFile = db['file'];
      if (!BACKUP_DB_FILE_RE.test(dbFile)) {
        errors.push(`manifest.db.file 文件名非法：${dbFile}（应形如 lifeos-YYYYMMDD-HHMMSS.db）`);
      } else if (STAMP_RE.test(timestamp) && dbFile !== `lifeos-${timestamp}.db`) {
        errors.push(`manifest.db.file 与 timestamp 不一致：${dbFile}`);
      }
      if (basename(dbFile) !== dbFile) errors.push(`manifest.db.file 不能包含路径：${dbFile}`);
    }
    if (!isNonNegInt(db['size'])) errors.push('manifest.db.size 不是非负整数');
    else dbSize = db['size'];
    if (!isSha(db['sha256'])) errors.push('manifest.db.sha256 不是 64 位小写十六进制');
    else dbSha = db['sha256'];
  }

  // uploads 段
  const up = raw['uploads'];
  let upFiles: BackupFileEntry[] = [];
  let upCount = -1;
  let upTotal = -1;
  let upSourcePresent = false;
  const upSkipped: BackupSkippedEntry[] = [];
  if (!isRecord(up)) {
    errors.push('manifest.uploads 缺失或不是对象');
  } else {
    if (up['dir'] !== 'uploads') errors.push('manifest.uploads.dir 应为 uploads');
    if (typeof up['source_present'] !== 'boolean') errors.push('manifest.uploads.source_present 应为布尔值');
    else upSourcePresent = up['source_present'];
    if (!isNonNegInt(up['file_count'])) errors.push('manifest.uploads.file_count 不是非负整数');
    else upCount = up['file_count'];
    if (!isNonNegInt(up['total_bytes'])) errors.push('manifest.uploads.total_bytes 不是非负整数');
    else upTotal = up['total_bytes'];
    if (!Array.isArray(up['files'])) {
      errors.push('manifest.uploads.files 不是数组');
    } else {
      const seen = new Set<string>();
      let sum = 0;
      up['files'].forEach((item, idx) => {
        if (!isRecord(item)) {
          errors.push(`manifest.uploads.files[${idx}] 不是对象`);
          return;
        }
        const p = item['path'];
        const size = item['size'];
        const sha = item['sha256'];
        if (typeof p !== 'string' || !isSafeRelPath(p)) {
          errors.push(`manifest.uploads.files[${idx}].path 不是安全的相对路径：${String(p)}`);
          return;
        }
        if (seen.has(p)) errors.push(`manifest.uploads.files 存在重复路径：${p}`);
        seen.add(p);
        if (!isNonNegInt(size)) {
          errors.push(`manifest.uploads.files 中 ${p} 的 size 不是非负整数`);
          return;
        }
        if (!isSha(sha)) {
          errors.push(`manifest.uploads.files 中 ${p} 的 sha256 不是 64 位小写十六进制`);
          return;
        }
        upFiles.push({ path: p, size, sha256: sha });
        sum += size;
      });
      if (upFiles.length === up['files'].length) {
        if (upCount >= 0 && upCount !== upFiles.length) {
          errors.push(`manifest.uploads.file_count（${upCount}）与 files 数量（${upFiles.length}）不一致`);
        }
        if (upTotal >= 0 && upTotal !== sum) {
          errors.push(`manifest.uploads.total_bytes（${upTotal}）与 files 大小合计（${sum}）不一致`);
        }
      }
    }
    if (up['skipped'] !== undefined) {
      if (!Array.isArray(up['skipped'])) {
        errors.push('manifest.uploads.skipped 应为数组');
      } else {
        for (const item of up['skipped']) {
          if (isRecord(item) && typeof item['path'] === 'string' && typeof item['reason'] === 'string') {
            upSkipped.push({ path: item['path'], reason: item['reason'] });
          } else {
            errors.push('manifest.uploads.skipped 条目缺少 path/reason');
          }
        }
      }
    }
  }

  // app / schema 段
  const app = raw['app'];
  if (
    !isRecord(app) ||
    typeof app['name'] !== 'string' ||
    app['name'] === '' ||
    typeof app['version'] !== 'string' ||
    app['version'] === ''
  ) {
    errors.push('manifest.app 缺失或缺少 name/version');
  }
  const schema = raw['schema'];
  if (
    !isRecord(schema) ||
    !isNonNegInt(schema['user_version']) ||
    !isNonNegInt(schema['table_count']) ||
    typeof schema['schema_hash'] !== 'string' ||
    !/^[0-9a-f]{64}$/.test(schema['schema_hash'])
  ) {
    errors.push('manifest.schema 缺失或字段非法（user_version/table_count/schema_hash）');
  }

  const structuralOk = errors.length === 0;
  if (!structuralOk) return result(null);

  const appInfo = app as Record<string, unknown>;
  const schemaInfo = schema as Record<string, unknown>;
  const manifest: BackupManifest = {
    tool: BACKUP_TOOL,
    format: BACKUP_FORMAT,
    created_at: raw['created_at'] as string,
    timestamp,
    db: { file: dbFile, size: dbSize, sha256: dbSha },
    uploads: {
      dir: 'uploads',
      source_present: upSourcePresent,
      file_count: upCount,
      total_bytes: upTotal,
      files: upFiles,
      skipped: upSkipped, // 仅作信息记录，不参与校验
    },
    app: { name: appInfo['name'] as string, version: appInfo['version'] as string },
    schema: {
      user_version: schemaInfo['user_version'] as number,
      table_count: schemaInfo['table_count'] as number,
      schema_hash: schemaInfo['schema_hash'] as string,
    },
  };

  // db 文件校验
  const dbPath = join(backupDir, manifest.db.file);
  let dbStat: ReturnType<typeof lstatSync> | null = null;
  if (!isInside(backupDir, dbPath)) {
    errors.push(`数据库备份路径越出备份目录：${manifest.db.file}`);
  } else if (!existsSync(dbPath)) {
    errors.push(`数据库备份文件不存在：${manifest.db.file}`);
  } else {
    try {
      dbStat = lstatSync(dbPath);
    } catch (err) {
      errors.push(`无法读取数据库备份文件：${errText(err)}`);
    }
  }
  if (dbStat) {
    if (dbStat.isSymbolicLink() || !dbStat.isFile()) {
      errors.push(`数据库备份不是常规文件：${manifest.db.file}`);
    } else {
      if (dbStat.size !== manifest.db.size) {
        errors.push(`数据库大小不一致：manifest ${manifest.db.size} 字节，实际 ${dbStat.size} 字节`);
      }
      let actualSha = '';
      try {
        actualSha = sha256File(dbPath);
      } catch (err) {
        errors.push(`无法计算数据库备份 sha256：${errText(err)}`);
      }
      if (actualSha && actualSha !== manifest.db.sha256) {
        errors.push(`数据库 sha256 不一致：文件可能被篡改或损坏（manifest ${manifest.db.sha256}，实际 ${actualSha}）`);
      }
    }
  }

  // uploads 目录校验
  const uploadsBackupDir = join(backupDir, manifest.uploads.dir);
  if (!existsSync(uploadsBackupDir)) {
    errors.push(`uploads 备份目录不存在：${manifest.uploads.dir}`);
  } else {
    let ust: ReturnType<typeof lstatSync> | null = null;
    try {
      ust = lstatSync(uploadsBackupDir);
    } catch (err) {
      errors.push(`无法读取 uploads 备份目录：${errText(err)}`);
    }
    if (ust) {
      if (ust.isSymbolicLink() || !ust.isDirectory()) {
        errors.push(`uploads 备份路径不是普通目录：${manifest.uploads.dir}`);
      } else {
        let walked: VerifyWalk;
        try {
          walked = walkUploadsStrict(uploadsBackupDir);
        } catch (err) {
          errors.push(`无法遍历 uploads 备份目录：${errText(err)}`);
          walked = { files: [], unsafe: [] };
        }
        for (const bad of walked.unsafe) errors.push(`uploads 备份目录含不安全条目：${bad}`);

        const expected = new Map(manifest.uploads.files.map((f) => [f.path, f]));
        const actual = new Map(walked.files.map((f) => [f.rel, f]));
        for (const [p, exp] of expected) {
          const act = actual.get(p);
          if (!act) {
            errors.push(`uploads 缺少文件：${p}`);
            continue;
          }
          let size = act.size;
          let sha = '';
          try {
            const st = lstatSync(act.full);
            if (!st.isFile()) {
              errors.push(`uploads 条目不是常规文件：${p}`);
              continue;
            }
            size = st.size;
            sha = sha256File(act.full);
          } catch (err) {
            errors.push(`无法读取 uploads 文件 ${p}：${errText(err)}`);
            continue;
          }
          if (size !== exp.size) {
            errors.push(`uploads 文件大小不一致：${p}（manifest ${exp.size} 字节，实际 ${size} 字节）`);
          } else if (sha !== exp.sha256) {
            errors.push(`uploads 文件 sha256 不一致：${p}`);
          }
        }
        for (const p of actual.keys()) {
          if (!expected.has(p)) errors.push(`uploads 存在 manifest 未记录的文件：${p}`);
        }
      }
    }
  }

  return result(manifest);
}

// ---------------------------------------------------------------------------
// 恢复演练（只读备份 + 临时目录副本；绝不覆盖线上 DB / uploads）
// ---------------------------------------------------------------------------

/**
 * 恢复演练：先 verifyBackup，再把 db 与 uploads 复制到系统临时目录，打开副本执行
 * PRAGMA integrity_check / PRAGMA foreign_key_check / 关键业务表行数统计，并核对恢复副本的
 * uploads 哈希；结束后清理临时目录。永远不写线上库与线上 uploads。
 *
 * target 可为：备份批次目录、manifest.json 路径、或省略/'latest'（取备份目录最新一份）。
 * options.backupDir 可指定备份目录（默认按 LIFEOS_BACKUP_DIR）。
 */
export function restoreDrill(target?: string | null, options: { backupDir?: string } = {}): DrillReport {
  const createdAt = new Date().toISOString();
  const defaultDir = options.backupDir ? resolve(options.backupDir) : resolveBackupConfig().backupDir;
  const report: DrillReport = {
    ok: false,
    created_at: createdAt,
    backup: { manifest_path: '', backup_dir: defaultDir, timestamp: null, db_file: null },
    verify: { ok: false, errors: [] },
    db: null,
    uploads: null,
    temp_dir_cleaned: true,
    errors: [],
  };

  let picked: string | null = null;
  if (!target || target === 'latest') {
    const items = listBackups(defaultDir);
    const first = items.find((i) => i.valid_manifest) ?? items[0];
    if (first) picked = first.path;
  } else {
    picked = target;
  }
  if (!picked) {
    report.errors.push(`未找到可演练的备份：${defaultDir}`);
    return report;
  }

  const verified = verifyBackup(picked);
  report.backup.manifest_path = verified.manifest_path;
  report.backup.backup_dir = verified.backup_dir;
  report.verify = { ok: verified.ok, errors: [...verified.errors] };
  if (!verified.ok || !verified.manifest) {
    report.errors.push('备份校验未通过，已中止恢复演练');
    report.errors.push(...verified.errors);
    return report;
  }
  const m = verified.manifest;
  report.backup.timestamp = m.timestamp;
  report.backup.db_file = m.db.file;

  const tmp = mkdtempSync(join(tmpdir(), 'lifeos-drill-'));
  try {
    // 1) 数据库副本（只打开这份临时副本）
    const copyDb = join(tmp, m.db.file);
    copyFileSync(join(verified.backup_dir, m.db.file), copyDb);

    // 2) uploads 副本：逐个文件从备份复制到临时目录并重新计算哈希
    const copyUploads = join(tmp, 'uploads');
    mkdirSync(copyUploads, { recursive: true });
    const mismatches: string[] = [];
    let copiedFiles = 0;
    let copiedBytes = 0;
    for (const f of m.uploads.files) {
      if (!isSafeRelPath(f.path)) {
        mismatches.push(`非法相对路径：${f.path}`);
        continue;
      }
      const src = join(verified.backup_dir, m.uploads.dir, ...f.path.split('/'));
      const dst = join(copyUploads, ...f.path.split('/'));
      if (!isInside(copyUploads, dst)) {
        mismatches.push(`路径越界：${f.path}`);
        continue;
      }
      try {
        mkdirSync(dirname(dst), { recursive: true });
        copyFileSync(src, dst);
        const st = statSync(dst);
        const sha = sha256File(dst);
        copiedFiles += 1;
        copiedBytes += st.size;
        if (st.size !== f.size) mismatches.push(`uploads 恢复副本大小不一致：${f.path}（manifest ${f.size}，实际 ${st.size}）`);
        else if (sha !== f.sha256) mismatches.push(`uploads 恢复副本 sha256 不一致：${f.path}`);
      } catch (err) {
        mismatches.push(`复制 uploads 文件失败：${f.path}（${errText(err)}）`);
      }
    }
    if (copiedFiles !== m.uploads.file_count || copiedBytes !== m.uploads.total_bytes) {
      mismatches.push(
        `uploads 恢复副本数量/字节数不一致：期望 ${m.uploads.file_count} 个 / ${m.uploads.total_bytes} 字节，实际 ${copiedFiles} 个 / ${copiedBytes} 字节`,
      );
    }
    report.uploads = {
      file_count: copiedFiles,
      total_bytes: copiedBytes,
      matched: mismatches.length === 0,
      mismatches: [...mismatches],
    };
    if (mismatches.length > 0) report.errors.push(...mismatches.map((x) => `uploads 校验失败：${x}`));

    // 3) 打开副本做完整性检查与关键表行数统计
    const db = new Database(copyDb, { readonly: true, fileMustExist: true });
    try {
      let integrity = '';
      let integrityOk = false;
      let fkRows: Array<Record<string, unknown>> = [];
      const keyTables: DrillKeyTable[] = [];
      const rowCounts: Record<string, number> = {};
      try {
        const rows = db.pragma('integrity_check') as Array<Record<string, unknown>>;
        integrity = rows.map((r) => String(Object.values(r)[0])).join('; ');
        integrityOk = integrity === 'ok';
        fkRows = db.pragma('foreign_key_check') as Array<Record<string, unknown>>;
        for (const name of KEY_TABLES) {
          const found = db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name);
          if (!found) {
            keyTables.push({ name, exists: false, rows: null });
            continue;
          }
          const c = (db.prepare(`SELECT COUNT(*) AS c FROM "${name}"`).get() as { c: number }).c;
          rowCounts[name] = c;
          keyTables.push({ name, exists: true, rows: c });
        }
      } catch (err) {
        report.errors.push(`读取恢复副本失败：${errText(err)}`);
      }
      report.db = {
        integrity_check: integrity,
        integrity_ok: integrityOk,
        foreign_key_check_rows: fkRows.length,
        foreign_key_violations: fkRows,
        row_counts: rowCounts,
        key_tables: keyTables,
        missing_key_tables: keyTables.filter((t) => !t.exists).map((t) => t.name),
      };
      if (!integrityOk) report.errors.push(`恢复副本 integrity_check 未通过：${integrity || '（无输出）'}`);
      if (fkRows.length > 0) report.errors.push(`恢复副本 foreign_key_check 发现 ${fkRows.length} 行外键违例`);
    } finally {
      try {
        db.close();
      } catch {
        /* ignore */
      }
    }

    report.ok =
      report.errors.length === 0 &&
      report.verify.ok &&
      !!report.db &&
      report.db.integrity_ok &&
      report.db.foreign_key_check_rows === 0 &&
      !!report.uploads &&
      report.uploads.matched;
  } catch (err) {
    report.errors.push(`恢复演练失败：${errText(err)}`);
    report.ok = false;
  } finally {
    try {
      rmSync(tmp, { recursive: true, force: true });
      report.temp_dir_cleaned = !existsSync(tmp);
    } catch {
      report.temp_dir_cleaned = false;
    }
  }
  return report;
}

// ---------------------------------------------------------------------------
// 定时计划 / 备份状态（§13.1 V3/V5、§13.4 V7）
// ---------------------------------------------------------------------------

export type BackupScheduleInfo = {
  timezone: string;
  cron: string;
  /** 下一次计划时间的 UTC ISO 字符串 */
  next_run_at: string;
  /** 下一次计划时间的上海本地表示（YYYY-MM-DDTHH:mm:ss+08:00） */
  next_run_local: string;
};

/**
 * 计算下一次每日 03:00（Asia/Shanghai，UTC+8 无夏令时）的计划时间。
 * 显式固定偏移，不依赖宿主机或进程 TZ；与 node-cron 的 { timezone: 'Asia/Shanghai' } 一致。
 */
export function nextScheduledBackup(from: Date = new Date()): BackupScheduleInfo {
  const TZ_OFFSET_MS = 8 * 3600 * 1000;
  const local = new Date(from.getTime() + TZ_OFFSET_MS);
  const y = local.getUTCFullYear();
  const m = local.getUTCMonth();
  const d = local.getUTCDate();
  let nextLocalAsUtcMs = Date.UTC(y, m, d, 3, 0, 0);
  if (local.getTime() >= nextLocalAsUtcMs) nextLocalAsUtcMs = Date.UTC(y, m, d + 1, 3, 0, 0);
  const nextUtc = new Date(nextLocalAsUtcMs - TZ_OFFSET_MS);
  const nl = new Date(nextLocalAsUtcMs);
  const p2 = (n: number): string => String(n).padStart(2, '0');
  return {
    timezone: BACKUP_TIMEZONE,
    cron: BACKUP_CRON,
    next_run_at: nextUtc.toISOString(),
    next_run_local: `${nl.getUTCFullYear()}-${p2(nl.getUTCMonth() + 1)}-${p2(nl.getUTCDate())}T03:00:00+08:00`,
  };
}

export type BackupStatus = {
  timezone: string;
  schedule: string;
  next_run_at: string;
  next_run_local: string;
  effective_keep: number;
  keep_source: KeepSource;
  default_keep: number;
  legacy_default_keep: number;
  db_path: string;
  uploads_dir: string;
  backup_dir: string;
  count: number;
  last_backup: {
    name: string;
    batch: string;
    created_at: string | null;
    verified: boolean;
    valid_manifest: boolean;
    size_bytes: number | null;
    uploads_files: number | null;
    uploads_bytes: number | null;
    path: string | null;
  } | null;
  last_attempt: {
    status: 'ok' | 'error' | null;
    at: string | null;
    success_at: string | null;
    error: string | null;
    success_count: number;
    error_count: number;
  } | null;
};

/**
 * 汇总备份有效配置与最近状态（管理接口 / 诊断接口 / 监控探针用）。
 * verifyLatest=true 时对最新一份执行一次完整 verifyBackup（大小 + sha256）；默认开启。
 */
export function getBackupStatus(
  overrides: Partial<BackupConfig> = {},
  options: { verifyLatest?: boolean; now?: Date } = {},
): BackupStatus {
  const cfg = resolveBackupConfig(overrides);
  let items: BackupListItem[] = [];
  try {
    items = listBackups(cfg.backupDir);
  } catch {
    items = [];
  }
  const latest = items[0] ?? null;
  let verified = latest?.valid_manifest ?? false;
  if (options.verifyLatest !== false && latest && latest.valid_manifest) {
    try {
      verified = verifyBackup(latest.path).ok;
    } catch {
      verified = false;
    }
  }
  const state = readBackupRuntimeState(backupStatePath(cfg));
  const sched = nextScheduledBackup(options.now ?? new Date());
  return {
    timezone: sched.timezone,
    schedule: sched.cron,
    next_run_at: sched.next_run_at,
    next_run_local: sched.next_run_local,
    effective_keep: cfg.keep,
    keep_source: cfg.keepSource,
    default_keep: DEFAULT_BACKUP_KEEP,
    legacy_default_keep: LEGACY_MIN_BACKUP_KEEP,
    db_path: cfg.dbPath,
    uploads_dir: cfg.uploadsDir,
    backup_dir: cfg.backupDir,
    count: items.length,
    last_backup: latest
      ? {
          name: latest.batch,
          batch: latest.batch,
          created_at: latest.created_at,
          verified,
          valid_manifest: latest.valid_manifest,
          size_bytes: latest.db_size,
          uploads_files: latest.uploads_file_count,
          uploads_bytes: latest.uploads_total_bytes,
          path: latest.path,
        }
      : null,
    last_attempt: state
      ? {
          status: state.last_status,
          at: state.last_run_at,
          success_at: state.last_success_at,
          error: state.last_error,
          success_count: state.success_count,
          error_count: state.error_count,
        }
      : null,
  };
}
