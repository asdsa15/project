import 'package:flutter/material.dart';

/// 提问目录：用户消息超过该数量才显示入口。
const int kAiChatOutlineMinUserMessages = 4;

/// 目录条目原文截断长度（按 Unicode 码点计，超出加省略号）。
const int kAiChatOutlineMaxTitleChars = 26;

/// 目录中的一条提问（对应聊天列表里的一条用户消息）。
class ChatOutlineEntry {
  /// 在 `_messages` 中的下标（0 起）。
  final int messageIndex;

  /// 提问序号（1 起，仅统计用户消息）。
  final int number;

  /// 精简后的提问原文。
  final String title;

  const ChatOutlineEntry({
    required this.messageIndex,
    required this.number,
    required this.title,
  });

  /// `#1 原文…`
  String get label => '#$number $title';
}

/// 把一条用户消息正文整理成目录标题：压缩空白、按原文截断（不截断代理对）。
String aiChatOutlineTitle(
  String raw, {
  int maxChars = kAiChatOutlineMaxTitleChars,
}) {
  final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.isEmpty) return '（无文字提问）';
  final runes = collapsed.runes.toList(growable: false);
  if (runes.length <= maxChars) return collapsed;
  return '${String.fromCharCodes(runes.take(maxChars))}…';
}

/// 按时间顺序抽取本会话每个用户提问（#1 为最早一条）。
List<ChatOutlineEntry> aiChatOutlineEntries(
  List<Map<String, dynamic>> messages, {
  int maxChars = kAiChatOutlineMaxTitleChars,
}) {
  final out = <ChatOutlineEntry>[];
  for (var i = 0; i < messages.length; i++) {
    final m = messages[i];
    if (m['role'] != 'user') continue;
    out.add(
      ChatOutlineEntry(
        messageIndex: i,
        number: out.length + 1,
        title: aiChatOutlineTitle((m['content'] ?? '').toString(), maxChars: maxChars),
      ),
    );
  }
  return out;
}

/// 当前会话是否值得显示「定位目录」入口（用户消息 > 3 条）。
bool aiChatShowOutline(List<Map<String, dynamic>> messages) =>
    aiChatOutlineEntries(messages).length >= kAiChatOutlineMinUserMessages;

/// 右侧提问定位目录（作为 `Scaffold.endDrawer` 使用，支持右边缘左滑呼出）。
class ChatOutlinePanel extends StatelessWidget {
  final List<ChatOutlineEntry> entries;
  final ValueChanged<int> onSelectMessage;
  final VoidCallback onJumpTop;
  final VoidCallback onJumpLatest;
  final VoidCallback? onClose;

  const ChatOutlinePanel({
    super.key,
    required this.entries,
    required this.onSelectMessage,
    required this.onJumpTop,
    required this.onJumpLatest,
    this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Drawer(
      key: const ValueKey('ai-outline-panel'),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 2),
              child: Row(
                children: [
                  Icon(Icons.toc_rounded, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '提问目录',
                      style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  Text(
                    '共 ${entries.length} 轮',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                  IconButton(
                    key: const ValueKey('ai-outline-close'),
                    tooltip: '关闭目录',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: onClose ?? () => Scaffold.of(context).closeEndDrawer(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('ai-outline-top'),
                      onPressed: onJumpTop,
                      icon: const Icon(Icons.vertical_align_top_rounded, size: 18),
                      label: const Text('直达顶部'),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const ValueKey('ai-outline-latest'),
                      onPressed: onJumpLatest,
                      icon: const Icon(Icons.vertical_align_bottom_rounded, size: 18),
                      label: const Text('直达最新'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.45)),
            Expanded(
              child: entries.isEmpty
                  ? Center(
                      child: Text(
                        '还没有提问',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView.separated(
                      key: const ValueKey('ai-outline-list'),
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 2),
                      itemBuilder: (context, i) {
                        final e = entries[i];
                        return ListTile(
                          key: ValueKey('ai-outline-item-${e.messageIndex}'),
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          leading: Icon(
                            Icons.chat_bubble_outline_rounded,
                            size: 16,
                            color: cs.onSurfaceVariant,
                          ),
                          title: Text(
                            e.label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13.5, height: 1.3),
                          ),
                          onTap: () => onSelectMessage(e.messageIndex),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Text(
                '点击任一提问，直接定位到那一轮的消息',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
