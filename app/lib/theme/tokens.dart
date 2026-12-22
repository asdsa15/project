// LifeOS 设计 token（DS 2.0，唯一来源）。
//
// 方案 §2.5A：暖米白底 + 纯白卡片 + 漫射阴影 + 大圆角；
// 强调色为暖陶土，辅色为低饱和鼠尾草绿 / 柔和珊瑚红 / 雾霾蓝。
// 所有 v1.7 导出名保持不变，页面与并行代理可继续直接 import。

import 'package:flutter/material.dart';

// ============================================================================
// 种子主题（5 个可换 seed，首项为默认暖陶土）
// ============================================================================

/// 默认强调色：暖陶土（用于主按钮与核心进度）。
const Color kTerracotta = Color(0xFFB8623F);

/// 五色种子：首项暖陶土（默认），其余为低饱和辅助主题。
///
/// key 沿用 v1.7 的持久化值（`blue/indigo/amber/rose/slate`），其中 `blue` 是历史默认
/// key，现在映射到默认暖陶土，老用户升级后无需迁移 `theme_key`。
const List<Color> kSeedColors = <Color>[
  kTerracotta, // 暖陶土（默认，key: blue）
  Color(0xFF6E7F9B), // 低饱和暮蓝（key: indigo）
  Color(0xFFC2924F), // 低饱和琥珀（key: amber）
  Color(0xFFB8737A), // 低饱和陶红（key: rose）
  Color(0xFF5E6876), // 石墨灰（key: slate）
];

/// 与 [kSeedColors] 一一对应的主题 key（对应 `AppState.themeKey`）。
const List<String> kSeedKeys = <String>[
  'blue',
  'indigo',
  'amber',
  'rose',
  'slate',
];

/// `themeKey` → 种子色（由 [kSeedColors] 派生，不另存色值）。
final Map<String, Color> kThemeSeedColors = Map<String, Color>.unmodifiable(
  <String, Color>{
    for (var i = 0; i < kSeedKeys.length; i++) kSeedKeys[i]: kSeedColors[i],
  },
);

/// 按主题 key 取种子色；未知 / 空 key 回退到默认暖陶土。
Color kSeedColorOf(String? themeKey) =>
    kThemeSeedColors[themeKey] ?? kSeedColors.first;

// ============================================================================
// 表面色（浅色暖米白 / 纯白卡片；深色炭黑 / 深灰卡片）
// ============================================================================

/// 浅色页面底色：温润暖米白 `#F7F6F2`。
const Color kBgWarm = Color(0xFFF7F6F2);

/// 深色页面底色：温润炭黑 `#111318`。
const Color kBgDark = Color(0xFF111318);

/// 浅色卡片底色：纯白 `#FFFFFF`。
const Color kCardLight = Color(0xFFFFFFFF);

/// 深色卡片底色：`#1B1F27`。
const Color kCardDark = Color(0xFF1B1F27);

/// 浅色弱表面（输入框 / 胶囊 / 次级容器）。
const Color kSurfaceMuted = Color(0xFFEFECE5);

/// 深色弱表面（输入框 / 胶囊 / 次级容器）。
const Color kSurfaceMutedDark = Color(0xFF232833);

/// 浅色极淡分隔线。
const Color kDividerLight = Color(0xFFECE8E0);

/// 按 ColorScheme 亮度取卡片底色。
Color kCardColorOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kCardDark : kCardLight;

/// 按 ColorScheme 亮度取弱表面底色。
Color kMutedSurfaceOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kSurfaceMutedDark : kSurfaceMuted;

/// 按 ColorScheme 亮度取页面底色。
Color kPageBackgroundOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kBgDark : kBgWarm;

// ============================================================================
// 辅助语义色（低饱和）
// ============================================================================

/// 鼠尾草绿：收入 / 完成。
const Color kSage = Color(0xFF6B927A);

/// 柔和珊瑚红：超支 / 预警。
const Color kCoral = Color(0xFFD07A6E);

/// 雾霾蓝：行程 / 日程。
const Color kMist = Color(0xFF7A91AC);

/// 危险 / 错误状态（柔和珊瑚红加深，保证白底可读）。
const Color kDanger = Color(0xFFC25B52);

/// 警示 / 待处理状态（沿用柔和珊瑚红）。
const Color kWarning = kCoral;

/// 成功 / 完成状态（沿用鼠尾草绿）。
const Color kSuccess = kSage;

// ============================================================================
// 圆角 / 间距
// ============================================================================

/// Hero 主卡大圆角。
const double kRadiusHero = 28;

/// 卡片圆角（主卡 20dp）。
const double kRadiusCard = 20;

/// 胶囊控件圆角（输入框 / 按钮 / 小容器 14dp）。
const double kRadiusControl = 14;

/// 底部弹层 / 侧栏圆角。
const double kRadiusSheet = 24;

/// 页面外边距。
const double kGapPage = 12;

/// 卡片之间的间距（也是 `AppCard` 的默认底边距；普通页 12–14dp）。
const double kGapCard = 12;

/// 卡片内边距（新代码统一 16dp；旧 `AppCard` 仍用 kGapCard 兼容既有测试）。
const double kPadCard = 16;

/// 列表项 / 行内元素之间的小间距。
const double kGapItem = 8;

// ============================================================================
// 阴影
// ============================================================================

/// 卡片漫射阴影：alpha≈0.04、blur 12、offset (0, 4)（浅色主题）。
const List<BoxShadow> kShadowCard = <BoxShadow>[
  BoxShadow(
    color: Color(0x0A000000), // black @ 0.04
    blurRadius: 12,
    offset: Offset(0, 4),
  ),
];

/// Hero 主卡阴影：更宽幅但不厚重。
const List<BoxShadow> kShadowHero = <BoxShadow>[
  BoxShadow(
    color: Color(0x12000000), // black @ 0.07
    blurRadius: 24,
    offset: Offset(0, 10),
  ),
];

/// 按亮暗取卡片阴影：浅色返回 [kShadowCard]；深色靠极淡高光边，不投影。
List<BoxShadow> kCardShadowOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? const <BoxShadow>[] : kShadowCard;

// ============================================================================
// 排版（金额 / 时间统一 tabularFigures；标题 / 正文 / 辅助三层灰阶）
// ============================================================================

/// 等宽数字特性：金额与时间统一使用。
const List<FontFeature> kTabularFigures = <FontFeature>[
  FontFeature.tabularFigures(),
];

/// 页面大标题。
const TextStyle kTitleStyle = TextStyle(
  fontSize: 22,
  fontWeight: FontWeight.w700,
  letterSpacing: -0.4,
  height: 1.25,
  fontFeatures: kTabularFigures,
);

/// 区块标题。
const TextStyle kSectionTitleStyle = TextStyle(
  fontSize: 16,
  fontWeight: FontWeight.w700,
  letterSpacing: -0.1,
  height: 1.3,
);

/// 正文。
const TextStyle kBodyStyle = TextStyle(
  fontSize: 15,
  fontWeight: FontWeight.w400,
  height: 1.45,
);

/// 辅助说明。
const TextStyle kCaptionStyle = TextStyle(
  fontSize: 12.5,
  fontWeight: FontWeight.w500,
  height: 1.35,
);

/// 金额数字。
const TextStyle kAmountStyle = TextStyle(
  fontSize: 26,
  fontWeight: FontWeight.w700,
  letterSpacing: -0.6,
  height: 1.1,
  fontFeatures: kTabularFigures,
);

/// 时间数字。
const TextStyle kTimeStyle = TextStyle(
  fontSize: 13,
  fontWeight: FontWeight.w600,
  height: 1.3,
  fontFeatures: kTabularFigures,
);

// ============================================================================
// 兼容辅助
// ============================================================================

/// 卡片统一描边：DS2.0 浅色取消 1px 深灰描边（返回 transparent）；
/// 深色仅保留极淡高光边 `white @ 6%`。
Color kCardBorder(ColorScheme cs) {
  return cs.brightness == Brightness.dark
      ? Colors.white.withValues(alpha: 0.06)
      : Colors.transparent;
}

/// 按亮暗取分隔线颜色。
Color kDividerOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kCardBorder(cs) : kDividerLight;
