// LifeOS v1.6 敏感证件/保单路由（/api/sensitive-docs）。
//
// 鉴权：与其它业务路由一致，由 app.ts 的 onRequest 钩子统一校验 X-API-Key 并挂 req.member。
// 隔离：非管理员只能访问 owner_id = 自己的记录；管理员可用 owner_id=<成员id> 或 owner_id=all 显式跨成员查询/查看审计，
//      但 POST/PUT/DELETE 始终只能操作自己的记录（管理员也不例外，保证审计主体与数据所有者一致）。
//
// 端点：
//   GET    /api/sensitive-docs/status          加密是否可用（不含密钥）
//   GET    /api/sensitive-docs/expiring        到期/已过期（days 1..365 默认 30）
//   GET    /api/sensitive-docs                 脱敏列表（owner_id/member/doc_type/expiry_status/q/limit）
//   POST   /api/sensitive-docs                 创建（加密落库）
//   GET    /api/sensitive-docs/:id             脱敏详情
//   PUT    /api/sensitive-docs/:id             更新
//   DELETE /api/sensitive-docs/:id             软删并抹除密文
//   POST   /api/sensitive-docs/:id/reveal      显式查看明文（仅本人；写审计；Cache-Control: no-store）
//   GET    /api/sensitive-docs/:id/audit       访问审计（仅本人/管理员）

import type { FastifyInstance, FastifyReply } from 'fastify';
import { getDb } from '../db/index.js';
import { HttpError } from '../lib/sync.js';
import { VaultConfigError, VaultDecryptError, VaultUnavailableError, vaultStatus } from '../lib/vault-crypto.js';
import {
  canAccessDoc,
  createSensitiveDoc,
  deleteSensitiveDoc,
  ensureSensitiveDocsSchema,
  expiringSensitiveDocs,
  getSensitiveDocView,
  listSensitiveDocAudits,
  listSensitiveDocs,
  revealSensitiveDoc,
  updateSensitiveDoc,
  type SensitiveDocInput,
} from '../lib/sensitive-docs.js';

interface Actor {
  id: string;
  role: string;
  name?: string | null;
}

const ID_RE = /^sd_[a-f0-9]{6,32}$/;

function actorOf(req: { member?: unknown }): Actor {
  const m = req.member as Actor | undefined;
  if (!m || typeof m.id !== 'string' || !m.id) throw new HttpError(401, 'unauthorized', '未授权：请先登录');
  return m;
}

function paramId(req: { params?: unknown }): string {
  const p = (req.params ?? {}) as Record<string, unknown>;
  const id = typeof p.id === 'string' ? p.id.trim() : '';
  if (!ID_RE.test(id)) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
  return id;
}

function objectBody(raw: unknown): SensitiveDocInput {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
    throw new HttpError(400, 'bad_request', '请求体必须为 JSON 对象');
  }
  return raw as SensitiveDocInput;
}

function queryStr(q: Record<string, unknown>, key: string): string {
  const v = q[key];
  return typeof v === 'string' ? v.trim() : '';
}

function parseLimit(q: Record<string, unknown>): number {
  const s = queryStr(q, 'limit');
  if (!s) return 100;
  if (!/^\d+$/.test(s)) throw new HttpError(400, 'bad_request', 'limit 必须是正整数');
  const n = Number(s);
  if (n < 1 || n > 500) throw new HttpError(400, 'bad_request', 'limit 取值范围 1..500');
  return n;
}

/** 解析列表/到期查询的 owner 过滤：非管理员只能自己；管理员默认自己，owner_id=all 才查看全部。 */
function resolveOwnerFilter(actor: Actor, q: Record<string, unknown>): string | null {
  const raw = queryStr(q, 'owner_id') || queryStr(q, 'member');
  if (actor.role === 'admin') {
    if (!raw || raw === 'self') return null; // 管理员默认查看全部（仅脱敏元数据）
    if (raw === 'all') return null;
    return raw;
  }
  if (!raw || raw === 'self' || raw === actor.id) return actor.id;
  throw new HttpError(403, 'forbidden', '无权查看其他成员的证件/保单');
}

function mapVaultError(e: unknown): never {
  if (e instanceof VaultUnavailableError || e instanceof VaultConfigError) {
    throw new HttpError(503, e.code, e.message);
  }
  if (e instanceof VaultDecryptError) {
    throw new HttpError(500, 'vault_decrypt_failed', '密文校验失败：数据可能被篡改或密钥不匹配，已拒绝返回明文');
  }
  throw e;
}

function noStore(reply: FastifyReply): void {
  reply.header('Cache-Control', 'no-store, no-cache, must-revalidate, private');
  reply.header('Pragma', 'no-cache');
  reply.header('X-Content-Type-Options', 'nosniff');
}

export function registerSensitiveDocRoutes(app: FastifyInstance): void {
  // 加密可用性（不含任何密钥材料）
  app.get('/api/sensitive-docs/status', async () => {
    let schemaReady = true;
    try {
      ensureSensitiveDocsSchema();
    } catch {
      schemaReady = false;
    }
    return { vault: vaultStatus(), schema_ready: schemaReady };
  });

  // 到期/已过期提醒列表（静态子路径必须先于 /:id 注册）
  app.get('/api/sensitive-docs/expiring', async (req) => {
    const actor = actorOf(req);
    const q = (req.query ?? {}) as Record<string, unknown>;
    const rawDays = queryStr(q, 'days');
    let days = 30;
    if (rawDays) {
      if (!/^\d+$/.test(rawDays)) throw new HttpError(400, 'bad_request', 'days 必须是 1..365 的整数');
      days = Number(rawDays);
      if (days < 1 || days > 365) throw new HttpError(400, 'bad_request', 'days 必须是 1..365 的整数');
    }
    const ownerId = resolveOwnerFilter(actor, q);
    const items = expiringSensitiveDocs({ ownerId, days });
    return { items, count: items.length, days, owner_id: ownerId ?? 'all', masked_only: true };
  });

  // 脱敏列表
  app.get('/api/sensitive-docs', async (req) => {
    const actor = actorOf(req);
    const q = (req.query ?? {}) as Record<string, unknown>;
    const ownerId = resolveOwnerFilter(actor, q);
    const docType = queryStr(q, 'doc_type') || undefined;
    const qText = queryStr(q, 'q') || undefined;
    const esRaw = queryStr(q, 'expiry_status');
    const expiryStatus = esRaw ? (esRaw as 'expired' | 'expiring' | 'ok' | 'none') : undefined;
    if (expiryStatus && !['expired', 'expiring', 'ok', 'none'].includes(expiryStatus)) {
      throw new HttpError(400, 'bad_request', 'expiry_status 无效');
    }
    const limit = parseLimit(q);
    const items = listSensitiveDocs({ ownerId, docType, q: qText, expiryStatus, limit });
    return { items, count: items.length, owner_id: ownerId ?? 'all', masked_only: true, vault: vaultStatus() };
  });

  // 创建
  app.post('/api/sensitive-docs', async (req, reply) => {
    const actor = actorOf(req);
    const body = objectBody(req.body);
    let ownerId = actor.id;
    const requested = body.owner_id ?? body.member;
    if (requested !== undefined && requested !== null && requested !== '') {
      if (typeof requested !== 'string' || (requested !== 'self' && requested !== actor.id)) {
        throw new HttpError(403, 'forbidden', '只能为本人创建证件/保单记录');
      }
    }
    if (actor.role === 'admin' && typeof requested === 'string' && requested !== 'self' && requested !== actor.id && requested !== '') {
      const exists = getDb().prepare(`SELECT id FROM members WHERE id = ?`).get(requested);
      if (!exists) throw new HttpError(400, 'bad_request', 'owner_id 对应的成员不存在');
      ownerId = requested;
    }
    let view;
    try {
      view = createSensitiveDoc(ownerId, body);
    } catch (e) {
      mapVaultError(e);
    }
    noStore(reply);
    reply.code(201);
    return { doc: view };
  });

  // 脱敏详情
  app.get('/api/sensitive-docs/:id', async (req) => {
    const actor = actorOf(req);
    const id = paramId(req);
    const view = getSensitiveDocView(id);
    if (!view) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    if (!canAccessDoc(actor, view.owner_id)) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    return { doc: view };
  });

  // 更新（仅记录所有者本人）
  app.put('/api/sensitive-docs/:id', async (req, reply) => {
    const actor = actorOf(req);
    const id = paramId(req);
    const body = objectBody(req.body);
    if (body.owner_id !== undefined || body.member !== undefined) {
      throw new HttpError(400, 'bad_request', '不支持通过更新接口变更所有者');
    }
    let view;
    try {
      view = updateSensitiveDoc(id, actor.id, body);
    } catch (e) {
      mapVaultError(e);
    }
    if (!view) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    noStore(reply);
    return { doc: view };
  });

  // 软删 + 抹掉密文
  app.delete('/api/sensitive-docs/:id', async (req) => {
    const actor = actorOf(req);
    const id = paramId(req);
    const ok = deleteSensitiveDoc(id, actor.id);
    if (!ok) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    return { deleted: true, id };
  });

  // 显式查看明文（写审计）
  app.post('/api/sensitive-docs/:id/reveal', async (req, reply) => {
    const actor = actorOf(req);
    const id = paramId(req);
    const rawBody = req.body;
    let purpose: unknown;
    if (rawBody !== undefined && rawBody !== null) {
      const b = objectBody(rawBody);
      purpose = b.purpose;
    }
    const view = getSensitiveDocView(id);
    if (!view) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    // 允许本人或管理员查看（管理员跨成员查看同样入审计，actor 为管理员）；其他成员一律 403
    if (!canAccessDoc(actor, view.owner_id)) throw new HttpError(403, 'forbidden', '无权查看该证件明文');
    let result;
    try {
      result = revealSensitiveDoc(id, { id: actor.id, name: actor.name ?? null }, purpose);
    } catch (e) {
      mapVaultError(e);
    }
    if (!result) throw new HttpError(404, 'not_found', '证件记录不存在或已删除');
    noStore(reply);
    return { reveal: result };
  });

  // 访问审计（仅本人或管理员）
  app.get('/api/sensitive-docs/:id/audit', async (req) => {
    const actor = actorOf(req);
    const id = paramId(req);
    const q = (req.query ?? {}) as Record<string, unknown>;
    const limit = parseLimit(q);
    // 即使记录已软删，审计也应可追溯
    const row = getDb().prepare(`SELECT id, owner_id FROM sensitive_docs WHERE id = ?`).get(id) as
      | { id: string; owner_id: string }
      | undefined;
    if (!row) throw new HttpError(404, 'not_found', '证件记录不存在');
    if (!canAccessDoc(actor, row.owner_id)) throw new HttpError(403, 'forbidden', '仅本人或管理员可查看访问审计');
    const items = listSensitiveDocAudits(id, limit);
    return { items, count: items.length, doc_id: id };
  });
}
