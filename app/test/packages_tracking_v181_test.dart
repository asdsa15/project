// LifeOS v1.8.1 快递单号驱动测试：
//  1. PackageService HTTP 协议（MockClient）：track / parse-sms 请求头、路径、请求体、错误映射；
//  2. PersonalExtrasPage 快递 Tab：单号自动识别快递公司、保存时可选名称自动命名 + 透传
//     phone_tail/pickup_code/pickup_station 并触发一次查单、卡片外显最新物流；
//  3. 粘贴取件短信自动填单号/快递公司/取件码/驿站位置，卡片取件码胶囊一键复制；
//  4. 手机尾号缺失时卡片给出提示；手机尾号记住并预填。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/personal_extras_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/package_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object payload, {int status = 200}) => http.Response(
      jsonEncode(payload),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

PackageService _service(MockClient client) => PackageService(
      client: client,
      configLoader: () async => (baseUrl: 'https://lifeos.test', apiKey: 'pkg-key-123'),
    );

/// 假 PackageService：记录 trackPackage 调用并返回预设结果，不触网。
class _FakePackageService extends PackageService {
  _FakePackageService()
      : super(
          client: MockClient((_) async => _json({})),
          configLoader: () async => null,
        );

  final List<Map<String, dynamic>> trackCalls = <Map<String, dynamic>>[];
  Map<String, dynamic> trackResult = <String, dynamic>{
    'tracking_no': '773123456789012',
    'com_code': 'shentong',
    'carrier': '申通快递',
    'status': 'pickup',
    'latest_info': '2026-12-20 10:00 快件已到幸福路菜鸟驿站，请凭取件码取件',
    'traces': [
      {'time': '2026-12-20 10:00', 'context': '快件已到幸福路菜鸟驿站'},
    ],
    'query_url': 'https://www.kuaidi100.com/chaxun?com=shentong&nu=773123456789012',
  };

  @override
  Future<Map<String, dynamic>> trackPackage({
    required String trackingNo,
    String? packageId,
    String? phoneTail,
    String? mobile,
    String? expressCode,
  }) async {
    trackCalls.add(<String, dynamic>{
      'trackingNo': trackingNo,
      'packageId': packageId,
      'phoneTail': phoneTail,
      'mobile': mobile,
      'expressCode': expressCode,
    });
    return trackResult;
  }

  @override
  Future<Map<String, dynamic>> parseSms(String text) async {
    return {
      'ok': true,
      'tracking_no': '773123456789012',
      'carrier': '申通',
      'pickup_code': '8-2-1024',
      'pickup_station': '幸福路菜鸟驿站',
    };
  }
}

/// 假 AppState：本地 packages 列表 + 记录 addPackage 入参；查单委托给注入的 PackageService。
class _FakeAppState extends AppState {
  _FakeAppState({List<Map<String, dynamic>>? packages}) {
    this.packages = packages ?? <Map<String, dynamic>>[];
  }

  final List<Map<String, dynamic>> addCalls = <Map<String, dynamic>>[];

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<Map<String, dynamic>?> addPackage({
    required String title,
    String carrier = '',
    required String trackingNo,
    String notes = '',
    String phoneTail = '',
    String pickupCode = '',
    String pickupStation = '',
    PackageService? packageService,
  }) async {
    final id = 'pkg_${packages.length + 1}';
    addCalls.add(<String, dynamic>{
      'id': id,
      'title': title,
      'carrier': carrier,
      'trackingNo': trackingNo,
      'notes': notes,
      'phoneTail': phoneTail,
      'pickupCode': pickupCode,
      'pickupStation': pickupStation,
      'hasService': packageService != null,
    });
    packages = <Map<String, dynamic>>[
      ...packages,
      <String, dynamic>{
        'id': id,
        'title': title,
        'carrier': carrier,
        'tracking_no': trackingNo,
        'status': 'in_transit',
        'notes': notes,
        'phone_tail': phoneTail,
        'pickup_code': pickupCode,
        'pickup_station': pickupStation,
      },
    ];
    notifyListeners();
    Map<String, dynamic>? tracked;
    if (packageService != null) {
      tracked = await packageService.trackPackage(
        trackingNo: trackingNo,
        packageId: id,
        phoneTail: phoneTail.isEmpty ? null : phoneTail,
      );
    }
    return tracked;
  }
}

void _mockClipboard({String? text, List<String>? copied}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.getData') {
      if (text == null) return null;
      return <String, dynamic>{'text': text};
    }
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments;
      if (args is Map) {
        copied?.add((args['text'] ?? '').toString());
      }
      return null;
    }
    return null;
  });
}

void _useTallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  group('PackageService·HTTP（MockClient）', () {
    test('trackPackage：POST /api/packages/track 带 phone_tail / package_id 与 X-API-Key', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        return _json({
          'tracking_no': 'SF1234567890123',
          'com_code': 'shunfeng',
          'carrier': '顺丰速运',
          'status': 'in_transit',
          'latest_info': '已揽收',
          'traces': [
            {'time': '2026-12-20 09:00', 'context': '已揽收'},
          ],
          'query_url': 'https://www.kuaidi100.com/chaxun?com=shunfeng&nu=SF1234567890123',
        });
      });
      final svc = _service(client);
      final res = await svc.trackPackage(
        trackingNo: ' SF1234567890123 ',
        packageId: 'pkg_1',
        phoneTail: '1234',
      );
      expect(res['carrier'], '顺丰速运');
      expect(res['traces'], hasLength(1));
      expect(seen.single.method, 'POST');
      expect(seen.single.url.path, '/api/packages/track');
      expect(seen.single.headers['X-API-Key'], 'pkg-key-123');
      final body = jsonDecode(seen.single.body) as Map<String, dynamic>;
      expect(body['tracking_no'], 'SF1234567890123');
      expect(body['package_id'], 'pkg_1');
      expect(body['phone_tail'], '1234');

      // 不传 phone_tail 时请求体不含该键。
      await svc.trackPackage(trackingNo: 'YT1234567890123');
      final body2 = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(body2.containsKey('phone_tail'), isFalse);
      expect(body2.containsKey('package_id'), isFalse);
    });

    test('parseSms：POST /api/packages/parse-sms 解析取件短信', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        return _json({
          'ok': true,
          'tracking_no': '773123456789012',
          'carrier': '申通',
          'pickup_code': '8-2-1024',
          'pickup_station': '幸福路菜鸟驿站',
        });
      });
      final svc = _service(client);
      final res = await svc.parseSms('【菜鸟驿站】取件码 8-2-1024');
      expect(res['ok'], isTrue);
      expect(res['tracking_no'], '773123456789012');
      expect(res['carrier'], '申通');
      expect(res['pickup_code'], '8-2-1024');
      expect(res['pickup_station'], '幸福路菜鸟驿站');
      expect(seen.single.url.path, '/api/packages/parse-sms');
      final body = jsonDecode(seen.single.body) as Map<String, dynamic>;
      expect(body['text'], contains('取件码'));
    });

    test('空单号/空短信本地拦截；401 服务端错误映射为中文提示', () async {
      var calls = 0;
      final svc = _service(MockClient((req) async {
        calls++;
        return _json({}, status: 401);
      }));
      await expectLater(
        svc.trackPackage(trackingNo: '   '),
        throwsA(isA<PackageApiException>()
            .having((e) => e.statusCode, 'statusCode', 400)
            .having((e) => e.message, 'message', '请填写快递单号')),
      );
      await expectLater(
        svc.parseSms('  '),
        throwsA(isA<PackageApiException>().having((e) => e.statusCode, 'statusCode', 400)),
      );
      expect(calls, 0);
      await expectLater(
        svc.trackPackage(trackingNo: 'SF1234567890123'),
        throwsA(isA<PackageApiException>()
            .having((e) => e.statusCode, 'statusCode', 401)
            .having((e) => e.message, 'message', '未授权：访问密钥缺失或无效，请在设置中重新连接服务器')),
      );
      expect(calls, 1);

      // 未配置服务器：不发请求直接提示。
      var offlineCalls = 0;
      final offline = PackageService(
        client: MockClient((req) async {
          offlineCalls++;
          return _json({});
        }),
        configLoader: () async => null,
      );
      await expectLater(
        offline.parseSms('取件码 12345678'),
        throwsA(isA<PackageApiException>().having((e) => e.statusCode, 'statusCode', 0)),
      );
      expect(offlineCalls, 0);
    });
  });

  group('PersonalExtrasPage·快递单号驱动', () {
    testWidgets('输入单号自动识别快递公司并显示提示', (tester) async {
      _useTallView(tester);
      final fake = _FakeAppState();
      final svc = _FakePackageService();
      await tester.pumpWidget(MaterialApp(
        home: PersonalExtrasPage(state: fake, initialTab: 2, packageService: svc),
      ));
      await tester.pumpAndSettle();
      expect(find.text('快递包裹追踪'), findsOneWidget);

      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('package-tracking-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-carrier-dropdown')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-paste-clipboard')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-scan-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-ocr-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-phone-tail')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-pickup-code')), findsOneWidget);
      expect(find.byKey(const ValueKey('package-pickup-station')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('package-tracking-input')),
        'SF1234567890123',
      );
      await tester.pumpAndSettle();
      expect(find.text('已识别快递公司：顺丰'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('package-carrier-dropdown')),
          matching: find.text('顺丰'),
        ),
        findsOneWidget,
      );

      // 改为申通单号：自动切换。
      await tester.enterText(
        find.byKey(const ValueKey('package-tracking-input')),
        '773123456789012',
      );
      await tester.pumpAndSettle();
      expect(find.text('已识别快递公司：申通'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('package-carrier-dropdown')),
          matching: find.text('申通'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('留空名称自动命名 · 保存透传 phone_tail 等新字段 · 触发一次查单并外显最新物流',
        (tester) async {
      _useTallView(tester);
      final fake = _FakeAppState();
      final svc = _FakePackageService();
      await tester.pumpWidget(MaterialApp(
        home: PersonalExtrasPage(state: fake, initialTab: 2, packageService: svc),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('package-tracking-input')),
        '773123456789012',
      );
      await tester.enterText(find.byKey(const ValueKey('package-phone-tail')), '1234');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('package-save')));
      await tester.pumpAndSettle();

      expect(fake.addCalls, hasLength(1));
      final call = fake.addCalls.single;
      expect(call['title'], anyOf('申通包裹', '申通包裹 · 尾号 9012'));
      expect(call['carrier'], '申通');
      expect(call['trackingNo'], '773123456789012');
      expect(call['phoneTail'], '1234');
      expect(call['pickupCode'], '');
      expect(call['pickupStation'], '');
      expect(call['hasService'], isTrue);

      // 保存后自动触发一次查单，并透传手机尾号。
      expect(svc.trackCalls, hasLength(1));
      expect(svc.trackCalls.single['trackingNo'], '773123456789012');
      expect(svc.trackCalls.single['packageId'], 'pkg_1');
      expect(svc.trackCalls.single['phoneTail'], '1234');

      // 手机尾号记住供下次预填。
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('package_phone_tail'), '1234');

      // 卡片外显最新物流，无「未填手机尾号」提示。
      expect(find.text('最新物流'), findsOneWidget);
      expect(find.textContaining('2026-12-20 10:00'), findsOneWidget);
      expect(find.textContaining('未填可能查不到轨迹'), findsNothing);
      expect(tester.takeException(), isNull);

      // 再次打开弹窗：手机尾号已预填。
      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();
      final tailField = tester.widget<TextField>(
        find.byKey(const ValueKey('package-phone-tail')),
      );
      expect(tailField.controller!.text, '1234');
      // 标题留空 + 无公司单号 → 「快递包裹 · 尾号 xxxx」。
      await tester.enterText(
        find.byKey(const ValueKey('package-tracking-input')),
        '999999999999',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('package-save')));
      await tester.pumpAndSettle();
      expect(fake.addCalls.last['title'], anyOf('快递包裹', '快递包裹 · 尾号 9999'));
      expect(fake.addCalls.last['carrier'], '');
    });

    testWidgets('粘贴取件短信自动填单号/公司/取件码/驿站 · 保存后取件码胶囊一键复制', (tester) async {
      _useTallView(tester);
      final copied = <String>[];
      const sms = '【菜鸟驿站】您的申通快递773123456789012已到站，请凭取件码8-2-1024到幸福路菜鸟驿站取件。';
      _mockClipboard(text: sms, copied: copied);

      final fake = _FakeAppState();
      final svc = _FakePackageService();
      await tester.pumpWidget(MaterialApp(
        home: PersonalExtrasPage(state: fake, initialTab: 2, packageService: svc),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('package-paste-clipboard')));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('package-tracking-input')))
            .controller!
            .text,
        '773123456789012',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('package-pickup-code')))
            .controller!
            .text,
        '8-2-1024',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('package-pickup-station')))
            .controller!
            .text,
        '幸福路菜鸟驿站',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('package-carrier-dropdown')),
          matching: find.text('申通'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('package-save')));
      await tester.pumpAndSettle();

      final call = fake.addCalls.single;
      expect(call['pickupCode'], '8-2-1024');
      expect(call['pickupStation'], '幸福路菜鸟驿站');
      expect(call['carrier'], '申通');
      expect(call['phoneTail'], '');

      // 卡片显示取件码胶囊；点击复制并提示。
      final capsule = find.byKey(const ValueKey('package-pickup-copy-pkg_1'));
      expect(capsule, findsOneWidget);
      expect(find.textContaining('取件码 8-2-1024'), findsOneWidget);
      await tester.tap(capsule);
      await tester.pumpAndSettle();
      expect(copied, contains('8-2-1024'));
      expect(find.text('已复制取件码'), findsOneWidget);

      // 卡片展示最新物流。
      expect(find.text('最新物流'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('粘贴纯单号直接填入并识别快递公司', (tester) async {
      _useTallView(tester);
      _mockClipboard(text: 'YT9876543210123');
      final fake = _FakeAppState();
      final svc = _FakePackageService();
      await tester.pumpWidget(MaterialApp(
        home: PersonalExtrasPage(state: fake, initialTab: 2, packageService: svc),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('package-paste-clipboard')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('package-tracking-input')))
            .controller!
            .text,
        'YT9876543210123',
      );
      expect(find.text('已识别快递公司：圆通'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空单号保存被拦截并提示', (tester) async {
      _useTallView(tester);
      final fake = _FakeAppState();
      final svc = _FakePackageService();
      await tester.pumpWidget(MaterialApp(
        home: PersonalExtrasPage(state: fake, initialTab: 2, packageService: svc),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('记快递'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('package-save')));
      await tester.pumpAndSettle();
      expect(find.text('请填写快递单号'), findsOneWidget);
      expect(fake.addCalls, isEmpty);
      expect(find.byKey(const ValueKey('package-tracking-input')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
