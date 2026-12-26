// v1.8 识图 2.0 测试：
//  ① VisionPreprocessService：迭代压缩到 ≤400KB、记录体积/质量、OCR 降级、压缩插件异常降级；
//  ② UniversalScanPage：auto 识别到小票自动进入核对视图（低置信高亮/命中提示）；
//  ③ 小票行增删改后的合计自动校验、不一致拦截、提交 payload 与服务端字段一致；
//  ④ 多图上限 3 张（相册多选截断、再次选图拦截、移除后可补选、多图 ocr_hint 合并）；
//  ⑤「确认入账」404 容错：提示降级且不丢用户编辑；
//  ⑥ 压缩降级 + OCR 不可用时仍可识别。
// 全部通过构造参数注入 fake，不触达相机/相册/ML Kit/网络等真实平台通道。

import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/vision_preprocess_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// 测试替身
// ---------------------------------------------------------------------------

/// 模拟逐级压缩：质量 85 → 900KB，75 → 620KB，≤65 → 360KB（达标）。
/// 断言：对一张 1.2MB 原图应恰好尝试 3 档（85/75/65），最终质量 65、体积 360KB。
Future<Uint8List?> _steppedCompress(
  Uint8List bytes, {
  required int minWidth,
  required int minHeight,
  required int quality,
}) async {
  if (quality >= 85) return Uint8List(900 * 1024);
  if (quality >= 75) return Uint8List(620 * 1024);
  return Uint8List(360 * 1024);
}

/// 1.2MB 的假原图（超过 400KB 阈值，触发压缩）。
Uint8List _bigOriginal() {
  final bytes = Uint8List(1200 * 1024);
  bytes[0] = 0xFF;
  bytes[1] = 0xD8;
  return bytes;
}

/// 1x1 透明 PNG（用于“小图不压缩”场景）。
final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

// 注意：cross_file 的 IO 实现里 `XFile.fromData(name: ...)` 会被忽略，`XFile.name` 取的是 `path` 的最后一段；
// 因此测试里把文件名同时放进 `path`（页面按 `file.name` 展示文件名，见 UniversalScanPage._ScannedImage.displayName）。
XFile _bigXFile(String name) =>
    XFile.fromData(_bigOriginal(), path: name, mimeType: 'image/jpeg');

AppState _scanState() {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  return AppState()
    ..serverUrl = 'http://fake.lifeos.local'
    ..apiKey = 'test-key';
}

Future<void> _pumpScan(
  WidgetTester tester, {
  required AppState state,
  required ScanImagePicker picker,
  required ScanRecognizer recognizer,
  ScanReceiptCommitter? committer,
  VisionPreprocessService? preprocess,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(430, 3200);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: UniversalScanPage(
        state: state,
        preprocessService:
            preprocess ??
            VisionPreprocessService(
              compressFn: _steppedCompress,
              ocrFn: (_, _) async => '永辉超市 合计 47.00',
            ),
        picker: picker,
        recognizer: recognizer,
        receiptCommitter: committer,
      ),
    ),
  );
  await tester.pump();
}

String _fieldText(WidgetTester tester, String key) {
  final tf = tester.widget<TextField>(find.byKey(ValueKey(key)));
  return tf.controller?.text ?? '';
}

Map<String, dynamic> _receiptResponse({
  List<Map<String, dynamic>>? items,
  Map<String, dynamic>? fieldConfidence,
  String? matchedPaymentId,
  List<String>? matchedShoppingIds,
  bool auto = false,
  double subtotal = 47.0,
  double discount = 2.0,
  double paidAmount = 45.0,
}) {
  final receiptItems =
      items ??
      <Map<String, dynamic>>[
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
    'occurred_at': '2025-11-28 18:30',
    'subtotal': subtotal,
    'discount': discount,
    'paid_amount': paidAmount,
    'items': receiptItems,
    if (matchedPaymentId != null) 'matched_payment_event_id': matchedPaymentId,
    if (matchedShoppingIds != null) 'matched_shopping_ids': matchedShoppingIds,
  };
  return <String, dynamic>{
    'kind': auto ? 'auto' : 'receipt',
    if (auto) 'detected_kind': 'receipt',
    'receipt': receipt,
    'fields': <String, dynamic>{
      'merchant': '永辉超市',
      'occurred_at': '2025-11-28 18:30',
      'subtotal': subtotal,
      'discount': discount,
      'paid_amount': paidAmount,
      'items': receiptItems,
    },
    'warnings': <dynamic>['优惠金额为模型推测，请核对'],
    'field_confidence':
        fieldConfidence ??
        <String, dynamic>{
          'merchant': 'high',
          'occurred_at': 'medium',
          'subtotal': 'high',
          'discount': 'high',
          'paid_amount': 'low',
          'items': 'high',
        },
  };
}

// ---------------------------------------------------------------------------
// ① VisionPreprocessService
// ---------------------------------------------------------------------------

void main() {
  group('VisionPreprocessService（端侧压缩 + 可选 OCR）', () {
    test(
      '迭代压缩到 ≤400KB：记录 originalBytes/compressedBytes/quality，并带上 ocrHint',
      () async {
        final qualities = <int>[];
        final dimensions = <int>[];
        final service = VisionPreprocessService(
          compressFn:
              (
                bytes, {
                required int minWidth,
                required int minHeight,
                required int quality,
              }) async {
                qualities.add(quality);
                dimensions.add(minWidth);
                return _steppedCompress(
                  bytes,
                  minWidth: minWidth,
                  minHeight: minHeight,
                  quality: quality,
                );
              },
          ocrFn: (bytes, path) async => '永辉超市\n伊利纯牛奶 2 x 12.50\n实付 45.00',
        );
        final original = _bigOriginal();
        final result = await service.process(
          XFile.fromData(original, name: 'ticket.jpg', mimeType: 'image/jpeg'),
        );

        expect(qualities, <int>[
          85,
          75,
          65,
        ], reason: '质量 85/75 两档仍超 400KB，第 3 档 quality=65 的 360KB 达标即停');
        expect(dimensions, <int>[2048, 1600, 1440]);
        expect(result.degraded, isFalse);
        expect(result.degradedReason, isNull);
        expect(result.originalBytes, 1200 * 1024);
        expect(result.compressedBytes, 360 * 1024);
        expect(result.compressedBytes, lessThanOrEqualTo(kVisionMaxBytes));
        expect(result.withinLimit, isTrue);
        expect(result.quality, 65);
        expect(result.attempts, 3);
        expect(result.mimeType, 'image/jpeg');
        expect(result.bytes.length, 360 * 1024);
        expect(result.ocrHint, contains('伊利纯牛奶'));
        expect(result.hasOcrHint, isTrue);
        expect(result.ocrError, isNull);
        expect(formatVisionKb(result.originalBytes), '1200KB');
        expect(formatVisionKb(result.compressedBytes), '360KB');
        expect(formatVisionKb(kVisionMaxBytes), '400KB');
      },
    );

    test('原图已 ≤400KB：不压缩、不降级，quality=100，仍可提取 OCR', () async {
      var compressCalls = 0;
      final service = VisionPreprocessService(
        compressFn:
            (
              bytes, {
              required int minWidth,
              required int minHeight,
              required int quality,
            }) async {
              compressCalls++;
              return bytes;
            },
        ocrFn: (bytes, path) async => '快递单号 SF1234567890',
      );
      final result = await service.process(
        XFile.fromData(_tinyPng, name: 'small.png', mimeType: 'image/png'),
      );
      expect(compressCalls, 0);
      expect(result.degraded, isFalse);
      expect(result.quality, 100);
      expect(result.attempts, 0);
      expect(result.originalBytes, _tinyPng.length);
      expect(result.compressedBytes, _tinyPng.length);
      expect(result.mimeType, 'image/png');
      expect(result.ocrHint, '快递单号 SF1234567890');
    });

    test('端侧 OCR 抛异常（无 GMS / 引擎未下载）：ocrHint=null，不视为降级', () async {
      final service = VisionPreprocessService(
        compressFn: _steppedCompress,
        ocrFn: (bytes, path) async =>
            throw StateError('TextRecognizer unavailable: no GMS'),
      );
      final result = await service.processBytes(
        _bigOriginal(),
        name: 'a.jpg',
        mimeType: 'image/jpeg',
      );
      expect(result.degraded, isFalse);
      expect(result.withinLimit, isTrue);
      expect(result.compressedBytes, 360 * 1024);
      expect(result.ocrHint, isNull);
      expect(result.hasOcrHint, isFalse);
      expect(result.ocrError, contains('no GMS'));
    });

    test('压缩插件缺失/平台异常：捕获并返回原图 + degraded=true，OCR 仍尽量工作', () async {
      var attempts = 0;
      final service = VisionPreprocessService(
        compressFn:
            (
              bytes, {
              required int minWidth,
              required int minHeight,
              required int quality,
            }) async {
              attempts++;
              throw PlatformException(
                code: 'missing_plugin',
                message: 'FlutterImageCompress not registered on this platform',
              );
            },
        ocrFn: (bytes, path) async => 'OCR on original bytes',
      );
      final original = _bigOriginal();
      final result = await service.processBytes(
        original,
        name: 'ticket.png',
        mimeType: 'image/png',
      );
      expect(attempts, 9, reason: '默认 9 档全部失败后降级');
      expect(result.degraded, isTrue);
      expect(result.degradedReason, isNotNull);
      expect(result.degradedReason, contains('原图上传'));
      expect(
        identical(result.bytes, original) || listEquals(result.bytes, original),
        isTrue,
      );
      expect(result.mimeType, 'image/png', reason: '降级保留原图 MIME');
      expect(result.quality, 100);
      expect(result.originalBytes, original.length);
      expect(result.compressedBytes, original.length);
      expect(result.ocrHint, 'OCR on original bytes');
    });

    test('所有档位都压不到 400KB 以下：返回尝试过的最小结果并标记 degraded', () async {
      final service = VisionPreprocessService(
        steps: const <VisionCompressStep>[
          VisionCompressStep(85, maxDimension: 2048),
          VisionCompressStep(50, maxDimension: 1024),
        ],
        compressFn:
            (
              bytes, {
              required int minWidth,
              required int minHeight,
              required int quality,
            }) async {
              return Uint8List(quality == 85 ? 900 * 1024 : 800 * 1024);
            },
        ocrFn: (bytes, path) async => null,
      );
      final result = await service.processBytes(_bigOriginal(), name: 'x.jpg');
      expect(result.degraded, isTrue);
      expect(result.withinLimit, isFalse);
      expect(result.compressedBytes, 800 * 1024, reason: '取最小的一档 800KB');
      expect(result.quality, 50);
      expect(result.attempts, 2);
      expect(result.ocrHint, isNull);
      expect(result.ocrError, isNull);
    });

    test('空图片字节：抛 VisionPreprocessException', () async {
      final service = VisionPreprocessService(
        compressFn: _steppedCompress,
        ocrFn: (_, _) async => null,
      );
      await expectLater(
        service.processBytes(Uint8List(0)),
        throwsA(isA<VisionPreprocessException>()),
      );
    });
  });

  // -------------------------------------------------------------------------
  // ② auto 识别到小票 → 自动切到小票核对视图
  // -------------------------------------------------------------------------

  group('UniversalScanPage · auto 小票自动进入核对视图', () {
    testWidgets('auto 请求 → detected_kind=receipt → 展示可编辑行/低置信高亮/支付与清单命中提示', (
      tester,
    ) async {
      final state = _scanState();
      final requests = <ScanRecognizeRequest>[];
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async {
          requests.add(req);
          return _receiptResponse(
            auto: true,
            matchedPaymentId: 'txn_pay_001',
            matchedShoppingIds: <String>['shop_1', 'shop_2'],
          );
        },
      );

      // 初始为空态
      expect(find.byKey(const Key('scan_images_empty')), findsOneWidget);
      expect(find.byKey(const Key('scan_submit')), findsOneWidget);
      final submitBtn = tester.widget<FilledButton>(
        find.byKey(const Key('scan_submit')),
      );
      expect(submitBtn.onPressed, isNull, reason: '未选图时不能提交');

      // 相册选图 → 端侧压缩 → 显示压缩后 KB 与 OCR 状态
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scan_image_0')), findsOneWidget);
      final meta =
          tester
              .widget<Text>(find.byKey(const Key('scan_image_meta_0')))
              .data ??
          '';
      expect(meta, contains('1200KB → 360KB'));
      expect(meta, contains('质量 65'));
      expect(
        tester.widget<Text>(find.byKey(const Key('scan_image_ocr_0'))).data,
        contains('端侧 OCR 已提取'),
      );
      expect(find.byKey(const Key('scan_image_degraded_0')), findsNothing);

      // 提交 → kind=auto、images_base64、ocr_hint
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.kind, 'auto');
      expect(req.imagesBase64, hasLength(1));
      expect(req.imagesBase64.single, base64Encode(Uint8List(360 * 1024)));
      expect(req.ocrHint, '永辉超市 合计 47.00');
      expect(req.toJson().containsKey('ocr_hint'), isTrue);
      expect(req.toJson()['kind'], 'auto');

      // 自动切到小票核对视图，并展示 detected_kind
      expect(find.byKey(const Key('scan_receipt_view')), findsOneWidget);
      expect(find.byKey(const Key('scan_result_view')), findsNothing);
      expect(find.byKey(const Key('scan_detected_kind')), findsOneWidget);
      expect(find.textContaining('检测类型：小票'), findsOneWidget);

      // 字段回填
      expect(_fieldText(tester, 'scan_receipt_merchant'), '永辉超市');
      expect(
        _fieldText(tester, 'scan_receipt_occurred_at'),
        '2025-11-28 18:30',
      );
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '47');
      expect(_fieldText(tester, 'scan_receipt_discount'), '2');
      expect(_fieldText(tester, 'scan_receipt_paid'), '45');
      expect(_fieldText(tester, 'scan_receipt_item_name_0'), '伊利纯牛奶');
      expect(_fieldText(tester, 'scan_receipt_item_qty_0'), '2');
      expect(_fieldText(tester, 'scan_receipt_item_unit_price_0'), '12.5');
      expect(_fieldText(tester, 'scan_receipt_item_line_total_0'), '25');
      expect(find.byKey(const Key('scan_receipt_item_1')), findsOneWidget);

      // 低置信高亮提示（paid_amount=low）
      expect(
        find.byKey(const Key('scan_receipt_low_confidence')),
        findsOneWidget,
      );
      expect(find.textContaining('以下字段置信度较低，请重点核对：实付金额'), findsOneWidget);

      // 命中已有支付事件 / 购物清单提示
      expect(
        find.byKey(const Key('scan_receipt_matched_payment')),
        findsOneWidget,
      );
      expect(find.textContaining('不会重复记一笔'), findsOneWidget);
      expect(
        find.byKey(const Key('scan_receipt_matched_shopping')),
        findsOneWidget,
      );
      expect(find.textContaining('命中购物清单 2 项'), findsOneWidget);
      expect(find.byKey(const Key('scan_receipt_shopping_0')), findsOneWidget);
      expect(find.byKey(const Key('scan_receipt_shopping_1')), findsOneWidget);

      // 初始合计一致
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      expect(find.byKey(const Key('scan_receipt_mismatch')), findsNothing);
      final commit = tester.widget<FilledButton>(
        find.byKey(const Key('scan_commit_receipt')),
      );
      expect(commit.onPressed, isNotNull);
    });
  });

  // -------------------------------------------------------------------------
  // ③ 小票行编辑 → 合计校验 → 提交 payload
  // -------------------------------------------------------------------------

  group('UniversalScanPage · 小票核对与提交', () {
    testWidgets('行编辑自动联动 subtotal/paid、增删行、食材开关、不一致拦截、提交 payload 一致', (
      tester,
    ) async {
      final state = _scanState();
      final requests = <ScanRecognizeRequest>[];
      final commits = <Map<String, dynamic>>[];
      var shouldFail = false;
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async {
          requests.add(req);
          return _receiptResponse(
            items: <Map<String, dynamic>>[
              <String, dynamic>{
                'name': '牛奶',
                'qty': '2',
                'unit_price': 10.5,
                'line_total': 21.0,
                'is_food': true,
                'est_shelf_days': 5,
              },
            ],
            fieldConfidence: <String, dynamic>{
              'merchant': 'high',
              'occurred_at': 'high',
              'subtotal': 'high',
              'discount': 'medium',
              'paid_amount': 'high',
              'items': 'high',
            },
            // 服务端返回的合计与商品行一致（2 × 10.5 = 21，无优惠，实付 21）。
            // 页面初值信任服务端金额（不一致会拦截提交，见下方「小计与行合计不一致」用例）；本用例后续
            // 断言「改数量后实付 = 小计」也以优惠初值为 0 为前提。
            subtotal: 21.0,
            discount: 0.0,
            paidAmount: 21.0,
          );
        },
        committer: (payload) async {
          commits.add(Map<String, dynamic>.from(payload));
          if (shouldFail) {
            throw const ScanCommitException(
              '服务端暂未开放小票入账接口（/api/receipts/commit，HTTP 404）。你的编辑结果已完整保留，稍后可重试。',
              statusCode: 404,
              notSupported: true,
            );
          }
          return <String, dynamic>{
            // 服务端按提交的实付金额记一笔新支出（此处回显 payload 的 paid_amount，与入账金额一致）。
            'transaction': <String, dynamic>{
              'id': 'txn_new_1',
              'amount': payload['paid_amount'],
              'created': true,
            },
            'shopping': <String, dynamic>{'marked': 0},
            'pantry': <String, dynamic>{'added': 1},
            'prices': <String, dynamic>{'recorded': 2},
          };
        },
      );

      // 切到小票模式后提交 → kind=receipt
      await tester.tap(find.byKey(const Key('scan_mode_receipt')));
      await tester.pump();
      expect(
        tester
            .widget<ChoiceChip>(find.byKey(const Key('scan_mode_receipt')))
            .selected,
        isTrue,
      );
      await tester.tap(find.byKey(const Key('scan_pick_camera')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(requests.single.kind, 'receipt');
      expect(find.byKey(const Key('scan_receipt_view')), findsOneWidget);

      // 初始（服务端值）
      expect(_fieldText(tester, 'scan_receipt_item_line_total_0'), '21');
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '21');
      expect(_fieldText(tester, 'scan_receipt_paid'), '21');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      expect(
        find.byKey(const Key('scan_receipt_low_confidence')),
        findsNothing,
        reason: '没有 low 字段',
      );

      // 1) 改数量 2 → 3：行小计 21 → 31.5，小计/实付自动联动
      await tester.enterText(
        find.byKey(const Key('scan_receipt_item_qty_0')),
        '3',
      );
      await tester.pump();
      expect(_fieldText(tester, 'scan_receipt_item_line_total_0'), '31.5');
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '31.5');
      expect(_fieldText(tester, 'scan_receipt_paid'), '31.5');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);

      // 改单价 10.5 → 12：行小计 3 x 12 = 36
      await tester.enterText(
        find.byKey(const Key('scan_receipt_item_unit_price_0')),
        '12',
      );
      await tester.pump();
      expect(_fieldText(tester, 'scan_receipt_item_line_total_0'), '36');
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '36');

      // 2) 优惠改为 1.5 → 实付 = 36 - 1.5 = 34.5
      await tester.enterText(
        find.byKey(const Key('scan_receipt_discount')),
        '1.5',
      );
      await tester.pump();
      expect(_fieldText(tester, 'scan_receipt_paid'), '34.5');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);

      // 3) 新增一行：面包 2 x 4.25 = 8.5，非食材
      await tester.tap(find.byKey(const Key('scan_receipt_item_add')));
      await tester.pump();
      expect(find.byKey(const Key('scan_receipt_item_1')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('scan_receipt_item_name_1')),
        '面包',
      );
      await tester.enterText(
        find.byKey(const Key('scan_receipt_item_qty_1')),
        '2',
      );
      await tester.enterText(
        find.byKey(const Key('scan_receipt_item_unit_price_1')),
        '4.25',
      );
      await tester.pump();
      expect(_fieldText(tester, 'scan_receipt_item_line_total_1'), '8.5');
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '44.5');
      expect(_fieldText(tester, 'scan_receipt_paid'), '43');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      await tester.tap(find.byKey(const Key('scan_receipt_item_food_1')));
      await tester.pump();
      expect(
        tester
            .widget<Checkbox>(find.byKey(const Key('scan_receipt_item_food_1')))
            .value,
        isFalse,
      );

      // 4) 再加一行再删除：合计回到 44.5 / 43
      await tester.tap(find.byKey(const Key('scan_receipt_item_add')));
      await tester.pump();
      expect(find.byKey(const Key('scan_receipt_item_2')), findsOneWidget);
      await tester.tap(find.byKey(const Key('scan_receipt_item_remove_2')));
      await tester.pump();
      expect(find.byKey(const Key('scan_receipt_item_2')), findsNothing);
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '44.5');
      expect(_fieldText(tester, 'scan_receipt_paid'), '43');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);

      // 5) 手动把实付改成与「小计 − 优惠」不一致 → 拦截并提示
      await tester.enterText(find.byKey(const Key('scan_receipt_paid')), '50');
      await tester.pump();
      expect(find.byKey(const Key('scan_receipt_mismatch')), findsOneWidget);
      expect(
        find.textContaining('实付 50.00 与小计 − 优惠 43.00 不一致'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNull,
      );
      await tester.tap(
        find.byKey(const Key('scan_commit_receipt')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(commits, isEmpty, reason: '合计不一致时不得提交');

      // 修正实付 → 校验通过，按钮恢复可用
      await tester.enterText(find.byKey(const Key('scan_receipt_paid')), '43');
      await tester.pump();
      expect(find.byKey(const Key('scan_receipt_mismatch')), findsNothing);
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNotNull,
      );
      expect(find.textContaining('商品行合计 44.50'), findsOneWidget);

      // 6) 确认入账：payload 与界面编辑结果逐字段一致
      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(1));
      final payload = commits.single;
      expect(payload['receipt_id'], isA<String>());
      expect((payload['receipt_id'] as String).startsWith('rcpt_'), isTrue);
      expect(payload['merchant'], '永辉超市');
      expect(payload['occurred_at'], '2025-11-28 18:30');
      expect(payload['subtotal'], 44.5);
      expect(payload['discount'], 1.5);
      expect(payload['paid_amount'], 43.0);
      expect(
        payload.containsKey('matched_payment_event_id'),
        isFalse,
        reason: '未命中支付事件时不携带该字段',
      );
      expect(payload['matched_shopping_ids'], isEmpty);
      final items = payload['items'] as List<dynamic>;
      expect(items, hasLength(2));
      expect(items[0], <String, dynamic>{
        'name': '牛奶',
        'qty': '3',
        'unit_price': 12.0,
        'line_total': 36.0,
        'is_food': true,
        'est_shelf_days': 5,
      });
      expect(items[1], <String, dynamic>{
        'name': '面包',
        'qty': '2',
        'unit_price': 4.25,
        'line_total': 8.5,
        'is_food': false,
        'est_shelf_days': null,
      });

      // 成功态
      expect(find.byKey(const Key('scan_commit_success')), findsOneWidget);
      expect(find.textContaining('已记一笔支出 ¥43.00'), findsOneWidget);
      expect(find.textContaining('购物清单已勾选 0 项'), findsOneWidget);
      expect(find.textContaining('食材入冰箱 1 项'), findsOneWidget);
      expect(find.textContaining('记录商品价格 2 条'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNull,
      );
      expect(find.text('已入账'), findsOneWidget);

      // 7) 服务端 404（路由未开放）容错：提示降级，且用户编辑结果完整保留、可再次提交
      shouldFail = true;
      // 修改商户以验证失败后编辑不丢
      await tester.enterText(
        find.byKey(const Key('scan_receipt_merchant')),
        '永辉超市（旗舰店）',
      );
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNotNull,
        reason: '入账后再次编辑可重新提交（幂等键不变）',
      );
      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(2));
      expect(
        commits[1]['receipt_id'],
        payload['receipt_id'],
        reason: '同一张小票重试保持同一幂等键',
      );
      expect(commits[1]['merchant'], '永辉超市（旗舰店）');

      expect(find.byKey(const Key('scan_commit_error')), findsOneWidget);
      expect(find.textContaining('服务端暂未开放小票入账接口'), findsOneWidget);
      expect(find.textContaining('编辑均已保留'), findsOneWidget);
      // 用户编辑完整保留
      expect(find.byKey(const Key('scan_receipt_view')), findsOneWidget);
      expect(_fieldText(tester, 'scan_receipt_merchant'), '永辉超市（旗舰店）');
      expect(_fieldText(tester, 'scan_receipt_item_qty_0'), '3');
      expect(_fieldText(tester, 'scan_receipt_item_unit_price_0'), '12');
      expect(_fieldText(tester, 'scan_receipt_item_name_1'), '面包');
      expect(
        tester
            .widget<Checkbox>(find.byKey(const Key('scan_receipt_item_food_1')))
            .value,
        isFalse,
      );
      expect(_fieldText(tester, 'scan_receipt_subtotal'), '44.5');
      expect(_fieldText(tester, 'scan_receipt_discount'), '1.5');
      expect(_fieldText(tester, 'scan_receipt_paid'), '43');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      expect(find.byKey(const Key('scan_commit_success')), findsNothing);
      expect(find.text('确认入账'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNotNull,
      );
    });

    testWidgets('命中已有支付事件：默认勾选关联（不带新流水字段），取消勾选后仍关联购物清单勾选项', (tester) async {
      final state = _scanState();
      final commits = <Map<String, dynamic>>[];
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async => _receiptResponse(
          matchedPaymentId: 'txn_pay_777',
          matchedShoppingIds: <String>['shop_a', 'shop_b'],
          fieldConfidence: <String, dynamic>{
            'merchant': 'high',
            'paid_amount': 'high',
            'items': 'high',
          },
        ),
        committer: (payload) async {
          commits.add(Map<String, dynamic>.from(payload));
          return <String, dynamic>{
            'transaction': <String, dynamic>{
              'id': 'txn_pay_777',
              'amount': 45.0,
              'linked': true,
            },
            'shopping': <String, dynamic>{'marked': 1},
          };
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('scan_receipt_matched_payment')),
        findsOneWidget,
      );

      // 默认：关联支付事件 + 两个清单项均勾选
      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(1));
      expect(commits[0]['matched_payment_event_id'], 'txn_pay_777');
      expect(commits[0]['matched_shopping_ids'], <String>['shop_a', 'shop_b']);
      expect(find.textContaining('已关联到现有支付事件，未重复记账 ¥45.00'), findsOneWidget);
      expect(find.textContaining('购物清单已勾选 1 项'), findsOneWidget);

      // 取消关联支付事件 + 取消勾选 shop_b，再提交（同 receipt_id）
      await tester.tap(find.byKey(const Key('scan_receipt_link_payment')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('scan_receipt_shopping_1')));
      await tester.pump();
      expect(find.textContaining('已取消关联：确认入账将按「新支出」记一笔实付金额流水'), findsOneWidget);
      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(2));
      expect(commits[1]['receipt_id'], commits[0]['receipt_id']);
      expect(commits[1].containsKey('matched_payment_event_id'), isFalse);
      expect(commits[1]['matched_shopping_ids'], <String>['shop_a']);
    });

    testWidgets('优惠为空/为 0 时实付=小计；小计被手动改到与行合计不一致时拦截并提示', (tester) async {
      final state = _scanState();
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async => _receiptResponse(
          items: <Map<String, dynamic>>[
            <String, dynamic>{
              'name': '鸡蛋',
              'qty': '1',
              'unit_price': 30.0,
              'line_total': 30.0,
              'is_food': true,
              'est_shelf_days': 30,
            },
          ],
          fieldConfidence: <String, dynamic>{
            'merchant': 'high',
            'paid_amount': 'high',
            'items': 'high',
          },
        ),
        committer: (payload) async => <String, dynamic>{
          'transaction': <String, dynamic>{
            'amount': payload['paid_amount'],
            'created': true,
          },
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      // 服务端给出 sub=47 discount=2 paid=45，但唯一商品行合计 30 → 初始即不一致被拦截
      expect(find.byKey(const Key('scan_receipt_mismatch')), findsOneWidget);
      expect(find.textContaining('小计 47.00 与商品行合计 30.00 不一致'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNull,
      );

      // 手动把小计改为 30（行合计），实付自动联动为 30 - 2 = 28 → 通过
      await tester.enterText(
        find.byKey(const Key('scan_receipt_subtotal')),
        '30',
      );
      await tester.pump();
      expect(_fieldText(tester, 'scan_receipt_paid'), '28');
      expect(find.byKey(const Key('scan_receipt_totals_ok')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNotNull,
      );
    });
  });

  // -------------------------------------------------------------------------
  // ④ 多图上限 3 张
  // -------------------------------------------------------------------------

  group('UniversalScanPage · 多图上限 3 张', () {
    testWidgets('相册一次选 5 张只保留前 3 张；满 3 张再选被拦截；移除后可补选；多图 ocr_hint 合并提交', (
      tester,
    ) async {
      final state = _scanState();
      var ocrSeq = 0;
      final pickCalls = <ImageSource>[];
      final galleryBatches = <List<XFile>>[
        <XFile>[for (var i = 1; i <= 5; i++) _bigXFile('img$i.jpg')],
        <XFile>[_bigXFile('img6.jpg'), _bigXFile('img7.jpg')],
      ];
      final requests = <ScanRecognizeRequest>[];
      await _pumpScan(
        tester,
        state: state,
        preprocess: VisionPreprocessService(
          compressFn: _steppedCompress,
          ocrFn: (bytes, path) async => 'HINT${++ocrSeq}',
        ),
        picker: (source) async {
          pickCalls.add(source);
          if (source == ImageSource.camera) return <XFile>[];
          return galleryBatches.removeAt(0);
        },
        recognizer: (req) async {
          requests.add(req);
          return <String, dynamic>{
            'kind': 'auto',
            'detected_kind': 'package',
            'fields': <String, dynamic>{
              'carrier': '顺丰速运',
              'tracking_no': 'SF1234567890',
              'status': '运输中',
            },
            'warnings': <dynamic>[],
          };
        },
      );

      // 一次多选 5 张 → 只保留前 3 张
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      expect(pickCalls, <ImageSource>[ImageSource.gallery]);
      expect(find.text('待识别图片（3/3）'), findsOneWidget);
      expect(find.byKey(const Key('scan_image_0')), findsOneWidget);
      expect(find.byKey(const Key('scan_image_1')), findsOneWidget);
      expect(find.byKey(const Key('scan_image_2')), findsOneWidget);
      expect(find.byKey(const Key('scan_image_3')), findsNothing);
      expect(find.text('img1.jpg'), findsOneWidget);
      expect(find.text('img3.jpg'), findsOneWidget);
      expect(find.text('img5.jpg'), findsNothing);
      // 只对保留的 3 张做预处理与 OCR
      expect(ocrSeq, 3);
      expect(find.textContaining('端侧 OCR 已提取 5 字'), findsNWidgets(3));

      // 已满 3 张：再次点相册不会再调 picker，也不会追加
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      expect(pickCalls, hasLength(1), reason: '满 3 张时直接拦截，不打开选择器');
      expect(find.text('待识别图片（3/3）'), findsOneWidget);
      expect(find.byKey(const Key('scan_image_3')), findsNothing);

      // 移除第 2 张（img2）→ 剩 2 张
      await tester.tap(find.byKey(const Key('scan_remove_image_1')));
      await tester.pumpAndSettle();
      expect(find.text('待识别图片（2/3）'), findsOneWidget);
      expect(find.text('img2.jpg'), findsNothing);
      expect(find.text('img1.jpg'), findsOneWidget);
      expect(find.text('img3.jpg'), findsOneWidget);

      // 再选 2 张 → 只有 1 个名额，保留 img6
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      expect(pickCalls, hasLength(2));
      expect(find.text('待识别图片（3/3）'), findsOneWidget);
      expect(find.text('img1.jpg'), findsOneWidget);
      expect(find.text('img3.jpg'), findsOneWidget);
      expect(find.text('img6.jpg'), findsOneWidget);
      expect(find.text('img7.jpg'), findsNothing);

      // 提交：3 张图、ocr_hint 为剩余三张（HINT1/HINT3/HINT4）的合并
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(requests, hasLength(1));
      final req = requests.single;
      expect(req.kind, 'auto');
      expect(req.imagesBase64, hasLength(3));
      for (final b64 in req.imagesBase64) {
        expect(b64, base64Encode(Uint8List(360 * 1024)));
      }
      expect(req.ocrHint, 'HINT1\n\nHINT3\n\nHINT4');

      // 非小票 auto 结果：字段列表 + 对应动作按钮（快递）
      expect(find.byKey(const Key('scan_result_view')), findsOneWidget);
      expect(find.byKey(const Key('scan_receipt_view')), findsNothing);
      expect(find.textContaining('检测类型：快递包裹'), findsOneWidget);
      expect(find.byKey(const Key('scan_field_carrier')), findsOneWidget);
      expect(find.text('顺丰速运'), findsOneWidget);
      expect(find.text('SF1234567890'), findsOneWidget);
      expect(find.byKey(const Key('scan_action_package')), findsOneWidget);
      expect(find.text('查看我的包裹'), findsOneWidget);
      expect(find.byKey(const Key('scan_action_exam')), findsNothing);
      expect(find.byKey(const Key('scan_reset')), findsOneWidget);

      // 重新拍一张：清空图片与结果，回到空态
      await tester.tap(find.byKey(const Key('scan_reset')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scan_images_empty')), findsOneWidget);
      expect(find.byKey(const Key('scan_result_view')), findsNothing);
      expect(find.text('待识别图片（0/3）'), findsOneWidget);
    });

    testWidgets('auto 识别到课表：展示字段与明细列表 + 「查看课程表」动作按钮', (tester) async {
      final state = _scanState();
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('timetable.jpg')],
        recognizer: (req) async => <String, dynamic>{
          'kind': 'auto',
          'detected_kind': 'exam',
          'fields': <String, dynamic>{
            'school': '示例大学',
            'semester': '2025-2026 秋',
            'week': 12,
          },
          'items': <dynamic>[
            <String, dynamic>{
              'name': '高等数学',
              'day': '周一',
              'time': '08:00-09:40',
              'location': 'A101',
            },
            <String, dynamic>{
              'name': '大学英语',
              'day': '周三',
              'time': '10:00-11:40',
              'location': 'B203',
            },
          ],
          'warnings': <dynamic>[],
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(find.textContaining('检测类型：课表'), findsOneWidget);
      expect(find.text('示例大学'), findsOneWidget);
      expect(find.text('2025-2026 秋'), findsOneWidget);
      expect(find.byKey(const Key('scan_item_0')), findsOneWidget);
      expect(find.text('高等数学'), findsOneWidget);
      expect(find.textContaining('高等数学'), findsWidgets);
      expect(find.text('大学英语'), findsOneWidget);
      expect(find.byKey(const Key('scan_action_exam')), findsOneWidget);
      expect(find.text('查看课程表'), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // ⑥ 压缩降级 + OCR 不可用
  // -------------------------------------------------------------------------

  group('UniversalScanPage · 端侧降级提示', () {
    testWidgets('压缩插件异常 + OCR 不可用 → fail-closed：保留本机图片与降级/受阻提示，不发起云端识别', (
      tester,
    ) async {
      final state = _scanState();
      final requests = <ScanRecognizeRequest>[];
      final original = _bigOriginal();
      await _pumpScan(
        tester,
        state: state,
        preprocess: VisionPreprocessService(
          compressFn:
              (
                bytes, {
                required int minWidth,
                required int minHeight,
                required int quality,
              }) async {
                throw PlatformException(
                  code: 'missing_plugin',
                  message: 'FlutterImageCompress unavailable',
                );
              },
          ocrFn: (bytes, path) async => throw StateError('no GMS'),
        ),
        picker: (source) async => <XFile>[
          XFile.fromData(original, name: 'big.jpg', mimeType: 'image/jpeg'),
        ],
        recognizer: (req) async {
          requests.add(req);
          return <String, dynamic>{
            'kind': 'auto',
            'detected_kind': 'exam',
            'fields': <String, dynamic>{'school': '示例大学'},
            'items': <dynamic>[
              <String, dynamic>{'name': '线性代数', 'day': '周二'},
            ],
          };
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('scan_image_0')), findsOneWidget);
      expect(find.byKey(const Key('scan_image_degraded_0')), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('scan_image_degraded_0')))
            .data,
        contains('降级'),
      );
      expect(
        tester
            .widget<Text>(find.byKey(const Key('scan_image_degraded_0')))
            .data,
        contains('原图上传'),
      );
      final meta =
          tester
              .widget<Text>(find.byKey(const Key('scan_image_meta_0')))
              .data ??
          '';
      expect(meta, contains('1200KB → 1200KB'));
      expect(meta, contains('质量 100'));
      expect(
        tester.widget<Text>(find.byKey(const Key('scan_image_ocr_0'))).data,
        '端侧 OCR 不可用，图片仅在本机保留，不会上传云端',
      );
      expect(
        find.byKey(const Key('scan_image_blocked_0')),
        findsOneWidget,
        reason: 'OCR 不可用就无法判定图片内容，必须按受限图片展示',
      );
      expect(
        find.textContaining('无法确认图片内容'),
        findsWidgets,
        reason: '应给出无法判定原因的明确中文提示',
      );

      // §6.2 fail-closed：OCR 不可用时绝不调用云端识图接口；本机图片仍保留，供手动录入。
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(requests, isEmpty, reason: 'OCR 不可用时识别接口一次都不能被调用');
      expect(find.byKey(const Key('scan_image_0')), findsOneWidget);
      expect(find.byKey(const Key('scan_error')), findsOneWidget);
      expect(find.textContaining('图片不会上传云端'), findsWidgets);
      expect(find.byKey(const Key('scan_result')), findsNothing);
      expect(find.byKey(const Key('scan_receipt_view')), findsNothing);
      // 本机手动替代路径仍可用：右上角「图片取字」只在本机 OCR，不请求云端。
      expect(find.byTooltip('图片取字'), findsOneWidget);
      expect(find.textContaining('手动录入'), findsWidgets);
    });

    testWidgets('识别接口报错：展示错误横幅、保留已选图片，重试成功后正常出结果', (tester) async {
      final state = _scanState();
      var calls = 0;
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async {
          calls++;
          if (calls == 1) {
            throw const ScanRecognizeException(
              '服务端尚未配置大模型密钥，暂不可识图',
              statusCode: 503,
            );
          }
          return _receiptResponse(
            auto: true,
            fieldConfidence: <String, dynamic>{
              'merchant': 'high',
              'paid_amount': 'high',
              'items': 'high',
            },
          );
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scan_error')), findsOneWidget);
      expect(find.textContaining('服务端尚未配置大模型密钥'), findsOneWidget);
      expect(
        find.byKey(const Key('scan_image_0')),
        findsOneWidget,
        reason: '失败后已选图片保留，便于直接重试',
      );
      expect(find.byKey(const Key('scan_receipt_view')), findsNothing);

      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.byKey(const Key('scan_error')), findsNothing);
      expect(find.byKey(const Key('scan_receipt_view')), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // ⑦ 服务端「一拍四联」partial 回执：不误报已入账、可重试、编辑保留
  // -------------------------------------------------------------------------

  group('UniversalScanPage · partial 回执', () {
    testWidgets('部分步骤失败时提示未完成且按钮可再次提交；重试 completed 后才显示已入账', (tester) async {
      final state = _scanState();
      final commits = <Map<String, dynamic>>[];
      await _pumpScan(
        tester,
        state: state,
        picker: (source) async => <XFile>[_bigXFile('receipt.jpg')],
        recognizer: (req) async => _receiptResponse(
          fieldConfidence: <String, dynamic>{
            'merchant': 'high',
            'paid_amount': 'high',
            'items': 'high',
          },
        ),
        committer: (payload) async {
          commits.add(Map<String, dynamic>.from(payload));
          if (commits.length == 1) {
            return <String, dynamic>{
              'receipt_id': payload['receipt_id'],
              'ok': false,
              'status': 'partial',
              'completed_steps': <String>['transaction', 'shopping'],
              'pending_steps': <String>['pantry', 'prices'],
              'idempotent': false,
              'transaction': <String, dynamic>{
                'ok': true,
                'action': 'created',
                'amount': 45.0,
                'created': true,
              },
              'shopping': <String, dynamic>{
                'ok': true,
                'action': 'linked',
                'marked': 1,
              },
              'pantry': <String, dynamic>{
                'ok': false,
                'action': 'failed',
                'error': <String, dynamic>{
                  'code': 'internal',
                  'message': '冰箱表写入超时',
                },
              },
              'prices': <String, dynamic>{
                'ok': false,
                'action': 'failed',
                'error': <String, dynamic>{
                  'code': 'internal',
                  'message': '价格表写入超时',
                },
              },
            };
          }
          return <String, dynamic>{
            'receipt_id': payload['receipt_id'],
            'ok': true,
            'status': 'completed',
            'idempotent': true,
            'transaction': <String, dynamic>{
              'ok': true,
              'action': 'created',
              'amount': 45.0,
              'created': true,
            },
            'shopping': <String, dynamic>{
              'ok': true,
              'action': 'linked',
              'marked': 1,
            },
          };
        },
      );
      await tester.tap(find.byKey(const Key('scan_pick_gallery')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('scan_submit')));
      await tester.pumpAndSettle();

      // 先改一行商品名：验证 partial 之后用户的编辑仍被保留
      await tester.enterText(
        find.byKey(const ValueKey('scan_receipt_item_name_0')),
        '伊利纯牛奶（大盒）',
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(1));
      expect(
        find.byKey(const Key('scan_commit_success')),
        findsNothing,
        reason: 'partial 不能显示「已入账」',
      );
      expect(find.byKey(const Key('scan_commit_error')), findsOneWidget);
      final errText = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(const Key('scan_commit_error')),
              matching: find.byType(Text),
            ),
          )
          .map((t) => t.data ?? '')
          .join('|');
      expect(errText, contains('未完成入账'));
      expect(errText, contains('食材入冰箱失败（冰箱表写入超时）'));
      expect(errText, contains('记录商品价格失败（价格表写入超时）'));
      expect(errText, contains('再次点「确认入账」只会重试食材入冰箱、记录商品价格'));
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNotNull,
        reason: 'partial 后按钮保持可用，便于按同一 receipt_id 幂等重试',
      );
      expect(
        _fieldText(tester, 'scan_receipt_item_name_0'),
        '伊利纯牛奶（大盒）',
        reason: 'partial 不清空用户编辑',
      );

      // 重试：同一 receipt_id、保留编辑；completed 后才显示已入账并锁按钮
      await tester.tap(find.byKey(const Key('scan_commit_receipt')));
      await tester.pumpAndSettle();
      expect(commits, hasLength(2));
      expect(commits[1]['receipt_id'], commits[0]['receipt_id']);
      expect((commits[1]['items'] as List).first['name'], '伊利纯牛奶（大盒）');
      expect(find.byKey(const Key('scan_commit_error')), findsNothing);
      expect(find.byKey(const Key('scan_commit_success')), findsOneWidget);
      expect(find.textContaining('已记一笔支出 ¥45.00'), findsOneWidget);
      expect(find.textContaining('购物清单已勾选 1 项'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('scan_commit_receipt')))
            .onPressed,
        isNull,
        reason: 'completed 后锁按钮防重复提交',
      );
    });
  });
}
