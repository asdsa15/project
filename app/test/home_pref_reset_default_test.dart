// F3：首页与工具目录的「恢复默认」列出范围、只清当前已确认账号的本机记忆，
// 不触碰业务记录、草稿、共享授权或其他成员；设置页同时标出真实存储位置。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/home_preferences_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/feature_usage_scope.dart';
import 'package:lifeos_app/utils/feature_view_prefs.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/utils/home_favorite_tools.dart';
import 'package:lifeos_app/utils/home_pref_reset.dart';
import 'package:lifeos_app/utils/home_prefs.dart';
import 'package:lifeos_app/utils/list_filter_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

const ConfirmedIdentity _idA = ConfirmedIdentity(
  baseUrl: 'https://a.example',
  memberId: 'm1',
  instanceId: 'inst-a',
);
const ConfirmedIdentity _idB = ConfirmedIdentity(
  baseUrl: 'https://a.example',
  memberId: 'm2',
  instanceId: 'inst-a',
);
final String _scopeA = _idA.scopeKey;
final String _scopeB = _idB.scopeKey;

const String _localMemoryLabel = '仅本机 · 按账号分别保存，不上传';
const String _syncLabel = '本机 + 账号同步';

AppState _fixture({bool confirmed = true}) {
  final state = AppState();
  state.sceneMode = 'personal';
  state.fontScale = 1.15;
  state.currentMember = <String, dynamic>{'id': 'm1', 'name': '小明'};
  state.confirmedIdentity = confirmed ? _idA : null;
  state.memberSettings = <String, dynamic>{
    'home_json': jsonEncode(<String, dynamic>{
      'order': <String>[
        'metrics',
        'footprint',
        'weather',
        'quick',
        'ai',
        'today',
        'date',
        'oil',
        'briefing',
      ],
      'hidden': <String>[],
      'pinned': <String>['metrics'],
      'sizes': <String, String>{'weather': 'L', 'metrics': 'L'},
      'display': <String, String>{'weather': 'always'},
      'density': 'comfortable',
      'week_starts_on': 7,
      'share_new_trips_by_default': false,
      'show_family_on_home': true,
      'notify_family': true,
      'custom_field': 'keep-me',
    }),
    'family_note': 'keep-member-note',
  };
  return state;
}

Map<String, Object> _seededPrefs() => <String, Object>{
  // 甲账号：恢复默认应清理的本机工具记忆。
  featureRecentPrefsKey(_scopeA)!: <String>['quick_expense', 'ask_ai'],
  featureUsagePrefsKey(_scopeA)!: <String>['quick_expense=4', 'ask_ai=2'],
  featureDirectoryPrefsKey(_scopeA)!: jsonEncode(<String, bool>{
    'show_all': true,
    'details': true,
  }),
  homeFavoritePrefsKey(_scopeA): <String>['quick_expense', 'ask_ai'],
  listFilterPrefsKey(_scopeA)!: kShoppingFilterPending,
  // 乙账号：任何一项都不能被甲的恢复默认清掉。
  featureRecentPrefsKey(_scopeB)!: <String>['music_library'],
  featureUsagePrefsKey(_scopeB)!: <String>['music_library=7'],
  featureDirectoryPrefsKey(_scopeB)!: jsonEncode(<String, bool>{
    'show_all': false,
    'details': true,
  }),
  homeFavoritePrefsKey(_scopeB): <String>['music_library'],
  listFilterPrefsKey(_scopeB)!: kShoppingFilterDone,
  // 未登录 local 分区与旧版全局 key 同样不动。
  homeFavoritePrefsKey(kHomeFavoriteLocalScope): <String>['quick_expense'],
  kLegacyRecentToolsPrefsKey: <String>['ask_ai'],
  kLegacyUsageCountsPrefsKey: <String>['ask_ai=99'],
  kFeatureDirectoryPrefsPrefix: jsonEncode(<String, bool>{
    'show_all': true,
    'details': true,
  }),
  // 业务记录、业务草稿、共享授权与其他成员/页面的数据。
  'biz_records_v1': 'keep-records',
  'biz_drafts_v1': 'keep-draft',
  'sharing_grants_v1': 'keep-grants',
  'unrelated_theme_pref': 'keep-theme',
};

Map<String, Object?> _snapshot(SharedPreferences prefs) => <String, Object?>{
  for (final key in prefs.getKeys()) key: prefs.get(key),
};

Future<void> _pump(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(900, 7200);
  tester.view.devicePixelRatio = 1.5;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF3A7BD5),
      ),
      home: HomePreferencesPage(state: state),
    ),
  );
  await tester.pumpAndSettle();
}

String _badgeText(WidgetTester tester, String key) {
  final texts = tester.widgetList<Text>(
    find.descendant(
      of: find.byKey(ValueKey<String>(key)),
      matching: find.byType(Text),
    ),
  );
  return texts.map((t) => t.data ?? '').join();
}

Future<void> _tapReset(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('home_pref_reset_default')));
  await tester.pumpAndSettle();
}

Future<void> _tapSave(WidgetTester tester) async {
  final save = find.byKey(const ValueKey('home_pref_save'));
  await tester.ensureVisible(save);
  await tester.pumpAndSettle();
  await tester.tap(save);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('工具记忆 key 清单只覆盖当前已确认账号，空 scope 不触碰存储', () async {
    final keys = scopedToolMemoryPrefsKeys(_scopeA);
    expect(keys, hasLength(5));
    expect(
      keys,
      containsAll(<String>[
        'feature_recent_tools_v2::$_scopeA',
        'feature_usage_counts_v2::$_scopeA',
        'feature_directory_prefs_v1::$_scopeA',
        'home_favorite_tools_v1::$_scopeA',
        'list_filter_prefs_v1::shopping::$_scopeA',
      ]),
    );
    expect(keys.any((key) => key.contains(_scopeB)), isFalse);
    expect(scopedToolMemoryPrefsKeys(null), isEmpty);
    expect(scopedToolMemoryPrefsKeys('   '), isEmpty);

    SharedPreferences.setMockInitialValues(_seededPrefs());
    final before = _snapshot(await SharedPreferences.getInstance());
    expect(await clearScopedToolMemoryPrefs(null), 0);
    expect(await clearScopedToolMemoryPrefs(' '), 0);
    expect(_snapshot(await SharedPreferences.getInstance()), before);
  });

  testWidgets('设置页逐分区标出本机 / 账号同步 / 家庭共享的真实存储位置', (tester) async {
    await _pump(tester, _fixture());
    expect(
      find.byKey(const ValueKey('home_pref_storage_legend')),
      findsOneWidget,
    );

    const syncKeys = <String>[
      'home_pref_storage_scene',
      'home_pref_storage_font',
      'home_pref_storage_week_start',
      'home_pref_storage_modules',
      'home_pref_storage_density',
    ];
    for (final key in syncKeys) {
      expect(find.byKey(ValueKey<String>(key)), findsOneWidget, reason: key);
      expect(_badgeText(tester, key), _syncLabel, reason: key);
    }
    expect(_badgeText(tester, 'home_pref_storage_share'), '家庭共享偏好 · 账号同步');
    expect(
      find.byKey(const ValueKey('home_pref_storage_modules_note')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home_pref_storage_share_note')),
      findsOneWidget,
    );

    const localKeys = <String>[
      'home_pref_storage_recent',
      'home_pref_storage_favorites',
      'home_pref_storage_directory_view',
      'home_pref_storage_list_filter',
    ];
    for (final key in localKeys) {
      expect(find.byKey(ValueKey<String>(key)), findsOneWidget, reason: key);
      expect(_badgeText(tester, key), _localMemoryLabel, reason: key);
    }
  });

  testWidgets('恢复默认弹窗列出重置项与保留范围；取消后存储和草稿均零改动', (tester) async {
    SharedPreferences.setMockInitialValues(_seededPrefs());
    final state = _fixture();
    await _pump(tester, state);
    final before = _snapshot(await SharedPreferences.getInstance());
    final beforeHomeJson = state.memberSettings?['home_json'];

    await _tapReset(tester);
    expect(find.text('恢复默认偏好？'), findsOneWidget);
    for (final key in <String>[
      'home_pref_reset_item_layout',
      'home_pref_reset_item_size_density',
      'home_pref_reset_item_recent',
      'home_pref_reset_item_favorites',
      'home_pref_reset_item_directory_view',
      'home_pref_reset_item_list_filter',
    ]) {
      expect(find.byKey(ValueKey<String>(key)), findsOneWidget, reason: key);
    }
    final keep =
        tester
            .widget<Text>(
              find.byKey(const ValueKey('home_pref_reset_keep_note')),
            )
            .data ??
        '';
    expect(keep, contains('业务记录'));
    expect(keep, contains('草稿'));
    expect(keep, contains('共享授权'));
    expect(keep, contains('其他成员设置'));
    expect(
      find.byKey(const ValueKey('home_pref_reset_unconfirmed_note')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const ValueKey('home_pref_reset_default_cancel')),
    );
    await tester.pumpAndSettle();
    expect(find.text('恢复默认偏好？'), findsNothing);
    // 取消：弹窗关闭，已保存草稿与所有本机存储都不变。
    expect(
      find.byKey(const ValueKey('home_pref_card_footprint')),
      findsOneWidget,
    );
    expect(state.memberSettings?['home_json'], beforeHomeJson);
    expect(_snapshot(await SharedPreferences.getInstance()), before);
  });

  testWidgets('确认恢复并保存只清当前账号所列偏好，其他成员/业务数据保留，重建仍为默认', (tester) async {
    SharedPreferences.setMockInitialValues(_seededPrefs());
    final state = _fixture();
    await _pump(tester, state);
    final before = _snapshot(await SharedPreferences.getInstance());

    await _tapReset(tester);
    await tester.tap(
      find.byKey(const ValueKey('home_pref_reset_default_confirm')),
    );
    await tester.pumpAndSettle();

    // 确认后先重置草稿；点击保存前不改任何已保存偏好（取消/离开不落盘）。
    expect(
      find.byKey(const ValueKey('home_pref_card_footprint')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('home_pref_add_footprint')),
      findsOneWidget,
    );
    expect(_snapshot(await SharedPreferences.getInstance()), before);
    expect(
      HomePrefs.fromState(state.memberSettings).pinned,
      contains('metrics'),
    );

    await _tapSave(tester);
    expect(find.byKey(const ValueKey('home_pref_save')), findsNothing);
    expect(tester.takeException(), isNull);

    final prefs = HomePrefs.fromState(state.memberSettings);
    expect(prefs.order, HomeCardIds.defaultOrder);
    expect(prefs.hidden.contains(HomeCardIds.footprint), isTrue);
    for (final id in HomeCardIds.defaultOrder) {
      expect(prefs.hidden.contains(id), isFalse, reason: '默认卡 $id 不应被隐藏');
    }
    expect(prefs.hidden.contains(HomeCardIds.quick), isFalse);
    expect(prefs.pinned, isEmpty);
    expect(prefs.display, isEmpty);
    expect(prefs.density, HomePrefs.densityCompact);
    expect(
      prefs.sizes[HomeCardIds.weather],
      HomeCardRegistry.fromId(HomeCardIds.weather)!.defaultSize,
    );
    // 不重置项与未知扩展字段原样保留。
    expect(prefs.weekStartsOn, 7);
    expect(prefs.shareNewTripsByDefault, isFalse);
    expect(prefs.showFamilyOnHome, isTrue);
    expect(prefs.notifyFamily, isTrue);
    expect(prefs.extra['custom_field'], 'keep-me');
    expect(state.sceneMode, 'personal');
    expect(state.fontScale, 1.15);
    expect(state.memberSettings?['family_note'], 'keep-member-note');

    final afterStore = await SharedPreferences.getInstance();
    for (final key in scopedToolMemoryPrefsKeys(_scopeA)) {
      expect(afterStore.containsKey(key), isFalse, reason: key);
    }
    final untouched = <String>[
      ...scopedToolMemoryPrefsKeys(_scopeB),
      homeFavoritePrefsKey(kHomeFavoriteLocalScope),
      kLegacyRecentToolsPrefsKey,
      kLegacyUsageCountsPrefsKey,
      kFeatureDirectoryPrefsPrefix,
      'biz_records_v1',
      'biz_drafts_v1',
      'sharing_grants_v1',
      'unrelated_theme_pref',
    ];
    for (final key in untouched) {
      expect(afterStore.get(key), before[key], reason: key);
    }

    // 甲回到默认，乙的数据与读取结果保持不变。
    expect(await loadFeatureViewPrefs(_scopeA), FeatureViewPrefs.defaults);
    expect(await loadScopedRecentFeatureKeys(_scopeA), isEmpty);
    expect(await loadScopedFeatureUsageCounts(_scopeA), isEmpty);
    expect(await loadHomeFavorites(_scopeA), isEmpty);
    final filterA = await loadListFilterPrefs(_scopeA);
    expect(filterA.remember, isFalse);
    expect(filterA.filter, kShoppingFilterAll);

    final viewB = await loadFeatureViewPrefs(_scopeB);
    expect(viewB.showAll, isFalse);
    expect(viewB.details, isTrue);
    expect(await loadScopedRecentFeatureKeys(_scopeB), <String>[
      'music_library',
    ]);
    expect(await loadHomeFavorites(_scopeB), <String>['music_library']);
    expect((await loadListFilterPrefs(_scopeB)).filter, kShoppingFilterDone);

    // 重建页面：布局草稿来自已保存的默认值。
    // 先卸载已 pop 空的历史栈，再挂一个全新的 Navigator 重新进入设置页。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          useMaterial3: true,
          colorSchemeSeed: const Color(0xFF3A7BD5),
        ),
        home: HomePreferencesPage(state: state),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('home_pref_card_footprint')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('home_pref_add_footprint')),
      findsOneWidget,
    );
    for (final id in HomeCardIds.defaultOrder) {
      expect(
        find.byKey(ValueKey<String>('home_pref_card_$id')),
        findsOneWidget,
        reason: '重建后应包含默认卡 $id',
      );
    }
    final density = tester.widget<SegmentedButton<String>>(
      find.byKey(const ValueKey('home_pref_density')),
    );
    expect(density.selected, <String>{HomePrefs.densityCompact});
    expect(
      find.byKey(const ValueKey('home_pref_pinned_metrics')),
      findsNothing,
    );
  });

  testWidgets('未确认账号时只重置布局草稿，保存后不清任何账号的本机工具记忆', (tester) async {
    SharedPreferences.setMockInitialValues(_seededPrefs());
    final state = _fixture(confirmed: false);
    final before = _snapshot(await SharedPreferences.getInstance());
    await _pump(tester, state);

    await _tapReset(tester);
    expect(find.text('恢复默认偏好？'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('home_pref_reset_item_layout')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home_pref_reset_item_size_density')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home_pref_reset_item_recent')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('home_pref_reset_item_directory_view')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('home_pref_reset_unconfirmed_note')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('home_pref_reset_default_confirm')),
    );
    await tester.pumpAndSettle();
    // 确认时尚未确认身份：之后恢复为甲账号再保存，也不得越权清甲的本机记忆。
    state.confirmedIdentity = _idA;
    expect(
      find.byKey(const ValueKey('home_pref_card_footprint')),
      findsNothing,
    );
    await _tapSave(tester);

    // 布局草稿按当前成员保存；所有本机账号工具记忆均未清。
    final saved = HomePrefs.fromState(state.memberSettings);
    expect(saved.order, HomeCardIds.defaultOrder);
    expect(saved.pinned, isEmpty);
    expect(saved.extra['custom_field'], 'keep-me');
    expect(state.sceneMode, 'personal');
    expect(_snapshot(await SharedPreferences.getInstance()), before);
  });

  testWidgets('确认恢复后切到乙账号再保存：旧号与乙的本机工具记忆均不清', (tester) async {
    SharedPreferences.setMockInitialValues(_seededPrefs());
    final state = _fixture();
    await _pump(tester, state);
    final before = _snapshot(await SharedPreferences.getInstance());

    await _tapReset(tester);
    await tester.tap(
      find.byKey(const ValueKey('home_pref_reset_default_confirm')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('home_pref_card_footprint')),
      findsNothing,
    );

    // 确认发生在甲账号；保存前切到乙账号：只把布局草稿保存到当前成员，不清任何一方本机记忆。
    state.currentMember = <String, dynamic>{'id': 'm2', 'name': '小红'};
    state.confirmedIdentity = _idB;
    await _tapSave(tester);

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_pref_save')), findsNothing);
    final saved = HomePrefs.fromState(state.memberSettings);
    expect(saved.order, HomeCardIds.defaultOrder);
    expect(saved.hidden.contains(HomeCardIds.footprint), isTrue);
    expect(_snapshot(await SharedPreferences.getInstance()), before);
  });
}
