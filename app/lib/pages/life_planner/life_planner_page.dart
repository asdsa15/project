// v2.0 生活规划中心页（方案 §4.5 / P3-3）。
//
// 顶部「需要留意」一行式提醒（buildProactiveHints 汇总 state 的 budgets/transactions/
// packages/certificates/medications/subscriptions + service 的 rental/insurance policies
// + pending 计数）；下方分组入口直达各二级页。新功能一律不进首页卡片。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../services/population_store.dart';
import '../../utils/proactive_hints.dart';
import '../assets_depreciation_page.dart';
import '../medication_page.dart';
import '../personal_extras_page.dart';
import '../reconcile_page.dart';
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
  bool _hintsExpanded = false;
  final Set<String> _collapsedSections = <String>{'出行'};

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

  /// 为「需要留意」提醒映射真实目标页；无可靠目标返回 null（只读说明，不画假按钮）。
  VoidCallback? _hintAction(ProactiveHint h) {
    final s = widget.state;
    switch (h.kind) {
      case 'pending':
        return () => _open(ReconcilePage(state: s));
      case 'package':
        return () => _open(PersonalExtrasPage(state: s, initialTab: 2));
      case 'subscription':
        return () => _open(SubscriptionsPage(state: s, store: _pop));
      case 'budget':
        return () => _open(BudgetPeriodPage(state: s));
      case 'rental':
        return () => _open(RentalContractsPage(state: s, service: _svc, store: _pop));
      case 'policy':
        return () => _open(InsurancePoliciesPage(state: s, service: _svc, store: _pop));
      case 'mistake':
        return () => _open(MistakeBookPage(state: s, store: _pop));
      case 'work':
        return () => _open(WorkRemindersPage(state: s, store: _pop));
      case 'handover':
        return () => _open(HandoverNotesPage(state: s, store: _pop));
      case 'violation':
      case 'vehicle_restriction':
        return () => _open(VehiclesPage(state: s, service: _svc, store: _pop));
      case 'medication':
        return () => _open(MedicationPage(state: s));
      case 'certificate':
        return () => _open(AssetsDepreciationPage(state: s));
      default:
        return null;
    }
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
          final visibleHints = _hintsExpanded ? hints : hints.take(3).toList(growable: false);
          final hiddenHintCount = hints.length - visibleHints.length;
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
                      if (hints.isEmpty && hasLoadError)
                        Row(
                          key: const ValueKey('life-planner-hints-load-error'),
                          children: [
                            Expanded(
                              child: Text(
                                '部分数据未更新，暂无法确认提醒',
                                style: TextStyle(fontSize: 12.5, color: cs.error),
                              ),
                            ),
                            TextButton(
                              onPressed: _refreshing ? null : _refresh,
                              child: const Text('重试'),
                            ),
                          ],
                        )
                      else if (hints.isEmpty)
                        Text(
                          '暂无需要留意的事项',
                          key: const ValueKey('life-planner-hints-empty'),
                          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                        )
                      else ...[
                        for (final h in visibleHints)
                          PlannerAlertRow(
                            key: ValueKey('life-planner-hint-${h.id}'),
                            icon: _hintIcon(h.kind),
                            color: h.priority >= 90 ? cs.error : cs.primary,
                            text: h.text,
                            onTap: _hintAction(h),
                          ),
                        if (hints.length > 3)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton(
                              key: const ValueKey('life-planner-hints-toggle'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 4),
                              ),
                              onPressed: () => setState(() => _hintsExpanded = !_hintsExpanded),
                              child: Text(_hintsExpanded ? '收起多余提醒' : '展开其余 $hiddenHintCount 条'),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              if (hasLoadError && hints.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: PlannerNote(
                    '部分生活规划数据未更新（已展示本地缓存，稍后可点右上角刷新）',
                    icon: Icons.wifi_off_rounded,
                  ),
                ),
              const SizedBox(height: 6),
              for (final section in _sections()) ...[
                InkWell(
                  key: ValueKey('life-planner-section-toggle-${section.title}'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() {
                    if (_collapsedSections.contains(section.title)) {
                      _collapsedSections.remove(section.title);
                    } else {
                      _collapsedSections.add(section.title);
                    }
                  }),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            section.title,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Icon(
                          _collapsedSections.contains(section.title)
                              ? Icons.expand_more_rounded
                              : Icons.expand_less_rounded,
                          size: 18,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
                if (!_collapsedSections.contains(section.title))
                  LayoutBuilder(builder: (ctx, c) {
                    final columns = MediaQuery.textScalerOf(context).scale(12) > 15
                        ? 2
                        : c.maxWidth >= 420
                            ? 4
                            : 3;
                    return Card(
                      child: Wrap(
                        runSpacing: 4,
                        children: [
                          for (final entry in section.entries)
                            SizedBox(
                              width: (c.maxWidth - 10) / columns,
                              child: _buildEntryTile(cs, entry),
                            ),
                        ],
                      ),
                    );
                  }),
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
    return Tooltip(message:entry.subtitle,child:InkWell(
      key:ValueKey('life-planner-entry-${entry.id}'),onTap:()=>_open(entry.builder(context)),
      child:Padding(padding:const EdgeInsets.symmetric(horizontal:4,vertical:10),child:Column(children:[
        Icon(entry.icon,color:cs.primary,size:22),const SizedBox(height:6),Text(entry.title,textAlign:TextAlign.center,style:const TextStyle(fontWeight:FontWeight.w600,fontSize:13))
      ]))));

  }
}
