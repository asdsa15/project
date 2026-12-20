import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import '../services/app_state.dart';
import '../utils/course_time.dart';
import '../utils/recognize_fields.dart';
import '../widgets/recognize_fill_button.dart';

class SchedulePage extends StatefulWidget {
  final AppState state;
  const SchedulePage({super.key, required this.state});

  @override
  State<SchedulePage> createState() => _SchedulePageState();
}

class _SchedulePageState extends State<SchedulePage> {
  final ImagePicker _picker = ImagePicker();
  int _tab = 0; // 0=课表 1=考试倒计时
  late int _viewWeek;
  bool _recognizing = false;

  static const _weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
  static const _colors = ['#1E6F5C', '#2E7D32', '#1565C0', '#6A1B9A', '#D84315', '#00838F'];

  @override
  void initState() {
    super.initState();
    _viewWeek = widget.state.currentWeekNumber.clamp(1, 24);
  }

  Color _parseColor(String? hex) {
    if (hex == null || hex.isEmpty) return const Color(0xFF1E6F5C);
    try {
      return Color(int.parse(hex.replaceFirst('#', '0xFF')));
    } catch (_) {
      return const Color(0xFF1E6F5C);
    }
  }

  bool _courseInWeek(Map<String, dynamic> c, int week) {
    // 周次范围、单双周与停课/停用字段统一走 utils/course_time.dart 的纯函数。
    return isCourseActiveInWeek(c, week);
  }

  static String _fmtHm(int minutes) {
    final h = (minutes ~/ 60) % 24;
    final m = minutes % 60;
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  }

  /// 是否正在上这门课：本周、今天、非节假日、属于当前成员的今日课程，
  /// 且当前时刻落在「起始节开始 ~ 结束节结束」内（左闭右开，到点即切换；
  /// 连堂课中间课间仍算上课中）。缺作息时 CourseSlot 无法判定，不会误标。
  /// 独立按现有字段判断，不依赖 app_state 新增 getter。
  bool _isOngoing(AppState s, Map<String, dynamic> c, DateTime now, {required bool eligible}) {
    if (!eligible || s.isTodayHoliday) return false;
    if (_viewWeek != s.currentWeekNumber) return false;
    if (parsePeriod(c['weekday']) != now.weekday) return false;
    return CourseSlot.fromCourse(c).statusAt(minuteOfDay(now)) == CourseTiming.ongoing;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Text(_tab == 0 ? '课表 · 第 $_viewWeek 周' : '考试倒计时'),
          actions: [
            if (_tab == 0)
              IconButton(
                tooltip: '图片 AI 识别导入课表',
                icon: _recognizing
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.document_scanner_outlined),
                onPressed: _recognizing || !s.isConfigured ? null : _pickAndImportCourseImage,
              ),
            if (_tab == 0)
              IconButton(
                tooltip: '设置开学周一',
                icon: const Icon(Icons.date_range_outlined),
                onPressed: _editTermStartDate,
              ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _tab == 0 ? _addCourseDialog : _addExamDialog,
          icon: const Icon(Icons.add),
          label: Text(_tab == 0 ? '加课程' : '加考试'),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 0, icon: Icon(Icons.calendar_view_week), label: Text('课表周视图')),
                  ButtonSegment(value: 1, icon: Icon(Icons.timer_outlined), label: Text('考试倒计时')),
                ],
                selected: {_tab},
                onSelectionChanged: (v) => setState(() => _tab = v.first),
              ),
            ),
            Expanded(child: _tab == 0 ? _buildTimetable(s) : _buildExams(s)),
          ],
        ),
      ),
    );
  }

  Widget _buildTimetable(AppState s) {
    final now = DateTime.now();
    final weekCourses = s.courses.where((c) => _courseInWeek(c, _viewWeek)).toList();
    final byDay = <int, List<Map<String, dynamic>>>{};
    for (int d = 1; d <= 7; d++) {
      byDay[d] = weekCourses.where((c) => (c['weekday'] as num?)?.toInt() == d).toList()
        ..sort((a, b) => ((a['start_period'] as num?)?.toInt() ?? 0)
            .compareTo((b['start_period'] as num?)?.toInt() ?? 0));
    }

    final curWeek = s.currentWeekNumber;
    final myId = s.currentMember?['id']?.toString();
    // 与 app_state.myCourses 一致：当前成员有自有课程时只看自有课程，否则回退全部课程。
    final hasOwnCourses = myId != null && s.courses.any((c) => c['owner_id']?.toString() == myId);
    bool isMyCourseForToday(Map<String, dynamic> c) =>
        myId == null || c['owner_id']?.toString() == myId || !hasOwnCourses;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            IconButton(
              icon: const Icon(Icons.chevron_left),
              onPressed: _viewWeek > 1 ? () => setState(() => _viewWeek--) : null,
            ),
            ActionChip(
              avatar: const Icon(Icons.today, size: 16),
              label: Text(
                _viewWeek == curWeek
                    ? '本周（第 $curWeek 周 · ${_viewWeek.isOdd ? "单周" : "双周"}）'
                    : '第 $_viewWeek 周（点此回本周）',
              ),
              onPressed: () => setState(() => _viewWeek = curWeek.clamp(1, 24)),
            ),
            IconButton(
              icon: const Icon(Icons.chevron_right),
              onPressed: _viewWeek < 24 ? () => setState(() => _viewWeek++) : null,
            ),
          ],
        ),
        if (s.isTodayHoliday && _viewWeek == curWeek)
          Card(
            color: Colors.amber.withValues(alpha: 0.18),
            child: const ListTile(
              leading: Icon(Icons.celebration_outlined, color: Colors.orange),
              title: Text('今日为法定节假日，课表已自动跳过提醒'),
            ),
          ),
        if (weekCourses.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 60),
            child: Center(child: Text('本周暂无课程，点击右下角「加课程」录入')),
          )
        else
          for (int d = 1; d <= 7; d++)
            if (byDay[d]!.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 4),
                child: Row(
                  children: [
                    Text(
                      _weekdays[d - 1],
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                    ),
                    if (_viewWeek == curWeek && now.weekday == d) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Text('今天', style: TextStyle(fontSize: 11)),
                      ),
                    ],
                  ],
                ),
              ),
              ...byDay[d]!.map((c) {
                // 节次区间与起止时刻：结束时刻 = 结束节次起始 + 45 分钟（见 course_time.dart），
                // 缺作息时 hasTime 为 false，只显示节次、不虚构时间。
                final slot = CourseSlot.fromCourse(c);
                final sp = slot.startPeriod;
                final ep = slot.endPeriod;
                final timeRange = slot.hasTime
                    ? '${_fmtHm(slot.startMinute!)}–${_fmtHm(slot.endMinute!)}'
                    : null;
                final isMine = myId == null || c['owner_id']?.toString() == myId;
                final isOngoing = _isOngoing(s, c, now, eligible: isMyCourseForToday(c));
                final parity = (c['parity'] ?? 'all').toString();
                final parityLabel = parity == 'odd' ? ' · 单周' : (parity == 'even' ? ' · 双周' : '');
                final accent = _parseColor(c['color']?.toString());
                final cs = Theme.of(context).colorScheme;

                return Card(
                  color: isOngoing ? cs.primaryContainer.withValues(alpha: 0.55) : null,
                  shape: isOngoing
                      ? RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(color: cs.primary, width: 1.5),
                        )
                      : null,
                  child: ListTile(
                    leading: Container(
                      width: 6,
                      height: 40,
                      decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(4)),
                    ),
                    title: Row(
                      children: [
                        Flexible(
                          child: Text(
                            '${c['name']}${isMine ? '' : '（家人）'}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isOngoing) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: cs.primary,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '上课中',
                              style: TextStyle(
                                fontSize: 11,
                                color: cs.onPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    subtitle: Text(
                      '第 $sp-$ep 节${timeRange == null ? '' : '（$timeRange）'} · ${c['location'] ?? '未填教室'}'
                      '${(c['teacher'] ?? '').toString().isNotEmpty ? ' · ${c['teacher']}' : ''}'
                      ' · ${c['start_week']}-${c['end_week']}周$parityLabel',
                    ),
                    trailing: isMine
                        ? IconButton(
                            icon: const Icon(Icons.delete_outline, size: 20),
                            onPressed: () => s.deleteItem('courses', c['id'].toString()),
                          )
                        : const Icon(Icons.visibility_outlined, size: 18, color: Colors.grey),
                  ),
                );
              }),
            ],
      ],
    );
  }

  Widget _buildExams(AppState s) {
    final exams = s.exams;
    if (exams.isEmpty) {
      return const Center(child: Text('还没有考试倒计时，点右下角「加考试」录入'));
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
      itemCount: exams.length,
      itemBuilder: (_, i) {
        final e = exams[i];
        final d = DateTime.tryParse((e['exam_date'] ?? '').toString());
        final days = d == null ? 0 : d.difference(today).inDays;
        final badgeColor = days < 0
            ? Colors.grey
            : (days <= 7 ? Colors.red : (days <= 21 ? Colors.orange : Colors.teal));
        final badgeText = days < 0 ? '已结束' : (days == 0 ? '就是今天' : '剩 $days 天');

        return Card(
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: badgeColor.withValues(alpha: 0.15),
              child: Icon(Icons.school_outlined, color: badgeColor),
            ),
            title: Text((e['name'] ?? '').toString()),
            subtitle: Text(
              '日期：${e['exam_date']}${(e['notes'] ?? '').toString().isNotEmpty ? '\n复习：${e['notes']}' : ''}',
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(badgeText, style: TextStyle(color: badgeColor, fontWeight: FontWeight.bold, fontSize: 12)),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => s.deleteItem('exams', e['id'].toString()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _pickAndImportCourseImage() async {
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选择课表截图（AI 识别）'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('拍摄纸质/屏幕课表（AI 识别）'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
          ],
        ),
      ),
    );
    if (source == null) return;

    final file = await _picker.pickImage(source: source, maxWidth: 1600, maxHeight: 1600, imageQuality: 80);
    if (file == null) return;

    setState(() => _recognizing = true);
    try {
      final bytes = await file.readAsBytes();
      final recognized = await widget.state.client.recognizeCoursesImage(base64Encode(bytes));
      if (!mounted) return;
      if (recognized.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('未从图片中识别到课程，请换一张清晰截图重试')));
        return;
      }

      final checked = List<bool>.filled(recognized.length, true);
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setS) => AlertDialog(
            title: Text('识别到 ${recognized.length} 门课程，确认导入？'),
            content: SizedBox(
              width: double.maxFinite,
              height: 360,
              child: ListView.builder(
                itemCount: recognized.length,
                itemBuilder: (_, i) {
                  final c = recognized[i];
                  final wd = ((c['weekday'] as num?)?.toInt() ?? 1).clamp(1, 7);
                  return CheckboxListTile(
                    dense: true,
                    value: checked[i],
                    onChanged: (v) => setS(() => checked[i] = v ?? false),
                    title: Text((c['name'] ?? '').toString()),
                    subtitle: Text(
                      '${_weekdays[wd - 1]} 第${c['start_period']}-${c['end_period']}节 · ${c['location'] ?? ''} · ${c['start_week']}-${c['end_week']}周',
                    ),
                  );
                },
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('批量导入')),
            ],
          ),
        ),
      );
      if (ok == true) {
        final toImport = <Map<String, dynamic>>[];
        for (int i = 0; i < recognized.length; i++) {
          if (checked[i]) toImport.add(recognized[i]);
        }
        final count = await widget.state.importRecognizedCourses(toImport);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已成功导入 $count 门课程')));
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('课表识图失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  Future<void> _editTermStartDate() async {
    final ctrl = TextEditingController(text: widget.state.termStartDate);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设置学期第 1 周周一'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(labelText: '日期（YYYY-MM-DD）', hintText: '2026-09-07'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存并同步')),
        ],
      ),
    );
    if (ok == true && DateTime.tryParse(ctrl.text.trim()) != null) {
      await widget.state.saveMemberSettings(nextTermStartDate: ctrl.text.trim());
      if (mounted) {
        setState(() => _viewWeek = widget.state.currentWeekNumber.clamp(1, 24));
      }
    }
  }

  Future<void> _addCourseDialog() async {
    final nameCtrl = TextEditingController();
    final teacherCtrl = TextEditingController();
    final locCtrl = TextEditingController();
    final swCtrl = TextEditingController(text: '1');
    final ewCtrl = TextEditingController(text: '18');
    int weekday = DateTime.now().weekday;
    int startP = 1;
    int endP = 2;
    String parity = 'all';
    String color = _colors.first;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('新增课程'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '课程名称（如：高等数学）')),
                const SizedBox(height: 12),
                TextField(controller: locCtrl, decoration: const InputDecoration(labelText: '教室地点（选填）')),
                const SizedBox(height: 12),
                TextField(controller: teacherCtrl, decoration: const InputDecoration(labelText: '任课老师（选填）')),
                const SizedBox(height: 10),
                const Text('星期', style: TextStyle(fontSize: 12, color: Colors.grey)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (int d = 1; d <= 7; d++)
                      ChoiceChip(
                        label: Text(_weekdays[d - 1]),
                        selected: weekday == d,
                        onSelected: (_) => setS(() => weekday = d),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        value: startP,
                        decoration: const InputDecoration(labelText: '开始节次'),
                        items: [for (int p = 1; p <= 12; p++) DropdownMenuItem(value: p, child: Text('第 $p 节'))],
                        onChanged: (v) => setS(() {
                          startP = v ?? 1;
                          if (endP < startP) endP = startP;
                        }),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        value: endP,
                        decoration: const InputDecoration(labelText: '结束节次'),
                        items: [for (int p = startP; p <= 12; p++) DropdownMenuItem(value: p, child: Text('第 $p 节'))],
                        onChanged: (v) => setS(() => endP = v ?? startP),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: swCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '起始周'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: ewCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '结束周'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final item in [('all', '全周'), ('odd', '仅单周'), ('even', '仅双周')])
                      ChoiceChip(
                        label: Text(item.$2),
                        selected: parity == item.$1,
                        onSelected: (_) => setS(() => parity = item.$1),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final hex in _colors)
                      GestureDetector(
                        onTap: () => setS(() => color = hex),
                        child: CircleAvatar(
                          radius: 13,
                          backgroundColor: _parseColor(hex),
                          child: color == hex ? const Icon(Icons.check, size: 15, color: Colors.white) : null,
                        ),
                      ),
                  ],
                ),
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
      await widget.state.addCourse(
        name: nameCtrl.text.trim(),
        teacher: teacherCtrl.text.trim(),
        location: locCtrl.text.trim(),
        weekday: weekday,
        startPeriod: startP,
        endPeriod: endP,
        startWeek: int.tryParse(swCtrl.text) ?? 1,
        endWeek: int.tryParse(ewCtrl.text) ?? 18,
        parity: parity,
        color: color,
      );
    }
  }

  Future<void> _addExamDialog() async {
    final nameCtrl = TextEditingController();
    final dateCtrl = TextEditingController(
      text: DateTime.now().add(const Duration(days: 14)).toIso8601String().substring(0, 10),
    );
    final notesCtrl = TextEditingController();
    final aiWarnings = <String>[];

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('新增考试倒计时'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'exam',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(nameCtrl, pickField(f, 'name'));
                      // 没识别到日期时保留默认的 +14 天日期
                      fillTextIfPresent(dateCtrl, pickField(f, 'exam_date'));
                      fillTextIfPresent(notesCtrl, pickField(f, 'notes'));
                      setS(() {
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '考试名称（如：高数期末）')),
                const SizedBox(height: 12),
                TextField(controller: dateCtrl, decoration: const InputDecoration(labelText: '考试日期（YYYY-MM-DD）')),
                const SizedBox(height: 12),
                TextField(controller: notesCtrl, decoration: const InputDecoration(labelText: '复习重点/计划（选填）')),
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
    if (ok == true && nameCtrl.text.trim().isNotEmpty && dateCtrl.text.trim().isNotEmpty) {
      await widget.state.addExam(
        name: nameCtrl.text.trim(),
        examDate: dateCtrl.text.trim(),
        notes: notesCtrl.text.trim(),
      );
    }
  }
}
