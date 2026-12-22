/**
 * 备份路径 / 保留策略 / 批次恢复回归（§13.1 V1/V2/V3/V5）：npx tsx scripts/check-backup-paths.mts
 * 全部在 mkdtemp 临时目录中运行，不触碰真实 server/data。
 *
 * 覆盖：
 *  1) 配置映射（V2）：LIFEOS_DB_PATH / LIFEOS_UPLOADS_DIR / LIFEOS_BACKUP_DIR 与旧名 DB_PATH / UPLOAD_DIR / BACKUP_DIR；
 *     保留份数优先级 LIFEOS_BACKUP_KEEP > BACKUP_KEEP > 默认 7；容器路径映射见 docker-compose.yml（静态检查）；
 *  2) 带测试附件的记录备份：runBackup 产出批次目录，manifest 含测试附件，verifyBackup 通过；
 *  3) 备份目录不可写时给出含路径与权限提示的中文错误（不静默失败）；
 *  4) 保留策略（V3）：默认 7；默认配置下既有 14 份不主动缩减（>=14 按 14 滚动）；显式配置按显式值清理；
 *  5) 定时计划（V5）：Asia/Shanghai 每日 03:00 的 nextScheduledBackup 与 getBackupStatus 输出；
 *  6) 批次恢复（V1）：完整批次恢复（DB+uploads+附件数）、缺附件必须失败、--db-only/--skip-uploads 只恢复数据库、
 *     篡改失败且目标不变、旧 .db 无归档仍兼容（警告+仅数据库）、dry-run 不改动。
 *
 * 容器重建本身无法在本机执行（环境边界）；脚本只验证宿主路径/权限错误与恢复行为。
 */
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  cpSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import {
  BACKUP_FORMAT,
  BACKUP_TOOL,
  effectivePruneKeep,
  formatStamp,
  getBackupStatus,
  nextScheduledBackup,
  pruneBackups,
  resolveBackupConfig,
  runBackup,
  sha256File,
  verifyBackup,
} from '../src/lib/backup.js';

const here = dirname(fileURLToPath(import.meta.url));
const serverDir = resolve(here, '..');
const projectDir = resolve(serverDir, '..');
const schemaPath = join(serverDir, 'src', 'db', 'schema.sql');

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-backup-paths-'));
const dataDir = join(tmp, 'data');
const dbPath = join(dataDir, 'lifeos.db');
const uploadsDir = join(tmp, 'custom-uploads'); // 故意与 DB 不同级，验证显式 uploads 目录
const backupDir = join(tmp, 'custom-backups');
const stateFile = join(dataDir, '.lifeos-backup-state.json');

process.env['LIFEOS_DB_PATH'] = dbPath;
process.env['LIFEOS_UPLOADS_DIR'] = uploadsDir;
process.env['LIFEOS_BACKUP_DIR'] = backupDir;
process.env['LIFEOS_BACKUP_STATE_FILE'] = stateFile;
delete process.env['LIFEOS_BACKUP_KEEP'];
delete process.env['BACKUP_KEEP'];
delete process.env['DB_PATH'];
delete process.env['UPLOAD_DIR'];
delete process.env['BACKUP_DIR'];
// 阻止 dotenv 从 server/.env 注入其它值（已存在的 process.env 不会被覆盖；这里清掉可能的干扰）
for (const k of ['BACKUP_KEEP', 'DB_PATH', 'BACKUP_DIR']) delete process.env[k];

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}
const sha = (buf: Buffer): string => createHash('sha256').update(buf).digest('hex');
const errMsg = (e: unknown): string => (e instanceof Error ? e.message : String(e));
function captureError(fn: () => unknown): string {
  try {
    fn();
    return '';
  } catch (e) {
    return errMsg(e);
  }
}
const silentLogger = { log: () => {}, warn: () => {} };

function makeOwnedBatches(dir: string, count: number, startDay = 1): string[] {
  mkdirSync(dir, { recursive: true });
  const names: string[] = [];
  for (let i = 0; i < count; i++) {
    const day = startDay + i;
    const stamp = `202601${String(day).padStart(2, '0')}-030000`;
    const name = `lifeos-${stamp}`;
    mkdirSync(join(dir, name), { recursive: true });
    writeFileSync(join(dir, name, 'manifest.json'), JSON.stringify({ tool: BACKUP_TOOL, format: BACKUP_FORMAT, seq: i }));
    names.push(name);
  }
  return names.sort();
}

function treeOf(dir: string): Record<string, string> {
  const out: Record<string, string> = {};
  const walk = (abs: string, rel: string): void => {
    if (!existsSync(abs)) return;
    for (const e of readdirSync(abs, { withFileTypes: true })) {
      const childAbs = join(abs, e.name);
      const childRel = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) walk(childAbs, childRel);
      else if (e.isFile()) out[childRel] = `${statSync(childAbs).size}:${sha(readFileSync(childAbs))}`;
    }
  };
  walk(dir, '');
  return out;
}

function dbSummary(path: string): { integrity: string[]; tx: Array<{ id: string; amount: number }>; members: string[] } {
  const d = new Database(path, { readonly: true, fileMustExist: true });
  try {
    const integrity = (d.pragma('integrity_check') as Array<{ integrity_check: string }>).map((r) => r.integrity_check);
    const tx = d.prepare('SELECT id, amount FROM transactions ORDER BY id').all() as Array<{ id: string; amount: number }>;
    const members = (d.prepare('SELECT id FROM members ORDER BY id').all() as Array<{ id: string }>).map((r) => r.id);
    return { integrity, tx, members };
  } finally {
    d.close();
  }
}

async function main(): Promise<void> {
  // -------------------------------------------------------------------------
  // 1. 配置映射与优先级
  // -------------------------------------------------------------------------
  {
    const cfg = resolveBackupConfig();
    expect(
      'LIFEOS_* 显式映射：DB / uploads / backups 路径按环境变量解析',
      cfg.dbPath === resolve(dbPath) && cfg.uploadsDir === resolve(uploadsDir) && cfg.backupDir === resolve(backupDir),
      JSON.stringify(cfg),
    );
    expect('未配置保留份数时有效 keep=7（新工具默认），来源 default', cfg.keep === 7 && cfg.keepSource === 'default', JSON.stringify(cfg));

    // 旧变量名兼容
    const saved = {
      db: process.env['LIFEOS_DB_PATH'],
      up: process.env['LIFEOS_UPLOADS_DIR'],
      bk: process.env['LIFEOS_BACKUP_DIR'],
    };
    delete process.env['LIFEOS_DB_PATH'];
    delete process.env['LIFEOS_UPLOADS_DIR'];
    delete process.env['LIFEOS_BACKUP_DIR'];
    process.env['DB_PATH'] = dbPath;
    process.env['UPLOAD_DIR'] = uploadsDir;
    process.env['BACKUP_DIR'] = backupDir;
    process.env['BACKUP_KEEP'] = '14';
    const legacy = resolveBackupConfig();
    expect(
      '旧变量名 DB_PATH / UPLOAD_DIR / BACKUP_DIR / BACKUP_KEEP=14 兼容：有效 keep=14（legacy_env）',
      legacy.dbPath === resolve(dbPath) &&
        legacy.uploadsDir === resolve(uploadsDir) &&
        legacy.backupDir === resolve(backupDir) &&
        legacy.keep === 14 &&
        legacy.keepSource === 'legacy_env',
      JSON.stringify(legacy),
    );
    process.env['LIFEOS_BACKUP_KEEP'] = '7';
    const both = resolveBackupConfig();
    expect('同时设置 LIFEOS_BACKUP_KEEP=7 与 BACKUP_KEEP=14：新变量优先（env, 7）', both.keep === 7 && both.keepSource === 'env', JSON.stringify(both));
    delete process.env['LIFEOS_BACKUP_KEEP'];
    delete process.env['BACKUP_KEEP'];
    delete process.env['DB_PATH'];
    delete process.env['UPLOAD_DIR'];
    delete process.env['BACKUP_DIR'];
    process.env['LIFEOS_DB_PATH'] = saved.db;
    process.env['LIFEOS_UPLOADS_DIR'] = saved.up;
    process.env['LIFEOS_BACKUP_DIR'] = saved.bk;

    // docker-compose 静态对齐：显式映射三个 LIFEOS_* 路径且默认不把 BACKUP_KEEP 写死为 14
    const compose = readFileSync(join(projectDir, 'docker-compose.yml'), 'utf8');
    expect(
      'docker-compose.yml 显式映射 LIFEOS_DB_PATH / LIFEOS_UPLOADS_DIR / LIFEOS_BACKUP_DIR（/data 持久卷）',
      compose.includes('LIFEOS_DB_PATH: /data/lifeos.db') &&
        compose.includes('LIFEOS_UPLOADS_DIR: /data/uploads') &&
        compose.includes('LIFEOS_BACKUP_DIR: /data/backups') &&
        compose.includes('DB_PATH: /data/lifeos.db') &&
        !/BACKUP_KEEP:\s*\$\{BACKUP_KEEP:-14\}/.test(compose),
      '',
    );
  }

  // -------------------------------------------------------------------------
  // 2. 造库 + 测试附件，备份并校验
  // -------------------------------------------------------------------------
  mkdirSync(dataDir, { recursive: true });
  mkdirSync(uploadsDir, { recursive: true });
  writeFileSync(join(uploadsDir, 'test-attachment.txt'), 'attachment content v1');
  writeFileSync(join(uploadsDir, 'photo.txt'), Buffer.alloc(128, 7));
  const db = new Database(dbPath);
  try {
    db.pragma('journal_mode = WAL');
    db.exec(readFileSync(schemaPath, 'utf8'));
    const ts = new Date().toISOString();
    db.prepare(
      `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
       VALUES ('m1', '我', 'hash-m1', 'admin', ?, 1, ?, ?)`,
    ).run(ts, ts, ts);
    db.prepare(
      `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?, ?, ?)`,
    ).run('tx-1', 12.5, 'expense', '2026-05-01T10:00:00.000Z', ts, ts);
    db.prepare(
      `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?, ?, ?)`,
    ).run('tx-2', 30, 'income', '2026-05-02T10:00:00.000Z', ts, ts);
  } finally {
    db.close();
  }

  const r1 = runBackup();
  const m1 = r1.manifest;
  expect(
    'runBackup 产出批次目录并包含测试附件（manifest 记录 2 个 uploads 文件、verifyBackup 通过）',
    m1.uploads.file_count === 2 &&
      m1.uploads.files.some((f) => f.path === 'test-attachment.txt' && f.sha256 === sha(Buffer.from('attachment content v1'))) &&
      verifyBackup(r1.backupPath).ok,
    JSON.stringify(m1.uploads.files),
  );
  expect(
    '备份状态文件记录最近成功（last_status=ok、last_success_at 非空）',
    existsSync(stateFile) && JSON.parse(readFileSync(stateFile, 'utf8')).last_status === 'ok',
    stateFile,
  );

  // 3. 备份目录不可写（用“父路径是文件”稳定触发创建失败）
  {
    const blocker = join(tmp, 'blocker-file');
    writeFileSync(blocker, 'not a directory');
    const err = captureError(() => runBackup({ backupDir: join(blocker, 'sub'), keep: 7 }));
    expect('备份目录无法创建/不可写：中文错误含“备份目录”与“权限”提示', err.includes('备份目录') && err.includes('权限'), err);
  }

  // 4. 保留策略
  {
    expect('effectivePruneKeep：显式 keep=7 严格按 7 清理', effectivePruneKeep(20, 7, true) === 7, '');
    expect('effectivePruneKeep：默认 keep=7 且已有 14 份 → 不缩减（按 14 滚动）', effectivePruneKeep(14, 7, false) === 14 && effectivePruneKeep(15, 7, false) === 14, '');
    expect('effectivePruneKeep：默认 keep=7 且新建实例 10 份 → 正常清理到 7', effectivePruneKeep(10, 7, false) === 7, '');
    expect('effectivePruneKeep：旧配置显式 14 → 14', effectivePruneKeep(20, 14, true) === 14, '');

    // 默认配置 + 既有 14 份：不主动缩减
    const dir14 = join(tmp, 'ret-default-14');
    makeOwnedBatches(dir14, 14);
    delete process.env['LIFEOS_BACKUP_KEEP'];
    delete process.env['BACKUP_KEEP'];
    const removed14 = pruneBackups(dir14);
    expect('默认配置（无 KEEP 变量）下既有 14 份批次：pruneBackups 不删除任何一份', removed14.length === 0 && readdirSync(dir14).filter((n) => n.startsWith('lifeos-')).length === 14, JSON.stringify(removed14));

    // 再来一份（15 份）→ 只清理超过 14 的最旧 1 份
    makeOwnedBatches(dir14, 1, 20);
    const removed15 = pruneBackups(dir14);
    const remain15 = readdirSync(dir14).filter((n) => n.startsWith('lifeos-')).sort();
    expect('默认配置 15 份 → 仅清理最旧 1 份，保留 14 份（不缩减到 7）', removed15.length === 1 && remain15.length === 14 && !remain15.includes(removed15[0]!), JSON.stringify({ removed15, remain15 }));

    // 显式 LIFEOS_BACKUP_KEEP=7 → 按 7 清理
    const dirExplicit = join(tmp, 'ret-explicit-7');
    makeOwnedBatches(dirExplicit, 14);
    process.env['LIFEOS_BACKUP_KEEP'] = '7';
    const removedExp = pruneBackups(dirExplicit);
    expect('显式 LIFEOS_BACKUP_KEEP=7：已有 14 份清理到 7 份（显式配置生效）', removedExp.length === 7 && readdirSync(dirExplicit).filter((n) => n.startsWith('lifeos-')).length === 7, JSON.stringify(removedExp));
    delete process.env['LIFEOS_BACKUP_KEEP'];

    // 新实例少量备份：默认 7 滚动
    const dirFresh = join(tmp, 'ret-fresh');
    makeOwnedBatches(dirFresh, 10);
    const removedFresh = pruneBackups(dirFresh);
    expect('默认配置新建实例 10 份 → 清理到 7 份（新默认 7）', removedFresh.length === 3 && readdirSync(dirFresh).filter((n) => n.startsWith('lifeos-')).length === 7, JSON.stringify(removedFresh));

    // 旧配置 BACKUP_KEEP=14 显式：16 份清到 14
    const dirLegacy = join(tmp, 'ret-legacy-14');
    makeOwnedBatches(dirLegacy, 16);
    process.env['BACKUP_KEEP'] = '14';
    const removedLegacy = pruneBackups(dirLegacy);
    delete process.env['BACKUP_KEEP'];
    expect('旧配置 BACKUP_KEEP=14：16 份按 14 滚动（清 2 留 14）', removedLegacy.length === 2 && readdirSync(dirLegacy).filter((n) => n.startsWith('lifeos-')).length === 14, JSON.stringify(removedLegacy));
  }

  // 5. 定时计划 / 状态输出（Asia/Shanghai 03:00）
  {
    const a = nextScheduledBackup(new Date('2026-12-21T10:00:00.000Z')); // 上海 18:00 → 次日 03:00
    const b = nextScheduledBackup(new Date('2026-12-20T18:00:00.000Z')); // 上海 21 日 02:00 → 当日 03:00
    expect(
      'nextScheduledBackup：Asia/Shanghai 每日 03:00（UTC+8），跨日正确',
      a.timezone === 'Asia/Shanghai' &&
        a.cron === '0 3 * * *' &&
        a.next_run_at === '2026-12-21T19:00:00.000Z' &&
        a.next_run_local === '2026-12-22T03:00:00+08:00' &&
        b.next_run_at === '2026-12-20T19:00:00.000Z' &&
        b.next_run_local === '2026-12-21T03:00:00+08:00',
      JSON.stringify({ a, b }),
    );
    const st = getBackupStatus();
    expect(
      'getBackupStatus：有效 keep=7、来源 default、时区/计划/最近备份（已校验）与数量',
      st.effective_keep === 7 &&
        st.keep_source === 'default' &&
        st.timezone === 'Asia/Shanghai' &&
        st.schedule === '0 3 * * *' &&
        typeof st.next_run_local === 'string' &&
        st.count === 1 &&
        st.last_backup?.verified === true &&
        st.last_backup?.name === st.last_backup?.batch &&
        st.last_attempt !== null &&
        typeof st.last_attempt?.at === 'string' &&
        typeof st.last_attempt?.success_at === 'string' &&
        st.default_keep === 7 &&
        st.legacy_default_keep === 14,
      JSON.stringify(st),
    );
  }

  // -------------------------------------------------------------------------
  // 6. 批次恢复（V1）
  // -------------------------------------------------------------------------
  const restoreMod = await import('../src/restore.js');
  const { parseRestoreArgs, restoreBackup, RestoreError } = restoreMod;

  const expectedUploads = treeOf(uploadsDir);
  const expectedDb = dbSummary(dbPath);
  const baselineUploads = expectedUploads;

  // 6.1 完整批次恢复到全新目录
  {
    const fresh = join(tmp, 'restore-fresh');
    const opts = parseRestoreArgs(['--backup', r1.backupPath, '--data-dir', fresh]);
    expect('parseRestoreArgs 接受批次目录（--data-dir 全新目录，无需 --force）', opts !== 'help' && !opts.dryRun && opts.skipUploads === false, '');
    const res = restoreBackup(opts as Exclude<typeof opts, 'help'>, silentLogger);
    expect(
      '批次恢复：DB 与 uploads 一起恢复（附件数一致、测试附件存在、数据一致）',
      res.ok &&
        res.format === 'batch' &&
        res.uploads_restored === true &&
        res.uploads_files === m1.uploads.file_count &&
        JSON.stringify(treeOf(join(fresh, 'uploads'))) === JSON.stringify(baselineUploads) &&
        JSON.stringify(dbSummary(join(fresh, 'lifeos.db'))) === JSON.stringify(expectedDb) &&
        res.missing_key_tables.includes('payment_events') === false,
      JSON.stringify({ res, uploads: treeOf(join(fresh, 'uploads')) }),
    );
    // 覆盖已有目标（--force）并保留旧库/旧 uploads
    const targetData = join(tmp, 'restore-target');
    mkdirSync(targetData, { recursive: true });
    cpSync(join(fresh, 'lifeos.db'), join(targetData, 'lifeos.db'));
    cpSync(join(fresh, 'uploads'), join(targetData, 'uploads'), { recursive: true });
    writeFileSync(join(targetData, 'uploads', 'extra.txt'), 'extra live');
    const d = new Database(join(targetData, 'lifeos.db'));
    d.prepare(`UPDATE transactions SET amount = 99 WHERE id = 'tx-1'`).run();
    d.close();
    const res2 = restoreBackup(parseRestoreArgs(['--backup', r1.backupPath, '--data-dir', targetData, '--force']) as any, silentLogger);
    expect(
      '批次恢复（--force 覆盖）：旧库/旧 uploads 改名保留为 pre-restore，额外附件消失、数据回到备份时',
      res2.ok &&
        !!res2.old_db_kept &&
        !!res2.old_uploads_kept &&
        existsSync(join(targetData, 'uploads', '.none')) === false &&
        !existsSync(join(targetData, 'uploads', 'extra.txt')) &&
        existsSync(res2.old_uploads_kept!) &&
        existsSync(join(res2.old_uploads_kept!, 'extra.txt')) &&
        JSON.stringify(dbSummary(join(targetData, 'lifeos.db'))) === JSON.stringify(expectedDb) &&
        JSON.stringify(treeOf(join(targetData, 'uploads'))) === JSON.stringify(baselineUploads),
      JSON.stringify({ oldDb: res2.old_db_kept, oldUp: res2.old_uploads_kept }),
    );
  }

  // 6.2 批次缺附件 → 整套恢复失败（且目标不变）
  {
    const missingBatch = join(tmp, 'batch-missing-uploads');
    cpSync(r1.backupPath, missingBatch, { recursive: true });
    rmSync(join(missingBatch, 'uploads', 'test-attachment.txt'), { force: true });
    const target = join(tmp, 'restore-missing-target');
    const err = captureError(() => restoreBackup(parseRestoreArgs(['--backup', missingBatch, '--data-dir', target]) as any, silentLogger));
    expect(
      '批次缺附件（manifest 记录的 uploads 文件不存在）：整套恢复失败、中文错误、目标目录未产生数据库',
      err.length > 0 && err.includes('批次目录校验未通过') && err.includes('uploads 缺少文件') && !existsSync(join(target, 'lifeos.db')),
      err,
    );
    // 整个 uploads 目录缺失也同样失败（verifyBackup 报 uploads 备份目录不存在）
    const missingDirBatch = join(tmp, 'batch-missing-uploads-dir');
    cpSync(r1.backupPath, missingDirBatch, { recursive: true });
    rmSync(join(missingDirBatch, 'uploads'), { recursive: true, force: true });
    const err2 = captureError(() => restoreBackup(parseRestoreArgs(['--backup', missingDirBatch, '--data-dir', target]) as any, silentLogger));
    expect(
      '批次整个 uploads 目录缺失：默认恢复失败并报 uploads 目录不存在',
      err2.includes('批次目录校验未通过') && err2.includes('uploads 备份目录不存在') && !existsSync(join(target, 'lifeos.db')),
      err2,
    );
    // 显式 --db-only 才允许跳过 uploads
    const resDbOnly = restoreBackup(parseRestoreArgs(['--backup', missingDirBatch, '--data-dir', target, '--db-only']) as any, silentLogger);
    expect(
      '--db-only：缺 uploads 批次可只恢复数据库（uploads_restored=false、数据一致）',
      resDbOnly.ok &&
        resDbOnly.uploads_restored === false &&
        resDbOnly.uploads_files === 0 &&
        JSON.stringify(dbSummary(join(target, 'lifeos.db'))) === JSON.stringify(expectedDb) &&
        !existsSync(join(target, 'uploads')),
      JSON.stringify(resDbOnly),
    );
    // --skip-uploads 与 --db-only 等价
    const target2 = join(tmp, 'restore-skip-target');
    const resSkip = restoreBackup(parseRestoreArgs(['--backup', missingBatch, '--data-dir', target2, '--skip-uploads']) as any, silentLogger);
    expect(
      '--skip-uploads：缺单个附件的批次也可只恢复数据库（跳过 uploads 校验与恢复）',
      resSkip.ok && resSkip.uploads_restored === false && existsSync(join(target2, 'lifeos.db')),
      JSON.stringify(resSkip),
    );
    // 参数冲突
    const conflict = captureError(() => parseRestoreArgs(['--backup', r1.backupPath, '--db-only', '--uploads-archive', join(tmp, 'x.tar.gz')]));
    expect('--db-only 与 --uploads-archive 冲突 → 参数错误', conflict.includes('--skip-uploads') && conflict.includes('--uploads-archive'), conflict);
  }

  // 6.3 篡改批次（db / uploads / manifest 路径）→ 失败且目标不变、可回滚
  {
    const tampered = join(tmp, 'batch-tampered-upload');
    cpSync(r1.backupPath, tampered, { recursive: true });
    const p = join(tampered, 'uploads', 'test-attachment.txt');
    const buf = readFileSync(p);
    buf[0] = (buf[0] ?? 0) ^ 0xff;
    writeFileSync(p, buf);
    const target = join(tmp, 'restore-tamper-target');
    mkdirSync(join(target, 'uploads'), { recursive: true });
    writeFileSync(join(target, 'lifeos.db'), 'existing-live-db');
    writeFileSync(join(target, 'uploads', 'live.txt'), 'live');
    const beforeDb = sha(readFileSync(join(target, 'lifeos.db')));
    const beforeUp = treeOf(join(target, 'uploads'));
    const err = captureError(() => restoreBackup(parseRestoreArgs(['--backup', tampered, '--data-dir', target, '--force']) as any, silentLogger));
    const preLeftovers = readdirSync(target).filter((f) => f.includes('.pre-restore-'));
    expect(
      '篡改 uploads 的批次：恢复前校验失败（sha256），目标库/uploads 未改动、无 pre-restore 残留',
      err.includes('批次目录校验未通过') &&
        err.includes('sha256') &&
        sha(readFileSync(join(target, 'lifeos.db'))) === beforeDb &&
        JSON.stringify(treeOf(join(target, 'uploads'))) === JSON.stringify(beforeUp) &&
        preLeftovers.length === 0,
      JSON.stringify({ err, preLeftovers }),
    );
    const tamperedDb = join(tmp, 'batch-tampered-db');
    cpSync(r1.backupPath, tamperedDb, { recursive: true });
    const dbp = join(tamperedDb, m1.db.file);
    const dbbuf = readFileSync(dbp);
    dbbuf[Math.floor(dbbuf.length / 2)] = (dbbuf[Math.floor(dbbuf.length / 2)] ?? 0) ^ 0xff;
    writeFileSync(dbp, dbbuf);
    const errDb = captureError(() => restoreBackup(parseRestoreArgs(['--backup', tamperedDb, '--data-dir', join(tmp, 'restore-tamper-db-target')]) as any, silentLogger));
    expect('篡改批次数据库：恢复前校验失败（sha256）', errDb.includes('批次目录校验未通过') && errDb.includes('sha256'), errDb);
  }

  // 6.4 manifest 本身不可信/路径非法（verifyBackup 拒绝）
  {
    const badPath = join(tmp, 'batch-bad-manifest');
    cpSync(r1.backupPath, badPath, { recursive: true });
    const mp = join(badPath, 'manifest.json');
    const mm = JSON.parse(readFileSync(mp, 'utf8'));
    mm.db.file = '../escape.db';
    writeFileSync(mp, JSON.stringify(mm, null, 2));
    const err = captureError(() => restoreBackup(parseRestoreArgs(['--backup', badPath, '--data-dir', join(tmp, 'restore-bad-manifest-target')]) as any, silentLogger));
    expect('批次 manifest.db.file 路径穿越：恢复前被 verifyBackup 拒绝', err.includes('批次目录校验未通过') && err.includes('非法'), err);
  }

  // 6.5 dry-run 不改动
  {
    const target = join(tmp, 'restore-dry-target');
    const opts = parseRestoreArgs(['--backup', r1.backupPath, '--data-dir', target, '--dry-run']) as any;
    const res = restoreBackup(opts, silentLogger);
    expect('批次 --dry-run：返回 ok、不创建目标数据库/uploads', res.ok && res.dry_run === true && !existsSync(join(target, 'lifeos.db')) && !existsSync(join(target, 'uploads')), JSON.stringify(res));
  }

  // 6.6 旧 .db 格式在没有 uploads 归档时仍兼容（警告 + 仅恢复数据库）
  {
    const legacyDir = join(tmp, 'legacy-db-only');
    mkdirSync(legacyDir, { recursive: true });
    const legacyDb = join(legacyDir, 'lifeos-legacy.db');
    // 生成一个独立的 .db 快照（无同名 -uploads.tar.gz）
    const src = new Database(dbPath, { readonly: true });
    src.exec(`VACUUM INTO '${legacyDb.replace(/'/g, "''")}'`);
    src.close();
    const target = join(tmp, 'restore-legacy-target');
    const warnings: string[] = [];
    const res = restoreBackup(
      parseRestoreArgs(['--backup', legacyDb, '--data-dir', target]) as any,
      { log: () => {}, warn: (m: string) => warnings.push(m) },
    );
    expect(
      '旧 .db 格式缺 uploads 归档：保持兼容（警告 + 只恢复数据库，uploads_restored=false）',
      res.ok && res.format === 'db' && res.uploads_restored === false && warnings.some((w) => w.includes('未找到 uploads 归档')) && JSON.stringify(dbSummary(join(target, 'lifeos.db'))) === JSON.stringify(expectedDb),
      JSON.stringify({ res, warnings }),
    );
  }

  // CLI 参数快检（模块导出，无需编译 dist）
  {
    expect('parseRestoreArgs：--help / 缺参数 / 未知参数抛 RestoreError', parseRestoreArgs(['--help']) === 'help' && captureError(() => parseRestoreArgs([])).includes('缺少必填参数') && captureError(() => parseRestoreArgs(['--nope'])).includes('未知参数'), '');
    let isRestoreErr = false;
    try {
      parseRestoreArgs([]);
    } catch (e) {
      isRestoreErr = e instanceof RestoreError;
    }
    expect('RestoreError 可 instanceof 判定', isRestoreErr, '');
  }

  // tsx 子进程运行 CLI --help（确认直接执行入口生效；不触碰真实数据）
  {
    const r = spawnSync(process.execPath, [join(serverDir, 'node_modules', 'tsx', 'dist', 'cli.mjs'), join(serverDir, 'src', 'restore.ts'), '--help'], {
      cwd: serverDir,
      encoding: 'utf8',
      timeout: 60_000,
    });
    // server/node_modules 可能为空（依赖提升到上级），改用 npx 解析到的 tsx CLI
    let ok = r.status === 0 && (r.stdout ?? '').includes('--db-only');
    if (!ok) {
      const r2 = spawnSync('npx', ['tsx', 'src/restore.ts', '--help'], { cwd: serverDir, encoding: 'utf8', timeout: 120_000, shell: true });
      ok = r2.status === 0 && (r2.stdout ?? '').includes('--db-only');
    }
    expect('restore.ts CLI 直接执行（--help）退出码 0 且列出 --db-only', ok, JSON.stringify({ status: r.status, err: (r.stderr ?? '').slice(0, 200) }));
  }
}

try {
  await main();
} catch (err) {
  console.error(`[check-backup-paths] 未捕获异常：${errMsg(err)}`);
  if (err instanceof Error && err.stack) console.error(err.stack);
  checks.push({ name: '脚本无未捕获异常', ok: false, detail: errMsg(err) });
} finally {
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
