import 'package:flutter/material.dart';

import '../utils/home_template_prefs.dart';

/// 每套模板的独立底色、页头色、文字色、山景/落日与强调色（深浅色自适应，对齐 2026-12-22 完整版全页面设计）。
class HomeTemplateStyle {
  const HomeTemplateStyle({
    required this.pageBg,
    required this.heroTop,
    required this.cardBg,
    required this.ink,
    required this.subInk,
    required this.accent,
    required this.accentSoft,
    required this.hairline,
    required this.barBg,
    required this.hill,
    required this.sun,
    required this.hot,
    required this.hotSoft,
    required this.blue,
    required this.lilac,
  });

  final Color pageBg;
  final Color heroTop;
  final Color cardBg;
  final Color ink;
  final Color subInk;
  final Color accent;
  final Color accentSoft;
  final Color hairline;
  final Color barBg;
  final Color hill;
  final Color sun;
  final Color hot;
  final Color hotSoft;
  final Color blue;
  final Color lilac;

  static HomeTemplateStyle of(HomeTemplate template, {required bool dark}) {
    if (dark) {
      return switch (template) {
        HomeTemplate.mountains => const HomeTemplateStyle(
          pageBg: Color(0xFF141D20),
          heroTop: Color(0xFF284247),
          cardBg: Color(0xFF202C30),
          ink: Color(0xFFEEF3EE),
          subInk: Color(0xFFAFBEBC),
          accent: Color(0xFF84D6BF),
          accentSoft: Color(0xFF253F3C),
          hairline: Color(0x21FFFFFF),
          barBg: Color(0xFF202C30),
          hill: Color(0xFF4F8E87),
          sun: Color(0xFFF8DCAB),
          hot: Color(0xFFFFB08B),
          hotSoft: Color(0xFF45342E),
          blue: Color(0xFF94C6EE),
          lilac: Color(0xFFCAB7FF),
        ),
        HomeTemplate.timeline => const HomeTemplateStyle(
          pageBg: Color(0xFF221E1B),
          heroTop: Color(0xFF513828),
          cardBg: Color(0xFF302A25),
          ink: Color(0xFFEEF3EE),
          subInk: Color(0xFFAFBEBC),
          accent: Color(0xFFF0B391),
          accentSoft: Color(0xFF45352D),
          hairline: Color(0x21FFFFFF),
          barBg: Color(0xFF302A25),
          hill: Color(0xFFB37955),
          sun: Color(0xFFF8DCAB),
          hot: Color(0xFFFFB08B),
          hotSoft: Color(0xFF45342E),
          blue: Color(0xFF94C6EE),
          lilac: Color(0xFFCAB7FF),
        ),
        HomeTemplate.leisure => const HomeTemplateStyle(
          pageBg: Color(0xFF191824),
          heroTop: Color(0xFF343156),
          cardBg: Color(0xFF272638),
          ink: Color(0xFFEEF3EE),
          subInk: Color(0xFFAFBEBC),
          accent: Color(0xFFC6B9FF),
          accentSoft: Color(0xFF383352),
          hairline: Color(0x21FFFFFF),
          barBg: Color(0xFF272638),
          hill: Color(0xFF756DA0),
          sun: Color(0xFFFCE7C8),
          hot: Color(0xFFFFB08B),
          hotSoft: Color(0xFF45342E),
          blue: Color(0xFF94C6EE),
          lilac: Color(0xFFCAB7FF),
        ),
      };
    }

    return switch (template) {
      HomeTemplate.mountains => const HomeTemplateStyle(
        pageBg: Color(0xFFF6F7F3),
        heroTop: Color(0xFFC6E4DA),
        cardBg: Color(0xFFFFFFFF),
        ink: Color(0xFF203431),
        subInk: Color(0xFF62736E),
        accent: Color(0xFF176355),
        accentSoft: Color(0xFFE1EFE7),
        hairline: Color(0x3084968E),
        barBg: Color(0xFFFFFFFF),
        hill: Color(0xFF548C81),
        sun: Color(0xFFEDB076),
        hot: Color(0xFFBD522F),
        hotSoft: Color(0xFFFBE9DC),
        blue: Color(0xFF406994),
        lilac: Color(0xFF79629D),
      ),
      HomeTemplate.timeline => const HomeTemplateStyle(
        pageBg: Color(0xFFFCF6EC),
        heroTop: Color(0xFFF2D6B6),
        cardBg: Color(0xFFFFFDF8),
        ink: Color(0xFF392E28),
        subInk: Color(0xFF7C6B5B),
        accent: Color(0xFF994A31),
        accentSoft: Color(0xFFF6E5D6),
        hairline: Color(0x3084968E),
        barBg: Color(0xFFFFFDF8),
        hill: Color(0xFFB18060),
        sun: Color(0xFFEDB076),
        hot: Color(0xFFBD522F),
        hotSoft: Color(0xFFFBE9DC),
        blue: Color(0xFF406994),
        lilac: Color(0xFF79629D),
      ),
      HomeTemplate.leisure => const HomeTemplateStyle(
        pageBg: Color(0xFFF6F5FC),
        heroTop: Color(0xFFDED9F7),
        cardBg: Color(0xFFFFFFFF),
        ink: Color(0xFF272541),
        subInk: Color(0xFF6C6786),
        accent: Color(0xFF584CA0),
        accentSoft: Color(0xFFECE8FA),
        hairline: Color(0x3084968E),
        barBg: Color(0xFFFFFFFF),
        hill: Color(0xFF8073A8),
        sun: Color(0xFFFCE7C8),
        hot: Color(0xFFBD522F),
        hotSoft: Color(0xFFFBE9DC),
        blue: Color(0xFF406994),
        lilac: Color(0xFF79629D),
      ),
    };
  }
}
