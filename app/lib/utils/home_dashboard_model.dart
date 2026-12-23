// 首页 v1.7 高密度仪表盘模型（纯逻辑，可单测）。
//
// 负责：
//  - 360×800 首屏预算与紧凑 / 舒适 / 大字 / 小屏的布局计算；
//  - home_json 偏好的容错解析（卡片顺序 / 隐藏 / 固定 / 密度 / 家庭动态开关）；
//  - 三指标、今日安排、生活提醒、家庭动态、场景快捷动作的纯函数派生；
//  - 数据不足 / 零值 / 数据过多的取舍与去重（同一事实只出现一次）。
//
// 本文件不依赖 Flutter 的 Widget，只用到 course_time.dart 的纯函数。

import 'dart:convert';

import '../data/china_region_tree.dart';
import 'course_time.dart' as ct;
import 'footprint.dart';
import 'home_card_display.dart';
import 'lunar_calendar.dart';
import 'solar_terms.dart';

// ---------------------------------------------------------------------------
// 卡片 id 与首屏预算
// ---------------------------------------------------------------------------

/// 首页卡片 id（与 HomePreferencesPage 的 home_json 中 order/hidden/pinned/sizes 对应）。
///
/// v1.9 模块化注册表：在旧 7 张卡之上新增 weather（独立天气卡）、oil（油价）、
/// ai（问 AI）、footprint（足迹缩略）、package（快递）、health（健康/用药）。
/// 旧 id 全部保留；`weather` 现在指独立天气卡（旧配置从未持久化过 weather 别名）。
abstract final class HomeCardIds {
  static const String date = 'date';
  static const String weather = 'weather';
  static const String metrics = 'metrics';
  static const String oil = 'oil';
  static const String ai = 'ai';
  static const String today = 'today';
  static const String quick = 'quick';
  static const String reminders = 'reminders';
  static const String family = 'family';
  static const String briefing = 'briefing';
  static const String footprint = 'footprint';
  static const String package = 'package';
  static const String health = 'health';

  /// 注册表全量顺序（编辑器「可添加模块」也按此顺序展示）。
  static const List<String> all = <String>[
    date,
    weather,
    metrics,
    oil,
    ai,
    today,
    quick,
    briefing,
    reminders,
    family,
    footprint,
    package,
    health,
  ];

  /// 默认预设的一屏组合（8 张核心卡，360dp 紧凑态 fitsBudget == true，无需滚动）。
  static const List<String> defaultOrder = <String>[
    date,
    weather,
    metrics,
    oil,
    ai,
    today,
    quick,
    briefing,
  ];

  /// 需要数据才显示的按需模块（不进入默认预设，可在模块管理里添加）。
  static const List<String> optional = <String>[
    reminders,
    family,
    footprint,
    package,
    health,
  ];
}

enum HomeCard {
  date,
  weather,
  metrics,
  oil,
  ai,
  today,
  quick,
  reminders,
  family,
  briefing,
  footprint,
  package,
  health,
}

/// 每卡尺寸：S / M / L（home_json 里 `sizes: {cardId: 'S'|'M'|'L'}`）。
abstract final class HomeCardSizes {
  static const String s = 'S';
  static const String m = 'M';
  static const String l = 'L';
  static const List<String> all = <String>[s, m, l];
}

/// 容错归一尺寸值：大小写 / 中文 / 简写都可识别；无法识别回退 [fallback]。
String normalizeHomeCardSize(dynamic raw, {String fallback = HomeCardSizes.m}) {
  final v = (raw ?? '').toString().trim().toUpperCase();
  switch (v) {
    case 'S':
    case 'SMALL':
    case '小':
    case '小号':
      return HomeCardSizes.s;
    case 'M':
    case 'MEDIUM':
    case '中':
    case '中号':
      return HomeCardSizes.m;
    case 'L':
    case 'LARGE':
    case '大':
    case '大号':
      return HomeCardSizes.l;
  }
  final lower = (raw ?? '').toString().trim().toLowerCase();
  if (lower == 's') return HomeCardSizes.s;
  if (lower == 'm') return HomeCardSizes.m;
  if (lower == 'l') return HomeCardSizes.l;
  return fallback;
}

/// 注册表元数据：id / 中文名 / 支持尺寸 / 默认尺寸 / 是否必须有数据 / 是否默认预设。
class HomeCardMeta {
  final HomeCard card;
  final String id;
  final String label;
  final List<String> supportedSizes;
  final String defaultSize;

  /// true = 只有数据存在时才进入 presentCards（如提醒/家庭/足迹/快递/健康）。
  final bool requiresData;

  /// true = 进入默认预设（默认首页一屏组合）。
  final bool inDefaultPreset;

  const HomeCardMeta({
    required this.card,
    required this.id,
    required this.label,
    required this.supportedSizes,
    required this.defaultSize,
    this.requiresData = false,
    this.inDefaultPreset = false,
  });

  String get title => label;
}

/// 可扩展的首页卡片注册表（取代旧的固定 switch 枚举元数据）。
abstract final class HomeCardRegistry {
  static const List<HomeCardMeta> all = <HomeCardMeta>[
    HomeCardMeta(
      card: HomeCard.date,
      id: HomeCardIds.date,
      label: '日期与问候',
      supportedSizes: <String>[HomeCardSizes.m],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.weather,
      id: HomeCardIds.weather,
      label: '天气',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.metrics,
      id: HomeCardIds.metrics,
      label: '本月预算',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.s,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.oil,
      id: HomeCardIds.oil,
      label: '今日油价',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.s,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.ai,
      id: HomeCardIds.ai,
      label: '问 AI',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.today,
      id: HomeCardIds.today,
      label: '今日安排',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.quick,
      id: HomeCardIds.quick,
      label: '快捷动作',
      supportedSizes: <String>[
        HomeCardSizes.s,
        HomeCardSizes.m,
        HomeCardSizes.l,
      ],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.briefing,
      id: HomeCardIds.briefing,
      label: '今日简报',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      inDefaultPreset: true,
    ),
    HomeCardMeta(
      card: HomeCard.reminders,
      id: HomeCardIds.reminders,
      label: '需要留意',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      requiresData: true,
    ),
    HomeCardMeta(
      card: HomeCard.family,
      id: HomeCardIds.family,
      label: '家庭动态',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.m,
      requiresData: true,
    ),
    HomeCardMeta(
      card: HomeCard.footprint,
      id: HomeCardIds.footprint,
      label: '足迹缩略',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.s,
      requiresData: true,
    ),
    HomeCardMeta(
      card: HomeCard.package,
      id: HomeCardIds.package,
      label: '快递',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.s,
      requiresData: true,
    ),
    HomeCardMeta(
      card: HomeCard.health,
      id: HomeCardIds.health,
      label: '健康与用药',
      supportedSizes: <String>[HomeCardSizes.s, HomeCardSizes.m, HomeCardSizes.l],
      defaultSize: HomeCardSizes.s,
      requiresData: true,
    ),
  ];

  static final Map<HomeCard, HomeCardMeta> _byCard = <HomeCard, HomeCardMeta>{
    for (final m in all) m.card: m,
  };

  static final Map<String, HomeCardMeta> _byId = <String, HomeCardMeta>{
    for (final m in all) m.id: m,
  };

  static HomeCardMeta metaOf(HomeCard card) => _byCard[card]!;

  static HomeCardMeta? fromId(String id) => _byId[id.trim()];

  static List<String> get defaultOrder => HomeCardIds.defaultOrder;
}

extension HomeCardX on HomeCard {
  String get id => switch (this) {
    HomeCard.date => HomeCardIds.date,
    HomeCard.weather => HomeCardIds.weather,
    HomeCard.metrics => HomeCardIds.metrics,
    HomeCard.oil => HomeCardIds.oil,
    HomeCard.ai => HomeCardIds.ai,
    HomeCard.today => HomeCardIds.today,
    HomeCard.quick => HomeCardIds.quick,
    HomeCard.reminders => HomeCardIds.reminders,
    HomeCard.family => HomeCardIds.family,
    HomeCard.briefing => HomeCardIds.briefing,
    HomeCard.footprint => HomeCardIds.footprint,
    HomeCard.package => HomeCardIds.package,
    HomeCard.health => HomeCardIds.health,
  };

  HomeCardMeta get meta => HomeCardRegistry.metaOf(this);

  String get title => meta.label;

  String get defaultSize => meta.defaultSize;

  List<String> get supportedSizes => meta.supportedSizes;

  bool get requiresData => meta.requiresData;

  /// 解析后的有效尺寸：未知 / 不支持的尺寸回退默认尺寸。
  String resolveSize(dynamic raw) {
    final n = normalizeHomeCardSize(raw, fallback: defaultSize);
    return supportedSizes.contains(n) ? n : defaultSize;
  }

  static HomeCard? fromId(String raw) {
    final k = raw.trim();
    switch (k) {
      case HomeCardIds.date:
      case 'date_weather':
      case 'header':
        return HomeCard.date;
      case HomeCardIds.weather:
        return HomeCard.weather;
      case HomeCardIds.metrics:
      case 'budget':
      case 'summary':
      case 'summary_bar':
        return HomeCard.metrics;
      case HomeCardIds.oil:
      case 'oil_price':
      case 'prices_oil':
        return HomeCard.oil;
      case HomeCardIds.ai:
      case 'ask_ai':
      case 'ai_card':
        return HomeCard.ai;
      case HomeCardIds.today:
      case 'schedule':
      case 'focus':
        return HomeCard.today;
      case HomeCardIds.quick:
      case 'quick_actions':
      case 'actions':
        return HomeCard.quick;
      case HomeCardIds.reminders:
      case 'life_reminders':
        return HomeCard.reminders;
      case HomeCardIds.family:
      case 'family_feed':
        return HomeCard.family;
      case HomeCardIds.briefing:
      case 'briefing_ai':
      case 'briefing_ai_row':
        return HomeCard.briefing;
      case HomeCardIds.footprint:
      case 'travel':
      case 'trips':
        return HomeCard.footprint;
      case HomeCardIds.package:
      case 'packages':
      case 'parcel':
        return HomeCard.package;
      case HomeCardIds.health:
      case 'medication':
      case 'meds':
        return HomeCard.health;
    }
    return null;
  }
}

/// 360×800 @100% 字号的首屏预算（单位 dp）。
///
/// v1.9 默认预设（一屏 8 卡）：date 56 + weather 78 + metrics(S) 66 + oil(S) 48
/// + ai(M) 90 + today(M) 168 + quick 56 + briefing 52 = 614；间距 7×6=42；上下留白 16
/// → 合计 672 ≤ 690（710 可用视口 − 余量），默认一屏不滚动。
/// 每张卡支持 S/M/L 不同高度（见 [compactHeightsBySize]）；把卡片调大或添加更多模块
/// 后再由 [HomeDashboardLayout.compute] 判定超预算并允许滚动。
abstract final class HomeDashboardBudget {
  static const double date = 56;
  static const double weather = 78; // v1.9 独立天气卡（默认 M）
  static const double metrics = 66; // v1.9 预算卡默认 S 档
  static const double metricsM = 104; // M：+ 今日支出 / 日均
  static const double metricsL = 250; // L：完整 Hero 主卡
  static const double oil = 48; // v1.9 油价紧凑卡默认 S
  static const double ai = 90; // v1.9 问 AI 独立卡（输入条 ≥56dp + 建议 chip）
  static const double today = 168; // 标题 26 + 3 行
  static const double quick = 56;
  static const double reminders = 112; // 标题 20 + 2×46
  static const double family = 100; // 2×50
  static const double briefing = 52;
  static const double footprint = 56;
  static const double package = 56;
  static const double health = 56;
  static const double gap = 6;
  static const double contentBudget = 674; // 旧 v1.7.1 预算（保留常量兼容旧引用）
  static const double outerVerticalPadding = 16; // 上下各 8
  static const double totalBudget = 690; // 674 + 16
  static const double targetWidth = 360;
  static const double targetHeight = 800;
  static const double statusBarHeight = 24;
  static const double navBarHeight = 66;
  static const double targetViewportHeight =
      targetHeight - statusBarHeight - navBarHeight; // 710
  static const double pageHorizontalPadding = 14;

  /// 紧凑标准态下每张卡在 S / M / L 三档的高度。
  static const Map<HomeCard, Map<String, double>> compactHeightsBySize =
      <HomeCard, Map<String, double>>{
    HomeCard.date: <String, double>{'S': date, 'M': date, 'L': date},
    HomeCard.weather: <String, double>{'S': 62, 'M': weather, 'L': 104},
    HomeCard.metrics: <String, double>{'S': metrics, 'M': metricsM, 'L': metricsL}, // L=250
    HomeCard.oil: <String, double>{'S': oil, 'M': 72, 'L': 100},
    HomeCard.ai: <String, double>{'S': 64, 'M': ai, 'L': 128},
    HomeCard.today: <String, double>{'S': 84, 'M': today, 'L': 224},
    HomeCard.quick: <String, double>{'S': 48, 'M': quick, 'L': 64},
    HomeCard.reminders: <String, double>{'S': 92, 'M': 148, 'L': 240},
    HomeCard.family: <String, double>{'S': 98, 'M': 160, 'L': 240},
    HomeCard.briefing: <String, double>{'S': 46, 'M': briefing, 'L': 88},
    HomeCard.footprint: <String, double>{'S': footprint, 'M': 84, 'L': 112},
    HomeCard.package: <String, double>{'S': package, 'M': 84, 'L': 112},
    HomeCard.health: <String, double>{'S': health, 'M': 84, 'L': 112},
  };

  /// 每张卡默认尺寸下的紧凑高度（旧测试/兼容引用）。
  static const Map<HomeCard, double> compactHeights = <HomeCard, double>{
    HomeCard.date: date,
    HomeCard.weather: weather,
    HomeCard.metrics: metrics,
    HomeCard.oil: oil,
    HomeCard.ai: ai,
    HomeCard.today: today,
    HomeCard.quick: quick,
    HomeCard.reminders: 148,
    HomeCard.family: 160,
    HomeCard.briefing: 52,
    HomeCard.footprint: footprint,
    HomeCard.package: package,
    HomeCard.health: health,
  };

  static double compactHeightFor(HomeCard card, String size) {
    final map = compactHeightsBySize[card]!;
    return map[size] ?? compactHeightFor(card, card.defaultSize);
  }

  /// v2.0 自然高度布局：每张卡在该尺寸下的最小高度（卡片高度 = max(内容自然高度, 最小高度)）。
  /// 预算高度 [compactHeightsBySize] 仍用于 fitsBudget / 是否允许滚动，不再用于拉伸卡片。
  static const Map<HomeCard, Map<String, double>> minHeightsBySize =
      <HomeCard, Map<String, double>>{
    HomeCard.date: <String, double>{'S': 56, 'M': 56, 'L': 56},
    HomeCard.weather: <String, double>{'S': 50, 'M': 58, 'L': 78},
    HomeCard.metrics: <String, double>{'S': 50, 'M': 72, 'L': 170},
    HomeCard.oil: <String, double>{'S': 34, 'M': 42, 'L': 60},
    HomeCard.ai: <String, double>{'S': 58, 'M': 78, 'L': 104},
    HomeCard.today: <String, double>{'S': 44, 'M': 56, 'L': 120},
    HomeCard.quick: <String, double>{'S': 40, 'M': 44, 'L': 84},
    HomeCard.reminders: <String, double>{'S': 72, 'M': 110, 'L': 190},
    HomeCard.family: <String, double>{'S': 52, 'M': 64, 'L': 140},
    HomeCard.briefing: <String, double>{'S': 40, 'M': 44, 'L': 70},
    HomeCard.footprint: <String, double>{'S': 44, 'M': 60, 'L': 84},
    HomeCard.package: <String, double>{'S': 44, 'M': 60, 'L': 84},
    HomeCard.health: <String, double>{'S': 44, 'M': 60, 'L': 84},
  };

  static double minHeightFor(HomeCard card, String size) {
    final map = minHeightsBySize[card]!;
    return map[size] ?? minHeightFor(card, card.defaultSize);
  }
}

// ---------------------------------------------------------------------------
// home_json 偏好（容错读取）
// ---------------------------------------------------------------------------

/// 默认每卡尺寸（v1.9：预算卡默认 S；天气 M；油价 S；AI M；今日 M；快捷 M；简报 M）。
final Map<String, String> kDefaultHomeCardSizes = <String, String>{
  for (final m in HomeCardRegistry.all) m.id: m.defaultSize,
};

class HomeDashboardPrefs {
  /// 完整且去重后的卡片顺序（包含被隐藏的卡片，展示时再过滤）。
  final List<HomeCard> order;
  final Set<HomeCard> hidden;
  final Set<HomeCard> pinned;

  /// 每卡尺寸：cardId → 'S' | 'M' | 'L'（缺省用注册表默认尺寸）。
  final Map<String, String> sizes;

  /// v2.3 H8 按卡片 id 的展示偏好：只保存 `always`（始终显示）；未标明 = `auto`
  /// （旧的“有内容时显示”）。解析/归一规则统一见 [HomeCardDisplay]。
  final Map<String, String> display;

  /// 未知字段原样保留（避免一次保存把别端写入的扩展字段擦掉）。
  final Map<String, dynamic> extra;

  /// 'compact'（默认）| 'comfortable'
  final String density;
  final bool shareNewTripsByDefault;
  final bool showFamilyOnHome;
  final bool notifyFamily;

  const HomeDashboardPrefs({
    required this.order,
    required this.hidden,
    required this.pinned,
    this.sizes = const <String, String>{},
    this.display = const <String, String>{},
    this.extra = const <String, dynamic>{},
    this.density = 'compact',
    this.shareNewTripsByDefault = true,
    this.showFamilyOnHome = true,
    this.notifyFamily = true,
  });

  static const HomeDashboardPrefs defaults = HomeDashboardPrefs(
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.today,
      HomeCard.quick,
      HomeCard.briefing,
    ],
    hidden: <HomeCard>{},
    pinned: <HomeCard>{},
  );

  bool get comfortable => density == 'comfortable';

  /// 某张卡生效的尺寸：显式配置优先，缺失/不支持时回退注册表默认值。
  String sizeFor(HomeCard card) => card.resolveSize(sizes[card.id]);

  /// 该卡展示模式：`always`（始终显示，空卡也出现并计高）| `auto`（有内容时显示）。
  bool isAlwaysDisplayed(HomeCard card) =>
      HomeCardDisplay.isAlways(display, card.id);
  String displayModeFor(HomeCard card) =>
      HomeCardDisplay.modeOf(display, card.id);

  /// 返回切换某卡展示模式后的新偏好（`auto` 时移除该键）。
  HomeDashboardPrefs withDisplayMode(HomeCard card, String mode) =>
      copyWith(display: HomeCardDisplay.withMode(display, card.id, mode));

  HomeDashboardPrefs copyWith({
    List<HomeCard>? order,
    Set<HomeCard>? hidden,
    Set<HomeCard>? pinned,
    Map<String, String>? sizes,
    Map<String, String>? display,
    Map<String, dynamic>? extra,
    String? density,
    bool? shareNewTripsByDefault,
    bool? showFamilyOnHome,
    bool? notifyFamily,
  }) {
    return HomeDashboardPrefs(
      order: order ?? this.order,
      hidden: hidden ?? this.hidden,
      pinned: pinned ?? this.pinned,
      sizes: sizes ?? this.sizes,
      display: display ?? this.display,
      extra: extra ?? this.extra,
      density: density ?? this.density,
      shareNewTripsByDefault:
          shareNewTripsByDefault ?? this.shareNewTripsByDefault,
      showFamilyOnHome: showFamilyOnHome ?? this.showFamilyOnHome,
      notifyFamily: notifyFamily ?? this.notifyFamily,
    );
  }

  /// 应用场景预设：替换顺序 / 尺寸，并取消被预设排除模块的隐藏（其余偏好保留）。
  HomeDashboardPrefs applyPreset(HomePreset preset) {
    return copyWith(
      order: List<HomeCard>.of(preset.order),
      hidden: <HomeCard>{
        ...hidden.where((c) => !preset.order.contains(c)),
      },
      pinned: const <HomeCard>{},
      sizes: <String, String>{
        ...sizes,
        for (final c in HomeCard.values)
          c.id: preset.sizes[c.id] ?? c.defaultSize,
      },
    );
  }

  Map<String, dynamic> toJson() {
    final known = <String>{
      'order',
      'hidden',
      'pinned',
      'density',
      'comfortable',
      'sizes',
      'display',
      'share_new_trips_by_default',
      'shareNewTripsByDefault',
      'share_new_trips',
      'show_family_on_home',
      'showFamilyOnHome',
      'show_family',
      'notify_family',
      'notifyFamily',
    };
    final extraOut = <String, dynamic>{
      for (final e in extra.entries)
        if (!known.contains(e.key)) e.key: e.value,
    };
    return <String, dynamic>{
      ...extraOut,
      'order': order.map((c) => c.id).toList(growable: false),
      'hidden': (hidden.map((c) => c.id).toList()..sort()),
      'pinned': (pinned.map((c) => c.id).toList()..sort()),
      'density': density,
      if (sizes.isNotEmpty) 'sizes': Map<String, String>.of(sizes),
      // v2.3 H8：只写“始终显示”的卡片；全为自动时省略，旧 JSON 往返稳定。
      if (display.isNotEmpty) 'display': HomeCardDisplay.toJson(display),
      'share_new_trips_by_default': shareNewTripsByDefault,
      'show_family_on_home': showFamilyOnHome,
      'notify_family': notifyFamily,
    };
  }

  String toJsonString() => jsonEncode(toJson());

  /// 从 memberSettings 读 `home_json`：null / 空串 / 坏 JSON / 错类型一律回退默认。
  factory HomeDashboardPrefs.fromMemberSettings(
    Map<String, dynamic>? memberSettings,
  ) {
    return _decodeRaw(memberSettings?['home_json'], allowNested: true);
  }

  /// 直接从 JSON 字符串读取（用于单测与页面预读）。
  factory HomeDashboardPrefs.fromJsonString(String? raw) {
    return _decodeRaw(raw, allowNested: false);
  }

  factory HomeDashboardPrefs.fromJsonMap(Map<String, dynamic> map) {
    final rawOrder = _stringList(map['order']);
    final rawHidden = _stringList(map['hidden']);
    final rawPinned = _stringList(map['pinned']);

    final seen = <HomeCard>{};
    final order = <HomeCard>[];
    for (final id in rawOrder) {
      final c = HomeCardX.fromId(id);
      if (c != null && seen.add(c)) order.add(c);
    }
    // order 中缺失的默认预设卡片按默认顺序补在末尾（按需模块不自动补入）。
    for (final c in HomeDashboardPrefs.defaults.order) {
      if (seen.add(c)) order.add(c);
    }

    final hideAll = rawHidden.any(
      (e) => e.trim() == 'all' || e.trim() == '*',
    );
    final hidden = <HomeCard>{
      for (final id in rawHidden)
        if (HomeCardX.fromId(id) != null) HomeCardX.fromId(id)!,
      if (hideAll) ...HomeCard.values,
    };
    final pinned = <HomeCard>{
      for (final id in rawPinned)
        if (HomeCardX.fromId(id) != null) HomeCardX.fromId(id)!,
    };

    final densityRaw = (map['density'] ?? '').toString().trim().toLowerCase();
    final bool comfortable;
    if (densityRaw.startsWith('comfort') ||
        densityRaw == '宽松' ||
        densityRaw == '舒适' ||
        map['comfortable'] == true) {
      comfortable = true;
    } else {
      comfortable = false;
    }

    final knownTop = <String>{
      'order',
      'hidden',
      'pinned',
      'density',
      'comfortable',
      'sizes',
      'display',
      'share_new_trips_by_default',
      'shareNewTripsByDefault',
      'share_new_trips',
      'show_family_on_home',
      'showFamilyOnHome',
      'show_family',
      'notify_family',
      'notifyFamily',
    };
    final extra = <String, dynamic>{
      for (final e in map.entries)
        if (!knownTop.contains(e.key)) e.key: e.value,
    };

    return HomeDashboardPrefs(
      order: order,
      hidden: hidden,
      pinned: pinned,
      sizes: parseHomeCardSizes(map['sizes']),
      display: HomeCardDisplay.parse(map['display']),
      extra: extra,
      density: comfortable ? 'comfortable' : 'compact',
      shareNewTripsByDefault: _boolOr(
        map['share_new_trips_by_default'] ??
            map['shareNewTripsByDefault'] ??
            map['share_new_trips'],
        true,
      ),
      showFamilyOnHome: _boolOr(
        map['show_family_on_home'] ??
            map['showFamilyOnHome'] ??
            map['show_family'],
        true,
      ),
      notifyFamily: _boolOr(
        map['notify_family'] ?? map['notifyFamily'],
        true,
      ),
    );
  }

  static HomeDashboardPrefs _decodeRaw(dynamic raw, {bool allowNested = true}) {
    dynamic value = raw;
    // 兼容被二次编码成字符串的 JSON。
    for (var i = 0; i < 2 && value is String; i++) {
      final text = value.trim();
      if (text.isEmpty) return defaults;
      try {
        value = jsonDecode(text);
      } catch (_) {
        return defaults;
      }
    }
    if (value is Map) {
      try {
        return HomeDashboardPrefs.fromJsonMap(
          Map<String, dynamic>.from(value),
        );
      } catch (_) {
        return defaults;
      }
    }
    if (value == null) return defaults;
    if (allowNested) return defaults;
    return defaults;
  }

  /// 当前可见卡片顺序：先过滤隐藏 / 家庭开关 / 无内容卡片，再按固定优先稳定排序。
  /// 快捷动作是全部隐藏时的兜底入口，永不被隐藏。
  ///
  /// v2.3 H8：按需卡若被用户设为 `always`（始终显示），即使 [present] 里没有它
  /// （无数据）也保留在可见序列中，并参与布局高度计算；未标明 display 的旧配置
  /// 仍是 `auto`，无数据时不可见（保持旧测试语义）。
  /// 家庭动态始终受 [showFamilyOnHome] 约束：关闭时即使 always 也不可见。
  List<HomeCard> visibleOrder({Set<HomeCard>? present}) {
    final base = <HomeCard>[];
    for (final c in order) {
      final isQuick = c == HomeCard.quick;
      if (hidden.contains(c) && !isQuick) continue;
      if (c == HomeCard.family && !showFamilyOnHome) continue;
      final always = c.requiresData && isAlwaysDisplayed(c);
      if (present != null && !present.contains(c) && !isQuick && !always) {
        continue;
      }
      base.add(c);
    }
    final pinnedFirst = base.where(pinned.contains).toList();
    final rest = base.where((c) => !pinned.contains(c)).toList();
    return <HomeCard>[...pinnedFirst, ...rest];
  }
}

/// 容错解析 `sizes` 字段（Map 或 JSON 字符串）；非法值丢弃，未知卡片 id 容忍保留。
Map<String, String> parseHomeCardSizes(dynamic raw) {
  dynamic value = raw;
  if (value is String) {
    final text = value.trim();
    if (text.isEmpty) return <String, String>{};
    try {
      value = jsonDecode(text);
    } catch (_) {
      return <String, String>{};
    }
  }
  if (value is! Map) return <String, String>{};
  final out = <String, String>{};
  value.forEach((k, v) {
    final id = k.toString().trim();
    if (id.isEmpty) return;
    final s = (v ?? '').toString().trim().toUpperCase();
    if (s == 'S' || s == 'M' || s == 'L') {
      out[id] = s;
    } else {
      final n = normalizeHomeCardSize(v, fallback: '');
      if (n.isNotEmpty) out[id] = n;
    }
  });
  return out;
}

List<String> _stringList(dynamic raw) {
  if (raw == null) return const <String>[];
  if (raw is List) {
    return raw
        .where((e) => e != null)
        .map((e) => e.toString())
        .toList(growable: false);
  }
  if (raw is String) {
    final text = raw.trim();
    if (text.isEmpty) return const <String>[];
    // 容错：允许 "order": "metrics,today,quick" 的逗号分隔写法。
    return text
        .split(RegExp(r'[,，\s]+'))
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }
  return const <String>[];
}

bool _boolOr(dynamic raw, bool fallback) {
  if (raw == null) return fallback;
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  final s = raw.toString().trim().toLowerCase();
  if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
  if (s == 'false' || s == '0' || s == 'no' || s == 'off') return false;
  return fallback;
}

// ---------------------------------------------------------------------------
// 布局计算
// ---------------------------------------------------------------------------

/// 首屏布局规格：紧凑标准态按预算固定各区块高度；舒适密度 / 大字体 / 小屏
/// 自然增高并允许纵向滚动（不裁剪文字）。
class HomeDashboardLayout {
  final double width;
  final double textScale;
  final bool adaptive;
  final bool comfortable;
  final bool compactWidth;
  final bool largeText;
  final List<HomeCard> visibleCards;
  final Map<HomeCard, double> heights;
  final Map<HomeCard, double> minHeights;
  final Map<HomeCard, String> cardSizes;
  final double gap;
  final double outerVerticalPadding;
  final double contentHeight;
  final double totalHeight;
  final double budget;
  final int scheduleRows;
  final int reminderRows;
  final int familyRows;
  final int quickColumns;
  final int metricColumns;
  final bool fitsBudget;
  final bool scrollEnabled;

  const HomeDashboardLayout({
    required this.width,
    required this.textScale,
    required this.adaptive,
    required this.comfortable,
    required this.compactWidth,
    required this.largeText,
    required this.visibleCards,
    required this.heights,
    this.minHeights = const <HomeCard, double>{},
    required this.cardSizes,
    required this.gap,
    required this.outerVerticalPadding,
    required this.contentHeight,
    required this.totalHeight,
    required this.budget,
    required this.scheduleRows,
    required this.reminderRows,
    required this.familyRows,
    required this.quickColumns,
    required this.metricColumns,
    required this.fitsBudget,
    required this.scrollEnabled,
  });

  double heightOf(HomeCard card) => heights[card] ?? 0;

  /// 该卡自然高度的兜底下限（不用于拉伸，仅保证卡片不会被压扁）。
  double minHeightOf(HomeCard card) => minHeights[card] ?? 0;

  /// 某张卡当前生效的尺寸（S / M / L）。
  String sizeOf(HomeCard card) =>
      cardSizes[card] ?? card.defaultSize;

  /// 估算一屏放得下（仅用于编辑预览和默认摘要行数，不锁死真实滚动）。
  bool get oneScreen => fitsBudget && !adaptive;

  bool hasCard(HomeCard card) => visibleCards.contains(card);

  static HomeDashboardLayout compute({
    required double width,
    double textScale = 1.0,
    HomeDashboardPrefs? prefs,
    Set<HomeCard>? presentCards,
    double budget = HomeDashboardBudget.totalBudget,
  }) {
    final p = prefs ?? HomeDashboardPrefs.defaults;
    final w = (width.isFinite && width > 0) ? width : 360.0;
    final ts = (textScale.isFinite && textScale > 0) ? textScale : 1.0;
    final compactWidth = w < 345;
    final largeText = ts > 1.15;
    final comfortable = p.comfortable;
    final adaptive = compactWidth || largeText || comfortable;

    final visible = p.visibleOrder(present: presentCards);

    final scheduleRows = (compactWidth || ts > 1.3) ? 2 : 3;
    final reminderRows = ts > 1.3 ? 1 : 2;
    final familyRows = (compactWidth || ts > 1.3) ? 1 : 2;
    final quickColumns = (compactWidth || largeText) ? 2 : 4;
    final metricColumns = (compactWidth || largeText) ? 2 : 3;

    final gap = adaptive ? (comfortable ? 10.0 : 8.0) : HomeDashboardBudget.gap;
    final outer = adaptive
        ? (comfortable ? 24.0 : 20.0)
        : HomeDashboardBudget.outerVerticalPadding;

    final heights = <HomeCard, double>{};
    final minHeights = <HomeCard, double>{};
    final cardSizes = <HomeCard, String>{};
    for (final c in visible) {
      cardSizes[c] = p.sizeFor(c);
      minHeights[c] =
          HomeDashboardBudget.minHeightFor(c, cardSizes[c]!);
    }
    if (!adaptive) {
      for (final c in visible) {
        heights[c] = HomeDashboardBudget.compactHeightFor(c, cardSizes[c]!);
      }
    } else {
      final sf = ts < 1.0 ? 1.0 : ts;
      final pad = comfortable ? 8.0 : 0.0;
      for (final c in visible) {
        final double h;
        final size = cardSizes[c]!;
        // 自适应分支与紧凑预算同步放大（字号 1–2sp 后单行更高、多行更宽）：
        // 320dp 两列指标/快捷、1.3×/1.5× 大字体与舒适密度都走这里，自然增高可滚动。
        switch (c) {
          case HomeCard.date:
            h = (size == HomeCardSizes.l ? 72 : 60) * sf + pad;
          case HomeCard.weather:
            final base = size == HomeCardSizes.s
                ? 64.0
                : (size == HomeCardSizes.l ? 104.0 : 78.0);
            h = base * sf + pad;
          case HomeCard.metrics:
            if (size == HomeCardSizes.s) {
              h = 64 * sf + pad;
            } else if (size == HomeCardSizes.l) {
              h = 250 * sf + pad;
            } else {
              h = metricColumns == 2
                  ? (2 * 74 * sf + 8 + pad)
                  : (112 * sf + pad);
            }
          case HomeCard.oil:
            final base = size == HomeCardSizes.s
                ? 52.0
                : (size == HomeCardSizes.l ? 100.0 : 72.0);
            h = base * sf + pad;
          case HomeCard.ai:
            final base = size == HomeCardSizes.s
                ? 68.0
                : (size == HomeCardSizes.l ? 128.0 : 90.0);
            h = base * sf + pad;
          case HomeCard.today:
            final rows = size == HomeCardSizes.s
                ? 1
                : (size == HomeCardSizes.l ? (scheduleRows + 1) : scheduleRows);
            // 卡头 34：标题 14.5sp 与「全部 ›」12sp 按钮在 1.5×/1.6× 下仍有余量。
            h = 34 * sf + rows * 54 * sf + pad;
          case HomeCard.quick:
            if (size == HomeCardSizes.s) {
              h = 52 * sf + pad;
            } else {
              h = quickColumns == 2
                  ? (2 * 58 * sf + 8 + pad)
                  : ((size == HomeCardSizes.l ? 64 : 56) * sf + pad);
            }
          case HomeCard.reminders:
            h = 26 * sf + reminderRows * 56 * sf + pad;
          case HomeCard.family:
            h = familyRows * 56 * sf + pad;
          case HomeCard.briefing:
            h = 60 * sf + pad;
          case HomeCard.footprint:
          case HomeCard.package:
          case HomeCard.health:
            final base = size == HomeCardSizes.s
                ? 56.0
                : (size == HomeCardSizes.l ? 112.0 : 84.0);
            h = base * sf + pad;
        }
        heights[c] = h.ceilToDouble();
      }
    }

    var sum = 0.0;
    for (final c in visible) {
      sum += heights[c] ?? 0;
    }
    final contentHeight =
        visible.isEmpty ? 0.0 : sum + gap * (visible.length - 1);
    final totalHeight = contentHeight + outer;
    final fitsBudget = totalHeight <= budget + 0.01;
    // R1 修复：估算高度只用于编辑预览与默认摘要行数，不再锁死真实滚动。
    const scrollEnabled = true;

    return HomeDashboardLayout(
      width: w,
      textScale: ts,
      adaptive: adaptive,
      comfortable: comfortable,
      compactWidth: compactWidth,
      largeText: largeText,
      visibleCards: visible,
      heights: heights,
      minHeights: minHeights,
      cardSizes: cardSizes,
      gap: gap,
      outerVerticalPadding: outer,
      contentHeight: contentHeight,
      totalHeight: totalHeight,
      budget: budget,
      scheduleRows: scheduleRows,
      reminderRows: reminderRows,
      familyRows: familyRows,
      quickColumns: quickColumns,
      metricColumns: metricColumns,
      fitsBudget: fitsBudget,
      scrollEnabled: scrollEnabled,
    );
  }
}

// ---------------------------------------------------------------------------
// 场景（v1.7 五类 + 旧版兼容）
// ---------------------------------------------------------------------------

enum HomeScene { student, work, shift, family, personal, elder }

/// 旧场景键兼容：student→student，standard→personal，elder→elder；
/// study/parttime/care 等别名归一到 v1.7 场景。
HomeScene resolveHomeScene(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  switch (v) {
    case 'student':
    case 'study':
    case 'school':
      return HomeScene.student;
    case 'work':
    case 'intern':
    case 'office':
    case 'worker':
      return HomeScene.work;
    case 'shift':
    case 'shift_worker':
    case 'parttime':
    case 'part_time':
    case 'night_shift':
      return HomeScene.shift;
    case 'family':
    case 'care':
    case 'caregiver':
    case 'parent':
      return HomeScene.family;
    case 'elder':
    case 'senior':
      return HomeScene.elder;
    case 'personal':
    case 'standard':
    case 'alone':
    case 'solo':
    default:
      return HomeScene.personal;
  }
}

/// 场景预设：学生 / 工作 / 轮班 / 家庭 / 个人各一套「卡片顺序 + 每卡尺寸」，
/// 每套都通过 690dp 一屏预算校验（360dp 紧凑态 fitsBudget == true）。
class HomePreset {
  final HomeScene scene;
  final String key;
  final String label;
  final List<HomeCard> order;
  final Map<String, String> sizes;

  const HomePreset({
    required this.scene,
    required this.key,
    required this.label,
    required this.order,
    required this.sizes,
  });

  List<String> get orderIds =>
      order.map((c) => c.id).toList(growable: false);

  static const HomePreset student = HomePreset(
    scene: HomeScene.student,
    key: 'student',
    label: '学生',
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.today,
      HomeCard.quick,
      HomeCard.briefing,
    ],
    sizes: <String, String>{
      'date': 'M',
      'metrics': 'S',
      'oil': 'S',
      'weather': 'M',
      'ai': 'M',
      'today': 'M',
      'quick': 'M',
      'briefing': 'M',
    },
  );

  static const HomePreset work = HomePreset(
    scene: HomeScene.work,
    key: 'work',
    label: '工作',
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.today,
      HomeCard.quick,
      HomeCard.reminders,
      HomeCard.briefing,
    ],
    sizes: <String, String>{
      'date': 'M',
      'metrics': 'S',
      'oil': 'S',
      'weather': 'M',
      'ai': 'M',
      'today': 'S',
      'quick': 'M',
      'reminders': 'S',
      'briefing': 'M',
    },
  );

  static const HomePreset shift = HomePreset(
    scene: HomeScene.shift,
    key: 'shift',
    label: '轮班',
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.today,
      HomeCard.quick,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.reminders,
      HomeCard.briefing,
    ],
    sizes: <String, String>{
      'date': 'M',
      'today': 'S',
      'quick': 'M',
      'metrics': 'S',
      'oil': 'S',
      'ai': 'S',
      'weather': 'M',
      'reminders': 'S',
      'briefing': 'M',
    },
  );

  static const HomePreset family = HomePreset(
    scene: HomeScene.family,
    key: 'family',
    label: '家庭',
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.family,
      HomeCard.today,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.quick,
      HomeCard.briefing,
    ],
    sizes: <String, String>{
      'date': 'M',
      'family': 'S',
      'today': 'S',
      'metrics': 'S',
      'oil': 'S',
      'ai': 'S',
      'weather': 'M',
      'quick': 'M',
      'briefing': 'M',
    },
  );

  static const HomePreset personal = HomePreset(
    scene: HomeScene.personal,
    key: 'personal',
    label: '个人',
    order: <HomeCard>[
      HomeCard.date,
      HomeCard.weather,
      HomeCard.metrics,
      HomeCard.oil,
      HomeCard.ai,
      HomeCard.today,
      HomeCard.quick,
      HomeCard.briefing,
    ],
    sizes: <String, String>{
      'date': 'M',
      'metrics': 'S',
      'oil': 'S',
      'weather': 'M',
      'ai': 'M',
      'today': 'M',
      'quick': 'M',
      'briefing': 'M',
    },
  );

  static const List<HomePreset> all = <HomePreset>[
    student,
    work,
    shift,
    family,
    personal,
  ];

  /// 场景字符串（含旧别名）→ 预设；无法识别回退个人预设。
  static HomePreset forScene(String? sceneMode) {
    switch (resolveHomeScene(sceneMode)) {
      case HomeScene.student:
        return student;
      case HomeScene.work:
        return work;
      case HomeScene.shift:
        return shift;
      case HomeScene.family:
        return family;
      case HomeScene.personal:
      case HomeScene.elder:
        return personal;
    }
  }

  static HomePreset? byKey(String key) {
    for (final p in all) {
      if (p.key == key) return p;
    }
    return null;
  }
}

/// v2.3 首页农历摘要（第二行显示）：优先级「节日/法定节日 → 节气 → 农历日期」，
/// 多个片段用「 · 」连接并去重；无农历数据时返回空串。纯函数，便于单测。
String homeLunarLine(DateTime date) {
  final lunar = solarToLunar(date);
  if (lunar == null) return '';
  final label = lunar.label.trim();
  final festival = (lunar.festival ?? cnHolidayOf(date) ?? '').trim();
  final term = (solarTermOn(date) ?? '').trim();
  final parts = <String>[];
  void add(String s) {
    if (s.isNotEmpty && !parts.contains(s)) parts.add(s);
  }

  add(festival);
  add(term);
  add(label);
  return parts.join(' · ');
}

/// 场景切换预览数据（§10.1 模式与无障碍：切换前可预览模块组合、尺寸、快捷动作和提醒侧重）。
class HomeScenePreview {
  const HomeScenePreview({
    required this.sceneKey,
    required this.label,
    required this.modules,
    required this.shortcuts,
    required this.reminderFocus,
  });

  /// 归一后的场景 key（student / work / shift / family / personal）。
  final String sceneKey;

  /// 场景中文名（学习 / 工作 / 轮班 / 家庭 / 个人）。
  final String label;

  /// 目标场景的首页模块顺序与每卡尺寸（来自 [HomePreset]）。
  final List<({HomeCard card, String size})> modules;

  /// 目标场景的快捷动作文案（记一笔 / 添待办 / 场景动作 / 全部功能）。
  final List<String> shortcuts;

  /// 目标场景的提醒侧重说明。
  final String reminderFocus;
}

/// 按场景 key（含旧别名）生成切换预览；不修改任何状态。
HomeScenePreview homeScenePreviewFor(String? sceneKey) {
  final scene = resolveHomeScene(sceneKey);
  final preset = HomePreset.forScene(sceneKey);
  final normalized = preset.key;
  String label;
  String focus;
  switch (scene) {
    case HomeScene.student:
      label = '学习';
      focus = '课程与作业提醒优先，考试节点在「需要留意」中排前';
    case HomeScene.work:
      label = '工作';
      focus = '日程与本周安排优先，待办与交接提醒排前';
    case HomeScene.shift:
      label = '轮班';
      focus = '班次与换班提醒优先，今日安排排在最前';
    case HomeScene.family:
      label = '家庭';
      focus = '家庭动态与交接提醒优先，家庭共享内容靠前';
    case HomeScene.personal:
    case HomeScene.elder:
      label = '个人';
      focus = '预算与个人安排优先，提醒保持个人节奏';
  }
  final modules = <({HomeCard card, String size})>[
    for (final c in preset.order)
      (card: c, size: c.resolveSize(preset.sizes[c.id])),
  ];
  final shortcuts = homeSceneQuickActions(normalized).map((a) => a.label).toList(growable: false);
  return HomeScenePreview(
    sceneKey: normalized,
    label: label,
    modules: modules,
    shortcuts: shortcuts,
    reminderFocus: focus,
  );
}

/// 场景只影响快捷入口与提醒排序，不改变权限、字号或已有提醒。
enum HomeQuickActionKind {
  expense,
  todo,
  homework,
  week,
  shift,
  handoff,
  reminder,
  allFeatures,
}

class HomeQuickAction {
  final HomeQuickActionKind kind;
  final String label;

  const HomeQuickAction(this.kind, this.label);
}

/// 固定四格：记一笔 / 添待办（标签随场景可叫「添重点」等，v1.7 统一为添待办）/ 场景动作 / 全部功能。
List<HomeQuickAction> homeSceneQuickActions(String? sceneMode) {
  final scene = resolveHomeScene(sceneMode);
  final HomeQuickAction sceneAction;
  switch (scene) {
    case HomeScene.student:
      sceneAction = const HomeQuickAction(HomeQuickActionKind.homework, '记作业');
    case HomeScene.work:
      sceneAction = const HomeQuickAction(HomeQuickActionKind.week, '看本周');
    case HomeScene.shift:
      sceneAction = const HomeQuickAction(HomeQuickActionKind.shift, '换班');
    case HomeScene.family:
      sceneAction = const HomeQuickAction(HomeQuickActionKind.handoff, '发起交接');
    case HomeScene.personal:
    case HomeScene.elder:
      sceneAction = const HomeQuickAction(HomeQuickActionKind.week, '看本周');
  }
  return <HomeQuickAction>[
    const HomeQuickAction(HomeQuickActionKind.expense, '记一笔'),
    const HomeQuickAction(HomeQuickActionKind.todo, '添待办'),
    sceneAction,
    const HomeQuickAction(HomeQuickActionKind.allFeatures, '全部功能'),
  ];
}

// ---------------------------------------------------------------------------
// 三指标
// ---------------------------------------------------------------------------

enum HomeTap {
  quickExpense,
  quickTodo,
  budgetSheet,
  verifySheet,
  pickupSheet,
  trendsPage,
  actionPage,
  schedulePage,
  homeworkPage,
  shiftPage,
  handoffsPage,
  reconcilePage,
  fixedCostsPage,
  weekViewPage,
  familyChat,
  familyHub,
  familyAlbum,
  travelPage,
  allFeatures,
  briefingDetail,
  aiChat,
  assetsPage,
}

class HomeMetric {
  final String id;
  final String label;
  final String value;
  final String hint;
  final bool validZero;
  final bool warning;
  final HomeTap tap;

  const HomeMetric({
    required this.id,
    required this.label,
    required this.value,
    required this.hint,
    required this.tap,
    this.validZero = false,
    this.warning = false,
  });
}

/// 金额格式化：保留两位小数并加千分位，不缩写、不截断大额。
String formatHomeMoney(num? value) {
  final v = (value ?? 0).toDouble();
  final neg = v < 0;
  final fixed = v.abs().toStringAsFixed(2);
  final parts = fixed.split('.');
  final intPart = parts.first;
  final buf = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
    buf.write(intPart[i]);
  }
  return '${neg ? '-' : ''}${buf.toString()}.${parts.last}';
}

String formatHomeYuan(num? value) => '¥${formatHomeMoney(value)}';

/// 三个核心指标：今日支出 / 预算余（未设预算 → 本月支出） / 待核对。
/// 零值是有效状态（今日 ¥0.00、待核对 0 笔），用温和提示引导而非无意义占位。
List<HomeMetric> buildHomeMetrics({
  required double todaySpend,
  required int pendingCount,
  required double monthSpent,
  required double monthBudget,
  required bool hasBudget,
}) {
  final pending = pendingCount < 0 ? 0 : pendingCount;
  final spendToday = todaySpend.isFinite && todaySpend > 0 ? todaySpend : 0.0;
  final metrics = <HomeMetric>[
    HomeMetric(
      id: 'today_spend',
      label: '今日支出',
      value: formatHomeYuan(spendToday),
      hint: spendToday <= 0 ? '去记一笔' : '已确认',
      validZero: true,
      tap: HomeTap.quickExpense,
    ),
  ];

  if (hasBudget && monthBudget.isFinite && monthBudget > 0) {
    final spent = monthSpent.isFinite ? monthSpent : 0.0;
    final remaining = monthBudget - spent;
    final usedPct = (spent / monthBudget * 100).clamp(0, 999).round();
    if (remaining >= 0) {
      metrics.add(
        HomeMetric(
          id: 'budget_left',
          label: '预算余',
          value: formatHomeYuan(remaining),
          hint: '已用 $usedPct%',
          validZero: remaining == 0,
          warning: remaining == 0,
          tap: HomeTap.budgetSheet,
        ),
      );
    } else {
      metrics.add(
        HomeMetric(
          id: 'budget_left',
          label: '预算余',
          value: formatHomeYuan(remaining),
          hint: '超支 ${formatHomeYuan(-remaining)}',
          warning: true,
          tap: HomeTap.budgetSheet,
        ),
      );
    }
  } else {
    final spent = monthSpent.isFinite && monthSpent > 0 ? monthSpent : 0.0;
    metrics.add(
      HomeMetric(
        id: 'month_spend',
        label: '本月支出',
        value: formatHomeYuan(spent),
        hint: '未设预算 · 去设置',
        validZero: true,
        tap: HomeTap.budgetSheet,
      ),
    );
  }

  metrics.add(
    HomeMetric(
      id: 'pending',
      label: '待核对',
      value: pending > 0 ? '$pending 笔' : '0 笔',
      hint: pending > 0 ? '点开核对' : '账目已清',
      validZero: pending == 0,
      warning: pending > 0,
      tap: HomeTap.verifySheet,
    ),
  );
  return metrics;
}

// ---------------------------------------------------------------------------
// 今日安排（本人课程过滤 + 待办到期 + 作业截止 + 考试）
// ---------------------------------------------------------------------------

/// 仅返回当前成员名下的课程；成员身份未知时返回空，绝不回退到全部课程。
List<Map<String, dynamic>> homeOwnCourses(
  List<Map<String, dynamic>> courses,
  String? memberId,
) {
  final id = (memberId ?? '').trim();
  if (id.isEmpty) return const <Map<String, dynamic>>[];
  return courses
      .where((c) => (c['owner_id']?.toString() ?? '').trim() == id)
      .toList(growable: false);
}

/// 今天本人实际要上的课（已按周次 / 单双周 / 节假日过滤）。
List<Map<String, dynamic>> todayOwnCourses({
  required List<Map<String, dynamic>> courses,
  required String? memberId,
  required DateTime now,
  required String termStartDate,
  Set<String> holidays = const <String>{},
}) {
  final mine = homeOwnCourses(courses, memberId);
  if (mine.isEmpty) return const <Map<String, dynamic>>[];
  return ct.coursesForDay(
    now: now,
    courses: mine,
    termStartDate: termStartDate,
    holidays: holidays,
  );
}

enum HomeScheduleKind { course, todo, exam, homework }

class HomeScheduleItem {
  final HomeScheduleKind kind;
  final String id;
  final String title;

  /// 左侧时间/状态短标签：08:00 / 今天 / 逾期 2 天 / 明天 …
  final String timeLabel;
  final String? meta;
  final bool highlight;
  final bool urgent;
  final HomeTap tap;

  const HomeScheduleItem({
    required this.kind,
    required this.id,
    required this.title,
    required this.timeLabel,
    this.meta,
    this.highlight = false,
    this.urgent = false,
    required this.tap,
  });

  String get dedupeKey => '${kind.name}:$id';
}

DateTime? _parseDate(dynamic raw) {
  if (raw == null) return null;
  // 服务端时间戳是 UTC ISO（带 Z）。首页所有日期口径（今日支出 / 到期 / 本月）都按
  // 设备本地日历日比较，因此这里统一转成本地时间，避免东八区 00:00–08:00 把
  // 「今天」解析成 UTC 的昨天（今日支出变 0、到期日错位）。
  if (raw is DateTime) return raw.isUtc ? raw.toLocal() : raw;
  final s = raw.toString().trim();
  if (s.isEmpty) return null;
  final direct = DateTime.tryParse(s);
  if (direct != null) return direct.isUtc ? direct.toLocal() : direct;
  final m = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(s);
  if (m != null) {
    final y = int.tryParse(m.group(1)!);
    final mo = int.tryParse(m.group(2)!);
    final d = int.tryParse(m.group(3)!);
    if (y != null && mo != null && d != null) {
      final dt = DateTime(y, mo, d);
      if (dt.month == mo && dt.day == d) return dt;
    }
  }
  return null;
}

DateTime _dayOf(DateTime d) => DateTime(d.year, d.month, d.day);

int _daysBetween(DateTime from, DateTime to) =>
    DateTime.utc(to.year, to.month, to.day)
        .difference(DateTime.utc(from.year, from.month, from.day))
        .inDays;

bool _isDoneFlag(dynamic raw) {
  if (raw == true) return true;
  final s = (raw ?? '').toString().trim().toLowerCase();
  return s == '1' || s == 'true' || s == 'done' || s == 'completed' ||
      s == 'submitted' || s == 'finished' || s == 'cancelled' ||
      s == 'canceled';
}

String _hhmm(DateTime d) =>
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

String dueDayLabel(DateTime? due, DateTime now) {
  if (due == null) return '待安排';
  final diff = _daysBetween(now, due);
  if (diff < 0) return '逾期 ${-diff} 天';
  if (diff == 0) return '今天';
  if (diff == 1) return '明天';
  if (diff == 2) return '后天';
  return '${due.month}月${due.day}日';
}

/// 今日安排：逾期待办优先，其次按时间（课程/考试/待办），最后是全天事项。
/// [coursesToday] 必须是「本人且今天」的课程（调用方先用 [todayOwnCourses] 过滤）。
List<HomeScheduleItem> buildHomeSchedule({
  required String? sceneMode,
  required List<Map<String, dynamic>> coursesToday,
  required List<Map<String, dynamic>> todos,
  required List<Map<String, dynamic>> exams,
  required List<Map<String, dynamic>> homework,
  required DateTime now,
  int max = 3,
}) {
  final scene = resolveHomeScene(sceneMode);
  final nowMinute = now.hour * 60 + now.minute;
  final rows = <_ScheduleCandidate>[];

  // 1) 本人课程（仅学生场景展示；其他场景不把课程当作自己的安排）。
  if (scene == HomeScene.student) {
    for (var i = 0; i < coursesToday.length; i++) {
      final c = coursesToday[i];
      final name = (c['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      final sp = ct.parsePeriod(c['start_period']);
      final ep = ct.parsePeriod(c['end_period']) ?? sp;
      final start = ct.periodStartMinutes(sp ?? 0);
      final end = ep == null ? null : ct.periodEndMinutes(ep);
      if (start != null && end != null && nowMinute >= end) continue;
      final ongoing = start != null && end != null &&
          nowMinute >= start && nowMinute < end;
      final timeLabel = start == null
          ? '${sp ?? '?'}节'
          : _minuteLabel(start);
      final loc = (c['location'] ?? c['room'] ?? '').toString().trim();
      rows.add(
        _ScheduleCandidate(
          sort: ongoing ? -0.5 : (start?.toDouble() ?? 2000) + i * 0.01,
          item: HomeScheduleItem(
            kind: HomeScheduleKind.course,
            id: (c['id'] ?? 'course-$i').toString(),
            title: name,
            timeLabel: timeLabel,
            meta: ongoing ? '上课中${loc.isEmpty ? '' : ' · $loc'}' : (loc.isEmpty ? null : loc),
            urgent: ongoing,
            tap: HomeTap.schedulePage,
          ),
        ),
      );
    }
  }

  // 2) 待办：已过期 / 今天到期（未完成）。
  for (var i = 0; i < todos.length; i++) {
    final t = todos[i];
    if (_isDoneFlag(t['is_completed']) || _isDoneFlag(t['status'])) continue;
    final title = (t['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final due = _parseDate(t['due_date']);
    if (due == null) continue;
    final diff = _daysBetween(now, due);
    if (diff > 0) continue;
    final dueTime = _parseTimeOfDay(t['due_time']);
    final overdue = diff < 0;
    rows.add(
      _ScheduleCandidate(
        sort: overdue
            ? -10 - (-diff) * 0.1
            : (dueTime ?? 1439).toDouble() + 0.02,
        item: HomeScheduleItem(
          kind: HomeScheduleKind.todo,
          id: (t['id'] ?? 'todo-$i').toString(),
          title: title,
          timeLabel: overdue ? '逾期 ${-diff} 天' : (dueTime != null ? _minuteLabel(dueTime) : '今天'),
          meta: overdue ? '待办到期' : (t['category']?.toString().trim().isNotEmpty == true ? t['category'].toString().trim() : '今天到期'),
          urgent: overdue || diff == 0,
          tap: HomeTap.actionPage,
        ),
      ),
    );
  }

  // 3) 作业截止（今天/逾期）。
  for (var i = 0; i < homework.length; i++) {
    final h = homework[i];
    if (_isHomeworkDone(h)) continue;
    final title = (h['title'] ?? h['name'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final due = _parseDate(h['due_date'] ?? h['deadline'] ?? h['due_at']);
    if (due == null) {
      // 没有截止日期但老师布置为当天的作业也进今日安排。
      final assigned = _parseDate(h['assigned_date'] ?? h['created_at']);
      if (assigned == null || _daysBetween(now, assigned) != 0) continue;
    } else {
      final diff = _daysBetween(now, due);
      if (diff > 0) continue;
    }
    final diff = due == null ? 0 : _daysBetween(now, due);
    final subject = (h['subject'] ?? h['course'] ?? '').toString().trim();
    rows.add(
      _ScheduleCandidate(
        sort: diff < 0 ? -9 - (-diff) * 0.1 : 1438.0 + i * 0.01,
        item: HomeScheduleItem(
          kind: HomeScheduleKind.homework,
          id: (h['id'] ?? 'hw-$i').toString(),
          title: title,
          timeLabel: diff < 0 ? '逾期 ${-diff} 天' : '今天截止',
          meta: subject.isEmpty ? '作业' : '作业 · $subject',
          urgent: diff <= 0,
          tap: HomeTap.homeworkPage,
        ),
      ),
    );
  }

  // 4) 考试：仅在考试当天进入今日安排（48 小时内的 upcoming 由 fallback 展示）。
  for (var i = 0; i < exams.length; i++) {
    final e = exams[i];
    final title = (e['name'] ?? e['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final d = _parseDate(e['exam_date'] ?? e['date']);
    if (d == null) continue;
    final diff = _daysBetween(now, d);
    if (diff != 0) continue;
    final start = _parseTimeOfDay(e['start_time'] ?? e['time']);
    rows.add(
      _ScheduleCandidate(
        sort: (start ?? 1437).toDouble(),
        item: HomeScheduleItem(
          kind: HomeScheduleKind.exam,
          id: (e['id'] ?? 'exam-$i').toString(),
          title: title,
          timeLabel: start != null ? _minuteLabel(start) : '今天',
          meta: (e['location'] ?? '').toString().trim().isEmpty
              ? '考试'
              : '考试 · ${e['location'].toString().trim()}',
          urgent: true,
          tap: HomeTap.schedulePage,
        ),
      ),
    );
  }

  rows.sort((a, b) => a.sort.compareTo(b.sort));
  if (max <= 0) return const <HomeScheduleItem>[];
  final items = rows.take(max).map((e) => e.item).toList();
  if (items.isEmpty) return const <HomeScheduleItem>[];
  final first = items.first;
  items[0] = HomeScheduleItem(
    kind: first.kind,
    id: first.id,
    title: first.title,
    timeLabel: first.timeLabel,
    meta: first.meta,
    highlight: true,
    urgent: first.urgent,
    tap: first.tap,
  );
  return items;
}

class _ScheduleCandidate {
  final double sort;
  final HomeScheduleItem item;
  const _ScheduleCandidate({required this.sort, required this.item});
}

bool _isHomeworkDone(Map<String, dynamic> h) {
  if (_isDoneFlag(h['is_completed'])) return true;
  final s = (h['status'] ?? '').toString().trim().toLowerCase();
  return s == 'done' || s == 'completed' || s == 'submitted' || s == '已交' ||
      s == '已完成';
}

int? _parseTimeOfDay(dynamic raw) {
  if (raw == null) return null;
  final s = raw.toString().trim();
  final m = RegExp(r'^(\d{1,2})[:：](\d{2})').firstMatch(s);
  if (m == null) return null;
  final h = int.tryParse(m.group(1)!);
  final mi = int.tryParse(m.group(2)!);
  if (h == null || mi == null || h < 0 || h > 23 || mi < 0 || mi > 59) {
    return null;
  }
  return h * 60 + mi;
}

String _minuteLabel(int minuteOfDay) {
  final h = (minuteOfDay ~/ 60) % 24;
  final m = minuteOfDay % 60;
  return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
}

/// 今天没有安排时，在接下来 48 小时内找最近的一项（课程 / 待办 / 作业 / 考试）。
/// 找不到返回 null（页面显示「今天已安排完」+ 温和引导，不硬凑）。
HomeScheduleItem? buildHomeNext48h({
  required String? sceneMode,
  required List<Map<String, dynamic>> ownCourses,
  required String termStartDate,
  Set<String> holidays = const <String>{},
  required List<Map<String, dynamic>> todos,
  required List<Map<String, dynamic>> exams,
  required List<Map<String, dynamic>> homework,
  required DateTime now,
}) {
  final scene = resolveHomeScene(sceneMode);
  final today = _dayOf(now);
  final horizonEnd = now.add(const Duration(hours: 48));
  final candidates = <_UpcomingCandidate>[];

  if (scene == HomeScene.student && ownCourses.isNotEmpty) {
    // 明天（以及后天同一时刻前）的本人课程。
    for (var offset = 0; offset <= 2; offset++) {
      final day = today.add(Duration(days: offset));
      final list = ct.coursesForDay(
        now: day,
        courses: ownCourses,
        termStartDate: termStartDate,
        holidays: holidays,
      );
      for (final c in list) {
        final name = (c['name'] ?? '').toString().trim();
        if (name.isEmpty) continue;
        final sp = ct.parsePeriod(c['start_period']) ?? 1;
        final start = ct.periodStartMinutes(sp);
        if (start == null) continue;
        final when = DateTime(day.year, day.month, day.day, start ~/ 60, start % 60);
        if (!when.isAfter(now)) continue;
        if (when.isAfter(horizonEnd)) continue;
        final loc = (c['location'] ?? c['room'] ?? '').toString().trim();
        candidates.add(
          _UpcomingCandidate(
            when: when,
            item: HomeScheduleItem(
              kind: HomeScheduleKind.course,
              id: (c['id'] ?? name).toString(),
              title: name,
              timeLabel: _upcomingTimeLabel(when, now, nowMinute: start),
              meta: loc.isEmpty ? null : loc,
              tap: HomeTap.schedulePage,
            ),
          ),
        );
      }
    }
  }

  for (var i = 0; i < todos.length; i++) {
    final t = todos[i];
    if (_isDoneFlag(t['is_completed']) || _isDoneFlag(t['status'])) continue;
    final title = (t['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final due = _parseDate(t['due_date']);
    if (due == null) continue;
    final time = _parseTimeOfDay(t['due_time']);
    final when = DateTime(due.year, due.month, due.day, time == null ? 9 : time ~/ 60, time == null ? 0 : time % 60);
    final diffDays = _daysBetween(now, due);
    if (diffDays < 0 || diffDays > 2) continue;
    if (diffDays == 0) continue; // 今天的已在今日安排 / 提醒里
    if (when.isAfter(horizonEnd)) continue;
    candidates.add(
      _UpcomingCandidate(
        when: when,
        item: HomeScheduleItem(
          kind: HomeScheduleKind.todo,
          id: (t['id'] ?? 'todo-$i').toString(),
          title: title,
          timeLabel: _upcomingTimeLabel(when, now, nowMinute: time),
          meta: '待办到期',
          tap: HomeTap.actionPage,
        ),
      ),
    );
  }

  for (var i = 0; i < homework.length; i++) {
    final h = homework[i];
    if (_isHomeworkDone(h)) continue;
    final title = (h['title'] ?? h['name'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final due = _parseDate(h['due_date'] ?? h['deadline'] ?? h['due_at']);
    if (due == null) continue;
    final when = DateTime(due.year, due.month, due.day, 23, 59);
    if (!when.isAfter(now) || when.isAfter(horizonEnd)) continue;
    if (_daysBetween(now, due) == 0) continue;
    candidates.add(
      _UpcomingCandidate(
        when: when,
        item: HomeScheduleItem(
          kind: HomeScheduleKind.homework,
          id: (h['id'] ?? 'hw-$i').toString(),
          title: title,
          timeLabel: _upcomingTimeLabel(when, now, nowMinute: null, deadline: true),
          meta: '作业截止',
          tap: HomeTap.homeworkPage,
        ),
      ),
    );
  }

  for (var i = 0; i < exams.length; i++) {
    final e = exams[i];
    final title = (e['name'] ?? e['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final d = _parseDate(e['exam_date'] ?? e['date']);
    if (d == null) continue;
    final start = _parseTimeOfDay(e['start_time'] ?? e['time']);
    final when = DateTime(d.year, d.month, d.day, start == null ? 9 : start ~/ 60, start == null ? 0 : start % 60);
    if (!when.isAfter(now) || when.isAfter(horizonEnd)) continue;
    if (_daysBetween(now, d) == 0) continue;
    candidates.add(
      _UpcomingCandidate(
        when: when,
        item: HomeScheduleItem(
          kind: HomeScheduleKind.exam,
          id: (e['id'] ?? 'exam-$i').toString(),
          title: title,
          timeLabel: _upcomingTimeLabel(when, now, nowMinute: start),
          meta: '考试',
          tap: HomeTap.schedulePage,
        ),
      ),
    );
  }

  if (candidates.isEmpty) return null;
  candidates.sort((a, b) => a.when.compareTo(b.when));
  return candidates.first.item;
}

class _UpcomingCandidate {
  final DateTime when;
  final HomeScheduleItem item;
  const _UpcomingCandidate({required this.when, required this.item});
}

String _upcomingTimeLabel(
  DateTime when,
  DateTime now, {
  int? nowMinute,
  bool deadline = false,
}) {
  final diff = _daysBetween(now, when);
  final dayLabel = diff <= 0 ? '今天' : (diff == 1 ? '明天' : '后天');
  if (deadline) return '$dayLabel截止';
  if (nowMinute != null) {
    if (diff == 0) return _minuteLabel(nowMinute);
    if (diff == 1) return '明天 ${_minuteLabel(nowMinute)}';
    return '$dayLabel ${_minuteLabel(nowMinute)}';
  }
  return dayLabel;
}

// ---------------------------------------------------------------------------
// 生活提醒（去重、按场景加权、敏感信息不直接展示）
// ---------------------------------------------------------------------------

enum HomeReminderKind { todo, homework, handoff, package, subscription }

class HomeReminder {
  final HomeReminderKind kind;
  final String id;
  final String tag;
  final String title;
  final String subtitle;
  final bool urgent;
  final int priority;
  final HomeTap tap;

  const HomeReminder({
    required this.kind,
    required this.id,
    required this.tag,
    required this.title,
    required this.subtitle,
    required this.tap,
    this.urgent = false,
    this.priority = 100,
  });

  String get dedupeKey => '${kind.name}:$id';
}

int _sceneReminderBoost(HomeScene scene, HomeReminderKind kind) {
  switch (scene) {
    case HomeScene.student:
      return kind == HomeReminderKind.homework ? 10 : 0;
    case HomeScene.work:
      return kind == HomeReminderKind.todo ? 4 : 0;
    case HomeScene.shift:
      return kind == HomeReminderKind.todo ? 4 : 0;
    case HomeScene.family:
      if (kind == HomeReminderKind.handoff) return 12;
      if (kind == HomeReminderKind.package) return 6;
      return 0;
    case HomeScene.personal:
    case HomeScene.elder:
      if (kind == HomeReminderKind.package) return 5;
      if (kind == HomeReminderKind.subscription) return 4;
      return 0;
  }
}

/// 生活提醒候选：取件（数量，不显示取件码）、未展示的到期待办、作业截止、
/// 待接手交接、即将续费的订阅。与今日安排中已展示的条目按 kind:id 去重。
List<HomeReminder> buildHomeReminders({
  required String? sceneMode,
  required DateTime now,
  required List<Map<String, dynamic>> todos,
  required Set<String> shownScheduleKeys,
  required List<Map<String, dynamic>> packages,
  required List<Map<String, dynamic>> homework,
  required List<Map<String, dynamic>> handoffs,
  required List<Map<String, dynamic>> subscriptions,
  String? myMemberId,
  int max = 8,
}) {
  final scene = resolveHomeScene(sceneMode);
  final out = <HomeReminder>[];

  // 取件：只显示件数，取件码默认收起在弹层里。
  final pickup = packages.where((p) {
    final s = (p['status'] ?? '').toString().trim().toLowerCase();
    return s != 'delivered' && s != 'picked_up' && s != 'completed' &&
        s != 'cancelled' && s != 'canceled';
  }).length;
  if (pickup > 0) {
    out.add(
      HomeReminder(
        kind: HomeReminderKind.package,
        id: 'packages',
        tag: '取件',
        title: '待取件 $pickup 件',
        subtitle: '取件码已收起，点开查看',
        priority: 40 - _sceneReminderBoost(scene, HomeReminderKind.package),
        tap: HomeTap.pickupSheet,
      ),
    );
  }

  // 未展示过的到期 / 逾期 / 明天到期待办。
  for (var i = 0; i < todos.length; i++) {
    final t = todos[i];
    if (_isDoneFlag(t['is_completed']) || _isDoneFlag(t['status'])) continue;
    final id = (t['id'] ?? 'todo-$i').toString();
    final title = (t['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    if (shownScheduleKeys.contains('todo:$id')) continue;
    final due = _parseDate(t['due_date']);
    if (due == null) continue;
    final diff = _daysBetween(now, due);
    if (diff > 1) continue;
    final int base;
    if (diff < 0) {
      base = 5;
    } else if (diff == 0) {
      base = 15;
    } else {
      base = 25;
    }
    out.add(
      HomeReminder(
        kind: HomeReminderKind.todo,
        id: id,
        tag: '待办',
        title: title,
        subtitle: dueDayLabel(due, now),
        urgent: diff <= 0,
        priority: base - _sceneReminderBoost(scene, HomeReminderKind.todo),
        tap: HomeTap.actionPage,
      ),
    );
  }

  // 作业：已逾期或 3 天内截止，且未在今日安排里展示过。
  for (var i = 0; i < homework.length; i++) {
    final h = homework[i];
    if (_isHomeworkDone(h)) continue;
    final id = (h['id'] ?? 'hw-$i').toString();
    final title = (h['title'] ?? h['name'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    if (shownScheduleKeys.contains('homework:$id')) continue;
    final due = _parseDate(h['due_date'] ?? h['deadline'] ?? h['due_at']);
    if (due == null) continue;
    final diff = _daysBetween(now, due);
    if (diff > 3) continue;
    final int base;
    if (diff < 0) {
      base = 3;
    } else if (diff == 0) {
      base = 12;
    } else {
      base = 20 + diff * 2;
    }
    out.add(
      HomeReminder(
        kind: HomeReminderKind.homework,
        id: id,
        tag: '作业',
        title: title,
        subtitle: diff < 0 ? '已逾期 ${-diff} 天' : (diff == 0 ? '今天截止' : '$diff 天后截止'),
        urgent: diff <= 0,
        priority: base - _sceneReminderBoost(scene, HomeReminderKind.homework),
        tap: HomeTap.homeworkPage,
      ),
    );
  }

  // 交接：待接手 / 进行中，优先指派给我的；没有我的 id 时仍列出但文案不带姓名。
  final me = (myMemberId ?? '').trim();
  for (var i = 0; i < handoffs.length; i++) {
    final h = handoffs[i];
    final status = (h['status'] ?? 'pending').toString().trim().toLowerCase();
    if (status == 'done' || status == 'completed' || status == 'cancelled' ||
        status == 'canceled' || status == 'accepted' || status == 'rejected') {
      continue;
    }
    final to = (h['to_member_id'] ?? h['assignee_id'] ?? h['to_owner_id'] ?? '')
        .toString()
        .trim();
    if (me.isNotEmpty && to.isNotEmpty && to != me) continue;
    final title = (h['title'] ?? h['task_title'] ?? h['content'] ?? '')
        .toString()
        .trim();
    if (title.isEmpty) continue;
    final from = (h['from_name'] ?? h['from_member_id'] ?? '').toString().trim();
    out.add(
      HomeReminder(
        kind: HomeReminderKind.handoff,
        id: (h['id'] ?? 'handoff-$i').toString(),
        tag: '交接',
        title: title,
        subtitle: from.isEmpty ? '待接手' : '$from 交来 · 待接手',
        urgent: status == 'pending',
        priority: 18 - _sceneReminderBoost(scene, HomeReminderKind.handoff),
        tap: HomeTap.handoffsPage,
      ),
    );
  }

  // 订阅：3 天内自动续费；金额不在首页直接展示（敏感金额折叠）。
  for (var i = 0; i < subscriptions.length; i++) {
    final sub = subscriptions[i];
    final name = (sub['name'] ?? '').toString().trim();
    if (name.isEmpty) continue;
    final next = _parseDate(sub['next_billing_date']);
    if (next == null) continue;
    final diff = _daysBetween(now, next);
    if (diff < 0 || diff > 3) continue;
    final amount = (sub['amount'] as num?)?.toDouble();
    out.add(
      HomeReminder(
        kind: HomeReminderKind.subscription,
        id: (sub['id'] ?? 'sub-$i').toString(),
        tag: '续费',
        title: name,
        subtitle:
            '${switch (diff) {
              0 => '今天',
              1 => '明天',
              2 => '后天',
              _ => '$diff 天后',
            }}自动续费${amount == null ? '' : ' · 金额点开查看'}',
        // 只有今天/逾期才标紧急；明天到期保持普通提醒（避免「明天续费」被误报成紧急）。
        urgent: diff <= 0,
        priority: 28 - _sceneReminderBoost(scene, HomeReminderKind.subscription),
        tap: HomeTap.assetsPage,
      ),
    );
  }

  out.sort((a, b) {
    final p = a.priority.compareTo(b.priority);
    if (p != 0) return p;
    return a.id.compareTo(b.id);
  });
  if (max <= 0) return const <HomeReminder>[];
  return out.take(max).toList(growable: false);
}

// ---------------------------------------------------------------------------
// 家庭动态（聊天摘要 + 最近的家庭事项，各占一行）
// ---------------------------------------------------------------------------

enum HomeFamilyKind { chat, handoff, shopping, photo, trip }

class HomeFamilyItem {
  final HomeFamilyKind kind;
  final String id;
  final String tag;
  final String title;
  final String subtitle;
  final String? ownerId;
  final DateTime? time;
  final bool pending;
  final HomeTap tap;

  const HomeFamilyItem({
    required this.kind,
    required this.id,
    required this.tag,
    required this.title,
    required this.subtitle,
    required this.tap,
    this.ownerId,
    this.time,
    this.pending = false,
  });
}

class _FamilyCandidate {
  final DateTime when;
  final int seq;
  final HomeFamilyItem item;
  const _FamilyCandidate(this.when, this.seq, this.item);
}

/// 相对时间：今天 HH:mm / 昨天 HH:mm / M月D日。
String homeRelativeTime(DateTime? time, DateTime now) {
  if (time == null) return '';
  final local = time.isUtc ? time.toLocal() : time;
  final diff = _daysBetween(local, now);
  if (diff == 0) return _hhmm(local);
  if (diff == 1) return '昨天 ${_hhmm(local)}';
  if (local.year == now.year) return '${local.month}月${local.day}日';
  return '${local.year}/${local.month}/${local.day}';
}

String _clipText(String s, [int max = 60]) {
  final cleaned = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (cleaned.length <= max) return cleaned;
  return '${cleaned.substring(0, max)}…';
}

/// 家庭动态最多两条：
///  1) 最新一条家庭聊天摘要（跳过本机未确认消息与空消息）；
///  2) 最近的家庭事项（交接 / 购物 / 相册 / 足迹），按时间取最新；
/// 聊天为空时用事项补齐；全部为空返回空列表（页面隐藏该卡片）。
List<HomeFamilyItem> buildHomeFamilyFeed({
  required DateTime now,
  required List<Map<String, dynamic>> messages,
  required List<Map<String, dynamic>> handoffs,
  required List<Map<String, dynamic>> shopping,
  required List<Map<String, dynamic>> familyPhotos,
  required List<Map<String, dynamic>> tripMemories,
  int max = 2,
}) {
  final items = <HomeFamilyItem>[];
  final seenIds = <String>{};

  // 1) 最新聊天摘要。
  Map<String, dynamic>? latestChat;
  for (final m in messages.reversed) {
    if (m['_local_pending'] == true) continue;
    final content = (m['content'] ?? '').toString().trim();
    final image = (m['image_url'] ?? '').toString().trim();
    if (content.isEmpty && image.isEmpty) continue;
    latestChat = m;
    break;
  }
  if (latestChat != null) {
    final author = (latestChat['author_name'] ?? '').toString().trim();
    final content = (latestChat['content'] ?? '').toString().trim();
    final image = (latestChat['image_url'] ?? '').toString().trim();
    final body = content.isEmpty ? '[图片]' : content;
    final owner = (latestChat['owner_id'] ?? '').toString().trim();
    final time = _parseDate(latestChat['created_at']);
    items.add(
      HomeFamilyItem(
        kind: HomeFamilyKind.chat,
        id: 'chat:${latestChat['id'] ?? 'latest'}',
        tag: '家庭',
        title: _clipText(author.isEmpty ? body : '$author：$body'),
        subtitle: content.isEmpty && image.isNotEmpty ? '图片' : '家庭群',
        ownerId: owner.isEmpty ? null : owner,
        time: time,
        tap: HomeTap.familyChat,
      ),
    );
    seenIds.add('chat:${items.last.id}');
  }

  if (items.length >= max) return items;

  // 2) 最近的家庭事项候选。
  final candidates = <_FamilyCandidate>[];
  var seq = 0;

  DateTime timeOf(Map<String, dynamic> row, List<String> keys) {
    for (final k in keys) {
      final d = _parseDate(row[k]);
      if (d != null) return d;
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  for (final h in handoffs) {
    final title = (h['title'] ?? h['task_title'] ?? h['content'] ?? '')
        .toString()
        .trim();
    if (title.isEmpty) continue;
    final status = (h['status'] ?? 'pending').toString().trim().toLowerCase();
    final statusLabel = switch (status) {
      'done' || 'completed' => '已完成',
      'accepted' || 'in_progress' || 'doing' => '进行中',
      'cancelled' || 'canceled' => '已取消',
      _ => '待接手',
    };
    final time = timeOf(h, const ['updated_at', 'created_at']);
    candidates.add(
      _FamilyCandidate(
        time,
        seq++,
        HomeFamilyItem(
          kind: HomeFamilyKind.handoff,
          id: (h['id'] ?? 'handoff-$seq').toString(),
          tag: '交接',
          title: _clipText('$title · $statusLabel'),
          subtitle: '家庭交接',
          time: time,
          tap: HomeTap.handoffsPage,
        ),
      ),
    );
  }

  for (final s in shopping) {
    if (_isDoneFlag(s['is_done']) || _isDoneFlag(s['status'])) continue;
    final title = (s['title'] ?? s['name'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final qty = (s['qty'] ?? '').toString().trim();
    final claimed = (s['claimed_by'] ?? '').toString().trim();
    final time = timeOf(s, const ['updated_at', 'created_at']);
    candidates.add(
      _FamilyCandidate(
        time,
        seq++,
        HomeFamilyItem(
          kind: HomeFamilyKind.shopping,
          id: (s['id'] ?? 'shopping-$seq').toString(),
          tag: '购物',
          title: _clipText('$title${qty.isEmpty ? '' : ' × $qty'}'),
          subtitle: claimed.isEmpty ? '待认领' : '已认领',
          time: time,
          tap: HomeTap.familyHub,
        ),
      ),
    );
  }

  for (final p in familyPhotos) {
    final caption = (p['caption'] ?? p['title'] ?? p['name'] ?? '')
        .toString()
        .trim();
    final time = timeOf(p, const ['taken_at', 'created_at', 'updated_at']);
    candidates.add(
      _FamilyCandidate(
        time,
        seq++,
        HomeFamilyItem(
          kind: HomeFamilyKind.photo,
          id: (p['id'] ?? 'photo-$seq').toString(),
          tag: '相册',
          title: _clipText(caption.isEmpty ? '家人分享了新照片' : caption),
          subtitle: '家庭相册',
          time: time,
          tap: HomeTap.familyAlbum,
        ),
      ),
    );
  }

  for (final m in tripMemories) {
    final title = (m['title'] ?? m['caption'] ?? m['note'] ?? m['place_name'] ??
            m['place'] ?? '')
        .toString()
        .trim();
    if (title.isEmpty) continue;
    final time = timeOf(m, const ['updated_at', 'created_at', 'trip_date']);
    candidates.add(
      _FamilyCandidate(
        time,
        seq++,
        HomeFamilyItem(
          kind: HomeFamilyKind.trip,
          id: (m['id'] ?? 'trip-$seq').toString(),
          tag: '足迹',
          title: _clipText(title),
          subtitle: '旅行记忆',
          time: time,
          tap: HomeTap.travelPage,
        ),
      ),
    );
  }

  // 时间新的在前；同一时间的按数据出现顺序靠后的优先。
  candidates.sort((a, b) {
    final t = b.when.compareTo(a.when);
    if (t != 0) return t;
    return b.seq.compareTo(a.seq);
  });

  for (final c in candidates) {
    if (items.length >= max) break;
    final key = '${c.item.kind.name}:${c.item.id}';
    if (!seenIds.add(key)) continue;
    items.add(c.item);
  }
  return items;
}

// ---------------------------------------------------------------------------
// 汇总数据（由 AppState 派生，供 HomeView 一次构建）
// ---------------------------------------------------------------------------

/// 容错读取 AppState / fake 上的 List<Map> 字段：字段缺失（如旧测试 fake）时返回空列表。
List<Map<String, dynamic>> _safeMaps(dynamic state, String field) {
  try {
    final raw = switch (field) {
      'trips' => state.trips as List?,
      'medications' => state.medications as List?,
      'metrics' => state.metrics as List?,
      'packages' => state.packages as List?,
      _ => null,
    };
    if (raw == null) return const <Map<String, dynamic>>[];
    return raw.whereType<Map>().map(Map<String, dynamic>.from).toList(growable: false);
  } catch (_) {
    return const <Map<String, dynamic>>[];
  }
}

bool _isPackagePending(Map<String, dynamic> p) {
  final s = (p['status'] ?? '').toString().trim().toLowerCase();
  return s != 'delivered' &&
      s != 'picked_up' &&
      s != 'completed' &&
      s != 'cancelled' &&
      s != 'canceled';
}

class HomeDashboardData {
  final HomeDashboardPrefs prefs;
  final List<HomeMetric> metrics;
  final List<HomeScheduleItem> schedule;
  final HomeScheduleItem? nextUp;
  final List<HomeReminder> reminders;
  final List<HomeFamilyItem> family;
  final List<HomeQuickAction> quickActions;
  final int pendingOutbox;
  final int failedOutbox;
  final bool hasBudget;

  // ---- v1.8 Hero 主卡数据（可选，默认 0，旧的 const 构造调用方不受影响） ----
  final double todaySpend;
  final double monthSpent;
  final double monthBudget;
  final int pendingCount;

  /// 待核对交易的金额合计（仅 expense、当前成员；用于 M/L 预算卡副文案）。
  final double pendingAmount;

  // ---- v1.9 模块卡片数据（可选，默认 0，旧调用方不受影响） ----
  final int tripCount;
  final int footprintProvinces;
  final int footprintCities;
  final int footprintTotalProvinces;
  final int packageCount;
  final String packageLatestCarrier;
  final int medicationCount;
  final int healthMetricCount;
  final String healthSleepText;

  const HomeDashboardData({
    required this.prefs,
    required this.metrics,
    required this.schedule,
    required this.nextUp,
    required this.reminders,
    required this.family,
    required this.quickActions,
    required this.pendingOutbox,
    required this.failedOutbox,
    required this.hasBudget,
    this.todaySpend = 0,
    this.monthSpent = 0,
    this.monthBudget = 0,
    this.pendingCount = 0,
    this.pendingAmount = 0,
    this.tripCount = 0,
    this.footprintProvinces = 0,
    this.footprintCities = 0,
    this.footprintTotalProvinces = 34,
    this.packageCount = 0,
    this.packageLatestCarrier = '',
    this.medicationCount = 0,
    this.healthMetricCount = 0,
    this.healthSleepText = '',
  });

  /// 足迹点亮比例（0..1），供足迹缩略卡进度条使用。
  double get footprintRatio {
    if (footprintTotalProvinces <= 0) return 0;
    return (footprintProvinces / footprintTotalProvinces).clamp(0.0, 1.0);
  }

  /// 本月预算剩余（未设预算时可能为负，仅 [hasBudget] 为 true 时有意义）。
  double get budgetRemaining => monthBudget - monthSpent;

  /// 是否已超支（仅设了预算时可能为 true）。
  bool get budgetOver => hasBudget && monthBudget > 0 && monthSpent > monthBudget;

  /// 预算使用比例，已钳制在 0..1，供 Hero 进度条 [FractionallySizedBox.widthFactor] 使用；
  /// 未设预算时为 0。
  double get budgetUsedRatio {
    if (!hasBudget || !monthBudget.isFinite || monthBudget <= 0) return 0;
    final spent = monthSpent.isFinite ? monthSpent : 0.0;
    return (spent / monthBudget).clamp(0.0, 1.0).toDouble();
  }

  /// 预算已用百分比（文本展示，未设预算为 0；超支时可超过 100）。
  int get budgetUsedPercent {
    if (!hasBudget || !monthBudget.isFinite || monthBudget <= 0) return 0;
    final spent = monthSpent.isFinite ? monthSpent : 0.0;
    final pct = spent / monthBudget * 100;
    if (!pct.isFinite) return 0;
    return pct < 0 ? 0 : pct.round();
  }

  /// 当前可展示的卡片集合：
  ///  - 常驻（默认预设）：日期 / 天气 / 预算 / 油价 / 问 AI / 今日安排 / 快捷动作 / 简报；
  ///  - 按需（requiresData）：需要留意 / 家庭动态 / 足迹 / 快递 / 健康，有数据才加入。
  /// 按需卡片默认不进入预设 order，用户可在模块管理里添加后再展示。
  Set<HomeCard> get presentCards => <HomeCard>{
    HomeCard.date,
    HomeCard.weather,
    HomeCard.metrics,
    HomeCard.oil,
    HomeCard.ai,
    HomeCard.today,
    HomeCard.quick,
    HomeCard.briefing,
    if (reminders.isNotEmpty || pendingCount > 0) HomeCard.reminders,
    if (family.isNotEmpty) HomeCard.family,
    if (tripCount > 0) HomeCard.footprint,
    if (packageCount > 0) HomeCard.package,
    if (medicationCount > 0 || healthMetricCount > 0) HomeCard.health,
  };

  factory HomeDashboardData.fromState(
    dynamic state, {
    DateTime? now,
    Set<String> holidays = const <String>{},
    String? localMemberId,
  }) {
    final n = now ?? DateTime.now();
    final today = _dayOf(n);
    final myId = state.currentMember?['id']?.toString().trim() ?? localMemberId;
    final hasMember = myId != null && myId.isNotEmpty;

    // ---- 交易 / 指标 ----
    final pendingList = <Map<String, dynamic>>[];
    var todaySpend = 0.0;
    for (final t in (state.transactions as List).cast<Map<String, dynamic>>()) {
      if (t['deleted_at'] != null || t['is_deleted'] == true) continue;
      final owner = (t['owner_id'] ?? '').toString().trim();
      final mine = hasMember ? owner == myId : owner.isEmpty;
      if (!mine) continue;
      final status = (t['confirm_status'] ?? 'confirmed').toString().trim();
      final type = (t['type'] ?? 'expense').toString().trim();
      final amount = (t['amount'] as num?)?.toDouble() ?? 0.0;
      if (status == 'pending') pendingList.add(t);
      if (status == 'confirmed' && type == 'expense' && amount > 0) {
        final occurred = _parseDate(t['occurred_at'] ?? t['occurred_date']);
        if (occurred != null && _daysBetween(occurred, today) == 0) {
          todaySpend += amount;
        }
      }
    }

    final monthKey =
        '${n.year.toString().padLeft(4, '0')}-${n.month.toString().padLeft(2, '0')}';
    final budgetRows = (state.budgets as List)
        .cast<Map<String, dynamic>>()
        .where((b) => (b['month'] ?? '').toString() == monthKey)
        .toList();
    final totalBudgetRows = budgetRows
        .where((b) => (b['category'] ?? '').toString() == '总预算')
        .toList();
    double monthBudget = 0;
    if (totalBudgetRows.isNotEmpty) {
      monthBudget = (totalBudgetRows.first['amount'] as num?)?.toDouble() ?? 0;
    } else {
      for (final b in budgetRows) {
        monthBudget += (b['amount'] as num?)?.toDouble() ?? 0;
      }
    }
    final hasBudget = monthBudget > 0;
    var monthSpent = 0.0;
    for (final t in (state.transactions as List).cast<Map<String, dynamic>>()) {
      if (t['deleted_at'] != null || t['is_deleted'] == true) continue;
      final owner = (t['owner_id'] ?? '').toString().trim();
      final mine = hasMember ? owner == myId : owner.isEmpty;
      if (!mine) continue;
      final status = (t['confirm_status'] ?? 'confirmed').toString().trim();
      final type = (t['type'] ?? 'expense').toString().trim();
      if (status != 'confirmed' || type != 'expense') continue;
      final occurred = _parseDate(t['occurred_at'] ?? t['occurred_date']);
      if (occurred != null &&
          occurred.year == n.year &&
          occurred.month == n.month) {
        monthSpent += (t['amount'] as num?)?.toDouble() ?? 0.0;
      }
    }

    var pendingAmount = 0.0;
    for (final t in pendingList) {
      // 未删除 + 待核对 + 当前成员的支出才算待核对金额。
      if (t['deleted_at'] != null || t['is_deleted'] == true) continue;
      final type = (t['type'] ?? 'expense').toString().trim();
      final amount = (t['amount'] as num?)?.toDouble() ?? 0.0;
      if (type == 'expense' && amount.isFinite && amount > 0) {
        pendingAmount += amount;
      }
    }
    final metrics = buildHomeMetrics(
      todaySpend: todaySpend,
      pendingCount: pendingList.length,
      monthSpent: monthSpent,
      monthBudget: monthBudget,
      hasBudget: hasBudget,
    );

    // ---- 课程 / 安排 ----
    final courses = (state.courses as List).cast<Map<String, dynamic>>();
    final todos = (state.todos as List).cast<Map<String, dynamic>>();
    final exams = (state.exams as List).cast<Map<String, dynamic>>();
    final homework = (state.homework as List).cast<Map<String, dynamic>>();
    final allCoursesForDay = ct.coursesForDay(
      now: n,
      courses: homeOwnCourses(courses, hasMember ? myId : null),
      termStartDate: state.termStartDate?.toString() ?? '',
      holidays: holidays,
    );
    final ownCourses = homeOwnCourses(courses, hasMember ? myId : null);
    final schedule = buildHomeSchedule(
      sceneMode: state.sceneMode?.toString(),
      coursesToday: allCoursesForDay,
      todos: todos,
      exams: exams,
      homework: homework,
      now: n,
      max: 3,
    );
    HomeScheduleItem? nextUp;
    if (schedule.isEmpty) {
      nextUp = buildHomeNext48h(
        sceneMode: state.sceneMode?.toString(),
        ownCourses: ownCourses,
        termStartDate: state.termStartDate?.toString() ?? '',
        holidays: holidays,
        todos: todos,
        exams: exams,
        homework: homework,
        now: n,
      );
    }

    // ---- 生活提醒 ----
    final packages = _safeMaps(state, 'packages');
    final handoffs = (state.taskHandoffs as List).cast<Map<String, dynamic>>();
    final subscriptions =
        (state.subscriptions as List).cast<Map<String, dynamic>>();
    final shownKeys = schedule.map((e) => e.dedupeKey).toSet();
    final reminders = buildHomeReminders(
      sceneMode: state.sceneMode?.toString(),
      now: n,
      todos: todos,
      shownScheduleKeys: shownKeys,
      packages: packages,
      homework: homework,
      handoffs: handoffs,
      subscriptions: subscriptions,
      myMemberId: hasMember ? myId : null,
      max: 8,
    );

    // ---- 家庭动态 ----
    final messages = (state.messages as List).cast<Map<String, dynamic>>();
    final shopping = (state.shopping as List).cast<Map<String, dynamic>>();
    final photos =
        (state.familyPhotos as List).cast<Map<String, dynamic>>();
    final memories =
        (state.tripMemories as List).cast<Map<String, dynamic>>();
    var prefs = HomeDashboardPrefs.fromMemberSettings(
      state.memberSettings as Map<String, dynamic>?,
    );
    // 场景预设：仅当 home_json 为空（从未保存过首页偏好）时按当前场景套用预设；
    // 已有 home_json（哪怕只保存过一次）保持用户配置不变。
    final rawHome = (state.memberSettings as Map<String, dynamic>?)?['home_json'];
    final homeEmpty = rawHome == null ||
        (rawHome is String && rawHome.trim().isEmpty) ||
        (rawHome is Map && rawHome.isEmpty);
    final sceneRaw = state.sceneMode?.toString();
    if (homeEmpty && sceneRaw != null && sceneRaw.trim().isNotEmpty) {
      prefs = prefs.applyPreset(HomePreset.forScene(sceneRaw));
    }
    final family = prefs.showFamilyOnHome
        ? buildHomeFamilyFeed(
            now: n,
            messages: messages,
            handoffs: handoffs,
            shopping: shopping,
            familyPhotos: photos,
            tripMemories: memories,
            max: 2,
          )
        : const <HomeFamilyItem>[];

    // ---- v1.9 模块数据：足迹 / 快递 / 健康 ----
    final trips = _safeMaps(state, 'trips');
    final medications = _safeMaps(state, 'medications');
    final healthMetrics = _safeMaps(state, 'metrics');
    FootprintSummary? footprint;
    if (trips.isNotEmpty) {
      try {
        final known = ChinaRegionTree.instance.provinces
            .map((p) => regionShortName(p.name))
            .toList(growable: false);
        footprint = summarizeTrips(trips, known);
      } catch (_) {
        footprint = null;
      }
    }
    final pendingPackages = packages.where(_isPackagePending).toList();
    var latestCarrier = '';
    if (pendingPackages.isNotEmpty) {
      final last = pendingPackages.last;
      latestCarrier =
          (last['carrier'] ?? last['company'] ?? last['courier'] ?? '')
              .toString()
              .trim();
    }
    var sleepText = '';
    for (final m in healthMetrics.reversed) {
      final raw = m['sleep_duration_min'] ?? m['sleep_minutes'] ?? m['sleep'];
      final mins = raw is num ? raw.round() : int.tryParse((raw ?? '').toString());
      if (mins != null && mins > 0) {
        sleepText = mins >= 60
            ? '睡眠 ${mins ~/ 60}h${mins % 60 == 0 ? '' : '${mins % 60}m'}'
            : '睡眠 ${mins}m';
        break;
      }
    }

    return HomeDashboardData(
      prefs: prefs,
      metrics: metrics,
      schedule: schedule,
      nextUp: nextUp,
      reminders: reminders,
      family: family,
      quickActions: homeSceneQuickActions(state.sceneMode?.toString()),
      pendingOutbox: (state.pendingOutboxCount as int?) ?? 0,
      failedOutbox: (state.failedOutboxCount as int?) ?? 0,
      hasBudget: hasBudget,
      todaySpend: todaySpend,
      monthSpent: monthSpent,
      monthBudget: monthBudget,
      pendingCount: pendingList.length,
      pendingAmount: pendingAmount,
      tripCount: trips.length,
      footprintProvinces: footprint?.litProvinceCount ?? 0,
      footprintCities: footprint?.cityCount ?? 0,
      footprintTotalProvinces: footprint?.totalProvinces ?? 34,
      packageCount: pendingPackages.length,
      packageLatestCarrier: latestCarrier,
      medicationCount: medications.length,
      healthMetricCount: healthMetrics.length,
      healthSleepText: sleepText,
    );
  }
}
