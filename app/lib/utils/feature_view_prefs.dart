// 首页「全部功能」目录的查看偏好（「显示全部」与「说明 / 网格」布局）按已确认账号
// 隔离，仅保存在本机 SharedPreferences，不上传服务端。
//
// 与 feature_usage_scope.dart 沿用同一归属规则：scopeId 必须来自
// `featureScopeIdOf(AppState)`（服务器入口 + 服务端实例 + 当前确认成员）。
// - 只读写 `feature_directory_prefs_v1::<scope>` 形式的新 key；无归属的旧全局 key 不读。
// - scope 为空 / 空白时直接返回默认值，不触碰 SharedPreferences（不读也不写）。
// - 读取失败、缺字段或数据损坏时回退默认 false / false，不把异常带给目录面板。
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 目录查看偏好的存储 key 前缀；完整 key 为
/// `feature_directory_prefs_v1::<scopeId>`。
const String kFeatureDirectoryPrefsPrefix = 'feature_directory_prefs_v1';

/// 「全部功能」目录的两项查看偏好，默认值均为 false。
@immutable
class FeatureViewPrefs {
  const FeatureViewPrefs({this.showAll = false, this.details = false});

  /// 「显示全部」：是否同时列出其他角色的入口。
  final bool showAll;

  /// 「说明」：true 为逐项说明列表，false 为图标网格。
  final bool details;

  static const FeatureViewPrefs defaults = FeatureViewPrefs();

  FeatureViewPrefs copyWith({bool? showAll, bool? details}) => FeatureViewPrefs(
    showAll: showAll ?? this.showAll,
    details: details ?? this.details,
  );

  @override
  bool operator ==(Object other) =>
      other is FeatureViewPrefs &&
      other.showAll == showAll &&
      other.details == details;

  @override
  int get hashCode => Object.hash(showAll, details);

  @override
  String toString() => 'FeatureViewPrefs(showAll: $showAll, details: $details)';
}

/// 带归属前缀的存储 key；[scopeId] 为空或空白时返回 null（调用方不得读写）。
String? featureDirectoryPrefsKey(String? scopeId) {
  final scope = scopeId?.trim() ?? '';
  if (scope.isEmpty) return null;
  return '$kFeatureDirectoryPrefsPrefix::$scope';
}

/// 读取某账号的目录查看偏好。
///
/// [scopeId] 为空时不读取任何 key，直接返回默认值 false / false；没有记录、数据
/// 损坏或缺字段时同样回退默认值。
Future<FeatureViewPrefs> loadFeatureViewPrefs(String? scopeId) async {
  final key = featureDirectoryPrefsKey(scopeId);
  if (key == null) return FeatureViewPrefs.defaults;
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(key);
    if (raw == null || raw.trim().isEmpty) return FeatureViewPrefs.defaults;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return FeatureViewPrefs.defaults;
    return FeatureViewPrefs(
      showAll: decoded['show_all'] == true,
      details: decoded['details'] == true,
    );
  } catch (e) {
    debugPrint('读取 $key 失败：$e');
    return FeatureViewPrefs.defaults;
  }
}

/// 保存某账号的目录查看偏好到本机。
///
/// [scopeId] 为空时不写入任何 key；写入失败只记录日志，不影响目录使用。
Future<void> saveFeatureViewPrefs(
  String? scopeId,
  FeatureViewPrefs prefs,
) async {
  final key = featureDirectoryPrefsKey(scopeId);
  if (key == null) return;
  try {
    final store = await SharedPreferences.getInstance();
    await store.setString(
      key,
      jsonEncode(<String, bool>{
        'show_all': prefs.showAll,
        'details': prefs.details,
      }),
    );
  } catch (e) {
    debugPrint('保存 $key 失败：$e');
  }
}
