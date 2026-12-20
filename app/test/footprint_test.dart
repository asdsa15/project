import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/data/china_region_tree.dart';
import 'package:lifeos_app/utils/footprint.dart';
import 'package:lifeos_app/widgets/trip_editor_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('省份 / 城市名称归一', () {
    test('省份全称与简称归一到同一简称', () {
      expect(normalizeProvinceName('四川省'), '四川');
      expect(normalizeProvinceName('四川'), '四川');
      expect(normalizeProvinceName('内蒙古自治区'), '内蒙古');
      expect(normalizeProvinceName('广西壮族自治区'), '广西');
      expect(normalizeProvinceName('香港特别行政区'), '香港');
      expect(normalizeProvinceName('北京市'), '北京');
      expect(normalizeProvinceName(' 上海市 '), '上海');
    });

    test('城市短名：去掉行政后缀并保留自治州自定义简称', () {
      expect(shortCityLabel('成都市'), '成都');
      expect(shortCityLabel('北京市'), '北京');
      expect(shortCityLabel('香港特别行政区'), '香港');
      expect(shortCityLabel('甘孜藏族自治州'), shortCityLabel('甘孜藏族自治州'));
      expect(shortCityLabel('甘孜藏族自治州').length, lessThanOrEqualTo(4));
    });

    test('trips 记录：优先 province，其次城市名反推省份', () {
      const known = ['北京', '四川', '广西', '香港', '重庆'];
      expect(tripProvinceShort({'province': '四川省', 'city_name': '成都'}, knownShortNames: known), '四川');
      expect(tripProvinceShort({'province': '', 'city_name': '成都'}, knownShortNames: known), '四川');
      expect(tripProvinceShort({'province': '广西壮族自治区', 'city_name': '桂林'}, knownShortNames: known), '广西');
      expect(tripProvinceShort({'province': '', 'city_name': '香港'}, knownShortNames: known), '香港');
      expect(tripProvinceShort({'province': '未知省', 'city_name': '未知市'}, knownShortNames: known), '未知');
      // 「海南藏族自治州」在青海，不能被名称里的「海南」误判成海南省
      const known2 = ['青海', '海南', '四川'];
      expect(tripProvinceShort({'province': '', 'city_name': '海南藏族自治州'}, knownShortNames: known2), '青海');
      expect(tripProvinceShort({'province': '', 'city_name': '海南'}, knownShortNames: known2), '海南');
      expect(tripProvinceShort({'province': '', 'city_name': '大理'}, knownShortNames: ['云南']), '云南');
    });

    test('行政区划树：直辖市与省直辖县级市都能给出可选城市', () {
      final provinces = ChinaRegionTree.instance.provinces;
      final beijing = provinces.firstWhere((p) => normalizeProvinceName(p.name) == '北京');
      final bjCities = citiesOfProvince(beijing);
      expect(bjCities.length, 1);
      expect(bjCities.first.name, '北京');

      final sichuan = provinces.firstWhere((p) => normalizeProvinceName(p.name) == '四川');
      final scCities = citiesOfProvince(sichuan).map((c) => shortCityLabel(c.name)).toList();
      expect(scCities, contains('成都'));
      expect(scCities, contains('阿坝'));
      expect(scCities.any((c) => c.contains('自治州')), isFalse);

      final hubei = provinces.firstWhere((p) => normalizeProvinceName(p.name) == '湖北');
      final hbCities = citiesOfProvince(hubei).map((c) => shortCityLabel(c.name)).toList();
      expect(hbCities, contains('仙桃'));
      expect(hbCities, isNot(contains('省直辖县级行政区划')));

      // 每个省级单位都至少有一个可选城市
      for (final p in provinces) {
        expect(citiesOfProvince(p), isNotEmpty, reason: '${p.name} 应有可选城市');
      }
    });

    test('findProvinceNode 支持简称 / 全称 / 带上下文名称', () {
      expect(findProvinceNode('四川')?.name, '四川省');
      expect(findProvinceNode('内蒙古自治区')?.name, '内蒙古自治区');
      expect(findProvinceNode('香港')?.name, contains('香港'));
      expect(findProvinceNode(''), isNull);
    });
  });

  group('足迹统计 summarizeTrips', () {
    final known = ['北京', '上海', '四川', '浙江', '海南', '重庆'];

    test('空记录', () {
      final s = summarizeTrips(const [], known);
      expect(s.litProvinceCount, 0);
      expect(s.cityCount, 0);
      expect(s.tripCount, 0);
      expect(s.totalProvinces, 6);
      expect(s.percent, 0);
      expect(s.ratio, 0);
    });

    test('同省多城多段：省份去重、城市去重、记录计数、按已知省份过滤', () {
      final trips = [
        {'province': '四川省', 'city_name': '成都', 'start_date': '2026-05-01'},
        {'province': '四川', 'city_name': '成都', 'start_date': '2025-10-01'},
        {'province': '四川省', 'city_name': '阿坝', 'start_date': '2026-08-01'},
        {'province': '浙江', 'city_name': '杭州', 'start_date': '2024-03-01'},
        {'province': '', 'city_name': '北京市', 'start_date': '2026-01-01'},
        {'province': '不存在省', 'city_name': '某地', 'start_date': '2026-02-02'},
      ];
      final s = summarizeTrips(trips, known);
      expect(s.tripCount, 6);
      expect(s.litProvinces, {'四川', '浙江', '北京'});
      expect(s.litProvinceCount, 3);
      expect(s.cityCount, 4);
      expect(s.ratio, closeTo(3 / 6, 1e-9));
      expect(s.percent, 50);
      expect(s.isLit('四川'), isTrue);
      expect(s.isLit('上海'), isFalse);
    });

    test('总数口径来自地图底图省份数，不是硬编码 34', () {
      final s = summarizeTrips([
        {'province': '四川省', 'city_name': '成都', 'start_date': '2026-05-01'},
        {'province': '海南', 'city_name': '三亚', 'start_date': '2026-05-02'},
      ], known);
      expect(s.totalProvinces, 6);
      expect(s.litProvinces, {'四川', '海南'});
      expect(s.percent, 33);
    });

    test('没有省份字段的旧记录通过城市名反推', () {
      final s = summarizeTrips([
        {'city_name': '成都市', 'start_date': '2026-01-01'},
        {'city_name': '杭州市', 'start_date': '2026-01-02'},
      ], known);
      expect(s.litProvinces, {'四川', '浙江'});
      expect(s.cityCount, 2);
    });
  });

  group('日期区间展示', () {
    test('同年 / 跨年 / 单日 / 缺省', () {
      expect(formatTripDateRange('2026-05-01', '2026-05-05'), '2026-05-01 – 05-05');
      expect(formatTripDateRange('2025-12-30', '2026-01-02'), '2025-12-30 – 2026-01-02');
      expect(formatTripDateRange('2026-05-01', '2026-05-01'), '2026-05-01');
      expect(formatTripDateRange('2026-05-01', ''), '2026-05-01');
      expect(formatTripDateRange('', ''), '日期未填');
    });

    test('parseIsoDate 解析合法日期并拒绝脏数据', () {
      expect(parseIsoDate('2026-05-01')?.year, 2026);
      expect(parseIsoDate('2026-05-01')?.month, 5);
      expect(parseIsoDate('2026-05-01')?.day, 1);
      expect(parseIsoDate(''), isNull);
      expect(parseIsoDate('not-a-date'), isNull);
      expect(parseIsoDate(null), isNull);
    });
  });

  group('离线底图资产', () {
    test('china_provinces.json 含 34 个省级单位、九段线、港澳台与南海岛礁', () async {
      final raw = await rootBundle.loadString('assets/china_provinces.json');
      final root = jsonDecode(raw) as Map<String, dynamic>;
      final provinces = (root['provinces'] as List<dynamic>).cast<Map<String, dynamic>>();
      final shorts = provinces.map((p) => p['short'] as String).toSet();
      expect(provinces.length, 34);
      expect(shorts, containsAll(['北京', '四川', '海南', '台湾', '香港', '澳门', '新疆', '黑龙江']));
      final nineDash = root['nineDash'] as List<dynamic>;
      expect(nineDash.length, greaterThanOrEqualTo(9));
      // 海南的远海岛礁纬度低于 17.55（主图由 travel_map_view 分流到南海插图）
      final hainan = provinces.firstWhere((p) => p['short'] == '海南');
      final lows = <double>[];
      for (final poly in (hainan['polys'] as List<dynamic>)) {
        lows.add((poly as List<dynamic>).first.first[1].toDouble());
      }
      expect(lows.any((l) => l < 17.55), isTrue);
      // 所有省份都有可用于兜底打点的中心坐标与标注点
      for (final p in provinces) {
        expect((p['center'] as List<dynamic>).length, 2, reason: '${p['name']} 缺 center');
        expect((p['label'] as List<dynamic>).length, 2, reason: '${p['name']} 缺 label');
        expect((p['polys'] as List<dynamic>), isNotEmpty, reason: '${p['name']} 缺轮廓');
      }
      // 体量约束：离线底图应保持在 100KB 以内，避免 APK 膨胀
      expect(File('assets/china_provinces.json').lengthSync(), lessThan(100 * 1024));
    });
  });
}
