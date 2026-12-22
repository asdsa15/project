import { buildApp, bootstrapAdmin } from './app.js';
import { closeDb, getDb } from './db/index.js';
import { env } from './config.js';
import { startBackupSchedule, stopBackupSchedule } from './jobs/backup-schedule.js';
import { startBriefingSchedule, stopBriefingSchedule } from './jobs/briefing-schedule.js';
import { startRulesSchedule, stopRulesSchedule } from './jobs/rules-schedule.js';
import { startRecurringSchedule, stopRecurringSchedule } from './jobs/recurring-schedule.js';
import { startPersonalBriefingSchedule, stopPersonalBriefingSchedule } from './lib/briefing.js';
import { startAssetMaintenanceSchedule, stopAssetMaintenanceSchedule } from './jobs/asset-maintenance-schedule.js';

async function main(): Promise<void> {
  getDb(); // 建库 + 执行 schema
  bootstrapAdmin();

  const app = await buildApp();

  const shutdown = async (signal: string): Promise<void> => {
    app.log.info(`收到 ${signal}，正在关闭…`);
    stopBackupSchedule();
    stopBriefingSchedule();
    stopRulesSchedule();
    stopRecurringSchedule();
    stopPersonalBriefingSchedule(); // v1.8 按成员 briefing_time 的 personal_digest 预生成
    stopAssetMaintenanceSchedule(); // v2.0 资产维护到期扫描
    await app.close();
    closeDb();
    process.exit(0);
  };
  process.on('SIGINT', () => void shutdown('SIGINT'));
  process.on('SIGTERM', () => void shutdown('SIGTERM'));

  try {
    await app.listen({ port: env.PORT, host: env.HOST });
    app.log.info(`LifeOS API 已启动：http://${env.HOST}:${env.PORT}`);
    app.log.info(`健康检查：http://127.0.0.1:${env.PORT}/healthz`);
    startBackupSchedule(app.log);
    startBriefingSchedule(app.log);
    startRulesSchedule(app.log);
    startRecurringSchedule(app.log);
    startPersonalBriefingSchedule(app.log); // v1.8 融合型晨间行动简报：按成员 briefing_time 静默预生成
    startAssetMaintenanceSchedule(app.log); // v2.0 资产维护到期扫描（每日 08:15 Asia/Shanghai）
  } catch (err) {
    app.log.error(err);
    process.exit(1);
  }
}

void main();
