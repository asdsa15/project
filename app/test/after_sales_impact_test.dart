// LifeOS 2.7.x · 售后「改一处先看影响」客户端测试。
//
// 全程使用假 LifeOsApiClient 重写 requestJson，不触网。覆盖：
//   1) 确认寄回前展示三栏；单位不明 / 已被家人认领只提示手工核对，不出勾选项；关闭零写入；
//   2) 两个库存处理选项默认不勾选；取消零写入；只勾「调整库存」提交只带该选项与库存快照；
//   3) 寄回成功但库存冲突（409）：保留选择、刷新为「只重试库存」；重试只发库存处理，不重做寄回/退款；
//   4) 更正入口只发 mode=correct 与所选更正项，只回补本次新增的差额；
//   5) 版本冲突（409）：载入最新内容、重取影响清单，再次提交用新版本与新幂等键；
//   6) 回执模型：按条目给出可重试 / 可更正项，不把已完成或已更正的项再当待办。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/after_sales/after_sales_detail_page.dart';
import 'package:lifeos_app/features/after_sales/after_sales_impact_models.dart';
import 'package:lifeos_app/features/after_sales/after_sales_models.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';

/* -------------------------------------------------------------------------- */
/*                                   测试夹                                    */
/* -------------------------------------------------------------------------- */

class _Call {
  _Call(this.method, this.path, this.body);

  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

class _FakeAfterSalesClient extends LifeOsApiClient {
  _FakeAfterSalesClient({
    required Map<String, dynamic> detail,
    required Map<String, List<Map<String, dynamic>>> previews,
  })  : detailJson = detail,
        previewQueues = previews,
        super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-api-key');

  /// GET /api/after-sales/c1 返回的最新 CaseView（成功提交后由假客户端更新）。
  Map<String, dynamic> detailJson;

  /// 每个 mode 的预览队列：队列只剩最后一个时会重复返回它。
  final Map<String, List<Map<String, dynamic>>> previewQueues;

  /// POST .../impact 的响应队列：Map → 成功响应；ApiException → 抛错。
  final List<Object> postQueue = <Object>[];
  final List<_Call> calls = <_Call>[];

  List<_Call> get impactGets => calls
      .where((c) => c.method == 'GET' && c.path.contains('/impact'))
      .toList(growable: false);

  List<_Call> get impactPosts => calls
      .where((c) => c.method == 'POST' && c.path.endsWith('/impact'))
      .toList(growable: false);

  Map<String, dynamic> _clone(Map<String, dynamic> m) =>
      Map<String, dynamic>.from(jsonDecode(jsonEncode(m)) as Map);

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    calls.add(_Call(method, path, body == null ? null : Map<String, dynamic>.from(body)));
    final uri = Uri.parse(path);
    if (method == 'GET' && uri.path == '/api/after-sales/c1') {
      return _clone(detailJson);
    }
    if (method == 'GET' && uri.path == '/api/after-sales/c1/impact') {
      final mode = uri.queryParameters['mode'] ?? 'return';
      final queue = previewQueues[mode];
      if (queue == null || queue.isEmpty) {
        throw StateError('no queued preview for mode $mode');
      }
      final next = queue.length > 1 ? queue.removeAt(0) : queue.first;
      return _clone(next);
    }
    if (method == 'POST' && uri.path == '/api/after-sales/c1/impact') {
      if (postQueue.isEmpty) throw StateError('no queued impact response');
      final next = postQueue.removeAt(0);
      if (next is ApiException) throw next;
      final m = Map<String, dynamic>.from(next as Map);
      // 成功响应即最新 CaseView（多带 results/receipts/completed/idempotent）。
      if (m['items'] is List) detailJson = _clone(m);
      return _clone(m);
    }
    throw StateError('unexpected request: $method $path');
  }
}

class _TestAppState extends AppState {
  _TestAppState(this._fakeClient);

  final _FakeAfterSalesClient _fakeClient;

  @override
  LifeOsApiClient get client => _fakeClient;
}

/* -------------------------------------------------------------------------- */
/*                                   夹具                                      */
/* -------------------------------------------------------------------------- */

const String _ts = '2026-12-27T09:00:00.000Z';

Map<String, dynamic> _item({
  String id = 'i1',
  String name = '蓝牙耳机',
  String resolution = 'return',
  String status = 'opened',
  num quantity = 1,
}) => <String, dynamic>{
      'id': id,
      'case_id': 'c1',
      'line_no': 1,
      'name': name,
      'quantity': quantity,
      'paid_cents': 12000,
      'refundable_cents': 12000,
      'refunded_cents': 0,
      'remaining_cents': 12000,
      'resolution': resolution,
      'status': status,
      'version': 1,
      'created_at': _ts,
      'updated_at': _ts,
    };

Map<String, dynamic> _receipt({
  required String id,
  required String action,
  String itemId = 'i1',
  String status = 'ok',
  List<String>? options,
  String? detail,
  String? sourceReceiptId,
}) => <String, dynamic>{
      'id': id,
      'case_id': 'c1',
      'item_id': itemId,
      'action': action,
      'status': status,
      'result': <String, dynamic>{
        if (detail != null) 'detail': detail,
        if (options != null) 'options': options,
      },
      'source_receipt_id': sourceReceiptId,
      'created_at': _ts,
      'updated_at': _ts,
    };

Map<String, dynamic> _caseJson({
  int version = 3,
  String status = 'open',
  List<Map<String, dynamic>>? items,
  List<Map<String, dynamic>>? receipts,
}) => <String, dynamic>{
      'id': 'c1',
      'owner_id': 'u1',
      'title': '耳机退货',
      'note': null,
      'status': status,
      'deadline': null,
      'source_txn_id': null,
      'receipt_id': null,
      'version': version,
      'created_at': _ts,
      'updated_at': _ts,
      'items': items ?? <Map<String, dynamic>>[_item()],
      'refunds': <Object>[],
      'events': <Object>[],
      'links': <Object>[],
      'impact_receipts': receipts ?? <Map<String, dynamic>>[],
      'totals': <String, dynamic>{
        'item_count': 1,
        'settled_item_count': 0,
        'refundable_cents': 12000,
        'refunded_cents': 0,
        'remaining_cents': 12000,
      },
    };

Map<String, dynamic> _option(
  String key,
  String label,
  String description, {
  bool available = true,
  Map<String, dynamic>? snapshot,
  String? reason,
  Map<String, dynamic>? effect,
}) => <String, dynamic>{
      'key': key,
      'label': label,
      'description': description,
      'available': available,
      'reason': reason,
      'default_checked': false,
      'effect': effect,
      'snapshot': snapshot,
    };

Map<String, dynamic> _row(String key, String title, String detail) =>
    <String, dynamic>{'key': key, 'title': title, 'detail': detail};

/// 默认的「确认寄回」预览：本次将改 [确认寄回]，两项库存处理都可用、默认不勾选。
Map<String, dynamic> _confirmPreview({int version = 3, String snapshotQty = '3'}) => <String, dynamic>{
      'mode': 'return',
      'phase': 'confirm',
      'case_id': 'c1',
      'item_id': 'i1',
      'item_name': '蓝牙耳机',
      'item_quantity': 1,
      'case_version': version,
      'item_status': 'opened',
      'sections': <String, dynamic>{
        'will_change': <Map<String, dynamic>>[
          _row('return_shipped', '确认寄回', '「蓝牙耳机」：待处理 → 已寄回（只登记寄回，不登记退款到账）。'),
        ],
        'keep': <Map<String, dynamic>>[
          _row('refund', '退款到账', '本次不登记退款到账；到账金额与时间线保持不动。'),
          _row('other_items', '其他商品', '其他条目的状态、金额与期限保持不动。'),
        ],
        'manual_check': <Map<String, dynamic>>[],
      },
      'options': <Map<String, dynamic>>[
        _option(
          'adjust_inventory',
          '调整库存',
          '按本次退货数量扣减对应授权库存（只改这一个具体商品/规格）。',
          snapshot: <String, dynamic>{'id': 'p1', 'qty_text': snapshotQty, 'updated_at': _ts},
        ),
        _option(
          'readd_shopping',
          '重新待购',
          '这次没有消耗家人认领的待购项时，把同一商品/规格加回购物清单。',
          snapshot: <String, dynamic>{'id': 's1', 'qty_text': '2', 'updated_at': _ts, 'claimed_by': '妈妈'},
        ),
      ],
      'receipts': <Object>[],
      'message': null,
    };

Map<String, dynamic> _preview({
  String mode = 'return',
  String phase = 'confirm',
  int version = 3,
  String itemStatus = 'opened',
  List<Map<String, dynamic>>? willChange,
  List<Map<String, dynamic>>? keep,
  List<Map<String, dynamic>>? manualCheck,
  List<Map<String, dynamic>>? options,
  String? message,
}) => <String, dynamic>{
      'mode': mode,
      'phase': phase,
      'case_id': 'c1',
      'item_id': 'i1',
      'item_name': '蓝牙耳机',
      'item_quantity': 1,
      'case_version': version,
      'item_status': itemStatus,
      'sections': <String, dynamic>{
        'will_change': willChange ??
            <Map<String, dynamic>>[
              _row('return_shipped', '确认寄回', '「蓝牙耳机」：待处理 → 已寄回（只登记寄回，不登记退款到账）。'),
            ],
        'keep': keep ??
            <Map<String, dynamic>>[
              _row('refund', '退款到账', '本次不登记退款到账；到账金额与时间线保持不动。'),
              _row('other_items', '其他商品', '其他条目的状态、金额与期限保持不动。'),
            ],
        'manual_check': manualCheck ?? <Map<String, dynamic>>[],
      },
      'options': options ?? <Map<String, dynamic>>[],
      'receipts': <Object>[],
      'message': message,
    };

Map<String, dynamic> _resultJson({
  required Map<String, dynamic> caseJson,
  required List<Map<String, dynamic>> results,
  bool completed = true,
  bool idempotent = false,
}) => <String, dynamic>{
      ...caseJson,
      'results': results,
      'receipts': caseJson['impact_receipts'] ?? <Object>[],
      'completed': completed,
      'idempotent': idempotent,
    };

Future<void> _pumpDetail(
  WidgetTester tester,
  _FakeAfterSalesClient client, {
  String? focusItemId,
  Size size = const Size(430, 2000),
  bool settle = true,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: AfterSalesDetailPage(
        state: _TestAppState(client),
        caseId: 'c1',
        focusItemId: focusItemId,
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump();
  }
}

void main() {
  group('影响回执模型', () {
    test('AfterSalesCase 解析 impact_receipts，并按条目给出可重试 / 可更正项', () {
      final allDone = AfterSalesCase.fromJson(_caseJson(
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping']),
          _receipt(id: 'r2', action: 'adjust_inventory'),
          _receipt(id: 'r3', action: 'readd_shopping', status: 'skipped'),
        ],
      ));
      expect(allDone.impactReceipts.length, 3);
      expect(allDone.impactReceiptsFor('i1').length, 3);
      expect(allDone.handledImpactActions('i1'), {'return_shipped', 'adjust_inventory', 'readd_shopping'});
      expect(allDone.pendingImpactRetryActions('i1'), isEmpty);
      expect(allDone.correctableImpactReceipts('i1').map((r) => r.id), ['r2']);

      // 寄回成功、库存处理都还没落地 → 两个都是待重试项。
      final pending = AfterSalesCase.fromJson(_caseJson(
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping']),
        ],
      ));
      expect(pending.pendingImpactRetryActions('i1'), ['adjust_inventory', 'readd_shopping']);
      expect(pending.correctableImpactReceipts('i1'), isEmpty);

      // 只完成其一 → 只剩另一项待重试；不会把已完成项再当待办。
      final half = AfterSalesCase.fromJson(_caseJson(
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping']),
          _receipt(id: 'r2', action: 'adjust_inventory'),
        ],
      ));
      expect(half.pendingImpactRetryActions('i1'), ['readd_shopping']);
      expect(half.correctableImpactReceipts('i1').map((r) => r.id), ['r2']);

      // 已被更正的来源回执不再提供「更正」入口。
      final corrected = AfterSalesCase.fromJson(_caseJson(
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping']),
          _receipt(id: 'r2', action: 'adjust_inventory'),
          _receipt(id: 'r3', action: 'readd_shopping'),
          _receipt(id: 'r4', action: 'inventory_correct', sourceReceiptId: 'r2'),
          _receipt(id: 'r5', action: 'shopping_correct', sourceReceiptId: 'r3'),
        ],
      ));
      expect(corrected.pendingImpactRetryActions('i1'), isEmpty);
      expect(corrected.correctableImpactReceipts('i1'), isEmpty);

      // 只有旧 events 登记寄回（没有 return_shipped 回执）的条目：不算待重试/可更正。
      final legacy = AfterSalesCase.fromJson(_caseJson(
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[_receipt(id: 'r9', action: 'adjust_inventory', itemId: 'other')],
      ));
      expect(legacy.pendingImpactRetryActions('i1'), isEmpty);
      expect(legacy.correctableImpactReceipts('i1'), isEmpty);
      expect(legacy.impactReceiptsFor('i1'), isEmpty);
    });

    test('预览与结果解析：三栏、选项默认不勾选、快照与逐项结果', () {
      final p = AfterSalesImpactPreview.fromJson(_confirmPreview(version: 7));
      expect(p.isConfirm, isTrue);
      expect(p.isRetry, isFalse);
      expect(p.isCorrect, isFalse);
      expect(p.caseVersion, 7);
      expect(p.itemQuantity, 1);
      expect(p.sections.willChange.single.title, '确认寄回');
      expect(p.sections.keep.length, 2);
      expect(p.sections.manualCheck, isEmpty);
      expect(p.options.length, 2);
      expect(p.options.every((o) => !o.defaultChecked), isTrue);
      expect(p.availableOptions.map((o) => o.key), ['adjust_inventory', 'readd_shopping']);
      expect(p.optionByKey('adjust_inventory')!.isInventory, isTrue);
      final shop = p.optionByKey('readd_shopping')!;
      expect(shop.isShopping, isTrue);
      expect(shop.snapshot!['qty_text'], '2');
      expect(shop.snapshot!['claimed_by'], '妈妈');

      // 不可用选项：保留在 options 中，available=false，快照为空。
      final manual = AfterSalesImpactPreview.fromJson(_preview(options: <Map<String, dynamic>>[
        _option('adjust_inventory', '调整库存', '按本次退货数量扣减对应授权库存。', available: false, reason: '数量不明，请手工核对。'),
      ]));
      expect(manual.availableOptions, isEmpty);
      expect(manual.options.single.available, isFalse);
      expect(manual.options.single.reason, '数量不明，请手工核对。');
      expect(manual.options.single.snapshot, isNull);

      final r = AfterSalesImpactResult.fromJson(_resultJson(
        caseJson: _caseJson(),
        results: <Map<String, dynamic>>[
          <String, dynamic>{'action': 'adjust_inventory', 'status': 'ok', 'detail': '已调整', 'receipt_id': 'r2'},
          <String, dynamic>{'action': 'return_shipped', 'status': 'skipped', 'detail': null, 'receipt_id': null},
        ],
      ));
      expect(r.results.length, 2);
      expect(r.results.first.action, 'adjust_inventory');
      expect(r.results.first.detail, '已调整');
      expect(r.results.last.status, 'skipped');
      expect(r.completed, isTrue);
      expect(r.idempotent, isFalse);
      expect(r.hasConflict, isFalse);
      expect(r.caseView.id, 'c1');
      expect(r.caseView.version, 3);
      expect(impactOutcomeStatusLabel('ok'), '已完成');
      expect(impactOutcomeStatusLabel('skipped'), '无需改动');
      expect(impactOutcomeStatusLabel('conflict'), '需重新确认');
      expect(impactActionLabel('return_shipped'), '确认寄回');
      expect(impactActionLabel('adjust_inventory'), '调整库存');
      expect(impactActionLabel('readd_shopping'), '重新待购');
      expect(impactActionLabel('inventory_correct'), '更正库存调整');
      expect(impactActionLabel('shopping_correct'), '更正重新待购');
    });
  });

  group('确认寄回前看影响', () {
    testWidgets('展示三栏；单位不明 / 已被家人认领只提示手工核对，不出勾选项；知道了零写入', (tester) async {
      const adjustReason = '整单里这件商品数量不明，无法确定要调整哪个规格的库存，请手工核对。';
      const readdReason = '待购清单已有同规格且已被家人认领；不会覆盖认领，请手工核对数量差。';
      final manualPreview = _preview(
        options: <Map<String, dynamic>>[
          _option('adjust_inventory', '调整库存', '按本次退货数量扣减对应授权库存。', available: false, reason: adjustReason),
          _option('readd_shopping', '重新待购', '把同一商品/规格加回购物清单。', available: false, reason: readdReason),
        ],
        manualCheck: <Map<String, dynamic>>[
          _row('manual_adjust_inventory', '调整库存：请手工核对', adjustReason),
          _row('manual_readd_shopping', '重新待购：请手工核对', readdReason),
        ],
        message: '这件商品无法自动对应到具体规格，建议手工核对后再处理库存/待购。',
      );
      final client = _FakeAfterSalesClient(
        detail: _caseJson(),
        previews: <String, List<Map<String, dynamic>>>{'return': <Map<String, dynamic>>[manualPreview]},
      );
      await _pumpDetail(tester, client);
      expect(find.text('确认寄回'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('after_sales_event_i1')));
      await tester.pumpAndSettle();

      expect(find.text('确认寄回前，先看影响'), findsOneWidget);
      expect(find.text('本次将改'), findsOneWidget);
      expect(find.text('保留不动'), findsOneWidget);
      expect(find.text('需核对'), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_section_will_change')), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_section_keep')), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_section_manual_check')), findsOneWidget);
      expect(find.textContaining('整单里这件商品数量不明'), findsWidgets);
      expect(find.textContaining('不会覆盖认领'), findsWidgets);
      expect(find.byKey(const ValueKey('impact_checkbox_adjust_inventory')), findsNothing);
      expect(find.byKey(const ValueKey('impact_checkbox_readd_shopping')), findsNothing);
      expect(find.byKey(const ValueKey('impact_option_adjust_inventory')), findsNothing);
      expect(find.text('知道了'), findsOneWidget);

      final gets = client.impactGets;
      expect(gets.length, 1);
      expect(gets.single.path, contains('/api/after-sales/c1/impact'));
      expect(gets.single.path, contains('item_id=i1'));
      expect(gets.single.path, contains('mode=return'));

      // 「知道了」只是关闭：不提交任何写请求。
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();
      expect(find.text('确认寄回前，先看影响'), findsNothing);
      expect(client.impactPosts, isEmpty);
      expect(client.calls.where((c) => c.method != 'GET'), isEmpty);
    });

    testWidgets('两个选项默认不勾选；取消零写入；只勾调整库存提交只带该选项与库存快照，并逐项显示回执', (tester) async {
      final client = _FakeAfterSalesClient(
        detail: _caseJson(),
        previews: <String, List<Map<String, dynamic>>>{
          'return': <Map<String, dynamic>>[_confirmPreview(version: 3)],
        },
      );
      final successCase = _caseJson(
        version: 4,
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory'], detail: '已确认寄回'),
          _receipt(id: 'r2', action: 'adjust_inventory', detail: '冰箱库存已由 3 调整为 2。'),
        ],
      );
      client.postQueue.add(_resultJson(
        caseJson: successCase,
        results: const <Map<String, dynamic>>[
          {'action': 'return_shipped', 'status': 'ok', 'detail': '已确认寄回', 'receipt_id': 'r1'},
          {'action': 'adjust_inventory', 'status': 'ok', 'detail': '冰箱库存已由 3 调整为 2。', 'receipt_id': 'r2'},
        ],
      ));

      await _pumpDetail(tester, client);
      await tester.tap(find.byKey(const ValueKey('after_sales_event_i1')));
      await tester.pumpAndSettle();

      expect(find.text('确认寄回前，先看影响'), findsOneWidget);
      expect(find.text('调整库存'), findsOneWidget);
      expect(find.text('重新待购'), findsOneWidget);
      expect(find.textContaining('默认不勾选'), findsOneWidget);
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isFalse,
      );
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_readd_shopping'))).value,
        isFalse,
      );

      // 取消 → 关弹层、零写入。
      await tester.tap(find.byKey(const ValueKey('impact_cancel')));
      await tester.pumpAndSettle();
      expect(client.calls.where((c) => c.method != 'GET'), isEmpty);
      expect(find.text('确认寄回前，先看影响'), findsNothing);
      expect(find.text('确认寄回'), findsOneWidget);

      // 重开 → 只勾「调整库存」→ 提交。
      await tester.tap(find.byKey(const ValueKey('after_sales_event_i1')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isFalse,
        reason: '重新打开仍应默认不勾选',
      );
      await tester.tap(find.byKey(const ValueKey('impact_option_adjust_inventory')));
      await tester.pump();
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isTrue,
      );
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_readd_shopping'))).value,
        isFalse,
      );
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(client.impactPosts.length, 1);
      final body = client.impactPosts.single.body!;
      expect(body['mode'], 'return');
      expect(body['item_id'], 'i1');
      expect(body['expected_version'], 3);
      expect((body['idempotency_key'] as String).isNotEmpty, isTrue);
      expect(body['options'], <String, dynamic>{'adjust_inventory': true});
      expect(body['expected'], <String, dynamic>{
        'inventory': <String, dynamic>{'id': 'p1', 'qty_text': '3', 'updated_at': _ts},
      });
      expect(body.containsKey('note'), isFalse);
      expect(body.containsKey('shipment'), isFalse);
      // 没有走旧的登记寄回 / 退款接口。
      expect(client.calls.where((c) => c.path.contains('/events') || c.path.contains('/refunds')), isEmpty);

      expect(find.text('逐项回执'), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_result_return_shipped')), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_result_adjust_inventory')), findsOneWidget);
      expect(find.text('已完成'), findsNWidgets(2));
      expect(find.textContaining('冰箱库存已由 3 调整为 2'), findsOneWidget);

      // 「完成」关闭后，详情页用服务端返回的最新售后单刷新：已寄回、可更正、不再可重试。
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();
      expect(find.text('逐项回执'), findsNothing);
      expect(find.text('确认寄回'), findsNothing);
      expect(find.text('登记等待退款'), findsWidgets);
      expect(find.byKey(const ValueKey('after_sales_impact_retry_i1')), findsNothing);
      expect(find.byKey(const ValueKey('after_sales_impact_correct_i1')), findsOneWidget);
    });

    testWidgets('提交遇版本冲突：载入最新内容并重取影响清单，再次提交用新版本与新幂等键', (tester) async {
      final client = _FakeAfterSalesClient(
        detail: _caseJson(version: 3),
        previews: <String, List<Map<String, dynamic>>>{
          'return': <Map<String, dynamic>>[
            _confirmPreview(version: 3, snapshotQty: '3'),
            _confirmPreview(version: 4, snapshotQty: '4'),
          ],
        },
      );
      client.postQueue.add(ApiException(
        409,
        '售后单已被其他操作更新，请载入最新版本后重试',
        code: 'version_conflict',
        body: <String, dynamic>{
          'latest': _caseJson(version: 4),
          'current_version': 4,
          'expected_version': 3,
        },
      ));
      final successCase = _caseJson(
        version: 5,
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory'], detail: '已确认寄回'),
          _receipt(id: 'r2', action: 'adjust_inventory', detail: '冰箱库存已由 4 调整为 3。'),
        ],
      );
      client.postQueue.add(_resultJson(
        caseJson: successCase,
        results: const <Map<String, dynamic>>[
          {'action': 'return_shipped', 'status': 'ok', 'detail': '已确认寄回', 'receipt_id': 'r1'},
          {'action': 'adjust_inventory', 'status': 'ok', 'detail': '冰箱库存已由 4 调整为 3。', 'receipt_id': 'r2'},
        ],
      ));

      await _pumpDetail(tester, client);
      await tester.tap(find.byKey(const ValueKey('after_sales_event_i1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('impact_option_adjust_inventory')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('impact_error')), findsOneWidget);
      expect(find.textContaining('售后单刚被其他操作更新'), findsOneWidget);
      // 冲突后重取了一份最新预览（版本 4），并保留用户的勾选。
      expect(client.impactGets.length, 2);
      expect(client.impactGets.last.path, contains('mode=return'));
      expect(client.impactGets.last.path, contains('item_id=i1'));
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isTrue,
      );
      expect(find.text('确认寄回'), findsWidgets); // 主按钮仍可再次确认

      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(client.impactPosts.length, 2);
      final first = client.impactPosts[0].body!;
      final second = client.impactPosts[1].body!;
      expect(first['expected_version'], 3);
      expect(second['expected_version'], 4, reason: '再次提交必须用最新版本（不是页面旧值）');
      expect(second['idempotency_key'], isNot(first['idempotency_key']));
      expect(second['options'], <String, dynamic>{'adjust_inventory': true});
      expect(second['expected'], <String, dynamic>{
        'inventory': <String, dynamic>{'id': 'p1', 'qty_text': '4', 'updated_at': _ts},
      });
      expect(find.text('逐项回执'), findsOneWidget);
      expect(find.textContaining('冰箱库存已由 4 调整为 3'), findsOneWidget);
    });
  });

  group('只重试库存 / 更正本次新增差额', () {
    testWidgets('寄回成功但库存冲突：保留选择、显示逐项结果；同弹层重试只发未完成的库存处理，不重做寄回/退款', (tester) async {
      const reason = '冰箱库存与核对时不一致（现为 1），请按最新库存重新确认。';
      final afterShip = _caseJson(
        version: 4,
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory'], detail: '已确认寄回'),
        ],
      );
      final retryPreview = _preview(
        phase: 'retry',
        version: 4,
        itemStatus: 'return_shipped',
        willChange: const <Map<String, dynamic>>[],
        message: '寄回已经成功登记，不会重复登记或重做退款；只需重新确认未完成的库存处理。',
        options: <Map<String, dynamic>>[
          _option(
            'adjust_inventory',
            '调整库存',
            '按本次退货数量扣减对应授权库存（只改这一个具体商品/规格）。',
            snapshot: <String, dynamic>{'id': 'p1', 'qty_text': '1', 'updated_at': '2026-12-27T09:05:00.000Z'},
            effect: _row('adjust_inventory', '调整库存', '冰箱：1 → 0；只改这一个规格的授权库存。'),
          ),
        ],
      );
      final client = _FakeAfterSalesClient(
        detail: _caseJson(),
        previews: <String, List<Map<String, dynamic>>>{
          'return': <Map<String, dynamic>>[_confirmPreview(version: 3, snapshotQty: '3')],
        },
      );
      client.postQueue.add(ApiException(
        409,
        reason,
        code: 'inventory_conflict',
        body: <String, dynamic>{
          'latest': afterShip,
          'preview': retryPreview,
          'results': <Map<String, dynamic>>[
            {'action': 'return_shipped', 'status': 'ok', 'detail': '已确认寄回', 'receipt_id': 'r1'},
            {'action': 'adjust_inventory', 'status': 'conflict', 'detail': reason, 'receipt_id': null},
          ],
          'receipts': afterShip['impact_receipts'],
          'item_id': 'i1',
          'mode': 'return',
        },
      ));
      client.postQueue.add(_resultJson(
        caseJson: _caseJson(
          version: 5,
          items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
          receipts: <Map<String, dynamic>>[
            _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory'], detail: '已确认寄回'),
            _receipt(id: 'r2', action: 'adjust_inventory', detail: '冰箱库存已由 1 调整为 0。'),
          ],
        ),
        results: const <Map<String, dynamic>>[
          {'action': 'adjust_inventory', 'status': 'ok', 'detail': '冰箱库存已由 1 调整为 0。', 'receipt_id': 'r2'},
        ],
      ));

      await _pumpDetail(tester, client);
      await tester.tap(find.byKey(const ValueKey('after_sales_event_i1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('impact_option_adjust_inventory')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(client.impactPosts.length, 1);
      final first = client.impactPosts.single.body!;
      expect(client.impactGets.length, 1, reason: '冲突响应已带最新预览，不必额外重取');

      // 冲突后：错误原因 + 逐项结果 + 重试态（预览来自 409 body.preview）。
      expect(find.byKey(const ValueKey('impact_error')), findsOneWidget);
      expect(find.textContaining('冰箱库存与核对时不一致'), findsWidgets);
      expect(find.byKey(const ValueKey('impact_result_return_shipped')), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_result_adjust_inventory')), findsOneWidget);
      expect(find.text('需重新确认'), findsOneWidget);
      expect(find.text('继续处理库存影响'), findsOneWidget);
      expect(find.textContaining('寄回已经成功登记'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('impact_primary')),
          matching: find.text('重试库存处理'),
        ),
        findsOneWidget,
      );
      // 保留用户已勾的「调整库存」（基于最新快照重试）；重试态不再出现「重新待购」。
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isTrue,
      );
      expect(find.byKey(const ValueKey('impact_checkbox_readd_shopping')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(client.impactPosts.length, 2);
      final second = client.impactPosts[1].body!;
      expect(first['expected_version'], 3);
      expect(first['expected'], <String, dynamic>{
        'inventory': <String, dynamic>{'id': 'p1', 'qty_text': '3', 'updated_at': _ts},
      });
      expect(second['mode'], 'return');
      expect(second['item_id'], 'i1');
      expect(second['expected_version'], 4);
      expect(second['options'], <String, dynamic>{'adjust_inventory': true});
      expect(second['expected'], <String, dynamic>{
        'inventory': <String, dynamic>{'id': 'p1', 'qty_text': '1', 'updated_at': '2026-12-27T09:05:00.000Z'},
      });
      expect((second['expected'] as Map).containsKey('shopping'), isFalse);
      expect(second['idempotency_key'], isNot(first['idempotency_key']));
      // 重试不带备注/物流，也不会重新提交「确认寄回」；没有任何退款/事件写入。
      expect(second.containsKey('note'), isFalse);
      expect(second.containsKey('shipment'), isFalse);
      expect(client.calls.where((c) => c.method == 'POST' && !c.path.endsWith('/impact')), isEmpty);
      expect(client.calls.where((c) => c.path.contains('/events') || c.path.contains('/refunds')), isEmpty);
      expect(find.text('逐项回执'), findsOneWidget);
      expect(find.textContaining('冰箱库存已由 1 调整为 0'), findsOneWidget);
    });

    testWidgets('详情页对「寄回已成功、库存未完成」的条目提供重试入口，点开为仅重试库存清单', (tester) async {
      final shipped = _caseJson(
        version: 4,
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: <Map<String, dynamic>>[
          _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping'], detail: '已确认寄回'),
        ],
      );
      final retryPreview = _preview(
        phase: 'retry',
        version: 4,
        itemStatus: 'return_shipped',
        willChange: const <Map<String, dynamic>>[],
        message: '寄回已经成功登记，不会重复登记或重做退款；只需重新确认未完成的库存处理。',
        options: <Map<String, dynamic>>[
          _option(
            'adjust_inventory',
            '调整库存',
            '按本次退货数量扣减对应授权库存（只改这一个具体商品/规格）。',
            snapshot: <String, dynamic>{'id': 'p1', 'qty_text': '1', 'updated_at': '2026-12-27T09:05:00.000Z'},
          ),
          _option(
            'readd_shopping',
            '重新待购',
            '把同一商品/规格加回购物清单。',
            snapshot: <String, dynamic>{'id': 's1', 'qty_text': '2', 'updated_at': '2026-12-27T09:05:00.000Z', 'claimed_by': '妈妈'},
          ),
        ],
      );
      final client = _FakeAfterSalesClient(
        detail: shipped,
        previews: <String, List<Map<String, dynamic>>>{
          'return': <Map<String, dynamic>>[retryPreview],
        },
      );
      await _pumpDetail(tester, client);
      expect(find.byKey(const ValueKey('after_sales_impact_retry_i1')), findsOneWidget);
      expect(find.byKey(const ValueKey('after_sales_event_i1')), findsOneWidget);
      expect(find.byKey(const ValueKey('after_sales_impact_correct_i1')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('after_sales_impact_retry_i1')));
      await tester.pumpAndSettle();
      expect(find.text('继续处理库存影响'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('impact_primary')),
          matching: find.text('重试库存处理'),
        ),
        findsOneWidget,
      );
      // 新打开的弹层：两个待处理项仍默认不勾选，未勾选时不能点重试。
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_adjust_inventory'))).value,
        isFalse,
      );
      expect(
        tester.widget<Checkbox>(find.byKey(const ValueKey('impact_checkbox_readd_shopping'))).value,
        isFalse,
      );
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('impact_primary'))).onPressed,
        isNull,
      );
      expect(find.textContaining('勾选要继续处理的项后'), findsOneWidget);
      expect(client.impactPosts, isEmpty);
    });

    testWidgets('更正入口只发 mode=correct 与所选更正项：只回补本次新增差额，不带寄回/备注/退款', (tester) async {
      final receipts = <Map<String, dynamic>>[
        _receipt(id: 'r1', action: 'return_shipped', options: const ['adjust_inventory', 'readd_shopping'], detail: '已确认寄回'),
        _receipt(id: 'r2', action: 'adjust_inventory', detail: '冰箱库存已由 3 调整为 2。'),
        _receipt(id: 'r3', action: 'readd_shopping', detail: '待购清单已加回 1 件（未被认领）。'),
      ];
      final shipped = _caseJson(
        version: 5,
        items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
        receipts: receipts,
      );
      final correctPreview = _preview(
        mode: 'correct',
        phase: 'correct',
        version: 5,
        itemStatus: 'return_shipped',
        willChange: const <Map<String, dynamic>>[
          {'key': 'inventory_correct', 'title': '更正库存调整', 'detail': '冰箱库存加回 1；只抵消本次寄回新增的差额。'},
        ],
        keep: const <Map<String, dynamic>>[
          {'key': 'original_txn', 'title': '原消费', 'detail': '原消费流水与金额保持不动。'},
          {'key': 'other_items', 'title': '其他商品与后来修改', 'detail': '其他商品、后来修改的数量与家人认领保持不动。'},
        ],
        message: '更正只抵消本次新增的差额；原消费、其他商品与后来的修改保持不动。',
        options: <Map<String, dynamic>>[
          _option(
            'inventory_correct',
            '更正库存调整',
            '把当时扣掉的那一份加回对应授权库存。',
            snapshot: <String, dynamic>{'id': 'p1', 'qty_text': '2', 'updated_at': '2026-12-27T09:30:00.000Z'},
            effect: _row('inventory_correct', '更正库存调整', '冰箱：2 → 3；只回补本次寄回新增的 1。'),
          ),
        ],
      );
      final client = _FakeAfterSalesClient(
        detail: shipped,
        previews: <String, List<Map<String, dynamic>>>{
          'correct': <Map<String, dynamic>>[correctPreview],
        },
      );
      client.postQueue.add(_resultJson(
        caseJson: _caseJson(
          version: 6,
          items: <Map<String, dynamic>>[_item(status: 'return_shipped')],
          receipts: <Map<String, dynamic>>[
            ...receipts,
            _receipt(id: 'r4', action: 'inventory_correct', detail: '已把 1 件加回对应授权库存。', sourceReceiptId: 'r2'),
          ],
        ),
        results: const <Map<String, dynamic>>[
          {'action': 'inventory_correct', 'status': 'ok', 'detail': '已把 1 件加回对应授权库存。', 'receipt_id': 'r4'},
        ],
      ));

      await _pumpDetail(tester, client);
      expect(find.byKey(const ValueKey('after_sales_impact_retry_i1')), findsNothing);
      expect(find.byKey(const ValueKey('after_sales_impact_correct_i1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('after_sales_impact_correct_i1')));
      await tester.pumpAndSettle();

      expect(find.text('更正库存影响'), findsWidgets);
      expect(find.text('更正库存调整'), findsWidgets);
      expect(find.text('更正重新待购'), findsNothing);
      final correctGet = client.impactGets.single;
      expect(correctGet.path, contains('mode=correct'));
      expect(correctGet.path, contains('item_id=i1'));
      expect(find.byKey(const ValueKey('impact_section_will_change')), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_section_keep')), findsOneWidget);
      expect(find.text('确认更正'), findsOneWidget);
      // 未勾选任何更正项时不能提交。
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('impact_primary'))).onPressed,
        isNull,
      );
      expect(find.textContaining('勾选要更正的项目后'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('impact_option_inventory_correct')));
      await tester.pump();
      expect(find.text('确认更正'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('impact_primary')));
      await tester.pumpAndSettle();

      expect(client.impactPosts.length, 1);
      final body = client.impactPosts.single.body!;
      expect(body['mode'], 'correct');
      expect(body['item_id'], 'i1');
      expect(body['expected_version'], 5);
      expect((body['idempotency_key'] as String).isNotEmpty, isTrue);
      expect(body['options'], <String, dynamic>{'inventory_correct': true});
      expect(body['expected'], <String, dynamic>{
        'inventory': <String, dynamic>{'id': 'p1', 'qty_text': '2', 'updated_at': '2026-12-27T09:30:00.000Z'},
      });
      expect((body['expected'] as Map).containsKey('shopping'), isFalse);
      expect(body.containsKey('note'), isFalse);
      expect(body.containsKey('shipment'), isFalse);
      // 更正不会再走寄回事件、退款登记，也没有重新提交原始的库存调整/重新待购。
      expect(client.calls.where((c) => c.path.contains('/events') || c.path.contains('/refunds')), isEmpty);
      expect(client.calls.where((c) => c.method == 'POST' && !c.path.endsWith('/impact')), isEmpty);

      expect(find.text('逐项回执'), findsOneWidget);
      expect(find.byKey(const ValueKey('impact_result_inventory_correct')), findsOneWidget);
      expect(find.textContaining('已把 1 件加回对应授权库存'), findsOneWidget);
    });
  });

  group('周决策定位 focusItemId', () {
    testWidgets('数据到达后滚动到目标条目并短暂高亮；其他条目没有 focus key', (tester) async {
      final items = <Map<String, dynamic>>[
        for (var i = 1; i <= 16; i++) _item(id: 'i$i', name: '商品 $i'),
      ];
      final client = _FakeAfterSalesClient(
        detail: _caseJson(items: items),
        previews: <String, List<Map<String, dynamic>>>{},
      );
      await _pumpDetail(
        tester,
        client,
        focusItemId: 'i14',
        size: const Size(430, 900),
        settle: false,
      );
      await tester.pump(const Duration(milliseconds: 320));

      final focusFinder = find.byKey(const ValueKey('after-sales-focus-i14'));
      expect(focusFinder, findsOneWidget);
      expect(find.byKey(const ValueKey('after_sales_item_i14')), findsOneWidget);
      final rect = tester.getRect(focusFinder);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.top, lessThan(screen.height));
      expect(rect.bottom, greaterThan(0));
      // 第 1 条原本在首屏内；滚到第 14 条后它已离开视口，说明确实滚动过去了。
      expect(
        find.byKey(const ValueKey('after_sales_item_i1')).hitTestable(),
        findsNothing,
      );

      bool isHighlight(Widget w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration! as BoxDecoration).border is Border &&
          ((w.decoration! as BoxDecoration).border! as Border).top.width == 1.5;
      expect(
        find.descendant(of: focusFinder, matching: find.byWidgetPredicate(isHighlight)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('after_sales_item_i1')),
          matching: find.byWidgetPredicate(isHighlight),
        ),
        findsNothing,
      );

      // 约 2.6 秒后高亮渐隐，但 key 保留（仍可被定位/测试找到）。
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('after-sales-focus-i14')), findsOneWidget);
      expect(
        find.descendant(of: focusFinder, matching: find.byWidgetPredicate(isHighlight)),
        findsNothing,
      );
    });

    testWidgets('未知条目 id 静默忽略：不报错、不弹提示、也不加 focus key', (tester) async {
      final client = _FakeAfterSalesClient(
        detail: _caseJson(
          items: <Map<String, dynamic>>[_item(), _item(id: 'i2', name: '充电器')],
        ),
        previews: <String, List<Map<String, dynamic>>>{},
      );
      await _pumpDetail(
        tester,
        client,
        focusItemId: 'missing-item',
        size: const Size(430, 900),
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('after_sales_item_i1')), findsOneWidget);
      expect(find.byKey(const ValueKey('after-sales-focus-i1')), findsNothing);
      expect(find.byKey(const ValueKey('after-sales-focus-missing-item')), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('耳机退货'), findsOneWidget);
    });
  });
}
