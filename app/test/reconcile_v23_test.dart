// v2.3 B1 回归：统一待核对数据源（本机通知优先、按明确关联去重、当前成员可操作计数）、
// 首页今日支出/月预算口径（与待核对独立、排除内部互转）、待办私有任务统一计数。
//
// 纯 Dart（不依赖 Flutter 渲染），可完全离线运行。

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/payment_review_ui.dart';
import 'package:lifeos_app/utils/reconcile_cards.dart';

Map<String, dynamic> _review({
  String id = 'rv-1',
  String? title = '微信转账',
  String? summary = '微信支付：向李四转账 88.00 元',
  int? amountCents = 8800,
  String? direction = '',
  String kind = 'transfer',
  String reason = 'ambiguous_direction',
  String channel = 'wechat',
  String? occurredAt = '2026-12-21T09:30:00+08:00',
  Map<String, dynamic> extra = const {},
}) =>
    <String, dynamic>{
      'review_id': id,
      'title': title,
      'raw_summary': summary,
      'amount_cents': amountCents,
      'direction': direction,
      'kind': kind,
      'reason': reason,
      'channel': channel,
      'occurred_at': occurredAt,
      ...extra,
    };

Map<String, dynamic> _event({
  required String id,
  String kind = 'payment',
  String direction = 'unknown',
  String status = 'pending',
  int? amountCents = 8800,
  String? linkedTxnId,
  String? counterparty = '李四',
  String? memberId,
  String? deletedAt,
  String? occurredAt = '2026-12-21T09:30:00+08:00',
}) =>
    <String, dynamic>{
      'id': id,
      'kind': kind,
      'direction': direction,
      'status': status,
      'amount_cents': amountCents,
      'linked_txn_id': linkedTxnId,
      'counterparty': counterparty,
      'member_id': memberId,
      'deleted_at': deletedAt,
      'occurred_at': occurredAt,
    };

Map<String, dynamic> _pendingTxn({
  required String id,
  double? amount = 88,
  String? type = 'expense',
  String? kind,
  String ownerId = 'mem-1',
  String? confirmStatus = 'pending',
  String? deletedAt,
  String? occurredAt = '2026-12-21T09:30:00+08:00',
  String? note = '待核对午餐',
}) =>
    <String, dynamic>{
      'id': id,
      'amount': amount,
      'type': type,
      'kind': kind,
      'owner_id': ownerId,
      'confirm_status': confirmStatus,
      'deleted_at': deletedAt,
      'occurred_at': occurredAt,
      'note': note,
    };

void main() {
  final now = DateTime.parse('2026-12-21T12:00:00+08:00');

  group('B1 统一数据源：本机通知 + 服务端/发件箱合并', () {
    test('本机 1 条 + 接口为空 → 计 1 笔（不再因服务端为空显示已核完）', () {
      final board = buildReconcileBoard(
        localReviews: [_review(id: 'rv-1')],
        inboxEvents: const [],
        serverResponse: const {'needs_me': [], 'system_retrying': [], 'items': []},
        pendingTransactions: const [],
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 1);
      expect(board.localCount, 1);
      expect(board.flowCount, 0);
      expect(board.hasCards, isTrue);
      final card = board.cards.single;
      expect(card.key, 'local:rv-1');
      expect(card.isLocal, isTrue);
      expect(card.reviewId, 'rv-1');
      expect(card.sourceLabel, '本机通知');
      expect(card.accountLabel, 'wechat');
      expect(card.reasons, ['ambiguous_direction']);
      expect(card.reasonLabel, isNotEmpty);
      expect(card.amount, 88.0);
      expect(unifiedPendingReviewCount(localReviews: [_review()]), 1);
      // 副标题口径。
      expect(unifiedReviewSubtitle(board), '本机通知 1 · 待确认流水 0');
      expect(unifiedReviewTitle(board), '核对账单 · 1 笔');
    });

    test('AppState.pendingReviewCount 走同一数据源（本机 1 条 + 服务端/流水为空仍为 1）', () {
      final state = AppState();
      state.paymentReviews = [_review(id: 'rv-1')];
      state.transactions = [];
      state.lastReconcileSnapshot = const {'needs_me': [], 'system_retrying': [], 'items': []};
      expect(state.pendingReviewCount, 1);
      expect(state.reconcileBoard.localCount, 1);
      expect(state.hasPendingPaymentReviews, isTrue);
      expect(state.pendingReviewTotal, 1);
      // 归零后消失。
      state.paymentReviews = [];
      expect(state.pendingReviewCount, 0);
      expect(state.hasPendingPaymentReviews, isFalse);
    });

    test('混合去重：本机 review + 支付事件 + 待确认流水 + 服务端多原因 → 合一卡且保留全部原因', () {
      final board = buildReconcileBoard(
        localReviews: [
          _review(id: 'rv-1', extra: {'txn_id': 'tx-9'}),
        ],
        inboxEvents: [
          _event(id: 'ev-1', kind: 'transfer', direction: 'unknown', linkedTxnId: 'tx-9'),
        ],
        pendingTransactions: [_pendingTxn(id: 'tx-9')],
        serverResponse: const {
          'needs_me': [
            {
              'kind': 'payment_pending',
              'status': 'needs_me',
              'source_id': 'ev-1',
              'title': '支付事件',
              'amount': 88,
              'detail': '方向待确认',
            },
            {
              'kind': 'bill_pending',
              'status': 'needs_me',
              'source_id': 'tx-9',
              'title': '待确认流水',
              'amount': 88,
              'detail': '账单待确认',
            },
          ],
          'system_retrying': [],
        },
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 1, reason: '同一笔流水多原因/多来源只合一卡');
      final card = board.cards.single;
      expect(card.key, 'local:rv-1');
      expect(card.isLocal, isTrue);
      expect(card.reviewId, 'rv-1');
      expect(card.txnId, 'tx-9');
      expect(card.eventId, 'ev-1');
      expect(card.reasons.toSet(), {'ambiguous_direction', 'payment_pending', 'bill_pending'});
      expect(card.reasonLabel, '方向待确认', reason: '主原因仍为本机方向不明');
    });

    test('本机 review 仅显式关联事件 ID 时与事件合并为一卡', () {
      final board = buildReconcileBoard(
        localReviews: [
          _review(id: 'rv-e', extra: {'event_id': 'ev-9'}),
        ],
        inboxEvents: [_event(id: 'ev-9', direction: 'expense', kind: 'payment')],
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 1);
      expect(board.cards.single.key, 'local:rv-e');
      expect(board.cards.single.eventId, 'ev-9');
      // 事件本身已被本机卡吸收（不再重复成卡），主原因保留本机通知的方向待确认。
      expect(board.cards.single.reasons, ['ambiguous_direction']);
    });

    test('待确认流水多原因（bill_pending + duplicate_suspect）合一卡', () {
      final board = buildReconcileBoard(
        pendingTransactions: [_pendingTxn(id: 'tx-5', amount: 50, note: '疑似重复账单')],
        serverResponse: const {
          'needs_me': [
            {'kind': 'bill_pending', 'status': 'needs_me', 'source_id': 'tx-5', 'title': '待确认账单', 'amount': 50},
            {'kind': 'duplicate_suspect', 'status': 'needs_me', 'source_id': 'tx-5', 'title': '疑似重复账单', 'amount': 50},
          ],
        },
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 1);
      final card = board.cards.single;
      expect(card.key, 'txn:tx-5');
      expect(card.isLocal, isFalse);
      expect(board.flowCount, 1);
      expect(card.reasons.toSet(), {'bill_pending', 'duplicate_suspect'});
    });

    test('同额但 ID 不同绝不合并：本机通知 / 支付事件 / 待确认流水各算一笔', () {
      final board = buildReconcileBoard(
        localReviews: [_review(id: 'rv-a', amountCents: 5000, direction: 'expense')],
        inboxEvents: [_event(id: 'ev-b', amountCents: 5000, direction: 'expense', counterparty: '咖啡')],
        pendingTransactions: [_pendingTxn(id: 'tx-c', amount: 50, note: '咖啡')],
        serverResponse: const {'needs_me': [], 'system_retrying': []},
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 3, reason: '没有明确 ID 关联的相同金额不合并');
      expect(board.localCount, 1);
      expect(board.flowCount, 2);
      expect(board.cards.map((c) => c.key).toList(), ['local:rv-a', 'event:ev-b', 'txn:tx-c']);
      expect(board.cards.map((c) => c.amount).toSet(), {50.0});
    });

    test('当前成员可操作计数：他人 / 已删 / 已结 / 纯同步重试都不计', () {
      final board = buildReconcileBoard(
        localReviews: [
          _review(id: 'rv-mine'),
          _review(id: 'rv-other', extra: {'owner_id': 'mem-2'}),
          _review(id: 'rv-done', extra: {'status': 'resolved'}),
          _review(id: 'rv-del', extra: {'deleted_at': '2026-12-21T00:00:00Z'}),
        ],
        inboxEvents: [
          _event(id: 'ev-mine', direction: 'expense', kind: 'payment'),
          _event(id: 'ev-other', direction: 'expense', kind: 'payment', memberId: 'mem-2'),
          _event(id: 'ev-resolved', direction: 'expense', kind: 'payment', status: 'resolved'),
          _event(id: 'ev-ignored', direction: 'expense', kind: 'payment', status: 'ignored'),
          _event(id: 'ev-deleted', direction: 'expense', kind: 'payment', deletedAt: '2026-12-21T00:00:00Z'),
        ],
        pendingTransactions: [
          _pendingTxn(id: 'tx-mine'),
          _pendingTxn(id: 'tx-other', ownerId: 'mem-2'),
          _pendingTxn(id: 'tx-confirmed', confirmStatus: 'confirmed'),
          _pendingTxn(id: 'tx-deleted', deletedAt: '2026-12-21T00:00:00Z'),
        ],
        serverResponse: const {'needs_me': [], 'system_retrying': []},
        outboxEntries: const [
          {
            'op': 'upsert',
            'resource': 'transactions',
            'id': 'tx-offline',
            'payload': {'title': '离线入账', 'amount': 12},
            'attempts': 1,
            'status': 'failed',
            'last_error': 'HTTP 500',
            'created_at': '2026-12-21T09:00:00.000',
          },
          {
            'op': 'upsert',
            'resource': 'todos',
            'id': 't-offline',
            'payload': {'title': '离线待办'},
            'attempts': 2,
            'status': 'pending',
            'created_at': '2026-12-21T09:05:00.000',
          },
        ],
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(
        board.cards.map((c) => c.key).toList(),
        ['local:rv-mine', 'event:ev-mine', 'txn:tx-mine'],
        reason: '只保留当前成员可操作的三类卡片',
      );
      expect(board.count, 3);
      expect(board.localCount, 1);
      expect(board.flowCount, 2);
      expect(board.retrying, isNotEmpty, reason: '发件箱失败/等待只进同步重试分区');
      expect(
        board.retrying.every((r) => r.source == 'outbox'),
        isTrue,
      );
      expect(unifiedPendingReviewCount(localReviews: [_review()], outboxEntries: const [], currentMemberId: 'mem-1'), 1);
    });

    test('仅服务端 system_retrying / 仅发件箱 → 待核对数为 0，但重试列表非空', () {
      final board = buildReconcileBoard(
        serverResponse: const {
          'needs_me': [],
          'system_retrying': [
            {
              'key': 'payment_event:r1',
              'kind': 'payment_retry',
              'status': 'system_retrying',
              'title': '重试入账',
              'detail': '第 2 次重试',
            },
          ],
        },
        outboxEntries: const [
          {
            'op': 'upsert',
            'resource': 'transactions',
            'id': 'tx-offline',
            'payload': {'title': '离线入账', 'amount': 12},
            'attempts': 1,
            'status': 'failed',
            'last_error': 'HTTP 500',
            'created_at': '2026-12-21T09:00:00.000',
          },
        ],
        now: now,
      );
      expect(board.count, 0);
      expect(board.hasCards, isFalse);
      expect(board.retrying, isNotEmpty);
      expect(unifiedTodoOpenTaskCount(4, board), 4, reason: '无待核对任务时按普通待办数计');
    });

    test('待办私有卡统一计数：有核对任务时按一件任务计', () {
      final board = buildReconcileBoard(
        localReviews: [_review(id: 'rv-1')],
        pendingTransactions: [_pendingTxn(id: 'tx-1', amount: 20, note: '午餐'), _pendingTxn(id: 'tx-2', amount: 30, note: '地铁')],
        currentMemberId: 'mem-1',
        now: now,
      );
      expect(board.count, 3);
      expect(unifiedTodoOpenTaskCount(0, board), 1);
      expect(unifiedTodoOpenTaskCount(5, board), 6);
      expect(unifiedReviewTitle(board), '核对账单 · 3 笔');
      expect(unifiedReviewSubtitle(board), '本机通知 1 · 待确认流水 2');
    });

    test('保留跨日积压：昨日/上周的本机通知仍计入并保留日期', () {
      final old = _review(id: 'rv-old', occurredAt: '2026-12-18T20:15:00+08:00');
      final board = buildReconcileBoard(
        localReviews: [old, _review(id: 'rv-today')],
        now: now,
      );
      expect(board.count, 2);
      final c = board.cards.firstWhere((e) => e.reviewId == 'rv-old');
      expect(c.date, '2026-12-18');
      expect(c.occurredAt, isNotEmpty);
      // 今日净消费独立于待核对：待核对再多也不进入今日支出。
      final today = summarizeTodayConsumption(const [], now: now);
      expect(today.net, 0);
      expect(today.expense, 0);
    });
  });

  group('B1 首页今日支出 / 月预算纯函数（排除内部互转与待核对）', () {
    List<Map<String, dynamic>> txns() => [
          // 今日已确认支出 300。
          {'id': 't1', 'amount': 300.0, 'type': 'expense', 'kind': 'payment', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T08:00:00+08:00', 'note': '餐费'},
          // 今日退款 20（income + 分类「退款」）冲减消费。
          {'id': 't2', 'amount': 20.0, 'type': 'income', 'category': '退款', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T09:00:00+08:00'},
          // 今日内部互转 500：不计支出也不冲减。
          {'id': 't3', 'amount': 500.0, 'type': 'expense', 'kind': 'transfer', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T09:10:00+08:00', 'note': '转到余额宝'},
          // 今日还信用卡 120（旧口径 repayment 也排除）。
          {'id': 't4', 'amount': 120.0, 'type': 'expense', 'kind': 'repayment', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T09:20:00+08:00'},
          // 今日待核对（未确认）200：不计。
          {'id': 't5', 'amount': 200.0, 'type': 'expense', 'kind': 'payment', 'confirm_status': 'pending', 'occurred_at': '2026-12-21T10:00:00+08:00'},
          // 今日普通收入 5000：不计净消费。
          {'id': 't6', 'amount': 5000.0, 'type': 'income', 'kind': 'payment', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T10:10:00+08:00'},
          // 今日已删除 99：不计。
          {'id': 't7', 'amount': 99.0, 'type': 'expense', 'confirm_status': 'confirmed', 'deleted_at': '2026-12-21T10:20:00+08:00', 'occurred_at': '2026-12-21T10:15:00+08:00'},
          // 本月早些时候（12-02）支出 80，内部互转 60。
          {'id': 't8', 'amount': 80.0, 'type': 'expense', 'kind': 'payment', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-02T12:00:00+08:00'},
          {'id': 't9', 'amount': 60.0, 'type': 'expense', 'kind': 'transfer', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-02T12:30:00+08:00'},
          // 上月支出 999：不计入本月。
          {'id': 't10', 'amount': 999.0, 'type': 'expense', 'kind': 'payment', 'confirm_status': 'confirmed', 'occurred_at': '2026-11-30T23:30:00+08:00'},
        ];

    test('今日净消费 = 300 − 20 = 280，内部互转/还信用卡/待核对/普通收入/已删不计', () {
      final s = summarizeTodayConsumption(txns(), now: now);
      expect(s.expense, 300.0);
      expect(s.refund, 20.0);
      expect(s.net, 280.0);
      expect(s.expenseCount, 1);
      // 待核对独立：待确认 200 不影响今日支出。
      expect(s.net, isNot(contains(300.0 + 200.0)));
    });

    test('月预算已用 = 300 − 20 + 80 = 360，排除内部互转与上月；creditCardRepayment 汇总本月互转/还款', () {
      final m = summarizeMonthConsumption(txns(), now: now);
      expect(m.expense, 380.0);
      expect(m.refund, 20.0);
      expect(m.net, 360.0);
      // 本月全部 transfer/repayment：今日互转 500 + 今日还款 120 + 12-02 互转 60。
      expect(m.creditCardRepayment, 680.0);
    });

    test('只有内部互转的月份：净消费为 0（首页月预算与记账口径一致）', () {
      final onlyTransfer = [
        {'id': 'a', 'amount': 888.0, 'type': 'expense', 'kind': 'transfer', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T08:00:00+08:00'},
        {'id': 'b', 'amount': 50.0, 'type': 'income', 'kind': 'transfer', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-21T08:01:00+08:00'},
      ];
      expect(summarizeTodayConsumption(onlyTransfer, now: now).net, 0);
      expect(summarizeMonthConsumption(onlyTransfer, now: now).net, 0);
    });

    test('occurred_at 为空回退 created_at；时区按北京时间归日', () {
      final rows = [
        {'id': 'c1', 'amount': 40.0, 'type': 'expense', 'confirm_status': 'confirmed', 'occurred_at': '', 'created_at': '2026-12-20T16:30:00Z'},
        {'id': 'c2', 'amount': 10.0, 'type': 'expense', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-20T15:59:00Z'},
      ];
      final s = summarizeTodayConsumption(rows, now: now);
      expect(s.expense, 40.0, reason: 'UTC 12-20 16:30 是北京时间 12-21 00:30');
      expect(s.net, 40.0);
    });
  });

  group('B2 核对影响说明 / 最终类型纯函数', () {
    test('确认前影响文案：计入支出 / 计入收入 / 内部互转不计收支', () {
      expect(paymentReviewEffectText('expense', 'payment'), '计入支出');
      expect(paymentReviewEffectText('income', 'payment'), '计入收入');
      expect(paymentReviewEffectText('expense', 'transfer'), '内部互转不计收支');
      expect(paymentReviewEffectText('income', 'transfer'), '内部互转不计收支');
      expect(paymentReviewEffectText('expense', 'refund'), '计入支出');
      expect(paymentReviewEffectText('', 'payment'), contains('请选择方向'));
    });

    test('最终类型：互转 → transfer（无需方向），普通消费/收入 → payment；缺方向返回 null', () {
      expect(paymentReviewFinalKind(direction: 'expense', transfer: false), 'payment');
      expect(paymentReviewFinalKind(direction: 'income', transfer: false), 'payment');
      expect(paymentReviewFinalKind(direction: 'expense', transfer: true), 'transfer');
      expect(paymentReviewFinalKind(direction: 'income', transfer: true), 'transfer');
      expect(paymentReviewFinalKind(direction: '', transfer: false), isNull);
      expect(paymentReviewFinalKind(direction: '', transfer: true), 'transfer');
    });

    test('忽略说明：不写账本/不计预算与待办，并明确暂不支持撤销', () {
      final impact = paymentReviewIgnoreImpact(kind: 'transfer');
      expect(impact, contains('不会写入账本'));
      expect(impact, contains('暂不支持撤销'));
      expect(impact, contains('移除'));
    });
  });
}
