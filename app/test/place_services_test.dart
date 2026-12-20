import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/widgets/place_services.dart';

void main() {
  group('旅行照片字段解析与编码', () {
    test('parsePhotoUrlsValue：JSON 数组字符串 / 直接 List / 脏数据', () {
      expect(parsePhotoUrlsValue('["/api/uploads/a.jpg","/api/uploads/b.jpg"]'), ['/api/uploads/a.jpg', '/api/uploads/b.jpg']);
      expect(parsePhotoUrlsValue(['/api/uploads/a.jpg', ' /api/uploads/a.jpg ', '', '  ', 3, null, '/api/uploads/c.jpg']), ['/api/uploads/a.jpg', '/api/uploads/c.jpg']);
      expect(parsePhotoUrlsValue('not-json'), isEmpty);
      expect(parsePhotoUrlsValue('{"a":1}'), isEmpty);
      expect(parsePhotoUrlsValue(''), isEmpty);
      expect(parsePhotoUrlsValue(null), isEmpty);
      expect(parsePhotoUrlsValue('   '), isEmpty);
    });

    test('tripPhotoUrls：优先 photo_urls_json，旧数据回退 photo_urls', () {
      expect(tripPhotoUrls(null), isEmpty);
      expect(tripPhotoUrls({'id': 'x'}), isEmpty);
      expect(tripPhotoUrls({'photo_urls_json': jsonEncode(['/u/1.jpg'])}), ['/u/1.jpg']);
      expect(tripPhotoUrls({'photo_urls_json': '', 'photo_urls': ['/u/legacy.jpg']}), ['/u/legacy.jpg']);
      expect(tripPhotoUrls({'photo_urls_json': null, 'photo_urls': '["/u/legacy2.jpg"]'}), ['/u/legacy2.jpg']);
      // 新列有值时不回退旧字段
      expect(tripPhotoUrls({'photo_urls_json': '["/u/new.jpg"]', 'photo_urls': ['/u/old.jpg']}), ['/u/new.jpg']);
    });

    test('encodePhotoUrls 过滤空串并输出 JSON 数组字符串', () {
      expect(encodePhotoUrls(['/a.jpg', '  ', '/b.jpg']), '["/a.jpg","/b.jpg"]');
      expect(encodePhotoUrls(const []), '[]');
    });

    test('tripFingerprint / tripHasPhoto：照片变化会改变指纹', () {
      final a = <String, dynamic>{'city_name': '成都', 'province': '四川', 'start_date': '2026-05-01', 'photo_urls_json': '[]'};
      final b = <String, dynamic>{...a, 'photo_urls_json': '["/u/1.jpg"]'};
      expect(tripFingerprint(a), isNot(tripFingerprint(b)));
      expect(tripFingerprint(a), tripFingerprint({...a}));
      expect(tripFingerprint(null), '');
      expect(tripHasPhoto(a), isFalse);
      expect(tripHasPhoto(b), isTrue);
    });
  });

  group('候选 / 图片模型', () {
    test('PlaceCandidate.fromJson 与副标题', () {
      final c = PlaceCandidate.fromJson({
        'name': '成都',
        'province': '四川',
        'country': '中国',
        'lat': 30.66,
        'lng': 104.06,
        'country_code': 'CN',
        'feature_code': 'PPLA',
        'population': 16000000,
      });
      expect(c.name, '成都');
      expect(c.province, '四川');
      expect(c.subtitle, '四川 · 中国');
      expect(c.countryCode, 'CN');
      expect(c.featureCode, 'PPLA');
      expect(c.population, 16000000);
      expect(c.source, 'remote');
      // 缺字段不抛
      final empty = PlaceCandidate.fromJson(const {});
      expect(empty.name, '');
      expect(empty.lat, 0);
      expect(empty.lng, 0);
      expect(empty.subtitle, '');
      // 相等性按 name/province/坐标
      expect(PlaceCandidate.fromJson({'name': '成都', 'province': '四川', 'lat': 30.66, 'lng': 104.06}), c);
    });

    test('PlacePhoto.tryParse 与来源标注', () {
      final p = PlacePhoto.tryParse({
        'image_url': 'https://example.com/chengdu.jpg',
        'title': '成都',
        'source': 'wikipedia',
        'page_url': 'https://zh.wikipedia.org/wiki/成都',
      });
      expect(p, isNotNull);
      expect(p!.attribution, '维基百科 · 成都');
      expect(PlacePhoto.tryParse({'image_url': null}), isNull);
    });

    test('PlacePhoto.tryParse 无效输入返回 null', () {
      expect(PlacePhoto.tryParse(null), isNull);
      expect(PlacePhoto.tryParse('str'), isNull);
      expect(PlacePhoto.tryParse({'image_url': null}), isNull);
      expect(PlacePhoto.tryParse({'image_url': ''}), isNull);
      expect(PlacePhoto.tryParse({'image_url': '  '}), isNull);
      expect(PlacePhoto.tryParse({'image_url': 12}), isNull);
      final bing = PlacePhoto.tryParse({'image_url': 'https://bing.com/a.jpg', 'title': '成都 图片', 'source': 'bing'})!;
      expect(bing.attribution, '必应图片 · 成都 图片');
      final baike = PlacePhoto.tryParse({'image_url': 'https://baike.baidu.com/a.jpg', 'title': '成都', 'source': 'baike'})!;
      expect(baike.attribution, '百度百科 · 成都');
      final other = PlacePhoto.tryParse({'image_url': 'https://x.com/a.jpg', 'title': '', 'source': 'unknown'})!;
      expect(other.attribution, 'unknown');
    });
  });

  group('图片 URL / 请求头', () {
    final client = LifeOsApiClient(baseUrl: 'https://lifeos.example.com/', apiKey: 'test-key');

    test('resolvePlaceImageUrl：相对路径拼接服务器根地址，外链保持原样', () {
      expect(resolvePlaceImageUrl(client, '/api/uploads/a.jpg'), 'https://lifeos.example.com/api/uploads/a.jpg');
      expect(resolvePlaceImageUrl(client, ' https://cdn.example.com/x.jpg '), 'https://cdn.example.com/x.jpg');
      expect(resolvePlaceImageUrl(client, 'http://cdn.example.com/y.jpg'), 'http://cdn.example.com/y.jpg');
      expect(resolvePlaceImageUrl(client, ''), '');
    });

    test('placeImageHeaders：只有自家相对路径图才带 X-API-Key', () {
      expect(placeImageHeaders(client, '/api/uploads/a.jpg'), {'X-API-Key': 'test-key'});
      expect(placeImageHeaders(client, 'https://cdn.example.com/x.jpg'), isEmpty);
      final noKey = LifeOsApiClient(baseUrl: 'https://lifeos.example.com', apiKey: '');
      expect(placeImageHeaders(noKey, '/api/uploads/a.jpg'), isEmpty);
    });

    test('isAbsoluteHttpUrl', () {
      expect(isAbsoluteHttpUrl('HTTP://a.com/x'), isTrue);
      expect(isAbsoluteHttpUrl('https://a.com/x'), isTrue);
      expect(isAbsoluteHttpUrl('/api/uploads/x.jpg'), isFalse);
      expect(isAbsoluteHttpUrl('ftp://a.com/x'), isFalse);
      expect(isAbsoluteHttpUrl(''), isFalse);
    });
  });

  group('PlaceApi 网络客户端（MockClient）', () {
    final client = LifeOsApiClient(baseUrl: 'https://lifeos.example.com', apiKey: 'k-123');

    test('searchPlaces 解析 items/cached，并带上 query 参数与 X-API-Key', () async {
      late http.Request seen;
      final api = PlaceApi(
        client,
        httpClient: MockClient((req) async {
          seen = req;
          return http.Response(
            jsonEncode({
              'items': [
                {'name': '成都', 'province': '四川', 'country': '中国', 'lat': 30.66, 'lng': 104.06, 'country_code': 'CN'},
                {'name': '', 'lat': 0, 'lng': 0},
                {'name': '都江堰', 'province': '四川', 'country': '中国', 'lat': 31.0, 'lng': 103.62},
              ],
              'cached': true,
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final r = await api.searchPlaces('成都', limit: 5);
      expect(seen.method, 'GET');
      expect(seen.url.path, '/api/places/search');
      expect(seen.url.queryParameters['q'], '成都');
      expect(seen.url.queryParameters['limit'], '5');
      expect(seen.headers['X-API-Key'], 'k-123');
      expect(r.error, isNull);
      expect(r.cached, isTrue);
      expect(r.items.map((e) => e.name).toList(), ['成都', '都江堰']);
      expect(r.items.first.province, '四川');
      // 空查询不发请求
      final before = seen;
      final empty = await api.searchPlaces('   ');
      expect(empty.items, isEmpty);
      expect(empty.error, isNull);
      expect(identical(seen, before), isTrue);
      api.dispose();
    });

    test('searchPlaces：HTTP 非 200 与网络异常都优雅降级为中文 error + 空列表', () async {
      final api500 = PlaceApi(client, httpClient: MockClient((_) async => http.Response('boom', 500)));
      final r500 = await api500.searchPlaces('成都');
      expect(r500.items, isEmpty);
      expect(r500.error, contains('500'));
      api500.dispose();

      final apiThrow = PlaceApi(client, httpClient: MockClient((_) async => throw Exception('offline')));
      final rt = await apiThrow.searchPlaces('成都');
      expect(rt.items, isEmpty);
      expect(rt.error, '网络不可用，已显示本地城市');
      apiThrow.dispose();

      final apiBad = PlaceApi(client, httpClient: MockClient((_) async => http.Response('not json', 200)));
      final rb = await apiBad.searchPlaces('成都');
      expect(rb.items, isEmpty);
      expect(rb.error, isNotNull);
      apiBad.dispose();
    });

    test('placePhoto：有图返回 PlacePhoto，image_url 为 null 时返回空 + 可读提示', () async {
      late http.Request seen;
      final api = PlaceApi(
        client,
        httpClient: MockClient((req) async {
          seen = req;
          if (req.url.queryParameters['name'] == '无图城') {
            return http.Response(jsonEncode({'image_url': null, 'title': '无图城', 'cached': true}), 200,
                headers: {'content-type': 'application/json; charset=utf-8'});
          }
          return http.Response(
            jsonEncode({
              'image_url': 'https://img.example.com/cd.jpg',
              'title': '成都',
              'source': 'wikipedia',
              'page_url': 'https://zh.wikipedia.org/wiki/成都',
              'cached': false,
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final ok = await api.placePhoto('成都', province: '四川');
      expect(ok.error, isNull);
      expect(ok.photo?.imageUrl, 'https://img.example.com/cd.jpg');
      expect(ok.photo?.source, 'wikipedia');
      expect(seen.url.path, '/api/place-photo');
      expect(seen.url.queryParameters, {'name': '成都', 'province': '四川'});
      expect(seen.headers['X-API-Key'], 'k-123');

      final none = await api.placePhoto('无图城');
      expect(none.photo, isNull);
      expect(none.error, contains('暂未找到'));
      expect(none.cached, isTrue);

      // 空名称不发请求
      final blank = await api.placePhoto('  ');
      expect(blank.photo, isNull);
      expect(blank.error, isNotNull);
      api.dispose();
    });

    test('placePhoto：HTTP 非 200 / 抛异常均降级', () async {
      final api500 = PlaceApi(client, httpClient: MockClient((_) async => http.Response('', 502)));
      final r = await api500.placePhoto('成都');
      expect(r.photo, isNull);
      expect(r.error, contains('502'));
      api500.dispose();

      final apiThrow = PlaceApi(client, httpClient: MockClient((_) async => throw Exception('timeout')));
      final t = await apiThrow.placePhoto('成都');
      expect(t.photo, isNull);
      expect(t.error, contains('超时'));
      apiThrow.dispose();
    });
  });
}
