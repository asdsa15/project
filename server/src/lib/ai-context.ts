/**
 * AI 对话上下文判定纯函数（无 IO、无第三方依赖，便于单测与复用）。
 *
 * 背景（v2 评估意见）：旧实现把所有 length <= 10 的输入都当成对上一轮的追问，
 * 导致先问「成都明天天气」再问「羽毛球赛程」时被错误继承天气条件。
 * 现行规则：
 *  - fresh    ：绝不继承上一轮检索条件，按原文新查询；
 *  - followup ：强制带上一轮上下文（若没有上一轮用户消息则退化为 fresh）；
 *  - auto     ：仅当「存在上一轮用户消息 + 含有明确指代/延续词 + 很短（≤20 字）」时才继承。
 */

export type ContextMode = 'auto' | 'fresh' | 'followup';
export type ResolvedContextMode = 'fresh' | 'followup';

/** auto 模式下判定为追问的最大长度（按 Unicode 码点计，中文 1 字 = 1） */
export const FOLLOWUP_MAX_CHARS = 20;

/** 明确的指代 / 延续 / 追问词（命中任意一个即视为有追问意图，但仍受长度限制） */
export const FOLLOWUP_MARKERS = [
  '那', '呢', '它', '这个', '那个', '再查', '继续', '还有', '为什么', '怎么办',
  '详细', '对比', '换成', '同一', '同样', '也一样', '不是', '上面', '刚才',
  // 兼容旧版「重试/展开」类追问
  '重试', '再试', '重新', '展开',
] as const;

/** 统计 Unicode 码点长度（避免 emoji / 代理对把长度算成 2） */
export function countChars(text: string): number {
  return Array.from(text).length;
}

/** 消息是否包含明确的指代 / 延续词 */
export function hasFollowupMarker(message: string): boolean {
  return FOLLOWUP_MARKERS.some((marker) => message.includes(marker));
}

/**
 * 解析最终上下文模式。
 *
 * @param message 当前用户消息（原文）
 * @param mode    请求体里的 context_mode，缺省为 'auto'
 * @param hasPreviousUserMessage 当前会话里是否存在上一轮用户消息
 * @returns 最终生效的模式：'fresh' 或 'followup'
 */
export function resolveContextMode(
  message: string,
  mode: ContextMode = 'auto',
  hasPreviousUserMessage = true,
): ResolvedContextMode {
  const text = message.trim();

  if (mode === 'fresh') return 'fresh';
  if (mode === 'followup') return hasPreviousUserMessage ? 'followup' : 'fresh';

  // auto：没有上一轮、过长、或不含明确指代/延续词，一律按新查询处理
  if (!hasPreviousUserMessage) return 'fresh';
  if (countChars(text) > FOLLOWUP_MAX_CHARS) return 'fresh';
  return hasFollowupMarker(text) ? 'followup' : 'fresh';
}

/** 追问里可安全剔除的口水词（不影响检索关键词本身） */
const FOLLOWUP_FILLER =
  /(重试一下|再试一次|重新查一下|重新查|再查一下|再查一次|再查查|再查|详细说说|详细讲讲|详细讲|展开说说|展开讲讲|继续说|继续|重试)/g;

/**
 * 生成联网检索词：
 *  - fresh / 没有上一轮：直接用本次原文；
 *  - followup：把上一轮用户问题与本次追问拼在一起（与旧实现行为一致，供检索延续上下文）。
 */
export function buildSearchQuery(
  message: string,
  resolvedMode: ResolvedContextMode,
  lastUserMessage: string,
): string {
  const text = message.trim();
  const previous = lastUserMessage.trim();
  if (resolvedMode !== 'followup' || !previous) return text;

  const cleaned = text
    .replace(FOLLOWUP_FILLER, ' ')
    .replace(/^[那，,、\s]+/, '')
    .replace(/[呢吧吗？?。！!，,\s]+$/, '')
    .trim();
  return cleaned ? `${previous} ${cleaned}` : previous;
}

const WEEKDAYS_ZH = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'] as const;

export type BeijingDateInfo = {
  /** 北京时间日期 YYYY-MM-DD */
  date: string;
  /** 中文星期，如「星期六」 */
  weekday: string;
  /** JS 星期序号：0=星期日 … 6=星期六 */
  weekdayIndex: number;
  /** 可直接注入 system 的锚点文本 */
  text: string;
};

/** 按北京时间（UTC+8）计算「今天是……」日期锚点，供 system 提示与个人上下文复用 */
export function getBeijingDateInfo(nowMs: number = Date.now()): BeijingDateInfo {
  const shifted = new Date(nowMs + 8 * 3600_000);
  const date = shifted.toISOString().slice(0, 10);
  const weekdayIndex = shifted.getUTCDay();
  const weekday = WEEKDAYS_ZH[weekdayIndex] ?? '星期日';
  return {
    date,
    weekday,
    weekdayIndex,
    text: `今天是 ${date} ${weekday}（北京时间 UTC+8）`,
  };
}
