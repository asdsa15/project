/**
 * 逆地理编码（1.4.5）：经纬度 → 省 / 市 / 区县短名 + 展示用 label。
 *
 * - 双源：Nominatim 优先；非 2xx、超时、无行政区时降级 BigDataCloud；
 * - 解析结果统一归一成短名（四川 / 成都 / 简阳），与天气、油价的城市匹配口径一致；
 * - 内存缓存 24h，key 保留 3 位小数（约 100m），最多 300 条，失败不缓存。
 */

export type ReverseGeoSource = 'nominatim' | 'bigdatacloud';

export interface ReverseGeoResult {
  ok: true;
  province: string;
  city: string;
  district: string;
  label: string;
  source: ReverseGeoSource;
}

export interface ParsedRegion {
  province: string;
  city: string;
  district: string;
}

const NOMINATIM_ENDPOINT = 'https://nominatim.openstreetmap.org/reverse';
const BIGDATACLOUD_ENDPOINT = 'https://api.bigdatacloud.net/data/reverse-geocode-client';
const NOMINATIM_USER_AGENT = 'LifeOS/1.4.5 (self-hosted family life assistant)';
const DEFAULT_TIMEOUT_MS = 3500;
const CACHE_TTL_MS = 24 * 60 * 60 * 1000;
const CACHE_MAX_ENTRIES = 300;

/* -------------------------------------------------------------------------- */
/* 名称归一                                                                    */
/* -------------------------------------------------------------------------- */

/** 省级后缀：长后缀在前，保证“广西壮族自治区”→广西 而不是“广西壮族”。 */
const PROVINCE_SUFFIX_RE = /(?:壮族自治区|回族自治区|维吾尔自治区|特别行政区|自治区|省|市)$/;
/** 地级后缀（“自治州”与民族修饰单独先处理）。 */
const CITY_SUFFIX_RE = /(?:地区|盟|市)$/;
/** 区县级后缀（“自治县/自治旗”与民族修饰单独先处理）。 */
const DISTRICT_SUFFIX_RE = /(?:区|县|市|旗)$/;

/**
 * 常见民族名（用于去掉“甘孜藏族自治州”“黔东南苗族侗族自治州”“峨边彝族自治县”里的民族修饰）。
 * 按长度倒序参与正则交替，避免短名抢先匹配。
 */
const ETHNIC_GROUPS = [
  '汉', '蒙古', '回', '藏', '维吾尔', '苗', '彝', '壮', '布依', '朝鲜', '满', '侗', '瑶', '白',
  '土家', '哈尼', '哈萨克', '傣', '黎', '傈僳', '佤', '畲', '高山', '拉祜', '水', '东乡', '纳西',
  '景颇', '柯尔克孜', '土', '达斡尔', '仫佬', '羌', '布朗', '撒拉', '毛南', '仡佬', '锡伯', '阿昌',
  '普米', '塔吉克', '怒', '乌孜别克', '俄罗斯', '鄂温克', '德昂', '保安', '裕固', '京', '塔塔尔',
  '独龙', '鄂伦春', '赫哲', '门巴', '珞巴', '基诺',
].sort((a, b) => b.length - a.length);

const ETHNIC_MODIFIERS_RE = new RegExp(`(?:(?:${ETHNIC_GROUPS.join('|')})族)+$`);

function stripEthnicModifiers(name: string): string {
  const stripped = name.replace(ETHNIC_MODIFIERS_RE, '');
  if (stripped) return stripped;
  // 名称本身就是“民族名 + 族”（如“鄂温克族”）：只去掉“族”，保留民族名，避免整个名称被清空。
  return name.replace(/族$/, '');
}

/**
 * 把行政区全称归一成可匹配的短名：
 * - province：四川省→四川、广西壮族自治区→广西、北京市→北京；
 * - city：成都市→成都、甘孜藏族自治州→甘孜、黔东南苗族侗族自治州→黔东南、大兴安岭地区→大兴安岭；
 * - district：简阳市→简阳、朝阳区→朝阳、金堂县→金堂、峨边彝族自治县→峨边。
 */
export function normalizeRegionName(raw: string, level: 'province' | 'city' | 'district'): string {
  let name = String(raw ?? '').trim();
  if (!name) return '';
  if (level === 'province') {
    name = name.replace(PROVINCE_SUFFIX_RE, '');
  } else if (level === 'city') {
    name = name.replace(/自治州$/, '');
    name = stripEthnicModifiers(name);
    name = name.replace(CITY_SUFFIX_RE, '');
  } else {
    name = name.replace(/自治[县旗]$/, '');
    name = stripEthnicModifiers(name);
    name = name.replace(DISTRICT_SUFFIX_RE, '');
  }
  return name.trim();
}

/**
 * 展示用地区标签（入参可以是全称或已归一的短名，函数内部会再次归一）：
 * - 成都 / 四川 / 简阳 → 成都·四川·简阳；
 * - 北京 / 北京 / 朝阳 → 北京·朝阳；
 * - 北京 / 北京 / 空 → 北京；
 * - 仅区县（province、city 均空）→ 区县短名；
 * - 仅有省 + 区县 → 省·区县。
 */
export function formatGeoLabel(province: string, city: string, district: string): string {
  const prov = normalizeRegionName(province ?? '', 'province');
  const cityShort = normalizeRegionName(city ?? '', 'city');
  const dist = normalizeRegionName(district ?? '', 'district');

  if (cityShort) {
    let label = cityShort === prov ? cityShort : prov ? `${cityShort}·${prov}` : cityShort;
    if (dist && dist !== cityShort && dist !== prov) label += `·${dist}`;
    return label;
  }
  if (prov) {
    return dist && dist !== prov ? `${prov}·${dist}` : prov;
  }
  return dist;
}

/* -------------------------------------------------------------------------- */
/* 响应解析                                                                    */
/* -------------------------------------------------------------------------- */

type UnknownRecord = Record<string, unknown>;

function isRecord(value: unknown): value is UnknownRecord {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function pickString(rec: UnknownRecord, keys: readonly string[]): string {
  for (const key of keys) {
    const value = rec[key];
    if (typeof value === 'string') {
      const trimmed = value.trim();
      if (trimmed) return trimmed;
    }
  }
  return '';
}

/**
 * 解析 Nominatim jsonv2 的 address：
 * province = state || province；city = city || municipality || town || village；
 * district = city_district || district || county || suburb。
 * 解析不到任何行政区（省/市/区县全空）时返回 null。
 */
export function parseNominatim(json: unknown): ParsedRegion | null {
  if (!isRecord(json)) return null;
  const address = json.address;
  if (!isRecord(address)) return null;

  const province = normalizeRegionName(pickString(address, ['state', 'province']), 'province');
  const city = normalizeRegionName(pickString(address, ['city', 'municipality', 'town', 'village']), 'city');
  const district = normalizeRegionName(pickString(address, ['city_district', 'district', 'county', 'suburb']), 'district');

  if (!province && !city && !district) return null;
  return { province, city, district };
}

/**
 * BigDataCloud administrative 列表里挑“order 最小的区县名”：
 * 排除国家/洲/省/市自身（按归一短名比较），剩余条目中取 order 最小者。
 */
function pickAdministrativeDistrict(obj: UnknownRecord, province: string, city: string): string {
  const localityInfo = obj.localityInfo;
  if (!isRecord(localityInfo)) return '';
  const administrative = localityInfo.administrative;
  if (!Array.isArray(administrative)) return '';

  const excludedRaw = new Set<string>();
  for (const key of ['countryName', 'continent', 'principalSubdivision']) {
    const rawValue = obj[key];
    if (typeof rawValue === 'string' && rawValue.trim()) excludedRaw.add(rawValue.trim());
  }

  let bestName = '';
  let bestOrder = Number.POSITIVE_INFINITY;
  for (const entry of administrative) {
    if (!isRecord(entry)) continue;
    const rawName = pickString(entry, ['name']);
    if (!rawName || excludedRaw.has(rawName)) continue;
    // 只接受区县名（区/县/县级市/旗），避免把国家、洲等上级条目误当区县。
    if (!/(?:区|县|市|旗)$/.test(rawName)) continue;

    // 与省/市同名的条目（如“四川省”“成都市”）不是区县，跳过。
    if (province && normalizeRegionName(rawName, 'province') === province) continue;
    if (city && normalizeRegionName(rawName, 'city') === city) continue;

    const district = normalizeRegionName(rawName, 'district');
    if (!district) continue;

    const rawOrder = entry.order;
    const order = typeof rawOrder === 'number' && Number.isFinite(rawOrder) ? rawOrder : 1e9;
    if (order < bestOrder) {
      bestOrder = order;
      bestName = district;
    }
  }
  return bestName;
}

/**
 * 解析 BigDataCloud reverse-geocode-client：
 * province = principalSubdivision；city = city || locality；
 * district = locality（与 city 相同则空），为空时回退到 localityInfo.administrative 中 order 较小的区县名。
 */
export function parseBigDataCloud(json: unknown): ParsedRegion | null {
  if (!isRecord(json)) return null;

  const province = normalizeRegionName(pickString(json, ['principalSubdivision']), 'province');
  const cityField = pickString(json, ['city']);
  const locality = pickString(json, ['locality']);
  const city = normalizeRegionName(cityField || locality, 'city');

  let district = '';
  if (cityField && locality) {
    const localityDistrict = normalizeRegionName(locality, 'district');
    if (localityDistrict && localityDistrict !== city) district = localityDistrict;
  }
  if (!district) {
    district = pickAdministrativeDistrict(json, province, city);
    if (district && district === city) district = '';
  }

  if (!province && !city && !district) return null;
  return { province, city, district };
}

/* -------------------------------------------------------------------------- */
/* 内存缓存                                                                    */
/* -------------------------------------------------------------------------- */

interface GeoCacheEntry {
  result: ReverseGeoResult;
  expiresAt: number;
}

const geoCache = new Map<string, GeoCacheEntry>();

/** 清空逆地理编码内存缓存（测试用）。 */
export function clearGeoCache(): void {
  geoCache.clear();
}

function geoCacheKey(lat: number, lng: number): string {
  return `${lat.toFixed(3)},${lng.toFixed(3)}`;
}

function readGeoCache(key: string): ReverseGeoResult | null {
  const hit = geoCache.get(key);
  if (!hit) return null;
  if (hit.expiresAt <= Date.now()) {
    geoCache.delete(key);
    return null;
  }
  return { ...hit.result };
}

function writeGeoCache(key: string, result: ReverseGeoResult): void {
  geoCache.delete(key);
  geoCache.set(key, { result: { ...result }, expiresAt: Date.now() + CACHE_TTL_MS });
  while (geoCache.size > CACHE_MAX_ENTRIES) {
    const oldest = geoCache.keys().next();
    if (oldest.done) break;
    geoCache.delete(oldest.value);
  }
}

/* -------------------------------------------------------------------------- */
/* 双源请求                                                                    */
/* -------------------------------------------------------------------------- */

/**
 * 带超时的 JSON GET：非 2xx / 超时 / 网络错误 / JSON 解析失败统一返回 null，由调用方降级。
 * 除 AbortSignal.timeout（让真实 fetch 中止请求）外再加一道计时兜底，
 * 保证注入的 mock fetch 不响应 abort 时也能按预算切源。
 */
async function fetchJsonWithTimeout(
  url: string,
  headers: Record<string, string>,
  fetchImpl: typeof fetch,
  timeoutMs: number,
): Promise<unknown> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<null>((resolve) => {
    timer = setTimeout(() => resolve(null), timeoutMs);
  });
  const request = (async (): Promise<unknown> => {
    const res = await fetchImpl(url, { method: 'GET', headers, signal: AbortSignal.timeout(timeoutMs) });
    if (!res.ok) return null;
    return (await res.json()) as unknown;
  })();
  // 超时先返回后，迟到的网络错误不应变成未处理拒绝。
  request.catch(() => undefined);
  try {
    return await Promise.race([request, timeoutPromise]);
  } catch {
    return null;
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

/**
 * 经纬度 → 省 / 市 / 区县 / label。
 * 先 Nominatim（遵守使用条款：明确的 User-Agent + Accept + 超时），失败降级 BigDataCloud；
 * 两源都失败或都解析不出任何行政区时抛 `Error('reverse geocode failed')`；成功结果写入缓存。
 */
export async function reverseGeocode(
  lat: number,
  lng: number,
  opts: { fetchImpl?: typeof fetch; timeoutMs?: number } = {},
): Promise<ReverseGeoResult> {
  const fetchImpl = opts.fetchImpl ?? fetch;
  const requestedTimeout = opts.timeoutMs;
  const timeoutMs =
    typeof requestedTimeout === 'number' && Number.isFinite(requestedTimeout) && requestedTimeout > 0
      ? Math.floor(requestedTimeout)
      : DEFAULT_TIMEOUT_MS;

  const key = geoCacheKey(lat, lng);
  const cached = readGeoCache(key);
  if (cached) return cached;

  const latParam = encodeURIComponent(String(lat));
  const lngParam = encodeURIComponent(String(lng));

  // 1) Nominatim（OpenStreetMap 使用条款要求可识别的 User-Agent 与 Accept）
  try {
    const nominatimUrl = `${NOMINATIM_ENDPOINT}?format=jsonv2&lat=${latParam}&lon=${lngParam}&accept-language=zh-CN&zoom=14`;
    const json = await fetchJsonWithTimeout(
      nominatimUrl,
      { 'User-Agent': NOMINATIM_USER_AGENT, Accept: 'application/json' },
      fetchImpl,
      timeoutMs,
    );
    const parsed = parseNominatim(json);
    if (parsed) {
      const result: ReverseGeoResult = {
        ok: true,
        province: parsed.province,
        city: parsed.city,
        district: parsed.district,
        label: formatGeoLabel(parsed.province, parsed.city, parsed.district),
        source: 'nominatim',
      };
      writeGeoCache(key, result);
      return { ...result };
    }
  } catch {
    // 降级到 BigDataCloud
  }

  // 2) BigDataCloud（免 key）
  try {
    const bigDataCloudUrl = `${BIGDATACLOUD_ENDPOINT}?latitude=${latParam}&longitude=${lngParam}&localityLanguage=zh`;
    const json = await fetchJsonWithTimeout(
      bigDataCloudUrl,
      { Accept: 'application/json' },
      fetchImpl,
      timeoutMs,
    );
    const parsed = parseBigDataCloud(json);
    if (parsed) {
      const result: ReverseGeoResult = {
        ok: true,
        province: parsed.province,
        city: parsed.city,
        district: parsed.district,
        label: formatGeoLabel(parsed.province, parsed.city, parsed.district),
        source: 'bigdatacloud',
      };
      writeGeoCache(key, result);
      return { ...result };
    }
  } catch {
    // 两源均失败，统一抛错
  }

  throw new Error('reverse geocode failed');
}
