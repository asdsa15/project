// v2.3 §10.4 家庭与中年 · 到期交接（本机分成员存储）。
//
// 租房/保单/车辆/订阅到期前，可填写「交接给家人」清单：交接对象、联系人、
// 资料位置与备注；未完成的临期/到期交接会汇总到生活规划顶部「需要留意」。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/population_store.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

/// 打开交接编辑弹窗并保存到本机；返回是否已保存。
Future<bool> showHandoverEditor(
  BuildContext context, {
  required PopulationStore store,
  String? noteId,
  String targetType = kHandoverTypeOther,
  String targetId = '',
  String title = '',
  String dueDate = '',
}) async {
  Map<String, dynamic>? existing;
  if (noteId != null && noteId.isNotEmpty) {
    existing = store.byId(PopulationStore.collectionHandoverNotes, noteId);
  }
  if (existing == null && targetId.isNotEmpty) {
    for (final r in store.items(PopulationStore.collectionHandoverNotes)) {
      if ((r['target_type'] ?? '').toString() == targetType &&
          (r['target_id'] ?? '').toString() == targetId) {
        existing = r;
        break;
      }
    }
  }
  final result = await showDialog<Map<String, dynamic>>(
    context: context,
    builder: (_) => _HandoverFormDialog(
      existing: existing,
      initialTitle: title,
      initialDueDate: dueDate,
      initialTargetType: targetType,
      initialTargetId: targetId,
      lockTarget: targetId.isNotEmpty || existing != null,
    ),
  );
  if (result == null) return false;
  if (existing == null) {
    await store.add(PopulationStore.collectionHandoverNotes, result);
  } else {
    await store.update(
      PopulationStore.collectionHandoverNotes,
      (existing['id'] ?? '').toString(),
      result,
    );
  }
  return true;
}

/// 查找某条到期事项已登记的交接备注（用于在来源卡片上显示状态）。
Map<String, dynamic>? handoverNoteFor(
  PopulationStore store, {
  required String targetType,
  required String targetId,
}) {
  if (targetId.isEmpty) return null;
  for (final r in store.items(PopulationStore.collectionHandoverNotes)) {
    if ((r['target_type'] ?? '').toString() == targetType &&
        (r['target_id'] ?? '').toString() == targetId) {
      return r;
    }
  }
  return null;
}

class HandoverNotesPage extends StatefulWidget {
  const HandoverNotesPage({super.key, required this.state, this.store});

  final AppState state;
  final PopulationStore? store;

  @override
  State<HandoverNotesPage> createState() => _HandoverNotesPageState();
}

class _HandoverNotesPageState extends State<HandoverNotesPage> {
  late PopulationStore _store;
  bool _ownsStore = false;
  String _filter = 'all';

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? PopulationStore(widget.state);
    _ownsStore = widget.store == null;
    _store.ensureLoaded();
  }

  @override
  void dispose() {
    if (_ownsStore) _store.dispose();
    super.dispose();
  }

  Future<void> _edit([Map<String, dynamic>? existing]) async {
    final ok = await showHandoverEditor(
      context,
      store: _store,
      noteId: existing?['id']?.toString(),
      targetType: (existing?['target_type'] ?? kHandoverTypeOther).toString(),
      targetId: (existing?['target_id'] ?? '').toString(),
      title: (existing?['title'] ?? '').toString(),
      dueDate: (existing?['due_date'] ?? '').toString(),
    );
    if (ok && mounted) plannerSnack(context, existing == null ? '已添加交接备注' : '已保存交接备注');
  }

  Future<void> _delete(Map<String, dynamic> row) async {
    final ok = await plannerConfirm(
      context,
      title: '删除交接备注',
      message: '确定删除「${row['title'] ?? '交接备注'}」吗？',
    );
    if (!ok) return;
    await _store.remove(
      PopulationStore.collectionHandoverNotes,
      (row['id'] ?? '').toString(),
    );
    if (mounted) plannerSnack(context, '已删除交接备注');
  }

  Future<void> _toggleDone(Map<String, dynamic> row) async {
    final done = handoverCompleted(row);
    await _store.update(
      PopulationStore.collectionHandoverNotes,
      (row['id'] ?? '').toString(),
      <String, dynamic>{...row, 'completed': !done},
    );
    if (mounted) plannerSnack(context, done ? '已恢复为待交接' : '已标记交接完成');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    return Scaffold(
      key: const ValueKey('handover-notes-page'),
      appBar: AppBar(title: const Text('到期交接')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('handover-add'),
        onPressed: () => _edit(),
        icon: const Icon(Icons.add),
        label: const Text('新增交接'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _store]),
        builder: (context, _) {
          final all = _store.items(PopulationStore.collectionHandoverNotes);
          final dueCount = all.where((r) => handoverIsDue(r, now)).length;
          final pending =
              all.where((r) => !handoverCompleted(r)).toList(growable: false);
          final filtered = switch (_filter) {
            'pending' => pending,
            'done' => all.where(handoverCompleted).toList(growable: false),
            'due' => all.where((r) => handoverIsDue(r, now)).toList(growable: false),
            _ => all,
          };
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('handover-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '共 ${all.length} 条交接 · 待交接 ${pending.length} 条 · 临期/到期 $dueCount 条',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '到期前 14 天（可改）进入「需要留意」，清单包含交接对象、联系人、资料位置与备注',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _chip('handover-filter-all', '全部', 'all'),
                    _chip('handover-filter-pending', '待交接', 'pending'),
                    _chip('handover-filter-due', '临期/到期', 'due'),
                    _chip('handover-filter-done', '已完成', 'done'),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              if (filtered.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 36),
                  child: Center(
                    child: Text(
                      all.isEmpty ? '还没有交接备注，点右下角新增' : '没有符合条件的交接',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              else
                for (final row in filtered) _buildCard(cs, row, now),
              const SizedBox(height: 8),
              const PlannerNote(
                '交接清单仅保存在当前成员本机；租房/保单/车辆/订阅卡片上的「交接给家人」也会写入这里。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _chip(String key, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        key: ValueKey(key),
        label: Text(label),
        selected: _filter == value,
        visualDensity: VisualDensity.compact,
        onSelected: (_) => setState(() => _filter = value),
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> row, DateTime now) {
    final id = (row['id'] ?? '').toString();
    final title = (row['title'] ?? '').toString().trim();
    final type = handoverTypeLabel(row['target_type']);
    final due = handoverIsDue(row, now);
    final done = handoverCompleted(row);
    final checklist = handoverChecklistSummary(row);
    return Card(
      key: ValueKey('handover-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title.isEmpty ? type : title,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: done
                        ? cs.primaryContainer.withValues(alpha: 0.7)
                        : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    type,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: done ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              handoverDueLabel(row, now),
              key: ValueKey('handover-due-$id'),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: due ? FontWeight.w700 : FontWeight.w400,
                color: due ? cs.error : cs.onSurfaceVariant,
              ),
            ),
            if (checklist.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  checklist,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('handover-toggle-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _toggleDone(row),
                  child: Text(done ? '恢复待交接' : '标记完成'),
                ),
                TextButton(
                  key: ValueKey('handover-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _edit(row),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('handover-delete-$id'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: cs.error,
                  ),
                  onPressed: () => _delete(row),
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

class _HandoverFormDialog extends StatefulWidget {
  const _HandoverFormDialog({
    this.existing,
    this.initialTitle = '',
    this.initialDueDate = '',
    this.initialTargetType = kHandoverTypeOther,
    this.initialTargetId = '',
    this.lockTarget = false,
  });

  final Map<String, dynamic>? existing;
  final String initialTitle;
  final String initialDueDate;
  final String initialTargetType;
  final String initialTargetId;
  final bool lockTarget;

  @override
  State<_HandoverFormDialog> createState() => _HandoverFormDialogState();
}

class _HandoverFormDialogState extends State<_HandoverFormDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _assigneeCtrl;
  late final TextEditingController _contactCtrl;
  late final TextEditingController _docCtrl;
  late final TextEditingController _notesCtrl;
  late String _dueDate;
  late String _targetType;
  late bool _completed;
  String _error = '';

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleCtrl = TextEditingController(
      text: (e?['title'] ?? widget.initialTitle).toString(),
    );
    _assigneeCtrl =
        TextEditingController(text: (e?['assignee'] ?? '').toString());
    _contactCtrl = TextEditingController(text: (e?['contact'] ?? '').toString());
    _docCtrl = TextEditingController(
      text: (e?['document_location'] ?? '').toString(),
    );
    _notesCtrl = TextEditingController(text: (e?['notes'] ?? '').toString());
    final due = (e?['due_date'] ?? widget.initialDueDate).toString().trim();
    _dueDate = due;
    final type = (e?['target_type'] ?? widget.initialTargetType)
        .toString()
        .trim();
    _targetType = kHandoverTypeLabels.containsKey(type) ? type : kHandoverTypeOther;
    _completed = e == null ? false : handoverCompleted(e);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _assigneeCtrl.dispose();
    _contactCtrl.dispose();
    _docCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '请填写事项名称（如 房租合同到期）');
      return;
    }
    final e = widget.existing;
    Navigator.of(context).pop(<String, dynamic>{
      if (e?['id'] != null) 'id': e!['id'],
      'title': title,
      'target_type': _targetType,
      'target_id': (e?['target_id'] ?? widget.initialTargetId).toString(),
      'due_date': _dueDate.trim().isEmpty ? null : _dueDate.trim(),
      'assignee': _assigneeCtrl.text.trim(),
      'contact': _contactCtrl.text.trim(),
      'document_location': _docCtrl.text.trim(),
      'notes': _notesCtrl.text.trim(),
      'completed': _completed,
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.existing == null ? '交接给家人' : '编辑交接备注'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('handover-form-title'),
              controller: _titleCtrl,
              decoration: const InputDecoration(labelText: '事项名称 *'),
            ),
            const SizedBox(height: 10),
            if (!widget.lockTarget)
              AppDropdownField<String>(
                key: const ValueKey('handover-form-type'),
                label: '类型',
                value: _targetType,
                items: [
                  for (final e in kHandoverTypeLabels.entries)
                    AppDropdownOption<String>(value: e.key, label: e.value),
                ],
                onChanged: (v) => setState(
                  () => _targetType = v ?? kHandoverTypeOther,
                ),
              ),
            if (!widget.lockTarget) const SizedBox(height: 10),
            AppDatePickerField(
              key: const ValueKey('handover-form-due'),
              label: '到期日',
              value: _dueDate.isEmpty ? null : _dueDate,
              onChanged: (v) => setState(() => _dueDate = v ?? ''),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('handover-form-assignee'),
              controller: _assigneeCtrl,
              decoration: const InputDecoration(labelText: '交接给谁（家人）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('handover-form-contact'),
              controller: _contactCtrl,
              decoration: const InputDecoration(labelText: '联系人 / 电话（选填）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('handover-form-doc-location'),
              controller: _docCtrl,
              decoration: const InputDecoration(labelText: '资料位置（选填）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('handover-form-notes'),
              controller: _notesCtrl,
              maxLines: 2,
              decoration: const InputDecoration(labelText: '备注（选填）'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('已完成交接'),
              value: _completed,
              onChanged: (v) => setState(() => _completed = v),
            ),
            if (_error.isNotEmpty)
              Text(
                _error,
                style: TextStyle(color: cs.error, fontSize: 12.5),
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
          key: const ValueKey('handover-form-save'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
