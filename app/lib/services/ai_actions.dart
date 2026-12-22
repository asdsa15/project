/// §10.3.5 复合任务纯逻辑：提案去重、分组标识与批次结果解析。
library;

import 'dart:convert';

dynamic _deepSort(dynamic v) {
  if (v is Map) {
    final keys = v.keys.map((e) => e.toString()).toList()..sort();
    final out = <String, dynamic>{};
    for (final k in keys) {
      out[k] = _deepSort(v[k] ?? v[k.toString()]);
    }
    return out;
  }
  if (v is List) return v.map(_deepSort).toList();
  return {'v': v};
}

/// 规范化单条提案 action 的去重签名：剔除回执字段，按键排序后序列化。
String aiActionSignature(Map<String, dynamic> action) {
  final copy = <String, dynamic>{};
  action.forEach((k, v) {
    if (const ['proposal_id', 'status', 'result_id', '_failed'].contains(k)) return;
    if (v == null) return;
    if (v is String && v.trim().isEmpty) return;
    copy[k] = v;
  });
  try {
    final sorted = _deepSort(copy);
    return jsonEncode(sorted['v'] ?? sorted);
  } catch (_) {
    return copy.toString();
  }
}

/// 从 action 或消息中读取服务端可能返回的复合任务分组 id（缺失返回 null）。
String? aiProposalGroupId(Map<String, dynamic>? action, Map<String, dynamic>? message) {
  for (final source in <Map<String, dynamic>?>[action, message]) {
    if (source == null) continue;
    for (final key in const [
      'group_id',
      'action_group_id',
      'batch_group',
      'group',
      'batch_id',
    ]) {
      final v = source[key];
      if (v != null && v.toString().trim().isNotEmpty) return v.toString().trim();
    }
  }
  return null;
}

/// 对提案列表按 [actionOf] 取 action 去重，保留首次出现顺序。
/// 已处理/已提交的提案优先保留（避免把有回执的条目丢掉）。
List<T> aiDedupeProposals<T>(
  List<T> items, {
  required Map<String, dynamic> Function(T item) actionOf,
  required bool Function(T item) handledOf,
  required String Function(T item) keyOf,
}) {
  final firstHandled = <String, int>{};
  final firstAny = <String, int>{};
  for (var i = 0; i < items.length; i++) {
    final sig = aiActionSignature(actionOf(items[i]));
    firstAny.putIfAbsent(sig, () => i);
    if (handledOf(items[i])) firstHandled.putIfAbsent(sig, () => i);
  }
  final keep = <int>{};
  for (var i = 0; i < items.length; i++) {
    final sig = aiActionSignature(actionOf(items[i]));
    final chosen = firstHandled[sig] ?? firstAny[sig];
    if (chosen == i) keep.add(i);
  }
  final out = <T>[];
  for (var i = 0; i < items.length; i++) {
    if (keep.contains(i)) out.add(items[i]);
  }
  return out;
}

/// 解析批次提交结果：返回按条目 index 归一化的结果映射。
Map<int, Map<String, dynamic>> aiParseBatchResults(dynamic rawResults) {
  final out = <int, Map<String, dynamic>>{};
  if (rawResults is! List) return out;
  var fallbackIdx = 0;
  for (final r in rawResults) {
    if (r is! Map) continue;
    final m = r.map((k, v) => MapEntry(k.toString(), v));
    final idx = m['index'] is num
        ? (m['index'] as num).toInt()
        : int.tryParse((m['index'] ?? '').toString()) ?? fallbackIdx;
    out[idx] = m;
    fallbackIdx++;
  }
  return out;
}

/// 批次失败条目下标（按结果 index 升序）。
List<int> aiBatchFailedIndexes(Map<int, Map<String, dynamic>> results) {
  final out = <int>[];
  results.forEach((idx, r) {
    if (r['ok'] != true) out.add(idx);
  });
  out.sort();
  return out;
}
