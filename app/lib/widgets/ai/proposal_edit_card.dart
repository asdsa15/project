import 'package:flutter/material.dart';

/// 提交编辑后的 action（保留原始 type 与非编辑字段，金额为规范化后的数值）。
typedef ProposalSubmitCallback = Future<void> Function(Map<String, dynamic> edited);

/// 撤销回调（宿主用回执 id 调 `POST /api/actions/undo`）。
typedef ProposalUndoCallback = Future<void> Function();

/// 固定 key：稳定定位（测试与无障碍共用）。
const ValueKey<String> kProposalEditAmountKey = ValueKey('proposal_edit_amount');
const ValueKey<String> kProposalEditCategoryKey = ValueKey('proposal_edit_category');
const ValueKey<String> kProposalEditSubmitKey = ValueKey('proposal_edit_submit');

final RegExp _moneyPattern = RegExp(r'^\d+(\.\d{1,2})?$');
final RegExp _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 金额校验：非空、数字、最多两位小数、> 0。
/// 通过时返回 null；否则返回面向用户的错误文案。
String? validateProposalAmountInput(String? raw) {
  final value = (raw ?? '').trim();
  if (value.isEmpty) return '请填写金额';
  if (!_moneyPattern.hasMatch(value)) {
    if (value.startsWith('-')) return '金额必须大于 0';
    if (RegExp(r'^\d+\.\d{3,}$').hasMatch(value)) return '金额最多保留两位小数';
    return '请输入有效金额（数字，最多两位小数）';
  }
  final amount = double.tryParse(value);
  if (amount == null || !amount.isFinite) return '请输入有效金额';
  if (amount <= 0) return '金额必须大于 0';
  if (amount > 999999999.99) return '金额超出可保存范围';
  return null;
}

/// 两位小数规范化（'12' → '12.00'，' 12.5 ' → '12.50'）。调用前应先通过校验。
String normalizeProposalAmount(String raw) => double.parse(raw.trim()).toStringAsFixed(2);

/// 日期校验（YYYY-MM-DD，必须是真实存在的日历日期）。[required] 为 false 时允许留空。
String? validateProposalDateInput(String? raw, {bool required = true}) {
  final value = (raw ?? '').trim();
  if (value.isEmpty) return required ? '请填写日期（YYYY-MM-DD）' : null;
  if (!_datePattern.hasMatch(value)) return '日期格式应为 YYYY-MM-DD';
  final parsed = DateTime.tryParse('${value}T00:00:00');
  if (parsed == null || parsed.year < 1900 || parsed.year > 2100) return '日期无效';
  final month = parsed.month.toString().padLeft(2, '0');
  final day = parsed.day.toString().padLeft(2, '0');
  if ('${parsed.year.toString().padLeft(4, '0')}-$month-$day' != value) return '日期无效';
  return null;
}

/// v1.8 §3.1B：AI 回复气泡内联的可编辑提案卡（人机协同记忆 UI）。
///
/// 读取服务端提案的 action 结构（`ai_actions.action` / 消息 `actions[]` 元素，
/// 即 `{type: 'transaction', amount, category, occurred_at, note, tx_type}` 等），
/// 依据 action 实际包含的字段渲染可编辑控件：
///   amount/expected_amount_cents（金额）、category（分类）、occurred_at（日期）、
///   title（标题）、due_date（截止日期）、note（备注）。
///
/// 提交：校验通过后调用 [onSubmit]，入参为**编辑后的完整 action**（保留 type 等
/// 非编辑字段；金额规范化为两位小数，界面显示与 payload 完全一致）。宿主按既有
/// 接口包成 `{kind:'ai', id, conversation, proposal_id, action: edited}` 调
/// `POST /api/actions/commit`。提交中禁用按钮防重；失败保留编辑值并可重试；
/// 成功显示回执；[onUndo] 非空时提供撤销入口。
class ProposalEditCard extends StatefulWidget {
  const ProposalEditCard({
    super.key,
    required this.action,
    this.proposalId,
    this.status,
    this.resultId,
    this.onSubmit,
    this.onUndo,
  });

  /// 原始提案 action（`proposal.action`，已剥离 proposal_id 等回执字段）。
  final Map<String, dynamic> action;

  /// 服务端提案 id（仅用于展示/测试定位；提交由宿主附带）。
  final String? proposalId;

  /// 服务端回执状态：`proposed` / `committed` / `undone`；为空按待处理展示。
  final String? status;

  /// 成功回执 id（宿主回传时用于在成功态展示 `回执 #id`）。
  final String? resultId;

  /// 提交回调；为空时只读（不显示提交按钮）。
  final ProposalSubmitCallback? onSubmit;

  /// 撤销回调；非空且已提交时显示撤销入口。
  final ProposalUndoCallback? onUndo;

  @override
  State<ProposalEditCard> createState() => _ProposalEditCardState();
}

class _ProposalEditCardState extends State<ProposalEditCard> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  String? _amountKey;
  bool _amountIsCents = false;
  TextEditingController? _amountCtrl;
  TextEditingController? _categoryCtrl;
  TextEditingController? _occurredAtCtrl;
  TextEditingController? _dueDateCtrl;
  TextEditingController? _titleCtrl;
  TextEditingController? _noteCtrl;

  bool _submitting = false;
  bool _committed = false;
  bool _undone = false;
  bool _undoing = false;
  String? _submitError;
  String? _undoError;
  Map<String, dynamic>? _submittedPayload;

  @override
  void initState() {
    super.initState();
    final action = widget.action;
    if (action.containsKey('amount')) {
      _amountKey = 'amount';
    } else if (action.containsKey('expected_amount_cents')) {
      _amountKey = 'expected_amount_cents';
      _amountIsCents = true;
    }
    if (_amountKey != null) {
      _amountCtrl = TextEditingController(text: _initialText(_amountKey!));
    }
    if (action.containsKey('category')) {
      _categoryCtrl = TextEditingController(text: _initialText('category'));
    }
    if (action.containsKey('occurred_at')) {
      _occurredAtCtrl = TextEditingController(text: _initialText('occurred_at'));
    }
    if (action.containsKey('title')) {
      _titleCtrl = TextEditingController(text: _initialText('title'));
    }
    if (action.containsKey('due_date')) {
      _dueDateCtrl = TextEditingController(text: _initialText('due_date'));
    }
    if (action.containsKey('note')) {
      _noteCtrl = TextEditingController(text: _initialText('note'));
    }
    _syncInitialStatus(widget.status);
  }

  void _syncInitialStatus(String? status) {
    if (status == 'committed') {
      _committed = true;
      _undone = false;
    } else if (status == 'undone') {
      _committed = true;
      _undone = true;
    }
  }

  String _initialText(String key) {
    final value = widget.action[key];
    if (value == null) return '';
    if (key == 'amount' || key == 'expected_amount_cents') {
      final number = value is num ? value.toDouble() : double.tryParse(value.toString());
      if (number == null || !number.isFinite) return '';
      if (key == 'expected_amount_cents') return (number / 100).toStringAsFixed(2);
      return number.toStringAsFixed(2);
    }
    final text = value.toString().trim();
    return text == 'null' ? '' : text;
  }

  @override
  void didUpdateWidget(covariant ProposalEditCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.status != oldWidget.status) {
      if (widget.status == 'committed' || widget.status == 'undone') {
        _submittedPayload ??= Map<String, dynamic>.from(widget.action);
        _syncInitialStatus(widget.status);
      }
    }
  }

  @override
  void dispose() {
    _amountCtrl?.dispose();
    _categoryCtrl?.dispose();
    _occurredAtCtrl?.dispose();
    _dueDateCtrl?.dispose();
    _titleCtrl?.dispose();
    _noteCtrl?.dispose();
    super.dispose();
  }

  bool get _handled => _committed;

  /// 由界面当前值构造提交 payload：先取规范化金额，再同步回输入框，
  /// 保证“界面显示 == 服务端 payload”。
  Map<String, dynamic> _buildEditedAction() {
    final out = Map<String, dynamic>.from(widget.action);
    if (_amountKey != null && _amountCtrl != null) {
      final normalized = normalizeProposalAmount(_amountCtrl!.text);
      final yuan = double.parse(normalized);
      if (_amountIsCents) {
        out['expected_amount_cents'] = (yuan * 100).round();
      } else {
        out['amount'] = yuan;
      }
      _setControllerText(_amountCtrl!, normalized);
    }
    if (_categoryCtrl != null) {
      final value = _categoryCtrl!.text.trim();
      out['category'] = value;
      _setControllerText(_categoryCtrl!, value);
    }
    if (_titleCtrl != null) {
      final value = _titleCtrl!.text.trim();
      out['title'] = value;
      _setControllerText(_titleCtrl!, value);
    }
    if (_occurredAtCtrl != null) {
      final value = _occurredAtCtrl!.text.trim();
      out['occurred_at'] = value;
      _setControllerText(_occurredAtCtrl!, value);
    }
    if (_dueDateCtrl != null) {
      final value = _dueDateCtrl!.text.trim();
      if (value.isEmpty) {
        out.remove('due_date');
      } else {
        out['due_date'] = value;
        _setControllerText(_dueDateCtrl!, value);
      }
    }
    if (_noteCtrl != null) {
      final value = _noteCtrl!.text.trim();
      if (value.isEmpty) {
        out.remove('note');
      } else {
        out['note'] = value;
        _setControllerText(_noteCtrl!, value);
      }
    }
    return out;
  }

  void _setControllerText(TextEditingController controller, String text) {
    if (controller.text == text) return;
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  Future<void> _submit() async {
    if (_submitting || _handled) return;
    final form = _formKey.currentState;
    if (form == null || !form.validate()) {
      if (mounted) setState(() => _submitError = null);
      return;
    }
    final callback = widget.onSubmit;
    if (callback == null) return;
    final edited = _buildEditedAction();
    FocusScope.of(context).unfocus();
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    try {
      await callback(edited);
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _committed = true;
        _undone = false;
        _submittedPayload = edited;
      });
    } catch (e) {
      if (!mounted) return;
      // 失败保留全部编辑值与输入框内容，按钮恢复可点以重试。
      setState(() {
        _submitting = false;
        _submitError = '提交失败：${describeProposalError(e)}';
      });
    }
  }

  Future<void> _undo() async {
    final callback = widget.onUndo;
    if (_undoing || _undone || !_committed || callback == null) return;
    setState(() {
      _undoing = true;
      _undoError = null;
    });
    try {
      await callback();
      if (!mounted) return;
      setState(() {
        _undoing = false;
        _undone = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _undoing = false;
        _undoError = '撤销失败：${describeProposalError(e)}';
      });
    }
  }

  Future<void> _pickDate(TextEditingController controller) async {
    DateTime initial = DateTime.now();
    final parsed = DateTime.tryParse(controller.text.trim());
    if (parsed != null && parsed.year >= 2000 && parsed.year <= 2100) {
      initial = parsed;
    }
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    final text = '${picked.year.toString().padLeft(4, '0')}-'
        '${picked.month.toString().padLeft(2, '0')}-'
        '${picked.day.toString().padLeft(2, '0')}';
    setState(() {
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    });
  }

  String _titleForType(String type) {
    switch (type) {
      case 'transaction':
        return 'AI 提案 · 记一笔';
      case 'reimbursement':
        return 'AI 提案 · 报销';
      case 'todo':
        return 'AI 提案 · 新建待办';
      case 'wishlist':
        return 'AI 提案 · 加入心愿单';
      case 'shopping':
        return 'AI 提案 · 加入购物清单';
      case 'pantry':
        return 'AI 提案 · 加入冰箱库存';
      case 'recipe':
        return 'AI 提案 · 保存菜谱';
      case 'handoff':
        return 'AI 提案 · 交接';
      case 'homework':
        return 'AI 提案 · 作业';
      case 'shift_exception':
        return 'AI 提案 · 排班调整';
      case 'memory':
        return 'AI 提案 · 记住';
      default:
        return 'AI 提案';
    }
  }

  IconData _iconForType(String type) {
    switch (type) {
      case 'transaction':
      case 'reimbursement':
        return Icons.receipt_long_rounded;
      case 'todo':
      case 'homework':
        return Icons.checklist_rounded;
      case 'memory':
        return Icons.psychology_alt_rounded;
      case 'wishlist':
        return Icons.card_giftcard_rounded;
      default:
        return Icons.playlist_add_check_rounded;
    }
  }

  /// 成功回执里的摘要：与提交 payload 一致（金额两位小数 / 分类 / 日期 / 标题 / 备注）。
  String _receiptSummary(Map<String, dynamic> action, String type) {
    final parts = <String>[];
    if (type == 'transaction') {
      parts.add(action['tx_type'] == 'income' ? '收入' : '支出');
    }
    if (action.containsKey('amount')) {
      final amount = double.tryParse(action['amount'].toString());
      if (amount != null) parts.add('¥${amount.toStringAsFixed(2)}');
    } else if (action.containsKey('expected_amount_cents')) {
      final cents = action['expected_amount_cents'];
      if (cents is num) parts.add('¥${(cents / 100).toStringAsFixed(2)}');
    }
    if (type == 'transaction' && _categoryCtrl != null) {
      final category = action['category']?.toString() ?? '';
      if (category.isNotEmpty) parts.add(category);
    }
    final occurredAt = action['occurred_at']?.toString() ?? '';
    if (occurredAt.isNotEmpty && type == 'transaction') parts.add(occurredAt);
    final title = action['title']?.toString() ?? '';
    if (title.isNotEmpty) parts.add(title);
    final due = action['due_date']?.toString() ?? '';
    if (due.isNotEmpty) parts.add('截止 $due');
    final note = action['note']?.toString() ?? '';
    if (note.isNotEmpty) parts.add(note);
    return parts.isEmpty ? '已确认' : parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final type = widget.action['type']?.toString() ?? '';
    final title = _titleForType(type);
    final cardKey = 'proposal_edit_card_${widget.proposalId ?? (type.isEmpty ? 'unknown' : type)}';
    final Widget body;
    if (_handled) {
      body = _buildReceipt(cs, type, title);
    } else {
      body = _buildEditor(cs, type, title);
    }
    return Container(
      key: ValueKey(cardKey),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: _handled ? 0.25 : 0.45)),
      ),
      child: body,
    );
  }

  Widget _header(ColorScheme cs, String title, {String? trailing}) {
    return Row(
      children: [
        Icon(_iconForType(widget.action['type']?.toString() ?? ''), size: 18, color: cs.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title,
            style: TextStyle(fontWeight: FontWeight.bold, color: cs.primary, fontSize: 13),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (trailing != null)
          Text(trailing, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
      ],
    );
  }

  Widget _buildReceipt(ColorScheme cs, String type, String title) {
    final payload = _submittedPayload ?? widget.action;
    final receiptId = widget.resultId;
    final String receipt;
    if (_undone) {
      receipt = '已撤销 · 回执已保留';
    } else if (receiptId != null && receiptId.isNotEmpty) {
      receipt = '已提交 · 回执 #$receiptId';
    } else {
      receipt = '已提交 · 回执已生成';
    }
    final showUndo = !_undone && widget.onUndo != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(cs, title, trailing: _undone ? '已撤销' : '已提交'),
        const SizedBox(height: 8),
        Row(
          children: [
            Icon(
              _undone ? Icons.undo_rounded : Icons.check_circle_rounded,
              size: 16,
              color: _undone ? Colors.orange : Colors.green,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                receipt,
                key: const ValueKey('proposal_edit_receipt'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: _undone ? Colors.orange : Colors.green,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          _receiptSummary(payload, type),
          key: const ValueKey('proposal_edit_summary'),
          style: const TextStyle(fontSize: 13),
        ),
        if (_undoError != null) ...[
          const SizedBox(height: 6),
          Text(
            _undoError!,
            key: const ValueKey('proposal_edit_undo_error'),
            style: TextStyle(fontSize: 12, color: cs.error),
          ),
        ],
        if (showUndo) ...[
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              key: const ValueKey('proposal_edit_undo'),
              onPressed: _undoing ? null : _undo,
              icon: _undoing
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.undo_rounded, size: 16),
              label: Text(_undoing ? '撤销中…' : '撤销'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildEditor(ColorScheme cs, String type, String title) {
    final fields = <Widget>[];
    if (_amountCtrl != null) {
      fields.add(TextFormField(
        key: kProposalEditAmountKey,
        controller: _amountCtrl,
        enabled: !_submitting,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textInputAction: TextInputAction.next,
        decoration: InputDecoration(
          labelText: type == 'reimbursement' ? '预计金额（元）' : '金额（元）',
          prefixText: '¥ ',
          hintText: '0.00',
          helperText: '大于 0，最多两位小数',
          isDense: true,
          border: const OutlineInputBorder(),
        ),
        validator: validateProposalAmountInput,
      ));
    }
    if (_categoryCtrl != null) {
      fields.add(TextFormField(
        key: kProposalEditCategoryKey,
        controller: _categoryCtrl,
        enabled: !_submitting,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(
          labelText: '分类',
          hintText: '例如：餐饮 / 交通 / 购物',
          isDense: true,
          border: OutlineInputBorder(),
        ),
        validator: (raw) => (raw ?? '').trim().isEmpty ? '请填写分类' : null,
      ));
    }
    if (_occurredAtCtrl != null) {
      fields.add(TextFormField(
        key: const ValueKey('proposal_edit_occurred_at'),
        controller: _occurredAtCtrl,
        enabled: !_submitting,
        keyboardType: TextInputType.datetime,
        textInputAction: TextInputAction.next,
        decoration: InputDecoration(
          labelText: '日期（YYYY-MM-DD）',
          isDense: true,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            key: const ValueKey('proposal_edit_occurred_at_pick'),
            tooltip: '选择日期',
            icon: const Icon(Icons.calendar_today_rounded, size: 18),
            onPressed: _submitting ? null : () => _pickDate(_occurredAtCtrl!),
          ),
        ),
        validator: (raw) => validateProposalDateInput(raw),
      ));
    }
    if (_titleCtrl != null) {
      fields.add(TextFormField(
        key: const ValueKey('proposal_edit_title'),
        controller: _titleCtrl,
        enabled: !_submitting,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(
          labelText: '标题',
          isDense: true,
          border: OutlineInputBorder(),
        ),
        validator: (raw) => (raw ?? '').trim().isEmpty ? '请填写标题' : null,
      ));
    }
    if (_dueDateCtrl != null) {
      fields.add(TextFormField(
        key: const ValueKey('proposal_edit_due_date'),
        controller: _dueDateCtrl,
        enabled: !_submitting,
        keyboardType: TextInputType.datetime,
        textInputAction: TextInputAction.next,
        decoration: InputDecoration(
          labelText: '截止日期（YYYY-MM-DD，可留空）',
          isDense: true,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            key: const ValueKey('proposal_edit_due_date_pick'),
            tooltip: '选择截止日期',
            icon: const Icon(Icons.calendar_today_rounded, size: 18),
            onPressed: _submitting ? null : () => _pickDate(_dueDateCtrl!),
          ),
        ),
        validator: (raw) => validateProposalDateInput(raw, required: false),
      ));
    }
    if (_noteCtrl != null) {
      fields.add(TextFormField(
        key: const ValueKey('proposal_edit_note'),
        controller: _noteCtrl,
        enabled: !_submitting,
        minLines: 1,
        maxLines: 3,
        maxLength: 2000,
        decoration: const InputDecoration(
          labelText: '备注（可选）',
          isDense: true,
          border: OutlineInputBorder(),
          counterText: '',
        ),
      ));
    }
    final editable = fields.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(cs, title, trailing: _submitError == null ? null : '未提交'),
        const SizedBox(height: 8),
        if (editable)
          Form(
            key: _formKey,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < fields.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  fields[i],
                ],
              ],
            ),
          )
        else
          Text(
            '该提案暂无可编辑字段，可直接确认提交。',
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
        const SizedBox(height: 8),
        if (_submitError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.error_outline_rounded, size: 16, color: cs.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _submitError!,
                    key: const ValueKey('proposal_edit_error'),
                    style: TextStyle(fontSize: 12.5, color: cs.error),
                  ),
                ),
              ],
            ),
          ),
        if (widget.onSubmit != null)
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                _submitError != null ? '已保留你的修改，可重试' : '核对无误后提交',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                key: kProposalEditSubmitKey,
                onPressed: _submitting ? null : _submit,
                icon: _submitting
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check_rounded, size: 16),
                label: Text(_submitting ? '提交中…' : (_submitError != null ? '重试提交' : '确认提交')),
              ),
            ],
          ),
      ],
    );
  }
}

/// 把异常转成一行可读文案（保留 `HTTP 4xx: 原因` 这类结构化信息）。
String describeProposalError(Object error) {
  final text = error.toString().replaceFirst(RegExp(r'^Exception:\s*'), '').trim();
  return text.isEmpty ? '未知错误' : text;
}
