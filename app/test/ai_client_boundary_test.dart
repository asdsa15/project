import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/api_client.dart';

void main() {
  group('云端请求设备端边界（真实 LifeOsApiClient）', () {
    test('受限聊天内容在建立连接前被拦截', () async {
      var calls = 0;
      final mock = MockClient((request) async {
        calls++;
        return http.Response('data: {"type":"done"}\n\n', 200);
      });
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        Future(
          () => client
              .streamAiChat(transport: mock, message: '帮我看这份体检报告，血压 150')
              .toList(),
        ),
        throwsA(
          isA<ApiException>()
              .having((e) => e.code, 'code', 'client_boundary_blocked_health')
              .having((e) => e.statusCode, 'status', 422),
        ),
      );
      expect(calls, 0);
    });

    test('聊天中的取件凭证与手机号在出站前脱敏', () async {
      final bodies = <Map<String, dynamic>>[];
      final mock = MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(
          'data: {"type":"delta","content":"ok"}\n\ndata: {"type":"done"}\n\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await client
          .streamAiChat(
            transport: mock,
            message: '菜鸟驿站取件码为：66-2-1708，联系我 13800138000',
            documents: const [
              {'title': '短信', 'text': '取件密码：A1-9527 到东门取件'},
            ],
          )
          .toList();
      expect(bodies.length, 1);
      final sent = jsonEncode(bodies.single);
      expect(sent, isNot(contains('66-2-1708')));
      expect(sent, isNot(contains('A1-9527')));
      expect(sent, isNot(contains('13800138000')));
      expect(sent, contains('取件凭证已本地保留'));
      expect(sent, contains('手机号已脱敏'));
    });

    test('文档直读受限内容在出站前被拦截', () async {
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await expectLater(
        client.extractAiDocument(text: '居民身份证号 110101199001011234'),
        throwsA(
          isA<ApiException>().having(
            (e) => e.code,
            'code',
            'client_boundary_blocked_certificate',
          ),
        ),
      );
    });
  });
}
