# LifeOS v1.7 实施契约（lead 维护，2026-12-20）

方案原文：[LifeOS-家庭共享分人展示与新增功能整合实施总方案.md](../../../docs/03-历史/总方案与版本/LifeOS-家庭共享分人展示与新增功能整合实施总方案.md)（先读与你相关的 §）。
版本目标：App `1.7.0+15`，服务端 `1.7.0`（版本号由 lead 统一改）。
项目仓：`D:\AI AL\lifeos`，App 在 `app/`（Flutter），服务端在 `server/`（Fastify + better-sqlite3）。

## 总原则（所有子代理必须遵守）

1. **只改 `D:\AI AL\lifeos` 内、且只改契约分配给你的文件**。禁止 `git reset/checkout/clean/stash`、禁止改 `.env` / `release/1.6.0/` / `lifeos.tgz` 等归档。
2. 下列文件和主题 **不得修改**（除非你的分工明确写了归你）：
   - App：`lib/services/app_state.dart`（完成 v1.7 lead 管道后归 **chat-app** 独占）、`lib/main.dart`、`pubspec.yaml`、`lib/utils/app_version.dart`、`lib/theme/tokens.dart`（只读参考）。
   - Server：`src/db/schema.sql`、`src/db/index.ts`、`src/lib/resources.ts`、`src/lib/sync.ts`、`src/app.ts` 归 **server-core** 独占；`src/routes/resources.ts` 等其它已有文件不要动。
   - 除 **p13-app-b** 外任何人不要改 `app/lib/services/api_client.dart`。
   - 如需某个共享文件的小改动而你不拥有它：在你自己的新文件里实现，或在最终报告里写明「请求 lead 集成时补」。
3. 既有大文件只用 `edit` 做局部替换，禁止整文件 `write` 重写；新文件用 `write` 一次写成。
4. 中文 UI 文案；复用 `lib/theme/tokens.dart` 与现有组件风格（Material 3 + 现有圆角卡片/`context.colors` 等）；**不新增第三方依赖**。
5. 代码要能通过 `flutter analyze`（你负责的文件 0 error、尽量 0 warning）；测试用 `cd "D:\AI AL\lifeos\app"; flutter test --no-pub <你的测试文件>`。跑全量 `flutter test` 之前先等他人文件就位，不要因别人半成品去改别人文件。
6. 并行期间他人文件可能暂时编译不过；先保证自己文件写完并至少用你自己新增的纯逻辑测试验证，集成验证由 lead 统一跑。
7. 完成后报告（≤200 字）：改动文件清单、测试命令与结果、遗留风险/需 lead 补的事项。不要贴大段代码。

## 一、服务端资源契约（server-core 实现；所有人按此调用）

新资源都进 `RESOURCES`，`visibility` 沿用现有枚举语义。

| path | table | visibility | 字段 / 说明 |
|---|---|---|---|
| `homework` | `homework`（新表） | `hybrid` | 字段：`id, owner_id, course_id, title, description, due_date(YYYY-MM-DD), due_time(HH:mm 可空), submit_status(pending/submitted/graded，默认 pending), resource_url, attachment_url, submitted_at, grade`；required `title`；orderBy `created_at ASC`。 |
| `shift-templates` | `shift_templates`（新表） | `private` | `id, name, start_time(HH:mm), end_time(HH:mm), cross_day(0/1 默认 0), start_date(YYYY-MM-DD), cycle_days(整数默认 7), color, notes, is_active(0/1 默认 1)`；required `name,start_time,end_time`。 |
| `shift-exceptions` | `shift_exceptions`（新表） | `private` | `id, template_id, date(YYYY-MM-DD), kind(swap/cancel/override，默认 override), override_start, override_end, note`；required `template_id,date`。 |
| `task-handoffs` | `task_handoffs`（新表） | `shared`，`writable:false`（generic upsert/delete 一律拒绝 403/405，仅自定义路由可写） | 列：`id TEXT PK, owner_id TEXT NOT NULL(创建人), assignee_id TEXT NOT NULL(接手人), title TEXT NOT NULL, source_type TEXT DEFAULT 'task', source_id TEXT, due_date TEXT, note TEXT, status TEXT DEFAULT 'offered', version INTEGER DEFAULT 1, accepted_by TEXT, receipt_no TEXT, responded_at TEXT, created_at, updated_at, deleted_at, change_seq`。status ∈ `offered/accepted/declined/withdrawn/completed`。orderBy `created_at DESC`。 |
| `trip-participants` | `trip_participants`（新表，PK `(trip_id, member_id)`） | 跟随父行程可见性（见下） | `trip_id, member_id, status('confirmed'/'declined' 默认 confirmed), hidden(0/1 默认 0), updated_by, created_at, updated_at, deleted_at, change_seq`。generic 写入权限：行程 owner/admin 可 upsert 自己行程的任意成员行；普通成员只能 upsert `member_id == 自己` 且 `trip_id` 指向可见行程的行；其余 403。 |
| `trip-memories` | `trip_memories`（新表） | 跟随父行程可见性 | `id TEXT PK, trip_id TEXT NOT NULL, owner_id TEXT NOT NULL, content TEXT DEFAULT '', image_url TEXT, created_at, updated_at, deleted_at, change_seq`。写入：父行程对你可见即可创建（`owner_id` 强制为当前成员）；仅 memory owner 或 admin 可改/删。 |

`trips` 扩展（ALTER + fields）：`owner_id TEXT`、`visibility TEXT NOT NULL DEFAULT 'family'`（`family|self`）、`rev INTEGER NOT NULL DEFAULT 1`、`companion_ids_json TEXT DEFAULT '[]'`。行为：
- 新建：`owner_id = 当前成员`，`rev = 1`，`visibility` 缺省 `family`。
- 可见性：`visibility='family' OR owner_id = 当前成员`；**private(self) 行程对家人和 admin 都不可见**；`owner_id IS NULL` 的历史行程一律视为家庭可见历史。
- 修改：`owner_id` 永不被覆盖；payload 带 `rev` 且 ≠ 当前值 → 409（带当前 row）；接受后 `rev = 当前+1` 并在响应 row 返回；`owner_id IS NULL` 的历史行任何成员可改，已有 owner 的行只有 owner 或 admin 可改，否则 403。删除同理。
- `companion_ids_json`：payload 可传 JSON 数组字符串或 List；校验都是存在的成员；同步 `trip_participants`：新增的成员插入 `status='confirmed', hidden=0, updated_by=当前成员`；被移除的成员行软删除/物理删除均可（需产生 change_seq 让客户端增量看到）；已存在行保留其 status/hidden。只有 owner/admin 能触发同步。
- `trip-participants` / `trip-memories` 的 list/sync 必须按父行程可见性过滤（self 行程的参与者/回忆不得泄露给他人）；软删除/恢复沿用通用逻辑。

`messages` 扩展（ALTER + fields）：`seq INTEGER`、`pinned_by TEXT`、`pinned_at TEXT`、`edited_at TEXT`。orderBy 改为 **`created_at ASC, id ASC`**（稳定时间线；置顶不参与排序）。行为：
- 新建：`id` 用客户端传入的 UUID（无则服务端生成）；`owner_id=当前成员`；`author_name` 只在创建时绑定为当前成员姓名；`seq` 为全局（或按家庭）单调递增（用独立计数器表/事务内 MAX+1，不得复用 change_seq）；`created_at` 由服务端定（客户端传了也不采信）。
- 更新：`owner_id/author_name/seq/created_at` 永远不被 payload 覆盖。非 owner（且非 admin）只允许写 `is_pinned`：payload 带 `is_pinned=1` → `pinned_by=当前成员, pinned_at=now`；`0` → 两者置 NULL；不得改内容/图片/删除（403）。owner/admin 改 `content` 或 `image_url` 时写 `edited_at=now`。只带 `{id,is_pinned}` 的置顶请求不得清空 content。
- 删除：仅 owner 或 admin。

`member-settings` 扩展（ALTER + fields）：`home_json TEXT DEFAULT NULL`（个人首页偏好 JSON 字符串，服务端只存不解释）。

`todos` 等其它资源不改。

server-core 还要：
- 在 `src/app.ts` 末尾调用 `registerV17Routes(app)`（来自 `./modules/v17/index.js`）。为避免与 server-p13 并行时编译失败，**server-core 先创建 stub** `src/modules/v17/index.ts`：`import type { FastifyInstance } from 'fastify'; export function registerV17Routes(_app: FastifyInstance): void {}`，之后该文件归 server-p13 覆盖实现。
- 新增 `server/scripts/check-v17-core.mts`（临时 SQLite，不改真实库）：覆盖 消息按时间升序/置顶不改时间线且不改作者/非 owner 置顶后作者仍为原作者/owner 改名不影响历史/seq 递增；trips self 不可见、family 全员可见、rev 冲突 409、companion 同步与成员退出、legacy 行可编辑、非 owner 改 family 行程 403；trip-memories 跟随父行程可见性；homework/shift 资源可写可同步；task-handoffs generic PUT 被拒。
- `npx tsc --noEmit` 通过；`npm run build` 通过。

## 二、服务端 P1.3 端点契约（server-p13 实现，全部新文件）

文件：`server/src/modules/v17/index.ts`（覆盖 stub，汇总注册）、`handoffs.ts`、`fixedCosts.ts`、`reconcile.ts`；测试 `server/scripts/check-v17-p13.mts`。
鉴权/取当前成员/错误响应格式/时间格式一律照 `src/routes/resources.ts` 的现有写法。所有写操作靠 change_seq 触发器，增量同步自然可见（task_handoffs 已在 RESOURCES 注册）。

1. `POST /api/task-handoffs`：body `{id?, title, source_type?, source_id?, due_date?, note?, assignee_id}`。校验 title 非空、assignee 为存在成员且 ≠ 创建人（400）。`source_id` 非空时同 `(source_type, source_id, due_date)` 且 status ∈ offered/accepted/completed 且未删除 → 409 `{error:'duplicate', row}`。成功 201 `{row}`：`owner_id=当前成员, status='offered', version=1, receipt_no=生成如 HO-20261220-AB12, created_at/updated_at=now`。
2. `POST /api/task-handoffs/:id/respond`：body `{action: 'accept'|'decline'|'withdraw'|'complete', expected_version: int}`。
   - 版本不等 → 409 `{error:'version_conflict', row}`；状态/角色非法 → 403/409 `{error:'invalid_transition', row}`。
   - `offered→accept`：仅 assignee；`accepted_by=当前成员, responded_at=now, receipt_no=新回执(如 ...-A)`。`offered→decline`：仅 assignee。`offered→withdraw`：仅创建人。`accepted→complete`：创建人或 assignee 均可。
   - **竞态**：必须用条件更新 `UPDATE ... SET version=version+1, status=?, ... WHERE id=? AND version=? AND status=?` 判断 changes，严格只有一个并发接受者成功，其余 409。成功 200 `{row}`。
3. `GET /api/fixed-costs/upcoming?days=30`（days 1..90，默认 30）：只看当前成员自己的订阅 + 周期规则。返回 `{from, to, days, items:[{key, kind:'subscription'|'recurring', source_id, title, amount, due_date, status:'expected'|'charged'|'overdue'}], summary:{expected_total, charged_total, overdue_total, overdue_count, expected_count}}`。status 规则：窗口内该到期日若存在同成员、未删除、日期相差 ≤1 天且金额相等的支出流水 → `charged`；否则 due_date < 今天 → `overdue`；否则 `expected`。金额以元为单位的两位小数（读现有 subscriptions/recurring_rules 字段，按其周期字段展开到窗口内每次发生；无法解析周期的跳过并在代码注释说明）。
4. `GET /api/reconcile/today`：只读聚合当前成员今天需要处理的事，返回 `{date, items:[{key, kind, title, amount?, occurred_at?, status:'needs_me'|'system_retrying', source_id?, detail?}], needs_me_count, retrying_count}`。数据源按现有表结构实际字段实现：支付收件箱里待处理的 payment_events → `payment_pending`；待确认/待核对的 transactions → `bill_pending` / `duplicate_suspect`（同成员、同金额、同方向、时间差 ≤ 10 分钟或同商户同日 ≥2 笔，只标记后发生的/多余的为 suspect）；系统重试中（如 payment_events 处于 retry/pending 系统态）→ `system_retrying`。客户端发件箱由 App 自己合并，不在服务端。读 schema 后自行确定准确的状态取值，并在 `docs/v17/` 写一段 3–8 行的「reconcile 数据来源」注释文件 `server/notes-v17-p13.md`。
5. 测试 `check-v17-p13.mts`：交接创建/重复 409/版本冲突/权限/并发 accept 只有 1 个成功（`Promise.all` 两个同 expected_version 请求）/complete；固定开销的 charged/expected/overdue 三态；reconcile 至少覆盖一个 needs_me 场景。`npx tsc --noEmit` 通过。

## 三、AppState v1.7 管道（lead 添加，所有 app 代理直接使用）

在 `app/lib/services/app_state.dart` 新增：
- 列表字段：`homework`、`shiftTemplates`、`shiftExceptions`、`taskHandoffs`、`tripParticipants`、`tripMemories`（均 `List<Map<String,dynamic>>`，已接入 `_listForResource` / `_assignResourceRows` / 缓存 / `_syncBatches`；资源 path 同名）。
- `Future<void> upsertLocalResource(String resource, Map<String,dynamic> row)`：乐观更新本地列表 + 缓存 + outbox 后台上送（内部转调 `_optimisticUpsert`）。适用于 generic 资源（homework、shift-templates、shift-exceptions、trip-participants、trip-memories、trips…）。**不适用于** task-handoffs（服务端只读，走自定义接口）。
- `Future<void> patchMemberSettings(Map<String,dynamic> fields)`：把 fields 合并进 `memberSettings` 本地并 `notifyListeners`，已配置时 `client.upsertResource('member-settings', fields)`；之后 `memberSettings` 里即可读到如 `home_json`。
- `Future<void> syncResource(String resource)`（已有，public）可手动拉某资源。
- 常量：`static const String appVersion = ...` 不改。

## 四、App 页面与文件归属

| 代理 | 独占文件（可改/新建） |
|---|---|
| chat-app | `app/lib/services/app_state.dart`（v1.7 消息区，lead 管道完成后）、`app/lib/services/family_chat_queue.dart`(新)、`app/lib/pages/family_chat_page.dart`(新)、`app/lib/pages/family_page.dart`、`app/lib/pages/family_board_page.dart`、`app/test/family_message_test.dart`、`app/test/family_chat_v17_test.dart`(新) |
| home-app | `app/lib/widgets/home/home_view.dart`、`home_sheets.dart`、`home_v16_spotlight.dart`、`app/lib/utils/home_layout.dart`、`app/lib/utils/home_dashboard_model.dart`(新)、`app/test/home_compact_test.dart`、`home_v16_spotlight_test.dart`、`app/test/home_dashboard_test.dart`(新) |
| persona-app | `app/lib/pages/home_preferences_page.dart`(新)、`app/lib/pages/week_view_page.dart`(新)、`app/lib/utils/week_view.dart`(新)、`app/lib/utils/home_prefs.dart`(新)、`app/lib/pages/profile_page.dart`、`app/test/week_view_test.dart`(新)、`app/test/home_prefs_test.dart`(新)、`app/test/profile_v17_test.dart`(新) |
| travel-app | `app/lib/pages/travel_page.dart`、`app/lib/widgets/trip_editor_sheet.dart`、`app/lib/utils/trip_scope.dart`(新)、`app/lib/widgets/trip_memories_sheet.dart`(新)、`app/test/travel_page_test.dart`、`app/test/travel_map_test.dart`、`app/test/trip_scope_v17_test.dart`(新) |
| polish-a | `app/lib/pages/action_page.dart`、`app/lib/pages/payment_inbox_page.dart`、`app/lib/widgets/` 下你新建的 `todo_*.dart` / `ledger_*.dart`、`app/test/action_v17_test.dart`(新) |
| polish-b | `app/lib/pages/family_hub_page.dart`、`app/lib/pages/family_album_page.dart`、`app/lib/pages/schedule_page.dart`、`app/lib/pages/ai_chat_page.dart`、`app/lib/pages/trends_page.dart`、`app/test/family_album_v17_test.dart`(新)、`app/test/schedule_v17_test.dart`(新)、`app/test/ai_chat_v17_test.dart`(新)、`app/test/trends_v17_test.dart`(新) |
| p13-app-a | `app/lib/pages/homework_page.dart`(新)、`app/lib/pages/shift_page.dart`(新)、`app/lib/utils/shift_schedule.dart`(新)、`app/lib/utils/homework_model.dart`(新)、`app/test/homework_model_test.dart`(新)、`app/test/shift_schedule_test.dart`(新)、`app/test/p13_pages_a_test.dart`(新) |
| p13-app-b | `app/lib/services/api_client.dart`、`app/lib/pages/handoffs_page.dart`(新)、`app/lib/pages/reconcile_page.dart`(新)、`app/lib/pages/fixed_costs_page.dart`(新)、`app/lib/utils/reconcile_merge.dart`(新)、`app/test/reconcile_merge_test.dart`(新)、`app/test/p13_pages_b_test.dart`(新) |

页面构造器约定（供他人/lead 导航时调用，必须保持无参可构造）：
`FamilyChatPage({String? initialMemberId})`、`HomeworkPage()`、`ShiftPage()`、`HandoffsPage()`、`ReconcilePage()`、`FixedCostsPage()`、`WeekViewPage()`、`HomePreferencesPage()`。
导航由 lead 在 `main.dart` 及工具目录（home-app 负责的 `home_sheets.dart` 八项工具清单 + profile_page）统一接入；各代理可以按契约直接 `Navigator.push(MaterialPageRoute(builder: (_) => XxxPage()))`，但**加 import 前先确认目标文件已存在**（或等 2–3 分钟重试），不要创建别人的文件。

### 4.1 chat-app（P0.3 C1–C3，核心）
按方案 §3.1 全部实现。技术约束：
- `messages` 列表始终按服务端时间升序（`created_at` 升序，同时间按 `id` 升序）；本机未确认消息按发送顺序稳定排在最末（用本机 `_local_order`/排队时间）；**置顶只派生置顶摘要，不改变 messages 的时间线顺序**。
- `postFamilyMessage` 改为：生成 UUID → 先写入持久待发队列（`FamilyChatQueue`，SharedPreferences，按 实例ID+成员ID 隔离，包含 id/content/imageUrl/pinned/createdAtLocal/status/attempt）→ 本地插入（状态 pending）→ 后台发送。状态：`pending`(本地待发)/`uploading`(上传中)/`unknown`(结果不明，超时或网络错误不确定)/`failed`(发送失败可重试)/`sent`(已发送，默认不显式标)。失败时**保留消息行与草稿**，可重试；重试复用原消息 ID；发送成功以服务端回包 row 按 ID 合并替换（同 ID，不新增第二行）。旧回包/旧账号的响应不得写入当前账号视图（校验当前 memberId 与队列记录一致）。`_refreshMessages` 将结果与本地待发/失败队列按 ID 合并：服务端已有该 ID（即使尚无 seq）视为成功；本地未确认保留在末尾。
- 失败/结果不明的消息 `is_pinned` 不可操作；发送中/失败的气泡显示状态与「重试 / 删除本地」操作；断网时发送不丢草稿。
- `togglePinMessage` 只更新 `is_pinned/pinned_by/pinned_at`（服务端返回后合并），不改 content，不改时间线顺序；服务端确认前不得让作者名变化。公开 `Future<void> refreshMessages()` 供聊天页前台轮询调用（每 10s，`WidgetsBindingObserver` 仅在 resumed 时；失败指数退避 30s→60s cap）。
- 新 `FamilyChatPage`：独立全屏路由，单一 Scaffold（无主导航、无底部四栏），`SafeArea` + 键盘避让（`resizeToAvoidBottomInset` 默认 true；输入框随键盘上移）；消息 `ListView` 贴底锚点（距底 ≤72px 时新消息自动滚底；上翻时记录首条可见消息 ID，刷新后保持该锚点）；置顶摘要条在顶部；日期分组/时间格式复用 `lib/utils/chat_format.dart`；气泡区分自己/他人、作者名/头像色、时间、置顶标记、失败状态；输入栏含 加号面板（拍照/选图/提及）、@ 提及（插入到**当前光标选区**，不再只在末尾追加）、图片发送；**消息刷新 `setState` 不得重置输入框控制器内容与光标**；发送后清空输入并保留键盘焦点。
- `family_page.dart`：保留为家庭首页，聊天区改为「家庭聊天」入口卡片（首行，显示最近一条消息摘要/未读数可选），点击进入 `FamilyChatPage`；把会话/气泡/输入栏相关私有组件迁出或删除，避免两套逻辑；`family_board_page.dart` 旧入口统一改为跳转 `FamilyChatPage`。
- 测试：重写 `family_message_test.dart` 中与新语义冲突的断言（原：失败清空列表、置顶重排 → 新：同 ID 气泡仍在且可重试、置顶不改时间线/不改作者）；新增 `family_chat_v17_test.dart` 覆盖：失败保留+重试复用同 ID 只产生一行、刷新合并保留 pending、置顶不动顺序、按 ID 合并去重、时间线排序（含同时间 id 兜底）、队列按成员隔离。用 fake/mock client（看现有测试怎么注入）。
- 完成后 lead 会把 `app_state.dart` 视为交付物，不再改它，请自测 `flutter test --no-pub test/family_message_test.dart test/family_chat_v17_test.dart test/sync_incremental_test.dart test/outbox_test.dart`。

### 4.2 home-app（P0.4 高密度首页）
按方案 §6.1–6.3 与 §10.2 实现：
- 360×800 首屏预算：日期天气 56、三指标 64、今日安排 168（标题+最多 3×48 行）、快捷动作 60（记一笔/添待办/场景动作/全部功能）、生活提醒 112（标签+2×48）、家庭动态 100（2×50）、简报与 AI 52 → 正文 ≈704dp ≤ 680dp 预算（间距计入）。用紧凑行高、去重复入口、去常驻版本卡、去重复 AI 入口。
- 八项工具（`home_sheets.dart` 里的清单）仍须 ≤2 次点击可达；清单中把 v1.7 新页面按文件名存在与否接入：`HomeworkPage/ShiftPage/HandoffsPage/ReconcilePage/FixedCostsPage/WeekViewPage/HomePreferencesPage`（import 前确认文件存在，不存在则先不加，报告里列明）。
- 数据规则（§6.2/6.3）：零值三指标显示为「去记录」引导或紧凑占位，不占空卡；数据不足/过多不破版；**首页今日课程只用本人课程**（`courses` 里 owner_id == 当前成员，修复 myCourses 回退全部课程的 bug——若 `myCourses` 定义在 app_state.dart 则由 home 在本文件内过滤，不改 app_state）；场景（student/work/shift/family/personal）由 `sceneMode`/`home_json` 决定快捷动作与提醒侧重；支持 `home_json` 卡片顺序/固定/隐藏（字段见 persona-app 的 `home_prefs.dart`，读取时容错默认值；若该文件尚不存在先按 `{order:[],hidden:[],pinned:[],density:'compact'}` 约定读 `memberSettings?['home_json']`）。
- 家庭动态/聊天摘要读 `state.messages` 最新几条（时间线升序，取末尾），跳转 `FamilyChatPage`。
- 测试：按新语义更新 `home_compact_test.dart`、`home_v16_spotlight_test.dart`（旧断言：常驻 AI 词、重复入口、零值占位、固定 NEW 卡 → 改为验证首屏各区块顺序/高度预算/新入口位置/八个实际目标页可达）；新增 `home_dashboard_model_test.dart` 覆盖纯函数：紧凑布局高度预算、零值/数据不足/过多、本人课程过滤、场景快捷动作。

### 4.3 persona-app（P0.2 共享开关 + P1.2 分人首页偏好 + 本周视图 + 我的页）
- 新 `lib/utils/home_prefs.dart`：`HomePrefs` 模型（`order: List<String>` 卡片顺序、`hidden: Set<String>`、`pinned: Set<String>`、`density: 'compact'|'comfortable'`、`shareNewTripsByDefault: bool`（分享我新建的内容）、`showFamilyOnHome: bool`（在我的首页显示家庭共享动态）、`notifyFamily: bool`（通知我）），JSON 编解码 `HomePrefs.fromJsonString/ toJsonString`，从 `AppState.memberSettings?['home_json']` 读取；保存走 `state.patchMemberSettings({'home_json': json})`。默认值：density compact、showFamilyOnHome true、notifyFamily true、shareNewTripsByDefault true。
- 新 `HomePreferencesPage`：显示名、角色、场景（student/work/shift/family/personal）、字号、本周起始日、首页卡片显示/隐藏/排序（上移下移或拖拽）、密度、三项共享开关；保存后 `notifyListeners` 生效。挂在 `profile_page.dart` 的入口。
- 新 `lib/utils/week_view.dart`：纯函数生成一周（周一起始，可按偏好周日起始）每天的课程（本人）、待办/作业（`todos` + `homework`，按 due_date/due_time）、考试、班次（读 `shiftTemplates/shiftExceptions`，若存在 `lib/utils/shift_schedule.dart` 则复用，否则做最小内置展开，逻辑见 §7.2）、家庭事件；高密度列表按天分组，空日折叠为一行。新 `WeekViewPage` 展示，支持上一周/下一周/回今天；`profile_page.dart` 和首页入口（首页由 home-app 加）可达。
- `profile_page.dart`：新增「首页与共享偏好」「本周视图」入口，以及 v1.7 新工具入口区（目标文件存在才 import）：作业 HomeworkPage、班次 ShiftPage、家庭交接 HandoffsPage、今日待核对 ReconcilePage、30 天固定开销 FixedCostsPage。保留原有所有功能入口可用。
- 测试：`week_view_test.dart`（跨日班次按起始日、作业截止时刻、空日折叠、周起始日）、`home_prefs_test.dart`（默认值/往返/坏 JSON 容错）、`profile_v17_test.dart`（新入口存在）。

### 4.4 travel-app（P1.1 足迹家庭共享与分人筛选）
按方案 §5 实现。服务端字段见 §一（`owner_id, visibility, rev, companion_ids_json`；列表 `tripParticipants`、`tripMemories`）。
- `travel_page.dart`：顶部筛选 `全家 | 我 | 选成员`（选成员可多选家人）+ 年份筛选（全部年份 + 有行程的年份）。规则：全家=可见且已发生/已结束行程？——按方案「全家=当前家庭可见已发生行程（start_date ≤ 今天）」；我=我实际参与（owner 或 companion confirmed&hidden=0）含我的私人行程；都去过=所选成员各自行程城市交集（province+city 归一）；一起去过=同一行程同时包含所选全部成员（已确认、未隐藏，计入 owner）。收藏/想去等未发生行程仍按原逻辑展示但标注「计划」。统计条显示城市数/次数/都去过/一起去过。
- 新建/编辑（`trip_editor_sheet.dart`）：可见性选择「家庭可见 / 仅自己」；同行家人多选（仅家庭可见时显示，写 `companion_ids_json`，用 `state.upsertLocalResource('trips', {...})`）；编辑已有行程带 `rev`（乐观锁：409 时提示刷新合并）。**新建时若偏好 `shareNewTripsByDefault=false` 默认「仅自己」**（读 `memberSettings['home_json']`，容错）。
- 我的行程卡片显示可见性徽标（家庭可见/仅自己）、同行人；行程详情新增「旅行回忆」区：查看 `tripMemories`（trip_id 匹配，仅父行程对我可见才有数据）与添加回忆（文字+可选图片，图片沿用现有上传方式：看 app 现有图片上传实现，`client.uploadImage` 或类似；若复杂则先支持文字回忆，图片字段保留）。新 `lib/widgets/trip_memories_sheet.dart`。
- 新 `lib/utils/trip_scope.dart`：纯函数 `TripScopeFilter`（视图: all/mine/members，成员集合、年份、今天、当前成员、家庭成员列表、participants、memories）→ 派生结果（过滤后的 trips、城市交集、同行交集、统计）。**必须写出方案验收样例的单元测试**：甲2019成都、乙2023成都（family 可见）→ 全家 1 城 2 次、都去过(甲乙)=成都、一起去过(甲乙)=0；补：同一 family 行程含甲乙 → 一起去过=1；乙的 self 行程甲不可见；companion 被 hidden/declined 不计入。
- 旧数据 `owner_id` 为空：家庭历史，全家可见、标「未标记成员」，不参与「我/选成员」精确统计（或仅在「全家」计数）。
- 更新并保留既有 `travel_page_test.dart` / `travel_map_test.dart` 通过（按新语义调整断言）。

### 4.5 polish-a（P1.4 待办 / 记账 / 收集箱 / 支付收件箱）
按 §6.4：`action_page.dart`（待办/记账等）、`payment_inbox_page.dart`。
- 收集箱：末行不再被 FAB 遮挡（底部 padding 足够 + `MediaQuery.padding`/`SafeArea`）、时间显示为本地 `yyyy-MM-dd HH:mm` 可读格式（不再原始 ISO）；待办/记账列表底部同理；长标题/金额/空态/大量数据不溢出（`overflow`/换行策略）。
- 待办：显示作业类截止时刻（若 resource=homework 由 HomeworkPage 负责，这里只管 todos）；排序/过滤（未完成优先/按日期）；完成操作防重复点击；接入「家庭交接」入口按钮（跳 `HandoffsPage`，文件存在时）。
- 记账：筛选/汇总行与列表对齐，金额千分位，删除/编辑操作可见；接入「今日待核对」入口（跳 `ReconcilePage`，文件存在时）。
- `payment_inbox_page.dart`：状态可读化（pending/needs_review 等中文标签+颜色）、处理中防重复点击、系统重试中与需要我处理的视觉区分、加载/空/错误态；跳转 `ReconcilePage` 入口。
- 测试 `action_v17_test.dart`：收集箱时间格式化纯函数、末行padding不遮挡断言（widget test）、按钮防重/空态等。
- 只改上述文件；列表页可能引用到的 widget 新建在自己的 `lib/widgets/todo_*.dart`、`ledger_*.dart`。

### 4.6 polish-b（P1.4 家庭协作/相册/课表/AI 助手/趋势与预算）
- `family_hub_page.dart`：重复入口合并（聊天入口指向 `FamilyChatPage`，文件存在后）；任务/事件/相册分区更清晰；空态引导；长文本不溢出。
- `family_album_page.dart`：网格紧凑、卡片信息层级（标题/日期/作者）、图片加载失败占位、空态、大量图片性能（保持现有懒加载）。
- `schedule_page.dart`：今日/本周课程只显示本人课程（owner 过滤或既有 myCourses 语义确认不混入他人），无课空态可读，上课时间/地点对齐，接入作业截止提示（homework 列表存在时）。
- `ai_chat_page.dart`：空态/欢迎建议、长对话滚动、发送按钮防重复、错误提示可重试、输入不被刷新重置；不改后端 AI 逻辑。
- `trends_page.dart`：图表/预算空态与数据不足可读，金额格式，避免溢出；预算超支/剩余显示清晰。
- 每页补一个 v17 widget/纯函数测试；保留原有行为。

### 4.7 p13-app-a（作业 + 班次 页面与纯逻辑）
- `lib/utils/homework_model.dart`：作业模型/截止时间组合（due_date+due_time）、紧急度分组（已截止/今天/7 天内/以后/无期限）、状态中文；新 `HomeworkPage`：列表（按紧急度分组/状态筛选）、新建/编辑表单（title 必填、course 选择本人课程、due_date、due_time 可选 time picker、submit_status pending/submitted/graded、resource_url 校验 http/https、description）、标记提交/撤销（写 submit_status/submitted_at）、删除（走 `state.deleteItem('homework', id)`）；用 `state.upsertLocalResource('homework', {...})`。FAB 不遮挡末行。
- `lib/utils/shift_schedule.dart`：按模板展开区间内班次（周重复 cycle_days，start_time/end_time，跨日班次归属**起始日**一览、时段按分钟；例外：cancel 取消该日、override 替换时段、swap 备注+可选替代时段；cycle 内第 k 天 = (date - start_date).days % cycle_days）。新 `ShiftPage`：月/周视图 + 今日班次卡、模板新建/编辑（名称、开始/结束时间、是否跨日自动判断 end<=start、重复周期天数、起始日、颜色）、某天例外添加（取消/调整时间/换班备注）、删除。用 `state.upsertLocalResource('shift-templates'|'shift-exceptions', {...})`，`state.deleteItem(...)` 删除。
- 测试：`homework_model_test.dart`、`shift_schedule_test.dart`（跨日、cycle、取消、override、swap、区间边界）、`p13_pages_a_test.dart` 至少冒烟渲染 HomeworkPage/ShiftPage 空态。

### 4.8 p13-app-b（交接 + 核对 + 30 天固定开销）
- `api_client.dart`：新增 `createTaskHandoff(...)`、`respondTaskHandoff(id, action, expectedVersion)`（POST）、`getFixedCostsUpcoming({days=30})`、`getReconcileToday()`；解析 409 响应体保留 `error/row` 供页面使用（抛带 code/row 的异常或返回结构化结果，自行设计并测试）；沿用现有请求/超时/错误处理风格。
- 新 `HandoffsPage`：列表按状态（待接手/已接手/已完成/已拒绝/已撤回）分组；「发起交接」表单（任务标题、来源任务可从我的 todos 选择或手填 source_type/source_id、截止日期、备注、接手成员选择（排除自己））；收到的待接手项「接受/拒绝」；我发起的「撤回」；已接手项「完成」；操作带 expected_version，409 时提示并自动刷新列表；失败提示可见；处理走完 `state.syncResource('task-handoffs')`。重复待交接（服务端 409 duplicate）提示已存在。
- 新 `ReconcilePage`：调 `getReconcileToday()` + 合并 `state.outbox.entries`（读 outbox API：pending → system_retrying，failed → needs_me），纯函数置于 `lib/utils/reconcile_merge.dart`（合并/去重/计数/中文状态标签）；列表分区「需要我处理」与「系统重试中」；空态「今天没有需要核对的账」；下拉刷新。**净消费样例**写进纯函数测试：消费 300、退款 50、还信用卡 300 → 净消费 220（若该计算已存在于别处，则纯函数只做归类；归类逻辑须有测试）。
- 新 `FixedCostsPage`：调 `getFixedCostsUpcoming`，展示未来 N 天（默认 30，可切 14/30/60）固定开销时间线/列表（到期日、标题、金额、状态 预计/已扣/逾期待核对 三色），顶部汇总（预计合计/已扣合计/逾期笔数）；空态/失败重试。
- 测试：`reconcile_merge_test.dart`、`p13_pages_b_test.dart`（三页冒烟/状态渲染）。
