import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/txn_rules_service.dart';

/// 保存「以后同类也这样分」规则前的范围确认对话框。
///
/// 只做展示与确认：不写库。确认后由调用方通过 POST /api/txn-rules/learn 保存。
Future<bool> confirmTxnRuleScope(
  BuildContext context, {
  required TxnRuleScopePreview preview,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      return AlertDialog(
        key: const ValueKey('txn-rule-preview-dialog'),
        title: const Text('以后同类也这样分'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '规则关键词：${preview.keyword.fieldLabel}「${preview.keyword.keyword}」',
              ),
              const SizedBox(height: 6),
              Text('目标分类：${preview.category}'),
              const SizedBox(height: 12),
              Text(
                '本机预计可补 ${preview.matchedUncategorized} 笔空分类流水，'
                '另有 ${preview.protectedClassified} 笔同类流水已有分类不会被覆盖。',
                key: const ValueKey('txn-rule-preview-count'),
              ),
              const SizedBox(height: 12),
              Text(
                '规则只补充空分类（含解析器猜测）；不覆盖手工分类、不动他人账、不改停用规则。'
                '保存后可在「分类规则」停用或删除。',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('txn-rule-preview-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('先不保存'),
          ),
          FilledButton(
            key: const ValueKey('txn-rule-preview-save'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存规则'),
          ),
        ],
      );
    },
  );
  return ok ?? false;
}

/// 勾选「以后同类也这样分」后的完整流程：
/// 预览本机命中范围 → 用户确认 → POST /learn 保存本人规则。
///
/// [txnId] 非空时服务端只改这一笔交易，规则只补其他流水的空分类。
/// 返回是否成功保存规则。不阻塞本笔交易已保存的结果。
Future<bool> previewAndSaveTxnRule(
  BuildContext context, {
  required AppState state,
  String? txnId,
  String? counterparty,
  String? merchant,
  String? note,
  required String category,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final preview = previewTxnRuleScope(
    transactions: state.transactions,
    category: category,
    currentTxnId: txnId,
    ownerId: (state.currentMember?['id'] ?? '').toString(),
    counterparty: counterparty,
    merchant: merchant,
    note: note,
  );
  if (preview == null) {
    messenger?.showSnackBar(
      const SnackBar(content: Text('这笔没有可用的规则关键词，本次只改本笔，未保存规则')),
    );
    return false;
  }
  if (!context.mounted) return false;
  final confirmed = await confirmTxnRuleScope(context, preview: preview);
  if (!confirmed) return false;
  final ok = await state.learnTxnRule(
    txnId: txnId,
    counterparty: counterparty,
    merchant: merchant,
    note: note,
    category: category,
  );
  messenger?.showSnackBar(
    SnackBar(
      key: const ValueKey('txn-rule-learn-result'),
      content: Text(
        ok
            ? '规则已保存：以后同类只补空分类，可在「分类规则」停用'
            : '规则保存失败，本次只改了已确认的流水',
      ),
    ),
  );
  return ok;
}
