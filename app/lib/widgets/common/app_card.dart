// AppCard：统一卡片（DS2.0 漫射阴影 / 无硬边框 + kRadiusCard 圆角 + 默认内边距 kPadCard）。
//
// 方案 §3.2：替代各页面手写的 Container 卡片；`onTap` 可点、自带水波纹。

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';

class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.onTap,
    this.color,
  });

  /// 卡片内容。
  final Widget child;

  /// 内边距，默认 `EdgeInsets.all(kPadCard)`（DS2.0：16dp，更宽松留白）。
  final EdgeInsetsGeometry? padding;

  /// 外边距，默认 `EdgeInsets.only(bottom: kGapCard)`（与 CardTheme 一致）。
  final EdgeInsetsGeometry? margin;

  /// 点击回调；为 null 时卡片不可点（不渲染 InkWell 的点击态）。
  final VoidCallback? onTap;

  /// 背景色；null 时沿用 `CardTheme.color`（主主题里是浅色白 / 深色 `#1E293B`）。
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(kRadiusCard);
    final surface = color ?? Theme.of(context).cardTheme.color ?? cs.surface;
    final shape = RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: kCardBorder(cs)));

    return Container(
      margin: margin ?? const EdgeInsets.only(bottom: kGapCard),
      decoration: BoxDecoration(borderRadius: radius, boxShadow: kCardShadowOf(cs)),
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        color: surface,
        surfaceTintColor: Colors.transparent,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: radius,
          child: Padding(
            padding: padding ?? const EdgeInsets.all(kPadCard),
            child: child,
          ),
        ),
      ),
    );
  }
}
