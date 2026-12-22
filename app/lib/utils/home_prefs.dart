// v1.7 P1.2 分人首页偏好纯模型（不依赖 Flutter / AppState，便于单测与复用）。
//
// 存储位置：`memberSettings['home_json']`（JSON 字符串，服务端只存不解释）。
// 解析全程容错：null、坏 JSON、字段类型不对、未知字段一律回退默认值，绝不抛异常。

import 'dart:convert';

import 'home_card_display.dart';

/// v2.3 H11：首页偏好保存状态（首页/两处编辑器共用同一状态源 AppState.homePrefsSavePhase）。
enum HomePrefsSavePhase {
  /// 尚未保存过。
  idle,

  /// 已写入本机，正在等待远端确认。
  localSaved,

  /// 远端保存失败/离线：本机保留最新值，等待重试同步。
  pending,

  /// 远端已确认（或未配置服务器、只在本机使用）。
  synced,
}

extension HomePrefsSavePhaseLabel on HomePrefsSavePhase {
  /// 用户可读状态文案：区分「本机已保存 / 待同步 / 已同步」。
  String get label {
    switch (this) {
      case HomePrefsSavePhase.idle:
        return '';
      case HomePrefsSavePhase.localSaved:
        return '本机已保存';
      case HomePrefsSavePhase.pending:
        return '本机已保存 · 待同步';
      case HomePrefsSavePhase.synced:
        return '已同步';
    }
  }
}

/// 首页卡片默认顺序与中文名称（与 home-app 约定一致的卡片 id）。
/// quick（快捷动作）始终保留在首页，是否允许隐藏由首页侧决定。
const List<String> kHomeCardOrder = <String>[
  'date',
  'metrics',
  'today',
  'quick',
  'reminders',
  'family',
  'briefing',
];

/// 卡片 id → 中文名称。
const Map<String, String> kHomeCardLabels = <String, String>{
  'date': '日期与天气',
  'metrics': '核心指标',
  'today': '今日安排',
  'quick': '快捷动作',
  'reminders': '生活提醒',
  'family': '家庭动态',
  'briefing': '简报与 AI',
};

/// 场景 key → 中文名称（与 AppState.sceneMode 兼容读取；旧 student/standard/elder 仍可用）。
const List<(String, String)> kHomeSceneOptions = <(String, String)>[
  ('student', '学习'),
  ('work', '工作'),
  ('shift', '轮班'),
  ('family', '家庭'),
  ('personal', '个人生活'),
];

/// 字号档位（与现有 profile_page 的 saveMemberSettings(nextFontScale:) 对齐）。
const List<(double, String)> kHomeFontOptions = <(double, String)>[
  (0.9, '小号'),
  (1.0, '标准'),
  (1.15, '大号'),
  (1.3, '特大'),
];

class HomePrefs {
  static const String densityCompact = 'compact';
  static const String densityComfortable = 'comfortable';

  /// 本周起始日：1=周一（默认），7=周日（与 DateTime.monday / DateTime.sunday 一致）。
  final int weekStartsOn;

  /// 卡片顺序（空列表 = 使用默认顺序 [kHomeCardOrder]）。
  final List<String> order;

  /// 隐藏的卡片 id。
  final Set<String> hidden;

  /// 固定/置顶的卡片 id。
  final Set<String> pinned;

  /// 首页密度：compact（默认，精简）| comfortable（舒适）。
  final String density;

  /// 分享我新建的内容（新建足迹默认家庭可见），默认 true。
  final bool shareNewTripsByDefault;

  /// 在我的首页显示家庭共享动态，默认 true。
  final bool showFamilyOnHome;

  /// 通知我（家庭动态提醒），默认 true。
  final bool notifyFamily;

  /// v1.9 每卡尺寸：cardId → 'S' | 'M' | 'L'（空 = 使用注册表默认尺寸）。
  final Map<String, String> sizes;

  /// v2.3 H8 按卡片 id 的展示偏好：只保存 `always`（始终显示），缺省 = 旧行为
  /// `auto`（有内容时显示）。由 [HomeCardDisplay] 统一解析/归一。
  final Map<String, String> display;

  /// 未知字段原样保留：保存时不会擦掉其它端/新版本写入的扩展字段。
  final Map<String, dynamic> extra;

  const HomePrefs({
    this.order = const <String>[],
    this.hidden = const <String>{},
    this.pinned = const <String>{},
    this.density = densityCompact,
    this.weekStartsOn = 1,
    this.shareNewTripsByDefault = true,
    this.showFamilyOnHome = true,
    this.notifyFamily = true,
    this.sizes = const <String, String>{},
    this.display = const <String, String>{},
    this.extra = const <String, dynamic>{},
  });

  static const Set<String> _knownKeys = <String>{
    'order',
    'hidden',
    'pinned',
    'density',
    'week_starts_on',
    'share_new_trips_by_default',
    'show_family_on_home',
    'show_family',
    'notify_family',
    'notify_family_activity',
    'sizes',
    'display',
  };

  /// 默认偏好：density compact、三项共享开关全部开启、周一起始、无隐藏/固定/自定义顺序。
  static const HomePrefs defaults = HomePrefs();

  bool get isComfortable => density == densityComfortable;
  bool get isCompact => !isComfortable;
  bool get startsOnSunday => weekStartsOn == DateTime.sunday;

  bool isHidden(String cardId) => hidden.contains(cardId);
  bool isPinned(String cardId) => pinned.contains(cardId);

  /// 该卡展示模式：`always`（始终显示）| `auto`（有内容时显示，旧配置缺省）。
  bool isAlwaysDisplayed(String cardId) =>
      HomeCardDisplay.isAlways(display, cardId);
  String displayModeOf(String cardId) =>
      HomeCardDisplay.modeOf(display, cardId);

  /// 生效的卡片顺序：先按 [order] 中出现的已知 id（去重），再按 [knownCardIds] 补齐剩余项。
  /// 不包含隐藏过滤——隐藏由调用方结合 [isHidden] 处理。
  List<String> effectiveOrder(List<String> knownCardIds) {
    final result = <String>[];
    final seen = <String>{};
    for (final id in order) {
      if (knownCardIds.contains(id) && seen.add(id)) result.add(id);
    }
    for (final id in knownCardIds) {
      if (seen.add(id)) result.add(id);
    }
    return result;
  }

  /// 某卡尺寸（容错：非法/缺失返回 fallback）。
  String sizeOf(String cardId, {String fallback = 'M'}) {
    final raw = sizes[cardId];
    final v = (raw ?? '').toString().trim().toUpperCase();
    if (v == 'S' || v == 'M' || v == 'L') return v;
    return fallback;
  }

  HomePrefs copyWith({
    List<String>? order,
    Set<String>? hidden,
    Set<String>? pinned,
    String? density,
    int? weekStartsOn,
    bool? shareNewTripsByDefault,
    bool? showFamilyOnHome,
    bool? notifyFamily,
    Map<String, String>? sizes,
    Map<String, String>? display,
    Map<String, dynamic>? extra,
  }) {
    return HomePrefs(
      order: order ?? this.order,
      hidden: hidden ?? this.hidden,
      pinned: pinned ?? this.pinned,
      density: density ?? this.density,
      weekStartsOn: weekStartsOn ?? this.weekStartsOn,
      shareNewTripsByDefault:
          shareNewTripsByDefault ?? this.shareNewTripsByDefault,
      showFamilyOnHome: showFamilyOnHome ?? this.showFamilyOnHome,
      notifyFamily: notifyFamily ?? this.notifyFamily,
      sizes: sizes ?? this.sizes,
      display: display ?? this.display,
      extra: extra ?? this.extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        ...extra,
        'order': List<String>.of(order),
        'hidden': hidden.toList()..sort(),
        'pinned': pinned.toList()..sort(),
        'density': density,
        'week_starts_on': weekStartsOn,
        'share_new_trips_by_default': shareNewTripsByDefault,
        'show_family_on_home': showFamilyOnHome,
        'notify_family': notifyFamily,
        // 仅在有自定义尺寸时写出：旧的默认偏好往返 JSON 键保持不变。
        if (sizes.isNotEmpty) 'sizes': Map<String, String>.of(sizes),
        // v2.3 H8：只写“始终显示”的卡片；全为自动时省略该键（旧 JSON 往返稳定）。
        if (display.isNotEmpty) 'display': HomeCardDisplay.toJson(display),
      };

  String toJsonString() => jsonEncode(toJson());

  /// 从任意 JSON 对象解码；字段缺失/类型非法回退到该项默认值，未知字段保留在 [extra]。
  factory HomePrefs.fromJson(Map<String, dynamic> json) {
    final densityRaw = json['density'];
    final weekRaw = json['week_starts_on'];
    final order = _parseStringList(json['order']);
    final hidden = _parseStringList(json['hidden']);
    final pinned = _parseStringList(json['pinned']);
    final extra = <String, dynamic>{
      for (final e in json.entries)
        if (!_knownKeys.contains(e.key)) e.key: e.value,
    };
    return HomePrefs(
      order: order,
      hidden: hidden.toSet(),
      pinned: pinned.toSet(),
      density: _parseDensity(densityRaw),
      weekStartsOn: _parseWeekStartsOn(weekRaw),
      shareNewTripsByDefault: _parseBool(
        json['share_new_trips_by_default'],
        fallback: true,
      ),
      showFamilyOnHome: _parseBool(
        json['show_family_on_home'] ?? json['show_family'],
        fallback: true,
      ),
      notifyFamily: _parseBool(
        json['notify_family'] ?? json['notify_family_activity'],
        fallback: true,
      ),
      sizes: _parseSizes(json['sizes']),
      display: HomeCardDisplay.parse(json['display']),
      extra: extra,
    );
  }

  static Map<String, String> _parseSizes(Object? raw) {
    dynamic v = raw;
    if (v is String) {
      final t = v.trim();
      if (t.isEmpty) return const <String, String>{};
      try {
        v = jsonDecode(t);
      } catch (_) {
        return const <String, String>{};
      }
    }
    if (v is! Map) return const <String, String>{};
    final out = <String, String>{};
    v.forEach((k, value) {
      final id = k.toString().trim();
      final s = (value ?? '').toString().trim().toUpperCase();
      if (id.isNotEmpty && (s == 'S' || s == 'M' || s == 'L')) out[id] = s;
    });
    return out;
  }

  /// 从 JSON 字符串解码；null / 空串 / 坏 JSON / 非对象一律返回 [defaults]。
  factory HomePrefs.fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return defaults;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return HomePrefs.fromJson(Map<String, dynamic>.from(decoded));
      }
      return defaults;
    } catch (_) {
      return defaults;
    }
  }

  /// 从 `AppState.memberSettings` 读取（`home_json` 可能是 JSON 字符串或已解析对象）。
  static HomePrefs fromState(Map<String, dynamic>? memberSettings) {
    if (memberSettings == null) return defaults;
    final raw = memberSettings['home_json'];
    if (raw == null) return defaults;
    if (raw is Map) {
      try {
        return HomePrefs.fromJson(Map<String, dynamic>.from(raw));
      } catch (_) {
        return defaults;
      }
    }
    return HomePrefs.fromJsonString(raw.toString());
  }

  // ---------------------------------------------------------------------------
  // 容错解析辅助
  // ---------------------------------------------------------------------------

  static bool _parseBool(Object? raw, {required bool fallback}) {
    if (raw == null) return fallback;
    if (raw is bool) return raw;
    if (raw is num) {
      if (raw == 0) return false;
      if (raw == 1) return true;
      return fallback;
    }
    if (raw is String) {
      final v = raw.trim().toLowerCase();
      if (const {'true', '1', 'yes', 'on', '开', '是'}.contains(v)) return true;
      if (const {'false', '0', 'no', 'off', '关', '否'}.contains(v)) {
        return false;
      }
    }
    return fallback;
  }

  static String _parseDensity(Object? raw) {
    if (raw is String) {
      final v = raw.trim().toLowerCase();
      if (const {'comfortable', 'comfort', '宽松', '舒适', '宽松模式'}
          .contains(v)) {
        return densityComfortable;
      }
      if (const {'compact', '精简', '紧凑', '精简模式'}.contains(v)) {
        return densityCompact;
      }
    }
    return densityCompact;
  }

  static int _parseWeekStartsOn(Object? raw) {
    if (raw is num) return raw.toInt() == 7 ? 7 : 1;
    if (raw is String) {
      final v = raw.trim().toLowerCase();
      if (const {'7', 'sun', 'sunday', '周日', '星期日', '星期天', '周日起'}
          .contains(v)) {
        return 7;
      }
    }
    return 1;
  }

  static List<String> _parseStringList(Object? raw) {
    final result = <String>[];
    void add(Object? item) {
      final s = (item ?? '').toString().trim();
      if (s.isNotEmpty && !result.contains(s)) result.add(s);
    }

    if (raw is List) {
      for (final item in raw) {
        add(item);
      }
    } else if (raw is String) {
      final text = raw.trim();
      if (text.isEmpty) return result;
      if (text.startsWith('[')) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is List) {
            for (final item in decoded) {
              add(item);
            }
          }
        } catch (_) {
          // 忽略坏值
        }
      } else {
        for (final part in text.split(RegExp(r'[,，\s]+'))) {
          add(part);
        }
      }
    }
    return result;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! HomePrefs) return false;
    return weekStartsOn == other.weekStartsOn &&
        density == other.density &&
        shareNewTripsByDefault == other.shareNewTripsByDefault &&
        showFamilyOnHome == other.showFamilyOnHome &&
        notifyFamily == other.notifyFamily &&
        _listEquals(order, other.order) &&
        _setEquals(hidden, other.hidden) &&
        _setEquals(pinned, other.pinned) &&
        _mapEquals(sizes, other.sizes) &&
        _mapEquals(display, other.display) &&
        _deepEquals(extra, other.extra);
  }

  @override
  int get hashCode => Object.hash(
        weekStartsOn,
        density,
        shareNewTripsByDefault,
        showFamilyOnHome,
        notifyFamily,
        Object.hashAll(order),
        Object.hashAllUnordered(hidden),
        Object.hashAllUnordered(pinned),
        Object.hashAllUnordered(
          sizes.entries.map((e) => '${e.key}=${e.value}'),
        ),
        Object.hashAllUnordered(
          display.entries.map((e) => '${e.key}=${e.value}'),
        ),
        Object.hashAllUnordered(
          extra.entries.map((e) => '${e.key}=${e.value}'),
        ),
      );

  static bool _mapEquals(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (a == b) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final k in a.keys) {
        if (!b.containsKey(k) || !_deepEquals(a[k], b[k])) return false;
      }
      return true;
    }
    return false;
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _setEquals(Set<String> a, Set<String> b) {
    if (a.length != b.length) return false;
    for (final v in a) {
      if (!b.contains(v)) return false;
    }
    return true;
  }

  @override
  String toString() => 'HomePrefs(order: $order, hidden: $hidden, '
      'pinned: $pinned, density: $density, weekStartsOn: $weekStartsOn, '
      'shareNewTripsByDefault: $shareNewTripsByDefault, '
      'showFamilyOnHome: $showFamilyOnHome, notifyFamily: $notifyFamily, '
      'sizes: $sizes, display: $display)';
}
