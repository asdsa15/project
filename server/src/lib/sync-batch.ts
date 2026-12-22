/**
 * P1-A §7.1/7.2：批量只读同步拉取（POST /api/sync/pull 的核心逻辑）。
 *
 * 设计要点：
 *  - 一次请求只取一个一致上界 H = currentSyncSeq()；所有资源查询都限定 change_seq <= H，
 *    翻页期间的新写入（change_seq > H）不会混入本轮，下一轮以 after_seq=H 拉取。
 *  - 每个资源复用 lib/sync.ts 的可见性规则（visibilityClause）与 family_messages 读取修饰，
 *    包含软删除行（带 deleted_at），排序与 keyset 协议一致：change_seq ASC, 主键 ASC。
 *  - 独立的新游标格式 p1.<base64url(JSON)>，编码
 *    [resource, instance, memberId, permVersionForResource, H, lastSeq, ...lastPkVals]，
 *    不与旧 v1. 游标混用；任何绑定字段不匹配 → rebuild_required（客户端从 after_seq=0 重建）。
 *  - 全流程只读：不生成简报、不写权限版本号、不修改任何业务表。
 */
import { performance } from 'node:perf_hooks';
import { getDb, nowIso, getServerGeneration, getServerInstanceId } from '../db/index.js';
import type { Member } from '../auth/index.js';
import {
  allColumns, decorateFamilyMessageRows, findResource, pkColumns, type ResourceDef,
} from './resources.js';
import { currentSyncSeq, visibilityClause } from './sync.js';
import { getMemberPermVersions, type PermResource } from './perm-versions.js';
import { findBriefingForToday, todayCnDate } from './briefing.js';
import { formatBriefing } from '../routes/briefings.js';
import { listFamilyMembers } from './family-members.js';

export const MAX_ROWS_PER_RESOURCE = 500;
export const MAX_TOTAL_ROWS = 1000;
export const MAX_TOTAL_BYTES = 512 * 1024;
/** 顶层固定字段（member/perm_versions/timings 等）预留余量，避免响应体略超 512KiB */
const BASE_OVERHEAD_BYTES = 1024;

export type SyncPullResourceRequest = {
  resource: string;
  after_seq?: number | undefined;
  cursor?: string | undefined;
};

export type SyncPullRequest = {
  protocol: 1;
  client?: string | undefined;
  instance?: string | undefined;
  perm_versions?: Record<string, number> | undefined;
  priority?: string[] | undefined;
  want_members?: boolean | undefined;
  want_briefing?: boolean | undefined;
  rebuild?: string[] | undefined;
  resources: SyncPullResourceRequest[];
};

/** 新批量游标：p1.<base64url(JSON)>，编码 [resource, instance, memberId, permVersion, H, lastSeq, ...pkVals]。 */
export function encodeBatchCursor(
  resource: string,
  instance: string,
  memberId: string,
  permVersion: number,
  upperBound: number,
  lastSeq: number,
  pkVals: readonly unknown[],
): string {
  return 'p1.' + Buffer.from(
    JSON.stringify([resource, instance, memberId, permVersion, upperBound, lastSeq, ...pkVals]),
    'utf8',
  ).toString('base64url');
}

export type DecodedBatchCursor = {
  resource: string;
  instance: string;
  memberId: string;
  permVersion: number;
  upperBound: number;
  lastSeq: number;
  pkVals: unknown[];
};

/** 解析批量游标；格式非法返回 null（由调用方转成单资源 error: invalid_cursor）。 */
export function decodeBatchCursor(cursor: string): DecodedBatchCursor | null {
  if (typeof cursor !== 'string' || !cursor.startsWith('p1.')) return null;
  let parsed: unknown;
  try {
    parsed = JSON.parse(Buffer.from(cursor.slice(3), 'base64url').toString('utf8'));
  } catch {
    return null;
  }
  if (!Array.isArray(parsed) || parsed.length < 6) return null;
  const [resource, instance, memberId, permVersion, upperBound, lastSeq] = parsed;
  if (typeof resource !== 'string' || typeof instance !== 'string' || typeof memberId !== 'string') return null;
  if (typeof permVersion !== 'number' || !Number.isInteger(permVersion) || permVersion < 0) return null;
  if (typeof upperBound !== 'number' || !Number.isInteger(upperBound) || upperBound < 0) return null;
  if (typeof lastSeq !== 'number' || !Number.isInteger(lastSeq) || lastSeq < 0) return null;
  return { resource, instance, memberId, permVersion, upperBound, lastSeq, pkVals: parsed.slice(6) };
}

function round1(ms: number): number {
  return Math.round(ms * 10) / 10;
}

type ResultItem = {
  resource: string;
  status: 'ok' | 'unchanged' | 'forbidden' | 'error' | 'deferred' | 'rebuild_required' | 'too_large';
  rows: Record<string, unknown>[];
  has_more: boolean;
  next_cursor: string | null;
  next_seq: number;
  upper_bound: number;
  perm_changed: boolean;
  error?: { code: string; message: string };
};

function makeResult(
  resource: string,
  status: ResultItem['status'],
  H: number,
  permChanged: boolean,
  extra: Partial<ResultItem> = {},
): ResultItem {
  return {
    resource,
    status,
    rows: [],
    has_more: false,
    next_cursor: null,
    next_seq: H,
    upper_bound: H,
    perm_changed: permChanged,
    ...extra,
  };
}

/**
 * 执行一次批量只读拉取。请求体已由路由层校验（zod）。永不抛错给整批（单资源错误在 results 中隔离）。
 */
export function pullSyncBatch(member: Member, body: SyncPullRequest, requestId: string): Record<string, unknown> {
  const totalStart = performance.now();
  let sqlMs = 0;
  const db = getDb();

  const tInit = performance.now();
  // 请求上界：资源首批（after_seq）使用它；带游标续页使用游标内绑定的同一 H（不超过当前计数器）
  const requestH = currentSyncSeq();
  const instance = getServerInstanceId();
  const generation = getServerGeneration();
  const currentPerms = getMemberPermVersions(db, member.id);
  sqlMs += performance.now() - tInit;

  const currentTripsPerm = currentPerms.trips;
  const knownTrips = body.perm_versions ? body.perm_versions['trips'] : undefined;
  const tripsPermChanged = typeof knownTrips === 'number' && knownTrips !== currentTripsPerm;
  const requestInstance = typeof body.instance === 'string' ? body.instance.trim() : '';
  const instanceChanged = requestInstance.length > 0 && requestInstance !== instance;
  const rebuildSet = new Set((body.rebuild ?? []).filter((r) => typeof r === 'string'));

  let usedBytes = BASE_OVERHEAD_BYTES;
  let usedRows = 0;

  // ---- 附属读：成员名录（只读，先于资源计入体积预算） ----
  let membersOut: Record<string, unknown>;
  if (body.want_members === true) {
    try {
      const t = performance.now();
      const items = listFamilyMembers(db);
      sqlMs += performance.now() - t;
      const bytes = Buffer.byteLength(JSON.stringify(items), 'utf8');
      if (usedBytes + bytes <= MAX_TOTAL_BYTES) {
        usedBytes += bytes;
        membersOut = { status: 'ok', items };
      } else {
        membersOut = { status: 'deferred' };
      }
    } catch {
      membersOut = { status: 'deferred' };
    }
  } else {
    membersOut = { status: 'not_requested' };
  }

  // ---- 附属读：今日简报（只读现有结果，绝不生成/写入） ----
  const today = todayCnDate();
  let briefingOut: Record<string, unknown>;
  if (body.want_briefing === true) {
    try {
      const t = performance.now();
      const found = findBriefingForToday(today, member.id);
      sqlMs += performance.now() - t;
      if (!found.row) {
        briefingOut = { status: 'not_found', today, is_today: false, is_shared: false, briefing: null };
      } else {
        const payload = {
          today,
          is_today: found.row.brief_date === today,
          is_shared: !found.isOwn,
          briefing: formatBriefing(found.row),
        };
        const bytes = Buffer.byteLength(JSON.stringify(payload), 'utf8');
        if (usedBytes + bytes <= MAX_TOTAL_BYTES) {
          usedBytes += bytes;
          briefingOut = { status: 'ok', ...payload };
        } else {
          briefingOut = { status: 'deferred', today, is_today: false, is_shared: false, briefing: null };
        }
      }
    } catch {
      briefingOut = { status: 'deferred', today, is_today: false, is_shared: false, briefing: null };
    }
  } else {
    briefingOut = { status: 'not_requested', today, is_today: false, is_shared: false, briefing: null };
  }

  // ---- 处理顺序：priority 指定的资源先按给定顺序，其余按请求顺序 ----
  const byName = new Map<string, SyncPullResourceRequest>();
  for (const item of body.resources) byName.set(item.resource, item);
  const ordered: SyncPullResourceRequest[] = [];
  const scheduled = new Set<string>();
  for (const p of body.priority ?? []) {
    const item = byName.get(p);
    if (item && !scheduled.has(p)) {
      ordered.push(item);
      scheduled.add(p);
    }
  }
  for (const item of body.resources) {
    if (!scheduled.has(item.resource)) {
      ordered.push(item);
      scheduled.add(item.resource);
    }
  }

  const results: ResultItem[] = [];

  for (const item of ordered) {
    const def = findResource(item.resource);
    if (!def) {
      // 未知资源名：白名单校验失败，不执行任何 SQL
      results.push(makeResult(item.resource, 'forbidden', requestH, false, {
        error: { code: 'unknown_resource', message: `未知资源：${item.resource}` },
      }));
      continue;
    }

    const isTrips = def.path === 'trips';
    const permChanged = isTrips ? tripsPermChanged : false;
    const permVersionForRes = isTrips ? currentTripsPerm : 0;

    // (a) 实例变化 / (b) 显式 rebuild → 无行重建
    if (instanceChanged || rebuildSet.has(def.path)) {
      results.push(makeResult(def.path, 'rebuild_required', requestH, permChanged));
      continue;
    }

    const pkCols = pkColumns(def);
    const pkQuoted = pkCols.map((c) => `"${c}"`).join(', ');

    let afterSeq: number;
    let cursorPk: { seq: number; pkVals: unknown[] } | null = null;
    // 本资源本次响应的上界 H：首批 = requestH；续页 = 游标绑定的 H（保持同一快照，期间新写入下一轮再取）
    let H = requestH;
    const hasCursor = typeof item.cursor === 'string' && item.cursor.length > 0;

    if (hasCursor) {
      const decoded = decodeBatchCursor(item.cursor!);
      if (!decoded) {
        results.push(makeResult(def.path, 'error', requestH, permChanged, {
          error: { code: 'invalid_cursor', message: '游标格式无效，请使用服务端返回的 next_cursor 原样回传' },
        }));
        continue;
      }
      if (decoded.pkVals.length !== pkCols.length) {
        results.push(makeResult(def.path, 'error', requestH, permChanged, {
          error: { code: 'invalid_cursor', message: '游标主键段数量与资源不匹配' },
        }));
        continue;
      }
      // 游标绑定校验：resource / instance / member / permVersion / H 任一不匹配 → rebuild_required
      // H 不匹配：游标上界高于当前全局计数器（恢复旧备份/序号倒退）→ 无法继续该快照
      if (
        decoded.resource !== def.path ||
        decoded.instance !== instance ||
        decoded.memberId !== member.id ||
        decoded.permVersion !== permVersionForRes ||
        decoded.upperBound > requestH ||
        decoded.lastSeq > decoded.upperBound ||
        (isTrips && tripsPermChanged)
      ) {
        results.push(makeResult(def.path, 'rebuild_required', requestH, permChanged));
        continue;
      }
      H = decoded.upperBound;
      cursorPk = { seq: decoded.lastSeq, pkVals: decoded.pkVals };
      afterSeq = decoded.lastSeq;
    } else {
      afterSeq = typeof item.after_seq === 'number' ? item.after_seq : 0;
      // (c) 序列回退（恢复旧备份等）：客户端 after_seq 高于服务端当前上界 → 全量重建
      if (afterSeq > H) {
        results.push(makeResult(def.path, 'rebuild_required', H, permChanged));
        continue;
      }
      // (e) 已知权限版本变化：trips 从 after_seq=0 做全量可见快照
      if (isTrips && tripsPermChanged) afterSeq = 0;
    }

    // 全局预算已耗尽：本资源不执行，deferred 让客户端稍后重试（保持旧水位）
    const remainingRows = MAX_TOTAL_ROWS - usedRows;
    const remainingBytes = MAX_TOTAL_BYTES - usedBytes;
    if (remainingRows <= 0 || remainingBytes <= 0) {
      results.push(makeResult(def.path, 'deferred', H, permChanged, { has_more: true, next_cursor: null }));
      continue;
    }

    const rowCap = Math.min(MAX_ROWS_PER_RESOURCE, remainingRows);
    const cols = [...allColumns(def), 'change_seq'].join(', ');
    const vis = visibilityClause(def, member);
    const where: string[] = [vis.sql, 'change_seq <= ?'];
    const params: unknown[] = [...vis.params, H];
    if (cursorPk) {
      where.push(`(change_seq, ${pkQuoted}) > (${Array.from({ length: pkCols.length + 1 }, () => '?').join(', ')})`);
      params.push(cursorPk.seq, ...cursorPk.pkVals.map((v) => (v === null || v === undefined ? '' : String(v))));
    } else {
      where.push('change_seq > ?');
      params.push(afterSeq);
    }

    let fetched: Record<string, unknown>[];
    try {
      const t = performance.now();
      fetched = db
        .prepare(
          `SELECT ${cols} FROM ${def.table} WHERE ${where.join(' AND ')} ORDER BY change_seq ASC, ${pkQuoted} ASC LIMIT ?`,
        )
        .all(...params, rowCap + 1) as Record<string, unknown>[];
      sqlMs += performance.now() - t;
    } catch {
      // 单资源不可用（缺表/缺列/旧库半升级等）不得拖垮整批
      results.push(makeResult(def.path, 'error', H, permChanged, {
        error: { code: 'resource_unavailable', message: `资源 ${def.path} 暂不可用，请稍后再试` },
      }));
      continue;
    }

    const moreInDb = fetched.length > rowCap;
    const candidateRows = moreInDb ? fetched.slice(0, rowCap) : fetched;

    let outRows: Record<string, unknown>[];
    try {
      const t = performance.now();
      outRows = def.table === 'family_messages'
        ? decorateFamilyMessageRows(db, candidateRows, member)
        : candidateRows;
      sqlMs += performance.now() - t;
    } catch {
      results.push(makeResult(def.path, 'error', H, permChanged, {
        error: { code: 'resource_unavailable', message: `资源 ${def.path} 暂不可用，请稍后再试` },
      }));
      continue;
    }

    // 逐行计入 512KiB 体积预算（按 JSON 序列化后的 UTF-8 字节数估算）
    const includedRaw: Record<string, unknown>[] = [];
    const includedOut: Record<string, unknown>[] = [];
    let truncatedByBytes = false;
    let tooLarge = false;
    for (let i = 0; i < candidateRows.length; i += 1) {
      const raw = candidateRows[i]!;
      const out = outRows[i]!;
      const rowBytes = Buffer.byteLength(JSON.stringify(out), 'utf8') + 1;
      const remaining = MAX_TOTAL_BYTES - usedBytes;
      if (rowBytes > remaining) {
        if (includedRaw.length === 0 && rowBytes > MAX_TOTAL_BYTES - BASE_OVERHEAD_BYTES) {
          // 单行本身就超过总字节预算 → too_large（客户端回退旧单资源接口）
          tooLarge = true;
        } else {
          truncatedByBytes = true;
        }
        break;
      }
      usedBytes += rowBytes;
      includedRaw.push(raw);
      includedOut.push(out);
    }

    if (tooLarge) {
      results.push(makeResult(def.path, 'too_large', H, permChanged, {
        error: { code: 'row_too_large', message: `资源 ${def.path} 存在超过响应体积预算的单行，请改用单资源接口` },
      }));
      continue;
    }

    usedRows += includedOut.length;

    const hasMore = moreInDb || truncatedByBytes;
    const lastRaw = includedRaw.at(-1);
    let nextCursor: string | null = null;
    if (hasMore && lastRaw) {
      nextCursor = encodeBatchCursor(
        def.path,
        instance,
        member.id,
        permVersionForRes,
        H,
        Number(lastRaw['change_seq']),
        pkCols.map((c) => lastRaw[c] ?? null),
      );
    }

    if (includedOut.length > 0) {
      results.push(makeResult(def.path, 'ok', H, permChanged, {
        rows: includedOut,
        has_more: hasMore,
        next_cursor: hasMore ? nextCursor : null,
      }));
    } else if (hasMore) {
      // 预算不足一条也放不下（且不是单行过大）：deferred，保持旧水位重试，绝不返回 ok+0 行+has_more
      results.push(makeResult(def.path, 'deferred', H, permChanged, { has_more: true, next_cursor: null }));
    } else {
      results.push(makeResult(def.path, 'unchanged', H, permChanged));
    }
  }

  const payload = {
    protocol: 1,
    request_id: requestId,
    server_time: nowIso(),
    instance,
    generation,
    member: { id: member.id, name: member.name, role: member.role },
    perm_versions: currentPerms as Record<PermResource, number>,
    instance_changed: instanceChanged,
    timings_ms: { total: 0, sql: round1(sqlMs) },
    members: membersOut,
    briefing: briefingOut,
    results,
  };
  payload.timings_ms.total = round1(performance.now() - totalStart);
  return payload;
}
