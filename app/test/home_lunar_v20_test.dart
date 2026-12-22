// v2.0：首页顶栏农历/节气/传统节日摘要。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/lunar_calendar.dart';
import 'package:lifeos_app/utils/solar_terms.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('农历工具在 2026-12-21 返回稳定结果', () {
    final lunar = solarToLunar(DateTime(2026, 12, 21));
    expect(lunar, isNotNull);
    expect(lunar!.label, startsWith('农历'));
    expect(lunar.label, isNotEmpty);
    // 春节当天显示节日名。
    expect(solarToLunar(DateTime(2026, 2, 17))!.festival, '春节');
    expect(cnHolidayOf(DateTime(2026, 2, 17)), '春节');
    expect(solarTermOn(DateTime(2026, 12, 21)), isNull);
    // 2026 冬至为北京时间 12 月 22 日（见 lunar_calendar_test.dart）；21 日应提示距冬至 1 天。
    expect(solarTermOn(DateTime(2026, 12, 22)), '冬至');
    expect(upcomingSolarTermHint(DateTime(2026, 12, 21)), '距「冬至」还有 1 天（2026-12-22）');
  });

  testWidgets('首页顶栏渲染农历摘要且高度受控（v2.3 顶栏含状态胶囊+日期/农历+问候/地区+搜索/扫描，≤220dp）', (tester) async {
    tester.view.physicalSize = const Size(1080, 2700);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(top: 24 * 3);
    tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
    addTearDown(tester.view.reset);
    final state = AppState();
    state.sceneMode = 'personal';
    state.currentMember = {'id': 'm1', 'name': '小明'};
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
      home: Scaffold(
        body: HomeView(
          state: state,
          onPickRegion: () {},
          onQuickExpense: () {},
          onQuickTodo: () {},
          onAddMetric: () async {},
          onRefresh: () async {},
          onOpenSettings: () {},
          onOpenFamily: () {},
          onOpenDrawer: () {},
        ),
        bottomNavigationBar: NavigationBar(
          height: 66,
          selectedIndex: 0,
          destinations: const [
            NavigationDestination(icon: Icon(Icons.today_outlined), label: '今日'),
            NavigationDestination(icon: Icon(Icons.checklist_rounded), label: '行动记账'),
            NavigationDestination(icon: Icon(Icons.family_restroom), label: '家庭'),
            NavigationDestination(icon: Icon(Icons.person_outline), label: '我的'),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final lunar = find.byKey(const ValueKey('home_lunar_date'));
    expect(lunar, findsOneWidget);
    final header = tester.getRect(find.byKey(const ValueKey('home_card_date')));
    // v2.3：顶栏改两行胶囊（菜单/同步状态/全部功能 + 搜索/扫描），不再沿用 v2.0 的「单行 <90dp」合同；
    // 改为受控上限：足够紧凑（≤220dp，与 home_a11y_v23 一致），又不能为 0/塌陷。
    expect(header.height, greaterThan(60));
    expect(header.height, lessThanOrEqualTo(220));
    final lunarText = tester.widget<Text>(
      find.descendant(of: lunar, matching: find.byType(Text)).first,
    );
    expect((lunarText.data ?? '').trim(), isNotEmpty);
  });
}
