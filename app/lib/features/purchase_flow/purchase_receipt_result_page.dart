// ignore_for_file: deprecated_member_use, use_build_context_synchronously
// 小票结果页（owner-only）：展示逐步入账结果；只重试失败步骤（沿用同一小票号与
// 同一份小票内容）；展示内容冲突差异；版本冲突后重载；撤销前二次确认。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_repository.dart';
import 'purchase_flow_widgets.dart';

class PurchaseReceiptResultPage extends StatefulWidget {
  const PurchaseReceiptResultPage({
    super.key,
    required this.state,
    required this.receiptId,
    this.initialReceipt,
    this.pending,
    this.autoSubmit = false,
    this.runId,
  });

  final AppState state;
  final String receiptId;
  final PurchaseReceipt? initialReceipt;

  /// 待确认/部分完成的提交（来自本地暂存）；自动提交与失败重试都沿用它。
  final PendingReceipt? pending;

  /// true：进入页面后立即用 [pending] 的请求提交（表单确认后使用）。
  final bool autoSubmit;
  final String? runId;

  @override
  State<PurchaseReceiptResultPage> createState() =>
      _PurchaseReceiptResultPageState();
}

class _PurchaseReceiptResultPageState extends State<PurchaseReceiptResultPage> {
  late final PurchaseFlowRepository _repo;

  PurchaseReceipt? _receipt;
  PendingReceipt? _pending;
  String? _runId;

  bool _loading = true;
  bool _reloading = false;
  bool _submitting = false;
  bool _undoing = false;
  bool _fatal = false;

  String? _errorMessage;
  String? _notice;
  List<PayloadDifference> _differences = const <PayloadDifference>[];
  String? _conflictTitle;

  bool get _busy => _submitting || _undoing;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    _receipt = widget.initialReceipt;
    _pending = widget.pending;
    _runId =
        widget.runId ?? widget.pending?.runId ?? widget.initialReceipt?.runId;
    _submitting = widget.autoSubmit;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.autoSubmit) {
        _autoSubmit();
      } else {
        _loadReceipt();
      }
    });
  }

  String? _occurredAtOf(PurchaseReceipt? r) {
    if (r == null) return null;
    final v = asNullableString(r.payload['occurred_at']);
    return v == null || v.trim().isEmpty ? null : v;
  }

  // ---------------------------------------------------------------------------
  // 本地暂存
  // ---------------------------------------------------------------------------

  Future<void> _savePending(PendingReceipt p) async {
    _pending = p;
    try {
      await _repo.putPending(p);
    } catch (_) {
      // 本地暂存失败不阻断：本页内存里的 _pending 仍能保证后续重试复用同一请求。
    }
  }

  Future<void> _removePendingQuietly([String? receiptId]) async {
    _pending = null;
    try {
      await _repo.removePending(receiptId ?? widget.receiptId);
    } catch (_) {
      // 忽略本地清理失败。
    }
  }

  /// 吸收一份服务端小票：committed/undone → 清掉待确认记录；
  /// partial/draft 且可重试 → 保证本地有一条同凭证号的待确认记录（没有就按服务端
  /// 已保存的 payload 重建，重试时 payload hash 保持一致）。
  Future<void> _absorbReceipt(PurchaseReceipt r) async {
    _receipt = r;
    final rid = r.runId;
    if (rid != null && rid.trim().isNotEmpty) _runId = rid;

    if (!r.canRetry) {
      _pending = null;
      try {
        await _repo.removePending(r.receiptId);
      } catch (_) {
        // 忽略。
      }
      return;
    }

    PendingReceipt? existing = _pending;
    if (existing != null && existing.receiptId != r.receiptId) existing = null;
    if (existing == null) {
      try {
        existing = await _repo.findPending(r.receiptId);
      } catch (_) {
        existing = null;
      }
    }
    final next = existing != null
        ? PendingReceipt(
            receiptId: existing.receiptId,
            request: existing.request,
            runId: existing.runId ?? _runId,
            savedAt: existing.savedAt,
            phase: r.status,
            lastError: '',
            lastStatus: r.status,
            merchantLabels: existing.merchantLabels ?? r.merchantLabel,
            paidCents: existing.paidCents ?? r.paidCents,
            occurredAt: existing.occurredAt ?? _occurredAtOf(r),
            steps: r.retryableSteps,
          )
        : PendingReceipt(
            receiptId: r.receiptId,
            request: <String, dynamic>{
              ...r.payload,
              'receipt_id': r.receiptId,
              'steps': r.retryableSteps,
            },
            runId: r.runId ?? _runId,
            savedAt: DateTime.now().toIso8601String(),
            phase: r.status,
            lastError: '',
            lastStatus: r.status,
            merchantLabels: r.merchantLabel,
            paidCents: r.paidCents,
            occurredAt: _occurredAtOf(r),
            steps: r.retryableSteps,
          );
    _pending = next;
    try {
      await _repo.putPending(next);
    } catch (_) {
      // 忽略：本页仍可重试。
    }
  }

  // ---------------------------------------------------------------------------
  // 读取 / 自动提交
  // ---------------------------------------------------------------------------

  Future<void> _onManualRefresh() async {
    if (_busy || _reloading) return;
    await _loadReceipt(soft: _receipt != null);
  }

  Future<void> _loadReceipt({bool soft = false}) async {
    if (_reloading || _busy) return;
    final hadReceipt = _receipt != null;
    setState(() {
      _reloading = true;
      _loading = false;
      if (!soft && !hadReceipt) {
        _errorMessage = null;
        _fatal = false;
      }
    });
    try {
      final r = await _repo.fetchReceipt(widget.receiptId);
      if (!mounted) return;
      await _absorbReceipt(r);
      if (!mounted) return;
      setState(() {
        _reloading = false;
        _errorMessage = null;
        _fatal = false;
        _conflictTitle = null;
        _differences = const <PayloadDifference>[];
        _notice = r.idempotent ? '已读到服务端结果（这份结果是重复提交的回放，没有重复写入）。' : null;
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      if (f.code == 'receipt_not_found') {
        if (hadReceipt) {
          setState(() {
            _reloading = false;
            _errorMessage =
                '服务端找不到这张小票（${widget.receiptId}）：${f.displayMessage}';
          });
          return;
        }
        PendingReceipt? p = _pending;
        if (p == null) {
          try {
            p = await _repo.findPending(widget.receiptId);
          } catch (_) {
            p = null;
          }
        }
        if (!mounted) return;
        if (p != null) {
          setState(() {
            _reloading = false;
            _pending = p;
            _errorMessage = null;
            _fatal = false;
            _notice = '服务端还没有这张小票。上次提交可能没送到；可以用同一小票号重试提交，不会重复记账。';
          });
        } else {
          setState(() {
            _reloading = false;
            _pending = null;
            _notice = null;
            _fatal = true;
            _errorMessage = '服务端没有这张小票，本机也没有找到它的暂存提交。\n如果刚才确实提交过，请返回「本次买了什么」查看待确认记录；否则请重新填写一张小票。';
          });
        }
        return;
      }
      setState(() {
        _reloading = false;
        _errorMessage = hadReceipt || soft
            ? '刷新失败：${f.displayMessage}'
            : f.displayMessage;
        _fatal = f.statusCode == 404;
      });
    }
  }

  Future<void> _autoSubmit() async {
    PendingReceipt? pending = _pending;
    if (pending == null) {
      try {
        pending = await _repo.findPending(widget.receiptId);
      } catch (_) {
        pending = null;
      }
    }
    if (!mounted) return;
    if (pending == null) {
      setState(() {
        _submitting = false;
      });
      await _loadReceipt();
      return;
    }
    _pending = pending;
    await _submitRequest(
      _repo.pendingRetryRequest(pending),
      source: pending,
      fromAuto: true,
    );
  }

  // ---------------------------------------------------------------------------
  // 提交与失败分支
  // ---------------------------------------------------------------------------

  String _receiptNotice(PurchaseReceipt r) {
    switch (r.receiptStatus) {
      case ReceiptStatus.committed:
        return '已入账：小票、账目、库存与购物清单都已按服务端结果更新。';
      case ReceiptStatus.partial:
        return '部分步骤完成。已成功的步骤不会重复执行；点「重试失败项」只会重新执行未成功的步骤，沿用同一小票号与同一份小票内容。';
      case ReceiptStatus.draft:
        return '小票已保存，但还没有完成入账；可以稍后重试。';
      case ReceiptStatus.undone:
        return '这张小票已撤销，不能再入账或重试失败项。';
      case ReceiptStatus.unknown:
        return '小票状态待确认，请刷新。';
    }
  }

  String _withIssues(PurchaseFlowFailure f, String message) {
    final lines = <String>[
      for (final it in f.issues)
        if (it.displayText.trim().isNotEmpty) it.displayText.trim(),
    ];
    if (lines.isEmpty) return message;
    return '$message\n${lines.map((e) => '· $e').join('\n')}';
  }

  Future<void> _submitRequest(
    Map<String, dynamic> request, {
    PendingReceipt? source,
    bool fromAuto = false,
  }) async {
    if ((_submitting && !fromAuto) || _undoing) return;
    final base = source ?? _pending;
    final sending = PendingReceipt(
      receiptId: base?.receiptId ?? widget.receiptId,
      request: request,
      runId: base?.runId ?? _runId,
      savedAt: base?.savedAt ?? DateTime.now().toIso8601String(),
      phase: 'sending',
      lastError: '',
      lastStatus: 'sending',
      merchantLabels: base?.merchantLabels ?? _receipt?.merchantLabel,
      paidCents: base?.paidCents ?? _receipt?.paidCents,
      occurredAt: base?.occurredAt ?? _occurredAtOf(_receipt),
      steps: base?.steps ?? const <String>[],
    );
    if (mounted) {
      setState(() {
        _submitting = true;
        _loading = false;
        _reloading = false;
        _errorMessage = null;
        _notice = null;
        _fatal = false;
        _differences = const <PayloadDifference>[];
        _conflictTitle = null;
      });
    }
    await _savePending(sending);
    try {
      final r = await _repo.commitReceipt(request);
      if (!mounted) return;
      await _absorbReceipt(r);
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _notice = _receiptNotice(r);
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      await _handleSubmitFailure(f, request);
    }
  }

  Future<PurchaseReceipt?> _tryFetchReceipt() async {
    try {
      return await _repo.fetchReceipt(widget.receiptId);
    } catch (_) {
      return null;
    }
  }

  Future<void> _handleSubmitFailure(
    PurchaseFlowFailure f,
    Map<String, dynamic> request,
  ) async {
    if (!mounted) return;
    final message = f.displayMessage;
    final pending = _pending;

    // 1) 网络异常 / 5xx：结果不确定，保留同凭证号的待确认记录。
    if (f.outcomeUnknown) {
      if (pending != null) {
        await _savePending(
          pending.copyWith(phase: 'unknown', lastError: message),
        );
      }
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorMessage = null;
        _fatal = false;
        _differences = const <PayloadDifference>[];
        _conflictTitle = null;
        _notice = '提交结果还不确定：可能已经入账成功。不要另开小票——先点「刷新结果」查看，或直接重试；重试沿用同一小票号与同一份内容，不会重复写账。';
      });
      return;
    }

    // 2) 多笔候选交易：让用户选新交易或关联其中一笔。
    if (f.code == 'receipt_transaction_candidates') {
      if (pending != null) {
        await _savePending(pending.copyWith(lastError: message));
      }
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _reloading = false;
        _errorMessage = null;
        _fatal = false;
        _notice = '发现多笔同额同日交易，需要你确认这笔钱记到哪一笔（或新建一笔），避免重复记支出。';
      });
      final choice = await _askTransactionChoice(
        f.candidates,
        pending?.paidCents ?? _receipt?.paidCents ?? 0,
      );
      if (!mounted || choice == null) return;
      final nextRequest = <String, dynamic>{
        ...request,
        'transaction_choice': choice,
      };
      final base = _pending ?? pending;
      PendingReceipt? updated;
      if (base != null) {
        updated = base.copyWith(request: nextRequest);
        await _savePending(updated);
      }
      if (!mounted) return;
      await _submitRequest(nextRequest, source: updated);
      return;
    }

    // 3) 同一小票号但内容不同：展示差异并载入服务端已保存的小票。
    if (f.code == 'receipt_payload_conflict') {
      _differences = f.differences;
      _conflictTitle = '同一张小票号已保存了不同内容';
      final fresh = await _tryFetchReceipt();
      if (!mounted) return;
      if (fresh != null) {
        _pending = null;
        await _absorbReceipt(fresh);
        if (!mounted) return;
        setState(() {
          _submitting = false;
          _reloading = false;
          _errorMessage = null;
          _fatal = false;
          _notice =
              '这张小票号在服务端已有记录，但内容与本次提交不同，因此本次提交没有写入。已载入服务端保存的小票（版本 v${fresh.version}）。如果这次要记的是另一张小票，请返回重新填写。';
        });
      } else {
        if (pending != null) {
          await _savePending(
            pending.copyWith(phase: 'unknown', lastError: message),
          );
        }
        if (!mounted) return;
        setState(() {
          _submitting = false;
          _reloading = false;
          _errorMessage =
              '${_withIssues(f, message)}\n服务端已保存的小票内容与本次提交不一致，本次提交没有写入。';
          _notice = null;
          _fatal = false;
        });
      }
      return;
    }

    // 4) 版本冲突 / 撤销冲突：重新载入最新小票，再让用户决定。
    if (f.code == 'version_conflict' || f.code == 'undo_conflict') {
      if (pending != null) {
        await _savePending(pending.copyWith(lastError: message));
      }
      final fresh = await _tryFetchReceipt();
      if (!mounted) return;
      if (fresh != null) {
        await _absorbReceipt(fresh);
        if (!mounted) return;
      }
      final bits = <String>[
        if ((f.targetStep ?? '').trim().isNotEmpty)
          '步骤「${purchaseStepLabel(f.targetStep!)}」',
        if ((f.target ?? '').trim().isNotEmpty) '字段 ${f.target!}',
      ];
      setState(() {
        _submitting = false;
        _reloading = false;
        _errorMessage =
            '${_withIssues(f, message)}${bits.isEmpty ? '' : '\n冲突位置：${bits.join(' · ')}'}';
        _notice = fresh != null
            ? '小票已被更新，已重新载入最新状态（版本 v${fresh.version}）。请确认最新结果后，再决定是否重试或撤销。'
            : '操作没有完成；请先刷新查看最新状态，再决定是否重试。';
        _fatal = false;
      });
      return;
    }

    // 5) 所选交易已被另一张小票关联：清掉旧选择，重试时重新选择。
    if (f.code == 'transaction_already_linked') {
      final linked = (f.linkedReceiptId ?? '').trim();
      final cleared = Map<String, dynamic>.of(request)
        ..remove('transaction_choice');
      final base = pending ?? _pending;
      if (base != null) {
        await _savePending(base.copyWith(request: cleared, lastError: message));
      }
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorMessage = null;
        _notice =
            '所选交易已被另一张小票${linked.isEmpty ? '' : '（$linked）'}关联。已清除之前的交易选择；重试时可以改为新建一笔交易，或选择另一笔候选交易。';
        _fatal = false;
      });
      return;
    }

    // 6) 终结性错误：小票已撤销/含已撤销步骤、清单不可用、校验失败。
    const receiptDead = <String>{
      'receipt_undone',
      'receipt_has_undone_steps',
      'receipt_conflict',
      'receipt_not_draft',
      'receipt_not_found',
    };
    const runDead = <String>{
      'run_not_open',
      'run_undone',
      'run_linked_other_receipt',
      'receipt_run_conflict',
    };
    final validation =
        f.code == 'amount_mismatch' ||
        f.code.startsWith('invalid_') ||
        f.statusCode == 400 ||
        f.statusCode == 422;

    if (receiptDead.contains(f.code)) {
      final fresh = await _tryFetchReceipt();
      if (!mounted) return;
      if (fresh != null) {
        await _absorbReceipt(fresh);
        if (!mounted) return;
      } else {
        await _removePendingQuietly();
        if (!mounted) return;
      }
      setState(() {
        _submitting = false;
        _reloading = false;
        _errorMessage =
            '${_withIssues(f, message)}\n这张小票已不能继续入账或重试失败项。需要继续记录，请返回重新填写一张小票。';
        _notice = null;
        _fatal = true;
        _differences = const <PayloadDifference>[];
        _conflictTitle = null;
      });
      return;
    }
    if (runDead.contains(f.code)) {
      await _removePendingQuietly();
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _reloading = false;
        _errorMessage =
            '${_withIssues(f, message)}\n这份购物清单已不能用来关联小票（可能已确认、已撤销或关联了另一张小票），本次提交没有写入。请返回重新选择清单后再记录。';
        _notice = null;
        _fatal = true;
        _differences = const <PayloadDifference>[];
        _conflictTitle = null;
      });
      return;
    }
    if (validation) {
      await _removePendingQuietly();
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _reloading = false;
        _errorMessage =
            '${_withIssues(f, message)}\n服务端没有接受这次提交，没有写入任何内容。请返回修改小票内容后再提交。';
        _notice = null;
        _fatal = true;
        _differences = const <PayloadDifference>[];
        _conflictTitle = null;
      });
      return;
    }

    // 7) 其他错误：保留待确认记录，允许原样重试或刷新。
    if (pending != null) {
      await _savePending(pending.copyWith(lastError: message));
    }
    if (!mounted) return;
    setState(() {
      _submitting = false;
      _reloading = false;
      _errorMessage = _withIssues(f, message);
      _notice = null;
      _fatal = false;
    });
  }

  Future<void> _retryPending() async {
    if (_busy) return;
    PendingReceipt? pending = _pending;
    if (pending == null) {
      try {
        pending = await _repo.findPending(widget.receiptId);
      } catch (_) {
        pending = null;
      }
    }
    if (!mounted) return;
    if (pending == null) {
      setState(() {
        _errorMessage = '本机找不到这次提交的暂存记录，无法按原请求重试。请先刷新查看服务端是否已经入账。';
      });
      return;
    }
    _pending = pending;
    await _submitRequest(_repo.pendingRetryRequest(pending), source: pending);
  }

  Future<void> _retryFailedSteps() async {
    if (_busy) return;
    final r = _receipt;
    if (r == null) return;
    final steps = r.retryableSteps;
    if (steps.isEmpty) return;
    PendingReceipt? pending = _pending;
    if (pending == null) {
      try {
        pending = await _repo.findPending(r.receiptId);
      } catch (_) {
        pending = null;
      }
    }
    if (pending == null) {
      // 本机没有暂存：用服务端已保存的 payload 重建同一份请求（hash 相同）。
      final rebuilt = PendingReceipt(
        receiptId: r.receiptId,
        request: <String, dynamic>{
          ...r.payload,
          'receipt_id': r.receiptId,
          'steps': steps,
        },
        runId: r.runId ?? _runId,
        savedAt: DateTime.now().toIso8601String(),
        phase: r.status,
        lastError: '',
        lastStatus: r.status,
        merchantLabels: r.merchantLabel,
        paidCents: r.paidCents,
        occurredAt: _occurredAtOf(r),
        steps: steps,
      );
      await _savePending(rebuilt);
      pending = rebuilt;
    }
    if (!mounted) return;
    await _submitRequest(
      _repo.pendingRetryRequest(pending, onlySteps: steps),
      source: pending,
    );
  }

  Future<void> _confirmUndoReceipt() async {
    final r = _receipt;
    if (r == null || _busy || _reloading) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final dialogTheme = Theme.of(dialogContext);
        return AlertDialog(
          title: const Text('撤销这张小票？'),
          content: const SingleChildScrollView(
            child: Text(
              '将把这张小票标记为已撤销，并按服务端结果撤回它的入账步骤（账目、库存、价格、购物清单等）。\n\n撤销后，这张小票的失败项不能再继续重试，同一张小票号也不能再入账。需要重新记录时，请返回填写一张新小票。',
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('cancel-undo-receipt-button'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('先不撤销'),
            ),
            FilledButton(
              key: const ValueKey<String>('confirm-undo-receipt-button'),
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
      _fatal = false;
      _differences = const <PayloadDifference>[];
      _conflictTitle = null;
    });
    try {
      final updated = await _repo.undoReceipt(
        r.receiptId,
        expectedVersion: r.version,
      );
      if (!mounted) return;
      await _absorbReceipt(updated);
      if (!mounted) return;
      setState(() {
        _undoing = false;
        _notice = updated.receiptStatus == ReceiptStatus.undone
            ? '已撤销这张小票：相关账目、库存与购物清单改动已按服务端结果撤回。'
            : '已提交撤销，当前小票状态：${receiptStatusLabel(updated.receiptStatus)}。';
      });
    } catch (raw) {
      if (!mounted) return;
      final f = PurchaseFlowFailure.from(raw);
      if (f.code == 'version_conflict' || f.code == 'undo_conflict') {
        final fresh = await _tryFetchReceipt();
        if (!mounted) return;
        if (fresh != null) {
          await _absorbReceipt(fresh);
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
              ? '小票状态已更新（版本 v${fresh.version}），已重新载入最新结果。请确认后再决定是否撤销。'
              : '请先刷新查看最新状态，再决定是否撤销。';
          _fatal = false;
        });
      } else if (f.code == 'receipt_undone' ||
          f.code == 'receipt_has_undone_steps') {
        final fresh = await _tryFetchReceipt();
        if (!mounted) return;
        if (fresh != null) {
          await _absorbReceipt(fresh);
          if (!mounted) return;
        }
        setState(() {
          _undoing = false;
          _errorMessage = f.displayMessage;
          _notice = null;
          _fatal = false;
        });
      } else {
        setState(() {
          _undoing = false;
          _errorMessage = f.displayMessage;
          _notice = null;
          _fatal = false;
        });
      }
    }
  }

  void _returnToEdit() {
    Navigator.of(context).pop(true);
  }

  // ---------------------------------------------------------------------------
  // 交易候选选择对话框
  // ---------------------------------------------------------------------------

  Future<Object?> _askTransactionChoice(
    List<TransactionCandidate> candidates,
    int paidCents,
  ) async {
    final available = <TransactionCandidate>[
      for (final c in candidates)
        if ((c.claimedByReceiptId ?? '').trim().isEmpty) c,
    ];
    String? selectedKey;
    final confirmed = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final cs = theme.colorScheme;
        return StatefulBuilder(
          builder: (context, setDialogState) {
            Widget choiceTile({
              required String valueKey,
              required String title,
              required String subtitle,
            }) {
              final sel = selectedKey == valueKey;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: InkWell(
                  key: ValueKey<String>('txn-choice-$valueKey'),
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => setDialogState(() => selectedKey = valueKey),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: sel ? cs.primary : cs.outlineVariant,
                        width: sel ? 2 : 1,
                      ),
                      color: sel ? cs.primaryContainer : null,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(
                          sel
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          size: 20,
                          color: sel ? cs.primary : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                title,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (subtitle.trim().isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(
                                    subtitle,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }

            return AlertDialog(
              title: const Text('这笔钱记到哪一笔交易？'),
              content: SizedBox(
                width: double.maxFinite,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      const Text('发现多笔同日同额交易。请选择要关联的那一笔，或新建一笔交易（避免重复记支出）。'),
                      const SizedBox(height: 10),
                      for (final c in available)
                        choiceTile(
                          valueKey: c.id,
                          title:
                              '${c.displayLabel} · ${formatCents(c.amountCents ?? paidCents)}',
                          subtitle: c.occurredAt,
                        ),
                      choiceTile(
                        valueKey: '__new__',
                        title: '新建一笔交易',
                        subtitle: '不关联已有交易，按这张小票新建支出 ${formatCents(paidCents)}',
                      ),
                    ],
                  ),
                ),
              ),
              actions: <Widget>[
                TextButton(
                  key: const ValueKey<String>('cancel-txn-choice-button'),
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('先不记账'),
                ),
                FilledButton(
                  key: const ValueKey<String>('confirm-txn-choice-button'),
                  onPressed: selectedKey == null
                      ? null
                      : () => Navigator.of(dialogContext).pop(selectedKey),
                  child: const Text('用这个方式重试'),
                ),
              ],
            );
          },
        );
      },
    );
    if (confirmed == null) return null;
    if (confirmed == '__new__') return 'new';
    return <String, dynamic>{'transaction_id': confirmed};
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final receipt = _receipt;
    final pending = _pending;
    return Scaffold(
      appBar: AppBar(
        title: const Text('小票结果'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('receipt-refresh-button'),
            tooltip: '刷新小票结果',
            onPressed: _busy || _reloading ? null : _onManualRefresh,
            icon: _reloading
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
          onRefresh: _onManualRefresh,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: <Widget>[
              if (_busy) ...<Widget>[
                const LinearProgressIndicator(),
                const SizedBox(height: 6),
                Text(
                  _undoing ? '正在撤销这张小票…' : '正在提交，请稍候…',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
              ],
              if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
                PurchaseBanner(
                  key: const ValueKey<String>('receipt-notice-banner'),
                  message: _notice!.trim(),
                  tone: PurchaseTone.info,
                  icon: Icons.info_outline,
                ),
                const SizedBox(height: 12),
              ],
              if (_conflictTitle != null ||
                  _differences.isNotEmpty) ...<Widget>[
                PurchaseBanner(
                  key: const ValueKey<String>('receipt-conflict-banner'),
                  message: '服务端已保存的小票内容与本次提交不一致，本次内容没有被写入。下面列出差异：第一行是服务端已保存的值，第二行是这次提交的值。',
                  tone: PurchaseTone.error,
                  title: _conflictTitle ?? '小票内容冲突',
                  icon: Icons.compare_arrows,
                ),
                const SizedBox(height: 8),
                PurchasePayloadDiffView(differences: _differences),
                const SizedBox(height: 12),
              ],
              if ((_errorMessage ?? '').trim().isNotEmpty) ...<Widget>[
                PurchaseBanner(
                  key: const ValueKey<String>('receipt-error-banner'),
                  message: _errorMessage!.trim(),
                  tone: PurchaseTone.error,
                  title: '操作没有完成',
                  icon: Icons.error_outline,
                ),
                const SizedBox(height: 12),
              ],
              if (receipt != null)
                ..._buildReceipt(context, receipt, pending)
              else if (pending != null)
                ..._buildPendingCard(context, pending)
              else if (_reloading || _loading || _submitting)
                const _ReceiptLoadingView()
              else ...<Widget>[
                PurchaseEmptyHint(
                  message: '还没有读到小票结果。可以点右上角刷新再试。',
                  icon: Icons.receipt_long_outlined,
                ),
                if (_fatal)
                  Center(
                    child: FilledButton.tonalIcon(
                      key: const ValueKey<String>(
                        'return-to-edit-empty-button',
                      ),
                      onPressed: () => _returnToEdit(),
                      icon: const Icon(Icons.edit_outlined),
                      label: const Text('返回修改'),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildReceipt(
    BuildContext context,
    PurchaseReceipt r,
    PendingReceipt? pending,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final items = r.payloadItems;
    final notes = <Widget>[];
    if (r.receiptStatus == ReceiptStatus.undone) {
      notes.add(
        PurchaseBanner(
          key: const ValueKey<String>('receipt-undone-banner'),
          tone: PurchaseTone.warning,
          title: '这张小票已撤销',
          message: '撤销后不能恢复入账，也不能再重试失败项。需要重新记录时，请返回填写一张新小票。',
          icon: Icons.undo,
        ),
      );
      notes.add(const SizedBox(height: 12));
    } else if (r.canRetry) {
      notes.add(
        PurchaseBanner(
          key: const ValueKey<String>('receipt-partial-banner'),
          tone: PurchaseTone.warning,
          title: r.receiptStatus == ReceiptStatus.draft
              ? '小票已暂存，尚未入账'
              : '部分完成，还有失败项',
          message:
              '重试会沿用同一小票号「${r.receiptId}」与同一份小票内容，只重新执行未成功的步骤；已成功的步骤不会重复入账。',
          icon: Icons.pending_actions_outlined,
        ),
      );
      notes.add(const SizedBox(height: 12));
    } else if (r.receiptStatus == ReceiptStatus.partial ||
        r.receiptStatus == ReceiptStatus.draft) {
      notes.add(
        PurchaseBanner(
          key: const ValueKey<String>('receipt-no-retry-banner'),
          tone: PurchaseTone.warning,
          title: '不能继续重试这张小票',
          message: r.undoneSteps.isNotEmpty
              ? '这张小票有已撤销的步骤，服务端不允许继续入账。需要的话请返回重新填写一张新小票。'
              : '这张小票目前没有可重试的失败项。可以点右上角刷新查看最新结果。',
          icon: Icons.block_outlined,
        ),
      );
      notes.add(const SizedBox(height: 12));
    }

    return <Widget>[
      if (notes.isNotEmpty) ...notes,
      Card(
        key: const ValueKey<String>('receipt-summary-card'),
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
                      r.merchantLabel,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  PurchaseStatusPill(
                    label: receiptStatusLabel(r.receiptStatus),
                    tone: toneForReceiptStatus(r.status),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                r.outcomeHeadline,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: <Widget>[
                  Text('实付 ${formatCents(r.paidCents)}'),
                  Text('商品 $items.length 行'),
                  Text('版本 v${r.version}'),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '小票号：${r.receiptId}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (r.idempotent) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  '这次是重复提交的回放：服务端返回了已保存的结果，没有重复写入。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              if ((r.txnId ?? '').trim().isNotEmpty) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  '关联交易：${r.txnId}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      if (r.canRetry) ...<Widget>[
        FilledButton.icon(
          key: const ValueKey<String>('retry-failed-button'),
          onPressed: _busy ? null : _retryFailedSteps,
          icon: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.replay),
          label: Text(
            _submitting ? '正在重试失败项…' : '重试失败项（${r.retryableSteps.length} 项）',
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '只会重新执行失败或未完成的步骤；同一小票号与同一份小票内容会原样复用。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 16),
      ],
      PurchaseStepsSection(receipt: r),
      const SizedBox(height: 16),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: <Widget>[
          if (r.canUndo)
            OutlinedButton.icon(
              key: const ValueKey<String>('undo-receipt-button'),
              style: OutlinedButton.styleFrom(
                foregroundColor: cs.error,
                side: BorderSide(color: cs.error.withValues(alpha: 0.6)),
              ),
              onPressed: _busy ? null : _confirmUndoReceipt,
              icon: _undoing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.undo),
              label: Text(_undoing ? '正在撤销…' : '撤销这张小票'),
            ),
          if (r.receiptStatus == ReceiptStatus.undone ||
              (r.receiptStatus == ReceiptStatus.partial &&
                  r.undoneSteps.isNotEmpty))
            FilledButton.tonalIcon(
              key: const ValueKey<String>('start-new-receipt-button'),
              onPressed: _busy ? null : _returnToEdit,
              icon: const Icon(Icons.note_add_outlined),
              label: const Text('重新记一张小票'),
            ),
        ],
      ),
      if (_fatal) ...<Widget>[
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonalIcon(
            key: const ValueKey<String>('return-to-edit-button'),
            onPressed: _busy ? null : _returnToEdit,
            icon: const Icon(Icons.edit_outlined),
            label: const Text('返回修改'),
          ),
        ),
      ],
      const SizedBox(height: 16),
      PurchaseBanner(
        tone: PurchaseTone.neutral,
        icon: Icons.lock_outline,
        title: '金额与账目只有你自己可见',
        message: '小票号、金额、支付方式、账目与凭证不会展示给家人。家人只能看到购物清单的商品名称、数量和状态（可在购物清单结果页打开「家人视图」）。',
      ),
    ];
  }

  List<Widget> _buildPendingCard(BuildContext context, PendingReceipt pending) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final merchant = (pending.merchantLabels ?? '').trim();
    return <Widget>[
      Card(
        key: const ValueKey<String>('pending-receipt-card'),
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(Icons.hourglass_top, color: cs.tertiary, size: 22),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '上次提交还没有确认结果',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '小票号：${pending.receiptId}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '${merchant.isEmpty ? '未填写商户' : merchant} · 实付 ${formatCents(pending.paidCents ?? 0)}',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 10),
              const Text(
                '可能是网络中断或服务端暂时不可用。点「重试提交」会沿用同一小票号与同一份小票内容继续这次提交，不会重复记账；也可以先刷新查看是否已经入账。',
              ),
              if ((pending.lastError ?? '').trim().isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  '上次错误：${pending.lastError}',
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    key: const ValueKey<String>('retry-pending-submit-button'),
                    onPressed: _busy ? null : _retryPending,
                    icon: _submitting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.replay),
                    label: Text(_submitting ? '正在提交…' : '重试提交（同一小票号）'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('refresh-receipt-button'),
                    onPressed: _busy || _reloading
                        ? null
                        : () => _loadReceipt(),
                    icon: const Icon(Icons.refresh),
                    label: const Text('刷新结果'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey<String>('pending-return-to-edit-button'),
                  onPressed: _busy ? null : _returnToEdit,
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('返回修改小票内容'),
                ),
              ),
              Text(
                '请不要另开一张小票重复记录这同一张小票；直接重试或刷新确认即可。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    ];
  }
}

class _ReceiptLoadingView extends StatelessWidget {
  const _ReceiptLoadingView();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 36),
      child: Column(
        children: <Widget>[
          CircularProgressIndicator(),
          SizedBox(height: 12),
          Text('正在读取小票结果…'),
        ],
      ),
    );
  }
}
