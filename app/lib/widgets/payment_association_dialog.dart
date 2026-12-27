import 'package:flutter/material.dart';

import '../utils/payment_association.dart';

/// 展示 resolve 的关联候选/冲突，让用户明确选择：关联某一笔、新建、跳过或取消。
///
/// 返回 null 表示取消（调用方不得写入）；[PaymentAssociationChoice.skip] 表示
/// 跳过一次（服务端不写库）。弹窗不自动确认任何候选，避免静默合并。
Future<PaymentAssociationChoice?> showPaymentAssociationDialog(
  BuildContext context, {
  required PaymentAssociationIssue issue,
  String? title,
  String? hint,
}) {
  return showDialog<PaymentAssociationChoice>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _PaymentAssociationDialog(
      issue: issue,
      title: title,
      hint: hint,
    ),
  );
}

class _PaymentAssociationDialog extends StatelessWidget {
  const _PaymentAssociationDialog({
    required this.issue,
    this.title,
    this.hint,
  });

  final PaymentAssociationIssue issue;
  final String? title;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final defaultTitle = issue.isConflict ? '关联冲突，请确认' : '发现可能重复的流水';
    final defaultHint = issue.isConflict
        ? '服务端已拦截本次关联，不会覆盖原流水。请核对下面的冲突原因，再明确选择关联、新建或跳过；若仍冲突可取消。'
        : '服务端没有自动合并。请选择要关联的已有流水，或新建一笔、跳过本次、取消。';
    return AlertDialog(
      key: const ValueKey('payment_association_dialog'),
      title: Text(title ?? defaultTitle),
      scrollable: true,
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(hint ?? defaultHint, style: theme.textTheme.bodySmall),
            const SizedBox(height: 8),
            Text(issue.message),
            if (issue.conflicts.isNotEmpty) ...<Widget>[
              _sectionTitle(context, '冲突原因'),
              for (final c in issue.conflicts)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '• ${c.describe}'
                    '${c.claimedBy.isNotEmpty ? '（已被 ${c.claimedBy} 占用）' : ''}',
                  ),
                ),
            ],
            if (issue.differences.isNotEmpty) ...<Widget>[
              _sectionTitle(context, '字段差异'),
              for (final d in issue.differences)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text('• ${d.describe}'),
                ),
            ],
            if (issue.candidates.isNotEmpty) ...<Widget>[
              _sectionTitle(context, '候选流水（${issue.candidates.length} 笔）'),
              for (final c in issue.candidates)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(child: Text(c.label)),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        key: ValueKey(
                          'payment_association_link_${c.transactionId}',
                        ),
                        onPressed: c.transactionId.trim().isEmpty
                            ? null
                            : () => Navigator.of(context).pop(
                                PaymentAssociationChoice.link(
                                  c.transactionId,
                                ),
                              ),
                        child: const Text('关联此流水'),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 8),
            Text(
              issue.isConflict
                  ? '「新建一笔」会重新提交，由服务端再次校验；若仍有可信编号冲突，不会静默覆盖。'
                  : '「新建一笔」会按该事件生成新流水；「跳过本次」不生成也不改动流水。',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey('payment_association_cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          key: const ValueKey('payment_association_skip'),
          onPressed: () => Navigator.of(
            context,
          ).pop(const PaymentAssociationChoice.skip()),
          child: const Text('跳过本次'),
        ),
        FilledButton(
          key: const ValueKey('payment_association_new'),
          onPressed: () => Navigator.of(
            context,
          ).pop(const PaymentAssociationChoice.newRecord()),
          child: const Text('新建一笔'),
        ),
      ],
    );
  }

  Widget _sectionTitle(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 6),
      child: Text(
        text,
        style: Theme.of(
          context,
        ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      ),
    );
  }
}
