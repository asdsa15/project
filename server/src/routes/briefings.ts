/**
 * 每日简报专用路由（v4：按成员隔离）：
 *  - GET  /api/briefings/today     只返回当前请求成员自己的最新简报；
 *                                   该成员没有任何自己的记录时才回退到 owner_id IS NULL 的历史共享行或空
 *  - POST /api/briefings/generate  为当前成员生成/刷新自己的简报（所有已认证家庭成员可用）
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import {
  findBriefingForToday,
  generateDailyBriefing,
  todayCnDate,
  type BriefingRow,
  type TopicFocusGroup,
} from '../lib/briefing.js';
import { HttpError } from '../lib/sync.js';
import { getDb } from '../db/index.js';
import { resolveOilRegion } from '../lib/region.js';

function safeJsonParse(raw: string | null): unknown {
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return raw;
  }
}

/**
 * 客户端 briefing 对象（today 与 generate 共用）：
 *  - oil_price: { summary, is_rising, region, price_type, effective_at, source, unit:'元/升',
 *                 items:[{label:'92号汽油'|'95号汽油'|'98号汽油'|'0号柴油', price:number|null}],
 *                 next_adjust, prices, status:'forecast'|'announced'|'effective'|null,
 *                 effective_at_iso, published_at, batch }（另可能带 _errors 调试字段）
 *  - weather_meta: { source, fetched_at, valid_at, timezone, lat, lon, location_source,
 *                    district_fallback, degraded, data_kind:'forecast'|'observation', current_kind, feels_like_kind }
 *  - news_summary: 综合热点数组 [{title,summary,tag,url}]（已按规范 URL/事件去重，同一事件只留一条）
 *  - topic_focus: 「我的关注」[{topic, items:[{title,url,source,snippet?,published_at?,repost_count?}],
 *                 status:'ok'|'empty'|'error', fetched_at, last_success_at, count, error?, stale?}]（无自定义主题时为 []）
 *  - region_used: 生成本简报时实际使用的地区快照 {city, province, district}（缺省为 ''）；
 *                 客户端据此判断本地所选地区是否与服务端简报一致、是否需要刷新
 */
export function formatBriefing(row: BriefingRow) {
  const parsedTopicFocus = safeJsonParse(row.topic_focus_json);
  const topicFocus: TopicFocusGroup[] = Array.isArray(parsedTopicFocus) ? (parsedTopicFocus as TopicFocusGroup[]) : [];
  return {
    id: row.id,
    owner_id: row.owner_id,
    brief_date: row.brief_date,
    city: row.city,
    province: row.province,
    district: row.district,
    region_used: {
      city: row.city ?? '',
      province: row.province ?? '',
      district: row.district ?? '',
    },
    status: row.status,
    weather_tip: row.weather_tip,
    // 若库里已有 weather_meta_json 列（srv-sync 迁移）则返回；否则为 null（generate 响应仍带 weather_meta）
    weather_meta: (() => {
      const raw = (row as BriefingRow & { weather_meta_json?: string | null }).weather_meta_json;
      return raw ? safeJsonParse(raw) : null;
    })(),
    oil_price: safeJsonParse(row.oil_price_json),
    news_summary: safeJsonParse(row.news_summary_json),
    topic_focus: topicFocus,
    ai_deals: safeJsonParse(row.ai_deals_json),
    // v1.8 融合型晨间行动简报：当日安排/待核对/固定扣款/临期物品/一句可执行建议；历史行无数据时为 null
    personal_digest: row.personal_digest ?? null,
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

export async function registerBriefingRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/briefings/today', async (req) => {
    const today = todayCnDate();
    const { row, isOwn } = findBriefingForToday(today, req.member.id);
    if (!row) {
      return { today, is_today: false, is_shared: false, briefing: null };
    }
    return {
      today,
      is_today: row.brief_date === today,
      // true 表示该成员尚无自己的简报，返回的是老库迁移保留的历史共享行（owner_id IS NULL）
      is_shared: !isOwn,
      briefing: formatBriefing(row),
    };
  });

  app.post('/api/briefings/generate', async (req) => {
    // 所有已认证家庭成员均可按需为自己的简报拉取/刷新与切换地区
    const body = z
      .object({
        date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
        // 1.4.8：空字符串 / 空白等同于「未传」。旧版客户端在定位只拿到坐标（逆地理失败）时
        // 会发出 city:''、province:''，此前被 min(1) 整单拒绝成 400。下方统一 trim 后
        // 回退到成员设置的 weather_*，省份仍缺再由 city/district 离线推导。
        city: z.string().max(32).nullish(),
        province: z.string().max(32).nullish(),
        district: z.string().max(32).nullish(),
        include_ai_deals: z.boolean().optional(),
        custom_topics: z.array(z.string().min(1).max(32)).max(12).optional(),
        custom_urls: z.array(z.string().min(8).max(300)).max(6).optional(),
        news_count: z.coerce.number().int().min(6).max(25).optional(),
        force: z.boolean().optional(),
      })
      .optional()
      .safeParse(req.body);

    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.message);
    }

    // 地区来源：请求体显式传入优先；其次成员设置里的 weather_city/weather_province/weather_district；
    // 省份仍缺时由 city/district 离线推导（如 成都→四川、简阳→四川）。请求体带了不同的 city 时不沿用旧设置的省/区县。
    const bodyCity = body.data?.city?.trim() || '';
    const bodyProvince = body.data?.province?.trim() || '';
    const bodyDistrict = body.data?.district?.trim() || '';
    let setting: { weather_city?: string | null; weather_province?: string | null; weather_district?: string | null } | undefined;
    try {
      setting = getDb()
        .prepare(`SELECT weather_city, weather_province, weather_district FROM member_settings WHERE owner_id = ? AND deleted_at IS NULL`)
        .get(req.member.id) as typeof setting;
    } catch {
      setting = undefined;
    }
    const settingCity = setting?.weather_city?.trim() || '';
    const sameCity = !bodyCity || !settingCity || bodyCity === settingCity;
    const city = bodyCity || settingCity || undefined;
    const district = bodyDistrict || (sameCity ? setting?.weather_district?.trim() || '' : '') || undefined;
    let province = bodyProvince || (sameCity ? setting?.weather_province?.trim() || '' : '') || '';
    if (!province) {
      province = resolveOilRegion({ city, district })?.province ?? '';
    }

    const result = await generateDailyBriefing({
      ownerId: req.member.id,
      date: body.data?.date,
      city,
      province: province || undefined,
      district,
      includeAiDeals: body.data?.include_ai_deals,
      customTopics: body.data?.custom_topics,
      customUrls: body.data?.custom_urls,
      newsCount: body.data?.news_count,
      force: body.data?.force ?? true,
      log: req.log,
    });

    return {
      skipped: result.skipped,
      llm_used: result.llmUsed,
      model: result.model ?? null,
      usage: result.usage ?? null,
      auto_oil_todo_created: result.autoOilTodoCreated,
      errors: result.errors,
      weather_meta: result.weatherMeta ?? null,
      personal_digest: result.personalDigest ?? result.row.personal_digest ?? null,
      briefing: formatBriefing(result.row),
    };
  });
}
