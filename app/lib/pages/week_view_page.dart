// v1.7 本周视图页面：按偏好周起始日（周一/周日）展示一周 7 天的
// 本人课程、待办、作业、考试、班次与家庭事件；空日折叠为一行「无安排」。
// 支持上一周 / 下一周 / 回本周；随 AppState 变化自动刷新。

import 'package:flutter/material.dart';
import 'homework_page.dart';
import 'family_hub_page.dart';
import 'action_page.dart';
import 'shift_page.dart';
import 'schedule_page.dart';
import 'travel_page.dart';
import '../utils/trip_scope.dart';

import '../services/app_state.dart';
import '../utils/home_prefs.dart';
import '../utils/week_view.dart';
import 'home_preferences_page.dart' show AppStateRegistry, HomePreferencesPage;

class WeekViewPage extends StatefulWidget {
  /// 可空：为空时回退到 [AppStateRegistry.current]（无参构造约定）。
  final AppState? state;

  /// 初始锚点日期（默认今天）；测试可注入固定日期。
  final DateTime? initialDate;

  /// 当前时间来源（默认 DateTime.now）；测试可注入固定时钟。
  final DateTime Function()? now;

  const WeekViewPage({super.key, this.state, this.initialDate, this.now});

  @override
  State<WeekViewPage> createState() => _WeekViewPageState();
}

class _WeekViewPageState extends State<WeekViewPage> {
  AppState? _state;
  late DateTime _anchor;

  DateTime _now() => widget.now?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _state = widget.state ?? AppStateRegistry.current;
    _anchor = widget.initialDate ?? _now();
    _state?.addListener(_onStateChanged);
  }

  @override
  void dispose() {
    _state?.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    setState(() {});
  }

  WeekViewData _buildData() {
    final s = _state;
    final prefs = HomePrefs.fromState(s?.memberSettings);
    final memberId = (s?.currentMember?['id'] ?? '').toString().trim();
    return buildWeekView(
      anchor: _anchor,
      weekStartsOn: prefs.weekStartsOn,
      memberId: memberId,
      courses: s?.courses ?? const <Map<String, dynamic>>[],
      todos: s?.todos ?? const <Map<String, dynamic>>[],
      homework: s?.homework ?? const <Map<String, dynamic>>[],
      exams: s?.exams ?? const <Map<String, dynamic>>[],
      events: s?.events ?? const <Map<String, dynamic>>[],
      shiftTemplates: s?.shiftTemplates ?? const <Map<String, dynamic>>[],
      shiftExceptions: s?.shiftExceptions ?? const <Map<String, dynamic>>[],
      termStartDate: s?.termStartDate ?? '2026-09-07',
    );
  }

  void _moveWeek(int deltaWeeks) {
    setState(() {
      _anchor = shiftWeek(weekStartFor(_anchor, _currentWeekStartsOn()), deltaWeeks);
    });
  }

  int _currentWeekStartsOn() {
    final s = _state;
    return HomePrefs.fromState(s?.memberSettings).weekStartsOn;
  }

  void _goToday() {
    setState(() {
      _anchor = _now();
    });
  }

  Future<void> _openPrefs() async {
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => HomePreferencesPage(state: _state),
      ),
    );
    if (mounted) setState(() {});
  }

  static const List<String> _weekdayNames = <String>[
    '周一',
    '周二',
    '周三',
    '周四',
    '周五',
    '周六',
    '周日',
  ];

  Color _typeColor(WeekItemType type, ColorScheme cs) {
    switch (type) {
      case WeekItemType.course:
        return cs.primary;
      case WeekItemType.shift:
        return cs.tertiary;
      case WeekItemType.exam:
        return cs.error;
      case WeekItemType.homework:
        return cs.secondary;
      case WeekItemType.todo:
        return const Color(0xFF0D9488);
      case WeekItemType.event:
        return const Color(0xFFDB2777);
    }
  }

  IconData _typeIcon(WeekItemType type) {
    switch (type) {
      case WeekItemType.course:
        return Icons.menu_book_outlined;
      case WeekItemType.shift:
        return Icons.work_history_outlined;
      case WeekItemType.exam:
        return Icons.assignment_late_outlined;
      case WeekItemType.homework:
        return Icons.edit_note_outlined;
      case WeekItemType.todo:
        return Icons.check_circle_outline;
      case WeekItemType.event:
        return Icons.event_outlined;
    }
  }

  String _rangeTitle(WeekViewData week) {
    final a = week.weekStart;
    final b = week.weekEnd;
    final head = '${a.year}年${a.month}月${a.day}日';
    final tail = b.year != a.year
        ? '${b.year}年${b.month}月${b.day}日'
        : '${b.month}月${b.day}日';
    return '$head – $tail';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final week = _buildData();
    final today = _now();
    final s = _state;
    final tripsByDay = <String, List<String>>{};
    if (s != null && s.displayMemberId != null) {
      final own = deriveTripScope(
        TripScopeFilter(
          trips: s.trips,
          participants: s.tripParticipants,
          members: s.familyMembers,
          currentMemberId: s.displayMemberId,
          view: kTripScopeMine,
          today: today,
        ),
      );
      for (final t in own.trips) {
        for(final day in week.days){
          if(!homeTripOnDay(t,day.date))continue;
          (tripsByDay[day.dateKey] ??= []).add((t['city_name'] ?? '出行').toString());
        }
      }
    }
    final busy = week.days.where((day) => !day.isEmpty || tripsByDay.containsKey(day.dateKey)).length;
    final count = week.itemCount + tripsByDay.values.fold<int>(0, (sum, rows) => sum + rows.length);
    final todayKey = localDateKey(today);
    final currentWeekStart = weekStartFor(today, week.weekStartsOn);
    final isThisWeek = localDateKey(week.weekStart) == localDateKey(currentWeekStart);

    return Scaffold(
      appBar: AppBar(
        title: const Text('本周视图'),
        actions: [
          if (_state != null)
            TextButton.icon(
              key: const ValueKey('week_view_open_courses'),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(builder: (_) => SchedulePage(state: _state!)),
              ),
              icon: const Icon(Icons.calendar_month_outlined, size: 18),
              label: const Text('课表'),
            ),
          IconButton(
            key: const ValueKey('week_view_prefs'),
            tooltip: '首页与共享偏好',
            icon: const Icon(Icons.tune),
            onPressed: _openPrefs,
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 8),
                child: Column(
                  children: [
                    Row(
                      children: [
                        IconButton(
                          key: const ValueKey('week_view_prev'),
                          tooltip: '上一周',
                          icon: const Icon(Icons.chevron_left),
                          onPressed: () => _moveWeek(-1),
                        ),
                        Expanded(
                          child: Column(
                            children: [
                              Text(
                                _rangeTitle(week),
                                key: const ValueKey('week_view_range'),
                                textAlign: TextAlign.center,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: tt.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${week.weekStartsOn == 7 ? '周日起始' : '周一起始'} · '
                                '$busy 天有安排 · 共 $count 项',
                                key: const ValueKey('week_view_stats'),
                                textAlign: TextAlign.center,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: tt.bodySmall,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('week_view_next'),
                          tooltip: '下一周',
                          icon: const Icon(Icons.chevron_right),
                          onPressed: () => _moveWeek(1),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('week_view_today'),
                          onPressed: _goToday,
                          icon: const Icon(Icons.today_outlined, size: 16),
                          label: const Text('回本周'),
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                        ),
                        if (isThisWeek)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '本周',
                              style: tt.labelSmall?.copyWith(
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                          ),
                        if (_state == null)
                          Text(
                            '未加载成员信息，仅显示公共数据',
                            style: tt.labelSmall?.copyWith(color: cs.outline),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              key: const ValueKey('week_view_list'),
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              itemCount: week.days.length,
              itemBuilder: (context, index) {
                final day = week.days[index];
                final isToday = localDateKey(day.date) == todayKey;
                return _buildDayCard(
                  context,
                  day,
                  trips: tripsByDay[day.dateKey] ?? const [],
                  isToday: isToday,
                  typeColor: _typeColor,
                  typeIcon: _typeIcon,
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDayCard(
    BuildContext context,
    WeekDay day, {
    required List<String> trips,
    required bool isToday,
    required Color Function(WeekItemType, ColorScheme) typeColor,
    required IconData Function(WeekItemType) typeIcon,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final weekdayLabel = _weekdayNames[day.date.weekday - 1];
    final key = day.dateKey;

    final header = Row(
      children: [
        Text(
          '${day.date.month}月${day.date.day}日',
          style: tt.titleSmall?.copyWith(
            fontWeight: FontWeight.w700,
            color: isToday ? cs.primary : null,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          weekdayLabel,
          style: tt.bodySmall?.copyWith(
            color: isToday ? cs.primary : cs.outline,
            fontWeight: isToday ? FontWeight.w700 : null,
          ),
        ),
        if (isToday) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              color: cs.primary,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '今天',
              style: tt.labelSmall?.copyWith(color: cs.onPrimary),
            ),
          ),
        ],
        const Spacer(),
        if (day.isEmpty && trips.isEmpty)
          Text(
            '无安排',
            key: ValueKey('week_day_empty_$key'),
            style: tt.bodySmall?.copyWith(color: cs.outline),
          )
        else
          Text(
            '${day.items.length + trips.length} 项',
            style: tt.labelSmall?.copyWith(color: cs.outline),
          ),
      ],
    );

    return Card(
      key: ValueKey('week_day_$key'),
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: isToday
            ? BorderSide(color: cs.primary.withValues(alpha: 0.55), width: 1)
            : BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(10, day.isEmpty ? 8 : 10, 10, day.isEmpty ? 8 : 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header,
            for (final city in trips)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.route_outlined, color: cs.primary),
                title: Text('行程 · $city'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(builder: (_) => TravelPage(state: _state!)),
                ),
              ),
            if (day.items.isNotEmpty) ...[
              const SizedBox(height: 6),
              for (final item in day.items)
                _buildItemRow(context, item, typeColor: typeColor, typeIcon: typeIcon),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildItemRow(
    BuildContext context,
    WeekItem item, {
    required Color Function(WeekItemType, ColorScheme) typeColor,
    required IconData Function(WeekItemType) typeIcon,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final color = typeColor(item.type, cs);
    final state=_state;
    return InkWell(onTap:state==null?null:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>switch(item.type){
      WeekItemType.course || WeekItemType.exam => SchedulePage(state:state),
      WeekItemType.shift=>ShiftPage(state:state),
      WeekItemType.todo=>ActionPage(state:state),
      WeekItemType.event=>FamilyHubPage(state:state,initialTab:2),
      WeekItemType.homework=>HomeworkPage(state:state),
    })),child:Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 时间列：跨日班次标签允许折成两行，不截断关键信息。
          SizedBox(
            width: 78,
            child: item.timeLabel.isEmpty
                ? const SizedBox.shrink()
                : Text(
                    item.timeLabel,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(
                      color: item.hasTime ? cs.onSurface : cs.outline,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
          ),
          const SizedBox(width: 4),
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(typeIcon(item.type), size: 16, color: color),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (item.subtitle.isNotEmpty)
                  Text(
                    item.subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodySmall?.copyWith(color: cs.outline),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              item.typeLabel,
              style: tt.labelSmall?.copyWith(
                color: color,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    ));
  }
}
