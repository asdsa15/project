/**
 * 每成员 × 每资源的「权限版本号」（v1.7 方案 §4.3 第 1 条，首版 MVP 先跑通 trips）。
 *
 * 目的：家人旧手机本地缓存 / 派生摘要不会因为服务端行被隐藏或删除而自动清掉。
 * 服务端在会改变「某成员可见行程集合」的写操作中，于同一事务内递增 resource_perm_versions.version；
 * 客户端发现自己当前成员的版本号变大后，先清本地 trips 缓存与派生摘要，再全量重拉。
 *
 * 口径（安全兜底：宁多勿漏）：
 *  - 受影响成员 = 当前 members 表中的全部成员（含操作者本人）；每个成员各占一行，彼此独立自增。
 *  - 行程 visibility 变化（family ↔ self）、owner_id 变化（before/after 任一不同，含旧/新 owner 双方——
 *    全员 bump 天然覆盖两边）、软删 / 恢复行程：trips 版本 +1。
 *  - 仅改标题等不改 visibility / owner_id / deleted_at 的普通编辑：不 bump。
 *  - 新建行程：不 bump（该行从未进入其他成员的本地缓存；正常增量同步会带来新行）。
 *  - 同行（trip_participants）/ 回忆（trip_memories）的增删改：不 bump（其可见性只跟随父行程，
 *    不改变任何成员「能否看到父行程」这一事实；若未来子表引入独立的可见性/删除语义，必须在此扩展）。
 *  - 历史行 visibility/owner_id 为空：按 trip-visibility.ts 的规则视为 family；'' 与 'family' 等价，不触发 bump。
 *  - 所有 bump 必须与业务写入处于同一 SQLite 事务：业务写入抛错回滚时版本号也不变。
 *
 * 扩展点：新增受保护资源时，在 PERM_RESOURCES 里追加资源名，并在对应写路径事务内调用 bumpPermVersions(db, '<resource>')。
 */
import type Database from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { publishAfterCommit } from './event-bus.js';

export const PERM_RESOURCES = ['trips'] as const;
export type PermResource = (typeof PERM_RESOURCES)[number];

export type TripPermSnapshot = { visibility?: unknown; owner_id?: unknown; deleted_at?: unknown } | null | undefined;

const DDL = `CREATE TABLE IF NOT EXISTS resource_perm_versions (
  member_id  TEXT NOT NULL,
  resource   TEXT NOT NULL,
  version    INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT,
  PRIMARY KEY (member_id, resource)
)`;

/** 懒建兜底：schema.sql 已带该表；极简测试库 / 半升级库首次访问时也能自动补建（幂等）。 */
export function ensurePermVersionSchema(db: Database.Database): void {
  db.exec(DDL);
}

/** 可见性归一：NULL / 缺省 / '' 全部等价于 'family'（历史家庭行）；其余取值原样比较（fail-closed 不掩盖变化）。 */
function permVisibility(v: unknown): string {
  const s = v === null || v === undefined ? '' : String(v).trim();
  return s === '' ? 'family' : s;
}

function permOwner(v: unknown): string {
  return v === null || v === undefined ? '' : String(v).trim();
}

/** 纯函数：两次行程快照之间，成员可见范围是否可能发生变化（visibility 或 owner_id 不同）。 */
export function tripPermissionChanged(before: TripPermSnapshot, after: TripPermSnapshot): boolean {
  if (!before && !after) return false;
  if (!before || !after) return true;
  return permVisibility(before.visibility) !== permVisibility(after.visibility)
    || permOwner(before.owner_id) !== permOwner(after.owner_id);
}

/**
 * 只读：某成员在某资源上的当前权限版本号。无行或表缺失一律视为 0（不写库、不建表）。
 */
export function getPermVersion(db: Database.Database, memberId: string, resource: PermResource = 'trips'): number {
  try {
    const row = db
      .prepare(`SELECT version FROM resource_perm_versions WHERE member_id = ? AND resource = ?`)
      .get(memberId, resource) as { version: number } | undefined;
    const n = Number(row?.version ?? 0);
    return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
  } catch {
    return 0;
  }
}

/** 只读：某成员所有受保护资源的当前权限版本号（无行/表缺失视为 0）。 */
export function getMemberPermVersions(db: Database.Database, memberId: string): Record<PermResource, number> {
  const out = {} as Record<PermResource, number>;
  for (const resource of PERM_RESOURCES) out[resource] = getPermVersion(db, memberId, resource);
  return out;
}

/**
 * 递增某资源下成员的权限版本号（无行则插入 version=1；有行则 version = version + 1）。
 * 不传 memberIds 时 = 当前 members 表全部成员（含操作者）各自 +1。
 * 注意：本函数不自开事务——调用方必须已在业务写入的同一事务内；返回本次写入的 updated_at。
 */
export function bumpPermVersions(db: Database.Database, resource: PermResource = 'trips', memberIds?: Iterable<string>): string {
  ensurePermVersionSchema(db);
  const ts = nowIso();
  const ids = memberIds
    ? [...new Set(Array.from(memberIds, (m) => String(m)).filter((m) => m.length > 0))]
    : (db.prepare(`SELECT id FROM members`).all() as Array<{ id: string }>).map((r) => r.id);
  const upsert = db.prepare(
    `INSERT INTO resource_perm_versions (member_id, resource, version, updated_at) VALUES (?, ?, 1, ?)
     ON CONFLICT(member_id, resource) DO UPDATE SET version = version + 1, updated_at = excluded.updated_at`,
  );
  const readVersion = db.prepare(`SELECT version FROM resource_perm_versions WHERE member_id = ? AND resource = ?`);
  for (const memberId of ids) {
    upsert.run(memberId, resource, ts);
    const row = readVersion.get(memberId, resource) as { version: number } | undefined;
    const version = Number(row?.version ?? 1);
    // v1.9 §4.1：权限版本号变化 → permission_bump 事件（只含 resource/version/memberId，无正文）。
    // 在事务内调用时由 event-bus 挂到提交后派发；回滚则丢弃（版本号与事件同生共死）。
    publishAfterCommit(db, {
      type: 'permission_bump',
      memberIds: [memberId],
      resourceType: resource,
      resourceId: resource,
      version,
      payload: { resource, member_id: memberId, version },
    });
  }
  return ts;
}

/**
 * 行程更新路径调用：比较更新前后两行（权限字段），仅在 visibility / owner_id 变化时全员 bump trips 版本。
 * 必须在 upsert 的同一事务内调用；返回是否发生了 bump。
 */
export function applyTripPermissionChange(db: Database.Database, before: TripPermSnapshot, after: TripPermSnapshot): boolean {
  if (!tripPermissionChanged(before, after)) return false;
  bumpPermVersions(db, 'trips');
  return true;
}
