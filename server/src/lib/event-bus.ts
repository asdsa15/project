/**
 * LifeOS v1.9 §4.1 轻量领域事件总线（单进程、同步派发）
 *
 * 设计要点
 * - `onEvent/offEvent/emit`（别名 `subscribe/publish`）：进程内监听器集合，逐个 try/catch 隔离，单个监听器抛错不影响其它监听器。
 * - `publishAfterCommit(db, event)`（别名 `emitAfterCommit`）：**只有 SQLite 事务提交成功后才派发**。
 *   首次调用（或 `installEventHooks(db)`）会把 better-sqlite3 实例的 `db.transaction` 包一层：
 *   事务函数执行期间 `publishAfterCommit` 把事件挂进当前事务作用域的队列；
 *   最外层事务函数正常返回（= COMMIT 已执行）后统一派发；抛错（= ROLLBACK）则整队丢弃。
 *   嵌套事务（savepoint）成功时事件并入父作用域，内层回滚只丢弃内层事件，外层回滚丢弃全部。
 *   不在事务中调用时立即同步派发并返回 true；在事务中排队时返回 false。
 *   注意：项目内所有写事务都经 `db.transaction(...)`；若有原生 `BEGIN/COMMIT` 手写事务，需在 COMMIT 后调用
 *   `flushPendingEvents(db)`（回滚时调用 `discardPendingEvents(db)`）。当前 server/src 无此写法。
 * - 事件对象：{ type, memberIds?, resourceType?, resourceId?, version?, payload? }。
 *   memberIds 语义：undefined = 广播给全员订阅者；数组 = 只发给列出的成员；空数组 = 无接收者。
 *   事件只携带类型/资源 ID/版本/少量非敏感元数据，**不放消息正文、标题、备注、金额等敏感正文**。
 * - `recordAutomationRun(db, eventKey, ruleName, status, payload)`：`automation_runs` 幂等落账（INSERT OR IGNORE + event_key UNIQUE），
 *   返回是否首次写入；重放同一 eventKey 不会重复产生副作用。
 */
import { randomUUID } from 'node:crypto';
import type BetterSqlite3 from 'better-sqlite3';
import { nowIso } from '../db/index.js';

export type Db = BetterSqlite3.Database;

export interface LifeOsEvent {
  type: string;
  /** undefined = 广播；数组 = 指定成员；[] = 无人接收 */
  memberIds?: string[];
  resourceType?: string;
  resourceId?: string;
  version?: number;
  payload?: Record<string, unknown>;
}

export type LifeOsEventListener = (event: LifeOsEvent) => void;

/* ------------------------------------------------------------------ */
/* 监听器                                                              */
/* ------------------------------------------------------------------ */

const listeners = new Set<LifeOsEventListener>();

/** 订阅领域事件；返回取消订阅函数。 */
export function onEvent(listener: LifeOsEventListener): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export function offEvent(listener: LifeOsEventListener): void {
  listeners.delete(listener);
}

/** 立即同步派发给所有监听器（绕过事务队列，仅用于事务外/测试；业务写入请用 publishAfterCommit）。 */
export function emit(event: LifeOsEvent): number {
  const evt = normalizeEvent(event);
  let delivered = 0;
  for (const listener of Array.from(listeners)) {
    try {
      listener(evt);
      delivered += 1;
    } catch (err) {
      console.error(`[event-bus] listener failed for event "${evt.type}":`, err);
    }
  }
  return delivered;
}

export const subscribe = onEvent;
export const publish = emit;

export function listenerCount(): number {
  return listeners.size;
}

function normalizeEvent(event: LifeOsEvent): LifeOsEvent {
  if (!event || typeof event !== 'object' || typeof event.type !== 'string' || event.type.length === 0) {
    throw new TypeError('event-bus: event.type must be a non-empty string');
  }
  const out: LifeOsEvent = { type: event.type };
  if (event.memberIds !== undefined) {
    out.memberIds = Array.from(
      new Set(
        (Array.isArray(event.memberIds) ? event.memberIds : []).filter(
          (m): m is string => typeof m === 'string' && m.length > 0,
        ),
      ),
    );
  }
  if (event.resourceType !== undefined) out.resourceType = event.resourceType;
  if (event.resourceId !== undefined) out.resourceId = event.resourceId;
  if (typeof event.version === 'number' && Number.isFinite(event.version)) out.version = event.version;
  if (event.payload !== undefined) out.payload = event.payload;
  return out;
}

/* ------------------------------------------------------------------ */
/* 事务提交后派发                                                      */
/* ------------------------------------------------------------------ */

interface TxnScope {
  db: Db;
  events: LifeOsEvent[];
}

const scopeStack: TxnScope[] = [];
/** 兜底：事务内但没有被包装事务作用域覆盖时（原生 BEGIN/COMMIT）暂存，下一次已提交的包装事务或显式 flush 时派发。 */
const orphanQueues = new WeakMap<Db, LifeOsEvent[]>();
const patchedDbs = new WeakSet<Db>();

type TxnFn = ((this: unknown, ...args: unknown[]) => unknown) & {
  default?: TxnFn;
  deferred?: TxnFn;
  immediate?: TxnFn;
  exclusive?: TxnFn;
  database?: Db;
};

function wrapTxnFunction(db: Db, txn: TxnFn): TxnFn {
  const make = (variant: TxnFn) =>
    function wrappedTransaction(this: unknown, ...args: unknown[]): unknown {
      return runInScope(db, () => variant.apply(this, args));
    };
  const wrapped = make(txn) as TxnFn;
  const deferred = txn.deferred ? make(txn.deferred) : wrapped;
  const immediate = txn.immediate ? make(txn.immediate) : wrapped;
  const exclusive = txn.exclusive ? make(txn.exclusive) : wrapped;
  Object.defineProperties(wrapped, {
    default: { value: wrapped },
    deferred: { value: deferred },
    immediate: { value: immediate },
    exclusive: { value: exclusive },
    database: { value: db, enumerable: true },
  });
  return wrapped;
}

/**
 * 幂等：给一个 better-sqlite3 Database 实例安装「事务提交后派发」包装（覆盖 db.transaction 返回的事务函数，
 * 包括 .default/.deferred/.immediate/.exclusive 变体）。`publishAfterCommit` 首次调用时会自动安装。
 */
export function installEventHooks(db: Db): void {
  if (patchedDbs.has(db)) return;
  patchedDbs.add(db);
  const originalFactory = db.transaction.bind(db) as unknown as (fn: (...args: unknown[]) => unknown) => TxnFn;
  const wrappedFactory = function transaction(fn: (...args: unknown[]) => unknown): TxnFn {
    const txn = originalFactory(fn);
    return wrapTxnFunction(db, txn);
  };
  (db as unknown as { transaction: unknown }).transaction = wrappedFactory;
}

export function isEventHooksInstalled(db: Db): boolean {
  return patchedDbs.has(db);
}

function currentScopeFor(db: Db): TxnScope | undefined {
  for (let i = scopeStack.length - 1; i >= 0; i -= 1) {
    const scope = scopeStack[i];
    if (scope && scope.db === db) return scope;
  }
  return undefined;
}

function runInScope<T>(db: Db, invoke: () => T): T {
  const scope: TxnScope = { db, events: [] };
  scopeStack.push(scope);
  let result: T;
  try {
    result = invoke();
  } catch (err) {
    const idx = scopeStack.lastIndexOf(scope);
    if (idx >= 0) scopeStack.splice(idx, 1);
    // 回滚：该作用域收集的事件全部丢弃
    throw err;
  }
  const idx = scopeStack.lastIndexOf(scope);
  if (idx >= 0) scopeStack.splice(idx, 1);
  const parent = scopeStack.length > 0 ? scopeStack[scopeStack.length - 1] : undefined;
  if (parent && parent.db === db) {
    // 嵌套事务（savepoint）成功：并入父作用域，由父事务的提交/回滚决定
    for (const evt of scope.events) parent.events.push(evt);
  } else {
    const orphan = orphanQueues.get(db);
    if (orphan && orphan.length > 0) {
      for (const evt of orphan.splice(0)) scope.events.push(evt);
    }
    for (const evt of scope.events) {
      try {
        deliver(evt);
      } catch (err) {
        console.error(`[event-bus] dispatch failed for event "${evt.type}":`, err);
      }
    }
  }
  return result;
}

function deliver(event: LifeOsEvent): void {
  for (const listener of Array.from(listeners)) {
    try {
      listener(event);
    } catch (err) {
      console.error(`[event-bus] listener failed for event "${event.type}":`, err);
    }
  }
}

/**
 * 事务提交后派发。返回值：true = 当前不在事务中、已立即派发；false = 已在当前事务作用域排队，提交成功后派发（回滚则丢弃）。
 */
export function publishAfterCommit(db: Db, event: LifeOsEvent): boolean {
  installEventHooks(db);
  const evt = normalizeEvent(event);
  if (db.inTransaction) {
    const scope = currentScopeFor(db);
    if (scope) {
      scope.events.push(evt);
      return false;
    }
    let q = orphanQueues.get(db);
    if (!q) {
      q = [];
      orphanQueues.set(db, q);
    }
    q.push(evt);
    return false;
  }
  deliver(evt);
  return true;
}

export const emitAfterCommit = publishAfterCommit;

/** 供手写 BEGIN/COMMIT 事务在 COMMIT 之后调用；仍在事务中时返回 0（不派发）。 */
export function flushPendingEvents(db: Db): number {
  if (db.inTransaction) return 0;
  const q = orphanQueues.get(db);
  if (!q || q.length === 0) return 0;
  const events = q.splice(0);
  for (const evt of events) deliver(evt);
  return events.length;
}

/** 供手写 BEGIN/ROLLBACK 事务回滚后丢弃孤儿队列。 */
export function discardPendingEvents(db: Db): number {
  const q = orphanQueues.get(db);
  if (!q || q.length === 0) return 0;
  const n = q.length;
  q.splice(0);
  return n;
}

/* ------------------------------------------------------------------ */
/* automation_runs 幂等落账                                            */
/* ------------------------------------------------------------------ */

/**
 * 幂等记录一次自动化规则执行。event_key 唯一：同一 eventKey 重放返回 false 且不覆盖首条记录。
 * status 约定：'applied'（已执行）| 'skipped'（无需处理）| 'failed'（处理异常）。
 */
export function recordAutomationRun(
  db: Db,
  eventKey: string,
  ruleName: string,
  status: string,
  payload?: unknown,
): boolean {
  const payloadJson = payload === undefined ? null : JSON.stringify(payload);
  const info = db
    .prepare(
      `INSERT OR IGNORE INTO automation_runs (id, event_key, rule_name, status, payload_json, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    )
    .run(randomUUID(), eventKey, ruleName, status, payloadJson, nowIso());
  return info.changes > 0;
}

export function hasAutomationRun(db: Db, eventKey: string): boolean {
  const row = db.prepare('SELECT 1 AS ok FROM automation_runs WHERE event_key = ? LIMIT 1').get(eventKey);
  return !!row;
}

/* ------------------------------------------------------------------ */
/* 事件构造器（只含 ID/版本/非敏感元数据，不含正文）                    */
/* ------------------------------------------------------------------ */

function parseMentions(raw: unknown): string[] {
  if (Array.isArray(raw)) return raw.filter((m): m is string => typeof m === 'string');
  if (typeof raw === 'string' && raw.length > 0) {
    try {
      const parsed: unknown = JSON.parse(raw);
      if (Array.isArray(parsed)) return parsed.filter((m): m is string => typeof m === 'string');
    } catch {
      /* ignore */
    }
  }
  return [];
}

function str(v: unknown): string | null {
  return typeof v === 'string' && v.length > 0 ? v : null;
}

function num(v: unknown, fallback: number): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : fallback;
}

/**
 * family_messages 行 → 事件。action: 'created' | 'edited' | 'pinned' | 'unpinned' | 'deleted' | 'restored' | 'linked_update'。
 * 广播给全员（family_messages 为全家可见）。payload 只含 action/seq/owner_id/reply_to_id/mentions/is_pinned/links，不含 content/image_url。
 */
export function familyMessageEvent(row: Record<string, unknown>, action: string, extra?: Record<string, unknown>): LifeOsEvent {
  const payload: Record<string, unknown> = {
    action,
    seq: row['seq'] === null || row['seq'] === undefined ? null : num(row['seq'], 0),
    owner_id: str(row['owner_id']),
    reply_to_id: str(row['reply_to_id']),
    mentions: parseMentions(row['mentions_json']),
    is_pinned: num(row['is_pinned'], 0) ? 1 : 0,
    linked_entity_type: str(row['linked_entity_type']),
    linked_entity_id: str(row['linked_entity_id']),
    ...(extra ?? {}),
  };
  return {
    type: 'family_message',
    // memberIds undefined → 广播所有已连接成员（发送者自己的其它标签页也需要同步）
    resourceType: 'family_message',
    resourceId: String(row['id'] ?? ''),
    version: num(row['change_seq'], 0),
    payload,
  };
}

/** task_handoffs 行 → 事件。action: 'offered' | 'accepted' | 'declined' | 'withdrawn' | 'completed'。只发给 owner + assignee。 */
export function taskHandoffEvent(row: Record<string, unknown>, action: string): LifeOsEvent {
  const ownerId = str(row['owner_id']);
  const assigneeId = str(row['assignee_id']);
  const memberIds = Array.from(new Set([ownerId, assigneeId].filter((m): m is string => !!m)));
  return {
    type: 'task_handoff',
    memberIds,
    resourceType: 'task_handoff',
    resourceId: String(row['id'] ?? ''),
    version: num(row['version'], 1),
    payload: {
      action,
      status: str(row['status']),
      owner_id: ownerId,
      assignee_id: assigneeId,
      source_type: str(row['source_type']),
      source_id: str(row['source_id']),
    },
  };
}
