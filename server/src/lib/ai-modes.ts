/**
 * §10.3 AI 五种模式、三档约束与上下文档位（纯函数，便于测试）。
 *
 * 模式（请求值）：auto | quick | direct | agent | web | research | pure
 *  - auto：确定性启发式选择 quick / agent / research；
 *  - quick：快速回答（直答，不启用工具；联网/个人数据仅在请求显式开启时使用）；
 *  - direct / pure：纯模型（关闭工具、联网检索、个人数据注入；约束强制 strict；响应披露远端模型仍接收用户输入）；
 *  - agent：管家（启用工具与 v1.8 只读/提案工具；联网/个人数据按请求与成员能力）；
 *  - web：旧联网研究别名（保留既有行为：强制联网 + 工具）；
 *  - research：深度研究（强制联网、展示检索进度与来源、不启用写操作工具）。
 * 旧请求未传 mode 时行为与旧版完全一致（resolved='legacy'）。
 *
 * 约束档位：loose | standard | strict（默认 standard；direct/pure 强制 strict）。
 */

export const AI_MODES = ['auto', 'quick', 'direct', 'agent', 'web', 'research', 'pure'] as const;
export type AiMode = (typeof AI_MODES)[number];

export type ResolvedMode = 'legacy' | 'quick' | 'pure' | 'agent' | 'web' | 'research';

export const CONSTRAINT_LEVELS = ['loose', 'standard', 'strict'] as const;
export type ConstraintLevel = (typeof CONSTRAINT_LEVELS)[number];

export const CONTEXT_TIER_KEYS = ['short', 'medium', 'long', 'max'] as const;
export type ContextTier = (typeof CONTEXT_TIER_KEYS)[number];

/** 归一化模式别名；未知返回 null */
export function normalizeMode(raw: unknown): AiMode | null {
  if (typeof raw !== 'string') return null;
  const v = raw.trim().toLowerCase();
  if ((AI_MODES as readonly string[]).includes(v)) return v as AiMode;
  if (v === 'fast' || v === 'fast_answer') return 'quick';
  if (v === 'deep' || v === 'deep_research') return 'research';
  if (v === 'pure_model') return 'pure';
  if (v === 'chat' || v === 'smart') return 'auto';
  return null;
}

/**
 * §5.1 跨模式历史隔离：
 *  - 纯聊天（isPure=true）只保留同一纯聊天片段内的历史，绝不带入智能模式历史或工具结果；
 *  - 智能模式（isPure=false）保留智能模式历史，不混入纯聊天片段。
 */
export function filterHistoryForMode<T extends { mode?: string | null; is_pure?: boolean | number | null }>(
  messages: T[],
  isPure: boolean,
): T[] {
  const isMsgPure = (m: T): boolean => {
    if (m.is_pure === true || m.is_pure === 1) return true;
    const mode = String(m.mode ?? '').toLowerCase();
    return mode === 'pure' || mode === 'direct';
  };
  if (isPure) {
    // 只保留末尾连续的纯聊天片段（切换模式即开启独立上下文）
    const out: T[] = [];
    for (let i = messages.length - 1; i >= 0; i -= 1) {
      if (!isMsgPure(messages[i]!)) break;
      out.push(messages[i]!);
    }
    return out.reverse();
  }
  return messages.filter((m) => !isMsgPure(m));
}

export function normalizeConstraintLevel(raw: unknown): ConstraintLevel | null {
  if (typeof raw !== 'string') return null;
  const v = raw.trim().toLowerCase();
  return (CONSTRAINT_LEVELS as readonly string[]).includes(v) ? (v as ConstraintLevel) : null;
}

/** 归一化上下文档位；'1m' 为 max 的别名 */
export function normalizeContextTier(raw: unknown): ContextTier | null {
  if (typeof raw !== 'string') return null;
  const v = raw.trim().toLowerCase();
  if (v === '1m' || v === '1m_full' || v === 'full') return 'max';
  return (CONTEXT_TIER_KEYS as readonly string[]).includes(v) ? (v as ContextTier) : null;
}

/* -------------------------------------------------------------------------- */
/* 确定性启发式                                                                */
/* -------------------------------------------------------------------------- */

/** 明确写操作/动作意图（严格档位下仅此时才开放写操作提案工具） */
export const ACTION_INTENT_RE =
  /(记一笔|记一下|记账|记个|帮我记|添加待办|加个待办|记个待办|加个?待办|心愿单|加入购物清单|购物清单|放进冰箱|冰箱库存|添加菜谱|记下来|登记作业|登记|提交报销|待报销|报销|请假|换班|调班|取消班次|交接给|转交给|记住我|记住：|提醒我|设个提醒|新建待办|创建待办)/;

/** 需要实时/最新信息的任务 */
export const CURRENT_INFO_RE =
  /(最新|最近有什么|近期|今天|今日|现在|目前|实时|新闻|热点|热搜|发生了什么|大事件|天气|气温|下雨|油价|汇率|股价|行情|赛程|比分|发布会|上线|政策|法规|最新消息|资讯|news|latest|weather|price)/i;

/** 需要读取/操作个人生活数据的任务（§2 排除健康/用药/证件） */
export const LIFE_DATA_RE =
  /(账单|明细|支出|收入|花了|花费|待办|日程|课表|作业|成绩|冰箱|库存|食材|菜谱|食谱|购物清单|心愿|比价|固定支出|订阅|续费|对账|预算|报销|垫付|待收|班次|排班|行程|快递|包裹|安排|计划)/;

export type AutoModeContext = {
  actionIntent?: boolean;
  lifeData?: boolean;
  currentInfo?: boolean;
};

export function detectActionIntent(message: string): boolean {
  return ACTION_INTENT_RE.test(message);
}

export function detectCurrentInfo(message: string): boolean {
  return CURRENT_INFO_RE.test(message);
}

export function detectLifeData(message: string): boolean {
  return LIFE_DATA_RE.test(message);
}

/**
 * auto 模式的确定性选择：
 *  1. 明确动作或命中个人生活数据 → agent（需要工具/数据）；
 *  2. 需要实时/最新信息 → research（联网检索并展示来源）；
 *  3. 其余（简单事实/创作/闲聊/翻译/计算）→ quick。
 */
export function resolveAutoMode(message: string, ctx: AutoModeContext = {}): 'quick' | 'agent' | 'research' {
  const text = String(message ?? '');
  const action = ctx.actionIntent ?? detectActionIntent(text);
  const life = ctx.lifeData ?? detectLifeData(text);
  const current = ctx.currentInfo ?? detectCurrentInfo(text);
  if (action || life) return 'agent';
  if (current) return 'research';
  return 'quick';
}

/* -------------------------------------------------------------------------- */
/* 模式策略                                                                    */
/* -------------------------------------------------------------------------- */

export type ModePolicy = {
  requested: AiMode | null;
  resolved: ResolvedMode;
  /** 纯模型：跳过 LifeOS 系统前缀/工具/联网/个人数据（direct/pure） */
  pure: boolean;
  /** 深度研究：展示检索进度与来源 */
  research: boolean;
  /** 最终是否联网搜索（已合并请求与成员能力） */
  webSearch: boolean;
  /** 最终是否注入个人数据 */
  personalData: boolean;
  /** 工具策略：off = 无工具；legacy = 仅旧提案工具；all = 旧提案 + v18 提案/只读工具 */
  tools: 'off' | 'legacy' | 'all';
  /** v1.8 工具门控 */
  v18: 'off' | 'intent' | 'always';
  /** 约束是否被模式强制（direct/pure → strict） */
  constraintForced: 'strict' | null;
  /** true = 响应必须披露远端模型仍会收到用户输入（纯模型/直答均如此，纯模型显式强调） */
  llmInputDisclosure: boolean;
  /** 模式选择说明（用于 meta） */
  reason: string;
};

export type ModeRequestContext = {
  webSearchRequested?: boolean;
  personalDataRequested?: boolean;
  memberCaps: { web_search: boolean; personal_data: boolean };
  actionIntent?: boolean;
  lifeData?: boolean;
  currentInfo?: boolean;
  /** 数据域命中（Context Gateway 结果，可用于 auto/agent 判定） */
  dataDomainsCount?: number;
};

/**
 * 解析请求模式为实际策略。requested 为 undefined 时返回 legacy（旧行为不变）。
 */
export function resolveModePolicy(requested: AiMode | null | undefined, message: string, ctx: ModeRequestContext): ModePolicy {
  const caps = ctx.memberCaps;
  const webReq = ctx.webSearchRequested;
  const personalReq = ctx.personalDataRequested;
  const actionIntent = ctx.actionIntent ?? detectActionIntent(message);
  const lifeData = ctx.lifeData ?? (detectLifeData(message) || (ctx.dataDomainsCount ?? 0) > 0);
  const currentInfo = ctx.currentInfo ?? detectCurrentInfo(message);
  const base = {
    requested: requested ?? null,
    pure: false,
    research: false,
    constraintForced: null as 'strict' | null,
    llmInputDisclosure: true,
  };
  if (!requested) {
    return {
      ...base,
      resolved: 'legacy',
      webSearch: webReq ?? caps.web_search,
      personalData: personalReq ?? caps.personal_data,
      tools: 'all',
      v18: 'intent',
      reason: 'legacy 缺省行为（与旧版一致）',
    };
  }
  let mode: Exclude<AiMode, 'auto'>;
  let reason = '';
  if (requested === 'auto') {
    mode = resolveAutoMode(message, { actionIntent, lifeData, currentInfo });
    reason = `auto → ${mode}（${mode === 'agent' ? '动作/生活数据' : mode === 'research' ? '实时信息' : '简单问答'}）`;
  } else {
    mode = requested;
    reason = `显式模式 ${requested}`;
  }
  if (mode === 'direct' || mode === 'pure') {
    return {
      ...base,
      resolved: 'pure',
      pure: true,
      webSearch: false,
      personalData: false,
      tools: 'off',
      v18: 'off',
      constraintForced: 'strict',
      reason: `${reason}；纯模型关闭工具/联网/个人数据，约束强制 strict`,
    };
  }
  if (mode === 'quick') {
    return {
      ...base,
      resolved: 'quick',
      webSearch: webReq === true,
      personalData: personalReq === true,
      tools: 'off',
      v18: 'off',
      reason: `${reason}；快速回答不启用工具，联网/个人数据仅显式开启`,
    };
  }
  if (mode === 'agent') {
    return {
      ...base,
      resolved: 'agent',
      webSearch: webReq ?? caps.web_search,
      personalData: personalReq ?? caps.personal_data,
      tools: 'all',
      v18: 'always',
      reason: `${reason}；启用工具与 v1.8 只读/提案工具`,
    };
  }
  if (mode === 'web') {
    // 旧联网研究别名：强制联网 + 工具（保留既有行为）
    return {
      ...base,
      resolved: 'web',
      webSearch: true,
      personalData: personalReq ?? caps.personal_data,
      tools: 'all',
      v18: 'always',
      reason: `${reason}；web 为旧联网研究别名（强制联网 + 工具）`,
    };
  }
  // research：深度研究，强制联网、不启用写操作工具
  return {
    ...base,
    resolved: 'research',
    research: true,
    webSearch: true,
    personalData: personalReq ?? caps.personal_data,
    tools: 'off',
    v18: 'off',
    reason: `${reason}；深度研究强制联网并展示检索进度与来源`,
  };
}

/** 深度研究/联网展示用的阶段事件（沿用 SSE status 事件；stage 为追加字段） */
export const RESEARCH_STAGES = {
  searchStart: { stage: 'research_search', message: '深度研究：正在多源检索…' },
  searchDone: { stage: 'research_sources', message: '深度研究：已整理来源，正在综合回答…' },
  noResults: { stage: 'research_empty', message: '深度研究：未检索到可用来源，改用模型知识回答并注明未核实…' },
} as const;

/* -------------------------------------------------------------------------- */
/* 三档约束                                                                    */
/* -------------------------------------------------------------------------- */

export type ConstraintPolicyRow = {
  level: ConstraintLevel;
  label: string;
  expression: string;
  citation: string;
  tools: string;
};

/** 三档约束规则表（同时随 /api/ai/modes 暴露给客户端展示） */
export const CONSTRAINT_POLICY_TABLE: ConstraintPolicyRow[] = [
  {
    level: 'loose',
    label: '宽松',
    expression: '自然宽松，可适度展开、举例与补充背景，不强制固定格式',
    citation: '引用外部事实时标注 [n] 来源编号；常识性内容可不标注',
    tools: '按当前模式允许的工具集使用；不额外收紧',
  },
  {
    level: 'standard',
    label: '标准',
    expression: '简洁自然、结论先行，沿用默认系统提示词',
    citation: '外部事实标注 [n]；非联网知识说明「基于已有知识，建议核实」',
    tools: '按当前模式允许的工具集使用',
  },
  {
    level: 'strict',
    label: '严格',
    expression: '严格克制：不夸张、不猜测、不空泛；只陈述有依据的内容',
    citation: '每个外部事实必须标注 [n]；无法核实的必须明确写「未核实」，不得编造来源、链接、日期或数字',
    tools: '仅使用与当前问题直接相关的工具；未明确要求的写操作提案工具不主动调用；不扩大数据权限，敏感操作仍需用户确认',
  },
];

export function resolveConstraintLevel(requested: ConstraintLevel | null | undefined, resolvedMode: ResolvedMode): {
  level: ConstraintLevel;
  forced: boolean;
} {
  if (resolvedMode === 'pure') return { level: 'strict', forced: true };
  return { level: requested ?? 'standard', forced: false };
}

export const LOOSE_CONSTRAINT_INSTRUCTIONS = [
  '[本轮约束档位：宽松]',
  '回答可以更自然展开，适度举例或补充背景，但仍须遵守日期、引用与安全规则；引用外部事实时标 [n]，常识可不标。',
].join('\n');

export const STRICT_CONSTRAINT_INSTRUCTIONS = [
  '[本轮约束档位：严格]',
  '1. 表达：严格克制，只陈述有依据的内容；不夸张、不猜测、不编造，不输出无依据的推测或空泛建议。',
  '2. 引用：凡引用外部事实、数字、日期或观点必须标注真实存在的 [n] 来源编号；无法从结果核实的必须写明「未核实」，不得编造来源、链接、日期或数字。',
  '3. 工具：只使用与当前问题直接相关的工具；用户没有明确要求的写操作不要主动生成提案；不扩大数据权限，任何写操作仍需用户确认。',
  '4. 约束档位只收紧表达与引用，不会扩大数据权限，也不会取消敏感操作确认。',
].join('\n');

export function buildConstraintBlock(level: ConstraintLevel): string | null {
  if (level === 'strict') return STRICT_CONSTRAINT_INSTRUCTIONS;
  if (level === 'loose') return LOOSE_CONSTRAINT_INSTRUCTIONS;
  return null;
}

/* -------------------------------------------------------------------------- */
/* 上下文档位                                                                  */
/* -------------------------------------------------------------------------- */

export type ContextTierSpec = {
  tier: ContextTier;
  label: string;
  maxMessages: number;
  charBudget: number;
  /** 使用该档位所需的模型最小 max_context（tokens）；不足时拒绝并给出建议 */
  requiredContext: number;
  note: string;
};

export const CONTEXT_TIERS: Record<ContextTier, ContextTierSpec> = {
  short: { tier: 'short', label: '短', maxMessages: 8, charBudget: 2000, requiredContext: 0, note: '最近 4 轮左右，适合快速追问' },
  medium: { tier: 'medium', label: '中', maxMessages: 16, charBudget: 5000, requiredContext: 8000, note: '默认预算规模（约 8 轮）' },
  long: { tier: 'long', label: '长', maxMessages: 32, charBudget: 15000, requiredContext: 32000, note: '较长对话历史，需模型支持 32k 以上上下文' },
  max: { tier: 'max', label: '全量（1M 别名）', maxMessages: 80, charBudget: 60000, requiredContext: 128000, note: '长文档/超长对话；需模型支持 128k 以上上下文，须显式选择' },
};

export type ContextTierResolution =
  | {
      ok: true;
      tier: ContextTier;
      maxMessages: number;
      charBudget: number;
      requiredContext: number;
      clamped: boolean;
      note: string;
    }
  | {
      ok: false;
      code: 'context_tier_unsupported';
      requested_tier: ContextTier;
      max_context: number;
      required_context: number;
      message: string;
      suggestion: string;
    };

/**
 * 解析上下文档位：
 *  - 档位所需 max_context 超过当前模型能力 → 明确拒绝（400 context_tier_unsupported + 上限与建议）；
 *  - 未超过但档位预算超出模型派生预算（modelMaxMessages/modelCharBudget）→ 裁剪到模型预算并标 clamped。
 */
export function resolveContextTier(
  tier: ContextTier,
  modelMaxContext: number,
  modelBudget?: { maxMessages?: number; charBudget?: number },
): ContextTierResolution {
  const spec = CONTEXT_TIERS[tier];
  const maxContext = Number.isFinite(modelMaxContext) && modelMaxContext > 0 ? modelMaxContext : 0;
  if (spec.requiredContext > maxContext) {
    const suggestion = '请改用更小的上下文档位（short/medium/long），或把长文档分段摘要后再提问';
    return {
      ok: false,
      code: 'context_tier_unsupported',
      requested_tier: tier,
      max_context: maxContext,
      required_context: spec.requiredContext,
      message: `当前模型最大上下文为 ${maxContext} tokens，不支持 ${tier} 档（需要至少 ${spec.requiredContext} tokens）。${suggestion}`,
      suggestion,
    };
  }
  const modelMaxMessages = modelBudget?.maxMessages && modelBudget.maxMessages > 0 ? modelBudget.maxMessages : spec.maxMessages;
  const modelCharBudget = modelBudget?.charBudget && modelBudget.charBudget > 0 ? modelBudget.charBudget : spec.charBudget;
  const maxMessages = Math.min(spec.maxMessages, modelMaxMessages);
  const charBudget = Math.min(spec.charBudget, modelCharBudget);
  const clamped = maxMessages < spec.maxMessages || charBudget < spec.charBudget;
  return {
    ok: true,
    tier,
    maxMessages,
    charBudget,
    requiredContext: spec.requiredContext,
    clamped,
    note: clamped ? '已按当前模型能力上限裁剪档位预算' : spec.note,
  };
}

export type ContextPricing = {
  input_per_1m?: number;
  output_per_1m?: number;
  currency?: string;
};

export type ContextUsage = {
  /** 请求档位（未传时为 'default'） */
  tier: ContextTier | 'default';
  /** 是否因档位被裁剪（客户端必须明示） */
  clamped: boolean;
  /** 是否裁剪了历史 */
  truncated: boolean;
  max_context: number;
  available_tokens: number;
  used_tokens: number;
  used_chars: number;
  remaining_tokens: number;
  char_budget: number;
  max_messages: number;
  history_rounds_kept: number;
  history_messages_kept: number;
  history_messages_available: number;
  /** 估算费用说明；无定价数据时为 null */
  estimated_cost: { currency: string; input: number; output: number; total: number; note: string } | null;
  note: string;
};

function estimateCharsAndTokens(messages: Array<{ role?: string; content: unknown }>): { chars: number; tokens: number } {
  let chars = 0;
  let tokens = 0;
  for (const m of messages) {
    const c = m?.content;
    if (typeof c === 'string') {
      chars += c.length;
      tokens += Math.max(1, Math.ceil(c.length * 1.2));
    } else if (Array.isArray(c)) {
      for (const part of c) {
        if (!part || typeof part !== 'object') continue;
        const p = part as { type?: string; text?: string };
        if (p.type === 'text' && typeof p.text === 'string') {
          chars += p.text.length;
          tokens += Math.max(1, Math.ceil(p.text.length * 1.2));
        } else if (p.type === 'image_url') {
          tokens += 1200;
        }
      }
    }
  }
  return { chars, tokens };
}

export function computeContextUsage(params: {
  tier: ContextTier | 'default';
  maxContext: number;
  charBudget: number;
  maxMessages: number;
  messages: Array<{ role?: string; content: unknown }>;
  historyMessagesKept: number;
  historyMessagesAvailable: number;
  truncated: boolean;
  clamped?: boolean;
  pricing?: ContextPricing | null;
  outputTokensEstimate?: number;
  note?: string;
}): ContextUsage {
  const { chars, tokens } = estimateCharsAndTokens(params.messages);
  const available = Math.max(0, params.maxContext);
  const used = Math.min(tokens, Math.max(available, tokens));
  const historyRounds = Math.floor(params.historyMessagesKept / 2);
  let cost: ContextUsage['estimated_cost'] = null;
  const p = params.pricing;
  if (p && (typeof p.input_per_1m === 'number' || typeof p.output_per_1m === 'number')) {
    const inRate = p.input_per_1m ?? 0;
    const outRate = p.output_per_1m ?? 0;
    const inputCost = (tokens / 1_000_000) * inRate;
    const outputCost = ((params.outputTokensEstimate ?? 0) / 1_000_000) * outRate;
    cost = {
      currency: p.currency ?? 'USD',
      input: Number(inputCost.toFixed(6)),
      output: Number(outputCost.toFixed(6)),
      total: Number((inputCost + outputCost).toFixed(6)),
      note: '按估算 tokens 与已配置单价计算，仅供参考',
    };
  }
  return {
    tier: params.tier,
    clamped: params.clamped === true,
    truncated: params.truncated,
    max_context: params.maxContext,
    available_tokens: available,
    used_tokens: used,
    used_chars: chars,
    remaining_tokens: Math.max(0, available - used),
    char_budget: params.charBudget,
    max_messages: params.maxMessages,
    history_rounds_kept: historyRounds,
    history_messages_kept: params.historyMessagesKept,
    history_messages_available: params.historyMessagesAvailable,
    estimated_cost: cost,
    note: params.note ?? 'tokens 为估算值（中文约 1.2 token/字），仅供参考',
  };
}

/** 对外公开的模式/约束/上下文能力表（GET /api/ai/modes） */
export function describeModeCapabilities(modelMaxContext: number) {
  return {
    modes: [
      { id: 'auto', label: '自动', description: '按任务确定性选择 快速/管家/深度研究' },
      { id: 'quick', label: '快速回答', description: '直答，不启用工具；联网/个人数据仅显式开启' },
      { id: 'direct', label: '纯模型（旧别名）', description: '关闭工具、联网与个人数据注入；约束强制 strict' },
      { id: 'pure', label: '纯模型', description: '同 direct；远端模型仍会收到用户输入' },
      { id: 'agent', label: '管家', description: '按需使用已授权工具与只读查询' },
      { id: 'web', label: '联网（旧别名）', description: '旧 web 模式，强制联网 + 工具' },
      { id: 'research', label: '深度研究', description: '强制联网、展示检索进度与来源，不启用写操作工具' },
    ],
    constraints: CONSTRAINT_POLICY_TABLE,
    context_tiers: CONTEXT_TIER_KEYS.map((k) => {
      const spec = CONTEXT_TIERS[k];
      const r = resolveContextTier(k, modelMaxContext);
      return {
        id: k,
        label: spec.label,
        max_messages: spec.maxMessages,
        char_budget: spec.charBudget,
        required_context: spec.requiredContext,
        supported: r.ok,
        note: r.ok ? r.note : r.message,
      };
    }),
    model_max_context: modelMaxContext,
    llm_input_disclosure: '无论何种模式，用户输入都会发送给远端或本地配置的大模型服务；纯模型/快速模式不注入 LifeOS 系统提示词、个人数据、工具或联网检索。',
    legacy_mode_mapping: { direct: 'pure', pure: 'pure', web: 'web', agent: 'agent', quick: 'quick', research: 'research', auto: 'auto' },
  };
}
