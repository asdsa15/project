/**
 * LifeOS 2.8.x · E2 行前清单与旅后整理（服务端确定性模块）
 *
 * 设计要点（对应总方案 §4 E2 / §5.2 / §6.1 / §7 T9）：
 *  - 只新建自己的三张表（trip_prep_state / trip_prep_tasks / trip_prep_selections），
 *    通过 ensureTripPrepSchema(db) 幂等补建；不修改既有 trips / transactions / family_photos。
 *  - 导入幂等：优先 ticket_no（ticket:<no>），否则 source_key；同一成员同一幂等键只对应一个行程。
 *  - 清单任务 id 由 trip_id + 模板 + 条目确定性生成，改期/重导不会产生重复任务。
 *  - 改期只移动 status='pending' 的任务到期日；已完成/已丢弃任务原样保留。
 *  - 退票/取消必须先预览，再显式提交 keep_task_ids；只丢弃未完成且未保留的任务，已完成任务永不删除。
 *  - 旅后候选只读取 owner 本人的 family_photos / transactions；时间窗 + 地点证据（说明文字或行程关联）
 *    同时命中才推荐；地点证据不足的照片/消费不进入候选。
 *  - 只有显式 select 才建立 trip_prep_selections，并在选中时把 transactions.trip_id 指向本行程；
 *    unselect 只撤销关系（照片原记录不动，账目 trip_id 恢复选中前值）。被取消分享的候选不会在重新生成时出现。
 *  - 可见性：private('self'/未知) 行程仅创建者可见；共享行程也只有 confirmed 且未隐藏的同行成员可见摘要。
 *    旅后候选、改期、退票、选入/取消分享仅行程创建者可操作；同行成员可查看摘要/清单并勾选。
 *  - 家庭预览/导出只包含在行共享清单 + 已显式选择分享的照片/消费，不含经纬度、备注、账本未选金额或私人照片。
 */
import { createHash, randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { HttpError } from './sync.js';
import { isTripVisibleToMember } from './trip-visibility.js';
import { applyTripPermissionChange, bumpPermVersions } from './perm-versions.js';

type DB = Database.Database;

const SCHEMA_READY = new WeakSet<object>();

/** 幂等补建 E2 专用表（不改既有表结构）。 */
export function ensureTripPrepSchema(db: DB): void {
  if (SCHEMA_READY.has(db)) return;
  db.exec(`
    CREATE TABLE IF NOT EXISTS trip_prep_state (
      trip_id      TEXT PRIMARY KEY REFERENCES trips(id) ON DELETE CASCADE,
      owner_id     TEXT NOT NULL REFERENCES members(id),
      source_key   TEXT NOT NULL,
      ticket_no    TEXT,
      template     TEXT NOT NULL DEFAULT 'general',
      cancelled_at TEXT,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL,
      UNIQUE (owner_id, source_key)
    );
    CREATE INDEX IF NOT EXISTS ix_trip_prep_state_owner ON trip_prep_state(owner_id);

    CREATE TABLE IF NOT EXISTS trip_prep_tasks (
      id           TEXT PRIMARY KEY,
      trip_id      TEXT NOT NULL REFERENCES trips(id) ON DELETE CASCADE,
      owner_id     TEXT NOT NULL,
      template_key TEXT NOT NULL,
      item_key     TEXT NOT NULL,
      title        TEXT NOT NULL,
      detail       TEXT,
      offset_days  INTEGER NOT NULL,
      due_date     TEXT NOT NULL,
      status       TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','completed','dropped')),
      completed_by TEXT,
      completed_at TEXT,
      dropped_at   TEXT,
      sort_order   INTEGER NOT NULL DEFAULT 0,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL,
      UNIQUE (trip_id, template_key, item_key)
    );
    CREATE INDEX IF NOT EXISTS ix_trip_prep_tasks_trip ON trip_prep_tasks(trip_id, status);

    CREATE TABLE IF NOT EXISTS trip_prep_selections (
      id            TEXT PRIMARY KEY,
      trip_id       TEXT NOT NULL REFERENCES trips(id) ON DELETE CASCADE,
      owner_id      TEXT NOT NULL,
      kind          TEXT NOT NULL CHECK (kind IN ('photo','transaction')),
      candidate_key TEXT NOT NULL,
      source_id     TEXT NOT NULL,
      status        TEXT NOT NULL DEFAULT 'selected' CHECK (status IN ('selected','removed')),
      prior_trip_id TEXT,
      snapshot_json TEXT,
      selected_at   TEXT,
      removed_at    TEXT,
      created_at    TEXT NOT NULL,
      updated_at    TEXT NOT NULL,
      UNIQUE (trip_id, kind, candidate_key)
    );
    CREATE INDEX IF NOT EXISTS ix_trip_prep_selections_trip ON trip_prep_selections(trip_id, status);
  `);
  SCHEMA_READY.add(db);
}

/* ------------------------------------------------------------------ */
/* 模板                                                                */
/* ------------------------------------------------------------------ */

export type ChecklistTemplateKey = 'general' | 'business' | 'family';
export const TRIP_PREP_TEMPLATE_KEYS = ['general', 'business', 'family'] as const;

type TemplateItem = { key: string; title: string; detail: string; offset_days: number };

/** 固定清单模板：到期日 = 出发日 + offset_days（负数为出发前）。 */
export const TRIP_PREP_TEMPLATES: Record<ChecklistTemplateKey, { label: string; items: readonly TemplateItem[] }> = {
  general: {
    label: '通用出行',
    items: [
      { key: 'confirm_ticket', title: '核对车票/机票与证件有效期', detail: '确认出发时间、车次/航班与乘车人证件', offset_days: -7 },
      { key: 'book_stay', title: '确认住宿、接送与当地交通', detail: '核对入住日期与接送时间', offset_days: -3 },
      { key: 'pack', title: '按清单整理行李与随身药品', detail: '证件、充电器、雨具、常用药', offset_days: -1 },
      { key: 'departure_check', title: '出发当天核对票务与出发时间', detail: '提前查看站口/登机口与天气', offset_days: 0 },
    ],
  },
  business: {
    label: '商务出差',
    items: [
      { key: 'confirm_ticket', title: '确认出差审批与票务行程', detail: '核对审批、票务与报销要求', offset_days: -7 },
      { key: 'book_stay', title: '预订住宿与会场间交通', detail: '确认入住时间与会场地址', offset_days: -3 },
      { key: 'meeting_kit', title: '准备会议材料与设备', detail: '电脑、转接头、演示文件与名片', offset_days: -1 },
      { key: 'departure_check', title: '出发当天核对证件与日程', detail: '证件、门禁与首场会议时间', offset_days: 0 },
    ],
  },
  family: {
    label: '家庭出游',
    items: [
      { key: 'confirm_ticket', title: '确认全家证件与票务', detail: '核对每位同行人的票务与证件', offset_days: -7 },
      { key: 'book_stay', title: '确认住宿与老幼出行需求', detail: '房型、加床、无障碍与餐食', offset_days: -3 },
      { key: 'pack', title: '整理全家行李与常用药', detail: '儿童/老人用品、常用药与雨具', offset_days: -1 },
      { key: 'departure_check', title: '出发当天清点成员与物品', detail: '核对人数、证件、门票与出发时间', offset_days: 0 },
    ],
  },
};

/* ------------------------------------------------------------------ */
/* 行类型                                                              */
/* ------------------------------------------------------------------ */

type TransportMode = 'plane' | 'train' | 'car' | 'other';
const TRANSPORT_MODES = ['plane', 'train', 'car', 'other'] as const;

export type TripImportInput = {
  source_key?: string | undefined;
  ticket_no?: string | undefined;
  city_name: string;
  province?: string | null | undefined;
  country?: string | null | undefined;
  lat?: number | null | undefined;
  lng?: number | null | undefined;
  departure_date: string;
  return_date?: string | null | undefined;
  visibility?: 'self' | 'family' | undefined;
  participant_ids?: string[] | undefined;
  companion_ids?: string[] | undefined;
  template?: ChecklistTemplateKey | undefined;
  notes?: string | null | undefined;
  transport_mode?: TransportMode | undefined;
};

type TripRow = {
  id: string;
  city_name: string;
  province: string | null;
  country: string | null;
  lat: number | null;
  lng: number | null;
  start_date: string;
  end_date: string | null;
  notes: string | null;
  photo_urls_json: string | null;
  owner_id: string | null;
  visibility: string;
  rev: number;
  companion_ids_json: string | null;
  visit_type: string;
  transport_mode: string;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

type StateRow = {
  trip_id: string;
  owner_id: string;
  source_key: string;
  ticket_no: string | null;
  template: string;
  cancelled_at: string | null;
  created_at: string;
  updated_at: string;
};

type TaskRow = {
  id: string;
  trip_id: string;
  owner_id: string;
  template_key: string;
  item_key: string;
  title: string;
  detail: string | null;
  offset_days: number;
  due_date: string;
  status: 'pending' | 'completed' | 'dropped';
  completed_by: string | null;
  completed_at: string | null;
  dropped_at: string | null;
  sort_order: number;
  created_at: string;
  updated_at: string;
};

type SelectionRow = {
  id: string;
  trip_id: string;
  owner_id: string;
  kind: 'photo' | 'transaction';
  candidate_key: string;
  source_id: string;
  status: 'selected' | 'removed';
  prior_trip_id: string | null;
  snapshot_json: string | null;
  selected_at: string | null;
  removed_at: string | null;
  created_at: string;
  updated_at: string;
};

type PhotoRow = {
  id: string;
  owner_id: string;
  caption: string | null;
  photo_url: string;
  taken_at: string | null;
  created_at: string;
};

type TxnRow = {
  id: string;
  owner_id: string;
  amount: number;
  type: string;
  category: string | null;
  trip_id: string | null;
  note: string | null;
  counterparty: string | null;
  kind: string;
  confirm_status: string;
  occurred_at: string;
};

type PhotoCandidate = {
  candidate_id: string;
  kind: 'photo';
  source_id: string;
  photo_url: string;
  caption: string | null;
  taken_at: string | null;
  time_basis: 'taken_at' | 'created_at';
  matched_location: string;
  selection: SelectionRow | null;
};

type TxnCandidate = {
  candidate_id: string;
  kind: 'transaction';
  source_id: string;
  transaction_id: string;
  amount: number;
  type: string;
  category: string | null;
  occurred_at: string;
  note: string | null;
  counterparty: string | null;
  matched_location: 'trip_link' | 'text';
  matched_keyword: string | null;
  linked_to_trip: boolean;
  selection: SelectionRow | null;
};

/* ------------------------------------------------------------------ */
/* 基础工具                                                            */
/* ------------------------------------------------------------------ */

const DATE_ONLY_RE = /^\d{4}-\d{2}-\d{2}$/;

function clean(value: unknown): string {
  return typeof value === 'string' ? value.trim() : value === null || value === undefined ? '' : String(value).trim();
}

function sha256Hex(value: string): string {
  return createHash('sha256').update(value, 'utf8').digest('hex');
}

function nowIso(): string {
  return new Date().toISOString();
}

function assertDateOnly(value: string, field: string): void {
  if (!DATE_ONLY_RE.test(value)) throw new HttpError(400, 'invalid_date', `${field} 须为 YYYY-MM-DD`);
  const t = Date.parse(`${value}T00:00:00Z`);
  if (!Number.isFinite(t) || new Date(t).toISOString().slice(0, 10) !== value) {
    throw new HttpError(400, 'invalid_date', `${field} 不是有效日期`);
  }
}

/** 纯日期加减（UTC 日历，不受时区/夏令时影响）。 */
export function addDays(date: string, days: number): string {
  const [y, m, d] = date.split('-').map((n) => Number(n));
  const dt = new Date(Date.UTC(y ?? 1970, (m ?? 1) - 1, (d ?? 1) + days));
  return dt.toISOString().slice(0, 10);
}

function daysBetween(later: string, earlier: string): number {
  const a = Date.parse(`${later}T00:00:00Z`);
  const b = Date.parse(`${earlier}T00:00:00Z`);
  return Math.round((a - b) / 86_400_000);
}

function datePart(raw: unknown): string | null {
  const s = clean(raw);
  const m = /^(\d{4}-\d{2}-\d{2})/.exec(s);
  if (!m) return null;
  const d = m[1];
  if (!d) return null;
  const t = Date.parse(`${d}T00:00:00Z`);
  if (!Number.isFinite(t) || new Date(t).toISOString().slice(0, 10) !== d) return null;
  return d;
}

/** 服务端“今天”按 Asia/Shanghai 计（仅用于判断是否已返程）。 */
function todayInShanghai(now = new Date()): string {
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).format(now);
}

function safeJsonArray(raw: unknown): string[] {
  try {
    const v = JSON.parse(String(raw ?? '[]'));
    return Array.isArray(v) ? v.filter((x): x is string => typeof x === 'string') : [];
  } catch {
    return [];
  }
}

function taskIdFor(tripId: string, templateKey: string, itemKey: string): string {
  return `tpt_${sha256Hex(`${tripId}\n${templateKey}\n${itemKey}`).slice(0, 24)}`;
}

function deterministicTripId(ownerId: string, sourceKey: string): string {
  return `trp_${sha256Hex(`${ownerId}\n${sourceKey}`).slice(0, 24)}`;
}

function isTemplateKey(v: unknown): v is ChecklistTemplateKey {
  return typeof v === 'string' && Object.prototype.hasOwnProperty.call(TRIP_PREP_TEMPLATES, v);
}

/* ------------------------------------------------------------------ */
/* 读取与可见性                                                        */
/* ------------------------------------------------------------------ */

function getTripRow(db: DB, tripId: string): TripRow | undefined {
  return db.prepare(`SELECT * FROM trips WHERE id = ?`).get(tripId) as TripRow | undefined;
}

function getStateByTrip(db: DB, tripId: string): StateRow | undefined {
  return db.prepare(`SELECT * FROM trip_prep_state WHERE trip_id = ?`).get(tripId) as StateRow | undefined;
}

function getStateByOwnerKey(db: DB, ownerId: string, sourceKey: string): StateRow | undefined {
  return db.prepare(`SELECT * FROM trip_prep_state WHERE owner_id = ? AND source_key = ?`).get(ownerId, sourceKey) as StateRow | undefined;
}

function listTaskRows(db: DB, tripId: string): TaskRow[] {
  return db.prepare(`SELECT * FROM trip_prep_tasks WHERE trip_id = ? ORDER BY sort_order ASC, id ASC`).all(tripId) as TaskRow[];
}

type PrepAccess = { state: StateRow; trip: TripRow; role: 'owner' | 'participant' };

/**
 * 行程准备模块的读取鉴权（比通用 sync 更严格）：
 *  - 创建者本人始终可访问；
 *  - 非创建者必须同时满足：① 既有 trip-visibility 规则允许（family/空，非 self/未知）
 *    ② 是 confirmed 且未隐藏、未移除的同行成员。
 * 不满足统一返回 404，避免泄露私有行程是否存在。
 */
function loadPrepAccess(db: DB, memberId: string, tripId: string): PrepAccess {
  const state = getStateByTrip(db, tripId);
  const trip = getTripRow(db, tripId);
  if (!state || !trip || trip.deleted_at) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  // 创建者字段被外部改动的异常行按 fail-closed 处理
  if (trip.owner_id && trip.owner_id !== state.owner_id) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  if (state.owner_id === memberId) return { state, trip, role: 'owner' };
  if (!isTripVisibleToMember(memberId, trip)) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  const participant = db
    .prepare(
      `SELECT 1 AS ok FROM trip_participants
       WHERE trip_id = ? AND member_id = ? AND status = 'confirmed' AND hidden = 0 AND deleted_at IS NULL`,
    )
    .get(tripId, memberId) as { ok: number } | undefined;
  if (!participant) throw new HttpError(404, 'not_found', '行程不存在或无权访问');
  return { state, trip, role: 'participant' };
}

function requireOwner(access: PrepAccess): void {
  if (access.role !== 'owner') throw new HttpError(403, 'forbidden', '仅行程创建者可执行此操作');
}

function listParticipants(db: DB, tripId: string, ownerId: string): Array<{ member_id: string; name: string | null; role: 'owner' | 'participant' }> {
  const owner = db.prepare(`SELECT name FROM members WHERE id = ?`).get(ownerId) as { name: string } | undefined;
  const rows = db
    .prepare(
      `SELECT p.member_id, m.name FROM trip_participants p
       LEFT JOIN members m ON m.id = p.member_id
       WHERE p.trip_id = ? AND p.status = 'confirmed' AND p.hidden = 0 AND p.deleted_at IS NULL
       ORDER BY p.created_at ASC, p.member_id ASC`,
    )
    .all(tripId) as Array<{ member_id: string; name: string | null }>;
  return [
    { member_id: ownerId, name: owner?.name ?? null, role: 'owner' as const },
    ...rows.filter((r) => r.member_id !== ownerId).map((r) => ({ member_id: r.member_id, name: r.name ?? null, role: 'participant' as const })),
  ];
}

/* ------------------------------------------------------------------ */
/* 导入规范化 / 幂等键                                                 */
/* ------------------------------------------------------------------ */

type NormalizedImport = {
  sourceKey: string;
  ticketNo: string | null;
  cityName: string;
  province: string | null | undefined;
  country: string | null | undefined;
  lat: number | null | undefined;
  lng: number | null | undefined;
  departure: string;
  returnDate: string | null;
  visibility: 'self' | 'family' | undefined;
  template: ChecklistTemplateKey | undefined;
  participants: string[] | null;
  notes: string | null | undefined;
  transport: TransportMode | undefined;
};

function normalizeParticipantIds(db: DB, selfId: string, raw: string[]): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const item of raw) {
    const id = clean(item);
    if (!id || id === selfId || seen.has(id)) continue;
    seen.add(id);
    out.push(id);
  }
  if (out.length === 0) return [];
  const placeholders = out.map(() => '?').join(',');
  const rows = db.prepare(`SELECT id FROM members WHERE id IN (${placeholders}) AND is_active = 1 AND deleted_at IS NULL`).all(...out) as Array<{ id: string }>;
  const ok = new Set(rows.map((r) => r.id));
  const missing = out.filter((id) => !ok.has(id));
  if (missing.length > 0) {
    throw new HttpError(400, 'invalid_participant', `同行成员不存在或已停用：${missing.slice(0, 5).join(', ')}`, { unknown_ids: missing });
  }
  return out;
}

function normalizeImportInput(db: DB, memberId: string, input: TripImportInput): NormalizedImport {
  const ticketNoRaw = clean(input.ticket_no);
  const sourceRaw = clean(input.source_key);
  let sourceKey: string;
  let ticketNo: string | null;
  if (ticketNoRaw) {
    ticketNo = ticketNoRaw;
    sourceKey = `ticket:${ticketNoRaw.toLowerCase()}`;
  } else if (sourceRaw) {
    ticketNo = null;
    sourceKey = sourceRaw;
  } else {
    throw new HttpError(400, 'invalid_source_key', '需要 source_key 或 ticket_no 作为幂等键');
  }
  if (sourceKey.length > 200) throw new HttpError(400, 'invalid_source_key', 'source_key 过长');

  const cityName = clean(input.city_name);
  if (!cityName) throw new HttpError(400, 'invalid_city', 'city_name 不能为空');

  const departure = clean(input.departure_date);
  assertDateOnly(departure, 'departure_date');
  let returnDate: string | null = null;
  if (input.return_date !== undefined && input.return_date !== null) {
    const r = clean(input.return_date);
    if (r) {
      assertDateOnly(r, 'return_date');
      if (r < departure) throw new HttpError(400, 'invalid_date_range', '返程日期不能早于出发日期');
      returnDate = r;
    }
  }

  let visibility: 'self' | 'family' | undefined;
  if (input.visibility !== undefined) {
    if (input.visibility !== 'self' && input.visibility !== 'family') throw new HttpError(400, 'invalid_visibility', 'visibility 仅支持 self / family');
    visibility = input.visibility;
  }

  let template: ChecklistTemplateKey | undefined;
  if (input.template !== undefined) {
    if (!isTemplateKey(input.template)) throw new HttpError(400, 'invalid_template', '未知的清单模板');
    template = input.template;
  }

  let transport: TransportMode | undefined;
  if (input.transport_mode !== undefined) {
    if (!(TRANSPORT_MODES as readonly string[]).includes(input.transport_mode)) throw new HttpError(400, 'invalid_transport', '未知的交通方式');
    transport = input.transport_mode;
  }

  let participants: string[] | null = null;
  if (input.participant_ids !== undefined || input.companion_ids !== undefined) {
    participants = normalizeParticipantIds(db, memberId, [...(input.participant_ids ?? []), ...(input.companion_ids ?? [])]);
  }

  const latIn = input.lat;
  const lngIn = input.lng;
  if ((latIn === undefined) !== (lngIn === undefined)) throw new HttpError(400, 'invalid_coordinates', 'lat 与 lng 必须同时提供');
  if ((latIn === null) !== (lngIn === null) && latIn !== undefined) throw new HttpError(400, 'invalid_coordinates', 'lat 与 lng 必须同时提供或同时清空');
  if (typeof latIn === 'number' && (latIn < -90 || latIn > 90)) throw new HttpError(400, 'invalid_coordinates', 'lat 超出范围');
  if (typeof lngIn === 'number' && (lngIn < -180 || lngIn > 180)) throw new HttpError(400, 'invalid_coordinates', 'lng 超出范围');

  const province = input.province === undefined ? undefined : clean(input.province) || null;
  const country = input.country === undefined ? undefined : clean(input.country) || null;
  const notes = input.notes === undefined ? undefined : input.notes === null ? null : clean(input.notes) || null;

  return {
    sourceKey,
    ticketNo,
    cityName,
    province,
    country,
    lat: latIn as number | null | undefined,
    lng: lngIn as number | null | undefined,
    departure,
    returnDate,
    visibility,
    template,
    participants,
    notes,
    transport,
  };
}

function effectiveReturn(oldDeparture: string | null, oldReturn: string | null | undefined, newDeparture: string, requested: string | null): string {
  if (requested) {
    if (requested < newDeparture) throw new HttpError(400, 'invalid_date_range', '返程日期不能早于出发日期');
    return requested;
  }
  if (oldDeparture && oldReturn) {
    const delta = daysBetween(newDeparture, oldDeparture);
    return addDays(oldReturn, delta);
  }
  return newDeparture;
}

function resolveVisibility(n: NormalizedImport, existing: TripRow | undefined): 'self' | 'family' {
  if (n.visibility) return n.visibility;
  if (existing && existing.visibility === 'family') return 'family';
  return 'self';
}

/* ------------------------------------------------------------------ */
/* 任务 / 同行成员写入                                                 */
/* ------------------------------------------------------------------ */

function upsertTasksForTemplate(db: DB, tripId: string, ownerId: string, template: ChecklistTemplateKey, departure: string, ts: string): { created: number; moved: number } {
  const rows = db.prepare(`SELECT * FROM trip_prep_tasks WHERE trip_id = ? AND template_key = ?`).all(tripId, template) as TaskRow[];
  const byItem = new Map(rows.map((r) => [r.item_key, r]));
  let created = 0;
  let moved = 0;
  TRIP_PREP_TEMPLATES[template].items.forEach((item, idx) => {
    const due = addDays(departure, item.offset_days);
    const existing = byItem.get(item.key);
    if (!existing) {
      db.prepare(
        `INSERT INTO trip_prep_tasks
           (id, trip_id, owner_id, template_key, item_key, title, detail, offset_days, due_date, status, sort_order, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?, ?)`,
      ).run(taskIdFor(tripId, template, item.key), tripId, ownerId, template, item.key, item.title, item.detail, item.offset_days, due, idx, ts, ts);
      created += 1;
      return;
    }
    // 已完成 / 已丢弃任务保持原样（不改标题、到期日、updated_at），也不重建
    if (existing.status !== 'pending') return;
    if (existing.title !== item.title || existing.detail !== item.detail || existing.offset_days !== item.offset_days || existing.due_date !== due || existing.sort_order !== idx) {
      db.prepare(`UPDATE trip_prep_tasks SET title = ?, detail = ?, offset_days = ?, due_date = ?, sort_order = ?, updated_at = ? WHERE id = ? AND status = 'pending'`).run(
        item.title,
        item.detail,
        item.offset_days,
        due,
        idx,
        ts,
        existing.id,
      );
      if (existing.due_date !== due) moved += 1;
    }
  });
  return { created, moved };
}

/** 把同行成员列表同步为 confirmed 行；removeOmitted=true 时软删未列出的成员（仅导入整单更新时）。 */
function syncParticipants(db: DB, tripId: string, desired: string[], actorId: string, ts: string, removeOmitted: boolean): boolean {
  const existingRows = db.prepare(`SELECT member_id, status, hidden, deleted_at FROM trip_participants WHERE trip_id = ?`).all(tripId) as Array<{
    member_id: string;
    status: string;
    hidden: number;
    deleted_at: string | null;
  }>;
  const byId = new Map(existingRows.map((r) => [r.member_id, r]));
  const want = new Set(desired);
  let changed = false;
  for (const memberId of desired) {
    const ex = byId.get(memberId);
    if (!ex) {
      db.prepare(
        `INSERT INTO trip_participants (trip_id, member_id, status, hidden, updated_by, created_at, updated_at)
         VALUES (?, ?, 'confirmed', 0, ?, ?, ?)`,
      ).run(tripId, memberId, actorId, ts, ts);
      changed = true;
    } else if (ex.deleted_at !== null || ex.status !== 'confirmed' || ex.hidden !== 0) {
      db.prepare(
        `UPDATE trip_participants SET status = 'confirmed', hidden = 0, deleted_at = NULL, updated_by = ?, updated_at = ? WHERE trip_id = ? AND member_id = ?`,
      ).run(actorId, ts, tripId, memberId);
      changed = true;
    }
  }
  if (removeOmitted) {
    for (const ex of existingRows) {
      if (want.has(ex.member_id) || ex.deleted_at !== null) continue;
      db.prepare(`UPDATE trip_participants SET deleted_at = ?, updated_at = ?, updated_by = ? WHERE trip_id = ? AND member_id = ?`).run(ts, ts, actorId, tripId, ex.member_id);
      changed = true;
    }
  }
  return changed;
}

/* ------------------------------------------------------------------ */
/* 视图                                                                */
/* ------------------------------------------------------------------ */

export type TaskView = {
  id: string;
  trip_id: string;
  title: string;
  detail: string | null;
  template_key: string;
  item_key: string;
  offset_days: number;
  due_date: string;
  status: 'pending' | 'completed' | 'dropped';
  completed: boolean;
  completed_at: string | null;
  completed_by: string | null;
  dropped_at: string | null;
  sort_order: number;
};

function taskView(t: TaskRow): TaskView {
  return {
    id: t.id,
    trip_id: t.trip_id,
    title: t.title,
    detail: t.detail,
    template_key: t.template_key,
    item_key: t.item_key,
    offset_days: t.offset_days,
    due_date: t.due_date,
    status: t.status,
    completed: t.status === 'completed',
    completed_at: t.completed_at,
    completed_by: t.completed_by,
    dropped_at: t.dropped_at,
    sort_order: t.sort_order,
  };
}

function loadSelectedShared(db: DB, tripId: string, ownerId: string) {
  const photos = db
    .prepare(
      `SELECT s.candidate_key, s.selected_at, f.id AS source_id, f.photo_url, f.caption, f.taken_at
       FROM trip_prep_selections s
       JOIN family_photos f ON f.id = s.source_id AND f.owner_id = s.owner_id AND f.deleted_at IS NULL
       WHERE s.trip_id = ? AND s.owner_id = ? AND s.kind = 'photo' AND s.status = 'selected'
       ORDER BY s.selected_at ASC, s.candidate_key ASC`,
    )
    .all(tripId, ownerId) as Array<{ candidate_key: string; selected_at: string | null; source_id: string; photo_url: string; caption: string | null; taken_at: string | null }>;
  const transactions = db
    .prepare(
      `SELECT s.candidate_key, s.selected_at, t.id AS transaction_id, t.amount, t.type, t.category, t.occurred_at, t.note, t.counterparty
       FROM trip_prep_selections s
       JOIN transactions t ON t.id = s.source_id AND t.owner_id = s.owner_id AND t.deleted_at IS NULL
       WHERE s.trip_id = ? AND s.owner_id = ? AND s.kind = 'transaction' AND s.status = 'selected'
       ORDER BY s.selected_at ASC, s.candidate_key ASC`,
    )
    .all(tripId, ownerId) as Array<{
    candidate_key: string;
    selected_at: string | null;
    transaction_id: string;
    amount: number;
    type: string;
    category: string | null;
    occurred_at: string;
    note: string | null;
    counterparty: string | null;
  }>;
  return {
    photos: photos.map((p) => ({
      candidate_id: p.candidate_key,
      source_id: p.source_id,
      photo_url: p.photo_url,
      caption: p.caption,
      taken_at: p.taken_at,
      selected_at: p.selected_at,
    })),
    transactions: transactions.map((t) => ({
      candidate_id: t.candidate_key,
      transaction_id: t.transaction_id,
      amount: t.amount,
      type: t.type,
      category: t.category,
      occurred_at: t.occurred_at,
      note: t.note,
      counterparty: t.counterparty,
      selected_at: t.selected_at,
    })),
  };
}

function countByStatus(db: DB, tripId: string): { total: number; pending: number; completed: number; dropped: number } {
  const rows = db.prepare(`SELECT status, COUNT(*) AS c FROM trip_prep_tasks WHERE trip_id = ? GROUP BY status`).all(tripId) as Array<{ status: string; c: number }>;
  const out = { total: 0, pending: 0, completed: 0, dropped: 0 };
  for (const r of rows) {
    const c = Number(r.c ?? 0);
    out.total += c;
    if (r.status === 'pending') out.pending = c;
    else if (r.status === 'completed') out.completed = c;
    else if (r.status === 'dropped') out.dropped = c;
  }
  return out;
}

function selectedCounts(db: DB, tripId: string, ownerId: string): { photos: number; transactions: number } {
  const rows = db
    .prepare(`SELECT kind, COUNT(*) AS c FROM trip_prep_selections WHERE trip_id = ? AND owner_id = ? AND status = 'selected' GROUP BY kind`)
    .all(tripId, ownerId) as Array<{ kind: string; c: number }>;
  let photos = 0;
  let transactions = 0;
  for (const r of rows) {
    if (r.kind === 'photo') photos = Number(r.c ?? 0);
    if (r.kind === 'transaction') transactions = Number(r.c ?? 0);
  }
  return { photos, transactions };
}

/* ------------------------------------------------------------------ */
/* 导入：预览 / 幂等创建更新                                           */
/* ------------------------------------------------------------------ */

function computeTaskPlan(db: DB, tripId: string, template: ChecklistTemplateKey, newDeparture: string, existingTasks: TaskRow[]) {
  return TRIP_PREP_TEMPLATES[template].items.map((item) => {
    const newDue = addDays(newDeparture, item.offset_days);
    const existing = existingTasks.find((t) => t.template_key === template && t.item_key === item.key);
    if (!existing) {
      return {
        id: taskIdFor(tripId, template, item.key),
        template_key: template,
        item_key: item.key,
        title: item.title,
        detail: item.detail,
        offset_days: item.offset_days,
        due_date: newDue,
        previous_due_date: null as string | null,
        status: 'pending' as const,
        action: 'create' as const,
      };
    }
    if (existing.status !== 'pending') {
      return {
        id: existing.id,
        template_key: existing.template_key,
        item_key: existing.item_key,
        title: existing.title,
        detail: existing.detail,
        offset_days: existing.offset_days,
        due_date: existing.due_date,
        previous_due_date: existing.due_date,
        status: existing.status,
        action: 'unchanged' as const,
      };
    }
    const action: 'move_due' | 'update' | 'unchanged' =
      existing.due_date !== newDue ? 'move_due' : existing.title !== item.title || existing.detail !== item.detail || existing.offset_days !== item.offset_days ? 'update' : 'unchanged';
    return {
      id: existing.id,
      template_key: template,
      item_key: item.key,
      title: item.title,
      detail: item.detail,
      offset_days: item.offset_days,
      due_date: newDue,
      previous_due_date: existing.due_date,
      status: 'pending' as const,
      action,
    };
  });
}

export function previewTripImport(db: DB, memberId: string, input: TripImportInput) {
  const n = normalizeImportInput(db, memberId, input);
  const state = getStateByOwnerKey(db, memberId, n.sourceKey);
  const existingTrip = state ? getTripRow(db, state.trip_id) : undefined;
  if (state && (!existingTrip || existingTrip.deleted_at)) throw new HttpError(409, 'trip_deleted', '该预置行程已删除，无法重新导入');
  const existing = existingTrip;

  let tripId = existing?.id ?? deterministicTripId(memberId, n.sourceKey);
  if (!existing && db.prepare(`SELECT 1 AS ok FROM trips WHERE id = ?`).get(tripId)) {
    tripId = `trip_${randomUUID()}`;
  }

  const template: ChecklistTemplateKey = n.template ?? (isTemplateKey(state?.template) ? state.template : 'general');
  const oldDeparture = existing?.start_date ?? null;
  const oldReturn = existing ? existing.end_date ?? existing.start_date : null;
  const newReturn = effectiveReturn(oldDeparture, oldReturn, n.departure, n.returnDate);

  const existingTasks = existing ? listTaskRows(db, existing.id) : [];
  const plannedTasks = computeTaskPlan(db, tripId, template, n.departure, existingTasks);

  let participants: string[];
  if (n.participants !== null) {
    participants = n.participants;
  } else if (existing) {
    const rows = db.prepare(`SELECT member_id FROM trip_participants WHERE trip_id = ? AND status = 'confirmed' AND hidden = 0 AND deleted_at IS NULL`).all(existing.id) as Array<{ member_id: string }>;
    participants = rows.map((r) => r.member_id);
  } else {
    participants = [];
  }

  const proposedTrip = {
    id: tripId,
    city_name: n.cityName,
    province: n.province === undefined ? existing?.province ?? null : n.province,
    country: n.country === undefined ? existing?.country ?? null : n.country,
    lat: n.lat === undefined ? existing?.lat ?? null : n.lat,
    lng: n.lng === undefined ? existing?.lng ?? null : n.lng,
    start_date: n.departure,
    end_date: newReturn,
    notes: n.notes === undefined ? existing?.notes ?? null : n.notes,
    visibility: resolveVisibility(n, existing),
    transport_mode: n.transport ?? (existing?.transport_mode ?? 'other'),
    companion_ids: participants,
    owner_id: memberId,
    existing: Boolean(existing),
  };

  const createdCount = plannedTasks.filter((t) => t.action === 'create').length;
  const moveCount = plannedTasks.filter((t) => t.action === 'move_due').length;

  return {
    existing: Boolean(existing),
    action: existing ? ('would_update' as const) : ('would_create' as const),
    source_key: n.sourceKey,
    ticket_no: n.ticketNo ?? state?.ticket_no ?? null,
    template,
    trip: proposedTrip,
    tasks: plannedTasks,
    changes: {
      departure_date: { from: oldDeparture, to: n.departure },
      return_date: { from: oldReturn, to: newReturn },
      tasks_created: createdCount,
      pending_due_moves: moveCount,
      pending_unchanged: plannedTasks.filter((t) => t.status === 'pending' && t.action === 'unchanged').length,
      completed_untouched: existingTasks.filter((t) => t.status === 'completed').length,
      dropped_untouched: existingTasks.filter((t) => t.status === 'dropped').length,
      template_changed: Boolean(state && state.template !== template),
    },
  };
}

export type TripImportResult = ReturnType<typeof getTripPrepDetail> & { ok: true; action: 'created' | 'updated' };

export function importTrip(db: DB, memberId: string, input: TripImportInput): TripImportResult {
  const n = normalizeImportInput(db, memberId, input);

  const outcome = db.transaction((): { tripId: string; action: 'created' | 'updated' } => {
    const ts = nowIso();
    const state = getStateByOwnerKey(db, memberId, n.sourceKey);

    if (state) {
      const before = getTripRow(db, state.trip_id);
      if (!before || before.deleted_at) throw new HttpError(409, 'trip_deleted', '该预置行程已删除，无法重新导入');
      const template: ChecklistTemplateKey = n.template ?? (isTemplateKey(state.template) ? state.template : 'general');
      const oldReturn = before.end_date ?? before.start_date;
      const newReturn = effectiveReturn(before.start_date, oldReturn, n.departure, n.returnDate);
      const province = n.province === undefined ? before.province : n.province;
      const country = n.country === undefined ? before.country : n.country;
      const lat = n.lat === undefined ? before.lat : n.lat;
      const lng = n.lng === undefined ? before.lng : n.lng;
      const notes = n.notes === undefined ? before.notes : n.notes;
      const visibility = resolveVisibility(n, before);
      const transport = n.transport ?? before.transport_mode;

      let companionIds = safeJsonArray(before.companion_ids_json);
      if (n.participants !== null) companionIds = n.participants;
      const rev = Number(before.rev ?? 1) + 1;

      db.prepare(
        `UPDATE trips SET city_name = ?, province = ?, country = ?, lat = ?, lng = ?, start_date = ?, end_date = ?, notes = ?,
           visibility = ?, rev = ?, companion_ids_json = ?, transport_mode = ?, updated_at = ? WHERE id = ?`,
      ).run(n.cityName, province, country, lat, lng, n.departure, newReturn, notes, visibility, rev, JSON.stringify(companionIds), transport, ts, before.id);

      let participantsChanged = false;
      if (n.participants !== null) participantsChanged = syncParticipants(db, before.id, n.participants, memberId, ts, true);

      upsertTasksForTemplate(db, before.id, state.owner_id, template, n.departure, ts);

      db.prepare(`UPDATE trip_prep_state SET template = ?, ticket_no = ?, updated_at = ? WHERE trip_id = ?`).run(template, n.ticketNo ?? state.ticket_no ?? null, ts, before.id);

      const after = getTripRow(db, before.id);
      applyTripPermissionChange(db, before, after);
      if (participantsChanged) bumpPermVersions(db, 'trips');
      return { tripId: before.id, action: 'updated' as const };
    }

    // 新建：幂等 trip id；极小概率撞到既有手工行程时退回随机 id
    let tripId = deterministicTripId(memberId, n.sourceKey);
    if (db.prepare(`SELECT 1 AS ok FROM trips WHERE id = ?`).get(tripId)) tripId = `trip_${randomUUID()}`;

    const template: ChecklistTemplateKey = n.template ?? 'general';
    const newReturn = effectiveReturn(null, null, n.departure, n.returnDate);
    const participants = n.participants ?? [];
    const visibility = resolveVisibility(n, undefined);

    db.prepare(
      `INSERT INTO trips (id, city_name, province, country, lat, lng, start_date, end_date, notes, owner_id, visibility, rev,
         companion_ids_json, visit_type, transport_mode, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, 'travel', ?, ?, ?)`,
    ).run(
      tripId,
      n.cityName,
      n.province ?? null,
      n.country ?? null,
      n.lat ?? null,
      n.lng ?? null,
      n.departure,
      newReturn,
      n.notes ?? null,
      memberId,
      visibility,
      JSON.stringify(participants),
      n.transport ?? 'train',
      ts,
      ts,
    );

    db.prepare(
      `INSERT INTO trip_prep_state (trip_id, owner_id, source_key, ticket_no, template, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
    ).run(tripId, memberId, n.sourceKey, n.ticketNo, template, ts, ts);

    if (participants.length > 0) syncParticipants(db, tripId, participants, memberId, ts, false);
    upsertTasksForTemplate(db, tripId, memberId, template, n.departure, ts);

    return { tripId, action: 'created' as const };
  })();

  const detail = getTripPrepDetail(db, memberId, outcome.tripId);
  return { ok: true, action: outcome.action, ...detail };
}

/* ------------------------------------------------------------------ */
/* 列表 / 详情                                                         */
/* ------------------------------------------------------------------ */

export function listTripPrep(db: DB, memberId: string) {
  const rows = db
    .prepare(
      `SELECT s.trip_id FROM trip_prep_state s
       JOIN trips t ON t.id = s.trip_id
       WHERE t.deleted_at IS NULL
         AND (s.owner_id = ? OR EXISTS (
           SELECT 1 FROM trip_participants p
           WHERE p.trip_id = s.trip_id AND p.member_id = ? AND p.status = 'confirmed' AND p.hidden = 0 AND p.deleted_at IS NULL
         ))
       ORDER BY COALESCE(t.start_date, s.created_at) DESC, s.trip_id ASC`,
    )
    .all(memberId, memberId) as Array<{ trip_id: string }>;

  const trips: Array<Record<string, unknown>> = [];
  for (const row of rows) {
    let access: PrepAccess;
    try {
      access = loadPrepAccess(db, memberId, row.trip_id);
    } catch {
      continue;
    }
    const { trip, state, role } = access;
    const tasks = countByStatus(db, trip.id);
    const selected = selectedCounts(db, trip.id, state.owner_id);
    const item: Record<string, unknown> = {
      trip_id: trip.id,
      role,
      city_name: trip.city_name,
      province: trip.province,
      country: trip.country,
      start_date: trip.start_date,
      end_date: trip.end_date ?? trip.start_date,
      visibility: trip.visibility === 'family' ? 'family' : 'self',
      transport_mode: trip.transport_mode,
      template: state.template,
      cancelled: Boolean(state.cancelled_at),
      cancelled_at: state.cancelled_at,
      updated_at: state.updated_at,
      counts: {
        tasks_total: tasks.total,
        pending: tasks.pending,
        completed: tasks.completed,
        dropped: tasks.dropped,
        selected_photos: selected.photos,
        selected_transactions: selected.transactions,
      },
    };
    if (role === 'owner') {
      item.source_key = state.source_key;
      item.ticket_no = state.ticket_no;
    }
    trips.push(item);
  }
  return { trips };
}

function ownerTripView(trip: TripRow) {
  return {
    id: trip.id,
    city_name: trip.city_name,
    province: trip.province,
    country: trip.country,
    lat: trip.lat,
    lng: trip.lng,
    start_date: trip.start_date,
    end_date: trip.end_date ?? trip.start_date,
    notes: trip.notes,
    visibility: trip.visibility === 'family' ? 'family' : 'self',
    rev: Number(trip.rev ?? 1),
    owner_id: trip.owner_id,
    transport_mode: trip.transport_mode,
    visit_type: trip.visit_type,
    created_at: trip.created_at,
    updated_at: trip.updated_at,
  };
}

function publicTripView(trip: TripRow) {
  // 不给同行成员/家庭预览暴露精确坐标、私密备注与创建者内部字段
  return {
    id: trip.id,
    city_name: trip.city_name,
    province: trip.province,
    country: trip.country,
    start_date: trip.start_date,
    end_date: trip.end_date ?? trip.start_date,
    visibility: trip.visibility === 'family' ? 'family' : 'self',
    transport_mode: trip.transport_mode,
    visit_type: trip.visit_type,
  };
}

export type TripPrepDetail = {
  trip_id: string;
  role: 'owner' | 'participant';
  trip: ReturnType<typeof ownerTripView> | ReturnType<typeof publicTripView>;
  participants: Array<{ member_id: string; name: string | null; role: 'owner' | 'participant' }>;
  checklist: TaskView[];
  prep: { source_key?: string; ticket_no?: string | null; template: string; cancelled_at: string | null };
  counts: { tasks_total: number; pending: number; completed: number; dropped: number; selected_photos: number; selected_transactions: number };
  selected: ReturnType<typeof loadSelectedShared>;
};

export function getTripPrepDetail(db: DB, memberId: string, tripId: string): TripPrepDetail {
  const access = loadPrepAccess(db, memberId, tripId);
  const { trip, state, role } = access;
  const allTasks = listTaskRows(db, trip.id);
  const visibleTasks = role === 'owner' ? allTasks : allTasks.filter((t) => t.status !== 'dropped');
  const counts = countByStatus(db, trip.id);
  const selected = loadSelectedShared(db, trip.id, state.owner_id);
  const participants = listParticipants(db, trip.id, state.owner_id);
  const prep: TripPrepDetail['prep'] =
    role === 'owner'
      ? { source_key: state.source_key, ticket_no: state.ticket_no, template: state.template, cancelled_at: state.cancelled_at }
      : { template: state.template, cancelled_at: state.cancelled_at };
  return {
    trip_id: trip.id,
    role,
    trip: role === 'owner' ? ownerTripView(trip) : publicTripView(trip),
    participants,
    checklist: visibleTasks.map(taskView),
    prep,
    counts: {
      tasks_total: role === 'owner' ? counts.total : counts.pending + counts.completed,
      pending: counts.pending,
      completed: counts.completed,
      dropped: role === 'owner' ? counts.dropped : 0,
      selected_photos: selected.photos.length,
      selected_transactions: selected.transactions.length,
    },
    selected,
  };
}

/* ------------------------------------------------------------------ */
/* 清单勾选                                                            */
/* ------------------------------------------------------------------ */

export function toggleChecklistTask(db: DB, memberId: string, tripId: string, taskId: string, completed?: boolean) {
  const access = loadPrepAccess(db, memberId, tripId);
  const task = db.prepare(`SELECT * FROM trip_prep_tasks WHERE id = ? AND trip_id = ?`).get(taskId, tripId) as TaskRow | undefined;
  if (!task) throw new HttpError(404, 'not_found', '准备事项不存在');
  if (task.status === 'dropped') throw new HttpError(409, 'task_dropped', '该准备事项已丢弃，不能恢复');
  const target = completed === undefined ? task.status !== 'completed' : completed;
  const ts = nowIso();
  if (target && task.status !== 'completed') {
    db.prepare(`UPDATE trip_prep_tasks SET status = 'completed', completed_at = ?, completed_by = ?, updated_at = ? WHERE id = ?`).run(ts, memberId, ts, task.id);
  } else if (!target && task.status === 'completed') {
    // 取消勾选：按当前出发日重新计算到期日（改期时已完成任务未被移动）
    const due = addDays(access.trip.start_date, task.offset_days);
    db.prepare(`UPDATE trip_prep_tasks SET status = 'pending', completed_at = NULL, completed_by = NULL, due_date = ?, updated_at = ? WHERE id = ?`).run(due, ts, task.id);
  }
  const updated = db.prepare(`SELECT * FROM trip_prep_tasks WHERE id = ?`).get(taskId) as TaskRow;
  return { ok: true, task: taskView(updated) };
}

/* ------------------------------------------------------------------ */
/* 改期                                                                */
/* ------------------------------------------------------------------ */

type RescheduleInput = {
  departure_date: string;
  return_date?: string | null | undefined;
  /**
   * F1/T13 兼容增量：可选期望行程版本（trips.rev）。
   * 旧调用方不传时行为与之前完全一致；传了就在事务内复查版本，避免覆盖别人刚做的修改。
   */
  expected_version?: number | null | undefined;
};

function computeReschedulePlan(db: DB, access: PrepAccess, input: RescheduleInput) {
  const dep = clean(input.departure_date);
  assertDateOnly(dep, 'departure_date');
  let requestedReturn: string | null = null;
  if (input.return_date !== undefined && input.return_date !== null) {
    const r = clean(input.return_date);
    if (r) {
      assertDateOnly(r, 'return_date');
      requestedReturn = r;
    }
  }
  const trip = access.trip;
  const oldDep = trip.start_date;
  const oldRet = trip.end_date ?? trip.start_date;
  const newRet = effectiveReturn(oldDep, oldRet, dep, requestedReturn);
  const allTasks = listTaskRows(db, trip.id);
  const pending = allTasks
    .filter((t) => t.status === 'pending')
    .map((t) => {
      const to = addDays(dep, t.offset_days);
      return { id: t.id, title: t.title, offset_days: t.offset_days, from_due_date: t.due_date, to_due_date: to, moves: to !== t.due_date };
    });
  const completed = allTasks.filter((t) => t.status === 'completed').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date }));
  const dropped = allTasks.filter((t) => t.status === 'dropped').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date }));
  return {
    trip_id: trip.id,
    from: { departure_date: oldDep, return_date: oldRet },
    to: { departure_date: dep, return_date: newRet },
    version: Number(trip.rev ?? 1),
    pending,
    completed_unchanged: completed,
    dropped_unchanged: dropped,
    counts: {
      pending_total: pending.length,
      pending_moving: pending.filter((p) => p.moves).length,
      pending_unchanged: pending.filter((p) => !p.moves).length,
      completed_untouched: completed.length,
      dropped_untouched: dropped.length,
    },
  };
}

export function previewReschedule(db: DB, memberId: string, tripId: string, input: RescheduleInput) {
  const access = loadPrepAccess(db, memberId, tripId);
  requireOwner(access);
  return computeReschedulePlan(db, access, input);
}

export function applyReschedule(db: DB, memberId: string, tripId: string, input: RescheduleInput) {
  const plan = db.transaction(() => {
    const access = loadPrepAccess(db, memberId, tripId);
    requireOwner(access);
    const p = computeReschedulePlan(db, access, input);
    const currentVersion = Number(access.trip.rev ?? 1);
    const expected = input.expected_version;
    if (expected !== undefined && expected !== null) {
      if (!Number.isInteger(expected) || expected < 1) {
        throw new HttpError(400, 'invalid_body', 'expected_version 必须为正整数');
      }
      if (expected !== currentVersion) {
        throw new HttpError(409, 'version_conflict', '行程已被更新，请重新预览后再确认改期', {
          current_version: currentVersion,
          latest: p,
        });
      }
    }
    const nothingToMove =
      p.counts.pending_moving === 0 &&
      p.from.departure_date === p.to.departure_date &&
      p.from.return_date === p.to.return_date;
    if (nothingToMove) {
      // 与上次成功提交完全一致（例如成功后响应丢失、用户点了重试）：不再写库、不再递增版本。
      return { already_applied: true, currentVersion, p };
    }
    const ts = nowIso();
    db.prepare(`UPDATE trips SET start_date = ?, end_date = ?, rev = ?, updated_at = ? WHERE id = ?`).run(p.to.departure_date, p.to.return_date, Number(access.trip.rev ?? 1) + 1, ts, tripId);
    for (const item of p.pending) {
      if (!item.moves) continue;
      // 只移动 pending；completed / dropped 绝不动
      db.prepare(`UPDATE trip_prep_tasks SET due_date = ?, updated_at = ? WHERE id = ? AND trip_id = ? AND status = 'pending'`).run(item.to_due_date, ts, item.id, tripId);
    }
    db.prepare(`UPDATE trip_prep_state SET updated_at = ? WHERE trip_id = ?`).run(ts, tripId);
    return { already_applied: false, currentVersion: currentVersion + 1, p };
  })();
  return {
    ok: true,
    applied: !plan.already_applied,
    already_applied: plan.already_applied,
    ...plan.p,
    version: plan.currentVersion,
  };
}

/* ------------------------------------------------------------------ */
/* 取消 / 退票                                                         */
/* ------------------------------------------------------------------ */

export function previewCancel(db: DB, memberId: string, tripId: string) {
  const access = loadPrepAccess(db, memberId, tripId);
  requireOwner(access);
  const all = listTaskRows(db, tripId);
  const pending = all.filter((t) => t.status === 'pending').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date, offset_days: t.offset_days }));
  const completed = all.filter((t) => t.status === 'completed').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date, completed_at: t.completed_at }));
  const dropped = all.filter((t) => t.status === 'dropped').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date, dropped_at: t.dropped_at }));
  return {
    trip_id: tripId,
    already_cancelled: Boolean(access.state.cancelled_at),
    cancelled_at: access.state.cancelled_at,
    pending,
    completed,
    already_dropped: dropped,
    droppable_task_ids: pending.map((t) => t.id),
    always_retained_ids: completed.map((t) => t.id),
    requires_keep_list: true,
    message: '退票/取消只丢弃未完成且未在 keep_task_ids 中保留的事项；已完成事项始终保留，不会被删除。',
  };
}

export function applyCancel(db: DB, memberId: string, tripId: string, keepTaskIds: string[]) {
  if (!Array.isArray(keepTaskIds)) throw new HttpError(400, 'invalid_keep_list', '必须显式提供 keep_task_ids（可为空数组）');
  const cleaned = Array.from(new Set(keepTaskIds.map((s) => clean(s)).filter((s) => s.length > 0)));
  const keep = new Set(cleaned);

  const outcome = db.transaction(() => {
    const access = loadPrepAccess(db, memberId, tripId);
    requireOwner(access);
    const all = listTaskRows(db, tripId);
    const known = new Set(all.map((t) => t.id));
    const unknown = cleaned.filter((id) => !known.has(id));
    if (unknown.length > 0) {
      throw new HttpError(400, 'invalid_keep_ids', `keep_task_ids 含不属于该行程的事项：${unknown.slice(0, 5).join(', ')}`, { unknown_ids: unknown });
    }
    const ts = nowIso();
    const toDrop = all.filter((t) => t.status === 'pending' && !keep.has(t.id));
    for (const t of toDrop) {
      db.prepare(`UPDATE trip_prep_tasks SET status = 'dropped', dropped_at = ?, updated_at = ? WHERE id = ? AND trip_id = ? AND status = 'pending'`).run(ts, ts, t.id, tripId);
    }
    // 已完成 / 已丢弃任务永不在这里被改写
    db.prepare(`UPDATE trip_prep_state SET cancelled_at = COALESCE(cancelled_at, ?), updated_at = ? WHERE trip_id = ?`).run(ts, ts, tripId);
    const after = listTaskRows(db, tripId);
    const state = getStateByTrip(db, tripId);
    return {
      trip_id: tripId,
      cancelled_at: state?.cancelled_at ?? ts,
      newly_dropped_ids: toDrop.map((t) => t.id),
      dropped_task_ids: after.filter((t) => t.status === 'dropped').map((t) => t.id),
      kept_pending_ids: after.filter((t) => t.status === 'pending').map((t) => t.id),
      retained_completed_ids: after.filter((t) => t.status === 'completed').map((t) => t.id),
      retained_completed: after.filter((t) => t.status === 'completed').map((t) => ({ id: t.id, title: t.title, due_date: t.due_date, completed_at: t.completed_at })),
    };
  })();
  return { ok: true, ...outcome };
}

/* ------------------------------------------------------------------ */
/* 旅后候选（仅 owner 私有读取）                                       */
/* ------------------------------------------------------------------ */

function matchKeywords(text: string | null | undefined, keywords: string[]): string | null {
  const hay = clean(text).toLowerCase();
  if (!hay) return null;
  for (const k of keywords) {
    if (k && hay.includes(k)) return k;
  }
  return null;
}

function buildPostTripCandidates(db: DB, trip: TripRow, ownerId: string) {
  const start = trip.start_date;
  const end = trip.end_date ?? trip.start_date;
  const keywords = [trip.city_name, trip.province, trip.country]
    .map((k) => clean(k).toLowerCase())
    .filter((k) => k.length >= 2);
  const inWindow = (raw: unknown): boolean => {
    const d = datePart(raw);
    return Boolean(d && d >= start && d <= end);
  };

  const selectionRows = db.prepare(`SELECT * FROM trip_prep_selections WHERE trip_id = ?`).all(trip.id) as SelectionRow[];
  const selectionByKey = new Map(selectionRows.map((s) => [s.candidate_key, s]));

  const photos: PhotoCandidate[] = [];
  if (keywords.length > 0) {
    const photoRows = db
      .prepare(
        `SELECT id, owner_id, caption, photo_url, taken_at, created_at
         FROM family_photos WHERE owner_id = ? AND deleted_at IS NULL
         ORDER BY COALESCE(taken_at, created_at) ASC, id ASC`,
      )
      .all(ownerId) as PhotoRow[];
    const alreadyInTrip = new Set(
      (db.prepare(`SELECT image_url FROM trip_memories WHERE trip_id = ? AND deleted_at IS NULL AND image_url IS NOT NULL`).all(trip.id) as Array<{ image_url: string }>)
        .map((r) => clean(r.image_url))
        .filter((u) => u.length > 0),
    );
    const seenUrls = new Set<string>();
    for (const p of photoRows) {
      const url = clean(p.photo_url);
      if (!url) continue;
      const takenDate = datePart(p.taken_at);
      const basis: 'taken_at' | 'created_at' = takenDate ? 'taken_at' : 'created_at';
      if (!inWindow(basis === 'taken_at' ? p.taken_at : p.created_at)) continue;
      const matched = matchKeywords(p.caption, keywords);
      if (!matched) continue; // 没有可信地点证据：不推荐
      if (seenUrls.has(url)) continue; // 同一 URL 重复导入只保留一个候选
      seenUrls.add(url);
      if (alreadyInTrip.has(url)) continue; // 已在行程回忆里的照片不再重复推荐
      const candidateId = `photo:${sha256Hex(`photo\n${ownerId}\n${url}`).slice(0, 24)}`;
      photos.push({
        candidate_id: candidateId,
        kind: 'photo',
        source_id: p.id,
        photo_url: url,
        caption: p.caption,
        taken_at: p.taken_at,
        time_basis: basis,
        matched_location: matched,
        selection: selectionByKey.get(candidateId) ?? null,
      });
    }
  }

  const transactions: TxnCandidate[] = [];
  {
    const txnRows = db
      .prepare(
        `SELECT id, owner_id, amount, type, category, trip_id, note, counterparty, kind, confirm_status, occurred_at
         FROM transactions
         WHERE owner_id = ? AND deleted_at IS NULL AND type = 'expense'
           AND kind IN ('payment','auto_debit') AND confirm_status = 'confirmed'
         ORDER BY occurred_at ASC, id ASC`,
      )
      .all(ownerId) as TxnRow[];
    for (const t of txnRows) {
      if (!inWindow(t.occurred_at)) continue;
      if (t.trip_id && t.trip_id !== trip.id) continue; // 已属于其它行程的消费不抢
      let matched: 'trip_link' | 'text' | null = t.trip_id === trip.id ? 'trip_link' : null;
      let matchedKeyword: string | null = null;
      if (!matched) {
        const kw = matchKeywords([t.note, t.counterparty, t.category].map(clean).filter(Boolean).join(' '), keywords);
        if (kw) {
          matched = 'text';
          matchedKeyword = kw;
        }
      }
      if (!matched) continue; // 没有地点证据的账目不推荐
      const candidateId = `txn:${t.id}`;
      transactions.push({
        candidate_id: candidateId,
        kind: 'transaction',
        source_id: t.id,
        transaction_id: t.id,
        amount: Number(t.amount),
        type: t.type,
        category: t.category,
        occurred_at: t.occurred_at,
        note: t.note,
        counterparty: t.counterparty,
        matched_location: matched,
        matched_keyword: matchedKeyword,
        linked_to_trip: t.trip_id === trip.id,
        selection: selectionByKey.get(candidateId) ?? null,
      });
    }
  }

  return { photos, transactions, keywords };
}

function activeSelectionIds(db: DB, tripId: string): string[] {
  return (db.prepare(`SELECT candidate_key FROM trip_prep_selections WHERE trip_id = ? AND status = 'selected' ORDER BY candidate_key`).all(tripId) as Array<{ candidate_key: string }>).map((r) => r.candidate_key);
}

function photoCandidateView(c: PhotoCandidate) {
  return {
    candidate_id: c.candidate_id,
    kind: 'photo' as const,
    source_id: c.source_id,
    photo_url: c.photo_url,
    caption: c.caption,
    taken_at: c.taken_at,
    time_basis: c.time_basis,
    matched_location: c.matched_location,
    selected: c.selection?.status === 'selected',
  };
}

function txnCandidateView(c: TxnCandidate) {
  return {
    candidate_id: c.candidate_id,
    kind: 'transaction' as const,
    source_id: c.source_id,
    transaction_id: c.transaction_id,
    amount: c.amount,
    type: c.type,
    category: c.category,
    occurred_at: c.occurred_at,
    note: c.note,
    counterparty: c.counterparty,
    matched_location: c.matched_location,
    matched_keyword: c.matched_keyword,
    linked_to_trip: c.linked_to_trip,
    selected: c.selection?.status === 'selected',
  };
}

export function getPostTripCandidates(db: DB, memberId: string, tripId: string, now = new Date()) {
  const access = loadPrepAccess(db, memberId, tripId);
  requireOwner(access);
  const { trip, state } = access;
  const start = trip.start_date;
  const end = trip.end_date ?? trip.start_date;
  const today = todayInShanghai(now);
  const available = today > end; // 严格在返程日之后才推荐
  const all = buildPostTripCandidates(db, trip, state.owner_id);
  // 被取消分享的候选不进入“重新生成”的推荐列表；显式 select 仍可重新选入
  const visiblePhotos = all.photos.filter((p) => p.selection?.status !== 'removed');
  const visibleTxns = all.transactions.filter((t) => t.selection?.status !== 'removed');
  const selected = loadSelectedShared(db, tripId, state.owner_id);
  return {
    trip_id: tripId,
    available,
    reason: available ? null : 'trip_not_returned',
    today,
    window: { start_date: start, end_date: end },
    photos: available ? visiblePhotos.map(photoCandidateView) : [],
    transactions: available ? visibleTxns.map(txnCandidateView) : [],
    selected,
    counts: {
      photo_candidates: available ? visiblePhotos.length : 0,
      transaction_candidates: available ? visibleTxns.length : 0,
      selected_photos: selected.photos.length,
      selected_transactions: selected.transactions.length,
    },
  };
}

export function selectPostTripCandidates(db: DB, memberId: string, tripId: string, candidateIds: string[]) {
  const ids = Array.from(new Set((candidateIds ?? []).map((s) => clean(s)).filter((s) => s.length > 0)));
  if (ids.length === 0) throw new HttpError(400, 'invalid_candidate', 'candidate_ids 不能为空');

  const outcome = db.transaction(() => {
    const access = loadPrepAccess(db, memberId, tripId);
    requireOwner(access);
    const { trip, state } = access;
    const all = buildPostTripCandidates(db, trip, state.owner_id);
    const map = new Map<string, PhotoCandidate | TxnCandidate>();
    for (const p of all.photos) map.set(p.candidate_id, p);
    for (const t of all.transactions) map.set(t.candidate_id, t);
    const invalid = ids.filter((id) => !map.has(id));
    if (invalid.length > 0) {
      throw new HttpError(400, 'invalid_candidate', `候选不属于当前行程或缺少可信地点证据：${invalid.slice(0, 5).join(', ')}`, { invalid_ids: invalid });
    }
    const ts = nowIso();
    let changed = 0;

    for (const id of ids) {
      const c = map.get(id);
      if (!c) continue;
      const existing = db.prepare(`SELECT * FROM trip_prep_selections WHERE trip_id = ? AND kind = ? AND candidate_key = ?`).get(tripId, c.kind, id) as SelectionRow | undefined;

      if (c.kind === 'photo') {
        const snapshot = JSON.stringify({ photo_url: c.photo_url, caption: c.caption, taken_at: c.taken_at });
        if (!existing) {
          db.prepare(
            `INSERT INTO trip_prep_selections (id, trip_id, owner_id, kind, candidate_key, source_id, status, prior_trip_id, snapshot_json, selected_at, removed_at, created_at, updated_at)
             VALUES (?, ?, ?, 'photo', ?, ?, 'selected', NULL, ?, ?, NULL, ?, ?)`,
          ).run(`tps_${randomUUID()}`, tripId, memberId, id, c.source_id, snapshot, ts, ts, ts);
          changed += 1;
        } else if (existing.status !== 'selected') {
          db.prepare(
            `UPDATE trip_prep_selections SET status = 'selected', owner_id = ?, source_id = ?, snapshot_json = ?, selected_at = ?, removed_at = NULL, updated_at = ? WHERE id = ?`,
          ).run(memberId, c.source_id, snapshot, ts, ts, existing.id);
          changed += 1;
        } else if (existing.source_id !== c.source_id) {
          db.prepare(`UPDATE trip_prep_selections SET source_id = ?, snapshot_json = ?, updated_at = ? WHERE id = ?`).run(c.source_id, snapshot, ts, existing.id);
        }
        continue;
      }

      // 账目：只允许操作本人且未被其它行程占用的交易；仅选中时改 trip_id
      const tx = db.prepare(`SELECT id, owner_id, trip_id FROM transactions WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`).get(c.source_id, memberId) as
        | { id: string; owner_id: string; trip_id: string | null }
        | undefined;
      if (!tx) throw new HttpError(400, 'invalid_candidate', `账目不属当前成员：${c.source_id}`);
      if (tx.trip_id && tx.trip_id !== tripId) {
        throw new HttpError(409, 'transaction_linked_elsewhere', '该消费已关联其它行程，未做修改', { transaction_id: tx.id });
      }
      const snapshot = JSON.stringify({ amount: c.amount, category: c.category, occurred_at: c.occurred_at, note: c.note, counterparty: c.counterparty });

      if (!existing) {
        const prior = tx.trip_id === tripId ? tripId : tx.trip_id ?? null;
        db.prepare(
          `INSERT INTO trip_prep_selections (id, trip_id, owner_id, kind, candidate_key, source_id, status, prior_trip_id, snapshot_json, selected_at, removed_at, created_at, updated_at)
           VALUES (?, ?, ?, 'transaction', ?, ?, 'selected', ?, ?, ?, NULL, ?, ?)`,
        ).run(`tps_${randomUUID()}`, tripId, memberId, id, c.source_id, prior, snapshot, ts, ts, ts);
        changed += 1;
      } else if (existing.status !== 'selected') {
        const prior = tx.trip_id === tripId ? existing.prior_trip_id ?? tripId : tx.trip_id ?? null;
        db.prepare(
          `UPDATE trip_prep_selections SET status = 'selected', owner_id = ?, prior_trip_id = ?, source_id = ?, snapshot_json = ?, selected_at = ?, removed_at = NULL, updated_at = ? WHERE id = ?`,
        ).run(memberId, prior, c.source_id, snapshot, ts, ts, existing.id);
        changed += 1;
      }

      if (tx.trip_id !== tripId) {
        db.prepare(`UPDATE transactions SET trip_id = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(tripId, ts, tx.id, memberId);
        changed += 1;
      }
    }

    const selected = loadSelectedShared(db, tripId, state.owner_id);
    return { selected_ids: activeSelectionIds(db, tripId), selected, changed };
  })();

  return { ok: true, trip_id: tripId, ...outcome };
}

export function unselectPostTripCandidates(db: DB, memberId: string, tripId: string, candidateIds: string[]) {
  const ids = Array.from(new Set((candidateIds ?? []).map((s) => clean(s)).filter((s) => s.length > 0)));
  if (ids.length === 0) throw new HttpError(400, 'invalid_candidate', 'candidate_ids 不能为空');

  const outcome = db.transaction(() => {
    const access = loadPrepAccess(db, memberId, tripId);
    requireOwner(access);
    const ts = nowIso();
    const removed: string[] = [];
    let changed = 0;
    for (const id of ids) {
      const row = db.prepare(`SELECT * FROM trip_prep_selections WHERE trip_id = ? AND candidate_key = ? AND status = 'selected'`).get(tripId, id) as SelectionRow | undefined;
      if (!row) continue;
      if (row.kind === 'transaction') {
        const tx = db.prepare(`SELECT id, trip_id FROM transactions WHERE id = ? AND owner_id = ?`).get(row.source_id, row.owner_id) as { id: string; trip_id: string | null } | undefined;
        // 只有本模块选中时改过 trip_id 的情况才恢复；若原本就属于本行程（prior_trip_id === tripId）则保持
        if (tx && tx.trip_id === tripId && row.prior_trip_id !== tripId) {
          db.prepare(`UPDATE transactions SET trip_id = ?, updated_at = ? WHERE id = ? AND owner_id = ?`).run(row.prior_trip_id ?? null, ts, tx.id, row.owner_id);
        }
      }
      db.prepare(`UPDATE trip_prep_selections SET status = 'removed', removed_at = ?, updated_at = ? WHERE id = ?`).run(ts, ts, row.id);
      removed.push(id);
      changed += 1;
    }
    const selected = loadSelectedShared(db, tripId, access.state.owner_id);
    return { removed_ids: removed, selected_ids: activeSelectionIds(db, tripId), selected, changed };
  })();

  return { ok: true, trip_id: tripId, ...outcome };
}

/* ------------------------------------------------------------------ */
/* 家庭预览 / 导出（仅摘要，不含私人原始数据）                          */
/* ------------------------------------------------------------------ */

export function getFamilyTripPreview(db: DB, memberId: string, tripId: string) {
  const access = loadPrepAccess(db, memberId, tripId);
  const { trip, state } = access;
  const tasks = listTaskRows(db, tripId).filter((t) => t.status !== 'dropped');
  const shared = loadSelectedShared(db, tripId, state.owner_id);
  const participants = listParticipants(db, tripId, state.owner_id).map((p) => ({ member_id: p.member_id, name: p.name }));
  return {
    trip_id: trip.id,
    trip: publicTripView(trip),
    participants,
    checklist: tasks.map((t) => ({
      id: t.id,
      title: t.title,
      due_date: t.due_date,
      status: t.status,
      completed: t.status === 'completed',
      completed_at: t.completed_at,
    })),
    shared: {
      photos: shared.photos.map((p) => ({
        candidate_id: p.candidate_id,
        photo_url: p.photo_url,
        caption: p.caption,
        taken_at: p.taken_at,
      })),
      transactions: shared.transactions.map((t) => ({
        candidate_id: t.candidate_id,
        amount: t.amount,
        type: t.type,
        category: t.category,
        occurred_at: t.occurred_at,
        note: t.note,
        counterparty: t.counterparty,
      })),
    },
    privacy: {
      selected_only: true,
      private_records_excluded: true,
      precise_location_excluded: true,
      ledger_accounts_excluded: true,
    },
  };
}

export type FamilyTripPreview = ReturnType<typeof getFamilyTripPreview>;

function mdText(value: unknown): string {
  return clean(value).replace(/\|/g, '\\|').replace(/\r?\n/g, ' ').replace(/\s+/g, ' ');
}

/** 家庭预览 Markdown：只渲染已共享摘要（不含未选照片、未选金额、坐标）。 */
export function buildTripPrepMarkdown(preview: FamilyTripPreview): string {
  const t = preview.trip;
  const place = [t.city_name, t.province, t.country].filter((x) => clean(x)).map((x) => mdText(x)).join(' · ');
  const lines: string[] = [];
  lines.push(`# 行程回顾：${place || '行程'}`);
  lines.push('');
  lines.push(`日期：${mdText(t.start_date)} 至 ${mdText(t.end_date)}`);
  lines.push('');
  lines.push('> 仅包含已选择分享的内容；私人照片、账本与精确位置不会出现在此摘要中。');
  lines.push('');
  lines.push('## 行前清单');
  if (preview.checklist.length === 0) {
    lines.push('- （暂无事项）');
  } else {
    for (const item of preview.checklist) {
      lines.push(`- [${item.completed ? 'x' : ' '}] ${mdText(item.title)}（${mdText(item.due_date)}）`);
    }
  }
  lines.push('');
  lines.push('## 已选择分享的照片');
  if (preview.shared.photos.length === 0) {
    lines.push('- （未选择分享照片）');
  } else {
    for (const p of preview.shared.photos) {
      const extra = [p.caption ? mdText(p.caption) : '', p.taken_at ? mdText(p.taken_at) : ''].filter(Boolean).join(' · ');
      lines.push(`- ${p.photo_url}${extra ? `（${extra}）` : ''}`);
    }
  }
  lines.push('');
  lines.push('## 已选择分享的消费');
  if (preview.shared.transactions.length === 0) {
    lines.push('- （未选择分享消费）');
  } else {
    for (const txn of preview.shared.transactions) {
      const note = [txn.category ? mdText(txn.category) : '', txn.note ? mdText(txn.note) : ''].filter(Boolean).join(' · ');
      lines.push(`- ${mdText(txn.occurred_at).slice(0, 10)} · ${note || '消费'} · ¥${Number(txn.amount).toFixed(2)}`);
    }
  }
  lines.push('');
  return lines.join('\n');
}
