// v2.3 H4：首次使用的「看看个人工具」轻提示。
//
// - 每次只推荐一项，写清用途与下一步动作（如「给信用卡设还款提醒」）。
// - 点开直达对应功能 / 配置；可固定到「我的常用」；关闭后不再自动出现，
//   但可从「我的 → 个人工具」重新查看（重新查看不重置关闭标记，不会让首页再次弹出）。
// - 只推荐已登记、当前角色适用、且没有因显隐被隐藏的功能；绝不因为推荐而重新打开
//   已隐藏的厨房等模块。
// - 推荐记录 / 关闭标记按账号归属隔离（未确认身份时用本机 local 分区）。
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'feature_catalog.dart';
import 'feature_directory.dart';

/// 一条个人工具推荐文案。
class PersonalToolSuggestion {
  final String featureKey;
  final String title;
  final String purpose;
  final String actionLabel;

  const PersonalToolSuggestion({
    required this.featureKey,
    required this.title,
    required this.purpose,
    required this.actionLabel,
  });
}

const Map<String, PersonalToolSuggestion> kPersonalToolSuggestions =
    <String, PersonalToolSuggestion>{
  'work_reminders': PersonalToolSuggestion(
    featureKey: 'work_reminders',
    title: '给信用卡设还款提醒',
    purpose: '把发薪日、信用卡还款日和通勤日记在一处，到期前提醒你，不用再翻账单。',
    actionLabel: '去设置',
  ),
  'reconcile': PersonalToolSuggestion(
    featureKey: 'reconcile',
    title: '转账找不到？来这里核对',
    purpose: '把本机待核对通知与待确认流水放在一起逐笔核对，确认后再记入账本。',
    actionLabel: '去核对',
  ),
  'mistake_book': PersonalToolSuggestion(
    featureKey: 'mistake_book',
    title: '把错题收进错题本',
    purpose: '记下做错的题并安排复习，考前不用再翻一堆卷子。',
    actionLabel: '去记错题',
  ),
  'course_materials': PersonalToolSuggestion(
    featureKey: 'course_materials',
    title: '把课件和资料收进课程资料库',
    purpose: '按课程存课件、讲义和复习资料，考试前在一个地方就能找齐。',
    actionLabel: '去整理',
  ),
  'work_shift': PersonalToolSuggestion(
    featureKey: 'work_shift',
    title: '把本月排班记下来',
    purpose: '记好哪天上班、上什么班次，打开就知道今天的安排。',
    actionLabel: '去排班',
  ),
  'family_medication': PersonalToolSuggestion(
    featureKey: 'family_medication',
    title: '给家人设用药提醒',
    purpose: '记下家人每天要吃的药和时间，到点提醒，不怕忘。',
    actionLabel: '去添加',
  ),
  'anniversary': PersonalToolSuggestion(
    featureKey: 'anniversary',
    title: '记下重要的纪念日',
    purpose: '把生日和周年记进来，提前收到提醒，不再临时想起。',
    actionLabel: '去添加',
  ),
  'savings_goals': PersonalToolSuggestion(
    featureKey: 'savings_goals',
    title: '给下一个小目标存一笔',
    purpose: '设一个储蓄目标，每次存钱记一笔，离目标还有多远看得见。',
    actionLabel: '去存钱',
  ),
  'price_tracker': PersonalToolSuggestion(
    featureKey: 'price_tracker',
    title: '想买的东西先盯个价',
    purpose: '记下心愿商品和目标价，降价了会提醒你。',
    actionLabel: '去添加',
  ),
  'travel_map': PersonalToolSuggestion(
    featureKey: 'travel_map',
    title: '点亮去过的城市',
    purpose: '把去过的城市标在足迹地图上，看看自己走过多少地方。',
    actionLabel: '去看看',
  ),
};

const List<String> _kStudentOrder = <String>[
  'mistake_book',
  'course_materials',
  'work_shift',
  'anniversary',
  'savings_goals',
  'price_tracker',
  'travel_map',
];

const List<String> _kWorkOrder = <String>[
  'work_reminders',
  'work_shift',
  'reconcile',
  'family_medication',
  'anniversary',
  'savings_goals',
  'price_tracker',
  'travel_map',
];

const List<String> _kShiftOrder = <String>[
  'work_reminders',
  'work_shift',
  'reconcile',
  'family_medication',
  'anniversary',
  'savings_goals',
  'travel_map',
];

const List<String> _kFamilyOrder = <String>[
  'family_medication',
  'work_reminders',
  'anniversary',
  'savings_goals',
  'reconcile',
  'price_tracker',
  'travel_map',
];

const List<String> _kPersonalOrder = <String>[
  'work_reminders',
  'reconcile',
  'anniversary',
  'savings_goals',
  'family_medication',
  'price_tracker',
  'travel_map',
];

List<String> _orderForRole(String role) {
  switch (role) {
    case FeatureRoles.student:
      return _kStudentOrder;
    case FeatureRoles.work:
      return _kWorkOrder;
    case FeatureRoles.shift:
      return _kShiftOrder;
    case FeatureRoles.family:
      return _kFamilyOrder;
    case FeatureRoles.personal:
    default:
      return _kPersonalOrder;
  }
}

/// 选出「这一次」要推荐的一项；没有可推荐的（都已固定 / 不适用）时返回 null。
/// [pinnedKeys] 是此前推荐过且用户已固定到常用的 key（跳过，换下一项）。
PersonalToolSuggestion? pickPersonalToolSuggestion({
  required String role,
  required bool kitchenEnabled,
  required Iterable<String> favoriteKeys,
  Iterable<String> pinnedKeys = const <String>[],
}) {
  final favorites = favoriteKeys.toSet();
  final pinned = pinnedKeys.toSet();
  for (final key in _orderForRole(role)) {
    final suggestion = kPersonalToolSuggestions[key];
    if (suggestion == null) continue;
    if (pinned.contains(key) || favorites.contains(key)) continue;
    final item = FeatureCatalog.byKey(key);
    if (item == null || item.comingSoon) continue;
    if (!featureVisibleInDirectory(item, kitchenEnabled: kitchenEnabled)) {
      continue;
    }
    if (!item.appliesTo(role)) continue;
    return suggestion;
  }
  return null;
}

/// 按稳定 key 取推荐文案（「我的」重新查看时用）。
PersonalToolSuggestion? personalToolSuggestionFor(String key) =>
    kPersonalToolSuggestions[key];

// ---------------------------------------------------------------------------
// 本机记录（按账号归属隔离）
// ---------------------------------------------------------------------------

const String kPersonalToolTipPrefsPrefix = 'home_personal_tool_tip_v1';

String personalToolTipPrefsKey(String scopeId) =>
    '$kPersonalToolTipPrefsPrefix::$scopeId';

/// 某账号分区下的提示记录。
class PersonalToolTipRecord {
  final bool dismissed;
  final Set<String> shownKeys;
  final Set<String> pinnedKeys;

  const PersonalToolTipRecord({
    this.dismissed = false,
    this.shownKeys = const <String>{},
    this.pinnedKeys = const <String>{},
  });

  bool get isEmpty => !dismissed && shownKeys.isEmpty && pinnedKeys.isEmpty;

  PersonalToolTipRecord copyWith({
    bool? dismissed,
    Set<String>? shownKeys,
    Set<String>? pinnedKeys,
  }) =>
      PersonalToolTipRecord(
        dismissed: dismissed ?? this.dismissed,
        shownKeys: shownKeys ?? this.shownKeys,
        pinnedKeys: pinnedKeys ?? this.pinnedKeys,
      );

  /// 序列化成 StringList：`dismissed` / `shown:<key>` / `pinned:<key>`。
  List<String> encode() => <String>[
        if (dismissed) 'dismissed',
        for (final k in shownKeys) 'shown:$k',
        for (final k in pinnedKeys) 'pinned:$k',
      ];

  static PersonalToolTipRecord decode(Iterable<String> raw) {
    var dismissed = false;
    final shown = <String>{};
    final pinned = <String>{};
    for (final entry in raw) {
      if (entry == 'dismissed') {
        dismissed = true;
      } else if (entry.startsWith('shown:')) {
        final key = entry.substring('shown:'.length).trim();
        if (key.isNotEmpty) shown.add(key);
      } else if (entry.startsWith('pinned:')) {
        final key = entry.substring('pinned:'.length).trim();
        if (key.isNotEmpty) pinned.add(key);
      }
    }
    return PersonalToolTipRecord(
      dismissed: dismissed,
      shownKeys: shown,
      pinnedKeys: pinned,
    );
  }
}

Future<PersonalToolTipRecord> loadPersonalToolTipRecord(String scopeId) async {
  final key = personalToolTipPrefsKey(scopeId);
  try {
    final prefs = await SharedPreferences.getInstance();
    return PersonalToolTipRecord.decode(prefs.getStringList(key) ?? const []);
  } catch (e) {
    debugPrint('读取 $kPersonalToolTipPrefsPrefix 失败：$e');
    return const PersonalToolTipRecord();
  }
}

Future<void> savePersonalToolTipRecord(
  String scopeId,
  PersonalToolTipRecord record,
) async {
  final key = personalToolTipPrefsKey(scopeId);
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(key, record.encode());
  } catch (e) {
    debugPrint('保存 $kPersonalToolTipPrefsPrefix 失败：$e');
  }
}

/// 记录「这一项已经展示过」（用于诊断与「我的」回顾；不影响是否再次展示）。
Future<PersonalToolTipRecord> markPersonalToolTipShown(
  String scopeId,
  String featureKey,
) async {
  final current = await loadPersonalToolTipRecord(scopeId);
  final next = current.copyWith(
    shownKeys: <String>{...current.shownKeys, featureKey},
  );
  await savePersonalToolTipRecord(scopeId, next);
  return next;
}

/// 关闭提示：之后首页不再自动出现（「我的」里仍可重新查看）。
Future<PersonalToolTipRecord> dismissPersonalToolTip(String scopeId) async {
  final current = await loadPersonalToolTipRecord(scopeId);
  final next = current.copyWith(dismissed: true);
  await savePersonalToolTipRecord(scopeId, next);
  return next;
}

/// 把推荐项固定到常用后记录：下一次推荐换一项。
Future<PersonalToolTipRecord> recordPersonalToolTipPinned(
  String scopeId,
  String featureKey,
) async {
  final current = await loadPersonalToolTipRecord(scopeId);
  final next = current.copyWith(
    shownKeys: <String>{...current.shownKeys, featureKey},
    pinnedKeys: <String>{...current.pinnedKeys, featureKey},
  );
  await savePersonalToolTipRecord(scopeId, next);
  return next;
}
