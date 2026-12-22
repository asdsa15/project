/**
 * 上传图片的对象级访问控制（P0 隐私修复）。
 *
 * 背景：uploads 目录里的图片文件名是随机 UUID，但此前 `GET /api/uploads/:filename` 只校验登录态，
 * 任何成员拿到 URL 即可读取（包括他人 'self' 私人行程的原图/回忆照片）。uploads 没有独立业务表，
 * 文件 → 业务对象 的映射只能通过各业务表的图片引用字段反查。
 *
 * 判定顺序（默认拒绝 / fail-closed）：
 *   1. 上传者本人：media.ts 在 POST /api/uploads 与 /api/uploads/photo 落盘成功后把
 *      (filename → uploader) 记入懒建的 upload_owners 表。上传者始终可读自己的文件。
 *   2. 引用对象可见：文件名被任一业务记录引用，且该记录对当前成员可见 → 可读：
 *        - trips.photo_urls_json / trip_memories.image_url → 跟随父行程可见性（lib/trip-visibility.ts：
 *          visibility IN ('', 'family') 家庭可见，'self' 仅 owner 本人；管理员不是他人私人行程的特权读者）；
 *        - family_photos.photo_url / family_messages.image_url → 家庭共享，全员可读；
 *        - ai_messages.images_json / inbox.image_url → 仅记录 owner_id 本人；
 *        - homework.attachment_url / resource_url → hybrid：owner_id 为空=家庭共享，否则仅本人。
 *   3. 文件有 upload_owners 记录但上传者不是当前成员，且没有对当前成员可见的引用 → 拒绝。
 *   4. 没有 upload_owners 记录（功能上线前上传的历史文件）：若被业务记录引用按第 2 步判定；
 *      完全没有被任何记录引用 → 仅管理员可读（无法判定上传者，默认收紧）。
 *
 * 说明：引用匹配用 SQL LIKE 粗筛 + 精确「/api/uploads/<filename>」边界校验，避免前缀误伤；
 * 旧库缺表/缺列时各来源独立 try/catch 跳过，不因历史 schema 差异抛 500。
 */
import type Database from 'better-sqlite3';
import { isTripVisibleToMember } from './trip-visibility.js';

type DB = Database.Database;

export type UploadViewer = { id: string; role?: string | null };

export const UPLOAD_FILENAME_RE = /^[a-f0-9-]+\.(jpg|jpeg|png|webp)$/i;

/** 文件名白名单：仅允许既有正则字符集，且必须是纯 basename（拒绝路径分隔符 / 穿越 / 空字节）。 */
export function isValidUploadFilename(filename: unknown): filename is string {
  if (typeof filename !== 'string' || filename.length === 0 || filename.length > 80) return false;
  if (filename.includes('/') || filename.includes('\\') || filename.includes('..') || filename.includes('\0')) return false;
  return UPLOAD_FILENAME_RE.test(filename);
}

export type UploadAccessReason =
  | 'uploader'
  | 'reference'
  | 'legacy_unreferenced_admin'
  | 'denied_unreferenced'
  | 'denied_other_uploader'
  | 'denied_invisible_reference';

export type UploadAccessDecision = { allowed: boolean; reason: UploadAccessReason };

const ownersTableReady = new WeakSet<object>();
/** 懒建 upload_owners（独立小表，不改 schema.sql 也能在旧库上工作）。 */
function ensureOwnersTable(db: DB): void {
  if (ownersTableReady.has(db)) return;
  try {
    db.prepare(
      `CREATE TABLE IF NOT EXISTS upload_owners (
         filename TEXT PRIMARY KEY,
         owner_id TEXT NOT NULL,
         created_at TEXT NOT NULL
       )`,
    ).run();
    ownersTableReady.add(db);
  } catch {
    /* 只读库 / 迁移期：读取侧按无记录处理（引用对象 / 管理员兜底仍然生效），不阻断上传 */
  }
}

/** 记录上传者（POST /api/uploads 与 /api/uploads/photo 成功后调用）。失败不阻断上传响应。 */
export function recordUploadOwner(db: DB, filename: string, ownerId: string): void {
  try {
    ensureOwnersTable(db);
    db.prepare(`INSERT INTO upload_owners (filename, owner_id, created_at) VALUES (?, ?, ?)
                ON CONFLICT(filename) DO UPDATE SET owner_id = excluded.owner_id`).run(filename, ownerId, new Date().toISOString());
  } catch {
    /* 见 ensureOwnersTable 注释 */
  }
}

function readUploadOwner(db: DB, filename: string): string | null {
  try {
    const row = db.prepare(`SELECT owner_id FROM upload_owners WHERE filename = ?`).get(filename) as { owner_id?: unknown } | undefined;
    const v = row?.owner_id;
    return typeof v === 'string' && v.trim() !== '' ? v.trim() : null;
  } catch {
    return null;
  }
}

/** 精确匹配 `/api/uploads/<filename>`：后面必须是结束、查询/锚点/引号/空白/反斜杠转义边界，不接受前缀或更长文件名。 */
function refPattern(filename: string): RegExp {
  const esc = filename.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return new RegExp(`/api/uploads/${esc}(?=$|[?#"'\\s\\\\,}\\]])`);
}

function containsRef(raw: unknown, filename: string): boolean {
  if (typeof raw !== 'string' || raw.length === 0) return false;
  const normalized = raw.replace(/\\\//g, '/'); // 兼容被 JSON 转义成 \/ 的历史数据
  if (!normalized.includes(`/api/uploads/${filename}`)) return false;
  return refPattern(filename).test(normalized);
}

type RefProbe = { visible: number; total: number };

/** 逐来源探测：返回找到的引用总数，以及其中对当前成员可见的条数。 */
function probeReferences(db: DB, viewer: UploadViewer, filename: string): RefProbe {
  const pattern = `%/api/uploads/${filename}%`;
  let total = 0;
  let visible = 0;

  // 1) trips.photo_urls_json → 跟随行程可见性（仅未删除的行程；已删除行程只有上传者本人可读）
  try {
    const rows = db
      .prepare(`SELECT owner_id, visibility, photo_urls_json AS ref FROM trips WHERE deleted_at IS NULL AND photo_urls_json LIKE ?`)
      .all(pattern) as Array<{ owner_id?: unknown; visibility?: unknown; ref?: unknown }>;
    for (const r of rows) {
      if (!containsRef(r.ref, filename)) continue;
      total += 1;
      if (isTripVisibleToMember(viewer.id, { visibility: r.visibility, owner_id: r.owner_id })) visible += 1;
    }
  } catch {
    /* 旧库缺列 */
  }

  // 2) trip_memories.image_url → 跟随父行程可见性（父行程未删除）
  try {
    const rows = db
      .prepare(
        `SELECT t.owner_id AS trip_owner_id, t.visibility AS trip_visibility, m.image_url AS ref
           FROM trip_memories m JOIN trips t ON t.id = m.trip_id
          WHERE m.deleted_at IS NULL AND t.deleted_at IS NULL AND m.image_url LIKE ?`,
      )
      .all(pattern) as Array<{ trip_owner_id?: unknown; trip_visibility?: unknown; ref?: unknown }>;
    for (const r of rows) {
      if (!containsRef(r.ref, filename)) continue;
      total += 1;
      if (isTripVisibleToMember(viewer.id, { visibility: r.trip_visibility, owner_id: r.trip_owner_id })) visible += 1;
    }
  } catch {
    /* 旧库缺表 */
  }

  // 3) 家庭共享图片：family_photos.photo_url、family_messages.image_url → 全体家庭成员可读
  for (const sql of [
    `SELECT photo_url AS ref FROM family_photos WHERE photo_url LIKE ?`,
    `SELECT image_url AS ref FROM family_messages WHERE image_url LIKE ?`,
  ]) {
    try {
      const rows = db.prepare(sql).all(pattern) as Array<{ ref?: unknown }>;
      for (const r of rows) {
        if (!containsRef(r.ref, filename)) continue;
        total += 1;
        visible += 1;
      }
    } catch {
      /* 旧库缺表 */
    }
  }

  // 4) 仅本人可读：ai_messages.images_json（JSON 数组文本）、inbox.image_url
  try {
    const rows = db
      .prepare(`SELECT owner_id, images_json AS ref FROM ai_messages WHERE images_json LIKE ?`)
      .all(pattern) as Array<{ owner_id?: unknown; ref?: unknown }>;
    for (const r of rows) {
      if (!containsRef(r.ref, filename)) continue;
      total += 1;
      if (String(r.owner_id ?? '') === viewer.id) visible += 1;
    }
  } catch {
    /* 旧库缺列 */
  }
  try {
    const rows = db
      .prepare(`SELECT owner_id, image_url AS ref FROM inbox WHERE image_url LIKE ?`)
      .all(pattern) as Array<{ owner_id?: unknown; ref?: unknown }>;
    for (const r of rows) {
      if (!containsRef(r.ref, filename)) continue;
      total += 1;
      if (String(r.owner_id ?? '') === viewer.id) visible += 1;
    }
  } catch {
    /* 旧库缺表 */
  }

  // 5) homework.attachment_url / resource_url → hybrid：owner_id 为空=家庭共享，否则仅本人
  try {
    const rows = db
      .prepare(
        `SELECT owner_id, attachment_url AS a, resource_url AS b FROM homework
          WHERE (attachment_url LIKE ? OR resource_url LIKE ?)`,
      )
      .all(pattern, pattern) as Array<{ owner_id?: unknown; a?: unknown; b?: unknown }>;
    for (const r of rows) {
      const matched = containsRef(r.a, filename) || containsRef(r.b, filename);
      if (!matched) continue;
      total += 1;
      const owner = typeof r.owner_id === 'string' ? r.owner_id.trim() : '';
      if (owner === '' || owner === viewer.id) visible += 1;
    }
  } catch {
    /* 旧库缺表 */
  }

  return { visible, total };
}

/**
 * 判断成员能否读取某个上传文件（GET /api/uploads/:filename 与 AI 聊天图片读取共用）。
 * 调用方需先用 isValidUploadFilename 校验文件名形状。
 */
export function decideUploadAccess(db: DB, viewer: UploadViewer, filename: string): UploadAccessDecision {
  const uploader = readUploadOwner(db, filename);
  if (uploader !== null && uploader === viewer.id) {
    return { allowed: true, reason: 'uploader' };
  }
  const refs = probeReferences(db, viewer, filename);
  if (refs.visible > 0) return { allowed: true, reason: 'reference' };
  if (uploader !== null) return { allowed: false, reason: 'denied_other_uploader' };
  if (refs.total > 0) return { allowed: false, reason: 'denied_invisible_reference' };
  // 无法判定上传者的历史未关联文件：默认仅管理员可读
  if (viewer.role === 'admin') return { allowed: true, reason: 'legacy_unreferenced_admin' };
  return { allowed: false, reason: 'denied_unreferenced' };
}
