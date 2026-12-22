// 健康指标卡（步数 / 静息心率 / 睡眠评分+时长）。
//
// 约定：value 为 null 表示该指标「暂无数据」——直接显示「暂无数据」，
// 绝不显示 0（真实记录的 0 才会走 value != null 分支）；secondaryValue 为 null 时
// 显示「<secondaryLabel>：暂无数据」。

import 'package:flutter/material.dart';

class HealthMetricCard extends StatelessWidget {
  const HealthMetricCard({
    super.key,
    required this.title,
    required this.icon,
    required this.value,
    this.unit,
    this.secondaryLabel,
    this.secondaryValue,
    this.accent,
  });

  /// 指标名：步数 / 静息心率 / 睡眠。
  final String title;
  final IconData icon;

  /// 主数值文本；null 表示缺失（显示「暂无数据」）。
  final String? value;
  final String? unit;

  /// 副行（如睡眠卡的「时长」）；secondaryLabel 为 null 时不渲染副行。
  final String? secondaryLabel;

  /// 副行数值文本；null 表示缺失。
  final String? secondaryValue;
  final Color? accent;

  bool get _missing => value == null;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final color = accent ?? cs.primary;
    final valueText = _missing ? '暂无数据' : '$value${unit == null || unit!.isEmpty ? '' : ' $unit'}';
    final secondaryText = secondaryLabel == null
        ? null
        : '$secondaryLabel：${secondaryValue ?? '暂无数据'}';

    return Semantics(
      container: true,
      label: '$title $valueText${secondaryText == null ? '' : '，$secondaryText'}',
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 11),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 15, color: color),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (_missing)
                Text(
                  '暂无数据',
                  key: Key('health-card-$title-暂无数据'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                )
              else
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        value!,
                        style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, height: 1.15, color: color),
                      ),
                      if (unit != null && unit!.isNotEmpty) ...[
                        const SizedBox(width: 3),
                        Text(unit!, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                      ],
                    ],
                  ),
                ),
              if (secondaryText != null) ...[
                const SizedBox(height: 5),
                Text(
                  secondaryText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.3,
                    color: secondaryValue == null ? cs.onSurfaceVariant : cs.onSurface,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
