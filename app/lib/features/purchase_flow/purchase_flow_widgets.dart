// ignore_for_file: deprecated_member_use
// 「本次购物」共用展示组件：提示条、步骤回执、清单结果分组、家庭只读视图、差异表。
//
// 只用 flutter/material.dart：根应用当前仍是 MaterialApp，混用 material_ui 会
// 产生另一套 Theme / ScaffoldMessenger 类型体系（见 lead 的集成说明）。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_repository.dart';

enum PurchaseTone { info, success, warning, error, neutral }

class PurchaseToneColors {
  const PurchaseToneColors(this.background, this.foreground, this.icon);
  final Color background;
  final Color foreground;
  final IconData icon;
}

PurchaseToneColors purchaseToneColors(PurchaseTone tone, ColorScheme scheme) {
  switch (tone) {
    case PurchaseTone.info:
      return PurchaseToneColors(
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
        Icons.info_outline,
      );
    case PurchaseTone.success:
      return const PurchaseToneColors(
        Color(0xFFE3F3E6),
        Color(0xFF14532D),
        Icons.check_circle_outline,
      );
    case PurchaseTone.warning:
      return const PurchaseToneColors(
        Color(0xFFFFF1D6),
        Color(0xFF7A4500),
        Icons.warning_amber_rounded,
      );
    case PurchaseTone.error:
      return PurchaseToneColors(
        scheme.errorContainer,
        scheme.onErrorContainer,
        Icons.error_outline,
      );
    case PurchaseTone.neutral:
      return PurchaseToneColors(
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
        Icons.notes_outlined,
      );
  }
}

/// 统一的提示条（加载失败、校验问题、冲突说明等）。
class PurchaseBanner extends StatelessWidget {
  const PurchaseBanner({
    super.key,
    required this.message,
    this.tone = PurchaseTone.info,
    this.title,
    this.icon,
    this.action,
  });

  final String message;
  final PurchaseTone tone;
  final String? title;
  final IconData? icon;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = purchaseToneColors(tone, theme.colorScheme);
    final heading = title?.trim() ?? '';
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon ?? colors.icon, color: colors.foreground, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (heading.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      heading,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: colors.foreground,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.foreground,
                  ),
                ),
                if (action != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: action,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class PurchaseStatusPill extends StatelessWidget {
  const PurchaseStatusPill({
    super.key,
    required this.label,
    required this.tone,
  });

  final String label;
  final PurchaseTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = purchaseToneColors(tone, theme.colorScheme);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelMedium?.copyWith(
          color: colors.foreground,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

PurchaseTone toneForStepWire(String status) {
  switch (status) {
    case 'ok':
      return PurchaseTone.success;
    case 'failed':
      return PurchaseTone.error;
    case 'pending':
      return PurchaseTone.warning;
    case 'undone':
      return PurchaseTone.neutral;
  }
  return PurchaseTone.neutral;
}

PurchaseTone toneForReceiptStatus(String status) {
  switch (status) {
    case 'committed':
      return PurchaseTone.success;
    case 'partial':
    case 'draft':
      return PurchaseTone.warning;
    case 'undone':
      return PurchaseTone.neutral;
  }
  return PurchaseTone.neutral;
}

PurchaseTone toneForRunStatus(String status) {
  switch (status) {
    case 'matched':
      return PurchaseTone.success;
    case 'open':
      return PurchaseTone.info;
    case 'undone':
      return PurchaseTone.neutral;
  }
  return PurchaseTone.neutral;
}

IconData iconForStepWire(String status) {
  switch (status) {
    case 'ok':
      return Icons.check_circle;
    case 'failed':
      return Icons.error;
    case 'undone':
      return Icons.undo;
    case 'pending':
      return Icons.schedule;
  }
  return Icons.help_outline;
}

IconData iconForRunItemStatus(RunItemStatus status) {
  switch (status) {
    case RunItemStatus.bought:
      return Icons.check_circle_outline;
    case RunItemStatus.partial:
      return Icons.timelapse;
    case RunItemStatus.remaining:
      return Icons.radio_button_unchecked;
    case RunItemStatus.substitute:
      return Icons.swap_horiz;
    case RunItemStatus.extra:
      return Icons.add_shopping_cart;
    case RunItemStatus.planned:
      return Icons.shopping_cart_outlined;
    case RunItemStatus.unknown:
      return Icons.help_outline;
  }
}

PurchaseTone toneForRunItemStatus(RunItemStatus status) {
  switch (status) {
    case RunItemStatus.bought:
      return PurchaseTone.success;
    case RunItemStatus.partial:
    case RunItemStatus.remaining:
      return PurchaseTone.warning;
    case RunItemStatus.substitute:
      return PurchaseTone.info;
    case RunItemStatus.extra:
      return PurchaseTone.neutral;
    case RunItemStatus.planned:
      return PurchaseTone.neutral;
    case RunItemStatus.unknown:
      return PurchaseTone.neutral;
  }
}

/// 小票入账步骤：逐步显示成功 / 失败 / 待处理 / 已撤销 与原因。
class PurchaseStepsSection extends StatelessWidget {
  const PurchaseStepsSection({super.key, required this.receipt});

  final PurchaseReceipt receipt;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '入账步骤',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '每一步单独记账，失败的一步可以单独补做，不会重复已完成的步骤。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            for (final state in receipt.orderedSteps)
              _StepTile(line: projectReceiptStep(state)),
          ],
        ),
      ),
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({required this.line});

  final ReceiptStepLine line;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tone = toneForStepWire(line.statusWire);
    final colors = purchaseToneColors(tone, theme.colorScheme);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              iconForStepWire(line.statusWire),
              color: colors.foreground,
              size: 22,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      line.label,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    PurchaseStatusPill(label: line.stateLabel, tone: tone),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  line.detail,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: line.isFailed
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurface,
                  ),
                ),
                if (!line.isOk && !line.isUndone && line.hint.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      line.hint,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (line.attempts > 1)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '已尝试 ${line.attempts} 次',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _RunItemTile extends StatelessWidget {
  const _RunItemTile({required this.item});

  final RunItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = item.itemStatus;
    final tone = toneForRunItemStatus(status);
    final detail = runItemQuantityDetail(item);
    final releaseNote = item.claimReleased ? ' · 剩余认领已释放' : '';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              iconForRunItemStatus(status),
              size: 20,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.title,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail.isNotEmpty || releaseNote.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '$detail$releaseNote',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          PurchaseStatusPill(label: runItemStatusLabel(status), tone: tone),
        ],
      ),
    );
  }
}

class _RunGroup {
  const _RunGroup(this.title, this.description, this.status, this.items);
  final String title;
  final String description;
  final RunItemStatus status;
  final List<RunItem> items;
}

List<_RunGroup> _buildRunGroups(ShoppingRun run) {
  List<RunItem> pick(RunItemStatus s) => <RunItem>[
    for (final it in run.items)
      if (it.itemStatus == s) it,
  ];
  final groups = <_RunGroup>[];
  void add(RunItemStatus status, String title, String description) {
    final items = pick(status);
    if (items.isNotEmpty) {
      groups.add(_RunGroup(title, description, status, items));
    }
  }

  // 已买 → 还差一些 → 仍缺 → 替代品 → 临时加购 → 计划中。
  add(RunItemStatus.bought, '已买', '计划里的商品买齐了');
  add(RunItemStatus.partial, '还差一些', '只买到一部分，下面写清了还差多少');
  add(RunItemStatus.remaining, '仍缺', '这次没有买到');
  add(RunItemStatus.substitute, '替代品', '用别的商品代替了计划中的商品');
  add(RunItemStatus.extra, '临时加购', '计划之外顺手买的');
  add(RunItemStatus.planned, '计划中', '还没有确认是否买到');
  return groups;
}

/// 购物清单结果（owner 视图）：按 已买 / 还差一些 / 仍缺 / 替代品 / 临时加购 分组。
class PurchaseRunItemsView extends StatelessWidget {
  const PurchaseRunItemsView({super.key, required this.run});

  final ShoppingRun run;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = _buildRunGroups(run);
    if (groups.isEmpty) {
      return PurchaseBanner(
        message: run.isOpen ? '这次购物清单里还没有商品。' : '这次购物没有需要展示的商品。',
        tone: PurchaseTone.neutral,
        title: '没有商品',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final group in groups)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Card(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Icon(
                          iconForRunItemStatus(group.status),
                          size: 20,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        Text(
                          group.title,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${group.items.length} 项',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: 2, bottom: 4),
                      child: Text(
                        group.description,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    for (final item in group.items) _RunItemTile(item: item),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 家庭只读结果（纯展示）：只出现 title / qty / status 三个字段。
class PurchaseRunFamilyPanel extends StatelessWidget {
  const PurchaseRunFamilyPanel({super.key, required this.result});

  final FamilyRunResult result;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = result.runStatus;
    final items = result.items;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      result.title.trim().isEmpty ? '购物结果' : result.title,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    PurchaseStatusPill(
                      label: shoppingRunStatusLabel(status),
                      tone: toneForRunStatus(result.status),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  status == ShoppingRunStatus.open
                      ? '还在买，确认后会更新。'
                      : status == ShoppingRunStatus.matched
                      ? '这次购物已经确认，下面是买到的结果。'
                      : status == ShoppingRunStatus.undone
                      ? '这次确认已撤销。'
                      : '状态待确认。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (items.isEmpty)
          const PurchaseBanner(
            message: '这次购物没有可展示的结果。',
            tone: PurchaseTone.neutral,
          )
        else
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
              child: Column(
                children: <Widget>[
                  for (final item in items)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              item.title,
                              style: theme.textTheme.bodyLarge,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            familyItemQtyText(item),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          PurchaseStatusPill(
                            label: runItemStatusLabel(
                              runItemStatusFrom(item.status),
                            ),
                            tone: toneForRunItemStatus(
                              runItemStatusFrom(item.status),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.lock_outline,
              size: 16,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '家人只能看到商品名称、数量和状态，看不到价格、支付方式、账本和小票内容。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 家庭只读视图（任意成员可读，服务端已脱敏）：自取数 + 加载/空/错误/刷新。
class PurchaseRunFamilyView extends StatefulWidget {
  const PurchaseRunFamilyView({
    super.key,
    required this.state,
    required this.runId,
    this.autoLoad = true,
  });

  final AppState state;
  final String runId;
  final bool autoLoad;

  @override
  State<PurchaseRunFamilyView> createState() => _PurchaseRunFamilyViewState();
}

class _PurchaseRunFamilyViewState extends State<PurchaseRunFamilyView> {
  late PurchaseFlowRepository _repo;
  FamilyRunResult? _result;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    if (widget.autoLoad) _load();
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _repo.fetchFamilyRun(widget.runId);
      if (!mounted) return;
      setState(() {
        _result = result;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = PurchaseFlowFailure.from(e).displayMessage;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _result == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null && _result == null) {
      return PurchaseBanner(
        tone: PurchaseTone.error,
        title: '没能读取家人的购物结果',
        message: _error!,
        action: OutlinedButton.icon(
          onPressed: _load,
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
        ),
      );
    }
    final result = _result;
    if (result == null) {
      return PurchaseBanner(
        tone: PurchaseTone.neutral,
        message: '还没有购物结果。',
        action: OutlinedButton.icon(
          onPressed: _load,
          icon: const Icon(Icons.refresh),
          label: const Text('刷新'),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: PurchaseBanner(
              tone: PurchaseTone.warning,
              message: '刷新失败：$_error。下面仍显示上次读取的结果。',
              action: OutlinedButton(
                onPressed: _load,
                child: const Text('再试一次'),
              ),
            ),
          ),
        PurchaseRunFamilyPanel(result: result),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _loading ? null : _load,
            icon: _loading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            label: const Text('刷新结果'),
          ),
        ),
      ],
    );
  }
}

/// 家庭只读结果页（可直接 push；只需要 runId，任意家庭成员可看）。
class PurchaseRunFamilyPage extends StatelessWidget {
  const PurchaseRunFamilyPage({
    super.key,
    required this.state,
    required this.runId,
  });

  final AppState state;
  final String runId;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('家人的购物结果')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: PurchaseRunFamilyView(state: state, runId: runId),
        ),
      ),
    );
  }
}

/// 底部弹层：家庭只读结果预览（供 hub / 清单页复用）。
Future<void> showPurchaseRunFamilySheet(
  BuildContext context,
  AppState state,
  String runId,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheetContext) {
      final media = MediaQuery.of(sheetContext);
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: media.size.height * 0.82),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '家人看到的结果',
                      style: Theme.of(sheetContext).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(sheetContext).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Flexible(
                child: SingleChildScrollView(
                  child: PurchaseRunFamilyView(state: state, runId: runId),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// 小票 payload 冲突差异：逐字段对比「服务端已保存」与「本次提交」。
class PurchasePayloadDiffView extends StatelessWidget {
  const PurchasePayloadDiffView({super.key, required this.differences});

  final List<PayloadDifference> differences;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (differences.isEmpty) {
      return Text(
        '服务端没有返回具体差异字段，请刷新查看已保存的小票。',
        style: theme.textTheme.bodySmall,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (var i = 0; i < differences.length; i++)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  payloadDifferenceLabel(differences[i].field),
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                _DiffValueRow(
                  label: '服务端已保存',
                  value: formatPayloadDifferenceValue(
                    differences[i].field,
                    differences[i].stored,
                  ),
                ),
                const SizedBox(height: 4),
                _DiffValueRow(
                  label: '本次提交',
                  value: formatPayloadDifferenceValue(
                    differences[i].field,
                    differences[i].incoming,
                  ),
                  highlight: true,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _DiffValueRow extends StatelessWidget {
  const _DiffValueRow({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: 96,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: SelectableText(
            value,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: highlight ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
        ),
      ],
    );
  }
}

/// 空的通用状态。
class PurchaseEmptyHint extends StatelessWidget {
  const PurchaseEmptyHint({super.key, required this.message, this.icon});

  final String message;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 12),
      child: Column(
        children: <Widget>[
          Icon(
            icon ?? Icons.shopping_bag_outlined,
            size: 40,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 10),
          Text(
            message,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
