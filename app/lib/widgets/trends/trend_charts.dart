// 趋势图 v2.0（交互趋势图）：内部绘制全部由 fl_chart 1.3.2 承担，对外保留 v1.6/v1.7 的
// 全部符号、构造参数与默认行为，并新增：
//   * 点选 / 长按 Tooltip：点数据点或扇区出现气泡（数值 + 日期 / 分类），
//     长按结束、拖动取消或点空白处收起；
//   * 双视角：`TrendViewScope`（`TrendViewMode.cashflow` 现金流视角 / `.net` 净消费视角）。
//     未包裹 `TrendViewScope` 时默认现金流视角，旧调用零改动；退款抵减口径见
//     `trend_view_math.dart`。
//
// 图表映射：
//   * `ExpenseTrendChart`  → fl_chart `LineChart`（支出/净消费折线 + 收入折线）
//   * `NetBarChart`        → fl_chart `BarChart`（各周期结余柱）
//   * `CategoryDonutChart` → fl_chart `PieChart`（环形图 + Widget 图例）
//   * `BudgetBarsChart`    → 逐行预算进度条（非坐标图，纯 Widget 实现；原 CustomPainter 移除）
//
// 视觉：DS 2.0 token（暖陶土 kTerracotta / 鼠尾草 kSage / 雾霾蓝 kMist / 珊瑚 kCoral，
// 超支/亏损 kDanger），深色模式对语义色向白色混合提亮 22%。

import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/report_service.dart';
import '../../theme/tokens.dart';
import 'trend_view_math.dart';

/// 分类占比统一配色（DS 2.0：暖陶土 / 鼠尾草 / 雾霾蓝 / 珊瑚 + 低饱和扩展色）。
/// 按 `TrendCategory.colorIndex` 取色，[trendColorForIndex] 取模防越界。
const List<Color> kTrendPalette = <Color>[
  kTerracotta,
  kSage,
  kMist,
  kCoral,
  Color(0xFFC2924F),
  Color(0xFF8E7AA6),
  Color(0xFF5E9A9A),
  Color(0xFF64748B),
];

/// 语义色：支出 / 净消费 = 暖陶土；收入 = 鼠尾草；亏损 / 超支 = 珊瑚红系。
const Color kTrendExpenseColor = kTerracotta;
const Color kTrendIncomeColor = kSage;
const Color kTrendLossColor = kDanger;
const Color kTrendWarnColor = kWarning;

/// 第 [index] 个分类色；[brightness] 为深色时向白色混合 22% 提升对比度。
Color trendColorForIndex(int index, {Brightness? brightness}) {
  final base = kTrendPalette[index.abs() % kTrendPalette.length];
  return brightness == Brightness.dark ? Color.lerp(base, Colors.white, 0.22)! : base;
}

Color _tone(Color c, Brightness b) => b == Brightness.dark ? Color.lerp(c, Colors.white, 0.22)! : c;

/// 左侧金额轴占位宽（与旧 CustomPainter 一致：折线 46，柱状 44→统一 46）。
const double _kLeftReserved = 46;

/// 折线图底部日期轴占位高。
const double _kBottomReserved = 22;

const double _kExpenseChartHeight = 200;
const double _kNetChartHeight = 152;
const double _kNetLabelHeight = 18;
const double _kDonutSize = 132;

// ============================================================================
// 通用：坐标轴取整 / 标签 / 圆点 / Tooltip
// ============================================================================

/// 向上取整到 1 / 2 / 2.5 / 5 × 10^n，保证金额轴刻度整齐。
double _niceCeil(double v) {
  if (!v.isFinite || v <= 0) return 1;
  final exp = (math.log(v) / math.ln10).floor();
  final base = math.pow(10, exp).toDouble();
  final f = v / base;
  final double nice;
  if (f <= 1) {
    nice = 1;
  } else if (f <= 2) {
    nice = 2;
  } else if (f <= 2.5) {
    nice = 2.5;
  } else if (f <= 5) {
    nice = 5;
  } else {
    nice = 10;
  }
  return nice * base;
}

String _axisLabel(double v) {
  if (v.abs() < 1e-9) return '0';
  return formatCompactMoney(v);
}

/// 为横轴挑选最多 [maxLabels] 个标签下标（含首尾，均匀分布）。
List<int> _xLabelIndexes(int n, {int maxLabels = 6}) {
  if (n <= 0) return const <int>[];
  if (n <= maxLabels) return <int>[for (var i = 0; i < n; i++) i];
  final picked = <int>{0, n - 1};
  final step = (n - 1) / (maxLabels - 1);
  for (var k = 1; k < maxLabels - 1; k++) {
    picked.add((k * step).round());
  }
  final list = picked.toList()..sort();
  return list;
}

/// 圆点显示策略：点数 ≤ 20 全显；点数多时只显选中点（保证 180 天日数据绘制流畅）。
FlDotData _dotData({
  required Color color,
  required Color ringColor,
  required int count,
  required int? selected,
  double radius = 2.2,
}) {
  final showAny = count <= 20 || selected != null;
  return FlDotData(
    show: showAny,
    checkToShowDot: (spot, bar) {
      if (selected == null) return count <= 20;
      return count <= 20 || spot.x.round() == selected;
    },
    getDotPainter: (spot, percent, bar, index) {
      final isSelected = selected != null && spot.x.round() == selected;
      return FlDotCirclePainter(
        radius: isSelected ? 4.4 : radius,
        color: color,
        strokeWidth: 1.4,
        strokeColor: ringColor,
      );
    },
  );
}

bool _isDismissEvent(FlTouchEvent event) =>
    event is FlLongPressEnd || event is FlPanEndEvent || event is FlPanCancelEvent || event is FlTapCancelEvent;

bool _isSelectEvent(FlTouchEvent event) =>
    event is FlTapUpEvent || event is FlLongPressStart || event is FlLongPressMoveUpdate;

/// 单个 Tooltip 行。
class _TipLine {
  final String text;
  final Color? dot;
  final bool strong;
  const _TipLine(this.text, {this.dot, this.strong = false});
}

/// 趋势图 Tooltip 气泡（Widget，而非画布文字：保证可被读屏与测试检索）。
class _ChartTip extends StatelessWidget {
  final String title;
  final String? subtitle;
  final List<_TipLine> lines;
  const _ChartTip({super.key, required this.title, this.subtitle, required this.lines});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = cs.onInverseSurface;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: cs.inverseSurface,
        borderRadius: BorderRadius.circular(10),
        boxShadow: const [
          BoxShadow(color: Color(0x33000000), blurRadius: 12, offset: Offset(0, 4)),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, height: 1.3, color: fg.withValues(alpha: 0.85)),
          ),
          if (subtitle != null && subtitle!.isNotEmpty)
            Text(
              subtitle!,
              style: TextStyle(fontSize: 10, height: 1.3, color: fg.withValues(alpha: 0.68)),
            ),
          const SizedBox(height: 3),
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (line.dot != null) ...<Widget>[
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(color: line.dot, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 5),
                  ],
                  Flexible(
                    child: Text(
                      line.text,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.3,
                        fontWeight: line.strong ? FontWeight.w700 : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 把 Tooltip 气泡锚定到数据点附近：优先在锚点上方，上方放不下放下方；
/// 水平方向夹在图表宽度内；宽度不足以容纳全部内容时自动换行，避免窄屏 / 大字体溢出。
class _TooltipLayoutDelegate extends SingleChildLayoutDelegate {
  final Offset anchor;
  final double maxTooltipWidth;
  final double gap;

  static const double _margin = 4.0;

  const _TooltipLayoutDelegate({
    required this.anchor,
    required this.maxTooltipWidth,
    this.gap = 10.0,
  });

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(maxWidth: math.max(80.0, maxTooltipWidth));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    const m = _margin;
    final maxDx = math.max(m, size.width - childSize.width - m);
    final dx = (anchor.dx - childSize.width / 2).clamp(m, maxDx).toDouble();
    var dy = anchor.dy - childSize.height - gap;
    if (dy < m) {
      final maxDy = math.max(m, size.height - childSize.height - m);
      dy = (anchor.dy + gap).clamp(m, maxDy).toDouble();
    }
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(covariant _TooltipLayoutDelegate oldDelegate) =>
      oldDelegate.anchor != anchor || oldDelegate.maxTooltipWidth != maxTooltipWidth || oldDelegate.gap != gap;
}

String _pointTitle(TrendPointModel p) => p.label.isNotEmpty ? p.label : p.key;

String? _pointSubtitle(TrendPointModel p) {
  final title = _pointTitle(p);
  if (p.key.isEmpty || p.key == title) return null;
  return p.key;
}

// ============================================================================
// 1) 支出趋势折线图（fl_chart LineChart）
// ============================================================================

/// 支出趋势折线图（支出 / 净消费 + 收入）。
///
/// 兼容 v1.7 构造：`ExpenseTrendChart(key: ..., points: ..., showIncome: ...)`。
/// v2.0 新增可选参数（均有默认值，旧调用无需改动）：
/// * [refunds]：`extractTrendRefunds` 得到的退款记录；净消费视角按桶抵减支出；
/// * [granularity]：`day` / `week` / `month`，仅用于桶缺少 `start`/`end` 时兜底匹配。
///
/// 视角取自祖先 [TrendViewScope]（默认 [TrendViewMode.cashflow]）。
class ExpenseTrendChart extends StatefulWidget {
  final List<TrendPointModel> points;
  final bool showIncome;
  final List<TrendRefund> refunds;
  final String granularity;

  const ExpenseTrendChart({
    super.key,
    required this.points,
    this.showIncome = true,
    this.refunds = const <TrendRefund>[],
    this.granularity = 'day',
  });

  @override
  State<ExpenseTrendChart> createState() => _ExpenseTrendChartState();
}

class _ExpenseTrendChartState extends State<ExpenseTrendChart> {
  int? _selected;
  TrendViewMode _mode = TrendViewMode.cashflow;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mode = TrendViewScope.modeOf(context);
    if (mode != _mode) {
      _mode = mode;
      _selected = null;
    }
  }

  @override
  void didUpdateWidget(covariant ExpenseTrendChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.points, widget.points) ||
        oldWidget.granularity != widget.granularity ||
        oldWidget.showIncome != widget.showIncome ||
        !identical(oldWidget.refunds, widget.refunds)) {
      _selected = null;
    }
  }

  void _onTouch(FlTouchEvent event, LineTouchResponse? response) {
    if (_isDismissEvent(event)) {
      if (_selected != null) setState(() => _selected = null);
      return;
    }
    if (!_isSelectEvent(event)) return;
    int? next;
    final spots = response?.lineBarSpots;
    if (spots != null && spots.isNotEmpty) {
      final i = spots.first.spotIndex;
      if (i >= 0 && i < widget.points.length) next = i;
    }
    if (next != _selected) setState(() => _selected = next);
  }

  List<_TipLine> _tipLines(TrendBucketView v, TrendViewMode mode, Color expenseColor, Color incomeColor, Color lossColor) {
    final lines = <_TipLine>[
      _TipLine(
        '${mode == TrendViewMode.net ? '净消费' : '支出'} ${formatMoney(v.expense)}',
        dot: v.expense >= 0 ? expenseColor : lossColor,
        strong: true,
      ),
    ];
    if (widget.showIncome) {
      lines.add(_TipLine('收入 ${formatMoney(v.income)}', dot: incomeColor));
    }
    lines.add(_TipLine('结余 ${formatMoney(v.net)}', dot: v.net >= 0 ? incomeColor : lossColor));
    if (v.refund > 0) {
      lines.add(
        _TipLine(mode == TrendViewMode.net ? '退款抵减 ${formatMoney(-v.refund)}' : '含退款入账 ${formatMoney(v.refund)}'),
      );
    }
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final brightness = theme.brightness;
    final mode = TrendViewScope.modeOf(context);
    final points = widget.points;
    final n = points.length;
    if (n == 0) {
      return Semantics(
        label: '支出趋势图，暂无数据',
        child: const SizedBox(height: _kExpenseChartHeight, width: double.infinity),
      );
    }
    final refundIndex = TrendRefundIndex.build(widget.refunds, points, granularity: widget.granularity);
    final views = <TrendBucketView>[
      for (final p in points) trendBucketView(p, refundIndex.refundFor(p), mode),
    ];
    final expenseColor = _tone(kTrendExpenseColor, brightness);
    final incomeColor = _tone(kTrendIncomeColor, brightness);
    final lossColor = _tone(kTrendLossColor, brightness);

    var maxV = 0.0;
    var minV = 0.0;
    for (final v in views) {
      if (v.expense > maxV) maxV = v.expense;
      if (widget.showIncome && v.income > maxV) maxV = v.income;
      if (v.expense < minV) minV = v.expense;
      if (widget.showIncome && v.income < minV) minV = v.income;
    }
    final yMax = _niceCeil(maxV <= 0 ? 100 : maxV);
    final yMin = minV < 0 ? -_niceCeil(-minV) : 0.0;
    final xMin = n == 1 ? -1.0 : 0.0;
    final xMax = n == 1 ? 1.0 : (n - 1).toDouble();
    final step = (yMax - yMin) / 4;
    final selected = (_selected != null && _selected! >= 0 && _selected! < n) ? _selected : null;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 3.0);
    final gridColor = cs.outlineVariant.withValues(alpha: 0.55);
    final zeroColor = cs.outlineVariant.withValues(alpha: 0.9);

    return RepaintBoundary(
      child: Semantics(
        label: '支出趋势图，共 $n 个周期',
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth.isFinite ? constraints.maxWidth : 320.0;
            const chartHeight = _kExpenseChartHeight;
            final usableW = math.max(1.0, width - _kLeftReserved);
            const usableH = chartHeight - _kBottomReserved;
            final maxLabels = width < 260 || textScale > 1.35 ? 4 : 6;
            final labelIdx = _xLabelIndexes(n, maxLabels: maxLabels).toSet();

            final bars = <LineChartBarData>[
              LineChartBarData(
                spots: <FlSpot>[for (var i = 0; i < n; i++) FlSpot(i.toDouble(), views[i].expense)],
                color: expenseColor,
                barWidth: 2.4,
                isStrokeCapRound: true,
                isCurved: false,
                dotData: _dotData(color: expenseColor, ringColor: cs.surface, count: n, selected: selected),
                belowBarData: BarAreaData(
                  show: true,
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[expenseColor.withValues(alpha: 0.22), expenseColor.withValues(alpha: 0.0)],
                  ),
                ),
              ),
              if (widget.showIncome)
                LineChartBarData(
                  spots: <FlSpot>[for (var i = 0; i < n; i++) FlSpot(i.toDouble(), views[i].income)],
                  color: incomeColor,
                  barWidth: 2.0,
                  isStrokeCapRound: true,
                  isCurved: false,
                  dotData: _dotData(color: incomeColor, ringColor: cs.surface, count: n, selected: selected, radius: 2.0),
                  belowBarData: BarAreaData(show: false),
                ),
            ];

            final data = LineChartData(
              minX: xMin,
              maxX: xMax,
              minY: yMin,
              maxY: yMax,
              lineBarsData: bars,
              borderData: FlBorderData(show: false),
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: step,
                getDrawingHorizontalLine: (value) => FlLine(
                  color: value.abs() < 1e-9 ? zeroColor : gridColor,
                  strokeWidth: 1,
                ),
              ),
              titlesData: FlTitlesData(
                show: true,
                topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                leftTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: _kLeftReserved,
                    interval: step,
                    getTitlesWidget: (value, meta) {
                      if (value < yMin - 0.001 || value > yMax + 0.001) return const SizedBox.shrink();
                      return SideTitleWidget(
                        meta: meta,
                        space: 6,
                        child: Text(
                          _axisLabel(value),
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(fontSize: 9.5, height: 1.2, color: cs.onSurfaceVariant),
                        ),
                      );
                    },
                  ),
                ),
                bottomTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: _kBottomReserved,
                    interval: 1,
                    getTitlesWidget: (value, meta) {
                      final i = value.round();
                      if ((value - i).abs() > 0.001 || i < 0 || i >= n || !labelIdx.contains(i)) {
                        return const SizedBox.shrink();
                      }
                      return SideTitleWidget(
                        meta: meta,
                        space: 6,
                        child: Text(
                          points[i].label,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(fontSize: 9.5, height: 1.2, color: cs.onSurfaceVariant),
                        ),
                      );
                    },
                  ),
                ),
              ),
              lineTouchData: LineTouchData(
                enabled: true,
                handleBuiltInTouches: false,
                touchSpotThreshold: 24,
                touchCallback: _onTouch,
              ),
            );

            Widget? tip;
            if (selected != null) {
              final i = selected;
              final fy = yMax > yMin ? ((views[i].expense - yMin) / (yMax - yMin)).clamp(0.0, 1.0) : 0.0;
              final anchor = Offset(
                n <= 1 ? _kLeftReserved + usableW / 2 : _kLeftReserved + (i / (n - 1)) * usableW,
                usableH * (1 - fy),
              );
              tip = Positioned.fill(
                child: IgnorePointer(
                  child: CustomSingleChildLayout(
                    delegate: _TooltipLayoutDelegate(
                      anchor: anchor,
                      maxTooltipWidth: math.min(260.0, math.max(120.0, width - 8)),
                    ),
                    child: _ChartTip(
                      key: const Key('trend-expense-tooltip'),
                      title: _pointTitle(points[i]),
                      subtitle: _pointSubtitle(points[i]),
                      lines: _tipLines(views[i], mode, expenseColor, incomeColor, lossColor),
                    ),
                  ),
                ),
              );
            }

            // fl_chart 的轴标题层位于图表之上，会吸收标题区域的点击；外层 Listener
            // 在任意 pointer down 时先收起旧气泡，随后若抬手命中数据点再由
            // fl_chart 的 tap / long press 回调重新选中。这样点轴标题、绘图区空白
            // 或卡片留白都能收起 Tooltip。
            return Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) {
                if (_selected != null) setState(() => _selected = null);
              },
              child: SizedBox(
                width: double.infinity,
                height: chartHeight,
                child: Stack(
                  children: <Widget>[
                    Positioned.fill(
                      child: LineChart(
                        data,
                        key: ValueKey<String>(
                          'trend-expense-line-${widget.granularity}-$n-${points.first.key}-${points.last.key}',
                        ),
                      ),
                    ),
                    ?tip,
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

// ============================================================================
// 2) 结余柱状图（fl_chart BarChart）
// ============================================================================

/// 各周期结余柱状图（收入 − 支出；两视角结余一致）。
///
/// 兼容 v1.7 构造：`NetBarChart(key: ..., points: ...)`。
/// v2.0 新增可选参数 [refunds] / [granularity]：仅用于 Tooltip 同时展示当前视角的
/// 支出 / 净消费与退款抵减；柱高（结余）不受视角影响。
class NetBarChart extends StatefulWidget {
  final List<TrendPointModel> points;
  final List<TrendRefund> refunds;
  final String granularity;

  const NetBarChart({
    super.key,
    required this.points,
    this.refunds = const <TrendRefund>[],
    this.granularity = 'day',
  });

  @override
  State<NetBarChart> createState() => _NetBarChartState();
}

class _NetBarChartState extends State<NetBarChart> {
  int? _selected;
  TrendViewMode _mode = TrendViewMode.cashflow;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mode = TrendViewScope.modeOf(context);
    if (mode != _mode) {
      _mode = mode;
      _selected = null;
    }
  }

  @override
  void didUpdateWidget(covariant NetBarChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.points, widget.points) ||
        oldWidget.granularity != widget.granularity ||
        !identical(oldWidget.refunds, widget.refunds)) {
      _selected = null;
    }
  }

  void _onTouch(FlTouchEvent event, BarTouchResponse? response) {
    if (_isDismissEvent(event)) {
      if (_selected != null) setState(() => _selected = null);
      return;
    }
    if (!_isSelectEvent(event)) return;
    int? next;
    final idx = response?.spot?.touchedBarGroupIndex;
    if (idx != null && idx >= 0 && idx < widget.points.length) next = idx;
    if (next != _selected) setState(() => _selected = next);
  }

  List<_TipLine> _tipLines(TrendBucketView v, TrendViewMode mode, Color posColor, Color negColor, Color expenseColor) {
    final lines = <_TipLine>[
      _TipLine('结余 ${formatMoney(v.net)}', dot: v.net >= 0 ? posColor : negColor, strong: true),
      _TipLine(
        '${mode == TrendViewMode.net ? '净消费' : '支出'} ${formatMoney(v.expense)}',
        dot: expenseColor,
      ),
      _TipLine('收入 ${formatMoney(v.income)}', dot: posColor),
    ];
    if (v.refund > 0) {
      lines.add(_TipLine(mode == TrendViewMode.net ? '退款抵减 ${formatMoney(-v.refund)}' : '含退款入账 ${formatMoney(v.refund)}'));
    }
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final brightness = theme.brightness;
    final mode = TrendViewScope.modeOf(context);
    final points = widget.points;
    final n = points.length;
    if (n == 0) {
      return Semantics(
        label: '结余柱状图，暂无数据',
        child: const SizedBox(height: _kNetChartHeight, width: double.infinity),
      );
    }
    final refundIndex = TrendRefundIndex.build(widget.refunds, points, granularity: widget.granularity);
    final views = <TrendBucketView>[
      for (final p in points) trendBucketView(p, refundIndex.refundFor(p), mode),
    ];
    final posColor = _tone(kTrendIncomeColor, brightness);
    final negColor = _tone(kTrendLossColor, brightness);
    final expenseColor = _tone(kTrendExpenseColor, brightness);

    var maxAbs = 0.0;
    for (final v in views) {
      final a = v.net.abs();
      if (a > maxAbs) maxAbs = a;
    }
    final yMax = _niceCeil(maxAbs <= 0 ? 100 : maxAbs);
    final yMin = -yMax;
    final selected = (_selected != null && _selected! >= 0 && _selected! < n) ? _selected : null;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 3.0);
    final gridColor = cs.outlineVariant.withValues(alpha: 0.55);
    final zeroColor = cs.outlineVariant.withValues(alpha: 0.9);

    return RepaintBoundary(
      child: Semantics(
        label: '结余柱状图，共 $n 个周期',
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth.isFinite ? constraints.maxWidth : 320.0;
            const totalHeight = _kNetChartHeight;
            const chartHeight = totalHeight - _kNetLabelHeight;
            final usableW = math.max(1.0, width - _kLeftReserved);
            final slot = usableW / n;
            final barW = math.min(20.0, math.max(3.0, slot * 0.55));
            final eachSpace = (usableW - n * barW) / (2 * n);
            double anchorX(int i) => _kLeftReserved + eachSpace * (2 * i + 1) + barW * (i + 0.5);
            double pixelY(double value) {
              final fy = ((value - yMin) / (yMax - yMin)).clamp(0.0, 1.0);
              return chartHeight * (1 - fy);
            }

            final groups = <BarChartGroupData>[
              for (var i = 0; i < n; i++)
                BarChartGroupData(
                  x: i,
                  barRods: <BarChartRodData>[
                    BarChartRodData(
                      fromY: 0,
                      toY: views[i].net,
                      color: views[i].net >= 0 ? posColor : negColor,
                      width: barW,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ],
                ),
            ];

            final data = BarChartData(
              alignment: BarChartAlignment.spaceAround,
              barGroups: groups,
              minY: yMin,
              maxY: yMax,
              borderData: FlBorderData(show: false),
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: yMax,
                getDrawingHorizontalLine: (value) => FlLine(
                  color: value.abs() < 1e-9 ? zeroColor : gridColor,
                  strokeWidth: 1,
                ),
              ),
              titlesData: FlTitlesData(
                show: true,
                topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                bottomTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
                leftTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: _kLeftReserved,
                    interval: yMax,
                    getTitlesWidget: (value, meta) {
                      if (value < yMin - 0.001 || value > yMax + 0.001) return const SizedBox.shrink();
                      return SideTitleWidget(
                        meta: meta,
                        space: 6,
                        child: Text(
                          _axisLabel(value),
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(fontSize: 9.5, height: 1.2, color: cs.onSurfaceVariant),
                        ),
                      );
                    },
                  ),
                ),
              ),
              barTouchData: BarTouchData(
                enabled: true,
                handleBuiltInTouches: false,
                touchExtraThreshold: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
                touchCallback: _onTouch,
              ),
            );

            final maxLabels = width < 260 || textScale > 1.35 ? 4 : 6;
            final labelIdx = _xLabelIndexes(n, maxLabels: maxLabels).toSet();

            Widget? tip;
            if (selected != null) {
              tip = Positioned.fill(
                child: IgnorePointer(
                  child: CustomSingleChildLayout(
                    delegate: _TooltipLayoutDelegate(
                      anchor: Offset(anchorX(selected), pixelY(views[selected].net)),
                      maxTooltipWidth: math.min(260.0, math.max(120.0, width - 8)),
                    ),
                    child: _ChartTip(
                      key: const Key('trend-net-tooltip'),
                      title: _pointTitle(points[selected]),
                      subtitle: _pointSubtitle(points[selected]),
                      lines: _tipLines(views[selected], mode, posColor, negColor, expenseColor),
                    ),
                  ),
                ),
              );
            }

            // 同折线图：外层 Listener 保证点击轴标题 / 留白也能收起气泡，
            // 命中柱体时由 BarChart 的 tap / long press 回调重新选中。
            return Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) {
                if (_selected != null) setState(() => _selected = null);
              },
              child: SizedBox(
                width: double.infinity,
                height: totalHeight,
                child: Stack(
                  children: <Widget>[
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      height: chartHeight,
                      child: BarChart(
                        data,
                        key: ValueKey<String>(
                          'trend-net-bars-${widget.granularity}-$n-${points.first.key}-${points.last.key}',
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      top: chartHeight,
                      height: _kNetLabelHeight,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: <Widget>[
                          for (final i in labelIdx)
                            Positioned(
                              left: math.max(0.0, anchorX(i) - 40),
                              width: 80,
                              top: 2,
                              child: Center(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    points[i].label,
                                    maxLines: 1,
                                    softWrap: false,
                                    style: TextStyle(fontSize: 9.5, height: 1.2, color: cs.onSurfaceVariant),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    ?tip,
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

// ============================================================================
// 3) 分类占比环形图（fl_chart PieChart + Widget 图例）
// ============================================================================

/// 分类占比环形图。
///
/// 兼容 v1.7 构造：`CategoryDonutChart(key: ..., categories: ..., total: ...)`。
/// v2.0 新增可选 [centerLabel]（默认「总支出」；净消费视角传入「净消费」）。
/// 净消费视角下调用方应传入 `trendNetCategories(...)` 的结果。
/// 视觉：`PieChart`（内半径 32 / 环宽 20 / 扇区间隔 2 / 从 12 点方向顺时针）+
/// 中心合计 + 右侧 Widget 图例（前 6 项 + 「另有 N 个分类」）。
class CategoryDonutChart extends StatefulWidget {
  final List<TrendCategory> categories;
  final double total;
  final String centerLabel;

  const CategoryDonutChart({
    super.key,
    required this.categories,
    required this.total,
    this.centerLabel = '总支出',
  });

  @override
  State<CategoryDonutChart> createState() => _CategoryDonutChartState();
}

class _CategoryDonutChartState extends State<CategoryDonutChart> {
  int? _selected;
  Offset? _touch;
  TrendViewMode _mode = TrendViewMode.cashflow;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mode = TrendViewScope.modeOf(context);
    if (mode != _mode) {
      _mode = mode;
      _selected = null;
      _touch = null;
    }
  }

  @override
  void didUpdateWidget(covariant CategoryDonutChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.categories, widget.categories) ||
        oldWidget.total != widget.total ||
        oldWidget.centerLabel != widget.centerLabel) {
      _selected = null;
      _touch = null;
    }
  }

  void _onTouch(FlTouchEvent event, PieTouchResponse? response, int count) {
    if (_isDismissEvent(event)) {
      if (_selected != null || _touch != null) {
        setState(() {
          _selected = null;
          _touch = null;
        });
      }
      return;
    }
    if (!_isSelectEvent(event)) return;
    final idx = response?.touchedSection?.touchedSectionIndex;
    final pos = event.localPosition ?? response?.touchLocation;
    int? next;
    if (idx != null && idx >= 0 && idx < count) next = idx;
    if (next == null) {
      if (_selected != null || _touch != null) {
        setState(() {
          _selected = null;
          _touch = null;
        });
      }
      return;
    }
    setState(() {
      _selected = next;
      _touch = pos ?? _touch ?? const Offset(_kDonutSize / 2, _kDonutSize / 2);
    });
  }

  Widget _legendRow(BuildContext context, TrendCategory c, Color color, bool active) {
    final cs = Theme.of(context).colorScheme;
    final negative = c.amount < 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  c.category,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    height: 1.25,
                    color: active ? cs.primary : (negative ? cs.error : cs.onSurface),
                  ),
                ),
                const SizedBox(height: 1),
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      '${c.sharePct.toStringAsFixed(1)}%',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      formatMoney(c.amount),
                      style: TextStyle(fontSize: 11.5, height: 1.25, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final brightness = theme.brightness;
    final visible = <TrendCategory>[
      for (final c in widget.categories)
        if (c.amount.abs() > 0.0001) c,
    ];
    final sumAbs = visible.fold<double>(0, (a, c) => a + c.amount.abs());
    Color colorOf(TrendCategory c) => c.category == kTrendRefundOffsetLabel
        ? _tone(kTrendLossColor, brightness)
        : trendColorForIndex(c.colorIndex, brightness: brightness);
    final selected = (_selected != null && _selected! >= 0 && _selected! < visible.length) ? _selected : null;

    final PieChartData pieData = sumAbs <= 0
        ? PieChartData(
            sections: <PieChartSectionData>[
              PieChartSectionData(
                value: 1,
                color: cs.surfaceContainerHighest,
                radius: 20,
                showTitle: false,
              ),
            ],
            centerSpaceRadius: 32,
            sectionsSpace: 0,
            startDegreeOffset: -90,
            pieTouchData: PieTouchData(enabled: false),
          )
        : PieChartData(
            sections: <PieChartSectionData>[
              for (final c in visible)
                PieChartSectionData(
                  value: c.amount.abs(),
                  color: colorOf(c),
                  radius: 20,
                  showTitle: false,
                ),
            ],
            centerSpaceRadius: 32,
            sectionsSpace: 2,
            startDegreeOffset: -90,
            pieTouchData: PieTouchData(
              enabled: true,
              touchCallback: (event, response) => _onTouch(event, response, visible.length),
            ),
          );

    final donut = SizedBox(
      width: _kDonutSize,
      height: _kDonutSize,
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: PieChart(
              pieData,
              key: ValueKey<String>('trend-category-pie-${visible.length}'),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    SizedBox(
                      width: 60,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          formatMoney(widget.total),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            height: 1.15,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      widget.centerLabel,
                      maxLines: 1,
                      style: TextStyle(fontSize: 10.5, height: 1.2, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );

    final legendItems = visible.take(6).toList();
    final more = visible.length - legendItems.length;

    return RepaintBoundary(
      child: Semantics(
        label: '分类占比环形图，共 ${visible.length} 个分类',
        child: LayoutBuilder(
          builder: (context, constraints) {
            final bounded = constraints.hasBoundedWidth && constraints.maxWidth.isFinite;
            final width = bounded ? constraints.maxWidth : 300.0;
            final tipW = math.min(240.0, math.max(120.0, width - 8));
            Widget? tip;
            if (selected != null && _touch != null) {
              final c = visible[selected];
              tip = Positioned.fill(
                child: IgnorePointer(
                  child: CustomSingleChildLayout(
                    delegate: _TooltipLayoutDelegate(anchor: _touch!, maxTooltipWidth: tipW, gap: 8),
                    child: _ChartTip(
                      key: const Key('trend-category-tooltip'),
                      title: c.category,
                      lines: <_TipLine>[
                        _TipLine('金额 ${formatMoney(c.amount)}', dot: colorOf(c), strong: true),
                        _TipLine('占比 ${c.sharePct.toStringAsFixed(1)}%'),
                        if (c.count > 0) _TipLine('笔数 ${c.count}'),
                      ],
                    ),
                  ),
                ),
              );
            }
            return Stack(
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    donut,
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          for (var i = 0; i < legendItems.length; i++)
                            _legendRow(
                              context,
                              legendItems[i],
                              colorOf(legendItems[i]),
                              selected != null && visible[selected] == legendItems[i],
                            ),
                          if (more > 0)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                '另有 $more 个分类',
                                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                ?tip,
              ],
            );
          },
        ),
      ),
    );
  }
}

// ============================================================================
// 4) 预算进度条（纯 Widget 实现；非坐标图）
// ============================================================================

/// 分类预算进度条列表。
///
/// 兼容 v1.7 构造：`BudgetBarsChart(key: ..., items: ...)`。
/// v2.0 起由旧 CustomPainter 改为原生 Widget（Wrap 文本 + `LinearProgressIndicator`），
/// 无自绘代码；颜色语义：正常 = 暖陶土、接近上限（≥80%）= 珊瑚、超支 = kDanger，
/// 深色模式自动提亮。数值由调用方按当前视角换算（净消费视角见 `trendBudgetForMode`）。
class BudgetBarsChart extends StatelessWidget {
  final List<TrendBudgetItem> items;

  const BudgetBarsChart({super.key, required this.items});

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final brightness = theme.brightness;
    final normal = _tone(kTrendExpenseColor, brightness);
    final warn = _tone(kTrendWarnColor, brightness);
    final over = _tone(kTrendLossColor, brightness);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (var i = 0; i < items.length; i++)
          Padding(
            padding: EdgeInsets.only(bottom: i == items.length - 1 ? 0 : 10),
            child: _BudgetRow(
              key: ValueKey<String>('trend-budget-item-$i'),
              item: items[i],
              normalColor: normal,
              warnColor: warn,
              overColor: over,
            ),
          ),
      ],
    );
  }
}

class _BudgetRow extends StatelessWidget {
  final TrendBudgetItem item;
  final Color normalColor;
  final Color warnColor;
  final Color overColor;

  const _BudgetRow({
    super.key,
    required this.item,
    required this.normalColor,
    required this.warnColor,
    required this.overColor,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ratio = item.budget > 0
        ? (item.spent / item.budget).clamp(0.0, 1.0).toDouble()
        : (item.overBudget ? 1.0 : 0.0);
    final color = item.overBudget ? overColor : (item.nearLimit ? warnColor : normalColor);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 2,
          children: <Widget>[
            Text(
              item.category,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, height: 1.3, color: cs.onSurface),
            ),
            Text(
              '${formatMoney(item.spent)} / ${formatMoney(item.budget)}',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.3,
                color: item.overBudget ? cs.error : cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 8,
            backgroundColor: cs.surfaceContainerHighest,
            color: color,
          ),
        ),
      ],
    );
  }
}
