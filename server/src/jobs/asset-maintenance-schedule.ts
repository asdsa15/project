/**
 * LifeOS v2.0 · 资产维护到期扫描定时任务（server-v20）
 *
 * 每日 08:15（Asia/Shanghai）调用 `runAssetMaintenanceDue(getDb())`：
 * 对 7 天内到期或已过期的未软删维护计划，幂等创建家庭交接提醒（task_handoffs，source_type='asset_maintenance'），
 * 并发布既有 `task_handoff` SSE 事件（只发给 owner + assignee）。
 *
 * 接入点（由 lead 在 server/src/index.ts 添加，见 docs/v18/patch-requests/server-v20.md）：
 *   import { startAssetMaintenanceSchedule, stopAssetMaintenanceSchedule } from './jobs/asset-maintenance-schedule.js';
 *   // 启动段（与 startRulesSchedule(log) 等并列）：
 *   startAssetMaintenanceSchedule(log);
 *   // 关闭段（与 stopRulesSchedule() 等并列）：
 *   stopAssetMaintenanceSchedule();
 *
 * 幂等：重复 start 不会重复建 cron；每次扫描由 automation_runs.event_key 去重。
 */
import cron, { type ScheduledTask } from 'node-cron';
import { getDb } from '../db/index.js';
import { runAssetMaintenanceDue } from '../modules/v20/asset-maintenance.js';

export type ScheduleLogger = {
  info: (...args: unknown[]) => void;
  error: (...args: unknown[]) => void;
};

/** 每日 08:15（Asia/Shanghai）。 */
export const ASSET_MAINTENANCE_CRON = '15 8 * * *';
export const ASSET_MAINTENANCE_CRON_TZ = 'Asia/Shanghai';

let task: ScheduledTask | null = null;

/** 单次扫描入口（cron 与 /api/... 测试/运维可复用）；异常由调用方记录。 */
export function runAssetMaintenanceScan(): ReturnType<typeof runAssetMaintenanceDue> {
  return runAssetMaintenanceDue(getDb());
}

export function isAssetMaintenanceScheduleRunning(): boolean {
  return task !== null;
}

export function startAssetMaintenanceSchedule(log: ScheduleLogger): void {
  if (task) return;
  task = cron.schedule(
    ASSET_MAINTENANCE_CRON,
    () => {
      try {
        const res = runAssetMaintenanceScan();
        if (res.created > 0 || res.failed > 0) {
          log.info(
            `[asset-maintenance] 扫描完成 date=${res.date} checked=${res.checked} due=${res.due} created=${res.created} skipped=${res.skipped} failed=${res.failed}`,
          );
        }
      } catch (err) {
        log.error('[asset-maintenance] 扫描失败', err);
      }
    },
    { timezone: ASSET_MAINTENANCE_CRON_TZ },
  );
  log.info(`[asset-maintenance] 已启用每日 08:15（${ASSET_MAINTENANCE_CRON_TZ}）资产维护到期扫描`);
}

export function stopAssetMaintenanceSchedule(): void {
  if (!task) return;
  task.stop();
  task = null;
}
