/**
 * 定时任务：每日 00:10（东八区）为当天应触发的周期账规则生成交易（幂等，重启/手动补跑不重复）。
 */
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { getDb } from '../db/index.js';
import { runRecurringGeneration } from '../lib/recurring.js';

type Logger = { info: (msg: string) => void; error: (err: unknown, msg?: string) => void };

let task: ScheduledTask | null = null;

export function startRecurringSchedule(log?: Logger): void {
  if (task) return;
  task = cron.schedule(
    '10 0 * * *',
    () => {
      try {
        const res = runRecurringGeneration(getDb());
        log?.info(`[recurring] 周期账生成完成 created=${res.created} skipped=${res.skipped}`);
      } catch (err) {
        if (log) log.error(err, '[recurring] 周期账生成失败');
        else console.error('[recurring] 周期账生成失败', err);
      }
    },
    { timezone: 'Asia/Shanghai' },
  );
  log?.info('[recurring] 已启用每日 00:10 周期账生成任务');
}

export function stopRecurringSchedule(): void {
  if (!task) return;
  task.stop();
  task = null;
}
