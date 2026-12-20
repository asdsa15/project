/**
 * 备份 / 恢复回归（数据可靠性与回收站批次）：npx tsx scripts/check-restore.mts
 * 前 置：restore.ts 需要已编译的 JS。查找顺序：环境变量 LIFEOS_RESTORE_JS → 同树 ../src/restore.js
 *   （tsc 整树编译到临时目录，如 .check-r1）→ ../dist/restore.js（正式构建）。
 *   例（推荐：tsc 整树编译到临时目录后用 node 跑，不依赖 tsx）：
 *       node ../node_modules/typescript/bin/tsc -p .check-r1.tsconfig.json
 *       node .check-r1/scripts/check-restore.mjs
 *   或 tsx 直跑（需已有 server/dist/restore.js 或设置 LIFEOS_RESTORE_JS）：
 *       node ../node_modules/tsx/dist/cli.mjs scripts/check-restore.mts
 * 覆盖：
 *   1) backupDbWithInfo：.db 快照 + uploads tar.gz 归档（文件数/字节数/sha256/gzip 可解）、备份内自检；
 *   2) backupDb 兼容入口；同秒多次备份不互相覆盖；BACKUP_KEEP 轮转把 .db 与 uploads 归档成对清理；
 *   3) restore.js 恢复 .db + uploads：替换后数据/附件与备份一致，旧库与旧 uploads 改名保留，恢复后 integrity_check；
 *   4) packBackupBundle 单文件包可恢复（含 --data-dir 全新目录）；--skip-uploads / 无 uploads 归档 / --no-keep-old；
 *   5) 失败路径：无 --force 拒绝覆盖、--dry-run 不改动、非 SQLite/损坏快照、uploads tar 路径穿越/链接条目/损坏归档、
 *      缺参数退出码 2；所有失败都不得改动目标库与目标 uploads。
 */
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';
import Database from 'better-sqlite3';

const here = dirname(fileURLToPath(import.meta.url));
const restoreCandidates = process.env['LIFEOS_RESTORE_JS']
  ? [resolve(process.env['LIFEOS_RESTORE_JS'])]
  : [resolve(here, '..', 'src', 'restore.js'), resolve(here, '..', 'dist', 'restore.js')];
const restoreJs = restoreCandidates.find((p) => existsSync(p)) ?? restoreCandidates[0]!;
if (!existsSync(restoreJs)) {
  console.error(
    `[check-restore] 找不到已编译的 restore.js（已查找：${restoreCandidates.join('、')}）\n  请先编译，或设置 LIFEOS_RESTORE_JS 指向编译产物。`,
  );
  process.exit(2);
}

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-restore-'));
const dataDir = join(tmp, 'data');
const dbPath = join(dataDir, 'lifeos.db');
const uploadsDir = join(dataDir, 'uploads');
const backupsDir = join(dataDir, 'backups');

process.env['DB_PATH'] = dbPath;
process.env['BACKUP_DIR'] = backupsDir;
process.env['BACKUP_KEEP'] = '20';
process.env['LOG_LEVEL'] = 'error';

const { getDb, closeDb, nowIso } = await import('../src/db/index.js');
const { backupDbWithInfo, backupDb, packBackupBundle, resolveUploadsDir } = await import('../src/db/backup.js');
const { env } = await import('../src/config.js');

const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}
const sha256 = (buf: Buffer): string => createHash('sha256').update(buf).digest('hex');

// ---------------------------------------------------------------------------
// 造数据：成员、交易、待办 + uploads（嵌套目录 / 中文名 / 空格 / 空文件 / 二进制）
// ---------------------------------------------------------------------------
const seedDb = (): void => {
  const db = getDb();
  const ts = nowIso();
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES ('m1', '我', 'hash-m1', 'admin', ?, 1, ?, ?)`,
  ).run(ts, ts, ts);
  const insTx = db.prepare(
    `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?, ?, ?)`,
  );
  insTx.run('tx-1', 12.5, 'expense', '2026-05-01T10:00:00.000Z', ts, ts);
  insTx.run('tx-2', 30, 'income', '2026-05-02T10:00:00.000Z', ts, ts);
  insTx.run('tx-3', 7.25, 'expense', '2026-05-03T10:00:00.000Z', ts, ts);
  const insTodo = db.prepare(
    `INSERT INTO todos (id, owner_id, title, created_at, updated_at) VALUES (?, 'm1', ?, ?, ?)`,
  );
  insTodo.run('td-1', '给花浇水', ts, ts);
  insTodo.run('td-2', '取快递', ts, ts);
  closeDb();
};

const ORIGINAL_UPLOADS: Record<string, Buffer> = {
  'receipts/2026/收据-01.jpg': Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(253, 0xab)]),
  'avatar.png': Buffer.from(Array.from({ length: 700 }, (_, i) => (i * 37) % 256)),
  'notes/empty.txt': Buffer.alloc(0),
  'nested/deep/a b.txt': Buffer.from('hello 世界 with spaces\n', 'utf8'),
};
const writeUploads = (dir: string, files: Record<string, Buffer>): void => {
  rmSync(dir, { recursive: true, force: true });
  for (const [rel, data] of Object.entries(files)) {
    const dest = join(dir, ...rel.split('/'));
    mkdirSync(dirname(dest), { recursive: true });
    writeFileSync(dest, data);
  }
};
const treeOf = (dir: string): Record<string, string> => {
  const out: Record<string, string> = {};
  const walk = (abs: string, rel: string): void => {
    if (!existsSync(abs)) return;
    for (const e of readdirSync(abs, { withFileTypes: true })) {
      const childAbs = join(abs, e.name);
      const childRel = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) walk(childAbs, childRel);
      else if (e.isFile()) out[childRel] = `${statSync(childAbs).size}:${sha256(readFileSync(childAbs))}`;
    }
  };
  walk(dir, '');
  return Object.fromEntries(Object.entries(out).sort(([a], [b]) => a.localeCompare(b)));
};
const expectedUploadsTree = (): Record<string, string> =>
  Object.fromEntries(
    Object.entries(ORIGINAL_UPLOADS)
      .map(([rel, data]) => [rel, `${data.length}:${sha256(data)}`] as [string, string])
      .sort(([a], [b]) => a.localeCompare(b)),
  );
const dbSummary = (path: string) => {
  const d = new Database(path, { readonly: true, fileMustExist: true });
  try {
    const integrity = (d.pragma('integrity_check') as Array<{ integrity_check: string }>).map((r) => r.integrity_check);
    const tx = d.prepare('SELECT id, amount FROM transactions ORDER BY id').all() as Array<{ id: string; amount: number }>;
    const todos = d.prepare('SELECT id, title FROM todos ORDER BY id').all() as Array<{ id: string; title: string }>;
    return { integrity, tx, todos };
  } finally {
    d.close();
  }
};
const baselineSummary = () => ({
  integrity: ['ok'],
  tx: [
    { id: 'tx-1', amount: 12.5 },
    { id: 'tx-2', amount: 30 },
    { id: 'tx-3', amount: 7.25 },
  ],
  todos: [
    { id: 'td-1', title: '给花浇水' },
    { id: 'td-2', title: '取快递' },
  ],
});
const sameSummary = (a: unknown, b: unknown): boolean => JSON.stringify(a) === JSON.stringify(b);
const mutateDb = (sqls: string[]): void => {
  const d = getDb();
  for (const sql of sqls) d.exec(sql);
  closeDb();
};
const sqlQuote = (s: string): string => `'${s.replace(/'/g, "''")}'`;
const insertTxSql = (id: string, amount: number): string =>
  `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at) VALUES (${sqlQuote(id)}, 'm1', ${amount}, 'expense', '2026-05-09T00:00:00.000Z', '2026-05-09T00:00:00.000Z', '2026-05-09T00:00:00.000Z')`;

const runRestore = (args: string[], extraEnv: Record<string, string> = {}) => {
  const res = spawnSync(process.execPath, [restoreJs, ...args], {
    encoding: 'utf8',
    env: { ...process.env, ...extraEnv },
    timeout: 60_000,
  });
  return { status: res.status, stdout: res.stdout ?? '', stderr: res.stderr ?? '' };
};
const preRestoreEntries = (): string[] => readdirSync(dataDir).filter((f) => f.includes('.pre-restore-')).sort();

/** 最小 ustar 写入器（用于构造恶意/链接/损坏 uploads 归档测试样本） */
function tarForTest(entries: Array<{ name: string; data?: Buffer; type?: '0' | '2' }>): Buffer {
  const blocks: Buffer[] = [];
  for (const e of entries) {
    const data = e.data ?? Buffer.alloc(0);
    const h = Buffer.alloc(512, 0);
    h.write(e.name, 0, 100, 'utf8');
    h.write('0000644\0', 100, 8, 'ascii');
    h.write('0000000\0', 108, 8, 'ascii');
    h.write('0000000\0', 116, 8, 'ascii');
    h.write(data.length.toString(8).padStart(11, '0') + '\0', 124, 12, 'ascii');
    h.write('00000000000\0', 136, 12, 'ascii');
    h.fill(0x20, 148, 156);
    h.write(e.type ?? '0', 156, 1, 'ascii');
    h.write('ustar\0', 257, 6, 'ascii');
    h.write('00', 263, 2, 'ascii');
    let sum = 0;
    for (const b of h) sum += b;
    h.write(sum.toString(8).padStart(6, '0') + '\0 ', 148, 8, 'ascii');
    blocks.push(h);
    if (data.length > 0) {
      blocks.push(data, Buffer.alloc((512 - (data.length % 512)) % 512, 0));
    }
  }
  blocks.push(Buffer.alloc(1024, 0));
  return Buffer.concat(blocks);
}

try {
  // -------------------------------------------------------------------------
  // 1. 备份补全 uploads
  // -------------------------------------------------------------------------
  mkdirSync(dataDir, { recursive: true });
  writeUploads(uploadsDir, ORIGINAL_UPLOADS);
  seedDb();
  expect('备份前置：resolveUploadsDir 与 <DB 目录>/uploads 一致', resolve(resolveUploadsDir(dbPath)) === resolve(uploadsDir), `${resolveUploadsDir(dbPath)} vs ${uploadsDir}`);

  const info = backupDbWithInfo(backupsDir);
  const totalBytes = Object.values(ORIGINAL_UPLOADS).reduce((s, b) => s + b.length, 0);
  expect('.db 快照存在且文件名 lifeos-*.db', existsSync(info.db) && /lifeos-.*\.db$/.test(info.db), info.db);
  expect(
    'backupDbWithInfo：uploads 归档与 .db 同戳生成（lifeos-<stamp>-uploads.tar.gz）',
    info.uploads.missing === false && info.uploads.archive === join(backupsDir, `lifeos-${info.stamp}-uploads.tar.gz`) &&
      existsSync(info.uploads.archive) && info.uploads_archive === info.uploads.archive,
    JSON.stringify({ archive: info.uploads.archive, stamp: info.stamp }),
  );
  expect(
    'uploads 归档统计：4 个文件、字节数=原始内容总和、sha256 与文件一致、gzip 魔数正确',
    info.uploads.files === 4 && info.uploads.bytes === totalBytes && info.uploads_files === 4 && info.uploads_bytes === totalBytes &&
      /^[0-9a-f]{64}$/.test(info.uploads.sha256 ?? '') && info.uploads_sha256 === info.uploads.sha256 &&
      info.uploads.sha256 === sha256(readFileSync(info.uploads.archive!)) &&
      readFileSync(info.uploads.archive!)[0] === 0x1f && readFileSync(info.uploads.archive!)[1] === 0x8b,
    JSON.stringify({ files: info.uploads.files, bytes: info.uploads.bytes, totalBytes, sha: info.uploads.sha256 }),
  );
  const snapSummary = dbSummary(info.db);
  expect('快照 integrity_check=ok 且数据完整（3 条交易 + 2 条待办）', sameSummary(snapSummary, baselineSummary()), JSON.stringify(snapSummary));
  const snapMode = new Database(info.db, { readonly: true }).pragma('journal_mode', { simple: true });
  expect('VACUUM INTO 快照为独立单文件（非 WAL 模式）', String(snapMode) !== 'wal', String(snapMode));
  expect('backupDbWithInfo 不产生 -wal/-shm 残留于备份目录', !readdirSync(backupsDir).some((f) => /-(wal|shm)$/.test(f)), JSON.stringify(readdirSync(backupsDir)));

  // 2. backupDb 兼容入口 + 同秒多次备份不覆盖 + BACKUP_KEEP 成对轮转
  const legacyPath = backupDb(backupsDir);
  expect('backupDb() 仍返回 .db 路径字符串且 uploads 归档同步生成', typeof legacyPath === 'string' && existsSync(legacyPath) &&
    existsSync(legacyPath.replace(/\.db$/, '-uploads.tar.gz')) && legacyPath !== info.db, legacyPath);
  const stampTwice = backupDbWithInfo(backupsDir);
  expect('同秒连续备份自动追加后缀，不覆盖已有快照/归档', stampTwice.stamp !== info.stamp && stampTwice.stamp !== pathStamp(legacyPath) && existsSync(info.db) && existsSync(stampTwice.db), `${info.stamp} / ${stampTwice.stamp}`);
  function pathStamp(p: string): string {
    return p.replace(/^.*[\\/]lifeos-/, '').replace(/\.db$/, '');
  }

  const pruneDir = join(tmp, 'prune');
  const origKeep = env.BACKUP_KEEP;
  env.BACKUP_KEEP = 2;
  let third: ReturnType<typeof backupDbWithInfo> | null = null;
  try {
    backupDbWithInfo(pruneDir);
    backupDbWithInfo(pruneDir);
    third = backupDbWithInfo(pruneDir);
  } finally {
    env.BACKUP_KEEP = origKeep;
  }
  const pruneFiles = readdirSync(pruneDir).sort();
  const pruneDbs = pruneFiles.filter((f) => f.endsWith('.db'));
  const pruneArcs = pruneFiles.filter((f) => f.endsWith('-uploads.tar.gz'));
  expect(
    'BACKUP_KEEP=2：连续 3 次备份后仅保留最新 2 份 .db + 对应 2 份 uploads 归档，无孤儿/残留',
    pruneDbs.length === 2 && pruneArcs.length === 2 && pruneDbs.every((f) => pruneArcs.includes(f.replace(/\.db$/, '-uploads.tar.gz'))) &&
      !!third && pruneDbs.includes(`lifeos-${third.stamp}.db`),
    JSON.stringify(pruneFiles),
  );

  // -------------------------------------------------------------------------
  // 3. 恢复 .db + uploads：数据/附件回滚、旧文件保留
  // -------------------------------------------------------------------------
  mutateDb([
    insertTxSql('tx-live-only', 55),
    `UPDATE transactions SET amount = 99 WHERE id = 'tx-1'`,
    `DELETE FROM transactions WHERE id = 'tx-3'`,
  ]);
  writeFileSync(join(uploadsDir, 'extra-live.txt'), 'must disappear after restore');
  rmSync(join(uploadsDir, 'avatar.png'), { force: true });
  const oldEntriesBefore = preRestoreEntries();
  const r1 = runRestore(['--backup', info.db, '--force']);
  expect('restore(.db)：退出码 0，stdout 报告恢复完成', r1.status === 0 && r1.stdout.includes('恢复完成'), JSON.stringify({ status: r1.status, stdout: r1.stdout.slice(-400), stderr: r1.stderr.slice(-400) }));
  expect('restore(.db)：数据库回到备份时状态（integrity ok、tx-1=12.5、tx-3 回归、tx-live-only 消失）', sameSummary(dbSummary(dbPath), baselineSummary()), JSON.stringify(dbSummary(dbPath)));
  expect('restore(.db)：自动找到同戳 uploads 归档，uploads 目录精确回到备份时（4 文件，extra 消失、avatar 回归、空文件/中文名/空格名均在）', sameSummary(treeOf(uploadsDir), expectedUploadsTree()), JSON.stringify(treeOf(uploadsDir)));
  const oldEntriesAfter = preRestoreEntries();
  const oldDbName = oldEntriesAfter.find((f) => /^lifeos\.db\.pre-restore-/.test(f));
  const oldUploadsName = oldEntriesAfter.find((f) => /^uploads\.pre-restore-/.test(f));
  const oldDbSummary = oldDbName ? dbSummary(join(dataDir, oldDbName)) : null;
  expect(
    'restore 默认保留恢复前旧库（含 tx-live-only）与旧 uploads（含 extra-live.txt）为 *.pre-restore-<时间戳>',
    oldEntriesBefore.length === 0 && !!oldDbName && !!oldUploadsName &&
      !!oldDbSummary && oldDbSummary.tx.some((r) => r.id === 'tx-live-only') && existsSync(join(dataDir, oldUploadsName!, 'extra-live.txt')),
    JSON.stringify({ oldEntriesAfter, oldDbSummary }),
  );

  // -------------------------------------------------------------------------
  // 4. 单文件打包备份（bundle）恢复 + --data-dir 新目录 + 选项
  // -------------------------------------------------------------------------
  const info2 = backupDbWithInfo(backupsDir);
  const bundle = packBackupBundle(info2, join(tmp, 'out', 'lifeos-backup-test.tar.gz'));
  expect('packBackupBundle 产出单文件 tar.gz（存在、gzip 魔数）', existsSync(bundle) && readFileSync(bundle)[0] === 0x1f && readFileSync(bundle)[1] === 0x8b, bundle);
  // 恢复到全新目录（--data-dir，不需要 --force）→ 库与 uploads 都到位
  const freshDir = join(tmp, 'fresh-data');
  const rFresh = runRestore(['--backup', bundle, '--data-dir', freshDir]);
  expect(
    'restore(bundle) 到全新 --data-dir：自动建目录并恢复 <dir>/lifeos.db 与 <dir>/uploads',
    rFresh.status === 0 && sameSummary(dbSummary(join(freshDir, 'lifeos.db')), baselineSummary()) &&
      sameSummary(treeOf(join(freshDir, 'uploads')), expectedUploadsTree()),
    JSON.stringify({ status: rFresh.status, stdout: rFresh.stdout.slice(-400), stderr: rFresh.stderr.slice(-400) }),
  );
  // 对现有数据再改动后用 bundle --force 覆盖：库与 uploads 都回到备份时
  mutateDb([insertTxSql('tx-after-bundle', 66)]);
  rmSync(join(uploadsDir, 'notes', 'empty.txt'), { force: true });
  writeFileSync(join(uploadsDir, 'extra-live.txt'), 'again');
  const rBundleForce = runRestore(['--backup', bundle, '--force']);
  expect(
    'restore(bundle) --force：数据库与 uploads（含 0 字节空文件）一起恢复',
    rBundleForce.status === 0 && sameSummary(dbSummary(dbPath), baselineSummary()) && sameSummary(treeOf(uploadsDir), expectedUploadsTree()),
    JSON.stringify({ status: rBundleForce.status, stdout: rBundleForce.stdout.slice(-300), stderr: rBundleForce.stderr.slice(-300), tree: treeOf(uploadsDir) }),
  );

  // --no-keep-old：不多出 pre-restore 备份
  const preCountBefore = preRestoreEntries().length;
  const rNoKeep = runRestore(['--backup', info2.db, '--force', '--no-keep-old']);
  const preCountAfter = preRestoreEntries().length;
  expect('--no-keep-old：恢复成功且不新增 pre-restore 旧库/旧 uploads', rNoKeep.status === 0 && preCountAfter === preCountBefore && sameSummary(dbSummary(dbPath), baselineSummary()), JSON.stringify({ status: rNoKeep.status, preCountBefore, preCountAfter }));

  // --skip-uploads：只恢复数据库，不改 uploads
  rmSync(join(uploadsDir, 'avatar.png'), { force: true });
  writeFileSync(join(uploadsDir, 'skip-marker.txt'), 'keep me');
  mutateDb([insertTxSql('tx-skip-marker', 77)]);
  const rSkip = runRestore(['--backup', info.db, '--force', '--skip-uploads']);
  expect(
    '--skip-uploads：数据库恢复且 uploads 原样保留（avatar 仍缺、skip-marker 仍在）',
    rSkip.status === 0 && sameSummary(dbSummary(dbPath), baselineSummary()) &&
      !existsSync(join(uploadsDir, 'avatar.png')) && existsSync(join(uploadsDir, 'skip-marker.txt')),
    JSON.stringify({ status: rSkip.status, stdout: rSkip.stdout.slice(-300) }),
  );

  // --uploads-dir 自定义目录
  const customUploads = join(tmp, 'custom-uploads');
  const rCustom = runRestore(['--backup', info.db, '--uploads-dir', customUploads, '--force']);
  expect(
    '--uploads-dir：uploads 恢复到显式指定目录，原 uploads 不受影响',
    rCustom.status === 0 && sameSummary(treeOf(customUploads), expectedUploadsTree()) && existsSync(join(uploadsDir, 'skip-marker.txt')),
    JSON.stringify({ status: rCustom.status, err: rCustom.stderr.slice(-200) }),
  );

  // 无 uploads 归档的 .db 备份：只恢复数据库并警告，不清空现有 uploads
  const noUpDir = join(tmp, 'no-uploads-backup');
  renameSync(uploadsDir, join(tmp, 'uploads-parked'));
  let noUpInfo: ReturnType<typeof backupDbWithInfo> | null = null;
  try {
    noUpInfo = backupDbWithInfo(noUpDir);
  } finally {
    renameSync(join(tmp, 'uploads-parked'), uploadsDir);
  }
  const noUpFiles = readdirSync(noUpDir);
  expect(
    '备份时 uploads 目录不存在：missing=true、archive=null、清理/不生成 uploads 归档，仍产出 .db 快照',
    noUpInfo.uploads.missing === true && noUpInfo.uploads_archive === null && noUpInfo.uploads_files === 0 &&
      noUpFiles.length === 1 && noUpFiles[0]!.endsWith('.db') && existsSync(noUpInfo.db),
    JSON.stringify(noUpInfo),
  );
  rmSync(join(uploadsDir, 'avatar.png'), { force: true });
  const rNoUp = runRestore(['--backup', noUpInfo.db, '--force']);
  expect(
    '恢复无 uploads 归档的 .db：退出码 0、给出警告、现有 uploads 保持不动（avatar 仍缺）',
    rNoUp.status === 0 && (rNoUp.stderr + rNoUp.stdout).includes('未找到 uploads 归档') && !existsSync(join(uploadsDir, 'avatar.png')) &&
      sameSummary(dbSummary(dbPath), baselineSummary()),
    JSON.stringify({ status: rNoUp.status, stderr: rNoUp.stderr.slice(-300) }),
  );

  // -------------------------------------------------------------------------
  // 5. 失败路径：不得改动目标
  // -------------------------------------------------------------------------
  // 恢复一份干净的 uploads 作基线
  expect('恢复基线：重新恢复 .db + uploads 归档后一切回到备份时', runRestore(['--backup', info.db, '--force']).status === 0 && sameSummary(treeOf(uploadsDir), expectedUploadsTree()));

  // 5.1 目标已存在但未带 --force
  mutateDb([insertTxSql('tx-keep-me', 88)]);
  writeFileSync(join(uploadsDir, 'keep-me.txt'), 'untouched');
  const beforeNoForce = { tx: dbSummary(dbPath), up: treeOf(uploadsDir) };
  const rNoForce = runRestore(['--backup', info.db]);
  expect(
    '无 --force 且目标库存在：退出码 1、提示 --force，目标库与 uploads 未改动',
    rNoForce.status === 1 && /--force/.test(rNoForce.stderr + rNoForce.stdout) && sameSummary(dbSummary(dbPath), beforeNoForce.tx) &&
      sameSummary(treeOf(uploadsDir), beforeNoForce.up) && existsSync(join(uploadsDir, 'keep-me.txt')),
    JSON.stringify({ status: rNoForce.status, stderr: rNoForce.stderr.slice(-300) }),
  );

  // 5.2 --dry-run 不改动
  const rDry = runRestore(['--backup', info.db, '--force', '--dry-run']);
  expect(
    '--dry-run --force：退出码 0、打印计划、目标库与 uploads 完全未改动',
    rDry.status === 0 && rDry.stdout.includes('dry-run') && sameSummary(dbSummary(dbPath), beforeNoForce.tx) &&
      sameSummary(treeOf(uploadsDir), beforeNoForce.up),
    JSON.stringify({ status: rDry.status, stdout: rDry.stdout.slice(-300) }),
  );

  // 5.3 非 SQLite 文件 / 损坏快照
  const garbage = join(tmp, 'garbage.db');
  writeFileSync(garbage, 'this is definitely not a sqlite database file');
  const markerTx = dbSummary(dbPath);
  const markerUploads = treeOf(uploadsDir);
  const rGarbage = runRestore(['--backup', garbage, '--force']);
  expect(
    '非 SQLite 备份文件：退出码 1、报格式错误，目标库/目标 uploads 未改动',
    rGarbage.status === 1 && rGarbage.stderr.includes('无法识别') && sameSummary(dbSummary(dbPath), markerTx) && sameSummary(treeOf(uploadsDir), markerUploads),
    JSON.stringify({ status: rGarbage.status, stderr: rGarbage.stderr.slice(-300) }),
  );
  const corrupt = join(tmp, 'corrupt.db');
  const corruptBytes = readFileSync(info.db);
  const corruptStart = 4096;
  corruptBytes.fill(0xff, corruptStart, Math.min(corruptBytes.length, corruptStart + 30000));
  writeFileSync(corrupt, corruptBytes);
  const preBeforeCorrupt = preRestoreEntries().length;
  const rCorrupt = runRestore(['--backup', corrupt, '--force']);
  expect(
    '损坏的 SQLite 快照：恢复前 integrity_check 拦截（退出码 1），目标库/目标 uploads 未改动、无多余 pre-restore 产生',
    rCorrupt.status === 1 && /integrity_check|SQLite|恢复失败/.test(rCorrupt.stderr) && sameSummary(dbSummary(dbPath), markerTx) &&
      sameSummary(treeOf(uploadsDir), markerUploads) && preRestoreEntries().length === preBeforeCorrupt,
    JSON.stringify({ status: rCorrupt.status, stderr: rCorrupt.stderr.slice(-400) }),
  );

  // 5.4 恶意/损坏 uploads 归档：路径穿越、链接条目、非 tar gzip、截断
  const evilDir = join(tmp, 'evil');
  mkdirSync(evilDir, { recursive: true });
  const traversal = join(evilDir, 'traversal-uploads.tar.gz');
  writeFileSync(traversal, gzipSync(tarForTest([
    { name: 'uploads/ok.txt', data: Buffer.from('ok') },
    { name: 'uploads/../evil.txt', data: Buffer.from('pwn') },
  ])));
  const rTraversal = runRestore(['--backup', info.db, '--uploads-archive', traversal, '--force']);
  expect(
    '路径穿越归档（uploads/../evil.txt）：恢复前拦截（退出码 1，报路径非法），目标库/目标 uploads 未改动、未写出 evil.txt',
    rTraversal.status === 1 && /路径非法/.test(rTraversal.stderr) && sameSummary(dbSummary(dbPath), markerTx) &&
      sameSummary(treeOf(uploadsDir), markerUploads) && !existsSync(join(dataDir, 'evil.txt')) && !existsSync(join(evilDir, 'evil.txt')) && !existsSync(join(tmp, 'evil.txt')),
    JSON.stringify({ status: rTraversal.status, stderr: rTraversal.stderr.slice(-300) }),
  );
  const symlinkTar = join(evilDir, 'symlink-uploads.tar.gz');
  writeFileSync(symlinkTar, gzipSync(tarForTest([
    { name: 'uploads/link', type: '2' },
    { name: 'uploads/ok.txt', data: Buffer.from('ok') },
  ])));
  const rSymlink = runRestore(['--backup', info.db, '--uploads-archive', symlinkTar, '--force']);
  expect(
    '含符号链接条目的归档：拒绝（退出码 1，报链接条目），目标未改动',
    rSymlink.status === 1 && rSymlink.stderr.includes('链接条目') && sameSummary(dbSummary(dbPath), markerTx) && sameSummary(treeOf(uploadsDir), markerUploads),
    JSON.stringify({ status: rSymlink.status, stderr: rSymlink.stderr.slice(-300) }),
  );
  const notTar = join(evilDir, 'not-tar-uploads.tar.gz');
  writeFileSync(notTar, gzipSync(Buffer.from('short garbage, not a tar archive')));
  const rNotTar = runRestore(['--backup', info.db, '--uploads-archive', notTar, '--force']);
  expect(
    'gzip 可解但不是 tar 的 uploads 归档：拒绝（退出码 1），不会清空现有 uploads',
    rNotTar.status === 1 && sameSummary(dbSummary(dbPath), markerTx) && sameSummary(treeOf(uploadsDir), markerUploads),
    JSON.stringify({ status: rNotTar.status, stderr: rNotTar.stderr.slice(-300) }),
  );
  const truncatedTar = join(evilDir, 'truncated-uploads.tar.gz');
  const goodTar = tarForTest([{ name: 'uploads/big.bin', data: Buffer.alloc(1500, 0x5a) }]);
  writeFileSync(truncatedTar, gzipSync(goodTar.subarray(0, 900)));
  const rTrunc = runRestore(['--backup', info.db, '--uploads-archive', truncatedTar, '--force']);
  expect(
    '截断的 uploads tar：拒绝（退出码 1），目标库/目标 uploads 未改动',
    rTrunc.status === 1 && sameSummary(dbSummary(dbPath), markerTx) && sameSummary(treeOf(uploadsDir), markerUploads),
    JSON.stringify({ status: rTrunc.status, stderr: rTrunc.stderr.slice(-300) }),
  );
  // 指定不存在的 uploads 归档
  const rMissArc = runRestore(['--backup', info.db, '--uploads-archive', join(evilDir, 'nope.tar.gz'), '--force']);
  expect('显式指定不存在的 --uploads-archive：退出码 1，目标未改动', rMissArc.status === 1 && rMissArc.stderr.includes('不存在') && sameSummary(dbSummary(dbPath), markerTx), JSON.stringify({ status: rMissArc.status, stderr: rMissArc.stderr.slice(-200) }));

  // 5.5 参数错误 → 退出码 2
  const rNoArgs = runRestore([]);
  const rHelp = runRestore(['--help']);
  const rBadFlag = runRestore(['--backup', info.db, '--nope']);
  expect('参数错误：缺 --backup / 未知参数 → 退出码 2 且打印用法；--help → 0', rNoArgs.status === 2 && rNoArgs.stderr.includes('用法') && rBadFlag.status === 2 && rBadFlag.stderr.includes('用法') && rHelp.status === 0 && rHelp.stdout.includes('--backup'), JSON.stringify({ noArgs: rNoArgs.status, badFlag: rBadFlag.status, help: rHelp.status }));

  // 5.6 最后：带 --force 仍能正常恢复（证明上述失败没有把目标弄坏）
  const rFinal = runRestore(['--backup', info.db, '--force']);
  expect(
    '全部失败用例之后：目标仍健康，带 --force 恢复 .db + uploads 成功',
    rFinal.status === 0 && sameSummary(dbSummary(dbPath), baselineSummary()) && sameSummary(treeOf(uploadsDir), expectedUploadsTree()),
    JSON.stringify({ status: rFinal.status, stderr: rFinal.stderr.slice(-300) }),
  );
} finally {
  try {
    closeDb();
  } catch {
    // 忽略
  }
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    // 临时目录清理失败不影响结果
  }
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
