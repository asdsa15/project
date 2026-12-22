// LifeOS v2.4 首页模板偏好（按成员隔离 + 预览不落盘 + 一键回退快照）。
//
// 三套模板共用同一套功能、数据与权限，仅改变视觉重心与页头表现：
//  - `mountains`：山水日常（默认，薄雾山景页头）
//  - `timeline`：纸页时光（大日期 + 纸色细线时间感）
//  - `leisure`：随听随读（居中继续听读位，无数据时引导导入或切回）
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum HomeTemplate {
  mountains('mountains', '山水日常', '风景页头，一眼看天气、日程与近况'),
  timeline('timeline', '纸页时光', '大日期与时间线，少装饰快扫今日'),
  leisure('leisure', '随听随读', '居中继续听读，无进度时提供导入入口');

  const HomeTemplate(this.key, this.label, this.description);

  final String key;
  final String label;
  final String description;

  static HomeTemplate fromKey(String? raw) {
    final k = (raw ?? '').trim().toLowerCase();
    for (final t in HomeTemplate.values) {
      if (t.key == k) return t;
    }
    return HomeTemplate.mountains;
  }
}

/// 按成员保存首页模板与上一份模板快照（支持预览与撤销恢复）。
class HomeTemplateStore extends ChangeNotifier {
  HomeTemplateStore._();

  static final HomeTemplateStore instance = HomeTemplateStore._();

  static const String _kCurrentPrefix = 'home_template_v24_';
  static const String _kSnapshotPrefix = 'home_template_prev_v24_';

  final Map<String, HomeTemplate> _currentByMember = <String, HomeTemplate>{};
  final Map<String, HomeTemplate?> _snapshotByMember =
      <String, HomeTemplate?>{};
  HomeTemplate? _preview;

  String _scopeKey(String? memberId) {
    final id = (memberId ?? '').trim();
    return id.isEmpty ? '_default' : id;
  }

  /// 当前正在预览的模板（null 表示非预览态）。
  HomeTemplate? get previewTemplate => _preview;

  /// 当前实际生效的模板（预览优先，不修改持久配置）。
  HomeTemplate effectiveFor(String? memberId) =>
      _preview ?? (_currentByMember[_scopeKey(memberId)] ?? HomeTemplate.mountains);

  /// 已持久化的模板。
  HomeTemplate savedFor(String? memberId) =>
      _currentByMember[_scopeKey(memberId)] ?? HomeTemplate.mountains;

  /// 是否存在可恢复的旧模板快照。
  bool hasSnapshotFor(String? memberId) =>
      _snapshotByMember[_scopeKey(memberId)] != null;

  /// 旧模板快照。
  HomeTemplate? snapshotFor(String? memberId) =>
      _snapshotByMember[_scopeKey(memberId)];

  Future<void> load(String? memberId) async {
    final scope = _scopeKey(memberId);
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_kCurrentPrefix$scope');
      final prevRaw = prefs.getString('$_kSnapshotPrefix$scope');
      _currentByMember[scope] = HomeTemplate.fromKey(raw);
      _snapshotByMember[scope] =
          prevRaw == null || prevRaw.isEmpty ? null : HomeTemplate.fromKey(prevRaw);
      notifyListeners();
    } catch (_) {
      // 无 prefs 环境下保持默认山水日常。
    }
  }

  /// 进入或切换预览态（不写 SharedPreferences）。
  void setPreview(HomeTemplate? template) {
    if (_preview == template) return;
    _preview = template;
    notifyListeners();
  }

  /// 退出预览态，回到当前成员已保存的模板。
  void clearPreview() => setPreview(null);

  /// 正式应用新模板：先记录旧模板快照，再持久化并清除预览。
  Future<void> apply(String? memberId, HomeTemplate next) async {
    final scope = _scopeKey(memberId);
    final prev = savedFor(memberId);
    _preview = null;
    if (prev != next) {
      _snapshotByMember[scope] = prev;
    }
    _currentByMember[scope] = next;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_kCurrentPrefix$scope', next.key);
      if (_snapshotByMember[scope] != null) {
        await prefs.setString(
          '$_kSnapshotPrefix$scope',
          _snapshotByMember[scope]!.key,
        );
      }
    } catch (_) {
      // 持久化失败仍保留内存状态，下次重试。
    }
  }

  /// 恢复到应用前的旧模板快照。
  Future<bool> restoreSnapshot(String? memberId) async {
    final scope = _scopeKey(memberId);
    final prev = _snapshotByMember[scope];
    if (prev == null) return false;
    _preview = null;
    _currentByMember[scope] = prev;
    _snapshotByMember[scope] = null;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_kCurrentPrefix$scope', prev.key);
      await prefs.remove('$_kSnapshotPrefix$scope');
    } catch (_) {
      // 忽略落盘异常。
    }
    return true;
  }

  @visibleForTesting
  void resetForTest() {
    _currentByMember.clear();
    _snapshotByMember.clear();
    _preview = null;
  }
}
