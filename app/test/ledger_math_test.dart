// 账本整数分口径：净支出 / 退款 / 结余统一算法测试（与总方案 B1 虚构样本一致）。
// 运行（cwd = app）：flutter test --no-pub test/ledger_math_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/ledger_math.dart';

Map<String, dynamic> _tx(
  double amount, {
  String type = 'expense',
  String kind = 'payment',
  String category = '餐饮',
}) => <String, dynamic>{
  'amount': amount,
  'type': type,
  'kind': kind,
  'category': category,
};

void main() {
  test('同期样本：家庭 80 + 个人 20 − 退款 15 = 净支出 85，结余 = 收入 − 净支出', () {
    final all = LedgerPeriodNet.fromTransactions(<Map<String, dynamic>>[
      _tx(80, category: '日用'),
      _tx(20, category: '餐饮'),
      _tx(15, type: 'income', kind: 'refund', category: '退款'),
      _tx(100, kind: 'transfer', category: '信用卡还款'),
      _tx(8000, type: 'income', category: '工资'),
    ]);
    expect(all.incomeCents, 800000, reason: '退款不重复计入普通收入');
    expect(all.refundCents, 1500);
    expect(all.netCents, 8500, reason: '还款/转账不计净支出，退款只抵扣一次');
    expect(all.grossExpenseCents, 10000, reason: '消费合计 80+20=100');
    expect(all.balanceCents, 791500, reason: '8000 − 85 = 7915，而非 7900');
    expect(all.netLabel, '净支出');

    final family = LedgerPeriodNet.fromTransactions(<Map<String, dynamic>>[
      _tx(80, category: '日用'),
      _tx(15, type: 'income', kind: 'refund', category: '退款'),
    ]);
    expect(family.netCents, 6500);
    expect(family.netLabel, '净支出');

    final personal = LedgerPeriodNet.fromTransactions(<Map<String, dynamic>>[
      _tx(20),
    ]);
    expect(personal.netCents, 2000);
  });

  test('当期只有退款：净退回 15，结余 = 收入 + 15（退款不被取绝对值标成净支出）', () {
    final only = LedgerPeriodNet.fromTransactions(<Map<String, dynamic>>[
      _tx(15, type: 'income', kind: 'refund', category: '退款'),
    ]);
    expect(only.refundCents, 1500);
    expect(only.netCents, -1500);
    expect(only.isNetRefund, isTrue);
    expect(only.netLabel, '净退回');
    expect(only.balanceCents, 1500);
  });

  test('退款大于当期消费、AA 分摊与待核对流水：退款按到账冲减，待核对不传入', () {
    final over = LedgerPeriodNet.fromTransactions(<Map<String, dynamic>>[
      _tx(10),
      _tx(25, type: 'income', kind: 'refund', category: '退款'),
    ]);
    expect(over.netCents, -1500);
    expect(over.refundCents, 2500);
    expect(over.grossExpenseCents, 1000);
    expect(over.isNetRefund, isTrue);
  });

  test('服务端整期统计校验：缺关键字段的结果不得冒充有效汇总', () {
    expect(
      LedgerPeriodNet.isValidRemoteSummary(<String, dynamic>{
        'net_cents': 8500,
        'refund_cents': 1500,
        'income_cents': 800000,
        'days': <String, dynamic>{},
      }),
      isTrue,
    );
    expect(
      LedgerPeriodNet.isValidRemoteSummary(<String, dynamic>{
        'net_cents': 8500,
        'days': <String, dynamic>{},
      }),
      isFalse,
    );
    expect(
      LedgerPeriodNet.fromRemoteSummary(<String, dynamic>{
        'net_cents': 8500,
        'refund_cents': 1500,
        'income_cents': 800000,
      }).balanceCents,
      791500,
    );
  });
}
