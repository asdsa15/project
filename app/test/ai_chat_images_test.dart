import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/services/api_client.dart';

void main() {
  group('AI 对话发送条件', () {
    test('仅有文字或仅有图片都允许发送，两者皆空不允许', () {
      expect(aiChatCanSend('你好', const []), isTrue);
      expect(aiChatCanSend('', const ['/api/uploads/a.jpg']), isTrue);
      expect(aiChatCanSend('   ', const ['/api/uploads/a.jpg']), isTrue);
      expect(aiChatCanSend('', const []), isFalse);
      expect(aiChatCanSend('   ', const []), isFalse);
    });

    test('发送中或上传图片期间禁止发送', () {
      expect(
        aiChatCanSend('你好', const ['/api/uploads/a.jpg'], sending: true),
        isFalse,
      );
      expect(
        aiChatCanSend('你好', const ['/api/uploads/a.jpg'], uploading: true),
        isFalse,
      );
    });

    test('无字有图时使用友好文案，有字有图时保留原文', () {
      expect(aiChatMessageText('', const ['/api/uploads/a.jpg']), '请看看这张图片');
      expect(
        aiChatMessageText('  这是什么？ ', const ['/api/uploads/a.jpg']),
        '这是什么？',
      );
      expect(aiChatMessageText(' 只发文字 ', const []), '只发文字');
      expect(aiChatMessageText('', const []), '');
    });
  });

  group('图片数量与 MIME', () {
    test('最多 3 张，剩余名额不小于 0', () {
      expect(kAiChatMaxImages, 3);
      expect(aiChatRemainingImageSlots(0), 3);
      expect(aiChatRemainingImageSlots(2), 1);
      expect(aiChatRemainingImageSlots(3), 0);
      expect(aiChatRemainingImageSlots(5), 0);
    });

    test('按扩展名判断 MIME，未知扩展名回退为 jpeg', () {
      expect(aiChatImageMime('a.jpg'), 'image/jpeg');
      expect(aiChatImageMime('a.JPEG'), 'image/jpeg');
      expect(aiChatImageMime('a.png'), 'image/png');
      expect(aiChatImageMime('a.PNG?x=1'), 'image/png');
      expect(aiChatImageMime('a.webp'), 'image/webp');
      expect(aiChatImageMime('a.heic'), 'image/jpeg');
      expect(aiChatImageMime('no_extension'), 'image/jpeg');
      expect(aiChatImageMime('/tmp/相机.png'), 'image/png');
    });

    test('单张图片上限为 2MB', () {
      expect(kAiChatMaxImageBytes, 2 * 1024 * 1024);
    });
  });

  group('data_domains 与图片字段解析', () {
    test('规范化 data_domains，保留 key/label/items', () {
      final parsed = aiChatParseDataDomains([
        {'key': 'ledger', 'label': '本月账本', 'items': 12},
        {'key': 'todo', 'label': '待办', 'items': 3},
      ]);
      expect(parsed, [
        {'key': 'ledger', 'label': '本月账本', 'items': 12},
        {'key': 'todo', 'label': '待办', 'items': 3},
      ]);
      expect(aiChatParseDataDomains(null), isNull);
      expect(aiChatParseDataDomains('bad'), isNull);
      expect(aiChatParseDataDomains(const []), isEmpty);
    });

    test('缺省/非法条目被忽略，label 去重且保持顺序', () {
      final raw = [
        {'key': 'ledger', 'label': '本月账本', 'items': 2},
        {'key': 'bad', 'label': '  ', 'items': 1},
        'not-a-map',
        {'key': 'ledger2', 'label': '本月账本', 'items': 5},
        {'key': 'todo', 'label': '待办'},
        {'key': 'exam', 'label': '考试', 'items': '7'},
      ];
      expect(aiChatDomainLabels(raw), ['本月账本', '待办', '考试']);
      expect(aiChatReferenceText(raw), '已参考：本月账本 · 待办 · 考试');
      final parsed = aiChatParseDataDomains(raw)!;
      expect(parsed.map((e) => e['items']).toList(), [2, 5, 0, 7]);
    });

    test('没有数据来源时不显示参考文案', () {
      expect(aiChatReferenceText(null), '');
      expect(aiChatReferenceText(const []), '');
      expect(
        aiChatReferenceText([
          {'key': 'x', 'label': ''},
        ]),
        '',
      );
      expect(aiChatDomainLabels('bad'), isEmpty);
    });

    test('消息图片列表只保留非空字符串', () {
      expect(
        aiChatMessageImages([
          '/api/uploads/a.jpg',
          '',
          '  ',
          '/api/uploads/b.png',
        ]),
        ['/api/uploads/a.jpg', '/api/uploads/b.png'],
      );
      expect(aiChatMessageImages(null), isEmpty);
      expect(aiChatMessageImages('/api/uploads/a.jpg'), isEmpty);
    });

    test('本地缓存 jsonEncode/jsonDecode 透传 images 与 data_domains', () {
      final messages = [
        {
          'role': 'user',
          'content': '请看看这张图片',
          'images': ['/api/uploads/a.jpg'],
        },
        {
          'role': 'assistant',
          'content': '好的',
          'data_domains': [
            {'key': 'ledger', 'label': '本月账本', 'items': 2},
          ],
        },
      ];
      final decoded = (jsonDecode(jsonEncode(messages)) as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(aiChatMessageImages(decoded[0]['images']), ['/api/uploads/a.jpg']);
      expect(aiChatReferenceText(decoded[1]['data_domains']), '已参考：本月账本');
    });
  });

  group('ApiClient 资源地址与对话请求体', () {
    test('absoluteUrl / assetHeaders 拼接服务器根地址与鉴权头', () {
      final api = LifeOsApiClient(
        baseUrl: ' https://life.example.com/ ',
        apiKey: ' secret-key ',
      );
      expect(
        api.absoluteUrl('/api/uploads/a.jpg'),
        'https://life.example.com/api/uploads/a.jpg',
      );
      expect(
        api.absoluteUrl('https://cdn.example.com/a.jpg'),
        'https://cdn.example.com/a.jpg',
      );
      expect(api.assetHeaders, {'X-API-Key': 'secret-key'});
      final noKey = LifeOsApiClient(
        baseUrl: 'https://life.example.com',
        apiKey: ' ',
      );
      expect(noKey.assetHeaders, isEmpty);
    });

    Future<({List<Map<String, dynamic>> events, Map<String, dynamic> body})>
    runStream({List<String>? images, String message = 'hello'}) async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request;
        return http.Response(
          'data: {"type":"meta","conversation_id":"conv-1","data_domains":[{"key":"ledger","label":"本月账本","items":3}]}\n\n'
          'data: {"type":"done","message_id":"m1","data_domains":[{"key":"ledger","label":"本月账本","items":3},{"key":"todo","label":"待办","items":1}]}\n\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      });
      final api = LifeOsApiClient(
        baseUrl: 'https://life.example.com',
        apiKey: 'k',
      );
      // §6.2：图片必须先在本机通过 OCR 隐私判定并登记后，streamAiChat 才会放行。
      for (final url in images ?? const <String>[]) {
        api.markChatImageLocallyVerified(url);
      }
      final events = await api
          .streamAiChat(
            transport: mock,
            conversationId: 'conv-0',
            message: message,
            webSearch: false,
            usePersonalData: false,
            contextMode: 'fresh',
            images: images,
          )
          .toList();
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(captured.headers['X-API-Key'], 'k');
      mock.close();
      return (events: events, body: body);
    }

    test('images 非空时写入请求体并保留既有字段', () async {
      final result = await runStream(
        images: ['/api/uploads/a.jpg', '/api/uploads/b.png'],
        message: '',
      );
      final body = result.body;
      expect(body['images'], ['/api/uploads/a.jpg', '/api/uploads/b.png']);
      expect(body['message'], '');
      expect(body['stream'], isTrue);
      expect(body['conversation_id'], 'conv-0');
      expect(body['web_search'], isFalse);
      expect(body['use_personal_data'], isFalse);
      expect(body['context_mode'], 'fresh');
      expect(body['use_personal_data'], isNot(isTrue));
      // meta / done 事件完整透传，页面据此写入 data_domains。
      expect(result.events.length, 2);
      expect(result.events.first['type'], 'meta');
      expect(
        aiChatReferenceText(result.events.last['data_domains']),
        '已参考：本月账本 · 待办',
      );
    });

    test('images 为 null 或空列表时不发送该字段', () async {
      final without = await runStream();
      expect(without.body.containsKey('images'), isFalse);
      final empty = await runStream(images: const []);
      expect(empty.body.containsKey('images'), isFalse);
    });

    test('usePersonalData 默认保持 true', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request;
        return http.Response(
          'data: {"type":"done"}\n\n',
          200,
          headers: {'content-type': 'text/event-stream'},
        );
      });
      final api = LifeOsApiClient(
        baseUrl: 'https://life.example.com',
        apiKey: 'k',
      );
      await api.streamAiChat(transport: mock, message: 'hello').toList();
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['use_personal_data'], isTrue);
      expect(body['web_search'], isTrue);
      expect(body['context_mode'], 'auto');
      expect(body.containsKey('conversation_id'), isFalse);
      mock.close();
    });
  });
}
