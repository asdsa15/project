import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/location_service.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/widgets/region_picker_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 定位能力的纯逻辑测试（不依赖 MethodChannel 实测）：GeoFix 解析、错误文案、
/// RegionOption 的 lat/lng 字段与持久化、天气缓存 key 的坐标隔离。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GeoFix.fromMap', () {
    test('解析原生返回的 {lat, lng, label, accuracy}', () {
      final fix = GeoFix.fromMap({
        'lat': 30.300412,
        'lng': 104.548123,
        'label': '简阳市',
        'accuracy': 12.5,
      });
      expect(fix.latitude, 30.300412);
      expect(fix.longitude, 104.548123);
      expect(fix.label, '简阳市');
      expect(fix.accuracy, 12.5);
    });

    test('整数坐标转 double；label 为空回退「当前位置」；accuracy 缺失为 null', () {
      final fix = GeoFix.fromMap({'lat': 30, 'lng': 104, 'label': '  ', 'accuracy': null});
      expect(fix.latitude, isA<double>());
      expect(fix.latitude, 30.0);
      expect(fix.longitude, 104.0);
      expect(fix.label, '当前位置');
      expect(fix.accuracy, isNull);
    });

    test('字符串数字也能解析；负数 accuracy 视为无效', () {
      final fix = GeoFix.fromMap({'lat': '30.5', 'lng': '104.5', 'label': '成都市', 'accuracy': -1});
      expect(fix.latitude, 30.5);
      expect(fix.longitude, 104.5);
      expect(fix.label, '成都市');
      expect(fix.accuracy, isNull);
    });

    test('坐标缺失或越界抛 LocationException', () {
      for (final raw in <Map<String, dynamic>>[
        {'lat': 30.1},
        {'lat': 91.0, 'lng': 104.0, 'label': 'x'},
        {'lat': 30.0, 'lng': -181.0, 'label': 'x'},
        {'lat': 'abc', 'lng': 'def', 'label': 'x'},
      ]) {
        expect(
          () => GeoFix.fromMap(raw),
          throwsA(isA<LocationException>().having((e) => e.code, 'code', 'unavailable')),
          reason: 'raw=$raw',
        );
      }
    });
  });

  group('LocationException.userMessage', () {
    test('permission_denied 提示去系统设置开启定位权限', () {
      const e = LocationException(code: 'permission_denied', message: '未授予定位权限');
      expect(e.userMessage, contains('没有定位权限'));
      expect(e.userMessage, contains('去系统设置开启定位权限'));
    });

    test('location_disabled / unavailable / unsupported 有可读中文提示', () {
      expect(const LocationException(code: 'location_disabled').userMessage, contains('系统定位已关闭'));
      expect(const LocationException(code: 'unavailable').userMessage, contains('当前位置暂时拿不到'));
      expect(const LocationException(code: 'unsupported').userMessage, contains('不支持实时定位'));
      expect(const LocationException(code: 'cancelled').userMessage, contains('重试'));
    });

    test('未知错误码回退原生 message，空 message 用通用文案', () {
      expect(const LocationException(code: 'weird', message: '厂商定制错误').userMessage, '厂商定制错误');
      expect(const LocationException(code: 'weird').userMessage, '定位失败，请稍后重试');
    });
  });

  group('RegionOption lat/lng', () {
    test('旧常量的 lat/lng 默认 null，不影响现有地区', () {
      expect(kChinaRegions.length, 23);
      for (final r in kChinaRegions) {
        expect(r.lat, isNull);
        expect(r.lng, isNull);
        expect(r.hasGeo, isFalse);
      }
    });

    test('携带坐标构造「当前位置」地区', () {
      const gps = RegionOption(
        label: '简阳市',
        cityQuery: '',
        province: '',
        lat: 30.3004,
        lng: 104.5481,
      );
      expect(gps.hasGeo, isTrue);
      expect(gps.cityQuery, isEmpty);
      expect(gps.province, isEmpty);
      expect(gps.lat, 30.3004);
      expect(gps.lng, 104.5481);
    });

    test('带坐标的定位地区不会被 normalizeRegionOption 折叠成同名行政区（坐标保留）', () {
      const gps = RegionOption(
        label: '北京市',
        cityQuery: '',
        province: '',
        lat: 39.9042,
        lng: 116.4074,
      );
      final normalized = normalizeRegionOption(gps);
      expect(normalized.hasGeo, isTrue);
      expect(normalized.lat, 39.9042);
      expect(normalized.lng, 116.4074);
      expect(normalized.label, '北京市');
    });
  });

  group('WeatherService.cacheKeyFor / isValidGeo', () {
    test('无坐标沿用旧 key 格式（与旧版本缓存兼容）', () {
      expect(
        WeatherService.cacheKeyFor(query: 'Chengdu', label: '成都（四川）', region: '四川'),
        'Chengdu|成都（四川）|四川',
      );
      expect(
        WeatherService.cacheKeyFor(query: '', label: '简阳市', region: ''),
        '|简阳市|',
      );
    });

    test('有合法坐标时 key 走 gps 前缀并纳入坐标，与同名城市隔离', () {
      final gps = WeatherService.cacheKeyFor(
        query: '',
        label: '简阳市',
        region: '',
        lat: 30.300412,
        lng: 104.548123,
      );
      expect(gps, 'gps:30.300,104.548|简阳市|');
      final manual = WeatherService.cacheKeyFor(query: '', label: '简阳市', region: '', lat: null, lng: null);
      expect(manual, '|简阳市|');
      expect(gps, isNot(manual));
      // 经纬度抖动到同一千分之一度以内 → 命中同一缓存
      final jitter = WeatherService.cacheKeyFor(
        query: '',
        label: '简阳市',
        region: '',
        lat: 30.30044,
        lng: 104.54809,
      );
      expect(jitter, gps);
    });

    test('坐标不完整或越界时按旧 key 处理', () {
      expect(WeatherService.cacheKeyFor(query: 'Chengdu', label: '成都', lat: 30.5), 'Chengdu|成都|');
      expect(
        WeatherService.cacheKeyFor(query: 'Chengdu', label: '成都', lat: 95.0, lng: 104.0),
        'Chengdu|成都|',
      );
      expect(
        WeatherService.cacheKeyFor(query: 'Chengdu', label: '成都', lat: 30.5, lng: 181.0),
        'Chengdu|成都|',
      );
      expect(WeatherService.cacheKeyFor(query: 'x', label: 'y', lat: double.nan, lng: 104.0), 'x|y|');
    });

    test('isValidGeo 合法范围', () {
      expect(WeatherService.isValidGeo(30.5, 104.5), isTrue);
      expect(WeatherService.isValidGeo(-90, 180), isTrue);
      expect(WeatherService.isValidGeo(null, 104.5), isFalse);
      expect(WeatherService.isValidGeo(30.5, null), isFalse);
      expect(WeatherService.isValidGeo(90.0001, 104.5), isFalse);
      expect(WeatherService.isValidGeo(30.5, double.infinity), isFalse);
    });
  });

  group('AppState 定位坐标持久化（SharedPreferences mock）', () {
    const gps = RegionOption(
      label: '简阳市',
      cityQuery: '',
      province: '',
      district: '',
      lat: 30.3004,
      lng: 104.5481,
    );

    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('selectRegion 写入 region_lat/region_lng，init 重启后恢复带坐标的当前位置', () async {
      final s = AppState();
      await s.selectRegion(gps, refreshBriefing: false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('region_lat'), 30.3004);
      expect(prefs.getDouble('region_lng'), 104.5481);
      expect(prefs.getString('region_label'), '简阳市');
      expect(prefs.getString('region_city'), '');
      expect(prefs.getString('region_province'), '');
      expect(s.region.hasGeo, isTrue);

      final restored = AppState();
      await restored.init();
      expect(restored.region.label, '简阳市');
      expect(restored.region.cityQuery, '');
      expect(restored.region.province, '');
      expect(restored.region.lat, 30.3004);
      expect(restored.region.lng, 104.5481);
      expect(restored.region.hasGeo, isTrue);
    });

    test('手动选地区（无坐标）清除旧坐标，重启后不会串用 GPS 坐标', () async {
      final s = AppState();
      await s.selectRegion(gps, refreshBriefing: false);
      await s.selectRegion(kChinaRegions.first, refreshBriefing: false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('region_lat'), isNull);
      expect(prefs.get('region_lng'), isNull);

      final restored = AppState();
      await restored.init();
      expect(restored.region.hasGeo, isFalse);
      expect(restored.region.label, kChinaRegions.first.label);
      expect(restored.region.lat, isNull);
      expect(restored.region.lng, isNull);
    });

    test('旧版本留下的同名地区（无坐标）不会被误判为定位地区', () async {
      SharedPreferences.setMockInitialValues({
        'region_label': '简阳市',
        'region_province': '',
        'region_city': '',
      });
      final restored = AppState();
      await restored.init();
      expect(restored.region.label, '简阳市');
      expect(restored.region.hasGeo, isFalse);
    });

    test('损坏的坐标存储（越界/非数字）被忽略', () async {
      SharedPreferences.setMockInitialValues({
        'region_label': '简阳市',
        'region_province': '',
        'region_city': '',
        'region_lat': 123.0,
        'region_lng': 104.5,
      });
      final restored = AppState();
      await restored.init();
      expect(restored.region.hasGeo, isFalse);
      expect(restored.region.lat, isNull);
    });
  });
}
