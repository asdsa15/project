// LifeOS v2.0 自动记账：低风险自动确认 / 核对即学习 / 拉黑关键词 / 待核对提醒 / payload 契约测试。
//
// 运行（cwd = app）：flutter test --no-pub test/payment_v20_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';
import 'package:lifeos_app/services/reminders.dart';
import 'package:lifeos_app/services/txn_rules_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeReviewApi implements NativePaymentReviewApi {
  final List<String> ackCalls = <String>[];

  @override
  Future<List<Map<String, dynamic>>> loadLocalReviews() async => const [];

  @override
  Future<void> ackReview(String reviewId) async {
    ackCalls.add(reviewId);
  }

  @override
  Future<PaymentAiParseResult> aiParseReview(Map<String, dynamic> review) async =>
      const PaymentAiParseResult(kind: 'payment', direction: 'expense');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('低风险自动确认纯函数 shouldAutoConfirmAutoPayment', () {
    test('满足 金额<5000 且 置信度>=0.85 且 非首次商户 且 开启 → 自动确认', () {
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 4999,
          categoryConfidence: 0.85,
          isFirstMerchant: false,
          enableAutoConfirm: true,
        ),
        isTrue,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 100,
          categoryConfidence: 1.0,
          isFirstMerchant: false,
          enableAutoConfirm: true,
          kind: 'auto_debit',
        ),
        isTrue,
      );
    });

    test('金额边界：>=5000 分、null、<=0 不自动确认', () {
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 5000,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: null,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 0,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: true,
        ),
        isFalse,
      );
    });

    test('低置信度 / 首次商户 / 关闭开关 不自动确认', () {
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 1000,
          categoryConfidence: 0.84,
          isFirstMerchant: false,
          enableAutoConfirm: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 1000,
          categoryConfidence: 0.99,
          isFirstMerchant: true,
          enableAutoConfirm: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 1000,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: false,
        ),
        isFalse,
      );
    });

    test('退款/转账/红包/内部划转 永不自动确认', () {
      for (final kind in ['transfer', 'red_packet', 'internal_move']) {
        expect(
          shouldAutoConfirmAutoPayment(
            amountCents: 1000,
            categoryConfidence: 0.99,
            isFirstMerchant: false,
            enableAutoConfirm: true,
            kind: kind,
          ),
          isFalse,
          reason: 'kind=$kind',
        );
      }
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 1000,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: true,
          isRefund: true,
        ),
        isFalse,
      );
      expect(
        shouldAutoConfirmAutoPayment(
          amountCents: 1000,
          categoryConfidence: 0.99,
          isFirstMerchant: false,
          enableAutoConfirm: true,
          kind: 'refund',
        ),
        isFalse,
      );
    });
  });

  group('来源标注 / 拉黑关键词纯函数', () {
    test('categorySourceLabel 解析/规则/历史/模型/手动；未知返回空串', () {
      expect(categorySourceLabel('parser'), '解析');
      expect(categorySourceLabel('rule'), '规则');
      expect(categorySourceLabel('history'), '历史');
      expect(categorySourceLabel('llm'), '模型');
      expect(categorySourceLabel('user'), '手动');
      expect(categorySourceLabel(null), '');
      expect(categorySourceLabel('weird'), '');
    });

    test('paymentBlockKeywordsFor 提取对方/备注尾段并去噪', () {
      final keys = paymentBlockKeywordsFor({
        'counterparty': '瑞幸咖啡',
        'note': '微信支付 自动识别（payment-rules-2026.12.21.2） · 瑞幸咖啡',
      });
      expect(keys, contains('瑞幸咖啡'));
      expect(keys.any((k) => k.startsWith('微信支付 自动识别')), isFalse);

      final noteOnly = paymentBlockKeywordsFor({'note': '银行短信 自动识别 · 某某商城'});
      expect(noteOnly, contains('某某商城'));
      expect(matchesBlockedPaymentKeyword('【银行】某某商城消费25元', noteOnly), isTrue);
      expect(matchesBlockedPaymentKeyword('【银行】另一家消费25元', noteOnly), isFalse);
      expect(matchesBlockedPaymentKeyword('', noteOnly), isFalse);
    });
  });

  group('reminders：pending 待核对每日 20:30 提醒', () {
    test('存在 pending 交易 → 每日 20:30「核对账单」，key 稳定 pending-review-<date>，不破坏原有分类', () {
      final now = DateTime(2026, 12, 21, 7);
      final data = <String, List<Map<String, dynamic>>>{
        'todos': [
          {'id': 't', 'due_date': '2026-12-22'},
        ],
        'pending_reviews': [
          {'id': 'p1', 'occurred_at': '2026-12-21T01:00:00.000Z', 'amount': 25.5},
        ],
      };
      final plan = planReminders(now, {'todos'}, '22:00-08:00', data, '1', '甲');
      final pendingItems = plan.where((p) => p['title'] == '核对账单').toList();
      expect(pendingItems.length, 7);
      final first = pendingItems.first;
      final at = DateTime.fromMillisecondsSinceEpoch(first['at'] as int);
      expect(at.hour, 20);
      expect(at.minute, 30);
      expect(first['key'], 'pending-review-2026-12-21');
      expect(first['body'], contains('有 1 笔账单待核对'));
      expect(first['body'], isNot(contains('已逾期')));
      expect(plan.any((p) => p['title'] == '待办截止'), isTrue);
    });

    test('逾期 2 天以上：body 标注「已逾期」且同时间排序靠前', () {
      final now = DateTime(2026, 12, 21, 7);
      final data = <String, List<Map<String, dynamic>>>{
        'pending_reviews': [
          {'id': 'old', 'occurred_at': '2026-12-18T01:00:00.000Z', 'amount': 10},
          {'id': 'new', 'occurred_at': '2026-12-20T01:00:00.000Z', 'amount': 20},
        ],
      };
      final plan = planReminders(now, const <String>{}, '22:00-08:00', data, '1', '甲');
      final first = plan.firstWhere((p) => p['title'] == '核对账单');
      expect(first['body'], contains('含 1 笔已逾期'));
      expect(first['overdue'], isTrue);
      expect(first['key'], startsWith('pending-review-'));
    });

    test('无 pending 交易时不产生核对账单提醒（旧断言保持不变）', () {
      final now = DateTime(2026, 12, 21, 7);
      final data = <String, List<Map<String, dynamic>>>{
        'todos': [
          {'id': 't', 'due_date': '2026-12-22'},
        ],
      };
      final plan = planReminders(now, {'todos'}, '22:00-08:00', data, '1', '甲');
      expect(plan.any((p) => p['title'] == '核对账单'), isFalse);
    });
  });

  group('AppState v2.0：pending getters / 拉黑关键词 / 核对学习', () {
    test('pendingTransactions / pendingTransactionAmount 仅统计当前成员 pending 且未删', () {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      state.currentMember = {'id': 'm1'};
      state.transactions = [
        {'id': '1', 'owner_id': 'm1', 'amount': 10.5, 'confirm_status': 'pending'},
        {'id': '2', 'owner_id': 'm1', 'amount': 20.0, 'confirm_status': 'pending'},
        {'id': '3', 'owner_id': 'm1', 'amount': 99.0, 'confirm_status': 'confirmed'},
        {'id': '4', 'owner_id': 'm2', 'amount': 50.0, 'confirm_status': 'pending'},
        {'id': '5', 'owner_id': 'm1', 'amount': 5.0, 'confirm_status': 'pending', 'deleted_at': '2026-12-20T00:00:00Z'},
      ];
      expect(state.pendingTransactions.map((t) => t['id']), ['1', '2']);
      expect(state.pendingTransactionAmount, 30.5);
      state.paymentReviews = [
        {'review_id': 'rv-1'},
      ];
      expect(state.pendingReviewTotal, 3);
    });

    test('blockedPaymentKeywords 加载/保存/命中', () async {
      SharedPreferences.setMockInitialValues({
        'blocked_payment_keywords': ['瑞幸咖啡'],
      });
      final state = AppState();
      await state.loadBlockedPaymentKeywords();
      expect(state.blockedPaymentKeywords, ['瑞幸咖啡']);
      expect(state.isPaymentBlocked(counterparty: '瑞幸咖啡(国贸店)'), isTrue);
      expect(state.isPaymentBlocked(note: '其他商户'), isFalse);
      await state.blockPaymentKeywords(['喜茶', '瑞幸咖啡', '  ']);
      expect(state.blockedPaymentKeywords, ['瑞幸咖啡', '喜茶']);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('blocked_payment_keywords'), ['瑞幸咖啡', '喜茶']);
      expect(state.isPaymentBlocked(merchant: '喜茶'), isTrue);
    });

    test('learnTxnRule 调用 POST /api/txn-rules/learn；失败不抛出返回 false', () async {
      SharedPreferences.setMockInitialValues({});
      final reqs = <http.Request>[];
      final mock = MockClient((req) async {
        reqs.add(req);
        if (req.url.path == '/api/txn-rules/learn') {
          return http.Response.bytes(
            utf8.encode(jsonEncode({
              'rule': {
                'id': 'r-learn',
                'owner_id': 'o1',
                'match_field': 'counterparty',
                'keyword': '海底捞',
                'category': '餐饮',
                'priority': 200,
                'enabled': 1,
                'hit_count': 0,
              },
              'created': true,
            })),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 500);
      });
      final state = AppState();
      state.serverUrl = 'http://lifeos.test';
      state.apiKey = 'k';
      state.txnRulesApi = TxnRulesService(
        client: mock,
        configLoader: () async => (baseUrl: 'http://lifeos.test', apiKey: 'k'),
      );
      final ok = await state.learnTxnRule(
        txnId: 'tx-1',
        counterparty: '海底捞',
        note: '聚餐',
        category: ' 餐饮 ',
      );
      expect(ok, isTrue);
      expect(reqs, hasLength(1));
      expect(reqs.single.method, 'POST');
      expect(reqs.single.url.path, '/api/txn-rules/learn');
      final body = jsonDecode(reqs.single.body) as Map<String, dynamic>;
      expect(body['txn_id'], 'tx-1');
      expect(body['counterparty'], '海底捞');
      expect(body['note'], '聚餐');
      expect(body['category'], '餐饮');
      // 空分类不请求
      expect(await state.learnTxnRule(counterparty: 'x', category: '  '), isFalse);
      expect(reqs, hasLength(1));
      // 未传 txnId 时不带 txn_id，保持旧接口兼容
      expect(await state.learnTxnRule(counterparty: 'x', category: '餐饮'), isTrue);
      expect(reqs, hasLength(2));
      final legacyBody = jsonDecode(reqs.last.body) as Map<String, dynamic>;
      expect(legacyBody.containsKey('txn_id'), isFalse);
    });

    test('TxnRulesService.learn 失败映射可读错误', () async {
      final svc = TxnRulesService(
        client: MockClient((req) async => http.Response.bytes(
          utf8.encode(jsonEncode({'error': 'rule_limit_reached', 'message': '最多只能保存 20 条分类规则'})),
          409,
          headers: {'content-type': 'application/json; charset=utf-8'},
        )),
        configLoader: () async => (baseUrl: 'http://lifeos.test', apiKey: 'k'),
      );
      await expectLater(
        svc.learn(counterparty: 'x', category: '餐饮'),
        throwsA(isA<TxnRuleApiException>().having((e) => e.code, 'code', 'rule_limit_reached')),
      );
    });
  });

  group('syncPendingPaymentNotifications v2.0 payload / 自动确认 / 拉黑', () {
    const channel = MethodChannel('com.lifeos/native');
    late HttpServer server;
    late List<Map<String, dynamic>> putBodies;
    late List<String> ackCalls;

    Future<void> startServer() async {
      putBodies = <Map<String, dynamic>>[];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final raw = await utf8.decoder.bind(req).join();
        Map<String, dynamic> body = const {};
        if (raw.trim().isNotEmpty) {
          try {
            body = Map<String, dynamic>.from(jsonDecode(raw) as Map);
          } catch (_) {}
        }
        if (req.method == 'PUT' && req.uri.path == '/api/transactions') {
          putBodies.add(body);
          // 模拟已存在同 dedup（409 conflict）→ 计入成功但不会触发 syncAll
          req.response.statusCode = 409;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'error': 'conflict',
            'message': '唯一约束冲突：UNIQUE constraint failed: transactions.dedup_hash',
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'rows': [], 'items': [], 'cursor': null, 'next_offset': null, 'next_seq': 0}));
        await req.response.close();
      });
    }

    setUp(() async {
      // flutter_test 默认把所有 HttpClient 请求拦成 400；本组用本机真实 HTTP 服务验证 payload
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues({});
      await startServer();
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await server.close(force: true);
    });

    void mockNative(List<Map<String, dynamic>> items) {
      ackCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'drainPendingPayments') {
          return jsonEncode(items);
        }
        if (call.method == 'ackPayment') {
          ackCalls.add(call.arguments?.toString() ?? '');
          return null;
        }
        return null;
      });
    }

    Map<String, dynamic> queueItem({
      required String hash,
      required String counterparty,
      required int amountCents,
      required double confidence,
      String category = '餐饮',
      String kind = 'payment',
    }) =>
        <String, dynamic>{
          'dedup_hash': hash,
          'amount_cents': amountCents,
          'type': 'expense',
          'kind': kind,
          'category': category,
          'category_confidence': confidence,
          'category_source': 'parser',
          'counterparty': counterparty,
          'note': '微信支付 自动识别（payment-rules-2026.12.21.2） · $counterparty',
          'source': 'auto_notification',
          'occurred_at': '2026-12-21T02:00:00.000Z',
          'confirm_status': 'pending',
        };

    test('payload 补 kind/counterparty/category_source/related_txn_no；低风险自动确认，首次商户/低置信/拉黑保持 pending 或丢弃', () async {
      mockNative([
        // 已知商户 + 高置信 + <50 元 → 自动确认
        queueItem(hash: 'h-auto', counterparty: '瑞幸咖啡', amountCents: 2500, confidence: 0.9)
          ..['related_txn_no'] = 'REL-1',
        // 首次商户 → pending
        queueItem(hash: 'h-first', counterparty: '新商户', amountCents: 2500, confidence: 0.9),
        // 低置信 + 空分类 → pending，分类保留空串让规则补
        queueItem(hash: 'h-low', counterparty: '瑞幸咖啡', amountCents: 2500, confidence: 0.3, category: ''),
        // 命中拉黑关键词 → 直接 ack，不发 PUT
        queueItem(hash: 'h-blocked', counterparty: '拉黑商户', amountCents: 1000, confidence: 0.99),
        // 超过 50 元 → pending
        queueItem(hash: 'h-big', counterparty: '瑞幸咖啡', amountCents: 5000, confidence: 0.99),
      ]);

      final state = AppState();
      state.serverUrl = 'http://127.0.0.1:${server.port}';
      state.apiKey = 'test-key';
      state.currentMember = {'id': 'm1'};
      state.paymentReviewApi = _FakeReviewApi();
      state.blockedPaymentKeywords = <String>['拉黑商户'];
      state.transactions = [
        {
          'id': 'old-confirmed',
          'owner_id': 'm1',
          'amount': 20.0,
          'confirm_status': 'confirmed',
          'counterparty': '瑞幸咖啡',
          'deleted_at': null,
        },
        {
          'id': 'other-owner',
          'owner_id': 'm2',
          'amount': 20.0,
          'confirm_status': 'confirmed',
          'counterparty': '新商户',
          'deleted_at': null,
        },
      ];

      final imported = await state.syncPendingPaymentNotifications();
      expect(imported, 0); // 服务端模拟 dedup 冲突不进 imported，但请求已发出

      final byHash = <String, Map<String, dynamic>>{};
      for (final b in putBodies) {
        byHash[b['dedup_hash'].toString()] = b;
      }
      expect(byHash.keys.toSet(), {'m1|h-auto', 'm1|h-first', 'm1|h-low', 'm1|h-big'});
      expect(ackCalls, containsAll(['h-auto', 'h-first', 'h-low', 'h-blocked', 'h-big']));
      expect(byHash.containsKey('m1|h-blocked'), isFalse);

      final auto = byHash['m1|h-auto']!;
      expect(auto['kind'], 'payment');
      expect(auto['counterparty'], '瑞幸咖啡');
      expect(auto['category_source'], 'parser');
      expect(auto['category'], '餐饮');
      expect(auto['related_txn_no'], 'REL-1');
      expect(auto['confirm_status'], 'confirmed');
      expect(auto['source'], 'auto_notification');
      expect((auto['note'] as String).contains('自动识别'), isTrue);

      expect(byHash['m1|h-first']!['confirm_status'], 'pending');
      expect(byHash['m1|h-low']!['confirm_status'], 'pending');
      expect(byHash['m1|h-low']!['category'], '');
      expect(byHash['m1|h-big']!['confirm_status'], 'pending');
    });

    test('memberSettings.auto_confirm_payments == false 时全部保持 pending', () async {
      mockNative([
        queueItem(hash: 'h-auto', counterparty: '瑞幸咖啡', amountCents: 2500, confidence: 0.99),
      ]);
      final state = AppState();
      state.serverUrl = 'http://127.0.0.1:${server.port}';
      state.apiKey = 'test-key';
      state.currentMember = {'id': 'm1'};
      state.paymentReviewApi = _FakeReviewApi();
      state.memberSettings = {'auto_confirm_payments': false};
      state.transactions = [
        {
          'id': 'old-confirmed',
          'owner_id': 'm1',
          'amount': 20.0,
          'confirm_status': 'confirmed',
          'counterparty': '瑞幸咖啡',
        },
      ];
      await state.syncPendingPaymentNotifications();
      expect(putBodies, hasLength(1));
      expect(putBodies.single['confirm_status'], 'pending');
    });
  });

  group('AppState.resolvePaymentReview category_source', () {
    test('人工确认 → user；AI 回填 → llm；写入 outbox payload', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final state = AppState();
      state.outbox.attach(prefs);
      state.currentMember = {'id': 'm1'};
      final api = _FakeReviewApi();
      state.paymentReviewApi = api;
      state.paymentReviews = [
        {
          'review_id': 'rv-user',
          'dedup_hash': 'd1',
          'kind': 'payment',
          'title': '星巴克',
          'raw_summary': '星巴克 ¥30.00',
          'created_at': '2026-12-21T02:00:00.000Z',
        },
        {
          'review_id': 'rv-llm',
          'dedup_hash': 'd2',
          'kind': 'payment',
          'title': '海底捞',
          'raw_summary': '海底捞 ¥88.00',
          'created_at': '2026-12-21T03:00:00.000Z',
        },
      ];
      await state.resolvePaymentReview('rv-user', amount: 30, type: 'expense', category: '餐饮');
      await state.resolvePaymentReview('rv-llm', amount: 88, type: 'expense', category: '餐饮', categorySource: 'llm');
      final entries = state.outbox.entries.where((e) => e.resource == 'transactions').toList();
      expect(entries.length, 2);
      final payloads = entries.map((e) => e.payload).toList();
      expect(payloads.any((p) => p['category_source'] == 'user' && p['confirm_status'] == 'confirmed'), isTrue);
      expect(payloads.any((p) => p['category_source'] == 'llm'), isTrue);
      expect(payloads.every((p) => p['category'] == '餐饮'), isTrue);
      expect(api.ackCalls, containsAll(['rv-user', 'rv-llm']));
    });
  });
}
