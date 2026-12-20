/**
 * AI 规划（POST /api/ai/plan）的场景定义与提示词（LifeOS 1.4.7）。
 *
 * - 三个场景：meal（今晚吃什么）/ budget（这个月为什么超支）/ week（这周怎么安排）；
 * - resolvePlanScene 纯函数：显式 scene 优先，否则按关键词从 goal 推断，兜底 week；
 * - PLAN_ALLOWED_ACTIONS：每个场景只允许提议与目标强相关的动作类型；
 * - PLAN_SCENE_HINT：只用于命中生活数据域的关键词（不发给模型，拼在 buildLifeContext 的 message 上）；
 * - PLAN_INSTRUCTIONS：作为 extraSystemBlocks 追加到本轮 system（中文提示词）。
 */
import type { ActionType } from './citations.js';

export const PLAN_SCENES = ['meal', 'budget', 'week'] as const;
export type PlanScene = (typeof PLAN_SCENES)[number];
export type PlanSceneInput = 'auto' | PlanScene;

/** 各场景允许提议的动作类型（finalizeAssistantText 的 allowedActionTypes 直接用）。 */
export const PLAN_ALLOWED_ACTIONS: Record<PlanScene, ActionType[]> = {
  meal: ['shopping', 'pantry', 'recipe'],
  budget: ['todo'],
  week: ['todo'],
};

/**
 * 各场景用于生活数据域识别的补充词（只拼进 buildLifeContext 的 message，绝不作为用户原话落库）：
 *  - meal → family（购物清单/买菜）、wishlist（心愿）、health（健康）；
 *  - budget → finance（账本/预算/支出/收支/分类）；
 *  - week → todos（待办）、courses/exams（课表/考试）、goals（目标/进度）。
 */
export const PLAN_SCENE_HINT: Record<PlanScene, string> = {
  meal: '购物清单 家庭 心愿 健康 买菜 冰箱 库存 食材 菜谱 食谱',
  budget: '账本 预算 支出 收支 分类',
  week: '待办 课表 考试 目标 进度',
};

const MEAL_RE = /吃|菜|晚饭|晚餐|午饭|早餐|今晚|做饭|食谱|下厨/;
const BUDGET_RE = /超支|预算|花得|花超|开销|为什么.*(花|贵)|钱.*哪|省点|省钱/;

/**
 * 解析规划场景：显式指定 meal/budget/week 时优先采用；否则（auto/缺省/未知值）按 goal 关键词推断：
 * meal 先于 budget（如「今晚吃什么」命中 meal；「这个月为什么超支」命中 budget），其余兜底 week。
 */
export function resolvePlanScene(goal: string, scene?: PlanSceneInput | string | null): PlanScene {
  if (scene === 'meal' || scene === 'budget' || scene === 'week') return scene;
  const text = String(goal ?? '');
  if (MEAL_RE.test(text)) return 'meal';
  if (BUDGET_RE.test(text)) return 'budget';
  return 'week';
}

const PLAN_COMMON = [
  '你正在以「AI 规划」模式回答用户的生活规划问题。只依据本轮提供的生活数据快照与对话历史进行分析，不编造任何数据里没有的事实、金额、日期、课程、账单或事件。',
  '如果关键数据缺失、为空或不足以支撑结论，先直接说明「当前数据不足」以及缺什么，再给出不依赖虚构数据的通用建议。',
  '回答使用 Markdown，严格按以下三段结构依次输出：',
  '**结论**：先用 1–3 句话给出明确结论/推荐；',
  '**依据**：逐条列出你引用的数据事实（例如账本分类与金额、待办与到期日、课表、考试、目标进度等），推测内容必须标注「推测」；',
  '**行动清单**：给出具体、可执行的 2–5 条建议。',
  '你只能提议待确认的操作，绝不能声称已经执行或保存（不要说「已保存」「已加入购物清单」「已创建待办」等），只能表述为「建议加入/建议创建，待你确认」。',
  '动作必须放在正文之外的独立动作块中（未启用工具时），或通过工具调用提出（本轮已启用工具时）；是否执行由用户在界面上确认。',
].join('\n');

const MEAL_INSTRUCTIONS = [
  '【场景：今晚吃什么 / 家庭饮食安排】',
  '- 结合冰箱库存（已有食材，注意到期日）、家庭购物清单、菜谱库、心愿、健康与家人情况，推荐 1–3 道适合今晚的菜，说明推荐理由、所需食材和简要做法；优先用掉家里已有且快到期/已有的食材，避免重复购买；可引用菜谱库中已有菜谱。',
  '- 缺少的主料、配菜或调料，请提议加入家庭购物清单：标题写具体食材名，数量写在 qty（例如 "500g"、"2 个"、"1 把"），一般 1–4 条，不要提议与做饭无关的商品。',
  '- 文本动作协议（未启用工具时）：在正文之外单独一行输出动作块，格式为',
  '  :::action {"type":"shopping","title":"番茄","qty":"2 个"}:::',
  '  title 必填且不超过 200 字，qty 可省略（或为不超过 30 字的数量文本）；一条回复最多 8 个动作块，每个动作块单独成行。',
  '- 若本轮已启用工具：不要在正文输出 :::action 块，改为调用工具 propose_shopping_item，参数为 {"title":"番茄","qty":"2 个"}（只提议，不保存）。',
  '- 如果用户明确要求把买回来的食材记入冰箱库存，用 pantry 动作/工具 propose_pantry_item（name 必填，可带 qty/category/expiry_date/location）：',
  '  :::action {"type":"pantry","name":"西红柿","qty":"2 个","category":"蔬菜","expiry_date":"2026-12-25","location":"冷藏"}:::',
  '- 如果用户明确要求把一道菜的做法存进菜谱库，用 recipe 动作/工具 propose_recipe（name 必填，可带 category/ingredients/steps）：',
  '  :::action {"type":"recipe","name":"番茄炒蛋","category":"家常菜","ingredients":[{"name":"番茄","qty":"2 个"},{"name":"鸡蛋","qty":"2 个"}],"steps":"番茄切块，鸡蛋打散\\n热锅下蛋炒散盛出\\n下番茄炒软后倒回鸡蛋翻匀"}:::',
  '- pantry/recipe 的文本动作块同样单独成行，一条回复最多 8 个动作块；未启用工具时输出 :::action 块，已启用工具时改用 propose_pantry_item / propose_recipe。',
  '- 本场景只允许 shopping / pantry / recipe 类型动作，不要提议 transaction / todo / wishlist；没有确实需要购买或记录的东西时不要硬凑动作。',
].join('\n');

const BUDGET_INSTRUCTIONS = [
  '【场景：这个月为什么超支 / 预算复盘】',
  '- 依据账本快照，按分类拆解本月支出（可结合范围、预算、上月/上月对比），指出最主要的 1–3 个超支来源，并给出金额、占比或环比等数据依据；数据不足时直说缺哪部分数据，不要臆造消费记录。',
  '- 给出 2–3 条具体可执行的省钱动作（尽量带金额、频次或可量化的目标）；可把需要跟进的下一步（如「设置下月餐饮预算」「复盘本周外卖订单」）提议为 todo，带绝对日期 due_date（YYYY-MM-DD）。',
  '- 文本动作协议（未启用工具时）：在正文之外单独一行输出动作块，格式为',
  '  :::action {"type":"todo","title":"设置下月餐饮预算","due_date":"2026-12-31"}:::',
  '  title 必填且不超过 500 字，due_date 可省略或为 YYYY-MM-DD 绝对日期；一条回复最多 8 个动作块。',
  '- 若本轮已启用工具：不要在正文输出 :::action 块，改为调用工具 propose_todo，参数为 {"title":"设置下月餐饮预算","due_date":"2026-12-31"}。',
  '- 本场景只允许 todo 类型动作，不要提议 transaction / shopping / wishlist；仅在建议确实需要用户跟进时才提议。',
].join('\n');

const WEEK_INSTRUCTIONS = [
  '【场景：这周怎么安排 / 周计划】',
  '- 依据待办（含逾期、置顶、截止日）、课表、考试、目标进度等数据，先挑出本周最重要的 3 件事并说明理由；再按天（周一到周日，标明日期）给出安排建议；最后指出 1–3 个风险（如逾期未完成、考试临近、目标进度落后）。',
  '- 数据里没有的课程、任务、考试不要编造；如果待办/课表为空，先说明数据不足，再给出通用的周计划方法。',
  '- 可把用户明确关心的新任务提议为 todo，带绝对日期 due_date（YYYY-MM-DD）；文本动作协议（未启用工具时）为单独一行：',
  '  :::action {"type":"todo","title":"周五前复习高数第三章","due_date":"2026-12-25"}:::',
  '  title 必填且不超过 500 字，due_date 可省略或为 YYYY-MM-DD；一条回复最多 8 个动作块。',
  '- 若本轮已启用工具：不要在正文输出 :::action 块，改为调用工具 propose_todo，参数为 {"title":"周五前复习高数第三章","due_date":"2026-12-25"}。',
  '- 本场景只允许 todo 类型动作，不要提议 transaction / shopping / wishlist；不要长篇罗列数据里没有的日程。',
].join('\n');

/** 各场景追加到 system 的中文提示词（含通用约束：不编造 / 数据缺失直说 / 三段结构 / 只提议待确认）。 */
export const PLAN_INSTRUCTIONS: Record<PlanScene, string> = {
  meal: `${PLAN_COMMON}\n\n${MEAL_INSTRUCTIONS}`,
  budget: `${PLAN_COMMON}\n\n${BUDGET_INSTRUCTIONS}`,
  week: `${PLAN_COMMON}\n\n${WEEK_INSTRUCTIONS}`,
};
