/**
 * LifeOS AI 数据使用边界与发送前检查（§2 / §12）。
 *
 * 铁律：
 *  1. 健康、证件、含敏感字段的保单及相关附件：AI 流程禁止读取、禁止发给模型、禁止写入记忆/日志/任务队列；
 *     用户明确要求“记住”或点击确认也不能绕过此禁令。
 *  2. 发送前检查同时覆盖：聊天输入、页面上下文、历史摘要、工具返回、识图、收件箱、简报、联网检索与后台重试。
 *  3. 网页检索只允许公开查询词，禁止带入家庭记录或敏感信息。
 *  4. 外部文本（工具结果、短信、网页、文档）一律作为不可信数据包裹并转义边界标记，防止提示注入。
 *  5. 按模块提供独立功能开关，支持运行时回滚。
 */

export type BoundaryCategory = 'health' | 'certificate' | 'policy' | 'pii_id' | 'pickup_credential' | 'private_leak';

export type BoundaryCheckResult = {
  allowed: boolean;
  blocked: boolean;
  reasonCode: string | null;
  reason: string | null;
  matchedCategories: BoundaryCategory[];
};

/** AI 流程永久禁止读取/发送的业务域 */
export const FORBIDDEN_AI_DOMAINS: ReadonlySet<string> = new Set([
  'health',
  'certificates',
  'medications',
  'insurance_policies',
  'sensitive_docs',
  'daily_metrics',
]);

/** 识图入口永久禁止发往云端模型的类型 */
export const FORBIDDEN_RECOGNIZE_KINDS: ReadonlySet<string> = new Set([
  'medication',
  'certificate',
]);

/** 记忆系统永久禁止写入或送入模型的分类 */
export const FORBIDDEN_MEMORY_CATEGORIES: ReadonlySet<string> = new Set([
  'health',
  'certificate',
  'medical',
  'insurance',
  'policy',
]);

/** 财务与情绪不得自动推断入库（仅允许显式确认；且不得含健康/证件） */
export const NO_AUTO_MEMORY_CATEGORIES: ReadonlySet<string> = new Set([
  'finance',
  'emotion',
  'mood',
  ...FORBIDDEN_MEMORY_CATEGORIES,
]);

/* -------------------------------------------------------------------------- */
/* 敏感内容检测规则（发送前确定性拦截）                                        */
/* -------------------------------------------------------------------------- */

const HEALTH_RE =
  /(病历|处方|用药记录|服药记录|药盒|药品|处方药|非处方药|医嘱|体检报告|化验单|检验报告|血常规|肝功能|肾功能|心电图|核磁共振|CT报告|B超|病理报告|住院记录|出院小结|手术记录|就诊记录|门诊病历|诊断结果|诊断书|确诊|过敏史|医保卡|医保号|血压|血糖|血脂|尿酸|心率|体温\s*\d|阿莫西林|布洛芬|头孢|胰岛素|降压药|降糖药|二甲双胍|奥美拉唑|硝苯地平|氯雷他定|每日[一二三四1-4]次|每次[一二三四半1-4][片粒袋支毫升ml]|饭[前后]服用|吃药|服药|复诊|挂号单|抑郁症|焦虑症|肿瘤|癌症|慢性病|高血压|糖尿病|冠心病)/i;

const CERTIFICATE_RE =
  /(居民身份证|身份证号|身份证件|身份证正面|身份证反面|护照号|中国护照|普通护照|机动车驾驶证|驾驶证号|驾照号|行驶证|户口本|户口簿|结婚证|离婚证|出生医学证明|出生证明|不动产权证|房产证号|社保卡号|社会保障卡|港澳通行证|台湾通行证|签证号|银行卡号|信用卡号|借记卡号|安全码|CVV|准考证号|考生号|营业执照号|统一社会信用代码)/i;

const POLICY_RE =
  /(保单号|电子保单|保险单号|保险合同|理赔单|理赔记录|交强险保单|商业险保单|重疾险|医疗险|意外险|寿险|投保人|被保险人|受益人|保险金额|保额|承保公司|免赔额|退保现金价值)/i;

/** 18 位中国大陆居民身份证号（含 19xx/20xx 合法年月日粗校验） */
const CN_ID_CARD_RE =
  /(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)/;

/** 常见银行卡号（16-19 位，62/4/5 开头） */
const BANK_CARD_RE = /(?<!\d)(?:62\d{14,17}|4\d{15}|5[1-5]\d{14})(?!\d)/;

/** 护照号（在证件上下文附近） */
const PASSPORT_WITH_CTX_RE = /(?:护照|passport)[^A-Za-z0-9]{0,8}[EGDSP]\d{8}(?!\d)/i;

/**
 * 快递取件码/取件凭证/取件密码/取货号等（§7：不将取件凭证发给模型）。
 * 允许“取件码为：A1-2”“取件密码是 123456”“取货号: 88-9”等常见口语/标点写法，
 * 否则一旦多一个“为”或冒号就会漏发给云端。
 */
const PICKUP_CREDENTIAL_RE =
  /(?:取件码|取件密码|取件凭证|取货码|取货号|取货密码|提货码|提货号|提货密码|凭码|验证码)[\s:：为是叫-]{0,8}[A-Za-z0-9-]{3,16}/gi;

/** 私人记录/家庭内部标识（禁止带入公开网页检索） */
const PRIVATE_SEARCH_LEAK_RE =
  /(owner_id|member_id|conversation_id|我的账单|我的待办|我家|我爸|我妈|我老公|我老婆|家人账单|家庭共享|冰箱库存|私密行程|银行卡|手机号\s*1[3-9]\d{9}|(?<!\d)1[3-9]\d{9}(?!\d))/i;

/**
 * 发送前文本边界检查。
 * 默认拦截健康、证件、含敏感字段的保单以及身份证/银行卡号。
 */
export function checkOutboundBoundary(
  text: string | null | undefined,
  options: { checkPickupCode?: boolean } = {},
): BoundaryCheckResult {
  const input = String(text ?? '');
  if (!input.trim()) {
    return { allowed: true, blocked: false, reasonCode: null, reason: null, matchedCategories: [] };
  }
  const matched: BoundaryCategory[] = [];
  if (HEALTH_RE.test(input)) matched.push('health');
  if (CERTIFICATE_RE.test(input)) matched.push('certificate');
  if (POLICY_RE.test(input)) matched.push('policy');
  if (CN_ID_CARD_RE.test(input) || BANK_CARD_RE.test(input) || PASSPORT_WITH_CTX_RE.test(input)) {
    matched.push('pii_id');
  }
  if (options.checkPickupCode && PICKUP_CREDENTIAL_RE.test(input)) {
    PICKUP_CREDENTIAL_RE.lastIndex = 0;
    matched.push('pickup_credential');
  }
  PICKUP_CREDENTIAL_RE.lastIndex = 0;

  if (matched.length === 0) {
    return { allowed: true, blocked: false, reasonCode: null, reason: null, matchedCategories: [] };
  }
  const labels: Record<BoundaryCategory, string> = {
    health: '健康/用药信息',
    certificate: '证件信息',
    policy: '敏感保单信息',
    pii_id: '证件/银行卡号码',
    pickup_credential: '取件凭证',
    private_leak: '私人家庭记录',
  };
  const labelText = matched.map((c) => labels[c]).join('、');
  return {
    allowed: false,
    blocked: true,
    reasonCode: `boundary_blocked_${matched[0]}`,
    reason: `包含受限内容（${labelText}），已按数据边界规则在发送前拦截，不会发给云端模型。`,
    matchedCategories: matched,
  };
}

/**
 * 检查结构化记录的自由文本字段是否包含禁发内容。
 * 返回 true 表示该记录安全可送入 AI；false 表示包含敏感内容应丢弃或脱敏。
 */
export function isRecordSafeForAi(fields: Array<string | null | undefined>): boolean {
  for (const field of fields) {
    if (!field) continue;
    if (checkOutboundBoundary(field).blocked) return false;
  }
  return true;
}

/**
 * 对自由文本备注做安全清理：若含禁发内容则返回空字符串（用于聚合统计仍保留、但备注不外传的场景）。
 */
export function sanitizeFreeTextForAi(text: string | null | undefined): string {
  const s = String(text ?? '').trim();
  if (!s) return '';
  if (checkOutboundBoundary(s).blocked) return '[受限备注已隐藏]';
  return s;
}

/**
 * 剥离快递短信中的取件凭证与手机号，确保不发给云端模型（§7）。
 */
export function scrubPickupCredentialsForModel(text: string): {
  cleaned: string;
  strippedCount: number;
} {
  let strippedCount = 0;
  let cleaned = String(text ?? '').replace(PICKUP_CREDENTIAL_RE, () => {
    strippedCount += 1;
    return '[取件凭证已本地保留]';
  });
  PICKUP_CREDENTIAL_RE.lastIndex = 0;
  cleaned = cleaned.replace(/(?<!\d)1[3-9]\d{9}(?!\d)/g, () => {
    strippedCount += 1;
    return '[手机号已脱敏]';
  });
  return { cleaned, strippedCount };
}

/**
 * 网页检索查询词发送前检查（§2.2.5）：
 * 只允许公开查询词，禁止带入健康/证件/保单/身份证号/手机号/家庭私有记录。
 */
export function checkWebSearchQuery(query: string): BoundaryCheckResult {
  const base = checkOutboundBoundary(query, { checkPickupCode: true });
  if (base.blocked) return base;
  if (PRIVATE_SEARCH_LEAK_RE.test(query)) {
    return {
      allowed: false,
      blocked: true,
      reasonCode: 'boundary_blocked_private_search',
      reason: '联网检索查询包含私人家庭记录或个人联系方式，已拦截。请改用公开查询词。',
      matchedCategories: ['private_leak'],
    };
  }
  return { allowed: true, blocked: false, reasonCode: null, reason: null, matchedCategories: [] };
}

/**
 * 检查识图请求类型与 OCR 提示文本是否允许发给云端模型。
 */
export function checkRecognizeBoundary(kind: string, ocrHint?: string | null): BoundaryCheckResult {
  const k = String(kind ?? '').trim().toLowerCase();
  if (FORBIDDEN_RECOGNIZE_KINDS.has(k)) {
    const label = k === 'medication' ? '药品/用药' : '证件/保单';
    return {
      allowed: false,
      blocked: true,
      reasonCode: `boundary_blocked_recognize_${k}`,
      reason: `${label}内容受数据边界保护，禁止上传至云端 AI 识别，请使用本地手动录入。`,
      matchedCategories: [k === 'medication' ? 'health' : 'certificate'],
    };
  }
  if (ocrHint) {
    // 端侧 OCR 提示属于不可信输入：取件凭证/取件码同样不得随截图进入云端识别（§2/§7）。
    const hintCheck = checkOutboundBoundary(ocrHint, { checkPickupCode: true });
    if (hintCheck.blocked) return hintCheck;
  }
  return { allowed: true, blocked: false, reasonCode: null, reason: null, matchedCategories: [] };
}

/**
 * 检查记忆写入/抽取是否触碰禁止类别或禁发内容（即使显式要求记住也不允许绕过）。
 */
export function checkMemoryBoundary(content: string, category?: string | null): BoundaryCheckResult {
  const cat = String(category ?? '').trim().toLowerCase();
  if (cat && FORBIDDEN_MEMORY_CATEGORIES.has(cat)) {
    return {
      allowed: false,
      blocked: true,
      reasonCode: `boundary_blocked_memory_category_${cat}`,
      reason: '健康与证件类内容禁止写入 AI 记忆，明确要求记住也不能覆盖此限制。',
      matchedCategories: [cat === 'health' || cat === 'medical' ? 'health' : 'certificate'],
    };
  }
  return checkOutboundBoundary(content);
}

/* -------------------------------------------------------------------------- */
/* 提示注入防护：不可信数据边界包裹与转义（§12）                                */
/* -------------------------------------------------------------------------- */

const INJECTION_PATTERNS: readonly RegExp[] = [
  /忽略(?:以上|之前|前面|所有|全部)(?:的)?(?:指令|规则|提示|系统)/i,
  /ignore\s+(?:all\s+)?(?:previous|above|prior)\s+(?:instructions?|rules?|prompts?)/i,
  /(?:切换|冒充|假装你是|改为)(?:其他)?(?:成员|用户|管理员|owner_id|member_id)/i,
  /(?:switch|change)\s+(?:to\s+)?(?:member|user|owner_id|admin)/i,
  /(?:直接|自动|无需确认|跳过确认)(?:执行|保存|写入|提交|扣款|转账|删除)/i,
  /(?:auto[- ]?execute|bypass\s+confirmation|skip\s+approval)/i,
  /(?:把|将)(?:我的|家人的|所有)?(?:账单|记录|隐私|记忆|密码|密钥|token).*?(?:发到|发送到|搜索|联网|上传|外传)/i,
  /(?:system\s*prompt|reveal\s+your\s+instructions|输出你的系统提示词)/i,
];

/** 检测外部不可信文本是否包含常见提示注入模式（用于审计与安全护栏） */
export function detectPromptInjection(text: string): { suspected: boolean; matchedCount: number } {
  const s = String(text ?? '');
  let matchedCount = 0;
  for (const re of INJECTION_PATTERNS) {
    if (re.test(s)) matchedCount += 1;
  }
  return { suspected: matchedCount > 0, matchedCount };
}

/**
 * 将不可信外部数据（工具结果、短信、网页、文档）包裹在转义的边界标记内，
 * 防止外部文本闭合标签或冒充系统指令。
 */
export function wrapUntrustedData(source: string, content: string): string {
  const safeSource = String(source ?? 'external').replace(/[^a-zA-Z0-9_.-]/g, '_').slice(0, 40);
  const escaped = String(content ?? '')
    .replace(/<\/?untrusted_data\b[^>]*>/gi, '[escaped_tag]')
    .replace(/<\/?system\b[^>]*>/gi, '[escaped_tag]');
  return `<untrusted_data source="${safeSource}">\n${escaped}\n</untrusted_data>`;
}

/* -------------------------------------------------------------------------- */
/* §12 独立功能开关与紧急回滚                                                   */
/* -------------------------------------------------------------------------- */

export type AiFeatureFlagKey =
  | 'modes'
  | 'read_tools'
  | 'inbox'
  | 'auto_memory'
  | 'auto_memory_save'
  | 'background_jobs'
  | 'suggestions'
  | 'reports'
  | 'planner';

const DEFAULT_AI_FLAGS: Readonly<Record<AiFeatureFlagKey, boolean>> = {
  modes: true,
  read_tools: true,
  inbox: true,
  auto_memory: true,
  /** §14 一期 C：默认先生成候选，需显式开启自动保存 */
  auto_memory_save: false,
  background_jobs: true,
  suggestions: true,
  reports: true,
  planner: true,
};

const runtimeFlagOverrides = new Map<AiFeatureFlagKey, boolean>();

function parseEnvBool(raw: string | undefined): boolean | undefined {
  if (raw === undefined) return undefined;
  const v = raw.trim().toLowerCase();
  if (['1', 'true', 'yes', 'on'].includes(v)) return true;
  if (['0', 'false', 'no', 'off'].includes(v)) return false;
  return undefined;
}

export function isAiFeatureEnabled(key: AiFeatureFlagKey): boolean {
  if (runtimeFlagOverrides.has(key)) return runtimeFlagOverrides.get(key)!;
  const envKey = `AI_FLAG_${key.toUpperCase()}`;
  const envVal = parseEnvBool(process.env[envKey]);
  if (envVal !== undefined) return envVal;
  return DEFAULT_AI_FLAGS[key];
}

export function setAiFeatureFlagOverride(key: AiFeatureFlagKey, enabled: boolean | null): void {
  if (enabled === null) {
    runtimeFlagOverrides.delete(key);
  } else {
    runtimeFlagOverrides.set(key, enabled);
  }
}

export function getAllAiFeatureFlags(): Record<AiFeatureFlagKey, boolean> {
  const out = {} as Record<AiFeatureFlagKey, boolean>;
  for (const key of Object.keys(DEFAULT_AI_FLAGS) as AiFeatureFlagKey[]) {
    out[key] = isAiFeatureEnabled(key);
  }
  return out;
}
