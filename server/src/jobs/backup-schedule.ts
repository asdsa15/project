/**
 * 定时任务：每日自动备份。
 *
 * 方案 4.2 规范 6 要求"数据可恢复"，仅靠手动跑 backup 命令不够——
 * 一旦忘记执行，出事时就没有可用快照。这里用 node-cron 每日定时快照，
 * 失败只记日志不退出，避免备份问题拖垮主服务。
 */
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { backupDb } from '../db/backup.js';

type Logger = { info: (msg: string) => void; error: (err: unknown, msg?: string) => void };

let task: ScheduledTask | null = null;

export function startBackupSchedule(log: Logger): void {
  // 每天 03:00 备份一次：家庭使用下这个时间几乎不会有写入
  task = cron.schedule('0 3 * * *', () => {
    try {
      const file = backupDb();
      log.info(`[backup] 定时备份完成：${file}`);
    } catch (err) {
      log.error(err, '[backup] 定时备份失败');
    }
  });

  log.info('[backup] 已启用每日 03:00 自动备份');
}

export function stopBackupSchedule(): void {
  task?.stop();
  task = null;
}
