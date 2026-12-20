// 地区 → 简报自愈：
//   1) briefingRegionMismatch 纯函数（缺失 region_used / 空值 / 大小写 / 包含关系 / 明显不一致）；
//   2) AppState 集成（本机假 HttpServer）：
//      - init：服务端 weather_city 与本地不一致 → 同步 weather_city/province/district → 重生成简报；
//      - syncAll：简报 region_used 与本地不一致 → finally 之后异步重生成一次；
//        同一「日期|地区」再次 syncAll 即使服务端仍返回旧简报也不再触发（防循环）；
//      - 旧固件不返回 region_used / 地区一致时不触发。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/region.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机假服务端：只实现同步/简报/设置相关路由，其余资源返回空分页。
class _FakeApi {
  HttpServer? _server;
  String remoteWeatherCity = 'Chengdu';
  Map<String, dynamic>? todayBriefing;
  final List<Map<String, dynamic>> memberSettingPuts = [];
  final List<Map<String, dynamic>> generateBodies = [];
  final List<String> paths = [];

  /// 生成接口返回的简报；默认回显请求里的 city/province/district 作为 region_used。
  Map<String, dynamic> Function(Map<String, dynamic> body)? onGenerate;
  int generateDelayMs = 0;

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(text) as Map<String, dynamic>;
    final path = req.uri.path;
    paths.add('${req.method} $path');
    Object payload = const {'ok': true};
    if (path == '/api/me') {
      payload = const {
        'member': {'id': 'u1', 'name': '我', 'role': 'member'},
      };
    } else if (path == '/api/family/members') {
      payload = const {'members': <dynamic>[]};
    } else if (path == '/api/briefings/today' && req.method == 'GET') {
      payload = {'briefing': todayBriefing};
    } else if (path == '/api/briefings/generate' && req.method == 'POST') {
      generateBodies.add(body);
      if (generateDelayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: generateDelayMs));
      }
      final brief = onGenerate != null
          ? onGenerate!(body)
          : {
              'brief_date': '2026-12-20',
              'weather_tip': '晴',
              'news_summary': <dynamic>[],
              'oil_price': null,
              'region_used': {
                'city': body['city'] ?? '',
                'province': body['province'] ?? '',
                'district': body['district'] ?? '',
              },
            };
      todayBriefing = brief;
      payload = {'briefing': brief};
    } else if (path == '/api/member-settings' && req.method == 'GET') {
      payload = {
        'rows': [
          {
            'owner_id': 'u1',
            'weather_city': remoteWeatherCity,
            'scene_mode': 'student',
          },
        ],
        'next_offset': null,
      };
    } else if (path == '/api/member-settings' && req.method == 'PUT') {
      memberSettingPuts.add(body);
      final city = body['weather_city']?.toString();
      if (city != null && city.isNotEmpty) remoteWeatherCity = city;
      payload = {
        'resource': 'member-settings',
        'id': 'u1',
        'action': 'updated',
        'updated_at': '2026-12-20T04:34:00Z',
      };
    } else if (req.method == 'GET') {
      payload = const {'rows': <dynamic>[], 'next_offset': null};
    }
    req.response.statusCode = 200;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }
}

Future<void> _waitFor(bool Function() cond, {String reason = ''}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsedMilliseconds > 3000) {
      fail('等待超时：$reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

const _chengdu = RegionOption(
  label: '成都（四川）',
  cityQuery: 'Chengdu',
  province: '四川',
  district: '双流',
);

const _staleBeijing = {'city': 'Beijing', 'province': '北京', 'district': ''};

void main() {
  group('briefingRegionMismatch 纯函数', () {
    test('旧固件没有 region_used / 空 map → 不判断为不一致', () {
      expect(briefingRegionMismatch(_chengdu, null), isFalse);
      expect(briefingRegionMismatch(_chengdu, const {}), isFalse);
    });

    test('地区一致：拼音/中文/大小写/包含关系都算一致', () {
      expect(briefingRegionMismatch(_chengdu, const {
        'city': 'Chengdu',
        'province': '四川',
        'district': '双流',
      }), isFalse);
      expect(briefingRegionMismatch(_chengdu, const {
        'city': 'chengdu',
        'province': '四川省',
      }), isFalse, reason: '大小写不敏感 + 省名包含');
      const geoChengdu = RegionOption(
        label: '成都（四川）',
        cityQuery: '成都',
        province: '四川',
        district: '简阳',
      );
      expect(
          briefingRegionMismatch(geoChengdu, const {'city': '成都'}), isFalse);
      expect(briefingRegionMismatch(_chengdu, const {'province': '四川'}), isFalse);
      // 手选拼音 cityQuery 与服务端中文城市名互不包含：按契约视为不一致（触发一次自愈刷新）。
      expect(briefingRegionMismatch(_chengdu, const {'city': '成都'}), isTrue);
      const beijing = RegionOption(label: '北京', cityQuery: 'Beijing', province: '北京');
      expect(briefingRegionMismatch(beijing, const {
        'city': 'Beijing',
        'province': '北京',
      }), isFalse);
    });

    test('地区明显不一致 → true', () {
      expect(briefingRegionMismatch(_chengdu, _staleBeijing), isTrue);
      const beijing = RegionOption(label: '北京', cityQuery: 'Beijing', province: '北京');
      expect(briefingRegionMismatch(beijing, const {
        'city': 'Chengdu',
        'province': '四川',
      }), isTrue);
    });

    test('忽略空值：任一侧没有可比较字段 → 不误判', () {
      expect(briefingRegionMismatch(_chengdu, const {'city': '', 'province': ''}), isFalse);
      expect(briefingRegionMismatch(_chengdu, const {'district': '双流'}), isFalse);
      const oldGeoOnly = RegionOption(label: '简阳市', cityQuery: '', province: '');
      expect(briefingRegionMismatch(oldGeoOnly, _staleBeijing), isFalse);
      const provinceOnly = RegionOption(label: '四川', cityQuery: '', province: '四川');
      expect(briefingRegionMismatch(provinceOnly, const {
        'city': 'Chengdu',
        'province': '四川',
        'district': '双流',
      }), isFalse);
    });
  });

  group('AppState 地区自愈（假 HttpServer）', () {
    test('init：服务端 weather_city 是旧地区 → PUT 三字段一次 → 按本地地区重生成简报', () async {
      final api = _FakeApi()
        ..remoteWeatherCity = 'Beijing'
        ..todayBriefing = const {
          'brief_date': '2026-12-20',
          'oil_price': {'beijing': 7.2},
          'region_used': _staleBeijing,
        };
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({
        'server_url': 'http://127.0.0.1:${api.port}',
        'api_key': 'test-key',
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final state = AppState();
      addTearDown(state.dispose);

      await state.init();
      await _waitFor(
        () => api.generateBodies.isNotEmpty && !state.isGeneratingBriefing,
        reason: 'init 后应重生成简报',
      );

      expect(state.lastError, isNull);
      expect(state.region.label, '成都（四川）');
      expect(api.memberSettingPuts, hasLength(1));
      expect(api.memberSettingPuts.single, {
        'weather_city': 'Chengdu',
        'weather_province': '四川',
        'weather_district': '双流',
      });
      expect(state.memberSettings?['weather_city'], 'Chengdu');
      expect(state.memberSettings?['weather_province'], '四川');
      expect(state.memberSettings?['weather_district'], '双流');
      expect(api.remoteWeatherCity, 'Chengdu');
      // syncAll 看到 weather_city 不一致时不抢跑，只由 init 链路生成一次（不重复计费）。
      expect(api.generateBodies, hasLength(1));
      expect(api.generateBodies.single['city'], 'Chengdu');
      expect(api.generateBodies.single['province'], '四川');
      expect(api.generateBodies.single['district'], '双流');
      expect(state.briefing?['region_used']?['city'], 'Chengdu');
      expect(state.briefing?['_client_region'], '成都（四川）');
    });

    test('init：weather_city 已一致但今日简报 region_used 仍是旧地区 → syncAll 后自动重生成一次', () async {
      final api = _FakeApi()
        ..remoteWeatherCity = 'Chengdu'
        ..todayBriefing = const {
          'brief_date': '2026-12-20',
          'oil_price': {'beijing': 7.2},
          'region_used': _staleBeijing,
        };
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({
        'server_url': 'http://127.0.0.1:${api.port}',
        'api_key': 'test-key',
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final state = AppState();
      addTearDown(state.dispose);

      await state.init();
      await _waitFor(
        () => api.generateBodies.length == 1 && !state.isGeneratingBriefing,
        reason: 'syncAll 结束后应异步重生成简报',
      );

      expect(state.lastError, isNull);
      expect(api.memberSettingPuts, isEmpty, reason: 'weather_city 已一致，不应重复 PUT');
      expect(api.generateBodies.single['city'], 'Chengdu');
      expect(state.briefing?['region_used']?['city'], 'Chengdu');
    });

    test('syncAll：同一「日期|地区」只自动刷新一次，服务端仍返回旧地区也不再循环', () async {
      final api = _FakeApi()
        ..remoteWeatherCity = 'Chengdu'
        ..todayBriefing = const {
          'brief_date': '2026-12-20',
          'region_used': _staleBeijing,
        };
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final state = AppState()
        ..serverUrl = 'http://127.0.0.1:${api.port}'
        ..apiKey = 'test-key'
        ..region = _chengdu;
      addTearDown(state.dispose);

      await state.syncAll();
      // syncAll 返回时 isSyncing 已复位；自动重生成在 finally 之后异步进行。
      expect(state.isSyncing, isFalse);
      await _waitFor(
        () => api.generateBodies.length == 1 && !state.isGeneratingBriefing,
        reason: '首次 syncAll 应触发一次自动重生成',
      );
      expect(state.briefing?['region_used']?['city'], 'Chengdu');
      final requestsAfterFirst = api.paths.length;

      // 服务端又给出旧地区简报（模拟刷新回来仍是旧数据）：同一 key 不再触发。
      api.todayBriefing = const {
        'brief_date': '2026-12-20',
        'region_used': _staleBeijing,
      };
      await state.syncAll();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(state.lastError, isNull);
      expect(api.generateBodies, hasLength(1), reason: '同一 key 不得重复自动刷新');
      expect(state.isGeneratingBriefing, isFalse);
      expect(api.paths.length, greaterThan(requestsAfterFirst));
      expect(state.briefing?['region_used']?['city'], 'Beijing');
    });

    test('旧固件不返回 region_used → 不自动重生成', () async {
      final api = _FakeApi()
        ..remoteWeatherCity = 'Chengdu'
        ..todayBriefing = const {
          'brief_date': '2026-12-20',
          'oil_price': {'beijing': 7.2},
        };
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({
        'server_url': 'http://127.0.0.1:${api.port}',
        'api_key': 'test-key',
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final state = AppState();
      addTearDown(state.dispose);

      await state.init();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(state.lastError, isNull);
      expect(api.generateBodies, isEmpty);
      expect(api.memberSettingPuts, isEmpty);
      expect(state.briefing?['oil_price']?['beijing'], 7.2);
    });

    test('region_used 与本地地区一致 → 不自动重生成', () async {
      final api = _FakeApi()
        ..remoteWeatherCity = 'Chengdu'
        ..todayBriefing = const {
          'brief_date': '2026-12-20',
          'region_used': {
            'city': 'Chengdu',
            'province': '四川',
            'district': '双流',
          },
        };
      await api.start();
      addTearDown(api.close);
      SharedPreferences.setMockInitialValues({
        'region_label': '成都（四川）',
        'region_province': '四川',
        'region_city': 'Chengdu',
        'region_district': '双流',
      });
      final state = AppState()
        ..serverUrl = 'http://127.0.0.1:${api.port}'
        ..apiKey = 'test-key'
        ..region = _chengdu;
      addTearDown(state.dispose);

      await state.syncAll();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(state.lastError, isNull);
      expect(api.generateBodies, isEmpty);
      expect(state.isGeneratingBriefing, isFalse);
    });
  });
}
