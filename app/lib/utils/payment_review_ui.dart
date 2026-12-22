/// v2.3 B2/B4：本机待核对通知的界面文案与纯逻辑（收件箱、核对页共用）。
library;

import 'reconcile_cards.dart';

/// 允许入账的最终类型（与 AppState 白名单保持一致）。
const List<String> kPaymentReviewTxnKinds = <String>['payment', 'transfer'];

/// 选择「内部互转」时使用的最终 kind。
const String kPaymentReviewTransferKind = 'transfer';

/// 是否属于内部互转（不计入支出/收入/预算）。
bool isInternalTransferKind(String? kind) {
  final k = (kind ?? '').trim();
  return k == 'transfer' || k == 'repayment' || k == 'internal_move' || k == 'repay';
}

/// 确认入账前必须明确展示的「本笔对账本的影响」：
/// 计入支出 / 计入收入 / 内部互转不计收支。方向未选且非互转时提示先选方向。
String paymentReviewEffectText(String? direction, String? kind) {
  if (isInternalTransferKind(kind)) return '内部互转不计收支';
  final d = (direction ?? '').trim();
  if (d == 'expense') return '计入支出';
  if (d == 'income') return '计入收入';
  return '请选择方向（支出 / 收入）';
}

/// 方向与内部互转的最终组合：返回 null 表示尚不完整（缺方向）。
/// - 互转：kind=transfer，type 仍按方向（默认 expense）落库，但汇总按 kind 排除；
/// - 非互转：kind=payment，type=direction。
String? paymentReviewFinalKind({required String? direction, required bool transfer}) {
  if (transfer) return kPaymentReviewTransferKind;
  final d = (direction ?? '').trim();
  if (d != 'expense' && d != 'income') return null;
  return 'payment';
}

/// 忽略/不入账的二次确认说明：当前版本未支持撤销已入账/已忽略的支付事件，
/// 所以确认前必须明确告知影响。
String paymentReviewIgnoreImpact({String? kind}) {
  final what = isInternalTransferKind(kind) ? '这笔内部互转' : '这笔待核对项';
  return '忽略后$what 不会写入账本，也不会计入今日支出、月预算或待办；'
      '确认后会从待核对与本机通知中移除。当前版本暂不支持撤销。';
}

/// 入账确认说明（核对页二次确认/底部展示用）。
String paymentReviewConfirmImpact({required String? direction, String? kind, double? amount}) {
  final effect = paymentReviewEffectText(direction, kind);
  final money = amount == null ? '' : ' ¥${formatMoney(amount)}';
  if (isInternalTransferKind(kind)) {
    return '本笔$money 按「$effect」记录为内部互转，不计入今日支出、月预算与净消费。';
  }
  return '本笔$money 将按「$effect」写入账本，并同步更新今日支出、月预算与待办。';
}

/// 首页待办摘要按「一件任务」计：待核对私有卡有卡片时整体只算 1 件。
int unifiedTodoOpenTaskCount(int openTodoCount, ReconcileBoard board) {
  return openTodoCount + (board.count > 0 ? 1 : 0);
}

/// 收件箱/核对页卡片上的来源 + 账户标识（保留原始来源渠道与账户尾号脱敏文本）。
String paymentReviewSourceLine(Map<String, dynamic> review) {
  final parts = <String>[];
  final src = (review['source_label'] ?? review['channel_label'] ?? review['channel'] ?? review['package_name'] ?? '')
      .toString()
      .trim();
  if (src.isNotEmpty) parts.add(src);
  final account = (review['account_label'] ?? review['account'] ?? review['card_tail'] ?? review['account_mask'] ?? '')
      .toString()
      .trim();
  if (account.isNotEmpty) parts.add(account);
  return parts.join(' · ');
}
