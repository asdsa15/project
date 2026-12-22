/**
 * AI 助手设置（成员个人大模型凭据 BYOK）：
 * - GET    /api/ai/settings        查看当前生效来源、掩码 Key 与默认值（绝不返回明文）
 * - PUT    /api/ai/settings        保存个人 api_key / base_url / model（仅更新提供的字段）
 * - DELETE /api/ai/settings        清除个人配置，回退服务端默认 Key
 * - POST   /api/ai/settings/test   用当前生效配置做一次最小对话连通性测试（不记用量）
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { chatCompletion } from '../lib/llm.js';
import {
  clearLlmSettings,
  getLlmSettingsView,
  resolveLlmConfig,
  saveLlmSettings,
} from '../lib/ai-credentials.js';
import { isMemberByokAllowed } from '../lib/quota.js';

function isHttpBaseUrl(value: string): boolean {
  if (!/^https?:\/\//i.test(value)) return false;
  try {
    const u = new URL(value);
    return u.protocol === 'http:' || u.protocol === 'https:';
  } catch {
    return false;
  }
}

const settingsBodySchema = z.object({
  api_key: z.string().trim().max(512, 'API Key 不能超过 512 个字符').optional(),
  base_url: z
    .string()
    .trim()
    .max(300, 'Base URL 不能超过 300 个字符')
    .refine((v) => v === '' || isHttpBaseUrl(v), { message: 'Base URL 必须以 http:// 或 https:// 开头' })
    .optional(),
  model: z.string().trim().max(120, '模型名不能超过 120 个字符').optional(),
  clear_api_key: z.boolean().optional(),
});

export function registerAiSettings(app: FastifyInstance): void {
  app.get('/api/ai/settings', async (req) => {
    return getLlmSettingsView(getDb(), req.member.id);
  });

  app.put('/api/ai/settings', async (req) => {
    // v1.8.1：管理员关闭该成员 BYOK 后，禁止保存个人 API Key
    if (!isMemberByokAllowed(req.member.id, getDb())) {
      throw new HttpError(403, 'forbidden', '管理员已关闭你的个人 API Key 使用权限');
    }
    const body = settingsBodySchema.safeParse(req.body ?? {});
    if (!body.success) throw new HttpError(400, 'invalid_body', body.error.message);
    return saveLlmSettings(getDb(), req.member.id, body.data);
  });

  app.delete('/api/ai/settings', async (req) => {
    return clearLlmSettings(getDb(), req.member.id);
  });

  app.post('/api/ai/settings/test', async (req) => {
    const db = getDb();
    const cfg = resolveLlmConfig(db, req.member.id);
    if (!cfg.configured) {
      throw new HttpError(400, 'llm_not_configured', '尚未配置大模型 API Key');
    }
    const started = Date.now();
    try {
      const res = await chatCompletion([{ role: 'user', content: '请只回复两个字：你好' }], {
        credentials: { apiKey: cfg.apiKey, baseUrl: cfg.baseUrl, model: cfg.model },
        maxTokens: 16,
        temperature: 0,
        timeoutMs: 20000,
      });
      return {
        ok: true,
        model: res.model || cfg.model,
        latency_ms: Date.now() - started,
        reply: String(res.content ?? '').slice(0, 40),
      };
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      return {
        ok: false,
        model: cfg.model,
        latency_ms: Date.now() - started,
        error: message.slice(0, 200),
      };
    }
  });
}
