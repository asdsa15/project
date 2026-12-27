// B1：支付事件 resolve 的 409 关联确认/冲突契约单元测试。
//
// 覆盖：
//  - PaymentInboxApiException 透传服务端 body 与 error 码；
//  - PaymentAssociationIssue 解析候选/差异/冲突，普通错误不误判；
//  - PaymentInboxService 带 association 的请求体（无关联时保持旧 body）；
//  - resolvePaymentEventWithAssociation 对旧假实现的源码兼容与 501 保护。

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';
import 'package:lifeos_app/utils/payment_association.dart';

Map<String, dynamic> _eventRow({String id = 'evt_1', String status = 'pending'}) =>
    <String, dynamic>{
      'id': id,
      'kind': 'payment',
      'direction': 'expense',
      'status': status,
      'amount_cents': 1800,
      'amount': 18.0,
      'needs_amount': false,
      'exclude_from_ledger': false,
      'channel': 'notification',
      'source': 'notification',
      'merchant': '小店',
      'counterparty': '小店',
      'note': '午餐',
      'transaction_no': null,
      'related_txn_no': null,
      'raw_text': null,
      'rule_version': 'test',
      'occurred_at': '2026-12-20T10:00:00.000Z',
      'resolved_at': null,
      'linked_txn_id': null,
      'created_at': '2026-12-20T10:00:00.000Z',
      'updated_at': '2026-12-20T10:00:00.000Z',
      'deleted_at': null,
      'change_seq': 1,
    };

http.Response _json(Object body, [int status = 200]) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
);

PaymentInboxService _service(MockClient client) => PaymentInboxService(
  client: client,
  configLoader: () async => (baseUrl: 'http://test.local', apiKey: 'test-key'),
);

Map<String, dynamic> _needsConfirmationBody() => <String, dynamic>{
  'error': 'association_needs_confirmation',
  'message': '发现 2 笔同日同额候选流水，需明确选择关联哪一笔或新建，不会自动合并',
  'association': <String, dynamic>{
    'decision': 'needs_confirmation',
    'candidates': <dynamic>[
      <String, dynamic>{
        'transaction_id': 'txn_a',
        'amount_cents': 1800,
        'type': 'expense',
        'kind': 'payment',
        'occurred_at': '2026-12-20T09:00:00.000Z',
        'category': '餐饮',
        'note': '午餐',
        'counterparty': '小店',
        'source': 'manual',
      },
      <String, dynamic>{
        'transaction_id': 'txn_b',
        'amount_cents': 1800,
        'type': 'expense',
        'kind': 'payment',
        'occurred_at': '2026-12-20T10:00:00.000Z',
        'category': '餐饮',
        'note': '食堂',
        'counterparty': '食堂',
        'source': 'bill_import',
      },
    ],
  },
  'candidates': <dynamic>[
    <String, dynamic>{
      'transaction_id': 'txn_a',
      'amount_cents': 1800,
      'occurred_at': '2026-12-20T09:00:00.000Z',
      'category': '餐饮',
      'note': '午餐',
      'counterparty': '小店',
      'source': 'manual',
    },
    <String, dynamic>{
      'transaction_id': 'txn_b',
      'amount_cents': 1800,
      'occurred_at': '2026-12-20T10:00:00.000Z',
      'category': '餐饮',
      'note': '食堂',
      'counterparty': '食堂',
      'source': 'bill_import',
    },
  ],
  'differences': <dynamic>[],
  'conflicts': <dynamic>[],
};

void main() {
  group('PaymentInboxService 409 关联契约', () {
    test('needs_confirmation：异常保留原始 body/error 码，并解析出候选流水', () async {
      final client = MockClient((req) async => _json(_needsConfirmationBody(), 409));
      final service = _service(client);
      PaymentInboxApiException? caught;
      try {
        await service.resolveEvent('evt_1');
        fail('409 应当抛出 PaymentInboxApiException');
      } on PaymentInboxApiException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught.statusCode, 409);
      expect(caught.code, 'association_needs_confirmation');
      expect(caught.message, contains('发现 2 笔同日同额候选流水'));
      expect(caught.body, isNotEmpty);
      expect(caught.body!['error'], 'association_needs_confirmation');
      expect(caught.body!['candidates'], hasLength(2));

      final issue = PaymentAssociationIssue.tryParse(
        code: caught.code,
        message: caught.message,
        body: caught.body,
      );
      expect(issue, isNotNull);
      expect(issue!.needsConfirmation, isTrue);
      expect(issue.isConflict, isFalse);
      expect(issue.candidates, hasLength(2));
      expect(issue.candidates[0].transactionId, 'txn_a');
      expect(issue.candidates[1].transactionId, 'txn_b');
      expect(issue.candidates[0].amount, 18.0);
      expect(issue.candidates[0].label, contains('¥18.00'));
      expect(issue.candidates[0].label, contains('午餐'));
      expect(issue.candidates[0].label, contains('…txn_a'));
    });

    test('association_conflict：解析差异与冲突原因；优先用服务端 message', () async {
      final body = <String, dynamic>{
        'error': 'association_conflict',
        'message': '金额不一致：事件 ¥88.00，流水 ¥18.00',
        'differences': <dynamic>[
          <String, dynamic>{
            'field': 'amount',
            'expected': '88.00',
            'actual': '18.00',
            'message': '关联流水金额与事件不一致',
          },
        ],
        'conflicts': <dynamic>[
          <String, dynamic>{
            'code': 'amount_mismatch',
            'message': '金额不一致：事件 ¥88.00，流水 ¥18.00',
          },
          <String, dynamic>{
            'code': 'transaction_occupied',
            'transactionId': 'txn_a',
            'claimedBy': 'evt_other',
            'message': '',
          },
        ],
      };
      final issue = PaymentAssociationIssue.tryParse(
        code: 'association_conflict',
        message: '金额不一致：事件 ¥88.00，流水 ¥18.00',
        body: body,
      );
      expect(issue, isNotNull);
      expect(issue!.isConflict, isTrue);
      expect(issue.needsConfirmation, isFalse);
      expect(issue.message, '金额不一致：事件 ¥88.00，流水 ¥18.00');
      expect(issue.differences.single.fieldLabel, '金额');
      expect(issue.differences.single.describe, contains('88.00'));
      expect(issue.differences.single.describe, contains('18.00'));
      expect(issue.differences.single.describe, contains('关联流水金额与事件不一致'));
      expect(issue.conflicts, hasLength(2));
      expect(issue.conflicts[0].describe, contains('金额不一致'));
      expect(issue.conflicts[1].claimedBy, 'evt_other');
      expect(issue.conflicts[1].describe, '目标流水已被其他凭证占用');
    });

    test('普通错误与缺少关联信息时 tryParse 返回 null（不得误弹关联选择）', () {
      expect(
        PaymentAssociationIssue.tryParse(
          code: 'version_conflict',
          message: '该记录已被更新，请刷新后重试',
          body: <String, dynamic>{'error': 'version_conflict', 'message': '该记录已被更新'},
        ),
        isNull,
      );
      expect(
        PaymentAssociationIssue.tryParse(
          code: 'amount_required',
          message: '缺少金额',
          body: <String, dynamic>{'error': 'amount_required'},
        ),
        isNull,
      );
      expect(
        PaymentAssociationIssue.tryParse(
          code: null,
          message: null,
          body: <String, dynamic>{'error': 'forbidden'},
        ),
        isNull,
      );
      // 只有 error 字段（HttpError 形状）也能识别；候选缺失时给出保底文案。
      final issue = PaymentAssociationIssue.tryParse(
        code: null,
        message: null,
        body: <String, dynamic>{'error': 'association_conflict'},
      );
      expect(issue, isNotNull);
      expect(issue!.isConflict, isTrue);
      expect(issue.message, isNotEmpty);
      expect(issue.candidates, isEmpty);
    });

    test('resolveEvent 带 association：请求体同时含 amount_cents 与 association；缺省保持旧 body', () async {
      final bodies = <Map<String, dynamic>>[];
      final client = MockClient((req) async {
        bodies.add(
          Map<String, dynamic>.from(
            jsonDecode(req.body.isEmpty ? '{}' : req.body) as Map,
          ),
        );
        expect(req.method, 'POST');
        expect(req.url.path, '/api/payment-events/evt_1/resolve');
        expect(req.headers['X-API-Key'] ?? req.headers['x-api-key'], 'test-key');
        return _json(<String, dynamic>{
          'event': _eventRow(status: 'resolved'),
          'idempotent': false,
        });
      });
      final service = _service(client);

      final linked = await service.resolveEvent(
        'evt_1',
        amountCents: 888,
        association: <String, dynamic>{
          'action': 'link',
          'transaction_id': 'txn_b',
        },
      );
      expect(linked.status, 'resolved');
      expect(bodies.last, <String, dynamic>{
        'amount_cents': 888,
        'association': <String, dynamic>{
          'action': 'link',
          'transaction_id': 'txn_b',
        },
      });

      await service.resolveEvent('evt_1');
      expect(bodies.last, isEmpty, reason: '无金额无关联时仍为空对象 {}');

      await service.resolveEvent('evt_1', amountCents: 888);
      expect(bodies.last, <String, dynamic>{'amount_cents': 888});

      await service.resolveEventWithAssociation(
        'evt_1',
        association: <String, dynamic>{'action': 'new'},
      );
      expect(bodies.last, <String, dynamic>{
        'association': <String, dynamic>{'action': 'new'},
      });
    });

    test('resolveEventWithAssociation 兼容旧假实现：无关联走旧方法，有关联抛 501', () async {
      final oldApi = _OldFakeApi();
      final event = await resolvePaymentEventWithAssociation(
        oldApi,
        'evt_1',
        amountCents: 888,
      );
      expect(event.id, 'evt_1');
      expect(oldApi.calls, <String, int?>{'evt_1': 888});

      expect(
        () => resolvePaymentEventWithAssociation(
          oldApi,
          'evt_1',
          association: const <String, dynamic>{'action': 'new'},
        ),
        throwsA(
          isA<PaymentInboxApiException>()
              .having((e) => e.statusCode, 'statusCode', 501)
              .having((e) => e.message, 'message', contains('不支持关联选择')),
        ),
      );
      expect(oldApi.calls, hasLength(1), reason: '旧实现不得收到带关联的请求');

      final newApi = _NewFakeApi();
      await resolvePaymentEventWithAssociation(
        newApi,
        'evt_2',
        association: const <String, dynamic>{'action': 'link', 'transaction_id': 'txn_b'},
      );
      expect(newApi.assocCalls.single['id'], 'evt_2');
      expect(newApi.assocCalls.single['association'], <String, dynamic>{
        'action': 'link',
        'transaction_id': 'txn_b',
      });
    });
  });

  group('PaymentAssociationChoice / withCandidates', () {
    test('choice 序列化只带契约字段', () {
      expect(const PaymentAssociationChoice.link(' txn_b ').toJson(), <String, dynamic>{
        'action': 'link',
        'transaction_id': 'txn_b',
      });
      expect(const PaymentAssociationChoice.newRecord().toJson(), <String, dynamic>{
        'action': 'new',
      });
      expect(const PaymentAssociationChoice.skip().toJson(), <String, dynamic>{
        'action': 'skip',
      });
    });

    test('后续冲突未带候选时沿用上次候选；已有候选不覆盖', () {
      final first = PaymentAssociationIssue.tryParse(
        code: 'association_needs_confirmation',
        message: '候选',
        body: _needsConfirmationBody(),
      )!;
      final conflict = PaymentAssociationIssue.tryParse(
        code: 'association_conflict',
        message: '冲突',
        body: <String, dynamic>{
          'error': 'association_conflict',
          'message': '冲突',
        },
      )!;
      expect(conflict.candidates, isEmpty);
      final merged = conflict.withCandidates(first.candidates);
      expect(merged.candidates.map((c) => c.transactionId), <String>['txn_a', 'txn_b']);
      expect(merged.isConflict, isTrue);
      expect(merged.message, '冲突');
      // 已有候选的 issue 不被替换。
      final kept = first.withCandidates(const []);
      expect(kept.candidates, hasLength(2));
    });
  });
}

class _OldFakeApi implements PaymentInboxApi {
  final Map<String, int?> calls = <String, int?>{};

  @override
  Future<List<PaymentEventItem>> listInbox({
    String status = 'pending',
    String? kind,
    int limit = 100,
  }) async => const <PaymentEventItem>[];

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) async {
    calls[id] = amountCents;
    return PaymentEventItem.fromJson(_eventRow(id: id, status: 'resolved'));
  }

  @override
  Future<PaymentEventItem> ignoreEvent(String id) async => throw UnimplementedError();

  @override
  Future<bool> deleteEvent(String id) async => throw UnimplementedError();
}

class _NewFakeApi extends _OldFakeApi implements PaymentInboxAssociationApi {
  final List<Map<String, dynamic>> assocCalls = <Map<String, dynamic>>[];

  @override
  Future<PaymentEventItem> resolveEventWithAssociation(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) async {
    assocCalls.add(<String, dynamic>{
      'id': id,
      'amountCents': amountCents,
      'association': association,
    });
    return PaymentEventItem.fromJson(_eventRow(id: id, status: 'resolved'));
  }
}
