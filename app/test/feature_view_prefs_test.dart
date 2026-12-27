// 首页「全部功能」目录的查看偏好（「显示全部」/「说明」布局）：
//  - 工具函数按已确认账号 scope 隔离、默认 false/false、可持久化；
//  - scope 为空 / 身份未确认时不读不写，旧全局 key 不读；
//  - 面板切换后关闭重开仍保留；切账号（同 State 通知 / widget 换新 State）重新加载不串号；
//  - 搜索快照清空后恢复的是已保存偏好，而不是默认值。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:lifeos_app/utils/feature_usage_scope.dart';
import 'package:lifeos_app/utils/feature_view_prefs.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const ConfirmedIdentity _identityA = ConfirmedIdentity(
  baseUrl: 'http://127.0.0.1:9',
  memberId: 'm1',
  instanceId: 'srv-1',
);
const ConfirmedIdentity _identityB = ConfirmedIdentity(
  baseUrl: 'http://127.0.0.1:9',
  memberId: 'm2',
  instanceId: 'srv-1',
);

final String _scopeA = _identityA.scopeKey;
final String _scopeB = _identityB.scopeKey;
final String _keyA = featureDirectoryPrefsKey(_scopeA)!;
final String _keyB = featureDirectoryPrefsKey(_scopeB)!;

String _encoded({required bool showAll, required bool details}) =>
    jsonEncode(<String, bool>{'show_all': showAll, 'details': details});

AppState _stateFor(ConfirmedIdentity? identity, {String memberId = 'm1'}) {
  return AppState()
    ..sceneMode = 'student'
    ..confirmedIdentity = identity
    ..currentMember = <String, dynamic>{
      'id': memberId,
      'name': '测试成员',
      'role': 'member',
    };
}

KitchenFeatureFlag _newFlag() {
  final flag = KitchenFeatureFlag(store: MemoryKitchenFlagStore(value: true));
  addTearDown(flag.dispose);
  return flag;
}

Widget _sheetHost({required AppState state, required KitchenFeatureFlag flag}) {
  return MaterialApp(
    theme: ThemeData(
      useMaterial3: true,
      colorSchemeSeed: const Color(0xFF3A7BD5),
    ),
    home: Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: ElevatedButton(
            onPressed: () => showHomeAllFeaturesSheet(
              context,
              state: state,
              kitchenFlag: flag,
              onQuickExpense: () {},
              onQuickTodo: () {},
              onOpenAsk: () {},
              onPickRegion: () {},
              onOpenOilDetail: () {},
              onOpenWeather: () {},
              onOpenTimeline: () {},
              onAddMetric: () async {},
            ),
            child: const Text('打开全部功能'),
          ),
        ),
      ),
    ),
  );
}

void _useTallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<void> _openSheet(
  WidgetTester tester,
  AppState state,
  KitchenFeatureFlag flag,
) async {
  await tester.pumpWidget(_sheetHost(state: state, flag: flag));
  await tester.pumpAndSettle();
  await tester.tap(find.text('打开全部功能'));
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _closeSheet(WidgetTester tester) async {
  Navigator.of(
    tester.element(find.byKey(const ValueKey('feature_directory_search'))),
  ).pop();
  await tester.pumpAndSettle();
}

bool _showAllSelected(WidgetTester tester) {
  return tester
      .widget<FilterChip>(find.byKey(const ValueKey('all_features_show_all')))
      .selected;
}

/// 「说明」按钮显示「网格」时表示当前是说明列表布局（_details = true）。
bool _detailsLayout(WidgetTester tester) {
  return find
      .descendant(
        of: find.byKey(const ValueKey('feature_layout_toggle')),
        matching: find.text('网格'),
      )
      .evaluate()
      .isNotEmpty;
}

Map<String, dynamic> _stored(SharedPreferences prefs, String key) {
  return jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('FeatureViewPrefs 工具', () {
    test('默认 false/false，key 按 scope 生成，空 scope 返回 null', () async {
      expect(FeatureViewPrefs.defaults.showAll, isFalse);
      expect(FeatureViewPrefs.defaults.details, isFalse);
      expect(
        await loadFeatureViewPrefs(_scopeA),
        const FeatureViewPrefs(showAll: false, details: false),
      );
      expect(
        featureDirectoryPrefsKey(_scopeA),
        '$kFeatureDirectoryPrefsPrefix::$_scopeA',
      );
      expect(
        featureDirectoryPrefsKey('  $_scopeA  '),
        '$kFeatureDirectoryPrefsPrefix::$_scopeA',
      );
      expect(featureDirectoryPrefsKey(null), isNull);
      expect(featureDirectoryPrefsKey(''), isNull);
      expect(featureDirectoryPrefsKey('   '), isNull);
      expect(
        featureDirectoryPrefsKey(_scopeA),
        isNot(featureDirectoryPrefsKey(_scopeB)),
      );
    });

    test('按 scope 隔离持久化，互不覆盖', () async {
      await saveFeatureViewPrefs(
        _scopeA,
        const FeatureViewPrefs(showAll: true, details: true),
      );
      await saveFeatureViewPrefs(
        _scopeB,
        const FeatureViewPrefs(showAll: false, details: true),
      );

      expect(
        await loadFeatureViewPrefs(_scopeA),
        const FeatureViewPrefs(showAll: true, details: true),
      );
      final loadedB = await loadFeatureViewPrefs(_scopeB);
      expect(loadedB.showAll, isFalse);
      expect(loadedB.details, isTrue);

      // 改写 B 不影响 A。
      await saveFeatureViewPrefs(
        _scopeB,
        const FeatureViewPrefs(showAll: true, details: false),
      );
      expect(
        await loadFeatureViewPrefs(_scopeA),
        const FeatureViewPrefs(showAll: true, details: true),
      );
      final updatedB = await loadFeatureViewPrefs(_scopeB);
      expect(updatedB.showAll, isTrue);
      expect(updatedB.details, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(_keyA), isTrue);
      expect(prefs.containsKey(_keyB), isTrue);
      // 只写带 `::scope` 的 key，不写无归属的全局 key。
      expect(prefs.containsKey(kFeatureDirectoryPrefsPrefix), isFalse);
    });

    test('未确认身份 / 成员不一致时 scope 为空：不读不写', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        _keyA: _encoded(showAll: true, details: true),
        kFeatureDirectoryPrefsPrefix: _encoded(showAll: true, details: true),
        kLegacyRecentToolsPrefsKey: <String>['recycle_bin'],
      });
      final unconfirmed = AppState()..sceneMode = 'student';
      final mismatch = _stateFor(_identityA, memberId: 'm2');
      expect(featureScopeIdOf(unconfirmed), isNull);
      expect(featureScopeIdOf(mismatch), isNull);

      for (final state in <AppState>[unconfirmed, mismatch]) {
        final scope = featureScopeIdOf(state);
        expect(
          await loadFeatureViewPrefs(scope),
          FeatureViewPrefs.defaults,
          reason: '归属为空不读取任何 key（包括 A 已保存的偏好）',
        );
        await saveFeatureViewPrefs(
          scope,
          const FeatureViewPrefs(showAll: true, details: true),
        );
      }
      // 直接传 null / 空白 scope 同样不读不写。
      expect(await loadFeatureViewPrefs(null), FeatureViewPrefs.defaults);
      expect(await loadFeatureViewPrefs('   '), FeatureViewPrefs.defaults);
      await saveFeatureViewPrefs(null, const FeatureViewPrefs(showAll: true));
      await saveFeatureViewPrefs('', const FeatureViewPrefs(details: true));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), <String>{
        _keyA,
        kFeatureDirectoryPrefsPrefix,
        kLegacyRecentToolsPrefsKey,
      });
      // A 的原始记录未被覆盖；全局旧 key 不会被当作 A 的偏好读出。
      expect(
        await loadFeatureViewPrefs(_scopeA),
        const FeatureViewPrefs(showAll: true, details: true),
      );
    });

    test('缺失字段 / 损坏数据回退默认值', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        _keyA: '{not-json',
        _keyB: _encoded(
          showAll: true,
          details: true,
        ).replaceAll('true', '"yes"'),
      });
      expect(await loadFeatureViewPrefs(_scopeA), FeatureViewPrefs.defaults);
      expect(await loadFeatureViewPrefs(_scopeB), FeatureViewPrefs.defaults);
    });
  });

  group('AllFeaturesSheet 查看偏好', () {
    testWidgets('已确认账号切换后写入本机 scope key；关闭重开与搜索清空后仍保留', (tester) async {
      _useTallView(tester);
      final state = _stateFor(_identityA);
      expect(featureScopeIdOf(state), _scopeA);
      final flag = _newFlag();
      await _openSheet(tester, state, flag);

      expect(_showAllSelected(tester), isFalse);
      expect(_detailsLayout(tester), isFalse);
      expect(
        find.byKey(const ValueKey('feature_view_prefs_note')),
        findsOneWidget,
      );
      expect(find.textContaining('仅本机记住'), findsOneWidget);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('all_features_show_all')),
      );
      expect(_showAllSelected(tester), isTrue);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('feature_layout_toggle')),
      );
      expect(_detailsLayout(tester), isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(_keyA), isTrue);
      expect(prefs.containsKey(kFeatureDirectoryPrefsPrefix), isFalse);
      final stored = _stored(prefs, _keyA);
      expect(stored['show_all'], isTrue);
      expect(stored['details'], isTrue);
      expect(
        await loadFeatureViewPrefs(_scopeA),
        const FeatureViewPrefs(showAll: true, details: true),
      );

      // 关闭重开：新 State 从本机 key 恢复同一账号的偏好。
      await _closeSheet(tester);
      await tester.tap(find.text('打开全部功能'));
      await tester.pumpAndSettle();
      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isTrue);

      // 搜索快照：搜索期间控件隐藏，清空搜索后恢复的是已保存偏好。
      await tester.enterText(
        find.byKey(const ValueKey('feature_directory_search')),
        '日历订阅',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('all_features_show_all')), findsNothing);
      await _tapVisible(tester, find.byTooltip('清空搜索'));
      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('身份未确认：不套用已保存偏好，切换只在页面内生效且不写盘', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        _keyA: _encoded(showAll: true, details: true),
      });
      _useTallView(tester);
      final state = _stateFor(null);
      expect(featureScopeIdOf(state), isNull);
      final flag = _newFlag();
      await _openSheet(tester, state, flag);

      // 虽然本机已存有 A 的两个 true，但当前未确认身份，不能读取应用。
      expect(_showAllSelected(tester), isFalse);
      expect(_detailsLayout(tester), isFalse);

      // 本地切换仍可操作，只是不落盘。
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('all_features_show_all')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('feature_layout_toggle')),
      );
      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), <String>{_keyA});
      expect(_stored(prefs, _keyA), <String, dynamic>{
        'show_all': true,
        'details': true,
      });
      expect(
        prefs.getKeys().where(
          (key) => key.startsWith('$kFeatureDirectoryPrefsPrefix::'),
        ),
        <String>{_keyA},
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('打开期间切账号（同一 State 通知）：重新加载新账号偏好，旧账号不串', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        _keyA: _encoded(showAll: true, details: true),
        _keyB: _encoded(showAll: false, details: true),
      });
      _useTallView(tester);
      final state = _stateFor(_identityA);
      final flag = _newFlag();
      await _openSheet(tester, state, flag);

      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isTrue);

      // 切到 B：showAll 必须变成 B 自己保存的 false，不能沿用 A 的内存值；
      // details 仍是 true（B 自己保存的），证明是重新读取而非整体重置。
      state
        ..confirmedIdentity = _identityB
        ..currentMember = <String, dynamic>{
          'id': 'm2',
          'name': '成员B',
          'role': 'member',
        };
      state.notifyListeners();
      await tester.pumpAndSettle();
      expect(featureScopeIdOf(state), _scopeB);
      expect(_showAllSelected(tester), isFalse);
      expect(_detailsLayout(tester), isTrue);

      // 在 B 下切换，只写 B 的 key。
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('all_features_show_all')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('feature_layout_toggle')),
      );
      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(_stored(prefs, _keyA), <String, dynamic>{
        'show_all': true,
        'details': true,
      });
      expect(_stored(prefs, _keyB), <String, dynamic>{
        'show_all': true,
        'details': false,
      });

      // 再切到未确认身份：旧账号 B 的内存偏好（true/false）不能继续显示，回到默认。
      state.confirmedIdentity = null;
      state.notifyListeners();
      await tester.pumpAndSettle();
      expect(featureScopeIdOf(state), isNull);
      expect(_showAllSelected(tester), isFalse);
      expect(_detailsLayout(tester), isFalse);

      // 未确认下再切换不写盘，现有 A/B key 保持不变。
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('all_features_show_all')),
      );
      expect(_showAllSelected(tester), isTrue);
      expect(_stored(prefs, _keyA), <String, dynamic>{
        'show_all': true,
        'details': true,
      });
      expect(_stored(prefs, _keyB), <String, dynamic>{
        'show_all': true,
        'details': false,
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('widget 更新为另一 AppState（同一 State 复用）时重新加载其账号偏好', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        _keyA: _encoded(showAll: true, details: true),
        _keyB: _encoded(showAll: false, details: true),
      });
      _useTallView(tester);
      final stateA = _stateFor(_identityA);
      final stateB = _stateFor(_identityB, memberId: 'm2');
      final flag = _newFlag();

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            colorSchemeSeed: const Color(0xFF3A7BD5),
          ),
          home: FeatureDirectoryPage(state: stateA, kitchenFlag: flag),
        ),
      );
      await tester.pumpAndSettle();
      expect(_showAllSelected(tester), isTrue);
      expect(_detailsLayout(tester), isTrue);

      // 同一位置替换 AppState：_AllFeaturesSheetState 复用，didUpdateWidget 必须重新读取。
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            colorSchemeSeed: const Color(0xFF3A7BD5),
          ),
          home: FeatureDirectoryPage(state: stateB, kitchenFlag: flag),
        ),
      );
      await tester.pumpAndSettle();
      expect(_showAllSelected(tester), isFalse);
      expect(_detailsLayout(tester), isTrue);

      // 在 B 下的切换只写入 B。
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('all_features_show_all')),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('feature_layout_toggle')),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(_stored(prefs, _keyA), <String, dynamic>{
        'show_all': true,
        'details': true,
      });
      expect(_stored(prefs, _keyB), <String, dynamic>{
        'show_all': true,
        'details': false,
      });
      expect(tester.takeException(), isNull);
    });
  });
}
