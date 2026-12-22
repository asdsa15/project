/**
 * v1.7 §4.1 分享偏好 / 历史分享批量收回 的领域逻辑（路由见 src/routes/sharing.ts）。
 *
 * 设计要点：
 * - 分享偏好独立存于 member_sharing_prefs（prefs_json + version），与 member_settings 的通用同步完全隔离，
 *   旧客户端写 member-settings 的 home_json 不会影响这里；只持久化「补丁 + 未知字段」，读取时与默认值深合并。
 * - 历史分享收回首批只支持 trips：只改「本人 + visibility='family' + 未删除 + 行程年份命中」的行程，
 *   在同一个 SQLite 事务里逐条 UPDATE，并只在确有行程被收回时调用 bumpPermVersions(db, 'trips')（全员含操作者 +1）。
 * - 收回按 operation_id 幂等：结果整体落 sharing_operations，重复请求原样返回，不再改写、不再 bump。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { bumpPermVersions } from './perm-versions.js';
import { inferProvinceFromPlaceName, normalizeProvinceName } from './region.js';
import { HttpError } from './sync.js';

// ---------------------------------------------------------------------------
// 1) 成员分享偏好
// ---------------------------------------------------------------------------

/** 固定模块清单（顺序即文档/默认值展示顺序）。 */
export const SHARING_MODULES = [
  'trips', 'albums', 'anniversaries', 'shopping', 'kitchen', 'chores', 'schedule', 'courses',
  'shifts', 'assets', 'subscriptions', 'shared_expenses', 'ledger', 'grades', 'health', 'ai',
] as const;
export type SharingModule = (typeof SHARING_MODULES)[number];

/** 每个模块的三个布尔开关。 */
export const SHARING_TOGGLES = ['share_new', 'show_on_home', 'notify'] as const;
export type SharingToggle = (typeof SHARING_TOGGLES)[number];

export type SharingModuleFlags = Record<SharingToggle, boolean>;

/** 默认全部开启的模块：共享类 + 日程/课程/班次/资产/订阅/共同支出/家常协作。 */
const DEFAULT_ON_MODULES: readonly SharingModule[] = [
  'trips', 'albums', 'anniversaries', 'shopping', 'kitchen', 'chores', 'schedule',
  'courses', 'shifts', 'assets', 'subscriptions', 'shared_expenses',
];
/** 默认全部关闭的模块：账本/成绩/健康/AI。 */
const DEFAULT_OFF_MODULES: readonly SharingModule[] = ['ledger', 'grades', 'health', 'ai'];

/** 默认偏好（每次返回新对象，调用方可安全修改）。默认值只用于读取回退，绝不写入存储。 */
export function defaultSharingModules(): Record<SharingModule, SharingModuleFlags> {
  const out = {} as Record<SharingModule, SharingModuleFlags>;
  for (const m of DEFAULT_ON_MODULES) out[m] = { share_new: true, show_on_home: true, notify: true };
  for (const m of DEFAULT_OFF_MODULES) out[m] = { share_new: false, show_on_home: false, notify: false };
  return out;
}

/**
 * 生效偏好：默认值 + 已存偏好。
 * - 已知模块：默认三开关 ← 已存该模块的（可能不完整的）对象（含未知字段，原样保留）；
 * - 未知模块、未知顶层字段：按已存原样保留；
 * - 已知模块的未知字段也原样保留。
 */
export type SharingPreferences = { modules: Record<SharingModule, SharingModuleFlags> & Record<string, unknown> } & Record<string, unknown>;

export type SharingPreferencesResponse = {
  member_id: string;
  version: number;
  preferences: SharingPreferences;
  defaults: { modules: Record<SharingModule, SharingModuleFlags> };
  effective_scope: { kind: 'family'; member_ids: string[] };
};

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

function cloneJson<T>(v: T): T {
  return v === undefined ? v : (JSON.parse(JSON.stringify(v)) as T);
}

/** JSON 深合并：普通对象递归合并（patch 的键覆盖 base），数组/标量整体替换，null 即显式置空。 */
function deepMergeObjects(base: Record<string, unknown>, patch: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = { ...base };
  for (const [key, value] of Object.entries(patch)) {
    const prev = out[key];
    if (isPlainObject(prev) && isPlainObject(value)) {
      out[key] = deepMergeObjects(prev, value);
    } else {
      out[key] = cloneJson(value);
    }
  }
  return out;
}

function parseStoredPrefs(raw: unknown): Record<string, unknown> {
  if (typeof raw !== 'string' || raw.trim() === '') return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    return isPlainObject(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

/** 已存偏好（可能只是局部补丁）→ 完整生效偏好（深合并默认值，未知字段原样保留）。 */
export function effectiveSharingPreferences(stored: Record<string, unknown>): SharingPreferences {
  const defaults = defaultSharingModules();
  const storedModules = isPlainObject(stored.modules) ? stored.modules : {};
  const modules: Record<string, unknown> = {};
  for (const m of SHARING_MODULES) {
    const saved = isPlainObject(storedModules[m]) ? (storedModules[m] as Record<string, unknown>) : {};
    modules[m] = { ...defaults[m], ...cloneJson(saved) };
  }
  for (const [key, value] of Object.entries(storedModules)) {
    if (!(SHARING_MODULES as readonly string[]).includes(key)) modules[key] = cloneJson(value);
  }
  return { ...cloneJson(stored), modules } as SharingPreferences;
}

/** 当前家庭未删除成员 id，按 joined_at 升序（同刻按 id 升序稳定排序）。 */
export function listFamilyMemberIds(db: Database.Database): string[] {
  const rows = db.prepare('SELECT id FROM members WHERE deleted_at IS NULL ORDER BY joined_at ASC, id ASC').all() as { id: string }[];
  return rows.map((r) => r.id);
}

/** 读成员已存偏好行；无行 = version 0 + 空补丁（不落库创建行）。 */
export function readSharingPrefRow(db: Database.Database, memberId: string): { version: number; prefs: Record<string, unknown> } {
  const row = db.prepare('SELECT prefs_json, version FROM member_sharing_prefs WHERE member_id = ?').get(memberId) as
    | { prefs_json: string; version: number }
    | undefined;
  if (!row) return { version: 0, prefs: {} };
  return { version: Number(row.version) || 0, prefs: parseStoredPrefs(row.prefs_json) };
}

/** GET /api/sharing/preferences 的响应体（成功 PATCH 也返回同形结构）。 */
export function buildSharingPreferencesResponse(db: Database.Database, memberId: string): SharingPreferencesResponse {
  const { version, prefs } = readSharingPrefRow(db, memberId);
  return {
    member_id: memberId,
    version,
    preferences: effectiveSharingPreferences(prefs),
    defaults: { modules: defaultSharingModules() },
    effective_scope: { kind: 'family', member_ids: listFamilyMemberIds(db) },
  };
}

/**
 * 校验 PATCH 的 patch：
 * - patch 必须是普通对象（可省略/为 {} 表示空补丁：不改变偏好，version 仍 +1）；
 * - patch.modules 若存在必须是对象；
 * - 仅对「已知模块的 share_new/show_on_home/notify」要求布尔；未知模块/未知字段不校验、原样保存；
 * - 已知模块的配置必须是对象。
 */
export function validatePreferencesPatch(raw: unknown): Record<string, unknown> {
  const fail = (message: string): never => {
    throw new HttpError(400, 'validation_error', message);
  };
  if (!isPlainObject(raw)) return fail('patch 必须是对象');
  const patch = raw as Record<string, unknown>;
  if ('modules' in patch && patch.modules !== undefined) {
    if (!isPlainObject(patch.modules)) return fail('patch.modules 必须是对象');
    const modules = patch.modules as Record<string, unknown>;
    for (const m of SHARING_MODULES) {
      if (!(m in modules)) continue;
      const cfg = modules[m];
      if (!isPlainObject(cfg)) return fail(`patch.modules.${m} 必须是对象`);
      const flags = cfg as Record<string, unknown>;
      for (const t of SHARING_TOGGLES) {
        if (!(t in flags)) continue;
        if (typeof flags[t] !== 'boolean') return fail(`patch.modules.${m}.${t} 必须是布尔值`);
      }
    }
  }
  return patch;
}

/**
 * 局部更新分享偏好（单事务）：
 * - 读取当前行（无行视为 version 0 / 空补丁）；
 * - expectedVersion 存在且 ≠ 当前 version → 409 version_conflict，并附带当前 version 与 preferences；
 * - 否则与已存偏好深合并（未知字段保留、旧字段不丢），version + 1，写回并返回与 GET 同形的结构。
 */
export function patchSharingPreferences(
  db: Database.Database,
  memberId: string,
  patch: Record<string, unknown>,
  expectedVersion?: number,
): SharingPreferencesResponse {
  const run = db.transaction((): SharingPreferencesResponse => {
    const current = readSharingPrefRow(db, memberId);
    if (expectedVersion !== undefined && expectedVersion !== current.version) {
      const fresh = buildSharingPreferencesResponse(db, memberId);
      throw new HttpError(409, 'version_conflict', `分享偏好版本冲突：期望 ${expectedVersion}，当前 ${fresh.version}`, {
        version: fresh.version,
        preferences: fresh.preferences,
      });
    }
    const merged = deepMergeObjects(current.prefs, patch);
    const nextVersion = current.version + 1;
    db.prepare(
      `INSERT INTO member_sharing_prefs (member_id, prefs_json, version, updated_at) VALUES (?, ?, ?, ?)
       ON CONFLICT(member_id) DO UPDATE SET prefs_json = excluded.prefs_json, version = excluded.version, updated_at = excluded.updated_at`,
    ).run(memberId, JSON.stringify(merged), nextVersion, nowIso());
    return buildSharingPreferencesResponse(db, memberId);
  });
  return run();
}

// ---------------------------------------------------------------------------
// 2) 历史分享按年预览与批量收回（首批仅 trips）
// ---------------------------------------------------------------------------

export const RECLAIMABLE_RESOURCES = ['trips'] as const;
export type ReclaimResource = (typeof RECLAIMABLE_RESOURCES)[number];

export const RECLAIM_YEAR_MIN = 2000;
export const RECLAIM_YEAR_MAX = 2100;
export const RECLAIM_OPERATION_ID_MAX = 128;

export type AffectedCity = { city: string; province: string; trip_count: number };

export type TripReclaimYearStat = {
  year: number;
  eligible_count: number;
  photo_count: number;
  memory_count: number;
  affected_cities: AffectedCity[];
};

export type TripReclaimPreview = {
  resource: 'trips';
  years: number[];
  eligible_count: number;
  photo_count: number;
  memory_count: number;
  affected_cities: AffectedCity[];
  by_year: TripReclaimYearStat[];
  can_reclaim: boolean;
};

export type ReclaimTripResult = {
  trip_id: string;
  title: string;
  year: number;
  status: 'reclaimed' | 'skipped';
  reason: string | null;
};

export type ReclaimResult = {
  operation_id: string;
  resource: 'trips';
  years: number[];
  version: number;
  reclaimed_count: number;
  skipped_count: number;
  results: ReclaimTripResult[];
};

/** 行程标题的元信息前缀（与 app 端 kTripNotesMetaPrefix / decodeTripNotes 保持一致）。 */
const TRIP_NOTES_META_PREFIX = '〔LifeOS足迹〕';

/** 从行程 notes 的元信息首行解出用户填写的标题；无元信息/损坏/标题为空 → ''。 */
export function decodeTripTitle(notes: unknown): string {
  if (typeof notes !== 'string') return '';
  const trimmed = notes.trim();
  if (!trimmed.startsWith(TRIP_NOTES_META_PREFIX)) return '';
  const rest = trimmed.slice(TRIP_NOTES_META_PREFIX.length);
  const nl = rest.indexOf('\n');
  const jsonPart = nl === -1 ? rest : rest.slice(0, nl);
  try {
    const decoded: unknown = JSON.parse(jsonPart);
    if (!isPlainObject(decoded)) return '';
    const rawTitle = decoded.title;
    if (rawTitle === null || rawTitle === undefined) return '';
    return (typeof rawTitle === 'string' ? rawTitle : String(rawTitle)).trim();
  } catch {
    return '';
  }
}

/** 行程展示标题：notes 元信息标题 → city_name → province → '未命名行程'（与 app tripDisplayTitle 对齐）。 */
export function tripDisplayTitle(cityName: unknown, province: unknown, notes: unknown): string {
  const metaTitle = decodeTripTitle(notes);
  if (metaTitle) return metaTitle;
  const city = typeof cityName === 'string' ? cityName.trim() : '';
  if (city) return city;
  const prov = typeof province === 'string' ? province.trim() : '';
  if (prov) return prov;
  return '未命名行程';
}

/** 解析 photo_urls_json（JSON 字符串数组；非字符串项忽略、逐项 trim、去重保序；缺省/损坏 → []）。 */
export function parseTripPhotoUrls(photoUrlsJson: unknown): string[] {
  if (typeof photoUrlsJson !== 'string') return [];
  const text = photoUrlsJson.trim();
  if (!text) return [];
  let decoded: unknown;
  try {
    decoded = JSON.parse(text);
  } catch {
    return [];
  }
  if (!Array.isArray(decoded)) return [];
  const out: string[] = [];
  for (const item of decoded) {
    if (typeof item !== 'string') continue;
    const url = item.trim();
    if (url && !out.includes(url)) out.push(url);
  }
  return out;
}

/** 城市名归一（与 app china_cities.dart cityStem 完全一致：长度≤2 原样，否则剥一次尾部行政后缀）。 */
export function cityStem(raw: string): string {
  const s = raw.trim();
  if (s.length <= 2) return s;
  return s.replace(/(特别行政区|自治州|自治县|地区|林区|市|区|县|镇)$/u, '');
}

/**
 * 行程所属省份短名（对齐 app footprint.dart tripProvinceShort）：
 * 1) 显式 province 可归一为省级 → 用之（如「四川省」→ 四川）；
 * 2) 否则由 city_name 推断（app 端 _inferProvinceFromCity → 全国地级市/区县索引，跨省同名不猜）；
 * 3) 否则由 province 文本兜底推断；仍无法识别 → 原样 trim 的 province 文本（可为 ''）。
 */
export function tripProvinceShort(province: unknown, cityName: string): string {
  const rawProvince = typeof province === 'string' ? province.trim() : '';
  const fromProvince = normalizeProvinceName(rawProvince);
  if (fromProvince) return fromProvince;
  const fromCity = inferProvinceFromPlaceName(cityName);
  if (fromCity) return fromCity;
  const fallback = inferProvinceFromPlaceName(rawProvince);
  if (fallback) return fallback;
  return rawProvince;
}

/** 行程年份：取 start_date 的本地年份（ISO 'YYYY-MM-DD...' 的前 4 位）；start_date 无年份时回退 end_date；仍无 → 0。 */
export function tripYearOf(startDate: unknown, endDate?: unknown): number {
  for (const raw of [startDate, endDate]) {
    if (typeof raw !== 'string') continue;
    const m = /^(\d{4})/.exec(raw.trim());
    if (m && m[1]) {
      const y = Number(m[1]);
      if (Number.isInteger(y) && y > 0) return y;
    }
  }
  return 0;
}

/** 城市升序：中文按拼音（zh-Hans-CN）比较，其次省份。 */
function compareAffectedCities(a: AffectedCity, b: AffectedCity): number {
  const byCity = a.city.localeCompare(b.city, 'zh-Hans-CN');
  if (byCity !== 0) return byCity;
  return a.province.localeCompare(b.province, 'zh-Hans-CN');
}

type TripAnalysisRow = {
  id: string;
  city_name: string | null;
  province: string | null;
  start_date: string | null;
  end_date: string | null;
  notes: string | null;
  photo_urls_json: string | null;
  visibility: string | null;
};

type AnalyzedTrip = {
  id: string;
  title: string;
  year: number;
  photoCount: number;
  memoryCount: number;
  cityKey: string | null;
};

type ReclaimAnalysis = { preview: TripReclaimPreview; eligible: AnalyzedTrip[] };

/**
 * 统计口径（预览与执行共用同一函数，保证一致）：
 * - eligible：trips.owner_id = 当前成员、visibility = 'family'、deleted_at IS NULL、start_date 年份 ∈ years；
 * - photo_count：这些行程 photo_urls_json 中有效照片 URL 条数（去重后，口径同 app tripPhotoUrls）；
 * - memory_count：trip_memories 中 trip_id ∈ eligible 且 deleted_at IS NULL 的回忆条数；
 * - affected_cities：仅凭 eligible 行程点亮的城市。
 *   城市/省份取自行程 city_name / province（与 app 旅行地图聚合同口径：cityStem + 省份简称）；
 *   省份优先显式 province，其次由城市推断。key = `${省级短名}|${cityStem(城市)}`。
 *   保留行程 = 当前成员其他未删除行程（任意 visibility，含 self）+ 本次范围外行程（如其他年份的 family 行程）：
 *   任一保留行程覆盖同一 key → 该城市不计入 affected_cities（无论它在本次范围内有几条）；
 *   保留行程有城市但省份/城市都无法识别时，以原始城市文本做同城判断。
 * - 无城市名（trim 后为空）的行程不计入城市。
 */
function analyzeTripReclaim(db: Database.Database, memberId: string, years: number[]): ReclaimAnalysis {
  const yearSet = new Set(years);
  const rows = db
    .prepare(
      `SELECT id, city_name, province, start_date, end_date, notes, photo_urls_json, visibility
         FROM trips
        WHERE owner_id = ? AND deleted_at IS NULL
        ORDER BY start_date ASC, id ASC`,
    )
    .all(memberId) as TripAnalysisRow[];

  const retainedKeys = new Set<string>();
  const cityMeta = new Map<string, { city: string; province: string }>();
  const eligibleCityCount = new Map<string, number>();
  const yearCityCount = new Map<number, Map<string, number>>();
  const eligible: AnalyzedTrip[] = [];

  for (const r of rows) {
    const year = tripYearOf(r.start_date, r.end_date);
    const isEligible = r.visibility === 'family' && yearSet.has(year);
    const rawCity = typeof r.city_name === 'string' ? r.city_name.trim() : '';
    let cityKey: string | null = null;
    if (rawCity) {
      const stem = cityStem(rawCity);
      if (stem) {
        const provinceShort = tripProvinceShort(r.province, rawCity);
        // 省份与城市都无法识别时退回原始城市文本，避免跨省同名被错误合并。
        const keyCity = provinceShort ? stem : rawCity;
        cityKey = `${provinceShort}|${keyCity}`;
        if (!cityMeta.has(cityKey)) cityMeta.set(cityKey, { city: keyCity, province: provinceShort });
      }
    }
    if (!isEligible) {
      if (cityKey) retainedKeys.add(cityKey);
      continue;
    }
    eligible.push({
      id: r.id,
      title: tripDisplayTitle(r.city_name, r.province, r.notes),
      year,
      photoCount: parseTripPhotoUrls(r.photo_urls_json).length,
      memoryCount: 0,
      cityKey,
    });
    if (cityKey) {
      eligibleCityCount.set(cityKey, (eligibleCityCount.get(cityKey) ?? 0) + 1);
      let perYear = yearCityCount.get(year);
      if (!perYear) {
        perYear = new Map<string, number>();
        yearCityCount.set(year, perYear);
      }
      perYear.set(cityKey, (perYear.get(cityKey) ?? 0) + 1);
    }
  }

  if (eligible.length > 0) {
    const memoryRows = db
      .prepare(
        `SELECT m.trip_id AS trip_id, COUNT(*) AS c
           FROM trip_memories m
           JOIN trips t ON t.id = m.trip_id
          WHERE t.owner_id = ? AND t.visibility = 'family' AND t.deleted_at IS NULL AND m.deleted_at IS NULL
          GROUP BY m.trip_id`,
      )
      .all(memberId) as { trip_id: string; c: number }[];
    const memoryByTrip = new Map<string, number>();
    for (const row of memoryRows) memoryByTrip.set(row.trip_id, Number(row.c) || 0);
    for (const t of eligible) t.memoryCount = memoryByTrip.get(t.id) ?? 0;
  }

  const affectedKeys = new Set<string>();
  for (const key of eligibleCityCount.keys()) {
    if (!retainedKeys.has(key)) affectedKeys.add(key);
  }
  const toAffected = (counts: Map<string, number>): AffectedCity[] => {
    const list: AffectedCity[] = [];
    for (const [key, tripCount] of counts.entries()) {
      if (!affectedKeys.has(key)) continue;
      const meta = cityMeta.get(key);
      if (!meta) continue;
      list.push({ city: meta.city, province: meta.province, trip_count: tripCount });
    }
    list.sort((a, b) => b.trip_count - a.trip_count || compareAffectedCities(a, b));
    return list;
  };

  const photoCount = eligible.reduce((sum, t) => sum + t.photoCount, 0);
  const memoryCount = eligible.reduce((sum, t) => sum + t.memoryCount, 0);
  const byYear: TripReclaimYearStat[] = years.map((year) => {
    const list = eligible.filter((t) => t.year === year);
    return {
      year,
      eligible_count: list.length,
      photo_count: list.reduce((sum, t) => sum + t.photoCount, 0),
      memory_count: list.reduce((sum, t) => sum + t.memoryCount, 0),
      affected_cities: toAffected(yearCityCount.get(year) ?? new Map<string, number>()),
    };
  });

  return {
    preview: {
      resource: 'trips',
      years: [...years],
      eligible_count: eligible.length,
      photo_count: photoCount,
      memory_count: memoryCount,
      affected_cities: toAffected(eligibleCityCount),
      by_year: byYear,
      can_reclaim: eligible.length > 0,
    },
    eligible,
  };
}

/** 校验并归一 years：非空整数数组，每项 ∈ [2000, 2100]；去重并升序。非法 → 400 validation_error。 */
export function normalizeReclaimYears(raw: unknown): number[] {
  if (!Array.isArray(raw) || raw.length === 0) {
    throw new HttpError(400, 'validation_error', 'years 必须是非空整数数组（2000..2100）');
  }
  const out = new Set<number>();
  for (const item of raw) {
    if (typeof item !== 'number' || !Number.isInteger(item) || item < RECLAIM_YEAR_MIN || item > RECLAIM_YEAR_MAX) {
      throw new HttpError(400, 'validation_error', `years 每项必须是 ${RECLAIM_YEAR_MIN}..${RECLAIM_YEAR_MAX} 的整数`);
    }
    out.add(item);
  }
  return [...out].sort((a, b) => a - b);
}

/** 校验 resource（目前仅 'trips'）；否则 400 unsupported_resource。 */
export function requireReclaimResource(raw: unknown): ReclaimResource {
  if (raw !== 'trips') {
    throw new HttpError(400, 'unsupported_resource', '暂仅支持按年收回历史分享的 trips（旅行行程）');
  }
  return 'trips';
}

/** 校验 operation_id：非空字符串（trim 后非空），长度 ≤ 128；返回 trim 后的幂等键。 */
export function normalizeOperationId(raw: unknown): string {
  if (typeof raw !== 'string') throw new HttpError(400, 'validation_error', 'operation_id 必须是非空字符串（≤128）');
  const id = raw.trim();
  if (!id) throw new HttpError(400, 'validation_error', 'operation_id 必须是非空字符串（≤128）');
  if (id.length > RECLAIM_OPERATION_ID_MAX) {
    throw new HttpError(400, 'validation_error', `operation_id 长度不能超过 ${RECLAIM_OPERATION_ID_MAX}`);
  }
  return id;
}

/** 历史分享按年预览（只读，不落库）。 */
export function previewTripReclaim(db: Database.Database, memberId: string, years: number[]): TripReclaimPreview {
  return analyzeTripReclaim(db, memberId, years).preview;
}

/**
 * 按年收回本人 family 行程（单事务）：
 * 1) 查 sharing_operations：同 operation_id + 同成员 + 同 resource + 同归一化请求（{resource, years}）→ 原样返回首次结果；
 *    否则 → 409 operation_conflict；
 * 2) 重新统计 eligible，逐条 `UPDATE trips SET visibility='self', rev=rev+1, updated_at=? WHERE id=? AND owner_id=?
 *    AND visibility='family' AND deleted_at IS NULL`（change_seq 由既有触发器自增；不触碰他人 / legacy(owner_id IS NULL) /
 *    已 self / 已删除行程）；
 * 3) 只要有任意行程被收回，调用 bumpPermVersions(db, 'trips') —— 与行程更新同一事务，全员（含操作者）+1；
 * 4) version = 操作完成后当前成员的分享偏好 version（不改偏好、不创建偏好行，无行 = 0）；
 * 5) 结果写入 sharing_operations 后提交。
 */
export function reclaimTrips(db: Database.Database, memberId: string, years: number[], operationId: string): ReclaimResult {
  const resource: ReclaimResource = 'trips';
  const requestJson = JSON.stringify({ resource, years });
  const run = db.transaction((): ReclaimResult => {
    const existing = db
      .prepare('SELECT member_id, resource, request_json, result_json FROM sharing_operations WHERE operation_id = ?')
      .get(operationId) as { member_id: string; resource: string; request_json: string; result_json: string } | undefined;
    if (existing) {
      if (existing.member_id === memberId && existing.resource === resource && existing.request_json === requestJson) {
        return JSON.parse(existing.result_json) as ReclaimResult;
      }
      throw new HttpError(409, 'operation_conflict', 'operation_id 已被其他成员或其他请求使用', { operation_id: operationId });
    }

    const analysis = analyzeTripReclaim(db, memberId, years);
    const ts = nowIso();
    const update = db.prepare(
      `UPDATE trips SET visibility = 'self', rev = rev + 1, updated_at = ?
        WHERE id = ? AND owner_id = ? AND visibility = 'family' AND deleted_at IS NULL`,
    );
    const results: ReclaimTripResult[] = [];
    let reclaimed = 0;
    for (const trip of analysis.eligible) {
      const info = update.run(ts, trip.id, memberId) as { changes: number };
      if (info.changes > 0) {
        reclaimed += 1;
        results.push({ trip_id: trip.id, title: trip.title, year: trip.year, status: 'reclaimed', reason: null });
      } else {
        results.push({ trip_id: trip.id, title: trip.title, year: trip.year, status: 'skipped', reason: 'not_eligible' });
      }
    }
    if (reclaimed > 0) bumpPermVersions(db, 'trips');

    const { version } = readSharingPrefRow(db, memberId);
    const result: ReclaimResult = {
      operation_id: operationId,
      resource,
      years: [...years],
      version,
      reclaimed_count: reclaimed,
      skipped_count: results.length - reclaimed,
      results,
    };
    db.prepare(
      'INSERT INTO sharing_operations (operation_id, member_id, resource, request_json, result_json, created_at) VALUES (?, ?, ?, ?, ?, ?)',
    ).run(operationId, memberId, resource, requestJson, JSON.stringify(result), ts);
    return result;
  });
  return run();
}
