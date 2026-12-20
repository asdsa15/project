import 'period.dart';

/// 把金额统一成「分」，避免浮点误差把 12.30 和 12.3 当成两笔不同的钱。
/// 非数字 / 非有限金额返回 null：这种脏数据不参与疑似重复分组。
int? _amountCents(Object? raw) {
  if (raw is num && raw.isFinite) return (raw.toDouble() * 100).round();
  return null;
}

/// 找出「疑似重复」的账单分组。
///
/// 规则（见 wave2 契约第 4 节）：
/// - 已删除（`deleted_at != null`）与时间无法解析的账单跳过；
/// - 同一成员（owner_id）+ 同一方向（type）+ 同一金额（保留 2 位小数）归入同一桶；
/// - 桶内按 `occurred_at` 时间升序排列，相邻两条相差不超过 5 分钟就连成一组；
/// - 只返回长度 >= 2 的组，组内与组间都按时间升序。
///
/// 纯函数，不修改入参列表与其中的 map。
List<List<Map<String, dynamic>>> findDuplicateGroups(
    List<Map<String, dynamic>> transactions) {
  final buckets = <String, List<Map<String, dynamic>>>{};
  for (final tx in transactions) {
    if (tx['deleted_at'] != null) continue;
    final at = parseLedgerTimestamp(tx['occurred_at']);
    if (at == null) continue;
    final cents = _amountCents(tx['amount']);
    if (cents == null) continue;
    final key = '${tx['owner_id'] ?? ''}|${tx['type'] ?? ''}|$cents';
    buckets.putIfAbsent(key, () => <Map<String, dynamic>>[]).add(tx);
  }

  final groups = <List<Map<String, dynamic>>>[];
  for (final items in buckets.values) {
    final sorted = List<Map<String, dynamic>>.from(items)
      ..sort((a, b) {
        final ta = parseLedgerTimestamp(a['occurred_at'])!;
        final tb = parseLedgerTimestamp(b['occurred_at'])!;
        return ta.compareTo(tb);
      });
    var current = <Map<String, dynamic>>[sorted.first];
    for (var i = 1; i < sorted.length; i++) {
      final prev = parseLedgerTimestamp(sorted[i - 1]['occurred_at'])!;
      final cur = parseLedgerTimestamp(sorted[i]['occurred_at'])!;
      final gap = cur.difference(prev);
      if (gap.inMinutes.abs() <= 5) {
        current.add(sorted[i]);
      } else {
        if (current.length >= 2) groups.add(current);
        current = <Map<String, dynamic>>[sorted[i]];
      }
    }
    if (current.length >= 2) groups.add(current);
  }

  groups.sort((a, b) {
    final ta = parseLedgerTimestamp(a.first['occurred_at'])!;
    final tb = parseLedgerTimestamp(b.first['occurred_at'])!;
    return ta.compareTo(tb);
  });
  return groups;
}
