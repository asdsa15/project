// v2.3 H2 / H4：「我的常用」可替换的 8 个常用工具，以及「固定到常用」。
//
// - 常用最多八项，保留旧版设置。
// - 用户固定或移除后，按保存的顺序优先展示；不足 8 项用默认项补齐。
// - 「说一句」偏好（voiceFirst）是已有的自定义配置，优先级最高：把问 AI 提到第一位
//   并显示为「说一句」。
// - 常用列表按账号归属隔离（已确认身份用 AccountScope.scopeKey，未确认时用本机
//   `local` 分区，首次配置账号后互不串用）。
// - 读出的 key 一律经功能登记 + 当前角色 + 厨房显隐重新校验，失效项不展示。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'feature_catalog.dart';
import 'feature_directory.dart';

const int kHomeFavoriteMax = 8;

/// 未确认身份时的本机分区（不算跨账号数据）。
const String kHomeFavoriteLocalScope = 'local';

/// 首页常用区默认项（顺序即展示顺序）。
const List<String> kHomeFavoriteDefaultKeys = <String>[
  'quick_expense',
  'quick_todo',
  'ask_ai',
  'family_chat',
  'music_library',
  'reader_library',
  'travel_map',
  'family_kitchen',
];

/// 可以被固定到「我的常用」的功能（都能从首页直接打开）。
const List<String> kHomeFavoriteSupportedKeys = <String>[
  'quick_expense',
  'quick_todo',
  'ask_ai',
  'family_chat',
  'music_library',
  'reader_library',
  'travel_map',
  'family_kitchen',
  'reconcile',
  'week_view',
  'trip_import',
  'work_reminders',
  'mistake_book',
  'course_materials',
  'homework_helper',
  'work_shift',
  'family_medication',
  'todo_goals',
  'trends_budget',
  'anniversary',
  'wish_package',
  'health_trends',
  'focus_timer',
  'image_extract',
  'price_tracker',
];

const String kHomeFavoritePrefsPrefix = 'home_favorite_tools_v1';

bool isSupportedHomeFavorite(String key) =>
    kHomeFavoriteSupportedKeys.contains(key);

/// 账号归属 id；未确认身份时归入本机 `local` 分区。
String homeFavoriteScopeId(String? featureScopeId) =>
    (featureScopeId == null || featureScopeId.trim().isEmpty)
        ? kHomeFavoriteLocalScope
        : featureScopeId.trim();

String homeFavoritePrefsKey(String scopeId) =>
    '$kHomeFavoritePrefsPrefix::$scopeId';

/// 该功能当前能否出现在常用区（登记、显隐、角色都校验）。
bool favoriteKeyAllowed(
  String key, {
  required String role,
  required bool kitchenEnabled,
}) {
  if (!isSupportedHomeFavorite(key)) return false;
  final item = FeatureCatalog.byKey(key);
  if (item == null) return false;
  if (!featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled)) {
    return false;
  }
  return item.appliesTo(role);
}

/// 解析要展示的常用项：voiceFirst 优先 → 已保存的自定义顺序（含用户主动移除后的
/// 结果，不再擅自补回）→ 从未自定义过（保存为空或全部失效）时使用默认项。
/// 最多 [max] 项。
List<String> resolveHomeFavorites(
  Iterable<String> saved, {
  required bool Function(String key) allowed,
  bool voiceFirst = false,
  int max = kHomeFavoriteMax,
}) {
  final out = <String>[];
  void add(String raw) {
    if (out.length >= max) return;
    final key = raw.trim();
    if (key.isEmpty || out.contains(key)) return;
    if (!isSupportedHomeFavorite(key)) return;
    if (!allowed(key)) return;
    out.add(key);
  }

  if (voiceFirst) add('ask_ai');
  final beforeSaved = out.length;
  for (final key in saved) {
    add(key);
  }
  // 保存里有当前仍可展示的自定义项时，尊重用户选择（含主动移除后的较短列表），
  // 不补回被移除的默认项；从未自定义或自定义全部失效时回到默认项。
  final hasCustom = out.length > beforeSaved;
  if (!hasCustom) {
    for (final key in kHomeFavoriteDefaultKeys) {
      add(key);
    }
  }
  return out;
}

/// 常用项展示名：voiceFirst 时问 AI 显示为「说一句」。
String homeFavoriteLabel(String key, {bool voiceFirst = false}) {
  if (key == 'ask_ai' && voiceFirst) return '说一句';
  return const {
        'week_view': '本周日程',
        'trip_import': '导入行程',
        'music_library': '音乐',
        'reader_library': '阅读',
        'family_kitchen': '厨房',
        'travel_map': '足迹',
        'wish_package': '快递',
      }[key] ??
      FeatureCatalog.byKey(key)?.label ??
      key;
}

Future<List<String>> loadHomeFavorites(String scopeId) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(homeFavoritePrefsKey(scopeId)) ??
        const <String>[];
  } catch (e) {
    debugPrint('读取 $kHomeFavoritePrefsPrefix 失败：$e');
    return const <String>[];
  }
}

Future<void> saveHomeFavorites(String scopeId, List<String> keys) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      homeFavoritePrefsKey(scopeId),
      keys.take(kHomeFavoriteMax).toList(growable: false),
    );
  } catch (e) {
    debugPrint('保存 $kHomeFavoritePrefsPrefix 失败：$e');
  }
}

/// 固定结果。
enum HomeFavoritePinResult {
  added,
  already,
  full,
  unsupported,
}

/// 固定到常用：已存在 → already；已满 8 项 → full；不支持 → unsupported。
Future<HomeFavoritePinResult> pinHomeFavorite(
  String scopeId,
  String featureKey, {
  required bool Function(String key) allowed,
  bool voiceFirst = false,
}) async {
  if (!isSupportedHomeFavorite(featureKey)) {
    return HomeFavoritePinResult.unsupported;
  }
  if (!allowed(featureKey)) return HomeFavoritePinResult.unsupported;
  final current = resolveHomeFavorites(
    await loadHomeFavorites(scopeId),
    allowed: allowed,
    voiceFirst: voiceFirst,
  );
  if (current.contains(featureKey)) return HomeFavoritePinResult.already;
  if (current.length >= kHomeFavoriteMax) return HomeFavoritePinResult.full;
  await saveHomeFavorites(scopeId, <String>[...current, featureKey]);
  return HomeFavoritePinResult.added;
}

/// 从常用区移除一项（至少保留现有其它项；全部移除后默认项会补回来）。
Future<List<String>> removeHomeFavorite(
  String scopeId,
  String featureKey, {
  required bool Function(String key) allowed,
  bool voiceFirst = false,
}) async {
  final current = resolveHomeFavorites(
    await loadHomeFavorites(scopeId),
    allowed: allowed,
    voiceFirst: voiceFirst,
  ).where((k) => k != featureKey).toList(growable: false);
  await saveHomeFavorites(scopeId, current);
  return current;
}
