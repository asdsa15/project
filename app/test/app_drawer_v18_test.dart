// v1.8 全局侧栏 AppDrawer 测试（方案 §2.5E）：
// 头部成员信息 + 同步状态、两个快捷动作、四组生活空间条目、模块开关兼容、
// 底部深浅切换 / 设置切 tab、厨房开关显隐、真实页面导航。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/briefing_detail_page.dart';
import 'package:lifeos_app/pages/global_search_page.dart';
import 'package:lifeos_app/pages/trends_page.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/theme/tokens.dart';
import 'package:lifeos_app/widgets/app_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 简单 Fake：不触网、不写 SharedPreferences，只记录调用并翻转内存字段。
class _FakeDrawerState extends AppState {
  _FakeDrawerState({bool admin = false}) {
    currentMember = <String, dynamic>{
      'id': 'm-1',
      'name': '林晚',
      'role': admin ? 'admin' : 'member',
    };
    region = kChinaRegions.first;
  }

  int syncCalls = 0;
  bool failSync = false;

  @override
  Future<void> syncAll() async {
    syncCalls++;
    if (failSync) throw StateError('offline');
    lastSyncTime = '2026-12-20T21:05:00+08:00';
    notifyListeners();
  }

  @override
  Future<void> setEnableMetricsTracking(bool value) async {
    enableMetricsTracking = value;
    notifyListeners();
  }

  @override
  Future<void> setShowAiDeals(bool value) async {
    showAiDeals = value;
    notifyListeners();
  }

  @override
  Future<void> setShowAdminFamilyLedger(bool value) async {
    showAdminFamilyLedger = value;
    notifyListeners();
  }
}

/// 仿 main.dart 的宿主：主题模式、tab 下标、抽屉开关都在这里维护；
/// 深浅切换用 `buildLifeOsTheme` 真正换肤，设置按钮关抽屉并切到 tab 3。
class _DrawerHost extends StatefulWidget {
  const _DrawerHost({
    required this.state,
    this.flag,
    this.onGlobalSearch,
    this.onUniversalScan,
  });

  final AppState state;
  final KitchenFeatureFlag? flag;
  final VoidCallback? onGlobalSearch;
  final VoidCallback? onUniversalScan;

  @override
  State<_DrawerHost> createState() => _DrawerHostState();
}

class _DrawerHostState extends State<_DrawerHost> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  bool _dark = false;
  int _tab = 0;
  int themeToggles = 0;
  int settingsTaps = 0;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: buildLifeOsTheme(
        brightness: _dark ? Brightness.dark : Brightness.light,
        seed: kSeedColors.first,
      ),
      home: Scaffold(
        key: _scaffoldKey,
        drawer: AppDrawer(
          state: widget.state,
          kitchenFlag: widget.flag,
          onGlobalSearch: widget.onGlobalSearch,
          onUniversalScan: widget.onUniversalScan,
          onToggleTheme: () {
            setState(() {
              _dark = !_dark;
              themeToggles++;
            });
          },
          onOpenSettings: () {
            settingsTaps++;
            _scaffoldKey.currentState?.closeDrawer();
            setState(() => _tab = 3);
          },
        ),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text('tab-$_tab'),
              const SizedBox(height: 8),
              ElevatedButton(
                key: const ValueKey('open_drawer'),
                onPressed: () => _scaffoldKey.currentState?.openDrawer(),
                child: const Text('打开侧栏'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('open_drawer')));
  await tester.pumpAndSettle();
  expect(find.byType(AppDrawer), findsOneWidget);
}

Future<void> _ensureAndTap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

KitchenFeatureFlag _kitchenFlag({bool enabled = true}) {
  return KitchenFeatureFlag(store: MemoryKitchenFlagStore(value: enabled));
}

void main() {
  testWidgets('头部：成员昵称 / 身份徽标 / 地区 / 同步绿点；管理员可见家庭账单开关', (tester) async {
    final state = _FakeDrawerState(admin: true);
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    expect(find.byKey(const ValueKey(AppDrawerIds.header)), findsOneWidget);
    expect(find.text('林晚'), findsOneWidget);
    expect(find.text('管理员'), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_role_badge')), findsOneWidget);
    expect(find.text('当前地区：北京'), findsOneWidget);
    expect(find.byKey(const ValueKey(AppDrawerIds.sync)), findsOneWidget);
    expect(find.textContaining('等待首次同步'), findsOneWidget);

    // 同步成功后头部显示已同步时间。
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.sync)));
    await tester.pumpAndSettle();
    expect(state.syncCalls, 1);
    expect(find.textContaining('已同步 12-20 21:05'), findsOneWidget);
    expect(find.text('全量同步完成'), findsOneWidget);

    // 旧开关文案保持兼容。
    expect(find.text('作息与屏幕监测'), findsOneWidget);
    expect(find.text('简报 AI 动态'), findsOneWidget);
    expect(find.text('整合家庭账单（仅管理员）'), findsOneWidget);
  });

  testWidgets('普通成员：徽标为家庭成员，不显示管理员家庭账单开关', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    expect(find.text('家庭成员'), findsOneWidget);
    expect(find.text('整合家庭账单（仅管理员）'), findsNothing);
    // 未连接成员时头部回退到「未连接」，不崩溃。
    state.currentMember = null;
    state.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('未连接'), findsOneWidget);
  });

  testWidgets('四组生活空间条目与旧入口文案齐全；快捷动作未接线时提示即将开放', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    for (final group in <String>['日程与洞察', '财务与账单', '学习与工作', '家庭与生活', '模块开关']) {
      expect(find.text(group), findsOneWidget, reason: '缺少分组 $group');
    }

    const labels = <String>[
      '全局搜索',
      '万能拍一拍',
      // 日程与洞察
      '本周视图',
      '今日 AI 简报',
      '报告中心',
      'AI 周报与月度洞察',
      '趋势与预算',
      // 财务与账单
      '今日待核对',
      '未来 30 天固定开销',
      '自动记账与规则',
      '自动记账引导',
      '报销与垫付',
      // 学习与工作
      '课表与作业',
      '作业与截止',
      '工作与轮班',
      // 家庭与生活
      '家庭足迹',
      '家庭相册',
      '厨房与菜谱',
      '大件资产与证件',
      '健康与用药',
      '用药与服药打卡',
      // 旧兼容
      '大件资产折旧',
      '立即全量同步',
    ];
    for (final label in labels) {
      expect(find.text(label), findsOneWidget, reason: '缺少条目 $label');
    }

    // 关键 key 存在。
    expect(find.byKey(const ValueKey(AppDrawerIds.globalSearch)), findsOneWidget);
    expect(find.byKey(const ValueKey(AppDrawerIds.universalScan)), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_week_view')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_today_briefing')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_family_album')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_kitchen_recipes')), findsOneWidget);

    // 未提供回调：复用现有全局搜索与万能拍一拍页（不再弹「即将开放」）。
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.globalSearch)));
    await tester.pumpAndSettle();
    expect(find.byType(GlobalSearchPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(GlobalSearchPage))).pop();
    await tester.pumpAndSettle();

    await _openDrawer(tester);
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.universalScan)));
    await tester.pumpAndSettle();
    expect(find.byType(UniversalScanPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(UniversalScanPage))).pop();
    await tester.pumpAndSettle();
    await _openDrawer(tester);

    // 睡眠趋势受模块开关控制：默认关闭不显示。
    expect(state.enableMetricsTracking, isFalse);
    expect(find.text('睡眠 × 屏幕趋势与热力图'), findsNothing);

    // 勾选「作息与屏幕监测」后出现睡眠趋势条目。
    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_switch_metrics')));
    expect(state.enableMetricsTracking, isTrue);
    expect(find.text('睡眠 × 屏幕趋势与热力图'), findsOneWidget);

    // 其余模块开关照常翻转。
    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_switch_ai_deals')));
    expect(state.showAiDeals, isFalse);
  });

  testWidgets('快捷动作已接线时调用回调而不弹占位提示', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    var searchTaps = 0;
    var scanTaps = 0;
    await tester.pumpWidget(_DrawerHost(
      state: state,
      flag: flag,
      onGlobalSearch: () => searchTaps++,
      onUniversalScan: () => scanTaps++,
    ));
    await _openDrawer(tester);

    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.globalSearch)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.universalScan)));
    await tester.pumpAndSettle();
    expect(searchTaps, 1);
    expect(scanTaps, 1);
    expect(find.textContaining('即将开放'), findsNothing);
  });

  testWidgets('立即全量同步 / 头部同步失败时给出提示', (tester) async {
    final state = _FakeDrawerState()..failSync = true;
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.sync)));
    await tester.pumpAndSettle();
    expect(state.syncCalls, 1);
    expect(find.text('同步失败，请稍后重试'), findsOneWidget);

    state.failSync = false;
    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_sync_all')));
    expect(state.syncCalls, 2);
    expect(find.text('全量同步完成'), findsOneWidget);
  });

  testWidgets('底部固定：深浅色切换真正换肤并换文案；设置关抽屉并切到「我的」tab', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    // 底部栏固定可见，不随中部滚动消失。
    expect(find.byKey(const ValueKey(AppDrawerIds.footer)), findsOneWidget);
    expect(find.byKey(const ValueKey(AppDrawerIds.themeToggle)), findsOneWidget);
    expect(find.byKey(const ValueKey(AppDrawerIds.settings)), findsOneWidget);
    expect(find.text('深色模式'), findsOneWidget);

    final hostState = tester.state<_DrawerHostState>(find.byType(_DrawerHost));
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.themeToggle)));
    await tester.pumpAndSettle();
    expect(hostState.themeToggles, 1);
    expect(find.text('浅色模式'), findsOneWidget);
    expect(find.text('深色模式'), findsNothing);
    final theme = Theme.of(tester.element(find.byType(AppDrawer)));
    expect(theme.brightness, Brightness.dark);
    expect(theme.scaffoldBackgroundColor, kBgDark);
    expect((theme.cardTheme.shape! as RoundedRectangleBorder).side.color,
        Colors.white.withValues(alpha: 0.06));

    // 再切回浅色。
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.themeToggle)));
    await tester.pumpAndSettle();
    expect(hostState.themeToggles, 2);
    expect(find.text('深色模式'), findsOneWidget);
    final light = Theme.of(tester.element(find.byType(AppDrawer)));
    expect(light.brightness, Brightness.light);
    expect(light.scaffoldBackgroundColor, kBgWarm);

    // 设置：关闭抽屉并切到 tab 3（「我的」）。
    expect(find.text('tab-0'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey(AppDrawerIds.settings)));
    await tester.pumpAndSettle();
    expect(hostState.settingsTaps, 1);
    expect(find.text('tab-3'), findsOneWidget);
    expect(find.byType(AppDrawer), findsNothing);
  });

  testWidgets('厨房入口受 KitchenFeatureFlag 控制：关闭后隐藏，重新开启后恢复', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);
    expect(find.text('厨房与菜谱'), findsOneWidget);

    await flag.setEnabled(false);
    await tester.pumpAndSettle();
    expect(flag.enabled, isFalse);
    expect(find.text('厨房与菜谱'), findsNothing);
    expect(find.text('家庭相册'), findsOneWidget);

    await flag.setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('厨房与菜谱'), findsOneWidget);
  });

  testWidgets('点击条目：关闭抽屉并 push 到仓库已存在的真实页面', (tester) async {
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_item_today_briefing')));
    expect(tester.takeException(), isNull);
    expect(find.byType(BriefingDetailPage), findsOneWidget);
    expect(find.byType(AppDrawer), findsNothing);

    // 返回后抽屉已关闭，停留在原 tab。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(BriefingDetailPage), findsNothing);
    expect(find.text('tab-0'), findsOneWidget);
  });

  testWidgets('睡眠趋势条目导航到 TrendsPage 的睡眠视图', (tester) async {
    final state = _FakeDrawerState()..enableMetricsTracking = true;
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_item_sleep_trends')));
    expect(tester.takeException(), isNull);
    final page = tester.widget<TrendsPage>(find.byType(TrendsPage));
    expect(page.initialView, TrendsView.sleep);
    expect(page.state, same(state));
  });

  testWidgets('v2.0 搜索：输入即筛 / 无命中提示「没有匹配」/ 清空恢复；新增功能地图、消息中心、编辑首页入口', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _FakeDrawerState();
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    expect(find.byKey(const ValueKey('drawer_search_input')), findsOneWidget);
    expect(find.text('功能地图'), findsOneWidget);
    expect(find.text('消息中心'), findsOneWidget);
    expect(find.text('编辑首页'), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_${AppDrawerIds.featureMap}')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_${AppDrawerIds.messageCenter}')), findsOneWidget);
    expect(find.byKey(const ValueKey('drawer_v18_item_${AppDrawerIds.homePreferences}')), findsOneWidget);

    // 搜索命中：只显示匹配入口，其它入口隐藏。
    await tester.enterText(find.byKey(const ValueKey('drawer_search_input')), '厨房');
    await tester.pumpAndSettle();
    expect(find.text('厨房与菜谱'), findsOneWidget);
    expect(find.text('家庭相册'), findsNothing);
    expect(find.text('本周视图'), findsNothing);
    expect(find.byKey(const ValueKey('drawer_search_empty')), findsNothing);

    // 无命中。
    await tester.enterText(find.byKey(const ValueKey('drawer_search_input')), '不存在的功能xyz');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('drawer_search_empty')), findsOneWidget);
    expect(find.text('没有匹配'), findsOneWidget);
    expect(find.text('厨房与菜谱'), findsNothing);

    // 清空恢复原样。
    await tester.tap(find.byKey(const ValueKey('drawer_search_clear')));
    await tester.pumpAndSettle();
    expect(find.text('没有匹配'), findsNothing);
    expect(find.text('本周视图'), findsOneWidget);
    expect(find.text('厨房与菜谱'), findsOneWidget);

    // 功能地图入口可直达。
    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_item_${AppDrawerIds.featureMap}')));
    expect(tester.takeException(), isNull);
    // 抽屉里的快捷路径仍叫「功能地图」，落地页 v2.3 起统一命名为「全部功能」。
    expect(find.text('全部功能'), findsWidgets);
    expect(find.byKey(const ValueKey('feature_map_current_role')), findsOneWidget);
    // 编辑首页入口存在（不在此处深入测试页面内容）。
    await tester.pageBack();
    await tester.pumpAndSettle();
  });

  testWidgets('v2.0 角色适配：家庭模式下「学习与工作」默认折叠并带提示，点标题可展开；搜索仍可命中', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _FakeDrawerState()..sceneMode = 'family';
    final flag = _kitchenFlag();
    await flag.ensureLoaded();
    addTearDown(state.dispose);
    addTearDown(flag.dispose);
    await tester.pumpWidget(_DrawerHost(state: state, flag: flag));
    await _openDrawer(tester);

    expect(find.textContaining('学习与工作 · 3 项 · 当前模式不常用'), findsOneWidget);
    expect(find.text('课表与作业'), findsNothing);
    // 其它通用分组保持展开。
    expect(find.text('家庭相册'), findsOneWidget);
    expect(find.text('本周视图'), findsOneWidget);

    await _ensureAndTap(tester, find.byKey(const ValueKey('drawer_v18_group_学习与工作')));
    expect(find.text('课表与作业'), findsOneWidget);
    expect(find.text('作业与截止'), findsOneWidget);

    // 折叠状态下搜索仍可命中折叠组内容。
    state.sceneMode = 'elder';
    state.notifyListeners();
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('drawer_search_input')), '轮班');
    await tester.pumpAndSettle();
    expect(find.text('工作与轮班'), findsOneWidget);
  });
}
