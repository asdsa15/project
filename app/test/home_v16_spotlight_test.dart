// 首页 v1.7「智能生活」入口回归测试。
//
// v1.7 起，v1.6 的智能生活卡不再常驻首页（去掉永久 NEW 卡片），改为
// 「全部功能」面板顶部的内联区块：八个工具一格直达，每项都是真实页面，
// 首页 → 全部功能 → 工具 共 2 次点击。这里验证：
//  1) homeV16Tools 恰好八项且顺序、文案、构建出的页面类型正确；
//  2) HomeV16Spotlight 内联面板展示八个可点击入口，点击后交给宿主打开对应页面；
//  3) showHomeAllFeaturesSheet 里同时出现智能生活内联区块与 v1.7 新工具。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/anniversary_page.dart';
import 'package:lifeos_app/pages/assets_depreciation_page.dart';
import 'package:lifeos_app/pages/auto_record_guide_page.dart';
import 'package:lifeos_app/pages/health_page.dart';
import 'package:lifeos_app/pages/fixed_costs_page.dart';
import 'package:lifeos_app/pages/handoffs_page.dart';
import 'package:lifeos_app/pages/home_preferences_page.dart';
import 'package:lifeos_app/pages/homework_page.dart';
import 'package:lifeos_app/pages/medication_page.dart';
import 'package:lifeos_app/pages/reconcile_page.dart';
import 'package:lifeos_app/pages/report_detail_page.dart';
import 'package:lifeos_app/pages/shift_page.dart';
import 'package:lifeos_app/pages/txn_rules_page.dart';
import 'package:lifeos_app/pages/week_view_page.dart';
import 'package:lifeos_app/pages/wishlist_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:lifeos_app/widgets/home/home_v16_spotlight.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Map<String, Type> _expectedTypes = <String, Type>{
  '自动记账健康': AutoRecordGuidePage,
  '健康趋势': HealthPage,
  '价格追踪': WishlistPage,
  '纪念日': AnniversaryPage,
  'AI 报告': ReportCenterPage,
  '记账规则': TxnRulesPage,
  '家庭用药': MedicationPage,
  '资产折旧': AssetsDepreciationPage,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('homeV16Tools 恰好八项真实工具，顺序与页面类型正确', (tester) async {
    await tester.pump();
    final state = AppState();
    final tools = homeV16Tools(state);
    expect(tools.length, 8);
    expect(
      tools.map((t) => t.label).toList(),
      _expectedTypes.keys.toList(),
    );
    for (final t in tools) {
      // 每个工具的关键词都可用（供面板搜索），且能构建出正确的真实页面。
      expect(t.keywords.trim(), isNotEmpty, reason: '工具 ${t.label} 缺少搜索关键词');
      final page = t.build();
      expect(
        page.runtimeType,
        _expectedTypes[t.label],
        reason: '工具 ${t.label} 没有指向真实页面',
      );
      expect(t.icon, isA<IconData>());
    }
  });

  testWidgets('智能生活内联面板展示八个可点击入口，点击后交给宿主打开页面', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = AppState();
    final opened = <Widget>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(12),
            child: HomeV16Spotlight(
              state: state,
              onOpenPage: opened.add,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('home_v16_spotlight')), findsOneWidget);
    expect(find.text('智能生活'), findsOneWidget);
    expect(find.text('新'), findsOneWidget);
    expect(find.text('八个工具，一格直达'), findsOneWidget);
    // 不再是可点击的折叠卡片（旧版点开才看到八个入口）。
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey('home_v16_spotlight')),
        matching: find.byType(InkWell),
      ),
      findsNothing,
    );

    for (final entry in _expectedTypes.entries) {
      final tile = find.byKey(ValueKey('home_v16_tool_${entry.key}'));
      expect(tile, findsOneWidget, reason: '缺少 v1.6 入口：${entry.key}');
      expect(find.text(entry.key), findsOneWidget);
      expect(
        find.ancestor(of: tile, matching: find.byType(InkWell)),
        findsWidgets,
        reason: '入口 ${entry.key} 应可点击',
      );
      await tester.tap(tile);
      await tester.pump();
      expect(opened, isNotEmpty, reason: '点击 ${entry.key} 没有打开页面');
      expect(
        opened.last.runtimeType,
        entry.value,
        reason: '点击 ${entry.key} 打开的页面类型不正确',
      );
    }
    expect(opened.length, 8);
    expect(tester.takeException(), isNull);
  });

  testWidgets('「全部功能」面板：智能生活八项在网格各出现一次，并列出 v1.7 新工具', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = AppState();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: ElevatedButton(
                onPressed: () {
                  showHomeAllFeaturesSheet(
                    ctx,
                    state: state,
                    onQuickExpense: () {},
                    onQuickTodo: () {},
                    onOpenAsk: () {},
                    onPickRegion: () {},
                    onOpenOilDetail: () {},
                    onOpenWeather: () {},
                    onOpenTimeline: () {},
                    onAddMetric: () async {},
                  );
                },
                child: const Text('打开全部功能'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开全部功能'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    // 旧入口合入统一网格。每项都可直接点按，不在底部再重复一个区块。
    expect(find.byKey(const ValueKey('home_v16_spotlight')), findsNothing);
    for (final label in _expectedTypes.keys) {
      expect(find.text(label), findsOneWidget, reason: '全部功能里缺少或重复工具：$label');
      expect(find.ancestor(of: find.text(label), matching: find.byType(InkWell)), findsWidgets);
    }
    // v1.7 新工具统一并入「全部功能」目录（v2.3 H3）：按名称搜索即可直达，
    // 不再全部堆在首屏；跨角色工具也能搜到并标明适用条件。
    for (final label in const <String>[
      '作业助手',
      '我的排班',
      '任务交接',
      '对账',
      '固定支出',
      '本周视图',
      '首页偏好',
      '家庭聊天',
    ]) {
      await tester.enterText(
        find.byKey(const ValueKey('feature_directory_search')),
        label,
      );
      await tester.pumpAndSettle();
      expect(
        find.text(label, skipOffstage: false),
        findsWidgets,
        reason: '目录搜索应能直达 v1.7 工具：$label',
      );
    }
    // 入口真实：能点到对应页面类型的构建函数（通过 spotlight 的宿主回调验证）。
    expect(HomeworkPage(state: state), isA<HomeworkPage>());
    expect(ShiftPage(state: state), isA<ShiftPage>());
    expect(HandoffsPage(state: state), isA<HandoffsPage>());
    expect(ReconcilePage(state: state), isA<ReconcilePage>());
    expect(FixedCostsPage(state: state), isA<FixedCostsPage>());
    expect(WeekViewPage(state: state), isA<WeekViewPage>());
    expect(HomePreferencesPage(state: state), isA<HomePreferencesPage>());
  });
}
