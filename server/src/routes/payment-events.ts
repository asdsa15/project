/**
 * LifeOS v1.6 A 支付事件路由（/api/payment-events）。
 *
 *  - GET    /api/payment-events               通用资源列表/同步（RESOURCES 注册，private 按 owner 隔离）
 *  - GET    /api/payment-events/:id           通用资源单条读取（同上）
 *  - GET    /api/payment-events/inbox         收件箱专用列表：?status=pending|recorded|resolved|ignored|all&kind=…&limit=…（默认 pending+recorded 见下）
 *  - POST   /api/payment-events               创建事件（去重；红包/缺金额 needs_amount=true；内部划转 exclude_from_ledger=true）
 *  - POST   /api/payment-events/:id/resolve   补金额 / 确认入账（生成或关联 transactions，置 resolved；重复请求幂等）
 *  - POST   /api/payment-events/:id/ignore    忽略（幂等）
 *  - DELETE /api/payment-events/:id           软删事件（幂等；不删除已关联交易）
 *  - POST   /api/payment-events/recognize-image  截图识图 → payment_event（仅回填/落 pending 事件，不自动入账）
 *  - POST   /api/payment-events/parse-text       通知文本 LLM 兜底识别（只返回建议字段，requires_confirmation=true）
 *
 * 注意：/api/payment-events 的 GET/PUT 等通用方法由 registerResourceRoutes 按 RESOURCES 注册（writable:false → 只读），
 * 本文件只注册写动作与 inbox/recognized 静态子路径，不重复注册相同 method+url。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { extractJsonObject, isLlmConfigured, type LlmResult } from '../lib/llm.js';
import { meteredCompletion } from '../lib/quota.js';
import {
  batchResolvePendingPaymentEvents,
  buildPaymentEventRecognizeMessages,
  createPaymentEvent,
  createPaymentEventFromRecognition,
  deletePaymentEvent,
  fillPaymentEventFromRecognition,
  ignorePaymentEvent,
  listPaymentEvents,
  normalizePaymentEventRecognition,
  restorePaymentEvent,
  resolvePaymentEvent,
  unlinkPaymentEvent,
} from '../lib/payment-events.js';
import {
  buildPaymentTextParseMessages,
  normalizePaymentTextParse,
} from '../lib/payment-text-parse.js';
import { HttpError } from '../lib/sync.js';
import { decodeBase64Image } from './media.js';
import { checkRecognizeBoundary } from '../lib/ai-boundary.js';

function objectBody(raw: unknown): Record<string, unknown> {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new HttpError(400, 'invalid_body', '请求体必须为 JSON 对象');
  }
  return raw as Record<string, unknown>;
}

const recognizeBody = z.object({
  image_base64: z.string().min(16),
  mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
  /** 给定则把识别结果回填到这个已存在的 pending 事件（不新建事件）；不给定则新建 pending 事件 */
  event_id: z.string().min(1).optional(),
  /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
  ocr_hint: z.string().max(20000).optional(),
});

const parseTextBody = z.object({
  /** 通知标题 + 正文摘要文本（≤800 字） */
  text: z
    .string({ required_error: '缺少 text 字段', invalid_type_error: 'text 必须为字符串' })
    .trim()
    .min(1, '通知文本不能为空')
    .max(800, '通知文本过长（最多 800 字）'),
});

export function registerPaymentEventRoutes(app: FastifyInstance): void {
  // 收件箱列表（静态子路径优先于通用 GET /api/payment-events/:id）
  app.get('/api/payment-events/inbox', async (req) => {
    const q = (req.query ?? {}) as Record<string, unknown>;
    const status = typeof q.status === 'string' && q.status !== '' ? q.status : 'pending';
    const kind = typeof q.kind === 'string' && q.kind !== '' ? q.kind : undefined;
    const limitRaw = typeof q.limit === 'string' ? Number(q.limit) : typeof q.limit === 'number' ? q.limit : 100;
    const items = listPaymentEvents(getDb(), req.member.id, {
      status,
      kind,
      limit: Number.isFinite(limitRaw) ? limitRaw : 100,
    });
    return { items, count: items.length };
  });

  // 创建事件（去重）
  app.post('/api/payment-events', async (req, reply) => {
    const body = objectBody(req.body);
    const result = createPaymentEvent(getDb(), req.member, body);
    reply.code(result.created ? 201 : 200);
    return result;
  });

  // 截图识图 → payment_event（不自动入账）
  app.post('/api/payment-events/recognize-image', async (req) => {
    const parsedBody = recognizeBody.safeParse(req.body ?? {});
    if (!parsedBody.success) {
      throw new HttpError(400, 'invalid_body', parsedBody.error.issues[0]?.message ?? '请求参数不合法');
    }
    // §2 发送前数据边界：支付截图/小票为允许型固定 kind=receipt，对可选 OCR 提示做敏感文本拦截，
    // 命中时在调用模型前直接 403（服务端无法独立 OCR 验证图片像素内容）。
    const boundary = checkRecognizeBoundary('receipt', parsedBody.data.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可识图');
    }
    const { image_base64, mime, event_id } = parsedBody.data;
    // 校验图片非空且不超过 2MB，不落盘；失败由 decodeBase64Image 抛 400/413
    decodeBase64Image(image_base64);
    const cleanB64 = image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const normalizedMime = mime === 'image/jpg' ? 'image/jpeg' : mime;
    const dataUrl = `data:${normalizedMime};base64,${cleanB64}`;
    const messages = buildPaymentEventRecognizeMessages(dataUrl);

    let llmRes: LlmResult;
    let parsedJson: Record<string, unknown>;
    try {
      llmRes = await meteredCompletion(req.member.id, 'payment-image', messages, {
        temperature: 0.1,
        maxTokens: 1200,
        jsonMode: true,
        timeoutMs: 75_000,
      });
      parsedJson = extractJsonObject<Record<string, unknown>>(llmRes.content);
    } catch (err) {
      // 配额/并发限流是明确的 429，原样返回；其余识别失败统一 502
      if (err instanceof HttpError && err.statusCode === 429) throw err;
      req.log.warn(
        { err: err instanceof Error ? err.message : String(err) },
        'payment-events recognize-image failed',
      );
      throw new HttpError(502, 'recognize_failed', '图片识别失败，请换一张更清晰的图片或手动填写');
    }

    // normalizePaymentEventRecognition 永不 throw，只输出白名单字段
    const outcome = normalizePaymentEventRecognition(parsedJson);
    const db = getDb();
    if (event_id) {
      // 只回填已有事件（owner 隔离；不存在/已 resolved → 不写入，404 仅对不存在/他人事件）
      const event = fillPaymentEventFromRecognition(db, req.member, event_id, outcome.fields);
      return {
        fields: outcome.fields,
        warnings: outcome.warnings,
        model: llmRes.model,
        usage: llmRes.usage,
        event,
        created: false,
        auto_posted: false,
      };
    }
    const result = createPaymentEventFromRecognition(db, req.member, outcome.fields);
    return {
      fields: outcome.fields,
      warnings: outcome.warnings,
      model: llmRes.model,
      usage: llmRes.usage,
      event: result.event,
      created: result.created,
      auto_posted: false,
    };
  });

  // v1.9：通知文本 LLM 兜底识别（只返回建议字段，requires_confirmation=true，绝不自动建账/入账）
  app.post('/api/payment-events/parse-text', async (req) => {
    const body = objectBody(req.body ?? {});
    const parsedBody = parseTextBody.safeParse(body);
    if (!parsedBody.success) {
      throw new HttpError(400, 'invalid_body', parsedBody.error.issues[0]?.message ?? '请求参数不合法');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可使用 AI 识别通知文本');
    }
    const messages = buildPaymentTextParseMessages(parsedBody.data.text);
    let llmRes: LlmResult;
    let parsedJson: unknown;
    try {
      llmRes = await meteredCompletion(req.member.id, 'payment-text', messages, {
        temperature: 0.1,
        maxTokens: 800,
        jsonMode: true,
        timeoutMs: 60_000,
      });
      parsedJson = extractJsonObject<Record<string, unknown>>(llmRes.content);
    } catch (err) {
      // 配额/并发限流是明确的 429，原样返回；其余识别失败统一 502（绝不崩溃）
      if (err instanceof HttpError && err.statusCode === 429) throw err;
      req.log.warn(
        { err: err instanceof Error ? err.message : String(err) },
        'payment-events parse-text failed',
      );
      throw new HttpError(502, 'parse_failed', '通知文本识别失败，请手动填写金额与方向后确认入账');
    }
    // normalizePaymentTextParse 永不 throw，只输出白名单字段
    const outcome = normalizePaymentTextParse(parsedJson);
    return {
      ok: true,
      fields: outcome.fields,
      confidence: outcome.confidence,
      warnings: outcome.warnings,
      model: llmRes.model,
      usage: llmRes.usage,
      source: 'llm',
      // v2.0：LLM 结果来源标记为 llm，并返回候选分类供人工核对点选
      category_source: 'llm',
      candidate_categories: outcome.candidate_categories,
      requires_confirmation: true,
    };
  });

  // v2.5.15：一次性批量入账已积压的导入 pending 支付事件（仅金额与方向明确项）
  app.post('/api/payment-events/batch-resolve', async (req) => {
    const raw = (req.body ?? {}) as Record<string, unknown>;
    const source = raw.source === 'all' ? 'all' : 'csv';
    return batchResolvePendingPaymentEvents(getDb(), req.member, { source });
  });

  // 补金额 / 确认入账（幂等）
  app.post('/api/payment-events/:id/resolve', async (req) => {
    const { id } = req.params as { id: string };
    const body = objectBody(req.body ?? {});
    return resolvePaymentEvent(getDb(), req.member, id, body);
  });

  // 忽略（幂等）
  app.post('/api/payment-events/:id/ignore', async (req) => {
    const { id } = req.params as { id: string };
    return ignorePaymentEvent(getDb(), req.member, id);
  });

  // B1：解除已入账事件的错误关联（仅 resolved；本事件自动生成的流水软删，复用/手工原账保留）
  app.post('/api/payment-events/:id/unlink', async (req) => {
    const { id } = req.params as { id: string };
    return unlinkPaymentEvent(getDb(), req.member, id);
  });

  // B1：取消忽略（仅 ignored；回到 pending/recorded 待入账状态）
  app.post('/api/payment-events/:id/restore', async (req) => {
    const { id } = req.params as { id: string };
    return restorePaymentEvent(getDb(), req.member, id);
  });

  // 软删（幂等；不删关联交易）
  app.delete('/api/payment-events/:id', async (req) => {
    const { id } = req.params as { id: string };
    return deletePaymentEvent(getDb(), req.member, id);
  });
}
