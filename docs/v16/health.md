# v1.6 C 手环 / 健康数据接入

> 范围：复用并扩展 `daily_metrics`（步数 / 静息心率 / 睡眠评分 / 睡眠时长 / 来源 / 优先级 / 采集时间），新增 CSV 导入、截图 AI 识图、手动补录与健康查询 API；Flutter 新增可独立构造的 `HealthPage`（三张卡 + 7 天趋势 + 三个录入入口）。**不接华为 Health Kit / Health Connect SDK**，不引入新依赖，不改 `pubspec.yaml`、`main.dart`、`profile_page.dart`、`ai_chat_page.dart`、`trends_page.dart`。
>
> 设计基线：[LifeOS-全项目对照开源总方案.md](../../../docs/03-历史/总方案与版本/LifeOS-全项目对照开源总方案.md) A.3.3（健康数据接入、来源优先级、醒来日归属、缺失不补零）。

## 1. 数据流总览

```
CSV（华为运动健康/通用列名） ──POST /api/health/import──▶ parseHealthCsv → importHealthCsv ─┐
截图（image_picker） ──POST /api/health/recognize──▶ 视觉大模型只提取 5 字段（不落库）        │
        └─ 用户确认后 POST /api/health/records（source: screenshot_ai） ─────────────────────┤
手动补录 ──POST /api/health/records（source: manual） ───────────────────────────────────────┤
                                                                                           ▼
                                          upsertHealthRecord（醒来日归属 + 来源优先级 + recorded_at）
                                                                                           ▼
                                                               daily_metrics（owner_id + metric_date 主键）
                                                                                           ▼
GET /api/health/daily（范围）· GET /api/health/latest（最新） ──▶ HealthService ──▶ HealthPage
```

服务端核心：`server/src/lib/health.ts`（纯函数 + 领域逻辑，1320 行）；路由：`server/src/routes/health.ts`；离线验收：`server/scripts/check-health.mts`。
Flutter：`app/lib/services/health_service.dart`（模型/格式化 helper/HTTP 服务）、`app/lib/pages/health_page.dart`、`app/lib/widgets/health/health_metric_card.dart`、`app/lib/widgets/health/health_trend_chart.dart`；测试：`app/test/health_test.dart`。

## 2. 数据层：复用 / 扩展 `daily_metrics`

`daily_metrics` 保持 `PRIMARY KEY (owner_id, metric_date)`，`visibility: 'private'`（`server/src/lib/resources.ts`），按成员隔离、家庭内不可见，沿用原有资源接口与同步逻辑。健康相关列：

| 列 | 类型 | 说明 |
| --- | --- | --- |
| `metric_date` | TEXT NOT NULL | `YYYY-MM-DD`，即数据归属日；睡眠类记录 = **醒来日** |
| `steps` | INTEGER | 步数（0..200000），可空，缺失 = NULL，**绝不补 0** |
| `resting_hr` | INTEGER | 静息心率（20..250 次/分），可空 |
| `sleep_score` | INTEGER | 睡眠评分（0..100），可空 |
| `sleep_minutes` | INTEGER | 睡眠总时长（0..1440 分钟），可空；写入时同步写既有 `sleep_duration_min`，旧消费者（AI 摘要 / 周报 / 通用资源）读到同一份值 |
| `source_device` | TEXT | 来源设备 / 文件名标签（如 `HUAWEI Band 9`、导入时的 filename/device） |
| `source_priority` | INTEGER NOT NULL DEFAULT 0 | 来源优先级数值（见 §3），0 表示历史旧行，读取时按 `source` 推导 |
| `recorded_at` | TEXT | 记录 / 采集时间（ISO8601 UTC）；同优先级冲突时取较新者；缺省为服务端写入时刻 |
| `source` | TEXT NOT NULL | CHECK 放宽为 `auto / manual / screenshot_ai / huawei_health / health_connect / csv_import` 六值 |
| `created_at` · `updated_at` · `deleted_at` · `change_seq` | — | 沿用既有同步审计列；写操作由既有触发器推进 `change_seq`，进入增量同步 |

### 2.1 幂等迁移 `migrateDailyMetrics(db)`（`server/src/db/index.ts`）

- 位置：`initDb()` 中在 `migrateChangeSeq(db)` **之前**调用，保证重建表时 `change_seq` 已存在并被保留。
- 旧库缺列：`ALTER TABLE ADD COLUMN` 幂等补齐 `steps / resting_hr / sleep_score / sleep_minutes / source_device / source_priority(INTEGER NOT NULL DEFAULT 0) / recorded_at`。
- `source` 的 CHECK 约束无法 `ALTER`：通过重建表 `daily_metrics_new` 完成——按旧表实际列动态拷贝全部数据（缺列补默认值，**保留 `change_seq` 原值**与 `updated_at`），拷贝后 `DROP` 旧表、`RENAME` 新表，并恢复既有索引 `ix_metrics_updated` / `ix_daily_metrics_change_seq`。
- 旧行回填：迁移时按 `source` 推导并回填 `source_priority`（`huawei_health`=60、`health_connect`=50、`csv_import`=40、`screenshot_ai`=30、`auto`=20、`manual`=10），`recorded_at` 缺省回填 `updated_at`。
- 幂等：已是最新结构的库（列齐全且 CHECK 已含 `csv_import`）直接早返回，不重建表、不改数据；重复执行安全。最小测试库（无 `daily_metrics` 表）直接跳过。
- `schema.sql` 的 `CREATE TABLE IF NOT EXISTS daily_metrics` 同步是全量新结构；`migrateDailyMetrics` 在其后兜底旧库。

### 2.2 归属、缺失与真实 0

- **醒来日归属**：同一晚跨午夜的睡眠（如 23:00 → 次日 07:30）统一归属「醒来日」= `metric_date`；日期列别名优先识别 `醒来日期 / 醒来时间 / 起床时间 / wake_date / sleep_date / sleep_end`；带时间的值只取书写当地的日期部分（`2026-12-19 07:30` → `2026-12-19`）。与既有 `sleep_end` 口径一致。
- **缺失日不补零**：`listHealthDays` / `getLatestHealthDay` 只返回真实存在且有健康指标的行（`deleted_at IS NULL AND (steps IS NOT NULL OR resting_hr IS NOT NULL OR ...)`），缺失日**不会出现在结果里**，更不会生成 0 值行；客户端按日期轴把缺失槽位显示为「暂无数据 / —」。
- **真实 0 保留**：`steps = 0`、`sleep_minutes = 0` 等合法 0 值会正常存储、返回并显示为 `0`（与 `null` 严格区分）。
- **写入只带非 null 字段**：服务端 `upsertHealthRecord` 对未提供的指标保留 NULL，不会把缺失写成 0，也不会清空已有值（高优先级覆盖时按字段 `incoming ?? existing` 合并）。
- **旧数据兼容**：读取时 `sleep_minutes = COALESCE(sleep_minutes, sleep_duration_min)`，历史行只有 `sleep_duration_min` 也能展示睡眠时长。

### 2.3 成员隔离与可见性

- `daily_metrics` 为 `private` 资源：`GET /api/health/daily`、`/latest`、`POST /records`、`/import`、`/recognize` 一律以 `req.member.id`（全局鉴权钩子注入）作为 `owner_id`，不接受客户端指定归属。
- 任何请求若在 query 或 body 中显式携带 `owner_id` / `member_id` 且与当前成员不同 → **403 `forbidden`**（「只能访问自己的健康数据」），不泄露他人数据是否存在；未携带或等于本人则放行。
- 未登录 / 无效 API Key → 401（沿用全局鉴权）；成员 B 查询不到成员 A 的任何健康行，写入也不会串成员。

## 3. 来源优先级与冲突解决（`upsertHealthRecord`）

| 来源 `source` | 优先级 | 中文标签 | 当前接入方式 |
| --- | --- | --- | --- |
| `huawei_health` | 60 | 华为运动健康 | 预留枚举值（**未接 SDK**；CSV 导入的数据 `source` 记为 `csv_import`，设备名写入 `source_device`） |
| `health_connect` | 50 | Health Connect | 预留枚举值 |
| `csv_import` | 40 | CSV 导入 | `POST /api/health/import` |
| `screenshot_ai` | 30 | 截图识图 | 用户确认后 `POST /api/health/records`（`source: screenshot_ai`） |
| `auto` | 20 | 自动采集 | 既有自动/通用资源写入 |
| `manual` | 10 | 手动录入 | `POST /api/health/records`（缺省 `source: manual`） |

数值越大越可信（`SOURCE_PRIORITY` / `priorityForSource` / `healthSourceLabel`）。同一 `(owner_id, metric_date)` 的冲突规则：

| 情形 | 结果 `action` | 行为 |
| --- | --- | --- |
| 该日无行，或原行已软删除（`deleted_at` 非空） | `inserted` | 新建 / 复活，写入 incoming 全部字段与元数据（`source / source_device / source_priority / recorded_at`），`deleted_at = NULL` |
| incoming 优先级 **更高**；或同优先级且 `recorded_at` **不早于**已有（缺省用当前写入时刻） | `updated` | 非空字段覆盖、空字段保留原值；`sleep_duration_min` 同步；来源元数据取 incoming；跨来源覆盖且 incoming 未带设备名时清空 `source_device`（不沿用旧来源设备） |
| incoming 优先级更低，或同优先级但 `recorded_at` 更早 | `merged` 或 `skipped` | **只补原行为 NULL 的字段**（`filled_missing`），不覆盖已有值，原 `source / source_device / source_priority / recorded_at` 保持不变；无可补则 `skipped`，`code = lower_priority`（优先级低）或 `older_conflict`（同优先级更旧） |
| 合并/覆盖后四个指标值与已有完全相同 | `skipped` | `code = unchanged`（「数据无变化」）；软删除行复活除外 |

- 所有"跳过"都会带中文 `reason`，CSV 导入汇总进 `skipped_rows` 供 UI 展示。历史旧行的 `source_priority = 0` 时按 `source` 推导优先级比较。
- CSV 同文件内同一日期多行按出现顺序逐行 upsert（后行同优先级且 `recorded_at` 缺省取导入时刻，因此后行生效——即"后出现覆盖先出现"）；跨来源按上表规则。
- CSV 导入整体在单事务内执行，任一步失败整体回滚。

## 4. HTTP API（`server/src/routes/health.ts`，注册于 `app.ts` `registerHealthRoutes(app)`）

全部需要登录态（沿用全局鉴权钩子）；错误统一为 `{ error, message }`（`HttpError`）。时间「今天」按 Asia/Shanghai。

| 方法与路径 | 说明 |
| --- | --- |
| `GET /api/health/daily?days=7` | 范围查询。`days` 1..366（默认 7，含今天，`from = to - (days-1)`）；或 `from` / `to`（`YYYY-MM-DD`）；`to` 缺省为今天；`from > to` → 400 `invalid_range`；跨度 > 366 天 → 400 `range_too_large`。返回 `{ from, to, count, days: HealthDay[], llm_configured }`，`days` 按日期升序，**仅真实存在的行**。 |
| `GET /api/health/latest?on_or_before=YYYY-MM-DD` | 最新一条有健康指标的记录（`on_or_before` 可选截断，缺省今天）。返回 `{ latest: HealthDay \| null, llm_configured }`；无数据时 `latest = null`。 |
| `POST /api/health/records` | 手动补录 / 截图确认后保存。body：`date`（或 `metric_date`）必填；`steps / resting_hr / sleep_score / sleep_minutes` 可选 number\|null；`source` ∈ `manual`（默认）\| `screenshot_ai`；`source_device?`；`recorded_at?`。校验：范围（`invalid_metric`）、日期（`invalid_date`）、`recorded_at`（`invalid_recorded_at`）、越权 `owner_id/member_id`（403 `forbidden`）。返回 `{ outcome: UpsertOutcome, day: HealthDay }`。 |
| `POST /api/health/import` | CSV 导入。body：`csv`（必填，≤ 8MB）、`filename?`（≤200 且缺省作为设备标签）、`device?`（≤120）。返回 `HealthImportSummary` + `source_label: 'CSV 导入'`：`{ source:'csv_import', total, inserted, updated, merged, skipped, dates:string[], outcomes:UpsertOutcome[], skipped_rows:CsvSkip[], source_label }`。CSV 为空 → 400 `invalid_csv`；无法识别 → 400 `invalid_csv`。 |
| `POST /api/health/recognize` | 截图识图（只提取不落库）。body：`image_base64`（纯 base64 或 `data:image/...;base64,` 前缀，解码后 ≤ 2MB，否则 413）、`mime` ∈ `image/jpeg \| image/jpg \| image/png \| image/webp`（默认 `image/jpeg`；`jpg` 归一为 `jpeg`）。返回 `{ fields, warnings: string[], model, usage, llm_configured: true }`；未配置大模型 → 503 `llm_not_configured`；配额/限流 → 429 原样；其他上游故障 → 502 `recognize_failed`；模型输出非 JSON / 不可解析 → 200 全 null + warning（降级为手动补录）。 |
| `GET /api/health/meta` | 字段范围 `metrics`、来源列表 `sources`（含 `available`）、`llm_configured`、`sdk_sync: false`。不含个人数据。 |

**`HealthDay` 视图**（缺失指标恒为 `null`，不补 0）：

```json
{
  "date": "2026-12-19",
  "steps": 8532, "resting_hr": 58, "sleep_score": 86, "sleep_minutes": 445,
  "source": "csv_import", "source_label": "CSV 导入", "source_device": "HUAWEI Band 9.csv",
  "source_priority": 40, "recorded_at": "2026-12-19T00:30:00.000Z", "updated_at": "2026-12-20T02:00:00.000Z"
}
```

**指标边界** `HEALTH_METRIC_LIMITS`：`steps` 0..200000 步；`resting_hr` 20..250 次/分；`sleep_score` 0..100 分；`sleep_minutes` 0..1440 分钟。非整数四舍五入（数值型）或取前导数字（文本型）。

## 5. CSV 导入（`parseHealthCsv` / `importHealthCsv`）

- **编码与清洗**：去 UTF-8 BOM（`\uFEFF`）；全角转半角（数字、括号、斜杠、冒号、空格）；去表头首尾空白、下划线、连字符并小写归一；自动识别逗号 / 制表符 / 分号分隔；支持 RFC4180 引号字段（引号内可含分隔符、换行、`""` 转义）。
- **说明行容错**：自动跳过表头之前的标题/账号信息行（如华为运动健康导出顶部的"华为运动健康数据导出 / 账号 / 时间范围"），取**第一个同时含日期列与至少一个指标列**的行作表头。
- **列名别名**（任一命中即可，大小写/空格/下划线/括号内单位不敏感）：
  - 日期：`日期 / date / day / metric_date / 测量日期 / 统计日期 / 记录日期 / 数据日期 / 数据时间 / 时间 / time / timestamp / 醒来日期 / 醒来时间 / 起床时间 / 起床日期 / wake_date / wake_up_date / wakeup_date / sleep_date / 睡眠日期 / sleep_end / 结束时间`
  - 步数：`步数 / steps / step / step_count / stepcount / total_steps / 总步数 / 每日步数 / 活动步数 / 步数统计 / 全天步数`
  - 静息心率：`静息心率 / resting_hr / restinghr / resting_heart_rate / restingheartrate / 平均静息心率 / 静息心率平均值 / resting_hr_bpm`
  - 睡眠评分：`睡眠评分 / sleep_score / sleepscore / 睡眠得分 / sleep_quality_score / 睡眠质量评分`
  - 睡眠时长：`睡眠时长 / sleep_minutes / sleepminutes / sleep_duration / sleep_duration_min / sleepduration / 睡眠总时长 / 睡眠时间 / 总睡眠时长 / 睡眠 / sleep_hours / 睡眠小时数`（表头带「小时 / h / hrs」→ 按小时×60；带「分钟 / min / 分」→ 按分钟；`sleep_minutes` → 分钟；`sleep_hours` → 小时；否则自动：≤24 视为小时、>24 视为分钟）
  - 设备：`设备 / 设备名称 / device / device_name / 来源设备 / 终端 / 手环 / 穿戴设备`
  - 采集时间：`recorded_at / recordedat / updated_at / updatedat / 更新时间 / 同步时间 / capture_time / 采集时间`
- **日期格式容错**（`normalizeDate`）：`YYYY-MM-DD / YYYY/M/D / YYYY.M.D / YYYY年M月D日 / YYYYMMDD / M/D/YYYY 或 D/M/YYYY（首段 >12 时判为日/月/年）/ 带时间的时间串（取书写当地日期）/ Excel 序列号（20000..80000）/ 「M月D日」（按今天补年份，晚于今天视为去年）`。无效日期（如 2/30）→ null，**绝不猜测**。
- **数值清洗**（`parseHealthInt`）：容忍千分位 `8,532`、全角逗号、空白、单位后缀 `8532 步`、`72 次/分`、`85分`；`- / -- / — / null / none / n/a / na / 暂无 / 无 / 未知 / /` 与空串 → 缺失。**睡眠时长**额外支持 `7h30m`、`7小时30分`、`7.5h`、`450分钟`、`450min`、`07:30`、`7:30:00`、数字（按单位提示换算）；> 24h 或非法 → null。
- **逐行结果**：每行带 CSV 行号（1-based，含表头行）与日期（可解析时）。跳过原因 `CsvSkip = { row, date, code, reason }`：
  - `invalid_date`：日期为空或无法解析（如「日期无法识别」）；
  - `invalid_value`：某指标非空但无法识别或超出范围（如 `步数无法识别或超出范围（收到 "abc"）`）；
  - `empty`：该行没有可导入的指标（步数/静息心率/睡眠评分/睡眠时长全为空）；
  - 冲突阶段的 `lower_priority` / `older_conflict` / `unchanged` 来自 `upsertHealthRecord`，同样进入 `skipped_rows`。
  - 说明：坏行不中断整份导入（跳过并记录原因）；缺表头/缺指标列/空文件 → `HealthCsvError` → 400 `invalid_csv`。
- 成功行按 `source = csv_import`、`source_priority = 40`、`source_device = device ?? filename ?? CSV 内设备列` 写入；行内带设备列时优先用行内值。

## 6. 截图 AI 识图（`/api/health/recognize`）

- **只提取 5 个白名单字段**：`date / steps / resting_hr / sleep_score / sleep_minutes`；输出严格 JSON 对象，其余键忽略。
- **提示词约束**（`HEALTH_RECOGNIZE_SYSTEM(today)`）：只提取图片明确显示的内容；看不清、被截断、只能猜测的一律 `null`，不编造、不用常识补全；睡眠记录取醒来日；静息心率只取「静息心率」不要用运动/最大/最低/当前心率；睡眠时长只取总睡眠时长，不用卧床/在床时间；带单位数值换算整数（`8,532 步 → 8532`、`7小时30分 → 450`）；多天数据只取最主要/日期最晚一天，无法判断归属则 `date = null`；「今天」/只有月日时结合 `today`（Asia/Shanghai）推断。
- **调用方式**：复用现有模型层——`isLlmConfigured()` 判配置；`meteredCompletion(ownerId, 'form-image', messages, { temperature: 0.1, maxTokens: 800, jsonMode: true, timeoutMs: 75000 })`（`server/src/lib/llm.ts` + `quota.ts`），消息为 OpenAI 兼容 `image_url` data URL；配额记账沿用现有识图 feature `form-image`。仅依赖现有稳定导出（`isLlmConfigured / extractJsonObject / ChatMessage / LlmResult / meteredCompletion`）。
- **结果归一化**（`normalizeRecognizedHealth` / `parseRecognizedHealthContent`）：永不 throw；逐字段校验类型与范围（越界/非法→null 并给 warning）；兼容少量别名键（`sleep_duration_min / resting_heart_rate / metric_date` 等）；也接受模型偶尔包裹在说明文字或代码块里的 JSON（`extractJsonObject`）。
- **降级路径**：
  - 未配置大模型 → 503 `llm_not_configured`（前端 SnackBar 提示「可手动补录或导入 CSV」，不弹确认框）；
  - 模型返回非 JSON / 解析失败 → 仍 200，`fields` 全 null + `warnings`（「未能从图片中识别出健康数据，请手动补录或导入 CSV」），不当作服务端崩溃；
  - 上游/网络真故障 → 502 `recognize_failed`；
  - 配额/限流 → 429 原样抛给前端；
  - 图片非法 → 400（解码失败）/ 413（> 2MB）。
- **不落盘、不落库**：图片仅以 data URL 传给模型；识图结果只返回客户端，**用户确认后才** `POST /api/health/records`，`source = screenshot_ai`（优先级 30：低于 CSV 40，高于自动 20 / 手动 10）。

## 7. `lib/ai-data.ts` 健康域摘要（只读，最小 hunk）

- `buildHealth(ctx)` 在原有近 7 天睡眠/屏幕/用药摘要基础上追加手环/健康汇总：`wristVals` 只取 `metricsRows` 中 `steps / resting_hr / sleep_score` **非 NULL** 的值求均值（缺失不补零、无任何值时保持原文案不变）；文案示例 `；近 7 天手环/健康 步数均值 5820 步、静息心率均值 61 次/分、睡眠评分均值 83 分`。
- `SELECT *` 取行，旧库/最小测试库缺新列时 `metricsOk` 走原有 catch 逻辑，不影响原有健康域行为。

## 8. Flutter：`HealthPage`（独立页面，未接路由）

- **构造**：`const HealthPage({super.key, this.state, this.service, this.imagePicker, this.now})`——`service` 缺省由 `AppState`/环境构建；`imagePicker` 默认 `ImagePicker().pickImage(source: ImageSource.gallery)`（**`image_picker` 为 pubspec 已有依赖，未新增**）；`now` 可注入用于测试日期。Lead 后续在 `main.dart`/`profile_page.dart` 等处挂载即可。
- **三张卡**（`HealthMetricCard`，key 前缀 `health-card-*`）：
  1. 步数卡 `health-card-steps`：主值 `formatStepsValue`（千分位 `8,532`），缺失显示「暂无数据」；副行显示近 7 天均值或缺失说明。
  2. 静息心率卡 `health-card-heart`：主值 `formatHeartRateValue`（`58` + 单位 `次/分` / 缺失「暂无数据」）。
  3. 睡眠卡 `health-card-sleep`：主值 `formatSleepScoreValue`（评分 `86` / 缺失「暂无数据」），次行 `formatSleepMinutes`（`7 小时 25 分`；评分为 null 但时长有值时仍展示时长，两者皆空显示「暂无数据」）。
  - 真实 `0` 显示为 `0`；`null` 显示「暂无数据」/「—」，**不出现 0**。
- **来源与更新时间**：卡片下方展示最新记录（`latest ?? daily 中日期最大的一行`）的来源标签（`source_label`）、设备名（`source_device`，有则显示）与更新时间 `formatHealthDateTime(updated_at)`（ISO → 本地 `YYYY-MM-DD HH:mm`）；无任何记录显示「来源：暂无」「更新时间：暂无」。
- **7 天趋势**（`HealthTrendChart` + `HealthTrendPainter extends CustomPainter`，不引新包）：
  - 4 个可切换指标（`HealthTrendMetric`：`steps / restingHr / sleepScore / sleepMinutes`），ChoiceChip 标签；默认步数。
  - 日期轴 `buildHealthTrendSlots(today: ..., days: 7, daily: ...)` 连续 7 天升序（含今天），缺失日 `day == null`、`value == null` → 柱位画「—」并显示标签 `—`，**不补 0**；真实 0 画最小柱高并显示 `0`。
  - `HealthTrendPainter` 暴露 `values`（`List<int?>`，长度 7）、`metric`、颜色，`shouldRepaint` 比较数据与配色；数值标签 key `health-trend-value-YYYY-MM-DD`。
- **数据加载**：`initState` 并行 `fetchDaily(days: 7)` + `fetchLatest()`；失败显示错误横幅（含服务端 `message`）与「重试」按钮；已有数据时刷新不清空。
- **三个入口**：
  - **手动补录**（「补录」按钮）：对话框填写日期（默认今天，`normalizeHealthDateInput` 容错）、步数、静息心率、睡眠评分、睡眠时长（分钟）；空值不上送（`saveRecord` 只发送非 null 字段，服务端保持 NULL 不按 0 存）；全空或非法输入被拦截；保存成功 SnackBar（`HealthSaveResult.message`：新增/更新/合并/未变化）并刷新；服务端拒绝（如优先级不足 / 越权 / 校验失败）在弹窗内显示原因，不关闭、不刷新。
  - **导入 CSV**（「导入 CSV」按钮）：`_ImportDialog` 粘贴文本 + 可选设备标签 → `importCsv` → `_ImportResultDialog` 显示统计（新增 / 更新 / 合并 / 跳过 / 涉及日期）与逐行跳过原因（`第 N 行（日期）：原因`）→「知道了」后刷新；失败在弹窗内显示服务端原因，可取消。
  - **截图识图**（「识图」按钮）：选图（取消则不识图、不弹窗、不报错；选择异常 SnackBar 提示）→ `recognizeImage(bytes, mime)` → 不直接保存，弹出**预填确认**的手动表单（仅预填非 null 字段，null 留空不预填 0；显示 `warnings`）→ 用户点保存才以 `source: 'screenshot_ai'` 调 `saveRecord` 并刷新；503 `llm_not_configured` 时 SnackBar 提示并可点「手动补录」打开空白手动表单，不弹确认框。

### 8.1 `HealthService` 与 helper（`app/lib/services/health_service.dart`）

- 模型：`HealthDay.fromJson`（`sleep_minutes` 缺失时回退 `sleep_minutes`/别名，`source_label` 缺失回退 `source`；null 保持 null）、`HealthDailyResult`、`HealthImportSummary`、`HealthSkippedRow`、`HealthRecognizeFields` / `HealthRecognizeResult`、`HealthSaveResult`（`message` 按 outcome.action 映射：inserted/updated/merged/skipped）。
- 服务（基于 `LifeOsApiClient` 的 baseUrl 与 `authHeaders`，可注入 `http.Client` 便于 mock，默认 30s 超时，导入 60s、识图 90s）：
  - `fetchDaily({int days = 7, String? from, String? to})` → `GET /api/health/daily`
  - `fetchLatest({String? onOrBefore})` → `GET /api/health/latest`
  - `saveRecord({required String date, int? steps, int? restingHr, int? sleepScore, int? sleepMinutes, String source = 'manual', String? sourceDevice})` → `POST /api/health/records`（非 null 指标才上送）
  - `importCsv(String csv, {String? filename, String? device})` → `POST /api/health/import`
  - `recognizeImage(List<int> bytes, {String mime = 'image/jpeg'})` → `POST /api/health/recognize`（自动拼 `data:<mime>;base64,<b64>`）
  - 错误统一 `HealthServiceException(statusCode, code, message)`：HTTP 非 2xx 取服务端 `{ error, message }`；超时 `timeout`；网络异常 `network_error`；非 JSON 200 `bad_response`；未配 baseUrl `not_configured`。
- 格式化 helper（顶层函数，单测覆盖）：`formatYmd`、`formatStepsValue(int?)`（千分位，null→「暂无数据」，真实 0→`0`）、`formatHeartRateValue(int?)`、`formatSleepScoreValue(int?)`、`formatSleepMinutes(int?)`（`7 小时 25 分` / `7 小时` / `25 分钟`）、`formatHealthDateTime(String?, {bool toLocal = true})`（ISO→本地 `YYYY-MM-DD HH:mm`，空/非法→「暂无」）、`normalizeHealthDateInput(String?)`（容错 `YYYY/M/D`、`YYYY.M.D`、`YYYY年M月D日`、一位月日 → `YYYY-MM-DD`，非法→null）、`buildHealthTrendSlots({required String today, int days = 7, required Iterable<HealthDay> daily})`、`HealthTrendMetric.valueOf(HealthDay?, HealthTrendMetric)`（缺失日/缺失指标→null，真实 0 保留）。

## 9. 测试与实测结果

### 9.1 服务端离线验收 `server/scripts/check-health.mts`

- 运行：`cd server && npx tsx scripts/check-health.mts`（脚本自建临时 SQLite 库，结束后清理；不触碰真实数据、不读 `.env`）。
- 覆盖（36 项断言组，**实测 36/36 通过**）：
  1. 纯函数：BOM/中文/多种日期格式/Excel 序列号/月日推断、数值清洗、睡眠时长换算、范围校验；
  2. CSV：BOM、说明行、中文表头、引号内逗号、多种日期格式、小时单位列、跳过原因（invalid_value / empty / invalid_date）、缺列/空文件报错、制表符/分号分隔；
  3. 跨午夜睡眠归属醒来日；缺失日不补零（查询与 DB 均无该日行）；真实 0 保留为 0；
  4. 来源优先级冲突：厂商 SDK > CSV > 截图识图 > 人工；低优先级只补空不覆盖；同优先级按记录时间取新；相同数据 skipped/unchanged；跨来源覆盖清空旧设备名；软删复活；
  5. 旧库迁移：旧 `daily_metrics`（`source` CHECK 仅 auto/manual、无新列）迁移幂等、旧数据保留、优先级回填、索引/change_seq 保留；
  6. HTTP：鉴权 401、查询范围/参数错误 400、手动补录、CSV 导入统计与跳过原因、latest、非法指标 400；
  7. 成员隔离：成员 B 看不到 A 的健康数据，显式 `owner_id/member_id` 越权 403，写入不串成员；
  8. 识图：mock LLM 传输（stub `globalThis.fetch`）验证只提取 5 字段、非 JSON/异常值→null、未配置→503、非 JSON 输出降级 200 全 null、识图不写库（DB 行数与既有日期数据不变）；
  9. AI 摘要（`buildLifeContext`）：健康域只读汇总非空值均值，全 null 时文案不变。
- 类型检查：`npx tsc --noEmit -p server/tsconfig.json` → 通过（零错误，实测后多次复跑）。

### 9.2 Flutter 测试 `app/test/health_test.dart`

- 运行：`cd app && flutter test test/health_test.dart` → **32 个用例全部通过**。
- 覆盖：helper（展示格式、7 天趋势轴、`valueOf`、日期输入归一化）、模型 JSON 解析、`HealthService` HTTP 合约（MockClient：daily/latest/saveRecord 只上送非 null/import/recognize data URL 与 mime 规范化/错误映射 503·400·非 JSON 500·空 baseUrl）、`HealthTrendChart` 组件（真实 0 vs 缺失、`shouldRepaint`）、`HealthPage`（有数据三卡与来源/更新时间/7 天趋势「—」、切换静息心率/睡眠评分/睡眠时长、完全缺失三卡「暂无数据」且无 0、只有步数且真实为 0 时心率/睡眠仍「暂无数据」、加载失败重试）、手动补录（空提交/非法日期拦截、只填步数其余为 null、保存后刷新、服务端拒绝时弹窗内显示原因）、CSV 导入（结果弹窗统计+跳过原因+刷新；失败取消）、截图识图（只提取不落库→预填确认 null 留空→保存 `source: screenshot_ai`；503 提示并可转手动补录；取消选择；picker 异常）。
- 静态检查：`flutter analyze lib/pages/health_page.dart lib/services/health_service.dart lib/widgets/health test/health_test.dart` → 仅 4 条 info 级 `deprecated_member_use`（`package:flutter/material.dart` 弃用提示；仓库现有代码普遍使用该 import，`main.dart` 与既有测试同；未引入新问题，无 error/warning）。

## 10. 未完成项 / 已知限制

- **不接华为 Health Kit / Health Connect SDK**（方案明确不做）：`huawei_health` / `health_connect` 仅保留来源枚举与优先级；当前实际接入途径为华为运动健康导出的 CSV、截图识图与手动补录。
- **`HealthPage` 未接路由 / 未挂入口**：按要求保持独立可构造，由 lead 后续在 `main.dart` / `profile_page.dart` 等挂载（本次未改这些文件、未改 `trends_page.dart`）。
- 截图识图依赖服务端已配置视觉大模型；未配置或上游故障时降级为手动补录/粘贴 CSV（页面已处理）。
- CSV 仅支持文本粘贴入口（未做文件选择器；导入结果可预览统计与跳过原因，不做"先预览再确认"的两段式）。
- 历史旧行仅有 `sleep_duration_min` 时，健康视图以 `sleep_minutes` 别名展示；不会回写旧列。

## 11. 修改文件清单

**新建**
- `server/src/lib/health.ts`（领域逻辑：日期/数值/睡眠换算、CSV 解析与导入、upsert、识图提示词与归一化）
- `server/src/routes/health.ts`（`/api/health/*` 路由）
- `server/scripts/check-health.mts`（离线验收脚本）
- `app/lib/services/health_service.dart`（模型、helper、`HealthService`、`HealthImagePicker`）
- `app/lib/pages/health_page.dart`（`HealthPage`、补录/导入/导入结果/识图确认对话框）
- `app/lib/widgets/health/health_metric_card.dart`、`app/lib/widgets/health/health_trend_chart.dart`
- `app/test/health_test.dart`
- `docs/v16/health.md`（本文档）

**最小改动（仅健康字段/迁移/路由注册）**
- `server/src/db/schema.sql`：`daily_metrics` 定义补列与 `source` CHECK 六值
- `server/src/db/index.ts`：新增 `migrateDailyMetrics` 幂等迁移并接入 `initDb()`
- `server/src/lib/resources.ts`：`metrics` 资源 `fields` 增加 `steps / resting_hr / sleep_score / sleep_minutes / source_device / recorded_at`，`source` 枚举补 `huawei_health / health_connect / csv_import`
- `server/src/app.ts`：`registerHealthRoutes(app)` 注册
- `server/src/lib/ai-data.ts`：`buildHealth` 只读追加手环/健康近 7 天非空均值摘要（最小 hunk）
