/**
 * 定时任务：每日 07:00（东八区）自动生成每日资讯简报（方案 4.2 规范 4）。
 * 失败只记日志与共享告警，不拖垮主服务。
 */
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { env } from '../config.js';
import { getDb } from '../db/index.js';
import { generateDailyBriefing } from '../lib/briefing.js';
import { resolveOilRegion } from '../lib/region.js';

type Logger = { info: (msg: string) => void; error: (err: unknown, msg?: string) => void };

let task: ScheduledTask | null = null;

type ScheduledMember = { id: string; name: string; role: string };

/**
 * 为每个在职成员各生成一份自己的简报（daily_briefings 按 owner_id 隔离）。
 * 地区取成员设置里的 weather_city/weather_province/weather_district（省份缺失时由城市离线推导），
 * 关注主题取 member_settings.interest_tags_json（客户端同步的自定义简报主题）。
 * 每个成员独立 try/catch：单个成员抓取/模型失败不影响其他成员生成。
 */
async function runScheduledBriefings(log: Logger): Promise<void> {
  const db = getDb();
  const members = db
    .prepare(
      `SELECT id, name, role FROM members
        WHERE deleted_at IS NULL AND is_active = 1
        ORDER BY CASE role WHEN 'admin' THEN 0 ELSE 1 END, created_at ASC`,
    )
    .all() as ScheduledMember[];

  if (members.length === 0) {
    log.info('[briefing] 定时简报跳过：没有在职成员');
    return;
  }

  const settingsStmt = db.prepare(
    `SELECT weather_city, weather_province, weather_district, interest_tags_json FROM member_settings WHERE owner_id = ? AND deleted_at IS NULL`,
  );

  for (const member of members) {
    try {
      const settings = settingsStmt.get(member.id) as
        | {
            weather_city: string | null;
            weather_province: string | null;
            weather_district: string | null;
            interest_tags_json: string | null;
          }
        | undefined;
      const city = settings?.weather_city?.trim() || undefined;
      const district = settings?.weather_district?.trim() || undefined;
      const province = settings?.weather_province?.trim() || resolveOilRegion({ city, district })?.province || undefined;

      let customTopics: string[] | undefined;
      if (settings?.interest_tags_json) {
        try {
          const parsed = JSON.parse(settings.interest_tags_json) as unknown;
          if (Array.isArray(parsed)) {
            const topics = parsed
              .filter((t): t is string => typeof t === 'string')
              .map((t) => t.trim())
              .filter(Boolean)
              .slice(0, 12);
            if (topics.length > 0) customTopics = topics;
          }
        } catch {
          // 损坏的成员主题配置忽略，按无自定义主题生成
        }
      }

      const res = await generateDailyBriefing({
        ownerId: member.id,
        city,
        province,
        district,
        customTopics,
        force: false,
        log,
      });
      log.info(
        `[briefing] 定时简报完成 owner=${member.id}(${member.name}) date=${res.row.brief_date} status=${res.row.status} llm=${res.llmUsed} skipped=${res.skipped} topics=${customTopics?.length ?? 0}`,
      );
    } catch (err) {
      log.error(err, `[briefing] 定时简报执行异常 owner=${member.id}(${member.name})（不影响其他成员）`);
    }
  }
}

export function startBriefingSchedule(log: Logger): void {
  task = cron.schedule(
    env.BRIEFING_CRON,
    () => {
      void (async () => {
        try {
          await runScheduledBriefings(log);
        } catch (err) {
          log.error(err, '[briefing] 定时简报执行异常');
        }
      })();
    },
    { timezone: 'Asia/Shanghai' },
  );

  log.info(`[briefing] 已启用每日定时简报（cron="${env.BRIEFING_CRON}", TZ=Asia/Shanghai）`);
}

export function stopBriefingSchedule(): void {
  task?.stop();
  task = null;
}
