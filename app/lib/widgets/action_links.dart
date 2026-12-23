import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../pages/week_view_page.dart';
import '../pages/focus_page.dart';
import '../pages/handoffs_page.dart';
import '../pages/health_page.dart';
import '../pages/cash_calendar_page.dart';
import '../pages/life_planner/trip_import_page.dart';
import '../pages/tools/image_extract_page.dart';
import '../pages/global_search_page.dart';
import '../utils/week_view.dart';
import '../utils/trip_scope.dart';

typedef ActionLink = (IconData, String, VoidCallback);

class ActionLinks extends StatelessWidget {
  const ActionLinks(this.links, {super.key});
  final List<ActionLink> links;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Material(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final l in links)
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: l.$3,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 10,
                      horizontal: 2,
                    ),
                    child: Column(
                      children: [
                        Icon(l.$1, color: cs.primary, size: 21),
                        const SizedBox(height: 5),
                        Text(
                          l.$2,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

void _open(BuildContext context, Widget page) =>
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));

class DayLinks extends StatelessWidget {
  const DayLinks(
    this.state,
    this.date, {
    super.key,
    required this.todoDone,
    required this.todoOpen,
    required this.openInbox,
  });
  final AppState state;
  final DateTime date;
  final int todoDone, todoOpen;
  final VoidCallback openInbox;
  @override
  Widget build(BuildContext context) {
    final s = state;
    final cs = Theme.of(context).colorScheme;
    final events = buildWeekView(
      anchor: date,
      weekStartsOn: 1,
      memberId: s.displayMemberId ?? '',
      courses: s.courses,
      todos: const [],
      homework: s.homework,
      exams: s.exams,
      events: s.events,
      shiftTemplates: s.shiftTemplates,
      shiftExceptions: s.shiftExceptions,
      termStartDate: s.termStartDate,
    ).days[date.weekday - 1].items;
    final trips = s.displayMemberId == null
        ? <Map<String, dynamic>>[]
        : deriveTripScope(
            TripScopeFilter(
              trips: s.trips,
              participants: s.tripParticipants,
              members: s.familyMembers,
              currentMemberId: s.displayMemberId,
              view: kTripScopeMine,
              today: DateTime.now(),
            ),
          ).trips.where((t) => homeTripOnDay(t, date)).toList();
    void week() => _open(context, WeekViewPage(state: s, initialDate: date));
    final inbox = s.inbox
        .where((i) => (i['processed_at'] ?? '').toString().isEmpty)
        .length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ActionLinks([
          (Icons.calendar_month_outlined, '本周日程', week),
          (Icons.timelapse, '专注计时', () => _open(context, FocusPage(state: s))),
          (
            Icons.handshake_outlined,
            '家庭交接',
            () => _open(context, HandoffsPage(state: s)),
          ),
          (Icons.inbox_outlined, inbox > 0 ? '待整理 $inbox' : '随手收集', openInbox),
        ]),
        Material(
          color: cs.primaryContainer.withValues(alpha: .42),
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: week,
            child: Padding(
              padding: const EdgeInsets.all(15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          events.isEmpty&&trips.isEmpty?'${date.month} 月 ${date.day} 日 · 查看本周':'${date.month} 月 ${date.day} 日 · 日程 ${events.length + trips.length}',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      const Icon(Icons.chevron_right, size: 18),
                    ],
                  ),
                  for (final t in trips.take(1))
                    Text("行程 · ${t['city_name'] ?? '出行'}"),
                  for (final e in events.take(2))
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '${e.timeLabel}  ${e.title}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  if (todoDone + todoOpen > 0) ...[
                    const SizedBox(height: 10),
                    LinearProgressIndicator(
                      value: todoDone / (todoDone + todoOpen),
                      borderRadius: BorderRadius.circular(8),
                      backgroundColor: cs.surface,
                      minHeight: 5,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '当前待办 · 完成 $todoDone / ${todoDone + todoOpen}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ] else if (events.isEmpty && trips.isEmpty)
                    const Text('查看这周的课程、排班与行程'),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class GoalLinks extends StatelessWidget {
  const GoalLinks(this.state, this.create, {super.key});
  final AppState state;
  final ValueChanged<String> create;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final goals = state.goals;
    final done = goals.where((g) {
      final target = (g['target_value'] as num?) ?? 0;
      return target > 0 && ((g['current_value'] as num?) ?? 0) >= target;
    }).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: LinearGradient(
              colors: [cs.primaryContainer, cs.secondaryContainer],
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      goals.isEmpty ? '设定第一个目标' : '${goals.length - done} 个进行中',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        color: cs.onPrimaryContainer,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      goals.isEmpty
                          ? '选一个方向，填写数值后保存'
                          : '已达成 $done 个 · 共 ${goals.length} 个',
                      style: TextStyle(color: cs.onPrimaryContainer),
                    ),
                  ],
                ),
              ),
              Icon(Icons.flag_outlined, size: 42, color: cs.primary),
            ],
          ),
        ),
        ActionLinks([
          (
            Icons.timelapse,
            '专注计时',
            () => _open(context, FocusPage(state: state)),
          ),
          (
            Icons.health_and_safety_outlined,
            '健康记录',
            () => _open(context, HealthPage(state: state)),
          ),
          (
            Icons.account_balance_wallet_outlined,
            '资金日历',
            () => _open(context, CashCalendarPage(state: state)),
          ),
          (
            Icons.date_range,
            '周计划',
            () => _open(context, WeekViewPage(state: state)),
          ),
        ]),
        if (goals.isEmpty) ...[
          const SizedBox(height: 10),
          Text('从模板开始', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          Material(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(18),
            child: Column(
              children: [
                for (final row in const [
                  (
                    Icons.checklist_rounded,
                    '完成 10 件事',
                    '按关联待办的完成数统计',
                    'milestone',
                  ),
                  (
                    Icons.savings_outlined,
                    '攒下 1,000 元',
                    '按个人已确认的净收支统计',
                    'finance',
                  ),
                  (
                    Icons.bedtime_outlined,
                    '睡够 7 小时',
                    '近 30 天，争取达标 20 天',
                    'sleep',
                  ),
                  (
                    Icons.phone_android,
                    '每日屏幕不超 4 小时',
                    '近 30 天，争取达标 15 天',
                    'screen',
                  ),
                ])
                  ListTile(
                    leading: Icon(row.$1, color: cs.primary),
                    title: Text(row.$2),
                    subtitle: Text(row.$3),
                    trailing: const Icon(Icons.add_circle_outline),
                    onTap: () => create(row.$4),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class InboxLinks extends StatelessWidget {
  const InboxLinks(this.state, this.capture, {super.key});
  final AppState state;
  final VoidCallback capture;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: ActionLinks([
        (Icons.edit_note, '随手记', capture),
        (
          Icons.document_scanner_outlined,
          '图片取字',
          () => _open(context, const ImageExtractPage()),
        ),
        (
          Icons.confirmation_number_outlined,
          '导入行程',
          () => _open(context, TripImportPage(state: state)),
        ),
        (
          Icons.manage_search,
          '全局搜索',
          () => _open(context, GlobalSearchPage(state: state)),
        ),
      ]),
    );
  }
}
