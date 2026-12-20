// 简报刷新请求体（1.4.8）：
//   手机端在「定位只拿到坐标、逆地理失败」时 RegionOption.cityQuery/province 为空串，
//   旧代码把 city:''、province:'' 原样发给 /api/briefings/generate，服务端 zod min(1) 整单 400。
//   这里锁定：空/空白地区字段不发送；非空值 trim 后保留；空配置项不带 key。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';

void main() {
  group('简报刷新请求体', () {
    test('空白 city/province/district 不发送，其余字段照常', () {
      final body = buildBriefingGenerateBody(
        city: '',
        province: '  ',
        district: null,
        includeAiDeals: true,
        customTopics: ['数码科技'],
        newsCount: 15,
        force: true,
      );
      expect(body.containsKey('city'), isFalse);
      expect(body.containsKey('province'), isFalse);
      expect(body.containsKey('district'), isFalse);
      expect(body['include_ai_deals'], isTrue);
      expect(body['custom_topics'], ['数码科技']);
      expect(body['news_count'], 15);
      expect(body['force'], isTrue);
    });

    test('非空城市/省份/区县 trim 后保留；空列表与未传的数量不带 key', () {
      final body = buildBriefingGenerateBody(
        city: ' Chengdu ',
        province: ' 四川 ',
        district: ' 简阳 ',
        customTopics: [],
        customUrls: [],
      );
      expect(body['city'], 'Chengdu');
      expect(body['province'], '四川');
      expect(body['district'], '简阳');
      expect(body.containsKey('custom_topics'), isFalse);
      expect(body.containsKey('custom_urls'), isFalse);
      expect(body.containsKey('news_count'), isFalse);
      expect(body['force'], isTrue);
      expect(body['include_ai_deals'], isTrue);
    });
  });
}
