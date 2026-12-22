/**
 * 批次 0.9 备份/校验/演练回归：npx tsx scripts/check-backup.mts
 * 全部在 mkdtemp 临时目录中造数据，绝不读写真实 server/data 下的数据库或 uploads。
 *
 * 覆盖：
 *  1) WAL 模式下（写连接保持打开、最新提交仅在 -wal 中）runBackup：DB 快照包含最新已提交数据，
 *     批次目录结构 / manifest 字段（db 文件名、大小、sha256、uploads 文件数/字节/逐文件 sha256、app/schema 信息）；
 *  2) uploads 递归复制（嵌套、中文、空格、空文件）；空 uploads 也生成 uploads/ 并记录；junction/symlink 不跟随；
 *  3) verifyBackup 成功；篡改 db、上传文件、删除/新增 uploads 文件、manifest 路径穿越均失败；
 *  4) restoreDrill：integrity_check=ok、foreign_key_check 无行、关键业务表行数、uploads 哈希匹配、临时目录已清理；
 *     校验失败的备份不进入演练；演练不改动备份与源数据；
 *  5) 保留策略：造 10 个假备份只留最近 7 个，其他文件/旧格式文件/陌生目录/非本工具 manifest 目录不动；
 *     真实 runBackup(keep=2) 连续 3 次只留 2 份；
 *  6) 同路径拒绝（snapshotDatabase 源=目标、runBackup 备份目录=数据库文件）；备份目录位于 uploads 内拒绝；缺源库报错；
 *  7) CLI（tsx scripts/backup-run.mts）：--run/--verify/--drill/--list --json，失败退出码非 0 + 中文错误，
 *     --list 只读不产生写入（备份目录不存在时也不创建）。
 */
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  appendFileSync,
  cpSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import {
  BACKUP_FORMAT,
  BACKUP_TOOL,
  KEY_TABLES,
  defaultBackupDir,
  formatStamp,
  listBackups,
  pruneBackups,
  resolveBackupConfig,
  restoreDrill,
  runBackup,
  sha256File,
  snapshotDatabase,
  verifyBackup,
  type BackupManifest,
} from '../src/lib/backup.js';

const here = dirname(fileURLToPath(import.meta.url));
const serverDir = resolve(here, '..');
const schemaPath = join(serverDir, 'src', 'db', 'schema.sql');
const serverPkg = JSON.parse(readFileSync(join(serverDir, 'package.json'), 'utf8')) as { name: string; version: string };

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-backup-'));
if (resolve(tmp).toLowerCase().startsWith(resolve(serverDir, 'data').toLowerCase())) {
  console.error(`[check-backup] 临时目录意外位于 server/data 内，拒绝运行：${tmp}`);
  process.exit(2);
}

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}
const sha = (buf: Buffer): string => createHash('sha256').update(buf).digest('hex');
const errMsg = (err: unknown): string => (err instanceof Error ? err.message : String(err));
function captureError(fn: () => unknown): string {
  try {
    fn();
    return '';
  } catch (err) {
    return errMsg(err);
  }
}

// 环境变量全部指向临时目录（模块懒读 env；也供 CLI 子进程使用）
const dataDir = join(tmp, 'data');
const dbPath = join(dataDir, 'lifeos.db');
const uploadsDir = join(dataDir, 'uploads');
const backupDir = join(tmp, 'backups');
process.env['LIFEOS_DB_PATH'] = dbPath;
process.env['LIFEOS_UPLOADS_DIR'] = uploadsDir;
process.env['LIFEOS_BACKUP_DIR'] = backupDir;
process.env['LIFEOS_BACKUP_KEEP'] = '7';

let writer: Database.Database | null = null;
let cliTmpBackupDir: string | null = null;
let cliTmpData: { db: string; uploads: string } | null = null;

async function main(): Promise<void> {
  // -------------------------------------------------------------------------
  // 0. 配置默认值（只解析路径，不访问文件）
  // -------------------------------------------------------------------------
  {
    const savedKeep = process.env['LIFEOS_BACKUP_KEEP'];
    const savedDir = process.env['LIFEOS_BACKUP_DIR'];
    const savedUploads = process.env['LIFEOS_UPLOADS_DIR'];
    const savedDb = process.env['LIFEOS_DB_PATH'];
    const savedLegacyDb = process.env['DB_PATH'];
    delete process.env['LIFEOS_BACKUP_KEEP'];
    delete process.env['LIFEOS_BACKUP_DIR'];
    delete process.env['LIFEOS_UPLOADS_DIR'];
    delete process.env['LIFEOS_DB_PATH'];
    delete process.env['DB_PATH'];
    const def = resolveBackupConfig();
    expect(
      '默认配置：LIFEOS_BACKUP_KEEP 缺省 7，备份目录缺省 server/data/backups，uploads 缺省数据库同级 uploads',
      def.keep === 7 &&
        def.backupDir === join(serverDir, 'data', 'backups') &&
        def.backupDir === defaultBackupDir() &&
        def.uploadsDir === join(serverDir, 'data', 'uploads') &&
        def.dbPath === join(serverDir, 'data', 'lifeos.db'),
      JSON.stringify(def),
    );
    if (savedKeep !== undefined) process.env['LIFEOS_BACKUP_KEEP'] = savedKeep;
    if (savedDir !== undefined) process.env['LIFEOS_BACKUP_DIR'] = savedDir;
    if (savedUploads !== undefined) process.env['LIFEOS_UPLOADS_DIR'] = savedUploads;
    if (savedDb !== undefined) process.env['LIFEOS_DB_PATH'] = savedDb;
    if (savedLegacyDb !== undefined) process.env['DB_PATH'] = savedLegacyDb;
    const badKeep = captureError(() => resolveBackupConfig({ keep: 0 }));
    expect('非法保留份数（0）被拒绝并给出中文错误', badKeep.includes('正整数'), badKeep);
    expect('formatStamp 输出 YYYYMMDD-HHMMSS', /^\d{8}-\d{6}$/.test(formatStamp(new Date(2026, 11, 20, 9, 8, 7))), formatStamp(new Date(2026, 11, 20, 9, 8, 7)));
  }

  // -------------------------------------------------------------------------
  // 1. 造带 WAL 的临时库（保持写连接打开，最新提交只留在 -wal）+ uploads
  // -------------------------------------------------------------------------
  mkdirSync(dataDir, { recursive: true });
  mkdirSync(uploadsDir, { recursive: true });
  writer = new Database(dbPath);
  writer.pragma('journal_mode = WAL');
  writer.exec(readFileSync(schemaPath, 'utf8'));
  writer.pragma('wal_autocheckpoint = 0');
  const ts = new Date().toISOString();
  writer
    .prepare(
      `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
       VALUES ('m1', '我', 'hash-m1', 'admin', ?, 1, ?, ?)`,
    )
    .run(ts, ts, ts);
  const insTx = writer.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?, ?, ?)`,
  );
  insTx.run('tx-1', 12.5, 'expense', '2026-05-01T10:00:00.000Z', ts, ts);
  insTx.run('tx-2', 30, 'income', '2026-05-02T10:00:00.000Z', ts, ts);
  writer
    .prepare(`INSERT INTO todos (id, owner_id, title, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?)`)
    .run('td-1', '给花浇水', ts, ts);
  const walPath = `${dbPath}-wal`;
  const walSizeBefore = existsSync(walPath) ? statSync(walPath).size : 0;

  const uploadFiles: Record<string, Buffer> = {
    'avatar.png': Buffer.from(Array.from({ length: 300 }, (_, i) => (i * 17) % 256)),
    'receipts/2026/收据-01.jpg': Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(123, 0xab)]),
    'notes/empty.txt': Buffer.alloc(0),
    'nested/deep/a b.txt': Buffer.from('hello 世界 with spaces\n', 'utf8'),
  };
  let uploadBytes = 0;
  for (const [rel, buf] of Object.entries(uploadFiles)) {
    const full = join(uploadsDir, ...rel.split('/'));
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, buf);
    uploadBytes += buf.length;
  }
  const outsideDir = join(tmp, 'outside-secret');
  mkdirSync(outsideDir, { recursive: true });
  writeFileSync(join(outsideDir, 'secret.txt'), 'OUTSIDE-SECRET-MUST-NOT-BE-BACKED-UP');
  let linkCreated = false;
  let linkKind = '';
  try {
    symlinkSync(outsideDir, join(uploadsDir, 'link-out'), 'junction');
    linkCreated = true;
    linkKind = 'junction';
  } catch {
    try {
      symlinkSync(outsideDir, join(uploadsDir, 'link-out'), 'dir');
      linkCreated = true;
      linkKind = 'dir-symlink';
    } catch {
      linkCreated = false;
    }
  }
  const expectedPaths = Object.keys(uploadFiles).sort();

  // -------------------------------------------------------------------------
  // 2. 第一次备份（写连接保持打开，最新已提交数据在 WAL 中）
  // -------------------------------------------------------------------------
  const r1 = runBackup();
  const m1: BackupManifest = r1.manifest;
  const batchName1 = basename(r1.backupPath);
  expect('WAL：备份前 -wal 非空（最新提交只在 WAL 中）且写连接保持打开', writer.open === true && walSizeBefore > 0, `wal=${walSizeBefore}, open=${writer.open}`);
  expect('批次目录命名 lifeos-YYYYMMDD-HHMMSS 且 db 文件名 lifeos-YYYYMMDD-HHMMSS.db', /^lifeos-\d{8}-\d{6}$/.test(batchName1) && m1.db.file === `${batchName1}.db` && /^lifeos-\d{8}-\d{6}\.db$/.test(m1.db.file), JSON.stringify({ batchName1, db: m1.db.file }));
  expect('产物结构：批次目录含 db、uploads/、manifest.json，且无临时目录残留', existsSync(join(r1.backupPath, m1.db.file)) && existsSync(join(r1.backupPath, 'uploads')) && lstatSync(join(r1.backupPath, 'uploads')).isDirectory() && existsSync(join(r1.backupPath, 'manifest.json')) && !readdirSync(backupDir).some((f) => f.startsWith('.lifeos-tmp-')), JSON.stringify(readdirSync(backupDir)));
  expect('manifest.json 可解析且与 runBackup 返回的 manifest 一致', JSON.stringify(JSON.parse(readFileSync(r1.manifestPath, 'utf8'))) === JSON.stringify(m1), r1.manifestPath);

  // 快照内是 WAL 中的最新已提交数据
  {
    const snap = new Database(join(r1.backupPath, m1.db.file), { readonly: true, fileMustExist: true });
    try {
      const txCount = (snap.prepare('SELECT COUNT(*) AS c FROM transactions').get() as { c: number }).c;
      const tx2 = snap.prepare(`SELECT amount, type FROM transactions WHERE id = 'tx-2'`).get() as { amount: number; type: string } | undefined;
      const todo = snap.prepare(`SELECT title FROM todos WHERE id = 'td-1'`).get() as { title: string } | undefined;
      const mode = String(snap.pragma('journal_mode', { simple: true })).toLowerCase();
      expect('WAL 快照包含最新已提交数据（transactions=2、tx-2=30 income、todos 中文标题可读）', txCount === 2 && tx2?.amount === 30 && tx2?.type === 'income' && todo?.title === '给花浇水', JSON.stringify({ txCount, tx2, todo }));
      expect('快照为独立单文件（非 WAL 模式）', mode !== 'wal', mode);
    } finally {
      snap.close();
    }
  }

  // manifest db 字段
  {
    const dbFileFull = join(r1.backupPath, m1.db.file);
    const st = statSync(dbFileFull);
    expect('manifest.db：size 与文件一致、sha256 与文件一致', m1.db.size === st.size && m1.db.size > 0 && m1.db.sha256 === sha256File(dbFileFull), JSON.stringify(m1.db));
    const tableCount = (writer.prepare(`SELECT COUNT(*) AS c FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'`).get() as { c: number }).c;
    expect(
      'manifest.app / schema 信息可读（应用版本、user_version、表数量、schema_hash）',
      m1.app.name === serverPkg.name && m1.app.version === serverPkg.version && typeof m1.schema.user_version === 'number' && m1.schema.table_count === tableCount && /^[0-9a-f]{64}$/.test(m1.schema.schema_hash),
      JSON.stringify({ app: m1.app, schema: m1.schema, tableCount }),
    );
    expect('manifest.created_at 为合法 ISO 时间且 timestamp 与批次名一致', !Number.isNaN(Date.parse(m1.created_at)) && batchName1 === `lifeos-${m1.timestamp}`, JSON.stringify({ created_at: m1.created_at, timestamp: m1.timestamp, batchName1 }));
  }

  // manifest uploads 字段
  {
    const files = m1.uploads.files;
    const paths = files.map((f) => f.path);
    const perFileOk = expectedPaths.length === paths.length && expectedPaths.every((p, i) => {
      const f = files[i];
      const buf = uploadFiles[p]!;
      return f !== undefined && f.path === p && f.size === buf.length && f.sha256 === sha(buf);
    });
    expect('manifest.uploads：递归文件清单（嵌套/中文/空格/空文件）路径、大小、sha256 全一致', m1.uploads.source_present === true && m1.uploads.file_count === expectedPaths.length && m1.uploads.total_bytes === uploadBytes && perFileOk, JSON.stringify({ paths, count: m1.uploads.file_count, total: m1.uploads.total_bytes }));
    expect(
      `不跟随 symlink/junction 出 uploads 目录${linkCreated ? `（${linkKind}）` : '（本平台未能创建链接，未验证链接场景）'}`,
      !linkCreated || (!paths.some((p) => p.startsWith('link-out')) && !existsSync(join(r1.backupPath, 'uploads', 'link-out')) && !m1.uploads.files.some((f) => f.sha256 === sha(Buffer.from('OUTSIDE-SECRET-MUST-NOT-BE-BACKED-UP')))),
      JSON.stringify({ paths, skipped: m1.uploads.skipped }),
    );
    expect('备份 uploads 目录内文件与源逐字节一致，空文件存在且为 0 字节', expectedPaths.every((p) => {
      const dst = join(r1.backupPath, 'uploads', ...p.split('/'));
      return existsSync(dst) && sha256File(dst) === sha(uploadFiles[p]!);
    }) && lstatSync(join(r1.backupPath, 'uploads', 'notes', 'empty.txt')).size === 0, '');
  }
  writer.close();
  writer = null;

  // -------------------------------------------------------------------------
  // 3. 同秒第二次备份不覆盖；verify 成功
  // -------------------------------------------------------------------------
  const r2 = runBackup();
  expect('连续两次备份生成不同批次目录且互不覆盖', r2.backupPath !== r1.backupPath && existsSync(r1.manifestPath) && existsSync(r2.manifestPath) && listBackups(backupDir).length === 2, JSON.stringify({ r1: r1.backupPath, r2: r2.backupPath }));
  const v1 = verifyBackup(r1.manifestPath);
  expect('verifyBackup(manifest) 成功：ok=true、errors=[]', v1.ok && v1.errors.length === 0 && v1.manifest?.db.sha256 === m1.db.sha256, JSON.stringify(v1.errors));
  const v1Dir = verifyBackup(r1.backupPath);
  expect('verifyBackup(备份批次目录) 同样成功', v1Dir.ok && v1Dir.errors.length === 0, JSON.stringify(v1Dir.errors));
  const v2 = verifyBackup(r2.manifestPath);
  expect('第二份备份 verify 成功', v2.ok, JSON.stringify(v2.errors));

  // -------------------------------------------------------------------------
  // 4. 篡改检测（全部在副本上操作，原始备份保持完好）
  // -------------------------------------------------------------------------
  const cloneBatch = (name: string, from = r1.backupPath): string => {
    const dst = join(tmp, name);
    cpSync(from, dst, { recursive: true });
    return dst;
  };
  {
    const dir = cloneBatch('tamper-db');
    const p = join(dir, m1.db.file);
    const buf = readFileSync(p);
    buf[Math.floor(buf.length / 2)] = (buf[Math.floor(buf.length / 2)] ?? 0) ^ 0xff;
    writeFileSync(p, buf);
    const v = verifyBackup(dir);
    expect('篡改 db 字节（大小不变）→ verify 失败且 sha256 报错中文清晰', !v.ok && v.errors.some((e) => e.includes('数据库 sha256 不一致')), JSON.stringify(v.errors));

    const dir2 = cloneBatch('tamper-db-size');
    appendFileSync(join(dir2, m1.db.file), Buffer.from([0]));
    const v2b = verifyBackup(dir2);
    expect('篡改 db 大小（追加 1 字节）→ verify 失败且报大小不一致', !v2b.ok && v2b.errors.some((e) => e.includes('数据库大小不一致')), JSON.stringify(v2b.errors));
  }
  {
    const dir = cloneBatch('tamper-upload');
    const p = join(dir, 'uploads', 'avatar.png');
    const buf = readFileSync(p);
    buf[0] = (buf[0] ?? 0) ^ 0xff;
    writeFileSync(p, buf);
    const v = verifyBackup(dir);
    expect('篡改 uploads 文件内容（大小不变）→ verify 失败且 sha256 报错', !v.ok && v.errors.some((e) => e.includes('uploads 文件 sha256 不一致：avatar.png')), JSON.stringify(v.errors));

    const dir2 = cloneBatch('tamper-upload-delete');
    rmSync(join(dir2, 'uploads', 'notes', 'empty.txt'));
    const v2b = verifyBackup(dir2);
    expect('删除 uploads 空文件 → verify 失败且报缺少文件', !v2b.ok && v2b.errors.some((e) => e.includes('uploads 缺少文件：notes/empty.txt')), JSON.stringify(v2b.errors));

    const dir3 = cloneBatch('tamper-upload-extra');
    writeFileSync(join(dir3, 'uploads', 'injected.txt'), 'not in manifest');
    const v3 = verifyBackup(dir3);
    expect('uploads 多出未记录文件 → verify 失败', !v3.ok && v3.errors.some((e) => e.includes('uploads 存在 manifest 未记录的文件：injected.txt')), JSON.stringify(v3.errors));

    const dir4 = cloneBatch('tamper-manifest');
    const mp = join(dir4, 'manifest.json');
    const mm = JSON.parse(readFileSync(mp, 'utf8')) as BackupManifest;
    mm.db.file = '../escape.db';
    writeFileSync(mp, JSON.stringify(mm, null, 2));
    const v4 = verifyBackup(dir4);
    expect('manifest.db.file 路径穿越 → verify 失败且指出文件名非法', !v4.ok && v4.errors.some((e) => e.includes('manifest.db.file') && e.includes('非法')), JSON.stringify(v4.errors));
  }
  const vMissing = verifyBackup(join(tmp, 'no-such-manifest.json'));
  expect('verify 不存在的路径 → 失败且中文报错', !vMissing.ok && vMissing.errors.some((e) => e.includes('manifest 不存在')), JSON.stringify(vMissing.errors));

  // -------------------------------------------------------------------------
  // 5. 恢复演练：成功路径 + 篡改副本失败 + 不改源数据
  // -------------------------------------------------------------------------
  {
    const backupListingBefore = readdirSync(r1.backupPath).sort().join(',');
    const backupDbShaBefore = sha256File(join(r1.backupPath, m1.db.file));
    const d1 = restoreDrill(r1.backupPath);
    const rowOk = d1.db?.row_counts['members'] === 1 && d1.db?.row_counts['transactions'] === 2 && d1.db?.row_counts['todos'] === 1;
    const keyListed = KEY_TABLES.every((name) => d1.db?.key_tables.some((t) => t.name === name));
    expect('restoreDrill：report.ok=true、verify.ok=true、临时目录已清理', d1.ok && d1.verify.ok && d1.temp_dir_cleaned, JSON.stringify({ ok: d1.ok, errors: d1.errors, cleaned: d1.temp_dir_cleaned }));
    expect('恢复演练：PRAGMA integrity_check=ok', d1.db?.integrity_check === 'ok' && d1.db?.integrity_ok === true, JSON.stringify(d1.db?.integrity_check));
    expect('恢复演练：PRAGMA foreign_key_check 无行', d1.db?.foreign_key_check_rows === 0 && Array.isArray(d1.db?.foreign_key_violations) && d1.db!.foreign_key_violations.length === 0, JSON.stringify(d1.db?.foreign_key_check_rows));
    expect('恢复演练：关键业务表行数可读（members=1、transactions=2、todos=1）且 KEY_TABLES 全部列出', rowOk && keyListed && typeof d1.db?.missing_key_tables.length === 'number', JSON.stringify({ row_counts: d1.db?.row_counts, missing: d1.db?.missing_key_tables }));
    expect('恢复演练：uploads 恢复副本数量/字节/逐文件哈希与 manifest 一致', d1.uploads?.matched === true && d1.uploads?.file_count === expectedPaths.length && d1.uploads?.total_bytes === uploadBytes && d1.uploads?.mismatches.length === 0, JSON.stringify(d1.uploads));
    expect('恢复演练不改动备份目录：文件清单与 db sha256 不变', readdirSync(r1.backupPath).sort().join(',') === backupListingBefore && sha256File(join(r1.backupPath, m1.db.file)) === backupDbShaBefore, '');
    const dLatest = restoreDrill('latest', { backupDir });
    expect('restoreDrill(latest)：选中最新一份备份（第二份）', dLatest.ok && dLatest.backup.db_file === r2.manifest.db.file, JSON.stringify({ latest: dLatest.backup.db_file, r2: r2.manifest.db.file }));
    const dTamper = restoreDrill(join(tmp, 'tamper-db'));
    expect('恢复演练拒绝被篡改的备份：ok=false、中文错误、不打开损坏副本', !dTamper.ok && dTamper.errors.some((e) => e.includes('备份校验未通过')) && dTamper.errors.some((e) => e.includes('sha256')) && dTamper.db === null, JSON.stringify(dTamper.errors));
    const dNone = restoreDrill(undefined, { backupDir: join(tmp, 'no-such-backups') });
    expect('无备份可演练：ok=false 且中文报错', !dNone.ok && dNone.errors.some((e) => e.includes('未找到可演练的备份')), JSON.stringify(dNone.errors));
  }

  // -------------------------------------------------------------------------
  // 6. 保留策略
  // -------------------------------------------------------------------------
  {
    const retDir = join(tmp, 'retention-backups');
    mkdirSync(retDir, { recursive: true });
    const fakeNames: string[] = [];
    for (let i = 0; i < 10; i++) {
      const name = `lifeos-20260101-0000${String(i).padStart(2, '0')}`;
      mkdirSync(join(retDir, name));
      writeFileSync(join(retDir, name, 'manifest.json'), JSON.stringify({ tool: BACKUP_TOOL, format: BACKUP_FORMAT, index: i }));
      fakeNames.push(name);
    }
    // 干扰项：必须是“不动”的
    writeFileSync(join(retDir, 'notes.txt'), 'keep me');
    writeFileSync(join(retDir, 'lifeos-2026-01-01T00-00-00.db'), 'legacy db keep');
    writeFileSync(join(retDir, 'lifeos-2025-01-01T00-00-00-uploads.tar.gz'), 'legacy uploads keep');
    mkdirSync(join(retDir, 'lifeos-20200101-000000')); // 名字符合模式但不是本工具（无 manifest）
    writeFileSync(join(retDir, 'lifeos-20200101-000000', 'readme.txt'), 'foreign dir keep');
    mkdirSync(join(retDir, 'lifeos-20250101-000000')); // 同名模式但 manifest 属于别的工具
    writeFileSync(join(retDir, 'lifeos-20250101-000000', 'manifest.json'), JSON.stringify({ tool: 'other-tool', format: 1 }));
    mkdirSync(join(retDir, 'lifeos-20260101-000000-manual')); // 带后缀，不符合严格模式
    writeFileSync(join(retDir, 'lifeos-20260101-000000-manual', 'manifest.json'), JSON.stringify({ tool: BACKUP_TOOL, format: BACKUP_FORMAT }));
    mkdirSync(join(retDir, 'photos'));
    writeFileSync(join(retDir, 'photos', 'p.jpg'), 'photo keep');
    mkdirSync(join(retDir, '.lifeos-tmp-stale'));
    writeFileSync(join(retDir, 'lifeos-20240101-000000'), 'a plain file named like a batch');

    const decoyPaths = [
      'notes.txt',
      'lifeos-2026-01-01T00-00-00.db',
      'lifeos-2025-01-01T00-00-00-uploads.tar.gz',
      'lifeos-20200101-000000/readme.txt',
      'lifeos-20250101-000000/manifest.json',
      'lifeos-20260101-000000-manual/manifest.json',
      'photos/p.jpg',
      '.lifeos-tmp-stale',
      'lifeos-20240101-000000',
    ];
    const decoyBefore = decoyPaths.map((p) => {
      const full = join(retDir, ...p.split('/'));
      return lstatSync(full).isDirectory() ? 'dir' : sha256File(full);
    });

    process.env['LIFEOS_BACKUP_KEEP'] = '7';
    const removed = pruneBackups(retDir, 7); // 显式 keep=7 与 env 一致
    const remainingOwned = readdirSync(retDir).filter((n) => fakeNames.includes(n)).sort();
    const expectedRemoved = fakeNames.slice(0, 3);
    const expectedRemaining = fakeNames.slice(3);
    const decoyAfter = decoyPaths.map((p) => {
      const full = join(retDir, ...p.split('/'));
      return existsSync(full) ? (lstatSync(full).isDirectory() ? 'dir' : sha256File(full)) : 'MISSING';
    });
    expect('保留策略：10 个假备份只留最近 7 个（删除最旧 3 个）', removed.length === 3 && JSON.stringify(removed) === JSON.stringify(expectedRemoved) && JSON.stringify(remainingOwned) === JSON.stringify(expectedRemaining), JSON.stringify({ removed, remainingOwned }));
    expect('保留策略：其他文件/旧格式备份/陌生目录/非本工具 manifest/带后缀目录/普通文件全部不动', JSON.stringify(decoyBefore) === JSON.stringify(decoyAfter) && decoyPaths.every((p) => existsSync(join(retDir, ...p.split('/')))), JSON.stringify(decoyAfter));
    expect('pruneBackups 读取 env LIFEOS_BACKUP_KEEP（缺省 7）', JSON.stringify(pruneBackups(retDir)) === '[]' && remainingOwned.length === 7, JSON.stringify(pruneBackups(retDir)));
    expect('pruneBackups 对不存在目录返回空数组且不创建目录', JSON.stringify(pruneBackups(join(tmp, 'never-existed'))) === '[]' && !existsSync(join(tmp, 'never-existed')), '');
  }
  {
    const retDir2 = join(tmp, 'retention-real');
    for (let i = 0; i < 3; i++) runBackup({ dbPath, uploadsDir, backupDir: retDir2, keep: 2 });
    const items = listBackups(retDir2);
    const allOk = items.length === 2 && items.every((it) => verifyBackup(it.path).ok);
    expect('真实 runBackup(keep=2) 连续 3 次：只留最新 2 份且均可校验', allOk, JSON.stringify(items.map((i) => i.batch)));
    const noTmp = readdirSync(retDir2).every((n) => !n.startsWith('.lifeos-tmp-'));
    expect('真实备份后备份目录无临时目录残留', noTmp, JSON.stringify(readdirSync(retDir2)));
  }

  // -------------------------------------------------------------------------
  // 7. 同路径拒绝 / 边界错误
  // -------------------------------------------------------------------------
  {
    const tinyDb = join(tmp, 'same-path.db');
    const d = new Database(tinyDb);
    d.exec('CREATE TABLE t (x)');
    d.close();
    const sameErr = captureError(() => snapshotDatabase(tinyDb, tinyDb));
    expect('snapshotDatabase 源/目标同一路径 → 拒绝且中文报错', sameErr.includes('同一路径'), sameErr);
    const sameErr2 = captureError(() => snapshotDatabase(tinyDb, join(tmp, '.', 'same-path.db')));
    expect('snapshotDatabase 同一路径（带 . 规范化）→ 拒绝', sameErr2.includes('同一路径'), sameErr2);
    const runErr = captureError(() => runBackup({ dbPath: tinyDb, uploadsDir, backupDir: tinyDb }));
    expect('runBackup 备份目录与源数据库为同一路径 → 拒绝', runErr.includes('同一路径'), runErr);
    const upErr = captureError(() => runBackup({ dbPath: tinyDb, uploadsDir, backupDir: join(uploadsDir, 'backups-inside') }));
    expect('runBackup 备份目录位于 uploads 源目录内 → 拒绝且不创建目录', upErr.includes('uploads') && !existsSync(join(uploadsDir, 'backups-inside')), upErr);
    const missingErr = captureError(() => runBackup({ dbPath: join(tmp, 'missing.db'), uploadsDir, backupDir, keep: 7 }));
    expect('runBackup 源数据库不存在 → 中文报错且不产生备份', missingErr.includes('源数据库不存在') && listBackups(backupDir).length === 2, missingErr);
    const existsErr = captureError(() => snapshotDatabase(tinyDb, tinyDb));
    expect('snapshotDatabase 目标已存在/同路径 → 拒绝', existsErr.length > 0, existsErr);
  }

  // -------------------------------------------------------------------------
  // 8. 空 uploads / 缺失 uploads：也生成空目录并记录
  // -------------------------------------------------------------------------
  {
    const emptyRoot = join(tmp, 'empty-case');
    const emptyData = join(emptyRoot, 'data');
    mkdirSync(emptyData, { recursive: true });
    const emptyDb = join(emptyData, 'lifeos.db');
    const edb = new Database(emptyDb);
    edb.pragma('journal_mode = WAL');
    edb.exec(`CREATE TABLE members (id TEXT PRIMARY KEY, name TEXT); CREATE TABLE transactions (id TEXT PRIMARY KEY, owner_id TEXT REFERENCES members(id), amount REAL);`);
    edb.prepare(`INSERT INTO members VALUES ('m1', '我')`).run();
    edb.prepare(`INSERT INTO transactions VALUES ('t1', 'm1', 1.5)`).run();
    edb.close();
    const emptyUploads = join(emptyData, 'uploads');
    mkdirSync(emptyUploads);
    const emptyBackups = join(emptyRoot, 'backups');

    const er = runBackup({ dbPath: emptyDb, uploadsDir: emptyUploads, backupDir: emptyBackups, keep: 7 });
    const em = er.manifest;
    expect('空 uploads 源目录：manifest 记录 source_present=true、0 文件/0 字节，仍生成 uploads/ 空目录', em.uploads.source_present === true && em.uploads.file_count === 0 && em.uploads.total_bytes === 0 && em.uploads.files.length === 0 && existsSync(join(er.backupPath, 'uploads')) && lstatSync(join(er.backupPath, 'uploads')).isDirectory(), JSON.stringify(em.uploads));
    const ev = verifyBackup(er.manifestPath);
    const ed = restoreDrill(er.manifestPath);
    expect('空 uploads 备份 verify 与 restoreDrill 均成功（uploads.matched=true、0 文件）', ev.ok && ed.ok && ed.uploads?.matched === true && ed.uploads?.file_count === 0 && ed.db?.integrity_check === 'ok' && ed.db?.row_counts['members'] === 1 && ed.db?.row_counts['transactions'] === 1, JSON.stringify({ verify: ev.errors, drill: ed.errors }));

    const missingUploads = join(emptyData, 'uploads-not-there');
    const er2 = runBackup({ dbPath: emptyDb, uploadsDir: missingUploads, backupDir: emptyBackups, keep: 7 });
    expect('缺失 uploads 源目录：记录 source_present=false，仍生成空 uploads/ 目录', er2.manifest.uploads.source_present === false && er2.manifest.uploads.file_count === 0 && existsSync(join(er2.backupPath, 'uploads')) && verifyBackup(er2.manifestPath).ok && restoreDrill(er2.backupPath).ok, JSON.stringify(er2.manifest.uploads));
  }

  // -------------------------------------------------------------------------
  // 9. CLI：--run / --verify / --drill / --list --json 与退出码
  // -------------------------------------------------------------------------
  {
    const require = createRequire(import.meta.url);
    let tsxCli = '';
    try {
      tsxCli = join(dirname(require.resolve('tsx/package.json')), 'dist', 'cli.mjs');
    } catch {
      tsxCli = '';
    }
    if (!tsxCli || !existsSync(tsxCli)) {
      const candidates = [join(serverDir, 'node_modules', 'tsx', 'dist', 'cli.mjs'), join(serverDir, '..', 'node_modules', 'tsx', 'dist', 'cli.mjs')];
      tsxCli = candidates.find((p) => existsSync(p)) ?? '';
    }
    expect('找到 tsx CLI 以运行子进程测试', tsxCli !== '' && existsSync(tsxCli), tsxCli);
    const cliPath = join(serverDir, 'scripts', 'backup-run.mts');
    const baseEnv: NodeJS.ProcessEnv = { ...process.env, LIFEOS_DB_PATH: dbPath, LIFEOS_UPLOADS_DIR: uploadsDir, LIFEOS_BACKUP_DIR: backupDir, LIFEOS_BACKUP_KEEP: '7' };
    const runCli = (args: string[], env: NodeJS.ProcessEnv = baseEnv) => {
      const r = spawnSync(process.execPath, [tsxCli, cliPath, ...args], { cwd: serverDir, env, encoding: 'utf8', timeout: 120000 });
      return { status: r.status, stdout: r.stdout ?? '', stderr: r.stderr ?? '' };
    };
    const dirSnapshot = (dir: string): string =>
      readdirSync(dir, { withFileTypes: true })
        .map((e) => `${e.name}:${e.isDirectory() ? 'd' : 'f'}:${statSync(join(dir, e.name)).mtimeMs}`)
        .sort()
        .join('|');

    const listBefore = dirSnapshot(backupDir);
    const listRes = runCli(['--list', '--json']);
    let listJson: Array<{ batch: string; valid_manifest: boolean }> = [];
    try {
      listJson = JSON.parse(listRes.stdout) as Array<{ batch: string; valid_manifest: boolean }>;
    } catch {
      listJson = [];
    }
    expect('CLI --list --json：退出码 0、列出 2 份备份且不修改/新增任何文件', listRes.status === 0 && listJson.length === 2 && listJson.every((i) => i.valid_manifest) && dirSnapshot(backupDir) === listBefore, JSON.stringify({ status: listRes.status, out: listRes.stdout.slice(0, 300), err: listRes.stderr.slice(0, 300) }));

    const noDir = join(tmp, 'cli-list-no-dir');
    const listNone = runCli(['--list', '--json'], { ...baseEnv, LIFEOS_BACKUP_DIR: noDir });
    expect('CLI --list 对不存在的备份目录：退出码 0、输出 [] 且不创建目录（只读）', listNone.status === 0 && listNone.stdout.trim() === '[]' && !existsSync(noDir), JSON.stringify({ status: listNone.status, out: listNone.stdout, created: existsSync(noDir) }));

    const verGood = runCli(['--verify', r1.manifestPath, '--json']);
    let verGoodJson: { ok?: boolean } = {};
    try {
      verGoodJson = JSON.parse(verGood.stdout) as { ok?: boolean };
    } catch {
      verGoodJson = {};
    }
    expect('CLI --verify 正常备份：退出码 0、JSON ok=true', verGood.status === 0 && verGoodJson.ok === true, JSON.stringify({ status: verGood.status, err: verGood.stderr.slice(0, 300) }));

    const verBad = runCli(['--verify', join(tmp, 'tamper-upload'), '--json']);
    let verBadJson: { ok?: boolean; errors?: string[] } = {};
    try {
      verBadJson = JSON.parse(verBad.stdout) as { ok?: boolean; errors?: string[] };
    } catch {
      verBadJson = {};
    }
    expect('CLI --verify 篡改备份：退出码 1、JSON ok=false、stderr 中文错误清晰', verBad.status === 1 && verBadJson.ok === false && Array.isArray(verBadJson.errors) && verBadJson.errors.some((e) => e.includes('sha256')) && verBad.stderr.includes('sha256'), JSON.stringify({ status: verBad.status, out: verBad.stdout.slice(0, 300), err: verBad.stderr.slice(0, 300) }));

    const drillGood = runCli(['--drill', r1.backupPath, '--json']);
    let drillJson: { ok?: boolean; db?: { integrity_check?: string }; uploads?: { matched?: boolean } } = {};
    try {
      drillJson = JSON.parse(drillGood.stdout) as typeof drillJson;
    } catch {
      drillJson = {};
    }
    expect('CLI --drill：退出码 0、stdout 为 JSON 报告且 integrity_check=ok、uploads.matched=true', drillGood.status === 0 && drillJson.ok === true && drillJson.db?.integrity_check === 'ok' && drillJson.uploads?.matched === true, JSON.stringify({ status: drillGood.status, out: drillGood.stdout.slice(0, 300), err: drillGood.stderr.slice(0, 300) }));

    const drillLatest = runCli(['--drill', '--json']);
    let drillLatestJson: { ok?: boolean; backup?: { db_file?: string } } = {};
    try {
      drillLatestJson = JSON.parse(drillLatest.stdout) as typeof drillLatestJson;
    } catch {
      drillLatestJson = {};
    }
    expect('CLI --drill（缺省取最新）：退出码 0 且演练的是最新一份', drillLatest.status === 0 && drillLatestJson.ok === true && drillLatestJson.backup?.db_file === r2.manifest.db.file, JSON.stringify({ status: drillLatest.status, err: drillLatest.stderr.slice(0, 300) }));

    const drillBad = runCli(['--drill', join(tmp, 'tamper-db'), '--json']);
    let drillBadJson: { ok?: boolean; errors?: string[] } = {};
    try {
      drillBadJson = JSON.parse(drillBad.stdout) as { ok?: boolean; errors?: string[] };
    } catch {
      drillBadJson = {};
    }
    expect('CLI --drill 篡改备份：退出码 1、JSON ok=false、stderr 中文错误', drillBad.status === 1 && drillBadJson.ok === false && drillBad.stderr.includes('演练失败'), JSON.stringify({ status: drillBad.status, err: drillBad.stderr.slice(0, 300) }));

    // CLI --run：使用全新的临时备份目录/临时库/临时 uploads，不触碰真实数据
    cliTmpBackupDir = join(tmp, 'cli-run-backups');
    cliTmpData = { db: join(tmp, 'cli-run-data', 'lifeos.db'), uploads: join(tmp, 'cli-run-data', 'uploads') };
    mkdirSync(dirname(cliTmpData.db), { recursive: true });
    mkdirSync(cliTmpData.uploads, { recursive: true });
    cpSync(dbPath, cliTmpData.db);
    rmSync(`${cliTmpData.db}-wal`, { force: true });
    rmSync(`${cliTmpData.db}-shm`, { force: true });
    writeFileSync(join(cliTmpData.uploads, 'hello.txt'), 'cli-run upload');
    mkdirSync(join(cliTmpData.uploads, 'nested'));
    writeFileSync(join(cliTmpData.uploads, 'nested', 'empty.bin'), Buffer.alloc(0));
    const runEnv: NodeJS.ProcessEnv = { ...process.env, LIFEOS_DB_PATH: cliTmpData.db, LIFEOS_UPLOADS_DIR: cliTmpData.uploads, LIFEOS_BACKUP_DIR: cliTmpBackupDir, LIFEOS_BACKUP_KEEP: '7' };
    const runRes = runCli(['--run', '--json'], runEnv);
    let runJson: { ok?: boolean; manifestPath?: string; manifest?: BackupManifest } = {};
    try {
      runJson = JSON.parse(runRes.stdout) as typeof runJson;
    } catch {
      runJson = {};
    }
    const runVerify = runJson.manifestPath ? verifyBackup(runJson.manifestPath) : null;
    expect('CLI --run --json：退出码 0、生成新批次并可被 verify 通过（uploads 2 文件）', runRes.status === 0 && runJson.ok === true && !!runJson.manifest && runJson.manifest.uploads.file_count === 2 && runVerify?.ok === true && /^\d{8}-\d{6}$/.test(runJson.manifest.timestamp), JSON.stringify({ status: runRes.status, ok: runJson.ok, files: runJson.manifest?.uploads.file_count, timestamp: runJson.manifest?.timestamp, err: runRes.stderr.slice(0, 300), verify: runVerify?.errors }));

    const badArgs = runCli(['--verify']);
    expect('CLI 参数错误（--verify 缺路径）：退出码 2 且 stderr 为中文用法说明', badArgs.status === 2 && badArgs.stderr.includes('参数错误') && badArgs.stderr.includes('--verify'), JSON.stringify({ status: badArgs.status, err: badArgs.stderr.slice(0, 200) }));
    const multiAction = runCli(['--run', '--list']);
    expect('CLI 同时给多个动作：退出码 2', multiAction.status === 2 && multiAction.stderr.includes('一次只能执行一个动作'), JSON.stringify({ status: multiAction.status, err: multiAction.stderr.slice(0, 200) }));
    const helpRes = runCli(['--help']);
    expect('CLI --help：退出码 0 且列出全部动作', helpRes.status === 0 && ['--run', '--verify', '--drill', '--list', '--json'].every((f) => helpRes.stdout.includes(f)), JSON.stringify({ status: helpRes.status }));
    const listHuman = runCli(['--list']);
    expect('CLI --list（人类可读）：退出码 0 且包含批次名', listHuman.status === 0 && listHuman.stdout.includes(r1.backupPath.split(/[\\/]/).pop() ?? ''), JSON.stringify({ status: listHuman.status, out: listHuman.stdout.slice(0, 300) }));
  }
}

try {
  await main();
} catch (err) {
  console.error(`[check-backup] 未捕获异常：${errMsg(err)}`);
  if (err instanceof Error && err.stack) console.error(err.stack);
  checks.push({ name: '测试脚本无未捕获异常', ok: false, detail: errMsg(err) });
} finally {
  try {
    writer?.close();
  } catch {
    /* ignore */
  }
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* 临时目录清理失败不影响结果 */
  }
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
