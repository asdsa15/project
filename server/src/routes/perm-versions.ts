/**
 * 权限版本号只读接口（v1.7 §4.3）：
 *   GET /api/perm-versions
 *   → 200 { versions: { trips: <n> }, updated_at: { trips: <ISO8601|null> } }
 *
 * 契约：
 *  - 只返回当前 X-API-Key 对应成员自己的版本号；不接受任何 member_id 查询参数，不能查他人。
 *  - 未认证 → 401（由 app.ts 的 onRequest authenticate 统一拦截）。
 *  - 从未发生过影响权限的写入时 trips = 0、updated_at.trips = null。
 *  - 只读：无写方法（POST/PUT/DELETE 不会被注册）。
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { PERM_RESOURCES, ensurePermVersionSchema } from '../lib/perm-versions.js';

export async function registerPermVersionRoutes(app: FastifyInstance): Promise<void> {
  app.get('/api/perm-versions', async (req) => {
    const db = getDb();
    ensurePermVersionSchema(db);
    const memberId = req.member.id;

    const versions: Record<string, number> = {};
    const updatedAt: Record<string, string | null> = {};
    for (const resource of PERM_RESOURCES) {
      versions[resource] = 0;
      updatedAt[resource] = null;
    }

    const rows = db
      .prepare(`SELECT resource, version, updated_at FROM resource_perm_versions WHERE member_id = ?`)
      .all(memberId) as Array<{ resource: string; version: number; updated_at: string | null }>;
    for (const row of rows) {
      if (!(PERM_RESOURCES as readonly string[]).includes(row.resource)) continue; // 忽略未来/未知资源，不外泄
      versions[row.resource] = Number(row.version) || 0;
      updatedAt[row.resource] = row.updated_at ?? null;
    }

    return { versions, updated_at: updatedAt };
  });
}
