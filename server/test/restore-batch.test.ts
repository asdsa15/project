/**
 * V1 批次目录恢复单测：完整恢复 / 缺附件整套失败 / --db-only / --skip-uploads / 篡改拒绝 / 旧格式兼容。
 * 运行：cd server && npx tsx --test test/restore-batch.test.ts
 * 全部在 mkdtemp 临时目录中运行，不触碰真实 server/data。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';

const here = dirname(fileURLToPath(import.meta.url));
const schemaPath = join(here, '..', 'src', 'db', 'schema.sql');

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-restore-batch-test-'));
const dataDir = join(tmp, 'data');
const dbPath = join(dataDir, 'lifeos.db');
const uploadsDir = join(dataDir, 'uploads');
const backupDir = join(tmp, 'backups');
process.env['LIFEOS_DB_PATH'] = dbPath;
process.env['LIFEOS_UPLOADS_DIR'] = uploadsDir;
process.env['LIFEOS_BACKUP_DIR'] = backupDir;
process.env['LIFEOS_BACKUP_KEEP'] = '7';
process.env['LIFEOS_BACKUP_STATE_FILE'] = join(tmp, 'backup-state.json');

const { runBackup } = await import('../src/lib/backup.js');
const { parseRestoreArgs, restoreBackup, RestoreError } = await import('../src/restore.js');

const silent = { log: () => {}, warn: () => {} };
const sha = (buf: Buffer): string => createHash('sha256').update(buf).digest('hex');

function seed(): void {
  mkdirSync(uploadsDir, { recursive: true });
  writeFileSync(join(uploadsDir, 'attachment-a.txt'), 'attachment A');
  mkdirSync(join(uploadsDir, 'nested'), { recursive: true });
  writeFileSync(join(uploadsDir, 'nested', 'b.bin'), Buffer.alloc(64, 3));
  const db = new Database(dbPath);
  try {
    db.pragma('journal_mode = WAL');
    db.exec(readFileSync(schemaPath, 'utf8'));
    const ts = new Date().toISOString();
    db.prepare(
      `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
       VALUES ('m1', '我', 'h', 'admin', ?, 1, ?, ?)`,
    ).run(ts, ts, ts);
    db.prepare(
      `INSERT INTO transactions (id, owner_id, amount, type, occurred_at, created_at, updated_at)
       VALUES ('tx-1', 'm1', 12.5, 'expense', '2026-05-01T10:00:00.000Z', ?, ?)`,
    ).run(ts, ts);
  } finally {
    db.close();
  }
}

function summary(p: string): { txs: Array<{ id: string; amount: number }>; integrity: string[] } {
  const d = new Database(p, { readonly: true, fileMustExist: true });
  try {
    return {
      txs: d.prepare('SELECT id, amount FROM transactions ORDER BY id').all() as Array<{ id: string; amount: number }>,
      integrity: (d.pragma('integrity_check') as Array<{ integrity_check: string }>).map((r) => r.integrity_check),
    };
  } finally {
    d.close();
  }
}

function treeOf(dir: string): Record<string, string> {
  const out: Record<string, string> = {};
  const walk = (abs: string, rel: string): void => {
    if (!existsSync(abs)) return;
    for (const e of readdirSync(abs, { withFileTypes: true })) {
      const full = join(abs, e.name);
      const r = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) walk(full, r);
      else if (e.isFile()) out[r] = `${statSync(full).size}:${sha(readFileSync(full))}`;
    }
  };
  walk(dir, '');
  return out;
}

test.after(() => {
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

test('V1 批次目录恢复：完整恢复、缺附件失败、db-only 跳过、篡改拒绝、旧格式兼容', () => {
  seed();
  const backup = runBackup();
  const expectedUploads = treeOf(uploadsDir);
  const expectedDb = summary(dbPath);

  // 1) 完整恢复（DB + uploads 一起）
  const fresh = join(tmp, 'fresh');
  const res = restoreBackup(parseRestoreArgs(['--backup', backup.backupPath, '--data-dir', fresh]) as any, silent);
  assert.equal(res.ok, true);
  assert.equal(res.format, 'batch');
  assert.equal(res.uploads_restored, true);
  assert.equal(res.uploads_files, 2);
  assert.deepEqual(summary(join(fresh, 'lifeos.db')), expectedDb);
  assert.deepEqual(treeOf(join(fresh, 'uploads')), expectedUploads);

  // 2) 缺附件（删除一个 uploads 文件）→ 整套失败，目标未创建
  const missing = join(tmp, 'batch-missing');
  cpSync(backup.backupPath, missing, { recursive: true });
  rmSync(join(missing, 'uploads', 'attachment-a.txt'));
  const targetMissing = join(tmp, 'target-missing');
  assert.throws(
    () => restoreBackup(parseRestoreArgs(['--backup', missing, '--data-dir', targetMissing]) as any, silent),
    (err: unknown) => err instanceof RestoreError && err.message.includes('批次目录校验未通过') && err.message.includes('uploads 缺少文件'),
  );
  assert.equal(existsSync(join(targetMissing, 'lifeos.db')), false);

  // 3) 缺整个 uploads 目录：默认失败；--db-only / --skip-uploads 才可只恢复数据库
  const missingDir = join(tmp, 'batch-missing-dir');
  cpSync(backup.backupPath, missingDir, { recursive: true });
  rmSync(join(missingDir, 'uploads'), { recursive: true, force: true });
  const targetDbOnly = join(tmp, 'target-db-only');
  assert.throws(() => restoreBackup(parseRestoreArgs(['--backup', missingDir, '--data-dir', targetDbOnly]) as any, silent));
  assert.equal(existsSync(join(targetDbOnly, 'lifeos.db')), false);

  const dbOnly = restoreBackup(parseRestoreArgs(['--backup', missingDir, '--data-dir', targetDbOnly, '--db-only']) as any, silent);
  assert.equal(dbOnly.ok, true);
  assert.equal(dbOnly.uploads_restored, false);
  assert.deepEqual(summary(join(targetDbOnly, 'lifeos.db')), expectedDb);
  assert.equal(existsSync(join(targetDbOnly, 'uploads')), false);

  const targetSkip = join(tmp, 'target-skip');
  const skip = restoreBackup(parseRestoreArgs(['--backup', missing, '--data-dir', targetSkip, '--skip-uploads']) as any, silent);
  assert.equal(skip.ok, true);
  assert.equal(skip.uploads_restored, false);
  assert.equal(existsSync(join(targetSkip, 'lifeos.db')), true);
  assert.throws(() => parseRestoreArgs(['--backup', backup.backupPath, '--db-only', '--uploads-archive', 'x.tar.gz']), /不能同时指定/);

  // 4) 篡改 uploads / db → 恢复前失败，目标不变
  const tampered = join(tmp, 'batch-tampered');
  cpSync(backup.backupPath, tampered, { recursive: true });
  const tamperedFile = join(tampered, 'uploads', 'attachment-a.txt');
  const buf = readFileSync(tamperedFile);
  buf[0] = (buf[0] ?? 0) ^ 0xff;
  writeFileSync(tamperedFile, buf);
  const liveTarget = join(tmp, 'live-target');
  mkdirSync(join(liveTarget, 'uploads'), { recursive: true });
  writeFileSync(join(liveTarget, 'lifeos.db'), 'live-db');
  writeFileSync(join(liveTarget, 'uploads', 'live.txt'), 'live-file');
  const liveDbBefore = sha(readFileSync(join(liveTarget, 'lifeos.db')));
  const liveUpBefore = treeOf(join(liveTarget, 'uploads'));
  assert.throws(
    () => restoreBackup(parseRestoreArgs(['--backup', tampered, '--data-dir', liveTarget, '--force']) as any, silent),
    (err: unknown) => err instanceof RestoreError && err.message.includes('sha256'),
  );
  assert.equal(sha(readFileSync(join(liveTarget, 'lifeos.db'))), liveDbBefore);
  assert.deepEqual(treeOf(join(liveTarget, 'uploads')), liveUpBefore);
  assert.equal(readdirSync(liveTarget).some((n) => n.includes('.pre-restore-')), false);

  // 5) manifest 路径穿越 → verifyBackup 拒绝
  const badManifest = join(tmp, 'batch-bad-manifest');
  cpSync(backup.backupPath, badManifest, { recursive: true });
  const mp = join(badManifest, 'manifest.json');
  const mm = JSON.parse(readFileSync(mp, 'utf8'));
  mm.db.file = '../escape.db';
  writeFileSync(mp, JSON.stringify(mm));
  assert.throws(
    () => restoreBackup(parseRestoreArgs(['--backup', badManifest, '--data-dir', join(tmp, 'target-bad')]) as any, silent),
    (err: unknown) => err instanceof RestoreError && err.message.includes('批次目录校验未通过') && err.message.includes('非法'),
  );

  // 6) dry-run 不改目标
  const dryTarget = join(tmp, 'target-dry');
  const dry = restoreBackup(parseRestoreArgs(['--backup', backup.backupPath, '--data-dir', dryTarget, '--dry-run']) as any, silent);
  assert.equal(dry.ok, true);
  assert.equal(dry.dry_run, true);
  assert.equal(existsSync(join(dryTarget, 'lifeos.db')), false);

  // 7) 旧 .db 无同名 uploads 归档：兼容（警告 + 仅数据库，不触碰 uploads）
  const legacyDir = join(tmp, 'legacy');
  mkdirSync(legacyDir, { recursive: true });
  const legacyDb = join(legacyDir, 'lifeos-legacy.db');
  const src = new Database(dbPath, { readonly: true });
  src.exec(`VACUUM INTO '${legacyDb.replace(/'/g, "''")}'`);
  src.close();
  const legacyTarget = join(tmp, 'target-legacy');
  const warnings: string[] = [];
  const legacy = restoreBackup(
    parseRestoreArgs(['--backup', legacyDb, '--data-dir', legacyTarget]) as any,
    { log: () => {}, warn: (m) => warnings.push(m) },
  );
  assert.equal(legacy.ok, true);
  assert.equal(legacy.format, 'db');
  assert.equal(legacy.uploads_restored, false);
  assert.ok(warnings.some((w) => w.includes('未找到 uploads 归档')));
  assert.deepEqual(summary(join(legacyTarget, 'lifeos.db')), expectedDb);
  assert.equal(existsSync(join(legacyTarget, 'uploads')), false);

  // 8) 参数解析：help / 缺参 / 未知参数
  assert.equal(parseRestoreArgs(['--help']), 'help');
  assert.throws(() => parseRestoreArgs([]), RestoreError);
  assert.throws(() => parseRestoreArgs(['--backup', legacyDb, '--nope']), RestoreError);
});
