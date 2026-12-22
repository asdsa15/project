// 7 天健康趋势：纯 CustomPaint 柱状图（不引入任何图表包）。
//
// 约定：
//  - 7 天时间轴由 buildHealthTrendSlots 生成（含缺失日，day == null）；
//  - 缺失日不画柱，只在对应列画空心圆，下方数值标签显示「—」——绝不按 0 处理；
//  - 真实记录的 0 仍画一段最小高度的小柱，下方标签显示「0」，与缺失可区分；
//  - 指标可切换：步数 / 静息心率 / 睡眠评分 / 睡眠时长（分钟）。

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../services/health_service.dart';

/// 趋势图可切换的指标。
enum HealthTrendMetric {
  steps('步数', '步'),
  restingHr('静息心率', '次/分'),
  sleepScore('睡眠评分', '分'),
  sleepMinutes('睡眠时长', '分钟');

  const HealthTrendMetric(this.label, this.unit);

  final String label;
  final String unit;

  /// 从一天的数据里取该指标的值；当天缺失或无该指标 → null（不补 0）。
  int? valueOf(HealthDay? day) {
    if (day == null) return null;
    switch (this) {
      case HealthTrendMetric.steps:
        return day.steps;
      case HealthTrendMetric.restingHr:
        return day.restingHr;
      case HealthTrendMetric.sleepScore:
        return day.sleepScore;
      case HealthTrendMetric.sleepMinutes:
        return day.sleepMinutes;
    }
  }

  /// 图表列下的短标签：缺失为「—」，步数过万缩写为「x.x万」。
  String shortLabel(int? v) {
    if (v == null) return '—';
    if (this == HealthTrendMetric.steps && v.abs() >= 10000) {
      return '${(v / 10000).toStringAsFixed(1)}万';
    }
    if (this == HealthTrendMetric.sleepMinutes) return '$v分';
    return '$v';
  }
}

Color _metricColor(HealthTrendMetric metric, ColorScheme cs) {
  switch (metric) {
    case HealthTrendMetric.steps:
      return const Color(0xFF2B8CE6);
    case HealthTrendMetric.restingHr:
      return const Color(0xFFE5534B);
    case HealthTrendMetric.sleepScore:
      return const Color(0xFF7C5CE6);
    case HealthTrendMetric.sleepMinutes:
      return const Color(0xFF2E9E7E);
  }
}

/// 7 天趋势卡内容：标题 + 指标切换 + CustomPaint 图表 + 日期/数值标签 + 缺失说明。
class HealthTrendChart extends StatefulWidget {
  const HealthTrendChart({
    super.key,
    required this.slots,
    this.initialMetric = HealthTrendMetric.steps,
    this.title = '近 7 天趋势',
  });

  /// 时间升序的 7 个槽位（来自 buildHealthTrendSlots）。
  final List<HealthTrendSlot> slots;
  final HealthTrendMetric initialMetric;
  final String title;

  @override
  State<HealthTrendChart> createState() => _HealthTrendChartState();
}

class _HealthTrendChartState extends State<HealthTrendChart> {
  late HealthTrendMetric _metric = widget.initialMetric;

  @override
  void didUpdateWidget(covariant HealthTrendChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialMetric != widget.initialMetric) {
      _metric = widget.initialMetric;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final metric = _metric;
    final color = _metricColor(metric, cs);
    final slots = widget.slots;
    final values = <int?>[for (final s in slots) metric.valueOf(s.day)];
    final hasAny = values.any((v) => v != null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(widget.title, style: theme.textTheme.titleMedium)),
            if (slots.length > 1)
              Text(
                '${slots.first.label} – ${slots.last.label}',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final m in HealthTrendMetric.values)
              ChoiceChip(
                key: Key('health-trend-metric-${m.name}'),
                label: Text(m.label),
                selected: metric == m,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                labelStyle: TextStyle(fontSize: 11.5, fontWeight: metric == m ? FontWeight.w600 : FontWeight.w400),
                onSelected: (_) {
                  if (_metric != m) setState(() => _metric = m);
                },
              ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 128,
          width: double.infinity,
          child: CustomPaint(
            key: Key('health-trend-canvas-${metric.name}'),
            painter: HealthTrendPainter(
              values: values,
              barColor: color,
              gridColor: cs.outlineVariant.withValues(alpha: 0.4),
              missingColor: cs.onSurfaceVariant.withValues(alpha: 0.35),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < slots.length; i++)
              Expanded(
                child: _TrendDayLabel(
                  slot: slots[i],
                  metric: metric,
                  value: i < values.length ? values[i] : null,
                ),
              ),
          ],
        ),
        if (!hasAny)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '近 ${slots.length} 天暂无${metric.label}记录',
              key: const Key('health-trend-empty-hint'),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          '柱高按所选指标缩放；「—」表示当天暂无数据，不按 0 计。',
          style: TextStyle(fontSize: 11, height: 1.4, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _TrendDayLabel extends StatelessWidget {
  const _TrendDayLabel({required this.slot, required this.metric, required this.value});

  final HealthTrendSlot slot;
  final HealthTrendMetric metric;
  final int? value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final missing = value == null;
    return Column(
      key: Key('health-trend-day-${slot.date}'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          slot.label,
          maxLines: 1,
          style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            metric.shortLabel(value),
            key: Key('health-trend-value-${slot.date}'),
            maxLines: 1,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: missing ? cs.onSurfaceVariant : cs.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}

/// 纯 CustomPaint 柱状图：缺失日画空心圆占位（不画柱），0 值画最小可见柱。
class HealthTrendPainter extends CustomPainter {
  const HealthTrendPainter({
    required this.values,
    required this.barColor,
    required this.gridColor,
    required this.missingColor,
  });

  /// 与时间轴一一对应的数值；null = 当天缺失。
  final List<int?> values;
  final Color barColor;
  final Color gridColor;
  final Color missingColor;

  @override
  void paint(Canvas canvas, Size size) {
    final n = values.length;
    if (n == 0 || size.width <= 0 || size.height <= 0) return;

    const plotTop = 6.0;
    final plotBottom = size.height - 2.0;
    final plotH = plotBottom - plotTop;
    if (plotH <= 0) return;

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    // 顶部 / 中部 / 底部三条基准线；底部即 0 基线。
    for (final f in const [0.0, 0.5, 1.0]) {
      final y = plotTop + plotH * f;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    final colW = size.width / n;
    final barW = (colW * 0.46).clamp(6.0, 26.0);
    final nonNull = values.whereType<int>().toList();
    final maxV = nonNull.isEmpty ? 0 : nonNull.reduce((a, b) => a > b ? a : b);

    for (var i = 0; i < n; i++) {
      final cx = colW * i + colW / 2;
      final v = values[i];
      if (v == null) {
        // 缺失日：只画空心圆占位，不画柱（避免被误读成 0）。
        final ring = Paint()
          ..color = missingColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4;
        canvas.drawCircle(Offset(cx, plotBottom - plotH * 0.16), 5, ring);
        continue;
      }
      final ratio = maxV <= 0 ? 0.0 : (v / maxV).clamp(0.0, 1.0);
      var h = plotH * ratio;
      if (h < 3) h = 3; // 真实 0 也画最小可见柱，与缺失的空心圆区分。
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(cx - barW / 2, plotBottom - h, barW, h),
        Radius.circular(barW < 8 ? barW / 2 : 4),
      );
      canvas.drawRRect(rect, Paint()..color = barColor);
    }
  }

  @override
  bool shouldRepaint(covariant HealthTrendPainter oldDelegate) {
    return !listEquals(oldDelegate.values, values) ||
        oldDelegate.barColor != barColor ||
        oldDelegate.gridColor != gridColor ||
        oldDelegate.missingColor != missingColor;
  }
}
