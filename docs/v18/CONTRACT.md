# LifeOS v1.8 → v2.0 实施协作契约（lead 维护，2026-12-20）

依据：[LifeOS-v1.8至v2.0演进与AI体验及联动实施总方案.md](../../../docs/03-历史/总方案与版本/LifeOS-v1.8至v2.0演进与AI体验及联动实施总方案.md)（下称“方案”）。
基线：v1.7.0 已全部收尾（1284 Flutter 测试通过、server 55/55、离线包与 1.7.0 APK 已交付）；本仓 `D:\AI AL\lifeos` 为 git 仓库，**不要 git commit / reset / checkout**。
目标版本：**App 1.8.0+16 / Server 1.8.0**（版本号、CHANGELOG 由 lead 在发布时统一改，代理不要动 `app/pubspec.yaml` 的 version、`server/src/app.ts` 版本号、`deploy/`）。

## 0. 通用规则
- 禁止改 `.env`、`release/1.6.0/`、`lifeos.tgz`、生产库 `server/data/lifeos.db`；服务端测试**只用**系统临时目录的临时 SQLite（`mkdtemp` + `process.env.DB_PATH`）。
- 禁止引入白名单外的新依赖；本阶段依赖已由 lead 加入 `app/pubspec.yaml`（flutter_map/latlong2/flutter_map_marker_cluster/flutter_image_compress/google_mlkit_text_recognition/mobile_scanner/speech_to_text/fl_chart/home_widget/drift/sqlite3_flutter_libs/path_provider/path；`flutter build apk --debug --no-pub` 已通过）。**不要运行 `flutter pub add/upgrade`、不要改 `pubspec.yaml`/lock、不要升级 server 依赖。**
- **单机轻量**：只用 Node + better-sqlite3(FTS5) + Fastify + node-cron；不引外部中间件。
- **权限红线**：所有新 API / AI 工具 / FTS / SSE / 摘要必须按 `req.member.id` 与资源 `visibility` 过滤；`sensitive_docs` 正文永不进通用 FTS；私密数据不得通过 FTS、SSE、只读工具、摘要泄露给他人。
- **AI 红线**：`server/src/lib/persona.ts` 的 `HARD_BOUNDARY_BLOCK` 原样保留并始终位于 system 消息最末；AI 写操作只能生成 `ai_actions` 提案，用户确认后才落库，支持幂等与撤销；不得绕过 `actions.ts`。
- **共享文件归 lead**：`server/src/db/schema.sql`、`server/src/db/index.ts`、`server/src/app.ts`、`server/package.json`、`app/lib/main.dart`（ds-theme 独占，见下）、`app/lib/theme/tokens.dart`（ds-theme 独占）。需要改这些文件时：把精确的 diff 片段写入 `docs/v18/patch-requests/<你的名字>.md`，并用 send_message 告知 lead；不要直接改。
- **文件所有权**：每位代理只改自己 scope 内的文件（见各任务 prompt 的 “scope”）；需要别人文件配合时写 `docs/v18/patch-requests/`。新建文件放在自己 scope 里。测试文件：自己功能的新测试自己建；改既有测试前先确认该测试属于自己 scope（别的代理的测试不要动，把冲突报告 lead）。
- 工作日志/结论写到 `docs/v18/<你的名字>.md`（简明：改动文件、验证命令与结果、遗留问题、给 lead 的集成要点）。
- 验证要求：改完必须跑自己的定向测试 + `tsc --noEmit`（server）/ `flutter analyze --no-pub` 自己改动文件 0 error 0 warning；提交给 lead 前自己保证能编译通过。不要长时间跑全量 `flutter test`（lead 统一跑）；server 全量 `npx tsx --test test/*.test.ts` 可跑（很快）。
- 时区 Asia/Shanghai。当前时间约 22:55（2026-12-20）。
- 效率优先：先读相关源码再动手；不要重复造轮子；遇到不确定按“能跑通 + 安全 + 兼容旧测试”取舍；有阻塞立即 send_message 给 lead。

## 1. 共享 DDL（lead 写入 schema.sql 与 migrateV18，代理直接使用）
新表（列名固定，代理不得改）：
- `member_chat_reads(member_id TEXT PRIMARY KEY, last_read_seq INTEGER NOT NULL DEFAULT 0, updated_at TEXT NOT NULL)`
- `automation_runs(id TEXT PRIMARY KEY, event_key TEXT UNIQUE, rule_name TEXT NOT NULL, status TEXT NOT NULL, payload_json TEXT, created_at TEXT NOT NULL)`
- `reimbursements(id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, source_txn_id TEXT, title TEXT NOT NULL, counterparty TEXT, expected_amount_cents INTEGER NOT NULL, settled_amount_cents INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','partial','settled','written_off')), due_date TEXT, note TEXT, attachment_url TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT, change_seq INTEGER NOT NULL DEFAULT 0)`
- `reimbursement_settlements(id TEXT PRIMARY KEY, reimbursement_id TEXT NOT NULL, txn_id TEXT, amount_cents INTEGER NOT NULL, settled_at TEXT NOT NULL)`
- `asset_maintenance_plans(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL, owner_id TEXT NOT NULL, title TEXT NOT NULL, schedule_type TEXT NOT NULL DEFAULT 'fixed_interval' CHECK(schedule_type IN ('fixed_interval','after_completion')), interval_days INTEGER NOT NULL, next_due_date TEXT, last_done_at TEXT, default_assignee_id TEXT, notes TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT)`
- `asset_maintenance_logs(id TEXT PRIMARY KEY, plan_id TEXT NOT NULL, asset_id TEXT NOT NULL, done_at TEXT NOT NULL, done_by TEXT, cost_cents INTEGER, note TEXT, created_at TEXT NOT NULL)`
- `asset_documents(id TEXT PRIMARY KEY, asset_id TEXT NOT NULL, owner_id TEXT NOT NULL, title TEXT NOT NULL, doc_type TEXT NOT NULL DEFAULT 'invoice' CHECK(doc_type IN ('invoice','manual','warranty','repair')), file_url TEXT, ocr_summary TEXT, visibility TEXT NOT NULL DEFAULT 'family' CHECK(visibility IN ('family','self')), created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT)`
新列（ALTER 幂等补齐）：
- `family_messages`: `reply_to_id TEXT`, `mentions_json TEXT DEFAULT '[]'`, `linked_entity_type TEXT`, `linked_entity_id TEXT`
- `task_handoffs`: `source_type TEXT`, `source_id TEXT`（用于 family_message 转交接去重，唯一索引 `ux_task_handoffs_source ON task_handoffs(owner_id, source_type, source_id) WHERE source_type IS NOT NULL AND deleted_at IS NULL`）
- `transactions`: 无新增（报销结算用 `reimbursement_settlements.txn_id` 关联）
FTS 表 `life_fts` 由 `server/src/db/fts.ts` 自建（不写入 schema.sql）。

## 2. 服务端模块 / API 契约（v1.8 起的增量）
- 所有新路由沿用现有鉴权（`X-API-Key` → `req.member`）与错误规范（`{error:{code,message}}` 形态以现有路由为准）。
- **v1.8 AI（server-ai 负责）**
  - `server/src/db/fts.ts`: `export function migrateFtsIndex(db): void`（建 `life_fts` 虚表 FTS5 + 必要触发器/辅助表，幂等）；`export function rebuildFtsIndex(db): void`；可选 `upsertFtsEntity/removeFtsEntity`。索引实体：transactions、todos、homework、trips、assets、pantry_items、recipes、shopping_items、family_messages、price_records；**不含 sensitive_docs**。查询必须 `WHERE visibility='family' OR owner_id=?`（无 visibility 列的表按各表既有口径映射）。
  - `server/src/lib/ai-read-tools.ts`：5 个只读工具 `query_transactions`、`search_life_records`、`check_family_freebusy`、`query_pantry_and_prices`、`query_fixed_costs_and_reconcile`；服务端强制注入 memberId；单次返回 ≤1500 字符；家人忙闲只返回时间块不泄露标题。
  - `citations.ts` `runAssistantTurn`：受控 ReAct ≤3 轮只读工具调用，每轮工具调用前通过 SSE 发 `stage` 事件（含中文说明如 `正在查询近 30 天餐饮账单…`）；总超时/Token 预算沿用 `quota.ts`。
  - `ai-tools.ts`：新增 5 个提案工具 `propose_handoff`、`propose_homework`、`propose_shift_exception`、`propose_reimbursement`、`propose_memory`，只写 `ai_actions` 待确认；`actions.ts` commit 支持它们落库（handoff → task_handoffs；homework → homework；shift_exception → shift_exceptions；reimbursement → 预留/写待办或 v1.9 表；memory → `member_memories` source='explicit'），幂等可撤销。
  - `POST /api/ai/chat`（现有）新增可选 `context_report_id`：校验报告快照属于当前成员后把其 `facts_json` 注入上下文（服务端；零幻觉）。
  - 测试脚本：`server/scripts/check-v18-fts.mts`（T15）、`server/scripts/check-v18-ai-tools.mts`（T16）。
- **v1.8 识图/报告/简报/摘要（server-vision-report 负责）**
  - `POST /api/recognize-image`：新增 `kind:'auto'|'receipt'`、`images_base64?: string[]`（≤3）、`ocr_hint?: string`；响应新增 `detected_kind?`、`field_confidence?: Record<string,'high'|'medium'|'low'>`；`receipt` 结构化对象字段：`{merchant, occurred_at, subtotal, discount, paid_amount, items:[{name, qty, unit_price, line_total, is_food, est_shelf_days}], matched_payment_event_id?, matched_shopping_ids?}`。旧入参/旧 kind 向后兼容。
  - 报告：`key_numbers`/`anomalies` 附带 `drilldown: {route:'transactions', filter:{category?, from?, to?}}`；`POST /api/reports/generate-stream`（SSE：`facts` → `delta`… → `done`（含 snapshotId、degraded 标记与最终数字守卫结果））。
  - 简报：`/api/briefings/*` 返回与存储新增 `personal_digest`（当日前 3 安排 + 今日待核对数 + 未来 3 天固定扣款 + 临期食材/药品/证件 + ≤80 字建议，cheap Profile 生成失败退模板）；`server/src/index.ts`（本项授权该代理改）用 node-cron 按成员 `briefing_time`（默认 07:15）后台预生成。
  - 新文件 `server/src/lib/summarize.ts` + `server/src/routes/summarize.ts`：`export function registerSummarizeRoutes(app): void` 或 async，路由：`POST /api/ai/summarize/chat`（body `{message_ids?: string[], limit?: number}`，返回 `{summary, action_items:[{title, ...}], pending_questions:string[]}`）、`POST /api/ai/summarize/trip/:tripId`。lead 会在 app.ts 注册（`await app.register(...)` 或按现有风格 `registerSummarizeRoutes(app)`——函数内部自行用 `app.post('/api/ai/summarize/chat', ...)` 完整路径即可，同现有 registerXxxRoutes 风格）。
  - 测试脚本：`server/scripts/check-v18-vision-report.mts`（T18）。
- **v1.9 事件总线 / SSE / 聊天 C4（server-events 负责）**
  - `server/src/lib/event-bus.ts`：同步/微任务事件总线；事件在 SQLite 事务提交成功后派发；`automation_runs` 幂等（event_key 唯一）；`rules.ts` 接入（事件驱动 + 定时兜底）。
  - `server/src/routes/events.ts`: `GET /api/events/stream` SSE（鉴权同现有；按 member 维护连接；25s 心跳；事件只带类型+资源版本/ID，不推敏感正文）：`family_message`、`task_handoff`、`reconcile_update`、`permission_bump`。
  - 聊天 C4：`sync.ts`/`resources.ts` 支持 family_messages 新列（`reply_to_id`、`mentions_json`、`linked_entity_type`、`linked_entity_id`）；新增 `GET /api/family/chat/unread`（或 `GET /api/chat/unread`，返回 `{last_read_seq, unread_count, unread_seq_list}`）与 `POST /api/family/chat/read`（`{last_read_seq}` 单调推进 upsert）；未读只计 `seq > last_read_seq AND owner_id != me AND deleted_at IS NULL`；被引用消息删除/失权时返回占位（`原消息不可用`）；消息可带 `mentions`/`reply_to_id`；长按转交接待办等携带 `source_type='family_message', source_id=<msg_id>` 去重（task_handoffs.source_*）；交接状态变更经事件总线更新原消息关联状态（`linked_entity_type/id`）。
  - 测试脚本：`server/scripts/check-v19-chat-c4.mts`（T20）。
- **v1.9 财务/小票（server-finance，第二波）**：`POST /api/receipts/commit`、`/api/reimbursements*`。
- **v2.0（server-v20，第二波）**：资产维护/文档/家庭回忆 feed/家庭周报。

## 3. App 端约定
- 共享服务：新功能各自新建独立 service（如 `vision_service.dart` / `events_service.dart` / `voice_input_service.dart` / `llm_admin_service.dart`），通过 `state.client`（`LifeOsApiClient`）或 `ApiClient.baseUrl/apiKey` 发请求；**尽量不改 `app_state.dart` / `api_client.dart`**，必须改时保持纯增量并把 diff 写进 patch-requests。
- 各 Batch1 代理必须保持既有测试通过（在自己 scope 内修复因 UI 变更导致的旧测试断言；不属于自己 scope 的失败先判断是否自己引起，是则最小改动并记录）。新测试文件命名 `*_v18_test.dart`。
- `app/lib/widgets/app_drawer.dart`（新）由 ds-theme 创建，`main.dart` 使用；其它代理不要改 main.dart。
- 通用首页/页面导航：新页面（万能拍一拍 `UniversalScanPage`、LLM 管理页 `LlmAdminPage`、二级设置页等）由各自负责人在第二波创建；ds-theme 的 drawer 可先用 `Navigator.push` 到届时存在的页面——为避免第一波编译依赖，drawer 中“万能拍一拍 / 全局搜索”先调用 `onUniversalScan`/`onGlobalSearch` 回调或显示占位 SnackBar，待第二波由对应代理/lead 接线。

## 4. 第一波并行任务（22:55 启动，8 个并发）
1. `ds-theme`：DS2.0 tokens + `main.dart` 主题 + 新 `app_drawer.dart`（方案 §2.5A、§2.5E-Drawer）。
2. `home-redo`：`home_view.dart` + `home_dashboard_model.dart` 首页轻盈重构（§2.5B）。
3. `travel-map`：`travel_page.dart` + `travel_interactive_map.dart` flutter_map 全屏真地图 + 三段式抽屉（§2.5C）。
4. `chat-ux`：`ai_chat_page.dart` + chat widgets：滚动定位修复、左侧会话抽屉、右侧提问目录、`context_report_id` 传递（§2.5D）。
5. `profile-slim`：`profile_page.dart` 瘦身 70% + 二级设置页（§2.5E）。
6. `server-ai`：FTS + 只读工具 + ReAct + 提案工具（§3.1A/B）。
7. `server-vision-report`：识图 auto/receipt/多图/ocr_hint + 报告流式/下钻 + 晨间融合简报 + summarize（§3.2、§3.3）。
8. `server-events`：事件总线 + SSE + 聊天 C4（§4.1–§4.3 闭环 2）。

## 5. 第二波（第一波完成或空位后启动）
- `vision-app`：`vision_preprocess_service.dart`、`UniversalScanPage`、`report_detail_page` 下钻与「就这份报告问 AI」、`receipt` 拆单核对页接入。
- `ai-app`：`voice_input_service.dart` + `chat_composer` 语音、`proposal_edit_card.dart` 气泡内可编辑提案卡、`llm_admin_page.dart`。
- `events-app`：`events_service.dart` SSE 客户端 + AppState 前台连接/断网退避 + 家庭聊天 C4 UI（未读/引用/提及/转任务/摘要）。
- `server-finance`：小票一拍四联 + 垫付报销闭环（T19/T21）。
- `server-v20`：资产维护/文档、家庭回忆 feed、家庭周报（T22 服务端部分）。
- `trends-chart`：`trend_charts.dart` 改 fl_chart（接口不变，Tooltip，双视角）。
- `widget-drift`：`home_widget` 桌面组件 + drift 渐进迁移。
- `release`：lead 统一版本号、构建 APK、离线包、文档、测试、真机验证。

## 6. 版本/发布（lead）
- 发布时运行 `python deploy/versions.py --set 1.8.0 --build 16`（核实其覆盖点并补齐 pubspec/App `kAppVersion`/server app.ts 三处版本+changelog/deploy 脚本）；`npm run build --workspace server`；`python deploy/package.py`；`flutter build apk --release --no-pub`；产物复制到 `release/1.8.0/` 并写 `SHA256SUMS`、`部署与验收.md`。
- 最终交付给用户：APK 路径 + 两条命令（PowerShell 上传 `scp "D:\AI AL\lifeos\release\1.8.0\LifeOS-server-1.8.0-offline.tar.gz" <user>@<server-ip>:/opt/lifeos/`；云端 `cd /opt/lifeos && tar -xzf LifeOS-server-1.8.0-offline.tar.gz && sh upgrade-1.8.0/install.sh && rm -f LifeOS-server-1.8.0-offline.tar.gz`）。
