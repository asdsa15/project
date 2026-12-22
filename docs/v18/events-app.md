# events-app — App 端 v1.9 家庭聊天 C4 联动交付记录

> 代理：`events-app`。范围：方案 §4.1–4.3 闭环 2（家庭聊天 C4）、§6 T20、§7 Batch 5 的 App 端部分。
> 未 git commit。本文件记录交付清单、服务端真实契约对照、共享文件精确改动、新增 Key、验证命令与结果、patch-requests 与降级点。

## 1. 交付清单

| 类型 | 文件 | 说明 |
|---|---|---|
| 新增 | `app/lib/services/events_service.dart` | App 级 SSE 客户端 `EventsService`、`LifeOsEvent`、`SseEventFrame`、`SseFrameAccumulator` |
| 新增 | `app/lib/services/chat_c4_service.dart` | `ChatC4Service`（fetchUnread / markRead / convert / summarizeUnread）及 `ChatUnread`、`ChatConvertResult`、`ChatActionItem`、`ChatSummary` 模型 |
| 新增 | `app/lib/widgets/family_chat/chat_c4_models.dart` | UI 侧展示模型/映射：`ChatLinkedStatusBar` 文案映射、`parseMentions`（按 `@昵称` 解析成员 ID）、动作/目标枚举中文名 |
| 新增 | `app/lib/widgets/family_chat/chat_unread_badge.dart` | 未读浮标「未读 N 条 / N 条新消息」（`ChatUnreadBadge`、key `family_chat_unread_badge`） |
| 新增 | `app/lib/widgets/family_chat/chat_reply_bar.dart` | 输入区引用条（`ChatReplyBar`：预览摘要 + 取消按钮） |
| 新增 | `app/lib/widgets/family_chat/chat_message_action_sheet.dart` | 长按消息动作面板（引用回复 / 置顶 / 复制 / 转为家庭交接·待办·购物·记一笔 / 删除） |
| 新增 | `app/lib/widgets/family_chat/chat_convert_sheet.dart` | 「转为…」表单面板（交接选接手人；待办/购物标题；记一笔金额/收支/分类/备注；错误态） |
| 新增 | `app/lib/widgets/family_chat/chat_linked_status_bar.dart` | 消息下方关联状态条（交接：待接受/已接受/已完成/已拒绝/已撤回；待办：未完成/已完成；购物：待购买/已购买；记一笔：已记一笔/待确认；`unavailable`：关联已失效；`linked`：已关联） |
| 新增 | `app/lib/widgets/family_chat/chat_unread_summary_sheet.dart` | 未读一键摘要面板：加载态 / 错误可重试 / `summary` 正文 + `action_items`（可勾选、可「建待办」）+ `pending_questions` |
| 修改 | `app/lib/pages/family_chat_page.dart` | C4 全部页面能力（见 §3） |
| 修改（纯增量） | `app/lib/services/app_state.dart` | 见 §4.1 |
| 修改（最小） | `app/lib/main.dart` | 见 §4.2 |
| 修改 | `app/lib/services/family_chat_queue.dart` | `FamilyChatPending` 新增可选 `replyToId`、`mentions`（默认 null / `const []`；`copyWith` 支持 `clearReplyToId`；`toJson`/`fromJson` 兼容 `replyToId`/`reply_to_id`、`mentions`/`mentions_json`），旧队列 JSON 可无损读取 |
| 新增测试 | `app/test/events_service_v18_test.dart` | 10 个用例 |
| 新增测试 | `app/test/family_chat_c4_v18_test.dart` | 9 个用例 |
| 文档 | `docs/v18/events-app.md` | 本文件 |

未触碰 `pubspec.yaml`、`api_client.dart`、`perm_version_watcher.dart`、`ai_chat_page.dart`、`chat_*` 等其它文件；旧家庭聊天测试文件无需任何修改即全部通过。

## 2. 服务端契约对照（以 `server/src` 真实代码为准）

- SSE：`GET /api/events/stream`，头 `X-API-Key`；响应 `text/event-stream`；首帧 `retry: 3000\n: connected\n\n`；每 25s 心跳 `: ping\n\n`；业务帧 `event: <type>\ndata: {type, resourceType, resourceId, version, ...payload 白名单}\n\n`。白名单：`seq, action, linked_entity_type, linked_entity_id, linked_status, resource, status, handoff_status`。
- `family_message` 事件：`action` ∈ `created|edited|pinned|unpinned|deleted|restored|linked_update`，payload 含 `seq, owner_id, reply_to_id, mentions[], is_pinned, linked_entity_type, linked_entity_id`（不含正文，页面收到后调 `AppState.refreshMessagesFromEvent()` 增量拉取）。
- `task_handoff` 事件：`resource_id` = 交接 ID，payload `{action: offered|accepted|declined|withdrawn|completed, status, owner_id, assignee_id, source_type, source_id}`；App 依 `source_type=='family_message'` 的 `source_id` 定位消息并更新状态条。
- `GET /api/family/chat/unread` → `{last_read_seq, unread_count, unread_seqs, max_seq}`（实际字段名是 **`unread_seqs`**；`ChatUnread` 同时兼容 `unread_seqs` 与 `unread_seq_list`，并暴露 `unreadSeqList` getter）。
- `POST /api/family/chat/read` body `{last_read_seq}` → `{last_read_seq, previous_last_read_seq, advanced, clamped, max_seq, unread_count, unread_seqs}`；服务端按 `MAX(existing,new)` 单调并钳制到 `max_seq`。`ChatC4Service.markRead` 另有本地单调短路：`seq <= 本地游标` 时不发请求直接返回上次结果。
- `POST /api/family/chat/messages/:id/convert` body `{target, ...}` → `200/201 {created, idempotent, target, linked_entity_type, linked_entity_id, linked_status, entity, message}`。`target`：`handoff`（`assignee_id` 必填，其他成员不可为自己；可选 `title/due_date/note`）、`todo`（`title/due_date`）、`shopping`（`title/qty`）、`ledger`（`amount` 必填>0 元；`type`=expense/income、`category/note/occurred_at`）。同目标重复转 → 200 `created=false, idempotent=true`；不同目标已关联 → 409 `already_linked`「该消息已关联其它任务，不能重复转换」；消息不存在 → 404；校验失败 → 400。`linked_status` 缺省/失效为 `unavailable`（他人不可见的私有待办/账目为 `linked`）。
- `server/src/lib/resources.ts` 为消息附加：`mentions: string[]`（成员 ID）；`reply_to: null | {id, unavailable:false, owner_id, author_name, content, image_url, seq, created_at} | {id, unavailable:true, text:'原消息不可用'}`；`reply_unavailable`；`linked_status`。
- `sync` 推送 `family_messages` 接受 `reply_to_id` 与 `mentions`（数组，服务端也兼容 `mentions_json` 字符串）；`linked_entity_type/id` 由服务端维护，客户端推送会被忽略。App 发送 payload 用 `reply_to_id` + `mentions`（成员 ID 数组）。
- `POST /api/ai/summarize/chat` body `{message_ids?: string[], limit?: int}` → `{summary, action_items, pending_questions, source, message_count, model?}`；`action_items` 每项 `{title, assignee?, assignee_name?, due_date?, ...}`，`pending_questions` 为字符串数组（解析时容错字符串/对象）。

## 3. `FamilyChatPage` 升级要点

构造器（无参仍可构造，旧调用不受影响）：
```dart
const FamilyChatPage({super.key, this.state, this.initialMemberId, this.initialText, this.c4Service, this.eventsService});
```
- `c4Service` / `eventsService` 为可选注入；默认 `c4Service` 按 `state.serverUrl/apiKey` 构造（页面自建、dispose 时释放），`eventsService` 优先用注入，其次复用 `AppState.eventsService`（`main.dart` 生命周期的 App 级实例）；两者都没有时不订阅 SSE、不显示实时状态条，由既有轮询兜底。页面只订阅传入/复用的 events 流，不 dispose 外部实例。
- **未读**：`initState` 调 `fetchUnread()`；未读浮标 `ChatUnreadBadge`（key `family_chat_unread_badge`/`family_chat_unread_badge_text`）显示「未读 N 条」，「一键摘要」入口 key `family_chat_summarize` 仅在未读时出现在 AppBar。首帧不预先跳到底：首次加载后若在底部则在下一帧 `jumpTo(maxScrollExtent)` 并标记已读；有未读且不在底部时定位到首条未读并显示浮标/横幅（key `family_chat_unread_banner`/`family_chat_unread_banner_text`）。仅当用户滚动到底（`ScrollEndNotification`/用户拖拽到 `maxScrollExtent - _bottomThreshold`）且非程序定位过程中才 `_maybeMarkRead()` → `_advanceRead` 串行调用 `markRead(target)`，目标为当前消息最大 seq，`_lastReadSeq` 只增不减（`_pendingReadTarget` 合并并发推进）。进入首页/置顶/后台同步/10s 轮询均不会清未读（清零只来自 `markRead` 成功回包或 SSE 收到他人新消息后本地累加）。SSE 收到 `family_message` 且 `owner_id != 自己`：`action=created` 时本地未读 +1（按 `seq` 去重）并刷新；`deleted` 不计；`linked_update` 只更新状态条。刷新通过 `AppState.refreshMessagesFromEvent()` 单资源增量拉取（≤2s；测试中即时），未到底时浮标保留；在底部且原本贴底则自动跟随到底并推进已读。
- **实时状态条**：AppBar 下显示 `family_chat_live_status`（key `family_chat_live_status_text`：「实时」/「重连中」/「实时已断开」等，监听 `EventsService.connected`）。
- **引用回复**：长按消息 → 动作面板「引用回复」（key `chat_action_quote`）→ 输入区上方出现 `ChatReplyBar`（key `family_chat_reply_bar`，预览 key `family_chat_reply_preview`，取消 key `family_chat_reply_cancel`）；发送时 `postFamilyMessage(clean, replyToId: ...)`。气泡上方显示引用块（key `family_chat_quote_<quoteId>`，正文 key `family_chat_quote_text_<quoteId>`）：原消息在本地列表可见时显示 `author_name：content 摘要`；`reply_to.unavailable == true`、`reply_unavailable == true` 或本地查不到原消息时显示「原消息不可用」。
- **@提及**：`_sendText` 用 `parseMentions(text, _state.familyMembers)` 按 `@昵称`（长昵称优先，支持昵称含空格）解析为成员 ID 列表，`postFamilyMessage(clean, mentions: ids)`；被 @ 到当前用户的消息气泡高亮并显示 `family_chat_mention_badge_<id>`（「@了我」/「@提及」）。输入区的 @ 按钮/选人面板保留，`_insertMention` 仍插入 `@昵称 `。
- **长按动作 → 转任务**：`_showMessageActions` 在保留原有 置顶/取消置顶/复制/删除 的基础上新增「引用回复」与「转为家庭交接 / 待办 / 购物 / 记一笔」（keys `chat_action_quote/handoff/todo/shopping/ledger`）。转交接/待办/购物/记一笔 先弹 `ChatConvertSheet`（key `chat_convert_title_bar`；交接必须选接手人，否则提交按钮禁用/提示 `chat_convert_no_assignee`；记一笔金额校验 key `chat_convert_amount`；备注 `chat_convert_note`；错误 key `chat_convert_error`），提交调用 `ChatC4Service.convert(...)`。转换中消息下方显示 `family_chat_convert_loading_<id>`；成功后更新该消息本地 `linked_status`/`linked_entity_id` 并显示 `ChatLinkedStatusBar`（key `family_chat_linked_bar_<id>`，状态文案 key `family_chat_linked_status_<id>`）。重复转同一目标：服务端 200 `idempotent` → SnackBar「该消息已关联…」不重复创建；不同目标 409 → 展示服务端 `message`（「该消息已关联其它任务，不能重复转换」）。`task_handoff` SSE（`source_type=='family_message'`）按 `source_id` 更新对应消息状态条；`family_message` 事件 `action=linked_update` 时用 payload 的 `linked_status`/`linked_entity_type`/`linked_entity_id` 更新；并触发一次增量拉取对齐服务端。
- **未读摘要**：AppBar `family_chat_summarize` → `showChatUnreadSummarySheet(loader: …)`：有未读消息 ID 时传 `messageIds`，否则传 `limit`；渲染 `chat_summary_loading` → 成功 `chat_summary_text` + 待办标题 `chat_summary_item_title_<i>` + 待办勾选 `chat_summary_item_<i>` + 「建待办」`chat_summary_item_todo_<i>`（成功后 `chat_summary_item_todo_done_<i>`/「已建待办」，幂等）→ 待确认问题 `chat_summary_question_<i>`；空列表显示 `chat_summary_no_items`/`chat_summary_no_questions`；出错显示 `chat_summary_error` + `chat_summary_retry`。
- **SSE 分发**：`family_message` → 增量刷新消息/未读（见上）；`task_handoff` → 状态条；`reconcile_update` → `AppState.refreshReconcileLight()`（仅当页面拿到的是注入的 `eventsService` 或 `AppState.eventsService == null` 时由页面转发；复用 App 级实例时由 `main.dart` 统一调用同一幂等方法，避免双倍请求）；`permission_bump` 忽略（交给既有 `perm_version_watcher`）。原有 10s 轮询保留为 SSE 不可用时的兜底（仍不清未读）。
- 既有发送/重试/置顶/图片/搜索/草稿/日期分组/媒体预览逻辑保持不变。

## 4. 共享文件精确改动

> 说明：`app_state.dart` / `main.dart` 在本轮并行开发中还有其它代理的改动，`git diff` 含他人内容；下面只列 **events-app 自己** 改动的精确内容（其它 hunk 与本次交付无关）。

### 4.1 `app/lib/services/app_state.dart`（纯增量）

1) 文件头 `import 'api_client.dart';` 之后新增：
```dart
import 'chat_c4_service.dart';
```
2) 字段区（`String apiKey = '';` 之后）新增：
```dart
/// v1.9 C4：App 级 SSE 实时事件服务（由 `main.dart` 生命周期持有；页面只读复用，
/// 不负责销毁）。为 null 时家庭聊天页会自建一个页面级实例兜底。
EventsService? eventsService;
```
（两行均为新增 import，未改动既有 import。）

3) 家庭聊天方法区（`_rowById` 之后）新增一整块 `// ===== v1.9 C4 家庭聊天联动（纯增量） =====`：
```dart
Future<void> refreshMessagesFromEvent() => _refreshMessages();       // SSE 驱动的单资源刷新，复用既有逻辑
Map<String, dynamic>? lastReconcileSnapshot;                        // 最近一次待核对快照
DateTime? lastReconcileSnapshotAt;
int reconcileSnapshotVersion = 0;
final List<void Function(Map<String, dynamic> snapshot)> reconcileUpdateListeners = [];
Future<void> refreshReconcileLight() async { ... }                   // GET /api/reconcile/today，失败静默、不抛
final Map<int, String> _chatSummaryTodoIds = <int, String>{};        // 摘要条目索引 → 已建待办 ID（幂等）
Future<String> createTodoFromChatSummary(int index, ChatActionItem item) async { ... } // 乐观插入 todos 行并返回 ID
static String? _normalizeChatSummaryDue(String? raw) { ... }         // 只保留可解析的 YYYY-MM-DD
```
4) `_localRowFromEntry(FamilyChatPending e)` 的本地乐观行新增：
```dart
if (e.replyToId != null && e.replyToId!.isNotEmpty) 'reply_to_id': e.replyToId,
if (e.mentions.isNotEmpty) 'mentions': e.mentions,
```
5) `_dispatchChatEntry` 的 push payload（`if (entry.imageUrl != null) 'image_url': entry.imageUrl,` 之后）新增：
```dart
// v1.9 C4：引用回复原消息 ID 与 @提及 的成员 ID 列表（服务端 sync 接受 `reply_to_id` 与 `mentions` 数组）
if (entry.replyToId != null && entry.replyToId!.isNotEmpty) 'reply_to_id': entry.replyToId,
if (entry.mentions.isNotEmpty) 'mentions': entry.mentions,
```
6) `postFamilyMessage` 末尾新增两个**可选命名参数**（既有调用与行为不变）：
```dart
    String? replyToId,
    List<String>? mentions,
```
构造 `FamilyChatPending` 时传入：
```dart
      replyToId: (replyToId == null || replyToId.trim().isEmpty) ? null : replyToId.trim(),
      mentions: List<String>.unmodifiable(<String>{
        for (final m in mentions ?? const <String>[])
          if (m.trim().isNotEmpty) m.trim(),
      }),
```
未改动其它既有方法签名/行为（`refreshMessages`、`_refreshMessages`、`postFamilyMessage` 原有参数、`togglePinMessage`、`deleteItem` 等原样）。

### 4.2 `app/lib/main.dart`（仅 `_LifeOsAppState` 生命周期内最小改动）

```dart
+import 'dart:async';
+import 'services/events_service.dart';
...
-class _LifeOsAppState extends State<LifeOsApp> {
+class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {   // 注：with 子句由权限轮询改造引入，events-app 仅依赖它
...
+  /// v1.9 C4：App 级 SSE 实时事件（家庭聊天消息/交接状态/待核对刷新），只在这里持有与销毁。
+  EventsService? _eventsService;
+  StreamSubscription<LifeOsEvent>? _eventSub;
+  String _eventsConfigKey = '';
...
   initState:
+    _state.addListener(_syncEventsService);
+    _state.init().then((_) {
+      _shareWatcher.consumeNow();
+      _syncEventsService();
+    });
...
+  /// v1.9 C4：按当前服务器配置启动/切换 App 级 SSE；未配置服务器时不连接。
+  void _syncEventsService() {
+    if (!mounted) return;
+    final key = '${_state.serverUrl}\n${_state.apiKey}';
+    if (key == _eventsConfigKey && _eventsService != null) return;
+    _eventsConfigKey = key;
+    final baseUrl = _state.serverUrl.trim();
+    final apiKey = _state.apiKey.trim();
+    if (baseUrl.isEmpty || apiKey.isEmpty) return;
+    final previous = _eventsService;
+    final previousSub = _eventSub;
+    _eventSub = null;
+    unawaited(previousSub?.cancel());
+    final service = EventsService(baseUrl: baseUrl, apiKey: apiKey);
+    _eventsService = service;
+    _state.eventsService = service;
+    _eventSub = service.events.listen(_onLifeOsEvent);
+    service.start();
+    previous?.dispose();
+  }
+
+  /// v1.9 C4：全局只处理 `reconcile_update`（轻量刷新待核对快照）；家庭聊天页
+  /// 自己消费 `family_message` / `task_handoff`，这里不重复触发以免双倍请求。
+  void _onLifeOsEvent(LifeOsEvent event) {
+    if (event.type == 'reconcile_update') {
+      unawaited(_state.refreshReconcileLight());
+    }
+  }
+
+  didChangeAppLifecycleState(resumed):
+      unawaited(_state.pollPermVersionsIfDue(force: true));
+      _syncEventsService();
+
+  dispose（在 `_shareWatcher.detach()` 之前）:
+    _state.removeListener(_syncEventsService);
+    unawaited(_eventSub?.cancel());
+    _eventSub = null;
+    _eventsService?.dispose();
+    _eventsService = null;
+    _state.eventsService = null;
```
> `main.dart` 中 `KitchenFeatureFlag` / `AppTheme` / `AppDrawer` / `_permPollTimer` 等改动由其它代理合入，不属于 events-app。

### 4.3 `app/lib/services/family_chat_queue.dart`

- `FamilyChatPending` 新增字段 `final String? replyToId; final List<String> mentions;`（构造默认 `mentions = const <String>[]`）。
- `copyWith` 新增 `String? replyToId, bool clearReplyToId = false, List<String>? mentions`，返回时 `replyToId: clearReplyToId ? null : (replyToId ?? this.replyToId), mentions: mentions ?? this.mentions`。
- `toJson` 增加 `'replyToId': replyToId, 'mentions': mentions`；`fromJson` 读取 `replyToId: _optStr(map['replyToId']) ?? _optStr(map['reply_to_id'])`、`mentions: _optStringList(map['mentions'] ?? map['mentions_json'])`。
- 其余队列/媒体方法未改。

## 5. 新增 Key 总表

页面/AppBar/浮标：`family_chat_unread_badge`、`family_chat_unread_badge_text`、`family_chat_unread_banner`、`family_chat_unread_banner_text`、`family_chat_summarize`、`family_chat_live_status`、`family_chat_live_status_text`、`family_chat_reply_bar`、`family_chat_reply_cancel`、`family_chat_reply_preview`、`family_chat_quote_<quoteId>`、`family_chat_quote_text_<quoteId>`、`family_chat_mention_badge_<id>`、`family_chat_linked_bar_<id>`、`family_chat_linked_status_<id>`、`family_chat_convert_loading_<id>`。

长按动作面板：`chat_action_quote`、`chat_action_pin`、`chat_action_unpin`、`chat_action_copy`、`chat_action_delete`、`chat_action_handoff`、`chat_action_todo`、`chat_action_shopping`、`chat_action_ledger`。

转任务表单：`chat_convert_title_bar`、`chat_convert_title`、`chat_convert_due`、`chat_convert_note`、`chat_convert_amount`、`chat_convert_category`、`chat_convert_qty`、`chat_convert_type_expense`、`chat_convert_type_income`、`chat_convert_submit`、`chat_convert_no_assignee`、`chat_convert_error`。

未读摘要面板：`chat_summary_loading`、`chat_summary_error`、`chat_summary_retry`、`chat_summary_hint`、`chat_summary_text`、`chat_summary_template_note`、`chat_summary_no_items`、`chat_summary_no_questions`、`chat_summary_item_<i>`（`chatActionItemKey(i)`）、`chat_summary_item_title_<i>`、`chat_summary_item_todo_<i>`、`chat_summary_item_todo_done_<i>`、`chat_summary_item_error_<i>`、`chat_summary_question_<i>`。

已有 Key（发送、输入框、重试、置顶、图片预览等）全部保留未改。

## 6. 验证（2026-12-20，工作目录 `D:\AI AL\lifeos\app`，Flutter 3.50.3）

| 命令 | 结果 |
|---|---|
| `flutter analyze --no-pub lib/services/events_service.dart lib/services/chat_c4_service.dart lib/pages/family_chat_page.dart lib/widgets/family_chat test/events_service_v18_test.dart test/family_chat_c4_v18_test.dart lib/services/family_chat_queue.dart` | **0 error / 0 warning**；13 条 info 均为仓库既有风格/lint（`package:flutter/material.dart` 弃用提示、`use_null_aware_elements`、`family_chat_queue.dart:478` 既有 `rootOverride` getter/setter） |
| `flutter analyze --no-pub … lib/services/app_state.dart lib/main.dart`（全量所及文件） | 0 error；仅既有 info（含 `main.dart`/`app_state.dart` 原有项），新代码无 warning |
| `flutter test --no-pub test/events_service_v18_test.dart` | **10/10 通过**：SSE 帧解析（event/data/id/retry、多行 data、`: hb`/`: ping` 注释心跳、CRLF）、`LifeOsEvent.fromFrame` 映射、带 `X-API-Key` 请求 `/api/events/stream` 并按序转发、start 幂等/stop/未配置不连接、非 200 指数退避重连（1s→2s→4s…）与恢复、流正常关闭自动重连、连接超时（send 不返回）按失败重连、心跳超时判定僵死并重连（任意行重置计时）、dispose 取消且绝不重连（含 send 迟到响应丢弃） |
| `flutter test --no-pub test/family_chat_c4_v18_test.dart` | **9/9 通过**：①未读只计他人可见消息（自删/他删不计），跳首条未读不清未读，滚到底后 `markRead(30)` 单调推进；②SSE 新消息实时出现：在底部自动滚出并推进已读，上滑后只亮浮标；置顶/轮询不清未读；③引用回复带 `reply_to_id` 与被删原消息「原消息不可用」；@提及解析与 @徽标；④长按转交接带 assignee、同目标去重提示「已关联」、不同目标 409 文案、状态条随 SSE `task_handoff`/`linked_update` 更新；⑤未读一键摘要：入口仅未读时显示、请求带未读 message_ids、加载态、渲染 summary/action_items/pending_questions、勾选与建待办幂等、错误态可重试；⑥`ChatC4Service` 薄封装（MockClient）请求路径/头/体和 409 错误映射 |
| `flutter test --no-pub test/family_chat_v17_test.dart test/family_chat_media_v17_test.dart test/family_message_test.dart test/chat_redesign_test.dart test/sharing_v17_test.dart` | **57/57 全部通过**（既有测试零改动） |

测试全程使用 fake `AppState` 子类 / fake `ChatC4Service` / fake `EventsService` / `MockClient`，不触网、无定时器泄漏（`dispose` 清理）。

## 7. patch-requests

无。本次不需要改动 `api_client.dart`、`perm_version_watcher.dart`、`chat_*` 等受限文件（`ChatC4Service` 自建 `http.Client` 请求，不依赖 `api_client` 扩展）。

## 8. 降级点 / 已知限制

1. **未读消息正文来源**：SSE `family_message` 不含正文，页面收到事件后通过 `refreshMessagesFromEvent()` → `GET /api/resources/messages` 增量拉取；因此「≤2s」依赖该单资源拉取的耗时（正常局域网远小于 2s）。若拉取失败，浮标计数仍会先 +1，正文在下次轮询/手动刷新补上。
2. **`reconcile_update` 轻量刷新**：`refreshReconcileLight()` 调 `GET /api/reconcile/today` 只更新 `AppState.lastReconcileSnapshot*`/`reconcileUpdateListeners`，不驱动既有待核对页（该页由 home-redo 代理负责接线；其可监听 `reconcileUpdateListeners` 或 `lastReconcileSnapshot`，否则只刷新缓存不重建页面）。
3. **@提及解析**：按当前成员列表昵称做 `@昵称` 最长匹配，昵称带特殊正则字符已转义；若文本中 @ 的昵称不在成员列表（或成员改名）则忽略该 @，不会误传 ID。仅支持文本 @，不解析服务端历史 mentions 中已离开的成员（仍按 ID 显示 @徽标高亮，若与当前用户 ID 相同）。
4. **被 @ 高亮**：只对「提及了当前成员」的消息做高亮 + `@了我` 徽标；提及他人的消息不特殊渲染（未读摘要/气泡正文仍原样包含 `@昵称` 文本）。
5. **转任务**：交接表单只列出 `familyMembers` 中除自己外的成员；`ledger` 金额输入支持小数，按元提交（服务端校验 >0）；`shopping.qty` 以字符串提交（服务端接受 string|number）。重复转同一目标以服务端 `idempotent=true` 判定，不同目标 409 直接展示服务端 message。
6. **状态条**：`linked_status` 未知值回退显示原始值文本；`unavailable` 显示「关联已失效」，`linked` 显示「已关联」。`task_handoff` 页面按 payload 的 `source_id` 定位消息并写入状态覆盖（非 `family_message` 的 source_id 匹配不到任何聊天消息，无副作用）；状态优先取 `status`，回退 `handoff_status` 或由 `action` 推导。
7. **SSE 兜底**：外部未注入 events 且 `AppState.eventsService == null` 时页面不连接 SSE（不显示实时状态条），由既有 10s 轮询兜底；App 级 `EventsService` 仅在 `main.dart` 中按 `serverUrl+apiKey` 非空时创建，dispose 后不会重连。
8. **旧轮询保留**：家庭聊天页原有 10s `_pollTimer`（退避 30/60s）保留作为 SSE 断开时的兜底，不会清未读，也不与 SSE 冲突（`_messagesRefreshSeq` 丢弃过期回包）。
9. **`AppState.reconcileUpdateListeners`** 是新增的公开可订阅列表，当前仅有 `refreshReconcileLight()` 内通知；除 main 的 `reconcile_update` 外无其它调用方。
10. `chat_c4_service.dart` 有 2 条 `use_null_aware_elements` info（新语法建议，非 error/warning），未强制改写以保持与仓库 lint 级别一致。
