/**
 * 备份：SQLite 在线一致性快照 + uploads 目录归档（方案 4.2 规范 6，1.4.7 数据可靠性补全）。
 * 严禁在写入过程中直接拷贝 .db 主文件——WAL 模式下会得到不一致的副本。
 *
 * 一次备份在 BACKUP_DIR 下产出同时间戳的两件套：
 *   lifeos-<stamp>.db                  —— VACUUM INTO 得到的在线一致性快照（已 quick_check）
 *   lifeos-<stamp>-uploads.tar.gz      —— <DB 同级>/uploads 的归档（目录不存在则跳过，不报错）
 * 归档成员一律是 `uploads/<相对路径>`，按名称排序；符号链接 / 目录 / 套接字等非常规文件跳过、不跟随。
 * 保留策略：按 .db 的 mtime 保留最新 BACKUP_KEEP 份，过期 .db 与同名 uploads 归档成对删除；
 * 没有对应 .db 的孤儿 uploads 归档也会被清理（绝不在 .db 仍保留时删它的归档）。
 *
 * 用法：npm run db:backup -- [输出目录]（文件名仍为 .db，返回值保持向后兼容）
 * 详细结果（db / uploads 归档 / 文件数 / 字节数 / sha256）用 backupDbWithInfo()。
 */
import Database from 'better-sqlite3';
import { createHash } from 'node:crypto';
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  fstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  unlinkSync,
  writeSync,
} from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { gunzipSync, gzipSync } from 'node:zlib';
import { env } from '../config.js';

export type BackupUploadsInfo = {
  /** uploads 源目录（<DB 目录>/uploads） */
  dir: string;
  /** 归档里的常规文件数（非常规文件被跳过，不计入） */
  files: number;
  /** 归档文件内容的原始字节总数 */
  bytes: number;
  /** 归档路径；uploads 目录不存在时为 null */
  archive: string | null;
  /** uploads 目录不存在（跳过归档，不算失败） */
  missing: boolean;
  /** 归档 .tar.gz 的 sha256（十六进制）；无归档时 null */
  sha256: string | null;
};

export type BackupInfo = {
  /** DB 快照绝对路径（file 为兼容别名） */
  db: string;
  file: string;
  /** 形如 2026-12-20T07-30-00（UTC）或追加 -1 去重后缀 */
  stamp: string;
  created_at: string;
  uploads: BackupUploadsInfo;
  uploads_archive: string | null;
  uploads_files: number;
  uploads_bytes: number;
  uploads_sha256: string | null;
};

/** 运行时 DB 路径：LIFEOS_DB_PATH > DB_PATH > env.DB_PATH（§13.1 V2 对齐） */
function runtimeDbPath(): string {
  return (process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim();
}

/** 运行时 uploads 目录：LIFEOS_UPLOADS_DIR > UPLOAD_DIR > <DB 所在目录>/uploads。传 dbPath 时按该库同级 uploads。 */
export function resolveUploadsDir(dbPath?: string): string {
  if (dbPath !== undefined) return join(dirname(resolve(dbPath)), 'uploads');
  const envUploads = (process.env['LIFEOS_UPLOADS_DIR'] || process.env['UPLOAD_DIR'] || '').trim();
  if (envUploads) return resolve(envUploads);
  return join(dirname(resolve(runtimeDbPath())), 'uploads');
}

// ---------------------------------------------------------------------------
// 最小 ustar / PAX 写入器（同步、无第三方依赖，纯 Node 可直接解包）
// ---------------------------------------------------------------------------

const TAR_BLOCK = 512;

function paxRecord(key: string, value: string): Buffer {
  const tail = ` ${key}=${value}\n`;
  const tailBytes = Buffer.byteLength(tail, 'utf8');
  let len = tailBytes + 1;
  while (String(len).length + tailBytes !== len) len = String(len).length + tailBytes;
  return Buffer.from(`${len}${tail}`, 'utf8');
}

function tarHeader(name: string, size: number, typeflag: '0' | 'x', prefix = ''): Buffer {
  if (size > 0o77777777777) throw new Error(`文件过大，超出 tar 单文件上限：${size} 字节`);
  const h = Buffer.alloc(TAR_BLOCK);
  h.write(name, 0, 100, 'utf8');
  h.write('0000644\0', 100, 8, 'ascii');
  h.write('0000000\0', 108, 8, 'ascii');
  h.write('0000000\0', 116, 8, 'ascii');
  h.write(`${size.toString(8).padStart(11, '0')}\0`, 124, 12, 'ascii');
  h.write('00000000000\0', 136, 12, 'ascii'); // mtime 固定为 0：相同内容得到相同归档字节
  h.write('        ', 148, 8, 'ascii'); // 校验和计算时该字段视为 8 个空格
  h.write(typeflag, 156, 1, 'ascii');
  h.write('ustar\0', 257, 6, 'ascii');
  h.write('00', 263, 2, 'ascii');
  if (prefix) h.write(prefix, 345, 155, 'utf8');
  let sum = 0;
  for (let i = 0; i < TAR_BLOCK; i++) sum += h[i]!;
  h.write(`${sum.toString(8).padStart(6, '0')}\0 `, 148, 8, 'ascii');
  return h;
}

/** 把相对路径拆成 ustar 的 prefix/name；放不下返回 null（改用 PAX 扩展头）。 */
function splitUstarPath(rel: string): { name: string; prefix: string } | null {
  if (Buffer.byteLength(rel, 'utf8') <= 100) return { name: rel, prefix: '' };
  let idx = rel.indexOf('/');
  while (idx > 0 && idx < rel.length - 1) {
    const prefix = rel.slice(0, idx);
    const name = rel.slice(idx + 1);
    if (Buffer.byteLength(prefix, 'utf8') <= 155 && Buffer.byteLength(name, 'utf8') <= 100) {
      return { name, prefix };
    }
    idx = rel.indexOf('/', idx + 1);
  }
  return null;
}

function padBlocks(size: number): Buffer {
  const rem = size % TAR_BLOCK;
  return rem === 0 ? Buffer.alloc(0) : Buffer.alloc(TAR_BLOCK - rem);
}

/** 生成一个条目的 tar 块序列：可选 PAX 头 + ustar 头 + 数据 + 补齐。 */
function tarEntryChunks(rel: string, data: Buffer): Buffer[] {
  const chunks: Buffer[] = [];
  let headerPath = splitUstarPath(rel);
  if (!headerPath) {
    const pax = paxRecord('path', rel);
    chunks.push(tarHeader('PaxHeaders/lifeos-uploads', pax.length, 'x'), pax, padBlocks(pax.length));
    const base = rel.slice(rel.lastIndexOf('/') + 1);
    const safeBase = Buffer.byteLength(base, 'utf8') <= 100 ? base : 'file';
    headerPath = { name: safeBase, prefix: '' };
  }
  chunks.push(tarHeader(headerPath.name, data.length, '0', headerPath.prefix), data, padBlocks(data.length));
  return chunks;
}

function readRegularFile(fd: number): Buffer {
  const size = fstatSync(fd).size;
  const buf = Buffer.allocUnsafe(size);
  let off = 0;
  while (off < size) {
    const n = readSync(fd, buf, off, size - off, off);
    if (n <= 0) break;
    off += n;
  }
  return off === size ? buf : buf.subarray(0, off);
}

type CollectedFile = { rel: string; full: string; size: number };

/** 递归收集常规文件（按 POSIX 相对路径排序）；符号链接/目录/其他类型跳过，不跟随。 */
function collectUploadFiles(uploadsDir: string): CollectedFile[] {
  const out: CollectedFile[] = [];
  const walk = (dir: string, prefix: string): void => {
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const ent of entries) {
      const full = join(dir, ent.name);
      const rel = prefix ? `${prefix}/${ent.name}` : ent.name;
      if (ent.isSymbolicLink()) continue; // 不跟随符号链接
      if (ent.isDirectory()) {
        walk(full, rel);
        continue;
      }
      if (!ent.isFile()) continue; // 套接字 / 管道 / 设备等跳过
      if (rel.includes('\\') || rel.includes('\0')) continue; // 无法安全跨平台还原的名字跳过
      let size = 0;
      try {
        const st = statSync(full);
        if (!st.isFile()) continue;
        size = st.size;
      } catch {
        continue;
      }
      out.push({ rel, full, size });
    }
  };
  walk(uploadsDir, '');
  out.sort((a, b) => (a.rel < b.rel ? -1 : a.rel > b.rel ? 1 : 0));
  return out;
}

type UploadsArchiveResult = { files: number; bytes: number; sha256: string };

/**
 * 把 uploads 目录写成 tar.gz（成员名 uploads/<rel>）。
 * 采用「每个条目一个 gzip 成员」的拼接方式：gzip 规范允许串联多成员，gunzip 会还原成完整 tar 流，
 * 这样同步函数也能把内存占用限制在单个文件大小（uploads 单文件上限由接口限制在 MB 级）。
 * 先写临时文件再 rename，失败不会留下半截归档。
 */
function writeUploadsArchive(uploadsDir: string, dest: string): UploadsArchiveResult {
  const tmp = `${dest}.tmp-${process.pid}`;
  const files = collectUploadFiles(uploadsDir);
  const hash = createHash('sha256');
  let bytes = 0;
  let count = 0;
  const fd = openSync(tmp, 'w');
  const emit = (buf: Buffer): void => {
    hash.update(buf);
    let off = 0;
    while (off < buf.length) off += writeSync(fd, buf, off, buf.length - off);
  };
  try {
    for (const f of files) {
      let data: Buffer;
      let ffd: number;
      try {
        // O_NOFOLLOW：检查后即便被换成符号链接也不会跟随（POSIX）；Windows 忽略该标志
        ffd = openSync(f.full, fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0));
      } catch {
        continue;
      }
      try {
        if (!fstatSync(ffd).isFile()) continue;
        data = readRegularFile(ffd);
      } finally {
        closeSync(ffd);
      }
      const chunks = tarEntryChunks(`uploads/${f.rel}`, data);
      // 每片一个 gzip 成员会增大体积；这里把单个条目的片合成一个 gzip 成员（内存 = 单文件大小）
      emit(gzipSync(Buffer.concat(chunks), { level: 6 }));
      bytes += data.length;
      count += 1;
    }
    emit(gzipSync(Buffer.alloc(TAR_BLOCK * 2), { level: 6 })); // tar 结束块
    closeSync(fd);
    renameSync(tmp, dest);
  } catch (err) {
    try {
      closeSync(fd);
    } catch {
      /* ignore */
    }
    try {
      if (existsSync(tmp)) unlinkSync(tmp);
    } catch {
      /* ignore */
    }
    throw err;
  }
  return { files: count, bytes, sha256: hash.digest('hex') };
}

// ---------------------------------------------------------------------------
// 备份主流程
// ---------------------------------------------------------------------------

function quickCheck(dbPath: string): string {
  const db = new Database(dbPath, { readonly: true, fileMustExist: true });
  try {
    const rows = db.pragma('quick_check') as Array<Record<string, unknown>>;
    return rows.map((r) => String(Object.values(r)[0])).join('; ');
  } finally {
    db.close();
  }
}

/** 详细版备份：返回 DB 快照与 uploads 归档的全部信息。 */
export function backupDbWithInfo(outDir?: string): BackupInfo {
  const src = resolve(runtimeDbPath());
  if (!existsSync(src)) throw new Error(`数据库不存在：${src}`);

  const runtimeBackupDir = (process.env['LIFEOS_BACKUP_DIR'] || '').trim() || env.BACKUP_DIR;
  const dir = resolve(outDir ?? runtimeBackupDir);
  mkdirSync(dir, { recursive: true });

  // 秒级时间戳；同一秒内多次备份追加 -1/-2… 后缀避免互相覆盖（也避免 VACUUM INTO 目标已存在报错）
  const baseStamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
  let stamp = baseStamp;
  for (let i = 1; existsSync(join(dir, `lifeos-${stamp}.db`)) || existsSync(join(dir, `lifeos-${stamp}-uploads.tar.gz`)); i++) {
    stamp = `${baseStamp}-${i}`;
  }
  const dest = join(dir, `lifeos-${stamp}.db`);

  const db = new Database(src, { readonly: true, fileMustExist: true });
  try {
    // VACUUM INTO 生成一致性快照，期间可继续读写
    db.exec(`VACUUM INTO '${dest.replace(/'/g, "''")}'`);
  } finally {
    db.close();
  }

  // 快照自检：不一致就删掉坏快照并报错，不把坏备份当成功
  let check: string;
  try {
    check = quickCheck(dest);
  } catch (err) {
    rmSync(dest, { force: true });
    throw new Error(`备份快照自检失败：${err instanceof Error ? err.message : String(err)}`);
  }
  if (check !== 'ok') {
    rmSync(dest, { force: true });
    throw new Error(`备份快照 quick_check 未通过：${check}`);
  }

  const uploadsDir = resolveUploadsDir();
  const uploads: BackupUploadsInfo = {
    dir: uploadsDir,
    files: 0,
    bytes: 0,
    archive: null,
    missing: !existsSync(uploadsDir),
    sha256: null,
  };
  if (!uploads.missing) {
    const archive = join(dir, `lifeos-${stamp}-uploads.tar.gz`);
    const res = writeUploadsArchive(uploadsDir, archive);
    uploads.files = res.files;
    uploads.bytes = res.bytes;
    uploads.archive = archive;
    uploads.sha256 = res.sha256;
  }

  pruneOld(dir);
  return {
    db: dest,
    file: dest,
    stamp,
    created_at: new Date().toISOString(),
    uploads,
    uploads_archive: uploads.archive,
    uploads_files: uploads.files,
    uploads_bytes: uploads.bytes,
    uploads_sha256: uploads.sha256,
  };
}

/**
 * 兼容入口：返回值仍是 DB 快照路径（既有 admin 备份接口 / 定时任务 / verify 脚本依赖 string）。
 * 需要 uploads 归档信息时改用 backupDbWithInfo()。
 */
export function backupDb(outDir?: string): string {
  return backupDbWithInfo(outDir).db;
}

/** 保留最新 BACKUP_KEEP 份 .db；过期 .db 与同名 uploads 归档成对删除；清理无主孤儿归档。 */
function pruneOld(dir: string): void {
  const files = readdirSync(dir)
    .filter((f) => /^lifeos-.*\.db$/.test(f))
    .map((f) => ({ f, t: statSync(join(dir, f)).mtimeMs }))
    .sort((a, b) => b.t - a.t);

  const keep = new Set(files.slice(0, env.BACKUP_KEEP).map(({ f }) => f.replace(/\.db$/, '')));

  // 保留份数由 BACKUP_KEEP 控制，默认 14 份
  for (const { f } of files.slice(env.BACKUP_KEEP)) {
    const stem = f.replace(/\.db$/, '');
    unlinkSync(join(dir, f));
    const archive = join(dir, `${stem}-uploads.tar.gz`);
    if (existsSync(archive)) rmSync(archive, { force: true });
  }
  // 孤儿归档：对应 .db 已不存在（或被上面成对删除）；被保留 .db 的归档绝不动
  for (const f of readdirSync(dir)) {
    if (!f.endsWith('-uploads.tar.gz')) continue;
    const stem = f.slice(0, -'-uploads.tar.gz'.length);
    if (keep.has(stem)) continue;
    rmSync(join(dir, f), { force: true });
  }
}

/**
 * 把一次备份的快照与 uploads 归档合并成单文件 tar.gz（`lifeos.db` + `uploads/...`），便于整包拷走。
 * restore.ts 同时接受这种单文件包与「.db + 同名 -uploads.tar.gz 两件套」。
 */
export function packBackupBundle(info: BackupInfo, outPath: string): string {
  const dbData = readFileSync(info.db);
  const parts: Buffer[] = [
    ...tarEntryChunks('lifeos.db', dbData),
  ];
  if (info.uploads_archive) {
    const uploadsTar = gunzipSync(readFileSync(info.uploads_archive));
    // 去掉 uploads tar 末尾的结束块后直接拼接：tar 是自描述块序列，可无缝续接
    let end = uploadsTar.length;
    while (end >= TAR_BLOCK) {
      let allZero = true;
      for (let i = end - TAR_BLOCK; i < end; i++) {
        if (uploadsTar[i] !== 0) {
          allZero = false;
          break;
        }
      }
      if (!allZero) break;
      end -= TAR_BLOCK;
    }
    if (end > 0) parts.push(uploadsTar.subarray(0, end));
  }
  parts.push(Buffer.alloc(TAR_BLOCK * 2));
  const out = resolve(outPath);
  mkdirSync(dirname(out), { recursive: true });
  const tmp = `${out}.tmp-${process.pid}`;
  try {
    writeFileAtomic(tmp, gzipSync(Buffer.concat(parts), { level: 6 }));
    renameSync(tmp, out);
  } catch (err) {
    rmSync(tmp, { force: true });
    throw err;
  }
  return out;
}

function writeFileAtomic(path: string, data: Buffer): void {
  // 单独打开写入：确保完整落盘后再由调用方 rename
  const fd = openSync(path, 'w');
  try {
    let off = 0;
    while (off < data.length) off += writeSync(fd, data, off, data.length - off);
  } finally {
    closeSync(fd);
  }
}

// 直接执行时（npx tsx src/db/backup.ts [输出目录]）
if (process.argv[1] && process.argv[1].endsWith('backup.ts')) {
  const info = backupDbWithInfo(process.argv[2]);
  console.log(`备份完成：${info.db}`);
  if (info.uploads.archive) {
    console.log(`uploads 归档：${info.uploads.archive}（${info.uploads.files} 个文件，${info.uploads.bytes} 字节）`);
  } else {
    console.log('uploads 目录不存在，跳过 uploads 归档');
  }
}
