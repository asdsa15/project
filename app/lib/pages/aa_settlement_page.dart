// AA 结算页（LifeOS 1.5.1，只读）：
// 统计「我」本月记账时填写的 AA 分摊里，其他成员应付我的金额。
// 仅作建议，不自动转账；金额完全来自本地账单的 split_json。

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/ledger_aa.dart';
import '../utils/period.dart';
import '../widgets/common/common.dart';

class AaSettlementPage extends StatelessWidget {
  const AaSettlementPage({super.key, required this.state});

  final AppState state;

  String _money(double value) => value.toStringAsFixed(2);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final month = monthKeyLocal(DateTime.now());
        final settlement = aaSettlement(
          transactions: state.transactions,
          myId: (state.currentMember?['id'] ?? '').toString(),
          myName: (state.currentMember?['name'] ?? '').toString(),
          month: month,
        );
        final entries = settlement.entries.toList();

        return Scaffold(
          appBar: AppBar(title: const Text('AA 结算')),
          body: entries.isEmpty
              ? SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                      kGapPage, 40, kGapPage, kGapPage),
                  child: const AppEmptyState(
                    icon: Icons.group_outlined,
                    title: '本月还没有 AA 分摊',
                    message: '记账时打开「AA 分摊」，填好每位成员应付你的金额，这里会自动汇总',
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(
                      kGapPage, kGapItem, kGapPage, 32),
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(
                          left: 2, right: 2, bottom: kGapItem),
                      child: Text(
                        '$month · 本月 AA 结算',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    AppCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < entries.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 18,
                                thickness: 0.5,
                                color: kCardBorder(cs),
                              ),
                            Text(
                              '${entries[i].key} 应付我 ¥${_money(entries[i].value)}',
                              key: ValueKey('aa-row-${entries[i].key}'),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: kGapItem),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        '仅作建议，不自动转账；金额来自你记账时填写的 AA 分摊',
                        key: const ValueKey('aa-note'),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}
