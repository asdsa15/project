// ignore_for_file: deprecated_member_use
// LifeOS 2.7.x · 售后管理「改一处先看影响」弹层。
//
// 用在三处：
//   1) 退货条目「确认寄回」前：三栏（本次将改 / 保留不动 / 需核对）+ 两个默认不勾选的库存选项；
//   2) 寄回已成功但库存处理冲突后：只重试未完成的库存处理，不再登记寄回、不推动退款；
//   3) 「更正库存影响」：只抵消本次寄回新增的差额，原消费/其他商品/后来的修改保持不动。
//
// 约定：
//   - 所有影响清单、选项可用性、快照、版本号都以服务端预览为准；客户端不自行推算库存或待购变更。
//   - 「取消 / 关闭」只关弹层，不发任何写请求；未勾选任何选项时仍可只确认寄回。
//   - 每次提交使用新的幂等键：服务端按动作逐项去重，已完成项跳过、未完成项继续，不重复生效。

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'after_sales_impact_models.dart';
import 'after_sales_models.dart';
import 'after_sales_repository.dart';
import 'after_sales_sheets.dart';
import 'after_sales_widgets.dart';

class AfterSalesImpactSheet extends StatefulWidget {
  const AfterSalesImpactSheet({
    super.key,
    required this.repo,
    required this.caseView,
    required this.item,
    this.mode = 'return',
    this.note,
    this.carrier,
    this.tracking,
    this.onCaseChanged,
  });

  final AfterSalesRepository repo;
  final AfterSalesCase caseView;
  final AfterSalesItem item;

  /// return：确认寄回 / 寄回成功后的库存补处理；correct：更正本次新增的库存差额。
  final String mode;

  /// 确认寄回时预填的可选备注与物流（仅 confirm 阶段展示并提交）。
  final String? note;
  final String? carrier;
  final String? tracking;

  final ValueChanged<AfterSalesCase>? onCaseChanged;

  @override
  State<AfterSalesImpactSheet> createState() => _AfterSalesImpactSheetState();
}

class _AfterSalesImpactSheetState extends State<AfterSalesImpactSheet> {
  static final math.Random _rng = math.Random();

  late AfterSalesCase _case;
  late AfterSalesItem _item;
  AfterSalesImpactPreview? _preview;
  bool _loading = true;
  String? _loadError;
  bool _submitting = false;
  String? _error;
  List<AfterSalesImpactOutcome> _outcomes = const <AfterSalesImpactOutcome>[];
  bool _done = false;
  final Set<String> _selected = <String>{};
  String? _selectionInitFor;

  late final TextEditingController _note;
  late final TextEditingController _carrier;
  late final TextEditingController _tracking;

  @override
  void initState() {
    super.initState();
    _case = widget.caseView;
    _item = widget.item;
    _note = TextEditingController(text: widget.note ?? '');
    _carrier = TextEditingController(text: widget.carrier ?? '');
    _tracking = TextEditingController(text: widget.tracking ?? '');
    _loadPreview();
  }

  @override
  void dispose() {
    _note.dispose();
    _carrier.dispose();
    _tracking.dispose();
    super.dispose();
  }

  /// 每次提交都用新键：同一键只绑定一组选择，重试/换选择都不复用旧键。
  String _newImpactKey() {
    final micros = DateTime.now().microsecondsSinceEpoch;
    final rnd = _rng.nextInt(1 << 32).toRadixString(36);
    return 'impact-$micros-$rnd';
  }

  /// 采用一份新预览：首次按服务端 default_checked（当前恒为 false）初始化，
  /// 之后只把已不可用的选项从选中集合里去掉，其余保留用户的选择。
  void _applyPreview(AfterSalesImpactPreview p) {
    _preview = p;
    _loadError = null;
    final sig = '${p.mode}:${p.itemId}';
    final available = p.options.where((o) => o.available).map((o) => o.key).toSet();
    if (_selectionInitFor != sig) {
      _selectionInitFor = sig;
      _selected
        ..clear()
        ..addAll(p.options.where((o) => o.available && o.defaultChecked).map((o) => o.key));
    } else {
      _selected.removeWhere((k) => !available.contains(k));
    }
  }

  Future<void> _loadPreview() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final p = await widget.repo.impactPreview(_case.id, itemId: _item.id, mode: widget.mode);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _applyPreview(p);
      });
    } catch (e) {
      if (!mounted) return;
      final latest = latestAfterSalesCaseFromError(e);
      setState(() {
        _loading = false;
        if (latest != null) {
          _case = latest;
          _item = latest.itemById(_item.id) ?? _item;
          widget.onCaseChanged?.call(latest);
        }
        _loadError = afterSalesImpactErrorText(e);
      });
    }
  }

  void _toggle(String key) {
    if (_submitting || _done) return;
    setState(() {
      if (_selected.contains(key)) {
        _selected.remove(key);
      } else {
        _selected.add(key);
      }
    });
  }

  Future<void> _submit() async {
    final p = _preview;
    if (p == null || _submitting || _done) return;
    final chosen = p.options
        .where((o) => o.available && _selected.contains(o.key))
        .toList(growable: false);
    final bool isCorrect = p.mode == 'correct';
    if (isCorrect && chosen.isEmpty) {
      setState(() => _error = '请至少选择一项要更正的内容；不更正就请直接取消。');
      return;
    }
    if (!isCorrect && p.phase == 'retry' && chosen.isEmpty) {
      setState(() => _error = '请选择还要继续的库存处理；不处理就请直接取消。');
      return;
    }
    final options = <String, bool>{for (final o in chosen) o.key: true};
    final expect = <String, dynamic>{};
    final inv = chosen.where((o) => o.isInventory).toList(growable: false);
    final shop = chosen.where((o) => o.isShopping).toList(growable: false);
    if (inv.isNotEmpty) expect['inventory'] = inv.first.snapshot;
    // 重新待购可能是「加入清单」模式，此时快照为 null；必须显式回传 null，否则服务端按冲突处理。
    if (shop.isNotEmpty) expect['shopping'] = shop.first.snapshot;
    final body = <String, dynamic>{
      'mode': p.mode,
      'item_id': _item.id,
      'expected_version': p.caseVersion,
      'idempotency_key': _newImpactKey(),
      'options': options,
    };
    if (chosen.isNotEmpty) body['expected'] = expect;
    // 只有「尚未寄回」的确认阶段才带备注/物流；重试与更正一律不带，避免重做寄回。
    if (!isCorrect && p.isConfirm) {
      final note = _note.text.trim();
      final carrier = _carrier.text.trim();
      final tracking = _tracking.text.trim();
      if (note.isNotEmpty) body['note'] = note;
      if (carrier.isNotEmpty || tracking.isNotEmpty) {
        body['shipment'] = <String, dynamic>{
          if (carrier.isNotEmpty) 'carrier': carrier,
          if (tracking.isNotEmpty) 'tracking_no': tracking,
        };
      }
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final res = await widget.repo.submitImpact(_case.id, body);
      if (!mounted) return;
      widget.onCaseChanged?.call(res.caseView);
      setState(() {
        _submitting = false;
        _case = res.caseView;
        _item = res.caseView.itemById(_item.id) ?? _item;
        _outcomes = res.results;
        _done = true;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final latest = latestAfterSalesCaseFromError(e);
      final preview = impactPreviewFromError(e);
      final outcomes = impactOutcomesFromError(e);
      setState(() {
        _submitting = false;
        if (latest != null) {
          _case = latest;
          _item = latest.itemById(_item.id) ?? _item;
          widget.onCaseChanged?.call(latest);
        }
        _outcomes = outcomes;
        _error = afterSalesImpactErrorText(e);
        if (preview != null) _applyPreview(preview);
      });
      // 没有随错返回预览（如版本冲突 / 已更正）时，重新拉一份最新影响清单。
      if (preview == null) await _loadPreview();
    }
  }

  String get _title {
    final p = _preview;
    if (p == null) return '改一处先看影响';
    if (p.mode == 'correct') return '更正库存影响';
    if (p.phase == 'retry') return '继续处理库存影响';
    if (p.phase == 'confirm') return '确认寄回前，先看影响';
    return '改一处先看影响';
  }

  String _doneMessage(AfterSalesImpactPreview? p) {
    if (p == null) return '已按你的选择逐项记回执。';
    if (p.mode == 'correct') {
      return '已按当时新增的差额更正，并逐项记回执；原消费、其他商品与后来的修改保持不变。';
    }
    if (p.phase == 'retry') {
      return '未完成的库存处理已按你的选择重试，并逐项记回执；寄回不会重做，退款也没有被推动。';
    }
    return '已直接确认寄回，没有改动库存与待购。';
  }

  List<Widget> _buildSection(
    String id,
    String title,
    List<AfterSalesImpactRow> rows, {
    IconData? icon,
    AfterSalesTone? tone,
  }) {
    if (rows.isEmpty) return const <Widget>[];
    final cs = Theme.of(context).colorScheme;
    final fg = tone == null ? cs.onSurfaceVariant : afterSalesToneColor(context, tone);
    return <Widget>[
      AfterSalesSectionTitle(
        key: ValueKey('impact_section_$id'),
        title: title,
        subtitle: '${rows.length} 项',
      ),
      for (final r in rows)
        Container(
          key: ValueKey('impact_row_${id}_${r.key}'),
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (icon != null) ...<Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(icon, size: 16, color: fg),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      r.title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        height: 1.4,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
              if (r.detail.trim().isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3, left: 22),
                  child: Text(
                    r.detail,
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
    ];
  }

  Widget _outcomeRow(AfterSalesImpactOutcome o) {
    final cs = Theme.of(context).colorScheme;
    final AfterSalesTone tone;
    if (o.status == 'conflict') {
      tone = AfterSalesTone.warning;
    } else if (o.status == 'skipped') {
      tone = AfterSalesTone.neutral;
    } else {
      tone = AfterSalesTone.success;
    }
    return Padding(
      key: ValueKey('impact_result_${o.action}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  impactActionLabel(o.action),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                if (o.detail != null && o.detail!.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      o.detail!,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.45,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          AfterSalesPill(label: impactOutcomeStatusLabel(o.status), tone: tone, dense: true),
        ],
      ),
    );
  }

  Widget _optionTile(AfterSalesImpactOption o) {
    final cs = Theme.of(context).colorScheme;
    final checked = _selected.contains(o.key);
    final busy = _submitting || _done;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: checked
            ? cs.primaryContainer.withValues(alpha: 0.55)
            : cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          key: ValueKey('impact_option_${o.key}'),
          borderRadius: BorderRadius.circular(14),
          onTap: busy ? null : () => _toggle(o.key),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 12, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Checkbox(
                  key: ValueKey('impact_checkbox_${o.key}'),
                  value: checked,
                  onChanged: busy ? null : (_) => _toggle(o.key),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          o.label,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                        ),
                        if (o.description.trim().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              o.description,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.45,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (o.effect != null && o.effect!.detail.trim().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              o.effect!.detail,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.45,
                                color: cs.primary,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    final p = _preview;
    if (_done) {
      return SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('impact_primary'),
          onPressed: () => Navigator.of(context).pop<AfterSalesCase>(_case),
          icon: const Icon(Icons.check_rounded, size: 18),
          label: const Text('完成'),
        ),
      );
    }
    if (p == null) {
      return Row(
        children: <Widget>[
          Expanded(
            child: OutlinedButton(
              key: const ValueKey('impact_cancel'),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: FilledButton(
              key: const ValueKey('impact_primary'),
              onPressed: _loading ? null : _loadPreview,
              child: Text(_loading ? '加载中…' : '重试'),
            ),
          ),
        ],
      );
    }
    final available = p.availableOptions;
    if (available.isEmpty) {
      return SizedBox(
        width: double.infinity,
        child: FilledButton(
          key: const ValueKey('impact_primary'),
          onPressed: () => Navigator.of(context).pop<AfterSalesCase>(_case),
          child: const Text('知道了'),
        ),
      );
    }
    final busy = _submitting || _loading;
    final bool correct = p.isCorrect;
    final bool needSelection = correct || p.phase == 'retry';
    final bool canSubmit = !busy && (!needSelection || _selected.isNotEmpty);
    final String label;
    if (_submitting) {
      label = '提交中…';
    } else if (correct) {
      label = '确认更正';
    } else if (p.phase == 'retry') {
      label = '重试库存处理';
    } else {
      label = '确认寄回';
    }
    return Row(
      children: <Widget>[
        Expanded(
          child: OutlinedButton(
            key: const ValueKey('impact_cancel'),
            onPressed: _submitting ? null : () => Navigator.of(context).pop<AfterSalesCase>(null),
            child: const Text('取消'),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          flex: 2,
          child: FilledButton.icon(
            key: const ValueKey('impact_primary'),
            onPressed: canSubmit ? _submit : null,
            icon: _submitting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(correct ? Icons.undo_rounded : Icons.check_rounded, size: 18),
            label: Text(label),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = _preview;
    final showConfirmInputs = p != null && !_done && p.isConfirm;

    final children = <Widget>[
      if (_error != null) ...<Widget>[
        AfterSalesBanner(
          key: const ValueKey('impact_error'),
          message: _error!,
          tone: AfterSalesTone.danger,
          icon: Icons.error_outline_rounded,
        ),
        const SizedBox(height: 12),
      ],
      if (p == null) ...<Widget>[
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 32),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_loadError != null)
          AfterSalesBanner(
            key: const ValueKey('impact_load_error'),
            message: _loadError!,
            tone: AfterSalesTone.danger,
            icon: Icons.error_outline_rounded,
          ),
      ] else ...<Widget>[
        if (_done)
          AfterSalesBanner(
            key: const ValueKey('impact_done'),
            message: _doneMessage(p),
            tone: AfterSalesTone.success,
            icon: Icons.check_circle_outline_rounded,
          )
        else if (p.message != null && p.message!.trim().isNotEmpty)
          AfterSalesBanner(
            key: const ValueKey('impact_message'),
            message: p.message!,
            tone: AfterSalesTone.info,
            icon: Icons.info_outline_rounded,
          ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            AfterSalesPill(
              label: itemStatusLabel(_item.status),
              tone: afterSalesItemStatusTone(_item.status),
              dense: true,
            ),
            AfterSalesPill(label: resolutionLabel(_item.resolution), tone: AfterSalesTone.neutral, dense: true),
            if (_item.isReturn)
              Text(
                '待退 ${formatCents(_item.remainingCents)}',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
          ],
        ),
        if (_outcomes.isNotEmpty) ...<Widget>[
          AfterSalesSectionTitle(title: _done ? '逐项回执' : '已逐项处理', subtitle: '每个选择独立记回执'),
          for (final o in _outcomes) _outcomeRow(o),
        ],
        if (!_done) ...<Widget>[
          ..._buildSection(
            'will_change',
            '本次将改',
            p.sections.willChange,
            icon: Icons.edit_outlined,
            tone: AfterSalesTone.info,
          ),
          ..._buildSection(
            'keep',
            '保留不动',
            p.sections.keep,
            icon: Icons.lock_outline_rounded,
            tone: AfterSalesTone.neutral,
          ),
          ..._buildSection(
            'manual_check',
            '需核对',
            p.sections.manualCheck,
            icon: Icons.fact_check_outlined,
            tone: AfterSalesTone.warning,
          ),
          if (p.options.isNotEmpty) ...<Widget>[
            AfterSalesSectionTitle(
              title: p.isCorrect
                  ? '选择要更正的内容'
                  : (p.phase == 'retry' ? '还要继续哪些库存处理' : '库存要一起处理吗（默认不勾选）'),
              subtitle: p.isCorrect
                  ? '只抵消本次寄回新增的差额；原消费、其他商品与后来的修改保持不动。'
                  : (p.phase == 'retry'
                      ? '只重试当时勾选但未完成的库存处理，寄回不会重做。'
                      : '不勾选就只确认寄回，库存与待购保持不动；之后仍可回来处理。'),
            ),
            for (final o in p.availableOptions) _optionTile(o),
            if ((p.isCorrect || p.phase == 'retry') &&
                _selected.isEmpty &&
                p.availableOptions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2, bottom: 4),
                child: Text(
                  p.isCorrect
                      ? '勾选要更正的项目后，才能点「确认更正」。'
                      : '勾选要继续处理的项后，才能点「重试库存处理」。',
                  style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
                ),
              ),
          ],
          if (p.availableOptions.isEmpty && (p.message == null || p.message!.trim().isEmpty))
            AfterSalesBanner(
              key: const ValueKey('impact_empty'),
              message: p.isCorrect ? '当下的库存调整没有可再更正的项目。' : '当下没有可处理的库存影响。',
              tone: AfterSalesTone.neutral,
              icon: Icons.inbox_outlined,
            ),
          if (showConfirmInputs) ...<Widget>[
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('impact_note'),
              controller: _note,
              enabled: !_submitting,
              minLines: 2,
              maxLines: 4,
              maxLength: 300,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                hintText: '补充说明这次寄回',
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '寄回物流（可选，仅在你填写后显示）',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('impact_carrier'),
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
              key: const ValueKey('impact_tracking'),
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
        ],
      ],
    ];

    return AfterSalesSheetFrame(
      title: _title,
      subtitle: '条目：${_item.name}',
      footer: _buildFooter(context),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
    );
  }
}
