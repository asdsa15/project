import { buildApp, bootstrapAdmin } from './app.js';
import { closeDb, getDb } from './db/index.js';
import { env } from './config.js';
import { startBackupSchedule, stopBackupSchedule } from './jobs/backup-schedule.js';
import { startBriefingSchedule, stopBriefingSchedule } from './jobs/briefing-schedule.js';
import { startRulesSchedule, stopRulesSchedule } from './jobs/rules-schedule.js';
import { startRecurringSchedule, stopRecurringSchedule } from './jobs/recurring-schedule.js';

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
  } catch (err) {
    app.log.error(err);
    process.exit(1);
  }
}

void main();
