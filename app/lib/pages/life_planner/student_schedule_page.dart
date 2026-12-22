// v2.3 §10.4 学生 · 考试日程与作业复合指令。
//
// - 汇总本人（owner_id == 当前成员）的考试与待提交作业（统一日程，不含家人课程）；
// - 复合指令输入：「明天交数学作业和英语单词」/ 多行粘贴 → 解析预览 → 确认添加；
// - 作业走既有 AppState.upsertLocalResource('homework', row)，考试走 AppState.addExam，
//   不新增服务端接口，也不改动既有识图/AI 识别流程。

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../services/app_state.dart';
import '../../utils/homework_model.dart';
import '../../utils/population_utils.dart';
import 'planner_common.dart';

class StudentSchedulePage extends StatefulWidget {
  const StudentSchedulePage({super.key, required this.state});

  final AppState state;

  @override
  State<StudentSchedulePage> createState() => _StudentSchedulePageState();
}

class _StudentSchedulePageState extends State<StudentSchedulePage> {
  final TextEditingController _inputCtrl = TextEditingController();
  List<CompoundTaskDraft> _preview = const <CompoundTaskDraft>[];
  bool _parsed = false;
  bool _saving = false;

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  void _parse() {
    final drafts = parseCompoundTasks(
      _inputCtrl.text,
      now: DateTime.now(),
      courses: widget.state.myCourses,
    );
    setState(() {
      _preview = drafts;
      _parsed = true;
    });
  }

  Future<void> _confirm() async {
    if (_saving) return;
    final items = _preview
        .where((d) => !d.needsDate && d.title.trim().isNotEmpty)
        .toList(growable: false);
    final skipped = _preview.length - items.length;
    if (items.isEmpty) {
      plannerSnack(context, '没有可添加的任务（考试请先补充日期）', error: true);
      return;
    }
    setState(() => _saving = true);
    final state = widget.state;
    final myId = (state.currentMember?['id'] ?? '').toString().trim();
    var added = 0;
    try {
      for (final d in items) {
        if (d.isExam) {
          await state.addExam(
            name: d.title,
            examDate: d.dueDate ?? '',
            notes: <String>[
              if (d.subject.isNotEmpty) d.subject,
              if (d.note.isNotEmpty) d.note,
            ].join(' · '),
          );
        } else {
          await state.upsertLocalResource('homework', <String, dynamic>{
            'id': const Uuid().v4(),
            'owner_id': myId,
            'course_id': d.courseId.isEmpty ? null : d.courseId,
            'title': d.title,
            'description': d.note,
            'due_date': d.dueDate,
            'due_time': d.dueTime,
            'submit_status': kHomeworkStatusPending,
            'resource_url': null,
            'submitted_at': null,
          });
        }
        added++;
      }
      if (!mounted) return;
      _inputCtrl.clear();
      setState(() {
        _preview = const <CompoundTaskDraft>[];
        _parsed = false;
      });
      plannerSnack(
        context,
        '已添加 $added 项任务${skipped > 0 ? '，跳过 $skipped 项（考试缺少日期）' : ''}',
      );
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('student-schedule-page'),
      appBar: AppBar(title: const Text('考试日程与作业指令')),
      body: AnimatedBuilder(
        animation: widget.state,
        builder: (context, _) {
          final now = DateTime.now();
          final myId = (widget.state.currentMember?['id'] ?? '').toString();
          final entries = buildStudentScheduleEntries(
            exams: widget.state.exams,
            homework: widget.state.homework,
            courses: widget.state.myCourses,
            now: now,
            myId: myId,
          );
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 40),
            children: [
              Card(
                key: const ValueKey('compound-input-card'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '作业 / 考试复合指令',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '例：明天交数学作业和英语单词；也可每行一条，支持 今天/明天/周X/下周三/M月D日，含「考试」按考试处理。',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.35,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        key: const ValueKey('schedule-compound-input'),
                        controller: _inputCtrl,
                        maxLines: 4,
                        minLines: 2,
                        decoration: const InputDecoration(
                          hintText: '明天交数学作业和英语单词\n下周三高数考试',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          OutlinedButton.icon(
                            key: const ValueKey('schedule-compound-parse'),
                            onPressed: _parse,
                            icon: const Icon(Icons.auto_fix_high_outlined, size: 18),
                            label: const Text('解析预览'),
                          ),
                          FilledButton.icon(
                            key: const ValueKey('schedule-compound-confirm'),
                            onPressed: _saving || _preview.isEmpty
                                ? null
                                : _confirm,
                            icon: const Icon(Icons.add_task_rounded, size: 18),
                            label: Text(_saving ? '添加中…' : '确认添加'),
                          ),
                        ],
                      ),
                      if (_parsed) ...[
                        const SizedBox(height: 8),
                        if (_preview.isEmpty)
                          Text(
                            '未识别到任务，请检查输入或日期格式',
                            key: const ValueKey('compound-preview-empty'),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.error,
                            ),
                          )
                        else
                          for (var i = 0; i < _preview.length; i++)
                            _previewRow(cs, i, _preview[i]),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
                child: Text(
                  '近期考试与作业（本人）',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              if (entries.isEmpty)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Text(
                      '暂无本人考试或待提交作业',
                      key: const ValueKey('student-schedule-empty'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              else
                Card(
                  child: Column(
                    children: [
                      for (var i = 0; i < entries.length; i++) ...[
                        _entryRow(cs, entries[i]),
                        if (i < entries.length - 1)
                          Divider(
                            height: 1,
                            indent: 14,
                            endIndent: 14,
                            color: cs.outlineVariant.withValues(alpha: 0.4),
                          ),
                      ],
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              const PlannerNote(
                '只汇总当前成员的考试、待提交作业与本人课程；本人空课表不会显示家人课程。日期与提醒均为本机整理，不替代教务系统通知。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _previewRow(
    ColorScheme cs,
    int index,
    CompoundTaskDraft draft,
  ) {
    final date = draft.dueDate;
    final dateText = draft.needsDate
        ? '考试缺少日期（确认时会跳过）'
        : (date == null ? '无截止日期' : '截止 $date${draft.dueTime == null ? '' : ' ${draft.dueTime}'}');
    return Container(
      key: ValueKey('compound-preview-$index'),
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  draft.title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: draft.isExam
                      ? cs.tertiaryContainer
                      : cs.primaryContainer.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  draft.kindLabel,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: draft.isExam
                        ? cs.onTertiaryContainer
                        : cs.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            <String>[
              if (draft.subject.isNotEmpty) '学科：${draft.subject}',
              dateText,
            ].join(' · '),
            style: TextStyle(
              fontSize: 12,
              color: draft.needsDate ? cs.error : cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _entryRow(ColorScheme cs, StudentScheduleEntry entry) {
    final overdue = entry.overdue;
    return Padding(
      key: ValueKey('student-schedule-entry-${entry.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            entry.kind == 'exam'
                ? Icons.event_note_outlined
                : Icons.assignment_outlined,
            size: 17,
            color: overdue ? cs.error : cs.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        entry.title,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      entry.kindLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  <String>[
                    entry.dateLabel,
                    if (entry.countdownLabel.isNotEmpty) entry.countdownLabel,
                    if (entry.courseName.isNotEmpty) entry.courseName,
                  ].join(' · '),
                  style: TextStyle(
                    fontSize: 12,
                    color: overdue ? cs.error : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
