import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 挂一个「打开全部功能」按钮，使用真实 [showHomeAllFeaturesSheet] 面板验证厨房入口。
Widget _sheetHost({
  required KitchenFeatureFlag flag,
  required AppState state,
}) {
  return MaterialApp(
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
              onAddMetric: () {},
            ),
            child: const Text('打开全部功能'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _openAllFeatures(WidgetTester tester) async {
  await tester.tap(find.text('打开全部功能'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // ProfilePage 的其它初始化（密钥库、偏好读取）依赖 SharedPreferences mock。
    SharedPreferences.setMockInitialValues({});
  });

  group('KitchenFeatureFlag 单元测试', () {
    test('默认开启：从未写入过时 enabled=true', () async {
      final store = MemoryKitchenFlagStore();
      final flag = KitchenFeatureFlag(store: store);
      expect(flag.enabled, isTrue);
      expect(flag.loaded, isFalse);

      await flag.ensureLoaded();
      expect(flag.enabled, isTrue);
      expect(flag.loaded, isTrue);
      expect(flag.lastError, isNull);
      expect(store.writeCount, 0);
      flag.dispose();
    });

    test('读取已持久化的关闭值，并在首次加载时通知监听者', () async {
      final store = MemoryKitchenFlagStore(value: false);
      final flag = KitchenFeatureFlag(store: store);
      final seen = <bool>[];
      flag.addListener(() => seen.add(flag.enabled));

      await flag.ensureLoaded();
      expect(flag.enabled, isFalse);
      expect(seen, [false]);
      // 重复调用不再重复读取/通知。
      await flag.ensureLoaded();
      await flag.ensureLoaded();
      expect(seen, [false]);
      flag.dispose();
    });

    test('读取已持久化的开启值保持 true 且不产生多余通知', () async {
      final store = MemoryKitchenFlagStore(value: true);
      final flag = KitchenFeatureFlag(store: store);
      var notifications = 0;
      flag.addListener(() => notifications++);

      await flag.ensureLoaded();
      expect(flag.enabled, isTrue);
      expect(flag.loaded, isTrue);
      expect(notifications, 0);
      flag.dispose();
    });

    test('读取异常时回退默认 true、不抛出并记录可读错误', () async {
      final store = MemoryKitchenFlagStore(value: false, failRead: true);
      final flag = KitchenFeatureFlag(store: store);

      await expectLater(flag.ensureLoaded(), completes);
      expect(flag.enabled, isTrue);
      expect(flag.loaded, isTrue);
      expect(flag.lastError, contains('读取厨房显示开关失败'));
      flag.dispose();
    });

    test('写入成功：持久化到 store、通知变化、新实例可读回', () async {
      final store = MemoryKitchenFlagStore();
      final flag = KitchenFeatureFlag(store: store);
      await flag.ensureLoaded();
      final seen = <bool>[];
      flag.addListener(() => seen.add(flag.enabled));

      expect(await flag.setEnabled(false), isTrue);
      expect(flag.enabled, isFalse);
      expect(store.value, isFalse);
      expect(store.writeCount, 1);
      expect(flag.lastError, isNull);
      expect(seen, [false]);

      // 同值重复写入幂等，不重复通知。
      expect(await flag.setEnabled(false), isTrue);
      expect(seen, [false]);

      // 模拟重启：新实例从同一 store 读回关闭状态。
      final restarted = KitchenFeatureFlag(store: store);
      await restarted.ensureLoaded();
      expect(restarted.enabled, isFalse);

      expect(await flag.setEnabled(true), isTrue);
      expect(flag.enabled, isTrue);
      expect(store.value, isTrue);
      expect(seen, [false, true]);
      flag.dispose();
      restarted.dispose();
    });

    test('写入失败：返回 false、恢复默认 true 并记录错误', () async {
      final store = MemoryKitchenFlagStore(failWrite: true);
      final flag = KitchenFeatureFlag(store: store);
      await flag.ensureLoaded();
      final seen = <bool>[];
      flag.addListener(() => seen.add(flag.enabled));

      expect(await flag.setEnabled(false), isFalse);
      expect(flag.enabled, isTrue, reason: '保存失败应回退默认显示，避免出现未持久化的隐藏状态');
      expect(flag.lastError, contains('保存厨房显示开关失败'));
      expect(seen, [false, true]);
      expect(store.value, isNull);
      flag.dispose();
    });

    test('SharedPreferences store：默认 true、写入键 feature_kitchen_enabled 并可读回', () async {
      SharedPreferences.setMockInitialValues({});
      final store = SharedPreferencesKitchenFlagStore();
      expect(await store.read(), isNull);

      final flag = KitchenFeatureFlag(store: store);
      await flag.ensureLoaded();
      expect(flag.enabled, isTrue);

      expect(await flag.setEnabled(false), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('feature_kitchen_enabled'), isFalse);
      expect(await store.read(), isFalse);

      final restarted = KitchenFeatureFlag(
        store: const SharedPreferencesKitchenFlagStore(),
      );
      await restarted.ensureLoaded();
      expect(restarted.enabled, isFalse);
      flag.dispose();
      restarted.dispose();
    });

    test('SharedPreferences 值类型损坏时读取异常回退 true', () async {
      SharedPreferences.setMockInitialValues({
        'feature_kitchen_enabled': 'not-a-bool',
      });
      final flag = KitchenFeatureFlag(
        store: const SharedPreferencesKitchenFlagStore(),
      );
      await expectLater(flag.ensureLoaded(), completes);
      expect(flag.enabled, isTrue);
      expect(flag.lastError, isNotNull);
      flag.dispose();
    });
  });

  group('厨房入口隐藏/恢复（全部功能面板 widget）', () {
    testWidgets('开启显示「家庭厨房」，关闭后入口与搜索均隐藏且其它入口保留，重新开启恢复', (tester) async {
      final store = MemoryKitchenFlagStore(value: true);
      final flag = KitchenFeatureFlag(store: store);
      final state = AppState();

      await tester.pumpWidget(_sheetHost(flag: flag, state: state));
      await _openAllFeatures(tester);

      expect(find.text('全部功能'), findsOneWidget);
      expect(find.text('家庭厨房'), findsOneWidget);
      expect(find.text('家庭协作'), findsOneWidget);
      expect(find.text('家庭相册'), findsOneWidget);
      expect(find.text('家庭空间'), findsOneWidget);

      // 在同一面板未关闭的情况下关闭开关：立即隐藏，无需重启或重开面板。
      expect(await flag.setEnabled(false), isTrue);
      await tester.pumpAndSettle();
      expect(flag.enabled, isFalse);
      expect(find.text('家庭厨房'), findsNothing);
      // 其它家庭入口与分组仍在，不产生整组消失/索引错位。
      expect(find.text('家庭协作'), findsOneWidget);
      expect(find.text('家庭相册'), findsOneWidget);
      expect(find.text('家庭空间'), findsOneWidget);
      expect(find.text('家庭'), findsWidgets);

      // 搜索「厨房」也不应再出现厨房入口。
      await tester.enterText(find.byType(TextField), '厨房');
      await tester.pumpAndSettle();
      expect(find.text('家庭厨房'), findsNothing);
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();

      // 重新开启：入口立即恢复。
      expect(await flag.setEnabled(true), isTrue);
      await tester.pumpAndSettle();
      expect(flag.enabled, isTrue);
      expect(find.text('家庭厨房'), findsOneWidget);
      expect(find.text('家庭协作'), findsOneWidget);
      expect(find.text('家庭相册'), findsOneWidget);
      flag.dispose();
    });

    testWidgets('持久化为关闭时，面板首次打开即不显示厨房入口', (tester) async {
      final store = MemoryKitchenFlagStore(value: false);
      final flag = KitchenFeatureFlag(store: store);
      final state = AppState();

      await tester.pumpWidget(_sheetHost(flag: flag, state: state));
      await _openAllFeatures(tester);

      expect(flag.loaded, isTrue);
      expect(flag.enabled, isFalse);
      expect(find.text('家庭厨房'), findsNothing);
      // 其余分组入口不受影响。
      expect(find.text('家庭协作'), findsOneWidget);
      expect(find.text('家庭空间'), findsOneWidget);
      expect(find.text('家庭相册'), findsOneWidget);
      expect(find.text('足迹地图'), findsOneWidget);
      expect(find.text('回收站'), findsOneWidget);
      flag.dispose();
    });
  });

  group('我的页「显示厨房」开关（ProfilePage widget）', () {
    testWidgets('默认开启；标题/副标题正确；切换立即生效、持久化、SnackBar 反馈且不删除厨房数据', (tester) async {
      final store = MemoryKitchenFlagStore();
      final flag = KitchenFeatureFlag(store: store);
      final state = AppState();
      state.pantryItems = [
        {'id': 'pantry-1', 'name': '牛奶', 'quantity': 2},
      ];

      await tester.pumpWidget(
        MaterialApp(home: ProfilePage(state: state, kitchenFlag: flag)),
      );
      await tester.pumpAndSettle();

      // v1.8：「显示厨房」开关移入「我的 › 家庭共享与隐私」二级页。
      final privacyRow = find.byKey(const ValueKey('profile_v18_privacy_row'));
      await tester.ensureVisible(privacyRow);
      await tester.pumpAndSettle();
      await tester.tap(privacyRow);
      await tester.pumpAndSettle();

      final switchFinder = find.byKey(
        const ValueKey('profile_kitchen_feature_switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(switchFinder, findsOneWidget);
      expect(find.text('显示厨房'), findsOneWidget);
      expect(
        find.text('关闭后隐藏厨房入口，数据与库存不会被删除，可随时重新开启'),
        findsOneWidget,
      );
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);

      // 关闭：立即生效并持久化。
      await tester.tap(switchFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(flag.enabled, isFalse);
      expect(store.value, isFalse);
      expect(tester.widget<SwitchListTile>(switchFinder).value, isFalse);
      expect(find.textContaining('已隐藏厨房入口，厨房数据与库存不会被删除'), findsOneWidget);
      // 仅隐藏 UI：内存中的厨房库存原样保留。
      expect(state.pantryItems, hasLength(1));
      expect(state.pantryItems.first['name'], '牛奶');
      // 等第一条 SnackBar 自动消失，避免第二条排队导致断言时机不确定。
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);

      // 开启：立即恢复并持久化。
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(flag.enabled, isTrue);
      expect(store.value, isTrue);
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);
      expect(find.textContaining('已重新显示厨房入口'), findsOneWidget);
      expect(state.pantryItems, hasLength(1));
      flag.dispose();
    });

    testWidgets('写失败时回退默认显示并给出可读提示', (tester) async {
      final store = MemoryKitchenFlagStore(failWrite: true);
      final flag = KitchenFeatureFlag(store: store);
      final state = AppState();

      await tester.pumpWidget(
        MaterialApp(home: ProfilePage(state: state, kitchenFlag: flag)),
      );
      await tester.pumpAndSettle();

      // v1.8：「显示厨房」开关移入「我的 › 家庭共享与隐私」二级页。
      final privacyRow = find.byKey(const ValueKey('profile_v18_privacy_row'));
      await tester.ensureVisible(privacyRow);
      await tester.pumpAndSettle();
      await tester.tap(privacyRow);
      await tester.pumpAndSettle();

      final switchFinder = find.byKey(
        const ValueKey('profile_kitchen_feature_switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      await tester.tap(switchFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(flag.enabled, isTrue);
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);
      expect(find.textContaining('设置保存失败，已恢复默认显示厨房'), findsOneWidget);
      await tester.pumpAndSettle();
      flag.dispose();
    });
  });
}
