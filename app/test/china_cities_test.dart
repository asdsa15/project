import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/china_cities.dart';
import 'package:lifeos_app/utils/footprint.dart';

/// 离线城市表（app/lib/utils/china_cities.dart）的完整性 / 准确性 / 匹配逻辑测试。
void main() {
  group('离线城市数据完整性', () {
    test('覆盖 34 个省级单位，每个省级单位至少 1 座城市且都有中心/省会城市', () {
      expect(kChinaCitiesByProvince.length, 34);
      for (final entry in kChinaCitiesByProvince.entries) {
        expect(entry.value, isNotEmpty, reason: '${entry.key} 没有城市');
        // 省级单位简称应与 footprint 的归一化口径一致
        expect(normalizeProvinceName(entry.key), entry.key, reason: '${entry.key} 不是规范简称');
        final hasCenter = entry.value.any((c) => c.capital);
        expect(hasCenter, isTrue, reason: '${entry.key} 缺少省会/中心城市');
      }
      // 省份简称集合应覆盖地图底图的 34 个省级单位（含港澳台）
      for (final p in ['北京', '天津', '上海', '重庆', '河北', '山西', '辽宁', '吉林', '黑龙江', '江苏', '浙江', '安徽', '福建', '江西', '山东', '河南', '湖北', '湖南', '广东', '海南', '四川', '贵州', '云南', '陕西', '甘肃', '青海', '内蒙古', '广西', '西藏', '宁夏', '新疆', '香港', '澳门', '台湾']) {
        expect(kChinaCitiesByProvince.containsKey(p), isTrue, reason: '缺少 $p');
      }
    });

    test('城市总量 >= 400，同省城市名不重复，经纬度落在中国范围且不重复堆叠', () {
      expect(allChinaCities.length, greaterThanOrEqualTo(400));
      final seen = <String>{};
      for (final item in allChinaCities) {
        final c = item.city;
        expect(c.name.trim(), isNotEmpty);
        expect(seen.add('${item.province}|${c.name}'), isTrue, reason: '${item.province}/${c.name} 重复');
        expect(c.lat, inInclusiveRange(3.0, 54.0), reason: '${c.name} 纬度异常 ${c.lat}');
        expect(c.lng, inInclusiveRange(73.0, 136.0), reason: '${c.name} 经度异常 ${c.lng}');
      }
      // 同省城市不能出现同名重复
      for (final entry in kChinaCitiesByProvince.entries) {
        final names = entry.value.map((c) => c.name).toList();
        expect(names.toSet().length, names.length, reason: '${entry.key} 有重复城市名');
      }
    });

    test('省会城市坐标大致准确（与常识偏差 < 0.5°）', () {
      // 抽样：省会 / 直辖市 / 特区中心
      final samples = <String, (double, double)>{
        '北京': (39.90, 116.40),
        '上海': (31.23, 121.47),
        '广州': (23.13, 113.26),
        '成都': (30.66, 104.06),
        '杭州': (30.25, 120.16),
        '西安': (34.34, 108.94),
        '哈尔滨': (45.80, 126.53),
        '乌鲁木齐': (43.83, 87.62),
        '拉萨': (29.65, 91.13),
        '昆明': (25.04, 102.71),
        '香港': (22.32, 114.17),
        '台北': (25.03, 121.56),
      };
      for (final entry in samples.entries) {
        final hit = findChinaCity(entry.key);
        expect(hit, isNotNull, reason: '找不到 ${entry.key}');
        expect(hit!.city.capital, isTrue, reason: '${entry.key} 应标记为省会/中心城市');
        expect((hit.city.lat - entry.value.$1).abs(), lessThan(0.5), reason: '${entry.key} 纬度偏差大');
        expect((hit.city.lng - entry.value.$2).abs(), lessThan(0.5), reason: '${entry.key} 经度偏差大');
      }
    });
  });

  group('城市匹配与反查', () {
    test('小城市 / 县城 / 景区按名匹配', () {
      expect(findChinaCity('成都')?.province, '四川');
      expect(findChinaCity('成都市')?.city.name, '成都');
      expect(findChinaCity('成都市武侯区')?.city.name, '成都');
      expect(findChinaCity('延庆')?.province, '北京');
      expect(findChinaCity('婺源')?.province, '江西');
      expect(findChinaCity('阳朔')?.province, '广西');
      expect(findChinaCity('敦煌')?.province, '甘肃');
      expect(findChinaCity('香格里拉')?.province, '云南');
      expect(findChinaCity('九寨沟')?.province, '四川');
      expect(findChinaCity('凤凰')?.province, '湖南');
      expect(findChinaCity('喀什')?.province, '新疆');
      expect(findChinaCity('  '), isNull);
      expect(findChinaCity('不存在的城市'), isNull);
      // 指定省份优先（同名城市）
      expect(findCityInProvince('四川省', '成都')?.name, '成都');
      expect(findCityInProvince('四川', '成都市')?.name, '成都');
      expect(findCityInProvince('浙江', '成都'), isNull);
      expect(chinaCitiesForProvince('四川省').length, kChinaCitiesByProvince['四川']!.length);
      expect(chinaCitiesForProvince('火星'), isEmpty);
    });

    test('城市短名与最近城市（GPS / 地图选点兜底）', () {
      expect(cityStem('成都市'), '成都');
      expect(cityStem('凤凰县'), '凤凰');
      expect(cityStem('恩施土家族苗族自治州'), '恩施土家族苗族');
      expect(nearestChinaCity(30.67, 104.07)?.city.name, '成都');
      expect(nearestChinaCity(30.25, 120.16)?.city.name, '杭州');
      // 偏远地区 45km 内无内置城市时返回 null，交给逆地理编码结果
      expect(nearestChinaCity(35.0, 90.0, maxKm: 45), isNull);
    });

    test('本地搜索：精确/前缀优先、热门优先、limit 生效', () {
      final r1 = searchLocalChinaCities('成都');
      expect(r1.first.city.name, '成都');
      final r2 = searchLocalChinaCities('成', limit: 3);
      expect(r2.length, lessThanOrEqualTo(3));
      expect(r2.any((e) => e.city.name == '成都'), isTrue);
      final r3 = searchLocalChinaCities('云南', limit: 8);
      expect(r3, isNotEmpty);
      expect(r3.every((e) => e.province == '云南'), isTrue);
      expect(searchLocalChinaCities(''), isEmpty);
      expect(searchLocalChinaCities('   '), isEmpty);
    });

    test('城市点 / 标签按缩放级别渐进露出', () {
      const plain = CityInfo('某县级市', 30, 110);
      const hot = CityInfo('丽江', 26.85, 100.22, hot: true);
      const capital = CityInfo('成都', 30.66, 104.06, capital: true);
      // 点：点亮城市始终可见；省会在 1.0 就可见；热门 1.5；普通 2.2
      expect(cityDotVisibleAt(plain, 1.0, lit: true), isTrue);
      expect(cityDotVisibleAt(capital, 1.0, lit: false), isTrue);
      expect(cityDotVisibleAt(hot, 1.2, lit: false), isFalse);
      expect(cityDotVisibleAt(hot, 1.5, lit: false), isTrue);
      expect(cityDotVisibleAt(plain, 2.0, lit: false), isFalse);
      expect(cityDotVisibleAt(plain, 2.2, lit: false), isTrue);
      // 标签：点亮 1.55；省会 1.7；热门 2.2；普通 2.9
      expect(cityLabelVisibleAt(plain, 1.5, lit: true), isFalse);
      expect(cityLabelVisibleAt(plain, 1.55, lit: true), isTrue);
      expect(cityLabelVisibleAt(capital, 1.6, lit: false), isFalse);
      expect(cityLabelVisibleAt(capital, 1.7, lit: false), isTrue);
      expect(cityLabelVisibleAt(hot, 2.2, lit: false), isTrue);
      expect(cityLabelVisibleAt(plain, 2.89, lit: false), isFalse);
      expect(cityLabelVisibleAt(plain, 2.9, lit: false), isTrue);
    });
  });
}
