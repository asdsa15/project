// 周期账管理页（LifeOS 1.5.1）：
// - 列出 recurringRules：名称、金额、每月几号、类型/分类、启用开关；
// - 新增 / 编辑 / 删除周期账；AppBar「立即生成」触发 runRecurringNow；
// - 所有写入都走 AppState（内部经 outbox 同步），失败时用 SnackBar 提示。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../widgets/common/common.dart';

class RecurringPage extends StatefulWidget {
  const RecurringPage({super.key, required this.state});

  final AppState state;

  @override
  State<RecurringPage> createState() => _RecurringPageState();
}

class _RecurringPageState extends State<RecurringPage> {
  bool _running = false;

  void _toast(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  int _intOf(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse('${value ?? ''}') ?? 0;
  }

  double _doubleOf(Object? value) {
    if (value is num && value.isFinite) return value.toDouble();
    return double.tryParse('${value ?? ''}') ?? 0;
  }

  String _money(Object? value) => _doubleOf(value).toStringAsFixed(2);

  String? _dateOnly(Object? raw) {
    if (raw == null) return null;
    final text = raw.toString().trim();
    if (text.isEmpty) return null;
    return text.length >= 10 ? text.substring(0, 10) : text;
  }

  bool _isActive(Object? raw) {
    if (raw == null) return true;
    if (raw is num) return raw != 0;
    if (raw is bool) return raw;
    return raw.toString() != '0' && raw.toString().toLowerCase() != 'false';
  }

  List<Map<String, dynamic>> _sortedRules() {
    final rules = List<Map<String, dynamic>>.from(widget.state.recurringRules);
    rules.sort((a, b) {
      final byDay = _intOf(a['day_of_month']).compareTo(_intOf(b['day_of_month']));
      if (byDay != 0) return byDay;
      return (a['name'] ?? '').toString().compareTo((b['name'] ?? '').toString());
    });
    return rules;
  }

  Future<void> _runRecurringNow() async {
    if (_running) return;
    setState(() => _running = true);
    try {
      final result = await widget.state.runRecurringNow();
      final created = _intOf(result['created']);
      final skipped = _intOf(result['skipped']);
      _toast('已生成 $created 条，跳过 $skipped 条');
    } catch (e) {
      _toast('生成失败：$e');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _toggleRule(Map<String, dynamic> rule, bool value) async {
    final updated = Map<String, dynamic>.from(rule);
    updated['is_active'] = value ? 1 : 0;
    try {
      await widget.state.saveRecurringRule(updated);
    } catch (e) {
      _toast('保存失败：$e');
    }
  }

  Future<void> _confirmDelete(Map<String, dynamic> rule) async {
    final name = (rule['name'] ?? '').toString();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除周期账'),
        content: Text('确定删除「$name」吗？已生成的历史账单不会被删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('recurring-delete-confirm'),
            style: FilledButton.styleFrom(backgroundColor: kDanger),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await widget.state.deleteRecurringRule((rule['id'] ?? '').toString());
      _toast('已删除周期账');
    } catch (e) {
      _toast('删除失败：$e');
    }
  }

  Future<void> _openEditor([Map<String, dynamic>? rule]) async {
    final isEdit = rule != null && '${rule['id'] ?? ''}'.isNotEmpty;
    final saved = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _RecurringEditorDialog(rule: rule),
    );
    if (saved == null) return;
    try {
      await widget.state.saveRecurringRule(saved);
      _toast(isEdit ? '周期账已更新' : '周期账已添加');
    } catch (e) {
      _toast('保存失败：$e');
    }
  }

  Widget _buildRuleCard(Map<String, dynamic> rule) {
    final cs = Theme.of(context).colorScheme;
    final id = (rule['id'] ?? '').toString();
    final name = (rule['name'] ?? '').toString();
    final day = _intOf(rule['day_of_month']);
    final isIncome = rule['type'] == 'income';
    final category = (rule['category'] ?? '').toString().trim();
    final note = (rule['note'] ?? '').toString().trim();
    final endDate = _dateOnly(rule['end_date']) ?? '';
    final active = _isActive(rule['is_active']);
    final typeLabel = isIncome ? '收入' : '支出';

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name.isEmpty ? '未命名周期账' : name,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '¥${_money(rule['amount'])} · 每月 $day 日',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$typeLabel${category.isEmpty ? '' : ' · $category'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if (note.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        note,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (endDate.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        '截止 $endDate',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Switch(
                    key: ValueKey('recurring-switch-$id'),
                    value: active,
                    onChanged: (value) => _toggleRule(rule, value),
                  ),
                  Text(
                    active ? '启用' : '停用',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton.icon(
                key: ValueKey('recurring-edit-$id'),
                onPressed: () => _openEditor(rule),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('编辑'),
              ),
              TextButton.icon(
                key: ValueKey('recurring-delete-$id'),
                onPressed: () => _confirmDelete(rule),
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final rules = _sortedRules();
        final cs = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(
            title: const Text('周期账'),
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: TextButton.icon(
                  key: const ValueKey('recurring-run-now'),
                  onPressed: _running ? null : _runRecurringNow,
                  icon: _running
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.play_arrow_rounded, size: 20),
                  label: Text(_running ? '生成中…' : '立即生成'),
                ),
              ),
            ],
          ),
          body: rules.isEmpty
              ? SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                      kGapPage, 40, kGapPage, kGapPage),
                  child: AppEmptyState(
                    icon: Icons.event_repeat_outlined,
                    title: '还没有周期账',
                    message: '把房租、会员订阅等固定收支设成周期账，到期自动为你生成账单',
                    actionLabel: '新增周期账',
                    onAction: () => _openEditor(),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(
                      kGapPage, kGapItem, kGapPage, 96),
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(
                          left: 2, right: 2, bottom: kGapItem),
                      child: Text(
                        '共 ${rules.length} 条周期账 · 启用后每月到期自动生成',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    ...rules.map(_buildRuleCard),
                  ],
                ),
          floatingActionButton: rules.isEmpty
              ? null
              : FloatingActionButton.extended(
                  key: const ValueKey('recurring-add'),
                  onPressed: () => _openEditor(),
                  icon: const Icon(Icons.add),
                  label: const Text('新增周期账'),
                ),
        );
      },
    );
  }
}

/// 新增 / 编辑周期账的弹窗。controller 由本 State 持有、并在弹窗路由真正销毁时释放，
/// 避免路由退场动画期间 TextField 仍引用已 dispose 的 controller。
class _RecurringEditorDialog extends StatefulWidget {
  const _RecurringEditorDialog({required this.rule});

  final Map<String, dynamic>? rule;

  @override
  State<_RecurringEditorDialog> createState() => _RecurringEditorDialogState();
}

class _RecurringEditorDialogState extends State<_RecurringEditorDialog> {
  late final TextEditingController nameCtrl;
  late final TextEditingController amountCtrl;
  late final TextEditingController categoryCtrl;
  late final TextEditingController dayCtrl;
  late final TextEditingController startCtrl;
  late final TextEditingController endCtrl;
  late final TextEditingController noteCtrl;
  late String type;
  late bool active;
  String errorText = '';

  bool get _isEdit =>
      widget.rule != null && '${widget.rule!['id'] ?? ''}'.isNotEmpty;

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _formatDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

  static bool _isDate(String text) {
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text)) return false;
    final parsed = DateTime.tryParse(text);
    if (parsed == null) return false;
    return _formatDate(parsed) == text;
  }

  static String? _dateOnly(Object? raw) {
    if (raw == null) return null;
    final text = raw.toString().trim();
    if (text.isEmpty) return null;
    return text.length >= 10 ? text.substring(0, 10) : text;
  }

  static bool _isActive(Object? raw) {
    if (raw == null) return true;
    if (raw is num) return raw != 0;
    if (raw is bool) return raw;
    return raw.toString() != '0' && raw.toString().toLowerCase() != 'false';
  }

  @override
  void initState() {
    super.initState();
    final rule = widget.rule;
    nameCtrl = TextEditingController(text: rule?['name']?.toString() ?? '');
    amountCtrl =
        TextEditingController(text: rule?['amount']?.toString() ?? '');
    categoryCtrl =
        TextEditingController(text: rule?['category']?.toString() ?? '');
    dayCtrl =
        TextEditingController(text: rule?['day_of_month']?.toString() ?? '');
    startCtrl = TextEditingController(
        text: _dateOnly(rule?['start_date']) ?? _formatDate(DateTime.now()));
    endCtrl =
        TextEditingController(text: _dateOnly(rule?['end_date']) ?? '');
    noteCtrl = TextEditingController(text: rule?['note']?.toString() ?? '');
    type = rule?['type'] == 'income' ? 'income' : 'expense';
    active = _isActive(rule?['is_active']);
  }

  @override
  void dispose() {
    nameCtrl.dispose();
    amountCtrl.dispose();
    categoryCtrl.dispose();
    dayCtrl.dispose();
    startCtrl.dispose();
    endCtrl.dispose();
    noteCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final rule = widget.rule;
    final name = nameCtrl.text.trim();
    final amount = double.tryParse(amountCtrl.text.trim());
    final day = int.tryParse(dayCtrl.text.trim());
    final start = startCtrl.text.trim();
    final end = endCtrl.text.trim();
    String? error;
    if (name.isEmpty) {
      error = '请填写名称';
    } else if (amount == null || !amount.isFinite || amount <= 0) {
      error = '金额需大于 0';
    } else if (day == null || day < 1 || day > 31) {
      error = '每月几号需为 1-31 的整数';
    } else if (!_isDate(start)) {
      error = '开始日期格式应为 YYYY-MM-DD';
    } else if (end.isNotEmpty && !_isDate(end)) {
      error = '结束日期格式应为 YYYY-MM-DD';
    } else if (end.isNotEmpty && end.compareTo(start) < 0) {
      error = '结束日期不能早于开始日期';
    }
    if (error != null) {
      setState(() => errorText = error!);
      return;
    }
    final map = <String, dynamic>{
      ...?rule,
      'name': name,
      'amount': amount,
      'type': type,
      'category': categoryCtrl.text.trim(),
      'note': noteCtrl.text.trim(),
      'day_of_month': day,
      'start_date': start,
      'end_date': end.isEmpty ? null : end,
      'is_active': active ? 1 : 0,
    };
    if (!_isEdit) map.remove('id');
    Navigator.of(context).pop(map);
  }

  InputDecoration _deco(String label, {bool number = false}) =>
      InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
        counterText: '',
      );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(_isEdit ? '编辑周期账' : '新增周期账'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('recurring-name'),
              controller: nameCtrl,
              textInputAction: TextInputAction.next,
              decoration: _deco('名称 *'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-amount'),
              controller: amountCtrl,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              textInputAction: TextInputAction.next,
              decoration: _deco('金额（元）*', number: true),
            ),
            const SizedBox(height: 10),
            SegmentedButton<String>(
              key: const ValueKey('recurring-type'),
              segments: const [
                ButtonSegment(value: 'expense', label: Text('支出')),
                ButtonSegment(value: 'income', label: Text('收入')),
              ],
              selected: {type},
              onSelectionChanged: (values) =>
                  setState(() => type = values.first),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-category'),
              controller: categoryCtrl,
              textInputAction: TextInputAction.next,
              decoration: _deco('分类'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-day'),
              controller: dayCtrl,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.next,
              decoration: _deco('每月几号（1-31）*', number: true),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-start'),
              controller: startCtrl,
              keyboardType: TextInputType.datetime,
              textInputAction: TextInputAction.next,
              decoration: _deco('开始日期（YYYY-MM-DD）*'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-end'),
              controller: endCtrl,
              keyboardType: TextInputType.datetime,
              textInputAction: TextInputAction.next,
              decoration: _deco('结束日期（YYYY-MM-DD，可空）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('recurring-note'),
              controller: noteCtrl,
              decoration: _deco('备注'),
            ),
            SwitchListTile(
              key: const ValueKey('recurring-active'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('启用'),
              value: active,
              onChanged: (value) => setState(() => active = value),
            ),
            if (errorText.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  errorText,
                  key: const ValueKey('recurring-error'),
                  style: TextStyle(color: cs.error, fontSize: 12),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('recurring-save'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
