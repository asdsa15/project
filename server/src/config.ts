import { config as loadEnv } from 'dotenv';
import { z } from 'zod';

loadEnv();

const EnvSchema = z.object({
  PORT: z.coerce.number().int().positive().default(3000),
  HOST: z.string().default('0.0.0.0'),
  DB_PATH: z.string().default('./data/lifeos.db'),
  /** admin 首次启动用：明文 Key，仅在 members 表为空时用于创建本人账号 */
  LIFEOS_ADMIN_KEY: z.string().min(16).optional(),
  LIFEOS_ADMIN_NAME: z.string().default('我'),
  /** 大模型摘要（Phase 1 后段启用） */
  LLM_API_KEY: z.string().optional(),
  LLM_BASE_URL: z.string().optional(),
  LLM_MODEL: z.string().optional(),
  /** 共享事件推送（企业微信/飞书机器人） */
  SHARED_WEBHOOK_URL: z.string().optional(),
  LOG_LEVEL: z.enum(['fatal', 'error', 'warn', 'info', 'debug', 'trace']).default('info'),
  /** 单 Key 每分钟请求上限 */
  RATE_LIMIT_PER_MIN: z.coerce.number().int().positive().default(120),
  /** 备份输出目录：默认与 DB 同级的 backups/，容器里应指向持久卷 */
  BACKUP_DIR: z.string().default('./data/backups'),
  /** 备份保留份数（按时间滚动删除更旧的） */
  BACKUP_KEEP: z.coerce.number().int().positive().default(14),
  /** 天气查询城市（用于每日简报天气/洗车指数） */
  WEATHER_CITY: z.string().default('Beijing'),
  /** 每日简报定时任务 Cron（默认每天 07:00） */
  BRIEFING_CRON: z.string().default('0 7 * * *'),
  /** AI 助手滑动窗口时长（小时，默认 5 小时） */
  AI_WINDOW_HOURS: z.coerce.number().int().positive().default(5),
  /** AI 助手每人每窗口 token 配额上限（默认 5 小时 500 万 tokens） */
  AI_WINDOW_TOKEN_LIMIT: z.coerce.number().int().positive().default(5_000_000),
  /** AI function calling 工具模式：auto（默认，启用工具，不支持时自动回退）/ off（仅文本协议） */
  AI_TOOLS_MODE: z.enum(['auto', 'off']).default('auto'),
  /** 各配额组每窗口 token 限额（JSON，如 {"recognize":500000,"chat":3000000}；非法 JSON 由 quota.ts 吞掉并告警） */
  AI_FEATURE_TOKEN_LIMITS: z.string().optional(),
  /** 加密成员个人 LLM API Key 的主密钥材料（留空则自动生成并保存到 DB 同目录 .lifeos-secret.key） */
  LIFEOS_SECRET_KEY: z.string().optional(),
});

const parsed = EnvSchema.safeParse(process.env);
if (!parsed.success) {
  console.error('[config] 环境变量校验失败：');
  for (const issue of parsed.error.issues) {
    console.error(`  - ${issue.path.join('.')}: ${issue.message}`);
  }
  process.exit(1);
}

export const env = parsed.data;
export type Env = typeof env;
