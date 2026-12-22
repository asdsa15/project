import 'package:flutter/material.dart';

import '../../utils/chat_format.dart';
import 'chat_history_sheet.dart' show ChatHistorySnapshot;

/// 左侧会话抽屉的分组（按显示顺序）；置顶优先，其余按最近活跃时间归档。
enum ChatSessionGroup { pinned, today, week, earlier }

/// 分组标题。
String aiChatSessionGroupTitle(ChatSessionGroup group) {
  switch (group) {
    case ChatSessionGroup.pinned:
      return '置顶';
    case ChatSessionGroup.today:
      return '今天';
    case ChatSessionGroup.week:
      return '最近 7 天';
    case ChatSessionGroup.earlier:
      return '更早';
  }
}

/// 分组在列表控件上的稳定 key 片段。
String aiChatSessionGroupKey(ChatSessionGroup group) {
  switch (group) {
    case ChatSessionGroup.pinned:
      return 'pinned';
    case ChatSessionGroup.today:
      return 'today';
    case ChatSessionGroup.week:
      return 'week';
    case ChatSessionGroup.earlier:
      return 'earlier';
  }
}

DateTime? _parseTime(dynamic v) {
  if (v == null) return null;
  if (v is num) {
    if (v <= 0) return null;
    final ms = v > 100000000000 ? v.toInt() : (v * 1000).round();
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  final parsed = DateTime.tryParse(s);
  if (parsed != null) return parsed.isUtc ? parsed.toLocal() : parsed;
  final n = num.tryParse(s);
  if (n != null && n > 0) {
    final ms = n > 100000000000 ? n.toInt() : (n * 1000).round();
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }
  return null;
}

/// 会话的最近活跃时间：兼容服务端不同的时间字段命名（秒/毫秒/ISO 字符串）。
DateTime? aiChatConversationLastAt(Map<String, dynamic> c) {
  for (final k in const [
    'last_at',
    'lastAt',
    'last_message_at',
    'lastMessageAt',
    'updated_at',
    'updatedAt',
    'last_active_at',
    'lastActiveAt',
    'created_at',
    'createdAt',
  ]) {
    final t = _parseTime(c[k]);
    if (t != null) return t;
  }
  return null;
}

/// 把一条会话归入 置顶 / 今天 / 最近 7 天 / 更早。
ChatSessionGroup aiChatConversationGroup(
  Map<String, dynamic> c, {
  List<String> pinnedIds = const [],
  DateTime? now,
}) {
  final id = aiChatConversationId(c);
  if (pinnedIds.contains(id)) return ChatSessionGroup.pinned;
  final ref = (now ?? DateTime.now()).toLocal();
  final at = aiChatConversationLastAt(c)?.toLocal();
  if (at == null) return ChatSessionGroup.earlier;
  final today = DateTime(ref.year, ref.month, ref.day);
  final day = DateTime(at.year, at.month, at.day);
  final diff = today.difference(day).inDays;
  if (diff <= 0) return ChatSessionGroup.today;
  if (diff <= 7) return ChatSessionGroup.week;
  return ChatSessionGroup.earlier;
}

/// 抽屉里的一个分组段。
class ChatSessionSection {
  final ChatSessionGroup group;
  final String title;
  final List<Map<String, dynamic>> conversations;

  const ChatSessionSection({
    required this.group,
    required this.title,
    required this.conversations,
  });
}

/// 搜索 + 置顶排序之后，再按活跃时间切成抽屉的四个分组。
List<ChatSessionSection> aiChatGroupConversations(
  List<Map<String, dynamic>> conversations, {
  String query = '',
  Map<String, String> localTitles = const {},
  List<String> pinnedIds = const [],
  DateTime? now,
}) {
  final sorted = aiChatSortAndFilterConversations(
    conversations,
    query: query,
    localTitles: localTitles,
    pinnedIds: pinnedIds,
  );
  final buckets = <ChatSessionGroup, List<Map<String, dynamic>>>{
    for (final g in ChatSessionGroup.values) g: <Map<String, dynamic>>[],
  };
  for (final c in sorted) {
    buckets[aiChatConversationGroup(c, pinnedIds: pinnedIds, now: now)]!.add(c);
  }
  return [
    for (final g in ChatSessionGroup.values)
      if (buckets[g]!.isNotEmpty)
        ChatSessionSection(
          group: g,
          title: aiChatSessionGroupTitle(g),
          conversations: buckets[g]!,
        ),
  ];
}

/// 标准左侧会话抽屉：新建对话、搜索、置顶/今天/最近 7 天/更早分组、
/// 长按或菜单重命名/置顶/删除，底部快捷入口（AI 人设与记忆 / 模型与联网开关）。
///
/// 所有会话管理操作都委托给页面现有的会话管理方法（服务端接口 + 本地存储），
/// 抽屉只保存一份乐观更新的快照，页面重建时会以页面快照为准。
class ChatSessionDrawer extends StatefulWidget {
  final ChatHistorySnapshot initial;
  final String? currentConversationId;
  final VoidCallback onNewConversation;
  final void Function(String id) onOpen;
  final Future<ChatHistorySnapshot> Function(String id) onDelete;
  final Future<ChatHistorySnapshot> Function(String id, String title) onRename;
  final Future<ChatHistorySnapshot> Function(String id) onTogglePin;
  final VoidCallback? onOpenPersona;
  final VoidCallback? onOpenModelSettings;
  /// 打开完整的历史会话面板（搜索/置顶/重命名/删除）；由左上会话列表统一进入。
  final VoidCallback? onOpenHistorySheet;

  /// 回复生成中：新建/切换/管理会话暂时禁用，避免流式回调写错会话。
  final bool busy;

  /// 测试可注入固定「现在」。
  final DateTime? now;

  const ChatSessionDrawer({
    super.key,
    required this.initial,
    this.currentConversationId,
    required this.onNewConversation,
    required this.onOpen,
    required this.onDelete,
    required this.onRename,
    required this.onTogglePin,
    this.onOpenPersona,
    this.onOpenModelSettings,
    this.onOpenHistorySheet,
    this.busy = false,
    this.now,
  });

  @override
  State<ChatSessionDrawer> createState() => _ChatSessionDrawerState();
}

class _ChatSessionDrawerState extends State<ChatSessionDrawer> {
  late ChatHistorySnapshot _snap;
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  bool _managing = false;

  bool get _locked => widget.busy || _managing;

  @override
  void initState() {
    super.initState();
    _snap = widget.initial;
  }

  @override
  void didUpdateWidget(covariant ChatSessionDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 页面每次 build 都会新建快照；以页面状态为准（rename/pin/delete 都已先在页面落盘）。
    if (!identical(oldWidget.initial, widget.initial)) {
      _snap = widget.initial;
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _dismissDrawer() {
    final scaffold = Scaffold.maybeOf(context);
    if (scaffold != null && scaffold.isDrawerOpen) {
      scaffold.closeDrawer();
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
  }

  void _handleNewConversation() {
    if (_locked) return;
    _dismissDrawer();
    widget.onNewConversation();
  }

  void _handleOpen(String id) {
    if (_locked) return;
    _dismissDrawer();
    widget.onOpen(id);
  }

  Future<void> _togglePin(String id) async {
    if (_locked) return;
    setState(() => _managing = true);
    try {
      final next = await widget.onTogglePin(id);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('操作失败：$e');
    } finally {
      if (mounted) setState(() => _managing = false);
    }
  }

  Future<void> _rename(Map<String, dynamic> c) async {
    if (_locked) return;
    final id = aiChatConversationId(c);
    final current = aiChatConversationTitle(c, _snap.localTitles);
    // 控制器由弹窗自身持有并在路由退场动画结束后销毁：
    // showDialog 的 Future 在 pop 时即完成，若在这里 dispose，退场动画期间
    // 弹窗内 TextField 仍会用到控制器（debug 下直接抛
    // "A TextEditingController was used after being disposed"）。
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _RenameConversationDialog(initialTitle: current),
    );
    if (!mounted || value == null || value.isEmpty) return;
    setState(() => _managing = true);
    try {
      final next = await widget.onRename(id, value);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('重命名失败：$e');
    } finally {
      if (mounted) setState(() => _managing = false);
    }
  }

  Future<void> _delete(Map<String, dynamic> c) async {
    if (_locked) return;
    final id = aiChatConversationId(c);
    final title = aiChatConversationTitle(c, _snap.localTitles);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('确定删除「$title」吗？删除后无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx, false),
            child: const Text('取消'),
          ),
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
    if (!mounted || ok != true) return;
    setState(() => _managing = true);
    try {
      final next = await widget.onDelete(id);
      if (mounted) setState(() => _snap = next);
    } catch (e) {
      _snack('删除失败：$e');
    } finally {
      if (mounted) setState(() => _managing = false);
    }
  }

  Future<void> _showActions(Map<String, dynamic> c) async {
    if (_locked) return;
    final id = aiChatConversationId(c);
    final pinned = _snap.pinnedIds.contains(id);
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sctx) {
        final cs = Theme.of(sctx).colorScheme;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                key: const ValueKey('ai-drawer-action-rename'),
                leading: const Icon(Icons.drive_file_rename_outline_rounded),
                title: const Text('重命名'),
                onTap: () => Navigator.pop(sctx, 'rename'),
              ),
              ListTile(
                key: const ValueKey('ai-drawer-action-pin'),
                leading: Icon(
                  pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
                ),
                title: Text(pinned ? '取消置顶' : '置顶'),
                onTap: () => Navigator.pop(sctx, 'pin'),
              ),
              ListTile(
                key: const ValueKey('ai-drawer-action-delete'),
                leading: Icon(Icons.delete_outline_rounded, color: cs.error),
                title: Text('删除', style: TextStyle(color: cs.error)),
                onTap: () => Navigator.pop(sctx, 'delete'),
              ),
              const SizedBox(height: 6),
            ],
          ),
        );
      },
    );
    if (!mounted || action == null) return;
    if (action == 'rename') await _rename(c);
    if (action == 'pin') await _togglePin(id);
    if (action == 'delete') await _delete(c);
  }

  Future<void> _onMenuAction(String action, Map<String, dynamic> c) async {
    final id = aiChatConversationId(c);
    if (action == 'rename') await _rename(c);
    if (action == 'pin') await _togglePin(id);
    if (action == 'delete') await _delete(c);
  }

  String _subtitle(Map<String, dynamic> c) {
    final raw = c['message_count'] ?? c['messageCount'];
    final count = raw is num ? raw.toInt() : int.tryParse('$raw');
    if (count == null || count <= 0) return '';
    return '$count 条消息';
  }

  Widget _buildTile(Map<String, dynamic> c, ColorScheme cs) {
    final id = aiChatConversationId(c);
    final selected = id.isNotEmpty && id == widget.currentConversationId;
    final pinned = _snap.pinnedIds.contains(id);
    final title = aiChatConversationTitle(c, _snap.localTitles);
    final subtitle = _subtitle(c);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Material(
        color: selected
            ? cs.primaryContainer.withValues(alpha: 0.45)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('ai-drawer-item-$id'),
          borderRadius: BorderRadius.circular(12),
          onTap: _locked ? null : () => _handleOpen(id),
          onLongPress: _locked ? null : () => _showActions(c),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 0, 9),
            child: Row(
              children: [
                Icon(
                  pinned
                      ? Icons.push_pin_rounded
                      : Icons.chat_bubble_outline_rounded,
                  size: 18,
                  color: selected || pinned ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                      if (subtitle.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  key: ValueKey('ai-drawer-menu-$id'),
                  tooltip: '更多操作',
                  enabled: !_locked,
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.more_vert_rounded,
                    size: 19,
                    color: cs.onSurfaceVariant,
                  ),
                  onSelected: (v) => _onMenuAction(v, c),
                  itemBuilder: (_) => [
                    PopupMenuItem<String>(
                      key: const ValueKey('ai-drawer-menu-rename'),
                      value: 'rename',
                      child: const Text('重命名'),
                    ),
                    PopupMenuItem<String>(
                      key: const ValueKey('ai-drawer-menu-pin'),
                      value: 'pin',
                      child: Text(pinned ? '取消置顶' : '置顶'),
                    ),
                    PopupMenuItem<String>(
                      key: const ValueKey('ai-drawer-menu-delete'),
                      value: 'delete',
                      child: const Text('删除'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildList(ColorScheme cs) {
    final sections = aiChatGroupConversations(
      _snap.conversations,
      query: _query,
      localTitles: _snap.localTitles,
      pinnedIds: _snap.pinnedIds,
      now: widget.now,
    );
    if (sections.isEmpty) {
      final hasAny = _snap.conversations.isNotEmpty;
      return Center(
        key: const ValueKey('ai-drawer-empty'),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                hasAny
                    ? Icons.search_off_rounded
                    : Icons.forum_outlined,
                size: 36,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(height: 8),
              Text(
                hasAny ? '没有找到相关会话' : '还没有会话\n点上方「新建对话」开始聊聊',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    }
    return ListView(
      key: const ValueKey('ai-drawer-list'),
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
      children: [
        for (final section in sections) ...[
          Padding(
            key: ValueKey(
              'ai-drawer-group-${aiChatSessionGroupKey(section.group)}',
            ),
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
            child: Row(
              children: [
                Text(
                  section.title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.4,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '${section.conversations.length}',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                  ),
                ),
              ],
            ),
          ),
          for (final c in section.conversations) _buildTile(c, cs),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Drawer(
      key: const ValueKey('ai-session-drawer'),
      backgroundColor: cs.surface,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 12, 2),
              child: Row(
                children: [
                  Icon(Icons.forum_rounded, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '会话',
                      style: tt.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  Text(
                    '${_snap.conversations.length} 个',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: FilledButton.icon(
                key: const ValueKey('ai-chat-new-session'),
                onPressed: _locked ? null : _handleNewConversation,
                icon: const Icon(Icons.add_rounded, size: 20),
                label: const Text(
                  '新建对话',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ),
            Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  key: const ValueKey('ai-drawer-search'),
                  controller: _searchCtrl,
                  onChanged: (v) => setState(() => _query = v),
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索会话',
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            key: const ValueKey('ai-drawer-search-clear'),
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                            },
                          ),
                    filled: true,
                    fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                  style: const TextStyle(fontSize: 14),
                ),
              ),
            Expanded(child: _buildList(cs)),
            Divider(
              height: 1,
              color: cs.outlineVariant.withValues(alpha: 0.45),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    key: const ValueKey('ai-drawer-persona'),
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    leading: Icon(
                      Icons.auto_awesome_outlined,
                      size: 20,
                      color: cs.primary,
                    ),
                    title: const Text(
                      'AI 人设与记忆',
                      style: TextStyle(fontSize: 14),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () {
                      _dismissDrawer();
                      widget.onOpenPersona?.call();
                    },
                  ),
                  ListTile(
                    key: const ValueKey('ai-drawer-model-settings'),
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    leading: Icon(
                      Icons.tune_rounded,
                      size: 20,
                      color: cs.primary,
                    ),
                    title: const Text(
                      '模型与联网开关',
                      style: TextStyle(fontSize: 14),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () {
                      _dismissDrawer();
                      widget.onOpenModelSettings?.call();
                    },
                  ),
                  if (widget.onOpenHistorySheet != null)
                    ListTile(
                      key: const ValueKey('ai-open-history-sheet'),
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      leading: Icon(
                        Icons.history_rounded,
                        size: 20,
                        color: cs.primary,
                      ),
                      title: const Text(
                        '全部历史会话',
                        style: TextStyle(fontSize: 14),
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                      onTap: () {
                        _dismissDrawer();
                        widget.onOpenHistorySheet?.call();
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 重命名会话弹窗：自己持有并释放 TextEditingController。
/// 弹窗路由退场动画结束、State 真正 dispose 后才释放控制器，
/// 避免「退场动画期间重建 TextField 时控制器已被外部释放」。
class _RenameConversationDialog extends StatefulWidget {
  final String initialTitle;

  const _RenameConversationDialog({required this.initialTitle});

  @override
  State<_RenameConversationDialog> createState() =>
      _RenameConversationDialogState();
}

class _RenameConversationDialogState extends State<_RenameConversationDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialTitle)
      ..selection = TextSelection(
        baseOffset: 0,
        extentOffset: widget.initialTitle.length,
      );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名会话'),
      content: TextField(
        key: const ValueKey('ai-history-rename-field'),
        controller: _ctrl,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(
          hintText: '输入新标题',
          counterText: '',
        ),
        onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('ai-history-rename-save'),
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
