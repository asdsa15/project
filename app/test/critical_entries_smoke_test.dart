import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/theme/tokens.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/widgets/travel_interactive_map.dart';

void main() {
  test('主题配色：跟随模板 vs 自定义强调色不再被模板覆盖', () {
    final tpl = HomeTemplateStyle.of(HomeTemplate.mountains, dark: false);
    final follow = buildLifeOsTheme(
      brightness: Brightness.light,
      seed: kSeedColorOf('blue'),
      template: tpl,
      followTemplateAccent: true,
    );
    final customAmber = buildLifeOsTheme(
      brightness: Brightness.light,
      seed: kSeedColorOf('amber'),
      template: tpl,
      followTemplateAccent: false,
    );
    expect(follow.colorScheme.primary, tpl.accent);
    expect(customAmber.colorScheme.primary, kSeedColorOf('amber'));
    expect(customAmber.colorScheme.primary, isNot(tpl.accent));
  });

  test('地图单引擎：高德矢量/卫星 MapLibre JSON Style 合法且高德图层保持 GCJ-02 纠偏', () {
    final vec = jsonDecode(buildAmapMapLibreStyleJson(TravelMapStyle.light))
        as Map<String, dynamic>;
    final sat = jsonDecode(buildAmapMapLibreStyleJson(TravelMapStyle.satellite))
        as Map<String, dynamic>;
    expect(vec['version'], 8);
    expect(sat['version'], 8);
    final wgs = travelLayerCoord(TravelMapStyle.street, 30.6586, 104.0648);
    final gcj = travelLayerCoord(TravelMapStyle.light, 30.6586, 104.0648);
    expect(wgs.$1, closeTo(30.6586, 1e-6));
    expect((gcj.$1 - 30.6586).abs() + (gcj.$2 - 104.0648).abs(), greaterThan(0.001));
  });
}
