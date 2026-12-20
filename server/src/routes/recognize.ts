/**
 * 通用「AI 识图填表」路由：
 *  - POST /api/recognize-image  接收一张图片（快递面单/心愿单/购物清单/药盒/证件保单/请柬/考试通知/成绩单），
 *    调用视觉大模型只返回结构化字段与提示，由客户端填进对应新增表单供用户核对后保存。
 *    本路由不写数据库、不扣款、不建提案、不落盘。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { extractJsonObject, isLlmConfigured, type LlmResult } from '../lib/llm.js';
import { meteredCompletion } from '../lib/quota.js';
import { HttpError } from '../lib/sync.js';
import {
  buildRecognizeMessages,
  normalizeRecognized,
  RECOGNIZE_KINDS,
} from '../lib/recognize.js';
import { decodeBase64Image } from './media.js';

const recognizeBodySchema = z.object({
  kind: z.enum(RECOGNIZE_KINDS, {
    errorMap: () => ({ message: '不支持的识别类型 kind' }),
  }),
  image_base64: z.string().min(16),
  mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
});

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

    const { kind, image_base64, mime } = parsedBody.data;

    // 校验图片非空且不超过 2MB，但不落盘；失败时由 decodeBase64Image 抛出 400/413
    decodeBase64Image(image_base64);

    const cleanB64 = image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const normalizedMime = mime === 'image/jpg' ? 'image/jpeg' : mime;
    const dataUrl = `data:${normalizedMime};base64,${cleanB64}`;
    const messages = buildRecognizeMessages(kind, dataUrl);

    let llmRes: LlmResult;
    let parsedJson: Record<string, unknown>;
    try {
      llmRes = await meteredCompletion(req.member.id, 'form-image', messages, {
        temperature: 0.1,
        maxTokens: 1400,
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

    // normalizeRecognized 永不 throw，且只输出白名单字段
    const outcome = normalizeRecognized(kind, parsedJson);

    return {
      kind,
      fields: outcome.fields,
      // grade / pantry 等任何产出 items 的类型都返回 items（其余类型保持不返回该字段）
      ...(outcome.items !== undefined ? { items: outcome.items } : {}),
      warnings: outcome.warnings,
      model: llmRes.model,
      usage: llmRes.usage,
    };
  });
}
