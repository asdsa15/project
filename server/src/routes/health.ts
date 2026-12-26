/**
 * 健康数据路由（LifeOS v1.6 · C 手环/健康接入）：
 *   GET  /api/health/daily      范围查询（from/to 或 to+days；只返回真实存在的行，缺失日不补零）
 *   GET  /api/health/latest     最新一条健康记录（可按 on_or_before 截断）
 *   POST /api/health/records    手动补录 / 截图确认后的保存（source: manual | screenshot_ai，走优先级 upsert）
 *   POST /api/health/import     CSV 导入（华为运动健康/通用列名，返回统计与跳过原因）
 *   POST /api/health/recognize  截图 AI 识图（调用现有视觉大模型，只提取 5 个字段，不写库）
 *
 * 鉴权由 app.ts 全局钩子完成（req.member）；daily_metrics 为 private 资源，仅本人可见可写：
 * 任何请求显式携带他人的 owner_id / member_id 一律 403，不泄露他人数据是否存在。
 */
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { isLlmConfigured } from '../lib/llm.js';
import { checkRecognizeBoundary } from '../lib/ai-boundary.js';
import {
  HEALTH_METRIC_LIMITS,
  HealthCsvError,
  addDaysYmd,
  diffDaysYmd,
  getLatestHealthDay,
  healthSourceLabel,
  importHealthCsv,
  isValidYmd,
  listHealthDays,
  normalizeDate,
  normalizeTimestampIso,
  recognizeHealthFromImage,
  todayYmd,
  upsertHealthRecord,
  validateRawHealthRecord,
  type HealthDay,
  type HealthRecordInput,
  type HealthSource,
} from '../lib/health.js';
import { decodeBase64Image } from './media.js';

const MAX_RANGE_DAYS = 366;
const MAX_CSV_BYTES = 8 * 1024 * 1024;

const OwnerQuery = z.object({
  owner_id: z.string().min(1).max(120).optional(),
  member_id: z.string().min(1).max(120).optional(),
});

function assertOwnership(req: { query?: unknown }, memberId: string, body?: Record<string, unknown>): void {
  const q = (req.query ?? {}) as Record<string, unknown>;
  for (const declared of [q['owner_id'], q['member_id'], body?.['owner_id'], body?.['member_id']]) {
    if (typeof declared === 'string' && declared.trim() !== '' && declared !== memberId) {
      throw new HttpError(403, 'forbidden', '只能访问自己的健康数据（daily_metrics 为私有资源，按成员隔离）');
    }
  }
}

const DailyQuery = OwnerQuery.extend({
  from: z.string().max(40).optional(),
  to: z.string().max(40).optional(),
  days: z.coerce.number().int().min(1).max(MAX_RANGE_DAYS).optional(),
});

const LatestQuery = OwnerQuery.extend({
  on_or_before: z.string().max(40).optional(),
});

const RecordBody = OwnerQuery.extend({
  date: z.string().max(40).optional(),
  metric_date: z.string().max(40).optional(),
  steps: z.number().nullable().optional(),
  resting_hr: z.number().nullable().optional(),
  sleep_score: z.number().nullable().optional(),
  sleep_minutes: z.number().nullable().optional(),
  source: z.enum(['manual', 'screenshot_ai']).optional(),
  source_device: z.string().max(120).nullable().optional(),
  recorded_at: z.string().max(64).nullable().optional(),
});

const ImportBody = OwnerQuery.extend({
  csv: z.string(),
  filename: z.string().max(200).optional(),
  device: z.string().max(120).optional(),
});

const RecognizeBody = OwnerQuery.extend({
  image_base64: z.string().min(16),
  mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
  /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
  ocr_hint: z.string().max(20000).optional(),
});

function badBody(issues: Array<{ path: Array<string | number>; message: string }>): HttpError {
  return new HttpError(
    400,
    'invalid_body',
    issues.map((i) => `${i.path.join('.') || 'body'}: ${i.message}`).join('; ') || '请求参数不合法',
  );
}

export function registerHealthRoutes(app: FastifyInstance): void {
  // 范围查询：只返回真实存在且有健康指标的行（缺失日不补零）
  app.get('/api/health/daily', async (req) => {
    assertOwnership(req, req.member.id);
    const parsed = DailyQuery.safeParse(req.query ?? {});
    if (!parsed.success) throw badBody(parsed.error.issues);
    const q = parsed.data;
    const today = todayYmd();

    let to = q.to ?? today;
    if (!isValidYmd(to)) throw new HttpError(400, 'invalid_date', 'to 需为 YYYY-MM-DD 格式的有效日期');
    let from: string;
    if (q.from !== undefined) {
      if (!isValidYmd(q.from)) throw new HttpError(400, 'invalid_date', 'from 需为 YYYY-MM-DD 格式的有效日期');
      from = q.from;
    } else {
      from = addDaysYmd(to, -((q.days ?? 7) - 1));
    }
    if (from > to) throw new HttpError(400, 'invalid_range', 'from 不能晚于 to');
    if (diffDaysYmd(from, to) > MAX_RANGE_DAYS) {
      throw new HttpError(400, 'range_too_large', `查询范围最长 ${MAX_RANGE_DAYS + 1} 天，请缩小 from/to`);
    }
    const days = listHealthDays(getDb(), req.member.id, from, to);
    return { from, to, count: days.length, days, llm_configured: isLlmConfigured() };
  });

  app.get('/api/health/latest', async (req) => {
    assertOwnership(req, req.member.id);
    const parsed = LatestQuery.safeParse(req.query ?? {});
    if (!parsed.success) throw badBody(parsed.error.issues);
    const onOrBefore = parsed.data.on_or_before;
    if (onOrBefore !== undefined && !isValidYmd(onOrBefore)) {
      throw new HttpError(400, 'invalid_date', 'on_or_before 需为 YYYY-MM-DD 格式的有效日期');
    }
    const latest = getLatestHealthDay(getDb(), req.member.id, onOrBefore);
    return { latest, llm_configured: isLlmConfigured() };
  });

  // 手动补录 / 截图识图确认后保存：服务端强制归属当前成员，按来源优先级 upsert
  app.post('/api/health/records', async (req) => {
    const parsed = RecordBody.safeParse(req.body ?? {});
    if (!parsed.success) throw badBody(parsed.error.issues);
    const b = parsed.data;
    assertOwnership(req, req.member.id, b as Record<string, unknown>);

    const dateRaw = b.date ?? b.metric_date ?? '';
    const today = todayYmd();
    const checked = validateRawHealthRecord({
      date: dateRaw,
      steps: b.steps ?? undefined,
      resting_hr: b.resting_hr ?? undefined,
      sleep_score: b.sleep_score ?? undefined,
      sleep_minutes: b.sleep_minutes ?? undefined,
    });
    if (!checked.record) {
      throw new HttpError(400, 'invalid_metric', checked.errors.join('；'));
    }
    const date = normalizeDate(dateRaw, { today });
    if (!date || checked.record.date !== date) {
      throw new HttpError(400, 'invalid_date', 'date 需为有效日期（YYYY-MM-DD，也支持 YYYY/M/D 等格式）');
    }

    let recordedAt: string | null = null;
    if (b.recorded_at !== undefined && b.recorded_at !== null && b.recorded_at.trim() !== '') {
      recordedAt = normalizeTimestampIso(b.recorded_at);
      if (!recordedAt) throw new HttpError(400, 'invalid_recorded_at', 'recorded_at 需为有效的日期时间');
    }
    const source: HealthSource = b.source ?? 'manual';
    const device = b.source_device !== undefined && b.source_device !== null && b.source_device.trim() !== ''
      ? b.source_device.trim().slice(0, 120)
      : null;

    const input: HealthRecordInput = {
      date,
      steps: checked.record.steps,
      resting_hr: checked.record.resting_hr,
      sleep_score: checked.record.sleep_score,
      sleep_minutes: checked.record.sleep_minutes,
      source,
      source_device: device,
      recorded_at: recordedAt,
    };
    const db = getDb();
    const outcome = upsertHealthRecord(db, req.member.id, input);
    const day: HealthDay | null = listHealthDays(db, req.member.id, date, date)[0] ?? null;
    return { outcome, day };
  });

  // CSV 导入：返回逐行统计与跳过原因
  app.post('/api/health/import', { bodyLimit: MAX_CSV_BYTES }, async (req) => {
    const parsed = ImportBody.safeParse(req.body ?? {});
    if (!parsed.success) throw badBody(parsed.error.issues);
    const b = parsed.data;
    assertOwnership(req, req.member.id, b as Record<string, unknown>);
    if (b.csv.replace(/^\uFEFF/, '').trim() === '') {
      throw new HttpError(400, 'invalid_csv', 'CSV 内容为空');
    }
    const device = (b.device ?? b.filename ?? '').trim() || undefined;
    try {
      const summary = importHealthCsv(getDb(), req.member.id, b.csv, { device });
      return { ...summary, source_label: healthSourceLabel('csv_import') };
    } catch (err) {
      if (err instanceof HealthCsvError) throw new HttpError(400, 'invalid_csv', err.message);
      throw err;
    }
  });

  // 截图 AI 识图：只提取、不落库；失败/未配置大模型时给出可降级提示
  app.post('/api/health/recognize', async (req) => {
    const parsed = RecognizeBody.safeParse(req.body ?? {});
    if (!parsed.success) throw badBody(parsed.error.issues);
    const b = parsed.data;
    assertOwnership(req, req.member.id, b as Record<string, unknown>);

    // §2 发送前数据边界：固定 kind=health（与客户端本机 OCR 预检的声明一致），
    // 并对可选的端侧 OCR 提示做敏感文本拦截；命中时在调用模型前直接 403。
    // 残留风险：服务端无法独立 OCR 验证图片像素内容，提示文本由客户端提供，仅作不可信输入检查。
    const boundary = checkRecognizeBoundary('health', b.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '服务端尚未配置大模型密钥，暂不可识图；可手动补录或导入 CSV');
    }

    // 校验图片非空且不超过 2MB；不落盘。失败由 decodeBase64Image 抛 400/413
    decodeBase64Image(b.image_base64);
    const cleanB64 = b.image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const normalizedMime = b.mime === 'image/jpg' ? 'image/jpeg' : b.mime;
    const dataUrl = `data:${normalizedMime};base64,${cleanB64}`;

    try {
      const result = await recognizeHealthFromImage(dataUrl, req.member.id, todayYmd());
      return { ...result, llm_configured: true };
    } catch (err) {
      if (err instanceof HttpError) throw err;
      req.log.warn({ err: err instanceof Error ? err.message : String(err) }, 'health recognize failed');
      throw new HttpError(502, 'recognize_failed', '图片识别失败，请换一张更清晰的截图，或手动补录/导入 CSV');
    }
  });

  // 字段说明（供前端/调试查看，不含任何个人数据）
  app.get('/api/health/meta', async () => ({
    metrics: Object.entries(HEALTH_METRIC_LIMITS).map(([key, v]) => ({ key, ...v })),
    sources: [
      { source: 'huawei_health', label: healthSourceLabel('huawei_health'), priority: 60, available: false },
      { source: 'health_connect', label: healthSourceLabel('health_connect'), priority: 50, available: false },
      { source: 'csv_import', label: healthSourceLabel('csv_import'), priority: 40, available: true },
      { source: 'screenshot_ai', label: healthSourceLabel('screenshot_ai'), priority: 30, available: isLlmConfigured() },
      { source: 'auto', label: healthSourceLabel('auto'), priority: 20, available: true },
      { source: 'manual', label: healthSourceLabel('manual'), priority: 10, available: true },
    ],
    llm_configured: isLlmConfigured(),
    sdk_sync: false,
  }));
}
