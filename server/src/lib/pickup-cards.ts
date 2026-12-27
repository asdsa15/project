/**
 * LifeOS 2.6.x · 家庭代取状态卡（服务模块）
 *
 * 设计要点：
 *  - 共享卡只持有脱敏后的标题、驿站简称、取件截止时间（pickup_by）与货主主动填写的备注；
 *    取件码、取件密码、取货号、凭码、完整单号、手机号、原始备注都不会写入本表，也不会出现在任何响应 JSON。
 *  - 状态机：open → accepted → picked_up → closed；另有 withdrawn / expired 两个终态。
 *    首个接手人通过带 version + status 条件的单条 UPDATE 胜出；其余并发请求回读最新行并返回 409。
 *  - 终态（closed / withdrawn / expired）不会被晚到的旧物流状态重开；物流 delivered 只能单向关单。
 *  - 提醒表 pickup_card_reminders 以 UNIQUE(card_id, stage) 保证同一对象同一阶段只有一条；
 *    进入详情（GET /:id）会把当前查看者应看的提醒标为已看；关单/撤回/失效会取消所有待发提醒。
 *  - 不修改 schema.sql / db/index.ts / app.ts；本模块通过 ensurePickupCardsSchema(db) 自建表。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import type { ExpressStatus } from './express-track.js';
import { publishAfterCommit, familyMessageEvent } from './event-bus.js';

type Db = Database.Database;

export type PickupCardStatus = 'open' | 'accepted' | 'picked_up' | 'closed' | 'withdrawn' | 'expired';
export type PickupCardActiveStatus = 'open' | 'accepted' | 'picked_up';
export type PickupCloseReason = 'owner_confirmed' | 'owner_closed' | 'self_pickup' | 'logistics_delivered' | 'expired';
export type PickupReminderStage = PickupCardActiveStatus;
export type PickupReminderReason = 'urge' | 'pickup_feedback';
export type PickupLogisticsState = 'unknown' | 'in_transit' | 'pickup' | 'delivered';

export const PICKUP_CARD_STATUSES = ['open', 'accepted', 'picked_up', 'closed', 'withdrawn', 'expired'] as const;
export const PICKUP_REMINDER_STAGES = ['open', 'accepted', 'picked_up'] as const;
export const PICKUP_TITLE_FALLBACK = '家人代取包裹';

export interface PickupCardRow {
  id: string;
  owner_id: string;
  package_id: string;
  title: string;
  station: string | null;
  pickup_by: string;
  note: string | null;
  status: PickupCardStatus;
  assignee_id: string | null;
  version: number;
  accepted_at: string | null;
  picked_up_at: string | null;
  closed_at: string | null;
  withdrawn_at: string | null;
  expired_at: string | null;
  close_reason: PickupCloseReason | null;
  logistics_state: PickupLogisticsState;
  owner_check_required: number;
  family_message_id: string | null;
  created_at: string;
  updated_at: string;
}

export interface PickupReminderRow {
  id: string;
  card_id: string;
  stage: PickupReminderStage;
  target_member_id: string | null;
  created_by: string;
  reason: PickupReminderReason;
  created_at: string;
  seen_at: string | null;
  seen_by: string | null;
  cancelled_at: string | null;
}

export interface PickupReminderView {
  id: string;
  stage: PickupReminderStage;
  target_member_id: string | null;
  created_by: string;
  reason: PickupReminderReason;
  created_at: string;
  seen_at: string | null;
  seen_by: string | null;
  cancelled_at: string | null;
  pending: boolean;
}

export interface PickupCardSharedView {
  id: string;
  card_ref: { type: 'pickup_card'; id: string };
  owner_id: string;
  owner_name: string | null;
  assignee_id: string | null;
  assignee_name: string | null;
  title: string;
  station: string | null;
  pickup_by: string;
  note: string | null;
  status: PickupCardStatus;
  version: number;
  family_message_id: string | null;
  accepted_at: string | null;
  picked_up_at: string | null;
  closed_at: string | null;
  withdrawn_at: string | null;
  expired_at: string | null;
  close_reason: PickupCloseReason | null;
  created_at: string;
  updated_at: string;
  is_owner: boolean;
  is_assignee: boolean;
  can_accept: boolean;
  can_feedback: boolean;
  can_owner_act: boolean;
  can_urge: boolean;
  reminders_for_me: PickupReminderView[];
}

export interface PickupCardOwnerView extends PickupCardSharedView {
  owner_context: {
    package_id: string;
    package_status: string | null;
    package_exists: boolean;
    logistics_state: PickupLogisticsState;
  };
  reminders: PickupReminderView[];
  owner_check_required: boolean;
}

export type PickupCardView = PickupCardSharedView | PickupCardOwnerView;

export interface PickupReconcileResult {
  expired_card_ids: string[];
  closed_card_ids: string[];
}

export interface PickupLogisticsSyncParams {
  ownerId: string;
  packageId?: string | null;
  trackingNo?: string | null;
  status: ExpressStatus;
  nowIso?: string;
}

export interface PickupLogisticsSyncResult {
  matched: number;
  closed_card_ids: string[];
  status: ExpressStatus;
}

export interface PickupCardActionOk {
  ok: true;
  card: PickupCardRow;
  reminder?: PickupReminderRow;
  deduped?: boolean;
}

export interface PickupCardActionErr {
  ok: false;
  status: number;
  error: string;
  message: string;
  /** 仅当查看者已有权看到该卡（或为接手冲突的最新结果）时由路由投影为安全视图，绝不直接序列化原始行。 */
  card?: PickupCardRow;
}

export type PickupCardActionResult = PickupCardActionOk | PickupCardActionErr;

// ============================================================================
// 1) 表结构（幂等）
// ============================================================================

const ensuredDbs = new WeakSet<object>();

export function ensurePickupCardsSchema(db: Db): void {
  if (ensuredDbs.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS pickup_cards (
      id                    TEXT PRIMARY KEY,
      owner_id              TEXT NOT NULL REFERENCES members(id),
      package_id            TEXT NOT NULL,
      title                 TEXT NOT NULL,
      station               TEXT,
      pickup_by             TEXT NOT NULL,
      note                  TEXT,
      status                TEXT NOT NULL DEFAULT 'open'
                            CHECK (status IN ('open','accepted','picked_up','closed','withdrawn','expired')),
      assignee_id           TEXT REFERENCES members(id),
      version               INTEGER NOT NULL DEFAULT 1,
      accepted_at           TEXT,
      picked_up_at          TEXT,
      closed_at             TEXT,
      withdrawn_at          TEXT,
      expired_at            TEXT,
      close_reason          TEXT CHECK (close_reason IS NULL OR close_reason IN
                            ('owner_confirmed','owner_closed','self_pickup','logistics_delivered','expired')),
      logistics_state       TEXT NOT NULL DEFAULT 'unknown'
                            CHECK (logistics_state IN ('unknown','in_transit','pickup','delivered')),
      owner_check_required  INTEGER NOT NULL DEFAULT 0 CHECK (owner_check_required IN (0,1)),
      family_message_id     TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_pickup_cards_owner
      ON pickup_cards(owner_id, status, updated_at DESC);
    CREATE INDEX IF NOT EXISTS ix_pickup_cards_assignee
      ON pickup_cards(assignee_id, status, updated_at DESC);
    CREATE INDEX IF NOT EXISTS ix_pickup_cards_package
      ON pickup_cards(package_id, status);
    CREATE UNIQUE INDEX IF NOT EXISTS ux_pickup_cards_active_package
      ON pickup_cards(package_id) WHERE status IN ('open','accepted','picked_up');

    CREATE TABLE IF NOT EXISTS pickup_card_reminders (
      id                TEXT PRIMARY KEY,
      card_id           TEXT NOT NULL REFERENCES pickup_cards(id) ON DELETE CASCADE,
      stage             TEXT NOT NULL CHECK (stage IN ('open','accepted','picked_up')),
      target_member_id  TEXT REFERENCES members(id),
      created_by        TEXT NOT NULL REFERENCES members(id),
      reason            TEXT NOT NULL DEFAULT 'urge' CHECK (reason IN ('urge','pickup_feedback')),
      created_at        TEXT NOT NULL,
      seen_at           TEXT,
      seen_by           TEXT REFERENCES members(id),
      cancelled_at      TEXT,
      UNIQUE (card_id, stage)
    );
    CREATE INDEX IF NOT EXISTS ix_pickup_card_reminders_target
      ON pickup_card_reminders(target_member_id, seen_at, cancelled_at);
  `);
  ensuredDbs.add(db);
}

// ============================================================================
// 2) 脱敏 / 凭证扫描（宁可多删，不可漏发）
// ============================================================================

const ZERO_WIDTH_RE = /[\u200B-\u200D\u2060\uFEFF]/g;

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * 六种已知写法 + 同义写法：取件码 / 提货码 / 凭码 / 取件密码 / 取货号 / 取件码为：
 * 关键词内部允许空白（"取 件 码" 也命中）；NFKC 会先把全角冒号、全角数字归一。
 */
const CREDENTIAL_WORDS = [
  '取件密码',
  '取货密码',
  '取件口令',
  '取件凭证',
  '取件码',
  '取货码',
  '提货码',
  '提货号',
  '开柜码',
  '取件号',
  '取货号',
  '验证码',
  '运单号',
  '快递单号',
  '物流单号',
  '凭码',
  '密码',
  '口令',
  '单号',
].sort((a, b) => b.length - a.length);

const CREDENTIAL_KEYWORD_SRC = CREDENTIAL_WORDS.map((w) => w.split('').map(escapeRegExp).join('\\s*')).join('|');
const CREDENTIAL_KEYWORD_RE = new RegExp(`(?:${CREDENTIAL_KEYWORD_SRC})`);
const CREDENTIAL_CLAUSE_SRC = `(?:${CREDENTIAL_KEYWORD_SRC})[^，,。.;；!！?？\\n]*`;
const EN_CREDENTIAL_SRC = '\\b(?:pickup\\s*(?:code|password)|tracking\\s*(?:no\\.?|number)?|waybill\\s*(?:no\\.?|number)?)\\b[^,.;!?\\n]*';
const EN_CREDENTIAL_RE = new RegExp(EN_CREDENTIAL_SRC, 'i');
const CONTACT_CLAUSE_SRC = '(?:手机号码|手机号|联系电话|联系方式)\\s*(?:为|是)?\\s*[:：]?[^，,。.;；!！?？\\n]*';
const CONTACT_CLAUSE_RE = new RegExp(CONTACT_CLAUSE_SRC);

// 扫描用（无 g，避免 lastIndex 状态）；替换用见 stripUnsafeParts。
const PHONE_RE = /(?:\+?86[\s-]?)?1[3-9]\d(?:[\s-]?\d){9}\b/;
const LONG_DIGIT_SEQ_RE = /\d(?:[\s-]?\d){6,}/;
const STRUCTURED_CODE_RE = /\b(?=[A-Za-z0-9\s\-–—]*\d)[A-Za-z0-9]{1,4}(?:\s*[-–—]\s*[A-Za-z0-9]{1,6}){1,3}\b/;
const MIXED_ALNUM_RE = /\b(?=[A-Za-z0-9]*[A-Za-z])(?=[A-Za-z0-9]*\d)[A-Za-z0-9]{6,}\b/;
const LONG_DIGITS_RE = /\d{4,}/;

function baseNormalize(raw: unknown): string {
  return String(raw ?? '')
    .normalize('NFKC')
    .replace(ZERO_WIDTH_RE, '')
    .replace(/\r\n?/g, '\n');
}

function stripUnsafeParts(input: string): string {
  let text = input;
  text = text.replace(new RegExp(CREDENTIAL_CLAUSE_SRC, 'g'), ' ');
  text = text.replace(new RegExp(EN_CREDENTIAL_SRC, 'gi'), ' ');
  text = text.replace(new RegExp(CONTACT_CLAUSE_SRC, 'g'), ' ');
  text = text.replace(new RegExp(PHONE_RE.source, 'g'), ' ');
  text = text.replace(new RegExp(LONG_DIGIT_SEQ_RE.source, 'g'), ' ');
  text = text.replace(new RegExp(STRUCTURED_CODE_RE.source, 'g'), ' ');
  text = text.replace(new RegExp(MIXED_ALNUM_RE.source, 'g'), ' ');
  text = text.replace(new RegExp(LONG_DIGITS_RE.source, 'g'), ' ');
  return text;
}

/** 是否仍含任何疑似凭证/手机号/长数字/单号形态。用于写入前最终扫描与测试断言。 */
export function containsPickupSecret(raw: unknown): boolean {
  const text = baseNormalize(raw);
  if (!text) return false;
  return (
    CREDENTIAL_KEYWORD_RE.test(text) ||
    EN_CREDENTIAL_RE.test(text) ||
    CONTACT_CLAUSE_RE.test(text) ||
    PHONE_RE.test(text) ||
    LONG_DIGIT_SEQ_RE.test(text) ||
    STRUCTURED_CODE_RE.test(text) ||
    MIXED_ALNUM_RE.test(text) ||
    LONG_DIGITS_RE.test(text)
  );
}

function tidyText(input: string, maxLength: number): string {
  let text = input.replace(/\s+/g, ' ');
  text = text.replace(/\s*([，,。.;；!！?？:：])\s*/g, '$1');
  text = text.replace(/([，,。.;；!！?？:：])(?:\s*[，,。.;；!！?？:：])+/g, '$1');
  text = text.replace(/^[\s\-–—_,，。.;；!！?？:：、/]+/g, '');
  text = text.replace(/[\s\-–—_,，。.;；!！?？:：、/]+$/g, '');
  text = text.replace(/\s+/g, ' ').trim();
  if (maxLength > 0 && text.length > maxLength) text = text.slice(0, maxLength).trim();
  if (!/[\p{L}\p{N}]/u.test(text)) return '';
  return text;
}

/** 清洗一段可共享文本；返回空串表示全部内容都不安全，由调用方决定用默认标题还是 null。 */
export function sanitizePickupText(raw: unknown, maxLength = 80): string {
  const source = baseNormalize(raw);
  if (!source.trim()) return '';
  const cleaned = tidyText(stripUnsafeParts(source), maxLength);
  if (!cleaned || containsPickupSecret(cleaned)) return '';
  return cleaned;
}

export interface PickupSanitizeResult<T> {
  value: T;
  redacted: boolean;
}

export function sanitizePickupTitle(raw: unknown, maxLength = 80): PickupSanitizeResult<string> {
  const source = baseNormalize(raw).replace(/\s+/g, ' ').trim();
  const value = sanitizePickupText(raw, maxLength);
  if (value) return { value, redacted: value !== source };
  return { value: PICKUP_TITLE_FALLBACK, redacted: true };
}

export function sanitizePickupNote(raw: unknown, maxLength = 200): PickupSanitizeResult<string | null> {
  const source = baseNormalize(raw).replace(/\s+/g, ' ').trim();
  if (!source) return { value: null, redacted: false };
  const value = sanitizePickupText(raw, maxLength);
  if (value) return { value, redacted: value !== source };
  return { value: null, redacted: true };
}

/** 驿站只保留短名；只要原文中出现任何凭证/手机号/长数字/单号形态，整个驿站字段丢弃为 null。 */
export function sanitizePickupStation(raw: unknown, maxLength = 24): PickupSanitizeResult<string | null> {
  const source = baseNormalize(raw).replace(/\s+/g, ' ').trim();
  if (!source) return { value: null, redacted: false };
  if (containsPickupSecret(source)) return { value: null, redacted: true };
  const chars = Array.from(source);
  const value = chars.slice(0, maxLength).join('').trim();
  if (!value || containsPickupSecret(value)) return { value: null, redacted: true };
  return { value, redacted: value !== source };
}

// ============================================================================
// 3) 时间与截止时间
// ============================================================================

function normalizeNow(now?: string): string {
  if (now) {
    const ms = Date.parse(now);
    if (Number.isFinite(ms)) return new Date(ms).toISOString();
  }
  return new Date().toISOString();
}

function validYmd(y: number, m: number, d: number): boolean {
  if (!Number.isInteger(y) || !Number.isInteger(m) || !Number.isInteger(d)) return false;
  const check = new Date(Date.UTC(y, m - 1, d));
  return check.getUTCFullYear() === y && check.getUTCMonth() === m - 1 && check.getUTCDate() === d;
}

/**
 * 归一化取件截止时间：支持 YYYY-MM-DD（按北京时间当日 23:59:59.999）、
 * 带时区 ISO8601、以及不带时区的 YYYY-MM-DD HH:mm[:ss]（按北京时间解释）。统一存 UTC ISO。
 */
export function normalizePickupDeadline(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const s = baseNormalize(raw).trim();
  if (!s) return null;
  const dateOnly = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s);
  if (dateOnly) {
    const y = Number(dateOnly[1]);
    const m = Number(dateOnly[2]);
    const d = Number(dateOnly[3]);
    if (!validYmd(y, m, d)) return null;
    return new Date(Date.UTC(y, m - 1, d, 15, 59, 59, 999)).toISOString();
  }
  let candidate = s.replace(' ', 'T');
  const hasZone = /(?:Z|[+-]\d{2}:?\d{2})$/i.test(candidate);
  if (!hasZone) candidate += '+08:00';
  const re =
    /^(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:\.\d{1,3})?)?(?:Z|[+-]\d{2}:?\d{2})$/i;
  const m = re.exec(candidate);
  if (!m) return null;
  if (!validYmd(Number(m[1]), Number(m[2]), Number(m[3]))) return null;
  const ms = Date.parse(candidate);
  if (!Number.isFinite(ms)) return null;
  return new Date(ms).toISOString();
}

// ============================================================================
// 4) 读取 / 视图 / 提醒
// ============================================================================

export function getPickupCardRow(db: Db, id: string): PickupCardRow | undefined {
  return db.prepare('SELECT * FROM pickup_cards WHERE id = ?').get(id) as PickupCardRow | undefined;
}

export function listPickupCardReminders(db: Db, cardId: string): PickupReminderRow[] {
  return db
    .prepare('SELECT * FROM pickup_card_reminders WHERE card_id = ? ORDER BY created_at ASC, id ASC')
    .all(cardId) as PickupReminderRow[];
}

export function isActivePickupStatus(status: PickupCardStatus): status is PickupCardActiveStatus {
  return status === 'open' || status === 'accepted' || status === 'picked_up';
}

/** 是否有权读取该卡：货主、当前接手人，以及 open 阶段（尚未有人接手）的任一家庭成员。 */
export function canViewPickupCard(row: PickupCardRow, viewerId: string): boolean {
  if (row.owner_id === viewerId) return true;
  if (row.assignee_id === viewerId) return true;
  return row.status === 'open';
}

function memberName(db: Db, id: string | null): string | null {
  if (!id) return null;
  try {
    const row = db.prepare('SELECT name FROM members WHERE id = ?').get(id) as { name?: string | null } | undefined;
    return row?.name ?? null;
  } catch {
    return null;
  }
}

function toReminderView(row: PickupCardRow, reminder: PickupReminderRow): PickupReminderView {
  const pending =
    isActivePickupStatus(row.status) &&
    row.status === reminder.stage &&
    reminder.cancelled_at === null &&
    reminder.seen_at === null;
  return {
    id: reminder.id,
    stage: reminder.stage,
    target_member_id: reminder.target_member_id,
    created_by: reminder.created_by,
    reason: reminder.reason,
    created_at: reminder.created_at,
    seen_at: reminder.seen_at,
    seen_by: reminder.seen_by,
    cancelled_at: reminder.cancelled_at,
    pending,
  };
}

function buildSharedView(
  db: Db,
  row: PickupCardRow,
  viewerId: string,
  options: { participant: boolean },
): PickupCardSharedView {
  const isOwner = row.owner_id === viewerId;
  const isAssignee = row.assignee_id === viewerId;
  const all = listPickupCardReminders(db, row.id);
  const forMe = options.participant
    ? all.filter(
        (r) =>
          r.target_member_id === viewerId ||
          (r.target_member_id === null && viewerId !== row.owner_id),
      )
    : [];
  const active = isActivePickupStatus(row.status);
  return {
    id: row.id,
    card_ref: { type: 'pickup_card', id: row.id },
    owner_id: row.owner_id,
    owner_name: memberName(db, row.owner_id),
    assignee_id: row.assignee_id,
    assignee_name: memberName(db, row.assignee_id),
    title: row.title,
    station: row.station,
    pickup_by: row.pickup_by,
    note: row.note,
    status: row.status,
    version: row.version,
    family_message_id: row.family_message_id,
    accepted_at: row.accepted_at,
    picked_up_at: row.picked_up_at,
    closed_at: row.closed_at,
    withdrawn_at: row.withdrawn_at,
    expired_at: row.expired_at,
    close_reason: row.close_reason,
    created_at: row.created_at,
    updated_at: row.updated_at,
    is_owner: isOwner,
    is_assignee: isAssignee,
    can_accept: options.participant && !isOwner && row.status === 'open',
    can_feedback: options.participant && isAssignee && row.status === 'accepted',
    can_owner_act: isOwner && active,
    can_urge: isOwner && active,
    reminders_for_me: forMe.map((r) => toReminderView(row, r)),
  };
}

/**
 * 按查看者投影。非参与者只拿到纯共享字段（冲突响应的最新结果也走这里，不附带 owner_context / 提醒 / 可操作位）。
 * 货主额外获得 owner_context（仅 package_id 与状态，不含单号/取件码/手机号/原始备注）及完整提醒列表。
 */
export function buildPickupCardView(
  db: Db,
  row: PickupCardRow,
  viewerId: string,
  options: { conflictSafe?: boolean } = {},
): PickupCardView {
  const isOwner = row.owner_id === viewerId;
  const isAssignee = row.assignee_id === viewerId;
  let participant: boolean;
  if (isOwner) participant = true;
  else if (options.conflictSafe) participant = isAssignee;
  else participant = isAssignee || row.status === 'open';
  const shared = buildSharedView(db, row, viewerId, { participant });
  if (!isOwner) return shared;

  let packageStatus: string | null = null;
  let packageExists = false;
  try {
    const pkg = db
      .prepare('SELECT status FROM packages WHERE id = ? AND owner_id = ? AND deleted_at IS NULL')
      .get(row.package_id, row.owner_id) as { status?: string | null } | undefined;
    if (pkg) {
      packageExists = true;
      packageStatus = pkg.status ?? null;
    }
  } catch {
    /* packages 表缺失时仅隐藏 owner_context 的包裹状态 */
  }
  const all = listPickupCardReminders(db, row.id);
  return {
    ...shared,
    owner_context: {
      package_id: row.package_id,
      package_status: packageStatus,
      package_exists: packageExists,
      logistics_state: row.logistics_state,
    },
    reminders: all.map((r) => toReminderView(row, r)),
    owner_check_required: row.owner_check_required === 1,
  };
}

/** 进入详情：仅把当前查看者应看的“当前阶段”提醒标为已看；返回本次标记的提醒 id。 */
export function markPickupRemindersSeen(
  db: Db,
  row: PickupCardRow,
  viewerId: string,
  now?: string,
): string[] {
  const ts = normalizeNow(now);
  let targets: PickupReminderRow[];
  if (row.owner_id === viewerId || row.assignee_id === viewerId) {
    targets = db
      .prepare(
        `SELECT * FROM pickup_card_reminders
          WHERE card_id = ? AND stage = ? AND target_member_id = ?
            AND seen_at IS NULL AND cancelled_at IS NULL`,
      )
      .all(row.id, row.status, viewerId) as PickupReminderRow[];
  } else if (row.status === 'open') {
    targets = db
      .prepare(
        `SELECT * FROM pickup_card_reminders
          WHERE card_id = ? AND stage = 'open' AND target_member_id IS NULL
            AND seen_at IS NULL AND cancelled_at IS NULL`,
      )
      .all(row.id) as PickupReminderRow[];
  } else {
    return [];
  }
  if (targets.length === 0) return [];
  const stmt = db.prepare(
    'UPDATE pickup_card_reminders SET seen_at = ?, seen_by = ? WHERE id = ? AND seen_at IS NULL',
  );
  for (const r of targets) stmt.run(ts, viewerId, r.id);
  return targets.map((r) => r.id);
}

// ============================================================================
// 5) 内部状态迁移辅助
// ============================================================================

function cancelReminders(db: Db, cardId: string, ts: string): void {
  db.prepare(
    'UPDATE pickup_card_reminders SET cancelled_at = ? WHERE card_id = ? AND cancelled_at IS NULL',
  ).run(ts, cardId);
}

function getFamilyMessageRow(db: Db, id: string): Record<string, unknown> | undefined {
  return db.prepare('SELECT * FROM family_messages WHERE id = ?').get(id) as Record<string, unknown> | undefined;
}

/**
 * 代取卡状态变化后：若此前已把卡片引用发到家庭群，只推进原消息的 change_seq 并广播
 * family_message(linked_update)（payload 仅 linked_entity_type/id/status 等，无正文）。
 * 不新发消息、不改消息正文；消息已删除或旧库缺少聊天表时静默跳过，不影响代取主流程。
 */
function syncLinkedPickupMessage(db: Db, cardId: string, ts: string): void {
  try {
    const card = db
      .prepare('SELECT id, status, family_message_id FROM pickup_cards WHERE id = ?')
      .get(cardId) as { id: string; status: string; family_message_id: string | null } | undefined;
    if (!card || !card.family_message_id) return;
    const before = getFamilyMessageRow(db, card.family_message_id);
    if (!before || before['deleted_at']) return;
    db.prepare('UPDATE family_messages SET updated_at = ? WHERE id = ?').run(ts, card.family_message_id);
    const fresh = getFamilyMessageRow(db, card.family_message_id) ?? before;
    publishAfterCommit(
      db,
      familyMessageEvent(fresh, 'linked_update', {
        linked_entity_type: 'pickup_card',
        linked_entity_id: card.id,
        linked_status: card.status,
      }),
    );
  } catch {
    /* 家庭聊天表/列缺失时不影响代取状态机 */
  }
}

function fail(
  status: number,
  error: string,
  message: string,
  card?: PickupCardRow,
): PickupCardActionErr {
  return card
    ? { ok: false, status, error, message, card }
    : { ok: false, status, error, message };
}

function logisticsRank(state: PickupLogisticsState | string | null | undefined): number {
  switch (state) {
    case 'in_transit':
      return 1;
    case 'pickup':
      return 2;
    case 'delivered':
      return 3;
    default:
      return 0;
  }
}

function maxLogistics(
  current: PickupLogisticsState | string | null | undefined,
  incoming: string | null | undefined,
): PickupLogisticsState {
  const a = (current ?? 'unknown') as PickupLogisticsState;
  const b = (incoming ?? 'unknown') as PickupLogisticsState;
  return logisticsRank(a) >= logisticsRank(b) ? a : b;
}

function activeMemberExists(db: Db, memberId: string): boolean {
  const row = db
    .prepare('SELECT id FROM members WHERE id = ? AND deleted_at IS NULL AND is_active = 1')
    .get(memberId) as { id?: string } | undefined;
  return Boolean(row);
}

/** 只读当前包裹状态（不返回给非货主）。 */
function currentPackageStatus(db: Db, row: PickupCardRow): PickupLogisticsState | null {
  try {
    const pkg = db
      .prepare('SELECT status FROM packages WHERE id = ? AND owner_id = ? AND deleted_at IS NULL')
      .get(row.package_id, row.owner_id) as { status?: string | null } | undefined;
    if (!pkg?.status) return null;
    if (pkg.status === 'delivered' || pkg.status === 'pickup' || pkg.status === 'in_transit') return pkg.status;
    return null;
  } catch {
    return null;
  }
}

function closeDeliveredInTxn(db: Db, ts: string): string[] {
  const rows = db
    .prepare(
      `SELECT c.id
         FROM pickup_cards c
         JOIN packages p ON p.id = c.package_id AND p.owner_id = c.owner_id
        WHERE c.status IN ('open','accepted','picked_up')
          AND p.status = 'delivered'
          AND p.deleted_at IS NULL`,
    )
    .all() as Array<{ id: string }>;
  const ids: string[] = [];
  const upd = db.prepare(
    `UPDATE pickup_cards
        SET status = 'closed', closed_at = ?, close_reason = 'logistics_delivered',
            logistics_state = 'delivered', owner_check_required = 0,
            version = version + 1, updated_at = ?
      WHERE id = ? AND status IN ('open','accepted','picked_up')`,
  );
  for (const r of rows) {
    const info = upd.run(ts, ts, r.id);
    if (info.changes > 0) {
      ids.push(r.id);
      cancelReminders(db, r.id, ts);
      syncLinkedPickupMessage(db, r.id, ts);
    }
  }
  return ids;
}

function expireOverdueInTxn(db: Db, ts: string): string[] {
  const rows = db
    .prepare(
      `SELECT id FROM pickup_cards
        WHERE status IN ('open','accepted') AND pickup_by < ?`,
    )
    .all(ts) as Array<{ id: string }>;
  const ids: string[] = [];
  const upd = db.prepare(
    `UPDATE pickup_cards
        SET status = 'expired', expired_at = ?, closed_at = ?, close_reason = 'expired',
            owner_check_required = 0, version = version + 1, updated_at = ?
      WHERE id = ? AND status IN ('open','accepted')`,
  );
  for (const r of rows) {
    const info = upd.run(ts, ts, ts, r.id);
    if (info.changes > 0) {
      ids.push(r.id);
      cancelReminders(db, r.id, ts);
      syncLinkedPickupMessage(db, r.id, ts);
    }
  }
  return ids;
}

function reconcileInTxn(db: Db, ts: string): PickupReconcileResult {
  // 物流签收优先于超时：已签收的卡应以 logistics_delivered 关单；终态永不回到 active。
  const closed = closeDeliveredInTxn(db, ts);
  const expired = expireOverdueInTxn(db, ts);
  return { expired_card_ids: expired, closed_card_ids: closed };
}

/**
 * 惰性对账：把已签收包裹对应的活动卡关单，并把超过 pickup_by 的 open/accepted 卡置为 expired。
 * 路由的读/写入口都会先调用；终态卡不会被改回。
 */
export function reconcilePickupCards(db: Db, now?: string): PickupReconcileResult {
  ensurePickupCardsSchema(db);
  const ts = normalizeNow(now);
  return db.transaction(() => reconcileInTxn(db, ts)).immediate();
}

/** 仅需触发过期时的显式入口（同时仍会执行签收对账，终态单调）。 */
export function expirePickupCards(db: Db, now?: string): string[] {
  return reconcilePickupCards(db, now).expired_card_ids;
}

/** 读取/写操作事务内统一走：对账 → 取行 → 权限 → 版本 → 状态 → 条件 UPDATE。 */
function runAction(
  db: Db,
  now: string | undefined,
  fn: (ts: string) => PickupCardActionResult,
): PickupCardActionResult {
  ensurePickupCardsSchema(db);
  const ts = normalizeNow(now);
  return db.transaction(() => {
    reconcileInTxn(db, ts);
    return fn(ts);
  }).immediate();
}

// ============================================================================
// 6) 写动作（均带 expected_version；并发靠条件 UPDATE 收敛）
// ============================================================================

export function acceptPickupCard(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (!activeMemberExists(db, actorId)) return fail(403, 'forbidden', '成员不存在或已停用');

    // 第二个家人的接手尝试必须拿到“最新结果”（409 + 最新安全卡），而不是 403。
    if (row.owner_id === actorId) {
      return fail(403, 'forbidden', '货主不能接手自己的代取卡，请使用“改为自取”', row);
    }
    if (row.status !== 'open') {
      if (row.version !== expectedVersion) {
        return fail(409, 'version_conflict', '代取卡已被其他人更新，请查看最新结果', row);
      }
      const msg =
        row.status === 'accepted' && row.assignee_id !== actorId
          ? '已有家人接手，请查看最新结果'
          : `当前状态为 ${row.status}，不能接手`;
      return fail(409, 'invalid_transition', msg, row);
    }
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被其他人更新，请查看最新结果', row);
    }

    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = 'accepted', assignee_id = ?, accepted_at = ?,
                version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status = 'open'`,
      )
      .run(actorId, ts, ts, cardId, expectedVersion);
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(
        409,
        fresh.version !== expectedVersion ? 'version_conflict' : 'invalid_transition',
        '代取卡状态已变化，请查看最新结果',
        fresh,
      );
    }
    // 接手后，open 阶段的催办提醒失效；接手人不再收到其他人的催办。
    cancelReminders(db, cardId, ts);
    syncLinkedPickupMessage(db, cardId, ts);
    return { ok: true, card: getPickupCardRow(db, cardId) as PickupCardRow };
  });
}

/** 接手人反馈“我已取”。若物流已 delivered 则直接以 logistics_delivered 关单；
 *  否则进入 picked_up（货主核对提醒），绝不因“物流还没更新”自动关单或回退。 */
export function markPickupCardPickedUp(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.assignee_id !== actorId) {
      return fail(403, 'forbidden', '只有当前接手人可以反馈“我已取”');
    }
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (row.status !== 'accepted') {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，不能反馈取件`, row);
    }

    const effective = maxLogistics(row.logistics_state, currentPackageStatus(db, row));
    const delivered = effective === 'delivered';
    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = ?, picked_up_at = ?,
                closed_at = CASE WHEN ? = 'closed' THEN ? ELSE closed_at END,
                close_reason = CASE WHEN ? = 'closed' THEN 'logistics_delivered' ELSE close_reason END,
                logistics_state = ?, owner_check_required = ?,
                version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status = 'accepted'`,
      )
      .run(
        delivered ? 'closed' : 'picked_up',
        ts,
        delivered ? 'closed' : 'picked_up',
        ts,
        delivered ? 'closed' : 'picked_up',
        effective,
        delivered ? 0 : 1,
        ts,
        cardId,
        expectedVersion,
      );
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(
        409,
        fresh.version !== expectedVersion ? 'version_conflict' : 'invalid_transition',
        '代取卡状态已变化，请刷新后重试',
        fresh,
      );
    }

    // 进入 picked_up 后，之前阶段（open/accepted）的提醒全部失效。
    cancelReminders(db, cardId, ts);
    const fresh = getPickupCardRow(db, cardId) as PickupCardRow;
    syncLinkedPickupMessage(db, cardId, ts);
    if (delivered) return { ok: true, card: fresh };

    // 反馈已取但物流未签收：不关单，仅生成一条给货主的核对提醒（每卡每阶段唯一）。
    const created = insertReminder(db, {
      cardId,
      stage: 'picked_up',
      targetMemberId: row.owner_id,
      createdBy: actorId,
      reason: 'pickup_feedback',
      now: ts,
    });
    return { ok: true, card: fresh, reminder: created.reminder, deduped: created.deduped };
  });
}

function insertReminder(
  db: Db,
  input: {
    cardId: string;
    stage: PickupReminderStage;
    targetMemberId: string | null;
    createdBy: string;
    reason: PickupReminderReason;
    now: string;
  },
): { reminder: PickupReminderRow; deduped: boolean } {
  const existing = db
    .prepare('SELECT * FROM pickup_card_reminders WHERE card_id = ? AND stage = ?')
    .get(input.cardId, input.stage) as PickupReminderRow | undefined;
  if (existing) return { reminder: existing, deduped: true };
  const id = randomUUID();
  const info = db
    .prepare(
      `INSERT OR IGNORE INTO pickup_card_reminders
         (id, card_id, stage, target_member_id, created_by, reason, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
    )
    .run(id, input.cardId, input.stage, input.targetMemberId, input.createdBy, input.reason, input.now);
  const row = db
    .prepare('SELECT * FROM pickup_card_reminders WHERE card_id = ? AND stage = ?')
    .get(input.cardId, input.stage) as PickupReminderRow | undefined;
  return { reminder: row as PickupReminderRow, deduped: info.changes === 0 };
}

/** 货主催办：每卡每阶段最多一条；重复调用幂等返回已有提醒（deduped=true），不推进版本。 */
export function urgePickupCard(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.owner_id !== actorId) return fail(403, 'forbidden', '只有货主可以催办');
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (!isActivePickupStatus(row.status)) {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，不能催办`, row);
    }

    let targetMemberId: string | null;
    if (row.status === 'open') targetMemberId = null; // 尚未接手：提醒所有家人
    else if (row.status === 'accepted') targetMemberId = row.assignee_id; // 提醒接手人
    else targetMemberId = row.owner_id; // picked_up：提醒货主确认

    const created = insertReminder(db, {
      cardId,
      stage: row.status,
      targetMemberId,
      createdBy: actorId,
      reason: 'urge',
      now: ts,
    });
    return { ok: true, card: row, reminder: created.reminder, deduped: created.deduped };
  });
}

/** 货主撤回：open / accepted 可撤回；picked_up 已由家人反馈取件，应确认或关闭，不能再撤回。 */
export function withdrawPickupCard(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.owner_id !== actorId) return fail(403, 'forbidden', '只有货主可以撤回答取卡');
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (row.status !== 'open' && row.status !== 'accepted') {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，不能撤回`, row);
    }
    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = 'withdrawn', withdrawn_at = ?, owner_check_required = 0,
                version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status IN ('open','accepted')`,
      )
      .run(ts, ts, cardId, expectedVersion);
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', fresh);
    }
    cancelReminders(db, cardId, ts);
    syncLinkedPickupMessage(db, cardId, ts);
    return { ok: true, card: getPickupCardRow(db, cardId) as PickupCardRow };
  });
}

/** 货主改为自取：结束代取卡（closed / self_pickup），释放接手人并取消待发提醒。 */
export function switchPickupCardToSelf(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.owner_id !== actorId) return fail(403, 'forbidden', '只有货主可以改为自取');
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (row.status !== 'open' && row.status !== 'accepted') {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，不能改为自取`, row);
    }
    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = 'closed', closed_at = ?, close_reason = 'self_pickup',
                owner_check_required = 0, version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status IN ('open','accepted')`,
      )
      .run(ts, ts, cardId, expectedVersion);
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', fresh);
    }
    cancelReminders(db, cardId, ts);
    syncLinkedPickupMessage(db, cardId, ts);
    return { ok: true, card: getPickupCardRow(db, cardId) as PickupCardRow };
  });
}

/** 货主确认（“我已取”反馈之后）：picked_up → closed / owner_confirmed。 */
export function confirmPickupCard(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.owner_id !== actorId) return fail(403, 'forbidden', '只有货主可以确认取件');
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (row.status !== 'picked_up') {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，无需确认取件`, row);
    }
    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = 'closed', closed_at = ?, close_reason = 'owner_confirmed',
                owner_check_required = 0, version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status = 'picked_up'`,
      )
      .run(ts, ts, cardId, expectedVersion);
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', fresh);
    }
    cancelReminders(db, cardId, ts);
    syncLinkedPickupMessage(db, cardId, ts);
    return { ok: true, card: getPickupCardRow(db, cardId) as PickupCardRow };
  });
}

/** 货主显式结束（已线下核实/不再需要代取）：任意活动状态 → closed / owner_closed。 */
export function closePickupCard(
  db: Db,
  cardId: string,
  actorId: string,
  expectedVersion: number,
  now?: string,
): PickupCardActionResult {
  return runAction(db, now, (ts) => {
    const row = getPickupCardRow(db, cardId);
    if (!row) return fail(404, 'not_found', '代取卡不存在');
    if (row.owner_id !== actorId) return fail(403, 'forbidden', '只有货主可以结束代取卡');
    if (row.version !== expectedVersion) {
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', row);
    }
    if (!isActivePickupStatus(row.status)) {
      return fail(409, 'invalid_transition', `当前状态为 ${row.status}，已经结束`, row);
    }
    const info = db
      .prepare(
        `UPDATE pickup_cards
            SET status = 'closed', closed_at = ?, close_reason = 'owner_closed',
                owner_check_required = 0, version = version + 1, updated_at = ?
          WHERE id = ? AND version = ? AND status IN ('open','accepted','picked_up')`,
      )
      .run(ts, ts, cardId, expectedVersion);
    if (info.changes === 0) {
      const fresh = getPickupCardRow(db, cardId);
      if (!fresh) return fail(404, 'not_found', '代取卡不存在');
      return fail(409, 'version_conflict', '代取卡已被更新，请刷新后重试', fresh);
    }
    cancelReminders(db, cardId, ts);
    syncLinkedPickupMessage(db, cardId, ts);
    return { ok: true, card: getPickupCardRow(db, cardId) as PickupCardRow };
  });
}

// ============================================================================
// 7) 物流联动（供快递查件/签收写入方调用）
// ============================================================================

/**
 * 物流状态同步：
 *  - delivered：把该货主该包裹的所有活动卡单向关单（logistics_delivered），取消待发提醒；
 *  - in_transit / pickup：只做 logistics_state 单调更新（不降级、不推进版本、不重开终态）。
 *  - 重复/乱序调用安全：已终态的卡不再变化，closed 永远不会变回 active。
 */
export function syncPickupCardsFromLogistics(
  db: Db,
  params: PickupLogisticsSyncParams,
): PickupLogisticsSyncResult {
  ensurePickupCardsSchema(db);
  const status = params.status;
  const ts = normalizeNow(params.nowIso);
  if (status !== 'in_transit' && status !== 'pickup' && status !== 'delivered') {
    return { matched: 0, closed_card_ids: [], status };
  }
  const ownerId = (params.ownerId ?? '').trim();
  if (!ownerId) return { matched: 0, closed_card_ids: [], status };

  const run = db.transaction((): PickupLogisticsSyncResult => {
    let cards: PickupCardRow[] = [];
    if (params.packageId && params.packageId.trim()) {
      cards = db
        .prepare(
          `SELECT * FROM pickup_cards
            WHERE owner_id = ? AND package_id = ?
              AND status IN ('open','accepted','picked_up')`,
        )
        .all(ownerId, params.packageId.trim()) as PickupCardRow[];
    } else if (params.trackingNo && params.trackingNo.trim()) {
      cards = db
        .prepare(
          `SELECT c.* FROM pickup_cards c
             JOIN packages p ON p.id = c.package_id AND p.owner_id = c.owner_id
            WHERE c.owner_id = ? AND p.tracking_no = ? AND p.deleted_at IS NULL
              AND c.status IN ('open','accepted','picked_up')`,
        )
        .all(ownerId, params.trackingNo.trim()) as PickupCardRow[];
    }
    if (cards.length === 0) return { matched: 0, closed_card_ids: [], status };

    const closedIds: string[] = [];
    if (status === 'delivered') {
      const upd = db.prepare(
        `UPDATE pickup_cards
            SET status = 'closed', closed_at = ?, close_reason = 'logistics_delivered',
                logistics_state = 'delivered', owner_check_required = 0,
                version = version + 1, updated_at = ?
          WHERE id = ? AND status IN ('open','accepted','picked_up')`,
      );
      for (const card of cards) {
        const info = upd.run(ts, ts, card.id);
        if (info.changes > 0) {
          closedIds.push(card.id);
          cancelReminders(db, card.id, ts);
          syncLinkedPickupMessage(db, card.id, ts);
        }
      }
    } else {
      const updState = db.prepare(
        `UPDATE pickup_cards SET logistics_state = ?
          WHERE id = ? AND status IN ('open','accepted','picked_up') AND logistics_state <> 'delivered'`,
      );
      for (const card of cards) {
        const nextState = maxLogistics(card.logistics_state, status);
        if (nextState !== card.logistics_state) updState.run(nextState, card.id);
      }
    }
    return { matched: cards.length, closed_card_ids: closedIds, status };
  });
  return run.immediate();
}

// ============================================================================
// 8) 发到家庭群：只发卡片引用 + 允许的脱敏摘要（幂等，只重发同一引用）
// ============================================================================

export interface PickupCardShareResult {
  ok: boolean;
  status: number;
  error?: string;
  message?: string;
  card?: PickupCardRow;
  family_message?: Record<string, unknown>;
  /** true = 本次新建了消息；false = 已存在同一引用的消息（幂等返回） */
  created?: boolean;
}

/** 截止时间展示文案：按北京时间给出 YYYY-MM-DD HH:mm。 */
export function formatPickupDeadlineLabel(iso: string): string {
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return iso;
  const sh = new Date(ms + 8 * 3600_000).toISOString();
  return `${sh.slice(0, 10)} ${sh.slice(11, 16)}`;
}

/** 家庭群消息正文：仅脱敏标题、驿站简称、时限与可选留言，不含凭证/单号/手机号/原始待办。 */
export function buildPickupCardShareText(
  row: Pick<PickupCardRow, 'title' | 'station' | 'pickup_by' | 'note'>,
): string {
  const lines = [`请家人帮忙代取快递：${(row.title ?? '').trim() || PICKUP_TITLE_FALLBACK}`];
  if (row.station && row.station.trim()) lines.push(`驿站：${row.station.trim()}`);
  lines.push(`请于 ${formatPickupDeadlineLabel(row.pickup_by)} 前取件`);
  if (row.note && row.note.trim()) lines.push(`留言：${row.note.trim()}`);
  return lines.join('\n');
}

/**
 * 把代取卡作为“聊天引用”发到家庭群。
 *  - 仅货主可发；卡必须存在且仍处于活动状态（open/accepted/picked_up）。
 *  - 聊天消息只写入 linked_entity_type='pickup_card' + linked_entity_id=卡号 与安全摘要正文；
 *    不写入包裹 id、原始待办、取件凭证、完整单号、手机号。
 *  - 幂等：卡上已有 family_message_id 且对应消息未删除 → 原样返回那条消息（created=false，不新发）；
 *    同一包裹再次发起代取会被路由以 409 + 原卡收敛，因此不会产生第二条引用。
 *  - 不推进卡片 version；状态变化通过 syncLinkedPickupMessage 以 linked_update 事件推给原消息。
 */
export function sharePickupCardToFamilyChat(
  db: Db,
  cardId: string,
  actorId: string,
  now?: string,
): PickupCardShareResult {
  ensurePickupCardsSchema(db);
  const ts = normalizeNow(now);
  return db
    .transaction((): PickupCardShareResult => {
      // 先对账：已签收/已过期的卡不能借分享“复活”或被重新发到群里。
      reconcileInTxn(db, ts);
      const row = getPickupCardRow(db, cardId);
      if (!row) return { ok: false, status: 404, error: 'not_found', message: '代取卡不存在' };
      if (row.owner_id !== actorId) {
        return { ok: false, status: 403, error: 'forbidden', message: '只有货主可以把代取卡发到家庭群' };
      }
      if (!activeMemberExists(db, actorId)) {
        return { ok: false, status: 403, error: 'forbidden', message: '成员不存在或已停用' };
      }

      if (row.family_message_id) {
        const existing = getFamilyMessageRow(db, row.family_message_id);
        if (existing && !existing['deleted_at'] && isActivePickupStatus(row.status)) {
          // 幂等重发：同一引用原样返回（仅活动卡；已结束的卡即使曾发过群也按无效状态处理）。
          return { ok: true, status: 200, card: row, family_message: existing, created: false };
        }
      }

      if (!isActivePickupStatus(row.status)) {
        return {
          ok: false,
          status: 409,
          error: 'invalid_transition',
          message: '代取卡已结束，不能再发到家庭群',
          card: row,
        };
      }

      const authorName = memberName(db, actorId) ?? '家人';
      const messageId = randomUUID();
      const nextSeq = (
        db.prepare('SELECT COALESCE(MAX(seq), 0) + 1 AS n FROM family_messages').get() as { n: number }
      ).n;
      const content = buildPickupCardShareText(row);
      db.prepare(
        `INSERT INTO family_messages
           (id, owner_id, author_name, content, image_url, is_pinned, pinned_by, pinned_at, edited_at,
            seq, created_at, updated_at, reply_to_id, mentions_json, linked_entity_type, linked_entity_id)
         VALUES (?, ?, ?, ?, NULL, 0, NULL, NULL, NULL, ?, ?, ?, NULL, '[]', 'pickup_card', ?)`,
      ).run(messageId, actorId, authorName, content, nextSeq, ts, ts, row.id);
      db.prepare('UPDATE pickup_cards SET family_message_id = ? WHERE id = ?').run(messageId, row.id);
      const msgRow = getFamilyMessageRow(db, messageId) as Record<string, unknown>;
      publishAfterCommit(db, familyMessageEvent(msgRow, 'created'));
      const fresh = getPickupCardRow(db, cardId) ?? row;
      return { ok: true, status: 201, card: fresh, family_message: msgRow, created: true };
    })
    .immediate();
}
