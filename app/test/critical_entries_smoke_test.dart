import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/capture_health.dart';
import 'package:lifeos_app/theme/app_theme.dart';
import 'package:lifeos_app/theme/template_style.dart';
import 'package:lifeos_app/theme/tokens.dart';
import 'package:lifeos_app/utils/bill_pdf_parser.dart';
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

  test('微信 PDF 账单文本解析：支持日期时间换行拆分、支出/收入提取并转标准 CSV', () {
    const samplePdfText = '''
微信支付交易明细证明
交易时间段：2026-12-23 00:00:00 至 2026-12-24 23:59:59
4200002412202612240123456789
2026-12-24
08:15:22
商户消费 支出 零钱 18.50 瑞幸咖啡(高新店)
4200002412202612240987654321
2026-12-24 09:02:10 转账 收入 零钱 200.00 张三
第 1 页 / 共 1 页
''';
    final parsed = parseBillPdfText(samplePdfText);
    expect(parsed.rowCount, 2);
    expect(parsed.csv, contains('2026-12-24 08:15:22'));
    expect(parsed.csv, contains('18.50'));
    expect(parsed.csv, contains('瑞幸咖啡'));
    expect(parsed.csv, contains('200.00'));
    expect(parsed.csv, contains('收入'));
  });

  test('自动记账中断自检：过夜断连 9 小时生成未核对补录提醒', () {
    final start = DateTime(2026, 12, 23, 23, 30).millisecondsSinceEpoch;
    final end = DateTime(2026, 12, 24, 8, 30).millisecondsSinceEpoch;
    final h = CaptureHealth.fromNative({
      'notification_access': true,
      'battery_optimization_ignored': true,
      'outage_start_at': start,
      'outage_end_at': end,
      'outage_acked': false,
    });
    expect(h.hasUnackedOutage, isTrue);
    expect(h.outageSummaryText, contains('9.0 小时'));
  });
}
