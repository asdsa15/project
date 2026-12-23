// 班次排班页（LifeOS v1.7 §7.2 / 契约 §4.7）。
//
// 无参可构造：`ShiftPage()`；优先使用显式传入的 [AppState]，否则回退到
// [AppState.activeInstance]。页面包含：今日班次卡、周/月视图切换、模板管理
// （新建/编辑/删除）、某天详情与例外（取消 / 调整时间 / 换班备注）增删改。
// 排班展开与月历格全部来自纯逻辑 `utils/shift_schedule.dart`，只展示当前
// 查看区间，不生成持久班次记录。

import 'dart:async';

import 'package:flutter/material.dart';
import 'reimbursements_page.dart';
import 'package:uuid/uuid.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/shift_schedule.dart';
import '../widgets/common/common.dart';

List<Map<String, dynamic>> _myTemplatesOf(AppState state) {
  final myId = state.currentMember?['id']?.toString() ?? '';
  if (myId.isEmpty) return state.shiftTemplates;
  return state.shiftTemplates.where((t) {
    final owner = (t['owner_id'] ?? '').toString();
    return owner.isEmpty || owner == myId;
  }).toList();
}

List<Map<String, dynamic>> _myExceptionsOf(
  AppState state,
  List<Map<String, dynamic>> templates,
) {
  final ids = <String>{
    for (final t in templates) (t['id'] ?? '').toString(),
  };
  return state.shiftExceptions
      .where((e) => ids.contains((e['template_id'] ?? '').toString()))
      .toList();
}

Color _shiftColorOf(ColorScheme cs, String? raw) {
  final v = parseShiftColorValue(raw);
  return v == null ? cs.primary : Color(v);
}

Color _onShiftColor(Color color) =>
    ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;

String _hmOf(TimeOfDay t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class ShiftPage extends StatefulWidget {
  /// 可选注入；不传时使用 [AppState.activeInstance]。
  final AppState? state;

  const ShiftPage({super.key, this.state});

  @override
  State<ShiftPage> createState() => _ShiftPageState();
}

class _ShiftPageState extends State<ShiftPage> {
  late AppState _state;
  AppState? _ownedState;

  /// 'week' 或 'month'。
  String _mode = 'week';
  late DateTime _anchor;

  @override
  void initState() {
    super.initState();
    _anchor = DateTime.now();
    final provided = widget.state ?? AppState.activeInstance;
    if (provided != null) {
      _state = provided;
    } else {
      final owned = AppState();
      _ownedState = owned;
      _state = owned;
      unawaited(owned.init());
    }
  }

  @override
  void didUpdateWidget(covariant ShiftPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.state ?? AppState.activeInstance;
    if (next != null && !identical(next, _state) && _ownedState == null) {
      _state = next;
    }
  }

  @override
  void dispose() {
    final owned = _ownedState;
    if (owned != null) {
      if (identical(AppState.activeInstance, owned)) {
        AppState.activeInstance = null;
      }
      owned.dispose();
    }
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
  }

  void _setMode(String mode) {
    if (mode == _mode) return;
    setState(() {
      _mode = mode;
      if (mode == 'month') {
        _anchor = DateTime(_anchor.year, _anchor.month, 1);
      } else {
        final now = DateTime.now();
        if (_anchor.year != now.year || _anchor.month != now.month) {
          _anchor = now;
        }
      }
    });
  }

  void _step(int dir) {
    setState(() {
      if (_mode == 'week') {
        _anchor = DateTime(_anchor.year, _anchor.month, _anchor.day + 7 * dir);
      } else {
        _anchor = DateTime(_anchor.year, _anchor.month + dir, 1);
      }
    });
  }

  void _goToday() {
    setState(() {
      final now = DateTime.now();
      _anchor = _mode == 'month' ? DateTime(now.year, now.month, 1) : now;
    });
  }

  String _rangeTitle(List<ShiftWeekDay> weekDays) {
    if (_mode == 'month') return '${_anchor.year}年${_anchor.month}月';
    final a = weekDays.first.date;
    final b = weekDays.last.date;
    if (a.year == b.year) {
      return '${a.year}年${a.month}月${a.day}日 – ${b.month}月${b.day}日';
    }
    return '${a.year}年${a.month}月${a.day}日 – ${b.year}年${b.month}月${b.day}日';
  }

  Future<void> _openTemplateForm({Map<String, dynamic>? existing}) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _TemplateFormSheet(state: _state, existing: existing),
    );
    if (saved == true) _snack(existing == null ? '已新建班次模板' : '已保存模板');
  }

  Future<void> _deleteTemplate(Map<String, dynamic> row) async {
    final id = (row['id'] ?? '').toString();
    final name = (row['name'] ?? '').toString().trim();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除班次模板'),
        content: Text('确定删除「${name.isEmpty ? '未命名班次' : name}」吗？由它生成的班次与相关例外将不再显示。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('shift-confirm-delete-template'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final related = _state.shiftExceptions
        .where((e) => (e['template_id'] ?? '').toString() == id)
        .map((e) => (e['id'] ?? '').toString())
        .where((eid) => eid.isNotEmpty)
        .toList();
    for (final exId in related) {
      await _state.deleteItem('shift-exceptions', exId);
    }
    await _state.deleteItem('shift-templates', id);
    _snack('已删除班次模板');
  }

  Future<void> _showDayDetail(DateTime date) async {
    final result = await showModalBottomSheet<_DayDetailResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _DayDetailSheet(state: _state, date: date),
    );
    if (!mounted || result == null) return;
    if (result.add) {
      await _openExceptionForm(initialDate: date);
    } else if (result.edit != null) {
      await _openExceptionForm(initialDate: date, existing: result.edit);
    }
  }

  Future<void> _openExceptionForm({
    required DateTime initialDate,
    Map<String, dynamic>? existing,
  }) async {
    final templates = _myTemplatesOf(_state);
    if (templates.isEmpty) {
      _snack('请先新建班次模板，再添加例外');
      return;
    }
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ExceptionFormSheet(
        state: _state,
        templates: templates,
        initialDate: initialDate,
        existing: existing,
      ),
    );
    if (saved == true) _snack(existing == null ? '已添加例外' : '已保存例外');
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _state,
      builder: (context, _) {
        final now = DateTime.now();
        final cs = Theme.of(context).colorScheme;
        final templates = _myTemplatesOf(_state);
        final exceptions = _myExceptionsOf(_state, templates);
        final info = buildShiftTodayInfo(
          templates: templates,
          exceptions: exceptions,
          now: now,
        );
        final weekDays = _mode == 'week'
            ? buildShiftWeekDays(
                anchor: _anchor,
                templates: templates,
                exceptions: exceptions,
                today: now,
              )
            : const <ShiftWeekDay>[];
        final monthCells = _mode == 'month'
            ? buildShiftMonthGrid(
                year: _anchor.year,
                month: _anchor.month,
                templates: templates,
                exceptions: exceptions,
                today: now,
              )
            : const <ShiftCalendarDay>[];

        return Scaffold(
          key: const ValueKey('shift-page'),
          appBar: AppBar(title: const Text('班次排班'),actions:[IconButton(tooltip:'报销',icon:const Icon(Icons.receipt_long,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>ReimbursementsPage(state:_state)))),]),
          floatingActionButton: FloatingActionButton.extended(
            key: const ValueKey('shift-fab'),
            onPressed: () => _openTemplateForm(),
            icon: const Icon(Icons.add),
            label: const Text('新建模板'),
          ),
          body: SafeArea(
            top: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                kGapPage + 4,
                kGapItem,
                kGapPage + 4,
                104,
              ),
              children: [
                _buildTodayCard(context, cs, info, templates),
                const SizedBox(height: kGapItem),
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment<String>(
                              value: 'week',
                              icon: Icon(Icons.view_week_outlined, size: 16),
                              label: Text('周视图'),
                            ),
                            ButtonSegment<String>(
                              value: 'month',
                              icon: Icon(Icons.calendar_month_outlined, size: 16),
                              label: Text('月视图'),
                            ),
                          ],
                          selected: {_mode},
                          showSelectedIcon: false,
                          style: const ButtonStyle(
                            visualDensity: VisualDensity.compact,
                          ),
                          onSelectionChanged: (s) {
                            if (s.isNotEmpty) _setMode(s.first);
                          },
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    TextButton(
                      key: const ValueKey('shift-today-btn'),
                      onPressed: _goToday,
                      child: const Text('今天'),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    IconButton(
                      key: const ValueKey('shift-prev'),
                      tooltip: _mode == 'week' ? '上一周' : '上个月',
                      onPressed: () => _step(-1),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Expanded(
                      child: Text(
                        _rangeTitle(weekDays),
                        key: const ValueKey('shift-range-title'),
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('shift-next'),
                      tooltip: _mode == 'week' ? '下一周' : '下个月',
                      onPressed: () => _step(1),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (_mode == 'week')
                  _buildWeekView(cs, weekDays)
                else
                  _buildMonthView(cs, monthCells),
                const SizedBox(height: kGapPage),
                AppSectionTitle(
                  '我的模板',
                  trailing: TextButton.icon(
                    key: const ValueKey('shift-new-template'),
                    onPressed: () => _openTemplateForm(),
                    icon: const Icon(Icons.add, size: 16),
                    label: const Text('新建模板'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ),
                if (templates.isEmpty)
                  AppCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: kGapCard,
                      vertical: 20,
                    ),
                    child: AppEmptyState(
                      key: const ValueKey('shift-templates-empty'),
                      icon: Icons.event_repeat_outlined,
                      title: '还没有班次模板',
                      message: '创建重复班次模板，自动生成每周排班；临时变动再用例外调整。',
                      actionLabel: '新建模板',
                      onAction: () => _openTemplateForm(),
                    ),
                  )
                else
                  for (final row in templates)
                    _buildTemplateCard(cs, row),
              ],
            ),
          ),
        );
      },
    );
  }

  // -------------------------------------------------------------------------
  // 今日班次卡
  // -------------------------------------------------------------------------

  Widget _buildTodayCard(
    BuildContext context,
    ColorScheme cs,
    ShiftTodayInfo info,
    List<Map<String, dynamic>> templates,
  ) {
    final dateText = '${info.date.month}月${info.date.day}日 '
        '${shiftWeekdayLabel(info.date.weekday)}';
    return AppCard(
      key: const ValueKey('shift-today-card'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.today_outlined, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '今日班次 · $dateText',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _pill(cs, info.statusLabel, active: info.hasOngoing),
            ],
          ),
          const SizedBox(height: 8),
          if (info.todayShifts.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                '今日无班，暂无排班。',
                key: const ValueKey('shift-today-empty'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            )
          else
            for (final s in info.todayShifts)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 4,
                      height: 34,
                      decoration: BoxDecoration(
                        color: _shiftColorOf(cs, s.color),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  s.name.isEmpty ? '未命名班次' : s.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface,
                                  ),
                                ),
                              ),
                              if (s.crossDay)
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: _pill(cs, '跨日'),
                                ),
                              if (identical(s, info.ongoing))
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: _pill(cs, '进行中', active: true),
                                ),
                              if (s.isAdjusted)
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: _pill(cs, s.isSwap ? '换班' : '已调整'),
                                ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${s.timeLabel}${s.note.isNotEmpty ? ' · ${s.note}' : ''}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          if (info.next != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.skip_next_outlined,
                    size: 14,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '下一班：${_nextShiftLabel(info.next!, info.date)}',
                      key: const ValueKey('shift-next-label'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else if (info.todayShifts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '下一班：暂无后续排班',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
          if (templates.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '还没有班次模板，点击右下角「新建模板」开始排班。',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }

  String _nextShiftLabel(ShiftOccurrence occ, DateTime today) {
    final d = occ.start;
    final diff = DateTime.utc(d.year, d.month, d.day)
        .difference(DateTime.utc(today.year, today.month, today.day))
        .inDays;
    final String dayText;
    if (diff == 0) {
      dayText = '今天';
    } else if (diff == 1) {
      dayText = '明天';
    } else {
      dayText = '${d.month}月${d.day}日 ${shiftWeekdayLabel(d.weekday)}';
    }
    return '$dayText ${occ.name} ${occ.timeLabel}';
  }

  // -------------------------------------------------------------------------
  // 周视图 / 月视图
  // -------------------------------------------------------------------------

  Widget _buildWeekView(ColorScheme cs, List<ShiftWeekDay> days) {
    return Column(
      children: [
        for (final d in days)
          Padding(
            padding: const EdgeInsets.only(bottom: kGapItem),
            child: AppCard(
              key: ValueKey('shift-day-${d.ymd}'),
              margin: EdgeInsets.zero,
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
              onTap: () => _showDayDetail(d.date),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 46,
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    decoration: BoxDecoration(
                      color: d.isToday
                          ? cs.primaryContainer
                          : cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      children: [
                        Text(
                          d.weekdayLabel,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: d.isToday
                                ? cs.onPrimaryContainer
                                : cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${d.date.month}/${d.date.day}',
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: d.isToday
                                ? cs.onPrimaryContainer
                                : cs.onSurface,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: d.shifts.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Text(
                              '无班',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final s in d.shifts)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: _ShiftBlock(occurrence: s),
                                ),
                            ],
                          ),
                  ),
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMonthView(
    ColorScheme cs,
    List<ShiftCalendarDay> cells,
  ) {
    return AppCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.fromLTRB(6, 8, 6, 8),
      child: Column(
        children: [
          Row(
            children: [
              for (var i = 0; i < 7; i++)
                Expanded(
                  child: Center(
                    child: Text(
                      kShiftWeekdayLabels[i],
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: i >= 5 ? cs.primary : cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            itemCount: cells.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 7,
              childAspectRatio: 0.56,
              crossAxisSpacing: 2,
              mainAxisSpacing: 2,
            ),
            itemBuilder: (context, index) => MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.15,
              child: _buildMonthCell(cs, cells[index]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMonthCell(
    ColorScheme cs,
    ShiftCalendarDay d,
  ) {
    final Color bg;
    if (d.isToday) {
      bg = cs.primaryContainer;
    } else if (d.inMonth) {
      bg = cs.surfaceContainerLow;
    } else {
      bg = cs.surfaceContainerHighest.withValues(alpha: 0.45);
    }
    final fg = d.isToday
        ? cs.onPrimaryContainer
        : (d.inMonth
            ? cs.onSurface
            : cs.onSurfaceVariant.withValues(alpha: 0.7));
    final shown = d.shifts.take(2).toList(growable: false);
    return InkWell(
      key: ValueKey('shift-cell-${d.ymd}'),
      onTap: () => _showDayDetail(d.date),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(2, 3, 2, 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(8),
          border: d.isToday ? Border.all(color: cs.primary, width: 1.2) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${d.day}',
              textAlign: TextAlign.center,
              maxLines: 1,
              style: TextStyle(
                fontSize: 11,
                height: 1.1,
                fontWeight: d.isToday ? FontWeight.w700 : FontWeight.w500,
                color: fg,
              ),
            ),
            const SizedBox(height: 2),
            for (final s in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                  decoration: BoxDecoration(
                    color: _shiftColorOf(cs, s.color)
                        .withValues(alpha: d.inMonth ? 0.94 : 0.45),
                    borderRadius: BorderRadius.circular(3),
                  ),
                  child: Text(
                    _shortShiftName(s.name),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 9,
                      height: 1.15,
                      fontWeight: FontWeight.w600,
                      color: _onShiftColor(_shiftColorOf(cs, s.color)),
                    ),
                  ),
                ),
              ),
            if (d.shifts.length > 2)
              Text(
                '+${d.shifts.length - 2}',
                textAlign: TextAlign.center,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 8,
                  height: 1.1,
                  color: cs.onSurfaceVariant,
                ),
              ),
            const Spacer(),
            if (d.shifts.isNotEmpty && d.inMonth)
              Center(
                child: Container(
                  width: 4,
                  height: 4,
                  decoration: BoxDecoration(
                    color: _shiftColorOf(cs, d.shifts.first.color),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _shortShiftName(String name) {
    final s = name.trim();
    if (s.isEmpty) return '班';
    return s.length <= 3 ? s : s.substring(0, 3);
  }

  // -------------------------------------------------------------------------
  // 模板卡片
  // -------------------------------------------------------------------------

  Widget _buildTemplateCard(
    ColorScheme cs,
    Map<String, dynamic> row,
  ) {
    final t = ShiftTemplate.fromRow(row);
    final id = t.id;
    final color = _shiftColorOf(cs, t.color);
    return AppCard(
      key: ValueKey('shift-template-card-$id'),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 4),
      onTap: () => _openTemplateForm(existing: row),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          t.name.isEmpty ? '未命名班次' : t.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                        ),
                        if (t.crossDay) _pill(cs, '跨日班次'),
                        if (!t.isActive) _pill(cs, '已停用'),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      t.timeLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '每 ${t.cycleDays} 天重复 · 从 ${t.startDate ?? '未设置起始日'} 起',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if (t.notes.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          t.notes.trim(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                key: ValueKey('shift-template-edit-$id'),
                onPressed: () => _openTemplateForm(existing: row),
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('编辑'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle:
                      const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              TextButton.icon(
                key: ValueKey('shift-template-delete-$id'),
                onPressed: () => _deleteTemplate(row),
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('删除'),
                style: TextButton.styleFrom(
                  foregroundColor: cs.error,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle:
                      const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 小标签
// ---------------------------------------------------------------------------

Widget _pill(ColorScheme cs, String text, {bool active = false}) {
  final bg = active ? cs.primaryContainer : cs.surfaceContainerHighest;
  final fg = active ? cs.onPrimaryContainer : cs.onSurfaceVariant;
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(
      text,
      maxLines: 1,
      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: fg),
    ),
  );
}

/// 周视图 / 日详情里的班次色块。
class _ShiftBlock extends StatelessWidget {
  const _ShiftBlock({required this.occurrence});

  final ShiftOccurrence occurrence;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = _shiftColorOf(cs, occurrence.color);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  occurrence.name.isEmpty ? '未命名班次' : occurrence.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ),
              if (occurrence.isAdjusted)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: _pill(
                    cs,
                    occurrence.isSwap ? '换班' : '调整时间',
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '${occurrence.timeLabel}${occurrence.date.isNotEmpty ? ' · 归属 ${occurrence.date}' : ''}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          if (occurrence.note.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '备注：${occurrence.note.trim()}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 某天详情弹层
// ---------------------------------------------------------------------------

class _DayDetailResult {
  const _DayDetailResult.add()
      : add = true,
        edit = null;
  const _DayDetailResult.edit(this.edit) : add = false;

  final bool add;
  final Map<String, dynamic>? edit;
}

class _DayDetailSheet extends StatelessWidget {
  const _DayDetailSheet({required this.state, required this.date});

  final AppState state;
  final DateTime date;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final templates = _myTemplatesOf(state);
        final exceptions = _myExceptionsOf(state, templates);
        final dayExceptions = shiftExceptionsOnDay(exceptions, date);
        final occs = expandShifts(
          templates: templates,
          exceptions: exceptions,
          from: date,
          to: date,
          includeCarryIn: true,
        );
        final shifts = shiftsOnDay(occs, date);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            16 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.85,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${date.year}年${date.month}月${date.day}日 '
                          '${shiftWeekdayLabel(date.weekday)}',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('shift-day-close'),
                        tooltip: '关闭',
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (shifts.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        '当天没有班次',
                        key: const ValueKey('shift-day-empty'),
                        style: TextStyle(
                          fontSize: 13,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    for (final s in shifts)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _ShiftBlock(occurrence: s),
                      ),
                  if (dayExceptions.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      '当天例外（${dayExceptions.length}）',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    for (final ex in dayExceptions)
                      _ExceptionRow(state: state, exception: ex),
                  ],
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    key: const ValueKey('shift-add-exception'),
                    onPressed: templates.isEmpty
                        ? null
                        : () => Navigator.of(context)
                            .pop(const _DayDetailResult.add()),
                    icon: const Icon(Icons.add_alert_outlined),
                    label: const Text('添加例外'),
                  ),
                  if (templates.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '请先新建班次模板，再添加例外。',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ExceptionRow extends StatelessWidget {
  const _ExceptionRow({required this.state, required this.exception});

  final AppState state;
  final Map<String, dynamic> exception;

  Future<void> _delete(BuildContext context) async {
    final ex = ShiftException.fromRow(exception);
    final id = ex.id;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除例外'),
        content: Text(
          '确定删除 ${ex.date} 的「${ex.kindLabel}」例外吗？删除后该日恢复按模板排班。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('shift-confirm-delete-exception'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await state.deleteItem('shift-exceptions', id);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ex = ShiftException.fromRow(exception);
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _pill(cs, ex.kindLabel),
                    if (ex.hasOverrideTimes)
                      Text(
                        '${ex.overrideStart} – ${ex.overrideEnd}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurface,
                        ),
                      ),
                  ],
                ),
                if (ex.note.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      ex.note.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          TextButton(
            key: ValueKey('shift-exception-edit-${ex.id}'),
            onPressed: () => Navigator.of(context)
                .pop(_DayDetailResult.edit(exception)),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('编辑'),
          ),
          TextButton(
            key: ValueKey('shift-exception-delete-${ex.id}'),
            onPressed: () => _delete(context),
            style: TextButton.styleFrom(
              foregroundColor: cs.error,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 模板新建 / 编辑弹层
// ---------------------------------------------------------------------------

class _TemplateFormSheet extends StatefulWidget {
  const _TemplateFormSheet({required this.state, this.existing});

  final AppState state;
  final Map<String, dynamic>? existing;

  @override
  State<_TemplateFormSheet> createState() => _TemplateFormSheetState();
}

class _TemplateFormSheetState extends State<_TemplateFormSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _cycleCtrl;
  late final TextEditingController _notesCtrl;
  late TimeOfDay _start;
  late TimeOfDay _end;
  late String _startDate;
  late String _color;
  late bool _enabled;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final row = widget.existing;
    _nameCtrl = TextEditingController(text: (row?['name'] ?? '').toString());
    final rawCycle = int.tryParse((row?['cycle_days'] ?? '7').toString().trim());
    final cycle = (rawCycle == null || rawCycle < 1 || rawCycle > 31)
        ? 7
        : rawCycle;
    _cycleCtrl = TextEditingController(text: '$cycle');
    _notesCtrl = TextEditingController(text: (row?['notes'] ?? '').toString());
    final startMin = parseShiftHm(row?['start_time']) ?? 9 * 60;
    final endMin = parseShiftHm(row?['end_time']) ?? 17 * 60;
    _start = TimeOfDay(hour: startMin ~/ 60, minute: startMin % 60);
    _end = TimeOfDay(hour: endMin ~/ 60, minute: endMin % 60);
    final sd = parseShiftYmd(row?['start_date']?.toString()) ?? DateTime.now();
    _startDate = formatShiftYmd(sd);
    _color =
        normalizeShiftColor(row?['color']?.toString()) ?? kShiftColorPresets.first;
    _enabled = row == null ? true : ShiftTemplate.fromRow(row).isActive;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _cycleCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  int get _startMin => _start.hour * 60 + _start.minute;
  int get _endMin => _end.hour * 60 + _end.minute;
  bool get _crossDay => _endMin <= _startMin;

  void _setTime({required bool isStart, String? raw}) {
    final parsed = appParseHm(raw);
    if (parsed == null) return;
    setState(() {
      final t = TimeOfDay(hour: parsed.$1, minute: parsed.$2);
      if (isStart) {
        _start = t;
      } else {
        _end = t;
      }
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() => _saving = true);
    final existing = widget.existing;
    final state = widget.state;
    final myId = state.currentMember?['id']?.toString() ?? '';
    final existingId = (existing?['id'] ?? '').toString();
    final existingOwner = (existing?['owner_id'] ?? '').toString();
    final row = <String, dynamic>{
      'id': existingId.isEmpty ? const Uuid().v4() : existingId,
      'owner_id': existingOwner.isEmpty ? myId : existingOwner,
      'name': _nameCtrl.text.trim(),
      'start_time': _hmOf(_start),
      'end_time': _hmOf(_end),
      'cross_day': _crossDay ? 1 : 0,
      'start_date': _startDate,
      'cycle_days': int.tryParse(_cycleCtrl.text.trim()) ?? 7,
      'color': _color,
      'notes': _notesCtrl.text.trim(),
      'is_active': _enabled ? 1 : 0,
    };
    await state.upsertLocalResource('shift-templates', row);
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final existing = widget.existing;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.9,
        ),
        child: Form(
          key: _formKey,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        existing == null ? '新建班次模板' : '编辑班次模板',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('template-close'),
                      tooltip: '关闭',
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(context).pop(false),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                TextFormField(
                  key: const ValueKey('template-name-field'),
                  controller: _nameCtrl,
                  autofocus: existing == null,
                  maxLength: 40,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '班次名称 *',
                    hintText: '例如：夜班 / 早班',
                    counterText: '',
                  ),
                  validator: (v) =>
                      (v ?? '').trim().isEmpty ? '请填写班次名称' : null,
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('template-start-time'),
                        label: '开始时间',
                        value: _hmOf(_start),
                        clearable: false,
                        onChanged: (v) => _setTime(isStart: true, raw: v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('template-end-time'),
                        label: '结束时间',
                        value: _hmOf(_end),
                        clearable: false,
                        onChanged: (v) => _setTime(isStart: false, raw: v),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_crossDay)
                  Container(
                    key: const ValueKey('template-cross-day-hint'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(kRadiusControl),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.nights_stay_outlined,
                          size: 16,
                          color: cs.onPrimaryContainer,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '跨日班次：结束时间为次日 ${_hmOf(_end)}，归属起始日 $_startDate',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  Text(
                    '当日班次：${_hmOf(_start)} – ${_hmOf(_end)}',
                    key: const ValueKey('template-same-day-hint'),
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        key: const ValueKey('template-cycle-field'),
                        controller: _cycleCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '重复周期（天）*',
                          helperText: '每 N 天重复一次（1–31）',
                        ),
                        validator: (v) {
                          final n = int.tryParse((v ?? '').trim());
                          if (n == null) return '请输入整数';
                          if (n < 1 || n > 31) return '范围 1–31';
                          return null;
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: AppDatePickerField(
                        key: const ValueKey('template-start-date'),
                        label: '起始日',
                        value: _startDate,
                        clearable: false,
                        firstDate: DateTime(2000, 1, 1),
                        lastDate: DateTime(2100, 12, 31),
                        onChanged: (v) {
                          final d = appParseYmd(v);
                          if (d != null) {
                            setState(() => _startDate = appFormatYmd(d));
                          }
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '颜色',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    for (final hex in kShiftColorPresets)
                      Builder(
                        builder: (_) {
                          final selected = _color == hex;
                          final value =
                              parseShiftColorValue(hex) ?? 0xFF2563EB;
                          return InkWell(
                            key: ValueKey('template-color-$hex'),
                            customBorder: const CircleBorder(),
                            onTap: () => setState(() => _color = hex),
                            child: Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                color: Color(value),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: selected
                                      ? cs.onSurface
                                      : cs.outlineVariant,
                                  width: selected ? 2.5 : 1,
                                ),
                              ),
                              child: selected
                                  ? Icon(
                                      Icons.check,
                                      size: 18,
                                      color: _onShiftColor(Color(value)),
                                    )
                                  : null,
                            ),
                          );
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                TextFormField(
                  key: const ValueKey('template-notes-field'),
                  controller: _notesCtrl,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    hintText: '例如：夜班补贴 / 交接要求',
                  ),
                ),
                SwitchListTile(
                  key: const ValueKey('template-enabled-switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('启用该模板'),
                  subtitle: const Text('停用后不生成班次，历史例外保留'),
                  value: _enabled,
                  onChanged: (v) => setState(() => _enabled = v),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('template-save'),
                      onPressed: _saving ? null : _save,
                      child: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 例外添加 / 编辑弹层
// ---------------------------------------------------------------------------

class _ExceptionFormSheet extends StatefulWidget {
  const _ExceptionFormSheet({
    required this.state,
    required this.templates,
    required this.initialDate,
    this.existing,
  });

  final AppState state;
  final List<Map<String, dynamic>> templates;
  final DateTime initialDate;
  final Map<String, dynamic>? existing;

  @override
  State<_ExceptionFormSheet> createState() => _ExceptionFormSheetState();
}

class _ExceptionFormSheetState extends State<_ExceptionFormSheet> {
  late final TextEditingController _noteCtrl;
  late String _templateId;
  late String _date;
  late String _kind;
  late TimeOfDay _overrideStart;
  late TimeOfDay _overrideEnd;
  bool _useAltTimesForSwap = false;
  bool _timesTouched = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _noteCtrl = TextEditingController(text: (existing?['note'] ?? '').toString());
    final ids = widget.templates
        .map((t) => (t['id'] ?? '').toString())
        .where((id) => id.isNotEmpty)
        .toList();
    final rawTid = (existing?['template_id'] ?? '').toString();
    _templateId =
        ids.contains(rawTid) ? rawTid : (ids.isEmpty ? '' : ids.first);
    final rawKind = (existing?['kind'] ?? '').toString().trim().toLowerCase();
    _kind = rawKind == 'cancel'
        ? 'cancel'
        : (rawKind == 'swap' ? 'swap' : 'override');
    final ex = existing == null ? null : ShiftException.fromRow(existing);
    final parsedDate = parseShiftYmd(existing?['date']?.toString());
    _date = formatShiftYmd(parsedDate ?? widget.initialDate);
    if (_kind == 'swap' && ex != null && ex.hasOverrideTimes) {
      _useAltTimesForSwap = true;
    }
    final tplStart = parseShiftHm(_templateRow()['start_time']) ?? 9 * 60;
    final tplEnd = parseShiftHm(_templateRow()['end_time']) ?? 17 * 60;
    final startMin = ex?.overrideStartMinutes ?? tplStart;
    final endMin = ex?.overrideEndMinutes ?? tplEnd;
    _overrideStart = TimeOfDay(hour: startMin ~/ 60, minute: startMin % 60);
    _overrideEnd = TimeOfDay(hour: endMin ~/ 60, minute: endMin % 60);
  }

  Map<String, dynamic> _templateRow() {
    for (final t in widget.templates) {
      if ((t['id'] ?? '').toString() == _templateId) return t;
    }
    return const <String, dynamic>{};
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  bool get _showTimes =>
      _kind == 'override' || (_kind == 'swap' && _useAltTimesForSwap);

  void _setOverrideTime({required bool isStart, String? raw}) {
    final parsed = appParseHm(raw);
    if (parsed == null) return;
    setState(() {
      _timesTouched = true;
      final t = TimeOfDay(hour: parsed.$1, minute: parsed.$2);
      if (isStart) {
        _overrideStart = t;
      } else {
        _overrideEnd = t;
      }
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (_templateId.isEmpty) return;
    setState(() => _saving = true);
    final existing = widget.existing;
    final state = widget.state;
    final myId = state.currentMember?['id']?.toString() ?? '';
    final existingId = (existing?['id'] ?? '').toString();
    final existingOwner = (existing?['owner_id'] ?? '').toString();
    final includeTimes = _showTimes;
    final row = <String, dynamic>{
      'id': existingId.isEmpty ? const Uuid().v4() : existingId,
      'owner_id': existingOwner.isEmpty ? myId : existingOwner,
      'template_id': _templateId,
      'date': _date,
      'kind': _kind,
      'override_start': includeTimes ? _hmOf(_overrideStart) : null,
      'override_end': includeTimes ? _hmOf(_overrideEnd) : null,
      'note': _noteCtrl.text.trim(),
    };
    await state.upsertLocalResource('shift-exceptions', row);
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final existing = widget.existing;
    final templateOptions = <AppDropdownOption<String>>[];
    for (final t in widget.templates) {
      final tid = (t['id'] ?? '').toString();
      if (tid.isEmpty) continue;
      final name = (t['name'] ?? '').toString().trim();
      templateOptions.add(
        AppDropdownOption<String>(
          value: tid,
          label: name.isEmpty ? '未命名班次' : name,
          icon: Icons.event_repeat_outlined,
        ),
      );
    }
    final hint = _kind == 'cancel'
        ? '仅取消 $_date 这一次班次，不影响之后的周期排班。'
        : (_kind == 'swap'
            ? '保留本次时段并记录换班备注；开启下方开关可同时调整本次时段。'
            : '仅替换 $_date 这一次的起止时间，不改模板与之后的周期。');
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.9,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      existing == null ? '添加例外' : '编辑例外',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('exception-close'),
                    tooltip: '关闭',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(false),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              AppDropdownField<String>(
                key: const ValueKey('exception-template-field'),
                label: '班次模板',
                value: _templateId.isEmpty ? null : _templateId,
                hint: '选择班次模板',
                items: templateOptions,
                prefixIcon: Icons.event_repeat_outlined,
                onChanged: (v) {
                  if (v == null) return;
                  setState(() {
                    _templateId = v;
                    if (!_timesTouched) {
                      final row = _templateRow();
                      final sm = parseShiftHm(row['start_time']) ?? 9 * 60;
                      final em = parseShiftHm(row['end_time']) ?? 17 * 60;
                      _overrideStart =
                          TimeOfDay(hour: sm ~/ 60, minute: sm % 60);
                      _overrideEnd = TimeOfDay(hour: em ~/ 60, minute: em % 60);
                    }
                  });
                },
              ),
              const SizedBox(height: 12),
              AppDatePickerField(
                key: const ValueKey('exception-date-field'),
                label: '例外日期',
                value: _date,
                clearable: false,
                firstDate: DateTime(2000, 1, 1),
                lastDate: DateTime(2100, 12, 31),
                onChanged: (v) {
                  final d = appParseYmd(v);
                  if (d != null) setState(() => _date = appFormatYmd(d));
                },
              ),
              const SizedBox(height: 12),
              Text(
                '类型',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<String>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: [
                    for (final entry in const <List<String>>[
                      ['cancel', '取消班次'],
                      ['override', '调整时间'],
                      ['swap', '换班备注'],
                    ])
                      ButtonSegment<String>(
                        value: entry[0],
                        label: KeyedSubtree(
                          key: ValueKey('exception-kind-${entry[0]}'),
                          child: Text(entry[1]),
                        ),
                      ),
                  ],
                  selected: {_kind},
                  onSelectionChanged: (s) {
                    if (s.isNotEmpty) setState(() => _kind = s.first);
                  },
                ),
              ),
              if (_showTimes) ...[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('exception-start-time'),
                        label: _kind == 'swap' ? '替代开始时间' : '本次开始时间',
                        value: _hmOf(_overrideStart),
                        clearable: false,
                        onChanged: (v) =>
                            _setOverrideTime(isStart: true, raw: v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('exception-end-time'),
                        label: _kind == 'swap' ? '替代结束时间' : '本次结束时间',
                        value: _hmOf(_overrideEnd),
                        clearable: false,
                        onChanged: (v) =>
                            _setOverrideTime(isStart: false, raw: v),
                      ),
                    ),
                  ],
                ),
              ],
              if (_kind == 'swap')
                SwitchListTile(
                  key: const ValueKey('exception-use-alt-switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('同时调整本次时段（可选）'),
                  subtitle: const Text('不开启则保留原模板时段，只记录换班备注'),
                  value: _useAltTimesForSwap,
                  onChanged: (v) => setState(() => _useAltTimesForSwap = v),
                ),
              const SizedBox(height: 10),
              TextFormField(
                key: const ValueKey('exception-note-field'),
                controller: _noteCtrl,
                maxLines: 2,
                maxLength: 120,
                decoration: const InputDecoration(
                  labelText: '备注（可选）',
                  hintText: '例如：与同事换班 / 临时请假',
                  counterText: '',
                ),
              ),
              const SizedBox(height: 8),
              Text(
                hint,
                key: const ValueKey('exception-hint'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('exception-save'),
                    onPressed: _saving ? null : _save,
                    child: Text(_saving ? '保存中…' : '保存'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
