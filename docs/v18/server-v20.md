# server-v20 交付说明（v2.0 服务端：资产周期维护 / 票据文档 / 家庭共同回忆 / 家庭公共周报）

- 任务来源：方案 §5.1、§5.2、§6 T22；`docs/v18/CONTRACT.md` §1、§2。
- 状态：**代码与 T22 脚本完成，162/162 PASS；未改任何共享文件**（`app.ts` / `index.ts` / `schema.sql` / `db/index.ts` / `resources.ts` / `sync.ts` / `fts.ts` / `lib/*`）。
- 唯一待 lead 合入项：`app.ts` 调一次 `registerV20Routes(app)`、`index.ts` 挂载资产维护到期扫描 cron（均为新增 1 行 import + 1 行调用）。精确 diff 见 `docs/v18/patch-requests/server-v20.md` §1、§2。
- `asset_documents` 入 FTS 的源已由 server-ai 合入 `server/src/db/fts.ts`（`FTS_ENTITY_TYPES` / `FTS_ENTITY_LABELS` / `SOURCES` 末尾；按 `visibility/owner` 过滤，`sensitive_docs` 仍不入索引），**无需再记 FTS 补丁**。

## 1. 文件清单

| 文件 | 说明 |
| --- | --- |
| `server/src/modules/v20/shared.ts` | 纯工具：`V20_DEFAULT_TZ`、`queryString`、`resolveNow`（支持 `now=ISO/YYYY-MM-DD` 注入，非法抛 400 `invalid_query`）、`isValidTimeZone`、`ymdInTzOf`、`round2/round4`、`Db` 类型 |
| `server/src/modules/v20/asset-maintenance.ts` | 资产周期维护（计划 CRUD + 完成写日志 + 到期提醒）+ 资产票据文档（CRUD + FTS 同步）+ `reconcileAssetDocumentsFts`（约 860 行） |
| `server/src/modules/v20/family-memories.ts` | 家庭共同回忆 feed：`buildFamilyMemoriesFeed` + 路由（335 行） |
| `server/src/modules/v20/family-weekly.ts` | 家庭公共周报：`buildFamilyWeeklyReport` + 路由（284 行） |
| `server/src/modules/v20/index.ts` | 聚合入口 `registerV20Routes(app)` + 全部导出（`runAssetMaintenanceDue`、`reconcileAssetDocumentsFts`、各 build 函数与类型） |
| `server/src/jobs/asset-maintenance-schedule.ts` | 每日 08:15（Asia/Shanghai）cron：`startAssetMaintenanceSchedule(log)` / `stopAssetMaintenanceSchedule()` / `runAssetMaintenanceScan()` |
| `server/scripts/check-v20-assets-memories.mts` | T22 验收脚本（临时 SQLite，162 项断言；若检测到路由未注册会在测试进程内 `registerV20Routes(app)` 自注册，lead 注册后自动走真实接线） |
| `docs/v18/patch-requests/server-v20.md` | 给 lead 的精确 diff（blocking：app.ts / index.ts；可选：资源同步注册） |

未改动：`app.ts`、`index.ts`、`schema.sql`、`db/index.ts`、`db/fts.ts`、`lib/*`、`routes/*`、`app/`、`.env`、`release/`、`server/data/lifeos.db`。未 git commit。

## 2. 路由总览（全部沿用 `X-API-Key` → `req.member` 鉴权）

错误包络：**与现有 `app.ts` 全局错误处理器一致**——扁平 `{ "error": "<code>", "message": "<中文文案>" }`（`app.ts:81-95`，App `api_client.dart:33` 亦按此解析）。`CONTRACT.md:36` 写明“形态以现有路由为准”，故未另造嵌套 `{error:{code,message}}`。常见 code：`invalid_body`（400，zod/业务校验）、`invalid_query`（400，查询参数）、`not_found`（404，不存在 / 无权见 / 已软删，不泄露存在性）、`forbidden`（403）、`unauthorized`（401）。

### 2.1 资产周期维护

| 方法 & 路径 | 说明 | 成功响应 |
| --- | --- | --- |
| `GET /api/assets/:assetId/maintenance` | 查询资产的维护计划与全部维修史 | `200 {generated_at, asset:{id,name}, plan, plans, logs, next_due_date}` |
| `POST /api/assets/:assetId/maintenance-plans` | 创建计划 | `201 {plan}` |
| `PUT` / `PATCH /api/assets/maintenance-plans/:planId` | 更新计划（部分字段） | `200 {plan}` |
| `DELETE /api/assets/maintenance-plans/:planId` | 软删计划（`deleted_at`），并撤回该计划未结束的提醒交接 | `200 {deleted:true, id, deleted_at}` |
| `POST /api/assets/maintenance-plans/:planId/complete` | 完成一次维护：写日志 + 推进周期 | `200 {log, plan}` |

**可见性**：资产仅当 `assets.deleted_at IS NULL` 且（资产对家庭可见，或 `assets.owner_id = req.member.id`，或历史资产无 owner 列）才可操作；不可见/不存在/已删一律 `404 not_found`。所有计划/文档路由先校验父资产可见，再校验记录本身。

**GET maintenance 细节**
- `plans`：该资产全部未软删计划，按 `next_due_date IS NULL` 排后、`next_due_date ASC, created_at ASC`。
- `plan`：最近到期的那个计划（无则 `plans[0]`，无计划则 `null`）。
- `logs`：该资产全部维修日志（`asset_maintenance_logs`，append-only，不软删），按 `done_at DESC, created_at DESC`，每条附 `plan_title`（所属计划标题，计划被删也保留日志）。
- `next_due_date`：所有计划中最早的 `next_due_date`，无则 `null`。空数据返回 `plans:[] logs:[] plan:null next_due_date:null`，不报错。

**计划字段（`plan`）**：`id, asset_id, owner_id, title, schedule_type('fixed_interval'|'after_completion'), interval_days, next_due_date(YYYY-MM-DD|null), last_done_at(YYYY-MM-DD|null), default_assignee_id(null), notes(null), created_at, updated_at, deleted_at(null)`。

**创建 body**
- `title` 必填，trim 后 1–200 字；
- `schedule_type` 可选，默认 `'fixed_interval'`；
- `interval_days` 必填整数 1–36500；
- `next_due_date?`、`last_done_at?`：`YYYY-MM-DD` 或 `null`；
- `default_assignee_id?`：须为有效成员；`notes?` ≤2000 字；
- `owner_id` 由服务端取当前成员，忽略请求体。
- 推算规则：`next_due_date` 缺省且给了 `last_done_at` → `next_due_date = last_done_at + interval_days`；`fixed_interval` 二者皆无 → `400 invalid_body`；`after_completion` 允许 `next_due_date=null`（不参与到期扫描，完成一次后才开始推算）。

**更新 body**：上述字段全部可选。显式传入的 `next_due_date` 优先；若合并后 `next_due_date=null` 且有 `last_done_at` → 重算；`fixed_interval` 仍无日期 → `400`。改期或软删时，凡 `due_date` 与新 `next_due_date` 不一致（或计划被删）的未结束交接（`offered`/`accepted`）置为 `withdrawn`。

**complete body**：`done_at?`（`YYYY-MM-DD`，缺省为上海今天）、`done_by?`（有效成员 id，缺省当前成员；显式 `null` 允许表示系统/外部完成）、`cost_cents?`（非负整数，分）、`note?`（≤2000 字）。事务内：插入 `asset_maintenance_logs(id, plan_id, asset_id, done_at, done_by, cost_cents, note, created_at)`；更新 plan `last_done_at=done_at`、`next_due_date = done_at + interval_days`（`fixed_interval` 与 `after_completion` 同一公式）；把该计划处于 `offered`/`accepted` 的提醒交接置为 `completed`（`accepted_by=done_by`、`responded_at=now`）。返回的 `log` 字段：`id, plan_id, asset_id, done_at, done_by, cost_cents, note, created_at`。

### 2.2 到期提醒 / 交接（`runAssetMaintenanceDue`）

```ts
runAssetMaintenanceDue(db, now?: Date|string /*默认 new Date()*/, opts?: { thresholdDays?: number /*默认 7, 0..365*/; tz?: string /*默认 Asia/Shanghai*/ })
  : { date, threshold_days, checked, due, created, skipped, failed, reminders: [{plan_id, asset_id, handoff_id, due_date, days_until_due, threshold, event_key, owner_id, assignee_id}] }
```

- 扫描：`asset_maintenance_plans.deleted_at IS NULL AND next_due_date IS NOT NULL` 且父资产未删；`days_until_due = next_due_date - today <= thresholdDays`（含已过期，负值也提醒）。
- 幂等键：`automation_runs.event_key = 'asset_maintenance:' + planId + ':' + next_due_date + ':' + thresholdDays`（`run_type='asset_maintenance_due'`, `rule_name=ASSET_MAINTENANCE_RULE_NAME`）。同一到期日重复扫描 → `skipped`，不新建交接。完成维护后 `next_due_date` 变化 → 新 `event_key` → 可再次提醒。
- 提醒载体：`task_handoffs` 一行（借用真实 schema 的 `offered` 状态，schema CHECK 无 'open'）：`owner_id = plan.owner_id`、`assignee_id = plan.default_assignee_id`（若仍为有效成员，否则回落 `plan.owner_id`）、`title = '资产维护到期：' + 资产名 + ' · ' + 计划标题`、`source_type='asset_maintenance'`、`source_id=planId`、`due_date=plan.next_due_date`、`status='offered'`。`check-v20` 验证了 owner/assignee、通知范围仅 owner+assignee。
- 事件：事务内 `publishAfterCommit(db, taskHandoffEvent(row,'offered'))` → 既有 SSE 类型 `task_handoff`（`payload.action='offered'`），**未新增 SSE 类型**；`memberIds` 仅 owner + assignee。
- 不改计划本身的 `last_done_at/next_due_date`；扫描不包含已软删计划/已软删资产。
- cron：`server/src/jobs/asset-maintenance-schedule.ts`，`15 8 * * *` `Asia/Shanghai`，启动/停止接入点已写在文件头与 patch-request。cron 仅在 `index.ts` 进程中生效；tests / integration 可直接调 `runAssetMaintenanceDue(getDb())` 或 `runAssetMaintenanceScan()`。

### 2.3 资产票据 / 说明书文档

| 方法 & 路径 | 说明 | 成功响应 |
| --- | --- | --- |
| `GET /api/assets/:assetId/documents` | 列出当前成员可见的未软删文档 | `200 {asset_id, documents, total}` |
| `POST /api/assets/:assetId/documents` | 新建文档 | `201 {document}` |
| `DELETE /api/assets/documents/:id` | 软删（仅上传者本人可删） | `200 {deleted:true, id, deleted_at}` |

**document 字段**：`id, asset_id, owner_id, title, doc_type('invoice'|'manual'|'warranty'|'repair'), file_url(null), ocr_summary(null), visibility('family'|'self'), created_at, updated_at, deleted_at(null)`。

**POST body**：`title` 必填 1–200；`doc_type` 默认 `'invoice'`；`file_url?` ≤2000；`ocr_summary?` ≤10000；`visibility` 默认 `'family'`。`owner_id` 强制为当前成员。**防御性口径**：若父资产行带有非空 `visibility` 且不为 `'family'`（如私有资产/未来私有资产），则即使请求 `family` 也强制存为 `'self'`（`visibility='self'` 仅 owner 可见）。现有 v1.8 `assets` 表没有 `visibility`/`owner_id` 列，此分支为兼容将来私有资产预留；当前所有资产均家庭可见。

**可见性口径**
- `family` 文档：所有能看见父资产的成员在列表中可见；`self` 文档：仅 `owner_id = req.member.id` 可见。
- `DELETE`：先按可见性找文档（不可见/已删 → `404 not_found`，不泄露存在性）；可见但 `owner_id != 当前成员` → `403 forbidden`（仅上传者本人可删）；删除为软删 `deleted_at`。

**FTS**
- 入库：`server/src/db/fts.ts` 的 `asset_documents` 源（server-ai 已合入）：`title + ocr_summary + doc_type` 入 `life_fts`，带 `entity_type='asset_documents'`、`owner_id`、`visibility`；`doc_type` 全量 4 种均非敏感，`sensitive_docs` 永不入 FTS（独立表/独立类型）。
- 写路径：POST 成功（事务提交后）调 `upsertFtsEntity(db, 'asset_documents', id)`；DELETE 成功后调 `removeFtsEntity(db, 'asset_documents', id)`；FTS 失败不影响文档落库（记录 error log，文档仍保存/仍删除）。fts 不可用（旧库无 `life_fts`）时静默降级，查询侧由 `searchFts` 自行保证不泄露。
- 额外：`reconcileAssetDocumentsFts(db, assetId)` 导出供资产改可见性/删除时调用——资产 `deleted_at` 非空 → 将其所有文档从 FTS 移除并把文档 `visibility` 置 `self`（不回流）；资产为私有（`visibility` 非空且 ≠ `'family'`）→ 其文档全部降级 `self` 并重建索引；资产为 family → 非软删文档重建索引。资产走通用资源同步/删除时 lead 可在 `DELETE /api/resources/assets/:id` 后调用（可选，见 patch-request §3）。
- 查询：`GET /api/search?q=`（既有 FTS 搜索）会自动带 `visibility='family' OR owner_id=当前成员` 过滤；`check-v20` 实测：family 文档全家可搜、self 文档仅 owner 可搜、私有资产文档仅 owner 可搜、删除后全家搜不到、资产降级 self 后原 family 文档对他人不再可见且恢复 family 后不回流。

### 2.4 家庭共同回忆 feed

`GET /api/family/memories/feed?tz=Asia/Shanghai&now=<ISO 时间戳|YYYY-MM-DD>`

- `tz` 默认 `Asia/Shanghai`，非法 IANA 时区 → `400 invalid_query`；`now` 可选（测试注入“今天”），非法 → `400 invalid_query`。`now` 缺省为服务器当前时间。
- 响应 `200 {generated_at, tz, date, on_this_day[], year_map[], same_city_then_now[]}`；空数据返回空数组不报错。
- **实时派生，不落任何快照表**：每次请求按当前权限即时计算；成员撤回（软删或改 `self`）后即时消失、绝不回流。

**权限（严格按 `req.member.id`）**
- 行程：`deleted_at IS NULL AND (COALESCE(visibility,'') IN ('','family') OR owner_id = :me)`；`self` 行程仅 owner 自己可见，其他成员三块均不出现；行程改 `self` 或软删即时生效。
- 旅行回忆 `trip_memories`：无自身 `visibility`，跟随父行程可见性（父行程不可见/软删 → 回忆不出现）；仅取 `deleted_at IS NULL`。
- 家庭相册 `family_photos`：共享表，`deleted_at IS NULL` 即返回。
- `year_map` 更严格：只统计 `visibility='family'`（含空/历史）的行程及其回忆，`self` 行程即使本人可见也不进年度家庭地图；`same_city_then_now` 同样只用家庭可见行程。
- 绝不读取 `transactions`、`notifications` 等无关资源（资产维护/记账等数据不出现在 feed）。

**`on_this_day`（往年今日）**：`[{year, date, kind:'trip'|'memory'|'photo', trip_id, memory_id, photo_id, title, place, photo_urls:string[], content}]`，按 `year DESC, date DESC`。
- `trip`：往年同月同日的家庭/可见行程（取 `start_date`，当天在行程区间内）。
- `memory`：`trip_memories.created_at` 在东八区的月-日 == 今天且创建年早于今年，父行程可见。
- `photo`：`family_photos` 的 `taken_at` 优先（缺省 `created_at`）在东八区往年同月同日。
- `photo_urls`：trip 为 `photo_urls_json` 解析结果；memory 为其 `image_url`；photo 为其 `photo_url`。`title`/`place` 对 trip 为行程标题/城市·地点，memory 为内容摘要（截断），photo 为配文/标题。

**`year_map`（年度家庭地图）**：`[{year, cities:[{city, count, first_visited, last_visited}], trips_count, memories_count, photos_count}]`，按 `year DESC`。
- 「年份条目」由家庭可见行程建立（`year` 取行程 `start_date` 的年份）；`cities` 按城市聚合到访次数与首末到访日（行程 `start_date`/`end_date`）。
- `memories_count`：`trip_memories.created_at` 落在这个自然年、且父行程为家庭可见的回忆数。
- `photos_count`：`family_photos` 中拍摄/创建时间落在这个自然年、且该年份存在年度条目的照片数（按 `taken_at`，缺省 `created_at`；是“该年度家庭相册照片数”，不限于当日照片）。
- 无家庭行程的年份不生成条目（即使有挂靠在别的年份行程上的回忆）。

**`same_city_then_now`（同城今昔）**：`[{city, visits:[{year, date, trip_id, title}]}]`
- 同一城市在 **≥2 个不同年份** 有家庭可见行程到访才收录；`visits` 按 `year ASC, date ASC`；仅 1 次到访的城市不出现。

### 2.5 家庭公共周报

`GET /api/reports/family/weekly?week_start=YYYY-MM-DD`（另支持 `&now=YYYY-MM-DD|ISO` 仅供测试注入默认周的“今天”）

- 时区：`Asia/Shanghai` 自然周，**周一 00:00 至周日 24:00**，日期闭区间 `[week_start, week_end]`，`week_end = week_start + 6 天`。
- `week_start` 省略 → 该时区“本周一”（最近一个已到来的周一，周内任意一天含周一都落到当周周一）；提供时必须为合法日期且是周一，否则 `400 invalid_query`。`now` 非法 → `400 invalid_query`。
- 响应 `200 {week_start, week_end, generated_at, shared_expenses, handoffs, footprint, highlights}`。
- 与查看者无关：任意成员（含普通成员）得到相同的家庭共享聚合；不接受任何 `member_id/owner_id` 参数。

**`shared_expenses`** `{total, count, by_category:[{category, amount, count}], splits:[{name, amount}]}`
- 数据源仅 `transactions` 中 `is_shared = 1 AND deleted_at IS NULL AND confirm_status = 'confirmed' AND type = 'expense'`，且 `occurred_at`（缺省 `created_at`）的北京时间自然日在周内。与 `app.ts` 既有 `/api/admin/family-transactions` 的 `shared_only` 口径一致。
- `total` = 金额合计（元，四舍五入 2 位）；`count` = 笔数；`by_category` 按 `category`（空 → `'未分类'`）汇总、金额降序；`splits` = 解析 `split_json`（`[{name, amount}]`）按 `name` 汇总（非法项跳过）。
- **绝不读取/汇总/计数** `is_shared=0` 的私有交易、待确认、收入、软删、周外交易。

**`handoffs`** `{total, completed, completion_rate, by_status:{offered,accepted,declined,withdrawn,completed}}`
- 口径：全家庭的 `task_handoffs`（不按成员过滤），`deleted_at IS NULL` 且 `created_at` 的北京时间自然日在周内；`total` = 本周创建的交接总数（全状态），`completed` = `status='completed'`，`completion_rate = completed/total`（4 位小数；`total=0` → `0`）。
- **chores 不纳入**：`chores` 表只有轮转定义（`rotation_json/week_anchor`），没有完成记录，无法计算可靠完成率。

**`footprint`** `{new_trips, new_memories, new_photos, cities}`
- 仅家庭可见数据（不含 `self` 私有行程及其回忆）：
  - `new_trips` = 本周新增（`created_at` 在周内）**或** 进行中/与本周有交集（`[COALESCE(start_date, created_at 日), COALESCE(end_date, start_date, created_at 日)]` 与周区间相交）的家庭行程数；
  - `new_memories` = 本周新增（`created_at` 在周内）且父行程为家庭可见的 `trip_memories` 数；
  - `new_photos` = 本周新增（`created_at` 在周内）的家庭相册 `family_photos` 数；
  - `cities` = 上述 `new_trips` 的去重城市名（升序）。

**`highlights`** `string[]`：仅由上述共享聚合数字生成的中文摘要（共享支出/交接完成率/足迹/新增城市）；空周为 `[]`。不含任何成员私有明细或姓名金额明细之外的隐私数据。

## 3. 验证结果

工作目录 `D:\AI AL\lifeos\server`，2026-12-20 实测：

| 命令 | 结果 |
| --- | --- |
| `npx tsc --noEmit` | 通过，0 error（exit 0） |
| `npx tsx scripts/check-v20-assets-memories.mts` | **162/162 PASS**，exit 0 |
| `npx tsx --test test/*.test.ts` | tests 55 / pass 55 / fail 0 |
| `npx tsx scripts/check-v17-p13.mts` | 84/84 passed |
| `npx tsx scripts/check-v19-chat-c4.mts` | 107/107 passed, 0 failed |
| `npx tsx scripts/check-sync.mts` | 总计 78 项，通过 78 项，失败 0 |

> 说明：`check-v20` 运行在临时 SQLite（`mkdtemp` + `process.env.DB_PATH`）上；因 lead 尚未在 `app.ts` 注册 `registerV20Routes`，脚本在检测到 `GET /api/assets/x/maintenance` 未注册时于测试进程内自注册（走真实 `buildApp` + `inject` + `X-API-Key` 鉴权）；lead 合入后同一脚本自动走真实注册路径，无需改动。

T22 断言覆盖（按分组）：
- **A 资产维护（61 项）**：401 无 Key；固定周期 `last_done_at=2026-01-01` + 30 天 → `next_due_date=2026-01-31`；`after_completion` 完成 2026-01-01 + 45 → 2026-02-15；`fixed_interval` 由他人 `done_by` 完成 2026-01-05 + 30 → 2026-02-04；GET 返回 `plan/plans/logs/next_due_date` 且日志带 `plan_title`、维修史累积；PUT/PATCH 改期撤回旧交接；非法 interval/schedule_type/日期 → 400；成员 B 对管理员私有资产（`owner_id`+`visibility='self'`）的 GET/POST/PUT/PATCH/DELETE/complete 均 404，本人 200；家庭资产 B 可读可建；不存在资产 404；`runAssetMaintenanceDue(2026-01-28)` 阈值 7：距到期 6 天触发 → 1 条 `task_handoffs(source_type='asset_maintenance', status='offered', owner_id=admin, due_date=2026-02-03)`；`automation_runs.event_key='asset_maintenance:<planId>:2026-02-03:7'`；`task_handoff` 事件只投 owner+assignee；重复 run2/run3 `created=0` 且 event_key 仅 1 条；阈值边界 8 天不触发 / 7 天触发；逾期 -24 天仍触发；`next_due_date=NULL` 的 after_completion 不被扫描；pFixed 再次完成（2026-02-03 + 60 = 2026-04-04）→ 旧提醒交接 completed → 新到期日生成第二条提醒（新 event_key），之后重复扫描幂等；软删计划 → 未结束交接 withdrawn、GET 不再返回、不可 complete/patch、不再被扫描；成员 B 在家庭资产创建的计划 `owner_id=m-b`、`default_assignee_id=m-c` 提醒落到 m-b/m-c。
- **B 票据文档 + FTS（30 项）**：family 文档（苏宁易购，ocr 含 3200）全家可搜（title 与 ocr_summary 均可命中）；self 文档（8848）仅 owner 可搜；成员 B 的文档（佳能保修）删除后从索引移除、全家搜不到；私有资产上的文档强制 `self`（778899）仅 owner 可搜；**管理员看不到 B 私有资产文档**；成员 B 删除他人上传的 family 文档 → 403，删除他人 self 文档 → 404（不泄露存在性）；B 删自己的文档 → 200 且 FTS 移除；管理员删 family 文档后 B 列表为 0 且全家 FTS 搜不到；重复删除/删除不存在 → 404；资产改为私有后 `reconcileAssetDocumentsFts`：原 family 文档降级 self、B 搜不到，资产恢复 family 后不回流（仍仅 owner）；非法 doc_type/visibility、缺 title → 400；B 向管理员私有资产上传 / 管理员向 B 私有资产上传 → 404；`ftsStats.available=true`。
- **C 回忆 feed（36 项）**：`now=2026-03-15` 注入，B 的 `on_this_day` 覆盖 2025/2024/2023 三年（杭州/西安等 family 行程、回忆、家庭相册照片），UTC 时间戳 `2024-03-15T02:00Z` 按北京时间归入 2024-03-15；**B 看不到 A 的 self 行程「大理」及其回忆/照片**，`year_map` 不含大理、`same_city_then_now` 不含；B 的 `year_map` 2025 = 杭州+成都（trips 2 / memories 1）、2024 = 杭州（trips 1 / memories 1）、2023 = 西安（trips 1 / memories 0 / photos 2：`ph-xian` + `ph-else`）；今年 2026 无条目；`same_city_then_now` 仅杭州（2024、2025 两年）。管理员本人可见自己的 self 行程（on_this_day/same_city）但 `year_map` 仍只含家庭行程。成员 C 仅家庭。**撤回即时生效**：`t-hz-2025` 改 self 后 B 的 on_this_day 立即不含该行程、其回忆 m1、行程照片，`year_map` 2025 仅剩成都（trips 1 / memories 0），`same_city_then_now` 杭州因只剩 1 年移除，owner 管理员仍可见；`t-hz-2024` 软删后 B 的 `year_map` 不再有 2024 年条目；回忆 m2 与照片 `ph-xian` 软删后 on_this_day 不再含且 2023 `photos_count` 降为 1；`t-xa-2023` 软删后 2023 年条目整体消失；撤回后 feed 全文不含已撤回的行程 id/回忆文案/照片；成员 C 在 `now=2027-11-11` 空数据 → `on_this_day=[]`、`same_city_then_now=[]` 不报错；非法 `now`/`tz` → 400 `invalid_query`（扁平 `{error,message}`）。
- **D 家庭周报（35 项）**：`week_start=2025-06-02` → `week_end=2025-06-08`。共享交易：`x1` 120.5（餐饮，split 管理员 60.25/小美 60.25）+ `x2` 300（日用，split 100/200）→ `total=420.5, count=2`，`by_category` 日用 300 / 餐饮 120.5，`splits` 管理员 160.25 / 小美 260.25。**不含**：私有 999 购物、不共享的 88/200、待确认 x4、收入 x6、软删 x7、周外 x5（上周）/x8（下周）。`handoffs`：本周 4 条（offered 1 / accepted 1 / completed 2）、`completed=2`、`completion_rate=0.5`、`by_status` 全量 5 键；已软删/周外不计。`footprint`：`new_trips=3`（青岛、厦门、南京），`cities=['青岛','厦门','南京']` 不含 self 苏州/周外北京/软删海南；`new_memories=2`（fm1 青岛、fm4 北京补记；不含 self 苏州 fm2、软删 fm3、上周 fm5）；`new_photos=1`（fp1 青岛合影；不含 fp2 下周、fp3 软删、旧照片）。周报全文不含「苏州」self 私有行程/私有回忆、不含个人私密支出；`highlights` 由共享聚合生成；空周全 0 + 空数组 + `highlights=[]`；省略 `week_start`：`now=2025-06-08(周日)` → 2025-06-02..08，`now=2025-06-09(周一)` → 2025-06-09..15；非周一/非法日期 → 400 `invalid_query`；错误包络 `{error:'invalid_query', message}`；成员 C 与 B 得到相同聚合。
- 其它：`/api/assets/:assetId/maintenance` 等路由均先鉴权 → 缺 `X-API-Key` 返回 401。

## 4. 安全红线对照

| 红线 | 实现 |
| --- | --- |
| 资产不可见 → 404 | `requireVisibleAsset` / `requireVisiblePlan`：资产不存在/已删/不可见一律 404，不区分“无权限/不存在” |
| 文档 `self` 仅 owner 可见 | 列表/删除均按 `visibility='family' OR (visibility='self' AND owner_id=me)`；软删不回流 |
| FTS 不泄露 | 索引带 owner/visibility 由 `searchFts` 强制过滤；`sensitive_docs` 独立类型永不入索引；删除/资产降级即时 `removeFtsEntity`/重建 |
| feed 撤回不回流 | 实时派生，无快照/无缓存；每次请求按当前 `trips.deleted_at/visibility/owner_id` 重新过滤；`trip_memories` 跟随父行程 |
| 周报不混个人数据 | 仅 `is_shared=1` 的已确认共享支出、家庭交接、家庭可见行程/回忆/家庭相册；不读 `is_shared=0`、`visibility='self'`、私有资源表；与查看者无关 |
| 不改共享文件/不提交 | 仅新增 `modules/v20/*`、`jobs/asset-maintenance-schedule.ts`、脚本与文档；共享接线以 patch-request 交付 |
| 错误包络 | 沿用现有 `app.ts` 全局处理器扁平 `{error, message}`；未新增 SSE 事件类型（复用 `task_handoff`） |

## 5. 设计口径与已知边界（供 App / lead 对齐）

1. **错误包络**：实际为扁平 `{error: <code>, message}`（非 `{error:{code,message}}`），与现有全部路由一致；App 侧 `ApiClient` 已按 `decoded['error']` 解析。
2. **`task_handoff.status='offered'`**：真实 schema CHECK 无 `'open'`，故到期提醒交接使用 `offered`，由 owner/assignee 在既有交接流程里接受/完成；资产维护 `complete` 会将其置 `completed`。
3. **`assets` 无 `visibility` 列**：当前全部资产家庭可见；代码对将来可能出现的私有资产（`assets.visibility` 非空且 ≠ `'family'`，或 `owner_id` 非空且 ≠ me）已做防御处理：不可见即 404、其上文档强制 `self`、`reconcileAssetDocumentsFts` 降级索引。无需改 schema。
4. **`year_map` 口径**：年份条目由家庭行程建立；`photos_count` 为“该年度家庭相册照片数”，`memories_count` 按回忆 `created_at` 年份统计且仅父行程为家庭可见的回忆；`self` 行程不进 `year_map`/`same_city_then_now`（即使 owner 本人）。
5. **周报 `handoffs`**：按 `created_at` 归周、全状态计入 total；`chores` 无完成记录不纳入。若产品口径需要“本周完成”而非“本周创建的完成率”，可后续调整（当前 T22 断言以此口径为准）。
6. **同步资源**：`asset_maintenance_plans` / `asset_maintenance_logs` / `asset_documents` **未注册进 `resources.ts`/`sync.ts`**（共享文件由 lead 管，且文档 `visibility` 列需要 `sync.ts` 特判才能安全同步；`asset_maintenance_logs` 为 append-only 无 `updated_at`/`deleted_at`，不建议进入同步）。App 目前通过上述 REST 端点读写即可；若 App 需要离线增量同步，patch-request §3 给出了完整可选 diff（plans + documents，只读 `shared`/特判过滤）。
7. **`POST` 状态码**：创建计划、创建文档返回 `201`；其余 `200`。
8. **cron 未接入前**：到期提醒由 `runAssetMaintenanceDue(db, now)` 手动/集成调用触发；lead 合入 `index.ts` 后每日 08:15 Asia/Shanghai 自动扫描。

## 6. 给 App 的集成要点

- 鉴权：所有请求带 `X-API-Key: <member api key>`（与现有 ApiClient 一致）；401 → `{error:'unauthorized', ...}`；404 统一按“不存在或无权查看”展示。
- 数据格式：请求/响应均 `snake_case` JSON；金额 `shared_expenses.total/by_category.amount/splits.amount` 为“元”（2 位小数），维护日志 `cost_cents` 为“分”（整数）。
- 资产维护页：
  - 进入资产详情 → `GET /api/assets/{assetId}/maintenance`，用 `plan/plans/logs/next_due_date` 渲染“下一个保养日 + 全部计划 + 维修史”；
  - 新建计划可选 `fixed_interval`（需 `next_due_date` 或 `last_done_at`）或 `after_completion`（可无日期，完成后再推算）；
  - “完成一次”调用 `POST /api/assets/maintenance-plans/{planId}/complete`，body 可带 `done_at`（YYYY-MM-DD，缺省今天）、`done_by`（缺省当前成员）、`cost_cents`、`note`；响应 `{log, plan}` 中 `plan.next_due_date` 即下次到期日；
  - 到期提醒会以普通家庭交接出现在既有交接列表/SSE `task_handoff` 中，`source_type='asset_maintenance'`、`source_id=<planId>`，可跳转到资产维护页；`default_assignee_id` 缺省为计划创建者。
- 票据文档：`GET/POST /api/assets/{assetId}/documents`、`DELETE /api/assets/documents/{id}`；`visibility` 默认 `family`（全家可见、可被全家 FTS 搜到），`self` 仅上传者可见可搜；仅上传者本人可删除（他人 403）；搜索复用既有 `/api/search`，结果会自然出现 `asset_documents` 类型（label 见 `fts.ts`）。
- 回忆 feed：`GET /api/family/memories/feed`（可选 `tz`、测试 `now`）；直接渲染 `on_this_day`（往年今日卡片，按 `kind` 区分行程/回忆/照片）、`year_map`（年度城市与计数）、`same_city_then_now`（同城今昔）；空数组即“暂无回忆”，不报错；数据实时计算，撤回/改 self 后下次刷新即消失。
- 家庭周报：`GET /api/reports/family/weekly`（默认本周一；可传 `week_start=YYYY-MM-DD` 必须为周一）；渲染 `shared_expenses`（total/count/by_category/splits）、`handoffs`（completion_rate 为 0..1 小数）、`footprint`、`highlights`；周报全员一致，不含任何个人私密数据。
- 错误处理：`body.error` 为字符串 code、`body.message` 为可直接展示的中文文案（与现有接口相同）；400/401/403/404 处理一致。
