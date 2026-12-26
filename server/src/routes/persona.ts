/**
 * LifeOS v1.6 · A.6 AI 人设与记忆 API（全部要求已认证，且只操作当前 token 对应的成员本人）
 *
 * - GET    /api/persona                    预设、当前人设、画像（仅未过期约束）、有效显式记忆、能力开关
 * - PUT    /api/persona                    保存人设 / 自定义块 / 画像约束 / 能力开关（局部更新；顶层 preset = 整份套用预设）
 * - POST   /api/persona/memories           显式写入一条记忆
 * - DELETE /api/persona/memories/:id       撤销一条记忆（只能撤销本人的；软撤销）
 * - POST   /api/persona/reset              恢复默认：scope=settings（默认，保留记忆）/ memories / all
 *
 * 硬边界不入库、不可写：只存在于 lib/persona.ts 的 HARD_BOUNDARY_BLOCK 代码常量，由 citations.ts 注入并置底。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import {
  PERSONA_LIMITS,
  PERSONA_PRESET_IDS,
  PERSONA_TONES,
  PERSONA_VERBOSITIES,
  PERSONA_ADDRESSES,
  PERSONA_ADVICE_STYLES,
  PERSONA_FOCUS_OPTIONS,
  ROLE_BINDING_KEYS,
  MEMORY_CATEGORIES,
  addMemory,
  cancelPersonaAdjustment,
  cleanPersonaText,
  confirmPersonaAdjustment,
  exportPersonaForMember,
  getPersonaView,
  importPersonaForMember,
  isValidYmd,
  memoryCharsUsed,
  proposePersonaAdjustment,
  resetPersonaForMember,
  revokeMemory,
  saveCapabilitiesForMember,
  saveHumanForMember,
  savePersonaForMember,
  updateMemory,
  type HumanPatch,
  type PersonaPatch,
} from '../lib/persona.js';
import {
  confirmMemoryCandidate,
  executeForgetMemory,
  listPendingMemoryCandidates,
  previewForgetMemory,
  rejectMemoryCandidate,
  revokeAutoMemory,
} from '../lib/ai-memory-extract.js';
import { generateTemporaryInsights } from '../lib/ai-insights.js';

/** 原始长度先按上限拒绝（zod 校验），再清洗控制字符/空白；清洗后仍须满足 min。 */
function textField(max: number, min = 0) {
  return z
    .string()
    .max(max, `不能超过 ${max} 个字符`)
    .transform((v) => cleanPersonaText(v, max))
    .pipe(z.string().min(min, min > 0 ? '不能为空' : '格式无效'));
}

const customBlockSchema = z
  .object({
    label: textField(PERSONA_LIMITS.customBlockLabelChars, 1),
    description: textField(PERSONA_LIMITS.customBlockDescriptionChars).optional().default(''),
    value: textField(PERSONA_LIMITS.customBlockChars, 1),
    limit: z.number().int().min(1).max(PERSONA_LIMITS.customBlockChars).optional(),
  })
  .strict();

const personaPatchSchema = z
  .object({
    preset: z.enum(PERSONA_PRESET_IDS).optional(),
    name: textField(PERSONA_LIMITS.personaNameChars, 1).optional(),
    identity: textField(PERSONA_LIMITS.personaIdentityChars).optional(),
    tone: z.enum(PERSONA_TONES).optional(),
    verbosity: z.enum(PERSONA_VERBOSITIES).optional(),
    address: z.enum(PERSONA_ADDRESSES).optional(),
    emoji: z.boolean().optional(),
    catchphrase: textField(PERSONA_LIMITS.personaCatchphraseChars).optional(),
    focus: z.array(z.enum(PERSONA_FOCUS_OPTIONS)).max(PERSONA_LIMITS.personaFocusMax).optional(),
    advice_style: z.enum(PERSONA_ADVICE_STYLES).optional(),
    avoid_words: z.array(textField(PERSONA_LIMITS.personaAvoidWordChars, 1)).max(PERSONA_LIMITS.personaAvoidWordsMax).optional(),
    custom_blocks: z.array(customBlockSchema).max(PERSONA_LIMITS.customBlocksMax).optional(),
    // §10.3.4：自定义补充文本（试验值 1200 字，超出 400）与角色/场景绑定
    custom_text: textField(PERSONA_LIMITS.customTextChars).optional(),
    role_bindings: z
      .record(z.enum(ROLE_BINDING_KEYS), z.union([z.enum(PERSONA_PRESET_IDS), z.literal(''), z.null()]))
      .optional(),
  })
  .strict();

const expiresOnSchema = z.preprocess(
  (v) => (v === '' || v === undefined ? null : v),
  z
    .string()
    .regex(/^\d{4}-\d{2}-\d{2}$/, '到期日格式应为 YYYY-MM-DD')
    .refine((v): v is string => isValidYmd(v), '到期日不是有效日期')
    .nullable(),
);

const humanPatchSchema = z
  .object({
    nickname: textField(PERSONA_LIMITS.humanNicknameChars).optional(),
    city: textField(PERSONA_LIMITS.humanCityChars).optional(),
    occupation: textField(PERSONA_LIMITS.humanOccupationChars).optional(),
    finance_goal: textField(PERSONA_LIMITS.humanFinanceGoalChars).optional(),
    sleep_target: textField(PERSONA_LIMITS.humanSleepTargetChars).optional(),
    allergies: z.array(textField(PERSONA_LIMITS.humanAllergyChars, 1)).max(PERSONA_LIMITS.humanAllergiesMax).optional(),
    constraints: z
      .array(
        z
          .object({
            text: textField(PERSONA_LIMITS.constraintChars, 1),
            expires_on: expiresOnSchema.optional(),
          })
          .strict(),
      )
      .max(PERSONA_LIMITS.constraintsMax)
      .optional(),
  })
  .strict();

const capabilitiesSchema = z
  .object({
    web_search: z.boolean().optional(),
    personal_data: z.boolean().optional(),
  })
  .strict();

const putPersonaSchema = z
  .object({
    preset: z.enum(PERSONA_PRESET_IDS).optional(),
    persona: personaPatchSchema.optional(),
    human: humanPatchSchema.optional(),
    capabilities: capabilitiesSchema.optional(),
  })
  .strict();

const addMemorySchema = z
  .object({
    content: textField(PERSONA_LIMITS.memoryContentChars, 1),
    category: z.enum(MEMORY_CATEGORIES).optional(),
    expires_at: z.preprocess(
      (v) => (v === '' || v === undefined ? null : v),
      z.string().datetime({ offset: true, message: '过期时间应为 ISO 8601 时间' }).nullable(),
    ),
  })
  .strict();

const resetSchema = z
  .object({
    scope: z.enum(['settings', 'memories', 'all']).optional(),
  })
  .strict();

const idParamSchema = z.object({ id: z.string().min(1).max(80) });

const updateMemorySchema = z
  .object({
    content: textField(PERSONA_LIMITS.memoryContentChars, 1).optional(),
    category: z.enum(MEMORY_CATEGORIES).optional(),
    expires_at: z.preprocess(
      (v) => (v === '' ? null : v),
      z.string().datetime({ offset: true, message: '过期时间应为 ISO 8601 时间' }).nullable().optional(),
    ),
  })
  .strict()
  .refine((v) => v.content !== undefined || v.category !== undefined || v.expires_at !== undefined, {
    message: '至少提供 content / category / expires_at 之一',
  });

const bindingsSchema = z
  .object({
    role_bindings: z
      .record(z.enum(ROLE_BINDING_KEYS), z.union([z.enum(PERSONA_PRESET_IDS), z.literal(''), z.null()]))
      .optional(),
    bindings: z
      .record(z.enum(ROLE_BINDING_KEYS), z.union([z.enum(PERSONA_PRESET_IDS), z.literal(''), z.null()]))
      .optional(),
  })
  .strict()
  .refine((v) => v.role_bindings !== undefined || v.bindings !== undefined, { message: '缺少 role_bindings' });

const importPersonaSchema = z
  .object({
    data: z.record(z.unknown()).optional(),
    bundle: z.record(z.unknown()).optional(),
    persona: z.record(z.unknown()).optional(),
    human: z.record(z.unknown()).optional(),
    capabilities: z.record(z.unknown()).optional(),
    memories: z.array(z.unknown()).optional(),
    confirm: z.boolean().optional().default(false),
  })
  .strict()
  .refine((v) => v.data !== undefined || v.bundle !== undefined || v.persona !== undefined || v.human !== undefined || v.memories !== undefined, {
    message: '缺少可导入的人设数据',
  });

const adjustSchema = z
  .object({
    instruction: z.string().trim().max(500).optional(),
    patch: personaPatchSchema.optional(),
    human: humanPatchSchema.optional(),
  })
  .strict()
  .refine((v) => (v.instruction && v.instruction.length > 0) || v.patch !== undefined || v.human !== undefined, {
    message: '需要提供 instruction 或 patch/human 之一',
  });

function invalidBody(error: z.ZodError): HttpError {
  const detail = error.issues
    .slice(0, 3)
    .map((i) => `${i.path.join('.') || '(root)'}: ${i.message}`)
    .join('; ');
  return new HttpError(400, 'invalid_body', detail.slice(0, 300));
}

export function registerPersonaRoutes(app: FastifyInstance): void {
  // 读取：预设 + 当前人设 + 画像（自动剔除已过期约束）+ 有效记忆 + 能力开关默认值
  app.get('/api/persona', async (req) => {
    return getPersonaView(getDb(), req.member.id);
  });

  // 保存：body 各部分均可选，只更新出现的部分；顶层 preset 表示整份套用该预设
  app.put('/api/persona', async (req) => {
    const parsed = putPersonaSchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    const body = parsed.data;
    const db = getDb();
    const memberId = req.member.id;

    if (body.preset !== undefined || body.persona !== undefined) {
      const patch: PersonaPatch = { ...(body.persona ?? {}) };
      if (body.preset !== undefined) patch.preset = body.preset;
      savePersonaForMember(db, memberId, patch, Date.now(), { forcePreset: body.preset !== undefined });
    }
    if (body.human !== undefined) {
      saveHumanForMember(db, memberId, body.human as HumanPatch);
    }
    if (body.capabilities !== undefined) {
      saveCapabilitiesForMember(db, memberId, body.capabilities);
    }
    return getPersonaView(db, memberId);
  });

  // 显式写入一条记忆（校验 100 条上限 + 2000 字总字数上限试验值）
  app.post('/api/persona/memories', async (req, reply) => {
    const parsed = addMemorySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    const memory = addMemory(getDb(), req.member.id, parsed.data, Date.now(), { enforceTotalChars: true });
    return reply.code(201).send({
      memory,
      memory_total_chars: memoryCharsUsed(getDb(), req.member.id),
      memory_total_limit: PERSONA_LIMITS.memoryTotalChars,
    });
  });

  // 查看有效记忆列表 + 用量（纠正/忘记见 PATCH / DELETE）
  app.get('/api/persona/memories', async (req) => {
    const view = getPersonaView(getDb(), req.member.id);
    return { memories: view.memories, usage: view.usage, limits: view.limits };
  });

  // 纠正一条记忆（内容/分类/过期时间）；同样受 2000 字总上限约束
  app.patch('/api/persona/memories/:id', async (req) => {
    const idp = idParamSchema.safeParse(req.params ?? {});
    if (!idp.success) throw new HttpError(400, 'invalid_id', '记忆 ID 无效');
    const parsed = updateMemorySchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    const memory = updateMemory(getDb(), req.member.id, idp.data.id, parsed.data, Date.now(), { enforceTotalChars: true });
    return { memory, memory_total_chars: memoryCharsUsed(getDb(), req.member.id), memory_total_limit: PERSONA_LIMITS.memoryTotalChars };
  });

  // 撤销（软撤销）本人一条记忆；他人的或已撤销的一律 404，不泄露存在性
  app.delete('/api/persona/memories/:id', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '记忆 ID 无效');
    const ok = revokeMemory(getDb(), req.member.id, parsed.data.id);
    if (!ok) throw new HttpError(404, 'memory_not_found', '记忆不存在或已撤销');
    return { ok: true, id: parsed.data.id };
  });

  // 按角色/场景绑定人设预设（仅映射关系，不改变任何权限/硬边界/能力开关）
  app.put('/api/persona/bindings', async (req) => {
    const parsed = bindingsSchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    const db = getDb();
    const patch = parsed.data.role_bindings ?? parsed.data.bindings ?? {};
    savePersonaForMember(db, req.member.id, { role_bindings: patch }, Date.now());
    return { role_bindings: getPersonaView(db, req.member.id).persona.role_bindings, view: getPersonaView(db, req.member.id) };
  });

  // 导出人设/画像/能力开关/有效记忆为 JSON（不含硬边界常量）
  app.get('/api/persona/export', async (req) => {
    return exportPersonaForMember(getDb(), req.member.id);
  });

  // 导入人设 JSON：默认预览（dryRun），confirm=true 才写入；记忆按 2000 字总上限逐条筛选
  app.post('/api/persona/import', async (req) => {
    const parsed = importPersonaSchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    const body = parsed.data;
    const raw = body.data ?? body.bundle ?? {
      ...(body.persona !== undefined ? { persona: body.persona } : {}),
      ...(body.human !== undefined ? { human: body.human } : {}),
      ...(body.capabilities !== undefined ? { capabilities: body.capabilities } : {}),
      ...(body.memories !== undefined ? { memories: body.memories } : {}),
    };
    return importPersonaForMember(getDb(), req.member.id, raw, Date.now(), { dryRun: body.confirm !== true });
  });

  // 对话调整人设：先生成提案（两句预览），用户确认后再应用
  app.post('/api/persona/adjust', async (req) => {
    const parsed = adjustSchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    return proposePersonaAdjustment(getDb(), req.member.id, {
      ...(parsed.data.instruction ? { instruction: parsed.data.instruction } : {}),
      ...(parsed.data.patch ? { patch: parsed.data.patch as PersonaPatch } : {}),
      ...(parsed.data.human ? { human: parsed.data.human as HumanPatch } : {}),
    });
  });

  app.post('/api/persona/adjust/:id/confirm', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '提案 ID 无效');
    return confirmPersonaAdjustment(getDb(), req.member.id, parsed.data.id);
  });

  app.post('/api/persona/adjust/:id/cancel', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '提案 ID 无效');
    return cancelPersonaAdjustment(getDb(), req.member.id, parsed.data.id);
  });

  app.delete('/api/persona/adjust/:id', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '提案 ID 无效');
    return cancelPersonaAdjustment(getDb(), req.member.id, parsed.data.id);
  });

  // 恢复默认（scope=settings 默认：人设/画像/能力开关回到默认，记忆保留；all 同时清空记忆）
  app.post('/api/persona/reset', async (req) => {
    const parsed = resetSchema.safeParse(req.body ?? {});
    if (!parsed.success) throw invalidBody(parsed.error);
    return resetPersonaForMember(getDb(), req.member.id, parsed.data.scope ?? 'settings');
  });

  // §6.2 混合记忆：查看待确认候选列表
  app.get('/api/persona/memories/candidates', async (req) => {
    const items = listPendingMemoryCandidates(getDb(), req.member.id);
    return { items };
  });

  // §6.2 混合记忆：确认候选（若有冲突旧事实则失效旧版本并启用新版本）
  app.post('/api/persona/memories/:id/confirm', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '记忆 ID 无效');
    const ok = confirmMemoryCandidate(getDb(), req.member.id, parsed.data.id);
    if (!ok) throw new HttpError(404, 'candidate_not_found', '候选记忆不存在、已处理或触碰数据边界');
    return { confirmed: true, id: parsed.data.id };
  });

  // §6.2 混合记忆：拒绝候选（同时抑制同一来源重复抽取）
  app.post('/api/persona/memories/:id/reject', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '记忆 ID 无效');
    const ok = rejectMemoryCandidate(getDb(), req.member.id, parsed.data.id);
    if (!ok) throw new HttpError(404, 'candidate_not_found', '候选记忆不存在');
    return { rejected: true, id: parsed.data.id };
  });

  // §6.3 撤销自动保存记忆（立即停止召回并抑制重复抽取）
  app.post('/api/persona/memories/:id/revoke-auto', async (req) => {
    const parsed = idParamSchema.safeParse(req.params ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_id', '记忆 ID 无效');
    const ok = revokeAutoMemory(getDb(), req.member.id, parsed.data.id);
    if (!ok) throw new HttpError(404, 'memory_not_found', '记忆不存在或已撤销');
    return { revoked: true, id: parsed.data.id };
  });

  // §6.3 “忘掉 X”：先展示范围预览
  app.post('/api/persona/memories/forget/preview', async (req) => {
    const parsed = z.object({ keyword: z.string().trim().min(1).max(80) }).safeParse(req.body ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', '请提供要遗忘的关键词');
    return previewForgetMemory(getDb(), req.member.id, parsed.data.keyword);
  });

  // §6.3 “忘掉 X”：用户确认后彻底清除记忆、历史版本与未完成任务并记录 tombstone
  app.post('/api/persona/memories/forget/confirm', async (req) => {
    const parsed = z.object({ keyword: z.string().trim().min(1).max(80) }).safeParse(req.body ?? {});
    if (!parsed.success) throw new HttpError(400, 'invalid_body', '请提供要遗忘的关键词');
    return executeForgetMemory(getDb(), req.member.id, parsed.data.keyword);
  });

  // §6.3 临时 SQL 衍生洞察（带证据窗口与失效日期，不落库为永久个人标签）
  app.get('/api/persona/insights', async (req) => {
    const insights = generateTemporaryInsights(getDb(), req.member.id);
    return { insights };
  });
}
