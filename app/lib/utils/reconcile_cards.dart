/// v2.3 B1：统一待核对数据源（纯 Dart，不依赖 Flutter）。
///
/// 输入：
///  - 本机人工核对通知 `paymentReviews`（原生 review_queue_json + 缓存，review_id）；
///  - 服务端支付事件（`/api/payment-events?status=pending|recorded`，事件 ID）；
///  - 服务端待核对结果（`GET /api/reconcile/today`，source_id 为流水/事件 ID）；
///  - 本机发件箱（只进「同步重试」分区，不算待核对卡片）；
///  - 当前成员待确认流水（可选，`confirm_status == pending`）。
///
/// 合并规则（仅明确关联才合并，绝不按金额/时间猜测）：
///  - 本机通知携带 `txn_id/transaction_id/linked_txn_id` 或 `event_id/payment_event_id` 时，
///    与对应流水/事件合并为一张卡，原因全部保留；
///  - 支付事件 `linked_txn_id` 与流水合并；
///  - 服务端 reconcile 条目以 `source_id` 精确并入同事件/同流水；
///  - 同额但 ID 不同 → 不同卡片。
library;

import 'reconcile_merge.dart';

/// 卡片分区/来源。
const String kCardBucketLocal = 'local';
const String kCardBucketEvent = 'event';
const String kCardBucketTxn = 'txn';
const String kCardBucketServer = 'server';

/// 额外原因 code → 中文标签（配合 [reconcileReasonLabel]）。
const Map<String, String> _extraReasonLabels = <String, String>{
  'unparsed': '未能识别',
  'ambiguous_direction': '方向待确认',
  'no_amount': '缺少金额',
  'event_pending': '待确认入账',
  'transfer_pending': '转账待确认',
  'local_notice': '本机通知待核对',
};

/// 待核对原因的中文标签（统一列表 + 本机通知共用）。
String unifiedReasonLabel(String reason) {
  final key = reason.trim();
  if (key.isEmpty) return '待核对';
  final extra = _extraReasonLabels[key];
  if (extra != null) return extra;
  return reconcileReasonLabel(key);
}

String _s(dynamic v) => v == null ? '' : v.toString().trim();

Map<String, dynamic> _m(dynamic raw) {
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
  return const <String, dynamic>{};
}

double? _amountOf(dynamic v) {
  if (v is num) {
    if (!v.isFinite) return null;
    final d = v.toDouble();
    return d <= 0 ? null : double.parse(d.toStringAsFixed(2));
  }
  final s = _s(v).replaceAll('¥', '').replaceAll('￥', '').replaceAll(',', '');
  if (s.isEmpty) return null;
  final d = double.tryParse(s);
  if (d == null || !d.isFinite || d <= 0) return null;
  return double.parse(d.toStringAsFixed(2));
}

String _isoOf(String? raw, {int? epochMs}) {
  final r = _s(raw);
  if (r.isNotEmpty) {
    final dt = DateTime.tryParse(r);
    if (dt != null) return dt.toUtc().toIso8601String();
    return r;
  }
  if (epochMs != null && epochMs > 0) {
    return DateTime.fromMillisecondsSinceEpoch(epochMs, isUtc: true)
        .toIso8601String();
  }
  return '';
}

int? _epochOf(dynamic v) {
  if (v is num && v.isFinite && v > 0) return v.round();
  return int.tryParse(_s(v));
}

bool _isHandledStatus(String status) {
  final s = status.trim().toLowerCase();
  return s == 'resolved' ||
      s == 'ignored' ||
      s == 'done' ||
      s == 'acked' ||
      s == 'handled' ||
      s == 'recorded_done' ||
      s == 'deleted';
}

bool _isDeleted(Map<String, dynamic> row) {
  final d = row['deleted_at'] ?? row['deleted'];
  if (d == null) return false;
  if (d is bool) return d;
  final s = d.toString().trim().toLowerCase();
  return s.isNotEmpty && s != 'null' && s != 'false' && s != '0';
}

bool _belongsToOther(dynamic raw, String? currentMemberId) {
  final m = _m(raw);
  if (m.isEmpty || currentMemberId == null || currentMemberId.isEmpty) {
    return false;
  }
  for (final k in const <String>[
    'member_id',
    'memberId',
    'owner_id',
    'ownerId',
    'owner',
  ]) {
    final v = _s(m[k]);
    if (v.isNotEmpty && v != currentMemberId) return true;
  }
  return false;
}

/// 本机通知显式关联的流水交易 ID（没有关联返回空串）。
String reviewLinkedTxnId(Map<String, dynamic> review) {
  for (final k in const <String>[
    'txn_id',
    'transaction_id',
    'linked_txn_id',
    'resolved_txn_id',
    'txnId',
    'transactionId',
  ]) {
    final v = _s(review[k]);
    if (v.isNotEmpty) return v;
  }
  return '';
}

/// 本机通知显式关联的支付事件 ID（没有关联返回空串）。
String reviewLinkedEventId(Map<String, dynamic> review) {
  for (final k in const <String>[
    'event_id',
    'payment_event_id',
    'linked_event_id',
    'paymentEventId',
  ]) {
    final v = _s(review[k]);
    if (v.isNotEmpty) return v;
  }
  return '';
}

/// 统一待核对卡片。
class ReconcileCard {
  ReconcileCard({
    required this.key,
    required this.bucket,
    required this.title,
    required this.reason,
    required List<String> reasons,
    required this.status,
    this.amount,
    this.date,
    this.occurredAt = '',
    this.detail = '',
    this.sourceLabel = '',
    this.accountLabel = '',
    this.reviewId = '',
    this.txnId = '',
    this.eventId = '',
    this.reviewIds = const <String>[],
    this.kindHint = '',
    this.direction = '',
    this.category = '',
    this.review,
    this.eventRaw,
  }) : reasons = List<String>.unmodifiable(reasons);

  /// 稳定卡片键（`local:<reviewId>` / `event:<eventId>` / `txn:<txnId>` / `server:<key>`）。
  final String key;
  final String bucket;
  final String title;

  /// 主原因 code（中文标签用 [reasonLabel]）。
  final String reason;

  /// 所有合并进来的原因 code（同一流水多原因合一卡时全部保留）。
  final List<String> reasons;
  final String status;
  final double? amount;

  /// 发生/创建日期 `YYYY-MM-DD`（可能为空）。
  final String? date;

  /// 发生时间 ISO（可能为空）。
  final String occurredAt;
  final String detail;

  /// 来源标识：本机通知 / 支付事件 / 待确认流水 等。
  final String sourceLabel;

  /// 账户/渠道标识（银行名、通知渠道、账户名）。
  final String accountLabel;

  /// 主本机 review_id（非本机卡为空串）。
  final String reviewId;
  final String txnId;
  final String eventId;

  /// 合并进本卡的全部本机 review_id。
  final List<String> reviewIds;

  /// 类型提示（本机 kind / 事件 kind）。
  final String kindHint;

  /// 方向提示：expense / income / unknown / ''。
  final String direction;
  final String category;

  /// 主本机通知原始数据（可直接用于入账）。
  final Map<String, dynamic>? review;

  /// 关联的支付事件原始数据（若有）。
  final Map<String, dynamic>? eventRaw;

  bool get isLocal => reviewId.isNotEmpty;
  bool get isEvent => eventId.isNotEmpty && bucket == kCardBucketEvent;
  bool get hasAmount => amount != null;
  String get reasonLabel => unifiedReasonLabel(reason);
  List<String> get reasonLabels =>
      reasons.map(unifiedReasonLabel).toSet().toList(growable: false);

  /// 金额展示：缺金额显示「金额待补」，否则千分位两位小数。
  String get amountText {
    final a = amount;
    if (a == null) return '金额待补';
    return '¥${formatMoney(a)}';
  }

  ReconcileCard mergeInto({
    String? reviewId,
    String? eventId,
    String? txnId,
    String? title,
    double? amount,
    String? date,
    String? occurredAt,
    String? detail,
    String? reason,
    String? accountLabel,
    String? kindHint,
    String? direction,
    String? category,
    Map<String, dynamic>? review,
    Map<String, dynamic>? eventRaw,
  }) {
    final nextReasons = <String>[...reasons];
    if (reason != null && reason.isNotEmpty && !nextReasons.contains(reason)) {
      nextReasons.add(reason);
    }
    return ReconcileCard(
      key: key,
      bucket: bucket,
      title: (title ?? '').isNotEmpty ? title! : this.title,
      reason: this.reason,
      reasons: nextReasons,
      status: status,
      amount: this.amount ?? amount,
      date: (date ?? '').isNotEmpty ? date : this.date,
      occurredAt: occurredAt != null && occurredAt.isNotEmpty
          ? occurredAt
          : this.occurredAt,
      detail: detail != null && detail.isNotEmpty ? detail : this.detail,
      sourceLabel: sourceLabel,
      accountLabel: (accountLabel ?? '').isNotEmpty
          ? accountLabel!
          : this.accountLabel,
      reviewId: this.reviewId.isNotEmpty
          ? this.reviewId
          : (reviewId ?? ''),
      txnId: this.txnId.isNotEmpty ? this.txnId : (txnId ?? ''),
      eventId: this.eventId.isNotEmpty ? this.eventId : (eventId ?? ''),
      reviewIds: <String>[
        ...this.reviewIds,
        if ((reviewId ?? '').isNotEmpty && !this.reviewIds.contains(reviewId))
          reviewId!,
      ],
      kindHint: this.kindHint.isNotEmpty ? this.kindHint : (kindHint ?? ''),
      direction:
          this.direction.isNotEmpty ? this.direction : (direction ?? ''),
      category: this.category.isNotEmpty ? this.category : (category ?? ''),
      review: this.review ?? review,
      eventRaw: this.eventRaw ?? eventRaw,
    );
  }
}

/// 统一待核对面板：可操作卡片 + 纯同步重试列表（旧版分区结构，供页面渲染）。
class ReconcileBoard {
  const ReconcileBoard({
    required this.cards,
    required this.retrying,
  });

  /// 当前成员可操作的待核对卡片（已按明确关联去重）。
  final List<ReconcileCard> cards;

  /// 纯同步重试（发件箱 pending/failed、服务端 system_retrying）——不计入待核对数。
  final List<ReconcileItem> retrying;

  int get count => cards.length;
  int get localCount =>
      cards.where((c) => c.reviewId.isNotEmpty).length;
  int get flowCount => count - localCount;
  bool get hasCards => cards.isNotEmpty;
  bool get isEmpty => cards.isEmpty && retrying.isEmpty;
  bool get isNotEmpty => !isEmpty;
  List<ReconcileCard> get localCards =>
      cards.where((c) => c.isLocal).toList(growable: false);
}

String _hhmmText(String iso) {
  final dt = DateTime.tryParse(iso);
  if (dt == null) return '';
  final bj = dt.toUtc().add(const Duration(hours: 8));
  return '${bj.year.toString().padLeft(4, '0')}-'
      '${bj.month.toString().padLeft(2, '0')}-'
      '${bj.day.toString().padLeft(2, '0')} '
      '${bj.hour.toString().padLeft(2, '0')}:${bj.minute.toString().padLeft(2, '0')}';
}

/// 时间展示（北京时间 `MM-dd HH:mm` 或完整日期，失败回退原文）。
String reconcileTimeText(String iso) {
  final full = _hhmmText(iso);
  if (full.isEmpty) return iso;
  return full;
}

/// 构造统一待核对面板。
ReconcileBoard buildReconcileBoard({
  List<dynamic>? localReviews,
  Iterable<dynamic>? inboxEvents,
  Map<String, dynamic>? serverResponse,
  List<dynamic>? serverItems,
  Iterable<dynamic>? outboxEntries,
  List<dynamic>? pendingTransactions,
  String? currentMemberId,
  Set<String>? pendingAckIds,
  DateTime? now,
}) {
  final order = <String>[];
  final cards = <String, ReconcileCard>{};
  final reviewIndex = <String, String>{};
  final eventIndex = <String, String>{};
  final txnIndex = <String, String>{};

  void put(ReconcileCard card) {
    if (!cards.containsKey(card.key)) order.add(card.key);
    cards[card.key] = card;
  }

  ReconcileCard? existing({String? reviewId, String? eventId, String? txnId}) {
    String? key;
    if ((reviewId ?? '').isNotEmpty) key = reviewIndex[reviewId];
    if (key == null && (eventId ?? '').isNotEmpty) key = eventIndex[eventId];
    if (key == null && (txnId ?? '').isNotEmpty) key = txnIndex[txnId];
    return key == null ? null : cards[key];
  }

  final ack = pendingAckIds ?? const <String>{};

  // 1) 本机待核对通知（先显示本机）。
  for (final raw in localReviews ?? const <dynamic>[]) {
    if (raw is! Map) continue;
    final r = _m(raw);
    if (r.isEmpty) continue;
    final rid = _s(r['review_id'] ?? r['reviewId'] ?? r['id']);
    if (rid.isEmpty) continue;
    if (ack.contains(rid)) continue;
    if (_isHandledStatus(_s(r['status']))) continue;
    if (_isDeleted(r)) continue;
    if (_belongsToOther(r, currentMemberId)) continue;
    if (reviewIndex.containsKey(rid)) continue;

    final txnId = reviewLinkedTxnId(r);
    final eventId = reviewLinkedEventId(r);
    final existingKey = eventIndex[eventId] ?? txnIndex[txnId];
    final occurred = _isoOf(
      _s(r['occurred_at'] ?? r['occurredAt'] ?? r['created_at']),
      epochMs: _epochOf(r['post_time'] ?? r['postTime']),
    );
    final date = occurred.isEmpty ? null : beijingDayKey(DateTime.tryParse(occurred)!.toUtc());
    final cents = _epochOf(r['amount_cents'] ?? r['amountCents']);
    final amount = _amountOf(r['amount']) ??
        (cents != null && cents > 0 ? cents / 100.0 : null);
    final titleRaw = _s(r['title']);
    final summary = _s(r['raw_summary'] ?? r['rawSummary'] ?? r['summary']);
    final title = titleRaw.isNotEmpty
        ? titleRaw
        : (summary.isNotEmpty ? summary : '本机通知');
    final reason = _s(r['reason']).isEmpty ? 'local_notice' : _s(r['reason']);
    final channel = _s(r['channel']);
    final pkg = _s(r['package_name'] ?? r['packageName']);
    final account = channel.isNotEmpty ? channel : pkg;
    final kindHint = _s(r['kind']);
    var direction = _s(r['direction']).toLowerCase();
    if (direction != 'expense' && direction != 'income') direction = '';

    if (existingKey != null && cards[existingKey] != null) {
      put(cards[existingKey]!.mergeInto(
        reviewId: rid,
        title: title,
        amount: amount,
        date: date,
        occurredAt: occurred,
        detail: summary,
        reason: reason,
        accountLabel: account,
        kindHint: kindHint,
        direction: direction,
        category: _s(r['category']),
        review: r,
      ));
      reviewIndex[rid] = existingKey;
      if (txnId.isNotEmpty) txnIndex[txnId] ??= existingKey;
      if (eventId.isNotEmpty) eventIndex[eventId] ??= existingKey;
      continue;
    }

    final key = 'local:$rid';
    put(ReconcileCard(
      key: key,
      bucket: kCardBucketLocal,
      title: title,
      reason: reason,
      reasons: <String>[reason],
      status: kReconcileNeedsMe,
      amount: amount,
      date: date,
      occurredAt: occurred,
      detail: summary,
      sourceLabel: '本机通知',
      accountLabel: account,
      reviewId: rid,
      txnId: txnId,
      eventId: eventId,
      reviewIds: <String>[rid],
      kindHint: kindHint,
      direction: direction,
      category: _s(r['category']),
      review: r,
    ));
    reviewIndex[rid] = key;
    if (txnId.isNotEmpty) txnIndex[txnId] = key;
    if (eventId.isNotEmpty) eventIndex[eventId] = key;
  }

  // 2) 服务端支付事件（仅 pending / recorded，已结/忽略/删除不计）。
  for (final raw in inboxEvents ?? const <dynamic>[]) {
    Map<String, dynamic> e;
    if (raw is Map) {
      e = _m(raw);
    } else {
      try {
        final dynamic o = raw;
        e = <String, dynamic>{
          'id': o.id,
          'kind': o.kind,
          'direction': o.direction,
          'status': o.status,
          'amount_cents': o.amountCents,
          'needs_amount': o.needsAmount,
          'exclude_from_ledger': o.excludeFromLedger,
          'channel': o.channel,
          'source': o.source,
          'merchant': o.merchant,
          'counterparty': o.counterparty,
          'note': o.note,
          'occurred_at': o.occurredAt,
          'linked_txn_id': o.linkedTxnId,
          'created_at': o.createdAt,
        };
      } catch (_) {
        continue;
      }
    }
    if (e.isEmpty) continue;
    final id = _s(e['id'] ?? e['event_id']);
    if (id.isEmpty) continue;
    if (_isHandledStatus(_s(e['status']))) continue;
    if (_isDeleted(e)) continue;
    if (_belongsToOther(e, currentMemberId)) continue;
    if (eventIndex.containsKey(id)) continue;
    final linkedTxn = _s(e['linked_txn_id'] ?? e['linkedTxnId'] ?? e['txn_id']);
    final kind = _s(e['kind']).toLowerCase();
    final direction = _s(e['direction']).toLowerCase();
    final cents = _epochOf(e['amount_cents'] ?? e['amountCents']);
    final amount = cents != null && cents > 0 ? cents / 100.0 : null;
    final needsAmount = e['needs_amount'] == true || amount == null;
    final title = () {
      for (final k in const <String>['counterparty', 'merchant', 'note']) {
        final v = _s(e[k]);
        if (v.isNotEmpty) return v;
      }
      final merchant = _s(e['merchant']);
      if (merchant.isNotEmpty) return merchant;
      return kind.isEmpty ? '支付事件' : '支付事件';
    }();
    final occurred = _isoOf(_s(e['occurred_at'] ?? e['occurredAt'] ?? e['created_at']));
    final date = occurred.isEmpty ? null : beijingDayKey(DateTime.tryParse(occurred)!.toUtc());
    final String reason;
    if (needsAmount) {
      reason = 'needs_amount';
    } else if (direction == 'unknown' || direction.isEmpty) {
      reason = 'ambiguous_direction';
    } else if (kind == 'transfer' || kind == 'internal_move') {
      reason = 'transfer_pending';
    } else {
      reason = 'event_pending';
    }
    final channel = _s(e['channel']);
    final keyExisting = existing(eventId: id, txnId: linkedTxn);
    if (keyExisting != null) {
      put(keyExisting.mergeInto(
        eventId: id,
        txnId: linkedTxn,
        title: keyExisting.title.isEmpty ? title : null,
        amount: amount,
        date: date,
        occurredAt: occurred,
        detail: _s(e['note']),
        reason: reason,
        accountLabel: channel,
        kindHint: kind,
        direction: direction,
        eventRaw: e,
      ));
      eventIndex[id] = keyExisting.key;
      if (linkedTxn.isNotEmpty) txnIndex[linkedTxn] ??= keyExisting.key;
      continue;
    }
    final key = 'event:$id';
    put(ReconcileCard(
      key: key,
      bucket: kCardBucketEvent,
      title: title,
      reason: reason,
      reasons: <String>[reason],
      status: kReconcileNeedsMe,
      amount: amount,
      date: date,
      occurredAt: occurred,
      detail: _s(e['note'] ?? e['raw_text']),
      sourceLabel: '支付事件',
      accountLabel: channel,
      txnId: linkedTxn,
      eventId: id,
      kindHint: kind,
      direction: direction,
      eventRaw: e,
    ));
    eventIndex[id] = key;
    if (linkedTxn.isNotEmpty) txnIndex[linkedTxn] = key;
  }

  // 3) 本机待确认流水（已同步到本机、confirm_status == pending）。
  for (final raw in pendingTransactions ?? const <dynamic>[]) {
    if (raw is! Map) continue;
    final t = _m(raw);
    if (t.isEmpty) continue;
    final id = _s(t['id']);
    if (id.isEmpty) continue;
    if (_isDeleted(t)) continue;
    final cs = _s(t['confirm_status']).toLowerCase();
    if (cs.isNotEmpty && cs != 'pending') continue;
    if (_belongsToOther(t, currentMemberId)) continue;
    if (txnIndex.containsKey(id)) continue;
    final amount = _amountOf(t['amount']);
    final occurred = _isoOf(_s(t['occurred_at'] ?? t['occurredAt'] ?? t['created_at']));
    final date = occurred.isEmpty ? null : beijingDayKey(DateTime.tryParse(occurred)!.toUtc());
    var title = '';
    for (final k in const <String>['counterparty', 'merchant', 'note', 'title']) {
      final v = _s(t[k]);
      if (v.isNotEmpty) {
        title = v;
        break;
      }
    }
    if (title.isEmpty) title = '待确认流水';
    final key = 'txn:$id';
    put(ReconcileCard(
      key: key,
      bucket: kCardBucketTxn,
      title: title,
      reason: 'bill_pending',
      reasons: const <String>['bill_pending'],
      status: kReconcileNeedsMe,
      amount: amount,
      date: date,
      occurredAt: occurred,
      detail: '流水待确认',
      sourceLabel: '待确认流水',
      accountLabel: _s(t['account'] ?? t['account_name'] ?? t['channel']),
      txnId: id,
      kindHint: _s(t['kind']),
      direction: _s(t['type']).isEmpty ? '' : (_s(t['type']) == 'income' ? 'income' : 'expense'),
      category: _s(t['category']),
    ));
    txnIndex[id] = key;
  }

  // 4) 服务端 reconcile 条目（source_id 精确并入事件/流水卡）。
  final serverNeeds = <dynamic>[];
  final serverRetrying = <dynamic>[];
  if (serverResponse != null) {
    final resp = _m(serverResponse);
    final rn = resp['needs_me'];
    if (rn is List) serverNeeds.addAll(rn);
    final rr = resp['system_retrying'] ?? resp['retrying'];
    if (rr is List) serverRetrying.addAll(rr);
    final items = resp['items'];
    if (items is List) {
      for (final it in items) {
        final m = _m(it);
        final st = _s(m['status']);
        if (st == kReconcileSystemRetrying) {
          serverRetrying.add(it);
        } else {
          serverNeeds.add(it);
        }
      }
    }
  }
  if (serverItems != null) {
    for (final it in serverItems) {
      final m = _m(it);
      if (_s(m['status']) == kReconcileSystemRetrying) {
        serverRetrying.add(it);
      } else {
        serverNeeds.add(it);
      }
    }
  }

  for (final raw in serverNeeds) {
    final m = _m(raw);
    if (m.isEmpty) continue;
    final kind = _s(m['kind']).isEmpty ? 'unknown' : _s(m['kind']);
    final status = _s(m['status']).isEmpty ? kReconcileNeedsMe : _s(m['status']);
    if (status == kReconcileSystemRetrying ||
        kind == 'payment_retry' ||
        kind == 'system_retrying' ||
        kind == 'retry_failed') {
      serverRetrying.add(raw);
      continue;
    }
    var sourceId = _s(m['source_id']);
    final itemKey = _s(m['key'] ?? m['id']);
    // 旧版/精简的 reconcile 响应可能只有稳定 key（payment_event:1 /
    // transaction:2）而没有 source_id。仍从 key 解析关联 ID，才能与本机
    // 通知、支付事件、待确认流水及旧合并列表按同一身份去重，避免同一条
    // 记录在「待我核对」里重复成两张卡。
    if (sourceId.isEmpty) {
      if (itemKey.startsWith('payment_event:')) {
        sourceId = itemKey.substring('payment_event:'.length);
      } else if (itemKey.startsWith('transaction:')) {
        sourceId = itemKey.substring('transaction:'.length);
      }
    }
    final titleRaw = _s(m['title']);
    final amount = _amountOf(m['amount']);
    final occurred = _isoOf(_s(m['occurred_at'] ?? m['date'] ?? m['created_at']));
    final date = occurred.isNotEmpty
        ? beijingDayKey(DateTime.tryParse(occurred)!.toUtc())
        : (occurred.isEmpty ? null : occurred);
    final detail = _s(m['detail']);
    var reason = kind;
    if (kind == 'payment_pending' && detail.contains('补金额')) {
      reason = kReasonNeedsAmount;
    }

    final bool isEventLike = kind == 'payment_pending';
    final bool isTxnLike = kind == 'bill_pending' || kind == 'duplicate_suspect';
    if (isEventLike && sourceId.isNotEmpty) {
      final ex = existing(eventId: sourceId);
      if (ex != null) {
        put(ex.mergeInto(
          reason: reason,
          amount: amount,
          date: date,
          occurredAt: occurred,
          detail: detail,
        ));
        continue;
      }
      // 事件不在本次事件列表里（如仅服务端 reconcile 返回）：仍按事件 ID 建卡。
      final key = 'event:$sourceId';
      put(ReconcileCard(
        key: key,
        bucket: kCardBucketEvent,
        title: titleRaw.isEmpty ? '支付事件' : titleRaw,
        reason: reason,
        reasons: <String>[reason],
        status: kReconcileNeedsMe,
        amount: amount,
        date: date,
        occurredAt: occurred,
        detail: detail,
        sourceLabel: '支付事件',
        eventId: sourceId,
      ));
      eventIndex[sourceId] = key;
      continue;
    }
    if (isTxnLike && sourceId.isNotEmpty) {
      final ex = existing(txnId: sourceId);
      if (ex != null) {
        put(ex.mergeInto(
          reason: reason,
          amount: amount,
          date: date,
          occurredAt: occurred,
          detail: detail,
        ));
        continue;
      }
      final key = 'txn:$sourceId';
      put(ReconcileCard(
        key: key,
        bucket: kCardBucketTxn,
        title: titleRaw.isEmpty
            ? (kind == 'duplicate_suspect' ? '疑似重复账单' : '待确认账单')
            : titleRaw,
        reason: reason,
        reasons: <String>[reason],
        status: kReconcileNeedsMe,
        amount: amount,
        date: date,
        occurredAt: occurred,
        detail: detail,
        sourceLabel: '待确认流水',
        txnId: sourceId,
      ));
      txnIndex[sourceId] = key;
      continue;
    }
    final stable = itemKey.isNotEmpty
        ? itemKey
        : (sourceId.isNotEmpty ? '$kind:$sourceId' : '');
    if (stable.isEmpty) continue;
    final key = 'server:$stable';
    if (cards.containsKey(key)) continue;
    put(ReconcileCard(
      key: key,
      bucket: kCardBucketServer,
      title: titleRaw.isEmpty ? '待核对' : titleRaw,
      reason: reason,
      reasons: <String>[reason],
      status: kReconcileNeedsMe,
      amount: amount,
      date: date,
      occurredAt: occurred,
      detail: detail,
      sourceLabel: '服务端待核对',
      txnId: isTxnLike ? sourceId : '',
      eventId: isEventLike ? sourceId : '',
    ));
  }

  // 5) 纯同步重试：沿用旧版合并（服务端 system_retrying + 发件箱条目），不计入卡片。
  final legacy = mergeReconcile(
    serverResponse: null,
    serverItems: null,
    serverNeedsMe: const <dynamic>[],
    serverRetrying: serverRetrying,
    outboxEntries: outboxEntries,
    now: now,
  );
  final retrying = <ReconcileItem>[
    ...legacy.retrying,
    ...legacy.needsMe.where((e) => e.source == 'outbox'),
  ];

  return ReconcileBoard(
    cards: List<ReconcileCard>.unmodifiable(
      order.map((k) => cards[k]!),
    ),
    retrying: List<ReconcileItem>.unmodifiable(retrying),
  );
}

/// 统一待核对数量（首页/侧栏/小组件/待办共用的唯一纯函数）。
int unifiedPendingReviewCount({
  List<dynamic>? localReviews,
  Iterable<dynamic>? inboxEvents,
  Map<String, dynamic>? serverResponse,
  List<dynamic>? serverItems,
  Iterable<dynamic>? outboxEntries,
  List<dynamic>? pendingTransactions,
  String? currentMemberId,
  Set<String>? pendingAckIds,
  DateTime? now,
}) {
  return buildReconcileBoard(
    localReviews: localReviews,
    inboxEvents: inboxEvents,
    serverResponse: serverResponse,
    serverItems: serverItems,
    outboxEntries: outboxEntries,
    pendingTransactions: pendingTransactions,
    currentMemberId: currentMemberId,
    pendingAckIds: pendingAckIds,
    now: now,
  ).count;
}

/// 底部核对/待办私有卡副标题：「本机通知 1 · 待确认流水 2」。
String unifiedReviewSubtitle(ReconcileBoard board) =>
    '本机通知 ${board.localCount} · 待确认流水 ${board.flowCount}';

/// 底部核对/待办私有卡标题：「核对账单 · 3 笔」。
String unifiedReviewTitle(ReconcileBoard board) => '核对账单 · ${board.count} 笔';

/// 金额千分位两位小数（不带 ¥）。
String formatMoney(double v) {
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

/// 北京时间的月份键（`YYYY-MM`）。
String beijingMonthKey(DateTime time) {
  final bj = time.toUtc().add(const Duration(hours: 8));
  return '${bj.year.toString().padLeft(4, '0')}-'
      '${bj.month.toString().padLeft(2, '0')}';
}

/// 首页「今日支出/净消费」统一纯函数：只统计已确认、未删除、kind 非 transfer/repayment 的支出，
/// 退款冲减；内部互转/还信用卡不计入。`occurred_at` 为空时回退 `created_at`。
ConsumptionSummary summarizeTodayConsumption(
  Iterable<dynamic> transactions, {
  DateTime? now,
}) {
  final t = now ?? DateTime.now();
  return summarizeConsumptionInMonth(
    transactions,
    beijingMonth: beijingMonthKey(t),
    beijingDate: beijingDayKey(t),
  );
}

/// 首页「月预算已用」统一纯函数：当月（北京时间）净消费，规则同 [summarizeTodayConsumption]。
ConsumptionSummary summarizeMonthConsumption(
  Iterable<dynamic> transactions, {
  DateTime? now,
}) {
  final t = now ?? DateTime.now();
  return summarizeConsumptionInMonth(
    transactions,
    beijingMonth: beijingMonthKey(t),
  );
}

/// 汇总某月（可选限定某天）的消费：已确认、未删除、非转账、退款冲减。
/// `occurred_at` 为空时回退 `created_at`；`pending` 不计。
ConsumptionSummary summarizeConsumptionInMonth(
  Iterable<dynamic> transactions, {
  required String beijingMonth,
  String? beijingDate,
}) {
  final rows = <Map<String, dynamic>>[];
  for (final raw in transactions) {
    if (raw is! Map) continue;
    final row = _m(raw);
    if (row.isEmpty) continue;
    if (_isDeleted(row)) continue;
    if (_s(row['confirm_status']).toLowerCase() == 'pending') continue;
    final whenRaw = _s(row['occurred_at'] ?? row['occurredAt']).isNotEmpty
        ? _s(row['occurred_at'] ?? row['occurredAt'])
        : _s(row['created_at'] ?? row['createdAt']);
    final when = DateTime.tryParse(whenRaw)?.toUtc();
    if (when == null) continue;
    if (beijingMonthKey(when) != beijingMonth) continue;
    if (beijingDate != null && beijingDayKey(when) != beijingDate) continue;
    rows.add(<String, dynamic>{...row, 'occurred_at': whenRaw});
  }
  // 复用 reconcile_merge 中按日汇总的同一口径：把过滤后的记录再按日汇总。
  final monthSummaries = <String, ConsumptionSummary>{};
  for (final row in rows) {
    final whenRaw = _s(row['occurred_at'] ?? row['occurredAt']).isNotEmpty
        ? _s(row['occurred_at'] ?? row['occurredAt'])
        : _s(row['created_at'] ?? row['createdAt']);
    final when = DateTime.tryParse(whenRaw)!.toUtc();
    final day = beijingDayKey(when);
    monthSummaries[day] = summarizeDayConsumption(rows, beijingDate: day);
  }
  var expense = 0.0;
  var refund = 0.0;
  var transfer = 0.0;
  var ec = 0;
  var rc = 0;
  var tc = 0;
  for (final s in monthSummaries.values) {
    expense += s.expense;
    refund += s.refund;
    transfer += s.creditCardRepayment;
    ec += s.expenseCount;
    rc += s.refundCount;
    tc += s.creditCardRepaymentCount;
  }
  final e = double.parse(expense.toStringAsFixed(2));
  final r = double.parse(refund.toStringAsFixed(2));
  final t = double.parse(transfer.toStringAsFixed(2));
  return ConsumptionSummary(
    expense: e,
    refund: r,
    creditCardRepayment: t,
    net: netConsumption(expense: e, refund: r, creditCardRepayment: t),
    expenseCount: ec,
    refundCount: rc,
    creditCardRepaymentCount: tc,
  );
}
