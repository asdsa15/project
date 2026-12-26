// LifeOS v1.9 转账识别与 LLM 文本兜底 —— 本机待核对通知（review_queue_json）测试。
//
// 覆盖：
//  - 纯逻辑：待核对原因文案、摘要脱敏、缓存/原生队列合并去重、parse-text 响应解析、
//    parse-text 请求文本构造；
//  - NativePaymentReviewService（http MockClient + 注入 drain/ack）：AI 识别请求体/响应解析/错误映射、
//    drain 合并持久化、ack 移除缓存、drain 异常容错；
//  - PaymentInboxPage 本机待核对专区：渲染/计数/脱敏摘要/预填金额与方向、AI 识别回填与建议徽标、
//    确认入账调用 resolvePaymentReview、非法金额/缺方向校验、忽略、无 AppState 时确认提示错误；
//  - AppState v1.9 方法：syncPendingPaymentReviews 合并与持久化、dismissPaymentReview ack+移除、
//    resolvePaymentReview 参数校验。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/payment_inbox_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _reviewRow({
  String id = 'rv-1',
  String kind = 'transfer',
  String reason = 'unparsed',
  String title = '张三',
  String rawSummary = '[转账] 张三 向你转账 128.50 元 手机号 13800138000',
  int? amountCents,
  String? direction,
  String occurredAt = '2026-12-21T10:00:00+08:00',
}) =>
    <String, dynamic>{
      'review_id': id,
      'dedup_hash': 'dedup-$id',
      'kind': kind,
      'reason': reason,
      'package_name': 'com.tencent.mm',
      'channel': 'wechat',
      'title': title,
      'raw_summary': rawSummary,
      'amount_cents': amountCents,
      'direction': direction,
      'type': null,
      'occurred_at': occurredAt,
      'post_time': 1766282400000,
      'rule_version': 'payment-rules-2026.12.21.1',
    };

http.Response _jsonResponse(Object body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

/// 假离线入账接口（服务端收件箱列表为空即可，本测试聚焦本机待核对专区）。
class _FakeInboxApi implements PaymentInboxApi {
  @override
  Future<List<PaymentEventItem>> listInbox({String status = 'pending', String? kind, int limit = 100}) async => const [];

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) => throw UnimplementedError();

  @override
  Future<PaymentEventItem> ignoreEvent(String id) => throw UnimplementedError();

  @override
  Future<bool> deleteEvent(String id) => throw UnimplementedError();
}

class _FakeReviewApi implements NativePaymentReviewApi {
  _FakeReviewApi(List<Map<String, dynamic>> initial)
      : items = initial.map((e) => Map<String, dynamic>.from(e)).toList();

  List<Map<String, dynamic>> items;
  final List<String> ackCalls = [];
  final List<String> aiReviewIds = [];
  int loadCalls = 0;
  PaymentAiParseResult? aiResult;
  Object? aiError;

  @override
  Future<List<Map<String, dynamic>>> loadLocalReviews() async {
    loadCalls++;
    return items.map((e) => Map<String, dynamic>.from(e)).toList();
  }

  @override
  Future<void> ackReview(String reviewId) async {
    ackCalls.add(reviewId);
    items = items.where((e) => paymentReviewIdOf(e) != reviewId).toList();
  }

  @override
  Future<PaymentAiParseResult> aiParseReview(Map<String, dynamic> review) async {
    aiReviewIds.add(paymentReviewIdOf(review));
    if (aiError != null) throw aiError!;
    return aiResult ??
        const PaymentAiParseResult(
          kind: 'transfer',
          direction: 'income',
          amountCents: 12850,
          counterparty: '李四',
          category: '转账',
          note: '收到转账',
          confidence: 0.88,
        );
  }
}

/// 假 AppState：覆盖本机待核对相关方法，记录调用并模拟状态迁移（不发网络/不读写真实账本）。
class _FakeAppState extends AppState {
  _FakeAppState(List<Map<String, dynamic>> initial) {
    paymentReviews = initial.map((e) => Map<String, dynamic>.from(e)).toList();
  }

  final List<({String id, double amount, String type, String? kind, String? category, String? note, DateTime? occurredAt})>
      resolveCalls = [];
  final List<String> dismissCalls = [];
  String? lastCategorySource;
  int syncCalls = 0;
  PaymentAiParseResult? aiResult;
  Object? aiError;

  @override
  Future<int> syncPendingPaymentReviews() async {
    syncCalls++;
    return paymentReviews.length;
  }

  @override
  Future<PaymentAiParseResult> aiParsePaymentReview(Map<String, dynamic> review) async {
    if (aiError != null) throw aiError!;
    return aiResult ??
        const PaymentAiParseResult(
          kind: 'transfer',
          direction: 'income',
          amountCents: 12850,
          counterparty: '李四',
          category: '转账',
          note: '收到转账',
          confidence: 0.88,
        );
  }

  @override
  Future<void> resolvePaymentReview(
    String reviewId, {
    required double amount,
    required String type,
    String? kind,
    String? category,
    String? note,
    String? categorySource,
    DateTime? occurredAt,
  }) async {
    resolveCalls.add((
      id: reviewId,
      amount: amount,
      type: type,
      kind: kind,
      category: category,
      note: note,
      occurredAt: occurredAt,
    ));
    lastCategorySource = categorySource;
    paymentReviews = paymentReviews.where((e) => paymentReviewIdOf(e) != reviewId).toList();
    notifyListeners();
  }

  @override
  Future<void> dismissPaymentReview(String reviewId) async {
    dismissCalls.add(reviewId);
    paymentReviews = paymentReviews.where((e) => paymentReviewIdOf(e) != reviewId).toList();
    notifyListeners();
  }
}

Widget _app({
  required PaymentInboxApi inbox,
  NativePaymentReviewApi? reviewApi,
  AppState? state,
}) =>
    MaterialApp(
      home: PaymentInboxPage(service: inbox, reviewApi: reviewApi, state: state),
    );

Future<void> _settleSnack(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

void main() {
  group('纯逻辑：待核对原因 / 摘要脱敏 / 队列合并 / AI 响应解析', () {
    test('localPaymentReviewReasonLabel 三种原因与兜底', () {
      expect(localPaymentReviewReasonLabel('unparsed'), '未能识别');
      expect(localPaymentReviewReasonLabel('ambiguous_direction'), '方向需确认');
      expect(localPaymentReviewReasonLabel('no_amount'), '缺少金额');
      expect(localPaymentReviewReasonLabel('other'), '需人工核对');
      expect(localPaymentReviewReasonLabel(null), '需人工核对');
    });

    test('maskPaymentSummary 长数字串打码、压缩空白、限长', () {
      expect(maskPaymentSummary('手机号 13800138000 转账 100.00 元'), '手机号 13****00 转账 100.00 元');
      expect(maskPaymentSummary('卡号 6222021234567890123'), '卡号 62****23');
      expect(maskPaymentSummary('金额 1234 元'), '金额 1234 元', reason: '4 位数字不达打码阈值');
      expect(maskPaymentSummary('  多  空格\n换行  '), '多 空格 换行');
      expect(maskPaymentSummary(''), '');
      expect(maskPaymentSummary(null), '');
      expect(maskPaymentSummary('x' * 260).length, 200);
    });

    test('normalizePaymentReviews 只保留含 review_id 的条目并统一键名', () {
      final list = normalizePaymentReviews([
        {'reviewId': 'a', 'title': 'A'},
        {'id': 'b'},
        {'title': '无 id'},
        'not-map',
      ]);
      expect(list.map((e) => e['review_id']).toList(), ['a', 'b']);
      expect(normalizePaymentReviews('not json'), isEmpty);
      expect(normalizePaymentReviews('[{"review_id":"x"}]').single['review_id'], 'x');
    });

    test('mergePaymentReviews：原生新项在前、同 id 新字段覆盖、缓存独有项保留', () {
      final cached = [
        _reviewRow(id: 'cached-1', title: '缓存'),
        _reviewRow(id: 'both', title: '旧标题'),
      ];
      final incoming = [
        _reviewRow(id: 'both', title: '新标题'),
        _reviewRow(id: 'new-1', title: '新通知'),
      ];
      final merged = mergePaymentReviews(cached, incoming);
      expect(merged.map((e) => e['review_id']).toList(), ['both', 'new-1', 'cached-1']);
      expect(merged.first['title'], '新标题');
      expect(merged[2]['title'], '缓存');
      expect(mergePaymentReviews(const [], incoming).length, 2);
      expect(mergePaymentReviews(cached, const []).length, 2);
    });

    test('buildPaymentReviewParseText 组合标题与摘要、去重、截断 800 字', () {
      expect(
        buildPaymentReviewParseText({'title': '张三', 'raw_summary': '[转账] 100.00'}),
        '张三\n[转账] 100.00',
      );
      expect(
        buildPaymentReviewParseText({'title': '张三', 'raw_summary': '张三 向你转账 100.00'}),
        '张三 向你转账 100.00',
        reason: '摘要已包含标题时不重复拼标题',
      );
      expect(buildPaymentReviewParseText({'title': '仅有标题'}), '仅有标题');
      expect(buildPaymentReviewParseText({}), '');
      expect(buildPaymentReviewParseText({'title': 't', 'raw_summary': 'x' * 900}).length, 800);
    });

    test('PaymentAiParseResult.tryFromResponse 解析 fields/confidence/warnings 并容错', () {
      final ok = PaymentAiParseResult.tryFromResponse({
        'ok': true,
        'fields': {
          'kind': 'transfer',
          'direction': 'income',
          'amount_cents': 12850,
          'counterparty': ' 李四 ',
          'category': '转账',
          'note': '收到转账',
          'occurred_at': '2026-12-21T01:15:00.000Z',
        },
        'confidence': 0.88,
        'warnings': ['a'],
        'model': 'mock-model',
        'source': 'llm',
        'requires_confirmation': true,
      });
      expect(ok, isNotNull);
      expect(ok!.kind, 'transfer');
      expect(ok.direction, 'income');
      expect(ok.amountCents, 12850);
      expect(ok.counterparty, '李四');
      expect(ok.category, '转账');
      expect(ok.note, '收到转账');
      expect(ok.occurredAt, '2026-12-21T01:15:00.000Z');
      expect(ok.confidence, 0.88);
      expect(ok.confidencePercent, 88);
      expect(ok.warnings, ['a']);
      expect(ok.model, 'mock-model');
      expect(ok.source, 'llm');

      // 非法/缺省值容错
      final loose = PaymentAiParseResult.tryFromResponse({
        'ok': true,
        'fields': {'kind': 'weird', 'direction': 'refund', 'amount_cents': '250', 'category': '', 'counterparty': null},
        'confidence': 1.9,
        'warnings': 'oops',
      });
      expect(loose, isNotNull);
      expect(loose!.kind, 'payment');
      expect(loose.direction, 'unknown');
      expect(loose.amountCents, 250);
      expect(loose.confidence, 1.0);
      expect(loose.warnings, isEmpty);
      expect(loose.effectiveCategory, '其他');
      expect(loose.category, '');

      expect(PaymentAiParseResult.tryFromResponse(null), isNull);
      expect(PaymentAiParseResult.tryFromResponse({'ok': false, 'fields': {}}), isNull);
      expect(PaymentAiParseResult.tryFromResponse({'ok': true, 'fields': 'oops'}), isNull);
      expect(PaymentAiParseResult.tryFromResponse('oops'), isNull);
    });
  });

  group('NativePaymentReviewService（MockClient + 注入 drain/ack）', () {
    test('aiParseReview：POST /api/payment-events/parse-text，带文本与 X-API-Key，解析建议字段', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({
          'ok': true,
          'fields': {
            'kind': 'transfer',
            'direction': 'income',
            'amount_cents': 12850,
            'counterparty': '李四',
            'category': '转账',
            'note': '收到转账',
            'occurred_at': '2026-12-21T01:15:00.000Z',
          },
          'confidence': 0.88,
          'warnings': <String>[],
          'model': 'mock-model',
          'usage': {'prompt_tokens': 50, 'completion_tokens': 30, 'total_tokens': 80},
          'source': 'llm',
          'requires_confirmation': true,
        });
      });
      final svc = NativePaymentReviewService(
        client: client,
        configLoader: () async => (baseUrl: 'https://example.test/', apiKey: 'k-1'),
      );
      final res = await svc.aiParseReview(_reviewRow());
      expect(captured.method, 'POST');
      expect(captured.url.toString(), 'https://example.test/api/payment-events/parse-text');
      expect(captured.headers['X-API-Key'], 'k-1');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      // 摘要已包含标题「张三」，不重复拼接标题；AI 出站前手机号在设备端脱敏，
      // 原文不得离开设备（见 ai_boundary_guard.scrubClientPickupCredentials）。
      expect(body['text'], '[转账] 张三 向你转账 128.50 元 手机号 [手机号已脱敏]');
      expect(captured.body.contains('13800138000'), isFalse, reason: '手机号原文不得出站');
      expect(res.kind, 'transfer');
      expect(res.direction, 'income');
      expect(res.amountCents, 12850);
      expect(res.counterparty, '李四');
      expect(res.category, '转账');
      expect(res.confidence, 0.88);
      expect(res.model, 'mock-model');
    });

    test('aiParseReview：503 未配置透传中文提示；响应缺 fields → 502；空文本不请求', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (calls == 1) {
          return _jsonResponse({
            'error': 'llm_not_configured',
            'message': '服务端尚未配置大模型密钥，暂不可使用 AI 识别通知文本',
          }, 503);
        }
        return _jsonResponse({'ok': true, 'fields': 'oops'});
      });
      final svc = NativePaymentReviewService(
        client: client,
        configLoader: () async => (baseUrl: 'https://example.test', apiKey: 'k'),
      );
      await expectLater(
        svc.aiParseReview(_reviewRow()),
        throwsA(isA<PaymentInboxApiException>()
            .having((e) => e.statusCode, 'statusCode', 503)
            .having((e) => e.message, 'message', contains('尚未配置大模型'))),
      );
      await expectLater(
        svc.aiParseReview(_reviewRow()),
        throwsA(isA<PaymentInboxApiException>()
            .having((e) => e.statusCode, 'statusCode', 502)
            .having((e) => e.message, 'message', contains('无法解析'))),
      );
      final before = calls;
      await expectLater(
        svc.aiParseReview({'title': '  ', 'raw_summary': ''}),
        throwsA(isA<PaymentInboxApiException>().having((e) => e.statusCode, 'statusCode', 400)),
      );
      expect(calls, before, reason: '空文本不应发起请求');
    });

    test('aiParseReview：命中本机隐私边界直接拦截（422），不调用云端、不发起请求', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        return _jsonResponse({'ok': true, 'fields': 'oops'});
      });
      final svc = NativePaymentReviewService(
        client: client,
        configLoader: () async => (baseUrl: 'https://example.test', apiKey: 'k'),
      );
      await expectLater(
        svc.aiParseReview(_reviewRow(rawSummary: '体检报告 血压 150/95 复诊')),
        throwsA(isA<PaymentInboxApiException>()
            .having((e) => e.statusCode, 'statusCode', 422)
            .having((e) => e.code, 'code', 'client_boundary_blocked_health')),
      );
      expect(calls, 0, reason: '命中健康隐私边界时不得发起网络请求');
    });

    test('loadLocalReviews 合并缓存与原生队列并持久化；ackReview 调原生并移除缓存', () async {
      SharedPreferences.setMockInitialValues({
        kPaymentReviewsCacheKey: jsonEncode([
          _reviewRow(id: 'cached-1', title: '旧通知'),
          _reviewRow(id: 'both', title: '旧标题'),
        ]),
      });
      final acked = <String>[];
      final svc = NativePaymentReviewService(
        drain: () async => [
          _reviewRow(id: 'both', title: '新标题'),
          _reviewRow(id: 'new-1', title: '新通知'),
        ],
        ack: (id) async => acked.add(id),
      );
      final merged = await svc.loadLocalReviews();
      expect(merged.map((e) => e['review_id']).toList(), ['both', 'new-1', 'cached-1']);
      expect(merged.first['title'], '新标题');
      final prefs = await SharedPreferences.getInstance();
      expect((jsonDecode(prefs.getString(kPaymentReviewsCacheKey)!) as List).length, 3);

      await svc.ackReview('new-1');
      expect(acked, ['new-1']);
      final cached = await loadPaymentReviewCache();
      expect(cached.map((e) => e['review_id']).toList(), ['both', 'cached-1']);
    });

    test('loadLocalReviews：drain 异常时回退缓存不抛错；ack 失败仍移除本地缓存', () async {
      SharedPreferences.setMockInitialValues({
        kPaymentReviewsCacheKey: jsonEncode([_reviewRow(id: 'cached-1')]),
      });
      final svc = NativePaymentReviewService(
        drain: () async => throw Exception('native missing'),
        ack: (id) async => throw Exception('ack failed'),
      );
      final items = await svc.loadLocalReviews();
      expect(items.map((e) => e['review_id']).toList(), ['cached-1']);
      await svc.ackReview('cached-1');
      expect(await loadPaymentReviewCache(), isEmpty);
    });
  });

  group('PaymentInboxPage 本机待核对通知专区', () {
    testWidgets('渲染专区：标题/计数/原因标签/脱敏摘要/预填金额/默认类型', (tester) async {
      final state = _FakeAppState([
        _reviewRow(
          id: 'rv-1',
          reason: 'ambiguous_direction',
          rawSummary: '[转账] 张三 转账给手机号 13800138000 金额 88.00',
          amountCents: 8800,
        ),
      ]);
      await tester.pumpWidget(_app(inbox: _FakeInboxApi(), reviewApi: _FakeReviewApi(const []), state: state));
      await tester.pumpAndSettle();

      expect(state.syncCalls, 1);
      expect(find.byKey(const Key('local-review-section')), findsOneWidget);
      expect(find.text('本机待核对通知'), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('local-review-count')), matching: find.text('1')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-review-item-rv-1')), findsOneWidget);
      expect(find.text('方向需确认'), findsOneWidget);
      expect(find.textContaining('13800138000'), findsNothing);
      expect(find.textContaining('13****00'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('local-review-amount-rv-1'))).controller!.text,
        '88.00',
      );
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-direction-expense-rv-1'))).selected, isFalse);
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-direction-income-rv-1'))).selected, isFalse);
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-kind-transfer-rv-1'))).selected, isTrue);
      expect(find.byKey(const ValueKey('local-review-ai-rv-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-review-confirm-rv-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-review-ignore-rv-1')), findsOneWidget);
    });

    testWidgets('AI 识别：回填金额/方向/类型 + 置信度徽标「AI 建议·请确认」', (tester) async {
      final state = _FakeAppState([
        _reviewRow(id: 'rv-1', kind: 'payment', reason: 'unparsed', amountCents: null, direction: null),
      ]);
      state.aiResult = const PaymentAiParseResult(
        kind: 'transfer',
        direction: 'income',
        amountCents: 12850,
        counterparty: '李四',
        category: '转账',
        note: '收到转账',
        confidence: 0.88,
      );
      await tester.pumpWidget(_app(inbox: _FakeInboxApi(), reviewApi: _FakeReviewApi(const []), state: state));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('local-review-amount-rv-1'))).controller!.text,
        isEmpty,
      );

      await tester.tap(find.byKey(const ValueKey('local-review-ai-rv-1')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('local-review-amount-rv-1'))).controller!.text,
        '128.50',
      );
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-direction-income-rv-1'))).selected, isTrue);
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-kind-transfer-rv-1'))).selected, isTrue);
      final badge = find.byKey(const ValueKey('local-review-ai-badge-rv-1'));
      expect(badge, findsOneWidget);
      expect(find.descendant(of: badge, matching: find.textContaining('AI 建议·请确认')), findsOneWidget);
      expect(find.descendant(of: badge, matching: find.textContaining('88%')), findsOneWidget);
      expect(find.descendant(of: badge, matching: find.textContaining('李四')), findsOneWidget);
      expect(state.resolveCalls, isEmpty, reason: 'AI 识别绝不自动入账');
      await _settleSnack(tester);
    });

    testWidgets('确认入账：校验金额/方向后调用 resolvePaymentReview，成功后移除本机条目', (tester) async {
      final state = _FakeAppState([
        _reviewRow(id: 'rv-1', kind: 'transfer', amountCents: 8800, direction: null),
      ]);
      await tester.pumpWidget(_app(inbox: _FakeInboxApi(), reviewApi: _FakeReviewApi(const []), state: state));
      await tester.pumpAndSettle();
      // v2.3 B2：确认前明确展示本笔影响（内部互转不计收支）。
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('local-review-effect-text-rv-1'))).data,
        contains('内部互转不计收支'),
      );

      // 未选方向 → 提示并不入账
      await tester.tap(find.byKey(const ValueKey('local-review-confirm-rv-1')));
      await tester.pump();
      expect(find.textContaining('请选择方向'), findsOneWidget);
      expect(state.resolveCalls, isEmpty);
      await _settleSnack(tester);

      // 非法金额 → 提示并不入账
      await tester.enterText(find.byKey(const ValueKey('local-review-amount-rv-1')), 'abc');
      await tester.tap(find.byKey(const ValueKey('local-review-direction-expense-rv-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-review-confirm-rv-1')));
      await tester.pumpAndSettle();
      expect(find.textContaining('请输入正确的金额'), findsOneWidget);
      expect(state.resolveCalls, isEmpty);
      await _settleSnack(tester);

      // 合法金额 + 方向 → 入账并移除
      await tester.enterText(find.byKey(const ValueKey('local-review-amount-rv-1')), '88');
      await tester.tap(find.byKey(const ValueKey('local-review-confirm-rv-1')));
      await tester.pumpAndSettle();
      expect(state.resolveCalls.length, 1);
      final call = state.resolveCalls.single;
      expect(call.id, 'rv-1');
      expect(call.amount, 88.0);
      expect(call.type, 'expense');
      expect(call.kind, 'transfer', reason: '提交最终类型，不再沿用原通知旧 kind');
      expect(call.category, '转账');
      expect(find.textContaining('内部互转不计收支'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-review-item-rv-1')), findsNothing);
      expect(find.byKey(const Key('local-review-section')), findsNothing);
      await _settleSnack(tester);
    });

    testWidgets('忽略：先展示影响并二次确认，确认后调用 dismissPaymentReview 并移除本机条目', (tester) async {
      final state = _FakeAppState([
        _reviewRow(id: 'rv-1', reason: 'no_amount', amountCents: null, direction: null),
      ]);
      await tester.pumpWidget(_app(inbox: _FakeInboxApi(), reviewApi: _FakeReviewApi(const []), state: state));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('local-review-ignore-rv-1')));
      await tester.pumpAndSettle();
      // v2.3：第一次点击只弹确认框，说明影响且明确暂不支持撤销；未确认前不忽略。
      expect(state.dismissCalls, isEmpty);
      expect(find.text('忽略这笔待核对？'), findsOneWidget);
      expect(find.textContaining('暂不支持撤销'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-review-item-rv-1')), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(state.dismissCalls, isEmpty);
      expect(find.byKey(const ValueKey('local-review-item-rv-1')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('local-review-ignore-rv-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认忽略'));
      await tester.pumpAndSettle();
      expect(state.dismissCalls, ['rv-1']);
      expect(find.byKey(const ValueKey('local-review-item-rv-1')), findsNothing);
      expect(find.byKey(const Key('local-review-section')), findsNothing);
      await _settleSnack(tester);
    });

    testWidgets('无 AppState：AI 识别与忽略走注入 reviewApi；确认入账提示错误且不 ack', (tester) async {
      AppState.activeInstance = null;
      final reviewApi = _FakeReviewApi([
        _reviewRow(id: 'rv-9', kind: 'transfer', amountCents: 5000, direction: 'expense'),
      ]);
      reviewApi.aiResult = const PaymentAiParseResult(
        kind: 'transfer',
        direction: 'expense',
        amountCents: 5000,
        confidence: 0.7,
      );
      await tester.pumpWidget(MaterialApp(
        home: PaymentInboxPage(service: _FakeInboxApi(), reviewApi: reviewApi),
      ));
      await tester.pumpAndSettle();
      expect(reviewApi.loadCalls, 1);
      expect(find.byKey(const ValueKey('local-review-item-rv-9')), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey('local-review-amount-rv-9'))).controller!.text,
        '50.00',
      );
      expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('local-review-direction-expense-rv-9'))).selected, isTrue);

      await tester.tap(find.byKey(const ValueKey('local-review-ai-rv-9')));
      await tester.pumpAndSettle();
      expect(reviewApi.aiReviewIds, ['rv-9']);
      expect(find.byKey(const ValueKey('local-review-ai-badge-rv-9')), findsOneWidget);
      await _settleSnack(tester);

      await tester.tap(find.byKey(const ValueKey('local-review-confirm-rv-9')));
      await tester.pump();
      expect(find.textContaining('未连接账本状态'), findsOneWidget);
      expect(reviewApi.ackCalls, isEmpty);
      expect(find.byKey(const ValueKey('local-review-item-rv-9')), findsOneWidget);
      await _settleSnack(tester);

      await tester.tap(find.byKey(const ValueKey('local-review-ignore-rv-9')));
      await tester.pumpAndSettle();
      expect(reviewApi.ackCalls, isEmpty, reason: '忽略需二次确认');
      expect(find.text('确认忽略'), findsOneWidget);
      await tester.tap(find.text('确认忽略'));
      await tester.pumpAndSettle();
      expect(reviewApi.ackCalls, ['rv-9']);
      expect(find.byKey(const ValueKey('local-review-item-rv-9')), findsNothing);
      await _settleSnack(tester);
    });
  });

  group('AppState v1.9 本机待核对方法', () {
    test('syncPendingPaymentReviews 合并原生队列、返回新增数并持久化', () async {
      SharedPreferences.setMockInitialValues({
        kPaymentReviewsCacheKey: jsonEncode([_reviewRow(id: 'old-1')]),
      });
      final state = AppState();
      final api = _FakeReviewApi([_reviewRow(id: 'old-1'), _reviewRow(id: 'new-1')]);
      state.paymentReviewApi = api;
      state.paymentReviews = [_reviewRow(id: 'old-1')];
      final added = await state.syncPendingPaymentReviews();
      expect(added, 1);
      expect(state.pendingReviewCount, 2);
      expect(state.hasPendingPaymentReviews, isTrue);
      expect(state.paymentReviews.map((e) => e['review_id']).toList(), ['old-1', 'new-1']);
      final cached = await loadPaymentReviewCache();
      expect(cached.map((e) => e['review_id']).toList(), ['old-1', 'new-1']);
      // 再次同步不再计入新增
      expect(await state.syncPendingPaymentReviews(), 0);
    });

    test('dismissPaymentReview：ack 原生 + 移除列表与缓存 + notify', () async {
      SharedPreferences.setMockInitialValues({
        kPaymentReviewsCacheKey: jsonEncode([_reviewRow(id: 'rv-1'), _reviewRow(id: 'rv-2')]),
      });
      final state = AppState();
      final api = _FakeReviewApi(const []);
      state.paymentReviewApi = api;
      state.paymentReviews = [_reviewRow(id: 'rv-1'), _reviewRow(id: 'rv-2')];
      var notified = 0;
      state.addListener(() => notified++);
      await state.dismissPaymentReview('rv-1');
      expect(api.ackCalls, ['rv-1']);
      expect(state.paymentReviews.map((e) => e['review_id']).toList(), ['rv-2']);
      expect(notified, greaterThanOrEqualTo(1));
      final cached = await loadPaymentReviewCache();
      expect(cached.map((e) => e['review_id']).toList(), ['rv-2']);
    });

    test('resolvePaymentReview 参数校验：金额<=0 / 空 id / 非法方向均拒绝且不 ack', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      final api = _FakeReviewApi(const []);
      state.paymentReviewApi = api;
      state.paymentReviews = [_reviewRow(id: 'rv-1')];
      await expectLater(state.resolvePaymentReview('rv-1', amount: 0, type: 'expense'), throwsArgumentError);
      await expectLater(state.resolvePaymentReview('rv-1', amount: -1, type: 'income'), throwsArgumentError);
      await expectLater(state.resolvePaymentReview('', amount: 10, type: 'expense'), throwsArgumentError);
      await expectLater(state.resolvePaymentReview('rv-1', amount: 10, type: 'refund'), throwsArgumentError);
      expect(api.ackCalls, isEmpty);
      expect(state.paymentReviews, hasLength(1));
    });

    test('aiParsePaymentReview 透传 reviewApi 建议结果', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      final api = _FakeReviewApi(const []);
      state.paymentReviewApi = api;
      final res = await state.aiParsePaymentReview(_reviewRow(id: 'rv-1'));
      expect(api.aiReviewIds, ['rv-1']);
      expect(res.kind, 'transfer');
      expect(res.confidence, 0.88);
    });
  });
}
