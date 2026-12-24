// 平面足迹图省名分级避让 + 配色定版（2026-12-24 重做）单测。
import 'dart:ui' show Offset, Rect;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/utils/home_template_prefs.dart';
import 'package:lifeos_app/utils/travel_flat_labels.dart';
import 'package:lifeos_app/widgets/travel_visual_palette.dart';

void main() {
  group('省名分级显隐', () {
    test('大省常显，中省放大一档，小省放大两档', () {
      expect(provinceLabelTierVisible('新疆', 1.0, lit: false), isTrue);
      expect(provinceLabelTierVisible('四川', 1.0, lit: false), isTrue);
      expect(provinceLabelTierVisible('江苏', 1.0, lit: false), isFalse);
      expect(provinceLabelTierVisible('江苏', 1.4, lit: false), isTrue);
      expect(provinceLabelTierVisible('北京', 1.4, lit: false), isFalse);
      expect(provinceLabelTierVisible('北京', 2.2, lit: false), isTrue);
      expect(provinceLabelTierVisible('上海', 2.2, lit: false), isTrue);
    });

    test('已点亮省份提前一档出现', () {
      expect(provinceLabelTierVisible('江苏', 1.0, lit: true), isTrue);
      expect(provinceLabelTierVisible('北京', 1.4, lit: true), isTrue);
      expect(provinceLabelTierVisible('北京', 1.0, lit: true), isFalse);
    });
  });

  group('贪心碰撞避让', () {
    // 京津冀 + 长三角密集区模拟（画布坐标近似真实相对位置）。
    List<FlatLabelCandidate> dense({Set<String> lit = const <String>{}}) {
      const spots = <String, Offset>{
        '北京': Offset(300, 150),
        '天津': Offset(312, 158),
        '河北': Offset(292, 166),
        '山东': Offset(322, 186),
        '江苏': Offset(330, 226),
        '上海': Offset(344, 238),
        '浙江': Offset(336, 254),
        '安徽': Offset(312, 238),
        '河南': Offset(282, 212),
        '山西': Offset(272, 176),
      };
      return <FlatLabelCandidate>[
        for (final e in spots.entries)
          FlatLabelCandidate(
            shortName: e.key,
            center: e.value + (kProvinceLabelOffset[e.key] ?? Offset.zero),
            lit: lit.contains(e.key),
          ),
      ];
    }

    void expectNoOverlap(
      List<FlatLabelCandidate> candidates,
      Set<String> visible,
      double scale,
    ) {
      final rects = <String, Rect>{};
      for (final c in candidates) {
        if (!visible.contains(c.shortName)) continue;
        final w = c.shortName.runes.length * 10.0 + 4;
        rects[c.shortName] = Rect.fromCenter(
          center: Offset(c.center.dx * scale, c.center.dy * scale),
          width: w,
          height: 10 * 1.15 + 4,
        );
      }
      final entries = rects.entries.toList();
      for (var i = 0; i < entries.length; i++) {
        for (var j = i + 1; j < entries.length; j++) {
          expect(
            entries[i].value.overlaps(entries[j].value),
            isFalse,
            reason: '${entries[i].key} 与 ${entries[j].key} 在 scale=$scale 重叠',
          );
        }
      }
    }

    test('全国视图（scale=1）密集区不重叠，小省不出现', () {
      final candidates = dense();
      final visible = declutterProvinceLabels(candidates, scale: 1.0);
      expectNoOverlap(candidates, visible, 1.0);
      expect(visible, isNot(contains('北京')));
      expect(visible, isNot(contains('上海')));
      expect(visible.length, greaterThanOrEqualTo(3));
      expect(
        visible.any((n) => const {'河北', '山西', '山东', '河南'}.contains(n)),
        isTrue,
      );
    });

    test('放大后（scale=2.5）小省出现且仍不重叠', () {
      final candidates = dense();
      final visible = declutterProvinceLabels(candidates, scale: 2.5);
      expectNoOverlap(candidates, visible, 2.5);
      expect(visible, contains('北京'));
      expect(visible.length, greaterThan(5));
    });

    test('已点亮省份优先保留', () {
      final candidates = dense(lit: <String>{'江苏'});
      final visible = declutterProvinceLabels(candidates, scale: 1.0);
      expect(visible, contains('江苏'));
      expectNoOverlap(candidates, visible, 1.0);
    });
  });

  group('配色定版', () {
    test('球面固定夜灯：深蓝海洋 + 暖色点亮，与主题无关', () {
      expect(TravelNightPalette.ocean.computeLuminance(), lessThan(0.08));
      expect(TravelNightPalette.landLit.computeLuminance(), greaterThan(0.25));
      expect(TravelNightPalette.backdropBottom.computeLuminance(), lessThan(0.02));
    });

    test('平面层三模板 × 深浅色均可派生且深浅有别', () {
      for (final template in HomeTemplate.values) {
        final light = TravelFlatPalette.of(
          const ColorScheme.light(),
          HomeTemplateStyle.of(template, dark: false),
        );
        final dark = TravelFlatPalette.of(
          const ColorScheme.dark(),
          HomeTemplateStyle.of(template, dark: true),
        );
        expect(light.backdropTop, isNot(dark.backdropTop));
        expect(
          light.backdropTop.computeLuminance(),
          greaterThan(dark.backdropTop.computeLuminance()),
        );
        // 点亮色两档都是暖色（红通道高于蓝通道）。
        expect(light.landLit.r, greaterThan(light.landLit.b));
        expect(dark.landLit.r, greaterThan(dark.landLit.b));
      }
    });
  });
}
