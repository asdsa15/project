// v2.1 P1-B §8 D：根部监听收敛测试。
// 根部 MaterialApp 只跟随 AppState.uiRevision（主题色 / 深色 / 字号）重建；
// 普通数据变化不递增 uiRevision，由页面/卡片自己的订阅刷新。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/main.dart';
import 'package:lifeos_app/pages/today_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/app_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 可手动触发一次纯数据 notifyListeners 的测试替身（不递增 uiRevision）。
class _FakeUiState extends AppState {
  int dataNotifies = 0;

  void emitDataChange() {
    dataNotifies++;
    notifyListeners();
  }
}

/// 仿 main.dart 根部：ValueListenableBuilder(uiRevision) → MaterialApp → TodayPage。
/// 用回调统计根部（相当于 MaterialApp 壳）重建次数。
Widget _shellHost(_FakeUiState state, void Function() onRootBuild) {
  return ValueListenableBuilder<int>(
    valueListenable: state.uiRevision,
    builder: (context, _, __) {
      onRootBuild();
      return MaterialApp(
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        themeMode: state.darkMode ? ThemeMode.dark : ThemeMode.light,
        home: Scaffold(
          body: TodayPage(
            state: state,
            onOpenSettings: () {},
            onOpenFamily: () {},
            onOpenDrawer: () {},
          ),
        ),
      );
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppState.uiRevision（单元）', () {
    test('数据变化不递增；主题/深色/字号递增并通知监听者', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = AppState();
      addTearDown(state.dispose);
      var uiEvents = 0;
      state.uiRevision.addListener(() => uiEvents++);

      // 普通功能开关：只 notifyListeners，不触碰全局外观版本号。
      await state.setShowAiDeals(true);
      expect(state.uiRevision.value, 0);
      expect(uiEvents, 0);

      // 仅改学期（字号未变）也不触发根部壳重建。
      await state.saveMemberSettings(
        nextTermStartDate: '2026-09-14',
        nextFontScale: state.fontScale,
      );
      expect(state.uiRevision.value, 0);
      expect(uiEvents, 0);

      // 深色模式：递增并通知。
      await state.setTheme(nextDarkMode: true);
      expect(state.darkMode, isTrue);
      expect(state.uiRevision.value, 1);
      expect(uiEvents, 1);

      // 主题色：递增。
      await state.setTheme(nextThemeKey: 'amber');
      expect(state.themeKey, 'amber');
      expect(state.uiRevision.value, 2);
      expect(uiEvents, 2);

      // 字号：实际变化才递增。
      await state.saveMemberSettings(nextFontScale: 1.2);
      expect(state.fontScale, closeTo(1.2, 0.0001));
      expect(state.uiRevision.value, 3);
      expect(uiEvents, 3);

      // 同值字号不再递增。
      await state.saveMemberSettings(nextFontScale: 1.2);
      expect(state.uiRevision.value, 3);
      expect(uiEvents, 3);
    });

    test('dispose 后 uiRevision 不再通知，且 dispose 不抛异常', () {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = AppState();
      var uiEvents = 0;
      state.uiRevision.addListener(() => uiEvents++);
      expect(state.dispose, returnsNormally);
      expect(uiEvents, 0);
    });
  });

  group('根部监听收敛（Widget）', () {
    testWidgets('纯数据通知不重建根部壳，页面/状态条自己刷新；外观变化才重建根部', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = _FakeUiState();
      addTearDown(state.dispose);
      var rootBuilds = 0;

      await tester.pumpWidget(_shellHost(state, () => rootBuilds++));
      expect(rootBuilds, 1);
      expect(find.byKey(const ValueKey('home_refresh_status_text')), findsNothing);

      // 纯数据变化（同步中）：根部不重建，但 TodayPage 内的状态条通过自己的订阅出现。
      state.isSyncing = true;
      state.emitDataChange();
      await tester.pump();
      expect(state.dataNotifies, 1);
      expect(rootBuilds, 1);
      expect(
        find.byKey(const ValueKey('home_refresh_status_text')),
        findsOneWidget,
      );

      // 同步结束：同样不重建根部，状态条自行消失。
      state.isSyncing = false;
      state.emitDataChange();
      await tester.pump();
      expect(rootBuilds, 1);
      expect(find.byKey(const ValueKey('home_refresh_status_text')), findsNothing);

      // 外观变化（深色模式）：uiRevision 递增 → 根部壳重建并换主题。
      await state.setTheme(nextDarkMode: true);
      await tester.pump();
      expect(rootBuilds, 2);
      final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.themeMode, ThemeMode.dark);
    });

    testWidgets('LifeOsApp：侧栏切换深浅色走 uiRevision 生效', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await tester.pumpWidget(const LifeOsApp());
      await tester.pump();
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.light,
      );

      final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold).first);
      scaffold.openDrawer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(AppDrawer), findsOneWidget);

      final toggle = find.byKey(const ValueKey(AppDrawerIds.themeToggle));
      await tester.ensureVisible(toggle);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(toggle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.dark,
      );

      // 收尾：卸载 App 并排空启动阶段本地库读取的超时计时器，避免测试结束仍挂起 Timer。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    });
  });
}
