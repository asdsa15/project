import 'package:flutter/material.dart';
import '../services/app_state.dart';
import '../utils/budget_view.dart';

/// 趋势与预算：月度预算总览（总预算/分类预算/已花/剩余/超支）+ 睡眠 × 屏幕时长 7 日联动趋势图
/// （对应方案第 3 节 #4 & Phase 5）。睡眠与屏幕指标为空时预算仍照常展示。
class TrendsPage extends StatelessWidget {
  final AppState state;
  const TrendsPage({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('趋势与预算')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          final list = state.metrics.take(7).toList().reversed.toList();
          final overview = buildBudgetOverview(
            budgets: state.budgets,
            month: state.currentMonthKey,
            spentByCategory: state.currentMonthExpenseByCategory,
          );
          return ListView(
            padding: const EdgeInsets.all(14),
            children: [
              _buildBudgetCard(context, overview),
              const SizedBox(height: 12),
              if (list.isEmpty)
                _buildEmptyMetricsCard(context)
              else ...[
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('近 ${list.length} 天睡眠 vs 屏幕时长对比', style: Theme.of(context).textTheme.titleMedium),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            _dot(const Color(0xFF2B8CE6), '睡眠时长(h)'),
                            const SizedBox(width: 14),
                            _dot(const Color(0xFFF09A2E), '屏幕时长(h)'),
                          ],
                        ),
                        const SizedBox(height: 14),
                        ...list.map((m) {
                          final date = (m['metric_date']?.toString() ?? '');
                          final shortDate = date.length >= 10 ? date.substring(5) : date;
                          final sleepH = ((m['sleep_duration_min'] as num?)?.toDouble() ?? 0) / 60.0;
                          final screenH = ((m['screen_time_min'] as num?)?.toDouble() ?? 0) / 60.0;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(shortDate, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                                    const Spacer(),
                                    Text(
                                      '睡眠 ${sleepH.toStringAsFixed(1)}h · 屏幕 ${screenH.toStringAsFixed(1)}h',
                                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                _bar((sleepH / 10.0).clamp(0.0, 1.0), const Color(0xFF2B8CE6)),
                                const SizedBox(height: 3),
                                _bar((screenH / 10.0).clamp(0.0, 1.0), const Color(0xFFF09A2E)),
                              ],
                            ),
                          );
                        }),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                _buildHeatmapCard(context, state.metrics),
              ],
            ],
          );
        },
      ),
    );
  }

  // ---------- 预算 ----------

  static String _yuan(double v) {
    final abs = v.abs();
    if ((abs - abs.roundToDouble()).abs() < 0.005) return abs.round().toString();
    return abs.toStringAsFixed(2);
  }

  static String _plainAmount(double? v) {
    if (v == null || v <= 0) return '';
    if ((v - v.roundToDouble()).abs() < 0.005) return v.round().toString();
    return v.toStringAsFixed(2);
  }

  Widget _budgetFigure(BuildContext context, String label, String value, Color color) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(value, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color)),
        ),
      ],
    );
  }

  Widget _buildBudgetCard(BuildContext context, BudgetOverview overview) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final usedPct = overview.totalBudget > 0 ? overview.totalSpent / overview.totalBudget * 100 : 0.0;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('本月预算（${overview.month}）', style: theme.textTheme.titleMedium),
                ),
                TextButton.icon(
                  onPressed: () => _editBudget(context, null),
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('设置预算'),
                ),
              ],
            ),
            if (!overview.hasAnyBudget)
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 2),
                child: Text(
                  '还没有设置 ${overview.month} 的预算。点右上角「设置预算」添加总预算或分类预算，就能在这里看到本月已花、剩余和超支提醒。',
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
                ),
              )
            else ...[
              const SizedBox(height: 4),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(child: _budgetFigure(context, '总预算', '¥${_yuan(overview.totalBudget)}', cs.onSurface)),
                  Expanded(
                    child: _budgetFigure(
                      context,
                      '本月已花',
                      '¥${_yuan(overview.totalSpent)}',
                      overview.overBudget ? cs.error : cs.onSurface,
                    ),
                  ),
                  Expanded(
                    child: _budgetFigure(
                      context,
                      overview.overBudget ? '已超支' : '还可花',
                      '¥${_yuan(overview.overBudget ? -overview.remaining : overview.remaining)}',
                      overview.overBudget ? cs.error : cs.primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: overview.totalProgress,
                  minHeight: 8,
                  backgroundColor: cs.surfaceContainerHighest,
                  color: overview.overBudget ? cs.error : cs.primary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                overview.hasTotalBudget
                    ? (overview.overBudget
                        ? '已使用总预算的 ${usedPct.toStringAsFixed(0)}%，注意控制支出'
                        : '已使用总预算的 ${usedPct.toStringAsFixed(0)}%')
                    : '未单独设置总预算，以上按各分类预算合计；可在「设置预算」里添加「总预算」。',
                style: TextStyle(fontSize: 12, color: overview.overBudget ? cs.error : cs.onSurfaceVariant),
              ),
              if (overview.categories.isNotEmpty) ...[
                const Divider(height: 22),
                Text('分类预算', style: theme.textTheme.titleSmall),
                const SizedBox(height: 2),
                for (final line in overview.categories) _buildBudgetLine(context, line),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBudgetLine(BuildContext context, BudgetLine line) {
    final cs = Theme.of(context).colorScheme;
    final over = line.overBudget;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Row(
        children: [
          Expanded(child: Text(line.category)),
          Text(
            '¥${_yuan(line.spent)} / ¥${_yuan(line.budget)}',
            style: TextStyle(fontSize: 12, color: over ? cs.error : cs.onSurfaceVariant),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: line.progress,
              minHeight: 6,
              backgroundColor: cs.surfaceContainerHighest,
              color: over ? cs.error : cs.primary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            over ? '已超支 ¥${_yuan(-line.remaining)}' : '剩余 ¥${_yuan(line.remaining)}',
            style: TextStyle(fontSize: 11.5, color: over ? cs.error : cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: IconButton(
        tooltip: '调整${line.category}预算',
        icon: const Icon(Icons.edit_outlined, size: 18),
        onPressed: () => _editBudget(context, line),
      ),
    );
  }

  /// 设置/调整当前月预算：选分类（总预算或分类）→ 填金额 → 走 AppState.upsertBudget 落库并同步。
  Future<void> _editBudget(BuildContext context, BudgetLine? line) async {
    final month = state.currentMonthKey;
    final categories = <String>[
      ...kBudgetCategoryOrder,
      for (final b in state.budgets)
        if ((b['month'] ?? '').toString() == month)
          if (!kBudgetCategoryOrder.contains((b['category'] ?? '总预算').toString()))
            (b['category'] ?? '总预算').toString(),
    ];
    double? existingFor(String cat) {
      for (final b in state.budgets) {
        if ((b['month'] ?? '').toString() == month && (b['category'] ?? '总预算').toString() == cat) {
          final raw = b['amount'];
          return raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
        }
      }
      return null;
    }

    var selected = line?.category ?? '总预算';
    var amountText = _plainAmount(existingFor(selected));
    String? error;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setS) {
          return AlertDialog(
            title: const Text('设置月度预算'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '预算月份：$month（跟随当前月份）',
                    style: TextStyle(fontSize: 12.5, color: Theme.of(dCtx).colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final c in categories)
                        ChoiceChip(
                          label: Text(c),
                          selected: selected == c,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setS(() {
                            selected = c;
                            error = null;
                            amountText = _plainAmount(existingFor(c));
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 切换分类时用 key 重建输入框并带出该分类已有金额；不用 controller，避免弹窗退场时被提前释放。
                  TextFormField(
                    key: ValueKey('budget-amount-$selected'),
                    initialValue: amountText,
                    autofocus: true,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (v) => amountText = v,
                    decoration: InputDecoration(
                      labelText: selected == '总预算' ? '每月总预算（元）' : '$selected 每月预算（元）',
                      prefixText: '¥ ',
                      helperText: '保存后立即更新本月预算；已有预算会带出当前金额，保存即覆盖。',
                      helperMaxLines: 2,
                      errorText: error,
                      errorMaxLines: 3,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dCtx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () async {
                  final amount = double.tryParse(amountText.trim());
                  if (amount == null || !amount.isFinite || amount <= 0) {
                    setS(() => error = '请输入大于 0 的金额，例如 3000 或 45.5');
                    return;
                  }
                  try {
                    await state.upsertBudget(month: month, category: selected, amount: amount);
                    if (dCtx.mounted) Navigator.pop(dCtx, true);
                  } catch (e) {
                    setS(() => error = '保存失败：$e');
                  }
                },
                child: const Text('保存预算'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true && context.mounted) {
      final label = selected == '总预算' ? '总预算' : '$selected 预算';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存 $month $label：¥${amountText.trim()}')),
      );
    }
  }

  Widget _buildEmptyMetricsCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('睡眠 × 屏幕联动趋势', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '暂无作息与屏幕记录，先在首页采集或录入几天数据吧',
              style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  // ---------- 睡眠 × 屏幕趋势 ----------

  Widget _buildHeatmapCard(BuildContext context, List<Map<String, dynamic>> metrics) {
    final map = <String, int>{};
    for (final m in metrics) {
      final d = (m['metric_date'] ?? '').toString();
      final sleep = (m['sleep_duration_min'] as num?)?.toInt() ?? 0;
      final screen = (m['screen_time_min'] as num?)?.toInt() ?? 0;
      if (d.length >= 10) {
        map[d.substring(0, 10)] = sleep >= 420 ? 2 : ((sleep > 0 || screen > 0) ? 1 : 0);
      }
    }

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final days = List.generate(84, (i) {
      final dt = today.subtract(Duration(days: 83 - i));
      final key = '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      return map[key] ?? 0;
    });
    final totalRecorded = days.where((v) => v > 0).length;
    int streak = 0;
    for (int i = days.length - 1; i >= 0; i--) {
      if (days[i] > 0) {
        streak++;
      } else {
        break;
      }
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('近 12 周作息打卡热力图', style: Theme.of(context).textTheme.titleMedium),
                const Spacer(),
                Text('连续 $streak 天 · 累计 $totalRecorded 天', style: const TextStyle(fontSize: 12, color: Colors.grey)),
              ],
            ),
            const SizedBox(height: 10),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 14,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
              ),
              itemCount: days.length,
              itemBuilder: (_, i) {
                final lv = days[i];
                final color = lv == 2
                    ? const Color(0xFF10B981)
                    : (lv == 1 ? const Color(0xFF93E5C5) : Colors.grey.withValues(alpha: 0.16));
                return Container(
                  decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3)),
                );
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                _dot(Colors.grey.withValues(alpha: 0.25), '无记录'),
                const SizedBox(width: 12),
                _dot(const Color(0xFF93E5C5), '已打卡'),
                const SizedBox(width: 12),
                _dot(const Color(0xFF10B981), '睡眠≥7h 达标'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _dot(Color c, String t) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
          const SizedBox(width: 4),
          Text(t, style: const TextStyle(fontSize: 12)),
        ],
      );

  Widget _bar(double ratio, Color c) => ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Container(
          height: 8,
          color: Colors.grey.withValues(alpha: 0.15),
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: ratio == 0 ? 0.02 : ratio,
            child: Container(color: c),
          ),
        ),
      );
}
