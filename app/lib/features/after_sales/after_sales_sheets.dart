// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理：底部弹层（登记退款到账 / 编辑期限与备注 /
// 更新进展与物流 / 关联资产）。
//
// 约定：
//   - 退款只记录「真实已到账」的钱：金额由用户填写，绝不自动生成；
//   - 金额全程整数分；version 取当前 CaseView.version，409 时载入 latest；
//   - 结果不确定（超时/5xx/网络断）时保留同一幂等键与同一请求体，
//     只有用户明确「放弃并修改」后才换新 key，避免重复入账。

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'after_sales_impact_sheet.dart';
import 'after_sales_models.dart';
import 'after_sales_repository.dart';
import 'after_sales_widgets.dart';

/// 统一的底部弹层外壳：拖动条 + 标题 + 可滚动内容 + 固定底部操作区。
/// 自动避让键盘；最大高度约 92% 可用空间，避免长表单顶出屏幕。
class AfterSalesSheetFrame extends StatelessWidget {
  const AfterSalesSheetFrame({
    super.key,
    required this.title,
    this.subtitle,
    required this.child,
    this.footer,
  });

  final String title;
  final String? subtitle;
  final Widget child;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final insets = MediaQuery.viewInsetsOf(context);
    final available = size.height - insets.bottom;
    final maxHeight = math.max(240.0, available * 0.92);
    return Padding(
      padding: EdgeInsets.only(bottom: insets.bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const SizedBox(height: 10),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.outlineVariant,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 8, 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                          if (subtitle != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                subtitle!,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                  height: 1.4,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('after_sales_sheet_close'),
                      tooltip: '关闭',
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  child: child,
                ),
              ),
              if (footer != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
                  child: footer,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _sheetSpinner() => const SizedBox(
  width: 16,
  height: 16,
  child: CircularProgressIndicator(strokeWidth: 2),
);

/* ========================================================================== */
/*                             登记退款到账（单条目）                           */
/* ========================================================================== */

class AfterSalesRefundSheet extends StatefulWidget {
  const AfterSalesRefundSheet({
    super.key,
    required this.state,
    required this.repo,
    required this.caseView,
    required this.item,
    this.onCaseChanged,
  });

  final AppState state;
  final AfterSalesRepository repo;
  final AfterSalesCase caseView;
  final AfterSalesItem item;
  final ValueChanged<AfterSalesCase>? onCaseChanged;

  @override
  State<AfterSalesRefundSheet> createState() => _AfterSalesRefundSheetState();
}

class _AfterSalesRefundSheetState extends State<AfterSalesRefundSheet> {
  late AfterSalesCase _case;
  late AfterSalesItem _item;
  final TextEditingController _amount = TextEditingController();
  final TextEditingController _note = TextEditingController();
  String? _txnId;
  bool _submitting = false;
  bool _errorPost = false;
  String? _error;

  /// 等待确认的同一笔请求：结果不确定时保留，重试复用完全相同的 body/key。
  Map<String, dynamic>? _pendingBody;
  String? _pendingKey;

  @override
  void initState() {
    super.initState();
    _case = widget.caseView;
    _item = widget.caseView.itemById(widget.item.id) ?? widget.item;
    _amount.text = yuanInputFromCents(
      _item.canRecordRefund ? _item.remainingCents : 0,
    );
  }

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  bool get _hasPending => _pendingBody != null && _pendingKey != null;

  void _adoptLatest(AfterSalesCase latest) {
    _case = latest;
    final fresh = latest.itemById(_item.id);
    if (fresh != null) _item = fresh;
    widget.onCaseChanged?.call(latest);
  }

  void _discardPending() {
    setState(() {
      _pendingBody = null;
      _pendingKey = null;
      _error = null;
      _errorPost = false;
    });
  }

  Future<void> _submit({bool retry = false}) async {
    if (_submitting) return;
    Map<String, dynamic>? body;
    String? key;
    if (retry && _hasPending) {
      // 重试：原样重发（同一幂等键 + 同一请求体），不重新读金额或版本。
      body = Map<String, dynamic>.from(_pendingBody!);
      key = _pendingKey;
    } else {
      if (!_item.canRecordRefund) {
        setState(() {
          _error = _item.isReturn
              ? '该条目已没有待退余额，无需再登记退款。'
              : '只有「退货退款」条目可以登记退款到账。';
          _errorPost = false;
        });
        return;
      }
      final parsed = parseAfterSalesMoney(_amount.text);
      if (!parsed.ok) {
        setState(() {
          _error = parsed.error ?? '请输入正确的退款金额';
          _errorPost = false;
        });
        return;
      }
      final cents = parsed.cents!;
      if (cents > _item.remainingCents) {
        setState(() {
          _error = '退款金额不能超过该条目的待退余额 ${formatCents(_item.remainingCents)}。';
          _errorPost = false;
        });
        return;
      }
      key = newIdempotencyKey();
      body = <String, dynamic>{
        'item_id': _item.id,
        'amount_cents': cents,
        'expected_version': _case.version,
        'idempotency_key': key,
        if (_txnId != null && _txnId!.isNotEmpty) 'txn_id': _txnId,
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      };
      _pendingBody = body;
      _pendingKey = key;
    }
    setState(() {
      _submitting = true;
      _error = null;
      _errorPost = false;
    });
    try {
      final res = await widget.repo.recordRefund(_case.id, body);
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _pendingBody = null;
        _pendingKey = null;
        _adoptLatest(res.caseView);
        _amount.text = yuanInputFromCents(
          _item.canRecordRefund ? _item.remainingCents : 0,
        );
      });
      Navigator.of(context).pop<AfterSalesRefundResult>(res);
    } catch (e) {
      if (!mounted) return;
      final api = e is ApiException ? e : null;
      final code = afterSalesErrorCode(e);
      final latest = latestAfterSalesCaseFromError(e);
      // 4xx（除 408/429）是服务端明确拒绝，没有入账：清掉待确认请求，下次换新 key。
      // 5xx / 429 / 超时 / 网络异常：结果不确定，保留 key 与请求体供「重试同一笔」。
      final definite =
          api != null &&
          api.statusCode >= 400 &&
          api.statusCode < 500 &&
          api.statusCode != 408 &&
          api.statusCode != 429;
      setState(() {
        _submitting = false;
        if (latest != null) _adoptLatest(latest);
        if (definite) {
          _pendingBody = null;
          _pendingKey = null;
          _error = afterSalesErrorText(e);
          _errorPost = false;
          if (code == 'over_refund') {
            _amount.text = yuanInputFromCents(
              _item.canRecordRefund ? _item.remainingCents : 0,
            );
          }
        } else {
          _error =
              '网络或服务响应异常，这笔退款可能已经记录。请点击「重试同一笔」，'
              '系统会复用同一幂等键和同一金额，不会重复入账。';
          _errorPost = true;
        }
      });
    }
  }

  Widget _stat(
    BuildContext context,
    String label,
    String value, {
    Color? valueColor,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: valueColor ?? cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    if (!_item.canRecordRefund) {
      return SizedBox(
        width: double.infinity,
        child: FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('知道了'),
        ),
      );
    }
    if (_hasPending) {
      return Row(
        children: <Widget>[
          Expanded(
            child: FilledButton.icon(
              key: const ValueKey('after_sales_refund_retry'),
              onPressed: _submitting ? null : () => _submit(retry: true),
              icon: _submitting
                  ? _sheetSpinner()
                  : const Icon(Icons.refresh_rounded, size: 18),
              label: Text(_submitting ? '重试中…' : '重试同一笔'),
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            key: const ValueKey('after_sales_refund_discard'),
            onPressed: _submitting ? null : _discardPending,
            child: const Text('放弃并修改'),
          ),
        ],
      );
    }
    return SizedBox(
      width: double.infinity,
      child: FilledButton.icon(
        key: const ValueKey('after_sales_refund_submit'),
        onPressed: _submitting ? null : () => _submit(),
        icon: _submitting
            ? _sheetSpinner()
            : const Icon(Icons.payments_outlined, size: 18),
        label: Text(_submitting ? '提交中…' : '记录到账退款'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final locked = _hasPending; // 待确认重试期间锁定输入，保证重试 body 一致
    final refundTxns = afterSalesRefundTxns(widget.state);
    final selectedTxn =
        (_txnId != null && refundTxns.any((t) => t['id']?.toString() == _txnId))
        ? _txnId!
        : '';
    return AfterSalesSheetFrame(
      title: '登记退款到账',
      subtitle: '只记录实际到账的退款；不会自动生成或修改记账流水。',
      footer: _buildFooter(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        _item.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    AfterSalesPill(
                      label: itemStatusLabel(_item.status),
                      tone: afterSalesItemStatusTone(_item.status),
                      dense: true,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    _stat(context, '可退', formatCents(_item.refundableCents)),
                    _stat(context, '已退', formatCents(_item.refundedCents)),
                    _stat(
                      context,
                      '待退',
                      formatCents(_item.remainingCents),
                      valueColor: afterSalesToneColor(
                        context,
                        _item.remainingCents > 0
                            ? AfterSalesTone.warning
                            : AfterSalesTone.success,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          if (!_item.canRecordRefund)
            const AfterSalesBanner(
              message: '该条目已结清或没有待退余额，无需再登记退款。换货、换新、保修不会产生退款。',
              tone: AfterSalesTone.info,
            )
          else ...<Widget>[
            if (_error != null) ...<Widget>[
              AfterSalesBanner(
                key: const ValueKey('after_sales_refund_error'),
                message: _error!,
                tone: _errorPost
                    ? AfterSalesTone.warning
                    : AfterSalesTone.danger,
                icon: _errorPost
                    ? Icons.sync_problem_rounded
                    : Icons.error_outline_rounded,
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '本次到账金额',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('after_sales_refund_fill_all'),
                  onPressed: locked
                      ? null
                      : () => setState(
                          () => _amount.text = yuanInputFromCents(
                            _item.remainingCents,
                          ),
                        ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text('填入全部待退 ${formatCents(_item.remainingCents)}'),
                ),
              ],
            ),
            TextField(
              key: const ValueKey('after_sales_refund_amount'),
              controller: _amount,
              enabled: !locked && !_submitting,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              textInputAction: TextInputAction.next,
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.,，\s]')),
              ],
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              decoration: const InputDecoration(
                prefixText: '¥ ',
                hintText: '0.00',
                helperText: '单位：元，最多两位小数；服务端按「分」入账。',
                helperMaxLines: 2,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('after_sales_refund_note'),
              controller: _note,
              enabled: !locked && !_submitting,
              maxLines: 2,
              maxLength: 200,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(
                labelText: '退款备注（可选）',
                hintText: '例如：商家原路退回银行卡',
                counterText: '',
              ),
            ),
            const SizedBox(height: 10),
            InputDecorator(
              decoration: InputDecoration(
                labelText: '关联到账流水（可选）',
                prefixIcon: const Padding(
                  padding: EdgeInsets.only(left: 12, right: 8, top: 10),
                  child: Icon(Icons.receipt_long_outlined, size: 20),
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 0,
                  minHeight: 0,
                ),
                helperText: refundTxns.isEmpty
                    ? '记账里还没有本人的「收入 · 退款」流水，可留空；也可以之后补记账再回来关联。'
                    : '只列出你记账里的「收入 · 退款」；留空只登记售后记录，不碰原账本。',
                helperMaxLines: 3,
                contentPadding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  key: const ValueKey('after_sales_refund_txn'),
                  value: selectedTxn,
                  isExpanded: true,
                  isDense: true,
                  menuMaxHeight: 320,
                  onChanged: (locked || _submitting)
                      ? null
                      : (v) => setState(
                          () => _txnId = (v == null || v.isEmpty) ? null : v,
                        ),
                  items: <DropdownMenuItem<String>>[
                    const DropdownMenuItem<String>(
                      value: '',
                      child: Text(
                        '不关联到账流水（仅登记售后）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    for (final t in refundTxns)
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
            const SizedBox(height: 14),
            Text(
              '提交时会校验版本：退款按分累计，累计达到可退金额才标记该条目结清；同一售后单里的其他条目不受影响。',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            if (_hasPending) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                '待确认：¥${yuanInputFromCents((_pendingBody!['amount_cents'] as int?) ?? 0)}'
                '${_pendingKey == null ? '' : ' · 幂等键 ${shortAfterSalesId(_pendingKey)}'}',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/* ========================================================================== */
/*                          编辑期限 / 保修期 / 备注                            */
/* ========================================================================== */

class AfterSalesEditSheet extends StatefulWidget {
  const AfterSalesEditSheet({
    super.key,
    required this.repo,
    required this.caseView,
    this.onCaseChanged,
  });

  final AfterSalesRepository repo;
  final AfterSalesCase caseView;
  final ValueChanged<AfterSalesCase>? onCaseChanged;

  @override
  State<AfterSalesEditSheet> createState() => _AfterSalesEditSheetState();
}

class _AfterSalesEditSheetState extends State<AfterSalesEditSheet> {
  late AfterSalesCase _case;
  late final TextEditingController _title;
  late final TextEditingController _note;
  final Map<String, DateTime?> _deadlines = <String, DateTime?>{};
  final Map<String, DateTime?> _warranties = <String, DateTime?>{};
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _case = widget.caseView;
    _title = TextEditingController(text: _case.title);
    _note = TextEditingController(text: _case.note ?? '');
    _resetDates();
  }

  void _resetDates() {
    for (final it in _case.items) {
      _deadlines.putIfAbsent(it.id, () => parseYmd(it.deadline));
      _warranties.putIfAbsent(it.id, () => parseYmd(it.warrantyExpiry));
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  String _deadlineLabel(AfterSalesItem it) {
    switch (it.resolution) {
      case 'return':
        return '退货/退款期限（可留空）';
      case 'exchange':
        return '换货期限（可留空）';
      case 'asset':
        return '换新期限（可留空）';
      case 'warranty':
        return '保修处理期限（可留空）';
    }
    return '处理期限（可留空）';
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final title = _title.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '标题不能为空。');
      return;
    }
    final body = <String, dynamic>{'expected_version': _case.version};
    if (title != _case.title) body['title'] = title;
    final note = _note.text.trim();
    final oldNote = _case.note ?? '';
    if (note != oldNote) body['note'] = note.isEmpty ? null : note;
    final patches = <Map<String, dynamic>>[];
    for (final it in _case.items) {
      final newDeadline = ymdOrNull(_deadlines[it.id]);
      final newWarranty = ymdOrNull(_warranties[it.id]);
      final patch = <String, dynamic>{'id': it.id};
      var changed = false;
      if (newDeadline != it.deadline) {
        patch['deadline'] = newDeadline;
        changed = true;
      }
      if (newWarranty != it.warrantyExpiry) {
        patch['warranty_expiry'] = newWarranty;
        changed = true;
      }
      if (changed) patches.add(patch);
    }
    if (patches.isNotEmpty) body['items'] = patches;
    if (body.length == 1) {
      setState(() => _error = '还没有任何修改。清空日期会明确保存为「未知」。');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final updated = await widget.repo.update(_case.id, body);
      if (!mounted) return;
      widget.onCaseChanged?.call(updated);
      Navigator.of(context).pop<AfterSalesCase>(updated);
    } catch (e) {
      if (!mounted) return;
      final code = afterSalesErrorCode(e);
      final latest = latestAfterSalesCaseFromError(e);
      setState(() {
        _submitting = false;
        if (latest != null) {
          // 409：版本/状态以服务端最新为准；保留用户刚改的表单内容，核对后可再次保存。
          _case = latest;
          _resetDates();
          widget.onCaseChanged?.call(latest);
          _error = code == 'version_conflict'
              ? '售后单刚被其他操作更新，已载入最新版本；你的修改仍保留在表单中，请核对后再次保存。'
              : afterSalesErrorText(e);
        } else {
          _error = afterSalesErrorText(e);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AfterSalesSheetFrame(
      title: '编辑期限与备注',
      subtitle: '日期留空表示未知；只有你明确选择才会写入，清空即保存为未知。',
      footer: SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('after_sales_edit_save'),
          onPressed: _submitting ? null : _submit,
          icon: _submitting
              ? _sheetSpinner()
              : const Icon(Icons.save_outlined, size: 18),
          label: Text(_submitting ? '保存中…' : '保存修改'),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (_error != null) ...<Widget>[
            AfterSalesBanner(
              key: const ValueKey('after_sales_edit_error'),
              message: _error!,
              tone: AfterSalesTone.danger,
              icon: Icons.error_outline_rounded,
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            key: const ValueKey('after_sales_edit_title'),
            controller: _title,
            enabled: !_submitting,
            maxLength: 80,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: '售后单标题',
              counterText: '',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('after_sales_edit_note'),
            controller: _note,
            enabled: !_submitting,
            minLines: 2,
            maxLines: 4,
            maxLength: 500,
            decoration: const InputDecoration(
              labelText: '整单备注（可选）',
              hintText: '清空并保存会删除整单备注；条目备注请在「更新进展」里追加。',
            ),
          ),
          const SizedBox(height: 6),
          for (final it in _case.items) ...<Widget>[
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          it.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      AfterSalesPill(
                        label: resolutionLabel(it.resolution),
                        tone: AfterSalesTone.neutral,
                        dense: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  AfterSalesDateField(
                    key: ValueKey('after_sales_edit_deadline_${it.id}'),
                    fieldKey: ValueKey(
                      'after_sales_edit_deadline_field_${it.id}',
                    ),
                    label: _deadlineLabel(it),
                    value: _deadlines[it.id],
                    enabled: !_submitting,
                    onChanged: (d) => setState(() => _deadlines[it.id] = d),
                  ),
                  const SizedBox(height: 12),
                  AfterSalesDateField(
                    key: ValueKey('after_sales_edit_warranty_${it.id}'),
                    fieldKey: ValueKey(
                      'after_sales_edit_warranty_field_${it.id}',
                    ),
                    label: '保修到期日（可留空）',
                    placeholder: '未填写（保修期未知）',
                    prefixIcon: Icons.verified_user_outlined,
                    helperText:
                        (it.warrantyExpiry == null &&
                            it.warrantyExpiryEffective != null)
                        ? '当前沿用已关联资产的保修期（${it.warrantyExpiryEffective}）；留空不覆盖。'
                        : null,
                    value: _warranties[it.id],
                    enabled: !_submitting,
                    onChanged: (d) => setState(() => _warranties[it.id] = d),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/* ========================================================================== */
/*                          更新进展 / 备注（可带物流）                         */
/* ========================================================================== */

class AfterSalesEventSheet extends StatefulWidget {
  const AfterSalesEventSheet({
    super.key,
    required this.repo,
    required this.caseView,
    this.item,
    this.onCaseChanged,
  });

  final AfterSalesRepository repo;
  final AfterSalesCase caseView;

  /// 为 null 表示只给整单添加备注。
  final AfterSalesItem? item;
  final ValueChanged<AfterSalesCase>? onCaseChanged;

  @override
  State<AfterSalesEventSheet> createState() => _AfterSalesEventSheetState();
}

class _AfterSalesEventSheetState extends State<AfterSalesEventSheet> {
  late AfterSalesCase _case;
  AfterSalesItem? _item;
  late String _type;
  final TextEditingController _note = TextEditingController();
  final TextEditingController _carrier = TextEditingController();
  final TextEditingController _tracking = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _case = widget.caseView;
    final raw = widget.item;
    _item = raw == null ? null : (_case.itemById(raw.id) ?? raw);
    _type = _types().first;
  }

  @override
  void dispose() {
    _note.dispose();
    _carrier.dispose();
    _tracking.dispose();
    super.dispose();
  }

  /// 与服务端状态机一致：只列出当前状态合法的下一步；换货/换新/保修绝不出现退款动作。
  List<String> _types() {
    final it = _item;
    if (it == null) return const <String>['note'];
    if (it.isReturn) {
      switch (it.status) {
        case 'opened':
          return const <String>['return_shipped', 'note'];
        case 'return_shipped':
          return const <String>['awaiting_refund', 'note'];
      }
      return const <String>['note'];
    }
    if (it.isExchange) {
      switch (it.status) {
        case 'opened':
          return const <String>['replacement_shipped', 'note'];
        case 'replacement_shipped':
          return const <String>['replacement_received', 'note'];
      }
      return const <String>['note'];
    }
    return const <String>['note'];
  }

  bool get _supportsShipment =>
      _type == 'return_shipped' || _type == 'replacement_shipped';

  String _choiceLabel(String t) {
    if (t == 'note') return '仅添加备注';
    return eventTypeLabel(t);
  }

  String _typeHint() {
    switch (_type) {
      case 'return_shipped':
        return '登记已把商品寄回商家；物流信息可选，不填就不会显示任何物流占位。';
      case 'awaiting_refund':
        return '商家已收货、正在等退款到账；到账金额请用「记录退款到账」逐笔登记，不自动生成。';
      case 'replacement_shipped':
        return '商家已寄出换货商品；换货只更新进度，不会、也不能生成退款。';
      case 'replacement_received':
        return '确认已收到换货商品后，该条目完成（换货没有退款记录）。';
      default:
        return _item == null
            ? '给整张售后单追加一条备注，只写入时间线。'
            : '追加一条备注到该条目，并写入时间线；不会改变状态或金额。';
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final types = _types();
    final type = types.contains(_type) ? _type : types.first;
    final note = _note.text.trim();
    if (type == 'note' && note.isEmpty) {
      setState(() => _error = '请填写备注内容。');
      return;
    }
    final carrier = _carrier.text.trim();
    final tracking = _tracking.text.trim();
    if (type == 'return_shipped' && _item != null && _item!.isReturn) {
      // 确认寄回前先看影响：三栏清单 + 默认不勾选的库存处理选项；用户点确认才写入。
      await _openImpactForShipment(note, carrier, tracking);
      return;
    }
    final body = <String, dynamic>{
      'type': type,
      'expected_version': _case.version,
      if (_item != null) 'item_id': _item!.id,
      if (note.isNotEmpty) 'note': note,
    };
    final supportsShipment =
        type == 'return_shipped' || type == 'replacement_shipped';
    if (supportsShipment && (carrier.isNotEmpty || tracking.isNotEmpty)) {
      body['shipment'] = <String, dynamic>{
        if (carrier.isNotEmpty) 'carrier': carrier,
        if (tracking.isNotEmpty) 'tracking_no': tracking,
      };
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final updated = await widget.repo.addEvent(_case.id, body);
      if (!mounted) return;
      widget.onCaseChanged?.call(updated);
      Navigator.of(context).pop<AfterSalesCase>(updated);
    } catch (e) {
      if (!mounted) return;
      final code = afterSalesErrorCode(e);
      final latest = latestAfterSalesCaseFromError(e);
      setState(() {
        _submitting = false;
        if (latest != null) {
          _case = latest;
          final fresh = _item == null ? null : latest.itemById(_item!.id);
          if (fresh != null) _item = fresh;
          final nowTypes = _types();
          if (!nowTypes.contains(_type)) _type = nowTypes.first;
          widget.onCaseChanged?.call(latest);
          _error = code == 'version_conflict'
              ? '售后单刚被其他操作更新，已载入最新版本；请核对最新进度后再提交。'
              : afterSalesErrorText(e);
        } else {
          _error = afterSalesErrorText(e);
        }
      });
    }
  }

  /// 退货条目确认寄回：把备注/物流预填进「改一处先看影响」弹层；
  /// 在影响弹层里取消就退回本弹层（零写入），确认成功则连同最新售后单一起关闭。
  Future<void> _openImpactForShipment(String note, String carrier, String tracking) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final changed = await showModalBottomSheet<AfterSalesCase>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
        ),
        builder: (_) => AfterSalesImpactSheet(
          repo: widget.repo,
          caseView: _case,
          item: _item!,
          mode: 'return',
          note: note,
          carrier: carrier,
          tracking: tracking,
          onCaseChanged: widget.onCaseChanged,
        ),
      );
      if (!mounted) return;
      setState(() => _submitting = false);
      if (changed != null) {
        widget.onCaseChanged?.call(changed);
        Navigator.of(context).pop<AfterSalesCase>(changed);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = afterSalesErrorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final types = _types();
    final showChips = !(types.length == 1 && types.first == 'note');
    final title = _item == null
        ? '添加整单备注'
        : (_type == 'note' ? '添加备注' : '更新进展');
    return AfterSalesSheetFrame(
      title: title,
      subtitle: _item == null ? '条目：整单' : '条目：${_item!.name}',
      footer: SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('after_sales_event_submit'),
          onPressed: _submitting ? null : _submit,
          icon: _submitting
              ? _sheetSpinner()
              : const Icon(Icons.check_rounded, size: 18),
          label: Text(
            _submitting ? '提交中…' : (_type == 'note' ? '添加备注' : '记录进展'),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (_error != null) ...<Widget>[
            AfterSalesBanner(
              key: const ValueKey('after_sales_event_error'),
              message: _error!,
              tone: AfterSalesTone.danger,
              icon: Icons.error_outline_rounded,
            ),
            const SizedBox(height: 12),
          ],
          if (_item != null) ...<Widget>[
            Row(
              children: <Widget>[
                AfterSalesPill(
                  label: itemStatusLabel(_item!.status),
                  tone: afterSalesItemStatusTone(_item!.status),
                  dense: true,
                ),
                const SizedBox(width: 6),
                AfterSalesPill(
                  label: resolutionLabel(_item!.resolution),
                  tone: AfterSalesTone.neutral,
                  dense: true,
                ),
                if (_item!.isReturn) ...<Widget>[
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '待退 ${formatCents(_item!.remainingCents)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
          ],
          if (showChips) ...<Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final t in types)
                  ChoiceChip(
                    key: ValueKey('after_sales_event_type_$t'),
                    label: Text(_choiceLabel(t)),
                    selected: _type == t,
                    onSelected: _submitting
                        ? null
                        : (v) => setState(() {
                            if (v) {
                              _type = t;
                              _error = null;
                            }
                          }),
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          AfterSalesBanner(
            message: _typeHint(),
            tone: _type == 'note'
                ? AfterSalesTone.neutral
                : AfterSalesTone.info,
            icon: _type == 'note'
                ? Icons.sticky_note_2_outlined
                : Icons.timeline_rounded,
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('after_sales_event_note'),
            controller: _note,
            enabled: !_submitting,
            minLines: 2,
            maxLines: 4,
            maxLength: 300,
            decoration: InputDecoration(
              labelText: _type == 'note' ? '备注内容（必填）' : '备注（可选）',
              hintText: _type == 'note' ? '例如：已电话联系商家，承诺 3 个工作日到账' : '补充说明这次进展',
              counterText: '',
            ),
          ),
          if (_supportsShipment) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              _type == 'return_shipped'
                  ? '寄回物流（可选，仅在你填写后显示）'
                  : '换货物流（可选，仅在你填写后显示）',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('after_sales_event_carrier'),
              controller: _carrier,
              enabled: !_submitting,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '物流公司',
                hintText: '例如：顺丰 / 京东物流',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('after_sales_event_tracking'),
              controller: _tracking,
              enabled: !_submitting,
              textInputAction: TextInputAction.done,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: '运单号',
                hintText: '没有单号可留空',
                helperText: '不填物流两项，就不会生成任何占位单号。',
              ),
            ),
          ],
          if (_type != 'note' && _type != 'awaiting_refund') ...<Widget>[
            const SizedBox(height: 10),
            Text(
              _type == 'replacement_received'
                  ? '提交后此条目完成，售后单其他条目（如退货退款）保持各自进度。'
                  : '提交后只推进该条目的状态与时间线，不影响售后单里的其他条目。',
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/* ========================================================================== */
/*                             关联资产（可选）                                 */
/* ========================================================================== */

class AfterSalesAssetLinkSheet extends StatefulWidget {
  const AfterSalesAssetLinkSheet({
    super.key,
    required this.state,
    required this.repo,
    required this.caseView,
    required this.item,
    this.onCaseChanged,
  });

  final AppState state;
  final AfterSalesRepository repo;
  final AfterSalesCase caseView;
  final AfterSalesItem item;
  final ValueChanged<AfterSalesCase>? onCaseChanged;

  @override
  State<AfterSalesAssetLinkSheet> createState() =>
      _AfterSalesAssetLinkSheetState();
}

class _AfterSalesAssetLinkSheetState extends State<AfterSalesAssetLinkSheet> {
  late AfterSalesCase _case;
  late AfterSalesItem _item;
  List<Map<String, dynamic>> _assets = const <Map<String, dynamic>>[];
  String _selected = '';
  bool _manual = false;
  final TextEditingController _manualId = TextEditingController();
  final TextEditingController _docId = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _case = widget.caseView;
    _item = widget.caseView.itemById(widget.item.id) ?? widget.item;
    final seen = <String>{};
    final list = <Map<String, dynamic>>[];
    for (final a in widget.state.assets) {
      final id = (a['id'] ?? '').toString();
      if (id.isEmpty || !seen.add(id)) continue;
      list.add(a);
    }
    _assets = list;
    if (_assets.isEmpty) _manual = true;
  }

  @override
  void dispose() {
    _manualId.dispose();
    _docId.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final assetId = _manual ? _manualId.text.trim() : _selected.trim();
    if (assetId.isEmpty) {
      setState(() => _error = _manual ? '请输入要关联的资产 ID。' : '请选择要关联的资产。');
      return;
    }
    final docId = _docId.text.trim();
    final body = <String, dynamic>{
      'item_id': _item.id,
      'asset_id': assetId,
      'expected_version': _case.version,
      if (docId.isNotEmpty) 'asset_document_id': docId,
    };
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final updated = await widget.repo.linkAsset(_case.id, body);
      if (!mounted) return;
      widget.onCaseChanged?.call(updated);
      Navigator.of(context).pop<AfterSalesCase>(updated);
    } catch (e) {
      if (!mounted) return;
      final latest = latestAfterSalesCaseFromError(e);
      setState(() {
        _submitting = false;
        if (latest != null) {
          _case = latest;
          final fresh = latest.itemById(_item.id);
          if (fresh != null) _item = fresh;
          widget.onCaseChanged?.call(latest);
        }
        _error = afterSalesErrorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final selectedValid = _assets.any((a) => a['id'].toString() == _selected)
        ? _selected
        : '';
    return AfterSalesSheetFrame(
      title: '关联资产',
      subtitle: '把「${_item.name}」关联到资产台账里的资产，方便后续保修与折旧查询。可选。',
      footer: SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('after_sales_asset_submit'),
          onPressed: _submitting ? null : _submit,
          icon: _submitting
              ? _sheetSpinner()
              : const Icon(Icons.link_rounded, size: 18),
          label: Text(_submitting ? '关联中…' : '保存关联'),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (_error != null) ...<Widget>[
            AfterSalesBanner(
              key: const ValueKey('after_sales_asset_error'),
              message: _error!,
              tone: AfterSalesTone.danger,
              icon: Icons.error_outline_rounded,
            ),
            const SizedBox(height: 12),
          ],
          if (_item.assetId != null) ...<Widget>[
            AfterSalesBanner(
              message: '该条目当前已关联资产 ${_item.assetId}；再次保存会用新选择的资产替换。',
              tone: AfterSalesTone.info,
            ),
            const SizedBox(height: 12),
          ],
          if (!_manual) ...<Widget>[
            InputDecorator(
              decoration: const InputDecoration(
                labelText: '选择资产',
                prefixIcon: Padding(
                  padding: EdgeInsets.only(left: 12, right: 8, top: 10),
                  child: Icon(Icons.inventory_2_outlined, size: 20),
                ),
                prefixIconConstraints: BoxConstraints(
                  minWidth: 0,
                  minHeight: 0,
                ),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  key: const ValueKey('after_sales_asset_select'),
                  value: selectedValid,
                  isExpanded: true,
                  isDense: true,
                  menuMaxHeight: 320,
                  onChanged: _submitting
                      ? null
                      : (v) => setState(() => _selected = v ?? ''),
                  items: <DropdownMenuItem<String>>[
                    const DropdownMenuItem<String>(
                      value: '',
                      child: Text(
                        '请选择资产',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    for (final a in _assets)
                      DropdownMenuItem<String>(
                        value: a['id'].toString(),
                        child: Text(
                          '${(a['name'] ?? '未命名资产').toString()}'
                          '${(a['warranty_expiry'] ?? '').toString().trim().isEmpty ? '' : ' · 保修至 ${a['warranty_expiry']}'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('after_sales_asset_manual_toggle'),
                onPressed: _submitting
                    ? null
                    : () => setState(() => _manual = true),
                child: const Text('手动输入资产 ID'),
              ),
            ),
          ] else ...<Widget>[
            TextField(
              key: const ValueKey('after_sales_asset_manual_id'),
              controller: _manualId,
              enabled: !_submitting,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '资产 ID',
                hintText: '粘贴资产台账里的资产 id',
              ),
            ),
            if (_assets.isNotEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('after_sales_asset_manual_toggle'),
                  onPressed: _submitting
                      ? null
                      : () => setState(() => _manual = false),
                  child: const Text('从资产列表选择'),
                ),
              )
            else ...<Widget>[
              const SizedBox(height: 6),
              Text(
                '当前 AppState 里还没有加载到资产，可直接粘贴资产 ID 关联。',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ],
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('after_sales_asset_doc'),
            controller: _docId,
            enabled: !_submitting,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              labelText: '资产凭证 ID（可选）',
              hintText: '发票、保修卡等附件在资产模块里的 id，可留空',
              helperText: '留空只保存资产关联，不创建或上传任何凭证。',
              helperMaxLines: 2,
            ),
          ),
        ],
      ),
    );
  }
}
