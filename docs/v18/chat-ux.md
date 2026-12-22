# chat-ux — v1.8 §2.5D AI 对话修复交付报告

> 范围：标准左侧会话抽屉 + 右侧提问定位目录 + 每次进入/切换/发送后精准贴底 + `contextReportId` 透传到 `POST /api/ai/chat`。
> 未执行 git commit。

## 1. 交付文件

| 文件 | 状态 | 说明 |
| --- | --- | --- |
| `app/lib/pages/ai_chat_page.dart` | 修改 | 底部锁定滚动、drawer/endDrawer 接入、`contextReportId` 参数与发送透传、目录定位回调 |
| `app/lib/widgets/chat/chat_session_drawer.dart` | 新增 | 左侧会话抽屉 + 分组/搜索/重命名/置顶/删除/底部入口 + 纯逻辑辅助函数 |
| `app/lib/widgets/chat/chat_outline_panel.dart` | 新增 | 右侧提问目录 `ChatOutlinePanel` + `aiChatOutlineEntries` + `ChatOutlineEntry` |
| `app/lib/services/api_client.dart` | 增量（scope 外，已登记 patch） | `streamAiChat` 新增可选 `contextReportId`（+3 行） |
| `app/test/ai_chat_scroll_test.dart` | 新增 | 滚动定位 9 例 |
| `app/test/ai_chat_drawer_v18_test.dart` | 新增 | 抽屉/目录/context_report_id 9 例 |
| `app/test/ai_chat_v17_test.dart`、`chat_redesign_test.dart`、`ai_assistant_test.dart` | 最小更新 | 仅三个测试替身 `streamAiChat` 补一个可选参数并记录 `context_report_id`，断言未改 |
| `docs/v18/patch-requests/chat-ux.md` | 新增 | `api_client.dart` 精确 diff 与测试替身说明（供 lead 汇总） |

未新增 pubspec 依赖；未改 `main.dart`、`tokens.dart`、`profile_page.dart`、`chat_composer.dart`（麦克风/语音未触碰）、`chat_history_sheet.dart`（旧类与旧入口原样保留）、`chat_stage_bar.dart`、`server/`。

## 2. 滚动定位修复（必达项）

**不变量**：进入 `AiChatPage`、`_loadLocalCache()` 恢复消息、`_openConversation()` 切换会话、`_startNewConversation()` 新建、发送新消息、刷新/重试后，消息列表停在最新一条；其后图片解码、Markdown 重排、阶段条出现、视口尺寸变化（键盘/旋转）仍保持贴底；只有用户主动上滑才停止跟随并按 v1.7 既有方式提示「有新内容」。

**方案选择**：没有改成 `reverse: true`。旧测试（`ai_chat_v17_test.dart`、`chat_redesign_test.dart`）按正序 `ListView` + `ScrollController` 偏移断言，`reverse` 会反转偏移语义并牵动大量旧断言；改用**非反向懒加载列表 + 基于 `maxScrollExtent` 的底部锁定循环**，对正序/反向列表都成立（`maxScrollExtent` 永远是"最新端"）。

关键实现（`ai_chat_page.dart`）：

- `_scrollToBottom()`（L792）：恢复 `_followAutoScroll = true`、`_bottomLockFrames = 0`、`_bottomLockEpoch++`，立即帧末贴底一次并启动锁定循环。
- `_ensureBottomLocked()`（L821）/`_keepBottomLoopAlive()`（L858）：每帧校验 `maxScrollExtent - pixels`，有偏差就 `jumpTo(max)`；连续 `kAiChatBottomStableFrames = 3` 帧不再移动才停；epoch 变化时按最新批次重启；控制器未挂载时最多重试 `kAiChatBottomAttachRetryFrames = 6` 帧。
- `_onScrollMetricsNotification()`（L866）：包在消息列表外层 `NotificationListener<ScrollMetricsNotification>`，只处理 `depth == 0` 的消息列表指标；内容/视口尺寸变化（图片、Markdown、阶段条、键盘）时在跟随模式下重置锁定循环。
- `_onScrollChanged()`（L888）：仅当 `userScrollDirection != idle` 且已离开底部（`max - pixels > 80`）才放弃跟随并让旧批次失效；程序化 `jumpTo` 不会误判。
- `_maybeAutoScroll()`（L878）：流式追加时——跟随中则在帧末 `_pinBottomOnce()`；已上滑则只置 `_showJumpToBottom = true`（v1.7 既有行为：纯上滑而无新内容时不显示浮钮，有新内容才提示）。
- `_jumpToBottom()`（L907）：`ai-jump-bottom` 浮钮，先 `animateTo(max)`，结束后再校正一次并重启锁定。
- 调用点：`_loadLocalCache()` 恢复消息后 `_scrollToBottom()`（L522）；`_openConversation()` 设 `_followAutoScroll = true` 并 `_scrollToBottom()`（L681/L685）；新建会话 L709/L771；发送/流式阶段 L1149、L1158、L1216、L1268 的 `_maybeAutoScroll()`。
- 新常量（L34–38）：`kAiChatBottomStableFrames = 3`、`kAiChatBottomAttachRetryFrames = 6`、`kAiChatJumpAttempts = 10`。
- 列表：`ListView` 保留 `key: ValueKey('ai-chat-message-list')`（L2739），外层 `NotificationListener<ScrollMetricsNotification>`。

## 3. 标准左侧会话抽屉

`Scaffold.drawer: ChatSessionDrawer(...)`（L2575）；AppBar 左上汉堡按钮 `ValueKey('ai-chat-menu-btn')`（L2600）调用 `Scaffold.of(ctx).openDrawer()`；`Scaffold` 自带左边缘右滑手势。旧 `ai-chat-history`（`ChatHistorySheet`）与 `ai-chat-new`、`ai-chat-refresh`、`ai-chat-chat-settings` 按钮保留，旧测试兼容。

`chat_session_drawer.dart` 内容：

- 根 `ListView`/容器 key `ai-session-drawer`；顶部「+ 新建对话」`ai-chat-new-session`；搜索框 `ai-drawer-search`（含清空按钮 `ai-drawer-search-clear`）；列表 `ai-drawer-list`，空态 `ai-drawer-empty`。
- 分组函数（纯逻辑，可单测）：`aiChatSessionGroupKey` / `aiChatSessionGroupTitle` / `aiChatConversationGroup` / `aiChatGroupConversations`，枚举 `ChatSessionGroup`、`ChatSessionSection`。规则：置顶优先进入「置顶」组（按本地 pinned 列表顺序）；其余按与当前时刻的自然日差值——`diff <= 0` →「今天」、`<= 7 天` →「最近 7 天」、否则 →「更早」；时间取 `updated_at` 毫秒戳或 `last_message_at`，缺失/非法归入「更早」；空组不显示。
- 搜索/排序：复用 `chat_format.dart` 的 `aiChatSortAndFilterConversations`（标题/摘要大小写不敏感过滤、本地标题覆盖 `ai_conv_local_titles`、置顶 `ai_conv_pinned`）；置顶项保持 pinned 顺序，其余保持服务端返回顺序（最近活跃倒序由服务端保证）。
- 会话项 `ai-drawer-item-<id>`：点击 → 先关抽屉再 `onOpen(id)`；长按或右侧「⋮」`ai-drawer-menu-<id>` → 菜单 `ai-drawer-menu-rename/pin/delete`（另有一组 `ai-drawer-action-*` key 供直接操作），分别回调页面现有的 `_renameConversationLocal` / `_togglePinnedLocal` / `_deleteConversationLocal`，持久化 key 与旧 `ChatHistorySheet` 一致（`ai_conv_local_titles` / `ai_conv_pinned`）。
- 重命名弹窗抽成自持控制器的 `_RenameConversationDialog`（`ai-history-rename-field` 预填且全选、`ai-history-rename-save`）；修掉了"在 `await showDialog` 返回后立刻 dispose 控制器、退场动画期间 TextField 仍重建"导致的 `A TextEditingController was used after being disposed`。删除确认 `ai-history-delete-confirm`。
- 底部快捷入口：`ai-drawer-persona`「AI 人设与记忆」→ `_openPersonaSettings()`（`Navigator.push` 到 `PersonaSettingsPage`）；`ai-drawer-model-settings`「模型与联网开关」→ `_showChatSettingsSheet()`（现有 `ChatSettingsSheet` 底部弹窗）。`didUpdateWidget` 时若 `currentConversationId` 变化会同步高亮/置顶状态。
- 复用现有会话管理：抽屉只负责 UI 与本地过滤/排序，状态写入仍走页面已有方法；`busy: _sending || _batching` 时新建/切换禁用。

## 4. 右侧提问目录

- `aiChatOutlineEntries(messages)` 从**用户消息**构建 `ChatOutlineEntry(messageIndex, ordinal, title, ...)`：`#1 …`、`#2 …`，按原文截断（默认 `kAiChatOutlineMaxTitleChars = 26`，空白折叠）。`messageIndex` 是 `_messages` 中的真实消息下标，不是"第几个用户提问"。
- 入口阈值 `kAiChatOutlineMinUserMessages = 4`（**> 3 条用户消息**）：`build()` 中 `showOutline = outlineEntries.length >= 4`；不满足时 AppBar 不渲染 `ai-chat-outline-btn`、`endDrawer: null`、`_openOutline()` 直接返回。
- 入口 `ValueKey('ai-chat-outline-btn')`（tooltip「定位目录」，`Icons.toc_rounded`）→ `_openOutline()` 打开 `Scaffold.endDrawer`（右边缘左滑也可呼出）。
- `ChatOutlinePanel`：根 `ai-outline-panel`，标题与提问数；列表 `ai-outline-list`，每项 `ai-outline-item-<messageIndex>`；点击 → `_jumpToMessage(messageIndex)`；底部按钮「直达顶部」`ai-outline-top` → `_jumpToTop()`、「直达最新」`ai-outline-latest` → `_jumpToLatest()`；关闭 `ai-outline-close`。
- 定位实现 `_jumpToMessage()`（L967）：用户消息按用户提问序号挂 `GlobalKey`（`_userMessageKeys`，`_messages` 每次重建时同步）；定位时暂停贴底跟随、使旧锁定批次失效、关闭目录；循环至多 `kAiChatJumpAttempts = 10` 次：目标已构建且有 `currentContext` → `Scrollable.ensureVisible(ctx, alignment: 0.04, duration: 240ms, curve: easeOutCubic)`；尚未构建（懒加载列表视口外）→ 按 `messageIndex / messages.length * maxScrollExtent` 估算 `jumpTo` 并 `await endOfFrame` 后重试。`ensureVisible` 的偏移换算交给 `Scrollable`，对正序/反向列表都成立。
- `_jumpToTop()` 暂停跟随并 `animateTo(minScrollExtent)`；`_jumpToLatest()` 重新 `_scrollToBottom()` 并恢复跟随。目录定位/直达顶部后不会因图片排版或流式内容被拽回底部；发送新消息、点「直达最新 / 回到底部」即恢复跟随。

## 5. `context_report_id` 透传

- `AiChatPage` 新增可选构造参数 `final String? contextReportId`（L360，ctor L366），既有调用方不传即 `null`，行为不变。
- `_sendMessage` 调 `widget.state.client.streamAiChat(..., contextReportId: widget.contextReportId)`（L1119）。未走 `AppState` 包装（`AppState` 没有 `streamAiChat` 包装方法，页面本来就直接调用 `client.streamAiChat`），因此 **`app_state.dart` 未改**。
- `app/lib/services/api_client.dart` `LifeOsApiClient.streamAiChat` 增 `String? contextReportId`，body 中仅当非 null 且 trim 非空时写入 `'context_report_id': contextReportId.trim()`；否则键不出现，旧服务端/旧调用完全兼容。精确 diff 见 `docs/v18/patch-requests/chat-ux.md`（同目录已落盘）。
- 测试替身（`ai_chat_v17_test.dart`、`chat_redesign_test.dart`、`ai_assistant_test.dart` 的三个 `_FakeApi/streamAiChat`）只补同名可选参数并在 `chatCalls` 记录 `context_report_id`，不改任何断言。
- 服务端归属校验/facts 注入由 server-ai 代理负责，前端只保证字段进请求体（`ai_chat_drawer_v18_test.dart` 用真实 `LifeOsApiClient + MockClient` 抓包验证）。

## 6. 验证结果

### 6.1 静态分析

`flutter analyze --no-pub lib/pages/ai_chat_page.dart lib/widgets/chat test/ai_chat_scroll_test.dart test/ai_chat_drawer_v18_test.dart` → `17 issues found`，**全部为 `info`，无 error / warning**：

- `deprecated_member_use`：`package:flutter/material.dart is deprecated ... Use package:material_ui/material_ui.dart`——全仓库既有写法（既有 `chat_*.dart`、`ai_chat_page.dart` 同样如此），未在本任务中批量改 import；
- `curly_braces_in_flow_control_structures` ×5：`ai_chat_page.dart` 既有代码风格提示；
- 新增文件已清零自身可避免的 info（原 `use_null_aware_elements` 已改为 `'last_at': ?lastAt`）。

### 6.2 测试（`flutter test --no-pub`，2026-12-20 运行）

一次合并运行：`ai_chat_images_test.dart`、`ai_chat_v17_test.dart`、`chat_redesign_test.dart`、`ai_chat_scroll_test.dart`、`ai_chat_drawer_v18_test.dart`、`ai_assistant_test.dart`、`family_chat_v17_test.dart`、`family_chat_media_v17_test.dart` → **`+91: All tests passed!`**。

新增用例：

`test/ai_chat_scroll_test.dart`（+9）
1. 缓存 14 轮长历史（含长 Markdown 回复）打开 → 贴底且最后一条可见；退出重进仍贴底（对比 scroll offset 与 maxScrollExtent，并校验最后一条 Rect 在视口内）。
2. 无缓存、仅有服务端会话列表 → 自动打开最近活跃会话并贴底，且显示目录入口。
3. 切换会话（长 → 短 → 长）每次都在底部。
4. 视口 430x900 → 430x620 → 430x900 变化后仍在底部。
5. 流式长回复逐块追加全程贴底。
6. 用户上滑不被抢回；新内容到达时位置不动、maxScrollExtent 增大、出现 `ai-jump-bottom` 提示「有新内容 · 回到底部」；点击后贴底并恢复跟随（后续 delta 继续贴底）。
7. ≤3 条用户消息时不显示 `ai-chat-outline-btn`。
8. 6 轮提问：显示目录；点击 `#1` 后该条用户消息 Rect 可见（懒构建长列表下先估算跳转再 ensureVisible）；「直达最新」回到底部；「直达顶部」后滚到 minScrollExtent。
9. 目录定位后发送新消息 → 重新贴底跟随并停在最新一条。

`test/ai_chat_drawer_v18_test.dart`（+9）
- 纯逻辑 2 例：分组成员判定与标题（置顶优先、今天/最近 7 天/更早、`updated_at` 毫秒戳与 `last_message_at`、空组省略）；搜索大小写不敏感过滤、本地标题覆盖、置顶顺序保持、无匹配空态。
- widget 4 例：抽屉分组展示 + 搜索 + 清空 + 底部「AI 人设与记忆」打开 `PersonaSettingsPage`、「模型与联网开关」打开现有设置弹窗；新建对话后发消息 `conversation_id == null` 且 `ai_last_conv_id` 更新；长按/菜单 置顶 · 重命名（预填「高数复习计划」改「高数复习（冲刺版）」，写 `ai_conv_local_titles`）· 删除（确认后 `deletedIds` 含目标）；点遮罩关闭抽屉保留草稿。
- `context_report_id` 3 例：真实 `LifeOsApiClient + MockClient` 校验 body 含 `context_report_id: report-42`（并验证空白/未传时键不出现）；`AiChatPage(contextReportId: 'report-42')` 发送后 fake client 捕获到该值；未传时为 `null`。

## 7. 行为说明与边界

- 列表未改为 `reverse: true`（理由见 §2）；"反向列表下仍成立"由 `maxScrollExtent` 贴底与 `Scrollable.ensureVisible` 的通用性保证，不依赖列表方向。
- v1.7 既有行为保留：仅上滑浏览历史而**没有新内容**时不出现「新内容」浮钮；有新内容时才出现并可点击回到底部。
- 目录定位/直达顶部属用户主动跳转，会暂停自动跟随；发送消息、点「直达最新」或滚回底部后恢复。
- 旧 `ChatHistorySheet` 及其 `ai-history-*` keys 保留未改；新抽屉为主入口。
