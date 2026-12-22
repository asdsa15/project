/**
 * LifeOS v1.6 固定结构报告引擎（日 / 周 / 月）与 0.6 趋势数据。
 *
 * 设计要点：
 *  - 数字只来自 SQL 聚合（当前请求成员、已确认、未删除）；缺失项为 null / 明确标注，不按 0 计、不推断。
 *  - 事实表 facts 原样存库并传给模型；模型只输出四个字段的定性解读（概览/趋势/风险/建议），
 *    文本里凡出现事实表之外的数字，整句剔除；系统确定性数字句始终保留在每节开头。
 *  - 严格字数：解读正文字符数 ≤ 日 120 / 周 400 / 月 600（按非空白字符计，含数字与标点，比只数汉字更严格），
 *    超限在句子边界截断；关键数字另存于 facts 与「关键数字」章节，永不因截断丢失。
 *  - 快照：owner_id + period_type + period_key 唯一一条 is_current=1；重复生成默认返回历史，
 *    force=true 才重算并插入新版本，旧版本保留供审计。
 *  - 模型不可用/失败/输出不可用时回退模板化报告，status=degraded 且给出原因，绝不伪造 AI 结论。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { getDb, nowIso } from '../db/index.js';
import type { Member } from '../auth/index.js';
import { isLlmConfigured } from './llm.js';
import { meteredCompletion } from './quota.js';
import { HttpError } from './sync.js';
import {
  addDaysYmd,
  listYmdRange,
  previousMonth,
  previousWeekRangeUtc,
  shanghaiDayRangeUtc,
  shanghaiMonthRangeUtc,
  shanghaiMonthYmdRange,
  shanghaiWeekRangeUtc,
  shanghaiWeekStartYmd,
  shanghaiWeekYmdRange,
  shanghaiYmd,
} from './period.js';
import {
  computePeriodFinance,
  loadOwnerReimbLedger,
  summarizeReceivables,
  type ReceivableItem,
} from '../modules/v19/reimburse.js';

// ---------------------------------------------------------------------------
// 常量与类型
// ---------------------------------------------------------------------------

export const REPORT_TIMEZONE = 'Asia/Shanghai';
export const REPORT_CURRENCY = 'CNY';
export const REPORT_SCHEMA_VERSION = 1;
export const REPORT_PROMPT_VERSION = 'v1.6-reports-1';
/** 大额支出阈值（元，含）：单笔已确认支出 ≥ 500 元。 */
export const LARGE_EXPENSE_THRESHOLD = 500;
/** 睡眠/屏幕提醒阈值（小时）：仅用于确定性提醒，不做医学或因果结论。 */
export const SLEEP_LOW_HOURS = 7;
export const SCREEN_HIGH_HOURS = 8;

export const REPORT_TYPES = ['daily', 'weekly', 'monthly'] as const;
export type ReportType = (typeof REPORT_TYPES)[number];

export const REPORT_WORD_LIMITS: Record<ReportType, number> = {
  daily: 120,
  weekly: 400,
  monthly: 600,
};

export const REPORT_SECTION_TITLES = {
  overview: '概览',
  key_numbers: '关键数字',
  trends: '趋势/变化',
  risks: '风险/提醒',
  suggestions: '可执行建议',
  limitations: '数据局限',
} as const;
export type ReportSectionKey = keyof typeof REPORT_SECTION_TITLES;
export const REPORT_SECTION_ORDER: ReportSectionKey[] = [
  'overview',
  'key_numbers',
  'trends',
  'risks',
  'suggestions',
  'limitations',
];

export const NARRATIVE_KEYS = ['overview', 'trends', 'risks', 'suggestions'] as const;
export type NarrativeKey = (typeof NARRATIVE_KEYS)[number];

/** 各解读小节的字数配额，之和 == REPORT_WORD_LIMITS[type]。 */
export const SECTION_CHAR_BUDGETS: Record<ReportType, Record<NarrativeKey, number>> = {
  daily: { overview: 42, trends: 30, risks: 34, suggestions: 14 },
  weekly: { overview: 90, trends: 115, risks: 95, suggestions: 100 },
  monthly: { overview: 120, trends: 160, risks: 140, suggestions: 180 },
};

export type DegradedReason =
  | 'llm_not_configured'
  | 'llm_skipped'
  | 'llm_error'
  | 'llm_invalid_output'
  | 'llm_empty_output'
  | 'llm_numbers_rejected'
  | 'llm_output_too_long'
  | 'llm_unavailable'
  | 'legacy_import';

export const DEGRADED_MESSAGES: Record<DegradedReason, string> = {
  llm_not_configured: '未配置或未启用大模型，已生成模板化报告；数字来自程序统计，未编造。',
  llm_skipped: '本次按请求跳过模型解读，已生成模板化报告；数字来自程序统计。',
  llm_error: '大模型调用失败，已回退为模板化报告；数字来自程序统计，未编造。',
  llm_invalid_output: '模型返回内容无法解析，已回退为模板化报告；数字来自程序统计。',
  llm_empty_output: '模型未返回有效解读，已回退为模板化报告；数字来自程序统计。',
  llm_numbers_rejected: '模型解读包含与事实表不一致的数字，已剔除相关句子并回退为模板化报告。',
  llm_output_too_long: '模型解读全部超出字数上限，已回退为模板化报告并保留关键数字。',
  llm_unavailable: '模型解读不可用，已生成模板化报告；数字来自程序统计。',
  legacy_import: '由旧版报告原文导入快照，未保留结构化模型解读。',
};

export const TOTAL_BUDGET_LABELS = new Set(['总预算', '总', '合计', '全部', 'total', 'TOTAL', 'all', 'ALL']);

export type ReportSection = { key: ReportSectionKey; title: string; content: string };

/** v1.8：报告数字/异常的下钻元数据（前端按 route + filter 跳转到对应明细页）。 */
export type DrilldownFilter = Record<string, string | number | boolean | null>;
export type DrilldownMeta = {
  route: string;
  filter: DrilldownFilter;
  /** 下钻项的展示标签（如「疑似重复：餐饮 ¥25.50 × 2」） */
  label?: string;
};

export type ReportKeyNumberItem = {
  label: string;
  value: string;
  drilldown: DrilldownMeta;
};

export type ReportFacts = {
  type: ReportType;
  period_key: string;
  period_start: string;
  period_end: string;
  timezone: string;
  currency: string;
  generated_at: string;
  anchor_date: string;
  finance: {
    expense: number;
    income: number;
    net: number;
    expense_count: number;
    income_count: number;
    categories: Array<{ category: string; amount: number; count: number; share_pct: number; drilldown: DrilldownMeta }>;
    income_categories: Array<{ category: string; amount: number; count: number; share_pct: number; drilldown: DrilldownMeta }>;
  };
  previous: {
    period_key: string;
    period_start: string;
    period_end: string;
    expense: number;
    income: number;
    net: number;
  };
  change: {
    expense_delta: number;
    expense_ratio_pct: number | null;
    income_delta: number;
    income_ratio_pct: number | null;
    net_delta: number;
  };
  anomalies: {
    duplicate_groups: Array<{
      key: string;
      day: string;
      category: string;
      amount: number;
      count: number;
      total: number;
      drilldown: DrilldownMeta;
    }>;
    duplicate_transactions: number;
    duplicate_amount: number;
    duplicate_rule: string;
    /** 所有异常项的统一下钻入口：疑似重复 / 大额支出 / 预算超支 */
    drilldowns: DrilldownMeta[];
  };
  large_transactions: {
    threshold: number;
    count: number;
    total: number;
    items: Array<{
      id: string;
      amount: number;
      category: string;
      note: string | null;
      occurred_at: string;
      drilldown: DrilldownMeta;
    }>;
  };
  budgets: {
    month: string;
    has_any: boolean;
    has_total: boolean;
    derived_total: boolean;
    total_budget: number | null;
    total_spent: number;
    remaining: number | null;
    used_pct: number | null;
    over_budget: boolean;
    items: Array<{
      category: string;
      budget: number;
      spent: number;
      remaining: number;
      used_pct: number | null;
      status: string;
      over_budget: boolean;
      near_limit: boolean;
    }>;
  };
  /**
   * v1.9：待报销应收（单独列示，**不计入** finance.expense / finance.income）。
   * 生成时点余额：Σ(未删报销单 remaining_cents)，元。无报销单时 total=0、items=[]。
   */
  receivables: {
    total: number;
    total_cents: number;
    count: number;
    outstanding_count: number;
    open_count: number;
    partial_count: number;
    settled_count: number;
    written_off_count: number;
    items: ReceivableItem[];
    drilldown: DrilldownMeta;
  };
  /** v1.8：关键数字的结构化条目（与 key_numbers 文案同源，带下钻元数据） */
  key_numbers: ReportKeyNumberItem[];
  goals: Array<{
    title: string;
    goal_type: string;
    current_value: number;
    target_value: number;
    unit: string;
    progress_pct: number | null;
    deadline: string | null;
    status: string;
    overdue: boolean;
    due_soon: boolean;
  }>;
  sleep: {
    recorded_days: number;
    elapsed_days: number;
    missing_days: number;
    avg_hours: number | null;
    days_with_sleep: number;
  };
  screen: {
    avg_hours: number | null;
    days_with_screen: number;
  };
  exercise: { available: boolean; note: string };
  todos: {
    created: number;
    completed: number;
    completion_rate_pct: number | null;
  };
  focus: { sessions: number; minutes: number } | null;
};

export type ReportInterpreterInput = {
  member: { id: string; name: string };
  type: ReportType;
  system: string;
  user: string;
  facts: ReportFacts;
  maxTokens: number;
};
export type ReportInterpreter = (input: ReportInterpreterInput) => Promise<string>;

export type StructuredReport = {
  schema_version: number;
  prompt_version: string;
  type: ReportType;
  title: string;
  period_key: string;
  period_start: string;
  period_end: string;
  timezone: string;
  currency: string;
  status: 'ok' | 'degraded';
  degraded: boolean;
  degraded_reason: DegradedReason | null;
  degraded_message: string | null;
  llm_used: boolean;
  llm_model: string | null;
  llm_rejected_sentences: number;
  truncated: boolean;
  truncated_sections: NarrativeKey[];
  word_count: number;
  word_limit: number;
  counted_sections: NarrativeKey[];
  section_budgets: Record<NarrativeKey, number>;
  key_numbers: string;
  /** v1.8：关键数字条目（可缺省：历史快照没有该字段） */
  key_numbers_items?: ReportKeyNumberItem[];
  /** v1.8：异常下钻入口（可缺省：历史快照没有该字段） */
  anomalies_drilldowns?: DrilldownMeta[];
  sections: ReportSection[];
  facts: ReportFacts;
  source: 'engine' | 'legacy_weekly' | 'legacy_monthly' | 'legacy_import';
  generated_at: string;
};

export type ReportSnapshotView = {
  id: string;
  snapshot_id: string;
  owner_id: string;
  type: ReportType;
  period_type: ReportType;
  title: string;
  period_key: string;
  period_start: string;
  period_end: string;
  timezone: string;
  version: number;
  is_current: boolean;
  status: 'ok' | 'degraded';
  degraded: boolean;
  degraded_reason: DegradedReason | null;
  degraded_message: string | null;
  llm_used: boolean;
  llm_model: string | null;
  /** 模型输出中被剔除的「数字与事实不一致」句子数（用于审计/测试：数字改写绝不进正文） */
  llm_rejected_sentences: number;
  word_count: number;
  word_limit: number;
  truncated: boolean;
  truncated_sections: NarrativeKey[];
  generated_by: string;
  created_at: string;
  generated_at: string;
  source: string;
  key_numbers: string;
  sections: ReportSection[];
  facts: ReportFacts;
  report: StructuredReport;
  summary_markdown: string;
};

type SnapshotRow = {
  id: string;
  owner_id: string;
  period_type: ReportType;
  period_key: string;
  period_start: string;
  period_end: string;
  timezone: string;
  version: number;
  is_current: number;
  status: 'ok' | 'degraded';
  degraded: number;
  degraded_reason: string | null;
  degraded_message: string | null;
  llm_used: number;
  llm_model: string | null;
  report_json: string;
  facts_json: string;
  summary_markdown: string;
  word_count: number;
  word_limit: number;
  truncated: number;
  generated_by: string;
  created_at: string;
};

// ---------------------------------------------------------------------------
// 纯计算：金额、字符计数、截断、数字校验
// ---------------------------------------------------------------------------

function round2(n: number): number {
  return Math.round((n + Number.EPSILON) * 100) / 100;
}
function round1(n: number): number {
  return Math.round((n + Number.EPSILON) * 10) / 10;
}
function money(n: number): string {
  return `¥${round2(n).toFixed(2)}`;
}

type Change = { current: number; previous: number; delta: number; ratioPct: number | null; label: string };
function describeChange(currentRaw: number, previousRaw: number): Change {
  const current = round2(currentRaw);
  const previous = round2(previousRaw);
  const delta = round2(current - previous);
  if (previous === 0) {
    if (current > 0) return { current, previous, delta, ratioPct: null, label: '新增' };
    return { current, previous, delta, ratioPct: null, label: '持平' };
  }
  const ratioPct = Math.round(((current - previous) / previous) * 1000) / 10;
  const sign = ratioPct > 0 ? '+' : '';
  return { current, previous, delta, ratioPct, label: `${sign}${ratioPct.toFixed(1)}%` };
}

/**
 * 报告正文字数：按 Unicode 码点计数、忽略所有空白（换行/空格/制表符）。
 * 中文、数字、标点均计 1，因此结果 ≥ 纯汉字数，天然满足「中文字符 ≤ 上限」。
 */
export function countReportChars(text: string): number {
  return Array.from(String(text ?? '').replace(/\s+/g, '')).length;
}

/** 把文本切成完整句子（保留句末标点）。 */
export function splitSentences(text: string): string[] {
  const normalized = String(text ?? '').replace(/\r\n/g, '\n').replace(/[ \t]+/g, ' ').trim();
  if (!normalized) return [];
  const out: string[] = [];
  const re = /[^。！？!?；;\n]+[。！？!?；;]*/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(normalized))) {
    const s = m[0].trim();
    if (s) out.push(s);
  }
  return out;
}

/**
 * 在句子边界截断到 maxChars 以内：
 *  - 完整句子能放下多少放多少，结果以句末标点结尾；
 *  - 连第一句都放不下时退到分句边界（，、：）并加省略号（仍不切数字）；
 *  - 极端情况才按字符硬截断并加省略号，保证计数永不超过 maxChars。
 */
export function truncateAtSentenceBoundary(
  text: string,
  maxChars: number,
): { text: string; truncated: boolean } {
  const raw = String(text ?? '').trim();
  const limit = Math.max(0, Math.floor(maxChars));
  if (!raw) return { text: '', truncated: false };
  if (countReportChars(raw) <= limit) return { text: raw, truncated: false };
  if (limit === 0) return { text: '', truncated: true };
  const sentences = splitSentences(raw);
  let out = '';
  for (const s of sentences) {
    if (countReportChars(out + s) <= limit) {
      out += s;
    } else {
      break;
    }
  }
  if (out) return { text: out, truncated: true };
  // 连第一句都超限：退到分句边界，并保留省略号占 1 字
  const first = sentences[0] ?? raw;
  const clauseRe = /[^，,、：:]+[，,、：:]?/g;
  let clauseOut = '';
  let cm: RegExpExecArray | null;
  while ((cm = clauseRe.exec(first))) {
    const clause = cm[0];
    if (countReportChars(clauseOut + clause) + 1 <= limit) {
      clauseOut += clause;
    } else {
      break;
    }
  }
  clauseOut = clauseOut.replace(/[，,、：:]+$/, '');
  if (clauseOut) return { text: `${clauseOut}…`, truncated: true };
  const chars = Array.from(first);
  return { text: `${chars.slice(0, Math.max(0, limit - 1)).join('')}…`, truncated: true };
}

const NUMBER_TOKEN_RE =
  /(?:[¥￥$]\s*)?-?\d[\d,]*(?:\.\d+)?(?:\s*(?:%|‰|万|千|百|元|小时|分钟|分|秒|天|日|周|月|年|次|笔|条|个|项|组|岁|公里|千米|公斤|kg|km|g|ml|L|h))?/g;

/** 带单位的数字必须与「同类单位」的事实数值精确相等：12.5 可以是 12.5% 的占比，但不能被写成 12.5 小时。 */
const PCT_KEY_RE = /(_pct|_percent|_percentage|pct|percent|percentage)$/i;
const HOURS_KEY_RE = /(^|_)(avg_)?hours?$/i;

function addAllowedNumber(n: number, out: Set<string>): void {
  if (!Number.isFinite(n)) return;
  for (const v of [n, Math.abs(n)]) {
    out.add(String(v));
    out.add(v.toFixed(1));
    out.add(v.toFixed(2));
    out.add(String(Math.round(v)));
    if (Number.isInteger(v)) {
      const s = String(Math.abs(Math.trunc(v)));
      if (s.length > 3) out.add(s.replace(/\B(?=(\d{3})+(?!\d))/g, ','));
    }
  }
}

function addTaggedNumber(tag: 'pct' | 'hours', n: number, out: Set<string>): void {
  if (!Number.isFinite(n)) return;
  for (const v of [n, Math.abs(n)]) {
    out.add(`#${tag}:${String(v)}`);
    out.add(`#${tag}:${v.toFixed(1)}`);
    out.add(`#${tag}:${v.toFixed(2)}`);
  }
}

function collectAllowedNumbers(value: unknown, out: Set<string>, keyName: string | null = null): void {
  if (typeof value === 'number') {
    addAllowedNumber(value, out);
    if (keyName && PCT_KEY_RE.test(keyName)) addTaggedNumber('pct', value, out);
    if (keyName && HOURS_KEY_RE.test(keyName)) addTaggedNumber('hours', value, out);
  } else if (Array.isArray(value)) {
    for (const v of value) collectAllowedNumbers(v, out, keyName);
  } else if (value && typeof value === 'object') {
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) collectAllowedNumbers(v, out, k);
  }
}

/** 把任意事实对象/统计对象中的数值收集为允许模型引用的数字集合（用于清洗旧版日报/月报的模型解读）。 */
export function allowedNumberSet(value: unknown): Set<string> {
  const out = new Set<string>();
  collectAllowedNumbers(value, out);
  return out;
}

function isAllowedNumberToken(token: string, allowed: Set<string>): boolean {
  const compact = token.replace(/[¥￥$\s,]/g, '');
  const unit = /[%‰]$/.test(compact) ? 'pct' : /(小时|h)$/i.test(compact) ? 'hours' : null;
  const stripped = token
    .replace(/[¥￥$\s,]/g, '')
    .replace(/(?:%|‰|万|千|百|元|小时|分钟|分|秒|天|日|周|月|年|次|笔|条|个|项|组|岁|公里|千米|公斤|kg|km|g|ml|L|h)$/i, '');
  const n = Number(stripped);
  if (!Number.isFinite(n)) return false;
  // 只接受与事实数值精确相等的写法（含 ¥/千分位/小数补零等格式差异）。
  // 不能拿四舍五入后的整数做容差：模型把 3 写成 3.3、13 写成 12.5 都属于改写数字。
  const canon = String(n);
  if (unit) {
    // 百分比 / 小时数必须命中同类单位的事实字段（*_pct / *_hours），不能借用别的字段里碰巧相同的数值
    const variants = [stripped, canon, String(Math.abs(n))].map((v) => `#${unit}:${v}`);
    return variants.some((v) => allowed.has(v));
  }
  return allowed.has(stripped) || allowed.has(canon) || allowed.has(String(Math.abs(n)));
}

/**
 * 清洗模型定性文本：去掉 Markdown 装饰，逐句检查数字 token。
 * 只要句中出现事实表里不存在的数字（金额/百分比/计数/带单位数字），整句丢弃并计数。
 * 返回的句子都是完整句；不含任何数字的定性句子天然保留。
 */
export function sanitizeNarrativeNumbers(
  raw: string,
  allowed: Set<string>,
): { text: string; rejected: number; kept: number } {
  const cleaned = String(raw ?? '')
    .replace(/```[a-zA-Z]*/g, ' ')
    .replace(/[*_`#>]+/g, '')
    .replace(/^\s*[-•·]\s*/gm, '')
    .replace(/\r\n/g, '\n')
    .trim();
  const sentences = splitSentences(cleaned);
  const kept: string[] = [];
  let rejected = 0;
  for (const s of sentences) {
    const tokens = s.match(NUMBER_TOKEN_RE) ?? [];
    const bad = tokens.some((t) => !isAllowedNumberToken(t, allowed));
    if (bad) {
      rejected += 1;
      continue;
    }
    let t = s.trim();
    if (!/[。！？!?；;…]$/.test(t)) t += '。';
    if (t) kept.push(t);
  }
  return { text: kept.join(''), rejected, kept: kept.length };
}

function joinClauses(prefix: string, clauses: string[], maxChars: number, ending = '。'): string {
  if (clauses.length === 0) return prefix ? `${prefix}${ending}` : '';
  const chosen: string[] = [];
  let overflow = false;
  for (const c of clauses) {
    const candidate = `${prefix}${[...chosen, c].join('；')}${ending}`;
    if (countReportChars(candidate) <= maxChars) {
      chosen.push(c);
    } else {
      overflow = true;
      // 子句放不下时跳过它继续尝试后面的短子句：风险小节里「疑似重复」比第三条超支更值得保留
      continue;
    }
  }
  if (chosen.length === 0) {
    const first = `${prefix}${clauses[0]}`;
    const full = `${first}${ending}`;
    if (countReportChars(full) <= maxChars) return full;
    const cut = truncateAtSentenceBoundary(first, maxChars);
    return cut.text;
  }
  if (overflow && chosen.length < clauses.length) {
    // 截断发生在子句边界：用省略号告知还有更多内容
    return `${prefix}${chosen.join('；')}…`;
  }
  return `${prefix}${chosen.join('；')}${ending}`;
}

// ---------------------------------------------------------------------------
// 时间区间解析（Asia/Shanghai 左闭右开）
// ---------------------------------------------------------------------------

export type ResolvedPeriod = {
  type: ReportType;
  period_key: string;
  period_start: string;
  period_end: string;
  start_utc: [string, string];
  prev_key: string;
  prev_start: string;
  prev_end: string;
  prev_utc: [string, string];
  title: string;
  label: string;
  prev_label: string;
};

const YMD_RE = /^\d{4}-\d{2}-\d{2}$/;
const YM_RE = /^\d{4}-(0[1-9]|1[0-2])$/;

function badPeriod(message: string): never {
  throw new HttpError(400, 'invalid_period', message);
}

function dayRangeOrThrow(ymd: string): [string, string] {
  try {
    return shanghaiDayRangeUtc(ymd);
  } catch {
    return badPeriod(`无效日期：${ymd}（应为 YYYY-MM-DD）`);
  }
}

function weekRangeOrThrow(weekStart: string): [string, string] {
  try {
    return shanghaiWeekRangeUtc(weekStart);
  } catch {
    return badPeriod(`无效周起始日：${weekStart}`);
  }
}

function monthRangeOrThrow(month: string): [string, string] {
  try {
    return shanghaiMonthRangeUtc(month);
  } catch {
    return badPeriod(`无效月份：${month}（应为 YYYY-MM）`);
  }
}

/**
 * 解析报告周期：date 为锚点日（默认上海今天），period 为显式周期键（日 YYYY-MM-DD / 周内任意日期，归一为周一 /
 * 月 YYYY-MM）。date 与 period 只能传一个。非法值抛 400 HttpError。
 */
export function resolveReportPeriod(
  type: ReportType,
  opts: { date?: string; period?: string } = {},
  now: Date = new Date(),
): ResolvedPeriod {
  if (!REPORT_TYPES.includes(type)) badPeriod(`不支持的报告类型：${String(type)}`);
  if (opts.date !== undefined && opts.period !== undefined) {
    throw new HttpError(400, 'invalid_body', 'date 与 period 只能传一个');
  }
  const today = shanghaiYmd(now);
  if (type === 'daily') {
    const raw = opts.period ?? opts.date ?? today;
    if (!YMD_RE.test(raw)) badPeriod(`无效日期：${raw}（应为 YYYY-MM-DD）`);
    const key = raw;
    const utc = dayRangeOrThrow(key);
    const prevKey = addDaysYmd(key, -1);
    return {
      type,
      period_key: key,
      period_start: key,
      period_end: addDaysYmd(key, 1),
      start_utc: utc,
      prev_key: prevKey,
      prev_start: prevKey,
      prev_end: key,
      prev_utc: dayRangeOrThrow(prevKey),
      title: `个人日报 · ${key}`,
      label: '今日',
      prev_label: '昨日',
    };
  }
  if (type === 'weekly') {
    const anchor = opts.period ?? opts.date ?? today;
    if (!YMD_RE.test(anchor)) badPeriod(`无效周日期：${anchor}（应为 YYYY-MM-DD）`);
    dayRangeOrThrow(anchor);
    const key = shanghaiWeekStartYmd(anchor);
    const [start, end] = shanghaiWeekYmdRange(key);
    const prevKey = addDaysYmd(key, -7);
    const [prevStart, prevEnd] = shanghaiWeekYmdRange(prevKey);
    return {
      type,
      period_key: key,
      period_start: start,
      period_end: end,
      start_utc: weekRangeOrThrow(key),
      prev_key: prevKey,
      prev_start: prevStart,
      prev_end: prevEnd,
      prev_utc: previousWeekRangeUtc(key),
      title: `个人周报 · ${key} 起`,
      label: '本周',
      prev_label: '上周',
    };
  }
  const rawMonth = opts.period ?? (opts.date !== undefined ? (YMD_RE.test(opts.date) ? opts.date.slice(0, 7) : opts.date) : today.slice(0, 7));
  if (!YM_RE.test(rawMonth)) badPeriod(`无效月份：${rawMonth}（应为 YYYY-MM）`);
  const key = rawMonth;
  const utc = monthRangeOrThrow(key);
  const [start, end] = shanghaiMonthYmdRange(key);
  const prevKey = previousMonth(key);
  const [prevStart, prevEnd] = shanghaiMonthYmdRange(prevKey);
  return {
    type,
    period_key: key,
    period_start: start,
    period_end: end,
    start_utc: utc,
    prev_key: prevKey,
    prev_start: prevStart,
    prev_end: prevEnd,
    prev_utc: monthRangeOrThrow(prevKey),
    title: `个人月度报告 · ${key}`,
    label: '本月',
    prev_label: '上月',
  };
}

// ---------------------------------------------------------------------------
// 事实表：全部 SQL 聚合（仅当前成员、已确认、未删除）
// ---------------------------------------------------------------------------

type TypeTotalRow = { type: string; total: number | null; cnt: number };
type CategoryRow = { type: string; category: string; total: number | null; cnt: number };

/**
 * v1.9 统一财务口径（与 ai-data / reconcile 复用 `modules/v19/reimburse.ts` 的同一纯函数聚合）：
 *  - expense（"支出"）= 个人真实消费（净消费）：原始支出 − 可报销部分(E) + 核销转个人承担(W) − 关联退款；
 *  - income（"收入"）= 普通收入：排除 kind='refund' 退款冲减与已关联结算的报销到账；
 *  - 无报销单 / 无退款 / 无结算到账的旧数据：与旧 SQL 直接求和结果完全一致。
 */
function queryTypeTotals(db: Database.Database, ownerId: string, range: [string, string]): Map<string, { total: number; count: number }> {
  const fin = computePeriodFinance(db, ownerId, range[0], range[1]);
  const out = new Map<string, { total: number; count: number }>();
  if (fin.expense_count > 0) out.set('expense', { total: round2(fin.expense), count: fin.expense_count });
  if (fin.income_count > 0) out.set('income', { total: round2(fin.income), count: fin.income_count });
  return out;
}

function queryCategories(db: Database.Database, ownerId: string, range: [string, string]): CategoryRow[] {
  const fin = computePeriodFinance(db, ownerId, range[0], range[1]);
  const rows: CategoryRow[] = [
    ...fin.categories.map((c) => ({ type: 'expense', category: c.category, total: round2(c.amount), cnt: c.count })),
    ...fin.income_categories.map((c) => ({ type: 'income', category: c.category, total: round2(c.amount), cnt: c.count })),
  ];
  // 与旧 SQL `ORDER BY type ASC, total DESC, category ASC`（BINARY 排序）保持一致的次序
  rows.sort((a, b) => {
    if (a.type !== b.type) return a.type < b.type ? -1 : 1;
    const ta = Number(a.total ?? 0);
    const tb = Number(b.total ?? 0);
    if (ta !== tb) return tb - ta;
    return a.category < b.category ? -1 : a.category > b.category ? 1 : 0;
  });
  return rows;
}

type BudgetItemFacts = ReportFacts['budgets']['items'][number];

function collectBudgetFacts(
  db: Database.Database,
  ownerId: string,
  month: string,
): ReportFacts['budgets'] {
  const monthUtc = monthRangeOrThrow(month);
  const totals = queryTypeTotals(db, ownerId, monthUtc);
  const totalSpent = round2(totals.get('expense')?.total ?? 0);
  const catRows = queryCategories(db, ownerId, monthUtc);
  const spentByCategory = new Map<string, number>();
  for (const r of catRows) {
    if (r.type !== 'expense') continue;
    spentByCategory.set(r.category, round2(Number(r.total ?? 0)));
  }
  const budgetRows = db
    .prepare(`SELECT category, amount FROM budgets WHERE owner_id = ? AND month = ? AND deleted_at IS NULL`)
    .all(ownerId, month) as Array<{ category: string | null; amount: number | null }>;
  const items: BudgetItemFacts[] = [];
  let explicitTotalSum = 0;
  let hasTotal = false;
  let categoryBudgetSum = 0;
  for (const b of budgetRows) {
    const category = String(b.category ?? '').trim() || '未分类';
    const amount = round2(Number(b.amount ?? 0));
    if (TOTAL_BUDGET_LABELS.has(category)) {
      hasTotal = true;
      explicitTotalSum = round2(explicitTotalSum + amount);
      continue;
    }
    const spent = spentByCategory.get(category) ?? 0;
    const remaining = round2(amount - spent);
    const usedPct = amount > 0 ? round1((spent / amount) * 100) : null;
    const over = amount > 0 && spent > amount;
    const status = over
      ? '超支'
      : amount > 0 && spent === amount
        ? '已用尽'
        : usedPct !== null && usedPct >= 80
          ? '接近上限'
          : '正常';
    categoryBudgetSum = round2(categoryBudgetSum + amount);
    items.push({
      category,
      budget: amount,
      spent,
      remaining,
      used_pct: usedPct,
      status,
      over_budget: over,
      near_limit: !over && usedPct !== null && usedPct >= 80,
    });
  }
  items.sort((a, b) => (b.used_pct ?? -1) - (a.used_pct ?? -1) || b.budget - a.budget || a.category.localeCompare(b.category));
  const hasAny = hasTotal || items.length > 0;
  const derivedTotal = hasAny && !hasTotal;
  const totalBudget = hasTotal ? explicitTotalSum : derivedTotal ? categoryBudgetSum : null;
  const remaining = totalBudget === null ? null : round2(totalBudget - totalSpent);
  const usedPct = totalBudget !== null && totalBudget > 0 ? round1((totalSpent / totalBudget) * 100) : null;
  const overBudget = totalBudget !== null && totalBudget > 0 && totalSpent > totalBudget;
  return {
    month,
    has_any: hasAny,
    has_total: hasTotal,
    derived_total: derivedTotal,
    total_budget: totalBudget,
    total_spent: totalSpent,
    remaining,
    used_pct: usedPct,
    over_budget: overBudget,
    items,
  };
}

function queryMetrics(db: Database.Database, ownerId: string, startYmd: string, endYmd: string) {
  try {
    return db
      .prepare(
        `SELECT metric_date, sleep_duration_min, screen_time_min
           FROM daily_metrics
          WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ?
          ORDER BY metric_date ASC`,
      )
      .all(ownerId, startYmd, endYmd) as Array<{
      metric_date: string;
      sleep_duration_min: number | null;
      screen_time_min: number | null;
    }>;
  } catch {
    return [] as Array<{ metric_date: string; sleep_duration_min: number | null; screen_time_min: number | null }>;
  }
}

function todosCompletionColumn(db: Database.Database): 'completed_at' | 'updated_at' {
  try {
    const cols = db.prepare(`PRAGMA table_info(todos)`).all() as Array<{ name: string }>;
    return cols.some((c) => c.name === 'completed_at') ? 'completed_at' : 'updated_at';
  } catch {
    return 'updated_at';
  }
}

function parseStartedAtMs(raw: string): number | null {
  const s = String(raw ?? '').trim();
  if (!s) return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    const t = Date.parse(`${s}T00:00:00+08:00`);
    return Number.isFinite(t) ? t : null;
  }
  if (/^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(s)) {
    const t = Date.parse(`${s.replace(' ', 'T')}+08:00`);
    return Number.isFinite(t) ? t : null;
  }
  const t = Date.parse(s);
  return Number.isFinite(t) ? t : null;
}

function queryFocusSummary(
  db: Database.Database,
  ownerId: string,
  rangeUtc: [string, string],
): { sessions: number; minutes: number } | null {
  try {
    const rows = db
      .prepare(`SELECT started_at, duration_sec FROM focus_sessions WHERE owner_id = ? AND deleted_at IS NULL`)
      .all(ownerId) as Array<{ started_at: string; duration_sec: number | null }>;
    const from = Date.parse(rangeUtc[0]);
    const to = Date.parse(rangeUtc[1]);
    if (!Number.isFinite(from) || !Number.isFinite(to)) return null;
    let sessions = 0;
    let seconds = 0;
    for (const row of rows) {
      const ms = parseStartedAtMs(row.started_at);
      if (ms === null || ms < from || ms >= to) continue;
      sessions += 1;
      seconds += Math.max(0, Number(row.duration_sec) || 0);
    }
    return { sessions, minutes: Math.round(seconds / 60) };
  } catch {
    return null;
  }
}

/**
 * 采集某成员某周期的事实表。所有查询都带 owner_id = member.id；金额/计数由 SQL 聚合后再按分四舍五入。
 * 可接受 ownerId 字符串（路由层传 req.member.id），不会读取他人或家庭共享数据。
 */
export function collectReportFacts(
  db: Database.Database,
  ownerId: string,
  period: ResolvedPeriod,
  now: Date = new Date(),
): ReportFacts {
  const todayYmd = shanghaiYmd(now);
  const curTotals = queryTypeTotals(db, ownerId, period.start_utc);
  const prevTotals = queryTypeTotals(db, ownerId, period.prev_utc);
  const expense = round2(curTotals.get('expense')?.total ?? 0);
  const income = round2(curTotals.get('income')?.total ?? 0);
  const expenseCount = curTotals.get('expense')?.count ?? 0;
  const incomeCount = curTotals.get('income')?.count ?? 0;
  const net = round2(income - expense);
  const prevExpense = round2(prevTotals.get('expense')?.total ?? 0);
  const prevIncome = round2(prevTotals.get('income')?.total ?? 0);
  const prevNet = round2(prevIncome - prevExpense);

  const catRows = queryCategories(db, ownerId, period.start_utc);
  const mapCats = (type: 'expense' | 'income') => {
    const list = catRows
      .filter((r) => r.type === type)
      .map((r) => ({ category: r.category, amount: round2(Number(r.total ?? 0)), count: Number(r.cnt ?? 0) }));
    const total = round2(list.reduce((s, r) => s + r.amount, 0));
    return list.map((r) => ({
      ...r,
      share_pct: total > 0 ? round1((r.amount / total) * 100) : 0,
    }));
  };
  const categories = mapCats('expense');
  const incomeCategories = mapCats('income');

  // 疑似重复：同一成员、同一天（上海自然日）、同金额、同分类的已确认支出出现 ≥ 2 笔
  const dupRows = db
    .prepare(
      `SELECT COALESCE(NULLIF(TRIM(category), ''), '未分类') AS category,
              ROUND(amount, 2) AS amount, date(occurred_at, '+8 hours') AS day,
              COUNT(*) AS cnt, ROUND(SUM(amount), 2) AS total
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'
          AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')
          AND occurred_at >= ? AND occurred_at < ?
        GROUP BY ROUND(amount, 2), COALESCE(NULLIF(TRIM(category), ''), '未分类'), date(occurred_at, '+8 hours')
       HAVING COUNT(*) > 1
        ORDER BY day DESC, amount DESC, category ASC`,
    )
    .all(ownerId, period.start_utc[0], period.start_utc[1]) as Array<{
    category: string;
    amount: number;
    day: string;
    cnt: number;
    total: number;
  }>;
  const duplicateGroups = dupRows.map((r) => ({
    key: `${r.day}|${r.category}|${round2(Number(r.amount)).toFixed(2)}`,
    day: r.day,
    category: r.category,
    amount: round2(Number(r.amount)),
    count: Number(r.cnt),
    total: round2(Number(r.total)),
  }));
  const duplicateTransactions = duplicateGroups.reduce((s, g) => s + g.count, 0);
  const duplicateAmount = round2(duplicateGroups.reduce((s, g) => s + g.total, 0));

  // 大额支出：单笔 ≥ LARGE_EXPENSE_THRESHOLD；聚合总数 + 明细前 10 笔
  const largeAgg = db
    .prepare(
      `SELECT COUNT(*) AS cnt, ROUND(COALESCE(SUM(amount), 0), 2) AS total
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'
          AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')
          AND occurred_at >= ? AND occurred_at < ? AND amount >= ?`,
    )
    .get(ownerId, period.start_utc[0], period.start_utc[1], LARGE_EXPENSE_THRESHOLD) as {
    cnt: number;
    total: number | null;
  };
  const largeItems = db
    .prepare(
      `SELECT id, ROUND(amount, 2) AS amount, COALESCE(NULLIF(TRIM(category), ''), '未分类') AS category, note, occurred_at
         FROM transactions
        WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'
          AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')
          AND occurred_at >= ? AND occurred_at < ? AND amount >= ?
        ORDER BY amount DESC, occurred_at DESC, id ASC
        LIMIT 10`,
    )
    .all(ownerId, period.start_utc[0], period.start_utc[1], LARGE_EXPENSE_THRESHOLD) as Array<{
    id: string;
    amount: number;
    category: string;
    note: string | null;
    occurred_at: string;
  }>;

  // 预算：按周期起始日所在月份（日/月即当期月份；跨月周按周一起始月）
  const budgetMonth = period.period_start.slice(0, 7);
  const budgets = collectBudgetFacts(db, ownerId, budgetMonth);

  // v1.9：待报销应收（单独字段，当前余额；不计入支出/收入）
  const reimbLedger = loadOwnerReimbLedger(db, ownerId);
  const recvSummary = summarizeReceivables(reimbLedger);
  const receivables: ReportFacts['receivables'] = {
    total: recvSummary.total,
    total_cents: recvSummary.total_cents,
    count: recvSummary.count,
    outstanding_count: recvSummary.outstanding_count,
    open_count: recvSummary.open_count,
    partial_count: recvSummary.partial_count,
    settled_count: recvSummary.settled_count,
    written_off_count: recvSummary.written_off_count,
    items: recvSummary.items,
    drilldown: {
      route: 'reimbursements',
      filter: { status: 'open' },
      label: `待报销应收：${money(recvSummary.total)}（${recvSummary.outstanding_count} 笔）`,
    },
  };

  // 目标：当前活跃目标（进度为生成时当前值，非历史期末值）
  let goalRows: Array<{
    title: string;
    goal_type: string;
    current_value: number | null;
    target_value: number | null;
    unit: string | null;
    deadline: string | null;
    status: string;
  }> = [];
  try {
    goalRows = db
      .prepare(
        `SELECT title, goal_type, current_value, target_value, unit, deadline, status
           FROM goals WHERE owner_id = ? AND deleted_at IS NULL AND status = 'active'`,
      )
      .all(ownerId) as typeof goalRows;
  } catch {
    goalRows = [];
  }
  const soonLimit = addDaysYmd(todayYmd, 7);
  const goals: ReportFacts['goals'] = goalRows
    .map((g) => {
      const current = Number(g.current_value ?? 0);
      const target = Number(g.target_value ?? 0);
      const progress = target > 0 ? round1((current / target) * 100) : null;
      const deadline = g.deadline ? String(g.deadline).slice(0, 10) : null;
      const validDeadline = deadline && YMD_RE.test(deadline) ? deadline : null;
      return {
        title: g.title,
        goal_type: g.goal_type,
        current_value: current,
        target_value: target,
        unit: g.unit ?? '',
        progress_pct: progress,
        deadline: validDeadline,
        status: g.status,
        overdue: validDeadline !== null && validDeadline < todayYmd,
        due_soon: validDeadline !== null && validDeadline >= todayYmd && validDeadline <= soonLimit,
      };
    })
    .sort((a, b) => (a.deadline ?? '9999-99-99').localeCompare(b.deadline ?? '9999-99-99') || a.title.localeCompare(b.title));

  // 作息：只统计已过去的日子；缺失不按 0
  const metrics = queryMetrics(db, ownerId, period.period_start, period.period_end);
  const elapsedEndExclusive =
    todayYmd < period.period_start
      ? period.period_start
      : todayYmd >= period.period_end
        ? period.period_end
        : addDaysYmd(todayYmd, 1);
  const elapsedDates = listYmdRange(period.period_start, elapsedEndExclusive);
  const recordedSet = new Set(metrics.map((m) => m.metric_date));
  const sleepValues = metrics.map((m) => m.sleep_duration_min).filter((v): v is number => typeof v === 'number' && Number.isFinite(v));
  const screenValues = metrics.map((m) => m.screen_time_min).filter((v): v is number => typeof v === 'number' && Number.isFinite(v));
  const sleepAvg = sleepValues.length > 0 ? round1(sleepValues.reduce((s, v) => s + v, 0) / sleepValues.length / 60) : null;
  const screenAvg = screenValues.length > 0 ? round1(screenValues.reduce((s, v) => s + v, 0) / screenValues.length / 60) : null;

  // 待办：只取本人（owner_id = member.id），不含家庭共享（owner_id IS NULL）
  const completedCol = todosCompletionColumn(db);
  let todoCreated = 0;
  let todoDone = 0;
  try {
    todoCreated = (
      db
        .prepare(
          `SELECT COUNT(*) AS c FROM todos
            WHERE owner_id = ? AND deleted_at IS NULL AND created_at >= ? AND created_at < ?`,
        )
        .get(ownerId, period.start_utc[0], period.start_utc[1]) as { c: number }
    ).c;
    todoDone = (
      db
        .prepare(
          `SELECT COUNT(*) AS c FROM todos
            WHERE owner_id = ? AND deleted_at IS NULL AND is_completed = 1
              AND ${completedCol} >= ? AND ${completedCol} < ?`,
        )
        .get(ownerId, period.start_utc[0], period.start_utc[1]) as { c: number }
    ).c;
  } catch {
    todoCreated = 0;
    todoDone = 0;
  }
  const completionRate = todoCreated > 0 ? round1((todoDone / todoCreated) * 100) : null;
  const focus = queryFocusSummary(db, ownerId, period.start_utc);

  const expenseChange = describeChange(expense, prevExpense);
  const incomeChange = describeChange(income, prevIncome);

  // v1.8：下钻元数据（确定性地由同一事实表派生；route 为前端明细页标识，filter 可直接用于查询）
  const rangeFilter = { from: period.period_start, to: period.period_end };
  const categoriesWithDd = categories.map((c) => ({
    ...c,
    drilldown: { route: 'transactions', filter: { type: 'expense', category: c.category, ...rangeFilter } } satisfies DrilldownMeta,
  }));
  const incomeCategoriesWithDd = incomeCategories.map((c) => ({
    ...c,
    drilldown: { route: 'transactions', filter: { type: 'income', category: c.category, ...rangeFilter } } satisfies DrilldownMeta,
  }));
  const duplicateGroupsWithDd = duplicateGroups.map((g) => ({
    ...g,
    drilldown: {
      route: 'transactions',
      filter: { category: g.category, amount: g.amount, date: g.day, ...rangeFilter },
      label: `疑似重复：${g.category} ${money(g.amount)} × ${g.count}`,
    } satisfies DrilldownMeta,
  }));
  const largeItemsWithDd = largeItems.map((r) => ({
    id: r.id,
    amount: round2(Number(r.amount)),
    category: r.category,
    note: r.note ?? null,
    occurred_at: r.occurred_at,
    drilldown: {
      route: 'transactions',
      filter: { transaction_id: r.id, ...rangeFilter },
      label: `大额支出：${r.category} ${money(Number(r.amount))}`,
    } satisfies DrilldownMeta,
  }));
  const anomaliesDrilldowns: DrilldownMeta[] = [
    ...duplicateGroupsWithDd.map((g) => g.drilldown),
    ...largeItemsWithDd.map((i) => i.drilldown),
    ...budgets.items
      .filter((b) => b.over_budget)
      .map((b) => ({
        route: 'budgets',
        filter: { month: budgets.month, category: b.category },
        label: `预算超支：${b.category}`,
      })),
  ];
  const keyNumbers: ReportKeyNumberItem[] = [
    { label: '支出', value: money(expense), drilldown: { route: 'transactions', filter: { type: 'expense', ...rangeFilter } } },
    { label: '收入', value: money(income), drilldown: { route: 'transactions', filter: { type: 'income', ...rangeFilter } } },
    { label: '结余', value: money(net), drilldown: { route: 'reports', filter: { type: period.type, period: period.period_key } } },
  ];
  if (budgets.total_budget !== null && budgets.has_any) {
    keyNumbers.push({
      label: '预算已用',
      value: budgets.used_pct === null ? `—（${budgets.month}）` : `${budgets.used_pct.toFixed(1)}%（${budgets.month}）`,
      drilldown: { route: 'budgets', filter: { month: budgets.month } },
    });
  }
  if (sleepAvg !== null) {
    keyNumbers.push({
      label: '睡眠均值',
      value: `${sleepAvg.toFixed(1)}h`,
      drilldown: { route: 'health', filter: { metric: 'sleep', ...rangeFilter } },
    });
  }
  if (screenAvg !== null) {
    keyNumbers.push({
      label: '屏幕均值',
      value: `${screenAvg.toFixed(1)}h`,
      drilldown: { route: 'health', filter: { metric: 'screen', ...rangeFilter } },
    });
  }
  if (duplicateGroups.length > 0) {
    keyNumbers.push({
      label: '疑似重复',
      value: `${duplicateGroups.length} 组`,
      drilldown: { route: 'transactions', filter: { duplicate: true, ...rangeFilter } },
    });
  }

  return {
    type: period.type,
    period_key: period.period_key,
    period_start: period.period_start,
    period_end: period.period_end,
    timezone: REPORT_TIMEZONE,
    currency: REPORT_CURRENCY,
    generated_at: now.toISOString(),
    anchor_date: todayYmd,
    finance: {
      expense,
      income,
      net,
      expense_count: expenseCount,
      income_count: incomeCount,
      categories: categoriesWithDd,
      income_categories: incomeCategoriesWithDd,
    },
    previous: {
      period_key: period.prev_key,
      period_start: period.prev_start,
      period_end: period.prev_end,
      expense: prevExpense,
      income: prevIncome,
      net: prevNet,
    },
    change: {
      expense_delta: expenseChange.delta,
      expense_ratio_pct: expenseChange.ratioPct,
      income_delta: incomeChange.delta,
      income_ratio_pct: incomeChange.ratioPct,
      net_delta: round2(net - prevNet),
    },
    anomalies: {
      duplicate_groups: duplicateGroupsWithDd,
      duplicate_transactions: duplicateTransactions,
      duplicate_amount: duplicateAmount,
      duplicate_rule: '同一成员、同一上海自然日、同金额、同分类的已确认支出出现 ≥2 笔',
      drilldowns: anomaliesDrilldowns,
    },
    large_transactions: {
      threshold: LARGE_EXPENSE_THRESHOLD,
      count: Number(largeAgg.cnt ?? 0),
      total: round2(Number(largeAgg.total ?? 0)),
      items: largeItemsWithDd,
    },
    // 注意：budgets 结构保持既有字段不变（旧检查脚本对 items 做 deepEqual）；预算下钻入口统一在 anomalies.drilldowns / key_numbers 中
    budgets,
    receivables,
    key_numbers: keyNumbers,
    goals,
    sleep: {
      recorded_days: metrics.length,
      elapsed_days: elapsedDates.length,
      missing_days: elapsedDates.filter((d) => !recordedSet.has(d)).length,
      avg_hours: sleepAvg,
      days_with_sleep: sleepValues.length,
    },
    screen: {
      avg_hours: screenAvg,
      days_with_screen: screenValues.length,
    },
    exercise: {
      available: false,
      note: '当前版本没有运动数据来源，未纳入统计（不推断、不补 0）。',
    },
    todos: {
      created: todoCreated,
      completed: todoDone,
      completion_rate_pct: completionRate,
    },
    focus,
  };
}

// ---------------------------------------------------------------------------
// 模板（确定性、无模型也能生成；每节不超过配额）
// ---------------------------------------------------------------------------

function riskClauses(type: ReportType, facts: ReportFacts): string[] {
  const out: string[] = [];
  const b = facts.budgets;
  // 超支分类按“超了多少”从大到小排，保证日/周字数紧张时优先保留金额最大的超支事实
  const overItems = b.items
    .filter((i) => i.over_budget)
    .sort((a, c) => (c.spent - c.budget) - (a.spent - a.budget) || c.spent - a.spent);
  const nearItems = b.items.filter((i) => i.near_limit);
  if (b.over_budget && b.total_budget !== null) {
    out.push(`总预算超支${money(Math.max(0, b.total_spent - b.total_budget))}`);
  }
  for (const i of overItems) out.push(`${i.category}预算超支${money(Math.max(0, i.spent - i.budget))}`);
  if (!b.over_budget && b.has_total && b.used_pct !== null && b.used_pct >= 80) {
    out.push(`总预算已用${b.used_pct.toFixed(1)}%`);
  }
  for (const i of nearItems) out.push(`${i.category}预算已用${(i.used_pct ?? 0).toFixed(1)}%`);
  const dupGroups = facts.anomalies.duplicate_groups.length;
  if (dupGroups > 0) out.push(`疑似重复${dupGroups}组`);
  if (facts.large_transactions.count > 0 && type !== 'daily') {
    out.push(`大额支出${facts.large_transactions.count}笔合计${money(facts.large_transactions.total)}`);
  }
  const overdue = facts.goals.filter((g) => g.overdue).length;
  const dueSoon = facts.goals.filter((g) => g.due_soon).length;
  if (overdue > 0) out.push(`${overdue}个目标已逾期`);
  if (dueSoon > 0) out.push(`${dueSoon}个目标7天内截止`);
  if (facts.sleep.avg_hours !== null && facts.sleep.avg_hours < SLEEP_LOW_HOURS) {
    out.push(`睡眠均值${facts.sleep.avg_hours.toFixed(1)}小时偏低`);
  }
  if (facts.screen.avg_hours !== null && facts.screen.avg_hours > SCREEN_HIGH_HOURS) {
    out.push(`屏幕均值${facts.screen.avg_hours.toFixed(1)}小时偏高`);
  }
  if (
    type !== 'daily' &&
    facts.todos.created >= 3 &&
    facts.todos.completion_rate_pct !== null &&
    facts.todos.completion_rate_pct < 50
  ) {
    out.push(`待办完成率${facts.todos.completion_rate_pct.toFixed(1)}%偏低`);
  }
  return out;
}

function suggestionClauses(type: ReportType, facts: ReportFacts, hasRisks: boolean): string[] {
  const b = facts.budgets;
  const dupGroups = facts.anomalies.duplicate_groups.length;
  const overItems = b.items.filter((i) => i.over_budget);
  const hasOver = b.over_budget || overItems.length > 0;
  const nearItems = b.items.filter((i) => i.near_limit);
  const hasNear = nearItems.length > 0 || (!b.over_budget && b.has_total && b.used_pct !== null && b.used_pct >= 80);
  const overdue = facts.goals.filter((g) => g.overdue).length;
  const dueSoon = facts.goals.filter((g) => g.due_soon).length;
  const sleepLow = facts.sleep.avg_hours !== null && facts.sleep.avg_hours < SLEEP_LOW_HOURS;
  const screenHigh = facts.screen.avg_hours !== null && facts.screen.avg_hours > SCREEN_HIGH_HOURS;
  const todoLow =
    type !== 'daily' &&
    facts.todos.created >= 3 &&
    facts.todos.completion_rate_pct !== null &&
    facts.todos.completion_rate_pct < 50;
  if (type === 'daily') {
    if (dupGroups > 0) return ['核对疑似重复账目'];
    if (hasOver) return ['控制超支分类支出'];
    if (facts.large_transactions.count > 0) return ['复盘大额支出的必要性'];
    if (hasNear) return ['关注临近上限的预算'];
    if (sleepLow) return ['今晚优先补足睡眠'];
    if (screenHigh) return ['减少睡前屏幕使用'];
    if (overdue + dueSoon > 0) return ['推进临期目标的一小步'];
    if (!hasRisks) return ['保持记账节奏'];
    return ['关注提醒项，量入为出'];
  }
  const out: string[] = [];
  if (dupGroups > 0) out.push('核对疑似重复账目，确认后合并或删除');
  if (hasOver) {
    const cats = overItems.slice(0, 2).map((i) => i.category);
    out.push(cats.length > 0 ? `压缩${cats.join('、')}等超支分类的非必要支出` : '按预算上限压缩非必要支出');
  } else if (hasNear) {
    out.push('为接近上限的预算分类预留余量');
  }
  if (facts.large_transactions.count > 0) out.push('复盘大额支出的必要性');
  if (overdue + dueSoon > 0) out.push('为临期目标拆解可执行的下一步');
  if (sleepLow) out.push('固定入睡时间，优先补足睡眠');
  if (screenHigh) out.push('减少睡前屏幕使用，给大脑留出缓冲');
  if (todoLow) out.push('把待办拆小，优先完成关键事项');
  if (out.length === 0) {
    out.push(type === 'weekly' ? '保持记账与预算节奏，延续本周的有效习惯' : '保持当前节奏，按月复盘收支与作息');
  }
  return out;
}

function buildKeyNumbersLine(facts: ReportFacts): string {
  const f = facts.finance;
  const parts = [`支出 ${money(f.expense)}`, `收入 ${money(f.income)}`, `结余 ${money(f.net)}`];
  if (facts.budgets.total_budget !== null && facts.budgets.has_any) {
    parts.push(facts.budgets.used_pct === null ? `预算已用 —（${facts.budgets.month}）` : `预算已用 ${facts.budgets.used_pct.toFixed(1)}%（${facts.budgets.month}）`);
  }
  if (facts.sleep.avg_hours !== null) parts.push(`睡眠均值 ${facts.sleep.avg_hours.toFixed(1)}h`);
  if (facts.screen.avg_hours !== null) parts.push(`屏幕均值 ${facts.screen.avg_hours.toFixed(1)}h`);
  if (facts.anomalies.duplicate_groups.length > 0) parts.push(`疑似重复 ${facts.anomalies.duplicate_groups.length} 组`);
  return parts.join(' ｜ ');
}

/** 模型可用时，确定性底稿只占配额的一部分，给经过数字校验的模型解读留出空间（否则底稿会把整节写满，模型句永远放不进去）。 */
const LLM_RESERVE_SCALE: Record<ReportType, Record<NarrativeKey, number>> = {
  daily: { overview: 1, trends: 1, risks: 0.78, suggestions: 1 },
  weekly: { overview: 1, trends: 0.65, risks: 0.6, suggestions: 0.6 },
  monthly: { overview: 1, trends: 0.65, risks: 0.6, suggestions: 0.6 },
};

function buildBases(type: ReportType, facts: ReportFacts, reserveForLlm = false): Record<NarrativeKey, string> {
  const fullBudget = SECTION_CHAR_BUDGETS[type];
  const budget = {
    overview: fullBudget.overview,
    trends: reserveForLlm ? Math.max(12, Math.floor(fullBudget.trends * LLM_RESERVE_SCALE[type].trends)) : fullBudget.trends,
    risks: reserveForLlm ? Math.max(12, Math.floor(fullBudget.risks * LLM_RESERVE_SCALE[type].risks)) : fullBudget.risks,
    suggestions: reserveForLlm ? Math.max(12, Math.floor(fullBudget.suggestions * LLM_RESERVE_SCALE[type].suggestions)) : fullBudget.suggestions,
  } as Record<NarrativeKey, number>;
  const f = facts.finance;
  const p = facts.previous;
  // 概览
  let overview = `${facts.type === 'daily' ? '今日' : facts.type === 'weekly' ? '本周' : '本月'}支出${money(f.expense)}，收入${money(f.income)}，结余${money(f.net)}。`;
  if (countReportChars(overview) > budget.overview) {
    overview = `支出${money(f.expense)}，收入${money(f.income)}，结余${money(f.net)}。`;
  }
  if (countReportChars(overview) > budget.overview) {
    overview = truncateAtSentenceBoundary(overview, budget.overview).text;
  }
  // 趋势/变化
  let trends: string;
  if (type === 'daily') {
    trends = `较昨日：支出${describeChange(f.expense, p.expense).label}，收入${describeChange(f.income, p.income).label}。`;
    if (countReportChars(trends) > budget.trends) trends = truncateAtSentenceBoundary(trends, budget.trends).text;
  } else {
    const prevNoun = type === 'weekly' ? '上周' : '上月';
    let financeSentence = `较${prevNoun}：支出${describeChange(f.expense, p.expense).label}（上期${money(p.expense)}），收入${describeChange(f.income, p.income).label}（上期${money(p.income)}），结余${money(f.net)}（上期${money(p.net)}）。`;
    let activity = '';
    if (facts.sleep.recorded_days > 0 || facts.screen.avg_hours !== null) {
      const bits: string[] = [];
      if (facts.sleep.avg_hours !== null) bits.push(`睡眠均值${facts.sleep.avg_hours.toFixed(1)}小时`);
      if (facts.screen.avg_hours !== null) bits.push(`屏幕均值${facts.screen.avg_hours.toFixed(1)}小时`);
      activity = `作息：已过去${facts.sleep.elapsed_days}天，记录${facts.sleep.recorded_days}天${bits.length ? `，${bits.join('、')}` : ''}。`;
    } else {
      activity = `作息：已过去${facts.sleep.elapsed_days}天，暂无有效记录。`;
    }
    trends = financeSentence + activity;
    if (countReportChars(trends) > budget.trends) {
      // 优先保留完整财务对比句，其次保留作息句
      if (countReportChars(financeSentence) + countReportChars(activity) > budget.trends) {
        const fitActivity = activity.trim() ? `${financeSentence}${activity}` : financeSentence;
        const cut = truncateAtSentenceBoundary(fitActivity, budget.trends);
        trends = cut.text || truncateAtSentenceBoundary(financeSentence, budget.trends).text;
      }
    }
  }
  // 风险/提醒
  const risksRaw = riskClauses(type, facts);
  let risks: string;
  if (risksRaw.length === 0) {
    const none = type === 'daily' ? '暂未发现超支或疑似重复。' : '暂未发现预算超支、疑似重复或明显异常。';
    risks = countReportChars(none) <= budget.risks ? none : '暂未发现明显异常。';
  } else {
    risks = joinClauses('', risksRaw, budget.risks);
  }
  // 可执行建议
  const sugRaw = suggestionClauses(type, facts, risksRaw.length > 0);
  let suggestions: string;
  if (type === 'daily') {
    suggestions = `建议${sugRaw[0]}。`;
    if (countReportChars(suggestions) > budget.suggestions) {
      const shorter = '建议关注提醒项。';
      suggestions = countReportChars(shorter) <= budget.suggestions ? shorter : truncateAtSentenceBoundary(suggestions, budget.suggestions).text;
    }
  } else {
    suggestions = joinClauses('建议：', sugRaw, budget.suggestions);
  }
  return { overview, trends, risks, suggestions };
}

function buildLimitations(type: ReportType, facts: ReportFacts, degraded: boolean): string[] {
  const out: string[] = [
    '仅统计当前成员本人已确认且未删除的数据；待确认、已删除、家庭共享及他人数据不计入。',
    '未记录项不按 0 计算或推断；运动数据暂无来源，未纳入分析。',
  ];
  if (type !== 'monthly' && facts.budgets.month !== facts.period_start.slice(0, 7)) {
    out.push('预算进度按周期起始日所在月份统计。');
  }
  if (!facts.budgets.has_any) {
    out.push(`${facts.budgets.month} 未设置预算，无法评估预算进度。`);
  } else if (!facts.budgets.has_total) {
    out.push('未单独设置总预算，预算进度按各分类预算合计估算。');
  }
  if (facts.goals.length > 0) out.push('目标进度为生成时的当前值，并非历史期末值。');
  out.push(`大额支出指单笔 ≥ ${money(LARGE_EXPENSE_THRESHOLD)} 的已确认支出；疑似重复仅为同日同额同分类提示，需人工核对。`);
  if (degraded) out.push('本次 AI 解读不可用，已回退为模板化报告；所有数字仍来自程序统计，未编造。');
  return out;
}

// ---------------------------------------------------------------------------
// 模型调用与解读解析
// ---------------------------------------------------------------------------

type Interpretation =
  | { outcome: 'ok'; extras: Partial<Record<NarrativeKey, string>>; model: string | null }
  | { outcome: 'failed'; reason: DegradedReason; model: string | null };

function narrativeBudgetSnippet(type: ReportType): Record<NarrativeKey, number> {
  return SECTION_CHAR_BUDGETS[type];
}

function buildLlmPrompt(memberName: string, type: ReportType, facts: ReportFacts): { system: string; user: string; maxTokens: number } {
  const typeLabel = type === 'daily' ? '日' : type === 'weekly' ? '周' : '月';
  const budget = narrativeBudgetSnippet(type);
  const system =
    '你是 LifeOS 个人复盘助手。你只负责对给定事实表做定性解读与可执行建议，所有数字由系统根据 SQL 事实表自动填写；严禁重新计算、修改、编造任何数字或事实。' +
    '只输出一个 JSON 对象，键固定为 overview、trends、risks、suggestions，值均为中文字符串（可为空字符串）；不要输出 Markdown 代码块、标题、编号或 JSON 之外的任何文字。';
  const rules = [
    `这是${typeLabel}报，四个字段会被依次追加到系统生成的确定性句子之后，合计可追加字数不超过 ${REPORT_WORD_LIMITS[type]} 字（按非空白字符计）。各字段建议上限：overview ${budget.overview}、trends ${budget.trends}、risks ${budget.risks}、suggestions ${budget.suggestions}。`,
    '正文中不要出现任何阿拉伯数字、金额、百分比或日期；系统已在「关键数字」与各节固定句中展示事实数字。若确需引用，只能原样引用 facts 中已有的数字，否则该句会被系统剔除。',
    'overview：一句话总体感受或重点（不要复述具体金额）；trends：对收支、作息变化的定性解读（不得写因果）；risks：最需要留意的一两件事；suggestions：具体可执行的建议。',
    '数据缺失就如实说「未记录/暂无数据」，不要把缺失当成 0，不要声称有运动数据。语气温和、务实、简洁，不使用夸张或医疗诊断。',
  ];
  const user = JSON.stringify({
    member: memberName,
    report_type: type,
    period: {
      key: facts.period_key,
      start: facts.period_start,
      end_exclusive: facts.period_end,
      timezone: facts.timezone,
      previous_key: facts.previous.period_key,
    },
    char_budgets: { ...budget, total: REPORT_WORD_LIMITS[type] },
    rules,
    facts,
  });
  return { system, user, maxTokens: type === 'daily' ? 350 : type === 'weekly' ? 700 : 1000 };
}

/** 解析模型返回的 JSON；容忍 ```json 包裹。解析失败返回 null。 */
export function parseInterpretationJson(raw: string): Partial<Record<NarrativeKey, string>> | null {
  let text = String(raw ?? '').trim();
  if (!text) return null;
  text = text.replace(/^```(?:json)?\s*/i, '').replace(/\s*```$/, '').trim();
  const start = text.indexOf('{');
  const end = text.lastIndexOf('}');
  if (start === -1 || end === -1 || end <= start) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(text.slice(start, end + 1));
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
  const obj = parsed as Record<string, unknown>;
  const out: Partial<Record<NarrativeKey, string>> = {};
  for (const key of NARRATIVE_KEYS) {
    const v = obj[key];
    out[key] = typeof v === 'string' ? v : '';
  }
  return out;
}

function legacyTextToExtras(text: string): Partial<Record<NarrativeKey, string>> {
  const cleaned = String(text ?? '').replace(/^###\s*模型解读\s*$/gm, '').trim();
  if (!cleaned) return {};
  const paragraphs = cleaned
    .split(/\n{2,}/)
    .map((p) => p.trim())
    .filter(Boolean);
  const extras: Partial<Record<NarrativeKey, string>> = { overview: '', trends: '', risks: '', suggestions: '' };
  if (paragraphs.length === 0) return extras;
  if (paragraphs.length === 1) {
    extras.overview = paragraphs[0];
    return extras;
  }
  extras.overview = paragraphs[0];
  extras.trends = paragraphs[1] ?? '';
  extras.risks = paragraphs[2] ?? '';
  extras.suggestions = paragraphs.slice(3).join('\n');
  return extras;
}

// ---------------------------------------------------------------------------
// 结构化报告构建
// ---------------------------------------------------------------------------

type BuildMeta = {
  now: Date;
  source: StructuredReport['source'];
  summaryMarkdownOverride?: string;
};

export type ReportStreamReplacement = {
  section: NarrativeKey;
  /** 经数字守卫/降级后的最终替换文本（即写入报告的该节正文） */
  text: string;
  reason: 'numbers_rejected' | 'truncated' | 'degraded';
};

function buildStructuredReport(
  member: Member,
  period: ResolvedPeriod,
  facts: ReportFacts,
  interpretation: Interpretation,
  meta: BuildMeta,
): { report: StructuredReport; markdown: string; replacements: ReportStreamReplacement[] } {
  const type = period.type;
  const limit = REPORT_WORD_LIMITS[type];
  const budgets = SECTION_CHAR_BUDGETS[type];
  const bases = buildBases(type, facts, interpretation.outcome === 'ok');
  const allowed = new Set<string>();
  collectAllowedNumbers(facts, allowed);
  const contents = { ...bases } as Record<NarrativeKey, string>;
  const truncatedSections: NarrativeKey[] = [];
  let rejectedSentences = 0;
  let usableRawFields = 0;
  let anyLlm = false;
  let extras: Partial<Record<NarrativeKey, string>> = {};
  const llmSections = new Set<NarrativeKey>();
  const sectionHadRawExtra: Partial<Record<NarrativeKey, boolean>> = {};
  if (interpretation.outcome === 'ok') {
    extras = interpretation.extras ?? {};
    for (const key of NARRATIVE_KEYS) {
      const rawExtra = String(extras[key] ?? '').trim();
      if (!rawExtra) continue;
      sectionHadRawExtra[key] = true;
      const cleaned = sanitizeNarrativeNumbers(rawExtra, allowed);
      rejectedSentences += cleaned.rejected;
      if (!cleaned.text) continue;
      usableRawFields += 1;
      const remaining = budgets[key] - countReportChars(bases[key]);
      if (remaining <= 0) {
        truncatedSections.push(key);
        continue;
      }
      const fit = truncateAtSentenceBoundary(cleaned.text, remaining);
      if (fit.text !== cleaned.text) truncatedSections.push(key);
      if (fit.text) {
        contents[key] = bases[key] + fit.text;
        anyLlm = true;
        llmSections.add(key);
      }
    }
  }
  let degraded = false;
  let degradedReason: DegradedReason | null = null;
  if (interpretation.outcome === 'failed') {
    degraded = true;
    degradedReason = interpretation.reason;
  } else if (!anyLlm) {
    degraded = true;
    if (usableRawFields > 0) degradedReason = 'llm_output_too_long';
    else if (rejectedSentences > 0) degradedReason = 'llm_numbers_rejected';
    else degradedReason = 'llm_empty_output';
  }
  const truncated = truncatedSections.length > 0;

  // 字数硬上限兜底（模板本身已按配额构造；此处只防回归，从后往前裁掉超限部分）
  let wordCount = NARRATIVE_KEYS.reduce((s, k) => s + countReportChars(contents[k]), 0);
  if (wordCount > limit) {
    for (const key of ['suggestions', 'risks', 'trends', 'overview'] as NarrativeKey[]) {
      if (wordCount <= limit) break;
      const over = wordCount - limit;
      const cur = contents[key];
      const cut = truncateAtSentenceBoundary(cur, Math.max(0, countReportChars(cur) - over));
      contents[key] = cut.text;
      wordCount = NARRATIVE_KEYS.reduce((s, k) => s + countReportChars(contents[k]), 0);
    }
  }
  const keyNumbers = buildKeyNumbersLine(facts);
  const replacements: ReportStreamReplacement[] = [];
  for (const key of NARRATIVE_KEYS) {
    if (degraded) {
      replacements.push({ section: key, text: contents[key], reason: 'degraded' });
    } else if (sectionHadRawExtra[key] && !llmSections.has(key)) {
      replacements.push({ section: key, text: contents[key], reason: 'numbers_rejected' });
    } else if (sectionHadRawExtra[key] && rejectedSentences > 0) {
      // 该节部分句子被守卫剔除：下发整节最终文本（底稿 + 通过校验的解读）
      replacements.push({ section: key, text: contents[key], reason: 'numbers_rejected' });
    } else if (truncatedSections.includes(key)) {
      replacements.push({ section: key, text: contents[key], reason: 'truncated' });
    }
  }
  const limitations = buildLimitations(type, facts, degraded);
  const sectionContent: Record<ReportSectionKey, string> = {
    overview: contents.overview,
    key_numbers: keyNumbers,
    trends: contents.trends,
    risks: contents.risks,
    suggestions: contents.suggestions,
    limitations: limitations.join('\n'),
  };
  const sections: ReportSection[] = REPORT_SECTION_ORDER.map((key) => ({
    key,
    title: REPORT_SECTION_TITLES[key],
    content: sectionContent[key],
  }));
  const status: 'ok' | 'degraded' = degraded ? 'degraded' : 'ok';
  const degradedMessage = degraded && degradedReason ? DEGRADED_MESSAGES[degradedReason] : null;
  const nowIsoStr = meta.now.toISOString();
  const report: StructuredReport = {
    schema_version: REPORT_SCHEMA_VERSION,
    prompt_version: REPORT_PROMPT_VERSION,
    type,
    title: period.title,
    period_key: period.period_key,
    period_start: period.period_start,
    period_end: period.period_end,
    timezone: REPORT_TIMEZONE,
    currency: REPORT_CURRENCY,
    status,
    degraded,
    degraded_reason: degradedReason,
    degraded_message: degradedMessage,
    llm_used: anyLlm,
    llm_model: interpretation.model,
    llm_rejected_sentences: rejectedSentences,
    truncated,
    truncated_sections: truncatedSections,
    word_count: wordCount,
    word_limit: limit,
    counted_sections: [...NARRATIVE_KEYS],
    section_budgets: { ...budgets },
    key_numbers: keyNumbers,
    key_numbers_items: facts.key_numbers,
    anomalies_drilldowns: facts.anomalies.drilldowns,
    sections,
    facts,
    source: meta.source,
    generated_at: nowIsoStr,
  };
  const markdown = meta.summaryMarkdownOverride ?? renderReportMarkdown(member, report);
  return { report, markdown, replacements };
}

export function renderReportMarkdown(member: Pick<Member, 'name'>, report: StructuredReport): string {
  const lines: string[] = [];
  lines.push(`## ${member.name} 的${report.type === 'daily' ? '个人日报' : report.type === 'weekly' ? '个人周报' : '个人月度报告'}（${report.period_key}）`);
  lines.push('');
  lines.push(
    `> 统计区间：${report.period_start} 00:00 至 ${report.period_end} 00:00（${report.timezone}，左闭右开）；金额单位：人民币元；字数：${report.word_count}/${report.word_limit}${report.truncated ? '（已在句子边界截断）' : ''}。`,
  );
  if (report.degraded) {
    lines.push('>', `> ⚠️ 降级提示（${report.degraded_reason ?? 'unknown'}）：${report.degraded_message ?? ''}`);
  }
  lines.push('');
  for (const s of report.sections) {
    lines.push(`### ${s.title}`, '');
    lines.push(s.content);
    lines.push('');
  }
  lines.push(`> 事实表版本：${report.prompt_version}${report.llm_used ? `；模型：${report.llm_model ?? '未知'}` : '；模型未参与正文'}。`);
  return lines.join('\n');
}

// ---------------------------------------------------------------------------
// 快照存储
// ---------------------------------------------------------------------------

function rowToView(row: SnapshotRow): ReportSnapshotView {
  let report: StructuredReport;
  try {
    report = JSON.parse(row.report_json) as StructuredReport;
  } catch {
    report = {
      schema_version: REPORT_SCHEMA_VERSION,
      prompt_version: REPORT_PROMPT_VERSION,
      type: row.period_type,
      title: `${row.period_type} ${row.period_key}`,
      period_key: row.period_key,
      period_start: row.period_start,
      period_end: row.period_end,
      timezone: row.timezone,
      currency: REPORT_CURRENCY,
      status: row.status,
      degraded: row.degraded === 1,
      degraded_reason: (row.degraded_reason as DegradedReason | null) ?? null,
      degraded_message: row.degraded_message,
      llm_used: row.llm_used === 1,
      llm_model: row.llm_model,
      llm_rejected_sentences: 0,
      truncated: row.truncated === 1,
      truncated_sections: [],
      word_count: row.word_count,
      word_limit: row.word_limit,
      counted_sections: [...NARRATIVE_KEYS],
      section_budgets: { ...SECTION_CHAR_BUDGETS[row.period_type] },
      key_numbers: '',
      sections: [],
      facts: JSON.parse(row.facts_json) as ReportFacts,
      source: 'engine',
      generated_at: row.created_at,
    };
  }
  const facts = report.facts ?? (JSON.parse(row.facts_json) as ReportFacts);
  const view: ReportSnapshotView = {
    id: row.id,
    snapshot_id: row.id,
    owner_id: row.owner_id,
    type: row.period_type,
    period_type: row.period_type,
    title: report.title ?? `${row.period_type} ${row.period_key}`,
    period_key: row.period_key,
    period_start: row.period_start,
    period_end: row.period_end,
    timezone: row.timezone,
    version: row.version,
    is_current: row.is_current === 1,
    status: row.status,
    degraded: row.degraded === 1,
    degraded_reason: (row.degraded_reason as DegradedReason | null) ?? null,
    degraded_message: row.degraded_message,
    llm_used: row.llm_used === 1,
    llm_model: row.llm_model,
    llm_rejected_sentences: Number(report.llm_rejected_sentences ?? 0),
    word_count: row.word_count,
    word_limit: row.word_limit,
    truncated: row.truncated === 1,
    truncated_sections: report.truncated_sections ?? [],
    generated_by: row.generated_by,
    created_at: row.created_at,
    generated_at: report.generated_at ?? row.created_at,
    source: report.source ?? 'engine',
    key_numbers: report.key_numbers ?? '',
    sections: report.sections ?? [],
    facts,
    report,
    summary_markdown: row.summary_markdown,
  };
  return view;
}

function currentSnapshotRow(db: Database.Database, ownerId: string, type: ReportType, key: string): SnapshotRow | undefined {
  return db
    .prepare(
      `SELECT * FROM report_snapshots WHERE owner_id = ? AND period_type = ? AND period_key = ? AND is_current = 1 LIMIT 1`,
    )
    .get(ownerId, type, key) as SnapshotRow | undefined;
}

/** 读取当前快照（只读本人）。 */
export function getReportSnapshotForMember(
  memberId: string,
  type: ReportType,
  periodKey: string,
  opts: { version?: number } = {},
): ReportSnapshotView | null {
  const db = getDb();
  let row: SnapshotRow | undefined;
  if (opts.version !== undefined) {
    row = db
      .prepare(
        `SELECT * FROM report_snapshots WHERE owner_id = ? AND period_type = ? AND period_key = ? AND version = ? LIMIT 1`,
      )
      .get(memberId, type, periodKey, opts.version) as SnapshotRow | undefined;
  } else {
    row = currentSnapshotRow(db, memberId, type, periodKey);
  }
  return row ? rowToView(row) : null;
}

function saveSnapshot(
  db: Database.Database,
  input: {
    ownerId: string;
    type: ReportType;
    period: ResolvedPeriod;
    report: StructuredReport;
    markdown: string;
    generatedBy: string;
    force: boolean;
    createdAt: string;
  },
): { row: SnapshotRow; created: boolean } {
  const txn = db.transaction(() => {
    const cur = currentSnapshotRow(db, input.ownerId, input.type, input.period.period_key);
    if (cur && !input.force) return { row: cur, created: false };
    const versionRow = db
      .prepare(
        `SELECT COALESCE(MAX(version), 0) AS v FROM report_snapshots WHERE owner_id = ? AND period_type = ? AND period_key = ?`,
      )
      .get(input.ownerId, input.type, input.period.period_key) as { v: number };
    const version = Number(versionRow.v ?? 0) + 1;
    if (cur) {
      db.prepare(
        `UPDATE report_snapshots SET is_current = 0 WHERE owner_id = ? AND period_type = ? AND period_key = ? AND is_current = 1`,
      ).run(input.ownerId, input.type, input.period.period_key);
    }
    const id = randomUUID();
    db.prepare(
      `INSERT INTO report_snapshots
        (id, owner_id, period_type, period_key, period_start, period_end, timezone, version, is_current,
         status, degraded, degraded_reason, degraded_message, llm_used, llm_model, report_json, facts_json,
         summary_markdown, word_count, word_limit, truncated, generated_by, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).run(
      id,
      input.ownerId,
      input.type,
      input.period.period_key,
      input.period.period_start,
      input.period.period_end,
      REPORT_TIMEZONE,
      version,
      input.report.status,
      input.report.degraded ? 1 : 0,
      input.report.degraded_reason,
      input.report.degraded_message,
      input.report.llm_used ? 1 : 0,
      input.report.llm_model,
      JSON.stringify(input.report),
      JSON.stringify(input.report.facts),
      input.markdown,
      input.report.word_count,
      input.report.word_limit,
      input.report.truncated ? 1 : 0,
      input.generatedBy,
      input.createdAt,
    );
    const row = db.prepare(`SELECT * FROM report_snapshots WHERE id = ?`).get(id) as SnapshotRow;
    return { row, created: true };
  });
  return txn();
}

// ---------------------------------------------------------------------------
// 生成入口（新引擎：api/reports/generate?type=daily|weekly|monthly）
// ---------------------------------------------------------------------------

export type GenerateReportOptions = {
  type: ReportType;
  period?: string;
  date?: string;
  force?: boolean;
  skipLlm?: boolean;
  now?: Date;
  interpreter?: ReportInterpreter;
  generatedBy?: string;
};

export type GenerateReportResult = ReportSnapshotView & { from_store: boolean; created: boolean };

async function interpretWithModel(
  member: Member,
  type: ReportType,
  facts: ReportFacts,
  opts: { skipLlm?: boolean; interpreter?: ReportInterpreter },
): Promise<Interpretation> {
  if (opts.skipLlm) return { outcome: 'failed', reason: 'llm_skipped', model: null };
  const prompt = buildLlmPrompt(member.name, type, facts);
  let raw: string | null = null;
  let model: string | null = null;
  try {
    if (opts.interpreter) {
      raw = await opts.interpreter({
        member: { id: member.id, name: member.name },
        type,
        system: prompt.system,
        user: prompt.user,
        facts,
        maxTokens: prompt.maxTokens,
      });
      model = 'injected-interpreter';
    } else if (isLlmConfigured()) {
      const feature = type === 'weekly' ? 'weekly' : type === 'monthly' ? 'monthly' : 'other';
      const messages = [
        { role: 'system' as const, content: prompt.system },
        { role: 'user' as const, content: prompt.user },
      ];
      const res = await meteredCompletion(member.id, feature, messages, {
        temperature: 0.4,
        maxTokens: prompt.maxTokens,
      });
      raw = res.content;
      model = res.model ?? null;
    } else {
      return { outcome: 'failed', reason: 'llm_not_configured', model: null };
    }
  } catch {
    return { outcome: 'failed', reason: 'llm_error', model };
  }
  const text = String(raw ?? '').trim();
  if (!text) return { outcome: 'failed', reason: 'llm_empty_output', model };
  const parsed = parseInterpretationJson(text);
  if (!parsed) return { outcome: 'failed', reason: 'llm_invalid_output', model };
  return { outcome: 'ok', extras: parsed, model };
}

/**
 * 生成日/周/月报告快照（新引擎）。
 *  - 默认幂等：同一 owner+type+period 已有当前快照时直接返回历史（from_store=true），不调用模型、不改库；
 *  - force=true：重算并写入新版本，旧版本 is_current=0 保留审计。
 */
export async function generateReportForMember(member: Member, opts: GenerateReportOptions): Promise<GenerateReportResult> {
  const db = getDb();
  const now = opts.now ?? new Date();
  const period = resolveReportPeriod(opts.type, { date: opts.date, period: opts.period }, now);
  const existing = currentSnapshotRow(db, member.id, opts.type, period.period_key);
  if (existing && !opts.force) {
    return { ...rowToView(existing), from_store: true, created: false };
  }
  const facts = collectReportFacts(db, member.id, period, now);
  const interpretation = await interpretWithModel(member, opts.type, facts, {
    skipLlm: opts.skipLlm,
    interpreter: opts.interpreter,
  });
  const { report, markdown } = buildStructuredReport(member, period, facts, interpretation, { now, source: 'engine' });
  const saved = saveSnapshot(db, {
    ownerId: member.id,
    type: opts.type,
    period,
    report,
    markdown,
    generatedBy: opts.generatedBy ?? (opts.force ? 'force' : 'manual'),
    force: opts.force === true,
    createdAt: now.toISOString(),
  });
  return { ...rowToView(saved.row), from_store: !saved.created, created: saved.created };
}

// ---------------------------------------------------------------------------
// v1.8：SSE 流式生成报告（facts → delta* → done）
//  - facts：确定性事实表 + 图表数据 + 下钻元数据，先于任何模型调用下发；
//  - delta：各章节经数字守卫/降级校对后的最终解读文本，按 section 分片下发；
//  - done：落库快照（与非流式 generateReportForMember 同一 saveSnapshot/守卫口径）+ 降级替换文本。
// ---------------------------------------------------------------------------

export type ReportStreamDelta = {
  type: 'delta';
  section: NarrativeKey;
  section_title: string;
  text: string;
  index: number;
};

export type ReportStreamEvent =
  | {
      type: 'facts';
      report_type: ReportType;
      period_key: string;
      period_start: string;
      period_end: string;
      facts: ReportFacts;
      charts: {
        expense_categories: ReportFacts['finance']['categories'];
        income_categories: ReportFacts['finance']['income_categories'];
        budgets: ReportFacts['budgets']['items'];
        change: ReportFacts['change'];
      };
      key_numbers: string;
      key_numbers_items: ReportKeyNumberItem[];
      anomalies_drilldowns: DrilldownMeta[];
    }
  | ReportStreamDelta
  | {
      type: 'done';
      snapshotId: string;
      snapshot_id: string;
      created: boolean;
      from_store: boolean;
      status: 'ok' | 'degraded';
      degraded: boolean;
      degraded_reason: DegradedReason | null;
      degraded_message: string | null;
      llm_used: boolean;
      llm_model: string | null;
      llm_rejected_sentences: number;
      report: StructuredReport;
      snapshot: ReportSnapshotView;
      /** 触发数字失真/截断/降级时的替换文本（含 section 与最终整节正文） */
      replacements: ReportStreamReplacement[];
    };

const STREAM_DELTA_CHUNK_CHARS = 24;

function buildFactsStreamEvent(facts: ReportFacts, report: StructuredReport): ReportStreamEvent {
  return {
    type: 'facts',
    report_type: facts.type,
    period_key: facts.period_key,
    period_start: facts.period_start,
    period_end: facts.period_end,
    facts,
    charts: {
      expense_categories: facts.finance.categories,
      income_categories: facts.finance.income_categories,
      budgets: facts.budgets.items,
      change: facts.change,
    },
    key_numbers: report.key_numbers,
    key_numbers_items: facts.key_numbers ?? [],
    anomalies_drilldowns: facts.anomalies?.drilldowns ?? [],
  };
}

async function emitReportDeltas(
  report: StructuredReport,
  emit: (ev: ReportStreamEvent) => void | Promise<void>,
): Promise<void> {
  let index = 0;
  for (const key of NARRATIVE_KEYS) {
    const section = report.sections.find((s) => s.key === key);
    const text = section?.content ?? '';
    if (!text) continue;
    for (let i = 0; i < text.length; i += STREAM_DELTA_CHUNK_CHARS) {
      await emit({
        type: 'delta',
        section: key,
        section_title: section?.title ?? REPORT_SECTION_TITLES[key],
        text: text.slice(i, i + STREAM_DELTA_CHUNK_CHARS),
        index: index++,
      });
    }
  }
}

function degradedReplacementsFor(report: StructuredReport): ReportStreamReplacement[] {
  if (!report.degraded) return [];
  return NARRATIVE_KEYS.map((key) => ({
    section: key,
    text: report.sections.find((s) => s.key === key)?.content ?? '',
    reason: 'degraded' as const,
  }));
}

export async function streamReportForMember(
  member: Member,
  opts: GenerateReportOptions & { emit: (ev: ReportStreamEvent) => void | Promise<void> },
): Promise<GenerateReportResult> {
  const db = getDb();
  const now = opts.now ?? new Date();
  const period = resolveReportPeriod(opts.type, { date: opts.date, period: opts.period }, now);
  const { emit, ...genOpts } = opts;
  const existing = currentSnapshotRow(db, member.id, opts.type, period.period_key);
  if (existing && !opts.force) {
    const view = rowToView(existing);
    await emit(buildFactsStreamEvent(view.facts, view.report));
    await emitReportDeltas(view.report, emit);
    await emit({
      type: 'done',
      snapshotId: view.id,
      snapshot_id: view.id,
      created: false,
      from_store: true,
      status: view.status,
      degraded: view.degraded,
      degraded_reason: view.degraded_reason,
      degraded_message: view.degraded_message,
      llm_used: view.llm_used,
      llm_model: view.llm_model,
      llm_rejected_sentences: view.llm_rejected_sentences,
      report: view.report,
      snapshot: view,
      replacements: degradedReplacementsFor(view.report),
    });
    return { ...view, from_store: true, created: false };
  }
  const facts = collectReportFacts(db, member.id, period, now);
  // facts 秒出：不等待模型
  await emit({
    type: 'facts',
    report_type: facts.type,
    period_key: facts.period_key,
    period_start: facts.period_start,
    period_end: facts.period_end,
    facts,
    charts: {
      expense_categories: facts.finance.categories,
      income_categories: facts.finance.income_categories,
      budgets: facts.budgets.items,
      change: facts.change,
    },
    key_numbers: buildKeyNumbersLine(facts),
    key_numbers_items: facts.key_numbers,
    anomalies_drilldowns: facts.anomalies.drilldowns,
  });
  const interpretation = await interpretWithModel(member, opts.type, facts, {
    skipLlm: opts.skipLlm,
    interpreter: opts.interpreter,
  });
  const { report, markdown, replacements } = buildStructuredReport(member, period, facts, interpretation, { now, source: 'engine' });
  // 先落库再下发 delta/done，保证客户端收到 done 时快照已可查
  const saved = saveSnapshot(db, {
    ownerId: member.id,
    type: opts.type,
    period,
    report,
    markdown,
    generatedBy: genOpts.generatedBy ?? (opts.force ? 'force' : 'manual'),
    force: opts.force === true,
    createdAt: now.toISOString(),
  });
  const view = rowToView(saved.row);
  await emitReportDeltas(report, emit);
  await emit({
    type: 'done',
    snapshotId: view.id,
    snapshot_id: view.id,
    created: saved.created,
    from_store: !saved.created,
    status: report.status,
    degraded: report.degraded,
    degraded_reason: report.degraded_reason,
    degraded_message: report.degraded_message,
    llm_used: report.llm_used,
    llm_model: report.llm_model,
    llm_rejected_sentences: report.llm_rejected_sentences,
    report,
    snapshot: view,
    replacements,
  });
  return { ...view, from_store: !saved.created, created: saved.created };
}

// ---------------------------------------------------------------------------
// 旧版周报/月报入口的快照记录（新体系：旧原文保留，结构化 report_json 同步落快照）
// ---------------------------------------------------------------------------

export async function recordLegacySnapshot(
  member: Member,
  input: {
    type: 'weekly' | 'monthly';
    periodKey: string;
    summaryMarkdown: string;
    interpretationText?: string;
    llmUsed: boolean;
    now?: Date;
    generatedBy?: string;
    source?: 'legacy_weekly' | 'legacy_monthly' | 'legacy_import';
  },
): Promise<ReportSnapshotView> {
  const db = getDb();
  const now = input.now ?? new Date();
  const period = resolveReportPeriod(input.type, { period: input.periodKey }, now);
  // 快照事实表统一以真实当前时间（或调用方注入的 now）作为生成时刻
  const facts = collectReportFacts(db, member.id, period, new Date(now.getTime()));
  let interpretation: Interpretation;
  if (input.llmUsed && input.interpretationText && input.interpretationText.trim()) {
    interpretation = { outcome: 'ok', extras: legacyTextToExtras(input.interpretationText), model: 'legacy-model' };
  } else {
    interpretation = {
      outcome: 'failed',
      reason: input.source === 'legacy_import' ? 'legacy_import' : 'llm_unavailable',
      model: null,
    };
  }
  const source: StructuredReport['source'] =
    input.source ?? (input.type === 'weekly' ? 'legacy_weekly' : 'legacy_monthly');
  const { report, markdown } = buildStructuredReport(member, period, facts, interpretation, {
    now,
    source,
    summaryMarkdownOverride: input.summaryMarkdown,
  });
  const saved = saveSnapshot(db, {
    ownerId: member.id,
    type: input.type,
    period,
    report,
    markdown,
    generatedBy: input.generatedBy ?? 'legacy',
    force: true,
    createdAt: now.toISOString(),
  });
  return rowToView(saved.row);
}

/** 供旧周报函数判断是否已有当前快照（from_store 路径补录旧版原文快照）。 */
export function hasCurrentReportSnapshot(memberId: string, type: ReportType, periodKey: string): boolean {
  return currentSnapshotRow(getDb(), memberId, type, periodKey) !== undefined;
}

// ---------------------------------------------------------------------------
// 历史列表 / 版本审计
// ---------------------------------------------------------------------------

export type ReportHistorySummary = {
  id: string;
  type: ReportType;
  title: string;
  period_key: string;
  period_start: string;
  period_end: string;
  timezone: string;
  version: number;
  is_current: boolean;
  status: 'ok' | 'degraded';
  degraded: boolean;
  degraded_reason: string | null;
  llm_used: boolean;
  truncated: boolean;
  word_count: number;
  word_limit: number;
  generated_by: string;
  created_at: string;
  source: string;
  overview_excerpt: string;
};

function rowToSummary(row: SnapshotRow): ReportHistorySummary {
  let report: Partial<StructuredReport> | null = null;
  try {
    report = JSON.parse(row.report_json) as Partial<StructuredReport>;
  } catch {
    report = null;
  }
  const overview = report?.sections?.find((s) => s.key === 'overview')?.content ?? '';
  return {
    id: row.id,
    type: row.period_type,
    title: report?.title ?? `${row.period_type} ${row.period_key}`,
    period_key: row.period_key,
    period_start: row.period_start,
    period_end: row.period_end,
    timezone: row.timezone,
    version: row.version,
    is_current: row.is_current === 1,
    status: row.status,
    degraded: row.degraded === 1,
    degraded_reason: row.degraded_reason,
    llm_used: row.llm_used === 1,
    truncated: row.truncated === 1,
    word_count: row.word_count,
    word_limit: row.word_limit,
    generated_by: row.generated_by,
    created_at: row.created_at,
    source: report?.source ?? 'engine',
    overview_excerpt: Array.from(overview).slice(0, 80).join(''),
  };
}

export type ReportHistoryResult = {
  items: ReportHistorySummary[];
  total: number;
  limit: number;
  offset: number;
  timezone: string;
  all_versions: boolean;
};

/** 历史快照列表：默认每个周期仅返回当前快照；allVersions=true 时返回全部版本（force 重算的旧版可审计）。 */
export function listReportHistoryForMember(
  memberId: string,
  opts: { type?: ReportType; period?: string; limit?: number; offset?: number; allVersions?: boolean; now?: Date } = {},
): ReportHistoryResult {
  const db = getDb();
  const limit = Math.min(100, Math.max(1, Math.floor(opts.limit ?? 20)));
  const offset = Math.max(0, Math.floor(opts.offset ?? 0));
  const allVersions = opts.allVersions === true;
  const where: string[] = ['owner_id = ?'];
  const params: Array<string | number> = [memberId];
  if (opts.type) {
    where.push('period_type = ?');
    params.push(opts.type);
  }
  if (opts.period) {
    if (!opts.type) throw new HttpError(400, 'invalid_query', '按 period 查询时必须同时指定 type');
    const period = resolveReportPeriod(opts.type, { period: opts.period }, opts.now ?? new Date());
    where.push('period_key = ?');
    params.push(period.period_key);
  }
  if (!allVersions) where.push('is_current = 1');
  const whereSql = where.join(' AND ');
  const total = (db.prepare(`SELECT COUNT(*) AS c FROM report_snapshots WHERE ${whereSql}`).get(...params) as { c: number }).c;
  const rows = db
    .prepare(
    `SELECT * FROM report_snapshots WHERE ${whereSql} ORDER BY is_current DESC, version DESC, created_at DESC, rowid DESC LIMIT ? OFFSET ?`,
    )
    .all(...params, limit, offset) as SnapshotRow[];
  return {
    items: rows.map(rowToSummary),
    total: Number(total ?? 0),
    limit,
    offset,
    timezone: REPORT_TIMEZONE,
    all_versions: allVersions,
  };
}

// ---------------------------------------------------------------------------
// 0.6 趋势页数据：支出趋势（日/周/月）、分类占比、结余/预算进度
// ---------------------------------------------------------------------------

export const TREND_GRANULARITIES = ['day', 'week', 'month'] as const;
export type TrendGranularity = (typeof TREND_GRANULARITIES)[number];
/** v1.9 趋势页双视角：net = 净消费视角（默认，个人真实消费：扣退款/扣可报销/加回核销；到账不算收入）；cash = 现金流视角（原始支出与退款分别列示）。 */
export const TREND_VIEWS = ['net', 'cash'] as const;
export type TrendView = (typeof TREND_VIEWS)[number];

export type TrendPoint = {
  key: string;
  label: string;
  start: string;
  end: string;
  expense: number;
  income: number;
  net: number;
  count: number;
  /** 期间退款合计（元，仅当 ≠ 0 时出现；净消费视角下已从 expense 扣除，现金流视角下已含在 income 中、此处单独列示）。 */
  refund?: number;
  /** 仅净消费视角点：被报销单抵扣的可报销部分（元，仅 ≠ 0 时出现）。 */
  reimbursed_offset?: number;
  /** 仅净消费视角点：核销转个人承担（元，仅 ≠ 0 时出现）。 */
  written_off_added?: number;
  /** 仅现金流视角点：报销到账（元，含在 income 中、不计普通收入；仅 ≠ 0 时出现）。 */
  settlement_received?: number;
};

export type TrendCategory = { category: string; amount: number; count: number; share_pct: number; color_index: number };

export type TrendTotals = {
  expense: number;
  income: number;
  net: number;
  count: number;
  refund_total?: number;
  reimbursed_offset?: number;
  written_off_added?: number;
  settlement_received?: number;
};

/** 某一视角（net 净消费 / cash 现金流）下的完整趋势数据。 */
export type TrendPerspective = {
  expense_trend: TrendPoint[];
  categories: TrendCategory[];
  totals: TrendTotals;
};

export type ReportTrends = {
  granularity: TrendGranularity;
  anchor: string;
  timezone: string;
  range: { start: string; end: string };
  buckets: number;
  /** 当前请求的视角（默认 net）。 */
  view: TrendView;
  /** 顶层 expense_trend / categories / totals 等于所请求视角（view）的数据，保持旧字段向后兼容。 */
  expense_trend: TrendPoint[];
  categories: TrendCategory[];
  totals: TrendTotals;
  /** 双视角数据：一次请求同时带两个视角，App 切换「现金流视角 / 净消费视角」无需重复请求。 */
  net: TrendPerspective;
  cash: TrendPerspective;
  /** 锚点月预算进度：始终按净消费口径（budget.total_spent = 净消费支出）。 */
  budget: ReportFacts['budgets'];
  has_data: boolean;
  generated_at: string;
};

/**
 * 0.6 趋势页三图数据：按日/周/月时间桶聚合当前成员账目，附分类占比与锚点月预算进度。
 * v1.9：每个桶复用统一财务口径 `computePeriodFinance`（见 modules/v19/reimburse.ts），
 *   - net（默认）：支出/分类 = 个人真实消费（扣可报销、加回核销、减退款），收入 = 普通收入（不含退款收入与报销到账）；
 *   - cash：支出 = 原始支出，收入 = 原始收入（含退款收入与报销到账），refund / settlement_received 单独列示；
 *   - 无报销单、无退款、无结算到账时两视角数字与旧版 SQL 直接求和完全一致。
 */
export function getReportTrendsForMember(
  memberId: string,
  opts: { granularity?: TrendGranularity; anchor?: string; now?: Date; view?: TrendView } = {},
): ReportTrends {
  const db = getDb();
  const now = opts.now ?? new Date();
  const granularity = opts.granularity ?? 'day';
  if (!TREND_GRANULARITIES.includes(granularity)) {
    throw new HttpError(400, 'invalid_query', `granularity 仅支持 ${TREND_GRANULARITIES.join('/')}`);
  }
  const view: TrendView = opts.view ?? 'net';
  if (!TREND_VIEWS.includes(view)) {
    throw new HttpError(400, 'invalid_query', `view 仅支持 ${TREND_VIEWS.join(' / ')}`);
  }
  const anchor = opts.anchor ?? shanghaiYmd(now);
  if (!YMD_RE.test(anchor)) throw new HttpError(400, 'invalid_query', `无效 anchor：${anchor}（应为 YYYY-MM-DD）`);
  dayRangeOrThrow(anchor);
  type Bucket = { key: string; label: string; start: string; end: string };
  const buckets: Bucket[] = [];
  if (granularity === 'day') {
    for (let i = 13; i >= 0; i--) {
      const key = addDaysYmd(anchor, -i);
      buckets.push({ key, label: key.slice(5), start: key, end: addDaysYmd(key, 1) });
    }
  } else if (granularity === 'week') {
    const lastWeekStart = shanghaiWeekStartYmd(anchor);
    for (let i = 7; i >= 0; i--) {
      const key = addDaysYmd(lastWeekStart, -7 * i);
      buckets.push({ key, label: `${key.slice(5)} 周`, start: key, end: addDaysYmd(key, 7) });
    }
  } else {
    const months: string[] = [];
    let m = anchor.slice(0, 7);
    for (let i = 0; i < 6; i++) {
      months.push(m);
      m = previousMonth(m);
    }
    months.reverse();
    for (const key of months) {
      const [start, end] = shanghaiMonthYmdRange(key);
      buckets.push({ key, label: key, start, end });
    }
  }
  const budget = collectBudgetFacts(db, memberId, anchor.slice(0, 7));

  type CatAcc = { amount: number; count: number };
  const netCats = new Map<string, CatAcc>();
  const cashCats = new Map<string, CatAcc>();
  const addAcc = (map: Map<string, CatAcc>, category: string, amount: number, count: number): void => {
    const cur = map.get(category) ?? { amount: 0, count: 0 };
    cur.amount = round2(cur.amount + amount);
    cur.count += count;
    map.set(category, cur);
  };
  const finishCats = (map: Map<string, CatAcc>, totalExpense: number): TrendCategory[] =>
    [...map.entries()]
      .filter(([, v]) => v.amount !== 0)
      .map(([category, v]) => ({ category, amount: round2(v.amount), count: v.count }))
      .sort((a, b) => b.amount - a.amount || a.category.localeCompare(b.category))
      .map((r, i) => ({
        ...r,
        share_pct: totalExpense > 0 ? round1((r.amount / totalExpense) * 100) : 0,
        color_index: i,
      }));

  const netPoints: TrendPoint[] = [];
  const cashPoints: TrendPoint[] = [];
  const netTotals: TrendTotals = { expense: 0, income: 0, net: 0, count: 0 };
  const cashTotals: TrendTotals = { expense: 0, income: 0, net: 0, count: 0 };
  let refundTotal = 0;
  let reimbursedTotal = 0;
  let writtenOffTotal = 0;
  let settlementTotal = 0;
  for (const b of buckets) {
    const startUtc = dayRangeOrThrow(b.start)[0];
    const endUtc = dayRangeOrThrow(b.end)[0];
    const fin = computePeriodFinance(db, memberId, startUtc, endUtc);
    const np: TrendPoint = {
      ...b,
      expense: round2(fin.expense),
      income: round2(fin.income),
      net: round2(fin.income - fin.expense),
      count: fin.expense_count + fin.income_count,
    };
    if (fin.refund_total !== 0) np.refund = round2(fin.refund_total);
    if (fin.reimbursed_offset !== 0) np.reimbursed_offset = round2(fin.reimbursed_offset);
    if (fin.written_off_added !== 0) np.written_off_added = round2(fin.written_off_added);
    netPoints.push(np);
    const cp: TrendPoint = {
      ...b,
      expense: round2(fin.cash_expense),
      income: round2(fin.cash_income),
      net: round2(fin.cash_income - fin.cash_expense),
      count: fin.cash_expense_count + fin.cash_income_count,
    };
    if (fin.refund_total !== 0) cp.refund = round2(fin.refund_total);
    if (fin.settlement_income_excluded !== 0) cp.settlement_received = round2(fin.settlement_income_excluded);
    cashPoints.push(cp);
    netTotals.expense = round2(netTotals.expense + np.expense);
    netTotals.income = round2(netTotals.income + np.income);
    netTotals.count += np.count;
    cashTotals.expense = round2(cashTotals.expense + cp.expense);
    cashTotals.income = round2(cashTotals.income + cp.income);
    cashTotals.count += cp.count;
    refundTotal = round2(refundTotal + fin.refund_total);
    reimbursedTotal = round2(reimbursedTotal + fin.reimbursed_offset);
    writtenOffTotal = round2(writtenOffTotal + fin.written_off_added);
    settlementTotal = round2(settlementTotal + fin.settlement_income_excluded);
    for (const c of fin.categories) addAcc(netCats, c.category, c.amount, c.count);
    for (const c of fin.cash_categories) addAcc(cashCats, c.category, c.amount, c.count);
  }
  netTotals.net = round2(netTotals.income - netTotals.expense);
  cashTotals.net = round2(cashTotals.income - cashTotals.expense);
  if (refundTotal !== 0) {
    netTotals.refund_total = refundTotal;
    cashTotals.refund_total = refundTotal;
  }
  if (reimbursedTotal !== 0) netTotals.reimbursed_offset = reimbursedTotal;
  if (writtenOffTotal !== 0) netTotals.written_off_added = writtenOffTotal;
  if (settlementTotal !== 0) cashTotals.settlement_received = settlementTotal;

  const net: TrendPerspective = {
    expense_trend: netPoints,
    categories: finishCats(netCats, netTotals.expense),
    totals: netTotals,
  };
  const cash: TrendPerspective = {
    expense_trend: cashPoints,
    categories: finishCats(cashCats, cashTotals.expense),
    totals: cashTotals,
  };
  const primary = view === 'cash' ? cash : net;
  return {
    granularity,
    anchor,
    timezone: REPORT_TIMEZONE,
    range: { start: buckets[0]!.start, end: buckets[buckets.length - 1]!.end },
    buckets: buckets.length,
    view,
    expense_trend: primary.expense_trend,
    categories: primary.categories,
    totals: primary.totals,
    net,
    cash,
    budget,
    has_data: net.totals.count > 0 || cash.totals.count > 0,
    generated_at: now.toISOString(),
  };
}
