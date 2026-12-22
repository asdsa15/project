/**
 * §10.3.5 工具/能力注册表元数据：把已有能力（语音输入、播报、文档/截图识别、跨模块检索、联网研究）
 * 与尚缺能力（定时助手）显式登记，便于客户端/管理端展示与后续补齐。
 */
export type AiCapabilityEntry = {
  id: string;
  name: string;
  surface: 'client' | 'server' | 'both';
  status: 'available' | 'client_only' | 'gap';
  endpoints: string[];
  action_types?: string[];
  read_tools?: string[];
  note: string;
};

export const AI_CAPABILITY_REGISTRY: AiCapabilityEntry[] = [
  {
    id: 'voice_input',
    name: '语音输入',
    surface: 'client',
    status: 'client_only',
    endpoints: [],
    action_types: [],
    note: '客户端语音转文字后作为普通 message 走 /api/ai/chat；服务端不保存原始音频，也不新增权限',
  },
  {
    id: 'tts_playback',
    name: '语音播报',
    surface: 'client',
    status: 'client_only',
    endpoints: [],
    note: '客户端本地播报回答正文；服务端不承担 TTS 费用与音频存储',
  },
  {
    id: 'doc_ocr',
    name: '文档/截图识别',
    surface: 'server',
    status: 'available',
    endpoints: ['POST /api/recognize-image', 'POST /api/ai/extract', 'POST /api/import/authorized'],
    note: '已有图片识别（/api/recognize-image）、文本/PDF/网页提取（/api/ai/extract）与授权导入（/api/import/authorized，预览后确认）',
  },
  {
    id: 'cross_module_search',
    name: '跨模块检索',
    surface: 'server',
    status: 'available',
    endpoints: ['GET /api/search', 'GET /api/search/web'],
    read_tools: ['search_life_records'],
    note: '本地 FTS 全局搜索 + 联网来源卡（SearXNG/回退引擎，来源卡带核实与交叉验证字段）',
  },
  {
    id: 'web_research',
    name: '深度研究 / 联网',
    surface: 'server',
    status: 'available',
    endpoints: ['POST /api/ai/chat'],
    note: 'mode=research/web；SearXNG 优先，可停用并按来源注册表跳过，失败降级不阻塞',
  },
  {
    id: 'compound_actions',
    name: '复合任务动作预览',
    surface: 'server',
    status: 'available',
    endpoints: ['POST /api/actions/commit', 'POST /api/actions/batch/:batchId/retry', 'POST /api/actions/batch/:batchId/undo'],
    action_types: ['transaction', 'todo', 'wishlist', 'shopping', 'pantry', 'recipe', 'handoff', 'homework', 'shift_exception', 'reimbursement', 'memory'],
    note: '批量提交返回 batch_id/status，支持批内去重、部分失败重试与批量撤销；均为逐项确认后落库（propose-only）',
  },
  {
    id: 'scheduled_assistant',
    name: '定时助手',
    surface: 'server',
    status: 'gap',
    endpoints: [],
    action_types: [],
    note: '缺口：现有仓库没有独立定时助手/计划任务执行表（仅有简报 cron 与纪念日提醒读取接口），暂不生成定时助手动作提案，避免伪造能力',
  },
];

export function describeAiCapabilities() {
  return {
    capabilities: AI_CAPABILITY_REGISTRY,
    gaps: AI_CAPABILITY_REGISTRY.filter((c) => c.status === 'gap').map((c) => ({ id: c.id, name: c.name, note: c.note })),
  };
}
