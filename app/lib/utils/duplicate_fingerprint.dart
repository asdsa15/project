/// v2.5.15 疑似重复账单内容指纹（与服务端 `reconcile.ts duplicateContentFingerprint` 完全同算法）。
///
/// 由账单内容构成：成员 + 方向 + 金额（分） + 发生分钟（UTC） + 对方/备注归一化，
/// 不依赖交易 ID，确保同步、离线上传、重新导入、换设备后忽略状态一致且不误杀同额不同时间流水。
library;

int? _parseTsMs(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty) return null;
  if (!RegExp(r'([zZ]|[+-]\d\d:?\d\d)$').hasMatch(s)) {
    s = '${s.replaceFirst(' ', 'T')}Z';
  }
  final dt = DateTime.tryParse(s);
  return dt?.toUtc().millisecondsSinceEpoch;
}

String _firstNonEmpty(String? a, String? b) {
  final sa = (a ?? '').trim();
  if (sa.isNotEmpty) return sa;
  return (b ?? '').trim();
}

/// 单笔交易内容指纹。
String duplicateContentFingerprint({
  required String ownerId,
  required String? type,
  required num? amount,
  required String? occurredAt,
  String? counterparty,
  String? note,
}) {
  final typeNorm = (type ?? 'expense').trim().toLowerCase();
  final cents = amount == null ? 0 : (amount * 100).round();
  final ms = _parseTsMs(occurredAt);
  final minuteBucket = ms != null ? '${ms ~/ 60000}' : (occurredAt ?? '').trim();
  final rawLabel = _firstNonEmpty(counterparty, note);
  final labelNorm = rawLabel.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  return 'v1|$ownerId|$typeNorm|$cents|$minuteBucket|$labelNorm';
}

/// 从交易 Map 计算内容指纹。
String duplicateContentFingerprintOfTx(
  Map<String, dynamic> tx, {
  String? fallbackOwnerId,
}) {
  final ownerId = (tx['owner_id']?.toString().trim().isNotEmpty == true)
      ? tx['owner_id'].toString().trim()
      : (fallbackOwnerId ?? '').trim();
  final amountRaw = tx['amount'];
  final num? amount = amountRaw is num
      ? amountRaw
      : num.tryParse(amountRaw?.toString() ?? '');
  return duplicateContentFingerprint(
    ownerId: ownerId,
    type: tx['type']?.toString(),
    amount: amount,
    occurredAt: tx['occurred_at']?.toString(),
    counterparty: tx['counterparty']?.toString(),
    note: tx['note']?.toString(),
  );
}

/// 一组疑似重复交易中需要写入忽略的内容指纹（含非首笔，以及单条时自身）。
List<String> duplicateGroupFingerprints(
  List<Map<String, dynamic>> group, {
  String? fallbackOwnerId,
}) {
  if (group.isEmpty) return const <String>[];
  final targets = group.length > 1 ? group.skip(1) : group;
  return targets
      .map((tx) => duplicateContentFingerprintOfTx(tx, fallbackOwnerId: fallbackOwnerId))
      .toSet()
      .toList(growable: false);
}

/// 判定一组疑似重复是否已被忽略：组内所有非首笔都命中已忽略指纹集合。
bool isDuplicateGroupIgnored(
  List<Map<String, dynamic>> group,
  Set<String> ignoredFingerprints, {
  String? fallbackOwnerId,
}) {
  if (group.isEmpty || ignoredFingerprints.isEmpty) return false;
  final fps = duplicateGroupFingerprints(group, fallbackOwnerId: fallbackOwnerId);
  if (fps.isEmpty) return false;
  return fps.every(ignoredFingerprints.contains);
}
