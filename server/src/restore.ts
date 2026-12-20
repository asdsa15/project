/**
 * LifeOS 数据恢复脚本（1.5.0 数据可靠性）
 * ---------------------------------------------------------------------------
 * 从备份恢复数据库与 uploads 附件目录。只在服务进程已停止时运行：
 *
 *   node dist/restore.js --backup <备份文件> [--db <目标 lifeos.db>] [--data-dir <数据目录>]
 *                        [--uploads-dir <目录>] [--uploads-archive <xxx-uploads.tar.gz>]
 *                        [--force] [--skip-uploads] [--no-keep-old] [--dry-run]
 *
 * 备份文件支持两种：
 *   1) backupDbWithInfo() 产出的 `lifeos-*.db` 快照；uploads 取同目录同戳的 `lifeos-*-uploads.tar.gz`
 *      （也可用 --uploads-archive 显式指定）。
 *   2) packBackupBundle() 产出的单文件 `lifeos-backup-*.tar.gz`（内含 lifeos.db 与 uploads/...）。
 *
 * 行为：
 *   - 恢复前先对备份做 PRAGMA integrity_check 与 tar 条目路径校验（拒绝绝对路径、..、符号链接/硬链接）；
 *   - 目标库已存在时必须带 --force；旧库（连同 -wal/-shm）与旧 uploads 目录会改名保留为
 *     `*.pre-restore-<时间戳>`，不直接删除（--no-keep-old 时不保留）；
 *   - 新库/新 uploads 先写到目标目录下的暂存路径，再重命名替换；替换后复验 integrity_check，
 *     失败时自动回滚到旧库/旧 uploads；
 *   - 备份里没有 uploads 归档时只恢复数据库并给出警告，不会清空现有 uploads（--skip-uploads 同理）。
 *
 * 默认目标路径取 env.DB_PATH（缺省 ./data/lifeos.db），uploads 为目标库同级的 uploads 目录。
 * 退出码：0 成功；1 校验/执行失败；2 参数错误。
 */
import Database from 'better-sqlite3';
import {
  closeSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  readSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { env } from './config.js';

// ---------------------------------------------------------------------------
// 参数
// ---------------------------------------------------------------------------
interface RestoreOptions {
  backup: string;
  targetDb: string;
  uploadsDir: string;
  uploadsArchive: string | null;
  force: boolean;
  skipUploads: boolean;
  keepOld: boolean;
  dryRun: boolean;
}

const USAGE = [
  '用法:',
  '  node dist/restore.js --backup <lifeos-*.db | lifeos-backup-*.tar.gz> [选项]',
  '',
  '选项:',
  '  --backup <file>           必填。数据库快照（.db）或打包备份（.tar.gz）',
  '  --db <file>               目标数据库路径，默认取环境变量 DB_PATH（缺省 ./data/lifeos.db）',
  '  --data-dir <dir>          数据目录；等价于 --db <dir>/lifeos.db 且默认 uploads 为 <dir>/uploads',
  '  --uploads-dir <dir>       uploads 恢复目标目录，默认是目标库同级的 uploads 目录',
  '  --uploads-archive <file>  .db 快照配套的 uploads 归档（默认找 <快照去 .db>-uploads.tar.gz）',
  '  --skip-uploads            只恢复数据库，不碰 uploads 目录',
  '  --force                   目标库已存在时允许覆盖（旧文件会改名保留，不直接删除）',
  '  --no-keep-old             不保留 pre-restore 旧库/旧 uploads（默认保留）',
  '  --dry-run                 只校验备份并打印将要做什么，不改动任何目标文件',
  '  -h, --help                显示本帮助',
  '',
  '重要：请先停止 LifeOS 服务进程（含 Docker 容器）再执行本脚本。',
].join('\n');

function fail(message: string): never {
  throw new RestoreError(message);
}

class RestoreError extends Error {}

function parseArgs(argv: string[]): RestoreOptions | 'help' {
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

  const targetDb = resolve(db ?? (dataDir ? join(dataDir, 'lifeos.db') : env.DB_PATH));
  const targetUploadsDir = resolve(uploadsDir ?? join(dirname(targetDb), 'uploads'));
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

function checkSqlite(path: string, label: string): { ok: true; tables: number } | { ok: false; detail: string } {
  let db: Database.Database | null = null;
  try {
    db = new Database(path, { readonly: true, fileMustExist: true });
    const raw = db.pragma('integrity_check') as Array<{ integrity_check: string }>;
    const lines = raw.map((r) => r.integrity_check);
    if (lines.length !== 1 || lines[0] !== 'ok') {
      return { ok: false, detail: `${label} integrity_check 未通过：${lines.slice(0, 5).join('; ')}` };
    }
    const tables = (db.prepare("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table'").get() as { n: number }).n;
    return { ok: true, tables };
  } catch (err) {
    return { ok: false, detail: `${label} 无法作为 SQLite 打开：${err instanceof Error ? err.message : String(err)}` };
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
    fail(`uploads 归档解压失败：${archivePath}（${err instanceof Error ? err.message : String(err)}）`);
  }
  return collectUploadsEntries(tar);
}

// ---------------------------------------------------------------------------
// 主流程
// ---------------------------------------------------------------------------
function main(): number {
  let opts: RestoreOptions | 'help';
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(`[restore] ${err instanceof Error ? err.message : String(err)}`);
    return 2;
  }
  if (opts === 'help') {
    console.log(USAGE);
    return 0;
  }
  if (!existsSync(opts.backup)) {
    console.error(`[restore] 备份文件不存在：${opts.backup}`);
    return 1;
  }
  const backupSize = statSync(opts.backup).size;
  const backupRaw = readFileSync(opts.backup);
  const backupIsBundle = isGzip(backupRaw);
  if (!backupIsBundle && !sqliteHeaderOk(backupRaw)) {
    console.error(`[restore] 无法识别的备份格式（既不是 SQLite 快照也不是 tar.gz 打包备份）：${opts.backup}`);
    return 1;
  }
  console.log(`[restore] 备份：${opts.backup}（${backupSize} 字节，${backupIsBundle ? '打包备份 tar.gz' : 'SQLite 快照'}）`);
  console.log(`[restore] 目标库：${opts.targetDb}`);
  console.log(`[restore] 目标 uploads：${opts.skipUploads ? '（--skip-uploads，不恢复）' : opts.uploadsDir}`);

  // ---- 1. 校验备份（在触碰目标之前完成） ----
  const targetDir = dirname(opts.targetDb);
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const stagingDir = join(targetDir, `.lifeos-restore-${process.pid}-${Date.now()}`);

  // 提取源到内存：bundle 里直接是 lifeos.db 与 uploads/...；.db 需要另找 uploads 归档
  let dbSourcePath: string | null = null; // 非空表示直接使用该文件（.db 快照）
  let dbSourceBytes: Buffer | null = null; // 非空表示从 bundle 内存解出
  let uploadsEntries: UploadsArchiveEntry[] | null = null;
  let uploadsSourceLabel: string | null = null;

  try {
    if (backupIsBundle) {
      let tar: Buffer;
      try {
        tar = gunzipSync(backupRaw);
      } catch (err) {
        fail(`打包备份解压失败：${err instanceof Error ? err.message : String(err)}`);
      }
      const entries = parseTar(tar);
      const dbEntries = entries.filter((e) => e.type === 'file' && (e.name === 'lifeos.db' || e.name === './lifeos.db'));
      if (dbEntries.length !== 1) fail('打包备份里应恰好包含一个 lifeos.db');
      dbSourceBytes = dbEntries[0]!.data;
      uploadsEntries = collectUploadsEntries(tar, true);
      uploadsSourceLabel = uploadsEntries.length > 0 ? '打包备份内 uploads/' : null;
    } else {
      if (!sqliteHeaderOk(backupRaw)) fail('快照文件不是 SQLite 数据库');
      dbSourcePath = opts.backup;
      if (!opts.skipUploads) {
        const archivePath =
          opts.uploadsArchive ?? opts.backup.replace(/\.db$/i, '') + '-uploads.tar.gz';
        if (existsSync(archivePath)) {
          uploadsEntries = readBackupUploadsArchive(archivePath);
          uploadsSourceLabel = archivePath;
        } else if (opts.uploadsArchive) {
          fail(`指定的 uploads 归档不存在：${opts.uploadsArchive}`);
        } else {
          console.warn(`[restore] 警告：未找到 uploads 归档 ${archivePath}；本次只恢复数据库，现有 uploads 保持不变。`);
        }
      }
    }

    // 备份数据库完整性检查：bundle 的内存内容写到临时文件校验，.db 直接只读打开校验
    let backupCheck: ReturnType<typeof checkSqlite>;
    if (dbSourcePath) {
      backupCheck = checkSqlite(dbSourcePath, '备份库');
    } else {
      mkdirSync(stagingDir, { recursive: true });
      const probe = join(stagingDir, 'probe.db');
      writeFileSync(probe, dbSourceBytes!);
      backupCheck = checkSqlite(probe, '备份库');
    }
    if (!backupCheck.ok) fail(backupCheck.detail);
    console.log(`[restore] 备份库 integrity_check 通过（${backupCheck.tables} 张表）`);

    const willRestoreUploads = !opts.skipUploads && uploadsEntries !== null;
    if (willRestoreUploads) {
      const bytes = uploadsEntries!.reduce((sum, e) => sum + e.data.length, 0);
      console.log(`[restore] uploads 归档校验通过：${uploadsSourceLabel}，${uploadsEntries!.length} 个文件 / ${bytes} 字节`);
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

    if (opts.dryRun) {
      console.log('[restore] --dry-run：校验全部通过，未做任何改动。计划：');
      console.log(`  - 数据库：${backupIsBundle ? 'bundle 内 lifeos.db' : opts.backup} → ${opts.targetDb}`);
      if (existsSync(opts.targetDb)) {
        console.log(`    ${opts.force ? '旧库将改名保留' : '目标已存在（正式执行需 --force）'}：${oldDb}`);
      }
      if (willRestoreUploads) {
        console.log(`  - uploads：${uploadsSourceLabel} → ${opts.uploadsDir}（${uploadsEntries!.length} 个文件）`);
        if (existsSync(opts.uploadsDir)) console.log(`    ${opts.keepOld ? '旧目录将改名保留' : '旧目录将被删除（--no-keep-old）'}：${oldUploads}`);
      } else {
        console.log('  - uploads：不恢复（现有 uploads 保持不变）');
      }
      return 0;
    }

    // ---- 2. 在目标目录暂存新文件 ----
    mkdirSync(targetDir, { recursive: true });
    mkdirSync(stagingDir, { recursive: true });
    const stagedDb = join(stagingDir, 'lifeos.db');
    if (dbSourcePath) copyFileSync(dbSourcePath, stagedDb);
    else writeFileSync(stagedDb, dbSourceBytes!);

    let stagedUploadsDir: string | null = null;
    if (willRestoreUploads) {
      stagedUploadsDir = join(stagingDir, 'uploads');
      mkdirSync(stagedUploadsDir, { recursive: true });
      for (const entry of uploadsEntries!) {
        const dest = join(stagedUploadsDir, ...entry.rel.split('/'));
        mkdirSync(dirname(dest), { recursive: true });
        writeFileSync(dest, entry.data);
      }
    }

    // ---- 3. 替换目标（失败则回滚） ----
    const swapped = { oldDbMoved: false, walMoved: false, shmMoved: false, dbPlaced: false, oldUploadsMoved: false, uploadsPlaced: false };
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
    const after = checkSqlite(opts.targetDb, '恢复后的目标库');
    if (!after.ok) {
      rollback(swapped, opts.targetDb, oldDb, opts.uploadsDir, oldUploads);
      fail(`${after.detail}；已回滚到恢复前状态`);
    }
    let uploadsFiles = 0;
    let uploadsBytes = 0;
    if (swapped.uploadsPlaced) {
      uploadsFiles = uploadsEntries!.length;
      uploadsBytes = uploadsEntries!.reduce((sum, e) => sum + e.data.length, 0);
    }

    // 恢复已通过复验：--no-keep-old 时再清理改名保留的旧库/旧 uploads（失败时清理是宽松的，仅告警）
    if (!opts.keepOld) {
      const drop = (fn: () => void): void => {
        try {
          fn();
        } catch (err) {
          console.warn(`[restore] 警告：清理旧文件失败：${err instanceof Error ? err.message : String(err)}`);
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

    console.log('[restore] 恢复完成：');
    console.log(`  - 数据库：${opts.targetDb}（integrity_check ok，${after.tables} 张表）`);
    if (swapped.uploadsPlaced) console.log(`  - uploads：${opts.uploadsDir}（${uploadsFiles} 个文件 / ${uploadsBytes} 字节）`);
    else console.log(`  - uploads：未改动（${opts.uploadsDir}）`);
    if (swapped.oldDbMoved) console.log(`  - 恢复前旧库已保留：${oldDb}${swapped.walMoved ? `（含 ${oldDb}-wal/-shm）` : ''}`);
    if (swapped.oldUploadsMoved) console.log(`  - 恢复前旧 uploads 已保留：${oldUploads}`);
    console.log('  - 请重启 LifeOS 服务并检查登录、最近记账与附件显示是否正常。');
    return 0;
  } finally {
    rmSync(stagingDir, { recursive: true, force: true });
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

let code: number;
try {
  code = main();
} catch (err) {
  console.error(`[restore] 恢复失败：${err instanceof Error ? err.message : String(err)}`);
  code = 1;
}
process.exitCode = code;
// 显式退出，避免 better-sqlite3 / zlib 句柄让进程悬挂
if (code !== 0) process.exit(code);
