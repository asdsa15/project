import 'package:flutter/material.dart';

import '../../utils/chat_format.dart';

/// 历史会话面板的一份快照：服务端列表 + 本地标题覆盖 + 本地置顶顺序。
class ChatHistorySnapshot {
  final List<Map<String, dynamic>> conversations;
  final Map<String, String> localTitles;
  final List<String> pinnedIds;

  const ChatHistorySnapshot({
    required this.conversations,
    this.localTitles = const {},
    this.pinnedIds = const [],
  });
}

/// 历史会话面板：本地标题搜索、重命名、置顶、删除确认（全部调用已有会话接口 / 本地持久化）。
class ChatHistorySheet extends StatefulWidget {
  final ChatHistorySnapshot initial;
  final String? currentConversationId;
  final VoidCallback onNewConversation;
  final void Function(String id) onOpen;
  final Future<ChatHistorySnapshot> Function(String id) onDelete;
  final Future<ChatHistorySnapshot> Function(String id, String title) onRename;
  final Future<ChatHistorySnapshot> Function(String id) onTogglePin;

  const ChatHistorySheet({
    super.key,
    required this.initial,
    required this.currentConversationId,
    required this.onNewConversation,
    required this.onOpen,
    required this.onDelete,
    required this.onRename,
    required this.onTogglePin,
  });

  @override
  State<ChatHistorySheet> createState() => _ChatHistorySheetState();
}

class _ChatHistorySheetState extends State<ChatHistorySheet> {
  late ChatHistorySnapshot _snap;
  final _searchCtrl = TextEditingController();
  String _query = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _snap = widget.initial;
    _searchCtrl.addListener(() {
      if (_query == _searchCtrl.text) return;
      setState(() => _query = _searchCtrl.text);
    });
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _rename(Map<String, dynamic> c) async {
    final id = aiChatConversationId(c);
    final current = aiChatConversationTitle(c, _snap.localTitles);
    final ctrl = TextEditingController(text: current);
    ctrl.selection = TextSelection(baseOffset: 0, extentOffset: current.length);
    final value = await showDialog<String>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextField(
          key: const ValueKey('ai-history-rename-field'),
          controller: ctrl,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(hintText: '输入新标题', counterText: ''),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('ai-history-rename-save'),
            onPressed: () => Navigator.pop(dctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (value == null || value.isEmpty || !mounted) return;
    try {
      final next = await widget.onRename(id, value);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('重命名失败：$e');
    }
  }

  Future<void> _delete(Map<String, dynamic> c) async {
    final id = aiChatConversationId(c);
    final title = aiChatConversationTitle(c, _snap.localTitles);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('确定删除「$title」吗？删除后无法恢复。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('ai-history-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dctx).colorScheme.error,
              foregroundColor: Theme.of(dctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final next = await widget.onDelete(id);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('删除失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _togglePin(String id) async {
    if (_busy) return;
    try {
      final next = await widget.onTogglePin(id);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('操作失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final cs2 = _snap;
    final items = aiChatSortAndFilterConversations(
      cs2.conversations,
      query: _query,
      localTitles: cs2.localTitles,
      pinnedIds: cs2.pinnedIds,
    );
    return Column(
      key: const ValueKey('ai-history-sheet'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 10, 4),
          child: Row(
            children: [
              Expanded(
                child: Text('历史会话', style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              ),
              TextButton.icon(
                key: const ValueKey('ai-history-new'),
                onPressed: () {
                  Navigator.of(context).pop();
                  widget.onNewConversation();
                },
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('新对话'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            key: const ValueKey('ai-history-search'),
            controller: _searchCtrl,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: '搜索会话标题',
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空搜索',
                      onPressed: () => _searchCtrl.clear(),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
              isDense: true,
              filled: true,
              fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.55)),
              ),
            ),
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _query.trim().isEmpty ? '还没有历史会话' : '没有找到相关会话',
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
                  itemCount: items.length,
                  itemBuilder: (context, i) {
                    final c = items[i];
                    final id = aiChatConversationId(c);
                    final title = aiChatConversationTitle(c, cs2.localTitles);
                    final pinned = cs2.pinnedIds.contains(id);
                    final count = c['message_count'];
                    final selected = id == widget.currentConversationId;
                    final subtitle = [
                      if (count != null) '$count 条消息',
                      if (pinned) '已置顶',
                    ].join(' · ');
                    return ListTile(
                      key: ValueKey('ai-history-item-$id'),
                      selected: selected,
                      selectedTileColor: cs.primaryContainer.withValues(alpha: 0.35),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      contentPadding: const EdgeInsets.only(left: 12, right: 2),
                      leading: Icon(
                        pinned ? Icons.push_pin_rounded : Icons.chat_bubble_outline_rounded,
                        size: 19,
                        color: pinned || selected ? cs.primary : cs.onSurfaceVariant,
                      ),
                      title: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500),
                      ),
                      subtitle: subtitle.isEmpty
                          ? null
                          : Text(subtitle, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                      onTap: () {
                        Navigator.of(context).pop();
                        widget.onOpen(id);
                      },
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            key: ValueKey('ai-history-pin-$id'),
                            tooltip: pinned ? '取消置顶' : '置顶',
                            onPressed: () => _togglePin(id),
                            icon: Icon(
                              pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                              size: 19,
                              color: pinned ? cs.primary : cs.onSurfaceVariant,
                            ),
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                            padding: EdgeInsets.zero,
                          ),
                          PopupMenuButton<String>(
                            key: ValueKey('ai-history-menu-$id'),
                            tooltip: '更多操作',
                            icon: Icon(Icons.more_vert_rounded, size: 19, color: cs.onSurfaceVariant),
                            padding: EdgeInsets.zero,
                            onSelected: (v) {
                              if (v == 'rename') _rename(c);
                              if (v == 'delete') _delete(c);
                            },
                            itemBuilder: (context) => [
                              const PopupMenuItem(
                                value: 'rename',
                                height: 42,
                                child: Row(
                                  children: [
                                    Icon(Icons.drive_file_rename_outline_rounded, size: 18),
                                    SizedBox(width: 8),
                                    Text('重命名'),
                                  ],
                                ),
                              ),
                              const PopupMenuItem(
                                value: 'delete',
                                height: 42,
                                child: Row(
                                  children: [
                                    Icon(Icons.delete_outline_rounded, size: 18),
                                    SizedBox(width: 8),
                                    Text('删除'),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
