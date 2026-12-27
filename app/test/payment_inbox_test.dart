// LifeOS v1.6 A 记账准确性核心 —— 支付事件收件箱 Flutter 测试。
//
// 覆盖：
//  - 纯逻辑：金额输入解析（元→分）、格式化、场景/状态/方向/渠道文案、PaymentEventItem 宽松解析、
//    parseInboxResponse / parseEventEnvelope 容错；
//  - PaymentInboxService（http MockClient）：列表、补金额入账/无金额确认、忽略、删除、409/500/网络错误映射、
//    未配置服务器提示、请求头携带 X-API-Key 且错误信息不回显密钥；
//  - PaymentInboxPage（注入假 API）：红包待补金额展示与补金额入账、非法金额弹窗内校验不调 API、
//    已有金额自动扣款确认入账不带金额、忽略后进入已忽略列表、内部划转只记录不计收支的确认文案、
//    加载失败重试、删除已入账事件的关联交易提示与确认、空态。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/payment_inbox_page.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';

/// 构造一条与服务端 PaymentEventView 形状一致的原始行。
Map<String, dynamic> _row({
  required String id,
  String kind = 'payment',
  String direction = 'expense',
  String status = 'pending',
  int? amountCents,
  bool needsAmount = false,
  bool excludeFromLedger = false,
  String channel = 'notification',
  String? merchant,
  String? counterparty,
  String? note,
  String? linkedTxnId,
  String? transactionNo,
  String? relatedTxnNo,
  String occurredAt = '2026-12-20T10:00:00.000Z',
}) =>
    {
      'id': id,
      'kind': kind,
      'direction': direction,
      'status': status,
      'amount_cents': amountCents,
      'amount': amountCents == null ? null : amountCents / 100,
      'needs_amount': needsAmount,
      'exclude_from_ledger': excludeFromLedger,
      'channel': channel,
      'source': channel,
      'merchant': merchant,
      'counterparty': counterparty,
      'note': note,
      'transaction_no': transactionNo,
      'related_txn_no': relatedTxnNo,
      'raw_text': null,
      'rule_version': 'payment-events-2026.12.21.1',
      'occurred_at': occurredAt,
      'resolved_at': null,
      'linked_txn_id': linkedTxnId,
      'created_at': occurredAt,
      'updated_at': occurredAt,
      'deleted_at': null,
      'change_seq': 1,
    };

http.Response _jsonResponse(Object body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

/// 假 API：用服务端形状的行数据模拟列表、resolve/ignore/delete 状态迁移。
class _FakeApi implements PaymentInboxApi {
  _FakeApi(List<Map<String, dynamic>> rows) : rows = rows.map((e) => Map<String, dynamic>.from(e)).toList();

  final List<Map<String, dynamic>> rows;
  int listCalls = 0;
  String lastStatus = '';
  String? lastKind;
  bool failList = false;
  final List<({String id, int? cents})> resolveCalls = [];
  final List<String> ignoreCalls = [];
  final List<String> deleteCalls = [];

  @override
  Future<List<PaymentEventItem>> listInbox({String status = 'pending', String? kind, int limit = 100}) async {
    listCalls++;
    lastStatus = status;
    lastKind = kind;
    if (failList) throw PaymentInboxApiException(500, '服务器暂时不可用，请稍后重试');
    final visible = rows.where((r) {
      final s = r['status'];
      if (status == 'all') return true;
      // 与服务端 listPaymentEvents 一致：status 为精确匹配（pending 不含 recorded，已记录的事件用 recorded 查询）。
      if (status == 'pending') return s == 'pending';
      return s == status;
    }).where((r) => kind == null || r['kind'] == kind).take(limit).toList();
    return parseInboxResponse({'items': visible, 'count': visible.length});
  }

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) async {
    resolveCalls.add((id: id, cents: amountCents));
    final r = rows.firstWhere((e) => e['id'] == id);
    final cents = amountCents ?? (r['amount_cents'] as int?);
    if (cents == null) {
      throw PaymentInboxApiException(400, '该支付事件缺少金额，请提供 amount（元）或 amount_cents（分）', code: 'amount_required');
    }
    r['amount_cents'] = cents;
    r['amount'] = cents / 100;
    r['needs_amount'] = false;
    r['status'] = 'resolved';
    return PaymentEventItem.fromJson(r);
  }

  @override
  Future<PaymentEventItem> ignoreEvent(String id) async {
    ignoreCalls.add(id);
    final r = rows.firstWhere((e) => e['id'] == id);
    r['status'] = 'ignored';
    return PaymentEventItem.fromJson(r);
  }

  @override
  Future<bool> deleteEvent(String id) async {
    deleteCalls.add(id);
    rows.removeWhere((e) => e['id'] == id);
    return true;
  }
}

/// 409 关联契约用的收件箱假 API：首调（无 association）按脚本抛 409，
/// 用户明确选择关联/新建/跳过后的重试才落到正常入账。
class _AssociationInboxApi extends _FakeApi implements PaymentInboxAssociationApi {
  _AssociationInboxApi(super.rows);

  final List<({String id, int? cents, Map<String, dynamic>? association})> assocCalls = [];

  /// 无 association 的首调返回的 409 类型：needs_confirmation / conflict / plain_error。
  String firstFailure = 'needs_confirmation';

  /// 选择 link 后是否再抛一次 association_conflict。
  bool conflictOnLink = false;

  /// 冲突弹窗里可选的 Another 候选（模拟服务端二次校验后给出不同候选）。
  bool conflictOnceDone = false;

  List<Map<String, dynamic>> _candidates() => [
        {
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
        {
          'transaction_id': 'txn_b',
          'amount_cents': 1800,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-20T12:00:00.000Z',
          'category': '餐饮',
          'note': '食堂',
          'counterparty': '食堂',
          'source': 'bill_import',
        },
      ];

  PaymentInboxApiException _needsConfirmation() => PaymentInboxApiException(
        409,
        '发现 2 笔同日同额候选流水，需明确选择关联哪一笔或新建，不会自动合并',
        code: 'association_needs_confirmation',
        body: {
          'error': 'association_needs_confirmation',
          'candidates': _candidates(),
          'association': {'candidates': _candidates()},
        },
      );

  PaymentInboxApiException _conflict() => PaymentInboxApiException(
        409,
        '金额不一致：事件 ¥88.00，流水 ¥18.00',
        code: 'association_conflict',
        body: {
          'error': 'association_conflict',
          'differences': [
            {
              'field': 'amount',
              'expected': '88.00',
              'actual': '18.00',
              'message': '关联流水金额与事件不一致',
            },
          ],
          'conflicts': [
            {'code': 'amount_mismatch', 'message': '金额不一致：事件 ¥88.00，流水 ¥18.00'},
          ],
          // 冲突时服务端可能重新给出候选；客户端应沿用/展示最新候选。
          'candidates': _candidates(),
        },
      );

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) =>
      _serve(id, amountCents, null);

  @override
  Future<PaymentEventItem> resolveEventWithAssociation(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) =>
      _serve(id, amountCents, association);

  /// 与生产实现一致：首调（无 association）走旧 resolveEvent 并可能 409；
  /// 用户选择后的重试通过 resolveEventWithAssociation 携带 association。
  Future<PaymentEventItem> _serve(
    String id,
    int? amountCents,
    Map<String, dynamic>? association,
  ) async {
    assocCalls.add((id: id, cents: amountCents, association: association));
    if (association == null || association.isEmpty) {
      if (firstFailure == 'plain_error') {
        throw PaymentInboxApiException(400, '该支付事件缺少金额，请先补金额',
            code: 'amount_required', body: {'error': 'amount_required'});
      }
      if (firstFailure == 'conflict') throw _conflict();
      throw _needsConfirmation();
    }
    final action = association['action'];
    if (action == 'link' && conflictOnLink && !conflictOnceDone) {
      conflictOnceDone = true;
      throw _conflict();
    }
    // 跳过：服务端不写库；这里仍把事件标为已处理，便于断言条目离开待处理。
    final r = rows.firstWhere((e) => e['id'] == id);
    if (amountCents != null) {
      r['amount_cents'] = amountCents;
      r['amount'] = amountCents / 100;
      r['needs_amount'] = false;
    }
    r['status'] = 'resolved';
    r['linked_txn_id'] = action == 'link' ? association['transaction_id'] : null;
    return PaymentEventItem.fromJson(r);
  }
}

Future<void> _pumpPage(WidgetTester tester, _FakeApi api, {String initialStatus = 'pending'}) async {
  await tester.pumpWidget(MaterialApp(home: PaymentInboxPage(service: api, initialStatus: initialStatus)));
  await tester.pumpAndSettle();
}

/// 409 关联弹窗打开期间条目仍处于 busy（按钮有进度动画），不能用 pumpAndSettle；
/// 固定推进足够时长让确认弹窗关闭与关联弹窗入场动画完成。
Future<void> _pumpDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  group('纯逻辑：金额输入解析与格式化', () {
    test('parseYuanInputToCents 接受正数、最多两位小数，容忍货币符号/千分位/元', () {
      expect(parseYuanInputToCents('12.5'), 1250);
      expect(parseYuanInputToCents('¥ 1,234.56'), 123456);
      expect(parseYuanInputToCents('8.88元'), 888);
      expect(parseYuanInputToCents('  12.34  '), 1234);
      expect(parseYuanInputToCents('0.01'), 1);
      expect(parseYuanInputToCents('100'), 10000);
    });

    test('parseYuanInputToCents 拒绝 0/负数/非数字/超过两位小数/超过上限', () {
      expect(parseYuanInputToCents(null), isNull);
      expect(parseYuanInputToCents(''), isNull);
      expect(parseYuanInputToCents('   '), isNull);
      expect(parseYuanInputToCents('0'), isNull);
      expect(parseYuanInputToCents('0.00'), isNull);
      expect(parseYuanInputToCents('-5'), isNull);
      expect(parseYuanInputToCents('abc'), isNull);
      expect(parseYuanInputToCents('12.345'), isNull);
      expect(parseYuanInputToCents('.5'), isNull);
      expect(parseYuanInputToCents('5.'), isNull);
      expect(parseYuanInputToCents('1e3'), isNull);
      expect(parseYuanInputToCents('999999999999999999999'), isNull);
    });

    test('parseYuanInputToCents 上限与服务端一致（100000000000 分）', () {
      expect(parseYuanInputToCents('1000000000'), 100000000000);
      expect(parseYuanInputToCents('1000000000.01'), isNull);
    });

    test('formatYuanFromCents 两位小数、补零、空值', () {
      expect(formatYuanFromCents(1250), '12.50');
      expect(formatYuanFromCents(5), '0.05');
      expect(formatYuanFromCents(0), '0.00');
      expect(formatYuanFromCents(100000), '1000.00');
      expect(formatYuanFromCents(-50), '-0.50');
      expect(formatYuanFromCents(null), '');
    });
  });

  group('纯逻辑：枚举归一与文案', () {
    test('normalizePaymentKind / paymentKindLabel', () {
      expect(normalizePaymentKind('red_packet'), 'red_packet');
      expect(normalizePaymentKind('RED_PACKET'), 'red_packet');
      expect(normalizePaymentKind('autoPay'), 'auto_debit');
      expect(normalizePaymentKind('transfer'), 'transfer');
      expect(normalizePaymentKind('internal_transfer'), 'internal_move');
      expect(normalizePaymentKind('refund'), 'refund');
      expect(normalizePaymentKind('something_new'), 'payment');
      expect(normalizePaymentKind(null), 'payment');
      expect(paymentKindLabel('payment'), '消费');
      expect(paymentKindLabel('transfer'), '转账');
      expect(paymentKindLabel('red_packet'), '红包');
      expect(paymentKindLabel('refund'), '退款');
      expect(paymentKindLabel('auto_debit'), '自动扣款');
      expect(paymentKindLabel('internal_move'), '内部划转');
    });

    test('normalizePaymentStatus / paymentStatusLabel / paymentDirectionLabel / paymentChannelLabel', () {
      expect(normalizePaymentStatus('recorded'), 'recorded');
      expect(normalizePaymentStatus('weird'), 'pending');
      expect(paymentStatusLabel('pending'), '待处理');
      expect(paymentStatusLabel('recorded'), '已记录');
      expect(paymentStatusLabel('resolved'), '已入账');
      expect(paymentStatusLabel('ignored'), '已忽略');
      expect(paymentDirectionLabel('expense'), '支出');
      expect(paymentDirectionLabel('income'), '收入');
      expect(paymentDirectionLabel('refund'), '退款入账');
      expect(paymentDirectionLabel('unknown'), '方向未知');
      expect(paymentChannelLabel('csv'), 'CSV 导入');
      expect(paymentChannelLabel('notification'), '通知监听');
      expect(paymentChannelLabel(''), '');
    });
  });

  group('纯逻辑：PaymentEventItem / 响应解析', () {
    test('红包缺金额：needs_amount、amountCents=null、待补文案、可补金额可忽略', () {
      final item = PaymentEventItem.tryFromJson(_row(
        id: 'evt_red',
        kind: 'red_packet',
        direction: 'income',
        needsAmount: true,
        counterparty: '张三',
        note: '微信红包',
      ))!;
      expect(item.awaitingAmount, isTrue);
      expect(item.amountCents, isNull);
      expect(item.amountText, '金额待补');
      expect(item.displayTitle, '张三');
      expect(item.isOpen, isTrue);
      expect(item.canResolve, isTrue);
      expect(item.canIgnore, isTrue);
      expect(item.linkedText, '');
    });

    test('已知金额自动扣款：amount 元回退换算为分、非待补', () {
      final item = PaymentEventItem.tryFromJson({
        'id': 'evt_auto',
        'kind': 'auto_debit',
        'direction': 'expense',
        'status': 'pending',
        'amount': 15.5,
        'needs_amount': 0,
        'exclude_from_ledger': 0,
      })!;
      expect(item.amountCents, 1550);
      expect(item.amountText, '¥15.50');
      expect(item.awaitingAmount, isFalse);
      expect(item.needsAmount, isFalse);
      expect(item.excludeFromLedger, isFalse);
    });

    test('resolved 事件不可再补金额/忽略，展示关联交易', () {
      final item = PaymentEventItem.tryFromJson(_row(
        id: 'evt_done',
        kind: 'refund',
        direction: 'refund',
        status: 'resolved',
        amountCents: 2500,
        linkedTxnId: 'txn_9',
      ))!;
      expect(item.isOpen, isFalse);
      expect(item.canResolve, isFalse);
      expect(item.canIgnore, isFalse);
      expect(item.amountText, '¥25.00');
      expect(item.linkedText, '已生成账目 txn_9');
    });

    test('内部划转：exclude_from_ledger=true、recorded 仍可补金额但强提示不计收支', () {
      final item = PaymentEventItem.tryFromJson(_row(
        id: 'evt_internal',
        kind: 'internal_move',
        direction: 'unknown',
        status: 'recorded',
        amountCents: 50000,
        excludeFromLedger: true,
      ))!;
      expect(item.excludeFromLedger, isTrue);
      expect(item.status, 'recorded');
      expect(item.isOpen, isTrue);
      expect(item.canResolve, isTrue);
      expect(item.awaitingAmount, isFalse);
      expect(item.displayTitle, '内部划转');
    });

    test('tryFromJson 对非法输入返回 null（不抛异常）', () {
      expect(PaymentEventItem.tryFromJson(null), isNull);
      expect(PaymentEventItem.tryFromJson('junk'), isNull);
      expect(PaymentEventItem.tryFromJson([1, 2]), isNull);
      expect(PaymentEventItem.tryFromJson({'id': ''}), isNull);
      expect(PaymentEventItem.tryFromJson({'id': '   '}), isNull);
      expect(PaymentEventItem.tryFromJson({'id': 123}), isNotNull);
    });

    test('parseInboxResponse 接受 {items:[...]} 与数组，跳过非法条目', () {
      final items = parseInboxResponse({
        'items': [
          _row(id: 'a'),
          {'id': ''},
          'junk',
          null,
          _row(id: 'b', kind: 'red_packet'),
        ],
        'count': 5,
      });
      expect(items.map((e) => e.id).toList(), ['a', 'b']);
      expect(items.last.kind, 'red_packet');

      final direct = parseInboxResponse([_row(id: 'c')]);
      expect(direct.single.id, 'c');

      expect(parseInboxResponse(null), isEmpty);
      expect(parseInboxResponse({'items': 'oops'}), isEmpty);
      expect(parseInboxResponse({'no_items': []}), isEmpty);
    });

    test('parseEventEnvelope 解包 {event, transaction, idempotent} 或直接事件', () {
      final wrapped = parseEventEnvelope({
        'event': _row(id: 'evt_1', kind: 'red_packet', status: 'resolved', amountCents: 888),
        'transaction': null,
        'idempotent': true,
      });
      expect(wrapped?.id, 'evt_1');
      expect(wrapped?.status, 'resolved');
      expect(wrapped?.amountCents, 888);
      expect(parseEventEnvelope(_row(id: 'evt_2'))?.id, 'evt_2');
      expect(parseEventEnvelope(null), isNull);
      expect(parseEventEnvelope({'event': 42}), isNull);
      expect(parseEventEnvelope({}), isNull);
    });

    test('isIncomeLedger 与服务端 resolveEvent 入账方向逐项一致', () {
      bool income(String kind, String direction) =>
          PaymentEventItem.fromJson(_row(id: 'x', kind: kind, direction: direction)).isIncomeLedger;
      // 红包：未知方向补金额后按收入入账；仅明确 expense 记支出
      expect(income('red_packet', 'unknown'), isTrue);
      expect(income('red_packet', 'income'), isTrue);
      expect(income('red_packet', 'refund'), isTrue);
      expect(income('red_packet', 'expense'), isFalse);
      // 退款：无论方向都记收入
      expect(income('refund', 'unknown'), isTrue);
      expect(income('refund', 'expense'), isTrue);
      expect(income('refund', 'income'), isTrue);
      // 其余：仅 income 记收入
      expect(income('payment', 'income'), isTrue);
      expect(income('payment', 'unknown'), isFalse);
      expect(income('payment', 'expense'), isFalse);
      expect(income('auto_debit', 'income'), isTrue);
      expect(income('auto_debit', 'expense'), isFalse);
      expect(income('transfer', 'unknown'), isFalse);
    });
  });

  group('PaymentInboxService（MockClient）', () {
    test('listInbox：GET /api/payment-events/inbox、带鉴权头与查询参数、解析 items', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({
          'items': [
            _row(id: 'evt_1', kind: 'red_packet', direction: 'income', needsAmount: true, counterparty: '张三'),
            _row(id: 'evt_2', kind: 'auto_debit', amountCents: 1550, counterparty: '会员续费'),
          ],
          'count': 2,
        });
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k-secret'),
      );
      final items = await svc.listInbox(status: 'pending', kind: 'red_packet', limit: 20);
      expect(captured.method, 'GET');
      expect(captured.url.path, '/api/payment-events/inbox');
      expect(captured.url.queryParameters['status'], 'pending');
      expect(captured.url.queryParameters['kind'], 'red_packet');
      expect(captured.url.queryParameters['limit'], '20');
      expect(captured.headers['X-API-Key'], 'k-secret');
      expect(items.length, 2);
      expect(items.first.id, 'evt_1');
      expect(items.first.awaitingAmount, isTrue);
      expect(items.last.amountCents, 1550);
    });

    test('listInbox：默认 status=pending、不带 kind；空 apiKey 不发 X-API-Key 头', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({'items': [], 'count': 0});
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example/', apiKey: ''),
      );
      final items = await svc.listInbox();
      expect(items, isEmpty);
      expect(captured.url.toString(), startsWith('https://lifeos.example/api/payment-events/inbox?'));
      expect(captured.url.queryParameters['status'], 'pending');
      expect(captured.url.queryParameters.containsKey('kind'), isFalse);
      expect(captured.url.queryParameters['limit'], '100');
      expect(captured.headers.containsKey('X-API-Key'), isFalse);
    });

    test('resolveEvent 带金额：POST /:id/resolve，body 为 amount_cents 分', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({
          'event': _row(id: 'evt_red', kind: 'red_packet', direction: 'income', status: 'resolved', amountCents: 888, linkedTxnId: 'txn_1'),
          'transaction': {'id': 'txn_1', 'amount': 8.88, 'type': 'income', 'kind': 'red_packet'},
          'idempotent': false,
        });
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k'),
      );
      final ev = await svc.resolveEvent('evt_red', amountCents: 888);
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/payment-events/evt_red/resolve');
      expect(captured.headers['Content-Type'], startsWith('application/json'));
      expect(captured.headers['X-API-Key'], 'k');
      expect(jsonDecode(captured.body), {'amount_cents': 888});
      expect(ev.id, 'evt_red');
      expect(ev.status, 'resolved');
      expect(ev.amountCents, 888);
      expect(ev.needsAmount, isFalse);
      expect(ev.linkedTxnId, 'txn_1');
    });

    test('resolveEvent 不带金额：body 为空对象，按事件已有金额确认入账', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({
          'event': _row(id: 'evt_auto', kind: 'auto_debit', status: 'resolved', amountCents: 1550),
          'transaction': {'id': 'txn_2', 'amount': 15.5, 'type': 'expense', 'kind': 'auto_debit'},
          'idempotent': false,
        });
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k'),
      );
      final ev = await svc.resolveEvent('evt_auto');
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/payment-events/evt_auto/resolve');
      expect(jsonDecode(captured.body), <String, dynamic>{});
      expect(ev.status, 'resolved');
      expect(ev.amountCents, 1550);
    });

    test('ignoreEvent：POST /:id/ignore 返回更新后事件', () async {
      late http.Request captured;
      final client = MockClient((req) async {
        captured = req;
        return _jsonResponse({
          'event': _row(id: 'evt_1', status: 'ignored'),
          'idempotent': false,
        });
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k'),
      );
      final ev = await svc.ignoreEvent('evt_1');
      expect(captured.method, 'POST');
      expect(captured.url.path, '/api/payment-events/evt_1/ignore');
      expect(captured.headers['Content-Type'], startsWith('application/json'));
      expect(ev.status, 'ignored');
      expect(ev.isOpen, isFalse);
    });

    test('deleteEvent：DELETE /:id，deleted 或 already_deleted 均视为成功', () async {
      final calls = <String>[];
      var reply = {'deleted': true, 'already_deleted': false, 'linked_transaction_kept': false};
      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        return _jsonResponse(reply);
      });
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k'),
      );
      expect(await svc.deleteEvent('evt_1'), isTrue);
      expect(calls, ['DELETE /api/payment-events/evt_1']);
      reply = {'deleted': false, 'already_deleted': true, 'linked_transaction_kept': false};
      expect(await svc.deleteEvent('evt_1'), isTrue);
      reply = {'deleted': false, 'already_deleted': false};
      expect(await svc.deleteEvent('evt_1'), isFalse);
    });

    test('409 冲突：抛出带 statusCode/code/服务端 message 的异常', () async {
      final client = MockClient((req) async => _jsonResponse({
            'statusCode': 409,
            'code': 'event_resolved',
            'error': 'Conflict',
            'message': '该支付事件已入账，不能忽略',
          }, 409));
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k-secret'),
      );
      await expectLater(
        svc.ignoreEvent('evt_1'),
        throwsA(
          isA<PaymentInboxApiException>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.code, 'code', 'event_resolved')
              .having((e) => e.message, 'message', contains('不能忽略')),
        ),
      );
    });

    test('500 且响应非 JSON：回退通用中文错误', () async {
      final client = MockClient((req) async => http.Response('<html>bad gateway</html>', 502));
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k'),
      );
      await expectLater(
        svc.listInbox(),
        throwsA(
          isA<PaymentInboxApiException>()
              .having((e) => e.statusCode, 'statusCode', 502)
              .having((e) => e.message, 'message', '服务器暂时不可用，请稍后重试'),
        ),
      );
    });

    test('未配置服务器：抛出 statusCode=0 的明确提示', () async {
      final client = MockClient((req) async => _jsonResponse({'items': []}));
      final svc = PaymentInboxService(client: client, configLoader: () async => null);
      await expectLater(
        svc.listInbox(),
        throwsA(
          isA<PaymentInboxApiException>()
              .having((e) => e.statusCode, 'statusCode', 0)
              .having((e) => e.message, 'message', contains('尚未连接服务器')),
        ),
      );
    });

    test('网络异常：ClientException 映射为可读错误，不泄露密钥', () async {
      final client = MockClient((req) async => throw http.ClientException('socket exploded k-secret'));
      final svc = PaymentInboxService(
        client: client,
        configLoader: () async => (baseUrl: 'https://lifeos.example', apiKey: 'k-secret'),
      );
      await expectLater(
        svc.resolveEvent('evt_1', amountCents: 100),
        throwsA(
          isA<PaymentInboxApiException>()
              .having((e) => e.statusCode, 'statusCode', 0)
              .having((e) => e.message, 'message', isNot(contains('k-secret')))
              .having((e) => e.message, 'message', contains('网络请求失败')),
        ),
      );
    });
  });

  group('PaymentInboxPage（注入假 API）', () {
    testWidgets('待处理红包显示金额待补，补金额后入账并从待处理列表移除', (tester) async {
      final api = _FakeApi([
        _row(
          id: 'evt_red',
          kind: 'red_packet',
          direction: 'income',
          needsAmount: true,
          counterparty: '张三',
          note: '微信红包',
        ),
        _row(
          id: 'evt_auto',
          kind: 'auto_debit',
          amountCents: 1550,
          counterparty: '腾讯视频VIP会员连续包月',
          note: '自动续费扣款成功',
        ),
      ]);
      await _pumpPage(tester, api);

      expect(find.text('支付事件收件箱'), findsOneWidget);
      expect(find.text('张三'), findsOneWidget);
      expect(find.text('金额待补'), findsOneWidget);
      expect(find.text('¥15.50'), findsOneWidget);
      expect(find.text('腾讯视频VIP会员连续包月'), findsOneWidget);
      expect(find.text('待处理'), findsWidgets);
      expect(find.widgetWithText(FilledButton, '补金额'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '忽略'), findsNWidgets(2));
      expect(api.listCalls, 1);
      expect(api.lastStatus, 'pending');

      // 点「补金额」→ 弹窗输入 8.88 → 计入收入
      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      expect(find.text('补红包金额'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), '8.88');
      await tester.tap(find.widgetWithText(FilledButton, '计入收入'));
      await tester.pumpAndSettle();

      expect(api.resolveCalls, [(id: 'evt_red', cents: 888)]);
      // 红包已入账 → 从待处理消失；自动扣款仍在
      expect(find.text('张三'), findsNothing);
      expect(find.text('金额待补'), findsNothing);
      expect(find.text('腾讯视频VIP会员连续包月'), findsOneWidget);
      expect(find.text('已补金额 ¥8.88 并入账'), findsOneWidget);

      // 切到「已入账」可以看到补过金额的红包
      await tester.tap(find.text('已入账').first);
      await tester.pumpAndSettle();
      expect(api.lastStatus, 'resolved');
      expect(find.text('张三'), findsOneWidget);
      expect(find.text('¥8.88'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '补金额'), findsNothing);
    });

    testWidgets('非法金额在弹窗内提示且不调用 API，修正后才入账', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_red', kind: 'red_packet', direction: 'income', needsAmount: true, counterparty: '李四'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      expect(find.text('补红包金额'), findsOneWidget);

      for (final bad in ['abc', '0', '1.234', '-3']) {
        await tester.enterText(find.byType(TextField), bad);
        await tester.tap(find.widgetWithText(FilledButton, '计入收入'));
        await tester.pump();
        expect(find.text('请输入正确的金额（大于 0，最多两位小数）'), findsOneWidget, reason: 'bad input: $bad');
        expect(find.text('补红包金额'), findsOneWidget); // 弹窗仍打开
        expect(api.resolveCalls, isEmpty);
      }

      await tester.enterText(find.byType(TextField), '1.888');
      await tester.tap(find.widgetWithText(FilledButton, '计入收入'));
      await tester.pump();
      expect(api.resolveCalls, isEmpty); // 三位小数仍非法

      await tester.enterText(find.byType(TextField), '200');
      await tester.tap(find.widgetWithText(FilledButton, '计入收入'));
      await tester.pumpAndSettle();
      expect(api.resolveCalls, [(id: 'evt_red', cents: 20000)]);
      expect(find.text('补红包金额'), findsNothing);
    });

    testWidgets('已有金额的自动扣款：确认弹窗展示金额，确认后不带金额调用 resolve', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550, counterparty: '网易云音乐黑胶VIP'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('¥15.50'), findsWidgets);
      expect(find.textContaining('自动扣款'), findsWidgets);
      expect(find.textContaining('支出'), findsWidgets);

      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(api.resolveCalls, [(id: 'evt_auto', cents: null)]);
      expect(find.text('网易云音乐黑胶VIP'), findsNothing);
      expect(find.text('收件箱是空的'), findsOneWidget);
      expect(find.widgetWithText(SnackBar, '已入账'), findsOneWidget); // SnackBar 文案
    });

    testWidgets('取消确认弹窗不会调用 resolve', (tester) async {
      final api = _FakeApi([_row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550)]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(api.resolveCalls, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('¥15.50'), findsOneWidget);
    });

    testWidgets('忽略：确认后调用 ignore，事件离开待处理并出现在已忽略', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550, counterparty: '会员续费'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(OutlinedButton, '忽略'));
      await tester.pumpAndSettle();
      expect(find.text('忽略这条支付事件？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '忽略'));
      await tester.pumpAndSettle();

      expect(api.ignoreCalls, ['evt_auto']);
      expect(find.text('会员续费'), findsNothing);
      expect(find.text('收件箱是空的'), findsOneWidget);
      expect(find.widgetWithText(SnackBar, '已忽略'), findsOneWidget); // SnackBar

      await tester.tap(find.widgetWithText(ChoiceChip, '已忽略'));
      await tester.pumpAndSettle();
      expect(api.lastStatus, 'ignored');
      expect(find.text('会员续费'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '忽略'), findsNothing);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsNothing);
      expect(find.text('¥15.50'), findsOneWidget);
      expect(find.text('删除'), findsOneWidget);
    });

    testWidgets('忽略确认弹窗点取消不会调用 ignore', (tester) async {
      final api = _FakeApi([_row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550)]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(OutlinedButton, '忽略'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(api.ignoreCalls, isEmpty);
      expect(find.text('¥15.50'), findsOneWidget);
    });

    testWidgets('内部划转（记录，不计收支）：展示「不计收支」「已记录」，确认文案说明不计收支', (tester) async {
      final api = _FakeApi([
        _row(
          id: 'evt_internal',
          kind: 'internal_move',
          direction: 'unknown',
          status: 'recorded',
          amountCents: 50000,
          excludeFromLedger: true,
          note: '零钱提现',
        ),
      ]);
      await _pumpPage(tester, api, initialStatus: 'recorded');

      expect(api.lastStatus, 'recorded');
      expect(find.text('零钱提现'), findsOneWidget);
      expect(find.text('¥500.00'), findsOneWidget);
      expect(find.text('内部划转'), findsWidgets);
      expect(find.text('不计收支'), findsOneWidget);
      expect(find.text('已记录'), findsWidgets);
      expect(find.widgetWithText(FilledButton, '确认记录'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, '确认记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('内部划转只记录事件、不计收支'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(api.resolveCalls, [(id: 'evt_internal', cents: null)]);
      // 内部划转 resolve 后仍不计收支、不生成交易；记录列表刷新后该事件（已 resolved）离开「已记录」筛选
      expect(find.text('零钱提现'), findsNothing);
      expect(find.text('收件箱是空的'), findsOneWidget);
    });

    testWidgets('加载失败展示错误与重试，重试成功后恢复列表', (tester) async {
      final api = _FakeApi([_row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550, counterparty: '会员续费')])
        ..failList = true;
      await _pumpPage(tester, api);

      expect(find.text('加载失败'), findsOneWidget);
      expect(find.text('服务器暂时不可用，请稍后重试'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '重试'), findsOneWidget);
      expect(api.listCalls, 1);

      api.failList = false;
      await tester.tap(find.widgetWithText(FilledButton, '重试'));
      await tester.pumpAndSettle();

      expect(api.listCalls, 2);
      expect(find.text('加载失败'), findsNothing);
      expect(find.text('会员续费'), findsOneWidget);
    });

    testWidgets('删除已入账事件：先展示关联交易，确认后调用 delete 并清空列表', (tester) async {
      final api = _FakeApi([
        _row(
          id: 'evt_done',
          kind: 'refund',
          direction: 'refund',
          status: 'resolved',
          amountCents: 2500,
          counterparty: '美团',
          linkedTxnId: 'txn_9',
        ),
      ]);
      await _pumpPage(tester, api, initialStatus: 'resolved');

      expect(find.text('美团'), findsOneWidget);
      expect(find.text('¥25.00'), findsOneWidget);
      expect(find.text('已生成账目 txn_9'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '忽略'), findsNothing);

      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('删除这条支付事件？'), findsOneWidget);
      expect(find.textContaining('已入账生成的交易记录会保留'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(api.deleteCalls, ['evt_done']);
      expect(find.text('美团'), findsNothing);
      expect(find.text('收件箱是空的'), findsOneWidget);
    });

    testWidgets('删除确认弹窗点取消不会调用 delete', (tester) async {
      final api = _FakeApi([_row(id: 'evt_done', status: 'resolved', amountCents: 2500, counterparty: '美团')]);
      await _pumpPage(tester, api, initialStatus: 'resolved');

      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(api.deleteCalls, isEmpty);
      expect(find.text('美团'), findsOneWidget);
    });

    testWidgets('空态：待处理为空（只有已入账事件）时展示提示，切换筛选触发对应查询', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_done', kind: 'red_packet', direction: 'income', status: 'resolved', amountCents: 600, counterparty: '王五'),
      ]);
      await _pumpPage(tester, api);

      expect(find.text('收件箱是空的'), findsOneWidget);
      expect(find.textContaining('红包、自动扣款等需要补金额或确认的支付事件'), findsOneWidget);
      expect(find.text('王五'), findsNothing);

      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();
      expect(api.lastStatus, 'all');
      expect(find.text('王五'), findsOneWidget);
      expect(find.text('¥6.00'), findsOneWidget);
    });

    testWidgets('筛选条：点击「已忽略」→ 用对应 status 查询并展示空态提示', (tester) async {
      final api = _FakeApi([_row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1550)]);
      await _pumpPage(tester, api);

      await tester.tap(find.text('已忽略'));
      await tester.pumpAndSettle();
      expect(api.lastStatus, 'ignored');
      expect(find.text('收件箱是空的'), findsOneWidget);
      expect(find.textContaining('被忽略的支付事件'), findsOneWidget);
    });

    testWidgets('缺金额的非红包事件（如自动扣款金额未知）补金额按钮文案为「确认入账」且弹出补金额弹窗', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_auto_unknown', kind: 'auto_debit', needsAmount: true, counterparty: '话费自动充值'),
      ]);
      await _pumpPage(tester, api);

      expect(find.text('金额待补'), findsOneWidget);
      expect(find.text('待补金额'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      expect(find.text('补金额并入账'), findsOneWidget);
      expect(find.textContaining('自动扣款通知缺少金额'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '50');
      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      expect(api.resolveCalls, [(id: 'evt_auto_unknown', cents: 5000)]);
      expect(find.text('已补金额 ¥50.00 并入账'), findsOneWidget);
    });

    testWidgets('发出的红包（方向支出）补金额按钮文案为「确认入账」而非「计入收入」', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_red_out', kind: 'red_packet', direction: 'expense', needsAmount: true, counterparty: '群红包'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      expect(find.text('补红包金额'), findsOneWidget);
      expect(find.textContaining('记为支出'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '计入收入'), findsNothing);
      await tester.enterText(find.byType(TextField), '66');
      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      expect(api.resolveCalls, [(id: 'evt_red_out', cents: 6600)]);
    });

    testWidgets('方向未知且已有金额的红包：确认文案写「记为收入」而非「支出」', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_red_unknown', kind: 'red_packet', direction: 'unknown', amountCents: 520, counterparty: '家庭红包'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      expect(find.text('确认入账'), findsWidgets);
      expect(find.textContaining('将按 ¥5.20 记为收入（红包）'), findsOneWidget);
      expect(find.textContaining('记为支出（红包）'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(api.resolveCalls, isEmpty);
    });

    testWidgets('退款方向为 expense 时补金额文案仍为「计入收入」', (tester) async {
      final api = _FakeApi([
        _row(id: 'evt_refund', kind: 'refund', direction: 'expense', needsAmount: true, counterparty: '商家退款'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      expect(find.textContaining('补全后会按收入生成账目'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '确认入账'), findsOneWidget);
      expect(find.textContaining('支出生成账目'), findsNothing);
    });
  });

  group('PaymentInboxPage resolve 409 关联确认', () {
    testWidgets('确认入账遇候选：展示候选，选择关联此流水后携带 association 重试并成功', (tester) async {
      final api = _AssociationInboxApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1800, counterparty: '小店', note: '午餐'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await _pumpDialog(tester);

      expect(find.byKey(const ValueKey('payment_association_dialog')), findsOneWidget);
      expect(find.text('发现可能重复的流水'), findsOneWidget);
      expect(find.text('候选流水（2 笔）'), findsOneWidget);
      expect(find.textContaining('txn_a'), findsOneWidget);
      expect(find.textContaining('txn_b'), findsOneWidget);
      expect(api.assocCalls, hasLength(1));
      expect(api.assocCalls.single.association, isNull);
      expect(api.resolveCalls, isEmpty, reason: '409 前不应走旧 resolve 或产生写入');

      await tester.tap(find.byKey(const ValueKey('payment_association_link_txn_b')));
      await tester.pumpAndSettle();

      expect(api.assocCalls, hasLength(2));
      expect(api.assocCalls.last.cents, isNull);
      expect(api.assocCalls.last.association, {'action': 'link', 'transaction_id': 'txn_b'});
      expect(find.byKey(const ValueKey('payment_association_dialog')), findsNothing);
      expect(find.text('小店'), findsNothing);
      expect(find.text('已关联到所选流水并入账'), findsOneWidget);
      expect(api.listCalls, 2, reason: '成功后静默刷新列表');
      expect(api.rows.single['status'], 'resolved');
    });

    testWidgets('冲突后展示差异与冲突原因；再选新建一笔成功，不静默关联', (tester) async {
      final api = _AssociationInboxApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1800, counterparty: '小店'),
      ])..conflictOnLink = true;
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await _pumpDialog(tester);
      await tester.tap(find.byKey(const ValueKey('payment_association_link_txn_a')));
      await _pumpDialog(tester);

      expect(find.text('关联冲突，请确认'), findsOneWidget);
      expect(find.textContaining('金额不一致：事件 ¥88.00，流水 ¥18.00'), findsWidgets);
      expect(find.text('字段差异'), findsOneWidget);
      expect(find.textContaining('关联流水金额与事件不一致'), findsOneWidget);
      expect(find.byKey(const ValueKey('payment_association_new')), findsOneWidget);
      expect(api.assocCalls, hasLength(2));
      expect(api.listCalls, 1, reason: '冲突弹窗期间不刷新、不列表迁移');
      expect(api.rows.single['status'], 'pending', reason: '冲突未成功前事件仍待处理');

      await tester.tap(find.byKey(const ValueKey('payment_association_new')));
      await tester.pumpAndSettle();

      expect(api.assocCalls, hasLength(3));
      expect(api.assocCalls[2].association, {'action': 'new'});
      expect(find.text('已新建流水并入账'), findsOneWidget);
      expect(find.byKey(const ValueKey('payment_association_dialog')), findsNothing);
      expect(api.listCalls, 2);
      expect(api.rows.single['status'], 'resolved');
    });

    testWidgets('冲突后取消：不写库、不提示成功、条目不消失，按钮可再次操作', (tester) async {
      final api = _AssociationInboxApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1800, counterparty: '小店'),
      ])..conflictOnLink = true;
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await _pumpDialog(tester);
      await tester.tap(find.byKey(const ValueKey('payment_association_link_txn_a')));
      await _pumpDialog(tester);
      expect(find.text('关联冲突，请确认'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('payment_association_cancel')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('payment_association_dialog')), findsNothing);
      expect(api.assocCalls, hasLength(2), reason: '取消不得发第三次请求');
      expect(api.listCalls, 1, reason: '取消不刷新列表、不写库');
      expect(api.rows.single['status'], 'pending');
      expect(find.text('小店'), findsOneWidget);
      expect(find.widgetWithText(SnackBar, '已入账'), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      final confirmBtn = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认入账'));
      expect(confirmBtn.onPressed, isNotNull, reason: '取消后必须从 busy 中恢复');
    });

    testWidgets('跳过本次：只提交 skip，不生成/改动，提示明确', (tester) async {
      final api = _AssociationInboxApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1800, counterparty: '小店'),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await _pumpDialog(tester);
      await tester.tap(find.byKey(const ValueKey('payment_association_skip')));
      await tester.pumpAndSettle();

      expect(api.assocCalls, hasLength(2));
      expect(api.assocCalls.last.association, {'action': 'skip'});
      expect(find.text('已跳过，本次未生成或改动流水'), findsOneWidget);
      expect(find.text('小店'), findsNothing);
      expect(api.listCalls, 2);
    });

    testWidgets('普通 400（非关联码）：沿用原错误提示，不弹关联选择', (tester) async {
      final api = _AssociationInboxApi([
        _row(id: 'evt_auto', kind: 'auto_debit', amountCents: 1800, counterparty: '小店'),
      ])..firstFailure = 'plain_error';
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '确认入账'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('payment_association_dialog')), findsNothing);
      expect(find.text('该支付事件缺少金额，请先补金额'), findsOneWidget);
      expect(api.assocCalls, hasLength(1));
      expect(api.rows.single['status'], 'pending');
      expect(find.text('小店'), findsOneWidget);
    });

    testWidgets('补金额遇候选：重试保留 amount_cents；8.88 关联后展示新金额', (tester) async {
      final api = _AssociationInboxApi([
        _row(
          id: 'evt_red',
          kind: 'red_packet',
          direction: 'income',
          needsAmount: true,
          counterparty: '张三',
          note: '微信红包',
        ),
      ]);
      await _pumpPage(tester, api);

      await tester.tap(find.widgetWithText(FilledButton, '补金额'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '8.88');
      await tester.tap(find.widgetWithText(FilledButton, '计入收入'));
      await _pumpDialog(tester);

      expect(find.byKey(const ValueKey('payment_association_dialog')), findsOneWidget);
      expect(api.assocCalls, hasLength(1));
      expect(api.assocCalls.single.cents, 888);
      expect(api.assocCalls.single.association, isNull);

      await tester.tap(find.byKey(const ValueKey('payment_association_link_txn_b')));
      await tester.pumpAndSettle();

      expect(api.assocCalls, hasLength(2));
      expect(api.assocCalls.last.cents, 888, reason: '关联重试必须保留用户刚补的金额');
      expect(api.assocCalls.last.association, {'action': 'link', 'transaction_id': 'txn_b'});
      expect(find.text('已补金额 ¥8.88 并关联到所选流水'), findsOneWidget);
      expect(find.text('张三'), findsNothing);
      expect(find.text('金额待补'), findsNothing);

      await tester.tap(find.text('已入账').first);
      await tester.pumpAndSettle();
      expect(find.text('¥8.88'), findsOneWidget);
      expect(find.text('已生成账目 txn_b'), findsOneWidget);
    });
  });
}
