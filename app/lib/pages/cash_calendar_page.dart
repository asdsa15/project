// ignore_for_file: deprecated_member_use
// 与全站页面一致使用 flutter/material（新 Material 包的类型与根壳不互通）。
import 'package:flutter/material.dart';

import '../features/after_sales/after_sales_create_page.dart';
import '../features/after_sales/after_sales_models.dart';
import '../features/finance_calendar/finance_calendar_page.dart';
import '../services/app_state.dart';
import '../utils/period.dart';
import 'fixed_costs_page.dart';
import 'life_planner/subscriptions_page.dart';

/// 资金日历的两种视图：保留原有「月历流水 + 预计续费」，新增「未来 30 天」。
enum _CashCalendarMode { month, future }

enum _TxnDetailAction { trackAfterSales }

String _txnTitle(Map<String, dynamic> tx) {
  final note = (tx['note'] ?? '').toString().trim();
  if (note.isNotEmpty) return note;
  final category = (tx['category'] ?? '').toString().trim();
  if (category.isNotEmpty) return category;
  final type = (tx['type'] ?? '').toString().trim();
  if (type.isNotEmpty) return type;
  return '未命名流水';
}

String _entryName(Map<String, dynamic> row, bool plan) {
  if (!plan) return _txnTitle(row);
  final name = (row['name'] ?? '').toString().trim();
  return name.isEmpty ? '续费' : name;
}

String _txnTypeLabel(Map<String, dynamic> tx) {
  final type = (tx['type'] ?? '').toString().trim();
  final kind = (tx['kind'] ?? '').toString().trim();
  if (type == 'expense') return '支出';
  if (type == 'income') return kind == 'refund' ? '退款收入' : '收入';
  if (type == 'transfer') return '转账';
  return type.isEmpty ? '流水' : type;
}

double _txnAmount(Map<String, dynamic> tx) {
  return double.tryParse('${tx['amount']}') ?? 0;
}

String _two(int n) => n.toString().padLeft(2, '0');

String _txnDateLabel(Object? raw) {
  final date = parseLedgerTimestamp(raw)?.toLocal();
  if (date == null) return '日期未知';
  final day = '${date.year}-${_two(date.month)}-${_two(date.day)}';
  if (date.hour == 0 && date.minute == 0) return day;
  return '$day ${_two(date.hour)}:${_two(date.minute)}';
}

class CashCalendarPage extends StatefulWidget {
  const CashCalendarPage({super.key, required this.state, this.date});

  final AppState state;
  final DateTime? date;

  @override
  State<CashCalendarPage> createState() => _CalendarState();
}

class _CalendarState extends State<CashCalendarPage> {
  late DateTime day = DateUtils.dateOnly(widget.date ?? DateTime.now());
  _CashCalendarMode _mode = _CashCalendarMode.month;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    void subscriptions() => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SubscriptionsPage(state: widget.state),
      ),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('资金日历'),
        actions: [
          IconButton(
            tooltip: '固定收支',
            icon: const Icon(Icons.event_repeat, size: 21),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => FixedCostsPage(state: widget.state),
              ),
            ),
          ),
          TextButton(onPressed: subscriptions, child: const Text('订阅管理')),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            _buildModeSwitch(),
            Expanded(
              child: _mode == _CashCalendarMode.future
                  ? FinanceCalendarPage(state: widget.state, embedded: true)
                  : _buildMonthView(cs, subscriptions),
            ),
          ],
        ),
      ),
    );
  }

  /// 两个视图共用的顶部切换；用 FittedBox 保证 360dp 以下或大字号时仍可操作，
  /// 不额外引入 Scrollable（月历的 ListView 仍是页面里唯一的滚动体）。
  Widget _buildModeSwitch() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: SizedBox(
        width: double.infinity,
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: SegmentedButton<_CashCalendarMode>(
              key: const ValueKey('cash_calendar_mode_switch'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment<_CashCalendarMode>(
                  value: _CashCalendarMode.month,
                  label: Text('月历流水'),
                  tooltip: '本月的流水与预计续费',
                ),
                ButtonSegment<_CashCalendarMode>(
                  value: _CashCalendarMode.future,
                  label: Text('未来 30 天'),
                  tooltip: '未来 30 天待处理、已确认与已跳过的收支',
                ),
              ],
              selected: <_CashCalendarMode>{_mode},
              onSelectionChanged: (selected) =>
                  setState(() => _mode = selected.first),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMonthView(ColorScheme cs, VoidCallback openSubscriptions) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (ctx, _) {
        final first = DateTime(day.year, day.month);
        final entries =
            <
              int,
              List<
                ({
                  Map<String, dynamic>? txn,
                  String name,
                  double amount,
                  bool forecast,
                  bool income,
                })
              >
            >{};
        void collect(Map<String, dynamic> row, bool plan) {
          final date = parseLedgerTimestamp(
            row[plan ? 'next_billing_date' : 'occurred_at'],
          )?.toLocal();
          if (date == null || !DateUtils.isSameMonth(date, day)) return;
          final income = ['income', 'refund'].contains(row['type']);
          (entries[date.day] ??= []).add((
            txn: plan ? null : row,
            name: _entryName(row, plan),
            amount: double.tryParse('${row['amount']}') ?? 0,
            forecast: plan,
            income: income,
          ));
        }

        for (final tx in widget.state.transactions) {
          if (tx['confirm_status'] != 'pending') collect(tx, false);
        }
        for (final sub in widget.state.subscriptions) {
          if (![false, 0, '0'].contains(sub['is_active'])) collect(sub, true);
        }
        final rows = entries[day.day] ?? [];
        final net = rows
            .where((r) => !r.forecast)
            .fold<double>(0, (a, r) => a + (r.income ? r.amount : -r.amount));
        void move(int by) =>
            setState(() => day = DateTime(day.year, day.month + by));
        return ListView(
          padding: const EdgeInsets.all(12),
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: '上个月',
                  onPressed: () => move(-1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  child: Center(
                    child: Text(
                      '${day.year} 年 ${day.month} 月',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () =>
                      setState(() => day = DateUtils.dateOnly(DateTime.now())),
                  child: const Text('今天'),
                ),
                IconButton(
                  tooltip: '下个月',
                  onPressed: () => move(1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Column(
                  children: [
                    Row(
                      children: [
                        for (final name in '一二三四五六日'.split(''))
                          Expanded(child: Center(child: Text(name))),
                      ],
                    ),
                    for (
                      int base = 2 - first.weekday;
                      base <= DateUtils.getDaysInMonth(day.year, day.month);
                      base += 7
                    )
                      Row(
                        children: [
                          for (int n = base; n < base + 7; n++)
                            Expanded(
                              child:
                                  n < 1 ||
                                      n >
                                          DateUtils.getDaysInMonth(
                                            day.year,
                                            day.month,
                                          )
                                  ? const SizedBox.shrink()
                                  : Material(
                                      color: n == day.day
                                          ? cs.primaryContainer
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(14),
                                      child: InkWell(
                                        onTap: () => setState(
                                          () => day = DateTime(
                                            day.year,
                                            day.month,
                                            n,
                                          ),
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 8,
                                          ),
                                          child: Column(
                                            children: [
                                              Text(
                                                '$n',
                                                style: TextStyle(
                                                  color: n == day.day
                                                      ? cs.onPrimaryContainer
                                                      : cs.onSurface,
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              SizedBox(
                                                height: 5,
                                                child: Row(
                                                  mainAxisAlignment:
                                                      MainAxisAlignment.center,
                                                  children: [
                                                    for (final plan in [
                                                      false,
                                                      true,
                                                    ])
                                                      if (entries[n]?.any(
                                                            (r) =>
                                                                r.forecast ==
                                                                plan,
                                                          ) ??
                                                          false)
                                                        Container(
                                                          width: 5,
                                                          margin:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 1,
                                                              ),
                                                          decoration:
                                                              BoxDecoration(
                                                                color: plan
                                                                    ? cs.tertiary
                                                                    : cs.primary,
                                                                shape: BoxShape
                                                                    .circle,
                                                              ),
                                                        ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            ListTile(
              title: Text(
                '${day.month} 月 ${day.day} 日 · 净额 ¥${net.toStringAsFixed(2)}',
              ),
              subtitle: const Text('全部已确认流水 · 预计续费不计入净额'),
            ),
            if (rows.isEmpty) const Center(child: Text('当天没有流水或续费')),
            for (final r in rows)
              ListTile(
                leading: Icon(
                  r.forecast ? Icons.autorenew : Icons.receipt_long,
                  color: r.forecast ? cs.tertiary : cs.primary,
                ),
                title: Text(r.name),
                subtitle: Text(
                  r.forecast
                      ? '预计续费'
                      : r.income
                      ? '收入 / 退款'
                      : '支出',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('¥${r.amount.toStringAsFixed(2)}'),
                    // 只有本人可跟踪售后的流水才给可点提示：其他成员的流水
                    // 保持改造前的纯展示行，不新增详情入口。
                    if (!r.forecast && _canTrackAfterSales(r.txn!)) ...[
                      const SizedBox(width: 2),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ],
                ),
                onTap: r.forecast
                    ? openSubscriptions
                    : _canTrackAfterSales(r.txn!)
                    ? () => _openTransaction(r.txn!)
                    : null,
              ),
          ],
        );
      },
    );
  }

  /// 是否本人可跟踪售后的流水：与售后页和服务端归属校验同一口径。
  bool _canTrackAfterSales(Map<String, dynamic> txn) {
    final id = txn['id']?.toString() ?? '';
    return id.isNotEmpty &&
        afterSalesSourceTxns(widget.state)
            .any((t) => t['id']?.toString() == id);
  }

  /// 单条本人流水详情 → 「跟踪售后」。调用前已由 [_canTrackAfterSales] 校验。
  Future<void> _openTransaction(Map<String, dynamic> txn) async {
    final id = txn['id']?.toString() ?? '';
    final action = await showModalBottomSheet<_TxnDetailAction>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _TransactionDetailSheet(txn: txn),
    );
    if (!mounted || action != _TxnDetailAction.trackAfterSales) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            AfterSalesCreatePage(state: widget.state, initialSourceTxnId: id),
      ),
    );
  }
}

class _TransactionDetailSheet extends StatelessWidget {
  const _TransactionDetailSheet({required this.txn});

  final Map<String, dynamic> txn;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final income = ['income', 'refund'].contains(txn['type']);
    final id = (txn['id'] ?? '').toString();
    final category = (txn['category'] ?? '').toString().trim();
    final counterparty =
        (txn['counterparty'] ?? txn['merchant'] ?? txn['payee'] ?? '')
            .toString()
            .trim();
    final amount = _txnAmount(txn);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '账单详情',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  backgroundColor: cs.secondaryContainer,
                  foregroundColor: cs.onSecondaryContainer,
                  child: Icon(
                    income
                        ? Icons.south_west_rounded
                        : Icons.north_east_rounded,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _txnTitle(txn),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _txnTypeLabel(txn),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${income ? '+' : '-'}¥${amount.toStringAsFixed(2)}',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: income ? cs.tertiary : cs.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _detailRow(theme, '日期', _txnDateLabel(txn['occurred_at'])),
            if (category.isNotEmpty) _detailRow(theme, '分类', category),
            if (counterparty.isNotEmpty) _detailRow(theme, '对方', counterparty),
            if (id.isNotEmpty) _detailRow(theme, '流水 ID', id, selectable: true),
            const SizedBox(height: 10),
            Text(
              '仅本人可见：以这笔流水为来源新建售后单，不会改写原流水。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              key: const ValueKey('cash_calendar_track_after_sales'),
              onPressed: () =>
                  Navigator.of(context).pop(_TxnDetailAction.trackAfterSales),
              icon: const Icon(Icons.support_agent_rounded),
              label: const Text('跟踪售后'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _detailRow(
    ThemeData theme,
    String label,
    String value, {
    bool selectable = false,
  }) {
    final style = theme.textTheme.bodyMedium;
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: style?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: selectable
                ? SelectableText(value, style: style)
                : Text(value, style: style),
          ),
        ],
      ),
    );
  }
}
