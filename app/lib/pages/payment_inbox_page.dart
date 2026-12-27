// LifeOS v1.6 A 记账准确性核心 —— 支付事件收件箱页面。
//
// 用途：集中展示红包（金额未知待补）、自动扣款（金额未知或待确认）、转账、退款、
// 内部划转等待处理/已记录的 payment_events，并允许用户补金额入账、忽略或删除。
// 页面类 [PaymentInboxPage] 公开，路由集成由后续挂载方在 main.dart / profile_page 等处完成，
// 本文件不触碰 main.dart、profile_page.dart、action_page.dart 或 pubspec。
//
// 数据全部来自服务端 /api/payment-events（去重、幂等、是否计收支均由服务端裁决），
// 页面只调用 [PaymentInboxApi]（默认 PaymentInboxService.instance，测试可注入假实现）。

import 'dart:async';

import 'package:flutter/material.dart';

import '../features/after_sales/after_sales_create_page.dart';
import '../features/after_sales/after_sales_models.dart';
import '../services/app_state.dart';
import '../services/payment_inbox_service.dart';
import '../utils/payment_association.dart';
import '../utils/payment_review_ui.dart';
import '../widgets/ledger_payment_style.dart';
import '../widgets/payment_association_dialog.dart';
import '../widgets/txn_rule_preview_dialog.dart';
import 'reconcile_page.dart';

/// 支付事件收件箱：待补金额 / 待确认 / 已记录事件列表与处理操作。
class PaymentInboxPage extends StatefulWidget {
  const PaymentInboxPage({
    super.key,
    this.service,
    this.initialStatus = 'pending',
    this.title = '支付事件收件箱',
    this.reviewApi,
    this.state,
  });

  /// 注入的接口实现；为空时使用 [PaymentInboxService.instance]。
  final PaymentInboxApi? service;

  /// 初始筛选状态：pending / recorded / resolved / ignored / all。
  final String initialStatus;

  final String title;

  /// v1.9：本机待核对通知（review_queue_json + LLM 文本兜底）接口；为空时使用真实实现。
  final NativePaymentReviewApi? reviewApi;

  /// v1.9：记账状态（确认本机待核对通知入账走 AppState.saveTransaction）；为空时回退 [AppState.activeInstance]。
  final AppState? state;

  @override
  State<PaymentInboxPage> createState() => _PaymentInboxPageState();
}

class _PaymentInboxPageState extends State<PaymentInboxPage> {
  static const List<String> _statusTabs = [
    'pending',
    'recorded',
    'resolved',
    'ignored',
    'all',
  ];

  late final PaymentInboxApi _api;
  late String _status;
  List<PaymentEventItem> _items = const [];
  bool _loading = true;
  String? _error;
  final Set<String> _busy = <String>{};

  /// 弹窗/确认流程占用中的条目（防止连点打开多个确认框，或重复提交）。
  final Set<String> _flowBusy = <String>{};

  // ===== v1.9：本机待核对通知（原生 review_queue_json） =====
  late final NativePaymentReviewApi _reviewApi;
  AppState? _state;
  List<Map<String, dynamic>> _localReviews = const [];
  final Map<String, TextEditingController> _reviewAmountCtrls = {};
  final Map<String, String> _reviewDirections = {};
  final Map<String, String> _reviewKinds = {};
  final Map<String, String> _reviewCategories = {};
  final Map<String, PaymentAiParseResult> _reviewAiResults = {};
  final Set<String> _reviewAiBusy = <String>{};
  final Set<String> _reviewBusy = <String>{};
  // v2.0：核对即学习勾选状态（默认不勾选，只改本笔；勾选才预览并保存规则）。
  final Map<String, bool> _reviewLearn = <String, bool>{};
  bool _confirmAllServerBusy = false;

  @override
  void initState() {
    super.initState();
    _api = widget.service ?? PaymentInboxService.instance;
    _reviewApi = widget.reviewApi ?? NativePaymentReviewService.instance;
    _state = widget.state ?? AppState.activeInstance;
    _status = _statusTabs.contains(widget.initialStatus)
        ? widget.initialStatus
        : 'pending';
    _state?.addListener(_onAppStateChanged);
    _applyLocalReviews(_state?.paymentReviews ?? const [], initial: true);
    _load();
    _loadLocalReviews();
  }

  @override
  void dispose() {
    _state?.removeListener(_onAppStateChanged);
    for (final c in _reviewAmountCtrls.values) {
      c.dispose();
    }
    _reviewAmountCtrls.clear();
    super.dispose();
  }

  void _onAppStateChanged() {
    if (!mounted) return;
    _applyLocalReviews(_state?.paymentReviews ?? const []);
  }

  /// 从服务端/状态加载本机待核对通知（失败静默：保留当前列表，不阻塞支付事件列表）。
  Future<void> _loadLocalReviews() async {
    List<Map<String, dynamic>> items;
    try {
      final st = _state;
      if (st != null) {
        await st.syncPendingPaymentReviews();
        items = st.paymentReviews;
      } else {
        items = await _reviewApi.loadLocalReviews();
      }
    } catch (_) {
      items = _state?.paymentReviews ?? _localReviews;
    }
    if (!mounted) return;
    _applyLocalReviews(items);
  }

  int? _reviewAmountCentsOf(Map<String, dynamic> r) {
    final v = r['amount_cents'];
    if (v is num && v.isFinite) return v.round();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  void _applyLocalReviews(
    List<Map<String, dynamic>> items, {
    bool initial = false,
  }) {
    final normalized = normalizePaymentReviews(items);
    final liveIds = <String>{};
    for (final r in normalized) {
      final id = paymentReviewIdOf(r);
      liveIds.add(id);
      if (!_reviewAmountCtrls.containsKey(id)) {
        final cents = _reviewAmountCentsOf(r);
        _reviewAmountCtrls[id] = TextEditingController(
          text: cents != null && cents > 0 ? formatYuanFromCents(cents) : '',
        );
      }
      _reviewDirections.putIfAbsent(id, () {
        final d = (r['direction'] ?? '').toString().trim().toLowerCase();
        return (d == 'expense' || d == 'income') ? d : '';
      });
      _reviewKinds.putIfAbsent(
        id,
        () => (r['kind'] ?? '').toString().trim().toLowerCase() == 'transfer'
            ? 'transfer'
            : 'payment',
      );
      _reviewLearn.putIfAbsent(id, () => false);
    }
    for (final id in _reviewAmountCtrls.keys.toList()) {
      if (liveIds.contains(id)) continue;
      final ctrl = _reviewAmountCtrls.remove(id);
      _reviewDirections.remove(id);
      _reviewKinds.remove(id);
      _reviewCategories.remove(id);
      _reviewAiResults.remove(id);
      _reviewLearn.remove(id);
      if (ctrl != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => ctrl.dispose());
      }
    }
    if (initial) {
      _localReviews = normalized;
      return;
    }
    if (!mounted) return;
    setState(() => _localReviews = normalized);
  }

  void _removeLocalReviewItem(String id) {
    final next = _localReviews
        .where((r) => paymentReviewIdOf(r) != id)
        .toList();
    final ctrl = _reviewAmountCtrls.remove(id);
    _reviewDirections.remove(id);
    _reviewKinds.remove(id);
    _reviewCategories.remove(id);
    _reviewAiResults.remove(id);
    _reviewAiBusy.remove(id);
    _reviewLearn.remove(id);
    if (ctrl != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => ctrl.dispose());
    }
    if (!mounted) return;
    setState(() => _localReviews = next);
  }

  Map<String, dynamic>? _reviewById(String id) {
    for (final r in _localReviews) {
      if (paymentReviewIdOf(r) == id) return r;
    }
    return null;
  }

  String _reviewTitleOf(Map<String, dynamic> r) {
    final title = (r['title'] ?? '').toString().trim();
    if (title.isNotEmpty) return title;
    final summary = maskPaymentSummary(r['raw_summary'] ?? r['summary']);
    if (summary.isNotEmpty) return summary;
    return '本机通知';
  }

  String _reviewTimeText(Map<String, dynamic> r) {
    DateTime? dt = DateTime.tryParse((r['occurred_at'] ?? '').toString().trim())
        ?.toLocal();
    if (dt == null) {
      final post = r['post_time'];
      if (post is num && post > 0) {
        final ms = post > 100000000000 ? post.round() : (post * 1000).round();
        dt = DateTime.fromMillisecondsSinceEpoch(ms);
      }
    }
    if (dt == null) return '';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
  }

  IconData _reviewIcon(Map<String, dynamic> r) {
    final kind = (r['kind'] ?? '').toString().trim().toLowerCase();
    if (kind == 'transfer') return Icons.swap_horiz;
    if (kind == 'red_packet') return Icons.card_giftcard;
    if (kind == 'refund') return Icons.assignment_return_outlined;
    if (kind == 'auto_debit') return Icons.autorenew;
    if (kind == 'internal_move') return Icons.sync_alt;
    final pkg = '${r['package_name'] ?? ''} ${r['channel'] ?? ''}'
        .toLowerCase();
    if (pkg.contains('tencent.mm') ||
        pkg.contains('wechat') ||
        pkg.contains('微信')) {
      return Icons.chat_bubble_outline;
    }
    if (pkg.contains('alipay') || pkg.contains('支付宝'))
      return Icons.account_balance_wallet_outlined;
    if (pkg.contains('bank') || pkg.contains('银行'))
      return Icons.account_balance_outlined;
    return Icons.notifications_outlined;
  }

  void _showPageSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _aiParseReview(String id) async {
    if (_reviewAiBusy.contains(id) || _reviewBusy.contains(id)) return;
    final review = _reviewById(id);
    if (review == null) return;
    setState(() => _reviewAiBusy.add(id));
    PaymentAiParseResult? result;
    String? err;
    try {
      final st = _state;
      result = st != null
          ? await st.aiParsePaymentReview(review)
          : await _reviewApi.aiParseReview(review);
    } catch (e) {
      err = _friendly(e);
    }
    if (!mounted) return;
    setState(() {
      _reviewAiBusy.remove(id);
      if (result != null) {
        _reviewAiResults[id] = result;
        final cents = result.amountCents;
        if (cents != null && cents > 0) {
          _reviewAmountCtrls[id]?.text = formatYuanFromCents(cents);
        }
        if (result.direction == 'expense' || result.direction == 'income') {
          _reviewDirections[id] = result.direction;
        }
        _reviewKinds[id] = result.kind == 'transfer' ? 'transfer' : 'payment';
        _reviewCategories[id] = result.effectiveCategory;
      }
    });
    if (result != null) {
      _showPageSnack('AI 已识别，请核对后点击「确认入账」');
    } else if (err != null) {
      _showPageSnack(err);
    }
  }

  Future<void> _confirmReview(String id) async {
    if (_reviewBusy.contains(id)) return;
    final cents = parseYuanInputToCents(_reviewAmountCtrls[id]?.text);
    if (cents == null) {
      _showPageSnack('请输入正确的金额（大于 0，最多两位小数）');
      return;
    }
    final dir = _reviewDirections[id] ?? '';
    if (dir != 'expense' && dir != 'income') {
      _showPageSnack('请选择方向（支出 / 收入）');
      return;
    }
    final st = _state;
    if (st == null) {
      _showPageSnack('未连接账本状态，无法确认入账，请返回记账页后重试');
      return;
    }
    setState(() => _reviewBusy.add(id));
    String msg;
    var ok = false;
    final transfer = (_reviewKinds[id] ?? 'payment') == 'transfer';
    // v2.3 B2：提交最终类型（消费/收入 ↔ 内部互转）与方向，不再沿用原通知里的旧 kind。
    final finalKind =
        paymentReviewFinalKind(direction: dir, transfer: transfer) ?? 'payment';
    final category = _reviewCategories[id] ?? (transfer ? '转账' : '其他');
    final aiUsed = _reviewAiResults.containsKey(id);
    try {
      await st.resolvePaymentReview(
        id,
        amount: cents / 100,
        type: dir,
        kind: finalKind,
        category: category,
        categorySource: aiUsed ? 'llm' : 'user',
      );
      ok = true;
      final effect = paymentReviewEffectText(dir, finalKind);
      msg = '已入账 ¥${formatYuanFromCents(cents)}（$effect）';
    } catch (e) {
      msg = _friendly(e);
    }
    final review = _reviewById(id);
    final shouldLearn =
        ok && (_reviewLearn[id] ?? false) && category.trim().isNotEmpty;
    if (!mounted) return;
    setState(() => _reviewBusy.remove(id));
    if (ok) _removeLocalReviewItem(id);
    _showPageSnack(msg);
    if (shouldLearn && mounted) {
      // 另选「以后同类也这样分」：先预览范围，确认后才保存本人规则（失败不阻塞已入账结果）。
      await previewAndSaveTxnRule(
        context,
        state: st,
        counterparty: review?['counterparty']?.toString(),
        merchant: review?['merchant']?.toString(),
        note: buildPaymentReviewParseText(review ?? const <String, dynamic>{}),
        category: category.trim(),
      );
    }
  }

  /// v2.0「这不是账单」：拉黑关键词 + ack 并移除本机待核对条目。
  Future<void> _rejectReviewAsBill(String id) async {
    if (_reviewBusy.contains(id)) return;
    final review = _reviewById(id);
    setState(() => _reviewBusy.add(id));
    String msg;
    var ok = false;
    try {
      final st = _state;
      if (st != null) {
        await st.rejectPaymentReviewAsBill(id, review: review);
      } else {
        await _reviewApi.ackReview(id);
      }
      ok = true;
      msg = '已忽略并拉黑该来源';
    } catch (e) {
      msg = _friendly(e);
    }
    if (!mounted) return;
    setState(() => _reviewBusy.remove(id));
    if (ok) _removeLocalReviewItem(id);
    _showPageSnack(msg);
  }

  /// v2.0：批量确认当前列表中有明确金额的待处理支付事件（缺金额事件仍需逐条补金额）。
  Future<void> _confirmAllServerEvents() async {
    if (_confirmAllServerBusy) return;
    final targets = _items
        .where(
          (e) =>
              e.isOpen &&
              e.kind != 'internal_move' &&
              e.amountCents != null &&
              !e.awaitingAmount,
        )
        .toList();
    if (targets.isEmpty) {
      _showPageSnack('没有可直接确认的事件（缺金额事件请逐条补金额）');
      return;
    }
    setState(() => _confirmAllServerBusy = true);
    var ok = 0;
    var needsChoice = 0;
    for (final item in targets) {
      try {
        await _api.resolveEvent(item.id);
        ok += 1;
      } on PaymentInboxApiException catch (e) {
        // 409 关联候选/冲突不能批量替用户选，提示逐条确认；其余失败不阻塞其余条目。
        if (PaymentAssociationIssue.tryParse(
              code: e.code,
              message: e.message,
              body: e.body,
            ) !=
            null) {
          needsChoice += 1;
        }
      } catch (_) {
        // 单条失败不阻塞其余
      }
    }
    if (!mounted) return;
    setState(() => _confirmAllServerBusy = false);
    _showPageSnack(
      needsChoice > 0
          ? '已确认 $ok 条；$needsChoice 条发现重复候选或关联冲突，请逐条确认'
          : '已确认 $ok 条支付事件',
    );
    await _load(silent: true);
    final st = _state;
    if (ok > 0 && st != null && st.isConfigured) {
      unawaited(st.syncAll());
      unawaited(st.refreshReconcileLight());
    }
  }

  Future<void> _ignoreReview(String id) async {
    if (_reviewBusy.contains(id)) return;
    // v2.3 B2：忽略前二次确认并说明影响（当前版本未支持撤销已忽略/已入账的支付事件）。
    final review = _reviewById(id);
    final kindRaw = _reviewKinds[id] ?? review?['kind']?.toString();
    final confirmed = await _confirm(
      title: '忽略这笔待核对？',
      content: paymentReviewIgnoreImpact(kind: kindRaw),
      actionLabel: '确认忽略',
    );
    if (confirmed != true || !mounted) return;
    setState(() => _reviewBusy.add(id));
    String msg;
    var ok = false;
    try {
      final st = _state;
      if (st != null) {
        await st.dismissPaymentReview(id);
      } else {
        await _reviewApi.ackReview(id);
      }
      ok = true;
      msg = '已忽略';
    } catch (e) {
      msg = _friendly(e);
    }
    if (!mounted) return;
    setState(() => _reviewBusy.remove(id));
    if (ok) _removeLocalReviewItem(id);
    _showPageSnack(msg);
  }

  String _friendly(Object e) {
    if (e is PaymentInboxApiException) return e.message;
    return '操作失败，请稍后重试';
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final items = await _api.listInbox(status: _status);
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (!silent) _error = _friendly(e);
      });
    }
  }

  void _changeStatus(String status) {
    if (_status == status) return;
    setState(() {
      _status = status;
      _items = const [];
      _error = null;
    });
    _load();
  }

  /// 仅当该支付事件已关联到「本人、已确认」的真实流水时才允许跟踪售后；
  /// 复用售后模块的来源校验，非本人/未确认/转账流水一律不显示入口。
  bool _canTrackAfterSales(PaymentEventItem item) {
    final st = _state;
    final id = item.linkedTxnId?.trim() ?? '';
    if (st == null || id.isEmpty) return false;
    return afterSalesSourceTxns(st).any((tx) => tx['id']?.toString() == id);
  }

  void _openAfterSales(PaymentEventItem item) {
    final st = _state;
    final id = item.linkedTxnId?.trim() ?? '';
    if (st == null || id.isEmpty) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => AfterSalesCreatePage(state: st, initialSourceTxnId: id),
      ),
    );
  }

  /// 执行一个会改动事件的异步操作：单条互斥、显示结果 SnackBar、随后静默刷新列表。
  /// action 返回 null 表示用户取消（不提示、不刷新、不写入）。
  Future<void> _perform(String id, Future<String?> Function() action) async {
    if (_busy.contains(id)) return;
    setState(() => _busy.add(id));
    String? msg;
    try {
      msg = await action();
    } catch (e) {
      msg = _friendly(e);
    }
    if (!mounted) return;
    setState(() => _busy.remove(id));
    if (msg == null) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
    await _load(silent: true);
    final st = _state;
    if (st != null && st.isConfigured) {
      unawaited(st.syncAll());
      unawaited(st.refreshReconcileLight());
    }
  }

  Future<bool?> _confirm({
    required String title,
    required String content,
    String actionLabel = '确认',
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(actionLabel),
          ),
        ],
      ),
    );
  }

  /// 补金额弹窗：返回用户确认的金额（分），取消返回 null。
  Future<int?> _showAmountDialog(PaymentEventItem item) {
    return showDialog<int>(
      context: context,
      builder: (_) => _AmountInputDialog(item: item),
    );
  }

  /// 单条互斥：确认弹窗 / 补金额弹窗打开期间也视为处理中，连点不产生第二次提交。
  Future<void> _runFlow(String id, Future<void> Function() body) async {
    if (_busy.contains(id) || _flowBusy.contains(id)) return;
    _flowBusy.add(id);
    try {
      await body();
    } finally {
      _flowBusy.remove(id);
    }
  }

  Future<void> _resolve(PaymentEventItem item) =>
      _runFlow(item.id, () => _resolveFlow(item));

  Future<void> _ignore(PaymentEventItem item) =>
      _runFlow(item.id, () => _ignoreFlow(item));

  Future<void> _delete(PaymentEventItem item) =>
      _runFlow(item.id, () => _deleteFlow(item));

  Future<void> _resolveFlow(PaymentEventItem item) async {
    if (item.awaitingAmount) {
      final cents = await _showAmountDialog(item);
      if (cents == null || !mounted) return;
      await _perform(
        item.id,
        () => _resolveWithAssociation(item, amountCents: cents),
      );
      return;
    }
    final kindLabel = paymentKindLabel(item.kind);
    final content = item.kind == 'internal_move'
        ? '内部划转只记录事件、不计收支，金额 ¥${formatYuanFromCents(item.amountCents)}。确认标记为已处理？'
        : '将按 ¥${formatYuanFromCents(item.amountCents)} 记为${item.isIncomeLedger ? '收入' : '支出'}（$kindLabel），是否继续？';
    final ok = await _confirm(title: '确认入账', content: content);
    if (ok != true || !mounted) return;
    await _perform(item.id, () => _resolveWithAssociation(item));
  }

  /// resolve 的 409 关联确认/冲突流程：首调不带 association；收到
  /// association_needs_confirmation / association_conflict 后弹出候选/差异/冲突，
  /// 用户明确选择后携带 association 重试；取消返回 null（不写入）。
  Future<String?> _resolveWithAssociation(
    PaymentEventItem item, {
    int? amountCents,
  }) async {
    Map<String, dynamic>? association;
    PaymentAssociationIssue? previousIssue;
    while (true) {
      try {
        await resolvePaymentEventWithAssociation(
          _api,
          item.id,
          amountCents: amountCents,
          association: association,
        );
        final action = association?['action'];
        final filled = amountCents != null && item.awaitingAmount;
        final amountText = amountCents == null
            ? ''
            : '已补金额 ¥${formatYuanFromCents(amountCents)}';
        if (action == 'skip') {
          return '已跳过，本次未生成或改动流水';
        }
        if (action == 'new') {
          return filled ? '$amountText 并新建流水入账' : '已新建流水并入账';
        }
        if (action == 'link') {
          return filled ? '$amountText 并关联到所选流水' : '已关联到所选流水并入账';
        }
        if (filled) {
          return item.kind == 'internal_move'
              ? '$amountText（内部划转不计收支）'
              : '$amountText 并入账';
        }
        return '已入账';
      } on PaymentInboxApiException catch (e) {
        final issue = PaymentAssociationIssue.tryParse(
          code: e.code,
          message: e.message,
          body: e.body,
        );
        if (issue == null) rethrow; // 普通错误（金额/状态/权限等）仍按原提示
        if (!mounted) return null;
        final merged = issue.withCandidates(previousIssue?.candidates ?? const []);
        final choice = await showPaymentAssociationDialog(context, issue: merged);
        if (choice == null || !mounted) return null; // 取消：不写库
        previousIssue = merged;
        association = choice.toJson();
      }
    }
  }

  Future<void> _ignoreFlow(PaymentEventItem item) async {
    final ok = await _confirm(
      title: '忽略这条支付事件？',
      content: '忽略后不会生成账目；可切换到「已忽略」查看或删除。',
      actionLabel: '忽略',
    );
    if (ok != true || !mounted) return;
    await _perform(item.id, () async {
      await _api.ignoreEvent(item.id);
      return '已忽略';
    });
  }

  Future<void> _deleteFlow(PaymentEventItem item) async {
    final ok = await _confirm(
      title: '删除这条支付事件？',
      content: '删除后事件不再出现在收件箱；已入账生成的交易记录会保留。',
      actionLabel: '删除',
    );
    if (ok != true || !mounted) return;
    await _perform(item.id, () async {
      await _api.deleteEvent(item.id);
      return '已删除';
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          // v1.7 §7.4：今日待核对入口（收件箱 + 待确认账单 + 疑似重复 + 发件箱）。
          IconButton(
            key: const ValueKey('payment-inbox-reconcile-entry'),
            tooltip: '今日待核对',
            onPressed: () => Navigator.push<void>(
              context,
              MaterialPageRoute<void>(builder: (_) => const ReconcilePage()),
            ),
            icon: const Icon(Icons.fact_check_outlined),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => _load(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildFilterBar(context),
          if (_error != null && _items.isNotEmpty) _buildErrorStrip(context),
          _buildLocalReviewSection(context),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
  }

  /// v1.9：本机待核对通知专区（所有状态筛选下均显示在顶部；无条目时不占空间）。
  Widget _buildLocalReviewSection(BuildContext context) {
    if (_localReviews.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const Key('local-review-section'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.notifications_active_outlined,
                size: 16,
                color: scheme.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '本机待核对通知',
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                key: const Key('local-review-count'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '${_localReviews.length}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: scheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 380),
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: _localReviews.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (_, i) =>
                  _buildLocalReviewCard(context, _localReviews[i]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _reviewChoiceChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback? onTap,
  }) {
    return ChoiceChip(
      key: key,
      label: Text(label),
      selected: selected,
      visualDensity: VisualDensity.compact,
      onSelected: onTap == null ? null : (_) => onTap(),
    );
  }

  /// v2.0：本机待核对条目元信息（来源渠道 / 规则版本 / 置信度 / 候选分类；缺字段容错）。
  String _reviewMetaLine(Map<String, dynamic> review) {
    final channelRaw = (review['channel'] ?? '').toString().trim();
    final channel = paymentChannelLabel(channelRaw);
    final rule = (review['rule_version'] ?? '').toString().trim();
    final confRaw = review['category_confidence'] ?? review['confidence'];
    final conf = confRaw is num
        ? confRaw.toDouble()
        : (confRaw is String ? double.tryParse(confRaw.trim()) : null);
    final candRaw = review['candidate_categories'];
    final candidates = candRaw is List
        ? candRaw
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
        : const <String>[];
    final parts = <String>[];
    if (channel.isNotEmpty)
      parts.add('来源 ${channel.isNotEmpty ? channel : channelRaw}');
    if (rule.isNotEmpty) parts.add('规则 $rule');
    if (conf != null && conf.isFinite)
      parts.add('置信度 ${(conf.clamp(0.0, 1.0) * 100).round()}%');
    if (candidates.isNotEmpty) parts.add('候选 ${candidates.join('/')}');
    return parts.join(' · ');
  }

  Widget _buildLocalReviewCard(
    BuildContext context,
    Map<String, dynamic> review,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final id = paymentReviewIdOf(review);
    final busy = _reviewBusy.contains(id);
    final aiBusy = _reviewAiBusy.contains(id);
    final aiResult = _reviewAiResults[id];
    final title = _reviewTitleOf(review);
    final timeText = _reviewTimeText(review);
    final summary = maskPaymentSummary(
      review['raw_summary'] ?? review['summary'],
    );
    final reasonLabel = localPaymentReviewReasonLabel(review['reason']);
    final direction = _reviewDirections[id] ?? '';
    final kind = _reviewKinds[id] ?? 'payment';
    final metaLine = _reviewMetaLine(review);
    final learnChecked = _reviewLearn[id] ?? false;

    return Card(
      key: ValueKey('local-review-item-$id'),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 16,
                  backgroundColor: scheme.secondaryContainer,
                  foregroundColor: scheme.onSecondaryContainer,
                  child: Icon(_reviewIcon(review), size: 17),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      if (timeText.isNotEmpty)
                        Text(
                          timeText,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                _badge(
                  context,
                  reasonLabel,
                  bg: scheme.errorContainer,
                  fg: scheme.onErrorContainer,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              summary.isEmpty ? '（无通知摘要）' : '通知摘要：$summary',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (metaLine.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                metaLine,
                key: ValueKey('local-review-meta-$id'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 8),
            TextField(
              key: ValueKey('local-review-amount-$id'),
              controller: _reviewAmountCtrls[id],
              enabled: !busy,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(
                labelText: '金额（元）',
                prefixText: '¥ ',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('方向', style: Theme.of(context).textTheme.labelMedium),
                _reviewChoiceChip(
                  key: ValueKey('local-review-direction-expense-$id'),
                  label: '支出',
                  selected: direction == 'expense',
                  onTap: busy
                      ? null
                      : () => setState(() => _reviewDirections[id] = 'expense'),
                ),
                _reviewChoiceChip(
                  key: ValueKey('local-review-direction-income-$id'),
                  label: '收入',
                  selected: direction == 'income',
                  onTap: busy
                      ? null
                      : () => setState(() => _reviewDirections[id] = 'income'),
                ),
                const SizedBox(width: 4),
                Text('类型', style: Theme.of(context).textTheme.labelMedium),
                _reviewChoiceChip(
                  key: ValueKey('local-review-kind-transfer-$id'),
                  label: '转账',
                  selected: kind == 'transfer',
                  onTap: busy
                      ? null
                      : () => setState(() => _reviewKinds[id] = 'transfer'),
                ),
                _reviewChoiceChip(
                  key: ValueKey('local-review-kind-payment-$id'),
                  label: '支付',
                  selected: kind != 'transfer',
                  onTap: busy
                      ? null
                      : () => setState(() => _reviewKinds[id] = 'payment'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Container(
              key: ValueKey('local-review-effect-$id'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '本笔影响：${paymentReviewEffectText(direction, kind)}',
                key: ValueKey('local-review-effect-text-$id'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSecondaryContainer,
                ),
              ),
            ),
            if (aiResult != null) ...[
              const SizedBox(height: 6),
              Container(
                key: ValueKey('local-review-ai-badge-$id'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: scheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.auto_awesome,
                      size: 14,
                      color: scheme.onTertiaryContainer,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        'AI 建议·请确认 · 置信度 ${aiResult.confidencePercent}%'
                        '${aiResult.counterparty != null ? ' · ${aiResult.counterparty}' : ''}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: scheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 4),
            Row(
              children: [
                SizedBox(
                  width: 24,
                  height: 24,
                  child: Checkbox(
                    key: ValueKey('local-review-learn-$id'),
                    value: learnChecked,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: busy
                        ? null
                        : (v) => setState(() => _reviewLearn[id] = v ?? false),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '以后同类也这样分（默认只改本笔，勾选后先预览再保存本人规则）',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton(
                  key: ValueKey('local-review-ai-$id'),
                  onPressed: (busy || aiBusy) ? null : () => _aiParseReview(id),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  child: aiBusy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('AI 识别'),
                ),
                FilledButton(
                  key: ValueKey('local-review-confirm-$id'),
                  onPressed: busy ? null : () => _confirmReview(id),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  child: busy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('确认入账'),
                ),
                TextButton(
                  key: ValueKey('local-review-not-bill-$id'),
                  onPressed: busy ? null : () => _rejectReviewAsBill(id),
                  child: const Text('这不是账单'),
                ),
                TextButton(
                  key: ValueKey('local-review-ignore-$id'),
                  onPressed: busy ? null : () => _ignoreReview(id),
                  child: const Text('忽略'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterBar(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: Row(
        children: [
          for (final s in _statusTabs) ...[
            ChoiceChip(
              label: Text(s == 'all' ? '全部' : paymentStatusLabel(s)),
              selected: _status == s,
              onSelected: (_) => _changeStatus(s),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _buildErrorStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: scheme.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '刷新失败：$_error',
              style: TextStyle(color: scheme.onErrorContainer, fontSize: 12),
            ),
          ),
          TextButton(onPressed: () => _load(), child: const Text('重试')),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_loading && _items.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('加载中…', style: TextStyle(color: Colors.grey)),
          ],
        ),
      );
    }
    if (_error != null && _items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 48, color: scheme.outline),
              const SizedBox(height: 12),
              Text('加载失败', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: () => _load(),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      final hint = switch (_status) {
        'pending' => '红包、自动扣款等需要补金额或确认的支付事件会出现在这里',
        'recorded' => '内部划转等只记录、不计收支的事件会出现在这里',
        'resolved' => '已经入账的支付事件会出现在这里',
        'ignored' => '被忽略的支付事件会出现在这里',
        _ => '通过通知监听、CSV 导入或截图识图记录的事件会出现在这里',
      };
      return SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.inbox_outlined, size: 48, color: scheme.outline),
                const SizedBox(height: 12),
                Text('收件箱是空的', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 6),
                Text(
                  hint,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      children: [
        _buildGroupSummary(context),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () => _load(silent: true),
            child: ListView.separated(
              key: const Key('payment-inbox-list'),
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              itemCount: _items.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (_, i) => _buildCard(context, _items[i]),
            ),
          ),
        ),
      ],
    );
  }

  /// 顶部总览：需要我处理 / 系统重试中 各自条数，两种状态一眼可分。
  Widget _buildGroupSummary(BuildContext context) {
    var needsMe = 0;
    var retrying = 0;
    for (final item in _items) {
      final group = paymentActionGroup(item);
      if (group == PaymentActionGroup.needsMe) needsMe++;
      if (group == PaymentActionGroup.systemRetrying) retrying++;
    }
    if (needsMe == 0 && retrying == 0) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          if (needsMe > 0)
            _summaryPill(
              context,
              PaymentActionGroup.needsMe,
              '需要我处理 $needsMe 条',
            ),
          if (retrying > 0)
            _summaryPill(
              context,
              PaymentActionGroup.systemRetrying,
              '系统重试中 $retrying 条',
            ),
          if (needsMe > 0)
            TextButton(
              key: const ValueKey('payment-inbox-confirm-all'),
              onPressed: _confirmAllServerBusy ? null : _confirmAllServerEvents,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('全部确认'),
            ),
        ],
      ),
    );
  }

  Widget _summaryPill(
    BuildContext context,
    PaymentActionGroup group,
    String text,
  ) {
    final accent = paymentActionGroupColor(group);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: paymentActionGroupBackground(group),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(paymentActionGroupIcon(group), size: 14, color: accent),
          const SizedBox(width: 5),
          Text(
            text,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
        ],
      ),
    );
  }

  IconData _kindIcon(String kind) {
    switch (kind) {
      case 'transfer':
        return Icons.swap_horiz;
      case 'red_packet':
        return Icons.card_giftcard;
      case 'refund':
        return Icons.assignment_return_outlined;
      case 'auto_debit':
        return Icons.autorenew;
      case 'internal_move':
        return Icons.sync_alt;
      case 'payment':
      default:
        return Icons.shopping_bag_outlined;
    }
  }

  String _statusText(PaymentEventItem item) {
    if (item.kind == 'internal_move' && item.status == 'resolved')
      return '已确认（不计收支）';
    return paymentStatusLabel(item.status);
  }

  String _subtitle(PaymentEventItem item) {
    final parts = <String>[paymentKindLabel(item.kind)];
    if (item.kind != 'red_packet' || item.direction != 'income') {
      parts.add(paymentDirectionLabel(item.direction));
    }
    final t = item.occurredAt.replaceFirst('T', ' ');
    if (t.isNotEmpty) parts.add(t.length > 16 ? t.substring(0, 16) : t);
    final ch = paymentChannelLabel(
      item.channel.isNotEmpty ? item.channel : item.source,
    );
    if (ch.isNotEmpty) parts.add(ch);
    return parts.join(' · ');
  }

  Widget _badge(BuildContext context, String text, {Color? bg, Color? fg}) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg ?? scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: fg ?? scheme.onSurfaceVariant),
      ),
    );
  }

  Widget _buildCard(BuildContext context, PaymentEventItem item) {
    final scheme = Theme.of(context).colorScheme;
    final busy = _busy.contains(item.id);
    final missing = item.amountCents == null;
    final group = paymentActionGroup(item);
    final groupAccent = paymentActionGroupColor(group);
    final statusColors = paymentStatusColors(item.status);
    final showGroupBanner =
        group == PaymentActionGroup.needsMe ||
        group == PaymentActionGroup.systemRetrying;
    final badges = <Widget>[
      _badge(
        context,
        paymentKindLabel(item.kind),
        bg: scheme.primaryContainer,
        fg: scheme.onPrimaryContainer,
      ),
      _badge(
        context,
        _statusText(item),
        bg: statusColors.bg,
        fg: statusColors.fg,
      ),
      if (item.excludeFromLedger)
        _badge(
          context,
          '不计收支',
          bg: scheme.tertiaryContainer,
          fg: scheme.onTertiaryContainer,
        ),
      if (item.needsAmount && item.isOpen)
        _badge(
          context,
          '待补金额',
          bg: scheme.errorContainer,
          fg: scheme.onErrorContainer,
        ),
      if (item.counterparty != null && item.counterparty != item.displayTitle)
        _badge(context, '对方 ${item.counterparty}'),
      if (item.merchant != null && item.merchant != item.displayTitle)
        _badge(context, item.merchant!),
    ];

    return Card(
      key: ValueKey('inbox-card-${item.id}'),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: showGroupBanner
              ? groupAccent.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (showGroupBanner)
            Container(
              key: ValueKey('inbox-group-${item.id}'),
              width: double.infinity,
              color: paymentActionGroupBackground(group),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Row(
                children: [
                  Icon(
                    paymentActionGroupIcon(group),
                    size: 14,
                    color: groupAccent,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    paymentActionGroupLabel(group),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: groupAccent,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      paymentActionGroupHint(group, item),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: groupAccent.withValues(alpha: 0.9),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 18,
                      backgroundColor: scheme.primaryContainer,
                      foregroundColor: scheme.onPrimaryContainer,
                      child: Icon(_kindIcon(item.kind), size: 18),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _subtitle(item),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 132),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          item.amountText,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: missing ? scheme.error : scheme.primary,
                              ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(spacing: 6, runSpacing: 4, children: badges),
                if (item.note != null && item.note != item.displayTitle)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '备注：${item.note}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                if (item.transactionNo != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '交易单号：${item.transactionNo}${item.relatedTxnNo != null ? '（原单 ${item.relatedTxnNo}）' : ''}',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
                if (item.linkedTxnId != null && item.linkedTxnId!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(
                      children: [
                        Icon(
                          Icons.receipt_long_outlined,
                          size: 14,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            item.linkedText,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.primary),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
                if (item.isOpen)
                  Row(
                    children: [
                      if (item.canResolve)
                        FilledButton.tonal(
                          onPressed: busy ? null : () => _resolve(item),
                          child: Text(
                            item.awaitingAmount
                                ? '补金额'
                                : (item.kind == 'internal_move'
                                      ? '确认记录'
                                      : '确认入账'),
                          ),
                        ),
                      const SizedBox(width: 8),
                      if (item.canIgnore)
                        OutlinedButton(
                          onPressed: busy ? null : () => _ignore(item),
                          child: const Text('忽略'),
                        ),
                      const Spacer(),
                      IconButton(
                        tooltip: '删除',
                        onPressed: busy ? null : () => _delete(item),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  )
                else
                  Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      children: [
                        if (_canTrackAfterSales(item))
                          TextButton.icon(
                            key: ValueKey('inbox-track-after-sales-${item.id}'),
                            onPressed: busy
                                ? null
                                : () => _openAfterSales(item),
                            icon: const Icon(Icons.support_agent, size: 18),
                            label: const Text('跟踪售后'),
                          ),
                        TextButton.icon(
                          onPressed: busy ? null : () => _delete(item),
                          icon: const Icon(Icons.delete_outline, size: 18),
                          label: const Text('删除'),
                        ),
                      ],
                    ),
                  ),
                if (busy)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4, top: 2),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '处理中…',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ],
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

/// 补金额弹窗（自带 TextEditingController 生命周期）：确认返回金额（分），取消返回 null。
class _AmountInputDialog extends StatefulWidget {
  const _AmountInputDialog({required this.item});

  final PaymentEventItem item;

  @override
  State<_AmountInputDialog> createState() => _AmountInputDialogState();
}

class _AmountInputDialogState extends State<_AmountInputDialog> {
  late final TextEditingController _ctrl;
  String? _err;

  bool get _isRedPacket => widget.item.kind == 'red_packet';

  /// 收到的红包、退款或方向为收入 → 计入收入；发出的红包或其他支出场景 → 记为支出。
  bool get _isIncome => widget.item.isIncomeLedger;

  @override
  void initState() {
    super.initState();
    final cents = widget.item.amountCents;
    _ctrl = TextEditingController(
      text: cents == null ? '' : formatYuanFromCents(cents),
    );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final cents = parseYuanInputToCents(_ctrl.text);
    if (cents == null) {
      setState(() => _err = '请输入正确的金额（大于 0，最多两位小数）');
      return;
    }
    Navigator.pop(context, cents);
  }

  @override
  Widget build(BuildContext context) {
    final hint = _isRedPacket
        ? '这笔红包通知没有可靠金额。补全后才会${_isIncome ? '计入收入' : '记为支出'}；不补金额不会生成账目。'
        : '这笔${paymentKindLabel(widget.item.kind)}通知缺少金额。补全后会按${_isIncome ? '收入' : '支出'}生成账目。';
    return AlertDialog(
      title: Text(_isRedPacket ? '补红包金额' : '补金额并入账'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(hint, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          TextField(
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: '金额（元）',
              prefixText: '¥ ',
              errorText: _err,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(_isRedPacket && _isIncome ? '计入收入' : '确认入账'),
        ),
      ],
    );
  }
}
