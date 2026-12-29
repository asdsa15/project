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
  /** v1.6 模型抽象层：profile 列表（逗号分隔，如 main,cheap）；细项 LLM_PROFILE_<id>_* 由 lib/llm/registry 动态读取 process.env */
  LLM_PROFILES: z.string().optional(),
  /** feature → profile 初始映射（如 chat:main,report:cheap）；可在管理接口热更并落库 */
  FEATURE_MODEL_MAP: z.string().optional(),
  /** 影子/灰度初始值：LLM_SHADOW_MAP=chat:candidate；LLM_GRAY_MAP=chat:candidate:10 */
  LLM_SHADOW_MAP: z.string().optional(),
  LLM_GRAY_MAP: z.string().optional(),
  /** 全局降级顺序（逗号分隔 profile id）；路由自身之后依次尝试 */
  LLM_FALLBACK_ORDER: z.string().optional(),
  /** 写入每次调用审计的默认提示词版本 / 按 feature 的版本映射（chat:chat-v2,report:report-v1） */
  LLM_PROMPT_VERSION: z.string().default('v1.6'),
  LLM_PROMPT_VERSIONS: z.string().optional(),
  /** 运行时路由状态是否落库（默认 1；0 = 仅内存，重启回到 env 初始值） */
  LLM_STATE_PERSIST: z.string().optional(),
  /** 共享事件推送（企业微信/飞书机器人） */
  SHARED_WEBHOOK_URL: z.string().optional(),
  LOG_LEVEL: z.enum(['fatal', 'error', 'warn', 'info', 'debug', 'trace']).default('info'),
  /** 单 Key 每分钟请求上限 */
  RATE_LIMIT_PER_MIN: z.coerce.number().int().positive().default(120),
  /** 备份输出目录：默认与 DB 同级的 backups/，容器里应指向持久卷（新工具优先 LIFEOS_BACKUP_DIR） */
  BACKUP_DIR: z.string().default('./data/backups'),
  /** 旧版数据库备份保留份数（旧默认 14；新工具用 LIFEOS_BACKUP_KEEP，默认 7；空串视为未设置） */
  BACKUP_KEEP: z.preprocess(
    (v) => (typeof v === 'string' && v.trim() === '' ? undefined : v),
    z.coerce.number().int().positive().default(14),
  ),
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
  /* ===== §10.2 S1/S3/S4/S2 搜索、正文提取、来源与集成（全部可选；未配置时保持旧行为） ===== */
  /** SearXNG 实例根地址（如 http://127.0.0.1:8888）；配置后搜索优先走 SearXNG，失败回退 Bing/360/百度 */
  SEARXNG_URL: z.string().optional(),
  /** SearXNG 可选 API Key（请求头 X-API-Key） */
  SEARXNG_API_KEY: z.string().optional(),
  /** SearXNG 单请求超时（毫秒） */
  SEARXNG_TIMEOUT_MS: z.coerce.number().int().positive().default(6000),
  /** 搜索域名策略：允许/拒绝域名列表（逗号分隔；deny 优先；支持后缀匹配如 example.com） */
  SEARCH_DOMAIN_ALLOW: z.string().optional(),
  SEARCH_DOMAIN_DENY: z.string().optional(),
  /** Jina Reader 正文提取：API Key 可选；URL 模板可含 {url}（默认 https://r.jina.ai/{url}） */
  JINA_READER_API_KEY: z.string().optional(),
  JINA_READER_URL: z.string().optional(),
  JINA_READER_TIMEOUT_MS: z.coerce.number().int().positive().default(8000),
  /** Firecrawl 正文提取（可选）：配置 Key 后启用；URL 默认 https://api.firecrawl.dev/v1/scrape */
  FIRECRAWL_API_KEY: z.string().optional(),
  FIRECRAWL_URL: z.string().optional(),
  FIRECRAWL_TIMEOUT_MS: z.coerce.number().int().positive().default(10000),
  /** Trafilatura / Crawl4AI 本地命令提取（可选，不配置则禁用；命令可含 {url} 占位符） */
  TRAFILATURA_CMD: z.string().optional(),
  CRAWL4AI_CMD: z.string().optional(),
  EXTRACT_TIMEOUT_MS: z.coerce.number().int().positive().default(10000),
  /** S2：独立 AI 资讯/额度 RSS 源（逗号分隔：url 或 name|url|trusted|region|category） */
  AI_NEWS_RSS_URLS: z.string().optional(),
  /** S2：AIHOT 等独立源地址（兼容别名；未配置时仅用 AI_NEWS_RSS_URLS） */
  AIHOT_RSS_URL: z.string().optional(),
  /** 来源注册表抓取单源超时（毫秒） */
  SOURCE_FETCH_TIMEOUT_MS: z.coerce.number().int().positive().default(8000),
  /** S3 集成（Env 驱动，可独立关闭）：Miniflux */
  MINIFLUX_URL: z.string().optional(),
  MINIFLUX_API_TOKEN: z.string().optional(),
  /** S3 集成：FreshRSS（Google Reader API 兼容） */
  FRESHRSS_URL: z.string().optional(),
  FRESHRSS_USER: z.string().optional(),
  FRESHRSS_PASSWORD: z.string().optional(),
  FRESHRSS_API_TOKEN: z.string().optional(),
  /** S3 集成：Folo（当前无公开稳定 API，仅保留配置占位，禁用路径） */
  FOLO_API_URL: z.string().optional(),
  FOLO_API_TOKEN: z.string().optional(),
  /** S4 垂类：可选授权来源（未配置则显示 manual_only / unverified，不编造接口） */
  FX_API_URL: z.string().optional(),
  FX_API_KEY: z.string().optional(),
  /** 阿里云市场快递查询 V2（杭州安那其科技）：配置 APPCODE 后优先走官方接口，未配置则回退旧网页抓取 */
  EXPRESS_API_APPCODE: z.string().optional(),
  EXPRESS_API_URL: z.string().default('https://jmexpresv2.market.alicloudapi.com/express/query-v2'),
  EXPRESS_API_TIMEOUT_MS: z.coerce.number().int().positive().default(8000),
  /** 路线 D · 音乐外部源：Navidrome / Subsonic API（推荐自建，稳定无失效） */
  MUSIC_SUBSONIC_URL: z.string().optional(),
  MUSIC_SUBSONIC_USER: z.string().optional(),
  MUSIC_SUBSONIC_PASS: z.string().optional(),
  /** 路线 D · 音乐外部源：自定义开源音乐 API 根地址（兼容 /search?keywords= 与 /url?id=） */
  MUSIC_API_URL: z.string().optional(),
  MUSIC_API_TOKEN: z.string().optional(),
  /** v2.5.3 · 酷狗音乐旁挂服务（KuGouMusicApi，如 http://kugou-api:3001；仅走内网） */
  KUGOU_API_URL: z.string().optional(),
  /** 路线 D · 阅读外部源：标准 OPDS 1.2 书库地址（Calibre-Web / Kavita / Komga） */
  READER_OPDS_URL: z.string().optional(),
  READER_OPDS_USER: z.string().optional(),
  READER_OPDS_PASS: z.string().optional(),
  /** 外部音源/书源请求超时（毫秒） */
  LEISURE_SOURCE_TIMEOUT_MS: z.coerce.number().int().positive().default(8000),
  /** 可选 ACRCloud 听歌识曲（三项均非空时启用） */
  ACR_CLOUD_HOST: z.string().optional(),
  ACR_CLOUD_ACCESS_KEY: z.string().optional(),
  ACR_CLOUD_ACCESS_SECRET: z.string().optional(),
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
