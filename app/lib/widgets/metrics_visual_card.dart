import 'dart:math' as math;
import 'package:flutter/material.dart';

/// 昨日睡眠（水波圆球）与屏幕使用时长（彩色渐变横栏）可视化卡片
class MetricsVisualCard extends StatelessWidget {
  final Map<String, dynamic>? latestMetric;
  final VoidCallback? onAutoCapture;
  final VoidCallback? onManualEdit;

  const MetricsVisualCard({
    super.key,
    required this.latestMetric,
    this.onAutoCapture,
    this.onManualEdit,
  });

  @override
  Widget build(BuildContext context) {
    final sleepMin = (latestMetric?['sleep_duration_min'] as num?)?.toInt() ?? 0;
    final screenMin = (latestMetric?['screen_time_min'] as num?)?.toInt() ?? 0;
    final dateLabel = latestMetric?['metric_date']?.toString() ?? '暂无记录';

    final sleepHours = sleepMin / 60.0;
    final screenHours = screenMin / 60.0;
    final sleepRatio = (sleepHours / 8.0).clamp(0.0, 1.0);
    final screenRatio = (screenHours / 8.0).clamp(0.0, 1.0);

    final screenColor = screenHours <= 3.0
        ? const Color(0xFF2E9E6B)
        : screenHours <= 5.0
            ? const Color(0xFFF09A2E)
            : const Color(0xFFE05252);
    final screenTag = screenMin == 0
        ? '未记录'
        : screenHours <= 3.0
            ? '克制'
            : screenHours <= 5.0
                ? '适中'
                : '偏高';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.insights_outlined, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '作息与屏幕（$dateLabel）',
                    style: Theme.of(context).textTheme.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: '自动采集昨日屏幕时长',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.phone_android, size: 20),
                  onPressed: onAutoCapture,
                ),
                IconButton(
                  tooltip: '手动录入',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: onManualEdit,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                // 左侧：睡眠水波圆球
                SizedBox(
                  width: 96,
                  height: 96,
                  child: CustomPaint(
                    painter: _LiquidCirclePainter(
                      ratio: sleepRatio,
                      color: sleepHours >= 7.0 ? const Color(0xFF2B8CE6) : const Color(0xFF6B7FD7),
                    ),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            sleepMin > 0 ? '${sleepHours.toStringAsFixed(1)}h' : '--',
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                          ),
                          const Text('睡眠/8h', style: TextStyle(fontSize: 11)),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                // 右侧：彩色横栏（屏幕时长 + 睡眠达标进度）
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Text('屏幕使用', style: TextStyle(fontWeight: FontWeight.w600)),
                          const Spacer(),
                          Text(
                            screenMin > 0 ? '${screenHours.toStringAsFixed(1)}h · $screenTag' : '待采集',
                            style: TextStyle(fontSize: 12, color: screenColor, fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          height: 14,
                          color: Colors.grey.withValues(alpha: 0.18),
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: screenRatio == 0 ? 0.04 : screenRatio,
                            child: Container(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [const Color(0xFF38B884), screenColor],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          const Text('睡眠达标', style: TextStyle(fontWeight: FontWeight.w600)),
                          const Spacer(),
                          Text(
                            sleepMin > 0 ? '${(sleepRatio * 100).round()}%' : '待录入',
                            style: const TextStyle(fontSize: 12, color: Color(0xFF2B8CE6), fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          height: 12,
                          color: Colors.grey.withValues(alpha: 0.18),
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: sleepRatio == 0 ? 0.04 : sleepRatio,
                            child: Container(
                              decoration: const BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [Color(0xFF4ECDC4), Color(0xFF2B8CE6)],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _LiquidCirclePainter extends CustomPainter {
  final double ratio;
  final Color color;

  _LiquidCirclePainter({required this.ratio, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 3;

    // 外圈底色
    final bgPaint = Paint()..color = color.withValues(alpha: 0.12);
    canvas.drawCircle(center, radius, bgPaint);

    // 裁剪圆形绘制液面水波
    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: center, radius: radius)));

    final waterHeight = size.height * (1.0 - ratio);
    final wavePath = Path()..moveTo(0, size.height);
    wavePath.lineTo(0, waterHeight);
    for (double x = 0; x <= size.width; x += 2) {
      final y = waterHeight + math.sin((x / size.width) * 2 * math.pi) * 4;
      wavePath.lineTo(x, y);
    }
    wavePath.lineTo(size.width, size.height);
    wavePath.close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color.withValues(alpha: 0.45), color.withValues(alpha: 0.72)],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
    canvas.drawPath(wavePath, fillPaint);
    canvas.restore();

    // 圆环描边
    final borderPaint = Paint()
      ..color = color.withValues(alpha: 0.75)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    canvas.drawCircle(center, radius, borderPaint);
  }

  @override
  bool shouldRepaint(covariant _LiquidCirclePainter oldDelegate) =>
      oldDelegate.ratio != ratio || oldDelegate.color != color;
}
