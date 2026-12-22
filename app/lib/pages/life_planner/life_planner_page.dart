// v2.0 生活规划中心页（方案 §4.5 / P3-3）。
//
// 顶部「需要留意」一行式提醒（buildProactiveHints 汇总 state 的 budgets/transactions/
// packages/certificates/medications/subscriptions + service 的 rental/insurance policies
// + pending 计数）；下方分组入口直达各二级页。新功能一律不进首页卡片。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../services/population_store.dart';
import '../personal_extras_page.dart';
import '../schedule_page.dart';
import 'bill_import_page.dart';
import 'budget_period_page.dart';
import 'campus_cards_page.dart';
import 'course_materials_page.dart';
import 'gifts_page.dart';
import 'handover_notes_page.dart';
import 'insurance_policies_page.dart';
import 'loans_page.dart';
import 'mistake_book_page.dart';
import 'planner_common.dart';
import 'rental_contracts_page.dart';
import 'savings_goals_page.dart';
import 'social_insurance_page.dart';
import 'student_schedule_page.dart';
import 'subscriptions_page.dart';
import 'trip_import_page.dart';
import 'vehicles_page.dart';
import 'work_reminders_page.dart';

class _PlannerEntry {
  const _PlannerEntry({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.builder,
  });

  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final WidgetBuilder builder;
}

class _PlannerSection {
  const _PlannerSection(this.title, this.entries);
  final String title;
  final List<_PlannerEntry> entries;
}

class LifePlannerPage extends StatefulWidget {
  const LifePlannerPage({
    super.key,
    required this.state,
    this.service,
    this.store,
  });

  final AppState state;
  final LifePlannerService? service;

  /// 可选注入本机人群数据存储（单测用）；不传时自动按当前成员/账号创建。
  final PopulationStore? store;

  @override
  State<LifePlannerPage> createState() => _LifePlannerPageState();
}

class _LifePlannerPageState extends State<LifePlannerPage> {
  late LifePlannerService _svc;
  bool _ownsService = false;
  late PopulationStore _pop;
  bool _ownsPop = false;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _svc = widget.service ?? LifePlannerService(widget.state);
    _ownsService = widget.service == null;
    _pop = widget.store ?? PopulationStore(widget.state);
    _ownsPop = widget.store == null;
    _svc.load();
    _pop.ensureLoaded();
  }

  @override
  void dispose() {
    if (_ownsService) _svc.dispose();
    if (_ownsPop) _pop.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await _svc.load(force: true);
      await _pop.reload();
      if (widget.state.isConfigured) {
        try {
          await widget.state.syncAll();
        } catch (_) {}
      }
      if (mounted) plannerSnack(context, '已刷新生活规划数据');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  void _open(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  List<_PlannerSection> _sections() {
    final s = widget.state;
    final svc = _svc;
    return <_PlannerSection>[
      _PlannerSection('钱与保障', <_PlannerEntry>[
        _PlannerEntry(
          id: 'social_insurance',
          title: '五险一金与个税',
          subtitle: '缴费基数/比例 · 累计预扣 · 年度汇算补退税',
          icon: Icons.account_balance_outlined,
          builder: (_) => SocialInsurancePage(state: s, service: svc),
        ),
        _PlannerEntry(
          id: 'budget_period',
          title: '预算周期',
          subtitle: '月/周/学期切换 · 区间进度 · 预算建议一键采用',
          icon: Icons.pie_chart_outline_rounded,
          builder: (_) => BudgetPeriodPage(state: s),
        ),
        _PlannerEntry(
          id: 'bill_import',
          title: '账单导入向导',
          subtitle: '微信/支付宝/银行/通用 CSV 预览与去重导入',
          icon: Icons.receipt_long_outlined,
          builder: (_) => BillImportPage(state: s),
        ),
        _PlannerEntry(
          id: 'loans',
          title: '贷款与家庭大额',
          subtitle: '等额本息/本金 · 月供与总利息 · 提前还款测算',
          icon: Icons.request_quote_outlined,
          builder: (_) => LoansPage(state: s, service: svc),
        ),
        _PlannerEntry(
          id: 'insurance',
          title: '保单汇总',
          subtitle: '家庭保单 · 年度保费合计 · 续保提醒',
          icon: Icons.shield_outlined,
          builder: (_) => InsurancePoliciesPage(state: s, service: svc, store: _pop),
        ),
        _PlannerEntry(
          id: 'savings',
          title: '储蓄目标',
          subtitle: '进度与里程碑 · 52 周/12 月攒钱挑战',
          icon: Icons.savings_outlined,
          builder: (_) => SavingsGoalsPage(state: s),
        ),
        _PlannerEntry(
          id: 'gifts',
          title: '人情往来',
          subtitle: '收/送/净额 · 待还礼提醒 · 标记已还礼',
          icon: Icons.card_giftcard_outlined,
          builder: (_) => GiftsPage(state: s, service: svc),
        ),
      ]),
      _PlannerSection('校园与生活', <_PlannerEntry>[
        _PlannerEntry(
          id: 'subscriptions',
          title: '订阅续费',
          subtitle: '视频/音乐/云盘/健身/软件 · 扣费与试用提醒',
          icon: Icons.subscriptions_outlined,
          builder: (_) => SubscriptionsPage(state: s, store: _pop),
        ),
        _PlannerEntry(
          id: 'campus_cards',
          title: '校园卡包',
          subtitle: '饭卡/水卡/电费/借阅 · 低余额与到期提醒',
          icon: Icons.credit_card_outlined,
          builder: (_) => CampusCardsPage(state: s, service: svc),
        ),
        _PlannerEntry(
          id: 'grades',
          title: '成绩与 GPA',
          subtitle: '目标 GPA/保研线 · 成绩粘贴导入 · 学分进度',
          icon: Icons.school_outlined,
          builder: (_) => PersonalExtrasPage(state: s, initialTab: 1),
        ),
        _PlannerEntry(
          id: 'exam_nodes',
          title: '考试节点',
          subtitle: '报名/缴费/准考证打印/考试节点倒计时',
          icon: Icons.event_note_outlined,
          builder: (_) => SchedulePage(state: s, initialTab: 1),
        ),
        _PlannerEntry(
          id: 'rental',
          title: '租房合同与押金',
          subtitle: '合同到期提醒 · 押金已付/待退/已退状态机',
          icon: Icons.home_work_outlined,
          builder: (_) => RentalContractsPage(state: s, service: svc, store: _pop),
        ),
        _PlannerEntry(
          id: 'vehicles',
          title: '车辆全生命周期',
          subtitle: '保险/年检/ETC/保养日期与里程 · 手工违章登记',
          icon: Icons.directions_car_outlined,
          builder: (_) => VehiclesPage(state: s, service: svc, store: _pop),
        ),
        _PlannerEntry(
          id: 'course_materials',
          title: '课程资料库',
          subtitle: '按课程归档链接/笔记/资料文本 · 搜索筛选 · 仅本人本机',
          icon: Icons.folder_copy_outlined,
          builder: (_) => CourseMaterialsPage(state: s, store: _pop),
        ),
        _PlannerEntry(
          id: 'mistake_book',
          title: '错题本',
          subtitle: '错题/错因/正解/标签 · 待复习/已掌握 · 间隔复习提醒',
          icon: Icons.book_outlined,
          builder: (_) => MistakeBookPage(state: s, store: _pop),
        ),
        _PlannerEntry(
          id: 'student_schedule',
          title: '考试日程与作业指令',
          subtitle: '本人考试/作业统一日程 · 复合指令解析预览后添加',
          icon: Icons.event_available_outlined,
          builder: (_) => StudentSchedulePage(state: s),
        ),
      ]),
      _PlannerSection('工作与交接', <_PlannerEntry>[
        _PlannerEntry(
          id: 'work_reminders',
          title: '工作与提醒',
          subtitle: '发薪日 · 信用卡账单/还款日 · 话费水电燃气余额 · 通勤与限行',
          icon: Icons.work_outline_rounded,
          builder: (_) => WorkRemindersPage(state: s, store: _pop),
        ),
        _PlannerEntry(
          id: 'handover_notes',
          title: '到期交接',
          subtitle: '租房/保单/车辆/订阅到期的家人交接清单与提醒',
          icon: Icons.swap_horiz_rounded,
          builder: (_) => HandoverNotesPage(state: s, store: _pop),
        ),
      ]),
      _PlannerSection('出行', <_PlannerEntry>[
        _PlannerEntry(
          id: 'trip_import',
          title: '行程导入',
          subtitle: '粘贴 12306 / 机票文本解析预览并导入足迹',
          icon: Icons.train_outlined,
          builder: (_) => TripImportPage(state: s),
        ),
      ]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('life-planner-page'),
      appBar: AppBar(
        title: const Text('生活规划'),
        actions: [
          IconButton(
            key: const ValueKey('life-planner-refresh'),
            tooltip: '刷新',
            icon: _refreshing
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded),
            onPressed: _refreshing ? null : _refresh,
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc, _pop]),
        builder: (context, _) {
          final s = widget.state;
          final now = DateTime.now();
          final rentalContracts = _svc.items('rental-contracts');
          final insurancePolicies = _svc.items('insurance-policies');
          final vehicles = _svc.items('vehicles');
          final vehiclePresets = <String, String>{
            for (final v in vehicles)
              if ((_pop.pref('vehicle_restriction_${v['id'] ?? ''}')?['preset'] ?? '').toString().trim().isNotEmpty)
                (v['id'] ?? '').toString():
                    (_pop.pref('vehicle_restriction_${v['id'] ?? ''}')!['preset']).toString().trim(),
          };
          final hints = LifePlannerService.proactiveHints(
            now: now,
            monthKey: s.currentMonthKey,
            budgets: s.budgets,
            transactions: s.transactions,
            packages: s.packages,
            certificates: s.certificates,
            medications: s.medications,
            subscriptions: s.subscriptions,
            rentalContracts: rentalContracts,
            insurancePolicies: insurancePolicies,
            vehicles: vehicles,
            vehiclePresetOverrides: vehiclePresets,
            pendingTxnCount: s.pendingTransactions.length,
            localReviewCount: s.paymentReviews.length,
            mistakes: _pop.items(PopulationStore.collectionMistakes),
            workReminders: _pop.items(PopulationStore.collectionWorkReminders),
            handoverNotes: _pop.items(PopulationStore.collectionHandoverNotes),
            vehicleViolations:
                _pop.items(PopulationStore.collectionVehicleViolations),
          );
          final hasLoadError = LifePlannerService.kLifePlannerResources
              .any((p) => _svc.lastErrorOf(p) != null);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 32),
            children: [
              Card(
                key: const ValueKey('life-planner-hints'),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.notifications_active_outlined, size: 17, color: cs.primary),
                          const SizedBox(width: 6),
                          Text(
                            '需要留意',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(width: 6),
                          if (hints.isNotEmpty)
                            Text(
                              '${hints.length} 条',
                              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      if (hints.isEmpty)
                        Text(
                          '暂无需要留意的事项',
                          key: const ValueKey('life-planner-hints-empty'),
                          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                        )
                      else
                        for (final h in hints)
                          PlannerAlertRow(
                            key: ValueKey('life-planner-hint-${h.id}'),
                            icon: _hintIcon(h.kind),
                            color: h.priority >= 90 ? cs.error : cs.primary,
                            text: h.text,
                          ),
                    ],
                  ),
                ),
              ),
              if (hasLoadError)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: PlannerNote(
                    '部分生活规划数据加载失败（已展示本地缓存，稍后可点右上角刷新）',
                    icon: Icons.wifi_off_rounded,
                  ),
                ),
              const SizedBox(height: 6),
              for (final section in _sections()) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
                  child: Text(
                    section.title,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Card(
                  child: Column(
                    children: [
                      for (var i = 0; i < section.entries.length; i++) ...[
                        _buildEntryTile(cs, section.entries[i]),
                        if (i < section.entries.length - 1)
                          Divider(height: 1, indent: 52, color: cs.outlineVariant.withValues(alpha: 0.4)),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              const PlannerNote('生活规划的新功能不占首页卡片，统一收在这里；需要提醒的事项会汇总到顶部「需要留意」一行式提示。'),
            ],
          );
        },
      ),
    );
  }

  IconData _hintIcon(String kind) {
    switch (kind) {
      case 'budget':
        return Icons.pie_chart_outline_rounded;
      case 'pending':
        return Icons.fact_check_outlined;
      case 'package':
        return Icons.local_shipping_outlined;
      case 'medication':
        return Icons.medication_outlined;
      case 'rental':
        return Icons.home_work_outlined;
      case 'policy':
        return Icons.shield_outlined;
      case 'mistake':
        return Icons.book_outlined;
      case 'work':
        return Icons.work_outline_rounded;
      case 'handover':
        return Icons.swap_horiz_rounded;
      case 'violation':
        return Icons.gavel_rounded;
      case 'vehicle_restriction':
        return Icons.directions_car_outlined;
      default:
        return Icons.autorenew_rounded;
    }
  }

  Widget _buildEntryTile(ColorScheme cs, _PlannerEntry entry) {
    return ListTile(
      key: ValueKey('life-planner-entry-${entry.id}'),
      leading: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: cs.primaryContainer.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(entry.icon, size: 18, color: cs.onPrimaryContainer),
      ),
      title: Text(
        entry.title,
        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
      ),
      subtitle: Text(
        entry.subtitle,
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
      trailing: Icon(Icons.chevron_right_rounded, size: 20, color: cs.onSurfaceVariant),
      onTap: () => _open(entry.builder(context)),
    );
  }
}
