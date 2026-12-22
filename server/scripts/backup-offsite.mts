/**
 * LifeOS 异地加密副本 CLI（v1.6 §13.1「异地副本」）：基于 restic 的推送 / 校验 / 恢复演练 / 告警试发。
 *
 * 用法（在 server/ 目录下执行）：
 *   npx tsx scripts/backup-offsite.mts --push [--dry-run] [--json]
 *   npx tsx scripts/backup-offsite.mts --check [--json]
 *   npx tsx scripts/backup-offsite.mts --drill [--json]
 *   npx tsx scripts/backup-offsite.mts --test-alert [--json]
 *   npx tsx scripts/backup-offsite.mts --help
 *
 * 环境变量（详见 src/lib/offsite.ts 顶部注释）：
 *   RESTIC_REPOSITORY / RESTIC_PASSWORD_FILE（凭据只走 env，不打印）
 *   LIFEOS_OFFSITE_KEEP_DAILY=7 / _WEEKLY=4 / _MONTHLY=12
 *   LIFEOS_OFFSITE_STATE_FILE（默认 <DB 目录>/.lifeos-offsite-state.json，供监控探针读取）
 *   LIFEOS_BACKUP_DIR / LIFEOS_DB_PATH / LIFEOS_UPLOADS_DIR（取最新已校验批次）
 * 告警试发复用监控配置：ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS / NTFY_TOPIC / ALERT_EMAIL_TO。
 *
 * 退出码：0 成功；1 失败；2 参数错误；3 未就绪（缺少 restic 或 RESTIC_REPOSITORY / RESTIC_PASSWORD_FILE，
 *         明确 skipped，不伪装成功）。--dry-run 仅输出计划（含 restic/仓库是否就绪），不调用 restic、不写状态。
 * 边界：本脚本不部署云端仓库/定时器；仓库与网络连通性需在目标环境验证。
 */
import { config as loadEnv } from 'dotenv';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  parseOffsiteCliArgs,
  planOffsite,
  resolveOffsiteConfig,
  runOffsiteCheck,
  runOffsiteDrill,
  runOffsitePush,
  runOffsiteTestAlert,
} from '../src/lib/offsite.js';

const HERE = dirname(fileURLToPath(import.meta.url));
loadEnv({ path: resolve(HERE, '..', '.env') });

const USAGE = `LifeOS 异地加密副本（restic）

用法:
  npx tsx scripts/backup-offsite.mts --push [--dry-run] [--json]
  npx tsx scripts/backup-offsite.mts --check [--json]
  npx tsx scripts/backup-offsite.mts --drill [--json]
  npx tsx scripts/backup-offsite.mts --test-alert [--json]
  npx tsx scripts/backup-offsite.mts --help

动作:
  --push          把最新已校验批次（DB+uploads+manifest）、配置模板、构建清单推送到 restic 仓库并执行保留策略
  --check         校验仓库连通性、列出快照并运行 restic check --read-data-subset
  --drill         恢复最新快照到隔离临时目录，做 verifyBackup + restoreDrill（完整性/关键表/附件数量），报告耗时与丢失窗口
  --test-alert    通过已配置的告警通道试发一条测试通知（每月演练）
  --dry-run       （仅 --push）只输出计划，不调用 restic、不写状态文件
  --json          以 JSON 输出结果

环境变量:
  RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE          必填，凭据不会打印到日志
  LIFEOS_OFFSITE_RESTIC                            restic 可执行文件（默认 restic）
  LIFEOS_OFFSITE_KEEP_DAILY / _WEEKLY / _MONTHLY   保留策略（默认 7 / 4 / 12）
  LIFEOS_OFFSITE_STATE_FILE                        状态文件（监控探针读取；默认 <DB 目录>/.lifeos-offsite-state.json）
  LIFEOS_BACKUP_DIR / LIFEOS_DB_PATH / LIFEOS_UPLOADS_DIR  本机备份与数据位置
  ALERT_WEBHOOK_URL / MONITOR_WEBHOOKS / NTFY_TOPIC / ALERT_EMAIL_TO  告警通道（--test-alert）

退出码: 0 成功；1 失败；2 参数错误；3 未就绪（缺少 restic 或仓库/密码配置，skipped）。`;

async function main(): Promise<number> {
  const { action, json, dryRun, errors } = parseOffsiteCliArgs(process.argv.slice(2));
  if (errors.length > 0) {
    for (const e of errors) console.error(`参数错误：${e}`);
    console.error('');
    console.error(USAGE);
    return 2;
  }
  if (!action || action === 'help') {
    console.log(USAGE);
    return action === 'help' ? 0 : 2;
  }
  if (dryRun && action !== 'push') {
    console.error('参数错误：--dry-run 仅支持 --push');
    return 2;
  }
  try {
    switch (action) {
      case 'push': {
        const cfg = resolveOffsiteConfig();
        if (dryRun) {
          const plan = planOffsite(cfg, { dryRun: true });
          const out = {
            ok: plan.ok,
            dry_run: true,
            status: plan.ok ? (plan.configured.ready ? 'planned' : 'planned_not_ready') : 'error',
            would_execute: plan.ok && plan.configured.ready,
            latest_backup: plan.latest_backup,
            files: plan.files,
            total_bytes: plan.total_bytes,
            retention: plan.retention,
            restic: plan.restic,
            configured: plan.configured,
            warnings: plan.warnings,
            errors: plan.errors,
          };
          if (json) console.log(JSON.stringify(out, null, 2));
          else {
            console.log(`[offsite] dry-run：${plan.ok ? '计划已生成' : '计划不可用'}`);
            console.log(`  最新已校验批次：${plan.latest_backup ? `${plan.latest_backup.batch}（${plan.latest_backup.db_file}，uploads ${plan.latest_backup.uploads_files} 个）` : '（无）'}`);
            console.log(`  将推送文件：${plan.files.length} 个，共 ${plan.total_bytes} 字节`);
            console.log(`  保留策略：日 ${plan.retention.daily} / 周 ${plan.retention.weekly} / 月 ${plan.retention.monthly}`);
            console.log(`  restic：${plan.restic.available ? `可用（${plan.restic.version ?? 'unknown'}）` : '不可用'}`);
            console.log(`  仓库/密码：${plan.configured.repository ? '仓库已配置' : '仓库未配置'} / ${plan.configured.password_file ? '密码文件存在' : '密码文件缺失'}`);
            for (const w of plan.warnings) console.log(`  警告：${w}`);
            for (const e of plan.errors) console.error(`  错误：${e}`);
            if (plan.ok && !plan.configured.ready) console.log('  注意：当前未就绪，真正执行 --push 会以 skipped（退出码 3）结束。');
          }
          return plan.ok ? 0 : 1;
        }
        const res = await runOffsitePush(cfg);
        if (json) console.log(JSON.stringify(res, null, 2));
        else {
          if (res.status === 'skipped') {
            console.error(`[offsite] 跳过：${res.reason ?? '未就绪'}`);
          } else if (res.ok) {
            console.log(`[offsite] 推送完成：${res.plan?.latest_backup?.batch ?? '?'}（快照 ${res.snapshot_id ?? '未知'}；保留策略日/周/月 ${cfg.keep_daily}/${cfg.keep_weekly}/${cfg.keep_monthly} 已执行；耗时 ${res.duration_ms}ms）`);
            for (const w of res.warnings) console.log(`  警告：${w}`);
          } else {
            for (const e of res.errors) console.error(`[offsite] 失败：${e}`);
          }
        }
        return res.status === 'skipped' ? 3 : res.ok ? 0 : 1;
      }
      case 'check': {
        const res = await runOffsiteCheck(resolveOffsiteConfig());
        if (json) console.log(JSON.stringify(res, null, 2));
        else if (res.ok) {
          console.log(`[offsite] 校验通过：快照 ${res.snapshots ?? 0} 份，最新 ${res.latest_snapshot?.short_id ?? res.latest_snapshot?.id ?? '?'}（${res.latest_snapshot?.time ?? '?'}），读取校验子集 ${res.check_subset}`);
        } else if (res.status === 'skipped') console.error(`[offsite] 跳过：${res.reason ?? '未就绪'}`);
        else for (const e of res.errors) console.error(`[offsite] 校验失败：${e}`);
        return res.status === 'skipped' ? 3 : res.ok ? 0 : 1;
      }
      case 'drill': {
        const res = await runOffsiteDrill(resolveOffsiteConfig());
        if (json) console.log(JSON.stringify(res, null, 2));
        else if (res.ok) {
          console.log(`[offsite] 恢复演练通过：批次 ${res.backup?.batch ?? '?'}；恢复耗时 ${res.restore_seconds?.toFixed(2) ?? '?'}s；丢失窗口 ${res.missing_window_hours ?? '?'} 小时；临时目录已清理=${res.temp_dir_cleaned}`);
        } else if (res.status === 'skipped') console.error(`[offsite] 跳过：${res.reason ?? '未就绪'}`);
        else for (const e of res.errors) console.error(`[offsite] 演练失败：${e}`);
        return res.status === 'skipped' ? 3 : res.ok ? 0 : 1;
      }
      case 'test-alert': {
        const res = await runOffsiteTestAlert();
        if (json) console.log(JSON.stringify(res, null, 2));
        else if (res.ok) console.log(`[offsite] 测试告警已发送：${res.results.filter((r) => r.ok).map((r) => `${r.channel}:${r.target}`).join('、')}`);
        else for (const e of res.errors) console.error(`[offsite] 测试告警失败：${e}`);
        return res.ok ? 0 : 1;
      }
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    if (json) console.log(JSON.stringify({ ok: false, status: 'error', error: msg }, null, 2));
    console.error(`[offsite] 失败：${msg}`);
    return 1;
  }
}

process.exitCode = await main();
