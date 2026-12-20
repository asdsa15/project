// AppSummaryStrip：横向等分的指标条（图标 + 数值 + 标签），自带圆角卡片外壳。
//
// 方案 §3.2：数值为 0 时弱化为 onSurfaceVariant（仍可点），非零用 colorScheme.primary；
// 每项语义 label 为「标签 数值」，如「待办 3」。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

/// [AppSummaryStrip] 的单个指标项。
class AppSummaryItem {
  const AppSummaryItem({
    required this.icon,
    required this.value,
    required this.label,
    this.onTap,
    this.zero = false,
  });

  /// 指标图标。
  final IconData icon;

  /// 指标数值文案（如 `3`、`3/5`）。
  final String value;

  /// 指标标签（如 `待办`）。
  final String label;

  /// 单项点击回调；为 null 时回退到 [AppSummaryStrip.onTap]。
  final VoidCallback? onTap;

  /// 数值是否为 0：true 时弱化着色（但仍可点）。
  final bool zero;
}

class AppSummaryStrip extends StatelessWidget {
  const AppSummaryStrip({super.key, required this.items, this.onTap});

  /// 指标项，横向等分排列；为空时不占位。
  final List<AppSummaryItem> items;

  /// 整条的默认点击回调（单项 [AppSummaryItem.onTap] 优先）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final children = <Widget>[];
    for (var i = 0; i < items.length; i++) {
      if (i > 0) {
        children.add(
          ExcludeSemantics(
            child: Container(
              width: 1,
              height: 24,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: cs.outlineVariant.withValues(alpha: 0.45),
            ),
          ),
        );
      }
      children.add(
        Expanded(
          child: _SummaryTile(item: items[i], fallbackTap: onTap),
        ),
      );
    }

    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard),
        side: BorderSide(color: kCardBorder(cs)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: children),
      ),
    );
  }
}

class _SummaryTile extends StatelessWidget {
  const _SummaryTile({required this.item, this.fallbackTap});

  final AppSummaryItem item;
  final VoidCallback? fallbackTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final onTap = item.onTap ?? fallbackTap;
    // 0 值弱化：数值与图标统一用 onSurfaceVariant；非零用主色。
    final accent = item.zero ? cs.onSurfaceVariant : cs.primary;

    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(item.icon, size: 18, color: accent),
          const SizedBox(height: 4),
          Text(
            item.value,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w800,
              height: 1.15,
              letterSpacing: -0.2,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: accent,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            item.label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              height: 1.2,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );

    return Semantics(
      container: true,
      button: onTap != null,
      label: '${item.label} ${item.value}',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(kRadiusControl),
        child: content,
      ),
    );
  }
}
