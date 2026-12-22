/**
 * LifeOS v2.0 · 家庭共同回忆 feed（server-v20）
 *
 *   GET /api/family/memories/feed?tz=Asia/Shanghai&now=<ISO时间戳|YYYY-MM-DD>
 *
 * 实时派生三块（不落任何快照表，每次请求按当前权限即时计算，撤回立即消失、绝不回流）：
 *   - on_this_day：往年今日（往年同月同日的行程 / 旅行回忆 / 家庭相册照片）
 *   - year_map：年度家庭地图（仅聚合家庭可见行程：family；按年份 → 城市到访次数/首末到访、行程数、回忆数、照片数）
 *   - same_city_then_now：同城今昔（同一城市在 ≥2 个不同年份有到访的行程对比）
 *
 * 权限口径（严格按 req.member.id）：
 *   - 行程：`deleted_at IS NULL AND (COALESCE(visibility,'') IN ('','family') OR owner_id = :me)`；
 *     self 行程仅 owner 自己可见（其他成员的所有三块都不会出现），改成 self 或软删后即时生效；
 *   - 旅行回忆：trip_memories 本身无 visibility，跟随父行程可见性（父行程软删 / 不可见 → 回忆不出现）；
 *   - 家庭相册 family_photos：全家共享表，软删即消失；
 *   - year_map 更严格：只统计 `visibility='family'`（含无 visibility 的历史行）的行程及其回忆，self 行程即使本人可见也不进年度家庭地图。
 *
 * 空数据返回空数组，不报错。tz 默认 Asia/Shanghai；now 可注入（测试用）。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../../db/index.js';
import { HttpError } from '../../lib/sync.js';
import { isValidTimeZone, queryString, resolveNow, ymdInTzOf, type Db } from './shared.js';

type Row = Record<string, unknown>;

type TripLite = {
  id: string;
  city: string;
  place: string;
  title: string;
  start: string;
  end: string;
  year: number;
  isFamily: boolean;
  photoUrls: string[];
};

export type OnThisDayItem = {
  year: number;
  date: string;
  kind: 'trip' | 'memory' | 'photo';
  trip_id: string | null;
  memory_id: string | null;
  photo_id: string | null;
  title: string;
  place: string | null;
  photo_urls: string[];
  content: string | null;
};

export type YearMapEntry = {
  year: number;
  cities: Array<{ city: string; count: number; first_visited: string; last_visited: string }>;
  trips_count: number;
  memories_count: number;
  photos_count: number;
};

export type SameCityEntry = {
  city: string;
  visits: Array<{ year: number; date: string; trip_id: string; title: string }>;
};

export type FamilyMemoriesFeed = {
  generated_at: string;
  tz: string;
  date: string;
  on_this_day: OnThisDayItem[];
  year_map: YearMapEntry[];
  same_city_then_now: SameCityEntry[];
};

function str(v: unknown): string {
  return typeof v === 'string' ? v.trim() : '';
}

function parsePhotoUrls(raw: unknown): string[] {
  if (typeof raw !== 'string' || raw.trim() === '') return [];
  try {
    const arr: unknown = JSON.parse(raw);
    if (!Array.isArray(arr)) return [];
    return arr.filter((u): u is string => typeof u === 'string' && u.trim() !== '').map((u) => u.trim());
  } catch {
    return [];
  }
}

function placeOf(city: unknown, province: unknown, country: unknown): string {
  const parts = [str(country), str(province), str(city)].filter((p) => p !== '');
  return parts.join(' · ');
}

const KIND_ORDER: Record<OnThisDayItem['kind'], number> = { trip: 0, memory: 1, photo: 2 };

/** 纯查询构建（供路由与测试直接调用）。 */
export function buildFamilyMemoriesFeed(db: Db, memberId: string, now: Date, todayYmd: string, tz: string): FamilyMemoriesFeed {
  const curYear = Number(todayYmd.slice(0, 4));
  const targetMd = todayYmd.slice(5); // MM-DD

  // ---- 可见行程（family 或本人 self；排除软删） ----
  const tripRows = db
    .prepare(
      `SELECT id, city_name, province, country, start_date, end_date, notes, photo_urls_json, owner_id, visibility
         FROM trips
        WHERE deleted_at IS NULL
          AND (COALESCE(visibility,'') IN ('','family') OR owner_id = ?)
        ORDER BY start_date ASC, id ASC`,
    )
    .all(memberId) as Row[];

  const trips: TripLite[] = [];
  for (const r of tripRows) {
    const id = str(r['id']);
    const start = str(r['start_date']);
    if (!id || !/^\d{4}-\d{2}-\d{2}$/.test(start)) continue;
    const endRaw = str(r['end_date']);
    const end = /^\d{4}-\d{2}-\d{2}$/.test(endRaw) && endRaw >= start ? endRaw : start;
    const city = str(r['city_name']);
    const place = placeOf(r['city_name'], r['province'], r['country']);
    const vis = str(r['visibility']);
    const isFamily = vis === '' || vis === 'family';
    trips.push({
      id,
      city,
      place,
      title: city || place || '旅行',
      start,
      end,
      year: Number(start.slice(0, 4)),
      isFamily,
      photoUrls: parsePhotoUrls(r['photo_urls_json']),
    });
  }

  // ---- 可见行程的回忆（跟随父行程可见性；父行程软删/不可见 → 不出现） ----
  const memoryRows = db
    .prepare(
      `SELECT tm.id, tm.trip_id, tm.owner_id, tm.content, tm.image_url, tm.created_at,
              t.city_name, t.province, t.country, t.start_date, t.visibility AS trip_visibility, t.owner_id AS trip_owner_id
         FROM trip_memories tm
         JOIN trips t ON t.id = tm.trip_id
        WHERE tm.deleted_at IS NULL
          AND t.deleted_at IS NULL
          AND (COALESCE(t.visibility,'') IN ('','family') OR t.owner_id = ?)
        ORDER BY tm.created_at ASC, tm.id ASC`,
    )
    .all(memberId) as Row[];

  // ---- 家庭相册照片（全家共享；软删即消失） ----
  const photoRows = db
    .prepare(
      `SELECT id, owner_id, caption, photo_url, taken_at, created_at
         FROM family_photos
        WHERE deleted_at IS NULL
        ORDER BY COALESCE(taken_at, created_at) ASC, id ASC`,
    )
    .all() as Row[];

  // ============================ on_this_day ============================
  const onThisDay: OnThisDayItem[] = [];

  for (const t of trips) {
    if (!t.city && !t.place) continue;
    const endYear = Number(t.end.slice(0, 4));
    for (let y = t.year; y <= endYear; y++) {
      if (y >= curYear) continue; // 只取往年
      const target = `${String(y).padStart(4, '0')}-${targetMd}`;
      if (target >= t.start && target <= t.end) {
        onThisDay.push({
          year: y,
          date: target,
          kind: 'trip',
          trip_id: t.id,
          memory_id: null,
          photo_id: null,
          title: t.title,
          place: t.place || null,
          photo_urls: [...t.photoUrls],
          content: null,
        });
      }
    }
  }

  for (const m of memoryRows) {
    const date = ymdInTzOf(m['created_at'], tz);
    if (!date) continue;
    const year = Number(date.slice(0, 4));
    if (year >= curYear || date.slice(5) !== targetMd) continue;
    const content = typeof m['content'] === 'string' ? m['content'].trim() : '';
    const imageUrl = str(m['image_url']);
    const title = content ? content.slice(0, 40) : imageUrl ? '旅行回忆照片' : '旅行回忆';
    onThisDay.push({
      year,
      date,
      kind: 'memory',
      trip_id: str(m['trip_id']),
      memory_id: str(m['id']),
      photo_id: null,
      title,
      place: placeOf(m['city_name'], m['province'], m['country']) || null,
      photo_urls: imageUrl ? [imageUrl] : [],
      content: content || null,
    });
  }

  for (const p of photoRows) {
    const photo = str(p['photo_url']);
    if (!photo) continue;
    const date = ymdInTzOf(p['taken_at'], tz) ?? ymdInTzOf(p['created_at'], tz);
    if (!date) continue;
    const year = Number(date.slice(0, 4));
    if (year >= curYear || date.slice(5) !== targetMd) continue;
    const caption = typeof p['caption'] === 'string' ? p['caption'].trim() : '';
    onThisDay.push({
      year,
      date,
      kind: 'photo',
      trip_id: null,
      memory_id: null,
      photo_id: str(p['id']),
      title: caption ? caption.slice(0, 60) : '家庭照片',
      place: null,
      photo_urls: [photo],
      content: caption || null,
    });
  }

  onThisDay.sort(
    (a, b) =>
      b.year - a.year ||
      a.date.localeCompare(b.date) ||
      KIND_ORDER[a.kind] - KIND_ORDER[b.kind] ||
      (a.trip_id ?? '').localeCompare(b.trip_id ?? '') ||
      a.title.localeCompare(b.title),
  );

  // ============================ year_map ============================
  // 仅家庭可见行程（isFamily）；self 行程不进年度家庭地图（即使本人可见）。
  const familyTrips = trips.filter((t) => t.isFamily);
  type YearAcc = {
    cities: Map<string, { city: string; count: number; first_visited: string; last_visited: string }>;
    trips_count: number;
    memories_count: number;
    photos_count: number;
  };
  const yearAcc = new Map<number, YearAcc>();
  for (const t of familyTrips) {
    const y = t.year;
    let acc = yearAcc.get(y);
    if (!acc) {
      acc = { cities: new Map(), trips_count: 0, memories_count: 0, photos_count: 0 };
      yearAcc.set(y, acc);
    }
    acc.trips_count += 1;
    const cityKey = t.city || t.place;
    if (!cityKey) continue;
    const existing = acc.cities.get(cityKey);
    if (!existing) {
      acc.cities.set(cityKey, { city: cityKey, count: 1, first_visited: t.start, last_visited: t.end });
    } else {
      existing.count += 1;
      if (t.start < existing.first_visited) existing.first_visited = t.start;
      if (t.end > existing.last_visited) existing.last_visited = t.end;
    }
  }
  // 回忆：只统计家庭可见行程下的回忆，按回忆创建时间的自然年归入对应年份
  for (const m of memoryRows) {
    const vis = str(m['trip_visibility']);
    if (!(vis === '' || vis === 'family')) continue;
    const date = ymdInTzOf(m['created_at'], tz);
    if (!date) continue;
    const acc = yearAcc.get(Number(date.slice(0, 4)));
    if (acc) acc.memories_count += 1;
  }
  // 家庭相册照片：按拍摄日（缺失则创建日）的自然年归入对应年份
  for (const p of photoRows) {
    const date = ymdInTzOf(p['taken_at'], tz) ?? ymdInTzOf(p['created_at'], tz);
    if (!date) continue;
    const acc = yearAcc.get(Number(date.slice(0, 4)));
    if (acc) acc.photos_count += 1;
  }

  const yearMap: YearMapEntry[] = [...yearAcc.entries()]
    .sort((a, b) => b[0] - a[0])
    .map(([year, acc]) => ({
      year,
      cities: [...acc.cities.values()].sort((a, b) => b.count - a.count || a.city.localeCompare(b.city, 'zh-Hans-CN')),
      trips_count: acc.trips_count,
      memories_count: acc.memories_count,
      photos_count: acc.photos_count,
    }));

  // ============================ same_city_then_now ============================
  // 使用当前成员可见的行程（family + 本人 self）：同一城市在 ≥2 个不同年份有到访才收录。
  const byCity = new Map<string, Array<{ year: number; date: string; trip_id: string; title: string }>>();
  for (const t of trips) {
    if (!t.city) continue;
    const list = byCity.get(t.city) ?? [];
    list.push({ year: t.year, date: t.start, trip_id: t.id, title: t.title });
    byCity.set(t.city, list);
  }
  const sameCity: SameCityEntry[] = [];
  for (const [city, visits] of byCity) {
    const distinctYears = new Set(visits.map((v) => v.year));
    if (distinctYears.size < 2) continue;
    visits.sort((a, b) => a.date.localeCompare(b.date) || a.trip_id.localeCompare(b.trip_id));
    sameCity.push({ city, visits });
  }
  sameCity.sort((a, b) => b.visits.length - a.visits.length || a.city.localeCompare(b.city, 'zh-Hans-CN'));

  return {
    generated_at: now.toISOString(),
    tz,
    date: todayYmd,
    on_this_day: onThisDay,
    year_map: yearMap,
    same_city_then_now: sameCity,
  };
}

export function registerFamilyMemoriesRoutes(app: FastifyInstance): void {
  app.get('/api/family/memories/feed', async (req) => {
    const db = getDb();
    const q = (req.query ?? {}) as Record<string, unknown>;
    const tzRaw = queryString(q['tz']);
    const tz = tzRaw === undefined || tzRaw.trim() === '' ? 'Asia/Shanghai' : tzRaw.trim();
    if (!isValidTimeZone(tz)) {
      throw new HttpError(400, 'invalid_query', 'tz 必须为有效的 IANA 时区名，如 Asia/Shanghai');
    }
    const { now, todayYmd } = resolveNow(queryString(q['now']), tz);
    return buildFamilyMemoriesFeed(db, req.member.id, now, todayYmd, tz);
  });
}
