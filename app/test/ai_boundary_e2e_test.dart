// §6.2 AI 隐私边界端到端回归：
// 1) 真实 LifeOsApiClient + MockClient 捕获最终出站 HTTP：受限文本/未通过本机预检的图片
//    在建立连接前被拦截（零请求）；取件凭证与手机号从最终 JSON 中剥离，金额与品名保持原样。
// 2) UniversalScanPage 走默认 /api/recognize-image 通道（http.post → zone MockClient）：
//    本机 OCR 失败/无文字/命中敏感内容时零外发请求并给出中文引导；正常小票仍上传并进入核对；
//    ocr_hint 中夹带的取件凭证/手机号在最终请求体中脱敏。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/vision_preprocess_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _sseOk =
    'data: {"type":"delta","content":"ok"}\n\n'
    'data: {"type":"done"}\n\n';

MockClient _sseRecorder(List<http.Request> requests) {
  return MockClient((request) async {
    requests.add(request);
    return http.Response(
      _sseOk,
      200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'},
    );
  });
}

/// 断言在打开任何 HTTP 请求之前抛出 422 设备端边界错误。
Future<void> _expectBlockedBeforeNetwork(
  Future<Object?> Function() run,
  List<http.Request> requests, {
  required String codePrefix,
}) async {
  await expectLater(
    // 守卫可能在返回 Stream/Future 之前同步抛错，统一转成异步错误再断言。
    Future<Object?>.sync(run),
    throwsA(
      isA<ApiException>()
          .having((e) => e.code ?? '', 'code', startsWith(codePrefix))
          .having((e) => e.statusCode, 'status', 422),
    ),
  );
  expect(requests, isEmpty, reason: '受限内容不得打开任何 HTTP 请求');
}

// ---------------------------------------------------------------------------
// 扫描页替身：不触达真实相机/相册/ML Kit/网络，仅注入本机 OCR 结果。
// ---------------------------------------------------------------------------

final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

XFile _pngFile() => XFile.fromData(
  Uint8List.fromList(_tinyPng),
  path: 'receipt.png',
  mimeType: 'image/png',
);

AppState _scanState() {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  return AppState()
    ..serverUrl = 'http://fake.lifeos.local'
    ..apiKey = 'test-key';
}

Future<Uint8List?> _identityCompress(
  Uint8List bytes, {
  required int minWidth,
  required int minHeight,
  required int quality,
}) async => bytes;

Map<String, dynamic> _receiptResponse({required bool auto}) {
  final items = <Map<String, dynamic>>[
    <String, dynamic>{
      'name': '伊利纯牛奶',
      'qty': '2',
      'unit_price': 12.5,
      'line_total': 25.0,
      'is_food': true,
      'est_shelf_days': 7,
    },
    <String, dynamic>{
      'name': '抽纸',
      'qty': '1',
      'unit_price': 22.0,
      'line_total': 22.0,
      'is_food': false,
      'est_shelf_days': null,
    },
  ];
  final receipt = <String, dynamic>{
    'merchant': '永辉超市',
    'occurred_at': '2026-12-26 18:30',
    'subtotal': 47.0,
    'discount': 2.0,
    'paid_amount': 45.0,
    'items': items,
  };
  return <String, dynamic>{
    'kind': auto ? 'auto' : 'receipt',
    if (auto) 'detected_kind': 'receipt',
    'receipt': receipt,
    'fields': <String, dynamic>{
      'merchant': '永辉超市',
      'occurred_at': '2026-12-26 18:30',
      'subtotal': 47.0,
      'discount': 2.0,
      'paid_amount': 45.0,
      'items': items,
    },
    'warnings': <dynamic>[],
    'field_confidence': <String, dynamic>{
      'merchant': 'high',
      'occurred_at': 'medium',
      'subtotal': 'high',
      'discount': 'high',
      'paid_amount': 'low',
      'items': 'high',
    },
  };
}

Future<void> _pumpScan(
  WidgetTester tester, {
  required AppState state,
  required Future<String?> Function(Uint8List bytes, String? filePath) ocr,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(430, 3200);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  // 每次用例都从全新页面状态开始（循环里重 pump 同一页面类型时避免复用旧 State）。
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  await tester.pumpWidget(
    MaterialApp(
      home: UniversalScanPage(
        state: state,
        preprocessService: VisionPreprocessService(
          compressFn: _identityCompress,
          ocrFn: ocr,
        ),
        picker: (source) async => <XFile>[_pngFile()],
      ),
    ),
  );
  await tester.pump();
}

Future<void> _pickImage(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('scan_pick_gallery')));
  await tester.pumpAndSettle();
}

Future<void> _submitScan(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('scan_submit')));
  await tester.pumpAndSettle();
}

void main() {
  // -------------------------------------------------------------------------
  // 一、真实 LifeOsApiClient：聊天 / 规划 / 文档 / 图片
  // -------------------------------------------------------------------------

  group('设备端出站边界（LifeOsApiClient + MockClient 捕获最终 HTTP）', () {
    const sensitiveSamples = <String>[
      '帮我看看这份体检报告，血压 150/95',
      '我在吃阿莫西林，一天两次，正常吗',
      '居民身份证号 110101199001011234 帮我核对',
      '我的重疾险保单号是 P202600012345，看看保额',
      '银行卡号 6222020200112233445 这笔转账帮我算一下',
    ];

    test('聊天敏感文本：零出站请求，422 client_boundary_blocked_*', () async {
      for (final sample in sensitiveSamples) {
        final requests = <http.Request>[];
        final mock = _sseRecorder(requests);
        final client = LifeOsApiClient(
          baseUrl: 'http://fake.local',
          apiKey: 'k',
        );
        await _expectBlockedBeforeNetwork(
          () => client.streamAiChat(transport: mock, message: sample).toList(),
          requests,
          codePrefix: 'client_boundary_blocked_',
        );
        mock.close();
      }
    });

    test('AI 规划敏感目标：零出站请求', () async {
      for (final sample in sensitiveSamples) {
        final requests = <http.Request>[];
        final mock = _sseRecorder(requests);
        final client = LifeOsApiClient(
          baseUrl: 'http://fake.local',
          apiKey: 'k',
        );
        await _expectBlockedBeforeNetwork(
          () => client.streamAiPlan(transport: mock, goal: sample).toList(),
          requests,
          codePrefix: 'client_boundary_blocked_',
        );
        mock.close();
      }
    });

    test('聊天消息+文档里的敏感文本：正文无害也不会发出', () async {
      final requests = <http.Request>[];
      final mock = _sseRecorder(requests);
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await _expectBlockedBeforeNetwork(
        () => client
            .streamAiChat(
              transport: mock,
              message: '帮我整理一下这份文档',
              documents: const [
                {'name': '处方.txt', 'text': '阿莫西林胶囊 0.25g，每日两次'},
              ],
            )
            .toList(),
        requests,
        codePrefix: 'client_boundary_blocked_health',
      );
    });

    test('未通过本机 OCR 预检的聊天图片：不出站；登记后才随请求发送', () async {
      final requests = <http.Request>[];
      final mock = _sseRecorder(requests);
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      const url = '/api/uploads/receipt.jpg';

      await _expectBlockedBeforeNetwork(
        () => client
            .streamAiChat(
              transport: mock,
              message: '帮我看看这张图',
              images: const [url],
            )
            .toList(),
        requests,
        codePrefix: 'client_boundary_blocked_image_unverified',
      );

      client.markChatImageLocallyVerified(url);
      await client
          .streamAiChat(
            transport: mock,
            message: '帮我看看这张图',
            images: const [url],
          )
          .toList();
      expect(requests, hasLength(1));
      final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(body['images'], [url]);
      expect(body['message'], '帮我看看这张图');
    });

    test('聊天消息与文档：六类取件凭证 + 手机号从最终 payload 剥离，金额品名保留', () async {
      final requests = <http.Request>[];
      final mock = _sseRecorder(requests);
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await client
          .streamAiChat(
            transport: mock,
            message:
                '明天去驿站取件码：66-2-1708，取件密码 A1-9527，取货码 B2-3312，'
                '提货号 C3-8899，验证码 4321，到了打我电话 13800138000。'
                '顺路买牛奶 2 盒 35.5 元，再买抽纸 12.0 元',
            documents: const [
              {'name': '短信.txt', 'text': '凭码 D4-7715 到东门店，手机 13900139000'},
            ],
          )
          .toList();
      expect(requests, hasLength(1));
      final raw = requests.single.body;
      for (final secret in const [
        '66-2-1708',
        'A1-9527',
        'B2-3312',
        'C3-8899',
        '4321',
        'D4-7715',
        '13800138000',
        '13900139000',
      ]) {
        expect(raw, isNot(contains(secret)), reason: '出站 payload 不得包含 $secret');
      }
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final message = body['message'] as String;
      expect('[取件凭证已本地保留]'.allMatches(message).length, 5);
      expect('[手机号已脱敏]'.allMatches(message).length, 1);
      expect(message, contains('买牛奶 2 盒 35.5 元'));
      expect(message, contains('抽纸 12.0 元'));
      final docs = body['documents'] as List<dynamic>;
      final docText = (docs.single as Map)['text'] as String;
      expect(docText, contains('[取件凭证已本地保留]'));
      expect(docText, contains('[手机号已脱敏]'));
    });

    test('AI 规划目标：取件凭证/手机号剥离，预算数字保留', () async {
      final requests = <http.Request>[];
      final mock = _sseRecorder(requests);
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k');
      await client
          .streamAiPlan(
            transport: mock,
            goal:
                '下班先去菜鸟驿站，取件码：66-2-1708，电话 13800138000，'
                '然后买牛奶，预算 35.5 元',
            scene: 'budget',
          )
          .toList();
      expect(requests, hasLength(1));
      final raw = requests.single.body;
      expect(raw, isNot(contains('66-2-1708')));
      expect(raw, isNot(contains('13800138000')));
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final goal = body['goal'] as String;
      expect(goal, contains('[取件凭证已本地保留]'));
      expect(goal, contains('[手机号已脱敏]'));
      expect(goal, contains('预算 35.5 元'));
      expect(requests.single.url.path, '/api/ai/plan');
    });
  });

  // -------------------------------------------------------------------------
  // 二、扫描页默认通道：本机 OCR 门禁 + 真实 http.post 载荷
  // -------------------------------------------------------------------------

  group('UniversalScanPage 默认识别通道（OCR 门禁 + 出站载荷）', () {
    testWidgets('本机 OCR 不可用：不打开任何请求，给出本机取字/手动录入引导', (tester) async {
      final requests = <http.Request>[];
      final mock = MockClient((request) async {
        requests.add(request);
        return http.Response('{}', 200);
      });
      await http.runWithClient(() async {
        await _pumpScan(
          tester,
          state: _scanState(),
          ocr: (bytes, path) async => throw StateError('ML Kit 不可用'),
        );
        await _pickImage(tester);
        expect(requests, isEmpty, reason: '选图只做本机压缩/OCR，不得上传');
        expect(find.textContaining('本机文字识别暂不可用'), findsAtLeastNWidgets(1));
        expect(find.textContaining('不会上传云端'), findsAtLeastNWidgets(1));
        expect(find.textContaining('图片取字'), findsAtLeastNWidgets(1));

        await _submitScan(tester);
        expect(requests, isEmpty, reason: 'OCR 不可用时点击识别也不得外发');
        expect(find.byKey(const Key('scan_commit_receipt')), findsNothing);
        expect(find.textContaining('不会上传云端'), findsAtLeastNWidgets(1));
      }, () => mock);
      mock.close();
    });

    testWidgets('本机 OCR 无文字：无法判定 → 零请求拦截', (tester) async {
      final requests = <http.Request>[];
      final mock = MockClient((request) async {
        requests.add(request);
        return http.Response('{}', 200);
      });
      await http.runWithClient(() async {
        await _pumpScan(
          tester,
          state: _scanState(),
          ocr: (bytes, path) async => null,
        );
        await _pickImage(tester);
        expect(find.textContaining('本机未识别到图片文字'), findsAtLeastNWidgets(1));
        await _submitScan(tester);
        expect(requests, isEmpty);
        expect(find.byKey(const Key('scan_commit_receipt')), findsNothing);
      }, () => mock);
      mock.close();
    });

    testWidgets('本机 OCR 命中健康/证件/保单：auto 模式零请求拦截', (tester) async {
      const blockedTexts = <String>[
        '阿莫西林胶囊 0.25g 口服 每日两次',
        '居民身份证号 110101199001011234',
        '重疾险保单号 P202600012345 保额 50 万',
      ];
      for (final text in blockedTexts) {
        final requests = <http.Request>[];
        final mock = MockClient((request) async {
          requests.add(request);
          return http.Response('{}', 200);
        });
        await http.runWithClient(() async {
          await _pumpScan(
            tester,
            state: _scanState(),
            ocr: (bytes, path) async => text,
          );
          await _pickImage(tester);
          expect(find.textContaining('图片文字包含受限内容'), findsAtLeastNWidgets(1));
          await _submitScan(tester);
          expect(requests, isEmpty, reason: '敏感 OCR 文本（$text）不得上传');
          expect(find.byKey(const Key('scan_commit_receipt')), findsNothing);
          expect(find.textContaining('不会上传云端'), findsAtLeastNWidgets(1));
        }, () => mock);
        mock.close();
      }
    });

    testWidgets('auto 模式正常小票：选图零请求，提交后上传一次并进入核对', (tester) async {
      const ocrText = '永辉超市 伊利纯牛奶 2盒 25.00 抽纸 22.00 合计 47.00 实付 45.00';
      final requests = <http.Request>[];
      final mock = MockClient((request) async {
        requests.add(request);
        return http.Response.bytes(
          utf8.encode(jsonEncode(_receiptResponse(auto: true))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      await http.runWithClient(() async {
        await _pumpScan(
          tester,
          state: _scanState(),
          ocr: (bytes, path) async => ocrText,
        );
        await _pickImage(tester);
        expect(requests, isEmpty, reason: '本机 OCR 成功但未点识别前不得上传');
        expect(find.textContaining('不会上传云端'), findsNothing);

        await _submitScan(tester);
        expect(requests, hasLength(1));
        final request = requests.single;
        expect(request.method, 'POST');
        expect(request.url.path, '/api/recognize-image');
        expect(request.headers['X-API-Key'], 'test-key');
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['kind'], 'auto');
        expect(body['mime'], 'image/jpeg');
        expect(body['ocr_hint'], ocrText);
        expect((body['images_base64'] as List<dynamic>), hasLength(1));
        expect(
          body['images_base64'][0] as String,
          contains(base64Encode(_tinyPng)),
        );
        expect(find.byKey(const Key('scan_commit_receipt')), findsOneWidget);
      }, () => mock);
      mock.close();
    });

    testWidgets('receipt 模式小票夹带取件码/手机号：仍可上传，但出站 ocr_hint 已脱敏', (tester) async {
      const ocrText =
          '永辉超市 伊利纯牛奶 2盒 25.00 抽纸 22.00 合计 47.00 实付 45.00 '
          '取件码：66-2-1708 电话 13800138000';
      final requests = <http.Request>[];
      final mock = MockClient((request) async {
        requests.add(request);
        return http.Response.bytes(
          utf8.encode(jsonEncode(_receiptResponse(auto: false))),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      await http.runWithClient(() async {
        await _pumpScan(
          tester,
          state: _scanState(),
          ocr: (bytes, path) async => ocrText,
        );
        await tester.tap(find.byKey(const Key('scan_mode_receipt')));
        await tester.pumpAndSettle();
        await _pickImage(tester);
        expect(requests, isEmpty);
        await _submitScan(tester);
        expect(requests, hasLength(1));
        final raw = requests.single.body;
        expect(raw, isNot(contains('66-2-1708')));
        expect(raw, isNot(contains('13800138000')));
        final body = jsonDecode(raw) as Map<String, dynamic>;
        expect(body['kind'], 'receipt');
        final hint = body['ocr_hint'] as String;
        expect(hint, isNot(contains('66-2-1708')));
        expect(hint, isNot(contains('13800138000')));
        expect(hint, contains('[取件凭证已本地保留]'));
        expect(hint, contains('[手机号已脱敏]'));
        expect(hint, contains('伊利纯牛奶 2盒 25.00'));
        expect(hint, contains('合计 47.00 实付 45.00'));
        expect((body['images_base64'] as List<dynamic>), hasLength(1));
        expect(find.byKey(const Key('scan_commit_receipt')), findsOneWidget);
      }, () => mock);
      mock.close();
    });
  });
}
