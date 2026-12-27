// 入口页挂在根 MaterialApp 下，必须沿用同一套 Material 类型；仓库尚未迁移 material_ui。
// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../features/after_sales/after_sales_page.dart';
import '../features/family_availability/family_availability_page.dart';
import '../features/family_plan/family_responsibility_section.dart';
import '../features/family_tasks/family_tasks_page.dart';
import '../features/finance_calendar/finance_calendar_page.dart';
import '../features/pickup_cards/pickup_cards_page.dart';
import '../features/purchase_flow/purchase_flow_page.dart';
import '../features/trip_prep/trip_prep_page.dart';
import '../features/weekly_decisions/weekly_decisions_page.dart';
import '../services/app_state.dart';

/// 新协作能力统一入口：按「买与取 → 一起安排 → 钱与售后」组织，避免把八个入口散落到个人设置里。
class FamilyPlanHubPage extends StatelessWidget {
  const FamilyPlanHubPage({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('家庭协作与计划')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          children: [
            Text(
              '这里把家里要一起决定、一起记住的事集中起来。你的私人账本、支付记录、小票照片和取件码不会出现在家庭视图里；只有你明确选择分享的结果，家人才看得到。',
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FamilyResponsibilitySection(state: state),
            const SizedBox(height: 14),
            _section(context, '买与取'),
            _tile(
              context,
              key: const ValueKey('plan_hub_purchase'),
              icon: Icons.shopping_bag_outlined,
              title: '本次买了什么',
              subtitle: '选好本次要买的清单，买回后核对小票，记下已买、仍缺、替代品和临时加购；入账没成功的步骤可重试。',
              page: () => PurchaseFlowPage(state: state),
            ),
            _tile(
              context,
              key: const ValueKey('plan_hub_pickup'),
              icon: Icons.inventory_2_outlined,
              title: '家庭代取',
              subtitle: '货主发起脱敏代取卡，家人接手取件，货主确认签收；取件码只在本地展示',
              page: () => PickupCardsPage(state: state),
            ),
            const SizedBox(height: 14),
            _section(context, '一起安排'),
            _tile(
              context,
              key: const ValueKey('plan_hub_availability'),
              icon: Icons.event_available_outlined,
              title: '找共同空闲',
              subtitle: '按各自班表算共同空档，选定后逐个确认',
              page: () => FamilyAvailabilityPage(state: state),
            ),
            _tile(
              context,
              key: const ValueKey('plan_hub_tasks'),
              icon: Icons.checklist_rtl_rounded,
              title: '家庭任务',
              subtitle: '分派、接单、完成凭据与交接流程',
              page: () => FamilyTasksPage(state: state),
            ),
            _tile(
              context,
              key: const ValueKey('plan_hub_weekly'),
              icon: Icons.fact_check_outlined,
              title: '每周待决定',
              subtitle: '交接、逾期待办、报销与续费，最多三件先处理',
              page: () => WeeklyDecisionsPage(state: state),
            ),
            _tile(
              context,
              key: const ValueKey('plan_hub_trip'),
              icon: Icons.luggage_outlined,
              title: '出行准备',
              subtitle: '从票务生成清单；改期、取消与旅后整理不丢已完成项',
              page: () => TripPrepPage(state: state),
            ),
            const SizedBox(height: 14),
            _section(context, '钱与售后'),
            _tile(
              context,
              key: const ValueKey('plan_hub_finance'),
              icon: Icons.calendar_month_outlined,
              title: '财务日历',
              subtitle: '未来 30 天的续费、还款、退款与现金流',
              page: () => FinanceCalendarPage(state: state),
            ),
            _tile(
              context,
              key: const ValueKey('plan_hub_after_sales'),
              icon: Icons.assignment_return_outlined,
              title: '售后管理',
              subtitle: '退货、换货与保修期限，退款只记真实到账',
              page: () => AfterSalesPage(state: state),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 4, 2, 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w700,
          color: Theme.of(context).colorScheme.primary,
          letterSpacing: 0.3,
        ),
      ),
    );
  }

  Widget _tile(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget Function() page,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        key: key,
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () =>
              Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: (_) => page())),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, size: 21, color: cs.onPrimaryContainer),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
