# LifeOS v1.6 · D 日/周/月报告体系 + 0.6 趋势页三图

> 范围：`server/src/lib/reports.ts`（新，核心）、`server/src/lib/weekly-report.ts`（兼容层）、`server/src/routes/reports.ts`（新路由）、`report_snapshots` 快照表、Flutter `report_service.dart` / `report_detail_page.dart` / `widgets/trends/**` / `trends_page.dart` / `weekly_report_detail_page.dart`。
> 不改动：`ai_chat_page.dart`、`profile_page.dart`、`main.dart`、`pubspec.yaml`、支付/健康/价格文件；未安装任何依赖。

## 1. 能力总览

- **三种固定结构报告**：`daily`（日 ≤120 字）、`weekly`（周 ≤400 字）、`monthly`（月 ≤600 字）。
- **数字全部来自 SQL 聚合的事实表（facts）**，LLM 只负责「解读与建议」，不接触数字生成，也不允许改写任何数字。
- **快照落库 + 版本审计**：`owner_id + period_type + period_key` 唯一一条 `is_current=1`；重复生成默认返回历史快照，`force=true` 才重算并生成新版本（旧版本保留，可查任意版本）。
- **降级可识别**：模型不可用/失败/输出异常/数字失真时回退到模板化报告，`status=degraded`、`degraded=true` 并带 `degraded_reason` / `degraded_message`，绝不伪造 AI 结论或数字。
- **趋势页数据**：`GET /api/reports/trends` 一次返回支出趋势（按日/周/月）、分类占比、结余/预算进度三张图的数据。
- **Flutter**：`pubspec.yaml` 中没有 `fl_chart`，三张图用 `CustomPaint` 自绘（`app/lib/widgets/trends/trend_charts.dart`），未安装依赖。报告中心/详情页为独立页面，由 `trends_page.dart` 右上角入口进入。

## 2. 数据模型

`schema.sql` 新增（`db/index.ts` 有对应幂等 `CREATE TABLE/INDEX IF NOT EXISTS` 迁移，旧库启动时自动补表）：

表 `report_snapshots`：

| 列 | 说明 |
| --- | --- |
| `id` | 快照 ID（TEXT PK） |
| `owner_id` | 成员 ID，`REFERENCES members(id)`；所有读写都带 `owner_id = req.member.id` |
| `period_type` | `daily` / `weekly` / `monthly`（CHECK） |
| `period_key` | `YYYY-MM-DD`（日）/ 该周周一 `YYYY-MM-DD`（周）/ `YYYY-MM`（月） |
| `period_start` / `period_end` | 周期起止日期（Asia/Shanghai 自然日） |
| `timezone` | 默认 `Asia/Shanghai` |
| `version` / `is_current` | 版本号（从 1 递增）与当前标记；唯一索引只约束 `is_current=1` |
| `status` / `degraded` / `degraded_reason` / `degraded_message` | `ok` / `degraded` 及原因 |
| `llm_used` / `llm_model` | 本次是否真正采用了模型解读、模型名 |
| `report_json` | 结构化报告（固定六章节 `sections`、封面信息、状态、字数等） |
| `facts_json` | 生成时的事实表快照（审计可复现） |
| `summary_markdown` | 纯文本摘要（兼容旧字段/旧页面） |
| `word_count` / `word_limit` / `truncated` | 字数、上限、是否发生句界截断 |
| `generated_by` / `created_at` | 触发来源（`manual` / `legacy_import` 等）与时间 |

索引：

- `ux_report_snapshots_current (owner_id, period_type, period_key) WHERE is_current = 1` —— 同一人同一周期只有一条当前快照；历史版本 `is_current=0` 不冲突。
- `ix_report_snapshots_history (owner_id, period_type, period_key, version DESC)`。
- `ix_report_snapshots_owner_created (owner_id, created_at DESC)`。

**审计 = 版本链**：每次 `force` 重算都会把旧行 `is_current` 置 0、插入 `version+1` 的新行，通过 `GET /api/reports/history?all_versions=1` 或 `GET /api/reports/snapshot/:type/:period?version=N` 可回看任意历史版本。

## 3. 固定报告结构

章节顺序与标题固定（`REPORT_SECTION_KEYS` / `REPORT_SECTION_TITLES`），服务端与 Flutter 双端都按此顺序重排，不依赖模型输出顺序：

1. `overview` 概览
2. `key_numbers` 关键数字
3. `trends` 趋势/变化
4. `risks` 风险/提醒
5. `suggestions` 可执行建议
6. `limitations` 数据局限

`report_json` 主要字段：

- `type`、`period_key`、`title`、`period_start`、`period_end`、`timezone`、`generated_at`、`version`、`status`、`degraded`、`degraded_reason`、`degraded_message`、`llm_used`、`llm_model`、`word_count`、`word_limit`、`truncated`。
- `sections[]`：`{ key, title, text, bullets? }`（固定顺序）。
- `key_numbers[]` / `figures[]`：`{ label, value, unit?, hint?, tone? }`，**全部由 facts 直接格式化**（金额、百分比、件数、小时等）。Flutter 详情页的「关键数字」区只读取这些结构化字段，不解析 LLM 文本中的数字。
- `facts`：与 `facts_json` 相同的完整事实表。

## 4. 事实表（facts）口径

`buildReportFacts(ownerId, type, anchor, …)` 内所有查询都带 `owner_id = ?`，只读当前成员、无跨成员泄漏。按现有已上线表结构取数，缺表/缺列/无数据时字段为 `null` 或空数组并在「数据局限」中说明，**不编造**：

- **财务**：`finance.expense` / `income` / `net` / `expense_count` / `income_count`；支出与收入分类构成 `categories[]`（`category`、`amount`、`count`、`share_pct`）；`previous` 上期同口径收支与 `change`（`expense_delta`、`expense_ratio_pct`、…）。
- **大额 / 重复 / 异常**：`anomalies.large_transactions[]`（周期内大额支出，带阈值判断）、`duplicate_groups[]`（同日/同类/同额重复组，`duplicate_transactions`、`duplicate_amount`）、`anomalies` 其他提示（零/负额、缺分类等按已有数据能判定的异常）。
- **预算**：`budget`（总额、已用、剩余、使用率 `used_pct`、分类预算 `items[]`、`near_limit`（≥80%）、`over`）。
- **目标进度**：`goals[]`（名称、进度百分比、截止日期、`due_soon`（7 天内到期）等）。
- **睡眠 / 运动**：`health`（睡眠时长/天数、运动次数/时长等已有数据，缺失为 `null`）。
- **数据可用性**：`availability` / `limitations` 输入 —— 每个模块是否取到数据，驱动「数据局限」章节。

> 口径要点：金额统一以「分」为整数聚合后再转元（避免浮点误差）；分类占比 `share_pct` 由同一周期总额计算；上期对比使用相同类型的上一个周期（日=前一天、周=上一自然周、月=上一自然月）；「大额」阈值与分类统计来自同一 SQL 事实表。

## 5. 字数上限、数字守卫与截断

- 上限：`REPORT_WORD_LIMITS = { daily: 120, weekly: 400, monthly: 600 }`；`countReportChars()` 统计**非空白字符**（中文按字计）。四个解读小节（概览/趋势/风险/建议）各有配额，配额之和等于总量上限。
- **数字不得改写**：
  1. 每节的可信部分由程序先用事实表拼出确定性句子（含关键数字），模型只被允许在系统句子之后追加解读。
  2. 模型返回后，`extractNumbersFromText()` 抽取其中的数字（金额、百分比、数量、时长等），逐个与 facts 中允许的数字集合比对；**含不一致数字的整句被剔除**，不会进入报告。
  3. 若模型全部句子因数字失真被剔除 → 整体回退模板报告，`degraded_reason = llm_numbers_rejected`，`llm_used=false`。
  4. 无论模型输出如何，`key_numbers` / `figures` 永远来自 facts 结构化字段，模型文本无法覆盖。
- **超限截断**：`truncateAtSentence()` 优先按句子边界（`。！？；…` 及换行）截断，仍超限时按分句（`，、`）截断，最后才硬截并补 `…`；关键数字由程序句子在前，因此截断只发生在模型追加文本上、不会丢关键数字。命中上限时 `truncated=true`，`word_count<=word_limit` 恒成立。

## 6. 降级策略

模型相关失败不会让报告生成失败，统一走模板（事实表确定性生成）并落库标记：

| `degraded_reason` | 触发条件 |
| --- | --- |
| `llm_not_configured` | 未配置/未启用大模型 |
| `llm_skipped` | 请求显式 `skip_llm=true` |
| `llm_error` | 模型调用抛错/超时/非 2xx |
| `llm_invalid_output` | 返回不是可解析的 JSON/结构 |
| `llm_empty_output` | 未返回有效解读 |
| `llm_numbers_rejected` | 解读中的数字与事实表不一致（整句剔除后无可信句） |
| `llm_output_too_long` | 模型解读全部超出字数上限 |
| `llm_unavailable` | 其他不可用情况 |
| `legacy_import` | 旧版周报/月报原文导入的快照，无结构化模型解读 |

- 降级时 `status='degraded'`、`degraded=1`、`llm_used=0`；`degraded_message` 为对应中文说明（「本次 AI 解读不可用，已回退为模板化报告；所有数字仍来自程序统计，未编造。」类）。
- 部分句子可信、部分失真时：保留可信句（若仍有实质解读），`llm_used=1`；`degraded_reason` 不置位。
- **降级报告同样会被快照缓存**：之后不带 `force` 再请求会返回该降级历史版本；要重新尝试模型需 `force=true`。

## 7. 时区与周期边界

- 默认时区 `Asia/Shanghai`（可按成员 profile 时区覆盖，非法时区回退 `Asia/Shanghai`）。所有「今天/本周/本月」以及周期起止都以该时区的自然日计算，不依赖服务器本地时区或 UTC 日期。
- `resolveReportPeriod(type, { date | period })` 统一解析并归一：
  - `daily`：`YYYY-MM-DD`；`date` 或 `period` 均可。
  - `weekly`：**周一为一周起点**，任意周内日期（含 `YYYY-MM-DD`）归一为「该周周一的日期」作为 `period_key`；`period_start`=周一，`period_end`=周日。
  - `monthly`：`YYYY-MM`；传 `date`/`YYYY-MM-DD` 时取所在月。
  - 缺省锚点为成员时区的今天/本周/本月；非法格式或周/月类型传错格式抛 `400 invalid_period`。
- 周跨年、闰年、月末边界由纯日期算法处理（不依赖 `Date` 本地时区偏移）。

## 8. HTTP API（全部需登录，只操作 `req.member.id` 的数据）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| `POST` | `/api/reports/generate` | 新体系生成：body `{ type: 'daily'\|'weekly'\|'monthly', date?: 'YYYY-MM-DD', period?: 'YYYY-MM-DD'\|'YYYY-MM', force?: boolean, skip_llm?: boolean }`。`date`/`period` 只能传一个（同传 400）。默认（`force` 非 `true`）命中已有当前快照直接返回历史，不调用模型；`force:true` 重算 → `version+1` 并保留旧版本。返回结构化快照。**不传 `type` 时保持旧版周报语义**（见 §9）。 |
| `GET` | `/api/reports/snapshot/:type/:period` | 取指定周期当前快照；`?version=N` 取历史版本。周报 `:period` 可传任意周内日期，自动归一到周一。不存在 → `404 report_not_found`；`type` 非法 → `400 invalid_type`；`version` 非正整数 → 400。 |
| `GET` | `/api/reports/history` | 当前成员历史快照列表。查询：`type?`（daily/weekly/monthly）、`period?`、`limit`（1..100，默认 20）、`offset`（默认 0）、`all_versions=1`（或 `include_history=1`）包含历史版本；默认每期仅当前版本。返回 `{ items, total, limit, offset, all_versions }`，按 `created_at/version` 倒序；每项含 `id/type/period_key/title/status/degraded/degraded_reason/truncated/version/is_current/created_at/word_count/word_limit/summary_markdown` 等。 |
| `GET` | `/api/reports/trends` | 0.6 趋势页三图数据。查询：`granularity=day\|week\|month`（默认 `day`）、`anchor=YYYY-MM-DD`（默认今天）。非法参数 400；未登录 401。 |
| `POST` | `/api/reports/monthly` | **旧版月报接口**（见 §9）。 |

### 趋势接口返回结构（`ReportTrends`）

- `granularity`（`day`/`week`/`month`）、`anchor`、`period_start`/`period_end`、`timezone`、`currency`。
- `expense_trend`：`{ buckets: [{ key, label, start, end, expense, income, net }] }` —— 日粒度 14 桶、周粒度 8 桶、月粒度 6 桶（均以 anchor 所在桶为最后一桶）；窗口内无流水桶为 0，不省略。
- `category_breakdown`：`{ total, categories: [{ category, amount, share_pct }] }` —— 基于趋势窗口内支出，按金额降序；`categories=[]` 表示无数据。
- `budget`：`{ month, total, used, remaining, used_pct, items: [{ category, budget, used, remaining, used_pct }], ... } | null` —— 锚点所在月预算进度；未设预算为 `null`。
- `summary`：`{ expense, income, net, has_data }` —— 窗口合计；`has_data=false` 时前端展示空态，不画假曲线。
- 空数据成员：`expense_trend.buckets` 仍返回（数值全 0）、`category_breakdown.categories=[]`、`budget=null`、`has_data=false`。

## 9. 旧接口与旧函数兼容

- `generateWeeklyReportForMember(memberId, opts)`（`server/src/lib/weekly-report.ts`）：保留原有入参、返回值字段（`id` / `from_store` / `force` / `summary_markdown` / `week_start_date` 等）与行为语义（默认命中历史、`force` 重算）；内部改走新报告体系并额外返回结构化 `snapshot`；旧快照可导入为 `report_snapshots` 的 `legacy_import` 版本。
- `generateMonthlyInsightForMember(memberId, opts)`：保留旧返回字段（`month` / `summary_markdown` / `llm_used` 等）；每次调用按旧语义重算并写入新版本快照（历史保留）。
- `POST /api/reports/generate` 不带 `type`：沿用旧版「周报」语义，返回旧字段并同步落结构化快照；`/api/reports/monthly` 旧字段不变。
- `GET /api/reports` 旧资源列表仍按成员返回 `weekly_reports`，与 `/api/reports/history` 互不遮蔽（路由注册顺序/前缀已处理；见 `check-reports.mts` 回归项）。
- 旧日报/周报详情页：`weekly_report_detail_page.dart` 保留，兼容读取旧 `/api/reports` 数据并可通过「打开 v1.6 报告详情」跳转新详情页。

## 10. Flutter 实现

| 文件 | 职责 |
| --- | --- |
| `app/lib/services/report_service.dart`（新） | 模型：`ReportSection`、`ReportSnapshot`（`orderedSections()` 固定六章节重排；`isDegraded` 仅认 `status=='degraded'`/`degraded==true`，旧快照回退 `summary_markdown`）、`ReportFigure`、`ReportHistoryItem`、`ReportHistoryPage`、`TrendPointModel` / `TrendCategory` / `TrendBudgetItem` / `TrendBudget` / `ReportTrendsModel`。服务：`ReportService(baseUrl, apiKey, {http.Client? client})`，`getHistory({type, allVersions, limit, offset})`、`getSnapshot(type, periodKey, {version})`、`generate({type, date, period, force, skipLlm})`、`getTrends({granularity, anchor})`；错误统一映射 `ReportApiException`（含状态码/后端 message；不把 API Key 写进日志或 URL）。 |
| `app/lib/widgets/trends/trend_charts.dart`（新） | 纯 `CustomPaint` 自绘三图：支出趋势（按日 14 桶 / 按周 8 桶 / 按月 6 桶，已实现按 `granularity` 的刻度与标签）、分类占比（环形/条形图例+百分比）、结余与预算进度（收入-支出结余条 + 总预算使用进度 + 分类预算条）。颜色走 `Theme.of(context).colorScheme`，无假数据。 |
| `app/lib/widgets/trends/trends_report_section.dart`（新） | 嵌入 `trends_page` 的「支出趋势三图」区块：日/周/月切换（`Key('trend-granularity-switch')`）、加载态、错误+重试、空态文案、未连接服务器/API Key 时的未连接提示（不发请求）。 |
| `app/lib/pages/trends_page.dart`（改） | 顶部保留原预算/趋势内容；新增可注入 `ReportService? reportService`；右上角新增「报告中心」入口（`Key('trends-report-center-entry')`），未注入时用当前服务器连接与 Key 构造 `ReportService`；在页面列表末尾渲染 `TrendsReportSection`。 |
| `app/lib/pages/report_detail_page.dart`（新） | 固定六章节详情页：可传 `snapshot` 或 `(type, periodKey)` 自行拉取；头部标题/周期/版本/状态标签（正常 / `降级 · 模板报告` / `已截断`）；「关键数字」区只渲染 `figures`（facts），不解析模型文本；降级标识与原因说明、截断提示；「生成新版本」按钮走 `force:true`（生成中加载态，成功后切到新版本，失败保留旧内容并提示）。 |
| `app/lib/pages/weekly_report_detail_page.dart`（改） | 旧周报详情保留；新增入口跳转 `ReportDetailPage(type:'weekly', periodKey:周一起始日)`。 |
| `app/test/reports_v16_test.dart`（新） | 26 例：模型层（数字只来自 facts、章节重排、降级识别、历史展示、服务请求路径/鉴权/force/错误映射）、趋势页（三图+切换、加载、错误重试、空态、未连接、报告中心入口）、报告中心（历史列表/降级截断标识/日周月与历史版本筛选、加载失败重试、生成 force=false、生成失败、点历史进详情、未连接空态）、报告详情（六章节顺序、后端乱序仍固定、LLM 改写数字不进入数字区、降级、截断、force 重算与失败保留、按 type+periodKey 拉取、错误重试与无 service 占位）。 |

**入口接线**：`trends_page.dart` 右上角「报告中心」图标按钮 → `ReportCenterPage`（定义于 `widgets/trends/trends_report_section.dart`）；`main.dart` 未改动。报告中心生成日/周/月报告调用 `POST /api/reports/generate`；点历史条目用 `type + periodKey` 调 `GET /api/reports/snapshot/:type/:period`。

## 11. 测试与验证结果（2026-12-20 实测）

| 项目 | 命令 | 结果 |
| --- | --- | --- |
| 服务端类型检查 | `npx tsc --noEmit -p server/tsconfig.json` | exit 0，无错误 |
| 服务端报告校验（临时 SQLite 库 + mock LLM，不发真实请求） | `npx tsx server/scripts/check-reports.mts` | **通过 45 项，失败 0 项** |
| Flutter 报告测试 | `flutter test --no-pub test/reports_v16_test.dart` | **+26 All tests passed** |
| Flutter 三文件联合回归 | `flutter test --no-pub test/reports_v16_test.dart test/ai_assistant_test.dart test/widget_test.dart` | **+42 All tests passed** |
| 相关既有测试 | `decor_actions_test` / `briefing_request_test` / `widget_test` / `ai_assistant_test` | 16 / 2 / 1 / 15 全过 |
| Flutter 静态检查（本任务 6 个文件） | `flutter analyze lib/services/report_service.dart lib/widgets/trends lib/pages/report_detail_page.dart lib/pages/trends_page.dart lib/pages/weekly_report_detail_page.dart test/reports_v16_test.dart` | 0 error / 0 warning；7 条 info（6 条仓库级 `material.dart deprecated_member_use`，1 条 `prefer_initializing_formals`） |

`server/scripts/check-reports.mts` 覆盖（临时库、mock LLM）：

1. SQL 口径：收支、结余、预算（总/分类/已用/近限）、分类构成与占比、上期对比、大额、重复/异常、目标、睡眠/运动；缺失数据为 null/空且不编造。
2. 报告结构：六章节固定顺序；日/周/月三种。
3. 字数上限：日 ≤120、周 ≤400、月 ≤600；超限按句界截断、`truncated=true`、关键数字仍保留。
4. 数字不被 LLM 改写：mock 返回错误金额/百分比 → 失真句被剔除；全部失真 → 整体回退模板且 `llm_numbers_rejected`；模型异常/非 JSON/空输出/抛错 → 模板降级并给出对应原因。
5. 快照：默认返回历史不再调模型、id/版本不变；`force` 重算 `version+1` 且旧版本保留可审计；数据库唯一约束拒绝同一 owner+type+key 两条 `is_current=1`。
6. HTTP：生成/历史/快照/趋势/旧版兼容/鉴权隔离/参数校验；成员 m2 看不到 m1 快照（404），m3 空数据全 0/null。
7. 时区边界：Asia/Shanghai 下日/周（周一起始、跨年）/月（月末、闰年）边界与「今天」归属。
8. 趋势：日 14 桶/周 8 桶/月 6 桶边界与桶内金额、分类占比合计=总支出、预算进度（锚点月）、空态与成员隔离。

## 12. 已知限制 / 未完成项

- **未接主入口**：`main.dart` 按分工未改，报告中心入口目前挂在趋势页右上角；主 Tab/首页入口由 lead 后续接线。
- **`fl_chart` 未引入**：三图使用自绘 `CustomPaint`（线性/柱状/环形进度），交互为页签切换，无手势缩放/点选 tooltip；如后续 pubspec 加入 `fl_chart` 可平滑替换 `trend_charts.dart` 内部实现。
- **Flutter analyze info**：`material.dart` 弃用提示为仓库现有全局现象（SDK 3.47 pre 提示改用 `material_ui`），未在本任务范围统一替换；另 `report_service.dart` 有 1 条 `prefer_initializing_formals` info。
- **模型解读**只覆盖概览/趋势/风险/建议四节；关键数字/数据局限始终由程序确定性生成。
- **健康/睡眠/运动/目标**等模块按仓库现有表结构只读取已有数据；表/列为空时这些章节写「暂无数据」并在数据局限中说明，未新增健康或目标数据表。
- 全量 `flutter test` 联合运行时，`price_tracking_test` / `home_compact_test` 的失败属于价格/首页并行任务范围，不在本报告体系文件；本任务文件单独与相关文件联合运行均全绿。
