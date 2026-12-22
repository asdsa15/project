// v2.3 §10.4 学生 · 错题本（本机分成员存储）。
//
// 记录课程/学科、题目、错误答案与原因、正确答案、标签、掌握状态（待复习/已掌握）
// 与复习日期；按 1/2/4/7/15 天间隔推进复习，到期的待复习错题会进入「需要留意」。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import '../../services/population_store.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

class MistakeBookPage extends StatefulWidget {
  const MistakeBookPage({super.key, required this.state, this.store});

  final AppState state;
  final PopulationStore? store;

  @override
  State<MistakeBookPage> createState() => _MistakeBookPageState();
}

class _MistakeBookPageState extends State<MistakeBookPage> {
  late PopulationStore _store;
  bool _ownsStore = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _mastery = 'all';
  String _subject = '';
  String _query = '';

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? PopulationStore(widget.state);
    _ownsStore = widget.store == null;
    _store.ensureLoaded();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    if (_ownsStore) _store.dispose();
    super.dispose();
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final draft = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _MistakeFormDialog(
        state: widget.state,
        existing: existing,
      ),
    );
    if (draft == null || !mounted) return;
    if (existing == null) {
      await _store.add(PopulationStore.collectionMistakes, draft);
      if (mounted) plannerSnack(context, '已添加错题');
    } else {
      await _store.update(
        PopulationStore.collectionMistakes,
        (existing['id'] ?? '').toString(),
        draft,
      );
      if (mounted) plannerSnack(context, '已保存修改');
    }
  }

  Future<void> _delete(Map<String, dynamic> row) async {
    final ok = await plannerConfirm(
      context,
      title: '删除错题',
      message: '确定删除这道错题吗？',
    );
    if (!ok) return;
    await _store.remove(
      PopulationStore.collectionMistakes,
      (row['id'] ?? '').toString(),
    );
    if (mounted) plannerSnack(context, '已删除错题');
  }

  Future<void> _reviewDone(Map<String, dynamic> row) async {
    final next = advanceMistakeReview(row, now: DateTime.now());
    await _store.update(
      PopulationStore.collectionMistakes,
      (row['id'] ?? '').toString(),
      next,
    );
    if (mounted) {
      final date = (next['review_date'] ?? '').toString();
      plannerSnack(context, '已记录复习，下次复习 $date');
    }
  }

  Future<void> _toggleMastery(Map<String, dynamic> row) async {
    final mastered =
        normalizeMistakeMastery(row['mastery']) == kMistakeMasteryMastered;
    final next = mastered
        ? reopenMistake(row, DateTime.now())
        : advanceMistakeReview(row, now: DateTime.now(), mastered: true);
    await _store.update(
      PopulationStore.collectionMistakes,
      (row['id'] ?? '').toString(),
      next,
    );
    if (mounted) {
      plannerSnack(context, mastered ? '已重新加入待复习' : '已标记为掌握');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    return Scaffold(
      key: const ValueKey('mistake-book-page'),
      appBar: AppBar(title: const Text('错题本')),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('mistake-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('记错题'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _store]),
        builder: (context, _) {
          final all = _store.items(PopulationStore.collectionMistakes);
          final counts = mistakeCounts(all, now);
          final filtered = filterMistakes(
            all,
            mastery: _mastery,
            subject: _subject,
            query: _query,
          );
          final subjects = <String>{
            for (final m in all)
              if ((m['subject'] ?? '').toString().trim().isNotEmpty)
                (m['subject'] ?? '').toString().trim(),
          }.toList()
            ..sort();
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('mistake-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '待复习 ${counts['pending']} 道 · 已掌握 ${counts['mastered']} 道 · 今日到期 ${counts['due']} 道',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '按 1 / 2 / 4 / 7 / 15 天间隔复习；到期的待复习错题会汇总到「需要留意」',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('mistake-search'),
                controller: _searchCtrl,
                onChanged: (v) => setState(() => _query = v),
                decoration: const InputDecoration(
                  hintText: '搜索题目 / 学科 / 标签 / 正确答案',
                  prefixIcon: Icon(Icons.search_rounded, size: 20),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _filterChip(cs, 'mistake-filter-all', '全部', _mastery == 'all',
                        () => setState(() => _mastery = 'all')),
                    _filterChip(
                      cs,
                      'mistake-filter-pending',
                      '待复习',
                      _mastery == kMistakeMasteryPending,
                      () => setState(
                        () => _mastery = kMistakeMasteryPending,
                      ),
                    ),
                    _filterChip(
                      cs,
                      'mistake-filter-mastered',
                      '已掌握',
                      _mastery == kMistakeMasteryMastered,
                      () => setState(
                        () => _mastery = kMistakeMasteryMastered,
                      ),
                    ),
                  ],
                ),
              ),
              if (subjects.isNotEmpty) ...[
                const SizedBox(height: 8),
                AppDropdownField<String>(
                  key: const ValueKey('mistake-subject-filter'),
                  label: '按学科筛选',
                  value: _subject,
                  hint: '全部学科',
                  clearable: _subject.isNotEmpty,
                  items: [
                    const AppDropdownOption<String>(value: '', label: '全部学科'),
                    for (final s in subjects)
                      AppDropdownOption<String>(value: s, label: s),
                  ],
                  onChanged: (v) => setState(() => _subject = v ?? ''),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                '共 ${all.length} 道 · 当前显示 ${filtered.length} 道（仅本人本机）',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 6),
              if (all.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 36),
                  child: Center(
                    child: Text(
                      '还没有错题，点右下角记录错题与正确解法',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              else if (filtered.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 36),
                  child: Center(
                    child: Text(
                      '没有符合条件的错题',
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              else
                for (final row in filtered) _buildCard(cs, row, now),
              const SizedBox(height: 8),
              const PlannerNote(
                '错题与复习计划仅保存在当前成员本机；切换成员或账号后互不可见，也不会上传服务器。',
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _filterChip(
    ColorScheme cs,
    String key,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        key: ValueKey(key),
        label: Text(label),
        selected: selected,
        visualDensity: VisualDensity.compact,
        onSelected: (_) => onTap(),
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> row, DateTime now) {
    final id = (row['id'] ?? '').toString();
    final subject = (row['subject'] ?? '').toString().trim();
    final courseName = (row['course_name'] ?? '').toString().trim();
    final question = (row['question'] ?? '').toString().trim();
    final wrong = (row['wrong_answer'] ?? '').toString().trim();
    final reason = (row['reason'] ?? '').toString().trim();
    final correct = (row['correct_answer'] ?? '').toString().trim();
    final tags = mistakeTags(row['tags']);
    final mastered =
        normalizeMistakeMastery(row['mastery']) == kMistakeMasteryMastered;
    final due = mistakeIsDue(row, now);
    return Card(
      key: ValueKey('mistake-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (subject.isNotEmpty)
                        Text(
                          subject,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: cs.primary,
                          ),
                        ),
                      if (courseName.isNotEmpty)
                        Text(
                          courseName,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                Container(
                  key: ValueKey('mistake-mastery-$id'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: mastered
                        ? cs.primaryContainer.withValues(alpha: 0.7)
                        : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    mistakeMasteryLabel(row['mastery']),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: mastered
                          ? cs.onPrimaryContainer
                          : cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            if (question.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  question,
                  style: const TextStyle(fontSize: 14, height: 1.35),
                ),
              ),
            if (wrong.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '错答：$wrong',
                  style: TextStyle(fontSize: 12.5, color: cs.error),
                ),
              ),
            if (reason.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '原因：$reason',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            if (correct.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '正解：$correct',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurface),
                ),
              ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (tags.isNotEmpty)
                  for (final t in tags)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '#$t',
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                Text(
                  mistakeDueLabel(row, now),
                  key: ValueKey('mistake-due-$id'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: due ? FontWeight.w600 : FontWeight.w400,
                    color: due ? cs.error : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 2,
              children: [
                if (!mastered)
                  TextButton(
                    key: ValueKey('mistake-review-$id'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _reviewDone(row),
                    child: const Text('完成一次复习'),
                  ),
                TextButton(
                  key: ValueKey('mistake-mastery-toggle-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _toggleMastery(row),
                  child: Text(mastered ? '重新待复习' : '标记已掌握'),
                ),
                TextButton(
                  key: ValueKey('mistake-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: row),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('mistake-delete-$id'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: cs.error,
                  ),
                  onPressed: () => _delete(row),
                  child: const Text('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MistakeFormDialog extends StatefulWidget {
  const _MistakeFormDialog({required this.state, this.existing});

  final AppState state;
  final Map<String, dynamic>? existing;

  @override
  State<_MistakeFormDialog> createState() => _MistakeFormDialogState();
}

class _MistakeFormDialogState extends State<_MistakeFormDialog> {
  late final TextEditingController _subjectCtrl;
  late final TextEditingController _questionCtrl;
  late final TextEditingController _wrongCtrl;
  late final TextEditingController _reasonCtrl;
  late final TextEditingController _correctCtrl;
  late final TextEditingController _tagsCtrl;
  String _courseId = '';
  late String _reviewDate;
  String _error = '';

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _subjectCtrl = TextEditingController(text: (e?['subject'] ?? '').toString());
    _questionCtrl =
        TextEditingController(text: (e?['question'] ?? '').toString());
    _wrongCtrl =
        TextEditingController(text: (e?['wrong_answer'] ?? '').toString());
    _reasonCtrl = TextEditingController(text: (e?['reason'] ?? '').toString());
    _correctCtrl =
        TextEditingController(text: (e?['correct_answer'] ?? '').toString());
    _tagsCtrl = TextEditingController(
      text: e == null ? '' : mistakeTags(e['tags']).join(', '),
    );
    _courseId = (e?['course_id'] ?? '').toString();
    final existingDate = (e?['review_date'] ?? '').toString().trim();
    _reviewDate = existingDate.isNotEmpty
        ? existingDate
        : popYmd(DateTime.now().add(const Duration(days: 1)));
    if (existingDate.isEmpty && _subjectCtrl.text.trim().isEmpty) {
      _subjectCtrl.text = '';
    }
  }

  @override
  void dispose() {
    _subjectCtrl.dispose();
    _questionCtrl.dispose();
    _wrongCtrl.dispose();
    _reasonCtrl.dispose();
    _correctCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  Map<String, String> _courseNames() {
    final out = <String, String>{};
    for (final c in widget.state.myCourses) {
      final id = (c['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      out[id] = (c['name'] ?? '').toString().trim();
    }
    return out;
  }

  void _submit() {
    final question = _questionCtrl.text.trim();
    if (question.isEmpty) {
      setState(() => _error = '请填写题目内容');
      return;
    }
    final names = _courseNames();
    final oldCourseId = (widget.existing?['course_id'] ?? '').toString();
    final oldCourseName =
        (widget.existing?['course_name'] ?? '').toString().trim();
    var subject = _subjectCtrl.text.trim();
    final courseName = _courseId.isEmpty
        ? ''
        : (names[_courseId] ?? (_courseId == oldCourseId ? oldCourseName : ''));
    if (subject.isEmpty) subject = courseName;
    if (subject.isEmpty) {
      setState(() => _error = '请填写学科或关联课程');
      return;
    }
    final e = widget.existing;
    Navigator.of(context).pop(<String, dynamic>{
      if (e?['id'] != null) 'id': e!['id'],
      'subject': subject,
      'course_id': _courseId.isEmpty ? null : _courseId,
      'course_name': courseName,
      'question': question,
      'wrong_answer': _wrongCtrl.text.trim(),
      'reason': _reasonCtrl.text.trim(),
      'correct_answer': _correctCtrl.text.trim(),
      'tags': mistakeTags(_tagsCtrl.text),
      'mastery': e?['mastery'] ?? kMistakeMasteryPending,
      'review_stage': e?['review_stage'] ?? 0,
      'review_date': _reviewDate.trim().isEmpty ? null : _reviewDate.trim(),
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final options = <AppDropdownOption<String>>[
      const AppDropdownOption<String>(value: '', label: '不关联课程'),
    ];
    final seen = <String>{};
    for (final c in widget.state.myCourses) {
      final id = (c['id'] ?? '').toString().trim();
      if (id.isEmpty || !seen.add(id)) continue;
      final name = (c['name'] ?? '').toString().trim();
      options.add(AppDropdownOption<String>(
        value: id,
        label: name.isEmpty ? '未命名课程' : name,
        icon: Icons.menu_book_outlined,
      ));
    }
    if (_courseId.isNotEmpty && !seen.contains(_courseId)) {
      final oldName = (widget.existing?['course_name'] ?? '').toString().trim();
      options.add(AppDropdownOption<String>(
        value: _courseId,
        label: oldName.isEmpty ? '原课程' : '$oldName（原课程）',
        icon: Icons.menu_book_outlined,
      ));
    }
    return AlertDialog(
      title: Text(widget.existing == null ? '记录错题' : '编辑错题'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppDropdownField<String>(
              key: const ValueKey('mistake-form-course'),
              label: '关联课程',
              value: _courseId,
              hint: '不关联课程',
              items: options,
              clearable: _courseId.isNotEmpty,
              prefixIcon: Icons.menu_book_outlined,
              onChanged: (v) => setState(() => _courseId = v ?? ''),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-subject'),
              controller: _subjectCtrl,
              decoration: const InputDecoration(labelText: '学科 *（如 数学）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-question'),
              controller: _questionCtrl,
              maxLines: 3,
              decoration: const InputDecoration(labelText: '题目 *'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-wrong'),
              controller: _wrongCtrl,
              decoration: const InputDecoration(labelText: '我的错答（选填）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-reason'),
              controller: _reasonCtrl,
              decoration: const InputDecoration(labelText: '错误原因（选填）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-correct'),
              controller: _correctCtrl,
              maxLines: 2,
              decoration: const InputDecoration(labelText: '正确答案 / 解法（选填）'),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('mistake-form-tags'),
              controller: _tagsCtrl,
              decoration: const InputDecoration(labelText: '标签（逗号分隔，选填）'),
            ),
            const SizedBox(height: 10),
            AppDatePickerField(
              key: const ValueKey('mistake-form-review-date'),
              label: '下次复习日期',
              value: _reviewDate.isEmpty ? null : _reviewDate,
              onChanged: (v) => setState(() => _reviewDate = v ?? ''),
            ),
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error,
                  style: TextStyle(color: cs.error, fontSize: 12.5),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('mistake-form-save'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
