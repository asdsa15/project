// AppSectionTitle：分组标题（14px / w600 + 可选右侧动作）。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

class AppSectionTitle extends StatelessWidget {
  const AppSectionTitle(this.title, {super.key, this.trailing, this.padding});

  /// 标题文案。
  final String title;

  /// 右侧动作（如「全部」TextButton）；空间不足时标题换行、动作不溢出。
  final Widget? trailing;

  /// 内边距，默认 `EdgeInsets.fromLTRB(2, 4, 2, 6)`。
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(2, 4, 2, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                height: 1.3,
                color: cs.onSurface,
              ),
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: kGapItem),
            Flexible(child: trailing!),
          ],
        ],
      ),
    );
  }
}
