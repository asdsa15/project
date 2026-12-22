# ai-app patch-requests（接线请求，供 lead / 对应文件所有者应用）

> 本代理独占写范围只有：`app/lib/services/voice_input_service.dart`、`app/lib/widgets/ai/*`、
> `app/lib/widgets/chat/chat_composer.dart`、`app/lib/pages/llm_admin_page.dart`、
> `app/test/ai_chat_v18_test.dart`、`app/test/llm_admin_v18_test.dart`、`docs/v18/ai-app.md`、本文件。
> 以下目标文件**未改动**。`main.dart` 行号已于 2026-12-20 23:28 复核（`ProfilePage(state: _state),` 现位于行 178，
> 因 `home:` 壳层已重构）；`ai_chat_page.dart` 的行号于 2026-12-20 23:28 复核仍为 2025/2825（正被 `chat-ux` 改动，
> 若再漂移请用「锚点」字符串定位，同文件内替换文本在目标文件中唯一）。

---

## P1 `app/lib/pages/llm_admin_page.dart` 入口接线（必需，`main.dart`）

**背景**：`ProfilePage` 已有 `onOpenLlmAdmin`（`profile_page.dart:34/40/200`），`ai_assistant_settings_page.dart`
的 `profile_v18_llm_admin` 行已把该回调透传出来（`:20/:25/:75/:81`）；目前 `main.dart:178` 构造
`ProfilePage(state: _state)` 时没有传回调，所以点击行只会看到占位 SnackBar。旧 `ai_settings_page.dart`
只是个人 Key/模型设置，没有管理员路由入口，无需改它。

**文件**：`app/lib/main.dart`

1) import 区（行 7 `import 'pages/profile_page.dart';` 之后）新增：

```dart
import 'pages/llm_admin_page.dart';
```

2) 行 178（锚点：`ProfilePage(state: _state),`；2026-12-20 23:28 复核位置）替换为：

```dart
                ProfilePage(
                  state: _state,
                  // v1.8 Batch 4（T17）：管理员 LLM 路由管理页；非管理员仍可点入，
                  // 页面自身按 state.isAdmin / 服务端 403 显示无权限提示。
                  onOpenLlmAdmin: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => LlmAdminPage(state: _state),
                      ),
                    );
                  },
                ),
```

说明：`ctx` 是 `MaterialApp.home` 外层 `Builder` 的 context（在 Navigator 之下）；`LlmAdminPage(state: _state)`
内部用 `AppState.serverUrl` / `AppState.apiKey` / `AppState.isAdmin`（`app_state.dart:74/75/202`）构造
`LlmAdminApi` 并在 dispose 时 `close()`。非管理员（`isAdmin == false`）只显示 `llm_admin_forbidden`
无权限提示且不发任何请求；服务端返回 403 同样落到无权限提示。

**验证建议**：`flutter analyze --no-pub lib/main.dart lib/pages/llm_admin_page.dart`；手测：管理员账号 →
我的 → AI 助手设置 → `profile_v18_llm_admin` 行 → 进入「LLM 路由管理」。

---

## P2 `ai_chat_page.dart`：输入区接入 `VoiceInputButton`（必需）

`ChatComposer` 已新增可选参数 `Widget? voiceButton`（不传时保持原来的占位 IconButton，旧测试
`chat_redesign_test.dart` 的「语音输入暂未开放」提示不受影响）。传入 `voiceButton` 后会替换那个占位按钮；
`onVoice` 可原样保留（被 `voiceButton` 覆盖，不再触发）。

**文件**：`app/lib/pages/ai_chat_page.dart`

1) import 区（行 22 `import '../widgets/markdown_message_view.dart';` 之后）新增：

```dart
import '../widgets/ai/proposal_edit_card.dart';
import '../widgets/ai/voice_input_button.dart';
```

2) `_buildComposer()`（行 2794-2838）：在 `ChatComposer(` 的参数列表中，行 2825
（锚点：`      onAttach: _showImageSourceSheet,`）**之前**插入一行：

```dart
      // v1.8 §3.1：实时听写（speech_to_text）。平台不支持/无权限/无引擎时按钮自身弹 SnackBar
      // 并保持键盘输入可用；听写文本写入 _inputCtrl（已有 addListener(_onInputChanged)，行 438/1023，
      // 会自动 setState 刷新 canSend）。VoiceInputButton 未传 service 时自建并负责 dispose。
      voiceButton: VoiceInputButton(controller: _inputCtrl),
      onAttach: _showImageSourceSheet,
```

即替换前：

```dart
      onAttach: _showImageSourceSheet,
      onVoice: () => _showSnack('语音输入暂未开放，可以先用键盘输入或发图片'),
```

替换后：

```dart
      voiceButton: VoiceInputButton(controller: _inputCtrl),
      onAttach: _showImageSourceSheet,
      onVoice: () => _showSnack('语音输入暂未开放，可以先用键盘输入或发图片'),
```

说明：
- `VoiceInputButton` 只做 `speech_to_text` 实时听写（`pubspec.yaml` 没有 `record`/`flutter_sound`，未新增依赖），
  不做录音文件保存；听写中按钮脉动（`Key('voice_input_pulse')`），再次点按停止并落入最终文本；
  权限拒绝/引擎不可用/平台不支持分别给出中文 SnackBar（`VoiceInputStatus.userMessage`），不抛异常。
- 它在 `dispose` 时只 `cancel()`（不删除已听写文本），若页面重建带不同 key 也安全；可全局只用一个实例。
- 若 `chat-ux` 已把 `_buildComposer()` 整段改写，只需保证新 `ChatComposer(...)` 里带上
  `voiceButton: VoiceInputButton(controller: _inputCtrl),` 并加上述 import。
- 追加（可选）：`ChatComposer` 另有可选 `Widget? voiceButton`；若想放到输入框外其它位置，也可以改用
  `trailing:` 插槽。

---

## P3 `ai_chat_page.dart`：AI 回复气泡内接入 `ProposalEditCard`（transaction / todo）

`ProposalEditCard(action: ..., proposalId:, status:, resultId:, onSubmit:, onUndo:)` 是数据驱动的可编辑提案卡：
- `transaction`：金额（`proposal_edit_amount`）、分类（`proposal_edit_category`）、日期（`proposal_edit_occurred_at`）、
  备注（`proposal_edit_note`）；
- `todo`：标题（`proposal_edit_title`）、截止日期（`proposal_edit_due_date`）；
- 金额必须是 `> 0` 且最多两位小数（失焦/提交时规范化为两位小数，如 `12`→`12.00`）；非法时行内错误、不发请求；
- 提交中禁用来防重（按钮显示「提交中…」）；失败保留全部编辑值并显示 `提交失败：…`，按钮变「重试提交」；
- 成功显示回执（`proposal_edit_receipt`，有 `resultId` 时显示 `已提交 · 回执 #<id>`）；`status == 'committed'`
  且有 `resultId` 且传了 `onUndo` 时显示「撤销」（`proposal_edit_undo`）；`status == 'undone'` 显示
  「已撤销 · 回执已保留」。`status` 非空且不是 `proposed`（即 committed/undone）时卡片处于只读回执态，不再可编辑。
- `onSubmit(edited)` 抛出的异常由卡片捕获并展示；**不要**在回调里吞异常，也不要在请求前把状态切到 committed。
- 其它类型（wishlist/shopping/pantry/recipe）保持现有确认卡不变。
- 字段按数据驱动渲染：只有 `action` 中实际含有的键才出现对应输入框（`amount` → 金额；仅含 `expected_amount_cents` 的报销提案显示为元、提交时按分回写 `expected_amount_cents`；`category`/`occurred_at`/`title`/`due_date`/`note` 各自独立）；`due_date`/`note` 清空后提交时会从 payload 移除该键，其余未编辑字段原样保留（含 `type`/`tx_type` 等）。`onSubmit` 收到的 `edited` 即完整 action JSON（已规范化金额、去首尾空白）。

**文件**：`app/lib/pages/ai_chat_page.dart`

### P3.1 在 `_buildActionConfirmCard` 之前插入两个 helper（锚点：行 2025 `  Widget _buildActionConfirmCard(` 之前）

```dart
  // ---- v1.8 §3.1：可编辑提案卡（ProposalEditCard）的提交 / 撤销 ----
  /// 提交用户就地编辑后的提案（金额/分类/日期/备注/标题已由卡片校验并规范化）。
  /// 失败时异常向上抛给 ProposalEditCard：卡片保留编辑值并展示错误，可重试。
  Future<void> _commitEditedProposal(
    int msgIdx,
    String id,
    String type,
    Map<String, dynamic> edited, {
    String? proposalId,
  }) async {
    final conv = _conversationId;
    final messenger = ScaffoldMessenger.of(context);
    final result = await widget.state.client.commitAction({
      'kind': 'ai',
      'id': id,
      'conversation': conv,
      'action': edited,
      'proposal_id': ?proposalId,
    });
    if (!mounted) return;
    setState(() {
      _setLocalReceipt(
        msgIdx,
        type,
        'committed',
        resultId: result['id']?.toString(),
        proposalId: proposalId,
      );
    });
    await _saveLocalCache();
    await widget.state.syncAll();
    final repeated = result['repeated'] == true;
    messenger.showSnackBar(
      SnackBar(
        content: Text(repeated ? '此提案已处理，无需重复保存' : '已保存到 LifeOS'),
        action: repeated
            ? null
            : SnackBarAction(
                label: '撤销',
                onPressed: () async {
                  try {
                    await _undoEditedProposal(
                      msgIdx: msgIdx,
                      type: type,
                      resultId: result['id']?.toString(),
                      proposalId: proposalId,
                      messenger: messenger,
                    );
                  } catch (e) {
                    messenger.showSnackBar(
                      SnackBar(content: Text('撤销失败，请核对记录：$e')),
                    );
                  }
                },
              ),
      ),
    );
  }

  /// 撤销刚提交的提案：服务端事务撤销（软删创建物 + ai_actions 置 undone + 保留回执，重复撤销幂等）。
  Future<void> _undoEditedProposal({
    required int msgIdx,
    required String type,
    required String? resultId,
    String? proposalId,
    ScaffoldMessengerState? messenger,
  }) async {
    if (resultId == null || resultId.isEmpty) return;
    await widget.state.client.undoAction(resultId);
    if (!mounted) return;
    setState(() {
      _setLocalReceipt(
        msgIdx,
        type,
        'undone',
        resultId: resultId,
        proposalId: proposalId,
      );
    });
    await _saveLocalCache();
    await widget.state.syncAll();
    (messenger ?? ScaffoldMessenger.of(context)).showSnackBar(
      const SnackBar(content: Text('已撤销，回执已保留')),
    );
  }

```

### P3.2 `_buildActionConfirmCard` 内加早分支（行 2047 `    final cs = Theme.of(context).colorScheme;` 之后）

替换前（行 2046-2048）：

```dart
    final handled = _proposalHandled(msgIdx, proposal);
    final cs = Theme.of(context).colorScheme;

    String title = 'AI 提议操作';
```

替换后：

```dart
    final handled = _proposalHandled(msgIdx, proposal);
    final cs = Theme.of(context).colorScheme;

    // v1.8 §3.1：记账 / 待办提案改用可编辑提案卡（与旧流程互斥：进入此分支后不再走下方旧按钮）。
    // - 待处理（status == null 或 'proposed'）：可编辑表单，提交走 _commitEditedProposal；
    // - 已提交（status == 'committed'）：只读回执 + 撤销入口（onUndo 仅在有 result_id 时给）；
    // - 已撤销（status == 'undone'）：只读「已撤销 · 回执已保留」；
    // - 旧本地 handled 键（无服务端回执的历史消息）：按已提交只读回执展示。
    if (type == 'transaction' || type == 'todo') {
      final receiptStatus =
          (handled && (proposal.status == null || proposal.status == 'proposed'))
              ? 'committed'
              : proposal.status;
      final canUndo = proposal.status == 'committed' &&
          (proposal.resultId ?? '').isNotEmpty;
      final pending = receiptStatus == null || receiptStatus == 'proposed';
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: ProposalEditCard(
          action: act,
          proposalId: proposalId,
          status: receiptStatus,
          resultId: proposal.resultId,
          onSubmit: pending
              ? (edited) => _commitEditedProposal(
                    msgIdx,
                    id,
                    type,
                    edited,
                    proposalId: proposalId,
                  )
              : null,
          onUndo: canUndo
              ? () async {
                  await _undoEditedProposal(
                    msgIdx: msgIdx,
                    type: type,
                    resultId: proposal.resultId,
                    proposalId: proposalId,
                  );
                }
              : null,
        ),
      );
    }

    String title = 'AI 提议操作';
```

说明：
- 行 2037-2040 的旧 legacy 早返回 `return const Text('已处理');` 仍在其之前生效（历史消息保持原样）；
  新流程提交成功后写的是 `action_receipts`（`_setLocalReceipt`），不再写 `_handledActionKeys`，
  因此后续重建时 `aiChatMessageProposals` 会把回执配成 `status: 'committed'` + `resultId`。
- 提交失败：异常从 `_commitEditedProposal` 抛出 → 卡片捕获并展示 `提交失败：…`、保留用户输入、按钮「重试提交」；
  期间没有写 receipt，所以不会误显示成功态。
- `onUndo` 失败时异常抛回卡片 → 卡片展示行内错误「撤销失败：…」并保留原回执态（同时底层仍留在 `committed`）。
- 旧的 `else Row(取消 / 核对并修改 …)` 分支保留给 wishlist/shopping/pantry/recipe，以及未命中上面类型的情况。

---

## P4 `ProfilePage` / `ai_assistant_settings_page.dart`：无需改动（确认）

- `profile_page.dart:34` `final VoidCallback? onOpenLlmAdmin;`、`:40` 构造参数、`:200`
  `onOpenLlmAdmin: widget.onOpenLlmAdmin,` 已就绪。
- `ai_assistant_settings_page.dart:20/25` 接收并透传，`:81` `final open = onOpenLlmAdmin;` 已就绪（为空时占位提示）。
- 只需 P1 的 `main.dart` 传入回调即可端到端打开 `LlmAdminPage`。

---

## P5（可选）`ai_chat_page.dart` 的 AppBar / 菜单入口

无强制要求：管理员 LLM 路由管理统一从「我的 → AI 助手设置 → profile_v18_llm_admin」进入。
若后续希望对话页也直达，可在 `_AiChatPageState` 里用
`Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LlmAdminPage(state: widget.state)))`，
并自行判断 `widget.state.isAdmin`；不阻塞本次交付。

---

## 应用后自检清单

1. `flutter analyze --no-pub lib/main.dart lib/pages/ai_chat_page.dart lib/pages/llm_admin_page.dart lib/widgets/ai lib/widgets/chat/chat_composer.dart` → 0 error。
2. `flutter test --no-pub test/chat_redesign_test.dart test/ai_chat_drawer_v18_test.dart test/ai_chat_v17_test.dart test/ai_chat_scroll_test.dart test/ai_chat_images_test.dart test/ai_assistant_test.dart` → 全过。
3. 手测：语音按钮 → 首按权限询问；拒绝后 SnackBar 且键盘仍可输入；提案卡改金额 `12`→失焦显示 `12.00` → 提交后回执与记账金额一致；撤销后回执保留；失败（断网）后值保留可重试。
