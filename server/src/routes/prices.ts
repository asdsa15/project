/**
 * 心愿单价格追踪路由（v1.6 / G 板块）。
 *  - GET    /api/prices/items                         心愿条目 + 当前价/历史最低/目标价状态/未读提醒数
 *  - GET    /api/prices/items/:id                     单条详情（含规范化价史）
 *  - PATCH  /api/prices/items/:id                     设置条码/目标价/来源（可选改标题）
 *  - POST   /api/prices/record                        记录价格（手动/扫码/截图/导入）
 *  - GET    /api/prices/items/:id/history             价史（asc 时间序）
 *  - DELETE /api/prices/items/:id/history?index=|at=&price=   删除一条价格记录
 *  - GET    /api/prices/barcode/:barcode              按条码查本地历史（仅当前成员自己的）
 *  - GET    /api/prices/alerts?unread=1               到目标价提醒（dedup，仅当前成员）
 *  - POST   /api/prices/alerts/:id/read               标记已读
 *  - POST   /api/prices/alerts/read-all               全部已读
 *  - POST   /api/prices/migrate-history               把旧格式价史规范化为新格式（幂等）
 *  - POST   /api/prices/recognize                     截图识价（视觉模型，不自动落库，由用户确认后 record）
 *
 * 鉴权由 app.ts 的全局 onRequest 钩子负责，本文件只使用 req.member.id 作为 owner。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb, nowIso } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { extractJsonObject, isLlmConfigured, type LlmResult } from '../lib/llm.js';
import { meteredCompletion } from '../lib/quota.js';
import { parseOilPrice } from '../lib/briefing.js';
import { getOilPriceCached } from '../lib/oil-price-cache.js';
import { decodeBase64Image } from './media.js';
import { checkRecognizeBoundary } from '../lib/ai-boundary.js';
import {
  PRICE_SOURCES,
  PriceError,
  buildPriceRecognizeMessages,
  countUnreadPriceAlerts,
  deletePriceRecord,
  ensurePriceSchema,
  enrichProductLink,
  getLocalHistoryByBarcode,
  getPriceItem,
  listPriceAlerts,
  listPriceItems,
  markAllPriceAlertsRead,
  markPriceAlertRead,
  migrateWishlistHistories,
  normalizeBarcode,
  normalizePriceSource,
  normalizeRecognizedPrice,
  parseOptionalTargetPrice,
  parseProductLinkText,
  recordPrice,
  unreadAlertCountByItem,
  type PriceSource,
} from '../lib/price-tracker.js';

function toHttpError(err: unknown): unknown {
  if (err instanceof PriceError) return new HttpError(err.statusCode, err.code, err.message);
  return err;
}

const recordBodySchema = z.object({
  item_id: z.string().trim().min(1).max(120).optional(),
  barcode: z.union([z.string(), z.number()]).optional(),
  price: z.union([z.number(), z.string()]).optional(),
  source: z.string().trim().max(20).optional(),
  note: z.string().max(200).optional(),
  at: z.union([z.string(), z.number()]).optional(),
});

const patchBodySchema = z
  .object({
    title: z.string().trim().min(1).max(120).optional(),
    barcode: z.union([z.string(), z.number(), z.null()]).optional(),
    target_price: z.union([z.number(), z.string(), z.null()]).optional(),
    clear_target: z.boolean().optional(),
    price_source: z.union([z.enum(PRICE_SOURCES), z.null()]).optional(),
    // v1.8.1 链接驱动追价：商品原链接 / 封面图（≤2000 字，null 或空串清空）
    product_url: z.union([z.string().trim().max(2000, '商品链接最多 2000 字'), z.null()]).optional(),
    image_url: z.union([z.string().trim().max(2000, '图片链接最多 2000 字'), z.null()]).optional(),
  })
  .strict();

const parseLinkBodySchema = z.object({
  text: z.string().trim().min(1, '分享文案不能为空').max(4000, '分享文案最多 4000 字'),
});

const deleteQuerySchema = z.object({
  index: z.coerce.number().int().nonnegative().optional(),
  at: z.string().min(1).max(80).optional(),
  price: z.coerce.number().positive().optional(),
});

const alertsQuerySchema = z.object({
  unread: z.union([z.literal('1'), z.literal('true'), z.literal('0'), z.literal('false')]).optional(),
  limit: z.coerce.number().int().positive().max(200).optional(),
});

const recognizeBodySchema = z.object({
  image_base64: z.string().min(16),
  mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
  /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
  ocr_hint: z.string().max(20000).optional(),
});

/** v1.9 独立油价接口查询参数（province/city 均可选；refresh=1/true 跳过新鲜缓存） */
const oilQuerySchema = z.object({
  province: z.string().trim().max(40, '省份最多 40 字').optional(),
  city: z.string().trim().max(40, '城市最多 40 字').optional(),
  refresh: z.union([z.literal('1'), z.literal('true'), z.literal('0'), z.literal('false')]).optional(),
});

export async function registerPriceRoutes(app: FastifyInstance): Promise<void> {
  // 幂等确保 price_alerts 存在（旧库也能直接用）
  try {
    ensurePriceSchema(getDb());
  } catch (err) {
    app.log.warn({ err }, '[prices] ensurePriceSchema failed');
  }

  // v1.9 独立油价接口：GET /api/prices/oil?province=四川&city=成都[&refresh=1]
  // 与每日简报共用 30 分钟服务端缓存；上游实时源全部失败时返回静态兜底参考价（stale=true，非实时）；
  // 地区无法识别/解析失败时也返回 HTTP 200 + ok:false（客户端展示「油价暂未获取 · 点此重试」）。
  app.get('/api/prices/oil', async (req) => {
    const parsed = oilQuerySchema.safeParse(req.query ?? {});
    if (!parsed.success) {
      return {
        ok: false,
        oil: null,
        cached: false,
        stale: false,
        province: '',
        city: '',
        updated_at: null,
        error: `查询参数不合法：${parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; ')}`,
      };
    }
    const q = parsed.data;
    const provinceInput = q.province?.trim() || '';
    const cityInput = q.city?.trim() || '';
    const result = await getOilPriceCached({
      province: provinceInput || undefined,
      city: cityInput || undefined,
      refresh: q.refresh === '1' || q.refresh === 'true',
    });

    if (!result.ok || !result.oil) {
      return {
        ok: false,
        oil: null,
        cached: result.cached,
        stale: result.stale,
        province: result.province,
        city: result.city,
        updated_at: result.updated_at ?? null,
        error: result.error ?? '油价暂未获取',
      };
    }

    try {
      const regionLabel = [result.province, result.city].filter(Boolean).join(' ') || result.province;
      const oil = parseOilPrice(
        result.oil,
        { province: result.province, city: result.city },
        regionLabel || undefined,
        new Date(),
      );
      return {
        ok: true,
        oil,
        cached: result.cached,
        stale: result.stale || oil.oil_stale,
        province: result.province,
        city: result.city,
        updated_at: oil.oil_updated_at ?? result.updated_at ?? null,
        ...(result.error ? { error: result.error } : {}),
      };
    } catch (err) {
      req.log.warn({ err: err instanceof Error ? err.message : String(err) }, '[prices] oil parse failed');
      return {
        ok: false,
        oil: null,
        cached: result.cached,
        stale: result.stale,
        province: result.province,
        city: result.city,
        updated_at: result.updated_at ?? null,
        error: `油价解析失败：${err instanceof Error ? err.message : String(err)}`,
      };
    }
  });

  app.get('/api/prices/items', async (req) => {
    const db = getDb();
    ensurePriceSchema(db);
    const items = listPriceItems(db, req.member.id);
    const unread = unreadAlertCountByItem(db, req.member.id);
    return { items, unread_alerts: countUnreadPriceAlerts(db, req.member.id), unread_by_item: unread };
  });

  app.get('/api/prices/items/:id', async (req) => {
    const { id } = req.params as { id: string };
    const item = getPriceItem(getDb(), req.member.id, id);
    if (!item) throw new HttpError(404, 'item_not_found', '心愿条目不存在');
    return { item };
  });

  app.patch('/api/prices/items/:id', async (req) => {
    const { id } = req.params as { id: string };
    const parsed = patchBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
    }
    const body = parsed.data;
    const db = getDb();
    const existing = getPriceItem(db, req.member.id, id);
    if (!existing) throw new HttpError(404, 'item_not_found', '心愿条目不存在');

    const sets: string[] = [];
    const vals: unknown[] = [];
    if (body.title !== undefined) {
      sets.push('title = ?');
      vals.push(body.title);
    }
    if (body.barcode !== undefined) {
      if (body.barcode === null || String(body.barcode).trim() === '') {
        sets.push('barcode = NULL');
      } else {
        const bc = normalizeBarcode(String(body.barcode));
        if (!bc) throw new HttpError(400, 'invalid_barcode', '条码格式不合法（4-32 位字母数字）');
        sets.push('barcode = ?');
        vals.push(bc);
      }
    }
    if (body.clear_target === true || (body.target_price === null && body.clear_target !== false)) {
      sets.push('target_price = NULL');
    } else if (body.target_price !== undefined) {
      const t = parseOptionalTargetPrice(body.target_price);
      if (t === undefined || t === null) throw new HttpError(400, 'invalid_target_price', '目标价必须是大于 0 的有效金额');
      sets.push('target_price = ?');
      vals.push(t);
    }
    if (body.price_source !== undefined) {
      sets.push('price_source = ?');
      vals.push(body.price_source === null ? null : normalizePriceSource(body.price_source));
    }
    if (body.product_url !== undefined) {
      if (body.product_url === null || body.product_url.trim() === '') {
        sets.push('product_url = NULL');
      } else {
        sets.push('product_url = ?');
        vals.push(body.product_url.trim());
      }
    }
    if (body.image_url !== undefined) {
      if (body.image_url === null || body.image_url.trim() === '') {
        sets.push('image_url = NULL');
      } else {
        sets.push('image_url = ?');
        vals.push(body.image_url.trim());
      }
    }
    if (sets.length === 0) throw new HttpError(400, 'empty_patch', '没有需要更新的字段');

    const ts = nowIso();
    try {
      db.prepare(
        `UPDATE wishlist_items SET ${sets.join(', ')}, updated_at = ?, change_seq = COALESCE(change_seq, 0) + 1
         WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
      ).run(...vals, ts, id, req.member.id);
    } catch (err) {
      // 不把底层 SQLite 约束错误文本透传给客户端（只回固定文案，细节进日志）
      req.log.warn({ err: err instanceof Error ? err.message : String(err), itemId: id }, '[prices] patch failed');
      throw new HttpError(400, 'patch_failed', '更新失败，请稍后重试');
    }
    return { item: getPriceItem(db, req.member.id, id), idempotent: true };
  });

  // v1.8.1 链接驱动追价：解析粘贴的分享文案/URL（平台/标题/价格/封面图；公开网页失败优雅降级）
  app.post('/api/prices/parse-link', async (req) => {
    const parsed = parseLinkBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues[0]?.message ?? '请求参数不合法');
    }
    const base = parseProductLinkText(parsed.data.text);
    return enrichProductLink(base);
  });

  app.post('/api/prices/record', async (req, reply) => {
    const parsed = recordBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues.map((i) => `${i.path.join('.')}: ${i.message}`).join('; '));
    }
    const b = parsed.data;
    try {
      const result = recordPrice(getDb(), req.member.id, {
        itemId: b.item_id,
        barcode: b.barcode === undefined ? undefined : String(b.barcode),
        price: b.price,
        source: b.source,
        note: b.note,
        at: b.at,
      });
      reply.code(201);
      return { ok: true, ...result };
    } catch (err) {
      throw toHttpError(err);
    }
  });

  app.get('/api/prices/items/:id/history', async (req) => {
    const { id } = req.params as { id: string };
    const item = getPriceItem(getDb(), req.member.id, id);
    if (!item) throw new HttpError(404, 'item_not_found', '心愿条目不存在');
    return { item_id: id, ...item.stats };
  });

  app.delete('/api/prices/items/:id/history', async (req) => {
    const { id } = req.params as { id: string };
    const q = deleteQuerySchema.safeParse(req.query ?? {});
    if (!q.success) throw new HttpError(400, 'invalid_query', '删除参数不合法');
    try {
      const result = deletePriceRecord(getDb(), req.member.id, id, {
        index: q.data.index,
        at: q.data.at,
        price: q.data.price,
      });
      return { ok: true, ...result };
    } catch (err) {
      throw toHttpError(err);
    }
  });

  app.get('/api/prices/barcode/:barcode', async (req) => {
    const { barcode } = req.params as { barcode: string };
    try {
      return { ok: true, ...getLocalHistoryByBarcode(getDb(), req.member.id, barcode) };
    } catch (err) {
      throw toHttpError(err);
    }
  });

  app.get('/api/prices/alerts', async (req) => {
    const q = alertsQuerySchema.safeParse(req.query ?? {});
    if (!q.success) throw new HttpError(400, 'invalid_query', '查询参数不合法');
    const db = getDb();
    const alerts = listPriceAlerts(db, req.member.id, {
      unreadOnly: q.data.unread === '1' || q.data.unread === 'true',
      limit: q.data.limit,
    });
    return { alerts, unread: countUnreadPriceAlerts(db, req.member.id) };
  });

  app.post('/api/prices/alerts/read-all', async (req) => {
    const updated = markAllPriceAlertsRead(getDb(), req.member.id);
    return { ok: true, updated };
  });

  app.post('/api/prices/alerts/:id/read', async (req) => {
    const { id } = req.params as { id: string };
    const alert = markPriceAlertRead(getDb(), req.member.id, id);
    if (!alert) throw new HttpError(404, 'alert_not_found', '提醒不存在');
    return { ok: true, alert };
  });

  // 旧格式价史 → 新格式（仅规范化当前成员自己的条目；幂等；返回处理数量）
  app.post('/api/prices/migrate-history', async (req) => {
    const result = migrateWishlistHistories(getDb(), req.member.id);
    return { ok: true, ...result };
  });

  // 截图识价：只识别并返回字段（不扣款/不落库），由客户端确认后调用 /api/prices/record。
  app.post('/api/prices/recognize', async (req) => {
    const parsed = recognizeBodySchema.safeParse(req.body ?? {});
    if (!parsed.success) {
      throw new HttpError(400, 'invalid_body', parsed.error.issues[0]?.message ?? '请求参数不合法');
    }
    // §2 发送前数据边界：价签/小票识图为允许型固定 kind=receipt，对可选 OCR 提示做敏感文本拦截，
    // 命中时在调用模型前直接 403（服务端无法独立 OCR 验证图片像素内容）。
    const boundary = checkRecognizeBoundary('receipt', parsed.data.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可识图');
    }
    const { image_base64, mime } = parsed.data;
    decodeBase64Image(image_base64);
    const cleanB64 = image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const normalizedMime = mime === 'image/jpg' ? 'image/jpeg' : mime;
    const messages = buildPriceRecognizeMessages(`data:${normalizedMime};base64,${cleanB64}`);

    let llmRes: LlmResult;
    let parsedJson: Record<string, unknown>;
    try {
      llmRes = await meteredCompletion(req.member.id, 'form-image', messages as never, {
        temperature: 0.1,
        maxTokens: 900,
        jsonMode: true,
        timeoutMs: 75_000,
      });
      parsedJson = extractJsonObject<Record<string, unknown>>(llmRes.content);
    } catch (err) {
      if (err instanceof HttpError && err.statusCode === 429) throw err;
      req.log.warn({ err: err instanceof Error ? err.message : String(err) }, '[prices] recognize failed');
      throw new HttpError(502, 'recognize_failed', '截图识价失败，请换一张更清晰的图片或手动填写价格');
    }

    const fields = normalizeRecognizedPrice(parsedJson);
    let localMatches: unknown[] = [];
    if (fields.barcode) {
      try {
        localMatches = getLocalHistoryByBarcode(getDb(), req.member.id, fields.barcode).items;
      } catch {
        localMatches = [];
      }
    }
    return {
      ok: true,
      fields,
      warnings: fields.price === undefined ? ['未能从图片中识别出明确价格，请手动填写'] : [],
      ...(fields.barcode ? { local_matches: localMatches } : {}),
      model: llmRes.model,
      usage: llmRes.usage,
    };
  });

  // 保留变量被使用（类型层面提示 PRICE_SOURCES 的来源）
  void (PRICE_SOURCES as readonly PriceSource[]);
}
