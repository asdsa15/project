// v1.9 首页「模块管理」页（取代 v1.7 的固定 7 卡上下移动编辑器）。
//
// 能力：
//  - 上半区「当前首页」：ReorderableListView 拖拽排序（Material 内置手柄）+ 每卡
//    S/M/L 尺寸切换 + 显示/隐藏开关（隐藏后移到下方「可添加模块」）；
//  - 下半区「可添加模块」：点一下加入首页；
//  - 场景预设（学生/工作/轮班/家庭/个人）：点选即套用对应卡片顺序 + 尺寸（每套都通过
//    690dp 一屏预算校验）；
//  - 一屏预算提示：当前草稿超出 690dp 时提示「已超出一屏，可滚动查看」；
//  - 保留：使用场景、字号、本周起始日、首页密度、家庭共享三项开关；
//  - 保存沿用 AppState.saveMemberSettings（场景/字号）+ patchMemberSettings({'home_json': ...})；
//    HomePrefs 会保留未知字段与 sizes，避免擦掉其它端写入的配置。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/sharing_service.dart';
import '../utils/feature_usage_scope.dart';
import '../utils/home_card_display.dart';
import '../utils/home_dashboard_model.dart';
import '../utils/home_pref_reset.dart';
import '../utils/home_prefs.dart';

/// 登记当前 AppState，供无参构造的页面（`HomePreferencesPage()` / `WeekViewPage()`）
/// 回退使用。ProfilePage 在 build 时写入；不修改 main.dart / app_state.dart。
class AppStateRegistry {
  AppStateRegistry._();
  static AppState? current;
}

class HomePreferencesPage extends StatefulWidget {
  /// 可空：为空时回退到 [AppStateRegistry.current]（无参构造约定）。
  final AppState? state;

  const HomePreferencesPage({super.key, this.state});

  @override
  State<HomePreferencesPage> createState() => _HomePreferencesPageState();
}

class _HomePreferencesPageState extends State<HomePreferencesPage> {
  AppState? _state;

  /// 全部已加入首页（含被隐藏）的卡片 id（已知卡片在前，未知历史 id 单独保存）。
  late List<String> _order;
  late List<String> _unknownOrder;
  late Set<String> _hidden;
  late Set<String> _pinned;
  late Map<String, String> _sizes;
  /// v2.3 H8/H10：按卡片 id 保存的展示偏好（与首页内编辑共用 HomeCardDisplay 规则）。
  /// 只记录「始终显示」；缺省 = 旧行为「有内容时显示」。与首页内编辑共用同一套读写。
  late Map<String, String> _display;
  late Map<String, dynamic> _extra;
  late String _density;
  late int _weekStartsOn;
  late bool _shareNew;
  late bool _showFamily;
  late bool _notifyFamily;

  late String _scene;
  late String _initialScene;
  bool _legacyScene = false;
  late double _fontScale;
  late double _initialFontScale;

  bool _saving = false;
  int _saveGeneration = 0;
  /// 进入本页时的原始 home_json（H11「恢复原值」用；为空表示原配置未落盘，无从恢复）。
  String? _initialHomeJson;

  /// 用户确认「恢复默认」时所在已确认账号的 scope；保存成功时只清该账号的本机工具记忆。
  /// 未确认时为 null（只重置布局），确认后切号也不会误清旧号或新号的记忆。
  String? _resetToolMemoryScope;

  static const List<String> _knownIds = HomeCardIds.all;

  @override
  void initState() {
    super.initState();
    _state = widget.state ?? AppStateRegistry.current;
    _loadFromState();
  }

  String _normalizeScene(String? raw) {
    final v = (raw ?? '').trim();
    if (kHomeSceneOptions.any((o) => o.$1 == v)) return v;
    // 旧场景兼容：标准模式 → 个人生活；长辈模式 → 个人生活（字号单独保留）。
    if (v == 'standard' || v == 'elder') return 'personal';
    return 'student';
  }

  void _loadFromState() {
    final s = _state;
    final prefs = HomePrefs.fromState(s?.memberSettings);

    _unknownOrder = <String>[];
    final order = <String>[];
    for (final id in prefs.order) {
      final k = id.trim();
      if (k.isEmpty) continue;
      if (_knownIds.contains(k)) {
        if (!order.contains(k)) order.add(k);
      } else if (!_unknownOrder.contains(k)) {
        _unknownOrder.add(k);
      }
    }
    if (order.isEmpty) {
      // 默认：一屏 8 卡核心预设（reminders/family/footprint/package/health 在下方可添加）。
      order.addAll(HomeCardIds.defaultOrder);
    } else {
      // 旧版 7 卡配置：把 v1.9 新默认卡（天气/油价/问 AI 等）补到末尾，与新首页默认一致。
      for (final id in HomeCardIds.defaultOrder) {
        if (!order.contains(id)) order.add(id);
      }
    }
    _order = order;
    _display = <String, String>{...prefs.display};
    final rawHome = s?.memberSettings?['home_json'];
    _initialHomeJson =
        (rawHome is String && rawHome.trim().isNotEmpty) ? rawHome : null;
    _hidden = <String>{...prefs.hidden}..remove('quick');
    // 不在 order 里的已知卡视为可添加（按需卡绝不自动塞进首页顺序，避免保存一次后
    // 有数据就自动上首页）；仍记录在 hidden 里以保留显隐语义。
    for (final id in _knownIds) {
      if (!_order.contains(id)) _hidden.add(id);
    }
    _pinned = <String>{...prefs.pinned};
    _extra = <String, dynamic>{...prefs.extra};
    _sizes = <String, String>{
      for (final id in _order)
        id: _resolveMeta(id)?.card.resolveSize(
              prefs.sizes[id],
            ) ??
            'M',
    };
    // 保留 prefs.sizes 里的额外/未知 key（不丢配置）。
    for (final e in prefs.sizes.entries) {
      _sizes.putIfAbsent(e.key, () => e.value);
    }
    _density = prefs.density;
    _weekStartsOn = prefs.weekStartsOn;
    _shareNew = prefs.shareNewTripsByDefault;
    _showFamily = prefs.showFamilyOnHome;
    _notifyFamily = prefs.notifyFamily;

    final rawScene = (s?.sceneMode ?? '').trim();
    _legacyScene = rawScene == 'standard' || rawScene == 'elder';
    _initialScene = _normalizeScene(rawScene);
    _scene = _initialScene;
    _initialFontScale = s?.fontScale ?? 1.0;
    _fontScale = _initialFontScale;
  }

  HomeCardMeta? _resolveMeta(String id) => HomeCardRegistry.fromId(id);

  String get _displayName {
    final m = _state?.currentMember;
    final name = (m?['name'] ?? '').toString().trim();
    if (name.isNotEmpty) return name;
    final phone = (m?['phone'] ?? '').toString().trim();
    if (phone.isNotEmpty) return phone;
    return '未登录成员';
  }

  String get _roleLabel {
    final role = (_state?.currentMember?['role'] ?? '').toString().trim();
    switch (role) {
      case 'admin':
        return '管理员';
      case 'member':
        return '成员';
      case '':
        return '未设置角色';
      default:
        return role;
    }
  }

  String _cardLabel(String id) =>
      _resolveMeta(id)?.label ?? (id.isEmpty ? '未命名卡片' : id);

  String _sizeOf(String id) {
    final meta = _resolveMeta(id);
    final fallback = meta?.defaultSize ?? 'M';
    final raw = (_sizes[id] ?? '').toString().trim().toUpperCase();
    if (raw == 'S' || raw == 'M' || raw == 'L') {
      if (meta == null || meta.supportedSizes.contains(raw)) return raw;
    }
    return fallback;
  }

  IconData _cardIcon(String id) {
    switch (id) {
      case HomeCardIds.date:
        return Icons.wb_sunny_outlined;
      case HomeCardIds.weather:
        return Icons.cloud_outlined;
      case HomeCardIds.metrics:
        return Icons.insights_outlined;
      case HomeCardIds.oil:
        return Icons.local_gas_station_outlined;
      case HomeCardIds.ai:
        return Icons.auto_awesome_outlined;
      case HomeCardIds.today:
        return Icons.event_available_outlined;
      case HomeCardIds.quick:
        return Icons.bolt_outlined;
      case HomeCardIds.reminders:
        return Icons.notifications_active_outlined;
      case HomeCardIds.family:
        return Icons.family_restroom_outlined;
      case HomeCardIds.briefing:
        return Icons.article_outlined;
      case HomeCardIds.footprint:
        return Icons.map_outlined;
      case HomeCardIds.package:
        return Icons.inventory_2_outlined;
      case HomeCardIds.health:
        return Icons.medication_outlined;
      default:
        return Icons.dashboard_customize_outlined;
    }
  }

  List<(double, String)> get _fontOptions {
    final list = <(double, String)>[...kHomeFontOptions];
    final exists = list.any((o) => (o.$1 - _fontScale).abs() < 0.001);
    if (!exists) {
      list.add((_fontScale, '当前 ${(_fontScale * 100).round()}%'));
    }
    return list;
  }

  // ---- 模块管理交互 ----

  List<String> get _visibleIds => _order
      .where((id) => _knownIds.contains(id) && !_hidden.contains(id))
      .toList(growable: false);

  List<String> get _addableIds => _knownIds
      .where(
        (id) =>
            (_hidden.contains(id) || !_order.contains(id)) &&
            HomeCardDisplay.canAdd(id, showFamilyOnHome: _showFamily),
      )
      .toList(growable: false);

  void _setSize(String id, String size) {
    if (_saving) return;
    final meta = _resolveMeta(id);
    if (meta == null || !meta.supportedSizes.contains(size)) return;
    setState(() => _sizes[id] = size);
  }

  void _toggleHidden(String id) {
    if (_saving) return;
    if (id == HomeCardIds.quick) return;
    setState(() {
      if (_hidden.contains(id)) {
        _hidden.remove(id);
        if (!_order.contains(id)) _order.add(id);
        _sizes.putIfAbsent(id, () => _resolveMeta(id)?.defaultSize ?? 'M');
        // H8：用户手动打开/加回的按需卡默认「始终显示」。
        if (_resolveMeta(id)?.card.requiresData ?? false) {
          _display = HomeCardDisplay.withMode(
            _display,
            id,
            HomeCardDisplay.always,
          );
        }
      } else {
        _hidden.add(id);
      }
    });
  }

  void _addCard(String id) {
    if (_saving) return;
    if (!_knownIds.contains(id)) return;
    if (!HomeCardDisplay.canAdd(id, showFamilyOnHome: _showFamily)) {
      final t = Theme.of(context).textTheme;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            HomeCardDisplay.blockReason(
                  id,
                  showFamilyOnHome: _showFamily,
                ) ??
                HomeCardDisplay.familyOffReason,
            style: t.bodyMedium,
          ),
        ),
      );
      return;
    }
    setState(() {
      _hidden.remove(id);
      if (!_order.contains(id)) _order.add(id);
      _sizes.putIfAbsent(id, () => _resolveMeta(id)?.defaultSize ?? 'M');
      if (_resolveMeta(id)?.card.requiresData ?? false) {
        // H8：用户手动添加默认「始终显示」。家庭动态只有在隐私开关已开启时
        // 才能被添加（见 canAdd），这里只写展示偏好，不改写隐私开关。
        _display = HomeCardDisplay.withMode(
          _display,
          id,
          HomeCardDisplay.always,
        );
      }
    });
  }

  /// H10：显式切换展示模式（「一键常驻」/「改回有内容时显示」）。
  void _setDisplay(String id, String mode) {
    if (_saving) return;
    if (!_knownIds.contains(id)) return;
    setState(() {
      _display = HomeCardDisplay.withMode(_display, id, mode);
    });
  }

  void _onReorderVisible(int oldIndex, int newIndex) {
    if (_saving) return;
    final visible = <String>[..._visibleIds];
    if (oldIndex < 0 || oldIndex >= visible.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex < 0) newIndex = 0;
    if (newIndex >= visible.length) newIndex = visible.length - 1;
    final id = visible.removeAt(oldIndex);
    visible.insert(newIndex, id);
    setState(() {
      // 可见卡片按新顺序排在前面，隐藏卡片保持原相对顺序放在末尾。
      _order = <String>[
        ...visible,
        ..._order.where((e) => !visible.contains(e)),
      ];
    });
  }

  void _applyPreset(HomePreset preset) {
    final ids = preset.orderIds;
    setState(() {
      _order = <String>[
        ...ids,
        ..._order.where((e) => !ids.contains(e)),
      ];
      _hidden = <String>{
        for (final id in _knownIds)
          if (!ids.contains(id)) id,
      }..remove(HomeCardIds.quick);
      _pinned = <String>{};
      _sizes = <String, String>{
        ..._sizes,
        for (final id in _knownIds)
          id: _resolveMeta(id)?.card.resolveSize(preset.sizes[id]) ??
              _resolveMeta(id)?.defaultSize ??
              'M',
      };
    });
  }

  /// 只把当前成员的首页卡片布局恢复为出厂默认草稿：顺序、显隐、固定、尺寸、展示方式和密度。
  /// 同时标记保存时清理当前已确认账号的本机工具记忆（最近使用/次数、常用固定、
  /// 全部功能目录视图、购物清单筛选记忆）；不修改场景、字号、本周起始日、家庭共享开关、
  /// 未识别的扩展字段，也不触碰任何业务数据或其他成员的设置。
  void _restoreDefaultLayout() {
    if (_saving) return;
    final scope = _state == null ? null : featureScopeIdOf(_state!);
    setState(() {
      _unknownOrder = <String>[];
      _order = <String>[...HomeCardIds.defaultOrder];
      _hidden = <String>{
        for (final id in _knownIds)
          if (!_order.contains(id)) id,
      }..remove(HomeCardIds.quick);
      _pinned = <String>{};
      _sizes = <String, String>{};
      _display = <String, String>{};
      _density = HomePrefs.densityCompact;
      _resetToolMemoryScope = scope;
    });
  }

  Widget _resetChecklistRow(String keyName, String text) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              Icons.check_circle_outline,
              size: 16,
              color: cs.primary,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(text, key: ValueKey(keyName), style: tt.bodyMedium),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmRestoreDefaultLayout() async {
    if (_saving) return;
    final scope = _state == null ? null : featureScopeIdOf(_state!);
    final tt = Theme.of(context).textTheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复默认偏好？'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                scope == null
                    ? '当前账号尚未确认，仅重置当前成员的以下布局草稿：'
                    : '仅重置当前已确认账号 / 当前成员的以下偏好：',
              ),
              const SizedBox(height: 8),
              _resetChecklistRow(
                'home_pref_reset_item_layout',
                '首页卡片顺序、固定与隐藏状态（恢复默认模块）',
              ),
              _resetChecklistRow(
                'home_pref_reset_item_size_density',
                '卡片尺寸与展示方式、首页密度（恢复紧凑）',
              ),
              if (scope != null) ...[
                _resetChecklistRow(
                  'home_pref_reset_item_recent',
                  '「最近使用」与功能使用次数（清空本机记录）',
                ),
                _resetChecklistRow(
                  'home_pref_reset_item_favorites',
                  '「常用工具」固定项（恢复默认 8 项）',
                ),
                _resetChecklistRow(
                  'home_pref_reset_item_directory_view',
                  '「全部功能」目录视图（恢复仅常用、图标网格）',
                ),
                _resetChecklistRow(
                  'home_pref_reset_item_list_filter',
                  '家庭购物清单筛选记忆（恢复不记住、显示全部）',
                ),
              ],
              if (scope == null)
                Padding(
                  padding: const EdgeInsets.only(top: 2, bottom: 6),
                  child: Text(
                    '当前账号尚未确认：本次只重置本页布局草稿；为免误删其他账号的本机记忆，'
                    '不会清除最近使用、常用固定、目录视图或清单筛选记忆。',
                    key: const ValueKey('home_pref_reset_unconfirmed_note'),
                    style: tt.bodySmall,
                  ),
                ),
              const SizedBox(height: 6),
              Text(
                '不重置：使用场景、字号、本周起始日、家庭共享开关，以及业务记录、草稿、'
                '共享授权和其他成员设置；未知扩展字段也保留。',
                key: const ValueKey('home_pref_reset_keep_note'),
                style: tt.bodySmall,
              ),
              const SizedBox(height: 6),
              Text(
                scope == null
                    ? '确认后只改变本页草稿；点击本页「保存」后才会写入布局。取消不会改动任何内容。'
                    : '确认后先重置本页草稿；点击本页「保存」后写入布局，并清除当前账号的上述本机记忆。'
                          '取消不会改动任何内容。',
                key: const ValueKey('home_pref_reset_apply_note'),
                style: tt.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('home_pref_reset_default_cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('home_pref_reset_default_confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('恢复默认'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) _restoreDefaultLayout();
  }

  void _selectScene(String key) {
    setState(() => _scene = key);
    final preset = HomePreset.byKey(key);
    if (preset != null) _applyPreset(preset);
  }

  /// v2.3：编辑态与首页共用的「实际在场卡」集合（按真实数据过滤按需卡）。
  Set<HomeCard> _presentCards() {
    final s = _state;
    if (s == null) {
      return <HomeCard>{...HomeCard.values};
    }
    final now = DateTime.now();
    try {
      final data = HomeDashboardData.fromState(
        s,
        now: now,
        holidays: AppState.cnHolidaySetFor(now.year),
      );
      final attention = data.reminders.length + (data.pendingCount > 0 ? 1 : 0);
      return <HomeCard>{
        ...data.presentCards,
        if (attention > 0) HomeCard.reminders,
      };
    } catch (_) {
      return <HomeCard>{...HomeCard.values};
    }
  }

  /// 当前草稿对应的首页偏好（用于一屏预算提示）。
  HomeDashboardPrefs _draftPrefs() {
    final order = <HomeCard>[];
    for (final id in _order) {
      final c = HomeCardX.fromId(id);
      if (c != null && !order.contains(c)) order.add(c);
    }
    return HomeDashboardPrefs(
      order: order,
      hidden: <HomeCard>{
        for (final id in _hidden)
          if (HomeCardX.fromId(id) != null) HomeCardX.fromId(id)!,
      },
      pinned: <HomeCard>{
        for (final id in _pinned)
          if (HomeCardX.fromId(id) != null) HomeCardX.fromId(id)!,
      },
      sizes: <String, String>{
        for (final id in _order) id: _sizeOf(id),
      },
      display: HomeCardDisplay.toJson(_display),
      density: _density,
      extra: _extra,
    );
  }

  bool _draftFitsOneScreen(double width) {
    final draft = _draftPrefs();
    // v2.3：与首页共用实际可见卡计算：按需卡无数据时不吃一屏预算，不误报超屏。
    final layout = HomeDashboardLayout.compute(
      width: width,
      textScale: 1.0,
      prefs: draft,
      presentCards: _presentCards(),
    );
    return layout.fitsBudget;
  }

  Future<void> _save() async {
    if (_saving) return;
    final s = _state;
    final memberId = (s?.currentMember?['id'] ?? '').toString().trim();
    if (s == null || memberId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未找到当前成员，无法保存偏好')),
      );
      return;
    }
    final gen = ++_saveGeneration;
    // 「恢复默认」确认后：保存成功时只清理确认当时那个已确认账号的本机工具记忆。
    final resetScope = _resetToolMemoryScope;
    // H11：新的保存会话从 idle 开始；旧回包以 generation 校验后丢弃。
    s.homePrefsSavePhase = HomePrefsSavePhase.idle;
    s.homePrefsSaveError = null;
    setState(() => _saving = true);
    final prefs = HomePrefs(
      order: <String>[..._order, ..._unknownOrder],
      hidden: <String>{..._hidden}..remove('quick'),
      pinned: <String>{..._pinned},
      density: _density,
      weekStartsOn: _weekStartsOn,
      shareNewTripsByDefault: _shareNew,
      showFamilyOnHome: _showFamily,
      notifyFamily: _notifyFamily,
      sizes: <String, String>{
        for (final id in _order) id: _sizeOf(id),
        for (final e in _sizes.entries)
          if (!_order.contains(e.key)) e.key: e.value,
      },
      display: HomeCardDisplay.toJson(_display),
      extra: _extra,
    );
    try {
      // 旧版 standard/elder 场景在保存时顺带迁移为新场景（保留当前字号）。
      final sceneChanged = _scene != _initialScene || _legacyScene;
      final fontChanged = (_fontScale - _initialFontScale).abs() > 0.0001;
      if (sceneChanged || fontChanged) {
        // 场景与字号一起传：saveMemberSettings 在只传 nextSceneMode 时会把字号重置为默认。
        await s.saveMemberSettings(
          nextSceneMode: sceneChanged ? _scene : null,
          nextFontScale: (sceneChanged || fontChanged) ? _fontScale : null,
        );
      }
      // H11：走 AppState.updateHomePrefs —— 先写本机再同步远端，旧回包不覆盖新布局。
      final ok = await s.updateHomePrefs(<String, dynamic>{
        'home_json': prefs.toJsonString(),
      });
      if (!mounted || gen != _saveGeneration) return;
      if (!ok) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('尚未找到当前成员，无法保存偏好')),
        );
        return;
      }
      if (resetScope != null) {
        if (featureScopeIdOf(s) == resetScope) {
          await clearScopedToolMemoryPrefs(resetScope);
        }
        _resetToolMemoryScope = null;
        if (!mounted || gen != _saveGeneration) return;
      }
      if (s.homePrefsSavePhase == HomePrefsSavePhase.pending) {
        // 本机已保存、远端待同步：保留草稿停留在本页，可重试或恢复原值。
        _legacyScene = false;
        setState(() => _saving = false);
        return;
      }
      await _syncTripsSharing(s, memberId);
      if (!mounted || gen != _saveGeneration) return;
      _legacyScene = false;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted || gen != _saveGeneration) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：$e')),
      );
    }
  }

  /// H11：恢复进入本页前的原始 home_json（与旧编辑回调无关，独立写回）。
  Future<void> _restoreOriginal() async {
    if (_saving) return;
    final s = _state;
    final memberId = (s?.currentMember?['id'] ?? '').toString().trim();
    final original = _initialHomeJson;
    if (s == null || memberId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未找到当前成员，无法恢复原值')),
      );
      return;
    }
    if (original == null || original.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有可恢复的原值')),
      );
      return;
    }
    final gen = ++_saveGeneration;
    setState(() => _saving = true);
    final ok = await s.updateHomePrefs(<String, dynamic>{
      'home_json': original,
    });
    if (!mounted || gen != _saveGeneration) return;
    if (!ok) {
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('尚未找到当前成员，无法恢复原值')),
      );
      return;
    }
    if (s.homePrefsSavePhase == HomePrefsSavePhase.pending) {
      // 本机已恢复为原值，远端待同步：刷新草稿字段，继续提供重试。
      setState(() {
        _loadFromState();
        // 本机当前值已是原值；保留 original 作为重试 / 再次恢复的目标。
        _initialHomeJson = original;
        _resetToolMemoryScope = null;
        _saving = false;
      });
      return;
    }
    setState(() {
      _loadFromState();
      _resetToolMemoryScope = null;
      _saving = false;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已恢复原值')),
    );
  }

  /// v1.7：把本页的三项家庭共享开关同步到统一共享偏好（trips 模块）。
  /// 失败不阻塞保存：离线时 SharingService 会记为待同步；旧入口与家庭共享页保持一致。
  Future<void> _syncTripsSharing(AppState s, String memberId) async {
    final baseUrl = s.client.baseUrl;
    final apiKey = s.client.apiKey;
    if (baseUrl.isEmpty || apiKey.isEmpty) return;
    final svc = SharingService(
      baseUrl: baseUrl,
      apiKey: apiKey,
      memberId: memberId,
      timeout: const Duration(seconds: 4),
    );
    try {
      await svc.ensureLoaded();
      await svc.updateModule(
        'trips',
        shareNew: _shareNew,
        showOnHome: _showFamily,
        notify: _notifyFamily,
      );
    } catch (_) {
      // 409 冲突/网络异常：保留旧入口已保存结果，不阻塞本页返回；
      // 下次打开家庭共享页会载入服务端最新值。
    } finally {
      svc.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('首页与共享偏好'),
        actions: [
          TextButton(
            key: const ValueKey('home_pref_appbar_save'),
            onPressed: _saving ? null : _save,
            child: const Text('保存'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
        children: [
          // 1. 显示名 / 角色（只读）。
          Card(
            key: const ValueKey('home_pref_member_card'),
            child: ListTile(
              leading: CircleAvatar(
                backgroundColor: cs.primaryContainer,
                foregroundColor: cs.onPrimaryContainer,
                child: Text(
                  _displayName.isEmpty ? '?' : _displayName.characters.first,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              title: Text(
                _displayName,
                key: const ValueKey('home_pref_display_name'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text('角色：$_roleLabel · 显示名与角色由家庭管理员维护'),
              trailing: Chip(
                label: Text(_roleLabel),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                labelStyle: tt.labelSmall,
              ),
            ),
          ),

          // 存储位置说明：每个偏好分区下方都有对应的「本机 / 同步」标记。
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Text(
              '存储说明：标注「本机 + 账号同步」的项先保存在本机，连接服务器后同步到当前成员账号；'
              '标注「仅本机」的项只保存在本机 SharedPreferences，不上传，按已确认账号分别记住。',
              key: const ValueKey('home_pref_storage_legend'),
              style: tt.bodySmall,
            ),
          ),

          // 2. 场景预设（点选即套用该场景的卡片组合 + 尺寸）。
          _section(
            title: '使用场景',
            hint: '选择场景会套用对应的一屏模块组合与尺寸（学生/工作/轮班/家庭/个人）；'
                '旧「标准/长辈」模式会归入个人生活，字号保留',
            storageKey: 'home_pref_storage_scene',
            storageText: '本机 + 账号同步',
            storageIcon: Icons.sync_outlined,
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final o in kHomeSceneOptions)
                  ChoiceChip(
                    key: ValueKey('home_pref_scene_${o.$1}'),
                    label: Text(o.$2),
                    selected: _scene == o.$1,
                    onSelected: (_) => _selectScene(o.$1),
                  ),
              ],
            ),
          ),

          // 3. 字号。
          _section(
            title: '字号',
            hint: '当前 ${(_fontScale * 100).round()}% · 保存后全局生效',
            storageKey: 'home_pref_storage_font',
            storageText: '本机 + 账号同步',
            storageIcon: Icons.sync_outlined,
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final o in _fontOptions)
                  ChoiceChip(
                    key: ValueKey('home_pref_font_${o.$1}'),
                    label: Text(o.$2.startsWith('当前')
                        ? o.$2
                        : '${o.$2} ${(o.$1 * 100).round()}%'),
                    selected: (_fontScale - o.$1).abs() < 0.001,
                    onSelected: (_) => setState(() => _fontScale = o.$1),
                  ),
              ],
            ),
          ),

          // 4. 本周起始日。
          _section(
            title: '本周起始日',
            hint: '影响「本周视图」和按周统计的起始日',
            storageKey: 'home_pref_storage_week_start',
            storageText: '本机 + 账号同步',
            storageIcon: Icons.sync_outlined,
            child: SegmentedButton<int>(
              key: const ValueKey('home_pref_week_start'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<int>(
                  value: 1,
                  label: Text('周一'),
                  icon: Icon(Icons.looks_one_outlined, size: 18),
                ),
                ButtonSegment<int>(
                  value: 7,
                  label: Text('周日'),
                  icon: Icon(Icons.looks_two_outlined, size: 18),
                ),
              ],
              selected: <int>{_weekStartsOn == 7 ? 7 : 1},
              onSelectionChanged: (v) => setState(() => _weekStartsOn = v.first),
            ),
          ),

          // 5. 模块管理（v1.9）：拖拽排序 + S/M/L 尺寸 + 显隐 + 可添加模块 + 一屏预算提示。
          _moduleManagerSection(context, tt, cs),

          // 6. 首页密度。
          _section(
            title: '首页密度',
            hint: '紧凑：信息更密集；舒适：行距更宽松',
            storageKey: 'home_pref_storage_density',
            storageText: '本机 + 账号同步',
            storageIcon: Icons.sync_outlined,
            child: SegmentedButton<String>(
              key: const ValueKey('home_pref_density'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<String>(
                  value: HomePrefs.densityCompact,
                  label: Text('紧凑'),
                  icon: Icon(Icons.compress, size: 18),
                ),
                ButtonSegment<String>(
                  value: HomePrefs.densityComfortable,
                  label: Text('舒适'),
                  icon: Icon(Icons.spa_outlined, size: 18),
                ),
              ],
              selected: <String>{
                _density == HomePrefs.densityComfortable
                    ? HomePrefs.densityComfortable
                    : HomePrefs.densityCompact,
              },
              onSelectionChanged: (v) => setState(() => _density = v.first),
            ),
          ),

          // 7. 家庭共享三项开关。
          Card(
            key: const ValueKey('home_pref_share_card'),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 2),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('家庭共享', style: tt.titleMedium),
                        const SizedBox(height: 2),
                        Text('只影响我自己的默认行为，可随时关闭', style: tt.bodySmall),
                        const SizedBox(height: 4),
                        _storageBadge(
                          keyName: 'home_pref_storage_share',
                          text: '家庭共享偏好 · 账号同步',
                          icon: Icons.family_restroom_outlined,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '三项先保存到当前成员的 home_json（本机 + 账号同步），保存时也更新'
                          '家庭共享服务的 trips 模块；不改变其他成员的设置。',
                          key: const ValueKey('home_pref_storage_share_note'),
                          style: tt.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ),
                SwitchListTile(
                  key: const ValueKey('home_pref_switch_share'),
                  secondary: const Icon(Icons.ios_share_outlined),
                  title: const Text('分享我新建的内容'),
                  subtitle: const Text('新行程、新记录默认对家人可见'),
                  value: _shareNew,
                  onChanged: (v) => setState(() => _shareNew = v),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  key: const ValueKey('home_pref_switch_family'),
                  secondary: const Icon(Icons.family_restroom_outlined),
                  title: const Text('在我的首页显示家庭共享动态'),
                  subtitle: const Text('关闭后首页不展示家人的共享消息与动态'),
                  value: _showFamily,
                  onChanged: _saving
                      ? null
                      : (v) => setState(() => _showFamily = v),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  key: const ValueKey('home_pref_switch_notify'),
                  secondary: const Icon(Icons.notifications_active_outlined),
                  title: const Text('通知我'),
                  subtitle: const Text('接收家庭动态与共享内容的提醒'),
                  value: _notifyFamily,
                  onChanged: (v) => setState(() => _notifyFamily = v),
                ),
              ],
            ),
          ),

          // 8. 本机工具记忆：只读说明，供用户确认存储位置与恢复默认范围。
          _section(
            title: '工具目录记忆（仅本机）',
            hint:
                '以下内容不上传服务端，也不随账号同步；切换账号不读取对方记录，'
                '未确认账号时不读不写。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _memoryRow(
                  keyName: 'home_pref_memory_recent',
                  title: '最近使用分区',
                  storageKey: 'home_pref_storage_recent',
                  description:
                      '记录最近打开的功能与使用次数，用于「全部功能」的最近使用/常用；'
                      '不跨账号。',
                ),
                _memoryRow(
                  keyName: 'home_pref_memory_favorites',
                  title: '常用工具固定',
                  storageKey: 'home_pref_storage_favorites',
                  description:
                      '「全部功能」与首页「我的常用」里固定的工具顺序；'
                      '未确认身份时不读取或清除旧账号的固定项。',
                ),
                _memoryRow(
                  keyName: 'home_pref_memory_directory_view',
                  title: '全部功能目录视图偏好',
                  storageKey: 'home_pref_storage_directory_view',
                  description:
                      '记住「仅常用 / 全部」和「图标网格 / 说明」；默认均为关闭，'
                      '未确认身份时不读不写，旧全局 key 不读取。',
                ),
                _memoryRow(
                  keyName: 'home_pref_memory_list_filter',
                  title: '家庭购物清单筛选记忆',
                  storageKey: 'home_pref_storage_list_filter',
                  description:
                      '在家庭购物清单开启「记住筛选」后才保存；默认关闭、不记住，'
                      '切换账号不读取。',
                ),
              ],
            ),
          ),

          if (_saving ||
              _state?.homePrefsSavePhase == HomePrefsSavePhase.pending) ...[
            const SizedBox(height: 10),
            _buildSaveStatus(cs, tt),
          ],
          const SizedBox(height: 4),
          FilledButton.icon(
            key: const ValueKey('home_pref_save'),
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.check),
            label: Text(_saving ? '保存中…' : '保存并返回'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
          ),
        ],
      ),
    );
  }

  /// H11：保存状态条（本机已保存 / 待同步 / 已同步），待同步时保留草稿并提供
  /// 「重试」与「恢复原值」；保存期间两个按钮禁用，防止重复提交。
  Widget _buildSaveStatus(ColorScheme cs, TextTheme tt) {
    final pending = _state?.homePrefsSavePhase == HomePrefsSavePhase.pending;
    final label = _saving
        ? '保存中…'
        : (_state?.homePrefsSavePhase == HomePrefsSavePhase.idle
            ? '本机已保存'
            : _state?.homePrefsSavePhase.label ?? '本机已保存');
    return Container(
      key: const ValueKey('home_pref_save_status'),
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      decoration: BoxDecoration(
        color: pending
            ? cs.errorContainer.withValues(alpha: 0.55)
            : cs.primaryContainer.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                _saving
                    ? Icons.cloud_upload_outlined
                    : (pending
                        ? Icons.cloud_off_outlined
                        : Icons.cloud_done_outlined),
                size: 18,
                color: pending ? cs.error : cs.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  key: const ValueKey('home_pref_save_status_text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: pending ? cs.error : cs.onSurface,
                  ),
                ),
              ),
              if (pending)
                TextButton(
                  key: const ValueKey('home_pref_retry'),
                  onPressed: _saving ? null : _save,
                  child: const Text('重试'),
                ),
              if (pending)
                TextButton(
                  key: const ValueKey('home_pref_restore'),
                  onPressed: _saving ? null : _restoreOriginal,
                  child: const Text('恢复原值'),
                ),
            ],
          ),
          if (pending)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 8, 4),
              child: Text(
                '远端保存失败，草稿仍保留在本机；可重试或恢复原值',
                key: const ValueKey('home_pref_save_error'),
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }

  Widget _moduleManagerSection(
    BuildContext context,
    TextTheme tt,
    ColorScheme cs,
  ) {
    final visible = _visibleIds;
    final addable = _addableIds;
    final present = _presentCards();
    return Card(
      key: const ValueKey('home_pref_modules_card'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 12, 10, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(child: Text('模块管理', style: tt.titleMedium)),
                      TextButton.icon(
                        key: const ValueKey('home_pref_reset_default'),
                        onPressed: _saving
                            ? null
                            : _confirmRestoreDefaultLayout,
                        icon: const Icon(Icons.restore_rounded, size: 18),
                        label: const Text('恢复默认'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  _storageBadge(
                    keyName: 'home_pref_storage_modules',
                    text: '本机 + 账号同步',
                    icon: Icons.sync_outlined,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '固定、隐藏、排序、尺寸、展示方式和密度先存本机当前成员；保存后同步到'
                    '当前成员账号（member-settings.home_json）。',
                    key: const ValueKey('home_pref_storage_modules_note'),
                    style: tt.bodySmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '拖动左侧手柄调整顺序；点 S/M/L 切换尺寸；关闭开关移出首页，'
                    '可在下方「可添加模块」随时加回（「快捷动作」始终显示）。'
                    '手动添加的卡默认「始终显示」，空数据也占位；可随时改回「有内容时显示」；'
                    '带「固定」标记的卡位置与尺寸固定，只有拖拽手柄与尺寸胶囊会改动它们。',
                    style: tt.bodySmall,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (ctx, constraints) {
                final width = constraints.maxWidth > 0 ? constraints.maxWidth + 20 : 360.0;
                final fits = _draftFitsOneScreen(width);
                if (fits) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Container(
                    key: const ValueKey('home_pref_overflow_hint'),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: cs.errorContainer.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '已超出一屏，可滚动查看',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: cs.onErrorContainer,
                      ),
                    ),
                  ),
                );
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
              child: Text(
                '当前首页（${visible.length}）',
                style: tt.labelLarge?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
            if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                child: Text('暂无可配置的首页卡片', style: tt.bodySmall),
              )
            else
              ReorderableListView.builder(
                key: const ValueKey('home_pref_reorder_list'),
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                buildDefaultDragHandles: false,
                itemCount: visible.length,
                onReorder: _onReorderVisible,
                itemBuilder: (ctx, index) => _cardRow(visible[index], index, present),
              ),
            const Divider(height: 22),
            if (!_showFamily)
              Container(
                key: const ValueKey('home_pref_family_off'),
                margin: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      HomeCardDisplay.familyOffReason,
                      style: tt.bodySmall?.copyWith(
                        fontSize: 13,
                        height: 1.4,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: const ValueKey('home_pref_family_enable'),
                        onPressed: _saving
                            ? null
                            : () => setState(() => _showFamily = true),
                        child: const Text('去开启「在首页显示家庭共享动态」'),
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
              child: Text(
                '可添加模块',
                style: tt.labelLarge?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
            if (addable.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                child: Text('全部模块都已添加到首页', style: tt.bodySmall),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final id in addable)
                    ActionChip(
                      key: ValueKey('home_pref_add_$id'),
                      avatar: Icon(_cardIcon(id), size: 16),
                      label: Text(_cardLabel(id), style: const TextStyle(fontSize: 14)),
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                      visualDensity: VisualDensity.standard,
                      onPressed:
                          _saving ? null : () => _addCard(id),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _cardRow(String id, int index, Set<HomeCard> present) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final meta = _resolveMeta(id);
    final isQuick = id == HomeCardIds.quick;
    final sizes = meta?.supportedSizes ?? const <String>['M'];
    final current = _sizeOf(id);
    final label = _cardLabel(id);
    final icon = _cardIcon(id);
    // 只支持单一尺寸的卡片（如「日期与问候」仅 M）明确标注为固定尺寸，不再显示 S/M/L 胶囊。
    final fixedSize = sizes.length <= 1;
    // v2.3：按需卡已添加但当前无数据 → 标明「已添加 · 暂无数据」。
    final card = meta?.card;
    final noData =
        card != null && card.requiresData && !present.contains(card);
    final requiresData = card?.requiresData ?? false;
    final always = HomeCardDisplay.isAlways(_display, id);
    final pinned = _pinned.contains(id);
    final familyOff = id == HomeCardIds.family && !_showFamily;
    final trigger = familyOff
        ? HomeCardDisplay.familyOffReason
        : HomeCardDisplay.triggerFor(id);

    return Padding(
      key: ValueKey('home_pref_card_$id'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ReorderableDragStartListener(
            index: index,
            enabled: !_saving,
            child: SizedBox(
              key: ValueKey('home_pref_drag_$id'),
              width: 48,
              height: 48,
              child: Center(
                child: Icon(
                  Icons.drag_handle_rounded,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Icon(icon, size: 20, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                ),
                Wrap(
                  spacing: 2,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (isQuick)
                      Text(
                        '始终显示',
                        style: tt.labelSmall?.copyWith(color: cs.outline),
                      ),
                    if (fixedSize)
                      Text(
                        '固定尺寸',
                        key: ValueKey('home_pref_fixed_$id'),
                        style: tt.labelSmall?.copyWith(
                          color: cs.outline,
                          fontSize: 14,
                        ),
                      )
                    else
                      for (final s in sizes)
                        ChoiceChip(
                          key: ValueKey('home_pref_size_${id}_$s'),
                          label: Text(s),
                          selected: current == s,
                          showCheckmark: false,
                          visualDensity: VisualDensity.standard,
                          materialTapTargetSize: MaterialTapTargetSize.padded,
                          padding: EdgeInsets.zero,
                          labelPadding: const EdgeInsets.symmetric(horizontal: 6),
                          labelStyle: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            height: 1.1,
                          ),
                          onSelected:
                              _saving ? null : (_) => _setSize(id, s),
                        ),
                  ],
                ),
                if (noData)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Container(
                      key: ValueKey('home_pref_nodata_$id'),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '已添加 · 暂无数据',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ),
                if (pinned)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '固定 · 首页顶部',
                      key: ValueKey('home_pref_pinned_$id'),
                      style: tt.labelSmall?.copyWith(
                        color: cs.tertiary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                if (!isQuick)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          HomeCardDisplay.modeLabel(
                            (always || !requiresData)
                                ? HomeCardDisplay.always
                                : HomeCardDisplay.auto,
                          ),
                          key: ValueKey('home_pref_mode_$id'),
                          style: tt.labelSmall?.copyWith(color: cs.outline),
                        ),
                        if (requiresData && !always)
                          TextButton(
                            key: ValueKey('home_pref_always_$id'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 40),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              tapTargetSize: MaterialTapTargetSize.padded,
                            ),
                            onPressed: _saving
                                ? null
                                : () => _setDisplay(
                                      id,
                                      HomeCardDisplay.always,
                                    ),
                            child: const Text(
                              '一键常驻',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        if (requiresData && always)
                          TextButton(
                            key: ValueKey('home_pref_auto_$id'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(48, 40),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              tapTargetSize: MaterialTapTargetSize.padded,
                            ),
                            onPressed: _saving
                                ? null
                                : () => _setDisplay(
                                      id,
                                      HomeCardDisplay.auto,
                                    ),
                            child: const Text(
                              '改回有内容时显示',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (requiresData)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2, right: 4),
                    child: Text(
                      '触发条件：$trigger',
                      key: ValueKey('home_pref_trigger_$id'),
                      style: tt.labelSmall?.copyWith(
                        fontSize: 12,
                        height: 1.3,
                        color: familyOff ? cs.error : cs.outline,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 2),
          Switch(
            key: ValueKey('home_pref_toggle_$id'),
            value: !_hidden.contains(id),
            onChanged:
                (isQuick || _saving) ? null : (_) => _toggleHidden(id),
          ),
        ],
      ),
    );
  }

  /// 存储位置小标签（本机 / 账号同步 / 家庭共享），随分区一起显示。
  Widget _storageBadge({
    required String keyName,
    required String text,
    IconData icon = Icons.phone_android_outlined,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      key: ValueKey(keyName),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: cs.onSecondaryContainer),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              text,
              style: tt.labelSmall?.copyWith(color: cs.onSecondaryContainer),
            ),
          ),
        ],
      ),
    );
  }

  Widget _memoryRow({
    required String keyName,
    required String title,
    required String storageKey,
    required String description,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      key: ValueKey(keyName),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: tt.titleSmall),
          const SizedBox(height: 4),
          _storageBadge(keyName: storageKey, text: '仅本机 · 按账号分别保存，不上传'),
          const SizedBox(height: 4),
          Text(description, style: tt.bodySmall),
        ],
      ),
    );
  }

  Widget _section({
    required String title,
    String? hint,
    required Widget child,
    String? storageKey,
    String? storageText,
    IconData storageIcon = Icons.phone_android_outlined,
  }) {
    final tt = Theme.of(context).textTheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: tt.titleMedium),
            if (storageText != null) ...[
              const SizedBox(height: 4),
              _storageBadge(
                keyName: storageKey ?? 'home_pref_storage_unknown',
                text: storageText,
                icon: storageIcon,
              ),
            ],
            if (hint != null) ...[
              const SizedBox(height: 2),
              Text(hint, style: tt.bodySmall),
            ],
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}
