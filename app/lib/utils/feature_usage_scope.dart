// v2.3 H5：「最近使用 / 功能使用次数」按账号隔离，避免同一台设备切换账号 / 成员后
// 把上一个人的使用习惯带出来。
//
// 归属三元组 = 服务器入口 + 服务端实例 + 成员 id（直接用 AccountScope 的 scopeKey）。
// - 只读写带 scope 前缀的新 key；旧的全局 `recent_tools_v1` / `feature_usage_counts_v1`
//   无法确定归属，一律不展示、也不迁移，仅原文保留在本地，不影响任何业务数据。
// - 身份未确认（confirmedIdentity 为空，或与当前成员不一致）时不读也不写：宁可没有
//   最近使用，也不把 A 的记录显示给 B。
// - 读出后再按当前角色 / 厨房显示开关 / 功能登记重新校验，已隐藏或不适用的入口剔除。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_state.dart';
import 'feature_catalog.dart';
import 'feature_directory.dart';

/// 旧版全局 key（仅用于说明与测试断言：新代码绝不读取）。
const String kLegacyRecentToolsPrefsKey = 'recent_tools_v1';
const String kLegacyUsageCountsPrefsKey = 'feature_usage_counts_v1';

const String kFeatureRecentPrefsPrefix = 'feature_recent_tools_v2';
const String kFeatureUsagePrefsPrefix = 'feature_usage_counts_v2';

/// 最近使用最多保留条数。
const int kFeatureRecentMax = 6;

/// 当前登录身份对应的归属 id；无法确定归属时返回 null。
String? featureScopeIdOf(AppState state) {
  final identity = state.confirmedIdentity;
  if (identity == null) return null;
  final memberId = identity.memberId.trim();
  if (memberId.isEmpty) return null;
  if (identity.baseUrl.trim().isEmpty) return null;
  final currentId = (state.currentMember?['id'] ?? '').toString().trim();
  if (currentId.isEmpty || currentId != memberId) return null;
  return identity.scopeKey;
}

/// 带归属前缀的存储 key；[scopeId] 为空时返回 null（不读不写）。
String? featureRecentPrefsKey(String? scopeId) =>
    (scopeId == null || scopeId.trim().isEmpty)
        ? null
        : '$kFeatureRecentPrefsPrefix::${scopeId.trim()}';

String? featureUsagePrefsKey(String? scopeId) =>
    (scopeId == null || scopeId.trim().isEmpty)
        ? null
        : '$kFeatureUsagePrefsPrefix::${scopeId.trim()}';

/// 校验并清洗「最近使用」：合法 key、当前仍显示、当前角色适用、去重、截断。
List<String> validRecentFeatureKeys(
  Iterable<String> saved, {
  required String role,
  required bool kitchenEnabled,
  int limit = kFeatureRecentMax,
}) {
  final out = <String>[];
  for (final raw in saved) {
    final key = raw.trim();
    if (key.isEmpty || out.contains(key)) continue;
    final item = FeatureCatalog.byKey(key);
    if (item == null) continue;
    if (!featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled)) {
      continue;
    }
    if (!item.appliesTo(role)) continue;
    out.add(key);
    if (out.length >= limit) break;
  }
  return out;
}

/// 校验并清洗「使用次数」：只保留当前可见且适用的稳定 key。
Map<String, int> validFeatureUsageCounts(
  Map<String, int> raw, {
  required String role,
  required bool kitchenEnabled,
}) {
  final out = <String, int>{};
  raw.forEach((key, count) {
    if (count <= 0) return;
    final item = FeatureCatalog.byKey(key);
    if (item == null) return;
    if (!featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled)) {
      return;
    }
    if (!item.appliesTo(role)) return;
    out[key] = count;
  });
  return out;
}

Future<List<String>> loadScopedRecentFeatureKeys(String? scopeId) async {
  final key = featureRecentPrefsKey(scopeId);
  if (key == null) return const <String>[];
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(key) ?? const <String>[];
  } catch (e) {
    debugPrint('读取 $key 失败：$e');
    return const <String>[];
  }
}

Future<void> saveScopedRecentFeatureKeys(
  String? scopeId,
  List<String> keys,
) async {
  final key = featureRecentPrefsKey(scopeId);
  if (key == null) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      key,
      keys.take(kFeatureRecentMax).toList(growable: false),
    );
  } catch (e) {
    // 最近使用只是快捷方式，存储失败不影响入口本身。
    debugPrint('保存 $key 失败：$e');
  }
}

Future<Map<String, int>> loadScopedFeatureUsageCounts(String? scopeId) async {
  final key = featureUsagePrefsKey(scopeId);
  if (key == null) return const <String, int>{};
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(key) ?? const <String>[];
    final out = <String, int>{};
    for (final entry in raw) {
      final sep = entry.lastIndexOf('=');
      if (sep <= 0) continue;
      final k = entry.substring(0, sep);
      final v = int.tryParse(entry.substring(sep + 1));
      if (v != null && v > 0) out[k] = v;
    }
    return out;
  } catch (e) {
    debugPrint('读取 $key 失败：$e');
    return const <String, int>{};
  }
}

Future<void> saveScopedFeatureUsageCounts(
  String? scopeId,
  Map<String, int> counts,
) async {
  final key = featureUsagePrefsKey(scopeId);
  if (key == null) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      key,
      <String>[
        for (final e in counts.entries)
          if (e.value > 0) '${e.key}=${e.value}',
      ],
    );
  } catch (e) {
    debugPrint('保存 $key 失败：$e');
  }
}
