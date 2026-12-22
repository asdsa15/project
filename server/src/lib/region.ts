/**
 * 地区名 → 省份 的离线解析（油价按地区定位省份页用）。
 *
 * 支持输入：
 * - 省：四川 / 四川省 / 广西壮族自治区 / Sichuan（大小写不敏感）
 * - 地级市：成都 / 成都市 / Chengdu / 绵阳 / 乐山 / 西安 / Xi'an
 * - 县级市 / 区县：简阳 / 简阳市 / 都江堰 / 金堂县 / 朝阳区（同名区县按省份提示判重）
 * - 无法识别、或同名跨省且无省份提示 → 返回 null，由调用方明确报「未识别地区」，绝不回退到别的省份或全国页。
 */
import {
  PROVINCE_SLUG,
  PROVINCE_NAMES,
  PROVINCE_PINYIN,
  CITY_PINYIN,
  PREFECTURE_PROVINCE_RAW,
  COUNTY_PROVINCE_RAW,
} from './region-data.js';

export type RegionInput = {
  province?: string | null;
  city?: string | null;
  district?: string | null;
};

export type ResolvedOilRegion = {
  /** 省份短名（如「四川」），一定在 PROVINCE_SLUG 里有对应页面 */
  province: string;
  /** 奇游油价省份页 slug（如 sichuan、shanxi-3） */
  slug: string;
  /** 命中来源：province=省级输入；city=市级/县级地名；district=区县名；pinyin=拼音/英文别名 */
  matchedBy: 'province' | 'city' | 'district' | 'pinyin';
  /** 命中时归一出的中文地名（如「成都」「简阳」），便于调试与日志 */
  matchedName?: string;
};

/** 同名区县无省份提示时无法判重；以下常见别称不在行政区划树短名里，做最小补充 */
const EXTRA_PLACE_PROVINCE: Record<string, string> = {
  鄂温克: '内蒙古',
  鄂伦春: '内蒙古',
  达斡尔: '内蒙古',
};

type RawIndex = Map<string, string[]>;

let prefectureIndex: RawIndex | null = null;
let countyIndex: RawIndex | null = null;

function parseRawIndex(raw: string): RawIndex {
  const map: RawIndex = new Map();
  for (const line of raw.split('\n')) {
    const text = line.trim();
    if (!text) continue;
    const sep = text.indexOf(':');
    if (sep <= 0) continue;
    const key = text.slice(0, sep);
    const provinces = text
      .slice(sep + 1)
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean);
    if (key && provinces.length) map.set(key, provinces);
  }
  return map;
}

function getPrefectureIndex(): RawIndex {
  if (!prefectureIndex) prefectureIndex = parseRawIndex(PREFECTURE_PROVINCE_RAW);
  return prefectureIndex;
}

function getCountyIndex(): RawIndex {
  if (!countyIndex) countyIndex = parseRawIndex(COUNTY_PROVINCE_RAW);
  return countyIndex;
}

/** 拼音 / 英文 key 归一：小写、去掉空白与撇号/连字符/点 */
function pinyinKey(input: string): string {
  return input
    .normalize('NFKC')
    .toLowerCase()
    .replace(/[\s'’.\-_]/g, '');
}

let provincePinyinIndex: Map<string, string> | null = null;
let cityPinyinIndex: Map<string, string> | null = null;

function getProvincePinyinIndex(): Map<string, string> {
  if (!provincePinyinIndex) {
    provincePinyinIndex = new Map();
    for (const [k, v] of Object.entries(PROVINCE_PINYIN)) provincePinyinIndex.set(pinyinKey(k), v);
  }
  return provincePinyinIndex;
}

function getCityPinyinIndex(): Map<string, string> {
  if (!cityPinyinIndex) {
    cityPinyinIndex = new Map();
    for (const [k, v] of Object.entries(CITY_PINYIN)) cityPinyinIndex.set(pinyinKey(k), v);
  }
  return cityPinyinIndex;
}

/** 全角转半角并去掉首尾空白与内部空白（「四 川」→「四川」） */
function cleanName(input: string): string {
  return input.normalize('NFKC').trim().replace(/\s+/g, '');
}

let provinceLookup: Map<string, string> | null = null;

function getProvinceLookup(): Map<string, string> {
  if (!provinceLookup) {
    provinceLookup = new Map();
    for (const [full, short] of Object.entries(PROVINCE_NAMES)) {
      provinceLookup.set(full, short);
      provinceLookup.set(short, short);
    }
    for (const short of Object.keys(PROVINCE_SLUG)) provinceLookup.set(short, short);
  }
  return provinceLookup;
}

/** 省级输入归一：四川 / 四川省 / sichuan / 广西壮族自治区 → 短名；不是省级输入返回 null */
export function normalizeProvinceName(input?: string | null): string | null {
  if (typeof input !== 'string') return null;
  const text = input.normalize('NFKC').trim();
  if (!text) return null;
  const compact = cleanName(text);
  const direct = getProvinceLookup().get(compact);
  if (direct) return direct;
  if (/^[a-zA-Z][a-zA-Z\s'’.\-_]*$/.test(text)) {
    const py = getProvincePinyinIndex().get(pinyinKey(text));
    if (py) return py;
  }
  return null;
}

/** 地名的候选写法：原文 + 逐层去行政后缀（成都市→成都、简阳市→简阳、阿坝藏族羌族自治州→阿坝…） */
function placeCandidates(input: string): string[] {
  const raw = cleanName(input);
  const out = new Set<string>();
  if (raw.length >= 2) out.add(raw);
  let cur = raw;
  for (let i = 0; i < 4; i += 1) {
    const next = cur.replace(
      /(特别行政区|自治区|自治州|自治县|自治旗|地区|省|市|区|县|旗)$/u,
      '',
    );
    if (next === cur || next.length < 2) break;
    out.add(next);
    cur = next;
  }
  return [...out];
}

type PlaceHit = { provinces: string[]; level: 'city' | 'county'; name: string };

/**
 * 中文地名（含「X市/X县/X区」全称）→ 候选省份。
 * 先按完整写法查（「朝阳区」→区县索引 北京/吉林，不会被「朝阳」地级市 辽宁 抢走），
 * 再去后缀逐层查；每层先查地级市再查区县。
 */
function lookupChinesePlace(input: string): PlaceHit | null {
  const pref = getPrefectureIndex();
  const county = getCountyIndex();
  for (const cand of placeCandidates(input)) {
    const cityHit = pref.get(cand);
    if (cityHit) return { provinces: cityHit, level: 'city', name: cand };
    const countyHit = county.get(cand);
    if (countyHit) return { provinces: countyHit, level: 'county', name: cand };
    const extra = EXTRA_PLACE_PROVINCE[cand];
    if (extra) return { provinces: [extra], level: 'county', name: cand };
  }
  return null;
}

/**
 * v1.7 分享收回：仅凭一个城市/地名文本推断省份短名。
 * 对齐 app 端 `tripProvinceShort` 的兜底（`_inferProvinceFromCity` → 全国城市索引）：
 * 省级全称/简称/拼音或可在地级市/区县索引中唯一确定省级归属的地名 → 短名；
 * 跨省同名（如「朝阳」「海南」）或无法识别 → null。
 */
export function inferProvinceFromPlaceName(input?: string | null): string | null {
  if (typeof input !== 'string') return null;
  const text = input.trim();
  if (!text) return null;
  const prov = normalizeProvinceName(text);
  if (prov) return prov;
  const hit = lookupChinesePlace(text);
  if (hit) return pickProvince(hit.provinces, null);
  return null;
}

/** 单个地名（省/市/县/拼音）→ 省份短名；同名跨省时用 hint 消歧，hint 也没有则返回 null */
function resolveOneName(input: string, hint: string | null): { province: string; by: ResolvedOilRegion['matchedBy']; name: string } | null {
  const text = input.trim();
  if (!text) return null;
  // 1) 省级（含全称、省份拼音）
  const prov = normalizeProvinceName(text);
  if (prov) return { province: prov, by: 'province', name: prov };
  // 2) 拼音 / 英文城市名
  if (/^[a-zA-Z][a-zA-Z\s'’.\-_]*$/.test(text)) {
    const py = getProvincePinyinIndex().get(pinyinKey(text));
    if (py) return { province: py, by: 'pinyin', name: py };
    const zh = getCityPinyinIndex().get(pinyinKey(text));
    if (zh) {
      const hit = lookupChinesePlace(zh);
      if (hit) {
        const province = pickProvince(hit.provinces, hint);
        if (province) return { province, by: 'pinyin', name: hit.name };
      }
      // 拼音别名指向的中文地名未入索引（理论上不会发生）：放弃，继续后续判断
    }
    return null;
  }
  // 3) 中文地名（地级市 / 县级市 / 区县）
  const hit = lookupChinesePlace(text);
  if (!hit) return null;
  const province = pickProvince(hit.provinces, hint);
  if (!province) return null;
  return { province, by: hit.level === 'city' ? 'city' : 'district', name: hit.name };
}

function pickProvince(candidates: string[], hint: string | null): string | null {
  if (!candidates.length) return null;
  if (candidates.length === 1) return candidates[0] ?? null;
  if (hint && candidates.includes(hint)) return hint;
  // 同名跨省且 hint 不在候选里：若 hint 本身是合法省份，仍以显式省份为准（由调用方保证 hint 合法）
  if (hint) return hint;
  return null;
}

/**
 * 解析油价省份页。
 * 优先级：显式 province（省级或可识别的地名/拼音）→ city → district。
 * 返回 null 表示无法唯一定位到有油价页面的省份（台湾/港澳、未知地名、歧义地名）。
 */
export function resolveOilRegion(input: string | RegionInput, city?: string): ResolvedOilRegion | null {
  const raw: RegionInput = typeof input === 'string' ? { province: input, city } : input;
  const provinceText = typeof raw.province === 'string' ? raw.province.trim() : '';
  const cityText = typeof raw.city === 'string' ? raw.city.trim() : '';
  const districtText = typeof raw.district === 'string' ? raw.district.trim() : '';

  // 显式省份：只接受真正的省级名（含全称/拼音）。先拿到 hint 用于后续同名区县消歧。
  const hintShort = normalizeProvinceName(provinceText);
  // 但如果 province 字段里塞的是城市名（如只传了 province='成都' 或 'Chengdu'），
  // normalizeProvinceName 会返回 null，下面回退按地名解析。
  const hint = hintShort && PROVINCE_SLUG[hintShort] ? hintShort : null;

  if (hintShort) {
    const slug = PROVINCE_SLUG[hintShort];
    // 省级输入明确：有页面即用；港澳台没有页面，返回 null（不回退到别的省份/全国页）
    return slug ? { province: hintShort, slug, matchedBy: 'province', matchedName: hintShort } : null;
  }

  const attempts: Array<{ text: string; prefer: 'city' | 'district' }> = [];
  if (cityText) attempts.push({ text: cityText, prefer: 'city' });
  if (provinceText) attempts.push({ text: provinceText, prefer: 'city' }); // province 字段里是城市/县级名
  if (districtText) attempts.push({ text: districtText, prefer: 'district' });

  for (const attempt of attempts) {
    const hit = resolveOneName(attempt.text, hint);
    if (!hit) continue;
    const slug = PROVINCE_SLUG[hit.province];
    if (!slug) continue;
    return { province: hit.province, slug, matchedBy: hit.by, matchedName: hit.name };
  }
  return null;
}

/** 地区无法定位到省份油价页时抛出；调用方据此给「未获取到该地区油价」，而不是解析全国页 */
export class OilRegionUnresolvedError extends Error {
  constructor(public readonly regionLabel: string) {
    super(`未识别的地区「${regionLabel}」：无法定位到省份油价页面（不会用全国页或其他省份价格代替）`);
    this.name = 'OilRegionUnresolvedError';
  }
}

/** 给错误信息用的地区展示名（只用于提示，不参与定位） */
export function describeRegionInput(raw: RegionInput): string {
  const parts = [raw.province, raw.city, raw.district]
    .map((s) => (typeof s === 'string' ? s.trim() : ''))
    .filter(Boolean);
  const dedup: string[] = [];
  for (const p of parts) if (!dedup.includes(p)) dedup.push(p);
  return dedup.join(' ') || '未知地区';
}
