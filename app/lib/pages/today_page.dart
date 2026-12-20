// 首页：负责弹层动作（记一笔、添重点、作息录入、切换地区），
// 展示由 [HomeView] 负责（滚动式布局，见 widgets/home/home_view.dart）。
import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../widgets/home/home_view.dart';
import '../widgets/region_picker_sheet.dart';

class TodayPage extends StatelessWidget {
  final AppState state;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenFamily;
  final VoidCallback onOpenDrawer;

  const TodayPage({
    super.key,
    required this.state,
    required this.onOpenSettings,
    required this.onOpenFamily,
    required this.onOpenDrawer,
  });

  Future<void> _pickRegion(BuildContext context) async {
    // 省 → 市 → 区县 三级联动选择（含搜索、最近/常用、手动补录）；取消返回 null，不改原选择。
    final chosen = await showRegionPickerSheet(context, state.region);
    if (chosen == null) return;
    if (!context.mounted) return;
    try {
      await state.selectRegion(chosen, refreshBriefing: true);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            state.isConfigured
                ? '已切换地区为 ${state.region.label}，简报已刷新'
                : '已切换地区为 ${state.region.label}',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('地区已保存，刷新简报失败：$e')));
    }
  }

  Future<void> _showQuickAddTodo(BuildContext context) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增今日重点待办'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入待办事项'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await state.addTodo(ctrl.text, isTopFocus: true);
    }
  }

  Future<void> _showMetricDialog(BuildContext context) async {
    final sleepCtrl = TextEditingController(text: '450');
    final screenCtrl = TextEditingController(text: '240');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动录入昨日作息'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: sleepCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '睡眠时长（分钟，如 450 = 7.5h）',
              ),
            ),
            TextField(
              controller: screenCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '屏幕时长（分钟，如 240 = 4h）',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final yesterday = DateTime.now()
          .subtract(const Duration(days: 1))
          .toIso8601String()
          .substring(0, 10);
      await state.saveDailyMetric(
        metricDate: yesterday,
        sleepMinutes: int.tryParse(sleepCtrl.text),
        screenMinutes: int.tryParse(screenCtrl.text),
      );
    }
  }

  Future<void> _showQuickExpenseSheet(BuildContext context) async {
    final amtCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    String category = '餐饮';

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            4,
            16,
            MediaQuery.of(ctx).viewInsets.bottom + 16,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '快速记一笔（常用模板一键记）',
                      style: Theme.of(ctx).textTheme.titleMedium,
                    ),
                    const Spacer(),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () async {
                        final nameC = TextEditingController();
                        final priceC = TextEditingController();
                        String tplCat = '餐饮';
                        final added = await showDialog<bool>(
                          context: ctx,
                          builder: (dCtx) => StatefulBuilder(
                            builder: (dCtx, setD) => AlertDialog(
                              title: const Text('添加自定义快捷模板'),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  TextField(
                                    controller: nameC,
                                    decoration: const InputDecoration(
                                      labelText: '模板名称（如：食堂午饭）',
                                    ),
                                  ),
                                  TextField(
                                    controller: priceC,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                          decimal: true,
                                        ),
                                    decoration: const InputDecoration(
                                      labelText: '默认金额（元）',
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    children:
                                        [
                                          '餐饮',
                                          '交通',
                                          '日用',
                                          '学习',
                                          '娱乐',
                                          '购物',
                                          '其他',
                                        ].map((c) {
                                          return ChoiceChip(
                                            label: Text(c),
                                            selected: tplCat == c,
                                            visualDensity:
                                                VisualDensity.compact,
                                            onSelected: (_) =>
                                                setD(() => tplCat = c),
                                          );
                                        }).toList(),
                                  ),
                                ],
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(dCtx, false),
                                  child: const Text('取消'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(dCtx, true),
                                  child: const Text('保存模板'),
                                ),
                              ],
                            ),
                          ),
                        );
                        final p = double.tryParse(priceC.text.trim());
                        if (added == true &&
                            nameC.text.trim().isNotEmpty &&
                            p != null &&
                            p > 0) {
                          await state.addQuickExpenseTemplate(
                            label: nameC.text,
                            category: tplCat,
                            amount: p,
                          );
                          setS(() {});
                        }
                      },
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('加模板'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (int i = 0; i < state.quickExpenseTemplates.length; i++)
                      Builder(
                        builder: (_) {
                          final t = state.quickExpenseTemplates[i];
                          final label = (t['label'] ?? '').toString();
                          final cat = (t['category'] ?? '其他').toString();
                          final amt = (t['amount'] as num?)?.toDouble() ?? 0;
                          return InputChip(
                            avatar: const Icon(Icons.flash_on, size: 15),
                            label: Text(
                              '$label ¥${amt.toStringAsFixed(amt.truncateToDouble() == amt ? 0 : 1)}',
                            ),
                            onPressed: () async {
                              Navigator.pop(ctx);
                              await state.addTransaction(
                                amount: amt,
                                type: 'expense',
                                category: cat,
                                note: label,
                              );
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已记账：$label -¥${amt.toStringAsFixed(2)}',
                                    ),
                                  ),
                                );
                              }
                            },
                            onDeleted: () async {
                              await state.removeQuickExpenseTemplate(i);
                              setS(() {});
                            },
                          );
                        },
                      ),
                  ],
                ),
                const Divider(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: amtCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: '自定义金额',
                          prefixText: '¥ ',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: noteCtrl,
                        decoration: const InputDecoration(
                          labelText: '备注',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  children: ['餐饮', '交通', '日用', '学习', '娱乐', '其他'].map((c) {
                    return ChoiceChip(
                      label: Text(c),
                      selected: category == c,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setS(() => category = c),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () async {
                      final amt = double.tryParse(amtCtrl.text.trim());
                      if (amt == null || amt <= 0) return;
                      Navigator.pop(ctx);
                      await state.addTransaction(
                        amount: amt,
                        type: 'expense',
                        category: category,
                        note: noteCtrl.text.trim(),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              '已记账：$category -¥${amt.toStringAsFixed(2)}',
                            ),
                          ),
                        );
                      }
                    },
                    child: const Text('保存支出'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }


  Future<void> _refresh(BuildContext context) async {
    try {
      await state.syncAll();
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('刷新失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return HomeView(
      state: state,
      onPickRegion: () => _pickRegion(context),
      onQuickExpense: () => _showQuickExpenseSheet(context),
      onQuickTodo: () => _showQuickAddTodo(context),
      onAddMetric: () => _showMetricDialog(context),
      onRefresh: () => _refresh(context),
      onOpenSettings: onOpenSettings,
      onOpenFamily: onOpenFamily,
      onOpenDrawer: onOpenDrawer,
    );
  }
}
