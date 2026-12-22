/**
 * 自动化规则引擎（方案第 3 节 #2、#5）：
 *  1. 扫描临期周期订阅（subscriptions）与证件/保单（certificates），
 *     自动生成全家共享待办（按 source_key 去重）并推送家庭群 Webhook。
 *  2. 重算所有活跃目标（goals.current_value 派生缓存）：
 *     - finance   → 家庭账本已确认净结余（收入 - 支出，或正值）
 *     - sleep     → 本人近 30 天睡眠 ≥ 7h（420 分钟）的达标天数
 *     - screen    → 本人近 30 天屏幕时长 ≤ 4h（240 分钟）的达标天数
 *     - milestone → 绑定该 goal_id 的已完成待办数
 */
import { randomUUID } from 'node:crypto';
import { getDb, nowIso } from '../db/index.js';
import { todayCnDate } from './briefing.js';
import { sendSharedWebhook } from './notify.js';
import { addDaysYmd } from './period.js';
import {
  onEvent, publishAfterCommit, recordAutomationRun, familyMessageEvent, type LifeOsEvent,
} from './event-bus.js';

export type RulesRunSummary = {
  date: string;
  subTodosCreated: number;
  certTodosCreated: number;
  goalsUpdated: number;
};

function daysBetween(fromYmd: string, toYmd: string): number {
  const a = Date.parse(`${fromYmd}T00:00:00Z`);
  const b = Date.parse(`${toYmd}T00:00:00Z`);
  return Math.floor((b - a) / 86_400_000);
}

export function runAutomationRules(date = todayCnDate()): RulesRunSummary {
  const db = getDb();
  const ts = nowIso();
  // v1.9：定时兜底入口同时确保事件驱动规则已订阅（幂等）；原有定时扫描逻辑保持不变。
  ensureAutomationRuleSubscriptions();
  let subTodosCreated = 0;
  let certTodosCreated = 0;

  // 1. 订阅临期扫描
  const subs = db
    .prepare(
      `SELECT id, name, amount, next_billing_date, remind_days_before
         FROM subscriptions
        WHERE deleted_at IS NULL AND is_active = 1`,
    )
    .all() as Array<{
      id: string;
      name: string;
      amount: number;
      next_billing_date: string;
      remind_days_before: number;
    }>;

  const insertAutoTodo = db.prepare(
    `INSERT OR IGNORE INTO todos
      (id, owner_id, title, source_type, source_key, is_top_focus, due_date, is_completed, created_at, updated_at)
     VALUES (?, NULL, ?, ?, ?, 1, ?, 0, ?, ?)`,
  );

  for (const s of subs) {
    const diff = daysBetween(date, s.next_billing_date);
    if (diff >= 0 && diff <= s.remind_days_before) {
      const sourceKey = `sub-${s.id}-${s.next_billing_date}`;
      const title = `订阅临期：${s.name}（¥${s.amount}，${diff === 0 ? '今日' : `${diff}天后`}扣费）`;
      const info = insertAutoTodo.run(randomUUID(), title, 'auto_sub', sourceKey, s.next_billing_date, ts, ts);
      if (info.changes > 0) {
        subTodosCreated += 1;
        void sendSharedWebhook('订阅扣费提醒', `> ${title}\n已自动置顶全家首页待办，如需取消请及时处理。`);
      }
    }
  }

  // 2. 证件/保单到期扫描
  const certs = db
    .prepare(
      `SELECT id, name, expiry_date, remind_days_before
         FROM certificates
        WHERE deleted_at IS NULL`,
    )
    .all() as Array<{
      id: string;
      name: string;
      expiry_date: string;
      remind_days_before: number;
    }>;

  for (const c of certs) {
    const diff = daysBetween(date, c.expiry_date);
    if (diff >= 0 && diff <= c.remind_days_before) {
      const sourceKey = `cert-${c.id}-${c.expiry_date}`;
      const title = `证件/保单临期：${c.name}（${diff === 0 ? '今日' : `${diff}天后`}到期）`;
      const info = insertAutoTodo.run(randomUUID(), title, 'auto_cert', sourceKey, c.expiry_date, ts, ts);
      if (info.changes > 0) {
        certTodosCreated += 1;
        void sendSharedWebhook('证件/保单到期提醒', `> ${title}\n已自动置顶全家首页待办，请及时续期。`);
      }
    }
  }

  // 3. 目标派生缓存重算（goals.current_value）
  const goals = db
    .prepare(
      `SELECT id, owner_id, goal_type, current_value
         FROM goals
        WHERE deleted_at IS NULL AND status = 'active'`,
    )
    .all() as Array<{ id: string; owner_id: string; goal_type: string; current_value: number }>;

  // 近 30 天（含当天）统一为北京时间自然日左闭右开区间 [date-29, date+1)；
  // 原实现只写 metric_date >= date-30 且无上界，会把未来日期也计入。
  // 说明：本文件目前没有按月份筛选的规则（月预算/月支出规则尚不存在，月度统计在 weekly-report.ts 与 routes/ai.ts），
  // 一旦新增月规则必须通过 period.ts 的 shanghaiMonthRangeUtc / shanghaiMonthYmdRange 构造区间。
  const since30d = addDaysYmd(date, -29);
  const until30dExclusive = addDaysYmd(date, 1);
  const updateGoalStmt = db.prepare(`UPDATE goals SET current_value = ?, updated_at = ? WHERE id = ?`);
  let goalsUpdated = 0;

  for (const g of goals) {
    let computed = g.current_value;
    if (g.goal_type === 'finance') {
      const r = db
        .prepare(
          `SELECT COALESCE(SUM(CASE WHEN type = 'income' THEN amount ELSE -amount END), 0) AS bal
             FROM transactions
            WHERE owner_id = ? AND deleted_at IS NULL AND confirm_status = 'confirmed'
              AND COALESCE(kind, 'payment') NOT IN ('transfer', 'internal_move')`,
        )
        .get(g.owner_id) as { bal: number };
      computed = Number(r.bal.toFixed(2));
    } else if (g.goal_type === 'sleep') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM daily_metrics
            WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ? AND sleep_duration_min >= 420`,
        )
        .get(g.owner_id, since30d, until30dExclusive) as { c: number };
      computed = r.c;
    } else if (g.goal_type === 'screen') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM daily_metrics
            WHERE owner_id = ? AND deleted_at IS NULL AND metric_date >= ? AND metric_date < ? AND screen_time_min IS NOT NULL AND screen_time_min <= 240`,
        )
        .get(g.owner_id, since30d, until30dExclusive) as { c: number };
      computed = r.c;
    } else if (g.goal_type === 'milestone') {
      const r = db
        .prepare(
          `SELECT COUNT(*) AS c FROM todos
            WHERE goal_id = ? AND deleted_at IS NULL AND is_completed = 1`,
        )
        .get(g.id) as { c: number };
      computed = r.c;
    }

    if (computed !== g.current_value) {
      updateGoalStmt.run(computed, ts, g.id);
      goalsUpdated += 1;
    }
  }

  return { date, subTodosCreated, certTodosCreated, goalsUpdated };
}

/* ================================================================== */
/* v1.9 §4.1 / §4.2：事件驱动规则（与上面的定时扫描「双模式」并存）        */
/*                                                                    */
/* 定时兜底：runAutomationRules(date) 保持不变（订阅/证件临期扫描 + 目标重算）。 */
/* 事件驱动：ensureAutomationRuleSubscriptions() 订阅领域事件，每类规则以    */
/* automation_runs.event_key UNIQUE 做幂等；重放同一事件不会重复写副作用。   */
/*                                                                    */
/* 已实现的三条事件规则（均为纯增量，不依赖也不干扰定时扫描）：              */
/*  1) RULE_HANDOFF_COMPLETED   —— task_handoff 完成（action/status=completed）→ 写一条 */
/*     automation_runs 审计记录（event_key=task_handoff:completed:<id>:v<version>）。     */
/*  2) RULE_LINKED_MESSAGE_SYNC —— task_handoff 状态变化且 source_type='family_message' 时， */
/*     把原消息的 linked_entity_type/id 指向该交接（若尚未指向其它实体），并广播        */
/*     family_message 事件（action='linked_update'，payload.linked_status=最新状态，无正文）。 */
/*  3) RULE_RECONCILE_WATCH     —— reconcile_update（新支付事件/待核对）→ 写一条幂等观察记录 */
/*     （event_key=reconcile_update:<payment_event_id>），供核对中心追溯首见时间。        */
/*  4) RULE_FAMILY_MENTION      —— family_message 新建且 mentions 非空 → 写一条幂等 @提醒观察记录 */
/*     （event_key=family_message:mention:<message_id>）。                               */
/* 说明：这些规则只写 automation_runs 审计/观察行或做关联同步，不额外生成待办/账单，避免打扰用户； */
/* 真正面向用户的提醒由 /api/events/stream 的 SSE 事件驱动客户端呈现。                    */
/* ================================================================== */

export const RULE_HANDOFF_COMPLETED = 'handoff_completed_audit';
export const RULE_LINKED_MESSAGE_SYNC = 'linked_message_status_sync';
export const RULE_RECONCILE_WATCH = 'reconcile_pending_watch';
export const RULE_FAMILY_MENTION = 'family_mention_watch';

export const AUTOMATION_RULE_NAMES = [
  RULE_HANDOFF_COMPLETED,
  RULE_LINKED_MESSAGE_SYNC,
  RULE_RECONCILE_WATCH,
  RULE_FAMILY_MENTION,
] as const;

function strOrNull(v: unknown): string | null {
  return typeof v === 'string' && v.length > 0 ? v : null;
}

/**
 * 规则 2：交接状态变化 → 原消息关联状态更新 + 广播 family_message(linked_update)。
 * 仅当原消息存在（未软删）且尚未关联其它实体时才回写 linked_entity_*；
 * 若消息已被 /convert 关联到该交接，则只更新 updated_at 以推进 change_seq（触发器）并广播。
 * 返回被通知的消息 id（无则 null）。
 */
function syncLinkedMessageStatus(
  event: LifeOsEvent,
  handoffId: string,
  sourceMessageId: string,
  handoffStatus: string,
): string | null {
  const db = getDb();
  let messageId: string | null = null;
  db.transaction(() => {
    const msg = db
      .prepare('SELECT id, linked_entity_type, linked_entity_id, deleted_at, change_seq FROM family_messages WHERE id = ?')
      .get(sourceMessageId) as
      | { id: string; linked_entity_type: string | null; linked_entity_id: string | null; deleted_at: string | null; change_seq: number }
      | undefined;
    if (!msg || msg.deleted_at) return;
    const linkedToOther =
      msg.linked_entity_id !== null && msg.linked_entity_id !== '' && !(msg.linked_entity_type === 'handoff' && msg.linked_entity_id === handoffId);
    if (linkedToOther) return;
    const ts = nowIso();
    db.prepare(
      `UPDATE family_messages
          SET linked_entity_type = 'handoff', linked_entity_id = ?, updated_at = ?
        WHERE id = ?`,
    ).run(handoffId, ts, msg.id);
    const fresh = db.prepare('SELECT * FROM family_messages WHERE id = ?').get(msg.id) as Record<string, unknown>;
    messageId = msg.id;
    publishAfterCommit(
      db,
      familyMessageEvent(fresh, 'linked_update', {
        linked_entity_type: 'handoff',
        linked_entity_id: handoffId,
        linked_status: handoffStatus,
        handoff_id: handoffId,
        handoff_status: handoffStatus,
      }),
    );
    void event;
  })();
  return messageId;
}

/** 处理单条领域事件（导出供测试直接驱动；正常路径由 onEvent 订阅触发）。返回实际新写入的 automation_runs 规则名列表。 */
export function handleAutomationEvent(event: LifeOsEvent): string[] {
  const db = getDb();
  const recorded: string[] = [];
  const payload = event.payload ?? {};
  try {
    if (event.type === 'task_handoff') {
      const handoffId = event.resourceId ?? '';
      const action = strOrNull(payload['action']);
      const status = strOrNull(payload['status']);
      const version = typeof event.version === 'number' ? event.version : 1;

      // 规则 2：原消息关联同步（只要事件带来源消息就做，不限完成态）
      if (payload['source_type'] === 'family_message') {
        const sourceMsgId = strOrNull(payload['source_id']);
        if (sourceMsgId && handoffId) {
          syncLinkedMessageStatus(event, handoffId, sourceMsgId, status ?? action ?? 'offered');
        }
      }

      // 规则 1：完成后写幂等审计
      if (handoffId && (action === 'completed' || status === 'completed')) {
        const eventKey = `task_handoff:completed:${handoffId}:v${version}`;
        const first = recordAutomationRun(db, eventKey, RULE_HANDOFF_COMPLETED, 'applied', {
          event_type: 'task_handoff',
          resource_type: 'task_handoff',
          resource_id: handoffId,
          version,
          action,
          status,
          owner_id: strOrNull(payload['owner_id']),
          assignee_id: strOrNull(payload['assignee_id']),
          source_type: strOrNull(payload['source_type']),
          source_id: strOrNull(payload['source_id']),
        });
        if (first) recorded.push(RULE_HANDOFF_COMPLETED);
      }
      return recorded;
    }

    if (event.type === 'reconcile_update') {
      const eventId = event.resourceId ?? '';
      const status = strOrNull(payload['status']) ?? 'pending';
      if (eventId && (status === 'pending' || status === 'recorded')) {
        const eventKey = `reconcile_update:${eventId}`;
        const first = recordAutomationRun(db, eventKey, RULE_RECONCILE_WATCH, 'applied', {
          event_type: 'reconcile_update',
          resource_type: event.resourceType ?? 'payment_event',
          resource_id: eventId,
          status,
          kind: strOrNull(payload['kind']),
          member_ids: event.memberIds ?? [],
        });
        if (first) recorded.push(RULE_RECONCILE_WATCH);
      }
      return recorded;
    }

    if (event.type === 'family_message') {
      const messageId = event.resourceId ?? '';
      const action = strOrNull(payload['action']);
      const mentions = Array.isArray(payload['mentions'])
        ? (payload['mentions'] as unknown[]).filter((m): m is string => typeof m === 'string')
        : [];
      if (messageId && action === 'created' && mentions.length > 0) {
        const eventKey = `family_message:mention:${messageId}`;
        const first = recordAutomationRun(db, eventKey, RULE_FAMILY_MENTION, 'applied', {
          event_type: 'family_message',
          resource_type: 'family_message',
          resource_id: messageId,
          seq: payload['seq'] ?? null,
          mentions,
        });
        if (first) recorded.push(RULE_FAMILY_MENTION);
      }
      return recorded;
    }
  } catch (err) {
    console.error(`[rules] automation event handler failed for "${event.type}":`, err);
  }
  return recorded;
}

let ruleSubscription: (() => void) | null = null;

/**
 * 幂等注册事件订阅（registerEventRoutes / registerFamilyChatRoutes / runAutomationRules 都会确保已调用）。
 * 返回取消订阅函数（仅测试/热重载用）。
 */
export function ensureAutomationRuleSubscriptions(): () => void {
  if (ruleSubscription) return ruleSubscription;
  const off = onEvent((event) => {
    handleAutomationEvent(event);
  });
  ruleSubscription = () => {
    off();
    ruleSubscription = null;
  };
  return ruleSubscription;
}

export function isAutomationRuleSubscribed(): boolean {
  return ruleSubscription !== null;
}
