// LifeOS v2.4 · 记账抬头七日支出迷你柱形图（对照 Cashew / ezBookkeeping 信息层次设计）。
//
// - 按真实已确认支出金额等比缩放（无数据时显示平缓基线，不造假数据）；
// - 今天高亮，点按任意柱体回调查看具体日期与金额；
// - 纯 Flutter 绘制，零额外依赖。
import 'package:flutter/material.dart';

class DailyExpensePoint {
  const DailyExpensePoint({
    required this.date,
    required this.label,
    required this.amount,
    required this.isToday,
  });

  final DateTime date;
  final String label;
  final double amount;
  final bool isToday;
}

class LedgerSevenDayMiniChart extends StatelessWidget {
  const LedgerSevenDayMiniChart({
    super.key,
    required this.points,
    required this.onTapDay,
    this.barColor = Colors.white,
  });

  final List<DailyExpensePoint> points;
  final ValueChanged<DailyExpensePoint> onTapDay;
  final Color barColor;

  @override
  Widget build(BuildContext context) {
    final maxAmount = points.fold<double>(
      0,
      (prev, p) => p.amount > prev ? p.amount : prev,
    );
    return SizedBox(
      key: const ValueKey('ledger_seven_day_chart'),
      height: 62,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          for (final p in points)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onTapDay(p),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: <Widget>[
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        width: 10,
                        height: maxAmount <= 0
                            ? 4
                            : (p.amount / maxAmount * 36).clamp(4.0, 36.0),
                        decoration: BoxDecoration(
                          color: p.isToday
                              ? barColor
                              : barColor.withValues(alpha: 0.42),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        p.isToday ? '今' : p.label,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight:
                              p.isToday ? FontWeight.w700 : FontWeight.w500,
                          color: p.isToday
                              ? barColor
                              : barColor.withValues(alpha: 0.72),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
