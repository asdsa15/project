// B1 账单补导服务端预览模型。
//
// 与 `POST /api/transactions/import/preview` 返回契约一致（只读）：
// { summary: {total, importable, duplicates, events, ignored,
//             needs_confirmation, conflicts},
//   rows: [{ row, occurred_at, amount, type, kind, direction, serial, category,
//            note, counterparty, related_txn_no, action, reason, needs_amount,
//            exclude_from_ledger, event_id?, event_status?, linked_txn_id?,
//            can_restore, can_unlink, candidates?, differences?, conflicts?,
//            transaction_id?, matched_by? }] }
// 客户端只解析与展示，最终入账/跳过/建事件仍由服务端导入裁决。

int _intOf(Object? v, [int fallback = 0]) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim()) ?? fallback;
  return fallback;
}

double? _amountOf(Object? v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v.trim());
  return null;
}

bool _boolOf(Object? v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final s = v.trim().toLowerCase();
    return s == 'true' || s == '1' || s == 'yes';
  }
  return false;
}

String _strOf(Object? v) => (v ?? '').toString().trim();

List<T> _listOfMaps<T>(Object? raw, T Function(Map m) parse) {
  if (raw is! List) return <T>[];
  final out = <T>[];
  for (final item in raw) {
    if (item is Map) out.add(parse(item));
  }
  return List<T>.unmodifiable(out);
}

/// 服务端给出的同日同额候选流水（`needs_confirmation` 时用于让用户显式选择）。
class BillImportAssociationCandidate {
  const BillImportAssociationCandidate({
    required this.transactionId,
    this.amount,
    this.occurredAt = '',
    this.category = '',
    this.note = '',
    this.counterparty = '',
    this.type = '',
    this.kind = '',
    this.source = '',
    this.matchBy = '',
  });

  factory BillImportAssociationCandidate.fromMap(Map m) {
    final cents = _amountOf(m['amount_cents']);
    final amount =
        _amountOf(m['amount']) ?? (cents == null ? null : cents / 100.0);
    final id = _strOf(m['transaction_id']).isNotEmpty
        ? _strOf(m['transaction_id'])
        : (_strOf(m['id']).isNotEmpty ? _strOf(m['id']) : _strOf(m['txn_id']));
    return BillImportAssociationCandidate(
      transactionId: id,
      amount: amount,
      occurredAt: _strOf(m['occurred_at']),
      category: _strOf(m['category']),
      note: _strOf(m['note']),
      counterparty: _strOf(m['counterparty']),
      type: _strOf(m['type']),
      kind: _strOf(m['kind']),
      source: _strOf(m['source']),
      matchBy: _strOf(m['match_by']),
    );
  }

  final String transactionId;
  final double? amount;
  final String occurredAt;
  final String category;
  final String note;
  final String counterparty;
  final String type;
  final String kind;
  final String source;
  final String matchBy;

  String get dateLabel {
    final s = occurredAt;
    if (s.length >= 10) return s.substring(0, 10);
    return s;
  }

  /// 候选的一行说明：日期 · 金额 · 分类/备注 · 尾号。
  String get label {
    final parts = <String>[
      if (dateLabel.isNotEmpty) dateLabel,
      if (amount != null) '¥${amount!.toStringAsFixed(2)}',
      if (category.isNotEmpty) category,
      if (note.isNotEmpty) note,
      if (counterparty.isNotEmpty) counterparty,
    ];
    final tail = transactionId.length > 6
        ? transactionId.substring(transactionId.length - 6)
        : transactionId;
    if (tail.isNotEmpty) parts.add('流水 …$tail');
    return parts.join(' · ');
  }
}

/// 冲突时服务端给出的字段差异（例如金额、币种、方向）。
class BillImportAssociationDifference {
  const BillImportAssociationDifference({
    this.field = '',
    this.expected,
    this.actual,
    this.message = '',
  });

  factory BillImportAssociationDifference.fromMap(Map m) {
    return BillImportAssociationDifference(
      field: _strOf(m['field']),
      expected: m['expected'],
      actual: m['actual'],
      message: _strOf(m['message']),
    );
  }

  final String field;
  final Object? expected;
  final Object? actual;
  final String message;

  static const Map<String, String> _fieldLabels = <String, String>{
    'amount': '金额',
    'amount_cents': '金额',
    'currency': '币种',
    'direction': '收支方向',
    'type': '收支类型',
    'occurred_at': '交易日期',
    'category': '分类',
    'counterparty': '交易对方',
    'note': '备注',
    'kind': '交易种类',
    'transaction_no': '交易单号',
    'channel_txn_no': '渠道单号',
    'serial': '流水号',
    'related_txn_no': '关联单号',
  };

  String _valueText(Object? v) {
    if (v == null) return '—';
    final s = v.toString().trim();
    return s.isEmpty ? '—' : s;
  }

  String get fieldLabel =>
      _fieldLabels[field] ?? (field.isEmpty ? '字段' : field);

  String get describe {
    final head = '$fieldLabel：${_valueText(expected)} → ${_valueText(actual)}';
    return message.isEmpty ? head : '$head（$message）';
  }
}

/// 冲突码（服务端 receipt-association.ts 的 AssociationConflictCode）。
class BillImportAssociationConflict {
  const BillImportAssociationConflict({
    this.code = '',
    this.message = '',
    this.transactionId = '',
    this.claimedBy = '',
  });

  factory BillImportAssociationConflict.fromMap(Map m) {
    return BillImportAssociationConflict(
      code: _strOf(m['code']),
      message: _strOf(m['message']),
      transactionId: _strOf(m['transactionId'] ?? m['transaction_id']),
      claimedBy: _strOf(m['claimedBy'] ?? m['claimed_by']),
    );
  }

  final String code;
  final String message;
  final String transactionId;
  final String claimedBy;

  static const Map<String, String> _codeLabels = <String, String>{
    'unsupported_currency': '不支持该币种',
    'invalid_voucher': '凭证无效',
    'transaction_not_found': '目标流水不存在',
    'transaction_owner_mismatch': '目标流水不属于当前成员',
    'transaction_deleted': '目标流水已删除',
    'transaction_not_confirmed': '目标流水尚未确认',
    'direction_mismatch': '收支方向不一致',
    'currency_mismatch': '币种不一致',
    'amount_mismatch': '金额不一致',
    'transaction_no_conflict': '交易单号已被其他流水占用',
    'transaction_occupied': '目标流水已被其他凭证占用',
    'event_unavailable': '支付事件不可用',
    'event_owner_mismatch': '支付事件不属于当前成员',
  };

  String get codeLabel => _codeLabels[code] ?? code;

  String get describe {
    if (message.isNotEmpty) return message;
    return codeLabel;
  }
}

/// 服务端预览的单行。
class BillImportServerRow {
  const BillImportServerRow({
    required this.row,
    this.occurredAt = '',
    this.amount,
    this.type = '',
    this.kind = '',
    this.direction = '',
    this.serial = '',
    this.category = '',
    this.note = '',
    this.counterparty = '',
    this.relatedTxnNo = '',
    this.action = 'import',
    this.reason = 'ok',
    this.needsAmount = false,
    this.excludeFromLedger = false,
    this.eventId = '',
    this.eventStatus = '',
    this.linkedTxnId = '',
    this.canRestore = false,
    this.canUnlink = false,
    this.transactionId = '',
    this.matchedBy = '',
    this.candidates = const <BillImportAssociationCandidate>[],
    this.differences = const <BillImportAssociationDifference>[],
    this.conflicts = const <BillImportAssociationConflict>[],
  });

  /// CSV 数据行号（与本地预览/导入错误行号同一口径）。
  final int row;
  final String occurredAt;
  final double? amount;
  final String type;
  final String kind;
  final String direction;
  final String serial;
  final String category;
  final String note;
  final String counterparty;
  final String relatedTxnNo;

  /// import / duplicate / event / ignored / needs_confirmation / conflict
  final String action;

  /// ok / duplicate_txn / duplicate_event / ignored_event / non_ledger /
  /// missing_amount / unknown_direction
  final String reason;

  final bool needsAmount;
  final bool excludeFromLedger;
  final String eventId;
  final String eventStatus;
  final String linkedTxnId;
  final bool canRestore;
  final bool canUnlink;
  final String transactionId;
  final String matchedBy;
  final List<BillImportAssociationCandidate> candidates;
  final List<BillImportAssociationDifference> differences;
  final List<BillImportAssociationConflict> conflicts;

  bool get isImport => action == 'import';
  bool get isDuplicate => action == 'duplicate';
  bool get isEvent => action == 'event';
  bool get isIgnored => action == 'ignored';
  bool get isNeedsConfirmation => action == 'needs_confirmation';
  bool get isConflict => action == 'conflict';

  /// 提交前必须由用户显式选择（关联候选 / 新建 / 跳过）的行。
  bool get requiresChoice => isNeedsConfirmation || isConflict;

  bool get isRefund => kind == 'refund' || direction == 'refund';
  bool get isTransfer => kind == 'transfer' || type == 'transfer';
  bool get isMissingAmount => needsAmount || reason == 'missing_amount';
  bool get isUnknownDirection =>
      reason == 'unknown_direction' || direction == 'unknown';
  bool get hasLinkedTxn => linkedTxnId.isNotEmpty && eventStatus == 'resolved';

  /// 主要标识：重复 / 转账 / 退款 / 缺金额 / 方向不明 / 已忽略事件。
  String get primaryLabel {
    if (isConflict) return '冲突 · 已拦截';
    if (isNeedsConfirmation) return '需确认 · 同日同额候选';
    if (isDuplicate) return '重复，已跳过';
    if (isIgnored) return '已忽略的重复事件';
    if (isMissingAmount) return '缺金额 · 待补';
    if (isUnknownDirection) return '方向不明 · 待确认';
    if (isRefund) return '退款 · 记支付事件';
    if (isTransfer) return '转账 · 记支付事件（不计收支）';
    return '支付事件 · 待核对';
  }

  String get reasonLabel {
    switch (reason) {
      case 'duplicate_txn':
        return '与已有流水重复';
      case 'duplicate_event':
        return '与已有支付事件重复';
      case 'ignored_event':
        return '命中了之前忽略的事件';
      case 'non_ledger':
        return '不计收支（转账/还款等）';
      case 'missing_amount':
        return '缺少金额，导入后进入待核对';
      case 'unknown_direction':
        return '方向不明（既非收入也非支出），导入后进入待核对';
      case 'trusted_serial_match':
        return '可信交易单号匹配到已有流水';
      case 'payment_event_binding':
        return '已由支付事件关联';
      case 'confirmed_relation':
        return '已确认凭证关联';
      case 'explicit_choice':
        return '按你的选择关联既有流水';
      case 'explicit_new':
        return '按你的选择新建';
      case 'explicit_skip':
        return '按你的选择跳过';
      case 'single_candidate_needs_confirmation':
      case 'multiple_candidates_need_confirmation':
      case 'needs_confirmation':
        return '存在同日同额候选，请明确选择关联、新建或跳过';
      case 'ok':
        return isDuplicate ? '重复，已跳过' : '可入账';
      default:
        if (conflicts.isNotEmpty) return conflicts.first.describe;
        return reason;
    }
  }

  /// 服务端 matched_by 的中文说明。
  String get matchedByLabel {
    switch (matchedBy) {
      case 'trusted_serial':
        return '可信交易单号';
      case 'payment_event':
        return '支付事件绑定';
      case 'existing_relation':
        return '已确认凭证关联';
      case 'explicit_choice':
        return '手动选择候选';
      case 'explicit_new':
        return '手动新建';
      default:
        return matchedBy;
    }
  }

  String get eventStatusLabel {
    switch (eventStatus) {
      case 'pending':
        return '待补全';
      case 'recorded':
        return '已记录，未入账';
      case 'resolved':
        return '已关联流水';
      case 'ignored':
        return '已忽略';
      default:
        return '';
    }
  }
}

/// 服务端预览结果。
class BillImportServerPreview {
  const BillImportServerPreview({
    required this.total,
    required this.importable,
    required this.duplicates,
    required this.events,
    required this.rows,
    this.ignored = 0,
    this.needsConfirmation = 0,
    this.conflicts = 0,
  });

  final int total;
  final int importable;
  final int duplicates;
  final int events;
  final List<BillImportServerRow> rows;
  final int ignored;
  final int needsConfirmation;
  final int conflicts;

  /// 非直接入账的行（重复、支付事件、已忽略事件），供预览列表逐条展示。
  List<BillImportServerRow> get attentionRows =>
      rows.where((r) => !r.isImport).toList(growable: false);

  int get ignoredCount => rows.where((r) => r.isIgnored).length;
  int get missingAmountCount => rows.where((r) => r.isMissingAmount).length;
  int get unknownDirectionCount =>
      rows.where((r) => r.isUnknownDirection).length;
  int get transferCount => rows.where((r) => r.isTransfer).length;
  int get refundCount => rows.where((r) => r.isRefund).length;
  int get resolvedCount =>
      rows.where((r) => r.isEvent && r.eventStatus == 'resolved').length;
  int get unlinkableCount => rows.where((r) => r.canUnlink).length;
  int get restorableCount => rows.where((r) => r.canRestore).length;
  int get confirmationCount => rows.where((r) => r.isNeedsConfirmation).length;
  int get conflictCount => rows.where((r) => r.isConflict).length;

  /// 需要用户先做出显式选择（关联 / 新建 / 跳过）的行。
  List<BillImportServerRow> get choiceRows =>
      rows.where((r) => r.requiresChoice).toList(growable: false);

  /// 仍存在未决选择的行数（0 才允许提交）。
  int unresolvedChoiceCount(Set<int> decidedRows) =>
      choiceRows.where((r) => !decidedRows.contains(r.row)).length;

  String get summaryLine {
    final parts = <String>[
      '共 $total 行',
      '可入账 $importable',
      '重复跳过 $duplicates',
      '支付事件/待核对 $events',
      if (needsConfirmation > 0) '待确认 $needsConfirmation',
      if (conflicts > 0) '冲突 $conflicts',
    ];
    return parts.join(' · ');
  }

  String get detailLine {
    final parts = <String>[];
    if (missingAmountCount > 0) parts.add('缺金额 $missingAmountCount');
    if (unknownDirectionCount > 0) parts.add('方向不明 $unknownDirectionCount');
    if (transferCount > 0) parts.add('转账 $transferCount');
    if (refundCount > 0) parts.add('退款 $refundCount');
    if (ignoredCount > 0) parts.add('已忽略事件 $ignoredCount');
    if (resolvedCount > 0) parts.add('已关联 $resolvedCount');
    if (confirmationCount > 0) parts.add('待确认候选 $confirmationCount');
    if (conflictCount > 0) parts.add('冲突拦截 $conflictCount');
    return parts.join(' · ');
  }
}

/// 解析服务端预览；结构不合法（没有 rows 列表）返回 null。
BillImportServerPreview? parseBillImportServerPreview(Object? json) {
  if (json is! Map) return null;
  final rawRows = json['rows'];
  if (rawRows is! List) return null;
  final rows = <BillImportServerRow>[];
  for (final raw in rawRows) {
    if (raw is! Map) continue;
    rows.add(
      BillImportServerRow(
        row: _intOf(raw['row']),
        occurredAt: _strOf(raw['occurred_at']),
        amount: _amountOf(raw['amount']),
        type: _strOf(raw['type']),
        kind: _strOf(raw['kind']),
        direction: _strOf(raw['direction']),
        serial: _strOf(raw['serial']),
        category: _strOf(raw['category']),
        note: _strOf(raw['note']),
        counterparty: _strOf(raw['counterparty']),
        relatedTxnNo: _strOf(raw['related_txn_no']),
        action: _strOf(raw['action']).isEmpty
            ? 'import'
            : _strOf(raw['action']),
        reason: _strOf(raw['reason']).isEmpty ? 'ok' : _strOf(raw['reason']),
        needsAmount: _boolOf(raw['needs_amount']),
        excludeFromLedger: _boolOf(raw['exclude_from_ledger']),
        eventId: _strOf(raw['event_id']),
        eventStatus: _strOf(raw['event_status']),
        linkedTxnId: _strOf(raw['linked_txn_id']),
        canRestore: _boolOf(raw['can_restore']),
        canUnlink: _boolOf(raw['can_unlink']),
        transactionId: _strOf(raw['transaction_id']).isNotEmpty
            ? _strOf(raw['transaction_id'])
            : _strOf(raw['id']),
        matchedBy: _strOf(raw['matched_by']),
        candidates: _listOfMaps<BillImportAssociationCandidate>(
          raw['candidates'],
          BillImportAssociationCandidate.fromMap,
        ),
        differences: _listOfMaps<BillImportAssociationDifference>(
          raw['differences'],
          BillImportAssociationDifference.fromMap,
        ),
        conflicts: _listOfMaps<BillImportAssociationConflict>(
          raw['conflicts'],
          BillImportAssociationConflict.fromMap,
        ),
      ),
    );
  }
  final summary = json['summary'] is Map ? json['summary'] as Map : const {};
  final computedImportable = rows.where((r) => r.isImport).length;
  final computedDuplicates = rows.where((r) => r.isDuplicate).length;
  final computedEvents = rows.where((r) => r.isEvent || r.isIgnored).length;
  final computedIgnored = rows.where((r) => r.isIgnored).length;
  final computedConfirmation = rows.where((r) => r.isNeedsConfirmation).length;
  final computedConflicts = rows.where((r) => r.isConflict).length;
  return BillImportServerPreview(
    total: summary.containsKey('total')
        ? _intOf(summary['total'])
        : rows.length,
    importable: summary.containsKey('importable')
        ? _intOf(summary['importable'])
        : computedImportable,
    duplicates: summary.containsKey('duplicates')
        ? _intOf(summary['duplicates'])
        : computedDuplicates,
    events: summary.containsKey('events')
        ? _intOf(summary['events'])
        : computedEvents,
    rows: List<BillImportServerRow>.unmodifiable(rows),
    ignored: summary.containsKey('ignored')
        ? _intOf(summary['ignored'])
        : computedIgnored,
    needsConfirmation: summary.containsKey('needs_confirmation')
        ? _intOf(summary['needs_confirmation'])
        : computedConfirmation,
    conflicts: summary.containsKey('conflicts')
        ? _intOf(summary['conflicts'])
        : computedConflicts,
  );
}
