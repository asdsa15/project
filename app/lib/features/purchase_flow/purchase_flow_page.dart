// ignore_for_file: deprecated_member_use, use_build_context_synchronously
// 「本次买了什么」入口页：家庭 → 购物 → 本次买了什么。
//
// 流程：选清单（勾选现有 open shopping 项新建 run / 打开已有 run / 继续待确认小票）
//       → 确认小票（PurchaseRunCaptureView：逐项买到数量、替代品、临时加购、金额）
//       → 看结果（PurchaseRunResultPanel：已买/还差一些/仍缺/替代品/临时加购 + 家人视图）
//       → 重试失败项（PurchaseReceiptResultPage：同一 receipt_id 与 payload，只重失败步骤）。
//
// 入口：`openPurchaseFlow(context, state, initialRunId: ...)` 或直接推入
// `PurchaseFlowPage(state: state)`。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_repository.dart';
import 'purchase_flow_widgets.dart';
import 'purchase_receipt_result_page.dart';
import 'purchase_run_capture_view.dart';
import 'purchase_run_result_page.dart';
import 'purchase_run_share_panel.dart';
import 'purchase_scan_draft.dart';

class PurchaseFlowPage extends StatefulWidget {
  const PurchaseFlowPage({
    super.key,
    required this.state,
    this.initialRunId,
    this.title = '本次买了什么',
    this.initialScanDraft,
    this.pendingShoppingItemIds = const <String>[],
    this.standaloneDraft = false,
    this.autoOpenReceiptScanner = false,
  });

  final AppState state;

  /// 可选：直接打开某一份已存在的购物清单（run）。
  final String? initialRunId;
  final String title;

  /// 可选的扫描小票草稿（来自家庭购物「拍小票」）：只预填可编辑商品行与实付。
  final ScanReceiptDraft? initialScanDraft;

  /// 非空时表示「还没有采购清单」：按这些购物项在本地先建草稿填写区，
  /// 只有用户在核对弹窗确认提交时才调用 createRun，取消/返回不会创建记录。
  final List<String> pendingShoppingItemIds;

  /// 从原扫描页「单独记账」进入：无采购清单、不创建 run、不更新清单，
  /// 只把扫描草稿作为可编辑小票走预览 → 确认 → 结果页提交一次。
  final bool standaloneDraft;

  /// 家庭购物「拍小票」直接进入本地草稿填写区时，首帧自动打开扫描页。
  final bool autoOpenReceiptScanner;

  @override
  State<PurchaseFlowPage> createState() => _PurchaseFlowPageState();
}

class _PurchaseFlowPageState extends State<PurchaseFlowPage> {
  late final PurchaseFlowRepository _repo;
  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _runIdController = TextEditingController();

  List<ShoppingCandidate> _candidates = const <ShoppingCandidate>[];
  List<PendingReceipt> _pending = const <PendingReceipt>[];
  List<QuarantinedPendingReceipt> _quarantined =
      const <QuarantinedPendingReceipt>[];
  final Set<String> _selectedIds = <String>{};
  ShoppingRun? _run;
  List<String> _draftItemIds = const <String>[];

  /// 草稿模式确认提交时创建的清单号；返回结果页后用它拉取真实清单。
  String? _createdRunId;

  bool _loadingCandidates = false;
  bool _loadingPending = false;
  bool _loadingRun = false;
  bool _creating = false;

  String? _candidatesError;
  String? _error;
  String? _notice;

  bool get _busy => _loadingRun || _creating;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bootstrap();
    });
  }

  @override
  void dispose() {
    _titleController.dispose();
    _runIdController.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await Future.wait(<Future<void>>[_loadCandidates(), _loadPending()]);
    if (!mounted) return;
    final initial = (widget.initialRunId ?? '').trim();
    if (initial.isNotEmpty) {
      await _openRun(initial);
      return;
    }
    final wanted = <String>[
      for (final id in widget.pendingShoppingItemIds)
        if (id.trim().isNotEmpty) id.trim(),
    ];
    if (wanted.isNotEmpty) {
      _startDraftRun(wanted);
      return;
    }
    if (widget.standaloneDraft && widget.initialScanDraft != null) {
      _startDraftRun(const <String>[]);
    }
  }

  /// 家庭购物勾选商品后的「拍小票」草稿：只在本地构建填写区所需的清单视图，
  /// 不调用 createRun。用户取消/返回不会产生任何服务端记录。
  void _startDraftRun(List<String> wanted) {
    final byId = <String, ShoppingCandidate>{
      for (final c in _candidates) c.id: c,
    };
    final chosen = <ShoppingCandidate>[
      for (final id in wanted)
        if (byId[id] != null) byId[id]!,
    ];
    if (chosen.isEmpty && wanted.isNotEmpty) {
      setState(() {
        _error =
            '勾选的商品已不在可采购清单里（可能已被买掉、被撤回或已被其他家人认领）。'
            '请返回家庭购物重新选择，或直接手动填写。';
      });
      return;
    }
    final missing = wanted.where((id) => !byId.containsKey(id)).length;
    final items = <RunItem>[
      for (final c in chosen)
        RunItem(
          id: 'draft-${c.id}',
          kind: 'planned',
          shoppingItemId: c.id,
          title: c.title,
          qtyText: c.qtyText,
          unit: null,
          plannedQty: parseQuantity(c.qtyText, fallback: 1),
          purchasedQty: 0,
          substituteQty: 0,
          remainingQty: parseQuantity(c.qtyText, fallback: 1),
          status: 'planned',
          claimReleased: false,
          claimedBy: c.claimedBy,
        ),
    ];
    setState(() {
      _draftItemIds = <String>[for (final c in chosen) c.id];
      _run = ShoppingRun(
        runId: '',
        title: widget.title,
        status: 'open',
        version: 0,
        receiptId: null,
        items: items,
        summary: RunSummary.fromItems(items),
        createdAt: null,
        updatedAt: null,
        matchedAt: null,
        undoneAt: null,
      );
      _notice = missing > 0
          ? '有 $missing 样勾选的商品已不可采购，未纳入本次草稿；其余商品与小票草稿已带入，请核对。'
          : null;
    });
  }

  // ---------------------------------------------------------------------------
  // 数据加载
  // ---------------------------------------------------------------------------

  Future<void> _loadCandidates({bool soft = false}) async {
    if (_loadingCandidates) return;
    setState(() {
      _loadingCandidates = true;
      if (!soft) _candidatesError = null;
    });
    try {
      final list = await _repo.loadOpenShoppingCandidates();
      if (!mounted) return;
      setState(() {
        _loadingCandidates = false;
        _candidatesError = null;
        _candidates = list;
        _selectedIds.removeWhere((id) => !list.any((c) => c.id == id));
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _loadingCandidates = false;
        _candidatesError = f.displayMessage;
      });
    }
  }

  Future<void> _loadPending() async {
    if (_loadingPending) return;
    _loadingPending = true;
    try {
      final list = await _repo.listPending();
      final quarantined = await _repo.listQuarantinedPending();
      if (!mounted) return;
      setState(() {
        _pending = list;
        _quarantined = quarantined;
      });
    } catch (_) {
      // 本地暂存读取失败不阻断页面；保留旧列表。
    } finally {
      _loadingPending = false;
    }
  }

  /// 用户核对后，把归属不明的旧版草稿认领到当前已确认账号（不会自动重放）。
  Future<void> _adoptQuarantined(QuarantinedPendingReceipt entry) async {
    final receipt = entry.receipt;
    if (receipt == null) return;
    setState(() {
      _error = null;
      _notice = null;
    });
    try {
      final ok = await _repo.adoptQuarantinedPending(
        legacyKey: entry.legacyKey,
        receiptId: receipt.receiptId,
      );
      if (!mounted) return;
      setState(() {
        _notice = ok
            ? '已把旧版草稿「${receipt.merchantLabels?.trim().isNotEmpty == true ? receipt.merchantLabels!.trim() : receipt.receiptId}」认领到当前账号的待确认列表；还需要你点开确认提交。'
            : '这条旧版草稿已不在待核对列表中。';
      });
      await _loadPending();
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _error = '认领旧版草稿失败：${f.displayMessage}';
      });
    }
  }

  Future<void> _openRun(String runId) async {
    final id = runId.trim();
    if (id.isEmpty || _loadingRun) return;
    setState(() {
      _loadingRun = true;
      _error = null;
      _notice = null;
    });
    try {
      final run = await _repo.fetchRun(id);
      if (!mounted) return;
      setState(() {
        _loadingRun = false;
        _run = run;
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _loadingRun = false;
        _error = f.code == 'run_not_found'
            ? '找不到这份购物清单（$id）。请核对清单号，或从下面的商品重新新建一份。'
            : (f.statusCode == 403
                  ? '无权打开此清单的编辑详情（家人分享的清单仅可在家庭视图查看授权摘要）。'
                  : '打开购物清单失败：${f.displayMessage}');
      });
    }
  }

  Future<void> _refreshSelectedRun() async {
    final run = _run;
    if (run == null) return;
    final runId = (_createdRunId ?? run.runId).trim();
    if (runId.isEmpty) return;
    try {
      final fresh = await _repo.fetchRun(runId);
      if (!mounted) return;
      setState(() {
        _run = fresh;
        _createdRunId = null;
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _error = '刷新购物清单失败：${f.displayMessage}';
      });
    }
  }

  Future<void> _refreshHome() async {
    await Future.wait(<Future<void>>[
      _loadCandidates(soft: true),
      _loadPending(),
    ]);
  }

  Future<void> _onAppBarRefresh() async {
    if (_run != null) {
      await Future.wait(<Future<void>>[_refreshSelectedRun(), _loadPending()]);
    } else {
      await _refreshHome();
    }
  }

  // ---------------------------------------------------------------------------
  // 动作
  // ---------------------------------------------------------------------------

  Future<void> _createRun() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final ids = <String>[
      for (final c in _candidates)
        if (_selectedIds.contains(c.id)) c.id,
    ];
    if (ids.isEmpty) {
      setState(() {
        _error = '先勾选至少一样这次要买的商品，再新建本次购物清单。如果清单已经建好，可以在下面输入清单号直接打开。';
        _notice = null;
      });
      return;
    }
    setState(() {
      _creating = true;
      _error = null;
      _notice = null;
    });
    try {
      final run = await _repo.createRun(
        title: _titleController.text,
        shoppingItemIds: ids,
      );
      if (!mounted) return;
      setState(() {
        _creating = false;
        _selectedIds.clear();
        _run = run;
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      setState(() {
        _creating = false;
        _error = '新建购物清单失败：${f.displayMessage}';
      });
      // 选择可能已过期（商品被买掉/被撤回/已在别的清单里），重新读取候选。
      await _loadCandidates(soft: true);
    }
  }

  void _openFromInput() {
    if (_loadingRun) return;
    final id = _runIdController.text.trim();
    if (id.isEmpty) {
      setState(() {
        _error = '请输入购物清单号后再打开。';
        _notice = null;
      });
      return;
    }
    _openRun(id);
  }

  void _leaveRun() {
    if (_busy) return;
    setState(() {
      _run = null;
      _draftItemIds = const <String>[];
      _createdRunId = null;
      _error = null;
      _notice = null;
    });
    _refreshHome();
  }

  Future<void> _openPending(PendingReceipt p) async {
    if (_loadingRun) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PurchaseReceiptResultPage(
          state: widget.state,
          receiptId: p.receiptId,
          pending: p,
          runId: p.runId,
        ),
      ),
    );
    if (!mounted) return;
    await _loadPending();
    if (!mounted) return;
    if (_run != null) await _refreshSelectedRun();
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final run = _run;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('purchase-flow-refresh-button'),
            tooltip: '刷新',
            onPressed: _busy || _loadingCandidates ? null : _onAppBarRefresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: run != null ? _buildRunView(context, run) : _buildHome(context),
      ),
    );
  }

  Widget _buildRunView(BuildContext context, ShoppingRun run) {
    final theme = Theme.of(context);
    return RefreshIndicator(
      onRefresh: () async {
        await _refreshSelectedRun();
        await _loadPending();
      },
      child: ListView(
        key: const ValueKey<String>('purchase-flow-run-view'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: <Widget>[
          Row(
            children: <Widget>[
              OutlinedButton.icon(
                key: const ValueKey<String>('change-run-button'),
                onPressed: _busy ? null : _leaveRun,
                icon: const Icon(Icons.chevron_left),
                label: const Text('换一份清单'),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  run.title.trim().isEmpty ? '购物清单' : run.title,
                  textAlign: TextAlign.end,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
            PurchaseBanner(
              key: const ValueKey<String>('purchase-flow-notice-banner'),
              message: _notice!.trim(),
              tone: PurchaseTone.info,
              icon: Icons.info_outline,
            ),
            const SizedBox(height: 8),
          ],
          if ((_error ?? '').trim().isNotEmpty) ...<Widget>[
            PurchaseBanner(
              key: const ValueKey<String>('purchase-flow-error-banner'),
              message: _error!.trim(),
              tone: PurchaseTone.error,
              title: '操作没有完成',
              icon: Icons.error_outline,
              action: Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _error = null),
                  child: const Text('知道了'),
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (_loadingRun) ...<Widget>[
            const LinearProgressIndicator(),
            const SizedBox(height: 6),
            Text('正在打开购物清单…', style: theme.textTheme.bodySmall),
            const SizedBox(height: 8),
          ],
          if (run.isOpen)
            PurchaseRunCaptureView(
              key: ValueKey<String>(
                'purchase-flow-capture-${run.runId.isEmpty ? 'draft' : run.runId}',
              ),
              state: widget.state,
              run: run,
              initialScanDraft: widget.initialScanDraft,
              standaloneDraft: widget.standaloneDraft,
              autoOpenReceiptScanner: widget.autoOpenReceiptScanner,
              onCreateDraftRun:
                  run.runId.trim().isEmpty && !widget.standaloneDraft
                  ? () async {
                      final created = await _repo.createRun(
                        title: widget.title.trim().isEmpty
                            ? '本次采购'
                            : widget.title.trim(),
                        shoppingItemIds: _draftItemIds,
                      );
                      _createdRunId = created.runId;
                      return created;
                    }
                  : null,
              onRunRefreshed: (fresh) {
                if (!mounted) return;
                setState(() {
                  _run = fresh;
                });
              },
              onMatched: (matched) {
                if (!mounted) return;
                setState(() {
                  _run = matched;
                  _error = null;
                  _notice = null;
                });
                _loadPending();
                _loadCandidates(soft: true);
              },
              onAfterResult: () {
                final created = _createdRunId;
                if (created != null && created.isNotEmpty) {
                  _createdRunId = null;
                  _draftItemIds = const <String>[];
                  _openRun(created);
                } else if (widget.standaloneDraft) {
                  // 单独记账没有清单可刷新：结果页返回后回到扫描页，避免同页再提交一次。
                  _loadPending();
                  _loadCandidates(soft: true);
                  Navigator.of(context).maybePop(true);
                  return;
                } else {
                  _refreshSelectedRun();
                }
                _loadPending();
                _loadCandidates(soft: true);
              },
            )
          else
            PurchaseRunResultPanel(
              key: ValueKey<String>('purchase-flow-run-result-${run.runId}'),
              state: widget.state,
              run: run,
              onRunChanged: (fresh) {
                if (!mounted) return;
                setState(() {
                  _run = fresh;
                });
              },
              onStartNew: () {
                setState(() {
                  _run = null;
                  _error = null;
                  _notice = null;
                });
                _refreshHome();
              },
            ),
          if (run.runId.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: 14),
            // 仅 owner 能打开本页（GET run 仅 owner 可读），共享/撤销都需显式点击。
            PurchaseRunSharePanel(
              key: ValueKey<String>('run-share-panel-${run.runId}'),
              state: widget.state,
              runId: run.runId,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHome(BuildContext context) {
    final selectedCount = _selectedIds.length;
    return RefreshIndicator(
      onRefresh: _refreshHome,
      child: ListView(
        key: const ValueKey<String>('purchase-flow-home'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: <Widget>[
          const PurchaseBanner(
            key: ValueKey<String>('purchase-flow-intro-banner'),
            tone: PurchaseTone.info,
            icon: Icons.route_outlined,
            title: '选清单 → 确认小票 → 看结果 → 重试失败项',
            message: '从家庭「购物」清单里挑出这次要买的商品，开始记录「本次买了什么」。可以「拍小票」选图识别后只把可编辑商品行与实付带回，也可以直接手填；没有图片或识别失败时照样能手填。也可以先只更新购物清单、不记账。',
          ),
          const SizedBox(height: 12),
          if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
            PurchaseBanner(
              key: const ValueKey<String>('purchase-flow-notice-banner'),
              message: _notice!.trim(),
              tone: PurchaseTone.info,
              icon: Icons.info_outline,
            ),
            const SizedBox(height: 12),
          ],
          if ((_error ?? '').trim().isNotEmpty) ...<Widget>[
            PurchaseBanner(
              key: const ValueKey<String>('purchase-flow-error-banner'),
              message: _error!.trim(),
              tone: PurchaseTone.error,
              title: '操作没有完成',
              icon: Icons.error_outline,
              action: Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: const ValueKey<String>('dismiss-home-error-button'),
                  onPressed: () => setState(() => _error = null),
                  child: const Text('知道了'),
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (_pending.isNotEmpty) ...<Widget>[
            _buildPendingSection(context),
            const SizedBox(height: 12),
          ],
          if (_quarantined.isNotEmpty) ...<Widget>[
            _buildQuarantineSection(context),
            const SizedBox(height: 12),
          ],
          _buildCandidatesSection(context, selectedCount),
          const SizedBox(height: 12),
          _buildOpenRunSection(context),
          const SizedBox(height: 16),
          const PurchaseBanner(
            tone: PurchaseTone.neutral,
            icon: Icons.lock_outline,
            title: '谁能看到什么',
            message: '家人只能看到购物结果里的商品名称、数量和状态；金额、付款方式、账目、小票号与凭证只有你自己可见。',
          ),
        ],
      ),
    );
  }

  Widget _buildPendingSection(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: const ValueKey<String>('pending-receipts-card'),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.hourglass_top,
                  size: 20,
                  color: theme.colorScheme.tertiary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '待确认 / 部分完成的小票（${_pending.length}）',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text(
              '这些提交还没有确认成功。点开可用同一张小票号刷新或重试失败项，不会重复记账。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          for (final p in _pending)
            ListTile(
              key: ValueKey<String>('pending-item-${p.receiptId}'),
              leading: const Icon(Icons.receipt_long_outlined),
              title: Text(
                <String>[
                  (p.merchantLabels ?? '').trim().isEmpty
                      ? '未填写商户'
                      : p.merchantLabels!.trim(),
                  if (p.paidCents != null) formatCents(p.paidCents!),
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${p.phaseLabel}\n小票号：${p.receiptId}',
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              isThreeLine: true,
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : () => _openPending(p),
            ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Widget _buildQuarantineSection(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      key: const ValueKey<String>('quarantined-receipts-card'),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.inventory_2_outlined,
                  size: 20,
                  color: theme.colorScheme.tertiary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '待核对的旧版草稿（${_quarantined.length}）',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Text(
              '这些是旧版本保存的小票草稿，原记录没有写清所属账号、实例和入口，无法判断该归谁。它们已被隔离保留、不会自动重试或出现在其它账号里；请核对外面的行记录，确认属于当前账号后再认领。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          for (final q in _quarantined)
            ListTile(
              key: ValueKey<String>(
                'quarantined-item-${q.legacyKey}-${q.receipt?.receiptId ?? 'raw'}',
              ),
              leading: const Icon(Icons.help_outline),
              title: Text(
                q.receipt == null
                    ? '无法解析的旧记录（原文已保留）'
                    : <String>[
                        (q.receipt!.merchantLabels ?? '').trim().isEmpty
                            ? '未填写商户'
                            : q.receipt!.merchantLabels!.trim(),
                        if (q.receipt!.paidCents != null)
                          formatCents(q.receipt!.paidCents!),
                      ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                q.receipt == null
                    ? '旧数据位置：${q.legacyKey}'
                    : '旧数据位置：${q.legacyKey}\n小票号：${q.receipt!.receiptId}',
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: q.receipt == null
                  ? null
                  : TextButton(
                      key: ValueKey<String>(
                        'quarantined-adopt-${q.receipt!.receiptId}',
                      ),
                      onPressed: _busy
                          ? null
                          : () => _adoptQuarantined(q),
                      child: const Text('认领到当前账号'),
                    ),
            ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Widget _buildCandidatesSection(BuildContext context, int selectedCount) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final allSelected =
        _candidates.isNotEmpty &&
        _candidates.every((c) => _selectedIds.contains(c.id));
    return Card(
      key: const ValueKey<String>('shopping-candidates-card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.shopping_basket_outlined, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '选择这次要买的商品',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (selectedCount > 0) ...<Widget>[
                  const SizedBox(width: 8),
                  Text(
                    '已选 $selectedCount',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '来自家庭「购物」清单里你已认领（或可认领）且还没买的商品。勾选后会用它们新建一份本次购物清单。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            if (_loadingCandidates && _candidates.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 10),
                    Expanded(child: Text('正在读取购物清单…')),
                  ],
                ),
              ),
            if ((_candidatesError ?? '').trim().isNotEmpty) ...<Widget>[
              PurchaseBanner(
                key: const ValueKey<String>('candidates-error-banner'),
                message: _candidatesError!.trim(),
                tone: PurchaseTone.error,
                icon: Icons.error_outline,
                title: '读取购物清单失败',
                action: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    key: const ValueKey<String>('retry-candidates-button'),
                    onPressed: _loadingCandidates
                        ? null
                        : () => _loadCandidates(),
                    icon: const Icon(Icons.refresh),
                    label: const Text('重新读取'),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (!_loadingCandidates &&
                _candidates.isEmpty &&
                (_candidatesError ?? '').trim().isEmpty)
              const PurchaseEmptyHint(
                message: '现在没有可纳入本次购物的商品。\n先去「家庭 → 购物」添加或认领要买的商品；如果这次购物清单已经建好，可以在下面直接打开它。',
                icon: Icons.shopping_cart_outlined,
              ),
            if (_candidates.isNotEmpty) ...<Widget>[
              for (final c in _candidates)
                CheckboxListTile(
                  key: ValueKey<String>('shopping-candidate-${c.id}'),
                  value: _selectedIds.contains(c.id),
                  onChanged: _creating || _loadingRun
                      ? null
                      : (checked) {
                          setState(() {
                            if (checked == true) {
                              _selectedIds.add(c.id);
                            } else {
                              _selectedIds.remove(c.id);
                            }
                          });
                        },
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                  title: Text(c.title),
                  subtitle: Text(
                    '${c.quantityLabel} · ${(c.claimedBy ?? '').trim().isEmpty ? '未认领' : '已认领'}',
                  ),
                ),
              Wrap(
                spacing: 4,
                children: <Widget>[
                  TextButton(
                    key: const ValueKey<String>('select-all-candidates-button'),
                    onPressed: _creating || _loadingRun || allSelected
                        ? null
                        : () {
                            setState(() {
                              _selectedIds.addAll(_candidates.map((c) => c.id));
                            });
                          },
                    child: const Text('全选'),
                  ),
                  TextButton(
                    key: const ValueKey<String>('clear-selection-button'),
                    onPressed: _creating || _loadingRun || _selectedIds.isEmpty
                        ? null
                        : () => setState(_selectedIds.clear),
                    child: const Text('清空选择'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey<String>('run-title-field'),
              controller: _titleController,
              enabled: !_creating,
              maxLength: 60,
              textInputAction: TextInputAction.done,
              decoration: const InputDecoration(
                labelText: '本次购物名称（可留空）',
                hintText: '例如：周六超市采购',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 4),
            FilledButton.icon(
              key: const ValueKey<String>('create-run-button'),
              onPressed: _busy ? null : _createRun,
              icon: _creating
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add_shopping_cart),
              label: Text(
                _creating
                    ? '正在新建购物清单…'
                    : selectedCount == 0
                    ? '新建本次购物清单（先勾选商品）'
                    : '用选中的 $selectedCount 件商品新建清单',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOpenRunSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      key: const ValueKey<String>('open-run-card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.folder_open_outlined, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '打开已有的本次购物清单',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '仅用于打开本人已创建且未完成的采购清单。家人共享的清单编号只能通过家庭视图查看授权摘要，不能打开本人编辑详情。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey<String>('run-id-field'),
              controller: _runIdController,
              enabled: !_loadingRun,
              textInputAction: TextInputAction.go,
              onSubmitted: (_) => _openFromInput(),
              decoration: const InputDecoration(
                labelText: '购物清单号',
                hintText: '例如 run-…',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            if (_loadingRun) ...<Widget>[
              const LinearProgressIndicator(),
              const SizedBox(height: 6),
              Text('正在打开购物清单…', style: theme.textTheme.bodySmall),
              const SizedBox(height: 8),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.tonalIcon(
                key: const ValueKey<String>('open-run-button'),
                onPressed: _loadingRun ? null : _openFromInput,
                icon: const Icon(Icons.login),
                label: const Text('打开清单'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
