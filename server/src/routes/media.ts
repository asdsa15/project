import { meteredCompletion } from '../lib/quota.js';
/**
 * 图片上传与多模态识图记账路由：
 *  - POST /api/uploads                    接收客户端压缩后的图片写入独立文件卷 /data/uploads/（绝不塞进 SQLite）
 *  - GET  /api/uploads/:filename          鉴权 + 对象级授权后流式返回图片（private, no-store）
 *  - POST /api/transactions/recognize-image 调用日日新 sensenova-6.9-flash 多模态识图，自动提取小票/账单截图信息
 */
import type { FastifyInstance } from 'fastify';
import { createHash, randomUUID } from 'node:crypto';
import { createReadStream, existsSync, mkdirSync, statSync, writeFileSync } from 'node:fs';
import { basename, dirname, join, resolve, sep } from 'node:path';
import { z } from 'zod';
import { env } from '../config.js';
import { getDb } from '../db/index.js';
import { extractJsonObject, isLlmConfigured } from '../lib/llm.js';
import { HttpError } from '../lib/sync.js';
import { checkRecognizeBoundary } from '../lib/ai-boundary.js';
import { decideUploadAccess, isValidUploadFilename, recordUploadOwner } from '../lib/upload-access.js';

const MAX_IMAGE_BYTES = 2 * 1024 * 1024; // 2MB 上限（客户端已压至 ~100KB）
const MIME_TO_EXT: Record<string, string> = {
  'image/jpeg': 'jpg',
  'image/jpg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
};
const EXT_TO_MIME: Record<string, string> = {
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  webp: 'image/webp',
};

export function getUploadsDir(): string {
  // 与备份配置对齐（§13.1 V2）：LIFEOS_UPLOADS_DIR > UPLOAD_DIR（旧名）> 数据库同级 uploads。
  // 运行时读取 process.env，便于脚本/测试把数据指到隔离临时目录。
  const envUploads = (process.env['LIFEOS_UPLOADS_DIR'] || process.env['UPLOAD_DIR'] || '').trim();
  let dir: string;
  if (envUploads) {
    dir = resolve(envUploads);
  } else {
    const rawDb = (process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim();
    dir = join(dirname(resolve(rawDb)), 'uploads');
  }
  mkdirSync(dir, { recursive: true });
  return dir;
}

/** LifeOS 1.5.1 家庭相册照片上限 5MB（与旧 /api/uploads 的 2MB 上限相互独立）。 */
export const MAX_PHOTO_BYTES = 5 * 1024 * 1024;
/** 5MB 图片经 base64 约 7MB；路由级 bodyLimit 设为 10MB，让 5~7.5MB 的图也能到达路由并返回统一的 413 photo_too_large（而非框架层超限）。 */
export const PHOTO_BODY_LIMIT = 10 * 1024 * 1024;

function decodeBase64Photo(raw: string): Buffer {
  const cleaned = raw.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
  if (cleaned === '') {
    throw new HttpError(400, 'invalid_image', '图片数据为空');
  }
  const buf = Buffer.from(cleaned, 'base64');
  if (buf.length === 0) {
    throw new HttpError(400, 'invalid_image', '图片数据为空');
  }
  if (buf.length > MAX_PHOTO_BYTES) {
    throw new HttpError(413, 'photo_too_large', '照片超过 5MB 上限');
  }
  return buf;
}

export function decodeBase64Image(raw: string): Buffer {
  const cleaned = raw.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
  const buf = Buffer.from(cleaned, 'base64');
  if (buf.length === 0) {
    throw new HttpError(400, 'invalid_image', '图片数据为空');
  }
  if (buf.length > MAX_IMAGE_BYTES) {
    throw new HttpError(413, 'image_too_large', '图片超过 2MB 上限，请先压缩');
  }
  return buf;
}

export async function registerMediaRoutes(app: FastifyInstance): Promise<void> {
  app.post('/api/uploads', async (req, reply) => {
    const body = z
      .object({
        image_base64: z.string().min(16),
        mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
      })
      .safeParse(req.body);
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.message);
    }

    const buf = decodeBase64Image(body.data.image_base64);
    const ext = MIME_TO_EXT[body.data.mime] ?? 'jpg';
    const filename = `${randomUUID()}.${ext}`;
    const target = join(getUploadsDir(), filename);
    writeFileSync(target, buf);
    recordUploadOwner(getDb(), filename, req.member.id);

    reply.code(201);
    return {
      filename,
      url: `/api/uploads/${filename}`,
      size: buf.length,
    };
  });

  app.get('/api/uploads/:filename', async (req, reply) => {
    const { filename } = req.params as { filename: string };
    // 路径穿越防护：只接受纯 basename + 既有文件名白名单；解析后的目标必须仍位于 uploads 目录内
    if (!isValidUploadFilename(filename) || basename(filename) !== filename) {
      throw new HttpError(400, 'invalid_filename', '非法文件名');
    }
    const uploadsDir = resolve(getUploadsDir());
    const target = resolve(uploadsDir, filename);
    if (dirname(target) !== uploadsDir && !target.startsWith(uploadsDir + sep)) {
      throw new HttpError(400, 'invalid_filename', '非法文件名');
    }
    // 对象级授权（P0）：上传者本人 / 引用该文件的业务对象对当前成员可见；否则一律按不存在处理（不泄露存在性）
    const access = decideUploadAccess(getDb(), { id: req.member.id, role: req.member.role }, filename);
    if (!access.allowed || !existsSync(target)) {
      throw new HttpError(404, 'not_found', '图片不存在');
    }
    const ext = filename.split('.').pop()?.toLowerCase() ?? 'jpg';
    let fileStat: ReturnType<typeof statSync>;
    try {
      fileStat = statSync(target);
    } catch {
      throw new HttpError(404, 'not_found', '图片不存在');
    }
    // v1.8.1 O7：强 ETag（size + mtime + filename）；每次请求仍必须先通过对象级鉴权（撤权立即 404）。
    // 授权通过且文件未变更 → 304 零流量复用；Cache-Control private, no-cache 禁止共享缓存与未校验复用。
    const etag = `"${createHash('sha256').update(`${fileStat.size}:${fileStat.mtimeMs}:${filename}`).digest('hex')}"`;
    reply.header('Content-Type', EXT_TO_MIME[ext] ?? 'application/octet-stream');
    reply.header('Cache-Control', 'private, no-cache');
    reply.header('Vary', 'X-API-Key');
    reply.header('ETag', etag);
    const inm = req.headers['if-none-match'];
    if (typeof inm === 'string' && inm.split(',').some((part) => {
      const token = part.trim();
      return token === etag || token === `W/${etag}`;
    })) {
      return reply.code(304).send();
    }
    reply.header('Content-Length', String(fileStat.size));
    return reply.send(createReadStream(target));
  });

  // LifeOS 1.5.1：家庭相册上传（≤5MB；jpg/jpeg/png/webp；落盘与旧 /api/uploads 同一 uploads 目录，返回同形 GET 地址）
  app.post('/api/uploads/photo', { bodyLimit: PHOTO_BODY_LIMIT }, async (req, reply) => {
    const body = z
      .object({
        image_base64: z.string().min(1),
        mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']),
      })
      .safeParse(req.body);
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', 'mime 仅支持 image/jpeg、image/jpg、image/png、image/webp，且 image_base64 不能为空');
    }

    const buf = decodeBase64Photo(body.data.image_base64);
    const ext = MIME_TO_EXT[body.data.mime] ?? 'jpg';
    const filename = `${randomUUID()}.${ext}`;
    const target = join(getUploadsDir(), filename);
    writeFileSync(target, buf);
    recordUploadOwner(getDb(), filename, req.member.id);

    reply.code(201);
    return {
      filename,
      url: `/api/uploads/${filename}`,
      size: buf.length,
    };
  });

  app.post('/api/transactions/recognize-image', async (req) => {
    const body = z
      .object({
        image_base64: z.string().min(16),
        mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
        /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
        ocr_hint: z.string().max(20000).optional(),
      })
      .safeParse(req.body);
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.message);
    }

    // §2 发送前数据边界：小票/账单识别为允许型固定 kind=receipt，对可选 OCR 提示做敏感文本拦截，
    // 命中时在调用模型前直接 403（服务端无法独立 OCR 验证图片像素内容）。
    const boundary = checkRecognizeBoundary('receipt', body.data.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '未配置大模型 API Key，无法识图记账');
    }

    // 校验合法大小，但不落盘，节省服务器磁盘空间
    decodeBase64Image(body.data.image_base64);
    const cleanB64 = body.data.image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const dataUrl = `data:${body.data.mime};base64,${cleanB64}`;

    const llmRes = await meteredCompletion(req.member.id, 'payment-image',
      [
        {
          role: 'system',
          content:
            '你是记账小票与支付截图识别助手。请从图片中提取消费或收款信息，严格返回一个 JSON 对象（不要额外解释）：\n' +
            '{\n' +
            '  "amount": 38.5,\n' +
            '  "type": "expense 或 income",\n' +
            '  "category": "餐饮/交通/购物/日用/娱乐/医疗/住房/工资/其他 之一",\n' +
            '  "note": "商户名或商品简要说明（≤25字）",\n' +
            '  "occurred_at": "YYYY-MM-DDTHH:mm:ss.000Z（若图中有时间则按图提取，否则留空字符串）"\n' +
            '}',
        },
        {
          role: 'user',
          content: [
            { type: 'text', text: '请识别这张账单/小票图片，提取记账字段。' },
            { type: 'image_url', image_url: { url: dataUrl } },
          ],
        },
      ],
      { temperature: 0.1, maxTokens: 400, jsonMode: true },
    );

    const parsed = extractJsonObject<{
      amount?: number | string;
      type?: string;
      category?: string;
      note?: string;
      occurred_at?: string;
    }>(llmRes.content);

    const amount = Number(parsed.amount);
    return {
      amount: Number.isFinite(amount) && amount > 0 ? amount : 0,
      type: parsed.type === 'income' ? 'income' : 'expense',
      category: parsed.category || '其他',
      note: parsed.note || '',
      occurred_at: parsed.occurred_at || new Date().toISOString(),
      model: llmRes.model,
      usage: llmRes.usage,
    };
  });

  // 课表截图多模态 AI 识别导入（图片不落盘，仅返回结构化课程数组供前端确认批量导入）
  app.post('/api/courses/recognize-image', async (req) => {
    const body = z
      .object({
        image_base64: z.string().min(16),
        mime: z.enum(['image/jpeg', 'image/jpg', 'image/png', 'image/webp']).default('image/jpeg'),
        /** 端侧 OCR 预提取文本（仅作为不可信提示参与发送前边界检查，不进入提示词） */
        ocr_hint: z.string().max(20000).optional(),
      })
      .safeParse(req.body);
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', body.error.message);
    }

    // §2 发送前数据边界：课表截图为允许型固定 kind=timetable，对可选 OCR 提示做敏感文本拦截，
    // 命中时在调用模型前直接 403（服务端无法独立 OCR 验证图片像素内容）。
    const boundary = checkRecognizeBoundary('timetable', body.data.ocr_hint);
    if (boundary.blocked) {
      throw new HttpError(403, boundary.reasonCode ?? 'boundary_blocked', boundary.reason ?? '受限内容禁止上传云端识别');
    }
    if (!isLlmConfigured()) {
      throw new HttpError(503, 'llm_not_configured', '未配置大模型 API Key，无法识别课表图片');
    }

    decodeBase64Image(body.data.image_base64);
    const cleanB64 = body.data.image_base64.replace(/^data:image\/[a-zA-Z0-9.+-]+;base64,/, '').trim();
    const dataUrl = `data:${body.data.mime};base64,${cleanB64}`;

    const llmRes = await meteredCompletion(req.member.id, 'course-image',
      [
        {
          role: 'system',
          content:
            '你是大学/中学课程表图片识别专家。请仔细阅读课表网格中的每一门课程（注意星期列、节次行、教室、教师、周次及单双周），严格返回一个合法 JSON 对象（不要额外解释）：\n' +
            '{\n' +
            '  "courses": [\n' +
            '    {\n' +
            '      "name": "课程名",\n' +
            '      "teacher": "任课老师（无则空字符串）",\n' +
            '      "location": "教室地点（无则空字符串）",\n' +
            '      "weekday": 1,\n' +
            '      "start_period": 1,\n' +
            '      "end_period": 2,\n' +
            '      "start_week": 1,\n' +
            '      "end_week": 16,\n' +
            '      "parity": "all 或 odd 或 even"\n' +
            '    }\n' +
            '  ]\n' +
            '}\n' +
            '规则：weekday 为 1(周一)~7(周日)；节次必须为正整数且 end_period >= start_period；同一课程在一周多天上课请拆成多条记录。',
        },
        {
          role: 'user',
          content: [
            { type: 'text', text: '请识别这张课程表图片中的所有课程并输出 JSON。' },
            { type: 'image_url', image_url: { url: dataUrl } },
          ],
        },
      ],
      { temperature: 0.1, maxTokens: 3200, jsonMode: true, timeoutMs: 75_000 },
    );

    const parsed = extractJsonObject<{ courses?: Array<Record<string, unknown>> }>(llmRes.content);
    const rawList = Array.isArray(parsed.courses) ? parsed.courses : [];
    const courses = rawList
      .map((c) => {
        const name = String(c['name'] ?? '').trim();
        const weekday = Math.min(7, Math.max(1, Number(c['weekday']) || 1));
        const sp = Math.max(1, Math.min(12, Number(c['start_period']) || 1));
        const ep = Math.max(sp, Math.min(12, Number(c['end_period']) || sp));
        const sw = Math.max(1, Number(c['start_week']) || 1);
        const ew = Math.max(sw, Number(c['end_week']) || 18);
        const p = String(c['parity'] ?? 'all');
        const parity = p === 'odd' || p === 'even' ? p : 'all';
        return {
          name,
          teacher: String(c['teacher'] ?? '').trim(),
          location: String(c['location'] ?? '').trim(),
          weekday,
          start_period: sp,
          end_period: ep,
          start_week: sw,
          end_week: ew,
          parity,
        };
      })
      .filter((c) => c.name.length > 0);

    return {
      count: courses.length,
      courses,
      model: llmRes.model,
      usage: llmRes.usage,
    };
  });
}
