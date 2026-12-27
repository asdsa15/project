// 采购流程共用的「核对后记账」确认弹窗。
//
// 采购填写区与扫描页「单独记账」都先 preview，再由用户在弹窗里明确确认一次；
// 返回 null 表示用户取消（不能产生任何提交），返回 decision 才继续写待确认并进入结果页。
import 'package:flutter/material.dart';

import 'purchase_flow_models.dart';
import 'purchase_flow_widgets.dart';

/// 确认弹窗的结果：交易归属选择（null 不发送，走服务端默认；'auto' / 'new' /
/// {'transaction_id': id}）。
class PurchasePreviewDecision {
  const PurchasePreviewDecision({this.transactionChoice});

  final Object? transactionChoice;
}

Future<PurchasePreviewDecision?> showPurchasePreviewDialog(
  BuildContext context,
  PurchasePreview preview, {
  String? summaryLine,
  String confirmLabel = '确认记账并更新清单',
}) {
  final candidates = preview.transactionCandidates
      .where((c) => (c.claimedByReceiptId ?? '').trim().isEmpty)
      .toList();
  final blocking = !preview.ok || preview.allIssues.isNotEmpty;
  String? initialChoice;
  if (candidates.length == 1) initialChoice = 'auto';
  if (candidates.length > 1) initialChoice = 'new';
  final merchant = asString(preview.payload['merchant']).trim();

  return showDialog<PurchasePreviewDecision>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      String? choice = initialChoice;
      return StatefulBuilder(
        builder: (context, setDialogState) {
          final canConfirm = !blocking && (candidates.isEmpty || choice != null);
          return AlertDialog(
            title: const Text('核对后记账'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${merchant.isEmpty ? '未填写商户' : merchant} · 实付 ${formatCents(preview.amounts.paidCents)}',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    AmountSummaryCard(amounts: preview.amounts),
                    if ((summaryLine ?? '').trim().isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        summaryLine!.trim(),
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                    if (preview.warningTexts.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      PurchaseBanner(
                        title: '提醒（不影响入账）',
                        message: preview.warningTexts.join('\n'),
                        tone: PurchaseTone.info,
                        icon: Icons.info_outline,
                      ),
                    ],
                    if (blocking) ...<Widget>[
                      const SizedBox(height: 8),
                      PurchaseBanner(
                        title: '金额校验没通过，不能入账',
                        message: preview.allIssues.isEmpty
                            ? '请返回检查实付金额与商品金额。'
                            : preview.allIssues
                                  .map((i) => '· ${i.displayText}')
                                  .join('\n'),
                        tone: PurchaseTone.error,
                        icon: Icons.error_outline,
                      ),
                    ],
                    if (preview.pendingPaymentEvents.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      PurchaseBanner(
                        message:
                            '发现 ${preview.pendingPaymentEvents.length} 条待确认支付通知（同额同日）。'
                            '入账时会优先补充到对应交易上，不会重复记一笔支出。',
                        tone: PurchaseTone.info,
                        icon: Icons.pending_actions_outlined,
                      ),
                    ],
                    if (candidates.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 12),
                      Text(
                        '这笔钱怎么记账？',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                      if (candidates.length > 1)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            '发现多笔同额同日交易。默认新建一笔；如果就是其中某一笔，请点选它，避免重复记账。',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: <Widget>[
                          if (candidates.length == 1)
                            ChoiceChip(
                              key: const ValueKey('txn-choice-auto'),
                              label: const Text('自动关联同额交易'),
                              selected: choice == 'auto',
                              onSelected: (_) =>
                                  setDialogState(() => choice = 'auto'),
                            ),
                          ChoiceChip(
                            key: const ValueKey('txn-choice-new'),
                            label: const Text('新建一笔交易'),
                            selected: choice == 'new',
                            onSelected: (_) =>
                                setDialogState(() => choice = 'new'),
                          ),
                          for (final c in candidates)
                            ChoiceChip(
                              key: ValueKey('txn-choice-${c.id}'),
                              label: Text(
                                '关联：${_candidateLabel(c, preview.amounts.paidCents)}',
                              ),
                              selected: choice == 'txn:${c.id}',
                              onSelected: (_) =>
                                  setDialogState(() => choice = 'txn:${c.id}'),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('返回修改'),
              ),
              FilledButton(
                key: const ValueKey('confirm-commit-button'),
                onPressed: canConfirm
                    ? () {
                        Object? transactionChoice;
                        if (candidates.isNotEmpty && choice != null) {
                          if (choice == 'auto' || choice == 'new') {
                            transactionChoice = choice;
                          } else if (choice!.startsWith('txn:')) {
                            transactionChoice = <String, dynamic>{
                              'transaction_id': choice!.substring(4),
                            };
                          }
                        }
                        Navigator.of(dialogContext).pop(
                          PurchasePreviewDecision(
                            transactionChoice: transactionChoice,
                          ),
                        );
                      }
                    : null,
                child: Text(confirmLabel),
              ),
            ],
          );
        },
      );
    },
  );
}

String _candidateLabel(TransactionCandidate c, int fallbackPaidCents) {
  final when = c.occurredAt.length >= 16
      ? '${c.occurredAt.substring(5, 10)} ${c.occurredAt.substring(11, 16)}'
      : c.occurredAt;
  final parts = <String>[
    if (when.trim().isNotEmpty) when.trim(),
    c.displayLabel,
    formatCents(c.amountCents ?? fallbackPaidCents),
  ];
  return parts.join(' · ');
}

/// 金额摘要卡片（小计/优惠/附加费/实付），采购填写区与确认弹窗共用。
class AmountSummaryCard extends StatelessWidget {
  const AmountSummaryCard({super.key, required this.amounts});

  final ReceiptAmounts amounts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subtotal = amounts.subtotalCents;
    final rows = <String, String>{
      '商品小计': subtotal == null ? '未填' : formatCents(subtotal),
      '优惠': amounts.discountCents > 0
          ? '-${formatCents(amounts.discountCents)}'
          : formatCents(0),
      '附加费': amounts.surchargeCents > 0
          ? '+${formatCents(amounts.surchargeCents)}'
          : formatCents(0),
      '实付': formatCents(amounts.paidCents),
    };
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withAlpha(120),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final entry in rows.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(entry.key, style: theme.textTheme.bodySmall),
                  ),
                  Text(
                    entry.value,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: entry.key == '实付'
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
