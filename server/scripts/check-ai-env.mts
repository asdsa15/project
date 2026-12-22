/**
 * check-ai.mts 的临时环境 prelude：必须在任何会间接 import config/db 的模块之前求值。
 * 把 DB_PATH 指向系统临时目录下的独立 SQLite，确保 check-ai.mts 永不写入真实 server/data/lifeos.db。
 */
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const CHECK_AI_TMP_DIR = mkdtempSync(join(tmpdir(), 'lifeos-check-ai-'));
process.env['DB_PATH'] = join(CHECK_AI_TMP_DIR, 'ai-check.sqlite');
if (!process.env['LOG_LEVEL']) process.env['LOG_LEVEL'] = 'error';
// 避免任何模块意外使用真实数据目录的派生路径
delete process.env['LIFEOS_DB_PATH'];
