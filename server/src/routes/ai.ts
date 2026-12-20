/**
 * AI 助手对话框路由（LifeOS v3 第 4 节：一期·通用对话）。
 *
 * - GET    /api/ai/conversations                列出本人历史会话 + 今日 token 配额用量
 * - GET    /api/ai/conversations/:conversationId 获取某会话全部历史消息（仅 owner_id = 本人）
 * - DELETE /api/ai/conversations/:conversationId 软删除本人会话
 * - POST   /api/ai/chat                         SSE 流式（或非流式）对话，记录 token 用量并按 feature 配额限流
 * - POST   /api/ai/plan                         AI 规划（meal/budget/week 三场景），与 chat 共用 SSE 管线
 *
 * 1.4.7：LLM 凭据按成员解析（resolveLlmConfig：个人 Key 优先、服务端 Key 兜底）；配额锁/限额按 feature 区分。
 */
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify';
import { randomUUID } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { z } from 'zod';
import { env } from '../config.js';
import { getDb, nowIso } from '../db/index.js';
import {
  chatCompletion,
  chatCompletionStream,
  type ChatMessage,
  type LlmCredentials,
} from '../lib/llm.js';
import { HttpError } from '../lib/sync.js';
import { webSearch } from '../lib/web-search.js';
import {
  runAssistantTurn,
  type AiAction,
  type AssistantTurnDeps,
  type AssistantTurnInput,
} from '../lib/citations.js';
import { buildLifeContext, type LifeDomainInfo } from '../lib/ai-data.js';
import { resolveContextMode, type ContextMode } from '../lib/ai-context.js';
import { withQuota, getWindowTokensUsed, getQuotaSummary } from '../lib/quota.js';
import { resolveLlmConfig } from '../lib/ai-credentials.js';
import {
  PLAN_ALLOWED_ACTIONS,
  PLAN_INSTRUCTIONS,
  PLAN_SCENES,
  PLAN_SCENE_HINT,
  resolvePlanScene,
  type PlanScene,
} from '../lib/ai-plan.js';

// 导出纯函数，方便测试与其他模块直接引用
export { buildSearchQuery, getBeijingDateInfo, resolveContextMode } from '../lib/ai-context.js';
export type { ContextMode, ResolvedContextMode } from '../lib/ai-context.js';

/* -------------------------------------------------------------------------- */
/* Context Gateway 接入辅助（历史裁剪 / 图片读取 / 新列解析）                    */
/* -------------------------------------------------------------------------- */

/** 历史动态裁剪：最多 16 条，从最新往回累计不超过 5000 字符，至少保留最近一轮。 */
export const HISTORY_MAX_MESSAGES = 16;
export const HISTORY_CHAR_BUDGET = 5000;

/**
 * 按字符预算裁剪历史。入参 newestFirst 为「最新在前」的消息数组（最多 16 条），
 * 返回按时间正序（旧 → 新）的保留结果：
 *   - 从最新往回累计 content.length，超过 charBudget 即截断更早的消息；
 *   - 无论预算多小，都至少保留最近一条 user 及其之后的消息（= 最近 1 轮）。
 */
export function trimHistoryByBudget<T extends { role: string; content: string }>(
  newestFirst: T[],
  charBudget: number = HISTORY_CHAR_BUDGET,
): T[] {
  if (newestFirst.length === 0) return [];
  const newestUserIdx = newestFirst.findIndex((r) => r.role === 'user');
  const minKeep = newestUserIdx >= 0 ? newestUserIdx + 1 : 1;
  let used = 0;
  let count = 0;
  for (let i = 0; i < newestFirst.length; i += 1) {
    const len = String(newestFirst[i]?.content ?? '').length;
    if (i >= minKeep && used + len > charBudget) break;
    used += len;
    count = i + 1;
  }
  return newestFirst.slice(0, count).reverse();
}

/** 图片上限：与 App 上传限制一致（2MB/张，最多 3 张）。 */
export const MAX_CHAT_IMAGE_BYTES = 2 * 1024 * 1024;
export const MAX_CHAT_IMAGES = 3;
const CHAT_IMAGE_REF_RE = /^\/api\/uploads\/[a-f0-9-]+\.(jpg|jpeg|png|webp)$/i;

const EXT_TO_IMAGE_MIME: Record<string, string> = {
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  webp: 'image/webp',
};

/**
 * 把客户端传来的 `/api/uploads/<uuid>.<ext>` 引用读成 data URL。
 * - 只取 basename，杜绝目录穿越；
 * - 文件不存在 / 为空 / 超过 2MB / 扩展名不支持 → HttpError(400, 'invalid_image', ...)；
 * - 仅在本次请求内存中使用，绝不落库 base64。
 */
export function loadUploadedImages(imageRefs: string[]): string[] {
  if (!imageRefs || imageRefs.length === 0) return [];
  const uploadsDir = join(dirname(resolve(env.DB_PATH)), 'uploads');
  const out: string[] = [];
  for (const ref of imageRefs) {
    const filename = basename(String(ref ?? ''));
    const dot = filename.lastIndexOf('.');
    const ext = dot >= 0 ? filename.slice(dot + 1).toLowerCase() : '';
    const mime = EXT_TO_IMAGE_MIME[ext];
    let buffer: Buffer | null = null;
    if (mime && CHAT_IMAGE_REF_RE.test(`/api/uploads/${filename}`)) {
      try {
        const filePath = join(uploadsDir, filename);
        if (existsSync(filePath)) {
          const st = statSync(filePath);
          if (st.isFile() && st.size > 0 && st.size <= MAX_CHAT_IMAGE_BYTES) {
            buffer = readFileSync(filePath);
          }
        }
      } catch {
        buffer = null;
      }
    }
    if (!buffer || !mime) {
      throw new HttpError(400, 'invalid_image', '图片不存在或已过期，请重新上传');
    }
    out.push(`data:${mime};base64,${buffer.toString('base64')}`);
  }
  return out;
}

function parseStringArrayJson(raw: unknown): string[] {
  if (typeof raw !== 'string' || raw.length === 0) return [];
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((v): v is string => typeof v === 'string' && v.length > 0);
  } catch {
    return [];
  }
}

function parseDataDomainsJson(raw: unknown): LifeDomainInfo[] {
  if (typeof raw !== 'string' || raw.length === 0) return [];
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return [];
    const out: LifeDomainInfo[] = [];
    for (const item of parsed) {
      if (!item || typeof item !== 'object') continue;
      const o = item as Record<string, unknown>;
      if (typeof o.key !== 'string') continue;
      const info: LifeDomainInfo = {
        key: o.key as LifeDomainInfo['key'],
        label: typeof o.label === 'string' ? o.label : o.key,
        items: typeof o.items === 'number' && Number.isFinite(o.items) ? o.items : 0,
        chars: typeof o.chars === 'number' && Number.isFinite(o.chars) ? o.chars : 0,
      };
      if (o.truncated === true) info.truncated = true;
      out.push(info);
    }
    return out;
  } catch {
    return [];
  }
}

/** done.actions / 非流式 actions 的元素：在归一后的 AiAction 上附带独立落库的提案 id */
export type PersistedAiAction = AiAction & { proposal_id?: string };

/**
 * 把本轮通过服务端校验的 AI 操作提案独立落库到 ai_actions（status='proposed'）。
 * - payload_json 存归一后的 payload（金额已按分 round、日期已按请求时区换算）；
 * - original_text 存本次用户原句，user_tz 存请求时区，generated_at 为服务端生成时刻；
 * - 表不存在（旧库尚未迁移）或单行写入失败时容错退回「不附 proposal_id」，不影响回答与正文内嵌块；
 * - 返回新数组，供 done.actions / 非流式 actions 原样下发。
 */
export function persistActionProposals(
  db: ReturnType<typeof getDb>,
  params: {
    memberId: string;
    conversationId: string;
    messageId: string;
    originalText: string;
    userTz: string;
    actions: AiAction[];
  },
): PersistedAiAction[] {
  if (params.actions.length === 0) return [];
  try {
    const hasTable = !!db
      .prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='ai_actions'")
      .get();
    if (!hasTable) return params.actions.map((a) => ({ ...a }));
    // 兼容两种历史建表：db/index.ts 迁移版带 updated_at，schema.sql 版没有该列
    const hasUpdatedAt = (
      db.prepare('PRAGMA table_info(ai_actions)').all() as Array<{ name?: string }>
    ).some((c) => c.name === 'updated_at');
    const insert = db.prepare(
      hasUpdatedAt
        ? `INSERT INTO ai_actions
             (id, member_id, conversation_id, message_id, type, payload_json, original_text, user_tz, generated_at, modified_json, status, created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 'proposed', ?, ?)`
        : `INSERT INTO ai_actions
             (id, member_id, conversation_id, message_id, type, payload_json, original_text, user_tz, generated_at, modified_json, status, created_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 'proposed', ?)`,
    );
    const out: PersistedAiAction[] = [];
    for (const a of params.actions) {
      const proposalId = randomUUID();
      const ts = nowIso();
      try {
        const args: string[] = [
          proposalId,
          params.memberId,
          params.conversationId,
          params.messageId,
          a.type,
          JSON.stringify(a.payload),
          params.originalText,
          params.userTz,
          ts,
          ts,
        ];
        if (hasUpdatedAt) args.push(ts);
        insert.run(...args);
        out.push({ ...a, proposal_id: proposalId });
      } catch {
        out.push({ ...a });
      }
    }
    return out;
  } catch {
    return params.actions.map((a) => ({ ...a }));
  }
}

function estimateTokens(text: string): number {
  // 保守估算：中文约 1 字 ≈ 1.5 token，英文约 4 字符 ≈ 1 token
  return Math.max(1, Math.ceil(text.length * 1.2));
}

/** 每张图片按固定值估算 prompt tokens（不把 base64 字符数计入字符估算）。 */
export const IMAGE_TOKEN_ESTIMATE = 1200;

/**
 * 取 content 里的文本部分：字符串原样返回；多模态数组只拼接 type==='text' 的文本，
 * 绝不 JSON.stringify 整个数组（那会把 base64 图片按字符数放大成几十万 token）。
 */
function messageText(content: ChatMessage['content']): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .map((part) => (part && part.type === 'text' && typeof part.text === 'string' ? part.text : ''))
    .filter((s) => s.length > 0)
    .join('\n');
}

/**
 * 估算发给模型的全部 messages（system 提示 + 历史 + 搜索资料 + 个人上下文 + 本轮用户消息）的 prompt tokens。
 * - content 为字符串：按 estimateTokens；
 * - content 为多模态数组：每个 text 片段按 estimateTokens 累加，每个 image_url 固定 IMAGE_TOKEN_ESTIMATE。
 */
export function estimatePromptTokens(messages: ChatMessage[]): number {
  return messages.reduce((sum, m) => {
    const content = m.content;
    if (typeof content === 'string') return sum + estimateTokens(content);
    if (!Array.isArray(content)) return sum;
    let tokens = 0;
    for (const part of content) {
      if (!part || typeof part !== 'object') continue;
      if (part.type === 'text' && typeof part.text === 'string') tokens += estimateTokens(part.text);
      else if (part.type === 'image_url') tokens += IMAGE_TOKEN_ESTIMATE;
    }
    return sum + tokens;
  }, 0);
}

type TokenUsage = { promptTokens: number; completionTokens: number; totalTokens: number };

/**
 * 汇总 token 用量：上游返回的 usage 优先；缺失时按「发给模型的全部 messages + 完整输出」回退估算，
 * 修正旧版只估算「最新一条用户消息 + 回复」导致严重低估配额消耗的问题。
 */
function resolveTokenUsage(
  reported: { total: number | null; prompt: number | null; completion: number | null },
  requestMessages: ChatMessage[],
  completionText: string,
): TokenUsage {
  const promptTokens = reported.prompt ?? estimatePromptTokens(requestMessages);
  const completionTokens = reported.completion ?? estimateTokens(completionText);
  const totalTokens = reported.total ?? promptTokens + completionTokens;
  return { promptTokens, completionTokens, totalTokens };
}

function positiveOrNull(n: number | null | undefined): number | null {
  return typeof n === 'number' && Number.isFinite(n) && n > 0 ? n : null;
}

/**
 * 读取某会话对指定成员可见的全部消息，并为每条助手消息附带 AI 提案的服务端回执
 * （action_receipts: [{ proposal_id, type, status, result_id }]，来源 ai_actions，严格按 owner_id + member_id 隔离）。
 * 用途：跨设备/清缓存后客户端据此显示「已处理 / 已撤销」并阻止重复提交。旧库没有 ai_actions 表时不附该字段。
 */
export function loadConversationMessages(
  db: ReturnType<typeof getDb>,
  ownerId: string,
  conversationId: string,
): Array<Record<string, unknown>> {
  // images_json / data_domains_json 是 1.4.4 新增列：旧库（尚未 ALTER）回退到旧列查询，
  // 行内仍附 images: [] / data_domains: []，保持响应形状稳定。
  let rows: Array<Record<string, unknown>>;
  try {
    rows = db
      .prepare(
        `SELECT id, conversation_id, role, content, tokens_used, created_at, images_json, data_domains_json
           FROM ai_messages
          WHERE owner_id = ? AND conversation_id = ? AND deleted_at IS NULL
       ORDER BY created_at ASC, rowid ASC`,
      )
      .all(ownerId, conversationId) as Array<Record<string, unknown>>;
  } catch {
    rows = db
      .prepare(
        `SELECT id, conversation_id, role, content, tokens_used, created_at
           FROM ai_messages
          WHERE owner_id = ? AND conversation_id = ? AND deleted_at IS NULL
       ORDER BY created_at ASC, rowid ASC`,
      )
      .all(ownerId, conversationId) as Array<Record<string, unknown>>;
  }
  for (const r of rows) {
    if (r.role === 'user') r.images = parseStringArrayJson(r.images_json);
    else if (r.role === 'assistant') r.data_domains = parseDataDomainsJson(r.data_domains_json);
    delete r.images_json;
    delete r.data_domains_json;
  }
  try {
    type ReceiptRow = { id: string; message_id: string; type: string; status: string; result_id: string | null };
    const ids = rows
      .filter((r) => r.role === 'assistant' && typeof r.id === 'string')
      .map((r) => String(r.id));
    const byMsg = new Map<string, Array<{ proposal_id: string; type: string; status: string; result_id: string | null }>>();
    for (let i = 0; i < ids.length; i += 200) {
      const chunk = ids.slice(i, i + 200);
      const placeholders = chunk.map(() => '?').join(',');
      const list = db
        .prepare(
          `SELECT id, message_id, type, status, result_id FROM ai_actions
            WHERE member_id = ? AND message_id IN (${placeholders})
         ORDER BY created_at ASC, rowid ASC`,
        )
        .all(ownerId, ...chunk) as ReceiptRow[];
      for (const item of list) {
        const arr = byMsg.get(item.message_id) ?? [];
        arr.push({ proposal_id: item.id, type: item.type, status: item.status, result_id: item.result_id });
        byMsg.set(item.message_id, arr);
      }
    }
    for (const r of rows) {
      if (r.role === 'assistant') r.action_receipts = byMsg.get(String(r.id)) ?? [];
    }
  } catch {
    // 表不存在或旧数据异常：保持原响应形状
  }
  return rows;
}

/* -------------------------------------------------------------------------- */
/* chat / plan 共用的一轮回答管线（非流式 JSON + SSE 流式）                      */
/* -------------------------------------------------------------------------- */

/** 大模型未配置时的统一引导（chat / plan 共用） */
const LLM_NOT_CONFIGURED_MESSAGE =
  '尚未配置大模型：请到「AI 助手 → 设置」填写个人 API Key，或由管理员配置服务端 Key';

/** 上游鉴权失败（401 / invalid api key / unauthorized）时的中文引导 */
const LLM_AUTH_ERROR_MESSAGE =
  'AI 回复失败：大模型 API Key 无效或无权限，请到「AI 助手设置」检查 Key 与模型';
const LLM_AUTH_ERROR_RE = /401|invalid\s*api\s*key|unauthorized/i;

/** 把上游错误转成 SSE error / 日志用文案：鉴权类错误给出配置引导，其余维持「AI 回复失败：…」。 */
function llmErrorEventMessage(err: unknown): string {
  const msg = err instanceof Error ? err.message : String(err);
  if (LLM_AUTH_ERROR_RE.test(msg)) return LLM_AUTH_ERROR_MESSAGE;
  return `AI 回复失败：${msg}`;
}

type AssistantFlowParams = {
  req: FastifyRequest;
  reply: FastifyReply;
  db: ReturnType<typeof getDb>;
  /** chat | plan：plan 在 meta/done/非流式响应末尾额外附带 feature:'plan' 与 scene */
  feature: 'chat' | 'plan';
  conversationId: string;
  userMessageId: string;
  /** 用户原话（chat 为规范化后的 effectiveMessage；plan 为 goal），用于 ai_actions.original_text */
  userMessage: string;
  userTz: string;
  nowMs: number;
  windowUsedBefore: number;
  dataDomains: LifeDomainInfo[];
  /** 写入 meta.context_mode 的上下文模式（chat 为 resolveContextMode 的结果；plan 为 'fresh'） */
  metaContextMode: string;
  /** 传给 runAssistantTurn 的输入（nowMs / stream 由本函数补齐） */
  turnInput: Omit<AssistantTurnInput, 'nowMs' | 'stream'>;
  /** 本轮请求使用的 LLM 凭据（resolveLlmConfig 的结果） */
  credentials: LlmCredentials;
  /** 仅 plan：解析后的场景 */
  planScene?: PlanScene;
  /** true = SSE 流式；false = 返回非流式 JSON */
  stream: boolean;
  /** 落库助手消息（由路由提供，负责写 feature / data_domains_json 列） */
  saveAssistantMessage: (content: string, tokensUsed: number) => { id: string; ts: string };
};

/**
 * 执行一轮 AI 回答：
 *  - 非流式：返回与旧 /api/ai/chat 完全同结构的 JSON（plan 末尾多 feature/scene）；
 *  - 流式：SSE 事件顺序与字段和旧 chat 完全一致：meta → status/delta/replace… → done / error。
 * 上游调用统一走 deps 转发（temperature/maxTokens/timeoutMs/signal/tools/toolChoice + credentials）。
 */
async function runAssistantFlow(p: AssistantFlowParams): Promise<Record<string, unknown> | undefined> {
  const {
    req,
    reply,
    db,
    feature,
    conversationId,
    userMessageId,
    userMessage,
    userTz,
    nowMs,
    windowUsedBefore,
    dataDomains,
    credentials,
    planScene,
    saveAssistantMessage,
  } = p;
  const featureExtras: Record<string, unknown> =
    feature === 'plan' ? { feature: 'plan', scene: planScene } : {};

  // 转发 B 传入的调用参数（temperature/maxTokens/timeoutMs/signal/tools/toolChoice），并附上本轮成员的 LLM 凭据
  const deps: AssistantTurnDeps = {
    search: webSearch,
    complete: (messages: ChatMessage[], opts: Parameters<AssistantTurnDeps['complete']>[1]) =>
      chatCompletion(messages, { ...opts, credentials }),
    stream: (messages: ChatMessage[], opts: Parameters<AssistantTurnDeps['stream']>[1]) =>
      chatCompletionStream(messages, { ...opts, credentials }),
  };

  // 非流式模式（用于弱网兜底或自动化测试）
  if (!p.stream) {
    const turn = await runAssistantTurn({ ...p.turnInput, nowMs, stream: false }, deps);
    const usage = resolveTokenUsage(
      turn.usage ?? { total: null, prompt: null, completion: null },
      turn.messages,
      turn.content,
    );
    const saved = saveAssistantMessage(turn.content, usage.totalTokens);
    // 通过服务端校验（金额/日期/知识问句/场景动作白名单）的提案独立落库为 proposed；actions 附带 proposal_id
    const actions = persistActionProposals(db, {
      memberId: req.member.id,
      conversationId,
      messageId: saved.id,
      originalText: userMessage,
      userTz,
      actions: turn.actions,
    });
    const windowUsed = windowUsedBefore + usage.totalTokens;
    return {
      conversation_id: conversationId,
      message_id: saved.id,
      content: turn.content,
      sources: turn.sources,
      actions,
      no_evidence: turn.noEvidence,
      // Context Gateway 命中的生活数据域（未开启个人数据 / 未命中 / 空库未命中时为 []）
      data_domains: dataDomains,
      tokens_used: usage.totalTokens,
      prompt_tokens: usage.promptTokens,
      completion_tokens: usage.completionTokens,
      context_mode: turn.contextMode,
      window_hours: env.AI_WINDOW_HOURS,
      window_used: windowUsed,
      window_limit: env.AI_WINDOW_TOKEN_LIMIT,
      daily_used: windowUsed,
      daily_limit: env.AI_WINDOW_TOKEN_LIMIT,
      ...featureExtras,
    };
  }

  // SSE 流式响应
  reply.hijack();

  // 客户端断开即中止上游：监听请求 aborted / 响应 close / 响应 error。
  // hijack 之后必须区分「我们正常 end 后的 close」与「响应尚未完成时的 close」——后者才是中途断开。
  const abortController = new AbortController();
  let clientAborted = false;
  let responseFinished = false;
  const onClientDisconnect = () => {
    if (responseFinished || reply.raw.writableFinished) return;
    if (clientAborted) return;
    clientAborted = true;
    abortController.abort(new Error('client disconnected'));
    req.log.info(`[ai] 客户端中途断开，中止上游生成 conv=${conversationId}`);
  };
  const onResponseError = () => onClientDisconnect();
  req.raw.on('aborted', onClientDisconnect);
  reply.raw.on('close', onClientDisconnect);
  reply.raw.on('error', onResponseError);
  if (req.raw.aborted || reply.raw.destroyed || req.raw.socket?.destroyed) onClientDisconnect();

  reply.raw.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-cache, no-transform',
    Connection: 'keep-alive',
    'X-Accel-Buffering': 'no',
  });

  const writeEvent = (payload: Record<string, unknown>) => {
    if (clientAborted || reply.raw.writableEnded || reply.raw.destroyed) return;
    try {
      reply.raw.write(`data: ${JSON.stringify(payload)}\n\n`);
    } catch {
      // 连接已断开：由 close / aborted 事件负责中止上游，这里不再抛出
    }
  };

  // meta 同时带配额双字段（旧 daily_used/daily_limit + 新 window_*），并附带最终 context_mode 与 data_domains 便于排查
  writeEvent({
    type: 'meta',
    conversation_id: conversationId,
    user_message_id: userMessageId,
    context_mode: p.metaContextMode,
    data_domains: dataDomains,
    window_hours: env.AI_WINDOW_HOURS,
    window_used: windowUsedBefore,
    window_limit: env.AI_WINDOW_TOKEN_LIMIT,
    daily_used: windowUsedBefore,
    daily_limit: env.AI_WINDOW_TOKEN_LIMIT,
    ...featureExtras,
  });

  let fullContent = '';
  let turn: Awaited<ReturnType<typeof runAssistantTurn>> | null = null;
  let streamError: unknown = null;

  try {
    turn = await runAssistantTurn(
      { ...p.turnInput, nowMs, stream: true },
      {
        ...deps,
        signal: abortController.signal,
        onStatus: (message) => writeEvent({ type: 'status', message }),
        onDelta: (delta) => {
          fullContent += delta;
          writeEvent({ type: 'delta', content: delta });
        },
        // 归一化/剥离 action 后，用 replace 事件让客户端覆盖已流式显示的草稿文本
        onReplace: (content) => {
          fullContent = content;
          writeEvent({ type: 'replace', content });
        },
      },
    );
  } catch (err) {
    streamError = err;
  }

  try {
    const resultText = (turn?.content ?? '').trim();
    const partialText = resultText || fullContent.trim();
    const wasAborted = clientAborted || abortController.signal.aborted;
    const reported = {
      total: turn?.usage?.total ?? null,
      prompt: turn?.usage?.prompt ?? null,
      completion: turn?.usage?.completion ?? null,
    };
    // 任何正常路径都会调用上游大模型（搜索无结果/失败也不短路），因此统一计费
    const usedModel = !!turn;

    if (wasAborted) {
      // 客户端已断开：有非空 partial 仍按现有逻辑落库计费；空内容不写脏消息
      if (partialText) {
        const usage = usedModel
          ? resolveTokenUsage(reported, turn?.messages ?? [], partialText)
          : { promptTokens: 0, completionTokens: 0, totalTokens: 0 };
        const saved = saveAssistantMessage(partialText, usage.totalTokens);
        req.log.info(
          `[ai] 客户端断开，已保存部分回复 conv=${conversationId} msg=${saved.id} tokens=${usage.totalTokens} (prompt=${usage.promptTokens} completion=${usage.completionTokens})`,
        );
      } else {
        req.log.info(`[ai] 客户端断开且尚无输出，不落库助手消息 conv=${conversationId}`);
      }
    } else if (streamError) {
      req.log.error(streamError, '[ai] 流式对话失败');
      writeEvent({ type: 'error', message: llmErrorEventMessage(streamError) });
    } else if (!turn) {
      writeEvent({ type: 'error', message: 'AI 回复失败：空结果' });
    } else {
      const finalText = resultText || '（模型未返回内容，请重试）';
      // usage 优先；缺失时按发给模型的全部 messages + 完整输出回退估算
      const usage = usedModel
        ? resolveTokenUsage(reported, turn.messages, finalText)
        : { promptTokens: 0, completionTokens: 0, totalTokens: 0 };
      const saved = saveAssistantMessage(finalText, usage.totalTokens);
      // 提案独立落库（proposed）；与助手消息同一事务语义：先存消息再挂提案行，写入失败也不影响回答
      const actions = persistActionProposals(db, {
        memberId: req.member.id,
        conversationId,
        messageId: saved.id,
        originalText: userMessage,
        userTz,
        actions: turn.actions,
      });
      const windowUsed = windowUsedBefore + usage.totalTokens;
      req.log.info(
        `[ai] member=${req.member.name} conv=${conversationId} tokens=${usage.totalTokens} (prompt=${usage.promptTokens} completion=${usage.completionTokens}) window=${windowUsed}/${env.AI_WINDOW_TOKEN_LIMIT}`,
      );

      writeEvent({
        type: 'done',
        conversation_id: conversationId,
        message_id: saved.id,
        content: finalText,
        // 证据链：编号来源随 done 返回（未联网/搜索失败/未检索到时为空数组；no_evidence 仅表示未取得实时来源）
        sources: turn.sources,
        // 已通过服务端金额/日期/知识问句/场景白名单校验的操作提案（正文内嵌块保持兼容）
        actions,
        no_evidence: turn.noEvidence,
        // Context Gateway 命中的生活数据域（与 meta 中同一份）
        data_domains: dataDomains,
        tokens_used: usage.totalTokens,
        prompt_tokens: usage.promptTokens,
        completion_tokens: usage.completionTokens,
        context_mode: turn.contextMode,
        window_hours: env.AI_WINDOW_HOURS,
        window_used: windowUsed,
        window_limit: env.AI_WINDOW_TOKEN_LIMIT,
        daily_used: windowUsed,
        daily_limit: env.AI_WINDOW_TOKEN_LIMIT,
        ...featureExtras,
      });
    }
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    req.log.error(err, '[ai] 流式对话收尾失败');
    writeEvent({ type: 'error', message: `AI 回复失败：${msg}` });
  } finally {
    req.raw.off('aborted', onClientDisconnect);
    reply.raw.off('close', onClientDisconnect);
    reply.raw.off('error', onResponseError);
    responseFinished = true;
    if (!reply.raw.writableEnded) {
      try {
        reply.raw.end();
      } catch {
        // 连接已关闭，忽略
      }
    }
  }
  return undefined;
}

/** 读取当前成员设置里的天气城市作为地区上下文（旧库缺表/缺列或读取失败时忽略）。 */
function loadMemberRegion(db: ReturnType<typeof getDb>, ownerId: string): string | undefined {
  try {
    const row = db
      .prepare(`SELECT weather_city FROM member_settings WHERE owner_id = ? AND deleted_at IS NULL`)
      .get(ownerId) as { weather_city: string | null } | undefined;
    const weatherCity = typeof row?.weather_city === 'string' ? row.weather_city.trim() : '';
    if (weatherCity) return weatherCity;
  } catch {
    // 旧库缺表/缺列：忽略地区
  }
  return undefined;
}

export function registerAiRoutes(app: FastifyInstance): void {
  // 获取本人历史会话列表 + 今日配额状态
  app.get('/api/ai/conversations', async (req) => {
    const db = getDb();
    const rows = db
      .prepare(
        `SELECT conversation_id,
                COUNT(*) AS message_count,
                MAX(created_at) AS last_at,
                (SELECT content FROM ai_messages m2
                  WHERE m2.owner_id = m1.owner_id
                    AND m2.conversation_id = m1.conversation_id
                    AND m2.role = 'user'
                    AND m2.deleted_at IS NULL
                  ORDER BY m2.created_at ASC LIMIT 1) AS title
           FROM ai_messages m1
          WHERE owner_id = ? AND deleted_at IS NULL
       GROUP BY conversation_id
       ORDER BY last_at DESC
          LIMIT 50`,
      )
      .all(req.member.id) as Array<{
      conversation_id: string;
      message_count: number;
      last_at: string;
      title: string | null;
    }>;

    // 1.4.7：配额总览改由 A 的 getQuotaSummary 统一计算（保留旧字段 + 追加按 feature 的 features 明细）
    const quota = getQuotaSummary(req.member.id);
    // 1.4.7：LLM 是否可用与生效模型按成员解析（个人 Key 优先、服务端 Key 兜底）
    const cfg = resolveLlmConfig(db, req.member.id);
    const effectiveModel = cfg.model || null;
    return {
      conversations: rows.map((r) => ({
        conversation_id: r.conversation_id,
        title: (r.title ?? '新对话').slice(0, 32),
        message_count: r.message_count,
        last_at: r.last_at,
      })),
      quota: {
        window_hours: quota.window_hours,
        window_used: quota.window_used,
        window_limit: quota.window_limit,
        daily_used: quota.window_used,
        daily_limit: quota.window_limit,
        remaining: quota.remaining,
        features: quota.features,
      },
      llm_configured: cfg.configured,
      llm_source: cfg.source,
      model: effectiveModel,
      llm_model: effectiveModel,
    };
  });

  // 获取单个会话消息（严格 owner_id 隔离）
  app.get('/api/ai/conversations/:conversationId', async (req) => {
    const { conversationId } = req.params as { conversationId: string };
    const rows = loadConversationMessages(getDb(), req.member.id, conversationId);
    return { conversation_id: conversationId, messages: rows };
  });

  // 删除单个会话（软删除，严格 owner_id 隔离）
  app.delete('/api/ai/conversations/:conversationId', async (req) => {
    const { conversationId } = req.params as { conversationId: string };
    const ts = nowIso();
    const info = getDb()
      .prepare(
        `UPDATE ai_messages SET deleted_at = ?, updated_at = ?
          WHERE owner_id = ? AND conversation_id = ? AND deleted_at IS NULL`,
      )
      .run(ts, ts, req.member.id, conversationId);
    return { conversation_id: conversationId, deleted: info.changes };
  });

  // AI 对话主端点（默认 SSE 流式输出）
  app.post('/api/ai/chat', async (req, reply) => withQuota(req.member.id, 'chat', async () => {
    const db = getDb();
    // 1.4.7：每人独立 Key（BYOK）优先，服务端 Key 兜底；都未配置 → 503 引导去设置
    const cfg = resolveLlmConfig(db, req.member.id);
    if (!cfg.configured) {
      throw new HttpError(503, 'llm_not_configured', LLM_NOT_CONFIGURED_MESSAGE);
    }

    const parsed = z
      .object({
        conversation_id: z.string().min(1).max(64).optional(),
        // 多模态（1.4.4）：message 允许为空字符串，但 message 与 images 不能同时为空（见下方 refine）
        message: z.string().trim().max(4000, '单条消息最多 4000 字').optional().default(''),
        // 只接受本服务上传接口返回的 `/api/uploads/<uuid>.<ext>` 引用；不接受 base64 / 外链，防穿越
        images: z
          .array(z.string().regex(CHAT_IMAGE_REF_RE, '图片引用无效，请重新上传'))
          .max(MAX_CHAT_IMAGES, '最多上传 3 张图片')
          .optional()
          .default([]),
        stream: z.boolean().optional().default(true),
        web_search: z.boolean().optional().default(false),
        use_personal_data: z.boolean().optional().default(false),
        context_mode: z.enum(['auto', 'fresh', 'followup']).default('auto'),
        // 用户时区（IANA 名）：用于把「今天/昨天/明天/前天」换算成绝对日期；缺省按 Asia/Shanghai
        tz: z.string().trim().min(1).max(64).optional(),
      })
      .refine((v) => v.message.length > 0 || v.images.length > 0, {
        message: '消息或图片不能为空',
        path: ['message'],
      })
      .safeParse(req.body);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues[0]?.message ?? parsed.error.message);
    }

    // 窗口超额与 feature 限额由 withQuota(..., 'chat', ...) 统一校验（429 quota_exceeded）；这里只记基准值用于本轮回写
    const windowUsedBefore = getWindowTokensUsed(req.member.id);
    const conversationId = parsed.data.conversation_id ?? randomUUID();
    const userMsgId = randomUUID();
    const userTs = nowIso();
    // 本轮 LLM 凭据（附到每次 complete/stream 调用上）
    const llmCredentials: LlmCredentials = {
      apiKey: cfg.apiKey,
      baseUrl: cfg.baseUrl,
      model: cfg.model,
    };

    // 规范化消息：有图无字时用固定文案；落库、会话标题、system 数据块、模型输入、action 原文统一用它。
    const effectiveMessage = parsed.data.message.length > 0 ? parsed.data.message : '请看看这张图片';
    const imageRefs = parsed.data.images;

    // 先校验并读取图片：不存在 / 过期 / 超过 2MB → 400 invalid_image，且不会落库半条用户消息。
    const imageDataUrls = loadUploadedImages(imageRefs);

    // 读取最近 16 条历史上下文（仅限本人该会话，最新在前），再按 5000 字符预算从最新往回动态裁剪；
    // trimHistoryByBudget 保证至少保留最近一条 user 及其之后的消息。
    const historyNewestFirst = db
      .prepare(
        `SELECT role, content FROM ai_messages
          WHERE owner_id = ? AND conversation_id = ? AND deleted_at IS NULL
       ORDER BY created_at DESC, rowid DESC LIMIT ?`,
      )
      .all(req.member.id, conversationId, HISTORY_MAX_MESSAGES) as Array<{
      role: 'user' | 'assistant' | 'system';
      content: string;
    }>;
    const lastUserMsg = historyNewestFirst.find((h) => h.role === 'user')?.content ?? '';
    const history = trimHistoryByBudget(historyNewestFirst, HISTORY_CHAR_BUDGET);

    // 落库用户消息：只存规范化文本与图片引用（/api/uploads/...），绝不存 base64；显式写 feature='chat'
    db.prepare(
      `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, images_json, tokens_used, feature, created_at, updated_at)
       VALUES (?, ?, ?, 'user', ?, ?, 0, 'chat', ?, ?)`,
    ).run(userMsgId, req.member.id, conversationId, effectiveMessage, JSON.stringify(imageRefs), userTs, userTs);

    // 本次请求的北京时间基准：在发起任何搜索/模型调用前固定，
    // 保证「昨天午饭28」按提问时刻的本地日期核算，落库的是绝对日期，隔天重开不会变成另一日。
    const requestNow = Date.now();
    const userTz = parsed.data.tz ?? 'Asia/Shanghai';

    // 上下文模式（v2）：不再把所有短输入当追问。由纯函数 resolveContextMode 判定：
    //  fresh 不继承；followup 强制继承；auto 仅在「有上一轮 + 含明确指代/延续词 + ≤20 字」时继承。
    const requestedMode: ContextMode = parsed.data.context_mode;
    const contextMode = resolveContextMode(effectiveMessage, requestedMode, lastUserMsg.length > 0);

    // Context Gateway（1.4.4）：纯规则识别领域/时间范围 → 实时查询生活数据，压缩进字符预算。
    // 只进入模型 system（且仅在用户明确开启且命中了领域/泛建议时），绝不参与联网搜索词构造。
    // 必须在写 SSE meta 之前构建完成，meta / done / 非流式响应才能带上同一份 data_domains。
    // 1.4.5 地区上下文：只读当前成员本人的 member_settings.weather_city；
    // 旧库缺表/缺列或读取失败时忽略地区，不影响生活数据快照其余部分。
    const region = parsed.data.use_personal_data ? loadMemberRegion(db, req.member.id) : undefined;

    const lifeContext = parsed.data.use_personal_data
      ? buildLifeContext(db, {
          ownerId: req.member.id,
          memberName: req.member.name,
          message: effectiveMessage,
          previousUserMessage: lastUserMsg.length > 0 ? lastUserMsg : undefined,
          contextMode,
          nowMs: requestNow,
          region,
        })
      : null;
    const personalContext = lifeContext && lifeContext.text.length > 0 ? lifeContext.text : null;
    const dataDomains: LifeDomainInfo[] = lifeContext ? lifeContext.domains : [];

    // 落库助手消息（流式 / 非流式共用）：同时写入本轮 Context Gateway 命中的 data_domains 与 feature='chat'。
    const saveAssistantMessage = (content: string, tokensUsed: number): { id: string; ts: string } => {
      const assistantId = randomUUID();
      const assistantTs = nowIso();
      db.prepare(
        `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, data_domains_json, tokens_used, feature, created_at, updated_at)
         VALUES (?, ?, ?, 'assistant', ?, ?, ?, 'chat', ?, ?)`,
      ).run(assistantId, req.member.id, conversationId, content, JSON.stringify(dataDomains), tokensUsed, assistantTs, assistantTs);
      return { id: assistantId, ts: assistantTs };
    };

    // 流式 / 非流式统一交给 chat 与 plan 共用的管线（事件字段与顺序与旧版完全一致）
    return runAssistantFlow({
      req,
      reply,
      db,
      feature: 'chat',
      conversationId,
      userMessageId: userMsgId,
      userMessage: effectiveMessage,
      userTz,
      nowMs: requestNow,
      windowUsedBefore,
      dataDomains,
      metaContextMode: contextMode,
      stream: parsed.data.stream,
      credentials: llmCredentials,
      turnInput: {
        message: effectiveMessage,
        history,
        webSearch: parsed.data.web_search,
        usePersonalData: parsed.data.use_personal_data,
        personalContext,
        // 图片 data URL 仅随本轮发送，不进入 history，也不落库
        images: imageDataUrls,
        contextMode: requestedMode,
        // 1.4.7：function calling 工具模式由 env.AI_TOOLS_MODE 控制（auto=启用，不支持时自动回退）
        enableTools: env.AI_TOOLS_MODE === 'auto',
      },
      saveAssistantMessage,
    });
  }));

  // AI 规划主端点（1.4.7）：meal / budget / week 三场景，与 chat 共用 SSE/非流式管线与消息表
  app.post('/api/ai/plan', async (req, reply) => withQuota(req.member.id, 'plan', async () => {
    const db = getDb();
    const cfg = resolveLlmConfig(db, req.member.id);
    if (!cfg.configured) {
      throw new HttpError(503, 'llm_not_configured', LLM_NOT_CONFIGURED_MESSAGE);
    }

    const parsed = z
      .object({
        goal: z.string().trim().min(1, '规划目标不能为空').max(500, '规划目标最多 500 字'),
        // 与 PLAN_SCENES 一致：auto（按关键词推断）| meal | budget | week
        scene: z.enum(['auto', 'meal', 'budget', 'week']).optional().default('auto'),
        conversation_id: z.string().min(1).max(64).optional(),
        stream: z.boolean().optional().default(true),
      })
      .safeParse(req.body);
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues[0]?.message ?? parsed.error.message);
    }

    const goal = parsed.data.goal;
    const scene = resolvePlanScene(goal, parsed.data.scene);
    const sceneHint = PLAN_SCENE_HINT[scene];
    const conversationId = parsed.data.conversation_id ?? randomUUID();
    const userMsgId = randomUUID();
    const userTs = nowIso();
    const requestNow = Date.now();
    const userTz = 'Asia/Shanghai';
    const windowUsedBefore = getWindowTokensUsed(req.member.id);
    const llmCredentials: LlmCredentials = {
      apiKey: cfg.apiKey,
      baseUrl: cfg.baseUrl,
      model: cfg.model,
    };

    // 历史：仅当客户端带上已有会话 id 时读取该会话最近 16 条（最新在前）并按 5000 字符预算裁剪；新会话为空历史
    const historyNewestFirst = parsed.data.conversation_id
      ? (db
          .prepare(
            `SELECT role, content FROM ai_messages
              WHERE owner_id = ? AND conversation_id = ? AND deleted_at IS NULL
           ORDER BY created_at DESC, rowid DESC LIMIT ?`,
          )
          .all(req.member.id, conversationId, HISTORY_MAX_MESSAGES) as Array<{
          role: 'user' | 'assistant' | 'system';
          content: string;
        }>)
      : [];
    const history = trimHistoryByBudget(historyNewestFirst, HISTORY_CHAR_BUDGET);

    // 落库用户消息：内容用 goal 原文，feature='plan'（规划会话与聊天共用 ai_messages，列表/详情沿用现有逻辑）
    db.prepare(
      `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, images_json, tokens_used, feature, created_at, updated_at)
       VALUES (?, ?, ?, 'user', ?, '[]', 0, 'plan', ?, ?)`,
    ).run(userMsgId, req.member.id, conversationId, goal, userTs, userTs);

    // 生活数据：message 拼上场景提示词只为命中对应数据域（不落库、不作为用户原话展示）；contextMode 固定 fresh，
    // 地区仍读当前成员设置（同 chat）；始终作为 system block 提供（usePersonalData + personalContext）。
    const region = loadMemberRegion(db, req.member.id);
    const lifeContext = buildLifeContext(db, {
      ownerId: req.member.id,
      memberName: req.member.name,
      message: `${goal} ${sceneHint}`,
      contextMode: 'fresh',
      nowMs: requestNow,
      region,
    });
    const personalContext = lifeContext.text.length > 0 ? lifeContext.text : null;
    const dataDomains: LifeDomainInfo[] = lifeContext.domains;

    const saveAssistantMessage = (content: string, tokensUsed: number): { id: string; ts: string } => {
      const assistantId = randomUUID();
      const assistantTs = nowIso();
      db.prepare(
        `INSERT INTO ai_messages (id, owner_id, conversation_id, role, content, data_domains_json, tokens_used, feature, created_at, updated_at)
         VALUES (?, ?, ?, 'assistant', ?, ?, ?, 'plan', ?, ?)`,
      ).run(
        assistantId,
        req.member.id,
        conversationId,
        content,
        JSON.stringify(dataDomains),
        tokensUsed,
        assistantTs,
        assistantTs,
      );
      return { id: assistantId, ts: assistantTs };
    };

    return runAssistantFlow({
      req,
      reply,
      db,
      feature: 'plan',
      planScene: scene,
      conversationId,
      userMessageId: userMsgId,
      userMessage: goal,
      userTz,
      nowMs: requestNow,
      windowUsedBefore,
      dataDomains,
      metaContextMode: 'fresh',
      stream: parsed.data.stream,
      credentials: llmCredentials,
      turnInput: {
        message: goal,
        history,
        // 规划不检索联网：只用提供的生活数据 + 对话历史 + 模型自身知识（no_evidence 恒为 false）
        webSearch: false,
        usePersonalData: true,
        personalContext,
        contextMode: 'fresh',
        extraSystemBlocks: [PLAN_INSTRUCTIONS[scene]],
        enableTools: env.AI_TOOLS_MODE === 'auto',
        // 场景动作白名单：meal → shopping；budget / week → todo（同时约束工具 schema 与文本/工具提案）
        allowedActionTypes: PLAN_ALLOWED_ACTIONS[scene],
      },
      saveAssistantMessage,
    });
  }));
}
