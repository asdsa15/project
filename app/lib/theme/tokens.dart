// LifeOS 设计 token（唯一来源）。
//
// 方案 §3.1：颜色 / 圆角 / 间距 / 语义色集中在这里，页面与公共组件不再自己写死。
// 强调色只用 colorScheme.primary / primaryContainer（禁止 tertiaryContainer 作大面积底色）；
// 语义色只表示状态，不做装饰。

import 'package:flutter/material.dart';

/// 五色种子（沿用 main.dart 原有取值与顺序：blue / indigo / amber / rose / slate）。
const List<Color> kSeedColors = <Color>[
  Color(0xFF2563EB), // 晴空蓝（默认）
  Color(0xFF4F46E5), // 暮光靛紫
  Color(0xFFD97706), // 暖阳琥珀
  Color(0xFFE11D48), // 玫瑰绯红
  Color(0xFF334155), // 极简石墨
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

/// 按主题 key 取种子色；未知 / 空 key 回退到默认蓝。
Color kSeedColorOf(String? themeKey) =>
    kThemeSeedColors[themeKey] ?? kSeedColors.first;

/// 卡片圆角。
const double kRadiusCard = 16;

/// 控件（输入框 / 按钮 / 小容器）圆角。
const double kRadiusControl = 12;

/// 页面外边距。
const double kGapPage = 12;

/// 卡片之间的间距（也是 `AppCard` 的默认底边距、默认内边距）。
const double kGapCard = 10;

/// 列表项 / 行内元素之间的小间距。
const double kGapItem = 8;

/// 危险 / 错误状态。
const Color kDanger = Color(0xFFDC2626);

/// 警示 / 待处理状态。
const Color kWarning = Color(0xFFD97706);

/// 成功 / 完成状态。
const Color kSuccess = Color(0xFF16A34A);

/// 卡片统一描边：浅色 `#E5EAF2`，深色 `white @ 8%`（沿用 1.4.9 的 main.dart）。
Color kCardBorder(ColorScheme cs) {
  return cs.brightness == Brightness.dark
      ? Colors.white.withValues(alpha: 0.08)
      : const Color(0xFFE5EAF2);
}
