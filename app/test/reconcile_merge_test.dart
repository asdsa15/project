import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/reconcile_merge.dart';

/// 与 `OutboxEntry` 字段一致的鸭子类型替身（确保纯函数不依赖 Flutter/outbox.dart）。
class _FakeOutboxEntry {
  _FakeOutboxEntry({
    required this.resource,
    required this.id,
    this.payload = const <String, dynamic>{},
    this.attempts = 0,
    this.status = 'pending',
    this.lastError,
  });

  String op = 'upsert';
  String resource;
  String id;
  Map<String, dynamic> payload;
  int attempts;
  String createdAt = '2026-12-20T09:30:00.000';
  String status;
  String? lastError;
}

void main() {
  group('净消费与归类', () {
    test('消费 300、退款 50+30、还信用卡 300 → 净消费 220', () {
      expect(
        netConsumption(expense: 300, refund: 80, creditCardRepayment: 300),
        220,
      );
      // 还信用卡金额变化不影响净消费（不计入消费，也不抵减消费）。
      expect(
        netConsumption(expense: 300, refund: 80, creditCardRepayment: 0),
        220,
      );
      expect(
        netConsumption(expense: 300, refund: 80, creditCardRepayment: 9999),
        220,
      );
    });

    test('退款大于消费时为负数，小数按两位四舍五入', () {
      expect(
        netConsumption(expense: 50, refund: 80, creditCardRepayment: 0),
        -30,
      );
      expect(
        netConsumption(expense: 0.3, refund: 0.1, creditCardRepayment: 0),
        0.2,
      );
      expect(
        netConsumption(expense: 10.006, refund: 0, creditCardRepayment: 0),
        10.01,
      );
    });

    test('还信用卡/内部划转 kind=transfer 不计入消费，普通支出计入', () {
      expect(countsTowardConsumption(type: 'expense', kind: null), isTrue);
      expect(countsTowardConsumption(type: 'expense', kind: 'life'), isTrue);
      expect(
        countsTowardConsumption(type: 'expense', kind: 'transfer'),
        isFalse,
      );
      expect(countsTowardConsumption(type: 'transfer', kind: 'transfer'), isFalse);
      expect(countsTowardConsumption(type: 'income', kind: null), isFalse);
      expect(countsTowardConsumption(type: 'expense', kind: 'repayment'), isFalse);
    });
  });

  group('中文状态标签', () {
    test('已知 reason code 映射为中文', () {
      expect(reconcileReasonLabel('needs_amount'), '需要补金额');
      expect(reconcileReasonLabel('needs_category'), '需要选分类');
      expect(reconcileReasonLabel('duplicate_suspect'), '疑似重复');
      expect(reconcileReasonLabel('recognition_failed'), '识别失败待处理');
      expect(reconcileReasonLabel('ocr_failed'), '识别失败待处理');
      expect(reconcileReasonLabel('system_retrying'), '系统重试中');
      expect(reconcileReasonLabel('outbox_pending'), '系统重试中');
      expect(reconcileReasonLabel('outbox_failed'), '同步失败待处理');
      expect(reconcileReasonLabel('payment_pending'), '待确认入账');
      expect(reconcileReasonLabel('payment_retry'), '入账重试中');
      expect(reconcileReasonLabel('bill_pending'), '待确认账单');
    });

    test('未知 code 原样回退，空值回退「待核对」', () {
      expect(reconcileReasonLabel('mystery_code_v9'), 'mystery_code_v9');
      expect(reconcileReasonLabel(''), '待核对');
      expect(reconcileReasonLabel('   '), '待核对');
    });
  });

  group('服务端条目归一化', () {
    test('needs_me 条目：无金额保留 null，payment_pending 带「补金额」→ needs_amount', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          {
            'key': 'payment_event:1',
            'kind': 'payment_pending',
            'title': '便利店',
            'detail': '支付收件箱：待补金额后入账',
            'occurred_at': '2026-12-20T08:00:00',
            'status': 'needs_me',
          },
          {
            'key': 'payment_event:2',
            'kind': 'payment_pending',
            'title': '咖啡店',
            'amount': 18.5,
            'detail': '支付收件箱：待确认入账',
            'occurred_at': '2026-12-20T09:00:00',
            'status': 'needs_me',
          },
          {
            'key': 'transaction:3',
            'kind': 'duplicate_suspect',
            'title': '疑似重复：超市',
            'amount': 88,
            'detail': '疑似重复：超市',
            'occurred_at': '2026-12-19',
            'status': 'needs_me',
          },
        ],
      );
      expect(merged.needsMeCount, 3);
      expect(merged.retryingCount, 0);
      expect(merged.isEmpty, isFalse);

      final first = merged.needsMe[0];
      expect(first.id, 'payment_event:1');
      expect(first.source, 'server');
      expect(first.title, '便利店');
      expect(first.amount, isNull);
      expect(first.hasAmount, isFalse);
      expect(first.date, '2026-12-20');
      expect(first.reason, 'needs_amount');
      expect(first.reasonLabel, '需要补金额');
      expect(first.status, 'needs_me');
      expect(first.isNeedsMe, isTrue);
      expect(first.sourceId, isNull);

      final second = merged.needsMe[1];
      expect(second.amount, 18.5);
      expect(second.reason, 'payment_pending');
      expect(second.reasonLabel, '待确认入账');

      final third = merged.needsMe[2];
      expect(third.amount, 88.0);
      expect(third.reason, 'duplicate_suspect');
      expect(third.reasonLabel, '疑似重复');
      expect(third.date, '2026-12-19');
    });

    test('金额小数归一化为两位；未知 kind 原样回退；id 兜底用 kind:source_id', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          {
            'kind': 'brand_new_kind',
            'source_id': 'tx-9',
            'detail': '新类型待核对',
            'amount': 10.006,
            'status': 'needs_me',
          },
          {
            'key': 'transaction:cents',
            'kind': 'needs_category',
            'title': '待分类流水',
            'amount_cents': 1234,
            'status': 'needs_me',
          },
        ],
      );
      expect(merged.needsMeCount, 2);
      final a = merged.needsMe[0];
      expect(a.id, 'brand_new_kind:tx-9');
      expect(a.sourceId, 'tx-9');
      expect(a.reason, 'brand_new_kind');
      expect(a.reasonLabel, 'brand_new_kind');
      expect(a.title, '新类型待核对');
      expect(a.amount, 10.01);
      final b = merged.needsMe[1];
      expect(b.reason, 'needs_category');
      expect(b.reasonLabel, '需要选分类');
      expect(b.amount, 12.34);
    });

    test('serverRetrying 条目归入系统重试中；serverResponse.items 按 status 分区', () {
      final merged = mergeReconcile(
        serverRetrying: [
          {
            'key': 'payment_event:7',
            'kind': 'payment_retry',
            'title': '地铁',
            'amount': 6,
            'status': 'system_retrying',
          },
        ],
        serverResponse: {
          'date': '2026-12-20',
          'items': [
            {
              'key': 'bill:1',
              'kind': 'bill_pending',
              'title': '信用卡账单',
              'amount': 1200,
              'status': 'needs_me',
            },
            {
              'key': 'payment_event:8',
              'kind': 'payment_retry',
              'title': '公交',
              'amount': 2,
              'status': 'system_retrying',
            },
          ],
          'needs_me_count': 1,
          'retrying_count': 0,
        },
      );
      expect(merged.needsMeCount, 1);
      expect(merged.retryingCount, 2);
      expect(merged.totalCount, 3);
      expect(merged.needsMe.single.title, '信用卡账单');
      expect(merged.retrying.map((e) => e.id), ['payment_event:7', 'payment_event:8']);
      expect(merged.retrying.every((e) => e.isRetrying), isTrue);
      expect(merged.retrying.first.reasonLabel, '入账重试中');
    });

    test('serverItems 直接传入时按 status 分区', () {
      final merged = mergeReconcile(
        serverItems: [
          {'key': 'a', 'kind': 'needs_amount', 'title': 'A', 'status': 'needs_me'},
          {'key': 'b', 'kind': 'payment_retry', 'title': 'B', 'status': 'system_retrying'},
        ],
      );
      expect(merged.needsMeCount, 1);
      expect(merged.retryingCount, 1);
      expect(merged.needsMe.single.id, 'a');
      expect(merged.retrying.single.id, 'b');
    });
  });

  group('本机发件箱合并', () {
    test('failed → 需要我处理；pending → 系统重试中；带 attempts 的等待说明', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          {'key': 'payment_event:1', 'kind': 'needs_amount', 'title': '便利店', 'status': 'needs_me'},
        ],
        outboxEntries: [
          {
            'op': 'upsert',
            'resource': 'todos',
            'id': 't1',
            'payload': {'title': '买牛奶'},
            'attempts': 2,
            'created_at': '2026-12-20T09:00:00.000',
            'status': 'failed',
            'last_error': 'HTTP 500: 服务暂不可用',
          },
          {
            'op': 'upsert',
            'resource': 'transactions',
            'id': 'tx1',
            'payload': {'title': '午餐', 'amount': 25.5},
            'attempts': 3,
            'created_at': '2026-12-20T10:00:00.000',
            'status': 'pending',
          },
          {
            'op': 'upsert',
            'resource': 'todos',
            'id': 't2',
            'payload': {'title': '交水电费'},
            'attempts': 0,
            'created_at': '2026-12-20T11:00:00.000',
            'status': 'pending',
          },
          {
            'op': 'delete',
            'resource': 'todos',
            'id': 't3',
            'payload': <String, dynamic>{},
            'attempts': 1,
            'created_at': '2026-12-20T12:00:00.000',
            'status': 'weird_status',
          },
        ],
      );

      expect(merged.needsMeCount, 2);
      expect(merged.retryingCount, 3);
      expect(merged.totalCount, 5);

      final failed = merged.needsMe[1];
      expect(failed.id, 'outbox:todos:t1');
      expect(failed.source, 'outbox');
      expect(failed.title, '待办「买牛奶」');
      expect(failed.reason, 'outbox_failed');
      expect(failed.reasonLabel, '同步失败待处理');
      expect(failed.status, 'needs_me');
      expect(failed.date, '2026-12-20');
      expect(failed.detail, 'HTTP 500: 服务暂不可用');
      expect(failed.amount, isNull);

      final retry1 = merged.retrying[0];
      expect(retry1.id, 'outbox:transactions:tx1');
      expect(retry1.source, 'outbox');
      expect(retry1.title, '记账「午餐」');
      expect(retry1.reason, 'outbox_pending');
      expect(retry1.reasonLabel, '系统重试中');
      expect(retry1.status, 'system_retrying');
      expect(retry1.isRetrying, isTrue);
      expect(retry1.amount, 25.5);
      expect(retry1.detail, contains('已尝试 3 次'));

      final retry2 = merged.retrying[1];
      expect(retry2.title, '待办「交水电费」');
      expect(retry2.detail, contains('等待同步'));

      // 未知状态按系统重试中处理；delete 标题带「删除」。
      final retry3 = merged.retrying[2];
      expect(retry3.title, '删除待办');
      expect(retry3.reason, 'outbox_pending');
      expect(retry3.isRetrying, isTrue);
    });

    test('failed 但无 last_error 时给出兜底说明', () {
      final merged = mergeReconcile(
        outboxEntries: [
          {
            'op': 'upsert',
            'resource': 'goals',
            'id': 'g1',
            'payload': {'name': '每周跑步'},
            'status': 'failed',
          },
        ],
      );
      final item = merged.needsMe.single;
      expect(item.title, '目标「每周跑步」');
      expect(item.detail, contains('同步失败'));
      expect(item.date, isNull);
      expect(item.amount, isNull);
    });

    test('鸭子类型 OutboxEntry 对象（非 Map）可被读取', () {
      final merged = mergeReconcile(
        outboxEntries: [
          _FakeOutboxEntry(
            resource: 'shopping',
            id: 's1',
            payload: {'name': '鸡蛋'},
            status: 'failed',
            lastError: 'HTTP 409: version conflict',
            attempts: 1,
          ),
          _FakeOutboxEntry(
            resource: 'transactions',
            id: 'tx2',
            payload: {'merchant': '面馆', 'amount': 32},
            status: 'pending',
            attempts: 2,
          ),
        ],
      );
      expect(merged.needsMeCount, 1);
      expect(merged.retryingCount, 1);
      final failed = merged.needsMe.single;
      expect(failed.id, 'outbox:shopping:s1');
      expect(failed.title, '购物清单「鸡蛋」');
      expect(failed.detail, 'HTTP 409: version conflict');
      expect(failed.date, '2026-12-20');
      final pending = merged.retrying.single;
      expect(pending.title, '记账「面馆」');
      expect(pending.amount, 32);
      expect(pending.detail, contains('已尝试 2 次'));
    });

    test('相同发件箱 ID 只保留一条（先到者优先），不与服务端条目串区', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          {'key': 'k1', 'kind': 'needs_amount', 'title': '服务端', 'status': 'needs_me'},
        ],
        outboxEntries: [
          {'op': 'upsert', 'resource': 'todos', 'id': 'dup', 'payload': {'title': '第一次'}, 'status': 'failed'},
          {'op': 'upsert', 'resource': 'todos', 'id': 'dup', 'payload': {'title': '第二次'}, 'status': 'failed'},
          {'op': 'upsert', 'resource': 'todos', 'id': 'dup', 'payload': {'title': '第三次'}, 'status': 'pending'},
        ],
      );
      expect(merged.needsMeCount, 2);
      expect(merged.retryingCount, 0);
      expect(merged.needsMe[1].title, '待办「第一次」');
    });
  });

  group('去重、计数与空态', () {
    test('服务端重复 key 只保留一条；同 key 同时出现在两个列表时 needs_me 优先', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          {'key': 'dup:1', 'kind': 'needs_amount', 'title': '第一次', 'status': 'needs_me'},
          {'key': 'dup:1', 'kind': 'needs_amount', 'title': '第二次', 'status': 'needs_me'},
          {'key': 'both:1', 'kind': 'needs_category', 'title': '两边都有', 'status': 'needs_me'},
        ],
        serverRetrying: [
          {'key': 'both:1', 'kind': 'payment_retry', 'title': '两边都有(重试)', 'status': 'system_retrying'},
          {'key': 'retry:1', 'kind': 'payment_retry', 'title': '仅重试', 'status': 'system_retrying'},
        ],
      );
      expect(merged.needsMeCount, 2);
      expect(merged.retryingCount, 1);
      expect(merged.totalCount, 3);
      expect(merged.needsMe.map((e) => e.title), ['第一次', '两边都有']);
      expect(merged.retrying.single.id, 'retry:1');
    });

    test('两组都空 → 空态；只有重试中不算空态', () {
      final empty = mergeReconcile();
      expect(empty.isEmpty, isTrue);
      expect(empty.isNotEmpty, isFalse);
      expect(empty.needsMeCount, 0);
      expect(empty.retryingCount, 0);
      expect(empty.totalCount, 0);
      expect(empty.all, isEmpty);

      final onlyPending = mergeReconcile(
        outboxEntries: [
          {'op': 'upsert', 'resource': 'todos', 'id': 'p1', 'payload': {'title': '待发'}, 'status': 'pending'},
        ],
      );
      expect(onlyPending.isEmpty, isFalse);
      expect(onlyPending.needsMeCount, 0);
      expect(onlyPending.retryingCount, 1);
      expect(onlyPending.needsMe, isEmpty);
    });

    test('服务端返回空 items + 空发件箱 → 空态', () {
      final merged = mergeReconcile(
        serverResponse: {
          'date': '2026-12-20',
          'items': <dynamic>[],
          'needs_me_count': 0,
          'retrying_count': 0,
        },
        outboxEntries: const [],
      );
      expect(merged.isEmpty, isTrue);
    });

    test('忽略 null/非法条目，不崩溃', () {
      final merged = mergeReconcile(
        serverNeedsMe: [
          null,
          'not-a-map',
          {'key': 'ok', 'kind': 'needs_amount', 'title': '有效', 'status': 'needs_me'},
        ],
        outboxEntries: [null, 'bad', <String, dynamic>{}],
      );
      expect(merged.needsMeCount, 1);
      expect(merged.retryingCount, 0);
      expect(merged.needsMe.single.id, 'ok');
    });
  });

  // v1.7 r3：今日净消费展示（按北京时间当日已确认流水汇总）与金额输入解析。
  group('今日净消费汇总（页面展示）', () {
    test('消费 300、退款 50、还信用卡 300 → 净消费 250；普通收入/红包/待确认/昨日/已删除不计入', () {
      final rows = <Map<String, dynamic>>[
        <String, dynamic>{
          'amount': 300,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-20T02:00:00Z',
          'confirm_status': 'confirmed',
        },
        <String, dynamic>{
          'amount': 50,
          'type': 'income',
          'kind': 'refund',
          'occurred_at': '2026-12-20T03:00:00Z',
          'confirm_status': 'confirmed',
        },
        // 还信用卡：kind=transfer（内部划转），不计入消费也不扣减。
        <String, dynamic>{
          'amount': 300,
          'type': 'expense',
          'kind': 'transfer',
          'occurred_at': '2026-12-20T04:00:00Z',
          'confirm_status': 'confirmed',
        },
        // 工资等普通收入。
        <String, dynamic>{
          'amount': 5000,
          'type': 'income',
          'category': '工资',
          'occurred_at': '2026-12-20T05:00:00Z',
          'confirm_status': 'confirmed',
        },
        // 红包收入。
        <String, dynamic>{
          'amount': 88,
          'type': 'income',
          'kind': 'red_packet',
          'occurred_at': '2026-12-20T05:30:00Z',
          'confirm_status': 'confirmed',
        },
        // 待确认账单不进入净消费。
        <String, dynamic>{
          'amount': 99,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-20T06:00:00Z',
          'confirm_status': 'pending',
        },
        // 已删除不进入净消费。
        <String, dynamic>{
          'amount': 77,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-20T06:10:00Z',
          'confirm_status': 'confirmed',
          'deleted_at': '2026-12-20T06:20:00Z',
        },
        // 昨天（北京时间）不进入今日。
        <String, dynamic>{
          'amount': 66,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-19T06:00:00Z',
          'confirm_status': 'confirmed',
        },
      ];
      final s = summarizeDayConsumption(rows, beijingDate: '2026-12-20');
      expect(s.expense, 300);
      expect(s.refund, 50);
      expect(s.creditCardRepayment, 300);
      expect(s.net, 250);
      expect(s.expenseCount, 1);
      expect(s.refundCount, 1);
      expect(s.creditCardRepaymentCount, 1);
    });

    test('退款两种形态（kind=refund；income + 分类「退款」）都冲减消费，净消费可为负', () {
      final rows = <Map<String, dynamic>>[
        <String, dynamic>{
          'amount': 20,
          'type': 'refund',
          'kind': 'refund',
          'occurred_at': '2026-12-20T02:00:00Z',
        },
        <String, dynamic>{
          'amount': 15.5,
          'type': 'income',
          'category': '退款',
          'note': '退款待核对 · 外卖',
          'occurred_at': '2026-12-20T03:00:00Z',
        },
        <String, dynamic>{
          'amount': 10,
          'type': 'expense',
          'kind': 'payment',
          'occurred_at': '2026-12-20T04:00:00Z',
        },
      ];
      final s = summarizeDayConsumption(rows, beijingDate: '2026-12-20');
      expect(s.expense, 10);
      expect(s.refund, 35.5);
      expect(s.net, -25.5);
      expect(s.refundCount, 2);
    });

    test('只有还信用卡/转账时净消费为 0，划转金额单独列出', () {
      final rows = <Map<String, dynamic>>[
        <String, dynamic>{
          'amount': 300,
          'type': 'expense',
          'kind': 'transfer',
          'occurred_at': '2026-12-20T02:00:00Z',
        },
      ];
      final s = summarizeDayConsumption(rows, beijingDate: '2026-12-20');
      expect(s.expense, 0);
      expect(s.refund, 0);
      expect(s.creditCardRepayment, 300);
      expect(s.net, 0);
    });

    test('北京时间的日期键跨 UTC 日界', () {
      expect(beijingDayKey(DateTime.parse('2026-12-20T15:59:59Z')), '2026-12-20');
      expect(beijingDayKey(DateTime.parse('2026-12-20T16:00:00Z')), '2026-12-21');
      expect(beijingDayKey(DateTime.parse('2026-12-20T23:30:00Z')), '2026-12-21');
    });

    test('空列表与非法行不崩溃', () {
      final s = summarizeDayConsumption(
        <dynamic>[null, 'bad', 42, <String, dynamic>{}],
        beijingDate: '2026-12-20',
      );
      expect(s.net, 0);
      expect(s.expense, 0);
      expect(s.refund, 0);
      expect(s.expenseCount, 0);
    });
  });

  group('金额输入解析 parseYuanToCents', () {
    test('合法金额（元）→ 分', () {
      expect(parseYuanToCents('12.34'), 1234);
      expect(parseYuanToCents('12.5'), 1250);
      expect(parseYuanToCents('12'), 1200);
      expect(parseYuanToCents('12.'), isNull); // 小数点后必须有数字
      expect(parseYuanToCents('  ¥1,234.50 '), 123450);
      expect(parseYuanToCents('0.01'), 1);
      expect(parseYuanToCents('9999999.99'), 999999999);
    });

    test('非法/越界金额返回 null', () {
      expect(parseYuanToCents(''), isNull);
      expect(parseYuanToCents('   '), isNull);
      expect(parseYuanToCents('0'), isNull);
      expect(parseYuanToCents('0.00'), isNull);
      expect(parseYuanToCents('-5'), isNull);
      expect(parseYuanToCents('1.234'), isNull);
      expect(parseYuanToCents('abc'), isNull);
      expect(parseYuanToCents('1e3'), isNull);
      expect(parseYuanToCents('10000000'), isNull);
      expect(parseYuanToCents('10000000.01'), isNull);
    });
  });
}
