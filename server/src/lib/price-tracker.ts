/**
 * 心愿单价格追踪（v1.6 / G 板块）：纯逻辑 + SQLite 存储。
 *
 * - 规范化 `wishlist_items.price_history_json` → `[{ at, price, source, note? }]`；
 *   读取时兼容旧格式（[{price,at}] / 数字数组 / 单对象 / JSON 字符串），写入时一律新格式。
 * - 记录价格：正数校验、来源枚举 manual/screenshot/scan/import、按时间升序保存；
 *   同步更新 current_price / price_source / last_checked_at / change_seq，便于客户端增量同步。
 * - 历史最低、当前价、目标价状态统一由 computePriceStats 计算。
 * - 目标价提醒：价格 <= target_price 时写入 price_alerts（私有，不走向家庭成员共享的 webhook），
 *   dedup_key = `wishlist-target:<itemId>:<targetPrice>`（同一商品同一目标价只提醒一次，不重复轰炸；
 *   修改目标价后才允许再次提醒）。已读状态由客户端标记。
 * - 按 barcode 查询当前成员自己的本地历史（价格数据是私有的，不跨成员泄露）。
 */
import { randomUUID } from 'node:crypto';
import type Database from 'better-sqlite3';
import { extractHtmlMeta } from './text-extract.js';

export const PRICE_SOURCES = ['manual', 'screenshot', 'scan', 'import'] as const;
export type PriceSource = (typeof PRICE_SOURCES)[number];

export const PRICE_SOURCE_LABELS: Record<PriceSource, string> = {
  manual: '手动记录',
  screenshot: '截图识价',
  scan: '扫码',
  import: '导入',
};

export type PricePoint = {
  /** ISO 时间；旧数据无法解析时保留原始字符串，缺失为空串 */
  at: string;
  price: number;
  source: PriceSource;
  note?: string;
};

export type PriceStats = {
  current: number | null;
  current_at: string | null;
  lowest: number | null;
  lowest_at: string | null;
  count: number;
  target_price: number | null;
  at_target: boolean;
  gap_to_target: number | null;
  latest_source: PriceSource | null;
  history: PricePoint[];
};

export type PriceItemSummary = {
  id: string;
  title: string;
  url: string | null;
  platform: string | null;
  /** v1.8.1：商品原链接（粘贴分享文案/链接解析得到） */
  product_url: string | null;
  /** v1.8.1：商品封面图（可选） */
  image_url: string | null;
  barcode: string | null;
  status: string;
  current_price: number | null;
  target_price: number | null;
  price_source: PriceSource | null;
  last_checked_at: string | null;
  updated_at: string | null;
  stats: PriceStats;
};

/** 带 HTTP 语义的业务错误，路由层原样转成状态码/错误码。 */
export class PriceError extends Error {
  readonly statusCode: number;
  readonly code: string;
  constructor(statusCode: number, code: string, message: string) {
    super(message);
    this.name = 'PriceError';
    this.statusCode = statusCode;
    this.code = code;
  }
}

// ---------------------------------------------------------------------------
// 规范化 / 解析（纯函数）
// ---------------------------------------------------------------------------

export function isPriceSource(v: unknown): v is PriceSource {
  return typeof v === 'string' && (PRICE_SOURCES as readonly string[]).includes(v);
}

/** 规范来源：未知/空一律回落为 manual（旧数据没有来源字段）。 */
export function normalizePriceSource(v: unknown): PriceSource {
  if (typeof v !== 'string') return 'manual';
  const s = v.trim().toLowerCase();
  if (isPriceSource(s)) return s;
  // 兼容常见别名
  if (s === 'image' || s === 'ocr' || s === 'screenshot_ocr' || s === 'photo') return 'screenshot';
  if (s === 'barcode' || s === 'qr') return 'scan';
  if (s === 'csv' || s === 'excel' || s === 'backfill') return 'import';
  return 'manual';
}

/** 金额 → 保留两位小数（四舍五入到分）；非有限数返回 null。 */
export function roundPrice(n: number): number | null {
  if (typeof n !== 'number' || !Number.isFinite(n)) return null;
  return Math.round((n + Number.EPSILON) * 100) / 100;
}

/**
 * 解析正数价格：接受数字或带 ¥/￥/元/, 的字符串。
 * 非法（空、NaN、<=0、非有限、>1e9）返回 null。
 */
export function parsePositivePrice(v: unknown): number | null {
  let n: number;
  if (typeof v === 'number') {
    n = v;
  } else if (typeof v === 'string') {
    const cleaned = v.replace(/[¥￥,，\s]/g, '').replace(/元(?:\/.*)?$/, '').replace(/^rmb/i, '');
    if (cleaned === '' || !/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(cleaned)) return null;
    n = Number(cleaned);
  } else {
    return null;
  }
  if (!Number.isFinite(n) || n <= 0 || n > 1_000_000_000) return null;
  const r = roundPrice(n);
  return r !== null && r > 0 ? r : null;
}

/** 解析目标价（允许 null/空串 → null；非法时返回 undefined 表示校验失败）。 */
export function parseOptionalTargetPrice(v: unknown): number | null | undefined {
  if (v === null || v === undefined || v === '') return null;
  const p = parsePositivePrice(v);
  return p === null ? undefined : p;
}

const MAX_TIME_MS = 8_640_000_000_000_000; // ±Date 上限

/** 把各种时间写法规范成 ISO；不可解析时返回原始字符串（可能为空串）。 */
export function normalizePriceAt(v: unknown): string {
  if (v === null || v === undefined) return '';
  if (typeof v === 'number' && Number.isFinite(v)) {
    const ms = Math.abs(v) >= 1e11 ? v : v * 1000;
    const d = new Date(ms);
    return Number.isNaN(d.getTime()) || Math.abs(ms) > MAX_TIME_MS ? '' : d.toISOString();
  }
  if (typeof v !== 'string') return '';
  const s = v.trim();
  if (s === '') return '';
  if (/^\d{10}$/.test(s)) return normalizePriceAt(Number(s));
  if (/^\d{13}$/.test(s)) return normalizePriceAt(Number(s));
  // 兼容 "2026-12-20 18:00[:00]"（按本地时间解析）
  const m = /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}(?::\d{2})?)$/.exec(s);
  const candidate = m ? `${m[1]}T${m[2]}` : s;
  const ms = Date.parse(candidate);
  if (Number.isNaN(ms) || Math.abs(ms) > MAX_TIME_MS) return s;
  return new Date(ms).toISOString();
}

function timeValue(at: string): number {
  if (!at) return -Infinity;
  const ms = Date.parse(at);
  return Number.isNaN(ms) ? -Infinity : ms;
}

/** 稳定升序排序：时间新的在后；时间相同/缺失保持原顺序。 */
export function sortPricePoints(points: PricePoint[]): PricePoint[] {
  return points
    .map((p, i) => ({ p, i, t: timeValue(p.at) }))
    .sort((a, b) => (a.t === b.t ? a.i - b.i : a.t - b.t))
    .map((x) => x.p);
}

function unwrapHistory(raw: unknown): unknown[] {
  if (raw === null || raw === undefined) return [];
  let value = raw;
  if (typeof value === 'string') {
    const s = value.trim();
    if (s === '') return [];
    try {
      value = JSON.parse(s);
    } catch {
      // 兼容 "12.5, 9.9" 或 "12.5@2026-01-01" 这类极旧的手写文本
      return s
        .split(/[;；\n]+/)
        .map((part) => part.trim())
        .filter(Boolean)
        .map((part) => {
          const [priceRaw, atRaw] = part.split('@');
          return { price: priceRaw, at: atRaw };
        });
    }
  }
  if (Array.isArray(value)) return value;
  if (value && typeof value === 'object') {
    const obj = value as Record<string, unknown>;
    for (const key of ['history', 'price_history', 'price_history_json', 'items', 'records', 'prices']) {
      if (obj[key] !== undefined && obj[key] !== null) return unwrapHistory(obj[key]);
    }
    // 单条记录对象
    if ('price' in obj || 'amount' in obj || 'p' in obj) return [obj];
  }
  return [];
}

/**
 * 读取价史：兼容旧格式并规范化成 `[{at, price, source, note?}]`（按时间升序）。
 * 永不 throw：坏数据返回已能识别的部分。
 */
export function parsePriceHistory(raw: unknown): PricePoint[] {
  const entries = unwrapHistory(raw);
  const out: PricePoint[] = [];
  for (const entry of entries) {
    if (entry === null || entry === undefined) continue;
    let priceRaw: unknown;
    let atRaw: unknown;
    let sourceRaw: unknown;
    let noteRaw: unknown;
    if (typeof entry === 'number' || typeof entry === 'string') {
      priceRaw = entry;
    } else if (typeof entry === 'object') {
      const e = entry as Record<string, unknown>;
      priceRaw = e.price ?? e.current_price ?? e.amount ?? e.p ?? e.value;
      atRaw = e.at ?? e.date ?? e.time ?? e.recorded_at ?? e.updated_at ?? e.ts;
      sourceRaw = e.source;
      noteRaw = e.note ?? e.memo;
    } else {
      continue;
    }
    const price = parsePositivePrice(priceRaw);
    if (price === null) continue;
    const point: PricePoint = {
      at: normalizePriceAt(atRaw),
      price,
      source: normalizePriceSource(sourceRaw),
    };
    if (typeof noteRaw === 'string' && noteRaw.trim() !== '') {
      point.note = noteRaw.trim().slice(0, 200);
    }
    out.push(point);
  }
  return sortPricePoints(out);
}

/** 迁移 helper：把任意旧格式转成规范 JSON 字符串（空数据返回 null）。 */
export function migratePriceHistoryJson(raw: unknown): string | null {
  const points = parsePriceHistory(raw);
  return points.length > 0 ? JSON.stringify(points) : null;
}

export function serializePriceHistory(points: PricePoint[]): string | null {
  return points.length > 0 ? JSON.stringify(points) : null;
}

/**
 * 落库迁移：把旧格式价史改写成规范新格式（幂等）。
 * 仅改写确实发生变化的行；顺带用最新一条的来源回填空的 price_source。
 */
export function migrateWishlistHistories(
  db: Database.Database,
  ownerId?: string,
  now: Date = new Date(),
): { checked: number; updated: number } {
  const hasSource = priceColumnExists(db, 'wishlist_items', 'price_source');
  let rows: Array<{ id: string; owner_id: string; price_history_json: string | null; price_source: string | null }> = [];
  try {
    rows = db
      .prepare(
        `SELECT id, owner_id, price_history_json${hasSource ? ', price_source' : ', NULL AS price_source'}
         FROM wishlist_items
         WHERE deleted_at IS NULL AND price_history_json IS NOT NULL AND price_history_json <> ''
         ${ownerId ? 'AND owner_id = ?' : ''}`,
      )
      .all(...(ownerId ? [ownerId] : [])) as typeof rows;
  } catch {
    return { checked: 0, updated: 0 };
  }
  let updated = 0;
  const ts = now.toISOString();
  const run = db.transaction(() => {
    for (const row of rows) {
      const points = parsePriceHistory(row.price_history_json);
      const normalized = serializePriceHistory(points);
      const latestPoint = points.length > 0 ? points[points.length - 1] : undefined;
      const latestSource = latestPoint ? latestPoint.source : null;
      const historyChanged = normalized !== row.price_history_json;
      const sourceChanged = hasSource && (!row.price_source || !isPriceSource(row.price_source)) && latestSource !== null;
      if (!historyChanged && !sourceChanged) continue;
      db.prepare(
        `UPDATE wishlist_items SET ${historyChanged ? 'price_history_json = ?,' : ''}${
          sourceChanged ? 'price_source = ?,' : ''
        } updated_at = ?, change_seq = COALESCE(change_seq, 0) + 1
         WHERE id = ? AND owner_id = ?`,
      ).run(
        ...(historyChanged ? [normalized] : []),
        ...(sourceChanged ? [latestSource] : []),
        ts,
        row.id,
        row.owner_id,
      );
      updated += 1;
    }
  });
  run();
  return { checked: rows.length, updated };
}

/** 当前/历史最低/目标价状态。current 取时间最新的一条（无时间时取数组最后一条）。 */
export function computePriceStats(rawHistory: unknown, targetPrice?: number | null): PriceStats {
  const history = parsePriceHistory(rawHistory);
  const target =
    typeof targetPrice === 'number' && Number.isFinite(targetPrice) && targetPrice > 0
      ? roundPrice(targetPrice)
      : null;
  let current: number | null = null;
  let currentAt: string | null = null;
  let latestSource: PriceSource | null = null;
  let lowest: number | null = null;
  let lowestAt: string | null = null;
  for (const p of history) {
    current = p.price;
    currentAt = p.at || null;
    latestSource = p.source;
    if (lowest === null || p.price < lowest) {
      lowest = p.price;
      lowestAt = p.at || null;
    }
  }
  const atTarget = target !== null && current !== null && current <= target;
  const gap = target !== null && current !== null ? roundPrice(current - target) : null;
  return {
    current,
    current_at: currentAt,
    lowest,
    lowest_at: lowestAt,
    count: history.length,
    target_price: target,
    at_target: atTarget,
    gap_to_target: gap,
    latest_source: latestSource,
    history,
  };
}

// ---------------------------------------------------------------------------
// Schema
// ---------------------------------------------------------------------------

/** 幂等建表：私有价格提醒（不入共享表、不走对外 webhook）。同时为旧库补齐 v1.8.1 新列。 */
export function ensurePriceSchema(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS price_alerts (
      id           TEXT PRIMARY KEY,
      owner_id     TEXT NOT NULL REFERENCES members(id),
      item_id      TEXT NOT NULL,
      title        TEXT NOT NULL,
      message      TEXT NOT NULL,
      price        REAL NOT NULL,
      target_price REAL NOT NULL,
      dedup_key    TEXT NOT NULL UNIQUE,
      created_at   TEXT NOT NULL,
      read_at      TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_price_alerts_owner ON price_alerts(owner_id, created_at);
  `);
  // v1.8.1：链接驱动追价（wishlist_items）+ 单号驱动快递（packages）新列，旧库幂等补列
  const ensureCol = (table: string, column: string, ddl: string): void => {
    try {
      const cols = db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name?: string }>;
      if (cols.length === 0) return;
      if (!cols.some((c) => c.name === column)) db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${ddl}`);
    } catch {
      /* 缺表/只读：跳过 */
    }
  };
  ensureCol('wishlist_items', 'product_url', 'TEXT');
  ensureCol('wishlist_items', 'image_url', 'TEXT');
  ensureCol('packages', 'phone_tail', 'TEXT');
  ensureCol('packages', 'pickup_code', 'TEXT');
  ensureCol('packages', 'pickup_station', 'TEXT');
}

// ---------------------------------------------------------------------------
// 查询
// ---------------------------------------------------------------------------

type RawWishRow = {
  id: string;
  owner_id: string;
  title: string;
  url: string | null;
  platform: string | null;
  product_url: string | null;
  image_url: string | null;
  barcode: string | null;
  current_price: number | null;
  target_price: number | null;
  price_history_json: string | null;
  price_source: string | null;
  status: string;
  last_checked_at: string | null;
  updated_at: string | null;
};

function priceColumnExists(db: Database.Database, table: string, column: string): boolean {
  try {
    const cols = db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name: string }>;
    return cols.some((c) => c.name === column);
  } catch {
    return false;
  }
}

/** 读取时对缺列做兜底（旧库尚未迁移时按 NULL 处理，不让整个接口 500）。 */
function wishSelectColumns(db: Database.Database): string {
  const hasBarcode = priceColumnExists(db, 'wishlist_items', 'barcode');
  const hasSource = priceColumnExists(db, 'wishlist_items', 'price_source');
  const hasProductUrl = priceColumnExists(db, 'wishlist_items', 'product_url');
  const hasImageUrl = priceColumnExists(db, 'wishlist_items', 'image_url');
  return [
    'id',
    'owner_id',
    'title',
    'url',
    'platform',
    hasProductUrl ? 'product_url' : 'NULL AS product_url',
    hasImageUrl ? 'image_url' : 'NULL AS image_url',
    hasBarcode ? 'barcode' : 'NULL AS barcode',
    'current_price',
    'target_price',
    'price_history_json',
    hasSource ? 'price_source' : 'NULL AS price_source',
    'status',
    'last_checked_at',
    'updated_at',
  ].join(', ');
}

function toSummary(row: RawWishRow): PriceItemSummary {
  const stats = computePriceStats(row.price_history_json, row.target_price);
  // 价史为空但 current_price 有值（极旧数据）：以 current_price 作为当前价展示
  if (stats.current === null && typeof row.current_price === 'number' && Number.isFinite(row.current_price)) {
    const cur = roundPrice(row.current_price) ?? 0;
    stats.current = cur > 0 ? cur : null;
    stats.lowest = cur > 0 ? cur : null;
    stats.lowest_at = row.last_checked_at ?? null;
    stats.current_at = row.last_checked_at ?? null;
    stats.count = cur > 0 ? 0 : stats.count;
    stats.at_target = stats.current !== null && stats.target_price !== null && stats.current <= stats.target_price;
    stats.gap_to_target =
      stats.target_price !== null && stats.current !== null ? roundPrice(stats.current - stats.target_price) : null;
  }
  return {
    id: row.id,
    title: row.title,
    url: row.url ?? null,
    platform: row.platform ?? null,
    product_url: row.product_url ?? null,
    image_url: row.image_url ?? null,
    barcode: row.barcode ?? null,
    status: row.status,
    current_price: row.current_price ?? null,
    target_price: row.target_price ?? null,
    price_source: row.price_source ? normalizePriceSource(row.price_source) : stats.latest_source,
    last_checked_at: row.last_checked_at ?? null,
    updated_at: row.updated_at ?? null,
    stats,
  };
}

function getWishRow(db: Database.Database, ownerId: string, itemId: string): RawWishRow | undefined {
  try {
    return db
      .prepare(
        `SELECT ${wishSelectColumns(db)} FROM wishlist_items WHERE owner_id = ? AND id = ? AND deleted_at IS NULL`,
      )
      .get(ownerId, itemId) as RawWishRow | undefined;
  } catch {
    return undefined;
  }
}

/** 当前成员的全部心愿条目（含价史/历史最低/目标价状态）。 */
export function listPriceItems(db: Database.Database, ownerId: string): PriceItemSummary[] {
  try {
    const rows = db
      .prepare(
        `SELECT ${wishSelectColumns(db)} FROM wishlist_items WHERE owner_id = ? AND deleted_at IS NULL ORDER BY updated_at DESC, created_at DESC`,
      )
      .all(ownerId) as RawWishRow[];
    return rows.map(toSummary);
  } catch {
    return [];
  }
}

export function getPriceItem(db: Database.Database, ownerId: string, itemId: string): PriceItemSummary | null {
  const row = getWishRow(db, ownerId, itemId);
  return row ? toSummary(row) : null;
}

export type BarcodeHistoryResult = {
  barcode: string;
  items: PriceItemSummary[];
  /** 所有匹配条目的价史合并（时间升序） */
  history: PricePoint[];
  current: number | null;
  lowest: number | null;
  lowest_at: string | null;
  count: number;
};

/** 按 barcode 查当前成员自己的本地历史（只查 owner 自己的未删除条目）。 */
export function getLocalHistoryByBarcode(
  db: Database.Database,
  ownerId: string,
  barcodeRaw: string,
): BarcodeHistoryResult {
  const barcode = normalizeBarcode(barcodeRaw);
  if (!barcode) throw new PriceError(400, 'invalid_barcode', '条码不能为空');
  let rows: RawWishRow[] = [];
  try {
    rows = db
      .prepare(
        `SELECT ${wishSelectColumns(db)} FROM wishlist_items
         WHERE owner_id = ? AND barcode = ? AND deleted_at IS NULL
         ORDER BY updated_at DESC, created_at DESC`,
      )
      .all(ownerId, barcode) as RawWishRow[];
  } catch {
    rows = [];
  }
  const items = rows.map(toSummary);
  const history = sortPricePoints(items.flatMap((it) => it.stats.history));
  let lowest: number | null = null;
  let lowestAt: string | null = null;
  for (const p of history) {
    if (lowest === null || p.price < lowest) {
      lowest = p.price;
      lowestAt = p.at || null;
    }
  }
  return {
    barcode,
    items,
    history,
    current: history.length > 0 ? (history[history.length - 1]?.price ?? null) : null,
    lowest,
    lowest_at: lowestAt,
    count: history.length,
  };
}

/** 条码规范化：去空白/连字符；只接受 4-32 位字母数字（EAN/UPC/店内码/自定义码）。 */
export function normalizeBarcode(v: unknown): string {
  if (typeof v !== 'string' && typeof v !== 'number') return '';
  const s = String(v).replace(/[\s\-_]/g, '').trim();
  if (!/^[A-Za-z0-9]{4,32}$/.test(s)) return '';
  return s;
}

// ---------------------------------------------------------------------------
// 写入
// ---------------------------------------------------------------------------

export type RecordPriceInput = {
  itemId?: string;
  barcode?: string;
  price: unknown;
  source?: unknown;
  note?: unknown;
  at?: unknown;
};

export type PriceAlertRow = {
  id: string;
  owner_id: string;
  item_id: string;
  title: string;
  message: string;
  price: number;
  target_price: number;
  dedup_key: string;
  created_at: string;
  read_at: string | null;
};

export type RecordPriceResult = {
  item: PriceItemSummary;
  record: PricePoint;
  /** 本次记录是否触发（或已存在）目标价提醒 */
  at_target: boolean;
  /** 是否新建了提醒（false 表示被 dedup 拦截或未到目标价） */
  alert_created: boolean;
  alert: PriceAlertRow | null;
  /** 记录后的全部价史（时间升序） */
  history: PricePoint[];
};

/** 目标价提醒 dedup key：同一商品 + 同一目标价只提醒一次。 */
export function targetAlertDedupKey(itemId: string, targetPrice: number): string {
  return `wishlist-target:${itemId}:${targetPrice.toFixed(2)}`;
}

/** 记录一次价格：校验 → 追加价史 → 更新当前价 → 到目标价则幂等写提醒。 */
export function recordPrice(
  db: Database.Database,
  ownerId: string,
  input: RecordPriceInput,
  now: Date = new Date(),
): RecordPriceResult {
  ensurePriceSchema(db);

  const price = parsePositivePrice(input.price);
  if (price === null) throw new PriceError(400, 'invalid_price', '价格必须是大于 0 的有效金额');

  let source: PriceSource = 'manual';
  if (input.source !== undefined && input.source !== null && input.source !== '') {
    if (!isPriceSource(input.source)) {
      throw new PriceError(400, 'invalid_source', `来源必须是 ${PRICE_SOURCES.join('/')} 之一`);
    }
    source = input.source;
  }

  let note: string | undefined;
  if (input.note !== undefined && input.note !== null) {
    if (typeof input.note !== 'string') throw new PriceError(400, 'invalid_note', '备注必须是文本');
    const n = input.note.trim();
    if (n.length > 200) throw new PriceError(400, 'invalid_note', '备注最多 200 字');
    note = n || undefined;
  }

  let at = now.toISOString();
  if (input.at !== undefined && input.at !== null && input.at !== '') {
    const norm = normalizePriceAt(input.at);
    if (!norm || Number.isNaN(Date.parse(norm))) {
      throw new PriceError(400, 'invalid_at', '记录时间格式不合法');
    }
    at = norm;
  }

  const itemId = typeof input.itemId === 'string' ? input.itemId.trim() : '';
  const barcode = input.barcode !== undefined ? normalizeBarcode(input.barcode) : '';
  if (input.barcode !== undefined && input.barcode !== null && input.barcode !== '' && !barcode) {
    throw new PriceError(400, 'invalid_barcode', '条码格式不合法（4-32 位字母数字）');
  }
  if (!itemId && !barcode) throw new PriceError(400, 'invalid_item', '需要提供 item_id 或 barcode');

  let row: RawWishRow | undefined;
  if (itemId) {
    row = getWishRow(db, ownerId, itemId);
  } else {
    try {
      row = db
        .prepare(
          `SELECT ${wishSelectColumns(db)} FROM wishlist_items
           WHERE owner_id = ? AND barcode = ? AND deleted_at IS NULL
           ORDER BY updated_at DESC, created_at DESC LIMIT 1`,
        )
        .get(ownerId, barcode) as RawWishRow | undefined;
    } catch {
      row = undefined;
    }
  }
  if (!row) throw new PriceError(404, 'item_not_found', itemId ? '心愿条目不存在' : '本地没有该条码对应的心愿条目');

  const record: PricePoint = { at, price, source, ...(note ? { note } : {}) };
  const history = sortPricePoints([...parsePriceHistory(row.price_history_json), record]);
  const current = history[history.length - 1];
  if (!current) throw new PriceError(500, 'price_history_empty', '价格记录写入失败，请重试');
  const stats = computePriceStats(history, row.target_price);

  const nowIso = now.toISOString();
  const hasSource = priceColumnExists(db, 'wishlist_items', 'price_source');

  const alertState: { alert: PriceAlertRow | null; created: boolean } = { alert: null, created: false };

  const run = db.transaction(() => {
    db.prepare(
      `UPDATE wishlist_items
       SET current_price = ?, price_history_json = ?, last_checked_at = ?, updated_at = ?,
           change_seq = COALESCE(change_seq, 0) + 1${hasSource ? ', price_source = ?' : ''}
       WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
    ).run(
      current.price,
      serializePriceHistory(history),
      nowIso,
      nowIso,
      ...(hasSource ? [source] : []),
      row!.id,
      ownerId,
    );

    if (row!.target_price !== null && row!.target_price !== undefined && stats.at_target) {
      const target = roundPrice(Number(row!.target_price)) ?? Number(row!.target_price);
      const dedupKey = targetAlertDedupKey(row!.id, target);
      const existing = db.prepare('SELECT * FROM price_alerts WHERE dedup_key = ?').get(dedupKey) as
        | PriceAlertRow
        | undefined;
      if (existing) {
        alertState.alert = existing;
      } else {
        const id = randomUUID();
        const message = `「${row!.title}」现价 ¥${current.price.toFixed(2)}，已到或低于目标价 ¥${target.toFixed(2)}（${
          PRICE_SOURCE_LABELS[source]
        }）`;
        db.prepare(
          `INSERT OR IGNORE INTO price_alerts
             (id, owner_id, item_id, title, message, price, target_price, dedup_key, created_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        ).run(id, ownerId, row!.id, row!.title, message, current.price, target, dedupKey, nowIso);
        const stored = db.prepare('SELECT * FROM price_alerts WHERE dedup_key = ?').get(dedupKey) as
          | PriceAlertRow
          | undefined;
        alertState.alert = stored ?? null;
        alertState.created = stored?.id === id;
      }
    }
  });
  run();

  const updated = getWishRow(db, ownerId, row.id);
  return {
    item: updated ? toSummary(updated) : toSummary({ ...row, current_price: current.price, price_history_json: serializePriceHistory(history), last_checked_at: nowIso }),
    record,
    at_target: stats.at_target,
    alert_created: alertState.created,
    alert: alertState.alert,
    history,
  };
}

export type DeletePriceRecordMatcher = {
  /** 在规范化（时间升序）价史中的下标 */
  index?: number;
  /** 按记录时间删除（ISO 或原始字符串）；可配合 price 精确定位 */
  at?: string;
  /** 按价格删除最近一条匹配（0 = 不限制，按 at/index 定位） */
  price?: number;
};

export type DeletePriceRecordResult = {
  item: PriceItemSummary;
  removed: PricePoint[];
  history: PricePoint[];
};

/** 删除一条价格记录并重算当前价/历史最低（提醒保持已读/去重状态，不回滚）。 */
export function deletePriceRecord(
  db: Database.Database,
  ownerId: string,
  itemId: string,
  matcher: DeletePriceRecordMatcher,
  now: Date = new Date(),
): DeletePriceRecordResult {
  const row = getWishRow(db, ownerId, itemId);
  if (!row) throw new PriceError(404, 'item_not_found', '心愿条目不存在');
  const history = parsePriceHistory(row.price_history_json);
  const hasMatcher =
    matcher.index !== undefined || (matcher.at !== undefined && matcher.at !== '') || matcher.price !== undefined;
  if (!hasMatcher) throw new PriceError(400, 'invalid_matcher', '需要提供 index、at 或 price 以定位要删除的记录');

  const indices: number[] = [];
  if (matcher.index !== undefined) {
    if (!Number.isInteger(matcher.index) || matcher.index < 0) {
      throw new PriceError(400, 'invalid_index', 'index 必须是非负整数');
    }
    if (matcher.index < history.length) indices.push(matcher.index);
  } else {
    let wantAt: string | null = null;
    if (matcher.at !== undefined && matcher.at !== '') wantAt = normalizePriceAt(matcher.at);
    let wantPrice: number | null = null;
    if (matcher.price !== undefined) {
      wantPrice = parsePositivePrice(matcher.price);
      if (wantPrice === null) throw new PriceError(400, 'invalid_price', '价格必须是大于 0 的有效金额');
    }
    for (let i = history.length - 1; i >= 0; i--) {
      const p = history[i];
      if (!p) continue;
      const atOk = wantAt === null || p.at === wantAt;
      const priceOk = wantPrice === null || Math.abs(p.price - wantPrice) < 0.005;
      if (atOk && priceOk) {
        indices.push(i);
        break;
      }
    }
  }
  if (indices.length === 0) throw new PriceError(404, 'record_not_found', '没有找到要删除的价格记录');

  const removed: PricePoint[] = [];
  for (const i of indices) {
    const p = history[i];
    if (p) removed.push(p);
  }
  const next = history.filter((_, i) => !indices.includes(i));
  const nowIso = now.toISOString();
  const nextCurrent = next.length > 0 ? (next[next.length - 1]?.price ?? null) : null;
  db.prepare(
    `UPDATE wishlist_items
     SET current_price = ?, price_history_json = ?, updated_at = ?, change_seq = COALESCE(change_seq, 0) + 1
     WHERE id = ? AND owner_id = ? AND deleted_at IS NULL`,
  ).run(nextCurrent, serializePriceHistory(next), nowIso, itemId, ownerId);
  const updated = getWishRow(db, ownerId, itemId);
  return {
    item: updated ? toSummary(updated) : { ...toSummary(row), stats: computePriceStats(next, row.target_price) },
    removed,
    history: next,
  };
}

// ---------------------------------------------------------------------------
// 提醒
// ---------------------------------------------------------------------------

export function listPriceAlerts(
  db: Database.Database,
  ownerId: string,
  opts: { unreadOnly?: boolean; limit?: number } = {},
): PriceAlertRow[] {
  ensurePriceSchema(db);
  const limit = Math.min(Math.max(Math.floor(opts.limit ?? 50), 1), 200);
  return db
    .prepare(
      `SELECT * FROM price_alerts WHERE owner_id = ?${opts.unreadOnly ? ' AND read_at IS NULL' : ''}
       ORDER BY created_at DESC, rowid DESC LIMIT ?`,
    )
    .all(ownerId, limit) as PriceAlertRow[];
}

export function countUnreadPriceAlerts(db: Database.Database, ownerId: string): number {
  ensurePriceSchema(db);
  const r = db.prepare('SELECT COUNT(*) AS c FROM price_alerts WHERE owner_id = ? AND read_at IS NULL').get(ownerId) as {
    c: number;
  };
  return Number(r?.c ?? 0);
}

export function markPriceAlertRead(
  db: Database.Database,
  ownerId: string,
  alertId: string,
  now: Date = new Date(),
): PriceAlertRow | null {
  ensurePriceSchema(db);
  db.prepare('UPDATE price_alerts SET read_at = COALESCE(read_at, ?) WHERE id = ? AND owner_id = ?').run(
    now.toISOString(),
    alertId,
    ownerId,
  );
  const row = db.prepare('SELECT * FROM price_alerts WHERE id = ? AND owner_id = ?').get(alertId, ownerId) as
    | PriceAlertRow
    | undefined;
  return row ?? null;
}

export function markAllPriceAlertsRead(db: Database.Database, ownerId: string, now: Date = new Date()): number {
  ensurePriceSchema(db);
  const res = db.prepare('UPDATE price_alerts SET read_at = ? WHERE owner_id = ? AND read_at IS NULL').run(
    now.toISOString(),
    ownerId,
  );
  return res.changes;
}

/** 当前成员自己的待读提醒数（按条目聚合，供 GET /api/prices/items 附带）。 */
export function unreadAlertCountByItem(db: Database.Database, ownerId: string): Record<string, number> {
  ensurePriceSchema(db);
  const rows = db
    .prepare(
      'SELECT item_id, COUNT(*) AS c FROM price_alerts WHERE owner_id = ? AND read_at IS NULL GROUP BY item_id',
    )
    .all(ownerId) as Array<{ item_id: string; c: number }>;
  const out: Record<string, number> = {};
  for (const r of rows) out[r.item_id] = Number(r.c ?? 0);
  return out;
}

// ---------------------------------------------------------------------------
// 截图识价（识别结果规范化 + 视觉 prompt；路由层调用 LLM）
// ---------------------------------------------------------------------------

export type RecognizedPriceFields = {
  title?: string;
  price?: number;
  original_price?: number;
  barcode?: string;
  platform?: string;
  note?: string;
  confidence?: number;
};

/** 把视觉模型返回的 JSON 规范成白名单字段（非法/缺失字段直接丢弃，永不 throw）。 */
export function normalizeRecognizedPrice(raw: unknown): RecognizedPriceFields {
  const out: RecognizedPriceFields = {};
  if (!raw || typeof raw !== 'object') return out;
  const src = raw as Record<string, unknown>;
  const str = (v: unknown, max: number): string | undefined => {
    if (typeof v === 'number' && Number.isFinite(v)) v = String(v);
    if (typeof v !== 'string') return undefined;
    const s = v.trim().replace(/\s+/g, ' ');
    return s ? s.slice(0, max) : undefined;
  };
  const title = str(src.title ?? src.product ?? src.name ?? src.goods_name, 120);
  if (title) out.title = title;
  const price = parsePositivePrice(src.price ?? src.current_price ?? src.sale_price ?? src.final_price);
  if (price !== null) out.price = price;
  const original = parsePositivePrice(src.original_price ?? src.list_price ?? src.market_price ?? src.origin_price);
  if (original !== null) out.original_price = original;
  const barcodeRaw = str(src.barcode ?? src.ean ?? src.upc ?? src.sku, 40);
  if (barcodeRaw) {
    const bc = normalizeBarcode(barcodeRaw);
    if (bc) out.barcode = bc;
  }
  const platform = str(src.platform ?? src.shop ?? src.store ?? src.merchant, 40);
  if (platform) out.platform = platform;
  const note = str(src.note ?? src.promo ?? src.promotion ?? src.memo, 200);
  if (note) out.note = note;
  let conf = src.confidence;
  if (typeof conf === 'string') conf = Number(conf.replace(/%$/, ''));
  if (typeof conf === 'number' && Number.isFinite(conf)) {
    const c = conf > 1 ? conf / 100 : conf;
    out.confidence = Math.min(1, Math.max(0, Math.round(c * 100) / 100));
  }
  return out;
}

/** 构建「截图识价」视觉消息（OpenAI 兼容 image_url；与 form-image 同配额组）。 */
export function buildPriceRecognizeMessages(dataUrl: string): Array<{ role: 'system' | 'user'; content: unknown }> {
  const system = [
    '你是购物截图/价签识别助手。只输出一个 JSON 对象，不要输出 Markdown、解释或多余文字。',
    '字段：title（商品名，≤80字）、price（当前实际支付/标售价，数字，单位元，不带货币符号）、',
    'original_price（划线原价/市场价，没有则省略）、barcode（条形码数字，看不清则省略）、',
    'platform（平台/店铺名，如 京东/淘宝/拼多多/线下超市）、note（优惠信息，如 满减/券后价，≤60字）、',
    'confidence（0~1，对 price 的把握）。',
    '规则：price 必须是图片中真实可见的数字，宁可不填也不要猜测；到手价含优惠时以优惠后实付为准并在 note 说明。',
  ].join('\n');
  return [
    { role: 'system', content: system },
    {
      role: 'user',
      content: [
        { type: 'text', text: '请识别这张价格截图，返回包含 title 与 price 的 JSON。' },
        { type: 'image_url', image_url: { url: dataUrl } },
      ],
    },
  ];
}

// ---------------------------------------------------------------------------
// v1.8.1 链接驱动追价：从分享文案/链接解析商品信息（纯函数 + 可选网页 meta 抓取）
// ---------------------------------------------------------------------------

export type ProductLinkParseResult = {
  ok: true;
  url: string | null;
  platform: string | null;
  title: string;
  price: number | null;
  image_url: string | null;
  source: 'meta' | 'text' | 'url';
  warnings: string[];
};

const PLATFORM_GENERIC = new Set(['淘宝', '天猫', '京东', '拼多多', '抖音', '闲鱼', '1688', '小红书', '什么值得买']);

/** 平台识别：按 host 归类并标记是否强反爬（强反爬平台不做网页抓取，仅用文案解析） */
export function detectProductPlatform(rawUrl: string): { platform: string; protected: boolean } {
  let host = '';
  try {
    host = new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, '');
  } catch {
    return { platform: '其他', protected: false };
  }
  if (host === '2.taobao.com' || host.endsWith('.goofish.com') || host === 'goofish.com') {
    return { platform: '闲鱼', protected: true };
  }
  if (host.includes('tmall.com')) return { platform: '天猫', protected: true };
  if (host.includes('taobao.com') || host === 'tb.cn' || host.endsWith('.tb.cn')) {
    return { platform: '淘宝', protected: true };
  }
  if (host.includes('jd.com') || host === '3.cn' || host.endsWith('.3.cn')) return { platform: '京东', protected: false };
  if (host.includes('pinduoduo.com') || host.includes('yangkeduo.com')) return { platform: '拼多多', protected: true };
  if (host.includes('douyin.com')) return { platform: '抖音', protected: true };
  if (host.includes('1688.com')) return { platform: '1688', protected: true };
  if (host.includes('xiaohongshu.com') || host.includes('xhslink.com')) return { platform: '小红书', protected: true };
  if (host.includes('smzdm.com')) return { platform: '什么值得买', protected: false };
  return { platform: host || '其他', protected: false };
}

/** 提取文本中的第一个 http(s) URL（处理分享文案前后中文/标点；去掉尾部标点） */
export function extractFirstUrl(text: string): string | null {
  const m = /https?:\/\/[^\s<>"'`，。；、）)】\]}]+/i.exec(String(text ?? ''));
  if (!m) return null;
  let url = m[0];
  url = url.replace(/[.,;!?，。；！？、）)】\]}>'"]+$/g, '');
  try {
    const u = new URL(url);
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    return u.toString();
  } catch {
    return null;
  }
}

function extractPriceFromShareText(text: string): number | null {
  if (!text) return null;
  const patterns: RegExp[] = [
    /(?:券后价|券后|到手价|活动价|现价|价格|售价|秒杀价)\s*[:：]?\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)/i,
    /[¥￥]\s*(\d+(?:\.\d{1,2})?)/,
    /(\d+(?:\.\d{1,2})?)\s*元/,
    /\bprice\s*[:：]\s*(\d+(?:\.\d{1,2})?)/i,
  ];
  for (const re of patterns) {
    const m = re.exec(text);
    if (!m || !m[1]) continue;
    const n = Number(m[1]);
    if (Number.isFinite(n) && n > 0 && n <= 1_000_000_000) return Math.round((n + Number.EPSILON) * 100) / 100;
  }
  return null;
}

function cleanShareText(raw: string): string {
  return raw
    .replace(/https?:\/\/\S+/gi, ' ')
    .replace(/[¥￥]\s*\d+(?:\.\d{1,2})?/g, ' ')
    .replace(/\d+(?:\.\d{1,2})?\s*元/g, ' ')
    .replace(/复制.{0,24}?(打开|口令|链接|淘宝|京东|拼多多|抖音|闲鱼|APP|App|app)/g, ' ')
    .replace(/(券后价|券后|到手价|活动价|原价|现价|价格|售价|秒杀价)\s*[:：]?/g, ' ')
    .replace(/(淘宝|天猫|京东|拼多多|抖音|闲鱼|1688|小红书|什么值得买)/g, ' ')
    .replace(/[【】\[\]「」『』“”"'（）()]/g, ' ')
    .replace(/[，,。.；;！!？?、|｜~～\-—_:：*]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function extractTitleFromShareText(text: string): string {
  if (!text) return '';
  const candidates: string[] = [];
  const explicit = /(?:商品名称|商品名|标题|title)\s*[:：]\s*([^\n，,。]{2,120})/i.exec(text);
  if (explicit && explicit[1]) candidates.push(explicit[1]);
  for (const re of [/【([^】]{2,80})】/g, /「([^」]{2,80})」/g, /“([^”]{2,80})”/g, /『([^』]{2,80})』/g]) {
    let m: RegExpExecArray | null;
    while ((m = re.exec(text)) !== null) {
      const v = cleanShareText(m[1] ?? '');
      if (v.length >= 2 && !PLATFORM_GENERIC.has(v)) candidates.push(v);
    }
  }
  const rest = cleanShareText(text);
  if (rest.length >= 2) candidates.push(rest);
  const cleaned = candidates
    .map((c) => cleanShareText(c))
    .filter((c) => c.length >= 2 && !/^\d+(\.\d+)?$/.test(c) && !PLATFORM_GENERIC.has(c));
  if (cleaned.length === 0) return '';
  cleaned.sort((a, b) => b.length - a.length);
  return cleaned[0]!.slice(0, 120);
}

/** 同步解析分享文案（不联网）：URL / 平台 / 文案标题 / 价格 */
export function parseProductLinkText(input: string): ProductLinkParseResult {
  const text = String(input ?? '').trim();
  const url = extractFirstUrl(text);
  const warnings: string[] = [];
  let platform: string | null = null;
  let protect = false;
  if (url) {
    const detected = detectProductPlatform(url);
    platform = detected.platform;
    protect = detected.protected;
  } else {
    warnings.push('未识别到链接，已仅根据文本解析标题与价格');
  }
  let title = extractTitleFromShareText(text);
  let price = extractPriceFromShareText(text);
  const image_url: string | null = null;
  let source: 'meta' | 'text' | 'url' = title || price !== null ? 'text' : 'url';
  if (!title) {
    if (url) {
      try {
        const u = new URL(url);
        const qTitle = u.searchParams.get('title') ?? u.searchParams.get('name') ?? u.searchParams.get('keyword');
        if (qTitle && qTitle.trim().length >= 2) {
          title = qTitle.trim().slice(0, 120);
          source = 'url';
        }
      } catch {
        /* ignore */
      }
    }
    if (!title) {
      title = platform && !PLATFORM_GENERIC.has(platform) && platform !== '其他' ? `${platform}商品` : '商品';
      source = 'url';
    }
  }
  if (url && protect) {
    warnings.push(`该平台（${platform}）页面有登录/反爬限制，已仅根据链接与分享文案解析`);
  }
  return { ok: true, url, platform, title, price, image_url, source, warnings };
}

/**
 * 可选网页 meta 增强：公开网页（非强反爬平台）抓取 ≤5s，解析 og:title/og:image/price；
 * 任何失败只追加 warning 并返回原解析结果，绝不抛错/阻塞。
 */
export async function enrichProductLink(parsed: ProductLinkParseResult): Promise<ProductLinkParseResult> {
  if (!parsed.url) return parsed;
  const detected = detectProductPlatform(parsed.url);
  if (detected.protected) return parsed;
  try {
    const res = await fetch(parsed.url, {
      headers: {
        'User-Agent': 'Mozilla/5.0 (compatible; LifeOS/1.8.1; +https://lifeos.local)',
        Accept: 'text/html,application/xhtml+xml,*/*',
      },
      redirect: 'follow',
      signal: AbortSignal.timeout(5000),
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const ct = String(res.headers.get('content-type') ?? '').toLowerCase();
    if (ct && !ct.includes('html') && !ct.includes('text')) return parsed;
    const html = (await res.text()).slice(0, 600_000);
    const meta = extractHtmlMeta(html);
    let applied = false;
    if (meta.title && meta.title.trim().length >= 2) {
      parsed.title = meta.title.trim().slice(0, 200);
      applied = true;
    }
    if (meta.price !== null) {
      parsed.price = meta.price;
      applied = true;
    }
    if (meta.image && /^https?:\/\//i.test(meta.image)) {
      parsed.image_url = meta.image;
      applied = true;
    }
    if (applied) parsed.source = 'meta';
  } catch {
    parsed.warnings.push('网页抓取失败或超时，已仅根据链接与分享文案解析');
  }
  return parsed;
}
