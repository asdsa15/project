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
  kind            TEXT NOT NULL DEFAULT 'payment' CHECK (kind IN ('payment','transfer','red_packet','refund','auto_debit')),
  counterparty    TEXT,
  category_source TEXT,
  related_txn_no  TEXT,
  -- B1 账单判断：可信渠道交易号（支付事件 resolve / AI 收件箱入账时回填；旧数据保持 NULL，不回填不批量重算）
  channel_txn_no  TEXT,
  -- v1.7 §4.1：本人主动共享标记（0=私有，默认；1=共享给家庭只读账本视图）。只有 owner 本人可切换。
  is_shared       INTEGER NOT NULL DEFAULT 0 CHECK (is_shared IN (0,1)),
  occurred_at     TEXT NOT NULL,
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL,
  deleted_at      TEXT,
  change_seq      INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_transactions_dedup
  ON transactions(dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL;


-- v1.6 A 记账准确性：支付事件收件箱（私有，按 owner_id 隔离）
-- 红包/自动扣款/转账/退款/内部划转等先落事件；红包与缺金额项 needs_amount=1，补金额后才生成 transactions
-- status: pending(待补金额/待处理) / recorded(已记录但不计收支，如内部划转) / resolved(已补金额并关联交易或无需记账) / ignored(已忽略)
CREATE TABLE IF NOT EXISTS payment_events (
  id                  TEXT PRIMARY KEY,
  owner_id            TEXT NOT NULL REFERENCES members(id),
  kind                TEXT NOT NULL DEFAULT 'payment' CHECK (kind IN ('payment','transfer','red_packet','refund','auto_debit','internal_move')),
  direction           TEXT NOT NULL DEFAULT 'unknown' CHECK (direction IN ('expense','income','refund','unknown')),
  status              TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','recorded','resolved','ignored')),
  amount_cents        INTEGER,
  needs_amount        INTEGER NOT NULL DEFAULT 0 CHECK (needs_amount IN (0,1)),
  exclude_from_ledger INTEGER NOT NULL DEFAULT 0 CHECK (exclude_from_ledger IN (0,1)),
  channel             TEXT NOT NULL DEFAULT 'manual',
  source              TEXT NOT NULL DEFAULT 'manual',
  package_name        TEXT,
  merchant            TEXT,
  counterparty        TEXT,
  note                TEXT,
  transaction_no      TEXT,
  related_txn_no      TEXT,
  dedup_hash          TEXT,
  rule_version        TEXT,
  raw_text            TEXT,
  occurred_at         TEXT NOT NULL,
  resolved_at         TEXT,
  linked_txn_id       TEXT,
  -- B1：忽略前的状态（pending/recorded），用于取消忽略时精确还原；旧数据保持 NULL
  ignored_prev_status TEXT,
  created_at          TEXT NOT NULL,
  updated_at          TEXT NOT NULL,
  deleted_at          TEXT,
  change_seq          INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_payment_events_dedup
  ON payment_events(owner_id, dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_payment_events_owner_status
  ON payment_events(owner_id, status, occurred_at);

-- 周期订阅（共享）
CREATE TABLE IF NOT EXISTS subscriptions (
  id                TEXT PRIMARY KEY,
  name              TEXT NOT NULL,
  amount            REAL NOT NULL,
  billing_cycle     TEXT NOT NULL CHECK (billing_cycle IN ('monthly','quarterly','yearly','weekly')),
  next_billing_date TEXT NOT NULL,
  remind_days_before INTEGER NOT NULL DEFAULT 3,
  is_active         INTEGER NOT NULL DEFAULT 1,
  category          TEXT,
  trial_end_date    TEXT,
  auto_renew        INTEGER NOT NULL DEFAULT 1,
  notes             TEXT,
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
  depreciation_method TEXT DEFAULT 'straight_line',
  warranty_expiry    TEXT,
  warranty_remind_days INTEGER DEFAULT 30,
  warranty_notes     TEXT,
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
  owner_id   TEXT,                       -- v1.7 创建人；NULL = 家庭历史（未标记成员）
  visibility TEXT NOT NULL DEFAULT 'family' CHECK (visibility IN ('family','self')),
  rev        INTEGER NOT NULL DEFAULT 1, -- v1.7 乐观锁修订号
  companion_ids_json TEXT DEFAULT '[]',  -- v1.7 同行成员 id 数组 JSON
  visit_type TEXT NOT NULL DEFAULT 'travel',   -- v2.0 足迹多状态：residence/work/travel/business/transit/pass
  transport_mode TEXT NOT NULL DEFAULT 'other', -- v2.0 航线交通方式：plane/train/car/other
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
                 CHECK (source_type IN ('manual','auto_oil','auto_sub','auto_cert','auto_bill')),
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
  source            TEXT NOT NULL DEFAULT 'auto' CHECK (source IN ('auto','manual','screenshot_ai','huawei_health','health_connect','csv_import')),
  steps             INTEGER,              -- 1.6 手环/健康：步数
  resting_hr        INTEGER,              -- 1.6 手环/健康：静息心率（次/分）
  sleep_score       INTEGER,              -- 1.6 手环/健康：睡眠评分（0-100）
  sleep_minutes     INTEGER,              -- 1.6 手环/健康：睡眠时长（分钟，归醒来日；与 sleep_duration_min 同步）
  source_device     TEXT,                 -- 1.6 来源设备/文件标签
  source_priority   INTEGER NOT NULL DEFAULT 0, -- 1.6 来源优先级（厂商 SDK > CSV > 截图 > 自动 > 手动）
  recorded_at       TEXT,                 -- 1.6 记录/采集时间（ISO8601 UTC）；冲突时同优先级取较新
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
  organize_status TEXT CHECK (organize_status IN ('pending','processing','done')),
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
  seq         INTEGER,                    -- v1.7 发送序号（独立计数器，单调递增）
  pinned_by   TEXT,                       -- v1.7 置顶操作人
  pinned_at   TEXT,                       -- v1.7 置顶时间
  edited_at   TEXT,                       -- v1.7 正文/图片编辑时间
  reply_to_id TEXT,                       -- v1.9 引用原消息 ID
  mentions_json TEXT DEFAULT '[]',        -- v1.9 被提及成员 ID 数组
  linked_entity_type TEXT,                -- v1.9 关联任务类型（handoff/todo/...）
  linked_entity_id TEXT,                  -- v1.9 关联任务 ID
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
  node_type        TEXT NOT NULL DEFAULT 'exam',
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
  period_type TEXT NOT NULL DEFAULT 'month', -- v2.0 预算周期：month / week / semester
  period_start TEXT,
  period_end TEXT,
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
  persona_json       TEXT,                -- 1.6 A.6：AI 人设（预设/语气/自定义块，JSON，见 lib/persona.ts）
  human_json         TEXT,                -- 1.6 A.6：用户画像与临时约束（JSON；constraints 带可选 expires_on）
  ai_caps_json       TEXT,                -- 1.6 A.6.6：成员级 AI 能力开关（web_search / personal_data，缺省均开启）
  home_json          TEXT DEFAULT NULL,   -- v1.7 个人首页偏好 JSON（服务端只存不解释）
  music_bg_json      TEXT DEFAULT NULL,   -- v2.5.15 音乐播放器背景偏好 JSON（cover/builtin/custom + 裁剪定位 + 遮罩强度）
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

-- v1.8.1 管理员按成员治理配置：独立窗口 token 限额（NULL = 用全局默认）+ 是否允许个人 BYOK Key
CREATE TABLE IF NOT EXISTS member_quotas (
  owner_id           TEXT PRIMARY KEY REFERENCES members(id),
  window_token_limit REAL,
  allow_byok         INTEGER NOT NULL DEFAULT 1,
  updated_at         TEXT NOT NULL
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
  -- v1.8.1：推理模型思考过程（仅展示，不参与对话历史 content）
  reasoning_content TEXT,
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
  barcode            TEXT,                          -- v1.6 条码（EAN/UPC/店内码），用于扫码/条码查询本地价史
  price_source       TEXT,                          -- v1.6 最近一次价格来源：manual/screenshot/scan/import
  product_url        TEXT,                          -- v1.8.1 商品原链接（粘贴分享文案/链接解析得到）
  image_url          TEXT,                          -- v1.8.1 商品封面图（可选）
  status             TEXT NOT NULL DEFAULT 'watching' CHECK (status IN ('watching','bought','dropped')),
  last_checked_at    TEXT,
  created_at         TEXT NOT NULL,
  updated_at         TEXT NOT NULL,
  deleted_at         TEXT,
  change_seq         INTEGER NOT NULL DEFAULT 0
);

-- v1.6 心愿单目标价提醒（私有，按 dedup_key 幂等：同一商品同一目标价只提醒一次）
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
  stock_qty     REAL,                     -- v1.6 当前余药量（可空=未知）
  stock_unit    TEXT,                     -- v1.6 余药单位（片/粒/袋…）
  dose_per_take REAL DEFAULT 1,           -- v1.6 每次服药消耗量
  refill_remind_days INTEGER DEFAULT 7,   -- v1.6 余量 ≤ N 天时提醒续方
  refill_remind INTEGER DEFAULT 1,        -- v1.6 续方提醒开关（0=关闭提醒）
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT,
  change_seq    INTEGER NOT NULL DEFAULT 0
);

-- v1.6 服药打卡日志（专用接口 /api/medications/:id/take 写入；唯一键防重复，撤销为软删后重打会复活同一行）
CREATE TABLE IF NOT EXISTS medication_logs (
  id            TEXT PRIMARY KEY,
  owner_id      TEXT NOT NULL REFERENCES members(id),
  medication_id TEXT NOT NULL REFERENCES medications(id),
  slot          TEXT NOT NULL,            -- 规范化的 HH:mm（北京时间）
  taken_date    TEXT NOT NULL,            -- YYYY-MM-DD（北京时间日历日）
  taken_at      TEXT NOT NULL,            -- ISO 时间（实际打卡时刻）
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL,
  deleted_at    TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_medication_logs_unique ON medication_logs(medication_id, taken_date, slot);
CREATE INDEX IF NOT EXISTS idx_medication_logs_owner_date ON medication_logs(owner_id, taken_date);

-- 快递包裹记录（私有）
CREATE TABLE IF NOT EXISTS packages (
  id              TEXT PRIMARY KEY,
  owner_id        TEXT NOT NULL REFERENCES members(id),
  title           TEXT NOT NULL,
  carrier         TEXT,
  tracking_no     TEXT NOT NULL,
  status          TEXT NOT NULL DEFAULT 'in_transit' CHECK (status IN ('in_transit','pickup','delivered')),
  notes           TEXT,
  phone_tail      TEXT,                              -- v1.8.1 收件人手机尾号（4 位，查物流验证用）
  pickup_code     TEXT,                              -- v1.8.1 取件码（独立字段，便于高亮复制）
  pickup_station  TEXT,                              -- v1.8.1 驿站/快递柜位置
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
  min_qty     REAL NOT NULL DEFAULT 0, -- v1.6 低库存预警阈值（0=不启用）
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

-- ============================================================
-- LifeOS v1.6 报告快照（日/周/月固定结构报告 + 版本审计）
-- 同一 owner+period_type+period_key 仅一条 is_current=1；force 重算生成新版本，旧版本保留。
-- ============================================================
CREATE TABLE IF NOT EXISTS report_snapshots (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT NOT NULL REFERENCES members(id),
  period_type      TEXT NOT NULL CHECK (period_type IN ('daily','weekly','monthly')),
  period_key       TEXT NOT NULL,
  period_start     TEXT NOT NULL,
  period_end       TEXT NOT NULL,
  timezone         TEXT NOT NULL DEFAULT 'Asia/Shanghai',
  version          INTEGER NOT NULL DEFAULT 1,
  is_current       INTEGER NOT NULL DEFAULT 1,
  status           TEXT NOT NULL DEFAULT 'ok' CHECK (status IN ('ok','degraded')),
  degraded         INTEGER NOT NULL DEFAULT 0,
  degraded_reason  TEXT,
  degraded_message TEXT,
  llm_used         INTEGER NOT NULL DEFAULT 0,
  llm_model        TEXT,
  report_json      TEXT NOT NULL,
  facts_json       TEXT NOT NULL,
  summary_markdown TEXT NOT NULL,
  word_count       INTEGER NOT NULL DEFAULT 0,
  word_limit       INTEGER NOT NULL DEFAULT 0,
  truncated        INTEGER NOT NULL DEFAULT 0,
  generated_by     TEXT NOT NULL DEFAULT 'manual',
  created_at       TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_report_snapshots_current
  ON report_snapshots(owner_id, period_type, period_key) WHERE is_current = 1;
CREATE INDEX IF NOT EXISTS ix_report_snapshots_history
  ON report_snapshots(owner_id, period_type, period_key, version DESC);
CREATE INDEX IF NOT EXISTS ix_report_snapshots_owner_created
  ON report_snapshots(owner_id, created_at DESC);

-- 显式记忆（1.6 A.6：只存用户明确要求记住的内容；私有，仅本人可读写；不进通用同步表）
CREATE TABLE IF NOT EXISTS member_memories (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  content     TEXT NOT NULL,
  category    TEXT NOT NULL DEFAULT 'preference',
  source      TEXT NOT NULL DEFAULT 'explicit',   -- 仅 explicit；保留列以便未来扩展
  active      INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
  expires_at  TEXT,                               -- ISO UTC；到点自动失效（不物理删除）
  revoked_at  TEXT,                               -- 撤销时间（软撤销）
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT
);
CREATE INDEX IF NOT EXISTS ix_memories_owner ON member_memories(owner_id, active, deleted_at);

-- v1.7 服务端资源契约新增表
-- 1) homework：家庭作业（hybrid：自己或家庭共享）
CREATE TABLE IF NOT EXISTS homework (
  id             TEXT PRIMARY KEY,
  owner_id       TEXT REFERENCES members(id), -- hybrid：NULL = 家庭共享作业
  course_id      TEXT,
  title          TEXT NOT NULL,
  description    TEXT,
  due_date       TEXT,
  due_time       TEXT,
  submit_status  TEXT NOT NULL DEFAULT 'pending' CHECK (submit_status IN ('pending','submitted','graded')),
  resource_url   TEXT,
  attachment_url TEXT,
  submitted_at   TEXT,
  grade          TEXT,
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL,
  deleted_at     TEXT
);
CREATE INDEX IF NOT EXISTS ix_homework_owner ON homework(owner_id, created_at);

-- 2) shift_templates：班次模板（private：仅本人）
CREATE TABLE IF NOT EXISTS shift_templates (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  name        TEXT NOT NULL,
  start_time  TEXT NOT NULL,
  end_time    TEXT NOT NULL,
  cross_day   INTEGER NOT NULL DEFAULT 0,
  start_date  TEXT,
  cycle_days  INTEGER NOT NULL DEFAULT 7,
  color       TEXT,
  notes       TEXT,
  is_active   INTEGER NOT NULL DEFAULT 1,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT
);
CREATE INDEX IF NOT EXISTS ix_shift_templates_owner ON shift_templates(owner_id);

-- 3) shift_exceptions：排班例外（private：仅本人）
CREATE TABLE IF NOT EXISTS shift_exceptions (
  id             TEXT PRIMARY KEY,
  owner_id       TEXT NOT NULL REFERENCES members(id),
  template_id    TEXT NOT NULL,
  date           TEXT NOT NULL,
  kind           TEXT NOT NULL DEFAULT 'override' CHECK (kind IN ('swap','cancel','override')),
  override_start TEXT,
  override_end   TEXT,
  note           TEXT,
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL,
  deleted_at     TEXT
);
CREATE INDEX IF NOT EXISTS ix_shift_exceptions_owner ON shift_exceptions(owner_id, date);

-- 4) task_handoffs：任务交接（shared 只读：generic 写入一律拒绝，走 /api/task-handoffs 自定义路由）
CREATE TABLE IF NOT EXISTS task_handoffs (
  id          TEXT PRIMARY KEY,
  owner_id    TEXT NOT NULL REFERENCES members(id),
  assignee_id TEXT NOT NULL REFERENCES members(id),
  title       TEXT NOT NULL,
  source_type TEXT DEFAULT 'task',
  source_id   TEXT,
  due_date    TEXT,
  note        TEXT,
  status      TEXT DEFAULT 'offered' CHECK (status IN ('offered','accepted','declined','withdrawn','completed')),
  version     INTEGER DEFAULT 1,
  accepted_by TEXT,
  receipt_no  TEXT,
  responded_at TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT
);
CREATE INDEX IF NOT EXISTS ix_task_handoffs_assignee ON task_handoffs(assignee_id, status);

-- 5) trip_participants：同行成员关联表（PK (trip_id, member_id)，跟随父行程可见性）
CREATE TABLE IF NOT EXISTS trip_participants (
  trip_id    TEXT NOT NULL REFERENCES trips(id),
  member_id  TEXT NOT NULL REFERENCES members(id),
  status     TEXT NOT NULL DEFAULT 'confirmed' CHECK (status IN ('confirmed','declined')),
  hidden     INTEGER NOT NULL DEFAULT 0,
  updated_by TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  deleted_at TEXT,
  PRIMARY KEY (trip_id, member_id)
);
CREATE INDEX IF NOT EXISTS ix_trip_participants_member ON trip_participants(member_id);

-- 6) trip_memories：旅行回忆（跟随父行程可见性；owner_id = 创建者）
CREATE TABLE IF NOT EXISTS trip_memories (
  id          TEXT PRIMARY KEY,
  trip_id     TEXT NOT NULL REFERENCES trips(id),
  owner_id    TEXT NOT NULL REFERENCES members(id),
  content     TEXT DEFAULT '',
  image_url   TEXT,
  created_at  TEXT NOT NULL,
  updated_at  TEXT NOT NULL,
  deleted_at  TEXT
);
CREATE INDEX IF NOT EXISTS ix_trip_memories_trip ON trip_memories(trip_id);

-- v1.7 消息发送序号计数器（全局单调递增，独立于各表变更序号；不随软删/恢复重置）
CREATE TABLE IF NOT EXISTS message_seq_counter (
  id     INTEGER PRIMARY KEY CHECK (id = 1),
  value  INTEGER NOT NULL DEFAULT 0
);
INSERT OR IGNORE INTO message_seq_counter(id, value) VALUES (1, 0);

-- v1.7 P1.3 固定开销：对「某一次」预期扣款的调整（跳过本次 / 改当次金额 / 撤销），只影响预测清单。
-- 主键 (source_kind, source_id, due_date) = occurrence 键；不写 transactions/ledger，不改规则默认金额。
-- 归属：subscription 为家庭共享调整；recurring 仅规则 owner 本人可写/可见（由接口层校验）。
CREATE TABLE IF NOT EXISTS fixed_cost_adjustments (
  source_kind      TEXT NOT NULL CHECK (source_kind IN ('subscription','recurring')),
  source_id        TEXT NOT NULL,
  due_date         TEXT NOT NULL,
  owner_id         TEXT NOT NULL,               -- 最近一次操作的成员（审计）
  skipped          INTEGER NOT NULL DEFAULT 0 CHECK (skipped IN (0,1)),
  override_amount  REAL,                        -- 覆盖本期金额（元）；NULL = 沿用来源默认金额
  version          INTEGER NOT NULL DEFAULT 1,  -- 乐观锁版本：0=无调整，每次写 +1（撤销不归零）
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  PRIMARY KEY (source_kind, source_id, due_date)
);
CREATE INDEX IF NOT EXISTS ix_fixed_cost_adjustments_owner ON fixed_cost_adjustments(owner_id);

-- 固定开销调整的幂等记录：同一成员 + 同一 idempotency_key 只写一次，重放返回首次响应。
CREATE TABLE IF NOT EXISTS fixed_cost_adjustment_requests (
  owner_id         TEXT NOT NULL,
  idempotency_key  TEXT NOT NULL,
  fingerprint      TEXT NOT NULL,
  response_json    TEXT NOT NULL,
  created_at       TEXT NOT NULL,
  PRIMARY KEY (owner_id, idempotency_key)
);

-- v1.7 §4.3 权限版本号（每成员 × 每资源）：受影响成员权限变化时 +1，旧端据此清缓存并全量重拉。
-- 首版 MVP 仅 trips：visibility/owner_id 变化、行程软删/恢复时当前全体成员（含操作者）各自 +1。
-- 无行视为 0；updated_at 为最近一次 bump 的 ISO8601 UTC 时间。读写逻辑见 src/lib/perm-versions.ts。
CREATE TABLE IF NOT EXISTS resource_perm_versions (
  member_id  TEXT NOT NULL,
  resource   TEXT NOT NULL,
  version    INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT,
  PRIMARY KEY (member_id, resource)
);

-- v1.7 §4.1 成员分享偏好：按成员一行持久化（与 member_settings 的通用 key/value 同步完全分离，
-- 旧客户端写 member-settings 不会冲掉这里）。prefs_json 只保存「与默认不同的部分 + 未知字段」，
-- 读取时与默认值深合并；version 每次成功 PATCH +1，可用于 expected_version 乐观锁。
CREATE TABLE IF NOT EXISTS member_sharing_prefs (
  member_id   TEXT PRIMARY KEY REFERENCES members(id),
  prefs_json  TEXT NOT NULL DEFAULT '{}',
  version     INTEGER NOT NULL DEFAULT 0,
  updated_at  TEXT
);

-- v1.7 §4.1 历史分享批量收回操作日志（幂等键 operation_id 全局唯一）：
-- 同一 operation_id 重复请求直接返回首次保存的 result_json；不同成员/不同请求体复用 → 409 operation_conflict。
CREATE TABLE IF NOT EXISTS sharing_operations (
  operation_id  TEXT PRIMARY KEY,
  member_id     TEXT NOT NULL,
  resource      TEXT NOT NULL,
  request_json  TEXT NOT NULL,
  result_json   TEXT NOT NULL,
  created_at    TEXT NOT NULL
);

-- ============================================================
-- v1.8–v2.0 增量（lead 统一维护；与 docs/v18/CONTRACT.md §1 一致）
-- ============================================================

-- v1.9 聊天 C4：成员已读游标（单调推进）
CREATE TABLE IF NOT EXISTS member_chat_reads (
  member_id     TEXT PRIMARY KEY REFERENCES members(id),
  last_read_seq INTEGER NOT NULL DEFAULT 0,
  updated_at    TEXT NOT NULL
);

-- v1.9 领域事件总线幂等表：event_key 唯一，防重放重复生成任务/账单
CREATE TABLE IF NOT EXISTS automation_runs (
  id           TEXT PRIMARY KEY,
  event_key    TEXT UNIQUE,
  rule_name    TEXT NOT NULL,
  status       TEXT NOT NULL,
  payload_json TEXT,
  created_at   TEXT NOT NULL
);

-- v1.9 垫付 / 报销 / 退款财务闭环（私有，按 owner_id 隔离）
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

-- v2.0 资产维护计划 / 维护记录 / 资产文档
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

-- v1.8 晨间融合简报的个人摘要区块（按成员 + 日期；与 daily_briefings 解耦，历史无记录时为 null）
CREATE TABLE IF NOT EXISTS briefing_personal_digests (
  owner_id     TEXT NOT NULL,
  brief_date   TEXT NOT NULL,
  digest_json  TEXT NOT NULL,
  generated_at TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (owner_id, brief_date)
);

-- v1.9 聊天消息转任务去重键（family_message → handoff/todo 等）
-- 仅对「家庭聊天消息转交接」兜底去重；普通 task 来源仍由 handoffs.ts 按 (source_type, source_id, due_date) 判定，
-- 允许同来源不同到期日、以及 declined/withdrawn 后重建。
CREATE UNIQUE INDEX IF NOT EXISTS ux_task_handoffs_source
  ON task_handoffs(owner_id, source_type, source_id)
  WHERE source_type = 'family_message' AND source_id IS NOT NULL AND deleted_at IS NULL;

-- ============================================================
-- v2.0 合并版方案增量（公告 / 生活规划 / 足迹多状态）
-- ============================================================

-- 管理员公告：定时生效、按角色/成员定向、展示形式与可关闭/置顶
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

-- 五险一金与个税缴纳记录（按成员私有）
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

-- 校园卡包（饭卡/水卡/电费余额、图书馆借阅到期）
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

-- 租房合同与押金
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

-- 贷款与家庭大额支出计划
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

-- 车辆全生命周期（保养/保险/年检/ETC/违章）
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

-- 家庭保单汇总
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

-- 人情往来（随礼/份子钱/红包/借还钱）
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

-- 分类学习审计：改分类生成/更新规则时留痕，便于回溯误判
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

-- P0-A：服务端实例元信息（持久化随机实例 id 与代数，供客户端发现服务端重建/切换）
-- 键：instance_id（随机 UUID 字符串）、instance_generation（整数，初始 1）。
CREATE TABLE IF NOT EXISTS server_meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

-- §10.2 S3：来源注册表（RSS / RSSHub / SearXNG / 优惠 / 官方 / 垂类 / 集成 / 热榜）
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

-- §10.3.5 复合任务：批量动作提交组（部分失败重试 / 批量撤销）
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

-- §10.3.4 人设对话调整提案（待确认 → 应用/取消/过期）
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

-- ===== §13.3 / §13.5 / §10.6 管理员提权、审计、家庭意见箱、每周维护报告与功能实验范围 =====

-- 管理员临时提权会话（§13.3）：逐次校验角色、用途、目标与有效期；退出/撤销/过期立即失效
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

-- 管理员操作审计（§13.3）：只存脱敏摘要，不含密钥/令牌原值；不含成员私密明细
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

-- 家庭意见箱（§13.5）：故障 / 想法 / 好用 / 希望更方便；成员只看自己的，管理员可汇总查看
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

-- 每周维护报告（§13.5）：确定性统计 + 可选 AI 假设；不自动改变排期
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

-- 每周维护设置（单行）：暂停 AI 自动分析（确定性统计仍可手动运行）
CREATE TABLE IF NOT EXISTS maintenance_settings (
  id         INTEGER PRIMARY KEY CHECK (id = 1),
  paused     INTEGER NOT NULL DEFAULT 0,
  updated_by TEXT,
  updated_at TEXT NOT NULL
);

-- 功能实验范围（§10.6）：off / self / selected / family；无记录视为默认开启（兼容存量能力）
CREATE TABLE IF NOT EXISTS feature_experiments (
  feature_id      TEXT PRIMARY KEY,
  scope           TEXT NOT NULL DEFAULT 'off' CHECK (scope IN ('off','self','selected','family')),
  member_ids_json TEXT NOT NULL DEFAULT '[]',
  updated_by      TEXT,
  updated_at      TEXT NOT NULL
);

-- v2.5.15 疑似重复账单忽略持久化表（服务端唯一真源，内容指纹不依赖交易 ID）
CREATE TABLE IF NOT EXISTS duplicate_ignore (
  owner_id    TEXT NOT NULL REFERENCES members(id),
  fingerprint TEXT NOT NULL,
  created_at  TEXT NOT NULL,
  PRIMARY KEY (owner_id, fingerprint)
);
CREATE INDEX IF NOT EXISTS ix_duplicate_ignore_owner ON duplicate_ignore(owner_id);
