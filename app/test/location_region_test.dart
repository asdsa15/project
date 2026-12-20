// 地区纯函数 + AppState 定位联动的单元/集成测试。
//
// 纯函数部分覆盖 regionFromGeo / regionWeatherCity 的各种省市区组合；
// 集成部分用本机假 HttpServer 模拟服务端，通过 AppState.debugLocationFetcher 注入定位结果，
// 验证「定位 → /api/geo/reverse → PUT /api/member-settings(weather_city) → POST /api/briefings/generate」
// 的调用次数、请求体、prefs 持久化与各种失败回退，全程不访问外网。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/location_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机假服务端：记录所有请求，并按用例配置返回。
class _FakeApi {
  HttpServer? _server;
  final List<Map<String, dynamic>> requests = [];

  int reverseStatus = 200;
  Object? reverseBody = const {
    'ok': true,
    'province': '四川',
    'city': '成都',
    'district': '简阳',
    'label': '成都·四川·简阳',
    'source': 'nominatim',
  };
  int settingsStatus = 200;
  int briefingStatus = 200;

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
  }

  List<Map<String, dynamic>> calls(String method, String path) => requests
      .where((r) => r['method'] == method && r['path'] == path)
      .toList();

  Future<void> _handle(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(text) as Map<String, dynamic>;
    requests.add({'method': req.method, 'path': req.uri.path, 'body': body});
    var status = 200;
    Object payload = const {'ok': true};
    if (req.uri.path == '/api/geo/reverse' && req.method == 'POST') {
      status = reverseStatus;
      payload = reverseBody ?? const {'message': '逆地理失败'};
    } else if (req.uri.path == '/api/member-settings' && req.method == 'PUT') {
      status = settingsStatus;
      if (status >= 300) payload = const {'message': '保存失败'};
    } else if (req.uri.path == '/api/briefings/generate' &&
        req.method == 'POST') {
      status = briefingStatus;
      payload = status >= 300
          ? const {'message': '简报失败'}
          : const {
              'briefing': {
                'brief_date': '2026-12-20',
                'weather_tip': '多云',
                'news_summary': <dynamic>[],
                'oil_price': null,
              },
            };
    }
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }
}

AppState _configuredState(_FakeApi api, {String key = 'test-key'}) => AppState()
  ..serverUrl = 'http://127.0.0.1:${api.port}'
  ..apiKey = key;

const _gpsFix = GeoFix(
  latitude: 30.3004,
  longitude: 104.5481,
  label: '简阳市',
  accuracy: 12,
);

void main() {
  group('regionFromGeo 纯函数', () {
    test('城市 + 省 + 区：label 为「成都（四川）」，cityQuery 与坐标保留', () {
      final r = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
        province: '四川',
        city: '成都',
        district: '简阳',
        resolvedLabel: '成都·四川·简阳',
      );
      expect(r.label, '成都（四川）');
      expect(r.cityQuery, '成都');
      expect(r.province, '四川');
      expect(r.district, '简阳');
      expect(r.hasGeo, isTrue);
      expect(r.lat, 30.3004);
      expect(r.lng, 104.5481);
      expect(r.provinceCode, '');
      expect(r.cityCode, '');
      expect(r.districtCode, '');
    });

    test('直辖市 province == city：label 不重复拼接，只显示「北京」', () {
      final r = regionFromGeo(
        lat: 39.9219,
        lng: 116.4436,
        fallbackLabel: '当前位置',
        province: '北京',
        city: '北京',
        district: '朝阳',
      );
      expect(r.label, '北京');
      expect(r.cityQuery, '北京');
      expect(r.province, '北京');
      expect(r.district, '朝阳');
      expect(r.lat, 39.9219);
      expect(r.lng, 116.4436);
    });

    test('仅 province：label 与 cityQuery 都取省份', () {
      final r = regionFromGeo(
        lat: 30.67,
        lng: 104.06,
        fallbackLabel: '当前位置',
        province: '四川',
      );
      expect(r.label, '四川');
      expect(r.cityQuery, '四川');
      expect(r.province, '四川');
      expect(r.district, '');
      expect(r.hasGeo, isTrue);
    });

    test('省市区全空：回退 fallbackLabel（定位服务地名），cityQuery 为空串', () {
      final r = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
      );
      expect(r.label, '简阳市');
      expect(r.cityQuery, '');
      expect(r.province, '');
      expect(r.district, '');
      expect(r.hasGeo, isTrue);
    });

    test('省市区全空但 resolvedLabel 非空：优先 resolvedLabel 而非 fallbackLabel', () {
      final r = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
        resolvedLabel: '成都·四川·简阳',
      );
      expect(r.label, '成都·四川·简阳');
      expect(r.cityQuery, '');
      expect(r.province, '');
      expect(r.district, '');
    });

    test('resolvedLabel 不覆盖已解析的省/市；首尾空白被 trim；全空白回退「当前位置」', () {
      final r = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
        province: ' 四川 ',
        city: ' 成都 ',
        district: ' 简阳 ',
        resolvedLabel: '四川省成都市',
      );
      expect(r.label, '成都（四川）');
      expect(r.cityQuery, '成都');
      expect(r.province, '四川');
      expect(r.district, '简阳');

      final blank = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '   ',
        province: ' ',
        city: ' ',
        district: ' ',
        resolvedLabel: '  ',
      );
      expect(blank.label, '当前位置');
      expect(blank.cityQuery, '');
      expect(blank.province, '');
      expect(blank.district, '');
      expect(blank.hasGeo, isTrue);

      final south = regionFromGeo(
        lat: -33.8688,
        lng: -151.2093,
        fallbackLabel: '当前位置',
        province: '新南威尔士',
        city: '悉尼',
      );
      expect(south.label, '悉尼（新南威尔士）');
      expect(south.lat, -33.8688);
      expect(south.lng, -151.2093);
    });
  });

  group('regionWeatherCity 纯函数', () {
    test('cityQuery 优先：手选地区用拼音，GPS 解析结果用城市名', () {
      final manual = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
      );
      expect(
        regionWeatherCity(
          const RegionOption(
            label: '成都（四川）',
            cityQuery: 'Chengdu',
            province: '四川',
          ),
        ),
        'Chengdu',
      );
      expect(regionWeatherCity(manual), '简阳市');
      expect(
        regionWeatherCity(
          const RegionOption(
            label: '成都（四川）',
            cityQuery: '成都',
            province: '四川',
            district: '简阳',
            lat: 30.3004,
            lng: 104.5481,
          ),
        ),
        '成都',
      );
    });

    test('cityQuery 为空时依次回退 province、label，全空返回空串', () {
      expect(
        regionWeatherCity(
          const RegionOption(label: '四川', cityQuery: '  ', province: '四川'),
        ),
        '四川',
      );
      expect(
        regionWeatherCity(
          const RegionOption(label: '简阳市', cityQuery: '', province: ''),
        ),
        '简阳市',
      );
      expect(
        regionWeatherCity(
          const RegionOption(label: '  ', cityQuery: '', province: ''),
        ),
        '',
      );
    });

    test('逆地理解析后的 weather_city 只取城市名，不带「（四川）」后缀', () {
      final resolved = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
        province: '四川',
        city: '成都',
        district: '简阳',
      );
      final city = regionWeatherCity(resolved);
      expect(city, '成都');
      expect(city.contains('（'), isFalse);
    });
  });

  group('AppState 定位联动（假 HttpServer）', () {
    test('定位成功：逆地理 → PUT weather_city → 简报各一次，字段与 prefs 全联动', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher = () async => _gpsFix;

      final error = await state.useCurrentLocation(refreshBriefing: true);
      expect(error, isNull);

      // 首页地区：省市区齐全，展示名为「成都（四川）」，坐标保留。
      expect(state.region.label, '成都（四川）');
      expect(state.region.cityQuery, '成都');
      expect(state.region.province, '四川');
      expect(state.region.district, '简阳');
      expect(state.region.hasGeo, isTrue);
      expect(state.region.lat, 30.3004);
      expect(state.region.lng, 104.5481);

      // 逆地理编码：只调用一次，请求体是真实坐标。
      final reverse = api.calls('POST', '/api/geo/reverse');
      expect(reverse, hasLength(1));
      expect(reverse.single['body'], {'lat': 30.3004, 'lng': 104.5481});

      // 服务端 weather_city：定时简报 / AI 助手地区上下文读的就是这个值。
      final put = api.calls('PUT', '/api/member-settings');
      expect(put, hasLength(1));
      expect(put.single['body'], {
        'weather_city': '成都',
        'weather_province': '四川',
        'weather_district': '简阳',
      });
      expect(state.memberSettings?['weather_city'], '成都');

      // 本地简报：只生成一次，且带同一套省市区。
      final brief = api.calls('POST', '/api/briefings/generate');
      expect(brief, hasLength(1));
      expect(brief.single['body']['city'], '成都');
      expect(brief.single['body']['province'], '四川');
      expect(brief.single['body']['district'], '简阳');
      expect(state.briefing?['_client_region'], '成都（四川）');

      // prefs 持久化：首页油价匹配（province/cityQuery）与下次启动恢复都依赖它。
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '成都（四川）');
      expect(prefs.getString('region_city'), '成都');
      expect(prefs.getString('region_province'), '四川');
      expect(prefs.getString('region_district'), '简阳');
      expect(prefs.getDouble('region_lat'), 30.3004);
      expect(prefs.getDouble('region_lng'), 104.5481);

      // 对已解析地区再次 selectRegion：不重复逆地理、不重复 PUT、不重复生成简报。
      await state.selectRegion(state.region, refreshBriefing: false);
      expect(api.calls('POST', '/api/geo/reverse'), hasLength(1));
      expect(api.calls('PUT', '/api/member-settings'), hasLength(1));
      expect(api.calls('POST', '/api/briefings/generate'), hasLength(1));
    });

    test('定位成功但 refreshBriefing=false：仍逆地理并同步 weather_city，不生成简报', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher = () async => _gpsFix;

      final error = await state.useCurrentLocation();
      expect(error, isNull);
      expect(state.region.label, '成都（四川）');
      expect(api.calls('POST', '/api/geo/reverse'), hasLength(1));
      expect(api.calls('PUT', '/api/member-settings'), hasLength(1));
      expect(api.calls('POST', '/api/briefings/generate'), isEmpty);
      expect(state.briefing, isNull);
      expect(state.isGeneratingBriefing, isFalse);
    });

    test('未配置服务器：定位不发任何网络请求，用定位 label 兜底并保留坐标', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api, key: '');
      expect(state.isConfigured, isFalse);
      state.debugLocationFetcher = () async => _gpsFix;

      final error = await state.useCurrentLocation(refreshBriefing: true);
      expect(error, isNull);
      expect(state.region.label, '简阳市');
      expect(state.region.cityQuery, '');
      expect(state.region.province, '');
      expect(state.region.district, '');
      expect(state.region.hasGeo, isTrue);
      expect(state.region.lat, 30.3004);
      expect(state.region.lng, 104.5481);
      expect(state.briefing, isNull);
      expect(api.requests, isEmpty);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '简阳市');
      expect(prefs.getString('region_city'), '');
      expect(prefs.getDouble('region_lat'), 30.3004);
      expect(prefs.getDouble('region_lng'), 104.5481);
    });

    test('逆地理返回 500：回退定位 label，weather_city 与简报仍同步为兜底地区', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi()
        ..reverseStatus = 500
        ..reverseBody = const {'message': 'upstream down'};
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher = () async => _gpsFix;

      final error = await state.useCurrentLocation(refreshBriefing: true);
      expect(error, isNull);
      expect(state.region.label, '简阳市');
      expect(state.region.cityQuery, '');
      expect(state.region.province, '');
      expect(state.region.district, '');
      expect(state.region.hasGeo, isTrue);
      expect(state.region.lat, 30.3004);
      expect(state.region.lng, 104.5481);

      expect(api.calls('POST', '/api/geo/reverse'), hasLength(1));
      final put = api.calls('PUT', '/api/member-settings');
      expect(put, hasLength(1));
      expect(put.single['body'], {
        'weather_city': '简阳市',
        'weather_province': '',
        'weather_district': '',
      });
      expect(state.memberSettings?['weather_city'], '简阳市');

      final brief = api.calls('POST', '/api/briefings/generate');
      expect(brief, hasLength(1));
      // 1.4.8：空白地区字段改为不发送（旧版发 city:''/province:'' 会被服务端 zod 400 拒绝）。
      expect(brief.single['body'].containsKey('city'), isFalse);
      expect(brief.single['body'].containsKey('province'), isFalse);
      expect(brief.single['body'].containsKey('district'), isFalse);
      expect(state.briefing?['_client_region'], '简阳市');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '简阳市');
      expect(prefs.getString('region_city'), '');
      expect(prefs.getDouble('region_lat'), 30.3004);
    });

    test('逆地理返回 ok=false（HTTP 200）：同样回退 label，不阻断同步与简报', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi()
        ..reverseBody = const {'ok': false, 'message': 'not found'};
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher = () async => _gpsFix;

      final error = await state.useCurrentLocation(refreshBriefing: true);
      expect(error, isNull);
      expect(state.region.label, '简阳市');
      expect(state.region.cityQuery, '');
      expect(state.region.hasGeo, isTrue);
      expect(api.calls('POST', '/api/geo/reverse'), hasLength(1));
      expect(api.calls('PUT', '/api/member-settings').single['body'], {
        'weather_city': '简阳市',
        'weather_province': '',
        'weather_district': '',
      });
      expect(api.calls('POST', '/api/briefings/generate'), hasLength(1));
      expect(state.briefing?['_client_region'], '简阳市');
    });

    test('服务端不可达：回退 label 且地区仍切换持久化，返回简报刷新失败提示', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher = () async => _gpsFix;
      // 先启动再关闭：端口上没有服务，逆地理 / PUT / 简报都会网络失败。
      await api.close();

      final message = await state.useCurrentLocation(refreshBriefing: true);
      expect(message, '已定位到简阳市，但简报刷新失败，请稍后重试');
      expect(state.region.label, '简阳市');
      expect(state.region.hasGeo, isTrue);
      expect(state.region.lat, 30.3004);
      expect(state.region.lng, 104.5481);
      expect(state.briefing, isNull);
      expect(state.isGeneratingBriefing, isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '简阳市');
      expect(prefs.getString('region_city'), '');
      expect(prefs.getDouble('region_lat'), 30.3004);
    });

    test('手动选择带 cityQuery 的地区：不逆地理，weather_city 用 cityQuery，简报带省市区', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);

      const chosen = RegionOption(
        label: '成都（四川）',
        cityQuery: 'Chengdu',
        province: '四川',
        district: '双流',
      );
      await state.selectRegion(chosen, refreshBriefing: true);

      expect(state.region.label, '成都（四川）');
      expect(state.region.cityQuery, 'Chengdu');
      expect(state.region.hasGeo, isFalse);
      expect(api.calls('POST', '/api/geo/reverse'), isEmpty);

      final put = api.calls('PUT', '/api/member-settings');
      expect(put, hasLength(1));
      expect(put.single['body'], {
        'weather_city': 'Chengdu',
        'weather_province': '四川',
        'weather_district': '双流',
      });
      expect(state.memberSettings?['weather_city'], 'Chengdu');

      final brief = api.calls('POST', '/api/briefings/generate');
      expect(brief, hasLength(1));
      expect(brief.single['body']['city'], 'Chengdu');
      expect(brief.single['body']['province'], '四川');
      expect(brief.single['body']['district'], '双流');
      expect(state.briefing?['_client_region'], '成都（四川）');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '成都（四川）');
      expect(prefs.getString('region_city'), 'Chengdu');
      expect(prefs.getString('region_province'), '四川');
      expect(prefs.getString('region_district'), '双流');
      // 手动选地区不带坐标：不能残留旧 GPS 坐标。
      expect(prefs.get('region_lat'), isNull);
      expect(prefs.get('region_lng'), isNull);
    });

    test('PUT member-settings 失败：不抛异常、不阻断切换与简报，本地缓存不被脏写', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi()..settingsStatus = 500;
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.memberSettings = {'weather_city': 'Beijing', 'scene_mode': 'student'};

      await state.selectRegion(
        const RegionOption(
          label: '成都（四川）',
          cityQuery: 'Chengdu',
          province: '四川',
        ),
        refreshBriefing: true,
      );

      expect(state.region.label, '成都（四川）');
      expect(state.lastError, isNull);
      expect(api.calls('PUT', '/api/member-settings'), hasLength(1));
      expect(api.calls('POST', '/api/briefings/generate'), hasLength(1));
      expect(state.briefing?['_client_region'], '成都（四川）');
      // 同步失败：本地 memberSettings 保留旧值，其余字段不受影响。
      expect(state.memberSettings?['weather_city'], 'Beijing');
      expect(state.memberSettings?['scene_mode'], 'student');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '成都（四川）');
    });

    test('saveMemberSettings：weather_city 用 regionWeatherCity（GPS 兜底 label / 手选 cityQuery）', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);

      // 极端兜底：只有 label + 坐标的定位地区（旧版 1.4.4 数据 / 逆地理失败），不能写空串覆盖。
      state.region = regionFromGeo(
        lat: 30.3004,
        lng: 104.5481,
        fallbackLabel: '简阳市',
      );
      await state.saveMemberSettings(nextSceneMode: 'elder');
      final first = api.calls('PUT', '/api/member-settings');
      expect(first, hasLength(1));
      expect(first.single['body']['weather_city'], '简阳市');
      expect(first.single['body']['scene_mode'], 'elder');
      expect(first.single['body']['font_scale'], 1.22);
      expect(first.single['body']['term_start_date'], '2026-09-07');
      expect(first.single['body']['interest_tags_json'], isA<String>());

      // 手动选的地区：weather_city 取 cityQuery（拼音），不是展示名「成都（四川）」。
      state.region = const RegionOption(
        label: '成都（四川）',
        cityQuery: 'Chengdu',
        province: '四川',
      );
      await state.saveMemberSettings();
      final second = api.calls('PUT', '/api/member-settings');
      expect(second, hasLength(2));
      expect(second.last['body']['weather_city'], 'Chengdu');
      expect(second.last['body']['scene_mode'], 'elder');
    });

    test('init 恢复 1.4.4 旧定位数据（仅 label + 坐标）：不崩不联网；配置后再选同地区自动补全', () async {
      SharedPreferences.setMockInitialValues({
        'region_label': '简阳市',
        'region_province': '',
        'region_city': '',
        'region_district': '',
        'region_lat': 30.3004,
        'region_lng': 104.5481,
      });
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      // 未配置 apiKey：init 不应发同步请求，旧数据原样恢复。
      final state = _configuredState(api, key: '');
      await state.init();
      expect(api.requests, isEmpty);
      expect(state.region.label, '简阳市');
      expect(state.region.cityQuery, '');
      expect(state.region.province, '');
      expect(state.region.district, '');
      expect(state.region.hasGeo, isTrue);
      expect(state.region.lat, 30.3004);
      expect(state.region.lng, 104.5481);
      expect(regionWeatherCity(state.region), '简阳市');

      // 配置服务器后对同一地区重新 selectRegion：统一入口补全省市区，只 PUT 一次，不生成简报。
      state.apiKey = 'test-key';
      await state.selectRegion(state.region, refreshBriefing: false);
      expect(state.region.label, '成都（四川）');
      expect(state.region.cityQuery, '成都');
      expect(state.region.province, '四川');
      expect(state.region.district, '简阳');
      expect(api.calls('POST', '/api/geo/reverse'), hasLength(1));
      expect(api.calls('PUT', '/api/member-settings').single['body'], {
        'weather_city': '成都',
        'weather_province': '四川',
        'weather_district': '简阳',
      });
      expect(api.calls('POST', '/api/briefings/generate'), isEmpty);
      expect(state.briefing, isNull);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('region_label'), '成都（四川）');
      expect(prefs.getString('region_city'), '成都');
      expect(prefs.getString('region_province'), '四川');
      expect(prefs.getString('region_district'), '简阳');
      expect(prefs.getDouble('region_lat'), 30.3004);
      expect(prefs.getDouble('region_lng'), 104.5481);
    });

    test('init 恢复手动选择的地区：hasGeo=false，weather_city 取 cityQuery', () async {
      SharedPreferences.setMockInitialValues({
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api, key: '');
      await state.init();
      expect(api.requests, isEmpty);
      expect(state.region.label, '成都（四川）');
      expect(state.region.cityQuery, 'Chengdu');
      expect(state.region.province, '四川');
      expect(state.region.district, '双流');
      expect(state.region.hasGeo, isFalse);
      expect(regionWeatherCity(state.region), 'Chengdu');
    });

    test('定位权限被拒：返回中文提示，地区不变，不发任何请求', () async {
      SharedPreferences.setMockInitialValues({});
      final api = _FakeApi();
      await api.start();
      addTearDown(api.close);
      final state = _configuredState(api);
      state.debugLocationFetcher =
          () async => throw const LocationException(code: 'permission_denied');

      final message = await state.useCurrentLocation(refreshBriefing: true);
      expect(message, contains('没有定位权限'));
      expect(state.region.label, '北京');
      expect(state.region.hasGeo, isFalse);
      expect(api.requests, isEmpty);
    });
  });
}
