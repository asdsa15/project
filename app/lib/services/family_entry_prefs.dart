// v2.3 家庭入口本机偏好：按成员（currentMember.id）分别保存入口排序、显隐与恢复默认。
//
// - 仅保存在本机 SharedPreferences（key 前缀 `family_entries_v1_<memberId>`），不写服务器；
// - 隐藏入口只影响本机显示，不撤销任何权限或数据访问（权限仍由共享与角色规则决定）；
// - 兼容 v2.2 的 `family_hub_order_v1`：无分人配置时作为家庭协作中心入口顺序的初始值，
//   保存协作中心顺序时同步镜像写入旧 key，旧版本/旧测试仍可读取。
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 家庭入口作用域：家庭页入口（家庭共享空间）与家庭协作中心入口。
enum FamilyEntryScope { familyPage, hub }

/// 家庭入口目录：稳定 id、中文名与默认顺序。
abstract final class FamilyEntryCatalog {
  // ---- 家庭页入口（聊天固定首位，不参与排序/显隐） ----
  static const String chat = 'chat';
  static const String hub = 'hub';
  static const String trips = 'trips';
  static const String certs = 'certs';
  static const String subs = 'subs';
  static const String assets = 'assets';

  /// 家庭页主入口默认顺序（聊天固定首位，不在此列表）。
  static const List<String> familyPagePrimary = <String>[hub, trips, certs];

  /// 家庭页「更多」分区默认顺序（订阅与其他模块进更多）。
  static const List<String> familyPageMore = <String>[subs, assets];

  /// 家庭页可编辑入口全量默认顺序。
  static const List<String> familyPageOrder = <String>[hub, trips, certs, subs, assets];

  static const Map<String, String> familyPageLabels = <String, String>{
    hub: '家庭协作',
    trips: '足迹',
    certs: '证件保单',
    subs: '家庭周期订阅',
    assets: '大件资产折旧',
  };

  // ---- 家庭协作中心入口 ----
  static const List<String> hubOrder = <String>['album', 'chat', 'memories', 'weekly'];
  static const Map<String, String> hubLabels = <String, String>{
    'album': '家庭相册',
    'chat': '家人聊天',
    'memories': '共同回忆',
    'weekly': '家庭周报',
  };

  static List<String> defaultsFor(FamilyEntryScope scope) =>
      scope == FamilyEntryScope.hub ? hubOrder : familyPageOrder;

  static List<String> idsFor(FamilyEntryScope scope) =>
      scope == FamilyEntryScope.hub ? hubOrder : familyPageOrder;

  static Map<String, String> labelsFor(FamilyEntryScope scope) =>
      scope == FamilyEntryScope.hub ? hubLabels : familyPageLabels;

  /// 规范化已保存顺序：丢弃未知/重复项，补齐缺失项（保持默认顺序稳定）。
  static List<String> normalizeOrder(FamilyEntryScope scope, List<String>? saved) {
    final known = idsFor(scope);
    final out = <String>[];
    for (final id in saved ?? const <String>[]) {
      if (known.contains(id) && !out.contains(id)) out.add(id);
    }
    for (final id in known) {
      if (!out.contains(id)) out.add(id);
    }
    return out;
  }

  static Set<String> parseHidden(FamilyEntryScope scope, Object? raw) {
    final known = idsFor(scope);
    final out = <String>{};
    void add(Object? v) {
      final s = (v ?? '').toString().trim();
      if (known.contains(s)) out.add(s);
    }

    if (raw is List) {
      for (final v in raw) {
        add(v);
      }
    } else if (raw is String) {
      for (final part in raw.split(RegExp(r'[,，\s]+'))) {
        add(part);
      }
    }
    // 聊天固定首位/主入口都不可隐藏（只影响本机显示；聊天始终可达）。
    if (scope == FamilyEntryScope.hub) out.remove(chat);
    return out;
  }
}

/// 某成员的家庭入口排序 / 显隐配置（纯数据 + 容错解析）。
class FamilyEntryPrefs {
  FamilyEntryPrefs({
    List<String>? familyOrder,
    Set<String>? familyHidden,
    List<String>? hubOrder,
    Set<String>? hubHidden,
    List<String>? legacyHubOrder,
  })  : familyOrder = FamilyEntryCatalog.normalizeOrder(
          FamilyEntryScope.familyPage,
          familyOrder,
        ),
        familyHidden = Set<String>.of(familyHidden ?? const <String>{})
          ..removeWhere((id) => !FamilyEntryCatalog.familyPageOrder.contains(id)),
        hubOrder = FamilyEntryCatalog.normalizeOrder(
          FamilyEntryScope.hub,
          hubOrder ?? legacyHubOrder,
        ),
        hubHidden = Set<String>.of(hubHidden ?? const <String>{})
          ..removeWhere((id) => !FamilyEntryCatalog.hubOrder.contains(id))
          ..remove(FamilyEntryCatalog.chat);

  /// 测试与旧版 key 兼容：v2.2 已存在的家庭协作中心顺序 key。
  static const String legacyHubOrderKey = 'family_hub_order_v1';

  /// 分人存储 key 前缀：`family_entries_v1_<memberId>`。
  static const String keyPrefix = 'family_entries_v1_';

  static String keyFor(String memberId) {
    final id = memberId.trim();
    return '$keyPrefix${id.isEmpty ? 'local' : id}';
  }

  factory FamilyEntryPrefs.defaults() => FamilyEntryPrefs();

  List<String> familyOrder;
  Set<String> familyHidden;
  List<String> hubOrder;
  Set<String> hubHidden;

  List<String> orderFor(FamilyEntryScope scope) =>
      scope == FamilyEntryScope.hub ? hubOrder : familyOrder;

  Set<String> hiddenFor(FamilyEntryScope scope) =>
      scope == FamilyEntryScope.hub ? hubHidden : familyHidden;

  bool isHidden(FamilyEntryScope scope, String id) => hiddenFor(scope).contains(id);

  /// 可见顺序（保持用户排序；隐藏项不展示）。
  List<String> visibleFor(FamilyEntryScope scope) {
    final hidden = hiddenFor(scope);
    return orderFor(scope).where((id) => !hidden.contains(id)).toList(growable: false);
  }

  /// 上移/下移一个入口（delta = -1 / +1）；越界忽略。
  void move(FamilyEntryScope scope, String id, int delta) {
    final list = scope == FamilyEntryScope.hub ? hubOrder : familyOrder;
    final index = list.indexOf(id);
    if (index < 0) return;
    final target = index + delta;
    if (target < 0 || target >= list.length) return;
    final item = list.removeAt(index);
    list.insert(target, item);
  }

  /// 显示/隐藏入口；家庭页的聊天固定首位不可隐藏（协作/主入口列表；聊天不在可编辑集合内）。
  void setHidden(FamilyEntryScope scope, String id, bool hidden) {
    if (scope == FamilyEntryScope.hub && id == FamilyEntryCatalog.chat) return;
    if (!FamilyEntryCatalog.idsFor(scope).contains(id)) return;
    final set = scope == FamilyEntryScope.hub ? hubHidden : familyHidden;
    if (hidden) {
      set.add(id);
    } else {
      set.remove(id);
    }
  }

  /// 恢复默认（仅指定作用域；不传则两个作用域都恢复）。
  void reset([FamilyEntryScope? scope]) {
    if (scope == null || scope == FamilyEntryScope.familyPage) {
      familyOrder = FamilyEntryCatalog.normalizeOrder(FamilyEntryScope.familyPage, null);
      familyHidden = <String>{};
    }
    if (scope == null || scope == FamilyEntryScope.hub) {
      hubOrder = FamilyEntryCatalog.normalizeOrder(FamilyEntryScope.hub, null);
      hubHidden = <String>{};
    }
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'family': <String, dynamic>{
          'order': List<String>.of(familyOrder),
          'hidden': familyHidden.toList()..sort(),
        },
        'hub': <String, dynamic>{
          'order': List<String>.of(hubOrder),
          'hidden': hubHidden.toList()..sort(),
        },
      };

  static List<String> _parseOrderList(Object? raw) {
    if (raw is List) {
      return raw.map((e) => e.toString()).toList(growable: false);
    }
    if (raw is String) {
      return raw
          .split(RegExp(r'[,，\s]+'))
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
    }
    return const <String>[];
  }

  /// 容错解析：坏字段回退默认；未知 id 丢弃；缺失项按默认顺序补齐。
  factory FamilyEntryPrefs.fromJson(
    Map<String, dynamic> json, {
    List<String>? legacyHubOrder,
  }) {
    final fam = json['family'];
    final hub = json['hub'];
    final famMap = fam is Map ? Map<String, dynamic>.from(fam) : const <String, dynamic>{};
    final hubMap = hub is Map ? Map<String, dynamic>.from(hub) : const <String, dynamic>{};
    final rawHubOrder = _parseOrderList(hubMap['order']);
    return FamilyEntryPrefs(
      familyOrder: _parseOrderList(famMap['order']),
      familyHidden: FamilyEntryCatalog.parseHidden(FamilyEntryScope.familyPage, famMap['hidden']),
      hubOrder: rawHubOrder.isEmpty ? legacyHubOrder : rawHubOrder,
      hubHidden: FamilyEntryCatalog.parseHidden(FamilyEntryScope.hub, hubMap['hidden']),
    );
  }

  /// 读取某成员的本机配置；无记录时回退默认 + 兼容旧 `family_hub_order_v1`。
  static Future<FamilyEntryPrefs> load(String memberId, {SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final raw = p.getString(keyFor(memberId));
      final legacy = p.getStringList(legacyHubOrderKey);
      if (raw == null || raw.trim().isEmpty) {
        return FamilyEntryPrefs(legacyHubOrder: legacy);
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return FamilyEntryPrefs(legacyHubOrder: legacy);
      }
      return FamilyEntryPrefs.fromJson(
        Map<String, dynamic>.from(decoded),
        legacyHubOrder: legacy,
      );
    } catch (_) {
      return FamilyEntryPrefs.defaults();
    }
  }

  /// 保存到本机（分人 key）；同时镜像写入旧 `family_hub_order_v1` 供旧版本读取。
  Future<void> save(String memberId, {SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      await p.setString(keyFor(memberId), jsonEncode(toJson()));
      await p.setStringList(legacyHubOrderKey, List<String>.of(hubOrder));
    } catch (_) {}
  }
}
