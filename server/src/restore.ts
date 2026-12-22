/**
 * LifeOS 数据恢复脚本（数据可靠性 + v1.6 §13.1 V1）
 * ---------------------------------------------------------------------------
 * 从备份恢复数据库与 uploads 附件目录。只在服务进程已停止时运行：
 *
 *   node dist/restore.js --backup <备份> [--db <目标 lifeos.db>] [--data-dir <数据目录>]
 *                        [--uploads-dir <目录>] [--uploads-archive <xxx-uploads.tar.gz>]
 *                        [--force] [--skip-uploads|--db-only] [--no-keep-old] [--dry-run]
 *
 * 「备份」支持全部新旧格式：
 *   1) backupDbWithInfo() 产出的 `lifeos-*.db` 快照 + 同戳 `lifeos-*-uploads.tar.gz`
 *      （也可用 --uploads-archive 显式指定）；旧格式缺 uploads 归档时保持兼容：给出警告并只恢复数据库；
 *   2) packBackupBundle() 产出的单文件 `lifeos-backup-*.tar.gz`（内含 lifeos.db 与 uploads/...）；
 *   3) 定时任务/backup-run 生成的批次目录 `lifeos-YYYYMMDD-HHMMSS/`（也可直接传其中的 manifest.json）：
 *      复用 verifyBackup 校验 manifest 工具/格式/版本、文件路径（拒绝绝对路径、..、符号链接等）、
 *      大小与 SHA-256；批次缺少 uploads 或附件不完整时整套恢复失败，只有显式 --skip-uploads / --db-only
 *      才跳过 uploads 校验并只恢复数据库。
 *
 * 行为：
 *   - 恢复前校验备份库 PRAGMA integrity_check、关键表（至少含 members）与附件数量/字节；
 *     归档/批次条目路径校验（拒绝绝对路径、..、符号链接/硬链接）；
 *   - 数据库与 uploads 一起写入目标目录下的暂存路径，校验通过后再替换；
 *   - 目标库已存在时必须带 --force；旧库（连同 -wal/-shm）与旧 uploads 目录会改名保留为
 *     `*.pre-restore-<时间戳>`，不直接删除（--no-keep-old 时不保留）；
 *   - 替换后复验 integrity_check，任一步失败成对回滚旧库与旧 uploads；
 *   - 单元/脚本可直接 import 本模块的 parseRestoreArgs / restoreBackup / runRestoreCli（导入时不自动执行）。
 *
 * 默认目标路径取 env.LIFEOS_DB_PATH > env.DB_PATH（缺省 ./data/lifeos.db），uploads 默认取
 * env.LIFEOS_UPLOADS_DIR > env.UPLOAD_DIR > 目标库同级 uploads。
 * 退出码：0 成功；1 校验/执行失败；2 参数错误。
 */
import Database from 'better-sqlite3';
import {
  closeSync,
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { gunzipSync } from 'node:zlib';
import { env } from './config.js';
import { KEY_TABLES, sha256File, verifyBackup, type BackupManifest } from './lib/backup.js';

// ---------------------------------------------------------------------------
// 参数
// ---------------------------------------------------------------------------
export interface RestoreOptions {
  backup: string;
  targetDb: string;
  uploadsDir: string;
  uploadsArchive: string | null;
  force: boolean;
  skipUploads: boolean;
  keepOld: boolean;
  dryRun: boolean;
}

export interface RestoreLogger {
  log: (message: string) => void;
  warn: (message: string) => void;
}

export interface RestoreKeyTable {
  name: string;
  rows: number | null;
}

export interface RestoreResult {
  ok: boolean;
  dry_run: boolean;
  format: 'db' | 'bundle' | 'batch';
  backup: string;
  target_db: string;
  uploads_dir: string;
  uploads_restored: boolean;
  uploads_files: number;
  uploads_bytes: number;
  tables: number;
  key_tables: RestoreKeyTable[];
  missing_key_tables: string[];
  foreign_key_violations: number;
  warnings: string[];
  old_db_kept: string | null;
  old_uploads_kept: string | null;
}

const USAGE = [
  '用法:',
  '  node dist/restore.js --backup <lifeos-*.db | lifeos-backup-*.tar.gz | 批次目录> [选项]',
  '',
  '选项:',
  '  --backup <path>           必填。数据库快照（.db）、打包备份（.tar.gz）或调度批次目录（lifeos-YYYYMMDD-HHMMSS）',
  '  --db <file>               目标数据库路径，默认取环境变量 LIFEOS_DB_PATH / DB_PATH（缺省 ./data/lifeos.db）',
  '  --data-dir <dir>          数据目录；等价于 --db <dir>/lifeos.db 且默认 uploads 为 <dir>/uploads',
  '  --uploads-dir <dir>       uploads 恢复目标目录，默认是目标库同级的 uploads 目录（或 LIFEOS_UPLOADS_DIR）',
  '  --uploads-archive <file>  .db 快照配套的 uploads 归档（默认找 <快照去 .db>-uploads.tar.gz）',
  '  --skip-uploads            只恢复数据库，不碰 uploads 目录（批次目录同时跳过 uploads 校验）',
  '  --db-only                 --skip-uploads 的等价别名',
  '  --force                   目标库已存在时允许覆盖（旧文件会改名保留，不直接删除）',
  '  --no-keep-old             不保留 pre-restore 旧库/旧 uploads（默认保留）',
  '  --dry-run                 只校验备份并打印将要做什么，不改动任何目标文件',
  '  -h, --help                显示本帮助',
  '',
  '重要：请先停止 LifeOS 服务进程（含 Docker 容器）再执行本脚本。',
].join('\n');

export class RestoreError extends Error {}

function fail(message: string): never {
  throw new RestoreError(message);
}

function errText(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

function envNonEmpty(name: string): string | undefined {
  const v = process.env[name];
  if (v === undefined) return undefined;
  const t = v.trim();
  return t === '' ? undefined : t;
}

/** CLI/测试/脚本共用的参数解析；返回 'help' 或正式选项。参数非法抛 RestoreError（CLI 退出码 2）。 */
export function parseRestoreArgs(argv: string[]): RestoreOptions | 'help' {
  let backup: string | null = null;
  let db: string | null = null;
  let dataDir: string | null = null;
  let uploadsDir: string | null = null;
  let uploadsArchive: string | null = null;
  let force = false;
  let skipUploads = false;
  let keepOld = true;
  let dryRun = false;

  const needValue = (i: number, flag: string): string => {
    const v = argv[++i];
    if (v === undefined || v.startsWith('--')) fail(`参数 ${flag} 缺少取值\n\n${USAGE}`);
    return v;
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    switch (arg) {
      case '-h':
      case '--help':
        return 'help';
      case '--backup':
        backup = needValue(i, arg);
        i++;
        break;
      case '--db':
        db = needValue(i, arg);
        i++;
        break;
      case '--data-dir':
        dataDir = needValue(i, arg);
        i++;
        break;
      case '--uploads-dir':
        uploadsDir = needValue(i, arg);
        i++;
        break;
      case '--uploads-archive':
        uploadsArchive = needValue(i, arg);
        i++;
        break;
      case '--force':
        force = true;
        break;
      case '--skip-uploads':
      case '--db-only':
        skipUploads = true;
        break;
      case '--no-keep-old':
        keepOld = false;
        break;
      case '--dry-run':
        dryRun = true;
        break;
      default:
        fail(`未知参数 ${arg}\n\n${USAGE}`);
    }
  }
  if (!backup) fail(`缺少必填参数 --backup\n\n${USAGE}`);
  if (db && dataDir) fail('--db 与 --data-dir 不能同时指定');

  const defaultDb = envNonEmpty('LIFEOS_DB_PATH') ?? envNonEmpty('DB_PATH') ?? env.DB_PATH;
  const targetDb = resolve(db ?? (dataDir ? join(dataDir, 'lifeos.db') : defaultDb));
  const defaultUploadsEnv = envNonEmpty('LIFEOS_UPLOADS_DIR') ?? envNonEmpty('UPLOAD_DIR');
  // --uploads-dir 显式指定优先；--data-dir 显式指定时默认 <data-dir>/uploads（与环境变量无关）；
  // 其余情况默认 LIFEOS_UPLOADS_DIR > UPLOAD_DIR > 目标库同级的 uploads。
  const defaultUploads = dataDir ? join(dataDir, 'uploads') : (defaultUploadsEnv ?? join(dirname(targetDb), 'uploads'));
  const targetUploadsDir = resolve(uploadsDir ?? defaultUploads);
  const targetUploadsArchive = uploadsArchive ? resolve(uploadsArchive) : null;
  if (skipUploads && targetUploadsArchive) fail('--skip-uploads 与 --uploads-archive 不能同时指定');
  return {
    backup: resolve(backup),
    targetDb,
    uploadsDir: targetUploadsDir,
    uploadsArchive: targetUploadsArchive,
    force,
    skipUploads,
    keepOld,
    dryRun,
  };
}

// ---------------------------------------------------------------------------
// tar / gzip 读取（只支持普通文件与目录条目；拒绝链接类条目）
// ---------------------------------------------------------------------------
interface TarEntry {
  name: string;
  type: 'file' | 'dir';
  data: Buffer;
}

function isGzip(buf: Buffer): boolean {
  return buf.length >= 2 && buf[0] === 0x1f && buf[1] === 0x8b;
}

function cstr(buf: Buffer, start: number, len: number): string {
  const slice = buf.subarray(start, start + len);
  const end = slice.indexOf(0);
  return (end === -1 ? slice : slice.subarray(0, end)).toString('utf8');
}

function parsePax(data: Buffer, out: Record<string, string>): void {
  let off = 0;
  while (off < data.length) {
    const space = data.indexOf(0x20, off);
    if (space === -1) break;
    const len = parseInt(data.subarray(off, space).toString('ascii'), 10);
    if (!Number.isFinite(len) || len <= 0) break;
    const record = data.subarray(space + 1, off + len).toString('utf8').replace(/\n$/, '');
    const eq = record.indexOf('=');
    if (eq > 0) out[record.slice(0, eq)] = record.slice(eq + 1);
    off += len;
  }
}

/** 解析 POSIX ustar（含 PAX 扩展头）tar；gzip 外层由调用方先解开。 */
function parseTar(tar: Buffer): TarEntry[] {
  if (tar.length < 1024 || tar.length % 512 !== 0) {
    fail(`tar 结构不完整或尺寸非法（${tar.length} 字节）`);
  }
  const out: TarEntry[] = [];
  let off = 0;
  let paxPath: string | null = null;
  let longName: string | null = null;
  while (off + 512 <= tar.length) {
    const header = tar.subarray(off, off + 512);
    if (header.every((b) => b === 0)) break;
    const rawName = cstr(header, 0, 100);
    const sizeField = cstr(header, 124, 12).trim();
    if (sizeField.length > 0 && (sizeField.charCodeAt(0) & 0x80) !== 0) {
      fail('tar 条目使用了不支持的 base-256 尺寸编码');
    }
    const size = sizeField ? parseInt(sizeField, 8) : 0;
    if (!Number.isFinite(size) || size < 0) fail(`tar 条目尺寸非法：${rawName}`);
    const typeflag = String.fromCharCode(header[156] === 0 ? 0x30 : header[156]!);
    const prefix = cstr(header, 345, 155);
    let name = prefix ? `${prefix}/${rawName}` : rawName;
    const dataStart = off + 512;
    const dataEnd = dataStart + size;
    if (dataEnd > tar.length) fail(`tar 条目被截断：${name}`);
    const data = tar.subarray(dataStart, dataEnd);
    off = dataStart + Math.ceil(size / 512) * 512;

    if (typeflag === 'x' || typeflag === 'g') {
      const pax: Record<string, string> = {};
      parsePax(data, pax);
      if (typeflag === 'x' && pax['path']) paxPath = pax['path'];
      continue;
    }
    if (typeflag === 'L') {
      longName = data.toString('utf8').replace(/\0+$/, '');
      continue;
    }
    if (typeflag === 'K') continue; // GNU long linkname
    if (paxPath !== null) {
      name = paxPath;
      paxPath = null;
    } else if (longName !== null) {
      name = longName;
      longName = null;
    }
    if (typeflag === '0' || typeflag === '\0' || typeflag === '7') {
      out.push({ name, type: 'file', data: Buffer.from(data) });
    } else if (typeflag === '5') {
      out.push({ name, type: 'dir', data: Buffer.alloc(0) });
    } else if (typeflag === '1' || typeflag === '2') {
      fail(`备份归档包含链接条目（不支持，出于安全拒绝）：${name}`);
    }
    // 其余元数据类条目（如 'g' 之外的 'V' 卷标）忽略
  }
  return out;
}

/** 校验归档内相对路径：禁止绝对路径、反斜杠、NUL 与 `..` 段。 */
function safeRelPath(entryName: string, allowedPrefixes: string[]): string {
  const cleaned = entryName.replace(/^\.\//, '');
  if (cleaned.includes('\0') || cleaned.includes('\\')) fail(`归档条目路径非法：${entryName}`);
  if (cleaned.startsWith('/')) fail(`归档条目使用了绝对路径：${entryName}`);
  const parts = cleaned.split('/').filter((p) => p.length > 0 && p !== '.');
  if (parts.length === 0 || parts.some((p) => p === '..')) fail(`归档条目路径非法：${entryName}`);
  for (const prefix of allowedPrefixes) {
    if (cleaned === prefix || cleaned.startsWith(prefix.endsWith('/') ? prefix : `${prefix}/`)) return cleaned;
  }
  fail(`归档条目不在允许的路径下：${entryName}`);
}

// ---------------------------------------------------------------------------
// 备份检查
// ---------------------------------------------------------------------------
function sqliteHeaderOk(buf: Buffer): boolean {
  return buf.length >= 16 && buf.subarray(0, 16).toString('latin1') === 'SQLite format 3\u0000';
}

interface SqliteInspection {
  ok: true;
  tables: number;
  key_tables: RestoreKeyTable[];
  missing_key_tables: string[];
  foreign_key_violations: number;
}

function inspectSqlite(
  path: string,
  label: string,
): SqliteInspection | { ok: false; detail: string } {
  let db: Database.Database | null = null;
  try {
    db = new Database(path, { readonly: true, fileMustExist: true });
    const raw = db.pragma('integrity_check') as Array<Record<string, unknown>>;
    const lines = raw.map((r) => String(Object.values(r)[0]));
    if (lines.length !== 1 || lines[0] !== 'ok') {
      return { ok: false, detail: `${label} integrity_check 未通过：${lines.slice(0, 5).join('; ')}` };
    }
    const tables = (db.prepare("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table'").get() as { n: number }).n;
    const keyTables: RestoreKeyTable[] = [];
    for (const name of KEY_TABLES) {
      const found = db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(name);
      if (!found) {
        keyTables.push({ name, rows: null });
        continue;
      }
      const c = (db.prepare(`SELECT COUNT(*) AS c FROM "${name}"`).get() as { c: number }).c;
      keyTables.push({ name, rows: Number(c) || 0 });
    }
    let fkRows = 0;
    try {
      fkRows = (db.pragma('foreign_key_check') as unknown[]).length;
    } catch {
      fkRows = 0; // 旧库/非 LifeOS 库可能不支持，仅提示
    }
    return {
      ok: true,
      tables,
      key_tables: keyTables,
      missing_key_tables: keyTables.filter((t) => t.rows === null).map((t) => t.name),
      foreign_key_violations: fkRows,
    };
  } catch (err) {
    return { ok: false, detail: `${label} 无法作为 SQLite 打开：${errText(err)}` };
  } finally {
    db?.close();
  }
}

interface UploadsArchiveEntry {
  rel: string;
  data: Buffer;
}

/**
 * 解析 uploads tar（已 gunzip 的 tar buffer），条目必须位于 uploads/ 下。
 * allowDbEntry=true 用于单文件打包备份：允许顶层的 lifeos.db 条目（数据库本体单独取出）。
 */
function collectUploadsEntries(tar: Buffer, allowDbEntry = false): UploadsArchiveEntry[] {
  const entries: UploadsArchiveEntry[] = [];
  for (const e of parseTar(tar)) {
    const cleaned = e.name.replace(/^\.\//, '');
    if (allowDbEntry && cleaned === 'lifeos.db') continue;
    if (cleaned === 'uploads' || cleaned === 'uploads/') continue;
    safeRelPath(e.name, ['uploads']);
    const rel = cleaned.replace(/^uploads\//, '');
    if (e.type === 'file') entries.push({ rel, data: e.data });
  }
  return entries;
}

function readBackupUploadsArchive(archivePath: string): UploadsArchiveEntry[] {
  const raw = readFileSync(archivePath);
  if (!isGzip(raw)) fail(`uploads 归档不是 gzip 文件：${archivePath}`);
  let tar: Buffer;
  try {
    tar = gunzipSync(raw);
  } catch (err) {
    fail(`uploads 归档解压失败：${archivePath}（${errText(err)}）`);
  }
  return collectUploadsEntries(tar);
}

// ---------------------------------------------------------------------------
// uploads 来源计划（归档内存条目 或 批次目录）
// ---------------------------------------------------------------------------
type UploadsPlan =
  | { kind: 'entries'; label: string; entries: UploadsArchiveEntry[] }
  | {
      kind: 'dir';
      label: string;
      sourceDir: string;
      expectedCount: number;
      expectedBytes: number;
    };

// ---------------------------------------------------------------------------
// 恢复主流程
// ---------------------------------------------------------------------------
interface RestoreSource {
  format: 'db' | 'bundle' | 'batch';
  display: string;
  dbSourcePath: string | null;
  dbSourceBytes: Buffer | null;
  uploadsPlan: UploadsPlan | null;
  warnings: string[];
  manifestDbSha?: string;
  manifestDbSize?: number;
}

/**
 * 可编程恢复入口：成功返回结果并抛 RestoreError 表示失败（失败前已回滚目标）。
 * 不调用 process.exit，不修改 argv。
 */
export function restoreBackup(opts: RestoreOptions, logger: RestoreLogger = console): RestoreResult {
  if (!existsSync(opts.backup)) fail(`备份文件不存在：${opts.backup}`);
  const st = lstatSync(opts.backup);
  const isManifestPath = st.isFile() && basename(opts.backup).toLowerCase() === 'manifest.json';
  if (st.isDirectory() || isManifestPath) {
    return restoreBatch(opts, logger);
  }
  if (!st.isFile()) fail(`备份路径既不是文件也不是批次目录：${opts.backup}`);

  const backupSize = st.size;
  const backupRaw = readFileSync(opts.backup);
  const backupIsBundle = isGzip(backupRaw);
  if (!backupIsBundle && !sqliteHeaderOk(backupRaw)) {
    fail(`无法识别的备份格式（既不是 SQLite 快照也不是 tar.gz 打包备份）：${opts.backup}`);
  }
  logger.log(
    `[restore] 备份：${opts.backup}（${backupSize} 字节，${backupIsBundle ? '打包备份 tar.gz' : 'SQLite 快照'}）`,
  );
  logger.log(`[restore] 目标库：${opts.targetDb}`);
  logger.log(`[restore] 目标 uploads：${opts.skipUploads ? '（--skip-uploads，不恢复）' : opts.uploadsDir}`);

  const warnings: string[] = [];
  let dbSourcePath: string | null = null;
  let dbSourceBytes: Buffer | null = null;
  let uploadsPlan: UploadsPlan | null = null;

  if (backupIsBundle) {
    let tar: Buffer;
    try {
      tar = gunzipSync(backupRaw);
    } catch (err) {
      fail(`打包备份解压失败：${errText(err)}`);
    }
    const entries = parseTar(tar);
    const dbEntries = entries.filter((e) => e.type === 'file' && (e.name === 'lifeos.db' || e.name === './lifeos.db'));
    if (dbEntries.length !== 1) fail('打包备份里应恰好包含一个 lifeos.db');
    dbSourceBytes = dbEntries[0]!.data;
    const uploadsEntries = collectUploadsEntries(tar, true);
    if (!opts.skipUploads) {
      uploadsPlan = {
        kind: 'entries',
        label: uploadsEntries.length > 0 ? '打包备份内 uploads/' : '打包备份内 uploads/（空）',
        entries: uploadsEntries,
      };
    }
  } else {
    if (!sqliteHeaderOk(backupRaw)) fail('快照文件不是 SQLite 数据库');
    dbSourcePath = opts.backup;
    if (!opts.skipUploads) {
      const archivePath = opts.uploadsArchive ?? opts.backup.replace(/\.db$/i, '') + '-uploads.tar.gz';
      if (existsSync(archivePath)) {
        uploadsPlan = { kind: 'entries', label: archivePath, entries: readBackupUploadsArchive(archivePath) };
      } else if (opts.uploadsArchive) {
        fail(`指定的 uploads 归档不存在：${opts.uploadsArchive}`);
      } else {
        const message = `未找到 uploads 归档 ${archivePath}；本次只恢复数据库，现有 uploads 保持不变。`;
        warnings.push(message);
        logger.warn(`[restore] 警告：${message}`);
      }
    }
  }

  return finishRestore(opts, logger, {
    format: backupIsBundle ? 'bundle' : 'db',
    display: opts.backup,
    dbSourcePath,
    dbSourceBytes,
    uploadsPlan,
    warnings,
  });
}

function restoreBatch(opts: RestoreOptions, logger: RestoreLogger): RestoreResult {
  if (opts.uploadsArchive) fail('批次目录备份不支持 --uploads-archive（uploads 已包含在批次目录内）');
  const isDir = lstatSync(opts.backup).isDirectory();
  const batchDir = isDir ? opts.backup : dirname(opts.backup);
  logger.log(`[restore] 备份：${batchDir}（调度批次目录）`);
  logger.log(`[restore] 目标库：${opts.targetDb}`);
  logger.log(`[restore] 目标 uploads：${opts.skipUploads ? '（--skip-uploads/--db-only，不恢复）' : opts.uploadsDir}`);

  // 复用 verifyBackup：manifest 工具/格式/版本、文件路径（拒绝绝对路径/.. /符号链接/硬链接）、大小、SHA-256
  const verified = verifyBackup(batchDir);
  let manifest: BackupManifest | null = verified.manifest;
  const warnings: string[] = [];
  if (opts.skipUploads) {
    if (!manifest) {
      fail(`批次目录校验未通过（verifyBackup）：\n          - ${verified.errors.join('\n          - ')}`);
    }
    const dbErrors = verified.errors.filter((e) => !e.toLowerCase().includes('uploads'));
    if (dbErrors.length > 0) {
      fail(`批次目录校验未通过（verifyBackup）：\n          - ${dbErrors.join('\n          - ')}`);
    }
    if (!verified.ok) {
      const msg = '--skip-uploads/--db-only：已跳过 uploads 校验与恢复，现有 uploads 保持不变。';
      warnings.push(msg);
      logger.warn(`[restore] 警告：${msg}`);
    }
  } else if (!verified.ok || !manifest) {
    fail(`批次目录校验未通过（verifyBackup）：\n          - ${verified.errors.join('\n          - ')}`);
  }
  const m = manifest!;
  logger.log(
    `[restore] 批次 manifest 校验通过：tool=${m.tool} format=${m.format} app=${m.app.name}@${m.app.version} schema_v=${m.schema.user_version}`,
  );

  const dbSourcePath = join(batchDir, m.db.file);
  let uploadsPlan: UploadsPlan | null = null;
  if (!opts.skipUploads) {
    uploadsPlan = {
      kind: 'dir',
      label: `${batchDir}${'/'}uploads/（manifest 记录 ${m.uploads.file_count} 个 / ${m.uploads.total_bytes} 字节）`,
      sourceDir: join(batchDir, m.uploads.dir),
      expectedCount: m.uploads.file_count,
      expectedBytes: m.uploads.total_bytes,
    };
  }
  return finishRestore(opts, logger, {
    format: 'batch',
    display: batchDir,
    dbSourcePath,
    dbSourceBytes: null,
    uploadsPlan,
    warnings,
    manifestDbSha: m.db.sha256,
    manifestDbSize: m.db.size,
  });
}

/** 逐文件复制批次 uploads 到暂存目录（不跟随 symlink；verifyBackup 已确认无链接/多余条目） */
function stageUploadsDir(
  sourceDir: string,
  destDir: string,
): { files: number; bytes: number } {
  let files = 0;
  let bytes = 0;
  let srcStat: ReturnType<typeof lstatSync>;
  try {
    srcStat = lstatSync(sourceDir);
  } catch {
    fail(`uploads 批次源目录不存在：${sourceDir}`);
  }
  if (srcStat.isSymbolicLink() || !srcStat.isDirectory()) {
    fail(`uploads 批次源路径不是普通目录：${sourceDir}`);
  }
  const walk = (dir: string, relPrefix: string): void => {
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const from = join(dir, ent.name);
      const rel = relPrefix ? `${relPrefix}/${ent.name}` : ent.name;
      const st2 = lstatSync(from);
      if (st2.isSymbolicLink()) fail(`uploads 批次含符号链接条目（不支持）：${rel}`);
      if (st2.isDirectory()) {
        walk(from, rel);
        continue;
      }
      if (!st2.isFile()) fail(`uploads 批次含非常规文件（不支持）：${rel}`);
      const to = join(destDir, ...rel.split('/'));
      mkdirSync(dirname(to), { recursive: true });
      copyFileSync(from, to);
      const copied = statSync(to);
      files += 1;
      bytes += copied.size;
    }
  };
  walk(sourceDir, '');
  return { files, bytes };
}

function finishRestore(opts: RestoreOptions, logger: RestoreLogger, src: RestoreSource): RestoreResult {
  const targetDir = dirname(opts.targetDb);
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const stagingDir = join(targetDir, `.lifeos-restore-${process.pid}-${Date.now()}`);
  const warnings = [...src.warnings];

  try {
    // ---- 1. 备份校验（全部在触碰目标之前完成） ----
    let check: ReturnType<typeof inspectSqlite>;
    let probePath: string | null = null;
    if (src.dbSourcePath) {
      check = inspectSqlite(src.dbSourcePath, '备份库');
    } else {
      mkdirSync(stagingDir, { recursive: true });
      probePath = join(stagingDir, 'probe.db');
      writeFileSync(probePath, src.dbSourceBytes!);
      if (src.manifestDbSize !== undefined && src.manifestDbSize !== statSync(probePath).size) {
        fail(`备份数据库大小与 manifest 不一致（manifest ${src.manifestDbSize}，实际 ${statSync(probePath).size}）`);
      }
      if (src.manifestDbSha !== undefined && sha256File(probePath) !== src.manifestDbSha) {
        fail('备份数据库 sha256 与 manifest 不一致（文件可能被篡改或损坏）');
      }
      check = inspectSqlite(probePath, '备份库');
    }
    if (!check.ok) fail(check.detail);
    if (check.missing_key_tables.includes('members')) {
      fail('备份库缺少关键表 members（不是有效的 LifeOS 数据库），已拒绝恢复');
    }
    logger.log(`[restore] 备份库 integrity_check 通过（${check.tables} 张表）`);
    const presentKeyTables = check.key_tables.filter((t) => t.rows !== null);
    const keySummary = presentKeyTables
      .slice(0, 6)
      .map((t) => `${t.name}=${t.rows}`)
      .join(', ');
    logger.log(
      `[restore] 关键表检查：${presentKeyTables.length}/${KEY_TABLES.length} 张存在${keySummary ? `（${keySummary}）` : ''}` +
        (check.missing_key_tables.length > 0 ? `；旧库缺少：${check.missing_key_tables.join(', ')}` : ''),
    );
    if (check.foreign_key_violations > 0) {
      const msg = `备份库 foreign_key_check 发现 ${check.foreign_key_violations} 行违例（仅提示，不阻止恢复）`;
      warnings.push(msg);
      logger.warn(`[restore] 警告：${msg}`);
    }

    let uploadsFiles = 0;
    let uploadsBytes = 0;
    const willRestoreUploads = !opts.skipUploads && src.uploadsPlan !== null;
    if (willRestoreUploads && src.uploadsPlan) {
      if (src.uploadsPlan.kind === 'entries') {
        uploadsFiles = src.uploadsPlan.entries.length;
        uploadsBytes = src.uploadsPlan.entries.reduce((sum, e) => sum + e.data.length, 0);
        logger.log(
          `[restore] uploads 归档校验通过：${src.uploadsPlan.label}，${uploadsFiles} 个文件 / ${uploadsBytes} 字节`,
        );
      } else {
        uploadsFiles = src.uploadsPlan.expectedCount;
        uploadsBytes = src.uploadsPlan.expectedBytes;
        logger.log(
          `[restore] uploads 批次校验通过：${src.uploadsPlan.label}`,
        );
      }
    }

    // 目标冲突与运行态提示
    if (existsSync(opts.targetDb) && !opts.force) {
      fail(`目标库已存在：${opts.targetDb}\n         服务停止后使用 --force 覆盖（旧库会改名保留为 *.pre-restore-${stamp}）`);
    }
    for (const suffix of ['-wal', '-shm']) {
      if (existsSync(`${opts.targetDb}${suffix}`) && statSync(`${opts.targetDb}${suffix}`).size > 0 && !opts.force) {
        fail(`目标库存在 ${suffix} 文件（${opts.targetDb}${suffix}）；若服务仍在运行请先停止，确认后再带 --force 重试`);
      }
    }
    const oldDb = `${opts.targetDb}.pre-restore-${stamp}`;
    const oldUploads = `${opts.uploadsDir}.pre-restore-${stamp}`;
    const dbPlanLabel =
      src.format === 'bundle' ? 'bundle 内 lifeos.db' : src.format === 'batch' ? `批次内 ${basename(src.display)}` : opts.backup;

    const baseResult = (): RestoreResult => ({
      ok: true,
      dry_run: opts.dryRun,
      format: src.format,
      backup: opts.backup,
      target_db: opts.targetDb,
      uploads_dir: opts.uploadsDir,
      uploads_restored: false,
      uploads_files: 0,
      uploads_bytes: 0,
      tables: check.tables,
      key_tables: check.key_tables,
      missing_key_tables: check.missing_key_tables,
      foreign_key_violations: check.foreign_key_violations,
      warnings,
      old_db_kept: null,
      old_uploads_kept: null,
    });

    if (opts.dryRun) {
      logger.log('[restore] --dry-run：校验全部通过，未做任何改动。计划：');
      logger.log(`  - 数据库：${dbPlanLabel} → ${opts.targetDb}`);
      if (existsSync(opts.targetDb)) {
        logger.log(`    ${opts.force ? '旧库将改名保留' : '目标已存在（正式执行需 --force）'}：${oldDb}`);
      }
      if (willRestoreUploads) {
        const label = src.uploadsPlan!.label;
        logger.log(
          `  - uploads：${label} → ${opts.uploadsDir}（${uploadsFiles} 个文件${src.uploadsPlan!.kind === 'entries' ? ` / ${uploadsBytes} 字节` : ''}）`,
        );
        if (existsSync(opts.uploadsDir)) {
          logger.log(`    ${opts.keepOld ? '旧目录将改名保留' : '旧目录将被删除（--no-keep-old）'}：${oldUploads}`);
        }
      } else {
        logger.log('  - uploads：不恢复（现有 uploads 保持不变）');
      }
      return baseResult();
    }

    // ---- 2. 在目标目录暂存新文件（数据库与 uploads 一起暂存、校验后再替换） ----
    mkdirSync(targetDir, { recursive: true });
    mkdirSync(stagingDir, { recursive: true });
    if (probePath && existsSync(probePath)) rmSync(probePath, { force: true });
    const stagedDb = join(stagingDir, 'lifeos.db');
    if (src.dbSourcePath) {
      copyFileSync(src.dbSourcePath, stagedDb);
      if (src.format === 'batch') {
        const copiedSize = statSync(stagedDb).size;
        if (src.manifestDbSize !== undefined && copiedSize !== src.manifestDbSize) {
          fail(`暂存的数据库副本大小与 manifest 不一致（manifest ${src.manifestDbSize}，实际 ${copiedSize}）`);
        }
        if (src.manifestDbSha && sha256File(stagedDb) !== src.manifestDbSha) {
          fail('暂存的数据库副本 sha256 与 manifest 不一致（备份可能在校验后被修改）');
        }
      }
    } else {
      writeFileSync(stagedDb, src.dbSourceBytes!);
    }
    const stagedCheck = inspectSqlite(stagedDb, '暂存备份库');
    if (!stagedCheck.ok) fail(stagedCheck.detail);

    let stagedUploadsDir: string | null = null;
    if (willRestoreUploads && src.uploadsPlan) {
      stagedUploadsDir = join(stagingDir, 'uploads');
      mkdirSync(stagedUploadsDir, { recursive: true });
      if (src.uploadsPlan.kind === 'entries') {
        for (const entry of src.uploadsPlan.entries) {
          const dest = join(stagedUploadsDir, ...entry.rel.split('/'));
          mkdirSync(dirname(dest), { recursive: true });
          writeFileSync(dest, entry.data);
        }
        uploadsFiles = src.uploadsPlan.entries.length;
        uploadsBytes = src.uploadsPlan.entries.reduce((sum, e) => sum + e.data.length, 0);
      } else {
        const copied = stageUploadsDir(src.uploadsPlan.sourceDir, stagedUploadsDir);
        if (copied.files !== src.uploadsPlan.expectedCount || copied.bytes !== src.uploadsPlan.expectedBytes) {
          fail(
            `uploads 附件数量/字节与 manifest 不一致：期望 ${src.uploadsPlan.expectedCount} 个 / ${src.uploadsPlan.expectedBytes} 字节，` +
              `暂存得到 ${copied.files} 个 / ${copied.bytes} 字节`,
          );
        }
        uploadsFiles = copied.files;
        uploadsBytes = copied.bytes;
      }
    }

    // ---- 3. 替换目标（失败则成对回滚数据库与 uploads） ----
    const swapped: SwapState = {
      oldDbMoved: false,
      walMoved: false,
      shmMoved: false,
      dbPlaced: false,
      oldUploadsMoved: false,
      uploadsPlaced: false,
    };
    const moveIfExists = (from: string, to: string): boolean => {
      if (!existsSync(from)) return false;
      renameSync(from, to);
      return true;
    };
    try {
      if (existsSync(opts.targetDb)) {
        swapped.oldDbMoved = moveIfExists(opts.targetDb, oldDb);
      }
      swapped.walMoved = moveIfExists(`${opts.targetDb}-wal`, `${oldDb}-wal`);
      swapped.shmMoved = moveIfExists(`${opts.targetDb}-shm`, `${oldDb}-shm`);
      renameSync(stagedDb, opts.targetDb);
      swapped.dbPlaced = true;

      if (willRestoreUploads && stagedUploadsDir) {
        swapped.oldUploadsMoved = moveIfExists(opts.uploadsDir, oldUploads);
        renameSync(stagedUploadsDir, opts.uploadsDir);
        swapped.uploadsPlaced = true;
      }
    } catch (err) {
      rollback(swapped, opts.targetDb, oldDb, opts.uploadsDir, oldUploads);
      throw err;
    }

    // ---- 4. 恢复后复验；失败自动回滚 ----
    const after = inspectSqlite(opts.targetDb, '恢复后的目标库');
    if (!after.ok) {
      rollback(swapped, opts.targetDb, oldDb, opts.uploadsDir, oldUploads);
      fail(`${after.detail}；已回滚到恢复前状态`);
    }

    // 恢复已通过复验：--no-keep-old 时再清理改名保留的旧库/旧 uploads（失败时清理是宽松的，仅告警）
    if (!opts.keepOld) {
      const drop = (fn: () => void): void => {
        try {
          fn();
        } catch (err) {
          logger.warn(`[restore] 警告：清理旧文件失败：${errText(err)}`);
        }
      };
      if (swapped.oldDbMoved) {
        drop(() => rmSync(oldDb, { force: true }));
        swapped.oldDbMoved = false;
      }
      if (swapped.walMoved) {
        drop(() => rmSync(`${oldDb}-wal`, { force: true }));
        swapped.walMoved = false;
      }
      if (swapped.shmMoved) {
        drop(() => rmSync(`${oldDb}-shm`, { force: true }));
        swapped.shmMoved = false;
      }
      if (swapped.oldUploadsMoved) {
        drop(() => rmSync(oldUploads, { recursive: true, force: true }));
        swapped.oldUploadsMoved = false;
      }
    }

    logger.log('[restore] 恢复完成：');
    logger.log(`  - 数据库：${opts.targetDb}（integrity_check ok，${after.tables} 张表）`);
    if (swapped.uploadsPlaced) {
      logger.log(`  - uploads：${opts.uploadsDir}（${uploadsFiles} 个文件 / ${uploadsBytes} 字节）`);
    } else {
      logger.log(`  - uploads：未改动（${opts.uploadsDir}）`);
    }
    if (swapped.oldDbMoved) {
      logger.log(`  - 恢复前旧库已保留：${oldDb}${swapped.walMoved ? `（含 ${oldDb}-wal/-shm）` : ''}`);
    }
    if (swapped.oldUploadsMoved) logger.log(`  - 恢复前旧 uploads 已保留：${oldUploads}`);
    logger.log('  - 请重启 LifeOS 服务并检查登录、最近记账与附件显示是否正常。');

    return {
      ...baseResult(),
      uploads_restored: swapped.uploadsPlaced,
      uploads_files: swapped.uploadsPlaced ? uploadsFiles : 0,
      uploads_bytes: swapped.uploadsPlaced ? uploadsBytes : 0,
      tables: after.tables,
      old_db_kept: swapped.oldDbMoved ? oldDb : null,
      old_uploads_kept: swapped.oldUploadsMoved ? oldUploads : null,
    };
  } finally {
    rmSync(stagingDir, { recursive: true, force: true });
  }
}

/**
 * CLI 入口（参数解析 → 执行 → 返回退出码 0/1/2），供进程入口与测试调用。
 */
export function runRestoreCli(
  argv: string[],
  io: { out?: (line: string) => void; err?: (line: string) => void } = {},
): number {
  const out = io.out ?? ((line: string) => console.log(line));
  const err = io.err ?? ((line: string) => console.error(line));
  let opts: RestoreOptions | 'help';
  try {
    opts = parseRestoreArgs(argv);
  } catch (e) {
    err(`[restore] ${errText(e)}`);
    return 2;
  }
  if (opts === 'help') {
    out(USAGE);
    return 0;
  }
  try {
    restoreBackup(opts, { log: out, warn: err });
    return 0;
  } catch (e) {
    err(`[restore] 恢复失败：${errText(e)}`);
    return 1;
  }
}

interface SwapState {
  oldDbMoved: boolean;
  walMoved: boolean;
  shmMoved: boolean;
  dbPlaced: boolean;
  oldUploadsMoved: boolean;
  uploadsPlaced: boolean;
}

/** 尽力回滚：移除已放入的新库/新 uploads，把改名保留的旧文件/旧目录恢复回原路径。 */
function rollback(
  swapped: SwapState,
  targetDb: string,
  oldDb: string,
  uploadsDir: string,
  oldUploads: string,
): void {
  const quietly = (fn: () => void): void => {
    try {
      fn();
    } catch {
      /* 回滚尽力而为，继续尝试其余步骤 */
    }
  };
  if (swapped.uploadsPlaced) quietly(() => rmSync(uploadsDir, { recursive: true, force: true }));
  if (swapped.oldUploadsMoved) quietly(() => renameSync(oldUploads, uploadsDir));
  if (swapped.dbPlaced) {
    quietly(() => rmSync(targetDb, { force: true }));
    quietly(() => rmSync(`${targetDb}-wal`, { force: true }));
    quietly(() => rmSync(`${targetDb}-shm`, { force: true }));
  }
  if (swapped.oldDbMoved) quietly(() => renameSync(oldDb, targetDb));
  if (swapped.walMoved) quietly(() => renameSync(`${oldDb}-wal`, `${targetDb}-wal`));
  if (swapped.shmMoved) quietly(() => renameSync(`${oldDb}-shm`, `${targetDb}-shm`));
}

/** 判断是否作为 CLI 直接执行（被 import 时不自动运行） */
function isDirectExecution(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    const a = pathToFileURL(resolve(entry)).href;
    const b = import.meta.url;
    return process.platform === 'win32' ? a.toLowerCase() === b.toLowerCase() : a === b;
  } catch {
    return false;
  }
}

if (isDirectExecution()) {
  const code = runRestoreCli(process.argv.slice(2));
  process.exitCode = code;
  // 显式退出，避免 better-sqlite3 / zlib 句柄让进程悬挂
  if (code !== 0) process.exit(code);
}
