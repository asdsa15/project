// 首页沿用 flutter/material.dart（Theme/MaterialLocalizations/ScaffoldMessenger
// 与 home_view 一致）；SDK 对该 import 的弃用提示不适用于本次改动。
// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import 'home_focus_model.dart';

/// 首页顶部的「现在做什么」聚焦卡。
///
/// 只负责展示 [HomeFocusProjection] 与上报点击，不自己取数/导航：
/// - 主事项突出显示（“现在做什么”+“为什么现在处理”标签+标题+截止/来源）；
/// - 下面最多两行摘要，用细分隔线隔开；
/// - 颜色全部来自当前 [ColorScheme]/[ThemeData]，暗色/亮色均跟随主题；
/// - 没有固定高度或横向定宽，360dp 窄屏与大字号下标题换行、元信息用
///   [Wrap] 折行，不会溢出；
/// - 整卡是不可滚动的 [Column]，不引入嵌套滚动，不改变首页滚动位置。
class HomeFocusCard extends StatelessWidget {
  const HomeFocusCard({
    super.key,
    required this.projection,
    required this.onTap,
  });

  final HomeFocusProjection projection;

  /// 点击主事项或摘要时回调，携带被点的具体事项（用于直达对应记录）。
  final ValueChanged<HomeFocusItem> onTap;

  @override
  Widget build(BuildContext context) {
    final primary = projection.primary;
    // 没有主事项时整卡不渲染（不出现“只有摘要没有主事项”）。
    if (primary == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final ink = cs.onSurface;
    final inkSecondary = cs.onSurfaceVariant;
    final hairline = Color.lerp(cs.outlineVariant, cs.surface, 0.35)!;
    final radius = BorderRadius.circular(18);

    return Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: dark
            ? null
            : <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      child: Material(
        color: cs.surfaceContainerLow,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: radius,
            border: dark ? Border.all(color: hairline) : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _FocusPrimaryTile(
                item: primary,
                dark: dark,
                onTap: () => onTap(primary),
              ),
              for (var i = 0; i < projection.summaries.length; i++) ...<Widget>[
                Divider(height: 1, thickness: 1, color: hairline),
                _FocusSummaryTile(
                  key: ValueKey<String>('home_focus_summary_$i'),
                  item: projection.summaries[i],
                  ink: ink,
                  inkSecondary: inkSecondary,
                  onTap: () => onTap(projection.summaries[i]),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _FocusPrimaryTile extends StatelessWidget {
  const _FocusPrimaryTile({
    required this.item,
    required this.dark,
    required this.onTap,
  });

  final HomeFocusItem item;
  final bool dark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final accent = _accentFor(item.tier, cs);
    final chipBg = _softFor(_containerFor(item.tier, cs), cs, dark);
    final meta = <String>[
      if (_nonEmpty(item.subtitle)) item.subtitle!,
      if (item.dueLabel != null) item.dueLabel!,
    ];

    return Semantics(
      button: true,
      label: '现在做什么，${item.chipLabel}，${item.title}，去处理',
      excludeSemantics: true,
      child: InkWell(
        key: const ValueKey<String>('home_focus_primary'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    '现在做什么',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.4,
                    ),
                  ),
                  _WhyChip(
                    label: item.chipLabel,
                    foreground: accent,
                    background: chipBg,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: cs.onSurface,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      Icons.arrow_forward_rounded,
                      size: 20,
                      color: accent,
                    ),
                  ),
                ],
              ),
              if (meta.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    for (var i = 0; i < meta.length; i++) ...<Widget>[
                      if (i > 0)
                        Text(
                          '·',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      Text(
                        meta[i],
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: i == 0 && item.subtitle == null
                              ? accent
                              : cs.onSurfaceVariant,
                          fontWeight: i == 0 && item.subtitle == null
                              ? FontWeight.w600
                              : null,
                        ),
                      ),
                    ],
                  ],
                ),
              ],
              const SizedBox(height: 10),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    '去处理',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(Icons.chevron_right_rounded, size: 18, color: accent),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FocusSummaryTile extends StatelessWidget {
  const _FocusSummaryTile({
    super.key,
    required this.item,
    required this.ink,
    required this.inkSecondary,
    required this.onTap,
  });

  final HomeFocusItem item;
  final Color ink;
  final Color inkSecondary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final accent = _accentFor(item.tier, cs);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: ink,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Wrap(
                    spacing: 6,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        item.chipLabel,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: accent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (item.dueLabel != null)
                        Text(
                          item.dueLabel!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: inkSecondary,
                          ),
                        ),
                      if (_nonEmpty(item.subtitle))
                        Text(
                          item.subtitle!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: inkSecondary,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 20, color: inkSecondary),
          ],
        ),
      ),
    );
  }
}

class _WhyChip extends StatelessWidget {
  const _WhyChip({
    required this.label,
    required this.foreground,
    required this.background,
  });

  final String label;
  final Color foreground;
  final Color background;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelSmall;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          label,
          style: style?.copyWith(
            color: foreground,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

Color _accentFor(HomeFocusTier tier, ColorScheme cs) {
  switch (tier) {
    case HomeFocusTier.confirmation:
      return cs.primary;
    case HomeFocusTier.today:
      return cs.error;
    case HomeFocusTier.approaching:
      return cs.tertiary;
  }
}

Color _containerFor(HomeFocusTier tier, ColorScheme cs) {
  switch (tier) {
    case HomeFocusTier.confirmation:
      return cs.primaryContainer;
    case HomeFocusTier.today:
      return cs.errorContainer;
    case HomeFocusTier.approaching:
      return cs.tertiaryContainer;
  }
}

Color _softFor(Color base, ColorScheme cs, bool dark) =>
    Color.lerp(base, cs.surface, dark ? 0.55 : 0.35)!;

bool _nonEmpty(String? value) => value != null && value.trim().isNotEmpty;
