import 'package:shared_preferences/shared_preferences.dart';

/// F4「照上次买」快捷入口的本机非敏感偏好：用户主动收起/关闭后不再显示。
///
/// 只存一个布尔值，键按服务器+账号分区，不包含任何家庭/购物数据。
/// 与 `feature_view_prefs` 的 SharedPreferences 模式一致。
const String kPurchaseReuseEntryPrefsPrefix = 'purchase_reuse_entry_hidden_v1';

/// 分区键：[scopeId] 为空时不分账号（单机/未登录演示也仅存本机）。
String purchaseReuseEntryPrefsKey(String? scopeId) {
  final scope = (scopeId ?? '').trim();
  return scope.isEmpty
      ? kPurchaseReuseEntryPrefsPrefix
      : '$kPurchaseReuseEntryPrefsPrefix::$scope';
}

Future<bool> loadPurchaseReuseEntryHidden(String? scopeId) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(purchaseReuseEntryPrefsKey(scopeId)) ?? false;
  } catch (_) {
    return false;
  }
}

Future<void> savePurchaseReuseEntryHidden(String? scopeId, bool hidden) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final key = purchaseReuseEntryPrefsKey(scopeId);
    if (hidden) {
      await prefs.setBool(key, true);
    } else {
      await prefs.remove(key);
    }
  } catch (_) {
    // 偏好写入失败不影响购物功能。
  }
}
