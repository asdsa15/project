/**
 * §10.2 S5 搜索 / AI 回答来源卡：来源类别、核实状态、交叉验证与缺失可靠证据时的「如何核实」指引。
 * 全部为确定性纯函数，不联网、不猜测。
 */
import { isSafePublicUrl, normalizePublishedAt } from './web-search.js';

export type VerificationStatus = 'verified' | 'unverified' | 'estimated' | 'stale';

export type SourceCategory =
  | 'official'
  | 'policy'
  | 'legal'
  | 'medical'
  | 'finance'
  | 'weather'
  | 'academic'
  | 'news'
  | 'tech'
  | 'general';

export type SourceCardInput = {
  title: string;
  url: string;
  source?: string;
  snippet?: string;
  published_at?: string | null;
  provider?: string;
  summary_only?: boolean;
};

export type SourceCard = {
  index: number;
  title: string;
  link: string;
  published_at: string | null;
  source: string;
  domain: string;
  category: SourceCategory;
  verification_status: VerificationStatus;
  verification_note: string;
  cross_verified: boolean;
  corroborating_indices: number[];
  provider?: string;
  summary_only?: boolean;
  snippet?: string;
};

const STALE_DAYS = 365;

const TRUSTED_HOSTS = [
  'gov.cn',
  'edu.cn',
  'ac.cn',
  'wttr.in',
  'open-meteo.com',
  'stats.gov.cn',
  'pbc.gov.cn',
  'csrc.gov.cn',
  'nhc.gov.cn',
  'nmpa.gov.cn',
  'moe.gov.cn',
  'court.gov.cn',
  'spp.gov.cn',
  'chinacourt.org',
  'pkulaw.com',
];

function hostOf(url: string): string {
  try {
    return new URL(url).hostname.replace(/^www\./i, '').toLowerCase();
  } catch {
    return '';
  }
}

function isTrustedHost(host: string): boolean {
  return TRUSTED_HOSTS.some((h) => host === h || host.endsWith(`.${h}`));
}

const POLICY_RE = /(政策|法规|条例|办法|通知|公告|意见|规定|社保|公积金|落户|补贴|个税|监管)/;
const LEGAL_RE = /(法律|律师|法院|诉讼|仲裁|合同|侵权|违法|刑法|民法|继承|离婚|劳动法|判决)/;
const MEDICAL_RE = /(医院|医生|药品|用药|药物|症状|治疗|诊断|疾病|疫苗|体检|血压|血糖|患者|临床|卫健委|医保)/;
const FINANCE_RE = /(股票|基金|证券|投资|理财|贷款|利率|汇率|股市|牛市|熊市|比特币|加密货币|房价|收益|期货|债券|财报|财经|油价|金融)/;
const WEATHER_RE = /(天气|气温|温度|降水|降雨|下雪|预报|气象|湿[度]?|风速|空气质量|AQI)/i;
const ACADEMIC_RE = /(论文|期刊|学术|研究|实验|引用|doi|arxiv|知网|教务|课程|考试|成绩|GPA)/i;
const NEWS_RE = /(新闻|资讯|快讯|头条|日报|晚报|央视|新华社|人民日报|36氪|IT之家|虎嗅|少数派|ifanr)/;
const TECH_RE = /(AI|人工智能|大模型|模型|芯片|开源|软件|编程|手机|数码|科技|LLM|GPT|Claude|Gemini)/i;
const ESTIMATE_RE = /(估算|预计|预测|预估|参考价|约\s*\d|大约|estimate|estimated|forecast|approx|projected)/i;

/** 来源类别判定：优先模式匹配，再按域名/来源名兜底。 */
export function classifySourceCategory(input: { title?: string; snippet?: string; source?: string; url?: string; explicit?: string | null }): SourceCategory {
  const text = `${input.title ?? ''} ${input.snippet ?? ''} ${input.source ?? ''}`;
  const host = hostOf(input.url ?? '');
  if (input.explicit && isKnownCategory(input.explicit)) return input.explicit as SourceCategory;
  if (host.endsWith('gov.cn') || host.endsWith('.gov') || host.endsWith('edu.cn') || host.endsWith('.edu')) {
    if (POLICY_RE.test(text)) return 'policy';
    if (LEGAL_RE.test(text)) return 'legal';
    if (MEDICAL_RE.test(text)) return 'medical';
    return 'official';
  }
  if (WEATHER_RE.test(text) || host.includes('weather') || host === 'wttr.in' || host.includes('open-meteo')) return 'weather';
  if (POLICY_RE.test(text)) return 'policy';
  if (LEGAL_RE.test(text)) return 'legal';
  if (MEDICAL_RE.test(text)) return 'medical';
  if (FINANCE_RE.test(text)) return 'finance';
  if (ACADEMIC_RE.test(text)) return 'academic';
  if (NEWS_RE.test(text)) return 'news';
  if (TECH_RE.test(text)) return 'tech';
  return 'general';
}

function isKnownCategory(v: string): boolean {
  return ['official', 'policy', 'legal', 'medical', 'finance', 'weather', 'academic', 'news', 'tech', 'general'].includes(v);
}

/**
 * 核实状态（确定性）：
 *  - 不安全 URL → unverified；
 *  - 标题/摘要含估算/预测/预计/参考价 → estimated；
 *  - 有发布日期且早于 365 天前 → stale；
 *  - 官方/教育域名或已知权威数据源（气象/油价模块）→ verified；
 *  - 其余 → unverified。
 */
export function assessVerification(input: {
  url: string;
  title: string;
  snippet?: string;
  source?: string;
  published_at?: string | null;
  provider?: string;
  category?: SourceCategory;
  nowMs?: number;
}): { status: VerificationStatus; note: string } {
  if (!isSafePublicUrl(input.url)) return { status: 'unverified', note: '链接非安全公网地址，不予采信' };
  const now = input.nowMs ?? Date.now();
  const text = `${input.title} ${input.snippet ?? ''} ${input.source ?? ''}`;
  const host = hostOf(input.url);
  const pub = normalizePublishedAt(input.published_at ?? null);
  const pubMs = pub ? Date.parse(pub) : NaN;
  const stale = Number.isFinite(pubMs) && now - pubMs > STALE_DAYS * 86400_000;
  if (stale) return { status: 'stale', note: `发布时间超过 ${STALE_DAYS} 天，信息可能过时` };
  const category = input.category ?? classifySourceCategory(input);
  if (isTrustedHost(host)) {
    return { status: 'verified', note: '官方/教育或权威数据源域名' };
  }
  if (category === 'weather' && (input.provider === 'direct' || /wttr|open-meteo|气象/i.test(input.source ?? ''))) {
    return { status: 'verified', note: '直连气象数据源' };
  }
  if (ESTIMATE_RE.test(text)) {
    return { status: 'estimated', note: '含估算/预测/参考口径，非确定事实' };
  }
  return { status: 'unverified', note: '来源未经权威渠道核实，请结合原文判断' };
}

/* -------------------------------------------------------------------------- */
/* 交叉验证                                                                    */
/* -------------------------------------------------------------------------- */

function titleTokens(title: string): Set<string> {
  const tokens = new Set<string>();
  const latin = title.toLowerCase().match(/[a-z0-9]{3,}/g) ?? [];
  for (const w of latin) tokens.add(w);
  const cjk = title.replace(/[^\u4e00-\u9fa5]/g, '');
  for (let i = 0; i < cjk.length - 1; i++) {
    tokens.add(cjk.slice(i, i + 2));
  }
  return tokens;
}

/**
 * 交叉验证：不同域名的来源标题共享 ≥2 个有效词（中文二元组/英文词）视为相互印证。
 * 返回每个来源的 corroborating_indices 与 cross_verified。
 */
export function computeCrossVerification(
  items: Array<{ title: string; domain?: string; url?: string; index?: number }>,
): Array<{ index: number; cross_verified: boolean; corroborating_indices: number[] }> {
  const domains = items.map((it) => (it.domain ?? hostOf(it.url ?? '')).toLowerCase());
  const tokens = items.map((it) => titleTokens(it.title));
  return items.map((it, i) => {
    const corroborating: number[] = [];
    for (let j = 0; j < items.length; j++) {
      if (i === j) continue;
      if (!domains[i] || !domains[j] || domains[i] === domains[j]) continue;
      let shared = 0;
      for (const t of tokens[i]!) {
        if (tokens[j]!.has(t)) shared += 1;
      }
      if (shared >= 2) corroborating.push(items[j]!.index ?? j + 1);
    }
    corroborating.sort((a, b) => a - b);
    return { index: it.index ?? i + 1, cross_verified: corroborating.length > 0, corroborating_indices: corroborating };
  });
}

/* -------------------------------------------------------------------------- */
/* 敏感领域与「如何核实」指引                                                   */
/* -------------------------------------------------------------------------- */

export type SensitiveDomain = 'finance' | 'medical' | 'legal' | 'policy';

const DOMAIN_GUIDANCE: Record<SensitiveDomain, string> = {
  finance:
    '涉及资金/投资：请以银行、交易所、监管机构（如央行、证监会、金融监管总局）官方渠道或产品官方公告为准，必要时咨询持牌专业人士；不要仅依据搜索摘要做出交易或转账决定。',
  medical:
    '涉及健康/用药：请咨询医生或药师，以正规医疗机构、药品说明书及国家药监局/卫健委等官方信息为准；不要据此自行诊断、停药或用药。',
  legal:
    '涉及法律：请以现行法律法规原文、司法机关或执业律师意见为准，并注意适用地区与生效时间；不要仅依据搜索摘要作出法律决定。',
  policy:
    '涉及政策法规：请以政府/主管部门官方网站发布的最新原文为准，核对发布日期、适用地区与生效时间。',
};

/** 识别问题是否属于需要严格核实的敏感领域（可同时命中多个）。 */
export function detectSensitiveDomains(message: string): SensitiveDomain[] {
  const text = String(message ?? '');
  const out: SensitiveDomain[] = [];
  if (FINANCE_RE.test(text) || /(汇|钱|税|工资|社保|公积金|报销)/.test(text) && /(怎么|多少|政策|比例|缴|贷)/.test(text)) out.push('finance');
  if (MEDICAL_RE.test(text) || /(吃什么药|副作用|剂量|发烧|疼|怀孕)/.test(text)) out.push('medical');
  if (LEGAL_RE.test(text)) out.push('legal');
  if (POLICY_RE.test(text)) out.push('policy');
  return out;
}

export function guidanceForDomains(domains: SensitiveDomain[]): string[] {
  const out: string[] = [];
  for (const d of domains) out.push(DOMAIN_GUIDANCE[d]);
  return out;
}

export type VerificationGuidance = {
  categories: SensitiveDomain[];
  missing_reliable_evidence: boolean;
  how_to_verify: string[];
  note: string;
};

/**
 * 判断本轮是否需要「如何核实」指引：敏感领域且缺少可靠证据（没有 verified 且未被交叉验证的来源）时给出确定性指引。
 */
export function buildVerificationGuidance(
  message: string,
  cards: Array<{ category?: string; verification_status?: string; cross_verified?: boolean }>,
): VerificationGuidance | null {
  const domains = detectSensitiveDomains(message);
  if (domains.length === 0) return null;
  const reliable = cards.some(
    (c) =>
      (c.verification_status === 'verified' || c.cross_verified === true) &&
      (domains.includes(c.category as SensitiveDomain) || c.category === 'official' || c.category === 'general'),
  );
  if (reliable) {
    return {
      categories: domains,
      missing_reliable_evidence: false,
      how_to_verify: [],
      note: '已包含可核实来源；仍建议以官方原文为准',
    };
  }
  return {
    categories: domains,
    missing_reliable_evidence: true,
    how_to_verify: guidanceForDomains(domains),
    note: '缺少可靠证据：以下为核实方法，不构成结论或建议',
  };
}

/** 把搜索命中统一装配为来源卡（编号从 1 开始；含类别、核实状态与交叉验证）。 */
export function buildSourceCardsFromHits(
  hits: Array<{ title: string; url: string; snippet?: string; source?: string; published_at?: string | null; provider?: string; summary_only?: boolean; extracted_text?: string }>,
  opts: { nowMs?: number; startIndex?: number } = {},
): SourceCard[] {
  const now = opts.nowMs ?? Date.now();
  const start = opts.startIndex ?? 1;
  const base = hits
    .filter((h) => h && typeof h.title === 'string' && typeof h.url === 'string' && h.title.trim())
    .map((h, i) => {
      const link = h.url.trim();
      const source = (h.source ?? '').trim() || hostOf(link) || '网页';
      const snippet = (h.extracted_text ?? h.snippet ?? '').replace(/\s+/g, ' ').trim().slice(0, 320);
      const category = classifySourceCategory({ title: h.title, snippet, source, url: link });
      const publishedAt = normalizePublishedAt(h.published_at ?? null);
      const verification = assessVerification({ url: link, title: h.title, snippet, source, published_at: publishedAt, provider: h.provider, category, nowMs: now });
      return { hit: h, link, source, snippet, category, publishedAt, verification, index: start + i };
    });
  const cross = computeCrossVerification(base.map((b) => ({ title: b.hit.title, url: b.link, index: b.index })));
  return base.map((b, i) => ({
    index: b.index,
    title: b.hit.title.replace(/\s+/g, ' ').trim().slice(0, 200),
    link: b.link,
    published_at: b.publishedAt,
    source: b.source,
    domain: hostOf(b.link),
    category: b.category,
    verification_status: b.verification.status,
    verification_note: b.verification.note,
    cross_verified: cross[i]?.cross_verified ?? false,
    corroborating_indices: cross[i]?.corroborating_indices ?? [],
    ...(b.hit.provider ? { provider: b.hit.provider } : {}),
    ...(b.hit.summary_only === true ? { summary_only: true } : {}),
    snippet: b.snippet,
  }));
}

/** 注入模型 system 的指引块（缺失可靠证据时，要求说明如何核实且不得给出确定性结论） */
export function buildGuidanceSystemBlock(guidance: VerificationGuidance): string {
  return [
    '[可靠证据不足 · 如何核实]',
    `本轮问题涉及敏感领域（${guidance.categories.join('/')}），且未检索到可核实/权威来源。`,
    '回答时必须明确说明缺少可靠依据，不要给出确定性结论、具体金额/剂量/法律意见或投资建议，并给出以下核实方法：',
    ...guidance.how_to_verify.map((g) => `- ${g}`),
  ].join('\n');
}
