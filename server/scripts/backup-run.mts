/**
 * LifeOS 备份 CLI（批次 0.9）：应用层一致性快照 + uploads 目录 + manifest 校验 + 恢复演练。
 *
 * 用法（在 server/ 目录下执行）：
 *   npx tsx scripts/backup-run.mts --run [--json]
 *   npx tsx scripts/backup-run.mts --verify <manifest.json|备份批次目录> [--json]
 *   npx tsx scripts/backup-run.mts --drill [备份批次目录|manifest.json|latest] [--json]
 *   npx tsx scripts/backup-run.mts --list [--json]
 *
 * 环境变量：LIFEOS_DB_PATH / LIFEOS_UPLOADS_DIR / LIFEOS_BACKUP_DIR / LIFEOS_BACKUP_KEEP（默认 7）。
 * 退出码：0 成功；1 备份/校验/演练失败；2 参数错误。
 * 注意：--drill 的标准输出始终是 JSON 报告；--verify/--drill 失败时 stderr 有中文错误说明。
 */
import { config as loadEnv } from 'dotenv';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  listBackups,
  resolveBackupConfig,
  restoreDrill,
  runBackup,
  verifyBackup,
} from '../src/lib/backup.js';

const HERE = dirname(fileURLToPath(import.meta.url));
// 读取 server/.env（不覆盖进程里已显式设置的变量）
loadEnv({ path: resolve(HERE, '..', '.env') });

const USAGE = `LifeOS 备份工具（应用层一致性快照 + uploads + manifest + 恢复演练）

用法:
  npx tsx scripts/backup-run.mts --run [--json]
  npx tsx scripts/backup-run.mts --verify <manifest.json|备份批次目录> [--json]
  npx tsx scripts/backup-run.mts --drill [备份批次目录|manifest.json|latest] [--json]
  npx tsx scripts/backup-run.mts --list [--json]
  npx tsx scripts/backup-run.mts --help

动作（一次只能选一个）:
  --run                  立即备份：SQLite 一致性快照 + uploads 目录副本 + manifest.json
  --verify <路径>        校验备份内 db/uploads 的大小与 sha256 是否与 manifest 一致
  --drill [路径]         恢复演练（只读备份，在系统临时目录副本上做完整性/外键/关键表检查）；缺省或 latest 取最新备份
  --list                 只读列出备份批次（不创建目录、不写文件）
  --json                 以 JSON 输出 --run/--verify/--list 的结果（--drill 始终输出 JSON 报告）

环境变量:
  LIFEOS_DB_PATH         源数据库（未设置时用 DB_PATH，再缺省为 server/data/lifeos.db）
  LIFEOS_UPLOADS_DIR     源 uploads 目录（缺省为数据库同级的 uploads）
  LIFEOS_BACKUP_DIR      备份目录（缺省为 server/data/backups）
  LIFEOS_BACKUP_KEEP     保留最近多少份本工具备份（正整数，缺省 7）

退出码: 0 成功；1 备份/校验/演练失败；2 参数错误。
边界: 仅应用层快照 + 保留 + 演练，不包含 Litestream 连续 WAL 复制 / 时间点恢复 / LTX 压缩。`;

type Action =
  | { kind: 'run' }
  | { kind: 'verify'; target: string }
  | { kind: 'drill'; target: string | null }
  | { kind: 'list' }
  | { kind: 'help' };

function parseArgs(argv: string[]): { action: Action | null; json: boolean; errors: string[] } {
  let json = false;
  let action: Action | null = null;
  let help = false;
  const errors: string[] = [];
  const setAction = (a: Action): void => {
    if (action) errors.push('一次只能执行一个动作（--run / --verify / --drill / --list）');
    else action = a;
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === '--json') {
      json = true;
    } else if (arg === '--run') {
      setAction({ kind: 'run' });
    } else if (arg === '--list') {
      setAction({ kind: 'list' });
    } else if (arg === '--help' || arg === '-h') {
      help = true;
    } else if (arg === '--verify') {
      const next = argv[i + 1];
      if (!next || next.startsWith('--')) {
        errors.push('--verify 需要一个 manifest.json 或备份批次目录路径');
      } else {
        setAction({ kind: 'verify', target: next });
        i += 1;
      }
    } else if (arg === '--drill') {
      const next = argv[i + 1];
      let target: string | null = null;
      if (next && !next.startsWith('--')) {
        target = next;
        i += 1;
      }
      setAction({ kind: 'drill', target });
    } else {
      errors.push(`未知参数：${arg}`);
    }
  }
  if (help) return { action: { kind: 'help' }, json, errors: [] };
  return { action, json, errors };
}

async function main(): Promise<number> {
  const { action, json, errors } = parseArgs(process.argv.slice(2));
  if (errors.length > 0) {
    for (const e of errors) console.error(`参数错误：${e}`);
    console.error('');
    console.error(USAGE);
    return 2;
  }
  if (!action) {
    console.error('参数错误：缺少动作参数（--run / --verify / --drill / --list）');
    console.error('');
    console.error(USAGE);
    return 2;
  }
  if (action.kind === 'help') {
    console.log(USAGE);
    return 0;
  }

  try {
    switch (action.kind) {
      case 'run': {
        const res = runBackup();
        if (json) {
          console.log(JSON.stringify(res, null, 2));
        } else {
          console.log(`备份完成：${res.backupPath}`);
          console.log(`  manifest：${res.manifestPath}`);
          console.log(
            `  数据库：${res.manifest.db.file}（${res.manifest.db.size} 字节，sha256 ${res.manifest.db.sha256}）`,
          );
          console.log(
            `  uploads：${res.manifest.uploads.file_count} 个文件，${res.manifest.uploads.total_bytes} 字节` +
              (res.manifest.uploads.skipped.length > 0
                ? `（跳过 ${res.manifest.uploads.skipped.length} 个非常规/链接条目）`
                : ''),
          );
          console.log(
            `  保留策略：保留最近 ${resolveBackupConfig({ backupDir: res.backupDir }).keep} 份；本次清理 ${res.pruned.length} 份` +
              (res.pruned.length > 0 ? `（${res.pruned.join('、')}）` : ''),
          );
        }
        if (res.prune_error) {
          console.error(`[backup] 备份已生成，但清理旧备份失败：${res.prune_error}`);
          return 1;
        }
        return 0;
      }
      case 'verify': {
        const res = verifyBackup(action.target);
        if (json) console.log(JSON.stringify(res, null, 2));
        if (!res.ok) {
          if (!json) console.error(`校验失败：${res.manifest_path}`);
          for (const e of res.errors) console.error(`  - ${e}`);
          return 1;
        }
        if (!json) console.log(`校验通过：${res.manifest_path}（db 与 uploads 的大小/sha256 与 manifest 一致）`);
        return 0;
      }
      case 'drill': {
        const res = restoreDrill(action.target);
        // 恢复演练报告始终输出 JSON
        console.log(JSON.stringify(res, null, 2));
        if (!res.ok) {
          for (const e of res.errors) console.error(`演练失败：${e}`);
          return 1;
        }
        return 0;
      }
      case 'list': {
        const res = listBackups();
        if (json) {
          console.log(JSON.stringify(res, null, 2));
        } else if (res.length === 0) {
          console.log(`备份目录不存在或尚无新格式备份：${resolveBackupConfig().backupDir}`);
        } else {
          console.log(`备份目录：${resolveBackupConfig().backupDir}`);
          for (const it of res) {
            console.log(
              `${it.batch}  db=${it.db_file ?? '?'}（${it.db_size ?? '?'} 字节）  uploads=${it.uploads_file_count ?? '?'} 个/${it.uploads_total_bytes ?? '?'} 字节  created=${it.created_at ?? '?'}` +
                (it.valid_manifest ? '' : `  [manifest 无效：${it.error ?? '未知原因'}]`),
            );
          }
        }
        return 0;
      }
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (json) console.log(JSON.stringify({ ok: false, error: msg }, null, 2));
    console.error(`[backup] 失败：${msg}`);
    return 1;
  }
}

process.exitCode = await main();
