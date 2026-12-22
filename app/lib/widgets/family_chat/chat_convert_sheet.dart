import 'package:flutter/material.dart';

import 'chat_c4_models.dart';

/// 消息转任务表单（v1.9 C4）：按 target 收集服务端 convert 需要的字段。
///
/// - `handoff`：必须选一位接手人（其它家庭成员，不能是自己）；
/// - `ledger`：金额必填（> 0 元），可选收支类型/分类/备注；
/// - `todo`：标题（预填消息摘要）/ 截止日期；
/// - `shopping`：标题 / 数量。
Future<ChatConvertRequest?> showChatConvertSheet(
  BuildContext context, {
  required String target,
  required List<Map<String, dynamic>> members,
  String? selfMemberId,
  String? defaultTitle,
}) {
  return showModalBottomSheet<ChatConvertRequest>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
      ),
      child: _ChatConvertSheet(
        target: target,
        members: members,
        selfMemberId: selfMemberId,
        defaultTitle: defaultTitle,
      ),
    ),
  );
}

class _ChatConvertSheet extends StatefulWidget {
  const _ChatConvertSheet({
    required this.target,
    required this.members,
    this.selfMemberId,
    this.defaultTitle,
  });

  final String target;
  final List<Map<String, dynamic>> members;
  final String? selfMemberId;
  final String? defaultTitle;

  @override
  State<_ChatConvertSheet> createState() => _ChatConvertSheetState();
}

class _ChatConvertSheetState extends State<_ChatConvertSheet> {
  final _titleCtrl = TextEditingController();
  final _dueCtrl = TextEditingController();
  final _noteCtrl = TextEditingController();
  final _amountCtrl = TextEditingController();
  final _categoryCtrl = TextEditingController();
  final _qtyCtrl = TextEditingController();

  String? _assigneeId;
  String _ledgerType = 'expense';
  String? _error;

  @override
  void initState() {
    super.initState();
    final title = (widget.defaultTitle ?? '').trim();
    _titleCtrl.text = title.length > 80 ? '${title.substring(0, 80)}…' : title;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _dueCtrl.dispose();
    _noteCtrl.dispose();
    _amountCtrl.dispose();
    _categoryCtrl.dispose();
    _qtyCtrl.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> get _assignees => widget.members
      .where((m) =>
          (m['id']?.toString() ?? '').isNotEmpty &&
          (widget.selfMemberId == null ||
              m['id']?.toString() != widget.selfMemberId))
      .toList();

  void _submit() {
    final target = widget.target;
    switch (target) {
      case ChatConvertTargets.handoff:
        if (_assigneeId == null || _assigneeId!.isEmpty) {
          setState(() => _error = '请选择接手人');
          return;
        }
        Navigator.of(context).pop(ChatConvertRequest(
          target: target,
          assigneeId: _assigneeId,
          title: _titleCtrl.text.trim(),
          dueDate: _dueCtrl.text.trim(),
          note: _noteCtrl.text.trim(),
        ));
        return;
      case ChatConvertTargets.ledger:
        final amount = num.tryParse(_amountCtrl.text.trim());
        if (amount == null || amount <= 0) {
          setState(() => _error = '请输入大于 0 的金额');
          return;
        }
        Navigator.of(context).pop(ChatConvertRequest(
          target: target,
          amount: amount,
          type: _ledgerType,
          category: _categoryCtrl.text.trim(),
          note: _noteCtrl.text.trim(),
          title: _titleCtrl.text.trim(),
        ));
        return;
      case ChatConvertTargets.shopping:
        Navigator.of(context).pop(ChatConvertRequest(
          target: target,
          title: _titleCtrl.text.trim(),
          qty: _qtyCtrl.text.trim().isEmpty ? null : _qtyCtrl.text.trim(),
          note: _noteCtrl.text.trim(),
        ));
        return;
      case ChatConvertTargets.todo:
      default:
        if (_titleCtrl.text.trim().isEmpty) {
          setState(() => _error = '请填写待办标题');
          return;
        }
        Navigator.of(context).pop(ChatConvertRequest(
          target: target,
          title: _titleCtrl.text.trim(),
          dueDate: _dueCtrl.text.trim(),
          note: _noteCtrl.text.trim(),
        ));
    }
  }

  InputDecoration _dec(String label, {String? hint}) => InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        border: const OutlineInputBorder(),
      );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final target = widget.target;
    final label = chatConvertTargetLabel(target);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '转为$label',
              key: const Key('chat_convert_title_bar'),
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 12),
            if (target == ChatConvertTargets.handoff) ...[
              Text(
                '选择接手人',
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 6),
              if (_assignees.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    '暂无其他家庭成员可作为接手人',
                    key: const Key('chat_convert_no_assignee'),
                    style: TextStyle(color: scheme.error, fontSize: 13),
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final m in _assignees)
                      ChoiceChip(
                        key: Key('chat_convert_assignee_${m['id']}'),
                        label: Text(m['name']?.toString() ?? '成员'),
                        selected: _assigneeId == m['id']?.toString(),
                        onSelected: (_) => setState(() {
                          _assigneeId = m['id']?.toString();
                          _error = null;
                        }),
                      ),
                  ],
                ),
              const SizedBox(height: 12),
            ],
            if (target == ChatConvertTargets.ledger) ...[
              TextField(
                key: const Key('chat_convert_amount'),
                controller: _amountCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: _dec('金额（元）', hint: '例如 35.5'),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  ChoiceChip(
                    key: const Key('chat_convert_type_expense'),
                    label: const Text('支出'),
                    selected: _ledgerType == 'expense',
                    onSelected: (_) => setState(() => _ledgerType = 'expense'),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    key: const Key('chat_convert_type_income'),
                    label: const Text('收入'),
                    selected: _ledgerType == 'income',
                    onSelected: (_) => setState(() => _ledgerType = 'income'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('chat_convert_category'),
                controller: _categoryCtrl,
                decoration: _dec('分类（可选）', hint: '餐饮 / 日用 / 交通…'),
              ),
              const SizedBox(height: 10),
            ],
            if (target != ChatConvertTargets.ledger) ...[
              TextField(
                key: const Key('chat_convert_title'),
                controller: _titleCtrl,
                maxLength: 200,
                decoration: _dec('标题'),
              ),
              if (target == ChatConvertTargets.todo ||
                  target == ChatConvertTargets.handoff) ...[
                const SizedBox(height: 4),
                TextField(
                  key: const Key('chat_convert_due'),
                  controller: _dueCtrl,
                  decoration: _dec('截止日期（可选）', hint: 'YYYY-MM-DD'),
                ),
              ],
              if (target == ChatConvertTargets.shopping) ...[
                const SizedBox(height: 4),
                TextField(
                  key: const Key('chat_convert_qty'),
                  controller: _qtyCtrl,
                  decoration: _dec('数量（可选）', hint: '例如 2 斤 / 1 盒'),
                ),
              ],
            ],
            if (target != ChatConvertTargets.todo) ...[
              const SizedBox(height: 10),
              TextField(
                key: const Key('chat_convert_note'),
                controller: _noteCtrl,
                maxLines: 2,
                decoration: _dec('备注（可选）'),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                key: const Key('chat_convert_error'),
                style: TextStyle(color: scheme.error, fontSize: 13),
              ),
            ],
            const SizedBox(height: 14),
            FilledButton(
              key: const Key('chat_convert_submit'),
              onPressed: _submit,
              child: Text('确认转为$label'),
            ),
          ],
        ),
      ),
    );
  }
}
