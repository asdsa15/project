// F3 购物清单筛选记忆：
//  - 默认不记住；显式开启后仅按已确认账号保存在本机，关闭立即清除并回默认；
//  - 只存白名单筛选 key，scope 为空不读不写，切号不沿用上一账号内存值。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/feature_usage_scope.dart';
import 'package:lifeos_app/utils/list_filter_prefs.dart';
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
const ConfirmedIdentity _identityOtherInstance = ConfirmedIdentity(
  baseUrl: 'http://127.0.0.1:9',
  memberId: 'm1',
  instanceId: 'srv-2',
);

final String _scopeA = _identityA.scopeKey;
final String _scopeB = _identityB.scopeKey;
final String _keyA = listFilterPrefsKey(_scopeA)!;
final String _keyB = listFilterPrefsKey(_scopeB)!;

AppState _hubState(ConfirmedIdentity? identity, {String memberId = 'm1'}) {
  return AppState()
    ..confirmedIdentity = identity
    ..currentMember = <String, dynamic>{
      'id': memberId,
      'name': '测试成员',
      'role': 'member',
    }
    ..shopping = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 's1',
        'title': '牛奶',
        'qty': '1',
        'is_done': 0,
        'added_by': '测试成员',
      },
      <String, dynamic>{
        'id': 's2',
        'title': '鸡蛋',
        'qty': '2',
        'is_done': 1,
        'added_by': '测试成员',
      },
    ];
}

void _useTallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(500, 1600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<void> _pumpHub(WidgetTester tester, AppState state, Key key) async {
  await tester.pumpWidget(
    MaterialApp(
      home: FamilyHubPage(key: key, state: state),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

bool _filterSelected(WidgetTester tester, String filter) => tester
    .widget<ChoiceChip>(
      find.byKey(ValueKey('family-hub-shopping-filter-$filter')),
    )
    .selected;

Switch _rememberSwitch(WidgetTester tester) => tester.widget<Switch>(
  find.byKey(const ValueKey('family-hub-shopping-filter-remember')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ListFilterPrefs 工具', () {
    test('默认关闭；按已确认账号与入口隔离，开启后可持久化', () async {
      expect(await loadListFilterPrefs(_scopeA), ListFilterPrefs.defaults);
      expect(ListFilterPrefs.defaults.remember, isFalse);
      expect(ListFilterPrefs.defaults.filter, kShoppingFilterAll);
      expect(
        listFilterPrefsKey(_scopeA),
        'list_filter_prefs_v1::shopping::$_scopeA',
      );

      expect(
        await saveListFilterPrefs(
          _scopeA,
          prefs: const ListFilterPrefs(
            remember: true,
            filter: kShoppingFilterPending,
          ),
        ),
        isTrue,
      );
      expect(
        await loadListFilterPrefs(_scopeA),
        const ListFilterPrefs(remember: true, filter: kShoppingFilterPending),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(_keyA), kShoppingFilterPending);
      expect(prefs.getKeys(), <String>{_keyA});

      // 另一成员、同成员的另一服务端实例都不串。
      expect(await loadListFilterPrefs(_scopeB), ListFilterPrefs.defaults);
      expect(
        await loadListFilterPrefs(_identityOtherInstance.scopeKey),
        ListFilterPrefs.defaults,
      );
      // 不同清单入口使用不同 key；未知入口不读不写。
      expect(listFilterPrefsKey(_scopeA, listId: 'other_list'), isNull);
      expect(
        await loadListFilterPrefs(_scopeA, listId: 'other_list'),
        ListFilterPrefs.defaults,
      );
      expect(
        await saveListFilterPrefs(
          _scopeA,
          listId: 'other_list',
          prefs: const ListFilterPrefs(remember: true, filter: 'done'),
        ),
        isFalse,
      );
      expect(prefs.getKeys(), <String>{_keyA});
    });

    test('未确认 scope 不读不写；旧全局 key 不读；只存白名单筛选值', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'shopping_filter_v1': 'pending',
        'shopping_filters': 'done',
      });
      for (final scope in <String?>[null, '', '   ']) {
        expect(await loadListFilterPrefs(scope), ListFilterPrefs.defaults);
        expect(
          await saveListFilterPrefs(
            scope,
            prefs: const ListFilterPrefs(remember: true, filter: 'done'),
          ),
          isFalse,
        );
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), <String>{
        'shopping_filter_v1',
        'shopping_filters',
      });

      // 原文本含搜索词/金额样式的内容也不会被写入；值只能是白名单 key。
      expect(
        await saveListFilterPrefs(
          _scopeA,
          prefs: const ListFilterPrefs(remember: true, filter: '搜索牛奶 99 元'),
        ),
        isFalse,
      );
      expect(prefs.getString(_keyA), isNull);
      expect(
        await saveListFilterPrefs(
          _scopeA,
          prefs: const ListFilterPrefs(
            remember: true,
            filter: kShoppingFilterDone,
          ),
        ),
        isTrue,
      );
      expect(prefs.getString(_keyA), kShoppingFilterDone);
      // 损坏/非白名单的本机值回退默认，不抛错。
      await prefs.setString(_keyA, '搜索牛奶 99 元');
      expect(await loadListFilterPrefs(_scopeA), ListFilterPrefs.defaults);
    });

    test('关闭记住立即清除已记筛选并回默认', () async {
      await saveListFilterPrefs(
        _scopeA,
        prefs: const ListFilterPrefs(
          remember: true,
          filter: kShoppingFilterDone,
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(_keyA), kShoppingFilterDone);

      expect(
        await saveListFilterPrefs(
          _scopeA,
          prefs: const ListFilterPrefs(
            remember: false,
            filter: kShoppingFilterPending,
          ),
        ),
        isTrue,
      );
      expect(prefs.getString(_keyA), isNull);
      expect(prefs.getKeys(), isEmpty);
      expect(await loadListFilterPrefs(_scopeA), ListFilterPrefs.defaults);
    });
  });

  group('FamilyHubPage 购物筛选记忆', () {
    testWidgets('默认关；开启后重建页面仍保留；关闭立即清 key 并显示全部', (tester) async {
      _useTallView(tester);
      final state = _hubState(_identityA);
      expect(featureScopeIdOf(state), _scopeA);
      await _pumpHub(tester, state, const ValueKey('hub-first'));

      expect(_filterSelected(tester, kShoppingFilterAll), isTrue);
      expect(_rememberSwitch(tester).value, isFalse);
      expect(_rememberSwitch(tester).onChanged, isNotNull);
      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);

      await _tapKey(tester, 'family-hub-shopping-filter-pending');
      expect(_filterSelected(tester, kShoppingFilterPending), isTrue);
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsNothing);
      // 默认不记住：切换筛选本身不落盘。
      expect(prefs.getKeys(), isEmpty);

      await _tapKey(tester, 'family-hub-shopping-filter-remember');
      expect(_rememberSwitch(tester).value, isTrue);
      expect(prefs.getString(_keyA), kShoppingFilterPending);
      expect(prefs.getKeys(), <String>{_keyA});
      expect(prefs.getString(_keyA), isNot(contains('牛奶')));

      // 关闭当前页面后换新 State 重开，仍从本机恢复同一账号的筛选。
      final reopened = _hubState(_identityA);
      await _pumpHub(tester, reopened, const ValueKey('hub-reopened'));
      expect(_filterSelected(tester, kShoppingFilterPending), isTrue);
      expect(_rememberSwitch(tester).value, isTrue);
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsNothing);

      // 关闭记住：立即清 key、回默认“全部”，并重新显示所有购物项。
      await _tapKey(tester, 'family-hub-shopping-filter-remember');
      expect(_rememberSwitch(tester).value, isFalse);
      expect(_filterSelected(tester, kShoppingFilterAll), isTrue);
      expect(prefs.getString(_keyA), isNull);
      expect(prefs.getKeys(), isEmpty);
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsOneWidget);
      expect(await loadListFilterPrefs(_scopeA), ListFilterPrefs.defaults);
    });

    testWidgets('同 State 切换账号重新加载不串号；未确认时不泄露旧值且禁用记住', (tester) async {
      _useTallView(tester);
      await saveListFilterPrefs(
        _scopeA,
        prefs: const ListFilterPrefs(
          remember: true,
          filter: kShoppingFilterPending,
        ),
      );
      await saveListFilterPrefs(
        _scopeB,
        prefs: const ListFilterPrefs(
          remember: true,
          filter: kShoppingFilterDone,
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      final state = _hubState(_identityA);
      await _pumpHub(tester, state, const ValueKey('hub-scope'));

      expect(_filterSelected(tester, kShoppingFilterPending), isTrue);
      expect(_rememberSwitch(tester).value, isTrue);
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsNothing);

      // 同一 widget State 内当前确认身份变为 B：重新加载 B 的已记筛选。
      state
        ..confirmedIdentity = _identityB
        ..currentMember = <String, dynamic>{
          'id': 'm2',
          'name': '成员乙',
          'role': 'member',
        }
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(_filterSelected(tester, kShoppingFilterDone), isTrue);
      expect(_rememberSwitch(tester).value, isTrue);
      expect(find.textContaining('牛奶'), findsNothing);
      expect(find.textContaining('鸡蛋'), findsOneWidget);
      expect(prefs.getString(_keyA), kShoppingFilterPending);
      expect(prefs.getString(_keyB), kShoppingFilterDone);

      // 身份未确认：内存筛选回默认、记住开关关闭且禁用，不显示上一账号的已购筛选。
      state
        ..confirmedIdentity = null
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(_filterSelected(tester, kShoppingFilterAll), isTrue);
      expect(_rememberSwitch(tester).value, isFalse);
      expect(_rememberSwitch(tester).onChanged, isNull);
      expect(
        tester
            .widget<Text>(
              find.byKey(
                const ValueKey('family-hub-shopping-filter-remember-hint'),
              ),
            )
            .data,
        contains('确认本人'),
      );
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsOneWidget);
      expect(prefs.getString(_keyA), kShoppingFilterPending);
      expect(prefs.getString(_keyB), kShoppingFilterDone);

      // 未确认时的临时筛选只影响本页内存，不写任何 key。
      await _tapKey(tester, 'family-hub-shopping-filter-pending');
      expect(_filterSelected(tester, kShoppingFilterPending), isTrue);
      expect(_rememberSwitch(tester).value, isFalse);
      expect(prefs.getKeys(), <String>{_keyA, _keyB});
      expect(prefs.getString(_keyA), kShoppingFilterPending);
      expect(prefs.getString(_keyB), kShoppingFilterDone);

      // 重新确认 A 后恢复 A 自己的筛选，不会误用 B 的内存值。
      state
        ..confirmedIdentity = _identityA
        ..currentMember = <String, dynamic>{
          'id': 'm1',
          'name': '测试成员',
          'role': 'member',
        }
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(_filterSelected(tester, kShoppingFilterPending), isTrue);
      expect(_rememberSwitch(tester).value, isTrue);
      expect(find.textContaining('牛奶'), findsOneWidget);
      expect(find.textContaining('鸡蛋'), findsNothing);

      // 同一 key / State 保留但传入新 AppState（身份 B）：didUpdateWidget 也重新加载。
      await _pumpHub(
        tester,
        _hubState(_identityB, memberId: 'm2'),
        const ValueKey('hub-scope'),
      );
      expect(_filterSelected(tester, kShoppingFilterDone), isTrue);
      expect(_rememberSwitch(tester).value, isTrue);
      expect(find.textContaining('牛奶'), findsNothing);
      expect(find.textContaining('鸡蛋'), findsOneWidget);
    });
  });
}
