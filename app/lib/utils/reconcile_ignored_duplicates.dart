import 'duplicate_fingerprint.dart';

/// 一条「已忽略的疑似重复」记录（用于「今日待核对」页的恢复入口）。
///
/// 忽略只静音重复提醒，不会删除或合并账单；因此这里保留指纹与可匹配到的原始
/// 账单，供界面展示说明并提供「取消忽略」。纯数据类，不依赖 Flutter。
class IgnoredDuplicateEntry {
  /// 已写入服务端/本机会话的内容指纹（取消忽略时按它执行 DELETE）。
  final String fingerprint;

  /// 指纹匹配到的当前账单；账单已删除/不在本机缓存时为 null。
  final Map<String, dynamic>? transaction;

  const IgnoredDuplicateEntry({required this.fingerprint, this.transaction});

  bool get hasTransaction => transaction != null;

  /// 账单 ID（用于恢复时清掉本页会话内的暂存隐藏）。
  String get transactionId => transaction?['id']?.toString().trim() ?? '';

  /// 标题：优先交易对方，其次备注、分类，最后回退「疑似重复账单」。
  String get title {
    final tx = transaction;
    if (tx == null) return '已忽略的重复记录';
    for (final key in const <String>['counterparty', 'note', 'category']) {
      final value = tx[key]?.toString().trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return '疑似重复账单';
  }

  /// 金额（元）；缺失或非数字时为 null。
  double? get amount {
    final raw = transaction?['amount'];
    if (raw is num && raw.isFinite) return raw.toDouble();
    final parsed = num.tryParse(raw?.toString() ?? '');
    if (parsed == null || !parsed.isFinite) return null;
    return parsed.toDouble();
  }

  /// 发生时间原串（可能为空，由界面按原样或本地格式展示）。
  String get occurredAt => transaction?['occurred_at']?.toString().trim() ?? '';
}

/// 把已忽略指纹投影为可展示、可取消忽略的条目列表。
///
/// - 先按内容指纹匹配本机账单：同一指纹只取第一条匹配账单，避免重复渲染。
/// - 匹配不到账单的指纹仍会列出（标题「已忽略的重复记录」），否则用户永远无法取消
///   这些已删除/已不可见账单留下的忽略记录。
/// - 排序：有账单的按发生时间倒序在前，其次按指纹稳定排序；无账单的排最后。
List<IgnoredDuplicateEntry> ignoredDuplicateEntries(
  List<Map<String, dynamic>> transactions,
  Set<String> ignoredFingerprints, {
  String? fallbackOwnerId,
}) {
  if (ignoredFingerprints.isEmpty) return const <IgnoredDuplicateEntry>[];
  final txByFp = <String, Map<String, dynamic>>{};
  for (final tx in transactions) {
    final fp = duplicateContentFingerprintOfTx(
      tx,
      fallbackOwnerId: fallbackOwnerId,
    );
    if (!ignoredFingerprints.contains(fp)) continue;
    txByFp.putIfAbsent(fp, () => tx);
  }
  final entries = <IgnoredDuplicateEntry>[
    for (final fp in ignoredFingerprints)
      IgnoredDuplicateEntry(fingerprint: fp, transaction: txByFp[fp]),
  ];
  entries.sort((a, b) {
    final ta = DateTime.tryParse(a.occurredAt);
    final tb = DateTime.tryParse(b.occurredAt);
    if (ta != null && tb != null) {
      final byTime = tb.compareTo(ta);
      if (byTime != 0) return byTime;
    } else if (ta != null) {
      return -1;
    } else if (tb != null) {
      return 1;
    }
    return a.fingerprint.compareTo(b.fingerprint);
  });
  return entries;
}
