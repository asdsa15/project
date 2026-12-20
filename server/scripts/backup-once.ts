/**
 * 手动触发一次备份，供 cron / 运维脚本调用。
 * 用法：npm run db:backup
 */
import { env } from '../src/config.js';
import { backupDb } from '../src/db/backup.js';
import { getDb } from '../src/db/index.js';

getDb();
const file = backupDb(env.BACKUP_DIR);
console.log(`备份完成：${file}`);
