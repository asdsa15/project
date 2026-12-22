// AppEmptyState：空态 = 图标 + 一句话 title + 可选说明 message + 可选 FilledButton 主按钮。
//
// 方案 §3.2：空态必须带可执行的主按钮，文案不写「点右上角 +」这类指向性描述。
// 常规态（compact=false）：垂直居中，图标 48 / 圆形浅色底 64，title 16 w600，
// message 13 弱色，底部 FilledButton。
// 紧凑态（compact=true）：单行 icon(30) + title(15) + 紧凑 FilledButton，纵向 padding 6，
// 1.0 字号下总高约 48dp（供首页「今日重点」空态等高度紧张的场景使用）。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

class AppEmptyState extends StatelessWidget {
  const AppEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    this.compact = false,
  });

  /// 空态图标（如 `Icons.inbox_outlined`）。
  final IconData icon;

  /// 一句话标题。
  final String title;

  /// 可选说明（弱色小字）。
  final String? message;

  /// 主按钮文案；与 [onAction] 搭配，为空时不渲染按钮。
  final String? actionLabel;

  /// 主按钮回调。
  final VoidCallback? onAction;

  /// 主按钮 Key（可选，便于测试/深链定位）。
  final Key? actionKey;

  /// 紧凑单行形态，默认 false。
  final bool compact;

  bool get _hasMessage => message != null && message!.trim().isNotEmpty;

  bool get _hasAction => actionLabel != null && actionLabel!.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final titleStyle = TextStyle(
      fontSize: compact ? 15 : 16,
      fontWeight: FontWeight.w600,
      height: 1.25,
      color: cs.onSurface,
    );
    final messageStyle = TextStyle(
      fontSize: compact ? 12 : 13,
      height: 1.35,
      color: cs.onSurfaceVariant,
    );

    final Widget? action = _hasAction
        ? FilledButton(
            key: actionKey,
            onPressed: onAction,
            style: compact
                ? FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  )
                : null,
            child: Text(actionLabel!),
          )
        : null;

    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: kGapItem,
          vertical: 6,
        ),
        child: Row(
          children: [
            Icon(icon, size: 30, color: cs.primary),
            const SizedBox(width: kGapItem),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: titleStyle),
                  if (_hasMessage) ...[
                    const SizedBox(height: 2),
                    Text(message!.trim(), style: messageStyle),
                  ],
                ],
              ),
            ),
            if (action != null) ...[
              const SizedBox(width: kGapItem),
              action,
            ],
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: kGapPage,
        vertical: 16,
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 48, color: cs.primary),
            ),
            const SizedBox(height: kGapCard),
            Text(title, textAlign: TextAlign.center, style: titleStyle),
            if (_hasMessage) ...[
              const SizedBox(height: 4),
              Text(
                message!.trim(),
                textAlign: TextAlign.center,
                style: messageStyle,
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: 14),
              action,
            ],
          ],
        ),
      ),
    );
  }
}
