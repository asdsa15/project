// 家庭作业页（LifeOS v1.7 §7.1 / 契约 §4.7）。
//
// 无参可构造：`HomeworkPage()`；优先使用显式传入的 [AppState]，否则回退到
// [AppState.activeInstance]。列表按紧急度分组、按提交状态筛选；FAB 打开
// 新建/编辑表单；标记提交/撤销/删除均走 AppState 的乐观写队列。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/homework_model.dart';
import '../widgets/common/common.dart';
import 'life_planner/course_materials_page.dart';
import 'life_planner/mistake_book_page.dart';
import 'life_planner/student_schedule_page.dart';

class HomeworkPage extends StatefulWidget {
  /// 可选注入；不传时使用 [AppState.activeInstance]。
  final AppState? state;

  const HomeworkPage({super.key, this.state});

  @override
  State<HomeworkPage> createState() => _HomeworkPageState();
}

class _HomeworkPageState extends State<HomeworkPage> {
  late AppState _state;
  AppState? _ownedState;
  String _filter = kHomeworkFilterAll;

  @override
  void initState() {
    super.initState();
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
  void didUpdateWidget(covariant HomeworkPage oldWidget) {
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

  Map<String, String> _courseNameMap() {
    final map = <String, String>{};
    for (final c in _state.myCourses) {
      final id = (c['id'] ?? '').toString();
      if (id.isEmpty) continue;
      map[id] = (c['name'] ?? '').toString();
    }
    return map;
  }

  Future<void> _openForm([HomeworkItem? item]) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _HomeworkFormSheet(state: _state, initial: item),
    );
    if (saved == true) _snack(item == null ? '已添加作业' : '已保存修改');
  }

  Future<void> _markSubmitted(HomeworkItem item, DateTime now) async {
    final row = markHomeworkSubmitted(<String, dynamic>{
      'id': item.id,
      'owner_id': item.ownerId,
    }, now);
    await _state.upsertLocalResource('homework', row);
    _snack('已标记为已提交');
  }

  Future<void> _undoSubmitted(HomeworkItem item) async {
    final row = undoHomeworkSubmission(<String, dynamic>{
      'id': item.id,
      'owner_id': item.ownerId,
    });
    await _state.upsertLocalResource('homework', row);
    _snack('已撤销提交');
  }

  Future<void> _delete(HomeworkItem item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除作业'),
        content: Text('确定删除「${item.title}」吗？删除后将从作业列表移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('homework-confirm-delete'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _state.deleteItem('homework', item.id);
    _snack('已删除作业');
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) _snack('无法打开链接');
    } catch (_) {
      _snack('无法打开链接');
    }
  }

  void _openPage(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  Widget _buildStudyEntries() {
    Widget entry(String key, IconData icon, String label, Widget page) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: OutlinedButton.icon(
          key: ValueKey(key),
          onPressed: () => _openPage(page),
          icon: Icon(icon, size: 16),
          label: Text(label),
          style: OutlinedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
      );
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          entry(
            'homework-open-course-materials',
            Icons.folder_copy_outlined,
            '课程资料库',
            CourseMaterialsPage(state: _state),
          ),
          entry(
            'homework-open-mistake-book',
            Icons.book_outlined,
            '错题本',
            MistakeBookPage(state: _state),
          ),
          entry(
            'homework-open-student-schedule',
            Icons.event_available_outlined,
            '考试日程与指令',
            StudentSchedulePage(state: _state),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _state,
      builder: (context, _) {
        final now = DateTime.now();
        final cs = Theme.of(context).colorScheme;
        final items = homeworkItems(_state.homework, courseNames: _courseNameMap());
        final groups = groupHomeworkByUrgency(
          items,
          now: now,
          statusFilter: _filter,
        );
        return Scaffold(
          key: const ValueKey('homework-page'),
          appBar: AppBar(title: const Text('家庭作业')),
          floatingActionButton: FloatingActionButton.extended(
            key: const ValueKey('homework-fab'),
            onPressed: () => _openForm(),
            icon: const Icon(Icons.add),
            label: const Text('布置作业'),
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
                _buildFilterBar(cs),
                const SizedBox(height: kGapItem),
                _buildStudyEntries(),
                const SizedBox(height: kGapItem),
                if (items.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 28),
                    child: AppCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: kGapCard,
                        vertical: 24,
                      ),
                      child: AppEmptyState(
                        key: const ValueKey('homework-empty'),
                        icon: Icons.assignment_outlined,
                        title: '还没有作业',
                        message: '把要交的作业记下来，按截止时间分组提醒，不再漏交。',
                        actionLabel: '布置第一项作业',
                        onAction: () => _openForm(),
                      ),
                    ),
                  )
                else if (groups.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 28),
                    child: AppCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: kGapCard,
                        vertical: 24,
                      ),
                      child: AppEmptyState(
                        key: const ValueKey('homework-filter-empty'),
                        icon: Icons.filter_alt_off_outlined,
                        title: '没有符合条件的作业',
                        message: '当前筛选下没有作业，换个状态看看。',
                        actionLabel: '查看全部',
                        onAction: () =>
                            setState(() => _filter = kHomeworkFilterAll),
                      ),
                    ),
                  )
                else
                  for (final group in groups) ...[
                    AppSectionTitle(
                      group.label,
                      key: ValueKey('homework-group-${group.urgency.name}'),
                      trailing: Text(
                        '${group.count} 项',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    for (final item in group.items)
                      _buildCard(context, cs, item, now, group.urgency),
                  ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFilterBar(ColorScheme cs) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final f in kHomeworkStatusFilters)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                key: ValueKey('homework-filter-${f['value']}'),
                label: Text(f['label'] ?? ''),
                selected: _filter == f['value'],
                onSelected: (_) => setState(() => _filter = f['value']!),
                visualDensity: VisualDensity.compact,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCard(
    BuildContext context,
    ColorScheme cs,
    HomeworkItem item,
    DateTime now,
    HomeworkUrgency urgency,
  ) {
    final overdue = item.isOverdueAt(now);
    final dueColor = overdue ? cs.error : cs.onSurfaceVariant;
    return AppCard(
      key: ValueKey('homework-card-${item.id}'),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  item.title.isEmpty ? '未命名作业' : item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                    color: cs.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _statusBadge(cs, item.status),
            ],
          ),
          if (item.courseName.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.menu_book_outlined,
                    size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    item.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                overdue ? Icons.error_outline : Icons.event_outlined,
                size: 14,
                color: dueColor,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  overdue ? '已超期 · 截止 ${item.dueLabel}' : '截止 ${item.dueLabel}',
                  key: overdue ? ValueKey('homework-overdue-${item.id}') : null,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: overdue ? FontWeight.w600 : FontWeight.w400,
                    color: dueColor,
                  ),
                ),
              ),
              if (item.status == kHomeworkStatusPending &&
                  !overdue &&
                  urgency == HomeworkUrgency.today)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    '今天截止',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                ),
            ],
          ),
          if (item.description.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              item.description.trim(),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          if (item.resourceUrl != null) ...[
            const SizedBox(height: 6),
            InkWell(
              onTap: () => _openUrl(item.resourceUrl!),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    Icon(Icons.link, size: 15, color: cs.primary),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        item.resourceUrl!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.primary,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 2),
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 2,
            children: [
              if (item.status == kHomeworkStatusPending)
                _actionButton(
                  key: ValueKey('homework-submit-${item.id}'),
                  icon: Icons.check_circle_outline,
                  label: '标记已提交',
                  onPressed: () => _markSubmitted(item, DateTime.now()),
                )
              else if (item.status == kHomeworkStatusSubmitted)
                _actionButton(
                  key: ValueKey('homework-undo-${item.id}'),
                  icon: Icons.undo,
                  label: '撤销提交',
                  onPressed: () => _undoSubmitted(item),
                ),
              _actionButton(
                key: ValueKey('homework-edit-${item.id}'),
                icon: Icons.edit_outlined,
                label: '编辑',
                onPressed: () => _openForm(item),
              ),
              _actionButton(
                key: ValueKey('homework-delete-${item.id}'),
                icon: Icons.delete_outline,
                label: '删除',
                color: cs.error,
                onPressed: () => _delete(item),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _statusBadge(ColorScheme cs, String status) {
    final Color bg;
    final Color fg;
    switch (status) {
      case kHomeworkStatusSubmitted:
        bg = cs.primaryContainer;
        fg = cs.onPrimaryContainer;
      case kHomeworkStatusGraded:
        bg = cs.secondaryContainer;
        fg = cs.onSecondaryContainer;
      default:
        bg = cs.surfaceContainerHighest;
        fg = cs.onSurfaceVariant;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        homeworkStatusLabel(status),
        maxLines: 1,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }

  Widget _actionButton({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    Color? color,
  }) {
    return TextButton.icon(
      key: key,
      onPressed: onPressed,
      icon: Icon(icon, size: 16),
      label: Text(label),
      style: TextButton.styleFrom(
        foregroundColor: color,
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新建 / 编辑表单（底部弹层）
// ---------------------------------------------------------------------------

class _HomeworkFormSheet extends StatefulWidget {
  final AppState state;
  final HomeworkItem? initial;

  const _HomeworkFormSheet({required this.state, this.initial});

  @override
  State<_HomeworkFormSheet> createState() => _HomeworkFormSheetState();
}

class _HomeworkFormSheetState extends State<_HomeworkFormSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _titleCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _descCtrl;
  String _courseId = '';
  String? _dueDate;
  String? _dueTime;
  String _status = kHomeworkStatusPending;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _titleCtrl = TextEditingController(text: init?.title ?? '');
    _urlCtrl = TextEditingController(text: init?.resourceUrl ?? '');
    _descCtrl = TextEditingController(text: init?.description ?? '');
    _courseId = init?.courseId.isNotEmpty == true ? init!.courseId : '';
    _dueDate = init?.dueDate;
    _dueTime = init?.dueTime;
    _status = init?.status ?? kHomeworkStatusPending;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _urlCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() => _saving = true);
    final init = widget.initial;
    final state = widget.state;
    final myId = state.currentMember?['id']?.toString() ?? '';
    final status = normalizeHomeworkStatus(_status);
    String? submittedAt = init?.submittedAt;
    if (status == kHomeworkStatusPending) {
      submittedAt = null;
    } else if (submittedAt == null || submittedAt.isEmpty) {
      submittedAt = DateTime.now().toIso8601String();
    }
    final row = <String, dynamic>{
      'id': init?.id.isNotEmpty == true ? init!.id : const Uuid().v4(),
      'owner_id': init?.ownerId.isNotEmpty == true ? init!.ownerId : myId,
      'course_id': _courseId.isEmpty ? null : _courseId,
      'title': _titleCtrl.text.trim(),
      'description': _descCtrl.text.trim(),
      'due_date': _dueDate,
      'due_time': _dueTime,
      'submit_status': status,
      'resource_url': normalizeHomeworkUrl(_urlCtrl.text),
      'submitted_at': submittedAt,
    };
    await state.upsertLocalResource('homework', row);
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final init = widget.initial;
    final courseOptions = <AppDropdownOption<String>>[
      const AppDropdownOption<String>(value: '', label: '不关联课程'),
    ];
    final seen = <String>{};
    for (final c in widget.state.myCourses) {
      final id = (c['id'] ?? '').toString();
      if (id.isEmpty || !seen.add(id)) continue;
      final name = (c['name'] ?? '').toString().trim();
      courseOptions.add(
        AppDropdownOption<String>(
          value: id,
          label: name.isEmpty ? '未命名课程' : name,
          icon: Icons.menu_book_outlined,
        ),
      );
    }
    if (init != null &&
        init.courseId.isNotEmpty &&
        !seen.contains(init.courseId)) {
      courseOptions.add(
        AppDropdownOption<String>(
          value: init.courseId,
          label: init.courseName.isEmpty
              ? init.courseId
              : '${init.courseName}（原课程）',
          icon: Icons.menu_book_outlined,
        ),
      );
    }
    if (!courseOptions.any((o) => o.value == _courseId)) {
      courseOptions.add(
        AppDropdownOption<String>(
          value: _courseId,
          label: _courseId.isEmpty ? '不关联课程' : _courseId,
        ),
      );
    }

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
                        init == null ? '布置作业' : '编辑作业',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('homework-form-close'),
                      tooltip: '关闭',
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(context).pop(false),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                TextFormField(
                  key: const ValueKey('homework-title-field'),
                  controller: _titleCtrl,
                  autofocus: init == null,
                  maxLength: 80,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '作业标题 *',
                    hintText: '例如：高数第七章习题',
                    counterText: '',
                  ),
                  validator: (v) =>
                      (v ?? '').trim().isEmpty ? '请填写作业标题' : null,
                ),
                const SizedBox(height: 8),
                AppDropdownField<String>(
                  key: const ValueKey('homework-course-field'),
                  label: '课程',
                  value: _courseId,
                  hint: '不关联课程',
                  items: courseOptions,
                  prefixIcon: Icons.menu_book_outlined,
                  onChanged: (v) => setState(() => _courseId = v ?? ''),
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: AppDatePickerField(
                        key: const ValueKey('homework-due-date'),
                        label: '截止日期',
                        value: _dueDate,
                        hint: '不设截止日期',
                        clearable: _dueDate != null,
                        firstDate: DateTime(2000, 1, 1),
                        lastDate: DateTime(2100, 12, 31),
                        onChanged: (v) => setState(() => _dueDate = v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('homework-due-time'),
                        label: '截止时刻（可选）',
                        value: _dueTime,
                        hint: '默认 23:59',
                        clearable: _dueTime != null,
                        onChanged: (v) => setState(() => _dueTime = v),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  key: const ValueKey('homework-status-field'),
                  initialValue: _status,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '提交状态'),
                  items: [
                    for (final s in const [
                      kHomeworkStatusPending,
                      kHomeworkStatusSubmitted,
                      kHomeworkStatusGraded,
                    ])
                      DropdownMenuItem<String>(
                        value: s,
                        child: Text(homeworkStatusLabel(s)),
                      ),
                  ],
                  onChanged: (v) => setState(
                    () => _status = normalizeHomeworkStatus(v),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const ValueKey('homework-url-field'),
                  controller: _urlCtrl,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '资料链接（可选）',
                    hintText: 'https://',
                  ),
                  validator: (v) {
                    final s = (v ?? '').trim();
                    if (s.isEmpty) return null;
                    return isValidHomeworkUrl(s)
                        ? null
                        : '链接仅支持 http:// 或 https:// 开头的地址';
                  },
                ),
                const SizedBox(height: 4),
                TextFormField(
                  key: const ValueKey('homework-desc-field'),
                  controller: _descCtrl,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    hintText: '作业要求、提交方式等',
                  ),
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
                      key: const ValueKey('homework-save'),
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
