/**
 * 导入路由：
 * - POST /api/transactions/import         CSV 账单导入（LifeOS 1.5.1）
 * - POST /api/import/authorized           §10.2 S4 校园/教务/车票等授权导入（结构化文本/邮件/截图识别文本/上传引用），
 *                                         默认预览（preview），confirm=true 才写入 trips / courses / exams / todos
 */
import type { FastifyInstance } from 'fastify';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { z } from 'zod';
import { env } from '../config.js';
import { getDb } from '../db/index.js';
import { importTransactions, previewImportTransactions, MAX_IMPORT_ROWS } from '../lib/import-csv.js';
import { decideUploadAccess } from '../lib/upload-access.js';
import { applyAuthorizedImport, previewAuthorizedImport } from '../lib/authorized-import.js';
import { HttpError } from '../lib/sync.js';

const importAssociationChoice = z
  .object({
    row: z.number().int().positive(),
    action: z.enum(['link', 'new', 'skip']),
    transaction_id: z.string().min(1).optional(),
  })
  .superRefine((v, ctx) => {
    if (v.action === 'link' && !(typeof v.transaction_id === 'string' && v.transaction_id.trim() !== '')) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['transaction_id'], message: 'action=link 时必须提供 transaction_id' });
    }
  });

const importBody = z.object({
  csv: z.string(),
  /** B1：逐行显式关联选择（needs_confirmation 的行必须给出 link/new/skip；缺省则保持未入账） */
  associations: z.array(importAssociationChoice).max(MAX_IMPORT_ROWS).optional(),
});

const importPreviewBody = z.object({ csv: z.string() });

const authorizedImportBody = z
  .object({
    kind: z.enum(['auto', 'train_ticket', 'course', 'exam', 'todo', 'trip']).optional().default('auto'),
    source: z.enum(['email', 'screenshot', 'text', 'upload']).optional().default('text'),
    text: z.string().max(200_000).optional(),
    recognized_text: z.string().max(200_000).optional(),
    /** 已有上传引用：/api/uploads/<filename>；仅本人有权访问且为文本类文件时读取内容 */
    upload_ref: z.string().trim().max(300).optional(),
    preview: z.boolean().optional(),
    confirm: z.boolean().optional().default(false),
    /** 确认时可直接提交预览返回的 items（避免重复解析） */
    items: z.array(z.record(z.unknown())).max(200).optional(),
  })
  .strict();

const AUTHORIZED_TEXT_EXT = new Set(['txt', 'md', 'markdown', 'csv', 'json']);

function getUploadsDir(): string {
  const envUploads = (process.env['LIFEOS_UPLOADS_DIR'] || process.env['UPLOAD_DIR'] || '').trim();
  const rawDb = (process.env['LIFEOS_DB_PATH'] || process.env['DB_PATH'] || env.DB_PATH).trim();
  return envUploads ? resolve(envUploads) : join(dirname(resolve(rawDb)), 'uploads');
}

/** 读取本人有权访问的文本类上传文件（截图等二进制不伪造 OCR，返回 null） */
function readAuthorizedUploadText(member: { id: string; role: string }, ref: string): { text: string | null; reason?: string } {
  const filename = basename(String(ref ?? ''));
  const dot = filename.lastIndexOf('.');
  const ext = dot >= 0 ? filename.slice(dot + 1).toLowerCase() : '';
  const access = decideUploadAccess(getDb(), member, filename);
  if (!access.allowed) throw new HttpError(403, 'forbidden', '无权读取该上传附件');
  if (!AUTHORIZED_TEXT_EXT.has(ext)) {
    return { text: null, reason: `附件 .${ext || '未知'} 非文本类型：请使用已有图片识别流程得到文本后通过 text / recognized_text 提交` };
  }
  try {
    const filePath = join(getUploadsDir(), filename);
    if (!existsSync(filePath)) return { text: null, reason: 'upload_missing_or_expired' };
    const st = statSync(filePath);
    if (!st.isFile() || st.size <= 0 || st.size > 2 * 1024 * 1024) return { text: null, reason: 'upload_too_large_or_empty' };
    return { text: readFileSync(filePath, 'utf8').replace(/^\uFEFF/, '') };
  } catch {
    return { text: null, reason: 'upload_read_failed' };
  }
}

export function registerImportRoutes(app: FastifyInstance): void {
  app.post('/api/transactions/import', async (req) => {
    const body = importBody.safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', '请求体需为 {"csv": "..."}');
    }
    if (body.data.csv.replace(/^\uFEFF/, '').trim() === '') {
      throw new HttpError(400, 'invalid_csv', 'CSV 内容为空');
    }
    return importTransactions(getDb(), req.member, body.data.csv, { associations: body.data.associations });
  });

  // B1 账单补导预览（只读）：逐行分类 + 关联候选/冲突 + 事件可恢复/可解除关联标记
  app.post('/api/transactions/import/preview', async (req) => {
    const body = importPreviewBody.safeParse(req.body ?? {});
    if (!body.success) {
      throw new HttpError(400, 'invalid_body', '请求体需为 {"csv": "..."}');
    }
    if (body.data.csv.replace(/^\uFEFF/, '').trim() === '') {
      throw new HttpError(400, 'invalid_csv', 'CSV 内容为空');
    }
    return previewImportTransactions(getDb(), req.member, body.data.csv);
  });

  app.post('/api/import/authorized', async (req) => {
    const parsed = authorizedImportBody.safeParse(req.body ?? {});
    if (!parsed.success) {
      const detail = parsed.error.issues.slice(0, 3).map((i) => `${i.path.join('.') || '(root)'}: ${i.message}`).join('; ');
      throw new HttpError(400, 'invalid_body', detail.slice(0, 300));
    }
    const body = parsed.data;
    let text = (typeof body.text === 'string' && body.text.trim() ? body.text : '') || (typeof body.recognized_text === 'string' ? body.recognized_text : '');
    const warnings: string[] = [];
    if (body.upload_ref) {
      const upload = readAuthorizedUploadText({ id: req.member.id, role: req.member.role }, body.upload_ref);
      if (upload.text && !text.trim()) text = upload.text;
      else if (upload.reason) warnings.push(upload.reason);
    }
    const db = getDb();
    if (body.confirm === true) {
      if (!text.trim() && !(body.items && body.items.length > 0)) {
        throw new HttpError(400, 'nothing_to_import', '请先预览并提供可导入的结构化文本或 items');
      }
      const items = body.items?.map((raw) => raw as unknown as Parameters<typeof applyAuthorizedImport>[2]['items'] extends Array<infer T> | undefined ? T : never);
      const applied = applyAuthorizedImport(db, req.member, {
        text,
        source: body.source,
        kind: body.kind,
        ...(items ? { items } : {}),
      });
      return { ...applied, warnings: [...warnings, ...applied.warnings] };
    }
    const preview = previewAuthorizedImport(db, req.member, {
      text,
      source: body.source === 'upload' && body.upload_ref && !/\.(txt|md|markdown|csv|json)$/i.test(body.upload_ref) ? 'screenshot' : body.source,
      kind: body.kind,
    });
    return { ...preview, warnings: [...warnings, ...preview.warnings] };
  });
}
