import 'package:flutter/material.dart';

import 'chat_c4_models.dart';

/// 消息下方的「关联状态条」（v1.9 C4）：展示该消息已转成什么实体、当前状态。
/// 交接：待接受/已接受/已完成/已拒绝/已撤回；待办：未完成/已完成；
/// 购物：未完成/已购买；记一笔：待确认/已记一笔；家庭代取：待接手/已接手/已取待确认/已结束；
/// 不可见/失效：关联已失效/已关联。
class ChatLinkedStatusBar extends StatelessWidget {
  const ChatLinkedStatusBar({
    super.key,
    this.messageId,
    this.linkedEntityType,
    this.linkedEntityId,
    this.status,
    this.onTap,
  });

  final String? messageId;
  final String? linkedEntityType;
  final String? linkedEntityId;
  final String? status;
  final VoidCallback? onTap;

  bool get hasLink {
    final type = linkedEntityType?.trim() ?? '';
    final id = linkedEntityId?.trim() ?? '';
    final st = status?.trim() ?? '';
    return type.isNotEmpty || id.isNotEmpty || st.isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    if (!hasLink) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final (Color fg, Color bg) =
        switch (chatLinkedTone(status, linkedType: linkedEntityType)) {
      ChatLinkedTone.info => (scheme.primary, scheme.primaryContainer.withValues(alpha: 0.55)),
      ChatLinkedTone.success => (scheme.tertiary, scheme.tertiaryContainer.withValues(alpha: 0.6)),
      ChatLinkedTone.danger => (scheme.error, scheme.errorContainer.withValues(alpha: 0.5)),
      ChatLinkedTone.muted => (scheme.onSurfaceVariant, scheme.surfaceContainerHighest),
      ChatLinkedTone.neutral => (scheme.onSurfaceVariant, scheme.surfaceContainerHighest),
    };
    final typeLabel = chatLinkedTypeLabel(linkedEntityType);
    final statusLabel =
        chatLinkedStatusLabel(status, linkedType: linkedEntityType);
    final label = typeLabel == null ? '关联 · $statusLabel' : '关联$typeLabel · $statusLabel';
    final idSuffix = (linkedEntityId != null && linkedEntityId!.isNotEmpty)
        ? linkedEntityId!
        : 'x';
    final content = Container(
      key: Key('family_chat_linked_bar_${messageId ?? idSuffix}'),
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.link_rounded, size: 14, color: fg),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              key: Key('family_chat_linked_status_${messageId ?? idSuffix}'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: content,
    );
  }
}
