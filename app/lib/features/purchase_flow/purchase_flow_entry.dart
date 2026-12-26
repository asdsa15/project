// ignore_for_file: deprecated_member_use, use_build_context_synchronously
// 供家庭首页 / 购物页 / 厨房页接入「本次买了什么」的入口助手与小组件。
//
// 只需在现有页面里调用：
//   openPurchaseFlow(context, state)                       // 完整流程
//   openPurchaseFlow(context, state, initialRunId: runId)  // 直接打开一份清单
//   openPurchaseRunFamilySheet(context, state, runId)      // 家人只读结果
//   const PurchaseFlowEntryCard(state: state)              // 可直接放进列表的卡片
// 或直接 push `PurchaseFlowPage(state: state)`。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'purchase_flow_models.dart';
import 'purchase_flow_page.dart';
import 'purchase_flow_repository.dart';
import 'purchase_flow_widgets.dart';
import 'purchase_receipt_result_page.dart';
import 'purchase_run_result_page.dart';

/// 入口统一文案：家庭 → 购物 → 本次买了什么。
const String kPurchaseFlowEntryLabel = '本次买了什么';
const String kPurchaseFlowEntryHint = '选清单 → 确认小票 → 看结果 → 重试失败项';

/// 返回可推入的路由（MaterialApp 根导航可直接用）。
MaterialPageRoute<void> purchaseFlowRoute(
  AppState state, {
  String? initialRunId,
  String title = kPurchaseFlowEntryLabel,
}) {
  return MaterialPageRoute<void>(
    builder: (_) => PurchaseFlowPage(
      state: state,
      initialRunId: initialRunId,
      title: title,
    ),
  );
}

/// 打开「本次买了什么」完整流程。
Future<void> openPurchaseFlow(
  BuildContext context,
  AppState state, {
  String? initialRunId,
  String title = kPurchaseFlowEntryLabel,
}) {
  return Navigator.of(context).push<void>(
    purchaseFlowRoute(state, initialRunId: initialRunId, title: title),
  );
}

/// 打开购物清单结果页（owner 视图：分组结果、撤销、家人视图入口）。
Future<void> openPurchaseRunResult(
  BuildContext context,
  AppState state,
  String runId, {
  String? title,
  ShoppingRun? initialRun,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => PurchaseRunResultPage(
        state: state,
        runId: runId,
        title: title,
        initialRun: initialRun,
      ),
    ),
  );
}

/// 打开小票结果页（查看步骤、重试失败项、撤销）。
Future<void> openPurchaseReceiptResult(
  BuildContext context,
  AppState state,
  String receiptId, {
  PurchaseReceipt? initialReceipt,
  PendingReceipt? pending,
  bool autoSubmit = false,
  String? runId,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => PurchaseReceiptResultPage(
        state: state,
        receiptId: receiptId,
        initialReceipt: initialReceipt,
        pending: pending,
        autoSubmit: autoSubmit,
        runId: runId,
      ),
    ),
  );
}

/// 打开家人只读结果面板（底部弹层；只展示 title / qty / status）。
Future<void> openPurchaseRunFamilySheet(
  BuildContext context,
  AppState state,
  String runId,
) {
  return showPurchaseRunFamilySheet(context, state, runId);
}

/// 按钮入口：`FilledButton.icon` 打开完整流程。
class PurchaseFlowEntryButton extends StatelessWidget {
  const PurchaseFlowEntryButton({
    super.key,
    required this.state,
    this.initialRunId,
    this.label = kPurchaseFlowEntryLabel,
    this.icon = Icons.shopping_cart_checkout,
    this.expanded = false,
    this.style,
  });

  final AppState state;
  final String? initialRunId;
  final String label;
  final IconData icon;

  /// true 时占满父级给的宽度（外面套 SizedBox(width: double.infinity) 亦可）。
  final bool expanded;
  final ButtonStyle? style;

  @override
  Widget build(BuildContext context) {
    final button = FilledButton.icon(
      key: const ValueKey<String>('purchase-flow-entry-button'),
      style: style,
      onPressed: () =>
          openPurchaseFlow(context, state, initialRunId: initialRunId),
      icon: Icon(icon),
      label: Text(label),
    );
    return expanded ? SizedBox(width: double.infinity, child: button) : button;
  }
}

/// 卡片入口：适合放在家庭首页/购物页的卡片列表里。
class PurchaseFlowEntryCard extends StatelessWidget {
  const PurchaseFlowEntryCard({
    super.key,
    required this.state,
    this.initialRunId,
    this.title = kPurchaseFlowEntryLabel,
    this.subtitle = kPurchaseFlowEntryHint,
    this.description =
        '从家庭「购物」清单选这次要买的商品，逐项填写买到什么；可以先只更新清单，也可以核对小票后记账。家人只看到商品、数量和状态。',
    this.icon = Icons.shopping_cart_outlined,
    this.margin = const EdgeInsets.symmetric(vertical: 4),
  });

  final AppState state;
  final String? initialRunId;
  final String title;
  final String subtitle;
  final String description;
  final IconData icon;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      margin: margin,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey<String>('purchase-flow-entry-card'),
        onTap: () =>
            openPurchaseFlow(context, state, initialRunId: initialRunId),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: cs.onPrimaryContainer),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

/// 列表项入口：适合直接塞进现有 `ListView` / `Column`（如购物页的入口区）。
class PurchaseFlowEntryTile extends StatelessWidget {
  const PurchaseFlowEntryTile({
    super.key,
    required this.state,
    this.initialRunId,
    this.title = kPurchaseFlowEntryLabel,
    this.subtitle = kPurchaseFlowEntryHint,
    this.icon = Icons.shopping_cart_outlined,
  });

  final AppState state;
  final String? initialRunId;
  final String title;
  final String subtitle;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      key: const ValueKey<String>('purchase-flow-entry-tile'),
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => openPurchaseFlow(context, state, initialRunId: initialRunId),
    );
  }
}
