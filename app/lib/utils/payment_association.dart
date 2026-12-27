import 'bill_import_server_preview.dart';

/// 服务端 resolve 的 409 关联确认码（见 server/src/lib/receipt-association.ts）。
const String paymentAssociationNeedsConfirmation =
    'association_needs_confirmation';
const String paymentAssociationConflict = 'association_conflict';

/// 用户在关联确认/冲突弹窗里的明确选择，序列化为 resolve 请求体的 `association`。
class PaymentAssociationChoice {
  const PaymentAssociationChoice.link(String transactionId)
    : this._('link', transactionId);
  const PaymentAssociationChoice.newRecord() : this._('new', null);
  const PaymentAssociationChoice.skip() : this._('skip', null);
  const PaymentAssociationChoice._(this.action, this.transactionId);

  final String action;
  final String? transactionId;

  bool get isLink => action == 'link';
  bool get isNew => action == 'new';
  bool get isSkip => action == 'skip';

  Map<String, dynamic> toJson() => <String, dynamic>{
    'action': action,
    if (action == 'link' &&
        transactionId != null &&
        transactionId!.trim().isNotEmpty)
      'transaction_id': transactionId!.trim(),
  };
}

/// 从 resolve 的 409 响应解析出来、可直接渲染给用户确认的关联问题。
class PaymentAssociationIssue {
  const PaymentAssociationIssue({
    required this.code,
    required this.message,
    this.candidates = const <BillImportAssociationCandidate>[],
    this.differences = const <BillImportAssociationDifference>[],
    this.conflicts = const <BillImportAssociationConflict>[],
  });

  final String code;
  final String message;
  final List<BillImportAssociationCandidate> candidates;
  final List<BillImportAssociationDifference> differences;
  final List<BillImportAssociationConflict> conflicts;

  bool get isConflict => code == paymentAssociationConflict;
  bool get needsConfirmation => code == paymentAssociationNeedsConfirmation;

  /// 仅当 [code] 是两种关联 409 之一时返回解析结果；其他错误返回 null，
  /// 调用方应按普通错误处理（不得误弹关联选择）。
  static PaymentAssociationIssue? tryParse({
    String? code,
    String? message,
    Map<String, dynamic>? body,
  }) {
    final rawCode = _text(code).isNotEmpty ? _text(code) : _text(body?['error']);
    if (rawCode != paymentAssociationNeedsConfirmation &&
        rawCode != paymentAssociationConflict) {
      return null;
    }
    final association = body?['association'];
    final assoc = association is Map
        ? Map<String, dynamic>.from(association)
        : const <String, dynamic>{};
    final candidates = _parseList(
      body?['candidates'] ?? assoc['candidates'],
      BillImportAssociationCandidate.fromMap,
    );
    final differences = _parseList(
      body?['differences'] ?? assoc['differences'],
      BillImportAssociationDifference.fromMap,
    );
    final conflicts = _parseList(
      body?['conflicts'] ?? assoc['conflicts'],
      BillImportAssociationConflict.fromMap,
    );
    final serverMessage = _text(message).isNotEmpty
        ? _text(message)
        : _text(body?['message']);
    final fallback = rawCode == paymentAssociationConflict
        ? '服务端已拦截本次关联，不会覆盖原流水；请检查差异后明确选择。'
        : '发现可能重复的流水，需要你明确选择要关联哪一笔，或新建一笔。';
    return PaymentAssociationIssue(
      code: rawCode,
      message: serverMessage.isNotEmpty ? serverMessage : fallback,
      candidates: candidates,
      differences: differences,
      conflicts: conflicts,
    );
  }

  /// 后续冲突若没重复带候选（显式关联冲突的 409 不带 candidates），沿用上一次
  /// 已展示过的候选，避免用户失去可选项。
  PaymentAssociationIssue withCandidates(
    List<BillImportAssociationCandidate> fallback,
  ) {
    if (candidates.isNotEmpty || fallback.isEmpty) return this;
    return PaymentAssociationIssue(
      code: code,
      message: message,
      candidates: List<BillImportAssociationCandidate>.unmodifiable(fallback),
      differences: differences,
      conflicts: conflicts,
    );
  }
}

String _text(Object? value) => value == null ? '' : value.toString().trim();

List<T> _parseList<T>(Object? raw, T Function(Map) parse) {
  if (raw is! List) return <T>[];
  final out = <T>[];
  for (final item in raw) {
    if (item is Map) out.add(parse(item));
  }
  return List<T>.unmodifiable(out);
}
