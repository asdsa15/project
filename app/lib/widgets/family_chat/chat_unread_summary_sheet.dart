import 'package:flutter/material.dart';

import '../../services/chat_c4_service.dart';
import 'chat_c4_models.dart';

/// 未读一键摘要面板（v1.9 C4）：加载中 / 错误可重试 / 摘要正文 + 结构化待办（可勾选、
/// 可一键建待办）+ 待确认问题。
///
/// - [loader]：页面根据未读 seq 找到对应 message_ids（或传 limit）后调用
///   `ChatC4Service.summarizeUnread`；
/// - [onCreateTodo]：可选，把某条 action_item 建成待办（AppState 侧幂等）。
Future<void> showChatUnreadSummarySheet(
  BuildContext context, {
  required Future<ChatSummary> Function() loader,
  Future<String> Function(int index, ChatActionItem item)? onCreateTodo,
  String? hint,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(sheetContext).size.height * 0.82,
      ),
      child: ChatUnreadSummarySheet(
        loader: loader,
        onCreateTodo: onCreateTodo,
        hint: hint,
      ),
    ),
  );
}

class ChatUnreadSummarySheet extends StatefulWidget {
  const ChatUnreadSummarySheet({
    super.key,
    required this.loader,
    this.onCreateTodo,
    this.hint,
  });

  final Future<ChatSummary> Function() loader;
  final Future<String> Function(int index, ChatActionItem item)? onCreateTodo;
  final String? hint;

  @override
  State<ChatUnreadSummarySheet> createState() => _ChatUnreadSummarySheetState();
}

class _ChatUnreadSummarySheetState extends State<ChatUnreadSummarySheet> {
  ChatSummary? _data;
  Object? _error;
  bool _loading = true;

  /// action item 的本地勾选状态（仅 UI 勾选，不写回服务端）。
  final Set<int> _checked = <int>{};

  /// 已点过「建待办」并成功的索引 → 待办 ID。
  final Map<int, String> _todoIds = <int, String>{};
  final Set<int> _todoBusy = <int>{};
  final Map<int, String> _todoErrors = <int, String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await widget.loader();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  Future<void> _createTodo(int index, ChatActionItem item) async {
    final callback = widget.onCreateTodo;
    if (callback == null || _todoBusy.contains(index)) return;
    setState(() {
      _todoBusy.add(index);
      _todoErrors.remove(index);
    });
    try {
      final id = await callback(index, item);
      if (!mounted) return;
      setState(() {
        _todoBusy.remove(index);
        _todoIds[index] = id;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _todoBusy.remove(index);
        _todoErrors[index] = '建待办失败：${_shortError(e)}';
      });
    }
  }

  String _shortError(Object e) {
    final s = e.toString();
    if (s.length > 80) return '${s.substring(0, 80)}…';
    return s;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '未读消息摘要',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                if (widget.hint != null)
                  Text(
                    widget.hint!,
                    key: const Key('chat_summary_hint'),
                    style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Flexible(child: _buildBody(context)),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_loading) {
      return Padding(
        key: const Key('chat_summary_loading'),
        padding: const EdgeInsets.symmetric(vertical: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 12),
            Text(
              '正在生成摘要…',
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded, size: 32, color: scheme.error),
            const SizedBox(height: 8),
            Text(
              '摘要生成失败：${_shortError(_error!)}',
              key: const Key('chat_summary_error'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: scheme.error),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              key: const Key('chat_summary_retry'),
              onPressed: _load,
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    final data = _data!;
    final items = data.actionItems;
    final questions = data.pendingQuestions;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.primaryContainer.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              data.summary.isEmpty ? '未读消息里没有需要特别关注的内容。' : data.summary,
              key: const Key('chat_summary_text'),
              style: TextStyle(fontSize: 14, height: 1.5, color: scheme.onSurface),
            ),
          ),
          if (data.isTemplate) ...[
            const SizedBox(height: 6),
            Text(
              '模型暂不可用，当前为本地模板摘要',
              key: const Key('chat_summary_template_note'),
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 12),
          Text(
            '待办事项',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '暂无待办事项',
                key: const Key('chat_summary_no_items'),
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            )
          else
            for (var i = 0; i < items.length; i++) _buildActionItem(context, i, items[i]),
          const SizedBox(height: 12),
          Text(
            '待确认问题',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          if (questions.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '暂无待确认问题',
                key: const Key('chat_summary_no_questions'),
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            )
          else
            for (var i = 0; i < questions.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('· ', style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700)),
                    Expanded(
                      child: Text(
                        questions[i],
                        key: Key('chat_summary_question_$i'),
                        style: TextStyle(fontSize: 13, height: 1.4, color: scheme.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
          if (data.messageCount > 0) ...[
            const SizedBox(height: 8),
            Text(
              '共摘要 ${data.messageCount} 条消息',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionItem(BuildContext context, int index, ChatActionItem item) {
    final scheme = Theme.of(context).colorScheme;
    final checked = _checked.contains(index);
    final todoId = _todoIds[index];
    final busy = _todoBusy.contains(index);
    final err = _todoErrors[index];
    final metaParts = <String>[
      if (item.assigneeName != null && item.assigneeName!.isNotEmpty) item.assigneeName!,
      if (item.dueDate != null && item.dueDate!.isNotEmpty) '截止 ${item.dueDate}',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 32,
              height: 32,
              child: Checkbox(
                key: Key(chatActionItemKey(index)),
                value: checked,
                onChanged: (v) {
                  setState(() {
                    if (v == true) {
                      _checked.add(index);
                    } else {
                      _checked.remove(index);
                    }
                  });
                },
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    key: Key('chat_summary_item_title_$index'),
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.35,
                      color: checked ? scheme.onSurfaceVariant : scheme.onSurface,
                      decoration: checked ? TextDecoration.lineThrough : null,
                    ),
                  ),
                  if (metaParts.isNotEmpty)
                    Text(
                      metaParts.join(' · '),
                      style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                    ),
                ],
              ),
            ),
            if (widget.onCreateTodo != null)
              todoId != null
                  ? Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Row(
                        key: Key('chat_summary_item_todo_done_$index'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check_rounded, size: 14, color: scheme.tertiary),
                          const SizedBox(width: 2),
                          Text(
                            '已建待办',
                            style: TextStyle(fontSize: 12, color: scheme.tertiary),
                          ),
                        ],
                      ),
                    )
                  : TextButton(
                      key: Key('chat_summary_item_todo_$index'),
                      onPressed: busy ? null : () => _createTodo(index, item),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: Text(busy ? '创建中…' : '建待办'),
                    ),
          ],
        ),
        if (err != null)
          Padding(
            padding: const EdgeInsets.only(left: 36, bottom: 4),
            child: Text(
              err,
              key: Key('chat_summary_item_error_$index'),
              style: TextStyle(fontSize: 12, color: scheme.error),
            ),
          ),
      ],
    );
  }
}
