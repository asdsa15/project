// ignore_for_file: deprecated_member_use, use_build_context_synchronously
// 购物清单结果（owner 视图）：已买 / 还差一些 / 仍缺 / 替代品 / 临时加购分组、
// 撤销确认（expected_version，冲突后重载）、家人只读视图入口。
//
// 可嵌入 PurchaseFlowPage（匹配完成后直接展示结果），也可单独作为路由页打开。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_page.dart';
import 'purchase_flow_repository.dart';
import 'purchase_flow_widgets.dart';
import 'purchase_receipt_result_page.dart';

/// 结果面板：给定一份 [ShoppingRun] 展示结果并允许撤销/刷新/查看家人视图。
class PurchaseRunResultPanel extends StatefulWidget {
  const PurchaseRunResultPanel({
    super.key,
    required this.state,
    required this.run,
    this.onRunChanged,
    this.onStartNew,
  });

  final AppState state;
  final ShoppingRun run;

  /// 面板刷新或撤销后回传最新 run，便于宿主页面同步状态。
  final ValueChanged<ShoppingRun>? onRunChanged;

  /// 「再记一次购物」/「开始记录买了什么」回调（由宿主决定跳转）。
  final VoidCallback? onStartNew;

  @override
  State<PurchaseRunResultPanel> createState() => _PurchaseRunResultPanelState();
}

class _PurchaseRunResultPanelState extends State<PurchaseRunResultPanel> {
  late final PurchaseFlowRepository _repo;
  late ShoppingRun _run;
  bool _reloading = false;
  bool _undoing = false;
  String? _errorMessage;
  String? _notice;

  bool get _busy => _reloading || _undoing;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    _run = widget.run;
  }

  @override
  void didUpdateWidget(covariant PurchaseRunResultPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.run.runId != widget.run.runId ||
        oldWidget.run.version != widget.run.version ||
        oldWidget.run.status != widget.run.status) {
      _run = widget.run;
    }
  }

  void _setRun(ShoppingRun r) {
    if (!mounted) return;
    setState(() {
      _run = r;
    });
    widget.onRunChanged?.call(r);
  }

  Future<void> _refresh({bool soft = false}) async {
    if (_busy) return;
    setState(() {
      _reloading = true;
      if (!soft) _errorMessage = null;
    });
    try {
      final fresh = await _repo.fetchRun(_run.runId);
      if (!mounted) return;
      setState(() {
        _reloading = false;
        _errorMessage = null;
      });
      _setRun(fresh);
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _reloading = false;
        _errorMessage = soft ? '刷新失败：${f.displayMessage}' : f.displayMessage;
      });
    }
  }

  Future<void> _confirmUndo() async {
    if (_busy) return;
    final run = _run;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final dialogTheme = Theme.of(dialogContext);
        return AlertDialog(
          title: const Text('撤销这次确认？'),
          content: const SingleChildScrollView(
            child: Text(
              '将撤销「这次买了什么」对购物清单的确认：买到、仍缺、替代品与临时加购等改动会按服务端结果恢复。\n\n撤销后这份清单会变成已撤销状态，不能再次确认；需要的话可以重新记一次购物。如果小票已入账，撤销清单不会自动撤销小票——小票请在小票结果页单独撤销。',
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('cancel-undo-run-button'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('先不撤销'),
            ),
            FilledButton(
              key: const ValueKey<String>('confirm-undo-run-button'),
              style: FilledButton.styleFrom(
                backgroundColor: dialogTheme.colorScheme.error,
                foregroundColor: dialogTheme.colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认撤销'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _undoing = true;
      _errorMessage = null;
      _notice = null;
    });
    try {
      final updated = await _repo.undoRun(
        run.runId,
        expectedVersion: run.version,
      );
      if (!mounted) return;
      setState(() {
        _undoing = false;
        _notice = updated.isUndone
            ? '已撤销这次确认：服务端已按撤销结果恢复购物清单。'
            : '已提交撤销，当前清单状态：${shoppingRunStatusLabel(updated.runStatus)}。';
      });
      _setRun(updated);
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      if (f.code == 'version_conflict' ||
          f.code == 'undo_conflict' ||
          f.code == 'run_undone' ||
          f.code == 'run_not_open') {
        ShoppingRun? fresh;
        try {
          fresh = await _repo.fetchRun(run.runId);
        } catch (_) {
          fresh = null;
        }
        if (!mounted) return;
        if (fresh != null) {
          _setRun(fresh);
          if (!mounted) return;
        }
        final bits = <String>[
          if ((f.targetStep ?? '').trim().isNotEmpty)
            '步骤「${purchaseStepLabel(f.targetStep!)}」',
          if ((f.target ?? '').trim().isNotEmpty) '目标 ${f.target!}',
        ];
        setState(() {
          _undoing = false;
          _errorMessage =
              '${f.displayMessage}${bits.isEmpty ? '' : '\n冲突位置：${bits.join(' · ')}'}';
          _notice = fresh != null
              ? '清单状态已更新（版本 v${fresh.version}），已重新载入最新结果。请确认后再决定是否撤销。'
              : '请先刷新查看最新状态，再决定是否撤销。';
        });
      } else {
        setState(() {
          _undoing = false;
          _errorMessage = f.displayMessage;
        });
      }
    }
  }

  Future<void> _openReceipt() async {
    final rid = (_run.receiptId ?? '').trim();
    if (rid.isEmpty) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PurchaseReceiptResultPage(
          state: widget.state,
          receiptId: rid,
          runId: _run.runId,
        ),
      ),
    );
    if (!mounted) return;
    // 小票撤销/重试后清单展示不受影响，但顺手刷新一次保持版本最新。
    await _refresh(soft: true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final run = _run;
    final s = run.summary;
    return Column(
      key: const ValueKey<String>('run-result-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_undoing || _reloading) ...<Widget>[
          const LinearProgressIndicator(),
          const SizedBox(height: 6),
          Text(
            _undoing ? '正在撤销这次确认…' : '正在刷新清单结果…',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
        ],
        if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
          PurchaseBanner(
            key: const ValueKey<String>('run-notice-banner'),
            message: _notice!.trim(),
            tone: PurchaseTone.info,
            icon: Icons.info_outline,
          ),
          const SizedBox(height: 12),
        ],
        if ((_errorMessage ?? '').trim().isNotEmpty) ...<Widget>[
          PurchaseBanner(
            key: const ValueKey<String>('run-error-banner'),
            message: _errorMessage!.trim(),
            tone: PurchaseTone.error,
            title: '操作没有完成',
            icon: Icons.error_outline,
          ),
          const SizedBox(height: 12),
        ],
        Card(
          key: const ValueKey<String>('run-summary-card'),
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        run.title.trim().isEmpty ? '本次购物' : run.title,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    PurchaseStatusPill(
                      label: shoppingRunStatusLabel(run.runStatus),
                      tone: toneForRunStatus(run.status),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  run.outcomeSummary,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _RunCountChip(label: '已买', count: s.bought),
                    _RunCountChip(label: '还差一些', count: s.partial),
                    _RunCountChip(label: '仍缺', count: s.remaining),
                    _RunCountChip(label: '替代品', count: s.substitute),
                    _RunCountChip(label: '临时加购', count: s.extra),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '清单号：${run.runId} · 版本 v${run.version}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                if ((run.receiptId ?? '').trim().isNotEmpty) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    '已关联小票：${run.receiptId}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (run.isUndone) ...<Widget>[
          PurchaseBanner(
            key: const ValueKey<String>('run-undone-banner'),
            tone: PurchaseTone.warning,
            title: '这次确认已撤销',
            message: '购物清单已按服务端撤销结果恢复；这次记录不再生效。需要的话可以再记一次购物。',
            icon: Icons.undo,
          ),
          const SizedBox(height: 12),
        ] else if (run.isMatched &&
            (run.receiptId ?? '').trim().isEmpty) ...<Widget>[
          PurchaseBanner(
            key: const ValueKey<String>('run-no-receipt-banner'),
            tone: PurchaseTone.info,
            title: '只更新了清单，没有记账',
            message: '这次只更新了购物清单，没有创建账目或小票。已经确认的清单不能再补记小票；下次购物时可以在核对小票后再入账。',
            icon: Icons.playlist_add_check,
          ),
          const SizedBox(height: 12),
        ] else if (run.isOpen) ...<Widget>[
          PurchaseBanner(
            key: const ValueKey<String>('run-open-banner'),
            tone: PurchaseTone.info,
            title: '这张清单还在采购中',
            message: '还没有确认买了什么。可以点下面的「开始记录买了什么」逐项填写买到数量。',
            icon: Icons.shopping_cart_outlined,
          ),
          const SizedBox(height: 12),
        ],
        PurchaseRunItemsView(run: run),
        const SizedBox(height: 4),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: <Widget>[
            if (run.isOpen && widget.onStartNew != null)
              FilledButton.icon(
                key: const ValueKey<String>('run-open-capture-button'),
                onPressed: _undoing ? null : widget.onStartNew,
                icon: const Icon(Icons.edit_note),
                label: const Text('开始记录买了什么'),
              ),
            OutlinedButton.icon(
              key: const ValueKey<String>('run-family-view-button'),
              onPressed: _undoing
                  ? null
                  : () => showPurchaseRunFamilySheet(
                      context,
                      widget.state,
                      run.runId,
                    ),
              icon: const Icon(Icons.group_outlined),
              label: const Text('家人视图（只读）'),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('run-refresh-button'),
              onPressed: _busy ? null : () => _refresh(soft: true),
              icon: const Icon(Icons.refresh),
              label: const Text('刷新清单结果'),
            ),
            if ((run.receiptId ?? '').trim().isNotEmpty)
              FilledButton.tonalIcon(
                key: const ValueKey<String>('run-open-receipt-button'),
                onPressed: _undoing ? null : _openReceipt,
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('查看小票结果'),
              ),
            if (run.isMatched)
              OutlinedButton.icon(
                key: const ValueKey<String>('run-undo-button'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: cs.error,
                  side: BorderSide(color: cs.error.withValues(alpha: 0.6)),
                ),
                onPressed: _busy ? null : _confirmUndo,
                icon: _undoing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.undo),
                label: Text(_undoing ? '正在撤销…' : '撤销这次确认'),
              ),
            if (run.isUndone && widget.onStartNew != null)
              FilledButton.icon(
                key: const ValueKey<String>('run-start-new-button'),
                onPressed: _undoing ? null : widget.onStartNew,
                icon: const Icon(Icons.add_shopping_cart),
                label: const Text('再记一次购物'),
              ),
          ],
        ),
        const SizedBox(height: 16),
        const PurchaseBanner(
          tone: PurchaseTone.neutral,
          icon: Icons.visibility_outlined,
          title: '家人只读视图',
          message: '家人只能看到购物结果里的商品名称、数量和状态（已买 / 还差一些 / 仍缺 / 替代品 / 临时加购）。看不到价格、付款方式、账目、小票号与凭证。',
        ),
      ],
    );
  }
}

class _RunCountChip extends StatelessWidget {
  const _RunCountChip({required this.label, required this.count});

  final String label;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        '$label $count',
        style: theme.textTheme.labelMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// 独立路由页：按 runId 读取并展示 [PurchaseRunResultPanel]。
class PurchaseRunResultPage extends StatefulWidget {
  const PurchaseRunResultPage({
    super.key,
    required this.state,
    required this.runId,
    this.title,
    this.initialRun,
  });

  final AppState state;
  final String runId;
  final String? title;
  final ShoppingRun? initialRun;

  @override
  State<PurchaseRunResultPage> createState() => _PurchaseRunResultPageState();
}

class _PurchaseRunResultPageState extends State<PurchaseRunResultPage> {
  late final PurchaseFlowRepository _repo;
  ShoppingRun? _run;
  bool _loading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    _run = widget.initialRun;
    if (_run == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load();
      });
    }
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final r = await _repo.fetchRun(widget.runId);
      if (!mounted) return;
      setState(() {
        _run = r;
        _loading = false;
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _loading = false;
        _errorMessage = f.displayMessage;
      });
    }
  }

  void _goNewShopping() {
    // 独立页里没有上一页的 PurchaseFlowPage 可回，直接替换成新的流程页。
    Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (_) => PurchaseFlowPage(state: widget.state),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final run = _run;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title ?? '购物清单结果'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('run-page-refresh-button'),
            tooltip: '刷新清单结果',
            onPressed: _loading ? null : _load,
            icon: _loading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _load,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: <Widget>[
              if ((_errorMessage ?? '').trim().isNotEmpty) ...<Widget>[
                PurchaseBanner(
                  message: _errorMessage!.trim(),
                  tone: PurchaseTone.error,
                  title: '没有读到清单结果',
                  icon: Icons.error_outline,
                ),
                const SizedBox(height: 12),
              ],
              if (run != null)
                PurchaseRunResultPanel(
                  state: widget.state,
                  run: run,
                  onRunChanged: (r) {
                    if (mounted) setState(() => _run = r);
                  },
                  onStartNew: _goNewShopping,
                )
              else if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 36),
                  child: Column(
                    children: <Widget>[
                      CircularProgressIndicator(),
                      SizedBox(height: 12),
                      Text('正在读取购物清单结果…'),
                    ],
                  ),
                )
              else
                Column(
                  children: <Widget>[
                    PurchaseEmptyHint(
                      message: '没有读到这份购物清单结果。可以点右上角刷新再试。',
                      icon: Icons.checklist_outlined,
                    ),
                    TextButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重新读取'),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
