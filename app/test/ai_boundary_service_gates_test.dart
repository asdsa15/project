// §6.2 客户端发送前隐私边界（补强）：覆盖新增了端侧 OCR 预检的云端视觉入口。
//
// 每个入口都断言两件事：
//  1. 本机 OCR 不可用 / 图片文字命中健康·用药等敏感类目时，HTTP 捕获列表为空（零出站）；
//  2. 允许的图片仍会按原协议发送（小票/账单/歌单/健康截图功能不被误伤）。
// 不依赖真实网络、真实 ML Kit 或压缩插件：注入 fake OCR，HTTP 用 MockClient 捕获。

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/health_service.dart';
import 'package:lifeos_app/services/leisure_remote_service.dart';
import 'package:lifeos_app/services/price_service.dart';
import 'package:lifeos_app/services/vision_preprocess_service.dart';
import 'package:lifeos_app/widgets/recognize_fill_button.dart';

import 'ai_boundary_test_helpers.dart';

const List<int> _tinyJpeg = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4];
final String _tinyJpegB64 = base64Encode(_tinyJpeg);

http.Response _jsonResponse(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

LifeOsApiClient _apiClient() =>
    LifeOsApiClient(baseUrl: 'http://lifeos.test/', apiKey: 'k-123');

/// 小票/价格截图允许上传的 OCR 文字（不命中健康、证件、保单、卡号）。
const String _receiptText = '某某超市 小票 苹果 12.50 元 牛奶 6.00 元 合计 18.50 元';

void main() {
  group('PriceService.recognizePrice（识价）端侧预检', () {
    PriceService service(
      List<http.Request> captured,
      VisionPreprocessService preprocess,
    ) => PriceService(
      client: MockClient((req) async {
        captured.add(req);
        return _jsonResponse({
          'fields': {'title': '苹果', 'current_price': '12.50'},
          'warnings': <String>[],
        });
      }),
      configLoader: () async =>
          (baseUrl: 'https://lifeos.test', apiKey: 'test-key'),
      visionPreprocess: preprocess,
    );

    test('OCR 不可用：零请求拦截，提示本机识别不可用并手动录入', () async {
      final captured = <http.Request>[];
      final svc = service(captured, failedVisionPreprocess());
      await expectLater(
        svc.recognizePrice(imageBase64: _tinyJpegB64),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 422)
              .having((e) => e.message, 'message', contains('本机文字识别暂不可用'))
              .having((e) => e.message, 'message', contains('不会上传云端')),
        ),
      );
      expect(
        captured,
        isEmpty,
        reason: 'OCR 不可用时不得打开 /api/prices/recognize 请求',
      );
    });

    test('OCR 命中健康/用药：零请求拦截', () async {
      final captured = <http.Request>[];
      final svc = service(
        captured,
        sensitiveVisionPreprocess('阿莫西林胶囊 药品说明书 0.25g'),
      );
      await expectLater(
        svc.recognizePrice(imageBase64: _tinyJpegB64),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 422)
              .having((e) => e.message, 'message', contains('图片文字包含受限内容')),
        ),
      );
      expect(captured, isEmpty, reason: '敏感图片文字不得打开 /api/prices/recognize 请求');
    });

    test('正常小票 OCR：仍发送一次 POST /api/prices/recognize 且带图片', () async {
      final captured = <http.Request>[];
      final svc = service(captured, allowedVisionPreprocess(_receiptText));
      final res = await svc.recognizePrice(
        imageBase64: 'data:image/jpeg;base64,$_tinyJpegB64',
      );
      expect(captured, hasLength(1));
      expect(captured.single.method, 'POST');
      expect(captured.single.url.path, '/api/prices/recognize');
      final body = jsonDecode(captured.single.body) as Map<String, dynamic>;
      expect(body['image_base64'], contains(_tinyJpegB64));
      expect(body['mime'], 'image/jpeg');
      expect(body['image_base64'], isNot(contains('阿莫西林')));
      expect(res['fields'], isA<Map>());
    });
  });

  group('HealthService.recognizeImage（健康截图）端侧预检', () {
    HealthService service(
      List<http.Request> captured,
      VisionPreprocessService preprocess,
    ) => HealthService(
      _apiClient(),
      httpClient: MockClient((req) async {
        captured.add(req);
        return _jsonResponse({
          'fields': {'date': '2026-12-18', 'steps': 7200},
          'warnings': <String>[],
          'llm_configured': true,
        });
      }),
      visionPreprocess: preprocess,
    );

    test('OCR 不可用：零请求拦截，错误码标明 client_boundary_blocked_', () async {
      final captured = <http.Request>[];
      final svc = service(captured, failedVisionPreprocess());
      await expectLater(
        svc.recognizeImage(_tinyJpeg),
        throwsA(
          isA<HealthServiceException>()
              .having(
                (e) => e.code,
                'code',
                startsWith('client_boundary_blocked_'),
              )
              .having((e) => e.message, 'message', contains('本机文字识别暂不可用')),
        ),
      );
      expect(
        captured,
        isEmpty,
        reason: 'OCR 不可用时不得打开 /api/health/recognize 请求',
      );
    });

    test('OCR 命中健康/用药：零请求拦截', () async {
      final captured = <http.Request>[];
      final svc = service(
        captured,
        sensitiveVisionPreprocess('体检报告 化验单 血压 145/95'),
      );
      await expectLater(
        svc.recognizeImage(_tinyJpeg),
        throwsA(
          isA<HealthServiceException>()
              .having(
                (e) => e.code,
                'code',
                startsWith('client_boundary_blocked_'),
              )
              .having((e) => e.message, 'message', contains('图片文字包含受限内容')),
        ),
      );
      expect(
        captured,
        isEmpty,
        reason: '敏感健康图片文字不得打开 /api/health/recognize 请求',
      );
    });

    test('正常运动截图 OCR：仍发送一次 POST /api/health/recognize', () async {
      final captured = <http.Request>[];
      final svc = service(
        captured,
        allowedVisionPreprocess('运动健康 步数 7200 睡眠 445 分钟'),
      );
      final res = await svc.recognizeImage(_tinyJpeg);
      expect(captured, hasLength(1));
      expect(captured.single.method, 'POST');
      expect(captured.single.url.path, '/api/health/recognize');
      final body = jsonDecode(captured.single.body) as Map<String, dynamic>;
      expect(body['image_base64'], startsWith('data:image/jpeg;base64,'));
      expect(res.fields.steps, 7200);
    });
  });

  group('LeisureRemoteService.importPlaylist（歌单识图）端侧预检', () {
    LeisureRemoteService service(
      List<http.Request> captured,
      VisionPreprocessService preprocess,
    ) => LeisureRemoteService(
      _apiClient(),
      httpClient: MockClient((req) async {
        captured.add(req);
        return _jsonResponse({'tracks': <Map<String, dynamic>>[]});
      }),
      visionPreprocess: preprocess,
    );

    test('OCR 不可用：零请求拦截，并提示改用文字粘贴歌单', () async {
      final captured = <http.Request>[];
      final svc = service(captured, failedVisionPreprocess());
      await expectLater(
        svc.importPlaylist(imageBase64: _tinyJpegB64, imageMime: 'image/jpeg'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('本机文字识别暂不可用'),
          ),
        ),
      );
      expect(
        captured,
        isEmpty,
        reason: 'OCR 不可用时不得打开 /api/leisure/music/import-playlist 请求',
      );
    });

    test('OCR 命中证件：零请求拦截', () async {
      final captured = <http.Request>[];
      final svc = service(
        captured,
        sensitiveVisionPreprocess('中华人民共和国 居民身份证 110101199003071234'),
      );
      await expectLater(
        svc.importPlaylist(imageBase64: _tinyJpegB64, imageMime: 'image/jpeg'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('图片文字包含受限内容'),
          ),
        ),
      );
      expect(captured, isEmpty, reason: '敏感图片文字不得打开歌单识图请求');
    });

    test('正常歌单截图 OCR：仍发送一次 POST /api/leisure/music/import-playlist', () async {
      final captured = <http.Request>[];
      final svc = service(
        captured,
        allowedVisionPreprocess('我的歌单 1. 晴天 周杰伦 2. 七里香 周杰伦'),
      );
      final tracks = await svc.importPlaylist(
        imageBase64: _tinyJpegB64,
        imageMime: 'image/jpeg',
      );
      expect(tracks, isEmpty);
      expect(captured, hasLength(1));
      expect(captured.single.method, 'POST');
      expect(captured.single.url.path, '/api/leisure/music/import-playlist');
      final body = jsonDecode(captured.single.body) as Map<String, dynamic>;
      expect(body['image_base64'], isA<String>());
      expect((body['image_base64'] as String).isNotEmpty, isTrue);
      expect(body['image_mime'], 'image/jpeg');
    });
  });

  group('RecognizeFillButton（通用识图填表按钮）端侧预检', () {
    Future<void> pumpButton(
      WidgetTester tester, {
      required VisionPreprocessService preprocess,
      required Future<Map<String, dynamic>> Function(String, String, String)
      recognizer,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecognizeFillButton(
              kind: 'wishlist',
              client: _apiClient(),
              preprocessService: preprocess,
              picker: (_) async => XFile.fromData(
                Uint8List.fromList(_tinyJpeg),
                path: 'receipt.jpg',
              ),
              recognizer: recognizer,
              onFilled: (_) async {},
            ),
          ),
        ),
      );
    }

    Future<void> pickFromGallery(WidgetTester tester) async {
      await tester.tap(find.text('AI 识图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();
    }

    testWidgets('OCR 不可用：不调用 recognizer，提示本机识别不可用且可手动填表', (tester) async {
      var called = 0;
      await pumpButton(
        tester,
        preprocess: failedVisionPreprocess(),
        recognizer: (_, _, _) async {
          called++;
          return <String, dynamic>{};
        },
      );
      await pickFromGallery(tester);
      expect(called, 0, reason: '本机 OCR 不可用时不得调用云端识图');
      expect(find.textContaining('本机文字识别暂不可用'), findsOneWidget);
      expect(find.textContaining('也可直接手动填写表单'), findsOneWidget);
    });

    testWidgets('OCR 命中敏感内容：不调用 recognizer，提示已拦截', (tester) async {
      var called = 0;
      await pumpButton(
        tester,
        preprocess: sensitiveVisionPreprocess('阿莫西林胶囊 药品说明书'),
        recognizer: (_, _, _) async {
          called++;
          return <String, dynamic>{};
        },
      );
      await pickFromGallery(tester);
      expect(called, 0, reason: '图片文字敏感时不得调用云端识图');
      expect(find.textContaining('图片文字包含受限内容'), findsOneWidget);
    });

    testWidgets('正常小票 OCR：仍调用 recognizer 并完成回填', (tester) async {
      String? gotKind;
      String? gotB64;
      var called = 0;
      await pumpButton(
        tester,
        preprocess: allowedVisionPreprocess(_receiptText),
        recognizer: (kind, b64, mime) async {
          called++;
          gotKind = kind;
          gotB64 = b64;
          return {
            'kind': kind,
            'fields': {'title': '苹果', 'current_price': '12.50'},
            'warnings': <String>[],
          };
        },
      );
      await pickFromGallery(tester);
      expect(called, 1);
      expect(gotKind, 'wishlist');
      expect(gotB64, base64Encode(_tinyJpeg));
    });
  });
}
