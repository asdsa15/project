// LifeOS 2026-12-22 完整版（日常与远方）今日页三套模板高保真实现。
//
// 对照 [今日三款.png]：
//  1. 顶栏：左 ☰ 侧栏，右 ● 同步状态 + 搜索 + 扫一扫 + ⊞ 四宫格（纯图标）
//  2. 三款 Hero：
//     - 山水日常：全出血青绿层峦 + 暖日 + 飞鸟 + 松林剪影 + 地区胶囊 + 衬线大问候 + 下一项胶囊
//     - 纸页时光：超大红棕日期 + 月份星期农历 + 「查看日程」胶囊 + 底线 + 下一项大字标题
//     - 随听随读：日期农历 + 地区胶囊 + 淡紫圆角听读续播卡（封面 + 播放/续读）
//  3. 微叠白色 4 格状态条：天气 / 油价 / 限行 / 快递（竖细线分隔，保留首页油价）
//  4. 我的常用：8 宫格柔和彩色圆角图标 + 标题行右侧「全部功能 ›」
//  5. 今天要处理：单张白底圆角卡 + 内部细线分隔（待核对 / 待取快递 / 今日日程 / 家庭消息）
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/leisure_store.dart';
import '../../theme/template_style.dart';
import '../../theme/tokens.dart';
import '../../utils/home_dashboard_model.dart';
import '../../utils/home_template_prefs.dart';

class HomeDailyView extends StatelessWidget {
  const HomeDailyView({
    super.key,
    required this.state,
    required this.data,
    required this.template,
    required this.style,
    required this.now,
    required this.scrollController,
    required this.onRefresh,
    required this.onOpenDrawer,
    required this.onCycleTemplate,
    required this.onOpenSearch,
    required this.onOpenScan,
    required this.onOpenAllFeatures,
    required this.onPickRegion,
    required this.onOpenWeather,
    required this.onOpenSchedule,
    required this.onTapScheduleItem,
    required this.onOpenReconcile,
    required this.onOpenPackages,
    required this.onOpenFamilyChat,
    required this.onOpenReader,
    required this.onOpenMusic,
    required this.onOpenBriefing,
    required this.onOpenOil,
    required this.onOpenTraffic,
    required this.onOpenSyncStatus,
    required this.onEditHome,
    required this.onOpenLedger,
    required this.onOpenTodo,
    required this.onOpenTravel,
    required this.onOpenKitchen,
    required this.onQuickExpense,
    required this.onQuickTodo,
    required this.onOpenAi,
    required this.weatherSummary,
    required this.oilSummary,
    required this.trafficSummary,
    required this.lunarLine,
    required this.syncLabel,
    required this.syncAbnormal,
    required this.greetingText,
    required this.regionLabel,
    required this.waitingPickupCount,
    this.recentLeisure,
  });

  final AppState state;
  final HomeDashboardData data;
  final HomeTemplate template;
  final HomeTemplateStyle style;
  final DateTime now;
  final ScrollController scrollController;
  final Future<void> Function() onRefresh;
  final VoidCallback onOpenDrawer;
  final VoidCallback onCycleTemplate;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenScan;
  final VoidCallback onOpenAllFeatures;
  final VoidCallback onPickRegion;
  final VoidCallback onOpenWeather;
  final VoidCallback onOpenSchedule;
  final void Function(HomeScheduleItem item) onTapScheduleItem;
  final VoidCallback onOpenReconcile;
  final VoidCallback onOpenPackages;
  final VoidCallback onOpenFamilyChat;
  final VoidCallback onOpenReader;
  final VoidCallback onOpenMusic;
  final VoidCallback onOpenBriefing;
  final VoidCallback onOpenOil;
  final VoidCallback onOpenTraffic;
  final VoidCallback onOpenSyncStatus;
  final VoidCallback onEditHome;
  final VoidCallback onOpenLedger;
  final VoidCallback onOpenTodo;
  final VoidCallback onOpenTravel;
  final VoidCallback onOpenKitchen;
  final VoidCallback onQuickExpense;
  final VoidCallback onQuickTodo;
  final VoidCallback onOpenAi;
  final String weatherSummary;
  final String oilSummary;
  final String trafficSummary;
  final String lunarLine;
  final String syncLabel;
  final bool syncAbnormal;
  final String greetingText;
  final String regionLabel;
  final int waitingPickupCount;
  final LeisureMediaItem? recentLeisure;

  static const List<String> _cnWeekdays = <String>[
    '一',
    '二',
    '三',
    '四',
    '五',
    '六',
    '日',
  ];

  static const List<String> _cnMonths = <String>[
    '一月',
    '二月',
    '三月',
    '四月',
    '五月',
    '六月',
    '七月',
    '八月',
    '九月',
    '十月',
    '十一月',
    '十二月',
  ];

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.paddingOf(context).top;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final shortCity = regionLabel.split('（').first.trim();

    return ColoredBox(
      color: style.pageBg,
      child: RefreshIndicator(
        key: const ValueKey('home_refresh'),
        onRefresh: onRefresh,
        color: style.accent,
        backgroundColor: style.cardBg,
        child: ListView(
          key: const ValueKey('home_scroll'),
          controller: scrollController,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(bottom: 20),
          children: <Widget>[
            // 1. 顶部导航栏
            Padding(
              padding: EdgeInsets.fromLTRB(8, topInset + 4, 8, 2),
              child: _buildTopBar(context),
            ),

            // 2. 三款差异化 Hero
            switch (template) {
              HomeTemplate.mountains => _buildMountainsHero(context, dark, shortCity),
              HomeTemplate.timeline => _buildTimelineHero(context, shortCity),
              HomeTemplate.leisure => _buildLeisureHero(context, shortCity),
            },

            // 3. 微叠 4 格状态条（天气 / 油价 / 限行 / 快递）
            Transform.translate(
              offset: Offset(0, template == HomeTemplate.mountains ? -14 : 0),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 15),
                child: _buildFourStatStrip(context, dark),
              ),
            ),

            // 4. 我的常用（8 宫格）
            Padding(
              padding: EdgeInsets.fromLTRB(
                15,
                template == HomeTemplate.mountains ? 2 : 14,
                15,
                0,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _SectionRow(
                    title: '我的常用',
                    actionLabel: '全部功能 ›',
                    actionKey: const ValueKey('home_all_features_btn'),
                    ink: style.ink,
                    accent: style.accent,
                    onAction: onOpenAllFeatures,
                  ),
                  const SizedBox(height: 6),
                  _buildFavoritesGrid(context),

                  // 5. 今天要处理（单张大白卡 + 细线分隔）
                  const SizedBox(height: 14),
                  _SectionRow(
                    title: '今天要处理',
                    actionLabel: '查看待办 ›',
                    ink: style.ink,
                    accent: style.accent,
                    onAction: onOpenTodo,
                  ),
                  const SizedBox(height: 6),
                  _buildTodayActionCard(context, dark),

                  // 6. 底部轻量信息与编辑入口
                  const SizedBox(height: 10),
                  _buildFooterHintRow(context),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 顶栏：左 ☰ 侧栏，右 ● 同步状态 + 🔍 + 扫一扫 + ⊞ 四宫格
  // ---------------------------------------------------------------------------

  Widget _buildTopBar(BuildContext context) {
    final dotColor = syncAbnormal
        ? Theme.of(context).colorScheme.error
        : const Color(0xFF50A581);
    return Row(
      children: <Widget>[
        _TopIconBtn(
          key: const ValueKey('home_menu_btn'),
          icon: Icons.menu_rounded,
          tooltip: '打开侧栏',
          color: style.ink,
          onTap: onOpenDrawer,
        ),
        const Spacer(),
        InkWell(
          key: const ValueKey('home_sync_dot'),
          onTap: onOpenSyncStatus,
          borderRadius: BorderRadius.circular(12),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44, maxWidth: 96),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      syncLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: syncAbnormal ? dotColor : style.subInk,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        _TopIconBtn(
          key: const ValueKey('home_search_entry'),
          icon: Icons.search_rounded,
          tooltip: '全局搜索',
          color: style.ink,
          onTap: onOpenSearch,
        ),
        _TopIconBtn(
          key: const ValueKey('home_scan_entry'),
          icon: Icons.qr_code_scanner_rounded,
          tooltip: '扫一扫',
          color: style.ink,
          onTap: onOpenScan,
        ),
        _TopIconBtn(
          key: const ValueKey('home_all_features_icon'),
          icon: Icons.grid_view_rounded,
          tooltip: '全部功能',
          color: style.ink,
          onTap: onOpenAllFeatures,
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Hero 1：山水日常（全出血青绿山景 + 暖日 + 飞鸟 + 松林剪影 + 地区/日程胶囊）
  // ---------------------------------------------------------------------------

  Widget _buildMountainsHero(
    BuildContext context,
    bool dark,
    String shortCity,
  ) {
    final weekday = '周${_cnWeekdays[now.weekday - 1]}';
    final next = data.schedule.isNotEmpty ? data.schedule.first : null;
    final nextText = next != null
        ? '${next.timeLabel}　${next.title}'
        : '今日日程清空 · 去安排';

    return CustomPaint(
      painter: _FullDesignMountainPainter(
        bg: style.pageBg,
        sky: style.heroTop,
        rock: style.hill,
        sun: style.sun,
        dark: dark,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 30),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '${now.month} 月 ${now.day} 日　$weekday',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: style.ink,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                      if (lunarLine.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            lunarLine,
                            key: const ValueKey('home_lunar_date'),
                            style: TextStyle(
                              fontSize: 12,
                              color: style.ink.withValues(alpha: 0.8),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                _SoftPill(
                  key: const ValueKey('home_region_chip'),
                  icon: Icons.location_on_outlined,
                  label: shortCity,
                  bg: style.cardBg.withValues(alpha: dark ? 0.85 : 0.92),
                  fg: style.accent,
                  onTap: onPickRegion,
                ),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              greetingText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'serif',
                fontSize: 30,
                height: 1.25,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
                color: style.ink,
              ),
            ),
            const SizedBox(height: 10),
            _SoftPill(
              label: nextText,
              bg: style.cardBg.withValues(alpha: dark ? 0.85 : 0.92),
              fg: style.accent,
              onTap: next != null ? () => onTapScheduleItem(next) : onOpenSchedule,
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Hero 2：纸页时光（超大红棕日期 + 星期农历 + 查看日程胶囊 + 下一项大标题）
  // ---------------------------------------------------------------------------

  Widget _buildTimelineHero(BuildContext context, String shortCity) {
    final weekday = '星期${_cnWeekdays[now.weekday - 1]}';
    final monthStr = _cnMonths[(now.month - 1).clamp(0, 11)];
    final next = data.schedule.isNotEmpty ? data.schedule.first : null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: style.hairline, width: 1),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Text(
                  now.day.toString().padLeft(2, '0'),
                  style: TextStyle(
                    fontFamily: 'serif',
                    fontSize: 62,
                    height: 0.96,
                    fontWeight: FontWeight.w500,
                    color: style.accent,
                    fontFeatures: kTabularFigures,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '$monthStr · $weekday',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: style.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      InkWell(
                        key: const ValueKey('home_region_chip'),
                        onTap: onPickRegion,
                        child: Text(
                          lunarLine.isNotEmpty
                              ? '$lunarLine · $shortCity'
                              : shortCity,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: style.subInk,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                _SoftPill(
                  label: '查看日程',
                  bg: style.accentSoft,
                  fg: style.accent,
                  onTap: onOpenSchedule,
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          InkWell(
            onTap: next != null ? () => onTapScheduleItem(next) : onOpenSchedule,
            borderRadius: BorderRadius.circular(12),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        next != null ? '下一项 · ${next.timeLabel}' : '今日日程',
                        style: TextStyle(fontSize: 12, color: style.subInk),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        next?.title ?? '今天暂无安排，点此新增',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                          color: style.ink,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: onOpenSchedule,
                  icon: Icon(
                    Icons.calendar_today_outlined,
                    size: 21,
                    color: style.ink,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Hero 3：随听随读（顶部日期地区 + 淡紫圆角听读续播卡）
  // ---------------------------------------------------------------------------

  Widget _buildLeisureHero(BuildContext context, String shortCity) {
    final weekday = '周${_cnWeekdays[now.weekday - 1]}';
    final recent = recentLeisure;
    final hasRecent = recent != null && recent.displayName.trim().isNotEmpty;
    final isMusic = recent?.mediaType == 'music';

    final primaryTitle = hasRecent ? recent.displayName.trim() : '还没有正在听读的内容';
    final primarySub = hasRecent
        ? (isMusic
            ? '上次播放 · ${recent.positionMs ~/ 60000}:${(recent.positionMs ~/ 1000 % 60).toString().padLeft(2, '0')}'
            : '上次阅读 · 第 ${recent.chapterIndex + 1} 章')
        : '导入本地音乐或 TXT 小说';

    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 2, 15, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${now.month} 月 ${now.day} 日　$weekday',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: style.ink,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    if (lunarLine.isNotEmpty)
                      Text(
                        lunarLine,
                        style: TextStyle(fontSize: 12, color: style.subInk),
                      ),
                  ],
                ),
              ),
              _SoftPill(
                key: const ValueKey('home_region_chip'),
                icon: Icons.location_on_outlined,
                label: shortCity,
                bg: style.accentSoft,
                fg: style.accent,
                onTap: onPickRegion,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: style.accentSoft,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: <Widget>[
                Row(
                  children: <Widget>[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                        width: 68,
                        height: 68,
                        child: CustomPaint(painter: _MiniLeisureArtPainter()),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            primarySub,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: style.subInk),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            primaryTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: style.ink,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: isMusic ? onOpenMusic : onOpenReader,
                      icon: Icon(
                        isMusic
                            ? Icons.play_arrow_rounded
                            : Icons.menu_book_rounded,
                        size: 26,
                        color: style.ink,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    Text(
                      hasRecent ? (isMusic ? '本地音乐队列' : '本地书架') : '听歌 · 看书',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: style.ink,
                      ),
                    ),
                    Wrap(
                      spacing: 6,
                      children: <Widget>[
                        _SoftPill(
                          label: '书架',
                          bg: style.cardBg.withValues(alpha: 0.72),
                          fg: style.accent,
                          onTap: onOpenReader,
                        ),
                        _SoftPill(
                          label: '音乐',
                          bg: style.cardBg.withValues(alpha: 0.72),
                          fg: style.accent,
                          onTap: onOpenMusic,
                        ),
                      ],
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

  // ---------------------------------------------------------------------------
  // 4 格白色状态条：天气 / 油价 / 限行 / 快递
  // ---------------------------------------------------------------------------

  Widget _buildFourStatStrip(BuildContext context, bool dark) {
    final pkgText = waitingPickupCount > 0
        ? '$waitingPickupCount 件待取'
        : (data.packageCount > 0 ? '${data.packageCount} 件在途' : '无待取');
    final cells = <({String label, String val, VoidCallback onTap})>[
      (
        label: '天气',
        val: weatherSummary.isNotEmpty ? weatherSummary : '查看',
        onTap: onOpenWeather,
      ),
      (
        label: '油价',
        val: oilSummary.isNotEmpty ? oilSummary : '查看',
        onTap: onOpenOil,
      ),
      (
        label: '今日限行',
        val: trafficSummary.isNotEmpty ? trafficSummary : '查看规则',
        onTap: onOpenTraffic,
      ),
      (
        label: '待取快递',
        val: pkgText,
        onTap: onOpenPackages,
      ),
    ];

    return Container(
      key: const ValueKey('home_bento_strip'),
      decoration: BoxDecoration(
        color: style.cardBg,
        borderRadius: BorderRadius.circular(16),
        boxShadow: dark
            ? null
            : <BoxShadow>[
                BoxShadow(
                  color: const Color(0xFF213D33).withValues(alpha: 0.06),
                  blurRadius: 14,
                  offset: const Offset(0, 5),
                ),
              ],
      ),
      padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 2),
      child: IntrinsicHeight(
        child: Row(
          children: <Widget>[
            for (var i = 0; i < cells.length; i++) ...<Widget>[
              if (i > 0)
                VerticalDivider(
                  width: 1,
                  thickness: 1,
                  indent: 4,
                  endIndent: 4,
                  color: style.hairline,
                ),
              Expanded(
                child: InkWell(
                  onTap: cells[i].onTap,
                  borderRadius: BorderRadius.circular(10),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        Text(
                          cells[i].label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: style.subInk),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          cells[i].val,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: style.ink,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 我的常用：8 宫格柔和彩色圆角图标
  // ---------------------------------------------------------------------------

  Widget _buildFavoritesGrid(BuildContext context) {
    final items = <({
      Key? key,
      IconData icon,
      String label,
      Color color,
      VoidCallback onTap,
    })>[
      (
        key: const ValueKey('home_quick_expense'),
        icon: Icons.account_balance_wallet_outlined,
        label: '记一笔',
        color: style.accent,
        onTap: onQuickExpense,
      ),
      (
        key: const ValueKey('home_quick_todo'),
        icon: Icons.check_box_outlined,
        label: '待办',
        color: style.blue,
        onTap: onOpenTodo,
      ),
      (
        key: const ValueKey('home_quick_ai'),
        icon: Icons.auto_awesome_outlined,
        label: '问 AI',
        color: style.hot,
        onTap: onOpenAi,
      ),
      (
        key: null,
        icon: Icons.chat_bubble_outline_rounded,
        label: '家庭聊天',
        color: style.lilac,
        onTap: onOpenFamilyChat,
      ),
      (
        key: null,
        icon: Icons.music_note_outlined,
        label: '音乐',
        color: style.blue,
        onTap: onOpenMusic,
      ),
      (
        key: null,
        icon: Icons.menu_book_outlined,
        label: '阅读',
        color: style.accent,
        onTap: onOpenReader,
      ),
      (
        key: null,
        icon: Icons.map_outlined,
        label: '足迹',
        color: style.lilac,
        onTap: onOpenTravel,
      ),
      (
        key: null,
        icon: Icons.restaurant_outlined,
        label: '厨房',
        color: style.hot,
        onTap: onOpenKitchen,
      ),
    ];

    return Column(
      children: <Widget>[
        for (var row = 0; row < 2; row++) ...<Widget>[
          if (row > 0) const SizedBox(height: 8),
          Row(
            children: <Widget>[
              for (var col = 0; col < 4; col++)
                Expanded(
                  child: _FavoriteTile(
                    key: items[row * 4 + col].key,
                    icon: items[row * 4 + col].icon,
                    label: items[row * 4 + col].label,
                    tintColor: items[row * 4 + col].color,
                    cardBg: style.cardBg,
                    ink: style.ink,
                    onTap: items[row * 4 + col].onTap,
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 今天要处理：单张白底圆角卡 + 细线分隔
  // ---------------------------------------------------------------------------

  Widget _buildTodayActionCard(BuildContext context, bool dark) {
    final rows = <Widget>[];

    void addRow(Widget w) {
      if (rows.isNotEmpty) {
        rows.add(Divider(height: 1, thickness: 1, color: style.hairline));
      }
      rows.add(w);
    }

    if (data.pendingCount > 0) {
      addRow(
        _ActionItemRow(
          icon: Icons.account_balance_wallet_outlined,
          iconColor: style.hot,
          cardBg: style.cardBg,
          title: '有 ${data.pendingCount} 笔转账待核对',
          subtitle: '支付通知 · 点此确认分类与方向',
          ink: style.ink,
          subInk: style.subInk,
          trailing: _SoftPill(
            label: '核对',
            bg: style.accentSoft,
            fg: style.accent,
            onTap: onOpenReconcile,
          ),
          onTap: onOpenReconcile,
        ),
      );
    }

    if (waitingPickupCount > 0) {
      addRow(
        _ActionItemRow(
          icon: Icons.inventory_2_outlined,
          iconColor: style.blue,
          cardBg: style.cardBg,
          title: '快递已到驿站 · $waitingPickupCount 件待取',
          subtitle: '点击查看取件码或请家人代取',
          ink: style.ink,
          subInk: style.subInk,
          trailing: _SoftPill(
            label: '查看',
            bg: style.accentSoft,
            fg: style.accent,
            onTap: onOpenPackages,
          ),
          onTap: onOpenPackages,
        ),
      );
    }

    if (data.schedule.isNotEmpty) {
      final s = data.schedule.first;
      addRow(
        _ActionItemRow(
          icon: Icons.calendar_today_outlined,
          iconColor: style.accent,
          cardBg: style.cardBg,
          title: s.title,
          subtitle: '${s.timeLabel}${s.meta == null ? '' : ' · ${s.meta}'}',
          ink: style.ink,
          subInk: style.subInk,
          onTap: () => onTapScheduleItem(s),
        ),
      );
    }

    if (data.family.isNotEmpty) {
      final f = data.family.first;
      addRow(
        _ActionItemRow(
          icon: Icons.chat_bubble_outline_rounded,
          iconColor: style.accent,
          cardBg: style.cardBg,
          title: f.title,
          subtitle: f.subtitle,
          ink: style.ink,
          subInk: style.subInk,
          onTap: onOpenFamilyChat,
        ),
      );
    }

    if (rows.isEmpty) {
      addRow(
        _ActionItemRow(
          icon: Icons.wb_sunny_outlined,
          iconColor: style.accent,
          cardBg: style.cardBg,
          title: '今天要处理的事项已清空',
          subtitle: '去看看今日简报或随手记一笔',
          ink: style.ink,
          subInk: style.subInk,
          onTap: onOpenBriefing,
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: style.cardBg,
        borderRadius: BorderRadius.circular(18),
        boxShadow: dark
            ? null
            : <BoxShadow>[
                BoxShadow(
                  color: const Color(0xFF142B24).withValues(alpha: 0.05),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      child: Column(children: rows),
    );
  }

  Widget _buildFooterHintRow(BuildContext context) {
    final spentStr = '本月支出 ¥${data.monthSpent.toStringAsFixed(2)}';
    final budgetStr = data.hasBudget
        ? '预算余 ¥${data.budgetRemaining.toStringAsFixed(0)}'
        : '设预算';
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 2,
      children: <Widget>[
        InkWell(
          onTap: onOpenLedger,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Text(
              '$spentStr · $budgetStr',
              style: TextStyle(
                fontSize: 12,
                color: style.subInk,
                fontFeatures: kTabularFigures,
              ),
            ),
          ),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            InkWell(
              key: const ValueKey('home_template_cycle_btn'),
              onTap: onCycleTemplate,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Text(
                  '${template.label} ⇄',
                  style: TextStyle(fontSize: 12, color: style.accent),
                ),
              ),
            ),
            InkWell(
              onTap: onEditHome,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Text(
                  '编辑首页',
                  style: TextStyle(fontSize: 12, color: style.subInk),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// =============================================================================
// 内部组件与全出血矢量插画
// =============================================================================

class _TopIconBtn extends StatelessWidget {
  const _TopIconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      height: 44,
      child: IconButton(
        tooltip: tooltip,
        onPressed: onTap,
        padding: EdgeInsets.zero,
        icon: Icon(icon, size: 22, color: color),
      ),
    );
  }
}

class _SoftPill extends StatelessWidget {
  const _SoftPill({
    super.key,
    this.icon,
    required this.label,
    required this.bg,
    required this.fg,
    required this.onTap,
  });

  final IconData? icon;
  final String label;
  final Color bg;
  final Color fg;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionRow extends StatelessWidget {
  const _SectionRow({
    required this.title,
    required this.actionLabel,
    this.actionKey,
    required this.ink,
    required this.accent,
    required this.onAction,
  });

  final String title;
  final String actionLabel;
  final Key? actionKey;
  final Color ink;
  final Color accent;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: <Widget>[
        Text(
          title,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
        InkWell(
          key: actionKey,
          onTap: onAction,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Text(
              actionLabel,
              style: TextStyle(fontSize: 12.5, color: accent),
            ),
          ),
        ),
      ],
    );
  }
}

class _FavoriteTile extends StatelessWidget {
  const _FavoriteTile({
    super.key,
    required this.icon,
    required this.label,
    required this.tintColor,
    required this.cardBg,
    required this.ink,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color tintColor;
  final Color cardBg;
  final Color ink;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Color.lerp(cardBg, tintColor, 0.13),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(icon, size: 20, color: tintColor),
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: ink),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionItemRow extends StatelessWidget {
  const _ActionItemRow({
    required this.icon,
    required this.iconColor,
    required this.cardBg,
    required this.title,
    required this.subtitle,
    required this.ink,
    required this.subInk,
    this.trailing,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final Color cardBg;
  final String title;
  final String subtitle;
  final Color ink;
  final Color subInk;
  final Widget? trailing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: <Widget>[
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: Color.lerp(cardBg, iconColor, 0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 19, color: iconColor),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: ink,
                    ),
                  ),
                  if (subtitle.trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        subtitle.trim(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: subInk),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            trailing ??
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: subInk.withValues(alpha: 0.72),
                ),
          ],
        ),
      ),
    );
  }
}

/// 完整版「日常与远方」山水日常全出血插画（含渐变天空、暖橙太阳、飞鸟、多层次山峦与右侧松林）。
class _FullDesignMountainPainter extends CustomPainter {
  const _FullDesignMountainPainter({
    required this.bg,
    required this.sky,
    required this.rock,
    required this.sun,
    required this.dark,
  });

  final Color bg;
  final Color sky;
  final Color rock;
  final Color sun;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    // 1. 顶部 bg -> 底部 sky 渐变
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[bg, sky],
        ).createShader(Rect.fromLTWH(0, 0, w, h)),
    );

    // 2. 暖橙大日（右上偏中）
    final sunR = (w * 0.072).clamp(22.0, 28.0);
    canvas.drawCircle(
      Offset(w * 0.77, h * 0.34),
      sunR,
      Paint()..color = sun,
    );

    // 3. 远山层
    final far = Path()
      ..moveTo(0, h * 0.71)
      ..lineTo(w * 0.12, h * 0.60)
      ..lineTo(w * 0.25, h * 0.67)
      ..lineTo(w * 0.43, h * 0.45)
      ..lineTo(w * 0.53, h * 0.54)
      ..lineTo(w * 0.68, h * 0.36)
      ..lineTo(w * 0.82, h * 0.48)
      ..lineTo(w * 0.95, h * 0.28)
      ..lineTo(w, h * 0.34)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(far, Paint()..color = rock.withValues(alpha: 0.32));

    // 4. 中山层
    final mid = Path()
      ..moveTo(0, h * 0.74)
      ..quadraticBezierTo(w * 0.22, h * 0.66, w * 0.47, h * 0.65)
      ..quadraticBezierTo(w * 0.72, h * 0.58, w * 0.91, h * 0.43)
      ..lineTo(w, h * 0.48)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(mid, Paint()..color = rock.withValues(alpha: 0.56));

    // 5. 近山层
    final near = Path()
      ..moveTo(0, h * 0.83)
      ..quadraticBezierTo(w * 0.35, h * 0.70, w * 0.72, h * 0.64)
      ..lineTo(w, h * 0.56)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(near, Paint()..color = rock.withValues(alpha: 0.80));

    // 6. 河道浅光
    final river = Path()
      ..moveTo(w * 0.26, h * 0.89)
      ..quadraticBezierTo(w * 0.50, h * 0.84, w * 0.76, h * 0.88)
      ..lineTo(w * 0.42, h * 0.94)
      ..close();
    canvas.drawPath(
      river,
      Paint()..color = Colors.white.withValues(alpha: dark ? 0.14 : 0.35),
    );

    // 7. 两只飞鸟
    final birdPaint = Paint()
      ..color = rock.withValues(alpha: dark ? 0.8 : 0.9)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    void drawBird(Offset c, double s) {
      final p = Path()
        ..moveTo(c.dx - s, c.dy)
        ..quadraticBezierTo(c.dx - s * 0.4, c.dy - s * 0.45, c.dx, c.dy + s * 0.12)
        ..quadraticBezierTo(c.dx + s * 0.4, c.dy - s * 0.5, c.dx + s, c.dy - s * 0.08);
      canvas.drawPath(p, birdPaint);
    }

    drawBird(Offset(w * 0.57, h * 0.26), 7.0);
    drawBird(Offset(w * 0.62, h * 0.20), 5.5);
  }

  @override
  bool shouldRepaint(covariant _FullDesignMountainPainter old) =>
      old.bg != bg ||
      old.sky != sky ||
      old.rock != rock ||
      old.sun != sun ||
      old.dark != dark;
}

class _MiniLeisureArtPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h),
      Paint()..color = const Color(0xFFD4C8ED),
    );
    canvas.drawCircle(
      Offset(w * 0.62, h * 0.40),
      w * 0.22,
      Paint()..color = const Color(0xFFFFF1C8),
    );
    const colors = <Color>[
      Color(0xFF8278AB),
      Color(0xFF675F96),
      Color(0xFF504974),
      Color(0xFF27263F),
    ];
    for (var i = 0; i < colors.length; i++) {
      final yBase = h * (0.58 + i * 0.10);
      final p = Path()
        ..moveTo(0, yBase)
        ..quadraticBezierTo(w * 0.45, yBase - h * 0.14, w, yBase - h * 0.05)
        ..lineTo(w, h)
        ..lineTo(0, h)
        ..close();
      canvas.drawPath(p, Paint()..color = colors[i]);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
