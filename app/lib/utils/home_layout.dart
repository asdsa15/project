/// 首页「一屏」布局纯逻辑（不依赖 Flutter / 网络 / 服务，可在纯 Dart 单测中验证）。
///
/// 输入是 `SafeArea` 内、已扣除底部导航后的可用高度 H 与系统字体倍率；
/// 输出是布局档位（normal / compact / minimal）以及每个区块应占的逻辑像素高度。
/// 正常与紧凑档的区块高度之和（含间距）恰好等于 H：既不留滚动，也不靠裁切伪造一屏。
library;

/// 布局档位。
enum HomeLayoutMode {
  /// H ≥ 620 且字体倍率 ≤ 1.3：八行完整首页。
  normal,

  /// 500 ≤ H < 620 且字体倍率 ≤ 1.15：简报并入查询框右侧。
  compact,

  /// H < 500，或字体过大放不下：极简首页（H < 384 或字体倍率 ≥ 2.0 时自动转左右两列 / 仅紧急提醒）。
  minimal,
}

/// 正常档最小可用高度。
const double kHomeNormalMinHeight = 620;

/// 紧凑档最小可用高度。
const double kHomeCompactMinHeight = 500;

/// 极简档设计总高；低于它时先转左右两列，仍不足则只保留紧急提醒与「全部」。
const double kHomeMinimalTotalHeight = 384;

/// 转入左右两列所需的最小高度。
const double kHomeTwoColumnMinHeight = 240;

/// 正常档允许的最大字体倍率（超过则降级，避免大字挤压/溢出）。
const double kHomeNormalMaxTextScale = 1.3;

/// 紧凑档允许的最大字体倍率。
const double kHomeCompactMaxTextScale = 1.15;

/// 正常档基准区块高度：合计 588 + 间距 32 = 620。
const double _nTopBar = 52;
const double _nAsk = 48;
const double _nNext = 96;
const double _nQuick = 64;
const double _nFocus = 128;
const double _nSummary = 104;
const double _nOil = 48;
const double _nBriefing = 48;

/// 紧凑档基准区块高度：合计 448 + 间距 32 = 480。
const double _cTopBar = 48;
const double _cAsk = 48;
const double _cNext = 76;
const double _cQuick = 52;
const double _cFocus = 80;
const double _cSummary = 96;
const double _cOil = 48;

/// 极简档基准区块高度：合计 360 + 间距 24 = 384。
const double _mTopBar = 48;
const double _mNext = 88;
const double _mQuick = 56;
const double _mSummary = 112;
const double _mAllAsk = 56;

/// 首页布局规格。所有高度单位均为逻辑像素。
class HomeLayoutSpec {
  const HomeLayoutSpec({
    required this.mode,
    required this.availableHeight,
    required this.textScale,
    required this.topBarHeight,
    required this.askHeight,
    required this.nextHeight,
    required this.quickHeight,
    required this.focusHeight,
    required this.summaryHeight,
    required this.oilHeight,
    required this.briefingHeight,
    required this.allAskHeight,
    required this.gap,
    required this.outerVerticalPadding,
    required this.totalHeight,
    required this.focusCount,
    required this.summaryRows,
    required this.quickColumns,
    required this.showFocus,
    required this.showOil,
    required this.showBriefingRow,
    required this.briefingInAskBar,
    required this.twoColumn,
    required this.emergencyOnly,
  });

  final HomeLayoutMode mode;

  /// 传入的可用高度（已做非负/有限值清洗）。
  final double availableHeight;

  /// 传入的字体倍率（已清洗）。
  final double textScale;

  /// 顶栏：日期、地区下拉、天气、刷新。
  final double topBarHeight;

  /// AI 自由查询框。极简档为 0（与「全部功能」合并为 [allAskHeight]）。
  final double askHeight;

  /// 「下一件事」主卡。
  final double nextHeight;

  /// 快捷入口：正常/紧凑档四个，极简档两个常用操作。
  final double quickHeight;

  /// 今日重点分组。极简档为 0。
  final double focusHeight;

  /// 待处理与个人摘要（两行两列）。
  final double summaryHeight;

  /// 本地油价单行。极简档为 0（收进全部功能）。
  final double oilHeight;

  /// 关注简报单行。只有正常档为 48，紧凑档并入查询框右侧。
  final double briefingHeight;

  /// 极简档的「全部功能和查询」合并行；其它档为 0。
  final double allAskHeight;

  /// 同组内的行间距。
  final double gap;

  /// 上下留白（顶部 + 底部合计为 2 倍）。
  final double outerVerticalPadding;

  /// 所有可见区块 + 间距后的总高；正常/紧凑档与 H 精确相等。
  final double totalHeight;

  /// 今日重点显示条数：正常 2、紧凑 1、极简 0。
  final int focusCount;

  /// 摘要区行数（正常/紧凑 2）。
  final int summaryRows;

  /// 快捷入口列数（正常/紧凑 4，极简 2，应急 1）。
  final int quickColumns;

  final bool showFocus;
  final bool showOil;
  final bool showBriefingRow;
  final bool briefingInAskBar;

  /// H < 384：横屏/分屏转为左右两列。
  final bool twoColumn;

  /// 连两列都不足（H < 240）：只保留紧急提醒与「全部」。
  final bool emergencyOnly;

  /// 正常/紧凑/极简三档都不依赖纵向滚动。
  bool get fitsWithoutScroll => true;

  /// 当前档位可见区块数量（用于计算间距与校验总和）。
  int get visibleBlockCount {
    if (emergencyOnly) return 2; // 紧急提醒 + 全部
    if (twoColumn) return 5; // 顶栏 / 下一件事 / 快捷 / 摘要 / 全部与查询（分两列）
    if (mode == HomeLayoutMode.minimal) return 5;
    if (mode == HomeLayoutMode.compact) return 7; // 简报并入查询框
    return 8;
  }

  /// 正常/紧凑/极简档的区块内容高度之和（不含间距）。
  double get contentHeight =>
      topBarHeight +
      askHeight +
      nextHeight +
      quickHeight +
      focusHeight +
      summaryHeight +
      oilHeight +
      briefingHeight +
      allAskHeight;

  /// 两行摘要中每一行可用的点击高度。
  double get summaryRowHeight => summaryRows == 0 ? 0 : summaryHeight / summaryRows;

  /// 极简档里摘要行高度（行间用 1px 分隔线画在单元格内部，不占布局高度）。
  bool get isMinimal => mode == HomeLayoutMode.minimal;
}

/// 按可用高度 [availableHeight] 与字体倍率 [textScale] 计算首页布局。
///
/// 档位判定：
/// - normal：H ≥ 620 且倍率 ≤ 1.3；
/// - compact：500 ≤ H < 620 且倍率 ≤ 1.15；
/// - minimal：H < 500，或大字超过当前档位容量；
/// - minimal + twoColumn：H < 384，或字体倍率 ≥ 2.0（超大字号给主卡与摘要更多纵向空间）；
/// - minimal + emergencyOnly：H < 240。
///
/// 正常 / 紧凑 / 极简（H ≥ 384）档会把超出基准的剩余高度按比例分给主卡、
/// 快捷入口与摘要分组，不新增行、不产生滚动。
HomeLayoutSpec computeHomeLayout({
  required double availableHeight,
  double textScale = 1.0,
}) {
  final h = (availableHeight.isFinite && availableHeight > 0)
      ? availableHeight
      : 0.0;
  final scale = (textScale.isFinite && textScale > 0) ? textScale : 1.0;

  // ---- 极端矮屏 / 超大字号：左右两列或仅紧急提醒 ----------------------
  if (h < kHomeMinimalTotalHeight || scale >= 2.0) {
    final emergency = h < kHomeTwoColumnMinHeight;
    final double top = emergency ? 0 : 48;
    final double quick = emergency ? 0 : 56;
    final double allAsk = emergency ? 56 : 48;
    final double leftGap = emergency ? 0 : 8;
    final double rightGap = emergency ? 0 : 8;
    // 左列：顶栏 + 下一件事；右列：快捷入口 + 摘要 + 全部与查询。
    final next = emergency
        ? (h - allAsk - 8).clamp(0.0, double.infinity).toDouble()
        : (h - top - leftGap).clamp(0.0, double.infinity).toDouble();
    final summary = emergency
        ? 0.0
        : (h - quick - allAsk - rightGap * 2)
            .clamp(0.0, double.infinity)
            .toDouble();
    return HomeLayoutSpec(
      mode: HomeLayoutMode.minimal,
      availableHeight: h,
      textScale: scale,
      topBarHeight: top,
      askHeight: 0,
      nextHeight: next,
      quickHeight: quick,
      focusHeight: 0,
      summaryHeight: summary,
      oilHeight: 0,
      briefingHeight: 0,
      allAskHeight: allAsk,
      gap: leftGap,
      outerVerticalPadding: 0,
      totalHeight: h,
      focusCount: 0,
      summaryRows: emergency ? 0 : 2,
      quickColumns: emergency ? 1 : 2,
      showFocus: false,
      showOil: false,
      showBriefingRow: false,
      briefingInAskBar: false,
      twoColumn: !emergency,
      emergencyOnly: emergency,
    );
  }

  // ---- 档位判定 ------------------------------------------------------
  HomeLayoutMode mode;
  if (h >= kHomeNormalMinHeight && scale <= kHomeNormalMaxTextScale) {
    mode = HomeLayoutMode.normal;
  } else if (h >= kHomeCompactMinHeight && scale <= kHomeCompactMaxTextScale) {
    mode = HomeLayoutMode.compact;
  } else {
    mode = HomeLayoutMode.minimal;
  }

  if (mode == HomeLayoutMode.normal) {
    const outer = 9.0; // 上 9 + 下 9 + 7 个间隙 × 2 = 32
    const gap = 2.0;
    final base = _nTopBar +
        _nAsk +
        _nNext +
        _nQuick +
        _nFocus +
        _nSummary +
        _nOil +
        _nBriefing +
        outer * 2 +
        gap * 7; // 620
    final extra = h - base;
    return HomeLayoutSpec(
      mode: mode,
      availableHeight: h,
      textScale: scale,
      topBarHeight: _nTopBar,
      askHeight: _nAsk,
      nextHeight: _nNext + extra * 0.5,
      quickHeight: _nQuick,
      focusHeight: _nFocus + extra * 0.25,
      summaryHeight: _nSummary + extra * 0.25,
      oilHeight: _nOil,
      briefingHeight: _nBriefing,
      allAskHeight: 0,
      gap: gap,
      outerVerticalPadding: outer,
      totalHeight: h,
      focusCount: 2,
      summaryRows: 2,
      quickColumns: 4,
      showFocus: true,
      showOil: true,
      showBriefingRow: true,
      briefingInAskBar: false,
      twoColumn: false,
      emergencyOnly: false,
    );
  }

  if (mode == HomeLayoutMode.compact) {
    const outer = 10.0; // 上 10 + 下 10 + 6 个间隙 × 2 = 32
    const gap = 2.0;
    final base = _cTopBar +
        _cAsk +
        _cNext +
        _cQuick +
        _cFocus +
        _cSummary +
        _cOil +
        outer * 2 +
        gap * 6; // 480
    final extra = h - base;
    return HomeLayoutSpec(
      mode: mode,
      availableHeight: h,
      textScale: scale,
      topBarHeight: _cTopBar,
      askHeight: _cAsk,
      nextHeight: _cNext + extra * 0.4,
      quickHeight: _cQuick,
      focusHeight: _cFocus + extra * 0.3,
      summaryHeight: _cSummary + extra * 0.3,
      oilHeight: _cOil,
      briefingHeight: 0,
      allAskHeight: 0,
      gap: gap,
      outerVerticalPadding: outer,
      totalHeight: h,
      focusCount: 1,
      summaryRows: 2,
      quickColumns: 4,
      showFocus: true,
      showOil: true,
      showBriefingRow: false,
      briefingInAskBar: true,
      twoColumn: false,
      emergencyOnly: false,
    );
  }

  // ---- minimal（H ≥ 384）--------------------------------------------
  const outer = 8.0; // 上 8 + 下 8 + 4 个间隙 × 2 = 24
  const gap = 2.0;
  final base = _mTopBar +
      _mNext +
      _mQuick +
      _mSummary +
      _mAllAsk +
      outer * 2 +
      gap * 4; // 384
  final extra = h - base;
  return HomeLayoutSpec(
    mode: HomeLayoutMode.minimal,
    availableHeight: h,
    textScale: scale,
    topBarHeight: _mTopBar,
    askHeight: 0,
    nextHeight: _mNext + extra * 0.4,
    quickHeight: _mQuick + extra * 0.2,
    focusHeight: 0,
    summaryHeight: _mSummary + extra * 0.4,
    oilHeight: 0,
    briefingHeight: 0,
    allAskHeight: _mAllAsk,
    gap: gap,
    outerVerticalPadding: outer,
    totalHeight: h,
    focusCount: 0,
    summaryRows: 2,
    quickColumns: 2,
    showFocus: false,
    showOil: false,
    showBriefingRow: false,
    briefingInAskBar: false,
    twoColumn: false,
    emergencyOnly: false,
  );
}

/// 将文本缩放到给定倍率后，单行是否仍能放进 [maxHeight]（含 [lineHeight] 系数）。
/// 供页面在 LayoutBuilder 里做「大字实测放不下就降级」的最后一道保险。
bool homeLineFits({
  required double fontSize,
  required double textScale,
  required double maxHeight,
  double lineHeight = 1.25,
}) {
  if (fontSize <= 0 || maxHeight <= 0) return false;
  final scale = (textScale.isFinite && textScale > 0) ? textScale : 1.0;
  return fontSize * scale * lineHeight <= maxHeight;
}
