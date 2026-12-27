import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/shopping_reuse_write.dart';
import 'purchase_flow_models.dart';
import 'purchase_reuse.dart';

/// 打开「照上次买」预览/确认面板。返回 null 表示取消或未写入；确认成功返回写入条数。
Future<PurchaseReuseSheetResult?> showPurchaseReuseSheet(
  BuildContext context, {
  required AppState state,
  required ReuseDraft draft,
  required ReuseDraft Function() onRefresh,
}) {
  return showModalBottomSheet<PurchaseReuseSheetResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: PurchaseReuseSheet(
        state: state,
        draft: draft,
        onRefresh: onRefresh,
      ),
    ),
  );
}

class PurchaseReuseSheetResult {
  const PurchaseReuseSheetResult({required this.written});

  final int written;
}

/// 稳定 Key 约定（供 widget 测试）：
/// - 行勾选：`purchase-reuse-check-<runItemId>`
/// - 总量输入：`purchase-reuse-total-<runItemId>`
/// - 新增数量输入：`purchase-reuse-added-<runItemId>`
/// - 作为新项添加：`purchase-reuse-as-new-<runItemId>`
/// - 替代品规格确认：`purchase-reuse-substitute-confirm-<runItemId>`
/// - 预览头：`purchase-reuse-preview-header`
/// - 冲突提示：`purchase-reuse-stale-banner` / 重新预览：`purchase-reuse-refresh`
/// - 错误提示：`purchase-reuse-error`
/// - 取消：`purchase-reuse-cancel` / 确认：`purchase-reuse-confirm`
class PurchaseReuseSheet extends StatefulWidget {
  const PurchaseReuseSheet({
    super.key,
    required this.state,
    required this.draft,
    required this.onRefresh,
  });

  final AppState state;
  final ReuseDraft draft;
  final ReuseDraft Function() onRefresh;

  @override
  State<PurchaseReuseSheet> createState() => _PurchaseReuseSheetState();
}

class _PurchaseReuseSheetState extends State<PurchaseReuseSheet> {
  late ReuseDraft _draft;
  final Map<String, TextEditingController> _controllers = {};
  bool _saving = false;
  String? _error;
  List<String>? _staleDiff;

  @override
  void initState() {
    super.initState();
    _draft = widget.draft;
    widget.state.addListener(_onStateChanged);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _onStateChanged() {
    // 保存中不重建（提交结束会自行 setState / pop）；其余时候保持差异提示实时刷新。
    if (!mounted || _saving) return;
    setState(() {});
  }

  TextEditingController _controller(String key) =>
      _controllers.putIfAbsent(key, () => TextEditingController());

  void _update(
    String id,
    ReuseDraftLine Function(ReuseDraftLine line) change,
  ) {
    if (_saving) return;
    setState(() {
      _draft = _draft.updateLine(id, change);
      _error = null;
    });
  }

  void _refreshPreview() {
    if (_saving) return;
    for (final c in _controllers.values) {
      c.dispose();
    }
    _controllers.clear();
    setState(() {
      _draft = widget.onRefresh();
      _staleDiff = null;
      _error = null;
    });
  }

  Future<void> _confirm() async {
    if (_saving) return;
    final writes = _draft.selectedWrites();
    if (writes.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _error = null;
    });
    ShoppingReuseWriteResult result;
    try {
      result = await widget.state.applyShoppingReuseWrites(
        ShoppingReuseBatch(
          baseFingerprint: _draft.baseFingerprint,
          writes: writes,
        ),
      );
    } catch (_) {
      result = ShoppingReuseWriteResult(
        status: ShoppingReuseWriteStatus.failed,
        remaining: writes.length,
        message: '写入未完成，草稿已保留，可重试',
      );
    }
    if (!mounted) return;
    if (result.isDone) {
      Navigator.of(context).pop(
        PurchaseReuseSheetResult(written: result.written),
      );
      return;
    }
    setState(() {
      _saving = false;
      if (result.status == ShoppingReuseWriteStatus.stale) {
        final diff = shoppingListDiff(
          _draft.familySnapshot,
          List<Map<String, dynamic>>.from(widget.state.shopping),
        );
        _staleDiff = diff.isEmpty
            ? <String>[result.message ?? '家庭共享购物清单已变化，请重新预览']
            : diff;
        _error = null;
      } else {
        _error = result.message ?? '写入失败，草稿已保留，可重试';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = shoppingListFingerprint(widget.state.shopping);
    final liveDiff = _staleDiff ??
        (current != _draft.baseFingerprint
            ? shoppingListDiff(
                _draft.familySnapshot,
                List<Map<String, dynamic>>.from(widget.state.shopping),
              )
            : null);
    final stale = liveDiff != null;
    final writes = _draft.selectedWrites();
    final canSubmit = !_saving && !stale && writes.isNotEmpty;

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.9,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 0),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('照上次买', style: theme.textTheme.titleLarge),
                      const SizedBox(height: 2),
                      Text(
                        '本地草稿 · 上次：${_draft.run.title}',
                        style: theme.textTheme.bodySmall,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('purchase-reuse-close'),
                  tooltip: '关闭',
                  onPressed:
                      _saving ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '只复用商品、规格和数量，不带入金额、凭证或负责人；不会自动入库记账。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  if (_draft.lines.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Text('上次清单没有可复用的商品'),
                    ),
                  for (final line in _draft.lines)
                    _ReuseLineCard(
                      line: line,
                      controllerFor: _controller,
                      onToggle: (selected) =>
                          _update(line.item.id, (l) => l.copyWith(selected: selected)),
                      onAsNew: (v) => _update(
                        line.item.id,
                        (l) => l.copyWith(asNew: v, selected: v ? l.selected : false),
                      ),
                      onSubstituteConfirmed: (v) => _update(
                        line.item.id,
                        (l) => l.copyWith(
                          substituteConfirmed: v,
                          selected: v ? l.selected : false,
                        ),
                      ),
                      onTotalChanged: (v) => _update(
                        line.item.id,
                        (l) => l.copyWith(totalInput: v),
                      ),
                      onAddedChanged: (v) => _update(
                        line.item.id,
                        (l) => l.copyWith(addedInput: v),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (stale) _StaleBanner(diff: liveDiff, onRefresh: _refreshPreview),
                if (_error != null)
                  Container(
                    key: const ValueKey('purchase-reuse-error'),
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$_error（未写入的项目仍在草稿中）',
                      style: TextStyle(color: theme.colorScheme.onErrorContainer),
                    ),
                  ),
                Text(
                  _draft.previewHeader,
                  key: const ValueKey('purchase-reuse-preview-header'),
                  style: theme.textTheme.titleSmall,
                ),
                if (writes.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  for (final effect in _draft.previewEffects())
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text('• $effect', style: theme.textTheme.bodySmall),
                    ),
                ],
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const ValueKey('purchase-reuse-cancel'),
                        onPressed:
                            _saving ? null : () => Navigator.of(context).pop(),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('purchase-reuse-confirm'),
                        onPressed: canSubmit ? _confirm : null,
                        child: _saving
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(writes.isEmpty ? '确认写入' : '确认写入（${writes.length}）'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StaleBanner extends StatelessWidget {
  const _StaleBanner({required this.diff, required this.onRefresh});

  final List<String> diff;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      key: const ValueKey('purchase-reuse-stale-banner'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            diff.isEmpty
                ? '家庭共享购物清单已变化，请重新预览'
                : '家庭共享购物清单已变化：${diff.join('；')}',
            style: TextStyle(color: theme.colorScheme.onTertiaryContainer),
          ),
          const SizedBox(height: 6),
          OutlinedButton(
            key: const ValueKey('purchase-reuse-refresh'),
            onPressed: onRefresh,
            child: const Text('重新预览'),
          ),
        ],
      ),
    );
  }
}

class _ReuseLineCard extends StatelessWidget {
  const _ReuseLineCard({
    required this.line,
    required this.controllerFor,
    required this.onToggle,
    required this.onAsNew,
    required this.onSubstituteConfirmed,
    required this.onTotalChanged,
    required this.onAddedChanged,
  });

  final ReuseDraftLine line;
  final TextEditingController Function(String key) controllerFor;
  final ValueChanged<bool> onToggle;
  final ValueChanged<bool> onAsNew;
  final ValueChanged<bool> onSubstituteConfirmed;
  final ValueChanged<String> onTotalChanged;
  final ValueChanged<String> onAddedChanged;

  String _badge(ReuseKind kind) {
    switch (kind) {
      case ReuseKind.bought:
        return '上次买齐';
      case ReuseKind.partial:
        return '部分买到';
      case ReuseKind.remaining:
        return '仍待补购';
      case ReuseKind.planned:
        return '待确认';
      case ReuseKind.substitute:
        return '替代品';
      case ReuseKind.extra:
        return '临时加购';
    }
  }

  String _inactiveText() {
    switch (line.originalState) {
      case ReuseOriginalState.missing:
        return '原购物项已不在家庭清单';
      case ReuseOriginalState.done:
        return '原购物项已完成';
      case ReuseOriginalState.changed:
        final now = (line.currentTitle ?? '').trim();
        return '原购物项规格已变化${now.isEmpty ? '' : '（现为“$now”）'}';
      case ReuseOriginalState.active:
        return '';
    }
  }

  static String _qtyValue(num value, String unit) {
    if (value <= 0) return '—';
    return unit.isEmpty ? formatQty(value) : '${formatQty(value)} $unit';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final item = line.item;
    final plan = line.plan;
    final suffix = reuseUnitSuffix(item);
    final id = item.id;
    final existing = line.existingParsed;
    final existingDisplay = existing != null
        ? (existing.unit.isEmpty
            ? formatQty(existing.value)
            : '${formatQty(existing.value)} ${existing.unit}')
        : ((line.currentQtyText ?? '').trim().isNotEmpty
            ? line.currentQtyText!.trim()
            : '未知数量');

    final bool canCheck;
    switch (line.kind) {
      case ReuseKind.extra:
        canCheck = true;
      case ReuseKind.substitute:
        canCheck = line.substituteConfirmed && plan.ready;
      case ReuseKind.bought:
      case ReuseKind.partial:
      case ReuseKind.remaining:
      case ReuseKind.planned:
        canCheck = line.needsAsNewChoice
            ? (line.asNew && plan.ready)
            : plan.ready;
    }

    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            key: ValueKey('purchase-reuse-check-$id'),
            value: line.selected && canCheck,
            onChanged: canCheck ? (v) => onToggle(v ?? false) : null,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                '${line.kind == ReuseKind.substitute ? (line.substituteActual?.title.trim().isNotEmpty == true ? line.substituteActual!.title.trim() : item.title.trim()) : item.title.trim()}'
                '${(item.qtyText ?? '').trim().isNotEmpty ? '（${item.qtyText!.trim()}）' : ''}',
                style: theme.textTheme.titleSmall,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: theme.colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                _badge(line.kind),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
            ),
          ),
        ],
      ),
      Padding(
        padding: const EdgeInsets.only(left: 12, right: 4, bottom: 4),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            _Metric(label: '计划', text: _qtyValue(item.plannedQty, suffix)),
            _Metric(label: '实购', text: _qtyValue(item.purchasedQty, suffix)),
            _Metric(label: '替代', text: _qtyValue(item.substituteQty, suffix)),
            _Metric(label: '剩余', text: _qtyValue(item.remainingQty, suffix)),
          ],
        ),
      ),
      if (line.needsAsNewChoice) ...[
        Container(
          margin: const EdgeInsets.only(left: 12, right: 4, top: 4),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: theme.colorScheme.tertiaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '${_inactiveText()}，不会修改原项；如要复用请勾选“作为新项添加”。',
            style: TextStyle(
              color: theme.colorScheme.onTertiaryContainer,
              fontSize: 12,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4),
          child: Row(
            children: [
              Checkbox(
                key: ValueKey('purchase-reuse-as-new-$id'),
                value: line.asNew,
                onChanged: (v) => onAsNew(v ?? false),
              ),
              const Expanded(child: Text('作为新项添加（不改原项）')),
            ],
          ),
        ),
      ],
      if (line.kind == ReuseKind.partial &&
          line.originalState == ReuseOriginalState.active)
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 4, top: 2),
          child: Text(
            '已有 $existingDisplay 待购（不要只按剩余量买）',
            style: theme.textTheme.bodySmall,
          ),
        ),
      if ((line.kind == ReuseKind.remaining ||
              line.kind == ReuseKind.planned) &&
          line.originalState == ReuseOriginalState.active)
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 4, top: 2),
          child: Text(
            '已有 $existingDisplay 仍待购；填写本次待购总量后才会更新清单',
            style: theme.textTheme.bodySmall,
          ),
        ),
      if (line.kind == ReuseKind.partial ||
          line.kind == ReuseKind.remaining ||
          line.kind == ReuseKind.planned) ...[
        if (line.originalState == ReuseOriginalState.active ||
            line.asNew)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 4, top: 6),
            child: TextField(
              key: ValueKey('purchase-reuse-total-$id'),
              controller: controllerFor('total:$id'),
              enabled: !(line.needsAsNewChoice && !line.asNew),
              onChanged: onTotalChanged,
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                isDense: true,
                border: const OutlineInputBorder(),
                labelText: line.originalState == ReuseOriginalState.active
                    ? '本次待购总量'
                    : '本次要购买的总量',
                hintText: '如 ${suffix.isEmpty ? '3' : '3$suffix'}（数字+单位）',
              ),
            ),
          ),
        if (line.needsExplicitAddedInput)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 4, top: 6),
            child: TextField(
              key: ValueKey('purchase-reuse-added-$id'),
              controller: controllerFor('added:$id'),
              onChanged: onAddedChanged,
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                isDense: true,
                border: const OutlineInputBorder(),
                labelText: '本次新增数量（另加一项，不改原项）',
                hintText: '如 2${existing?.unit ?? suffix}',
              ),
            ),
          ),
      ],
      if (line.kind == ReuseKind.substitute) ...[
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 4, top: 2),
          child: Text(
            '上次计划：${item.title.trim()} × ${(item.qtyText ?? '').trim().isEmpty ? '—' : item.qtyText!.trim()}',
            style: theme.textTheme.bodySmall,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 4, top: 2),
          child: Text(
            line.substituteActual != null && line.substituteActual!.isUsable
                ? '实际购得：${line.substituteActual!.title.trim()} × ${line.substituteActual!.qtyText.trim()}'
                : '实际购得：未读取到替代品明细，请手工添加',
            style: theme.textTheme.bodySmall,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4),
          child: Row(
            children: [
              Checkbox(
                key: ValueKey('purchase-reuse-substitute-confirm-$id'),
                value: line.substituteConfirmed,
                onChanged: line.substituteActual?.isUsable == true
                    ? (v) => onSubstituteConfirmed(v ?? false)
                    : null,
              ),
              const Expanded(child: Text('已确认替代品规格（名称与数量无误）')),
            ],
          ),
        ),
      ],
      if (line.kind == ReuseKind.extra)
        Padding(
          padding: const EdgeInsets.only(left: 14, right: 4, top: 2),
          child: Text(
            '上次额外买的，默认不选；需要的话再勾选加入清单。',
            style: theme.textTheme.bodySmall,
          ),
        ),
      Padding(
        padding: const EdgeInsets.only(left: 14, right: 4, top: 2, bottom: 6),
        child: Text(
          plan.ready ? (plan.note ?? '') : (plan.blocker ?? ''),
          style: theme.textTheme.bodySmall?.copyWith(
            color: plan.ready
                ? theme.colorScheme.primary
                : theme.colorScheme.error,
          ),
        ),
      ),
    ];

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.text});

  final String label;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text('$label $text', style: theme.textTheme.labelSmall),
    );
  }
}
