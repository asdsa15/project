/**
 * 路线 B：快递状态 ↔ 今日待办自动联动。
 *
 * - 当快递查单结果为 `pickup`（已入驿站/快递柜）时，按 `source_key` 幂等生成或更新一条本人今日待办
 *   （标题自动带出商品名/快递公司、驿站位置与取件码）；
 * - 当快递状态变为 `delivered`（已签收）时，自动把对应未完成取件待办标为已完成；
 * - 复用现有 `todos` 表的 `source_type='manual'` 与 `ux_todos_source_key` 唯一索引，无需改表结构。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import type { ExpressStatus } from './express-track.js';

export type PackageTodoSyncAction = 'created' | 'updated' | 'completed' | 'none';

export interface PackageTodoSyncParams {
  ownerId: string;
  trackingNo: string;
  packageId?: string;
  packageTitle?: string;
  carrier?: string;
  status: ExpressStatus;
  pickupCode?: string;
  pickupStation?: string;
  /** YYYY-MM-DD（默认北京时间今天） */
  todayYmd?: string;
  nowIso?: string;
}

export interface PackageTodoSyncResult {
  action: PackageTodoSyncAction;
  todo_id: string | null;
  title: string | null;
}

function shanghaiTodayYmd(now = new Date()): string {
  return new Date(now.getTime() + 8 * 3600_000).toISOString().slice(0, 10);
}

export function packagePickupSourceKey(ownerId: string, packageId: string | undefined, trackingNo: string): string {
  const target = (packageId ?? '').trim() || trackingNo.trim();
  return `pkg-pickup:${ownerId}:${target}`;
}

export function buildPickupTodoTitle(params: {
  packageTitle?: string;
  carrier?: string;
  trackingNo: string;
  pickupStation?: string;
  pickupCode?: string;
}): string {
  const label =
    (params.packageTitle ?? '').trim() ||
    (params.carrier ?? '').trim() ||
    `包裹 ${params.trackingNo.slice(-4)}`;
  const station = (params.pickupStation ?? '').trim();
  const code = (params.pickupCode ?? '').trim();
  const parts = [`取快递：${label}`];
  if (station) parts.push(station);
  if (code) parts.push(`取件码 ${code}`);
  return parts.join(' · ').slice(0, 180);
}

/**
 * 根据快递最新状态自动同步对应的取件待办（纯同步 SQLite 操作，异常由调用方隔离不阻断查单）。
 */
export function syncPackagePickupTodo(
  db: Database.Database,
  params: PackageTodoSyncParams,
): PackageTodoSyncResult {
  const sourceKey = packagePickupSourceKey(params.ownerId, params.packageId, params.trackingNo);
  const ts = params.nowIso ?? new Date().toISOString();
  const dueDate = params.todayYmd ?? shanghaiTodayYmd();

  if (params.status === 'pickup') {
    let pkgTitle = (params.packageTitle ?? '').trim();
    if (!pkgTitle && params.packageId) {
      try {
        const row = db
          .prepare(`SELECT title FROM packages WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`)
          .get(params.packageId, params.ownerId) as { title?: string | null } | undefined;
        pkgTitle = (row?.title ?? '').trim();
      } catch {
        /* ignore */
      }
    }
    const title = buildPickupTodoTitle({
      packageTitle: pkgTitle,
      carrier: params.carrier,
      trackingNo: params.trackingNo,
      pickupStation: params.pickupStation,
      pickupCode: params.pickupCode,
    });

    const existing = db
      .prepare(
        `SELECT id, title, is_completed FROM todos
          WHERE source_key = ? AND owner_id = ? AND deleted_at IS NULL`,
      )
      .get(sourceKey, params.ownerId) as { id: string; title: string; is_completed: number } | undefined;

    if (existing) {
      if (existing.is_completed === 0 && existing.title !== title) {
        db.prepare(`UPDATE todos SET title = ?, updated_at = ? WHERE id = ?`).run(title, ts, existing.id);
        return { action: 'updated', todo_id: existing.id, title };
      }
      return { action: 'none', todo_id: existing.id, title: existing.title };
    }

    const id = randomUUID();
    db.prepare(
      `INSERT OR IGNORE INTO todos
        (id, owner_id, title, source_type, source_key, is_top_focus, due_date, is_completed, created_at, updated_at)
       VALUES (?, ?, ?, 'manual', ?, 1, ?, 0, ?, ?)`,
    ).run(id, params.ownerId, title, sourceKey, dueDate, ts, ts);
    return { action: 'created', todo_id: id, title };
  }

  if (params.status === 'delivered') {
    const existing = db
      .prepare(
        `SELECT id, title FROM todos
          WHERE source_key = ? AND owner_id = ? AND deleted_at IS NULL AND is_completed = 0`,
      )
      .get(sourceKey, params.ownerId) as { id: string; title: string } | undefined;
    if (!existing) return { action: 'none', todo_id: null, title: null };
    db.prepare(
      `UPDATE todos
          SET is_completed = 1, completed_at = ?, updated_at = ?
        WHERE id = ?`,
    ).run(ts, ts, existing.id);
    return { action: 'completed', todo_id: existing.id, title: existing.title };
  }

  return { action: 'none', todo_id: null, title: null };
}
