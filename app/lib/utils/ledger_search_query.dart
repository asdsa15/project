import 'dart:math' as math;

/// 账本归属过滤：全部 / 家庭公账（is_shared=1）/ 个人私账（is_shared!=1）。
bool isTxSharedWithFamily(Map<String, dynamic> tx) {
  final v = tx['is_shared'];
  return v == 1 || v == true || (v is String && v.trim() == '1');
}

bool ledgerTxMatchesScope(Map<String, dynamic> tx, String scope) {
  switch (scope) {
    case 'family':
      return isTxSharedWithFamily(tx);
    case 'personal':
      return !isTxSharedWithFamily(tx);
    default:
      return true;
  }
}

/// 账单检索条件：模糊文本、精确金额（分比较）或金额区间（按 ABS(amount)）。
class LedgerQuerySpec {
  const LedgerQuerySpec({
    this.text = '',
    this.exactAmount,
    this.minAmount,
    this.maxAmount,
  });

  final String text;
  final double? exactAmount;
  final double? minAmount;
  final double? maxAmount;

  bool get hasAmountFilter =>
      exactAmount != null || minAmount != null || maxAmount != null;

  bool get isEmpty =>
      text.trim().isEmpty &&
      exactAmount == null &&
      minAmount == null &&
      maxAmount == null;

  String get displaySummary {
    if (exactAmount != null) {
      return '精确金额 ¥${exactAmount!.toStringAsFixed(2)}';
    }
    if (minAmount != null || maxAmount != null) {
      return '金额 ${minAmount?.toStringAsFixed(0) ?? '0'}–${maxAmount?.toStringAsFixed(0) ?? '∞'}';
    }
    return text.trim();
  }
}

final RegExp _rangeRe = RegExp(
  r'^\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)\s*[-–—~～]\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)\s*$',
);
final RegExp _pureNumberRe = RegExp(r'^\s*[¥￥]?\s*(\d+(?:\.\d{1,2})?)\s*$');

/// 解析搜索输入：
/// - `100-250` / `100~250` → 金额区间（自动交换大小顺序）
/// - 纯数字（如 `186.6` 或 `18`）→ 精确匹配该金额
/// - 其余文本 → 名称 / 商户 / 备注 / 分类模糊匹配（`退款` 额外命中 kind=refund）
LedgerQuerySpec parseLedgerQuery(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return const LedgerQuerySpec();
  final range = _rangeRe.firstMatch(s);
  if (range != null) {
    final a = double.parse(range.group(1)!);
    final b = double.parse(range.group(2)!);
    return LedgerQuerySpec(minAmount: math.min(a, b), maxAmount: math.max(a, b));
  }
  final numMatch = _pureNumberRe.firstMatch(s);
  if (numMatch != null) {
    return LedgerQuerySpec(exactAmount: double.parse(numMatch.group(1)!));
  }
  return LedgerQuerySpec(text: s);
}

bool ledgerMatchesQuerySpec(
  Map<String, dynamic> tx,
  LedgerQuerySpec spec, {
  String scope = 'all',
  String typeFilter = 'all',
}) {
  if (!ledgerTxMatchesScope(tx, scope)) return false;
  final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
  if (typeFilter == 'expense' && (tx['type'] == 'income' || tx['type'] == 'refund')) return false;
  if (typeFilter == 'income' && (tx['type'] != 'income')) return false;
  final absAmt = amt.abs();
  if (spec.exactAmount != null) {
    final targetCents = (spec.exactAmount! * 100).round();
    final cents = (absAmt * 100).round();
    if (cents != targetCents) return false;
  }
  if (spec.minAmount != null && absAmt < spec.minAmount! - 1e-9) return false;
  if (spec.maxAmount != null && absAmt > spec.maxAmount! + 1e-9) return false;

  final q = spec.text.trim().toLowerCase();
  if (q.isEmpty) return true;
  if ((q == '退款' || q == 'refund') && tx['kind'] == 'refund') return true;
  final fields = <String>[
    (tx['note'] ?? '').toString(),
    (tx['category'] ?? '').toString(),
    (tx['counterparty'] ?? '').toString(),
    (tx['merchant'] ?? '').toString(),
    (tx['source_label'] ?? '').toString(),
  ];
  return fields.any((f) => f.toLowerCase().contains(q));
}

/// 转成服务端 `/api/ledger/transactions` 查询参数（与服务端 parseLedgerSearchQuery 口径一致）。
Map<String, String> ledgerQuerySpecToParams(
  LedgerQuerySpec spec, {
  String scope = 'all',
  String typeFilter = 'all',
}) {
  final out = <String, String>{'scope': scope};
  if (typeFilter != 'all') out['type'] = typeFilter;
  if (spec.exactAmount != null) {
    out['amount'] = spec.exactAmount!.toString();
  }
  if (spec.minAmount != null) out['min_amount'] = spec.minAmount!.toString();
  if (spec.maxAmount != null) out['max_amount'] = spec.maxAmount!.toString();
  if (spec.text.trim().isNotEmpty) out['q'] = spec.text.trim();
  return out;
}

bool ledgerRefund(Map<String,dynamic> tx) => tx['kind']=='refund' || tx['type']=='refund' || (tx['type']=='income' && tx['category']=='退款');

int ledgerNetCents(Map<String,dynamic> tx) {
  final cents = (((tx['amount'] as num?) ?? 0).abs()*100).round();
  if (ledgerRefund(tx)) return -cents;
  if (tx['type']!='expense' || tx['kind']=='transfer' || const ['信用卡还款','还款','转账'].contains(tx['category'])) return 0;
  return cents;
}
