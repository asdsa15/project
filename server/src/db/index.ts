import Database from 'better-sqlite3';
import { mkdirSync, readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { env } from '../config.js';

const here = dirname(fileURLToPath(import.meta.url));

let _db: Database.Database | null = null;

/**
 * daily_briefings 迁移：从「brief_date 全局唯一」升级为「按成员隔离」。
 *  - 新库：schema.sql 已按新结构建表，这里只补建唯一索引；
 *  - 老库：brief_date 是内联 UNIQUE（SQLite 自动生成的 sqlite_autoindex 无法 DROP），
 *    需要在事务里重建表去掉旧唯一约束并保留历史行（owner_id = NULL 作为共享行）；
 *  - 半升级库：逐列补齐可选快照列；最后清理任何命名在 brief_date 上的旧唯一索引。
 */
function migrateDailyBriefings(db: Database.Database): void {
  const readCols = () =>
    db.prepare(`PRAGMA table_info(daily_briefings)`).all() as Array<{ name: string }>;
  let cols = readCols().map((c) => c.name);

  if (!cols.includes('owner_id')) {
    const old = new Set(cols);
    const pick = (name: string) => (old.has(name) ? `"${name}"` : 'NULL');
    db.transaction(() => {
      db.exec(`
        CREATE TABLE daily_briefings_v2 (
          id                TEXT PRIMARY KEY,
          owner_id          TEXT,
          brief_date        TEXT NOT NULL,
          city              TEXT,
          province          TEXT,
          district          TEXT,
          topics_json       TEXT,
          oil_price_json    TEXT,
          ai_deals_json     TEXT,
          news_summary_json TEXT,
          topic_focus_json  TEXT,
          weather_tip       TEXT,
          weather_meta_json TEXT,
          status            TEXT NOT NULL DEFAULT 'ok' CHECK (status IN ('ok','partial','failed')),
          created_at        TEXT NOT NULL,
          updated_at        TEXT NOT NULL,
          deleted_at        TEXT
        )
      `);
      db.exec(`
        INSERT INTO daily_briefings_v2
          (id, owner_id, brief_date, city, province, district, topics_json, oil_price_json,
           ai_deals_json, news_summary_json, topic_focus_json, weather_tip, weather_meta_json, status,
           created_at, updated_at, deleted_at)
        SELECT id, NULL, brief_date, ${pick('city')}, ${pick('province')}, ${pick('district')},
               ${pick('topics_json')}, oil_price_json, ai_deals_json, news_summary_json,
               ${pick('topic_focus_json')}, weather_tip, ${pick('weather_meta_json')}, status, created_at, updated_at, deleted_at
          FROM daily_briefings
      `);
      db.exec(`DROP TABLE daily_briefings`);
      db.exec(`ALTER TABLE daily_briefings_v2 RENAME TO daily_briefings`);
      // 重建表会连同旧索引一起删除，恢复 updated_at 同步索引
      db.exec(`CREATE INDEX IF NOT EXISTS ix_briefings_updated ON daily_briefings(updated_at)`);
    })();
    cols = readCols().map((c) => c.name);
  }

  // 兼容半升级的库：补齐可选列（只 ADD COLUMN，不丢数据）
  const optionalColumns = ['city', 'province', 'district', 'topics_json', 'topic_focus_json'];
  for (const col of optionalColumns) {
    if (!cols.includes(col)) {
      db.exec(`ALTER TABLE daily_briefings ADD COLUMN ${col} TEXT`);
      cols.push(col);
    }
  }

  // 清理旧 brief_date 命名唯一索引（内联 UNIQUE 已在上方重建表时移除）
  const indexes = db
    .prepare(`PRAGMA index_list(daily_briefings)`)
    .all() as Array<{ name: string; unique: number; origin: string }>;
  for (const idx of indexes) {
    if (!idx.unique || idx.origin !== 'c') continue;
    const quoted = `"${idx.name.replace(/"/g, '""')}"`;
    const idxCols = db.prepare(`PRAGMA index_info(${quoted})`).all() as Array<{ name: string }>;
    if (idxCols.length === 1 && idxCols[0]?.name === 'brief_date') {
      db.exec(`DROP INDEX IF EXISTS ${quoted}`);
    }
  }

  // 最终唯一键：同一成员同一天只有一份简报；owner_id 为 NULL 的历史共享行互不冲突
  db.exec(
    `CREATE UNIQUE INDEX IF NOT EXISTS idx_briefings_owner_date ON daily_briefings(owner_id, brief_date)`,
  );
}

/**
 * 新增/更新同步序号（change_seq）迁移：幂等。
 *  - 每个 RESOURCES 业务表新增 change_seq INTEGER NOT NULL DEFAULT 0；
 *  - sync_counter 单行全局计数器，触发器在 INSERT / 任意 UPDATE（含软删除）后自增并回写该行；
 *  - 旧库首次升级时按 (updated_at, rowid) 回填已有行，不删改任何业务数据；
 *  - 重复执行只确保列/索引/触发器存在，不再改动已有 change_seq 与计数器。
 */
const SYNC_TABLES: ReadonlyArray<{ table: string; pk: readonly string[] }> = [
  { table: 'daily_briefings', pk: ['id'] },
  { table: 'transactions', pk: ['id'] },
  { table: 'family_messages', pk: ['id'] },
  { table: 'subscriptions', pk: ['id'] },
  { table: 'assets', pk: ['id'] },
  { table: 'trips', pk: ['id'] },
  { table: 'certificates', pk: ['id'] },
  { table: 'goals', pk: ['id'] },
  { table: 'todos', pk: ['id'] },
  { table: 'daily_metrics', pk: ['owner_id', 'metric_date'] },
  { table: 'weekly_reports', pk: ['id'] },
  { table: 'inbox', pk: ['id'] },
  { table: 'courses', pk: ['id'] },
  { table: 'exams', pk: ['id'] },
  { table: 'budgets', pk: ['id'] },
  { table: 'member_settings', pk: ['owner_id'] },
  { table: 'wishlist_items', pk: ['id'] },
  { table: 'family_events', pk: ['id'] },
  { table: 'shopping_items', pk: ['id'] },
  { table: 'chores', pk: ['id'] },
  { table: 'grades', pk: ['id'] },
  { table: 'medications', pk: ['id'] },
  { table: 'packages', pk: ['id'] },
  // 1.4.9 家庭厨房（全部共享表）
  { table: 'pantry_items', pk: ['id'] },
  { table: 'recipes', pk: ['id'] },
  { table: 'meal_plans', pk: ['id'] },
  { table: 'ingredient_aliases', pk: ['id'] },
  // 1.5.1 记账与协作（周期记账 / 家庭相册 / 专注记录）
  { table: 'recurring_rules', pk: ['id'] },
  { table: 'family_photos', pk: ['id'] },
  { table: 'focus_sessions', pk: ['id'] },
];

function changeSeqTriggerSql(table: string, pk: readonly string[]): string {
  const t = `"${table}"`;
  const base = `trg_${table}_change_seq`;
  const pkMatch = pk.map((c) => `${t}."${c}" = NEW."${c}"`).join(' AND ');
  const pkSelect = pk.map((c) => `"${c}"`).join(', ');
  return `
    DROP TRIGGER IF EXISTS "${base}_ai";
    DROP TRIGGER IF EXISTS "${base}_au";
    CREATE TRIGGER "${base}_ai" AFTER INSERT ON ${t}
    WHEN NEW.change_seq IS NULL OR NEW.change_seq = 0
    BEGIN
      UPDATE sync_counter SET value = value + 1 WHERE id = 1;
      UPDATE ${t} SET change_seq = (SELECT value FROM sync_counter WHERE id = 1)
       WHERE ${pkMatch} AND (change_seq IS NULL OR change_seq = 0);
    END;
    CREATE TRIGGER "${base}_au" AFTER UPDATE ON ${t}
    WHEN NEW.change_seq = OLD.change_seq
    BEGIN
      UPDATE sync_counter SET value = value + 1 WHERE id = 1;
      UPDATE ${t} SET change_seq = (SELECT value FROM sync_counter WHERE id = 1)
       WHERE ${pkMatch};
    END;
    CREATE INDEX IF NOT EXISTS "ix_${table}_change_seq" ON ${t}(change_seq, ${pkSelect});
  `;
}

export function migrateChangeSeq(db: Database.Database): void {
  db.exec(
    `CREATE TABLE IF NOT EXISTS sync_counter (id INTEGER PRIMARY KEY CHECK (id = 1), value INTEGER NOT NULL)`,
  );
  db.exec(`INSERT OR IGNORE INTO sync_counter (id, value) VALUES (1, 0)`);

  db.transaction(() => {
    // 1) 补列（老库可能缺列；新库 schema.sql 已带该列）
    for (const { table } of SYNC_TABLES) {
      const cols = db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>;
      if (!cols.some((c) => c.name === 'change_seq')) {
        db.exec(`ALTER TABLE "${table}" ADD COLUMN change_seq INTEGER NOT NULL DEFAULT 0`);
      }
    }

    // 2) 计数器至少追平所有表当前最大 change_seq（防止显式带序号导入/半升级库回退）
    let maxSeq = (db.prepare(`SELECT value FROM sync_counter WHERE id = 1`).get() as { value: number }).value;
    for (const { table } of SYNC_TABLES) {
      const row = db.prepare(`SELECT IFNULL(MAX(change_seq), 0) AS m FROM "${table}"`).get() as { m: number };
      if (row.m > maxSeq) maxSeq = row.m;
    }
    db.prepare(`UPDATE sync_counter SET value = ? WHERE id = 1`).run(maxSeq);

    // 3) 回填未分配序号的历史行（只处理 change_seq 为空/0 的行，重复执行不会改已有序号）
    let seq = maxSeq;
    let backfilled = 0;
    for (const { table, pk } of SYNC_TABLES) {
      const rows = db
        .prepare(
          `SELECT ${pk.map((c) => `"${c}"`).join(', ')} FROM "${table}" WHERE change_seq IS NULL OR change_seq = 0 ORDER BY updated_at ASC, rowid ASC`,
        )
        .all() as Array<Record<string, unknown>>;
      if (rows.length === 0) continue;
      const stmt = db.prepare(
        `UPDATE "${table}" SET change_seq = ? WHERE ${pk.map((c) => `"${c}" = ?`).join(' AND ')} AND (change_seq IS NULL OR change_seq = 0)`,
      );
      for (const row of rows) {
        seq += 1;
        stmt.run(seq, ...pk.map((c) => row[c]));
        backfilled += 1;
      }
    }
    if (seq > maxSeq) db.prepare(`UPDATE sync_counter SET value = ? WHERE id = 1`).run(seq);

    // 4) 触发器与 keyset 索引（每次重建触发器定义，保证半升级库也能获得完整触发器）
    for (const { table, pk } of SYNC_TABLES) {
      db.exec(changeSeqTriggerSql(table, pk));
    }
    return backfilled;
  })();
}

/**
 * transactions 迁移：新增 split_json，并把 source CHECK 放宽为
 * ('manual','auto_notification','recurring','import')。幂等，三态：
 *  - 新库：schema.sql 已带列与新 CHECK → no-op；
 *  - 旧库：无 split_json 且旧 CHECK → 重建表并复制全部历史行（split_json 置 NULL）；
 *  - 半升级库：已有 split_json 但旧 CHECK → 重建表补宽 CHECK。
 * 重建时保留 change_seq 原值，恢复全部 transactions 索引。须在 migrateChangeSeq 之前调用：
 * DROP TABLE 会连带删除旧索引与触发器，随后由 migrateChangeSeq 按 SYNC_TABLES 统一重建触发器。
 */
export function migrateTransactions(db: Database.Database): void {
  const row = db
    .prepare(`SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'transactions'`)
    .get() as { sql?: string } | undefined;
  if (!row) return; // 最小测试库没有 transactions：不强行建表
  const cols = db.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name: string }>;
  const hasSplit = cols.some((c) => c.name === 'split_json');
  const sql = row.sql ?? '';
  const check = sql.match(/source\s+TEXT[^,]*?CHECK\s*\(\s*source\s+IN\s*\(([^)]*)\)\s*\)/i);
  const newCheck = check ? ["'recurring'", "'import'"].every((v) => check[1]!.includes(v)) : true;
  if (hasSplit && newCheck) return;

  // 早期库可能缺列：可空列补 NULL；带默认值的 NOT NULL 列补默认值；change_seq 缺列补 0（不能写 NULL）
  const pick = (name: string, fallback = 'NULL') => (cols.some((c) => c.name === name) ? `"${name}"` : fallback);
  db.transaction(() => {
    db.exec(`DROP TABLE IF EXISTS transactions_new`);
    db.exec(`
      CREATE TABLE transactions_new (
        id              TEXT PRIMARY KEY,
        owner_id        TEXT NOT NULL REFERENCES members(id),
        amount          REAL NOT NULL,
        type            TEXT NOT NULL CHECK (type IN ('expense','income')),
        category        TEXT,
        trip_id         TEXT REFERENCES trips(id) ON DELETE SET NULL,
        source          TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','auto_notification','recurring','import')),
        dedup_hash      TEXT,
        confirm_status  TEXT NOT NULL DEFAULT 'confirmed' CHECK (confirm_status IN ('pending','confirmed')),
        note            TEXT,
        split_json      TEXT,
        occurred_at     TEXT NOT NULL,
        created_at      TEXT NOT NULL,
        updated_at      TEXT NOT NULL,
        deleted_at      TEXT,
        change_seq      INTEGER NOT NULL DEFAULT 0
      )
    `);
    db.exec(`
      INSERT INTO transactions_new
        (id, owner_id, amount, type, category, trip_id, source, dedup_hash, confirm_status, note,
         split_json, occurred_at, created_at, updated_at, deleted_at, change_seq)
      SELECT id, owner_id, amount, type, ${pick('category')}, ${pick('trip_id')}, ${pick('source', "'manual'")},
             ${pick('dedup_hash')}, ${pick('confirm_status', "'confirmed'")}, ${pick('note')},
             ${hasSplit ? '"split_json"' : 'NULL'}, occurred_at, created_at, updated_at, ${pick('deleted_at')},
             ${pick('change_seq', '0')}
        FROM transactions
    `);
    db.exec(`DROP TABLE transactions`);
    db.exec(`ALTER TABLE transactions_new RENAME TO transactions`);
    // 重建表会连同旧索引一起删除：恢复 schema.sql 中 transactions 的全部索引
    db.exec(
      `CREATE UNIQUE INDEX IF NOT EXISTS ux_transactions_dedup ON transactions(dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL`,
    );
    db.exec(`CREATE INDEX IF NOT EXISTS ix_transactions_updated ON transactions(updated_at)`);
  })();
}

export function getDb(): Database.Database {
  if (_db) return _db;

  const dbPath = resolve(env.DB_PATH);
  mkdirSync(dirname(dbPath), { recursive: true });

  const db = new Database(dbPath);
  // WAL 让读不阻塞写，家庭低频场景完全够用
  db.pragma('journal_mode = WAL');
  db.pragma('foreign_keys = ON');
  db.pragma('synchronous = NORMAL');
  db.pragma('busy_timeout = 5000');

  const schema = readFileSync(resolve(here, 'schema.sql'), 'utf8');
  db.exec(schema);

  // 幂等列迁移：兼容已存在的旧库升级
  const msgCols = db.prepare(`PRAGMA table_info(family_messages)`).all() as Array<{ name: string }>;
  if (!msgCols.some((c) => c.name === 'image_url')) {
    db.exec(`ALTER TABLE family_messages ADD COLUMN image_url TEXT`);
  }
  const todoCols = db.prepare(`PRAGMA table_info(todos)`).all() as Array<{ name: string }>;
  if (!todoCols.some((c) => c.name === 'course_id')) {
    db.exec(`ALTER TABLE todos ADD COLUMN course_id TEXT`);
  }
  if (!todoCols.some((c) => c.name === 'assignee_id')) {
    db.exec(`ALTER TABLE todos ADD COLUMN assignee_id TEXT REFERENCES members(id) ON DELETE SET NULL`);
  }
  const memberCols = db.prepare(`PRAGMA table_info(members)`).all() as Array<{ name: string }>;
  if (!memberCols.some((c) => c.name === 'last_seen_at')) {
    db.exec(`ALTER TABLE members ADD COLUMN last_seen_at TEXT`);
  }
  const inboxCols = db.prepare(`PRAGMA table_info(inbox)`).all() as Array<{ name: string }>;
  if (!inboxCols.some((c) => c.name === 'image_url')) {
    db.exec(`ALTER TABLE inbox ADD COLUMN image_url TEXT`);
  }
  if (!inboxCols.some((c) => c.name === 'url')) {
    db.exec(`ALTER TABLE inbox ADD COLUMN url TEXT`);
  }

  if (!(db.prepare('PRAGMA table_info(medications)').all() as {name:string}[]).some(c=>c.name==='taken_slots_json')) {
    db.exec('ALTER TABLE medications ADD COLUMN taken_slots_json TEXT');
  }
  migrateDailyBriefings(db);
  migrateExtraColumns(db);
  migrateTransactions(db);
  migrateChangeSeq(db);

  _db = db;
  return db;
}

/** 追加列迁移（todos.completed_at / daily_briefings.weather_meta_json）；幂等，须在 daily_briefings 重建之后执行。 */
export function migrateExtraColumns(db: Database.Database): void {
  // ai_actions：AI 动作证据链表（旧库幂等建表 + 索引）
  db.exec(`
    CREATE TABLE IF NOT EXISTS ai_actions (
      id TEXT PRIMARY KEY,
      member_id TEXT NOT NULL,
      conversation_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      type TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      original_text TEXT NOT NULL DEFAULT '',
      user_tz TEXT NOT NULL DEFAULT 'Asia/Shanghai',
      generated_at TEXT NOT NULL,
      modified_json TEXT,
      status TEXT NOT NULL DEFAULT 'proposed',
      receipt_json TEXT,
      result_id TEXT,
      committed_at TEXT,
      undone_at TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_ai_actions_member ON ai_actions(member_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_ai_actions_message ON ai_actions(message_id);
  `);
  // 1.4.7：成员个人大模型配置（BYOK，API Key 仅存 AES-256-GCM 密文）
  db.exec(`
    CREATE TABLE IF NOT EXISTS member_llm_configs (
      member_id      TEXT PRIMARY KEY REFERENCES members(id),
      api_key_cipher TEXT,
      base_url       TEXT,
      model          TEXT,
      created_at     TEXT NOT NULL,
      updated_at     TEXT NOT NULL
    );
  `);
  const todoCompletedCols = db.prepare(`PRAGMA table_info(todos)`).all() as Array<{ name: string }>;
  if (!todoCompletedCols.some((c) => c.name === 'completed_at')) {
    db.exec(`ALTER TABLE todos ADD COLUMN completed_at TEXT`);
  }
  const briefingMetaCols = db.prepare(`PRAGMA table_info(daily_briefings)`).all() as Array<{ name: string }>;
  if (!briefingMetaCols.some((c) => c.name === 'weather_meta_json')) {
    db.exec(`ALTER TABLE daily_briefings ADD COLUMN weather_meta_json TEXT`);
  }
  // ai_messages（1.4.4 多模态 + Context Gateway）：旧库幂等补列。
  //   images_json       —— user 消息的图片引用数组 JSON（/api/uploads/...，不存 base64）
  //   data_domains_json —— assistant 消息本轮命中的数据域 LifeDomainInfo[] JSON
  // 最小测试库可能没有 ai_messages，缺表/缺列时跳过即可（读取侧另有旧列回退）。
  try {
    const aiMessageCols = db.prepare(`PRAGMA table_info(ai_messages)`).all() as Array<{ name?: string }>;
    if (!aiMessageCols.some((c) => c.name === 'images_json')) {
      db.exec(`ALTER TABLE ai_messages ADD COLUMN images_json TEXT`);
    }
    if (!aiMessageCols.some((c) => c.name === 'data_domains_json')) {
      db.exec(`ALTER TABLE ai_messages ADD COLUMN data_domains_json TEXT`);
    }
    // 1.4.7：消息功能域 chat / plan（旧消息默认归入 chat）
    if (!aiMessageCols.some((c) => c.name === 'feature')) {
      db.exec(`ALTER TABLE ai_messages ADD COLUMN feature TEXT NOT NULL DEFAULT 'chat'`);
    }
  } catch {
    // 旧库/最小测试库缺 ai_messages 表：留给 schema.sql 新建时直接带列
  }
  // 1.4.6 地区/足迹：成员设置补省/区县，旅行足迹补照片 JSON 数组。旧库幂等补列；缺表的最小测试库跳过。
  try {
    const memberSettingCols = db.prepare(`PRAGMA table_info(member_settings)`).all() as Array<{ name?: string }>;
    if (memberSettingCols.length > 0) {
      if (!memberSettingCols.some((c) => c.name === 'weather_province')) {
        db.exec(`ALTER TABLE member_settings ADD COLUMN weather_province TEXT`);
      }
      if (!memberSettingCols.some((c) => c.name === 'weather_district')) {
        db.exec(`ALTER TABLE member_settings ADD COLUMN weather_district TEXT`);
      }
    }
    const tripCols = db.prepare(`PRAGMA table_info(trips)`).all() as Array<{ name?: string }>;
    if (tripCols.length > 0 && !tripCols.some((c) => c.name === 'photo_urls_json')) {
      db.exec(`ALTER TABLE trips ADD COLUMN photo_urls_json TEXT`);
    }
  } catch {
    // 最小测试库缺表：留给 schema.sql 新建时直接带列
  }
  // 1.4.9 家庭厨房：购物清单补来源菜谱与「来自库存」标记。旧库幂等补列；缺表的最小测试库跳过。
  try {
    const shoppingCols = db.prepare(`PRAGMA table_info(shopping_items)`).all() as Array<{ name?: string }>;
    if (shoppingCols.length > 0) {
      if (!shoppingCols.some((c) => c.name === 'source_recipe_id')) {
        db.exec(`ALTER TABLE shopping_items ADD COLUMN source_recipe_id TEXT`);
      }
      if (!shoppingCols.some((c) => c.name === 'from_pantry')) {
        db.exec(`ALTER TABLE shopping_items ADD COLUMN from_pantry INTEGER NOT NULL DEFAULT 0`);
      }
    }
  } catch {
    // 最小测试库缺 shopping_items：留给 schema.sql 新建时直接带列
  }
}

export function closeDb(): void {
  if (_db) {
    _db.close();
    _db = null;
  }
}

/** 统一时间格式：ISO8601 UTC，毫秒精度。字符串可直接比较大小，用作同步游标。 */
export function nowIso(): string {
  return new Date().toISOString();
}
