# v2.0 App 端实施记录（资产维护与票据 / 家庭共同回忆 / 家庭公共周报）

实施代理：v20-app　｜　工作目录：`app/`　｜　契约依据：`docs/v18/server-v20.md`（已通读并对照 `server/src/modules/v20/*.ts` 字段、错误码与示例核对）。

## 1. 改动文件

### 新建

| 文件 | 行数 | 说明 |
| --- | --- | --- |
| `app/lib/services/v20_service.dart` | ~697 | 纯 API service + 视图模型（`V20AssetMaintenance` / `V20MaintenanceCompleteResult` / `V20MemoriesFeed` / `V20FamilyWeekly`）+ 中文标签与日期/金额工具 |
| `app/lib/pages/asset_maintenance_page.dart` | ~1924 | `AssetMaintenancePage(state, assetId, assetName, service, now)`：维护计划 CRUD、标记完成、历史日志、票据/说明书文档 |
| `app/lib/pages/family_memories_page.dart` | ~823 | `FamilyMemoriesPage(state, service, now)`：那年今日 / 年度家庭地图 / 同城今昔三分区 |
| `app/lib/pages/family_weekly_page.dart` | ~804 | `FamilyWeeklyPage(state, service, now)`：公共周报 + 上一周/下一周/回到本周 |
| `app/test/v20_app_test.dart` | ~1882 | 19 个 widget 测试（fake HTTP，`MockClient`，不触网） |
| `docs/v18/v20-app.md` | — | 本文件 |

### 最小改动既有文件（仅此 2 个）

| 文件 | 改动 |
| --- | --- |
| `app/lib/pages/assets_depreciation_page.dart` | 头部：引 `asset_maintenance_page.dart`；`_buildAssetRow` 资产卡片内追加 `OutlinedButton`（key `asset-maintenance-entry-<assetId>`，文案「维护与票据」），点击 `Navigator.push` → `AssetMaintenancePage(state, assetId, assetName)`。该页（`AssetsDepreciationPage`）才是 App 内展示资产清单的页面，`assets_page.dart` 实为「退款识别」扫描页，故入口落在此处。 |
| `app/lib/pages/family_hub_page.dart` | 头部：引 `family_memories_page.dart`、`family_weekly_page.dart`；「家人共享空间」入口卡列表追加两项：「共同回忆」（key `family-hub-memories-entry`，副标题「那年今日 · 年度地图 · 同城今昔」）→ `FamilyMemoriesPage`；「家庭周报」（key `family-hub-weekly-entry`，副标题「公共支出 · 家务交接 · 共同足迹」）→ `FamilyWeeklyPage`。 |

**未触碰**任何禁止文件（`main.dart` / `app_state.dart` / `api_client.dart` / `pubspec.yaml` / `tokens.dart` / `family_chat_page.dart` / `trends_page.dart` / `trends/*` / `universal_scan_page.dart` / `ai_chat_page.dart` / `chat/*` / `docs/v18/CONTRACT.md`），未做任何 git 写操作。

## 2. API 映射

`V20Service` 为纯 API 层，不自读全局状态：`V20Service(baseUrl:, apiKey:, httpClient:)`（页面经 `V20Service.fromClient(state.client)` 构造，取 `state.client.baseUrl/apiKey`；测试注入 `MockClient`）。请求统一走 `_send(method, path, {query, body})`，带 `X-API-Key` 头，20s 超时，非 2xx 解析为 `ApiException`，业务错误用 `describeV20Error` 转中文友好提示。

| Service 方法 | HTTP | 路径 | 页面使用处 |
| --- | --- | --- | --- |
| `getAssetMaintenance(assetId)` | GET | `/api/assets/{assetId}/maintenance` | 资产维护页首屏 / 每次刷新（计划+日志+资产名） |
| `createMaintenancePlan(assetId, body)` | POST | `/api/assets/{assetId}/maintenance-plans` | 新增计划底部弹窗 |
| `updateMaintenancePlan(planId, body)` | PUT | `/api/assets/maintenance-plans/{planId}` | 编辑计划底部弹窗（整单更新，含 `default_assignee_id` 清空） |
| `patchMaintenancePlan(planId, body)` | PATCH | `/api/assets/maintenance-plans/{planId}` | 与 PUT 共用同一路径的局部更新能力（service 已封装，页面编辑用 PUT；无需改 `api_client.dart`） |
| `deleteMaintenancePlan(planId)` | DELETE | `/api/assets/maintenance-plans/{planId}` | 删除计划（先弹确认框） |
| `completeMaintenancePlan(planId, {doneAt, costCents, note})` | POST | `/api/assets/maintenance-plans/{planId}/complete` | 标记完成弹窗（`done_at` / `cost_cents` / `note` 为空时省略） |
| `listAssetDocuments(assetId)` | GET | `/api/assets/{assetId}/documents` | 文档区刷新（首屏由 `getAssetMaintenance` 一并读取后单独再拉文档列表） |
| `createAssetDocument(assetId, body)` | POST | `/api/assets/{assetId}/documents` | 新增票据/说明书表单 |
| `deleteAssetDocument(id)` | DELETE | `/api/assets/documents/{id}` | 删除文档（确认框） |
| `getFamilyMemoriesFeed({tz, now})` | GET | `/api/family/memories/feed` | 共同回忆页（不传 `tz/now`，由服务端按 Asia/Shanghai 取「今天」；下拉刷新重新请求） |
| `getFamilyWeeklyReport(weekStart)` | GET | `/api/reports/family/weekly?week_start=YYYY-MM-DD` | 家庭周报页（`week_start` 恒为周一） |

### 请求体字段（与服务端 `server/src/modules/v20/*.ts` 对齐）

- 计划（新增 POST / 编辑 PUT）：`title`、`schedule_type`（`fixed_interval` 固定周期 / `after_completion` 完成后推算）、`interval_days`（≥1）、`next_due_date`（固定周期：下次到期日，可空但需与上次完成日二选一；完成后推算：按上次完成日推算）、`last_done_at`（可空）、`default_assignee_id`（可空，取全家成员 id）、`notes`（可空）。
- 完成：`done_at`（YYYY-MM-DD，默认上海今天）、`cost_cents`（整数分，可选）、`note`（可选）。响应新计划 `next_due_date` 回填并刷新页面顶部/计划行高亮。
- 文档：`title`、`doc_type`（`invoice` 发票 / `manual` 说明书 / `warranty` 保修卡 / `repair` 维修单）、`visibility`（`family` 全家可见 / `self` 仅自己可见）、可选 `file_url`、`ocr_summary`（留空不发送）。
- 周报 `week_start` 计算：`shanghaiNow()` 取 UTC+8 的日期，`mondayOfShanghaiWeek()` 回退到本周一；`shiftWeekStart(±7)` 用于上一周/下一周；「回到本周」重新取上海今天所在周一。

### 响应解析要点

- 维护：`{asset:{id,name}, plans:[…], logs:[…], next_due_date}`；计划字段 `id/title/schedule_type/interval_days/next_due_date/last_done_at/default_assignee_id/assignee_name/notes/overdue/days_until_due?` 等做空安全解析，`days_until_due` 缺失时由 `daysBetweenYmd(上海今天, next_due_date)` 兜底；逾期/今天/剩余天数按 `<0 / ==0 / >0` 高亮。
- 回忆 feed：`generated_at/tz/date/on_this_day[]/year_map[]/same_city_then_now[]`；`on_this_day` 项含 `year, date, kind(trip|memory|photo), title, place, content, photo_urls[], trip_id, memory_id, photo_id`；`year_map` 项 `{year, cities:[{city,count,first_visited,last_visited}], trips_count, memories_count, photos_count}`；`same_city_then_now` 项 `{city, visits:[{year,date,trip_id,title}]}`。
- 周报：`week_start, week_end, generated_at, shared_expenses{total,count,by_category[{category,amount,count}],splits[{name,amount}]}, handoffs{total,completed,completion_rate?,by_status{offered,accepted,declined,withdrawn,completed}}, footprint{new_trips,new_memories,new_photos,cities[]}, highlights[]`；`completion_rate` 缺失时用 `completed/total`（total=0 → 0%）兜底。
- 错误码文案（`describeV20Error`）：401 →「登录状态已失效，请检查 API Key 后重试」；403 →「没有权限：<服务端 message>」；404 → 服务端 message 或「内容不存在或已删除，请刷新后重试」；网络/超时 → 友好提示并可重试；其余展示服务端中文 message。

## 3. 页面能力

### 资产维护与票据（`AssetMaintenancePage`）

- 顶部：AppBar「维护与票据」+ 资产名；`RefreshIndicator` 下拉刷新；`AppAsyncView` 负责骨架（`Semantics` 标签「加载中」）/ 错误态（「加载失败」+ message + 「重试」）/ 空态。
- 维护计划卡片：标题、周期标签（固定周期/完成后推算）、「每 N 天」、下次到期日、「已逾期 N 天 / 今天到期 / 还有 N 天」高亮色块、默认负责人（成员名或「未指定」）；每张卡有「标记完成」「编辑」「删除」按钮。
- 新增/编辑计划底部弹窗：标题必填、间隔天数整数 ≥1、周期分段选择（`fixed_interval`/`after_completion`）、下次到期日/上次完成日 `YYYY-MM-DD` 校验（固定周期二者至少其一）、负责人下拉（全家成员 + 未指定）、备注；提交中禁用防重复提交，失败在表单内显示错误并保留输入。编辑时预填原值，提交 PUT；删除先弹中文确认框，取消不发请求，确认后 DELETE 并刷新。
- 标记完成弹窗：完成日期默认上海今天（可改）、费用（元，最多两位小数，转分 `cost_cents`；留空不发送）、备注（留空不发送）；完成后刷新展示服务端返回的计划新 `next_due_date` 与新增日志；错误在弹窗内展示。
- 维护/维修历史日志列表：日期、金额（`formatCostCents`，如 `¥128.50`）、成员、备注；无日志空态。
- 票据/说明书文档区：按四类中文标签（发票/说明书/保修卡/维修单）+ 可见范围标签（全家可见/仅自己可见）、标题、`ocr_summary`、`file_url` 可点击外链与「复制」按钮（复制到剪贴板并提示）；「新增票据 / 说明书」底部弹窗（标题必填，类型与可见范围分段选择，`file_url`/`ocr_summary` 可选，留空不发送）；删除确认后 DELETE；403/404 展示友好错误提示。

### 家庭共同回忆（`FamilyMemoriesPage`）

- 三分区（`AppSectionTitle` + `AppCard`）：「那年今日」`on_this_day`（年份徽标 + 类型标签 trip 行程 / memory 回忆 / photo 照片 + 标题/地点/正文/照片数）；「年度家庭地图」`year_map`（年份、城市 chips、行程/回忆/照片计数）；「同城今昔」`same_city_then_now`（城市 + 年份时间线）。
- 每段独立空态，文案说明「仅聚合全家可见的行程、回忆与相册」。支持下拉刷新、首屏 loading 骨架、错误重试（401 友好提示）。

### 家庭公共周报（`FamilyWeeklyPage`）

- 顶部周切换器：`上一周`（key `weekly-prev-week`）、区间 `YYYY-MM-DD ~ YYYY-MM-DD`、`下一周`（`weekly-next-week`）、非本周时出现 `回到本周`（`weekly-back-to-this-week`）；周标签「本周 / 上周 / N 周前 / 下周 / N 周后 · 周一至周日（Asia/Shanghai）」。
- 区块：本周公共支出（总额、笔数、分类占比、成员分摊 `splits`）；家务交接（完成率百分比、`completed/total`、各状态计数）；共同足迹增量（`+new_trips` 行程 / `+new_memories` 回忆 / `+new_photos` 照片 + 城市）；本周亮点 `highlights[]`。
- 空周：支出/交接/亮点分别展示说明性空态，足迹显示 +0 与空城市提示；切换周时展示加载态，失败展示错误态并「重试」当前 `week_start`。

### 入口

- 资产页（`AssetsDepreciationPage`）：每张资产卡片底部「维护与票据」按钮 → `AssetMaintenancePage`。
- 家庭中心（`FamilyHubPage`）：「共同回忆」「家庭周报」两个入口 → 对应页面。

## 4. 验证命令与结果

| 命令 | 结果 |
| --- | --- |
| `flutter test --no-pub test/v20_app_test.dart` | **19 passed / 0 failed**（`00:05 +19: All tests passed!`） |
| `flutter test --no-pub test/asset_insights_test.dart test/family_message_test.dart test/family_chat_v17_test.dart test/family_album_v17_test.dart test/family_album_test.dart test/family_chat_media_v17_test.dart test/family_chat_c4_v18_test.dart` | **95 passed / 0 failed**（`+95: All tests passed!`；现有资产/家庭相关测试无回归） |
| `flutter analyze --no-pub lib/services/v20_service.dart lib/pages/asset_maintenance_page.dart lib/pages/family_memories_page.dart lib/pages/family_weekly_page.dart lib/pages/assets_depreciation_page.dart lib/pages/family_hub_page.dart test/v20_app_test.dart` | **0 error / 0 warning**；10 条 info 均为 `deprecated_member_use`（`package:flutter/material.dart`，与仓库既有文件一致的 SDK 提示，见下）或 `family_hub_page.dart` 原有 4 条 info（第 467、468、854、960 行，非本次改动引入）。 |

### `test/v20_app_test.dart` 覆盖（19 个 testWidgets，360×800 视口）

1. 资产维护加载骨架 → 计划/日志/文档全量渲染（逾期/今天/剩余高亮、四类文档、链接与复制）。
2. 资产维护空态（无计划/日志/文档的引导与计数）。
3. 401 友好提示 → 重试恢复；403 删除票据提示无权限。
4. 加载与删除进行中按钮禁用、不重复提交。
5. 新增计划：标题/间隔校验 → 选择周期与负责人 → POST 请求体断言与刷新结果。
6. 编辑计划：预填原值 → PUT 请求体 → 列表与高亮刷新。
7. 标记完成：默认今天 + 费用校验 → `done_at/cost_cents/note` → 推算下次日期与新日志。
8. 标记完成：费用留空时不发送 `cost_cents` / `note`。
9. 删除计划：取消不发请求；确认后 DELETE 并刷新；404 友好提示。
10. 票据文档：新增校验 → 类型/可见范围 → POST 请求体 → 刷新；删除确认后 DELETE。
11. 票据文档：可选字段留空时 POST 只带 `title/doc_type/visibility`（默认发票 + 全家可见）。
12. 回忆三分区渲染 + 下拉刷新。
13. 回忆整周空白：三分区各自空态与聚合范围说明。
14. 回忆加载骨架 → 401 → 重试恢复。
15. 周报本周渲染：支出/分摊、交接完成率、足迹增量、亮点、统计区间。
16. 周报切换周：上一周 / 再上一周（空周）/ 回到本周 / 下一周 / 跨年周，`week_start` 始终为周一；空周分区空态。
17. 周报加载骨架 → 首屏 500 → 切换周失败错误态 → 重试恢复。
18. 入口接线：资产页「维护与票据」→ `AssetMaintenancePage`（按资产 id 进入）。
19. 入口接线：家庭中心「共同回忆」「家庭周报」→ 对应页面。

## 5. patch-requests

**无。** 未修改任何禁止文件，无需 lead 额外接线或打 patch。

## 6. 遗留问题 / 说明

1. **SDK `material.dart` 弃用 info**：本机 Flutter SDK 将 `package:flutter/material.dart` 标为 deprecated，建议 `package:material_ui/material_ui.dart`；但本 App 根组件及全仓库既有页面均为 `flutter/material.dart`，实测页面改用 `material_ui` 后与 App 的 `MaterialApp` 运行时不兼容（widget 测试运行时抛错），故新文件与现有代码保持一致使用 `flutter/material.dart`，仅产生 info 级提示（0 error / 0 warning）。待项目统一迁移 `material_ui` 时一并处理。
2. **`PATCH` 封装未在页面使用**：`patchMaintenancePlan` 已按要求封装于 service（页面编辑走 `PUT`，与契约一致）；未改动 `api_client.dart`。
3. **测试为 fake HTTP**：`v20_app_test.dart` 通过 `MockClient` 注入假服务端，不依赖真实网络与后端进程；真实服务端联调需在整体验收时进行。
4. **资产页面文件名**：任务描述写的是 `assets_page.dart`，读代码后确认资产清单在 `assets_depreciation_page.dart`（`assets_page.dart` 为退款识别扫描页），入口因此落在 `assets_depreciation_page.dart`；符合「先读代码再定」的最小改动原则。
5. 本代理负责范围内未发现他人改动导致的编译失败；现有 7 个资产/家庭测试文件全部通过。
