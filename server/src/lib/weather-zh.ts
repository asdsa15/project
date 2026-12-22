/**
 * 天气描述中文归一化（v1.9）：
 * - wttr.in 对部分天气（如 Smoky haze）不返回 lang_zh，旧逻辑回退英文原文，客户端会直出英文；
 * - 本模块提供纯函数 English → 中文映射（精确表 + 关键词兜底），保证接口 100% 中文；
 * - 已是纯中文的描述原样保留；未知英文短语回退「未知」，绝不返回含 ASCII 字母的原文。
 */

const ASCII_LETTER_RE = /[A-Za-z]/;

/** wttr.in weatherDesc 常见英文短语 → 中文（key 为小写归一后的短语） */
const WEATHER_ZH_EXACT: Readonly<Record<string, string>> = {
  // 晴 / 云 / 阴
  sunny: '晴',
  clear: '晴',
  fair: '晴',
  'partly cloudy': '多云',
  cloudy: '多云',
  overcast: '阴',
  // 雾 / 霾
  mist: '薄雾',
  fog: '雾',
  'freezing fog': '冻雾',
  haze: '霾',
  'smoky haze': '烟霾',
  smoke: '烟霾',
  smoky: '烟霾',
  smog: '雾霾',
  // 毛毛雨 / 雨
  'patchy light drizzle': '局部毛毛雨',
  'light drizzle': '毛毛雨',
  drizzle: '小雨',
  'freezing drizzle': '冻毛毛雨',
  'heavy freezing drizzle': '强冻毛毛雨',
  'patchy freezing drizzle possible': '局部冻毛毛雨',
  'patchy rain possible': '局部有雨',
  'patchy rain nearby': '局部有雨',
  'patchy light rain': '局部小雨',
  'light rain': '小雨',
  'moderate rain at times': '间歇中雨',
  'moderate rain': '中雨',
  'heavy rain at times': '间歇大雨',
  'heavy rain': '大雨',
  rain: '雨',
  'light freezing rain': '冻雨',
  'moderate or heavy freezing rain': '强冻雨',
  'freezing rain': '冻雨',
  'light rain shower': '阵雨',
  'moderate or heavy rain shower': '中到大雨',
  'torrential rain shower': '暴雨',
  'rain shower': '阵雨',
  // 雷
  'patchy light rain with thunder': '雷阵雨',
  'moderate or heavy rain with thunder': '强雷阵雨',
  'thundery outbreaks possible': '雷阵雨',
  'thundery outbreaks in nearby': '雷阵雨',
  'thundery outbreaks': '雷阵雨',
  thunderstorm: '雷暴',
  thunder: '雷暴',
  // 雨夹雪 / 冰粒
  'patchy sleet possible': '局部雨夹雪',
  'light sleet': '雨夹雪',
  'light sleet showers': '阵性雨夹雪',
  'moderate or heavy sleet': '中到大雨夹雪',
  'moderate or heavy sleet showers': '强阵性雨夹雪',
  sleet: '雨夹雪',
  'ice pellets': '冰粒',
  'light showers of ice pellets': '阵性冰粒',
  'moderate or heavy showers of ice pellets': '强阵性冰粒',
  // 雪
  'patchy snow possible': '局部有雪',
  'patchy snow nearby': '局部有雪',
  'patchy snow': '局部有雪',
  'patchy light snow': '局部小雪',
  'light snow': '小雪',
  'moderate snow': '中雪',
  'heavy snow': '大雪',
  'light snow showers': '阵雪',
  'moderate or heavy snow showers': '中到大阵雪',
  snow: '雪',
  blizzard: '暴雪',
  'patchy light snow with thunder': '雷阵雪',
  'moderate or heavy snow with thunder': '强雷阵雪',
};

/** 关键词兜底（按顺序匹配，先具体后宽泛） */
const WEATHER_ZH_KEYWORDS: ReadonlyArray<{ re: RegExp; zh: string }> = [
  { re: /blizzard/, zh: '暴雪' },
  { re: /thunder|storm/, zh: '雷阵雨' },
  { re: /sleet|ice\s*pellet/, zh: '雨夹雪' },
  { re: /snow/, zh: '雪' },
  { re: /drizzle/, zh: '毛毛雨' },
  { re: /shower/, zh: '阵雨' },
  { re: /rain/, zh: '雨' },
  { re: /smoky|smoke|smog/, zh: '烟霾' },
  { re: /haze/, zh: '霾' },
  { re: /freezing\s*fog/, zh: '冻雾' },
  { re: /fog/, zh: '雾' },
  { re: /mist/, zh: '薄雾' },
  { re: /overcast/, zh: '阴' },
  { re: /cloud/, zh: '多云' },
  { re: /sun|clear|fair/, zh: '晴' },
];

/**
 * 天气描述归一化为中文：
 * - 空值 → '未知'；
 * - 不含 ASCII 字母（已是中文/符号）→ 原样返回（保留上游更细的中文描述）；
 * - 英文 → 精确表 → 关键词兜底 → '未知'（绝不把英文原文透出给界面）。
 */
export function toChineseWeatherDesc(desc: string | null | undefined): string {
  const raw = typeof desc === 'string' ? desc.trim().replace(/\s+/g, ' ') : '';
  if (!raw) return '未知';
  if (!ASCII_LETTER_RE.test(raw)) return raw;
  const key = raw
    .toLowerCase()
    .replace(/[_\-/]+/g, ' ')
    .replace(/[.!?,;:~]+$/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (!key) return '未知';
  const exact = WEATHER_ZH_EXACT[key];
  if (exact) return exact;
  for (const rule of WEATHER_ZH_KEYWORDS) {
    if (rule.re.test(key)) return rule.zh;
  }
  return '未知';
}
