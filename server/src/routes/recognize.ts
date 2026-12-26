/**
 * 通用「AI 识图填表」路由：
 *  - POST /api/recognize-image  接收图片（快递面单/心愿单/购物清单/药盒/证件保单/请柬/考试通知/成绩单/冰鲜库存，
 *    v1.8 新增 receipt 小票与 auto 自动路由），调用视觉大模型只返回结构化字段与提示，
 *    由客户端填进对应新增表单供用户核对后保存。
 *    v1.8：支持 images_base64（最多 3 张，多页/长图分段）、ocr_hint（端侧预提取文本注入提示词）、
 *    detected_kind（auto）、field_confidence、receipt 结构化对象（含近 24h 同额支付事件与购物清单模糊匹配）。
 *    本路由不写数据库、不扣款、不建提案、不落盘。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { extractJsonObject, isLlmConfigured, type LlmResult } from '../lib/llm.js';
import { meteredCompletion } from '../lib/quota.js';
import { HttpError } from '../lib/sync.js';
import { checkRecognizeBoundary, FORBIDDEN_RECOGNIZE_KINDS } from '../lib/ai-boundary.js';
import {
  attachReceiptMatches,
  buildRecognizeMessages,
  detectKindFromRaw,
  MAX_RECOGNIZE_IMAGES,
  normalizeReceipt,
  normalizeRecognized,
  RECOGNIZE_REQUEST_KINDS,
  receiptToFields,
  type RecognizeKind,
  type RecognizeRequestKind,
} from '../lib/recognize.js';
import { decodeBase64Image } from './media.js';

const MIME_ENUM = ['image/jpeg', 'image/jpg', 'image/png', 'image/webp'] as const;
type MimeValue = (typeof MIME_ENUM)[number];

const recognizeBodySchema = z.object({
  kind: z.enum(RECOGNIZE_REQUEST_KINDS, {
    errorMap: () => ({ message: '不支持的识别类型 kind' }),
  }),
  image_base64: z.string().min(16).optional(),
  images_base64: z
    .array(z.string().min(16, '图片数据不合法'))
    .min(1, '请至少上传一张图片')
    .max(MAX_RECOGNIZE_IMAGES, `一次最多上传 ${MAX_RECOGNIZE_IMAGES} 张图片`)
    .optional(),
  mime: z.enum(MIME_ENUM).default('image/jpeg'),
  ocr_hint: z.string().max(20000, 'OCR 预提取文本不能超过 20000 字').optional(),
});

const DATA_URL_RE = /^data:(image\/[a-zA-Z0-9.+-]+);base64,/;

export async function registerRecognizeRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/recognize-image', async (req) => {
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可识图');
    }

    const parsedBody = recognizeBodySchema.safeParse(req.body);
    if (!parsedBody.success) {
      const firstIssue = parsedBody.error.issues[0];
      throw new HttpError(400, 'invalid_body', firstIssue?.message ?? '请求参数不合法');
    }

    const { kind, image_base64, images_base64, mime, ocr_hint } = parsedBody.data;

    // §2 发送前数据边界检查：药品、证件与含敏感文本的 OCR 提示在发送给模型前直接拦截
    const boundary = checkRecognizeBoundary(kind, ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }

    // 兼容旧 image_base64；新 images_base64 优先（最多 3 张，按上传顺序）。
    let raws: string[];
    if (images_base64 && images_base64.length > 0) {
      raws = images_base64;
    } else if (image_base64 && image_base64.length > 0) {
      raws = [image_base64];
    } else {
      throw new HttpError(400, 'invalid_body', '请提供 image_base64 或 images_base64');
    }
    if (raws.length > MAX_RECOGNIZE_IMAGES) {
      throw new HttpError(400, 'invalid_body', `一次最多上传 ${MAX_RECOGNIZE_IMAGES} 张图片`);
    }

    const normalizedMime: string = mime === 'image/jpg' ? 'image/jpeg' : mime;
    const dataUrls: string[] = [];
    for (const raw of raws) {
      let cleanB64 = raw;
      let thisMime: string = normalizedMime;
      const dm = DATA_URL_RE.exec(raw);
      if (dm) {
        thisMime = dm[1]!.toLowerCase() === 'image/jpg' ? 'image/jpeg' : dm[1]!.toLowerCase();
        cleanB64 = raw.slice(dm[0].length);
      }
      cleanB64 = cleanB64.trim();
      // 校验图片非空且不超过 2MB，但不落盘；失败时由 decodeBase64Image 抛出 400/413
      decodeBase64Image(cleanB64);
      dataUrls.push(`data:${thisMime};base64,${cleanB64}`);
    }

    const messages = buildRecognizeMessages(kind, dataUrls, { ocrHint: ocr_hint });
    const wantsDetailedJson = kind === 'receipt' || kind === 'auto' || kind === 'exam' || kind === 'grade';

    let llmRes: LlmResult;
    let parsedJson: Record<string, unknown>;
    try {
      llmRes = await meteredCompletion(req.member.id, 'form-image', messages, {
        temperature: 0.1,
        maxTokens: wantsDetailedJson ? 2600 : 1400,
        jsonMode: true,
        timeoutMs: 75_000,
      });
      parsedJson = extractJsonObject<Record<string, unknown>>(llmRes.content);
    } catch (err) {
      // 配额/并发限流是明确的 429，应原样返回给客户端，不要伪装成识别失败。
      if (err instanceof HttpError && err.statusCode === 429) throw err;
      req.log.warn(
        { err: err instanceof Error ? err.message : String(err), kind },
        'recognize-image failed',
      );
      throw new HttpError(502, 'recognize_failed', '图片识别失败，请换一张更清晰的图片或手动填写');
    }

    const usageBase = { model: llmRes.model, usage: llmRes.usage };

    // ------------------------- receipt：结构化小票 -------------------------
    if (kind === 'receipt') {
      const outcome = normalizeReceipt(parsedJson);
      const receipt = attachReceiptMatches(outcome.receipt, req.member.id);
      return {
        kind: 'receipt',
        receipt,
        fields: receiptToFields(receipt),
        warnings: outcome.warnings,
        field_confidence: outcome.field_confidence,
        ...usageBase,
      };
    }

    // ------------------------- auto：先路由再抽取 -------------------------
    if (kind === 'auto') {
      const detected = detectKindFromRaw(parsedJson);
      if (FORBIDDEN_RECOGNIZE_KINDS.has(detected)) {
        throw new HttpError(
          403,
          `boundary_blocked_recognize_${detected}`,
          '检测到受限类别（药品/证件），按数据边界规则已拦截，请使用本地手动录入',
        );
      }
      if (detected === 'receipt') {
        const outcome = normalizeReceipt(parsedJson);
        const receipt = attachReceiptMatches(outcome.receipt, req.member.id);
        return {
          kind: 'auto',
          detected_kind: 'receipt',
          receipt,
          fields: receiptToFields(receipt),
          warnings: outcome.warnings,
          field_confidence: outcome.field_confidence,
          ...usageBase,
        };
      }
      const outcome = normalizeRecognized(detected, parsedJson);
      return {
        kind: 'auto',
        detected_kind: detected,
        fields: outcome.fields,
        ...(outcome.items !== undefined ? { items: outcome.items } : {}),
        warnings: outcome.warnings,
        field_confidence: outcome.field_confidence ?? {},
        ...usageBase,
      };
    }

    // ------------------------- 既有 9 种 kind：行为与字段保持不变 -------------------------
    // 走到这里 kind 必为既有 9 种之一（receipt / auto 已在上方返回）
    const legacyKind = kind as RecognizeKind;
    // normalizeRecognized 永不 throw，且只输出白名单字段
    const outcome = normalizeRecognized(legacyKind, parsedJson);

    return {
      kind: legacyKind,
      fields: outcome.fields,
      // grade / pantry 等任何产出 items 的类型都返回 items（其余类型保持不返回该字段）
      ...(outcome.items !== undefined ? { items: outcome.items } : {}),
      warnings: outcome.warnings,
      ...(outcome.field_confidence ? { field_confidence: outcome.field_confidence } : {}),
      ...usageBase,
    };
  });
}

/** 路由内部使用的请求类型别名（供测试 / 类型推导） */
export type { RecognizeRequestKind };
/** kind 是否为新增的 auto / receipt */
export function isV18RecognizeKind(kind: string): boolean {
  return kind === 'auto' || kind === 'receipt';
}
