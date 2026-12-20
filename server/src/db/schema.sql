-- LifeOS SQLite schema (v2)
-- 约定：主键 UUID（客户端生成）；业务表统一带 created_at / updated_at / deleted_at（软删除）
-- 时间字段统一用 ISO8601 UTC 字符串（毫秒精度），便于字符串比较游标。

PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
PRAGMA synchronous = NORMAL;

-- ============================================================
-- 成员体系
-- ============================================================
CREATE TABLE IF NOT EXISTS members (
  id            TEXT PRIMARY KEY,
  name          TEXT NOT NULL,
  api_key_hash  TEXT NOT NULL UNIQUE,   -- sha256(api_key)
  role          TEXT NOT NULL CHECK (role IN ('admin','member')),
  joined_at     TEXT NOT NULL,
  last_seen_at  TEXT,
  is_active     INTEGER NOT NULL DEFAULT 1,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT
);

-- ============================================================
-- 共享表（全家可见、可读写）
-- ============================================================

-- 每日简报（服务器生成，只读给客户端）
-- 按成员隔离：owner_id = 成员 id；NULL 表示历史共享行（老库升级时保留）。
-- 唯一键为 (owner_id, brief_date)，由 db/index.ts 在迁移完成后创建
-- （CREATE UNIQUE INDEX idx_briefings_owner_date）：老库执行本文件时可能还没有 owner_id 列，
-- 因此不能把该索引写在这里；SQLite 唯一索引中 NULL 互不冲突，历史共享行不受影响。
CREATE TABLE IF NOT EXISTS daily_briefings (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT,                    -- 成员 id；NULL = 历史共享行
  brief_date       TEXT NOT NULL,           -- YYYY-MM-DD
  city             TEXT,                    -- 生成时的地区快照
  province         TEXT,
  district         TEXT,
  topics_json      TEXT,                    -- 生成时的自定义关注主题快照（JSON 数组）
  oil_price_json   TEXT,
  ai_deals_json    TEXT,
  news_summary_json TEXT,
  topic_focus_json TEXT,                    -- 自定义主题独立检索结果（JSON 数组）
  weather_tip      TEXT,
  weather_meta_json TEXT,                   -- 天气结构化快照（JSON）
  status           TEXT NOT NULL DEFAULT 'ok' CHECK (status IN ('ok','partial','failed')),
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  deleted_at       TEXT,
  change_seq       INTEGER NOT NULL DEFAULT 0
);

-- 账单（共享，owner_id 仅作记录人留痕）
CREATE TABLE IF NOT EXISTS transactions (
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
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_transactions_dedup
  ON transactions(dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL;

-- 周期订阅（共享）
CREATE TABLE IF NOT EXISTS subscriptions (
  id                TEXT PRIMARY KEY,
  name              TEXT NOT NULL,
  amount            REAL NOT NULL,
  billing_cycle     TEXT NOT NULL CHECK (billing_cycle IN ('monthly','quarterly','yearly','weekly')),
  next_billing_date TEXT NOT NULL,
  remind_days_before INTEGER NOT NULL DEFAULT 3,
  is_active         INTEGER NOT NULL DEFAULT 1,
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL,
  deleted_at        TEXT,
  change_seq        INTEGER NOT NULL DEFAULT 0
);

-- 大件折旧（共享）
CREATE TABLE IF NOT EXISTS assets (
  id                 TEXT PRIMARY KEY,
  name               TEXT NOT NULL,
  purchase_price     REAL NOT NULL,
  purchase_date      TEXT NOT NULL,
  useful_life_months INTEGER,
  salvage_value      REAL,
  status             TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','retired','sold')),
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  deleted_at         TEXT,
  change_seq         INTEGER NOT NULL DEFAULT 0
);

-- 旅游足迹（共享）
CREATE TABLE IF NOT EXISTS trips (
  id         TEXT PRIMARY KEY,
  city_name  TEXT NOT NULL,
  province   TEXT,
  country    TEXT,
  lat        REAL,
  lng        REAL,
  start_date TEXT NOT NULL,
  end_date   TEXT,
  notes      TEXT,
  photo_urls_json TEXT,                  -- 旅行照片 URL 数组 JSON（1.4.6）
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);

-- 证件/保单到期（共享）
CREATE TABLE IF NOT EXISTS certificates (
  id                 TEXT PRIMARY KEY,
  name               TEXT NOT NULL,
  cert_type          TEXT,
  expiry_date        TEXT NOT NULL,
  remind_days_before INTEGER NOT NULL DEFAULT 30,
  notes              TEXT,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  deleted_at         TEXT,
  change_seq         INTEGER NOT NULL DEFAULT 0
);

-- ============================================================
-- 私有表（仅 owner 可见；owner_id 为空表示共享事件生成、全家可见）
-- ============================================================

-- 目标（私有）
CREATE TABLE IF NOT EXISTS goals (
  id            TEXT PRIMARY KEY,
  owner_id      TEXT NOT NULL REFERENCES members(id),
  title         TEXT NOT NULL,
  goal_type     TEXT NOT NULL CHECK (goal_type IN ('finance','sleep','screen','milestone')),
  target_value  REAL NOT NULL,
  current_value REAL NOT NULL DEFAULT 0,   -- 派生缓存，规则引擎重算
  unit          TEXT,
  deadline      TEXT,
  status        TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','done','archived')),
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT,
  change_seq    INTEGER NOT NULL DEFAULT 0
);

-- 待办（私有；owner_id 为空 = 共享事件待办，全家可见）
CREATE TABLE IF NOT EXISTS todos (
  id           TEXT PRIMARY KEY,
  owner_id     TEXT REFERENCES members(id),
  title        TEXT NOT NULL,
  goal_id      TEXT REFERENCES goals(id) ON DELETE SET NULL,
  course_id    TEXT,
  assignee_id  TEXT REFERENCES members(id) ON DELETE SET NULL,
  source_type  TEXT NOT NULL DEFAULT 'manual'
                 CHECK (source_type IN ('manual','auto_oil','auto_sub','auto_cert')),
  source_key   TEXT,                      -- 自动待办去重键
  is_top_focus INTEGER NOT NULL DEFAULT 0,
  due_date     TEXT,
  is_completed INTEGER NOT NULL DEFAULT 0,
  completed_at TEXT,                        -- 最近一次标记完成的时间（UTC ISO）；未完成时为 NULL
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT,
  change_seq   INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_todos_source_key
  ON todos(source_key) WHERE source_key IS NOT NULL AND deleted_at IS NULL;

-- 作息与屏幕（私有）
CREATE TABLE IF NOT EXISTS daily_metrics (
  owner_id          TEXT NOT NULL REFERENCES members(id),
  metric_date       TEXT NOT NULL,        -- YYYY-MM-DD
  sleep_start       TEXT,
  sleep_end         TEXT,
  sleep_duration_min INTEGER,
  screen_time_min   INTEGER,
  top_apps_json     TEXT,
  source            TEXT NOT NULL DEFAULT 'auto' CHECK (source IN ('auto','manual')),
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL,
  deleted_at        TEXT,
  change_seq        INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (owner_id, metric_date)
);

-- AI 周报（私有）
CREATE TABLE IF NOT EXISTS weekly_reports (
  id                TEXT PRIMARY KEY,
  owner_id          TEXT NOT NULL REFERENCES members(id),
  week_start_date   TEXT NOT NULL,
  summary_markdown  TEXT NOT NULL,
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL,
  deleted_at        TEXT,
  change_seq        INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_weekly_owner_week
  ON weekly_reports(owner_id, week_start_date) WHERE deleted_at IS NULL;

-- 收集箱（私有，支持文字、链接与附图）
CREATE TABLE IF NOT EXISTS inbox (
  id           TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL REFERENCES members(id),
  content      TEXT NOT NULL,
  source       TEXT NOT NULL DEFAULT 'manual' CHECK (source IN ('share','manual')),
  kind         TEXT NOT NULL DEFAULT 'text' CHECK (kind IN ('text','link','image_ref')),
  image_url    TEXT,
  url          TEXT,
  processed_at TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT,
  change_seq   INTEGER NOT NULL DEFAULT 0
);

-- 家庭留言板（共享，方便家人互相沟通留言，支持附图）
CREATE TABLE IF NOT EXISTS family_messages (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  author_name TEXT NOT NULL,
  content     TEXT NOT NULL,
  image_url   TEXT,
  is_pinned   INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT,
  change_seq  INTEGER NOT NULL DEFAULT 0
);

-- ============================================================
-- v3 新增表（P1：课表 / 考试 / 月度预算 / 个人设置 / AI 对话）
-- ============================================================

-- 课表（本人可写，家人只读可见）
CREATE TABLE IF NOT EXISTS courses (
  id           TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL REFERENCES members(id),
  name         TEXT NOT NULL,
  teacher      TEXT,
  location     TEXT,
  weekday      INTEGER NOT NULL CHECK (weekday BETWEEN 1 AND 7),
  start_period INTEGER NOT NULL CHECK (start_period >= 1),
  end_period   INTEGER NOT NULL CHECK (end_period >= start_period),
  start_week   INTEGER NOT NULL DEFAULT 1,
  end_week     INTEGER NOT NULL DEFAULT 18,
  parity       TEXT NOT NULL DEFAULT 'all' CHECK (parity IN ('all','odd','even')),
  color        TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT,
  change_seq   INTEGER NOT NULL DEFAULT 0
);

-- 考试倒计时与复习计划（私有）
CREATE TABLE IF NOT EXISTS exams (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT NOT NULL REFERENCES members(id),
  name             TEXT NOT NULL,
  exam_date        TEXT NOT NULL,
  review_plan_json TEXT,
  notes            TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  deleted_at       TEXT,
  change_seq       INTEGER NOT NULL DEFAULT 0
);

-- 月度分类预算（私有）
CREATE TABLE IF NOT EXISTS budgets (
  id         TEXT PRIMARY KEY,
  owner_id   TEXT NOT NULL REFERENCES members(id),
  month      TEXT NOT NULL,               -- YYYY-MM
  category   TEXT NOT NULL,               -- '总预算' 或具体分类名
  amount     REAL NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_budgets_owner_month_cat
  ON budgets(owner_id, month, category) WHERE deleted_at IS NULL;

-- 成员个性化配置（私有，换机登录自动恢复）
CREATE TABLE IF NOT EXISTS member_settings (
  owner_id           TEXT PRIMARY KEY REFERENCES members(id),
  theme              TEXT,
  font_scale         REAL,
  tab_order_json     TEXT,
  notify_prefs_json  TEXT,
  quiet_hours        TEXT,
  weather_city       TEXT,
  weather_province   TEXT,                -- 地区：省（短名，如 四川；1.4.6，按地区抓油价/天气用）
  weather_district   TEXT,                -- 地区：区县（短名，如 简阳；1.4.6）
  interest_tags_json TEXT,
  scene_mode         TEXT NOT NULL DEFAULT 'student' CHECK (scene_mode IN ('standard','student','elder')),
  term_start_date    TEXT,                -- YYYY-MM-DD 学期第一周周一
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  deleted_at         TEXT,
  change_seq         INTEGER NOT NULL DEFAULT 0
);

-- AI 助手对话记录（私有，含每日 token 统计）
CREATE TABLE IF NOT EXISTS model_usage (
  id INTEGER PRIMARY KEY,
  owner_id TEXT NOT NULL REFERENCES members(id),
  feature TEXT NOT NULL,
  prompt INTEGER NOT NULL,
  completion INTEGER NOT NULL,
  total INTEGER NOT NULL,
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_model_window ON model_usage(owner_id,created_at);

-- 1.4.7 成员个人大模型配置（BYOK）：api_key_cipher 为 AES-256-GCM 密文（v1:iv:tag:cipher），绝不存明文
CREATE TABLE IF NOT EXISTS member_llm_configs (
  member_id      TEXT PRIMARY KEY REFERENCES members(id),
  api_key_cipher TEXT,
  base_url       TEXT,
  model          TEXT,
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS action_receipts (
  action_key TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL REFERENCES members(id),
  result_id TEXT NOT NULL,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ai_messages (
  id              TEXT PRIMARY KEY,
  owner_id        TEXT NOT NULL REFERENCES members(id),
  conversation_id TEXT NOT NULL,
  role            TEXT NOT NULL CHECK (role IN ('user','assistant','system')),
  content         TEXT NOT NULL,
  -- 1.4.4：user 消息附带的图片引用 JSON（/api/uploads/... 路径数组，绝不存 base64）；旧库由 migrateExtraColumns 补列
  images_json     TEXT,
  -- 1.4.4：assistant 消息本轮 Context Gateway 命中的生活数据域 LifeDomainInfo[]（JSON）；旧库由 migrateExtraColumns 补列
  data_domains_json TEXT,
  -- 1.4.7：消息所属功能域（chat / plan；旧库由 migrateExtraColumns 补列，默认 chat）
  feature         TEXT NOT NULL DEFAULT 'chat',
  tokens_used     INTEGER NOT NULL DEFAULT 0,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  deleted_at      TEXT
);

-- AI 可执行动作证据链（生成时落库为 proposed；提交/撤销时更新状态、回执与结果）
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
  status TEXT NOT NULL DEFAULT 'proposed', -- proposed | committed | undone | cancelled
  receipt_json TEXT,
  result_id TEXT,
  committed_at TEXT,
  undone_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_ai_actions_member ON ai_actions(member_id, created_at);
CREATE INDEX IF NOT EXISTS idx_ai_actions_message ON ai_actions(message_id);

-- ============================================================
-- v3 P2 家庭协作与扩展表（心愿单 / 共享日历 / 购物清单 / 家务轮值 / 成绩 GPA）
-- ============================================================

-- 心愿单与价格跟踪（私有）
CREATE TABLE IF NOT EXISTS wishlist_items (
  id                 TEXT PRIMARY KEY,
  owner_id           TEXT NOT NULL REFERENCES members(id),
  title              TEXT NOT NULL,
  url                TEXT,
  platform           TEXT,
  current_price      REAL,
  target_price       REAL,
  price_history_json TEXT,
  status             TEXT NOT NULL DEFAULT 'watching' CHECK (status IN ('watching','bought','dropped')),
  last_checked_at    TEXT,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  deleted_at         TEXT,
  change_seq         INTEGER NOT NULL DEFAULT 0
);

-- 共享日历与纪念日/倒数日（全家共享）
CREATE TABLE IF NOT EXISTS family_events (
  id              TEXT PRIMARY KEY,
  owner_id        TEXT NOT NULL REFERENCES members(id),
  title           TEXT NOT NULL,
  event_date      TEXT NOT NULL,
  lunar_flag      INTEGER NOT NULL DEFAULT 0,
  repeat_yearly   INTEGER NOT NULL DEFAULT 0,
  category        TEXT,
  notes           TEXT,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  deleted_at      TEXT,
  change_seq      INTEGER NOT NULL DEFAULT 0
);

-- 共享购物清单（全家共享：认领 + 打勾）
CREATE TABLE IF NOT EXISTS shopping_items (
  id         TEXT PRIMARY KEY,
  owner_id   TEXT NOT NULL REFERENCES members(id),
  title      TEXT NOT NULL,
  qty        TEXT,
  added_by   TEXT,
  claimed_by TEXT,
  is_done    INTEGER NOT NULL DEFAULT 0,
  source_recipe_id TEXT,                  -- 1.4.9：来自哪道菜谱的缺料（可空）
  from_pantry      INTEGER NOT NULL DEFAULT 0, -- 1.4.9：是否从冰箱库存直接转进购物清单
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);

-- 家务轮值（全家共享：按周自动轮转）
CREATE TABLE IF NOT EXISTS chores (
  id            TEXT PRIMARY KEY,
  title         TEXT NOT NULL,
  rotation_json TEXT NOT NULL,            -- JSON 数组：["我", "妈妈", "爸爸"]
  week_anchor   TEXT NOT NULL,            -- 轮转起始周一 YYYY-MM-DD
  notes         TEXT,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT,
  change_seq    INTEGER NOT NULL DEFAULT 0
);

-- 成绩与 GPA（严格仅自己可见）
CREATE TABLE IF NOT EXISTS grades (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  course_name TEXT NOT NULL,
  score       REAL NOT NULL,
  credit      REAL NOT NULL,
  semester    TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT,
  change_seq  INTEGER NOT NULL DEFAULT 0
);

-- 用药与体检提醒（家庭共享，方便子女协助长辈设置与查看服药打卡）
CREATE TABLE IF NOT EXISTS medications (
  id            TEXT PRIMARY KEY,
  owner_id      TEXT NOT NULL REFERENCES members(id),
  person_name   TEXT NOT NULL,
  med_name      TEXT NOT NULL,
  dosage        TEXT,
  schedule_time TEXT NOT NULL,            -- 如 "08:00, 20:00"
  taken_slots_json TEXT,
  last_taken_date TEXT,                   -- YYYY-MM-DD 今日已服打卡
  notes         TEXT,
  is_active     INTEGER NOT NULL DEFAULT 1,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT,
  change_seq    INTEGER NOT NULL DEFAULT 0
);

-- 快递包裹记录（私有）
CREATE TABLE IF NOT EXISTS packages (
  id              TEXT PRIMARY KEY,
  owner_id        TEXT NOT NULL REFERENCES members(id),
  title           TEXT NOT NULL,
  carrier         TEXT,
  tracking_no     TEXT NOT NULL,
  status          TEXT NOT NULL DEFAULT 'in_transit' CHECK (status IN ('in_transit','pickup','delivered')),
  notes           TEXT,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  deleted_at      TEXT,
  change_seq      INTEGER NOT NULL DEFAULT 0
);

-- ============================================================
-- v1.4.9 家庭厨房（全部共享：全家可见、可读写；owner_id 仅作记录人留痕）
-- ============================================================

-- 冰箱库存
CREATE TABLE IF NOT EXISTS pantry_items (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  name        TEXT NOT NULL,
  qty         TEXT,
  category    TEXT,        -- 蔬菜/肉蛋/乳品/主食/调料/水果/冷冻/其他（自由文本）
  expiry_date TEXT,        -- YYYY-MM-DD，可空
  location    TEXT,        -- 冷藏/冷冻/常温/橱柜（自由文本）
  note        TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT,
  change_seq  INTEGER NOT NULL DEFAULT 0
);

-- 菜谱
CREATE TABLE IF NOT EXISTS recipes (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT NOT NULL REFERENCES members(id),
  name             TEXT NOT NULL,
  category         TEXT,
  ingredients_json TEXT NOT NULL DEFAULT '[]',   -- JSON: [{"name":"番茄","qty":"2个"}]
  steps            TEXT,                          -- 多行文本，一行一步
  notes            TEXT,
  is_favorite      INTEGER NOT NULL DEFAULT 0,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  deleted_at       TEXT,
  change_seq       INTEGER NOT NULL DEFAULT 0
);

-- 餐单
CREATE TABLE IF NOT EXISTS meal_plans (
  id         TEXT PRIMARY KEY,
  owner_id   TEXT NOT NULL REFERENCES members(id),
  plan_date  TEXT NOT NULL,       -- YYYY-MM-DD
  meal_type  TEXT NOT NULL DEFAULT 'dinner' CHECK (meal_type IN ('breakfast','lunch','dinner')),
  title      TEXT NOT NULL,
  recipe_id  TEXT,
  notes      TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);

-- 食材别名（alias=西红柿 → canonical=番茄）
CREATE TABLE IF NOT EXISTS ingredient_aliases (
  id         TEXT PRIMARY KEY,
  owner_id   TEXT NOT NULL REFERENCES members(id),
  alias      TEXT NOT NULL,
  canonical  TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);

-- 周期记账规则（私有）：按 day_of_month 每月自动生成一笔账单
CREATE TABLE IF NOT EXISTS recurring_rules (
  id           TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL REFERENCES members(id),
  name         TEXT NOT NULL,
  amount       REAL NOT NULL,
  type         TEXT NOT NULL CHECK (type IN ('expense','income')),
  category     TEXT,
  note         TEXT,
  day_of_month INTEGER NOT NULL CHECK (day_of_month BETWEEN 1 AND 31),
  start_date   TEXT NOT NULL,
  end_date     TEXT,
  is_active    INTEGER NOT NULL DEFAULT 1,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT,
  change_seq   INTEGER NOT NULL DEFAULT 0
);

-- 家庭相册（共享，owner_id 仅作上传人留痕）
CREATE TABLE IF NOT EXISTS family_photos (
  id         TEXT PRIMARY KEY,
  owner_id   TEXT NOT NULL REFERENCES members(id),
  caption    TEXT,
  photo_url  TEXT NOT NULL,
  taken_at   TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  change_seq INTEGER NOT NULL DEFAULT 0
);

-- 专注记录（私有）
CREATE TABLE IF NOT EXISTS focus_sessions (
  id           TEXT PRIMARY KEY,
  owner_id     TEXT NOT NULL REFERENCES members(id),
  task         TEXT,
  started_at   TEXT NOT NULL,
  ended_at     TEXT,
  duration_sec INTEGER NOT NULL DEFAULT 0,
  note         TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT,
  change_seq   INTEGER NOT NULL DEFAULT 0
);

-- ============================================================
-- 同步游标辅助：按 updated_at 检索的索引
-- ============================================================
CREATE INDEX IF NOT EXISTS ix_messages_updated     ON family_messages(updated_at);
CREATE INDEX IF NOT EXISTS ix_transactions_updated ON transactions(updated_at);
CREATE INDEX IF NOT EXISTS ix_todos_updated        ON todos(updated_at);
CREATE INDEX IF NOT EXISTS ix_goals_updated        ON goals(updated_at);
CREATE INDEX IF NOT EXISTS ix_inbox_updated        ON inbox(updated_at);
CREATE INDEX IF NOT EXISTS ix_metrics_updated      ON daily_metrics(updated_at);
CREATE INDEX IF NOT EXISTS ix_reports_updated      ON weekly_reports(updated_at);
CREATE INDEX IF NOT EXISTS ix_trips_updated        ON trips(updated_at);
CREATE INDEX IF NOT EXISTS ix_subs_updated         ON subscriptions(updated_at);
CREATE INDEX IF NOT EXISTS ix_assets_updated       ON assets(updated_at);
CREATE INDEX IF NOT EXISTS ix_certs_updated        ON certificates(updated_at);
CREATE INDEX IF NOT EXISTS ix_briefings_updated    ON daily_briefings(updated_at);
CREATE INDEX IF NOT EXISTS ix_courses_updated      ON courses(updated_at);
CREATE INDEX IF NOT EXISTS ix_exams_updated        ON exams(updated_at);
CREATE INDEX IF NOT EXISTS ix_budgets_updated      ON budgets(updated_at);
CREATE INDEX IF NOT EXISTS ix_settings_updated     ON member_settings(updated_at);
CREATE INDEX IF NOT EXISTS ix_ai_msgs_owner_conv   ON ai_messages(owner_id, conversation_id, created_at);
CREATE INDEX IF NOT EXISTS ix_ai_msgs_owner_day    ON ai_messages(owner_id, created_at);
CREATE INDEX IF NOT EXISTS ix_pantry_updated       ON pantry_items(updated_at);
CREATE INDEX IF NOT EXISTS ix_recipes_updated      ON recipes(updated_at);
CREATE INDEX IF NOT EXISTS ix_meal_plans_updated   ON meal_plans(updated_at);
CREATE INDEX IF NOT EXISTS ix_ing_aliases_updated  ON ingredient_aliases(updated_at);
CREATE INDEX IF NOT EXISTS ix_recurring_rules_updated ON recurring_rules(updated_at);
CREATE INDEX IF NOT EXISTS ix_family_photos_updated   ON family_photos(updated_at);
CREATE INDEX IF NOT EXISTS ix_focus_sessions_updated  ON focus_sessions(updated_at);
