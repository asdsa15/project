// LifeOS 2.7.x · D 财务日历：服务端协议模型与 API 封装。
//
// 页面只通过 AppState.client 的 `requestJson` 访问 `/api/finance-calendar`：
//   GET  /api/finance-calendar?from=&days=30&filter=pending|all|confirmed|skipped
//   GET  /api/finance-calendar/summary?from=&days=30
//   POST /api/finance-calendar/occurrences/:key/confirm
//        body { mode: 'handled'|'link', txn_id?, expected_version, idempotency_key }
//   POST /api/finance-calendar/occurrences/:key/skip|unskip|unmatch
//        body { expected_version, idempotency_key }
//
// 金额一律为整数分（原币 amount_cents / 折人民币 amount_cny_cents）；
// 本模块只建立/解除「发生项 ↔ 已有流水」的关联，不新建、不修改任何流水。
import '../../services/app_state.dart';

/* -------------------------------------------------------------------------- */
/* JSON 解析小工具                                                              */
/* -------------------------------------------------------------------------- */

Map<String, dynamic> _asMap(Object? raw) {
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return const <String, dynamic>{};
}

List<Map<String, dynamic>> _asMapList(Object? raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  return raw
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .toList(growable: false);
}

String _text(Object? raw, [String fallback = '']) {
  if (raw == null) return fallback;
  final text = raw.toString().trim();
  return text.isEmpty ? fallback : text;
}

String? _textOrNull(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  return text.isEmpty ? null : text;
}

int _int(Object? raw, [int fallback = 0]) {
  if (raw is int) return raw;
  if (raw is num) return raw.round();
  return int.tryParse(raw?.toString() ?? '') ?? fallback;
}

int? _intOrNull(Object? raw) {
  if (raw == null) return null;
  if (raw is int) return raw;
  if (raw is num) return raw.round();
  return int.tryParse(raw.toString());
}

bool _flag(Object? raw) =>
    raw == true || raw == 1 || raw == '1' || raw == 'true';

List<String> _stringList(Object? raw) {
  if (raw is! List) return const <String>[];
  final out = <String>[];
  for (final item in raw) {
    final text = item?.toString().trim() ?? '';
    if (text.isNotEmpty) out.add(text);
  }
  return out;
}

/* -------------------------------------------------------------------------- */
/* 日历发生项                                                                    */
/* -------------------------------------------------------------------------- */

/// 已关联的流水（仅确认人本人可见；其他成员在共享订阅上拿到空列表）。
class FinanceCalendarLink {
  const FinanceCalendarLink({required this.txnId, required this.linkedAt});

  final String txnId;
  final String linkedAt;

  factory FinanceCalendarLink.fromJson(Map<String, dynamic> json) =>
      FinanceCalendarLink(
        txnId: _text(json['txn_id']),
        linkedAt: _text(json['linked_at']),
      );
}

/// 服务端匹配候选（`409 ambiguous_match` 的 `candidates` 或 `item.candidates`）。
class MatchCandidate {
  const MatchCandidate({
    required this.txnId,
    required this.amountCents,
    required this.currency,
    required this.date,
    required this.type,
    required this.merchant,
    required this.note,
    required this.category,
  });

  final String txnId;
  final int amountCents;
  final String currency;
  final String date;
  final String type;
  final String merchant;
  final String note;
  final String category;

  factory MatchCandidate.fromJson(Map<String, dynamic> json) => MatchCandidate(
        txnId: _text(json['txn_id']),
        amountCents: _int(json['amount_cents']),
        currency: _text(json['currency'], 'CNY').toUpperCase(),
        date: _text(json['date']),
        type: _text(json['type']),
        merchant: _text(json['merchant'], _text(json['counterparty'])),
        note: _text(json['note']),
        category: _text(json['category']),
      );
}

/// 一条「某来源在某具体日期的一期」发生项（key 唯一：`kind:source_id:YYYY-MM-DD`）。
class FinanceCalendarItem {
  const FinanceCalendarItem({
    required this.key,
    required this.kind,
    required this.sourceId,
    required this.title,
    required this.occurrenceDate,
    required this.amountCents,
    required this.overrideAmountCents,
    required this.currency,
    required this.fxStatus,
    required this.amountCnyCents,
    required this.direction,
    required this.amountSemantics,
    required this.expenseCandidate,
    required this.shared,
    required this.status,
    required this.overdue,
    required this.version,
    required this.hasLink,
    required this.linksVisible,
    required this.links,
    required this.candidates,
    required this.note,
    required this.category,
    required this.counterparty,
    required this.billingCycle,
  });

  final String key;
  final String kind;
  final String sourceId;
  final String title;
  final String occurrenceDate;
  final int? amountCents;
  final int? overrideAmountCents;
  final String currency;
  final String fxStatus;
  final int? amountCnyCents;

  /// `in` 收入/应收；`out` 支出/到期还款。
  final String direction;
  final String amountSemantics;
  final bool expenseCandidate;
  final bool shared;
  final String status;
  final bool overdue;
  final int version;
  final bool hasLink;
  final bool linksVisible;
  final List<FinanceCalendarLink> links;
  final List<MatchCandidate> candidates;
  final String? note;
  final String? category;
  final String? counterparty;
  final String? billingCycle;

  bool get pending => status == 'pending';
  bool get confirmed => status == 'confirmed';
  bool get skipped => status == 'skipped';
  bool get incoming => direction == 'in';
  bool get fxMissing => fxStatus == 'missing';

  /// 服务端金额为整数分；缺失或 0 时界面显示「金额待定」。
  bool get amountKnown => amountCents != null && amountCents! > 0;

  factory FinanceCalendarItem.fromJson(Map<String, dynamic> json) {
    final links = _asMapList(json['links'])
        .map(FinanceCalendarLink.fromJson)
        .toList(growable: false);
    return FinanceCalendarItem(
      key: _text(json['key']),
      kind: _text(json['kind']),
      sourceId: _text(json['source_id']),
      title: _text(json['title'], '未命名'),
      occurrenceDate: _text(json['occurrence_date']),
      amountCents: _intOrNull(json['amount_cents']),
      overrideAmountCents: _intOrNull(json['override_amount_cents']),
      currency: _text(json['currency'], 'CNY').toUpperCase(),
      fxStatus: _text(json['fx_status'], 'not_needed'),
      amountCnyCents: _intOrNull(json['amount_cny_cents']),
      direction: _text(json['direction'], 'out'),
      amountSemantics: _text(json['amount_semantics']),
      expenseCandidate: _flag(json['expense_candidate']),
      shared: _flag(json['shared']),
      status: _text(json['status'], 'pending'),
      overdue: _flag(json['overdue']),
      version: _int(json['version']),
      hasLink: _flag(json['has_link']),
      linksVisible: _flag(json['links_visible']),
      links: links,
      candidates: _asMapList(json['candidates'])
          .map(MatchCandidate.fromJson)
          .toList(growable: false),
      note: _textOrNull(json['note']),
      category: _textOrNull(json['category']),
      counterparty: _textOrNull(json['counterparty']),
      billingCycle: _textOrNull(json['billing_cycle']),
    );
  }
}

/// 日历视图自带的计数汇总（覆盖窗口内全部状态，不受 filter 影响）。
class CalendarCounts {
  const CalendarCounts({
    required this.total,
    required this.pending,
    required this.confirmed,
    required this.skipped,
    required this.pendingOutCents,
    required this.pendingInCents,
    required this.confirmedOutCents,
    required this.confirmedInCents,
    required this.missingFxCount,
  });

  final int total;
  final int pending;
  final int confirmed;
  final int skipped;
  final int pendingOutCents;
  final int pendingInCents;
  final int confirmedOutCents;
  final int confirmedInCents;
  final int missingFxCount;

  factory CalendarCounts.fromJson(Map<String, dynamic> json) => CalendarCounts(
        total: _int(json['total']),
        pending: _int(json['pending']),
        confirmed: _int(json['confirmed']),
        skipped: _int(json['skipped']),
        pendingOutCents: _int(json['pending_out_cents']),
        pendingInCents: _int(json['pending_in_cents']),
        confirmedOutCents: _int(json['confirmed_out_cents']),
        confirmedInCents: _int(json['confirmed_in_cents']),
        missingFxCount: _int(json['missing_fx_count']),
      );
}

/// 没有到期日的待收报销：服务端不伪造日期，单独列出，不进入 items。
class UndatedReceivable {
  const UndatedReceivable({
    required this.id,
    required this.title,
    required this.counterparty,
    required this.remainingCents,
    required this.status,
  });

  final String id;
  final String title;
  final String? counterparty;
  final int remainingCents;
  final String status;

  factory UndatedReceivable.fromJson(Map<String, dynamic> json) =>
      UndatedReceivable(
        id: _text(json['id']),
        title: _text(json['title'], '待收报销'),
        counterparty: _textOrNull(json['counterparty']),
        remainingCents: _int(json['remaining_cents']),
        status: _text(json['status']),
      );
}

/// `GET /api/finance-calendar` 的完整响应。
class FinanceCalendarView {
  const FinanceCalendarView({
    required this.from,
    required this.to,
    required this.days,
    required this.today,
    required this.filter,
    required this.items,
    required this.summary,
    required this.undatedReceivables,
  });

  final String from;
  final String to;
  final int days;
  final String today;
  final String filter;
  final List<FinanceCalendarItem> items;
  final CalendarCounts summary;
  final List<UndatedReceivable> undatedReceivables;

  factory FinanceCalendarView.fromJson(Map<String, dynamic> json) =>
      FinanceCalendarView(
        from: _text(json['from']),
        to: _text(json['to']),
        days: _int(json['days'], 30),
        today: _text(json['today']),
        filter: _text(json['filter'], 'pending'),
        items: _asMapList(json['items'])
            .map(FinanceCalendarItem.fromJson)
            .toList(growable: false),
        summary: CalendarCounts.fromJson(_asMap(json['summary'])),
        undatedReceivables: _asMapList(json['undated_receivables'])
            .map(UndatedReceivable.fromJson)
            .toList(growable: false),
      );
}

/* -------------------------------------------------------------------------- */
/* 区间净支出汇总                                                                 */
/* -------------------------------------------------------------------------- */

class SummaryTotals {
  const SummaryTotals({
    required this.expenseCents,
    required this.refundCents,
    required this.netExpenseCents,
    required this.incomeCents,
    required this.expenseCount,
    required this.refundCount,
    required this.incomeCount,
    required this.excludedTransferCount,
  });

  final int expenseCents;
  final int refundCents;
  final int netExpenseCents;
  final int incomeCents;
  final int expenseCount;
  final int refundCount;
  final int incomeCount;
  final int excludedTransferCount;

  factory SummaryTotals.fromJson(Map<String, dynamic> json) => SummaryTotals(
        expenseCents: _int(json['expense_cents']),
        refundCents: _int(json['refund_cents']),
        netExpenseCents: _int(json['net_expense_cents']),
        incomeCents: _int(json['income_cents']),
        expenseCount: _int(json['expense_count']),
        refundCount: _int(json['refund_count']),
        incomeCount: _int(json['income_count']),
        excludedTransferCount: _int(json['excluded_transfer_count']),
      );
}

class SummaryTransfers {
  const SummaryTransfers({
    required this.count,
    required this.outCents,
    required this.inCents,
  });

  final int count;
  final int outCents;
  final int inCents;

  factory SummaryTransfers.fromJson(Map<String, dynamic> json) =>
      SummaryTransfers(
        count: _int(json['count']),
        outCents: _int(json['out_cents']),
        inCents: _int(json['in_cents']),
      );
}

class SummaryPending {
  const SummaryPending({
    required this.count,
    required this.transferCount,
  });

  final int count;
  final int transferCount;

  factory SummaryPending.fromJson(Map<String, dynamic> json) => SummaryPending(
        count: _int(json['count']),
        transferCount: _int(json['transfer_count']),
      );
}

class PlannedSummary {
  const PlannedSummary({
    required this.pendingCount,
    required this.pendingOutCents,
    required this.pendingInCents,
    required this.confirmedCount,
    required this.confirmedOutCents,
    required this.confirmedInCents,
    required this.skippedCount,
    required this.missingFxCount,
  });

  final int pendingCount;
  final int pendingOutCents;
  final int pendingInCents;
  final int confirmedCount;
  final int confirmedOutCents;
  final int confirmedInCents;
  final int skippedCount;
  final int missingFxCount;

  factory PlannedSummary.fromJson(Map<String, dynamic> json) => PlannedSummary(
        pendingCount: _int(json['pending_count']),
        pendingOutCents: _int(json['pending_out_cents']),
        pendingInCents: _int(json['pending_in_cents']),
        confirmedCount: _int(json['confirmed_count']),
        confirmedOutCents: _int(json['confirmed_out_cents']),
        confirmedInCents: _int(json['confirmed_in_cents']),
        skippedCount: _int(json['skipped_count']),
        missingFxCount: _int(json['missing_fx_count']),
      );
}

/// 缺失汇率的币种桶（金额为原币分）。
class CurrencyBucket {
  const CurrencyBucket({
    required this.currency,
    required this.missingFx,
    required this.expenseCents,
    required this.refundCents,
    required this.expenseCount,
    required this.refundCount,
    required this.incomeCount,
  });

  final String currency;
  final bool missingFx;
  final int expenseCents;
  final int refundCents;
  final int expenseCount;
  final int refundCount;
  final int incomeCount;

  factory CurrencyBucket.fromJson(Map<String, dynamic> json) => CurrencyBucket(
        currency: _text(json['currency']),
        missingFx: _flag(json['missing_fx']),
        expenseCents: _int(json['expense_cents']),
        refundCents: _int(json['refund_cents']),
        expenseCount: _int(json['expense_count']),
        refundCount: _int(json['refund_count']),
        incomeCount: _int(json['income_count']),
      );
}

/// `GET /api/finance-calendar/summary` 的响应（已确认口径，人民币）。
class FinanceSummary {
  const FinanceSummary({
    required this.from,
    required this.to,
    required this.days,
    required this.totals,
    required this.transfers,
    required this.pending,
    required this.planned,
    required this.missingFx,
    required this.pendingItemsTotal,
  });

  final String from;
  final String to;
  final int days;
  final SummaryTotals totals;
  final SummaryTransfers transfers;
  final SummaryPending pending;
  final PlannedSummary planned;
  final List<CurrencyBucket> missingFx;
  final int pendingItemsTotal;

  factory FinanceSummary.fromJson(Map<String, dynamic> json) => FinanceSummary(
        from: _text(json['from']),
        to: _text(json['to']),
        days: _int(json['days'], 30),
        totals: SummaryTotals.fromJson(_asMap(json['totals'])),
        transfers: SummaryTransfers.fromJson(_asMap(json['transfers'])),
        pending: SummaryPending.fromJson(_asMap(json['pending'])),
        planned: PlannedSummary.fromJson(_asMap(json['planned'])),
        missingFx: _asMapList(json['missing_fx'])
            .map(CurrencyBucket.fromJson)
            .toList(growable: false),
        pendingItemsTotal: _int(json['pending_items_total']),
      );
}

/* -------------------------------------------------------------------------- */
/* 动作返回                                                                      */
/* -------------------------------------------------------------------------- */

class OccurrenceActionResult {
  const OccurrenceActionResult({
    required this.ok,
    required this.replayed,
    required this.linkedTxnIds,
    required this.mode,
    required this.warnings,
    required this.occurrence,
  });

  final bool ok;

  /// true：幂等重放（重复点击或服务端按状态判定的重复提交），结果与首次一致。
  final bool replayed;
  final List<String> linkedTxnIds;

  /// 'linked' | 'handled' | null
  final String? mode;
  final List<String> warnings;
  final FinanceCalendarItem? occurrence;

  factory OccurrenceActionResult.fromJson(Map<String, dynamic> json) =>
      OccurrenceActionResult(
        ok: json['ok'] != false,
        replayed: _flag(json['replayed']),
        linkedTxnIds: _stringList(json['linked_txn_ids']),
        mode: _textOrNull(json['mode']),
        warnings: _stringList(json['warnings']),
        occurrence: json['occurrence'] is Map
            ? FinanceCalendarItem.fromJson(_asMap(json['occurrence']))
            : null,
      );
}

/* -------------------------------------------------------------------------- */
/* API                                                                          */
/* -------------------------------------------------------------------------- */

/// `/api/finance-calendar` 的客户端封装。
class FinanceCalendarApi {
  FinanceCalendarApi(this.state);

  final AppState state;

  static const String _base = '/api/finance-calendar';

  Future<FinanceCalendarView> fetchCalendar({
    String filter = 'pending',
    int days = 30,
    String? from,
    bool includeCandidates = false,
  }) async {
    final query = <String, String>{
      'days': '$days',
      'filter': filter,
      if (from != null && from.isNotEmpty) 'from': from,
      if (includeCandidates) 'include_candidates': '1',
    };
    final json = await state.client.requestJson(
      'GET',
      '$_base?${Uri(queryParameters: query).query}',
    );
    return FinanceCalendarView.fromJson(json);
  }

  Future<FinanceSummary> fetchSummary({String? from, int days = 30}) async {
    final query = <String, String>{
      'days': '$days',
      if (from != null && from.isNotEmpty) 'from': from,
    };
    final json = await state.client.requestJson(
      'GET',
      '$_base/summary?${Uri(queryParameters: query).query}',
    );
    return FinanceSummary.fromJson(json);
  }

  /// 「确认已处理」：只记录状态，不关联流水（不产生假流水）。
  Future<OccurrenceActionResult> confirmHandled(
    String key, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'confirm', <String, dynamic>{
        'mode': 'handled',
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  /// 「确认并关联流水」— 自动匹配：由服务端在同周期内找唯一候选。
  ///
  /// 使用 `mode=link` 而非 `auto`：没有匹配时返回 409 `no_matching_transaction`，
  /// 不会把「想关联」静默降级为只标记已处理（那会锁死该期，无法再补关联）。
  Future<OccurrenceActionResult> confirmAutoLink(
    String key, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'confirm', <String, dynamic>{
        'mode': 'link',
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  /// 「确认并关联流水」— 明确关联选中的那一笔已有流水。
  Future<OccurrenceActionResult> confirmLinkTxn(
    String key,
    String txnId, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'confirm', <String, dynamic>{
        'txn_id': txnId,
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  /// 跳过本期（只影响这一期，后续各期照常）。
  Future<OccurrenceActionResult> skip(
    String key, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'skip', <String, dynamic>{
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  /// 恢复待处理。
  Future<OccurrenceActionResult> unskip(
    String key, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'unskip', <String, dynamic>{
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  /// 解除关联并恢复待处理；原流水不动。
  Future<OccurrenceActionResult> unmatch(
    String key, {
    required int expectedVersion,
    required String idempotencyKey,
  }) =>
      _post(key, 'unmatch', <String, dynamic>{
        'expected_version': expectedVersion,
        'idempotency_key': idempotencyKey,
      });

  Future<OccurrenceActionResult> _post(
    String key,
    String action,
    Map<String, dynamic> body,
  ) async {
    final path = '$_base/occurrences/${Uri.encodeComponent(key)}/$action';
    final json = await state.client.requestJson('POST', path, body: body);
    return OccurrenceActionResult.fromJson(json);
  }
}
