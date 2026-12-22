// v2.0 预算周期（方案 §4.5.3 #7 / P3-1 预算建议值）。
//
// 月 / 周 / 学期周期切换 + 区间支出进度/剩余/超支 + 分类预算设置/调整
// （state.upsertLocalResource('budgets', row) 写 period_type / period_start / period_end）
// + suggestBudgets 建议值与一键采用。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../utils/budget_suggest.dart';
import '../../utils/budget_view.dart';
import '../../widgets/common/app_picker_fields.dart';
import '../life_planner/planner_common.dart';

class BudgetPeriodPage extends StatefulWidget {
  const BudgetPeriodPage({super.key, required this.state});

  final AppState state;

  @override
  State<BudgetPeriodPage> createState() => _BudgetPeriodPageState();
}

class _BudgetPeriodPageState extends State<BudgetPeriodPage> {
  AppState get s => widget.state;
  BudgetPeriodType _type = BudgetPeriodType.month;

  BudgetPeriodRange get _range => budgetPeriodRange(_type, DateTime.now());

  DateTime? _parseDate(dynamic raw) {
    final text = (raw ?? '').toString().trim();
    if (text.isEmpty) return null;
    final d = DateTime.tryParse(text);
    if (d == null) return null;
    final local = d.isUtc ? d.toLocal() : d;
    return DateTime(local.year, local.month, local.day);
  }

  bool _matchesPeriod(Map<String, dynamic> row, BudgetPeriodRange range, BudgetPeriodType type) {
    final rawType = (row['period_type'] ?? '').toString().trim();
    final rowType = rawType.isEmpty ? BudgetPeriodType.month : BudgetPeriodType.parse(rawType);
    if (rowType != type) return false;
    if (type == BudgetPeriodType.month) {
      return (row['month'] ?? '').toString() == range.key;
    }
    final ps = (row['period_start'] ?? '').toString().trim();
    final pe = (row['period_end'] ?? '').toString().trim();
    if (ps.isNotEmpty && pe.isNotEmpty) {
      return ps == plannerYmd(range.start) && pe == plannerYmd(range.end);
    }
    return (row['month'] ?? '').toString() == range.key;
  }

  List<Map<String, dynamic>> _periodBudgetRows(BudgetPeriodRange range, BudgetPeriodType type) {
    return s.budgets.where((b) {
      final d = (b['deleted_at'] ?? '').toString().trim();
      if (d.isNotEmpty && d != 'null' && d != '0') return false;
      if (plannerNum(b['amount']) <= 0) return false;
      return _matchesPeriod(b, range, type);
    }).toList();
  }

  ({double totalSpent, Map<String, double> byCategory}) _periodSpending(BudgetPeriodRange range) {
    var total = 0.0;
    final byCat = <String, double>{};
    for (final t in s.transactions) {
      final d = (t['deleted_at'] ?? '').toString().trim();
      if (d.isNotEmpty && d != 'null' && d != '0') continue;
      if ((t['confirm_status'] ?? 'confirmed').toString() == 'pending') continue;
      if ((t['type'] ?? '').toString() != 'expense') continue;
      final day = _parseDate(t['occurred_at'] ?? t['date']);
      if (day == null || !range.contains(day)) continue;
      final amt = plannerNum(t['amount']);
      if (amt <= 0) continue;
      total += amt;
      final rawCat = (t['category'] ?? '').toString().trim();
      final cat = rawCat.isEmpty ? '其他' : rawCat;
      byCat[cat] = (byCat[cat] ?? 0) + amt;
    }
    return (totalSpent: total, byCategory: byCat);
  }

  Future<bool> _saveBudget(String category, double amount) async {
    final range = _range;
    final type = _type;
    final rows = _periodBudgetRows(range, type);
    Map<String, dynamic>? existing;
    for (final r in rows) {
      if ((r['category'] ?? '').toString() == category) {
        existing = r;
        break;
      }
    }
    final id = (existing?['id'] ?? '').toString().trim();
    final row = <String, dynamic>{
      if (existing != null) ...existing,
      'id': id.isEmpty ? 'budget-${type.key}-${range.key}-$category' : id,
      'month': range.key,
      'category': category,
      'amount': amount,
      'period_type': type.key,
      'period_start': plannerYmd(range.start),
      'period_end': plannerYmd(range.end),
    };
    try {
      await s.upsertLocalResource('budgets', row);
      return true;
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
      return false;
    }
  }

  Future<void> _openBudgetForm({String? category, double? amount}) async {
    var cat = category ?? '总预算';
    if (!kBudgetCategoryOrder.contains(cat)) {
      // 自定义分类也允许编辑（下拉允许自定义）。
    }
    final amountCtrl = TextEditingController(
      text: amount == null ? '' : plannerMoney(amount, digits: 2),
    );
    var error = '';
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(category == null ? '设置${_type.label}' : '调整「$category」预算'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '周期：${_range.label}（${plannerYmd(_range.start)} ~ ${plannerYmd(_range.end)}）',
                  style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                AppDropdownField<String>(
                  key: const ValueKey('budget-form-category'),
                  label: '预算分类',
                  value: cat,
                  items: [
                    for (final c in kBudgetCategoryOrder)
                      AppDropdownOption<String>(value: c, label: c),
                  ],
                  allowCustom: true,
                  onChanged: (v) => setS(() => cat = (v ?? '').trim().isEmpty ? '总预算' : v!.trim()),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('budget-form-amount'),
                  controller: amountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '预算金额（元）'),
                ),
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12.5),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              key: const ValueKey('budget-form-save'),
              onPressed: () {
                if (cat.trim().isEmpty) {
                  setS(() => error = '请选择或填写预算分类');
                  return;
                }
                final v = plannerParseNum(amountCtrl.text);
                if (v == null || v <= 0) {
                  setS(() => error = '请输入大于 0 的预算金额');
                  return;
                }
                Navigator.pop(ctx, true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;
    final value = plannerParseNum(amountCtrl.text) ?? 0;
    final ok = await _saveBudget(cat.trim(), value);
    if (ok && mounted) {
      plannerSnack(context, '已保存${_range.label}「${cat.trim()}」预算');
    }
  }

  Future<void> _adoptSuggestion(BudgetSuggestion suggestion) async {
    if (suggestion.byCategory.isEmpty && suggestion.total <= 0) {
      plannerSnack(context, '暂无足够历史数据生成建议', error: true);
      return;
    }
    var count = 0;
    for (final e in suggestion.byCategory.entries) {
      final ok = await _saveBudget(e.key, e.value);
      if (ok) count++;
    }
    if (suggestion.total > 0) {
      final ok = await _saveBudget('总预算', suggestion.total);
      if (ok) count++;
    }
    if (mounted) plannerSnack(context, '已按建议设置 $count 项预算');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('budget-period-page'),
      appBar: AppBar(title: const Text('预算周期与建议')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('budget-period-set'),
        onPressed: () => _openBudgetForm(),
        icon: const Icon(Icons.add),
        label: const Text('设置预算'),
      ),
      body: AnimatedBuilder(
        animation: s,
        builder: (context, _) {
          final range = _range;
          final budgetRows = _periodBudgetRows(range, _type);
          final spending = _periodSpending(range);
          double? totalBudget;
          final categoryBudgets = <String, double>{};
          for (final row in budgetRows) {
            final cat = (row['category'] ?? '总预算').toString().trim();
            final amount = plannerNum(row['amount']);
            if (cat == '总预算' || cat.isEmpty) {
              totalBudget ??= amount;
            } else {
              categoryBudgets[cat] = (categoryBudgets[cat] ?? 0) + amount;
            }
          }
          final resolvedTotal =
              totalBudget ?? categoryBudgets.values.fold<double>(0, (a, b) => a + b);
          final spent = spending.totalSpent;
          final remaining = resolvedTotal - spent;
          final over = resolvedTotal > 0 && spent > resolvedTotal + 0.005;
          final progress = resolvedTotal <= 0 ? 0.0 : (spent / resolvedTotal).clamp(0.0, 1.0);
          final categories = <String>{
            ...categoryBudgets.keys,
            ...spending.byCategory.keys,
          }.toList()
            ..sort((a, b) {
              int order(String c) {
                final i = kBudgetCategoryOrder.indexOf(c);
                return i < 0 ? kBudgetCategoryOrder.length : i;
              }

              final c = order(a).compareTo(order(b));
              return c != 0 ? c : a.compareTo(b);
            });
          final suggestion = suggestBudgets(transactions: s.transactions);

          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final t in BudgetPeriodType.values)
                    ChoiceChip(
                      key: ValueKey('budget-period-type-${t.key}'),
                      label: Text(t.label),
                      selected: _type == t,
                      onSelected: (_) => setState(() => _type = t),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Card(
                key: const ValueKey('budget-period-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${range.label} · ${plannerYmd(range.start)} ~ ${plannerYmd(range.end)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 6),
                      if (resolvedTotal <= 0)
                        Text(
                          '尚未设置本周期预算，点右下角「设置预算」或采用下方建议',
                          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                        )
                      else ...[
                        LinearProgressIndicator(
                          key: const ValueKey('budget-period-progress'),
                          value: progress,
                          minHeight: 8,
                          borderRadius: BorderRadius.circular(6),
                          color: over ? cs.error : cs.primary,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '已支出 ¥${plannerMoney(spent, digits: 2)} / 预算 ¥${plannerMoney(resolvedTotal)}（${(progress * 100).toStringAsFixed(0)}%）',
                          key: const ValueKey('budget-period-spent'),
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurface),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          over
                              ? '已超支 ¥${plannerMoney(-remaining, digits: 2)}'
                              : '剩余 ¥${plannerMoney(remaining, digits: 2)}',
                          key: const ValueKey('budget-period-remaining'),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: over ? cs.error : cs.primary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '分类预算（${categoryBudgets.length} 项）',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                    ),
                  ),
                  TextButton.icon(
                    key: const ValueKey('budget-period-add-category'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _openBudgetForm(category: '餐饮'),
                    icon: const Icon(Icons.add, size: 16),
                    label: const Text('调分类'),
                  ),
                ],
              ),
              if (categories.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '本周期还没有分类预算与支出',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ),
              for (final cat in categories)
                _buildCategoryCard(
                  cs,
                  cat,
                  categoryBudgets[cat] ?? 0,
                  spending.byCategory[cat] ?? 0,
                ),
              const SizedBox(height: 10),
              Card(
                key: const ValueKey('budget-period-suggestion'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '预算建议值（近 ${suggestion.sampleMonths} 个完整月均值，${suggestion.monthCount} 个月有记录）',
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      if (suggestion.byCategory.isEmpty)
                        Text(
                          '暂无足够历史数据生成建议（需有以往月份已确认支出）',
                          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                        )
                      else ...[
                        for (final e in suggestion.byCategory.entries)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(e.key, style: const TextStyle(fontSize: 12.5)),
                                ),
                                Text(
                                  '¥${plannerMoney(e.value)}',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: cs.primary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        const Divider(height: 14),
                        Text(
                          '总预算建议 ¥${plannerMoney(suggestion.total)}',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurface),
                        ),
                      ],
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        key: const ValueKey('budget-period-adopt-suggestion'),
                        onPressed: suggestion.byCategory.isEmpty
                            ? null
                            : () => _adoptSuggestion(suggestion),
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                        label: const Text('一键采用建议'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              const PlannerNote('支出统计口径与趋势/预算一致：只统计周期区间内已确认的支出（pending 不计入）；周预算默认周一为一周起点。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCategoryCard(ColorScheme cs, String category, double budget, double spent) {
    final remaining = budget - spent;
    final over = budget > 0 && spent > budget + 0.005;
    final progress = budget <= 0 ? 0.0 : (spent / budget).clamp(0.0, 1.0);
    return Card(
      key: ValueKey('budget-period-category-$category'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    category,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  budget > 0
                      ? '¥${plannerMoney(spent, digits: 2)} / ¥${plannerMoney(budget)}'
                      : '支出 ¥${plannerMoney(spent, digits: 2)}（未设预算）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: over ? cs.error : cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: progress,
              minHeight: 5,
              borderRadius: BorderRadius.circular(4),
              color: over ? cs.error : cs.primary,
            ),
            const SizedBox(height: 3),
            Row(
              children: [
                Expanded(
                  child: Text(
                    budget <= 0
                        ? '未设置分类预算'
                        : (over
                            ? '超支 ¥${plannerMoney(-remaining, digits: 2)}'
                            : '剩余 ¥${plannerMoney(remaining, digits: 2)}'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: over ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  key: ValueKey('budget-period-edit-$category'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openBudgetForm(
                    category: category,
                    amount: budget > 0 ? budget : null,
                  ),
                  child: Text(budget > 0 ? '调整' : '设置'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
