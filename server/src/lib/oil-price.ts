/**
 * 油价多源抓取 + 静态兜底 + 调价窗口估算（v1.6）
 *
 * 数据源（均无需 API key，公开页面）：
 *   1. qiyoujiage  奇游油价网 省份页（原有来源，保持完全兼容）
 *   2. youjiacha   油价查 youjiacha.com 省份页（92/95/98/0 号齐全，带更新时间与下次调价提示）
 *   3. xiaoxiongyouhao 小熊油耗 省份页（92/95/0 号，带日期与下次调价提示；不含 98 号）
 * 任一源成功即返回；全部失败返回内置兜底参考价：
 *   source='static'，source_kind='static'，stale=true，updated_at=静态数据参考日期，绝不伪装实时。
 *
 * 调价窗口：国内成品油「10 个工作日一调」，本模块提供可配置的估算
 * （intervalWorkdays / holidays / knownWindows / anchorDate），并优先采用来源页面提示的
 * 下次调价日；一律标记 estimate 并在 note 中说明「估算，以发改委公告为准」。
 *
 * 注意：本文件只以 `import type` 引用 briefing-sources.ts，运行时不产生循环依赖。
 */
import type { OilFetchDeps, RawHtmlResponse, RawOilPrice } from './briefing-sources.js';

export type LiveOilSourceName = 'qiyoujiage' | 'youjiacha' | 'xiaoxiongyouhao';
export type OilSourceName = LiveOilSourceName | 'static';

/** 实时源尝试顺序（失败按顺序降级） */
export const OIL_LIVE_SOURCES: readonly LiveOilSourceName[] = ['qiyoujiage', 'youjiacha', 'xiaoxiongyouhao'];

export const OIL_SOURCE_LABELS: Record<OilSourceName, string> = {
  qiyoujiage: '奇游油价网',
  youjiacha: '油价查',
  xiaoxiongyouhao: '小熊油耗',
  static: '内置兜底参考价（非实时）',
};

/** 静态兜底数据的参考日期（来源：youjiacha 全国 31 省挂牌价，各省最后调价日 2026-12-11） */
export const OIL_STATIC_AS_OF = '2026-12-11';

const OIL_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

/** 默认单源超时（毫秒） */
export const OIL_SOURCE_TIMEOUT_MS = 8_000;

/** 省份 → 省级挂牌价 [92, 95, 98, 0]（元/升），内置兜底用；数据截至 OIL_STATIC_AS_OF */
const STATIC_PROVINCE_PRICES: Record<string, readonly [number, number, number, number]> = {
  北京: [8.02, 8.54, 10.04, 7.74],
  天津: [8.01, 8.46, 9.96, 7.69],
  河北: [8.01, 8.46, 9.28, 7.69],
  山西: [7.96, 8.6, 9.78, 7.76],
  内蒙古: [8.02, 8.52, 9.31, 7.54],
  辽宁: [8.08, 8.64, 9.47, 7.58],
  吉林: [7.98, 8.61, 9.38, 7.6],
  黑龙江: [8.05, 8.59, 9.74, 7.53],
  上海: [7.98, 8.49, 10.49, 7.67],
  江苏: [7.99, 8.49, 10.56, 7.65],
  浙江: [7.99, 8.49, 9.99, 7.67],
  安徽: [7.97, 8.52, 10.02, 7.73],
  福建: [7.98, 8.52, 10.02, 7.68],
  江西: [7.98, 8.56, 10.06, 7.74],
  山东: [7.98, 8.56, 9.56, 7.6],
  河南: [8.02, 8.57, 9.82, 7.67],
  湖北: [8.03, 8.59, 10.39, 7.68],
  湖南: [7.96, 8.47, 9.67, 7.76],
  广东: [8.04, 8.71, 10.71, 7.69],
  广西: [8.07, 8.72, 10.0, 7.74],
  海南: [9.13, 9.7, 10.7, 7.77],
  重庆: [8.08, 8.53, 10.31, 7.75],
  四川: [8.11, 8.67, 9.89, 7.73],
  贵州: [8.15, 8.61, 9.61, 7.79],
  云南: [8.16, 8.76, 9.44, 7.76],
  西藏: [8.89, 9.4, 10.48, 8.22],
  陕西: [7.9, 8.35, 9.54, 7.58],
  甘肃: [8.02, 8.56, 9.13, 7.59],
  青海: [7.97, 8.55, 9.31, 7.61],
  宁夏: [7.91, 8.36, 9.54, 7.57],
  新疆: [7.82, 8.36, 9.49, 7.46],
};

/** 省份简称 → 全称（小熊油耗页面参数需要全称） */
const PROVINCE_FULL_NAMES: Record<string, string> = {
  北京: '北京市',
  天津: '天津市',
  上海: '上海市',
  重庆: '重庆市',
  河北: '河北省',
  山西: '山西省',
  辽宁: '辽宁省',
  吉林: '吉林省',
  黑龙江: '黑龙江省',
  江苏: '江苏省',
  浙江: '浙江省',
  安徽: '安徽省',
  福建: '福建省',
  江西: '江西省',
  山东: '山东省',
  河南: '河南省',
  湖北: '湖北省',
  湖南: '湖南省',
  广东: '广东省',
  海南: '海南省',
  四川: '四川省',
  贵州: '贵州省',
  云南: '云南省',
  陕西: '陕西省',
  甘肃: '甘肃省',
  青海: '青海省',
  台湾: '台湾省',
  内蒙古: '内蒙古自治区',
  广西: '广西壮族自治区',
  西藏: '西藏自治区',
  宁夏: '宁夏回族自治区',
  新疆: '新疆维吾尔自治区',
  香港: '香港特别行政区',
  澳门: '澳门特别行政区',
};

/** 省份简称 → 油价查 slug（标准拼音；山西 shanxi / 陕西 shaanxi） */
const YOUJIACHA_SLUGS: Record<string, string> = {
  北京: 'beijing',
  天津: 'tianjin',
  河北: 'hebei',
  山西: 'shanxi',
  内蒙古: 'neimenggu',
  辽宁: 'liaoning',
  吉林: 'jilin',
  黑龙江: 'heilongjiang',
  上海: 'shanghai',
  江苏: 'jiangsu',
  浙江: 'zhejiang',
  安徽: 'anhui',
  福建: 'fujian',
  江西: 'jiangxi',
  山东: 'shandong',
  河南: 'henan',
  湖北: 'hubei',
  湖南: 'hunan',
  广东: 'guangdong',
  广西: 'guangxi',
  海南: 'hainan',
  重庆: 'chongqing',
  四川: 'sichuan',
  贵州: 'guizhou',
  云南: 'yunnan',
  西藏: 'xizang',
  陕西: 'shaanxi',
  甘肃: 'gansu',
  青海: 'qinghai',
  宁夏: 'ningxia',
  新疆: 'xinjiang',
};

export interface OilFetchAttempt {
  name: string;
  label: string;
  url: string | null;
  ok: boolean;
  error?: string;
  ms: number;
}

/** fetchOilPrice / fetchOilPriceWithFallback 的返回：兼容 RawOilPrice，并附加来源元信息 */
export interface OilPriceResult extends RawOilPrice {
  /** 实际提供数据的源：qiyoujiage / youjiacha / xiaoxiongyouhao / static */
  source_name: OilSourceName;
  source_label: string;
  /** live = 实时抓取成功；static = 全部实时源失败后的内置兜底 */
  source_kind: 'live' | 'static';
  /** 数据在来源处的时间（ISO 8601；静态兜底为参考日期）；来源未标注时为本次抓取时间 */
  updated_at: string;
  /** 本次抓取完成时间（ISO 8601） */
  fetched_at: string;
  /** 仅静态兜底为 true：数据不是实时价，前端必须明示 */
  stale: boolean;
  /** 是否走了兜底 */
  fallback: boolean;
  /** 按顺序尝试过的每个源（成功/失败原因/耗时） */
  attempts: OilFetchAttempt[];
  /** 来源页面提示的下次调价「生效日」YYYY-MM-DD（非官方公告，仅供估算参考；无则 null） */
  next_adjust_hint?: string | null;
  /** 来源页面提示原文（如「12月24日24时」） */
  next_adjust_cue?: string | null;
}

/** 只带结构性字段的最小地区入参（与 region.ts 的 OilRegion 兼容） */
export type OilRegionLike = { province: string; slug: string };

/* ============================================================================
 * HTML / 文本小工具
 * ========================================================================== */

/** 按 content-type / meta charset 解码 HTML 字节（GBK/GB2312 统一按 GB18030 解；错标 UTF-8 时严格解码失败后回退） */
export function decodeOilHtml(bytes: Uint8Array, contentType = ''): string {
  const head = new TextDecoder('latin1').decode(bytes.subarray(0, 4096));
  const metaMatch = /<meta[^>]+charset\s*=\s*["']?\s*([\w-]+)/i.exec(head);
  const ctMatch = /charset\s*=\s*["']?\s*([\w-]+)/i.exec(contentType || '');
  const declared = (ctMatch?.[1] ?? metaMatch?.[1] ?? '').toLowerCase();
  const tryDecode = (enc: string, fatal: boolean): string | null => {
    try {
      return new TextDecoder(enc, { fatal }).decode(bytes);
    } catch {
      return null;
    }
  };
  if (/gb2312|gbk|gb18030|x-gbk/.test(declared)) {
    return tryDecode('gb18030', false) ?? new TextDecoder('utf-8').decode(bytes);
  }
  // 未声明或声明 utf-8：先严格 UTF-8；失败（如被 CDN 错标的 GBK 页）回退 GB18030
  const strictUtf8 = tryDecode('utf-8', true);
  if (strictUtf8 !== null) return strictUtf8;
  return tryDecode('gb18030', false) ?? new TextDecoder('utf-8').decode(bytes);
}

function stripHtml(html: string): string {
  return html
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&nbsp;/gi, ' ')
    .replace(/&amp;/gi, '&')
    .replace(/&lt;/gi, '<')
    .replace(/&gt;/gi, '>')
    .replace(/&#\d+;/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function cleanNumberText(s: string): string {
  return s
    .replace(/<[^>]+>/g, ' ')
    .replace(/[↑↓]\s*[\d.]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function parsePriceCell(raw: string): number | null {
  const m = /(\d{1,2}(?:\.\d{1,3})?)/.exec(cleanNumberText(raw));
  if (!m) return null;
  const n = Number(m[1]);
  return Number.isFinite(n) && n >= 3 && n <= 20 ? Math.round(n * 100) / 100 : null;
}

function errMsg(e: unknown): string {
  const raw = e instanceof Error ? e.message : String(e);
  return raw.length > 200 ? `${raw.slice(0, 199)}…` : raw;
}

/* ============================================================================
 * 日期工具（全部按东八区日历日计算，避免服务器时区影响）
 * ========================================================================== */

export type Ymd = { y: number; m: number; d: number };

function pad2(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

function fmtYmd(d: Ymd): string {
  return `${d.y}-${pad2(d.m)}-${pad2(d.d)}`;
}

function parseYmd(s: string | null | undefined): Ymd | null {
  const m = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(String(s ?? '').trim());
  if (!m) return null;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  const probe = new Date(Date.UTC(y, mo - 1, d));
  if (probe.getUTCFullYear() !== y || probe.getUTCMonth() !== mo - 1 || probe.getUTCDate() !== d) return null;
  return { y, m: mo, d };
}

function ymdToUtcMs(d: Ymd): number {
  return Date.UTC(d.y, d.m - 1, d.d);
}

function utcMsToYmd(ms: number): Ymd {
  const dt = new Date(ms);
  return { y: dt.getUTCFullYear(), m: dt.getUTCMonth() + 1, d: dt.getUTCDate() };
}

export function addDaysYmd(d: Ymd, days: number): Ymd {
  return utcMsToYmd(ymdToUtcMs(d) + days * 86_400_000);
}

/** 东八区「今天」 */
export function shanghaiToday(now: Date = new Date()): Ymd {
  return utcMsToYmd(now.getTime() + 8 * 3_600_000);
}

/** 东八区某日 00:00:00 的毫秒时间戳 */
function shanghaiMidnightMs(d: Ymd): number {
  return Date.UTC(d.y, d.m - 1, d.d) - 8 * 3_600_000;
}

function isWorkday(d: Ymd, holidays: Set<string>): boolean {
  const wd = new Date(ymdToUtcMs(d)).getUTCDay();
  if (wd === 0 || wd === 6) return false;
  return !holidays.has(fmtYmd(d));
}

/**
 * 从 from 的下一天起，向后数 interval 个工作日，返回第 interval 个工作日的日期。
 * holidays 为 YYYY-MM-DD 的法定节假日（会被跳过）；周末自动跳过。
 */
export function addWorkdays(from: Ymd, interval: number, holidays: Iterable<string> = []): Ymd {
  const set = holidays instanceof Set ? (holidays as Set<string>) : new Set(holidays);
  const n = Math.max(1, Math.floor(interval));
  let cur = from;
  let counted = 0;
  let guard = 0;
  while (counted < n && guard < 4000) {
    guard += 1;
    cur = addDaysYmd(cur, 1);
    if (isWorkday(cur, set)) counted += 1;
  }
  return cur;
}

/* ============================================================================
 * 调价窗口估算（10 个工作日一调，可配置）
 * ========================================================================== */

export interface OilAdjustOptions {
  /** 工作日间隔，默认 10（国内成品油调价窗口） */
  intervalWorkdays?: number;
  /** 法定节假日 YYYY-MM-DD 列表（估算时跳过；未配置则只跳过周末） */
  holidays?: string[];
  /** 已知/官方调价生效日 YYYY-MM-DD 列表：优先于估算采用 */
  knownWindows?: string[];
  /** 上一次调价生效日 YYYY-MM-DD（估算起点；缺省用内置参考日 OIL_STATIC_AS_OF） */
  anchorDate?: string;
  /** 来源页面提示的下次调价生效日 YYYY-MM-DD */
  hintEffectiveDate?: string | null;
}

export interface OilAdjustPlan {
  /** 规则说明 */
  rule: string;
  /** true = 估算（非官方确认）；false = 来自 knownWindows 配置 */
  estimate: boolean;
  /** 下次调价生效日 YYYY-MM-DD（当日 0 时起执行；即前一自然日 24 时） */
  next_adjust_date: string | null;
  /** 调价窗口日（该日 24 时开启，等于生效日前一天） */
  window_date: string | null;
  /** 距生效日的天数（按东八区日历日；0 = 今天生效） */
  days_until: number | null;
  effective_at_iso: string | null;
  source: 'known' | 'hint' | 'estimated' | 'none';
  /** 明确提示：估算、非官方公告 */
  note: string;
}

const ADJUST_RULE = '国内成品油调价窗口：10 个工作日一调（周末与配置节假日不计）';
const ADJUST_DISCLAIMER = '按调价规则估算，非官方公告，实际以国家发改委公布的调价日历为准';

/**
 * 估算下一次国内油价调整窗口。
 * 依次采用：knownWindows（配置的已知生效日）→ hintEffectiveDate（来源页面提示）→ 从 anchorDate
 * 按 intervalWorkdays 个工作日向后滚动估算。返回值始终携带 estimate / note 可供前端明示。
 */
export function estimateNextOilAdjust(now: Date = new Date(), opts: OilAdjustOptions = {}): OilAdjustPlan {
  const interval = Math.min(30, Math.max(1, Math.floor(opts.intervalWorkdays ?? 10)));
  const holidays = new Set((opts.holidays ?? []).filter((h) => parseYmd(h)));
  const today = shanghaiToday(now);
  const todayMs = ymdToUtcMs(today);
  const rule = `国内成品油调价窗口：${interval} 个工作日一调（周末${holidays.size ? '与配置节假日' : ''}不计；估算）`;

  const build = (date: Ymd, source: OilAdjustPlan['source'], estimate: boolean): OilAdjustPlan => {
    const effMs = shanghaiMidnightMs(date);
    const windowDate = addDaysYmd(date, -1);
    const days = Math.round((ymdToUtcMs(date) - todayMs) / 86_400_000);
    let note: string;
    if (source === 'known') {
      note = `取自配置的已知调价窗口（${fmtYmd(date)} 0 时生效，即 ${fmtYmd(windowDate)} 24 时起）；仍建议以发改委公告为准`;
    } else if (source === 'hint') {
      note = `来源页面提示的下次调价日（${fmtYmd(date)} 0 时，即 ${fmtYmd(windowDate)} 24 时窗口开启）；${ADJUST_DISCLAIMER}`;
    } else {
      note = `按「${interval} 个工作日一调」估算，${fmtYmd(date)} 0 时（${fmtYmd(windowDate)} 24 时）窗口开启；${ADJUST_DISCLAIMER}`;
    }
    return {
      rule,
      estimate,
      next_adjust_date: fmtYmd(date),
      window_date: fmtYmd(windowDate),
      days_until: days,
      effective_at_iso: `${fmtYmd(date)}T00:00:00+08:00`,
      source,
      note,
    };
  };

  // 1) 配置的已知窗口：取晚于当前时刻的最小日期
  const known = (opts.knownWindows ?? [])
    .map((s) => parseYmd(s))
    .filter((d): d is Ymd => Boolean(d))
    .filter((d) => shanghaiMidnightMs(d) > now.getTime())
    .sort((a, b) => ymdToUtcMs(a) - ymdToUtcMs(b));
  if (known.length > 0) return build(known[0]!, 'known', false);

  // 2) 来源页面提示的下次调价日（若已过期则忽略，继续估算）
  const hint = parseYmd(opts.hintEffectiveDate ?? null);
  if (hint && shanghaiMidnightMs(hint) > now.getTime()) return build(hint, 'hint', true);

  // 3) 10 工作日滚动估算
  const anchor = parseYmd(opts.anchorDate ?? null) ?? parseYmd(OIL_STATIC_AS_OF)!;
  const anchorMs = shanghaiMidnightMs(anchor);
  if (anchorMs > now.getTime()) {
    // 参考起点晚于当前时间（异常配置）：不猜，返回空计划
    return {
      rule,
      estimate: true,
      next_adjust_date: null,
      window_date: null,
      days_until: null,
      effective_at_iso: null,
      source: 'none',
      note: `估算起点（${fmtYmd(anchor)}）晚于当前时间，无法估算；${ADJUST_DISCLAIMER}`,
    };
  }
  let cursor = anchor;
  let next = addWorkdays(cursor, interval, holidays);
  let guard = 0;
  while (shanghaiMidnightMs(next) <= now.getTime() && guard < 600) {
    guard += 1;
    cursor = next;
    next = addWorkdays(cursor, interval, holidays);
  }
  return build(next, 'estimated', true);
}

/** 把来源页面的下次调价提示（如「12月24日」「12-25」）解析成生效日；解析失败返回 null */
export function parseAdjustHint(
  raw: string | null | undefined,
  now: Date = new Date(),
  mode: 'effective' | 'window-opens-24' = 'effective',
): { effective_date: string; cue: string } | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  const m = /^(?:(\d{4})\s*年\s*)?(\d{1,2})\s*(?:月|-|\/)\s*(\d{1,2})\s*(?:日|号)?/.exec(s);
  if (!m) return null;
  const mo = Number(m[2]);
  const da = Number(m[3]);
  if (mo < 1 || mo > 12 || da < 1 || da > 31) return null;
  const today = shanghaiToday(now);
  let y = m[1] ? Number(m[1]) : today.y;
  let cand = parseYmd(`${y}-${mo}-${da}`);
  if (!cand) return null;
  if (!m[1] && ymdToUtcMs(cand) < ymdToUtcMs(today)) {
    y += 1;
    cand = parseYmd(`${y}-${mo}-${da}`);
    if (!cand) return null;
  }
  const effective = mode === 'window-opens-24' ? addDaysYmd(cand, 1) : cand;
  return {
    effective_date: fmtYmd(effective),
    cue: mode === 'window-opens-24' ? `${mo}月${da}日24时` : `${mo}月${da}日`,
  };
}

/* ============================================================================
 * 抓取器：默认网络实现 + 测试注入
 * ========================================================================== */

async function defaultFetchBuffer(url: string, timeoutMs = OIL_SOURCE_TIMEOUT_MS): Promise<RawHtmlResponse> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: {
        'User-Agent': OIL_UA,
        Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9',
      },
      redirect: 'follow',
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    return { bytes: new Uint8Array(await res.arrayBuffer()), contentType: res.headers.get('content-type') || '' };
  } finally {
    clearTimeout(timer);
  }
}

/** 按源取已解码文本：奇游沿用 fetchBuffer 优先；其余源 fetchText 优先；都没注入时走真实网络 */
async function sourceText(
  url: string,
  deps: OilFetchDeps,
  timeoutMs: number,
  preferBuffer: boolean,
): Promise<string> {
  if (preferBuffer && deps.fetchBuffer) {
    const r = await deps.fetchBuffer(url, timeoutMs);
    return decodeOilHtml(r.bytes, r.contentType);
  }
  if (deps.fetchText) return deps.fetchText(url, timeoutMs);
  if (deps.fetchBuffer) {
    const r = await deps.fetchBuffer(url, timeoutMs);
    return decodeOilHtml(r.bytes, r.contentType);
  }
  const r = await defaultFetchBuffer(url, timeoutMs);
  return decodeOilHtml(r.bytes, r.contentType);
}

type SourceOutcome = {
  url: string;
  rawText: string;
  updated_at: string | null;
  next_adjust_hint: string | null;
  next_adjust_cue: string | null;
};

/* ---------------------------------------------------------------------------
 * 源 1：奇游油价网（原有来源，页面文本与校验规则保持不变）
 * ------------------------------------------------------------------------- */

async function fetchFromQiyoujiage(region: OilRegionLike, deps: OilFetchDeps, timeoutMs: number, now: Date): Promise<SourceOutcome> {
  const url = `http://www.qiyoujiage.com/${region.slug}.shtml`;
  const text = await sourceText(url, deps, timeoutMs, true);
  const pageText = stripHtml(text);
  if (!pageText || pageText.length < 40) throw new Error('油价页面内容为空');
  if (!pageText.includes(region.province)) {
    throw new Error(`油价页面内容与目标地区（${region.province}）不符`);
  }
  // 页面常见「下次油价12月24日24时调整」→ 12月25日 0 时生效
  let hint: { effective_date: string; cue: string } | null = null;
  const hm = /下次(?:油价|调价)[^。；]{0,24}?(\d{1,2})\s*月\s*(\d{1,2})\s*(?:日|号)?\s*(24\s*时|24\s*点|0?0[:：]00|0\s*点|零时)?/.exec(pageText);
  if (hm) {
    const opensAt24 = Boolean(hm[3] && /24/.test(hm[3]));
    hint = parseAdjustHint(`${hm[1]}月${hm[2]}日`, now, opensAt24 ? 'window-opens-24' : 'effective');
  }
  return {
    url,
    rawText: pageText.slice(0, 2500),
    updated_at: now.toISOString(),
    next_adjust_hint: hint?.effective_date ?? null,
    next_adjust_cue: hint?.cue ?? null,
  };
}

/* ---------------------------------------------------------------------------
 * 源 2：油价查 youjiacha.com（省份页历史表：表头映射 92/95/98/0）
 * ------------------------------------------------------------------------- */

function extractTable(html: string, mustInclude: string): string | null {
  const tables = html.match(/<table[\s\S]*?<\/table>/gi) ?? [];
  for (const t of tables) if (t.includes(mustInclude)) return t;
  return null;
}

function headerGradeIndex(headers: string[], prefix: string, kind: '汽油' | '柴油'): number {
  return headers.findIndex((h) => new RegExp(`^${prefix}\\s*[#号]`).test(h) && h.includes(kind));
}

function parseYoujiachaPage(html: string, region: OilRegionLike, now: Date): SourceOutcome {
  const fullName = PROVINCE_FULL_NAMES[region.province] ?? `${region.province}省`;
  if (!html.includes(fullName) && !html.includes(region.province)) {
    throw new Error(`油价查页面与目标地区（${region.province}）不符`);
  }
  const table = extractTable(html, 'historyBody');
  if (!table) throw new Error('油价查页面未找到价格表');
  const thead = /<thead[^>]*>([\s\S]*?)<\/thead>/i.exec(table)?.[1] ?? '';
  const headers = [...thead.matchAll(/<th[^>]*>([\s\S]*?)<\/th>/gi)].map((m) => stripHtml(m[1] ?? ''));
  const row = /<tbody[^>]*id=["']historyBody["'][^>]*>([\s\S]*?)<\/tbody>/i.exec(table)?.[1] ?? '';
  const firstRow = /<tr[^>]*>([\s\S]*?)<\/tr>/i.exec(row)?.[1];
  if (!firstRow) throw new Error('油价查价格表为空');
  const cells = [...firstRow.matchAll(/<td[^>]*>([\s\S]*?)<\/td>/gi)].map((m) => m[1] ?? '');
  if (cells.length < 3) throw new Error('油价查价格表列数不足');
  const val = (idx: number): number | null => (idx > 0 && idx < cells.length ? parsePriceCell(cells[idx]!) : null);
  const i92 = headerGradeIndex(headers, '92', '汽油');
  const i95 = headerGradeIndex(headers, '95', '汽油');
  const i98 = headerGradeIndex(headers, '98', '汽油');
  const i0 = headerGradeIndex(headers, '0', '柴油');
  const p92 = val(i92);
  const p95 = val(i95);
  const p98 = val(i98);
  const p0 = val(i0);
  if (p92 === null && p95 === null && p98 === null && p0 === null) {
    throw new Error('油价查价格表未解析出有效价格');
  }
  const parts: string[] = [];
  if (p92 !== null) parts.push(`92#汽油 ${p92.toFixed(2)}元/升`);
  if (p95 !== null) parts.push(`95#汽油 ${p95.toFixed(2)}元/升`);
  if (p98 !== null) parts.push(`98#汽油 ${p98.toFixed(2)}元/升`);
  if (p0 !== null) parts.push(`0#柴油 ${p0.toFixed(2)}元/升`);
  if (parts.length === 0) throw new Error('油价查价格表无有效价格');

  // 更新时间：<span>更新时间：<strong id="updateTime">2026-12-11 17:35</strong></span>
  let updatedAt: string | null = null;
  const um = /更新时间\s*[：:]?\s*(?:<[^>]+>\s*)*(\d{4}-\d{1,2}-\d{1,2})(?:\s+(\d{1,2}):(\d{2}))?/.exec(html);
  if (um) {
    const d = parseYmd(um[1]!.replace(/\//g, '-'));
    if (d) updatedAt = `${fmtYmd(d)}T${pad2(Number(um[2] ?? 0))}:${pad2(Number(um[3] ?? 0))}:00+08:00`;
  }
  // 下次调价：页面给的是「窗口日」（12月24日，24时开启）→ 生效日为次日
  const plain = stripHtml(html);
  const nm = /下次调价\s*[：:]?\s*(?:(\d{4})\s*年\s*)?(\d{1,2})\s*(?:月|-|\/)\s*(\d{1,2})\s*(?:日|号)?/.exec(plain);
  const hint = nm ? parseAdjustHint(nm[0].replace(/^下次调价\s*[：:]?\s*/, ''), now, 'window-opens-24') : null;
  return {
    url: '',
    rawText: `油价查 ${fullName}成品油价格：${parts.join('、')}`,
    updated_at: updatedAt,
    next_adjust_hint: hint?.effective_date ?? null,
    next_adjust_cue: hint?.cue ?? null,
  };
}

async function fetchFromYoujiacha(region: OilRegionLike, deps: OilFetchDeps, timeoutMs: number, now: Date): Promise<SourceOutcome> {
  const slug = YOUJIACHA_SLUGS[region.province] ?? region.slug;
  const url = `https://www.youjiacha.com/youjia/${slug}/`;
  const html = await sourceText(url, deps, timeoutMs, false);
  const parsed = parseYoujiachaPage(html, region, now);
  return { ...parsed, url };
}

/* ---------------------------------------------------------------------------
 * 源 3：小熊油耗 xiaoxiongyouhao.com（省份页：92/95/0，不含 98）
 * ------------------------------------------------------------------------- */

function parseXiaoxiongPage(html: string, region: OilRegionLike, now: Date): SourceOutcome {
  const fullName = PROVINCE_FULL_NAMES[region.province] ?? `${region.province}省`;
  const table = extractTable(html, 'price-table');
  if (!table) {
    if (html.includes(region.province)) throw new Error('小熊油耗页面未找到价格表');
    throw new Error(`小熊油耗页面与目标地区（${region.province}）不符`);
  }
  const thead = /<thead[^>]*>([\s\S]*?)<\/thead>/i.exec(table)?.[1] ?? '';
  const headers = [...thead.matchAll(/<th[^>]*>([\s\S]*?)<\/th>/gi)].map((m) => stripHtml(m[1] ?? ''));
  const rows = [...table.matchAll(/<tr[^>]*>([\s\S]*?)<\/tr>/gi)].map((m) => m[1] ?? '');
  const targetRow = rows.find((r) => r.includes(`province=${fullName}`) || r.includes(`>${fullName}</a>`) || r.includes(`>${fullName}<`));
  if (!targetRow) throw new Error(`小熊油耗价格表未找到 ${fullName}`);
  const tds = [...targetRow.matchAll(/<td[^>]*>([\s\S]*?)<\/td>/gi)].map((m) => m[1] ?? '');
  if (tds.length < 2) throw new Error('小熊油耗价格表行数据不足');
  const headerIdx = (re: RegExp): number => headers.findIndex((h) => re.test(h));
  const i92 = headerIdx(/^92/);
  const i95 = headerIdx(/^95/);
  const i0 = headerIdx(/^0\s*[#号]?\s*柴油/);
  const cellAt = (idx: number): number | null => (idx > 0 && idx < tds.length ? parsePriceCell(tds[idx]!) : null);
  // 行内 td[0] 是地区名，与表头 th 索引一一对应
  const p92 = cellAt(i92);
  const p95 = cellAt(i95);
  const p0 = cellAt(i0);
  if (p92 === null && p95 === null && p0 === null) throw new Error('小熊油耗价格表未解析出有效价格');
  const parts: string[] = [];
  if (p92 !== null) parts.push(`92#汽油 ${p92.toFixed(2)}元/升`);
  if (p95 !== null) parts.push(`95#汽油 ${p95.toFixed(2)}元/升`);
  if (p0 !== null) parts.push(`0#柴油 ${p0.toFixed(2)}元/升`);

  let updatedAt: string | null = null;
  const dm = /<title[^>]*>[\s\S]*?(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*日/.exec(html);
  if (dm) {
    const d = parseYmd(`${dm[1]}-${dm[2]}-${dm[3]}`);
    if (d) updatedAt = `${fmtYmd(d)}T00:00:00+08:00`;
  }
  const plain = stripHtml(html);
  const nm = /下次调价\s*[：:]?\s*(?:(\d{4})\s*年\s*)?(\d{1,2})\s*(?:月|-|\/)\s*(\d{1,2})\s*(?:日|号)?/.exec(plain);
  // 小熊油耗直接给「下次调价 12-25」（生效日）
  const hint = nm ? parseAdjustHint(nm[0].replace(/^下次调价\s*[：:]?\s*/, ''), now, 'effective') : null;
  return {
    url: '',
    rawText: `小熊油耗 ${fullName}油价：${parts.join('、')}（该来源未提供98号汽油报价）`,
    updated_at: updatedAt,
    next_adjust_hint: hint?.effective_date ?? null,
    next_adjust_cue: hint?.cue ?? null,
  };
}

async function fetchFromXiaoxiong(region: OilRegionLike, deps: OilFetchDeps, timeoutMs: number, now: Date): Promise<SourceOutcome> {
  const fullName = PROVINCE_FULL_NAMES[region.province] ?? `${region.province}省`;
  const url = `https://www.xiaoxiongyouhao.com/fprice/proilprice.php?province=${encodeURIComponent(fullName)}`;
  const html = await sourceText(url, deps, timeoutMs, false);
  const parsed = parseXiaoxiongPage(html, region, now);
  return { ...parsed, url };
}

/* ============================================================================
 * 静态兜底
 * ========================================================================== */

/** 构造内置静态兜底结果（export 供测试与离线场景直接使用） */
export function buildStaticOilFallback(
  province: string,
  attempts: OilFetchAttempt[] = [],
  now: Date = new Date(),
): OilPriceResult {
  const short = Object.keys(STATIC_PROVINCE_PRICES).find((k) => province === k || province.startsWith(k)) ?? '';
  const prices = STATIC_PROVINCE_PRICES[short] ?? STATIC_PROVINCE_PRICES['北京']!;
  const label = short || '全国参考';
  const rawText =
    `内置兜底参考价（非实时，数据截至 ${OIL_STATIC_AS_OF}，${label}）：` +
    `92#汽油 ${prices[0].toFixed(2)}元/升、95#汽油 ${prices[1].toFixed(2)}元/升、` +
    `98#汽油 ${prices[2].toFixed(2)}元/升、0#柴油 ${prices[3].toFixed(2)}元/升`;
  return {
    province: short || province,
    rawText,
    source: 'static',
    isNational: false,
    source_name: 'static',
    source_label: OIL_SOURCE_LABELS.static,
    source_kind: 'static',
    updated_at: `${OIL_STATIC_AS_OF}T00:00:00+08:00`,
    fetched_at: now.toISOString(),
    stale: true,
    fallback: true,
    attempts,
    next_adjust_hint: null,
    next_adjust_cue: null,
  };
}

/* ============================================================================
 * 多源编排
 * ========================================================================== */

const SOURCE_FETCHERS: Record<
  LiveOilSourceName,
  (region: OilRegionLike, deps: OilFetchDeps, timeoutMs: number, now: Date) => Promise<SourceOutcome>
> = {
  qiyoujiage: fetchFromQiyoujiage,
  youjiacha: fetchFromYoujiacha,
  xiaoxiongyouhao: fetchFromXiaoxiong,
};

export interface OilMultiOptions {
  /** 单源超时毫秒，默认 OIL_SOURCE_TIMEOUT_MS */
  timeoutMs?: number;
  /** 只尝试这些实时源（默认全部，按 OIL_LIVE_SOURCES 顺序）；设 [] 直接走静态兜底 */
  sources?: LiveOilSourceName[];
  /** 是否允许静态兜底，默认 true */
  allowStatic?: boolean;
}

/**
 * 按顺序尝试多个实时源；任一成功即返回（stale=false, source_kind='live'）。
 * 全部失败且 allowStatic !== false：返回内置静态兜底（source='static', stale=true）。
 * allowStatic === false 且全部失败：抛出最后一个错误。
 */
export async function fetchOilPriceWithFallback(
  region: OilRegionLike,
  deps: OilFetchDeps = {},
  opts: OilMultiOptions = {},
  now: Date = new Date(),
): Promise<OilPriceResult> {
  const timeoutMs = opts.timeoutMs ?? OIL_SOURCE_TIMEOUT_MS;
  const order = (opts.sources ?? [...OIL_LIVE_SOURCES]).filter((n) => (OIL_LIVE_SOURCES as readonly string[]).includes(n));
  const attempts: OilFetchAttempt[] = [];
  let lastErr: unknown = null;
  for (const name of order) {
    const startedAt = Date.now();
    try {
      const out = await SOURCE_FETCHERS[name](region, deps, timeoutMs, now);
      attempts.push({ name, label: OIL_SOURCE_LABELS[name], url: out.url, ok: true, ms: Date.now() - startedAt });
      return {
        province: region.province,
        rawText: out.rawText,
        source: out.url,
        pageUrl: out.url,
        isNational: false,
        source_name: name,
        source_label: OIL_SOURCE_LABELS[name],
        source_kind: 'live',
        updated_at: out.updated_at ?? now.toISOString(),
        fetched_at: now.toISOString(),
        stale: false,
        fallback: false,
        attempts,
        next_adjust_hint: out.next_adjust_hint,
        next_adjust_cue: out.next_adjust_cue,
      };
    } catch (e) {
      lastErr = e;
      attempts.push({
        name,
        label: OIL_SOURCE_LABELS[name],
        url: null,
        ok: false,
        error: errMsg(e),
        ms: Date.now() - startedAt,
      });
    }
  }
  if (opts.allowStatic === false) {
    throw lastErr instanceof Error ? lastErr : new Error('全部油价来源均不可用');
  }
  return buildStaticOilFallback(region.province, attempts, now);
}

/** 从原始抓取结果中取来源元信息（供 briefing.ts 映射到 OilPriceInfo，兼容旧/mock 对象） */
export function oilSourceMeta(oil: RawOilPrice | null | undefined): {
  source_name: string | null;
  source_label: string | null;
  source_kind: 'live' | 'static' | null;
  updated_at: string | null;
  fetched_at: string | null;
  stale: boolean;
  fallback: boolean;
  next_adjust_hint: string | null;
  next_adjust_cue: string | null;
} {
  if (!oil) {
    return {
      source_name: null,
      source_label: null,
      source_kind: null,
      updated_at: null,
      fetched_at: null,
      stale: false,
      fallback: false,
      next_adjust_hint: null,
      next_adjust_cue: null,
    };
  }
  const raw = oil as Partial<OilPriceResult>;
  const isStatic = raw.source_kind === 'static' || oil.source === 'static';
  const name = raw.source_name ?? (isStatic ? 'static' : null);
  return {
    source_name: name,
    source_label: raw.source_label ?? (name ? (OIL_SOURCE_LABELS[name as OilSourceName] ?? name) : null),
    source_kind: raw.source_kind ?? (isStatic ? 'static' : oil.source ? 'live' : null),
    updated_at: raw.updated_at ?? null,
    fetched_at: raw.fetched_at ?? null,
    stale: raw.stale === true || isStatic,
    fallback: raw.fallback === true || isStatic,
    next_adjust_hint: raw.next_adjust_hint ?? null,
    next_adjust_cue: raw.next_adjust_cue ?? null,
  };
}
