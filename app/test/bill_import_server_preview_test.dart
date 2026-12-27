// B1 账单补导：服务端只读预检（重复 / 缺金额 / 方向不明 / 转账 / 退款 / 已忽略事件）
// 以及「解除错误关联」「取消忽略」交互测试。
//
// 运行（cwd = app）：flutter test --no-pub test/bill_import_server_preview_test.dart

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/life_planner/bill_import_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/bill_import_server_preview.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _sampleResponse() => <String, dynamic>{
  'summary': <String, dynamic>{
    'total': 7,
    'importable': 1,
    'duplicates': 1,
    'events': 4,
  },
  'rows': <dynamic>[
    <String, dynamic>{
      'row': 2,
      'occurred_at': '2026-12-01T12:00:00.000Z',
      'amount': 25.0,
      'type': 'expense',
      'kind': 'payment',
      'category': '餐饮',
      'counterparty': '某餐厅',
      'note': '午餐',
      'action': 'import',
      'reason': 'ok',
      'needs_amount': false,
      'exclude_from_ledger': false,
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 3,
      'occurred_at': '2026-12-02T12:00:00.000Z',
      'amount': 30.0,
      'type': 'expense',
      'kind': 'payment',
      'category': '餐饮',
      'counterparty': '某餐厅',
      'note': '重复',
      'action': 'duplicate',
      'reason': 'duplicate_txn',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 4,
      'occurred_at': '2026-12-03T12:00:00.000Z',
      'amount': null,
      'type': 'expense',
      'kind': 'payment',
      'category': '餐饮',
      'counterparty': '缺金额商户',
      'note': '金额为空',
      'action': 'event',
      'reason': 'missing_amount',
      'needs_amount': true,
      'exclude_from_ledger': true,
      'event_id': 'ev-miss',
      'event_status': 'pending',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 5,
      'occurred_at': '2026-12-04T12:00:00.000Z',
      'amount': 12.0,
      'type': 'other',
      'kind': 'payment',
      'direction': 'unknown',
      'category': '其他',
      'counterparty': '方向不明商户',
      'note': '既非收入也非支出',
      'action': 'event',
      'reason': 'unknown_direction',
      'exclude_from_ledger': true,
      'event_id': 'ev-dir',
      'event_status': 'pending',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 6,
      'occurred_at': '2026-12-05T12:00:00.000Z',
      'amount': 100.0,
      'type': 'transfer',
      'kind': 'transfer',
      'category': '转账',
      'counterparty': '张三',
      'note': '转账',
      'action': 'event',
      'reason': 'non_ledger',
      'exclude_from_ledger': true,
      'event_id': 'ev-transfer',
      'event_status': 'recorded',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 7,
      'occurred_at': '2026-12-06T12:00:00.000Z',
      'amount': 50.0,
      'type': 'income',
      'kind': 'refund',
      'category': '退款',
      'counterparty': '某商店',
      'note': '退款',
      'action': 'event',
      'reason': 'non_ledger',
      'exclude_from_ledger': true,
      'event_id': 'ev-refund',
      'event_status': 'recorded',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 8,
      'occurred_at': '2026-12-07T12:00:00.000Z',
      'amount': 40.0,
      'type': 'expense',
      'kind': 'payment',
      'category': '餐饮',
      'counterparty': '忽略商户',
      'note': '之前忽略过的重复事件',
      'action': 'ignored',
      'reason': 'ignored_event',
      'event_id': 'ev-ignore',
      'event_status': 'ignored',
      'can_restore': true,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 9,
      'occurred_at': '2026-12-08T12:00:00.000Z',
      'amount': 66.0,
      'type': 'expense',
      'kind': 'payment',
      'category': '餐饮',
      'counterparty': '已关联商户',
      'note': '错误关联的流水',
      'action': 'event',
      'reason': 'duplicate_event',
      'event_id': 'ev-linked',
      'event_status': 'resolved',
      'linked_txn_id': 'txn-auto-1',
      'can_restore': false,
      'can_unlink': true,
    },
  ],
};

class _ServerPreviewFakeState extends AppState {
  _ServerPreviewFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = <String, dynamic>{
      'id': 'me',
      'name': '我',
      'role': 'member',
    };
  }

  Map<String, dynamic> response = _sampleResponse();
  Object? previewError;
  int previewCalls = 0;
  String? lastPreviewCsv;
  final List<String> unlinked = <String>[];
  final List<String> restored = <String>[];
  final List<String> importedCsvs = <String>[];
  final List<List<Map<String, dynamic>>> importedAssociations =
      <List<Map<String, dynamic>>>[];
  String removedTransactionId = '';
  Map<String, dynamic> importResponse = <String, dynamic>{
    'imported': 0,
    'skipped': 0,
    'errors': <dynamic>[],
    'payment_events': <String, dynamic>{'created': 0, 'skipped': 0},
    'pending_review': <String, dynamic>{
      'count': 1,
      'needs_amount': 1,
      'unknown_direction': 0,
    },
  };

  @override
  Future<Map<String, dynamic>> previewTransactionsCsv(String csv) async {
    previewCalls += 1;
    lastPreviewCsv = csv;
    final err = previewError;
    if (err != null) throw err;
    return response;
  }

  @override
  Future<Map<String, dynamic>> unlinkPaymentEvent(String id) async {
    unlinked.add(id);
    return <String, dynamic>{
      'ok': true,
      'event': <String, dynamic>{'id': id, 'status': 'recorded'},
      'removed_transaction_id': removedTransactionId.isEmpty
          ? null
          : removedTransactionId,
    };
  }

  @override
  Future<Map<String, dynamic>> restorePaymentEvent(String id) async {
    restored.add(id);
    return <String, dynamic>{
      'ok': true,
      'event': <String, dynamic>{'id': id, 'status': 'recorded'},
    };
  }

  @override
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) async {
    importedCsvs.add(csv);
    importedAssociations.add(
      associations.map((a) => Map<String, dynamic>.from(a)).toList(),
    );
    return importResponse;
  }
}

const String _validCsv = '''交易时间,交易分类,交易对方,商品说明,收/支,金额(元),交易单号
2026-12-01 12:00:00,餐饮,某餐厅,午餐,支出,25.00,S1
2026-12-02 09:00:00,转账,张三,转账,支出,100.00,S2''';

void main() {
  group('BillImportServerPreview 解析', () {
    test('解析 summary 与逐行字段，布尔兼容 bool/数字/字符串', () {
      final p = parseBillImportServerPreview(_sampleResponse());
      expect(p, isNotNull);
      final sp = p!;
      expect(sp.total, 7);
      expect(sp.importable, 1);
      expect(sp.duplicates, 1);
      expect(sp.events, 4);
      expect(sp.rows, hasLength(8));
      expect(sp.summaryLine, '共 7 行 · 可入账 1 · 重复跳过 1 · 支付事件/待核对 4');
      expect(sp.detailLine, contains('缺金额 1'));
      expect(sp.detailLine, contains('方向不明 1'));
      expect(sp.detailLine, contains('转账 1'));
      expect(sp.detailLine, contains('退款 1'));
      expect(sp.detailLine, contains('已忽略事件 1'));
      expect(sp.detailLine, contains('已关联 1'));
      expect(sp.attentionRows, hasLength(7));

      final miss = sp.rows[2];
      expect(miss.isMissingAmount, isTrue);
      expect(miss.primaryLabel, '缺金额 · 待补');
      expect(miss.needsAmount, isTrue);
      expect(miss.excludeFromLedger, isTrue);
      expect(miss.eventId, 'ev-miss');
      expect(miss.eventStatusLabel, '待补全');

      final dup = sp.rows[1];
      expect(dup.isDuplicate, isTrue);
      expect(dup.primaryLabel, '重复，已跳过');
      expect(dup.reasonLabel, '与已有流水重复');
      expect(dup.isTransfer, isFalse);
      expect(dup.isRefund, isFalse);

      final dir = sp.rows[3];
      expect(dir.isUnknownDirection, isTrue);
      expect(dir.primaryLabel, '方向不明 · 待确认');

      final transfer = sp.rows[4];
      expect(transfer.isTransfer, isTrue);
      expect(transfer.isRefund, isFalse);
      expect(transfer.primaryLabel, contains('转账'));
      expect(transfer.isEvent, isTrue);

      final refund = sp.rows[5];
      expect(refund.isRefund, isTrue);
      expect(refund.primaryLabel, '退款 · 记支付事件');

      final ignored = sp.rows[6];
      expect(ignored.isIgnored, isTrue);
      expect(ignored.canRestore, isTrue);
      expect(ignored.primaryLabel, '已忽略的重复事件');
      expect(ignored.eventStatusLabel, '已忽略');

      final linked = sp.rows[7];
      expect(linked.canUnlink, isTrue);
      expect(linked.hasLinkedTxn, isTrue);
      expect(linked.linkedTxnId, 'txn-auto-1');
      expect(linked.eventStatusLabel, '已关联流水');
    });

    test('summary 缺失时按 rows 统计；非法结构返回 null', () {
      final p = parseBillImportServerPreview(<String, dynamic>{
        'rows': <dynamic>[
          <String, dynamic>{
            'row': 1,
            'action': 'import',
            'reason': 'ok',
            'amount': '12.5',
          },
          <String, dynamic>{
            'row': 2,
            'action': 'duplicate',
            'reason': 'duplicate_txn',
            'needs_amount': 1,
          },
          <String, dynamic>{
            'row': 3,
            'action': 'ignored',
            'reason': 'ignored_event',
            'can_restore': 'true',
          },
        ],
      });
      expect(p, isNotNull);
      final sp = p!;
      expect(sp.total, 3);
      expect(sp.importable, 1);
      expect(sp.duplicates, 1);
      expect(sp.events, 1);
      expect(sp.rows[0].amount, 12.5);
      expect(sp.rows[1].needsAmount, isTrue);
      expect(sp.rows[2].canRestore, isTrue);
      expect(sp.restorableCount, 1);

      expect(parseBillImportServerPreview(null), isNull);
      expect(parseBillImportServerPreview(<String, dynamic>{}), isNull);
      expect(
        parseBillImportServerPreview(<String, dynamic>{'rows': 'bad'}),
        isNull,
      );
    });
  });

  testWidgets('补导预览展示重复/缺金额/方向不明/转账/退款/已忽略，支持取消忽略与解除错误关联', (tester) async {
    tester.view.physicalSize = const Size(400, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _ServerPreviewFakeState();
    await tester.pumpWidget(MaterialApp(home: BillImportPage(state: state)));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('bill-import-input')),
      _validCsv,
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.byKey(const ValueKey('bill-import-server-preview-loading')),
      findsOneWidget,
    );

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(state.previewCalls, 1);
    expect(state.lastPreviewCsv, isNotNull);
    // 提交预检的是本地规范化后的 CSV，含两条数据行。
    expect(state.lastPreviewCsv!, contains('某餐厅'));
    expect(state.lastPreviewCsv!, contains('张三'));
    expect(
      find.byKey(const ValueKey('bill-import-server-preview')),
      findsOneWidget,
    );
    final summary =
        tester
            .widget<Text>(
              find.byKey(const ValueKey('bill-import-server-preview-summary')),
            )
            .data ??
        '';
    expect(summary, '共 7 行 · 可入账 1 · 重复跳过 1 · 支付事件/待核对 4');
    final detail =
        tester
            .widget<Text>(
              find.byKey(const ValueKey('bill-import-server-preview-detail')),
            )
            .data ??
        '';
    expect(detail, contains('缺金额 1'));
    expect(detail, contains('方向不明 1'));
    expect(detail, contains('转账 1'));
    expect(detail, contains('退款 1'));
    expect(detail, contains('已忽略事件 1'));
    expect(detail, contains('已关联 1'));

    // 逐行展示重复、缺金额、方向不明、转账、退款、已忽略与已关联。
    expect(find.text('第 3 行 · 重复，已跳过'), findsOneWidget);
    expect(find.text('第 4 行 · 缺金额 · 待补'), findsOneWidget);
    expect(find.text('第 5 行 · 方向不明 · 待确认'), findsOneWidget);
    expect(find.textContaining('转账 · 记支付事件（不计收支）'), findsOneWidget);
    expect(find.text('第 7 行 · 退款 · 记支付事件'), findsOneWidget);
    expect(find.text('第 8 行 · 已忽略的重复事件'), findsOneWidget);
    expect(find.textContaining('已关联流水 txn-auto-1'), findsOneWidget);
    // 可入账行不在关注列表里重复展示，但本地预览仍可确认导入。
    expect(find.byKey(const ValueKey('bill-import-confirm')), findsOneWidget);

    // 1) 取消忽略：先取消，不调用；再确认，调用 restore 后立即重新预检。
    final restoreBtn = find.byKey(
      const ValueKey('bill-import-restore-ev-ignore'),
    );
    await tester.ensureVisible(restoreBtn);
    await tester.tap(restoreBtn);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('bill-import-restore-dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('bill-import-restore-cancel')));
    await tester.pumpAndSettle();
    expect(state.restored, isEmpty);

    await tester.ensureVisible(restoreBtn);
    await tester.tap(restoreBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bill-import-restore-confirm')));
    await tester.pumpAndSettle();
    expect(state.restored, <String>['ev-ignore']);
    expect(state.previewCalls, greaterThanOrEqualTo(2));
    expect(find.text('已取消忽略，事件回到待核对'), findsOneWidget);

    // 2) 解除错误关联：确认框说明自动生成流水会删除 / 既有流水保留；确认后调用 unlink。
    state.removedTransactionId = 'txn-auto-1';
    final unlinkBtn = find.byKey(
      const ValueKey('bill-import-unlink-ev-linked'),
    );
    await tester.ensureVisible(unlinkBtn);
    await tester.tap(unlinkBtn);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('bill-import-unlink-dialog')),
      findsOneWidget,
    );
    expect(find.textContaining('若这条流水是由该事件自动生成的，会一并删除'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('bill-import-unlink-cancel')));
    await tester.pumpAndSettle();
    expect(state.unlinked, isEmpty);

    await tester.ensureVisible(unlinkBtn);
    await tester.tap(unlinkBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('bill-import-unlink-confirm')));
    await tester.pumpAndSettle();
    expect(state.unlinked, <String>['ev-linked']);
    expect(find.text('已解除关联，并删除自动生成的错误流水'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('服务端预检失败只提示不阻塞补导；清空 CSV 后卡片消失', (tester) async {
    tester.view.physicalSize = const Size(400, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _ServerPreviewFakeState()..previewError = Exception('网络不可用');
    await tester.pumpWidget(MaterialApp(home: BillImportPage(state: state)));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('bill-import-input')),
      _validCsv,
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('bill-import-server-preview-error')),
      findsOneWidget,
    );
    expect(find.textContaining('仍可继续导入'), findsOneWidget);
    expect(find.byKey(const ValueKey('bill-import-confirm')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('bill-import-input')), '');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('bill-import-server-preview')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('bill-import-server-preview-error')),
      findsNothing,
    );
    expect(state.previewCalls, 1);
  });

  testWidgets('整份只有缺金额行：仍触发服务端预检，事件可提交为待核对且不直接入账', (tester) async {
    tester.view.physicalSize = const Size(400, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _ServerPreviewFakeState()
      ..response = <String, dynamic>{
        'summary': <String, dynamic>{
          'total': 1,
          'importable': 0,
          'duplicates': 0,
          'events': 1,
        },
        'rows': <dynamic>[
          <String, dynamic>{
            'row': 2,
            'occurred_at': '2026-12-03 10:00:00',
            'amount': null,
            'type': 'expense',
            'kind': 'payment',
            'direction': 'expense',
            'serial': 'S3',
            'category': '转账',
            'note': '转账',
            'counterparty': '李四',
            'action': 'event',
            'reason': 'missing_amount',
            'needs_amount': true,
            'exclude_from_ledger': true,
            'event_id': '',
            'can_restore': false,
            'can_unlink': false,
          },
        ],
      };
    await tester.pumpWidget(MaterialApp(home: BillImportPage(state: state)));
    await tester.pumpAndSettle();

    // 本地校验会判为 0 条有效、不可直接入账，但缺金额行仍要交给服务端预检。
    await tester.enterText(
      find.byKey(const ValueKey('bill-import-input')),
      '交易时间,交易分类,交易对方,商品说明,收/支,金额(元),交易单号\n'
      '2026-12-03 10:00:00,转账,李四,转账,支出,,S3',
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      find.byKey(const ValueKey('bill-import-server-preview-loading')),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(state.previewCalls, 1);
    expect(
      find.byKey(const ValueKey('bill-import-server-preview')),
      findsOneWidget,
    );
    expect(find.text('第 2 行 · 缺金额 · 待补'), findsOneWidget);
    expect(find.text('可提交'), findsOneWidget);

    final confirm = find.byKey(const ValueKey('bill-import-confirm'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    expect(find.text('确认导入（事件 1 条）'), findsOneWidget);

    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    expect(state.importedCsvs, hasLength(1));
    expect(state.importedCsvs.single, contains('李四'));
    expect(find.byKey(const ValueKey('bill-import-result')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('最终契约：解析 needs_confirmation / conflict 与候选、差异、冲突', () {
    final sp = parseBillImportServerPreview(_choiceResponse())!;
    expect(sp.total, 4);
    expect(sp.importable, 1);
    expect(sp.needsConfirmation, 2);
    expect(sp.conflicts, 1);
    expect(
      sp.summaryLine,
      '共 4 行 · 可入账 1 · 重复跳过 0 · 支付事件/待核对 0 · 待确认 2 · 冲突 1',
    );
    expect(sp.detailLine, contains('待确认候选 2'));
    expect(sp.detailLine, contains('冲突拦截 1'));
    expect(sp.attentionRows, hasLength(3));
    expect(sp.choiceRows, hasLength(3));
    expect(sp.unresolvedChoiceCount(<int>{}), 3);
    expect(sp.unresolvedChoiceCount(<int>{3, 4, 5}), 0);

    final need = sp.rows[1];
    expect(need.isNeedsConfirmation, isTrue);
    expect(need.requiresChoice, isTrue);
    expect(need.primaryLabel, '需确认 · 同日同额候选');
    expect(need.reasonLabel, contains('明确选择关联、新建或跳过'));
    expect(need.candidates, hasLength(1));
    expect(need.candidates.single.transactionId, 'txn-cand');
    expect(need.candidates.single.amount, 30.0);
    expect(need.candidates.single.dateLabel, '2026-12-02');
    expect(need.candidates.single.category, '餐饮');

    final needMulti = sp.rows[2];
    expect(needMulti.candidates, hasLength(2));
    expect(needMulti.candidates[0].transactionId, 'txn-cand-2a');
    expect(needMulti.candidates[1].transactionId, 'txn-cand-2b');

    final conflict = sp.rows[3];
    expect(conflict.isConflict, isTrue);
    expect(conflict.requiresChoice, isTrue);
    expect(conflict.primaryLabel, '冲突 · 已拦截');
    expect(conflict.reasonLabel, '金额不一致');
    expect(conflict.conflicts.single.code, 'amount_mismatch');
    expect(conflict.conflicts.single.codeLabel, '金额不一致');
    expect(conflict.differences.single.fieldLabel, '金额');
    expect(conflict.differences.single.describe, contains('金额：50.0 → 55.0'));
    expect(conflict.differences.single.describe, contains('金额不一致'));

    // 旧动作与新动作并存：可信单号复用时展示匹配流水与来源。
    final dup = parseBillImportServerPreview(<String, dynamic>{
      'rows': <dynamic>[
        <String, dynamic>{
          'row': 2,
          'action': 'duplicate',
          'reason': 'trusted_serial_match',
          'transaction_id': 'txn-old',
          'matched_by': 'trusted_serial',
        },
        <String, dynamic>{
          'row': 3,
          'action': 'needs_confirmation',
          'reason': 'single_candidate_needs_confirmation',
        },
        <String, dynamic>{
          'row': 4,
          'action': 'conflict',
          'reason': 'amount_mismatch',
        },
      ],
    })!;
    expect(dup.summaryLine, contains('待确认 1'));
    expect(dup.summaryLine, contains('冲突 1'));
    expect(dup.rows.first.reasonLabel, '可信交易单号匹配到已有流水');
    expect(dup.rows.first.matchedByLabel, '可信交易单号');
    expect(dup.rows.first.transactionId, 'txn-old');
  });

  test(
    '导入结果解析 reused / pending_confirmation / conflict_count / associations',
    () {
      final view = parseBillImportResultView(<String, dynamic>{
        'imported': 1,
        'skipped': 2,
        'errors': <dynamic>[],
        'reused': 1,
        'pending_confirmation': 1,
        'conflict_count': 1,
        'associations': <dynamic>[
          <String, dynamic>{
            'row': 3,
            'action': 'linked',
            'transaction_id': 'txn-old-3',
            'matched_by': 'trusted_serial',
          },
          <String, dynamic>{
            'row': 4,
            'action': 'skipped',
            'message': '用户选择跳过该行',
          },
          <String, dynamic>{
            'row': 5,
            'action': 'conflict',
            'message': '金额不一致',
            'differences': <dynamic>[
              <String, dynamic>{
                'field': 'amount',
                'expected': 50,
                'actual': 55,
                'message': '金额不一致',
              },
            ],
            'conflicts': <dynamic>[
              <String, dynamic>{'code': 'amount_mismatch', 'message': '金额不一致'},
            ],
          },
        ],
      });
      expect(view.reused, 1);
      expect(view.pendingConfirmation, 1);
      expect(view.conflictCount, 1);
      expect(view.hasReused, isTrue);
      expect(view.hasPendingConfirmation, isTrue);
      expect(view.hasConflictCount, isTrue);
      expect(view.associations, hasLength(3));
      expect(view.associations[0].isLinked, isTrue);
      expect(view.associations[0].label, contains('已关联既有流水'));
      expect(view.associations[1].label, '用户选择跳过该行');
      expect(view.associations[2].label, contains('冲突未入账：金额不一致'));
    },
  );

  testWidgets('需确认/冲突行必须显式选择；提交 associations 并展示复用、新建与跳过结果', (tester) async {
    tester.view.physicalSize = const Size(430, 4200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final state = _ServerPreviewFakeState()
      ..response = _choiceResponse()
      ..importResponse = <String, dynamic>{
        'imported': 1,
        'skipped': 2,
        'errors': <dynamic>[],
        'reused': 1,
        'pending_confirmation': 0,
        'conflict_count': 0,
        'associations': <dynamic>[
          <String, dynamic>{
            'row': 3,
            'action': 'linked',
            'transaction_id': 'txn-cand',
            'matched_by': 'explicit_choice',
            'message': '已关联既有流水，未新建',
          },
          <String, dynamic>{
            'row': 4,
            'action': 'linked',
            'transaction_id': 'txn-new-4',
            'matched_by': 'explicit_new',
            'message': '按用户选择新建',
          },
          <String, dynamic>{
            'row': 5,
            'action': 'skipped',
            'message': '用户选择跳过该行',
          },
        ],
      };
    await tester.pumpWidget(MaterialApp(home: BillImportPage(state: state)));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('bill-import-input')),
      _choiceCsv,
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(state.previewCalls, 1);

    expect(find.text('第 3 行 · 需确认 · 同日同额候选'), findsOneWidget);
    expect(find.text('第 4 行 · 需确认 · 同日同额候选'), findsOneWidget);
    expect(find.text('第 5 行 · 冲突 · 已拦截'), findsOneWidget);
    expect(find.textContaining('同日同额候选 1 条'), findsOneWidget);
    expect(find.textContaining('同日同额候选 2 条'), findsOneWidget);
    final conflictText =
        tester
            .widget<Text>(find.byKey(const ValueKey('bill-import-conflict-5')))
            .data ??
        '';
    expect(conflictText, contains('金额不一致'));
    expect(conflictText, contains('差异'));
    expect(conflictText, contains('金额：50.0 → 55.0'));

    final confirm = find.byKey(const ValueKey('bill-import-confirm'));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.text('请先为 3 行选择关联/新建/跳过'), findsOneWidget);
    // 冲突行不允许一键新建覆盖原账，也不提供不存在的候选关联。
    expect(find.byKey(const ValueKey('bill-import-new-5')), findsNothing);
    expect(
      find.byKey(const ValueKey('bill-import-link-5-txn-x')),
      findsNothing,
    );

    final link3 = find.byKey(const ValueKey('bill-import-link-3-txn-cand'));
    await tester.ensureVisible(link3);
    await tester.pumpAndSettle();
    await tester.tap(link3);
    await tester.pumpAndSettle();
    expect(find.text('已选择：关联流水 txn-cand'), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    expect(find.text('请先为 2 行选择关联/新建/跳过'), findsOneWidget);

    final new4 = find.byKey(const ValueKey('bill-import-new-4'));
    await tester.ensureVisible(new4);
    await tester.pumpAndSettle();
    await tester.tap(new4);
    await tester.pumpAndSettle();
    expect(find.text('已选择：新建一条流水'), findsOneWidget);
    expect(find.text('请先为 1 行选择关联/新建/跳过'), findsOneWidget);

    final skip5 = find.byKey(const ValueKey('bill-import-skip-5'));
    await tester.ensureVisible(skip5);
    await tester.pumpAndSettle();
    await tester.tap(skip5);
    await tester.pumpAndSettle();
    expect(find.text('已选择：跳过此行'), findsOneWidget);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    expect(find.text('确认导入（入账 1 条，关联 1 条，新建 1 条，跳过 1 条）'), findsOneWidget);

    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();

    expect(state.importedCsvs, hasLength(1));
    expect(state.importedCsvs.single, contains('交通'));
    expect(state.importedAssociations.single, <Map<String, dynamic>>[
      <String, dynamic>{
        'row': 3,
        'action': 'link',
        'transaction_id': 'txn-cand',
      },
      <String, dynamic>{'row': 4, 'action': 'new'},
      <String, dynamic>{'row': 5, 'action': 'skip'},
    ]);
    expect(state.previewCalls, greaterThanOrEqualTo(2));
    expect(find.byKey(const ValueKey('bill-import-result')), findsOneWidget);
    expect(find.textContaining('复用既有流水 1 条'), findsOneWidget);
    expect(find.textContaining('第 4 行：按用户选择新建'), findsOneWidget);
    expect(find.textContaining('第 5 行：用户选择跳过该行'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
  });
}

Map<String, dynamic> _choiceResponse() => <String, dynamic>{
  'summary': <String, dynamic>{
    'total': 4,
    'importable': 1,
    'duplicates': 0,
    'events': 0,
    'ignored': 0,
    'needs_confirmation': 2,
    'conflicts': 1,
  },
  'rows': <dynamic>[
    <String, dynamic>{
      'row': 2,
      'occurred_at': '2026-12-01 12:00:00',
      'amount': 25.0,
      'type': 'expense',
      'kind': 'payment',
      'direction': 'expense',
      'category': '餐饮',
      'counterparty': '某餐厅',
      'note': '午餐',
      'action': 'import',
      'reason': 'ok',
      'can_restore': false,
      'can_unlink': false,
    },
    <String, dynamic>{
      'row': 3,
      'occurred_at': '2026-12-02 12:00:00',
      'amount': 30.0,
      'type': 'expense',
      'kind': 'payment',
      'direction': 'expense',
      'category': '餐饮',
      'counterparty': '餐厅A',
      'note': '午餐',
      'action': 'needs_confirmation',
      'reason': 'single_candidate_needs_confirmation',
      'needs_amount': false,
      'exclude_from_ledger': false,
      'can_restore': false,
      'can_unlink': false,
      'candidates': <dynamic>[
        <String, dynamic>{
          'transaction_id': 'txn-cand',
          'amount_cents': 3000,
          'occurred_at': '2026-12-02T04:00:00.000Z',
          'category': '餐饮',
          'note': '午餐',
          'counterparty': '餐厅A',
          'type': 'expense',
          'kind': 'payment',
          'source': 'import',
        },
      ],
    },
    <String, dynamic>{
      'row': 4,
      'occurred_at': '2026-12-03 08:00:00',
      'amount': 4.0,
      'type': 'expense',
      'kind': 'payment',
      'direction': 'expense',
      'category': '交通',
      'counterparty': '地铁',
      'note': '通勤',
      'action': 'needs_confirmation',
      'reason': 'multiple_candidates_need_confirmation',
      'can_restore': false,
      'can_unlink': false,
      'candidates': <dynamic>[
        <String, dynamic>{
          'transaction_id': 'txn-cand-2a',
          'amount_cents': 400,
          'occurred_at': '2026-12-03T00:00:00.000Z',
          'category': '交通',
          'note': '通勤',
          'counterparty': '地铁',
          'type': 'expense',
          'kind': 'payment',
        },
        <String, dynamic>{
          'transaction_id': 'txn-cand-2b',
          'amount_cents': 400,
          'occurred_at': '2026-12-03T01:00:00.000Z',
          'category': '交通',
          'note': '通勤',
          'counterparty': '地铁',
          'type': 'expense',
          'kind': 'payment',
        },
      ],
    },
    <String, dynamic>{
      'row': 5,
      'occurred_at': '2026-12-04 09:00:00',
      'amount': 50.0,
      'type': 'expense',
      'kind': 'payment',
      'direction': 'expense',
      'category': '购物',
      'counterparty': '商店',
      'note': '日用品',
      'action': 'conflict',
      'reason': 'amount_mismatch',
      'can_restore': false,
      'can_unlink': false,
      'candidates': <dynamic>[],
      'differences': <dynamic>[
        <String, dynamic>{
          'field': 'amount',
          'expected': 50.0,
          'actual': 55.0,
          'message': '金额不一致',
        },
      ],
      'conflicts': <dynamic>[
        <String, dynamic>{
          'code': 'amount_mismatch',
          'message': '金额不一致',
          'transactionId': 'txn-x',
        },
      ],
    },
  ],
};

const String _choiceCsv = '''交易时间,交易分类,交易对方,商品说明,收/支,金额(元),交易单号
2026-12-01 12:00:00,餐饮,某餐厅,午餐,支出,25.00,S1
2026-12-02 12:00:00,餐饮,餐厅A,午餐,支出,30.00,S2
2026-12-03 08:00:00,交通,地铁,通勤,支出,4.00,S3
2026-12-04 09:00:00,购物,商店,日用品,支出,50.00,S4''';
