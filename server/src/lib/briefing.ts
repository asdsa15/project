import { meteredCompletion } from '../lib/quota.js';
/**
 * 每日资讯简报生成器（v4：按成员隔离 + 油价结构化 + 自定义主题独立检索）：
 *  1. 并发抓取天气、油价、新闻、AI 动态；对每个自定义主题独立调用 webSearch(topic, 5)；
 *  2. 调用 OpenAI 兼容大模型（商汤日日新 sensenova-6.9-flash）去重压缩为结构化 JSON；
 *     模型只负责文字提炼，油价数字一律由服务端从抓取原文解析，不信模型给的任何数字；
 *  3. 任意源或模型失败时自动降级为 partial / failed，不阻塞服务；
 *  4. 检测到油价上调预警时，自动生成该成员自己的加油待办（source_key = `oil-${ownerId}-${briefDate}`，可重复执行幂等）；
 *  5. daily_briefings 以 (owner_id, brief_date) 唯一，同一成员同一天可重复刷新，不同成员互不覆盖。
 */
import { randomUUID } from 'node:crypto';
import cron from 'node-cron';
import type { ScheduledTask } from 'node-cron';
import { getDb, nowIso } from '../db/index.js';
import { extractJsonObject, isLlmConfigured, type LlmUsage } from './llm.js';
import { fetchAllSources, type FetchedSources, type RawArticle, type RawOilPrice } from './briefing-sources.js';
import { estimateNextOilAdjust, oilSourceMeta } from './oil-price.js';
import { sendSharedWebhook } from './notify.js';
import { dedupeNews, type DedupedNews } from './news-dedupe.js';
import { webSearch } from './web-search.js';
import { collectReconcileItems } from '../modules/v17/reconcile.js';

type Logger = { info: (msg: string) => void; warn?: (msg: string) => void; error: (err: unknown, msg?: string) => void };

export type BriefingRow = {
  id: string;
  /** 成员 id；NULL = 老库升级保留的历史共享行 */
  owner_id: string | null;
  brief_date: string;
  city: string | null;
  province: string | null;
  district: string | null;
  topics_json: string | null;
  oil_price_json: string | null;
  ai_deals_json: string | null;
  news_summary_json: string | null;
  topic_focus_json: string | null;
  weather_tip: string | null;
  /** 天气结构化快照（JSON；db/index.ts 启动迁移补列） */
  weather_meta_json?: string | null;
  status: 'ok' | 'partial' | 'failed';
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
  /** v1.8 个人行动摘要区块（存储在 briefing_personal_digests，读取时挂载；历史行可为 null） */
  personal_digest?: PersonalDigest | null;
};

export type OilPriceLabel = '92号汽油' | '95号汽油' | '98号汽油' | '0号柴油';
export type OilPriceItem = { label: OilPriceLabel; price: number | null };
/** 油价调整阶段：预测（未确认）/ 已公告（未来生效）/ 已生效 */
export type OilAdjustStatus = 'forecast' | 'announced' | 'effective';

/** 落库到 oil_price_json 的结构，也是客户端 briefing.oil_price 的结构 */
export type OilPriceInfo = {
  /** 清洗后的一句话（不含 #，真实油价数字只来自原文解析） */
  summary: string;
  /** true=已确认上调（已公告且有可信价格与生效时刻）；false=下调/搁浅/无上涨信号；null=只有「预计/上涨」文字，无法确认 */
  is_rising: boolean | null;
  /** 本次请求的省/市名（来自请求的 province/city/district） */
  region: string;
  price_type: string | null;
  /** 兼容旧字段：原文生效时间文本（如「12月24日24时」） */
  effective_at: string | null;
  /** 规范化生效时刻（ISO 8601，+08:00）；无法解析为 null */
  effective_at_iso: string | null;
  /** 公告/发布日期（YYYY-MM-DD，能解析时） */
  published_at: string | null;
  /** 预测 / 已公告 / 已生效（无法判断时 null） */
  status: OilAdjustStatus | null;
  /** 公告批次（原文「第 N 批 / 第 N 次调价 / 文号」；没有时按发布日期/生效日期自动生成） */
  batch: string | null;
  source: string | null;
  unit: '元/升';
  items: OilPriceItem[];
  /** 兼容字段：下次调价窗口原文（无则 null） */
  next_adjust: string | null;
  /** 兼容字段：按标号索引的价格文本（未解析到为空字符串） */
  prices: Record<string, string>;
  /** ===== v1.6 油价来源/时效元信息（可选；旧落库数据没有这些字段） ===== */
  /** 实际提供数据的源：qiyoujiage / youjiacha / xiaoxiongyouhao / static */
  oil_source: string | null;
  /** 来源中文名（奇游油价网 / 油价查 / 小熊油耗 / 内置兜底参考价（非实时）） */
  oil_source_label: string | null;
  /** live = 实时源成功；static = 全部实时源失败后的内置兜底（非实时） */
  oil_source_kind: 'live' | 'static' | null;
  /** 数据在来源处的时间（ISO 8601；静态兜底为参考日期） */
  oil_updated_at: string | null;
  /** 本次抓取完成时间（ISO 8601） */
  oil_fetched_at: string | null;
  /** 仅静态兜底为 true：前端必须标注「非实时/兜底」 */
  oil_stale: boolean;
  /** 是否走了静态兜底 */
  oil_fallback: boolean;
  /** 下次调价生效日 YYYY-MM-DD（当日 0 时起执行，即前一日 24 时窗口开启）；估算/来源提示，非官方公告 */
  adjust_date: string | null;
  /** 调价窗口日 YYYY-MM-DD（该日 24 时开启） */
  adjust_window_date: string | null;
  /** 距生效日天数（东八区日历日） */
  adjust_days_until: number | null;
  /** known = 配置的已知窗口；hint = 来源页面提示；estimated = 10 工作日规则估算；none = 无法估算 */
  adjust_source: 'known' | 'hint' | 'estimated' | 'none' | null;
  /** true = 估算提示（非官方确认） */
  adjust_estimate: boolean;
  /** 估算说明/免责声明（前端原样展示为提示） */
  adjust_note: string | null;
  /** 估算规则说明 */
  adjust_rule: string | null;
};

export type TopicFocusItem = {
  title: string;
  url: string;
  source: string;
  snippet?: string;
  published_at?: string;
  /** 同事件合并：保留原始发布方，其余计为转载 */
  origin_source?: string;
  repost_count?: number;
  repost_label?: string;
  merged_sources?: string[];
  event_size?: number;
};
export type TopicFocusStatus = 'ok' | 'empty' | 'error';
export type TopicFocusGroup = {
  topic: string;
  items: TopicFocusItem[];
  /** ok=有命中；empty=检索成功但无结果；error=检索失败（若保留旧结果则 stale=true） */
  status?: TopicFocusStatus;
  /** 本主题本次检索完成的时刻（ISO 8601） */
  fetched_at?: string;
  /** 最近一次成功检索的时刻（跨次生成保留）；从未成功为 null */
  last_success_at?: string | null;
  /** 去重后条数 */
  count?: number;
  /** 错误原因（status=error 时） */
  error?: string;
  /** true = 本次检索失败，展示的是上次成功的旧结果 */
  stale?: boolean;
};
export type TopicSearchFn = (query: string, limit?: number) => Promise<TopicFocusItem[]>;

type AiClaimMeta = {
  claim_status?: 'verified' | 'unverified' | 'expired' | 'unknown';
  claimable?: boolean;
  source_url?: string | null;
  published_at?: string | null;
  region?: string | null;
  expires_at?: string | null;
  verification_reason?: string;
};

/** §10.2 S2：仅透传服务端/独立源已写入的核验字段；旧标题筛选候选不会获得 claimable=true */
function pickClaimMeta(src: AiClaimMeta | undefined): AiClaimMeta {
  if (!src || !src.claim_status) return {};
  return {
    claim_status: src.claim_status,
    claimable: src.claim_status === 'verified' && src.claimable === true,
    source_url: src.source_url ?? null,
    published_at: src.published_at ?? null,
    region: src.region ?? null,
    expires_at: src.expires_at ?? null,
    ...(src.verification_reason ? { verification_reason: src.verification_reason } : {}),
  };
}

type LlmBriefingJson = {
  weather_tip?: string;
  news_summary?: Array<{ title: string; summary: string; tag?: string; url?: string }>;
  ai_deals?: Array<{ title: string; summary: string; url?: string } & AiClaimMeta>;
};

export type GenerateBriefingResult = {
  row: BriefingRow;
  skipped: boolean;
  llmUsed: boolean;
  model?: string;
  usage?: LlmUsage | null;
  autoOilTodoCreated: boolean;
  errors: Record<string, string>;
  /** 天气元数据（来源/生成时刻/有效时刻/时区/坐标/地点精度/是否降级） */
  weatherMeta?: Record<string, unknown> | null;
  /** v1.8 个人行动摘要（LLM 失败时 source='template'） */
  personalDigest?: PersonalDigest | null;
};

const BRIEFING_COLUMNS =
  'id, owner_id, brief_date, city, province, district, topics_json, oil_price_json, ai_deals_json, news_summary_json, topic_focus_json, weather_tip, weather_meta_json, status, created_at, updated_at, deleted_at';

/** 返回东八区（Asia/Shanghai）当天 YYYY-MM-DD，避免容器 UTC 导致 07:00 跨日偏差 */
export function todayCnDate(now = new Date()): string {
  const cn = new Date(now.getTime() + 8 * 3600 * 1000);
  return cn.toISOString().slice(0, 10);
}

function ownerClause(ownerId: string | null): { sql: string; params: string[] } {
  return ownerId === null ? { sql: 'owner_id IS NULL', params: [] } : { sql: 'owner_id = ?', params: [ownerId] };
}

/** 指定成员在某天的简报；ownerId 传 null 读取历史共享行（owner_id IS NULL） */
export function getBriefingByDate(briefDate: string, ownerId: string | null): BriefingRow | null {
  const oc = ownerClause(ownerId);
  const row = getDb()
    .prepare(
      `SELECT ${BRIEFING_COLUMNS}
         FROM daily_briefings
        WHERE brief_date = ? AND ${oc.sql} AND deleted_at IS NULL`,
    )
    .get(briefDate, ...oc.params) as BriefingRow | undefined;
  return attachPersonalDigest(row ?? null);
}

/** 指定成员自己的最新一份简报；ownerId 传 null 读取最近一条历史共享行 */
export function getLatestBriefing(ownerId: string | null): BriefingRow | null {
  const oc = ownerClause(ownerId);
  const row = getDb()
    .prepare(
      `SELECT ${BRIEFING_COLUMNS}
         FROM daily_briefings
        WHERE ${oc.sql} AND deleted_at IS NULL
        ORDER BY brief_date DESC, updated_at DESC
        LIMIT 1`,
    )
    .get(...oc.params) as BriefingRow | undefined;
  return attachPersonalDigest(row ?? null);
}

/**
 * /api/briefings/today 的取数规则：
 *  - 只取当前成员自己的简报：先今天、再该成员自己的最新一份（跨日回退）；
 *  - 该成员从来没有自己的记录时，才回退到 owner_id IS NULL 的历史共享行（先今天、再最近一份）；
 *  - 都没有则 null。一旦该成员生成过自己的简报，就永远不会再看到别人的或历史共享的旧行。
 */
export function findBriefingForToday(
  today: string,
  ownerId: string,
): { row: BriefingRow | null; isOwn: boolean } {
  const ownToday = getBriefingByDate(today, ownerId);
  if (ownToday) return { row: ownToday, isOwn: true };
  const ownLatest = getLatestBriefing(ownerId);
  if (ownLatest) return { row: ownLatest, isOwn: true };

  const sharedToday = getBriefingByDate(today, null);
  if (sharedToday) return { row: sharedToday, isOwn: false };
  const sharedLatest = getLatestBriefing(null);
  return { row: sharedLatest, isOwn: false };
}

/* ============================================================
 * 油价结构化解析（只信抓取原文，不信任模型给出的任何数字）
 * ============================================================ */

const OIL_GRADES: ReadonlyArray<{ key: string; label: OilPriceLabel; pattern: string }> = [
  { key: '92', label: '92号汽油', pattern: '92\\s*[#号]\\s*汽油' },
  { key: '95', label: '95号汽油', pattern: '95\\s*[#号]\\s*汽油' },
  { key: '98', label: '98号汽油', pattern: '98\\s*[#号]\\s*汽油' },
  { key: '0', label: '0号柴油', pattern: '0\\s*[#号]\\s*柴油' },
];
const OIL_PRICE_MIN = 3;
const OIL_PRICE_MAX = 20;

export function emptyOilItems(): OilPriceItem[] {
  return OIL_GRADES.map((g) => ({ label: g.label, price: null }));
}
export function emptyOilPrices(): Record<string, string> {
  return { '92': '', '95': '', '98': '', '0': '' };
}

/** 全角数字/符号转半角，便于统一解析「元／升」「９２号」 */
function toHalfWidth(s: string): string {
  return s.replace(/[\uFF01-\uFF5E]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0xfee0)).replace(/\u3000/g, ' ');
}

const OIL_UP_RE = /上调|上涨|涨价|走高|提价/;
const OIL_DOWN_RE = /下调|下跌|降价|走低|搁浅|不作调整|不调整/;
const OIL_FORECAST_RE = /预计|预测|有望|或将|估计|机构(?:预测|分析)|分析人士|目前预计/;
const OIL_ANNOUNCED_UP_RE = /(?:已公告|已宣布|已确定|确定|即将|将于|已发文|正式通知|正式公告)[^。；]{0,30}(?:上调|上涨|提价)|(?:上调|上涨|提价)[^。；]{0,16}(?:已公告|已宣布|已确定|已发文|即将)|(?:明晚|今晚|24时|24:00|零点)(?:起|后)?(?:油价)?(?:将|即将)?(?:上调|上涨|提价)/;
const OIL_ANNOUNCED_DOWN_RE = /(?:已公告|已宣布|已确定|确定|即将|将于|已发文|正式通知|正式公告)[^。；]{0,30}(?:下调|下跌|降价)|(?:下调|下跌|降价)[^。；]{0,16}(?:已公告|已宣布|已确定|已发文|即将)|(?:明晚|今晚|24时|24:00|零点)(?:起|后)?(?:油价)?(?:将|即将)?(?:下调|下跌|降价)/;
const OIL_EFFECTIVE_RE = /已上调|已上涨|已提价|已下调|已下跌|已降价|已生效|已执行|现已上调|调整后价格|调整后的价格|自[^。；]{0,24}起执行|自[^。；]{0,24}起已执行/;

/**
 * 从原文抽取某个标号的「元/升」零售价（两位小数）。
 * 只认「标号紧接价格」的写法：如 `92号汽油：8.11元/升`、`92号汽油价格调整后为8.11元/升`。
 * 单位规则（防止吨价当升价）：
 *  - 必须带「元/升」「元每升」单位；或
 *  - 无单位时，仅当该数字上下文（前后 80 字）明确出现「最高零售价/最高零售限价」才接受；或
 *  - 无单位时，页面级明确声明「单位:元/升」（如奇游油价「单位:元/升 四川92#汽油 8.11 …」）才接受；
 *  - 后接「元/吨」「元/公斤」等一律拒绝；「涨幅」「密度」等描述不会命中；3~20 元/升区间过滤。
 * 找不到返回 null，绝不拿其他标号或全国页数值代填。
 */
function extractGradePrice(
  rawText: string,
  labelPattern: string,
  opts: { literUnitDeclared?: boolean } = {},
): number | null {
  const text = toHalfWidth(rawText);
  const re = new RegExp(
    `${labelPattern}\\s*(?:价格)?\\s*(?:最高零售(?:价|限价)\\s*)?(?:调整后)?\\s*(?:[:：]|为)?\\s*(\\d{1,2}(?:\\.\\d{1,3})?)\\s*(元\\s*(?:\\/|每)\\s*升|元\\s*(?:\\/|每)\\s*(?:吨|公斤|千克)|元\\s*(?:每)?\\s*(?:吨|公斤|千克))?`,
    'g',
  );
  for (const m of text.matchAll(re)) {
    const val = Number(m[1]);
    if (!Number.isFinite(val) || val < OIL_PRICE_MIN || val > OIL_PRICE_MAX) continue;
    const unit = m[2] ?? '';
    const start = m.index ?? 0;
    const end = start + m[0].length;
    if (unit) {
      // 显式单位：只接受升为单位；元/吨、元/公斤等直接丢弃
      if (!/升/.test(unit)) continue;
      return Math.round(val * 100) / 100;
    }
    // 无单位：如果后面紧跟吨/公斤等单位（如「92号汽油 8120元/吨」），即使正则未捕获也拒绝
    const after = text.slice(end, end + 16);
    if (/^\s*(?:元\s*(?:\/|每)?\s*)?(?:吨|公斤|千克)/.test(after)) continue;
    // 无单位：仅在有「最高零售价 / 最高零售限价」上下文、或页面声明「单位:元/升」时接受
    const ctx = text.slice(Math.max(0, start - 80), Math.min(text.length, end + 80));
    if (!/最高零售价|最高零售限价/.test(ctx) && opts.literUnitDeclared !== true) continue;
    return Math.round(val * 100) / 100;
  }
  return null;
}

/** 把「12月24日24时」「2026年1月3日24时」解析为东八区 ISO 时刻；年份缺省按当前东八区年份推断（已过去半年以上视为明年） */
export function parseEffectiveAt(raw: string | null | undefined, now: Date = new Date()): string | null {
  const s = toHalfWidth(String(raw ?? ''));
  if (!s) return null;
  const m = /(?:(\d{4})\s*年\s*)?(\d{1,2})\s*月\s*(\d{1,2})\s*(?:日|号)?(?:\s*(\d{1,2})\s*(?:时|点|:00))?/.exec(s);
  if (!m) return null;
  const month = Number(m[2]);
  const day = Number(m[3]);
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  let hour = m[4] !== undefined ? Number(m[4]) : 24;
  if (hour > 24) return null;
  const nowCn = new Date(now.getTime() + 8 * 3600 * 1000);
  let year = m[1] ? Number(m[1]) : nowCn.getUTCFullYear();
  const build = (y: number): number => {
    // 东八区当地时刻 → UTC 毫秒（小时可为 24，自动进位到次日 00:00）
    return Date.UTC(y, month - 1, day, hour - 8, 0, 0);
  };
  let ms = build(year);
  if (!m[1] && ms < now.getTime() - 180 * 24 * 3600 * 1000) {
    year += 1;
    ms = build(year);
  }
  if (!Number.isFinite(ms)) return null;
  const cn = new Date(ms + 8 * 3600 * 1000);
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${cn.getUTCFullYear()}-${pad(cn.getUTCMonth() + 1)}-${pad(cn.getUTCDate())}T${pad(cn.getUTCHours())}:${pad(cn.getUTCMinutes())}:${pad(cn.getUTCSeconds())}+08:00`;
}

/** 从原文解析公告/发布日期（YYYY-MM-DD，东八区）；没有则 null */
export function extractOilPublishedAt(rawText: string, now: Date = new Date()): string | null {
  const text = toHalfWidth(rawText);
  const m = /(?:发布|公告|公布)(?:日期|时间)?\s*[:：]?\s*(?:(\d{4})\s*[年\-/]\s*)?(\d{1,2})\s*[月\-/]\s*(\d{1,2})\s*日?/.exec(text);
  if (!m) return null;
  const nowCn = new Date(now.getTime() + 8 * 3600 * 1000);
  let year = m[1] ? Number(m[1]) : nowCn.getUTCFullYear();
  const month = Number(m[2]);
  const day = Number(m[3]);
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  let ms = Date.UTC(year, month - 1, day) - 8 * 3600 * 1000;
  if (!m[1] && ms > now.getTime() + 2 * 24 * 3600 * 1000) {
    year -= 1;
    ms = Date.UTC(year, month - 1, day) - 8 * 3600 * 1000;
  }
  const d = new Date(ms + 8 * 3600 * 1000);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(d.getUTCDate()).padStart(2, '0')}`;
}

/** 解析公告批次：第 N 批 / 第 N 次调价 / 文号；无显式批次时返回 null */
export function extractOilBatch(rawText: string): string | null {
  const text = toHalfWidth(rawText);
  const m =
    /((?:19|20)\d{2}\s*年\s*)?第\s*(\d+)\s*(?:批|次调价)/.exec(text) ??
    /(〔\s*\d{4}\s*〕\s*\d+\s*号)/.exec(text) ??
    /((?:19|20)\d{2}\s*年第\s*\d+\s*号)/.exec(text);
  if (!m) return null;
  return m[0].replace(/\s+/g, '');
}

/** 兼容导出：判断原文是否含上涨信号（严格确认见 parseOilPrice 的 status/is_rising） */
export function detectOilRising(rawText: string): boolean | null {
  const text = toHalfWidth(rawText ?? '').replace(/\s+/g, ' ');
  const hasUp = OIL_UP_RE.test(text);
  const hasDown = OIL_DOWN_RE.test(text);
  if (hasUp) {
    const m = OIL_ANNOUNCED_UP_RE.exec(text);
    if (m && !OIL_FORECAST_RE.test(m[0])) return true;
    if (hasDown && !OIL_EFFECTIVE_RE.test(text)) {
      const d = OIL_DOWN_RE.exec(text);
      if (d && d.index <= (OIL_UP_RE.exec(text)?.index ?? Number.MAX_SAFE_INTEGER)) return false;
    }
    return null;
  }
  return hasDown ? false : false;
}

function extractNextAdjust(rawText: string): { effectiveAt: string | null; nextAdjust: string | null } {
  const text = toHalfWidth(rawText ?? '').replace(/\s+/g, ' ');
  const winMatch = /下次(?:油价|调价)[^。；]{0,110}/.exec(text);
  if (winMatch) {
    const seg = winMatch[0].replace(/\s+/g, ' ').trim();
    const dateM = /(\d{1,2}月\d{1,2}日(?:\d{1,2}时|24时)?)/.exec(seg);
    return { effectiveAt: dateM?.[1] ?? null, nextAdjust: seg.length > 100 ? seg.slice(0, 100) : seg };
  }
  const dateM = /(?:调价|调整)[^。；]{0,12}?(\d{1,2}月\d{1,2}日(?:\d{1,2}时|24时)?)/.exec(text);
  if (dateM) return { effectiveAt: dateM[1] ?? null, nextAdjust: null };
  // 正式公告写法：「自2026年12月24日24时起」「自12月24日24时起执行」
  const sinceM = /自\s*((?:\d{4}\s*年\s*)?\d{1,2}\s*月\s*\d{1,2}\s*日(?:\s*\d{1,2}\s*(?:时|点)|24时)?)\s*(?:起|开始)/.exec(text);
  return { effectiveAt: sinceM ? sinceM[1]!.replace(/\s+/g, '') : null, nextAdjust: null };
}

/**
 * v1.6：组装油价「来源/时效 + 调价窗口估算」字段。
 * - 旧 mock / 旧落库数据没有 v16 元信息时给出确定的 null/false 形状，前端无需判 undefined；
 * - 静态兜底（stale=true）不会伪装成 live；调价窗口优先用来源页面提示日，否则按 10 工作日规则估算，
 *   并始终带 adjust_estimate / adjust_note 供前端标注「估算提示」。
 */
function buildOilV16Meta(
  oil: RawOilPrice | null | undefined,
  now: Date,
): Pick<
  OilPriceInfo,
  | 'oil_source'
  | 'oil_source_label'
  | 'oil_source_kind'
  | 'oil_updated_at'
  | 'oil_fetched_at'
  | 'oil_stale'
  | 'oil_fallback'
  | 'adjust_date'
  | 'adjust_window_date'
  | 'adjust_days_until'
  | 'adjust_source'
  | 'adjust_estimate'
  | 'adjust_note'
  | 'adjust_rule'
> {
  const meta = oilSourceMeta(oil);
  const plan =
    oil && !oil.error
      ? estimateNextOilAdjust(now, meta.next_adjust_hint ? { hintEffectiveDate: meta.next_adjust_hint } : {})
      : null;
  return {
    oil_source: meta.source_name,
    oil_source_label: meta.source_label,
    oil_source_kind: meta.source_kind,
    oil_updated_at: meta.updated_at,
    oil_fetched_at: meta.fetched_at,
    oil_stale: meta.stale,
    oil_fallback: meta.fallback,
    adjust_date: plan?.next_adjust_date ?? null,
    adjust_window_date: plan?.window_date ?? null,
    adjust_days_until: plan?.days_until ?? null,
    adjust_source: plan?.source ?? null,
    adjust_estimate: plan ? plan.estimate : false,
    adjust_note: plan?.note ?? null,
    adjust_rule: plan?.rule ?? null,
  };
}

/**
 * 把抓取到的油价原文解析为结构化 oil_price。
 *  - 抓到的是全国汇总页 / 非请求地区页：items 全部 null，summary 说明未获取到该地区油价；
 *  - 省份页：按原文逐个标号解析（元/升，两位小数），原文没有的标号为 null；
 *  - summary 为服务端生成的确定性文案，不含 `#`。
 */
export function parseOilPrice(
  oil: RawOilPrice | null | undefined,
  req: { province?: string | undefined; city?: string | undefined; district?: string | undefined } = {},
  regionLabel?: string,
  now: Date = new Date(),
): OilPriceInfo {
  const requestedLabel = [req.province, req.city, req.district]
    .map((t) => t?.trim())
    .filter((t): t is string => Boolean(t))
    .join(' ');
  const region = regionLabel?.trim() || requestedLabel || oil?.province?.trim() || '全国';
  const v16 = buildOilV16Meta(oil, now);
  const oilMeta = oilSourceMeta(oil);

  const base: OilPriceInfo = {
    summary: '',
    is_rising: false,
    region,
    price_type: null,
    effective_at: null,
    effective_at_iso: null,
    published_at: null,
    status: null,
    batch: null,
    source: oil?.source || null,
    unit: '元/升',
    items: emptyOilItems(),
    next_adjust: null,
    prices: emptyOilPrices(),
    ...v16,
  };

  if (!oil) {
    return { ...base, summary: '油价抓取失败，请稍后重试' };
  }
  if (oil.error) {
    // 地区无法定位（未知地名/同名跨省/港澳台）：明确说未获取到该地区油价，绝不解析全国页或别的省份
    return { ...base, summary: `未获取到${region}的油价数据，请稍后重试` };
  }
  const rawText = toHalfWidth(oil.rawText ?? '').replace(/\s+/g, ' ').trim();
  if (!rawText) {
    return { ...base, summary: `未获取到${region}的油价数据，请稍后重试` };
  }

  // 全国汇总页的表格特征：「地区 92号汽油 95号汽油 98号汽油 0号柴油 北京 8.02 ...」
  const nationalTable = /地区\s*92\s*[#号]?\s*汽油\s*95\s*[#号]?\s*汽油/.test(rawText);
  const pageIsNational = oil.isNational === true || oil.province === '全国' || nationalTable;

  // 非 fetchOilPrice 标注的旧数据/mock：尝试从省份差异判断是否抓错地区
  const reqProvince = (req.province ?? '').replace(/[省市自治区]/g, '').trim();
  const pageProvince = (oil.province ?? '').replace(/[省市自治区]/g, '').trim();
  const provinceMismatch = Boolean(
    oil.isNational === undefined &&
      pageProvince &&
      pageProvince !== '全国' &&
      reqProvince &&
      pageProvince !== reqProvince &&
      !rawText.includes(`${reqProvince}92`),
  );

  const priceType = /最高零售价|最高零售限价/.test(rawText)
    ? '最高零售价'
    : /成交价|实际售价|加油站售价|实际成交/.test(rawText)
      ? '成交价'
      : /参考价|仅供参考|实际在售油价/.test(rawText)
        ? '参考价'
        : null;
  // 奇游油价等页面在价格表前统一声明「单位:元/升」，表内各标号价格本身不带单位
  const pageDeclaresLiter = /单位\s*[:：]?\s*元\s*(?:\/|每)\s*升/.test(rawText);
  const { effectiveAt, nextAdjust } = extractNextAdjust(rawText);
  const effectiveAtIso = parseEffectiveAt(effectiveAt, now);
  const publishedAt = extractOilPublishedAt(rawText, now);
  const explicitBatch = extractOilBatch(rawText);
  const batch = explicitBatch ?? (publishedAt ?? effectiveAtIso?.slice(0, 10) ?? null);

  // 先解析价格（只信原文），再据此判断涨跌/阶段是否可信
  const items: OilPriceItem[] = OIL_GRADES.map((g) => ({
    label: g.label,
    price: extractGradePrice(rawText, g.pattern, { literUnitDeclared: pageDeclaresLiter }),
  }));
  const trustedPrice = items.some((i) => i.price !== null);

  const hasUp = OIL_UP_RE.test(rawText);
  const hasDown = OIL_DOWN_RE.test(rawText);
  const upAnnMatch = OIL_ANNOUNCED_UP_RE.exec(rawText);
  const downAnnMatch = OIL_ANNOUNCED_DOWN_RE.exec(rawText);
  // 明确的公告动词可跨较长段落生效（如「已公告 2026年第12批 自…起 92号汽油最高零售价… 每升上调…」）；
  // 仅「即将/24时」这类弱信号仍要求上调字样紧邻，避免把「预计上涨」误判为已公告。
  const explicitAnnounce = /已公告|已宣布|已确定|正式公告|正式通知|已发文|发改委公告|发改委通知/.test(rawText);
  const upAnnounced = explicitAnnounce ? hasUp : Boolean(upAnnMatch) && !OIL_FORECAST_RE.test(upAnnMatch?.[0] ?? '');
  const downAnnounced = explicitAnnounce ? hasDown : Boolean(downAnnMatch) && !OIL_FORECAST_RE.test(downAnnMatch?.[0] ?? '');
  const effectiveSeen = OIL_EFFECTIVE_RE.test(rawText);
  const forecastCue = OIL_FORECAST_RE.test(rawText) || /下次(?:油价|调价)|调价窗口/.test(rawText);

  let status: OilAdjustStatus | null = null;
  if (effectiveSeen || ((upAnnounced || downAnnounced) && effectiveAtIso && Date.parse(effectiveAtIso) <= now.getTime())) {
    status = 'effective';
  } else if (upAnnounced || downAnnounced) {
    status = 'announced';
  } else if (forecastCue || hasUp || hasDown) {
    status = 'forecast';
  }

  let isRising: boolean | null;
  if (upAnnounced && trustedPrice && effectiveAtIso) {
    isRising = true;
  } else if (effectiveSeen && hasUp && !hasDown && trustedPrice) {
    isRising = true;
  } else if (hasUp && !hasDown) {
    // 只有「预计上涨/上涨/上调」文字，没有可信价格或未经公告/无有效生效时刻：不确认
    isRising = null;
  } else if (hasDown && !hasUp) {
    isRising = false;
  } else if (hasDown && hasUp) {
    const di = OIL_DOWN_RE.exec(rawText)?.index ?? Number.MAX_SAFE_INTEGER;
    const ui = OIL_UP_RE.exec(rawText)?.index ?? Number.MAX_SAFE_INTEGER;
    isRising = di < ui ? false : null;
  } else {
    isRising = false;
  }

  const out: OilPriceInfo = {
    ...base,
    price_type: priceType,
    effective_at: effectiveAt,
    effective_at_iso: effectiveAtIso,
    published_at: publishedAt,
    status,
    batch,
    next_adjust: nextAdjust,
    is_rising: isRising,
  };

  if (pageIsNational || provinceMismatch) {
    return {
      ...out,
      summary: `未获取到${region}的油价数据（当前抓取来源不是该地区报价），请稍后重试或切换地区`,
    };
  }

  if (items.every((i) => i.price === null)) {
    return { ...out, items, summary: `未获取到${region}的油价数据，请稍后重试` };
  }

  const prices = emptyOilPrices();
  for (const g of OIL_GRADES) {
    const price = items.find((i) => i.label === g.label)?.price ?? null;
    prices[g.key] = price !== null ? `${price.toFixed(2)}元/升` : '';
  }
  const detail = items
    .map((i) => (i.price !== null ? `${i.label} ${i.price.toFixed(2)}元/升` : `${i.label} 暂无`))
    .join('、');
  const isStaticFallback = v16.oil_stale;
  let summary = isStaticFallback
    ? `【非实时·内置兜底】${region} 参考价：${detail}（实时源暂不可用，数据截至 ${v16.oil_updated_at?.slice(0, 10) ?? '未知日期'}）`
    : `${region} ${priceType ?? '油价'}：${detail}`;
  if (nextAdjust) summary += `；${nextAdjust}`;
  if (isStaticFallback) summary += '；非实时仅供参考';
  else if (status === 'forecast') summary += '；预测仅供参考';
  else if (status === 'announced') summary += '；已公告待生效';
  else if (status === 'effective') summary += '；已生效';
  summary = summary.replace(/#/g, '号').replace(/\s+/g, ' ').trim();
  if (summary.length > 150) summary = `${summary.slice(0, 149)}…`;

  return {
    ...out,
    items,
    prices,
    summary,
    // 来源页面自带「下次调价：X月X日」提示时填入兼容字段 next_adjust（无则保持 null）
    next_adjust: nextAdjust ?? oilMeta.next_adjust_cue ?? null,
  };
}

/* ============================================================
 * 自定义主题独立检索（我的关注）
 * ============================================================ */

export async function searchTopicFocus(
  topics: string[],
  searchFn: TopicSearchFn,
  errors: Record<string, string>,
  log?: Logger,
  previous?: Map<string, TopicFocusGroup>,
): Promise<TopicFocusGroup[]> {
  if (topics.length === 0) return [];
  const fetchedAt = nowIso();
  return Promise.all(
    topics.map(async (topic): Promise<TopicFocusGroup> => {
      const prev = previous?.get(topic);
      try {
        // 每个主题独立检索、独立成组；词组原样传入（保留词内空格，不拆分）
        const hits = await searchFn(topic, 5);
        const cleaned = (Array.isArray(hits) ? hits : [])
          .filter((h) => h && typeof h.title === 'string' && h.title.trim())
          .map((h) => ({
            title: h.title,
            url: typeof h.url === 'string' ? h.url : '',
            source: typeof h.source === 'string' && h.source.trim() ? h.source : '未知来源',
            ...(h.snippet ? { snippet: h.snippet } : {}),
            ...(h.published_at ? { published_at: h.published_at } : {}),
          }));
        // 同一事件多源转载合并为一条，保留原始发布方；count 为去重后条数
        const deduped = dedupeNews(cleaned);
        const items: TopicFocusItem[] = deduped.map((d) => ({
          title: d.title,
          url: d.url,
          source: d.source,
          ...(d.snippet ? { snippet: d.snippet } : {}),
          ...(d.published_at ? { published_at: d.published_at } : {}),
          ...(d.repost_count > 0
            ? {
                origin_source: d.origin_source,
                repost_count: d.repost_count,
                repost_label: d.repost_label,
                merged_sources: d.merged_sources,
                event_size: d.event_size,
              }
            : {}),
        }));
        return {
          topic,
          items,
          status: items.length > 0 ? 'ok' : 'empty',
          fetched_at: fetchedAt,
          last_success_at: fetchedAt,
          count: items.length,
        };
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        errors[`topic:${topic}`] = msg;
        log?.warn?.(`[briefing] 自定义主题检索失败 topic=${topic}: ${msg}`);
        // 失败不清空上次成功结果：能读到旧主题结果则保留并标 stale
        const oldItems = Array.isArray(prev?.items) ? prev!.items : [];
        if (oldItems.length > 0) {
          return {
            topic,
            items: oldItems,
            status: 'error',
            fetched_at: fetchedAt,
            last_success_at: prev?.last_success_at ?? prev?.fetched_at ?? null,
            count: typeof prev?.count === 'number' ? prev.count : oldItems.length,
            error: msg,
            stale: true,
          };
        }
        return {
          topic,
          items: [],
          status: 'error',
          fetched_at: fetchedAt,
          last_success_at: prev?.last_success_at ?? null,
          count: 0,
          error: msg,
          stale: false,
        };
      }
    }),
  );
}

/* ============================================================
 * 生成
 * ============================================================ */

function buildFallbackPayload(sources: FetchedSources): LlmBriefingJson {
  const w = sources.weather;
  const sourceNote = w?.source === 'open-meteo' ? '；来源 Open-Meteo 预报' : w?.source === 'wttr.in' ? '；Open-Meteo 失败，降级 wttr.in 实况' : '';
  const kindNote = w?.data_kind === 'observation' ? '实况' : '预报';
  const weatherTip = w
    ? `${w.city}：${w.desc ?? ''}，${kindNote}气温 ${w.tempC ?? '?'}°C（体感 ${w.feelsLikeC ?? '?'}°C，体感与气温分列），湿度 ${w.humidity ?? '?'}%，降水概率 ${w.rainChance ?? '未知'}${sourceNote}`
    : '天气抓取失败（Open-Meteo 与 wttr.in 均不可用），请稍后重试';
  const dedupedNews = dedupeNews(sources.news);
  const dedupedAi = dedupeNews(sources.aiDeals);

  return {
    weather_tip: weatherTip,
    news_summary: dedupedNews.slice(0, 12).map((n) => ({
      title: n.title,
      summary: `来源：${n.source}${n.repost_count > 0 ? `（${n.repost_count} 家转载）` : ''}`,
      tag: '资讯',
      url: n.url ?? n.link ?? '',
    })),
    ai_deals: dedupedAi.slice(0, 6).map((a) => ({
      title: a.title,
      summary: `来源：${a.source}${a.repost_count > 0 ? `（${a.repost_count} 家转载）` : ''}`,
      url: a.url ?? a.link ?? '',
      ...pickClaimMeta(a as unknown as AiClaimMeta),
    })),
  };
}

/** 公告批次键：oil-<ownerId>-<effective_at_iso>-<batch>；同一公告批次对同一成员只建一次 */
export function oilTodoSourceKey(ownerId: string, effectiveAtIso: string, batch: string): string {
  return `oil-${ownerId}-${effectiveAtIso}-${batch}`;
}

/** 是否应自动建加油待办：已公告 + 确认上调 + 有效且尚未生效的生效时刻（「预计上涨」不建） */
export function shouldCreateOilTodo(info: Pick<OilPriceInfo, 'status' | 'is_rising' | 'effective_at_iso'>, now: Date = new Date()): boolean {
  if (info.status !== 'announced' || info.is_rising !== true || !info.effective_at_iso) return false;
  const ms = Date.parse(info.effective_at_iso);
  return Number.isFinite(ms) && ms > now.getTime();
}

/** 自动生成该成员自己的油价上调待办；按公告批次幂等（依赖 ux_todos_source_key 唯一索引） */
function ensureOilRisingTodo(ownerId: string, effectiveAtIso: string, batch: string, dueDate: string, summary: string): boolean {
  const db = getDb();
  const sourceKey = oilTodoSourceKey(ownerId, effectiveAtIso, batch);
  const ts = nowIso();
  const info = db
    .prepare(
      `INSERT OR IGNORE INTO todos
        (id, owner_id, title, source_type, source_key, is_top_focus, due_date, is_completed, created_at, updated_at)
       VALUES (?, ?, ?, 'auto_oil', ?, 1, ?, 0, ?, ?)`,
    )
    .run(randomUUID(), ownerId, `油价即将上调，下班顺路加油（${summary.slice(0, 36)}）`, sourceKey, dueDate, ts, ts);
  return info.changes > 0;
}

/** 组装天气元数据：区分预报/实况/体感，保存生成时刻、有效时刻、时区、来源、坐标与地点精度 */
export function buildWeatherMeta(w: FetchedSources['weather'] | null | undefined, now: Date = new Date()): Record<string, unknown> | null {
  if (!w) return null;
  return {
    source: w.source ?? 'unknown',
    fetched_at: w.fetched_at ?? now.toISOString(),
    valid_at: w.valid_at ?? null,
    timezone: w.timezone ?? null,
    lat: w.lat ?? null,
    lon: w.lon ?? null,
    resolved_name: w.resolved_name ?? null,
    admin1: w.admin1 ?? null,
    location_source: w.location_source ?? 'unknown',
    district_fallback: w.district_fallback === true,
    degraded: w.degraded === true,
    data_kind: w.data_kind ?? 'unknown',
    current_kind: w.current_kind ?? 'unknown',
    feels_like_kind: 'apparent_temperature',
    ...(w.degradation_reason ? { degradation_reason: w.degradation_reason } : {}),
  };
}

export async function generateDailyBriefing(opts: {
  /** 简报所属成员 id（必填）：同一天不同成员各自生成、互不覆盖 */
  ownerId: string;
  date?: string;
  city?: string;
  province?: string;
  district?: string;
  includeAiDeals?: boolean;
  customTopics?: string[];
  customUrls?: string[];
  newsCount?: number;
  force?: boolean;
  log?: Logger;
  sourcesOverride?: FetchedSources;
  skipLlm?: boolean;
  /** 测试注入：默认使用 lib/web-search.ts 的 webSearch(topic, 5) */
  searchFn?: TopicSearchFn;
  /** 测试注入：判定油价「已生效/待生效」的当前时刻 */
  now?: Date;
}): Promise<GenerateBriefingResult> {
  const ownerId = opts.ownerId?.trim();
  if (!ownerId) {
    throw new Error('generateDailyBriefing: ownerId 必填（简报刊按成员隔离）');
  }
  const briefDate = opts.date ?? todayCnDate();
  const now = opts.now ?? new Date();
  const log = opts.log;
  const includeAi = opts.includeAiDeals ?? true;
  // 只 trim 首尾，保留主题词内空格；去重但保持顺序
  const customTopics = Array.from(new Set((opts.customTopics ?? []).map((t) => t.trim()).filter(Boolean)));

  if (!opts.force) {
    const existing = getBriefingByDate(briefDate, ownerId);
    if (existing && existing.status === 'ok') {
      // v1.8：历史 ok 行可能还没有融合摘要区块 —— 补算一次 personal_digest（失败退模板，不阻断）
      let digest = existing.personal_digest ?? null;
      if (!digest) {
        digest = await computeAndStorePersonalDigest({
          ownerId,
          briefDate,
          now,
          skipLlm: opts.skipLlm,
          log,
        });
      }
      return {
        row: digest ? { ...existing, personal_digest: digest } : existing,
        skipped: true,
        llmUsed: false,
        autoOilTodoCreated: false,
        errors: {},
        personalDigest: digest,
      };
    }
  }

  const errors: Record<string, string> = {};
  const searchFn: TopicSearchFn =
    opts.searchFn ??
    (async (query, limit) =>
      (await webSearch(query, limit ?? 5)).map((h) => ({
        title: h.title,
        url: h.url,
        source: h.source,
        snippet: h.snippet,
        published_at: h.published_at ?? undefined,
      })));
  // 读取上次已保存的 topic_focus（优先同日旧行），检索失败时保留旧结果并标 stale
  let previousTopics: Map<string, TopicFocusGroup> | undefined;
  try {
    const oldRow = getBriefingByDate(briefDate, ownerId) ?? getLatestBriefing(ownerId);
    if (oldRow?.topic_focus_json) {
      const parsedOld = JSON.parse(oldRow.topic_focus_json) as unknown;
      if (Array.isArray(parsedOld)) {
        previousTopics = new Map();
        for (const g of parsedOld as TopicFocusGroup[]) {
          if (g && typeof g.topic === 'string' && Array.isArray(g.items)) previousTopics.set(g.topic, g);
        }
      }
    }
  } catch {
    // 旧数据损坏时按无历史处理
  }
  const [sources, topicFocus] = await Promise.all([
    opts.sourcesOverride ??
      fetchAllSources({
        city: opts.city,
        province: opts.province,
        district: opts.district,
        includeAiDeals: includeAi,
        customUrls: opts.customUrls,
      }),
    searchTopicFocus(customTopics, searchFn, errors, log, previousTopics),
  ]);
  // 合并抓取源错误（保留上面可能已写入的 topic:* 错误）
  Object.assign(errors, sources.errors);

  // 地区标签去重：重庆市 + 重庆 → 重庆；四川 + 成都 → 四川 成都；北京 + 北京市 + 朝阳区 → 北京 朝阳区
  const regionParts: string[] = [];
  for (const rawPart of [opts.province, opts.city, opts.district]) {
    const part = rawPart?.trim();
    if (!part) continue;
    if (regionParts.some((kept) => kept === part || kept.includes(part) || part.includes(kept))) continue;
    regionParts.push(part);
  }
  const regionLabel = regionParts.join(' ') || sources.weather?.city || '北京';

  const hasTopicHits = topicFocus.some((g) => g.items.length > 0);
  const hasAnyData = Boolean(
    sources.weather || (sources.oil && !sources.oil.error) || sources.news.length > 0 || sources.aiDeals.length > 0 || hasTopicHits,
  );
  let parsed: LlmBriefingJson = buildFallbackPayload(sources);
  let llmUsed = false;
  let model: string | undefined;
  let usage: LlmUsage | null | undefined;

  if (hasAnyData && !opts.skipLlm && isLlmConfigured()) {
    try {
      const targetCount = Math.min(25, Math.max(6, opts.newsCount ?? 15));
      const hasCustomTopics = customTopics.length > 0;
      // 有关注主题时：主题结果由服务端独立提供并单独展示，综合热点只保留少量（不要求覆盖 5 类、不要求包含主题）
      const generalCount = hasCustomTopics ? Math.min(targetCount, 6) : targetCount;
      // 综合热点与每个主题一样先做事件级去重（同一事件只计一次），再交给模型精选
      const indexedNews = dedupeNews(sources.news).slice(0, 65);
      const indexedAi = includeAi ? dedupeNews(sources.aiDeals).slice(0, 12) : [];
      const promptPayload = {
        date: briefDate,
        region: regionLabel,
        custom_topics: customTopics,
        weather: sources.weather,
        oil: sources.oil && !sources.oil.error ? sources.oil.rawText.slice(0, 900) : null,
        news: indexedNews.map((n, idx) => ({ idx, title: n.title, source: n.source })),
        ai_items: indexedAi.map((a, idx) => ({ idx, title: a.title, source: a.source })),
      };

      const topicHint = hasCustomTopics
        ? `3. 用户特别关注的自定义主题为【${customTopics.join('、')}】：这些主题已由服务端独立检索并在客户端「我的关注」中单独展示，你不必为这些主题凑条目，也不得把无关内容硬标成这些主题；\n`
        : '';

      const newsRequirement = hasCustomTopics
        ? `news_summary 严格审查后精选不超过 ${generalCount} 条与普通人生活强相关的综合热点并填对应 idx（优先选用户未关闭的综合热榜；不要求包含自定义主题，也不要求覆盖 5 个领域，宁缺毋滥）`
        : `news_summary 严格审查后精选 ${generalCount} 条高价值热点并填对应 idx，且必须均衡覆盖至少 5 个不同领域（如民生/财经/科技数码/商业/科普教育/生活文化），严禁扎堆单一分类`;

      const llmRes = await meteredCompletion(ownerId, 'briefing',
        [
          {
            role: 'system',
            content:
              '你是个人家庭生活看板 LifeOS 的早报主编与内容审查官。请对抓取的抖音热榜、头条热榜、微博热搜、B站/科技RSS等原始热点进行严格质量审查、去重提炼，并严格输出一个合法 JSON 对象（不要输出额外解释、不要在字符串值中使用未转义双引号）。\n' +
              '内容审查标准：\n' +
              '1. 坚决剔除：明星八卦/恋情/综艺、营销广告、无意义标题党、重复话题；\n' +
              '2. 优先保留：与普通人生活强相关的民生政策、财经消费、科技突破、社会重大事件、教育职场；\n' +
              topicHint +
              'JSON 结构必须严格如下：\n' +
              '{\n' +
              '  "weather_tip": "针对 region 的一句话天气 + 穿衣/洗车建议（≤50字）",\n' +
              '  "oil_price": {\n' +
              '    "summary": "口语化的一句话说明（≤50字）；严禁写任何油价数字、涨跌金额，也不要自行推算，标号价格由服务端从原文解析；不要用#号；如未抓取到写暂无数据",\n' +
              '    "next_adjust": "下次调价时间或预计涨跌（无则留空）",\n' +
              '    "is_rising": false\n' +
              '  },\n' +
              '  "news_summary": [\n' +
              '    { "idx": 0, "title": "精炼中文标题", "summary": "一句话客观要点（≤45字）", "tag": "来源·分类" }\n' +
              '  ],\n' +
              '  "ai_deals": [\n' +
              '    { "idx": 0, "title": "AI动态或免费额度/工具", "summary": "一句话要点（≤45字）" }\n' +
              '  ]\n' +
              '}\n' +
              `要求：${newsRequirement}；${includeAi ? 'ai_deals 精选 5~8 条并填对应 idx' : 'ai_deals 必须返回空数组 []'}；oil_price.summary 仅是口语化说明，不要在其中编写任何油价数字（服务端会忽略模型给出的油价数字，只用原文解析结果）；仅当原文明确提示近期油价上调/上涨时才把 is_rising 设为 true。`,
          },
          {
            role: 'user',
            content: JSON.stringify(promptPayload),
          },
        ],
        { temperature: 0.25, maxTokens: 4200, jsonMode: true },
      );

      const rawParsed = extractJsonObject<
        Omit<LlmBriefingJson, 'news_summary' | 'ai_deals'> & {
          oil_price?: { summary?: string; prices?: Record<string, string>; next_adjust?: string; is_rising?: boolean };
          news_summary?: Array<{ idx?: number; title: string; summary: string; tag?: string; url?: string }>;
          ai_deals?: Array<{ idx?: number; title: string; summary: string; url?: string }>;
        }
      >(llmRes.content);

      // 只采用模型的文字内容；oil_price 的数字/摘要一律丢弃，由 parseOilPrice 从原文确定性生成
      parsed = {
        weather_tip: rawParsed.weather_tip,
        // 模型精选结果再按规范 URL + 事件做一次去重（防止同一事件多个转载被分别选中）；只计去重后条数
        news_summary: dedupeNews(
          (Array.isArray(rawParsed.news_summary) ? rawParsed.news_summary : []).map((item) => ({
            title: item.title,
            summary: item.summary,
            tag: item.tag ?? '热点',
            url: typeof item.idx === 'number' ? (indexedNews[item.idx]?.url ?? indexedNews[item.idx]?.link ?? '') : (item.url ?? ''),
          })),
        )
          .slice(0, generalCount)
          .map((item) => ({
            title: item.title,
            summary: item.repost_count > 0 ? `${item.summary}（同事件 ${item.event_size} 家报道）` : item.summary,
            tag: item.tag ?? '热点',
            url: item.url ?? '',
          })),
        ai_deals: dedupeNews(
          (Array.isArray(rawParsed.ai_deals) ? rawParsed.ai_deals : []).map((item): { title: string; summary: string; url: string } & AiClaimMeta => {
            const indexed = typeof item.idx === 'number' ? indexedAi[item.idx] : undefined;
            const claim = pickClaimMeta((indexed ?? item) as unknown as AiClaimMeta);
            const summaryText = typeof item.summary === 'string' ? item.summary : String(item.summary ?? '');
            return {
              title: String(item.title ?? ''),
              summary: summaryText,
              url: indexed ? (indexed.url ?? indexed.link ?? '') : (item.url ?? ''),
              ...(claim.claim_status ? claim : {}),
            };
          }) as unknown as Array<{ title: string; summary: string; url?: string }>,
        )
          .slice(0, 8)
          .map((item) => ({
            title: item.title,
            summary: item.summary,
            url: item.url ?? '',
            ...pickClaimMeta(item as unknown as AiClaimMeta),
          })),
      };
      llmUsed = true;
      model = llmRes.model;
      usage = llmRes.usage;

      log?.info(
        `[briefing] LLM 摘要完成 owner=${ownerId} model=${llmRes.model} elapsed=${llmRes.elapsedMs}ms tokens=${llmRes.usage?.total_tokens ?? 'n/a'}`,
      );
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      errors['llm'] = msg;
      log?.error(err, '[briefing] LLM 摘要失败，已降级为原始条目');
    }
  } else if (!opts.skipLlm && !isLlmConfigured()) {
    errors['llm'] = '未配置 LLM_API_KEY / LLM_BASE_URL / LLM_MODEL';
  }

  // 油价一律以抓取原文解析结果为准（数字绝不来自模型）
  let oilInfo: OilPriceInfo;
  try {
    oilInfo = parseOilPrice(sources.oil, { province: opts.province, city: opts.city, district: opts.district }, regionLabel, now);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    errors['oil:parse'] = msg;
    oilInfo = {
      summary: `未获取到${regionLabel}的油价数据，请稍后重试`,
      is_rising: false,
      region: regionLabel,
      price_type: null,
      effective_at: null,
      effective_at_iso: null,
      published_at: null,
      status: null,
      batch: null,
      source: sources.oil?.source ?? null,
      unit: '元/升',
      items: emptyOilItems(),
      next_adjust: null,
      prices: emptyOilPrices(),
      ...buildOilV16Meta(null, now),
    };
  }

  let status: 'ok' | 'partial' | 'failed';
  if (!hasAnyData) {
    status = 'failed';
  } else if (Object.keys(errors).length > 0) {
    status = 'partial';
  } else {
    status = 'ok';
  }

  const oilJson = JSON.stringify({
    ...oilInfo,
    ...(Object.keys(errors).length > 0 ? { _errors: errors } : {}),
  });
  const aiJson = JSON.stringify(parsed.ai_deals ?? []);
  const newsJson = JSON.stringify(parsed.news_summary ?? []);
  const topicFocusJson = JSON.stringify(topicFocus);
  const topicsJson = JSON.stringify(customTopics);
  const weatherTip = parsed.weather_tip ?? '暂无天气信息';
  const weatherMeta = buildWeatherMeta(sources.weather, now);

  const db = getDb();
  const ts = nowIso();
  const newId = randomUUID();

  db.prepare(
    `INSERT INTO daily_briefings
       (id, owner_id, brief_date, city, province, district, topics_json, oil_price_json, ai_deals_json,
        news_summary_json, topic_focus_json, weather_tip, status, created_at, updated_at, deleted_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
     ON CONFLICT(owner_id, brief_date) DO UPDATE SET
       city = excluded.city,
       province = excluded.province,
       district = excluded.district,
       topics_json = excluded.topics_json,
       oil_price_json = excluded.oil_price_json,
       ai_deals_json = excluded.ai_deals_json,
       news_summary_json = excluded.news_summary_json,
       topic_focus_json = excluded.topic_focus_json,
       weather_tip = excluded.weather_tip,
       status = excluded.status,
       updated_at = excluded.updated_at,
       deleted_at = NULL`,
  ).run(
    newId,
    ownerId,
    briefDate,
    opts.city?.trim() || null,
    opts.province?.trim() || null,
    opts.district?.trim() || null,
    topicsJson,
    oilJson,
    aiJson,
    newsJson,
    topicFocusJson,
    weatherTip,
    status,
    ts,
    ts,
  );

  const saved = getBriefingByDate(briefDate, ownerId);
  if (!saved) throw new Error('daily_briefings 写入后读取失败');

  // 若 srv-sync 已给 daily_briefings 增加 weather_meta_json 列则持久化（无该列时只在 generate 响应返回）
  try {
    const cols = db.prepare(`PRAGMA table_info(daily_briefings)`).all() as Array<{ name: string }>;
    if (cols.some((c) => c.name === 'weather_meta_json')) {
      db.prepare(`UPDATE daily_briefings SET weather_meta_json = ? WHERE brief_date = ? AND owner_id = ?`).run(
        JSON.stringify(weatherMeta),
        briefDate,
        ownerId,
      );
    }
  } catch {
    // 仅元数据落库失败，不影响简报本体
  }

  // 自动化规则引擎：油价上调预警 → 为当前成员自动生成加油待办 + 家庭群提醒
  let autoOilTodoCreated = false;
  // 仅当确认「已公告即将上调」+ is_rising===true + 有有效生效时刻才建档；「预计上涨」不建
  if (shouldCreateOilTodo(oilInfo, now) && oilInfo.effective_at_iso) {
    const batch = oilInfo.batch || oilInfo.effective_at_iso.slice(0, 10);
    const dueDate = oilInfo.effective_at_iso.slice(0, 10);
    autoOilTodoCreated = ensureOilRisingTodo(ownerId, oilInfo.effective_at_iso, batch, dueDate, oilInfo.summary || '油价上调预警');
    if (autoOilTodoCreated) {
      log?.info(
        `[briefing] owner=${ownerId} 检测到已公告油价上调，已自动生成待办 ${oilTodoSourceKey(ownerId, oilInfo.effective_at_iso, batch)}（生效 ${oilInfo.effective_at_iso}）`,
      );
      void sendSharedWebhook('油价上调预警', `> ${oilInfo.summary || '油价即将上调'}\n已自动加入待办：下班顺路加油。`);
    }
  }

  if (status === 'failed') {
    void sendSharedWebhook('每日简报生成失败告警', `成员：${ownerId}\n日期：${briefDate}\n错误：${JSON.stringify(errors)}`);
  }

  // v1.8 融合型晨间行动简报：个人行动摘要（当日安排 / 待核对 / 固定扣款 / 临期物品 / 一句可执行建议）
  const personalDigest = await computeAndStorePersonalDigest({
    ownerId,
    briefDate,
    now,
    skipLlm: opts.skipLlm,
    log,
  });
  const rowWithDigest = personalDigest ? { ...saved, personal_digest: personalDigest } : saved;

  return {
    row: rowWithDigest,
    skipped: false,
    llmUsed,
    model,
    usage,
    autoOilTodoCreated,
    errors,
    weatherMeta,
    personalDigest,
  };
}

/* ============================================================
 * v1.8 融合型晨间行动简报：personal_digest
 *  - 存储：自管理表 briefing_personal_digests（避免改 schema.sql / db/index.ts），
 *    读取 daily_briefings 时按 (owner_id, brief_date) 挂载到 row.personal_digest；
 *  - 仅使用当前成员可见资源：自己的待办/支付事件/固定扣款/食材/药品 + 家庭共享日程与证件；
 *  - 建议句由 cheap/摘要 profile（feature='summary'，可用 FEATURE_MODEL_MAP=summary:<cheap> 指定）生成，
 *    失败/超时/超长均退回 ≤80 字模板，不阻断简报本体；
 *  - 失败重试：LLM 建议失败不抛错，source 标 'template'。
 * ============================================================ */

export type PersonalDigestItem = {
  kind: 'pantry' | 'medication' | 'certificate';
  name: string;
  expiry_date: string;
  days_until: number;
  detail: string;
};

export type PersonalDigestScheduleItem = {
  title: string;
  category: string | null;
  source: 'event' | 'todo';
  date: string;
};

export type PersonalDigestFixedCost = {
  name: string;
  amount: number;
  category: string | null;
  due_date: string;
  days_until: number;
};

export type PersonalDigest = {
  brief_date: string;
  generated_at: string;
  /** llm = 模型生成建议句；template = 规则模板兜底 */
  source: 'llm' | 'template';
  model?: string;
  today_schedule: PersonalDigestScheduleItem[];
  pending_reconcile_count: number;
  upcoming_fixed_costs: PersonalDigestFixedCost[];
  expiring: {
    pantry: PersonalDigestItem[];
    medications: PersonalDigestItem[];
    certificates: PersonalDigestItem[];
  };
  expiring_items: PersonalDigestItem[];
  /** 1 句可执行建议，≤80 字 */
  suggestion: string;
  /** 兜底模板原句（source='template' 时与 suggestion 相同；用于测试/排障） */
  template_suggestion: string;
};

export type PersonalDigestContext = {
  ownerId: string;
  briefDate: string;
  today_schedule: PersonalDigestScheduleItem[];
  pending_reconcile_count: number;
  upcoming_fixed_costs: PersonalDigestFixedCost[];
  expiring: PersonalDigest['expiring'];
  expiring_items: PersonalDigestItem[];
};

export const BRIEFING_DEFAULT_TIME = '07:15';
export const BRIEFING_TIME_RE = /^([01]\d|2[0-3]):[0-5]\d$/;
export const DIGEST_SUGGESTION_MAX_CHARS = 80;
const DIGEST_PANTRY_WINDOW_DAYS = 7;
const DIGEST_FIXED_COST_DAYS = 3; // 含今日在内的 3 天窗口
const DIGEST_SCHEDULE_LIMIT = 3;

let digestTableReady = false;

/** 极简 DB 形状（避免直接依赖 better-sqlite3 类型） */
type MinimalDb = {
  exec: (sql: string) => unknown;
  prepare: (sql: string) => {
    get: (...args: unknown[]) => unknown;
    all: (...args: unknown[]) => unknown[];
    run: (...args: unknown[]) => unknown;
  };
};

function ensureDigestTable(db: MinimalDb): void {
  if (digestTableReady) return;
  db.exec(
    `CREATE TABLE IF NOT EXISTS briefing_personal_digests (
       owner_id TEXT NOT NULL,
       brief_date TEXT NOT NULL,
       digest_json TEXT NOT NULL,
       generated_at TEXT NOT NULL,
       updated_at TEXT NOT NULL,
       PRIMARY KEY (owner_id, brief_date)
     )`,
  );
  digestTableReady = true;
}

/** 读取已存储的个人摘要（表不存在 / 行不存在 / JSON 损坏均返回 null） */
export function getStoredPersonalDigest(ownerId: string, briefDate: string): PersonalDigest | null {
  try {
    const db = getDb() as unknown as MinimalDb;
    if (!digestTableReady) return null;
    const row = db
      .prepare(`SELECT digest_json FROM briefing_personal_digests WHERE owner_id = ? AND brief_date = ?`)
      .get(ownerId, briefDate) as { digest_json?: string } | undefined;
    if (!row?.digest_json) return null;
    const parsed = JSON.parse(row.digest_json) as PersonalDigest;
    if (!parsed || typeof parsed.suggestion !== 'string') return null;
    return parsed;
  } catch {
    return null;
  }
}

function attachPersonalDigest(row: BriefingRow | null): BriefingRow | null {
  if (!row) return null;
  if (!row.owner_id) {
    return { ...row, personal_digest: null };
  }
  const digest = getStoredPersonalDigest(row.owner_id, row.brief_date);
  return { ...row, personal_digest: digest };
}

export function savePersonalDigest(ownerId: string, briefDate: string, digest: PersonalDigest): void {
  const db = getDb() as unknown as MinimalDb;
  ensureDigestTable(db);
  const ts = nowIso();
  db.prepare(
    `INSERT INTO briefing_personal_digests (owner_id, brief_date, digest_json, generated_at, updated_at)
     VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(owner_id, brief_date) DO UPDATE SET
       digest_json = excluded.digest_json,
       generated_at = excluded.generated_at,
       updated_at = excluded.updated_at`,
  ).run(ownerId, briefDate, JSON.stringify(digest), digest.generated_at, ts);
}

function isValidYmd(v: unknown): v is string {
  return typeof v === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(v);
}

function ymdAddDays(ymd: string, days: number): string {
  const d = new Date(`${ymd}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
}

function ymdDiff(fromYmd: string, toYmd: string): number {
  return Math.round((Date.parse(`${toYmd}T00:00:00Z`) - Date.parse(`${fromYmd}T00:00:00Z`)) / 86400000);
}

/** 东八区某个 YYYY-MM-DD 对应的 UTC 起止 ISO（左闭右开），用于 occurred_at 比较 */
function cnDayUtcRange(ymd: string): { startUtc: string; endUtc: string } {
  const start = new Date(`${ymd}T00:00:00+08:00`);
  const end = new Date(start.getTime() + 86400000);
  return { startUtc: start.toISOString(), endUtc: end.toISOString() };
}

/** 纯文本按字符（code point）计数，避免 emoji/代理对误判 */
function charLength(s: string): number {
  return Array.from(s).length;
}

/** 建议句规范化：压平空白、去引号、强制 ≤80 字且非空；失败返回 null */
export function normalizeSuggestion(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  let text = raw.replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim();
  text = text.replace(/^["'“”‘’「」]+|["'“”‘’「」]+$/g, '').trim();
  if (!text) return null;
  const chars = Array.from(text);
  if (chars.length > DIGEST_SUGGESTION_MAX_CHARS) {
    const cut = chars.slice(0, DIGEST_SUGGESTION_MAX_CHARS).join('');
    // 尽量在句末标点处收尾，避免半句话
    const idx = Math.max(cut.lastIndexOf('。'), cut.lastIndexOf('！'), cut.lastIndexOf('；'));
    text = idx >= 12 ? cut.slice(0, idx + 1) : cut;
  }
  if (!text.trim()) return null;
  return text;
}

function buildTemplateSuggestion(ctx: PersonalDigestContext): string {
  const parts: string[] = [];
  if (ctx.expiring_items.length > 0) {
    const first = ctx.expiring_items[0];
    if (first) {
      const verb = first.kind === 'medication' ? '补药' : first.kind === 'certificate' ? '续办' : '处理';
      parts.push(`先${verb}临期${first.name}`);
    }
  }
  if (ctx.pending_reconcile_count > 0) {
    parts.push(`花 2 分钟核对今日 ${ctx.pending_reconcile_count} 笔待核对账单`);
  }
  if (ctx.today_schedule.length > 0) {
    const s0 = ctx.today_schedule[0];
    if (s0) parts.push(`优先完成「${s0.title}」`);
  }
  if (ctx.upcoming_fixed_costs.length > 0) {
    const c = ctx.upcoming_fixed_costs[0];
    if (c) parts.push(`确认 ${c.days_until <= 0 ? '今日' : c.due_date.slice(5)} 的${c.name}扣款余额`);
  }
  let text = parts.length > 0 ? `${parts.slice(0, 2).join('，')}。` : '今天没有紧急事项，按计划推进并记得多喝水。';
  // 太长时逐级降级：只保留前 1 条 + 行动动词
  if (charLength(text) > DIGEST_SUGGESTION_MAX_CHARS && parts.length > 0) {
    text = `${parts[0]}。`;
  }
  const normalized = normalizeSuggestion(text) ?? '今天没有紧急事项，按计划推进并记得多喝水。';
  return normalized;
}

/**
 * 采集 personal_digest 上下文（只读、按当前成员可见资源隔离）。
 * 任何单表缺失/列差异都会降级为空数组，不抛错。
 */
export function collectPersonalDigestContext(ownerId: string, briefDate: string): PersonalDigestContext {
  const db = getDb() as unknown as MinimalDb;
  const safeAll = <T>(sql: string, params: unknown[]): T[] => {
    try {
      return db.prepare(sql).all(...params) as T[];
    } catch {
      return [];
    }
  };
  const safeGet = <T>(sql: string, params: unknown[]): T | undefined => {
    try {
      return db.prepare(sql).get(...params) as T | undefined;
    } catch {
      return undefined;
    }
  };

  // 1) 当日安排：家庭共享日程 + 当前成员未完成待办（置顶优先），合并取前 3
  const events = safeAll<{ title: string; category: string | null; event_date: string }>(
    `SELECT title, category, event_date FROM family_events
      WHERE event_date = ? AND deleted_at IS NULL
      ORDER BY created_at ASC LIMIT 6`,
    [briefDate],
  );
  const todos = safeAll<{ title: string; due_date: string }>(
    `SELECT title, due_date FROM todos
      WHERE owner_id = ? AND deleted_at IS NULL AND is_completed = 0 AND due_date = ?
      ORDER BY is_top_focus DESC, created_at ASC LIMIT 6`,
    [ownerId, briefDate],
  );
  const schedule: PersonalDigestScheduleItem[] = [
    ...todos.map((t) => ({
      title: String(t.title ?? '').trim(),
      category: null as string | null,
      source: 'todo' as const,
      date: briefDate,
    })),
    ...events.map((e) => ({
      title: String(e.title ?? '').trim(),
      category: e.category ?? null,
      source: 'event' as const,
      date: briefDate,
    })),
  ]
    .filter((x) => x.title.length > 0)
    .slice(0, DIGEST_SCHEDULE_LIMIT);

  // 2) 待核对笔数：与服务端 /api/reconcile/today 的 needs_me 同一口径（复用 collectReconcileItems）——
  //    待处理支付事件（不限当日，保留跨日积压、不要求 occurred_at 落在今天）+ 待确认账单 + 疑似重复，
  //    已关联到待处理事件的交易只计一次；不含 system_retrying（系统重试中，无需用户操作）。
  //    边界：客户端本机通知/发件箱里的待核对项不在服务端可见范围，这里不虚构，由客户端本地合并。
  let pendingCount = 0;
  try {
    pendingCount = collectReconcileItems(getDb(), ownerId).filter((i) => i.status === 'needs_me').length;
  } catch {
    pendingCount = 0;
  }

  // 3) 未来 3 天（含今日）固定扣款：当前成员的启用支出周期规则，按 day_of_month 展开（月末自动钳到当月最后一天）
  const rules = safeAll<{
    name: string;
    amount: number;
    category: string | null;
    day_of_month: number;
    start_date: string;
    end_date: string | null;
  }>(
    `SELECT name, amount, category, day_of_month, start_date, end_date FROM recurring_rules
      WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1 AND type = 'expense'`,
    [ownerId],
  );
  const fixedCosts: PersonalDigestFixedCost[] = [];
  for (let offset = 0; offset < DIGEST_FIXED_COST_DAYS; offset++) {
    const d = ymdAddDays(briefDate, offset);
    const [yRaw, mRaw] = d.split('-').map((n) => Number(n));
    const y = yRaw ?? 1970;
    const m = mRaw ?? 1;
    const daysInMonth = new Date(Date.UTC(y, m, 0)).getUTCDate();
    for (const r of rules) {
      const day = Math.min(Math.max(1, Number(r.day_of_month) || 1), daysInMonth);
      const due = `${d.slice(0, 8)}${String(day).padStart(2, '0')}`;
      if (due !== d) continue;
      if (isValidYmd(r.start_date) && d < r.start_date) continue;
      if (r.end_date && isValidYmd(r.end_date) && d > r.end_date) continue;
      fixedCosts.push({
        name: String(r.name ?? '').trim() || '固定扣款',
        amount: Number(r.amount) || 0,
        category: r.category ?? null,
        due_date: d,
        days_until: offset,
      });
    }
  }
  fixedCosts.sort((a, b) => a.due_date.localeCompare(b.due_date) || a.name.localeCompare(b.name));
  const seenCost = new Set<string>();
  const dedupedCosts = fixedCosts.filter((c) => {
    const key = `${c.due_date}|${c.name}|${c.amount}`;
    if (seenCost.has(key)) return false;
    seenCost.add(key);
    return true;
  });

  // 4) 临期食材（当前成员自己的，7 天内）
  const pantryCutoff = ymdAddDays(briefDate, DIGEST_PANTRY_WINDOW_DAYS);
  const pantryRows = safeAll<{ name: string; expiry_date: string }>(
    `SELECT name, expiry_date FROM pantry_items
      WHERE owner_id = ? AND deleted_at IS NULL AND expiry_date IS NOT NULL AND expiry_date <= ?
      ORDER BY expiry_date ASC LIMIT 10`,
    [ownerId, pantryCutoff],
  );
  const pantry: PersonalDigestItem[] = pantryRows
    .filter((r) => isValidYmd(r.expiry_date))
    .map((r) => {
      const days = ymdDiff(briefDate, r.expiry_date);
      return {
        kind: 'pantry' as const,
        name: String(r.name ?? '').trim(),
        expiry_date: r.expiry_date,
        days_until: days,
        detail: days < 0 ? `已过期 ${-days} 天` : days === 0 ? '今天到期' : `${days} 天后到期`,
      };
    })
    .filter((x) => x.name.length > 0);

  // 5) 临期药品：按剩余库存可服天数估算（当前成员自己的在用药品）
  const medRows = safeAll<{
    person_name: string;
    med_name: string;
    schedule_time: string;
    stock_qty: number | null;
    dose_per_take: number | null;
    refill_remind_days: number | null;
    refill_remind: number | null;
  }>(
    `SELECT person_name, med_name, schedule_time, stock_qty, dose_per_take, refill_remind_days, refill_remind
       FROM medications WHERE owner_id = ? AND deleted_at IS NULL AND is_active = 1`,
    [ownerId],
  );
  const medications: PersonalDigestItem[] = [];
  for (const r of medRows) {
    if (r.refill_remind === 0) continue;
    if (r.stock_qty === null || r.stock_qty === undefined || !Number.isFinite(Number(r.stock_qty))) continue;
    const slots = String(r.schedule_time ?? '')
      .split(/[,，\s]+/)
      .filter((s) => s.trim().length > 0).length;
    const dose = Number(r.dose_per_take ?? 1);
    const perDay = (Number.isFinite(dose) && dose > 0 ? dose : 1) * Math.max(1, slots);
    const daysLeft = Math.floor(Math.max(0, Number(r.stock_qty)) / perDay);
    const remindDays = Number.isFinite(Number(r.refill_remind_days)) ? Number(r.refill_remind_days) : 7;
    if (daysLeft > remindDays) continue;
    const medName = String(r.med_name ?? '').trim();
    if (!medName) continue;
    const person = String(r.person_name ?? '').trim();
    medications.push({
      kind: 'medication',
      name: `${person ? `${person}的` : ''}${medName}`,
      expiry_date: ymdAddDays(briefDate, daysLeft),
      days_until: daysLeft,
      detail: daysLeft === 0 ? '今天药量即将用完，需补药' : `余药约可服 ${daysLeft} 天`,
    });
  }
  medications.sort((a, b) => a.days_until - b.days_until);
  const medLimited = medications.slice(0, 10);

  // 6) 临期证件（家庭共享，按各自 remind_days_before 判定）
  const certRows = safeAll<{ name: string; cert_type: string | null; expiry_date: string; remind_days_before: number }>(
    `SELECT name, cert_type, expiry_date, remind_days_before FROM certificates
      WHERE deleted_at IS NULL AND expiry_date IS NOT NULL`,
    [],
  );
  const certificates: PersonalDigestItem[] = certRows
    .filter((r) => isValidYmd(r.expiry_date))
    .map((r) => {
      const days = ymdDiff(briefDate, r.expiry_date);
      return {
        kind: 'certificate' as const,
        name: String(r.name ?? '').trim() || String(r.cert_type ?? '').trim() || '证件',
        expiry_date: r.expiry_date,
        days_until: days,
        detail: days < 0 ? `已过期 ${-days} 天` : days === 0 ? '今天到期' : `${days} 天后到期`,
        _remind: Number(r.remind_days_before ?? 30) || 30,
      };
    })
    .filter((x) => x._remind < 0 || x.days_until <= x._remind)
    .sort((a, b) => a.days_until - b.days_until)
    .slice(0, 10)
    .map((x) => ({
      kind: x.kind,
      name: x.name,
      expiry_date: x.expiry_date,
      days_until: x.days_until,
      detail: x.detail,
    }));

  const expiringItems = [...pantry, ...medLimited, ...certificates].sort((a, b) => a.days_until - b.days_until);

  return {
    ownerId,
    briefDate,
    today_schedule: schedule,
    pending_reconcile_count: pendingCount,
    upcoming_fixed_costs: dedupedCosts,
    expiring: { pantry, medications: medLimited, certificates },
    expiring_items: expiringItems,
  };
}

type DigestCompletion = (
  messages: Array<{ role: 'system' | 'user' | 'assistant'; content: string }>,
  opts: { temperature: number; maxTokens: number; jsonMode: boolean; timeoutMs: number },
) => Promise<{ content: string; model?: string }>;

export type GeneratePersonalDigestOptions = {
  ownerId: string;
  briefDate: string;
  now?: Date;
  skipLlm?: boolean;
  log?: Logger;
  /** 测试注入；默认走 meteredCompletion(ownerId, 'summary', …) */
  complete?: DigestCompletion;
};

/** 生成 personal_digest（不落库）。LLM 失败/超时/JSON 不合规时退回模板，永不抛错。 */
export async function buildPersonalDigest(opts: GeneratePersonalDigestOptions): Promise<PersonalDigest> {
  const now = opts.now ?? new Date();
  const ctx = collectPersonalDigestContext(opts.ownerId, opts.briefDate);
  const templateSuggestion = buildTemplateSuggestion(ctx);
  let suggestion = templateSuggestion;
  let source: 'llm' | 'template' = 'template';
  let model: string | undefined;

  const useLlm = !opts.skipLlm && (opts.complete !== undefined || isLlmConfigured('summary') || isLlmConfigured());
  if (useLlm) {
    try {
      const complete: DigestCompletion =
        opts.complete ??
        (async (messages, callOpts) => {
          const res = await meteredCompletion(opts.ownerId, 'summary', messages, {
            temperature: callOpts.temperature,
            maxTokens: callOpts.maxTokens,
            jsonMode: callOpts.jsonMode,
            timeoutMs: callOpts.timeoutMs,
          });
          return { content: res.content, model: res.model };
        });
      const contextForLlm = {
        date: opts.briefDate,
        today_schedule: ctx.today_schedule.map((s) => ({ title: s.title, source: s.source })),
        pending_reconcile_count: ctx.pending_reconcile_count,
        upcoming_fixed_costs: ctx.upcoming_fixed_costs.map((c) => ({
          name: c.name,
          amount: c.amount,
          due_date: c.due_date,
          days_until: c.days_until,
        })),
        expiring_items: ctx.expiring_items.map((x) => ({ kind: x.kind, name: x.name, days_until: x.days_until })),
      };
      const res = await complete(
        [
          {
            role: 'system',
            content:
              '你是家庭生活看板 LifeOS 的晨间行动助理。根据给定的个人行动上下文，用一句中文给出今天最值得执行的一条具体建议。' +
              '只输出合法 JSON：{"suggestion":"……"}。要求：不超过 80 个汉字；必须可执行（动词开头或含明确动作）；' +
              '只能引用上下文中出现的事实与数字，不得编造金额/日期/数量；不要寒暄、不要 emoji、不要换行。',
          },
          { role: 'user', content: JSON.stringify(contextForLlm) },
        ],
        { temperature: 0.3, maxTokens: 400, jsonMode: true, timeoutMs: 20000 },
      );
      let rawSuggestion: unknown;
      try {
        const parsed = extractJsonObject<{ suggestion?: unknown }>(res.content);
        rawSuggestion = parsed?.suggestion;
      } catch {
        rawSuggestion = undefined;
      }
      const normalized = normalizeSuggestion(rawSuggestion);
      if (normalized) {
        suggestion = normalized;
        source = 'llm';
        model = res.model;
      } else {
        opts.log?.warn?.(`[briefing] personal_digest LLM 建议为空/超长，退回模板 owner=${opts.ownerId}`);
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      opts.log?.warn?.(`[briefing] personal_digest LLM 生成失败，退回模板 owner=${opts.ownerId}: ${msg}`);
    }
  }

  return {
    brief_date: opts.briefDate,
    generated_at: now.toISOString(),
    source,
    ...(model ? { model } : {}),
    today_schedule: ctx.today_schedule,
    pending_reconcile_count: ctx.pending_reconcile_count,
    upcoming_fixed_costs: ctx.upcoming_fixed_costs,
    expiring: ctx.expiring,
    expiring_items: ctx.expiring_items,
    suggestion,
    template_suggestion: templateSuggestion,
  };
}

async function computeAndStorePersonalDigest(opts: GeneratePersonalDigestOptions): Promise<PersonalDigest | null> {
  try {
    const digest = await buildPersonalDigest(opts);
    savePersonalDigest(opts.ownerId, opts.briefDate, digest);
    return digest;
  } catch (err) {
    // 任何异常都不能阻断简报本体（建议区块缺省即可）
    const msg = err instanceof Error ? err.message : String(err);
    opts.log?.warn?.(`[briefing] personal_digest 生成/落库失败 owner=${opts.ownerId}: ${msg}`);
    return null;
  }
}

/** 读取成员设置的定时简报时间（HH:mm）：优先 member_settings.briefing_time（若已加列），否则 home_json.briefing_time，默认 07:15 */
export function getMemberBriefingTime(ownerId: string, dbOverride?: MinimalDb): string {
  const valid = (v: unknown): string | null => (typeof v === 'string' && BRIEFING_TIME_RE.test(v.trim()) ? v.trim() : null);
  try {
    const db = dbOverride ?? (getDb() as unknown as MinimalDb);
    try {
      const row = db.prepare(`SELECT briefing_time FROM member_settings WHERE owner_id = ?`).get(ownerId) as
        | { briefing_time?: unknown }
        | undefined;
      const t = valid(row?.briefing_time);
      if (t) return t;
    } catch {
      // member_settings 尚未增加 briefing_time 列（等 lead 统一迁移）时回落 home_json
    }
    try {
      const row = db.prepare(`SELECT home_json FROM member_settings WHERE owner_id = ?`).get(ownerId) as
        | { home_json?: string | null }
        | undefined;
      if (row?.home_json) {
        const parsed = JSON.parse(row.home_json) as { briefing_time?: unknown };
        const t = valid(parsed?.briefing_time);
        if (t) return t;
      }
    } catch {
      // ignore
    }
  } catch {
    // ignore
  }
  return BRIEFING_DEFAULT_TIME;
}

/** 东八区当前 HH:mm */
function currentCnHHmm(now: Date): string {
  const cn = new Date(now.getTime() + 8 * 3600 * 1000);
  return cn.toISOString().slice(11, 16);
}

export type PreGenerateSummary = {
  at: string;
  hhmm: string;
  matched: number;
  generated: number;
  skipped: number;
  failed: number;
  members: Array<{ ownerId: string; action: 'generated' | 'skipped' | 'failed'; error?: string; digest_source?: string }>;
};

/**
 * 按成员 briefing_time 静默预生成：与手动 POST /api/briefings/generate 走同一个 generateDailyBriefing。
 *  - 只处理 is_active=1 且未删除的成员；
 *  - briefing_time 与当前东八区 HH:mm 相同的成员才触发；
 *  - 当日已有 status=ok 的简报且 personal_digest 已存在 → skipped（不联网）；
 *  - briefing_time 默认 07:15；成员可把它设成 07:00（与现有全员 07:00 定时合并，不重复生成）。
 * 失败逐成员 try/catch 记日志，不抛出（cron 回调不会崩）。
 */
export async function preGeneratePersonalBriefings(
  log?: Logger,
  now: Date = new Date(),
  deps?: {
    /** 测试注入：覆盖成员列表 */
    members?: Array<{ id: string; briefing_time?: string }>;
    /** 测试注入：覆盖 generateDailyBriefing（默认调用真实实现） */
    generate?: (opts: Parameters<typeof generateDailyBriefing>[0]) => Promise<GenerateBriefingResult>;
  },
): Promise<PreGenerateSummary> {
  const hhmm = currentCnHHmm(now);
  const briefDate = todayCnDate(now);
  const summary: PreGenerateSummary = { at: now.toISOString(), hhmm, matched: 0, generated: 0, skipped: 0, failed: 0, members: [] };
  const db = getDb() as unknown as MinimalDb;

  let members: Array<{ id: string; briefing_time?: string }>;
  if (deps?.members) {
    members = deps.members.map((m) => ({ id: m.id, briefing_time: m.briefing_time ?? getMemberBriefingTime(m.id, db) }));
  } else {
    try {
      const rows = db
        .prepare(`SELECT id FROM members WHERE is_active = 1 AND deleted_at IS NULL ORDER BY created_at ASC`)
        .all() as Array<{ id: string }>;
      members = rows.map((r) => ({ id: r.id, briefing_time: getMemberBriefingTime(r.id, db) }));
    } catch (err) {
      log?.error(err, '[briefing] 预生成读取成员失败');
      return summary;
    }
  }

  const generate = deps?.generate ?? generateDailyBriefing;
  for (const m of members) {
    if (m.briefing_time !== hhmm) continue;
    summary.matched += 1;
    try {
      const existing = getBriefingByDate(briefDate, m.id);
      if (existing && existing.status === 'ok' && existing.personal_digest) {
        summary.skipped += 1;
        summary.members.push({ ownerId: m.id, action: 'skipped', digest_source: existing.personal_digest.source });
        continue;
      }
      const settings = (() => {
        try {
          return db
            .prepare(`SELECT weather_city, weather_province, weather_district FROM member_settings WHERE owner_id = ?`)
            .get(m.id) as { weather_city?: string | null; weather_province?: string | null; weather_district?: string | null } | undefined;
        } catch {
          return undefined;
        }
      })();
      const res = await generate({
        ownerId: m.id,
        date: briefDate,
        city: settings?.weather_city ?? undefined,
        province: settings?.weather_province ?? undefined,
        district: settings?.weather_district ?? undefined,
        force: false,
        skipLlm: false,
        log,
        now,
      });
      if (res.skipped) summary.skipped += 1;
      else summary.generated += 1;
      summary.members.push({
        ownerId: m.id,
        action: res.skipped ? 'skipped' : 'generated',
        digest_source: res.personalDigest?.source,
      });
    } catch (err) {
      summary.failed += 1;
      const msg = err instanceof Error ? err.message : String(err);
      summary.members.push({ ownerId: m.id, action: 'failed', error: msg });
      log?.error(err, `[briefing] 定时预生成失败 owner=${m.id}（不影响其他成员与服务）`);
    }
  }
  return summary;
}

let personalDigestTask: ScheduledTask | null = null;

/** 启动每分钟检查的定时预生成任务（东八区）；重复调用不重复注册 */
export function startPersonalBriefingSchedule(log?: Logger): void {
  if (personalDigestTask) return;
  personalDigestTask = cron.schedule(
    '* * * * *',
    () => {
      void preGeneratePersonalBriefings(log).catch((err) => {
        log?.error(err, '[briefing] personal_digest 定时任务异常');
      });
    },
    { timezone: 'Asia/Shanghai' },
  );
  log?.info?.('[briefing] personal_digest 定时预生成已启动（按成员 briefing_time，默认 07:15）');
}

export function stopPersonalBriefingSchedule(): void {
  personalDigestTask?.stop();
  personalDigestTask = null;
}
