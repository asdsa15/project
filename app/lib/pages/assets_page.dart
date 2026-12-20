import 'package:flutter/material.dart';
import '../services/app_state.dart';
import '../utils/recognize_fields.dart';
import '../widgets/recognize_fill_button.dart';

/// 退款识别：本轮后端 transactions.type 只允许 expense/income，退款先映射为
/// income + category '退款'；未来后端开放 type 'refund' 时同样识别，统一按退款展示。
bool _isRefundTx(Map<String, dynamic> tx) =>
    tx['type'] == 'refund' ||
    (tx['type'] == 'income' && tx['category']?.toString() == '退款');

/// 正向入账（收入或退款）：金额前显示 '+'，用收入同款绿色；其余按支出展示。
bool _isPositiveTx(Map<String, dynamic> tx) =>
    tx['type'] == 'income' || tx['type'] == 'refund';

class AssetsPage extends StatefulWidget {
  final AppState state;
  final VoidCallback? onOpenDrawer;
  const AssetsPage({super.key, required this.state, this.onOpenDrawer});

  @override
  State<AssetsPage> createState() => _AssetsPageState();
}

class _AssetsPageState extends State<AssetsPage> {
  int _tab = 0; // 0=家庭账单, 1=周期订阅, 2=证件到期, 3=旅游足迹

  Future<void> _addCurrent() async {
    if (_tab == 0) {
      final amountCtrl = TextEditingController();
      final catCtrl = TextEditingController(text: '餐饮');
      final noteCtrl = TextEditingController();
      String type = 'expense';
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setD) => AlertDialog(
            title: const Text('记一笔（个人私密账本）'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'expense', label: Text('支出')),
                    ButtonSegment(value: 'income', label: Text('收入')),
                  ],
                  selected: {type},
                  onSelectionChanged: (v) => setD(() => type = v.first),
                ),
                TextField(
                  controller: amountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '金额（元）'),
                ),
                TextField(controller: catCtrl, decoration: const InputDecoration(labelText: '分类（餐饮/交通/日用…）')),
                TextField(controller: noteCtrl, decoration: const InputDecoration(labelText: '备注（可选）')),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('记账')),
            ],
          ),
        ),
      );
      final amt = double.tryParse(amountCtrl.text);
      if (ok == true && amt != null && amt > 0) {
        await widget.state.addTransaction(
          amount: amt,
          type: type,
          category: catCtrl.text,
          note: noteCtrl.text,
        );
      }
    } else if (_tab == 1) {
      final nameCtrl = TextEditingController();
      final amountCtrl = TextEditingController();
      final dateCtrl = TextEditingController(
        text: DateTime.now().add(const Duration(days: 30)).toIso8601String().substring(0, 10),
      );
      String cycle = 'monthly';
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setD) => AlertDialog(
            title: const Text('新增周期订阅'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '服务名称')),
                TextField(
                  controller: amountCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: '金额（元）'),
                ),
                DropdownButtonFormField<String>(
                  initialValue: cycle,
                  decoration: const InputDecoration(labelText: '周期'),
                  items: const [
                    DropdownMenuItem(value: 'monthly', child: Text('按月')),
                    DropdownMenuItem(value: 'quarterly', child: Text('按季')),
                    DropdownMenuItem(value: 'yearly', child: Text('按年')),
                  ],
                  onChanged: (v) => setD(() => cycle = v ?? 'monthly'),
                ),
                TextField(controller: dateCtrl, decoration: const InputDecoration(labelText: '下次扣费日 (YYYY-MM-DD)')),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
            ],
          ),
        ),
      );
      final amt = double.tryParse(amountCtrl.text);
      if (ok == true && nameCtrl.text.trim().isNotEmpty && amt != null) {
        await widget.state.addSubscription(
          name: nameCtrl.text,
          amount: amt,
          billingCycle: cycle,
          nextBillingDate: dateCtrl.text.trim(),
        );
      }
    } else if (_tab == 2) {
      final nameCtrl = TextEditingController();
      final typeCtrl = TextEditingController(text: '保单/证件');
      final dateCtrl = TextEditingController(
        text: DateTime.now().add(const Duration(days: 90)).toIso8601String().substring(0, 10),
      );
      final aiWarnings = <String>[];
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setS) => AlertDialog(
            title: const Text('新增证件/保单到期提醒'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  RecognizeFillHeader(
                    warnings: aiWarnings,
                    button: RecognizeFillButton(
                      kind: 'certificate',
                      client: widget.state.client,
                      onFilled: (outcome) async {
                        if (!ctx.mounted) return;
                        final f = outcome.fields;
                        final expiry = pickField(f, 'expiry_date');
                        fillTextIfPresent(nameCtrl, pickField(f, 'name'));
                        fillTextIfPresent(typeCtrl, pickField(f, 'cert_type'));
                        // 没识别到到期日时保留默认日期，并明确提醒手动填写
                        fillTextIfPresent(dateCtrl, expiry);
                        setS(() {
                          aiWarnings
                            ..clear()
                            ..addAll(outcome.warnings);
                          if (expiry.isEmpty &&
                              !aiWarnings.any((w) => w.contains('到期日'))) {
                            aiWarnings.add('未识别到到期日，请手动填写');
                          }
                        });
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '名称（如 车险/护照/驾照）')),
                  TextField(controller: typeCtrl, decoration: const InputDecoration(labelText: '类别')),
                  TextField(controller: dateCtrl, decoration: const InputDecoration(labelText: '到期日 (YYYY-MM-DD)')),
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
      if (ok == true && nameCtrl.text.trim().isNotEmpty) {
        await widget.state.addCertificate(
          name: nameCtrl.text,
          certType: typeCtrl.text,
          expiryDate: dateCtrl.text,
        );
      }
    } else {
      final cityCtrl = TextEditingController();
      final dateCtrl = TextEditingController(text: DateTime.now().toIso8601String().substring(0, 10));
      final noteCtrl = TextEditingController();
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('点亮旅游城市'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: cityCtrl, decoration: const InputDecoration(labelText: '城市名')),
              TextField(controller: dateCtrl, decoration: const InputDecoration(labelText: '出发日期 (YYYY-MM-DD)')),
              TextField(controller: noteCtrl, decoration: const InputDecoration(labelText: '足迹备注')),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
          ],
        ),
      );
      if (ok == true && cityCtrl.text.trim().isNotEmpty) {
        await widget.state.addTrip(
          cityName: cityCtrl.text,
          startDate: dateCtrl.text.trim(),
          notes: noteCtrl.text,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final myId = s.currentMember?['id']?.toString();
    final pendingMine = s.transactions
        .where((tx) => tx['confirm_status'] == 'pending' && tx['owner_id']?.toString() == myId)
        .toList();
    final confirmedTx = s.transactions.where((tx) => tx['confirm_status'] != 'pending').toList();

    double totalExpense = 0;
    double totalIncome = 0;
    for (final tx in confirmedTx) {
      final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
      // 正向入账（收入或退款）计入收入侧；退款本轮映射为 income + 分类「退款」自动命中，
      // 未来后端直接返回 type 'refund' 时也按正数计入收入，不再被误算作支出。
      if (_isPositiveTx(tx)) {
        totalIncome += amt;
      } else {
        totalExpense += amt;
      }
    }

    return Scaffold(
      appBar: AppBar(
        leading: widget.onOpenDrawer != null
            ? IconButton(icon: const Icon(Icons.menu), onPressed: widget.onOpenDrawer)
            : null,
        title: Text(_tab == 0 ? '个人私密账本' : '家庭共享资产与足迹'),
        actions: [
          if (_tab == 0 && s.isConfigured)
            IconButton(
              tooltip: '拉取本机支付通知',
              icon: const Icon(Icons.notifications_active_outlined),
              onPressed: () async {
                final count = await s.syncPendingPaymentNotifications();
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(count < 0 ? '部分通知未导入，请重试' : count > 0 ? '已导入 $count 条待确认自动记账' : '暂无新的支付通知')),
                  );
                }
              },
            ),
        ],
      ),
      floatingActionButton: s.isConfigured
          ? FloatingActionButton(onPressed: _addCurrent, child: const Icon(Icons.add))
          : null,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 0, label: Text('账单')),
                ButtonSegment(value: 1, label: Text('订阅')),
                ButtonSegment(value: 2, label: Text('证件')),
                ButtonSegment(value: 3, label: Text('足迹')),
              ],
              selected: {_tab},
              onSelectionChanged: (v) => setState(() => _tab = v.first),
            ),
          ),
          if (_tab == 0)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Column(
                children: [
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          Column(
                            children: [
                              const Text('个人已确认支出'),
                              Text(
                                '¥${totalExpense.toStringAsFixed(2)}',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ],
                          ),
                          Column(
                            children: [
                              const Text('个人已确认收入'),
                              Text(
                                '¥${totalIncome.toStringAsFixed(2)}',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (s.isAdmin && s.showAdminFamilyLedger && s.adminFamilyTx != null)
                    Card(
                      color: Theme.of(context).colorScheme.tertiaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '管理员 · 家庭整合账单（侧边栏已开启）',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '全家合计：支出 ¥${((s.adminFamilyTx!['total_expense'] as num?) ?? 0).toStringAsFixed(2)}  ·  收入 ¥${((s.adminFamilyTx!['total_income'] as num?) ?? 0).toStringAsFixed(2)}',
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 4),
                            ...((s.adminFamilyTx!['by_member'] as List<dynamic>? ?? []).map((m) {
                              final mm = m as Map<String, dynamic>;
                              return Text(
                                '· ${mm['member_name']}：支出 ¥${((mm['expense'] as num?) ?? 0).toStringAsFixed(2)} / 收入 ¥${((mm['income'] as num?) ?? 0).toStringAsFixed(2)}（${mm['count']}笔）',
                                style: const TextStyle(fontSize: 12),
                              );
                            })),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: s.syncAll,
              child: _tab == 0
                  ? _buildTx(s, pendingMine, confirmedTx)
                  : _tab == 1
                      ? _buildSubs(s)
                      : _tab == 2
                          ? _buildCerts(s)
                          : _buildTrips(s),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTx(AppState s, List<Map<String, dynamic>> pendingMine, List<Map<String, dynamic>> confirmed) {
    if (pendingMine.isEmpty && confirmed.isEmpty) {
      return const Center(child: Text('还没有家庭账单，点右下角 + 记一笔'));
    }
    return ListView(
      children: [
        if (pendingMine.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Text('待确认自动记账（仅本人可确认）', style: Theme.of(context).textTheme.titleSmall),
          ),
          ...pendingMine.map((tx) {
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final isRefund = _isRefundTx(tx);
            final isPositive = _isPositiveTx(tx);
            final catLabel = isRefund ? '退款' : '${tx['category'] ?? '自动记账'}';
            return Card(
              margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: ListTile(
                title: Text(
                  '$catLabel ${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                  style: isRefund
                      ? const TextStyle(color: Color(0xFF10B981), fontWeight: FontWeight.w600)
                      : null,
                ),
                subtitle: Text('${tx['note'] ?? ''}'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => s.deleteItem('transactions', tx['id'].toString()),
                      child: const Text('忽略'),
                    ),
                    FilledButton(
                      onPressed: () => s.confirmTransaction(tx),
                      child: const Text('确认'),
                    ),
                  ],
                ),
              ),
            );
          }),
          const Divider(),
        ],
        ...confirmed.map((tx) {
          final isRefund = _isRefundTx(tx);
          final isPositive = _isPositiveTx(tx);
          final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
          final occurred = (tx['occurred_at'] ?? '').toString();
          final dateLabel = occurred.length >= 10 ? occurred.substring(0, 10) : occurred;
          final catLabel = isRefund ? '退款' : '${tx['category'] ?? '未分类'}';
          return ListTile(
            leading: Icon(
              isRefund
                  ? Icons.assignment_return_outlined
                  : (isPositive ? Icons.arrow_downward : Icons.arrow_upward),
              color: isPositive ? const Color(0xFF10B981) : null,
            ),
            title: Text(
              '$catLabel  ${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
              style: isPositive ? const TextStyle(color: Color(0xFF10B981)) : null,
            ),
            subtitle: Text('${tx['note'] ?? ''}  $dateLabel'),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () => s.deleteItem('transactions', tx['id'].toString()),
            ),
          );
        }),
      ],
    );
  }

  Widget _buildSubs(AppState s) {
    if (s.subscriptions.isEmpty) {
      return const Center(child: Text('暂无周期订阅'));
    }
    return ListView.builder(
      itemCount: s.subscriptions.length,
      itemBuilder: (_, i) {
        final sub = s.subscriptions[i];
        return ListTile(
          leading: const Icon(Icons.subscriptions_outlined),
          title: Text('${sub['name']} · ¥${sub['amount']}'),
          subtitle: Text('下次扣费：${sub['next_billing_date']}（${sub['billing_cycle']}）'),
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline, size: 20),
            onPressed: () => s.deleteItem('subscriptions', sub['id'].toString()),
          ),
        );
      },
    );
  }

  Widget _buildCerts(AppState s) {
    if (s.certificates.isEmpty) {
      return const Center(child: Text('暂无证件/保单到期提醒，点 + 新建'));
    }
    return ListView.builder(
      itemCount: s.certificates.length,
      itemBuilder: (_, i) {
        final c = s.certificates[i];
        return ListTile(
          leading: const Icon(Icons.badge_outlined),
          title: Text(c['name']?.toString() ?? ''),
          subtitle: Text('到期日：${c['expiry_date']}（提前 ${c['remind_days_before'] ?? 30} 天提醒）'),
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline, size: 20),
            onPressed: () => s.deleteItem('certificates', c['id'].toString()),
          ),
        );
      },
    );
  }

  Widget _buildTrips(AppState s) {
    if (s.trips.isEmpty) {
      return const Center(child: Text('还没有旅游足迹，点 + 点亮第一个城市'));
    }
    return ListView.builder(
      itemCount: s.trips.length,
      itemBuilder: (_, i) {
        final trip = s.trips[i];
        return ListTile(
          leading: const Icon(Icons.place_outlined),
          title: Text(trip['city_name']?.toString() ?? ''),
          subtitle: Text('${trip['start_date']}  ${trip['notes'] ?? ''}'),
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline, size: 20),
            onPressed: () => s.deleteItem('trips', trip['id'].toString()),
          ),
        );
      },
    );
  }
}
