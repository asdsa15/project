/**
 * 定时任务：每日自动备份（§13.1 V5：显式 Asia/Shanghai 03:00）。
 *
 * 方案 4.2 规范 6 要求"数据可恢复"，仅靠手动跑 backup 命令不够——
 * 一旦忘记执行，出事时就没有可用快照。这里用 node-cron 每日定时快照，
 * 失败只记日志不退出，避免备份问题拖垮主服务。
 *
 * 时区：显式指定 `Asia/Shanghai`（不依赖宿主机 TZ / 容器时区），与状态接口
 * `GET /api/admin/backup` 和 `nextScheduledBackup()` 的计算口径一致：每日 03:00（UTC+8）。
 * 每次运行（成功或失败）由 runBackup 写入状态文件，供诊断接口与独立探针读取。
 */
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { BACKUP_CRON, BACKUP_TIMEZONE, nextScheduledBackup, runBackup } from '../lib/backup.js';

type Logger = { info: (msg: string) => void; error: (err: unknown, msg?: string) => void };

let task: ScheduledTask | null = null;

export function startBackupSchedule(log: Logger): void {
  // 每天 03:00（Asia/Shanghai）备份一次：家庭使用下这个时间几乎不会有写入
  task = cron.schedule(
    BACKUP_CRON,
    () => {
      try {
        // 批次 0.9：新的备份 runner（DB 快照 + uploads 目录 + manifest.json；保留份数按有效配置，默认 7 份）
        const result = runBackup();
        log.info(
          `[backup] 定时备份完成（${BACKUP_TIMEZONE}）：${result.manifestPath}（db ${result.manifest.db.size} 字节；uploads ${result.manifest.uploads.file_count} 个文件 / ${result.manifest.uploads.total_bytes} 字节；清理 ${result.pruned.length} 份旧备份）`,
        );
        if (result.prune_error) log.error(result.prune_error, '[backup] 备份已生成但清理旧备份失败');
      } catch (err) {
        log.error(err, '[backup] 定时备份失败');
      }
    },
    { timezone: BACKUP_TIMEZONE },
  );

  const next = nextScheduledBackup();
  log.info(`[backup] 已启用每日 03:00（${BACKUP_TIMEZONE}）自动备份；下次计划：${next.next_run_local}（UTC ${next.next_run_at}）`);
}

export function stopBackupSchedule(): void {
  task?.stop();
  task = null;
}
