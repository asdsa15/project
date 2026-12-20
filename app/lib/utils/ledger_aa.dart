import 'dart:convert';

import 'period.dart';

/// 计算「本月 AA 结算」：别人应付我多少钱。
///
/// 只统计：
/// - 我本人记的（`owner_id == myId`）、未删除的支出（`type == 'expense'`）；
/// - `occurred_at` 的本地年月等于 [month]（`YYYY-MM`）；
/// - `split_json` 可以解析成 `[{name, amount}]` 的账单。
///
/// 分摊行里名字为「我」或本人姓名的行是「我自己的那份」，不计入应收；
/// 其他成员按姓名累加，返回金额降序的 Map，只包含金额大于 0 的人。
/// 纯函数，不修改入参。
Map<String, double> aaSettlement({
  required List<Map<String, dynamic>> transactions,
  required String myId,
  required String myName,
  required String month,
}) {
  final targetMonth = normalizeMonthKey(month);
  if (myId.isEmpty || targetMonth == null) return <String, double>{};
  final myNameTrimmed = myName.trim();
  final totalsCents = <String, int>{};

  for (final tx in transactions) {
    if (tx['deleted_at'] != null) continue;
    if ((tx['owner_id'] ?? '').toString() != myId) continue;
    if (tx['type'] != 'expense') continue;
    final at = parseLedgerTimestamp(tx['occurred_at']);
    if (at == null || monthKeyLocal(at) != targetMonth) continue;
    final raw = tx['split_json'];
    if (raw == null) continue;

    Object? decoded;
    try {
      decoded = raw is String ? jsonDecode(raw) : raw;
    } catch (_) {
      continue;
    }
    if (decoded is! List) continue;

    for (final entry in decoded) {
      if (entry is! Map) continue;
      final name = (entry['name'] ?? '').toString().trim();
      if (name.isEmpty || name == '我' || name == myNameTrimmed) continue;
      final amount = entry['amount'];
      if (amount is! num || !amount.isFinite || amount <= 0) continue;
      totalsCents[name] = (totalsCents[name] ?? 0) + toCents(amount);
    }
  }

  final entries = totalsCents.entries.where((e) => e.value > 0).toList()
    ..sort((a, b) {
      final byAmount = b.value.compareTo(a.value);
      return byAmount != 0 ? byAmount : a.key.compareTo(b.key);
    });
  return <String, double>{
    for (final e in entries) e.key: fromCents(e.value),
  };
}

/// 解析 `split_json`（JSON 字符串或已解码的 List）为 `[{name, amount}]`，供编辑回填与展示。
///
/// 丢弃结构不合法的项（name 为空、amount 非有限数字或为负）；整体不可解析或没有任何有效项时返回 null。
List<Map<String, dynamic>>? decodeAaSplit(Object? raw) {
  Object? decoded;
  if (raw is String) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return null;
    }
  } else if (raw is List) {
    decoded = raw;
  } else {
    return null;
  }
  if (decoded is! List) return null;
  final entries = <Map<String, dynamic>>[];
  for (final entry in decoded) {
    if (entry is! Map) continue;
    final name = (entry['name'] ?? '').toString().trim();
    final amount = entry['amount'];
    final value = amount is num ? amount.toDouble() : double.tryParse(amount?.toString() ?? '');
    if (name.isEmpty || value == null || !value.isFinite || value < 0) continue;
    entries.add(<String, dynamic>{'name': name, 'amount': value});
  }
  return entries.isEmpty ? null : entries;
}
