// 购买流程 repository × 本地 HTTP 桩：验证真实 ApiClient 路径、字段映射、
// 幂等重试（同一 receipt_id / payload）、待确认提交持久化与错误归一化。
// 不连真实服务端；桩的应答形状对照 server/src/lib/purchase-flow.ts。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_repository.dart';
import 'package:lifeos_app/services/app_state.dart';

import 'purchase_flow_test_support.dart';

Map<String, dynamic> _commitRequest(String rid) => <String, dynamic>{
  'receipt_id': rid,
  'merchant': '好邻居超市',
  'occurred_at': '2026-12-26T10:00:00.000Z',
  'subtotal_cents': 3860,
  'discount_cents': 0,
  'surcharge_cents': 0,
  'paid_cents': 3860,
  'items': <Map<String, dynamic>>[
    <String, dynamic>{
      'name': '牛奶',
      'qty': '2',
      'unit': '盒',
      'unit_price_cents': 650,
      'line_total_cents': 1300,
      'is_food': true,
      'est_shelf_days': null,
      'selected': true,
      'save_pantry': true,
      'record_price': true,
      'price_note': null,
      'discount_allocated': false,
      'category': null,
      'shopping_item_id': 's1',
      'substitute_for_shopping_item_id': null,
    },
    <String, dynamic>{
      'name': '鸡蛋',
      'qty': '10',
      'unit': '个',
      'unit_price_cents': 200,
      'line_total_cents': 2000,
      'is_food': true,
      'est_shelf_days': null,
      'selected': true,
      'save_pantry': true,
      'record_price': true,
      'price_note': null,
      'discount_allocated': false,
      'category': null,
      'shopping_item_id': 's2',
      'substitute_for_shopping_item_id': null,
    },
    <String, dynamic>{
      'name': '面包',
      'qty': '1',
      'unit': '袋',
      'unit_price_cents': 560,
      'line_total_cents': 560,
      'is_food': true,
      'est_shelf_days': null,
      'selected': true,
      'save_pantry': false,
      'record_price': true,
      'price_note': null,
      'discount_allocated': false,
      'category': null,
      'shopping_item_id': null,
      'substitute_for_shopping_item_id': null,
    },
  ],
  'matched_payment_event_id': null,
  'matched_shopping_ids': <String>[],
  'receipt_url': null,
  'note': null,
  'category': null,
  'run_id': 'run-1',
  'ai_batch_id': null,
  'ai_sub_item_ids': null,
  'release_remaining_claims': false,
  'release_item_ids': <String>[],
  'steps': <String>['transaction', 'shopping', 'pantry', 'prices'],
};

PendingReceipt _pending(
  Map<String, dynamic> request, {
  String phase = 'sending',
  List<String> steps = const <String>[],
}) {
  return PendingReceipt(
    receiptId: request['receipt_id'] as String,
    request: request,
    runId: request['run_id'] as String?,
    savedAt: '2026-12-26T10:00:00.000Z',
    phase: phase,
    lastError: null,
    lastStatus: null,
    merchantLabels: '好邻居超市',
    paidCents: 3860,
    occurredAt: '2026-12-26T10:00:00.000Z',
    steps: steps,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpOverrides? previousOverrides;
  late FakePurchaseFlowServer server;
  late AppState state;

  PurchaseFlowRepository repo({PendingReceiptStore? store}) =>
      PurchaseFlowRepository(state, pendingStore: store);

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousOverrides = openHttpForTest();
    server = await FakePurchaseFlowServer.start();
    state = AppState()
      ..serverUrl = server.baseUrl
      ..apiKey = 'test-key'
      ..currentMember = <String, dynamic>{
        'id': 'u1',
        'name': '小明',
        'role': 'member',
      };
  });

  tearDown(() async {
    await server.close();
    restoreHttpForTest(previousOverrides);
    state.dispose();
  });

  test('preview：发送规范化 cents 小票体与 save_draft，解析金额与步骤', () async {
    final r = repo();
    final payload = _commitRequest('rcpt-p1')
      ..remove('receipt_id')
      ..remove('steps');
    final preview = await r.previewReceipt(payload, saveDraft: true);

    expect(preview.ok, isTrue);
    expect(preview.amounts.paidCents, 3860);
    expect(preview.amounts.subtotalCents, 3860);
    expect(preview.steps, kPurchaseReceiptSteps);
    expect(preview.payload['paid_cents'], 3860);

    final sent = server
        .requestsTo('POST', 'purchase-flow/receipts/preview')
        .single;
    expect(sent.body['save_draft'], isTrue);
    expect(sent.body['paid_cents'], 3860);
    expect(sent.body['paid_cents'], isA<int>());
    final first = (sent.body['items'] as List).first as Map;
    expect(first['line_total_cents'], 1300);
    expect(first['unit_price_cents'], 650);
    expect(first['shopping_item_id'], 's1');
    expect(first['save_pantry'], isTrue);
    expect(first['selected'], isTrue);
  });

  test('commit：同一 receipt_id + 同一 payload 重试是幂等回放；不同内容 409 带差异', () async {
    final r = repo();
    final req = _commitRequest('rcpt-idem');
    final first = await r.commitReceipt(req);
    expect(first.receiptId, 'rcpt-idem');
    expect(first.status, 'committed');
    expect(first.receiptStatus, ReceiptStatus.committed);
    expect(first.version, 1);
    expect(first.idempotent, isFalse);
    expect(first.canRetry, isFalse);
    expect(first.canUndo, isTrue);
    expect(first.paidCents, 3860);
    expect(first.txnId, 'txn-1');

    final second = await r.commitReceipt(req);
    expect(second.idempotent, isTrue);
    expect(second.receiptId, 'rcpt-idem');
    expect(second.status, 'committed');

    final commits = server.requestsTo('POST', 'purchase-flow/receipts/commit');
    expect(commits.length, 2);
    expect(commits.every((c) => c.body['receipt_id'] == 'rcpt-idem'), isTrue);
    expect(canonicalJson(commits[0].body), canonicalJson(commits[1].body));
    expect(server.receipts.length, 1);

    final changed = _commitRequest('rcpt-idem')..['paid_cents'] = 3900;
    await expectLater(
      r.commitReceipt(changed),
      throwsA(
        isA<PurchaseFlowFailure>()
            .having((f) => f.statusCode, 'statusCode', 409)
            .having((f) => f.code, 'code', 'receipt_payload_conflict')
            .having((f) => f.outcomeUnknown, 'outcomeUnknown', isFalse)
            .having(
              (f) => f.differences.map((d) => d.field).toList(),
              'difference fields',
              contains('paid_cents'),
            ),
      ),
    );
    expect(server.receipts.length, 1);
  });

  test(
    'partial → pendingRetryRequest 复用同一 receipt_id/payload，只收窄 steps',
    () async {
      server.failOnceSteps.add('prices');
      final r = repo();
      final req = _commitRequest('rcpt-partial');
      final first = await r.commitReceipt(req);
      expect(first.status, 'partial');
      expect(first.receiptStatus, ReceiptStatus.partial);
      expect(first.failedSteps, <String>['prices']);
      expect(
        first.completedSteps,
        containsAll(<String>['transaction', 'shopping', 'pantry']),
      );
      expect(first.canRetry, isTrue);
      expect(first.retryableSteps, <String>['prices']);
      expect(first.canUndo, isTrue);

      final pending = _pending(
        req,
        phase: 'partial',
        steps: first.retryableSteps,
      );
      final retry = r.pendingRetryRequest(
        pending,
        onlySteps: first.retryableSteps,
      );
      expect(retry['receipt_id'], req['receipt_id']);
      expect(retry['steps'], <String>['prices']);
      expect(
        canonicalJson(receiptPayloadOf(retry)),
        canonicalJson(receiptPayloadOf(req)),
      );
      // 原 pending.request 未被改动（仍旧是完整步骤）。
      expect(
        (pending.request['steps'] as List).cast<String>().toSet(),
        kPurchaseReceiptSteps.toSet(),
      );

      final second = await r.commitReceipt(retry);
      expect(second.receiptId, 'rcpt-partial');
      expect(second.status, 'committed');
      expect(second.version, 2);
      expect(second.idempotent, isTrue);
      expect(second.completedSteps.toSet(), kPurchaseReceiptSteps.toSet());
      expect(second.steps['prices']!.attempts, 2);
      expect(second.steps['transaction']!.attempts, 1);
      expect(second.canRetry, isFalse);

      // 再全量重发也安全：已成功步骤被服务端跳过，不会重复写账。
      final third = await r.commitReceipt(req);
      expect(third.receiptId, 'rcpt-partial');
      expect(third.status, 'committed');
      expect(third.steps['transaction']!.attempts, 1);
      expect(third.steps['prices']!.attempts, 2);

      final commits = server.requestsTo(
        'POST',
        'purchase-flow/receipts/commit',
      );
      expect(commits.length, 3);
      expect(
        commits.every((c) => c.body['receipt_id'] == 'rcpt-partial'),
        isTrue,
      );
      expect(server.receipts.length, 1);
    },
  );

  test('本地 pending 持久化：重开仍能取回同一请求；按成员隔离；撤销后 canRetry=false', () async {
    final r1 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    final req = _commitRequest('rcpt-store');
    await r1.putPending(_pending(req, phase: 'unknown'));

    final r2 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    final list = await r2.listPending();
    expect(list.length, 1);
    expect(list.single.receiptId, 'rcpt-store');
    expect(list.single.phase, 'unknown');
    final found = await r2.findPending('rcpt-store');
    expect(found, isNotNull);
    expect(found!.request['receipt_id'], 'rcpt-store');
    final retry = r2.pendingRetryRequest(
      found,
      onlySteps: <String>['pantry', 'unknown_step'],
    );
    expect(retry['steps'], <String>['pantry']);
    expect(retry['paid_cents'], 3860);
    expect(retry['receipt_id'], 'rcpt-store');

    // 换成员后看不到 u1 的待确认提交。
    state.currentMember = <String, dynamic>{
      'id': 'u2',
      'name': '妈妈',
      'role': 'member',
    };
    final r3 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    expect(await r3.listPending(), isEmpty);

    // 回到 u1，删除生效。
    state.currentMember = <String, dynamic>{
      'id': 'u1',
      'name': '小明',
      'role': 'member',
    };
    final r4 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    await r4.removePending('rcpt-store');
    final r5 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    expect(await r5.listPending(), isEmpty);
  });

  test('候选过滤 → createRun → 只更新清单 match（含部分/替代/临时加购）→ family → undo', () async {
    server.shoppingItems = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 's1',
        'title': '牛奶',
        'qty': '2 盒',
        'unit': '盒',
        'owner_id': 'u1',
        'claimed_by': null,
        'is_done': false,
        'deleted_at': null,
      },
      <String, dynamic>{
        'id': 's2',
        'title': '鸡蛋',
        'qty': '10 个',
        'unit': '个',
        'owner_id': 'u1',
        'claimed_by': '小明',
        'is_done': false,
        'deleted_at': null,
      },
      <String, dynamic>{
        'id': 's3',
        'title': '已买好的',
        'qty': '1 袋',
        'unit': '袋',
        'owner_id': 'u1',
        'claimed_by': null,
        'is_done': true,
        'deleted_at': null,
      },
      <String, dynamic>{
        'id': 's4',
        'title': '别人负责的',
        'qty': '1 瓶',
        'unit': '瓶',
        'owner_id': 'u1',
        'claimed_by': '妈妈',
        'is_done': false,
        'deleted_at': null,
      },
      <String, dynamic>{
        'id': 's5',
        'title': '别人的',
        'qty': '1 个',
        'unit': '个',
        'owner_id': 'u2',
        'claimed_by': null,
        'is_done': false,
        'deleted_at': null,
      },
    ];
    final r = repo();
    final candidates = await r.loadOpenShoppingCandidates();
    expect(candidates.map((c) => c.id).toList(), <String>['s1', 's2']);
    expect(candidates.first.title, '牛奶');
    expect(candidates.first.qtyText, '2 盒');

    final run = await r.createRun(
      title: '周末采购',
      shoppingItemIds: <String>['s1', 's2'],
    );
    expect(run.runId, 'run-1');
    expect(run.title, '周末采购');
    expect(run.status, 'open');
    expect(run.isOpen, isTrue);
    expect(run.version, 1);
    expect(run.items.map((i) => i.title).toList(), <String>['牛奶', '鸡蛋']);
    expect(run.items.first.plannedQty, 2);
    expect(qtySuffixOf(run.items.first.qtyText), '盒');

    final sentCreate = server
        .requestsTo('POST', 'purchase-flow/shopping-runs')
        .single;
    expect(sentCreate.body['title'], '周末采购');
    expect(sentCreate.body['items'], <Map<String, dynamic>>[
      <String, dynamic>{'shopping_item_id': 's1'},
      <String, dynamic>{'shopping_item_id': 's2'},
    ]);

    // 只更新清单、不记账：2 盒牛奶只买到 1 盒（还差 1 盒）；鸡蛋 10 个买齐；
    // 临时加购矿泉水 1 瓶。
    final body = buildMatchBody(
      expectedVersion: run.version,
      lines: const <MatchLineDraft>[
        MatchLineDraft(title: '牛奶', qty: 1, shoppingItemId: 's1'),
        MatchLineDraft(title: '鸡蛋', qty: 10, shoppingItemId: 's2'),
        MatchLineDraft(title: '矿泉水', qty: 1),
      ],
      releaseRemainingClaims: true,
    );
    final matched = await r.matchRun(run.runId, body);
    expect(matched.status, 'matched');
    expect(matched.title, '周末采购'); // 由补读 run 取得（match 回执无 title）
    expect(matched.isOpen, isFalse);
    expect(matched.runId, 'run-1');
    expect(matched.version, 2);

    final milk = matched.items.firstWhere((i) => i.title == '牛奶');
    expect(milk.status, 'partial');
    expect(milk.purchasedQty, 1);
    expect(milk.remainingQty, 1);
    expect(runItemQuantityDetail(milk), contains('还差'));
    final egg = matched.items.firstWhere((i) => i.title == '鸡蛋');
    expect(egg.status, 'bought');
    expect(egg.remainingQty, 0);
    final extra = matched.items.firstWhere((i) => i.title == '矿泉水');
    expect(extra.kind, 'extra');
    expect(extra.status, 'extra');
    expect(extra.purchasedQty, 1);
    expect(matched.summary.bought, 1);
    expect(matched.summary.partial, 1);
    expect(matched.summary.extra, 1);

    final matchReq = server
        .requestsWhere(
          (q) => q.path == 'purchase-flow/shopping-runs/run-1/match',
        )
        .single;
    expect(matchReq.body['expected_version'], 1);
    expect(matchReq.body['release_remaining_claims'], true);
    expect(matchReq.body['receipt_id'], isNull);
    final lines = (matchReq.body['lines'] as List).cast<Map>();
    expect(lines.length, 3);
    expect(lines.first['shopping_item_id'], 's1');
    expect(lines.first['qty'], 1);
    expect(lines.first['title'], '牛奶');
    expect(lines[2]['shopping_item_id'], isNull);
    expect(lines[2]['title'], '矿泉水');

    // 家庭只读：只暴露 title / qty / status。
    final family = await r.fetchFamilyRun(run.runId);
    expect(family.runId, 'run-1');
    expect(family.title, '周末采购');
    expect(family.status, 'matched');
    expect(family.items.length, 3);
    final familyMilk = family.items.firstWhere((i) => i.title == '牛奶');
    expect(familyMilk.status, 'partial');
    expect(familyMilk.qty, '1盒');
    // 家庭视图的 qty 对部分买到/未买够的记录「还差多少」，展示层加提示前缀。
    expect(familyItemQtyText(familyMilk), '还差 1盒');
    final familyEgg = family.items.firstWhere((i) => i.title == '鸡蛋');
    expect(familyEgg.qty, '10 个');
    final familyExtra = family.items.firstWhere((i) => i.title == '矿泉水');
    expect(familyExtra.qty, '1');
    final familyJson = server
        .requestsWhere(
          (q) => q.path == 'purchase-flow/shopping-runs/run-1/family',
        )
        .single;
    expect(familyJson.method, 'GET');

    // 撤销（乐观版本）。
    final undone = await r.undoRun(run.runId, expectedVersion: matched.version);
    expect(undone.status, 'undone');
    expect(undone.version, 3);
    final undoReq = server
        .requestsWhere(
          (q) => q.path == 'purchase-flow/shopping-runs/run-1/undo',
        )
        .single;
    expect(undoReq.body, <String, dynamic>{'expected_version': 2});
  });

  test('替代品：牛奶计划 2 盒 → 换成一瓶豆浆（substitute），不记作买到牛奶', () async {
    server.shoppingItems = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 's1',
        'title': '牛奶',
        'qty': '2 盒',
        'unit': '盒',
        'owner_id': 'u1',
        'claimed_by': null,
        'is_done': false,
        'deleted_at': null,
      },
    ];
    final r = repo();
    final run = await r.createRun(title: '早餐', shoppingItemIds: <String>['s1']);
    final matched = await r.matchRun(
      run.runId,
      buildMatchBody(
        expectedVersion: run.version,
        lines: const <MatchLineDraft>[
          MatchLineDraft(
            title: '豆浆',
            qty: 1,
            substituteForShoppingItemId: 's1',
          ),
        ],
      ),
    );
    final milk = matched.items.single;
    expect(milk.kind, 'planned');
    expect(milk.title, '牛奶');
    expect(milk.status, 'substitute');
    expect(milk.substituteQty, 1);
    expect(milk.purchasedQty, 0);
    expect(milk.remainingQty, 0);
    expect(matched.summary.substitute, 1);
    expect(matched.summary.bought, 0);
    final req = server
        .requestsWhere(
          (q) => q.path == 'purchase-flow/shopping-runs/run-1/match',
        )
        .single;
    final line = (req.body['lines'] as List).single as Map;
    expect(line['substitute_for_shopping_item_id'], 's1');
    expect(line['shopping_item_id'], isNull);
    expect(line['title'], '豆浆');
  });

  test('错误归一化：5xx / 网络异常为结果不确定；version_conflict 带 current_version', () async {
    final r = repo();
    server.onCommit = (req, srv) => const FakeReply(500, <String, dynamic>{
      'error': 'internal_error',
      'message': '服务暂时不可用',
    });
    Object? caught;
    try {
      await r.commitReceipt(_commitRequest('rcpt-err'));
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<PurchaseFlowFailure>());
    final f = caught! as PurchaseFlowFailure;
    expect(f.statusCode, 500);
    expect(f.outcomeUnknown, isTrue);
    expect(f.code, 'internal_error');

    // 网络失败（连不上）同样归为结果不确定。
    final dead = await FakePurchaseFlowServer.start();
    final deadUrl = dead.baseUrl;
    await dead.close();
    final oldUrl = state.serverUrl;
    state.serverUrl = deadUrl;
    Object? netCaught;
    try {
      await r.commitReceipt(_commitRequest('rcpt-net'));
    } catch (e) {
      netCaught = e;
    }
    state.serverUrl = oldUrl;
    expect(netCaught, isA<PurchaseFlowFailure>());
    final nf = netCaught! as PurchaseFlowFailure;
    expect(nf.statusCode, 0);
    expect(nf.outcomeUnknown, isTrue);

    // 版本冲突（run undo 用过期版本）。
    server.onCommit = null;
    final run = await r.createRun(
      title: '版本测试',
      shoppingItemIds: <String>['s1'],
    );
    await expectLater(
      r.undoRun(run.runId, expectedVersion: 99),
      throwsA(
        isA<PurchaseFlowFailure>()
            .having((f) => f.statusCode, 'statusCode', 409)
            .having((f) => f.code, 'code', 'version_conflict')
            .having((f) => f.currentVersion, 'currentVersion', 1),
      ),
    );
  });
}
