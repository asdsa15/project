import 'package:flutter/material.dart';
import '../services/app_state.dart';

/// 大件折旧与日均成本管理页（对应方案第 2、5 节 assets 表）
class AssetsDepreciationPage extends StatelessWidget {
  final AppState state;
  const AssetsDepreciationPage({super.key, required this.state});

  Future<void> _showAddAsset(BuildContext context) async {
    final nameCtrl = TextEditingController();
    final priceCtrl = TextEditingController();
    final dateCtrl = TextEditingController(text: DateTime.now().toIso8601String().substring(0, 10));
    final monthsCtrl = TextEditingController(text: '36');
    final salvageCtrl = TextEditingController(text: '0');

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增大件资产'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: nameCtrl, autofocus: true, decoration: const InputDecoration(labelText: '物品名称（如 笔记本电脑/相机）')),
              TextField(controller: priceCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: '购入价格（元）')),
              TextField(controller: dateCtrl, decoration: const InputDecoration(labelText: '购入日期 (YYYY-MM-DD)')),
              TextField(controller: monthsCtrl, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: '预计使用月数（可选，如 36）')),
              TextField(controller: salvageCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: '预计残值（可选，默认 0）')),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );

    final price = double.tryParse(priceCtrl.text);
    if (ok == true && nameCtrl.text.trim().isNotEmpty && price != null && price > 0) {
      await state.addAsset(
        name: nameCtrl.text,
        purchasePrice: price,
        purchaseDate: dateCtrl.text.trim(),
        usefulLifeMonths: int.tryParse(monthsCtrl.text),
        salvageValue: double.tryParse(salvageCtrl.text),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('大件资产折旧')),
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
          double totalPrice = 0;
          double totalDailyCost = 0;
          for (final a in state.assets) {
            final p = (a['purchase_price'] as num?)?.toDouble() ?? 0;
            final s = (a['salvage_value'] as num?)?.toDouble() ?? 0;
            final d = DateTime.tryParse(a['purchase_date']?.toString() ?? '');
            final days = d != null ? DateTime.now().difference(d).inDays.clamp(1, 36500) : 1;
            totalPrice += p;
            totalDailyCost += (p - s).clamp(0, p) / days;
          }

          return ListView(
            padding: const EdgeInsets.all(14),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      Column(
                        children: [
                          const Text('大件总投入', style: TextStyle(fontSize: 12)),
                          Text('¥${totalPrice.toStringAsFixed(0)}', style: Theme.of(context).textTheme.titleMedium),
                        ],
                      ),
                      Column(
                        children: [
                          const Text('当前合计日均成本', style: TextStyle(fontSize: 12)),
                          Text('¥${totalDailyCost.toStringAsFixed(2)}/天', style: Theme.of(context).textTheme.titleMedium),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              ...state.assets.map((a) {
                final price = (a['purchase_price'] as num?)?.toDouble() ?? 0;
                final salvage = (a['salvage_value'] as num?)?.toDouble() ?? 0;
                final d = DateTime.tryParse(a['purchase_date']?.toString() ?? '');
                final days = d != null ? DateTime.now().difference(d).inDays.clamp(1, 36500) : 1;
                final daily = (price - salvage).clamp(0, price) / days;
                return Card(
                  child: ListTile(
                    leading: const Icon(Icons.devices_other_outlined),
                    title: Text('${a['name']} · ¥${price.toStringAsFixed(0)}'),
                    subtitle: Text('购于 ${a['purchase_date']}（已用 $days 天）· 日均 ¥${daily.toStringAsFixed(2)}/天'),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () => state.deleteItem('assets', a['id'].toString()),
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
