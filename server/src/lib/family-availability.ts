/**
 * E1 家庭共同空闲时段（v2.8.x）
 *
 * 设计要点：
 * - 只有被发起人明确选中的成员（family_availability_participants）才参与计算；
 *   未受邀 / 已停用成员的 availability 一律为 'unknown'，不返回任何空闲忙闲区间。
 * - 忙闲只由该成员自己的 shift_templates + shift_exceptions 推算（按人查询，owner 隔离），
 *   默认响应只出现 busy/free 区间，绝不出现班次名、备注、颜色、模板 id 等明细。
 * - 候选时段是「全部已知参与者的公共空闲交集」，30 分钟网格，最多 3 个，按参与人数降序、时间升序。
 * - 选定时段后给每位参与者生成一条邀请，并记录该成员在该时段的班次指纹；
 *   参与者接受后若指纹变化，邀请 needs_reconfirm=true（不解释原因、不暴露班次）。
 * - 所有时间按固定 UTC+8（Asia/Shanghai 无夏令时）的墙上时间解释与输出。
 */

import { createHash, randomUUID } from 'node:crypto';
import type BetterSqlite3 from 'better-sqlite3';
import { nowIso } from '../db/index.js';
import { HttpError } from './sync.js';

export type AvailabilityDb = BetterSqlite3.Database;

const TZ_OFFSET_MINUTES = 8 * 60;
const DAY_MS = 24 * 60 * 60 * 1000;
const MINUTE_MS = 60 * 1000;
const SLOT_STEP_MINUTES = 30;

export const MAX_POLL_DAYS = 31;
export const MAX_PROPOSED_SLOTS = 3;
export const MAX_POLL_MEMBERS = 50;
export const MIN_DURATION_MINUTES = 15;
export const MAX_DURATION_MINUTES = 720;
const MAX_TITLE_LENGTH = 80;

export type AvailabilityKind = 'known' | 'unknown';
export type PollStatus = 'open' | 'selected' | 'cancelled';
export type SlotStatus = 'candidate' | 'selected' | 'cancelled' | 'superseded';
export type InvitationStatus = 'pending' | 'accepted' | 'declined' | 'cancelled';

export interface PublicInterval {
  date: string;
  start: string;
  end: string;
}

export interface PublicSlot {
  id: string;
  date: string;
  start: string;
  end: string;
  start_at: string;
  end_at: string;
  start_minutes: number;
  end_minutes: number;
  duration_minutes: number;
  participant_count: number;
  status: SlotStatus;
}

export interface PublicInvitation {
  id: string;
  member_id: string;
  status: InvitationStatus;
  responded_at: string | null;
  needs_reconfirm: boolean;
}

export interface PublicPoll {
  id: string;
  creator_id: string;
  title: string;
  date_from: string;
  date_to: string;
  duration_minutes: number;
  earliest_time: string;
  latest_time: string;
  status: PollStatus;
  selected_slot_id: string | null;
  member_ids: string[];
  role: 'creator' | 'participant';
  created_at: string;
  updated_at: string;
}

export interface MemberAvailability {
  member_id: string;
  name: string;
  participant: boolean;
  availability: AvailabilityKind;
  busy?: PublicInterval[];
  free?: PublicInterval[];
}

export interface CreatePollInput {
  title?: string | null;
  member_ids: string[];
  date_from: string;
  date_to: string;
  duration_minutes: number;
  earliest_time?: string | null;
  latest_time?: string | null;
}

interface PollRow {
  id: string;
  creator_id: string;
  title: string;
  date_from: string;
  date_to: string;
  duration_minutes: number;
  earliest_time: string;
  latest_time: string;
  status: PollStatus;
  selected_slot_id: string | null;
  created_at: string;
  updated_at: string;
}

interface SlotRow {
  id: string;
  poll_id: string;
  date: string;
  start_time: string;
  end_time: string;
  start_minutes: number;
  end_minutes: number;
  participant_count: number;
  status: SlotStatus;
  created_at: string;
  updated_at: string;
}

interface InvitationRow {
  id: string;
  poll_id: string;
  slot_id: string;
  member_id: string;
  invited_by: string;
  status: InvitationStatus;
  shift_fingerprint: string | null;
  responded_at: string | null;
  created_at: string;
  updated_at: string;
}

interface ShiftTemplateRow {
  id: string;
  start_time: string;
  end_time: string;
  cross_day: number;
  start_date: string | null;
  cycle_days: number | null;
  is_active: number;
}

interface ShiftExceptionRow {
  id: string;
  template_id: string;
  date: string;
  kind: string;
  override_start: string | null;
  override_end: string | null;
}

interface ShiftOccurrence {
  startMs: number;
  endMs: number;
}

interface DayAvailability {
  date: string;
  busy: Array<[number, number]>;
  free: Array<[number, number]>;
}

interface ParticipantRow {
  member_id: string;
  name: string;
  active: boolean;
  created_at: string;
}

interface CandidateSlot {
  date: string;
  startMin: number;
  endMin: number;
  participantCount: number;
}

// ---------------------------------------------------------------------------
// schema
// ---------------------------------------------------------------------------

export function ensureFamilyAvailabilitySchema(db: AvailabilityDb): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS family_availability_polls (
      id TEXT PRIMARY KEY,
      creator_id TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      date_from TEXT NOT NULL,
      date_to TEXT NOT NULL,
      duration_minutes INTEGER NOT NULL,
      earliest_time TEXT NOT NULL DEFAULT '00:00',
      latest_time TEXT NOT NULL DEFAULT '24:00',
      status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'selected', 'cancelled')),
      selected_slot_id TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      deleted_at TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_family_availability_polls_creator
      ON family_availability_polls(creator_id, updated_at DESC);

    CREATE TABLE IF NOT EXISTS family_availability_participants (
      poll_id TEXT NOT NULL REFERENCES family_availability_polls(id) ON DELETE CASCADE,
      member_id TEXT NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY (poll_id, member_id)
    );
    CREATE INDEX IF NOT EXISTS idx_family_availability_participants_member
      ON family_availability_participants(member_id, poll_id);

    CREATE TABLE IF NOT EXISTS family_availability_slots (
      id TEXT PRIMARY KEY,
      poll_id TEXT NOT NULL REFERENCES family_availability_polls(id) ON DELETE CASCADE,
      date TEXT NOT NULL,
      start_time TEXT NOT NULL,
      end_time TEXT NOT NULL,
      start_minutes INTEGER NOT NULL,
      end_minutes INTEGER NOT NULL,
      participant_count INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'candidate' CHECK (status IN ('candidate', 'selected', 'cancelled', 'superseded')),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_family_availability_slots_poll
      ON family_availability_slots(poll_id, status);

    CREATE TABLE IF NOT EXISTS family_availability_invitations (
      id TEXT PRIMARY KEY,
      poll_id TEXT NOT NULL REFERENCES family_availability_polls(id) ON DELETE CASCADE,
      slot_id TEXT NOT NULL REFERENCES family_availability_slots(id) ON DELETE CASCADE,
      member_id TEXT NOT NULL,
      invited_by TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'declined', 'cancelled')),
      shift_fingerprint TEXT,
      responded_at TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE (slot_id, member_id)
    );
    CREATE INDEX IF NOT EXISTS idx_family_availability_invitations_member
      ON family_availability_invitations(member_id, poll_id);
    CREATE INDEX IF NOT EXISTS idx_family_availability_invitations_poll
      ON family_availability_invitations(poll_id, status);
  `);
}

// ---------------------------------------------------------------------------
// time helpers (fixed UTC+8 wall clock)
// ---------------------------------------------------------------------------

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

function isValidYmd(value: unknown): value is string {
  if (typeof value !== 'string') return false;
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!m) return false;
  const y = Number(m[1]);
  const mo = Number(m[2]);
  const d = Number(m[3]);
  if (y < 1970 || y > 2200 || mo < 1 || mo > 12 || d < 1 || d > 31) return false;
  const t = new Date(Date.UTC(y, mo - 1, d));
  return t.getUTCFullYear() === y && t.getUTCMonth() === mo - 1 && t.getUTCDate() === d;
}

function parseYmd(value: string): { y: number; mo: number; d: number } {
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!m) throw new HttpError(400, 'invalid_date', '日期格式应为 YYYY-MM-DD');
  return { y: Number(m[1]), mo: Number(m[2]), d: Number(m[3]) };
}

/** 当天本地 00:00 对应的 UTC 毫秒。 */
function localMidnightMs(date: string): number {
  const { y, mo, d } = parseYmd(date);
  return Date.UTC(y, mo - 1, d) - TZ_OFFSET_MINUTES * MINUTE_MS;
}

/** 当天本地 00:00 起第 minutes 分钟对应的 UTC 毫秒（minutes 可为 1440，即次日 00:00）。 */
function localMsAt(date: string, minutes: number): number {
  return localMidnightMs(date) + minutes * MINUTE_MS;
}

function addDays(date: string, delta: number): string {
  const { y, mo, d } = parseYmd(date);
  const t = new Date(Date.UTC(y, mo - 1, d + delta));
  return `${t.getUTCFullYear()}-${pad2(t.getUTCMonth() + 1)}-${pad2(t.getUTCDate())}`;
}

function daysBetween(from: string, to: string): number {
  const a = parseYmd(from);
  const b = parseYmd(to);
  return Math.round((Date.UTC(b.y, b.mo - 1, b.d) - Date.UTC(a.y, a.mo - 1, a.d)) / DAY_MS);
}

function eachDate(from: string, to: string): string[] {
  const out: string[] = [];
  let cur = from;
  let guard = 0;
  while (cur <= to && guard < 4000) {
    out.push(cur);
    cur = addDays(cur, 1);
    guard += 1;
  }
  return out;
}

function parseClockStrict(value: string, allow24: boolean): number | null {
  const m = /^(\d{2}):(\d{2})$/.exec(value);
  if (!m) return null;
  const h = Number(m[1]);
  const mi = Number(m[2]);
  if (mi > 59) return null;
  if (h === 24) return allow24 && mi === 0 ? 1440 : null;
  if (h > 23) return null;
  return h * 60 + mi;
}

function parseClockOrThrow(value: string, allow24: boolean, label: string): number {
  const parsed = parseClockStrict(value, allow24);
  if (parsed === null) {
    throw new HttpError(400, 'invalid_time', `${label}格式应为 HH:mm${allow24 ? '（结束时间可为 24:00）' : ''}`);
  }
  return parsed;
}

function minutesToClock(minutes: number): string {
  if (minutes === 1440) return '24:00';
  return `${pad2(Math.floor(minutes / 60))}:${pad2(minutes % 60)}`;
}

function localIso(ms: number): string {
  const t = new Date(ms + TZ_OFFSET_MINUTES * MINUTE_MS);
  return `${t.getUTCFullYear()}-${pad2(t.getUTCMonth() + 1)}-${pad2(t.getUTCDate())}T${pad2(t.getUTCHours())}:${pad2(t.getUTCMinutes())}:00+08:00`;
}

// ---------------------------------------------------------------------------
// shift occurrences (mirrors app/lib/utils/shift_schedule.dart expandShifts)
// ---------------------------------------------------------------------------

function computeOccurrences(db: AvailabilityDb, ownerId: string, dates: string[]): ShiftOccurrence[] {
  if (dates.length === 0) return [];
  const templates = db
    .prepare(
      `SELECT id, start_time, end_time, cross_day, start_date, cycle_days, is_active
         FROM shift_templates
        WHERE owner_id = ? AND deleted_at IS NULL
        ORDER BY rowid ASC`,
    )
    .all(ownerId) as ShiftTemplateRow[];
  if (templates.length === 0) return [];

  const minDate = dates[0]!;
  const maxDate = dates[dates.length - 1]!;
  const exceptions = db
    .prepare(
      `SELECT id, template_id, date, kind, override_start, override_end
         FROM shift_exceptions
        WHERE owner_id = ? AND deleted_at IS NULL AND date >= ? AND date <= ?
        ORDER BY date ASC, updated_at ASC, rowid ASC`,
    )
    .all(ownerId, minDate, maxDate) as ShiftExceptionRow[];

  // 同一模板同一天多条有效例外时，按更新/写入顺序后者覆盖前者（与客户端 last-wins 一致）。
  const exceptionByKey = new Map<string, ShiftExceptionRow>();
  for (const ex of exceptions) exceptionByKey.set(`${ex.template_id}\u0000${ex.date}`, ex);

  const occurrences: ShiftOccurrence[] = [];
  for (const tpl of templates) {
    if (!tpl.id || Number(tpl.is_active) !== 1) continue;
    // 客户端要求模板必须有合法 start_date（开始日期之前不生效）。
    if (!isValidYmd(tpl.start_date)) continue;
    const cycleRaw = Number(tpl.cycle_days);
    const cycle = Number.isInteger(cycleRaw) && cycleRaw >= 1 && cycleRaw <= 31 ? cycleRaw : 7;

    for (const date of dates) {
      if (date < tpl.start_date) continue;
      const diff = daysBetween(tpl.start_date, date);
      if (diff < 0 || diff % cycle !== 0) continue;

      let startText: string | null | undefined = tpl.start_time;
      let endText: string | null | undefined = tpl.end_time;
      const ex = exceptionByKey.get(`${tpl.id}\u0000${date}`);
      if (ex) {
        if (ex.kind === 'cancel') continue;
        if (ex.kind === 'override' || ex.kind === 'swap') {
          // 只有同时给出合法的 override_start/override_end 才替换时间；否则保留模板时间（仅改备注）。
          if (
            typeof ex.override_start === 'string' &&
            typeof ex.override_end === 'string' &&
            parseClockStrict(ex.override_start, false) !== null &&
            parseClockStrict(ex.override_end, false) !== null
          ) {
            startText = ex.override_start;
            endText = ex.override_end;
          }
        }
      }

      if (typeof startText !== 'string' || typeof endText !== 'string') continue;
      const sMin = parseClockStrict(startText, false);
      let eMin = parseClockStrict(endText, false);
      if (sMin === null || eMin === null) continue;
      // end <= start 视为跨天班次，归属开始日。
      if (eMin <= sMin) eMin += 1440;
      const startMs = localMsAt(date, sMin);
      const endMs = localMsAt(date, eMin);
      if (endMs <= startMs) continue;
      occurrences.push({ startMs, endMs });
    }
  }
  return occurrences;
}

function mergeRanges(ranges: Array<[number, number]>): Array<[number, number]> {
  const sorted = [...ranges].sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const merged: Array<[number, number]> = [];
  for (const [s, e] of sorted) {
    if (e <= s) continue;
    const last = merged[merged.length - 1];
    if (last && s <= last[1]) {
      if (e > last[1]) last[1] = e;
    } else {
      merged.push([s, e]);
    }
  }
  return merged;
}

function intersectRanges(a: Array<[number, number]>, b: Array<[number, number]>): Array<[number, number]> {
  const out: Array<[number, number]> = [];
  let i = 0;
  let j = 0;
  while (i < a.length && j < b.length) {
    const s = Math.max(a[i]![0], b[j]![0]);
    const e = Math.min(a[i]![1], b[j]![1]);
    if (e > s) out.push([s, e]);
    if (a[i]![1] < b[j]![1]) i += 1;
    else j += 1;
  }
  return out;
}

// ---------------------------------------------------------------------------
// per-member availability for a poll window
// ---------------------------------------------------------------------------

function computeMemberAvailability(db: AvailabilityDb, memberId: string, poll: PollRow): DayAvailability[] {
  const dates = eachDate(poll.date_from, poll.date_to);
  const earliest = parseClockOrThrow(poll.earliest_time, false, '最早时间');
  const latest = parseClockOrThrow(poll.latest_time, true, '最晚时间');
  // 多算前一天，容纳前一天跨零点、延续到当天的班次。
  const occurrences = computeOccurrences(db, memberId, eachDate(addDays(poll.date_from, -1), poll.date_to));

  const out: DayAvailability[] = [];
  for (const date of dates) {
    const dayBase = localMidnightMs(date);
    const winStart = dayBase + earliest * MINUTE_MS;
    const winEnd = dayBase + latest * MINUTE_MS;
    const clipped = occurrences
      .filter((o) => o.endMs > winStart && o.startMs < winEnd)
      .map((o) => [Math.max(o.startMs, winStart), Math.min(o.endMs, winEnd)] as [number, number]);
    const busy = mergeRanges(clipped).map(
      ([s, e]) => [Math.round((s - dayBase) / MINUTE_MS), Math.round((e - dayBase) / MINUTE_MS)] as [number, number],
    );

    const free: Array<[number, number]> = [];
    let cursor = earliest;
    for (const [s, e] of busy) {
      if (s > cursor && cursor < latest) free.push([cursor, Math.min(s, latest)]);
      cursor = Math.max(cursor, e);
    }
    if (cursor < latest) free.push([cursor, latest]);
    out.push({ date, busy, free });
  }
  return out;
}

function dayAvailabilityToIntervals(days: DayAvailability[]): { busy: PublicInterval[]; free: PublicInterval[] } {
  const busy: PublicInterval[] = [];
  const free: PublicInterval[] = [];
  for (const day of days) {
    for (const [s, e] of day.busy) busy.push({ date: day.date, start: minutesToClock(s), end: minutesToClock(e) });
    for (const [s, e] of day.free) free.push({ date: day.date, start: minutesToClock(s), end: minutesToClock(e) });
  }
  return { busy, free };
}

// ---------------------------------------------------------------------------
// shift fingerprint (never returned to clients)
// ---------------------------------------------------------------------------

/**
 * 计算某成员在「某日期所在当前轮班」上的不透明版本号。
 * 包含该成员全部未删除班次模板（保证轮班规则/生效日期变化能被发现）以及
 * 目标日与前一日（跨天携带）的未删除例外行；不包含 name/notes/color。
 */
export function shiftFingerprint(db: AvailabilityDb, memberId: string, date: string): string {
  const prev = addDays(date, -1);
  const templates = db
    .prepare(
      `SELECT id, start_time, end_time, cross_day, start_date, cycle_days, is_active
         FROM shift_templates
        WHERE owner_id = ? AND deleted_at IS NULL
        ORDER BY id ASC`,
    )
    .all(memberId) as Array<Record<string, unknown>>;
  const exceptions = db
    .prepare(
      `SELECT id, template_id, date, kind, override_start, override_end
         FROM shift_exceptions
        WHERE owner_id = ? AND deleted_at IS NULL AND date IN (?, ?)
        ORDER BY date ASC, id ASC`,
    )
    .all(memberId, prev, date) as Array<Record<string, unknown>>;
  const payload = JSON.stringify({ v: 1, templates, exceptions });
  return createHash('sha256').update(payload).digest('hex');
}

function invitationNeedsReconfirm(db: AvailabilityDb, invitation: InvitationRow, slotDate: string): boolean {
  if (invitation.status !== 'accepted') return false;
  return invitation.shift_fingerprint !== shiftFingerprint(db, invitation.member_id, slotDate);
}

// ---------------------------------------------------------------------------
// row helpers
// ---------------------------------------------------------------------------

function getPollRow(db: AvailabilityDb, pollId: string): PollRow | undefined {
  return db
    .prepare(
      `SELECT id, creator_id, title, date_from, date_to, duration_minutes, earliest_time, latest_time,
              status, selected_slot_id, created_at, updated_at
         FROM family_availability_polls
        WHERE id = ? AND deleted_at IS NULL`,
    )
    .get(pollId) as PollRow | undefined;
}

function getSlotRow(db: AvailabilityDb, slotId: string): SlotRow | undefined {
  return db
    .prepare(
      `SELECT id, poll_id, date, start_time, end_time, start_minutes, end_minutes, participant_count,
              status, created_at, updated_at
         FROM family_availability_slots
        WHERE id = ?`,
    )
    .get(slotId) as SlotRow | undefined;
}

function listParticipantIds(db: AvailabilityDb, pollId: string): string[] {
  return (
    db
      .prepare(`SELECT member_id FROM family_availability_participants WHERE poll_id = ? ORDER BY created_at ASC, member_id ASC`)
      .all(pollId) as Array<{ member_id: string }>
  ).map((r) => r.member_id);
}

function listParticipants(db: AvailabilityDb, pollId: string): ParticipantRow[] {
  const rows = db
    .prepare(
      `SELECT p.member_id AS member_id,
              COALESCE(m.name, '') AS name,
              m.is_active AS is_active,
              m.deleted_at AS member_deleted_at,
              p.created_at AS created_at
         FROM family_availability_participants p
         LEFT JOIN members m ON m.id = p.member_id
        WHERE p.poll_id = ?
        ORDER BY p.created_at ASC, p.member_id ASC`,
    )
    .all(pollId) as Array<{
    member_id: string;
    name: string;
    is_active: number | null;
    member_deleted_at: string | null;
    created_at: string;
  }>;
  return rows.map((r) => ({
    member_id: r.member_id,
    name: r.name,
    active: Number(r.is_active) === 1 && !r.member_deleted_at,
    created_at: r.created_at,
  }));
}

function isParticipant(db: AvailabilityDb, pollId: string, memberId: string): boolean {
  const row = db
    .prepare(`SELECT 1 AS ok FROM family_availability_participants WHERE poll_id = ? AND member_id = ?`)
    .get(pollId, memberId) as { ok: number } | undefined;
  return !!row;
}

/** 可见性校验：发起人或参与者；其他人一律 404，不泄露投票存在。 */
function requireVisiblePoll(db: AvailabilityDb, pollId: string, viewerId: string): PollRow {
  const poll = getPollRow(db, pollId);
  if (!poll) throw new HttpError(404, 'not_found', '投票不存在');
  if (poll.creator_id !== viewerId && !isParticipant(db, pollId, viewerId)) {
    throw new HttpError(404, 'not_found', '投票不存在');
  }
  return poll;
}

/** 发起人专属操作：非参与者 404，参与者（非发起人）403。 */
function requireCreatorPoll(db: AvailabilityDb, pollId: string, actorId: string): PollRow {
  const poll = getPollRow(db, pollId);
  if (!poll) throw new HttpError(404, 'not_found', '投票不存在');
  if (poll.creator_id !== actorId) {
    if (!isParticipant(db, pollId, actorId)) throw new HttpError(404, 'not_found', '投票不存在');
    throw new HttpError(403, 'forbidden', '只有发起人可以执行该操作');
  }
  return poll;
}

function publicSlot(row: SlotRow): PublicSlot {
  return {
    id: row.id,
    date: row.date,
    start: row.start_time,
    end: row.end_time,
    start_at: localIso(localMsAt(row.date, row.start_minutes)),
    end_at: localIso(localMsAt(row.date, row.end_minutes)),
    start_minutes: row.start_minutes,
    end_minutes: row.end_minutes,
    duration_minutes: row.end_minutes - row.start_minutes,
    participant_count: row.participant_count,
    status: row.status,
  };
}

function publicPoll(db: AvailabilityDb, row: PollRow, viewerId: string): PublicPoll {
  return {
    id: row.id,
    creator_id: row.creator_id,
    title: row.title,
    date_from: row.date_from,
    date_to: row.date_to,
    duration_minutes: row.duration_minutes,
    earliest_time: row.earliest_time,
    latest_time: row.latest_time,
    status: row.status,
    selected_slot_id: row.selected_slot_id,
    member_ids: listParticipantIds(db, row.id),
    role: row.creator_id === viewerId ? 'creator' : 'participant',
    created_at: row.created_at,
    updated_at: row.updated_at,
  };
}

function publicInvitation(db: AvailabilityDb, row: InvitationRow, slotDate: string): PublicInvitation {
  return {
    id: row.id,
    member_id: row.member_id,
    status: row.status,
    responded_at: row.responded_at,
    needs_reconfirm: invitationNeedsReconfirm(db, row, slotDate),
  };
}

// ---------------------------------------------------------------------------
// create / list / detail
// ---------------------------------------------------------------------------

function normalizeTitle(value: string | null | undefined): string {
  const title = (value ?? '').trim();
  if (title.length > MAX_TITLE_LENGTH) throw new HttpError(400, 'invalid_input', `标题最多 ${MAX_TITLE_LENGTH} 个字符`);
  return title;
}

function normalizeMemberIds(db: AvailabilityDb, raw: string[]): string[] {
  const unique = Array.from(new Set(raw.map((id) => String(id ?? '').trim()).filter(Boolean)));
  if (unique.length === 0) throw new HttpError(400, 'invalid_input', '至少选择一位成员');
  if (unique.length > MAX_POLL_MEMBERS) throw new HttpError(400, 'invalid_input', `最多选择 ${MAX_POLL_MEMBERS} 位成员`);
  const placeholders = unique.map(() => '?').join(',');
  const rows = db
    .prepare(`SELECT id FROM members WHERE id IN (${placeholders}) AND deleted_at IS NULL AND is_active = 1`)
    .all(...unique) as Array<{ id: string }>;
  if (rows.length !== unique.length) {
    throw new HttpError(400, 'invalid_member', '所选成员不存在或已停用');
  }
  return unique;
}

export function createAvailabilityPoll(
  db: AvailabilityDb,
  creatorId: string,
  input: CreatePollInput,
): { poll: PublicPoll } {
  const title = normalizeTitle(input.title);
  if (!Array.isArray(input.member_ids)) throw new HttpError(400, 'invalid_input', 'member_ids 必须为数组');
  const memberIds = normalizeMemberIds(db, input.member_ids);

  if (!isValidYmd(input.date_from)) throw new HttpError(400, 'invalid_date', '开始日期格式应为 YYYY-MM-DD');
  if (!isValidYmd(input.date_to)) throw new HttpError(400, 'invalid_date', '结束日期格式应为 YYYY-MM-DD');
  const days = daysBetween(input.date_from, input.date_to) + 1;
  if (days < 1) throw new HttpError(400, 'invalid_date', '结束日期不能早于开始日期');
  if (days > MAX_POLL_DAYS) throw new HttpError(400, 'invalid_input', `日期范围最多 ${MAX_POLL_DAYS} 天`);

  const duration = Number(input.duration_minutes);
  if (!Number.isInteger(duration) || duration < MIN_DURATION_MINUTES || duration > MAX_DURATION_MINUTES) {
    throw new HttpError(400, 'invalid_input', `所需时长应为 ${MIN_DURATION_MINUTES}-${MAX_DURATION_MINUTES} 分钟的整数`);
  }

  const earliest = input.earliest_time == null ? 0 : parseClockOrThrow(input.earliest_time, false, '最早时间');
  const latest = input.latest_time == null ? 1440 : parseClockOrThrow(input.latest_time, true, '最晚时间');
  if (earliest >= 1440) throw new HttpError(400, 'invalid_time', '最早时间必须早于 24:00');
  if (latest <= earliest) throw new HttpError(400, 'invalid_time', '最晚时间必须晚于最早时间');
  if (duration > latest - earliest) {
    throw new HttpError(400, 'duration_exceeds_window', '所需时长超过了每日可选时间范围');
  }

  const id = randomUUID();
  const now = nowIso();
  db.transaction(() => {
    db.prepare(
      `INSERT INTO family_availability_polls
         (id, creator_id, title, date_from, date_to, duration_minutes, earliest_time, latest_time,
          status, selected_slot_id, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, ?)`,
    ).run(
      id,
      creatorId,
      title,
      input.date_from,
      input.date_to,
      duration,
      minutesToClock(earliest),
      minutesToClock(latest),
      now,
      now,
    );
    const insertParticipant = db.prepare(
      `INSERT INTO family_availability_participants (poll_id, member_id, created_at) VALUES (?, ?, ?)`,
    );
    for (const memberId of memberIds) insertParticipant.run(id, memberId, now);
  })();

  const row = getPollRow(db, id)!;
  return { poll: publicPoll(db, row, creatorId) };
}

export function listAvailabilityPolls(db: AvailabilityDb, viewerId: string): {
  polls: Array<
    PublicPoll & {
      participant_count: number;
      selected_slot: PublicSlot | null;
      my_invitation: PublicInvitation | null;
    }
  >;
} {
  const rows = db
    .prepare(
      `SELECT p.id, p.creator_id, p.title, p.date_from, p.date_to, p.duration_minutes,
              p.earliest_time, p.latest_time, p.status, p.selected_slot_id, p.created_at, p.updated_at,
              (SELECT COUNT(*) FROM family_availability_participants c WHERE c.poll_id = p.id) AS participant_count
         FROM family_availability_polls p
        WHERE p.deleted_at IS NULL
          AND (p.creator_id = ? OR EXISTS (
                SELECT 1 FROM family_availability_participants m WHERE m.poll_id = p.id AND m.member_id = ?
              ))
        ORDER BY p.updated_at DESC, p.created_at DESC
        LIMIT 50`,
    )
    .all(viewerId, viewerId) as Array<PollRow & { participant_count: number }>;

  const polls = rows.map((row) => {
    const slot = row.selected_slot_id ? getSlotRow(db, row.selected_slot_id) : undefined;
    const activeSlot = slot && slot.status === 'selected' ? slot : undefined;
    let myInvitation: PublicInvitation | null = null;
    if (activeSlot) {
      const inv = db
        .prepare(
          `SELECT id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint,
                  responded_at, created_at, updated_at
             FROM family_availability_invitations
            WHERE slot_id = ? AND member_id = ?`,
        )
        .get(activeSlot.id, viewerId) as InvitationRow | undefined;
      if (inv) myInvitation = publicInvitation(db, inv, activeSlot.date);
    }
    return {
      ...publicPoll(db, row, viewerId),
      participant_count: row.participant_count,
      selected_slot: activeSlot ? publicSlot(activeSlot) : null,
      my_invitation: myInvitation,
    };
  });
  return { polls };
}

export function getAvailabilityPollDetail(
  db: AvailabilityDb,
  viewerId: string,
  pollId: string,
): {
  poll: PublicPoll;
  members: MemberAvailability[];
  candidates: PublicSlot[];
  selected: {
    slot: PublicSlot;
    invitations?: PublicInvitation[];
    needs_reconfirm_count?: number;
    my_invitation?: PublicInvitation | null;
  } | null;
} {
  const poll = requireVisiblePoll(db, pollId, viewerId);
  const isCreator = poll.creator_id === viewerId;
  const participants = listParticipants(db, pollId);

  const membersOut: MemberAvailability[] = [];
  for (const p of participants) {
    if (p.active) {
      const intervals = dayAvailabilityToIntervals(computeMemberAvailability(db, p.member_id, poll));
      membersOut.push({
        member_id: p.member_id,
        name: p.name,
        participant: true,
        availability: 'known',
        busy: intervals.busy,
        free: intervals.free,
      });
    } else {
      // 已停用/已删除的参与者：不计算、不返回任何区间。
      membersOut.push({ member_id: p.member_id, name: p.name, participant: true, availability: 'unknown' });
    }
  }

  // 发起人可以看到其他在册成员为「未参与/时间未知」，但不出现任何忙闲区间；非发起人只看到参与者。
  if (isCreator) {
    const participantIdSet = new Set(participants.map((p) => p.member_id));
    const others = db
      .prepare(`SELECT id, name FROM members WHERE deleted_at IS NULL AND is_active = 1 ORDER BY name ASC, id ASC`)
      .all() as Array<{ id: string; name: string }>;
    for (const other of others) {
      if (participantIdSet.has(other.id)) continue;
      membersOut.push({
        member_id: other.id,
        name: other.name,
        participant: false,
        availability: 'unknown',
      });
    }
  }

  let candidates: PublicSlot[] = [];
  if (isCreator && poll.status === 'open') {
    candidates = (
      db
        .prepare(
          `SELECT id, poll_id, date, start_time, end_time, start_minutes, end_minutes, participant_count,
                  status, created_at, updated_at
             FROM family_availability_slots
            WHERE poll_id = ? AND status = 'candidate'
            ORDER BY participant_count DESC, date ASC, start_minutes ASC`,
        )
        .all(pollId) as SlotRow[]
    ).map(publicSlot);
  }

  let selected: {
    slot: PublicSlot;
    invitations?: PublicInvitation[];
    needs_reconfirm_count?: number;
    my_invitation?: PublicInvitation | null;
  } | null = null;
  const selectedSlot = poll.selected_slot_id ? getSlotRow(db, poll.selected_slot_id) : undefined;
  if (selectedSlot && selectedSlot.status === 'selected') {
    const invitations = db
      .prepare(
        `SELECT id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint,
                responded_at, created_at, updated_at
           FROM family_availability_invitations
          WHERE slot_id = ?
          ORDER BY created_at ASC, member_id ASC`,
      )
      .all(selectedSlot.id) as InvitationRow[];
    if (isCreator) {
      const publicInvites = invitations.map((inv) => publicInvitation(db, inv, selectedSlot.date));
      selected = {
        slot: publicSlot(selectedSlot),
        invitations: publicInvites,
        needs_reconfirm_count: publicInvites.filter((inv) => inv.needs_reconfirm).length,
      };
    } else {
      const mine = invitations.find((inv) => inv.member_id === viewerId);
      selected = {
        slot: publicSlot(selectedSlot),
        my_invitation: mine ? publicInvitation(db, mine, selectedSlot.date) : null,
      };
    }
  }

  return {
    poll: publicPoll(db, poll, viewerId),
    members: membersOut,
    candidates,
    selected,
  };
}

// ---------------------------------------------------------------------------
// candidate computation
// ---------------------------------------------------------------------------

function computeCommonSlots(db: AvailabilityDb, poll: PollRow, memberIds: string[]): CandidateSlot[] {
  if (memberIds.length === 0) return [];
  const dates = eachDate(poll.date_from, poll.date_to);
  const freeByMember: Array<Map<string, Array<[number, number]>>> = memberIds.map((memberId) => {
    const days = computeMemberAvailability(db, memberId, poll);
    return new Map(days.map((d) => [d.date, d.free]));
  });

  const commonByDate = new Map<string, Array<[number, number]>>();
  for (const date of dates) {
    let common: Array<[number, number]> | null = null;
    for (const freeMap of freeByMember) {
      const free = freeMap.get(date) ?? [];
      common = common === null ? [...free] : intersectRanges(common, free);
      if (common.length === 0) break;
    }
    if (common && common.length > 0) commonByDate.set(date, common);
  }

  const duration = poll.duration_minutes;
  const now = Date.now();
  const candidates: CandidateSlot[] = [];
  for (const [date, intervals] of commonByDate) {
    for (const [s, e] of intervals) {
      // 30 分钟网格；每个连续公共空闲段内优先放「最早且互不重叠」的若干段。
      let start = Math.ceil(s / SLOT_STEP_MINUTES) * SLOT_STEP_MINUTES;
      while (start + duration <= e) {
        if (localMsAt(date, start) > now) {
          candidates.push({ date, startMin: start, endMin: start + duration, participantCount: memberIds.length });
        }
        start = Math.ceil((start + duration) / SLOT_STEP_MINUTES) * SLOT_STEP_MINUTES;
      }
    }
  }

  candidates.sort(
    (a, b) =>
      b.participantCount - a.participantCount ||
      localMsAt(a.date, a.startMin) - localMsAt(b.date, b.startMin),
  );
  return candidates.slice(0, MAX_PROPOSED_SLOTS);
}

export function proposeAvailabilitySlots(
  db: AvailabilityDb,
  actorId: string,
  pollId: string,
): { poll: PublicPoll; candidates: PublicSlot[]; known_participant_count: number } {
  const poll = requireCreatorPoll(db, pollId, actorId);
  if (poll.status === 'cancelled') throw new HttpError(409, 'poll_cancelled', '投票已取消');
  if (poll.status === 'selected') {
    throw new HttpError(409, 'slot_selected', '已选定共同时段，如需重新推荐请先取消已选时段');
  }

  const knownIds = listParticipants(db, pollId)
    .filter((p) => p.active)
    .map((p) => p.member_id);
  const proposals = computeCommonSlots(db, poll, knownIds);
  const now = nowIso();

  db.transaction(() => {
    db.prepare(
      `UPDATE family_availability_slots SET status = 'superseded', updated_at = ? WHERE poll_id = ? AND status = 'candidate'`,
    ).run(now, pollId);
    const insertSlot = db.prepare(
      `INSERT INTO family_availability_slots
         (id, poll_id, date, start_time, end_time, start_minutes, end_minutes, participant_count,
          status, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'candidate', ?, ?)`,
    );
    for (const c of proposals) {
      insertSlot.run(
        randomUUID(),
        pollId,
        c.date,
        minutesToClock(c.startMin),
        minutesToClock(c.endMin),
        c.startMin,
        c.endMin,
        c.participantCount,
        now,
        now,
      );
    }
    db.prepare(`UPDATE family_availability_polls SET updated_at = ? WHERE id = ?`).run(now, pollId);
  })();

  const fresh = getPollRow(db, pollId)!;
  const candidates = (
    db
      .prepare(
        `SELECT id, poll_id, date, start_time, end_time, start_minutes, end_minutes, participant_count,
                status, created_at, updated_at
           FROM family_availability_slots
          WHERE poll_id = ? AND status = 'candidate'
          ORDER BY participant_count DESC, date ASC, start_minutes ASC`,
      )
      .all(pollId) as SlotRow[]
  ).map(publicSlot);
  return { poll: publicPoll(db, fresh, actorId), candidates, known_participant_count: knownIds.length };
}

// ---------------------------------------------------------------------------
// choose / invite
// ---------------------------------------------------------------------------

export function chooseAvailabilitySlot(
  db: AvailabilityDb,
  actorId: string,
  pollId: string,
  ref: { candidate_id?: string | null; slot_id?: string | null },
): { poll: PublicPoll; selected: { slot: PublicSlot; invitations: PublicInvitation[] } } {
  const poll = requireCreatorPoll(db, pollId, actorId);
  if (poll.status === 'cancelled') throw new HttpError(409, 'poll_cancelled', '投票已取消');
  const slotId = ref.candidate_id ?? ref.slot_id;
  if (!slotId) throw new HttpError(400, 'invalid_input', '缺少 candidate_id');

  const slot = getSlotRow(db, slotId);
  if (!slot || slot.poll_id !== pollId) throw new HttpError(404, 'slot_not_found', '候选时段不存在');
  if (slot.status !== 'candidate') {
    throw new HttpError(409, 'slot_not_available', '该时段已失效，请重新推荐候选时段');
  }

  const participants = listParticipants(db, pollId);
  const now = nowIso();
  db.transaction(() => {
    // 重新选择时，旧选中时段及其待响应/已接受邀请自动作废。
    const oldSelected = db
      .prepare(`SELECT id FROM family_availability_slots WHERE poll_id = ? AND status = 'selected'`)
      .all(pollId) as Array<{ id: string }>;
    for (const old of oldSelected) {
      db.prepare(
        `UPDATE family_availability_invitations SET status = 'cancelled', updated_at = ?
          WHERE slot_id = ? AND status IN ('pending', 'accepted')`,
      ).run(now, old.id);
    }
    db.prepare(
      `UPDATE family_availability_slots SET status = 'cancelled', updated_at = ? WHERE poll_id = ? AND status = 'selected'`,
    ).run(now, pollId);
    db.prepare(`UPDATE family_availability_slots SET status = 'selected', updated_at = ? WHERE id = ?`).run(now, slotId);
    db.prepare(
      `UPDATE family_availability_polls SET status = 'selected', selected_slot_id = ?, updated_at = ? WHERE id = ?`,
    ).run(slotId, now, pollId);

    const insertInvitation = db.prepare(
      `INSERT INTO family_availability_invitations
         (id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint, responded_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, 'pending', ?, NULL, ?, ?)`,
    );
    for (const p of participants) {
      insertInvitation.run(
        randomUUID(),
        pollId,
        slotId,
        p.member_id,
        actorId,
        shiftFingerprint(db, p.member_id, slot.date),
        now,
        now,
      );
    }
  })();

  const freshPoll = getPollRow(db, pollId)!;
  const freshSlot = getSlotRow(db, slotId)!;
  const invitations = (
    db
      .prepare(
        `SELECT id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint,
                responded_at, created_at, updated_at
           FROM family_availability_invitations
          WHERE slot_id = ?
          ORDER BY created_at ASC, member_id ASC`,
      )
      .all(slotId) as InvitationRow[]
  ).map((inv) => publicInvitation(db, inv, freshSlot.date));

  return {
    poll: publicPoll(db, freshPoll, actorId),
    selected: { slot: publicSlot(freshSlot), invitations },
  };
}

// ---------------------------------------------------------------------------
// respond
// ---------------------------------------------------------------------------

export type InvitationResponseAction = 'accept' | 'decline';

export function respondAvailabilityInvitation(
  db: AvailabilityDb,
  actorId: string,
  invitationId: string,
  action: InvitationResponseAction,
  pollId?: string,
): { poll: PublicPoll; invitation: PublicInvitation } {
  if (action !== 'accept' && action !== 'decline') throw new HttpError(400, 'invalid_input', '响应只能为 accept 或 decline');
  const invitation = db
    .prepare(
      `SELECT id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint,
              responded_at, created_at, updated_at
         FROM family_availability_invitations
        WHERE id = ?`,
    )
    .get(invitationId) as InvitationRow | undefined;
  // 非受邀人一律 404，不确认邀请是否存在。
  if (!invitation || invitation.member_id !== actorId || (pollId && invitation.poll_id !== pollId)) {
    throw new HttpError(404, 'not_found', '邀请不存在');
  }
  const poll = requireVisiblePoll(db, invitation.poll_id, actorId);
  const slot = getSlotRow(db, invitation.slot_id);
  if (
    !slot ||
    poll.status !== 'selected' ||
    poll.selected_slot_id !== slot.id ||
    slot.status !== 'selected' ||
    invitation.status === 'cancelled'
  ) {
    throw new HttpError(409, 'slot_cancelled', '该邀请已失效');
  }

  const now = nowIso();
  if (action === 'decline') {
    db.prepare(
      `UPDATE family_availability_invitations SET status = 'declined', responded_at = ?, updated_at = ? WHERE id = ?`,
    ).run(now, now, invitation.id);
    db.prepare(`UPDATE family_availability_polls SET updated_at = ? WHERE id = ?`).run(now, poll.id);
    const freshInv = getInvitationRow(db, invitation.id)!;
    return { poll: publicPoll(db, getPollRow(db, poll.id)!, actorId), invitation: publicInvitation(db, freshInv, slot.date) };
  }

  // 接受前再校验一次当前空闲情况：若已与本人现有班次冲突，不暴露具体班次，只提示时段冲突。
  const member = db
    .prepare(`SELECT is_active, deleted_at FROM members WHERE id = ?`)
    .get(actorId) as { is_active: number; deleted_at: string | null } | undefined;
  if (!member || Number(member.is_active) !== 1 || member.deleted_at) {
    throw new HttpError(409, 'member_inactive', '当前成员已停用');
  }
  const slotStart = localMsAt(slot.date, slot.start_minutes);
  const slotEnd = localMsAt(slot.date, slot.end_minutes);
  const occurrences = computeOccurrences(db, actorId, [addDays(slot.date, -1), slot.date]);
  const conflict = occurrences.some((o) => o.startMs < slotEnd && o.endMs > slotStart);
  if (conflict) {
    throw new HttpError(409, 'slot_conflict', '该时段与你的现有安排冲突，无法接受');
  }

  const fingerprint = shiftFingerprint(db, actorId, slot.date);
  db.transaction(() => {
    db.prepare(
      `UPDATE family_availability_invitations
          SET status = 'accepted', shift_fingerprint = ?, responded_at = ?, updated_at = ?
        WHERE id = ?`,
    ).run(fingerprint, now, now, invitation.id);
    db.prepare(`UPDATE family_availability_polls SET updated_at = ? WHERE id = ?`).run(now, poll.id);
  })();

  const freshInv = getInvitationRow(db, invitation.id)!;
  return { poll: publicPoll(db, getPollRow(db, poll.id)!, actorId), invitation: publicInvitation(db, freshInv, slot.date) };
}

function getInvitationRow(db: AvailabilityDb, invitationId: string): InvitationRow | undefined {
  return db
    .prepare(
      `SELECT id, poll_id, slot_id, member_id, invited_by, status, shift_fingerprint,
              responded_at, created_at, updated_at
         FROM family_availability_invitations
        WHERE id = ?`,
    )
    .get(invitationId) as InvitationRow | undefined;
}

// ---------------------------------------------------------------------------
// cancel
// ---------------------------------------------------------------------------

export function cancelAvailabilitySlot(
  db: AvailabilityDb,
  actorId: string,
  pollId: string,
  slotId: string,
): { poll: PublicPoll; slot: PublicSlot } {
  const poll = requireCreatorPoll(db, pollId, actorId);
  const slot = getSlotRow(db, slotId);
  if (!slot || slot.poll_id !== pollId) throw new HttpError(404, 'slot_not_found', '时段不存在');
  if (slot.status === 'superseded') {
    throw new HttpError(409, 'slot_not_available', '该候选时段已失效');
  }

  if (poll.status !== 'cancelled' && slot.status !== 'cancelled') {
    const now = nowIso();
    db.transaction(() => {
      if (slot.status === 'selected') {
        db.prepare(
          `UPDATE family_availability_invitations SET status = 'cancelled', updated_at = ?
            WHERE slot_id = ? AND status IN ('pending', 'accepted')`,
        ).run(now, slotId);
        db.prepare(`UPDATE family_availability_slots SET status = 'cancelled', updated_at = ? WHERE id = ?`).run(now, slotId);
        db.prepare(
          `UPDATE family_availability_polls SET status = 'open', selected_slot_id = NULL, updated_at = ?
            WHERE id = ? AND status = 'selected'`,
        ).run(now, pollId);
      } else {
        db.prepare(`UPDATE family_availability_slots SET status = 'cancelled', updated_at = ? WHERE id = ?`).run(now, slotId);
        db.prepare(`UPDATE family_availability_polls SET updated_at = ? WHERE id = ?`).run(now, pollId);
      }
    })();
  }

  return {
    poll: publicPoll(db, getPollRow(db, pollId)!, actorId),
    slot: publicSlot(getSlotRow(db, slotId)!),
  };
}

export function cancelAvailabilityPoll(
  db: AvailabilityDb,
  actorId: string,
  pollId: string,
): { poll: PublicPoll } {
  const poll = requireCreatorPoll(db, pollId, actorId);
  if (poll.status === 'cancelled') return { poll: publicPoll(db, poll, actorId) };

  const now = nowIso();
  db.transaction(() => {
    db.prepare(
      `UPDATE family_availability_slots SET status = 'cancelled', updated_at = ?
        WHERE poll_id = ? AND status IN ('candidate', 'selected')`,
    ).run(now, pollId);
    db.prepare(
      `UPDATE family_availability_invitations SET status = 'cancelled', updated_at = ?
        WHERE poll_id = ? AND status IN ('pending', 'accepted')`,
    ).run(now, pollId);
    db.prepare(
      `UPDATE family_availability_polls SET status = 'cancelled', selected_slot_id = NULL, updated_at = ? WHERE id = ?`,
    ).run(now, pollId);
  })();

  return { poll: publicPoll(db, getPollRow(db, pollId)!, actorId) };
}
