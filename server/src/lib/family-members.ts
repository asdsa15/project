import type BetterSqlite3 from 'better-sqlite3';
import { getDb } from '../db/index.js';

export type FamilyMemberItem = {
  id: string;
  name: string;
  role: string;
  avatar_url: string | null;
  last_seen_at: string | null;
  is_online: boolean;
};

/**
 * 家庭成员基础名录（所有已认证成员可读，含在线状态，不含任何 Key）。
 * GET /api/family/members 与 POST /api/sync/pull 的 want_members 共用同一查询与形状。
 */
export function listFamilyMembers(db: BetterSqlite3.Database = getDb()): FamilyMemberItem[] {
  const rows = db
    .prepare(
      `SELECT id, name, role, avatar_url, last_seen_at FROM members WHERE deleted_at IS NULL AND is_active = 1 ORDER BY joined_at ASC`,
    )
    .all() as Array<{ id: string; name: string; role: string; avatar_url?: string | null; last_seen_at: string | null }>;
  const now = Date.now();
  return rows.map((r) => {
    const ts = r.last_seen_at ? Date.parse(r.last_seen_at) : 0;
    const isOnline = Number.isFinite(ts) && ts > 0 && now - ts <= 5 * 60_000;
    return { ...r, avatar_url: r.avatar_url ?? null, is_online: isOnline };
  });
}
