// 足迹页（LifeOS v1.8 / 方案 §2.5C「足迹地图与运作方式彻底重做」）。
//
// 页面结构：
// 0. 入口即球：伪 3D 夜灯球面 [TravelSphereView]（固定夜灯配色、正对中国、城市气泡错层），
//    点「展开平面地图」/ 放大球面才进入平面层 [TravelInteractiveMap]：默认新平面图
//    （与球同色系、主题适配、离线自绘），二级图层 MapLibre 单引擎：高德矢量浅色 /
//    高德矢量暗色矩阵 / 卫星图 / 离线矢量地图可切换（免 Key，GCJ-02 纠偏，支持海外坐标）；
//    自由缩放、拖拽、旋转；远景聚合气泡带数量，拉近展开为城市圆形缩略照片 Pin；
//    同年城市连柔虚线航线；瓦片失败自动降级为离线 Canvas 地图（TravelMapView 接口保留）。
// 1. 地图上的悬浮控件：定位全部、底图样式；AppBar `?` 帮助。全页只保留右下角唯一 FAB「点亮城市」。
// 2. 底部三段式 DraggableScrollableSheet（收起 16% / 半展开 45% / 全展开 88%）：
//    - 概览行：「点亮 N 省 M 城 · 进度环」；
//    - 半展开：视图筛选 `全家 | 我 | 选成员`（多选家人）+ 年份下拉、统计条、邀请卡、
//      城市清单、按年时间轴（行程卡：标题/徽标/城市/日期/同行/照片/备注/旅行回忆/编辑/同行操作）；
//    - 全展开：完整足迹管理 —— 城市清单 + 点击城市的故事面板（照片墙 + 该城行程 + 添加行程），
//      其余时间轴 / 统计 / 添加行程 / 编辑 / 删除入口全部沿用。
// 3. 点击城市 Pin → 地图居中放大（MapController.move）→ 抽屉展开到 88% 并展示该城市故事。
// 4. 列表 / 地图 / 统计 / 城市故事全部来自同一份筛选结果（trip_scope.dart）。
//
// 空态：抽屉内 AppEmptyState + 主按钮「点亮第一座城市」（地图仍为背景）。
// 非空：悬浮 FAB「点亮城市」/ 时间轴空态按钮 → 全屏编辑器 [showTravelEditor]。

import 'package:flutter/material.dart';
import 'family_album_page.dart';
import 'cash_calendar_page.dart';
import 'life_planner/trip_import_page.dart';

import '../data/china_region_tree.dart';
import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/footprint.dart';
import '../utils/travel_family_stats.dart';
import '../utils/travel_stats.dart';
import '../utils/trip_scope.dart';
import '../widgets/common/common.dart';
import '../widgets/place_photo.dart';
import '../widgets/place_services.dart';
import '../widgets/travel_share_card.dart';
import '../widgets/trip_memories_sheet.dart';
import '../widgets/travel_album_backfill_sheet.dart';
import '../widgets/travel_sphere_view.dart';
import '../widgets/travel_visual_palette.dart';
import '../widgets/travel_interactive_map.dart';
import '../widgets/trip_editor_sheet.dart';
import 'travel_annual_review_page.dart';
import 'travel_city_diary_page.dart';

/// 34 个省级单位的简称（与离线底图一致），用于统计「点亮省份 N/34」与省份归一。
final List<String> kTravelKnownProvinceShortNames = List<String>.unmodifiable(
  ChinaRegionTree.instance.provinces.map((p) => regionShortName(p.name)),
);

/// 抽屉三个吸附档位：收起 16% / 半展开 45% / 全展开 88%。
const double kTravelSheetCollapsed = 0.16;
const double kTravelSheetHalf = 0.45;
const double kTravelSheetFull = 0.88;

/// 足迹页：入口即球（伪 3D 球面）→ 平面地图深入层 + 三段式底部抽屉；录入走全屏编辑器或相册回填。
class TravelPage extends StatefulWidget {
  const TravelPage({
    super.key,
    required this.state,
    this.enableTileLayer = true,
    this.initialStyle,
    this.disableMapAnimations = false,
    this.initialSphereMode = true,
  });

  final AppState state;

  /// 测试时可关闭在线瓦片层（不发起任何网络请求）。
  final bool enableTileLayer;

  /// 强制初始底图样式；null 时跟随明暗主题。
  final TravelMapStyle? initialStyle;

  /// 关闭地图聚合 / 适配动画，便于 widget 测试。
  final bool disableMapAnimations;

  /// 是否以球面为入口（默认 true，入口即球）；测试平面层时可传 false。
  final bool initialSphereMode;


  @override
  State<TravelPage> createState() => _TravelPageState();
}

class _TravelPageState extends State<TravelPage> {
  // v1.7 分人筛选状态（视图 / 选中的成员 / 年份）。
  String _view = kTripScopeAll;
  final Set<String> _memberIds = <String>{};
  int? _year;
  // v2.5.6：底部抽屉 / 城市故事选中态 / 离线降级提示（相机由 MapLibre 单引擎通过 selectedCityKey 联动）。
  final DraggableScrollableController _sheetController = DraggableScrollableController();
  ScrollController? _innerScroll;
  String? _selectedCityKey;
  bool _offlineNoticeShown = false;
  // v1.9：当前底图图层（默认自绘足迹视图；高德图层才做 GCJ-02 纠偏）。
  TravelMapStyle _activeStyle = TravelMapStyle.footprint;
  // v2.0：时间轴视图开关（默认年份分组，保持既有布局与断言）。
  bool _timelineMode = false;
  // 入口即球：打开足迹先看到伪 3D 球面，平面地图是点「展开」后才进入的深入层。
  late bool _sphereMode;
  // 当前筛选下的城市标记（时间轴定位 / 恢复使用，与地图同一可见集合）。
  TravelCityMarks? _lastMarks;

  @override
  void initState() {
    super.initState();
    _sphereMode = widget.initialSphereMode;
    _activeStyle = widget.initialStyle ?? TravelMapStyle.footprint;
    widget.state.addListener(_onStateChanged);
  }

  @override
  void didUpdateWidget(covariant TravelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    _sheetController.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  /// 唯一的录入 / 编辑入口：全屏编辑器（新增与编辑同一条路径）。
  Future<void> _openEditor({Map<String, dynamic>? existing}) async {
    await showTravelEditor(context, widget.state, existing: existing);
    if (mounted) setState(() {});
  }

  /// 「选成员」：多选家人（默认勾选当前成员），确定后切到 members 视图。
  Future<void> _pickMembers() async {
    final state = widget.state;
    final meId = (state.currentMember?['id'] ?? '').toString().trim();
    final members = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final m in state.familyMembers) {
      final id = (m['id'] ?? '').toString().trim();
      if (id.isEmpty || !seen.add(id)) continue;
      members.add(m);
    }
    final selected = <String>{
      for (final id in _memberIds)
        if (members.any((m) => (m['id'] ?? '').toString().trim() == id)) id,
    };
    if (selected.isEmpty && meId.isNotEmpty && members.any((m) => (m['id'] ?? '').toString().trim() == meId)) {
      selected.add(meId);
    }
    final picked = await showModalBottomSheet<Set<String>>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final cs = Theme.of(ctx).colorScheme;
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(kGapPage + 4, 0, kGapPage + 4, kGapItem + MediaQuery.of(ctx).viewInsets.bottom),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('选择成员', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface)),
                  const SizedBox(height: 2),
                  Text('可以多选家人，看看大家各自与共同的足迹', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                  const SizedBox(height: kGapItem + 2),
                  if (members.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: kGapItem),
                      child: Text('还没有家庭成员可以选', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                    )
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final m in members)
                          Builder(builder: (_) {
                            final id = (m['id'] ?? '').toString().trim();
                            return FilterChip(
                              key: ValueKey('travel-pick-member-$id'),
                              label: Text(memberDisplayName(m)),
                              selected: selected.contains(id),
                              onSelected: (on) => setSheet(() {
                                if (on) {
                                  selected.add(id);
                                } else {
                                  selected.remove(id);
                                }
                              }),
                            );
                          }),
                      ],
                    ),
                  const SizedBox(height: kGapItem + 4),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: kGapItem),
                      Expanded(
                        child: FilledButton(
                          key: const ValueKey('travel-pick-members-confirm'),
                          onPressed: selected.isEmpty ? null : () => Navigator.of(ctx).pop(<String>{...selected}),
                          child: const Text('确定'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: kGapItem),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _view = kTripScopeMembers;
      _memberIds
        ..clear()
        ..addAll(picked);
    });
  }

  /// 打开「城记」：城市卡片墙 / 票根册 / 城市故事（v2.0 F2.1）。
  Future<void> _openCityDiary(TravelCityMarks marks, {String? cityKey}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => TravelCityDiaryPage(
          state: widget.state,
          marks: marks,
          initialCityKey: cityKey,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// 打开「年度回顾短片」（v2.3 F4）：选成员 / 年份 / 素材 → 分镜预览 → 导出与清理。
  Future<void> _openAnnualReview() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => TravelAnnualReviewPage(
          state: widget.state,
          knownProvinceShortNames: kTravelKnownProvinceShortNames,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  /// 打开「生成足迹长图」预览弹窗（v2.0 F4.2）。
  Future<void> _openSharePreview(List<Map<String, dynamic>> trips, TravelCityMarks marks) async {
    await showTravelSharePreview(
      context,
      trips: trips,
      marks: marks,
      knownProvinceShortNames: kTravelKnownProvinceShortNames,
    );
  }

  /// 隐私说明（v2.0 F4.3）：逐条可见性 + 本 App 不采集 / 不分享实时位置。
  Future<void> _showPrivacyInfo() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final sheetCs = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              key: const ValueKey('travel-privacy-sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('足迹隐私', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: sheetCs.onSurface)),
                const SizedBox(height: 8),
                Text(
                  '· 每条行程都可以单独选择「家庭可见」或「仅自己可见」，在编辑行程时修改。\n'
                  '· LifeOS 不采集、不分享实时位置，也不会上传「最后位置」；地图上的城市来自你手动记录的行程。\n'
                  '· 生成的足迹长图只包含已记录的足迹与统计，不包含实时位置，是否分享由你决定。',
                  style: TextStyle(fontSize: 13, height: 1.55, color: sheetCs.onSurfaceVariant),
                ),
                const SizedBox(height: 14),
                FilledButton(
                  key: const ValueKey('travel-privacy-ok'),
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('知道了'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 打开某条行程的「旅行回忆」弹层。
  Future<void> _openMemories(Map<String, dynamic> trip) async {
    await showTripMemoriesSheet(context, widget.state, trip: trip);
    if (mounted) setState(() {});
  }

  void _toast(String message) {
    if (!mounted || message.trim().isEmpty) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _applyWriteResult(TripParticipantWriteResult res, String fallback) {
    _toast(res.message ?? fallback);
    if (mounted) setState(() {});
  }

  /// 回应同行邀请：确认参加 / 不接受（走 AppState 的 outbox 写路径）。
  Future<void> _respondInvite(Map<String, dynamic> trip, bool accept) async {
    final tripId = (trip['id'] ?? '').toString();
    final res = await widget.state.respondToTripInvitation(tripId, accept: accept);
    _applyWriteResult(res, accept ? '已确认参加' : '已回复：不参加');
  }

  /// 在同行名单中隐藏 / 显示我的名字。
  Future<void> _setCompanionHidden(Map<String, dynamic> trip, bool hidden) async {
    final tripId = (trip['id'] ?? '').toString();
    final res = await widget.state.setTripCompanionHidden(tripId, hidden);
    _applyWriteResult(res, hidden ? '已在同行名单中隐藏你的名字' : '已在同行名单中显示你的名字');
  }

  /// 退出这次同行（owner：保留行程，仅退出同行；其他成员：软删自己的参与者行）。
  Future<void> _leaveTrip(Map<String, dynamic> trip) async {
    final tripId = (trip['id'] ?? '').toString();
    final res = await widget.state.leaveTripCompanionship(tripId);
    _applyWriteResult(res, '已退出这次同行');
  }

  /// 退出了同行的 owner 重新加入同行（把自己的参与者行恢复为 confirmed）。
  Future<void> _rejoinTrip(Map<String, dynamic> trip) async {
    final tripId = (trip['id'] ?? '').toString();
    final res = await widget.state.respondToTripInvitation(tripId, accept: true);
    _applyWriteResult(res, '已重新加入同行');
  }

  // ---------------------------------------------------------------------------
  // v1.8 地图 ↔ 抽屉 联动
  // ---------------------------------------------------------------------------

  /// 把抽屉展开到指定档位（16% / 45% / 88%）。
  void _expandSheet(double target) {
    if (!_sheetController.isAttached) return;
    final clamped = target.clamp(kTravelSheetCollapsed, kTravelSheetFull).toDouble();
    if (widget.disableMapAnimations) {
      // 测试环境：直接跳档，避免 sheet 回弹动画留下 pending timer。
      _sheetController.jumpTo(clamped);
    } else {
      _sheetController.animateTo(clamped, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final sc = _innerScroll;
      if (mounted && sc != null && sc.hasClients) {
        try {
          sc.jumpTo(0);
        } catch (_) {}
      }
    });
  }

  /// 点击城市（地图 Pin / 城市清单）：选中该城 → 展开抽屉到 88% 展示城市故事。
  void _focusCity(TravelCityMark city) {
    setState(() => _selectedCityKey = city.key);
    _expandSheet(kTravelSheetFull);
  }

  /// 地图 Pin 点击：地图已在 TravelInteractiveMap 内 move 居中放大，这里只联动抽屉。
  void _onMapCityTap(TravelCityMark city) {
    _focusCity(city);
  }

  /// 城市清单里点未定位城市（无坐标）：不移动地图，只展开该城故事。
  void _onUnlocatedCityTap(TravelCityMark city) {
    _focusCity(city);
  }

  /// 城市清单 chip：先让地图居中放大到该城，再展开故事。
  /// 只有高德图层（flutter_map）需要 WGS-84 → GCJ-02 纠偏；自绘足迹视图 / 街道图 /
  /// 3D 地球通过 selectedCityKey 联动（街道图相机直接用 WGS-84，足迹视图高亮+平移，
  /// 3D 地球相机飞越）。
  void _onCityChipTap(TravelCityMark city) {
    _focusCity(city);
  }

  /// F2 时间轴 / 行程卡 → 地图镜头联动：聚焦该行程所在城市（有坐标时平移放大，
  /// 无坐标时打开城市故事）；不依赖照片，缺照片也可正常浏览。
  void _locateTripOnMap(Map<String, dynamic> trip) {
    final rowId = tripRowId(trip);
    final marks = _lastMarks;
    TravelCityMark? mark;
    if (marks != null) {
      for (final c in marks.all) {
        if (c.trips.any((t) => tripRowId(t) == rowId)) {
          mark = c;
          break;
        }
      }
    }
    if (mark == null) {
      _toast('这段行程还没有可定位的城市');
      return;
    }
    final target = mark;
    if (!target.located) {
      _focusCity(target);
      _toast('${target.name} 还没有坐标，先看看城市故事');
      return;
    }
    setState(() {
      _selectedCityKey = target.key;
      _sphereMode = false; // 时间轴「定位」直接展开平面地图层
    });
    // 收起抽屉露出地图，镜头由地图组件按 selectedCityKey 平移 / 飞越。
    _expandSheet(kTravelSheetCollapsed);
  }

  /// 球面 ↔ 平面地图切换（筛选状态 _view/_memberIds/_year 不变）。
  void _setSphereMode(bool sphere) {
    if (_sphereMode == sphere) return;
    setState(() => _sphereMode = sphere);
  }

  /// 相册回填：选原图本地解析 EXIF 定位，聚类成行程草稿确认后点亮。
  Future<void> _openAlbumBackfill() async {
    final created = await showTravelAlbumBackfill(context, widget.state);
    if (!mounted) return;
    if (created != null && created > 0) {
      _toast('相册回填完成，点亮了 $created 段行程');
      setState(() {});
    }
  }

  /// 球面 / 平面切换胶囊：球面时「展开平面地图」，平面时「缩回球面」。
  /// 球面层为固定夜灯底，胶囊用深色玻璃与页面融合；平面层跟随主题。
  Widget _buildSphereToggle(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final onSphere = _sphereMode;
    final bg = onSphere
        ? TravelNightPalette.bubbleBg
        : cs.surface.withValues(alpha: 0.94);
    final fg = onSphere ? TravelNightPalette.bubbleText : cs.onSurface;
    final iconColor = onSphere ? TravelNightPalette.dot : cs.primary;
    return Material(
      color: bg,
      elevation: 2,
      shadowColor: TravelNightPalette.shadow.withValues(alpha: 0.35),
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('travel-sphere-toggle'),
        borderRadius: BorderRadius.circular(999),
        onTap: () => _setSphereMode(!_sphereMode),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: onSphere
                  ? TravelNightPalette.bubbleBorder
                  : cs.outlineVariant.withValues(alpha: 0.6),
              width: 0.8,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _sphereMode ? Icons.map_outlined : Icons.public_rounded,
                size: 15,
                color: iconColor,
              ),
              const SizedBox(width: 5),
              Text(
                _sphereMode ? '展开平面地图' : '缩回球面',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _closeCityStory() {
    setState(() => _selectedCityKey = null);
  }

  void _handleStyleChanged(TravelMapStyle style) {
    _activeStyle = style;
    if (style.isOffline && !_offlineNoticeShown && mounted) {
      _offlineNoticeShown = true;
      _toast('已切换到离线矢量地图，不消耗流量');
    }
  }

  Future<void> _showMapHelp() async {
    final cs = Theme.of(context).colorScheme;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('地图怎么看'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('打开足迹先看到球面：拖动可小幅旋转，点城市气泡看城市故事；点右上角「展开平面地图」或双指放大球面，进入平面地图层，点「缩回球面」返回。', style: TextStyle(fontSize: 13.5, height: 1.5, color: cs.onSurface)),
              const SizedBox(height: 10),
              Text('球面是伪 3D 夜灯呈现：已点亮省份暖色发光、城市光点与弧线、气泡错层排布不重叠；平面层与球面同色系并跟随主题，点城市照片钉查看城市故事，省名会按缩放自动避让。相册回填可选原图，本地识别照片定位自动生成行程草稿。', style: TextStyle(fontSize: 13.5, height: 1.5, color: cs.onSurface)),
              const SizedBox(height: 10),
              Text('点击城市图钉，地图会飞入居中并展开底部抽屉到 88%，展示该城市的故事、照片与行程。', style: TextStyle(fontSize: 13.5, height: 1.5, color: cs.onSurface)),
              const SizedBox(height: 10),
              Text('平面层右上角「图层」可切换：足迹平面图（默认）、暗夜发光、街道图（OpenFreeMap 矢量，缩放依然清晰）、高德矢量（中文地名兜底）、卫星图、离线地图。高德底图会做 GCJ-02 纠偏，街道图与足迹视图直接使用 WGS-84 原始坐标，落点不会因换底图而偏移。没网时高德瓦片加载失败会自动降级为离线地图，点「重试在线底图」可恢复。', style: TextStyle(fontSize: 13.5, height: 1.5, color: cs.onSurface)),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('知道了')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final allTrips = state.trips;
    // 家庭里是否还有任何行程（决定抽屉里显示「点亮第一座城市」还是「当前筛选为空」）。
    final hasAnyTripsInAll = allTrips.isNotEmpty;
    // 年份失效（换视图/数据变化）时按「全部年份」处理。
    final probe = deriveTripScope(TripScopeFilter(
      trips: allTrips,
      participants: state.tripParticipants,
      members: state.familyMembers,
      currentMemberId: state.currentMember?['id']?.toString(),
      view: _view,
      memberIds: _memberIds,
      today: DateTime.now(),
    ));
    final selectedYear = (_year != null && probe.availableYears.contains(_year)) ? _year : null;
    final result = deriveTripScope(TripScopeFilter(
      trips: allTrips,
      participants: state.tripParticipants,
      memories: state.tripMemories,
      members: state.familyMembers,
      currentMemberId: state.currentMember?['id']?.toString(),
      view: _view,
      memberIds: _memberIds,
      year: selectedYear,
      today: DateTime.now(),
    ));
    final trips = result.trips;
    // F3：家庭合计按去重后的行程计算（同行家人不重复累计）；地图 / 统计 / 回忆共用同一集合。
    final occurred = dedupeTripsForTotals(result.occurredTrips);
    // 回忆只保留父行程在当前可见集合内的记录（撤回 / 切换视图 / 年份后同步重算）。
    final visibleTripIds = <String>{for (final t in trips) tripRowId(t)};
    final visibleMemories = <Map<String, dynamic>>[
      for (final m in state.tripMemories)
        if (visibleTripIds.contains((m['trip_id'] ?? '').toString())) m,
    ];
    // v1.8：当前筛选视图下是否有可见行程 —— 决定地图上的「+ 点亮」与 FAB 是否出现。
    final hasAnyTrips = occurred.isNotEmpty;
    final summary = summarizeTrips(occurred, kTravelKnownProvinceShortNames);
    final groups = _groupTripsByYear(trips);
    final client = state.client;
    final memoryCounts = <String, int>{};
    for (final m in visibleMemories) {
      final d = m['deleted_at'];
      if (d != null && d.toString().trim().isNotEmpty && d.toString().trim() != '0') continue;
      final tid = (m['trip_id'] ?? '').toString();
      memoryCounts[tid] = (memoryCounts[tid] ?? 0) + 1;
    }
    final marks = buildTravelCityMarks(trips: occurred, knownProvinceShortNames: kTravelKnownProvinceShortNames);
    _lastMarks = marks;
    final now = DateTime.now();
    final visitStats = computeTravelStats(occurred, knownProvinceShortNames: kTravelKnownProvinceShortNames);
    final insights = buildTravelInsights(
      occurred,
      now,
      knownProvinceShortNames: kTravelKnownProvinceShortNames,
      memories: visibleMemories,
    );
    final timelineItems = buildTravelTimeline(trips, visibleMemories);
    // 入口即球（伪 3D 球面）；平面地图懒加载，展开后才创建 MapLibre 等图层。
    final sphereActive = _sphereMode;
    TravelCityMark? selectedCity;
    if (_selectedCityKey != null) {
      for (final c in marks.all) {
        if (c.key == _selectedCityKey) {
          selectedCity = c;
          break;
        }
      }
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 默认新平面图；initialStyle 仅用于测试 / 强制指定图层。
    final baseStyle = widget.initialStyle ?? TravelMapStyle.footprint;
    // 球面层固定夜空底；平面层背景由平面图自身铺满，脚手架底色只作过渡衬底。
    final scaffoldBg = sphereActive
        ? TravelNightPalette.backdropBottom
        : Theme.of(context).colorScheme.surface;
    final topPad = MediaQuery.paddingOf(context).top + kToolbarHeight;

    // 防止在 build 期间直接 sync 触发 setState：移除已不存在的选中城市（筛选切换后）。
    if (_selectedCityKey != null && selectedCity == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectedCityKey != null) {
          setState(() => _selectedCityKey = null);
        }
      });
    }

    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: scaffoldBg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: IconThemeData(
          color: sphereActive
              ? TravelNightPalette.bubbleText
              : Theme.of(context).colorScheme.onSurface,
        ),
        title: Text(
          '足迹',
          style: sphereActive
              ? const TextStyle(color: TravelNightPalette.bubbleText)
              : null,
        ),
        actions: [
IconButton(tooltip:'导入行程',icon:const Icon(Icons.add_road),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>TripImportPage(state:widget.state)))),
IconButton(tooltip:'家庭相册',icon:const Icon(Icons.photo_library_outlined,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>FamilyAlbumPage(state:widget.state)))),
          IconButton(
            key: const ValueKey('travel-city-diary-appbar'),
            tooltip: '城记',
            onPressed: () => _openCityDiary(marks),
            icon: Icon(Icons.menu_book_rounded, color: sphereActive ? TravelNightPalette.bubbleText : (dark ? Colors.white : const Color(0xFF0F172A))),
          ),
          IconButton(
            key: const ValueKey('travel-map-help'),
            tooltip: '地图怎么看',
            onPressed: _showMapHelp,
            icon: Icon(Icons.help_outline_rounded, color: sphereActive ? TravelNightPalette.bubbleText : (dark ? Colors.white : const Color(0xFF0F172A))),
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: AnimatedSwitcher(
              duration: widget.disableMapAnimations
                  ? Duration.zero
                  : const Duration(milliseconds: 460),
              switchInCurve: Curves.easeInOutCubic,
              switchOutCurve: Curves.easeInOutCubic,
              transitionBuilder: (child, animation) {
                // 球摊平 / 缩回球：只动缩放与透明度，不重绘纹理，保证过渡流畅。
                final scale = Tween<double>(begin: 0.96, end: 1.0).animate(animation);
                return FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(scale: scale, child: child),
                );
              },
              child: sphereActive
                  ? TravelSphereView(
                      key: const ValueKey('travel-sphere-card'),
                      marks: marks,
                      litProvinces: summary.litProvinces,
                      selectedCityKey: _selectedCityKey,
                      onCityTap: _onMapCityTap,
                      onExpand: () => _setSphereMode(false),
                      disableAnimations: widget.disableMapAnimations,
                      memberId: state.currentMember?['id']?.toString(),
                    )
                  : TravelInteractiveMap(
                      key: const ValueKey('travel-map-card'),
                      state: state,
                      trips: occurred,
                      knownProvinceShortNames: kTravelKnownProvinceShortNames,
                      onCityTap: _onMapCityTap,
                      onAddTrip: () => _openEditor(),
                      initialStyle: widget.initialStyle,
                      onStyleChanged: _handleStyleChanged,
                      enableTileLayer: widget.enableTileLayer,
                      disableAnimations: widget.disableMapAnimations,
                      selectedCityKey: _selectedCityKey,
                      year: selectedYear,
                    ),
            ),
          ),
          Positioned(
            right: 12,
            top: topPad + 6,
            child: _buildSphereToggle(context),
          ),
          // 顶部渐变遮罩：保证 AppBar 标题与地图控件在任意底图上可读；不拦截任何地图手势。
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            height: topPad + 64,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: dark ? 0.42 : 0.14),
                      Colors.black.withValues(alpha: 0.0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          DraggableScrollableSheet(
            key: const ValueKey('travel-sheet'),
            controller: _sheetController,
            initialChildSize: kTravelSheetCollapsed,
            minChildSize: kTravelSheetCollapsed,
            maxChildSize: kTravelSheetFull,
            snap: true,
            snapSizes: const <double>[kTravelSheetHalf, kTravelSheetFull],
            builder: (context, scrollController) {
              _innerScroll = scrollController;
              return _buildSheet(
                context,
                scrollController,
                state: state,
                client: client,
                hasAnyTrips: hasAnyTrips,
                hasAnyTripsInAll: hasAnyTripsInAll,
                result: result,
                summary: summary,
                selectedYear: selectedYear,
                probeYears: probe.availableYears,
                groups: groups,
                marks: marks,
                memoryCounts: memoryCounts,
                selectedCity: selectedCity,
                insights: insights,
                visitStats: visitStats,
                timelineItems: timelineItems,
              );
            },
          ),
          if (hasAnyTrips)
            Positioned.fill(
              child: AnimatedBuilder(
                animation: _sheetController,
                builder: (context, child) {
                  double extent = kTravelSheetCollapsed;
                  if (_sheetController.isAttached) {
                    final s = _sheetController.size;
                    if (s.isFinite && s > 0) extent = s;
                  }
                  final h = MediaQuery.sizeOf(context).height;
                  // 抽屉收起 / 半展开：FAB 悬浮在抽屉顶边上方；全展开：回到右下角（标准 FAB 位）。
                  final bottom = extent <= 0.6 ? h * extent + 12 : 20 + MediaQuery.viewPaddingOf(context).bottom;
                  return Stack(
                    children: [
                      Positioned(right: 16, bottom: bottom, child: child!),
                    ],
                  );
                },
                child: FilledButton.tonalIcon(
                  key: const ValueKey('travel-fab'),
                  onPressed: () => _openEditor(),
                  icon: const Icon(Icons.add_location_alt_outlined, size: 16),
                  label: const Text('点亮城市'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                    elevation: 2,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // v1.8 底部抽屉（16% 收起 / 45% 半展开 / 88% 全展开）
  // ---------------------------------------------------------------------------

  Widget _buildSheet(
    BuildContext context,
    ScrollController scrollController, {
    required AppState state,
    required LifeOsApiClient client,
    required bool hasAnyTrips,
    required bool hasAnyTripsInAll,
    required TripScopeResult result,
    required FootprintSummary summary,
    required int? selectedYear,
    required List<int> probeYears,
    required List<_TripYearGroup> groups,
    required TravelCityMarks marks,
    required Map<String, int> memoryCounts,
    required TravelCityMark? selectedCity,
    required TravelInsights insights,
    required TravelStats visitStats,
    required List<TravelTimelineItem> timelineItems,
  }) {
    final cs = Theme.of(context).colorScheme;
    final radius = BorderRadius.vertical(top: Radius.circular(28));
    final years = <int>{
      for (final g in groups)
        if (g.year > 0) g.year,
      ...probeYears,
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    final trips = result.trips;
    final total = 34;
    final ratio = (summary.litProvinceCount / total).clamp(0.0, 1.0).toDouble();
    final percent = (ratio * 100).round();

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(color: Colors.black.withValues(alpha: 0.2), blurRadius: 26, offset: const Offset(0, -8)),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Material(
          color: cs.surface,
          child: ListView(
            key: const ValueKey('travel-sheet-scroll'),
            controller: scrollController,
            padding: EdgeInsets.zero,
            physics: const ClampingScrollPhysics(),
            children: [
              // 拖动把手：点按在 收起 → 半展开 → 全展开 → 收起 间切换。
              GestureDetector(
                key: const ValueKey('travel-sheet-handle'),
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  final cur = _sheetController.isAttached ? _sheetController.size : kTravelSheetCollapsed;
                  final double target;
                  if (cur < kTravelSheetHalf - 0.02) {
                    target = kTravelSheetHalf;
                  } else if (cur < kTravelSheetFull - 0.02) {
                    target = kTravelSheetFull;
                  } else {
                    target = kTravelSheetCollapsed;
                  }
                  _expandSheet(target);
                },
                child: SizedBox(
                  height: 24,
                  child: Center(
                    child: Container(
                      width: 42,
                      height: 4.5,
                      decoration: BoxDecoration(
                        color: cs.onSurfaceVariant.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ),
              ),
              // 概览行：点亮 N 省 M 城 + 进度环。
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Row(
                  key: const ValueKey('travel-sheet-summary'),
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '点亮 ${summary.litProvinceCount} 省 · ${summary.cityCount} 城',
                            key: const ValueKey('travel-sheet-summary-title'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900, height: 1.25, color: cs.onSurface),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            hasAnyTripsInAll
                                ? '已点亮 ${summary.cityCount} 座城市 · ${summary.tripCount} 段行程 · 上滑看时间轴'
                                : '记录一次旅行，点亮你的第一座城市',
                            key: const ValueKey('travel-sheet-summary-sub'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 42,
                      height: 42,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox.expand(
                            child: CircularProgressIndicator(
                              key: const ValueKey('travel-sheet-ring'),
                              value: ratio,
                              strokeWidth: 4.5,
                              strokeCap: StrokeCap.round,
                              backgroundColor: cs.primary.withValues(alpha: 0.14),
                              valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                            ),
                          ),
                          Text(
                            '$percent%',
                            key: const ValueKey('travel-sheet-percent'),
                            style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w900, color: cs.primary),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              _ScopeFilterBar(
                view: _view,
                year: selectedYear,
                years: years,
                onViewTap: (v) => setState(() {
                  _view = v;
                  if (v != kTripScopeMembers) _selectedCityKey = null;
                }),
                onPickMembers: _pickMembers,
                onYearTap: (y) => setState(() {
                  _year = y;
                  _selectedCityKey = null;
                }),
              ),
              const SizedBox(height: kGapItem + 2),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _TravelStatsBar(
                  summary: summary,
                  sharedCityNames: result.sharedCityNames,
                  togetherCount: result.togetherCount,
                ),
              ),
              const SizedBox(height: kGapItem + 1),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _buildQuickActions(context, result, marks),
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _buildInsightsCard(context, insights, visitStats),
              ),
              if (result.invitations.isNotEmpty) ...[
                const SizedBox(height: kGapItem + 2),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final inv in result.invitations) _buildInviteCard(context, inv)],
                  ),
                ),
              ],
              if (marks.all.isNotEmpty) ...[
                const SizedBox(height: kGapItem + 2),
                _buildCityStrip(context, marks, selectedCity?.key),
              ],
              const SizedBox(height: kGapItem),
              if (selectedCity != null)
                _buildCityStory(context, selectedCity, client, result, memoryCounts)
              else if (!hasAnyTripsInAll)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  child: AppCard(
                    padding: const EdgeInsets.symmetric(horizontal: kGapCard, vertical: 24),
                    child: AppEmptyState(
                      key: const ValueKey('travel-empty'),
                      icon: Icons.explore_outlined,
                      title: '还没有点亮任何城市',
                      message: '去过的地方，值得一张会发光的地图。从最近的一次出发开始吧。',
                      actionLabel: '点亮第一座城市',
                      onAction: () => _openEditor(),
                    ),
                  ),
                )
              else if (trips.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: _buildScopeEmpty(context, result, selectedYear),
                )
              else if (_timelineMode)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 108),
                  child: _buildTimelineView(context, timelineItems, client, result, memoryCounts, trips),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 108),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final group in groups) _buildYearGroup(context, group, client, result, memoryCounts),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _kmText(double km) {
    if (km <= 0) return '0';
    return km >= 100 ? km.round().toString() : km.toStringAsFixed(1);
  }

  /// v2.0 快捷入口：城记 / 时间轴开关 / 生成足迹长图 / 隐私说明。
  Widget _buildQuickActions(BuildContext context, TripScopeResult result, TravelCityMarks marks) {
    final cs = Theme.of(context).colorScheme;
    Widget action({
      required Key key,
      required IconData icon,
      required String label,
      required VoidCallback onTap,
      bool active = false,
    }) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Material(
          color: active ? cs.primary : cs.surfaceContainerHighest.withValues(alpha: 0.62),
          borderRadius: BorderRadius.circular(999),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: key,
            borderRadius: BorderRadius.circular(999),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14, color: active ? cs.onPrimary : cs.onSurfaceVariant),
                  const SizedBox(width: 3),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: active ? cs.onPrimary : cs.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return SizedBox(
      key: const ValueKey('travel-quick-actions'),
      height: 32,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          action(
            key: const ValueKey('travel-city-diary-btn'),
            icon: Icons.menu_book_rounded,
            label: '城记',
            onTap: () => _openCityDiary(marks),
          ),
          action(
            key: const ValueKey('travel-timeline-toggle'),
            icon: Icons.timeline_rounded,
            label: _timelineMode ? '年份视图' : '时间轴',
            active: _timelineMode,
            onTap: () => setState(() => _timelineMode = !_timelineMode),
          ),
          action(
            key: const ValueKey('travel-share-long-image'),
            icon: Icons.share_outlined,
            label: '生成长图',
            onTap: () => _openSharePreview(result.occurredTrips, marks),
          ),
          action(
            key: const ValueKey('travel-annual-film-btn'),
            icon: Icons.movie_filter_outlined,
            label: '年度短片',
            onTap: _openAnnualReview,
          ),
          action(
            key: const ValueKey('travel-album-backfill-btn'),
            icon: Icons.photo_library_outlined,
            label: '相册回填',
            onTap: _openAlbumBackfill,
          ),
          action(
            key: const ValueKey('travel-privacy-btn'),
            icon: Icons.privacy_tip_outlined,
            label: '隐私',
            onTap: _showPrivacyInfo,
          ),
        ],
      ),
    );
  }

  /// v2.0 足迹洞察卡：年度回顾 + 去年今天（若有）+ 统计升级（国家 / 停留 / 最远 / 交通分布等）。
  Widget _buildInsightsCard(BuildContext context, TravelInsights insights, TravelStats stats) {
    final cs = Theme.of(context).colorScheme;
    final f = insights.yearFarthest;
    final yearLine = insights.hasYearTrips
        ? '${insights.year} 年：去了 ${insights.yearProvinceCount} 省 ${insights.yearCityCount} 城'
            '${insights.yearStayDays > 0 ? ' · 停留 ${insights.yearStayDays} 天' : ''}'
            '${f.hasValue ? ' · 最远 ${f.fromCity}→${f.toCity} ${_kmText(f.km)} km' : ''}'
            '${insights.yearLongestStayCity.isNotEmpty ? ' · 停留最久 ${insights.yearLongestStayCity} ${insights.yearLongestStayDays} 天' : ''}'
        : '${insights.year} 年还没有足迹，去点亮下一座城吧';
    final longestCity = stats.longestStayCity.isEmpty ? '-' : stats.longestStayCity;
    final overallLine = '共 ${stats.provinceCount} 省 ${stats.cityCount} 城 · ${stats.countryCount} 国'
        ' · 停留 ${stats.totalStayDays} 天 · 最长停留 $longestCity ${stats.longestStayDays} 天'
        ' · 最长连续出行 ${stats.longestStreakDays} 天'
        ' · 交通 飞机${stats.transportCount('plane')}/火车${stats.transportCount('train')}/自驾${stats.transportCount('car')}/其他${stats.transportCount('other')}'
        ' · 里程/最远为估算';
    final onThis = insights.onThisDay.isEmpty ? null : insights.onThisDay.first;
    return Container(
      key: const ValueKey('travel-insights-card'),
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.auto_awesome_outlined, size: 13, color: cs.primary),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  yearLine,
                  key: const ValueKey('travel-insights-year-line'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, height: 1.35, fontWeight: FontWeight.w700, color: cs.onSurface),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            overallLine,
            key: const ValueKey('travel-stats-insights'),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, height: 1.35, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            '$kTravelBasemapSourceNote · $kTravelCityCoordSourceNote · $kTravelMileageEstimateNote',
            key: const ValueKey('travel-data-source-note'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 9.5, height: 1.3, color: cs.onSurfaceVariant.withValues(alpha: 0.85)),
          ),
          if (onThis != null) ...[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.history_rounded, size: 13, color: cs.tertiary),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    '去年今天 · ${onThis.summary}',
                    key: const ValueKey('travel-insights-onthisday'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, height: 1.35, fontWeight: FontWeight.w700, color: cs.tertiary),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// v2.0 时间轴视图：按日期倒序的行程 + 旅行回忆（与默认年份分组可切换）。
  Widget _buildTimelineView(
    BuildContext context,
    List<TravelTimelineItem> items,
    LifeOsApiClient client,
    TripScopeResult result,
    Map<String, int> memoryCounts,
    List<Map<String, dynamic>> trips,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tripById = <String, Map<String, dynamic>>{
      for (final t in trips) tripRowId(t): t,
    };
    String dateText(DateTime? d) => d == null
        ? '日期待补'
        : '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final meId = (widget.state.currentMember?['id'] ?? '').toString().trim();
    return Column(
      key: const ValueKey('travel-timeline-view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, top: 4, bottom: 8),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(2)),
              ),
              const SizedBox(width: 8),
              Text(
                '时间轴',
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: cs.onSurface),
              ),
              const SizedBox(width: 8),
              Text(
                '${items.length} 条记录',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        for (final item in items)
          Padding(
            padding: const EdgeInsets.only(bottom: kGapItem + 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: 2, bottom: 5),
                  child: Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: item.kind == 'trip' ? cs.primary : cs.tertiary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        dateText(item.date),
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        item.kind == 'trip' ? '行程' : '回忆',
                        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (item.kind == 'trip' && item.trip != null)
                  Builder(builder: (_) {
                    final trip = item.trip!;
                    final rowId = tripRowId(trip);
                    final isLegacy = result.isLegacy(rowId);
                    final myStatus = meId.isEmpty ? '' : result.participantStatusOf(rowId, meId);
                    final isOwner = meId.isNotEmpty && tripOwnerIdOf(trip) == meId;
                    final pendingNames = isLegacy ? const <String>[] : result.invitedNamesOf(rowId);
                    return _TravelTripCard(state:widget.state,trip: trip,
                      client: client,
                      companions: result.companionsOf(rowId),
                      isPlanned: result.isPlannedTrip(rowId),
                      isLegacy: isLegacy,
                      memoriesCount: memoryCounts[rowId] ?? 0,
                      myStatus: myStatus,
                      isMyTripOwner: isOwner,
                      pendingInviteNames: pendingNames,
                      hiddenByMe: meId.isNotEmpty && widget.state.isTripCompanionHidden(rowId),
                      onSetHidden: (hidden) => _setCompanionHidden(trip, hidden),
                      onLeaveTrip: () => _leaveTrip(trip),
                      onRejoinTrip: () => _rejoinTrip(trip),
                      onEdit: () => _openEditor(existing: trip),
                      onOpenMemories: () => _openMemories(trip),
                      onLocate: () => _locateTripOnMap(trip),
                    );
                  })
                else if (item.kind == 'memory' && item.memory != null)
                  Builder(builder: (_) {
                    final m = item.memory!;
                    final mid = (m['id'] ?? '').toString();
                    final content = (m['content'] ?? '').toString().trim();
                    final trip = tripById[(m['trip_id'] ?? '').toString()];
                    final from = trip == null ? '' : tripDisplayTitle(trip);
                    return AppCard(
                      key: ValueKey('travel-timeline-memory-$mid'),
                      padding: const EdgeInsets.all(kGapCard + 2),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.photo_album_outlined, size: 14, color: cs.tertiary),
                              const SizedBox(width: 5),
                              Expanded(
                                child: Text(
                                  from.isEmpty ? '旅行回忆' : '旅行回忆 · $from',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 5),
                          Text(
                            content,
                            style: TextStyle(fontSize: 13.5, height: 1.45, color: cs.onSurface),
                          ),
                        ],
                      ),
                    );
                  }),
              ],
            ),
          ),
      ],
    );
  }

  /// 城市清单（横向 chips）：已定位城市带定位图标，点击后地图飞入并展开城市故事；
  /// 无坐标城市也在这里（不丢总数），只展开故事、不上图。
  Widget _buildCityStrip(BuildContext context, TravelCityMarks marks, String? selectedKey) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      key: const ValueKey('travel-city-strip'),
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          for (final city in marks.all)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Builder(builder: (ctx) {
                final selected = city.key == selectedKey;
                return Material(
                  color: selected ? cs.primary : cs.surfaceContainerHighest.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: ValueKey((city.located ? 'travel-city-chip-' : 'travel-city-unlocated-') + city.key),
                    borderRadius: BorderRadius.circular(999),
                    onTap: city.located ? () => _onCityChipTap(city) : () => _onUnlocatedCityTap(city),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            city.located ? Icons.place_rounded : Icons.location_off_outlined,
                            size: 14,
                            color: selected ? cs.onPrimary : cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            city.name,
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: selected ? cs.onPrimary : cs.onSurface),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
        ],
      ),
    );
  }

  /// 城市故事：照片墙 + 该城全部行程（沿用 _TravelTripCard 的编辑 / 同行 / 回忆回调）+ 添加行程。
  Widget _buildCityStory(
    BuildContext context,
    TravelCityMark city,
    LifeOsApiClient client,
    TripScopeResult result,
    Map<String, int> memoryCounts,
  ) {
    final cs = Theme.of(context).colorScheme;
    final photos = city.photos;
    return Padding(
      key: const ValueKey('travel-city-story'),
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '城市故事 · ${city.province.isEmpty ? '足迹' : city.province}',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: cs.primary, letterSpacing: 0.2),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      city.name,
                      key: const ValueKey('travel-city-story-name'),
                      style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, height: 1.2, color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${city.tripCount} 段行程 · ${photos.length} 张照片${city.located ? '' : ' · 待补充坐标（暂不上图）'}',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '去过 ${city.visitCount} 次 · 累计停留 ${city.stayDays} 天'
                      '${city.visitTypes.isEmpty ? '' : ' · ${city.visitTypes.map(visitTypeLabel).join('/')}'}',
                      key: const ValueKey('travel-city-visit-summary'),
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.primary),
                    ),
                  ],
                ),
              ),
              TextButton.icon(
                key: const ValueKey('travel-city-story-back'),
                onPressed: _closeCityStory,
                icon: const Icon(Icons.grid_view_rounded, size: 15),
                label: const Text('全部足迹'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          if (photos.isNotEmpty) ...[
            const SizedBox(height: 12),
            SizedBox(
              height: 116,
              child: ListView.separated(
                key: const ValueKey('travel-city-photos'),
                scrollDirection: Axis.horizontal,
                itemCount: photos.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (ctx, i) => ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: SizedBox(
                    width: 150,
                    height: 116,
                    child: PlaceImage(url: photos[i], client: client, fit: BoxFit.cover),
                  ),
                ),
              ),
            ),
          ] else ...[
            // F2：缺照片时的占位，不影响城市故事 / 行程浏览。
            const SizedBox(height: 12),
            Container(
              key: const ValueKey('travel-city-photo-placeholder'),
              height: 60,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.photo_outlined, size: 18, color: cs.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Text('还没有照片，照片墙先留白', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          for (final trip in city.trips)
            _buildTripCard(context, trip: trip, client: client, result: result, memoryCounts: memoryCounts),
          const SizedBox(height: 2),
          OutlinedButton.icon(
            key: const ValueKey('travel-city-add-trip'),
            onPressed: () => _openEditor(),
            icon: const Icon(Icons.add_location_alt_outlined, size: 18),
            label: Text(city.located ? '添加行程到${city.name}' : '添加行程'),
          ),
        ],
      ),
    );
  }

  /// 单张行程卡（城市故事里复用；时间轴里的版本由 _buildYearGroup 带时间线圆点渲染）。
  Widget _buildTripCard(
    BuildContext context, {
    required Map<String, dynamic> trip,
    required LifeOsApiClient client,
    required TripScopeResult result,
    required Map<String, int> memoryCounts,
  }) {
    final rowId = tripRowId(trip);
    final meId = (widget.state.currentMember?['id'] ?? '').toString().trim();
    final isLegacy = result.isLegacy(rowId);
    final myStatus = meId.isEmpty ? '' : result.participantStatusOf(rowId, meId);
    final isOwner = meId.isNotEmpty && tripOwnerIdOf(trip) == meId;
    final pendingNames = isLegacy ? const <String>[] : result.invitedNamesOf(rowId);
    return Padding(
      padding: const EdgeInsets.only(bottom: kGapItem + 2),
      child: _TravelTripCard(state:widget.state,trip: trip,
        client: client,
        companions: result.companionsOf(rowId),
        isPlanned: result.isPlannedTrip(rowId),
        isLegacy: isLegacy,
        memoriesCount: memoryCounts[rowId] ?? 0,
        myStatus: myStatus,
        isMyTripOwner: isOwner,
        pendingInviteNames: pendingNames,
        hiddenByMe: meId.isNotEmpty && widget.state.isTripCompanionHidden(rowId),
        onSetHidden: (hidden) => _setCompanionHidden(trip, hidden),
        onLeaveTrip: () => _leaveTrip(trip),
        onRejoinTrip: () => _rejoinTrip(trip),
        onEdit: () => _openEditor(existing: trip),
        onOpenMemories: () => _openMemories(trip),
        onLocate: () => _locateTripOnMap(trip),
      ),
    );
  }

  /// 视图 / 年份筛选后为空的提示（区分 我 / 选成员 / 年份 / 全家）。
  /// v1.7 同行邀请卡：家人把我选为同行家人后，我在这里确认参加或不接受。
  /// 邀请来自所有可见行程（不受当前视图 / 年份筛选影响），避免切到「我」时看不到邀请。
  Widget _buildInviteCard(BuildContext context, TripInvitation inv) {
    final cs = Theme.of(context).colorScheme;
    final trip = inv.trip;
    final tripId = inv.tripId;
    final who = inv.inviterName.trim();
    final city = tripCityName(trip);
    final dateText = formatTripDateRange(
      (trip['start_date'] ?? '').toString(),
      (trip['end_date'] ?? '').toString(),
    );
    final title = tripDisplayTitle(trip);
    final sub = [city, dateText].where((s) => s.trim().isNotEmpty).join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: kGapItem),
      child: AppCard(
        key: ValueKey('travel-invite-$tripId'),
        padding: const EdgeInsets.all(kGapCard + 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.mark_email_unread_outlined, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    who.isEmpty ? '有家人邀请你确认一起参加这段行程' : '$who 邀请你确认一起参加这段行程',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, height: 1.3, color: cs.onSurface),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              sub.isEmpty ? title : '$title · $sub',
              style: TextStyle(fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 2),
            Text(
              '确认后才会把你算进这段行程的同行人',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton(
                  key: ValueKey('travel-invite-accept-$tripId'),
                  onPressed: () => _respondInvite(trip, true),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                  child: const Text('确认参加'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  key: ValueKey('travel-invite-decline-$tripId'),
                  onPressed: () => _respondInvite(trip, false),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                  child: const Text('不接受'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScopeEmpty(BuildContext context, TripScopeResult result, int? year) {
    final String title;
    final String message;
    final IconData icon;
    String? actionLabel;
    VoidCallback? onAction;
    if (year != null) {
      title = '$year 年还没有足迹';
      message = '换个年份看看，或把这段旅程记到这一年。';
      icon = Icons.event_note_outlined;
      actionLabel = '点亮城市';
      onAction = _openEditor;
    } else if (_view == kTripScopeMine) {
      title = '还没有属于你的行程';
      message = '新建一趟「仅自己」的旅行，或让家人在行程里把你选为同行家人。';
      icon = Icons.luggage_outlined;
      actionLabel = '记录我的旅程';
      onAction = _openEditor;
    } else if (_view == kTripScopeMembers) {
      if (_memberIds.isEmpty) {
        title = '先选择要看的家人';
        message = '从上方「选成员」里勾选一位或多位家人。';
        icon = Icons.group_add_outlined;
        actionLabel = '选成员';
        onAction = _pickMembers;
      } else {
        title = '所选家人还没有足迹';
        message = '他们还没有任何行程，或这些行程还没有同步过来。';
        icon = Icons.group_outlined;
        actionLabel = '点亮城市';
        onAction = _openEditor;
      }
    } else {
      title = '还没有可以展示的家庭足迹';
      message = '当前筛选下没有家人可见的行程。';
      icon = Icons.explore_outlined;
      actionLabel = '点亮城市';
      onAction = _openEditor;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: AppCard(
        key: const ValueKey('travel-scope-empty'),
        padding: const EdgeInsets.symmetric(horizontal: kGapCard, vertical: 16),
        child: AppEmptyState(
          icon: icon,
          title: title,
          message: message,
          actionLabel: actionLabel,
          onAction: onAction,
        ),
      ),
    );
  }

  Widget _buildYearGroup(
    BuildContext context,
    _TripYearGroup group,
    LifeOsApiClient client,
    TripScopeResult result,
    Map<String, int> memoryCounts,
  ) {
    final cs = Theme.of(context).colorScheme;
    final label = group.year == 0 ? '日期待补' : '${group.year} 年';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, top: 4, bottom: 8),
          child: Row(
            children: [
              Container(
                width: 4,
                height: 16,
                decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(2)),
              ),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, color: cs.onSurface),
              ),
              const SizedBox(width: 8),
              Text(
                '${group.trips.length} 段行程',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        for (var i = 0; i < group.trips.length; i++)
          Builder(builder: (context) {
            final trip = group.trips[i];
            final rowId = tripRowId(trip);
            final meId = (widget.state.currentMember?['id'] ?? '').toString().trim();
            final isLegacy = result.isLegacy(rowId);
            final myStatus = meId.isEmpty ? '' : result.participantStatusOf(rowId, meId);
            final isOwner = meId.isNotEmpty && tripOwnerIdOf(trip) == meId;
            // 「待确认」= 已邀请（companion_ids_json / 邀请行）但还没确认的家人。
            final pendingNames = isLegacy ? const <String>[] : result.invitedNamesOf(rowId);
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 20,
                    child: Column(
                      children: [
                        const SizedBox(height: 20),
                        Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: cs.primary,
                            border: Border.all(color: cs.primaryContainer, width: 2),
                          ),
                        ),
                        Expanded(
                          child: Container(
                            width: 1.5,
                            color: i == group.trips.length - 1
                                ? Colors.transparent
                                : cs.outlineVariant.withValues(alpha: 0.7),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 6, bottom: kGapItem + 2),
                    child: _TravelTripCard(state:widget.state,trip: trip,
                      client: client,
                      companions: result.companionsOf(rowId),
                      isPlanned: result.isPlannedTrip(rowId),
                      isLegacy: isLegacy,
                      memoriesCount: memoryCounts[rowId] ?? 0,
                      myStatus: myStatus,
                      isMyTripOwner: isOwner,
                      pendingInviteNames: pendingNames,
                      hiddenByMe: meId.isNotEmpty && widget.state.isTripCompanionHidden(rowId),
                      onSetHidden: (hidden) => _setCompanionHidden(trip, hidden),
                      onLeaveTrip: () => _leaveTrip(trip),
                      onRejoinTrip: () => _rejoinTrip(trip),
                      onEdit: () => _openEditor(existing: trip),
                      onOpenMemories: () => _openMemories(trip),
                      onLocate: () => _locateTripOnMap(trip),
                    ),
                  ),
                ),
                ],
              ),
            );
          }),
        const SizedBox(height: 4),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 数据分组（纯函数）
// ---------------------------------------------------------------------------

class _TripYearGroup {
  const _TripYearGroup(this.year, this.trips);

  /// 0 表示没有合法开始日期的旧记录（排在最后）。
  final int year;
  final List<Map<String, dynamic>> trips;
}

List<_TripYearGroup> _groupTripsByYear(List<Map<String, dynamic>> trips) {
  final buckets = <int, List<Map<String, dynamic>>>{};
  for (final trip in trips) {
    final d = parseIsoDate((trip['start_date'] ?? '').toString());
    buckets.putIfAbsent(d?.year ?? 0, () => <Map<String, dynamic>>[]).add(trip);
  }
  final years = buckets.keys.toList()
    ..sort((a, b) {
      if (a == 0) return 1;
      if (b == 0) return -1;
      return b.compareTo(a);
    });
  return [
    for (final year in years)
      _TripYearGroup(
        year,
        buckets[year]!
          ..sort((a, b) {
            final sa = (a['start_date'] ?? '').toString();
            final sb = (b['start_date'] ?? '').toString();
            final byStart = sb.compareTo(sa);
            if (byStart != 0) return byStart;
            final ea = (a['end_date'] ?? '').toString();
            final eb = (b['end_date'] ?? '').toString();
            return eb.compareTo(ea);
          }),
      ),
  ];
}

// ---------------------------------------------------------------------------
// 统计条（56dp）
// ---------------------------------------------------------------------------

class _TravelStatsBar extends StatelessWidget {
  const _TravelStatsBar({
    required this.summary,
    this.sharedCityNames = const [],
    this.togetherCount = 0,
  });

  final FootprintSummary summary;

  /// 都去过：统计成员各自行程城市交集（显示名）。
  final List<String> sharedCityNames;

  /// 一起去过：同一行程同时包含全部统计成员的次数。
  final int togetherCount;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final total = summary.totalProvinces > 0 ? summary.totalProvinces : 34;
    final ratio = (total > 0 ? summary.litProvinceCount / total : 0.0).clamp(0.0, 1.0).toDouble();
    final percent = (ratio * 100).round();
    final preview = sharedCityNames.take(2).join('、');
    final more = sharedCityNames.length > 2 ? ' 等' : '';
    final labelStyle = TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant);
    final valueStyle = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: cs.onSurface);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 56,
          child: AppCard(
            key: const ValueKey('travel-stats'),
            padding: const EdgeInsets.symmetric(horizontal: kGapCard + 2),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        child: _StatItem(
                          value: '${summary.litProvinceCount}',
                          suffix: '/$total',
                          label: '点亮省份',
                        ),
                      ),
                      _StatDivider(color: cs.outlineVariant.withValues(alpha: 0.55)),
                      Expanded(
                        child: _StatItem(value: '${summary.cityCount}', suffix: '座', label: '城市'),
                      ),
                      _StatDivider(color: cs.outlineVariant.withValues(alpha: 0.55)),
                      Expanded(
                        child: _StatItem(value: '${summary.tripCount}', suffix: '段', label: '行程'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 36,
                  height: 36,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      SizedBox.expand(
                        child: CircularProgressIndicator(
                          value: ratio,
                          strokeWidth: 4,
                          strokeCap: StrokeCap.round,
                          backgroundColor: cs.primary.withValues(alpha: 0.14),
                          valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                        ),
                      ),
                      Text(
                        '$percent%',
                        style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: cs.primary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Container(
          key: const ValueKey('travel-shared-stats'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Row(
            children: [
              Icon(Icons.diversity_3_outlined, size: 14, color: cs.primary),
              const SizedBox(width: 4),
              Text('都去过', style: labelStyle),
              const SizedBox(width: 4),
              Text('${sharedCityNames.length} 城', style: valueStyle),
              if (preview.isNotEmpty) ...[
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    '· $preview$more',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: labelStyle,
                  ),
                ),
              ],
              const Spacer(),
              Icon(Icons.groups_outlined, size: 14, color: cs.primary),
              const SizedBox(width: 4),
              Text('一起去过', style: labelStyle),
              const SizedBox(width: 4),
              Text('$togetherCount 次', style: valueStyle),
            ],
          ),
        ),
      ],
    );
  }
}

class _StatDivider extends StatelessWidget {
  const _StatDivider({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 22,
      margin: const EdgeInsets.symmetric(horizontal: 6),
      color: color,
    );
  }
}

class _StatItem extends StatelessWidget {
  const _StatItem({required this.value, required this.suffix, required this.label});

  final String value;
  final String suffix;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                value,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, height: 1.15, color: cs.onSurface),
              ),
              const SizedBox(width: 1),
              Text(
                suffix,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 10.5, height: 1.2, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 行程卡
// ---------------------------------------------------------------------------

class _TravelTripCard extends StatelessWidget {
  final AppState state;
  const _TravelTripCard({required this.state,
    required this.trip,
    required this.client,
    required this.onEdit,
    required this.onOpenMemories,
    this.onLocate,
    this.companions = const [],
    this.isPlanned = false,
    this.isLegacy = false,
    this.memoriesCount = 0,
    this.myStatus = '',
    this.isMyTripOwner = false,
    this.pendingInviteNames = const [],
    this.hiddenByMe = false,
    this.onSetHidden,
    this.onLeaveTrip,
    this.onRejoinTrip,
  });

  final Map<String, dynamic> trip;
  final LifeOsApiClient client;
  final VoidCallback onEdit;
  final VoidCallback onOpenMemories;

  /// F2：地图镜头联动（聚焦该行程所在城市 / 打不开坐标时看城市故事）。
  final VoidCallback? onLocate;

  /// 同行家人姓名（来自 tripParticipants confirmed && hidden != 1；已含 owner 之外成员，不含 owner 自己）。
  final List<String> companions;
  final bool isPlanned;
  final bool isLegacy;
  final int memoriesCount;

  /// 当前成员在这段行程上的参与者状态：'confirmed' / 'offered' / 'declined' / ''。
  final String myStatus;
  final bool isMyTripOwner;

  /// 已邀请但对方还没确认的同行家人姓名（卡片上提示「待确认」）。
  final List<String> pendingInviteNames;

  /// 我是否已在同行名单里隐藏了自己的名字。
  final bool hiddenByMe;
  final ValueChanged<bool>? onSetHidden;
  final VoidCallback? onLeaveTrip;
  final VoidCallback? onRejoinTrip;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rowId = tripRowId(trip);
    final city = tripCityName(trip);
    final province = tripProvinceShort(trip, knownShortNames: kTravelKnownProvinceShortNames);
    final meta = decodeTripNotes((trip['notes'] ?? '').toString());
    final title = tripDisplayTitle(trip);
    final dateText = formatTripDateRange(
      (trip['start_date'] ?? '').toString(),
      (trip['end_date'] ?? '').toString(),
    );
    // 同行人姓名：participants 派生在前，旧自由文本（meta.companions）合并去重在后。
    final names = <String>[];
    for (final n in companions) {
      final t = n.trim();
      if (t.isNotEmpty && !names.contains(t)) names.add(t);
    }
    for (final n in meta.companions.split(RegExp(r'[、,，/]'))) {
      final t = n.trim();
      if (t.isNotEmpty && !names.contains(t)) names.add(t);
    }
    final companionsText = names.join('、');
    final notes = meta.notes.trim();
    final photos = tripPhotoUrls(trip);
    final place = city.isEmpty ? province : (province.isEmpty || province == city ? city : '$city · $province');
    final isSelf = tripVisibilityOf(trip) == 'self';
    final visitType = tripVisitTypeOf(trip);
    final transportMode = tripTransportModeOf(trip);
    final start=DateTime.tryParse('${trip['start_date']}');
    final finish=DateTime.tryParse('${trip['end_date']}')??start;

    return AppCard(
      key: ValueKey('travel-trip-${trip['id'] ?? title}'),
      onTap: onEdit,
      padding: const EdgeInsets.all(kGapCard + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children:[Expanded(child:Text(title,style:TextStyle(fontSize:16,fontWeight:FontWeight.w700,height:1.3,color:cs.onSurface))),
            if(start!=null&&finish!=null)TextButton(onPressed:()async{
              final date=await showDatePicker(context:context,helpText:'查看本人当日流水 · 含非行程开销',initialDate:start,firstDate:start,lastDate:finish.isBefore(start)?start:finish);
              if(date!=null&&context.mounted)Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>CashCalendarPage(state:state,date:date)));
            },child:const Text('按日查账'))]),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _TripBadge(
                key: ValueKey('travel-trip-visibility-$rowId'),
                icon: isSelf ? Icons.lock_outline : Icons.home_outlined,
                text: isSelf ? '仅自己' : '家庭可见',
                color: isSelf ? cs.tertiary : cs.primary,
              ),
              _TripBadge(
                key: ValueKey('travel-trip-status-$rowId'),
                icon: isPlanned ? Icons.schedule_outlined : Icons.check_circle_outline,
                text: isPlanned ? '计划' : '已发生',
                color: isPlanned ? const Color(0xFFB45309) : cs.onSurfaceVariant,
              ),
              _TripBadge(
                key: ValueKey('travel-trip-visit-$rowId'),
                icon: _visitTypeIcon(visitType),
                text: visitTypeLabel(visitType),
                color: travelVisitTypeColor(visitType),
              ),
              _TripBadge(
                key: ValueKey('travel-trip-transport-$rowId'),
                icon: _transportModeIcon(transportMode),
                text: transportModeLabel(transportMode),
                color: cs.onSurfaceVariant,
              ),
              if (isLegacy)
                _TripBadge(
                  key: ValueKey('travel-trip-legacy-$rowId'),
                  icon: Icons.history,
                  text: '未标记成员',
                  color: cs.outline,
                ),
            ],
          ),
          if (pendingInviteNames.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.hourglass_bottom_outlined, size: 13, color: cs.onSurfaceVariant),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '已邀请：${pendingInviteNames.join('、')}（待确认）',
                    key: ValueKey('travel-trip-pending-$rowId'),
                    style: TextStyle(fontSize: 12, height: 1.35, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.location_on_outlined, size: 14, color: cs.primary),
              ),
              const SizedBox(width: 3),
              Expanded(
                child: Text(
                  place.isEmpty ? dateText : '$place · $dateText',
                  style: TextStyle(fontSize: 12.5, height: 1.35, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          if (companionsText.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.group_outlined, size: 14, color: cs.onSurfaceVariant),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '同行：$companionsText',
                    style: TextStyle(fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          if (photos.isNotEmpty) ...[
            const SizedBox(height: 10),
            SizedBox(
              height: 58,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                physics: const ClampingScrollPhysics(),
                itemCount: photos.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) => SizedBox(
                  width: 76,
                  height: 58,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: PlaceImage(url: photos[i], client: client, fit: BoxFit.cover),
                  ),
                ),
              ),
            ),
          ],
          if (notes.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              notes,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, height: 1.45, color: cs.onSurface),
            ),
          ],
          if (!isLegacy && myStatus == kTripParticipantConfirmed) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (!isMyTripOwner && onSetHidden != null)
                  FilterChip(
                    key: ValueKey('travel-trip-hide-me-$rowId'),
                    selected: hiddenByMe,
                    onSelected: onSetHidden,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
                    avatar: Icon(hiddenByMe ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 14),
                    label: Text(hiddenByMe ? '已隐藏我的名字' : '在同行名单中隐藏我的名字'),
                  ),
                if (onLeaveTrip != null)
                  TextButton(
                    key: ValueKey('travel-trip-leave-$rowId'),
                    onPressed: onLeaveTrip,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      minimumSize: const Size(0, 30),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      foregroundColor: cs.onSurfaceVariant,
                      textStyle: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                    ),
                    child: Text(isMyTripOwner ? '退出同行（保留行程）' : '退出这次同行'),
                  ),
              ],
            ),
          ] else if (!isLegacy && isMyTripOwner && myStatus == kTripParticipantDeclined && onRejoinTrip != null) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('已退出同行，行程仍保留在你的足迹里', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
                TextButton(
                  key: ValueKey('travel-trip-rejoin-$rowId'),
                  onPressed: onRejoinTrip,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                  child: const Text('重新加入同行'),
                ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              TextButton.icon(
                key: ValueKey('travel-memories-$rowId'),
                onPressed: onOpenMemories,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                  textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
                icon: const Icon(Icons.photo_album_outlined, size: 15),
                label: Text(memoriesCount > 0 ? '旅行回忆 $memoriesCount' : '旅行回忆'),
              ),
              if (onLocate != null) ...[
                const SizedBox(width: 2),
                TextButton.icon(
                  key: ValueKey('travel-trip-locate-$rowId'),
                  onPressed: onLocate,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                  ),
                  icon: const Icon(Icons.my_location_rounded, size: 14),
                  label: const Text('地图'),
                ),
              ],
              const Spacer(),
              Text(
                '点卡片编辑',
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant.withValues(alpha: 0.8)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 徽标
// ---------------------------------------------------------------------------

class _TripBadge extends StatelessWidget {
  const _TripBadge({super.key, required this.icon, required this.text, required this.color});

  final IconData icon;
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 3),
          Text(
            text,
            style: TextStyle(fontSize: 10.5, height: 1.25, fontWeight: FontWeight.w700, color: color),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// v1.7 筛选栏：视图（全家 / 我 / 选成员）+ 年份
// ---------------------------------------------------------------------------

class _ScopeFilterBar extends StatelessWidget {
  const _ScopeFilterBar({
    required this.view,
    required this.year,
    required this.years,
    required this.onViewTap,
    required this.onPickMembers,
    required this.onYearTap,
  });

  final String view;
  final int? year;
  final List<int> years;
  final ValueChanged<String> onViewTap;
  final VoidCallback onPickMembers;
  final ValueChanged<int?> onYearTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget chip({
      required Key key,
      required String label,
      required bool selected,
      required VoidCallback onSelected,
    }) {
      return Flexible(
        child: ChoiceChip(
          key: key,
          label: Text(
            label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
          ),
          selected: selected,
          onSelected: (_) => onSelected(),
          showCheckmark: false,
          visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          labelPadding: const EdgeInsets.symmetric(horizontal: 2),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          labelStyle: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: selected ? cs.onPrimary : cs.onSurfaceVariant),
          selectedColor: cs.primary,
          backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
          side: BorderSide.none,
        ),
      );
    }

    final yearLabel = year == null ? '全部年份' : '$year年';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          // 360dp 屏宽 / 100% 字号下严格单行不折行：三等分胶囊 + 紧凑年份按钮。
          chip(
            key: const ValueKey('travel-scope-all'),
            label: '全家',
            selected: view == kTripScopeAll,
            onSelected: () => onViewTap(kTripScopeAll),
          ),
          const SizedBox(width: 5),
          chip(
            key: const ValueKey('travel-scope-mine'),
            label: '我',
            selected: view == kTripScopeMine,
            onSelected: () => onViewTap(kTripScopeMine),
          ),
          const SizedBox(width: 5),
          chip(
            key: const ValueKey('travel-scope-members'),
            label: '选成员',
            selected: view == kTripScopeMembers,
            onSelected: onPickMembers,
          ),
          const SizedBox(width: 6),
          // 年份下拉：全部年份 + 有行程的年份（0 作为「全部年份」的哨兵，避免 null 被当成取消）。
          PopupMenuButton<int>(
            key: const ValueKey('travel-year-dropdown'),
            tooltip: '按年份筛选',
            initialValue: year ?? 0,
            onSelected: (v) => onYearTap(v == 0 ? null : v),
            position: PopupMenuPosition.under,
            elevation: 6,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            itemBuilder: (ctx) => <PopupMenuEntry<int>>[
              PopupMenuItem<int>(
                key: const ValueKey('travel-year-all'),
                value: 0,
                height: 40,
                child: _yearItem(ctx, '全部年份', selected: year == null),
              ),
              for (final y in years)
                PopupMenuItem<int>(
                  key: ValueKey('travel-year-$y'),
                  value: y,
                  height: 40,
                  child: _yearItem(ctx, '$y年', selected: year == y),
                ),
            ],
            child: Container(
              height: 32,
              padding: const EdgeInsets.fromLTRB(8, 0, 2, 0),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.calendar_month_outlined,
                    size: 13,
                    color: year == null ? cs.onSurfaceVariant : cs.primary,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    yearLabel,
                    key: const ValueKey('travel-year-current'),
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: year == null ? cs.onSurfaceVariant : cs.primary,
                    ),
                  ),
                  Icon(Icons.arrow_drop_down_rounded, size: 18, color: cs.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _yearItem(BuildContext context, String label, {required bool selected}) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 18,
          child: selected ? Icon(Icons.check_rounded, size: 16, color: cs.primary) : null,
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
            color: selected ? cs.primary : cs.onSurface,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// v2.0 出行类型 / 交通方式图标
// ---------------------------------------------------------------------------

IconData _visitTypeIcon(String type) => switch (normalizeTripVisitType(type)) {
      'residence' => Icons.home_rounded,
      'work' => Icons.work_outline_rounded,
      'business' => Icons.business_center_outlined,
      'transit' => Icons.swap_horiz_rounded,
      'pass' => Icons.directions_walk_rounded,
      _ => Icons.camera_alt_outlined,
    };

IconData _transportModeIcon(String mode) => switch (normalizeTripTransportMode(mode)) {
      'plane' => Icons.flight_takeoff_rounded,
      'train' => Icons.train_rounded,
      'car' => Icons.directions_car_rounded,
      _ => Icons.route_rounded,
    };
