// v2.0 储蓄目标 / 攒钱挑战（方案 §4.5.3 #8 / P3）。
//
// 复用 state.goals（goal_type='finance'）展示进度/里程碑/达成，
// 新增 / 加一笔 / 编辑 / 删除走 state.upsertLocalResource('goals', row) 与
// state.deleteItem('goals', id)，内置 52 周 / 12 月攒钱挑战预设。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'planner_common.dart';

double _milestoneStep(double target, double ratio) => target * ratio;

class SavingsGoalsPage extends StatefulWidget {
  const SavingsGoalsPage({super.key, required this.state});

  final AppState state;

  @override
  State<SavingsGoalsPage> createState() => _SavingsGoalsPageState();
}

class _SavingsGoalsPageState extends State<SavingsGoalsPage> {
  AppState get s => widget.state;

  List<Map<String, dynamic>> _financeGoals() {
    return s.goals.where((g) {
      if ((g['goal_type'] ?? '').toString() != 'finance') return false;
      final d = (g['deleted_at'] ?? '').toString().trim();
      return d.isEmpty || d == 'null' || d == '0';
    }).toList();
  }

  Future<void> _upsert(Map<String, dynamic> row, String okMessage) async {
    try {
      await s.upsertLocalResource('goals', row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _createPreset({
    required String title,
    required double target,
    required String notes,
  }) async {
    final row = <String, dynamic>{
      'id': 'goal-${DateTime.now().microsecondsSinceEpoch}',
      'title': title,
      'goal_type': 'finance',
      'target_value': target,
      'current_value': 0,
      'unit': '元',
      'status': 'active',
      'notes': notes,
    };
    await _upsert(row, '已添加「$title」');
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final titleCtrl = TextEditingController(text: (existing?['title'] ?? '').toString());
    final targetCtrl = TextEditingController(
      text: existing == null ? '' : plannerNum(existing['target_value']).toStringAsFixed(0),
    );
    final deadlineCtrl = TextEditingController(text: (existing?['deadline'] ?? '').toString());
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    var presetTarget = existing == null ? 13780.0 : 0.0;
    var presetDeadline = existing == null ? '' : '';
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增储蓄目标' : '编辑储蓄目标'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (existing == null) ...[
                  Text(
                    '攒钱挑战预设',
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      ChoiceChip(
                        key: const ValueKey('savings-form-preset-52w'),
                        label: const Text('52 周挑战 ¥13780'),
                        selected: presetTarget == 13780.0 && presetDeadline.isEmpty,
                        onSelected: (_) => setS(() {
                          presetTarget = 13780.0;
                          presetDeadline = '';
                          if (titleCtrl.text.trim().isEmpty) titleCtrl.text = '52 周攒钱挑战';
                          targetCtrl.text = '13780';
                          notesCtrl.text = '第 1 周 10 元，每周递增 10 元，第 52 周 520 元，全年 13780 元';
                        }),
                      ),
                      ChoiceChip(
                        key: const ValueKey('savings-form-preset-12m'),
                        label: const Text('12 月挑战 ¥7800'),
                        selected: presetTarget == 7800.0 && presetDeadline.isNotEmpty,
                        onSelected: (_) => setS(() {
                          presetTarget = 7800.0;
                          presetDeadline = '12 个月';
                          if (titleCtrl.text.trim().isEmpty) titleCtrl.text = '12 月攒钱挑战';
                          targetCtrl.text = '7800';
                          notesCtrl.text = '第 1 月 100 元，每月递增 100 元，第 12 月 1200 元，全年 7800 元';
                        }),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                ],
                TextField(
                  key: const ValueKey('savings-form-title'),
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '目标名称（如 旅行基金）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('savings-form-target'),
                  controller: targetCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '目标金额（元）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('savings-form-deadline'),
                  controller: deadlineCtrl,
                  decoration: const InputDecoration(labelText: '截止日期/周期（选填，如 2027-06-30 或 12 个月）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('savings-form-notes'),
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注/计划（选填）'),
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
              key: const ValueKey('savings-form-save'),
              onPressed: () {
                if (titleCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写目标名称');
                  return;
                }
                final target = plannerParseNum(targetCtrl.text);
                if (target == null || target <= 0) {
                  setS(() => error = '请输入大于 0 的目标金额');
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
    final id = (existing?['id'] ?? '').toString().trim();
    final target = plannerParseNum(targetCtrl.text) ?? 0;
    final current = existing == null ? 0.0 : plannerNum(existing['current_value']);
    final row = <String, dynamic>{
      ...?existing,
      'id': id.isEmpty ? 'goal-${DateTime.now().microsecondsSinceEpoch}' : id,
      'title': titleCtrl.text.trim(),
      'goal_type': 'finance',
      'target_value': target,
      'current_value': current,
      'unit': '元',
      'status': current >= target && target > 0 ? 'achieved' : 'active',
      'deadline': deadlineCtrl.text.trim(),
      'notes': notesCtrl.text.trim(),
    };
    await _upsert(row, existing == null ? '已添加储蓄目标' : '已保存修改');
  }

  Future<void> _addAmount(Map<String, dynamic> goal) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('给「${goal['title'] ?? '目标'}」加一笔'),
        content: TextField(
          key: const ValueKey('savings-add-amount-input'),
          controller: ctrl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
          decoration: const InputDecoration(labelText: '存入金额（元，负数可取出）'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('savings-add-amount-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('存入'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final delta = plannerParseNum(ctrl.text);
    if (delta == null || delta == 0) {
      if (mounted) plannerSnack(context, '请输入非零金额', error: true);
      return;
    }
    final target = plannerNum(goal['target_value']);
    final before = plannerNum(goal['current_value']);
    final next = double.parse((before + delta).clamp(0, double.infinity).toStringAsFixed(2));
    final achieved = target > 0 && next >= target;
    final row = <String, dynamic>{
      ...goal,
      'current_value': next,
      'status': achieved ? 'achieved' : 'active',
    };
    await _upsert(
      row,
      achieved ? '目标达成！已存 ¥${plannerMoney(next)}' : '已存入 ¥${plannerMoney(delta.abs(), digits: 2)}',
    );
  }

  Future<void> _deleteGoal(Map<String, dynamic> goal) async {
    final id = (goal['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除储蓄目标',
      message: '确定删除「${goal['title'] ?? '目标'}」吗？',
    );
    if (!ok) return;
    try {
      await s.deleteItem('goals', id);
      if (mounted) plannerSnack(context, '已删除储蓄目标');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('savings-goals-page'),
      appBar: AppBar(title: const Text('储蓄目标')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('savings-goal-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增目标'),
      ),
      body: AnimatedBuilder(
        animation: s,
        builder: (context, _) {
          final goals = _financeGoals();
          final totalTarget = goals.fold<double>(0, (a, g) => a + plannerNum(g['target_value']));
          final totalCurrent = goals.fold<double>(0, (a, g) => a + plannerNum(g['current_value']));
          final achievedCount = goals.where((g) {
            final t = plannerNum(g['target_value']);
            return t > 0 && plannerNum(g['current_value']) >= t;
          }).length;
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('savings-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '已存 ¥${plannerMoney(totalCurrent)} / 目标 ¥${plannerMoney(totalTarget)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '共 ${goals.length} 个储蓄目标 · 已达成 $achievedCount 个',
                        style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '攒钱挑战预设',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('savings-preset-52w'),
                      onPressed: () => _createPreset(
                        title: '52 周攒钱挑战',
                        target: 13780,
                        notes: '第 1 周 10 元，每周递增 10 元，第 52 周 520 元，全年 13780 元',
                      ),
                      icon: const Icon(Icons.calendar_view_week_outlined, size: 17),
                      label: const Text('52 周挑战'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('savings-preset-12m'),
                      onPressed: () => _createPreset(
                        title: '12 月攒钱挑战',
                        target: 7800,
                        notes: '第 1 月 100 元，每月递增 100 元，第 12 月 1200 元，全年 7800 元',
                      ),
                      icon: const Icon(Icons.calendar_month_outlined, size: 17),
                      label: const Text('12 月挑战'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (goals.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 30),
                  child: Center(
                    child: Text(
                      '还没有储蓄目标，选一个攒钱挑战预设或点右下角新增',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final g in goals) _buildCard(cs, g),
              const SizedBox(height: 8),
              const PlannerNote('储蓄目标复用个人目标（goal_type=finance），会同步到服务端；里程碑按 25% / 50% / 75% / 100% 展示。'),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> goal) {
    final id = (goal['id'] ?? '').toString();
    final target = plannerNum(goal['target_value']);
    final current = plannerNum(goal['current_value']);
    final progress = target > 0 ? (current / target).clamp(0.0, 1.0) : 0.0;
    final achieved = target > 0 && current >= target;
    final remaining = target > 0 ? (target - current).clamp(0.0, double.infinity) : 0.0;
    final deadline = (goal['deadline'] ?? '').toString().trim();
    final notes = (goal['notes'] ?? '').toString().trim();
    const milestones = <double>[0.25, 0.5, 0.75, 1.0];
    final reached = milestones.where((m) => progress + 1e-9 >= m).toList();
    return Card(
      key: ValueKey('savings-goal-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    (goal['title'] ?? '储蓄目标').toString(),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                if (achieved)
                  Container(
                    key: ValueKey('savings-goal-achieved-$id'),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '已达成',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: cs.primary),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              key: ValueKey('savings-goal-progress-$id'),
              value: progress,
              minHeight: 8,
              borderRadius: BorderRadius.circular(6),
            ),
            const SizedBox(height: 5),
            Text(
              '已存 ¥${plannerMoney(current, digits: 2)} / 目标 ¥${plannerMoney(target)}（${(progress * 100).toStringAsFixed(0)}%）'
              '${achieved ? '' : ' · 还差 ¥${plannerMoney(remaining)}'}',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurface),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 3,
              children: [
                for (final m in milestones)
                  Container(
                    key: ValueKey('savings-goal-milestone-$id-${(m * 100).round()}'),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: (reached.contains(m) ? cs.primary : cs.surfaceContainerHigh)
                          .withValues(alpha: reached.contains(m) ? 0.14 : 1),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${(m * 100).round()}% · ¥${plannerMoney(_milestoneStep(target, m))}',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: reached.contains(m) ? cs.primary : cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (deadline.isNotEmpty)
                  Text('截止 $deadline', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
              ],
            ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('savings-goal-add-amount-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _addAmount(goal),
                  child: const Text('加一笔'),
                ),
                TextButton(
                  key: ValueKey('savings-goal-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: goal),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('savings-goal-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteGoal(goal),
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
