/**
 * LifeOS 2.8.x · E3「本周还要决定什么」确定性决策队列（无 AI 依赖、无外部调用）
 *
 * 候选来源（每个 scope 分别收集，最多返回 3 条）：
 *   - task_handoff    : 尚未接受（status='offered'）的任务交接，有人正在等
 *     个人：assignee_id = 当前成员；家庭：全部仍在流转且双方成员有效的交接
 *   - todo            : 已逾期（due_date < 今天，北京时间）且未完成的待办
 *     个人：owner_id = 当前成员，或 owner_id 为空且未指派/指派给当前成员的共享待办
 *     家庭：仅 owner_id 为空的共享待办（hybrid 可见性规则）
 *   - subscription    : 生效中的订阅，next_billing_date 落在 [今天, 今天+7 天]
 *   - recurring_rule  : 生效中的周期规则，未来 7 天内有一次触发（仅个人，私有）
 *   - reimbursement   : 仅当 reimbursements 表存在时；open/partial 的待退款（仅个人，私有）
 *
 * 排序（确定性）：kind 优先级 handoff(0) > 逾期 todo(1) > refund(2) > renewal(3)；
 * 同优先级按到期日/逾期日升序（越早越紧急；无到期日排最后），再按等待起始时间/稳定 id 升序。
 *
 * 去重：同一底层来源（如 handoff.source_type='todo' + source_id 与 todo 本身）只保留排名最高的一条。
 * 隐私：家庭 scope 只读取共享数据；私有待办/报销/周期规则永不进入家庭队列；交接只输出标题摘要，
 *       不输出 note、金额或私有来源明细；家庭中引用私有来源的交接会被视为不可用而省略。
 *
 * 状态（weekly_decision_states，按 member_id + scope + item_id 隔离）：
 *   - done   : 永久隐藏该事项；todo 就地完成，handoff 就地接受，其余来源只记录已处理
 *   - snooze : 在 until（显式 UTC ISO）之前隐藏，到点自动重现
 *   - ignore : 仅隐藏当前自然周（周一起算，北京时间）；下一周自动重现
 *
 * 无任何 LLM / 网络 / 推送调用；空队列 should_notify=false，由调用方决定不推送。
 */
import type Database from 'better-sqlite3';
import { randomInt } from 'node:crypto';
import { addDaysYmd, shanghaiWeekStartYmd, shanghaiYmd } from './period.js';
import { HttpError, validDay } from './sync.js';
import { publishAfterCommit, taskHandoffEvent } from './event-bus.js';

type Db = Database.Database;
type Row = Record<string, unknown>;

export type WeeklyDecisionScope = 'personal' | 'family';
export type WeeklyDecisionKind = 'handoff' | 'todo' | 'renewal' | 'refund';
export type WeeklyDecisionSourceType =
  | 'task_handoff'
  | 'todo'
  | 'subscription'
  | 'recurring_rule'
  | 'reimbursement'
  | 'after_sales_item';
export type WeeklyDecisionAction = 'done' | 'snooze' | 'ignore';
export type WeeklyDecisionDoneMeaning = 'accept_handoff' | 'complete_todo' | 'acknowledge';

export type WeeklyDecisionItem = {
  /** 稳定 id：`<scope>:<source_type>:<source_id>[:<occurrence>]` */
  id: string;
  scope: WeeklyDecisionScope;
  kind: WeeklyDecisionKind;
  source_type: WeeklyDecisionSourceType;
  source_id: string;
  /** 到期日/触发日（YYYY-MM-DD），没有到期日时为 null */
  due: string | null;
  /** due 的别名，便于按 when 渲染 */
  when: string | null;
  /** 短摘要（家庭 scope 仅含授权共享信息，不含备注/金额/私有标题） */
  summary: string;
  /** 回到原记录的深链/路由提示 */
  route: string;
  route_hint: string;
  /** 原记录 API 路径 */
  api_path: string;
  /** 当前成员能否在本 scope 内对该事项执行 done */
  actionable: boolean;
  actions: WeeklyDecisionAction[];
  done_meaning: WeeklyDecisionDoneMeaning;
  rank: number;
};

export type WeeklyDecisionCounts = {
  /** 去重且未被 done/snooze/ignore 隐藏的可执行候选数 */
  visible: number;
  /** 实际返回条数（<=3） */
  shown: number;
  by_kind: Record<WeeklyDecisionKind, number>;
  hidden_done: number;
  hidden_snoozed: number;
  hidden_ignored: number;
};

export type WeeklyDecisionQueue = {
  scope: WeeklyDecisionScope;
  at: string;
  week_start: string;
  week_end: string;
  generated_at: string;
  items: WeeklyDecisionItem[];
  /** 无事可决定时为 false（调用方据此不推送） */
  should_notify: boolean;
  counts: WeeklyDecisionCounts;
};

/** 家庭周报可公开展示的聚合计数：只来自共享来源，不含任何私有明细。 */
export type FamilyWeeklyDecisionCounts = {
  waiting_handoffs: number;
  overdue_shared_todos: number;
  upcoming_subscriptions: number;
  total: number;
};

export type WeeklyDecisionReport = WeeklyDecisionQueue & {
  queue: WeeklyDecisionItem[];
  family_counts: FamilyWeeklyDecisionCounts;
};

export type WeeklyDecisionActionResult = {
  ok: true;
  action: WeeklyDecisionAction;
  item_id: string;
  scope: WeeklyDecisionScope;
  kind: WeeklyDecisionKind;
  source_type: WeeklyDecisionSourceType;
  source_id: string;
  handled: true;
  /** done 是否真正改写了原记录（todo 完成 / handoff 接受）；其余来源仅记录已处理 */
  source_mutated: boolean;
  done_meaning?: WeeklyDecisionDoneMeaning;
  until?: string;
  week_start?: string;
  reappears_on?: string;
  route: string;
  route_hint: string;
  source?: Row;
  already_done?: boolean;
};

export type WeeklyDecisionQueueOptions = {
  scope?: WeeklyDecisionScope;
  /** 评估时钟，ISO 时间或 YYYY-MM-DD（北京时间）；缺省为当前时间 */
  at?: string | Date;
  /** 仅内部/周报使用：指定 ignore 归属的周（周一 YYYY-MM-DD） */
  week_start?: string;
};

export type WeeklyDecisionReportOptions = {
  scope?: WeeklyDecisionScope;
  at?: string | Date;
  week_start?: string;
};

export type WeeklyDecisionActionInput = {
  id: string;
  action: unknown;
  until?: unknown;
  at?: unknown;
  scope?: unknown;
};

type InternalCandidate = Omit<WeeklyDecisionItem, 'rank'> & {
  _key: string;
  _bucket: number;
  _dateKey: string;
  _tie: string;
};

type StateRow = {
  item_id: string;
  action: string;
  until: string | null;
  week_start: string | null;
};

const HANDOFF_RECEIPT_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

/** 幂等建表：只新增本模块自己的状态表，不改动任何既有表。 */
export function ensureWeeklyDecisionsSchema(db: Db): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS weekly_decision_states (
      member_id   TEXT NOT NULL,
      scope       TEXT NOT NULL CHECK (scope IN ('personal','family')),
      item_id     TEXT NOT NULL,
      action      TEXT NOT NULL CHECK (action IN ('done','snooze','ignore')),
      source_type TEXT NOT NULL,
      source_id   TEXT NOT NULL,
      until       TEXT,
      week_start  TEXT,
      handled_at  TEXT NOT NULL,
      created_at  TEXT NOT NULL,
      updated_at  TEXT NOT NULL,
      PRIMARY KEY (member_id, scope, item_id)
    );
    CREATE INDEX IF NOT EXISTS ix_weekly_decision_states_member
      ON weekly_decision_states(member_id, scope, week_start);
  `);
}

// ---------------------------------------------------------------------------
// 基础工具
// ---------------------------------------------------------------------------

function str(v: unknown): string {
  return typeof v === 'string' ? v : '';
}

function isDeleted(row: Row): boolean {
  const v = row['deleted_at'];
  return v !== null && v !== undefined && String(v).trim() !== '';
}

function sanitizeText(raw: unknown, maxLen = 80): string {
  const s = str(raw).replace(/\s+/g, ' ').trim();
  if (s.length <= maxLen) return s;
  return `${s.slice(0, maxLen - 1)}…`;
}

function tableExists(db: Db, table: string): boolean {
  const row = db.prepare(`SELECT 1 AS x FROM sqlite_master WHERE type = 'table' AND name = ?`).get(table);
  return row !== undefined;
}

function tableColumns(db: Db, table: string): Set<string> {
  try {
    const rows = db.prepare(`PRAGMA table_info("${table.replace(/"/g, '')}")`).all() as Array<{ name?: string }>;
    return new Set(rows.map((r) => String(r.name ?? '')));
  } catch {
    return new Set();
  }
}

function ymdOrdinal(ymd: string): number {
  const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
  return Math.floor(Date.UTC(y, m - 1, d) / 86_400_000);
}

/**
 * 解析时间入参：
 *   - YYYY-MM-DD → 当天 00:00（北京时间）
 *   - 不带时区的日期时间 → 按北京时间
 *   - 带 Z / ±HH:MM 的 ISO → 原样
 * 返回 null 表示未提供。
 */
function parseDateInput(input: unknown, code: string, field: string): Date | null {
  if (input === undefined || input === null || input === '') return null;
  if (input instanceof Date) {
    if (!Number.isFinite(input.getTime())) throw new HttpError(400, code, `${field} 不是合法时间`);
    return input;
  }
  if (typeof input !== 'string') throw new HttpError(400, code, `${field} 不是合法时间`);
  let s = input.trim();
  if (s === '') return null;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
    if (!validDay(s)) throw new HttpError(400, code, `${field} 不是合法日期`);
    s = `${s}T00:00:00+08:00`;
  } else {
    const datePrefix = /^(\d{4}-\d{2}-\d{2})[T ]/.exec(s);
    if (datePrefix && !validDay(datePrefix[1] as string)) throw new HttpError(400, code, `${field} 不是合法日期`);
    if (/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?$/.test(s)) {
      s = `${s.replace(' ', 'T')}+08:00`;
    }
  }
  const ms = Date.parse(s);
  if (!Number.isFinite(ms)) throw new HttpError(400, code, `${field} 不是合法时间`);
  return new Date(ms);
}

function resolveAt(input: unknown, code: string): Date {
  return parseDateInput(input, code, 'at') ?? new Date();
}

function normalizeScope(input: unknown, code: string): WeeklyDecisionScope {
  if (input === undefined || input === null || input === '') return 'personal';
  if (input === 'personal' || input === 'family') return input;
  throw new HttpError(400, code, 'scope 只能是 personal 或 family');
}

function normalizeWeekStart(input: unknown, code: string): string {
  if (typeof input !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(input.trim()) || !validDay(input.trim())) {
    throw new HttpError(400, code, 'week_start 必须为 YYYY-MM-DD 格式的合法日期');
  }
  const ymd = input.trim();
  const dow = new Date(`${ymd}T00:00:00.000Z`).getUTCDay();
  if (dow !== 1) throw new HttpError(400, code, 'week_start 必须为周一');
  return ymd;
}

function assertActiveMember(db: Db, memberId: string): void {
  if (!memberId) throw new HttpError(401, 'unauthorized', '缺少登录成员');
  const row = db
    .prepare('SELECT 1 AS x FROM members WHERE id = ? AND deleted_at IS NULL AND is_active = 1')
    .get(memberId);
  if (!row) throw new HttpError(403, 'forbidden', '成员不存在或已停用');
}

// ---------------------------------------------------------------------------
// 候选收集
// ---------------------------------------------------------------------------

function handoffSummary(scope: WeeklyDecisionScope, assigneeId: string, assigneeName: string, memberId: string, title: string): string {
  const t = sanitizeText(title);
  if (scope === 'personal' || assigneeId === memberId) return `待你接手：${t}`;
  const name = sanitizeText(assigneeName, 20) || '家人';
  return `待${name}接手：${t}`;
}

/**
 * 校验交接所引用的底层来源是否仍可用/仍可见。
 * 个人 scope：对自己不可见的私有来源不作内容判断（队列只展示共享的交接标题，不泄露来源）；
 * 家庭 scope：私有来源（todo/reimbursement/recurring_rule）或已失效来源一律视为不可用 → 省略。
 */
function isHandoffSourceActionable(db: Db, handoff: Row, memberId: string, scope: WeeklyDecisionScope): boolean {
  const sourceType = str(handoff['source_type']).trim();
  const sourceId = str(handoff['source_id']).trim();
  if (!sourceId) return true; // 纯任务交接，无外部来源

  if (sourceType === 'todo') {
    const row = db.prepare('SELECT * FROM todos WHERE id = ?').get(sourceId) as Row | undefined;
    if (!row || isDeleted(row)) return false;
    const shared = row['owner_id'] === null || row['owner_id'] === undefined;
    const completed = Number(row['is_completed'] ?? 0) === 1;
    if (scope === 'family') return shared && !completed;
    const visible = shared || row['owner_id'] === memberId || row['assignee_id'] === memberId;
    if (!visible) return true;
    return !completed;
  }

  if (sourceType === 'reimbursement') {
    if (scope === 'family') return false; // 私有账务，绝不进入家庭队列
    if (!tableExists(db, 'reimbursements')) return false;
    const row = db.prepare('SELECT * FROM reimbursements WHERE id = ?').get(sourceId) as Row | undefined;
    if (!row || isDeleted(row)) return false;
    if (row['owner_id'] !== memberId) return true; // 不可见：仅展示交接本身
    const status = str(row['status']);
    return status === 'open' || status === 'partial';
  }

  if (sourceType === 'recurring_rule') {
    if (scope === 'family') return false; // 私有周期账
    const row = db.prepare('SELECT * FROM recurring_rules WHERE id = ?').get(sourceId) as Row | undefined;
    if (!row || isDeleted(row)) return false;
    if (row['owner_id'] !== memberId) return true;
    return Number(row['is_active'] ?? 0) === 1;
  }

  if (sourceType === 'subscription') {
    const row = db.prepare('SELECT * FROM subscriptions WHERE id = ?').get(sourceId) as Row | undefined;
    if (!row || isDeleted(row)) return false;
    return Number(row['is_active'] ?? 0) === 1;
  }

  if (sourceType === 'family_message') {
    const row = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(sourceId) as Row | undefined;
    return !!row && !isDeleted(row);
  }

  // 'task' 或未知来源类型：只以交接记录本身为准
  return true;
}

function collectHandoffCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope): InternalCandidate[] {
  const out: InternalCandidate[] = [];
  const sql = `
    SELECT h.*, a.name AS assignee_name
      FROM task_handoffs h
      JOIN members o ON o.id = h.owner_id AND o.deleted_at IS NULL AND o.is_active = 1
      JOIN members a ON a.id = h.assignee_id AND a.deleted_at IS NULL AND a.is_active = 1
     WHERE h.deleted_at IS NULL AND h.status = 'offered'
     ${scope === 'personal' ? 'AND h.assignee_id = ?' : ''}
  `;
  const rows = (scope === 'personal' ? db.prepare(sql).all(memberId) : db.prepare(sql).all()) as Row[];
  for (const h of rows) {
    if (!isHandoffSourceActionable(db, h, memberId, scope)) continue;
    const id = str(h['id']);
    const assigneeId = str(h['assignee_id']);
    const st = str(h['source_type']).trim();
    const sid = str(h['source_id']).trim();
    const due = str(h['due_date']).trim() || null;
    const createdYmd = shanghaiYmd(new Date(str(h['created_at']) || Date.now()));
    const underlying = st && sid && st !== 'task' ? `${st}:${sid}` : `task_handoff:${id}`;
    const actionable = scope === 'personal' || assigneeId === memberId;
    out.push({
      id: `${scope}:task_handoff:${id}`,
      scope,
      kind: 'handoff',
      source_type: 'task_handoff',
      source_id: id,
      due,
      when: due ?? createdYmd,
      summary: handoffSummary(scope, assigneeId, str(h['assignee_name']), memberId, str(h['title'])),
      route: `/task-handoffs/${encodeURIComponent(id)}`,
      route_hint: `/task-handoffs/${encodeURIComponent(id)}`,
      api_path: `/api/task-handoffs/${encodeURIComponent(id)}`,
      actionable,
      actions: actionable ? ['done', 'snooze', 'ignore'] : ['snooze', 'ignore'],
      done_meaning: 'accept_handoff',
      _key: underlying,
      _bucket: 0,
      _dateKey: due ?? '9999-12-31',
      _tie: str(h['created_at']) || '',
    });
  }
  return out;
}

function collectTodoCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope, today: string): InternalCandidate[] {
  const out: InternalCandidate[] = [];
  let rows: Row[];
  if (scope === 'family') {
    rows = db
      .prepare(
        `SELECT * FROM todos
          WHERE deleted_at IS NULL AND is_completed = 0
            AND owner_id IS NULL
            AND due_date IS NOT NULL AND TRIM(due_date) <> '' AND due_date < ?`,
      )
      .all(today) as Row[];
  } else {
    rows = db
      .prepare(
        `SELECT * FROM todos
          WHERE deleted_at IS NULL AND is_completed = 0
            AND due_date IS NOT NULL AND TRIM(due_date) <> '' AND due_date < ?
            AND (owner_id = ? OR (owner_id IS NULL AND (assignee_id IS NULL OR assignee_id = ?)))`,
      )
      .all(today, memberId, memberId) as Row[];
  }
  for (const t of rows) {
    const id = str(t['id']);
    const due = str(t['due_date']).slice(0, 10);
    const overdueDays = Math.max(1, ymdOrdinal(today) - ymdOrdinal(due));
    out.push({
      id: `${scope}:todo:${id}`,
      scope,
      kind: 'todo',
      source_type: 'todo',
      source_id: id,
      due,
      when: due,
      summary: `已逾期${overdueDays}天：${sanitizeText(t['title'])}`,
      route: `/todos/${encodeURIComponent(id)}`,
      route_hint: `/todos/${encodeURIComponent(id)}`,
      api_path: `/api/todos/${encodeURIComponent(id)}`,
      actionable: true,
      actions: ['done', 'snooze', 'ignore'],
      done_meaning: 'complete_todo',
      _key: `todo:${id}`,
      _bucket: 1,
      _dateKey: due,
      _tie: '',
    });
  }
  return out;
}

function collectSubscriptionCandidates(db: Db, scope: WeeklyDecisionScope, today: string): InternalCandidate[] {
  const out: InternalCandidate[] = [];
  const until = addDaysYmd(today, 7);
  const rows = db
    .prepare(
      `SELECT id, name, next_billing_date FROM subscriptions
        WHERE deleted_at IS NULL AND is_active = 1
          AND next_billing_date IS NOT NULL AND TRIM(next_billing_date) <> ''
          AND next_billing_date >= ? AND next_billing_date <= ?`,
    )
    .all(today, until) as Row[];
  for (const s of rows) {
    const id = str(s['id']);
    const due = str(s['next_billing_date']).slice(0, 10);
    out.push({
      // 订阅没有 owner，是共享表；个人与家庭两种 scope 都可以出现，状态按 scope 隔离。
      id: `${scope}:subscription:${id}:${due}`,
      scope,
      kind: 'renewal',
      source_type: 'subscription',
      source_id: id,
      due,
      when: due,
      summary: `即将续费：${sanitizeText(s['name'])}`,
      route: `/subscriptions/${encodeURIComponent(id)}`,
      route_hint: `/subscriptions/${encodeURIComponent(id)}`,
      api_path: `/api/subscriptions/${encodeURIComponent(id)}`,
      actionable: true,
      actions: ['done', 'snooze', 'ignore'],
      done_meaning: 'acknowledge',
      _key: `subscription:${id}`,
      _bucket: 3,
      _dateKey: due,
      _tie: '',
    });
  }
  return out;
}

function nextRecurringOccurrence(rule: Row, today: string, until: string): string | null {
  const start = str(rule['start_date']).slice(0, 10);
  const end = str(rule['end_date']).slice(0, 10);
  const domRaw = Number(rule['day_of_month']);
  const dom = Number.isFinite(domRaw) ? Math.max(1, Math.trunc(domRaw)) : 1;
  for (let i = 0; i <= 7; i++) {
    const ymd = addDaysYmd(today, i);
    if (ymd < start) continue;
    if (end && ymd > end) continue;
    const [y, m, d] = ymd.split('-').map(Number) as [number, number, number];
    const daysInMonth = new Date(Date.UTC(y, m, 0)).getUTCDate();
    const triggerDay = Math.min(dom, daysInMonth);
    if (d === triggerDay) return ymd;
  }
  void until;
  return null;
}

function collectRecurringCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope, today: string): InternalCandidate[] {
  if (scope !== 'personal') return []; // 私有周期账，绝不进入家庭队列
  const out: InternalCandidate[] = [];
  const until = addDaysYmd(today, 7);
  const rows = db
    .prepare(
      `SELECT id, name, type, day_of_month, start_date, end_date FROM recurring_rules
        WHERE deleted_at IS NULL AND is_active = 1 AND owner_id = ?
          AND start_date <= ? AND (end_date IS NULL OR end_date = '' OR end_date >= ?)`,
    )
    .all(memberId, until, today) as Row[];
  for (const r of rows) {
    const id = str(r['id']);
    const occurrence = nextRecurringOccurrence(r, today, until);
    if (!occurrence) continue;
    const isExpense = str(r['type']) !== 'income';
    out.push({
      id: `${scope}:recurring_rule:${id}:${occurrence}`,
      scope,
      kind: 'renewal',
      source_type: 'recurring_rule',
      source_id: id,
      due: occurrence,
      when: occurrence,
      summary: `${isExpense ? '即将扣款' : '即将入账'}：${sanitizeText(r['name'])}`,
      route: `/recurring-rules/${encodeURIComponent(id)}`,
      route_hint: `/recurring-rules/${encodeURIComponent(id)}`,
      api_path: `/api/recurring-rules/${encodeURIComponent(id)}`,
      actionable: true,
      actions: ['done', 'snooze', 'ignore'],
      done_meaning: 'acknowledge',
      _key: `recurring_rule:${id}`,
      _bucket: 3,
      _dateKey: occurrence,
      _tie: '',
    });
  }
  return out;
}

function yuanText(cents: number): string {
  return (Math.max(0, Math.round(cents)) / 100).toFixed(2);
}

/**
 * 报销待到账：只取本人名下 open/partial 的报销单。
 * 摘要文案与退款/售后明确区分；部分到账时带出剩余金额（分 → 元，保留两位）。
 */
function collectReimbursementCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope): InternalCandidate[] {
  if (scope !== 'personal') return []; // 私有账务，绝不进入家庭队列
  if (!tableExists(db, 'reimbursements')) return []; // 模块表不存在时静默跳过，不硬依赖
  const cols = tableColumns(db, 'reimbursements');
  if (!cols.has('id') || !cols.has('owner_id') || !cols.has('title') || !cols.has('status')) return [];
  const dueExpr = cols.has('due_date') ? 'due_date' : 'NULL AS due_date';
  const expectedExpr = cols.has('expected_amount_cents') ? 'expected_amount_cents' : 'NULL AS expected_amount_cents';
  const settledExpr = cols.has('settled_amount_cents') ? 'settled_amount_cents' : 'NULL AS settled_amount_cents';
  const deletedClause = cols.has('deleted_at') ? 'AND deleted_at IS NULL' : '';
  const rows = db
    .prepare(
      `SELECT id, title, status, ${dueExpr}, ${expectedExpr}, ${settledExpr} FROM reimbursements
        WHERE owner_id = ? AND status IN ('open','partial') ${deletedClause}`,
    )
    .all(memberId) as Row[];
  const out: InternalCandidate[] = [];
  for (const r of rows) {
    const id = str(r['id']);
    const due = str(r['due_date']).trim().slice(0, 10) || null;
    const partial = str(r['status']) === 'partial';
    let partialLabel = '部分到账';
    if (partial) {
      const expected = Number(r['expected_amount_cents']);
      const settled = Number(r['settled_amount_cents']);
      if (Number.isFinite(expected) && Number.isFinite(settled)) {
        const remaining = Math.max(0, Math.round(expected) - Math.max(0, Math.round(settled)));
        if (remaining > 0) partialLabel = `部分到账，剩余 ${yuanText(remaining)} 元`;
      }
    }
    out.push({
      id: `${scope}:reimbursement:${id}`,
      scope,
      kind: 'refund',
      source_type: 'reimbursement',
      source_id: id,
      due,
      when: due,
      summary: `${partial ? `报销待到账（${partialLabel}）` : '报销待到账'}：${sanitizeText(r['title'])}`,
      route: `/reimbursements/${encodeURIComponent(id)}`,
      route_hint: `/reimbursements/${encodeURIComponent(id)}`,
      api_path: `/api/reimbursements/${encodeURIComponent(id)}`,
      actionable: true,
      actions: ['done', 'snooze', 'ignore'],
      done_meaning: 'acknowledge',
      _key: `reimbursement:${id}`,
      _bucket: 2,
      _dateKey: due ?? '9999-12-31',
      _tie: '',
    });
  }
  return out;
}

/**
 * 售后退货待到账：仅本人售后单中 resolution='return' 且状态为
 * awaiting_refund / partially_refunded、剩余可退金额 > 0 的条目。
 *
 * - 寄回（return_shipped）、换货、资产、保修、已结清条目一律不算退款待到账；
 * - 实际到账只认 after_sales_refunds 的登记（与已确认流水关联是售后模块的职责），
 *   本收集器只做只读投影，不写任何售后/退款表；
 * - 身份用「原售后单 id + 条目 id」复合，避免同名条目或跨单冲突；
 * - 期限只取条目上已确认的 deadline，缺失/非法时为 null（不猜、不用今天兜底）；
 * - 仅进入本人 personal 队列，绝不进入 family。
 */
function collectAfterSalesItemCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope): InternalCandidate[] {
  if (scope !== 'personal') return [];
  if (!tableExists(db, 'after_sales_cases') || !tableExists(db, 'after_sales_items')) return [];
  const caseCols = tableColumns(db, 'after_sales_cases');
  const itemCols = tableColumns(db, 'after_sales_items');
  for (const col of ['id', 'owner_id', 'title']) {
    if (!caseCols.has(col)) return [];
  }
  for (const col of ['id', 'case_id', 'owner_id', 'name', 'resolution', 'status', 'refundable_cents']) {
    if (!itemCols.has(col)) return [];
  }
  const itemDeadlineExpr = itemCols.has('deadline') ? 'i.deadline AS item_deadline' : 'NULL AS item_deadline';
  const caseDeadlineExpr = caseCols.has('deadline') ? 'c.deadline AS case_deadline' : 'NULL AS case_deadline';
  const refundsReady = tableExists(db, 'after_sales_refunds') && tableColumns(db, 'after_sales_refunds').has('amount_cents');
  const refundedExpr = refundsReady
    ? `COALESCE((SELECT SUM(r.amount_cents) FROM after_sales_refunds r
                 WHERE r.item_id = i.id AND r.case_id = i.case_id AND r.owner_id = i.owner_id), 0)`
    : '0';
  const rows = db
    .prepare(
      `SELECT i.id AS item_id, i.case_id AS case_id, i.name AS item_name, i.status AS status,
              i.refundable_cents AS refundable_cents, ${itemDeadlineExpr}, ${caseDeadlineExpr},
              c.title AS case_title, ${refundedExpr} AS refunded_cents
         FROM after_sales_items i
         JOIN after_sales_cases c ON c.id = i.case_id AND c.owner_id = i.owner_id
        WHERE i.owner_id = ? AND i.resolution = 'return'
          AND i.status IN ('awaiting_refund','partially_refunded')`,
    )
    .all(memberId) as Row[];
  const out: InternalCandidate[] = [];
  for (const r of rows) {
    const caseId = str(r['case_id']);
    const itemId = str(r['item_id']);
    if (!caseId || !itemId) continue;
    const refundableRaw = Number(r['refundable_cents']);
    const refundedRaw = Number(r['refunded_cents']);
    const refundable = Number.isFinite(refundableRaw) ? Math.max(0, Math.round(refundableRaw)) : 0;
    const refunded = Number.isFinite(refundedRaw) ? Math.max(0, Math.round(refundedRaw)) : 0;
    // 与 after-sales.ts computeAfterSalesItemMoney 同口径：已退封顶于可退，剩余 > 0 才算待收。
    const remaining = refundable - Math.min(refundable, refunded);
    if (remaining <= 0) continue;
    const deadlineRaw = str(r['item_deadline']).trim().slice(0, 10);
    const due = validDay(deadlineRaw) ? deadlineRaw : null;
    const sourceId = `${caseId}:${itemId}`;
    const status = str(r['status']);
    const partial = status === 'partially_refunded';
    const itemName = sanitizeText(r['item_name']);
    out.push({
      // 稳定 id：<scope>:after_sales_item:<case_id>:<item_id>。
      id: `${scope}:after_sales_item:${sourceId}`,
      scope,
      kind: 'refund',
      source_type: 'after_sales_item',
      source_id: sourceId,
      due,
      when: due,
      summary: `${partial ? `售后退货部分到账（剩余 ${yuanText(remaining)} 元）` : '售后退货待到账'}：${itemName}`,
      route: `/after-sales/${encodeURIComponent(caseId)}/${encodeURIComponent(itemId)}`,
      route_hint: `/after-sales/${encodeURIComponent(caseId)}/${encodeURIComponent(itemId)}`,
      api_path: `/api/after-sales/${encodeURIComponent(caseId)}`,
      actionable: true,
      actions: ['done', 'snooze', 'ignore'],
      done_meaning: 'acknowledge',
      _key: `after_sales_item:${caseId}:${itemId}`,
      _bucket: 2,
      _dateKey: due ?? '9999-12-31',
      _tie: '',
    });
  }
  return out;
}

function compareCandidates(a: InternalCandidate, b: InternalCandidate): number {
  if (a._bucket !== b._bucket) return a._bucket - b._bucket;
  if (a._dateKey !== b._dateKey) return a._dateKey < b._dateKey ? -1 : 1;
  if (a._tie !== b._tie) return a._tie < b._tie ? -1 : 1;
  if (a.id === b.id) return 0;
  return a.id < b.id ? -1 : 1;
}

/** 收集 + 排序 + 底层来源去重（保留排名最高的一条）。不做状态过滤。 */
function collectUniqueCandidates(db: Db, memberId: string, scope: WeeklyDecisionScope, at: Date): InternalCandidate[] {
  const today = shanghaiYmd(at);
  const all: InternalCandidate[] = [
    ...collectHandoffCandidates(db, memberId, scope),
    ...collectTodoCandidates(db, memberId, scope, today),
    ...collectReimbursementCandidates(db, memberId, scope),
    ...collectAfterSalesItemCandidates(db, memberId, scope),
    ...collectSubscriptionCandidates(db, scope, today),
    ...collectRecurringCandidates(db, memberId, scope, today),
  ];
  all.sort(compareCandidates);
  const seen = new Set<string>();
  const unique: InternalCandidate[] = [];
  for (const c of all) {
    if (seen.has(c._key)) continue;
    seen.add(c._key);
    unique.push(c);
  }
  return unique;
}

function toPublicItem(c: InternalCandidate, rank: number): WeeklyDecisionItem {
  return {
    id: c.id,
    scope: c.scope,
    kind: c.kind,
    source_type: c.source_type,
    source_id: c.source_id,
    due: c.due,
    when: c.when,
    summary: c.summary,
    route: c.route,
    route_hint: c.route_hint,
    api_path: c.api_path,
    actionable: c.actionable,
    actions: [...c.actions],
    done_meaning: c.done_meaning,
    rank,
  };
}

function loadStates(db: Db, memberId: string, scope: WeeklyDecisionScope): Map<string, StateRow> {
  const rows = db
    .prepare('SELECT item_id, action, until, week_start FROM weekly_decision_states WHERE member_id = ? AND scope = ?')
    .all(memberId, scope) as StateRow[];
  return new Map(rows.map((r) => [String(r.item_id), r]));
}

function computeQueue(db: Db, memberId: string, scope: WeeklyDecisionScope, at: Date, weekStart: string): WeeklyDecisionQueue {
  ensureWeeklyDecisionsSchema(db);
  const unique = collectUniqueCandidates(db, memberId, scope, at);
  const states = loadStates(db, memberId, scope);
  const atMs = at.getTime();

  const visible: InternalCandidate[] = [];
  // done 计数来自状态表：todo/handoff 完成后原记录本身已不再是候选，仍应计入"已处理"。
  let hiddenDone = 0;
  for (const st of states.values()) {
    if (st.action === 'done') hiddenDone += 1;
  }
  let hiddenSnoozed = 0;
  let hiddenIgnored = 0;
  const byKind: Record<WeeklyDecisionKind, number> = { handoff: 0, todo: 0, renewal: 0, refund: 0 };

  for (const c of unique) {
    const st = states.get(c.id);
    if (st) {
      if (st.action === 'done') continue;
      if (st.action === 'ignore' && st.week_start === weekStart) {
        hiddenIgnored += 1;
        continue;
      }
      if (st.action === 'snooze' && st.until) {
        const untilMs = Date.parse(st.until);
        if (Number.isFinite(untilMs) && atMs < untilMs) {
          hiddenSnoozed += 1;
          continue;
        }
      }
    }
    visible.push(c);
    byKind[c.kind] += 1;
  }

  const items = visible.slice(0, 3).map((c, i) => toPublicItem(c, i + 1));
  return {
    scope,
    at: at.toISOString(),
    week_start: weekStart,
    week_end: addDaysYmd(weekStart, 6),
    generated_at: new Date().toISOString(),
    items,
    should_notify: items.length > 0,
    counts: {
      visible: visible.length,
      shown: items.length,
      by_kind: byKind,
      hidden_done: hiddenDone,
      hidden_snoozed: hiddenSnoozed,
      hidden_ignored: hiddenIgnored,
    },
  };
}

// ---------------------------------------------------------------------------
// 对外纯函数
// ---------------------------------------------------------------------------

/** GET /api/weekly-decisions 的核心：按成员与 scope 返回最多 3 条待决定事项。 */
export function buildWeeklyDecisionQueue(
  db: Db,
  member: { id: string },
  opts: WeeklyDecisionQueueOptions = {},
): WeeklyDecisionQueue {
  const scope = normalizeScope(opts.scope, 'invalid_query');
  const at = resolveAt(opts.at, 'invalid_query');
  const weekStart =
    opts.week_start !== undefined
      ? normalizeWeekStart(opts.week_start, 'invalid_query')
      : shanghaiWeekStartYmd(shanghaiYmd(at));
  assertActiveMember(db, member?.id ?? '');
  return computeQueue(db, member.id, scope, at, weekStart);
}

/** GET /api/weekly-decisions/weekly 的核心：队列 + 仅聚合数字的安全家庭计数。 */
export function getWeeklyDecisionReport(
  db: Db,
  member: { id: string },
  opts: WeeklyDecisionReportOptions = {},
): WeeklyDecisionReport {
  const scope = normalizeScope(opts.scope, 'invalid_query');
  const at = resolveAt(opts.at, 'invalid_query');
  const weekStart =
    opts.week_start !== undefined
      ? normalizeWeekStart(opts.week_start, 'invalid_query')
      : shanghaiWeekStartYmd(shanghaiYmd(at));
  assertActiveMember(db, member?.id ?? '');
  const queue = computeQueue(db, member.id, scope, at, weekStart);

  // 家庭聚合计数：只基于共享来源（handoff / 共享 todo / 订阅），不受当前成员个人 ignore/snooze 影响。
  const familyUnique = collectUniqueCandidates(db, member.id, 'family', at);
  const familyCounts: FamilyWeeklyDecisionCounts = {
    waiting_handoffs: 0,
    overdue_shared_todos: 0,
    upcoming_subscriptions: 0,
    total: familyUnique.length,
  };
  for (const c of familyUnique) {
    if (c.kind === 'handoff') familyCounts.waiting_handoffs += 1;
    else if (c.kind === 'todo') familyCounts.overdue_shared_todos += 1;
    else if (c.kind === 'renewal' && c.source_type === 'subscription') familyCounts.upcoming_subscriptions += 1;
  }
  return { ...queue, queue: queue.items, family_counts: familyCounts };
}

function upsertState(
  db: Db,
  memberId: string,
  candidate: InternalCandidate,
  action: WeeklyDecisionAction,
  until: string | null,
  weekStart: string | null,
  handledAt: string,
): void {
  db.prepare(
    `INSERT INTO weekly_decision_states
       (member_id, scope, item_id, action, source_type, source_id, until, week_start, handled_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(member_id, scope, item_id) DO UPDATE SET
       action = excluded.action,
       source_type = excluded.source_type,
       source_id = excluded.source_id,
       until = excluded.until,
       week_start = excluded.week_start,
       handled_at = excluded.handled_at,
       updated_at = excluded.updated_at`,
  ).run(
    memberId,
    candidate.scope,
    candidate.id,
    action,
    candidate.source_type,
    candidate.source_id,
    until,
    weekStart,
    handledAt,
    handledAt,
    handledAt,
  );
}

function randomReceiptSegment(len: number): string {
  let out = '';
  for (let i = 0; i < len; i++) out += HANDOFF_RECEIPT_ALPHABET[randomInt(HANDOFF_RECEIPT_ALPHABET.length)];
  return out;
}

function acceptedReceiptOf(db: Db, row: Row, at: Date): string {
  let base = str(row['receipt_no']).trim();
  if (!base) {
    const day = shanghaiYmd(at).replace(/-/g, '');
    for (let attempt = 0; attempt < 20 && !base; attempt++) {
      const candidate = `HO-${day}-${randomReceiptSegment(4)}`;
      if (!db.prepare('SELECT 1 AS x FROM task_handoffs WHERE receipt_no = ? LIMIT 1').get(candidate)) base = candidate;
    }
    if (!base) base = `HO-${day}-${randomReceiptSegment(8)}`;
  }
  return base.endsWith('-A') ? base : `${base}-A`;
}

/** 完成待办：与资源写层一致，写入 is_completed=1 / completed_at / updated_at。 */
function completeTodo(db: Db, todoId: string, atIso: string): { mutated: boolean; alreadyDone: boolean } {
  const info = db
    .prepare(
      `UPDATE todos SET is_completed = 1, completed_at = ?, updated_at = ?
        WHERE id = ? AND deleted_at IS NULL AND is_completed = 0`,
    )
    .run(atIso, atIso, todoId) as { changes: number };
  if (info.changes > 0) return { mutated: true, alreadyDone: false };
  const row = db.prepare('SELECT * FROM todos WHERE id = ?').get(todoId) as Row | undefined;
  if (!row || isDeleted(row)) throw new HttpError(404, 'not_found', '待办不存在或已删除');
  if (Number(row['is_completed'] ?? 0) === 1) return { mutated: false, alreadyDone: true };
  throw new HttpError(409, 'conflict', '待办状态已变化，请刷新后重试');
}

/** 接受交接：沿用 /api/task-handoffs/:id/respond 的状态迁移（offered → accepted，version+1，回执加 -A）。 */
function acceptHandoff(db: Db, handoffId: string, memberId: string, at: Date): { mutated: boolean; alreadyDone: boolean; fresh: Row | null } {
  const atIso = at.toISOString();
  const run = db.transaction((): { mutated: boolean; alreadyDone: boolean; fresh: Row | null; changed: boolean } => {
    const cur = db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(handoffId) as Row | undefined;
    if (!cur || isDeleted(cur)) throw new HttpError(404, 'not_found', '交接不存在或已删除');
    if (cur['status'] !== 'offered') {
      if (cur['status'] === 'accepted' && cur['accepted_by'] === memberId) {
        return { mutated: false, alreadyDone: true, fresh: cur, changed: false };
      }
      throw new HttpError(409, 'conflict', '交接状态已变化，请刷新后重试');
    }
    if (cur['assignee_id'] !== memberId) throw new HttpError(403, 'forbidden', '只有接手人可以接受交接');
    const version = Number(cur['version'] ?? 0);
    const receipt = acceptedReceiptOf(db, cur, at);
    const info = db
      .prepare(
        `UPDATE task_handoffs
            SET status = 'accepted', version = COALESCE(version, 0) + 1,
                accepted_by = ?, receipt_no = ?, responded_at = ?, updated_at = ?
          WHERE id = ? AND COALESCE(version, 0) = ? AND status = 'offered' AND deleted_at IS NULL`,
      )
      .run(memberId, receipt, atIso, atIso, handoffId, version) as { changes: number };
    if (info.changes === 0) throw new HttpError(409, 'conflict', '交接状态已变化，请刷新后重试');
    const fresh = (db.prepare('SELECT * FROM task_handoffs WHERE id = ?').get(handoffId) as Row | undefined) ?? null;
    return { mutated: true, alreadyDone: false, fresh, changed: true };
  });
  const result = run();
  if (result.changed && result.fresh) publishAfterCommit(db, taskHandoffEvent(result.fresh, 'accept'));
  return { mutated: result.mutated, alreadyDone: result.alreadyDone, fresh: result.fresh };
}

/** POST /api/weekly-decisions/:id/action 的核心。 */
export function applyWeeklyDecisionAction(
  db: Db,
  member: { id: string },
  input: WeeklyDecisionActionInput,
): WeeklyDecisionActionResult {
  ensureWeeklyDecisionsSchema(db);
  assertActiveMember(db, member?.id ?? '');
  const memberId = member.id;

  const actionRaw = typeof input.action === 'string' ? input.action.trim() : '';
  if (actionRaw !== 'done' && actionRaw !== 'snooze' && actionRaw !== 'ignore') {
    throw new HttpError(400, 'invalid_body', 'action 只能是 done / snooze / ignore');
  }
  const action = actionRaw as WeeklyDecisionAction;

  const id = typeof input.id === 'string' ? input.id.trim() : '';
  if (!id) throw new HttpError(400, 'invalid_body', 'id 不能为空');
  const idScopePart = id.split(':')[0] ?? '';
  let scope: WeeklyDecisionScope;
  if (input.scope !== undefined && input.scope !== null && input.scope !== '') {
    scope = normalizeScope(input.scope, 'invalid_body');
    if (idScopePart !== scope) throw new HttpError(400, 'invalid_body', 'scope 与事项 id 不一致');
  } else {
    if (idScopePart !== 'personal' && idScopePart !== 'family') {
      throw new HttpError(400, 'invalid_body', '事项 id 不合法');
    }
    scope = idScopePart;
  }

  const at = resolveAt(input.at, 'invalid_body');
  const atIso = at.toISOString();
  const atWeekStart = shanghaiWeekStartYmd(shanghaiYmd(at));

  const candidates = collectUniqueCandidates(db, memberId, scope, at);
  const candidate = candidates.find((c) => c.id === id);
  if (!candidate) {
    throw new HttpError(404, 'not_found', '待决定事项不存在、已完成或已无权处理');
  }

  if (action === 'done') {
    if (!candidate.actionable) {
      throw new HttpError(403, 'forbidden', '当前成员无权完成该事项');
    }
    let sourceMutated = false;
    let alreadyDone = false;
    let source: Row | undefined;
    if (candidate.source_type === 'todo') {
      const r = completeTodo(db, candidate.source_id, atIso);
      sourceMutated = r.mutated;
      alreadyDone = r.alreadyDone;
    } else if (candidate.source_type === 'task_handoff') {
      const r = acceptHandoff(db, candidate.source_id, memberId, at);
      sourceMutated = r.mutated;
      alreadyDone = r.alreadyDone;
      if (r.fresh) {
        source = {
          id: r.fresh['id'],
          status: r.fresh['status'],
          version: r.fresh['version'],
          accepted_by: r.fresh['accepted_by'],
          receipt_no: r.fresh['receipt_no'],
          responded_at: r.fresh['responded_at'],
          updated_at: r.fresh['updated_at'],
        };
      }
    }
    // 订阅/周期规则/报销没有安全的"一键完成"语义：只记录 handled，不伪造续费/到账/退款写入。
    upsertState(db, memberId, candidate, 'done', null, atWeekStart, atIso);
    return {
      ok: true,
      action,
      item_id: id,
      scope,
      kind: candidate.kind,
      source_type: candidate.source_type,
      source_id: candidate.source_id,
      handled: true,
      source_mutated: sourceMutated,
      done_meaning: candidate.done_meaning,
      route: candidate.route,
      route_hint: candidate.route_hint,
      ...(source ? { source } : {}),
      ...(alreadyDone ? { already_done: true } : {}),
    };
  }

  if (action === 'snooze') {
    const until = parseDateInput(input.until, 'invalid_body', 'until');
    if (!until) throw new HttpError(400, 'invalid_body', 'snooze 必须提供 until（下次出现时间）');
    if (until.getTime() <= at.getTime()) {
      throw new HttpError(400, 'invalid_body', 'until 必须晚于当前时间');
    }
    const untilIso = until.toISOString();
    upsertState(db, memberId, candidate, 'snooze', untilIso, null, atIso);
    return {
      ok: true,
      action,
      item_id: id,
      scope,
      kind: candidate.kind,
      source_type: candidate.source_type,
      source_id: candidate.source_id,
      handled: true,
      source_mutated: false,
      until: untilIso,
      route: candidate.route,
      route_hint: candidate.route_hint,
    };
  }

  // ignore：只隐藏当前自然周
  upsertState(db, memberId, candidate, 'ignore', null, atWeekStart, atIso);
  return {
    ok: true,
    action,
    item_id: id,
    scope,
    kind: candidate.kind,
    source_type: candidate.source_type,
    source_id: candidate.source_id,
    handled: true,
    source_mutated: false,
    week_start: atWeekStart,
    reappears_on: addDaysYmd(atWeekStart, 7),
    route: candidate.route,
    route_hint: candidate.route_hint,
  };
}
