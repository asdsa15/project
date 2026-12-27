// F3：首页「恢复默认」时清理的本机工具记忆范围。
//
// - 只列出当前已确认账号（featureScopeIdOf）在本机 SharedPreferences 中保存的
//   非敏感工具记忆；scope 为空时返回空列表，不读不写。
// - 不触碰业务记录、业务草稿、共享授权、旧版全局 key、其他账号或未登录 local 分区。
// - 首页布局本身存于 AppState.memberSettings['home_json']（本机 + 账号同步），
//   由 HomePreferencesPage 的草稿重置与保存流程负责，不在本文件直接清除。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'feature_usage_scope.dart';
import 'feature_view_prefs.dart';
import 'home_favorite_tools.dart';
import 'list_filter_prefs.dart';

/// 当前已确认账号可被「恢复默认」清理的本机工具记忆 key。
/// [scopeId] 为空或空白时返回空列表。
List<String> scopedToolMemoryPrefsKeys(String? scopeId) {
  final scope = scopeId?.trim() ?? '';
  if (scope.isEmpty) return const <String>[];
  final recent = featureRecentPrefsKey(scope);
  final usage = featureUsagePrefsKey(scope);
  final directory = featureDirectoryPrefsKey(scope);
  final filter = listFilterPrefsKey(scope, listId: kShoppingListId);
  return <String>[
    ?recent,
    ?usage,
    ?directory,
    homeFavoritePrefsKey(scope),
    ?filter,
  ];
}

/// 清除当前已确认账号的本机工具记忆；[scopeId] 为空时不访问存储。
/// 返回实际移除的 key 数；单个 key 失败记录日志并继续，不影响其他项。
Future<int> clearScopedToolMemoryPrefs(String? scopeId) async {
  final keys = scopedToolMemoryPrefsKeys(scopeId);
  if (keys.isEmpty) return 0;
  var removed = 0;
  try {
    final prefs = await SharedPreferences.getInstance();
    for (final key in keys) {
      try {
        if (await prefs.remove(key)) removed++;
      } catch (e) {
        debugPrint('清除本机工具记忆 $key 失败：$e');
      }
    }
  } catch (e) {
    debugPrint('清除本机工具记忆失败：$e');
  }
  return removed;
}
