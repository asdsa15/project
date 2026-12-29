import 'dart:convert';

import 'package:flutter/material.dart';

import '../../pages/action_page.dart';
import '../../pages/ai_chat_page.dart';
import '../../pages/anniversary_page.dart';
import '../../pages/assets_depreciation_page.dart';
import '../../pages/auto_record_guide_page.dart';
import '../../pages/briefing_detail_page.dart';
import '../../pages/calendar_subscribe_page.dart';
import '../../pages/family_album_page.dart';
import '../../pages/family_chat_page.dart';
import '../../pages/family_hub_page.dart';
import '../../pages/family_page.dart';
import '../../pages/feature_map_page.dart';
import '../../pages/fixed_costs_page.dart';
import '../../pages/focus_page.dart';
import '../../pages/handoffs_page.dart';
import '../../pages/health_page.dart';
import '../../pages/home_preferences_page.dart';
import '../../pages/homework_page.dart';
import '../../pages/life_planner/bill_import_page.dart';
import '../../pages/life_planner/budget_period_page.dart';
import '../../pages/life_planner/campus_cards_page.dart';
import '../../pages/life_planner/course_materials_page.dart';
import '../../pages/life_planner/gifts_page.dart';
import '../../pages/life_planner/handover_notes_page.dart';
import '../../pages/life_planner/insurance_policies_page.dart';
import '../../pages/life_planner/life_planner_page.dart';
import '../../pages/life_planner/loans_page.dart';
import '../../pages/life_planner/mistake_book_page.dart';
import '../../pages/life_planner/rental_contracts_page.dart';
import '../../pages/life_planner/savings_goals_page.dart';
import '../../pages/life_planner/social_insurance_page.dart';
import '../../pages/life_planner/student_schedule_page.dart';
import '../../pages/life_planner/subscriptions_page.dart';
import '../../pages/life_planner/trip_import_page.dart';
import '../../pages/life_planner/vehicles_page.dart';
import '../../pages/life_planner/work_reminders_page.dart';
import '../../pages/message_center_page.dart';
import '../../pages/reconcile_page.dart';
import '../../pages/shift_page.dart';
import '../../pages/week_view_page.dart';
import '../../pages/kitchen_page.dart';
import '../../pages/leisure/music_library_page.dart';
import '../../pages/leisure/reader_library_page.dart';
import '../../pages/tools/image_extract_page.dart';
import '../../pages/medication_page.dart';
import '../../pages/personal_extras_page.dart';
import '../../pages/recycle_bin_page.dart';
import '../../pages/report_detail_page.dart';
import '../../pages/schedule_page.dart';
import '../../pages/travel_page.dart';
import '../../pages/trends_page.dart';
import '../../pages/txn_rules_page.dart';
import '../../pages/wishlist_page.dart';
import '../../services/app_state.dart';
import '../../services/home_a11y_prefs.dart';
import '../../services/kitchen_feature_flag.dart';
import '../../services/weather_service.dart';
import '../../utils/feature_catalog.dart';
import '../../utils/feature_directory.dart';
import '../../utils/feature_usage_scope.dart';
import '../../utils/feature_view_prefs.dart';
import '../../utils/home_favorite_tools.dart';
import '../oil_price_card.dart';
import '../region_picker_sheet.dart';

// ---------------------------------------------------------------------------
// 首页一屏视图共用的只读派生数据（全部来自 AppState 原有字段/getter，不新增数据源）
// ---------------------------------------------------------------------------

/// 待核账：当前成员名下 `confirm_status == 'pending'` 的流水（与记账页口径一致）。
List<Map<String, dynamic>> homePendingTransactions(AppState s) {
  final myId = s.currentMember?['id']?.toString();
  return s.transactions.where((t) {
    if ((t['confirm_status'] ?? '').toString() != 'pending') return false;
    final owner = (t['owner_id'] ?? '').toString();
    if (myId != null && myId.isNotEmpty) return owner == myId;
    return owner.isEmpty;
  }).toList();
}

/// 待取件：尚未签收的包裹。
List<Map<String, dynamic>> homePickupPackages(AppState s) {
  return s.packages
      .where((p) => (p['status'] ?? '').toString() != 'delivered')
      .toList();
}

/// 未完成待办，置顶优先，其次按截止日期 / 创建时间（与旧首页排序一致）。
List<Map<String, dynamic>> homeActiveTodos(AppState s) {
  final active = s.todos
      .where((t) => (t['is_completed'] ?? 0).toString() != '1')
      .toList();
  active.sort((a, b) {
    final priority =
        ((b['is_top_focus'] == 1) ? 1 : 0) - ((a['is_top_focus'] == 1) ? 1 : 0);
    if (priority != 0) return priority;
    final date = (a['due_date'] ?? '9999').toString().compareTo(
      (b['due_date'] ?? '9999').toString(),
    );
    return date != 0
        ? date
        : (b['created_at'] ?? '').toString().compareTo(
            (a['created_at'] ?? '').toString(),
          );
  });
  return active;
}

/// 本周家务值日人（复用家庭协作中心的轮转算法）。
String homeChoreDuty(AppState s, Map<String, dynamic> chore) {
  var members = <String>[];
  try {
    final raw = jsonDecode((chore['rotation_json'] ?? '[]').toString());
    if (raw is List) {
      members = raw.map((e) => s.memberDisplay(e.toString())).toList();
    }
  } catch (_) {}
  if (members.isEmpty) return '未指定';
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final anchor =
      DateTime.tryParse((chore['week_anchor'] ?? '').toString()) ?? today;
  final weeksPassed = today.difference(anchor).inDays ~/ 7;
  return members[((weeksPassed % members.length) + members.length) %
      members.length];
}

/// 本月预算总额：优先「总预算」行，否则把各分类预算相加。
double homeMonthBudgetTotal(AppState s) {
  final month = s.currentMonthKey;
  final rows = s.budgets
      .where((b) => (b['month'] ?? '').toString() == month)
      .toList();
  final totals = rows
      .where((b) => (b['category'] ?? '').toString() == '总预算')
      .toList();
  if (totals.isNotEmpty) {
    return (totals.first['amount'] as num?)?.toDouble() ?? 0;
  }
  return rows.fold<double>(
    0,
    (sum, b) => sum + ((b['amount'] as num?)?.toDouble() ?? 0),
  );
}

/// 本月已确认支出（与预算口径一致的「总预算」汇总键）。
double homeMonthSpent(AppState s) =>
    (s.currentMonthExpenseByCategory['总预算'] as num?)?.toDouble() ?? 0;

/// 关注简报未读数：综合热点条数（与原首页角标口径一致）。
int briefingUnreadCount(Map<String, dynamic>? briefing) {
  if (briefing == null) return 0;
  return extractHotNews(briefing).length;
}

/// 简报一句话摘要：取第一条热点/关注主题标题。
String briefingHeadline(
  Map<String, dynamic>? briefing, {
  List<String> customTopics = const [],
}) {
  if (briefing == null) return '今日简报尚未生成，点开查看或刷新';
  final news = extractHotNews(briefing);
  if (news.isNotEmpty) {
    final t = (news.first['title'] ?? '').toString().trim();
    if (t.isNotEmpty) return t;
  }
  final groups = buildFocusGroups(briefing, customTopics);
  for (final g in groups) {
    if (g.items.isNotEmpty) {
      final t = (g.items.first.title).trim();
      if (t.isNotEmpty) return t;
    }
  }
  if (groups.isNotEmpty) return '关注主题：${groups.first.topic}';
  return '今日暂无新简报，点开查看完整 AI 简报';
}

/// 从 weather_tip 里取最前面的一小段做顶栏摘要（如「晴转多云」）。
String homeWeatherShort(Map<String, dynamic>? briefing) {
  final raw = (briefing?['weather_tip'] ?? '').toString().trim();
  if (raw.isEmpty) return '';
  final first = raw.split(RegExp(r'[，,。；;！!？?\n]')).first.trim();
  return first.isEmpty ? raw : first;
}

/// 课程时间段：「08:00–09:40」；缺作息表时退回「第1–2节」。
String courseTimeRange(Map<String, dynamic> c) {
  final sp = int.tryParse((c['start_period'] ?? '').toString());
  final ep = int.tryParse((c['end_period'] ?? '').toString());
  final start = sp == null ? null : AppState.kPeriodStartTimes[sp];
  final end = ep == null ? null : AppState.kPeriodEndTimes[ep];
  if (start != null && end != null) return '$start–$end';
  if (sp != null && ep != null) return sp == ep ? '第$sp节' : '第$sp–$ep节';
  return '时间待定';
}

/// 取 `YYYY-MM-DD` 或 `MM/DD`。
String homeDateShort(dynamic raw, {bool monthDay = false}) {
  final s = (raw ?? '').toString().trim();
  if (s.length >= 10 && s[4] == '-') {
    final md = '${s.substring(5, 7)}/${s.substring(8, 10)}';
    return monthDay ? md : s.substring(0, 10);
  }
  return s;
}

String _money(num? v) => (v ?? 0).toStringAsFixed(2);

// ---------------------------------------------------------------------------
// 弹层通用外壳
// ---------------------------------------------------------------------------

class _HomeSheetBody extends StatelessWidget {
  final String title;
  final String? subtitle;
  final List<Widget> children;
  final double maxHeightFactor;
  final Widget? action;
  final Widget? tabs;
  final ScrollController? controller;

  const _HomeSheetBody({
    required this.title,
    this.subtitle,
    required this.children,
    this.maxHeightFactor = 0.88,
    this.action,
    this.tabs,
    this.controller,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final maxH = MediaQuery.sizeOf(context).height * maxHeightFactor;
    return ConstrainedBox(
      // 目录固定可用高度，切换到项目较少的组时，导航不会跟着弹层跳动。
      constraints: BoxConstraints(minHeight: controller == null ? 0 : maxH, maxHeight: maxH),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      if (subtitle != null && subtitle!.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            subtitle!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (action != null) action!,
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          if (tabs != null)
            Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: tabs),
          Flexible(
            child: SingleChildScrollView(
              controller: controller,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: EdgeInsets.fromLTRB(
                16,
                6,
                16,
                20 + MediaQuery.paddingOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SheetCard extends StatelessWidget {
  final Widget child;
  final Color? color;
  const _SheetCard({required this.child, this.color});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color ?? cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: child,
    );
  }
}

class _SheetEmpty extends StatelessWidget {
  final IconData icon;
  final String title;
  final String hint;
  const _SheetEmpty({
    required this.icon,
    required this.title,
    required this.hint,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 8),
      child: Column(
        children: [
          Icon(icon, size: 36, color: cs.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            hint,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _SheetSectionTitle extends StatelessWidget {
  final String text;

  /// 可选分组图标（只用于「全部功能」面板的分组标题，其它弹层不传）。
  final IconData? icon;
  const _SheetSectionTitle(this.text, {this.icon});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 10, 2, 8),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 15, color: cs.primary),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurfaceVariant,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

void _replaceSheetWithPage(BuildContext sheetCtx, Widget page) {
  final nav = Navigator.of(sheetCtx);
  nav.pop();
  nav.push(MaterialPageRoute<void>(builder: (_) => page));
}

Widget _sheetActionButton({
  required String label,
  required VoidCallback? onPressed,
  bool filled = false,
}) {
  return SizedBox(
    height: 48,
    child: filled
        ? FilledButton(onPressed: onPressed, child: Text(label))
        : OutlinedButton(onPressed: onPressed, child: Text(label)),
  );
}

// ---------------------------------------------------------------------------
// 1. 全部功能（分组图标 + 搜索 + 最近使用 + 网格；原入口都保留，新增足迹地图/回收站）
// ---------------------------------------------------------------------------

class _FeatureItem {
  final IconData icon;
  final String label;

  /// 搜索关键词（同义词 / 通俗叫法），与 [label]、所属分组标题一起参与过滤。
  final String keywords;
  final VoidCallback onTap;
  const _FeatureItem(this.icon, this.label, this.onTap, {this.keywords = ''});

  bool matches(String query) =>
      label.toLowerCase().contains(query) ||
      keywords.toLowerCase().contains(query);

  /// 功能目录元数据（按 label 查找；未知条目一律视为通用）。
  FeatureCatalogItem? get catalog => FeatureCatalog.byLabel(label);

  /// 稳定功能 ID（搜索、最近使用、使用次数、常用固定都以它为准；未登记时退回 label）。
  String get key => catalog?.key ?? label;

  bool appliesToRole(String role) => catalog?.appliesTo(role) ?? true;
}

class _FeatureGroup {
  final String title;
  final IconData icon;
  final String keywords;
  final List<_FeatureItem> items;
  const _FeatureGroup(this.title, this.icon, this.items, {this.keywords = ''});

  bool matches(String query) =>
      title.toLowerCase().contains(query) ||
      keywords.toLowerCase().contains(query);
}

/// v1.6 新增能力的统一入口清单：首页「智能生活」卡片与「全部功能」面板共用，
/// 保证两个入口跳转的是同一批真实页面。
List<_FeatureItem> _v16FeatureItems(
  AppState state,
  void Function(Widget page) openPage,
) => <_FeatureItem>[
  _FeatureItem(
    Icons.health_and_safety_outlined,
    '自动记账健康',
    () => openPage(const AutoRecordGuidePage()),
    keywords: '自动记账 通知使用权 电池优化 自启动 权限 最近捕获 健康检查 capture',
  ),
  _FeatureItem(
    Icons.monitor_heart_outlined,
    '健康趋势',
    () => openPage(HealthPage(state: state)),
    keywords: '健康 步数 静息心率 睡眠评分 体重 血压 趋势 health',
  ),
  _FeatureItem(
    Icons.price_change_outlined,
    '价格追踪',
    () => openPage(const WishlistPage()),
    keywords: '价格追踪 心愿 历史最低 目标价 降价提醒 条码 查价 price',
  ),
  _FeatureItem(
    Icons.cake_outlined,
    '纪念日',
    () => openPage(const AnniversaryPage()),
    keywords: '纪念日 倒数日 生日 周年 提醒 anniversary',
  ),
  _FeatureItem(
    Icons.summarize_outlined,
    'AI 报告',
    () => openPage(ReportCenterPage(state: state)),
    keywords: '报告 周报 月报 年度 AI 历史版本 report',
  ),
  _FeatureItem(
    Icons.rule_rounded,
    '记账规则',
    () => openPage(const TxnRulesPage()),
    keywords: '记账 分类 规则 商户 关键词 自动归类 未分类 txn rules',
  ),
  _FeatureItem(
    Icons.medication_outlined,
    '家庭用药',
    () => openPage(MedicationPage(state: state)),
    keywords: '用药 药品 服药 提醒 家庭 medication',
  ),
  _FeatureItem(
    Icons.trending_down_rounded,
    '资产折旧',
    () => openPage(AssetsDepreciationPage(state: state)),
    keywords: '资产 折旧 家电 设备 二手 残值 摊销',
  ),
];

/// 首页「v1.6 智能生活」卡片打开的新功能面板。
Future<void> showHomeV16Sheet(BuildContext context, {required AppState state}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) {
      final cs = Theme.of(sheetCtx).colorScheme;
      void openPage(Widget page) {
        Navigator.of(sheetCtx)
            .push(MaterialPageRoute<void>(builder: (_) => page));
      }

      return _HomeSheetBody(
        title: 'v1.6 智能生活',
        subtitle: '新能力已放到首页，点一下直达',
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.auto_awesome_rounded,
                  size: 18,
                  color: cs.onPrimaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '把自动记账、健康、价格与纪念日，收进一个更懂你的首页。',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.35,
                      fontWeight: FontWeight.w600,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          _FeatureGrid(items: _v16FeatureItems(state, openPage)),
          const SizedBox(height: 10),
          Text(
            '健康、价格、报告、规则等数据保存在你的 LifeOS 服务端；'
            '若服务端仍是旧版，请先升级到 1.6.0。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
        ],
      );
    },
  );
}

/// 「最近使用」旧版全局 key（保留常量名给文档/测试引用）。
/// v2.3 H5 起最近使用与使用次数按账号归属隔离存储（见 feature_usage_scope.dart），
/// 旧的 `recent_tools_v1` / `feature_usage_counts_v1` 无法确定归属，不再读取、不再展示。
const String kRecentToolsPrefsKey = kLegacyRecentToolsPrefsKey;
const int _kRecentToolsMax = kFeatureRecentMax;

/// 全部功能（H3 功能目录）入口面板：搜索 + 最近使用 + 常用 + 四个分组
/// 「个人 / 家庭 / 学习与工作 / 管理」。首页、长辈版「更多工具」、「我的 → 个人工具」、
/// 首页搜索共用同一套内容。所有导航/动作回调都可省略，省略时使用自带页面兜底。
Future<void> showHomeAllFeaturesSheet(
  BuildContext context, {
  required AppState state,
  String? initialSection,
  bool autoFocusSearch = false,
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onOpenAsk,
  VoidCallback? onPickRegion,
  VoidCallback? onOpenOilDetail,
  VoidCallback? onOpenWeather,
  VoidCallback? onOpenTimeline,
  VoidCallback? onAddMetric,
  VoidCallback? onOpenSettings,
  VoidCallback? onOpenFamily,
  VoidCallback? onOpenDrawer,
  Future<void> Function()? onRefresh,
  KitchenFeatureFlag? kitchenFlag,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) {
      return Padding(
        // 搜索框聚焦、输入法弹起时把面板顶起来，避免搜索框被键盘遮住。
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(sheetCtx).bottom,
        ),
        child: _AllFeaturesSheet(
          state: state,
          initialSection: initialSection,
          autoFocusSearch: autoFocusSearch,
          onQuickExpense: onQuickExpense,
          onQuickTodo: onQuickTodo,
          onOpenAsk: onOpenAsk,
          onPickRegion: onPickRegion,
          onOpenOilDetail: onOpenOilDetail,
          onOpenWeather: onOpenWeather,
          onOpenTimeline: onOpenTimeline,
          onAddMetric: onAddMetric,
          onOpenSettings: onOpenSettings,
          onOpenFamily: onOpenFamily,
          onOpenDrawer: onOpenDrawer,
          onRefresh: onRefresh,
          kitchenFlag: kitchenFlag,
        ),
      );
    },
  );
}

/// 完整页面形态的功能目录（H2「我的 → 个人工具」、H3 长辈版「更多工具」、首页搜索进入）。
/// 与底部「全部功能」是同一套内容；[initialSection] 可直达某个分组（如「个人」）。
class FeatureDirectoryPage extends StatelessWidget {
  final AppState state;
  final String? initialSection;
  final bool autoFocusSearch;
  final VoidCallback? onQuickExpense;
  final VoidCallback? onQuickTodo;
  final VoidCallback? onOpenAsk;
  final VoidCallback? onPickRegion;
  final VoidCallback? onOpenOilDetail;
  final VoidCallback? onOpenWeather;
  final VoidCallback? onOpenTimeline;
  final VoidCallback? onAddMetric;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenFamily;
  final VoidCallback? onOpenDrawer;
  final Future<void> Function()? onRefresh;
  final KitchenFeatureFlag? kitchenFlag;

  const FeatureDirectoryPage({
    super.key,
    required this.state,
    this.initialSection,
    this.autoFocusSearch = false,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onOpenAsk,
    this.onPickRegion,
    this.onOpenOilDetail,
    this.onOpenWeather,
    this.onOpenTimeline,
    this.onAddMetric,
    this.onOpenSettings,
    this.onOpenFamily,
    this.onOpenDrawer,
    this.onRefresh,
    this.kitchenFlag,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: _AllFeaturesSheet(
              state: state,
              initialSection: initialSection,
              autoFocusSearch: autoFocusSearch,
              asPage: true,
              onQuickExpense: onQuickExpense,
              onQuickTodo: onQuickTodo,
              onOpenAsk: onOpenAsk,
              onPickRegion: onPickRegion,
              onOpenOilDetail: onOpenOilDetail,
              onOpenWeather: onOpenWeather,
              onOpenTimeline: onOpenTimeline,
              onAddMetric: onAddMetric,
              onOpenSettings: onOpenSettings,
              onOpenFamily: onOpenFamily,
              onOpenDrawer: onOpenDrawer,
              onRefresh: onRefresh,
              kitchenFlag: kitchenFlag,
            ),
          ),
        ),
      ),
    );
  }
}

/// 打开完整功能目录页；[initialSection] 传给目录用于直达分组。
Future<void> openFeatureDirectoryPage(
  BuildContext context, {
  required AppState state,
  String? initialSection,
  bool autoFocusSearch = false,
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onOpenAsk,
  VoidCallback? onPickRegion,
  VoidCallback? onOpenOilDetail,
  VoidCallback? onOpenWeather,
  VoidCallback? onOpenTimeline,
  VoidCallback? onAddMetric,
  VoidCallback? onOpenSettings,
  VoidCallback? onOpenFamily,
  VoidCallback? onOpenDrawer,
  Future<void> Function()? onRefresh,
  KitchenFeatureFlag? kitchenFlag,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => FeatureDirectoryPage(
        state: state,
        initialSection: initialSection,
        autoFocusSearch: autoFocusSearch,
        onQuickExpense: onQuickExpense,
        onQuickTodo: onQuickTodo,
        onOpenAsk: onOpenAsk,
        onPickRegion: onPickRegion,
        onOpenOilDetail: onOpenOilDetail,
        onOpenWeather: onOpenWeather,
        onOpenTimeline: onOpenTimeline,
        onAddMetric: onAddMetric,
        onOpenSettings: onOpenSettings,
        onOpenFamily: onOpenFamily,
        onOpenDrawer: onOpenDrawer,
        onRefresh: onRefresh,
        kitchenFlag: kitchenFlag,
      ),
    ),
  );
}

class _AllFeaturesSheet extends StatefulWidget {
  final AppState state;
  final VoidCallback? onQuickExpense;
  final VoidCallback? onQuickTodo;
  final VoidCallback? onOpenAsk;
  final VoidCallback? onPickRegion;
  final VoidCallback? onOpenOilDetail;
  final VoidCallback? onOpenWeather;
  final VoidCallback? onOpenTimeline;
  final VoidCallback? onAddMetric;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenFamily;
  final VoidCallback? onOpenDrawer;
  final Future<void> Function()? onRefresh;
  final KitchenFeatureFlag? kitchenFlag;
  final String? initialSection;
  final bool autoFocusSearch;
  final bool asPage;

  const _AllFeaturesSheet({
    required this.state,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onOpenAsk,
    this.onPickRegion,
    this.onOpenOilDetail,
    this.onOpenWeather,
    this.onOpenTimeline,
    this.onAddMetric,
    this.onOpenSettings,
    this.onOpenFamily,
    this.onOpenDrawer,
    this.onRefresh,
    this.kitchenFlag,
    this.initialSection,
    this.autoFocusSearch = false,
    this.asPage = false,
  });

  @override
  State<_AllFeaturesSheet> createState() => _AllFeaturesSheetState();
}

class _AllFeaturesSheetState extends State<_AllFeaturesSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  String? _focusSection;
  String? _savedFocusSection;
  bool _hasSearchSnapshot = false;
  bool _savedShowAll = false;

  /// 归属 id（服务器 + 实例 + 成员）；无法确定归属时为 null，此时不读不写使用记录。
  String? _scopeId;
  List<String> _recent = const <String>[];
  Map<String, int> _usage = const <String, int>{};
  List<String> _favoriteSaved = const <String>[];
  bool _showAll = false;
  bool _details = false;
  /// 本次打开期间用户是否已经主动改过查看偏好；改过就不再被异步读取结果覆盖。
  bool _viewPrefsTouched = false;
  late final KitchenFeatureFlag _kitchenFlag;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialSection;
    if (initial != null && FeatureDirectorySections.order.contains(initial)) {
      _focusSection = initial;
    }
    _kitchenFlag = widget.kitchenFlag ?? KitchenFeatureFlag.instance;
    _kitchenFlag.addListener(_onKitchenFlagChanged);
    _kitchenFlag.ensureLoaded();
    _scopeId = featureScopeIdOf(widget.state);
    widget.state.addListener(_onStateChanged);
    _loadScopedData();
    _loadViewPrefs(_scopeId);
  }

  void _onKitchenFlagChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _AllFeaturesSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _onStateChanged();
    }
  }

  /// 打开期间账号 / 成员 / 模式发生变化：归属变了就清空再从新归属读取。
  void _onStateChanged() {
    final next = featureScopeIdOf(widget.state);
    if (next != _scopeId) {
      _scopeId = next;
      _recent = const <String>[];
      _usage = const <String, int>{};
      _favoriteSaved = const <String>[];
      _resetViewPrefsForScope();
      if (mounted) setState(() {});
      _loadScopedData();
      _loadViewPrefs(next);
      return;
    }
    if (mounted) setState(() {});
  }

  /// 归属改变时先清掉上一个账号留在内存里的查看偏好，避免等异步读取时串号。
  void _resetViewPrefsForScope() {
    _showAll = false;
    _details = false;
    _viewPrefsTouched = false;
    if (_hasSearchSnapshot) _savedShowAll = false;
  }

  /// 读取当前归属账号的查看偏好并应用。归属为空时不读，保持默认 false / false。
  Future<void> _loadViewPrefs(String? scope) async {
    if (scope == null) return;
    final saved = await loadFeatureViewPrefs(scope);
    if (!mounted || _scopeId != scope || _viewPrefsTouched) return;
    setState(() {
      _showAll = saved.showAll;
      _details = saved.details;
      // 如果读取完成时正处于搜索中，清空搜索要恢复的是刚载入的偏好，而不是默认值。
      if (_hasSearchSnapshot) _savedShowAll = saved.showAll;
    });
  }

  /// 把当前查看偏好保存到当前归属账号；归属为空时不写。
  void _persistViewPrefs() {
    saveFeatureViewPrefs(
      _scopeId,
      FeatureViewPrefs(showAll: _showAll, details: _details),
    );
  }

  void _setShowAll(bool value) {
    if (_showAll != value) {
      setState(() {
        _showAll = value;
        _viewPrefsTouched = true;
      });
    }
    _persistViewPrefs();
  }

  void _toggleDetails() {
    setState(() {
      _details = !_details;
      _viewPrefsTouched = true;
    });
    _persistViewPrefs();
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    _kitchenFlag.removeListener(_onKitchenFlagChanged);
    _scroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadScopedData() async {
    final scope = _scopeId;
    final role = featureRoleOfScene(widget.state.sceneMode);
    final kitchen = _kitchenFlag.enabled;
    if (scope == null) {
      // 归属无法确定：不展示任何最近使用 / 常用记录（也不读取旧全局 key）。
      if (mounted) {
        setState(() {
          _recent = const <String>[];
          _usage = const <String, int>{};
        });
      }
    } else {
      final usageRaw = await loadScopedFeatureUsageCounts(scope);
      final recentRaw = await loadScopedRecentFeatureKeys(scope);
      final usage = validFeatureUsageCounts(
        usageRaw,
        role: role,
        kitchenEnabled: kitchen,
      );
      final recent = validRecentFeatureKeys(
        recentRaw,
        role: role,
        kitchenEnabled: kitchen,
        limit: _kRecentToolsMax,
      );
      if (mounted && _scopeId == scope) {
        setState(() {
          _usage = usage;
          _recent = recent;
        });
      }
    }
    await _loadFavorites(scope);
  }

  Future<void> _loadFavorites(String? scope) async {
    final saved = await loadHomeFavorites(homeFavoriteScopeId(scope));
    if (!mounted || _scopeId != scope) return;
    setState(() => _favoriteSaved = saved);
  }

  void _remember(String key) {
    final next = <String>[
      key,
      ..._recent.where((k) => k != key),
    ].take(_kRecentToolsMax).toList(growable: false);
    setState(() => _recent = next);
    // 归属不确定时不落盘：宁可没有最近使用，也不把记录写给未知账号。
    saveScopedRecentFeatureKeys(_scopeId, next);
  }

  /// 频率晋升：记录稳定功能 key 的使用次数（≥ kFeatureFrequentThreshold 进入「常用」区）。
  void _bumpUsage(String key) {
    if (_scopeId == null) return;
    final next = <String, int>{..._usage, key: (_usage[key] ?? 0) + 1};
    setState(() => _usage = next);
    saveScopedFeatureUsageCounts(_scopeId, next);
  }

  /// 点任何入口（目录卡片、最近使用、常用）都先记录，再执行原回调 / 跳转。
  void _handleTap(_FeatureItem item) {
    _remember(item.key);
    _bumpUsage(item.key);
    item.onTap();
  }

  void _clearQuery() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      if (_hasSearchSnapshot) {
        _focusSection = _savedFocusSection;
        _showAll = _savedShowAll;
        _hasSearchSnapshot = false;
      }
    });
  }

  /// 全部入口清单（沿用既有页面接线，只按稳定 key 归类）。新人群页追加在内。
  List<_FeatureGroup> _groups() {
    final state = widget.state;
    final onRefresh = widget.onRefresh;
    final openFamily = widget.onOpenFamily;
    final openSettings = widget.onOpenSettings;
    final openDrawer = widget.onOpenDrawer;

    void popThen(VoidCallback cb) {
      Navigator.of(context).pop();
      cb();
    }

    void openPage(Widget page) => _replaceSheetWithPage(context, page);

    final record = <_FeatureItem>[
      _FeatureItem(
        Icons.headphones_outlined,
        '本地音乐',
        () => openPage(MusicLibraryPage(state: state)),
        keywords: '音乐 听歌 本地音频 mp3 歌单 播放队列 听书 music audio',
      ),
      _FeatureItem(
        Icons.menu_book_outlined,
        '本地阅读',
        () => openPage(ReaderLibraryPage(state: state)),
        keywords: '阅读 小说 书架 txt 电子书 书签 章节 reader book',
      ),
      _FeatureItem(
        Icons.document_scanner_outlined,
        '取字与识码',
        () => openPage(const ImageExtractPage()),
        keywords: '截图 取字 识别文字 ocr 二维码 条形码 扫码 本机 离线 scan qr',
      ),
      _FeatureItem(
        Icons.map_outlined,
        '足迹地图',
        () => openPage(TravelPage(state: state)),
        keywords: '旅行 旅游 行程 城市 省份 点亮 足迹 地图 travel trip map',
      ),
      _FeatureItem(
        Icons.edit_note_rounded,
        '记一笔',
        () {
          final cb = widget.onQuickExpense;
          if (cb != null) {
            popThen(cb);
          } else {
            openPage(ActionPage(state: state, initialTab: 1));
          }
        },
        keywords: '记账 记帐 支出 收入 流水 花费 expense',
      ),
      _FeatureItem(
        Icons.add_task_rounded,
        '添待办',
        () {
          final cb = widget.onQuickTodo;
          if (cb != null) {
            popThen(cb);
          } else {
            openPage(ActionPage(state: state, initialTab: 0));
          }
        },
        keywords: '待办 任务 重点 todo task',
      ),
      _FeatureItem(
        Icons.auto_awesome_outlined,
        '问 AI',
        () {
          final cb = widget.onOpenAsk;
          if (cb != null) {
            popThen(cb);
          } else {
            openPage(AiChatPage(state: state));
          }
        },
        keywords: 'ai 助手 提问 聊天 智能',
      ),
      _FeatureItem(
        Icons.article_outlined,
        '今日简报',
        () => openPage(BriefingDetailPage(state: state)),
        keywords: '简报 日报 新闻 资讯 摘要',
      ),
      _FeatureItem(
        Icons.checklist_rounded,
        '待办与目标',
        () => openPage(ActionPage(state: state)),
        keywords: '待办 目标 任务 清单 计划',
      ),
      _FeatureItem(
        Icons.redeem_outlined,
        '心愿与快递',
        () => openPage(PersonalExtrasPage(state: state, initialTab: 2)),
        keywords: '心愿 愿望 快递 包裹 取件 物流',
      ),
      _FeatureItem(
        Icons.insights_outlined,
        '趋势与预算',
        () => openPage(TrendsPage(state: state)),
        keywords: '趋势 预算 统计 图表 花销 支出',
      ),
    ];
    final info = <_FeatureItem>[
      _FeatureItem(
        Icons.location_on_outlined,
        '切换地区',
        () async {
          final chosen = await showRegionPickerSheet(context, state.region);
          if (chosen != null) {
            await state.selectRegion(chosen, refreshBriefing: true);
          }
        },
        keywords: '地区 城市 定位 地点',
      ),
      _FeatureItem(
        Icons.local_gas_station_outlined,
        '完整油价',
        () => showOilPriceDetailSheet(context, state),
        keywords: '油价 汽油 92 95 0号 柴油',
      ),
      _FeatureItem(
        Icons.wb_sunny_outlined,
        '天气详情',
        () => showHomeWeatherSheet(context, state),
        keywords: '天气 温度 湿度 体感 预报',
      ),
      _FeatureItem(
        Icons.schedule_rounded,
        '今日时间线',
        () => showHomeTimelineSheet(context, state),
        keywords: '时间线 时间轴 日程 今天',
      ),
      _FeatureItem(
        Icons.bedtime_outlined,
        '录入作息',
        () => openPage(HealthPage(state: state)),
        keywords: '作息 睡眠 睡觉 健康 指标',
      ),
      _FeatureItem(
        Icons.refresh_rounded,
        '立即刷新',
        () => popThen(() => (onRefresh ?? state.syncAll)()),
        keywords: '刷新 同步 更新 重载',
      ),
    ];
    final family = <_FeatureItem>[
      _FeatureItem(
        Icons.diversity_3_outlined,
        '家庭协作',
        () => openPage(FamilyHubPage(state: state)),
        keywords: '家庭 家务 成员 协作 分担',
      ),
      // 批次 0.8：关闭「显示厨房」时整项移除（搜索、最近使用同步隐藏），其它入口不变。
      if (_kitchenFlag.enabled)
        _FeatureItem(
          Icons.kitchen_outlined,
          '家庭厨房',
          () => openPage(KitchenPage(state: state)),
          keywords: '厨房 食材 菜谱 做饭 库存 餐单',
        ),
      _FeatureItem(Icons.family_restroom_outlined, '家庭空间', () {
        if (openFamily != null) {
          popThen(openFamily);
        } else {
          openPage(FamilyPage(state: state));
        }
      }, keywords: '家庭 空间 成员 邀请 加入'),
      _FeatureItem(
        Icons.photo_library_outlined,
        '家庭相册',
        () => openPage(FamilyAlbumPage(state: state)),
        keywords: '相册 照片 图片 影像 回忆 影集 album photo',
      ),
    ];
    final system = <_FeatureItem>[
      _FeatureItem(
        Icons.delete_outline_rounded,
        '回收站',
        () => openPage(RecycleBinPage(state: state)),
        keywords: '回收站 恢复 删除 找回 还原 垃圾',
      ),
      _FeatureItem(
        Icons.event_repeat_outlined,
        '日历订阅',
        () => openPage(CalendarSubscribePage(state: state)),
        keywords: '日历 订阅 ics 订阅地址 看板 dashboard 导出 calendar subscribe',
      ),
      if (openSettings != null)
        _FeatureItem(
          Icons.settings_outlined,
          '设置',
          () => popThen(openSettings),
          keywords: '设置 偏好 主题 账号',
        ),
      if (openDrawer != null)
        _FeatureItem(
          Icons.menu_rounded,
          '侧边菜单',
          () => popThen(openDrawer),
          keywords: '菜单 导航 侧栏 全部页面',
        ),
    ];
    void openAnyPage(Widget page) => openPage(page);

    // 学习与工作：角色相关；非学生 / 非工作角色默认不在浏览里出现，可「显示全部」或搜索。
    final study = <_FeatureItem>[
      _FeatureItem(
        Icons.assignment_outlined,
        '作业助手',
        () => openAnyPage(HomeworkPage(state: state)),
        keywords: '作业 作业本 截止 交作业 课程 homework',
      ),
      _FeatureItem(
        Icons.calendar_month_outlined,
        '全部课表',
        () => openAnyPage(SchedulePage(state: state)),
        keywords: '课表 课程 上课 时间表 学生',
      ),
      _FeatureItem(
        Icons.timer_outlined,
        '专注计时',
        () => openAnyPage(FocusPage(state: state)),
        keywords: '专注 番茄钟 番茄 计时 倒计时 学习 focus timer pomodoro',
      ),
      _FeatureItem(
        Icons.event_available_outlined,
        '我的排班',
        () => openAnyPage(ShiftPage(state: state)),
        keywords: '排班 倒班 班次 早班 晚班 轮班 换班 shift',
      ),
    ];
    // v2.0 生活规划（§4.5）既有 14 项。
    final lifePlanner = <_FeatureItem>[
      _FeatureItem(
        Icons.event_note_outlined,
        '生活规划',
        () => openAnyPage(LifePlannerPage(state: state)),
        keywords: '生活规划 计划 长期目标 规划 life plan 订阅 五险一金 个税 预算 校园卡 租房 贷款 保单 人情 账单导入 行程导入 GPA 考试节点 储蓄',
      ),
      _FeatureItem(
        Icons.subscriptions_outlined,
        '订阅续费',
        () => openAnyPage(SubscriptionsPage(state: state)),
        keywords: '订阅 续费 会员 自动续费 试用 视频 音乐 云盘 健身 软件 subscription',
      ),
      _FeatureItem(
        Icons.account_balance_outlined,
        '五险一金与个税',
        () => openAnyPage(SocialInsurancePage(state: state)),
        keywords: '五险一金 社保 公积金 医保 个税 个税汇算 累计预扣 专项附加扣除 tax',
      ),
      _FeatureItem(
        Icons.pie_chart_outline_rounded,
        '预算周期',
        () => openAnyPage(BudgetPeriodPage(state: state)),
        keywords: '预算 周预算 学期预算 生活费 预算建议 周期 budget period',
      ),
      _FeatureItem(
        Icons.receipt_long_outlined,
        '账单导入向导',
        () => openAnyPage(BillImportPage(state: state)),
        keywords: '账单导入 微信账单 支付宝账单 银行流水 csv 导入 账单 预览 bill import',
      ),
      _FeatureItem(
        Icons.card_giftcard_outlined,
        '人情往来',
        () => openAnyPage(GiftsPage(state: state)),
        keywords: '人情 随礼 份子钱 红包 借还 还礼 往来 gift',
      ),
      _FeatureItem(
        Icons.school_outlined,
        '成绩与 GPA',
        () => openAnyPage(PersonalExtrasPage(state: state, initialTab: 1)),
        keywords: '成绩 gpa 绩点 学分 保研 奖学金 成绩导入 grade gpa',
      ),
      _FeatureItem(
        Icons.credit_card_outlined,
        '校园卡包',
        () => openAnyPage(CampusCardsPage(state: state)),
        keywords: '校园卡 饭卡 水卡 电费 借阅 图书馆 余额 campus card',
      ),
      _FeatureItem(
        Icons.event_note_outlined,
        '考试节点',
        () => openAnyPage(SchedulePage(state: state, initialTab: 1)),
        keywords: '考试节点 报名 缴费 准考证 考试 倒计时 exam',
      ),
      _FeatureItem(
        Icons.home_work_outlined,
        '租房合同与押金',
        () => openAnyPage(RentalContractsPage(state: state)),
        keywords: '租房 合同 押金 退租 房租 到期 remind rent lease',
      ),
      _FeatureItem(
        Icons.request_quote_outlined,
        '贷款与家庭大额',
        () => openAnyPage(LoansPage(state: state)),
        keywords: '贷款 房贷 车贷 等额本息 等额本金 提前还款 月供 利息 loan',
      ),
      _FeatureItem(
        Icons.directions_car_outlined,
        '车辆全生命周期',
        () => openAnyPage(VehiclesPage(state: state)),
        keywords: '车辆 保养 年检 保险 违章 etc 里程 vehicle car',
      ),
      _FeatureItem(
        Icons.shield_outlined,
        '保单汇总',
        () => openAnyPage(InsurancePoliciesPage(state: state)),
        keywords: '保单 保险 续保 年保费 重疾 医疗 意外 policy insurance',
      ),
      _FeatureItem(
        Icons.savings_outlined,
        '储蓄目标',
        () => openAnyPage(SavingsGoalsPage(state: state)),
        keywords: '储蓄 攒钱 目标 52周 12月 挑战 saving goal',
      ),
      _FeatureItem(
        Icons.train_outlined,
        '行程导入',
        () => openAnyPage(TripImportPage(state: state)),
        keywords: '行程导入 12306 机票 航班 火车 短信 粘贴 行程 trip import',
      ),
    ];
    final v16 = _v16FeatureItems(state, openAnyPage);
    // v1.7 新工具：统一收进「全部功能」。
    final v17 = <_FeatureItem>[
      _FeatureItem(
        Icons.swap_horiz_rounded,
        '任务交接',
        () => openAnyPage(HandoffsPage(state: state)),
        keywords: '交接 接手 转交 移交 handoff',
      ),
      _FeatureItem(
        Icons.balance_outlined,
        '对账',
        () => openAnyPage(ReconcilePage(state: state)),
        keywords: '对账 核对 账单 流水 reconcile',
      ),
      _FeatureItem(
        Icons.receipt_long_outlined,
        '固定支出',
        () => openAnyPage(FixedCostsPage(state: state)),
        keywords: '固定支出 固定成本 房租 续费 订阅 fixed costs',
      ),
      _FeatureItem(
        Icons.view_week_outlined,
        '本周视图',
        () => openAnyPage(WeekViewPage(state: state)),
        keywords: '本周 周视图 一周 安排 week',
      ),
      _FeatureItem(
        Icons.tune_rounded,
        '首页偏好',
        () => openAnyPage(HomePreferencesPage(state: state)),
        keywords: '首页 偏好 卡片 顺序 隐藏 固定 密度 home prefs',
      ),
      _FeatureItem(
        Icons.chat_bubble_outline_rounded,
        '家庭聊天',
        () => openAnyPage(FamilyChatPage(state: state)),
        keywords: '家庭 聊天 群聊 消息 chat message',
      ),
    ];
    final discover = <_FeatureItem>[
      _FeatureItem(
        Icons.explore_outlined,
        '功能地图',
        () => openPage(FeatureMapPage(state: state)),
        keywords: '功能地图 能力清单 有什么功能 需要什么模式 引导 feature map',
      ),
      _FeatureItem(
        Icons.notifications_none_rounded,
        '消息中心',
        () => openPage(MessageCenterPage(state: state)),
        keywords: '消息中心 公告 通知 维护 重要 message center announcement',
      ),
    ];
    // v2.3：发布记录明确遗漏的新人群页，页页有真实路由才算入口交付。
    final newcomers = <_FeatureItem>[
      _FeatureItem(
        Icons.quiz_outlined,
        '错题本',
        () => openAnyPage(MistakeBookPage(state: state)),
        keywords: '错题 错题本 复习 考试 刷题 mistake',
      ),
      _FeatureItem(
        Icons.menu_book_outlined,
        '课程资料库',
        () => openAnyPage(CourseMaterialsPage(state: state)),
        keywords: '课程 资料 课件 讲义 复习 考试 course materials',
      ),
      _FeatureItem(
        Icons.assignment_late_outlined,
        '考试日程与作业指令',
        () => openAnyPage(StudentSchedulePage(state: state)),
        keywords: '考试 日程 作业 指令 学生 student schedule',
      ),
      _FeatureItem(
        Icons.notifications_active_outlined,
        '工作与提醒',
        () => openAnyPage(WorkRemindersPage(state: state)),
        keywords: '发薪 发薪日 信用卡 还款 还卡 通勤 上班 提醒 work reminders',
      ),
      _FeatureItem(
        Icons.report_problem_outlined,
        '违章登记',
        () => openAnyPage(VehiclesPage(state: state)),
        keywords: '违章 罚单 登记 车辆 处理',
      ),
      _FeatureItem(
        Icons.assignment_return_outlined,
        '到期交接',
        () => openAnyPage(HandoverNotesPage(state: state)),
        keywords: '到期 交接 清单 到期交接 handover',
      ),
    ];
    return <_FeatureGroup>[
      _FeatureGroup(
        'v1.7 新工具',
        Icons.bolt_rounded,
        v17,
        keywords: '1.7 新工具 交接 对账 固定支出 本周 首页偏好 家庭聊天',
      ),
      _FeatureGroup(
        '生活规划',
        Icons.event_note_outlined,
        lifePlanner,
        keywords: '生活规划 订阅 续费 五险一金 个税 预算 账单导入 行程导入 校园卡 租房 贷款 保单 人情 GPA 考试节点 储蓄',
      ),
      _FeatureGroup(
        'v1.6 新功能',
        Icons.auto_awesome_outlined,
        v16,
        keywords: '1.6 新功能 智能生活 自动记账 健康 价格 纪念日 报告 规则 用药 资产',
      ),
      _FeatureGroup(
        '学习与轮班',
        Icons.school_outlined,
        study,
        keywords: '学习 轮班 作业 课表 排班 专注 番茄钟',
      ),
      _FeatureGroup(
        '新人群页',
        Icons.auto_stories_outlined,
        newcomers,
        keywords: '错题 课件 课程资料 考试 作业 发薪 信用卡 通勤 违章 交接 排班',
      ),
      _FeatureGroup(
        '记录与规划',
        Icons.edit_calendar_outlined,
        record,
        keywords: '记录 规划 待办 记账 目标 心愿 预算 足迹 旅行',
      ),
      _FeatureGroup(
        '首页信息',
        Icons.dashboard_outlined,
        info,
        keywords: '首页 信息 天气 油价 时间线 作息 地区 刷新',
      ),
      _FeatureGroup('家庭', Icons.home_outlined, family, keywords: '家庭 厨房 成员 家务'),
      _FeatureGroup(
        '系统',
        Icons.settings_suggest_outlined,
        system,
        keywords: '系统 回收站 设置 日历订阅 菜单',
      ),
      _FeatureGroup(
        '发现',
        Icons.explore_outlined,
        discover,
        keywords: '发现 功能地图 消息中心 公告',
      ),
    ];
  }

  /// 常用区当前生效项（供目录里的固定按钮判断是否已固定）。
  List<String> _effectiveFavorites() {
    final role = featureRoleOfScene(widget.state.sceneMode);
    final kitchen = _kitchenFlag.enabled;
    return resolveHomeFavorites(
      _favoriteSaved,
      allowed: (k) =>
          favoriteKeyAllowed(k, role: role, kitchenEnabled: kitchen),
      voiceFirst: HomeA11yPrefs.instance.voiceFirst,
    );
  }

  Future<void> _toggleFavorite(FeatureCatalogItem meta) async {
    final role = featureRoleOfScene(widget.state.sceneMode);
    final kitchen = _kitchenFlag.enabled;
    bool allowed(String k) => favoriteKeyAllowed(
          k,
          role: role,
          kitchenEnabled: kitchen,
        );
    final scope = homeFavoriteScopeId(_scopeId);
    final voiceFirst = HomeA11yPrefs.instance.voiceFirst;
    final current = _effectiveFavorites();
    String message;
    if (current.contains(meta.key)) {
      await removeHomeFavorite(
        scope,
        meta.key,
        allowed: allowed,
        voiceFirst: voiceFirst,
      );
      message = '已从常用移除：${meta.label}';
    } else {
      final res = await pinHomeFavorite(
        scope,
        meta.key,
        allowed: allowed,
        voiceFirst: voiceFirst,
      );
      if (res == HomeFavoritePinResult.full) {
        message = '常用已满 8 项，先在首页「我的常用」长按一项移除';
      } else if (res == HomeFavoritePinResult.unsupported) {
        message = '这个功能暂时不能固定到常用';
      } else if (res == HomeFavoritePinResult.already) {
        message = '「${meta.label}」已在常用里';
      } else {
        message = '已固定到常用：${meta.label}';
      }
    }
    final saved = await loadHomeFavorites(scope);
    if (!mounted) return;
    setState(() => _favoriteSaved = saved);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _removeFavoriteFromSheet(FeatureCatalogItem meta) async {
    final role = featureRoleOfScene(widget.state.sceneMode);
    final kitchen = _kitchenFlag.enabled;
    final scope = homeFavoriteScopeId(_scopeId);
    await removeHomeFavorite(
      scope,
      meta.key,
      allowed: (k) =>
          favoriteKeyAllowed(k, role: role, kitchenEnabled: kitchen),
      voiceFirst: HomeA11yPrefs.instance.voiceFirst,
    );
    final saved = await loadHomeFavorites(scope);
    if (!mounted) return;
    setState(() => _favoriteSaved = saved);
  }

  /// 长按「我的常用」胶囊：移除该常用项（排序/隐藏卡片请用首页「编辑」）。
  Future<void> _showFavoriteActions(FeatureCatalogItem meta) async {
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  meta.label,
                  style: Theme.of(sheetCtx)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  featurePurposeOf(meta),
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.4,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 48,
                  child: OutlinedButton.icon(
                    key: const ValueKey('favorite_remove_confirm'),
                    onPressed: () {
                      Navigator.of(sheetCtx).pop();
                      _removeFavoriteFromSheet(meta);
                    },
                    icon: const Icon(Icons.star_outline_rounded, size: 18),
                    label: const Text('从「我的常用」移除'),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '想调整卡片顺序或隐藏卡片，请点「我的常用」旁的「编辑」。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPinButton(FeatureCatalogItem meta) {
    final cs = Theme.of(context).colorScheme;
    final pinned = _effectiveFavorites().contains(meta.key);
    return IconButton(
      key: ValueKey('feature_dir_pin_${meta.key}'),
      tooltip: pinned ? '已在常用，点按取消' : '固定到常用',
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      onPressed: () => _toggleFavorite(meta),
      icon: Icon(
        pinned ? Icons.star_rounded : Icons.star_outline_rounded,
        size: 21,
        color: pinned ? cs.primary : cs.onSurfaceVariant,
      ),
    );
  }

  Widget _buildSectionHeader(String section, int count) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('all_features_group_$section'),
      padding: const EdgeInsets.fromLTRB(2, 14, 2, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(
              FeatureDirectorySections.iconOf(section),
              size: 16,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      section,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: cs.onSurface,
                        letterSpacing: 0.2,
                        height: 1.25,
                      ),
                    ),
                    Text(
                      '$count 项',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                  FeatureDirectorySections.subtitleOf(section),
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.3,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // 只有搜索和主动选择说明时才展开用途与操作。按行自然增高，长标题不裁切。
  final _scroll = ScrollController();
  static const _shortcuts = '常用与最近';
  void _selectSection(String? section) {
    FocusScope.of(context).unfocus();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _focusSection = section);
  }

  Widget _directoryGrid(List<_FeatureItem> entries, String role, List<String> favorites) {
    final cs = Theme.of(context).colorScheme;
    final font = MediaQuery.textScalerOf(context).scale(12);
    return LayoutBuilder(builder: (context, box) {
      final columns = (box.maxWidth / (font * 6)).floor().clamp(2, 6);
      final width = box.maxWidth / columns;
      return Wrap(
        runSpacing: 6,
        children: [
          for (final entry in entries)
            SizedBox(
              key: ValueKey('feature_dir_item_${entry.key}'),
              width: width,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: ValueKey('feature_dir_open_${entry.key}'),
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => _handleTap(entry),
                  onLongPress: entry.catalog == null ? null : () => _showInfo(entry, role),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 5),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Stack(clipBehavior: Clip.none, children: [
                        Container(
                          width: 36, height: 36,
                          decoration: BoxDecoration(
                            color: cs.primaryContainer, borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(entry.icon, size: 20, color: cs.onPrimaryContainer),
                        ),
                        if (favorites.contains(entry.key))
                          Positioned(right: -5, top: -3, child: CircleAvatar(
                            radius: 8, backgroundColor: cs.surface,
                            child: Icon(Icons.star_rounded, size: 15, color: cs.primary),
                          )),
                      ]),
                      const SizedBox(height: 4),
                      Text(entry.label, textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, height: 1.24, fontWeight: FontWeight.w600, color: cs.onSurface)),
                      if (!entry.appliesToRole(role))
                        Text('需切换模式', textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 11, color: cs.primary)),
                    ]),
                  ),
                ),
              ),
            ),
        ],
      );
    });
  }

  Future<void> _showInfo(_FeatureItem entry, String role) async {
    final meta = entry.catalog!;
    final pinned = _effectiveFavorites().contains(meta.key);
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(meta.label),
        content: SingleChildScrollView(child: Text(
          '${featurePurposeOf(meta)}\n\n适用：${featureConditionText(meta)}'
          '${meta.appliesTo(role) ? "" : "\n需切换模式"}',
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          if (isSupportedHomeFavorite(meta.key))
            TextButton(key: ValueKey('feature_dir_pin_${meta.key}'),
              onPressed: () => Navigator.pop(ctx, 'pin'), child: Text(pinned ? '取消固定' : '固定到常用')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'open'),
            child: Text(featureActionLabel(meta, kitchenEnabled: _kitchenFlag.enabled, metricsEnabled: true))),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'pin') await _toggleFavorite(meta);
    if (action == 'open') _handleTap(entry);
  }

  Widget _buildDirectoryTile(
    _FeatureItem entry,
    FeatureCatalogItem meta, {
    required bool applicable,
  }) {
    final cs = Theme.of(context).colorScheme;
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    final actionLabel = featureActionLabel(
      meta,
      kitchenEnabled: _kitchenFlag.enabled,
      metricsEnabled: true,
    );
    final isConfig = actionLabel == '配置';
    final actionButton = SizedBox(
      height: 48,
      child: isConfig
          ? OutlinedButton(
              key: ValueKey('feature_dir_open_${meta.key}'),
              onPressed: () => _handleTap(entry),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              child: Text(actionLabel),
            )
          : FilledButton.tonal(
              key: ValueKey('feature_dir_open_${meta.key}'),
              onPressed: () => _handleTap(entry),
              style: FilledButton.styleFrom(
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
              child: Text(actionLabel),
            ),
    );
    final pinButton =
        isSupportedHomeFavorite(meta.key) ? _buildPinButton(meta) : null;
    final title = Wrap(
      spacing: 6,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          meta.label,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
            height: 1.25,
          ),
        ),
        if (!applicable)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: cs.tertiaryContainer,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              '需切换模式',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: cs.onTertiaryContainer,
                height: 1.3,
              ),
            ),
          ),
      ],
    );
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        title,
        const SizedBox(height: 3),
        Text(
          featurePurposeOf(meta),
          style: TextStyle(
            fontSize: 12.5,
            height: 1.4,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 5),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1.5),
              child: Icon(
                Icons.fact_check_outlined,
                size: 12.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '适用：${featureConditionText(meta)}',
                key: ValueKey('feature_dir_condition_${meta.key}'),
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.35,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
    final iconBox = Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(meta.icon, size: 20, color: cs.onPrimaryContainer),
    );
    return Container(
      key: ValueKey('feature_dir_item_${meta.key}'),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      clipBehavior: Clip.antiAlias,
      // v2.3.1：整张目录卡都可点（旧入口点击标题即可打开；操作按钮/固定按钮在内层
      // 各自命中，不会重复触发）。水波纹需要 Material 承载，否则被卡片底色盖住。
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: () => _handleTap(entry),
          child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 8, 10),
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            final stacked = constraints.maxWidth < 292 || scale > 1.25;
            if (stacked) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      iconBox,
                      const SizedBox(width: 10),
                      Expanded(child: info),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      if (pinButton != null) pinButton,
                      actionButton,
                    ],
                  ),
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                iconBox,
                const SizedBox(width: 10),
                Expanded(child: info),
                const SizedBox(width: 6),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    actionButton,
                    if (pinButton != null) pinButton,
                  ],
                ),
              ],
            );
          },
        ),
      ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final groups = _groups();
    final q = _query.trim();

    // 稳定 key → 入口；同一 key 只认第一次登记。
    final byKey = <String, _FeatureItem>{};
    final uncatalogued = <_FeatureItem>[];
    for (final g in groups) {
      for (final it in g.items) {
        final meta = it.catalog;
        if (meta == null) {
          if (!uncatalogued.contains(it)) uncatalogued.add(it);
          continue;
        }
        byKey.putIfAbsent(meta.key, () => it);
      }
    }

    final role = featureRoleOfScene(widget.state.sceneMode);
    final kitchenEnabled = _kitchenFlag.enabled;
    final recentKeys = validRecentFeatureKeys(
      _recent,
      role: role,
      kitchenEnabled: kitchenEnabled,
      limit: _kRecentToolsMax,
    );
    final usage = validFeatureUsageCounts(
      _usage,
      role: role,
      kitchenEnabled: kitchenEnabled,
    );
    final favorites = _effectiveFavorites();
    final frequentKeys = usage.entries
        .where((e) => e.value >= kFeatureFrequentThreshold)
        .map((e) => e.key)
        .toList()
      ..sort((a, b) => (usage[b] ?? 0).compareTo(usage[a] ?? 0));

    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
    );

    final tabs = Wrap(
          alignment: WrapAlignment.spaceBetween,
          children: [
            for (final sec in <String?>[null, ...FeatureDirectorySections.order])
              TextButton(
                key: ValueKey(sec == null ? 'all_features_all_groups' : 'all_features_tab_$sec'),
                style: TextButton.styleFrom(
                  backgroundColor: _focusSection == sec ? cs.primaryContainer : Colors.transparent,
                  foregroundColor: _focusSection == sec ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(48, 36),
                ),
                onPressed: () => _selectSection(sec),
                child: Text(sec ?? '全部', style: const TextStyle(fontSize: 13)),
              ),
          ],
        );
    final pinTabs = MediaQuery.sizeOf(context).height > 480 &&
        MediaQuery.viewInsetsOf(context).bottom == 0 &&
        MediaQuery.textScalerOf(context).scale(13) < 17;
    final children = <Widget>[
      if (!pinTabs && q.isEmpty) tabs,
      TextField(
        key: const ValueKey('feature_directory_search'),
        controller: _searchCtrl,
        autofocus: widget.autoFocusSearch,
        textInputAction: TextInputAction.search,
        onChanged: (v) => setState(() {
          final wasEmpty = _query.trim().isEmpty;
          final nowEmpty = v.trim().isEmpty;
          _query = v;
          if (wasEmpty && !nowEmpty) {
            _savedFocusSection = _focusSection;
            _savedShowAll = _showAll;
            _hasSearchSnapshot = true;
            _focusSection = null;
          } else if (!wasEmpty && nowEmpty && _hasSearchSnapshot) {
            _focusSection = _savedFocusSection;
            _showAll = _savedShowAll;
            _hasSearchSnapshot = false;
          }
        }),
        style: const TextStyle(fontSize: 15),
        decoration: InputDecoration(
          hintText: '搜索功能、还卡、转账找不到',
          hintMaxLines: 2,
          isDense: true,
          filled: true,
          fillColor: cs.surfaceContainerLow,
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 20,
            color: cs.onSurfaceVariant,
          ),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 40,
            minHeight: 44,
          ),
          suffixIcon: _query.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空搜索',
                  onPressed: _clearQuery,
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 20,
                    color: cs.onSurfaceVariant,
                  ),
                ),
          suffixIconConstraints: const BoxConstraints(
            minWidth: 44,
            minHeight: 44,
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 13,
          ),
          border: fieldBorder,
          enabledBorder: fieldBorder,
          focusedBorder: fieldBorder.copyWith(
            borderSide: BorderSide(color: cs.primary, width: 1.4),
          ),
        ),
      ),
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
              '当前模式：${featureRoleModeLabel(role)}',
              key: const ValueKey('all_features_current_role'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: cs.onSurfaceVariant,
              ),
            ),
          if (q.isEmpty && _focusSection != _shortcuts)
          Tooltip(
            message: '切换网格 / 说明；仅本机按当前账号记住',
            child: TextButton.icon(
              key: const ValueKey('feature_layout_toggle'),
              onPressed: _toggleDetails,
              icon: Icon(_details ? Icons.grid_view_rounded : Icons.list_alt_rounded, size: 17),
              label: Text(_details ? '网格' : '说明'),
            ),
          ),
          if (q.isEmpty && _focusSection != _shortcuts)
          Tooltip(
            message: '包含其他角色的入口；仅本机按当前账号记住',
            child: FilterChip(
              key: const ValueKey('all_features_show_all'),
              label: const Text('显示全部'),
              selected: _showAll,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.padded,
              onSelected: _setShowAll,
            ),
          ),
        ],
      ),
      if (q.isEmpty && _focusSection != _shortcuts)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            '「显示全部 / 说明」仅本机记住，按当前账号保存',
            key: const ValueKey('feature_view_prefs_note'),
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
          ),
        ),
    ];

    if (q.isNotEmpty) {
      // 搜索直达：按功能登记的 label / 关键词 / 用途 / 同义词别名命中，跨角色提示条件。
      final hits = <_FeatureItem>[];
      final seen = <String>{};
      for (final meta in searchFeatureDirectory(
        q,
        kitchenEnabled: kitchenEnabled,
      )) {
        final entry = byKey[meta.key];
        if (entry != null && seen.add(meta.key)) hits.add(entry);
      }
      for (final it in uncatalogued) {
        if (it.matches(q.toLowerCase()) && seen.add(it.key)) hits.add(it);
      }
      if (hits.isEmpty) {
        children.add(_noResults(cs));
      } else {
        children.add(
          Padding(
            key: const ValueKey('all_features_search_count'),
            padding: const EdgeInsets.fromLTRB(2, 12, 2, 6),
            child: Text(
              '找到 ${hits.length} 项',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        );
        for (final entry in hits) {
          final meta = entry.catalog;
          if (meta == null) {
            children.add(_directoryGrid([entry], role, favorites));
            continue;
          }
          children.add(
            _buildDirectoryTile(
              entry,
              meta,
              applicable: meta.appliesTo(role),
            ),
          );
        }
      }
    } else {
      final focused = _focusSection;
      final sections = focused == _shortcuts ? const <String>[] : focused != null &&
              FeatureDirectorySections.order.contains(focused)
          ? <String>[focused]
          : FeatureDirectorySections.order;
      var shown = 0;
      for (final section in sections) {
        final items = featureDirectoryInSection(
          section,
          role: role,
          kitchenEnabled: kitchenEnabled,
          includeOtherRoles: _showAll,
        );
        final entries = <_FeatureItem>[
          for (final meta in items)
            if (byKey[meta.key] != null) byKey[meta.key]!,
        ];
        if (section == FeatureDirectorySections.personal) {
          const first = ['quick_expense','quick_todo','ask_ai','today_briefing',
            'music_library','reader_library','image_extract','wish_package'];
          final rest = entries.where((e) => !first.contains(e.key)).toList();
          entries
            ..clear()
            ..addAll([for (final key in first) if (items.any((m) => m.key == key) && byKey[key] != null) byKey[key]!])
            ..addAll(rest);
          for (final it in uncatalogued) {
            if (!entries.contains(it)) entries.add(it);
          }
        }
        if (entries.isEmpty) continue;
        shown += entries.length;
        children.add(_buildSectionHeader(section, entries.length));
        if (!_details) {
          children.add(_directoryGrid(entries, role, favorites));
          continue;
        }
        for (final entry in entries) {
          final meta = entry.catalog;
          if (meta == null) {
            children.add(_directoryGrid([entry], role, favorites));
            continue;
          }
          children.add(
            _buildDirectoryTile(
              entry,
              meta,
              applicable: meta.appliesTo(role),
            ),
          );
        }
      }
      if (shown == 0 && focused != _shortcuts) children.add(_noResults(cs));
      if (focused == _shortcuts) {
      if (favorites.isEmpty && frequentKeys.isEmpty && recentKeys.isEmpty) {
        children.add(const Text('还没有常用工具。长按网格中的图标即可固定。'));
      }
      if (favorites.isNotEmpty) {
        children.add(const _SheetSectionTitle('我的常用', icon: Icons.star_rounded));
        children.add(
          Wrap(
            key: const ValueKey('all_features_favorites'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final key in favorites)
                if (byKey[key] != null)
                  _favoriteChip(cs, byKey[key]!, byKey[key]!.catalog!),
            ],
          ),
        );
        children.add(
          Text(
            '长按常用项可以移除，长按网格图标可管理常用。',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.35,
              color: cs.onSurfaceVariant,
            ),
          ),
        );
      }
      if (frequentKeys.isNotEmpty) {
        children.add(
          const _SheetSectionTitle('常用', icon: Icons.local_fire_department_outlined),
        );
        children.add(
          Wrap(
            key: const ValueKey('all_features_frequent'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final key in frequentKeys)
                if (byKey[key] != null) _recentChip(cs, byKey[key]!),
            ],
          ),
        );
      }
      if (recentKeys.isNotEmpty) {
        children.add(const _SheetSectionTitle('最近使用', icon: Icons.history_rounded));
        children.add(
          Wrap(
            key: const ValueKey('all_features_recent'),
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final key in recentKeys)
                if (byKey[key] != null) _recentChip(cs, byKey[key]!),
            ],
          ),
        );
      }
      // 智能生活已逐项注册到分组与搜索，避免重复铺第二遍。
      }
    }

    children.add(const SizedBox(height: 8));
    children.add(
      Text(
        widget.state.isConfigured
            ? '数据会自动同步到你的 LifeOS 服务端'
            : '尚未连接服务端，部分内容可能为空',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
    );

    return _HomeSheetBody(
      title: _focusSection == _shortcuts ? '常用与最近' : '全部功能',
      controller: _scroll,
      tabs: pinTabs && q.isEmpty ? tabs : null,
      action: q.isNotEmpty ? null : IconButton(
        key: const ValueKey('directory_shortcuts'),
        tooltip: _focusSection == _shortcuts ? '返回目录' : '常用与最近',
        icon: Icon(_focusSection == _shortcuts ? Icons.grid_view_rounded : Icons.star_outline_rounded),
        onPressed: () => _selectSection(_focusSection == _shortcuts ? null : _shortcuts),
      ),
      subtitle: q.isEmpty && !_details && _focusSection != _shortcuts && pinTabs ? '点按打开，长按看用途或固定到常用' : null,
      maxHeightFactor: widget.asPage ? 1.0 : 0.88,
      children: children,
    );
  }

  /// 「最近使用」小块：圆角胶囊换行排列，点按同样记录并打开；高度 ≥ 48dp。
  Widget _recentChip(ColorScheme cs, _FeatureItem item) {
    return Material(
      color: cs.surfaceContainerLow,
      shape: StadiumBorder(
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('feature_recent_${item.key}'),
        onTap: () => _handleTap(item),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(item.icon, size: 16, color: cs.primary),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 「我的常用」胶囊：点按打开，长按弹出移除操作；高度 ≥ 48dp。
  Widget _favoriteChip(
    ColorScheme cs,
    _FeatureItem item,
    FeatureCatalogItem meta,
  ) {
    return Material(
      color: cs.primaryContainer.withValues(alpha: 0.55),
      shape: StadiumBorder(
        side: BorderSide(color: cs.primary.withValues(alpha: 0.25)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('feature_favorite_${meta.key}'),
        onTap: () => _handleTap(item),
        onLongPress: () => _showFavoriteActions(meta),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(item.icon, size: 16, color: cs.onPrimaryContainer),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    homeFavoriteLabel(
                      meta.key,
                      voiceFirst: HomeA11yPrefs.instance.voiceFirst,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 搜索无结果：一句提示 + 下一步建议（不显示空网格）。
  Widget _noResults(ColorScheme cs) {
    final raw = _query.trim();
    final runes = raw.runes.toList(growable: false);
    final shown = runes.length > 18
        ? '${String.fromCharCodes(runes.take(18))}…'
        : raw;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 26, horizontal: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.search_off_rounded, size: 36, color: cs.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            raw.isEmpty ? '当前模式下暂时没有可展示的功能' : '没有找到「$shown」相关的功能',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            raw.isEmpty ? '试试点右上角「显示全部」' : '换个说法试试，例如「还卡」「考试」「转账找不到」',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.4,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}


class _FeatureGrid extends StatelessWidget {
  final List<_FeatureItem> items;
  const _FeatureGrid({required this.items});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = MediaQuery.textScalerOf(context).scale(1.0);
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final cols = constraints.maxWidth < 310 || ts > 1.5 ? 3 : 4;
        final labelH = ts * 13 * 1.3;
        final extent = 40 + 6 + labelH + 12;
        return GridView.count(
          crossAxisCount: cols,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          mainAxisExtent: extent < 80 ? 80 : extent,
          children: [
            for (final f in items)
              Material(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: f.onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: cs.primaryContainer.withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(13),
                          ),
                          child: Icon(
                            f.icon,
                            size: 20,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Flexible(
                          child: Text(
                            f.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              height: 1.2,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 2. 天气详情
// ---------------------------------------------------------------------------

/// 天气详情弹层。[current] 为首页直连 Open-Meteo 拿到的结构化天气（可为空：
/// 此时只展示简报里的天气文字）。
Future<void> showHomeWeatherSheet(
  BuildContext context,
  AppState state, {
  WeatherNow? current,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (_) => _HomeWeatherSheet(state: state, current: current),
  );
}

/// 天气详情弹层内容（改成 StatefulWidget：弹层里可以直接点「使用当前定位」，
/// 切换成功后用真实坐标在本弹层内重新拉天气；关掉再开时首屏仍由首页传进来的 [current] 决定）。
class _HomeWeatherSheet extends StatefulWidget {
  const _HomeWeatherSheet({required this.state, this.current});

  final AppState state;
  final WeatherNow? current;

  @override
  State<_HomeWeatherSheet> createState() => _HomeWeatherSheetState();
}

class _HomeWeatherSheetState extends State<_HomeWeatherSheet> {
  WeatherNow? _current;
  Future<List<String>>? _outlook;
  String? _forecastCity;
  bool _locating = false;
  bool _loadingWeather = false;
  String? _status;
  bool _statusIsError = false;

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    _current = widget.current;
    state.addListener(_onStateChanged);
  }

  @override
  void dispose() {
    state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _setStatus(String message, {required bool isError}) {
    _status = message;
    _statusIsError = isError;
  }

  /// 「使用当前定位」：经 AppState 申请权限并切换到当前位置（持久化 lat/lng），
  /// 成功后在弹层内按真实坐标重拉天气；失败把中文原因展示在按钮下方（SnackBar 同时排队）。
  Future<void> _useCurrentLocation() async {
    if (_locating) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() {
      _locating = true;
      _status = null;
    });
    String? error;
    try {
      error = await state.useCurrentLocation(refreshBriefing: false);
    } catch (_) {
      error = '定位失败，请稍后重试';
    }
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _locating = false;
        _setStatus(error!, isError: true);
      });
      messenger?.showSnackBar(SnackBar(content: Text(error)));
      return;
    }
    final region = state.region;
    final lat = region.lat;
    final lng = region.lng;
    WeatherNow? weather;
    if (lat != null && lng != null) {
      // 旧地区的天气不再展示：先切到加载态，拿到新坐标的天气后再替换。
      setState(() {
        _current = null;
        _loadingWeather = true;
      });
      weather = await WeatherService.instance.fetch(
        query: '',
        label: region.label,
        region: region.province,
        lat: lat,
        lng: lng,
      );
    } else {
      weather = _current;
    }
    if (!mounted) return;
    final ok = weather != null;
    final message = ok ? '已切换为当前位置' : '已切换为当前位置，天气暂时获取失败，请稍后重试';
    setState(() {
      _current = weather;
      _loadingWeather = false;
      _locating = false;
      _setStatus(message, isError: !ok);
    });
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final briefing = state.briefing;
    final tip = (briefing?['weather_tip'] ?? '').toString().trim();
    final briefDate = homeDateShort(briefing?['brief_date']);
    final busy = state.isSyncing || state.isGeneratingBriefing || _locating;
    final w = _current;
    final detail = w?.detailLine ?? '';
    final range = w?.rangeText ?? '';
    return _HomeSheetBody(
      title: '天气',
      subtitle: w != null && w.placeLabel.isNotEmpty
          ? w.placeLabel
          : state.region.label,
      children: [
        _SheetCard(
          child: _loadingWeather && w == null
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text(
                        '正在获取当前位置的天气…',
                        style: TextStyle(
                          fontSize: 14.5,
                          height: 1.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                )
              : w == null
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(13),
                      ),
                      child: Icon(
                        Icons.wb_sunny_outlined,
                        size: 22,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tip.isEmpty ? '暂无天气信息' : tip,
                            style: const TextStyle(
                              fontSize: 15,
                              height: 1.55,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            briefDate.isEmpty
                                ? '天气随每日简报一起更新'
                                : '简报日期 $briefDate',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Text(
                          w.tempText,
                          style: TextStyle(
                            fontSize: 40,
                            fontWeight: FontWeight.w800,
                            height: 1.05,
                            color: cs.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                w.condition,
                                style: const TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              if (range.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  '今日 $range',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Text(
                          w.updateText,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    if (detail.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        detail,
                        style: const TextStyle(
                          fontSize: 13.5,
                          height: 1.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      '数据来自 Open-Meteo 实时接口（无需密钥）· 温度单位 °C',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
        ),
        if(state.region.cityQuery.trim().isNotEmpty) _SheetCard(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          TextButton.icon(icon:const Icon(Icons.cloud_outlined),label:Text('${state.region.cityQuery} · 逐时与三日预报'),onPressed:()=>setState((){
            _forecastCity=state.region.cityQuery;
            _outlook=WeatherService.instance.cityOutlook(_forecastCity!);
          })),
          if(_outlook!=null&&_forecastCity==state.region.cityQuery)FutureBuilder<List<String>>(future:_outlook,builder:(ctx,snap){
            if(snap.connectionState!=ConnectionState.done)return const LinearProgressIndicator();
            if(snap.data?.isNotEmpty!=true)return const Text('暂未取得预报，点上方重试');
            return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              for(final line in snap.data!)Padding(padding:const EdgeInsets.symmetric(vertical:4),child:Text(line)),
              const Text('Open-Meteo · 城市预报',style:TextStyle(fontSize:11))]);
          }),
        ])),
        if (tip.isNotEmpty) ...[
          const SizedBox(height: 10),
          _SheetCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '简报里的天气',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  tip,
                  style: const TextStyle(
                    fontSize: 14,
                    height: 1.55,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  briefDate.isEmpty ? '天气随每日简报一起更新' : '简报日期 $briefDate（生成时的快照）',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 4),
        _sheetActionButton(
          label: _locating ? '正在定位…' : '使用当前定位（实时天气）',
          onPressed: _locating ? null : _useCurrentLocation,
        ),
        const SizedBox(height: 8),
        _sheetActionButton(
          label: busy ? '正在刷新…' : '刷新天气与简报',
          filled: true,
          onPressed: busy ? null : () => state.syncAll(),
        ),
        if (_status != null) ...[
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                _statusIsError
                    ? Icons.error_outline
                    : Icons.check_circle_outline,
                size: 17,
                color: _statusIsError ? cs.error : cs.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _status!,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.45,
                    color: _statusIsError ? cs.error : cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 3. 今日完整时间线
// ---------------------------------------------------------------------------

Future<void> showHomeTimelineSheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) => AnimatedBuilder(
      animation: state,
      builder: (ctx, _) {
        final cs = Theme.of(ctx).colorScheme;
        final now = DateTime.now();
        const wNames = ['一', '二', '三', '四', '五', '六', '日'];
        final courses = state.todayCourses;
        final next = state.nextCourseToday;
        final nowCourse = state.nowCourseToday;
        final exams = state.upcomingExams.take(3).toList();
        final nextId = next?['id']?.toString();
        final nowId = nowCourse?['id']?.toString();
        return _HomeSheetBody(
          title: '今日时间线',
          subtitle:
              '${now.month}月${now.day}日 · 周${wNames[now.weekday - 1]} · 第${state.currentWeekNumber}周'
              '${state.isTodayHoliday ? ' · 节假日' : ''}',
          children: [
            if (courses.isEmpty)
              _SheetEmpty(
                icon: Icons.free_breakfast_outlined,
                title: '今天没有课程安排',
                hint: state.isTodayHoliday
                    ? '今天是法定节假日，好好休息。'
                    : '可到完整课表查看本周其他安排。',
              )
            else ...[
              _SheetSectionTitle('今日课程（${courses.length} 节）'),
              for (final c in courses)
                _SheetCard(
                  color: c['id']?.toString() == nowId
                      ? cs.primaryContainer.withValues(alpha: 0.55)
                      : (c['id']?.toString() == nextId
                            ? cs.secondaryContainer.withValues(alpha: 0.5)
                            : null),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 96,
                        child: Text(
                          courseTimeRange(c),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: cs.primary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (c['name'] ?? '未命名课程').toString(),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                if ((c['location'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty)
                                  (c['location'] ?? '').toString().trim(),
                                if ((c['teacher'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty)
                                  (c['teacher'] ?? '').toString().trim(),
                                if (c['id']?.toString() == nowId)
                                  '正在上课'
                                else if (c['id']?.toString() == nextId)
                                  '下一节',
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            if (exams.isNotEmpty) ...[
              _SheetSectionTitle('近期考试'),
              for (final e in exams)
                _SheetCard(
                  child: Row(
                    children: [
                      Icon(Icons.event_outlined, size: 18, color: cs.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          (e['name'] ?? '考试').toString(),
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Text(
                        homeDateShort(e['exam_date'], monthDay: true),
                        style: TextStyle(
                          fontSize: 13,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 4),
            _sheetActionButton(
              label: '打开完整课表',
              filled: true,
              onPressed: () =>
                  _replaceSheetWithPage(sheetCtx, SchedulePage(state: state)),
            ),
          ],
        );
      },
    ),
  );
}

// ---------------------------------------------------------------------------
// 4. 待核账
// ---------------------------------------------------------------------------

Future<void> showHomeVerifySheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) => AnimatedBuilder(
      animation: state,
      builder: (ctx, _) {
        final cs = Theme.of(ctx).colorScheme;
        final pending = homePendingTransactions(state);
        return _HomeSheetBody(
          title: '待核账',
          subtitle: pending.isEmpty
              ? '当前没有待确认的流水'
              : '${pending.length} 笔待确认，确认后才计入本月支出',
          children: [
            if (pending.isEmpty)
              const _SheetEmpty(
                icon: Icons.fact_check_outlined,
                title: '暂无待核账',
                hint: '记账后如有待确认支出，会出现在这里，确认后计入预算。',
              )
            else
              for (final tx in pending)
                _SheetCard(
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (tx['note'] ?? '').toString().trim().isNotEmpty
                                  ? (tx['note'] ?? '').toString().trim()
                                  : (tx['category'] ?? '支出').toString(),
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '${(tx['category'] ?? '其他')} · ${homeDateShort(tx['occurred_at'] ?? tx['created_at'])}',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '¥${_money((tx['amount'] as num?)?.toDouble())}',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 48,
                        child: FilledButton.tonal(
                          onPressed: () async {
                            final messenger = ScaffoldMessenger.maybeOf(ctx);
                            try {
                              await state.confirmTransaction(tx);
                              messenger?.showSnackBar(
                                const SnackBar(content: Text('已确认入账')),
                              );
                            } catch (e) {
                              messenger?.showSnackBar(
                                SnackBar(content: Text('确认失败：$e')),
                              );
                            }
                          },
                          child: const Text('确认'),
                        ),
                      ),
                    ],
                  ),
                ),
            const SizedBox(height: 4),
            _sheetActionButton(
              label: '去记账页查看全部流水',
              filled: true,
              onPressed: () =>
                  _replaceSheetWithPage(sheetCtx, ActionPage(state: state)),
            ),
          ],
        );
      },
    ),
  );
}

// ---------------------------------------------------------------------------
// 5. 预算与今日作息
// ---------------------------------------------------------------------------

Future<void> showHomeBudgetSheet(
  BuildContext context,
  AppState state, {
  required Future<void> Function() onAddMetric,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) => AnimatedBuilder(
      animation: state,
      builder: (ctx, _) {
        final cs = Theme.of(ctx).colorScheme;
        final month = state.currentMonthKey;
        final rows = state.budgets
            .where((b) => (b['month'] ?? '').toString() == month)
            .toList();
        final spentMap = state.currentMonthExpenseByCategory;
        final total = homeMonthBudgetTotal(state);
        final spent = homeMonthSpent(state);
        final ratio = total > 0 ? (spent / total) : 0.0;
        final over = total > 0 && spent > total;
        final latest = state.metrics.isNotEmpty ? state.metrics.first : null;
        String minutesText(dynamic raw) {
          final m = int.tryParse((raw ?? '').toString());
          if (m == null) return '—';
          return m >= 60 ? '${m ~/ 60}h${m % 60}m' : '${m}m';
        }

        return _HomeSheetBody(
          title: '预算与作息',
          subtitle: '$month · 预算只统计已确认支出',
          children: [
            _SheetCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '本月预算',
                        style: TextStyle(
                          fontSize: 13,
                          color: cs.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        total > 0
                            ? '已用 ${(ratio * 100).clamp(0, 999).round()}%'
                            : '尚未设置',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: over ? cs.error : cs.primary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    total > 0
                        ? '¥${_money(spent)} / ¥${_money(total)}'
                        : '¥${_money(spent)}',
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: total > 0 ? ratio.clamp(0.0, 1.0) : 0,
                      minHeight: 8,
                      backgroundColor: cs.surfaceContainerHighest,
                      color: over ? cs.error : cs.primary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    total > 0
                        ? (over
                              ? '已超支 ¥${_money(spent - total)}'
                              : '剩余 ¥${_money(total - spent)}')
                        : '还没有设置本月预算，可到趋势与预算页设置。',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: over ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (rows.any((b) => (b['category'] ?? '').toString() != '总预算')) ...[
              _SheetSectionTitle('分类预算'),
              for (final b in rows)
                if ((b['category'] ?? '').toString() != '总预算')
                  Builder(
                    builder: (_) {
                      final cat = (b['category'] ?? '其他').toString();
                      final budget = (b['amount'] as num?)?.toDouble() ?? 0;
                      final used = (spentMap[cat] as num?)?.toDouble() ?? 0;
                      final p = budget > 0 ? used / budget : 0.0;
                      final isOver = budget > 0 && used > budget;
                      return _SheetCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    cat,
                                    style: const TextStyle(
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Text(
                                  '¥${_money(used)} / ¥${_money(budget)}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isOver
                                        ? cs.error
                                        : cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: p.clamp(0.0, 1.0),
                                minHeight: 6,
                                backgroundColor: cs.surfaceContainerHighest,
                                color: isOver ? cs.error : cs.primary,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
            ],
            _SheetSectionTitle('今日作息'),
            _SheetCard(
              child: Row(
                children: [
                  Icon(Icons.bedtime_outlined, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      latest == null
                          ? '还没有作息记录'
                          : '睡眠 ${minutesText(latest['sleep_duration_min'])} · 屏幕 ${minutesText(latest['screen_time_min'])}'
                                '${(latest['metric_date'] ?? '').toString().isNotEmpty ? ' · ${homeDateShort(latest['metric_date'], monthDay: true)}' : ''}',
                      style: const TextStyle(fontSize: 13.5, height: 1.4),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    onPressed: () => onAddMetric(),
                    child: const Text('补录'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            _sheetActionButton(
              label: '查看趋势与完整预算',
              filled: true,
              onPressed: () =>
                  _replaceSheetWithPage(sheetCtx, TrendsPage(state: state)),
            ),
          ],
        );
      },
    ),
  );
}

// ---------------------------------------------------------------------------
// 6. 待取件
// ---------------------------------------------------------------------------

Future<void> showHomePickupSheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (sheetCtx) => AnimatedBuilder(
      animation: state,
      builder: (ctx, _) {
        final cs = Theme.of(ctx).colorScheme;
        final packages = homePickupPackages(state);
        return _HomeSheetBody(
          title: '待取件',
          subtitle: packages.isEmpty
              ? '当前没有待取件包裹'
              : '${packages.length} 件快递等待签收',
          children: [
            if (packages.isEmpty)
              const _SheetEmpty(
                icon: Icons.local_shipping_outlined,
                title: '暂无待取件',
                hint: '在「心愿与快递」里添加快递单号后，待取件会出现在这里。',
              )
            else
              for (final p in packages)
                _SheetCard(
                  child: Row(
                    children: [
                      Icon(
                        Icons.inventory_2_outlined,
                        size: 20,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (p['title'] ?? '包裹').toString(),
                              style: const TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              [
                                if ((p['carrier'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty)
                                  (p['carrier'] ?? '').toString().trim(),
                                if ((p['tracking_no'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty)
                                  (p['tracking_no'] ?? '').toString().trim(),
                                if ((p['notes'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty)
                                  (p['notes'] ?? '').toString().trim(),
                              ].join(' · '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新物流',
                        onPressed: () async {
                          final messenger = ScaffoldMessenger.maybeOf(ctx);
                          try {
                            await state.refreshPackageTracking(p);
                            messenger?.showSnackBar(
                              const SnackBar(content: Text('已刷新物流信息')),
                            );
                          } catch (e) {
                            messenger?.showSnackBar(
                              SnackBar(content: Text('刷新物流失败：$e')),
                            );
                          }
                        },
                        icon: const Icon(Icons.refresh_rounded, size: 20),
                      ),
                    ],
                  ),
                ),
            const SizedBox(height: 4),
            _sheetActionButton(
              label: '打开心愿与快递',
              filled: true,
              onPressed: () => _replaceSheetWithPage(
                sheetCtx,
                PersonalExtrasPage(state: state, initialTab: 2),
              ),
            ),
          ],
        );
      },
    ),
  );
}

/// 按 [FeatureCatalogItem.key] 打开对应目标页面/动作（供功能地图与全部功能复用）。
/// 返回 true 表示已触发真实目标；`feature_map` 本身不递归打开，返回 false。
bool openFeatureCatalogItem(
  BuildContext context, {
  required AppState state,
  required String featureKey,
  KitchenFeatureFlag? kitchenFlag,
  VoidCallback? onOpenSettings,
  VoidCallback? onOpenDrawer,
}) {
  void push(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  switch (featureKey) {
    case 'feature_map':
      return false;
    case 'travel_map':
      push(TravelPage(state: state));
      return true;
    case 'quick_expense':
      push(ActionPage(state: state, initialTab: 1));
      return true;
    case 'quick_todo':
      push(ActionPage(state: state, initialTab: 0));
      return true;
    case 'ask_ai':
      push(AiChatPage(state: state));
      return true;
    case 'today_briefing':
      push(BriefingDetailPage(state: state));
      return true;
    case 'todo_goals':
      push(ActionPage(state: state));
      return true;
    case 'wish_package':
      push(PersonalExtrasPage(state: state, initialTab: 2));
      return true;
    case 'trends_budget':
      push(TrendsPage(state: state));
      return true;
    case 'switch_region':
      showRegionPickerSheet(context, state.region).then((chosen) {
        if (chosen != null) {
          state.selectRegion(chosen, refreshBriefing: true);
        }
      });
      return true;
    case 'oil_price':
      showOilPriceDetailSheet(context, state);
      return true;
    case 'weather_detail':
      showHomeWeatherSheet(context, state);
      return true;
    case 'today_timeline':
      showHomeTimelineSheet(context, state);
      return true;
    case 'add_metric':
    case 'health_trends':
      push(HealthPage(state: state));
      return true;
    case 'refresh_now':
      state.syncAll();
      return true;
    case 'auto_record_guide':
      push(const AutoRecordGuidePage());
      return true;
    case 'price_tracker':
      push(const WishlistPage());
      return true;
    case 'anniversary':
      push(const AnniversaryPage());
      return true;
    case 'ai_report':
      push(ReportCenterPage(state: state));
      return true;
    case 'txn_rules':
      push(const TxnRulesPage());
      return true;
    case 'asset_depreciation':
      push(AssetsDepreciationPage(state: state));
      return true;
    case 'reconcile':
      push(ReconcilePage(state: state));
      return true;
    case 'fixed_costs':
      push(FixedCostsPage(state: state));
      return true;
    case 'week_view':
      push(WeekViewPage(state: state));
      return true;
    case 'home_preferences':
      push(HomePreferencesPage(state: state));
      return true;
    case 'recycle_bin':
      push(RecycleBinPage(state: state));
      return true;
    case 'calendar_subscribe':
      push(CalendarSubscribePage(state: state));
      return true;
    case 'settings':
      if (onOpenSettings != null) {
        onOpenSettings();
        return true;
      }
      push(HomePreferencesPage(state: state));
      return true;
    case 'drawer_menu':
      if (onOpenDrawer != null) {
        onOpenDrawer();
        return true;
      }
      openFeatureDirectoryPage(context, state: state, kitchenFlag: kitchenFlag);
      return true;
    case 'message_center':
      push(MessageCenterPage(state: state));
      return true;
    case 'life_plan':
      push(LifePlannerPage(state: state));
      return true;
    case 'subscriptions':
      push(SubscriptionsPage(state: state));
      return true;
    case 'social_insurance':
      push(SocialInsurancePage(state: state));
      return true;
    case 'budget_period':
      push(BudgetPeriodPage(state: state));
      return true;
    case 'bill_import':
      push(BillImportPage(state: state));
      return true;
    case 'gifts':
      push(GiftsPage(state: state));
      return true;
    case 'grade_gpa':
      push(PersonalExtrasPage(state: state, initialTab: 1));
      return true;
    case 'campus_cards':
      push(CampusCardsPage(state: state));
      return true;
    case 'exam_nodes':
      push(SchedulePage(state: state, initialTab: 1));
      return true;
    case 'rental_contracts':
      push(RentalContractsPage(state: state));
      return true;
    case 'loans':
      push(LoansPage(state: state));
      return true;
    case 'vehicles':
    case 'vehicle_violations':
      push(VehiclesPage(state: state));
      return true;
    case 'insurance_policies':
      push(InsurancePoliciesPage(state: state));
      return true;
    case 'savings_goals':
      push(SavingsGoalsPage(state: state));
      return true;
    case 'trip_import':
      push(TripImportPage(state: state));
      return true;
    case 'homework_helper':
      push(HomeworkPage(state: state));
      return true;
    case 'schedule_all':
      push(SchedulePage(state: state));
      return true;
    case 'course_materials':
      push(CourseMaterialsPage(state: state));
      return true;
    case 'mistake_book':
      push(MistakeBookPage(state: state));
      return true;
    case 'student_schedule':
      push(StudentSchedulePage(state: state));
      return true;
    case 'handoffs':
      push(HandoffsPage(state: state));
      return true;
    case 'work_reminders':
      push(WorkRemindersPage(state: state));
      return true;
    case 'work_shift':
      push(ShiftPage(state: state));
      return true;
    case 'family_hub':
      push(FamilyHubPage(state: state));
      return true;
    case 'family_kitchen':
      push(KitchenPage(state: state));
      return true;
    case 'family_space':
      push(FamilyPage(state: state));
      return true;
    case 'family_album':
      push(FamilyAlbumPage(state: state));
      return true;
    case 'family_chat':
      push(FamilyChatPage(state: state));
      return true;
    case 'family_medication':
      push(MedicationPage(state: state));
      return true;
    case 'handover_notes':
      push(HandoverNotesPage(state: state));
      return true;
    case 'focus_timer':
      push(FocusPage(state: state));
      return true;
    case 'music_library':
      push(MusicLibraryPage(state: state));
      return true;
    case 'reader_library':
      push(ReaderLibraryPage(state: state));
      return true;
    case 'image_extract':
      push(const ImageExtractPage());
      return true;
    default:
      return false;
  }
}
