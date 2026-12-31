import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'auto_record_guide_page.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../services/payment_inbox_service.dart';
import '../theme/tokens.dart';
import '../utils/duplicate_fingerprint.dart';
import '../utils/payment_association.dart';
import '../utils/payment_review_ui.dart';
import '../utils/reconcile_cards.dart';
import '../utils/reconcile_ignored_duplicates.dart';
import '../utils/reconcile_merge.dart';
import '../widgets/duplicate_merge_sheet.dart';
import '../widgets/payment_association_dialog.dart';
import '../widgets/txn_rule_preview_dialog.dart';
import 'txn_detail_page.dart';

/// 支付事件 resolve 的结果：取消由 null 表达；跳过与入账分别提示。
class _ResolvePaymentOutcome {
  const _ResolvePaymentOutcome.done(this.message) : skipped = false;
  const _ResolvePaymentOutcome.skipped()
    : message = '已跳过，本次未生成或改动流水',
      skipped = true;

  final String message;
  final bool skipped;
}

/// 今日待核对（v1.7）：服务端 needs_me / system_retrying + 本机发件箱合并展示。
///
/// 页面还展示「今日净消费」，并支持对每类条目直接处理：
/// - 待确认入账的支付事件：确认入账 / 补金额并入账 / 忽略（不记账）；
/// - 待确认账单：确认入账；
/// - 疑似重复：删除后到的那一笔（去重）/ 保留两笔（仅本机本次会话暂存）；
/// - 本机发件箱失败条目：重试同步；
/// - 其余条目：稍后处理（本机本次会话暂存）。
/// 所有真实写操作都调用服务端已有接口，成功后刷新；服务端没有的能力不会伪造成功。
///
/// 无参即可构造（`const ReconcilePage()`）；测试或嵌入时可注入 [state] / [client]。
class ReconcilePage extends StatefulWidget {
  final AppState? state;
  final LifeOsApiClient? client;

  const ReconcilePage({super.key, this.state, this.client});

  @override
  State<ReconcilePage> createState() => _ReconcilePageState();
}

class _ReconcilePageState extends State<ReconcilePage> {
  AppState? _state;
  late LifeOsApiClient _client;
  Listenable? _listenable;
  Map<String, dynamic>? _data;
  bool _loading = true;
  bool _hasLoadedSuccessfully = false;
  DateTime? _lastSyncedAt;
  String? _error;
  int _requestSeq = 0;

  /// 最近一次合并的结果（用于保留结果卡展示与一键撤销，避免最后一组处理完出现空白页）。
  DuplicateMergeResult? _lastMergeOutcome;
  bool _undoingMerge = false;

  /// 正在处理中的条目（防重复点击）。
  final Set<String> _busy = <String>{};
  String? _loadedMemberId;

  /// 正在「取消忽略」中的疑似重复指纹（防重复点击）。
  final Set<String> _unignoring = <String>{};

  /// 「稍后处理」：本机本次会话内不再提示。
  final Set<String> _snoozed = <String>{};

  /// 已通过服务端接口处理成功、正在等待列表刷新的条目（立即从列表隐藏）。
  final Set<String> _handled = <String>{};

  /// 历史导入积压批量入账防重复点击。
  bool _batchResolving = false;

  /// 待确认自动记账批量确认防重复点击。
  bool _confirmAllPendingBusy = false;

  /// 当前页面所属会话（会话代次 + 成员 + 服务入口）；变化即失效所有旧请求与旧画面数据。
  String _sessionKey = '';
  bool _sessionChangeCheckScheduled = false;

  String _currentSessionKey() {
    final s = _state;
    if (s == null) return '';
    return '${s.sessionIdentityKey}|${identical(s, widget.state) ? 'in' : 'out'}';
  }

  /// 每个会话重新取当前客户端：切换成员/服务入口后旧客户端（及旧密钥）作废。
  LifeOsApiClient _clientForSession() {
    final s = _state;
    if (s != null) return s.client;
    return widget.client ?? LifeOsApiClient(baseUrl: '', apiKey: '');
  }

  @override
  void initState() {
    super.initState();
    _state = widget.state ?? AppState.activeInstance;
    final s = _state;
    _sessionKey = _currentSessionKey();
    _client =
        widget.client ??
        _state?.client ??
        LifeOsApiClient(baseUrl: '', apiKey: '');
    if (s != null) {
      // 同时监听 AppState（服务端数据）与本机发件箱（入队/重试/失败）。
      _listenable = Listenable.merge(<Listenable>[s, s.outbox]);
      s.addListener(_onAppStateChanged);
      // 只有页面使用 state 自带客户端时才自动拉取服务端忽略指纹。
      // 显式注入 client（测试/嵌入）时不能拿 state 自带的另一个客户端发请求，
      // 否则会在测试结束或页面销毁后残留 20s 的请求超时定时器。
      if (widget.client == null) {
        unawaited(s.syncDuplicateIgnores());
      }
      // 仅接受属于当前成员、当前会话的有效缓存；旧成员快照绝不回显。
      final cached = s.reconcileSnapshotForCurrentMember;
      if (cached != null) {
        _data = cached;
        _loadedMemberId = s.currentMember?['id']?.toString() ?? 'anon';
        _lastSyncedAt = s.reconcileSnapshotAtForCurrentMember;
        _hasLoadedSuccessfully = true;
      }
    }
    _fetch(initial: true);
  }

  @override
  void dispose() {
    _state?.removeListener(_onAppStateChanged);
    super.dispose();
  }

  /// 切号/换成员/切服务入口：清空本页全部旧会话状态，让在途请求失效并重建当前会话请求。
  void _onAppStateChanged() {
    if (!mounted) return;
    final next = _currentSessionKey();
    if (next == _sessionKey) return;
    // 不在 build/布局阶段同步 setState，推迟到帧末执行。
    if (WidgetsBinding.instance.schedulerPhase != SchedulerPhase.idle) {
      if (_sessionChangeCheckScheduled) return;
      _sessionChangeCheckScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _sessionChangeCheckScheduled = false;
        if (mounted) _applySessionChangeIfNeeded();
      });
      return;
    }
    _applySessionChangeIfNeeded();
  }

  void _applySessionChangeIfNeeded() {
    if (!mounted) return;
    final next = _currentSessionKey();
    if (next == _sessionKey) return;
    setState(() {
      _sessionKey = next;
      // 让所有旧会话的在途请求回调（成功、异常、结束）全部失效。
      _requestSeq++;
      _data = null;
      _error = null;
      _lastSyncedAt = null;
      _hasLoadedSuccessfully = false;
      _loading = true;
      _loadedMemberId = null;
      _lastMergeOutcome = null;
      _undoingMerge = false;
      _busy.clear();
      _unignoring.clear();
      _snoozed.clear();
      _handled.clear();
      _batchResolving = false;
      _confirmAllPendingBusy = false;
      // 重建当前会话客户端（服务入口/密钥/成员已变化）。
      _client = _clientForSession();
    });
    // 新会话只展示属于当前成员的有效缓存（若有）。
    final cached = _state?.reconcileSnapshotForCurrentMember;
    if (cached != null && mounted) {
      setState(() {
        _data = cached;
        _loadedMemberId = _state?.currentMember?['id']?.toString() ?? 'anon';
        _lastSyncedAt = _state?.reconcileSnapshotAtForCurrentMember;
        _hasLoadedSuccessfully = true;
      });
    }
    unawaited(_fetch(initial: true));
  }

  Future<void> _fetch({
    bool initial = false,
    bool silent = false,
    bool tolerant = false,
  }) async {
    final seq = ++_requestSeq;
    // 请求发出前捕获成员、会话、请求序号与当前会话客户端。
    final s = _state;
    final sessionAtStart = _currentSessionKey();
    final memberAtStart = s?.currentMember?['id']?.toString() ?? '';
    final clientAtRequest = _client;
    bool stale() =>
        !mounted ||
        seq != _requestSeq ||
        sessionAtStart != _currentSessionKey() ||
        !identical(clientAtRequest, _client);
    if (!initial && !silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final res = await clientAtRequest.getReconcileToday();
      if (stale()) return;
      setState(() {
        _data = res;
        _loadedMemberId = memberAtStart;
        _lastSyncedAt = DateTime.now();
        _hasLoadedSuccessfully = true;
        _loading = false;
        _error = null;
        _handled.clear();
      });
    } on ApiException catch (e) {
      if (stale()) return;
      if (tolerant && _data != null) return;
      setState(() {
        _loading = false;
        _error = _reconcileErrorText(e);
      });
    } catch (_) {
      if (stale()) return;
      if (tolerant && _data != null) return;
      setState(() {
        _loading = false;
        _error = '加载失败，请检查网络后重试';
      });
    }
  }

  ReconcileMergeResult _merged(AppState? state) {
    return mergeReconcile(
      serverResponse: _data,
      outboxEntries: state?.outbox.entries ?? const [],
      currentMemberId: state?.currentMember?['id']?.toString(),
    );
  }

  /// v2.3 B1：统一数据源面板（本机 paymentReviews → 服务端事件/流水 → 发件箱）。
  ReconcileBoard _board(AppState? state, ReconcileMergeResult legacy) {
    final board = buildReconcileBoard(
      localReviews: state?.paymentReviews,
      serverResponse: _data,
      outboxEntries: state?.outbox.entries ?? const [],
      pendingTransactions: state?.transactions,
      currentMemberId: state?.currentMember?['id']?.toString(),
    );
    // 只有明确关联（同一流水/事件/source_id）才视为已被旧条目覆盖；
    // 同额不同 ID 不会命中，仍会作为独立卡片展示。
    final ids = <String>{};
    for (final it in <ReconcileItem>[...legacy.needsMe, ...legacy.retrying]) {
      ids.add(it.id);
      final sid = it.sourceId ?? '';
      if (sid.isNotEmpty) {
        ids.add(sid);
        ids.add('payment_event:$sid');
        ids.add('transaction:$sid');
      }
    }
    bool covered(ReconcileCard c) {
      // 与 _extraCard 最终落卡的条目 ID 保持完全一致：extra 卡会以
      // `transaction:<txnId>` / `payment_event:<eventId>` / `card.key` 渲染。
      // 旧列表已含同一 ID（含旧版响应只有 key=payment_event:1、无 source_id，
      // 由 reconcile_cards 从 key 补全出 eventId 的情况）时不能再渲染第二遍，
      // 否则 Widget Key 重复会破坏列表树。
      final extraId = c.txnId.isNotEmpty
          ? 'transaction:${c.txnId}'
          : (c.eventId.isNotEmpty ? 'payment_event:${c.eventId}' : c.key);
      if (ids.contains(extraId)) return true;
      if (c.txnId.isNotEmpty && ids.contains(c.txnId)) return true;
      if (c.eventId.isNotEmpty && ids.contains(c.eventId)) return true;
      // 其它服务端条目：统一卡 key 为 `server:<旧条目 id>`，旧列表已有同一 id 时不再重复展示。
      if (c.key.startsWith('server:') &&
          ids.contains(c.key.substring('server:'.length))) {
        return true;
      }
      return ids.contains(c.key);
    }

    final local = board.cards.where((c) => c.isLocal).toList(growable: false);
    final extra = board.cards
        .where((c) => !c.isLocal && !covered(c))
        .toList(growable: false);
    return ReconcileBoard(
      cards: <ReconcileCard>[...local, ...extra],
      retrying: board.retrying,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 兜底：若监听回调未覆盖到（例如构造时尚未挂载），发现会话变化时先清空再重建请求。
    if (_currentSessionKey() != _sessionKey) {
      if (!_sessionChangeCheckScheduled) {
        _sessionChangeCheckScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _sessionChangeCheckScheduled = false;
          if (mounted) _applySessionChangeIfNeeded();
        });
      }
      // 本帧仍按已清空后的状态渲染，绝不展示旧成员数据。
      if (_data != null && _loadedMemberId != _currentMemberId()) {
        _data = null;
        _lastSyncedAt = null;
        _hasLoadedSuccessfully = false;
        _lastMergeOutcome = null;
        _snoozed.clear();
        _handled.clear();
      }
    }
    final listenable = _listenable;
    if (listenable == null) {
      return _buildScaffold(context, _merged(_state));
    }
    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) => _buildScaffold(context, _merged(_state)),
    );
  }

  String _currentMemberId() =>
      _state?.currentMember?['id']?.toString() ?? 'anon';

  bool _hiddenItem(ReconcileItem item) {
    if (_snoozed.contains(item.id) || _handled.contains(item.id)) return true;
    final fp = item.fingerprint;
    if (fp != null &&
        fp.isNotEmpty &&
        (_state?.ignoredDuplicateFingerprints.contains(fp) ?? false)) {
      return true;
    }
    return false;
  }

  Widget _buildScaffold(BuildContext context, ReconcileMergeResult result) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final today = (() {
      final raw = _data?['date']?.toString() ?? '';
      if (raw.isNotEmpty) return raw;
      final now = DateTime.now();
      return '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    })();

    final needsMeAll = result.needsMe
        .where((e) => !_hiddenItem(e))
        .toList(growable: false);
    final retrying = result.retrying
        .where((e) => !_hiddenItem(e))
        .toList(growable: false);
    // v2.3 B1：本机通知卡永远先显示（不依赖服务端接口成败）；服务端返回后
    // 再把未被旧列表覆盖的事件/流水卡接在后面，避免同一流水重复成两张卡。
    final board = _board(_state, result);
    // 服务端已明确标记的疑似重复流水（服务端结论优先于本地 pending 状态）。
    final dupIds = _duplicateSuspectIds();
    final reconcileVerified = _data != null && _data!['items'] is List;
    final linkedTxnIds = <String>{};
    for (final c in board.cards) {
      if (c.txnId.isEmpty) continue;
      if (c.isLocal || c.bucket == kCardBucketEvent) linkedTxnIds.add(c.txnId);
    }
    // 待确认自动记账流水（当前成员、未删除、confirm_status == 'pending'）：
    // 今日角标、核对列表与批量名单共用同一成员快照与同一排重/核查结论。
    final curMemberId = _state?.currentMember?['id']?.toString().trim() ?? '';
    final pendingEntries = (_state?.transactions ?? const <Map<String, dynamic>>[])
        .where((tx) {
          if (tx['deleted_at'] != null || tx['is_deleted'] == true) return false;
          if ((tx['confirm_status'] ?? '').toString().trim() != 'pending') {
            return false;
          }
          final owner = (tx['owner_id'] ?? '').toString().trim();
          if (curMemberId.isNotEmpty && owner.isNotEmpty && owner != curMemberId) {
            return false;
          }
          final id = (tx['id'] ?? '').toString().trim();
          if (id.isEmpty) return false;
          final key = 'transaction:$id';
          return !_snoozed.contains(key) && !_handled.contains(key);
        })
        .map(
          (tx) => _classifyPendingBill(
            tx,
            duplicateIds: dupIds,
            linkedTxnIds: linkedTxnIds,
            reconcileVerified: reconcileVerified,
          ),
        )
        .toList(growable: false);
    final pendingTxIds = pendingEntries
        .map((e) => e.id)
        .where((id) => id.isNotEmpty)
        .toSet();
    final needsMe = needsMeAll
        .where((item) {
          if (item.reason == 'bill_pending') {
            final sid = _sidOf(item, 'transaction:');
            if (sid.isNotEmpty && pendingTxIds.contains(sid)) return false;
          }
          return true;
        })
        .toList(growable: false);
    final retryingCards = retrying;
    final localCards = board.cards
        .where((c) => c.isLocal)
        .toList(growable: false);
    final extraCards = board.cards
        .where((c) {
          if (c.isLocal) return false;
          if (c.txnId.isNotEmpty && pendingTxIds.contains(c.txnId)) return false;
          return true;
        })
        .toList(growable: false);
    // 已忽略的疑似重复：忽略只静音提醒，不删除账单，仍在这里保留取消入口。
    // 指纹匹配全部本机账单（而非仅当前重复分组），因为服务端重复规则比本机更宽，
    // 匹配不到账单的指纹也会列出，避免沉默的忽略记录永远无法恢复。
    final ignoredDups = _state == null
        ? const <IgnoredDuplicateEntry>[]
        : ignoredDuplicateEntries(
            _state!.transactions,
            _state!.ignoredDuplicateFingerprints,
            fallbackOwnerId: _state!.currentMember?['id']?.toString() ?? '',
          );
    final hasContent =
        localCards.isNotEmpty ||
        pendingEntries.isNotEmpty ||
        extraCards.isNotEmpty ||
        needsMe.isNotEmpty ||
        retryingCards.isNotEmpty ||
        ignoredDups.isNotEmpty ||
        _lastMergeOutcome != null;
    final totalPendingCount =
        localCards.length +
        pendingEntries.length +
        extraCards.length +
        needsMe.length;
    final isEmpty = !hasContent;

    final Widget body;
    if (_loading && !hasContent) {
      body = SizedBox(
        height: 380,
        child: Center(
          child: Column(
            key: const Key('reconcile_loading'),
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 14),
              Text(
                '正在核对账目…',
                style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    } else if (_error != null && !hasContent) {
      body = SizedBox(
        height: 380,
        child: Center(
          child: Column(
            key: const Key('reconcile_error'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.cloud_off_outlined,
                size: 56,
                color: cs.outlineVariant,
              ),
              const SizedBox(height: 12),
              Text('核对结果加载失败', style: tt.titleMedium),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('reconcile_retry_button'),
                onPressed: _loading ? null : () => _fetch(),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    } else {
      final syncTimeText = _lastSyncedAt != null
          ? '上次同步 ${_lastSyncedAt!.hour.toString().padLeft(2, '0')}:${_lastSyncedAt!.minute.toString().padLeft(2, '0')}'
          : '';
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _netCard(context, cs, tt, today),
          if (_loading)
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: LinearProgressIndicator(
                key: Key('reconcile_loading'),
                minHeight: 2,
              ),
            ),
          if (_error != null)
            Padding(
              key: const Key('reconcile_error'),
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  Icon(Icons.cloud_off_outlined, size: 16, color: cs.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      syncTimeText.isNotEmpty
                          ? '离线/刷新失败（$syncTimeText），当前显示已缓存与本机待核对'
                          : '服务端核对结果加载失败，本机待核对仍可处理',
                      style: tt.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const Key('reconcile_retry_button'),
                    onPressed: _loading ? null : () => _fetch(),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          if (_lastMergeOutcome != null && _lastMergeOutcome!.keptRow != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: DuplicateMergeOutcomeCard(
                title: (_lastMergeOutcome!.keptRow!['title'] ??
                        _lastMergeOutcome!.keptRow!['counterparty'] ??
                        _lastMergeOutcome!.keptRow!['note'] ??
                        '已保留账单')
                    .toString(),
                amount: (_lastMergeOutcome!.keptRow!['amount'] as num?)
                        ?.toDouble() ??
                    0,
                keptRow: _lastMergeOutcome!.keptRow!,
                undoBusy: _undoingMerge,
                onViewBill: () => _openKeptBill(_lastMergeOutcome!.keptRow!),
                onUndo: () => _undoLastMerge(_lastMergeOutcome!),
              ),
            ),
          if (_snoozed.isNotEmpty) _snoozedBanner(context, cs, tt),
          if (isEmpty && _hasLoadedSuccessfully && _error == null)
            _emptyState(context)
          else ...[
            Padding(
              padding: const EdgeInsets.only(top: 10, bottom: 2),
              child: Row(
                children: [
                  Icon(
                    Icons.today_outlined,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '核对日期 $today',
                    style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
                  ),
                  const Spacer(),
                  Text(
                    '下拉可刷新',
                    style: tt.labelSmall?.copyWith(color: cs.outline),
                  ),
                ],
              ),
            ),
            if (pendingEntries.isNotEmpty) ...[
              _buildPendingBillsSection(context, cs, tt, pendingEntries),
            ],
            if (localCards.isNotEmpty || extraCards.isNotEmpty) ...[
              _sectionHeader(
                context,
                key: const Key('reconcile_unified_header'),
                title: '待我核对',
                count: localCards.length + extraCards.length,
                color: cs.tertiary,
                subtitle: '本机通知与待确认流水 · 逐条核对后入账',
              ),
              for (final c in localCards) _localReviewCard(context, c),
              for (final c in extraCards) _extraCard(context, c),
            ],
            if (needsMe.isNotEmpty) ...[
              _sectionHeader(
                context,
                key: const Key('reconcile_needs_me_header'),
                title: '需要我处理',
                count: needsMe.length,
                color: cs.primary,
                subtitle: '核对并补全后，这些条目会自动消失',
              ),
              if (needsMe.any(
                (e) => e.reason == 'payment_pending' && e.hasAmount,
              ))
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    color: cs.secondaryContainer.withValues(alpha: 0.45),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.bolt_rounded,
                            size: 18,
                            color: cs.onSecondaryContainer,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '历史导入的明确金额支付事件可一键批量入账',
                              style: tt.bodySmall?.copyWith(
                                color: cs.onSecondaryContainer,
                              ),
                            ),
                          ),
                          FilledButton.tonal(
                            key: const Key('reconcile_batch_resolve_btn'),
                            onPressed: _batchResolving
                                ? null
                                : _onBatchResolveImportEvents,
                            child: Text(_batchResolving ? '入账中…' : '一键批量入账'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              for (final item in needsMe) _itemCard(context, item),
            ],
            if (retrying.isNotEmpty) ...[
              _sectionHeader(
                context,
                key: const Key('reconcile_retrying_header'),
                title: '系统重试中',
                count: retrying.length,
                color: cs.outline,
                subtitle: '本机待同步条目会在这里等待自动重试，无需重复操作',
              ),
              for (final item in retrying)
                _itemCard(context, item, retrying: true),
            ],
            if (ignoredDups.isNotEmpty) ...[
              _sectionHeader(
                context,
                key: const Key('reconcile_ignored_duplicates_header'),
                title: '已忽略的疑似重复',
                count: ignoredDups.length,
                color: cs.outline,
                subtitle: '已静音的重复提醒 · 忽略不会删除或合并账单，可随时取消忽略恢复提醒',
              ),
              _ignoredDuplicatesNote(cs, tt),
              for (final entry in ignoredDups)
                _ignoredDuplicateCard(context, cs, tt, entry),
            ],
          ],
        ],
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              totalPendingCount > 0 ? '待核对 $totalPendingCount' : '今日待核对',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              '全部日期',
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          if (_state != null)
            IconButton(
              tooltip: '自动记账健康',
              icon: const Icon(Icons.health_and_safety_outlined, size: 21),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => AutoRecordGuidePage(state: _state!),
                ),
              ),
            ),
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => _fetch(silent: true),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _fetch(silent: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            16,
            4,
            16,
            32 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [body],
        ),
      ),
    );
  }

  /// 今日净消费：消费 − 退款；还信用卡/内部划转与普通收入、红包不计入。
  Widget _netCard(
    BuildContext context,
    ColorScheme cs,
    TextTheme tt,
    String today,
  ) {
    final summary = summarizeDayConsumption(
      _state?.transactions ?? const <dynamic>[],
      beijingDate: today,
    );
    final net = summary.net;
    final netText = net < 0 ? '-¥${formatYuan(-net)}' : '¥${formatYuan(net)}';
    final subStyle = tt.labelSmall?.copyWith(color: cs.onSurfaceVariant);
    return Card(
      key: const Key('reconcile_net_card'),
      margin: const EdgeInsets.only(top: 10, bottom: 4),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.savings_outlined, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '今日净消费',
                    style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                Text('$today', style: subStyle),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      netText,
                      key: const Key('reconcile_net_amount'),
                      style: tt.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text('净消费 = 消费 − 退款', style: subStyle),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '今日支出 ¥${formatYuan(summary.expense)} − 退款 ¥${formatYuan(summary.refund)}',
              style: tt.labelMedium?.copyWith(color: cs.onSurface),
            ),
            const SizedBox(height: 4),
            Text(
              '仅统计今日已确认流水；还信用卡/内部划转（¥${formatYuan(summary.creditCardRepayment)}）'
              '与普通收入、红包不计入净消费',
              style: subStyle,
            ),
          ],
        ),
      ),
    );
  }

  Widget _snoozedBanner(BuildContext context, ColorScheme cs, TextTheme tt) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(Icons.snooze_outlined, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '已稍后处理 ${_snoozed.length} 项，本次会话内不再提示',
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          TextButton(
            key: const Key('reconcile_restore_snoozed'),
            onPressed: _restoreSnoozed,
            child: const Text('全部恢复'),
          ),
        ],
      ),
    );
  }

  Widget _emptyState(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return SizedBox(
      height: 380,
      child: Center(
        child: Column(
          key: const Key('reconcile_empty'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.55),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.fact_check_outlined,
                size: 48,
                color: cs.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '今天没有需要核对的账',
              style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '账目都核对清楚了，有新的待核对项会出现在这里',
              textAlign: TextAlign.center,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionHeader(
    BuildContext context, {
    required Key key,
    required String title,
    required int count,
    required Color color,
    required String subtitle,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      key: key,
      padding: const EdgeInsets.only(top: 14, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                title,
                style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  style: tt.labelSmall?.copyWith(
                    color: color,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Color _reasonColor(ColorScheme cs, ReconcileItem item) {
    if (item.isRetrying) return cs.outline;
    switch (item.reason) {
      case kReasonDuplicateSuspect:
      case kReasonNeedsAmount:
        return kWarning;
      case kReasonRecognitionFailed:
      case 'payment_failed':
      case 'retry_failed':
      case kReasonOutboxFailed:
        return kDanger;
      default:
        return cs.primary;
    }
  }

  String _hintFor(ReconcileItem item) {
    if (item.isRetrying) return '正在等待自动重试，无需手动操作';
    switch (item.reason) {
      case kReasonNeedsAmount:
        return '补全金额即可按当前方向入账，也可忽略不记账';
      case kReasonDuplicateSuspect:
        return '左右对比两笔来源，仅手动三选一：同一笔合并 / 另记一笔 / 忽略（绝不自动合并）';
      case kReasonNeedsCategory:
        return '需要选分类：请到收支页为这笔账选择分类';
      case kReasonRecognitionFailed:
      case 'ocr_failed':
        return '识别失败，请检查并手动补录';
      case 'payment_pending':
        return '确认后按当前方向记入流水；不是你的账可忽略不记账';
      case 'bill_pending':
        return '自动记账生成的待确认账单：确认入账，或稍后处理';
      case kReasonOutboxFailed:
        return '本机提交失败，可直接重试同步或前往待同步列表处理';
      default:
        if (item.source == 'server' && item.isNeedsMe) {
          return '暂不支持在此页直接处理，需在收支页核对';
        }
        return '核对并处理后刷新查看';
    }
  }

  /// 处理按钮：真实写操作走服务端接口；服务端暂无的能力只做本机暂存并如实说明。
  List<Widget> _actionsFor(BuildContext context, ReconcileItem item) {
    final cs = Theme.of(context).colorScheme;
    if (item.isRetrying) return const <Widget>[];
    final disabled = _busy.contains(item.id) || _handled.contains(item.id);
    final id = item.id;
    final btns = <Widget>[];

    Widget btn(
      String suffix,
      String label,
      VoidCallback onTap, {
      bool primary = false,
      bool danger = false,
    }) {
      final key = Key('reconcile_act_${suffix}_$id');
      final child = Text(label, maxLines: 1, overflow: TextOverflow.ellipsis);
      final onPressed = disabled ? null : onTap;
      if (danger) {
        return TextButton(
          key: key,
          onPressed: onPressed,
          style: TextButton.styleFrom(foregroundColor: cs.error),
          child: child,
        );
      }
      return primary
          ? FilledButton.tonal(key: key, onPressed: onPressed, child: child)
          : TextButton(key: key, onPressed: onPressed, child: child);
    }

    if (item.source == 'outbox') {
      btns.add(
        btn(
          'retry',
          '重试同步',
          () => _onRetryOutbox(context, item),
          primary: true,
        ),
      );
      btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
      return btns;
    }
    if (item.source != 'server') {
      btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
      return btns;
    }

    final isPayment =
        id.startsWith('payment_event:') ||
        item.reason == 'payment_pending' ||
        item.reason == kReasonNeedsAmount;
    final isTxn = id.startsWith('transaction:');
    if (isPayment) {
      final missingAmount =
          item.reason == kReasonNeedsAmount || !item.hasAmount;
      if (!missingAmount) {
        btns.add(
          btn(
            'confirm',
            '确认入账',
            () => _onConfirmPayment(context, item),
            primary: true,
          ),
        );
      }
      btns.add(
        btn(
          'amount',
          '补金额并入账',
          () => _onAmount(context, item),
          primary: missingAmount,
        ),
      );
      btns.add(btn('ignore', '忽略（不记账）', () => _onIgnorePayment(context, item)));
      btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
    } else if (isTxn) {
      if (item.reason == kReasonDuplicateSuspect) {
        final hasCandidates = item.candidates.length >= 2;
        final canMerge = hasCandidates && item.canMerge != false;
        // 共用确认面板：选择保留项后走 /api/ledger/merges，绝不回退到单笔 DELETE。
        btns.add(
          FilledButton.tonal(
            key: Key('reconcile_act_merge_$id'),
            onPressed: disabled ? null : () => _onMergeDuplicate(context, item),
            child: Text(canMerge ? '合并为 1 笔' : '核对详情', maxLines: 1),
          ),
        );
        btns.add(
          OutlinedButton(
            key: Key('reconcile_act_keep_$id'),
            onPressed: disabled ? null : () => _onKeepBoth(context, item),
            child: const Text('分别保留', maxLines: 1),
          ),
        );
        btns.add(
          btn(
            'ignore_dup',
            '稍后再看',
            () => _onIgnoreDuplicateNotice(item),
          ),
        );
      } else if (item.reason == 'bill_pending') {
        btns.add(
          btn(
            'confirm',
            '确认入账',
            () => _onConfirmBill(context, item),
            primary: true,
          ),
        );
        btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
      } else {
        btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
      }
    } else {
      btns.add(btn('snooze', '稍后处理', () => _snooze(item)));
    }
    return btns;
  }

  Widget _itemCard(
    BuildContext context,
    ReconcileItem item, {
    bool retrying = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final color = _reasonColor(cs, item);
    final titleStyle = tt.titleSmall?.copyWith(
      fontWeight: FontWeight.w600,
      color: retrying ? cs.onSurfaceVariant : cs.onSurface,
    );
    final hasAmount = item.hasAmount;
    // 「金额待补」只用于「需要我处理」里的服务端条目；
    // 系统重试中的条目（含本机发件箱 pending）和本机 failed 同步条目
    // 没有金额是正常的，不代表需要用户补金额，不显示该徽标。
    final showMissingAmount =
        !hasAmount && !retrying && item.source != 'outbox';
    final detail = item.detail?.trim() ?? '';
    final showDetail = detail.isNotEmpty && detail != item.title;
    final buttons = retrying ? const <Widget>[] : _actionsFor(context, item);
    final busy = _busy.contains(item.id);

    return Card(
      key: Key('reconcile_item_${item.id}'),
      margin: const EdgeInsets.only(bottom: kGapItem),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    item.title.isEmpty ? item.reasonLabel : item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
                ),
                const SizedBox(width: 10),
                if (hasAmount)
                  Text(
                    '¥${formatYuan(item.amount!)}',
                    style: tt.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: retrying ? cs.onSurfaceVariant : cs.onSurface,
                    ),
                  )
                else if (showMissingAmount)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: kWarning.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: kWarning.withValues(alpha: 0.35),
                      ),
                    ),
                    child: const Text(
                      '金额待补',
                      style: TextStyle(
                        color: kWarning,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            if (showDetail)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  detail,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: color.withValues(alpha: 0.3)),
                  ),
                  child: Text(
                    item.reasonLabel,
                    style: TextStyle(
                      color: color,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (item.source == 'outbox')
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '本机发件箱',
                      style: TextStyle(
                        color: cs.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
                if (item.date != null && item.date!.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.schedule,
                        size: 13,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        item.date!,
                        style: tt.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  retrying ? Icons.sync : Icons.info_outline,
                  size: 14,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    _hintFor(item),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            if (item.reason == kReasonDuplicateSuspect) ...[
              const SizedBox(height: 4),
              _buildDuplicateComparePanel(context, item),
            ],
            if (buttons.isNotEmpty) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 2,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (busy)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, right: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '处理中…',
                            style: tt.labelSmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ...buttons,
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 撞单对照面板：严格使用服务端返回的明确候选集合，绝不按金额在客户端猜测配对；
  /// 窄屏上下排列，宽屏并排对照。
  Widget _buildDuplicateComparePanel(BuildContext context, ReconcileItem item) {
    final cs = Theme.of(context).colorScheme;
    final candidates = item.candidates;

    if (candidates.length < 2) {
      return Container(
        key: Key('reconcile_dup_missing_candidates_${item.id}'),
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
        ),
        child: Text(
          item.mergeBlockedReason ??
              '服务端未返回明确的对照候选记录，暂不允许直接合并（可选择「分别保留」或「稍后再看」）。',
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      );
    }

    Widget candidateBox(Map<String, dynamic> c, int idx) {
      final title = (c['title'] ?? c['counterparty'] ?? c['note'] ?? '未命名账单')
          .toString();
      final amount = (c['amount'] as num?)?.toDouble();
      final occurred = (c['occurred_at'] ?? '').toString();
      final source = duplicateSourceLabel(c['source']);
      final scope =
          (c['is_shared'] == 1 || c['is_shared'] == true) ? '家庭' : '个人';
      final cat = (c['category'] ?? '').toString().trim();
      return Container(
        key: Key('reconcile_dup_cand_${item.id}_${c['id'] ?? idx}'),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$source · $scope',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              amount != null ? '¥${formatYuan(amount)}' : '金额待确认',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            if (occurred.isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(
                reconcileTimeText(occurred),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ],
            if (cat.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                '分类：$cat',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
      );
    }

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final narrow = constraints.maxWidth < 340 || candidates.length > 2;
        if (narrow) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < candidates.length; i++) ...[
                if (i > 0) const SizedBox(height: 6),
                candidateBox(candidates[i], i),
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: candidateBox(candidates[0], 0)),
            const SizedBox(width: 8),
            Expanded(child: candidateBox(candidates[1], 1)),
          ],
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 待确认自动记账分区（bill_pending）：来源/规则/置信度/候选、单笔/批量确认与撤销、「这不是账单」
  // ---------------------------------------------------------------------------

  String _pendingTxMetaLine(Map<String, dynamic> tx) {
    final src = categorySourceLabel(tx['category_source']);
    final note = (tx['note'] ?? '').toString();
    final ruleVer =
        RegExp(r'payment-rules-[\d.]+').firstMatch(note)?.group(0) ?? '';
    final confRaw = tx['category_confidence'];
    final double? conf = confRaw is num
        ? confRaw.toDouble()
        : (confRaw is String ? double.tryParse(confRaw.trim()) : null);
    final candRaw = tx['candidate_categories'];
    final candidates = candRaw is List
        ? candRaw
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
        : const <String>[];
    final parts = <String>[];
    if (src.isNotEmpty ||
        tx['source'] == 'auto_notification' ||
        tx['source'] == 'auto') {
      parts.add('来源 ${src.isNotEmpty ? src : '解析'}');
    }
    if (ruleVer.isNotEmpty) parts.add('规则 $ruleVer');
    if (conf != null && conf.isFinite) {
      parts.add('置信度 ${(conf.clamp(0.0, 1.0) * 100).round()}%');
    }
    if (candidates.isNotEmpty) parts.add('候选 ${candidates.join('/')}');
    return parts.join(' · ');
  }

  Set<String> _duplicateSuspectIds() {
    final out = <String>{};
    final items = _data?['items'];
    if (items is! List) return out;
    for (final raw in items) {
      if (raw is! Map) continue;
      if ((raw['kind'] ?? '').toString().trim() != 'duplicate_suspect') {
        continue;
      }
      final sid = (raw['source_id'] ?? '').toString().trim();
      if (sid.isNotEmpty) out.add(sid);
      final key = (raw['key'] ?? '').toString().trim();
      if (key.startsWith('transaction:')) {
        out.add(key.substring('transaction:'.length));
      }
    }
    return out;
  }

  _PendingBillEntry _classifyPendingBill(
    Map<String, dynamic> tx, {
    required Set<String> duplicateIds,
    required Set<String> linkedTxnIds,
    required bool reconcileVerified,
    String? ignoreBusyId,
  }) {
    final id = (tx['id'] ?? '').toString().trim();
    _PendingBillEntry make(_PendingBillState s, String reason) =>
        _PendingBillEntry(tx: tx, id: id, state: s, reason: reason);
    if (_busy.contains('transaction:$id') && id != ignoreBusyId) {
      return make(_PendingBillState.processing, '处理中，请稍候');
    }
    // 服务端的重复/冲突结论优先于本地 pending 状态。
    if (duplicateIds.contains(id)) {
      return make(_PendingBillState.duplicate, '疑似重复，先合并或分别保留');
    }
    final amt = (tx['amount'] as num?)?.toDouble();
    if (amt == null || !amt.isFinite || amt <= 0) {
      return make(_PendingBillState.missingAmount, '缺金额，先补录并复核');
    }
    final dir = (tx['type'] ?? '').toString().trim();
    if (dir != 'expense' && dir != 'income') {
      return make(_PendingBillState.missingDirection, '缺收支方向，先补录并复核');
    }
    if (linkedTxnIds.contains(id)) {
      return make(_PendingBillState.linked, '已关联通知/支付事件，在对应卡片处理');
    }
    if (!reconcileVerified) {
      return make(_PendingBillState.unverified, '尚未完成重复与冲突核查，暂不能批量确认');
    }
    return make(_PendingBillState.confirmable, '可确认');
  }

  Widget _buildPendingBillsSection(
    BuildContext context,
    ColorScheme cs,
    TextTheme tt,
    List<_PendingBillEntry> entries,
  ) {
    final confirmable = entries.where((e) => e.confirmable).toList();
    final skipped = entries.where((e) => !e.confirmable).toList();
    final confirmCents = confirmable.fold<int>(
      0,
      (sum, e) => sum + (((e.amount ?? 0) * 100).round()),
    );
    final skipCounts = <String, int>{};
    for (final e in skipped) {
      final label = e.reasonLabel;
      skipCounts[label] = (skipCounts[label] ?? 0) + 1;
    }
    final skipSummary = skipCounts.entries
        .map((kv) => '${kv.key} ${kv.value} 笔')
        .join('、');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          key: const Key('reconcile_pending_bills_header'),
          padding: const EdgeInsets.only(top: 14, bottom: 8),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '待确认自动记账',
                style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${entries.length}',
                  style: tt.labelSmall?.copyWith(
                    color: cs.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const Spacer(),
              if (confirmable.isNotEmpty)
                FilledButton.tonal(
                  key: const ValueKey('ledger-confirm-all-pending'),
                  onPressed: _confirmAllPendingBusy
                      ? null
                      : () => _onConfirmAllPendingTx(entries),
                  child: Text(
                    _confirmAllPendingBusy
                        ? '确认中…'
                        : '确认 ${confirmable.length} 笔',
                  ),
                ),
            ],
          ),
        ),
        if (confirmable.isNotEmpty)
          Container(
            key: const Key('ledger-pending-plan'),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '本次将确认 ${confirmable.length} 笔 · 合计 ¥${formatMoney(confirmCents / 100)}',
                  key: const Key('ledger-pending-plan-summary'),
                  style: tt.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                for (final e in confirmable)
                  Text(
                    '· ${e.title} ${e.directionIsIncome ? '+' : '-'}¥${formatMoney(e.amount ?? 0)}（${e.scopeLabel}）',
                    key: ValueKey('ledger-pending-plan-item-${e.id}'),
                    style: tt.labelSmall,
                  ),
                for (final e in skipped)
                  Text(
                    '跳过 ${e.title}：${e.reason}',
                    key: ValueKey('ledger-pending-plan-skip-${e.id}'),
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
              ],
            ),
          )
        else
          Padding(
            key: const Key('ledger-pending-no-confirmable'),
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '暂无可直接确认的流水'
              '${skipSummary.isNotEmpty ? '：$skipSummary' : ''}。请先补齐金额/方向、处理疑似重复，或稍后重试核查。',
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        for (final e in entries)
          _PendingBillCard(
            key: ValueKey('pending_bill_${e.id}'),
            entry: e,
            busy: _confirmAllPendingBusy || _busy.contains('transaction:${e.id}'),
            metaLine: _pendingTxMetaLine(e.tx),
            onConfirm: e.singleConfirmable ? () => _onConfirmPendingTx(e) : null,
            onSaveDraft: e.state == _PendingBillState.missingAmount ||
                    e.state == _PendingBillState.missingDirection
                ? (amount, direction, category) =>
                    _onSavePendingDraft(e, amount, direction, category)
                : null,
            onReject: e.singleConfirmable ||
                    e.state == _PendingBillState.duplicate
                ? () => _onRejectPendingTx(context, e.tx)
                : null,
            onSnooze: () {
              setState(() => _snoozed.add('transaction:${e.id}'));
              _snack('已忽略此次，本次会话不再提示（不屏蔽后续通知）');
            },
          ),
      ],
    );
  }

  /// 与 AppState 中已同步流水重新对齐：成员、会话、状态、版本与重复结论都要一致。
  Future<({bool ok, String reason, String? postVersion})> _tryConfirmPending(
    Map<String, dynamic> captured, {
    required String sessionAtStart,
    bool requireVerified = true,
  }) async {
    final st = _state;
    if (st == null) {
      return (ok: false, reason: '未连接账号', postVersion: null);
    }
    if (!mounted || _currentSessionKey() != sessionAtStart) {
      return (ok: false, reason: '已切换成员或服务，已停止提交', postVersion: null);
    }
    final id = (captured['id'] ?? '').toString().trim();
    if (id.isEmpty) {
      return (ok: false, reason: '缺少流水编号', postVersion: null);
    }
    Map<String, dynamic>? latest;
    for (final tx in st.transactions) {
      if ((tx['id'] ?? '').toString().trim() == id) {
        latest = tx;
        break;
      }
    }
    if (latest == null) {
      return (ok: false, reason: '记录已不存在，请刷新', postVersion: null);
    }
    final curMemberId = st.currentMember?['id']?.toString().trim() ?? '';
    final owner = (latest['owner_id'] ?? '').toString().trim();
    if (curMemberId.isNotEmpty && owner.isNotEmpty && owner != curMemberId) {
      return (ok: false, reason: '不属于当前成员，禁止提交', postVersion: null);
    }
    if (latest['deleted_at'] != null || latest['is_deleted'] == true) {
      return (ok: false, reason: '记录已删除，请刷新', postVersion: null);
    }
    if ((latest['confirm_status'] ?? '').toString().trim() != 'pending') {
      return (ok: false, reason: '状态已变化，请刷新', postVersion: null);
    }
    if (_versionToken(latest) != _versionToken(captured)) {
      return (ok: false, reason: '记录已被修改，请刷新后重试', postVersion: null);
    }
    final verdict = _classifyPendingBill(
      latest,
      duplicateIds: _duplicateSuspectIds(),
      linkedTxnIds: _linkedTxnIdsForConfirm(st),
      reconcileVerified: _data != null && _data!['items'] is List,
      ignoreBusyId: id,
    );
    if (!verdict.confirmable &&
        !(!requireVerified && verdict.state == _PendingBillState.unverified)) {
      return (ok: false, reason: verdict.reason, postVersion: null);
    }
    try {
      await st.confirmTransaction(latest);
    } catch (e) {
      return (ok: false, reason: '确认失败：$e', postVersion: null);
    }
    if (!mounted || _currentSessionKey() != sessionAtStart) {
      return (ok: true, reason: '响应到达前已切换会话', postVersion: null);
    }
    // 记录确认后的版本，撤销时只回退本次成功且未被再次修改的记录。
    Map<String, dynamic>? after;
    for (final tx in st.transactions) {
      if ((tx['id'] ?? '').toString().trim() == id) {
        after = tx;
        break;
      }
    }
    return (
      ok: true,
      reason: '',
      postVersion: after == null ? null : _versionToken(after),
    );
  }

  String _versionToken(Map<String, dynamic> tx) {
    final updated = (tx['updated_at'] ?? '').toString().trim();
    final version = (tx['version'] ?? '').toString().trim();
    return '${updated.isEmpty ? '-' : updated}#${version.isEmpty ? '-' : version}';
  }

  Set<String> _linkedTxnIdsForConfirm(AppState st) {
    final out = <String>{};
    for (final r in st.paymentReviews) {
      for (final k in const <String>[
        'txn_id',
        'transaction_id',
        'linked_txn_id',
      ]) {
        final v = (r[k] ?? '').toString().trim();
        if (v.isNotEmpty) out.add(v);
      }
    }
    return out;
  }

  Future<bool> _onSavePendingDraft(
    _PendingBillEntry entry,
    double amount,
    String direction,
    String category,
  ) async {
    final st = _state;
    if (st == null) return false;
    final sessionAtStart = _currentSessionKey();
    final id = entry.id;
    if (id.isEmpty || !mounted) return false;
    if (amount <= 0 || !amount.isFinite) return false;
    if (direction != 'expense' && direction != 'income') return false;
    setState(() => _busy.add('transaction:$id'));
    try {
      await st.saveTransaction(<String, dynamic>{
        'id': id,
        'amount': amount,
        'type': direction,
        if (category.trim().isNotEmpty) 'category': category.trim(),
        // 补录只补齐字段，不直接入账；仍需重新核对后再确认。
        'confirm_status': 'pending',
      });
      if (!mounted) return false;
      if (_currentSessionKey() != sessionAtStart) return false;
      setState(() => _busy.remove('transaction:$id'));
      _snack('已补录，正在重新核对；确认前不会计入正式账本');
      unawaited(_fetch(silent: true, tolerant: true));
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() => _busy.remove('transaction:$id'));
      _snack('补录失败，已保留输入：$e');
      return false;
    }
  }

  Future<void> _onConfirmPendingTx(_PendingBillEntry entry) async {
    final st = _state;
    if (st == null || !mounted) return;
    final id = entry.id;
    if (id.isEmpty) return;
    final keyId = 'transaction:$id';
    if (_busy.contains(keyId) || _confirmAllPendingBusy) return;
    final sessionAtStart = _currentSessionKey();
    setState(() => _busy.add(keyId));
    // 单独确认属于逐笔核对：服务端核查未完成时仍允许本人确认，但批量必须已核查。
    final outcome = await _tryConfirmPending(
      entry.tx,
      sessionAtStart: sessionAtStart,
      requireVerified: false,
    );
    if (!mounted) return;
    if (_currentSessionKey() != sessionAtStart) return;
    setState(() => _busy.remove(keyId));
    if (!outcome.ok) {
      _snack('未确认：${outcome.reason}');
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: const Text('已确认入账'),
        action: SnackBarAction(
          key: ValueKey('ledger-undo-confirm-$id'),
          label: '撤销',
          onPressed: () => _undoConfirmedIds(
            <String, String?>{id: outcome.postVersion},
            sessionAtStart: sessionAtStart,
          ),
        ),
      ),
    );
  }

  Future<void> _onConfirmAllPendingTx(List<_PendingBillEntry> entries) async {
    final st = _state;
    if (st == null || _confirmAllPendingBusy || !mounted) return;
    final targets = entries.where((e) => e.confirmable).toList(growable: false);
    if (targets.isEmpty) return;
    final skipped = entries.where((e) => !e.confirmable).toList(growable: false);
    final sessionAtStart = _currentSessionKey();
    setState(() => _confirmAllPendingBusy = true);
    final succeeded = <String, String?>{};
    final failedReasons = <String>[];
    var stoppedBySession = false;
    for (final e in targets) {
      if (!mounted) return;
      if (_currentSessionKey() != sessionAtStart) {
        stoppedBySession = true;
        break;
      }
      final outcome = await _tryConfirmPending(
        e.tx,
        sessionAtStart: sessionAtStart,
      );
      if (!mounted) return;
      if (_currentSessionKey() != sessionAtStart) {
        // 响应回来时已经切号：本次成功的结果只留给原成员登录后核对，不在新成员画面继续操作。
        if (outcome.ok) succeeded[e.id] = outcome.postVersion;
        stoppedBySession = true;
        break;
      }
      if (outcome.ok) {
        succeeded[e.id] = outcome.postVersion;
      } else {
        failedReasons.add('${e.title}：${outcome.reason}');
      }
    }
    if (!mounted || _currentSessionKey() != sessionAtStart) return;
    setState(() => _confirmAllPendingBusy = false);
    final parts = <String>['已确认 ${succeeded.length} 笔'];
    if (failedReasons.isNotEmpty) {
      parts.add('${failedReasons.length} 笔失败（${failedReasons.first}${failedReasons.length > 1 ? ' 等' : ''}）');
    }
    if (skipped.isNotEmpty) {
      final counts = <String, int>{};
      for (final e in skipped) {
        counts[e.reasonLabel] = (counts[e.reasonLabel] ?? 0) + 1;
      }
      parts.add(
        '跳过 ${skipped.length} 笔（${counts.entries.map((kv) => '${kv.key} ${kv.value}').join('、')}）',
      );
    }
    if (stoppedBySession) parts.add('已切换成员，剩余项停止提交');
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(parts.join(' · ')),
        action: succeeded.isEmpty
            ? null
            : SnackBarAction(
                key: const ValueKey('ledger-undo-confirm-all'),
                label: '撤销',
                onPressed: () => _undoConfirmedIds(
                  succeeded,
                  sessionAtStart: sessionAtStart,
                ),
              ),
      ),
    );
  }

  /// 只撤销本次成功且之后未被再次修改的记录（逐条校验成员、状态与版本）。
  Future<void> _undoConfirmedIds(
    Map<String, String?> postVersions, {
    required String sessionAtStart,
  }) async {
    final st = _state;
    if (st == null) return;
    if (!mounted || _currentSessionKey() != sessionAtStart) {
      return;
    }
    var reverted = 0;
    var skipped = 0;
    for (final entry in postVersions.entries) {
      if (!mounted || _currentSessionKey() != sessionAtStart) break;
      final id = entry.key;
      Map<String, dynamic>? latest;
      for (final tx in st.transactions) {
        if ((tx['id'] ?? '').toString().trim() == id) {
          latest = tx;
          break;
        }
      }
      if (latest == null) {
        skipped += 1;
        continue;
      }
      final curMemberId = st.currentMember?['id']?.toString().trim() ?? '';
      final owner = (latest['owner_id'] ?? '').toString().trim();
      if (curMemberId.isNotEmpty && owner.isNotEmpty && owner != curMemberId) {
        skipped += 1;
        continue;
      }
      if ((latest['confirm_status'] ?? '').toString().trim() != 'confirmed') {
        skipped += 1;
        continue;
      }
      final expected = entry.value;
      if (expected != null && expected != _versionToken(latest)) {
        // 他处或本机后续修改过：不覆盖。
        skipped += 1;
        continue;
      }
      try {
        await st.saveTransaction(<String, dynamic>{
          'id': id,
          'confirm_status': 'pending',
        });
        reverted += 1;
      } catch (_) {
        skipped += 1;
      }
    }
    if (!mounted) return;
    if (skipped == 0 && postVersions.length == 1) {
      _snack('已撤销确认，恢复为待核对');
    } else {
      _snack(
        skipped == 0
            ? '已撤销 $reverted 笔确认，恢复为待核对'
            : '已撤销 $reverted 笔，$skipped 笔因已修改或状态变化未撤销',
      );
    }
  }

  Future<void> _onRejectPendingTx(
    BuildContext context,
    Map<String, dynamic> tx,
  ) async {
    final st = _state;
    final id = (tx['id'] ?? '').toString().trim();
    if (st == null || id.isEmpty) return;
    final keyId = 'transaction:$id';
    if (_busy.contains(keyId)) return;
    final sourceHint = (tx['counterparty'] ?? tx['note'] ?? '该来源')
        .toString()
        .trim();
    final ok = await _confirmDialog(
      context,
      title: '标记为「这不是账单」？',
      message:
          '将移除当前待核对记录，并将「$sourceHint」加入屏蔽关键词，后续同类通知不再自动入账；已确认的正常账单不受影响。',
      confirmLabel: '确认标记',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy.add(keyId));
    try {
      await st.rejectTransactionAsBill(tx);
      if (!mounted) return;
      setState(() => _busy.remove(keyId));
      _snack('已移除原记录并屏蔽该来源关键词，正常账单不受影响');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy.remove(keyId));
      _snack('操作失败：$e');
    }
  }

  void _onIgnoreDuplicateNotice(ReconcileItem item) {
    setState(() => _snoozed.add(item.id));
    _snack('已忽略本次撞单提醒：未合并、未删除也未新增任何账单');
  }

  // ---------------------------------------------------------------------------
  // v2.3 B1/B2：统一卡片（本机人工核对通知 + 仅存在于统一源的流水/事件）
  // ---------------------------------------------------------------------------

  Widget _reviewReasonChips(
    BuildContext context,
    List<String> labels, {
    required Color color,
  }) {
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        for (final l in labels)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: color.withValues(alpha: 0.3)),
            ),
            child: Text(
              l,
              style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
    );
  }

  /// 本机人工核对通知卡：保留来源/原因/账户标识；点「核对入账」打开确认面板，
  /// 填/改金额、方向、类型（消费/收入 ↔ 内部互转）、分类后才能入账。
  Widget _localReviewCard(BuildContext context, ReconcileCard card) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final id = card.reviewId;
    final busy = _busy.contains('review:$id');
    final kind = card.kindHint == 'transfer' ? 'transfer' : 'payment';
    final effect = paymentReviewEffectText(
      card.direction == 'expense' || card.direction == 'income'
          ? card.direction
          : null,
      kind,
    );
    final srcParts = <String>[
      if (card.sourceLabel.isNotEmpty) card.sourceLabel,
      if (card.accountLabel.isNotEmpty) card.accountLabel,
    ];
    final timeText = card.occurredAt.isEmpty
        ? ''
        : reconcileTimeText(card.occurredAt);
    return Card(
      key: Key('reconcile_local_$id'),
      margin: const EdgeInsets.only(bottom: kGapItem),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    card.title.isEmpty ? '待核对通知' : card.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                if (card.hasAmount)
                  Text(
                    '¥${formatMoney(card.amount!)}',
                    style: tt.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: kWarning.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: kWarning.withValues(alpha: 0.35),
                      ),
                    ),
                    child: const Text(
                      '金额待补',
                      style: TextStyle(
                        color: kWarning,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
            if (card.detail.isNotEmpty && card.detail != card.title)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  card.detail,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _reviewReasonChips(
                  context,
                  card.reasonLabels,
                  color: cs.tertiary,
                ),
                if (timeText.isNotEmpty)
                  Text(
                    timeText,
                    key: Key('reconcile_local_time_$id'),
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
              ],
            ),
            if (srcParts.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '来源：${srcParts.join(' · ')}',
                  key: Key('reconcile_local_source_$id'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline, size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '核对后：$effect',
                    key: Key('reconcile_local_effect_$id'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 2,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.tonal(
                  key: Key('reconcile_review_process_$id'),
                  onPressed: busy
                      ? null
                      : () => _openReviewSheet(context, card),
                  child: const Text('核对入账'),
                ),
                TextButton(
                  key: Key('reconcile_review_ignore_$id'),
                  onPressed: busy
                      ? null
                      : () => _confirmIgnoreReview(context, card),
                  style: TextButton.styleFrom(foregroundColor: cs.error),
                  child: const Text('忽略（不记账）'),
                ),
                if (busy)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '处理中…',
                          style: tt.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 仅存在于统一源（未被服务端 reconcile 旧列表覆盖）的流水/事件卡：
  /// 复用原来针对 payment_event / transaction 的处理按钮与接口。
  Widget _extraCard(BuildContext context, ReconcileCard card) {
    final id = card.txnId.isNotEmpty
        ? 'transaction:${card.txnId}'
        : (card.eventId.isNotEmpty
              ? 'payment_event:${card.eventId}'
              : card.key);
    final sid = card.txnId.isNotEmpty ? card.txnId : card.eventId;
    final reason = card.reason.isEmpty ? 'payment_pending' : card.reason;
    final item = ReconcileItem(
      id: id,
      source: 'server',
      title: card.title.isEmpty ? card.reasonLabel : card.title,
      amount: card.amount,
      date: card.date,
      reason: reason,
      status: kReconcileNeedsMe,
      detail: card.detail.isEmpty ? null : card.detail,
      sourceId: sid.isEmpty ? null : sid,
    );
    return _itemCard(context, item);
  }

  Future<void> _openReviewSheet(
    BuildContext context,
    ReconcileCard card,
  ) async {
    final st = _state;
    if (st == null) {
      _snack('未连接账本状态，无法确认入账，请返回记账页后重试');
      return;
    }
    final id = card.reviewId;
    final busyId = 'review:$id';
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetCtx) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: _PaymentReviewSheet(
          card: card,
          onSubmit: (data) async {
            await st.resolvePaymentReview(
              id,
              amount: data.amountCents / 100,
              type: data.direction,
              kind: data.kind,
              category: data.category,
              occurredAt: data.occurredAt,
              categorySource: 'user',
            );
          },
          onLearnRule: (data) async {
            // 另选「以后同类也这样分」：入账成功后先预览再保存本人规则。
            await previewAndSaveTxnRule(
              context,
              state: st,
              counterparty: card.review?['counterparty']?.toString(),
              merchant: card.review?['merchant']?.toString(),
              note: buildPaymentReviewParseText(
                card.review ?? const <String, dynamic>{},
              ),
              category: data.category,
            );
          },
          onDone: () {
            if (!mounted) return;
            _snack('已入账');
          },
        ),
      ),
    );
    if (!mounted) return;
    // 处理成功（或状态被别处改掉）后统一刷新本页与全局状态；失败时表单仍在弹层内保留。
    if (!st.paymentReviews.any(
          (r) => (r['review_id'] ?? '').toString() == id,
        ) &&
        !_busy.contains(busyId)) {
      setState(() {});
      unawaited(_fetch(silent: true, tolerant: true));
      unawaited(st.refreshReconcileLight());
    }
  }

  Future<void> _confirmIgnoreReview(
    BuildContext context,
    ReconcileCard card,
  ) async {
    final st = _state;
    if (st == null) {
      _snack('未连接账本状态，无法忽略，请返回记账页后重试');
      return;
    }
    final ok = await _confirmDialog(
      context,
      title: '忽略这笔待核对？',
      message: paymentReviewIgnoreImpact(kind: card.kindHint),
      confirmLabel: '确认忽略',
      danger: true,
    );
    if (ok != true) return;
    final id = card.reviewId;
    final busyId = 'review:$id';
    if (_busy.contains(busyId)) return;
    setState(() => _busy.add(busyId));
    String msg = '已忽略';
    var success = false;
    try {
      await st.dismissPaymentReview(id);
      success = true;
      msg = '已忽略（不记账）';
    } on ApiException catch (e) {
      msg = _actionErrorText(e);
    } catch (_) {
      msg = '忽略失败，请稍后重试';
    }
    if (!mounted) return;
    setState(() => _busy.remove(busyId));
    _snack(success ? msg : '忽略失败：$msg');
    if (success) {
      unawaited(_fetch(silent: true, tolerant: true));
      unawaited(st.refreshReconcileLight());
    }
  }

  // ---------------------------------------------------------------------------
  // 动作：确认/弹窗/调用/反馈
  // ---------------------------------------------------------------------------

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  String _sidOf(ReconcileItem item, String prefix) {
    final sid = (item.sourceId ?? '').trim();
    if (sid.isNotEmpty) return sid;
    return item.id.startsWith(prefix) ? item.id.substring(prefix.length) : '';
  }

  Future<bool> _confirmDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String confirmLabel,
    bool danger = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(message)),
          actions: [
            TextButton(
              key: const Key('reconcile_dialog_cancel'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('reconcile_dialog_confirm'),
              style: danger
                  ? FilledButton.styleFrom(
                      backgroundColor: cs.error,
                      foregroundColor: cs.onError,
                    )
                  : null,
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(confirmLabel),
            ),
          ],
        );
      },
    );
    return ok == true;
  }

  Future<int?> _amountDialog(BuildContext context, ReconcileItem item) {
    // 控制器由弹窗自己的 State 持有，随路由真正卸载时再释放；否则退场
    // 动画期间 TextField 仍会用到已 dispose 的 controller。
    return showDialog<int>(
      context: context,
      builder: (ctx) => _ReconcileAmountDialog(item: item),
    );
  }

  Future<void> _onConfirmPayment(
    BuildContext context,
    ReconcileItem item,
  ) async {
    if (_busy.contains(item.id)) return;
    final sid = _sidOf(item, 'payment_event:');
    if (sid.isEmpty) {
      _snack('缺少支付事件编号，无法确认入账');
      return;
    }
    final amountHint = item.hasAmount ? '按 ¥${formatYuan(item.amount!)} ' : '';
    final ok = await _confirmDialog(
      context,
      title: '确认入账',
      message: '将「${item.title}」$amountHint按该笔当前方向记入流水，确认吗？',
      confirmLabel: '确认入账',
    );
    if (!ok || !mounted) return;
    await _runResolvePayment(item, success: '已确认入账');
  }

  Future<void> _onAmount(BuildContext context, ReconcileItem item) async {
    if (_busy.contains(item.id)) return;
    final sid = _sidOf(item, 'payment_event:');
    if (sid.isEmpty) {
      _snack('缺少支付事件编号，无法补金额');
      return;
    }
    final cents = await _amountDialog(context, item);
    if (cents == null || !mounted) return;
    await _runResolvePayment(
      item,
      amountCents: cents,
      success: '已补金额并入账：¥${formatYuan(cents / 100)}',
    );
  }

  /// 支付事件 resolve（确认入账/补金额）统一入口：409 关联候选/冲突时弹窗让用户
  /// 明确选择并带 association 重试；取消则不标记已处理、不刷新、不写库。
  Future<void> _runResolvePayment(
    ReconcileItem item, {
    int? amountCents,
    required String success,
  }) async {
    if (_busy.contains(item.id)) return;
    setState(() => _busy.add(item.id));
    try {
      final outcome = await _resolvePaymentWithAssociation(
        item,
        amountCents: amountCents,
        fallbackSuccess: success,
      );
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      if (outcome == null) return; // 用户取消：不写入
      if (outcome.skipped) {
        _snack(outcome.message);
        return;
      }
      setState(() => _handled.add(item.id));
      _snack(outcome.message);
      await _fetch(silent: true, tolerant: true);
      final st = _state;
      if (st != null &&
          st.isConfigured &&
          (widget.client == null || widget.state != null)) {
        unawaited(st.syncAll());
        unawaited(st.refreshReconcileLight());
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack(_actionErrorText(e));
      if (e.statusCode == 409 || e.statusCode == 404 || e.statusCode == 400) {
        await _fetch(silent: true, tolerant: true);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack('处理失败，请检查网络后重试');
    }
  }

  Future<_ResolvePaymentOutcome?> _resolvePaymentWithAssociation(
    ReconcileItem item, {
    int? amountCents,
    required String fallbackSuccess,
  }) async {
    final sid = _sidOf(item, 'payment_event:');
    Map<String, dynamic>? association;
    PaymentAssociationIssue? previousIssue;
    while (true) {
      try {
        await _client.resolvePaymentEvent(
          sid,
          amountCents: amountCents,
          association: association,
        );
        final action = association?['action'];
        final amountText = amountCents == null
            ? ''
            : '已补金额并入账：¥${formatYuan(amountCents / 100)}';
        if (action == 'skip') {
          return const _ResolvePaymentOutcome.skipped();
        }
        if (action == 'link') {
          return _ResolvePaymentOutcome.done(
            amountCents == null
                ? '已关联到所选流水并入账'
                : '$amountText（已关联所选流水）',
          );
        }
        if (action == 'new') {
          return _ResolvePaymentOutcome.done(
            amountCents == null ? '已新建流水并入账' : '$amountText（已新建流水）',
          );
        }
        return _ResolvePaymentOutcome.done(fallbackSuccess);
      } on ApiException catch (e) {
        final issue = PaymentAssociationIssue.tryParse(
          code: e.code,
          message: e.message,
          body: e.body,
        );
        if (issue == null || e.statusCode != 409) rethrow;
        if (!mounted) return null;
        final merged = issue.withCandidates(
          previousIssue?.candidates ?? const [],
        );
        final choice = await showPaymentAssociationDialog(context, issue: merged);
        if (choice == null || !mounted) return null;
        previousIssue = merged;
        association = choice.toJson();
      }
    }
  }

  Future<void> _onIgnorePayment(
    BuildContext context,
    ReconcileItem item,
  ) async {
    if (_busy.contains(item.id)) return;
    final sid = _sidOf(item, 'payment_event:');
    if (sid.isEmpty) {
      _snack('缺少支付事件编号，无法忽略');
      return;
    }
    final ok = await _confirmDialog(
      context,
      title: '忽略（不记账）',
      message: '忽略后「${item.title}」不会记入收支，也不会生成流水；之后仍可在支付收件箱里查看。',
      confirmLabel: '忽略不记账',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _runAction(item, () async {
      await _client.ignorePaymentEvent(sid);
    }, success: '已忽略，不记入收支');
  }

  Future<void> _onConfirmBill(BuildContext context, ReconcileItem item) async {
    if (_busy.contains(item.id)) return;
    final sid = _sidOf(item, 'transaction:');
    if (sid.isEmpty) {
      _snack('缺少账单编号，无法确认入账');
      return;
    }
    final amountHint = item.hasAmount ? '（¥${formatYuan(item.amount!)}）' : '';
    final ok = await _confirmDialog(
      context,
      title: '确认入账',
      message: '确认「${item.title}」$amountHint为有效账单？确认后会计入今日收支统计。',
      confirmLabel: '确认入账',
    );
    if (!ok || !mounted) return;
    await _runAction(item, () async {
      await _client.confirmPendingTransaction(sid);
    }, success: '已确认入账');
  }

  Future<void> _onMergeDuplicate(
    BuildContext context,
    ReconcileItem item,
  ) async {
    if (_busy.contains(item.id)) return;
    final result = await showDuplicateMergeSheet(
      context,
      candidates: item.candidates,
      client: _client,
      serverCanMerge: item.canMerge,
      serverBlockedReason: item.mergeBlockedReason,
      sameAmountDiffMerchant: item.sameAmountDiffMerchant,
      onKeepBoth: () => _onKeepBoth(context, item),
      onSnooze: () => _onIgnoreDuplicateNotice(item),
    );
    if (!mounted || result == null) return;
    if (result.action == DuplicateMergeAction.merged) {
      setState(() {
        _handled.add(item.id);
        _lastMergeOutcome = result;
      });
      final title = (result.keptRow?['title'] ??
              result.keptRow?['counterparty'] ??
              result.keptRow?['note'] ??
              item.title)
          .toString();
      final amt = (result.keptRow?['amount'] as num?)?.toDouble() ??
          (item.amount ?? 0);
      _snack('已合并，保留 $title ¥${formatYuan(amt)}');
      await _fetch(silent: true, tolerant: true);
      final st = _state;
      if (st != null &&
          st.isConfigured &&
          (widget.client == null || widget.state != null)) {
        unawaited(st.syncAll());
        unawaited(st.refreshReconcileLight());
      }
    }
  }

  Future<void> _undoLastMerge(DuplicateMergeResult outcome) async {
    if (_undoingMerge || outcome.removedIds.isEmpty) return;
    setState(() => _undoingMerge = true);
    try {
      for (final id in outcome.removedIds) {
        await _client.restoreLedgerRow(id);
      }
      if (!mounted) return;
      setState(() {
        _undoingMerge = false;
        _lastMergeOutcome = null;
      });
      _snack('已撤销合并，两条账单已恢复');
      await _fetch(silent: true, tolerant: true);
      final st = _state;
      if (st != null &&
          st.isConfigured &&
          (widget.client == null || widget.state != null)) {
        unawaited(st.syncAll());
        unawaited(st.refreshReconcileLight());
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _undoingMerge = false);
      _snack('撤销失败：${_actionErrorText(e)}');
    } catch (_) {
      if (!mounted) return;
      setState(() => _undoingMerge = false);
      _snack('撤销失败，请检查网络后重试');
    }
  }

  void _openKeptBill(Map<String, dynamic> keptRow) {
    final st = _state;
    Map<String, dynamic> target = keptRow;
    final id = keptRow['id']?.toString() ?? '';
    if (st != null && id.isNotEmpty) {
      for (final tx in st.transactions) {
        if (tx['id']?.toString() == id) {
          target = tx;
          break;
        }
      }
    }
    Navigator.push<void>(
      context,
      MaterialPageRoute<void>(
        builder: (_) => TxnDetailPage(transaction: target, state: st),
      ),
    );
  }

  String? _resolveDuplicateFingerprint(ReconcileItem item) {
    final direct = item.fingerprint?.trim();
    if (direct != null && direct.isNotEmpty) return direct;
    final state = _state;
    final sid = item.sourceId?.trim() ?? '';
    if (state != null && sid.isNotEmpty) {
      final ownerId = state.currentMember?['id']?.toString() ?? '';
      for (final raw in state.transactions) {
        if (raw is Map<String, dynamic> && raw['id']?.toString() == sid) {
          return duplicateContentFingerprintOfTx(raw, fallbackOwnerId: ownerId);
        }
      }
    }
    return null;
  }

  /// v2.5.15：持久化忽略疑似重复账单内容指纹到服务端（所有入口/换设备共享）。
  Future<void> _onKeepBoth(BuildContext context, ReconcileItem item) async {
    if (_busy.contains(item.id)) return;
    final fp = _resolveDuplicateFingerprint(item);
    setState(() {
      _snoozed.add(item.id);
    });
    if (fp != null && fp.isNotEmpty) {
      if (_state != null) {
        await _state!.ignoreDuplicateFingerprints(<String>[fp]);
      } else {
        try {
          await _client.addDuplicateIgnores(<String>[fp]);
        } catch (_) {}
      }
      _snack('已标记保留两笔，服务端已同步永久忽略此重复提醒');
    } else {
      // 无法解析内容指纹（如响应缺 fingerprint 且本机没有对应流水）时，
      // 不能谎报已同步服务端：只在本次会话本机暂存，可随时“全部恢复”。
      _snack('已在本机标记保留两笔，本次会话内不再提示');
    }
  }

  Future<void> _onBatchResolveImportEvents() async {
    if (_batchResolving) return;
    setState(() => _batchResolving = true);
    try {
      final res = _state != null
          ? await _state!.batchResolveImportPaymentEvents(source: 'csv')
          : await _client.batchResolvePaymentEvents(source: 'csv');
      final resolved = (res['resolved'] as num?)?.toInt() ?? 0;
      final remaining = (res['remaining_pending'] as num?)?.toInt() ?? 0;
      await _fetch(silent: true, tolerant: true);
      if (mounted) {
        _snack(
          resolved > 0
              ? '已批量入账 $resolved 条历史导入事件${remaining > 0 ? '，剩余 $remaining 条需手动核对' : ''}'
              : '没有可批量入账的历史导入事件',
        );
      }
    } catch (e) {
      if (mounted) _snack('批量入账失败：$e');
    } finally {
      if (mounted) setState(() => _batchResolving = false);
    }
  }

  Future<void> _onRetryOutbox(BuildContext context, ReconcileItem item) async {
    final state = _state;
    if (state == null) {
      _snack('本机离线队列不可用，请稍后重试');
      return;
    }
    await _runAction(item, () async {
      await state.outbox.retryFailed();
    }, success: '已重新提交本机待同步条目');
  }

  void _snooze(ReconcileItem item) {
    if (_busy.contains(item.id)) return;
    setState(() => _snoozed.add(item.id));
    _snack('已稍后处理，本次会话内不再提示');
  }

  void _restoreSnoozed() {
    setState(() => _snoozed.clear());
    _snack('已恢复稍后处理的条目');
  }

  Future<void> _runAction(
    ReconcileItem item,
    Future<void> Function() call, {
    required String success,
  }) async {
    if (_busy.contains(item.id)) return;
    setState(() => _busy.add(item.id));
    try {
      await call();
      if (!mounted) return;
      setState(() {
        _busy.remove(item.id);
        _handled.add(item.id);
      });
      _snack(success);
      await _fetch(silent: true, tolerant: true);
      final st = _state;
      if (st != null &&
          st.isConfigured &&
          (widget.client == null || widget.state != null)) {
        unawaited(st.syncAll());
        unawaited(st.refreshReconcileLight());
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack(_actionErrorText(e));
      if (e.statusCode == 409 || e.statusCode == 404 || e.statusCode == 400) {
        await _fetch(silent: true, tolerant: true);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack('处理失败，请检查网络后重试');
    }
  }

  /// 已忽略疑似重复的说明：忽略仅静音提醒，不删除/合并原账单。
  Widget _ignoredDuplicatesNote(ColorScheme cs, TextTheme tt) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.info_outline,
              size: 15,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '忽略只是不再提醒这对疑似重复，不会删除或合并任何一笔账单。'
              '若确认是两笔真实消费，或想重新决定，可点「取消忽略」恢复提醒。',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _ignoredDuplicateCard(
    BuildContext context,
    ColorScheme cs,
    TextTheme tt,
    IgnoredDuplicateEntry entry,
  ) {
    final busy = _unignoring.contains(entry.fingerprint);
    final amount = entry.amount;
    final occurredAt = entry.occurredAt;
    return Card(
      key: ValueKey('reconcile_ignored_${entry.fingerprint}'),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              entry.title,
              style: tt.bodyLarge?.copyWith(color: cs.onSurface),
            ),
            if (amount != null || occurredAt.isNotEmpty) ...[
              const SizedBox(height: 2),
              Wrap(
                spacing: 10,
                runSpacing: 2,
                children: [
                  if (amount != null)
                    Text(
                      '¥${formatYuan(amount)}',
                      style: tt.titleSmall?.copyWith(color: cs.onSurface),
                    ),
                  if (occurredAt.isNotEmpty)
                    Text(
                      '发生时间 $occurredAt',
                      style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 4),
            Text(
              entry.hasTransaction
                  ? '这条疑似重复提醒已静音：之前选择了保留两笔，两条账单都还在，没有删除或合并。'
                  : '这条已忽略记录的对应账单当前不在本机列表中，可能已删除或尚未同步；取消忽略只会恢复服务端提醒。',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: ValueKey('reconcile_unignore_${entry.fingerprint}'),
                onPressed: busy ? null : () => _onCancelIgnore(entry),
                icon: busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.undo_rounded, size: 18),
                label: Text(busy ? '取消中…' : '取消忽略'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 取消忽略：服务端成功后才更新本机忽略集合；失败保持原状并提示。
  Future<void> _onCancelIgnore(IgnoredDuplicateEntry entry) async {
    final fp = entry.fingerprint;
    if (_unignoring.contains(fp)) return;
    final state = _state;
    if (state == null) {
      _snack('取消忽略失败：未连接账本状态，请重启应用后重试');
      return;
    }
    setState(() => _unignoring.add(fp));
    try {
      await state.unignoreDuplicateFingerprints(<String>[fp]);
      if (!mounted) return;
      setState(() {
        _unignoring.remove(fp);
        final txId = entry.transactionId;
        if (txId.isNotEmpty) {
          // 之前「保留两笔」可能把这条记在本次会话的暂存隐藏里，一并清掉。
          _snoozed.remove('transaction:$txId');
          _handled.remove('transaction:$txId');
        }
      });
      _snack('已取消忽略，疑似重复提醒已恢复');
      // 静默刷新服务端列表，恢复出的条目会重新回到待核对区域。
      unawaited(_fetch(silent: true, tolerant: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _unignoring.remove(fp));
      _snack('取消忽略失败：${_cancelIgnoreErrorText(e)}');
    }
  }

  String _cancelIgnoreErrorText(Object error) {
    if (error is ApiException) return _actionErrorText(error);
    final raw = error is StateError ? error.message : error.toString();
    final msg = raw.replaceFirst('Bad state: ', '').trim();
    return msg.isEmpty ? '请检查网络后重试' : msg;
  }

  String _actionErrorText(ApiException e) {
    switch (e.code) {
      case 'version_conflict':
        return '该条目已被更新，已为你刷新，请重试';
      case 'event_ignored':
        return '该支付事件已被忽略，已刷新列表';
      case 'already_resolved':
        return '该条目已处理过，已刷新列表';
      case 'amount_required':
        return '该笔缺少金额，请先补金额';
      case 'invalid_amount':
        return '金额格式不正确，请输入大于 0 且最多两位小数的金额';
      case 'forbidden':
        return '没有权限处理该条目（仅记录人可确认或删除）';
      case 'not_found':
        return '条目不存在或已被删除，已刷新列表';
    }
    final msg = e.message.trim();
    if (msg.isNotEmpty && msg != (e.code ?? '')) return msg;
    return '处理失败（${e.statusCode}），请稍后重试';
  }
}

String _reconcileErrorText(ApiException e) {
  final msg = e.message.trim();
  if (e.statusCode == 401 || e.statusCode == 403) {
    return '没有权限查看待核对数据，请检查登录状态';
  }
  if (msg.isNotEmpty && msg != (e.code ?? '')) return msg;
  return '服务暂不可用（${e.statusCode}），请稍后重试';
}

/// 金额千分位 + 两位小数（纯函数，供本页与测试使用）。
String formatYuan(num value) {
  final v = value.toDouble();
  final neg = v < -0.004999;
  final fixed = v.abs().toStringAsFixed(2);
  final parts = fixed.split('.');
  final intPart = parts.first;
  final buf = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
    buf.write(intPart[i]);
  }
  final decimals = parts.length > 1 ? parts[1] : '00';
  return '${neg ? '-' : ''}${buf.toString()}.$decimals';
}

/// 「补金额并入账」弹窗：由自己的 State 持有并释放 TextEditingController，
/// 避免在路由退场动画期间 controller 已被外层 dispose 而抛
/// “A TextEditingController was used after being disposed”。
class _ReconcileAmountDialog extends StatefulWidget {
  final ReconcileItem item;

  const _ReconcileAmountDialog({required this.item});

  @override
  State<_ReconcileAmountDialog> createState() => _ReconcileAmountDialogState();
}

class _ReconcileAmountDialogState extends State<_ReconcileAmountDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _errorText;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final cents = parseYuanToCents(_controller.text);
    if (cents == null) {
      setState(() => _errorText = '请输入大于 0 的金额，最多两位小数');
      return;
    }
    Navigator.of(context).pop(cents);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return AlertDialog(
      title: const Text('补金额并入账'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '「${widget.item.title}」',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: tt.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              '补全金额后按该笔当前方向生成流水，仅影响本次入账金额。',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('reconcile_amount_input'),
              controller: _controller,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                prefixText: '¥ ',
                hintText: '0.00',
                errorText: _errorText,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('reconcile_dialog_cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('reconcile_dialog_confirm'),
          onPressed: _submit,
          child: const Text('补金额并入账'),
        ),
      ],
    );
  }
}

/// 本机待核对通知提交载荷：最终类型/方向/金额/分类/发生时间。
class PaymentReviewSubmit {
  const PaymentReviewSubmit({
    required this.amountCents,
    required this.direction,
    required this.kind,
    required this.category,
    this.occurredAt,
    this.learnRule = false,
  });

  final int amountCents;
  final String direction;
  final String kind;
  final String category;
  final DateTime? occurredAt;

  /// 是否另选了「以后同类也这样分」（默认 false：只改本笔）。
  final bool learnRule;
}

/// v2.3 B2：核对入账面板——确认前明确显示「计入支出 / 计入收入 / 内部互转不计收支」；
/// 提交最终类型（消费/收入 ↔ 内部互转）、方向、金额、分类、发生时间；
/// 失败时保留表单内容与原因（离线由 AppState 写入发件箱并标待同步）。
class _PaymentReviewSheet extends StatefulWidget {
  const _PaymentReviewSheet({
    required this.card,
    required this.onSubmit,
    required this.onDone,
    this.onLearnRule,
  });

  final ReconcileCard card;
  final Future<void> Function(PaymentReviewSubmit data) onSubmit;

  /// 提交成功且用户勾选「以后同类也这样分」时，先预览范围再保存本人规则。
  final Future<void> Function(PaymentReviewSubmit data)? onLearnRule;
  final VoidCallback onDone;

  @override
  State<_PaymentReviewSheet> createState() => _PaymentReviewSheetState();
}

class _PaymentReviewSheetState extends State<_PaymentReviewSheet> {
  late final TextEditingController _amountCtrl;
  final TextEditingController _categoryCtrl = TextEditingController();
  String _direction = '';
  bool _transfer = false;
  bool _busy = false;
  String? _error;
  String _initialCategory = '';
  bool _learnRule = false;

  @override
  void initState() {
    super.initState();
    final c = widget.card;
    _amountCtrl = TextEditingController(
      text: c.amount == null
          ? ''
          : formatYuanFromCents((c.amount! * 100).round()),
    );
    _direction = c.direction == 'income'
        ? 'income'
        : (c.direction == 'expense' ? 'expense' : '');
    _transfer = c.kindHint == 'transfer';
    final seedCat = c.category.trim();
    if (seedCat.isNotEmpty) {
      _categoryCtrl.text = seedCat;
    } else if (_transfer) {
      _categoryCtrl.text = '转账';
    }
    _initialCategory = _effectiveCategory();
  }

  String _effectiveCategory() {
    final raw = _categoryCtrl.text.trim();
    return raw.isEmpty ? (_transfer ? '转账' : '其他') : raw;
  }

  bool get _categoryChanged => _effectiveCategory() != _initialCategory;

  @override
  void dispose() {
    _amountCtrl.dispose();
    _categoryCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final cents = parseYuanInputToCents(_amountCtrl.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = '请输入正确的金额（大于 0，最多两位小数）');
      return;
    }
    final kind = paymentReviewFinalKind(
      direction: _direction,
      transfer: _transfer,
    );
    if (kind == null) {
      setState(() => _error = '请选择方向（支出 / 收入）');
      return;
    }
    final dir = _direction.isEmpty ? 'expense' : _direction;
    final category = _effectiveCategory();
    final learnRule = _learnRule && _categoryChanged;
    final occurred = widget.card.occurredAt.isEmpty
        ? null
        : DateTime.tryParse(widget.card.occurredAt);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onSubmit(
        PaymentReviewSubmit(
          amountCents: cents,
          direction: dir,
          kind: kind,
          category: category,
          occurredAt: occurred,
          learnRule: learnRule,
        ),
      );
      if (learnRule && widget.onLearnRule != null) {
        try {
          await widget.onLearnRule!(
            PaymentReviewSubmit(
              amountCents: cents,
              direction: dir,
              kind: kind,
              category: category,
              occurredAt: occurred,
              learnRule: true,
            ),
          );
        } catch (_) {
          // 规则保存失败不影响已成功的入账结果。
        }
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
      widget.onDone();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message.trim().isEmpty ? '入账失败，请稍后重试' : e.message.trim();
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '入账失败，请稍后重试（表单内容已保留）';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final c = widget.card;
    final dirForEffect = _direction == 'expense' || _direction == 'income'
        ? _direction
        : null;
    final effectKind = _transfer ? 'transfer' : 'payment';
    final effect = paymentReviewEffectText(dirForEffect, effectKind);
    final cents = parseYuanInputToCents(_amountCtrl.text);
    final srcParts = <String>[
      if (c.sourceLabel.isNotEmpty) c.sourceLabel,
      if (c.accountLabel.isNotEmpty) c.accountLabel,
    ];

    return SingleChildScrollView(
      key: const Key('reconcile_review_sheet'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '核对入账',
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              TextButton(
                key: const Key('reconcile_review_close'),
                onPressed: _busy
                    ? null
                    : () => Navigator.of(context).pop(false),
                child: const Text('关闭'),
              ),
            ],
          ),
          if (c.title.isNotEmpty)
            Text(
              c.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          if (srcParts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '来源：${srcParts.join(' · ')}',
                key: const Key('reconcile_review_source'),
                style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('reconcile_review_amount'),
            controller: _amountCtrl,
            enabled: !_busy,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              labelText: '金额（元）',
              prefixText: '¥ ',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '方向',
            style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              ChoiceChip(
                key: const Key('reconcile_review_dir_expense'),
                label: const Text('支出'),
                selected: _direction == 'expense',
                onSelected: _busy
                    ? null
                    : (_) => setState(() => _direction = 'expense'),
              ),
              ChoiceChip(
                key: const Key('reconcile_review_dir_income'),
                label: const Text('收入'),
                selected: _direction == 'income',
                onSelected: _busy
                    ? null
                    : (_) => setState(() => _direction = 'income'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '类型',
            style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ChoiceChip(
                key: const Key('reconcile_review_kind_payment'),
                label: const Text('消费 / 收入（计入收支）'),
                selected: !_transfer,
                onSelected: _busy
                    ? null
                    : (_) {
                        setState(() {
                          _transfer = false;
                          if (_categoryCtrl.text.trim() == '转账')
                            _categoryCtrl.text = '其他';
                        });
                      },
              ),
              ChoiceChip(
                key: const Key('reconcile_review_kind_transfer'),
                label: const Text('内部互转（不计收支）'),
                selected: _transfer,
                onSelected: _busy
                    ? null
                    : (_) {
                        setState(() {
                          _transfer = true;
                          final cat = _categoryCtrl.text.trim();
                          if (cat.isEmpty || cat == '其他')
                            _categoryCtrl.text = '转账';
                        });
                      },
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            key: const Key('reconcile_review_effect'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              effect,
              style: tt.titleSmall?.copyWith(
                color: cs.onSecondaryContainer,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            paymentReviewConfirmImpact(
              direction: _transfer ? 'expense' : dirForEffect,
              kind: effectKind,
              amount: cents == null ? null : cents / 100,
            ),
            key: const Key('reconcile_review_impact'),
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('reconcile_review_category'),
            controller: _categoryCtrl,
            enabled: !_busy,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: '分类',
              hintText: _transfer ? '转账' : '其他',
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
          if (_categoryChanged)
            CheckboxListTile(
              key: const Key('reconcile_review_learn_rule'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              value: _learnRule,
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _learnRule = v ?? false),
              title: const Text(
                '以后同类也这样分',
                style: TextStyle(fontSize: 12.5),
              ),
              subtitle: const Text(
                '默认只改本笔；勾选后先预览，再保存本人规则（规则只补空分类）',
                style: TextStyle(fontSize: 11),
              ),
            ),
          if (c.occurredAt.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '发生时间：${reconcileTimeText(c.occurredAt)}',
                key: const Key('reconcile_review_time'),
                style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                _error!,
                key: const Key('reconcile_review_error'),
                style: tt.bodySmall?.copyWith(color: cs.error),
              ),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const Key('reconcile_review_cancel'),
                  onPressed: _busy
                      ? null
                      : () => Navigator.of(context).pop(false),
                  child: const Text('稍后处理'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton(
                  key: const Key('reconcile_review_submit'),
                  onPressed: _busy ? null : _submit,
                  child: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('确认入账'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 待确认自动记账模型与卡片：统一状态分类（可确认 / 待核查 / 疑似重复 / 缺金额 / 缺方向 / 关联 / 处理中）
// ---------------------------------------------------------------------------

enum _PendingBillState {
  confirmable,
  unverified,
  duplicate,
  missingAmount,
  missingDirection,
  linked,
  processing,
}

class _PendingBillEntry {
  const _PendingBillEntry({
    required this.tx,
    required this.id,
    required this.state,
    required this.reason,
  });

  final Map<String, dynamic> tx;
  final String id;
  final _PendingBillState state;
  final String reason;

  /// 已完成服务端重复/冲突核查，可进入批量名单。
  bool get confirmable => state == _PendingBillState.confirmable;

  /// 可单笔确认（逐笔核对）；服务端核查未完成时仍允许本人逐笔确认。
  bool get singleConfirmable =>
      state == _PendingBillState.confirmable ||
      state == _PendingBillState.unverified;

  double? get amount {
    final raw = tx['amount'];
    if (raw is num && raw.isFinite && raw > 0) return raw.toDouble();
    return null;
  }

  bool get directionIsIncome =>
      (tx['type'] ?? '').toString().trim() == 'income';

  String get scopeLabel =>
      (tx['is_shared'] == 1 || tx['is_shared'] == true) ? '家庭' : '个人';

  String get title {
    final cp = (tx['counterparty'] ?? '').toString().trim();
    if (cp.isNotEmpty) return cp;
    final note = (tx['note'] ?? '').toString().trim();
    if (note.isNotEmpty) return note;
    final cat = (tx['category'] ?? '').toString().trim();
    return cat.isNotEmpty ? cat : '待确认流水';
  }

  String get reasonLabel => switch (state) {
    _PendingBillState.confirmable => '可确认',
    _PendingBillState.unverified => '待核查',
    _PendingBillState.duplicate => '疑似重复',
    _PendingBillState.missingAmount => '缺金额',
    _PendingBillState.missingDirection => '缺方向',
    _PendingBillState.linked => '关联记录',
    _PendingBillState.processing => '处理中',
  };
}

class _PendingBillCard extends StatefulWidget {
  const _PendingBillCard({
    super.key,
    required this.entry,
    required this.busy,
    required this.metaLine,
    this.onConfirm,
    this.onSaveDraft,
    this.onReject,
    this.onSnooze,
  });

  final _PendingBillEntry entry;
  final bool busy;
  final String metaLine;
  final VoidCallback? onConfirm;
  final Future<bool> Function(double amount, String direction, String category)?
  onSaveDraft;
  final VoidCallback? onReject;
  final VoidCallback? onSnooze;

  @override
  State<_PendingBillCard> createState() => _PendingBillCardState();
}

class _PendingBillCardState extends State<_PendingBillCard> {
  late final TextEditingController _amountCtrl;
  late final TextEditingController _catCtrl;
  late String _direction;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final tx = widget.entry.tx;
    final amt = widget.entry.amount;
    _amountCtrl = TextEditingController(
      text: amt != null ? formatYuan(amt) : '',
    );
    _catCtrl = TextEditingController(
      text: (tx['category'] ?? '').toString().trim(),
    );
    final type = (tx['type'] ?? '').toString().trim();
    _direction = type == 'income' || type == 'expense' ? type : '';
  }

  @override
  void didUpdateWidget(covariant _PendingBillCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 会话切换或记录被确认/删除后重建卡片时重置本地草稿状态。
    if (oldWidget.entry.id != widget.entry.id) {
      _amountCtrl.text = widget.entry.amount != null
          ? formatYuan(widget.entry.amount!)
          : '';
      _catCtrl.text = (widget.entry.tx['category'] ?? '').toString().trim();
      final type = (widget.entry.tx['type'] ?? '').toString().trim();
      _direction = type == 'income' || type == 'expense' ? type : '';
      _error = null;
      _saving = false;
    }
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _catCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveDraft() async {
    if (_saving || widget.busy || widget.onSaveDraft == null) return;
    final cents = parseYuanToCents(_amountCtrl.text);
    if (cents == null || cents <= 0) {
      setState(() => _error = '请输入大于 0 的金额，最多两位小数');
      return;
    }
    if (_direction != 'expense' && _direction != 'income') {
      setState(() => _error = '请选择收支方向');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final ok = await widget.onSaveDraft!(
      cents / 100,
      _direction,
      _catCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (!ok) _error = '补录未成功，已保留输入，可重试';
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final e = widget.entry;
    final tx = e.tx;
    final id = e.id;
    final hasAmount = e.amount != null;
    final isIncome = e.directionIsIncome;
    final catLabel = (tx['category'] ?? '').toString().trim().isEmpty
        ? '待分类'
        : (tx['category'] ?? '').toString().trim();
    final note = (tx['note'] ?? '').toString().trim();
    final title = e.title;
    final amtSummary = hasAmount
        ? '$catLabel ${isIncome ? '+' : '-'}¥${formatMoney(e.amount!)}'
        : '$catLabel · 金额待补';
    final editorOpen = widget.onSaveDraft != null;
    final confirmDisabled = widget.busy || _saving || widget.onConfirm == null;

    return Card(
      key: ValueKey('ledger-pending-$id'),
      margin: const EdgeInsets.only(bottom: kGapItem),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  amtSummary,
                  style: tt.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: hasAmount
                        ? (isIncome
                              ? const Color(0xFF10B981)
                              : const Color(0xFFE11D48))
                        : kWarning,
                  ),
                ),
              ],
            ),
            if (note.isNotEmpty && note != title)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (widget.metaLine.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  widget.metaLine,
                  key: ValueKey('ledger-pending-meta-$id'),
                  style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (!e.confirmable)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '${e.reasonLabel} · ${e.reason}',
                  key: ValueKey('ledger-pending-reason-$id'),
                  style: tt.labelSmall?.copyWith(
                    color: e.singleConfirmable ? cs.onSurfaceVariant : kWarning,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            if (editorOpen) ...[
              const SizedBox(height: 10),
              TextField(
                key: ValueKey('ledger-pending-amount-$id'),
                controller: _amountCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: const InputDecoration(
                  labelText: '金额（元）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: ChoiceChip(
                      key: ValueKey('ledger-pending-direction-expense-$id'),
                      label: const Text('支出'),
                      selected: _direction == 'expense',
                      onSelected: (_) => setState(() => _direction = 'expense'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ChoiceChip(
                      key: ValueKey('ledger-pending-direction-income-$id'),
                      label: const Text('收入'),
                      selected: _direction == 'income',
                      onSelected: (_) => setState(() => _direction = 'income'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                key: ValueKey('ledger-pending-category-$id'),
                controller: _catCtrl,
                decoration: const InputDecoration(
                  labelText: '分类（可选）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _error!,
                    key: ValueKey('ledger-pending-error-$id'),
                    style: tt.labelSmall?.copyWith(color: cs.error),
                  ),
                ),
              const SizedBox(height: 8),
              FilledButton.tonal(
                key: ValueKey('ledger-pending-save-$id'),
                onPressed: _saving || widget.busy ? null : _saveDraft,
                child: Text(_saving ? '保存中…' : '保存并重新核对'),
              ),
            ] else
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (widget.onConfirm != null)
                      FilledButton.tonal(
                        key: ValueKey('ledger-confirm-pending-$id'),
                        onPressed: confirmDisabled ? null : widget.onConfirm,
                        child: Text(widget.busy ? '确认中…' : '确认'),
                      ),
                    if (widget.onReject != null)
                      TextButton(
                        key: ValueKey('ledger-not-bill-$id'),
                        style: TextButton.styleFrom(
                          foregroundColor: cs.error,
                        ),
                        onPressed: widget.busy ? null : widget.onReject,
                        child: const Text('这不是账单'),
                      ),
                    if (widget.onSnooze != null)
                      TextButton(
                        key: ValueKey('ledger-snooze-pending-$id'),
                        onPressed: widget.busy ? null : widget.onSnooze,
                        child: const Text('忽略此次'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
