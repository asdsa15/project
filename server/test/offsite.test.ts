/**
 * 异地副本单测（v1.6 §13.1「异地副本」）：参数解析 / 规划 / dry-run / 推送与失败状态 / check / drill / 告警试发。
 * 用注入的假 restic 与临时目录，不联网、不依赖本机安装 restic。
 * 运行：cd server && npx tsx --test test/offsite.test.ts
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import Database from 'better-sqlite3';
import type { OffsiteConfig, ResticRunResult } from '../src/lib/offsite.js';

const here = fileURLToPath(new URL('.', import.meta.url));
const serverDir = resolve(here, '..');
const schemaPath = join(serverDir, 'src', 'db', 'schema.sql');

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-offsite-test-'));
const dataDir = join(tmp, 'data');
const dbPath = join(dataDir, 'lifeos.db');
const uploadsDir = join(dataDir, 'uploads');
const backupDir = join(tmp, 'backups');
const stateFile = join(tmp, 'offsite-state.json');
const passwordFile = join(tmp, 'restic-password.txt');
writeFileSync(passwordFile, 'not-a-real-secret\n');
process.env['LIFEOS_DB_PATH'] = dbPath;
process.env['LIFEOS_UPLOADS_DIR'] = uploadsDir;
process.env['LIFEOS_BACKUP_DIR'] = backupDir;
process.env['LIFEOS_BACKUP_KEEP'] = '7';
process.env['LIFEOS_BACKUP_STATE_FILE'] = join(tmp, 'backup-state.json');
process.env['LIFEOS_OFFSITE_STATE_FILE'] = stateFile;

const { runBackup, verifyBackup } = await import('../src/lib/backup.js');
const {
  buildBackupArgs,
  buildCheckArgs,
  buildForgetArgs,
  buildRestoreLatestArgs,
  buildSnapshotsArgs,
  parseOffsiteCliArgs,
  parseSnapshots,
  planOffsite,
  readOffsiteState,
  resolveOffsiteConfig,
  runOffsiteCheck,
  runOffsiteDrill,
  runOffsitePush,
  runOffsiteTestAlert,
} = await import('../src/lib/offsite.js');

test.after(() => {
  try {
    rmSync(tmp, { recursive: true, force: true });
  } catch {
    /* ignore */
  }
});

function seedAndBackup() {
  mkdirSync(uploadsDir, { recursive: true });
  writeFileSync(join(uploadsDir, 'photo-1.txt'), 'photo bytes');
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
       VALUES ('tx-1', 'm1', 9.9, 'expense', '2026-05-01T10:00:00.000Z', ?, ?)`,
    ).run(ts, ts);
  } finally {
    db.close();
  }
  return runBackup();
}

function offsiteConfig(overrides: Partial<OffsiteConfig> = {}): OffsiteConfig {
  const cfg = resolveOffsiteConfig({
    ...process.env,
    RESTIC_REPOSITORY: 'rest:http://127.0.0.1:8000/lifeos',
    RESTIC_PASSWORD_FILE: passwordFile,
    LIFEOS_OFFSITE_STATE_FILE: stateFile,
    LIFEOS_OFFSITE_PROJECT_ROOT: join(serverDir, '..'),
    LIFEOS_OFFSITE_KEEP_DAILY: '7',
    LIFEOS_OFFSITE_KEEP_WEEKLY: '4',
    LIFEOS_OFFSITE_KEEP_MONTHLY: '12',
  });
  return { ...cfg, ...overrides };
}

test('CLI 参数解析与 restic 参数构造', () => {
  assert.deepEqual(parseOffsiteCliArgs(['--push', '--dry-run', '--json']), { action: 'push', json: true, dryRun: true, errors: [] });
  assert.equal(parseOffsiteCliArgs(['--check']).action, 'check');
  assert.equal(parseOffsiteCliArgs(['--drill']).action, 'drill');
  assert.equal(parseOffsiteCliArgs(['--test-alert']).action, 'test-alert');
  assert.equal(parseOffsiteCliArgs(['--help']).action, 'help');
  assert.ok(parseOffsiteCliArgs(['--check']).json === false);
  const multi = parseOffsiteCliArgs(['--push', '--check']);
  assert.equal(multi.errors.length, 1);
  assert.ok(multi.errors[0]?.includes('一次只能执行一个动作'));
  const unknown = parseOffsiteCliArgs(['--push', '--bogus']);
  assert.ok(unknown.errors.some((e) => e.includes('未知参数')));
  assert.ok(parseOffsiteCliArgs([]).errors.some((e) => e.includes('缺少动作参数')));

  const cfg = offsiteConfig();
  assert.deepEqual(buildBackupArgs('/stage/x'), ['backup', '/stage/x', '--tag', 'lifeos-backup', '--tag', 'lifeos', '--host', 'lifeos']);
  assert.deepEqual(buildForgetArgs(cfg), ['forget', '--tag', 'lifeos-backup', '--keep-daily', '7', '--keep-weekly', '4', '--keep-monthly', '12', '--prune']);
  assert.deepEqual(buildCheckArgs(cfg), ['check', '--read-data-subset', '1/10']);
  assert.deepEqual(buildSnapshotsArgs(), ['snapshots', '--tag', 'lifeos-backup', '--json']);
  assert.deepEqual(buildRestoreLatestArgs('/tmp/x'), ['restore', 'latest', '--tag', 'lifeos-backup', '--target', '/tmp/x']);
  assert.equal(cfg.repository, 'rest:http://127.0.0.1:8000/lifeos');
  assert.equal(cfg.password_file, resolve(passwordFile));
  assert.equal(cfg.state_file, resolve(stateFile));
  assert.equal(cfg.keep_daily, 7);
  assert.equal(cfg.keep_weekly, 4);
  assert.equal(cfg.keep_monthly, 12);
  assert.equal(parseSnapshots('[{"id":"b","time":"2026-12-20T00:00:00Z"},{"id":"a","short_id":"a","time":"2026-12-21T00:00:00Z"}]').latest?.id, 'a');
  assert.equal(parseSnapshots('not-json').latest, null);
});

test('规划：选定最新已校验批次、包含配置模板与构建清单；未就绪推送返回 skipped（不假成功）', async () => {
  const backup = seedAndBackup();
  const fakeFound = { findRestic: () => ({ available: true, version: 'restic 0.17.0' }) };
  const plan = planOffsite(offsiteConfig(), { dryRun: true, deps: fakeFound });
  assert.equal(plan.ok, true, JSON.stringify(plan.errors));
  assert.equal(plan.latest_backup?.batch, backup.backupPath.split(/[\\/]/).pop());
  assert.equal(plan.latest_backup?.verified, true);
  assert.equal(plan.configured.ready, true);
  assert.equal(plan.restic.available, true);
  const dests = plan.files.map((f) => f.dest);
  assert.ok(dests.some((d) => d.endsWith('/manifest.json')));
  assert.ok(dests.some((d) => d.endsWith(`/${plan.latest_backup!.db_file}`)));
  assert.ok(dests.some((d) => d.endsWith('/uploads/photo-1.txt')));
  assert.ok(dests.some((d) => d.startsWith('config/')));
  assert.equal(dests.some((d) => d === 'config/.env' || d.endsWith('/.env')), false, '不应收集含密钥的 .env');
  assert.ok(dests.includes('config/server.env.example'), '只收集 .env.example 模板');
  assert.ok(plan.total_bytes > 0);
  assert.equal((plan.build_manifest?.['backup'] as any)?.batch, plan.latest_backup?.batch);
  assert.equal((plan.build_manifest?.['retention'] as any)?.monthly, 12);

  // 未安装 restic / 未配置仓库 → push 返回 skipped（退出码 3），不写成功状态
  const noRestic = offsiteConfig({ restic_bin: 'definitely-not-a-restic-binary-xyz', state_file: join(tmp, 'skipped-state.json') });
  const skipped = await runOffsitePush(noRestic, {});
  assert.equal(skipped.ok, false);
  assert.equal(skipped.status, 'skipped');
  assert.ok(skipped.reason?.includes('restic') || skipped.reason?.includes('未就绪'));
  assert.equal(existsSync(join(tmp, 'skipped-state.json')), false);

  const noRepo = offsiteConfig({ repository: null, state_file: join(tmp, 'skipped-state2.json') });
  const skipped2 = await runOffsitePush(noRepo, fakeFound);
  assert.equal(skipped2.status, 'skipped');
  assert.ok(skipped2.reason?.includes('RESTIC_REPOSITORY'));
});

test('推送：调用 restic backup/forget/snapshots，暂存目录含备份+模板+构建清单并在结束后清理', async () => {
  const cfg = offsiteConfig({ state_file: join(tmp, 'push-ok-state.json') });
  const stageRoot = join(tmp, 'stage-root');
  const calls: string[][] = [];
  let stagedInspection: { hasManifest: boolean; hasConfig: boolean; hasBuild: boolean; hasDb: boolean } | null = null;
  const batchName = planOffsite(cfg, { deps: { findRestic: () => ({ available: true, version: 'x' }) } }).latest_backup!.batch;
  const runRestic = (config: OffsiteConfig, args: string[]): ResticRunResult => {
    calls.push(args);
    if (args[0] === 'backup') {
      const stageDir = args[1]!;
      stagedInspection = {
        hasManifest: existsSync(join(stageDir, 'build-manifest.json')),
        hasConfig: existsSync(join(stageDir, 'config', 'docker-compose.yml')),
        hasBuild: existsSync(join(stageDir, 'backup', batchName, 'manifest.json')) && existsSync(join(stageDir, 'backup', batchName, 'uploads', 'photo-1.txt')),
        hasDb: stagedInspection !== null,
      };
      return { status: 0, stdout: '', stderr: '' };
    }
    if (args[0] === 'forget') return { status: 0, stdout: '', stderr: '' };
    if (args[0] === 'snapshots') return { status: 0, stdout: JSON.stringify([{ id: 'snap-123', short_id: 'snap-123', time: '2026-12-21T01:00:00Z' }]), stderr: '' };
    return { status: 1, stdout: '', stderr: 'unexpected' };
  };
  const res = await runOffsitePush(cfg, { findRestic: () => ({ available: true, version: 'restic 0.17.0' }), runRestic, stageRoot });
  assert.equal(res.ok, true, JSON.stringify(res));
  assert.equal(res.status, 'ok');
  assert.equal(res.snapshot_id, 'snap-123');
  assert.equal(res.retention_ok, true);
  assert.deepEqual(calls.map((c) => c[0]), ['backup', 'forget', 'snapshots']);
  assert.ok(stagedInspection!.hasManifest && stagedInspection!.hasConfig && stagedInspection!.hasBuild);
  assert.deepEqual(readdirSync(stageRoot), [], '暂存目录应清理');
  const st = readOffsiteState(cfg.state_file);
  assert.equal(st.last_status, 'ok');
  assert.equal(st.last_snapshot_id, 'snap-123');
  assert.equal(st.last_backup_batch, batchName);
  assert.ok(st.last_success_at);
});

test('推送失败：记录错误状态且错误文本脱敏（不泄露 restic 输出中的 token）', async () => {
  const cfg = offsiteConfig({ state_file: join(tmp, 'push-fail-state.json') });
  const res = await runOffsitePush(cfg, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: (_c, args) => {
      if (args[0] === 'backup') return { status: 1, stdout: '', stderr: 'fatal: repository unreachable token=SUPERSECRET999' };
      return { status: 0, stdout: '', stderr: '' };
    },
    stageRoot: join(tmp, 'stage-fail'),
  });
  assert.equal(res.ok, false);
  assert.equal(res.status, 'error');
  assert.equal(res.errors[0]?.includes('SUPERSECRET999'), false);
  assert.ok(res.errors[0]?.includes('[REDACTED]'));
  const st = readOffsiteState(cfg.state_file);
  assert.equal(st.last_status, 'error');
  assert.equal((st.last_error ?? '').includes('SUPERSECRET999'), false);
  assert.ok(st.last_success_at === null);

  // forget 失败也视为失败（不假成功），且保留错误
  const cfg2 = offsiteConfig({ state_file: join(tmp, 'push-fail-state2.json') });
  const res2 = await runOffsitePush(cfg2, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: (_c, args) => (args[0] === 'forget' ? { status: 2, stdout: '', stderr: 'prune failed' } : { status: 0, stdout: '[]', stderr: '' }),
    stageRoot: join(tmp, 'stage-fail2'),
  });
  assert.equal(res2.ok, false);
  assert.equal(res2.status, 'error');
  assert.ok(res2.errors.some((e) => e.includes('restic forget')));
});

test('校验 check：列出快照并运行 restic check；无快照/check 失败报错；未配置 skipped', async () => {
  const cfg = offsiteConfig();
  const snapOk: ResticRunResult = {
    status: 0,
    stdout: JSON.stringify([{ id: 's1', short_id: 's1', time: '2026-12-20T19:00:00Z' }]),
    stderr: '',
  };
  const ok = await runOffsiteCheck(cfg, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: (_c, args) => (args[0] === 'snapshots' ? snapOk : { status: 0, stdout: '', stderr: '' }),
  });
  assert.equal(ok.ok, true);
  assert.equal(ok.snapshots, 1);
  assert.equal(ok.latest_snapshot?.id, 's1');

  const checkFail = await runOffsiteCheck(cfg, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: (_c, args) => (args[0] === 'snapshots' ? snapOk : { status: 1, stdout: '', stderr: 'pack corrupted' }),
  });
  assert.equal(checkFail.ok, false);
  assert.ok(checkFail.errors.some((e) => e.includes('restic check')));

  const empty = await runOffsiteCheck(cfg, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: () => ({ status: 0, stdout: '[]', stderr: '' }),
  });
  assert.equal(empty.ok, false);
  assert.ok(empty.errors.some((e) => e.includes('没有 lifeos-backup 快照')));

  const skipped = await runOffsiteCheck(offsiteConfig({ repository: null }), {});
  assert.equal(skipped.status, 'skipped');
  assert.equal(skipped.ok, false);
});

test('恢复演练 drill：恢复最新快照到隔离临时目录并跑 verifyBackup + restoreDrill，报告丢失窗口并清理', async () => {
  const latest = planOffsite(offsiteConfig(), { deps: { findRestic: () => ({ available: true, version: 'x' }) } }).latest_backup!;
  const batchName = latest.batch;
  const cfg = offsiteConfig({ state_file: join(tmp, 'drill-state.json') });
  const runRestic = (_c: OffsiteConfig, args: string[]): ResticRunResult => {
    if (args[0] === 'restore') {
      const target = args[args.indexOf('--target') + 1]!;
      mkdirSync(join(target, 'backup'), { recursive: true });
      cpSync(join(backupDir, batchName), join(target, 'backup', batchName), { recursive: true });
      mkdirSync(join(target, 'config'), { recursive: true });
      writeFileSync(join(target, 'config', 'docker-compose.yml'), 'services: {}\n');
      writeFileSync(join(target, 'build-manifest.json'), '{}');
      return { status: 0, stdout: '', stderr: '' };
    }
    return { status: 1, stdout: '', stderr: 'unexpected' };
  };
  const res = await runOffsiteDrill(cfg, { findRestic: () => ({ available: true, version: 'restic fake' }), runRestic });
  assert.equal(res.ok, true, JSON.stringify(res.errors));
  assert.equal(res.verify?.ok, true);
  assert.equal(res.drill?.ok, true);
  assert.equal(res.backup?.batch, batchName);
  assert.equal(typeof res.missing_window_seconds, 'number');
  assert.ok((res.missing_window_seconds ?? -1) >= 0);
  assert.equal(res.temp_dir_cleaned, true, '隔离临时目录应清理');
  const st = readOffsiteState(cfg.state_file);
  assert.equal(st.last_drill_ok, true);
  assert.equal(typeof st.last_drill_at, 'string');

  // restore 失败 → error + 清理临时目录
  const cfgFail = offsiteConfig({ state_file: join(tmp, 'drill-fail-state.json') });
  const resFail = await runOffsiteDrill(cfgFail, {
    findRestic: () => ({ available: true, version: 'restic fake' }),
    runRestic: () => ({ status: 1, stdout: '', stderr: 'restore failed' }),
  });
  assert.equal(resFail.ok, false);
  assert.equal(resFail.status, 'error');
  assert.equal(resFail.temp_dir_cleaned, true);
  assert.equal(readOffsiteState(cfgFail.state_file).last_drill_ok, null);

  // 未配置 → skipped
  const resSkip = await runOffsiteDrill(offsiteConfig({ password_file: null }), {});
  assert.equal(resSkip.status, 'skipped');
  assert.equal(resSkip.ok, false);
});

test('告警试发：未配置通道明确失败；配置 webhook 时通过假 fetch 发送测试事件', async () => {
  const none = await runOffsiteTestAlert({});
  assert.equal(none.ok, false);
  assert.ok(none.errors[0]?.includes('未配置告警通道'));

  const calls: Array<{ url: string; body: string }> = [];
  const fetchImpl = (async (url: string, init?: RequestInit) => {
    calls.push({ url, body: typeof init?.body === 'string' ? init.body : '' });
    return { ok: true, status: 200, json: async () => ({}) } as unknown as Response;
  }) as unknown as typeof fetch;
  const res = await runOffsiteTestAlert(
    {
      ALERT_WEBHOOK_URL: 'https://hooks.example.com/SECRET-HOOK',
      MONITOR_STATE_FILE: join(tmp, 'test-alert-monitor-state.json'),
      LIFEOS_DB_PATH: dbPath,
    },
    { fetchImpl },
  );
  assert.equal(res.ok, true);
  assert.equal(res.results.length, 1);
  assert.equal(res.results[0]?.ok, true);
  assert.equal(res.results[0]?.target.includes('SECRET-HOOK'), false);
  assert.ok(calls[0]?.url.includes('SECRET-HOOK'));
  assert.ok(calls[0]?.body.includes('"type":"test"'));
});

test('CLI dry-run：输出计划 JSON、不调用 restic、不写状态文件', () => {
  const require = createRequire(import.meta.url);
  let tsxCli = '';
  try {
    tsxCli = join(resolve(require.resolve('tsx/package.json'), '..'), 'dist', 'cli.mjs');
  } catch {
    tsxCli = '';
  }
  if (!tsxCli || !existsSync(tsxCli)) {
    const candidates = [join(serverDir, 'node_modules', 'tsx', 'dist', 'cli.mjs'), join(serverDir, '..', 'node_modules', 'tsx', 'dist', 'cli.mjs')];
    tsxCli = candidates.find((p) => existsSync(p)) ?? '';
  }
  assert.ok(tsxCli && existsSync(tsxCli), '应找到 tsx CLI');
  const stateOut = join(tmp, 'cli-dry-state.json');
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    LIFEOS_DB_PATH: dbPath,
    LIFEOS_UPLOADS_DIR: uploadsDir,
    LIFEOS_BACKUP_DIR: backupDir,
    LIFEOS_BACKUP_STATE_FILE: join(tmp, 'cli-dry-backup-state.json'),
    LIFEOS_OFFSITE_STATE_FILE: stateOut,
    LIFEOS_OFFSITE_PROJECT_ROOT: join(serverDir, '..'),
    RESTIC_REPOSITORY: 'rest:http://127.0.0.1:8000/lifeos',
    RESTIC_PASSWORD_FILE: passwordFile,
    LIFEOS_OFFSITE_RESTIC: 'definitely-not-a-restic-binary-xyz',
  };
  const r = spawnSync(process.execPath, [tsxCli, join(serverDir, 'scripts', 'backup-offsite.mts'), '--push', '--dry-run', '--json'], {
    cwd: serverDir,
    env,
    encoding: 'utf8',
    timeout: 120_000,
  });
  let out: any = {};
  try {
    out = JSON.parse(r.stdout ?? '');
  } catch {
    out = {};
  }
  assert.equal(r.status, 0, JSON.stringify({ stdout: r.stdout, stderr: r.stderr }));
  assert.equal(out.dry_run, true);
  assert.equal(out.ok, true);
  assert.equal(out.status, 'planned_not_ready');
  assert.equal(out.restic.available, false);
  assert.equal(out.configured.ready, false);
  assert.equal(existsSync(stateOut), false, 'dry-run 不写状态文件');
  // 真正 push（未就绪）→ skipped 退出码 3，不假成功
  const r2 = spawnSync(process.execPath, [tsxCli, join(serverDir, 'scripts', 'backup-offsite.mts'), '--push', '--json'], {
    cwd: serverDir,
    env,
    encoding: 'utf8',
    timeout: 120_000,
  });
  let out2: any = {};
  try {
    out2 = JSON.parse(r2.stdout ?? '');
  } catch {
    out2 = {};
  }
  assert.equal(r2.status, 3, JSON.stringify({ status: r2.status, stdout: r2.stdout, stderr: r2.stderr }));
  assert.equal(out2.status, 'skipped');
  assert.equal(existsSync(stateOut), false);
});
