/**
 * LifeOS v2.0「全局一搜直达」——HTTP 搜索路由 `GET /api/search`。
 *
 * 鉴权：沿用 app.ts 全局 onRequest 钩子（X-API-Key → req.member），本路由不做额外解析。
 * 可见性：完全委托统一 FTS5 索引 `searchFts(getDb(), req.member.id, q, types, limit)`：
 *   - SQL 内建 `visibility = 'family' OR owner_id = ?`，家庭共享 + 本人私有可见；
 *   - 每次查询前由 searchFts 内部执行 migrate + drain，可见性/软删改动立即生效；
 *   - `sensitive_docs` 永不进入 life_fts，因此绝不会出现在结果中。
 *
 * 契约（详见 docs/v18/search-app.md）：
 *   GET /api/search?q=关键词&types=transactions,todos&limit=10
 *   400 { error: 'invalid_query', message }   q 缺失/非字符串/trim 后为空
 *   200 {
 *     query, total, items: [{ entityType, entityTypeLabel, entityId, title, snippet, date, target }],
 *     availableTypes: [{ type, label }]
 *   }
 */
import type { FastifyInstance } from 'fastify';
import { getDb } from '../db/index.js';
import { FTS_ENTITY_LABELS, FTS_ENTITY_TYPES, searchFts, type FtsSearchHit } from '../db/fts.js';
import { HttpError } from '../lib/sync.js';
import { parseDomainList, searchWithContent, SEARCH_TIME_RANGES, type SearchTimeRange } from '../lib/search-providers.js';
import { buildSourceCardsFromHits, buildVerificationGuidance } from '../lib/source-cards.js';
import { getSearxngRegistryState } from '../lib/source-registry.js';
import { featureDisabledMessage, isFeatureEnabledForMember } from '../lib/feature-experiments.js';

export type FtsEntityType = (typeof FTS_ENTITY_TYPES)[number];

/** 实体类型 → App 目标页标识（App 端 GlobalSearchPage 按此 decide 跳转目标）。 */
export const SEARCH_TARGETS: Record<FtsEntityType, string> = {
  transactions: 'transactions',
  todos: 'todos',
  homework: 'homework',
  trips: 'trips',
  assets: 'assets',
  pantry_items: 'pantry',
  recipes: 'recipes',
  shopping_items: 'shopping',
  family_messages: 'family_chat',
  price_alerts: 'price_alerts',
  price_records: 'price_records',
  asset_documents: 'asset_documents',
};

export const SEARCH_DEFAULT_LIMIT = 10;
export const SEARCH_MIN_LIMIT = 1;
export const SEARCH_MAX_LIMIT = 20;

export type SearchResultItem = {
  entityType: string;
  entityTypeLabel: string;
  entityId: string;
  title: string;
  snippet: string;
  date: string | null;
  target: string;
};

export type SearchAvailableType = { type: string; label: string };

export type SearchResponse = {
  query: string;
  total: number;
  items: SearchResultItem[];
  availableTypes: SearchAvailableType[];
};

const AVAILABLE_TYPES: SearchAvailableType[] = FTS_ENTITY_TYPES.map((type) => ({
  type,
  label: (FTS_ENTITY_LABELS as Record<string, string>)[type] ?? type,
}));

function isKnownType(value: string): value is FtsEntityType {
  return (FTS_ENTITY_TYPES as readonly string[]).includes(value);
}

/** 把 query 原始值收敛成字符串数组（重复参数 / 逗号分隔都兼容）。 */
function rawToStrings(raw: unknown): string[] {
  if (typeof raw === 'string') return [raw];
  if (Array.isArray(raw)) {
    return raw.filter((v): v is string => typeof v === 'string');
  }
  return [];
}

/** 解析 q：缺失、非字符串、trim 后为空 → 400 invalid_query。 */
export function parseSearchQuery(raw: unknown): string {
  if (typeof raw !== 'string') {
    throw new HttpError(400, 'invalid_query', '缺少搜索关键词 q');
  }
  const q = raw.trim();
  if (q === '') {
    throw new HttpError(400, 'invalid_query', '搜索关键词 q 不能为空');
  }
  return q;
}

/** 解析 types：逗号分隔、白名单外忽略、去重；无任何合法类型 → 不过滤（undefined）。 */
export function parseSearchTypes(raw: unknown): FtsEntityType[] | undefined {
  const tokens = rawToStrings(raw)
    .flatMap((s) => s.split(','))
    .map((s) => s.trim())
    .filter((s) => s !== '');
  const valid: FtsEntityType[] = [];
  for (const t of tokens) {
    if (isKnownType(t) && !valid.includes(t)) valid.push(t);
  }
  return valid.length > 0 ? valid : undefined;
}

/** 解析 limit：默认 10，整数夹在 1..20；非法/缺失回退默认值。 */
export function parseSearchLimit(raw: unknown): number {
  if (raw === undefined || raw === null || raw === '') return SEARCH_DEFAULT_LIMIT;
  const first = Array.isArray(raw) ? raw[0] : raw;
  if (typeof first !== 'string' && typeof first !== 'number') return SEARCH_DEFAULT_LIMIT;
  const n = Number(first);
  if (!Number.isFinite(n)) return SEARCH_DEFAULT_LIMIT;
  const floored = Math.floor(n);
  return Math.max(SEARCH_MIN_LIMIT, Math.min(SEARCH_MAX_LIMIT, floored));
}

function cleanSnippet(s: string): string {
  return s.replace(/\s+/g, ' ').trim();
}

/** FtsSearchHit → App 契约 item。 */
export function toSearchResultItem(hit: FtsSearchHit): SearchResultItem {
  const type = hit.entity_type;
  return {
    entityType: type,
    entityTypeLabel: (FTS_ENTITY_LABELS as Record<string, string>)[type] ?? type,
    entityId: hit.entity_id,
    title: hit.title,
    snippet: cleanSnippet(hit.snippet ?? ''),
    date: hit.occurred_date ?? null,
    target: isKnownType(type) ? SEARCH_TARGETS[type] : 'unknown',
  };
}

export function registerSearchRoutes(app: FastifyInstance): void {
  app.get('/api/search', async (req) => {
    const query = (req.query ?? {}) as Record<string, unknown>;
    const q = parseSearchQuery(query['q']);
    const types = parseSearchTypes(query['types']);
    const limit = parseSearchLimit(query['limit']);

    const hits = searchFts(getDb(), req.member.id, q, types, limit);
    const items = hits.map(toSearchResultItem);
    const response: SearchResponse = {
      query: q,
      total: items.length,
      items,
      availableTypes: AVAILABLE_TYPES,
    };
    return response;
  });

  /**
   * §10.2 S1/S5：联网搜索来源卡（GET /api/search/web）。
   * 支持 time_range（day/week/month/year）、domain_allow/domain_deny、extract=1（可选正文提取）；
   * SearXNG 优先（注册表可停用），失败降级现有引擎；提取失败保留原结果并标 summary_only；敏感领域缺可靠证据时给如何核实指引。
   */
  app.get('/api/search/web', async (req) => {
    const query = (req.query ?? {}) as Record<string, unknown>;
    const q = parseSearchQuery(query['q']);
    const rawLimit = typeof query['limit'] === 'string' ? Number(query['limit']) : SEARCH_DEFAULT_LIMIT;
    const limit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(10, Math.floor(rawLimit))) : 5;
    const trRaw = typeof query['time_range'] === 'string' ? query['time_range'].trim() : '';
    let timeRange: SearchTimeRange | null = null;
    if (trRaw) {
      if (!(SEARCH_TIME_RANGES as readonly string[]).includes(trRaw)) {
        throw new HttpError(400, 'invalid_time_range', `time_range 只能是 ${SEARCH_TIME_RANGES.join('/')}`);
      }
      timeRange = trRaw as SearchTimeRange;
    }
    const domainAllow = typeof query['domain_allow'] === 'string' ? parseDomainList(query['domain_allow']) : undefined;
    const domainDeny = typeof query['domain_deny'] === 'string' ? parseDomainList(query['domain_deny']) : undefined;
    const extract = query['extract'] === '1' || query['extract'] === 'true';
    const db = getDb();
    // §10.6 功能实验 search.external：未对当前成员开放时不发起任何外部搜索请求
    if (!isFeatureEnabledForMember(db, 'search.external', req.member.id)) {
      return {
        query: q,
        total: 0,
        items: [],
        degraded: true,
        skipped: true,
        reason: 'feature_disabled',
        feature_id: 'search.external',
        message: featureDisabledMessage('search.external'),
        providers: [],
        provider_errors: [],
        time_range: timeRange,
        extraction: null,
        notes: [],
        guidance: [],
      };
    }
    const reg = getSearxngRegistryState(db);
    const disabledProviders = reg.present && !reg.enabled ? ['searxng'] : [];
    const result = await searchWithContent(q, {
      limit,
      timeRange,
      ...(domainAllow ? { domainAllow } : {}),
      ...(domainDeny ? { domainDeny } : {}),
      disabledProviders,
      ...(reg.url ? { config: { searxngUrl: reg.url } } : {}),
      extract,
    });
    const cards = buildSourceCardsFromHits(result.hits as Array<{
      title: string;
      url: string;
      snippet?: string;
      source?: string;
      published_at?: string | null;
      provider?: string;
      summary_only?: boolean;
      extracted_text?: string;
    }>);
    const guidance = buildVerificationGuidance(q, cards);
    return {
      query: q,
      total: cards.length,
      items: cards,
      degraded: result.degraded,
      providers: result.providers,
      provider_errors: result.provider_errors,
      time_range: timeRange,
      extraction: result.extraction,
      notes: result.notes,
      guidance,
    };
  });
}
