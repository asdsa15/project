import { createHash, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import type { FastifyReply, FastifyRequest } from 'fastify';
import { getDb, nowIso } from '../db/index.js';
import { env } from '../config.js';
import { HttpError } from '../lib/sync.js';

export type Member = {
  id: string;
  name: string;
  role: 'admin' | 'member';
  avatar_url?: string | null;
};

export type MemberRow = Member & {
  api_key_hash: string;
  is_active: number;
  deleted_at: string | null;
};

declare module 'fastify' {
  interface FastifyRequest {
    member: Member;
  }
}

export function hashKey(key: string): string {
  return createHash('sha256').update(key, 'utf8').digest('hex');
}

export function generateApiKey(): string {
  // 32 字节随机 → 43 字符 base64url，满足"≥32 字节"要求
  return randomBytes(32).toString('base64url');
}

export function findMemberByKey(apiKey: string): Member | null {
  const hash = hashKey(apiKey);
  const row = getDb()
    .prepare(
      `SELECT id, name, role, avatar_url, api_key_hash, is_active, deleted_at
         FROM members WHERE api_key_hash = ?`,
    )
    .get(hash) as MemberRow | undefined;

  if (!row) return null;
  if (!row.is_active || row.deleted_at) return null;

  // 双重校验，避免哈希碰撞或索引误命中的理论风险
  const a = Buffer.from(hash, 'utf8');
  const b = Buffer.from(row.api_key_hash, 'utf8');
  if (a.length !== b.length || !timingSafeEqual(a, b)) return null;

  return { id: row.id, name: row.name, role: row.role, avatar_url: row.avatar_url ?? null };
}

/**
 * 鉴权中间件：从 X-API-Key 头识别成员身份。
 * 身份判定全部在服务端完成，客户端只做展示裁剪（方案 4.2 规范 8）。
 */
const lastSeenTouch = new Map<string, number>();

function touchMemberLastSeen(memberId: string): void {
  const now = Date.now();
  const prev = lastSeenTouch.get(memberId) ?? 0;
  if (now - prev < 30_000) return;
  lastSeenTouch.set(memberId, now);
  try {
    getDb().prepare(`UPDATE members SET last_seen_at = ? WHERE id = ?`).run(nowIso(), memberId);
  } catch {
    // 忽略状态心跳写入异常，不影响主业务
  }
}

export async function authenticate(req: FastifyRequest, reply: FastifyReply): Promise<void> {
  const key = req.headers['x-api-key'];
  if (typeof key !== 'string' || key.trim() === '') {
    reply.code(401).send({ error: 'unauthorized', message: '缺少 X-API-Key 请求头' });
    return;
  }

  const member = findMemberByKey(key.trim());
  if (!member) {
    reply.code(401).send({ error: 'unauthorized', message: 'API Key 无效或已被吊销' });
    return;
  }

  req.member = member;
  touchMemberLastSeen(member.id);
}

/**
 * v1.8.1 统一管理员鉴权守卫：所有 /api/admin/* 与成员写接口统一调用。
 * 非管理员一律 HttpError(403, 'forbidden', ...)；message 缺省为通用中文提示，可传入更具体的文案。
 */
export function requireAdmin(req: Pick<FastifyRequest, 'member'>, message = '仅管理员可执行此操作'): void {
  if (!req.member || req.member.role !== 'admin') {
    throw new HttpError(403, 'forbidden', message);
  }
}

/**
 * 首次启动引导：members 表为空时，用 .env 里的 LIFEOS_ADMIN_KEY 创建本人（admin）。
 * 已有成员时不做任何事，避免覆盖线上数据。
 */
export function bootstrapAdmin(): void {
  const db = getDb();
  const count = db.prepare(`SELECT COUNT(*) AS c FROM members`).get() as { c: number };
  if (count.c > 0) return;

  if (!env.LIFEOS_ADMIN_KEY) {
    console.warn(
      '[auth] members 表为空且未设置 LIFEOS_ADMIN_KEY，服务可启动但无法通过鉴权。\n' +
        '       请在 .env 中设置 LIFEOS_ADMIN_KEY 后重启，或用 npm run db:seed 创建成员。',
    );
    return;
  }

  const ts = nowIso();
  db.prepare(
    `INSERT INTO members (id, name, api_key_hash, role, joined_at, is_active, created_at, updated_at)
     VALUES (?, ?, ?, 'admin', ?, 1, ?, ?)`,
  ).run(randomUUID(), env.LIFEOS_ADMIN_NAME, hashKey(env.LIFEOS_ADMIN_KEY), ts, ts, ts);

  console.log(`[auth] 已创建 admin 成员「${env.LIFEOS_ADMIN_NAME}」`);
}
