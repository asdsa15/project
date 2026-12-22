# 纪念日正/倒数 + 周年规则（v16 · 批次 0.7 / 总方案 §3.6）

> 范围：`anniversary`（纪念日正数）、`countdown`（倒数日）、`birthday`（生日正数），重复规则 `none / yearly / monthly / weekly`，服务端纯函数计算 + App 等价纯函数 + 应用内提醒。**不接系统推送 / 本地通知插件 / 桌面小组件 / 图片分享 SDK**（如实限制，见末尾）。

## 1. 交付文件

| 层 | 文件（绝对路径） | 说明 |
|---|---|---|
| Server 纯函数 | `D:\AI AL\lifeos\server\src\lib\anniversaries.ts` | 日历运算、`computeAnniversary`、`buildReminders`、`buildShareCard`、`sortUpcoming`、`withinUpcomingWindow`、输入校验、`ensureAnniversaryTables`（幂等 `CREATE TABLE IF NOT EXISTS`，不改 `schema.sql` / `db/index.ts`） |
| Server 路由 | `D:\AI AL\lifeos\server\src\routes\anniversaries.ts` | `registerAnniversaryRoutes(app)`；挂在 `D:\AI AL\lifeos\server\src\app.ts`（import 第 29 行、注册第 496 行） |
| Server 自检 | `D:\AI AL\lifeos\server\scripts\check-anniversaries.mts` | 临时 SQLite DB 起真实 Express 服务（监听 127.0.0.1 随机端口），49 项检查，不碰真实数据库 |
| App 纯函数 | `D:\AI AL\lifeos\app\lib\utils\anniversary.dart` | 与服务端等价的日历运算 / `computeAnniversary` / `sortUpcoming` / `withinUpcomingWindow` / `buildReminders` / `buildLocalShareCardText` / `shareBigNumber` / `nextOccurrenceSummary` / `validateAnniversaryDraft`（Widget 与测试不依赖后端） |
| App 服务 | `D:\AI AL\lifeos\app\lib\services\anniversary_service.dart` | `AnniversaryApi` 抽象 + `AnniversaryService`（`http` + SharedPreferences 的 `server_url` / `api_key`，`X-API-Key` 鉴权，无新依赖） |
| App 页面 | `D:\AI AL\lifeos\app\lib\pages\anniversary_page.dart` | 列表/分组卡片、提醒区、空态/错误重试、新增/编辑表单、底部确认删除、分享卡片底部预览+复制 |
| App 测试 | `D:\AI AL\lifeos\app\test\anniversary_test.dart` | Fake service，36 个用例 |
| App 入口 | `D:\AI AL\lifeos\app\lib\pages\profile_page.dart` | 仅在 `profile_payment_inbox_entry` 之后、`profile_sensitive_docs_entry` 之前新增 `profile_anniversary_entry`（约 1054 行）与 `import 'anniversary_page.dart';`，未改动其他入口 |

## 2. 数据模型

模块自持，每次读写前 `ensureAnniversaryTables(db)`：

- `anniversaries`：`id TEXT PK`、`owner_id TEXT NOT NULL`、`title TEXT NOT NULL`、`kind` ∈ `anniversary|countdown|birthday`、`target_date TEXT`（`YYYY-MM-DD`）、`repeat_rule` ∈ `none|yearly|monthly|weekly`（默认 `none`）、`calendar_type` 仅 `solar`（默认 `solar`，CHECK 约束只允许 `solar`）、`remind_days TEXT` JSON 数组（默认 `[1,3,7]`）、`milestones TEXT` JSON 整数数组（默认 `[100,365,1000]`）、`note TEXT`、`created_at` / `updated_at`、`deleted_at`（软删）。索引 `idx_anniversaries_owner(owner_id, target_date)`。
- `anniversary_reminder_log`：`(owner_id, dedup_key)` 主键、`anniversary_id`、`reminder_type`、`occurrence_date`、`days_before`、`logged_at`。**复用为「已提醒 / 已读」记录（ack）**，不写系统 `reminders` 表；去重键 `owner_id + dedup_key` 幂等。
- 新建/更新：标题必填、去首尾空白后 1–50 码点、拒绝控制字符；`target_date` 必须是合法公历日期且年份 1900–2200（`2026-02-30`、`2026-13-01` 等拒绝）；`repeat_rule` 只允许四值；`remind_days` 只允许 `1/3/7` 的子集（允许 `[]`），拒绝重复/非整数/其他值；`milestones` 为正整数数组（上限 50 个、每值 1–365000，允许 `[]`）；`note` ≤ 500 码点；`calendar_type` 仅 `solar`，传 `lunar` 明确返回 400 `invalid_calendar_type`（**不支持农历，不做假实现**）。

## 3. HTTP 契约（全部需要登录鉴权；`X-API-Key` 或既有 session）

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/anniversaries?owner_id=` | 列表（未删除记录，按 owner 隔离） |
| GET | `/api/anniversaries/:id` | 单个；不存在/已删 404；非本人 403 |
| POST | `/api/anniversaries` | 创建，body：`title, kind, target_date, repeat_rule?, remind_days?, milestones?, note?, calendar_type?`；201 返回记录 |
| PUT / PATCH | `/api/anniversaries/:id` | 更新（部分字段），严格校验；返回更新后记录 |
| DELETE | `/api/anniversaries/:id` | 软删；重复删除 404；单条/列表/upcoming/reminders 均不再返回 |
| GET | `/api/anniversaries/upcoming?owner_id=&today=YYYY-MM-DD&days=30` | `days` 整数 1–36500（默认 30，非法 400）。返回 `{ today, days, owner_id, count, items[] }`，每项含 `direction`（`future|past|today`）、`next_occurrence`、`days_remaining`（已过期固定倒数为负，`days_passed` 为正）、`days_passed`、`elapsed_days`、`years_count`、`next_anniversary_number`、`is_today`、`next_milestone`（`{type:'days'|'days_before'|'years', value, date, days_remaining, label}` 或 `null`）等。**窗口语义**：非倒数的 `past` 始终保留；其余 `days_remaining` 必须 `0 <= d <= days`，因此**已过固定倒数日被 `/upcoming` 排除**（不滚动到未来；自检有断言）。 |
| GET | `/api/anniversaries/reminders?owner_id=&today=YYYY-MM-DD&include_acknowledged=1` | 当天应提醒项：当天 + 提前 `remind_days` 中的 1/3/7 天命中，含里程碑命中（类型 `occasion` / `milestone`）；每条带 `dedup_key`：到期 `${id}:${occurrence}:${days_before}`，里程碑 `${id}:milestone:${type}:${value}:${date}:${days_before}`。默认过滤已 ack 的 key。 |
| POST | `/api/anniversaries/reminders/ack` | body `{ dedup_keys: string[], today? }`，把 key 写入 `anniversary_reminder_log`（幂等），返回已记录数量；App「知道了」调用。 |
| POST | `/api/anniversaries/:id/share-card` | 可选；body `{ today? }`，返回纯文本 `text` + 结构化 `card` 摘要（`headline/big_number/unit/...`），不引入图片库。App 预览展示文本并可复制；失败时用本地等价文本并标注「本地生成」。 |

`owner_id` 缺省为当前成员；指定他人 owner 返回 403。未带 API Key：列表/创建/upcoming/reminders/ack 全部 401。静态路径（`upcoming`/`reminders`）注册在 `/:id` 之前，避免误命中。

## 4. 周年 / 倒数规则

| 场景 | 规则 |
|---|---|
| 闰年 | 公历闰年：`%4==0 && (%100!=0 || %400==0)`；2 月 29 日存在仅闰年 |
| yearly · 2/29 | 非闰年取 **2/28**（如 2024-02-29 生日 → 2025-02-28 当天 5 岁、2026-02-28 到期；2028-02-29 正常） |
| monthly · 1/31 | 2 月取 2/28 或 2/29；4 月取 4/30；其他月按当月天数截断（day = min(target.doM, daysInMonth)） |
| yearly · 12/31 | 正常 12/31，跨年不偏移 |
| weekly | 严格 7 天整数倍；从 `target + 7k` 取 `>= today` 的最小项（跨月/跨年均按日历序数） |
| repeat=none | `target >= today` 返回 target；`target < today` 无下一次；固定倒数日已过 → `direction=past`、`days_remaining = -已过天数`（负数）、`days_passed` 为正、**不滚动到未来**；一次性纪念日已过 → `next_occurrence=null`、`days_remaining=null` |
| today | 当天 `days_remaining=0`、`is_today=true`；周年正数当天 `direction=today`，`next_anniversary_number = years_count+1`（下一次），**不重复跳年**；周年次数 `years_count = completedYears(target, today)`（已满年数，当天即为当年周年数） |
| 正数 anniversary/birthday | 从 target 到今天：`elapsed_days` 总天数（含当天）、`years_count` 已完成年数（第几个周年/周岁）；repeat≠none 时另给下一次周年 `next_occurrence` 与 `days_remaining`；未来 target → `direction=future`，倒数到 target |
| 倒数 countdown（repeat≠none） | 永远向后找下一次发生日：`direction` 只可能 `today`/`future`，`days_remaining >= 0` |
| 倒数 countdown（repeat=none） | 未来 `future` / 当天 `today` / 已过 `past`（显示已过 N 天，不滚到未来） |
| 里程碑 | `nextMilestone`：固定倒数日（repeat=none 且 today ≤ target）→ `target - N 天`（`type=days_before`）；其他 → `target + N 天`（`type=days`）；repeat≠none 再加下一次整年（`k = years_count+1`，label `N 周年` / `N 周岁`）；取 today 当天或之后最近的一个，按日期升序、同日整年优先；`daysBefore`/`days_remaining` 为负数或已过的里程碑不出现；无则 `null` |
| 排序 | `sortUpcoming`：今天 → 未来（`days_remaining` 升序）→ 正数（仍有下一次按剩余天数升序在前；无下一次按已过天数降序）；同日按里程碑/目标日/序号/id 稳定兜底 |
| 时区 | 所有日期为**本地日历日期字符串** `YYYY-MM-DD`（服务端 `beijingToday()` 取当天，可显式传 `today` 供测试/回放）；Flutter 用 `DateTime(y, m, d)` 构造本地日期，`diffDays` 用 UTC 序数计算，避免 UTC 偏移错一天与 DST 影响；不依赖设备时区换算服务端日期 |

## 5. App 行为

- 数据源：列表页 `_load()` 并发请求 `GET /api/anniversaries`（全量记录）+ `GET /api/anniversaries/reminders`，随后用本地 `computeAnniversary(record, today)` 计算展示。**原因**：`/upcoming` 是窗口视图、会排除已过固定倒数日，而产品要求「已过日期的 countdown 显示已过 N 天」，所以列表用全量记录 + 等价纯函数；`/upcoming` 仍供其他调用方按窗口使用。
- 分组：正数 = 非倒数且非未来（已开始的纪念日/生日，含 `direction=today/past`）；倒数 = 倒数日与未来目标。每组内 `sortUpcoming`。卡片：大数字 + 单位/文案（`shareBigNumber`：倒数已过「N 天 · 已过」、未来「N 天 · 还有」、当天「0 天 · 就是今天」/「N 天 · 今天生日」；正数已开始「N 天 · 已相伴/已走过」）+ 标题 + 类型·目标日 chip + 重复规则 chip + 今天 chip + 今日提醒 chip + 已过期 chip + 里程碑 chip（`里程碑 11 周年（2027-12-20 · 还有 365 天）` / `今天 · 里程碑 …`）+ 一行摘要。
- 提醒区：页面顶部「今日提醒」仅应用内展示（文案明确「仅在应用内展示（未接系统推送）」）；点「知道了」调 `/reminders/ack` 写 `anniversary_reminder_log`，刷新后该 dedup_key 不再出现。
- 空态（`anniversary_empty_state` + 新增按钮）、加载态、错误态（`anniversary_error` + 重试 `anniversary_retry_button`）、下拉刷新。
- 表单（新增/编辑）：标题（必填、≤50）、类型 choice chips（纪念日/倒数日/生日）、日期选择器 `showDatePicker`（1900–2200，本地日期）、重复规则 chips（不重复/每年/每月/每周）、提醒 1/3/7 多选 chips、里程碑（逗号/空格分隔整数，可空恢复默认 `100,365,1000`）、备注（可空 ≤500）。提交前 `validateAnniversaryDraft` 本地校验（错误显示在表单 `anniversary_form_error`），保存/更新后回列表刷新。
- 操作：点卡片弹底部操作表（编辑 / 分享卡片 / 删除）；删除用 `showModalBottomSheet` 二次确认（`anniversary_delete_confirm` / `anniversary_delete_cancel`，不用 AlertDialog），确认后删除并回列表（空则空态）。
- 分享：`POST /:id/share-card` 成功展示服务端纯文本并标注「服务端卡片」；失败回退本地 `buildLocalShareCardText` 标注「本地生成」；底部弹层 `anniversary_share_sheet` 展示 `anniversary_share_text`，`anniversary_share_copy` 复制到剪贴板并提示。不生成图片、不调系统分享 SDK。
- 布局：窄屏 320dp 可滚动、无溢出（Wrap/Expanded/可滚动表单）；仅用 `material` + 既有 `http` / `shared_preferences`，未改 `pubspec.yaml`。
- profile 入口：`profile_anniversary_entry`（图标 `Icons.cake_outlined`，标题「纪念日 · 正数与倒数」，跳转 `AnniversaryPage()`）。

## 6. 实际测试结果（2026-12-20 本次会话真实输出）

| 命令（工作目录） | 结果 |
|---|---|
| `cd server && npx tsc --noEmit` | exit 0，无输出 |
| `cd server && npx tsx scripts/check-anniversaries.mts` | **49 通过，0 失败**（exit 0）：含 2/29 闰/平年、1/31 monthly 2/28/2/29/4/30、12/31、weekly 跨年、today 不跳年、已过固定倒数不滚、正数总天数/周年数、生日周岁、里程碑（days / days_before / years）、排序与窗口、提醒提前 1/3/7/当天/里程碑与 dedup_key 稳定性、已过固定倒数不提醒、CRUD、校验（标题/日期/重复规则/remind_days/milestones/note/calendar_type）、owner 隔离（403/404/401）、ack 幂等、share-card、路由不误命中 |
| `cd app && flutter test --no-pub test/anniversary_test.dart` | exit 0，**+36 All tests passed!**（36 个用例：24 个纯函数边界/规则 + 12 个 Widget：列表分组/顺序/空态/错误重试/提醒 ack/新增校验+日期选择器/切倒数日默认不重复/编辑回填/删除底部确认/分享预览复制/服务端失败本地回退/320dp 窄屏滚动无溢出） |
| `cd app && flutter analyze --no-pub lib/utils/anniversary.dart lib/services/anniversary_service.dart lib/pages/anniversary_page.dart lib/pages/profile_page.dart test/anniversary_test.dart` | **0 error / 0 warning**；9 条均为 `info`：我的文件 2 条 `deprecated_member_use`（`material.dart` 导入，SDK 全仓级弃用提示，本模块沿用项目其他页面写法），`profile_page.dart` 7 条为既有风格提示（1 条 material 导入 + 6 条 900–973 行范围既有 `use_build_context_synchronously`，不在新增的 1054 行入口） |

调试过程中的失败均为测试期望/测试视口问题而非实现缺陷，已修正：①次日计算 `days_remaining` 应为 364（测试误写 365）；②排序用例里 `past-next365` 目标日误设为当天；③Y3 提醒同时命中周年与里程碑（两个 dedup_key 均预期）；④Widget 测试默认 800x600 画布对长列表懒加载 → 增添高视口 helper；⑤列表数据源从窗口化的 `/upcoming` 改为全量 `/api/anniversaries` + 本地等价计算，使已过固定倒数日能显示「已过 N 天」；⑥A1 当天卡片摘要断言对齐实际 UI（`今天 · 2026-12-20` 与里程碑 chip 文案）。

## 7. 明确限制与真机待验

- **农历**：`calendar_type` 仅支持 `solar`；农历生日/农历周年**不支持**，传 `lunar` 返回 400（不假装换算）。界面不提供农历选项。Locale：日期输入/选择器只用数字与本地日期对象，未实现农历节日、闰月、节气；显示文案为中文，不依赖系统 Locale 做日期换算。
- **通知**：未接系统推送 / 本地通知插件 / 桌面小组件；`reminders` 是服务端按 `today` 计算的应提醒项，只有打开 App 进入纪念日页才看到，靠 `anniversary_reminder_log` 记录已读去重（不写系统 `reminders` 表、不伪造已推送）。到期/里程碑提醒是否弹出完全由用户打开页面触发。
- **分享**：仅纯文本 + 剪贴板，不生成图片/海报、不调系统分享面板。
- **真机待验**：320dp 及更窄屏真实字体缩放（大字体/系统字号最大）下的滚动与换行、`showDatePicker` 在中文 Locale 下的显示、剪贴板在 Android/iOS 上的实际复制提示、与生产 `server_url/api_key` 联通后列表/提醒 ack/分享卡片的端到端表现、长标题/emoji/控制字符在真机的截断与校验表现（Widget 测试已覆盖 320dp 与长标题渲染，但未在真机跑）。
- 未修改 `schema.sql`、`db/index.ts`、`pubspec.yaml`；未联网；未 git commit；未接触真实数据库/真实 `.env` 密钥/真实用户数据（自检使用临时目录 SQLite 文件，跑完清理）。
