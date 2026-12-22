/**
 * §10.2 S3 来源注册表与管理（DB 表 sources，幂等迁移）。
 *
 * - 管理端（/api/admin/sources*）：CRUD、OPML/JSON 导入、试抓、启用/停用、优先级、失败告警、缓存最近一次成功结果；
 * - 成员端（/api/sources）：只读已启用且未过期的来源清单（不含任何密钥/敏感配置）；
 * - 抓取失败隔离：单源独立超时，失败不阻塞调用方，保留 last_good 缓存并标 stale；连续失败写入 last_status/last_error 并派发事件/共享告警；
 * - 集成适配（env 驱动，可独立关闭）：Miniflux / FreshRSS（Google Reader API 兼容）；Folo 无公开稳定 API，保持禁用占位；
 * - 去重：源按归一化 URL 去重；条目按归一化链接 + 标题去重。
 */
import type Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
import { env } from '../config.js';
import { nowIso } from '../db/index.js';
import { normalizePublishedAt } from './web-search.js';
import { fetchSafeText, isSafePublicUrl } from './search-providers.js';
import { parseFeedItems } from './ai-sources.js';
import { HttpError } from './sync.js';
import { emit } from './event-bus.js';
import { sendSharedWebhook } from './notify.js';

export type Db = Database.Database;

export const SOURCE_KINDS = ['rss', 'rsshub', 'searxng', 'deals', 'official', 'vertical', 'integration', 'hotlist'] as const;
export type SourceKind = (typeof SOURCE_KINDS)[number];

export type SourceRow = {
  id: string;
  kind: SourceKind;
  name: string;
  url: string | null;
  category: string | null;
  enabled: number;
  priority: number;
  refresh_interval_min: number;
  last_fetch_at: string | null;
  last_status: string | null;
  last_error: string | null;
  cache_ttl_min: number;
  requires_auth: number;
  cost_note: string | null;
  expire_at: string | null;
  config_json: string | null;
  last_item_count: number;
  last_good_json: string | null;
  last_good_at: string | null;
  consecutive_failures: number;
  created_by: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export type SourcePublic = Omit<SourceRow, 'config_json' | 'last_good_json'> & {
  config: Record<string, unknown> | null;
  expired: boolean;
};

export type SourceItem = {
  title: string;
  link: string | null;
  source: string;
  published_at: string | null;
  summary?: string;
};

/** 幂等建表（schema.sql 亦声明；测试最小库可安全重复调用） */
export function ensureSourceSchema(db: Db): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS sources (
      id                    TEXT PRIMARY KEY,
      kind                  TEXT NOT NULL CHECK (kind IN ('rss','rsshub','searxng','deals','official','vertical','integration','hotlist')),
      name                  TEXT NOT NULL,
      url                   TEXT,
      category              TEXT,
      enabled               INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0,1)),
      priority              INTEGER NOT NULL DEFAULT 0,
      refresh_interval_min  INTEGER NOT NULL DEFAULT 60,
      last_fetch_at         TEXT,
      last_status           TEXT,
      last_error            TEXT,
      cache_ttl_min         INTEGER NOT NULL DEFAULT 30,
      requires_auth         INTEGER NOT NULL DEFAULT 0 CHECK (requires_auth IN (0,1)),
      cost_note             TEXT,
      expire_at             TEXT,
      config_json           TEXT,
      last_item_count       INTEGER NOT NULL DEFAULT 0,
      last_good_json        TEXT,
      last_good_at          TEXT,
      consecutive_failures  INTEGER NOT NULL DEFAULT 0,
      created_by            TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL,
      deleted_at            TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_sources_deleted ON sources(deleted_at);
    CREATE INDEX IF NOT EXISTS ix_sources_kind ON sources(kind, enabled);
    CREATE INDEX IF NOT EXISTS ix_sources_priority ON sources(priority DESC, name ASC);
  `);
}

const SENSITIVE_CONFIG_KEYS = /(token|secret|password|passwd|apikey|api_key|auth|cookie)/i;

export function publicConfig(raw: string | null): Record<string, unknown> | null {
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
      if (SENSITIVE_CONFIG_KEYS.test(k)) continue;
      out[k] = v;
    }
    return out;
  } catch {
    return null;
  }
}

export function todayBeijing(nowMs: number = Date.now()): string {
  return new Date(nowMs + 8 * 3600_000).toISOString().slice(0, 10);
}

export function toPublicSource(row: SourceRow, nowMs: number = Date.now()): SourcePublic {
  const { config_json, last_good_json, ...rest } = row;
  void last_good_json;
  return {
    ...rest,
    enabled: row.enabled as unknown as number,
    config: publicConfig(config_json),
    expired: Boolean(row.expire_at && row.expire_at < todayBeijing(nowMs)),
  };
}

/** 归一化来源 URL（去 fragment、跟踪参数、末尾斜杠；主机小写），用于去重。 */
export function normalizeSourceUrl(raw: string | null | undefined): string {
  const text = String(raw ?? '').trim();
  if (!text) return '';
  try {
    const u = new URL(text);
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return text.toLowerCase();
    const drop = new Set(['utm_source', 'utm_medium', 'utm_campaign', 'utm_term', 'utm_content', 'fbclid', 'gclid']);
    const params = [...u.searchParams.entries()].filter(([k]) => !drop.has(k.toLowerCase()));
    params.sort(([a], [b]) => a.localeCompare(b));
    const qs = params.length ? `?${params.map(([k, v]) => `${k}=${v}`).join('&')}` : '';
    const path = u.pathname.replace(/\/+$/, '');
    return `${u.protocol}//${u.hostname.toLowerCase()}${u.port ? `:${u.port}` : ''}${path}${qs}`;
  } catch {
    return text;
  }
}

export type SourceInput = {
  kind?: string;
  name?: string;
  url?: string | null;
  category?: string | null;
  enabled?: boolean;
  priority?: number;
  refresh_interval_min?: number;
  cache_ttl_min?: number;
  requires_auth?: boolean;
  cost_note?: string | null;
  expire_at?: string | null;
  config?: Record<string, unknown> | null;
};

function validateKind(v: unknown): SourceKind {
  if (typeof v === 'string' && (SOURCE_KINDS as readonly string[]).includes(v)) return v as SourceKind;
  throw new HttpError(400, 'invalid_source', `未知的来源类型：${String(v)}（可选 ${SOURCE_KINDS.join('/')}）`);
}

function validateUrlForKind(kind: SourceKind, url: string | null): string | null {
  if (!url) return null;
  const trimmed = url.trim();
  if (!/^https?:\/\//i.test(trimmed)) throw new HttpError(400, 'invalid_source_url', '来源 URL 必须是 http/https 地址');
  if (kind !== 'integration' && kind !== 'vertical' && !isSafePublicUrl(trimmed)) {
    throw new HttpError(400, 'invalid_source_url', '来源 URL 不能是私网、回环、链路本地地址或包含凭据');
  }
  return trimmed;
}

function isValidYmd(v: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(v)) return false;
  const [y, m, d] = v.split('-').map(Number) as [number, number, number];
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

function intIn(v: unknown, fallback: number, min: number, max: number): number {
  const n = typeof v === 'number' ? v : Number(v);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.trunc(n)));
}

export function listSourceRows(
  db: Db,
  opts: { includeDisabled?: boolean; includeDeleted?: boolean; kind?: string } = {},
): SourceRow[] {
  ensureSourceSchema(db);
  const where: string[] = [];
  const args: unknown[] = [];
  if (!opts.includeDeleted) where.push('deleted_at IS NULL');
  if (!opts.includeDisabled) where.push('enabled = 1');
  if (opts.kind) {
    where.push('kind = ?');
    args.push(opts.kind);
  }
  const sql = `SELECT * FROM sources${where.length ? ` WHERE ${where.join(' AND ')}` : ''} ORDER BY priority DESC, name ASC, created_at ASC`;
  return db.prepare(sql).all(...args) as SourceRow[];
}

export function listSources(db: Db, opts: { includeDisabled?: boolean; includeDeleted?: boolean; kind?: string; nowMs?: number } = {}): SourcePublic[] {
  const now = opts.nowMs ?? Date.now();
  return listSourceRows(db, opts).map((r) => toPublicSource(r, now));
}

export function getSourceRow(db: Db, id: string): SourceRow | undefined {
  ensureSourceSchema(db);
  return db.prepare(`SELECT * FROM sources WHERE id = ? AND deleted_at IS NULL`).get(id) as SourceRow | undefined;
}

export function findSourceByUrl(db: Db, url: string): SourceRow | undefined {
  const norm = normalizeSourceUrl(url);
  if (!norm) return undefined;
  ensureSourceSchema(db);
  const rows = db.prepare(`SELECT * FROM sources WHERE deleted_at IS NULL`).all() as SourceRow[];
  return rows.find((r) => normalizeSourceUrl(r.url) === norm);
}

export function createSource(
  db: Db,
  input: SourceInput,
  opts: { createdBy?: string | null; nowMs?: number; allowDuplicate?: boolean } = {},
): { source: SourcePublic; duplicate: boolean; existing_id?: string } {
  ensureSourceSchema(db);
  const name = String(input.name ?? '').trim().slice(0, 100);
  if (!name) throw new HttpError(400, 'invalid_source', '来源名称不能为空');
  const kind = validateKind(input.kind ?? 'rss');
  const url = validateUrlForKind(kind, input.url ? String(input.url) : null);
  if (!url && kind !== 'vertical') throw new HttpError(400, 'invalid_source', '来源 URL 不能为空');
  if (input.expire_at && !isValidYmd(input.expire_at)) throw new HttpError(400, 'invalid_source', 'expire_at 需为 YYYY-MM-DD');
  if (url && kind !== 'integration') {
    const existing = findSourceByUrl(db, url);
    if (existing && !opts.allowDuplicate) {
      return { source: toPublicSource(existing), duplicate: true, existing_id: existing.id };
    }
  }
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();
  const id = randomUUID();
  const row: SourceRow = {
    id,
    kind,
    name,
    url,
    category: input.category ? String(input.category).trim().slice(0, 40) : null,
    enabled: input.enabled === false ? 0 : 1,
    priority: intIn(input.priority, 0, -1000, 1000),
    refresh_interval_min: intIn(input.refresh_interval_min, 60, 1, 10080),
    last_fetch_at: null,
    last_status: null,
    last_error: null,
    cache_ttl_min: intIn(input.cache_ttl_min, 30, 1, 10080),
    requires_auth: input.requires_auth === true ? 1 : 0,
    cost_note: input.cost_note ? String(input.cost_note).trim().slice(0, 200) : null,
    expire_at: input.expire_at ?? null,
    config_json: input.config && typeof input.config === 'object' ? JSON.stringify(input.config) : null,
    last_item_count: 0,
    last_good_json: null,
    last_good_at: null,
    consecutive_failures: 0,
    created_by: opts.createdBy ?? null,
    created_at: now,
    updated_at: now,
    deleted_at: null,
  };
  db.prepare(
    `INSERT INTO sources (id, kind, name, url, category, enabled, priority, refresh_interval_min, cache_ttl_min,
       requires_auth, cost_note, expire_at, config_json, created_by, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    row.id,
    row.kind,
    row.name,
    row.url,
    row.category,
    row.enabled,
    row.priority,
    row.refresh_interval_min,
    row.cache_ttl_min,
    row.requires_auth,
    row.cost_note,
    row.expire_at,
    row.config_json,
    row.created_by,
    row.created_at,
    row.updated_at,
  );
  return { source: toPublicSource(row, opts.nowMs), duplicate: false };
}

export function updateSource(
  db: Db,
  id: string,
  patch: SourceInput & { enabled?: boolean },
  opts: { nowMs?: number } = {},
): SourcePublic {
  const existing = getSourceRow(db, id);
  if (!existing) throw new HttpError(404, 'source_not_found', '来源不存在或已删除');
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();
  const sets: string[] = [];
  const args: Array<string | number | null> = [];
  if (patch.name !== undefined) {
    const name = String(patch.name).trim().slice(0, 100);
    if (!name) throw new HttpError(400, 'invalid_source', '来源名称不能为空');
    sets.push('name = ?');
    args.push(name);
  }
  if (patch.kind !== undefined) {
    sets.push('kind = ?');
    args.push(validateKind(patch.kind));
  }
  if (patch.url !== undefined) {
    const kind = validateKind(patch.kind ?? existing.kind);
    const url = validateUrlForKind(kind, patch.url ? String(patch.url) : null);
    if (url && kind !== 'integration') {
      const dup = findSourceByUrl(db, url);
      if (dup && dup.id !== id) throw new HttpError(409, 'duplicate_source', '相同 URL 的来源已存在');
    }
    sets.push('url = ?');
    args.push(url);
  }
  if (patch.category !== undefined) {
    sets.push('category = ?');
    args.push(patch.category ? String(patch.category).trim().slice(0, 40) : null);
  }
  if (patch.enabled !== undefined) {
    sets.push('enabled = ?');
    args.push(patch.enabled ? 1 : 0);
  }
  if (patch.priority !== undefined) {
    sets.push('priority = ?');
    args.push(intIn(patch.priority, existing.priority, -1000, 1000));
  }
  if (patch.refresh_interval_min !== undefined) {
    sets.push('refresh_interval_min = ?');
    args.push(intIn(patch.refresh_interval_min, existing.refresh_interval_min, 1, 10080));
  }
  if (patch.cache_ttl_min !== undefined) {
    sets.push('cache_ttl_min = ?');
    args.push(intIn(patch.cache_ttl_min, existing.cache_ttl_min, 1, 10080));
  }
  if (patch.requires_auth !== undefined) {
    sets.push('requires_auth = ?');
    args.push(patch.requires_auth ? 1 : 0);
  }
  if (patch.cost_note !== undefined) {
    sets.push('cost_note = ?');
    args.push(patch.cost_note ? String(patch.cost_note).trim().slice(0, 200) : null);
  }
  if (patch.expire_at !== undefined) {
    if (patch.expire_at && !isValidYmd(patch.expire_at)) throw new HttpError(400, 'invalid_source', 'expire_at 需为 YYYY-MM-DD');
    sets.push('expire_at = ?');
    args.push(patch.expire_at ?? null);
  }
  if (patch.config !== undefined) {
    sets.push('config_json = ?');
    args.push(patch.config && typeof patch.config === 'object' ? JSON.stringify(patch.config) : null);
  }
  if (sets.length === 0) return toPublicSource(existing, opts.nowMs);
  sets.push('updated_at = ?');
  args.push(now);
  args.push(id);
  db.prepare(`UPDATE sources SET ${sets.join(', ')} WHERE id = ? AND deleted_at IS NULL`).run(...args);
  return toPublicSource(getSourceRow(db, id)!, opts.nowMs);
}

export function deleteSource(db: Db, id: string, opts: { nowMs?: number } = {}): boolean {
  ensureSourceSchema(db);
  const now = new Date(opts.nowMs ?? Date.now()).toISOString();
  const info = db.prepare(`UPDATE sources SET deleted_at = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL`).run(now, now, id);
  return info.changes > 0;
}

/* -------------------------------------------------------------------------- */
/* OPML / JSON 导入                                                            */
/* -------------------------------------------------------------------------- */

function decodeXmlAttr(v: string): string {
  return v
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'");
}

/** 解析 OPML 里的 outline 订阅（xmlUrl + title/text + category） */
export function parseOpml(opml: string): Array<{ name: string; url: string; category?: string | null }> {
  const out: Array<{ name: string; url: string; category?: string | null }> = [];
  const outlines = opml.match(/<outline\b[^>]*>/gi) ?? [];
  for (const tag of outlines) {
    const attrs: Record<string, string> = {};
    const re = /([a-zA-Z_:][\w:.-]*)\s*=\s*("([^"]*)"|'([^']*)')/g;
    let m: RegExpExecArray | null;
    while ((m = re.exec(tag))) {
      attrs[m[1]!.toLowerCase()] = decodeXmlAttr(m[3] ?? m[4] ?? '');
    }
    const url = attrs['xmlurl'];
    if (!url) continue;
    const name = attrs['title'] || attrs['text'] || url;
    out.push({ name: name.slice(0, 100), url, category: attrs['category'] ?? null });
  }
  return out;
}

export type ImportSourcesResult = {
  preview: boolean;
  total: number;
  imported: SourcePublic[];
  would_import: Array<{ name: string; url: string; kind: SourceKind; category?: string | null }>;
  duplicates: Array<{ name: string; url: string; existing_id?: string; reason: string }>;
  errors: Array<{ name?: string; url?: string; error: string }>;
};

export function importSources(
  db: Db,
  input: { opml?: string; sources?: SourceInput[]; defaultKind?: SourceKind; defaultCategory?: string | null; dryRun?: boolean },
  opts: { createdBy?: string | null; nowMs?: number } = {},
): ImportSourcesResult {
  const kind = input.defaultKind ?? 'rss';
  const entries: Array<{ name: string; url: string; category?: string | null }> = [];
  if (typeof input.opml === 'string' && input.opml.trim()) entries.push(...parseOpml(input.opml));
  for (const s of input.sources ?? []) {
    if (!s || typeof s !== 'object') continue;
    entries.push({ name: String(s.name ?? '').trim() || String(s.url ?? '').trim(), url: String(s.url ?? '').trim(), category: s.category ?? input.defaultCategory ?? null });
  }
  const result: ImportSourcesResult = {
    preview: input.dryRun === true,
    total: entries.length,
    imported: [],
    would_import: [],
    duplicates: [],
    errors: [],
  };
  const seenInPayload = new Map<string, string>();
  for (const entry of entries) {
    const url = entry.url;
    if (!url) {
      result.errors.push({ name: entry.name, error: 'missing_url' });
      continue;
    }
    if (!/^https?:\/\//i.test(url)) {
      result.errors.push({ name: entry.name, url, error: 'invalid_url' });
      continue;
    }
    const norm = normalizeSourceUrl(url);
    if (seenInPayload.has(norm)) {
      result.duplicates.push({ name: entry.name, url, reason: 'duplicate_in_payload', existing_id: seenInPayload.get(norm) });
      continue;
    }
    const existing = findSourceByUrl(db, url);
    if (existing) {
      result.duplicates.push({ name: entry.name, url, reason: 'already_exists', existing_id: existing.id });
      seenInPayload.set(norm, existing.id);
      continue;
    }
    if (!isSafePublicUrl(url)) {
      result.errors.push({ name: entry.name, url, error: 'unsafe_url' });
      continue;
    }
    if (result.preview) {
      result.would_import.push({ name: entry.name || url, url, kind, category: entry.category ?? null });
      seenInPayload.set(norm, `preview:${norm}`);
      continue;
    }
    try {
      const created = createSource(
        db,
        { kind, name: entry.name || url, url, category: entry.category ?? input.defaultCategory ?? null, config: input.sources?.find((s) => normalizeSourceUrl(String(s.url ?? '')) === norm)?.config ?? null },
        { createdBy: opts.createdBy, nowMs: opts.nowMs },
      );
      if (created.duplicate) {
        result.duplicates.push({ name: entry.name, url, reason: 'already_exists', existing_id: created.existing_id });
        seenInPayload.set(norm, created.existing_id ?? norm);
      } else {
        result.imported.push(created.source);
        seenInPayload.set(norm, created.source.id);
      }
    } catch (err) {
      result.errors.push({ name: entry.name, url, error: err instanceof Error ? err.message : String(err) });
    }
  }
  return result;
}

/* -------------------------------------------------------------------------- */
/* 条目解析与去重                                                              */
/* -------------------------------------------------------------------------- */

function stripTagsLite(s: string): string {
  return s.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();
}

export type SourceItemLike = { title: string; link?: string | null; source?: string; published_at?: string | null; pubDate?: string | null };

function normalizedItemUrl(link: string | null | undefined): string {
  if (!link) return '';
  const norm = normalizeSourceUrl(link);
  return norm;
}

/** 条目去重：按归一化链接 + 归一化标题；返回去重后的条目。 */
export function dedupeSourceItems<T extends SourceItemLike>(items: T[]): T[] {
  const out: T[] = [];
  const seenLink = new Set<string>();
  const seenTitle = new Set<string>();
  for (const item of items ?? []) {
    if (!item || typeof item.title !== 'string' || !item.title.trim()) continue;
    const titleKey = item.title.replace(/\s+/g, '').toLowerCase().slice(0, 40);
    const linkKey = normalizedItemUrl(item.link);
    if ((linkKey && seenLink.has(linkKey)) || (titleKey && seenTitle.has(titleKey))) continue;
    if (linkKey) seenLink.add(linkKey);
    if (titleKey) seenTitle.add(titleKey);
    out.push(item);
  }
  return out;
}

/** 解析来源响应文本：RSS/Atom 或 JSON 数组/对象列表；无法解析时返回空数组。 */
export function parseSourcePayload(text: string, sourceName: string, limit = 30): SourceItem[] {
  const trimmed = text.trim();
  if (!trimmed) return [];
  if (/^[[{]/.test(trimmed)) {
    try {
      const data = JSON.parse(trimmed) as unknown;
      const arr = Array.isArray(data)
        ? data
        : data && typeof data === 'object' && Array.isArray((data as { items?: unknown[] }).items)
          ? ((data as { items: unknown[] }).items)
          : data && typeof data === 'object' && Array.isArray((data as { entries?: unknown[] }).entries)
            ? ((data as { entries: unknown[] }).entries)
            : [];
      const items: SourceItem[] = [];
      for (const raw of arr.slice(0, limit)) {
        if (!raw || typeof raw !== 'object') continue;
        const o = raw as Record<string, unknown>;
        const title = String(o.title ?? o.name ?? '').trim();
        if (!title) continue;
        const link = typeof o.link === 'string' ? o.link : typeof o.url === 'string' ? o.url : null;
        items.push({
          title: title.slice(0, 200),
          link,
          source: sourceName,
          published_at: normalizePublishedAt(o.published_at ?? o.publishedAt ?? o.date ?? null),
          summary: typeof o.summary === 'string' ? o.summary.slice(0, 300) : undefined,
        });
      }
      return items;
    } catch {
      /* fallthrough to feed parse */
    }
  }
  const feed = parseFeedItems(text, limit);
  return feed.map((f) => ({
    title: f.title.slice(0, 200),
    link: f.link,
    source: sourceName,
    published_at: normalizePublishedAt(f.pubDate),
    summary: stripTagsLite(f.description).slice(0, 300) || undefined,
  }));
}

/* -------------------------------------------------------------------------- */
/* 集成适配（env 驱动；全部可关闭）                                             */
/* -------------------------------------------------------------------------- */

export type IntegrationProvider = 'miniflux' | 'freshrss' | 'folo';

export type IntegrationStatus = {
  provider: IntegrationProvider;
  configured: boolean;
  enabled: boolean;
  note: string;
};

export function getIntegrationStatus(): IntegrationStatus[] {
  return [
    {
      provider: 'miniflux',
      configured: Boolean((env.MINIFLUX_URL ?? '').trim() && (env.MINIFLUX_API_TOKEN ?? '').trim()),
      enabled: true,
      note: 'Env: MINIFLUX_URL + MINIFLUX_API_TOKEN',
    },
    {
      provider: 'freshrss',
      configured: Boolean((env.FRESHRSS_URL ?? '').trim() && ((env.FRESHRSS_API_TOKEN ?? '').trim() || ((env.FRESHRSS_USER ?? '').trim() && (env.FRESHRSS_PASSWORD ?? '').trim()))),
      enabled: true,
      note: 'Env: FRESHRSS_URL + FRESHRSS_API_TOKEN（或 FRESHRSS_USER/FRESHRSS_PASSWORD，Google Reader API 兼容）',
    },
    {
      provider: 'folo',
      configured: false,
      enabled: false,
      note: 'Folo 暂无公开稳定的第三方 API，当前保持禁用占位；可改用 RSS/RSSHub 或 Miniflux/FreshRSS',
    },
  ];
}

export type FetchImpl = typeof fetch;
export type FetchSourceDeps = {
  fetchImpl?: FetchImpl;
  fetchText?: (url: string, opts?: { timeoutMs?: number; headers?: Record<string, string>; fetchImpl?: FetchImpl }) => Promise<string>;
  nowMs?: number;
  timeoutMs?: number;
  /** 允许抓取已停用来源（仅测试/管理端预检；默认 false → 跳过） */
  allowDisabled?: boolean;
};

async function fetchMiniflux(source: SourceRow, deps: FetchSourceDeps, timeoutMs: number): Promise<SourceItem[]> {
  const base = (env.MINIFLUX_URL ?? '').trim().replace(/\/+$/, '');
  const token = (env.MINIFLUX_API_TOKEN ?? '').trim();
  if (!base || !token) throw new Error('miniflux_not_configured: 未配置 MINIFLUX_URL / MINIFLUX_API_TOKEN');
  const doFetch = deps.fetchImpl ?? fetch;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await doFetch(`${base}/v1/entries?status=unread&limit=20&order=published_at&direction=desc`, {
      headers: { 'X-Auth-Token': token, Accept: 'application/json' },
      signal: controller.signal,
    });
    if (!res.ok) throw new Error(`miniflux HTTP ${res.status}`);
    const data = (await res.json()) as { entries?: Array<{ title?: string; url?: string; published_at?: string; content?: string }> };
    return dedupeSourceItems(
      (data.entries ?? [])
        .filter((e) => e && typeof e.title === 'string')
        .map((e) => ({
          title: String(e.title).slice(0, 200),
          link: typeof e.url === 'string' ? e.url : null,
          source: source.name,
          published_at: normalizePublishedAt(e.published_at ?? null),
        })),
    );
  } finally {
    clearTimeout(timer);
  }
}

async function fetchFreshRss(source: SourceRow, deps: FetchSourceDeps, timeoutMs: number): Promise<SourceItem[]> {
  const base = (env.FRESHRSS_URL ?? '').trim().replace(/\/+$/, '');
  if (!base) throw new Error('freshrss_not_configured: 未配置 FRESHRSS_URL');
  const doFetch = deps.fetchImpl ?? fetch;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    let authHeader = '';
    const token = (env.FRESHRSS_API_TOKEN ?? '').trim();
    if (token) {
      authHeader = `Bearer ${token}`;
    } else {
      const user = (env.FRESHRSS_USER ?? '').trim();
      const pass = (env.FRESHRSS_PASSWORD ?? '').trim();
      if (!user || !pass) throw new Error('freshrss_not_configured: 未配置 FRESHRSS_API_TOKEN 或 FRESHRSS_USER/PASSWORD');
      // FreshRSS Google Reader API：ClientLogin 获取 Auth
      const loginRes = await doFetch(`${base}/accounts/ClientLogin`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({ Email: user, Passwd: pass }).toString(),
        signal: controller.signal,
      });
      if (!loginRes.ok) throw new Error(`freshrss login HTTP ${loginRes.status}`);
      const loginText = await loginRes.text();
      const auth = /(?:^|\n)Auth=([^\n]+)/.exec(loginText)?.[1]?.trim();
      if (!auth) throw new Error('freshrss login: 未返回 Auth');
      authHeader = `GoogleLogin auth=${auth}`;
    }
    const res = await doFetch(
      `${base}/api/greader.php/reader/api/0/stream/contents/user/-/state/com.google/reading-list?n=20`,
      { headers: { Authorization: authHeader, Accept: 'application/json' }, signal: controller.signal },
    );
    if (!res.ok) throw new Error(`freshrss HTTP ${res.status}`);
    const data = (await res.json()) as {
      items?: Array<{ title?: string; canonical?: Array<{ href?: string }>; alternate?: Array<{ href?: string }>; published?: number; timestampUsec?: string; summary?: { content?: string } }>;
    };
    return dedupeSourceItems(
      (data.items ?? [])
        .filter((e) => e && typeof e.title === 'string')
        .map((e) => {
          const link = e.canonical?.[0]?.href ?? e.alternate?.[0]?.href ?? null;
          const publishedRaw = e.published != null ? e.published : e.timestampUsec ? Number(e.timestampUsec) / 1_000_000 : null;
          return {
            title: String(e.title).slice(0, 200),
            link,
            source: source.name,
            published_at: normalizePublishedAt(publishedRaw),
          };
        }),
    );
  } finally {
    clearTimeout(timer);
  }
}

async function fetchFolo(): Promise<SourceItem[]> {
  throw new Error('folo_disabled: Folo 暂无公开稳定 API，当前为禁用占位');
}

async function fetchGenericSource(source: SourceRow, deps: FetchSourceDeps, timeoutMs: number): Promise<SourceItem[]> {
  if (!source.url) throw new Error('missing_url');
  if (!isSafePublicUrl(source.url)) throw new Error('unsafe_url');
  const fetchText = deps.fetchText ?? ((u: string, o?: { timeoutMs?: number }) => fetchSafeText(u, { timeoutMs: o?.timeoutMs ?? timeoutMs, ...(deps.fetchImpl ? { fetchImpl: deps.fetchImpl } : {}) }));
  const text = await fetchText(source.url, { timeoutMs });
  return dedupeSourceItems(parseSourcePayload(text, source.name));
}

export type SourceFetchResult = {
  source_id: string;
  source_name: string;
  ok: boolean;
  skipped: boolean;
  status: 'ok' | 'failed' | 'skipped' | 'disabled';
  items: SourceItem[];
  stale: boolean;
  from_cache: boolean;
  cached_at: string | null;
  elapsed_ms: number;
  fetched_at: string;
  error?: string;
  alerted?: boolean;
};

function withHardDeadline<T>(p: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const guard = new Promise<T>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`timeout_after_${ms}ms`)), ms);
  });
  return Promise.race([p, guard]).finally(() => {
    if (timer) clearTimeout(timer);
  });
}

function readCachedItems(row: SourceRow): { items: SourceItem[]; at: string | null } {
  if (!row.last_good_json) return { items: [], at: row.last_good_at };
  try {
    const parsed = JSON.parse(row.last_good_json) as unknown;
    if (!Array.isArray(parsed)) return { items: [], at: row.last_good_at };
    return { items: parsed as SourceItem[], at: row.last_good_at };
  } catch {
    return { items: [], at: row.last_good_at };
  }
}

function recordSourceFetch(
  db: Db,
  row: SourceRow,
  update: { status: 'ok' | 'failed'; error?: string | null; items?: SourceItem[]; now: string },
): SourceRow {
  if (update.status === 'ok') {
    const items = (update.items ?? []).slice(0, 50);
    db.prepare(
      `UPDATE sources SET last_fetch_at = ?, last_status = 'ok', last_error = NULL, last_item_count = ?,
         last_good_json = ?, last_good_at = ?, consecutive_failures = 0, updated_at = ? WHERE id = ?`,
    ).run(update.now, items.length, JSON.stringify(items), update.now, update.now, row.id);
  } else {
    db.prepare(
      `UPDATE sources SET last_fetch_at = ?, last_status = 'failed', last_error = ?,
         consecutive_failures = consecutive_failures + 1, updated_at = ? WHERE id = ?`,
    ).run(update.now, (update.error ?? 'fetch_failed').slice(0, 500), update.now, row.id);
  }
  return db.prepare('SELECT * FROM sources WHERE id = ?').get(row.id) as SourceRow;
}

/** 抓取单个来源（失败隔离、超时、写入状态与缓存、失败告警；绝不抛出上游错误）。 */
export async function fetchSource(db: Db, sourceOrId: string | SourceRow, deps: FetchSourceDeps = {}): Promise<SourceFetchResult> {
  ensureSourceSchema(db);
  const row = typeof sourceOrId === 'string' ? getSourceRow(db, sourceOrId) : sourceOrId;
  const started = Date.now();
  const now = new Date(deps.nowMs ?? Date.now()).toISOString();
  if (!row) throw new HttpError(404, 'source_not_found', '来源不存在或已删除');
  const cached = readCachedItems(row);
  if (!row.enabled && !deps.allowDisabled) {
    return {
      source_id: row.id,
      source_name: row.name,
      ok: true,
      skipped: true,
      status: 'disabled',
      items: cached.items,
      stale: true,
      from_cache: cached.items.length > 0,
      cached_at: cached.at,
      elapsed_ms: 0,
      fetched_at: now,
    };
  }
  if (row.expire_at && row.expire_at < todayBeijing(deps.nowMs)) {
    return {
      source_id: row.id,
      source_name: row.name,
      ok: false,
      skipped: true,
      status: 'skipped',
      items: cached.items,
      stale: true,
      from_cache: cached.items.length > 0,
      cached_at: cached.at,
      elapsed_ms: 0,
      fetched_at: now,
      error: 'source_expired',
    };
  }
  const timeoutMs = deps.timeoutMs ?? env.SOURCE_FETCH_TIMEOUT_MS;
  try {
    let items: SourceItem[];
    const provider = (() => {
      try {
        const cfg = row.config_json ? (JSON.parse(row.config_json) as { provider?: string }) : null;
        return cfg?.provider ?? null;
      } catch {
        return null;
      }
    })() as IntegrationProvider | null;
    const run =
      row.kind === 'integration' || provider
        ? provider === 'miniflux'
          ? fetchMiniflux(row, deps, timeoutMs)
          : provider === 'freshrss'
            ? fetchFreshRss(row, deps, timeoutMs)
            : provider === 'folo'
              ? fetchFolo()
              : Promise.reject(new Error('unknown_integration_provider'))
        : fetchGenericSource(row, deps, timeoutMs);
    items = await withHardDeadline(run, timeoutMs);
    const updated = recordSourceFetch(db, row, { status: 'ok', items, now });
    return {
      source_id: row.id,
      source_name: row.name,
      ok: true,
      skipped: false,
      status: 'ok',
      items,
      stale: false,
      from_cache: false,
      cached_at: updated.last_good_at,
      elapsed_ms: Date.now() - started,
      fetched_at: now,
    };
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    const updated = recordSourceFetch(db, row, { status: 'failed', error: msg, now });
    let alerted = false;
    try {
      emit({
        type: 'source.fetch_failed',
        payload: {
          source_id: updated.id,
          kind: updated.kind,
          name: updated.name,
          error: msg.slice(0, 200),
          consecutive_failures: updated.consecutive_failures,
        },
      });
      // 共享告警只含来源名/错误摘要，不含成员私有内容；未配置 SHARED_WEBHOOK_URL 时静默跳过
      if ((env.SHARED_WEBHOOK_URL ?? '').trim()) {
        alerted = true;
        void sendSharedWebhook('信息源抓取失败', `来源：${updated.name}\n失败次数：${updated.consecutive_failures}\n错误：${msg.slice(0, 200)}`).catch(() => false);
      }
    } catch {
      /* 告警失败不影响抓取结果 */
    }
    return {
      source_id: row.id,
      source_name: row.name,
      ok: false,
      skipped: false,
      status: 'failed',
      items: cached.items,
      stale: true,
      from_cache: cached.items.length > 0,
      cached_at: cached.at,
      elapsed_ms: Date.now() - started,
      fetched_at: now,
      error: msg.slice(0, 300),
      alerted,
    };
  }
}

/** 管理员试抓：不要求来源启用（allowDisabled），但会记录状态与缓存。 */
export async function testSource(db: Db, sourceOrId: string | SourceRow, deps: FetchSourceDeps = {}): Promise<SourceFetchResult> {
  return fetchSource(db, sourceOrId, { ...deps, allowDisabled: true });
}

/** 成员可见的已启用来源（未过期），按优先级排序。 */
export function listEnabledSourcesForMembers(db: Db, nowMs: number = Date.now()): SourcePublic[] {
  return listSourceRows(db, { includeDisabled: false })
    .filter((r) => !r.expire_at || r.expire_at >= todayBeijing(nowMs))
    .map((r) => toPublicSource(r, nowMs));
}

/** 某来源是否在注册表中被停用（按归一化 URL 匹配）；用于搜索/简报跳过停用来源。 */
export function isUrlDisabledInRegistry(db: Db, url: string): boolean {
  try {
    ensureSourceSchema(db);
    const norm = normalizeSourceUrl(url);
    if (!norm) return false;
    const rows = db.prepare(`SELECT url, enabled FROM sources WHERE deleted_at IS NULL`).all() as Array<{ url: string | null; enabled: number }>;
    const hit = rows.find((r) => normalizeSourceUrl(r.url) === norm);
    return Boolean(hit && hit.enabled === 0);
  } catch {
    return false;
  }
}

export type SearxngRegistryState = { present: boolean; enabled: boolean; url: string | null; sourceId?: string };

/**
 * 搜索层读取注册表中的 SearXNG 配置：存在 kind='searxng' 行时以其 url 与启用状态为准；
 * 若被停用则 disabledProviders 包含 searxng（跳过且不阻塞），否则回退 env.SEARXNG_URL。
 */
export function getSearxngRegistryState(db: Db): SearxngRegistryState {
  try {
    ensureSourceSchema(db);
    const rows = db.prepare(`SELECT id, url, enabled, config_json FROM sources WHERE deleted_at IS NULL AND kind = 'searxng' ORDER BY priority DESC, created_at ASC`).all() as Array<{
      id: string;
      url: string | null;
      enabled: number;
      config_json: string | null;
    }>;
    if (rows.length === 0) return { present: false, enabled: true, url: null };
    const enabled = rows.find((r) => r.enabled === 1);
    if (!enabled) return { present: true, enabled: false, url: rows[0]?.url ?? null, sourceId: rows[0]?.id };
    let cfgUrl: string | null = null;
    if (enabled.config_json) {
      try {
        const cfg = JSON.parse(enabled.config_json) as { url?: string; base_url?: string };
        cfgUrl = cfg.url || cfg.base_url || null;
      } catch {
        cfgUrl = null;
      }
    }
    return { present: true, enabled: true, url: cfgUrl ?? enabled.url ?? null, sourceId: enabled.id };
  } catch {
    return { present: false, enabled: true, url: null };
  }
}

/** 供后台调度/测试使用：带超时抓取一批启用来源（逐个隔离失败，不抛出） */
export async function fetchEnabledSources(db: Db, deps: FetchSourceDeps = {}): Promise<SourceFetchResult[]> {
  const rows = listSourceRows(db, { includeDisabled: false }).filter((r) => !r.expire_at || r.expire_at >= todayBeijing(deps.nowMs));
  const results = await Promise.all(rows.map((r) => fetchSource(db, r, deps).catch((err) => ({
    source_id: r.id,
    source_name: r.name,
    ok: false,
    skipped: false,
    status: 'failed' as const,
    items: [],
    stale: true,
    from_cache: false,
    cached_at: null,
    elapsed_ms: 0,
    fetched_at: nowIso(),
    error: err instanceof Error ? err.message : String(err),
  }))));
  return results;
}
