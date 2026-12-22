# LifeOS v1.9 财务闭环 · App 端（垫付 / 报销 / 核销）

> 范围：仅 App 端界面、服务封装与 widget 测试。服务端契约见 `docs/v18/server-finance.md`，接口由 `server/src/app.ts` 注册的 `registerV19FinanceRoutes` 提供。
> 代理：`finance-app`。未改 `app/lib/main.dart`、`app/lib/services/app_state.dart`、`pubspec.yaml`、`app/lib/theme/tokens.dart`、`server/`、`release/`；未新增第三方依赖（仅用已有 `http`）；未 git commit。

## 1. 文件清单

| 文件 | 类型 | 说明 |
| --- | --- | --- |
| `app/lib/services/finance_service.dart` | 新增 | 报销 API 客户端 + 模型 + 结构化异常 + 错误文案映射 |
| `app/lib/pages/reimbursements_page.dart` | 新增 | 列表页 `ReimbursementsPage`、新建/编辑表单 `ReimbursementFormPage`、详情页 `ReimbursementDetailPage`、到账底部弹层 `_SettleSheet`、金额/日期纯函数 |
| `app/test/reimburse_v18_test.dart` | 新增 | 31 个测试：纯函数 4 + `FinanceService` 契约 5 + widget 22（本地 `MockClient` 模拟服务端，含状态机/409/400/404） |
| `app/lib/pages/action_page.dart` | 小改（2 处） | ① 加 `import 'reimbursements_page.dart';`；② 记账 tab 的快捷入口区 `_buildLedgerShortcuts` 第三行加入 `OutlinedButton.icon`，`key: ValueKey('reimburse_entry')`，文案「报销 / 垫付」，点击 `Navigator.push` → `ReimbursementsPage(state: s)`。未重构该页，其余 diff 不是本代理的改动 |
| `docs/v18/finance-app.md` | 新增 | 本文件 |

### 接线点

- 入口位于 `app/lib/pages/action_page.dart` 的 `_buildLedgerShortcuts`（v1.8 财务闭环快捷入口第三行，约 678–686 行）：`ValueKey('reimburse_entry')`，`OutlinedButton.icon`，label 为 `Text('报销 / 垫付', style: TextStyle(fontSize: 12))`。
- `ReimbursementsPage` 自行创建 `FinanceService.fromState(widget.state)`（读取 `state.client.baseUrl / apiKey`），不需要在 `main.dart` 或 `AppState` 注册任何东西。
- 测试/嵌入方可注入 `service:`；`FinanceService.fromState(state, client: mockClient)` 可替换底层 `http.Client`。

## 2. `FinanceService`（`app/lib/services/finance_service.dart`）

```dart
final svc = FinanceService.fromState(state, client: mockClient); // 或 FinanceService(baseUrl:, apiKey:, client:, timeout:)
```

- 请求头：`Accept: application/json`、`Content-Type: application/json; charset=utf-8`、`X-API-Key: <state.client.apiKey>`（非空时）。默认超时 20s（`kFinanceTimeout`）。
- 成功响应（2xx）解析 JSON 并返回模型；204/空体返回 `{}`。
- 非 2xx：解析 `{error:{code,message}}`（也兼容旧式 `{error:'code',message}`），抛 `FinanceApiException(code, message, statusCode:, body:)`；`extra.remaining_cents` 可通过 `remainingCentsHint` 取到。
- 网络/超时/未配置：分别抛 `FinanceApiException(code: 'network_error' | 'timeout' | 'not_configured', statusCode: 0)`；非 JSON 响应抛 `bad_response`。不会向上抛 `SocketException`/`FormatException`。

| 方法 | HTTP | 请求要点 | 返回 |
| --- | --- | --- | --- |
| `list({String status = 'all', bool includeDeleted = false})` | `GET /api/reimbursements?status=&include_deleted=` | `status`：`all/open/partial/settled/written_off`（`open` 在服务端等价 open+partial）；`include_deleted=true` 仅显式需要时附带 | `ReimbursementListResult{items, count, summary, receivables}` |
| `create({required String title, required int expectedAmountCents, String? counterparty, String? dueDate, String? note, String? sourceTxnId, String? attachmentUrl})` | `POST /api/reimbursements` | 只传分（`expected_amount_cents`），不传 `*_amount` 元派生字段；可选字段为空/空白时不传 | `Reimbursement`（201） |
| `get(String id)` | `GET /api/reimbursements/:id` | id 做 `Uri.encodeComponent` | `Reimbursement` |
| `update(String id, {String? title, int? expectedAmountCents, String? counterparty, String? dueDate, String? note, String? attachmentUrl})` | `PATCH /api/reimbursements/:id` | 仅传非 null 字段；`counterparty/dueDate/note` 传空串表示清空；`expectedAmountCents` 仅在未结算/未核销时可改，否则服务端 409 `reimbursement_locked` | `Reimbursement` |
| `remove(String id)` | `DELETE /api/reimbursements/:id` | 软删除；有到账记录 → 409 `reimbursement_has_settlements` | `void`（响应 `deleted:false` 视为失败） |
| `settle(String id, {required int amountCents, String? txnId, String? settledAt})` | `POST /api/reimbursements/:id/settle` | `amount_cents` 必传；`txn_id`、`settled_at` 非空才传；超剩余 → 400 `amount_exceeds_remaining` | `Reimbursement`（更新后的 view） |
| `writeOff(String id, {int? amountCents})` | `POST /api/reimbursements/:id/write-off` | `amount_cents` 缺省 = 全额核销剩余；服务端只支持全额，否则 400 `amount_must_equal_remaining` | `Reimbursement` |

### 模型

- `Reimbursement`：`id, title, counterparty, dueDate, note, attachmentUrl, sourceTxnId, sourceTxn(Map?), expectedAmountCents, settledAmountCents, writtenOffCents, remainingCents, status, expectedAmount, settledAmount, writtenOffAmount, remainingAmount, createdAt, updatedAt, deletedAt, settlements(List<ReimbursementSettlement>)`；便捷 getter：`isOpen/isPartial/isSettled/isWrittenOff/isActive/isAmountLocked`（`isActive` = open 或 partial；`isAmountLocked` = 非 open 或已有到账记录或已到账 > 0）、`progress`（(已到账+已核销)/预计，clamp 0..1，`expectedAmountCents <= 0` 时为 0）、`toJson()`。逾期判断由页面纯函数 `isReimbOverdue(Reimbursement r, {DateTime? now})` 负责。
- `ReimbursementSettlement`：`id, reimbursementId, txnId(String?), amountCents, amount, settledAt` + `fromJson/toJson`。
- `ReimbursementSummary`：`all, open, partial, settled, writtenOff, outstanding, receivableTotalCents, receivableTotal`；派生 `pendingCount`(= open + partial)；静态 `ReimbursementSummary.empty`（未重写 `==`，测试中按字段断言）。
- `ReimbursementListResult`：`items, count, summary, receivables`（三者来自响应同名字段；`summary` 缺省回退 `empty`，`receivables` 缺省回退 `summary`）。

### 错误文案

- `financeErrorText(Object error, {String? fallback})`：`FinanceApiException` 优先返回服务端 `message`；无 message 时按 `code` 映射中文（`reimbursement_not_found`/`txn_not_found`/`source_txn_not_found` → 记录不存在或已被删除；`reimbursement_has_settlements` → 「已有到账记录，请改为核销剩余」；`reimbursement_locked` → 已发生结算或核销，不能修改预计金额；`reimbursement_settled` / `reimbursement_written_off` / `reimbursement_state_changed` / `amount_exceeds_remaining` / `amount_must_equal_remaining` / `invalid_amount` / `invalid_due_date` / `txn_not_income` / `invalid_query|invalid_body|invalid_id` 等）；兜底按状态码（409/404/400/5xx）。也兼容 `ApiException`。
- 特例：`code == 'reimbursement_has_settlements'`（删除 409）**固定**展示产品指定文案「已有到账记录，请改为核销剩余」，覆盖服务端长文案。其余 400/404/409 均原样展示服务端 `message`（如 400 超剩余的「结算金额超过剩余应收：…」），不崩溃。

### 元 ↔ 分（UI 层，`reimbursements_page.dart`）

- `parseYuanToCents(String raw, {bool allowZero = false}) → MoneyParseResult{cents?, error?}`：去空白；只接受 `^[0-9]+(\.[0-9]+)?$`；最多两位小数；用 `(double * 100).round()`；结果必须 `> 0` 且 `≤ kMaxReimbursementCents`（`100000000000` 分 = 10 亿元）；错误文案：「请输入金额」/「金额必须大于 0」/「金额格式不正确，请输入数字（如 12.50）」/「金额最多保留两位小数」/「金额超出上限（最多 10 亿元）」。
- `formatCents(int cents)` → `¥123.45`（千分位、负号前置）；`formatYuan(double)`；`centsToInput(int)` → `"123.45"`（回填输入框）；`parseYmd/formatYmd` 严格 `YYYY-MM-DD`。
- 请求只发分（整数），从不发 `*_amount` 元派生字段。

## 3. 页面行为（`app/lib/pages/reimbursements_page.dart`）

### 列表页 `ReimbursementsPage({super.key, required AppState state, FinanceService? service})`

- AppBar 标题「报销 / 垫付」；`RefreshIndicator` + `ListView(key: reimb_list, physics: AlwaysScrollableScrollPhysics)` 支持下拉刷新（重新 `GET`，保留旧数据直到新数据返回）。
- 顶部汇总卡：待报销应收总额 `formatCents(summary.receivableTotalCents)`（主视觉），各状态笔数：全部 `all`、待报销 `pendingCount`（open+partial）、已结清 `settled`、已核销 `writtenOff`。汇总始终为全局口径（筛选时不清零）。
- 状态筛选 `ChoiceChip`：`all` 全部 / `open` 待报销 / `settled` 已结清 / `written_off` 已核销；切换时重新 `list(status: value)`（`open` 即 open+partial）。
- 首次加载显示 `reimb_loading`；空列表显示「还没有报销单」（`reimb_empty`）；首屏失败显示 `_ErrorState`（`reimb_error` + `reimb_retry` 重试）；**已有数据时刷新失败**：保留旧列表 + 顶部内联 `_InlineErrorBanner`（`reimb_error` + `reimb_retry`，重试走内联 `_load()`）+ SnackBar「刷新失败：…」。
- 卡片（`ValueKey('reimb_item_<id>')`）显示：标题、对方/单位、状态徽标、剩余应收（高亮 `reimb_remaining_<id>`）、已到账 `reimb_settled_<id>` / 已核销 `reimb_written_off_<id>` 与进度条、到期日 `reimb_due_<id>`（逾期时加 `reimb_overdue_<id>` 提示）、备注（有则显示）；点击进详情。
- FAB `reimb_add`「新建报销」→ `ReimbursementFormPage`；成功后返回列表：自动切回「全部」（若当前筛选是 settled/written_off）、重新加载、SnackBar「已新建报销单「标题」」。

### 新建 / 编辑表单 `ReimbursementFormPage({required state, service?, existing?})`

- AppBar「新建报销」/「编辑报销」。字段与 key：标题 `reimb_form_title`（必填）、金额元 `reimb_form_amount`（必填）、对方 `reimb_form_counterparty`、到期日 `reimb_form_due_date`（打开 `showDatePicker`，`firstDate 2000-01-01`、`lastDate 2100-12-31`；`reimb_form_due_clear` 清空）、备注 `reimb_form_note`、关联垫付交易下拉 `reimb_form_source_txn`（新建可选，选项来自 `eligibleReimburseExpenseTxns(state)`：`state.transactions` 中本人（`owner/created_by` 匹配 `state.currentMember['id']`）、`type == 'expense'`、已确认（`confirm_status == 'confirmed'`，缺省视为已确认）、未删除；标签含分类/金额/日期；「不关联」可清空）。编辑时来源交易只读（`reimb_form_source_readonly`），不改 `source_txn_id`。
- 校验：标题空 → 内联（`reimb_form_title_error`「请输入标题」，输入即清除）；金额非法 → `reimb_form_amount_error`（文案同上）；校验失败**不发请求**。
- 提交 key `reimb_form_submit`；提交中禁用防重复；失败在 `reimb_form_error` 内联展示 `financeErrorText`（服务端 message），停留表单不崩溃。
- 编辑时金额锁定：`_amountLocked` 为真（原单非 open、已有到账记录或已到账 > 0）时金额输入禁用，显示 `reimb_form_amount_locked_hint`（内含 `reimb_edit_locked_hint`：「已发生到账或核销：预计金额不可修改，仍可修改标题、对方、到期日与备注。」），且 PATCH **不提交** `expected_amount_cents`；服务端若仍返回 409 `reimbursement_locked`，展示其 message；可重试。编辑保存传 `counterparty/dueDate/note` 空串以清空字段。保存成功 `Navigator.pop(saved)`，详情更新并通知列表刷新。

### 详情 `ReimbursementDetailPage({required initial, required state, service?, onChanged?})`

- AppBar「报销详情」+ 刷新按钮 `reimb_detail_refresh`（`GET` 详情；成功后回调 `onChanged` 让列表也重新加载）。
- Hero 区：标题 `reimb_detail_title`、状态徽标 `reimb_detail_badge`、剩余应收 `reimb_detail_remaining`、预计 `reimb_detail_expected` / 已到账 `reimb_detail_settled` / 已核销 `reimb_detail_written_off`，进度条与逾期提示。
- 信息卡 `reimb_detail_info`：对方 `reimb_detail_counterparty`、到期日 `reimb_detail_due`、状态 `reimb_detail_status`、备注 `reimb_detail_note`（空显示占位）、附件 `reimb_detail_attachment`、创建/更新时间 `reimb_detail_created_at`/`reimb_detail_updated_at`、ID `reimb_detail_id`。
- 来源交易摘要 `reimb_detail_source_txn`（`reimb_detail_source`；无来源显示 `reimb_detail_source_none`「未关联垫付交易」）；到账记录 `reimb_detail_settlements`：条数 `reimb_settlement_count`，空态 `reimb_settlements_empty`，每条 `ValueKey('reimb_settlement_<id>')` 显示时间、金额、关联到账交易（在 `state.transactions` 里按 `txn_id` 找收入交易展示标题/分类，找不到回退显示 `txnId`）。
- 操作按钮（`_canAct = !_busy && isActive && remainingCents > 0`，busy 或已结清/已核销时禁用）：`reimb_edit` 编辑、`reimb_delete` 删除、`reimb_settle` 记到账、`reimb_writeoff` 核销剩余。
- 编辑：进表单，保存后详情更新 + SnackBar「已保存修改」。
- 删除：二次确认对话框（文案 `reimb_delete_message`，确认 `reimb_confirm_ok` / 取消 `reimb_confirm_cancel`）；确认后 `DELETE`，成功 SnackBar「已删除报销单」并返回列表；失败（含 409 `reimbursement_has_settlements` →「已有到账记录，请改为核销剩余」）在详情顶部横幅 `reimb_detail_error_banner`（文字 `reimb_detail_error`）+ SnackBar 展示，停留详情不崩溃、按钮恢复可用、旧数据保留。
- 记到账：底部弹层 `reimb_settle_sheet`（`showModalBottomSheet`），提示 `reimb_settle_hint`（标题 · 剩余应收）；金额 `reimb_settle_amount` 默认剩余全额（`centsToInput`），日期 `reimb_settle_date` 默认今天 `YYYY-MM-DD`，可点 `reimb_settle_date_pick` 打开日期选择器；关联收入交易下拉 `reimb_settle_txn`（`eligibleReimburseIncomeTxns(state)`：本人已确认收入，未删除；可留空「不关联」）。内联错误 `reimb_settle_amount_error` / `reimb_settle_date_error`；提交 key `reimb_settle_submit`。`settledAt` 取本地中午 12 点转 UTC 的 ISO 串，避免跨时区挪日。请求 `amount_cents`（分）、可选 `txn_id` / `settled_at`。服务端 400（超剩余等）/404/409 错误展示在 `reimb_settle_error`，**不关闭弹层**、不改数据，可修正后重试；成功关闭弹层，详情刷新 + SnackBar「已记录到账 ¥x」。
- 核销剩余：二次确认 `showDialog`（说明 `reimb_writeoff_message`：「核销后，剩余 ¥x 将转为你个人承担（不再计入待报销应收，也不可撤销）。」，`reimb_writeoff_confirm` / `reimb_writeoff_cancel`）；取消不发请求；确认 `POST write-off`（全额，不传 `amount_cents`），成功 SnackBar「已核销剩余 ¥x，转为个人承担」，状态变已核销、剩余清零、操作按钮禁用；409（如 `reimbursement_state_changed`/`reimbursement_settled`/`reimbursement_written_off`）展示服务端 message（横幅 + SnackBar），不崩溃、保持旧视图，可点 `reimb_detail_refresh` 拉取真实状态。
- 详情刷新失败（如 404）：保留旧数据，`reimb_detail_error_banner`/`reimb_detail_error` 展示服务端 message，不崩溃。

## 4. Key 清单（`reimbursements_page.dart` 内）

固定 Key（`Key('…')`）：

| 区域 | Key |
| --- | --- |
| 列表 | `reimb_add`、`reimb_list`、`reimb_summary`、`reimb_receivable_total`、`reimb_count_all`、`reimb_count_pending`、`reimb_count_settled`、`reimb_count_written_off`、`reimb_status_all`、`reimb_status_open`、`reimb_status_settled`、`reimb_status_written_off`、`reimb_loading`、`reimb_empty`、`reimb_error`、`reimb_retry` |
| 表单 | `reimb_form_title`、`reimb_form_title_error`、`reimb_form_amount`、`reimb_form_amount_error`、`reimb_form_amount_locked_hint`、`reimb_edit_locked_hint`、`reimb_form_counterparty`、`reimb_form_due_date`、`reimb_form_due_clear`、`reimb_form_note`、`reimb_form_source_txn`、`reimb_form_source_readonly`、`reimb_form_error`、`reimb_form_submit` |
| 详情 | `reimb_detail_refresh`、`reimb_detail_list`、`reimb_detail_title`、`reimb_detail_badge`、`reimb_detail_remaining`、`reimb_detail_expected`、`reimb_detail_settled`、`reimb_detail_written_off`、`reimb_detail_error_banner`、`reimb_detail_error`、`reimb_detail_info`、`reimb_detail_counterparty`、`reimb_detail_due`、`reimb_detail_status`、`reimb_detail_note`、`reimb_detail_attachment`、`reimb_detail_created_at`、`reimb_detail_updated_at`、`reimb_detail_id`、`reimb_detail_source_txn`、`reimb_detail_source`、`reimb_detail_source_none`、`reimb_detail_settlements`、`reimb_settlement_count`、`reimb_settlements_empty`、`reimb_edit`、`reimb_delete`、`reimb_settle`、`reimb_writeoff` |
| 确认对话框 | `reimb_delete_message`、`reimb_confirm_ok`、`reimb_confirm_cancel`、`reimb_writeoff_message`、`reimb_writeoff_confirm`、`reimb_writeoff_cancel` |
| 记到账弹层 | `reimb_settle_sheet`、`reimb_settle_hint`、`reimb_settle_amount`、`reimb_settle_amount_error`、`reimb_settle_date`、`reimb_settle_date_pick`、`reimb_settle_date_error`、`reimb_settle_txn`、`reimb_settle_error`、`reimb_settle_submit` |

随数据变化的 `ValueKey`：`reimb_item_<id>`、`reimb_badge_<id>`、`reimb_remaining_<id>`、`reimb_settled_<id>`、`reimb_written_off_<id>`、`reimb_due_<id>`、`reimb_overdue_<id>`、`reimb_settlement_<settlementId>`。

`action_page.dart`：入口 `ValueKey('reimburse_entry')`（本代理新增，记账 tab 快捷入口区）。

## 5. 测试

命令（在 `D:\AI AL\lifeos\app` 下）：

```powershell
flutter analyze --no-pub lib/services/finance_service.dart lib/pages/reimbursements_page.dart lib/pages/action_page.dart test/reimburse_v18_test.dart
flutter test --no-pub test/reimburse_v18_test.dart
flutter test --no-pub test/action_v17_test.dart
```

结果（2026-12-21 00:03 复跑）：

- `analyze`：**0 error / 0 warning**；仅 2 个 `info`，均为 `lib/pages/action_page.dart` 既有问题（`:2` deprecated_member_use、`:1440` use_null_aware_elements），非本代理引入；`finance_service.dart`、`reimbursements_page.dart`、`reimburse_v18_test.dart` 零 issue（`reimbursements_page.dart` 与仓库其余页面一致，对 `flutter/material.dart` 的迁移提示加了 `// ignore: deprecated_member_use`，同 `global_search_page.dart:14` 写法）。exit code 1 仅因这 2 条既有 info。
- `flutter test --no-pub test/reimburse_v18_test.dart`：**31/31 All tests passed**（约 6s）。
- `flutter test --no-pub test/action_v17_test.dart`：**18/18 All tests passed**（约 3s）；入口未引入重复文案/计数冲突。

### 测试覆盖（`reimburse_v18_test.dart`，文件内自带 `_Backend`：`MockClient` + 服务端状态机）

- 纯函数（4）：`(元*100).round` 123.45→12345 等；非法输入拦截（空、负、非数字、>2 位小数、0、超 1e11 分）；`formatCents/formatYuan/centsToInput`；`parseYmd/formatYmd`。
- `FinanceService` 契约（5）：`X-API-Key`/`Accept` 头与 `status` 查询参数；解析 `items/summary/receivables`；缺省 `status=all`、空列表空 summary；`{error:{code,message}}` → `FinanceApiException` 且 `reimbursement_has_settlements` 固定文案；旧式包络 + 400 原文保留；网络异常/超时 → `network_error`/`timeout` 不抛原始异常。
- 列表（6）：渲染汇总/笔数/卡片字段/徽标/逾期/备注/进度；状态筛选（chips → 对应请求、汇总仍全局）；下拉刷新（重新 GET、新数据、汇总更新）；空态；首屏 500 错误 + 重试恢复；有数据时刷新失败保留旧列表 + 内联错误横幅 + 重试。
- 新建（3）：校验非法金额/空标题内联提示且不发写请求，修正后 123.45 → `expected_amount_cents: 12345` + 对方/到期日/备注/来源交易 → 刷新列表 + SnackBar；只填必填时可选字段不传；服务端 400 停留表单展示 message。
- 详情与记到账（4）：全部字段/来源摘要/空到账记录；弹层默认剩余与今日、收入下拉过滤、body 断言 `amount_cents`/`txn_id`/`settled_at`、部分到账保持 partial；金额/日期非法不发请求、超剩余 400 原文展示且表单不关数据不变、修正后成功；409 状态错误展示 message 不崩溃、重试成功变已结清；日期选择器改日期、关联不存在收入交易 404 展示 message。
- 核销（2）：确认文案含「剩余 ¥x 将转为你个人承担」、取消不发请求、确认 POST write-off 后状态已核销/剩余清零/按钮禁用；409 展示服务端 message、不崩溃、保持旧状态，AppBar 刷新后恢复真实状态（已结清、按钮禁用）。
- 删除（2）：二次确认取消不发请求；确认 DELETE 返回列表 + 刷新 + SnackBar；409 展示指定文案「已有到账记录，请改为核销剩余」（覆盖服务端长文案）且停留详情可继续核销。
- 编辑（3）：无结算 open 单可改标题/金额/对方/到期日/备注，PATCH 带 `expected_amount_cents`；已有到账时金额只读并提示、不提交金额，仍可改标题/备注，PATCH 409 `reimbursement_locked` 展示后重试成功；已核销金额只读仍可改备注，保存 400 内联展示服务端 message。
- 边缘容错（2）：无来源交易/无备注/无到期日占位、账本找不到收入交易回退显示 `txnId`；详情刷新 404 保留旧数据 + 内联 message。

测试环境注意事项（后续维护者）：widget 测试 view 为 900×1800（dpr 1），`RefreshIndicator` 需下拉超过 `viewport*0.25*1.5 ≈ 654px` 才 arm，故测试用 `_pullToRefresh` 慢速下拉 800px，而非 `tester.fling(…, 400)`；`showDatePicker` 确认按钮为英文 `OK`（MaterialApp 未装中文 localizations）；`_text(tester, key)` 兼容 key 落在 `Padding`/`Container` 包装上（取子树第一个 `Text`）。

## 6. 已知限制

- **真机未测**：仅在 Flutter test（`MockClient` 模拟服务端）与 `flutter analyze` 下验证，未在真机/模拟器连真实服务端回归；未做视觉截图走查（依赖 tokens 的 `kPageBackgroundOf/kCardColorOf/kCardShadowOf/kGapPage/kRadius*` 等，暗色主题按 colorScheme 适配，未逐项截图核对）。
- **报表口径**：报销对月度报表/消费口径/待报销应收的影响目前只在服务端计算与展示；App 端仅展示报销单自身列表/汇总/详情，不改动记账页既有汇总与 `state.transactions` 数据（到账时服务端可能生成/关联收入交易，App 端列表/账本刷新由既有 `AppState` 负责，不在本模块内触发强制全量刷新）。
- **来源/到账交易下拉只读本地已加载数据**：`eligibleReimburseExpenseTxns` / `eligibleReimburseIncomeTxns` 过滤 `state.transactions`（本人、已确认、未删除、方向匹配），不额外分页拉取；账本尚未加载或交易不在当前列表时选不到，到账记录回退显示 `txnId`。
- **编辑范围**：来源交易不可改（只读展示）；附件 `attachment_url` 仅详情只读展示，表单不支持上传/修改；已发生到账/核销后金额只读（`isAmountLocked`）。
- **核销只支持全额剩余**：写死 `writeOff(id)` 不传 `amount_cents`；部分核销会被服务端 400 拒绝（按服务端当前契约）。
- **列表默认不含已删除**：`includeDeleted` 默认 false；未做「回收站里的报销单」入口。
- **无离线/本地缓存、无重试队列**：错误时按上文展示并提供重试按钮；写操作不做自动重试，幂等由服务端负责；删除为服务端软删。
- **日期本地化**：`showDatePicker` 文案随 App 的 localization 配置，测试环境默认英文；日期在本地午夜/中午处理以规避时区偏移，`settledAt` 固定本地 12:00 转 UTC。
- **`ReimbursementSummary` 未实现值相等**：比较请逐字段断言（或后续补 `==`/`hashCode`）。
- `action_page.dart` 的 2 条既有 analyzer info 未处理（不属本代理改动范围，避免扩大 diff）。
