import 'package:flutter/material.dart';
import 'life_planner/subscriptions_page.dart';
import '../services/app_state.dart';
import '../utils/asset_insights.dart';
import '../widgets/common/common.dart';
import 'asset_maintenance_page.dart';

/// 大件折旧与日均成本管理页（对应方案第 2、5 节 assets 表）
///
/// v1.6 增量：新增大件时可选折旧方法（直线法/双倍余额递减法/年数总和法）并记录保修到期日、
/// 提前提醒天数与备注；列表按 [computeAssetInsightFromRow] 展示当前净值、已折旧、日均成本
/// 与保修状态 pill。公式与边界口径全部在 `utils/asset_insights.dart`，与服务端
/// `server/src/lib/asset-insights.ts` 保持一致。
class AssetsDepreciationPage extends StatelessWidget {
  final AppState state;
  const AssetsDepreciationPage({super.key, required this.state});

  Future<void> _showAddAsset(BuildContext context) async {
    final nameCtrl = TextEditingController();
    final priceCtrl = TextEditingController();
    String purchaseDate = appFormatYmd(DateTime.now());
    final monthsCtrl = TextEditingController(text: '36');
    final salvageCtrl = TextEditingController(text: '0');
    String? warrantyExpiry;
    final remindCtrl = TextEditingController(text: '$kDefaultWarrantyRemindDays');
    final warrantyNotesCtrl = TextEditingController();
    String method = kDefaultDepreciationMethod;
    final methodOptions = <AppDropdownOption<String>>[
      for (final m in kDepreciationMethods)
        AppDropdownOption<String>(
          value: m,
          label: kDepreciationMethodLabels[m] ?? m,
          icon: Icons.calculate_outlined,
        ),
    ];

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('新增大件资产'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(controller: nameCtrl, autofocus: true, decoration: const InputDecoration(labelText: '物品名称（如 笔记本电脑/相机）')),
                TextField(controller: priceCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: '购入价格（元）')),
                AppDatePickerField(
                  key: const ValueKey('asset-purchase-date'),
                  label: '购入日期',
                  value: purchaseDate,
                  clearable: false,
                  firstDate: DateTime(1900, 1, 1),
                  lastDate: DateTime(2100, 12, 31),
                  onChanged: (v) {
                    final d = appParseYmd(v);
                    if (d != null) {
                      setDialogState(() => purchaseDate = appFormatYmd(d));
                    }
                  },
                ),
                const SizedBox(height: 8),
                TextField(controller: monthsCtrl, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '预计使用月数（可选，如 36）')),
                TextField(controller: salvageCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: '预计残值（可选，默认 0）')),
                const SizedBox(height: 8),
                AppDropdownField<String>(
                  key: const ValueKey('asset-method-field'),
                  label: '折旧方法',
                  value: method,
                  hint: '选择折旧方法',
                  items: methodOptions,
                  prefixIcon: Icons.calculate_outlined,
                  onChanged: (v) {
                    if (v == null) return;
                    setDialogState(() => method = v);
                  },
                ),
                const SizedBox(height: 8),
                AppDatePickerField(
                  key: const ValueKey('asset-warranty-date'),
                  label: '保修到期日',
                  value: warrantyExpiry,
                  hint: '未设置',
                  clearable: true,
                  firstDate: DateTime(1990, 1, 1),
                  lastDate: DateTime(2100, 12, 31),
                  onChanged: (v) => setDialogState(() => warrantyExpiry = v),
                ),
                const SizedBox(height: 4),
                TextField(controller: remindCtrl, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '保修提前提醒天数（可选，默认 30）')),
                TextField(controller: warrantyNotesCtrl, decoration: const InputDecoration(labelText: '保修备注（可选，如 延保至门店/发票号）')),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
          ],
        ),
      ),
    );

    final price = double.tryParse(priceCtrl.text);
    if (ok == true && nameCtrl.text.trim().isNotEmpty && price != null && price > 0) {
      // 保修到期日可选：留空 = 无保修；填了但格式非法则提示并中止保存，不静默丢弃用户输入。
      final rawExpiry = (warrantyExpiry ?? '').trim();
      final normalizedExpiry = rawExpiry.isEmpty ? null : normalizeAssetYmd(rawExpiry);
      if (rawExpiry.isNotEmpty && normalizedExpiry == null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('保修到期日格式应为 YYYY-MM-DD，例如 2027-06-30')),
          );
        }
        return;
      }
      final rawRemind = remindCtrl.text.trim();
      final remindDays = rawRemind.isEmpty ? kDefaultWarrantyRemindDays : normalizeWarrantyRemindDays(rawRemind);
      final notes = warrantyNotesCtrl.text.trim().isEmpty ? null : warrantyNotesCtrl.text.trim();
      await state.addAsset(
        name: nameCtrl.text,
        purchasePrice: price,
        purchaseDate: purchaseDate,
        usefulLifeMonths: int.tryParse(monthsCtrl.text),
        salvageValue: double.tryParse(salvageCtrl.text),
        depreciationMethod: method,
        warrantyExpiry: normalizedExpiry,
        warrantyRemindDays: normalizedExpiry == null ? null : remindDays,
        warrantyNotes: notes,
      );
    }
  }

  /// 保修状态 pill：文案取自 [kWarrantyStatusLabels]（即将到期/已过期/保修中/无保修），
  /// 颜色按状态映射主题容器色，深浅色模式都保持可读。
  Widget _warrantyPill(BuildContext context, WarrantyResult w) {
    final cs = Theme.of(context).colorScheme;
    final Color fg;
    final Color bg;
    final String text;
    switch (w.status) {
      case 'expired':
        fg = cs.onErrorContainer;
        bg = cs.errorContainer;
        text = '${w.label} · 已过 ${w.daysOverdue} 天';
      case 'upcoming':
        fg = cs.onTertiaryContainer;
        bg = cs.tertiaryContainer;
        text = w.daysRemaining == 0 ? '${w.label} · 今天到期' : '${w.label} · 剩 ${w.daysRemaining} 天';
      case 'ok':
        fg = cs.onPrimaryContainer;
        bg = cs.primaryContainer;
        text = '${w.label} · 剩 ${w.daysRemaining} 天';
      default:
        fg = cs.onSurfaceVariant;
        bg = cs.surfaceContainerHighest;
        text = w.label;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
      child: Text(text, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('大件资产折旧'),actions:[IconButton(tooltip:'周期订阅',icon:const Icon(Icons.autorenew,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>SubscriptionsPage(state:state)))),]),
      floatingActionButton: state.isConfigured
          ? FloatingActionButton(
              onPressed: () => _showAddAsset(context),
              child: const Icon(Icons.add),
            )
          : null,
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) {
          if (state.assets.isEmpty) {
            return const Center(child: Text('暂无大件资产，点右下角 + 记录，自动算日均使用成本'));
          }
          final now = DateTime.now();
          final rows = [
            for (final a in state.assets) (asset: a, insight: computeAssetInsightFromRow(a, now: now)),
          ];
          double totalPrice = 0;
          double totalDailyCost = 0;
          double totalBookValue = 0;
          double totalDepreciated = 0;
          int warrantyAlerts = 0;
          for (final r in rows) {
            final d = r.insight.depreciation;
            totalPrice += d.purchasePrice;
            totalDailyCost += d.dailyCost;
            totalBookValue += d.currentBookValue;
            totalDepreciated += d.accumulatedDepreciation;
            final w = r.insight.warranty.status;
            if (w == 'upcoming' || w == 'expired') warrantyAlerts++;
          }

          return ListView(
            padding: const EdgeInsets.all(14),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          Column(
                            children: [
                              const Text('大件总投入', style: TextStyle(fontSize: 12)),
                              Text('¥${roundAssetMoney(totalPrice).toStringAsFixed(0)}', style: textTheme.titleMedium),
                            ],
                          ),
                          Column(
                            children: [
                              const Text('当前合计日均成本', style: TextStyle(fontSize: 12)),
                              Text('¥${roundAssetMoney(totalDailyCost).toStringAsFixed(2)}/天', style: textTheme.titleMedium),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          Column(
                            children: [
                              const Text('当前账面净值合计', style: TextStyle(fontSize: 12)),
                              Text('¥${roundAssetMoney(totalBookValue).toStringAsFixed(2)}', style: textTheme.titleMedium),
                            ],
                          ),
                          Column(
                            children: [
                              const Text('累计已折旧', style: TextStyle(fontSize: 12)),
                              Text('¥${roundAssetMoney(totalDepreciated).toStringAsFixed(2)}', style: textTheme.titleMedium),
                            ],
                          ),
                        ],
                      ),
                      if (warrantyAlerts > 0) ...[
                        const SizedBox(height: 10),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.notification_important_outlined, size: 16, color: Theme.of(context).colorScheme.error),
                            const SizedBox(width: 4),
                            Text('保修即将到期或已过期 $warrantyAlerts 项', style: textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.error)),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              ...rows.map((r) {
                final a = r.asset;
                final d = r.insight.depreciation;
                final w = r.insight.warranty;
                final notes = r.insight.warrantyNotes;
                final methodLabel = kDepreciationMethodLabels[d.method] ?? d.method;
                final bought = d.purchaseDate.isEmpty ? '—' : d.purchaseDate;
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 6, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.devices_other_outlined),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text('${a['name']} · ¥${d.purchasePrice.toStringAsFixed(0)}', style: textTheme.titleMedium),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline, size: 20),
                              tooltip: '删除',
                              onPressed: () => state.deleteItem('assets', a['id'].toString()),
                            ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.only(left: 34, right: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  _warrantyPill(context, w),
                                  Text('$methodLabel · 购于 $bought（已用 ${d.daysUsed} 天）', style: textTheme.bodySmall),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '当前净值 ¥${d.currentBookValue.toStringAsFixed(2)} · 已折旧 ¥${d.accumulatedDepreciation.toStringAsFixed(2)} · 日均 ¥${d.dailyCost.toStringAsFixed(2)}/天',
                                style: textTheme.bodyMedium,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                w.hasWarranty
                                    ? '本月折旧 ¥${d.thisMonthDepreciation.toStringAsFixed(2)} · 已提 ${(d.progress * 100).toStringAsFixed(1)}% · 保修至 ${w.expiry}'
                                    : '本月折旧 ¥${d.thisMonthDepreciation.toStringAsFixed(2)} · 已提 ${(d.progress * 100).toStringAsFixed(1)}%',
                                style: textTheme.bodySmall,
                              ),
                              if (notes != null) ...[
                                const SizedBox(height: 2),
                                Text('保修备注：$notes', style: textTheme.bodySmall),
                              ],
                              const SizedBox(height: 6),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: OutlinedButton.icon(
                                  key: ValueKey('asset-maintenance-entry-${a['id']}'),
                                  onPressed: () => Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (_) => AssetMaintenancePage(
                                        state: state,
                                        assetId: a['id'].toString(),
                                        assetName: a['name']?.toString(),
                                      ),
                                    ),
                                  ),
                                  icon: const Icon(Icons.build_outlined, size: 16),
                                  label: const Text('维护与票据'),
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ],
          );
        },
      ),
    );
  }
}
