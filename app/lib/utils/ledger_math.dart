/// 账本整数分口径：净支出、退款与结余的统一算法（Flutter 本机统计与服务端
/// `/api/ledger/transactions` 的 `net_cents/refund_cents/income_cents` 保持一致）。
///
/// 口径：
/// - 净支出 = 已确认消费（不含转账/还款）− 已到账退款；
/// - 普通收入 = type=income 且非退款、非转账（退款不重复计入收入）；
/// - 结余 = 普通收入 − 净支出（退款只抵扣一次）；
/// - 待核对流水不计入（调用方只传已确认流水）。
library;

import 'ledger_search_query.dart';

/// 普通收入（分）：收入方向、不是退款、不是内部转账。
int ledgerIncomeCents(Map<String, dynamic> tx) {
  if ((tx['type'] ?? '').toString().trim() != 'income') return 0;
  if (ledgerRefund(tx)) return 0;
  if ((tx['kind'] ?? '').toString().trim() == 'transfer') return 0;
  final cat = (tx['category'] ?? '').toString().trim();
  if (cat == '退款' || cat == '转账') return 0;
  return (((tx['amount'] as num?) ?? 0).abs() * 100).round();
}

/// 一个账期内的收入、退款、净支出与结余（全部为整数分）。
class LedgerPeriodNet {
  const LedgerPeriodNet({
    required this.incomeCents,
    required this.refundCents,
    required this.netCents,
  });

  /// 普通收入（不含退款）。
  final int incomeCents;

  /// 已到账退款金额（正数）。
  final int refundCents;

  /// 净支出（消费 − 退款；可为负数，表示当期净退回）。
  final int netCents;

  /// 消费合计（退款前）。
  int get grossExpenseCents => netCents + refundCents;

  /// 结余 = 普通收入 − 净支出。
  int get balanceCents => incomeCents - netCents;

  bool get isNetRefund => netCents < 0;

  String get netLabel => isNetRefund ? '净退回' : '净支出';

  factory LedgerPeriodNet.fromTransactions(
    Iterable<Map<String, dynamic>> transactions,
  ) {
    var income = 0;
    var refund = 0;
    var net = 0;
    for (final tx in transactions) {
      income += ledgerIncomeCents(tx);
      final n = ledgerNetCents(tx);
      net += n;
      if (ledgerRefund(tx)) refund += n.abs();
    }
    return LedgerPeriodNet(
      incomeCents: income,
      refundCents: refund,
      netCents: net,
    );
  }

  /// 服务端 `/api/ledger/transactions?confirmed=1&type=all` 的整期统计（单位分）。
  factory LedgerPeriodNet.fromRemoteSummary(Map<String, dynamic> summary) {
    int cents(String key) => (summary[key] as num?)?.round() ?? 0;
    return LedgerPeriodNet(
      incomeCents: cents('income_cents'),
      refundCents: cents('refund_cents'),
      netCents: cents('net_cents'),
    );
  }

  /// 校验服务端整期统计的关键字段是否齐全；缺字段不得当作有效汇总。
  static bool isValidRemoteSummary(Map<String, dynamic>? summary) {
    if (summary == null) return false;
    return summary['net_cents'] is num &&
        summary['refund_cents'] is num &&
        summary['income_cents'] is num &&
        summary['days'] is Map;
  }
}
