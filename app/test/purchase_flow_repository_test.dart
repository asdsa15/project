// 购买流程 repository × 本地 HTTP 桩：验证真实 ApiClient 路径、字段映射、
// 幂等重试（同一 receipt_id / payload）、待确认提交持久化与错误归一化。
// 不连真实服务端；桩的应答形状对照 server/src/lib/purchase-flow.ts。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_repository.dart';
import 'package:lifeos_app/services/account_scope.dart';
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

  /// 模拟 `/api/me` 已确认某个账号身份（入口+实例+成员），并与 AppState 的确认字段对齐。
  Future<void> confirmMember(
    String id, {
    String instance = 'inst-a',
    String? baseUrl,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final url = baseUrl ?? server.baseUrl;
    final saved = await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: url,
      memberId: id,
      instanceId: instance,
    );
    state
      ..serverUrl = url
      ..currentMember = <String, dynamic>{
        'id': id,
        'name': id == 'u1' ? '小明' : '妈妈',
        'role': 'member',
      }
      ..accountScopeKey = saved.scopeKey
      ..confirmedIdentity = saved
      ..serverInstance = instance;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousOverrides = openHttpForTest();
    server = await FakePurchaseFlowServer.start();
    state = AppState()
      ..serverUrl = server.baseUrl
      ..apiKey = 'test-key';
    await confirmMember('u1');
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

    // 换成员（身份已确认）后看不到 u1 的待确认提交。
    await confirmMember('u2');
    final r3 = PurchaseFlowRepository(
      state,
      pendingStore: const SharedPrefsPendingReceiptStore(),
    );
    expect(await r3.listPending(), isEmpty);
    // 旧草稿不能在新账号下被保存/重放（不发请求）。
    await expectLater(
      r3.commitReceipt(req),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_mismatch',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);

    // 回到 u1，删除生效。
    await confirmMember('u1');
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

  test('同成员编号在不同实例/不同服务入口下有独立草稿分区：不可见、不可跨分区保存或重放', () async {
    final prefs = await SharedPreferences.getInstance();
    const store = SharedPrefsPendingReceiptStore();
    final idA = state.confirmedIdentity!;
    final rA = PurchaseFlowRepository(state, pendingStore: store);
    await rA.putPending(
      _pending(_commitRequest('rcpt-inst-a'), phase: 'unknown'),
    );
    expect(
      (await rA.listPending()).map((e) => e.receiptId),
      <String>['rcpt-inst-a'],
    );

    // 同成员 u1、同入口、不同实例 inst-b：看不到 inst-a 的草稿。
    await confirmMember('u1', instance: 'inst-b');
    final idB = state.confirmedIdentity!;
    expect(idB.scopeKey, isNot(idA.scopeKey));
    final rB = PurchaseFlowRepository(state, pendingStore: store);
    expect(await rB.listPending(), isEmpty);
    expect(await rB.findPending('rcpt-inst-a'), isNull);
    // 仍持有 inst-a 内存缓存的旧 repo 实例，也按当前已确认身份重新判定，读不到旧草稿。
    expect(await rA.listPending(), isEmpty);

    // inst-a 的凭证号不能在 inst-b 下保存或重放，且不发任何 HTTP 请求。
    await expectLater(
      rB.putPending(
        _pending(_commitRequest('rcpt-inst-a'), phase: 'unknown'),
      ),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_mismatch',
        ),
      ),
    );
    await expectLater(
      rB.commitReceipt(_commitRequest('rcpt-inst-a')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_mismatch',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);

    // inst-b 自己写一条；两个分区的存储互不覆盖。
    await rB.putPending(
      _pending(_commitRequest('rcpt-inst-b'), phase: 'unknown'),
    );
    expect(
      (await rB.listPending()).map((e) => e.receiptId),
      <String>['rcpt-inst-b'],
    );
    expect(
      prefs
          .getKeys()
          .where((k) => k.startsWith('purchase_flow_pending_v2_'))
          .length,
      2,
    );

    // 切回 inst-a：仍是自己的那条草稿。
    await confirmMember('u1', instance: 'inst-a');
    final rA2 = PurchaseFlowRepository(state, pendingStore: store);
    expect(
      (await rA2.listPending()).map((e) => e.receiptId),
      <String>['rcpt-inst-a'],
    );

    // 同入口同实例但换成 u2：同样看不到、不能用 u1 的凭证号重放。
    await confirmMember('u2', instance: 'inst-a');
    final rU2 = PurchaseFlowRepository(state, pendingStore: store);
    expect(await rU2.listPending(), isEmpty);
    await expectLater(
      rU2.commitReceipt(_commitRequest('rcpt-inst-a')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_mismatch',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);

    // 同成员 u1、同实例名 inst-a，但服务入口不同：仍是独立分区。
    await confirmMember('u1', instance: 'inst-a', baseUrl: 'http://127.0.0.1:1');
    final idOtherEntry = state.confirmedIdentity!;
    expect(idOtherEntry.scopeKey, isNot(idA.scopeKey));
    final rOtherEntry = PurchaseFlowRepository(state, pendingStore: store);
    expect(await rOtherEntry.listPending(), isEmpty);
    expect(await rOtherEntry.findPending('rcpt-inst-a'), isNull);
    await expectLater(
      rOtherEntry.commitReceipt(_commitRequest('rcpt-inst-a')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_mismatch',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);
  });

  test('身份未确认时暂停读取与重放：列表为空、保存/提交被拒且不发请求', () async {
    final r = repo();
    await r.putPending(
      _pending(_commitRequest('rcpt-confirmed'), phase: 'unknown'),
    );
    expect((await r.listPending()).single.receiptId, 'rcpt-confirmed');

    // 模拟切号待确认：身份字段清空（AppState.saveConnection 在确认前处于该状态）。
    state
      ..accountScopeKey = ''
      ..confirmedIdentity = null
      ..serverInstance = null;
    final rUnconfirmed = repo();
    expect(await rUnconfirmed.listPending(), isEmpty);
    expect(await rUnconfirmed.findPending('rcpt-confirmed'), isNull);
    expect(await rUnconfirmed.listQuarantinedPending(), isEmpty);
    // 旧 repo 实例同样立即暂停（缓存不跨未确认状态复用）。
    expect(await r.listPending(), isEmpty);
    expect(await r.findPending('rcpt-confirmed'), isNull);
    await expectLater(
      rUnconfirmed.putPending(
        _pending(_commitRequest('rcpt-new-unconfirmed')),
      ),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_unconfirmed',
        ),
      ),
    );
    await expectLater(
      rUnconfirmed.commitReceipt(_commitRequest('rcpt-confirmed')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_unconfirmed',
        ),
      ),
    );
    await expectLater(
      r.commitReceipt(_commitRequest('rcpt-new-unconfirmed')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_unconfirmed',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);
    // 未确认时 remove 也不改写任何分区。
    await rUnconfirmed.removePending('rcpt-confirmed');
    // 只有成员 id、没有确认身份的 AppState 不足以读取分区。
    state.currentMember = <String, dynamic>{
      'id': 'u1',
      'name': '小明',
      'role': 'member',
    };
    expect(await repo().listPending(), isEmpty);

    // 重新确认原身份后，原草稿恢复可见（未被删除）。
    state.currentMember = null;
    await confirmMember('u1');
    expect(
      (await repo().listPending()).map((e) => e.receiptId),
      <String>['rcpt-confirmed'],
    );
  });

  test('旧版仅按成员编号分区的草稿归属不明：隔离待核对、不进列表不重放不删除，核对后可认领', () async {
    final prefs = await SharedPreferences.getInstance();
    const store = SharedPrefsPendingReceiptStore();
    final legacyU1 = 'purchase_flow_pending_v1_u1';
    final legacyU2 = 'purchase_flow_pending_v1_u2';
    final legacyAnonymous = 'purchase_flow_pending_v1_anonymous';
    final u1Json = jsonEncode(<Map<String, dynamic>>[
      _pending(_commitRequest('rcpt-legacy-u1'), phase: 'unknown').toJson(),
    ]);
    final u2Json = jsonEncode(<Map<String, dynamic>>[
      _pending(_commitRequest('rcpt-legacy-u2'), phase: 'unknown').toJson(),
    ]);
    await prefs.setString(legacyU1, u1Json);
    await prefs.setString(legacyU2, u2Json);
    await prefs.setString(legacyAnonymous, '{broken-json');

    final r = PurchaseFlowRepository(state, pendingStore: store);
    // 旧记录不进入当前分区的待确认列表。
    expect(await r.listPending(), isEmpty);
    expect(await r.findPending('rcpt-legacy-u1'), isNull);
    // 归属提示为 u1 / 匿名的旧记录被移入隔离区（不是删除）；u2 的旧 key 原样不动。
    final quarantined = await r.listQuarantinedPending();
    expect(quarantined.map((e) => e.receipt?.receiptId), contains('rcpt-legacy-u1'));
    expect(
      quarantined
          .where((e) => e.legacyKey == legacyU1)
          .single
          .receipt!
          .phase,
      'unknown',
    );
    final broken = quarantined.where((e) => e.legacyKey == legacyAnonymous);
    expect(broken, hasLength(1));
    expect(broken.single.receipt, isNull);
    expect(broken.single.rawText, '{broken-json');
    expect(quarantined.any((e) => e.legacyKey == legacyU2), isFalse);
    expect(prefs.getString(legacyU1), isNull);
    expect(prefs.getString(legacyAnonymous), isNull);
    expect(prefs.getString(legacyU2), u2Json);
    // 当前确认分区没有因此多出草稿。
    expect(
      prefs.getString(
        'purchase_flow_pending_v2_${AccountScope.scopeIdOf(state.accountScopeKey)}',
      ),
      isNull,
    );

    // 归属未核对前：不能用同一凭证号重放或重新保存，且不发 HTTP。
    await expectLater(
      r.commitReceipt(_commitRequest('rcpt-legacy-u1')),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_quarantined',
        ),
      ),
    );
    await expectLater(
      r.putPending(_pending(_commitRequest('rcpt-legacy-u1'))),
      throwsA(
        isA<PurchaseFlowFailure>().having(
          (e) => e.code,
          'code',
          'pending_scope_quarantined',
        ),
      ),
    );
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), isEmpty);

    // 核对后由用户显式认领到当前已确认账号：进入待确认列表，隔离区移除该条，然后可重试。
    expect(
      await r.adoptQuarantinedPending(
        legacyKey: legacyU1,
        receiptId: 'rcpt-legacy-u1',
      ),
      isTrue,
    );
    expect(
      (await r.listPending()).map((e) => e.receiptId),
      <String>['rcpt-legacy-u1'],
    );
    expect(
      (await r.listQuarantinedPending())
          .where((e) => e.legacyKey == legacyU1)
          .toList(),
      isEmpty,
    );
    // 认领不存在的记录返回 false，不产生写入。
    expect(
      await r.adoptQuarantinedPending(
        legacyKey: legacyU1,
        receiptId: 'rcpt-legacy-u1',
      ),
      isFalse,
    );
    final receipt = await r.commitReceipt(
      r.pendingRetryRequest((await r.findPending('rcpt-legacy-u1'))!),
    );
    expect(receipt.receiptId, 'rcpt-legacy-u1');
    expect(server.requestsTo('POST', 'purchase-flow/receipts/commit'), hasLength(1));

    // 换 u2 确认：u1 看不到的 u2 旧 key 此时才由 u2 隔离待核对，不会归到 u1。
    await confirmMember('u2');
    final rU2 = PurchaseFlowRepository(state, pendingStore: store);
    expect(await rU2.listPending(), isEmpty);
    final u2Quarantine = await rU2.listQuarantinedPending();
    expect(
      u2Quarantine
          .where((e) => e.legacyKey == legacyU2)
          .single
          .receipt!
          .receiptId,
      'rcpt-legacy-u2',
    );
    expect(prefs.getString(legacyU2), isNull);
    expect(
      u2Quarantine.any((e) => e.receipt?.receiptId == 'rcpt-legacy-u1'),
      isFalse,
    );
    // u1 的隔离区仍保留损坏原文（不随换号丢失）。
    await confirmMember('u1');
    final u1Quarantine =
        await PurchaseFlowRepository(state, pendingStore: store)
            .listQuarantinedPending();
    expect(
      u1Quarantine.where((e) => e.legacyKey == legacyAnonymous).single.rawText,
      '{broken-json',
    );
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
    // 改服务入口后需重新确认身份（与真实保存连接流程一致），才能走到真实网络请求。
    await confirmMember('u1', baseUrl: deadUrl);
    state.serverUrl = deadUrl;
    Object? netCaught;
    try {
      await r.commitReceipt(_commitRequest('rcpt-net'));
    } catch (e) {
      netCaught = e;
    }
    state.serverUrl = oldUrl;
    await confirmMember('u1');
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
