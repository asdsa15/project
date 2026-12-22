import 'package:flutter/material.dart';

/// 未读浮标（v1.9 C4）：`N 条新消息` 胶囊按钮，点击跳到底部。
/// key: `family_chat_unread_badge`。
class ChatUnreadBadge extends StatelessWidget {
  const ChatUnreadBadge({
    super.key,
    required this.count,
    required this.onTap,
    this.descending = false,
  });

  final int count;
  final VoidCallback onTap;

  /// 是否向下箭头（浮在列表底部上方，提示下方还有新消息）。
  final bool descending;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '未读 $count 条，点击查看新消息',
      child: Material(
        color: scheme.primary,
        elevation: 3,
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          key: const Key('family_chat_unread_badge'),
          borderRadius: BorderRadius.circular(20),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  descending ? Icons.arrow_downward_rounded : Icons.mark_chat_unread_rounded,
                  size: 16,
                  color: scheme.onPrimary,
                ),
                const SizedBox(width: 6),
                Text(
                  '$count 条新消息',
                  key: const Key('family_chat_unread_badge_text'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: scheme.onPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
