// 首页 v1.8「呼吸感主界面」（Things 3 / Cashew / Apple Journal 风）。
//
// 设计目标（方案 §2.5A/B）：
//  - 无框轻盈顶部：日期 / 星期 / 地点 / 天气直接平铺在暖底色上；右侧仅同步状态小圆点
//    + 侧栏呼出按钮（onOpenDrawer）；
//  - 1 张 Hero 主卡：本月预算剩余大数字 + 柔和进度条 + 今日支出 + 待核对徽标；
//  - 轻盈时间轴「接下来」：左侧细竖线 + 语义色圆点，今日最近 3 条日程，空态一行；
//  - 4 个圆润快捷胶囊：记一笔 / 万能拍一拍 / 添待办 / 问 AI（单行）；
//  - 按需浮现：需要留意、家庭动态有内容才显示；简报卡保留；全部功能入口保留在页脚，
//    继续承接纪念日 / 模块 / 设置等旧能力；
//  - 不依赖尚不存在的主题 token：暖底、白卡、圆角 20、柔和阴影均为本文件内的局部
//    常量（暗色自动切到深底 + 极淡高光边），避免与 ds-theme 的并行改动互相干扰；
//  - 仍消费 HomeDashboardData / HomeDashboardLayout：偏好顺序、隐藏项、module 开关、
//    分人过滤、首页密度（layout.gap）继续生效；外层 ListView 可自然滚动 + 下拉刷新。
//
// 稳定 Key（供测试与后续接线）：
//   home_root / home_scroll / home_refresh
//   home_card_<id>（date / metrics / today / quick / reminders / family / briefing）
//   home_menu_btn / home_sync_dot / home_region_chip / home_weather_chip
//   home_hero_card / home_hero_amount / home_hero_progress / home_hero_percent /
//   home_hero_today / home_hero_today_amount / home_pending_badge / home_pending_clear /
//   home_hero_budget_hint
//   home_today_all / home_today_empty / home_schedule_item_0..2
//   home_quick_expense / home_quick_scan / home_quick_todo / home_quick_ai
//   home_attention_pending / home_reminder_0.. / home_reminder_more
//   home_family_item_0.. / home_family_more
//   home_briefing_tile / home_briefing_badge
//   home_all_features_btn
import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../pages/action_page.dart';
import '../../pages/ai_chat_page.dart';
import '../../pages/anniversary_page.dart';
import '../../pages/assets_page.dart';
import '../../pages/briefing_detail_page.dart';
import '../../pages/family_album_page.dart';
import '../../pages/family_chat_page.dart';
import '../../pages/family_hub_page.dart';
import '../../pages/fixed_costs_page.dart';
import '../../pages/handoffs_page.dart';
import '../../pages/health_page.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../../pages/kitchen_page.dart';
import '../../pages/focus_page.dart';
import '../../pages/tools/image_extract_page.dart';
import '../../pages/life_planner/vehicles_page.dart';
import '../../pages/homework_page.dart';
import '../../pages/medication_page.dart';
import '../../pages/personal_extras_page.dart';
import '../../pages/reconcile_page.dart';
import '../../pages/schedule_page.dart';
import '../../pages/shift_page.dart';
import '../../pages/travel_page.dart';
import '../../pages/life_planner/trip_import_page.dart';
import '../../pages/trends_page.dart';
import '../../pages/week_view_page.dart';
import '../../pages/wishlist_page.dart';
import '../../utils/vehicle_restriction.dart';
import '../../pages/life_planner/mistake_book_page.dart';
import '../../pages/life_planner/course_materials_page.dart';
import '../../pages/life_planner/work_reminders_page.dart';
import '../../pages/leisure/music_library_page.dart';
import '../../pages/leisure/reader_library_page.dart';
import '../../services/app_state.dart';
import '../../services/home_a11y_prefs.dart';
import '../../services/kitchen_feature_flag.dart';
import '../../services/oil_price_service.dart';
import '../../services/weather_service.dart';
import '../../utils/feature_catalog.dart';
import '../../utils/feature_directory.dart';
import '../../utils/feature_usage_scope.dart';
import '../../utils/home_favorite_tools.dart';
import '../../utils/personal_tool_tip.dart';
import '../../utils/home_dashboard_model.dart';
import '../../utils/home_card_display.dart';
import '../../utils/home_prefs.dart';
import '../../utils/home_template_prefs.dart';
import '../../utils/scene_inference.dart';
import '../../data/china_region_tree.dart';
import '../../utils/footprint.dart';
import '../oil_price_card.dart';
import '../travel_city_marks.dart';
import '../travel_sphere_view.dart';
import 'home_bento_strip.dart';
import 'home_daily_view.dart';
import 'home_focus_card.dart';
import 'home_focus_handoff_page.dart';
import 'home_focus_model.dart';
import 'favorites_editor.dart';
import '../attention_strip.dart';
import '../../features/pickup_cards/pickup_card_detail_sheet.dart';
import '../../features/pickup_cards/pickup_cards_models.dart';
import 'home_sheets.dart';
import 'home_template_headers.dart';
import 'home_leisure_continue.dart';
import '../../services/leisure_store.dart';

class HomeView extends StatefulWidget {
  final AppState state;
  final VoidCallback onPickRegion;
  final VoidCallback onQuickExpense;
  final VoidCallback onQuickTodo;
  final Future<void> Function() onAddMetric;
  final Future<void> Function() onRefresh;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenFamily;
  final VoidCallback onOpenDrawer;

  /// v1.8 万能拍一拍入口（可选）。
  /// 未注入时点击弹出占位 SnackBar「万能拍一拍即将开放」；lead / 第二波在
  /// TodayPage / main.dart 把 UniversalScanPage 接上后传入即可，本文件不 import 扫描页。
  final VoidCallback? onUniversalScan;

  /// v1.8 问 AI 入口（可选）。未注入时沿用旧行为：push [AiChatPage]。
  final VoidCallback? onOpenAi;

  final bool startCompact;
  const HomeView({
    this.startCompact = false,
    super.key,
    required this.state,
    required this.onPickRegion,
    required this.onQuickExpense,
    required this.onQuickTodo,
    required this.onAddMetric,
    required this.onRefresh,
    required this.onOpenSettings,
    required this.onOpenFamily,
    required this.onOpenDrawer,
    this.onUniversalScan,
    this.onOpenAi,
  });

  @override
  State<HomeView> createState() => _HomeViewState();
}

/// v1.8 首页局部色板（暖底 / 白卡 / 陶土 · 鼠尾草 · 珊瑚 · 雾霾蓝）。
/// 全部写死在本文件，避免依赖 ds-theme 尚未落地的 token 名。
class _HomePalette {
  final bool dark;
  final Color bg;
  final Color card;
  final Color ink;
  final Color inkSecondary;
  final Color inkTertiary;
  final Color hairline;
  final Color track;
  final Color terracotta;
  final Color terracottaSoft;
  final Color coral;
  final Color coralSoft;
  final Color sage;
  final Color sageSoft;
  final Color blue;
  final Color blueSoft;
  final Color gold;

  const _HomePalette._({
    required this.dark,
    required this.bg,
    required this.card,
    required this.ink,
    required this.inkSecondary,
    required this.inkTertiary,
    required this.hairline,
    required this.track,
    required this.terracotta,
    required this.terracottaSoft,
    required this.coral,
    required this.coralSoft,
    required this.sage,
    required this.sageSoft,
    required this.blue,
    required this.blueSoft,
    required this.gold,
  });

  /// v2.3：从当前 ColorScheme 派生，切换种子色 / 深浅色时首页、常用区与入口
  /// 同步变化；不再写死旧色板。背景/卡片/文字取 surface 系，语义色取 primary /
  /// error / tertiary / secondary 及其 Container 柔和底。
  factory _HomePalette.fromScheme(ColorScheme cs) {
    final dark = cs.brightness == Brightness.dark;
    Color soft(Color base) =>
        Color.lerp(base, cs.surface, dark ? 0.55 : 0.35) ?? base;
    return _HomePalette._(
      dark: dark,
      bg: cs.surface,
      card: cs.surfaceContainerLow,
      ink: cs.onSurface,
      inkSecondary: cs.onSurfaceVariant,
      inkTertiary:
          Color.lerp(cs.onSurfaceVariant, cs.surface, 0.32) ??
          cs.onSurfaceVariant,
      hairline:
          Color.lerp(cs.outlineVariant, cs.surface, 0.35) ?? cs.outlineVariant,
      track: cs.surfaceContainerHighest,
      terracotta: cs.primary,
      terracottaSoft: soft(cs.primaryContainer),
      coral: cs.error,
      coralSoft: soft(cs.errorContainer),
      sage: cs.tertiary,
      sageSoft: soft(cs.tertiaryContainer),
      blue: cs.secondary,
      blueSoft: soft(cs.secondaryContainer),
      gold: Color.lerp(cs.primary, cs.tertiary, 0.5) ?? cs.primary,
    );
  }

  static _HomePalette of(BuildContext context) =>
      _HomePalette.fromScheme(Theme.of(context).colorScheme);

  /// 浅色：白卡 + alpha .04 / blur 12 / offset(0,4) 柔和阴影，无描边。
  /// 深色：深卡 + white .06 极淡高光边，无阴影。
  BoxDecoration cardDecoration({double radius = 16}) {
    return BoxDecoration(
      color: card,
      borderRadius: BorderRadius.circular(radius),
      border: dark ? Border.all(color: hairline, width: 1) : null,
      boxShadow: dark
          ? null
          : <BoxShadow>[
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? 0.18 : 0.04),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
    );
  }

  List<BoxShadow> get capsuleShadow => dark
      ? const <BoxShadow>[]
      : <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? 0.18 : 0.04),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ];
}

TextStyle _tabular(TextStyle style) => style.copyWith(
  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
);

class _HomeViewState extends State<HomeView> {
  static const List<String> _weekdays = <String>[
    '一',
    '二',
    '三',
    '四',
    '五',
    '六',
    '日',
  ];

  WeatherNow? _weather;
  // 首页足迹小球的数据缓存：trips 列表引用不变时不重复聚合城市标记。
  List<Map<String, dynamic>>? _sphereTripsRef;
  TravelCityMarks? _sphereMarks;
  Set<String> _sphereLitProvinces = const <String>{};
  bool _weatherLoading = false;
  String _weatherKey = '';

  /// v1.9 独立油价接口数据（失败时回退 briefing.oil_price；都没有则显示重试行）。
  Map<String, dynamic>? _oil;
  bool _oilLoading = false;
  String _oilKey = '';

  /// 需要留意默认最多展示 4 行，点「还有 N 项」后就地展开（不跳页）。
  bool _attentionExpanded = false;

  /// v2.0 未设预算的轻量行可关闭（本地状态；下次进入首页恢复提示）。
  bool _budgetEmptyDismissed = false;

  /// v2.0 顶栏滚动渐隐遮罩：监听滚动偏移，超过阈值时渐显暖底遮罩（不拦截点击）。
  final ScrollController _scrollController = ScrollController();
  bool _scrolled = false;

  // ---- v2.0 首页内编辑态（长按任意卡片 / 顶栏编辑入口进入） ----
  bool _editing = false;
  late bool _overview = widget.startCompact;
  HomeDashboardPrefs? _editBasePrefs;
  List<HomeCard> _editOrder = <HomeCard>[];
  Set<HomeCard> _editHidden = <HomeCard>{};
  Map<String, String> _editSizes = <String, String>{};
  Map<String, String> _editDisplay = <String, String>{};
  HomeCard? _resizeCard;
  double _resizeAccum = 0;

  /// v2.3 H11：保存中标志：禁用重复提交，并冻结编辑操作避免并发改稿。
  bool _editSaving = false;

  /// v2.3 H9：草稿 generation。进入编辑 / 取消 / 完成 / 换人时递增；
  /// 异步保存或恢复的回包回来时比对 generation 与成员，过期结果直接丢弃。
  int _editGeneration = 0;
  String? _editMemberId;

  /// 进入编辑时的原始 home_json（H11「恢复原值」用）。
  String? _editOriginalHomeJson;

  /// v2.3 H7：最近一次从「添加模块」加入的卡（保存后定位/高亮首页实卡，或撤销）。
  HomeCard? _lastAddedEditCard;
  String? _editHighlightCardId;
  String? _highlightCardId;
  String? _pendingRevealCardId;
  Timer? _highlightTimer;

  /// v2.3 H7：带「撤销」的编辑提示显示期间，为编辑列表预留底部空间，避免浮动
  /// SnackBar 盖住新加入卡片底部的「一键常驻 / 改回有内容时显示」等控件。
  bool _editActionSnackVisible = false;
  Timer? _actionSnackTimer;
  final ScrollController _editScrollController = ScrollController();
  final Map<String, GlobalKey> _cardAnchors = <String, GlobalKey>{};
  GlobalKey _anchorFor(String cardId) => _cardAnchors.putIfAbsent(
    cardId,
    () => GlobalKey(debugLabel: 'home_card_anchor_$cardId'),
  );

  // ---- v2.3 H2/H4/H5：我的常用（可替换 8 项）与首次个人工具提示 ----
  // 持久化按「服务器·家庭·成员」隔离（featureScopeIdOf）；身份未确认时不读不写，
  // 只展示默认四项，绝不把上一位成员的自定义常用 / 提示状态带过来。
  String? _favScope;
  bool _oneRow = false;

  String? get _favoritePartition {
    final verified = featureScopeIdOf(state);
    if (verified != null) return verified;
    if (state.currentMember == null &&
        state.displayMemberId != null &&
        state.accountScopeKey.isNotEmpty)
      return state.accountScopeKey;
    return null;
  }

  Future<void> _editFavorites() async {
    final scope = _favoritePartition;
    final result = await showModalBottomSheet<FavoriteLayout>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => FavoritesEditor(
        initial: (keys: _favKeys, oneRow: _oneRow),
        options: kHomeFavoriteSupportedKeys.where(_favAllowed).toList(),
        defaults: _resolveFavorites([]),
      ),
    );
    if (!mounted || result == null || scope != _favoritePartition) return;
    if (scope == null) {
      setState(() {
        _favKeys = result.keys;
        _oneRow = result.oneRow;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('身份尚未确认，本次调整仅在当前页面有效')));
      return;
    }
    final id = homeFavoriteScopeId(scope);
    final prefs = await SharedPreferences.getInstance();
    await saveHomeFavorites(id, result.keys);
    await prefs.setBool('fav_one_$id', result.oneRow);
    if (mounted) await _syncFavorites(reload: true);
  }

  Future<void> _arrange(String key) async {
    final scope = _favScope;
    if (scope == null) return;
    final items = [..._favKeys];
    final i = items.indexOf(key);
    if (i < 0) return;
    final result = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                homeFavoriteLabel(key),
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
              ListTile(
                leading: const Icon(Icons.view_agenda_outlined),
                title: Text(_oneRow ? '显示两行常用' : '只显示前四项'),
                onTap: () => Navigator.pop(ctx, 'rows'),
              ),
              if (i > 0)
                ListTile(
                  leading: const Icon(Icons.vertical_align_top),
                  title: const Text('移到首位'),
                  onTap: () => Navigator.pop(ctx, 'first'),
                ),
              if (items.length > 1)
                ListTile(
                  leading: const Icon(Icons.remove_circle_outline),
                  title: const Text('从常用移除'),
                  onTap: () => Navigator.pop(ctx, 'remove'),
                ),
              const Divider(),
              const Text('替换为'),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Wrap(
                  spacing: 6,
                  children: [
                    for (final k in kHomeFavoriteSupportedKeys)
                      if (_favAllowed(k) && !items.contains(k))
                        ActionChip(
                          label: Text(homeFavoriteLabel(k)),
                          onPressed: () => Navigator.pop(ctx, k),
                        ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || result == null || scope != _favoritePartition) return;
    final id = homeFavoriteScopeId(scope);
    if (result == 'rows') {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('fav_one_$id', !_oneRow);
    } else {
      if (result == 'first') {
        items.insert(0, items.removeAt(i));
      } else if (result == 'remove') {
        items.removeAt(i);
      } else {
        items[i] = result;
      }
      await saveHomeFavorites(id, items);
    }
    if (mounted) await _syncFavorites(reload: true);
  }

  List<String> _favSaved = const <String>[];
  List<String> _favKeys = List<String>.of(kHomeFavoriteDefaultKeys);
  bool _favLoaded = false;
  String? _tipScope;
  PersonalToolTipRecord _tipRecord = const PersonalToolTipRecord();
  int _favEpoch = 0;

  /// 常用区可放的入口：四项基础动作恒可放；其它必须是目录里当前可见、当前角色适用的
  /// 登记功能（已隐藏的厨房 / 不属于当前角色的功能不能被固定进来）。
  bool _favAllowed(String key) {
    if (key == 'quick_expense' ||
        key == 'quick_todo' ||
        key == 'ask_ai' ||
        key == 'family_chat') {
      return true;
    }
    final item = FeatureCatalog.byKey(key);
    if (item == null) return false;
    if (!featureVisibleInDirectory(
      item,
      kitchenEnabled: KitchenFeatureFlag.instance.enabled,
    )) {
      return false;
    }
    return item.appliesTo(featureRoleOfScene(state.sceneMode));
  }

  List<String> _resolveFavorites(List<String> saved) => resolveHomeFavorites(
    saved,
    allowed: _favAllowed,
    voiceFirst: HomeA11yPrefs.instance.voiceFirst,
  );

  /// 读取当前归属的常用与提示记录；角色 / 语音优先 / 厨房开关变化时也会重新校验。
  Future<void> _syncFavorites({bool reload = false}) async {
    final scope = _favoritePartition;
    final epoch = ++_favEpoch;
    if (scope == null) {
      _favScope = null;
      _favSaved = const <String>[];
      _favLoaded = false;
      _tipScope = null;
      _tipRecord = const PersonalToolTipRecord();
      final next = _resolveFavorites(const <String>[]);
      if (!mounted) return;
      if (!listEquals(next, _favKeys)) setState(() => _favKeys = next);
      return;
    }
    var saved = _favSaved;
    if (reload || scope != _favScope || !_favLoaded) {
      final prefs = await SharedPreferences.getInstance();
      saved = await loadHomeFavorites(homeFavoriteScopeId(scope));
      if (mounted && epoch == _favEpoch)
        _oneRow =
            prefs.getBool('fav_one_${homeFavoriteScopeId(scope)}') ?? false;
      if (!mounted || epoch != _favEpoch) return;
    }
    var tip = _tipRecord;
    if (reload || scope != _tipScope) {
      tip = await loadPersonalToolTipRecord(scope);
      if (!mounted || epoch != _favEpoch) return;
    }
    _favScope = scope;
    _favSaved = saved;
    _favLoaded = true;
    _tipScope = scope;
    _tipRecord = tip;
    final next = _resolveFavorites(saved);
    if (!mounted) return;
    if (!listEquals(next, _favKeys)) {
      setState(() => _favKeys = next);
    } else {
      // 提示记录可能已变化（其它页关闭 / 查看过），轻量重建一次。
      setState(() {});
    }
  }

  /// 固定 / 取消固定某入口到「我的常用」；返回结果供面板给出明确反馈。
  Future<HomeFavoritePinResult> _setFavorite(String key, bool want) async {
    final scope = _favoritePartition;
    if (scope == null) return HomeFavoritePinResult.unsupported;
    final fscope = homeFavoriteScopeId(scope);
    final voiceFirst = HomeA11yPrefs.instance.voiceFirst;
    if (!want) {
      await removeHomeFavorite(
        fscope,
        key,
        allowed: _favAllowed,
        voiceFirst: voiceFirst,
      );
      final remaining = await loadHomeFavorites(fscope);
      if (!mounted) return HomeFavoritePinResult.added;
      _favScope = scope;
      _favSaved = remaining;
      _favLoaded = true;
      setState(() => _favKeys = _resolveFavorites(remaining));
      return HomeFavoritePinResult.added;
    }
    final result = await pinHomeFavorite(
      fscope,
      key,
      allowed: _favAllowed,
      voiceFirst: voiceFirst,
    );
    final saved = await loadHomeFavorites(fscope);
    if (!mounted) return result;
    _favScope = scope;
    _favSaved = saved;
    _favLoaded = true;
    setState(() => _favKeys = _resolveFavorites(saved));
    return result;
  }

  Future<void> _dismissPersonalTip() async {
    final scope = _tipScope;
    if (scope == null) return;
    final rec = await dismissPersonalToolTip(scope);
    if (!mounted) return;
    setState(() => _tipRecord = rec);
  }

  Future<void> _onPersonalTipOpen(PersonalToolSuggestion s) async {
    final scope = _tipScope;
    if (scope != null) {
      final rec = await markPersonalToolTipShown(scope, s.featureKey);
      if (mounted) setState(() => _tipRecord = rec);
    }
    if (!mounted) return;
    _openFavoriteKey(s.featureKey);
  }

  Future<void> _onPersonalTipPin(PersonalToolSuggestion s) async {
    final result = await _setFavorite(s.featureKey, true);
    final scope = _tipScope;
    if (scope != null) {
      final rec = await recordPersonalToolTipPinned(scope, s.featureKey);
      if (mounted) setState(() => _tipRecord = rec);
    }
    if (!mounted) return;
    _showSnack(switch (result) {
      HomeFavoritePinResult.added => '已固定到「我的常用」',
      HomeFavoritePinResult.already => '已在「我的常用」里',
      HomeFavoritePinResult.full => '「我的常用」已满 8 项，请先到常用区编辑替换',
      HomeFavoritePinResult.unsupported => '登录并确认本人身份后可固定到常用',
    });
  }

  /// 打开常用区里的任一入口（首页四格、首次提示、目录里的「打开」共用）。
  void _openFavoriteKey(String key) {
    switch (key) {
      case 'week_view':
        _openPage(WeekViewPage(state: state));
        return;
      case 'trip_import':
        _openPage(TripImportPage(state: state));
        return;
      case 'music_library':
        _openPage(MusicLibraryPage(state: state));
        return;
      case 'reader_library':
        _openPage(ReaderLibraryPage(state: state));
        return;
      case 'family_kitchen':
        _openPage(KitchenPage(state: state));
        return;
      case 'wish_package':
        _openPage(PersonalExtrasPage(state: state, initialTab: 2));
        return;
      case 'health_trends':
        _openPage(HealthPage(state: state));
        return;
      case 'focus_timer':
        _openPage(FocusPage(state: state));
        return;
      case 'image_extract':
        _openPage(const ImageExtractPage());
        return;
      case 'quick_expense':
        widget.onQuickExpense();
        return;
      case 'quick_todo':
        widget.onQuickTodo();
        return;
      case 'ask_ai':
        _openAskAi();
        return;
      case 'family_chat':
        _openPage(FamilyChatPage(state: state));
        return;
      case 'reconcile':
        _openPage(ReconcilePage(state: state));
        return;
      case 'work_reminders':
        _openPage(WorkRemindersPage(state: state));
        return;
      case 'mistake_book':
        _openPage(MistakeBookPage(state: state));
        return;
      case 'course_materials':
        _openPage(CourseMaterialsPage(state: state));
        return;
      case 'homework_helper':
        _openPage(HomeworkPage(state: state));
        return;
      case 'work_shift':
        _openPage(ShiftPage(state: state));
        return;
      case 'family_medication':
        _openPage(MedicationPage(state: state));
        return;
      case 'todo_goals':
        _openPage(ActionPage(state: state));
        return;
      case 'trends_budget':
        _openPage(TrendsPage(state: state));
        return;
      case 'anniversary':
        _openPage(const AnniversaryPage());
        return;
      case 'travel_map':
        _openPage(TravelPage(state: state));
        return;
      case 'price_tracker':
        _openPage(const WishlistPage());
        return;
    }
  }

  AppState get state => widget.state;

  /// 油价接口的 city 参数：优先中文城市名（地区 label 去掉「（省份）」后缀）。
  static String _oilCityFor(RegionOption region) {
    final label = region.label.trim();
    final cut = label.split(RegExp(r'[（(]')).first.trim();
    if (cut.isNotEmpty) return cut;
    return region.cityQuery.trim();
  }

  String get _oilKeyForRegion {
    final r = state.region;
    return OilPriceService.cacheKeyFor(
      province: r.province,
      city: _oilCityFor(r),
    );
  }

  Map<String, dynamic>? get _briefingOil {
    final raw = state.briefing?['oil_price'];
    if (raw is Map) {
      final oil = <String, dynamic>{};
      raw.forEach((k, v) => oil[k.toString()] = v);
      return oil;
    }
    return null;
  }

  String _queryForRegion(RegionOption region) {
    final city = region.cityQuery.trim();
    if (city.isNotEmpty) return city;
    final province = region.province.trim();
    return province.isNotEmpty ? province : region.label;
  }

  String get _regionKey {
    final region = state.region;
    return WeatherService.cacheKeyFor(
      query: _queryForRegion(region),
      label: region.label,
      region: region.province,
      lat: region.lat,
      lng: region.lng,
    );
  }

  @override
  void initState() {
    super.initState();
    state.addListener(_onStateChanged);
    HomeA11yPrefs.instance.addListener(_onStateChanged);
    unawaited(HomeA11yPrefs.instance.load());
    HomeTemplateStore.instance.addListener(_onStateChanged);
    unawaited(
      HomeTemplateStore.instance.load(
        (state.currentMember?['id'] ?? '').toString(),
      ),
    );
    _scrollController.addListener(_onScroll);
    _loadWeather();
    _loadOil();
    unawaited(_syncFavorites(reload: true));
  }

  void _onScroll() {
    final scrolled =
        _scrollController.hasClients && _scrollController.offset > 4;
    if (scrolled != _scrolled && mounted) {
      setState(() => _scrolled = scrolled);
    }
  }

  @override
  void didUpdateWidget(covariant HomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _loadWeather();
      _loadOil();
      unawaited(_syncFavorites(reload: true));
    }
  }

  @override
  void dispose() {
    state.removeListener(_onStateChanged);
    HomeA11yPrefs.instance.removeListener(_onStateChanged);
    HomeTemplateStore.instance.removeListener(_onStateChanged);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _editScrollController.dispose();
    _highlightTimer?.cancel();
    _actionSnackTimer?.cancel();
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    if (_regionKey != _weatherKey) _loadWeather();
    if (_oilKeyForRegion != _oilKey) _loadOil();
    // 归属（服务器 / 家庭 / 成员）或角色变化时，重新校验常用与提示。
    final scope = _favoritePartition;
    if (scope != _favScope || !_favLoaded) {
      unawaited(_syncFavorites());
    }
    // 偏好 / 场景 / 数据变更都可能在别处发生：本页是 AnimatedBuilder 的 child，
    // 需主动重建以刷新卡片顺序、分人数据与 Hero 数字。
    setState(() {});
  }

  /// 拉取独立油价接口（30 分钟内存缓存；失败不覆盖旧数据，界面显示重试行）。
  Future<void> _loadOil({bool force = false}) async {
    final key = _oilKeyForRegion;
    final regionChanged = key != _oilKey;
    if (!force && !regionChanged && (_oil != null || _oilLoading)) return;
    _oilKey = key;
    if (regionChanged) {
      _oil = null;
    }
    if (!force) {
      final cached = OilPriceService.instance.cachedFor(key);
      if (cached != null && cached.ok) {
        if (mounted) {
          setState(() {
            _oil = cached.oil;
            _oilLoading = false;
          });
        }
        return;
      }
    }
    if (mounted) {
      setState(() => _oilLoading = true);
    }
    final region = state.region;
    final result = await OilPriceService.instance.fetch(
      province: region.province,
      city: _oilCityFor(region),
      force: force,
    );
    if (!mounted || key != _oilKey) return;
    setState(() {
      _oilLoading = false;
      // 失败不覆盖旧油价；没有旧数据时由界面展示「油价暂未获取 · 点此重试」。
      if (result.ok) _oil = result.oil;
    });
  }

  Future<void> _loadWeather({bool force = false}) async {
    final key = _regionKey;
    if (!force && key == _weatherKey && (_weather != null || _weatherLoading)) {
      return;
    }
    _weatherKey = key;
    final region = state.region;
    final cached = force ? null : WeatherService.instance.cachedFor(key);
    if (cached != null) {
      if (mounted) {
        setState(() {
          _weather = cached;
          _weatherLoading = false;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _weather = null;
        _weatherLoading = true;
      });
    }
    final result = await WeatherService.instance.fetch(
      query: _queryForRegion(region),
      label: region.label,
      region: region.province,
      force: force,
      lat: region.lat,
      lng: region.lng,
    );
    if (!mounted || key != _weatherKey) return;
    setState(() {
      _weather = result;
      _weatherLoading = false;
    });
  }

  Future<void> _handleRefresh() async {
    try {
      await widget.onRefresh();
    } catch (_) {
      // 刷新失败不阻断页面；状态里的 outbox 会给出同步提示。
    }
    await _loadWeather(force: true);
    await _loadOil(force: true);
  }

  void _openPage(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  /// 首页「现在做什么」：只用已加载的待办与家庭交接投影，不发网络请求。
  /// 具体记录直达：待办 → ActionPage(highlightId)，交接 → 单条交接记录页。
  void _openHomeFocusItem(HomeFocusItem item) {
    switch (item.source) {
      case HomeFocusSource.todo:
        _openPage(
          ActionPage(state: state, initialTab: 0, highlightId: item.recordId),
        );
      case HomeFocusSource.handoff:
        _openPage(HomeFocusHandoffPage(state: state, handoffId: item.recordId));
      case HomeFocusSource.pickup:
        {
          PickupCard? initial;
          for (final row in state.pickupCards) {
            if ((row['id'] ?? '').toString() == item.recordId) {
              try {
                initial = PickupCard.fromJson(row);
              } catch (_) {
                initial = null;
              }
              break;
            }
          }
          unawaited(
            showPickupCardDetailSheet(
              context,
              state: state,
              cardId: item.recordId,
              initialCard: initial,
            ),
          );
        }
    }
  }

  HomeFocusProjection _homeFocusProjection(DateTime now) {
    final myMemberId =
        (state.currentMember?['id'] ?? state.displayMemberId ?? '')
            .toString()
            .trim();
    return buildHomeFocusProjection(
      buildHomeFocusCandidates(
        todos: state.todos,
        handoffs: state.taskHandoffs,
        myMemberId: myMemberId,
        members: state.familyMembers,
        pickupCards: state.pickupCards,
      ),
      now: now,
    );
  }

  void _openAi() => _openPage(AiChatPage(state: state));

  /// AI 建议 chip：直接带 initialQuery 打开 AiChatPage（自动发送该问题）。
  void _openAiWithQuery(String query) {
    _openPage(AiChatPage(state: state, initialQuery: query));
  }

  void _openAskAi() {
    final injected = widget.onOpenAi;
    if (injected != null) {
      injected();
      return;
    }
    _openAi();
  }

  /// 万能拍一拍：注入了 onUniversalScan 就调用；否则弹出占位提示。
  void _handleUniversalScan() {
    final injected = widget.onUniversalScan;
    if (injected != null) {
      injected();
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('万能拍一拍即将开放'),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 2),
      ),
    );
  }

  /// 打开「全部功能」目录面板；返回后重新读取常用（面板里可能已固定 / 取消固定）。
  Future<void> _openDirectory({
    String? initialSection,
    bool focusSearch = false,
  }) async {
    await showHomeAllFeaturesSheet(
      context,
      state: state,
      initialSection: initialSection,
      autoFocusSearch: focusSearch,
      onQuickExpense: widget.onQuickExpense,
      onQuickTodo: widget.onQuickTodo,
      onOpenAsk: _openAskAi,
      onPickRegion: widget.onPickRegion,
      onOpenOilDetail: () => showOilPriceDetailSheet(context, state),
      onOpenWeather: () =>
          showHomeWeatherSheet(context, state, current: _weather),
      onOpenTimeline: () => showHomeTimelineSheet(context, state),
      onAddMetric: widget.onAddMetric,
      onOpenSettings: widget.onOpenSettings,
      onOpenFamily: widget.onOpenFamily,
      onOpenDrawer: widget.onOpenDrawer,
      onRefresh: widget.onRefresh,
    );
    if (mounted) unawaited(_syncFavorites(reload: true));
  }

  void _openAllFeatures() {
    unawaited(_openDirectory());
  }

  void _openFeatureSearch() {
    unawaited(_openDirectory(focusSearch: true));
  }

  /// 同步状态只读：显示当前状态与说明，提供「重试 / 立即刷新」，不在离线时假装可编辑。
  void _showSyncStatusSheet(HomeDashboardData data, _HomePalette p) {
    final status = _syncStatus(data, p);
    final String detail;
    if (status.label == '同步中') {
      detail = '正在与服务器同步，完成后这里会显示结果。';
    } else if (data.failedOutbox > 0) {
      detail =
          '${data.failedOutbox} 项同步失败，${data.pendingOutbox} 项等待同步。'
          '记录仍保存在本机，重试不会丢失数据。';
    } else if (data.pendingOutbox > 0) {
      detail = '${data.pendingOutbox} 项记录正在本机等待同步，联网后会自动上传。';
    } else if (state.syncErrors.isNotEmpty) {
      detail =
          '当前离线或部分数据未刷新（${state.syncErrors.keys.join('、')}），'
          '当前显示的是本机缓存内容。';
    } else {
      detail = '本机记录与服务器已一致。';
    }
    final canRetry =
        data.failedOutbox > 0 ||
        data.pendingOutbox > 0 ||
        state.syncErrors.isNotEmpty;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheetCtx) {
        final cs = Theme.of(sheetCtx).colorScheme;
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 2, 20, 16),
            child: Column(
              key: const ValueKey('home_sync_status_sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '同步状态',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Icon(
                      status.syncing
                          ? Icons.sync_rounded
                          : (status.label == '已同步'
                                ? Icons.cloud_done_outlined
                                : Icons.cloud_off_outlined),
                      size: 20,
                      color: status.color,
                    ),
                    Text(
                      status.label,
                      key: const ValueKey('home_sync_status_label'),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: status.color,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  detail,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: <Widget>[
                    if (canRetry)
                      FilledButton.icon(
                        key: const ValueKey('home_sync_retry_btn'),
                        onPressed: state.isSyncing
                            ? null
                            : () {
                                Navigator.of(sheetCtx).pop();
                                unawaited(_handleRefresh());
                              },
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: const Text('重试'),
                      ),
                    OutlinedButton.icon(
                      key: const ValueKey('home_sync_refresh_btn'),
                      onPressed: state.isSyncing
                          ? null
                          : () {
                              Navigator.of(sheetCtx).pop();
                              unawaited(_handleRefresh());
                            },
                      icon: const Icon(Icons.sync_rounded, size: 18),
                      label: const Text('立即刷新'),
                    ),
                    TextButton(
                      key: const ValueKey('home_sync_close_btn'),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _handleTap(HomeTap tap) {
    switch (tap) {
      case HomeTap.quickExpense:
        widget.onQuickExpense();
        return;
      case HomeTap.quickTodo:
        widget.onQuickTodo();
        return;
      case HomeTap.budgetSheet:
        showHomeBudgetSheet(context, state, onAddMetric: widget.onAddMetric);
        return;
      case HomeTap.verifySheet:
        showHomeVerifySheet(context, state);
        return;
      case HomeTap.pickupSheet:
        showHomePickupSheet(context, state);
        return;
      case HomeTap.trendsPage:
        _openPage(TrendsPage(state: state));
        return;
      case HomeTap.assetsPage:
        _openPage(AssetsPage(state: state));
        return;
      case HomeTap.actionPage:
        _openPage(ActionPage(state: state));
        return;
      case HomeTap.schedulePage:
        _openPage(SchedulePage(state: state));
        return;
      case HomeTap.homeworkPage:
        _openPage(HomeworkPage(state: state));
        return;
      case HomeTap.shiftPage:
        _openPage(ShiftPage(state: state));
        return;
      case HomeTap.handoffsPage:
        _openPage(HandoffsPage(state: state));
        return;
      case HomeTap.reconcilePage:
        _openPage(ReconcilePage(state: state));
        return;
      case HomeTap.fixedCostsPage:
        _openPage(FixedCostsPage(state: state));
        return;
      case HomeTap.weekViewPage:
        _openPage(WeekViewPage(state: state));
        return;
      case HomeTap.familyChat:
        _openPage(FamilyChatPage(state: state));
        return;
      case HomeTap.familyHub:
        _openPage(FamilyHubPage(state: state));
        return;
      case HomeTap.familyAlbum:
        _openPage(FamilyAlbumPage(state: state));
        return;
      case HomeTap.travelPage:
        _openPage(TravelPage(state: state));
        return;
      case HomeTap.allFeatures:
        _openAllFeatures();
        return;
      case HomeTap.briefingDetail:
        _openPage(BriefingDetailPage(state: state));
        return;
      case HomeTap.aiChat:
        _openAskAi();
        return;
    }
  }

  String _greeting(int hour) {
    if (hour < 5) return '夜深了';
    if (hour < 11) return '早上好';
    if (hour < 13) return '中午好';
    if (hour < 18) return '下午好';
    return '晚上好';
  }

  ({bool syncing, Color color, String tooltip, String label}) _syncStatus(
    HomeDashboardData data,
    _HomePalette p,
  ) {
    if (state.isSyncing) {
      return (
        syncing: true,
        color: p.terracotta,
        tooltip: '正在同步…',
        label: '同步中',
      );
    }
    if (data.failedOutbox > 0) {
      final total = data.failedOutbox + data.pendingOutbox;
      return (
        syncing: false,
        color: p.coral,
        tooltip: '${data.failedOutbox} 项同步失败，点开查看状态并重试',
        label: '待同步 $total',
      );
    }
    if (data.pendingOutbox > 0) {
      return (
        syncing: false,
        color: p.terracotta,
        tooltip: '${data.pendingOutbox} 项待同步，点开查看状态',
        label: '待同步 ${data.pendingOutbox}',
      );
    }
    if (state.currentMember == null && state.displayMemberId != null) {
      return (
        syncing: false,
        color: p.terracotta,
        tooltip: '正在显示该账号的本地缓存，点击查看同步状态',
        label: '待验证',
      );
    }
    if (state.syncErrors.isNotEmpty) {
      return (
        syncing: false,
        color: p.coral,
        tooltip: '当前离线或部分数据未刷新，点开查看状态',
        label: '离线',
      );
    }
    return (
      syncing: false,
      color: p.sage,
      tooltip: '已同步，点开查看同步状态',
      label: '已同步',
    );
  }

  // ---------------------------------------------------------------------------
  // v2.0 首页内编辑态：长按卡片 / 顶栏编辑入口进入；先接管手势，再编辑草稿。
  // ---------------------------------------------------------------------------

  HomeDashboardPrefs _editDraftPrefs() {
    final base = _editBasePrefs ?? HomeDashboardPrefs.defaults;
    return base.copyWith(
      order: List<HomeCard>.of(_editOrder),
      hidden: <HomeCard>{..._editHidden}..remove(HomeCard.quick),
      sizes: <String, String>{
        for (final c in _editOrder) c.id: _editSizeFor(c),
        for (final e in base.sizes.entries)
          if (!_editOrder.any((c) => c.id == e.key)) e.key: e.value,
      },
      display: <String, String>{..._editDisplay},
    );
  }

  String _editSizeFor(HomeCard card) {
    final raw = _editSizes[card.id];
    return card.resolveSize(raw);
  }

  /// v2.3：首页与编辑态共用的「实际在场卡」集合（按需卡有数据才计入）。
  Set<HomeCard> _presentCardsFor(HomeDashboardData data) {
    // 待核对账单也算「需要留意」：即使模型提醒为空，有待核对时也让该区浮现。
    final attentionTotal =
        data.reminders.length + (data.pendingCount > 0 ? 1 : 0);
    return <HomeCard>{
      ...data.presentCards,
      if (attentionTotal > 0) HomeCard.reminders,
    };
  }

  List<HomeCard> _dailyOrder(List<HomeCard> cards) {
    const first = [HomeCard.date, HomeCard.quick, HomeCard.today];
    return [
      ...first.where(cards.contains),
      ...cards.where((c) => !first.contains(c)),
    ];
  }

  HomeDashboardPrefs _initialLayout(HomeDashboardPrefs prefs) {
    final saved = state.memberSettings?['home_json'];
    if (saved != null && saved.toString().trim().isNotEmpty) return prefs;
    return prefs.copyWith(order: _dailyOrder(prefs.order));
  }

  void _enterEditMode(HomeDashboardPrefs prefs) {
    prefs = _initialLayout(prefs);
    if (_editing) return;
    HapticFeedback.mediumImpact();
    final visible = prefs.order
        .where((c) => !prefs.hidden.contains(c))
        .toList();
    final sizes = <String, String>{
      for (final c in HomeCard.values) c.id: prefs.sizeFor(c),
    };
    final raw = state.memberSettings?['home_json'];
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    _highlightTimer?.cancel();
    // 新的编辑会话：保存状态从 idle 重新开始（状态由 AppState 统一持有）。
    state.homePrefsSavePhase = HomePrefsSavePhase.idle;
    state.homePrefsSaveError = null;
    setState(() {
      _editing = true;
      _editGeneration++;
      _editSaving = false;
      _editBasePrefs = prefs;
      _editMemberId = (state.currentMember?['id'] ?? '').toString();
      _editOriginalHomeJson = (raw is String && raw.trim().isNotEmpty)
          ? raw
          : prefs.toJsonString();
      _editOrder = visible;
      _editHidden = <HomeCard>{...prefs.hidden};
      _editSizes = sizes;
      _editDisplay = <String, String>{...prefs.display};
      _lastAddedEditCard = null;
      _editHighlightCardId = null;
      _highlightCardId = null;
      _pendingRevealCardId = null;
      _resetActionSnackReserve();
      _resizeCard = null;
      _resizeAccum = 0;
    });
  }

  /// 统一的编辑态复位：退出编辑并让所有旧异步回调失效（调用方负责 setState）。
  void _resetEditState() {
    _editing = false;
    _editGeneration++;
    _editSaving = false;
    _editBasePrefs = null;
    _editOrder = <HomeCard>[];
    _editHidden = <HomeCard>{};
    _editSizes = <String, String>{};
    _editDisplay = <String, String>{};
    _resizeCard = null;
    _resizeAccum = 0;
    _editOriginalHomeJson = null;
    _editMemberId = null;
    _lastAddedEditCard = null;
    _editHighlightCardId = null;
    _highlightCardId = null;
    _pendingRevealCardId = null;
    _editActionSnackVisible = false;
  }

  /// 清除当前编辑提示（SnackBar）、待撤销状态与高亮计时器（H9）。
  void _clearEditFeedback({bool hideSnack = true}) {
    _highlightTimer?.cancel();
    _highlightTimer = null;
    _editHighlightCardId = null;
    _resetActionSnackReserve();
    if (hideSnack) ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
  }

  void _resetActionSnackReserve() {
    _actionSnackTimer?.cancel();
    _actionSnackTimer = null;
    _editActionSnackVisible = false;
  }

  /// H7：带操作（撤销）的编辑提示；提示存在期间编辑列表底部多留一段空间。
  void _showEditActionSnack({
    required String text,
    required Duration duration,
    required Key actionKey,
    required VoidCallback onAction,
  }) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    _actionSnackTimer?.cancel();
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        key: const ValueKey('home_edit_snack'),
        duration: duration,
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 82),
        content: Text(text),
        action: SnackBarAction(
          key: actionKey,
          label: '撤销',
          onPressed: () {
            if (mounted) {
              setState(_resetActionSnackReserve);
            } else {
              _resetActionSnackReserve();
            }
            onAction();
          },
        ),
      ),
    );
    if (mounted) {
      setState(() => _editActionSnackVisible = true);
    }
    _actionSnackTimer = Timer(duration, () {
      if (!mounted) return;
      setState(() => _editActionSnackVisible = false);
    });
  }

  void _showSnack(String text, {Duration? seconds}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    _resetActionSnackReserve();
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        duration: seconds ?? const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 82),
        content: Text(text),
      ),
    );
  }

  void _cancelEdit() {
    if (!_editing || _editSaving) return;
    _clearEditFeedback();
    setState(_resetEditState);
  }

  /// v2.3 H7/H9：短暂高亮某卡（编辑列表内或首页实卡）。
  void _flashHighlight(String cardId) {
    _highlightTimer?.cancel();
    if (!mounted) return;
    final inEdit = _editing;
    setState(() {
      if (inEdit) {
        _editHighlightCardId = cardId;
      } else {
        _highlightCardId = cardId;
      }
    });
    _highlightTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      setState(() {
        if (_editHighlightCardId == cardId) _editHighlightCardId = null;
        if (_highlightCardId == cardId) _highlightCardId = null;
      });
    });
  }

  /// v2.3 H7：编辑列表内把新添加的卡滚入视野（新卡总追加在末尾）。
  void _scrollEditToCard(String cardId) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_editing) return;
      if (_editScrollController.hasClients) {
        final target = _editScrollController.position.maxScrollExtent;
        if (target > _editScrollController.offset) {
          _editScrollController.animateTo(
            target,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        }
      }
      _flashHighlight(cardId);
    });
  }

  /// v2.3 H7：退出编辑后定位到首页实卡并短暂高亮；超屏时首页可滚动到全部内容。
  void _revealPendingCard() {
    final id = _pendingRevealCardId;
    if (id == null || !mounted || _editing) return;
    final ctx = _cardAnchors[id]?.currentContext;
    if (ctx == null) {
      // 目标卡在视口 + 缓存区之外尚未构建：先滚到底部让它进入布局，再精确定位。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _editing || _pendingRevealCardId != id) return;
        if (_scrollController.hasClients) {
          final pos = _scrollController.position;
          if (pos.maxScrollExtent > pos.pixels) {
            _scrollController.jumpTo(pos.maxScrollExtent);
          }
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _editing || _pendingRevealCardId != id) return;
          final ctx2 = _cardAnchors[id]?.currentContext;
          _pendingRevealCardId = null;
          if (ctx2 != null) {
            Scrollable.ensureVisible(
              ctx2,
              alignment: 0.12,
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
            );
          }
          _flashHighlight(id);
        });
      });
      return;
    }
    _pendingRevealCardId = null;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.12,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
    _flashHighlight(id);
  }

  Future<void> _finishEdit() async {
    if (_editSaving || !_editing) return;
    final s = state;
    final memberId = (s.currentMember?['id'] ?? '').toString().trim();
    if (memberId.isEmpty) {
      _showSnack('尚未找到当前成员，无法保存首页');
      return;
    }
    if (_editMemberId != null && memberId != _editMemberId) {
      // H9 换人：草稿属于上一位成员，直接丢弃，不写入新成员。
      _clearEditFeedback();
      setState(_resetEditState);
      _showSnack('当前成员已切换，已退出编辑，草稿未保存');
      return;
    }
    final gen = _editGeneration;
    final base = _editBasePrefs ?? HomeDashboardPrefs.defaults;
    final order = List<HomeCard>.of(_editOrder);
    final hidden = <HomeCard>{..._editHidden}..remove(HomeCard.quick);
    final sizes = <String, String>{
      for (final c in order) c.id: c.resolveSize(_editSizes[c.id]),
      for (final e in base.sizes.entries)
        if (!order.any((c) => c.id == e.key)) e.key: e.value,
    };
    final prefs = base.copyWith(
      order: order,
      hidden: hidden,
      sizes: sizes,
      display: HomeCardDisplay.toJson(_editDisplay),
    );
    final added = _lastAddedEditCard;
    final reveal = added != null && order.contains(added) ? added : null;
    setState(() => _editSaving = true);
    final bool ok;
    try {
      ok = await s.updateHomePrefs(<String, dynamic>{
        'home_json': prefs.toJsonString(),
      });
    } catch (e) {
      if (!mounted || gen != _editGeneration || !_editing) return;
      setState(() => _editSaving = false);
      _showSnack('保存失败：$e');
      return;
    }
    // H9：异步回包校验草稿 generation 与成员；取消 / 完成 / 换人后的旧回包不改界面。
    if (!mounted || gen != _editGeneration || !_editing) return;
    if (!ok) {
      setState(() => _editSaving = false);
      _showSnack('尚未找到当前成员，无法保存首页');
      return;
    }
    if (s.homePrefsSavePhase == HomePrefsSavePhase.pending) {
      // H11：本机已保存、远端待同步——保留草稿停留在编辑页，可重试或恢复原值。
      setState(() => _editSaving = false);
      return;
    }
    _overview = false;
    final synced = s.isConfigured;
    _clearEditFeedback(hideSnack: true);
    setState(() {
      _resetEditState();
      _pendingRevealCardId = reveal?.id;
    });
    if (reveal != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealPendingCard();
      });
    }
    _showSnack(
      synced ? '首页已保存 · 已同步' : '首页已保存 · 本机已保存',
      seconds: const Duration(seconds: 2),
    );
  }

  /// v2.3 H11：远端保存失败（本机已保存 · 待同步）后重试提交当前草稿。
  Future<void> _retrySaveEdit() async {
    if (_editSaving) return;
    await _finishEdit();
  }

  /// v2.3 H11：恢复进入编辑前的原布局（重新写回原始 home_json，不依赖旧撤销回调）。
  Future<void> _restoreOriginalPrefs() async {
    if (_editSaving || !_editing) return;
    final s = state;
    final memberId = (s.currentMember?['id'] ?? '').toString().trim();
    final original = _editOriginalHomeJson;
    if (memberId.isEmpty || original == null) {
      _showSnack('无法恢复原值：缺少原始配置');
      return;
    }
    if (_editMemberId != null && memberId != _editMemberId) {
      _clearEditFeedback();
      setState(_resetEditState);
      _showSnack('当前成员已切换，已退出编辑');
      return;
    }
    final gen = _editGeneration;
    setState(() => _editSaving = true);
    final ok = await s.updateHomePrefs(<String, dynamic>{
      'home_json': original,
    });
    if (!mounted || gen != _editGeneration || !_editing) return;
    if (!ok) {
      setState(() => _editSaving = false);
      _showSnack('尚未找到当前成员，无法恢复原值');
      return;
    }
    if (s.homePrefsSavePhase == HomePrefsSavePhase.pending) {
      // 本机已恢复为原值，远端仍待同步：保留在编辑页并显示状态条。
      setState(() => _editSaving = false);
      return;
    }
    _clearEditFeedback(hideSnack: true);
    setState(_resetEditState);
    _showSnack('已恢复原值', seconds: const Duration(seconds: 2));
  }

  /// v2.3 H10：家庭动态在首页被关闭时，由用户明确点按「去开启」才写入开启；
  /// 不静默修改隐私开关。
  Future<void> _enableFamilyOnHome() async {
    if (_editSaving || !_editing) return;
    final s = state;
    final gen = _editGeneration;
    final base = _editBasePrefs ?? HomeDashboardPrefs.defaults;
    final next = HomeDashboardPrefs.fromMemberSettings(s.memberSettings)
        .copyWith(showFamilyOnHome: true);
    setState(() => _editSaving = true);
    final ok = await s.updateHomePrefs(<String, dynamic>{
      'home_json': next.toJsonString(),
    });
    if (!mounted || gen != _editGeneration || !_editing) return;
    if (!ok) {
      setState(() => _editSaving = false);
      _showSnack('尚未找到当前成员，无法保存');
      return;
    }
    setState(() {
      _editBasePrefs = base.copyWith(showFamilyOnHome: true);
      _editSaving = false;
    });
    if (s.homePrefsSavePhase == HomePrefsSavePhase.pending) {
      _showSnack('已开启家庭动态 · 本机已保存，待同步');
    }
  }

  void _setEditSize(HomeCard card, String size) {
    if (_editSaving) return;
    if (!card.supportedSizes.contains(size)) return;
    setState(() => _editSizes[card.id] = size);
  }

  /// H10：显式切换某卡的展示模式（始终显示 / 有内容时显示）。
  void _setEditDisplay(HomeCard card, String mode) {
    if (_editSaving) return;
    if (!_editOrder.contains(card)) return;
    setState(() {
      _editDisplay = HomeCardDisplay.withMode(_editDisplay, card.id, mode);
    });
  }

  void _removeEditCard(HomeCard card) {
    if (_editSaving) return;
    if (card == HomeCard.quick) return;
    final idx = _editOrder.indexOf(card);
    if (idx < 0) return;
    final prevDisplay = Map<String, String>.of(_editDisplay);
    final gen = _editGeneration;
    final wasLastAdded = _lastAddedEditCard == card;
    setState(() {
      _editOrder.removeAt(idx);
      _editHidden.add(card);
      _editDisplay.remove(card.id);
      if (wasLastAdded) _lastAddedEditCard = null;
      if (_resizeCard == card) {
        _resizeCard = null;
        _resizeAccum = 0;
      }
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    _showEditActionSnack(
      text: '已移除「${card.title}」',
      duration: const Duration(seconds: 3),
      actionKey: const ValueKey('home_edit_undo'),
      onAction: () {
        // H9：撤销只作用于同一草稿 generation；取消/完成/换人后失效。
        if (!mounted || !_editing || _editSaving) return;
        if (gen != _editGeneration) return;
        setState(() {
          if (!_editOrder.contains(card)) {
            _editOrder.insert(idx.clamp(0, _editOrder.length), card);
          }
          _editHidden.remove(card);
          _editDisplay = HomeCardDisplay.withMode(
            _editDisplay,
            card.id,
            prevDisplay[card.id] ?? HomeCardDisplay.auto,
          );
        });
      },
    );
  }

  /// H7/H8：手动添加的卡默认「始终显示」（空数据也占位），同时自动滚到新卡并高亮，
  /// 底部提示「已加入，点完成保存」并提供本次添加的撤销。
  void _addEditCard(HomeCard card) {
    if (_editSaving) return;
    if (_editOrder.contains(card)) return;
    if (card == HomeCard.family &&
        !(_editBasePrefs?.showFamilyOnHome ?? true)) {
      _showSnack('家庭动态已在首页关闭，请先点「去开启」');
      return;
    }
    final prevDisplay = Map<String, String>.of(_editDisplay);
    final gen = _editGeneration;
    final defaultMode = card.requiresData
        ? HomeCardDisplay.always
        : HomeCardDisplay.modeOf(_editDisplay, card.id);
    setState(() {
      _editHidden.remove(card);
      if (!_editOrder.contains(card)) _editOrder.add(card);
      _editSizes.putIfAbsent(card.id, () => card.defaultSize);
      _editDisplay = HomeCardDisplay.withMode(
        _editDisplay,
        card.id,
        defaultMode,
      );
      _lastAddedEditCard = card;
    });
    _showEditActionSnack(
      text: '已加入「${card.title}」，点完成保存',
      duration: const Duration(seconds: 4),
      actionKey: const ValueKey('home_edit_undo_add'),
      onAction: () {
        if (!mounted || !_editing || _editSaving) return;
        if (gen != _editGeneration) return;
        setState(() {
          _editOrder.remove(card);
          _editHidden.add(card);
          _editDisplay = HomeCardDisplay.withMode(
            _editDisplay,
            card.id,
            prevDisplay[card.id] ?? HomeCardDisplay.auto,
          );
          if (_lastAddedEditCard == card) _lastAddedEditCard = null;
          if (_resizeCard == card) {
            _resizeCard = null;
            _resizeAccum = 0;
          }
        });
      },
    );
    _scrollEditToCard(card.id);
  }

  void _onEditReorder(int oldIndex, int newIndex) {
    if (_editSaving) return;
    if (oldIndex < 0 || oldIndex >= _editOrder.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex < 0) newIndex = 0;
    if (newIndex >= _editOrder.length) newIndex = _editOrder.length - 1;
    setState(() {
      final card = _editOrder.removeAt(oldIndex);
      _editOrder.insert(newIndex, card);
    });
  }

  void _onResizeDragStart(HomeCard card) {
    if (_editSaving) return;
    _resizeCard = card;
    _resizeAccum = 0;
  }

  void _onResizeDragUpdate(HomeCard card, double dy) {
    if (_editSaving) return;
    final sizes = card.supportedSizes;
    if (sizes.length < 2) return;
    if (_resizeCard != card) {
      _resizeCard = card;
      _resizeAccum = 0;
    }
    _resizeAccum += dy;
    const step = 24.0;
    var idx = sizes.indexOf(_editSizeFor(card));
    if (idx < 0) idx = sizes.indexOf(card.defaultSize);
    var next = idx;
    while (_resizeAccum >= step && next < sizes.length - 1) {
      next += 1;
      _resizeAccum -= step;
    }
    while (_resizeAccum <= -step && next > 0) {
      next -= 1;
      _resizeAccum += step;
    }
    if (next != idx) {
      setState(() => _editSizes[card.id] = sizes[next]);
    }
  }

  void _onResizeDragEnd(HomeCard card) {
    if (_resizeCard == card) {
      _resizeCard = null;
      _resizeAccum = 0;
    }
  }

  String _editCardSummary(HomeCard card) {
    switch (card) {
      case HomeCard.date:
        return '日期 · 问候 · 地区';
      case HomeCard.weather:
        return '实时天气 / 简报天气兜底';
      case HomeCard.metrics:
        return '本月预算 · 剩余 · 进度';
      case HomeCard.oil:
        return '92 / 95 / 98 / 0号 · 下次调价';
      case HomeCard.ai:
        return '问 AI 输入条与建议';
      case HomeCard.today:
        return '接下来 · 今日安排时间轴';
      case HomeCard.quick:
        return '记一笔 / 万能拍一拍 / 添待办';
      case HomeCard.reminders:
        return '需要留意 · 有内容才出现';
      case HomeCard.family:
        return '家庭动态 · 有内容才出现';
      case HomeCard.briefing:
        return '今日简报 · 未读角标';
      case HomeCard.footprint:
        return '足迹缩略 · 有内容才出现';
      case HomeCard.package:
        return '快递在途 · 有内容才出现';
      case HomeCard.health:
        return '健康与用药 · 有内容才出现';
    }
  }

  Widget _buildEditPage(
    HomeDashboardData data,
    _HomePalette palette,
    EdgeInsets pad,
    double ts,
  ) {
    final hPad = MediaQuery.sizeOf(context).width < 350 ? 14.0 : 16.0;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _editing) _cancelEdit();
      },
      child: ColoredBox(
        key: const ValueKey('home_root'),
        color: palette.bg,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width =
                constraints.maxWidth.isFinite && constraints.maxWidth > 0
                ? constraints.maxWidth
                : 360.0;
            final draft = _editDraftPrefs();
            // v2.3：与首页共用「实际可见卡」计算（按真实数据在场过滤），
            // 按需卡无数据时不吃一屏预算，也不误报超屏。
            final present = _presentCardsFor(data);
            final layout = HomeDashboardLayout.compute(
              width: width,
              textScale: ts,
              prefs: draft,
              presentCards: present,
            );
            final used = layout.totalHeight;
            final budget = layout.budget;
            final ratio = budget > 0 ? (used / budget).clamp(0.0, 1.0) : 0.0;
            final familyAllowed = _editBasePrefs?.showFamilyOnHome ?? true;
            final addable = HomeCard.values
                .where(
                  (c) =>
                      !_editOrder.contains(c) &&
                      (c != HomeCard.family || familyAllowed),
                )
                .toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: EdgeInsets.fromLTRB(hPad, pad.top + 8, hPad, 4),
                  child: Row(
                    children: <Widget>[
                      Text(
                        '编辑首页',
                        key: const ValueKey('home_edit_title'),
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                          color: palette.ink,
                        ),
                      ),
                      const Spacer(),
                      TextButton(
                        key: const ValueKey('home_edit_cancel'),
                        style: TextButton.styleFrom(
                          foregroundColor: palette.inkSecondary,
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: _editSaving ? null : _cancelEdit,
                        child: const Text('取消', style: TextStyle(fontSize: 14)),
                      ),
                      const SizedBox(width: 2),
                      FilledButton(
                        key: const ValueKey('home_edit_done'),
                        style: FilledButton.styleFrom(
                          backgroundColor: palette.terracotta,
                          foregroundColor: Colors.white,
                          minimumSize: const Size(48, 48),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 6,
                          ),
                        ),
                        onPressed: _editSaving ? null : _finishEdit,
                        child: Text(
                          _editSaving ? '保存中…' : '完成',
                          style: const TextStyle(fontSize: 14),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 6),
                  child: Container(
                    key: const ValueKey('home_edit_budget_bar'),
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                    decoration: BoxDecoration(
                      color: palette.card,
                      borderRadius: BorderRadius.circular(16),
                      border: layout.fitsBudget
                          ? null
                          : Border.all(
                              color: palette.coral.withValues(alpha: 0.5),
                            ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '已占用 ${used.round()} / ${budget.round()}dp',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: _tabular(
                                  TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    height: 1.2,
                                    color: layout.fitsBudget
                                        ? palette.inkSecondary
                                        : palette.coral,
                                  ),
                                ),
                              ),
                            ),
                            Text(
                              '${(ratio * 100).round()}%',
                              style: _tabular(
                                TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  height: 1.2,
                                  color: layout.fitsBudget
                                      ? palette.terracotta
                                      : palette.coral,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            value: ratio,
                            minHeight: 5,
                            backgroundColor: palette.track,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              layout.fitsBudget
                                  ? palette.terracotta
                                  : palette.coral,
                            ),
                          ),
                        ),
                        if (!layout.fitsBudget) ...<Widget>[
                          const SizedBox(height: 6),
                          Text(
                            '已超出一屏，可滚动查看',
                            key: const ValueKey('home_edit_overflow_hint'),
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              height: 1.25,
                              color: palette.coral,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (MediaQuery.sizeOf(context).height > 620)
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      TextButton.icon(
                        onPressed: _editSaving
                            ? null
                            : () => setState(
                                () => _editOrder = _dailyOrder(_editOrder),
                              ),
                        icon: const Icon(Icons.vertical_align_top, size: 16),
                        label: const Text('常用和今日提前'),
                      ),
                      TextButton(
                        onPressed: _editFavorites,
                        child: const Text('常用设置'),
                      ),
                    ],
                  ),
                if (_editSaving ||
                    state.homePrefsSavePhase != HomePrefsSavePhase.idle)
                  _buildEditSaveStatus(palette, hPad),
                Expanded(
                  child: _editOrder.isEmpty
                      ? Center(
                          child: Text(
                            '首页暂无卡片，从下方添加模块',
                            style: TextStyle(
                              fontSize: 13,
                              color: palette.inkSecondary,
                            ),
                          ),
                        )
                      : ReorderableListView.builder(
                          key: const ValueKey('home_edit_list'),
                          scrollController: _editScrollController,
                          // H7：带「撤销」的提示显示时为列表底部多留空间，
                          // 让新加入卡片（含底部展示模式按钮）整体滚到提示上方。
                          padding: EdgeInsets.fromLTRB(
                            hPad,
                            4,
                            hPad,
                            _editActionSnackVisible ? 108 : 8,
                          ),
                          buildDefaultDragHandles: false,
                          itemCount: _editOrder.length,
                          onReorder: _onEditReorder,
                          proxyDecorator: (child, index, animation) {
                            return Material(
                              color: Colors.transparent,
                              elevation: 0,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(16),
                                  boxShadow: palette.dark
                                      ? null
                                      : <BoxShadow>[
                                          BoxShadow(
                                            color: const Color(0xFF1B1F27)
                                                .withValues(alpha: 0.10),
                                            blurRadius: 18,
                                            offset: const Offset(0, 8),
                                          ),
                                        ],
                                ),
                                child: child,
                              ),
                            );
                          },
                          itemBuilder: (ctx, index) => _buildEditCardTile(
                            index,
                            _editOrder[index],
                            palette,
                            present,
                          ),
                        ),
                ),
                Container(
                  key: const ValueKey('home_edit_add_bar'),
                  padding: EdgeInsets.fromLTRB(hPad, 6, hPad, pad.bottom + 8),
                  decoration: BoxDecoration(
                    color: palette.bg,
                    border: Border(top: BorderSide(color: palette.hairline)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      if (!familyAllowed)
                        Row(
                          key: const ValueKey('home_edit_family_off'),
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '家庭动态已在首页关闭，开启后才能添加',
                                maxLines: 2,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.3,
                                  fontWeight: FontWeight.w600,
                                  color: palette.coral,
                                ),
                              ),
                            ),
                            TextButton(
                              key: const ValueKey('home_edit_family_enable'),
                              style: TextButton.styleFrom(
                                foregroundColor: palette.terracotta,
                                minimumSize: const Size(48, 40),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              onPressed: _editSaving
                                  ? null
                                  : _enableFamilyOnHome,
                              child: const Text(
                                '去开启',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      Row(
                        children: <Widget>[
                          Text(
                            '+ 添加模块',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              height: 1.2,
                              color: palette.inkSecondary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: addable.isEmpty
                                ? Text(
                                    '全部模块都已添加',
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: palette.inkTertiary,
                                    ),
                                  )
                                : SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      children: <Widget>[
                                        for (
                                          var i = 0;
                                          i < addable.length;
                                          i++
                                        ) ...<Widget>[
                                          if (i > 0) const SizedBox(width: 6),
                                          _editAddChip(addable[i], palette),
                                        ],
                                      ],
                                    ),
                                  ),
                          ),
                        ],
                      ),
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

  /// v2.3 H11：保存状态条 —— 区分「保存中… / 本机已保存 / 待同步 / 已同步」，
  /// 待同步时保留草稿并给出「重试」与「恢复原值」；保存期间按钮禁用。
  Widget _buildEditSaveStatus(_HomePalette palette, double hPad) {
    final s = state;
    final pending = s.homePrefsSavePhase == HomePrefsSavePhase.pending;
    final label = _editSaving
        ? '保存中…'
        : (s.homePrefsSavePhase == HomePrefsSavePhase.idle
              ? '本机已保存'
              : s.homePrefsSavePhase.label);
    final buttonStyle = TextButton.styleFrom(
      foregroundColor: palette.terracotta,
      minimumSize: const Size(48, 40),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      tapTargetSize: MaterialTapTargetSize.padded,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 6),
      child: Container(
        key: const ValueKey('home_edit_save_status'),
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        decoration: BoxDecoration(
          color: pending ? palette.coralSoft : palette.terracottaSoft,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  _editSaving
                      ? Icons.cloud_upload_outlined
                      : (pending
                            ? Icons.cloud_off_outlined
                            : Icons.cloud_done_outlined),
                  size: 16,
                  color: pending ? palette.coral : palette.terracotta,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    label,
                    key: const ValueKey('home_edit_save_status_text'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      height: 1.3,
                      color: pending ? palette.coral : palette.ink,
                    ),
                  ),
                ),
                if (pending)
                  TextButton(
                    key: const ValueKey('home_edit_retry'),
                    style: buttonStyle,
                    onPressed: _editSaving ? null : _retrySaveEdit,
                    child: const Text('重试'),
                  ),
                if (pending)
                  TextButton(
                    key: const ValueKey('home_edit_restore'),
                    style: buttonStyle,
                    onPressed: _editSaving ? null : _restoreOriginalPrefs,
                    child: const Text('恢复原值'),
                  ),
              ],
            ),
            if (pending)
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 0, 8, 4),
                child: Text(
                  '远端保存失败，草稿仍保留在本机；可重试或恢复原值',
                  key: const ValueKey('home_edit_save_error'),
                  maxLines: 2,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.3,
                    color: palette.inkSecondary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// v2.3 H8/H10：编辑卡片里的展示模式与固定位置说明。
  /// 固定卡与快捷卡只说明规则；缩放/常驻仅由显式按钮或手柄触发。
  Widget _editDisplayControls(HomeCard card, _HomePalette palette) {
    final familyAllowed = _editBasePrefs?.showFamilyOnHome ?? true;
    final isQuick = card == HomeCard.quick;
    final always = HomeCardDisplay.isAlways(_editDisplay, card.id);
    // 非按需卡（日期/天气/预算/油价/问 AI/今日安排/简报）本身常驻首页，
    // 展示规则统一按「始终显示」标注，不误写成「有内容时显示」。
    final showAlwaysLabel = always || !card.requiresData;
    final pinned = _editBasePrefs?.pinned.contains(card) ?? false;
    final btnStyle = TextButton.styleFrom(
      foregroundColor: palette.terracotta,
      minimumSize: const Size(48, 40),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      tapTargetSize: MaterialTapTargetSize.padded,
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
    );
    Widget badge(String text, String keyId) => Container(
      key: ValueKey<String>(keyId),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: palette.track,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          height: 1.2,
          color: palette.inkSecondary,
        ),
      ),
    );
    final trigger = card == HomeCard.family && !familyAllowed
        ? '家庭动态已在首页关闭（隐私开关未开启，不会出现）'
        : HomeCardDisplay.triggerFor(card.id);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            runSpacing: 2,
            children: <Widget>[
              if (pinned) badge('固定 · 首页顶部', 'home_edit_pinned_${card.id}'),
              if (!isQuick)
                badge(
                  showAlwaysLabel
                      ? HomeCardDisplay.modeLabel(HomeCardDisplay.always)
                      : HomeCardDisplay.modeLabel(HomeCardDisplay.auto),
                  'home_edit_mode_${card.id}',
                ),
              if (card.requiresData && !always)
                TextButton(
                  key: ValueKey<String>('home_edit_always_${card.id}'),
                  style: btnStyle,
                  onPressed: _editSaving
                      ? null
                      : () => _setEditDisplay(card, HomeCardDisplay.always),
                  child: const Text('一键常驻'),
                ),
              if (card.requiresData && always)
                TextButton(
                  key: ValueKey<String>('home_edit_auto_${card.id}'),
                  style: btnStyle,
                  onPressed: _editSaving
                      ? null
                      : () => _setEditDisplay(card, HomeCardDisplay.auto),
                  child: const Text('改回有内容时显示'),
                ),
            ],
          ),
        ),
        if (card.requiresData)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
            child: Text(
              '触发条件：$trigger',
              key: ValueKey<String>('home_edit_trigger_${card.id}'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 1.3,
                color: palette.inkTertiary,
              ),
            ),
          ),
        if (card == HomeCard.family && !familyAllowed)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
            child: Text(
              '家庭动态关闭时不会显示在首页；从下方「去开启」可回到首页，'
              '这是账号级隐私开关，不会自动打开。',
              key: const ValueKey('home_edit_family_off_note'),
              style: TextStyle(fontSize: 12, height: 1.3, color: palette.coral),
            ),
          ),
      ],
    );
  }

  /// v2.3 首页编辑无障碍：尺寸胶囊文字 ≥14sp、触控目标 48×48dp。
  Widget _editSizeChip(HomeCard card, String size, _HomePalette palette) {
    final selected = _editSizeFor(card) == size;
    final radius = BorderRadius.circular(999);
    return Semantics(
      button: true,
      selected: selected,
      label: '${card.title} 尺寸 $size',
      child: SizedBox(
        width: 48,
        height: 48,
        child: Material(
          color: Colors.transparent,
          borderRadius: radius,
          child: InkWell(
            key: ValueKey<String>('home_edit_size_${card.id}_$size'),
            borderRadius: radius,
            onTap: _editSaving ? null : () => _setEditSize(card, size),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: selected ? palette.terracottaSoft : palette.track,
                  borderRadius: radius,
                ),
                child: Text(
                  size,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    height: 1.15,
                    color: selected ? palette.terracotta : palette.inkSecondary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _editAddChip(HomeCard card, _HomePalette palette) {
    final radius = BorderRadius.circular(999);
    return Material(
      color: palette.card,
      borderRadius: radius,
      child: InkWell(
        key: ValueKey<String>('home_edit_add_${card.id}'),
        borderRadius: radius,
        onTap: _editSaving ? null : () => _addEditCard(card),
        child: Container(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(color: palette.hairline),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(Icons.add_rounded, size: 16, color: palette.terracotta),
              const SizedBox(width: 4),
              Text(
                card.title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  color: palette.ink,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEditCardTile(
    int index,
    HomeCard card,
    _HomePalette palette,
    Set<HomeCard> present,
  ) {
    final sizes = card.supportedSizes;
    final fixedSize = sizes.length <= 1;
    final isQuick = card == HomeCard.quick;
    // v2.3：按需卡已添加但当前无数据 → 标明「已添加 · 暂无数据」，不吃一屏预算。
    final noData = card.requiresData && !present.contains(card);
    final highlighted = _editHighlightCardId == card.id;
    return Padding(
      key: ValueKey<String>('home_edit_card_${card.id}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: AnimatedContainer(
        key: highlighted
            ? ValueKey<String>('home_edit_highlight_${card.id}')
            : null,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        decoration: highlighted
            ? palette
                  .cardDecoration(radius: 16)
                  .copyWith(
                    border: Border.all(color: palette.terracotta, width: 1.6),
                  )
            : palette.cardDecoration(radius: 16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  // 拖拽手柄 48×48dp。
                  ReorderableDragStartListener(
                    index: index,
                    enabled: !_editSaving,
                    child: SizedBox(
                      key: ValueKey<String>('home_edit_drag_${card.id}'),
                      width: 48,
                      height: 48,
                      child: Center(
                        child: Icon(
                          Icons.drag_handle_rounded,
                          size: 20,
                          color: palette.inkSecondary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: <Widget>[
                          if (fixedSize)
                            Container(
                              key: ValueKey<String>(
                                'home_edit_fixed_${card.id}',
                              ),
                              constraints: const BoxConstraints(minHeight: 48),
                              alignment: Alignment.center,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              decoration: BoxDecoration(
                                color: palette.track,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '固定尺寸',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  height: 1.15,
                                  color: palette.inkSecondary,
                                ),
                              ),
                            )
                          else
                            for (final s in sizes)
                              _editSizeChip(card, s, palette),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  // 缩放手柄 48×48dp：上下拖动吸附 S/M/L。
                  Semantics(
                    button: true,
                    label: '上下拖动调整${card.title}尺寸',
                    child: GestureDetector(
                      key: ValueKey<String>('home_edit_resize_${card.id}'),
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragStart: (fixedSize || _editSaving)
                          ? null
                          : (_) => _onResizeDragStart(card),
                      onVerticalDragUpdate: (fixedSize || _editSaving)
                          ? null
                          : (d) => _onResizeDragUpdate(card, d.delta.dy),
                      onVerticalDragEnd: (fixedSize || _editSaving)
                          ? null
                          : (_) => _onResizeDragEnd(card),
                      onVerticalDragCancel: (fixedSize || _editSaving)
                          ? null
                          : () => _onResizeDragEnd(card),
                      child: SizedBox(
                        width: 48,
                        height: 48,
                        child: Center(
                          child: Container(
                            width: 32,
                            height: 30,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: fixedSize
                                  ? palette.track
                                  : palette.terracottaSoft,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Icon(
                              Icons.swap_vert_rounded,
                              size: 18,
                              color: fixedSize
                                  ? palette.inkTertiary
                                  : palette.terracotta,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (!isQuick)
                    SizedBox(
                      width: 48,
                      height: 48,
                      child: IconButton(
                        key: ValueKey<String>('home_edit_remove_${card.id}'),
                        tooltip: '移除',
                        padding: EdgeInsets.zero,
                        iconSize: 20,
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.padded,
                          minimumSize: const Size(48, 48),
                          fixedSize: const Size(48, 48),
                          padding: EdgeInsets.zero,
                        ),
                        onPressed: _editSaving
                            ? null
                            : () => _removeEditCard(card),
                        icon: Icon(
                          Icons.remove_circle_outline_rounded,
                          color: palette.coral,
                        ),
                      ),
                    )
                  else
                    const SizedBox(width: 48, height: 48),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
                child: Row(
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        card.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          height: 1.25,
                          color: palette.ink,
                        ),
                      ),
                    ),
                    if (isQuick) ...<Widget>[
                      const SizedBox(width: 6),
                      Text(
                        '始终显示',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.2,
                          color: palette.inkTertiary,
                        ),
                      ),
                    ],
                    if (noData) ...<Widget>[
                      const SizedBox(width: 6),
                      Container(
                        key: ValueKey<String>('home_edit_nodata_${card.id}'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: palette.track,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '已添加 · 暂无数据',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                            color: palette.inkSecondary,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _editCardSummary(card),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.25,
                          color: palette.inkSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              _editDisplayControls(card, palette),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 页面骨架：暖底 + 可滚动 ListView + 下拉刷新
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final palette = _HomePalette.of(context);
    final pad = MediaQuery.paddingOf(context);
    final ts = MediaQuery.textScalerOf(context).scale(1.0);
    final now = DateTime.now();
    final focusProjection = _homeFocusProjection(now);
    final activeTpl = HomeTemplateStore.instance.effectiveFor(
      (state.currentMember?['id'] ?? '').toString(),
    );
    final tplStyle = HomeTemplateStyle.of(activeTpl, dark: palette.dark);
    return ColoredBox(
      key: const ValueKey('home_root'),
      color: palette.dark ? palette.bg : tplStyle.pageBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width =
              constraints.maxWidth.isFinite && constraints.maxWidth > 0
              ? constraints.maxWidth
              : 360.0;
          final data = HomeDashboardData.fromState(
            state,
            localMemberId: state.displayMemberId,
            now: now,
            // v2.0：动态农历/节气节假日 ∪ 2026-2027 静态连休兜底。
            holidays: AppState.cnHolidaySetFor(now.year),
          );
          if (_editing) {
            return _buildEditPage(data, palette, pad, ts);
          }
          // 待核对账单也算「需要留意」：即使模型提醒为空，有待核对时也让该区浮现。
          final present = _presentCardsFor(data);
          final layout = HomeDashboardLayout.compute(
            width: width,
            textScale: ts,
            prefs: _initialLayout(data.prefs),
            presentCards: present,
          );
          final visible = layout.visibleCards;
          final compact = width < 350;
          final densish = !layout.adaptive;
          final hPad = compact ? 14.0 : 18.0;
          // v2.0 排版规范：卡片间距统一 10–12；自适应（大字体/舒适/窄屏）保留更大呼吸间距。
          final gap = densish ? 7.0 : (layout.gap < 9 ? 9.0 : layout.gap);
          final topPad = pad.top + (layout.adaptive ? 4 : 2);
          // 未设预算的轻量行可关闭（本地状态）；L 档保留旧版完整 Hero，不在此隐藏。
          final hideBudgetEmpty =
              !data.hasBudget &&
              _budgetEmptyDismissed &&
              layout.sizeOf(HomeCard.metrics) != HomeCardSizes.l;
          final allCards = visible
              .where((c) => !(hideBudgetEmpty && c == HomeCard.metrics))
              .toList(growable: false);
          // H4：首次只推荐一项个人工具（内联卡片，可关闭；不是弹窗，不打断操作）。
          final displayCards = _overview
              ? allCards
                    .where(
                      (c) =>
                          c == HomeCard.date ||
                          c == HomeCard.quick ||
                          c == HomeCard.today ||
                          data.prefs.pinned.contains(c) ||
                          data.prefs.isAlwaysDisplayed(c),
                    )
                    .toList()
              : allCards;
          final personalTip = _overview ? null : _currentPersonalTip();
          // R1 修复：不再依据估算高度锁死滚动。短页仍可下拉刷新，超屏内容由真实
          // maxScrollExtent 自然决定滚动范围。
          const physics = AlwaysScrollableScrollPhysics();
          return Stack(
            children: <Widget>[
              Positioned.fill(
                child: RefreshIndicator(
                  key: const ValueKey('home_refresh'),
                  onRefresh: _handleRefresh,
                  color: palette.terracotta,
                  backgroundColor: palette.card,
                  child: ListView(
                    key: const ValueKey('home_scroll'),
                    controller: _scrollController,
                    physics: physics,
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      topPad,
                      hPad,
                      pad.bottom + (densish ? 8 : 18),
                    ),
                    children: <Widget>[
                      // 首页第一屏第一件事：最需要本人处理的一条（+ 最多两条
                      // 摘要）。没有候选时整块不出现，原布局保持不变。
                      if (focusProjection.isNotEmpty) ...<Widget>[
                        HomeFocusCard(
                          key: const ValueKey<String>('home_focus_card'),
                          projection: focusProjection,
                          onTap: _openHomeFocusItem,
                        ),
                        SizedBox(height: gap),
                      ],
                      // v2.0：场景自动切换轻提示（仅 notice 非空时出现；一行、可撤销）。
                      if (state.sceneSwitchNotice != null) ...<Widget>[
                        _buildSceneSwitchBanner(
                          state.sceneSwitchNotice!,
                          palette,
                        ),
                        SizedBox(height: gap),
                      ],
                      if (!displayCards.contains(HomeCard.date)) ...[
                        _buildBentoStrip(data, palette, tplStyle, now),
                        SizedBox(height: gap),
                        HomeJourneys(state: state, now: now),
                      ],
                      for (var i = 0; i < displayCards.length; i++) ...<Widget>[
                        if (i > 0) SizedBox(height: gap),
                        _wrapHomeCard(
                          displayCards[i],
                          _buildCard(
                            displayCards[i],
                            data: data,
                            palette: palette,
                            now: now,
                            compact: compact,
                            layout: layout,
                          ),
                          data.prefs,
                          layout,
                          palette,
                        ),
                        if (displayCards[i] == HomeCard.date) ...<Widget>[
                          SizedBox(height: gap),
                          _buildBentoStrip(data, palette, tplStyle, now),
                          SizedBox(height: gap),
                          HomeJourneys(state: state, now: now),
                        ],
                      ],
                      if (_overview && state.pendingReviewCount > 0) ...[
                        SizedBox(height: gap),
                        AttentionStrip(state),
                      ],
                      if (widget.startCompact)
                        Row(
                          children: [
                            if (displayCards.contains(HomeCard.quick))
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: TextButton.icon(
                                    key: const ValueKey('home_edit_entry'),
                                    onPressed: () => _enterEditMode(data.prefs),
                                    icon: const Icon(Icons.tune, size: 17),
                                    label: const Text('首页布局'),
                                  ),
                                ),
                              ),
                            TextButton.icon(
                              key: const ValueKey('home_more_cards'),
                              onPressed: () {
                                setState(() => _overview = !_overview);
                                if (_overview && _scrollController.hasClients)
                                  _scrollController.jumpTo(0);
                              },
                              icon: Icon(
                                _overview
                                    ? Icons.expand_more
                                    : Icons.expand_less,
                              ),
                              label: Text(_overview ? '更多卡片' : '收起卡片'),
                            ),
                          ],
                        ),
                      if (personalTip != null) ...<Widget>[
                        SizedBox(height: gap),
                        _buildPersonalToolTip(palette, personalTip),
                      ],
                      SizedBox(height: densish ? 2 : 6),
                      if (MediaQuery.textScalerOf(context).scale(12) >= 17)
                        _buildFooter(palette, dense: densish),
                    ],
                  ),
                ),
              ),
              // 滚动时顶部暖底渐隐遮罩：不拦截点击（IgnorePointer）。
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: IgnorePointer(
                  key: const ValueKey('home_top_fade'),
                  child: AnimatedOpacity(
                    opacity: _scrolled ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: Container(
                      height: pad.top + 44,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            palette.bg,
                            palette.bg.withValues(alpha: 0.94),
                            palette.bg.withValues(alpha: 0.0),
                          ],
                          stops: const <double>[0.0, 0.58, 1.0],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// v2.0：首页卡片自然高度（高度 = max(内容自然高度, 该档最小高度)，不再按预算拉伸）；
  /// 同时由 GestureDetector 接管长按手势（500ms）进入编辑态，避免误触卡片自身动作。
  Widget _wrapHomeCard(
    HomeCard card,
    Widget child,
    HomeDashboardPrefs prefs,
    HomeDashboardLayout layout,
    _HomePalette palette,
  ) {
    final minH = layout.minHeightOf(card);
    final highlighted = _highlightCardId == card.id;
    return GestureDetector(
      key: ValueKey<String>('home_card_${card.id}'),
      behavior: HitTestBehavior.opaque,
      onLongPress: () => _enterEditMode(prefs),
      child: AnimatedContainer(
        key: highlighted
            ? ValueKey<String>('home_card_highlight_${card.id}')
            : null,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        padding: highlighted ? const EdgeInsets.all(2) : EdgeInsets.zero,
        decoration: highlighted
            ? BoxDecoration(
                color: palette.terracottaSoft,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: palette.terracotta, width: 1.4),
              )
            : null,
        child: ConstrainedBox(
          key: _anchorFor(card.id),
          constraints: BoxConstraints(minHeight: minH > 0 ? minH : 0),
          child: child,
        ),
      ),
    );
  }

  Widget _buildCard(
    HomeCard card, {
    required HomeDashboardData data,
    required _HomePalette palette,
    required DateTime now,
    required bool compact,
    required HomeDashboardLayout layout,
  }) {
    final size = layout.sizeOf(card);
    final memberId = (state.currentMember?['id'] ?? '').toString();
    final tpl = HomeTemplateStore.instance.effectiveFor(memberId);
    final tplStyle = HomeTemplateStyle.of(tpl, dark: palette.dark);
    switch (card) {
      case HomeCard.date:
        final header = _buildHeader(data, palette, now);
        if (tpl == HomeTemplate.mountains) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: CustomPaint(
              painter: DailyMountainPainter(
                bg: tplStyle.pageBg,
                sky: tplStyle.heroTop,
                rock: tplStyle.hill,
                sun: tplStyle.sun,
                dark: palette.dark,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 2, 6, 6),
                child: header,
              ),
            ),
          );
        }
        if (tpl == HomeTemplate.leisure) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              header,
              const SizedBox(height: 10),
              HomeLeisureContinue(
                key: ValueKey(memberId),
                memberScope: leisureScopeOfMember(state.currentMember),
                backgroundColor: tplStyle.cardBg,
                borderColor: tplStyle.hairline,
                accentColor: tplStyle.accent,
                inkColor: palette.ink,
                secondaryInkColor: palette.inkSecondary,
                onOpenReader: (recent) {
                  final music = recent?.mediaType == 'music';
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ReaderLibraryPage(
                        state: state,
                        resumeId: music ? null : recent?.id,
                      ),
                    ),
                  );
                },
                onOpenMusic: (recent) {
                  final music = recent?.mediaType == 'music';
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => MusicLibraryPage(
                        state: state,
                        resumeId: music ? recent?.id : null,
                      ),
                    ),
                  );
                },
                onSwitchToDaily: () => HomeTemplateStore.instance.apply(
                  memberId,
                  HomeTemplate.mountains,
                ),
              ),
            ],
          );
        }
        // timeline（纸页时光）：超大日期数字 + 细墨分隔线
        final schedCount = data.schedule.length;
        final summary = schedCount > 0 ? '今天有 $schedCount 件安排' : '本周日程 · 点此查看';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            header,
            const SizedBox(height: 6),
            InkWell(
              onTap: () => _handleTap(HomeTap.weekViewPage),
              child: PaperTimelineHero(
                dayNumber: now.day,
                weekdayLabel: '星期${_weekdays[now.weekday - 1]}',
                summaryLabel: summary,
                style: tplStyle,
                inkColor: palette.ink,
                secondaryInkColor: palette.inkSecondary,
              ),
            ),
          ],
        );
      case HomeCard.weather:
        return _buildWeatherCard(palette, size);
      case HomeCard.metrics:
        return _buildMetrics(data, palette, size, now);
      case HomeCard.oil:
        return _buildOilCard(palette, size);
      case HomeCard.ai:
        return _buildAiCard(palette, size, compact);
      case HomeCard.today:
        return _buildToday(data, palette, size, dense: !layout.adaptive);
      case HomeCard.quick:
        return _buildQuick(
          palette,
          compact,
          size,
          columns: layout.quickColumns,
          data: data,
        );
      case HomeCard.reminders:
        return _buildAttention(data, palette, size, dense: !layout.adaptive);
      case HomeCard.family:
        return _buildFamily(data, palette, now, size, dense: !layout.adaptive);
      case HomeCard.briefing:
        return _buildBriefing(palette, size, dense: !layout.adaptive);
      case HomeCard.footprint:
        return _buildFootprintCard(data, palette, size);
      case HomeCard.package:
        return _buildPackageCard(data, palette, size);
      case HomeCard.health:
        return _buildHealthCard(data, palette, size);
    }
  }

  Widget _buildBentoStrip(
    HomeDashboardData data,
    _HomePalette p,
    HomeTemplateStyle tplStyle,
    DateTime now,
  ) {
    final w = _weather;
    final weatherFallback = homeWeatherShort(state.briefing);
    final weatherVal = w != null
        ? '${w.tempText} ${zhWeatherLabel(w.condition)}'
        : (weatherFallback.isNotEmpty ? weatherFallback : '点击查看');

    final oil = _effectiveOil;
    final grades = oil == null
        ? const <({String label, double? price})>[]
        : oilCompactGrades(oil)
              .where((g) => g.price != null)
              .toList(growable: false);
    final oilVal = grades.isNotEmpty
        ? '${grades.first.label} ${grades.first.price!.toStringAsFixed(2)}'
        : _oilLoading
        ? '获取中'
        : '点此重试';

    final region = state.region;
    final city = kTrafficCityPresets
        .where(
          (p) =>
              ['chengdu', 'hangzhou', 'xian'].contains(p.id) &&
              region.label.contains(p.label),
        )
        .firstOrNull;
    final traffic = city == null
        ? (value: '查看规则', highlight: false)
        : computeHomeBentoTrafficStatus(now, cityId: city.id);
    final waiting = state.packages.where((e) => e['status'] == 'pickup').length;
    final pkgVal = waiting > 0
        ? "$waiting 件待取"
        : data.packageCount > 0
        ? '${data.packageCount} 件在途'
        : '无在途';

    return HomeBentoStrip(
      style: tplStyle,
      inkColor: p.ink,
      secondaryInkColor: p.inkSecondary,
      cells: <HomeBentoCellData>[
        HomeBentoCellData(
          keyName: 'weather',
          icon: w != null
              ? _weatherIcon(w.category, isDay: w.isDay)
              : Icons.wb_sunny_outlined,
          label: '天气',
          value: weatherVal,
          onTap: () => showHomeWeatherSheet(context, state, current: _weather),
        ),
        HomeBentoCellData(
          keyName: 'oil',
          icon: Icons.local_gas_station_outlined,
          label: oil != null && isOilStaticFallback(oil) ? '参考油价' : '油价',
          value: oilVal,
          onTap: () {
            if (grades.isEmpty) _loadOil(force: true);
            showOilPriceDetailSheet(context, state);
          },
        ),
        HomeBentoCellData(
          keyName: 'traffic',
          icon: Icons.directions_car_outlined,
          label: '今日限行',
          value: traffic.value,
          highlight: traffic.highlight,
          onTap: () => _openPage(VehiclesPage(state: state)),
        ),
        HomeBentoCellData(
          keyName: 'packages',
          icon: Icons.inventory_2_outlined,
          label: '快递',
          value: pkgVal,
          highlight: data.packageCount > 0,
          onTap: () =>
              _openPage(PersonalExtrasPage(state: state, initialTab: 2)),
        ),
      ],
    );
  }

  Widget _buildFooter(_HomePalette p, {bool dense = false}) {
    return Center(
      child: TextButton.icon(
        key: const ValueKey('home_all_features_btn'),
        style: TextButton.styleFrom(
          foregroundColor: p.inkSecondary,
          padding: EdgeInsets.symmetric(
            horizontal: 12,
            vertical: dense ? 4 : 8,
          ),
          minimumSize: Size(0, dense ? 30 : 36),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.2,
            height: dense ? 1.2 : null,
          ),
        ),
        onPressed: _openAllFeatures,
        icon: const Icon(Icons.grid_view_rounded, size: 15),
        label: const Text('全部功能'),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 1. 无框轻盈顶部：日期 · 星期 · 问候 · 地区 chip ｜ 同步点 · 侧栏按钮
  //    v1.9：天气升级为独立卡片（HomeCard.weather），顶栏不再放天气 chip。
  // ---------------------------------------------------------------------------

  Widget _headerIcon({
    required Key key,
    required IconData icon,
    required String tooltip,
    required Color color,
    required VoidCallback onTap,
    double size = 48,
  }) {
    return SizedBox(
      width: size,
      height: size,
      child: IconButton(
        key: key,
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        iconSize: 23,
        constraints: BoxConstraints(minWidth: size, minHeight: size),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          minimumSize: Size(size, size),
          padding: EdgeInsets.zero,
        ),
        onPressed: onTap,
        icon: Icon(icon, color: color),
      ),
    );
  }

  Widget _buildHeader(HomeDashboardData data, _HomePalette p, DateTime now) {
    final name = (state.currentMember?['name'] ?? '').toString().trim();
    final dateLabel = '${now.month}月${now.day}日';
    final weekday = '周${_weekdays[now.weekday - 1]}';
    final status = _syncStatus(data, p);
    final regionLabel = state.region.label;
    // v2.3：农历摘要跟随日期行（节日/法定节日 → 节气 → 农历日期），空间不足自动换行。
    final lunarLine = homeLunarLine(now);
    // v2.3：首页显示当前模式（旧 standard/elder 归一到个人 / 长辈模式标签）。
    final sceneModeLabel = featureRoleModeLabel(
      featureRoleOfScene(state.sceneMode),
    );
    final dark = p.dark;
    final activeTpl = HomeTemplateStore.instance.effectiveFor(
      (state.currentMember?['id'] ?? '').toString(),
    );
    final tplStyle = HomeTemplateStyle.of(activeTpl, dark: dark);
    final inlineTools =
        MediaQuery.sizeOf(context).width >= 344 &&
        MediaQuery.textScalerOf(context).scale(14) <= 15;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 第一行（单行清爽排布，保留 48dp 无障碍触控高度）：左菜单 + 右同步点与「全部功能 ›」。
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            _headerIcon(
              key: const ValueKey('home_menu_btn'),
              icon: Icons.menu_rounded,
              tooltip: '打开侧栏',
              color: p.ink,
              size: 48,
              onTap: widget.onOpenDrawer,
            ),
            if (inlineTools) ...[
              _headerIcon(
                key: const ValueKey('home_search_entry'),
                icon: Icons.search_rounded,
                tooltip: '搜索功能',
                color: p.ink,
                onTap: _openFeatureSearch,
              ),
              _headerIcon(
                key: const ValueKey('home_scan_entry'),
                icon: Icons.qr_code_scanner_rounded,
                tooltip: '扫一扫',
                color: p.ink,
                onTap: _handleUniversalScan,
              ),
            ],
            const Spacer(),
            if (!status.syncing && status.label == '已同步')
              Tooltip(
                message: status.tooltip,
                child: InkWell(
                  key: const ValueKey('home_sync_dot'),
                  customBorder: const CircleBorder(),
                  onTap: () => _showSyncStatusSheet(data, p),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: Container(
                        width: 9,
                        height: 9,
                        decoration: const BoxDecoration(
                          color: Color(0xFF16A34A),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
              Flexible(
                flex: 10,
                fit: FlexFit.loose,
                child: Tooltip(
                  message: status.tooltip,
                  child: Material(
                    color: tplStyle.cardBg.withValues(
                      alpha: dark ? 0.55 : 0.72,
                    ),
                    shape: const StadiumBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey('home_sync_dot'),
                      customBorder: const StadiumBorder(),
                      onTap: () => _showSyncStatusSheet(data, p),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: 48,
                          minWidth: 48,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              if (status.syncing)
                                SizedBox(
                                  width: 10,
                                  height: 10,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.8,
                                    color: status.color,
                                  ),
                                )
                              else
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: status.color,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  status.label,
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    height: 1.15,
                                    color: p.ink.withValues(alpha: 0.84),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            const SizedBox(width: 2),
            Transform.translate(
              offset: const Offset(8, 0),
              child: _headerIcon(
                key: const ValueKey('home_all_features_icon'),
                icon: Icons.grid_view_rounded,
                tooltip: '全部功能',
                color: tplStyle.accent,
                onTap: _openAllFeatures,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        // 日期 · 星期 + 模板切换胶囊（Wrap 自动换行，320dp 与 1.6x 大字绝不溢出）
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: <Widget>[
            if (activeTpl == HomeTemplate.timeline)
              Text(
                '${now.month}月 · ${now.year}',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: p.ink,
                ),
              )
            else
              Text(
                dateLabel,
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                  height: 1.1,
                  letterSpacing: -0.5,
                  color: p.ink,
                ),
              ),
            if (activeTpl != HomeTemplate.timeline)
              Text(
                weekday,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                  color: p.inkSecondary,
                ),
              ),
            HomeTemplateCyclePill(
              template: activeTpl,
              style: tplStyle,
              inkColor: p.ink,
              onTap: () {
                final memberId = (state.currentMember?['id'] ?? '').toString();
                final values = HomeTemplate.values;
                final next = values[(activeTpl.index + 1) % values.length];
                HomeTemplateStore.instance.apply(memberId, next);
              },
            ),
          ],
        ),
        if (lunarLine.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Container(
                key: const ValueKey('home_lunar_date'),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: tplStyle.accentSoft.withValues(
                    alpha: dark ? 0.65 : 0.88,
                  ),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  lunarLine,
                  style: TextStyle(
                    // 无障碍合同：农历文字 ≥14sp（不靠放宽测试掩盖）。
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                    color: tplStyle.accent,
                  ),
                ),
              ),
            ),
          ),
        const SizedBox(height: 2),
        // 问候 · 当前模式 · 地区（可点切换）：统一使用当前模板配色。
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 2,
          children: <Widget>[
            Text(
              '${_greeting(now.hour)}${name.isEmpty ? '' : '，$name'}',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                height: 1.2,
                color: p.ink.withValues(alpha: 0.82),
              ),
            ),
            Semantics(
              label: '当前模式：$sceneModeLabel',
              child: Container(
                key: const ValueKey('home_scene_mode_chip'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: tplStyle.accentSoft,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  sceneModeLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    height: 1.15,
                    color: tplStyle.accent,
                  ),
                ),
              ),
            ),
            Material(
              color: Colors.transparent,
              child: InkWell(
                key: const ValueKey('home_region_chip'),
                borderRadius: BorderRadius.circular(8),
                onTap: widget.onPickRegion,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 34),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          Icons.place_outlined,
                          size: 14,
                          color: p.inkSecondary,
                        ),
                        const SizedBox(width: 2),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: MediaQuery.sizeOf(context).width * 0.5,
                          ),
                          child: Text(
                            regionLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.25,
                              color: p.inkSecondary,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.expand_more_rounded,
                          size: 16,
                          color: p.inkTertiary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (!inlineTools)
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Material(
                  color: p.card,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(color: p.hairline),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey('home_search_entry'),
                    onTap: _openFeatureSearch,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        child: Row(
                          children: <Widget>[
                            Icon(
                              Icons.search_rounded,
                              size: 18,
                              color: p.inkTertiary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '搜索功能：还卡、转账、考试、音乐…',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  height: 1.2,
                                  color: p.inkTertiary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Material(
                color: p.card,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: p.hairline),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('home_scan_entry'),
                  onTap: _handleUniversalScan,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    child: Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Icon(
                          Icons.qr_code_scanner_rounded,
                          size: 21,
                          color: p.ink,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 1b. 独立天气卡（v1.9，默认 M）：大号温度 + 图标 + 中文描述 + 体感/高低温
  //     + 空气质量 / 降水概率；100% 中文，360dp 不折行。
  // ---------------------------------------------------------------------------

  Widget _buildWeatherCard(_HomePalette p, String size) {
    final w = _weather;
    final fallback = homeWeatherShort(state.briefing);
    final dense = size == HomeCardSizes.s;
    final tempFont = size == HomeCardSizes.s
        ? 26.0
        : (size == HomeCardSizes.l ? 38.0 : 34.0);
    final iconSize = size == HomeCardSizes.s
        ? 26.0
        : (size == HomeCardSizes.l ? 38.0 : 32.0);
    final radius = BorderRadius.circular(16);

    Widget? content;
    if (w != null) {
      final condition = zhWeatherLabel(w.condition);
      // rangeText 已是「高° / 低°」。
      final meta = <String>[
        if (w.feelsLikeC != null) '体感 ${w.feelsLikeC!.round()}°',
        if (w.rangeText.isNotEmpty) '今日 ${w.rangeText}',
      ].join(' · ');
      final extra = <String>[
        w.airQualityLabel,
        w.precipText,
      ].where((e) => e.trim().isNotEmpty).join(' · ');
      final detail = w.detailLine;
      content = Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Icon(
            _weatherIcon(w.category, isDay: w.isDay),
            size: iconSize,
            color: p.terracotta,
          ),
          const SizedBox(width: 10),
          Text(
            w.tempText,
            maxLines: 1,
            softWrap: false,
            style: _tabular(
              TextStyle(
                fontSize: tempFont,
                fontWeight: FontWeight.w700,
                height: 1.05,
                letterSpacing: -0.5,
                color: p.ink,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  condition,
                  key: const ValueKey('home_weather_condition'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: size == HomeCardSizes.s ? 14 : 15.5,
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                    color: p.ink,
                  ),
                ),
                if (meta.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _tabular(
                      TextStyle(
                        fontSize: 12,
                        height: 1.3,
                        color: p.inkSecondary,
                      ),
                    ),
                  ),
                ],
                if (!dense) ...<Widget>[
                  if (extra.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 1),
                    Text(
                      extra,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.3,
                        color: p.inkTertiary,
                      ),
                    ),
                  ],
                  if (size == HomeCardSizes.l && detail.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 1),
                    Text(
                      detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.3,
                        color: p.inkTertiary,
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 18, color: p.inkTertiary),
        ],
      );
    } else if (_weatherLoading) {
      content = Row(
        children: <Widget>[
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: p.terracotta,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '正在获取天气…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, color: p.inkSecondary),
            ),
          ),
        ],
      );
    } else {
      content = Row(
        children: <Widget>[
          Icon(Icons.cloud_outlined, size: iconSize, color: p.inkTertiary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '天气暂未获取',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                    color: p.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  fallback.isNotEmpty ? fallback : '点按查看详情',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.3,
                    color: p.inkSecondary,
                  ),
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 18, color: p.inkTertiary),
        ],
      );
    }

    return DecoratedBox(
      key: const ValueKey('home_weather_chip'),
      decoration: p.cardDecoration(radius: 16),
      child: Material(
        color: Colors.transparent,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('home_weather_card'),
          borderRadius: radius,
          onTap: () => showHomeWeatherSheet(context, state, current: _weather),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 14,
              vertical: size == HomeCardSizes.s ? 6 : 8,
            ),
            child: Align(alignment: Alignment.centerLeft, child: content),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 1c. 独立油价卡（v1.9，默认 S）：92 / 95 / 98 / 0 号单行 + 涨跌箭头 + 下次调价；
  //     失败展示「油价暂未获取 · 点此重试」，静态兜底标注「非实时」。
  // ---------------------------------------------------------------------------

  Map<String, dynamic>? get _effectiveOil {
    final live = _oil;
    if (live != null) return live;
    // 旧版服务端没有独立油价接口时，回退每日简报里的 oil_price（兼容旧数据）。
    return _briefingOil;
  }

  Widget _buildOilCard(_HomePalette p, String size) {
    final oil = _effectiveOil;
    final hasPrices = oil != null && oilCompactPriceLine(oil).isNotEmpty;
    final radius = BorderRadius.circular(16);

    Widget body;
    if (hasPrices) {
      final staticFallback = isOilStaticFallback(oil);
      final rising = oilIsRising(oil);
      final falling = oilIsFalling(oil);
      final adjust = oilNextAdjustText(oil);
      final grades = oilCompactGrades(oil)
          .where((g) => g.price != null)
          .toList(growable: false);
      final style = _tabular(
        TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          height: 1.2,
          color: staticFallback ? p.inkSecondary : p.ink,
        ),
      );
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.local_gas_station_outlined,
                size: 18,
                color: p.terracotta,
              ),
              const SizedBox(width: 6),
              if (staticFallback) ...<Widget>[
                Container(
                  key: const ValueKey('home_oil_static_tag'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: p.track,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    '非实时',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: p.inkSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
              ],
              Expanded(
                child: KeyedSubtree(
                  key: const ValueKey('home_oil_prices'),
                  child: Row(
                    children: <Widget>[
                      for (var i = 0; i < grades.length; i++)
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(
                              right: i == grades.length - 1 ? 0 : 4,
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                '${grades[i].label} '
                                '${formatOilPrice(grades[i].price)}',
                                maxLines: 1,
                                softWrap: false,
                                style: style,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (rising)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(
                    Icons.arrow_upward_rounded,
                    key: const ValueKey('home_oil_rise'),
                    size: 16,
                    color: p.coral,
                  ),
                ),
              if (falling)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(
                    Icons.arrow_downward_rounded,
                    key: const ValueKey('home_oil_fall'),
                    size: 16,
                    color: p.sage,
                  ),
                ),
              const SizedBox(width: 2),
              Icon(Icons.chevron_right_rounded, size: 18, color: p.inkTertiary),
            ],
          ),
          if (adjust.isNotEmpty) ...<Widget>[
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(left: 24),
              child: Text(
                adjust,
                key: const ValueKey('home_oil_adjust'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _tabular(
                  TextStyle(fontSize: 10.5, height: 1.2, color: p.inkSecondary),
                ),
              ),
            ),
          ],
        ],
      );
    } else if (_oilLoading) {
      body = Row(
        children: <Widget>[
          Icon(
            Icons.local_gas_station_outlined,
            size: 18,
            color: p.inkTertiary,
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 13,
            height: 13,
            child: CircularProgressIndicator(
              strokeWidth: 1.8,
              color: p.terracotta,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在获取油价…',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: p.inkSecondary),
            ),
          ),
        ],
      );
    } else {
      body = Row(
        children: <Widget>[
          Icon(
            Icons.local_gas_station_outlined,
            size: 18,
            color: p.inkTertiary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '油价暂未获取 · 点此重试',
              key: const ValueKey('home_oil_retry_text'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.2,
                color: p.inkSecondary,
              ),
            ),
          ),
        ],
      );
    }

    final showRetry = !hasPrices && !_oilLoading;
    return DecoratedBox(
      key: const ValueKey('home_oil_card'),
      decoration: p.cardDecoration(radius: 16),
      child: Material(
        color: Colors.transparent,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey(showRetry ? 'home_oil_retry' : 'home_oil_open'),
          borderRadius: radius,
          onTap: hasPrices
              ? () => showOilPriceDetailSheet(context, state)
              : (showRetry ? () => _loadOil(force: true) : null),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 14,
              vertical: size == HomeCardSizes.s ? 4 : 8,
            ),
            child: Align(alignment: Alignment.centerLeft, child: body),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 1d. 独立「问 AI」卡（v1.9，默认 M）：≥56dp 输入条 + 3 个建议 chip。
  //     快捷区不再放 AI（避免双入口）。
  // ---------------------------------------------------------------------------

  static const List<String> _aiSuggestions = <String>[
    '记一笔',
    '本月花了多少',
    '排今天的待办',
  ];

  Widget _buildAiCard(_HomePalette p, String size, bool compact) {
    final showChips = size != HomeCardSizes.s;
    final pillRadius = BorderRadius.circular(14);
    final pill = KeyedSubtree(
      // 兼容旧测试/旧入口 key：home_quick_ai 指向独立 AI 卡输入条。
      key: const ValueKey('home_quick_ai'),
      child: Material(
        color: p.bg,
        borderRadius: pillRadius,
        child: InkWell(
          key: const ValueKey('home_ai_entry'),
          borderRadius: pillRadius,
          onTap: _openAskAi,
          child: Container(
            height: 56,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              borderRadius: pillRadius,
              border: Border.all(color: p.hairline),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.auto_awesome_rounded, size: 18, color: p.gold),
                const SizedBox(width: 7),
                Text(
                  '问 AI',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                    color: p.ink,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '记一笔、查花销、排待办…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.2,
                      color: p.inkTertiary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.north_east_rounded, size: 16, color: p.gold),
              ],
            ),
          ),
        ),
      ),
    );

    Widget chip(int index, String text) {
      return Material(
        color: p.track,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('home_ai_chip_$index'),
          borderRadius: BorderRadius.circular(999),
          onTap: () => _openAiWithQuery(text),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            child: Text(
              text,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                height: 1.2,
                color: p.inkSecondary,
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      key: const ValueKey('home_ai_card'),
      decoration: p.cardDecoration(radius: 16),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 8,
          vertical: size == HomeCardSizes.s ? 4 : 5,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            pill,
            if (showChips) ...<Widget>[
              const SizedBox(height: 2),
              SizedBox(
                height: 18,
                child: Row(
                  children: <Widget>[
                    for (var i = 0; i < _aiSuggestions.length; i++) ...<Widget>[
                      if (i > 0) const SizedBox(width: 5),
                      Expanded(child: chip(i, _aiSuggestions[i])),
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 2. 预算卡（v1.9 三档尺寸，默认 S）：
  //    S = 一行「本月预算 ¥x / 剩 ¥y」+ 进度条；
  //    M = S + 今日支出 + 日均；
  //    L = 旧版完整 Hero 主卡；
  //    未设预算时 S/M 只渲染一行轻量「设置本月预算 ›」，不占整卡。
  // ---------------------------------------------------------------------------

  Widget _buildMetrics(
    HomeDashboardData data,
    _HomePalette p,
    String size,
    DateTime now,
  ) {
    final hasBudget =
        data.hasBudget && data.monthBudget.isFinite && data.monthBudget > 0;
    if (size == HomeCardSizes.l) return _buildHero(data, p);
    if (!hasBudget) return _buildBudgetEmptyRow(data, p);
    if (size == HomeCardSizes.s) return _buildMetricsS(data, p);
    return _buildMetricsM(data, p, now);
  }

  Widget _buildBudgetEmptyRow(HomeDashboardData data, _HomePalette p) {
    return DecoratedBox(
      key: const ValueKey('home_hero_card'),
      decoration: p.cardDecoration(radius: 16),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('home_budget_empty_row'),
          borderRadius: BorderRadius.circular(16),
          onTap: () => _handleTap(HomeTap.budgetSheet),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.account_balance_wallet_outlined,
                  size: 16,
                  color: p.terracotta,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '设置本月预算 ›',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                      color: p.terracotta,
                    ),
                  ),
                ),
                if (data.pendingCount > 0)
                  _pendingBadge(data.pendingCount, p, dense: true),
                const SizedBox(width: 2),
                SizedBox(
                  width: 28,
                  height: 28,
                  child: IconButton(
                    key: const ValueKey('home_budget_empty_close'),
                    tooltip: '隐藏预算提示',
                    padding: EdgeInsets.zero,
                    iconSize: 16,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(28, 28),
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: () =>
                        setState(() => _budgetEmptyDismissed = true),
                    icon: Icon(Icons.close_rounded, color: p.inkTertiary),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMetricsS(HomeDashboardData data, _HomePalette p) {
    final spent = data.monthSpent.isFinite ? data.monthSpent : 0.0;
    final over = spent > data.monthBudget;
    final remaining = data.monthBudget - spent;
    final amount = over ? -remaining : remaining;
    final pct = data.budgetUsedPercent;
    final pending = data.pendingCount;
    return DecoratedBox(
      key: const ValueKey('home_hero_card'),
      decoration: p.cardDecoration(radius: 16),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => _handleTap(HomeTap.budgetSheet),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                SizedBox(
                  height: 18,
                  child: Row(
                    children: <Widget>[
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: p.terracotta,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '本月预算 ${formatHomeYuan(data.monthBudget)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _tabular(
                            TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              height: 1.2,
                              color: p.inkSecondary,
                            ),
                          ),
                        ),
                      ),
                      if (pending > 0) _pendingBadge(pending, p, dense: true),
                    ],
                  ),
                ),
                const SizedBox(height: 3),
                SizedBox(
                  height: 18,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Text(
                        over ? '超支 ' : '剩 ',
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.2,
                          color: over ? p.coral : p.inkSecondary,
                        ),
                      ),
                      Expanded(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            formatHomeYuan(amount),
                            key: const ValueKey('home_hero_amount'),
                            style: _tabular(
                              TextStyle(
                                fontSize: 16.5,
                                fontWeight: FontWeight.w700,
                                height: 1.05,
                                letterSpacing: -0.2,
                                color: over ? p.coral : p.ink,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$pct%',
                        key: const ValueKey('home_hero_percent'),
                        style: _tabular(
                          TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            height: 1.2,
                            color: over ? p.coral : p.terracotta,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                _budgetProgress(
                  ratio: data.budgetUsedRatio,
                  over: over,
                  p: p,
                  height: 6,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMetricsM(HomeDashboardData data, _HomePalette p, DateTime now) {
    final spent = data.monthSpent.isFinite ? data.monthSpent : 0.0;
    final over = spent > data.monthBudget;
    final remaining = data.monthBudget - spent;
    final amount = over ? -remaining : remaining;
    final pct = data.budgetUsedPercent;
    final pending = data.pendingCount;
    final day = now.day < 1 ? 1 : now.day;
    final dailyAvg = spent / day;
    return DecoratedBox(
      key: const ValueKey('home_hero_card'),
      decoration: p.cardDecoration(radius: 16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: 20,
              child: Row(
                children: <Widget>[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: p.terracotta,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '本月预算 ${formatHomeYuan(data.monthBudget)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _tabular(
                        TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          height: 1.2,
                          color: p.inkSecondary,
                        ),
                      ),
                    ),
                  ),
                  if (pending > 0)
                    _pendingBadge(pending, p, dense: true)
                  else
                    Text(
                      '账目已清',
                      key: const ValueKey('home_pending_clear'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                        color: p.sage,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 3),
            SizedBox(
              height: 27,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    over ? '超支 ' : '剩 ',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.2,
                      color: over ? p.coral : p.inkSecondary,
                    ),
                  ),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: <Widget>[
                          Text(
                            formatHomeYuan(amount),
                            key: const ValueKey('home_hero_amount'),
                            style: _tabular(
                              TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w700,
                                height: 1.05,
                                letterSpacing: -0.3,
                                color: over ? p.coral : p.ink,
                              ),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              over ? '本月已超支' : '本月预算余额',
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.2,
                                color: over ? p.coral : p.inkSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text(
                      '$pct%',
                      key: const ValueKey('home_hero_percent'),
                      style: _tabular(
                        TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                          color: over ? p.coral : p.terracotta,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            _budgetProgress(
              ratio: data.budgetUsedRatio,
              over: over,
              p: p,
              height: 7,
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 17,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: InkWell(
                      key: const ValueKey('home_hero_today'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => _handleTap(HomeTap.quickExpense),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              '今日支出 ',
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.2,
                                color: p.inkSecondary,
                              ),
                            ),
                            Text(
                              formatHomeYuan(data.todaySpend),
                              key: const ValueKey('home_hero_today_amount'),
                              style: _tabular(
                                TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  height: 1.2,
                                  color: p.ink,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        '日均 ${formatHomeYuan(dailyAvg)}',
                        maxLines: 1,
                        style: _tabular(
                          TextStyle(
                            fontSize: 12,
                            height: 1.2,
                            color: p.inkSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (data.pendingAmount > 0) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                '另有 ${formatHomeYuan(data.pendingAmount)} 待核对',
                key: const ValueKey('home_pending_amount'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _tabular(
                  TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    height: 1.25,
                    color: p.inkSecondary,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildHero(HomeDashboardData data, _HomePalette p) {
    final todayMetric = data.metrics.firstWhere(
      (m) => m.id == 'today_spend',
      orElse: () => HomeMetric(
        id: 'today_spend',
        label: '今日支出',
        value: formatHomeYuan(data.todaySpend),
        hint: '去记一笔',
        validZero: true,
        tap: HomeTap.quickExpense,
      ),
    );
    final hasBudget =
        data.hasBudget && data.monthBudget.isFinite && data.monthBudget > 0;
    final spent = data.monthSpent.isFinite ? data.monthSpent : 0.0;
    final over = hasBudget && spent > data.monthBudget;
    final remaining = data.monthBudget - spent;
    final bigText = hasBudget
        ? formatHomeYuan(over ? -remaining : remaining)
        : formatHomeYuan(spent);
    final bigCaption = hasBudget ? (over ? '本月已超支' : '本月预算余额') : '本月已支出';
    final ratio = data.budgetUsedRatio;
    final pct = data.budgetUsedPercent;
    final pending = data.pendingCount;
    final todayHint = todayMetric.hint.trim();

    return DecoratedBox(
      key: const ValueKey('home_hero_card'),
      decoration: p.cardDecoration(),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: p.terracotta,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          '本月预算',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                            letterSpacing: 0.2,
                            color: p.inkSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: pending > 0
                        ? _pendingBadge(pending, p)
                        : _pendingClear(p),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    bigText,
                    key: const ValueKey('home_hero_amount'),
                    style: _tabular(
                      TextStyle(
                        fontSize: 36,
                        fontWeight: FontWeight.w700,
                        height: 1.08,
                        letterSpacing: -0.8,
                        color: over ? p.coral : p.ink,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 5),
                    child: Text(
                      bigCaption,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        height: 1.3,
                        color: over ? p.coral : p.inkSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            _budgetProgress(ratio: ratio, over: over, p: p),
            const SizedBox(height: 9),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    hasBudget ? '已用 ${formatHomeYuan(spent)}' : '还没有设置本月预算',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _tabular(
                      TextStyle(
                        fontSize: 12.5,
                        height: 1.3,
                        color: p.inkSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (hasBudget)
                  Text(
                    '$pct%',
                    key: const ValueKey('home_hero_percent'),
                    style: _tabular(
                      TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                        color: over ? p.coral : p.terracotta,
                      ),
                    ),
                  )
                else
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: const ValueKey('home_hero_budget_hint'),
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => _handleTap(HomeTap.budgetSheet),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 2,
                          vertical: 1,
                        ),
                        child: Text(
                          '去设置 ›',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                            color: p.terracotta,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            if (pending > 0 && data.pendingAmount > 0) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                '另有 ${formatHomeYuan(data.pendingAmount)} 待核对',
                key: const ValueKey('home_pending_amount'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _tabular(
                  TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    height: 1.25,
                    color: p.inkSecondary,
                  ),
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Container(height: 1, color: p.hairline),
            ),
            InkWell(
              key: const ValueKey('home_hero_today'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => _handleTap(todayMetric.tap),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '今日支出',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        height: 1.3,
                        color: p.inkSecondary,
                      ),
                    ),
                    const SizedBox(height: 5),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: <Widget>[
                          Text(
                            todayMetric.value,
                            key: const ValueKey('home_hero_today_amount'),
                            style: _tabular(
                              TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w700,
                                height: 1.15,
                                letterSpacing: -0.3,
                                color: p.ink,
                              ),
                            ),
                          ),
                          if (todayHint.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 7),
                            Padding(
                              padding: const EdgeInsets.only(bottom: 3),
                              child: Text(
                                todayHint,
                                maxLines: 1,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.3,
                                  color: p.inkTertiary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pendingBadge(int count, _HomePalette p, {bool dense = false}) {
    return Material(
      color: p.coralSoft,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('home_pending_badge'),
        onTap: () => _handleTap(HomeTap.verifySheet),
        child: Padding(
          padding: dense
              ? const EdgeInsets.symmetric(horizontal: 7, vertical: 2)
              : const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: dense ? 5 : 6,
                height: dense ? 5 : 6,
                decoration: BoxDecoration(
                  color: p.coral,
                  shape: BoxShape.circle,
                ),
              ),
              SizedBox(width: dense ? 4 : 6),
              Text(
                '待核对 $count 笔',
                style: _tabular(
                  TextStyle(
                    fontSize: dense ? 10.5 : 12.5,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                    color: p.coral,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pendingClear(_HomePalette p) {
    return Padding(
      key: const ValueKey('home_pending_clear'),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.check_circle_rounded, size: 15, color: p.sage),
          const SizedBox(width: 5),
          Text(
            '账目已清',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              height: 1.2,
              color: p.sage,
            ),
          ),
        ],
      ),
    );
  }

  Widget _budgetProgress({
    required double ratio,
    required bool over,
    required _HomePalette p,
    double height = 8,
  }) {
    return SizedBox(
      key: const ValueKey('home_hero_progress'),
      height: height,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            ColoredBox(color: p.track),
            FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: ratio,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  gradient: LinearGradient(
                    colors: over
                        ? <Color>[p.coral, p.coral]
                        : <Color>[p.terracotta, const Color(0xFFE0A458)],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 3. 轻盈时间轴「接下来」：今日最近 3 条，空态一行
  // ---------------------------------------------------------------------------

  Widget _buildToday(
    HomeDashboardData data,
    _HomePalette p,
    String size, {
    bool dense = false,
  }) {
    final maxItems = size == HomeCardSizes.s
        ? 1
        : (size == HomeCardSizes.l ? 4 : 3);
    final items = data.schedule.take(maxItems).toList(growable: false);
    return DecoratedBox(
      key: const ValueKey('home_timeline_card'),
      decoration: p.cardDecoration(),
      child: Padding(
        padding: dense
            ? const EdgeInsets.fromLTRB(14, 8, 10, 8)
            : const EdgeInsets.fromLTRB(16, 13, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '接下来',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                      letterSpacing: 0.1,
                      color: p.ink,
                    ),
                  ),
                ),
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    key: const ValueKey('home_today_all'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _handleTap(HomeTap.weekViewPage),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: dense ? 2 : 5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            '全部日程',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              height: 1.2,
                              color: p.inkSecondary,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: p.inkTertiary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
            SizedBox(height: dense ? 4 : 8),
            if (items.isEmpty)
              _todayEmpty(data, p, dense: dense)
            else
              for (var i = 0; i < items.length; i++)
                _timelineRow(
                  item: items[i],
                  index: i,
                  last: i == items.length - 1,
                  p: p,
                  dense: dense,
                ),
          ],
        ),
      ),
    );
  }

  Widget _todayEmpty(
    HomeDashboardData data,
    _HomePalette p, {
    bool dense = false,
  }) {
    final next = data.nextUp;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const ValueKey('home_today_empty'),
        borderRadius: BorderRadius.circular(12),
        onTap: next == null ? widget.onQuickTodo : () => _handleTap(next.tap),
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: dense ? 4 : 10),
          child: Row(
            children: <Widget>[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: p.sage,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  next == null
                      ? '今天暂无安排 · 去安排 ›'
                      : '今天已安排妥当 · 接下来 ${next.timeLabel} ${next.title}',
                  maxLines: dense ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: p.inkSecondary,
                  ),
                ),
              ),
              if (next != null)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: p.inkTertiary,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Color _scheduleColor(HomeScheduleItem item, _HomePalette p) {
    if (item.urgent) return p.coral;
    switch (item.kind) {
      case HomeScheduleKind.course:
        return p.blue;
      case HomeScheduleKind.exam:
        return p.coral;
      case HomeScheduleKind.homework:
        return p.terracotta;
      case HomeScheduleKind.todo:
        return p.sage;
    }
  }

  Widget _timelineRow({
    required HomeScheduleItem item,
    required int index,
    required bool last,
    required _HomePalette p,
    bool dense = false,
  }) {
    final color = _scheduleColor(item, p);
    final meta = (item.meta ?? '').trim();
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            width: 62,
            child: Padding(
              padding: const EdgeInsets.only(top: 4, right: 8),
              child: Text(
                item.timeLabel,
                textAlign: TextAlign.right,
                style: _tabular(
                  TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                    color: item.urgent ? p.coral : p.inkSecondary,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(
            width: 16,
            child: Column(
              children: <Widget>[
                const SizedBox(height: 7),
                Container(
                  width: 12,
                  height: 12,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.18),
                    shape: BoxShape.circle,
                  ),
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                if (!last)
                  Expanded(
                    child: Container(
                      width: 1.5,
                      margin: const EdgeInsets.only(top: 3),
                      color: p.hairline,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: ValueKey<String>('home_schedule_item_$index'),
                borderRadius: BorderRadius.circular(10),
                onTap: () => _handleTap(item.tap),
                child: Padding(
                  padding: EdgeInsets.only(
                    bottom: last ? (dense ? 0 : 2) : (dense ? 4 : 16),
                    right: 2,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        item.title,
                        maxLines: dense ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: dense ? 14.5 : 15,
                          fontWeight: item.highlight
                              ? FontWeight.w700
                              : FontWeight.w600,
                          height: 1.35,
                          color: p.ink,
                        ),
                      ),
                      if (meta.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 2),
                        Text(
                          meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: dense ? 12 : 12.5,
                            height: 1.3,
                            color: p.inkSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 4. 快捷胶囊：记一笔 / 万能拍一拍 / 添待办（v1.9 移除 AI，改由独立 AI 卡承载）
  // ---------------------------------------------------------------------------

  /// 我的常用（H2）：默认八项、可替换，已有自定义优先（按 服务器·家庭·成员 隔离）。
  /// 卡片头部「编辑」是首页排序 / 隐藏的入口（右上只剩「全部功能 ›」一个入口）。
  /// 全部配色取自当前 [_HomePalette]（由 ColorScheme 派生），不写死旧色板。
  ///
  /// 窄屏（内容宽 < 290，如 320dp）或大字（字号 > 1.3x）时常用格自动降为 2 列，
  /// 避免四格一行把文字压成省略号或溢出。
  bool _quickShouldWrap(BuildContext context, {required bool compact}) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    if (textScale > 1.3) return true;
    final screenW = MediaQuery.sizeOf(context).width;
    final contentW =
        screenW - (compact ? 28.0 : 36.0) - (compact ? 20.0 : 24.0);
    return contentW < 290;
  }

  Widget _buildQuick(
    _HomePalette p,
    bool compact,
    String size, {
    int columns = 3,
    HomeDashboardData? data,
  }) {
    final keys = _oneRow ? _favKeys.take(4).toList() : _favKeys;
    final voiceFirst = HomeA11yPrefs.instance.voiceFirst;

    ({IconData icon, Color color}) styleFor(String key) {
      switch (key) {
        case 'quick_expense':
          return (icon: Icons.edit_note_rounded, color: p.terracotta);
        case 'quick_todo':
          return (icon: Icons.add_task_rounded, color: p.sage);
        case 'ask_ai':
          return (
            icon: voiceFirst
                ? Icons.mic_none_rounded
                : Icons.auto_awesome_rounded,
            color: p.blue,
          );
        case 'family_chat':
          return (icon: Icons.chat_bubble_outline_rounded, color: p.coral);
        case 'reconcile':
          return (icon: Icons.fact_check_outlined, color: p.gold);
        case 'work_reminders':
          return (icon: Icons.event_note_rounded, color: p.terracotta);
        case 'mistake_book':
          return (icon: Icons.menu_book_outlined, color: p.coral);
        case 'course_materials':
          return (icon: Icons.folder_copy_outlined, color: p.blue);
        case 'homework_helper':
          return (icon: Icons.assignment_outlined, color: p.sage);
        case 'work_shift':
          return (icon: Icons.calendar_month_outlined, color: p.blue);
        case 'family_medication':
          return (icon: Icons.medication_outlined, color: p.coral);
        case 'todo_goals':
          return (icon: Icons.checklist_rounded, color: p.sage);
        case 'trends_budget':
          return (icon: Icons.insights_rounded, color: p.terracotta);
        case 'anniversary':
          return (icon: Icons.favorite_border_rounded, color: p.coral);
        case 'travel_map':
          return (icon: Icons.map_outlined, color: p.blue);
        case 'price_tracker':
          return (icon: Icons.local_offer_outlined, color: p.gold);
      }
      return (
        icon: FeatureCatalog.byKey(key)?.icon ?? Icons.apps_rounded,
        color: Theme.of(context).colorScheme.primary,
      );
    }

    Key keyFor(String key) {
      switch (key) {
        case 'quick_expense':
          return const ValueKey('home_quick_expense');
        case 'quick_todo':
          return const ValueKey('home_quick_todo');
        case 'ask_ai':
          // v2.3：常用区与 AI 卡输入条不能共用 home_quick_ai（同 key 会撞 Widget key）。
          return ValueKey(voiceFirst ? 'home_quick_voice' : 'home_fav_ai');
        case 'family_chat':
          return const ValueKey('home_quick_family_chat');
      }
      return ValueKey('home_quick_$key');
    }

    Widget tile(String key) {
      final style = styleFor(key);
      final label = homeFavoriteLabel(key, voiceFirst: voiceFirst);
      return Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: keyFor(key),
          onTap: () => _openFavoriteKey(key),
          onLongPress: _favScope == null ? null : () => _arrange(key),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 60),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: style.color.withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: Icon(style.icon, size: 20, color: style.color),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: p.ink,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    const gap = 8.0;

    Widget grid(List<String> list) {
      return LayoutBuilder(
        builder: (ctx, c) {
          final count =
              size == HomeCardSizes.l ||
                  c.maxWidth < 296 ||
                  MediaQuery.textScalerOf(ctx).scale(12) > 15
              ? 2
              : 4;
          final half = ((c.maxWidth - gap * (count - 1)) / count)
              .floorToDouble();
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: <Widget>[
              for (final k in list) SizedBox(width: half, child: tile(k)),
            ],
          );
        },
      );
    }

    final Widget body;
    if (keys.isEmpty) {
      // 理论上不会出现（空保存回退默认四项）；保底不空白。
      body = Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: _openFeatureSearch,
          child: const Text('挑一个常用功能'),
        ),
      );
    } else if (size == HomeCardSizes.l ||
        columns <= 2 ||
        keys.length > 4 ||
        _quickShouldWrap(context, compact: compact)) {
      // 大字 / 窄屏 / L 档：2 列，允许文字换行，不做整体缩放。
      body = grid(keys);
    } else {
      body = IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            for (var i = 0; i < keys.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(width: gap),
              Expanded(child: tile(keys[i])),
            ],
          ],
        ),
      );
    }

    return Container(
      key: const ValueKey('home_favorites_card'),
      padding: EdgeInsets.fromLTRB(0, 0, 0, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    '我的常用',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      height: 1.25,
                      color: p.ink,
                    ),
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('home_fav_edit'),
                onPressed: _editFavorites,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 44),
                  padding: EdgeInsets.zero,
                ),
                child: const Text('编辑'),
              ),
              if (MediaQuery.textScalerOf(context).scale(12) < 17)
                _buildFooter(p, dense: true),
              if (!widget.startCompact)
                TextButton.icon(
                  key: const ValueKey('home_edit_entry'),
                  style: TextButton.styleFrom(
                    foregroundColor: p.inkSecondary,
                    minimumSize: const Size(48, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    textStyle: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: data == null
                      ? null
                      : () => _enterEditMode(data.prefs),
                  icon: const Icon(Icons.tune_rounded, size: 16),
                  label: const Text('首页'),
                ),
            ],
          ),
          body,
        ],
      ),
    );
  }

  /// H4：本次可推荐的个人工具（已关闭 / 已点开过 / 身份未确认时不展示；厨房等隐藏功能不推荐）。
  PersonalToolSuggestion? _currentPersonalTip() {
    if (!_favLoaded) return null;
    if (featureScopeIdOf(state) == null) return null;
    if (_tipRecord.dismissed || _tipRecord.shownKeys.isNotEmpty) return null;
    return pickPersonalToolSuggestion(
      role: featureRoleOfScene(state.sceneMode),
      kitchenEnabled: KitchenFeatureFlag.instance.enabled,
      favoriteKeys: _favKeys,
      pinnedKeys: _tipRecord.pinnedKeys,
    );
  }

  /// H4：首次个人工具提示卡——一次只推荐一项，写清用途，可直达 / 固定到常用 / 关闭。
  Widget _buildPersonalToolTip(_HomePalette p, PersonalToolSuggestion s) {
    final dark = p.dark;
    return Container(
      key: const ValueKey('home_personal_tip'),
      decoration: BoxDecoration(
        color: Color.lerp(p.terracottaSoft, p.card, dark ? 0.55 : 0.35),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: p.terracotta.withValues(alpha: dark ? 0.45 : 0.22),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Icon(
                Icons.lightbulb_outline_rounded,
                size: 18,
                color: p.terracotta,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '看看个人工具',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: p.terracotta,
                    height: 1.3,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('home_personal_tip_close'),
                tooltip: '关闭提示（可在「我的」重新查看）',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                padding: EdgeInsets.zero,
                onPressed: () => unawaited(_dismissPersonalTip()),
                icon: Icon(
                  Icons.close_rounded,
                  size: 20,
                  color: p.inkSecondary,
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  s.title,
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                    color: p.ink,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  s.purpose,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: p.inkSecondary,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    FilledButton(
                      key: const ValueKey('home_personal_tip_open'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        textStyle: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      onPressed: () => unawaited(_onPersonalTipOpen(s)),
                      child: Text(s.actionLabel),
                    ),
                    TextButton(
                      key: const ValueKey('home_personal_tip_pin'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        textStyle: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      onPressed: () => unawaited(_onPersonalTipPin(s)),
                      child: const Text('固定到常用'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// v2.0：场景自动切换轻提示（≤44dp 一行；不弹窗、不打断）。
  String _sceneLabelForBanner(String sceneKey) {
    switch (normalizeLifeSceneKey(sceneKey)) {
      case 'student':
        return '学习视图';
      case 'work':
        return '工作视图';
      case 'shift':
        return '轮班视图';
      case 'family':
        return '家庭视图';
      default:
        return '个人视图';
    }
  }

  Widget _buildSceneSwitchBanner(SceneSwitchNotice notice, _HomePalette p) {
    final reason = notice.reason.trim();
    final text =
        '${notice.contextLabel} · 已切到${_sceneLabelForBanner(notice.toScene)}'
        '${reason.isEmpty ? '' : '（$reason）'}';
    return Container(
      key: const ValueKey('home_scene_switch_banner'),
      height: 40,
      padding: const EdgeInsets.only(left: 12, right: 4),
      decoration: BoxDecoration(
        color: p.terracottaSoft,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.terracotta.withValues(alpha: 0.18)),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.auto_awesome_rounded, size: 15, color: p.terracotta),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 1.2,
                fontWeight: FontWeight.w500,
                color: p.ink,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('home_scene_switch_undo'),
            style: TextButton.styleFrom(
              foregroundColor: p.terracotta,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              textStyle: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
            onPressed: () {
              state.undoSceneSwitch();
              if (mounted) setState(() {});
            },
            child: const Text('撤销'),
          ),
          IconButton(
            key: const ValueKey('home_scene_switch_ok'),
            tooltip: '知道了',
            icon: Icon(Icons.close_rounded, size: 16, color: p.inkSecondary),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            visualDensity: VisualDensity.compact,
            onPressed: () {
              unawaited(state.confirmSceneSwitch());
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 5. 按需浮现：需要留意（待核对 / 快递 / 临期 …）——有内容才显示
  // ---------------------------------------------------------------------------

  static const int _attentionMaxRows = 4;

  Widget _buildAttention(
    HomeDashboardData data,
    _HomePalette p,
    String size, {
    bool dense = false,
  }) {
    final reminders = data.reminders;
    final pending = data.pendingCount;
    final total = reminders.length + (pending > 0 ? 1 : 0);
    final maxRows = size == HomeCardSizes.s
        ? 1
        : (size == HomeCardSizes.l ? 4 : 2);
    final limit = dense
        ? (maxRows - (pending > 0 ? 1 : 0)).clamp(0, reminders.length)
        : (_attentionExpanded ? reminders.length : _attentionMaxRows);
    final shown = reminders.take(limit).toList(growable: false);
    final hiddenCount = reminders.length - shown.length;

    return DecoratedBox(
      key: const ValueKey('home_attention_card'),
      decoration: p.cardDecoration(),
      child: Padding(
        padding: dense
            ? const EdgeInsets.fromLTRB(14, 8, 10, 8)
            : const EdgeInsets.fromLTRB(14, 14, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(left: 2, right: 6),
              child: Row(
                children: <Widget>[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: p.terracotta,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '需要留意',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                        letterSpacing: 0.1,
                        color: p.ink,
                      ),
                    ),
                  ),
                  Text(
                    '$total 项',
                    style: _tabular(
                      TextStyle(
                        fontSize: 12,
                        height: 1.2,
                        color: p.inkTertiary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: dense ? 4 : 6),
            // v2.3 H8：用户把「需要留意」设为始终显示后，零数据也给一句可点空态。
            if (total == 0)
              _homeEmptyRow(
                key: const ValueKey('home_attention_empty'),
                text: HomeCardDisplay.emptyReminders,
                palette: p,
                dense: dense,
                onTap: () => _handleTap(HomeTap.actionPage),
              ),
            if (pending > 0)
              _attentionRow(
                key: const ValueKey('home_attention_pending'),
                icon: Icons.fact_check_outlined,
                color: p.coral,
                soft: p.coralSoft,
                tag: '待核对',
                title: '$pending 笔账目等待确认',
                subtitle: '花一分钟核对，让账本更可信',
                palette: p,
                onTap: () => _handleTap(HomeTap.verifySheet),
              ),
            for (var i = 0; i < shown.length; i++)
              _attentionRow(
                key: ValueKey<String>('home_reminder_$i'),
                icon: _reminderIcon(shown[i].kind),
                color: _reminderColor(shown[i], p),
                soft: _reminderSoft(shown[i], p),
                tag: shown[i].tag,
                title: shown[i].title,
                subtitle: shown[i].subtitle,
                palette: p,
                onTap: () => _handleTap(shown[i].tap),
              ),
            if (hiddenCount > 0 && !dense)
              Padding(
                padding: const EdgeInsets.only(top: 2, left: 2),
                child: TextButton(
                  key: const ValueKey('home_reminder_more'),
                  style: TextButton.styleFrom(
                    foregroundColor: p.terracotta,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: () => setState(() => _attentionExpanded = true),
                  child: Text('还有 $hiddenCount 项 ›'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  IconData _reminderIcon(HomeReminderKind kind) {
    switch (kind) {
      case HomeReminderKind.todo:
        return Icons.checklist_rounded;
      case HomeReminderKind.homework:
        return Icons.edit_note_rounded;
      case HomeReminderKind.handoff:
        return Icons.swap_horiz_rounded;
      case HomeReminderKind.package:
        return Icons.inventory_2_outlined;
      case HomeReminderKind.subscription:
        return Icons.autorenew_rounded;
    }
  }

  Color _reminderColor(HomeReminder r, _HomePalette p) {
    if (r.urgent) return p.coral;
    switch (r.kind) {
      case HomeReminderKind.todo:
        return p.sage;
      case HomeReminderKind.homework:
      case HomeReminderKind.package:
        return p.terracotta;
      case HomeReminderKind.handoff:
      case HomeReminderKind.subscription:
        return p.blue;
    }
  }

  Color _reminderSoft(HomeReminder r, _HomePalette p) {
    if (r.urgent) return p.coralSoft;
    switch (r.kind) {
      case HomeReminderKind.todo:
        return p.sageSoft;
      case HomeReminderKind.homework:
      case HomeReminderKind.package:
        return p.terracottaSoft;
      case HomeReminderKind.handoff:
      case HomeReminderKind.subscription:
        return p.blueSoft;
    }
  }

  /// v2.3 H8：始终显示的空数据卡占位行（一句可点的空态，不吃 _attentionRow 的标签布局）。
  Widget _homeEmptyRow({
    required Key key,
    required String text,
    required _HomePalette palette,
    required VoidCallback onTap,
    bool dense = false,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Padding(
            padding: EdgeInsets.symmetric(
              vertical: dense ? 4 : 8,
              horizontal: 2,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.35,
                      color: palette.inkSecondary,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: palette.inkTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _attentionRow({
    required Key key,
    required IconData icon,
    required Color color,
    required Color soft,
    required String tag,
    required String title,
    required String subtitle,
    required _HomePalette palette,
    required VoidCallback onTap,
  }) {
    final sub = subtitle.trim();
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: soft, shape: BoxShape.circle),
                child: Icon(icon, size: 18, color: color),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: soft,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            tag,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              height: 1.35,
                              color: color,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                              color: palette.ink,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (sub.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.3,
                          color: palette.inkSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: palette.inkTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 6. 按需浮现：家庭动态（最新聊天 + 家人动态）——有内容才显示
  // ---------------------------------------------------------------------------

  Widget _buildFamily(
    HomeDashboardData data,
    _HomePalette p,
    DateTime now,
    String size, {
    bool dense = false,
  }) {
    final maxItems = dense ? (size == HomeCardSizes.s ? 1 : 2) : 3;
    final items = data.family.take(maxItems).toList(growable: false);
    return DecoratedBox(
      key: const ValueKey('home_family_card'),
      decoration: p.cardDecoration(),
      child: Padding(
        padding: dense
            ? const EdgeInsets.fromLTRB(14, 8, 10, 8)
            : const EdgeInsets.fromLTRB(14, 14, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(left: 2, right: 4),
              child: Row(
                children: <Widget>[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: p.blue,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '家庭动态',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                        letterSpacing: 0.1,
                        color: p.ink,
                      ),
                    ),
                  ),
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: const ValueKey('home_family_more'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: widget.onOpenFamily,
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: dense ? 2 : 4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              '家庭',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w500,
                                height: 1.2,
                                color: p.inkSecondary,
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: p.inkTertiary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: dense ? 2 : 4),
            for (var i = 0; i < items.length; i++)
              _familyRow(items[i], i, now, p),
            // v2.3 H8：始终显示但暂无家庭动态时给一句可点空态（直达家庭）。
            if (items.isEmpty)
              _homeEmptyRow(
                key: const ValueKey('home_family_empty'),
                text: HomeCardDisplay.emptyFamily,
                palette: p,
                dense: dense,
                onTap: widget.onOpenFamily,
              ),
          ],
        ),
      ),
    );
  }

  Color _familyColor(HomeFamilyKind kind, _HomePalette p) {
    switch (kind) {
      case HomeFamilyKind.chat:
        return p.sage;
      case HomeFamilyKind.handoff:
      case HomeFamilyKind.photo:
        return p.blue;
      case HomeFamilyKind.shopping:
      case HomeFamilyKind.trip:
        return p.terracotta;
    }
  }

  Color _familySoft(HomeFamilyKind kind, _HomePalette p) {
    switch (kind) {
      case HomeFamilyKind.chat:
        return p.sageSoft;
      case HomeFamilyKind.handoff:
      case HomeFamilyKind.photo:
        return p.blueSoft;
      case HomeFamilyKind.shopping:
      case HomeFamilyKind.trip:
        return p.terracottaSoft;
    }
  }

  IconData _familyIcon(HomeFamilyKind kind) {
    switch (kind) {
      case HomeFamilyKind.chat:
        return Icons.chat_bubble_outline_rounded;
      case HomeFamilyKind.handoff:
        return Icons.swap_horiz_rounded;
      case HomeFamilyKind.shopping:
        return Icons.shopping_bag_outlined;
      case HomeFamilyKind.photo:
        return Icons.photo_outlined;
      case HomeFamilyKind.trip:
        return Icons.flight_takeoff_rounded;
    }
  }

  Widget _familyRow(
    HomeFamilyItem item,
    int index,
    DateTime now,
    _HomePalette p,
  ) {
    final color = _familyColor(item.kind, p);
    final soft = _familySoft(item.kind, p);
    final sub = item.subtitle.trim();
    final rel = homeRelativeTime(item.time, now);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('home_family_item_$index'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => _handleTap(item.tap),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: soft, shape: BoxShape.circle),
                child: Icon(_familyIcon(item.kind), size: 18, color: color),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                              color: p.ink,
                            ),
                          ),
                        ),
                        if (rel.isNotEmpty) ...<Widget>[
                          const SizedBox(width: 8),
                          Text(
                            rel,
                            style: _tabular(
                              TextStyle(
                                fontSize: 11.5,
                                height: 1.3,
                                color: p.inkTertiary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (sub.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.3,
                          color: p.inkSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, size: 18, color: p.inkTertiary),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 7. 简报卡（保留）：今日简报 + 未读徽标；问 AI 已移到快捷胶囊
  // ---------------------------------------------------------------------------

  Widget _buildBriefing(_HomePalette p, String size, {bool dense = false}) {
    final unread = briefingUnreadCount(state.briefing);
    final headline = briefingHeadline(
      state.briefing,
      customTopics: state.customBriefingTopics,
    );
    final radius = BorderRadius.circular(16);
    final iconBox = dense ? (size == HomeCardSizes.s ? 28.0 : 32.0) : 38.0;
    final showHeadline = !(dense && size == HomeCardSizes.s);
    final headlineLines = dense ? (size == HomeCardSizes.l ? 2 : 1) : 2;
    return DecoratedBox(
      key: const ValueKey('home_briefing_card_root'),
      decoration: p.cardDecoration(),
      child: Material(
        color: Colors.transparent,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('home_briefing_tile'),
          borderRadius: radius,
          onTap: () => _handleTap(HomeTap.briefingDetail),
          child: Padding(
            padding: dense
                ? const EdgeInsets.symmetric(horizontal: 12, vertical: 7)
                : const EdgeInsets.all(16),
            child: Row(
              children: <Widget>[
                Container(
                  width: iconBox,
                  height: iconBox,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: p.terracottaSoft,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.auto_stories_outlined,
                    size: dense ? 17 : 19,
                    color: p.terracotta,
                  ),
                ),
                SizedBox(width: dense ? 9 : 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              '今日简报',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                                height: 1.3,
                                color: p.ink,
                              ),
                            ),
                          ),
                          if (unread > 0) ...<Widget>[
                            const SizedBox(width: 6),
                            Container(
                              key: const ValueKey('home_briefing_badge'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: p.terracotta,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                unread > 99 ? '99+' : '$unread',
                                style: _tabular(
                                  TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    height: 1.2,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (showHeadline) ...<Widget>[
                        SizedBox(height: dense ? 1 : 3),
                        Text(
                          headline,
                          maxLines: headlineLines,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: dense ? 12 : 12.5,
                            height: 1.35,
                            color: p.inkSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: p.inkTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 8. 按需模块卡片（v1.9）：足迹缩略 / 快递 / 健康与用药（S/M/L，默认 S）
  // ---------------------------------------------------------------------------

  Widget _miniCard({
    required Key key,
    required _HomePalette p,
    required IconData icon,
    required Color color,
    required Color soft,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    String size = HomeCardSizes.m,
    double progress = -1,
    String? progressLabel,
    Widget? leading,
  }) {
    final showBar = progress >= 0 && size != HomeCardSizes.s;
    return DecoratedBox(
      key: key,
      decoration: p.cardDecoration(radius: 16),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: <Widget>[
                leading ??
                    Container(
                      width: 30,
                      height: 30,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: soft,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(icon, size: 16, color: color),
                    ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                height: 1.25,
                                color: p.ink,
                              ),
                            ),
                          ),
                          if (progressLabel != null &&
                              progressLabel.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 6),
                            Text(
                              progressLabel,
                              style: _tabular(
                                TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  height: 1.2,
                                  color: p.inkSecondary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.25,
                          color: p.inkSecondary,
                        ),
                      ),
                      if (showBar) ...<Widget>[
                        const SizedBox(height: 5),
                        SizedBox(
                          height: 5,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                ColoredBox(color: p.track),
                                FractionallySizedBox(
                                  alignment: Alignment.centerLeft,
                                  widthFactor: progress
                                      .clamp(0.0, 1.0)
                                      .toDouble(),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: color,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: p.inkTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFootprintCard(
    HomeDashboardData data,
    _HomePalette p,
    String size,
  ) {
    final empty =
        data.footprintProvinces <= 0 &&
        data.footprintCities <= 0 &&
        data.tripCount <= 0;
    // 首页足迹卡嵌伪 3D 小球（静态绘制、无地图引擎），与足迹页入口球面一致。
    if (!identical(_sphereTripsRef, state.trips)) {
      _sphereTripsRef = state.trips;
      final known = ChinaRegionTree.instance.provinces
          .map((e) => regionShortName(e.name))
          .toList(growable: false);
      _sphereMarks = buildTravelCityMarks(
        trips: state.trips,
        knownProvinceShortNames: known,
      );
      _sphereLitProvinces = summarizeTrips(state.trips, known).litProvinces;
    }
    return _miniCard(
      key: const ValueKey('home_footprint_card'),
      p: p,
      size: size,
      leading: TravelSphereMini(
        marks:
            _sphereMarks ??
            const TravelCityMarks(pins: [], unlocated: [], routes: []),
        litProvinces: _sphereLitProvinces,
        size: 42,
        memberId: state.currentMember?['id']?.toString(),
      ),
      icon: Icons.map_outlined,
      color: p.blue,
      soft: p.blueSoft,
      title: '足迹',
      subtitle: empty
          ? HomeCardDisplay.emptyFootprint
          : '点亮 ${data.footprintProvinces} 省 · ${data.footprintCities} 城'
                '${data.tripCount > 0 ? ' · ${data.tripCount} 段旅程' : ''}',
      progressLabel: empty ? null : '${(data.footprintRatio * 100).round()}%',
      progress: empty ? -1 : data.footprintRatio,
      onTap: () => _handleTap(HomeTap.travelPage),
    );
  }

  Widget _buildPackageCard(
    HomeDashboardData data,
    _HomePalette p,
    String size,
  ) {
    final carrier = data.packageLatestCarrier;
    final empty = data.packageCount <= 0;
    return _miniCard(
      key: const ValueKey('home_package_card'),
      p: p,
      size: size,
      icon: Icons.inventory_2_outlined,
      color: p.terracotta,
      soft: p.terracottaSoft,
      title: empty ? '快递' : '快递在途 ${data.packageCount} 个',
      subtitle: empty
          ? HomeCardDisplay.emptyPackage
          : (carrier.isNotEmpty ? '最新：$carrier · 点开看取件码' : '点开查看取件码与物流'),
      onTap: () => _openPage(PersonalExtrasPage(state: state, initialTab: 2)),
    );
  }

  Widget _buildHealthCard(HomeDashboardData data, _HomePalette p, String size) {
    final parts = <String>[
      if (data.medicationCount > 0) '用药 ${data.medicationCount} 种',
      if (data.healthSleepText.isNotEmpty) data.healthSleepText,
      if (data.healthMetricCount > 0 && data.healthSleepText.isEmpty)
        '健康记录 ${data.healthMetricCount} 条',
    ];
    return _miniCard(
      key: const ValueKey('home_health_card'),
      p: p,
      size: size,
      icon: Icons.medication_outlined,
      color: p.sage,
      soft: p.sageSoft,
      title: '健康与用药',
      subtitle: parts.isEmpty ? HomeCardDisplay.emptyHealth : parts.join(' · '),
      onTap: () => _openPage(
        data.medicationCount > 0
            ? MedicationPage(state: state)
            : HealthPage(state: state),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 图标映射（天气）
// ---------------------------------------------------------------------------

IconData _weatherIcon(WeatherCategory c, {required bool isDay}) {
  switch (c) {
    case WeatherCategory.sun:
      return isDay ? Icons.wb_sunny_rounded : Icons.nightlight_round;
    case WeatherCategory.partlyCloudy:
      return isDay ? Icons.wb_cloudy_outlined : Icons.nights_stay_outlined;
    case WeatherCategory.cloudy:
      return Icons.cloud_outlined;
    case WeatherCategory.fog:
      return Icons.foggy;
    case WeatherCategory.rain:
      return Icons.water_drop_outlined;
    case WeatherCategory.snow:
      return Icons.ac_unit_rounded;
    case WeatherCategory.thunder:
      return Icons.thunderstorm_outlined;
  }
}
