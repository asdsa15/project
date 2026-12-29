// v2.0 功能可见性 / 模式适配 / 功能地图回归测试（方案 §4.5.7 A/B/C）：
//  - 功能目录元数据覆盖（适用角色 + 前置条件 + 扩展点）；
//  - 「全部功能」面板：按角色折叠 / 显示全部 / 点标题展开 / 搜索命中折叠组 / 角色切换；
//  - 频率晋升：≥3 次进入「常用」区；点击入口累计使用次数；
//  - 功能地图：当前角色展示、角色筛选、搜索、一键切换模式、一键开启健康数据 / 厨房显示。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/feature_map_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:lifeos_app/utils/feature_catalog.dart';
import 'package:lifeos_app/utils/feature_directory.dart';
import 'package:lifeos_app/utils/feature_usage_scope.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _sheetHost(AppState state, {KitchenFeatureFlag? flag}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: Scaffold(
      body: Builder(
        builder: (ctx) => Center(
          child: ElevatedButton(
            onPressed: () => showHomeAllFeaturesSheet(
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
              kitchenFlag: flag,
            ),
            child: const Text('打开全部功能'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _openSheet(WidgetTester tester, AppState state, {KitchenFeatureFlag? flag}) async {
  tester.view.physicalSize = const Size(390, 1400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const SizedBox());
  await tester.pumpAndSettle();
  await tester.pumpWidget(_sheetHost(state, flag: flag));
  await tester.tap(find.text('打开全部功能'));
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('354dp 个人分组每行四项，长按看条件，搜索返回原组', (tester) async {
    await _openSheet(tester, AppState()..sceneMode = 'personal');
    tester.view.physicalSize = const Size(354, 792);
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.byKey(const ValueKey('all_features_tab_个人')));
    final familyTab = find.byKey(const ValueKey('all_features_tab_家庭'));
    final tabY = tester.getCenter(familyTab).dy;
    await tester.tap(familyTab);
    await tester.pumpAndSettle();
    expect(tester.getCenter(familyTab).dy, tabY, reason: '短分组不能让导航向下跳动');
    await tester.tap(find.byKey(const ValueKey('all_features_tab_个人')));
    await tester.pumpAndSettle();
    final entries = find.byWidgetPredicate((w) =>
        w.key is ValueKey<String> && (w.key as ValueKey<String>).value.startsWith('feature_dir_item_'));
    expect(entries.evaluate().length, greaterThanOrEqualTo(8));
    final first = tester.getTopLeft(entries.first);
    expect(tester.getTopLeft(entries.at(3)).dy, first.dy);
    expect(tester.getTopLeft(entries.at(4)).dy, greaterThan(first.dy));
    expect(entries.hitTestable().evaluate().length, greaterThanOrEqualTo(8));
    await tester.longPress(entries.first);
    await tester.pumpAndSettle();
    expect(find.textContaining('适用：'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('feature_directory_search'));
    await tester.enterText(search, 'AI');
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.byTooltip('清空搜索'));
    expect(find.byKey(const ValueKey('all_features_group_家庭')), findsNothing);
    expect(find.byKey(const ValueKey('all_features_group_个人')), findsOneWidget);
    await _tapVisible(tester, find.byKey(const ValueKey('feature_layout_toggle')));
    expect(find.textContaining('适用：'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp 大字目录与键盘状态下仍可切组并滚到底', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: MediaQuery(
      data: const MediaQueryData(size: Size(320,640), viewInsets: EdgeInsets.only(bottom: 232), textScaler: TextScaler.linear(1.6)),
      child: FeatureDirectoryPage(state: AppState(), initialSection: FeatureDirectorySections.personal),
    )));
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.byKey(const ValueKey('all_features_tab_管理')));
    expect(find.byKey(const ValueKey('all_features_group_个人')), findsNothing);
    final last = find.byKey(const ValueKey('feature_dir_open_recycle_bin'));
    expect(last, findsOneWidget);
    await tester.ensureVisible(last);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '音乐');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_dir_item_music_library')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('功能目录：覆盖既有入口，带适用角色与前置条件，并保留生活规划扩展点', () {
    for (final label in const <String>[
      '作业助手',
      '我的排班',
      '任务交接',
      '对账',
      '固定支出',
      '本周视图',
      '首页偏好',
      '家庭聊天',
      '自动记账健康',
      '健康趋势',
      '价格追踪',
      '纪念日',
      'AI 报告',
      '记账规则',
      '家庭用药',
      '资产折旧',
      '足迹地图',
      '记一笔',
      '回收站',
      '日历订阅',
      '功能地图',
      '消息中心',
      '生活规划',
    ]) {
      expect(FeatureCatalog.byLabel(label), isNotNull, reason: '功能目录缺少 $label');
    }

    final homework = FeatureCatalog.byLabel('作业助手')!;
    expect(homework.appliesTo(FeatureRoles.student), isTrue);
    expect(homework.appliesTo(FeatureRoles.work), isFalse);
    expect(homework.targetRole, FeatureRoles.student);
    expect(homework.requirement, isNotEmpty);

    final health = FeatureCatalog.byLabel('健康趋势')!;
    expect(health.requiresMetrics, isTrue);
    expect(health.requirement, contains('健康数据'));

    final kitchen = FeatureCatalog.byLabel('家庭厨房')!;
    expect(kitchen.requiresKitchen, isTrue);
    expect(kitchen.requirement, contains('厨房'));

    final lifePlan = FeatureCatalog.byLabel('生活规划')!;
    expect(lifePlan.comingSoon, isFalse);
    expect(lifePlan.requirement, isNotEmpty);
    expect(lifePlan.keywords, contains('五险一金'));
    expect(lifePlan.keywords, contains('账单导入'));

    // 角色 → sceneMode 归一。
    expect(featureRoleOfScene('student'), FeatureRoles.student);
    expect(featureRoleOfScene('standard'), FeatureRoles.personal);
    expect(featureRoleOfScene('elder'), FeatureRoles.elder);
    expect(featureRoleOfScene(''), FeatureRoles.personal);

    // 频率晋升常量。
    expect(kFeatureUsageCountsPrefsKey, 'feature_usage_counts_v1');
    expect(FeatureCatalog.forRole(FeatureRoles.student).any((i) => i.label == '作业助手'), isTrue);
    expect(FeatureCatalog.forRole(FeatureRoles.family).any((i) => i.label == '作业助手'), isFalse);
  });

  testWidgets('全部功能面板（v2.3 目录）：个人/家庭/学习与工作/管理 四组；默认只列当前角色，显示全部与搜索可跨角色直达', (tester) async {
    // 学生模式：四个分组都在，默认只列学生适用；工作专属的「我的排班」不出现。
    final student = AppState()..sceneMode = 'student';
    await _openSheet(tester, student);
    expect(find.byKey(const ValueKey('all_features_current_role')), findsOneWidget);
    expect(find.text('当前模式：学生模式'), findsOneWidget);
    for (final section in FeatureDirectorySections.order) {
      expect(
        find.byKey(ValueKey('all_features_group_$section')),
        findsOneWidget,
        reason: '目录应有「$section」分组',
      );
    }
    expect(find.byKey(const ValueKey('feature_dir_item_homework_helper')), findsOneWidget);
    expect(find.text('作业助手'), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_dir_item_work_shift')), findsNothing,
        reason: '学生模式默认不列工作专属的排班');
    expect(find.text('我的排班'), findsNothing);

    // 「显示全部」：列出其它角色的功能，并标明「需切换模式」（切换要本人确认，这里不代切）。
    await _tapVisible(tester, find.byKey(const ValueKey('all_features_show_all')));
    expect(find.byKey(const ValueKey('feature_dir_item_work_shift')), findsOneWidget);
    expect(find.text('我的排班'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('feature_dir_item_work_shift')),
        matching: find.text('需切换模式'),
      ),
      findsOneWidget,
    );
    // 再点一次恢复「只看当前角色」。
    await _tapVisible(tester, find.byKey(const ValueKey('all_features_show_all')));
    expect(find.byKey(const ValueKey('feature_dir_item_work_shift')), findsNothing);

    // 家庭模式：学习/工作专属默认都不出现，通用功能仍在，分组结构不变。
    final family = AppState()..sceneMode = 'family';
    await _openSheet(tester, family);
    expect(find.text('当前模式：家庭模式'), findsOneWidget);
    expect(find.text('作业助手'), findsNothing);
    expect(find.text('我的排班'), findsNothing);
    expect(find.byKey(const ValueKey('all_features_group_学习与工作')), findsOneWidget);
    expect(find.text('回收站'), findsOneWidget);

    // 搜索不受当前角色限制：「作业」可命中学生专属功能并展示用途与条件。
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '作业');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_dir_item_homework_helper')), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_dir_condition_homework_helper')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '');
    await tester.pumpAndSettle();
    expect(find.text('作业助手'), findsNothing);

    // 搜不到时给出提示；清空后恢复目录。
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '不存在xyz');
    await tester.pumpAndSettle();
    expect(find.textContaining('没有找到'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '');
    await tester.pumpAndSettle();
    expect(find.text('作业助手'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('频率晋升（v2.3 H5）：按账号作用域累计，≥3 次进入「常用」区；点击入口继续累计', (tester) async {
    // 归属：服务器 127.0.0.1:9 + 实例 srv-1 + 成员 m1。旧版全局计数（按中文 label）
    // 无法确定归属，不再读取；只认带作用域的稳定 key。
    final scopeId = AccountScope.scopeKeyFor(
      serverUrl: 'http://127.0.0.1:9',
      memberId: 'm1',
      instanceId: 'srv-1',
    );
    final usageKey = featureUsagePrefsKey(scopeId)!;
    SharedPreferences.setMockInitialValues(<String, Object>{
      usageKey: <String>['recycle_bin=3', 'calendar_subscribe=2', 'settings=1'],
      kLegacyUsageCountsPrefsKey: jsonEncode(<String, int>{'回收站': 9, '设置': 9}),
    });
    final state = AppState()
      ..sceneMode = 'student'
      ..confirmedIdentity = const ConfirmedIdentity(
        baseUrl: 'http://127.0.0.1:9',
        memberId: 'm1',
        instanceId: 'srv-1',
      )
      ..currentMember = <String, dynamic>{'id': 'm1', 'name': '小满', 'role': 'member'};
    expect(featureScopeIdOf(state), scopeId);
    final flag = KitchenFeatureFlag(store: MemoryKitchenFlagStore(value: true));
    addTearDown(flag.dispose);
    await _openSheet(tester, state, flag: flag);

    await _tapVisible(tester, find.byKey(const ValueKey('directory_shortcuts')));
    final frequent = find.byKey(const ValueKey('all_features_frequent'));
    expect(frequent, findsOneWidget);
    expect(
      find.descendant(of: frequent, matching: find.byKey(const ValueKey('feature_recent_recycle_bin'))),
      findsOneWidget,
      reason: '用过 3 次的入口应进入「常用」区',
    );
    expect(
      find.descendant(of: frequent, matching: find.byKey(const ValueKey('feature_recent_settings'))),
      findsNothing,
      reason: '只用过 1 次不应进入「常用」区',
    );

    // 点击「日历订阅」（已用 2 次）的入口 → 累计到 3 次并照常打开对应页面。
    await tester.enterText(find.byKey(const ValueKey('feature_directory_search')), '日历订阅');
    await tester.pumpAndSettle();
    final open = find.byKey(const ValueKey('feature_dir_open_calendar_subscribe'));
    await tester.ensureVisible(open);
    await tester.pumpAndSettle();
    await tester.tap(open);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);
    final counts = await loadScopedFeatureUsageCounts(scopeId);
    expect(counts['calendar_subscribe'], 3);
    expect(counts['recycle_bin'], 3);
    expect(counts['settings'], 1);
  });

  testWidgets('功能地图：展示当前角色 / 角色筛选 / 搜索 / 一键切换模式', (tester) async {
    tester.view.physicalSize = const Size(420, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = AppState()..sceneMode = 'work';
    final flag = KitchenFeatureFlag(store: MemoryKitchenFlagStore(value: true));
    addTearDown(flag.dispose);
    await flag.ensureLoaded();

    await tester.pumpWidget(MaterialApp(
      home: FeatureMapPage(state: state, kitchenFlag: flag),
    ));
    await tester.pumpAndSettle();
    // v2.3 H3：功能地图统一命名为「全部功能」，角色/开启条件能力与 feature_map_* key 保持不变。
    expect(find.text('全部功能'), findsWidgets);
    expect(find.byKey(const ValueKey('feature_map_current_role')), findsOneWidget);
    expect(find.text('当前模式：工作模式'), findsOneWidget);

    // 工作模式下「作业助手」不适用 → 显示切换按钮，点按确认后切换为学生模式并显示「打开」。
    final enableHomework = find.byKey(const ValueKey('feature_map_enable_homework_helper'));
    await tester.ensureVisible(enableHomework);
    await tester.pumpAndSettle();
    expect(enableHomework, findsOneWidget);
    expect(find.descendant(of: enableHomework, matching: find.text('切换到学生模式')), findsOneWidget);
    await tester.tap(enableHomework);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_map_switch_confirm')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('feature_map_switch_ok')));
    await tester.pumpAndSettle();
    expect(state.sceneMode, 'student');
    expect(find.text('当前模式：学生模式'), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_map_open_homework_helper')), findsOneWidget);

    // 角色筛选：只看适用学生的条目（轮班专属的「我的排班」不出现）。
    await tester.ensureVisible(find.byKey(const ValueKey('feature_map_filter_student')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('feature_map_filter_student')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_map_item_homework_helper')), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_map_item_work_shift')), findsNothing);
    expect(find.byKey(const ValueKey('feature_map_item_travel_map')), findsOneWidget);

    // 搜索。
    await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '课表');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_map_item_schedule_all')), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_map_item_homework_helper')), findsNothing);

    // 清空搜索 + 通用筛选：显示所有通用功能（含生活规划入口），不显示学生专属。
    await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '');
    await tester.ensureVisible(find.byKey(const ValueKey('feature_map_filter_common')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('feature_map_filter_common')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature_map_item_travel_map')), findsOneWidget);
    expect(find.byKey(const ValueKey('feature_map_item_homework_helper')), findsNothing);
    expect(find.byKey(const ValueKey('feature_map_item_life_plan')), findsOneWidget);
    expect(find.text('即将上线'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('功能地图：一键开启健康数据与厨房显示', (tester) async {
    tester.view.physicalSize = const Size(420, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = AppState()..sceneMode = 'student';
    expect(state.enableMetricsTracking, isFalse);
    final flag = KitchenFeatureFlag(store: MemoryKitchenFlagStore(value: false));
    addTearDown(flag.dispose);
    await flag.ensureLoaded();
    expect(flag.enabled, isFalse);

    await tester.pumpWidget(MaterialApp(
      home: FeatureMapPage(state: state, kitchenFlag: flag),
    ));
    await tester.pumpAndSettle();

    // 搜索「作息」→ 录入作息需要健康数据 → 一键开启。
    await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '作息');
    await tester.pumpAndSettle();
    final enableMetrics = find.byKey(const ValueKey('feature_map_enable_add_metric'));
    await tester.ensureVisible(enableMetrics);
    await tester.pumpAndSettle();
    expect(find.descendant(of: enableMetrics, matching: find.text('开启健康数据')), findsOneWidget);
    await tester.tap(enableMetrics);
    await tester.pumpAndSettle();
    expect(state.enableMetricsTracking, isTrue);
    expect(find.byKey(const ValueKey('feature_map_open_add_metric')), findsOneWidget);

    // 搜索「厨房」→ 家庭厨房需要厨房显示 → 一键开启。
    await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '厨房');
    await tester.pumpAndSettle();
    final enableKitchen = find.byKey(const ValueKey('feature_map_enable_family_kitchen'));
    await tester.ensureVisible(enableKitchen);
    await tester.pumpAndSettle();
    expect(find.descendant(of: enableKitchen, matching: find.text('开启厨房显示')), findsOneWidget);
    await tester.tap(enableKitchen);
    await tester.pumpAndSettle();
    expect(flag.enabled, isTrue);
    expect(find.byKey(const ValueKey('feature_map_open_family_kitchen')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
