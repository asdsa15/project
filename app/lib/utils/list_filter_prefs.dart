// 业务清单筛选的「记住筛选」偏好：默认关闭，仅显式开启后按已确认账号保存在
// 本机 SharedPreferences，不上传服务端。
//
// - scopeId 必须来自 `featureScopeIdOf(AppState)`；为空时不读也不写。
// - 只存白名单筛选 key，不保存搜索词、金额等原始条件。
// - key 含清单入口名（如 shopping），不同清单互不影响。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 清单筛选偏好的存储 key 前缀；完整 key 为
/// `list_filter_prefs_v1::<listId>::<scopeId>`。
const String kListFilterPrefsPrefix = 'list_filter_prefs_v1';

const String kShoppingListId = 'shopping';
const String kShoppingFilterAll = 'all';
const String kShoppingFilterPending = 'pending';
const String kShoppingFilterDone = 'done';

/// 允许被记住的清单与筛选值白名单。
const Map<String, Set<String>> kListFilterWhitelist = <String, Set<String>>{
  kShoppingListId: <String>{
    kShoppingFilterAll,
    kShoppingFilterPending,
    kShoppingFilterDone,
  },
};

/// 某清单可被记住的筛选值；未知清单返回空集。
Set<String> allowedListFilters(String listId) =>
    kListFilterWhitelist[listId] ?? const <String>{};

/// 某个清单筛选的「记住」偏好。默认关闭、显示全部。
@immutable
class ListFilterPrefs {
  const ListFilterPrefs({
    this.remember = false,
    this.filter = kShoppingFilterAll,
  });

  final bool remember;
  final String filter;

  static const ListFilterPrefs defaults = ListFilterPrefs();

  @override
  bool operator ==(Object other) =>
      other is ListFilterPrefs &&
      other.remember == remember &&
      other.filter == filter;

  @override
  int get hashCode => Object.hash(remember, filter);

  @override
  String toString() => 'ListFilterPrefs(remember: $remember, filter: $filter)';
}

/// 带账号与清单入口前缀的存储 key。
///
/// scopeId 为空/空白，或清单不在白名单内时返回 null（调用方不得读写）。
String? listFilterPrefsKey(String? scopeId, {String listId = kShoppingListId}) {
  final allowed = kListFilterWhitelist[listId];
  if (allowed == null || allowed.isEmpty) return null;
  final scope = scopeId?.trim() ?? '';
  if (scope.isEmpty) return null;
  return '$kListFilterPrefsPrefix::$listId::$scope';
}

/// 读取某账号某清单的筛选记忆。
///
/// scopeId 为空时不访问 SharedPreferences；无记录、值不在白名单或读取失败时
/// 回退默认（未记住、显示全部）。
Future<ListFilterPrefs> loadListFilterPrefs(
  String? scopeId, {
  String listId = kShoppingListId,
}) async {
  final key = listFilterPrefsKey(scopeId, listId: listId);
  if (key == null) return ListFilterPrefs.defaults;
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(key);
    if (raw == null || !allowedListFilters(listId).contains(raw)) {
      return ListFilterPrefs.defaults;
    }
    return ListFilterPrefs(remember: true, filter: raw);
  } catch (e) {
    debugPrint('读取 $key 失败：$e');
    return ListFilterPrefs.defaults;
  }
}

/// 保存某账号某清单的筛选记忆。
///
/// - scopeId 为空、清单未知、开启记住但 filter 不在白名单：不写，返回 false。
/// - remember=false：立即清除该账号该清单已记住的筛选，返回清除结果。
Future<bool> saveListFilterPrefs(
  String? scopeId, {
  String listId = kShoppingListId,
  required ListFilterPrefs prefs,
}) async {
  final key = listFilterPrefsKey(scopeId, listId: listId);
  if (key == null) return false;
  try {
    final store = await SharedPreferences.getInstance();
    if (!prefs.remember) return await store.remove(key);
    if (!allowedListFilters(listId).contains(prefs.filter)) return false;
    return await store.setString(key, prefs.filter);
  } catch (e) {
    debugPrint('保存 $key 失败：$e');
    return false;
  }
}
