# v1.6 增量：服药打卡依从性 + 余药续方提醒

> 范围：后端 `server/src/lib/medication-insights.ts`、`server/src/routes/medications-v16.ts`、DB 迁移；Flutter `app/lib/utils/medication_insights.dart`、`app/lib/pages/medication_page.dart`、`app/lib/pages/personal_extras_page.dart` 第 4 段、`app/lib/services/app_state.dart` / `api_client.dart` 最小新增。未改动 `profile_page.dart`、`kitchen_page.dart`、`health*`、`report*`、`ai_chat*`、`trends*`、`assets_*`。

## 1. 数据模型

### 1.1 `medications` 增列（幂等）

| 列 | 类型 | 默认/含义 |
| --- | --- | --- |
| `stock_qty` | REAL NULL | 当前余量；`NULL` 表示未记录 → 余药状态 `unknown` |
| `stock_unit` | TEXT | 单位（如 粒/片/ml），缺省空串 |
| `dose_per_take` | REAL DEFAULT 1 | 每次服药消耗的库存单位数 |
| `refill_remind_days` | INTEGER DEFAULT 7 | 提前提醒天数 |
| `refill_remind` | INTEGER DEFAULT 1 | 是否开启续药提醒（0/1） |

- `server/src/db/schema.sql`：`CREATE TABLE IF NOT EXISTS medications` 增列；新增 `medication_logs` 表与索引。
- `server/src/db/index.ts` 的 `migrateExtraColumns()`：`PRAGMA table_info(medications)` 检查后逐列 `ALTER TABLE medications ADD COLUMN ...`（幂等），并在 `CREATE TABLE IF NOT EXISTS medication_logs` + `CREATE UNIQUE INDEX IF NOT EXISTS ux_medication_logs_active ON medication_logs(medication_id, taken_date, slot) WHERE deleted_at IS NULL`。旧数据自动获得默认值，不重写既有行。
- `server/src/lib/resources.ts`：`medications` 仍为 private 资源；字段列表保持现状（新列通过 `SELECT *` / 通用行读写保留，PUT 部分更新不丢新列）。

### 1.2 `medication_logs`（打卡流水）

`id TEXT PK, owner_id TEXT, medication_id TEXT, slot TEXT, taken_date TEXT(YYYY-MM-DD), taken_at TEXT(ISO-8601 UTC), created_at TEXT, updated_at TEXT, deleted_at TEXT NULL`

- 唯一键 `(medication_id, taken_date, slot) WHERE deleted_at IS NULL` 防重复；撤销为软删（`deleted_at` 置时间），再次打卡复活同一行（`deleted_at=NULL`，刷新 `taken_at`），重复打卡幂等（保留首次 `taken_at`，返回 `already_taken: true`）。
- 同步限制：`medication_logs` **未注册** 为 resources 通用资源（`GET /api/medication-logs` 返回 404 属预期），仅通过专用路由写入/查询；离线时 Flutter 端回退写旧版 `taken_slots_json` / `last_taken_date`，联网后由 `syncAll` 沿用旧通道同步。`medications` 新列随通用资源行同步；服务端 `taken_slots_json` 对已排槽位镜像为 `slot→date`/`''`，`last_taken_date` 仅在各时段全部完成时写入该日期（读取时与 logs 取并集）。

## 2. 纯逻辑 `server/src/lib/medication-insights.ts`（Dart 同口径：`app/lib/utils/medication_insights.dart`）

- **时区/日期**：统一北京时间（UTC+8，无夏令时）。`today` 默认取北京“今天”；`?today=YYYY-MM-DD` 严格校验（真实日历日，`2026-02-30` 等拒绝 → 400 `invalid_query`）。
- **`schedule_time` 解析**：支持英文/中文逗号、空格分隔；每段 `HH:mm`（1–2 位小时、2 位分钟，`0:00–23:59`）；非法段丢弃并记录；去重后升序排序。空/非法 → 无槽位（不崩溃）。
- **当日时段**：`dueSlots` = 解析槽位；每槽状态 `taken / missed / pending`：已有 log（或旧版字段合并）为 `taken`；未服且 `slot <= 当前北京时间 HH:mm` 为 `missed`；否则 `pending`。`today` 早于药物创建日（按北京时间）→ 当日不产生应服时段；`is_active != 1` 或已软删的药物不参与统计。
- **依从率**：`adherence(days)` 取含今日在内的最近 `days` 天窗口，按药物逐日计算：应服 = 槽位数 × 落在窗口内且 ≥ 创建日的天数；已服 = 窗口内 `taken` 打卡数（log 或旧版字段）。`rate = taken / expected`，`expected = 0` 时 `rate = null`（界面显示 `—`）。返回 `taken / expected / rate / days`。
- **streak**：从今日（或昨日，若今日尚有待服）向前回溯，每个日历日“当日应服槽位全部已服”计 1 天；遇到不完整的一天即停；无槽位或创建日之前的日子不计。
- **续药**：`daily_usage = 每日槽位数 × dose_per_take`（无槽位/`dose_per_take<=0` → 0）。`stock_qty = NULL` → `unknown`；`<= 0` → `empty`；否则 `remaining_days = stock_qty / daily_usage`，`<= refill_remind_days` → `low`，否则 `ok`；`daily_usage == 0` 且有余量 → `ok`（无法估算天数，`remaining_days = null`）。`alert = refill_remind && (low || empty)`；`ok/unknown` 不告警。天数保留 1 位小数展示。
- **汇总 `summary`**：`due_today / taken_today / pending_today / missed_today / completed_today`（全部时段完成的药物数）/ `medications / completion_rate` / `adherence_7d / adherence_30d`（全体药物汇总的 taken/expected，`rate=taken/expected`）/ `streak_max` / `needs_refill`（`alert=true` 的条数）/ `stock_low / stock_empty / stock_unknown / stock_ok`。
- **非法输入兜底**：非对象/缺失字段/NaN/负数/超长字符串均安全归一；`take` 的 `at` 缺省为当前北京时间转 UTC；无时区后缀的 `at` 按 `+08:00` 解释；时间分量 `25:00`、`08:60` 等显式拒绝（不依赖 `DateTime.tryParse` 的静默进位）。

## 3. 接口（`server/src/routes/medications-v16.ts`，注册于 `server/src/app.ts` 一行）

全部走现有 `auth` 中间件 + `req.member`，仅操作 `owner_id = req.member.id` 的药物/日志；他人药物返回 404（不泄露存在性）；未鉴权 401。

| 方法与路径 | 说明 |
| --- | --- |
| `GET /api/medication-insights?today=YYYY-MM-DD` | 本人（`is_active=1` 且未删）药物的 `schedule[] / today{date,slots[],due,taken,missed,pending,completion_rate,completed} / adherence_7d / adherence_30d / streak / stock{status,qty,unit,dose_per_take,daily_usage,remaining_days,refill_remind_days,refill_remind,alert}` 与 `summary` |
| `POST /api/medications/:id/take` `{date, slot, at?}` | 校验药物归属/`date`/`slot` 合法且在排程内；幂等 upsert（重复打卡 `already_taken:true` 不重复计数）；返回更新后的 insights 单条与 `log` |
| `DELETE /api/medications/:id/take?date=&slot=` | 撤销当日某槽（软删对应 log；不存在/已撤销 → 幂等成功 `removed:false`） |
| `POST /api/medications/:id/refill` `{add_qty?}` | 缺省 `add_qty=1`；校验正数、≤10000、补充后 ≤100000（400 `invalid_add_qty` / `add_qty_too_large` / `stock_limit`，`stock_qty` 为 NULL 时按 0 起算）；写回 `medications.stock_qty` 并返回新 `stock` 与余量 |

校验失败统一 400（`{error, message}`）；错误码：`invalid_query` / `invalid_body` / `invalid_date` / `invalid_slot` / `slot_not_scheduled` / `not_found` / `invalid_add_qty` / `add_qty_too_large` / `stock_limit`。

## 4. Flutter

- `app/lib/utils/medication_insights.dart`：与服务端同口径纯逻辑（`parseScheduleTimes / normalizeSlot / beijingToday / isValidDay / normalizeTakenAt / effectiveTaken / dueSlotsFor / adherenceForRange / streakFor / stockInsightFor / medicationInsight / buildMedicationInsights / parseAddQty / nextStock` 及 `AdherenceRate / StockInsight / MedicationInsight / MedicationInsightsPayload / MedicationSummary` 数据类），用于离线计算与解析接口响应。
- `app/lib/pages/medication_page.dart`（`MedicationPage(state, {embedded})`）：
  - 顶部汇总卡：今日完成度（百分数 + 进度条）、7天依从率、最长连续、应服/已服/待服/漏服、30天依从率、`需补药 N` 提醒 pill。
  - 每药卡片：药名/剂量/服法/创建信息，每时段 pill（`HH:mm 已服` 可点撤销、`HH:mm 待服` 可直接打卡、`HH:mm 漏服 · 补打`），余药 pill（`余药不足 · 约剩 N 天` / `已空 · 需补药` / `余量未知 · 无法估算` / `余药约剩 N 天`，关提醒时追加 `提醒已关`），`补药` 按钮。
  - 补药弹窗：显示当前余量与每日估算用量，输入正整数/小数，非法值行内报错不提交；成功走 `SnackBar`（不使用 AlertDialog 确认）。
  - 新增药物弹窗（FAB `新增药物`）：本人姓名、药名、剂量、服药时间（中英文逗号/空格分隔）、每次消耗、当前库存（可空）、单位、提前提醒天数、是否开启提醒；校验必填、时间合法性、提醒天数 0–365、库存非负、每次消耗 > 0、单次余量上限。
  - 数据路径：已配置服务器时先 `GET /api/medication-insights`，打卡/撤销/补药/新增走服务端接口；请求失败时回退离线 `AppState`（`updateMedicationLegacyFields` 写 `taken_slots_json`/`last_taken_date`、`updateMedicationStock`、`addMedicationV16` 入 outbox，联网后自动同步），并以橙色横幅 + `SnackBar` 明确提示“离线模式/操作已离线保存”；未配置服务器（纯本地）直接离线。不读取/不泄露任何密钥。
- `app/lib/services/app_state.dart` 最小新增：`addMedicationV16(...)`、`updateMedicationLegacyFields(...)`、`updateMedicationStock(...)`（复用 `_optimisticUpsert` / `_saveCache` / `_flushOutboxInBackground`）。
- `app/lib/services/api_client.dart` 最小新增：`getMedicationInsights`、`takeMedicationSlot`、`undoTakenMedicationSlot`、`refillMedication`。
- `app/lib/pages/personal_extras_page.dart`：原 0 心愿单 / 1 成绩 GPA / 2 快递包裹 不变；末尾新增第 4 段 `服药打卡`（`SegmentedButton` 外包横向 `SingleChildScrollView`，320dp 不溢出），`initialTab: 3` 直达；第 4 段 AppBar 标题 `服药打卡`、隐藏父页 FAB、内容为 `MedicationPage(embedded: true)`（各药卡及「新增药物」按钮仍可用）。

## 5. 限制与未覆盖

- `medication_logs` 未接入通用同步 outbox：离线打卡只写旧字段并本地重算；联网后由 `syncAll` 走旧同步通道，服务端 logs 表不主动回填旧字段（读取时两者并集，不会双计）。多端并发修改同一药物库存时以服务端最后写入为准（无版本冲突检测，通用资源 `change_seq` 语义保持现状）。
- 旧版 `taken_slots_json` 仅表达“每槽最后打卡日期”，无时间戳/多次记录；经日志接口打卡后镜像写回旧字段，撤销时清除对应槽位日期。
- 余药按“每日应服槽位数 × 每次消耗”线性估算，不考虑按需服药、假期停药、临期损耗。
- 320dp 下既有「成绩/GPA」页内容有 17px 横向溢出（增量前已存在，不在本次范围）。
- 未在真机/真实服务器上做端到端网络验证（测试用临时 SQLite + 进程内 HTTP 路由与 Flutter widget/Fake AppState）。

## 6. 验证命令与真实结果（2026-12-20 19:08 +08:00）

| 命令（工作目录） | 结果 |
| --- | --- |
| `npx tsx scripts/check-medication-insights.mts`（`D:\AI AL\lifeos\server`） | 退出码 0，`RESULT: 52 passed, 0 failed` |
| `npx tsc --noEmit -p tsconfig.json`（`server`） | 退出码 0，无输出（0 error） |
| `flutter test --no-pub test/medication_insights_test.dart test/medication_page_test.dart test/widget_test.dart`（`app`） | 退出码 0，`00:04 +36: All tests passed!`（纯逻辑 26 + 页面/入口 9 + 既有 widget_test 1） |
| `flutter analyze --no-pub`（`app`） | `errors=0 warnings=0 infos=139`（全仓既有 info，主要为 `material.dart` 弃用提示；本次新增文件仅剩 2 条 `material.dart` 弃用 info，与全仓惯例一致）；因存在 info 退出码为 1 |

服务端脚本覆盖：时间解析边界（逗号/中文逗号/空格、越界时间、去重排序）、北京时间跨日边界（UTC 16:00）、`today` 严格校验、打卡幂等与重复不重复计数、撤销与再次打卡复活、7/30 天依从率（含创建日边界）、streak、库存 low/empty/unknown/ok 与提醒开关、补药非法数量/上限/小数、401、`today` 非法 400、越权访问他人药物 404、旧字段兼容、迁移幂等（旧表升级 + 重复执行自愈）。Flutter 测试覆盖：解析/时区/日期、依从率/streak/余量状态、卡片/时段 pill/补药弹窗/新增药物表单校验与保存、离线回退写旧字段、失败回退提示、入口 0/1/2/3 标题与 320dp 窄屏不溢出。
