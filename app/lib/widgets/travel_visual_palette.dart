// 足迹视觉配色（2026-12-24 重做定版）。
//
// 球面层：固定一套夜灯质感配色，不做三模板 × 深浅色适配（用户放宽：
// 球面质感优先，颜色适配只做平面层）。固定色集中在本文件 [TravelNightPalette]，
// 首页小球与球面共用同一套。
// 平面层：[TravelFlatPalette.of] 由模板样式 + ColorScheme 派生，跟随
// 山水/时间轴/休闲三模板与深浅色；色相关系与球面同族（蓝青陆地 + 暖色点亮
// + 琥珀光点），展开/缩回时视觉不断裂。

import 'package:flutter/material.dart';

import '../theme/template_style.dart';

/// 球面固定夜灯配色（门面质感优先，不随主题变化）。
abstract final class TravelNightPalette {
  /// 页面夜空底（球面层全屏背景渐变两端）。
  static const Color backdropTop = Color(0xFF0A1626);
  static const Color backdropBottom = Color(0xFF050B16);

  /// 海洋：受光面 → 中段 → 背光深处。
  static const Color oceanLight = Color(0xFF2E5F86);
  static const Color ocean = Color(0xFF173D5E);
  static const Color oceanDeep = Color(0xFF0A1E36);

  /// 未点亮陆地两档（相邻省份交替，形成微光分层而非一整片填色）。
  static const Color landUnlitA = Color(0xFF2C5A66);
  static const Color landUnlitB = Color(0xFF234A5C);

  /// 已点亮省份暖色渐变（受光 → 主体 → 深处）。
  static const Color landLitLight = Color(0xFFF6C177);
  static const Color landLit = Color(0xFFE8935A);
  static const Color landLitDeep = Color(0xFFC96A3B);

  static const Color border = Color(0xFF9FD8E8);
  static const Color litBorder = Color(0xFFFFD9A0);
  static const Color graticule = Color(0xFFBFE3F2);
  static const Color glow = Color(0xFF4FA8D8);
  static const Color arc = Color(0xFFFFB86B);
  static const Color dot = Color(0xFFFFB86B);
  static const Color dotCore = Color(0xFFFFF3E0);
  static const Color rim = Color(0xFF7FC4E8);
  static const Color shadow = Color(0xFF02070F);
  static const Color highlight = Color(0xFFEAF6FF);
  static const Color leader = Color(0xFFBFE3F2);
  static const Color leaderSelected = Color(0xFFFFB86B);
  static const Color star = Color(0xFFDCEEFF);

  /// 气泡（深色玻璃胶囊）。
  static const Color bubbleBg = Color(0xE6122A42);
  static const Color bubbleBgSelected = Color(0xF23A2A1A);
  static const Color bubbleBorder = Color(0x66BFE3F2);
  static const Color bubbleText = Color(0xFFF2F8FF);
  static const Color bubbleShadow = Color(0x6602070F);
}

/// 平面层主题配色：模板 + 深浅色派生，与球面同色相关系。
class TravelFlatPalette {
  const TravelFlatPalette({
    required this.backdropTop,
    required this.backdropBottom,
    required this.landA,
    required this.landB,
    required this.landLitLight,
    required this.landLit,
    required this.landLitDeep,
    required this.border,
    required this.litBorder,
    required this.graticule,
    required this.label,
    required this.labelLit,
    required this.labelHalo,
    required this.arc,
    required this.dot,
    required this.dotCore,
    required this.panelBg,
    required this.panelText,
    required this.panelSubText,
    required this.panelBorder,
    required this.shadow,
  });

  factory TravelFlatPalette.of(ColorScheme cs, HomeTemplateStyle style) {
    final dark = cs.brightness == Brightness.dark;
    if (dark) {
      // 深色：向球面夜灯靠拢，模板色只做倾向（accent/hill 掺入）。
      final land = Color.lerp(const Color(0xFF1E4256), style.hill, 0.22)!;
      return TravelFlatPalette(
        backdropTop: Color.lerp(const Color(0xFF0C1C30), style.pageBg, 0.35)!,
        backdropBottom: Color.lerp(const Color(0xFF071222), style.pageBg, 0.25)!,
        landA: land,
        landB: Color.lerp(land, const Color(0xFF0A1E36), 0.38)!,
        landLitLight: Color.lerp(TravelNightPalette.landLitLight, style.sun, 0.25)!,
        landLit: Color.lerp(TravelNightPalette.landLit, style.hot, 0.2)!,
        landLitDeep: TravelNightPalette.landLitDeep,
        border: const Color(0xFF8FC8DE).withValues(alpha: 0.5),
        litBorder: TravelNightPalette.litBorder.withValues(alpha: 0.9),
        graticule: const Color(0xFFBFE3F2).withValues(alpha: 0.10),
        label: const Color(0xFFCFE6F2).withValues(alpha: 0.78),
        labelLit: const Color(0xFFFFF3E0),
        labelHalo: const Color(0xFF0A1E36).withValues(alpha: 0.75),
        arc: TravelNightPalette.arc,
        dot: TravelNightPalette.dot,
        dotCore: TravelNightPalette.dotCore,
        panelBg: const Color(0xE6122A42),
        panelText: const Color(0xFFF2F8FF),
        panelSubText: const Color(0xFFB9D2E4),
        panelBorder: const Color(0x40BFE3F2),
        shadow: cs.shadow,
      );
    }
    // 浅色：蓝青陆地 + 暖色点亮，与球面同族但明亮干净，不发灰不发黄。
    final land = Color.lerp(style.blue, style.cardBg, 0.50)!;
    return TravelFlatPalette(
      backdropTop: Color.lerp(style.pageBg, style.blue, 0.10)!,
      backdropBottom: Color.lerp(style.pageBg, style.blue, 0.22)!,
      landA: land,
      landB: Color.lerp(land, style.blue, 0.28)!,
      landLitLight: Color.lerp(style.sun, style.cardBg, 0.18)!,
      landLit: Color.lerp(style.hot, style.sun, 0.28)!,
      landLitDeep: style.hot,
      border: Color.lerp(style.blue, style.cardBg, 0.25)!.withValues(alpha: 0.75),
      litBorder: style.cardBg.withValues(alpha: 0.9),
      graticule: style.blue.withValues(alpha: 0.12),
      label: Color.lerp(style.ink, style.blue, 0.35)!.withValues(alpha: 0.72),
      labelLit: style.cardBg,
      labelHalo: style.cardBg.withValues(alpha: 0.8),
      arc: style.hot,
      dot: style.hot,
      dotCore: style.cardBg,
      panelBg: style.cardBg.withValues(alpha: 0.94),
      panelText: style.ink,
      panelSubText: style.subInk,
      panelBorder: style.hairline,
      shadow: cs.shadow,
    );
  }

  final Color backdropTop;
  final Color backdropBottom;
  final Color landA;
  final Color landB;
  final Color landLitLight;
  final Color landLit;
  final Color landLitDeep;
  final Color border;
  final Color litBorder;
  final Color graticule;
  final Color label;
  final Color labelLit;
  final Color labelHalo;
  final Color arc;
  final Color dot;
  final Color dotCore;
  final Color panelBg;
  final Color panelText;
  final Color panelSubText;
  final Color panelBorder;
  final Color shadow;

  @override
  bool operator ==(Object other) =>
      other is TravelFlatPalette &&
      other.backdropTop == backdropTop &&
      other.backdropBottom == backdropBottom &&
      other.landA == landA &&
      other.landB == landB &&
      other.landLitLight == landLitLight &&
      other.landLit == landLit &&
      other.landLitDeep == landLitDeep &&
      other.border == border &&
      other.litBorder == litBorder &&
      other.graticule == graticule &&
      other.label == label &&
      other.labelLit == labelLit &&
      other.labelHalo == labelHalo &&
      other.arc == arc &&
      other.dot == dot &&
      other.dotCore == dotCore &&
      other.panelBg == panelBg &&
      other.panelText == panelText &&
      other.panelSubText == panelSubText &&
      other.panelBorder == panelBorder &&
      other.shadow == shadow;

  @override
  int get hashCode => Object.hashAll(<Object?>[
        backdropTop,
        backdropBottom,
        landA,
        landB,
        landLitLight,
        landLit,
        landLitDeep,
        border,
        litBorder,
        graticule,
        label,
        labelLit,
        labelHalo,
        arc,
        dot,
        dotCore,
        panelBg,
        panelText,
        panelSubText,
        panelBorder,
        shadow,
      ]);
}
