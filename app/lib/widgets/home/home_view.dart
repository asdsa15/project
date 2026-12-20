// 首页（一屏紧凑布局）。
//
// 目标：360×800 主流手机在标准字号下无需滚动即可看全（实测内容净高约 612dp、
// 视口约 734dp；Main shell 的底部导航由外层 Scaffold 扣在 body 之外）。
//
// 信息层级（从上到下）：
//   1. 顶栏：问候 + 日期 + 当前地区 + 刷新（一行）
//   2. 天气：只保留主信息（地点 / 今日温度区间 / 实时温度 / 天气 / 图标），
//      体感湿度风、更新时间与来源移到天气详情弹层；失败回退到每日简报里的天气文字
//   3. 油价：天气正下方，默认折叠为一行摘要（只显示 92 号单价 +「更多」），
//      点开展开完整 OilPriceCard 查看其余油种
//   4. 今日重点：只显示置顶 / 逾期 / 今日到期的未完成待办（最多 3 条）；
//      学生模式（sceneMode == 'student'）在标题行右侧显示「下一节」小胶囊，
//      非学生模式完全不显示课表信息；「下一件事」不再作为独立卡片
//   5. 快捷动作：记一笔 / 添重点 / 课表 / 全部功能（一行四宫格）
//   6. 今日 AI 简报：单行入口（图标 + 标题 + 一句摘要 + 未读角标/状态 + 箭头）
//   7. AI 助手：单行输入框样式入口 + 一行可横滑的示例问题小胶囊
//   8. 摘要条：待核账 / 待取件 / 家庭 / 预算（一行四项，图标 + 数值 + 标签；
//      数值为 0 或未设置时弱化成灰色但仍可点，有内容时数值用 primary 色）
//   9. 全部功能与工具：一行小入口（打开全部功能分组面板）
//
// 页面用 LayoutBuilder + RefreshIndicator + SingleChildScrollView 兜底：
// 默认字号一屏放下；大字体 / 长辈模式 / 小屏时内容自然增高并滚动，不裁剪、不溢出。
// 按 MediaQuery.textScaler 的缩放比做无障碍自适应：>1.15 时今日重点标题与课表
// 胶囊分成两行；>1.3 时快捷四宫格变两列两行；>1.5 时天气第二行改纵向（温度不
// 再和天气/图标挤一行）；>1.6 时摘要条变 2×2。默认 1.0 一律保持上述紧凑单行。
// 滚动视图自行消费 MediaQuery 的顶部状态栏与底部安全区 padding（Main shell 的
// Scaffold 已把底部导航扣在 body 之外，并把 body 的 bottom padding 移除）。

import 'package:flutter/material.dart';

import '../../pages/action_page.dart';
import '../../pages/ai_chat_page.dart';
import '../../pages/briefing_detail_page.dart';
import '../../pages/family_hub_page.dart';
import '../../pages/schedule_page.dart';
import '../../services/app_state.dart';
import '../../services/weather_service.dart';
import '../common/common.dart';
import '../oil_price_card.dart';
import 'home_sheets.dart';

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

  const HomeView({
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
  });

  @override
  State<HomeView> createState() => _HomeViewState();
}

class _HomeViewState extends State<HomeView> {
  static const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

  // 紧凑布局统一使用的间距 / 圆角 / 内边距（360 宽屏设计值）。
  static const double _hPad = 14;
  static const double _gap = 8;
  static const double _cardRadius = 14;

  WeatherNow? _weather;
  bool _weatherLoading = false;
  String _weatherKey = '';
  bool _oilExpanded = false;

  AppState get state => widget.state;

  /// 城市名解析用的 query：与旧实现一致（城市拼音优先，其次省份，最后展示名）。
  String _queryForRegion(RegionOption region) {
    final city = region.cityQuery.trim();
    if (city.isNotEmpty) return city;
    final province = region.province.trim();
    return province.isNotEmpty ? province : region.label;
  }

  /// 统一走 WeatherService.cacheKeyFor：手选地区沿用旧 key，定位地区走 gps 坐标 key，
  /// 这样 cachedFor(key) 与 fetch 内部缓存才能命中同一份数据。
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
    _loadWeather();
  }

  @override
  void didUpdateWidget(covariant HomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _loadWeather();
    }
  }

  @override
  void dispose() {
    state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (_regionKey != _weatherKey) _loadWeather();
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
    await Future.wait<void>([
      widget.onRefresh().catchError((_) {}),
      _loadWeather(force: true),
    ]);
  }

  void _openPage(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  void _openAi({String? query}) {
    final q = query?.trim();
    if (q == null || q.isEmpty) {
      _openPage(AiChatPage(state: state));
    } else {
      _openPage(AiChatPage(state: state, initialQuery: q, freshQuery: true));
    }
  }

  void _openAllFeatures() {
    showHomeAllFeaturesSheet(
      context,
      state: state,
      onQuickExpense: widget.onQuickExpense,
      onQuickTodo: widget.onQuickTodo,
      onOpenAsk: () => _openAi(),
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
  }

  Future<void> _toggleTodo(Map<String, dynamic> todo) async {
    try {
      await state.toggleTodo(todo);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('更新待办失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: _handleRefresh,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final pad = MediaQuery.paddingOf(context);
          // 状态栏（pad.top 已含安全区）下方留 10dp 呼吸感，不再贴着状态栏/刘海；
          // minHeight 用同一个 chrome 计算，一屏紧凑布局仍以剩余可用高度铺满。
          const topGap = 10.0;
          const bottomGap = 12.0;
          final chrome = pad.top + pad.bottom + topGap + bottomGap;
          // 可用高度足够时让滚动内容至少铺满视口（下拉刷新手势覆盖整屏）；
          // 内容本身比视口高时（大字体 / 小屏）不做任何压缩，交给滚动兜底。
          final minHeight = constraints.maxHeight.isFinite
              ? (constraints.maxHeight - chrome > 0
                    ? constraints.maxHeight - chrome
                    : 0.0)
              : 0.0;
          return SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              _hPad,
              pad.top + topGap,
              _hPad,
              pad.bottom + bottomGap,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: minHeight),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildHeader(context),
                  const SizedBox(height: 6),
                  _buildWeatherCard(context),
                  const SizedBox(height: 6),
                  _buildOilSection(context),
                  const SizedBox(height: _gap),
                  _buildFocusCard(context),
                  const SizedBox(height: _gap),
                  _buildQuickActions(context),
                  const SizedBox(height: _gap),
                  _buildBriefingRow(context),
                  const SizedBox(height: _gap),
                  _buildAssistantBox(context),
                  const SizedBox(height: _gap),
                  _buildSummaryBar(context),
                  const SizedBox(height: _gap),
                  _buildAllFeaturesRow(context),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 1. 顶栏（一行：菜单 + 问候 + 日期/地区 + 刷新）
  // ---------------------------------------------------------------------------

  Widget _buildHeader(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final name = (state.currentMember?['name'] ?? '').toString().trim();
    final greet = now.hour < 5
        ? '夜深了'
        : now.hour < 11
        ? '早上好'
        : now.hour < 14
        ? '中午好'
        : now.hour < 18
        ? '下午好'
        : '晚上好';
    final dateText = '${now.month}月${now.day}日 周${_weekdays[now.weekday - 1]}';
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 首页侧边栏入口：与状态栏/标题垂直居中对齐，40×40 触控区，文字间距 4dp。
          Semantics(
            label: '打开菜单',
            button: true,
            onTap: widget.onOpenDrawer,
            // 语义由外层统一提供（label + button + 点击动作），避免 IconButton 自带语义重复播报。
            child: ExcludeSemantics(
              child: IconButton(
                icon: Icon(
                  Icons.menu_rounded,
                  size: 22,
                  color: cs.onSurfaceVariant,
                ),
                tooltip: '打开菜单',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 40,
                  height: 40,
                ),
                // Material 3 的 IconButton 默认会给点击区补到 48×48（tapTargetSize.padded），
                // 这里收拢到 40×40，避免把头部从 40 撑高、破坏一屏紧凑布局。
                style: IconButton.styleFrom(
                  minimumSize: const Size(40, 40),
                  maximumSize: const Size(40, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: widget.onOpenDrawer,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name.isEmpty ? greet : '$greet，$name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    height: 1.2,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        dateText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.2,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Semantics(
                        button: true,
                        label: '当前地区 ${state.region.label}，点按切换',
                        child: InkWell(
                          onTap: widget.onPickRegion,
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: 1,
                              horizontal: 1,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.place_outlined,
                                  size: 13,
                                  color: cs.primary,
                                ),
                                const SizedBox(width: 2),
                                Flexible(
                                  child: Text(
                                    state.region.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      height: 1.2,
                                      fontWeight: FontWeight.w600,
                                      color: cs.primary,
                                    ),
                                  ),
                                ),
                                Icon(
                                  Icons.expand_more_rounded,
                                  size: 14,
                                  color: cs.primary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 36,
            height: 36,
            child: IconButton(
              tooltip: '刷新数据与天气',
              padding: EdgeInsets.zero,
              onPressed: state.isSyncing ? null : _handleRefresh,
              icon: state.isSyncing
                  ? SizedBox(
                      width: 17,
                      height: 17,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.primary,
                      ),
                    )
                  : Icon(
                      Icons.refresh_rounded,
                      size: 21,
                      color: cs.onSurfaceVariant,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 2. 天气卡（紧凑结构化：温度 / 天气 / 体感湿度风 / 更新时间与来源）
  // ---------------------------------------------------------------------------

  IconData _weatherIcon(WeatherCategory c, {required bool isDay}) {
    switch (c) {
      case WeatherCategory.sun:
        return isDay ? Icons.wb_sunny_rounded : Icons.nightlight_round;
      case WeatherCategory.partlyCloudy:
        return Icons.wb_cloudy_rounded;
      case WeatherCategory.cloudy:
        return Icons.cloud_rounded;
      case WeatherCategory.fog:
        return Icons.blur_on_rounded;
      case WeatherCategory.rain:
        return Icons.water_drop_rounded;
      case WeatherCategory.snow:
        return Icons.ac_unit_rounded;
      case WeatherCategory.thunder:
        return Icons.bolt_rounded;
    }
  }

  Widget _buildWeatherCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final w = _weather;
    final tip = (state.briefing?['weather_tip'] ?? '').toString().trim();
    final onColor = cs.onPrimaryContainer;

    Widget content;
    if (w != null) {
      final range = w.rangeText;
      final place = w.placeLabel.isEmpty ? state.region.label : w.placeLabel;
      // 大字号（老人模式 / 系统大字体，缩放 > 1.5）时第二行改为纵向排布，
      // 避免 40 号温度在 2 倍字号下把同一行挤爆；默认 1.0 仍是紧凑单行。
      final largeText = MediaQuery.textScalerOf(context).scale(10) / 10 > 1.5;
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 第一行：地点 + 今日温度区间。更新时间/来源/体感湿度风属于次要信息，
          // 已移到天气详情弹层（showHomeWeatherSheet），首页不再挤占这一行。
          Row(
            children: [
              Icon(
                Icons.place_rounded,
                size: 12,
                color: onColor.withValues(alpha: 0.8),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        place,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                          color: onColor.withValues(alpha: 0.92),
                        ),
                      ),
                    ),
                    if (range.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          '今日 $range',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.2,
                            fontWeight: FontWeight.w500,
                            color: onColor.withValues(alpha: 0.78),
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // 第二行：实时温度 + 天气/体感湿度风 + 天气图标。
          // 温度始终包在 FittedBox 里：超长温度（如 -12°）或大字号只会等比
          // 缩小到可用宽度内，绝不横向溢出。
          if (largeText) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      w.tempText,
                      style: TextStyle(
                        fontSize: 40,
                        fontWeight: FontWeight.w800,
                        height: 1.05,
                        color: onColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: onColor.withValues(alpha: 0.10),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    _weatherIcon(w.category, isDay: w.isDay),
                    size: 24,
                    color: onColor,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              w.condition,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                height: 1.2,
                color: onColor,
              ),
            ),
          ] else
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      w.tempText,
                      style: TextStyle(
                        fontSize: 40,
                        fontWeight: FontWeight.w800,
                        height: 1.05,
                        color: onColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        w.condition,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          height: 1.2,
                          color: onColor,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: onColor.withValues(alpha: 0.10),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    _weatherIcon(w.category, isDay: w.isDay),
                    size: 24,
                    color: onColor,
                  ),
                ),
              ],
            ),
        ],
      );
    } else if (_weatherLoading) {
      content = Row(
        children: [
          SizedBox(
            width: 17,
            height: 17,
            child: CircularProgressIndicator(strokeWidth: 2, color: onColor),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  state.region.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                    color: onColor.withValues(alpha: 0.9),
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '正在获取实时天气…',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                    color: onColor,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            Icons.cloud_outlined,
            size: 32,
            color: onColor.withValues(alpha: 0.6),
          ),
        ],
      );
    } else {
      // 实时天气拿不到时回退到每日简报的天气文字快照，并保留「重试」入口。
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                Icons.place_rounded,
                size: 12,
                color: onColor.withValues(alpha: 0.8),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Text(
                  state.region.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                    color: onColor.withValues(alpha: 0.9),
                  ),
                ),
              ),
              Semantics(
                button: true,
                label: '重试获取实时天气',
                child: InkWell(
                  onTap: () => _loadWeather(force: true),
                  borderRadius: BorderRadius.circular(10),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 3,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.refresh_rounded, size: 13, color: onColor),
                        const SizedBox(width: 2),
                        Text(
                          '重试',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            height: 1.2,
                            color: onColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            tip.isNotEmpty ? tip : '天气暂时拿不到，可能是手机没有网络或 Open-Meteo 不可达。',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: tip.isNotEmpty ? 13 : 12.5,
              fontWeight: FontWeight.w600,
              height: 1.3,
              color: onColor,
            ),
          ),
          if (tip.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              '来自每日简报的天气快照，点按查看详情',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                height: 1.2,
                color: onColor.withValues(alpha: 0.7),
              ),
            ),
          ],
        ],
      );
    }

    return Semantics(
      button: true,
      label:
          '天气，${w != null ? '${w.condition} ${w.tempC.round()}度' : state.region.label}，点按查看天气详情',
      child: Material(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(_cardRadius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showHomeWeatherSheet(context, state, current: _weather),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
            child: content,
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 3. 油价：天气正下方，默认折叠成一行摘要，展开看完整 OilPriceCard
  // ---------------------------------------------------------------------------

  Widget _buildOilSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final briefing = state.briefing;
    final rawOil = briefing?['oil_price'];
    Map<String, dynamic>? oil;
    if (rawOil is Map) {
      oil = <String, dynamic>{};
      rawOil.forEach((k, v) => oil![k.toString()] = v);
    }
    final rawItems = oil?['items'] is List
        ? oil!['items'] as List
        : const <dynamic>[];
    final prices = <double?>[
      for (var slot = 0; slot < 3; slot++) findOilPriceForSlot(rawItems, slot),
    ];
    final anyPrice = prices.any((p) => p != null);
    final price92 = prices.first;
    final oilUnit = oil?['unit'];
    final unit = oilUnit is String && oilUnit.trim().isNotEmpty
        ? oilUnit.trim()
        : '元/升';
    final generating = state.isGeneratingBriefing;

    // 折叠行只保留 92 号单价 +「更多」；95 号/0 号在展开后的 OilPriceCard 里查看。
    final hasData = briefing != null && oil != null && price92 != null;

    final String line;
    if (hasData) {
      line = '92号 ${formatOilPrice(price92)} $unit';
    } else if (generating || (briefing == null && state.isConfigured)) {
      line = '正在获取本地油价…';
    } else if (briefing == null) {
      line = '连接服务器后显示本地油价';
    } else if (anyPrice) {
      line = '暂无 92 号报价，点开查看';
    } else {
      line = '本地区暂无报价，点开查看';
    }

    final radius = BorderRadius.circular(12);
    final borderColor = cs.outlineVariant.withValues(alpha: 0.55);

    final header = Row(
      children: [
        Icon(Icons.local_gas_station_outlined, size: 16, color: cs.primary),
        const SizedBox(width: 5),
        Text(
          '油价',
          maxLines: 1,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w800,
            height: 1.2,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            line,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.2,
              fontWeight: hasData ? FontWeight.w600 : FontWeight.w500,
              color: hasData ? cs.onSurface : cs.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          _oilExpanded ? '收起' : '更多',
          maxLines: 1,
          style: TextStyle(
            fontSize: 11,
            height: 1.2,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        Icon(
          _oilExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
          size: 17,
          color: cs.onSurfaceVariant,
        ),
      ],
    );

    if (!_oilExpanded) {
      return Material(
        color: cs.surface,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(color: borderColor),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _oilExpanded = true),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: header,
          ),
        ),
      );
    }

    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _oilExpanded = false),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
              child: header,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 2),
            child: OilPriceCard(
              state: state,
              embedded: true,
              margin: EdgeInsets.zero,
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 4. 今日重点（只放置顶 / 逾期 / 今日到期的未完成待办，最多 3 条）
  //    学生模式在标题行右侧显示「下一节」小胶囊；其他模式不显示任何课表信息。
  // ---------------------------------------------------------------------------

  DateTime? _parseDueDate(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return null;
    return DateTime.tryParse(s.length >= 10 ? s.substring(0, 10) : s);
  }

  String _dueLabel(String raw) {
    final d = _parseDueDate(raw);
    if (d == null) return '';
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final due = DateTime(d.year, d.month, d.day);
    final diff = due.difference(today).inDays;
    if (diff < 0) return '逾期 ${-diff} 天';
    if (diff == 0) return '今天';
    if (diff == 1) return '明天';
    return '${d.month}月${d.day}日';
  }

  /// 首页「今日重点」候选：置顶、逾期或今日到期的未完成待办。
  /// 排序沿用 homeActiveTodos（置顶优先，其次截止日期 / 创建时间）。
  List<Map<String, dynamic>> _focusTodos() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return homeActiveTodos(state)
        .where((t) {
          if (_isTopFocusTodo(t)) return true;
          final due = _parseDueDate(t['due_date']);
          if (due == null) return false;
          return !DateTime(due.year, due.month, due.day).isAfter(today);
        })
        .toList(growable: false);
  }

  Widget _buildFocusCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final eligible = _focusTodos();
    // 底部原本的留白让给今日重点：一屏内最多展示 3 条，其余走「全部」。
    const maxShow = 3;
    final items = eligible.take(maxShow).toList(growable: false);
    final moreCount = eligible.length - items.length;
    // 字号缩放 > 1.15（老人模式 / 系统大字体）时标题行改为两行：操作按钮留在
    // 标题行，课表胶囊另起一行靠左，避免标题与「下一节 课程 时间」被省略成「…」。
    final largeText = MediaQuery.textScalerOf(context).scale(10) / 10 > 1.15;
    final showPill = state.sceneMode == 'student';

    // 标题左侧：图标 + 标题 +（件数）。件数在有独立课表胶囊的紧凑单行里让位，
    // 避免把标题挤成省略号；「全部」按钮的提示里仍有「还有 N 件未显示」。
    final titleGroup = Expanded(
      child: Row(
        children: [
          Icon(Icons.push_pin_rounded, size: 14, color: cs.primary),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              '今日重点',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w800,
                height: 1.2,
                color: cs.onSurface,
              ),
            ),
          ),
          if (eligible.isNotEmpty && (!showPill || largeText)) ...[
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                '${eligible.length} 件',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ],
      ),
    );
    // 课表只在学生模式出现：标题行右侧的小胶囊，点击进入课表页；
    // standard / elder 模式为 null，完全不渲染任何课表信息。
    final pill = showPill ? _buildNextCoursePill(context) : null;
    final addButton = _buildFocusAddButton(context);
    final allButton = _buildFocusAllButton(context, moreCount: moreCount);

    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_cardRadius),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(11, 9, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (largeText) ...[
              // 大字号：标题与操作独占一行。
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  titleGroup,
                  const SizedBox(width: 2),
                  addButton,
                  allButton,
                ],
              ),
              if (pill != null) ...[
                const SizedBox(height: 4),
                Align(alignment: Alignment.centerLeft, child: pill),
              ],
            ] else
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  titleGroup,
                  if (pill != null) ...[const SizedBox(width: 4), pill],
                  const SizedBox(width: 2),
                  addButton,
                  allButton,
                ],
              ),
            if (items.isEmpty) ...[
              const SizedBox(height: 3),
              // 空态用统一组件：图标 + 一句话 + 主按钮「添一条」。
              // 按钮复用首页已有的「添重点」回调（Main shell 里打开新增待办），
              // 不再写指向不存在按钮的「点右上角 +」引导。
              AppEmptyState(
                compact: true,
                icon: Icons.task_alt_rounded,
                title: '今天没有到期的重点',
                actionLabel: '添一条',
                onAction: widget.onQuickTodo,
              ),
            ] else ...[
              const SizedBox(height: 2),
              for (final t in items)
                _FocusTodoRow(
                  todo: t,
                  dueLabel: _dueLabel,
                  onToggle: _toggleTodo,
                ),
            ],
          ],
        ),
      ),
    );
  }

  /// 标题行右侧的课表小胶囊：只由 [HomeView] 在 `state.sceneMode == 'student'`
  /// 时渲染。正在上课显示「上课中 课程 至HH:mm」，否则显示「下一节 课程 HH:mm」；
  /// 今天没课显示「今日无课」。点击一律跳转课表页。
  Widget _buildNextCoursePill(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ongoing = state.nowCourseToday;
    final course = ongoing ?? state.nextCourseToday;
    final isOngoing = ongoing != null;

    String label;
    String semantics;
    if (course == null) {
      label = '今日无课';
      semantics = '今日无课，点按打开课表';
    } else {
      final name = (course['name'] ?? '').toString().trim();
      final title = name.isEmpty ? '课程安排' : name;
      final sp = int.tryParse((course['start_period'] ?? '').toString());
      final ep = int.tryParse((course['end_period'] ?? '').toString());
      if (isOngoing) {
        final end = ep == null ? '' : (AppState.kPeriodEndTimes[ep] ?? '');
        label = end.isEmpty ? '上课中 $title' : '上课中 $title 至$end';
        semantics = '正在上课：$title${end.isEmpty ? '' : '，至 $end 结束'}，点按打开课表';
      } else {
        final start = sp == null
            ? ''
            : (AppState.kPeriodStartTimes[sp] ?? '第$sp节');
        label = start.isEmpty ? '下一节 $title' : '下一节 $title $start';
        semantics = '下一节：$title${start.isEmpty ? '' : '，$start 开始'}，点按打开课表';
      }
    }

    final fg = isOngoing ? cs.onPrimary : cs.onSecondaryContainer;
    final bg = isOngoing ? cs.primary : cs.secondaryContainer;
    // 大字号时胶囊在标题下方独占一行、允许折成两行；默认单行最多 150 宽
    // （「下一节 高等数学 10:20」约 122dp 可完整显示，更长的课名才省略）。
    final largeText = MediaQuery.textScalerOf(context).scale(10) / 10 > 1.15;
    final maxWidth = largeText ? double.infinity : 150.0;
    return Semantics(
      button: true,
      label: semantics,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(20),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _openPage(SchedulePage(state: state)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
              child: Text(
                label,
                maxLines: largeText ? 2 : 1,
                softWrap: largeText,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  height: 1.15,
                  color: fg,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 「今日重点」标题行里的添加入口（保留原卡片右上角的「添重点」回调）。
  Widget _buildFocusAddButton(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: '添重点',
      child: Semantics(
        button: true,
        label: '添重点',
        onTap: widget.onQuickTodo,
        excludeSemantics: true,
        child: InkWell(
          onTap: widget.onQuickTodo,
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            width: 26,
            height: 26,
            child: Icon(Icons.add_rounded, size: 18, color: cs.primary),
          ),
        ),
      ),
    );
  }

  /// 「全部」入口：打开行动页查看全部待办与目标（原「查看全部待办与目标」）。
  Widget _buildFocusAllButton(BuildContext context, {required int moreCount}) {
    final cs = Theme.of(context).colorScheme;
    final hint = moreCount > 0 ? '查看全部待办与目标，还有 $moreCount 件未显示' : '查看全部待办与目标';
    return Tooltip(
      message: hint,
      child: Semantics(
        button: true,
        label: hint,
        onTap: () => _openPage(
          ActionPage(state: state, onOpenDrawer: widget.onOpenDrawer),
        ),
        excludeSemantics: true,
        child: InkWell(
          onTap: () => _openPage(
            ActionPage(state: state, onOpenDrawer: widget.onOpenDrawer),
          ),
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '全部',
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 15,
                  color: cs.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 5. 快捷动作（一行四宫格：记一笔 / 添重点 / 课表 / 全部功能）
  // ---------------------------------------------------------------------------

  Widget _buildQuickActions(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget tile(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool primary = false,
    }) {
      final bg = primary ? cs.primary : cs.surface;
      final fg = primary ? cs.onPrimary : cs.onSurface;
      final iconColor = primary ? cs.onPrimary : cs.primary;
      return Expanded(
        child: Semantics(
          button: true,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: Material(
            color: bg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(13),
              side: BorderSide(
                color: primary
                    ? cs.primary
                    : cs.outlineVariant.withValues(alpha: 0.55),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 21, color: iconColor),
                    const SizedBox(height: 3),
                    Text(
                      label,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        height: 1.15,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final tiles = <Widget>[
      tile(
        Icons.edit_note_rounded,
        '记一笔',
        widget.onQuickExpense,
        primary: true,
      ),
      tile(Icons.add_task_rounded, '添重点', widget.onQuickTodo),
      tile(
        Icons.calendar_month_rounded,
        '课表',
        () => _openPage(SchedulePage(state: state)),
      ),
      tile(Icons.grid_view_rounded, '全部功能', _openAllFeatures),
    ];
    // 默认 1.0 字号：一行四宫格（高约 56）；字号缩放 > 1.3（老人模式 /
    // 系统大字体）时改为两列两行，「全部功能」等四字标签不再被挤成省略号。
    final largeText = MediaQuery.textScalerOf(context).scale(10) / 10 > 1.3;
    if (!largeText) {
      return Row(
        children: [
          for (var i = 0; i < tiles.length; i++) ...[
            if (i > 0) const SizedBox(width: 7),
            tiles[i],
          ],
        ],
      );
    }
    return Column(
      children: [
        Row(children: [tiles[0], const SizedBox(width: 7), tiles[1]]),
        const SizedBox(height: 7),
        Row(children: [tiles[2], const SizedBox(width: 7), tiles[3]]),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 6. 今日 AI 简报（单行入口：图标 + 标题 + 摘要 + 未读角标/状态 + 箭头）
  // ---------------------------------------------------------------------------

  Widget _buildBriefingRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final b = state.briefing;
    final unread = briefingUnreadCount(b);
    final headline = briefingHeadline(
      b,
      customTopics: state.customBriefingTopics,
    );
    final dateLabel = homeDateShort(b?['brief_date']);

    final bool hasUnread = unread > 0;
    final String statusText;
    if (hasUnread) {
      statusText = unread > 99 ? '99+ 条新' : '$unread 条新';
    } else if (b == null) {
      statusText = '未生成';
    } else {
      statusText = '已读';
    }
    final headlineText = b == null ? '还没有今天的简报，点开查看或刷新' : headline;
    final semantics =
        '今日 AI 简报${dateLabel.isEmpty ? '' : '（$dateLabel）'}，'
        '${hasUnread ? '未读 $unread 条' : statusText}，$headlineText，点按查看全文';
    void open() => _openPage(BriefingDetailPage(state: state));

    return Semantics(
      button: true,
      label: semantics,
      onTap: open,
      excludeSemantics: true,
      child: Material(
        color: cs.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(_cardRadius),
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: open,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(11, 12, 9, 12),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(
                    Icons.auto_awesome_rounded,
                    size: 16,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        flex: 4,
                        child: Text(
                          '今日 AI 简报',
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            height: 1.2,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        flex: 5,
                        child: Text(
                          headlineText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            height: 1.25,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: hasUnread
                        ? cs.primary
                        : cs.onSurface.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    statusText,
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: hasUnread ? FontWeight.w800 : FontWeight.w500,
                      height: 1.15,
                      color: hasUnread ? cs.onPrimary : cs.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 1),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: cs.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 7. AI 助手（单行输入框样式入口 + 一行可横滑的示例问题胶囊）
  // ---------------------------------------------------------------------------

  Widget _buildAssistantBox(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final onColor = cs.onPrimaryContainer;
    const hintText = '问问 AI：这个月钱花哪了？';
    const suggestions = <String>['今天有什么值得看的新闻？', '这个月我的钱花哪了？', '帮我记一笔：午饭 25 元'];
    return Material(
      color: cs.primaryContainer,
      borderRadius: BorderRadius.circular(_cardRadius),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 输入框样式的整行入口：点整行（含右侧发送按钮）都会空发送进入 AI 助手。
            Semantics(
              button: true,
              label: '打开 AI 助手。$hintText',
              onTap: () => _openAi(),
              excludeSemantics: true,
              child: Material(
                color: cs.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                  side: BorderSide(color: onColor.withValues(alpha: 0.16)),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _openAi(),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
                    child: Row(
                      children: [
                        Icon(
                          Icons.auto_awesome_rounded,
                          size: 17,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            hintText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              height: 1.2,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          width: 28,
                          height: 28,
                          decoration: BoxDecoration(
                            color: cs.primary,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Icons.arrow_upward_rounded,
                            size: 15,
                            color: cs.onPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            // 三个示例问题（保留原来的 initialQuery / freshQuery 打开逻辑），可横向滑动。
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              clipBehavior: Clip.hardEdge,
              child: Row(
                children: [
                  for (var i = 0; i < suggestions.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    _AssistantSuggestionChip(
                      text: suggestions[i],
                      onTap: () => _openAi(query: suggestions[i]),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 8. 摘要条（一行四项：图标 + 数值 + 标签竖排小字；数值为 0 / 未设置时
  //    弱化为灰色但仍可点，有内容时数值用 primary 色；超预算仍用 error）
  // ---------------------------------------------------------------------------

  Widget _buildSummaryBar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pending = homePendingTransactions(state);
    final pickups = homePickupPackages(state);
    final members = state.familyMembers.length;
    final chores = state.chores.length;
    final familyValue = members > 0
        ? '$members人'
        : (chores > 0 ? '$chores项' : '0人');

    final total = homeMonthBudgetTotal(state);
    final spent = homeMonthSpent(state);
    String budgetValue;
    var budgetMuted = false;
    if (total > 0) {
      final pct = (spent / total * 100).round().clamp(0, 999);
      budgetValue = '$pct%';
      // 预算已设但一分未花（0%）：同样视为「0 值」弱化，仍可点开设置/查看。
      budgetMuted = pct <= 0;
    } else {
      final latest = state.metrics.isNotEmpty ? state.metrics.first : null;
      final sleep = (latest?['sleep_duration_min'] as num?)?.toInt();
      if (sleep != null && sleep > 0) {
        final hours = sleep / 60.0;
        final text = hours >= 10
            ? hours.round().toString()
            : (hours == hours.roundToDouble()
                  ? hours.round().toString()
                  : hours.toStringAsFixed(1));
        budgetValue = '睡${text}h';
      } else {
        // 不再显示「—」「已清」「未设置」这类无信息文案：零值给可执行的下一步。
        budgetValue = '设预算';
        budgetMuted = true;
      }
    }

    final cells = <_SummaryCell>[
      _SummaryCell(
        icon: Icons.receipt_long_outlined,
        title: '待核账',
        value: '${pending.length}笔',
        muted: pending.isEmpty,
        alert: false,
        semantics: pending.isNotEmpty
            ? '待核账 ${pending.length} 笔，点开核对'
            : '没有待核账，点开查看记账',
        onTap: () => showHomeVerifySheet(context, state),
      ),
      _SummaryCell(
        icon: Icons.local_shipping_outlined,
        title: '待取件',
        value: '${pickups.length}件',
        muted: pickups.isEmpty,
        alert: false,
        semantics: pickups.isNotEmpty
            ? '待取件 ${pickups.length} 件，点开查看快递'
            : '没有待取件，点开查看快递',
        onTap: () => showHomePickupSheet(context, state),
      ),
      _SummaryCell(
        icon: Icons.family_restroom_rounded,
        title: '家庭',
        value: familyValue,
        muted: members == 0 && chores == 0,
        alert: false,
        semantics:
            '家庭：${members > 0 ? '$members 位成员' : (chores > 0 ? '$chores 项家务' : '尚未设置')}，点开家庭协作',
        onTap: () => _openPage(FamilyHubPage(state: state)),
      ),
      _SummaryCell(
        icon: Icons.savings_outlined,
        title: '预算',
        value: budgetValue,
        muted: budgetMuted,
        alert: total > 0 && spent > total,
        semantics: total > 0
            ? '本月预算已用 ${(spent / total * 100).round()}%，点开查看预算与作息'
            : '本月未设置预算，点开设置预算与作息',
        onTap: () => showHomeBudgetSheet(
          context,
          state,
          onAddMetric: widget.onAddMetric,
        ),
      ),
    ];

    // 一项统计行：Expanded 平分宽度，中间用 1×24 细竖线分隔。
    Widget rowOf(List<_SummaryCell> group) {
      return Row(
        children: [
          for (var i = 0; i < group.length; i++) ...[
            if (i > 0)
              Container(
                width: 1,
                height: 24,
                color: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            Expanded(child: _SummaryTile(cell: group[i])),
          ],
        ],
      );
    }

    // 默认 1.0 字号：一行四项（高约 60）；字号缩放 > 1.6（老人模式 /
    // 系统大字体）时改为 2×2，数值与标签保持完整可读而不是省略号。
    final largeText = MediaQuery.textScalerOf(context).scale(10) / 10 > 1.6;
    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(_cardRadius),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: largeText
          ? Column(
              children: [
                rowOf(cells.sublist(0, 2)),
                Container(
                  height: 1,
                  color: cs.outlineVariant.withValues(alpha: 0.45),
                ),
                rowOf(cells.sublist(2, 4)),
              ],
            )
          : rowOf(cells),
    );
  }

  // ---------------------------------------------------------------------------
  // 9. 全部功能与工具（一行小入口，打开分组面板）
  // ---------------------------------------------------------------------------

  Widget _buildAllFeaturesRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '全部功能与工具：待办、课表、快递、作息、设置',
      onTap: _openAllFeatures,
      excludeSemantics: true,
      child: Material(
        color: cs.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _openAllFeatures,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                Icon(Icons.apps_rounded, size: 17, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  flex: 6,
                  child: Text(
                    '全部功能与工具',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Flexible(
                  flex: 8,
                  child: Text(
                    '待办 · 课表 · 快递 · 作息 · 设置',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w500,
                      height: 1.2,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: cs.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 私有小组件 / 纯函数
// ---------------------------------------------------------------------------

/// `is_top_focus` 兼容服务端可能返回的 1 / true / "1" 写法。
bool _isTopFocusTodo(Map<String, dynamic> todo) {
  final v = todo['is_top_focus'];
  if (v is bool) return v;
  if (v is num) return v.toInt() == 1;
  final s = (v ?? '').toString().trim().toLowerCase();
  return s == '1' || s == 'true';
}

class _FocusTodoRow extends StatelessWidget {
  final Map<String, dynamic> todo;
  final String Function(String) dueLabel;
  final Future<void> Function(Map<String, dynamic>) onToggle;

  const _FocusTodoRow({
    required this.todo,
    required this.dueLabel,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final title = (todo['title'] ?? '').toString().trim();
    final top = _isTopFocusTodo(todo);
    final due = dueLabel((todo['due_date'] ?? '').toString());
    final overdue = due.startsWith('逾期');
    final label = title.isEmpty ? '未命名待办' : title;
    void toggle() {
      onToggle(todo);
    }

    return Semantics(
      button: true,
      label: '完成待办：$label${due.isEmpty ? '' : '，$due'}',
      onTap: toggle,
      excludeSemantics: true,
      child: InkWell(
        onTap: toggle,
        borderRadius: BorderRadius.circular(8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 26),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 1, vertical: 3),
            child: Row(
              children: [
                Icon(
                  Icons.radio_button_unchecked_rounded,
                  size: 18,
                  color: cs.primary,
                ),
                const SizedBox(width: 6),
                if (top) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      '重点',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        height: 1.15,
                        color: cs.onSecondaryContainer,
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                if (due.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 86),
                    child: Text(
                      due,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                        color: overdue ? cs.error : cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AssistantSuggestionChip extends StatelessWidget {
  final String text;
  final VoidCallback onTap;

  const _AssistantSuggestionChip({required this.text, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '示例问题：$text',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: cs.surface.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            child: Text(
              text,
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                height: 1.2,
                color: cs.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SummaryTile extends StatelessWidget {
  final _SummaryCell cell;

  const _SummaryTile({required this.cell});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 0 值弱化：灰阶（onSurfaceVariant）而不是把透明度压得很低，保证可读；
    // 有内容时数值用 primary，超预算仍用 error 提醒。
    final mutedColor = cs.onSurfaceVariant;
    final valueColor = cell.muted
        ? mutedColor
        : (cell.alert ? cs.error : cs.primary);
    final iconColor = cell.muted
        ? cs.onSurfaceVariant.withValues(alpha: 0.7)
        : cs.primary;
    final labelColor = cs.onSurfaceVariant;

    return Semantics(
      button: true,
      label: cell.semantics,
      onTap: cell.onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: cell.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(cell.icon, size: 18, color: iconColor),
              const SizedBox(height: 1),
              Text(
                cell.value,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w800,
                  height: 1.15,
                  color: valueColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 1),
              Text(
                cell.title,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  color: labelColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SummaryCell {
  final IconData icon;
  final String title;
  final String value;

  /// 数值为 0 / 未设置：仍保留入口（InkWell + Semantics.onTap 不变），
  /// 只把数值与图标从 primary 换成灰阶弱化。
  final bool muted;

  /// 需要提醒的数值（如本月超预算）：数值用 error 色。
  final bool alert;
  final String semantics;
  final VoidCallback onTap;

  const _SummaryCell({
    required this.icon,
    required this.title,
    required this.value,
    required this.muted,
    required this.alert,
    required this.semantics,
    required this.onTap,
  });
}
