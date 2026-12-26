// 本次购物（purchase flow）纯函数/解析/状态投影单测：不依赖网络与界面。

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';

Map<String, dynamic> _receiptJson({
  String status = 'committed',
  int version = 3,
  List<String> completed = const <String>[
    'transaction',
    'shopping',
    'pantry',
    'prices',
  ],
  List<String> pending = const <String>[],
  List<String> failed = const <String>[],
  List<String> undone = const <String>[],
  Map<String, dynamic>? steps,
  Map<String, dynamic>? payload,
}) => <String, dynamic>{
  'receipt_id': 'rcpt-1',
  'status': status,
  'version': version,
  'payload':
      payload ??
      <String, dynamic>{
        'merchant': ' 楼下超市 ',
        'occurred_at': '2026-12-26T20:00:00+08:00',
        'paid_cents': 3860,
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'name': '鸡蛋',
            'qty': '2',
            'unit': '盒',
            'unit_price_cents': 1200,
            'line_total_cents': 2400,
          },
        ],
      },
  'amounts': <String, dynamic>{
    'ok': true,
    'subtotal_cents': 4000,
    'discount_cents': 200,
    'surcharge_cents': 60,
    'paid_cents': 3860,
    'expected_paid_cents': 3860,
    'diff_cents': 0,
  },
  'steps':
      steps ??
      <String, dynamic>{
        'transaction': <String, dynamic>{
          'status': 'ok',
          'attempts': 1,
          'result': <String, dynamic>{
            'ok': true,
            'action': 'created',
            'status': 'created',
            'count': 1,
            'ids': <String>['txn-9'],
          },
        },
        'shopping': <String, dynamic>{
          'status': 'ok',
          'attempts': 1,
          'result': <String, dynamic>{
            'ok': true,
            'action': 'linked',
            'status': 'linked',
            'count': 2,
            'ids': <String>['s1', 's2'],
          },
        },
        'pantry': <String, dynamic>{
          'status': 'ok',
          'attempts': 1,
          'result': <String, dynamic>{
            'ok': true,
            'action': 'created',
            'status': 'created',
            'count': 1,
            'ids': <String>['p1'],
          },
        },
        'prices': <String, dynamic>{
          'status': 'ok',
          'attempts': 1,
          'result': <String, dynamic>{
            'ok': true,
            'action': 'created',
            'status': 'created',
            'count': 3,
            'ids': <String>[],
          },
        },
      },
  'completed_steps': completed,
  'pending_steps': pending,
  'failed_steps': failed,
  'undone_steps': undone,
  'txn_id': 'txn-9',
  'run_id': 'run-1',
};

void main() {
  group('金额（整数分）', () {
    test('formatCents 显示两位小数与负号', () {
      expect(formatCents(0), '¥0.00');
      expect(formatCents(5), '¥0.05');
      expect(formatCents(3860), '¥38.60');
      expect(formatCents(100000), '¥1000.00');
      expect(formatCents(-250), '-¥2.50');
    });

    test('parseYuanToCents 只做整数运算，拒绝超两位小数与负数', () {
      expect(parseYuanToCents('12'), 1200);
      expect(parseYuanToCents('12.5'), 1250);
      expect(parseYuanToCents('12.50'), 1250);
      expect(parseYuanToCents(' 1,234.50 '), 123450);
      expect(parseYuanToCents('¥12.50'), 1250);
      expect(parseYuanToCents('￥0.99'), 99);
      expect(parseYuanToCents('0'), 0);
      expect(parseYuanToCents('12.345'), isNull);
      expect(parseYuanToCents('12.'), isNull);
      expect(parseYuanToCents('-1'), isNull);
      expect(parseYuanToCents('abc'), isNull);
      expect(parseYuanToCents(''), isNull);
      expect(parseYuanToCents('999999999999'), isNull);
      // 19.99 这类在 double 下会出现 1998.9999 的金额必须精确。
      expect(parseYuanToCents('19.99'), 1999);
      expect(parseYuanToCents('0.29'), 29);
      expect(parseYuanToCents('100000000.01'), isNull);
    });

    test('yuanInputError 文案', () {
      expect(yuanInputError('', label: '实付'), isNull);
      expect(yuanInputError(' ', label: '实付', allowEmpty: false), '请填写实付');
      expect(yuanInputError('abc', label: '优惠'), '优惠格式不对：请输入数字，最多两位小数');
      expect(yuanInputError('12.50', label: '实付'), isNull);
    });

    test('expectedPaidCents = 小计 - 优惠 + 附加费', () {
      expect(
        expectedPaidCents(
          subtotalCents: 4000,
          discountCents: 200,
          surchargeCents: 60,
        ),
        3860,
      );
      expect(
        expectedPaidCents(
          subtotalCents: null,
          discountCents: 200,
          surchargeCents: 60,
        ),
        isNull,
      );
    });

    test('parseYuanToCents 覆盖 0.01~99.99 全部分值不丢失精度', () {
      for (var cents = 1; cents < 10000; cents++) {
        final text =
            '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';
        expect(parseYuanToCents(text), cents, reason: text);
      }
    });
  });

  group('数量与单位', () {
    test('qtySuffixOf 提取单位后缀', () {
      expect(qtySuffixOf('2盒'), '盒');
      expect(qtySuffixOf('1.5 kg'), 'kg');
      expect(qtySuffixOf('3'), '');
      expect(qtySuffixOf('500g'), 'g');
      expect(qtySuffixOf(null), '');
    });

    test('parseQuantity 取数量前缀', () {
      expect(parseQuantity('2盒'), 2);
      expect(parseQuantity('1.5 kg'), 1.5);
      expect(parseQuantity(2.5), 2.5);
      expect(parseQuantity('500g'), 500);
      expect(parseQuantity('abc', fallback: 1), 1);
      expect(parseQuantity(0, fallback: 1), 1);
      expect(parseQuantity(null, fallback: 1), 1);
    });

    test('formatQty 最多三位小数并去掉尾随 0', () {
      expect(formatQty(2.0), '2');
      expect(formatQty(1.5), '1.5');
      expect(formatQty(0.125), '0.125');
      expect(formatQty(0.33333), '0.333');
      expect(formatQty(0), '0');
    });

    test('formatQtyWithSuffix 拼接单位', () {
      expect(formatQtyWithSuffix(2, '2盒'), '2盒');
      expect(formatQtyWithSuffix(1, '3盒'), '1盒');
      expect(formatQtyWithSuffix(1.5, '1.5 kg'), '1.5kg');
      expect(formatQtyWithSuffix(3, null), '3');
    });

    test('qtyInputError 校验', () {
      expect(qtyInputError('', label: '买了多少'), isNull);
      expect(qtyInputError('', label: '买了多少', allowZero: false), '请填写买了多少');
      expect(qtyInputError('abc', label: '买了多少'), '买了多少请输入不小于 0 的数字');
      expect(qtyInputError('-1', label: '买了多少'), '买了多少请输入不小于 0 的数字');
      expect(qtyInputError('1.2345', label: '买了多少'), '买了多少最多保留三位小数');
      expect(qtyInputError('0', label: '买了多少'), isNull);
      expect(qtyInputError('2.5', label: '买了多少'), isNull);
    });
  });

  group('状态枚举映射', () {
    test('小票状态', () {
      expect(receiptStatusFrom('draft'), ReceiptStatus.draft);
      expect(receiptStatusFrom('partial'), ReceiptStatus.partial);
      expect(receiptStatusFrom('committed'), ReceiptStatus.committed);
      expect(receiptStatusFrom('undone'), ReceiptStatus.undone);
      expect(receiptStatusFrom('weird'), ReceiptStatus.unknown);
      expect(receiptStatusFrom(null), ReceiptStatus.unknown);
      expect(receiptStatusLabel(ReceiptStatus.committed), '已入账');
      expect(receiptStatusLabel(ReceiptStatus.undone), '已撤销');
      expect(receiptStatusLabel(ReceiptStatus.unknown), '状态未知');
    });

    test('清单项与清单状态', () {
      expect(runItemStatusFrom('bought'), RunItemStatus.bought);
      expect(runItemStatusFrom('partial'), RunItemStatus.partial);
      expect(runItemStatusFrom('remaining'), RunItemStatus.remaining);
      expect(runItemStatusFrom('substitute'), RunItemStatus.substitute);
      expect(runItemStatusFrom('extra'), RunItemStatus.extra);
      expect(runItemStatusFrom('nope'), RunItemStatus.unknown);
      expect(runItemStatusLabel(RunItemStatus.partial), '还差一些');
      expect(runItemStatusLabel(RunItemStatus.remaining), '仍缺');
      expect(runItemStatusLabel(RunItemStatus.substitute), '替代品');
      expect(runItemStatusLabel(RunItemStatus.extra), '临时加购');
      expect(shoppingRunStatusFrom('open'), ShoppingRunStatus.open);
      expect(shoppingRunStatusFrom('matched'), ShoppingRunStatus.matched);
      expect(shoppingRunStatusFrom('undone'), ShoppingRunStatus.undone);
      expect(shoppingRunStatusFrom('?'), ShoppingRunStatus.unknown);
      expect(shoppingRunStatusLabel(ShoppingRunStatus.open), '进行中');
      expect(shoppingRunStatusLabel(ShoppingRunStatus.matched), '已确认');
      expect(shoppingRunStatusLabel(ShoppingRunStatus.undone), '已撤销');
      expect(shoppingRunStatusLabel(ShoppingRunStatus.unknown), '状态未知');
    });
  });

  group('小票步骤投影', () {
    test('ok 步骤各自的完成文案（与服务端 StepResult 的 action/count 对应）', () {
      final created = projectReceiptStep(
        ReceiptStepState.fromJson('transaction', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'created',
            'status': 'created',
            'count': 1,
            'ids': <String>['txn-9'],
          },
        }),
      );
      expect(created.stateLabel, '已完成');
      expect(created.detail, '已记入一笔新账单');

      final linked = projectReceiptStep(
        ReceiptStepState.fromJson('transaction', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'linked',
            'status': 'linked',
            'count': 1,
            'ids': <String>['txn-8'],
          },
        }),
      );
      expect(linked.detail, '已关联到已有账单');

      final skipped = projectReceiptStep(
        ReceiptStepState.fromJson('transaction', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'skipped',
            'status': 'skipped',
            'count': 0,
            'ids': <String>[],
          },
        }),
      );
      expect(skipped.detail, '无需新增账单');

      final shopping = projectReceiptStep(
        ReceiptStepState.fromJson('shopping', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'linked',
            'status': 'linked',
            'count': 2,
            'ids': <String>['s1', 's2'],
          },
        }),
      );
      expect(shopping.detail, '已更新 2 项购物清单');

      final pantryZero = projectReceiptStep(
        ReceiptStepState.fromJson('pantry', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'skipped',
            'status': 'skipped',
            'count': 0,
            'ids': <String>[],
          },
        }),
      );
      expect(pantryZero.detail, '库存无需新增');

      final prices = projectReceiptStep(
        ReceiptStepState.fromJson('prices', <String, dynamic>{
          'status': 'ok',
          'result': <String, dynamic>{
            'ok': true,
            'action': 'created',
            'status': 'created',
            'count': 3,
            'ids': <String>[],
          },
        }),
      );
      expect(prices.detail, '已记录 3 条价格');
      expect(prices.isOk, isTrue);
      expect(prices.isFailed, isFalse);
    });

    test('failed 步骤展示服务端错误文案', () {
      final failed = projectReceiptStep(
        ReceiptStepState.fromJson('shopping', <String, dynamic>{
          'status': 'failed',
          'attempts': 1,
          'error': <String, dynamic>{
            'code': 'shopping_write_failed',
            'message': '购物清单暂时写不进',
          },
        }),
      );
      expect(failed.isFailed, isTrue);
      expect(failed.stateLabel, '失败');
      expect(failed.detail, '购物清单暂时写不进');
    });

    test('pending 步骤区分是否尝试过', () {
      final pendingFresh = projectReceiptStep(
        ReceiptStepState.fromJson('prices', <String, dynamic>{
          'status': 'pending',
          'attempts': 0,
        }),
      );
      expect(pendingFresh.stateLabel, '待处理');
      expect(pendingFresh.detail, '等待提交');
      expect(pendingFresh.attempts, 0);

      final pendingRetry = projectReceiptStep(
        ReceiptStepState.fromJson('prices', <String, dynamic>{
          'status': 'pending',
          'attempts': 2,
        }),
      );
      expect(pendingRetry.detail, '上次尝试未完成，可重试');
      expect(pendingRetry.attempts, 2);
    });

    test('undone 步骤说明已撤回', () {
      final undone = projectReceiptStep(
        ReceiptStepState.fromJson('pantry', <String, dynamic>{
          'status': 'undone',
        }),
      );
      expect(undone.isUndone, isTrue);
      expect(undone.stateLabel, '已撤销');
      expect(undone.detail, '这一步的写入已经撤回');
    });

    test('未知状态不崩溃', () {
      final unknown = projectReceiptStep(
        ReceiptStepState.fromJson('prices', <String, dynamic>{
          'status': 'whatever',
          'attempts': 1,
        }),
      );
      expect(unknown.stateLabel, 'whatever');
      expect(unknown.detail, '状态未知，可刷新查看服务端结果');
    });

    test('missing 步骤按待处理处理', () {
      final step = projectReceiptStep(ReceiptStepState.missing('pantry'));
      expect(step.stateLabel, '待处理');
      expect(step.detail, '等待提交');
    });
  });

  group('PurchaseReceipt 解析与可重试判定', () {
    test('已入账小票：步骤顺序、金额、商户、结论', () {
      final receipt = PurchaseReceipt.fromJson(_receiptJson());
      expect(receipt.receiptId, 'rcpt-1');
      expect(receipt.receiptStatus, ReceiptStatus.committed);
      expect(receipt.version, 3);
      expect(receipt.merchantLabel, '楼下超市');
      expect(receipt.paidCents, 3860);
      expect(receipt.amounts.paidCents, 3860);
      expect(receipt.amounts.expectedPaidCents, 3860);
      expect(receipt.payloadItems, hasLength(1));
      expect(receipt.orderedSteps.map((s) => s.step).toList(), <String>[
        'transaction',
        'shopping',
        'pantry',
        'prices',
      ]);
      expect(receipt.canRetry, isFalse);
      expect(receipt.canUndo, isTrue);
      expect(receipt.retryableSteps, isEmpty);
      expect(receipt.outcomeHeadline, '这次购物已经入账');
      expect(receipt.txnId, 'txn-9');
      expect(receipt.runId, 'run-1');
    });

    test('partial：只重试失败+待处理步骤，保持服务端顺序', () {
      final receipt = PurchaseReceipt.fromJson(
        _receiptJson(
          status: 'partial',
          completed: <String>['transaction'],
          failed: <String>['shopping'],
          pending: <String>['prices', 'pantry'],
        ),
      );
      expect(receipt.canRetry, isTrue);
      expect(receipt.retryableSteps, <String>['shopping', 'pantry', 'prices']);
      expect(receipt.outcomeHeadline, '部分完成，还有 3 个步骤需要处理');
      expect(receipt.canUndo, isTrue);
    });

    test('partial 但有步骤被撤销 → 不再续提', () {
      final receipt = PurchaseReceipt.fromJson(
        _receiptJson(
          status: 'partial',
          completed: <String>['transaction'],
          pending: <String>['pantry'],
          undone: <String>['prices'],
        ),
      );
      expect(receipt.retryableSteps, <String>['pantry']);
      expect(receipt.canRetry, isFalse);
    });

    test('draft 有待处理步骤可重试', () {
      final receipt = PurchaseReceipt.fromJson(
        _receiptJson(
          status: 'draft',
          completed: <String>[],
          pending: <String>['transaction', 'shopping', 'pantry', 'prices'],
        ),
      );
      expect(receipt.canRetry, isTrue);
      expect(receipt.canUndo, isFalse);
      expect(receipt.outcomeHeadline, '小票已保存，还没有完成入账');
    });

    test('undone 不能再重试也不能再撤销', () {
      final receipt = PurchaseReceipt.fromJson(
        _receiptJson(
          status: 'undone',
          completed: <String>[],
          undone: <String>['transaction', 'shopping', 'pantry', 'prices'],
        ),
      );
      expect(receipt.canRetry, isFalse);
      expect(receipt.canUndo, isFalse);
      expect(receipt.outcomeHeadline, '这次入账已撤销');
    });

    test('空 payload 时兜底商户、金额和未知状态', () {
      final receipt = PurchaseReceipt.fromJson(<String, dynamic>{
        'receipt_id': 'rcpt-x',
        'status': 'mystery',
      });
      expect(receipt.merchantLabel, '未填写商户');
      expect(receipt.paidCents, 0);
      expect(receipt.amounts.ok, isTrue);
      expect(receipt.steps.keys, containsAll(kPurchaseReceiptSteps));
      expect(receipt.steps['pantry']!.status, 'pending');
      expect(receipt.canRetry, isFalse);
      expect(receipt.outcomeHeadline, '小票状态待确认');
    });

    test('amounts 警告文本可读', () {
      final receipt = PurchaseReceipt.fromJson(<String, dynamic>{
        'receipt_id': 'rcpt-y',
        'status': 'draft',
        'amounts': <String, dynamic>{
          'ok': false,
          'warnings': <String>['subtotal_unknown', 'some_other_code'],
        },
      });
      expect(
        receipt.amounts.warningTexts,
        containsAll(<String>['没有填写商品小计：仍可入账，但无法自动校验分项合计', 'some_other_code']),
      );
    });
  });

  group('PurchasePreview 解析', () {
    test('规范化 payload、steps、校验问题和待关联支付事件', () {
      final preview = PurchasePreview.fromJson(<String, dynamic>{
        'receipt_id': 'rcpt-2',
        'ok': true,
        'saved': true,
        'draft': true,
        'issues': <Map<String, dynamic>>[],
        'warnings': <String>['w1'],
        'amounts': <String, dynamic>{
          'ok': true,
          'subtotal_cents': 1000,
          'discount_cents': 0,
          'surcharge_cents': 0,
          'paid_cents': 1000,
        },
        'payload': <String, dynamic>{
          'receipt_id': 'rcpt-2',
          'paid_cents': 1000,
          'items': <Map<String, dynamic>>[],
        },
        'payload_hash': 'hash-abc',
        'steps': <String>['transaction', 'shopping'],
        'transaction_candidates': <Map<String, dynamic>>[
          <String, dynamic>{
            'transaction_id': 'txn-1',
            'occurred_at': '2026-12-26T20:00:00+08:00',
            'note': '超市',
            'amount_cents': 1000,
          },
        ],
        'pending_payment_events': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'evt-1',
            'occurred_at': '2026-12-26T20:00:00+08:00',
            'merchant': '超市',
            'amount_cents': 1000,
          },
        ],
        'run': <String, dynamic>{'id': 'run-9', 'status': 'open', 'version': 2},
      });
      expect(preview.receiptId, 'rcpt-2');
      expect(preview.ok, isTrue);
      expect(preview.draft, isTrue);
      expect(preview.payload['paid_cents'], 1000);
      expect(preview.payloadHash, 'hash-abc');
      expect(preview.steps, <String>['transaction', 'shopping']);
      expect(preview.transactionCandidates.single.id, 'txn-1');
      expect(preview.pendingPaymentEvents.single.id, 'evt-1');
      expect(preview.runId, 'run-9');
      expect(preview.runStatus, 'open');
      expect(preview.runVersion, 2);
      expect(preview.allIssues, isEmpty);
      expect(preview.warnings, <String>['w1']);
    });

    test('issues 为空时回退到 amounts.issues', () {
      final preview = PurchasePreview.fromJson(<String, dynamic>{
        'receipt_id': 'rcpt-3',
        'ok': false,
        'amounts': <String, dynamic>{
          'ok': false,
          'issues': <Map<String, dynamic>>[
            <String, dynamic>{
              'code': 'amount_mismatch',
              'message': '实付与分项合计不一致',
              'field': 'paid_cents',
            },
          ],
        },
      });
      expect(preview.ok, isFalse);
      expect(preview.allIssues.single.code, 'amount_mismatch');
      expect(preview.issues, isEmpty);
    });
  });

  group('请求体构造（金额一律 int 分）', () {
    test('buildCreateRunBody：标题去空白，空标题不发送', () {
      expect(
        buildCreateRunBody(
          title: '  周六采购 ',
          shoppingItemIds: <String>['s1', 's2'],
        ),
        <String, dynamic>{
          'title': '周六采购',
          'items': <Map<String, dynamic>>[
            <String, dynamic>{'shopping_item_id': 's1'},
            <String, dynamic>{'shopping_item_id': 's2'},
          ],
        },
      );
      final noTitle = buildCreateRunBody(
        title: '   ',
        shoppingItemIds: <String>['s1'],
      );
      expect(noTitle.containsKey('title'), isFalse);
    });

    test('buildMatchBody：只带非空的可选字段', () {
      final body = buildMatchBody(
        expectedVersion: 4,
        lines: <MatchLineDraft>[
          const MatchLineDraft(title: ' 鸡蛋 ', qty: 2, shoppingItemId: 's1'),
          const MatchLineDraft(
            title: '酱油',
            qty: 1,
            shoppingItemId: 's2',
            substituteForShoppingItemId: 's2',
          ),
        ],
        releaseRemainingClaims: true,
        releaseItemIds: <String>['s3'],
        receiptId: 'rcpt-1',
      );
      expect(body['expected_version'], 4);
      expect(body['release_remaining_claims'], isTrue);
      expect(body['release_item_ids'], <String>['s3']);
      expect(body['receipt_id'], 'rcpt-1');
      final lines = body['lines'] as List<dynamic>;
      expect(lines[0], <String, dynamic>{
        'title': '鸡蛋',
        'qty': 2,
        'shopping_item_id': 's1',
      });
      expect(lines[1], <String, dynamic>{
        'title': '酱油',
        'qty': 1,
        'shopping_item_id': 's2',
        'substitute_for_shopping_item_id': 's2',
      });

      final minimal = buildMatchBody(
        expectedVersion: 1,
        lines: const <MatchLineDraft>[
          MatchLineDraft(title: '盐', qty: 1, shoppingItemId: ''),
        ],
      );
      expect(minimal['release_remaining_claims'], isFalse);
      expect(minimal.containsKey('release_item_ids'), isFalse);
      expect(minimal.containsKey('receipt_id'), isFalse);
      expect((minimal['lines'] as List<dynamic>).single, <String, dynamic>{
        'title': '盐',
        'qty': 1,
      });
    });

    test('ReceiptPayloadDraft 金额字段是 int，save_pantry 仅在食材且勾选时 true', () {
      final draft = ReceiptPayloadDraft(
        receiptId: 'rcpt-7',
        occurredAt: '2026-12-26T20:00:00+08:00',
        merchant: ' 超市 ',
        paidCents: 3860,
        subtotalCents: 4000,
        discountCents: 200,
        surchargeCents: 60,
        note: ' 备注 ',
        runId: 'run-1',
        releaseRemainingClaims: true,
        items: <ReceiptLineDraft>[
          const ReceiptLineDraft(
            name: '鸡蛋',
            qty: '2',
            unit: '盒',
            unitPriceCents: 1200,
            lineTotalCents: 2400,
            shoppingItemId: 's1',
            savePantry: true,
          ),
          const ReceiptLineDraft(
            name: '洗洁精',
            qty: '1',
            unit: '瓶',
            unitPriceCents: 1500,
            lineTotalCents: 1500,
            isFood: false,
            savePantry: true,
            substituteForShoppingItemId: 's2',
          ),
          const ReceiptLineDraft(
            name: '临时加购零食',
            qty: '1',
            unitPriceCents: 300,
            lineTotalCents: 300,
            savePantry: false,
          ),
        ],
      );
      final json = draft.toJson();
      expect(json['receipt_id'], 'rcpt-7');
      expect(json['merchant'], '超市');
      expect(json['note'], '备注');
      expect(json['paid_cents'], 3860);
      expect(json['subtotal_cents'], 4000);
      expect(json['discount_cents'], 200);
      expect(json['surcharge_cents'], 60);
      expect(json['paid_cents'], isA<int>());
      expect(json['subtotal_cents'], isA<int>());
      expect(json['discount_cents'], isA<int>());
      expect(json['surcharge_cents'], isA<int>());
      expect(json['run_id'], 'run-1');
      expect(json['release_remaining_claims'], isTrue);
      expect(json.containsKey('steps'), isFalse);
      final items = (json['items'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(items, hasLength(3));
      expect(items[0]['name'], '鸡蛋');
      expect(items[0]['qty'], '2');
      expect(items[0]['unit'], '盒');
      expect(items[0]['unit_price_cents'], 1200);
      expect(items[0]['line_total_cents'], 2400);
      expect(items[0]['unit_price_cents'], isA<int>());
      expect(items[0]['line_total_cents'], isA<int>());
      expect(items[0]['is_food'], isTrue);
      expect(items[0]['save_pantry'], isTrue);
      expect(items[0]['record_price'], isTrue);
      expect(items[0]['shopping_item_id'], 's1');
      expect(items[0]['substitute_for_shopping_item_id'], isNull);
      // 非食材即使误勾也不会送入库。
      expect(items[1]['is_food'], isFalse);
      expect(items[1]['save_pantry'], isFalse);
      expect(items[1]['substitute_for_shopping_item_id'], 's2');
      expect(items[2]['save_pantry'], isFalse);
      expect(items[2]['shopping_item_id'], isNull);
      expect(items[2]['unit_price_cents'], 300);

      for (final key in <String>[
        'paid_cents',
        'subtotal_cents',
        'discount_cents',
        'surcharge_cents',
      ]) {
        expect(json[key], isA<int>(), reason: key);
      }
    });

    test('ReceiptPayloadDraft 空可选字段发送 null 而不是空串', () {
      final json = ReceiptPayloadDraft(
        receiptId: 'rcpt-8',
        occurredAt: '2026-12-26T20:00:00+08:00',
        paidCents: 1,
        merchant: '   ',
        note: '',
        runId: '',
        items: const <ReceiptLineDraft>[
          ReceiptLineDraft(name: '水', qty: '', unitPriceCents: 1),
        ],
      ).toJson();
      expect(json['merchant'], isNull);
      expect(json['note'], isNull);
      expect(json['run_id'], isNull);
      expect(json['subtotal_cents'], isNull);
      final item =
          (json['items'] as List<dynamic>).single as Map<String, dynamic>;
      expect(item['qty'], '1');
      expect(item['unit_price_cents'], 1);
      expect(item['line_total_cents'], isNull);
      expect(item['shopping_item_id'], isNull);
    });
  });

  group('ShoppingRun 解析与结果投影', () {
    Map<String, dynamic> runJson({String status = 'matched'}) =>
        <String, dynamic>{
          'run_id': 'run-1',
          'title': '周六采购',
          'status': status,
          'version': 5,
          'receipt_id': 'rcpt-1',
          'items': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'ri-1',
              'kind': 'planned',
              'shopping_item_id': 's1',
              'title': '鸡蛋',
              'qty_text': '3盒',
              'planned_qty': 3,
              'purchased_qty': 3,
              'remaining_qty': 0,
              'status': 'bought',
            },
            <String, dynamic>{
              'id': 'ri-2',
              'kind': 'planned',
              'shopping_item_id': 's2',
              'title': '牛奶',
              'qty_text': '3盒',
              'planned_qty': 3,
              'purchased_qty': 2,
              'remaining_qty': 1,
              'status': 'partial',
            },
            <String, dynamic>{
              'id': 'ri-3',
              'kind': 'planned',
              'shopping_item_id': 's3',
              'title': '面包',
              'qty_text': '2个',
              'planned_qty': 2,
              'purchased_qty': 0,
              'remaining_qty': 2,
              'status': 'remaining',
            },
            <String, dynamic>{
              'id': 'ri-4',
              'kind': 'planned',
              'shopping_item_id': 's4',
              'title': '酱油',
              'qty_text': '1瓶',
              'planned_qty': 1,
              'substitute_qty': 1,
              'status': 'substitute',
            },
            <String, dynamic>{
              'id': 'ri-5',
              'kind': 'extra',
              'title': '可乐',
              'qty_text': '2罐',
              'purchased_qty': 2,
              'status': 'extra',
            },
            <String, dynamic>{
              'id': 'ri-6',
              'kind': 'planned',
              'shopping_item_id': 's6',
              'title': '纸巾',
              'qty_text': '1提',
              'planned_qty': 1,
              'status': 'planned',
            },
          ],
        };

    test('六类条目分别计数并给出结论', () {
      final run = ShoppingRun.fromJson(runJson());
      expect(run.runId, 'run-1');
      expect(run.title, '周六采购');
      expect(run.isMatched, isTrue);
      expect(run.version, 5);
      expect(run.receiptId, 'rcpt-1');
      expect(run.summary.planned, 1);
      expect(run.summary.bought, 1);
      expect(run.summary.partial, 1);
      expect(run.summary.remaining, 1);
      expect(run.summary.substitute, 1);
      expect(run.summary.extra, 1);
      expect(run.summary.shortfallCount, 2);
      expect(
        run.outcomeSummary,
        '已买 1 项 · 还差一些 1 项 · 仍缺 1 项 · 替代品 1 项 · 临时加购 1 项',
      );
      expect(run.plannedItems.map((e) => e.id).toList(), <String>[
        'ri-1',
        'ri-2',
        'ri-3',
        'ri-4',
        'ri-6',
      ]);
      expect(run.items[4].isExtra, isTrue);
      expect(run.items[4].isPlanned, isFalse);
      expect(run.items[1].matchReference, 's2');
    });

    test('runItemQuantityDetail 区分已买/还差/仍缺/替代/临时加购', () {
      final run = ShoppingRun.fromJson(runJson());
      expect(runItemQuantityDetail(run.items[0]), '计划 3盒 · 已买 3盒');
      expect(runItemQuantityDetail(run.items[1]), '计划 3盒 · 已买 2盒 · 还差 1盒');
      expect(runItemQuantityDetail(run.items[2]), '计划 2个 · 仍缺 2个');
      expect(runItemQuantityDetail(run.items[3]), '计划 1瓶 · 替代 1瓶');
      expect(runItemQuantityDetail(run.items[4]), '临时加购 2罐');
      expect(runItemQuantityDetail(run.items[5]), '计划 1提');
    });

    test('部分买到同时有替代时展开数量说明', () {
      final run = ShoppingRun.fromJson(<String, dynamic>{
        'run_id': 'r',
        'title': 't',
        'status': 'matched',
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'a',
            'kind': 'planned',
            'title': '牛奶',
            'qty_text': '3盒',
            'planned_qty': 3,
            'purchased_qty': 1,
            'substitute_qty': 1,
            'remaining_qty': 1,
            'status': 'partial',
          },
        ],
      });
      expect(
        runItemQuantityDetail(run.items.single),
        '计划 3盒 · 已买 1盒 · 替代 1盒 · 还差 1盒',
      );
    });

    test('open / undone 状态的结论', () {
      expect(
        ShoppingRun.fromJson(runJson(status: 'open')).outcomeSummary,
        '还没确认这次买了什么',
      );
      expect(
        ShoppingRun.fromJson(runJson(status: 'undone')).outcomeSummary,
        '这次确认已撤销，购物清单已恢复',
      );
      expect(
        ShoppingRun.fromJson(<String, dynamic>{'run_id': 'x', 'status': '?'})
            .outcomeSummary,
        '购物清单状态待确认',
      );
    });

    test('已确认但没有需要更新的条目', () {
      final run = ShoppingRun.fromJson(<String, dynamic>{
        'run_id': 'r',
        'title': 't',
        'status': 'matched',
        'items': <Map<String, dynamic>>[],
      });
      expect(run.outcomeSummary, '已确认，没有需要更新的项目');
    });
  });

  group('家庭只读视图', () {
    test('只解析 title/qty/status，忽略多余字段', () {
      final family = FamilyRunResult.fromJson(<String, dynamic>{
        'run_id': 'run-1',
        'title': '周六采购',
        'status': 'matched',
        'items': <Map<String, dynamic>>[
          <String, dynamic>{
            'title': '牛奶',
            'qty': '1盒',
            'status': 'partial',
            'unit_price_cents': 999,
            'paid_cents': 999,
            'transaction_id': 'txn-1',
          },
          <String, dynamic>{'title': '鸡蛋', 'qty': '3盒', 'status': 'bought'},
          <String, dynamic>{'title': '酱油', 'qty': '1瓶', 'status': 'substitute'},
        ],
      });
      expect(family.runId, 'run-1');
      expect(family.title, '周六采购');
      expect(family.runStatus, ShoppingRunStatus.matched);
      expect(family.items, hasLength(3));
      expect(family.items[0].title, '牛奶');
      expect(family.items[0].qty, '1盒');
      expect(family.items[0].status, 'partial');
      // partial/remaining 的数量在家庭视图里表示「还差」。
      expect(familyItemQtyText(family.items[0]), '还差 1盒');
      expect(familyItemQtyText(family.items[1]), '3盒');
      expect(familyItemQtyText(family.items[2]), '替代 1瓶');
    });

    test('remaining 显示还差', () {
      const item = FamilyRunItem(title: '面包', qty: '2个', status: 'remaining');
      expect(familyItemQtyText(item), '还差 2个');
      const extra = FamilyRunItem(title: '可乐', qty: '2罐', status: 'extra');
      expect(familyItemQtyText(extra), '2罐');
    });
  });

  group('购物候选可认领判断', () {
    test('只看自己的、未完成、未删除、未被别人认领的条目', () {
      bool claimable(Map<String, dynamic> row) =>
          isShoppingItemClaimable(row, memberId: 'u1', memberName: '小明');
      expect(
        claimable(<String, dynamic>{'id': 's1', 'owner_id': 'u1'}),
        isTrue,
      );
      expect(
        claimable(<String, dynamic>{
          'id': 's1',
          'owner_id': 'u1',
          'claimed_by': 'u1',
        }),
        isTrue,
      );
      expect(
        claimable(<String, dynamic>{
          'id': 's1',
          'owner_id': 'u1',
          'claimed_by': '小明',
        }),
        isTrue,
      );
      expect(
        claimable(<String, dynamic>{
          'id': 's1',
          'owner_id': 'u1',
          'claimed_by': '小红',
        }),
        isFalse,
      );
      expect(
        claimable(<String, dynamic>{
          'id': 's1',
          'owner_id': 'u1',
          'is_done': true,
        }),
        isFalse,
      );
      expect(
        claimable(<String, dynamic>{
          'id': 's1',
          'owner_id': 'u1',
          'deleted_at': '2026-12-26T00:00:00Z',
        }),
        isFalse,
      );
      expect(
        claimable(<String, dynamic>{'id': 's1', 'owner_id': 'u2'}),
        isFalse,
      );
    });
  });

  group('payload 冲突差异文案', () {
    test('字段路径翻成中文', () {
      expect(payloadDifferenceLabel('paid_cents'), '实付（分）');
      expect(payloadDifferenceLabel('merchant'), '商户');
      expect(payloadDifferenceLabel('items.length'), '商品条数');
      expect(payloadDifferenceLabel('items[0].name'), '第 1 项 · 名称');
      expect(
        payloadDifferenceLabel('items[1].unit_price_cents'),
        '第 2 项 · 单价（分）',
      );
      expect(payloadDifferenceLabel('items[2]'), '第 3 项');
      expect(payloadDifferenceLabel('amounts.paid'), '金额校验 · paid');
      expect(payloadDifferenceLabel('unknown_field'), 'unknown_field');
    });

    test('差异值展示：金额带人民币，其余按类型', () {
      expect(
        formatPayloadDifferenceValue('paid_cents', 3860),
        '¥38.60（3860 分）',
      );
      expect(formatPayloadDifferenceValue('merchant', '旧超市'), '旧超市');
      expect(formatPayloadDifferenceValue('merchant', ''), '（空）');
      expect(formatPayloadDifferenceValue('paid_cents', null), '（空）');
      expect(formatPayloadDifferenceValue('selected', true), '是');
      expect(formatPayloadDifferenceValue('selected', false), '否');
      expect(formatPayloadDifferenceValue('qty', 2.5), '2.5');
      expect(
        formatPayloadDifferenceValue('items', <Map<String, dynamic>>[
          <String, dynamic>{'name': '鸡蛋', 'qty': '2'},
          <String, dynamic>{'name': '牛奶', 'qty': '1'},
        ]),
        '鸡蛋 × 2、牛奶 × 1',
      );
      expect(formatPayloadDifferenceValue('items', <dynamic>[]), '（空）');
    });

    test('PayloadDifference.fromJson 读取 field/stored/incoming', () {
      final diff = PayloadDifference.fromJson(<String, dynamic>{
        'field': 'items[0].qty',
        'stored': '2',
        'incoming': '3',
      });
      expect(diff.field, 'items[0].qty');
      expect(diff.stored, '2');
      expect(diff.incoming, '3');
    });
  });
}
