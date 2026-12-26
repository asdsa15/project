// ignore_for_file: deprecated_member_use
// 家庭代取状态卡 · 共用视觉组件。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'pickup_cards_models.dart';

class PickupStatusChip extends StatelessWidget {
  const PickupStatusChip({super.key, required this.card});

  final PickupCard card;

  @override
  Widget build(BuildContext context) {
    final color = pickupStatusColor(card);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        pickupStatusLabel(card),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.2,
            ),
      ),
    );
  }
}

enum PickupNoticeTone { info, success, warning, error }

class PickupNoticeBanner extends StatelessWidget {
  const PickupNoticeBanner({
    super.key,
    required this.message,
    this.tone = PickupNoticeTone.info,
    this.onRetry,
    this.retryLabel = '重试',
    this.onDismiss,
  });

  final String message;
  final PickupNoticeTone tone;
  final VoidCallback? onRetry;
  final String retryLabel;
  final VoidCallback? onDismiss;

  Color _toneColor(ColorScheme cs) {
    switch (tone) {
      case PickupNoticeTone.success:
        return kSuccess;
      case PickupNoticeTone.warning:
        return kWarning;
      case PickupNoticeTone.error:
        return kDanger;
      case PickupNoticeTone.info:
        return cs.primary;
    }
  }

  IconData _toneIcon() {
    switch (tone) {
      case PickupNoticeTone.success:
        return Icons.check_circle_outline;
      case PickupNoticeTone.warning:
        return Icons.info_outline;
      case PickupNoticeTone.error:
        return Icons.error_outline;
      case PickupNoticeTone.info:
        return Icons.lock_outline;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = _toneColor(cs);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(kRadiusControl),
        border: Border.all(color: color.withValues(alpha: 0.24)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(_toneIcon(), size: 19, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: cs.onSurface,
                      height: 1.45,
                    ),
              ),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                foregroundColor: color,
                minimumSize: const Size(44, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(retryLabel),
            ),
          if (onDismiss != null)
            IconButton(
              onPressed: onDismiss,
              tooltip: '关闭提示',
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              icon: Icon(Icons.close, color: color),
            ),
        ],
      ),
    );
  }
}

/// 底部弹层统一外壳：固定 92% 高度、顶部圆角、拖动条和标题栏。
class PickupSheetFrame extends StatelessWidget {
  const PickupSheetFrame({
    super.key,
    required this.title,
    required this.child,
    this.onBack,
    this.onClose,
    this.trailing,
  });

  final String title;
  final Widget child;
  final VoidCallback? onBack;
  final VoidCallback? onClose;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final media = MediaQuery.of(context);
    final availableHeight = media.size.height - media.viewInsets.bottom;
    final sheetHeight = availableHeight * 0.92;

    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: SizedBox(
        height: sheetHeight,
        child: Material(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                const SizedBox(height: 8),
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
                  child: Row(
                    children: [
                      if (onBack != null)
                        IconButton(
                          onPressed: onBack,
                          tooltip: '返回',
                          icon: const Icon(Icons.arrow_back),
                        )
                      else
                        const SizedBox(width: 8),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(left: onBack == null ? 8 : 0),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      ?trailing,
                      if (onClose != null)
                        IconButton(
                          onPressed: onClose,
                          tooltip: '关闭',
                          icon: const Icon(Icons.close),
                        )
                      else if (onBack != null)
                        const SizedBox(width: 48)
                      else
                        const SizedBox(width: 8),
                    ],
                  ),
                ),
                Divider(
                  height: 1,
                  color: cs.outlineVariant.withValues(alpha: 0.6),
                ),
                Expanded(child: child),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
