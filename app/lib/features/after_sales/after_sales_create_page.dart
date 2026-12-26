// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理：新建售后单。
//
// 来源必须是本人记账里的真实流水（支出优先，也接受「收入 · 退款」）；
// 找不到时可手动填写 source_txn_id。金额输入「元」→ 整数「分」提交。
// 一个售后单可包含多个条目：退货退款 / 换货 / 换新 / 保修，各自填写
// 名称、数量、金额、可选期限与保修到期日。留空日期始终保持未知。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_state.dart';
import '../../widgets/common/app_card.dart';
import 'after_sales_models.dart';
import 'after_sales_repository.dart';
import 'after_sales_widgets.dart';

class _DraftItem {
  _DraftItem(this.uid) : deadline = null, warrantyExpiry = null;

  final String uid;
  final TextEditingController name = TextEditingController();
  final TextEditingController quantity = TextEditingController(text: '1');
  final TextEditingController paid = TextEditingController();
  final TextEditingController refundable = TextEditingController();
  final TextEditingController note = TextEditingController();
  String resolution = 'return';
  DateTime? deadline;
  DateTime? warrantyExpiry;

  void dispose() {
    name.dispose();
    quantity.dispose();
    paid.dispose();
    refundable.dispose();
    note.dispose();
  }
}

class AfterSalesCreatePage extends StatefulWidget {
  const AfterSalesCreatePage({
    super.key,
    required this.state,
    this.initialSourceTxnId,
  });

  final AppState state;

  /// 从流水/账单入口进入时，预选该条本人流水（仍可在页面内改选或手动填写）。
  /// 只接受 `afterSalesSourceTxns` 认可的本人流水，其他 id 会被忽略。
  final String? initialSourceTxnId;

  @override
  State<AfterSalesCreatePage> createState() => _AfterSalesCreatePageState();
}

class _AfterSalesCreatePageState extends State<AfterSalesCreatePage> {
  late final AfterSalesRepository _repo;
  final ScrollController _scroll = ScrollController();
  final TextEditingController _title = TextEditingController();
  final TextEditingController _note = TextEditingController();
  final TextEditingController _manualSource = TextEditingController();
  final List<_DraftItem> _items = <_DraftItem>[];
  int _seq = 0;
  bool _manual = false;
  String? _txnId;
  DateTime? _deadline;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _repo = AfterSalesRepository(widget.state);
    _items.add(_newDraft());
    final txns = afterSalesSourceTxns(widget.state);
    if (txns.isEmpty) {
      _manual = true;
    } else {
      final initial = widget.initialSourceTxnId?.trim();
      if (initial != null &&
          initial.isNotEmpty &&
          txns.any((t) => t['id'].toString() == initial)) {
        _txnId = initial;
      }
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _title.dispose();
    _note.dispose();
    _manualSource.dispose();
    for (final it in _items) {
      it.dispose();
    }
    super.dispose();
  }

  _DraftItem _newDraft() => _DraftItem('d${_seq++}');

  void _addItem() {
    setState(() => _items.add(_newDraft()));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _removeItem(_DraftItem item) {
    if (_items.length <= 1) return;
    setState(() => _items.remove(item));
    WidgetsBinding.instance.addPostFrameCallback((_) => item.dispose());
  }

  String _deadlineLabel(String resolution) {
    switch (resolution) {
      case 'return':
        return '退货/退款期限';
      case 'exchange':
        return '换货期限';
      case 'asset':
        return '换新期限';
      case 'warranty':
        return '处理期限';
    }
    return '处理期限';
  }

  String? _validateAndBuild(List<Map<String, dynamic>> outItems) {
    outItems.clear();
    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      final label = '第 ${i + 1} 个条目';
      final name = item.name.text.trim();
      if (name.isEmpty) return '$label：请填写商品名称。';

      final qty = int.tryParse(item.quantity.text.trim());
      if (qty == null || qty < 1 || qty > 9999) {
        return '$label：数量需为 1~9999 的整数。';
      }

      int? paidCents;
      if (item.paid.text.trim().isNotEmpty) {
        final parsed = parseAfterSalesMoney(item.paid.text, allowZero: true);
        if (!parsed.ok) return '$label：实付金额${parsed.error ?? '格式有误'}。';
        paidCents = parsed.cents;
      }

      int? refundableCents;
      if (item.resolution == 'return') {
        if (item.refundable.text.trim().isEmpty) {
          return '$label：退货退款必须填写可退金额。';
        }
        final parsed = parseAfterSalesMoney(item.refundable.text);
        if (!parsed.ok) return '$label：可退金额${parsed.error ?? '格式有误'}。';
        refundableCents = parsed.cents;
      }

      final paidOk = paidCents != null && paidCents > 0;
      outItems.add(<String, dynamic>{
        'name': name,
        'quantity': qty,
        'resolution': item.resolution,
        if (paidOk) 'paid_cents': paidCents,
        // 换货 / 换新 / 保修绝不带 refundable_cents（不制造可退金额）。
        if (item.resolution == 'return') 'refundable_cents': refundableCents,
        if (item.deadline != null) 'deadline': ymdOrNull(item.deadline),
        if (item.warrantyExpiry != null)
          'warranty_expiry': ymdOrNull(item.warrantyExpiry),
        if (item.note.text.trim().isNotEmpty) 'note': item.note.text.trim(),
      });
    }
    if (outItems.isEmpty) return '至少需要一个售后条目。';
    return null;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final sourceId = _manual
        ? _manualSource.text.trim()
        : (_txnId ?? '').trim();
    if (sourceId.isEmpty) {
      setState(
        () => _error = _manual ? '请填写来源流水 ID。' : '请选择一张真实的来源流水（或切换到手动填写）。',
      );
      return;
    }
    final itemBodies = <Map<String, dynamic>>[];
    final validation = _validateAndBuild(itemBodies);
    if (validation != null) {
      setState(() => _error = validation);
      return;
    }
    final title = _title.text.trim();
    final note = _note.text.trim();
    final body = <String, dynamic>{
      'source_txn_id': sourceId,
      if (title.isNotEmpty) 'title': title,
      if (note.isNotEmpty) 'note': note,
      // 整单默认期限：条目没单独填时由服务端套用；null 表示未知，不编造。
      if (_deadline != null) 'deadline': formatYmd(_deadline!),
      'items': itemBodies,
    };
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final created = await _repo.create(body);
      if (!mounted) return;
      Navigator.of(context).pop<AfterSalesCase>(created);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = afterSalesErrorText(e);
      });
    }
  }

  Widget _buildSourceSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final txns = afterSalesSourceTxns(widget.state);
    final selected =
        (_txnId != null && txns.any((t) => t['id'].toString() == _txnId))
        ? _txnId!
        : '';
    if (!_manual && txns.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          InputDecorator(
            decoration: const InputDecoration(
              labelText: '来源流水',
              prefixIcon: Padding(
                padding: EdgeInsets.only(left: 12, right: 8, top: 10),
                child: Icon(Icons.receipt_long_outlined, size: 20),
              ),
              prefixIconConstraints: BoxConstraints(minWidth: 0, minHeight: 0),
              helperText: '支出优先，也接受本人的「收入 · 退款」流水；来源只作标识，不改写原账本。',
              helperMaxLines: 2,
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                key: const ValueKey('after_sales_create_source'),
                value: selected,
                isExpanded: true,
                isDense: true,
                menuMaxHeight: 360,
                onChanged: _submitting
                    ? null
                    : (v) => setState(() {
                        _txnId = (v == null || v.isEmpty) ? null : v;
                        _error = null;
                      }),
                items: <DropdownMenuItem<String>>[
                  const DropdownMenuItem<String>(
                    value: '',
                    child: Text(
                      '请选择来源流水',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  for (final t in txns)
                    DropdownMenuItem<String>(
                      value: t['id'].toString(),
                      child: Text(
                        afterSalesTxnLabel(t),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '共 ${txns.length} 张本人可用流水 · 找不到时可手动填写',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
              TextButton(
                key: const ValueKey('after_sales_create_manual_toggle'),
                onPressed: _submitting
                    ? null
                    : () => setState(() => _manual = true),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text('手动填写来源流水 ID'),
              ),
            ],
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (txns.isEmpty) ...<Widget>[
          AfterSalesBanner(
            message: _noTxnHint(),
            tone: AfterSalesTone.neutral,
            icon: Icons.info_outline_rounded,
          ),
          const SizedBox(height: 10),
        ],
        TextField(
          key: const ValueKey('after_sales_create_manual_source'),
          controller: _manualSource,
          enabled: !_submitting,
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(
            labelText: '来源流水 ID',
            hintText: '粘贴记账流水的 id',
            helperText: '仅作为来源标识保存，不会修改或删除这笔原流水。',
            helperMaxLines: 2,
          ),
        ),
        if (txns.isNotEmpty) ...<Widget>[
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('after_sales_create_manual_toggle'),
              onPressed: _submitting
                  ? null
                  : () => setState(() => _manual = false),
              child: const Text('从我的流水里选择'),
            ),
          ),
        ] else ...<Widget>[
          const SizedBox(height: 6),
          Text(
            '当前没有可选流水：可能是记账还没加载、流水属于其他成员、已删除，或金额为 0。'
            '也可以先去记一笔支出，再回来选用；现在可直接粘贴真实流水 ID。',
            style: TextStyle(
              fontSize: 12,
              height: 1.5,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  String _noTxnHint() {
    if (widget.state.transactions.isEmpty) {
      return 'AppState 里还没有加载到可用流水；可手动填写来源流水 ID（真实存在的记账流水 id）。';
    }
    return 'AppState 里现有流水都不满足条件（需本人、未删除、金额大于 0 的支出或收入/退款）；可手动填写来源流水 ID。';
  }

  Widget _buildItemCard(BuildContext context, int index) {
    final cs = Theme.of(context).colorScheme;
    final item = _items[index];
    final disabled = _submitting;
    final isReturn = item.resolution == 'return';
    final defaultDeadlineHint = _deadline == null
        ? '留空且整单默认期限也未填 → 保持未知'
        : '留空沿用整单默认期限（${formatYmd(_deadline!)}）';
    return AppCard(
      key: ValueKey('after_sales_create_item_${item.uid}'),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                '条目 ${index + 1}',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
              ),
              const Spacer(),
              if (_items.length > 1)
                IconButton(
                  key: ValueKey('after_sales_create_remove_${item.uid}'),
                  tooltip: '删除该条目',
                  visualDensity: VisualDensity.compact,
                  iconSize: 19,
                  onPressed: disabled ? null : () => _removeItem(item),
                  icon: const Icon(Icons.delete_outline_rounded),
                )
              else
                const SizedBox(height: 4),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '处理方式',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final r in kAfterSalesResolutions)
                ChoiceChip(
                  key: ValueKey('after_sales_resolution_${item.uid}_$r'),
                  label: Text(resolutionLabel(r)),
                  selected: item.resolution == r,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onSelected: disabled
                      ? null
                      : (v) {
                          if (!v) return;
                          setState(() {
                            item.resolution = r;
                            _error = null;
                          });
                        },
                ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            key: ValueKey('after_sales_item_name_${item.uid}'),
            controller: item.name,
            enabled: !disabled,
            maxLength: 100,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: '商品名称',
              hintText: '例如：降噪耳机',
              counterText: '',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 96,
                child: TextField(
                  key: ValueKey('after_sales_item_quantity_${item.uid}'),
                  controller: item.quantity,
                  enabled: !disabled,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.next,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  decoration: const InputDecoration(labelText: '数量'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  key: ValueKey('after_sales_item_paid_${item.uid}'),
                  controller: item.paid,
                  enabled: !disabled,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  textInputAction: TextInputAction.next,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.allow(RegExp(r'[0-9.,，\s]')),
                  ],
                  decoration: const InputDecoration(
                    labelText: '实付金额（元，可选）',
                    prefixText: '¥ ',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (isReturn) ...<Widget>[
            TextField(
              key: ValueKey('after_sales_item_refundable_${item.uid}'),
              controller: item.refundable,
              enabled: !disabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              textInputAction: TextInputAction.next,
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.,，\s]')),
              ],
              decoration: const InputDecoration(
                labelText: '可退金额（元，必填）',
                prefixText: '¥ ',
                hintText: '0.00',
                helperText: '按分提交；最多退到这里填的金额，到账后请在详情里逐笔登记退款。',
                helperMaxLines: 2,
              ),
            ),
          ] else
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '${resolutionLabel(item.resolution)}不产生退款，无需填写可退金额；后续只登记换货/换新/保修进度。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.45,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 10),
          AfterSalesDateField(
            key: ValueKey('after_sales_create_item_deadline_${item.uid}'),
            fieldKey: ValueKey('after_sales_item_deadline_field_${item.uid}'),
            label: '${_deadlineLabel(item.resolution)}（可选）',
            value: item.deadline,
            enabled: !disabled,
            helperText: defaultDeadlineHint,
            onChanged: (d) => setState(() => item.deadline = d),
          ),
          const SizedBox(height: 10),
          AfterSalesDateField(
            key: ValueKey('after_sales_create_item_warranty_${item.uid}'),
            fieldKey: ValueKey('after_sales_item_warranty_field_${item.uid}'),
            label: '保修到期日（可留空）',
            placeholder: '未填写（保修期未知）',
            prefixIcon: Icons.verified_user_outlined,
            value: item.warrantyExpiry,
            enabled: !disabled,
            onChanged: (d) => setState(() => item.warrantyExpiry = d),
          ),
          const SizedBox(height: 10),
          TextField(
            key: ValueKey('after_sales_item_note_${item.uid}'),
            controller: item.note,
            enabled: !disabled,
            maxLines: 2,
            maxLength: 200,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              labelText: '条目备注（可选）',
              hintText: '例如：包装已拆、配件齐全、商家承诺 7 天到账',
              counterText: '',
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('新建售后单')),
      body: Column(
        children: <Widget>[
          Expanded(
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              children: <Widget>[
                const AfterSalesBanner(
                  message:
                      '售后只记录你的退货、换货、换新与保修；不改写原记账。金额按「分」精确记录，日期不填就是未知，不会自动补。',
                  tone: AfterSalesTone.info,
                  icon: Icons.info_outline_rounded,
                ),
                const AfterSalesSectionTitle(title: '来源交易'),
                _buildSourceSection(context),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('after_sales_create_title'),
                  controller: _title,
                  enabled: !_submitting,
                  maxLength: 80,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '售后单标题（可选）',
                    hintText: '不填则使用来源流水名称',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 10),
                AfterSalesDateField(
                  key: const ValueKey('after_sales_create_deadline'),
                  fieldKey: const ValueKey('after_sales_create_deadline_field'),
                  label: '整单默认期限（可选）',
                  value: _deadline,
                  enabled: !_submitting,
                  helperText: '条目没单独填期限时沿用；整单与条目都留空 → 保持未知。',
                  onChanged: (d) => setState(() => _deadline = d),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('after_sales_create_note'),
                  controller: _note,
                  enabled: !_submitting,
                  minLines: 1,
                  maxLines: 3,
                  maxLength: 300,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(
                    labelText: '整单备注（可选）',
                    hintText: '例如：订单号、商家沟通记录',
                    counterText: '',
                  ),
                ),
                AfterSalesSectionTitle(
                  title: '售后条目（${_items.length}）',
                  subtitle: '一单可含多个条目（如一件退货、一件保修）；分别推进、分别结清。',
                  trailing: TextButton.icon(
                    key: const ValueKey('after_sales_create_add_item'),
                    onPressed: _submitting ? null : _addItem,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 34),
                    ),
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: const Text('添加条目'),
                  ),
                ),
                for (var i = 0; i < _items.length; i++)
                  _buildItemCard(context, i),
                Padding(
                  padding: const EdgeInsets.only(top: 4, left: 2, right: 2),
                  child: Text(
                    '提交后可在详情里：登记真实退款到账（仅退货退款条目）、登记寄回/等待退款/换货收寄、编辑期限与保修期、关联资产。换货/换新/保修不会生成退款。',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: AfterSalesBanner(
                key: const ValueKey('after_sales_create_error'),
                message: _error!,
                tone: AfterSalesTone.danger,
                icon: Icons.error_outline_rounded,
              ),
            ),
        ],
      ),
      bottomNavigationBar: Material(
        color: cs.surface,
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: SizedBox(
            height: 48,
            child: FilledButton.icon(
              key: const ValueKey('after_sales_create_submit'),
              onPressed: _submitting ? null : _submit,
              icon: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add_task_rounded, size: 19),
              label: Text(_submitting ? '创建中…' : '创建售后单'),
            ),
          ),
        ),
      ),
    );
  }
}
