import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/search_service.dart';

/// 聊天内搜索防抖时长（与全局搜索保持一致）。
const Duration kFamilyChatSearchDebounce = Duration(milliseconds: 300);

/// 聊天页右上角搜索：只查家庭消息（`types=family_messages`）。
///
/// 返回被点选消息的 id；用户关闭面板返回 null。定位、高亮、取消未读跳转由
/// 聊天页完成，不在这里压入新的聊天页。
///
/// 隐私边界：服务端按当前账号权限返回结果，但「已删 / 无权 / 已失效」的消息可能
/// 仍在索引里。这里只渲染 [visibleMessageIds]（当前聊天页已加载的可见消息）内的
/// 条目，其余只计数并在底部说明，绝不展示其标题或摘要。
Future<String?> showChatSearchSheet(
  BuildContext context, {
  required SearchService service,
  required Set<String> visibleMessageIds,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      final insets = MediaQuery.of(sheetContext).viewInsets.bottom;
      final maxHeight = MediaQuery.of(sheetContext).size.height * 0.82;
      return Padding(
        padding: EdgeInsets.only(bottom: insets),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ChatSearchSheet(
            service: service,
            visibleMessageIds: visibleMessageIds,
          ),
        ),
      );
    },
  );
}

class ChatSearchSheet extends StatefulWidget {
  const ChatSearchSheet({
    super.key,
    required this.service,
    required this.visibleMessageIds,
  });

  final SearchService service;
  final Set<String> visibleMessageIds;

  @override
  State<ChatSearchSheet> createState() => _ChatSearchSheetState();
}

class _ChatSearchSheetState extends State<ChatSearchSheet> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();

  Timer? _debounce;
  int _requestSeq = 0;
  bool _loading = false;
  bool _searched = false;
  String? _error;
  String _query = '';
  List<SearchItem> _items = const <SearchItem>[];
  int _hiddenCount = 0;

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged(String raw) {
    final q = raw.trim();
    _debounce?.cancel();
    final seq = ++_requestSeq;
    if (q.isEmpty) {
      setState(() {
        _query = '';
        _items = const <SearchItem>[];
        _hiddenCount = 0;
        _error = null;
        _loading = false;
        _searched = false;
      });
      return;
    }
    setState(() {
      _query = q;
      _loading = true;
      _searched = false;
      _error = null;
    });
    _debounce = Timer(kFamilyChatSearchDebounce, () {
      unawaited(_run(q, seq));
    });
  }

  void _clear() {
    _ctrl.clear();
    _onChanged('');
    _focus.requestFocus();
  }

  void _retry() {
    final q = _query;
    if (q.isEmpty) return;
    _debounce?.cancel();
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _searched = false;
      _error = null;
    });
    unawaited(_run(q, seq));
  }

  Future<void> _run(String q, int seq) async {
    try {
      final res = await widget.service.search(
        query: q,
        types: const <String>['family_messages'],
      );
      if (!mounted || seq != _requestSeq) return;
      final visible = <SearchItem>[];
      var hidden = 0;
      for (final item in res.items) {
        if (item.entityType == 'family_messages' &&
            widget.visibleMessageIds.contains(item.entityId)) {
          visible.add(item);
        } else {
          hidden++;
        }
      }
      setState(() {
        _items = visible;
        _hiddenCount = hidden;
        _loading = false;
        _searched = true;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _items = const <SearchItem>[];
        _hiddenCount = 0;
        _loading = false;
        _searched = true;
        _error = e is ApiException && e.message.trim().isNotEmpty
            ? e.message.trim()
            : '请稍后重试';
      });
    }
  }

  void _pick(SearchItem item) {
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.of(context).pop(item.entityId);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Column(
        key: const Key('family_chat_search_sheet'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 12, 4),
            child: Row(
              children: [
                Icon(Icons.search, size: 20, color: cs.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const Key('family_chat_search_input'),
                    controller: _ctrl,
                    focusNode: _focus,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    onChanged: _onChanged,
                    decoration: const InputDecoration(
                      hintText: '搜索家庭消息',
                      border: InputBorder.none,
                      isDense: true,
                    ),
                  ),
                ),
                if (_ctrl.text.isNotEmpty || _query.isNotEmpty)
                  IconButton(
                    key: const Key('family_chat_search_clear'),
                    icon: const Icon(Icons.close, size: 18),
                    tooltip: '清空搜索',
                    onPressed: _clear,
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(
              children: [
                Icon(Icons.chat_bubble_outline, size: 12, color: cs.primary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '仅搜索家庭消息 · 点按结果回到聊天中定位',
                    key: const Key('family_chat_search_scope'),
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Flexible(child: _buildBody(cs)),
        ],
      ),
    );
  }

  Widget _buildBody(ColorScheme cs) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Center(
          child: SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (!_searched) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 26),
        child: Text(
          '输入关键词，搜索当前家庭的消息记录',
          key: const Key('family_chat_search_hint'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
      );
    }
    final error = _error;
    if (error != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '搜索失败：$error',
              key: const Key('family_chat_search_error'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.error),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              key: const Key('family_chat_search_retry'),
              onPressed: _retry,
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '没有找到相关家庭消息',
              key: const Key('family_chat_search_empty'),
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            if (_hiddenCount > 0) ...[
              const SizedBox(height: 8),
              _hiddenNote(cs),
            ],
          ],
        ),
      );
    }
    return ListView(
      key: const Key('family_chat_search_results'),
      shrinkWrap: true,
      padding: const EdgeInsets.only(bottom: 12),
      children: [
        for (final item in _items) _resultTile(item, cs),
        if (_hiddenCount > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: _hiddenNote(cs),
          ),
      ],
    );
  }

  Widget _hiddenNote(ColorScheme cs) {
    return Text(
      '另有 $_hiddenCount 条结果已删除、失效或无权查看，未显示内容',
      key: const Key('family_chat_search_hidden_note'),
      textAlign: TextAlign.center,
      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
    );
  }

  Widget _resultTile(SearchItem item, ColorScheme cs) {
    final date = _shortDate(item.date);
    return ListTile(
      key: ValueKey('family_chat_search_result_${item.entityId}'),
      leading: Icon(Icons.chat_bubble_outline, size: 20, color: cs.primary),
      title: Text(
        item.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (item.snippet.trim().isNotEmpty)
            Text(
              item.snippet,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          if (date.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                date,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
      trailing: Icon(Icons.my_location, size: 16, color: cs.onSurfaceVariant),
      onTap: () => _pick(item),
    );
  }

  String _shortDate(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    final normalized = s.replaceFirst('T', ' ');
    return normalized.length > 16 ? normalized.substring(0, 16) : normalized;
  }
}
