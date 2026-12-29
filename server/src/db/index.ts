import Database from 'better-sqlite3';
import { randomUUID } from 'node:crypto';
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
  // 1.6 A 记账准确性：支付事件收件箱
  { table: 'payment_events', pk: ['id'] },
  // v1.7 共享分人展示与新增功能
  { table: 'homework', pk: ['id'] },
  { table: 'shift_templates', pk: ['id'] },
  { table: 'shift_exceptions', pk: ['id'] },
  { table: 'task_handoffs', pk: ['id'] },
  { table: 'trip_participants', pk: ['trip_id', 'member_id'] },
  { table: 'trip_memories', pk: ['id'] },
  // v2.0 合并版：生活规划与账单导入相关资源
  { table: 'social_insurance_records', pk: ['id'] },
  { table: 'campus_cards', pk: ['id'] },
  { table: 'rental_contracts', pk: ['id'] },
  { table: 'loans', pk: ['id'] },
  { table: 'vehicles', pk: ['id'] },
  { table: 'insurance_policies', pk: ['id'] },
  { table: 'gift_records', pk: ['id'] },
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
  const hasKind = cols.some((c) => c.name === 'kind');
  const hasCounterparty = cols.some((c) => c.name === 'counterparty');
  const hasRelatedTxnNo = cols.some((c) => c.name === 'related_txn_no');
  const sql = row.sql ?? '';
  const check = sql.match(/source\s+TEXT[^,]*?CHECK\s*\(\s*source\s+IN\s*\(([^)]*)\)\s*\)/i);
  const newCheck = check ? ["'recurring'", "'import'"].every((v) => check[1]!.includes(v)) : true;
  // v1.6 A：已是 v1.5 schema（有 split_json + 新 source CHECK）的半升级库只补记账字段列，不重建表；
  // 新库（schema.sql 已带 kind/counterparty/related_txn_no）直接 no-op。
  if (hasSplit && newCheck) {
    if (hasKind && hasCounterparty && hasRelatedTxnNo) return;
    db.transaction(() => {
      if (!hasKind) {
        db.exec(
          `ALTER TABLE transactions ADD COLUMN kind TEXT NOT NULL DEFAULT 'payment' CHECK (kind IN ('payment','transfer','red_packet','refund','auto_debit'))`,
        );
      }
      if (!hasCounterparty) db.exec(`ALTER TABLE transactions ADD COLUMN counterparty TEXT`);
      if (!hasRelatedTxnNo) db.exec(`ALTER TABLE transactions ADD COLUMN related_txn_no TEXT`);
    })();
    return;
  }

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
        kind            TEXT NOT NULL DEFAULT 'payment' CHECK (kind IN ('payment','transfer','red_packet','refund','auto_debit')),
        counterparty    TEXT,
        related_txn_no  TEXT,
        channel_txn_no  TEXT,
        is_shared       INTEGER NOT NULL DEFAULT 0 CHECK (is_shared IN (0,1)),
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
         split_json, kind, counterparty, related_txn_no, channel_txn_no, is_shared, occurred_at, created_at, updated_at, deleted_at, change_seq)
      SELECT id, owner_id, amount, type, ${pick('category')}, ${pick('trip_id')}, ${pick('source', "'manual'")},
             ${pick('dedup_hash')}, ${pick('confirm_status', "'confirmed'")}, ${pick('note')},
             ${hasSplit ? '"split_json"' : 'NULL'}, ${pick('kind', "'payment'")}, ${pick('counterparty')},
             ${pick('related_txn_no')}, ${pick('channel_txn_no')}, ${pick('is_shared', '0')}, occurred_at, created_at, updated_at,
             ${pick('deleted_at')}, ${pick('change_seq', '0')}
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

/**
 * v1.7 §4.1 分享相关迁移（幂等，须在 migrateTransactions 之后调用）：
 * - transactions 旧库补 is_shared 列（默认 0=私有，显式共享标记）；
 * - 新建 member_sharing_prefs / sharing_operations（schema.sql 已声明，新库此处为 no-op）。
 * 不触碰 member_settings 的结构与通用同步。
 */
function migrateSharing(db: Database.Database): void {
  const txCols = db.prepare('PRAGMA table_info(transactions)').all() as { name: string }[];
  if (!txCols.some((c) => c.name === 'is_shared')) {
    db.exec(`ALTER TABLE transactions ADD COLUMN is_shared INTEGER NOT NULL DEFAULT 0 CHECK (is_shared IN (0,1))`);
  }
  db.exec(`
    CREATE TABLE IF NOT EXISTS member_sharing_prefs (
      member_id   TEXT PRIMARY KEY REFERENCES members(id),
      prefs_json  TEXT NOT NULL DEFAULT '{}',
      version     INTEGER NOT NULL DEFAULT 0,
      updated_at  TEXT
    );
    CREATE TABLE IF NOT EXISTS sharing_operations (
      operation_id  TEXT PRIMARY KEY,
      member_id     TEXT NOT NULL,
      resource      TEXT NOT NULL,
      request_json  TEXT NOT NULL,
      result_json   TEXT NOT NULL,
      created_at    TEXT NOT NULL
    );
  `);
}

/**
 * v1.6 C 手环/健康：daily_metrics 迁移。旧库幂等补列 steps/resting_hr/sleep_score/sleep_minutes/
 * source_device/source_priority/recorded_at，并把 source CHECK 放宽为
 * ('auto','manual','screenshot_ai','huawei_health','health_connect','csv_import')。
 * 三态（同 migrateTransactions）：新库 no-op；旧库/半升级库重建表并复制全部历史行，
 * 保留 change_seq 原值、恢复 ix_metrics_updated；须在 migrateChangeSeq 之前调用
 * （DROP TABLE 会连带删除旧索引与触发器，随后由 migrateChangeSeq 统一重建）。
 */
export function migrateDailyMetrics(db: Database.Database): void {
  const row = db
    .prepare(`SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'daily_metrics'`)
    .get() as { sql?: string } | undefined;
  if (!row) return; // 最小测试库没有 daily_metrics：不强行建表
  const sql = row.sql ?? '';
  const cols = db.prepare(`PRAGMA table_info(daily_metrics)`).all() as Array<{ name: string }>;
  const newCols: Array<[string, string]> = [
    ['steps', 'INTEGER'],
    ['resting_hr', 'INTEGER'],
    ['sleep_score', 'INTEGER'],
    ['sleep_minutes', 'INTEGER'],
    ['source_device', 'TEXT'],
    ['source_priority', 'INTEGER NOT NULL DEFAULT 0'],
    ['recorded_at', 'TEXT'],
  ];
  const missing = newCols.filter(([name]) => !cols.some((c) => c.name === name));
  const check = sql.match(/source\s+TEXT[^,]*?CHECK\s*\(\s*source\s+IN\s*\(([^)]*)\)\s*\)/i);
  const checkIsOpen = check
    ? ["'csv_import'", "'screenshot_ai'", "'huawei_health'", "'health_connect'"].every((v) => check[1]!.includes(v))
    : true;
  if (missing.length === 0 && checkIsOpen) return;

  const pick = (name: string, fallback = 'NULL') => (cols.some((c) => c.name === name) ? `"${name}"` : fallback);
  db.transaction(() => {
    db.exec(`DROP TABLE IF EXISTS daily_metrics_new`);
    db.exec(`
      CREATE TABLE daily_metrics_new (
        owner_id           TEXT NOT NULL REFERENCES members(id),
        metric_date        TEXT NOT NULL,
        sleep_start        TEXT,
        sleep_end          TEXT,
        sleep_duration_min INTEGER,
        screen_time_min    INTEGER,
        top_apps_json      TEXT,
        source             TEXT NOT NULL DEFAULT 'auto' CHECK (source IN ('auto','manual','screenshot_ai','huawei_health','health_connect','csv_import')),
        steps              INTEGER,
        resting_hr         INTEGER,
        sleep_score        INTEGER,
        sleep_minutes      INTEGER,
        source_device      TEXT,
        source_priority    INTEGER NOT NULL DEFAULT 0,
        recorded_at        TEXT,
        created_at         TEXT NOT NULL,
        updated_at         TEXT NOT NULL,
        deleted_at         TEXT,
        change_seq         INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (owner_id, metric_date)
      )
    `);
    db.exec(`
      INSERT INTO daily_metrics_new
        (owner_id, metric_date, sleep_start, sleep_end, sleep_duration_min, screen_time_min, top_apps_json, source,
         steps, resting_hr, sleep_score, sleep_minutes, source_device, source_priority, recorded_at,
         created_at, updated_at, deleted_at, change_seq)
      SELECT owner_id, metric_date, ${pick('sleep_start')}, ${pick('sleep_end')}, ${pick('sleep_duration_min')},
             ${pick('screen_time_min')}, ${pick('top_apps_json')}, ${pick('source', "'auto'")},
             ${pick('steps')}, ${pick('resting_hr')}, ${pick('sleep_score')}, ${pick('sleep_minutes')},
             ${pick('source_device')}, ${pick('source_priority', '0')}, ${pick('recorded_at')},
             created_at, updated_at, ${pick('deleted_at')}, ${pick('change_seq', '0')}
        FROM daily_metrics
    `);
    // 历史行按来源回填优先级（0 表示旧数据；与 lib/health.ts 的 SOURCE_PRIORITY 一致）
    db.exec(`
      UPDATE daily_metrics_new SET source_priority = CASE source
        WHEN 'huawei_health' THEN 60 WHEN 'health_connect' THEN 50 WHEN 'csv_import' THEN 40
        WHEN 'screenshot_ai' THEN 30 WHEN 'auto' THEN 20 WHEN 'manual' THEN 10 ELSE 0 END
      WHERE source_priority = 0
    `);
    db.exec(`DROP TABLE daily_metrics`);
    db.exec(`ALTER TABLE daily_metrics_new RENAME TO daily_metrics`);
    // 重建表会连同旧索引一起删除：恢复 schema.sql 中 daily_metrics 的全部索引
    db.exec(`CREATE INDEX IF NOT EXISTS ix_metrics_updated ON daily_metrics(updated_at)`);
  })();
}

export function getDb(): Database.Database {
  if (_db) return _db;

  // 允许脚本在配置模块已加载后再用 process.env.DB_PATH 指向隔离临时库（验收脚本防误写真实库）；
  // 对齐备份配置（§13.1 V2）：LIFEOS_DB_PATH > DB_PATH。
  const dbPath = resolve((process.env.LIFEOS_DB_PATH || process.env.DB_PATH || env.DB_PATH).trim());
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
  if (!inboxCols.some((c) => c.name === 'organize_status')) {
    // 旧行保持 NULL（由客户端按 processed_at 推导），不设默认值以免把历史已处理项误标为待整理。
    db.exec(`ALTER TABLE inbox ADD COLUMN organize_status TEXT CHECK (organize_status IN ('pending','processing','done'))`);
  }

  if (!(db.prepare('PRAGMA table_info(medications)').all() as {name:string}[]).some(c=>c.name==='taken_slots_json')) {
    db.exec('ALTER TABLE medications ADD COLUMN taken_slots_json TEXT');
  }
  migrateDailyBriefings(db);
  migrateExtraColumns(db);
  migrateTransactions(db);
  migrateSharing(db);
  // Phase 1 账本复合索引须在 is_shared 等列补齐迁移后创建（schema.sql 阶段旧库可能尚无 is_shared 列）
  db.exec(`CREATE INDEX IF NOT EXISTS ix_transactions_owner_shared_occurred ON transactions(owner_id, is_shared, occurred_at DESC)`);
  db.exec(`CREATE INDEX IF NOT EXISTS ix_transactions_owner_amount_occurred ON transactions(owner_id, amount, occurred_at DESC)`);
  migrateDailyMetrics(db);
  migrateReportSnapshots(db);
  migrateV17(db);
  migrateV18(db);
  migrateV190(db);
  migrateChangeSeq(db);
  migrateLlmLayer(db);
  migrateV21(db);
  migrateAdminOps(db);
  migrateServerMeta(db);

  _db = db;
  return db;
}

/**
 * P0-A：服务端实例元信息迁移（幂等）。
 * 新建 server_meta 表（老库就地升级），首次启动时写入持久化随机 instance_id 与 instance_generation=1。
 * 已有行时保持原值（服务重启不会改变实例 id）。
 */
export function migrateServerMeta(db: Database.Database): void {
  db.exec(`CREATE TABLE IF NOT EXISTS server_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`);
  db.prepare(`INSERT OR IGNORE INTO server_meta (key, value) VALUES ('instance_id', ?)`).run(randomUUID());
  db.prepare(`INSERT OR IGNORE INTO server_meta (key, value) VALUES ('instance_generation', '1')`).run();
}

/** 读取持久化的服务端实例 id（UUID 字符串）；表/行缺失时就地补建并返回。 */
export function getServerInstanceId(): string {
  const db = getDb();
  try {
    const row = db.prepare(`SELECT value FROM server_meta WHERE key = 'instance_id'`).get() as { value: string } | undefined;
    if (row && typeof row.value === 'string' && row.value.length > 0) return row.value;
  } catch {
    // 极简测试库缺表：落到下方补建
  }
  migrateServerMeta(db);
  const row = db.prepare(`SELECT value FROM server_meta WHERE key = 'instance_id'`).get() as { value: string } | undefined;
  return row?.value ?? '';
}

/** 读取服务端实例代数（整数，初始 1；缺失/非法时回退 1）。只读。 */
export function getServerGeneration(): number {
  const db = getDb();
  try {
    const row = db.prepare(`SELECT value FROM server_meta WHERE key = 'instance_generation'`).get() as { value: string } | undefined;
    const n = Number(row?.value ?? 1);
    return Number.isFinite(n) && n >= 1 ? Math.floor(n) : 1;
  } catch {
    return 1;
  }
}

/**
 * v1.7 迁移（幂等）：为旧库补齐 trips / family_messages / member_settings 的扩展列，
 * 创建消息序号计数器并回填历史消息 seq。须在 migrateChangeSeq 之前调用。
 */
export function migrateV17(db: Database.Database): void {
  const hasCol = (table: string, name: string): boolean => {
    const cols = db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>;
    return cols.some((c) => c.name === name);
  };
  const addIfMissing = (table: string, name: string, ddl: string): void => {
    if (!hasCol(table, name)) db.exec(`ALTER TABLE "${table}" ADD COLUMN ${ddl}`);
  };

  // 1) trips 扩展列
  addIfMissing('trips', 'owner_id', 'owner_id TEXT');
  addIfMissing('trips', 'visibility', `visibility TEXT NOT NULL DEFAULT 'family'`);
  addIfMissing('trips', 'rev', 'rev INTEGER NOT NULL DEFAULT 1');
  addIfMissing('trips', 'companion_ids_json', `companion_ids_json TEXT DEFAULT '[]'`);

  // 2) messages 扩展列
  addIfMissing('family_messages', 'seq', 'seq INTEGER');
  addIfMissing('family_messages', 'pinned_by', 'pinned_by TEXT');
  addIfMissing('family_messages', 'pinned_at', 'pinned_at TEXT');
  addIfMissing('family_messages', 'edited_at', 'edited_at TEXT');

  // 3) member_settings 扩展列
  addIfMissing('member_settings', 'home_json', 'home_json TEXT DEFAULT NULL');

  // 4) 消息发送序号：独立计数器表；按 (created_at, rowid) 回填未分配序号的历史消息
  db.exec(`CREATE TABLE IF NOT EXISTS message_seq_counter (id INTEGER PRIMARY KEY CHECK (id = 1), value INTEGER NOT NULL DEFAULT 0)`);
  db.exec(`INSERT OR IGNORE INTO message_seq_counter (id, value) VALUES (1, 0)`);
  db.transaction(() => {
    let cur = (db.prepare(`SELECT value FROM message_seq_counter WHERE id = 1`).get() as { value: number }).value;
    const maxExisting = (db.prepare(`SELECT IFNULL(MAX(seq), 0) AS m FROM family_messages`).get() as { m: number }).m;
    if (maxExisting > cur) cur = maxExisting;
    const rows = db
      .prepare(`SELECT id FROM family_messages WHERE seq IS NULL OR seq = 0 ORDER BY created_at ASC, rowid ASC`)
      .all() as Array<{ id: string }>;
    const upd = db.prepare(`UPDATE family_messages SET seq = ? WHERE id = ? AND (seq IS NULL OR seq = 0)`);
    for (const r of rows) {
      cur += 1;
      upd.run(cur, r.id);
    }
    db.prepare(`UPDATE message_seq_counter SET value = ? WHERE id = 1`).run(cur);
  })();
}

/**
 * v1.8–v2.0 迁移（幂等）：为旧库补齐聊天 C4 列 / 交接来源唯一索引，并创建 v1.9/v2.0 新表。
 * 只用 CREATE ... IF NOT EXISTS 与 ALTER ADD COLUMN，不删除任何存量数据。
 */
export function migrateV18(db: Database.Database): void {
  const hasCol = (table: string, name: string): boolean => {
    const cols = db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>;
    return cols.some((c) => c.name === name);
  };
  const addIfMissing = (table: string, name: string, ddl: string): void => {
    if (!hasCol(table, name)) db.exec(`ALTER TABLE "${table}" ADD COLUMN ${ddl}`);
  };

  // 1) family_messages 聊天 C4 扩展列
  addIfMissing('family_messages', 'reply_to_id', 'reply_to_id TEXT');
  addIfMissing('family_messages', 'mentions_json', `mentions_json TEXT DEFAULT '[]'`);
  addIfMissing('family_messages', 'linked_entity_type', 'linked_entity_type TEXT');
  addIfMissing('family_messages', 'linked_entity_id', 'linked_entity_id TEXT');

  // 2) task_handoffs 来源列（新库 schema 已带；老库/旧迁移库补齐）
  addIfMissing('task_handoffs', 'source_type', `source_type TEXT DEFAULT 'task'`);
  addIfMissing('task_handoffs', 'source_id', 'source_id TEXT');

  // 3) v1.9 / v2.0 新表（与 schema.sql 末尾一致；独立迁移保证旧库升级）
  db.exec(`
    CREATE TABLE IF NOT EXISTS member_chat_reads (
      member_id     TEXT PRIMARY KEY REFERENCES members(id),
      last_read_seq INTEGER NOT NULL DEFAULT 0,
      updated_at    TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS automation_runs (
      id           TEXT PRIMARY KEY,
      event_key    TEXT UNIQUE,
      rule_name    TEXT NOT NULL,
      status       TEXT NOT NULL,
      payload_json TEXT,
      created_at   TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS reimbursements (
      id                    TEXT PRIMARY KEY,
      owner_id              TEXT NOT NULL REFERENCES members(id),
      source_txn_id         TEXT,
      title                 TEXT NOT NULL,
      counterparty          TEXT,
      expected_amount_cents INTEGER NOT NULL,
      settled_amount_cents  INTEGER NOT NULL DEFAULT 0,
      status                TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','partial','settled','written_off')),
      due_date              TEXT,
      note                  TEXT,
      attachment_url        TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL,
      deleted_at            TEXT,
      change_seq            INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_reimbursements_owner ON reimbursements(owner_id, status);
    CREATE TABLE IF NOT EXISTS reimbursement_settlements (
      id               TEXT PRIMARY KEY,
      reimbursement_id TEXT NOT NULL REFERENCES reimbursements(id) ON DELETE CASCADE,
      txn_id           TEXT,
      amount_cents     INTEGER NOT NULL,
      settled_at       TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_reimbursement_settlements_reimb ON reimbursement_settlements(reimbursement_id);
    CREATE TABLE IF NOT EXISTS asset_maintenance_plans (
      id                   TEXT PRIMARY KEY,
      asset_id             TEXT NOT NULL,
      owner_id             TEXT NOT NULL REFERENCES members(id),
      title                TEXT NOT NULL,
      schedule_type        TEXT NOT NULL DEFAULT 'fixed_interval' CHECK (schedule_type IN ('fixed_interval','after_completion')),
      interval_days        INTEGER NOT NULL,
      next_due_date        TEXT,
      last_done_at         TEXT,
      default_assignee_id  TEXT,
      notes                TEXT,
      created_at           TEXT NOT NULL,
      updated_at           TEXT NOT NULL,
      deleted_at           TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_asset_maintenance_plans_asset ON asset_maintenance_plans(asset_id);
    CREATE TABLE IF NOT EXISTS asset_maintenance_logs (
      id          TEXT PRIMARY KEY,
      plan_id     TEXT NOT NULL,
      asset_id    TEXT NOT NULL,
      done_at     TEXT NOT NULL,
      done_by     TEXT,
      cost_cents  INTEGER,
      note        TEXT,
      created_at  TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_asset_maintenance_logs_plan ON asset_maintenance_logs(plan_id);
    CREATE TABLE IF NOT EXISTS asset_documents (
      id          TEXT PRIMARY KEY,
      asset_id    TEXT NOT NULL,
      owner_id    TEXT NOT NULL REFERENCES members(id),
      title       TEXT NOT NULL,
      doc_type    TEXT NOT NULL DEFAULT 'invoice' CHECK (doc_type IN ('invoice','manual','warranty','repair')),
      file_url    TEXT,
      ocr_summary TEXT,
      visibility  TEXT NOT NULL DEFAULT 'family' CHECK (visibility IN ('family','self')),
      created_at  TEXT NOT NULL,
      updated_at  TEXT NOT NULL,
      deleted_at  TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_asset_documents_asset ON asset_documents(asset_id);
    CREATE TABLE IF NOT EXISTS briefing_personal_digests (
      owner_id     TEXT NOT NULL,
      brief_date   TEXT NOT NULL,
      digest_json  TEXT NOT NULL,
      generated_at TEXT NOT NULL,
      updated_at   TEXT NOT NULL,
      PRIMARY KEY (owner_id, brief_date)
    );
  `);

  // 4) 交接来源去重唯一索引（仅 family_message 来源；先 DROP 旧版过宽索引，存量若有重复则降级并跳过）
  db.exec(`DROP INDEX IF EXISTS ux_task_handoffs_source`);
  try {
    db.exec(`CREATE UNIQUE INDEX IF NOT EXISTS ux_task_handoffs_source
      ON task_handoffs(owner_id, source_type, source_id)
      WHERE source_type = 'family_message' AND source_id IS NOT NULL AND deleted_at IS NULL`);
  } catch {
    db.exec(`CREATE INDEX IF NOT EXISTS ix_task_handoffs_source
      ON task_handoffs(owner_id, source_type, source_id)`);
  }
  db.exec(`CREATE INDEX IF NOT EXISTS ix_task_handoffs_assignee ON task_handoffs(assignee_id, status)`);
}

/**
 * v2.0 合并版方案迁移（幂等）：分类来源 / 自动待办来源 / 考试节点 / 订阅扩展 / 足迹状态 / 生活规划新表。
 * 须在 migrateV18 之后、migrateChangeSeq 之前调用（新表随后统一补 change_seq 触发器）。
 */
export function migrateV190(db: Database.Database): void {
  const hasTable = (table: string): boolean =>
    !!db.prepare(`SELECT 1 FROM sqlite_master WHERE type='table' AND name = ?`).get(table);
  const hasCol = (table: string, name: string): boolean => {
    if (!hasTable(table)) return false;
    const cols = db.prepare(`PRAGMA table_info("${table}")`).all() as Array<{ name: string }>;
    return cols.some((c) => c.name === name);
  };
  const addIfMissing = (table: string, name: string, ddl: string): void => {
    if (hasTable(table) && !hasCol(table, name)) db.exec(`ALTER TABLE "${table}" ADD COLUMN ${ddl}`);
  };

  // 1) 列扩展
  addIfMissing('transactions', 'category_source', 'category_source TEXT');
  addIfMissing('exams', 'node_type', `node_type TEXT NOT NULL DEFAULT 'exam'`);
  addIfMissing('subscriptions', 'category', 'category TEXT');
  addIfMissing('subscriptions', 'trial_end_date', 'trial_end_date TEXT');
  addIfMissing('subscriptions', 'auto_renew', 'auto_renew INTEGER NOT NULL DEFAULT 1');
  addIfMissing('subscriptions', 'notes', 'notes TEXT');
  addIfMissing('trips', 'visit_type', `visit_type TEXT NOT NULL DEFAULT 'travel'`);
  addIfMissing('trips', 'transport_mode', `transport_mode TEXT NOT NULL DEFAULT 'other'`);
  addIfMissing('budgets', 'period_type', `period_type TEXT NOT NULL DEFAULT 'month'`);
  addIfMissing('budgets', 'period_start', 'period_start TEXT');
  addIfMissing('budgets', 'period_end', 'period_end TEXT');

  // 2) todos.source_type CHECK 扩展 auto_bill：SQLite 无法改 CHECK，需重建表（保留全部数据与索引）。
  if (hasTable('todos') && !hasCol('todos', 'completed_at')) {
    db.exec(`ALTER TABLE todos ADD COLUMN completed_at TEXT`);
  }
  if (hasTable('todos')) {
    const row = db
      .prepare(`SELECT sql FROM sqlite_master WHERE type='table' AND name='todos'`)
      .get() as { sql?: string } | undefined;
    const sql = row?.sql ?? '';
    if (sql && !sql.includes('auto_bill')) {
      db.exec('PRAGMA foreign_keys = OFF');
      try {
        db.transaction(() => {
          db.exec(`CREATE TABLE todos_v190 (
            id           TEXT PRIMARY KEY,
            owner_id     TEXT REFERENCES members(id),
            title        TEXT NOT NULL,
            goal_id      TEXT REFERENCES goals(id) ON DELETE SET NULL,
            course_id    TEXT,
            assignee_id  TEXT REFERENCES members(id) ON DELETE SET NULL,
            source_type  TEXT NOT NULL DEFAULT 'manual'
                           CHECK (source_type IN ('manual','auto_oil','auto_sub','auto_cert','auto_bill')),
            source_key   TEXT,
            is_top_focus INTEGER NOT NULL DEFAULT 0,
            due_date     TEXT,
            is_completed INTEGER NOT NULL DEFAULT 0,
            completed_at TEXT,
            created_at   TEXT NOT NULL,
            updated_at   TEXT NOT NULL,
            deleted_at   TEXT,
            change_seq   INTEGER NOT NULL DEFAULT 0
          )`);
          db.exec(`INSERT INTO todos_v190
            (id, owner_id, title, goal_id, course_id, assignee_id, source_type, source_key,
             is_top_focus, due_date, is_completed, completed_at, created_at, updated_at, deleted_at, change_seq)
            SELECT id, owner_id, title, goal_id, course_id, assignee_id, source_type, source_key,
             is_top_focus, due_date, is_completed, completed_at, created_at, updated_at, deleted_at, change_seq
              FROM todos`);
          db.exec(`DROP TABLE todos`);
          db.exec(`ALTER TABLE todos_v190 RENAME TO todos`);
          db.exec(`CREATE INDEX IF NOT EXISTS ix_todos_updated ON todos(updated_at)`);
          db.exec(
            `CREATE UNIQUE INDEX IF NOT EXISTS ux_todos_source_key ON todos(source_key)
              WHERE source_key IS NOT NULL AND deleted_at IS NULL`,
          );
        })();
      } finally {
        db.exec('PRAGMA foreign_keys = ON');
      }
    }
  }

  // 3) 新表（与 schema.sql 末尾一致；旧库/最小测试库幂等创建）
  db.exec(`
    CREATE TABLE IF NOT EXISTS announcements (
      id                      TEXT PRIMARY KEY,
      title                   TEXT NOT NULL,
      body                    TEXT NOT NULL DEFAULT '',
      kind                    TEXT NOT NULL DEFAULT 'info' CHECK (kind IN ('info','maintenance','important')),
      starts_at               TEXT,
      ends_at                 TEXT,
      target_scope            TEXT NOT NULL DEFAULT 'all' CHECK (target_scope IN ('all','role','members')),
      target_roles_json       TEXT DEFAULT '[]',
      target_member_ids_json  TEXT DEFAULT '[]',
      display_mode            TEXT NOT NULL DEFAULT 'banner' CHECK (display_mode IN ('banner','popup','message')),
      dismissible             INTEGER NOT NULL DEFAULT 1,
      pinned                  INTEGER NOT NULL DEFAULT 0,
      created_by              TEXT,
      created_at              TEXT NOT NULL,
      updated_at              TEXT NOT NULL,
      deleted_at              TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_announcements_window ON announcements(starts_at, ends_at);
    CREATE TABLE IF NOT EXISTS announcement_reads (
      announcement_id TEXT NOT NULL,
      member_id       TEXT NOT NULL,
      read_at         TEXT NOT NULL,
      dismissed_at    TEXT,
      PRIMARY KEY (announcement_id, member_id)
    );
    CREATE TABLE IF NOT EXISTS social_insurance_records (
      id              TEXT PRIMARY KEY,
      owner_id        TEXT NOT NULL REFERENCES members(id),
      year_month      TEXT NOT NULL,
      item            TEXT NOT NULL,
      base_amount     REAL NOT NULL DEFAULT 0,
      personal_amount REAL NOT NULL DEFAULT 0,
      company_amount  REAL NOT NULL DEFAULT 0,
      notes           TEXT,
      created_at      TEXT NOT NULL,
      updated_at      TEXT NOT NULL,
      deleted_at      TEXT,
      change_seq      INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_social_insurance_owner ON social_insurance_records(owner_id, year_month);
    CREATE TABLE IF NOT EXISTS campus_cards (
      id             TEXT PRIMARY KEY,
      owner_id       TEXT NOT NULL REFERENCES members(id),
      name           TEXT NOT NULL,
      card_type      TEXT NOT NULL DEFAULT 'meal' CHECK (card_type IN ('meal','water','electric','library','other')),
      balance        REAL NOT NULL DEFAULT 0,
      warn_threshold REAL NOT NULL DEFAULT 0,
      due_date       TEXT,
      notes          TEXT,
      created_at     TEXT NOT NULL,
      updated_at     TEXT NOT NULL,
      deleted_at     TEXT,
      change_seq     INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_campus_cards_owner ON campus_cards(owner_id);
    CREATE TABLE IF NOT EXISTS rental_contracts (
      id                TEXT PRIMARY KEY,
      owner_id          TEXT NOT NULL REFERENCES members(id),
      title             TEXT NOT NULL,
      address           TEXT,
      landlord          TEXT,
      start_date        TEXT,
      end_date          TEXT,
      rent_amount       REAL NOT NULL DEFAULT 0,
      deposit_amount    REAL NOT NULL DEFAULT 0,
      deposit_status    TEXT NOT NULL DEFAULT 'paid' CHECK (deposit_status IN ('paid','pending','refunded')),
      remind_days_before INTEGER NOT NULL DEFAULT 30,
      notes             TEXT,
      created_at        TEXT NOT NULL,
      updated_at        TEXT NOT NULL,
      deleted_at        TEXT,
      change_seq        INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_rental_contracts_owner ON rental_contracts(owner_id, end_date);
    CREATE TABLE IF NOT EXISTS loans (
      id                  TEXT PRIMARY KEY,
      owner_id            TEXT NOT NULL REFERENCES members(id),
      name                TEXT NOT NULL,
      loan_type           TEXT NOT NULL DEFAULT 'mortgage' CHECK (loan_type IN ('mortgage','car','consumer','other')),
      repayment_method    TEXT NOT NULL DEFAULT 'equal_installment' CHECK (repayment_method IN ('equal_installment','equal_principal')),
      principal           REAL NOT NULL DEFAULT 0,
      annual_rate         REAL NOT NULL DEFAULT 0,
      term_months         INTEGER NOT NULL DEFAULT 0,
      start_date          TEXT,
      monthly_payment     REAL NOT NULL DEFAULT 0,
      remaining_principal REAL NOT NULL DEFAULT 0,
      remind_day          INTEGER,
      notes               TEXT,
      created_at          TEXT NOT NULL,
      updated_at          TEXT NOT NULL,
      deleted_at          TEXT,
      change_seq          INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_loans_owner ON loans(owner_id);
    CREATE TABLE IF NOT EXISTS vehicles (
      id                    TEXT PRIMARY KEY,
      owner_id              TEXT NOT NULL REFERENCES members(id),
      name                  TEXT NOT NULL,
      plate_no              TEXT,
      purchase_date         TEXT,
      insurance_expiry      TEXT,
      inspection_expiry     TEXT,
      etc_expiry            TEXT,
      maintenance_next_km   INTEGER,
      maintenance_next_date TEXT,
      current_km            INTEGER,
      violations_notes      TEXT,
      notes                 TEXT,
      created_at            TEXT NOT NULL,
      updated_at            TEXT NOT NULL,
      deleted_at            TEXT,
      change_seq            INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_vehicles_owner ON vehicles(owner_id);
    CREATE TABLE IF NOT EXISTS insurance_policies (
      id                  TEXT PRIMARY KEY,
      owner_id            TEXT NOT NULL REFERENCES members(id),
      name                TEXT NOT NULL,
      insured_person      TEXT,
      policy_type         TEXT NOT NULL DEFAULT 'other',
      annual_premium      REAL NOT NULL DEFAULT 0,
      expiry_date         TEXT,
      renew_remind_days   INTEGER NOT NULL DEFAULT 30,
      notes               TEXT,
      created_at          TEXT NOT NULL,
      updated_at          TEXT NOT NULL,
      deleted_at          TEXT,
      change_seq          INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_insurance_policies_owner ON insurance_policies(owner_id, expiry_date);
    CREATE TABLE IF NOT EXISTS gift_records (
      id             TEXT PRIMARY KEY,
      owner_id       TEXT NOT NULL REFERENCES members(id),
      direction      TEXT NOT NULL DEFAULT 'out' CHECK (direction IN ('in','out')),
      counterparty   TEXT NOT NULL,
      event_type     TEXT,
      amount         REAL NOT NULL DEFAULT 0,
      occurred_at    TEXT NOT NULL,
      return_status  TEXT NOT NULL DEFAULT 'none' CHECK (return_status IN ('none','pending','done')),
      remind_date    TEXT,
      notes          TEXT,
      created_at     TEXT NOT NULL,
      updated_at     TEXT NOT NULL,
      deleted_at     TEXT,
      change_seq     INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS ix_gift_records_owner ON gift_records(owner_id, occurred_at);
    CREATE TABLE IF NOT EXISTS category_learning_log (
      id          TEXT PRIMARY KEY,
      owner_id    TEXT NOT NULL,
      txn_id      TEXT,
      keyword     TEXT NOT NULL,
      category    TEXT NOT NULL,
      source      TEXT NOT NULL DEFAULT 'correction',
      created_at  TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_category_learning_owner ON category_learning_log(owner_id, created_at);
  `);
}

/**
 * v1.6 报告快照：schema.sql 已建表；此处只对「半升级库」补齐快照表缺失的列与索引（幂等）。
 * 不用版本号或 DROP，保证旧库升级时已有快照数据不丢。
 */
export function migrateReportSnapshots(db: Database.Database): void {
  const cols = db.prepare(`PRAGMA table_info(report_snapshots)`).all() as Array<{ name: string }>;
  if (cols.length === 0) return; // 最小测试库跳过
  const addCols: Array<[string, string]> = [
    ['timezone', `TEXT NOT NULL DEFAULT 'Asia/Shanghai'`],
    ['version', 'INTEGER NOT NULL DEFAULT 1'],
    ['is_current', 'INTEGER NOT NULL DEFAULT 1'],
    ['status', `TEXT NOT NULL DEFAULT 'ok'`],
    ['degraded', 'INTEGER NOT NULL DEFAULT 0'],
    ['degraded_reason', 'TEXT'],
    ['degraded_message', 'TEXT'],
    ['llm_used', 'INTEGER NOT NULL DEFAULT 0'],
    ['llm_model', 'TEXT'],
    ['word_count', 'INTEGER NOT NULL DEFAULT 0'],
    ['word_limit', 'INTEGER NOT NULL DEFAULT 0'],
    ['truncated', 'INTEGER NOT NULL DEFAULT 0'],
    ['generated_by', `TEXT NOT NULL DEFAULT 'manual'`],
  ];
  for (const [name, ddl] of addCols) {
    if (!cols.some((c) => c.name === name)) {
      try {
        db.exec(`ALTER TABLE report_snapshots ADD COLUMN ${name} ${ddl}`);
      } catch {
        // 并发升级/只读库：留给下次打开时重试
      }
    }
  }
  db.exec(`CREATE UNIQUE INDEX IF NOT EXISTS ux_report_snapshots_current
    ON report_snapshots(owner_id, period_type, period_key) WHERE is_current = 1`);
}

/** 追加列迁移（todos.completed_at / daily_briefings.weather_meta_json）；幂等，须在 daily_briefings 重建之后执行。 */
export function migrateExtraColumns(db: Database.Database): void {
  // B1 账单判断：transactions.channel_txn_no —— 可信渠道交易号（可空；已有列/最小测试库无此表时跳过；
  // 旧数据保持 NULL，不回填、不批量重算）。
  try {
    const txnChannelCols = db.prepare(`PRAGMA table_info(transactions)`).all() as Array<{ name?: string }>;
    if (txnChannelCols.length > 0 && !txnChannelCols.some((c) => c.name === 'channel_txn_no')) {
      db.exec(`ALTER TABLE transactions ADD COLUMN channel_txn_no TEXT`);
    }
  } catch {
    // 最小测试库没有 transactions：跳过
  }
  // B1：payment_events.ignored_prev_status —— 取消忽略时还原忽略前状态（可空，旧数据不回填）
  try {
    const peCols = db.prepare(`PRAGMA table_info(payment_events)`).all() as Array<{ name?: string }>;
    if (peCols.length > 0 && !peCols.some((c) => c.name === 'ignored_prev_status')) {
      db.exec(`ALTER TABLE payment_events ADD COLUMN ignored_prev_status TEXT`);
    }
  } catch {
    // 最小测试库没有 payment_events：跳过
  }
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
    // v1.8.1：推理模型思考过程单独落库（不污染 content / 对话历史）
    if (!aiMessageCols.some((c) => c.name === 'reasoning_content')) {
      db.exec(`ALTER TABLE ai_messages ADD COLUMN reasoning_content TEXT`);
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
    // 1.6 A.6：AI 人设与记忆。成员设置补 persona/human/能力开关列；显式记忆新建表（私有，不进 SYNC_TABLES）。
    if (memberSettingCols.length > 0) {
      if (!memberSettingCols.some((c) => c.name === 'persona_json')) {
        db.exec(`ALTER TABLE member_settings ADD COLUMN persona_json TEXT`);
      }
      if (!memberSettingCols.some((c) => c.name === 'human_json')) {
        db.exec(`ALTER TABLE member_settings ADD COLUMN human_json TEXT`);
      }
      if (!memberSettingCols.some((c) => c.name === 'ai_caps_json')) {
        db.exec(`ALTER TABLE member_settings ADD COLUMN ai_caps_json TEXT`);
      }
    }
    db.exec(`CREATE TABLE IF NOT EXISTS member_memories (
      id          TEXT PRIMARY KEY,
      owner_id    TEXT NOT NULL REFERENCES members(id),
      content     TEXT NOT NULL,
      category    TEXT NOT NULL DEFAULT 'preference',
      source      TEXT NOT NULL DEFAULT 'explicit',
      active      INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
      expires_at  TEXT,
      revoked_at  TEXT,
      created_at  TEXT NOT NULL,
      updated_at  TEXT NOT NULL,
      deleted_at  TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_memories_owner ON member_memories(owner_id, active, deleted_at);`);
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
  // v1.6 心愿单价格追踪：旧库幂等补 barcode / price_source（price_alerts 由 price-tracker.ensurePriceSchema 与 schema.sql 创建）。
  try {
    const wishCols = db.prepare(`PRAGMA table_info(wishlist_items)`).all() as Array<{ name?: string }>;
    if (wishCols.length > 0) {
      if (!wishCols.some((c) => c.name === 'barcode')) {
        db.exec(`ALTER TABLE wishlist_items ADD COLUMN barcode TEXT`);
      }
      if (!wishCols.some((c) => c.name === 'price_source')) {
        db.exec(`ALTER TABLE wishlist_items ADD COLUMN price_source TEXT`);
      }
      // v1.8.1 链接驱动追价：商品原链接 + 商品封面图
      if (!wishCols.some((c) => c.name === 'product_url')) {
        db.exec(`ALTER TABLE wishlist_items ADD COLUMN product_url TEXT`);
      }
      if (!wishCols.some((c) => c.name === 'image_url')) {
        db.exec(`ALTER TABLE wishlist_items ADD COLUMN image_url TEXT`);
      }
    }
  } catch {
    // 最小测试库缺 wishlist_items：留给 schema.sql 新建时直接带列
  }
  // v2.5.3 酷狗成员独立会话（按 owner_id 隔离；支持可选仅共享播放流、绝不共享个人歌单）与成员私有自建歌单
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS kugou_sessions (
        owner_id                 TEXT PRIMARY KEY REFERENCES members(id),
        userid                   TEXT NOT NULL DEFAULT '',
        token                    TEXT NOT NULL DEFAULT '',
        dfid                     TEXT NOT NULL DEFAULT '',
        nickname                 TEXT NOT NULL DEFAULT '',
        vip_type                 INTEGER NOT NULL DEFAULT 0,
        share_stream_with_family INTEGER NOT NULL DEFAULT 0,
        auth_status              TEXT NOT NULL DEFAULT 'active',
        updated_at               TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS member_playlists (
        id          TEXT PRIMARY KEY,
        owner_id    TEXT NOT NULL REFERENCES members(id),
        name        TEXT NOT NULL,
        tracks_json TEXT NOT NULL DEFAULT '[]',
        created_at  TEXT NOT NULL,
        updated_at  TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_member_playlists_owner ON member_playlists(owner_id, updated_at DESC);
    `);
  } catch {
    // 最小测试库缺 members 外键时跳过
  }
  // v2.5.2 成员自定义头像（旧库幂等补列）
  try {
    const memCols = db.prepare(`PRAGMA table_info(members)`).all() as Array<{ name?: string }>;
    if (memCols.length > 0 && !memCols.some((c) => c.name === 'avatar_url')) {
      db.exec(`ALTER TABLE members ADD COLUMN avatar_url TEXT`);
    }
  } catch {
    // 最小测试库缺 members：跳过
  }
  // v1.8.1 快递单号驱动：手机尾号 + 取件码 + 驿站位置（旧库幂等补列；缺表的最小测试库跳过）
  try {
    const pkgCols = db.prepare(`PRAGMA table_info(packages)`).all() as Array<{ name?: string }>;
    if (pkgCols.length > 0) {
      if (!pkgCols.some((c) => c.name === 'phone_tail')) {
        db.exec(`ALTER TABLE packages ADD COLUMN phone_tail TEXT`);
      }
      if (!pkgCols.some((c) => c.name === 'pickup_code')) {
        db.exec(`ALTER TABLE packages ADD COLUMN pickup_code TEXT`);
      }
      if (!pkgCols.some((c) => c.name === 'pickup_station')) {
        db.exec(`ALTER TABLE packages ADD COLUMN pickup_station TEXT`);
      }
    }
  } catch {
    // 最小测试库缺 packages：留给 schema.sql 新建时直接带列
  }
  // v1.8.1 管理员按成员配额 / BYOK 开关（owner_id 主键，私有治理配置）
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS member_quotas (
        owner_id           TEXT PRIMARY KEY REFERENCES members(id),
        window_token_limit REAL,
        allow_byok         INTEGER NOT NULL DEFAULT 1,
        updated_at         TEXT NOT NULL
      );
    `);
  } catch {
    // 只读库/迁移期：忽略，读取侧会按默认值兜底
  }
  // v1.6 大件资产洞察：折旧方法 + 保修信息。旧库幂等补列（可空/带默认值，旧数据自动回填默认）；缺表的最小测试库跳过。
  try {
    const assetCols = db.prepare(`PRAGMA table_info(assets)`).all() as Array<{ name?: string }>;
    if (assetCols.length > 0) {
      if (!assetCols.some((c) => c.name === 'depreciation_method')) {
        db.exec(`ALTER TABLE assets ADD COLUMN depreciation_method TEXT DEFAULT 'straight_line'`);
      }
      if (!assetCols.some((c) => c.name === 'warranty_expiry')) {
        db.exec(`ALTER TABLE assets ADD COLUMN warranty_expiry TEXT`);
      }
      if (!assetCols.some((c) => c.name === 'warranty_remind_days')) {
        db.exec(`ALTER TABLE assets ADD COLUMN warranty_remind_days INTEGER DEFAULT 30`);
      }
      if (!assetCols.some((c) => c.name === 'warranty_notes')) {
        db.exec(`ALTER TABLE assets ADD COLUMN warranty_notes TEXT`);
      }
    }
  } catch {
    // 最小测试库缺 assets：留给 schema.sql 新建时直接带列
  }
  // v1.6 食材库存智能预警：pantry_items 增加低库存阈值 min_qty。旧库幂等补列（NOT NULL DEFAULT 0，旧行自动回填 0，不改其它数据）；缺表的最小测试库跳过。
  try {
    const pantryCols = db.prepare(`PRAGMA table_info(pantry_items)`).all() as Array<{ name?: string }>;
    if (pantryCols.length > 0 && !pantryCols.some((c) => c.name === 'min_qty')) {
      db.exec(`ALTER TABLE pantry_items ADD COLUMN min_qty REAL NOT NULL DEFAULT 0`);
    }
  } catch {
    // 最小测试库缺 pantry_items：留给 schema.sql 新建时直接带列
  }
  // v1.6 服药打卡依从性 + 余药续方提醒：medications 幂等补列（可空/带默认值，旧行自动取默认），新建 medication_logs 与索引。
  // 打卡日志由专用接口 /api/medications/:id/take 写入（不进 RESOURCES/SYNC_TABLES）；最小测试库缺 medications 时跳过。
  try {
    const medCols = db.prepare(`PRAGMA table_info(medications)`).all() as Array<{ name?: string }>;
    if (medCols.length > 0) {
      const medAdd: Array<[string, string]> = [
        ['stock_qty', 'REAL'],
        ['stock_unit', 'TEXT'],
        ['dose_per_take', 'REAL DEFAULT 1'],
        ['refill_remind_days', 'INTEGER DEFAULT 7'],
        ['refill_remind', 'INTEGER DEFAULT 1'],
      ];
      for (const [col, ddl] of medAdd) {
        if (!medCols.some((c) => c.name === col)) {
          db.exec(`ALTER TABLE medications ADD COLUMN ${col} ${ddl}`);
        }
      }
      db.exec(`
        CREATE TABLE IF NOT EXISTS medication_logs (
          id            TEXT PRIMARY KEY,
          owner_id      TEXT NOT NULL REFERENCES members(id),
          medication_id TEXT NOT NULL REFERENCES medications(id),
          slot          TEXT NOT NULL,
          taken_date    TEXT NOT NULL,
          taken_at      TEXT NOT NULL,
          created_at    TEXT NOT NULL,
          updated_at    TEXT NOT NULL,
          deleted_at    TEXT
        );
        CREATE UNIQUE INDEX IF NOT EXISTS idx_medication_logs_unique ON medication_logs(medication_id, taken_date, slot);
        CREATE INDEX IF NOT EXISTS idx_medication_logs_owner_date ON medication_logs(owner_id, taken_date);
      `);
    }
  } catch {
    // 最小测试库缺 medications：留给 schema.sql 新建时直接带列
  }
}

/**
 * v1.6 模型抽象层：运行时路由/灰度/影子/探测缓存（单行 JSON）与调用审计表。
 * 独立迁移、幂等；不改任何存量表，最小测试库也可安全执行。
 */
export function migrateLlmLayer(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS llm_runtime_state (
      id         INTEGER PRIMARY KEY CHECK (id = 1),
      state_json TEXT NOT NULL,
      updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS llm_call_audit (
      id                INTEGER PRIMARY KEY AUTOINCREMENT,
      created_at        TEXT NOT NULL,
      owner_id          TEXT,
      feature           TEXT NOT NULL,
      prompt_version    TEXT NOT NULL,
      profile_id        TEXT NOT NULL,
      requested_profile TEXT,
      model             TEXT,
      stream            INTEGER NOT NULL DEFAULT 0,
      ok                INTEGER NOT NULL DEFAULT 1,
      fallback_used     INTEGER NOT NULL DEFAULT 0,
      shadow            INTEGER NOT NULL DEFAULT 0,
      shadow_of         TEXT,
      source            TEXT,
      elapsed_ms        INTEGER,
      prompt_tokens     INTEGER,
      completion_tokens INTEGER,
      total_tokens      INTEGER,
      degraded_json     TEXT,
      attempts_json     TEXT,
      error             TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_llm_audit_created ON llm_call_audit(created_at);
    CREATE INDEX IF NOT EXISTS ix_llm_audit_feature ON llm_call_audit(feature, created_at);
  `);
}

/**
 * v2.1 / §10.2–10.3：来源注册表、批量动作组、人设对话调整提案（全部幂等，最小测试库可安全执行）。
 *  - sources：S3 来源管理（启用/停用、优先级、缓存最近成功、失败计数、过期时间）；
 *  - action_batches：§10.3.5 复合任务批量提交组（部分失败重试/批量撤销）；
 *  - persona_adjust_proposals：§10.3.4 对话调整人设的待确认提案。
 */
export function migrateV21(db: Database.Database): void {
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

    CREATE TABLE IF NOT EXISTS action_batches (
      id           TEXT PRIMARY KEY,
      member_id    TEXT NOT NULL,
      status       TEXT NOT NULL DEFAULT 'committed' CHECK (status IN ('committed','partial','failed','undone')),
      items_json   TEXT NOT NULL,
      results_json TEXT NOT NULL,
      created_at   TEXT NOT NULL,
      updated_at   TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_action_batches_member ON action_batches(member_id, created_at);

    CREATE TABLE IF NOT EXISTS persona_adjust_proposals (
      id           TEXT PRIMARY KEY,
      owner_id     TEXT NOT NULL,
      patch_json   TEXT NOT NULL,
      preview_json TEXT NOT NULL,
      status       TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','applied','cancelled','expired')),
      created_at   TEXT NOT NULL,
      expires_at   TEXT NOT NULL,
      applied_at   TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_persona_adjust_owner ON persona_adjust_proposals(owner_id, status);
  `);
}

/**
 * §13.3 / §13.5 / §10.6 运维治理迁移（幂等，最小测试库可安全执行）：
 *  - admin_elevations：管理员临时提权会话（默认 30 分钟、可续期、退出/撤销/过期立即失效）；
 *  - admin_audit_log：管理员操作审计（脱敏摘要，不含密钥原值）；
 *  - family_feedback：家庭意见箱（故障/想法/好用/希望更方便）；
 *  - maintenance_reports / maintenance_settings：每周维护报告与暂停设置；
 *  - feature_experiments：功能注册表实验范围（off/self/selected/family）。
 */
export function migrateAdminOps(db: Database.Database): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS admin_elevations (
      id             TEXT PRIMARY KEY,
      member_id      TEXT NOT NULL,
      purpose        TEXT NOT NULL,
      target_scope   TEXT NOT NULL DEFAULT 'all',
      reason         TEXT NOT NULL,
      issued_at      TEXT NOT NULL,
      expires_at     TEXT NOT NULL,
      revoked_at     TEXT,
      ended_at       TEXT,
      status         TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked','ended','expired')),
      confirm_method TEXT NOT NULL DEFAULT 'api_key'
    );
    CREATE INDEX IF NOT EXISTS ix_admin_elevations_member ON admin_elevations(member_id, issued_at);

    CREATE TABLE IF NOT EXISTS admin_audit_log (
      id             INTEGER PRIMARY KEY AUTOINCREMENT,
      member_id      TEXT NOT NULL,
      elevation_id   TEXT,
      action         TEXT NOT NULL,
      module         TEXT NOT NULL,
      purpose        TEXT,
      target_scope   TEXT,
      summary        TEXT,
      change_summary TEXT,
      result         TEXT NOT NULL DEFAULT 'ok',
      ai_basis       TEXT,
      todo           TEXT,
      created_at     TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS ix_admin_audit_created ON admin_audit_log(created_at);
    CREATE INDEX IF NOT EXISTS ix_admin_audit_module ON admin_audit_log(module, created_at);
    CREATE INDEX IF NOT EXISTS ix_admin_audit_elevation ON admin_audit_log(elevation_id);

    CREATE TABLE IF NOT EXISTS family_feedback (
      id          TEXT PRIMARY KEY,
      owner_id    TEXT NOT NULL,
      category    TEXT NOT NULL CHECK (category IN ('fault','idea','good','need_convenience')),
      text        TEXT NOT NULL,
      page        TEXT,
      action      TEXT,
      app_version TEXT,
      status      TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','triaged','done','wontfix')),
      created_at  TEXT NOT NULL,
      updated_at  TEXT NOT NULL,
      deleted_at  TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_family_feedback_owner ON family_feedback(owner_id, created_at);
    CREATE INDEX IF NOT EXISTS ix_family_feedback_status ON family_feedback(status, created_at);

    CREATE TABLE IF NOT EXISTS maintenance_reports (
      id           TEXT PRIMARY KEY,
      week_start   TEXT NOT NULL,
      generated_at TEXT NOT NULL,
      generated_by TEXT,
      stats_json   TEXT NOT NULL,
      ai_json      TEXT,
      status       TEXT NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','reviewed','paused')),
      ai_used      INTEGER NOT NULL DEFAULT 0,
      ai_error     TEXT,
      notes        TEXT
    );
    CREATE INDEX IF NOT EXISTS ix_maintenance_reports_week ON maintenance_reports(week_start, generated_at);

    CREATE TABLE IF NOT EXISTS maintenance_settings (
      id         INTEGER PRIMARY KEY CHECK (id = 1),
      paused     INTEGER NOT NULL DEFAULT 0,
      updated_by TEXT,
      updated_at TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS feature_experiments (
      feature_id      TEXT PRIMARY KEY,
      scope           TEXT NOT NULL DEFAULT 'off' CHECK (scope IN ('off','self','selected','family')),
      member_ids_json TEXT NOT NULL DEFAULT '[]',
      updated_by      TEXT,
      updated_at      TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS duplicate_ignore (
      owner_id    TEXT NOT NULL REFERENCES members(id),
      fingerprint TEXT NOT NULL,
      created_at  TEXT NOT NULL,
      PRIMARY KEY (owner_id, fingerprint)
    );
    CREATE INDEX IF NOT EXISTS ix_duplicate_ignore_owner ON duplicate_ignore(owner_id);
  `);

  // v2.5.15：老库自动补齐 member_settings.music_bg_json（幂等）
  const msCols = (db.prepare(`PRAGMA table_info(member_settings)`).all() as Array<{ name: string }>).map((c) => c.name);
  if (!msCols.includes('music_bg_json')) {
    db.exec(`ALTER TABLE member_settings ADD COLUMN music_bg_json TEXT DEFAULT NULL`);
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
