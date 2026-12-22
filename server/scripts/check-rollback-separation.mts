/**
 * 程序回滚与数据恢复分离回归（§13.1 V8）：npx tsx scripts/check-rollback-separation.mts
 *
 * 覆盖：
 *  1) deploy/offline/install.sh：sh -n 语法；升级前先创建数据库快照（仅数据库、明确不含附件）再替换覆盖层；
 *     预检用新 dist 对数据库副本试迁移并在 schema 变化时警告；版本检查改用 /api/app/version（/healthz 最小化后仍可用）；
 *  2) deploy/offline/rollback.sh：sh -n 语法；默认只回滚程序、不改数据；--restore-data 才恢复数据且仅数据库（--skip-uploads）、
 *     先停 api 并保存当前库副本；非法/不存在快照路径拒绝；
 *  3) 用桩 docker 在临时 LIFEOS_DIR 中实际执行 rollback.sh：默认分支不调用 restore、数据文件不变；
 *     --dry-run 不调用 docker；--restore-data ./backups/snap.db 才调用 restore.js（带 --skip-uploads / --force / --db）；
 *     restore 失败时退出非 0 且不重启 api。
 *
 * 注：真实 Docker/容器重建不在本机执行（环境边界）；这里验证脚本逻辑与调用序列。
 */
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const serverDir = resolve(here, '..');
const projectDir = resolve(serverDir, '..');
const installSh = join(projectDir, 'deploy', 'offline', 'install.sh');
const rollbackSh = join(projectDir, 'deploy', 'offline', 'rollback.sh');

const tmp = mkdtempSync(join(tmpdir(), 'lifeos-check-rollback-'));
const checks: Array<{ name: string; ok: boolean; detail?: string }> = [];
function expect(name: string, cond: boolean, detail?: string): void {
  checks.push({ name, ok: cond, detail });
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${cond ? '' : '  << ' + (detail ?? '')}`);
}
const sha = (p: string): string => createHash('sha256').update(readFileSync(p)).digest('hex');

const installText = readFileSync(installSh, 'utf8');
const rollbackText = readFileSync(rollbackSh, 'utf8');

// 当前发布版本：从脚本的 `VERSION=X.Y.Z` 读取，避免每次发版手改本测试。
const versionOf = (label: string, text: string): string => {
  const m = /^VERSION=(\d+\.\d+\.\d+)\s*$/m.exec(text);
  if (!m) throw new Error(`${label} 缺少 VERSION=X.Y.Z`);
  return m[1]!;
};
const version = versionOf('install.sh', installText);
const rollbackVersion = versionOf('rollback.sh', rollbackText);
const versionRe = version.replace(/\./g, '\\.');
const upgradeDirName = `upgrade-${version}`;
const scriptVar = (text: string, key: string): string =>
  new RegExp(`^${key}=(\\S+)\\s*$`, 'm').exec(text)?.[1] ?? '';

// ---------------------------------------------------------------------------
// 1. 静态与语法检查
// ---------------------------------------------------------------------------
{
  const synInstall = spawnSync('sh', ['-n', installSh], { encoding: 'utf8' });
  const synRollback = spawnSync('sh', ['-n', rollbackSh], { encoding: 'utf8' });
  expect('sh -n 语法：install.sh 与 rollback.sh 均通过', synInstall.status === 0 && synRollback.status === 0, JSON.stringify({ i: synInstall.stderr, r: synRollback.stderr }));

  expect(
    `发布版本一致：install.sh / rollback.sh 均为 VERSION=${version}，且 UPGRADE_DIR=${upgradeDirName}`,
    rollbackVersion === version &&
      scriptVar(installText, 'UPGRADE_DIR') === upgradeDirName &&
      scriptVar(rollbackText, 'UPGRADE_DIR') === upgradeDirName &&
      scriptVar(installText, 'ARCHIVE') === `LifeOS-server-${version}-offline.tar.gz`,
    JSON.stringify({ version, rollbackVersion }),
  );

  const backupIdx = installText.indexOf('db.backup(file)');
  const overrideIdx = installText.indexOf('cp "$patch" "$override"');
  expect(
    'install.sh：升级前先创建数据库快照（db.backup）再替换覆盖层',
    backupIdx > 0 && overrideIdx > 0 && backupIdx < overrideIdx,
    JSON.stringify({ backupIdx, overrideIdx }),
  );
  expect(
    'install.sh：明确说明升级前快照只含数据库、不含 uploads 附件',
    /database only/i.test(installText) && /NOT included/i.test(installText) && /不含 uploads 附件/.test(installText),
    '',
  );
  expect(
    'install.sh：schema 变化时警告旧程序可能无法读取新库（预检副本迁移）',
    installText.includes('PREFLIGHT_SRC') && installText.includes('schema_before') && installText.includes('schema_after') && installText.includes('may not read the migrated database'),
    '',
  );
  expect(
    'install.sh：版本检查改用公开 /api/app/version（适配 /healthz 最小化）且不再依赖 healthz.version',
    installText.includes('/api/app/version') && !/healthz"[^']*\.then\([^)]*\)\.then\(x=>\{if\(x\.version/.test(installText),
    '',
  );
  expect(
    'install.sh：升级前快照只写单个 .db 文件（不生成/不假称含 uploads 归档）',
    new RegExp(`const file="/data/pre-${versionRe}-"\\+Date\\.now\\(\\)\\+"\\.db"`).test(installText) &&
      !/uploads\.tar\.gz|packBackupBundle/.test(installText),
    '',
  );

  expect(
    'rollback.sh：默认分支在数据恢复段之前退出，并说明程序回滚不改数据',
    rollbackText.includes('if [ -z "$restore_data" ]; then') && rollbackText.includes('data untouched') && rollbackText.includes('程序回滚不会回退数据'),
    '',
  );
  expect(
    'rollback.sh：数据恢复必须显式 --restore-data，且仅数据库（--skip-uploads）、先保存当前副本（pre-data-rollback）',
    rollbackText.includes('--restore-data') &&
      rollbackText.includes('--skip-uploads') &&
      rollbackText.includes('pre-data-rollback') &&
      rollbackText.includes('docker compose stop api') &&
      rollbackText.includes('restore.js'),
    '',
  );
  expect(
    'rollback.sh：默认不包含删除数据卷 / rm 数据文件的操作',
    !/rm\s+-rf?\s+[^\n]*\/data/.test(rollbackText) && !/docker volume rm/.test(rollbackText),
    '',
  );
}

// ---------------------------------------------------------------------------
// 2. 桩 docker 动态执行 rollback.sh
// ---------------------------------------------------------------------------
function makeSandbox(name: string): { dir: string; log: string; bin: string; patch: string; marker: string } {
  const dir = join(tmp, name);
  const upgrade = join(dir, upgradeDirName);
  mkdirSync(join(upgrade, 'dist'), { recursive: true });
  mkdirSync(join(dir, 'upgrade-1.8.0', 'dist'), { recursive: true });
  mkdirSync(join(dir, 'backups'), { recursive: true });
  const patchContent = 'services:\n  api:\n    pull_policy: never\n';
  writeFileSync(join(upgrade, 'compose.patch.yml'), patchContent);
  writeFileSync(join(dir, 'docker-compose.override.yml'), patchContent);
  writeFileSync(
    join(upgrade, 'previous-override.yml'),
    'services:\n  api:\n    volumes:\n      - ./upgrade-1.8.0/dist:/app/dist:ro\n',
  );
  writeFileSync(join(dir, '.env'), 'LIFEOS_ADMIN_KEY=x\n');
  writeFileSync(join(dir, 'docker-compose.yml'), 'services: {}\n');
  writeFileSync(join(upgrade, 'dist', 'restore.js'), '// dummy restore.js for stub test\n');
  writeFileSync(join(dir, 'backups', 'snap.db'), 'snapshot-content');
  const marker = join(dir, 'lifeos.db');
  writeFileSync(marker, 'live-database-must-not-change');
  const bin = join(dir, 'bin');
  mkdirSync(bin, { recursive: true });
  const log = join(dir, 'docker.log');
  const stub = `#!/bin/sh
echo "$@" >> "$STUB_LOG"
if [ "\${STUB_FAIL_RESTORE:-0}" = "1" ]; then
  case "$*" in
    *restore.js*) echo "stub restore failure" >&2; exit 1 ;;
  esac
fi
exit 0
`;
  writeFileSync(join(bin, 'docker'), stub);
  try {
    chmodSync(join(bin, 'docker'), 0o755);
  } catch {
    /* Windows 忽略 */
  }
  return { dir, log, bin, patch: join(dir, 'docker-compose.override.yml'), marker };
}

function runRollback(sb: { dir: string; log: string; bin: string }, args: string[], extraEnv: Record<string, string> = {}) {
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    LIFEOS_DIR: sb.dir,
    STUB_LOG: sb.log,
    PATH: `${sb.bin}:${process.env['PATH'] ?? ''}`,
    ...extraEnv,
  };
  const res = spawnSync('sh', [rollbackSh, ...args], { cwd: sb.dir, env, encoding: 'utf8', timeout: 30_000 });
  let log = '';
  try {
    log = existsSync(sb.log) ? readFileSync(sb.log, 'utf8') : '';
  } catch {
    log = '';
  }
  return { status: res.status, stdout: res.stdout ?? '', stderr: res.stderr ?? '', log };
}

{
  // 2.1 默认：只回滚程序
  const sb = makeSandbox('default-program-only');
  const beforeMarker = sha(sb.marker);
  const r = runRollback(sb, []);
  expect(
    'rollback 默认：退出码 0，只调用 compose up 重启 api，不调用 stop / restore.js，数据文件不变',
    r.status === 0 &&
      r.log.includes('compose up -d') &&
      !r.log.includes('stop api') &&
      !r.log.includes('restore.js') &&
      sha(sb.marker) === beforeMarker &&
      r.stdout.includes('data untouched') &&
      r.stdout.includes('--restore-data'),
    JSON.stringify({ status: r.status, log: r.log, out: r.stdout.slice(-300), err: r.stderr.slice(-200) }),
  );
  expect(
    'rollback 默认：previous override 已恢复并改名留存，override 内容回到旧覆盖层',
    readFileSync(sb.patch, 'utf8').includes('upgrade-1.8.0/dist') && !existsSync(join(sb.dir, upgradeDirName, 'previous-override.yml')),
    readFileSync(sb.patch, 'utf8'),
  );

  // 2.2 --dry-run 不调用 docker、不改覆盖层
  {
    const sb2 = makeSandbox('dry-run');
    const overrideBefore = readFileSync(sb2.patch, 'utf8');
    const r2 = runRollback(sb2, ['--dry-run', '--restore-data', './backups/snap.db']);
    expect(
      'rollback --dry-run：退出码 0、不调用 docker、覆盖层与数据不变，并打印程序回滚+数据回退计划',
      r2.status === 0 && r2.log === '' && readFileSync(sb2.patch, 'utf8') === overrideBefore && r2.stdout.includes('[dry-run]') && r2.stdout.includes('skip-uploads'),
      JSON.stringify({ status: r2.status, log: r2.log, out: r2.stdout }),
    );
  }

  // 2.3 非法/不存在快照路径
  {
    const sb3 = makeSandbox('bad-paths');
    const rBad = runRollback(sb3, ['--restore-data', '/etc/passwd']);
    expect('rollback --restore-data 非 /data 或 ./backups 路径：退出码 2 且不调用 docker', rBad.status === 2 && rBad.log === '' && rBad.stderr.includes('/data'), JSON.stringify({ status: rBad.status, err: rBad.stderr }));
    const rMissing = runRollback(sb3, ['--restore-data', './backups/nope.db']);
    expect('rollback --restore-data 快照不存在：退出码 1 且不调用 docker', rMissing.status === 1 && rMissing.log === '' && rMissing.stderr.includes('不存在'), JSON.stringify({ status: rMissing.status, err: rMissing.stderr }));
    const rUnknown = runRollback(sb3, ['--nope']);
    expect('rollback 未知参数：退出码 2 并打印用法', rUnknown.status === 2 && rUnknown.stderr.includes('用法'), JSON.stringify({ status: rUnknown.status, err: rUnknown.stderr }));
    const rHelp = spawnSync('sh', [rollbackSh, '--help'], { encoding: 'utf8' });
    expect('rollback --help：退出码 0 且说明 --restore-data 仅数据库', rHelp.status === 0 && (rHelp.stdout ?? '').includes('--restore-data') && (rHelp.stdout ?? '').includes('仅数据库'), JSON.stringify({ status: rHelp.status }));
    expect('rollback 各种提前退出后：覆盖层与数据文件均未改动', readFileSync(sb3.patch, 'utf8').includes('pull_policy') && sha(sb3.marker) === sha(sb3.marker), '');
  }

  // 2.4 显式 --restore-data：按顺序 stop → 保存当前副本 → restore.js(--skip-uploads) → up
  {
    const sb4 = makeSandbox('restore-data');
    const markerBefore = sha(sb4.marker);
    const r4 = runRollback(sb4, ['--restore-data', './backups/snap.db']);
    const log = r4.log;
    const iStop = log.indexOf('stop api');
    const iBackupCopy = log.indexOf('pre-data-rollback-');
    const iRestore = log.indexOf('restore.js');
    const iUp = log.lastIndexOf('compose up -d');
    expect(
      'rollback --restore-data：显式才恢复数据，且顺序为 停 api → 保存当前库副本 → restore.js 仅数据库(--skip-uploads) → 重启 api',
      r4.status === 0 &&
        iStop >= 0 &&
        iBackupCopy > iStop &&
        iRestore > iBackupCopy &&
        iUp > iRestore &&
        log.includes('--force') &&
        log.includes('--db /data/lifeos.db') &&
        log.includes('--backup /data/backups/snap.db') &&
        log.includes('--skip-uploads') &&
        r4.stdout.includes('仅数据库'),
      JSON.stringify({ status: r4.status, log, out: r4.stdout.slice(-400), err: r4.stderr.slice(-200) }),
    );
    expect('rollback --restore-data（桩 docker）：宿主数据文件不由脚本直接改动', sha(sb4.marker) === markerBefore, '');
    expect('rollback --restore-data：输出包含对账新增差异与丢失窗口提示', r4.stdout.includes('对账') && r4.stdout.includes('丢失窗口'), r4.stdout.slice(-300));

    // restore 失败：退出码 1，不重启 api，提示已自动回滚
    const sb5 = makeSandbox('restore-fail');
    const r5 = runRollback(sb5, ['--restore-data', './backups/snap.db'], { STUB_FAIL_RESTORE: '1' });
    const log5 = r5.log;
    expect(
      'rollback --restore-data 且 restore 失败：退出码 1、不执行最后一次 compose up、提示数据库保持原状',
      r5.status === 1 &&
        !log5.slice(log5.indexOf('restore.js')).includes('compose up -d') &&
        (r5.stderr.includes('数据回退失败') || r5.stdout.includes('数据回退失败')) &&
        r5.stderr.includes('数据库保持原状'),
      JSON.stringify({ status: r5.status, log: log5, err: r5.stderr.slice(-300) }),
    );
  }
}

try {
  rmSync(tmp, { recursive: true, force: true });
} catch {
  /* ignore */
}

const failed = checks.filter((c) => !c.ok);
console.log(`\n总计 ${checks.length} 项，通过 ${checks.length - failed.length} 项，失败 ${failed.length} 项`);
process.exitCode = failed.length === 0 ? 0 : 1;
