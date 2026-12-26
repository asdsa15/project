// 支付事件收件箱 → 跟踪售后 的轻量入口测试。
//
// 只验证入口：收件箱中「已关联到本人、已确认且可作售后来源的流水」的已入账事件卡片
// 才出现「跟踪售后」，点击后进入 AfterSalesCreatePage 并预选该流水；
// 非本人 / 未确认的关联流水不出现入口，也不打开售后页。

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/after_sales/after_sales_create_page.dart';
import 'package:lifeos_app/pages/payment_inbox_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

PaymentEventItem _resolvedEvent({
  required String id,
  required String title,
  required int amountCents,
  String? linkedTxnId,
}) {
  return PaymentEventItem.fromJson({
    'id': id,
    'kind': 'payment',
    'direction': 'expense',
    'status': 'resolved',
    'amount_cents': amountCents,
    'amount': amountCents / 100,
    'needs_amount': false,
    'exclude_from_ledger': false,
    'channel': 'notification',
    'source': 'notification',
    'merchant': title,
    'note': title,
    'occurred_at': '2026-12-20T10:00:00.000Z',
    'resolved_at': '2026-12-20T10:01:00.000Z',
    'linked_txn_id': linkedTxnId,
    'created_at': '2026-12-20T10:00:00.000Z',
    'updated_at': '2026-12-20T10:01:00.000Z',
  });
}

Map<String, dynamic> _txn({
  required String id,
  required String ownerId,
  required String note,
  required double amount,
  String confirmStatus = 'confirmed',
}) {
  return <String, dynamic>{
    'id': id,
    'owner_id': ownerId,
    'type': 'expense',
    'kind': 'payment',
    'amount': amount,
    'note': note,
    'occurred_at': '2026-12-20T10:00:00.000Z',
    'confirm_status': confirmStatus,
  };
}

/// 只读列表的假收件箱 API：本测试不触发入账/忽略/删除动作。
class _FakeInboxApi implements PaymentInboxApi {
  _FakeInboxApi(this.items);

  final List<PaymentEventItem> items;

  @override
  Future<List<PaymentEventItem>> listInbox({
    String status = 'pending',
    String? kind,
    int limit = 100,
  }) async {
    return items
        .where((e) {
          if (kind != null && e.kind != kind) return false;
          if (status == 'all') return true;
          return e.status == status;
        })
        .take(limit)
        .toList();
  }

  @override
  Future<PaymentEventItem> resolveEvent(String id, {int? amountCents}) async {
    throw UnimplementedError('not used');
  }

  @override
  Future<PaymentEventItem> ignoreEvent(String id) async {
    throw UnimplementedError('not used');
  }

  @override
  Future<bool> deleteEvent(String id) async {
    throw UnimplementedError('not used');
  }
}

class _FakeReviewApi implements NativePaymentReviewApi {
  @override
  Future<List<Map<String, dynamic>>> loadLocalReviews() async => const [];

  @override
  Future<void> ackReview(String reviewId) async {}

  @override
  Future<PaymentAiParseResult> aiParseReview(
    Map<String, dynamic> review,
  ) async {
    throw UnimplementedError('not used');
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  testWidgets('支付事件收件箱：仅本人已确认流水出现「跟踪售后」并预选该流水', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState()
      ..currentMember = <String, dynamic>{'id': 'm-owner', 'name': '我'}
      ..transactions = [
        _txn(id: 't-owner', ownerId: 'm-owner', note: '降噪耳机', amount: 199.0),
        _txn(id: 't-other', ownerId: 'm-other', note: '别人的账单', amount: 88.0),
        _txn(
          id: 't-unconfirmed',
          ownerId: 'm-owner',
          note: '未确认流水',
          amount: 55.0,
          confirmStatus: 'pending',
        ),
      ];
    addTearDown(state.dispose);

    final api = _FakeInboxApi([
      _resolvedEvent(
        id: 'evt-owner',
        title: '降噪耳机',
        amountCents: 19900,
        linkedTxnId: 't-owner',
      ),
      _resolvedEvent(
        id: 'evt-other',
        title: '别人的账单',
        amountCents: 8800,
        linkedTxnId: 't-other',
      ),
      _resolvedEvent(
        id: 'evt-unconfirmed',
        title: '未确认流水',
        amountCents: 5500,
        linkedTxnId: 't-unconfirmed',
      ),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: PaymentInboxPage(
          service: api,
          reviewApi: _FakeReviewApi(),
          state: state,
          initialStatus: 'all',
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 三张事件卡片都在；只有「本人 + 已确认」的关联流水才出现入口。
    expect(find.text('降噪耳机'), findsWidgets);
    expect(find.text('别人的账单'), findsWidgets);
    expect(find.text('未确认流水'), findsWidgets);
    expect(
      find.byKey(const ValueKey('inbox-track-after-sales-evt-owner')),
      findsOneWidget,
    );
    expect(find.text('跟踪售后'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('inbox-track-after-sales-evt-other')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('inbox-track-after-sales-evt-unconfirmed')),
      findsNothing,
    );

    // 点击入口 → AfterSalesCreatePage，来源流水预选为关联的真实流水 id。
    await tester.tap(
      find.byKey(const ValueKey('inbox-track-after-sales-evt-owner')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AfterSalesCreatePage), findsOneWidget);
    final source = tester.widget<DropdownButton<String>>(
      find.byKey(const ValueKey('after_sales_create_source')),
    );
    expect(source.value, 't-owner');
    expect(tester.takeException(), isNull);
  });
}
