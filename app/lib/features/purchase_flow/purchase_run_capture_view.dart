// ignore_for_file: deprecated_member_use, use_build_context_synchronously
// 「本次买了什么」填写区：把计划清单变成实际买到数量，可选替代品、临时加购与小票金额。
//
// 流程：核对并记账 → 预览（金额校验、可选关联哪笔交易）→ 本地暂存待确认提交 →
// 进入小票结果页真正 commit（重试沿用同一 receipt_id 与规范化 payload）。
// 或：只更新清单，不记账 → 直接 match，不产生任何交易/库存/价格/小票记录。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_repository.dart';
import 'purchase_flow_widgets.dart';
import 'purchase_receipt_result_page.dart';

/// 打开填写区需要的全部输入：现有购物计划 [run] 与当前成员 [state]。
class PurchaseRunCaptureView extends StatefulWidget {
  const PurchaseRunCaptureView({
    super.key,
    required this.state,
    required this.run,
    this.onMatched,
    this.onAfterResult,
    this.onRunRefreshed,
    this.initialNotice,
  });

  final AppState state;

  /// 服务端返回的购物计划视图（含 items、version、status）。
  final ShoppingRun run;

  /// 「只更新清单，不记账」成功后回调（run 已变为 matched）。
  final ValueChanged<ShoppingRun>? onMatched;

  /// 从「小票结果页」返回后回调：父页面应重新拉取 run（可能已 matched）。
  final VoidCallback? onAfterResult;

  /// 本地补读/冲突重载后的 run 视图回调。
  final ValueChanged<ShoppingRun>? onRunRefreshed;

  /// 顶部提示（例如撤销后重新填写）。
  final String? initialNotice;

  @override
  State<PurchaseRunCaptureView> createState() => _PurchaseRunCaptureViewState();
}

class _CaptureLine {
  _CaptureLine(this.item)
    : directQty = TextEditingController(
        text: formatQty(item.plannedQty > 0 ? item.plannedQty : 1),
      ),
      directPrice = TextEditingController(),
      substituteName = TextEditingController(),
      substituteQty = TextEditingController(),
      substitutePrice = TextEditingController();

  final RunItem item;
  final TextEditingController directQty;
  final TextEditingController directPrice;
  final TextEditingController substituteName;
  final TextEditingController substituteQty;
  final TextEditingController substitutePrice;
  bool useSubstitute = false;
  bool savePantry = false;

  void dispose() {
    directQty.dispose();
    directPrice.dispose();
    substituteName.dispose();
    substituteQty.dispose();
    substitutePrice.dispose();
  }
}

class _ExtraLine {
  final Key key = UniqueKey();
  final TextEditingController name = TextEditingController();
  final TextEditingController qty = TextEditingController(text: '1');
  final TextEditingController price = TextEditingController();
  bool savePantry = false;

  void dispose() {
    name.dispose();
    qty.dispose();
    price.dispose();
  }
}

class _BuiltLine {
  const _BuiltLine({
    required this.title,
    required this.qty,
    required this.priceCents,
    required this.unit,
    required this.shoppingItemId,
    required this.substituteForShoppingItemId,
    required this.savePantry,
  });

  final String title;
  final num qty;
  final int? priceCents;
  final String? unit;
  final String? shoppingItemId;
  final String? substituteForShoppingItemId;
  final bool savePantry;

  bool get isSubstitute => substituteForShoppingItemId != null;
  bool get isExtra =>
      shoppingItemId == null && substituteForShoppingItemId == null;
}

class _BuiltLines {
  const _BuiltLines(this.lines);

  final List<_BuiltLine> lines;

  int get boughtCount => lines.where((l) => l.shoppingItemId != null).length;
  int get substituteCount => lines.where((l) => l.isSubstitute).length;
  int get extraCount => lines.where((l) => l.isExtra).length;

  String get summaryText {
    final parts = <String>[];
    if (boughtCount > 0) parts.add('买到 $boughtCount 行');
    if (substituteCount > 0) parts.add('替代品 $substituteCount 行');
    if (extraCount > 0) parts.add('临时加购 $extraCount 行');
    return parts.isEmpty ? '没有买到任何东西' : parts.join(' · ');
  }
}

class _AmountInput {
  const _AmountInput({
    required this.paidCents,
    required this.subtotalCents,
    required this.discountCents,
    required this.surchargeCents,
  });

  final int paidCents;
  final int? subtotalCents;
  final int discountCents;
  final int surchargeCents;
}

class _PreviewDecision {
  const _PreviewDecision({this.transactionChoice});

  /// null（不发送，走服务端默认）、'auto'、'new' 或 {'transaction_id': id}。
  final Object? transactionChoice;
}

class _FormProblem implements Exception {
  const _FormProblem(this.message);

  final String message;
}

class _PurchaseRunCaptureViewState extends State<PurchaseRunCaptureView> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final PurchaseFlowRepository _repo;

  late ShoppingRun _run;
  late String _receiptId;
  late List<_CaptureLine> _lines;
  List<_ExtraLine> _extras = <_ExtraLine>[];
  late DateTime _occurred;

  final TextEditingController _merchant = TextEditingController();
  final TextEditingController _paid = TextEditingController();
  final TextEditingController _subtotal = TextEditingController();
  final TextEditingController _discount = TextEditingController();
  final TextEditingController _surcharge = TextEditingController();
  final TextEditingController _note = TextEditingController();
  bool _releaseRemaining = false;

  bool _submitting = false;
  String? _formError;
  List<PurchaseIssue> _issues = const <PurchaseIssue>[];
  String? _notice;
  PurchasePreview? _preview;

  @override
  void initState() {
    super.initState();
    _repo = PurchaseFlowRepository(widget.state);
    _run = widget.run;
    _receiptId = _repo.newReceiptId();
    _occurred = DateTime.now();
    _notice = widget.initialNotice;
    _lines = <_CaptureLine>[
      for (final item in _run.plannedItems) _CaptureLine(item),
    ];
  }

  @override
  void didUpdateWidget(covariant PurchaseRunCaptureView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.run.runId != widget.run.runId) {
      _resetForRun(widget.run);
    } else if (oldWidget.run.version != widget.run.version &&
        oldWidget.run.version != _run.version) {
      _adoptRun(widget.run);
    }
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    for (final extra in _extras) {
      extra.dispose();
    }
    _merchant.dispose();
    _paid.dispose();
    _subtotal.dispose();
    _discount.dispose();
    _surcharge.dispose();
    _note.dispose();
    super.dispose();
  }

  void _initLines() {
    _lines = <_CaptureLine>[
      for (final item in _run.plannedItems) _CaptureLine(item),
    ];
  }

  void _resetForRun(ShoppingRun run) {
    for (final line in _lines) {
      line.dispose();
    }
    for (final extra in _extras) {
      extra.dispose();
    }
    _extras = <_ExtraLine>[];
    _run = run;
    _receiptId = _repo.newReceiptId();
    _formError = null;
    _issues = const <PurchaseIssue>[];
    _preview = null;
    _initLines();
  }

  /// 采用更新的 run 视图。清单项本身没变时保留已经填写的数量与开关。
  void _adoptRun(ShoppingRun fresh) {
    String sigOf(ShoppingRun r) => r.plannedItems
        .map((e) => '${e.id}|${e.title}|${e.qtyText}|${e.plannedQty}')
        .join('\n');
    if (sigOf(fresh) != sigOf(_run)) {
      for (final line in _lines) {
        line.dispose();
      }
      _run = fresh;
      _initLines();
    } else {
      _run = fresh;
    }
  }

  String _normalizeTitle(String raw) =>
      raw.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  String _formatOccurred(DateTime d) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  String _unitOf(RunItem item) {
    final suffix = qtySuffixOf(item.qtyText);
    if (suffix.isNotEmpty) return suffix;
    return (item.unit ?? '').trim();
  }

  String? _positiveQtyError(String raw, String label) {
    final err = qtyInputError(raw, label: label, allowZero: false);
    if (err != null) return err;
    final v = num.tryParse(raw.trim());
    if (v == null || v <= 0) return '$label要大于 0';
    return null;
  }

  int? _optionalPrice(TextEditingController c, String label) {
    final raw = c.text.trim();
    if (raw.isEmpty) return null;
    final cents = parseYuanToCents(raw);
    if (cents == null) {
      throw _FormProblem('$label格式不对：请输入数字，最多两位小数。');
    }
    return cents;
  }

  _BuiltLines _buildLines() {
    final out = <_BuiltLine>[];
    final plannedTitles = <String>{
      for (final line in _lines) _normalizeTitle(line.item.title),
    };
    for (final line in _lines) {
      final item = line.item;
      final unit = _unitOf(item);
      final direct = num.tryParse(line.directQty.text.trim()) ?? 0;
      final directText = line.directQty.text.trim();
      final directPriceText = line.directPrice.text.trim();
      if (direct > 0 && directText.isEmpty) {
        throw _FormProblem('请填写「${item.title}」实际买到的数量。');
      }
      if (direct <= 0 && directPriceText.isNotEmpty) {
        throw _FormProblem('「${item.title}」填了金额，但实际买到数量是 0：请填写买到数量，或清空金额。');
      }
      if (line.useSubstitute) {
        final subRaw = line.substituteQty.text.trim();
        final sub = subRaw.isEmpty ? 0 : (num.tryParse(subRaw) ?? 0);
        if (sub <= 0) {
          throw _FormProblem(
            '「${item.title}」已打开「买了替代品」，但替代品数量是 0：请填写替代数量，或关掉这个开关。',
          );
        }
        final name = line.substituteName.text.trim();
        if (name.isEmpty) {
          throw _FormProblem('请填写「${item.title}」的替代品名称。');
        }
        final price = _optionalPrice(
          line.substitutePrice,
          '「${item.title}」替代品的金额',
        );
        out.add(
          _BuiltLine(
            title: name,
            qty: sub,
            priceCents: price,
            unit: unit.isEmpty ? null : unit,
            shoppingItemId: null,
            substituteForShoppingItemId: item.matchReference,
            savePantry: line.savePantry,
          ),
        );
      }
      if (direct > 0) {
        final price = _optionalPrice(line.directPrice, '「${item.title}」的金额');
        out.add(
          _BuiltLine(
            title: item.title.trim(),
            qty: direct,
            priceCents: price,
            unit: unit.isEmpty ? null : unit,
            shoppingItemId: item.matchReference,
            substituteForShoppingItemId: null,
            savePantry: line.savePantry,
          ),
        );
      }
    }
    final seenExtras = <String>{};
    for (final extra in _extras) {
      final name = extra.name.text.trim();
      final qty = num.tryParse(extra.qty.text.trim()) ?? 0;
      if (name.isEmpty) {
        throw const _FormProblem('临时加购需要填写商品名称。');
      }
      if (qty <= 0) {
        throw _FormProblem('临时加购「$name」的数量要大于 0。');
      }
      final norm = _normalizeTitle(name);
      if (plannedTitles.contains(norm)) {
        throw _FormProblem('「$name」已经在购物清单里：请直接调整上面那一行的买到数量，不要重复作为临时加购。');
      }
      if (!seenExtras.add(norm)) {
        throw _FormProblem('临时加购里的「$name」重复了，请合并成一行。');
      }
      out.add(
        _BuiltLine(
          title: name,
          qty: qty,
          priceCents: _optionalPrice(extra.price, '「$name」的金额'),
          unit: null,
          shoppingItemId: null,
          substituteForShoppingItemId: null,
          savePantry: extra.savePantry,
        ),
      );
    }
    return _BuiltLines(out);
  }

  _AmountInput _readAmounts() {
    final paid = parseYuanToCents(_paid.text) ?? 0;
    if (paid <= 0) {
      throw const _FormProblem('请填写实付金额（必须大于 0）。');
    }
    final subtotalRaw = _subtotal.text.trim();
    final int? subtotal = subtotalRaw.isEmpty
        ? null
        : parseYuanToCents(subtotalRaw);
    if (subtotalRaw.isNotEmpty && subtotal == null) {
      throw const _FormProblem('商品小计格式不对：请输入数字，最多两位小数。');
    }
    final int discount = _discount.text.trim().isEmpty
        ? 0
        : (parseYuanToCents(_discount.text) ?? 0);
    final int surcharge = _surcharge.text.trim().isEmpty
        ? 0
        : (parseYuanToCents(_surcharge.text) ?? 0);
    if (subtotal != null) {
      final expected = expectedPaidCents(
        subtotalCents: subtotal,
        discountCents: discount,
        surchargeCents: surcharge,
      );
      if (expected != null && expected != paid) {
        throw _FormProblem(
          '金额对不上：商品小计 ${formatCents(subtotal)} − 优惠 ${formatCents(discount)} + 附加费 ${formatCents(surcharge)} = ${formatCents(expected)}，'
          '但实付填的是 ${formatCents(paid)}。请改成一致后再核对入账；如果只是金额填错，先修正再试。',
        );
      }
    }
    return _AmountInput(
      paidCents: paid,
      subtotalCents: subtotal,
      discountCents: discount,
      surchargeCents: surcharge,
    );
  }

  bool _validateForm() {
    return _formKey.currentState?.validate() ?? false;
  }

  void _setFormProblem(String message, {List<PurchaseIssue>? issues}) {
    setState(() {
      _formError = message;
      _issues = issues ?? const <PurchaseIssue>[];
    });
  }

  Future<void> _pickOccurredAt() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: _occurred.isAfter(now) ? now : _occurred,
      firstDate: DateTime(now.year - 3),
      lastDate: now.add(const Duration(days: 1)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_occurred),
    );
    if (!mounted) return;
    final t = time ?? TimeOfDay.fromDateTime(_occurred);
    setState(() {
      _occurred = DateTime(date.year, date.month, date.day, t.hour, t.minute);
    });
  }

  Future<void> _refreshRunAfterConflict() async {
    try {
      final fresh = await _repo.fetchRun(_run.runId);
      if (!mounted) return;
      setState(() {
        _adoptRun(fresh);
        _submitting = false;
        _formError = null;
        _issues = const <PurchaseIssue>[];
        _notice = fresh.isOpen
            ? '购物清单刚被更新过（当前版本 v${fresh.version}），已载入最新内容，请确认数量后再提交。'
            : null;
      });
      widget.onRunRefreshed?.call(fresh);
      if (!fresh.isOpen) {
        widget.onMatched?.call(fresh);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = '购物清单已被更新，但重新载入失败，请下拉刷新后再试。';
      });
    }
  }

  // ---- 只更新清单，不记账 ----

  Future<void> _onMatchOnly() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    if (!_validateForm()) {
      _setFormProblem('请先修正标红的输入项。');
      return;
    }
    final _BuiltLines built;
    try {
      built = _buildLines();
    } on _FormProblem catch (e) {
      _setFormProblem(e.message);
      return;
    }
    final lines = <MatchLineDraft>[
      for (final l in built.lines)
        MatchLineDraft(
          title: l.title,
          qty: l.qty,
          shoppingItemId: l.shoppingItemId,
          substituteForShoppingItemId: l.substituteForShoppingItemId,
        ),
    ];
    if (lines.isEmpty) {
      _setFormProblem(
        '买到的数量都是 0：如果确实一样都没买到，不需要确认清单；'
        '只想让没买到的商品释放认领，请在「家庭 → 购物」里处理。',
      );
      return;
    }
    setState(() {
      _submitting = true;
      _formError = null;
      _issues = const <PurchaseIssue>[];
      _notice = null;
    });
    try {
      final matched = await _repo.matchRun(
        _run.runId,
        buildMatchBody(
          expectedVersion: _run.version,
          lines: lines,
          releaseRemainingClaims: _releaseRemaining,
          receiptId: null,
        ),
      );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _run = matched;
        _notice = null;
      });
      widget.onRunRefreshed?.call(matched);
      widget.onMatched?.call(matched);
    } on PurchaseFlowFailure catch (f) {
      if (!mounted) return;
      if (f.code == 'version_conflict' ||
          f.code == 'run_already_matched' ||
          f.code == 'run_undone') {
        await _refreshRunAfterConflict();
      } else {
        setState(() {
          _submitting = false;
          _formError = f.displayMessage;
          _issues = f.issues;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = PurchaseFlowFailure.from(e).displayMessage;
      });
    }
  }

  // ---- 核对并记账 ----

  Future<void> _onPreviewAndCommit() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    if (!_validateForm()) {
      _setFormProblem('请先修正标红的输入项。');
      return;
    }
    final _BuiltLines built;
    final _AmountInput amounts;
    try {
      built = _buildLines();
      amounts = _readAmounts();
    } on _FormProblem catch (e) {
      _setFormProblem(e.message);
      return;
    }
    if (built.lines.isEmpty) {
      _setFormProblem('没有任何买到或替代的商品：如果全部没买到，不必记账；只想更新清单请把数量填 0 后点「只更新清单，不记账」。');
      return;
    }
    final merchant = _merchant.text.trim();
    final note = _note.text.trim();
    final occurredIso = _occurred.toIso8601String();
    final draft = ReceiptPayloadDraft(
      receiptId: _receiptId,
      occurredAt: occurredIso,
      paidCents: amounts.paidCents,
      items: <ReceiptLineDraft>[
        for (final l in built.lines)
          ReceiptLineDraft(
            name: l.title,
            qty: formatQty(l.qty),
            unit: l.unit,
            lineTotalCents: l.priceCents,
            savePantry: l.savePantry,
            recordPrice: l.priceCents != null,
            shoppingItemId: l.shoppingItemId,
            substituteForShoppingItemId: l.substituteForShoppingItemId,
          ),
      ],
      merchant: merchant.isEmpty ? null : merchant,
      subtotalCents: amounts.subtotalCents,
      discountCents: amounts.discountCents,
      surchargeCents: amounts.surchargeCents,
      note: note.isEmpty ? null : note,
      runId: _run.runId,
      releaseRemainingClaims: _releaseRemaining,
    );
    setState(() {
      _submitting = true;
      _formError = null;
      _issues = const <PurchaseIssue>[];
      _notice = null;
    });
    PurchasePreview preview;
    try {
      preview = await _repo.previewReceipt(draft.toJson(), saveDraft: false);
    } on PurchaseFlowFailure catch (f) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = f.displayMessage;
        _issues = f.issues;
      });
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = PurchaseFlowFailure.from(e).displayMessage;
      });
      return;
    }
    if (!mounted) return;
    // 预览成功后再弹确认框；此时释放 busy，由弹框负责确认一次的防抖。
    setState(() {
      _submitting = false;
      _preview = preview;
      _issues = preview.allIssues;
    });
    final decision = await _showPreviewDialog(preview, built);
    if (!mounted || decision == null || _submitting) return;

    final request = <String, dynamic>{
      ...preview.payload,
      'receipt_id': _receiptId,
      'steps': preview.steps.isNotEmpty
          ? List<dynamic>.of(preview.steps)
          : List<dynamic>.of(kPurchaseReceiptSteps),
      if (decision.transactionChoice != null)
        'transaction_choice': decision.transactionChoice,
    };
    final pending = PendingReceipt(
      receiptId: _receiptId,
      request: request,
      runId: _run.runId,
      savedAt: DateTime.now().toIso8601String(),
      phase: 'sending',
      lastError: null,
      lastStatus: 'sending',
      merchantLabels: merchant.isEmpty ? null : merchant,
      paidCents: amounts.paidCents,
      occurredAt: occurredIso,
      steps: const <String>[],
    );
    setState(() => _submitting = true);
    try {
      // 先把「同一 voucher + 同一 payload」写到本机，再发请求：
      // 即使进程被杀，重新打开也能从待确认列表继续，不会换号重记。
      await _repo.putPending(pending);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = '无法在本机保存待确认提交，因此没有发起记账（避免网络恢复后重复记账）。请稍后重试。';
      });
      return;
    }
    if (!mounted) return;
    bool? regenerate;
    try {
      regenerate = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => PurchaseReceiptResultPage(
            state: widget.state,
            receiptId: _receiptId,
            pending: pending,
            autoSubmit: true,
            runId: _run.runId,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _submitting = false;
          if (regenerate == true) _receiptId = _repo.newReceiptId();
        });
      }
    }
    widget.onAfterResult?.call();
  }

  Future<_PreviewDecision?> _showPreviewDialog(
    PurchasePreview preview,
    _BuiltLines built,
  ) {
    final candidates = preview.transactionCandidates
        .where((c) => (c.claimedByReceiptId ?? '').trim().isEmpty)
        .toList();
    final blocking = !preview.ok || preview.allIssues.isNotEmpty;
    String? initialChoice;
    if (candidates.length == 1) initialChoice = 'auto';
    if (candidates.length > 1) initialChoice = 'new';
    final merchant = asString(preview.payload['merchant']).trim();

    return showDialog<_PreviewDecision>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        String? choice = initialChoice;
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final canConfirm =
                !blocking && (candidates.isEmpty || choice != null);
            return AlertDialog(
              title: const Text('核对后记账'),
              content: SizedBox(
                width: double.maxFinite,
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '${merchant.isEmpty ? '未填写商户' : merchant} · 实付 ${formatCents(preview.amounts.paidCents)}',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      _AmountSummary(amounts: preview.amounts),
                      const SizedBox(height: 8),
                      Text(
                        '共 ${built.lines.length} 行：${built.summaryText}',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      if (preview.warningTexts.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 8),
                        PurchaseBanner(
                          title: '提醒（不影响入账）',
                          message: preview.warningTexts.join('\n'),
                          tone: PurchaseTone.info,
                          icon: Icons.info_outline,
                        ),
                      ],
                      if (blocking) ...<Widget>[
                        const SizedBox(height: 8),
                        PurchaseBanner(
                          title: '金额校验没通过，不能入账',
                          message: preview.allIssues.isEmpty
                              ? '请返回检查实付金额与商品金额。'
                              : preview.allIssues
                                    .map((i) => '· ${i.displayText}')
                                    .join('\n'),
                          tone: PurchaseTone.error,
                          icon: Icons.error_outline,
                        ),
                      ],
                      if (preview.pendingPaymentEvents.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 8),
                        PurchaseBanner(
                          message:
                              '发现 ${preview.pendingPaymentEvents.length} 条待确认支付通知（同额同日）。'
                              '入账时会优先补充到对应交易上，不会重复记一笔支出。',
                          tone: PurchaseTone.info,
                          icon: Icons.pending_actions_outlined,
                        ),
                      ],
                      if (candidates.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 12),
                        Text(
                          '这笔钱怎么记账？',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 6),
                        if (candidates.length > 1)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              '发现多笔同额同日交易。默认新建一笔；如果就是其中某一笔，请点选它，避免重复记账。',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: <Widget>[
                            if (candidates.length == 1)
                              ChoiceChip(
                                key: const ValueKey('txn-choice-auto'),
                                label: const Text('自动关联同额交易'),
                                selected: choice == 'auto',
                                onSelected: (_) =>
                                    setDialogState(() => choice = 'auto'),
                              ),
                            ChoiceChip(
                              key: const ValueKey('txn-choice-new'),
                              label: const Text('新建一笔交易'),
                              selected: choice == 'new',
                              onSelected: (_) =>
                                  setDialogState(() => choice = 'new'),
                            ),
                            for (final c in candidates)
                              ChoiceChip(
                                key: ValueKey('txn-choice-${c.id}'),
                                label: Text(
                                  '关联：${_candidateLabel(c, preview.amounts.paidCents)}',
                                ),
                                selected: choice == 'txn:${c.id}',
                                onSelected: (_) => setDialogState(
                                  () => choice = 'txn:${c.id}',
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('返回修改'),
                ),
                FilledButton(
                  key: const ValueKey('confirm-commit-button'),
                  onPressed: canConfirm
                      ? () {
                          Object? transactionChoice;
                          if (candidates.isNotEmpty && choice != null) {
                            if (choice == 'auto' || choice == 'new') {
                              transactionChoice = choice;
                            } else if (choice!.startsWith('txn:')) {
                              transactionChoice = <String, dynamic>{
                                'transaction_id': choice!.substring(4),
                              };
                            }
                          }
                          Navigator.of(dialogContext).pop(
                            _PreviewDecision(
                              transactionChoice: transactionChoice,
                            ),
                          );
                        }
                      : null,
                  child: const Text('确认记账并更新清单'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  String _candidateLabel(TransactionCandidate c, int fallbackPaidCents) {
    final when = c.occurredAt.length >= 16
        ? '${c.occurredAt.substring(5, 10)} ${c.occurredAt.substring(11, 16)}'
        : c.occurredAt;
    final parts = <String>[
      if (when.trim().isNotEmpty) when.trim(),
      c.displayLabel,
      formatCents(c.amountCents ?? fallbackPaidCents),
    ];
    return parts.join(' · ');
  }

  void _addExtra() {
    setState(() {
      _extras = <_ExtraLine>[..._extras, _ExtraLine()];
    });
  }

  void _removeExtra(_ExtraLine extra) {
    setState(() {
      _extras = <_ExtraLine>[..._extras]..remove(extra);
    });
    extra.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _submitting;

    if (!_run.isOpen) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
            PurchaseBanner(
              message: _notice!.trim(),
              tone: PurchaseTone.info,
              icon: Icons.info_outline,
            ),
            const SizedBox(height: 12),
          ],
          PurchaseBanner(
            title: '这份清单已经确认过了',
            message:
                '当前状态：${shoppingRunStatusLabel(_run.runStatus)}。不能再重复提交；下面是已确认的结果。',
            tone: PurchaseTone.warning,
            icon: Icons.lock_outline,
          ),
          const SizedBox(height: 12),
          PurchaseRunItemsView(run: _run),
        ],
      );
    }

    final errLines = <String>[
      if ((_formError ?? '').trim().isNotEmpty) _formError!.trim(),
      ..._issues.map((i) => '· ${i.displayText}'),
    ];
    final canSubmit = !busy && _run.isOpen;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
          PurchaseBanner(
            message: _notice!.trim(),
            tone: PurchaseTone.info,
            icon: Icons.info_outline,
          ),
          const SizedBox(height: 12),
        ],
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '本次买了什么',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    PurchaseStatusPill(
                      label: shoppingRunStatusLabel(_run.runStatus),
                      tone: PurchaseTone.info,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  _run.title.trim().isEmpty ? '购物清单' : _run.title,
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  '逐行按实际买到修改数量：数量填 0 表示没买到，会留在「仍缺」里。'
                  '买了别的东西，打开「买了替代品」记替代品；清单外的商品记到「临时加购」。',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
        if (errLines.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          PurchaseBanner(
            key: const ValueKey('capture-error-banner'),
            title: '还不能提交',
            message: errLines.join('\n'),
            tone: PurchaseTone.error,
            icon: Icons.error_outline,
          ),
        ],
        const SizedBox(height: 16),
        Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _SectionTitle(
                icon: Icons.shopping_basket_outlined,
                title: '计划里的商品（${_lines.length}）',
              ),
              if (_lines.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 10),
                  child: PurchaseEmptyHint(
                    message: '这次清单里没有计划中的商品。可以直接在下面记录临时加购。',
                    icon: Icons.shopping_basket_outlined,
                  ),
                ),
              for (final line in _lines)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: _buildPlannedCard(line, canSubmit),
                ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('add-extra-button'),
                  onPressed: canSubmit ? _addExtra : null,
                  icon: const Icon(Icons.add),
                  label: const Text('添加临时加购'),
                ),
              ),
              if (_extras.isNotEmpty) ...<Widget>[
                const SizedBox(height: 4),
                const _SectionTitle(
                  icon: Icons.add_shopping_cart_outlined,
                  title: '临时加购（清单外）',
                ),
                for (final extra in _extras)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: _buildExtraCard(extra, canSubmit),
                  ),
              ],
              const SizedBox(height: 20),
              const _SectionTitle(
                icon: Icons.receipt_long_outlined,
                title: '小票与付款',
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const ValueKey('capture-merchant'),
                controller: _merchant,
                enabled: canSubmit,
                textInputAction: TextInputAction.next,
                inputFormatters: <TextInputFormatter>[
                  LengthLimitingTextInputFormatter(60),
                ],
                decoration: const InputDecoration(
                  labelText: '商户（选填）',
                  hintText: '例如：小区超市',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.storefront_outlined),
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  key: const ValueKey('pick-occurred-at'),
                  onPressed: canSubmit ? _pickOccurredAt : null,
                  icon: const Icon(Icons.event_outlined),
                  label: Text('购买时间：${_formatOccurred(_occurred)}'),
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const ValueKey('capture-paid'),
                controller: _paid,
                enabled: canSubmit,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(12),
                ],
                decoration: const InputDecoration(
                  labelText: '实付金额（元）',
                  hintText: '小票上实际付的钱',
                  border: OutlineInputBorder(),
                  prefixText: '¥ ',
                ),
                validator: (v) =>
                    yuanInputError(v ?? '', label: '实付金额', allowEmpty: false),
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: const ValueKey('capture-subtotal'),
                controller: _subtotal,
                enabled: canSubmit,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(12),
                ],
                decoration: const InputDecoration(
                  labelText: '商品小计（元，选填）',
                  helperText: '填了会校验：小计 − 优惠 + 附加费 = 实付',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                  prefixText: '¥ ',
                ),
                validator: (v) => yuanInputError(v ?? '', label: '商品小计'),
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: const ValueKey('capture-discount'),
                controller: _discount,
                enabled: canSubmit,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(12),
                ],
                decoration: const InputDecoration(
                  labelText: '优惠金额（元，选填）',
                  border: OutlineInputBorder(),
                  prefixText: '− ¥ ',
                ),
                validator: (v) => yuanInputError(v ?? '', label: '优惠金额'),
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: const ValueKey('capture-surcharge'),
                controller: _surcharge,
                enabled: canSubmit,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(12),
                ],
                decoration: const InputDecoration(
                  labelText: '附加费（元，选填）',
                  hintText: '例如打包袋、配送费',
                  border: OutlineInputBorder(),
                  prefixText: '+ ¥ ',
                ),
                validator: (v) => yuanInputError(v ?? '', label: '附加费'),
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: const ValueKey('capture-note'),
                controller: _note,
                enabled: canSubmit,
                maxLines: 2,
                inputFormatters: <TextInputFormatter>[
                  LengthLimitingTextInputFormatter(200),
                ],
                decoration: const InputDecoration(
                  labelText: '备注（选填）',
                  hintText: '只写给自己看，不会出现在家庭视图里',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 4),
              CheckboxListTile(
                key: const ValueKey('release-remaining-checkbox'),
                value: _releaseRemaining,
                onChanged: canSubmit
                    ? (v) => setState(() => _releaseRemaining = v ?? false)
                    : null,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('仍缺的商品释放认领'),
                subtitle: const Text('确认后，没买到的商品会释放认领，家人可以重新认领。不勾选则继续由你认领。'),
              ),
              const SizedBox(height: 8),
              const PurchaseBanner(
                message:
                    '「核对并记账」会先预览金额，确认后同时更新清单并入账（交易、库存、价格、小票）。'
                    '只想更新买了什么、不记账，用「只更新清单，不记账」。'
                    '两者都只提交一次；重试失败项会沿用同一个小票号。',
                tone: PurchaseTone.info,
                icon: Icons.info_outline,
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const ValueKey('preview-commit-button'),
                onPressed: canSubmit ? _onPreviewAndCommit : null,
                icon: busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.receipt_long_outlined),
                label: const Text('核对并记账'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('match-only-button'),
                onPressed: canSubmit ? _onMatchOnly : null,
                icon: const Icon(Icons.checklist_outlined),
                label: const Text('只更新清单，不记账'),
              ),
              if (_preview != null && busy)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '正在提交，请勿重复点击……',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPlannedCard(_CaptureLine line, bool enabled) {
    final theme = Theme.of(context);
    final item = line.item;
    final unit = _unitOf(item);
    final plannedLabel = (item.qtyText ?? '').trim().isEmpty
        ? formatQty(item.plannedQty)
        : item.qtyText!.trim();
    return Card(
      key: ValueKey('capture-line-${item.id}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              item.title,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '原计划 $plannedLabel',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            TextFormField(
              key: ValueKey('direct-qty-${item.id}'),
              controller: line.directQty,
              enabled: enabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                LengthLimitingTextInputFormatter(8),
              ],
              decoration: InputDecoration(
                labelText: '实际买到数量',
                hintText: '0 表示没买到；买了替代品时这里一般填 0',
                helperMaxLines: 2,
                suffixText: unit.isEmpty ? null : unit,
                border: const OutlineInputBorder(),
              ),
              validator: (v) =>
                  qtyInputError(v ?? '', label: '实际买到数量', allowZero: true),
            ),
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('direct-price-${item.id}'),
              controller: line.directPrice,
              enabled: enabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                LengthLimitingTextInputFormatter(12),
              ],
              decoration: const InputDecoration(
                labelText: '这一行在小票上的金额（元，选填）',
                hintText: '不填就暂不记录这条价格',
                border: OutlineInputBorder(),
                prefixText: '¥ ',
              ),
              validator: (v) => yuanInputError(v ?? '', label: '这一行的金额'),
            ),
            SwitchListTile(
              key: ValueKey('substitute-switch-${item.id}'),
              value: line.useSubstitute,
              onChanged: enabled
                  ? (v) => setState(() => line.useSubstitute = v)
                  : null,
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('买了替代品'),
              subtitle: const Text('原商品没买到或买得不够，用别的东西代替'),
            ),
            if (line.useSubstitute) ...<Widget>[
              TextFormField(
                key: ValueKey('substitute-name-${item.id}'),
                controller: line.substituteName,
                enabled: enabled,
                textInputAction: TextInputAction.next,
                inputFormatters: <TextInputFormatter>[
                  LengthLimitingTextInputFormatter(60),
                ],
                decoration: const InputDecoration(
                  labelText: '替代品名称',
                  hintText: '例如：低脂牛奶',
                  border: OutlineInputBorder(),
                ),
                validator: (v) {
                  final sub = num.tryParse(line.substituteQty.text.trim()) ?? 0;
                  if (sub > 0 && (v ?? '').trim().isEmpty) {
                    return '请填写替代品名称';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: ValueKey('substitute-qty-${item.id}'),
                controller: line.substituteQty,
                enabled: enabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(8),
                ],
                decoration: InputDecoration(
                  labelText: '替代品数量',
                  hintText: '实际买到的替代品数量',
                  suffixText: unit.isEmpty ? null : unit,
                  border: const OutlineInputBorder(),
                ),
                validator: (v) {
                  if (!line.useSubstitute) return null;
                  final raw = (v ?? '').trim();
                  if (raw.isEmpty) return '请填写替代品数量';
                  return qtyInputError(raw, label: '替代品数量', allowZero: false);
                },
              ),
              const SizedBox(height: 8),
              TextFormField(
                key: ValueKey('substitute-price-${item.id}'),
                controller: line.substitutePrice,
                enabled: enabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(12),
                ],
                decoration: const InputDecoration(
                  labelText: '替代品金额（元，选填）',
                  border: OutlineInputBorder(),
                  prefixText: '¥ ',
                ),
                validator: (v) => yuanInputError(v ?? '', label: '替代品金额'),
              ),
              const SizedBox(height: 4),
            ],
            CheckboxListTile(
              key: ValueKey('pantry-${item.id}'),
              value: line.savePantry,
              onChanged: enabled
                  ? (v) => setState(() => line.savePantry = v ?? false)
                  : null,
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('同时放入食材库存'),
              subtitle: const Text('默认只记账；需要把买到的食物记入库存才勾选'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExtraCard(_ExtraLine extra, bool enabled) {
    final theme = Theme.of(context);
    return Card(
      key: ValueKey('extra-card-${extra.key}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '清单外商品',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  key: ValueKey('remove-extra-${extra.key}'),
                  tooltip: '移除这一行',
                  onPressed: enabled ? () => _removeExtra(extra) : null,
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            TextFormField(
              key: ValueKey('extra-name-${extra.key}'),
              controller: extra.name,
              enabled: enabled,
              textInputAction: TextInputAction.next,
              inputFormatters: <TextInputFormatter>[
                LengthLimitingTextInputFormatter(60),
              ],
              decoration: const InputDecoration(
                labelText: '商品名称',
                border: OutlineInputBorder(),
              ),
              validator: (v) => (v ?? '').trim().isEmpty ? '请填写商品名称' : null,
            ),
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('extra-qty-${extra.key}'),
              controller: extra.qty,
              enabled: enabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                LengthLimitingTextInputFormatter(8),
              ],
              decoration: const InputDecoration(
                labelText: '数量',
                border: OutlineInputBorder(),
              ),
              validator: (v) => _positiveQtyError(v ?? '', '数量'),
            ),
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('extra-price-${extra.key}'),
              controller: extra.price,
              enabled: enabled,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                LengthLimitingTextInputFormatter(12),
              ],
              decoration: const InputDecoration(
                labelText: '这一行的金额（元，选填）',
                helperText: '填了才会记这条价格',
                border: OutlineInputBorder(),
                prefixText: '¥ ',
              ),
              validator: (v) => yuanInputError(v ?? '', label: '这一行的金额'),
            ),
            CheckboxListTile(
              key: ValueKey('extra-pantry-${extra.key}'),
              value: extra.savePantry,
              onChanged: enabled
                  ? (v) => setState(() => extra.savePantry = v ?? false)
                  : null,
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('同时放入食材库存'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.icon, required this.title});

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: <Widget>[
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }
}

class _AmountSummary extends StatelessWidget {
  const _AmountSummary({required this.amounts});

  final ReceiptAmounts amounts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subtotal = amounts.subtotalCents;
    final rows = <String, String>{
      '商品小计': subtotal == null ? '未填' : formatCents(subtotal),
      '优惠': amounts.discountCents > 0
          ? '-${formatCents(amounts.discountCents)}'
          : formatCents(0),
      '附加费': amounts.surchargeCents > 0
          ? '+${formatCents(amounts.surchargeCents)}'
          : formatCents(0),
      '实付': formatCents(amounts.paidCents),
    };
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withAlpha(120),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final entry in rows.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(entry.key, style: theme.textTheme.bodySmall),
                  ),
                  Text(
                    entry.value,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: entry.key == '实付'
                          ? FontWeight.w700
                          : FontWeight.w500,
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
