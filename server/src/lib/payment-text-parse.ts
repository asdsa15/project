/**
 * LifeOS v1.9 P0：支付通知文本 LLM 兜底识别（纯函数 + 提示词，可离线单测）。
 *
 * 用途：本机通知解析失败/方向歧义/缺少金额时，用户可在收件箱点击「AI 识别」，
 * 把脱敏后的通知文本发给 POST /api/payment-events/parse-text，由服务端 LLM 提取
 * 结构化字段并返回建议值（requires_confirmation=true，绝不自动建账/入账）。
 * 服务端只在路由层调用 LLM 与归一函数；本文件不访问数据库、不发网络请求。
 */
import type { ChatMessage } from './llm.js';
import { normalizeImportDate } from './import-csv.js';
import {
  MAX_AMOUNT_CENTS,
  normalizePaymentEventDirection,
  normalizePaymentEventKind,
  type PaymentEventKind,
} from './payment-events.js';

export type PaymentTextDirection = 'expense' | 'income' | 'unknown';

export type PaymentTextParseFields = {
  kind: PaymentEventKind;
  direction: PaymentTextDirection;
  amount_cents: number | null;
  counterparty: string | null;
  category: string;
  note: string;
  occurred_at: string | null;
};

export const PAYMENT_TEXT_PARSE_PROMPT = [
  '你是 LifeOS 的支付通知文本识别助手。用户会给你一段来自手机通知/短信/聊天记录的支付或转账文本，请提取结构化信息。',
  '只输出一个 JSON 对象，不要 markdown 代码块，不要解释。',
  'JSON 字段（全部必填，不确定或文本里没有的用 null，严禁臆造）：',
  '{',
  '  "kind": "payment | transfer | red_packet | refund | auto_debit | internal_move",',
  '  "direction": "expense | income | unknown",',
  '  "amount_cents": 金额（单位：分，整数；文本里没有可靠金额时为 null，不要猜测）,',
  '  "counterparty": "交易对方/收款人/付款人/聊天对象昵称或 null",',
  '  "category": "分类：餐饮/交通/购物/日用/娱乐/医疗/住房/工资/转账/红包/退款/其他 之一",',
  '  "note": "简短备注（≤30 字，可为空字符串）",',
  '  "occurred_at": "ISO 8601 时间（如 2026-12-21T12:30:00+08:00）；文本没有明确时间时为 null",',
  '  "confidence": 0 到 1 之间的小数（对本次提取结果的置信度）',
  '}',
  '判定规则：',
  '- transfer：转账、AA 收款、群收款、「[转账]」「转账给…」「收到…的转账」「你已转账给…」；',
  '  「已收款/已收钱/到账/收到/向你转账/确认收款」倾向 income；「转账给/已转出/付款给/发出」倾向 expense；',
  '  同时出现收支线索或无法判断时 direction 必须是 unknown，绝不猜测；',
  '- red_packet：微信红包/拼手气红包（收或发）；',
  '- refund：退款/退回/退还（direction 通常为 income）；',
  '- auto_debit：自动扣款、免密支付、自动续费、代扣；',
  '- internal_move：信用卡/花呗/白条还款、提现、零钱通/余额宝/理财等本人账户间划转（不计收支）；',
  '- payment：其余消费、商户付款、扫码付款、面对面收款；',
  '- 金额必须换算成「分」的整数输出（例如 12.50 元 → 1250）；没有金额或金额不可靠时 amount_cents 必须为 null；',
  '- 时间不明确时 occurred_at 必须为 null；不要编造日期。',
].join('\n');

/** 构造文本识别 messages（system 提示词 + user 通知文本，文本最多 800 字由路由 zod 校验）。 */
export function buildPaymentTextParseMessages(text: string): ChatMessage[] {
  return [
    { role: 'system', content: PAYMENT_TEXT_PARSE_PROMPT },
    { role: 'user', content: `请识别以下支付通知文本，按要求返回 JSON：\n${text}` },
  ];
}

function cleanStr(v: unknown, maxLen: number): string | null {
  if (typeof v !== 'string') return null;
  const s = v.trim();
  if (s === '') return null;
  return s.length > maxLen ? s.slice(0, maxLen) : s;
}

function clampConfidence(v: unknown): number | null {
  if (typeof v !== 'number' || !Number.isFinite(v)) return null;
  if (v < 0) return 0;
  if (v > 1) return 1;
  return v;
}

function parseCentsAllowZero(v: unknown): number | null {
  if (typeof v === 'number') {
    return Number.isInteger(v) && v >= 0 && v <= MAX_AMOUNT_CENTS ? v : null;
  }
  if (typeof v === 'string') {
    const s = v.trim().replace(/[¥￥,，\s]/g, '');
    if (!/^\d+$/.test(s)) return null;
    const n = Number(s);
    return Number.isInteger(n) && n >= 0 && n <= MAX_AMOUNT_CENTS ? n : null;
  }
  return null;
}

function defaultCategoryForKind(kind: PaymentEventKind): string {
  switch (kind) {
    case 'transfer':
      return '转账';
    case 'red_packet':
      return '红包';
    case 'refund':
      return '退款';
    default:
      return '其他';
  }
}

export type NormalizedPaymentTextParse = {
  fields: PaymentTextParseFields;
  confidence: number;
  warnings: string[];
  /** v2.0：候选分类（首个为建议分类；供人工核对时快速点选）。 */
  candidate_categories: string[];
};

/** 按场景给出候选分类列表（首个为模型建议分类，含兜底默认）。 */
export function paymentTextCandidateCategories(fields: PaymentTextParseFields): string[] {
  const out: string[] = [];
  const push = (c: string) => {
    const t = c.trim();
    if (t && !out.includes(t)) out.push(t);
  };
  push(fields.category);
  switch (fields.kind) {
    case 'transfer':
      push('转账');
      break;
    case 'red_packet':
      push('红包');
      break;
    case 'refund':
      push('退款');
      break;
    case 'auto_debit':
      push('会员订阅');
      push('通讯');
      push('居家');
      break;
    default:
      if (fields.category.trim() === '' || fields.category.trim() === '其他') {
        push('餐饮');
        push('交通');
        push('购物');
        push('娱乐');
        push('医疗');
        push('居家');
        push('教育');
        push('生活');
      }
  }
  return out;
}

/**
 * LLM 文本识别 JSON → 白名单字段（永不 throw）。
 * amount_cents 必须是 ≥0 的整数分（或 null）；direction 只输出 expense/income/unknown；
 * occurred_at 用 normalizeImportDate 归一；越界/非法值置 null 并附 warnings。
 */
export function normalizePaymentTextParse(raw: unknown): NormalizedPaymentTextParse {
  const warnings: string[] = [];
  const isObject = raw !== null && typeof raw === 'object' && !Array.isArray(raw);
  if (!isObject) warnings.push('result_not_object');
  const src = isObject ? (raw as Record<string, unknown>) : {};

  let kind: PaymentEventKind = 'payment';
  if (typeof src.kind === 'string' && src.kind.trim() !== '') {
    const lowered = src.kind.trim().toLowerCase();
    kind = normalizePaymentEventKind(lowered);
    if (kind === 'payment' && !['payment', 'purchase', 'consume', 'expense'].includes(lowered)) {
      warnings.push('kind_unknown_defaulted_payment');
    }
  } else {
    warnings.push('kind_missing_defaulted_payment');
  }

  let direction: PaymentTextDirection;
  const rawDirection = normalizePaymentEventDirection(src.direction);
  if (rawDirection === 'expense' || rawDirection === 'income') {
    direction = rawDirection;
  } else if (rawDirection === 'refund') {
    // 文本识别对外只暴露 expense/income/unknown 三态：退款归为收入方向，kind 仍保留 refund。
    direction = 'income';
  } else {
    direction = 'unknown';
    if (typeof src.direction === 'string' && src.direction.trim() !== '') warnings.push('direction_unknown');
  }

  let amount: number | null = null;
  if (src.amount_cents !== undefined && src.amount_cents !== null) {
    amount = parseCentsAllowZero(src.amount_cents);
    if (amount === null) warnings.push('amount_cents_invalid');
  } else if (src.amount_yuan !== undefined && src.amount_yuan !== null) {
    // 兼容模型误用「元」（非负数字）：转成分
    const n =
      typeof src.amount_yuan === 'number'
        ? src.amount_yuan
        : typeof src.amount_yuan === 'string'
          ? Number(src.amount_yuan.replace(/[¥￥,，\s]/g, ''))
          : NaN;
    if (Number.isFinite(n) && n >= 0) {
      const cents = Math.round(n * 100);
      if (cents >= 0 && cents <= MAX_AMOUNT_CENTS) amount = cents;
      else warnings.push('amount_cents_invalid');
    } else {
      warnings.push('amount_cents_invalid');
    }
  }

  let occurredAt: string | null = null;
  if (typeof src.occurred_at === 'string' && src.occurred_at.trim() !== '') {
    occurredAt = normalizeImportDate(src.occurred_at);
    if (occurredAt === null) warnings.push('occurred_at_invalid');
  }

  let confidence = 0;
  if (isObject) {
    const parsedConfidence = clampConfidence(src.confidence);
    if (parsedConfidence === null) {
      confidence = 0.5;
      warnings.push('confidence_defaulted');
    } else {
      confidence = parsedConfidence;
    }
  }

  const fields: PaymentTextParseFields = {
    kind,
    direction,
    amount_cents: amount,
    counterparty: cleanStr(src.counterparty, 120),
    category: cleanStr(src.category, 40) ?? defaultCategoryForKind(kind),
    note: cleanStr(src.note, 120) ?? '',
    occurred_at: occurredAt,
  };
  return { fields, confidence, warnings, candidate_categories: paymentTextCandidateCategories(fields) };
}
