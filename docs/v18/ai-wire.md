# ai-wire：AI 对话页接线（VoiceInputButton + ProposalEditCard）

范围：`docs/v18/patch-requests/ai-app.md` P2（输入区语音按钮）、P3（`transaction` / `todo` 提案改用可编辑提案卡）。
本文记录实际改动、与 patch 示例的适配差异、验证结果与遗留。

## 1. 改动文件

| 文件 | 类型 | 说明 |
| --- | --- | --- |
| `app/lib/pages/ai_chat_page.dart` | 修改 | P2 / P3 接线 + 两个 helper（下详） |
| `app/test/ai_chat_wire_v18_test.dart` | 新增 | 接线验收测试 7 个（含提交/撤销请求体、回执、失败重试、语音按钮降级） |
| `app/test/ai_assistant_test.dart` | 最小更新旧断言 | 两条「多提案确认」旧测试：todo 提案已由可编辑卡渲染，不再出现旧确认卡标题/「确认保存」/「已处理」，按新 UI 定位 |
| `app/test/chat_redesign_test.dart` | 最小更新旧断言 | 「空态与输入区」旧测试原断言点语音按钮弹「语音输入暂未开放…」；现在接的是真实 `VoiceInputButton`，改为模拟插件缺失并断言新的降级提示 |
| `docs/v18/ai-wire.md` | 新增 | 本文件 |

未改 `app/lib/widgets/ai/*`（`proposal_edit_card.dart`、`voice_input_button.dart`）、`chat_composer.dart` 及其它任何文件；未新增依赖；无需写 `docs/v18/patch-requests/ai-wire.md`。
未执行 git commit / reset / checkout。

## 2. 接线实现（`app/lib/pages/ai_chat_page.dart`）

### P2 语音按钮

- 新增 import：`../widgets/ai/voice_input_button.dart`、`../widgets/ai/proposal_edit_card.dart`（均在文件顶部 import 区）。
- `ChatComposer(...)` 调用处（当前 2968 行）新增 `voiceButton: VoiceInputButton(controller: _inputCtrl),`；`ai-chat-voice` 仍是唯一 key（`VoiceInputButton` 默认 key），旧占位按钮被替换为真实按钮，与输入框共用同一个 `_inputCtrl`。

### P3 可编辑提案卡

- 在 `_buildActionConfirmCard` 之前新增两个 helper：
  - `Future<void> _commitEditedProposal(int msgIdx, String id, String type, Map<String, dynamic> edited, {String? proposalId})`
    - 调 `client.commitAction({'kind':'ai','id':id,'conversation':conv,'action':edited,'proposal_id': ?proposalId})`；
    - 成功后 `_setLocalReceipt(msgIdx, type, 'committed', resultId: result['id']?.toString(), proposalId: proposalId)` + `_saveHandledActions()` + `_saveLocalCache()` + `state.syncAll()`，并弹「已保存到 LifeOS」SnackBar（`result['repeated'] == true` 时为「此提案已处理，无需重复保存」且无撤销按钮），SnackBar 的「撤销」调用 `_undoEditedProposal`；
    - **失败不捕获**：`commitAction` 抛出的异常直接向上抛给 `ProposalEditCard.onSubmit`，由卡片保留编辑值、显示「提交失败：…」并切到「重试提交」。
  - `Future<void> _undoEditedProposal({required int msgIdx, required String type, required String? resultId, String? proposalId, ScaffoldMessengerState? messenger})`
    - `resultId` 为空直接返回；调 `client.undoAction(resultId)`；失败同样向上抛（卡片内显示撤销错误，SnackBar 撤销路径也 catch 后提示「撤销失败，请核对记录」）；
    - 成功后 `_setLocalReceipt(..., 'undone', resultId: resultId, proposalId: proposalId)` + `_saveLocalCache()` + `state.syncAll()`；有 messenger 时提示「已撤销，回执已保留」。
- `_buildActionConfirmCard` 内 `final cs = Theme.of(context).colorScheme;` 之后插入 `if (type == 'transaction' || type == 'todo')` 早分支，返回 `Padding(top:8, child: ProposalEditCard(...))`：
  - `action: act`（`proposal.action`，已剔除内嵌 `proposal_id`）、`proposalId: proposalId`、`status: receiptStatus`、`resultId: proposal.resultId`；
  - 待处理（`receiptStatus == null || 'proposed'`）：给 `onSubmit`；否则只读；
  - `onUndo` 仅在 `proposal.status == 'committed' && (proposal.resultId ?? '').isNotEmpty` 时提供；`undone` 无提交/撤销入口，仅显示「已撤销 · 回执已保留」；
  - 旧本地 handled 键（`_proposalHandled == true` 但服务端回执仍为 proposed/null）：`receiptStatus` 归为 `'committed'`，只读回执、不提供撤销（无 result_id）。
  - 其它类型（wishlist / shopping / pantry / recipe 等）完全走原确认卡逻辑不变。

### 与 patch 示例 / 假设的适配差异

1. 目标文件已被 `chat-ux` 重构，行号全部漂移；按锚点字符串定位插入，未按原行号。
2. 当前 `_buildActionConfirmCard` 签名、`_setLocalReceipt` 命名参数（`resultId:` / `proposalId:`）、`AiChatProposal.proposalId` / `proposal.resultId`、`client.commitAction(Map)` / `client.undoAction(String)` 与 patch 示例一致，无签名改写；Dart 空值感知 map 语法 `'proposal_id': ?proposalId` 在本仓库既有代码中已使用（旧确认流程 2406 行，新增 helper 在 2049 行），可正常编译。
3. **额外的 handled 键一致性写入**（相对 patch 示例的增量，语义向旧确认流程对齐）：`_commitEditedProposal` 在提交成功后把 `_proposalKey` 同构的键（`msg:<id>|prop:<pid>`，无 pid 时 `msg:<id>`）加入 `_handledActionKeys` 并 `_saveHandledActions()`。仅在成功后写入，失败不留痕；撤销后键保留（与旧流程一致，`_proposalHandled` 以回执为准）。这样旧测试中 `ai_handled_actions` 的断言与离线兜底语义都保持成立。

## 3. 验证结果

环境：Windows，工作目录 `app/`，命令均带 `--no-pub`。

### 3.1 静态分析

```
flutter analyze --no-pub lib/pages/ai_chat_page.dart test/ai_chat_wire_v18_test.dart
```

结果：**0 error / 0 warning**，仅既有 info 级提示：
- `deprecated_member_use`：`package:flutter/material.dart`（`ai_chat_page.dart:4`、`ai_chat_wire_v18_test.dart:3`，与仓库其它测试一致的既有写法）；
- `curly_braces_in_flow_control_structures`：`ai_chat_page.dart` 旧确认卡代码内 5 处（1044、2357、2366、2373、2389 行，均为 `chat-ux` 既有代码，非本次新增）。

`ai_assistant_test.dart`、`chat_redesign_test.dart` 同步检查亦仅 `deprecated_member_use` info。

### 3.2 新增测试 `app/test/ai_chat_wire_v18_test.dart`（7/7 通过）

```
flutter test --no-pub test/ai_chat_wire_v18_test.dart
00:03 +7: All tests passed!
```

Fake 模式：`_WireApi extends LifeOsApiClient` 覆写 `commitAction` / `undoAction` / `listAiConversations`，记录并深拷贝每次请求体（即 ApiClient 实际发往 `POST /api/actions/commit` 与 `POST /api/actions/undo` 的 body）；`_WireState extends AppState` 计数 `syncAll()`；沿用 `test/ai_assistant_test.dart` 的 pump / `_disposeTree` 模式。

| # | 用例 | 断言要点 |
| --- | --- | --- |
| 1 | 记账提案可编辑卡提交 + 撤销 | 渲染 `ProposalEditCard`（无旧确认卡按钮）；金额 12 → `25.5` 后点「确认提交」；捕获 commit body：`kind: ai`、`id`、`conversation`、`proposal_id: p-tx-1`、`action.type: transaction`、`action.amount == 25.5` 且未改为 12，其余字段（category/occurred_at/note/tx_type）保留，action 内无 `proposal_id`；`syncAll` 调用 1 次；prefs `ai_last_messages` 回执 `status: committed`、`result_id: r-1`；界面只读回执「已提交 · 回执 #r-1」、摘要含 `¥25.50`、出现 SnackBar；点卡片「撤销」→ undo body `{id: r-1}`、`syncAll` 第 2 次、回执变「已撤销 · 回执已保留」且无提交/撤销按钮 |
| 2 | todo 提案改标题/截止并提交 | 卡上有 title/due_date 字段、无 amount；标题改「买牛奶和全麦面包」、截止 `2026-12-31` → `2027-01-15`；commit body：`action.type: todo`、title、due_date 与新值一致；回执 #r-1，摘要包含新标题与新日期，进入只读态 |
| 3 | 已提交（committed + result_id）只读回执 + 撤销 | 无输入控件/提交按钮，回执「已提交 · 回执 #r-old-77」，摘要含 `¥18.00` 与分类；点「撤销」→ undo body `{id: r-old-77}`、无 commit 调用、`syncAll` 1 次、回执「已撤销 · 回执已保留」、撤销按钮消失；落盘回执 `status: undone` 且 `result_id` 保留 |
| 4 | 初始 undone 只读 | 回执「已撤销 · 回执已保留」，无提交/撤销入口，摘要含原标题 |
| 5 | 提交失败保留编辑值 + 重试 | fake 抛 `HTTP 500: server down`；金额改 `99.9` 后提交失败：请求已发出、`syncAll` 0 次、仍可编辑且值保留为 `99.90`、错误文案含「提交失败」「HTTP 500」、按钮文案「重试提交」、无回执/撤销入口、落盘回执未被写成 committed；恢复后重试：第二次 commit body 仍为 `99.9` 且备注等保留，成功 `syncAll` 1 次、回执 #r-1、摘要 `¥99.90` |
| 6 | 撤销失败保留回执 + 可再次撤销 | fake 抛 `HTTP 503: undo unavailable`；undo 已调用但回执保持「已提交 · 回执 #r-keep-1」，显示含「撤销失败」「HTTP 503」的错误，撤销按钮仍可用；恢复后再次撤销成功、`syncAll` 1 次 |
| 7 | 输入区 `VoiceInputButton` + 语音不可用降级 | `find.byType(VoiceInputButton)` 1 个且 key 为 `ai-chat-voice`；`voice.controller` 与 `ai-chat-input` 的 `TextField.controller` 是同一实例；空输入时发送按钮禁用；**mock `plugin.csdcorp.com/speech_to_text` 通道抛 `MissingPluginException`** 后点 `voice_input_button_icon`：不抛异常、不进入聆听态（无 `voice_input_pulse`）、弹 SnackBar「当前平台暂不支持语音输入，请直接打字输入」、按钮恢复可点；随后 `enterText('直接打字也可以')`：controller 同步、发送按钮可用、无异常 |

> 测试注记：在 widget 测试里，未注册 `MethodChannel` 的调用会一直 pending（实测 `plugin.csdcorp.com/speech_to_text` 的 `invokeMethod('initialize')` 永不完成，不代表真机/桌面端行为），所以用例 7 用 mock handler 抛 `MissingPluginException` 来模拟「插件缺失」，验证按钮的降级路径而非卡在初始化中。

### 3.3 既有测试回归（7 个文件，98/98 通过）

```
flutter test --no-pub test/ai_chat_v17_test.dart test/ai_chat_scroll_test.dart test/ai_chat_drawer_v18_test.dart test/ai_chat_images_test.dart test/chat_redesign_test.dart test/ai_chat_v18_test.dart test/ai_assistant_test.dart
00:09 +98: All tests passed!
```

首轮出现 3 个失败，均为本次接线改变 UI 预期所致（非其它人文件引起），已做最小断言更新后全绿：

1. `ai_assistant_test.dart`「同一消息两条同类型提案各有卡片，确认互不影响」：todo 提案不再显示「AI 提议新建待办」/「确认保存」/「已处理」——断言改为可编辑卡标题「AI 提案 · 新建待办」（2 个）、`proposal_edit_card_p1/p2` key、按钮「确认提交」，提交后各自显示「已提交 · 回执 #saved-1 / #saved-2」；commit 请求体、proposal_id 隔离、`ai_handled_actions` 键、落盘回执等核心断言原样保留并通过。
2. `ai_assistant_test.dart`「全部确认（N）走 commitActionsBatch，更新回执并可撤销」：todo 卡标题改为「AI 提案 · 新建待办」；批量后「已处理」只剩心愿单（旧确认卡）1 个，todo 卡显示「已提交 · 回执 #batch-p1」；批量撤销入口按 `find.descendant(of: SnackBar, matching: find.text('撤销'))` 精确定位（因为 todo 卡自身也有「撤销」按钮）；其余批量请求体、undo 顺序 `['batch-p1','batch-p2']`、「已撤销 2 项，回执已保留」、两卡「已撤销 · 回执已保留」、落盘回执等断言原样通过。
3. `chat_redesign_test.dart`「空态分组能力卡 + 示例 prompt 直接发送 + 进入对话后场景 chips」：原断言点 `ai-chat-voice` 弹「语音输入暂未开放，可以先用键盘输入或发图片」；现补 `expect(find.byType(VoiceInputButton), findsOneWidget)`，mock speech 通道缺失后断言新降级提示「当前平台暂不支持语音输入，请直接打字输入」，其余流程（示例发送、气泡、场景 chips）不变并通过。注：`chat_redesign_test.dart` 为未跟踪新文件，本次只改该 10 行区域 + 1 行 import。

本次未发现与接线无关的失败；以上运行期间未出现其它人文件导致的错误。

## 4. 遗留 / 给 lead 的提示

1. **「全部确认（N）」仍把待处理的 transaction/todo 计入批量**：`pendingCount` 与 `_confirmAllProposals` 基于 `_proposalHandled`，未排除已改用可编辑卡的两种类型。因此同一条消息里既有 todo 又有 wishlist 时仍显示「全部确认（2）」，点它会用**原始未编辑**的 action 走 `commitActionsBatch`（不经过卡片编辑值）；批量成功后 todo 卡因收到回执自动转为只读回执（可单条撤销）。若产品希望「已接管为可编辑卡的提案不参与批量」，需在 `pendingCount` 与 `_confirmAllProposals` 的 pending 过滤中排除 `type == 'transaction' || type == 'todo'`，但这会改变既有批量测试语义，本次未擅自改动，留待确认。
2. 真机/桌面端的真实语音听写（麦克风权限、识别回调写入 controller）与真机上的 SnackBar 文案未在 widget 测试中覆盖；组件侧已有 `ai_chat_v18_test.dart` 用 fake engine 覆盖 VoiceInputService/VoiceInputButton 的完整听写流程，本次接线测试只新增「同一 controller 绑定 + 插件缺失降级 + 键盘仍可用」。
3. `flutter analyze` 剩余 7 处 info（material deprecated ×2、旧代码 curly_braces ×5）与本次无关；若 CI 将 info 视为失败，需要另行清理（本次未动，避免扩大 diff）。
4. 批量撤销处理后 `ai_handled_actions` 保留键；单卡撤销同样保留键，与旧流程一致（回执为准，撤销后不可重复提交）。
