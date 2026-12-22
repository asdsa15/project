import 'package:flutter/material.dart';

import 'chat_c4_models.dart';

/// 长按消息弹出的动作面板（v1.9 C4）：引用回复 / 置顶 / 复制 / 转为四类实体 / 删除。
/// 只负责选择动作，不直接调服务；返回 [ChatMessageAction]（取消为 null）。
Future<ChatMessageAction?> showChatMessageActionSheet(
  BuildContext context, {
  required bool isMine,
  required bool isPinned,
  required bool canDelete,
  bool hasLinked = false,
}) {
  return showModalBottomSheet<ChatMessageAction>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) {
      final scheme = Theme.of(sheetContext).colorScheme;
      Widget tile({
        required Key key,
        required IconData icon,
        required String label,
        String? subtitle,
        Color? color,
        required ChatMessageAction action,
      }) {
        final fg = color ?? scheme.onSurface;
        return ListTile(
          key: key,
          dense: true,
          leading: Icon(icon, size: 20, color: fg),
          title: Text(label, style: TextStyle(fontSize: 15, color: fg)),
          subtitle: subtitle == null
              ? null
              : Text(subtitle, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
          onTap: () => Navigator.of(sheetContext).pop(action),
        );
      }

      final linkedHint = hasLinked ? '已有关联，转其它目标会被服务端拒绝' : null;
      return SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Text(
                  '消息操作',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              tile(
                key: const Key('chat_action_quote'),
                icon: Icons.reply_rounded,
                label: '引用回复',
                action: ChatMessageAction.quote,
              ),
              tile(
                key: const Key('chat_action_copy'),
                icon: Icons.copy_rounded,
                label: '复制',
                action: ChatMessageAction.copy,
              ),
              if (isPinned)
                tile(
                  key: const Key('chat_action_unpin'),
                  icon: Icons.push_pin_outlined,
                  label: '取消置顶',
                  action: ChatMessageAction.unpin,
                )
              else
                tile(
                  key: const Key('chat_action_pin'),
                  icon: Icons.push_pin_rounded,
                  label: '置顶',
                  action: ChatMessageAction.pin,
                ),
              const Divider(height: 12),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 2),
                child: Text(
                  '转为…',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              tile(
                key: const Key('chat_action_handoff'),
                icon: Icons.swap_horiz_rounded,
                label: '转为家庭交接',
                subtitle: linkedHint ?? '交给另一位家庭成员接手',
                action: ChatMessageAction.convertHandoff,
              ),
              tile(
                key: const Key('chat_action_todo'),
                icon: Icons.check_circle_outline_rounded,
                label: '转为待办',
                subtitle: linkedHint,
                action: ChatMessageAction.convertTodo,
              ),
              tile(
                key: const Key('chat_action_shopping'),
                icon: Icons.shopping_cart_outlined,
                label: '转为购物',
                subtitle: linkedHint,
                action: ChatMessageAction.convertShopping,
              ),
              tile(
                key: const Key('chat_action_ledger'),
                icon: Icons.receipt_long_outlined,
                label: '记为记一笔',
                subtitle: linkedHint ?? '填写金额后生成一条收支记录',
                action: ChatMessageAction.convertLedger,
              ),
              if (canDelete) ...[
                const Divider(height: 12),
                tile(
                  key: const Key('chat_action_delete'),
                  icon: Icons.delete_outline_rounded,
                  label: '删除',
                  color: scheme.error,
                  action: ChatMessageAction.delete,
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}
