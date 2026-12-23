// LifeOS v1.8 全局侧栏 Drawer（方案 §2.5E / DS 2.0）。
//
// 结构：固定头部（成员信息 + 同步状态）→ 两个快捷动作 → 可滚动的生活空间分组
// → 模块开关（兼容 v1.7 测试与入口）→ 固定底部栏（深浅色切换 + 设置）。
//
// 侧栏只负责「导航与回调」：不直接改 main.dart 的 `_index`，也不直接读
// SharedPreferences；所有状态变更都通过注入的回调 / `AppState` 方法完成。

import 'dart:async';

import 'package:flutter/material.dart';

import '../pages/action_page.dart';
import '../pages/admin_console_page.dart';
import '../pages/aa_settlement_page.dart';
import '../pages/assets_depreciation_page.dart';
import '../pages/auto_record_guide_page.dart';
import '../pages/briefing_detail_page.dart';
import '../pages/family_album_page.dart';
import '../pages/family_chat_page.dart';
import '../pages/feature_map_page.dart';
import '../pages/fixed_costs_page.dart';
import '../pages/health_page.dart';
import '../pages/home_preferences_page.dart';
import '../pages/homework_page.dart';
import '../pages/leisure/music_library_page.dart';
import '../pages/leisure/reader_library_page.dart';
import '../pages/settings/appearance_home_settings_page.dart';
import '../pages/settings/privacy_sharing_settings_page.dart';
import '../pages/life_planner/life_planner_page.dart';
import '../pages/kitchen_page.dart';
import '../pages/medication_page.dart';
import '../pages/message_center_page.dart';
import '../pages/reconcile_page.dart';
import '../pages/report_detail_page.dart';
import '../pages/schedule_page.dart';
import '../pages/shift_page.dart';
import '../pages/trends_page.dart';
import '../pages/travel_page.dart';
import '../pages/txn_rules_page.dart';
import '../pages/week_view_page.dart';
import '../pages/weekly_report_detail_page.dart';
import '../services/app_state.dart';
import '../services/kitchen_feature_flag.dart';
import '../theme/template_style.dart';
import '../theme/tokens.dart';
import '../utils/feature_catalog.dart';
import '../utils/home_template_prefs.dart';
import 'home/home_sheets.dart';

/// 侧栏条目 id（同时用作 `ValueKey('drawer_v18_item_<id>')`，便于测试与第二波接线）。
class AppDrawerIds {
  AppDrawerIds._();

  static const String sync = 'drawer_v18_sync';
  static const String globalSearch = 'drawer_v18_global_search';
  static const String universalScan = 'drawer_v18_universal_scan';
  static const String comingSoon = 'drawer_v18_coming_soon';
  static const String themeToggle = 'drawer_v18_theme_toggle';
  static const String settings = 'drawer_v18_settings';
  static const String scroll = 'drawer_v18_scroll';
  static const String header = 'drawer_v18_header';
  static const String footer = 'drawer_v18_footer';

  static const String weekView = 'week_view';
  static const String todayBriefing = 'today_briefing';
  static const String reportCenter = 'report_center';
  static const String weeklyInsight = 'weekly_insight';
  static const String trends = 'trends';
  static const String sleepTrends = 'sleep_trends';
  static const String todayReconcile = 'today_reconcile';
  static const String fixedCosts = 'fixed_costs';
  static const String txnRules = 'txn_rules';
  static const String autoRecordGuide = 'auto_record_guide';
  static const String aaSettlement = 'aa_settlement';
  static const String schedule = 'schedule_homework';
  static const String homework = 'homework';
  static const String shift = 'work_shift';
  static const String travel = 'family_footprints';
  static const String familyAlbum = 'family_album';
  static const String kitchen = 'kitchen_recipes';
  static const String assets = 'assets_depreciation';
  static const String health = 'health_medication';
  static const String medication = 'medication';

  // v2.0 新增入口（§4.5.7 A）
  static const String featureMap = 'feature_map';
  static const String messageCenter = 'message_center';
  static const String homePreferences = 'home_preferences';
  static const String lifePlanner = 'life_plan';
}

/// 侧栏条目描述（分组渲染用）。
class _DrawerEntry {
  const _DrawerEntry({
    required this.id,
    required this.label,
    required this.icon,
    required this.builder,
    this.subtitle,
    this.accent,
  });

  final String id;
  final String label;
  final IconData icon;
  final WidgetBuilder builder;
  final String? subtitle;
  final Color? accent;
}

/// 侧栏分组。
class _DrawerGroup {
  const _DrawerGroup({
    required this.title,
    required this.icon,
    required this.entries,
    this.roles = const <String>[FeatureRoles.all],
  });

  final String title;
  final IconData icon;
  final List<_DrawerEntry> entries;

  /// 适用角色（空或含 'all' 表示所有角色）；当前角色不适用的组默认折叠。
  final List<String> roles;
}

/// LifeOS 全局侧栏。
class AppDrawer extends StatefulWidget {
  const AppDrawer({
    super.key,
    required this.state,
    required this.onOpenSettings,
    required this.onToggleTheme,
    this.onGlobalSearch,
    this.onUniversalScan,
    this.kitchenFlag,
  });

  /// 应用状态（监听其 `ChangeNotifier` 刷新头部与开关）。
  final AppState state;

  /// 「设置」：切到「我的」tab 并关闭抽屉（由 main.dart 实现）。
  final VoidCallback onOpenSettings;

  /// 深浅色一键切换（由 main.dart 调用 `state.setTheme(nextDarkMode: ...)`）。
  final VoidCallback onToggleTheme;

  /// 第二波页面「全局搜索」；未提供时显示「即将开放」。
  final VoidCallback? onGlobalSearch;

  /// 第二波页面「万能拍一拍」；未提供时显示「即将开放」。
  final VoidCallback? onUniversalScan;

  /// 厨房功能开关；缺省使用全局 `KitchenFeatureFlag.instance`。
  final KitchenFeatureFlag? kitchenFlag;

  @override
  State<AppDrawer> createState() => _AppDrawerState();
}

class _AppDrawerState extends State<AppDrawer> {
  KitchenFeatureFlag get _kitchen => widget.kitchenFlag ?? KitchenFeatureFlag.instance;

  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  final Map<String, bool> _expandedOverride = <String, bool>{};

  @override
  void initState() {
    super.initState();
    _kitchen.addListener(_onKitchenChanged);
  }

  @override
  void didUpdateWidget(covariant AppDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldFlag = oldWidget.kitchenFlag ?? KitchenFeatureFlag.instance;
    if (oldFlag != _kitchen) {
      oldFlag.removeListener(_onKitchenChanged);
      _kitchen.addListener(_onKitchenChanged);
    }
  }

  @override
  void dispose() {
    _kitchen.removeListener(_onKitchenChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onKitchenChanged() {
    if (mounted) setState(() {});
  }

  bool _entryMatches(_DrawerEntry entry, String q) {
    final catalog = FeatureCatalog.byLabel(entry.label);
    final hay = '${entry.label} ${entry.subtitle ?? ''} ${catalog?.keywords ?? ''}'.toLowerCase();
    return hay.contains(q);
  }

  // ---------------------------------------------------------------------------
  // 行为
  // ---------------------------------------------------------------------------

  void _showComingSoon(String label) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: const ValueKey(AppDrawerIds.comingSoon),
          content: Text('「$label」即将开放'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _openShortcut(String label, VoidCallback? onTap) {
    if (onTap == null) {
      _showComingSoon(label);
      return;
    }
    onTap();
  }

  Future<void> _sync() async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await widget.state.syncAll();
      if (!mounted || messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('全量同步完成'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 2),
          ),
        );
    } catch (_) {
      if (!mounted || messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('同步失败，请稍后重试'),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: 2),
          ),
        );
    }
  }

  /// 先关抽屉再推入已存在的页面，避免返回时抽屉仍盖在页面上。
  void _pushPage(WidgetBuilder builder) {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.pop();
    navigator.push(MaterialPageRoute<void>(builder: builder));
  }

  // ---------------------------------------------------------------------------
  // 分组数据
  // ---------------------------------------------------------------------------

  List<_DrawerGroup> _buildGroups() {
    final state = widget.state;
    return <_DrawerGroup>[
      _DrawerGroup(
        title: '日程与洞察',
        icon: Icons.wb_sunny_outlined,
        entries: <_DrawerEntry>[
          _DrawerEntry(
            id: AppDrawerIds.weekView,
            label: '本周视图',
            icon: Icons.calendar_view_week_outlined,
            accent: kMist,
            subtitle: '一周安排一屏看完',
            builder: (_) => WeekViewPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.todayBriefing,
            label: '今日 AI 简报',
            icon: Icons.auto_awesome_outlined,
            accent: kMist,
            subtitle: '今天值得关注的几件事',
            builder: (_) => BriefingDetailPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.reportCenter,
            label: '报告中心',
            icon: Icons.folder_open_outlined,
            subtitle: '日 / 周 / 月报告与历史快照',
            builder: (_) => ReportCenterPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.weeklyInsight,
            label: 'AI 周报与月度洞察',
            icon: Icons.insights_outlined,
            subtitle: '时间、金钱与精力的复盘',
            builder: (_) => WeeklyReportDetailPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.trends,
            label: '趋势与预算',
            icon: Icons.show_chart,
            accent: kMist,
            subtitle: '支出结构 · 预算执行 · 结余',
            builder: (_) => TrendsPage(state: state),
          ),
          if (state.enableMetricsTracking)
            _DrawerEntry(
              id: AppDrawerIds.sleepTrends,
              label: '睡眠 × 屏幕趋势与热力图',
              icon: Icons.bedtime_outlined,
              accent: kMist,
              subtitle: '精力恢复与屏幕时间对照',
              builder: (_) => TrendsPage(state: state, initialView: TrendsView.sleep),
            ),
        ],
      ),
      _DrawerGroup(
        title: '财务与账单',
        icon: Icons.account_balance_wallet_outlined,
        entries: <_DrawerEntry>[
          _DrawerEntry(
            id: AppDrawerIds.todayReconcile,
            label: '今日待核对',
            icon: Icons.fact_check_outlined,
            accent: kCoral,
            subtitle: '待确认流水与一键核对',
            builder: (_) => ReconcilePage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.fixedCosts,
            label: '未来 30 天固定开销',
            icon: Icons.event_repeat_outlined,
            subtitle: '提前看到即将到来的账单',
            builder: (_) => FixedCostsPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.txnRules,
            label: '自动记账与规则',
            icon: Icons.rule_folder_outlined,
            subtitle: '记账分类规则与自动入账',
            builder: (_) => TxnRulesPage(),
          ),
          _DrawerEntry(
            id: AppDrawerIds.autoRecordGuide,
            label: '自动记账引导',
            icon: Icons.install_mobile_outlined,
            subtitle: '开启自动记账与权限检查',
            builder: (_) => const AutoRecordGuidePage(),
          ),
          _DrawerEntry(
            id: AppDrawerIds.aaSettlement,
            label: '报销与垫付',
            icon: Icons.receipt_long_outlined,
            accent: kCoral,
            subtitle: 'AA 结算 · 代付与待回收',
            builder: (_) => AaSettlementPage(state: state),
          ),
        ],
      ),
      _DrawerGroup(
        title: '学习与工作',
        icon: Icons.school_outlined,
        roles: const <String>[
          FeatureRoles.student,
          FeatureRoles.work,
          FeatureRoles.shift,
          FeatureRoles.personal,
        ],
        entries: <_DrawerEntry>[
          _DrawerEntry(
            id: AppDrawerIds.schedule,
            label: '课表与作业',
            icon: Icons.calendar_month_outlined,
            accent: kMist,
            subtitle: '课程安排与本周作业',
            builder: (_) => SchedulePage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.homework,
            label: '作业与截止',
            icon: Icons.assignment_outlined,
            subtitle: '按截止时间排列的作业清单',
            builder: (_) => HomeworkPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.shift,
            label: '工作与轮班',
            icon: Icons.badge_outlined,
            subtitle: '班次与工作日历',
            builder: (_) => ShiftPage(state: state),
          ),
        ],
      ),
      _DrawerGroup(
        title: '家庭与生活',
        icon: Icons.home_outlined,
        entries: <_DrawerEntry>[
          _DrawerEntry(
            id: AppDrawerIds.travel,
            label: '家庭足迹',
            icon: Icons.explore_outlined,
            accent: kMist,
            subtitle: '一起去过的地方与即将出发的行程',
            builder: (_) => TravelPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.familyAlbum,
            label: '家庭相册',
            icon: Icons.photo_library_outlined,
            subtitle: '共同留下的照片与回忆',
            builder: (_) => FamilyAlbumPage(state: state),
          ),
          if (_kitchen.enabled)
            _DrawerEntry(
              id: AppDrawerIds.kitchen,
              label: '厨房与菜谱',
              icon: Icons.soup_kitchen_outlined,
              accent: kSage,
              subtitle: '菜谱、库存与今天吃什么',
              builder: (_) => KitchenPage(state: state),
            ),
          _DrawerEntry(
            id: AppDrawerIds.assets,
            label: '大件资产与证件',
            icon: Icons.inventory_2_outlined,
            subtitle: '大件资产折旧 · 重要证件提醒',
            builder: (_) => AssetsDepreciationPage(state: state),
          ),
          // v1.7 旧入口名保留（测试与肌肉记忆兼容），与「大件资产与证件」同一目的地。
          _DrawerEntry(
            id: '${AppDrawerIds.assets}_legacy',
            label: '大件资产折旧',
            icon: Icons.devices_other_outlined,
            subtitle: '${state.assets.length} 件大件 · 日均成本',
            builder: (_) => AssetsDepreciationPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.health,
            label: '健康与用药',
            icon: Icons.favorite_outline,
            accent: kSage,
            subtitle: '身体记录与用药提醒',
            builder: (_) => HealthPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.medication,
            label: '用药与服药打卡',
            icon: Icons.medication_outlined,
            subtitle: '今日用药与服药记录',
            builder: (_) => MedicationPage(state: state),
          ),
        ],
      ),
      _DrawerGroup(
        title: '功能与消息',
        icon: Icons.explore_outlined,
        entries: <_DrawerEntry>[
          _DrawerEntry(
            id: AppDrawerIds.featureMap,
            label: '功能地图',
            icon: Icons.explore_outlined,
            accent: kMist,
            subtitle: '全部功能与所需模式 / 条件',
            builder: (_) => FeatureMapPage(state: state, kitchenFlag: _kitchen),
          ),
          _DrawerEntry(
            id: AppDrawerIds.messageCenter,
            label: '消息中心',
            icon: Icons.notifications_none_rounded,
            subtitle: '公告与维护通知',
            builder: (_) => MessageCenterPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.homePreferences,
            label: '编辑首页',
            icon: Icons.tune_rounded,
            subtitle: '卡片顺序、隐藏与密度',
            builder: (_) => HomePreferencesPage(state: state),
          ),
          _DrawerEntry(
            id: AppDrawerIds.lifePlanner,
            label: '生活规划',
            icon: Icons.event_note_outlined,
            accent: kMist,
            subtitle: '订阅 · 五险一金 · 预算 · 租房 · 账单/行程导入',
            builder: (_) => LifePlannerPage(state: state),
          ),
        ],
      ),
    ];
  }

  // ---------------------------------------------------------------------------
  // 视觉
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    final memberId = (widget.state.currentMember?['id'] ?? '').toString();
    final activeTpl = HomeTemplateStore.instance.effectiveFor(memberId);
    final tplStyle = HomeTemplateStyle.of(activeTpl, dark: isDark);
    final screenW = MediaQuery.sizeOf(context).width;
    final drawerW = (screenW * 0.80).clamp(260.0, 316.0);

    return Drawer(
      width: drawerW,
      backgroundColor: tplStyle.pageBg,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      child: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge(<Listenable>[
            widget.state,
            HomeTemplateStore.instance,
          ]),
          builder: (context, _) {
            final curTpl = HomeTemplateStore.instance.effectiveFor(memberId);
            final style = HomeTemplateStyle.of(curTpl, dark: isDark);
            final rawName =
                (widget.state.currentMember?['name'] ?? '').toString().trim();
            final displayName = rawName.isEmpty ? '本机' : rawName;
            final initial = displayName.characters.first;
            final syncText = widget.state.isSyncing ? '同步中' : '已同步';

            void pushFromDrawer(Widget page) {
              Navigator.of(context).pop();
              Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => page),
              );
            }

            Widget cardRow({
              Key? key,
              required IconData icon,
              required String label,
              String? subtitle,
              bool showDivider = true,
              required VoidCallback onTap,
            }) {
              return InkWell(
                key: key,
                onTap: onTap,
                borderRadius: BorderRadius.circular(12),
                child: Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: <Widget>[
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: Color.lerp(style.cardBg, style.accent, 0.12),
                              borderRadius: BorderRadius.circular(11),
                            ),
                            child: Icon(icon, size: 18, color: style.accent),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: style.ink,
                                  ),
                                ),
                                if (subtitle != null && subtitle.isNotEmpty)
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: style.subInk,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 18,
                            color: style.subInk.withValues(alpha: 0.72),
                          ),
                        ],
                      ),
                    ),
                    if (showDivider)
                      Divider(height: 1, thickness: 1, color: style.hairline),
                  ],
                ),
              );
            }

            Widget groupBox(List<Widget> children) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 3),
                  decoration: BoxDecoration(
                    color: style.cardBg,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Column(children: children),
                );

            return Column(
              key: const ValueKey(AppDrawerIds.header),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 10, 4),
                  child: Row(
                    children: <Widget>[
                      Text(
                        '侧边栏',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: style.ink,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: '全局搜索',
                        onPressed: () {
                          Navigator.of(context).pop();
                          widget.onGlobalSearch?.call();
                        },
                        icon: Icon(Icons.search_rounded, size: 21, color: style.ink),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: Icon(Icons.close_rounded, size: 21, color: style.ink),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    key: const ValueKey(AppDrawerIds.scroll),
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 20),
                    children: <Widget>[
                      // 顶部成员卡 + 主导航分组（对齐导航与发现.png）
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: style.cardBg,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Column(
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Container(
                                  width: 48,
                                  height: 48,
                                  decoration: BoxDecoration(
                                    color: style.accentSoft,
                                    shape: BoxShape.circle,
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    initial,
                                    style: TextStyle(
                                      fontFamily: 'serif',
                                      fontSize: 21,
                                      color: style.accent,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Text(
                                        displayName,
                                        key: const ValueKey('drawer_v18_member_name'),
                                        style: TextStyle(
                                          fontSize: 17,
                                          fontWeight: FontWeight.w700,
                                          color: style.ink,
                                        ),
                                      ),
                                      Text(
                                        '个人空间 · $syncText',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: style.subInk,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: '共享隐私',
                                  onPressed: () => pushFromDrawer(
                                    PrivacySharingSettingsPage(state: widget.state),
                                  ),
                                  icon: Icon(
                                    Icons.lock_outline_rounded,
                                    size: 20,
                                    color: style.ink,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            cardRow(
                              icon: Icons.home_outlined,
                              label: '今日',
                              subtitle: '回到当前模板（${curTpl.label}）',
                              onTap: () => Navigator.of(context).pop(),
                            ),
                            cardRow(
                              key: const ValueKey(AppDrawerIds.globalSearch),
                              icon: Icons.grid_view_rounded,
                              label: '全部功能',
                              subtitle: '按用途分组',
                              onTap: () {
                                Navigator.of(context).pop();
                                openFeatureDirectoryPage(
                                  context,
                                  state: widget.state,
                                  kitchenFlag: _kitchen,
                                );
                              },
                            ),
                            cardRow(
                              icon: Icons.notifications_none_rounded,
                              label: '提醒中心',
                              subtitle: '任务、消息与提醒',
                              showDivider: false,
                              onTap: () => pushFromDrawer(
                                MessageCenterPage(state: widget.state),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Padding(
                        padding: const EdgeInsets.only(left: 4, bottom: 6),
                        child: Text(
                          '最近访问',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: style.ink,
                          ),
                        ),
                      ),
                      groupBox(<Widget>[
                        cardRow(
                          icon: Icons.account_balance_wallet_outlined,
                          label: '记账',
                          onTap: () => pushFromDrawer(
                            ActionPage(state: widget.state, initialTab: 1),
                          ),
                        ),
                        cardRow(
                          icon: Icons.map_outlined,
                          label: '足迹',
                          onTap: () => pushFromDrawer(
                            TravelPage(state: widget.state),
                          ),
                        ),
                        cardRow(
                          icon: Icons.music_note_outlined,
                          label: '本地音乐',
                          showDivider: false,
                          onTap: () => pushFromDrawer(
                            MusicLibraryPage(state: widget.state),
                          ),
                        ),
                      ]),
                      const SizedBox(height: 14),
                      Padding(
                        padding: const EdgeInsets.only(left: 4, bottom: 6),
                        child: Text(
                          '个性化',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: style.ink,
                          ),
                        ),
                      ),
                      groupBox(<Widget>[
                        // 三套模板一键切换胶囊行
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: Row(
                            children: <Widget>[
                              for (final tpl in HomeTemplate.values)
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 2),
                                    child: InkWell(
                                      onTap: () => HomeTemplateStore.instance
                                          .apply(memberId, tpl),
                                      borderRadius: BorderRadius.circular(10),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 7,
                                        ),
                                        decoration: BoxDecoration(
                                          color: curTpl == tpl
                                              ? style.accentSoft
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(10),
                                        ),
                                        alignment: Alignment.center,
                                        child: Text(
                                          tpl.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: curTpl == tpl
                                                ? FontWeight.w700
                                                : FontWeight.w500,
                                            color: curTpl == tpl
                                                ? style.accent
                                                : style.subInk,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Divider(height: 1, thickness: 1, color: style.hairline),
                        cardRow(
                          icon: Icons.tune_rounded,
                          label: '外观与首页',
                          onTap: () => pushFromDrawer(
                            AppearanceHomeSettingsPage(state: widget.state),
                          ),
                        ),
                        cardRow(
                          key: const ValueKey(AppDrawerIds.themeToggle),
                          icon: isDark
                              ? Icons.light_mode_outlined
                              : Icons.dark_mode_outlined,
                          label: isDark ? '切换浅色模式' : '切换深色模式',
                          onTap: widget.onToggleTheme,
                        ),
                        cardRow(
                          key: const ValueKey(AppDrawerIds.settings),
                          icon: Icons.settings_outlined,
                          label: '更多设置',
                          showDivider: false,
                          onTap: widget.onOpenSettings,
                        ),
                      ]),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context, {
    required bool isDark,
    required Color muted,
    required bool isSyncing,
  }) {
    final state = widget.state;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final rawName = (state.currentMember?['name'] ?? '').toString().trim();
    final name = rawName.isEmpty ? '未连接' : rawName;
    final role = (state.currentMember?['role'] ?? 'member').toString().trim();
    final isAdmin = role == 'admin' || state.isAdmin;
    final displayName = name;
    final initial = displayName.characters.first;
    final region = state.region.label;
    final lastSync = state.lastSyncTime;

    return Container(
      margin: const EdgeInsets.fromLTRB(kPadCard, 12, kPadCard, 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(kRadiusHero - 2),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 46,
            height: 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: isDark ? 0.32 : 0.16),
              shape: BoxShape.circle,
            ),
            child: Text(
              initial,
              style: TextStyle(
                color: cs.primary,
                fontSize: 19,
                fontWeight: FontWeight.w700,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  key: const ValueKey('drawer_v18_member_name'),
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: cs.onSurface,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: isAdmin
                            ? cs.primary.withValues(alpha: isDark ? 0.30 : 0.14)
                            : kMist.withValues(alpha: isDark ? 0.30 : 0.16),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isAdmin ? '管理员' : '家庭成员',
                        key: const ValueKey('drawer_v18_role_badge'),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: isAdmin ? cs.primary : (isDark ? const Color(0xFFC3D2E4) : const Color(0xFF5C7591)),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  key: const ValueKey('drawer_v18_region'),
                  children: <Widget>[
                    Icon(Icons.place_outlined, size: 13, color: muted),
                    const SizedBox(width: 3),
                    Flexible(
                      child: Text(
                        '当前地区：$region',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: muted, fontSize: 12, fontWeight: FontWeight.w500),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                InkWell(
                  key: const ValueKey(AppDrawerIds.sync),
                  onTap: isSyncing ? null : _sync,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: isSyncing ? const Color(0xFFD9A441) : kSage,
                            shape: BoxShape.circle,
                            boxShadow: <BoxShadow>[
                              BoxShadow(
                                color: (isSyncing ? const Color(0xFFD9A441) : kSage)
                                    .withValues(alpha: 0.35),
                                blurRadius: 6,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            isSyncing
                                ? '正在同步…'
                                : lastSync == null
                                    ? '等待首次同步 · 点按刷新'
                                    : '已同步 ${_formatSync(lastSync)} · 点按刷新',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: muted,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatSync(Object? t) {
    String two(int n) => n.toString().padLeft(2, '0');
    final parsed = t is DateTime ? t : DateTime.tryParse(t?.toString() ?? '');
    if (parsed == null) {
      final raw = (t ?? '').toString();
      return raw.length > 16 ? raw.substring(0, 16) : raw;
    }
    final local = parsed.toLocal();
    return '${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  Widget _buildQuickActions(BuildContext context, {required Color muted}) {
    final state = widget.state;
    return Row(
      children: <Widget>[
        Expanded(
          child: _QuickAction(
            key: const ValueKey(AppDrawerIds.globalSearch),
            icon: Icons.search_rounded,
            label: '全局搜索',
            hint: '账目 · 日程 · 笔记',
            onTap: () => _openShortcut('全局搜索', widget.onGlobalSearch),
            onSurface: Theme.of(context).colorScheme.onSurface,
            muted: muted,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _QuickAction(
            key: const ValueKey(AppDrawerIds.universalScan),
            icon: Icons.document_scanner_outlined,
            label: '万能拍一拍',
            hint: state.isConfigured ? '拍票据 / 食物 / 证件' : '快捷记录',
            onTap: () => _openShortcut('万能拍一拍', widget.onUniversalScan),
            onSurface: Theme.of(context).colorScheme.onSurface,
            muted: muted,
          ),
        ),
      ],
    );
  }

  /// v1.8.1 §2.4：管理员控制台快捷入口（仅管理员渲染；点按关闭抽屉并进入控制台）。
  Widget _buildAdminConsoleEntry(
    BuildContext context, {
    required Color muted,
    required bool isDark,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.primary.withValues(alpha: isDark ? 0.22 : 0.09),
      borderRadius: BorderRadius.circular(kRadiusControl + 2),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('drawer_admin_console'),
        onTap: () => _pushPage((_) => AdminConsolePage(state: widget.state)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: <Widget>[
              Icon(Icons.admin_panel_settings_outlined, size: 20, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '管理员控制台',
                      style: TextStyle(
                        color: cs.onSurface,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '成员与密钥 · AI 配额 · 数据备份',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: muted, fontSize: 11, height: 1.25),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 18, color: muted.withValues(alpha: 0.55)),
            ],
          ),
        ),
      ),
    );
  }

  /// 顶部搜索框：输入即筛（key `drawer_search_input`），无输入时不影响原侧栏。
  Widget _buildSearchField(
    BuildContext context, {
    required Color muted,
    required bool isDark,
  }) {
    final cs = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(kRadiusControl + 2),
      borderSide: BorderSide(color: kDividerOf(cs)),
    );
    return TextField(
      key: const ValueKey('drawer_search_input'),
      controller: _searchCtrl,
      textInputAction: TextInputAction.search,
      onChanged: (v) => setState(() => _query = v),
      style: TextStyle(fontSize: 13.5, color: cs.onSurface),
      decoration: InputDecoration(
        hintText: '搜索功能',
        hintStyle: TextStyle(fontSize: 13, color: muted.withValues(alpha: 0.8)),
        isDense: true,
        filled: true,
        fillColor: cs.surfaceContainerHigh,
        prefixIcon: Icon(Icons.search_rounded, size: 18, color: muted),
        prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 36),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                key: const ValueKey('drawer_search_clear'),
                tooltip: '清空搜索',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                onPressed: () {
                  _searchCtrl.clear();
                  setState(() => _query = '');
                },
                icon: Icon(Icons.close_rounded, size: 16, color: muted),
              ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: border,
        enabledBorder: border,
        focusedBorder: border.copyWith(borderSide: BorderSide(color: cs.primary, width: 1.3)),
      ),
    );
  }

  /// 渲染一个分组（搜索时仅显示命中条目；当前角色不适用的组默认折叠）。
  List<Widget> _buildGroupSection(
    BuildContext context,
    _DrawerGroup group, {
    required Color muted,
    required String role,
    required String q,
    required bool searching,
  }) {
    final entries = searching
        ? group.entries.where((e) => _entryMatches(e, q)).toList(growable: false)
        : group.entries;
    if (searching && entries.isEmpty) return const <Widget>[];
    final applicable = group.roles.isEmpty ||
        group.roles.contains(FeatureRoles.all) ||
        group.roles.contains(role);
    final expanded = searching || (_expandedOverride[group.title] ?? applicable);
    return <Widget>[
      const SizedBox(height: 14),
      _buildGroupHeader(
        group,
        muted: muted,
        collapsed: !expanded,
        applicable: applicable,
        searching: searching,
        onToggle: searching
            ? null
            : () => setState(() {
                  _expandedOverride[group.title] = !expanded;
                }),
      ),
      const SizedBox(height: 4),
      if (expanded)
        for (final entry in entries) _buildEntryTile(context, entry, muted: muted),
    ];
  }

  Widget _buildGroupHeader(
    _DrawerGroup group, {
    required Color muted,
    required bool collapsed,
    required bool applicable,
    required bool searching,
    VoidCallback? onToggle,
  }) {
    final cs = Theme.of(context).colorScheme;
    String label;
    if (collapsed && !applicable && !searching) {
      label = '${group.title} · ${group.entries.length} 项 · 当前模式不常用';
    } else if (collapsed && !searching) {
      label = '${group.title} · ${group.entries.length} 项';
    } else {
      label = group.title;
    }
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 2),
      child: Row(
        children: <Widget>[
          Icon(group.icon, size: 14, color: muted.withValues(alpha: 0.9)),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: muted,
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
          ),
          if (!searching) ...[
            const SizedBox(width: 6),
            Icon(
              collapsed ? Icons.expand_more_rounded : Icons.expand_less_rounded,
              size: 16,
              color: muted.withValues(alpha: 0.8),
            ),
          ],
          const SizedBox(width: 8),
          Expanded(
            child: Container(
              height: 1,
              color: kDividerOf(cs),
            ),
          ),
        ],
      ),
    );
    return InkWell(
      key: ValueKey('drawer_v18_group_${group.title}'),
      onTap: onToggle,
      borderRadius: BorderRadius.circular(6),
      child: row,
    );
  }

  Widget _buildEntryTile(BuildContext context, _DrawerEntry entry, {required Color muted}) {
    final cs = Theme.of(context).colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    final accent = entry.accent ?? cs.primary;
    return InkWell(
      key: ValueKey('drawer_v18_item_${entry.id}'),
      onTap: () => _pushPage(entry.builder),
      borderRadius: BorderRadius.circular(kRadiusControl),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
        child: Row(
          children: <Widget>[
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: isDark ? 0.22 : 0.13),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(entry.icon, size: 17, color: accent),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Text(
                entry.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: cs.onSurface,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  height: 1.25,
                ),
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: muted.withValues(alpha: 0.55)),
          ],
        ),
      ),
    );
  }

  Widget _buildModuleSwitches(BuildContext context, {required Color muted}) {
    final state = widget.state;
    final cs = Theme.of(context).colorScheme;
    final isDark = cs.brightness == Brightness.dark;
    final labelStyle = TextStyle(
      color: cs.onSurface,
      fontSize: 14,
      fontWeight: FontWeight.w600,
    );
    final subStyle = TextStyle(color: muted, fontSize: 11.5, height: 1.3);

    Widget sw(String key, String title, String subtitle, IconData icon, bool value, ValueChanged<bool> onChanged) {
      return SwitchListTile.adaptive(
        key: ValueKey(key),
        value: value,
        onChanged: onChanged,
        dense: true,
        visualDensity: const VisualDensity(horizontal: -2, vertical: -3),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        secondary: Icon(icon, size: 20, color: muted),
        title: Text(title, style: labelStyle),
        subtitle: Text(subtitle, style: subStyle),
        activeTrackColor: cs.primary,
      );
    }

    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(kRadiusCard - 4),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(6, 8, 4, 4),
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 2, 6, 2),
            child: Row(
              children: <Widget>[
                Icon(Icons.tune_rounded, size: 15, color: muted),
                const SizedBox(width: 6),
                Text(
                  '模块开关',
                  style: TextStyle(
                    color: muted,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                  ),
                ),
                const Spacer(),
                Text(
                  '随时可关',
                  style: TextStyle(color: muted.withValues(alpha: 0.8), fontSize: 11),
                ),
              ],
            ),
          ),
          sw(
            'drawer_v18_switch_metrics',
            '作息与屏幕监测',
            '开启后显示卡片，支持手环/系统采集',
            Icons.monitor_heart_outlined,
            state.enableMetricsTracking,
            (v) => unawaited(state.setEnableMetricsTracking(v)),
          ),
          sw(
            'drawer_v18_switch_ai_deals',
            '简报 AI 动态',
            '关闭后简报不展示 AI 羊毛区',
            Icons.auto_awesome_outlined,
            state.showAiDeals,
            (v) => unawaited(state.setShowAiDeals(v)),
          ),
          if (state.isAdmin)
            sw(
              'drawer_v18_switch_admin_ledger',
              '整合家庭账单（仅管理员）',
              '默认关闭，开启后汇总全家收支',
              Icons.family_restroom_outlined,
              state.showAdminFamilyLedger,
              (v) => unawaited(state.setShowAdminFamilyLedger(v)),
            ),
          ListTile(
            key: const ValueKey('drawer_v18_sync_all'),
            dense: true,
            visualDensity: const VisualDensity(horizontal: -2, vertical: -3),
            contentPadding: const EdgeInsets.symmetric(horizontal: 6),
            leading: Icon(Icons.sync_rounded, size: 20, color: cs.primary),
            title: Text('立即全量同步', style: labelStyle),
            subtitle: Text(
              state.isSyncing
                  ? '正在同步…'
                  : state.lastSyncTime != null
                      ? '上次：${state.lastSyncTime}'
                      : '尚未同步',
              style: subStyle,
            ),
            trailing: Icon(Icons.refresh_rounded, size: 18, color: muted),
            onTap: state.isSyncing ? null : _sync,
          ),
        ],
        ),
      ),
    );
  }

  Widget _buildFooter(BuildContext context, {required bool isDark, required Color muted}) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey(AppDrawerIds.footer),
      padding: const EdgeInsets.fromLTRB(kPadCard, 8, kPadCard, 10),
      decoration: BoxDecoration(
        color: kCardColorOf(cs),
        border: Border(
          top: BorderSide(color: kDividerOf(cs), width: 1),
        ),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _FooterButton(
              key: const ValueKey(AppDrawerIds.themeToggle),
              icon: isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
              label: isDark ? '浅色模式' : '深色模式',
              onTap: widget.onToggleTheme,
              color: cs.primary,
              background: cs.primary.withValues(alpha: isDark ? 0.22 : 0.11),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _FooterButton(
              key: const ValueKey(AppDrawerIds.settings),
              icon: Icons.settings_outlined,
              label: '设置',
              onTap: widget.onOpenSettings,
              color: cs.onSurface,
              background: cs.surfaceContainerHigh,
            ),
          ),
        ],
      ),
    );
  }
}

/// 快捷动作小卡。
class _QuickAction extends StatelessWidget {
  const _QuickAction({
    super.key,
    required this.icon,
    required this.label,
    required this.hint,
    required this.onTap,
    required this.onSurface,
    required this.muted,
  });

  final IconData icon;
  final String label;
  final String hint;
  final VoidCallback onTap;
  final Color onSurface;
  final Color muted;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(kRadiusControl + 2),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(kRadiusControl + 2),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(11, 11, 10, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(icon, size: 20, color: cs.primary),
              const SizedBox(height: 8),
              Text(
                label,
                style: TextStyle(color: onSurface, fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 2),
              Text(
                hint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: muted, fontSize: 10.5, height: 1.25),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 底部固定按钮。
class _FooterButton extends StatelessWidget {
  const _FooterButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    required this.color,
    required this.background,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: background,
      borderRadius: BorderRadius.circular(kRadiusControl),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(kRadiusControl),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 17, color: color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
