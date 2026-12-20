import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../pages/action_page.dart';
import '../../pages/briefing_detail_page.dart';
import '../../pages/calendar_subscribe_page.dart';
import '../../pages/family_album_page.dart';
import '../../pages/family_hub_page.dart';
import '../../pages/family_page.dart';
import '../../pages/focus_page.dart';
import '../../pages/kitchen_page.dart';
import '../../pages/personal_extras_page.dart';
import '../../pages/recycle_bin_page.dart';
import '../../pages/schedule_page.dart';
import '../../pages/travel_page.dart';
import '../../pages/trends_page.dart';
import '../../services/app_state.dart';
import '../../services/weather_service.dart';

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
    final date = (a['due_date'] ?? '9999')
        .toString()
        .compareTo((b['due_date'] ?? '9999').toString());
    return date != 0
        ? date
        : (b['created_at'] ?? '').toString().compareTo((a['created_at'] ?? '').toString());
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
  final anchor = DateTime.tryParse((chore['week_anchor'] ?? '').toString()) ?? today;
  final weeksPassed = today.difference(anchor).inDays ~/ 7;
  return members[((weeksPassed % members.length) + members.length) % members.length];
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

  const _HomeSheetBody({
    required this.title,
    this.subtitle,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final maxH = MediaQuery.sizeOf(context).height * 0.88;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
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
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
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
  const _SheetEmpty({required this.icon, required this.title, required this.hint});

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
            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant, height: 1.4),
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
  const _FeatureItem(
    this.icon,
    this.label,
    this.onTap, {
    this.keywords = '',
  });

  bool matches(String query) =>
      label.toLowerCase().contains(query) ||
      keywords.toLowerCase().contains(query);
}

class _FeatureGroup {
  final String title;
  final IconData icon;
  final String keywords;
  final List<_FeatureItem> items;
  const _FeatureGroup(
    this.title,
    this.icon,
    this.items, {
    this.keywords = '',
  });

  bool matches(String query) =>
      title.toLowerCase().contains(query) ||
      keywords.toLowerCase().contains(query);
}

/// 「最近使用」的本地持久化 key：最多记录 [_kRecentToolsMax] 个入口 label，
/// 最近点过的排最前，重复点击只提前不去重丢失。
const String kRecentToolsPrefsKey = 'recent_tools_v1';
const int _kRecentToolsMax = 6;

/// 全部功能入口面板。首页极简档、紧凑档的「全部」按钮都打开它，保证功能入口不丢失。
/// 面板内容见 [_AllFeaturesSheet]：搜索框 +「最近使用」+ 带分组图标的四组网格。
Future<void> showHomeAllFeaturesSheet(
  BuildContext context, {
  required AppState state,
  required VoidCallback onQuickExpense,
  required VoidCallback onQuickTodo,
  required VoidCallback onOpenAsk,
  required VoidCallback onPickRegion,
  required VoidCallback onOpenOilDetail,
  required VoidCallback onOpenWeather,
  required VoidCallback onOpenTimeline,
  required VoidCallback onAddMetric,
  VoidCallback? onOpenSettings,
  VoidCallback? onOpenFamily,
  VoidCallback? onOpenDrawer,
  Future<void> Function()? onRefresh,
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
        ),
      );
    },
  );
}

class _AllFeaturesSheet extends StatefulWidget {
  final AppState state;
  final VoidCallback onQuickExpense;
  final VoidCallback onQuickTodo;
  final VoidCallback onOpenAsk;
  final VoidCallback onPickRegion;
  final VoidCallback onOpenOilDetail;
  final VoidCallback onOpenWeather;
  final VoidCallback onOpenTimeline;
  final VoidCallback onAddMetric;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenFamily;
  final VoidCallback? onOpenDrawer;
  final Future<void> Function()? onRefresh;

  const _AllFeaturesSheet({
    required this.state,
    required this.onQuickExpense,
    required this.onQuickTodo,
    required this.onOpenAsk,
    required this.onPickRegion,
    required this.onOpenOilDetail,
    required this.onOpenWeather,
    required this.onOpenTimeline,
    required this.onAddMetric,
    required this.onOpenSettings,
    required this.onOpenFamily,
    required this.onOpenDrawer,
    required this.onRefresh,
  });

  @override
  State<_AllFeaturesSheet> createState() => _AllFeaturesSheetState();
}

class _AllFeaturesSheetState extends State<_AllFeaturesSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  List<String> _recent = const <String>[];

  @override
  void initState() {
    super.initState();
    _loadRecent();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  /// 读取 `recent_tools_v1`：只保留当前仍存在的入口 label，去重并截到 6 个。
  Future<void> _loadRecent() async {
    List<String> saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      saved = prefs.getStringList(kRecentToolsPrefsKey) ?? const <String>[];
    } catch (e) {
      debugPrint('读取 $kRecentToolsPrefsKey 失败：$e');
      return;
    }
    if (!mounted) return;
    final known = <String>{
      for (final g in _groups())
        for (final it in g.items) it.label,
    };
    final valid = <String>[];
    for (final label in saved) {
      if (known.contains(label) && !valid.contains(label)) valid.add(label);
      if (valid.length >= _kRecentToolsMax) break;
    }
    if (valid.isEmpty) return;
    setState(() => _recent = valid);
  }

  void _remember(String label) {
    final next = <String>[
      label,
      ..._recent.where((l) => l != label),
    ].take(_kRecentToolsMax).toList(growable: false);
    setState(() => _recent = next);
    _saveRecent(next);
  }

  void _saveRecent(List<String> labels) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(kRecentToolsPrefsKey, labels);
    } catch (e) {
      // 本地存储不可用时忽略：最近使用只是快捷方式，不影响入口本身。
      debugPrint('保存 $kRecentToolsPrefsKey 失败：$e');
    }
  }

  /// 点任何入口（网格或「最近使用」）都先记录再执行原回调 / 跳转。
  void _handleTap(_FeatureItem item) {
    _remember(item.label);
    item.onTap();
  }

  void _clearQuery() {
    _searchCtrl.clear();
    setState(() => _query = '');
  }

  /// 四组入口清单。顺序即面板展示顺序：
  /// 1 记录与规划（第一格「足迹地图」）/ 2 首页信息 / 3 家庭（保留「家庭厨房」）/ 4 系统（首格「回收站」）。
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
        Icons.map_outlined,
        '足迹地图',
        () => openPage(TravelPage(state: state)),
        keywords: '旅行 旅游 行程 城市 省份 点亮 足迹 地图 travel trip map',
      ),
      _FeatureItem(
        Icons.edit_note_rounded,
        '记一笔',
        () => popThen(widget.onQuickExpense),
        keywords: '记账 记帐 支出 收入 流水 花费 expense',
      ),
      _FeatureItem(
        Icons.add_task_rounded,
        '添待办',
        () => popThen(widget.onQuickTodo),
        keywords: '待办 任务 重点 todo task',
      ),
      _FeatureItem(
        Icons.auto_awesome_outlined,
        '问 AI',
        () => popThen(widget.onOpenAsk),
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
        Icons.calendar_month_outlined,
        '全部课表',
        () => openPage(SchedulePage(state: state)),
        keywords: '课表 课程 上课 时间表 学生',
      ),
      _FeatureItem(
        Icons.redeem_outlined,
        '心愿与快递',
        () =>
            openPage(PersonalExtrasPage(state: state, initialTab: 2)),
        keywords: '心愿 愿望 快递 包裹 取件 物流',
      ),
      _FeatureItem(
        Icons.insights_outlined,
        '趋势与预算',
        () => openPage(TrendsPage(state: state)),
        keywords: '趋势 预算 统计 图表 花销 支出',
      ),
      _FeatureItem(
        Icons.timer_outlined,
        '专注计时',
        () => openPage(FocusPage(state: state)),
        keywords: '专注 番茄钟 番茄 计时 倒计时 学习 focus timer pomodoro',
      ),
    ];
    final info = <_FeatureItem>[
      _FeatureItem(
        Icons.location_on_outlined,
        '切换地区',
        () => popThen(widget.onPickRegion),
        keywords: '地区 城市 定位 地点',
      ),
      _FeatureItem(
        Icons.local_gas_station_outlined,
        '完整油价',
        () => popThen(widget.onOpenOilDetail),
        keywords: '油价 汽油 92 95 0号 柴油',
      ),
      _FeatureItem(
        Icons.wb_sunny_outlined,
        '天气详情',
        () => popThen(widget.onOpenWeather),
        keywords: '天气 温度 湿度 体感 预报',
      ),
      _FeatureItem(
        Icons.schedule_rounded,
        '今日时间线',
        () => popThen(widget.onOpenTimeline),
        keywords: '时间线 时间轴 日程 今天',
      ),
      _FeatureItem(
        Icons.bedtime_outlined,
        '录入作息',
        () => popThen(widget.onAddMetric),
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
      _FeatureItem(
        Icons.kitchen_outlined,
        '家庭厨房',
        () => openPage(KitchenPage(state: state)),
        keywords: '厨房 食材 菜谱 做饭 库存 餐单',
      ),
      _FeatureItem(
        Icons.family_restroom_outlined,
        '家庭空间',
        () {
          if (openFamily != null) {
            popThen(openFamily);
          } else {
            openPage(FamilyPage(state: state));
          }
        },
        keywords: '家庭 空间 成员 邀请 加入',
      ),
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
    return <_FeatureGroup>[
      _FeatureGroup(
        '记录与规划',
        Icons.edit_calendar_outlined,
        record,
        keywords: '记录 规划 待办 课表 记账 目标 心愿 预算 足迹 旅行',
      ),
      _FeatureGroup(
        '首页信息',
        Icons.dashboard_outlined,
        info,
        keywords: '首页 信息 天气 油价 时间线 作息 地区 刷新',
      ),
      _FeatureGroup(
        '家庭',
        Icons.home_outlined,
        family,
        keywords: '家庭 厨房 成员 家务',
      ),
      _FeatureGroup(
        '系统',
        Icons.settings_suggest_outlined,
        system,
        keywords: '系统 回收站 设置 菜单',
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final groups = _groups();
    final q = _query.trim().toLowerCase();

    // 搜索：分组标题 / 分组关键词命中 → 整组保留；否则按入口 label / 关键词过滤。
    final visible = <_FeatureGroup>[];
    if (q.isEmpty) {
      visible.addAll(groups);
    } else {
      for (final g in groups) {
        final hits = g.matches(q)
            ? g.items
            : g.items.where((it) => it.matches(q)).toList();
        if (hits.isNotEmpty) {
          visible.add(
            _FeatureGroup(g.title, g.icon, hits, keywords: g.keywords),
          );
        }
      }
    }

    final byLabel = <String, _FeatureItem>{
      for (final g in groups)
        for (final it in g.items) it.label: it,
    };
    final recentItems = <_FeatureItem>[
      for (final label in _recent)
        if (byLabel[label] != null) byLabel[label]!,
    ];

    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
    );

    return _HomeSheetBody(
      title: '全部功能',
      subtitle: '常用记录、首页信息与家庭入口都在这里',
      children: [
        TextField(
          controller: _searchCtrl,
          textInputAction: TextInputAction.search,
          onChanged: (v) => setState(() => _query = v),
          style: const TextStyle(fontSize: 14),
          decoration: InputDecoration(
            hintText: '搜索功能，例如：回收站',
            hintMaxLines: 1,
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
              minHeight: 40,
            ),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    tooltip: '清空搜索',
                    onPressed: _clearQuery,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 36,
                      minHeight: 36,
                    ),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
            suffixIconConstraints: const BoxConstraints(
              minWidth: 40,
              minHeight: 40,
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 12,
            ),
            border: fieldBorder,
            enabledBorder: fieldBorder,
            focusedBorder: fieldBorder.copyWith(
              borderSide: BorderSide(color: cs.primary, width: 1.4),
            ),
          ),
        ),
        if (q.isEmpty && recentItems.isNotEmpty) ...[
          const _SheetSectionTitle('最近使用', icon: Icons.history_rounded),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final it in recentItems) _recentChip(cs, it),
            ],
          ),
        ],
        if (visible.isEmpty)
          _noResults(cs)
        else
          for (final g in visible) ...[
            _SheetSectionTitle(g.title, icon: g.icon),
            _FeatureGrid(
              items: [
                for (final it in g.items)
                  _FeatureItem(
                    it.icon,
                    it.label,
                    () => _handleTap(it),
                    keywords: it.keywords,
                  ),
              ],
            ),
          ],
        const SizedBox(height: 8),
        Text(
          widget.state.isConfigured
              ? '数据会自动同步到你的 LifeOS 服务端'
              : '尚未连接服务端，部分内容可能为空',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  /// 「最近使用」小块：圆角胶囊换行排列，点按同样记录并打开。
  Widget _recentChip(ColorScheme cs, _FeatureItem item) {
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _handleTap(item),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(item.icon, size: 15, color: cs.primary),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  item.label,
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
          Icon(
            Icons.search_off_rounded,
            size: 36,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(height: 8),
          Text(
            '没有找到「$shown」相关的功能',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '换个关键词试试，或清空搜索查看全部入口',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
                          child: Icon(f.icon, size: 20, color: cs.onPrimaryContainer),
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
      subtitle: w != null && w.placeLabel.isNotEmpty ? w.placeLabel : state.region.label,
      children: [
        _SheetCard(
          child: _loadingWeather && w == null
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.2, color: cs.primary),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text(
                        '正在获取当前位置的天气…',
                        style: TextStyle(fontSize: 14.5, height: 1.5, fontWeight: FontWeight.w500),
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
                      child: Icon(Icons.wb_sunny_outlined, size: 22, color: cs.onPrimaryContainer),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tip.isEmpty ? '暂无天气信息' : tip,
                            style: const TextStyle(fontSize: 15, height: 1.55, fontWeight: FontWeight.w500),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            briefDate.isEmpty ? '天气随每日简报一起更新' : '简报日期 $briefDate',
                            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
                                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                              ),
                              if (range.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  '今日 $range',
                                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                                ),
                              ],
                            ],
                          ),
                        ),
                        Text(
                          w.updateText,
                          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                    if (detail.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        detail,
                        style: const TextStyle(fontSize: 13.5, height: 1.5, fontWeight: FontWeight.w500),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      '数据来自 Open-Meteo 实时接口（无需密钥）· 温度单位 °C',
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
        ),
        if (tip.isNotEmpty) ...[
          const SizedBox(height: 10),
          _SheetCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '简报里的天气',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Text(
                  tip,
                  style: const TextStyle(fontSize: 14, height: 1.55, fontWeight: FontWeight.w500),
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
                _statusIsError ? Icons.error_outline : Icons.check_circle_outline,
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
          subtitle: '${now.month}月${now.day}日 · 周${wNames[now.weekday - 1]} · 第${state.currentWeekNumber}周'
              '${state.isTodayHoliday ? ' · 节假日' : ''}',
          children: [
            if (courses.isEmpty)
              _SheetEmpty(
                icon: Icons.free_breakfast_outlined,
                title: '今天没有课程安排',
                hint: state.isTodayHoliday ? '今天是法定节假日，好好休息。' : '可到完整课表查看本周其他安排。',
              )
            else ...[
              _SheetSectionTitle('今日课程（${courses.length} 节）'),
              for (final c in courses)
                _SheetCard(
                  color: c['id']?.toString() == nowId
                      ? cs.primaryContainer.withValues(alpha: 0.55)
                      : (c['id']?.toString() == nextId ? cs.secondaryContainer.withValues(alpha: 0.5) : null),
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
                              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                if ((c['location'] ?? '').toString().trim().isNotEmpty)
                                  (c['location'] ?? '').toString().trim(),
                                if ((c['teacher'] ?? '').toString().trim().isNotEmpty)
                                  (c['teacher'] ?? '').toString().trim(),
                                if (c['id']?.toString() == nowId)
                                  '正在上课'
                                else if (c['id']?.toString() == nextId)
                                  '下一节',
                              ].join(' · '),
                              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
                          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        homeDateShort(e['exam_date'], monthDay: true),
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 4),
            _sheetActionButton(
              label: '打开完整课表',
              filled: true,
              onPressed: () => _replaceSheetWithPage(sheetCtx, SchedulePage(state: state)),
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
          subtitle: pending.isEmpty ? '当前没有待确认的流水' : '${pending.length} 笔待确认，确认后才计入本月支出',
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
                              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '${(tx['category'] ?? '其他')} · ${homeDateShort(tx['occurred_at'] ?? tx['created_at'])}',
                              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
              onPressed: () => _replaceSheetWithPage(sheetCtx, ActionPage(state: state)),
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
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant, fontWeight: FontWeight.w600),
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
                    style: TextStyle(fontSize: 12.5, color: over ? cs.error : cs.onSurfaceVariant),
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
                                    style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                                  ),
                                ),
                                Text(
                                  '¥${_money(used)} / ¥${_money(budget)}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isOver ? cs.error : cs.onSurfaceVariant,
                                    fontFeatures: const [FontFeature.tabularFigures()],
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
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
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
              onPressed: () => _replaceSheetWithPage(sheetCtx, TrendsPage(state: state)),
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
          subtitle: packages.isEmpty ? '当前没有待取件包裹' : '${packages.length} 件快递等待签收',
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
                      Icon(Icons.inventory_2_outlined, size: 20, color: cs.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (p['title'] ?? '包裹').toString(),
                              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              [
                                if ((p['carrier'] ?? '').toString().trim().isNotEmpty)
                                  (p['carrier'] ?? '').toString().trim(),
                                if ((p['tracking_no'] ?? '').toString().trim().isNotEmpty)
                                  (p['tracking_no'] ?? '').toString().trim(),
                                if ((p['notes'] ?? '').toString().trim().isNotEmpty)
                                  (p['notes'] ?? '').toString().trim(),
                              ].join(' · '),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
