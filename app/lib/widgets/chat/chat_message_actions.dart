import 'package:flutter/material.dart';

/// AI 回复下方的操作行：复制、重新生成、引用到输入框、按原文重查、赞/踩。
class ChatMessageActions extends StatelessWidget {
  final int index;

  /// '' | 'up' | 'down'
  final String feedback;
  final bool showRegenerate;
  final bool showRequery;
  final bool enabled;
  final VoidCallback onCopy;
  final VoidCallback onRegenerate;
  final VoidCallback onQuote;
  final VoidCallback onLike;
  final VoidCallback onDislike;
  final VoidCallback? onRequery;

  /// v1.8.1：换个模型重新生成（为空时不显示该按钮）。
  final VoidCallback? onRegenerateWithModel;

  const ChatMessageActions({
    super.key,
    required this.index,
    required this.feedback,
    required this.showRegenerate,
    required this.showRequery,
    required this.enabled,
    required this.onCopy,
    required this.onRegenerate,
    required this.onQuote,
    required this.onLike,
    required this.onDislike,
    this.onRequery,
    this.onRegenerateWithModel,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = cs.onSurfaceVariant;

    Widget action({
      required String keyName,
      required String tooltip,
      required IconData icon,
      required VoidCallback? onPressed,
      Color? color,
      Size size = const Size(32, 32),
      double iconSize = 17,
    }) {
      return IconButton(
        key: ValueKey(keyName),
        tooltip: tooltip,
        onPressed: onPressed,
        icon: Icon(icon, size: iconSize, color: color ?? muted),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        constraints: BoxConstraints.tightFor(width: size.width, height: size.height),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: size,
          padding: EdgeInsets.zero,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 2,
        runSpacing: 2,
        children: [
          action(keyName: 'ai-msg-copy-$index', tooltip: '复制', icon: Icons.copy_rounded, onPressed: onCopy),
          if (showRegenerate)
            action(
              keyName: 'ai-msg-regenerate-$index',
              tooltip: '重新生成',
              icon: Icons.refresh_rounded,
              onPressed: enabled ? onRegenerate : null,
            ),
          if (onRegenerateWithModel != null)
            action(
              keyName: 'ai-regenerate-$index',
              tooltip: '换个模型重新生成',
              icon: Icons.swap_horiz_rounded,
              onPressed: enabled ? onRegenerateWithModel : null,
            ),
          action(keyName: 'ai-msg-quote-$index', tooltip: '引用到输入框', icon: Icons.format_quote_rounded, onPressed: enabled ? onQuote : null),
          if (showRequery)
            Padding(
              padding: const EdgeInsets.only(left: 2),
              child: TextButton.icon(
                key: ValueKey('ai-msg-requery-$index'),
                onPressed: enabled ? onRequery : null,
                icon: const Icon(Icons.replay_rounded, size: 15),
                label: const Text('按原文重查', style: TextStyle(fontSize: 12.5)),
                style: TextButton.styleFrom(
                  foregroundColor: cs.primary,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
          const SizedBox(width: 2),
          action(
            keyName: 'ai-msg-like-$index',
            tooltip: feedback == 'up' ? '已赞（点击取消）' : '有帮助',
            icon: feedback == 'up' ? Icons.thumb_up_rounded : Icons.thumb_up_outlined,
            color: feedback == 'up' ? cs.primary : muted,
            onPressed: onLike,
          ),
          action(
            keyName: 'ai-msg-dislike-$index',
            tooltip: feedback == 'down' ? '已踩（点击取消）' : '没帮助',
            icon: feedback == 'down' ? Icons.thumb_down_rounded : Icons.thumb_down_outlined,
            color: feedback == 'down' ? cs.error : muted,
            onPressed: onDislike,
          ),
        ],
      ),
    );
  }
}

/// 回复末尾的追问建议：点击即发送。
class ChatFollowupChips extends StatelessWidget {
  final int messageIndex;
  final List<String> items;
  final bool enabled;
  final ValueChanged<String> onTap;

  const ChatFollowupChips({
    super.key,
    required this.messageIndex,
    required this.items,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (var i = 0; i < items.length; i++)
            ActionChip(
              key: ValueKey('ai-followup-$messageIndex-$i'),
              avatar: Icon(Icons.subdirectory_arrow_right_rounded, size: 15, color: cs.primary),
              label: Text(items[i], style: const TextStyle(fontSize: 12.5)),
              labelPadding: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              backgroundColor: cs.primaryContainer.withValues(alpha: 0.35),
              side: BorderSide(color: cs.primary.withValues(alpha: 0.18)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              onPressed: enabled ? () => onTap(items[i]) : null,
            ),
        ],
      ),
    );
  }
}
