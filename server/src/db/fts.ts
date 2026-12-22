/**
 * LifeOS v1.8 · 服务端统一 FTS5 索引（`life_fts`）
 *
 * 设计：
 *  - `life_fts` 是 FTS5 虚表（unicode61 tokenizer）。中文没有空格，直接用 unicode61 会把整段中文
 *    当成一个 token，因此写入前由 JS 做 2-gram 预处理（`bigramText`）：`今天餐饮支出` →
 *    `今天 天餐 餐饮 饮支 支出`；查询串同样转 2-gram 并以 FTS5 短语（相邻 token 序列）匹配，
 *    所以 ≥2 字的任意中文子串/词组都能命中；英文/数字按词小写后原样入库。
 *    单字中文查询无法用 2-gram 命中 → 退化为对 `title_text/body_text` 的 LIKE 子串匹配。
 *  - 同步：在每张被索引的表上建 AFTER INSERT/UPDATE/DELETE 触发器，只把 `(entity_type, entity_id)`
 *    写入 `life_fts_dirty` 队列（触发器里不做 bigram，JSON 也不好解）。`searchFts`/`rebuildFtsIndex`
 *    前调用 `drainFtsQueue` 按源表当前行重建对应 FTS 行 —— 新建/更新/软删除/可见性收窄
 *    （如 trips.visibility family→self）在下一次搜索前立即生效，不依赖各业务写入路径显式调用。
 *  - 安全：`sensitive_docs` 永远不在 SOURCES 注册表里（没有 mapper、没有触发器、rebuild 不扫描），
 *    其正文不可能进入 `life_fts`。大多数实体表没有 visibility 列：按各表既有口径推导
 *    （transactions.is_shared=1 → family，否则 self；todos/homework owner_id NULL → family；
 *    trips.visibility；家庭共享表 → family）。查询时强制 `visibility='family' OR owner_id=?`。
 */
import type { getDb } from './index.js';

type Db = ReturnType<typeof getDb>;

export type FtsVisibility = 'family' | 'self';

export type FtsRecord = {
  entity_type: string;
  entity_id: string;
  owner_id: string | null;
  visibility: FtsVisibility;
  title: string;
  body: string;
  occurred_date: string | null;
};

export type FtsSearchHit = {
  entity_type: string;
  entity_id: string;
  title: string;
  snippet: string;
  occurred_date: string | null;
  visibility: FtsVisibility;
  owner_id: string | null;
  rank: number;
};

/** 允许被 `entity_types` 过滤 / 展示的类型（顺序即展示顺序） */
export const FTS_ENTITY_TYPES = [
  'transactions',
  'todos',
  'homework',
  'trips',
  'assets',
  'pantry_items',
  'recipes',
  'shopping_items',
  'family_messages',
  'price_alerts',
  'price_records',
  'asset_documents',
] as const;

export const FTS_ENTITY_LABELS: Record<string, string> = {
  transactions: '账单',
  todos: '待办',
  homework: '作业',
  trips: '行程',
  assets: '资产',
  pantry_items: '冰箱库存',
  recipes: '菜谱',
  shopping_items: '购物清单',
  family_messages: '家庭消息',
  price_alerts: '价格提醒',
  price_records: '价格记录',
  asset_documents: '资产票据',
};

type Row = Record<string, unknown>;

const s = (v: unknown): string => (typeof v === 'string' ? v : typeof v === 'number' ? String(v) : '');
const str = (v: unknown): string | null => {
  const t = s(v).trim();
  return t ? t : null;
};
const joinBody = (...parts: Array<string | null | undefined>): string =>
  parts.filter((p): p is string => typeof p === 'string' && p.trim() !== '').join(' ');

/** 北京时间日期（YYYY-MM-DD）；ISO UTC 字符串按 +8 小时换算，纯日期原样返回 */
export function beijingDateOf(v: unknown): string | null {
  const raw = str(v);
  if (!raw) return null;
  if (/^\d{4}-\d{2}-\d{2}/.test(raw) && raw.length <= 10) return raw.slice(0, 10);
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) return /^\d{4}-\d{2}-\d{2}/.test(raw) ? raw.slice(0, 10) : null;
  return new Date(ms + 8 * 3_600_000).toISOString().slice(0, 10);
}

const CJK_RE = /[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]/;
const RUN_RE = /[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+|[a-z0-9]+/g;

/**
 * 中文 2-gram + 英文/数字整词 预处理（小写）。
 * "今天餐饮支出 28" → "今天 天餐 餐饮 饮支 支出 28"
 */
export function bigramText(input: string): string {
  const text = (input ?? '').toLowerCase();
  const out: string[] = [];
  RUN_RE.lastIndex = 0;
  let m: RegExpExecArray | null;
  while ((m = RUN_RE.exec(text))) {
    const run = m[0];
    if (CJK_RE.test(run[0] ?? '')) {
      if (run.length === 1) {
        // 单字也落库（只影响单字查询；多字查询以短语匹配，不会误配单字 token）
        out.push(run);
        continue;
      }
      for (let i = 0; i < run.length - 1; i++) out.push(run.slice(i, i + 2));
    } else {
      out.push(run);
    }
  }
  return out.join(' ');
}

/** 把用户查询转成 FTS5 MATCH 表达式；没有任何可索引 token 时返回 null（走 LIKE 退化路径） */
export function buildFtsMatchQuery(query: string): string | null {
  const text = (query ?? '').toLowerCase();
  const parts: string[] = [];
  RUN_RE.lastIndex = 0;
  let m: RegExpExecArray | null;
  while ((m = RUN_RE.exec(text))) {
    const run = m[0];
    if (CJK_RE.test(run[0] ?? '')) {
      if (run.length < 2) continue; // 单字中文不参与 FTS 短语匹配（否则必然 0 命中）
      const grams: string[] = [];
      for (let i = 0; i < run.length - 1; i++) grams.push(run.slice(i, i + 2));
      parts.push(`"${grams.join(' ')}"`);
    } else if (run.length >= 1) {
      parts.push(`"${run}"`);
    }
  }
  return parts.length > 0 ? parts.join(' AND ') : null;
}

/* ------------------------------------------------------------------------- */
/* 源表注册表（sensitive_docs 绝不在此列）                                      */
/* ------------------------------------------------------------------------- */

type SourceDef = {
  type: string;
  table: string;
  /** 可选表：不存在则跳过（如 price_records 由其他版本/迁移创建时自动纳入） */
  optional?: boolean;
  map: (row: Row) => FtsRecord;
};

const assetTitle = (r: Row): string => joinBody(str(r.name), str(r.category));

const SOURCES: readonly SourceDef[] = [
  {
    type: 'transactions',
    table: 'transactions',
    map: (r) => {
      const owner = str(r.owner_id);
      const shared = Number(r.is_shared) === 1;
      const category = str(r.category);
      const note = str(r.note);
      const counterparty = str(r.counterparty);
      const typeLabel = r.type === 'income' ? '收入' : '支出';
      const amount = Number(r.amount);
      const title = joinBody(category ?? '账单', counterparty ?? '', amountText(amount));
      return {
        entity_type: 'transactions',
        entity_id: s(r.id),
        owner_id: owner,
        visibility: shared ? 'family' : 'self',
        title,
        body: joinBody(typeLabel, category, note, counterparty, `金额 ${amountText(amount)} 元`, str(r.kind) === 'transfer' ? '内部划转' : ''),
        occurred_date: beijingDateOf(r.occurred_at),
      };
    },
  },
  {
    type: 'todos',
    table: 'todos',
    map: (r) => {
      const owner = str(r.owner_id);
      const title = str(r.title) ?? '待办';
      return {
        entity_type: 'todos',
        entity_id: s(r.id),
        owner_id: owner,
        visibility: owner ? 'self' : 'family',
        title,
        body: joinBody(title, str(r.due_date) ? `截止 ${str(r.due_date)}` : '', Number(r.is_completed) === 1 ? '已完成' : '未完成'),
        occurred_date: beijingDateOf(r.due_date ?? r.created_at),
      };
    },
  },
  {
    type: 'homework',
    table: 'homework',
    map: (r) => {
      const owner = str(r.owner_id);
      const title = str(r.title) ?? '作业';
      return {
        entity_type: 'homework',
        entity_id: s(r.id),
        owner_id: owner,
        visibility: owner ? 'self' : 'family',
        title,
        body: joinBody(title, str(r.description), str(r.due_date) ? `截止 ${str(r.due_date)}` : '', submitLabel(r.submit_status)),
        occurred_date: beijingDateOf(r.due_date ?? r.created_at),
      };
    },
  },
  {
    type: 'trips',
    table: 'trips',
    map: (r) => {
      const owner = str(r.owner_id);
      const vis: FtsVisibility = r.visibility === 'self' ? 'self' : 'family';
      const place = joinBody(str(r.country), str(r.province), str(r.city_name));
      return {
        entity_type: 'trips',
        entity_id: s(r.id),
        owner_id: owner,
        // 私密行程只对 owner 可见；无主的历史家庭行程仍为 family
        visibility: vis === 'self' && owner ? 'self' : 'family',
        title: place || '行程',
        body: joinBody(place, str(r.notes), str(r.start_date) ? `出发 ${str(r.start_date)}` : ''),
        occurred_date: beijingDateOf(r.start_date ?? r.created_at),
      };
    },
  },
  {
    type: 'assets',
    table: 'assets',
    map: (r) => ({
      entity_type: 'assets',
      entity_id: s(r.id),
      owner_id: null,
      visibility: 'family' as const,
      title: str(r.name) ?? '资产',
      body: joinBody(str(r.name), str(r.warranty_notes), str(r.status) === 'retired' ? '已退役' : str(r.status) === 'sold' ? '已出售' : '使用中'),
      occurred_date: beijingDateOf(r.purchase_date),
    }),
  },
  {
    type: 'pantry_items',
    table: 'pantry_items',
    map: (r) => ({
      entity_type: 'pantry_items',
      entity_id: s(r.id),
      owner_id: str(r.owner_id),
      visibility: 'family' as const,
      title: str(r.name) ?? '食材',
      body: joinBody(str(r.name), str(r.category), str(r.location), str(r.note), str(r.qty) ? `数量 ${str(r.qty)}` : '', str(r.expiry_date) ? `到期 ${str(r.expiry_date)}` : ''),
      occurred_date: beijingDateOf(r.expiry_date ?? r.created_at),
    }),
  },
  {
    type: 'recipes',
    table: 'recipes',
    map: (r) => {
      const ings = parseIngredientNames(r.ingredients_json);
      return {
        entity_type: 'recipes',
        entity_id: s(r.id),
        owner_id: str(r.owner_id),
        visibility: 'family' as const,
        title: str(r.name) ?? '菜谱',
        body: joinBody(str(r.name), str(r.category), str(r.notes), ings.length ? `食材 ${ings.join('、')}` : '', str(r.steps)),
        occurred_date: beijingDateOf(r.created_at),
      };
    },
  },
  {
    type: 'shopping_items',
    table: 'shopping_items',
    map: (r) => ({
      entity_type: 'shopping_items',
      entity_id: s(r.id),
      owner_id: str(r.owner_id),
      visibility: 'family' as const,
      title: str(r.title) ?? '购物项',
      body: joinBody(str(r.title), str(r.qty) ? `数量 ${str(r.qty)}` : '', Number(r.is_done) === 1 ? '已购买' : '待购买'),
      occurred_date: beijingDateOf(r.created_at),
    }),
  },
  {
    type: 'family_messages',
    table: 'family_messages',
    map: (r) => ({
      entity_type: 'family_messages',
      entity_id: s(r.id),
      owner_id: str(r.owner_id),
      visibility: 'family' as const,
      title: joinBody(str(r.author_name) ?? '家人', '的消息'),
      body: str(r.content) ?? '',
      occurred_date: beijingDateOf(r.created_at),
    }),
  },
  {
    type: 'price_alerts',
    table: 'price_alerts',
    map: (r) => ({
      entity_type: 'price_alerts',
      entity_id: s(r.id),
      owner_id: str(r.owner_id),
      // price_alerts 是「本人私有」提醒（schema 注释），仅 owner 可搜
      visibility: 'self' as const,
      title: str(r.title) ?? '价格提醒',
      body: joinBody(str(r.title), str(r.message), r.price != null ? `现价 ${s(r.price)} 元` : '', r.target_price != null ? `目标价 ${s(r.target_price)} 元` : ''),
      occurred_date: beijingDateOf(r.created_at),
    }),
  },
  {
    // 可选表：当前 schema 无 price_records；若后续迁移创建，按列名自适应纳入（默认 owner 私有）
    type: 'price_records',
    table: 'price_records',
    optional: true,
    map: (r) => {
      const owner = str(r.owner_id);
      const title = str(r.title) ?? str(r.name) ?? str(r.item_name) ?? str(r.product_name) ?? '价格记录';
      const price = r.price ?? r.unit_price ?? r.amount ?? r.current_price;
      const rawVis = r.visibility;
      const vis: FtsVisibility = rawVis === 'family' || rawVis === 'self' ? rawVis : owner ? 'self' : 'family';
      return {
        entity_type: 'price_records',
        entity_id: s(r.id),
        owner_id: owner,
        visibility: vis,
        title,
        body: joinBody(title, str(r.note), str(r.unit), str(r.store) ?? str(r.merchant) ?? str(r.channel), price != null ? `价格 ${s(price)}` : ''),
        occurred_date: beijingDateOf(r.recorded_at ?? r.observed_at ?? r.created_at),
      };
    },
  },
  {
    // v2.0 资产票据（发票/说明书/保修/维修单）：title + ocr_summary 可搜，按 owner_id + visibility 过滤；
    // sensitive_docs 仍绝不进入索引。
    type: 'asset_documents',
    table: 'asset_documents',
    map: (r) => {
      const owner = str(r.owner_id);
      const vis: FtsVisibility = r.visibility === 'self' ? 'self' : 'family';
      const title = str(r.title) ?? '资产票据';
      return {
        entity_type: 'asset_documents',
        entity_id: s(r.id),
        owner_id: owner,
        visibility: vis === 'self' && owner ? 'self' : 'family',
        title,
        body: joinBody(title, str(r.ocr_summary), str(r.doc_type)),
        occurred_date: beijingDateOf(r.created_at),
      };
    },
  },
];

const SOURCE_BY_TYPE = new Map(SOURCES.map((d) => [d.type, d]));

function amountText(n: number): string {
  return Number.isFinite(n) ? n.toFixed(2) : '';
}
function submitLabel(v: unknown): string {
  return v === 'submitted' ? '已提交' : v === 'graded' ? '已批改' : '待提交';
}
function parseIngredientNames(raw: unknown): string[] {
  if (typeof raw !== 'string' || !raw.trim()) return [];
  try {
    const arr = JSON.parse(raw);
    if (!Array.isArray(arr)) return [];
    return arr
      .map((it) => (it && typeof it === 'object' ? str((it as Row).name) : str(it)))
      .filter((x): x is string => !!x)
      .slice(0, 40);
  } catch {
    return [];
  }
}

/* ------------------------------------------------------------------------- */
/* Schema / 触发器                                                             */
/* ------------------------------------------------------------------------- */

function tableExists(db: Db, name: string): boolean {
  return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?").get(name);
}

function triggerExists(db: Db, name: string): boolean {
  return !!db.prepare("SELECT 1 FROM sqlite_master WHERE type='trigger' AND name=?").get(name);
}

const FTS_DDL = `CREATE VIRTUAL TABLE IF NOT EXISTS life_fts USING fts5(
  entity_type UNINDEXED,
  entity_id UNINDEXED,
  owner_id UNINDEXED,
  visibility UNINDEXED,
  occurred_date UNINDEXED,
  title_text UNINDEXED,
  body_text UNINDEXED,
  title,
  body_bigram,
  tokenize = 'unicode61 remove_diacritics 0'
)`;

const DIRTY_DDL = `CREATE TABLE IF NOT EXISTS life_fts_dirty (
  entity_type TEXT NOT NULL,
  entity_id   TEXT NOT NULL,
  PRIMARY KEY (entity_type, entity_id)
)`;

function ensureSchema(db: Db): { createdFts: boolean; addedTriggers: boolean; addedSource: boolean } {
  const ftsExisted = tableExists(db, 'life_fts');
  db.exec(DIRTY_DDL);
  if (!ftsExisted) db.exec(FTS_DDL);
  let addedTriggers = false;
  let addedSource = false;
  for (const def of SOURCES) {
    if (!tableExists(db, def.table)) continue;
    const t = def.table;
    const base = `life_fts_${t}`;
    const ai = `${base}_ai`;
    const au = `${base}_au`;
    const ad = `${base}_ad`;
    if (!triggerExists(db, ai)) {
      db.exec(
        `CREATE TRIGGER IF NOT EXISTS "${ai}" AFTER INSERT ON "${t}" BEGIN INSERT OR REPLACE INTO life_fts_dirty(entity_type, entity_id) VALUES ('${def.type}', new.id); END`,
      );
      addedTriggers = true;
      addedSource = true;
    }
    if (!triggerExists(db, au)) {
      db.exec(
        `CREATE TRIGGER IF NOT EXISTS "${au}" AFTER UPDATE ON "${t}" BEGIN INSERT OR REPLACE INTO life_fts_dirty(entity_type, entity_id) VALUES ('${def.type}', new.id); END`,
      );
      addedTriggers = true;
      addedSource = true;
    }
    if (!triggerExists(db, ad)) {
      db.exec(
        `CREATE TRIGGER IF NOT EXISTS "${ad}" AFTER DELETE ON "${t}" BEGIN INSERT OR REPLACE INTO life_fts_dirty(entity_type, entity_id) VALUES ('${def.type}', old.id); END`,
      );
      addedTriggers = true;
      addedSource = true;
    }
  }
  return { createdFts: !ftsExisted, addedTriggers, addedSource };
}

/* ------------------------------------------------------------------------- */
/* 写入 / drain                                                               */
/* ------------------------------------------------------------------------- */

const INSERT_FTS = `INSERT INTO life_fts (entity_type, entity_id, owner_id, visibility, occurred_date, title_text, body_text, title, body_bigram)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`;

function insertRecord(db: Db, rec: FtsRecord): void {
  const titleText = (rec.title ?? '').trim();
  const bodyText = (rec.body ?? '').trim();
  try {
    db.prepare(INSERT_FTS).run(
      rec.entity_type,
      rec.entity_id,
      rec.owner_id ?? null,
      rec.visibility === 'family' ? 'family' : 'self',
      rec.occurred_date ?? null,
      titleText,
      bodyText,
      bigramText(titleText),
      bigramText(`${titleText} ${bodyText}`),
    );
  } catch {
    // 单条写入失败（如 FTS5 不可用）不阻断业务写入；索引缺失只会导致搜不到，不会越权
  }
}

/** 处理 dirty 队列：逐条按源表当前状态重建或删除 FTS 行 */
function drainFtsQueue(db: Db): number {
  if (!tableExists(db, 'life_fts_dirty')) return 0;
  let dirty: Array<{ entity_type: string; entity_id: string }>;
  try {
    dirty = db.prepare('SELECT entity_type, entity_id FROM life_fts_dirty ORDER BY rowid LIMIT 5000').all() as Array<{
      entity_type: string;
      entity_id: string;
    }>;
  } catch {
    return 0;
  }
  if (dirty.length === 0) return 0;
  let processed = 0;
  const run = db.transaction((rows: Array<{ entity_type: string; entity_id: string }>) => {
    const del = db.prepare('DELETE FROM life_fts WHERE entity_type=? AND entity_id=?');
    const delDirty = db.prepare('DELETE FROM life_fts_dirty WHERE entity_type=? AND entity_id=?');
    for (const d of rows) {
      del.run(d.entity_type, d.entity_id);
      delDirty.run(d.entity_type, d.entity_id);
      const def = SOURCE_BY_TYPE.get(d.entity_type);
      if (!def || !tableExists(db, def.table)) continue;
      let row: Row | undefined;
      try {
        row = db.prepare(`SELECT * FROM "${def.table}" WHERE id = ?`).get(d.entity_id) as Row | undefined;
      } catch {
        row = undefined;
      }
      if (!row) continue;
      if ('deleted_at' in row && row.deleted_at) continue;
      try {
        const rec = def.map(row);
        if (rec.entity_id) insertRecord(db, rec);
      } catch {
        /* 映射异常：跳过该条 */
      }
      processed++;
    }
  });
  run(dirty);
  return processed;
}

function rebuildInternal(db: Db): void {
  const run = db.transaction(() => {
    db.prepare('DELETE FROM life_fts').run();
    db.prepare('DELETE FROM life_fts_dirty').run();
    for (const def of SOURCES) {
      if (!tableExists(db, def.table)) continue;
      let rows: Row[];
      try {
        rows = db.prepare(`SELECT * FROM "${def.table}"`).all() as Row[];
      } catch {
        continue;
      }
      for (const row of rows) {
        if ('deleted_at' in row && row.deleted_at) continue;
        try {
          const rec = def.map(row);
          if (rec.entity_id) insertRecord(db, rec);
        } catch {
          /* 单行映射异常跳过 */
        }
      }
    }
  });
  run();
}

/* ------------------------------------------------------------------------- */
/* 公共 API                                                                   */
/* ------------------------------------------------------------------------- */

/**
 * 幂等建 `life_fts` / `life_fts_dirty` / 各源表同步触发器。
 * 首次创建（或新纳入一张源表）时自动从现有数据全量回填，旧库升级后无需手工 rebuild。
 */
export function migrateFtsIndex(db: Db): void {
  const res = ensureSchema(db);
  if (res.createdFts || res.addedTriggers) rebuildInternal(db);
}

/** 全量重建索引（清空后按当前源表数据重填） */
export function rebuildFtsIndex(db: Db): void {
  ensureSchema(db);
  rebuildInternal(db);
}

/**
 * 增量维护入口（可选）：对单个实体按源表当前行 upsert/删除；
 * 正常情况下触发器 + 懒 drain 已自动生效，供需要立即同步的写入路径显式调用。
 */
export function upsertFtsEntity(db: Db, entityType: string, entityId: string): void {
  ensureSchema(db);
  db.prepare('INSERT OR REPLACE INTO life_fts_dirty(entity_type, entity_id) VALUES (?, ?)').run(entityType, entityId);
  drainFtsQueue(db);
}

export function removeFtsEntity(db: Db, entityType: string, entityId: string): void {
  ensureSchema(db);
  db.prepare('DELETE FROM life_fts WHERE entity_type=? AND entity_id=?').run(entityType, entityId);
  db.prepare('DELETE FROM life_fts_dirty WHERE entity_type=? AND entity_id=?').run(entityType, entityId);
}

function escapeLike(v: string): string {
  return v.replace(/[\\%_]/g, (c) => `\\${c}`);
}

/**
 * 统一搜索：强制成员可见性过滤 —— 只返回 `visibility='family'` 或 `owner_id = memberId` 的行。
 * @param types 可选实体类型白名单（未知类型被忽略；若传入但全部无效 → 返回空数组）
 */
export function searchFts(
  db: Db,
  memberId: string,
  query: string,
  types?: string[],
  limit?: number,
): FtsSearchHit[] {
  if (typeof memberId !== 'string' || memberId.trim() === '') return [];
  const q = (query ?? '').trim();
  if (!q) return [];
  const member = memberId.trim();
  try {
    migrateFtsIndex(db); // 幂等；旧库/新库都会确保虚表与触发器
    drainFtsQueue(db);
  } catch {
    return [];
  }
  const max = Math.max(1, Math.min(50, Number.isFinite(limit) ? Math.floor(Number(limit)) : 10));
  let typeFilter: string[] | null = null;
  if (Array.isArray(types) && types.length > 0) {
    typeFilter = types.filter((t) => SOURCE_BY_TYPE.has(t));
    if (typeFilter.length === 0) return [];
  }
  const typeSql = typeFilter ? ` AND entity_type IN (${typeFilter.map(() => '?').join(',')})` : '';
  const match = buildFtsMatchQuery(q);
  const likeArg = `%${escapeLike(q.slice(0, 80))}%`;
  const cols = 'entity_type, entity_id, title_text, body_text, occurred_date, visibility, owner_id';
  let rows: Array<Row & { rank?: number }>;
  try {
    if (match) {
      rows = db
        .prepare(
          `SELECT ${cols}, bm25(life_fts, 0, 0, 0, 0, 0, 0, 0, 5.0, 1.0) AS rank
             FROM life_fts
            WHERE life_fts MATCH ? AND (visibility = 'family' OR owner_id = ?)${typeSql}
            ORDER BY rank ASC, occurred_date DESC
            LIMIT ?`,
        )
        .all(match, member, ...(typeFilter ?? []), max) as Array<Row & { rank?: number }>;
    } else {
      rows = db
        .prepare(
          `SELECT ${cols}, 0 AS rank
             FROM life_fts
            WHERE (title_text LIKE ? ESCAPE '\\' OR body_text LIKE ? ESCAPE '\\')
              AND (visibility = 'family' OR owner_id = ?)${typeSql}
            ORDER BY occurred_date DESC
            LIMIT ?`,
        )
        .all(likeArg, likeArg, member, ...(typeFilter ?? []), max) as Array<Row & { rank?: number }>;
    }
  } catch {
    return [];
  }
  return rows.map((r) => {
    const body = s(r.body_text);
    const title = s(r.title_text) || body.slice(0, 40) || '（无标题）';
    return {
      entity_type: s(r.entity_type),
      entity_id: s(r.entity_id),
      title,
      snippet: body.slice(0, 140),
      occurred_date: str(r.occurred_date),
      visibility: r.visibility === 'family' ? ('family' as const) : ('self' as const),
      owner_id: str(r.owner_id),
      rank: typeof r.rank === 'number' ? r.rank : 0,
    };
  });
}

/** 供健康检查/测试观察索引入口：返回两类计数与当前是否可用 */
export function ftsStats(db: Db): { available: boolean; indexed: number; pending: number } {
  try {
    migrateFtsIndex(db);
    const indexed = (db.prepare('SELECT COUNT(*) AS c FROM life_fts').get() as { c: number }).c;
    const pending = (db.prepare('SELECT COUNT(*) AS c FROM life_fts_dirty').get() as { c: number }).c;
    return { available: true, indexed, pending };
  } catch {
    return { available: false, indexed: 0, pending: 0 };
  }
}
