// v2.3 §10.4 学生 · 课程资料库（本机分成员存储）。
//
// 按课程归档链接 / 笔记 / 资料文本，支持搜索、按类型与课程筛选、复制、打开链接、
// 编辑与删除。数据仅保存在当前成员本机（PopulationStore），切换成员/账号自动隔离。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/app_state.dart';
import '../../services/population_store.dart';
import '../../utils/population_utils.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'planner_common.dart';

class CourseMaterialsPage extends StatefulWidget {
  const CourseMaterialsPage({super.key, required this.state, this.store});

  final AppState state;
  final PopulationStore? store;

  @override
  State<CourseMaterialsPage> createState() => _CourseMaterialsPageState();
}

class _CourseMaterialsPageState extends State<CourseMaterialsPage> {
  late PopulationStore _store;
  bool _ownsStore = false;
  final TextEditingController _searchCtrl = TextEditingController();
  String _kind = 'all';
  String _courseId = '';
  String _query = '';
  String _activeStorageKey = '';
  bool _formOpen = false;

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? PopulationStore(widget.state);
    _ownsStore = widget.store == null;
    _activeStorageKey = _store.storageKey;
    _store.addListener(_onStoreChanged);
    _store.ensureLoaded();
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    _searchCtrl.dispose();
    if (_ownsStore) _store.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    final nextKey = _store.storageKey;
    if (nextKey == _activeStorageKey) return;
    _activeStorageKey = nextKey;
    if (!mounted) return;
    _searchCtrl.clear();
    setState(() {
      _kind = 'all';
      _courseId = '';
      _query = '';
    });
  }

  void _clearFilters() {
    _searchCtrl.clear();
    setState(() {
      _kind = 'all';
      _courseId = '';
      _query = '';
    });
  }

  Map<String, String> _courseNames() {
    final map = <String, String>{};
    for (final c in widget.state.myCourses) {
      final id = (c['id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      map[id] = (c['name'] ?? '').toString().trim();
    }
    return map;
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    if (_formOpen) return;
    _formOpen = true;
    final openedStorageKey = _store.storageKey;
    Map<String, dynamic>? draft;
    try {
      draft = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (_) => _CourseMaterialFormDialog(
          state: widget.state,
          store: _store,
          expectedStorageKey: openedStorageKey,
          existing: existing,
        ),
      );
    } finally {
      _formOpen = false;
    }
    if (draft == null || !mounted) return;
    // 切号或切换账号分区后，不能把旧成员草稿写入新成员。
    if (_store.storageKey != openedStorageKey) return;
    if (existing == null) {
      await _store.add(PopulationStore.collectionCourseMaterials, draft);
      if (mounted) plannerSnack(context, '已添加课程资料');
    } else {
      final id = (existing['id'] ?? '').toString();
      await _store.update(
        PopulationStore.collectionCourseMaterials,
        id,
        draft,
      );
      if (mounted) plannerSnack(context, '已保存修改');
    }
  }

  Future<void> _delete(Map<String, dynamic> row) async {
    final ok = await plannerConfirm(
      context,
      title: '删除资料',
      message: '确定删除「${row['title'] ?? '资料'}」吗？',
    );
    if (!ok) return;
    await _store.remove(
      PopulationStore.collectionCourseMaterials,
      (row['id'] ?? '').toString(),
    );
    if (mounted) plannerSnack(context, '已删除资料');
  }

  Future<void> _copy(Map<String, dynamic> row) async {
    final content = (row['content'] ?? '').toString();
    if (content.trim().isEmpty) {
      plannerSnack(context, '没有可复制的内容', error: true);
      return;
    }
    await Clipboard.setData(ClipboardData(text: content));
    if (mounted) plannerSnack(context, '已复制到剪贴板');
  }

  Future<void> _openLink(Map<String, dynamic> row) async {
    final raw = (row['content'] ?? '').toString().trim();
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      plannerSnack(context, '仅支持打开 http/https 链接', error: true);
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) plannerSnack(context, '无法打开链接', error: true);
    } catch (_) {
      if (mounted) plannerSnack(context, '无法打开链接', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[widget.state, _store]),
      builder: (context, _) {
        final courseNames = _courseNames();
        final all = _store
            .items(PopulationStore.collectionCourseMaterials)
            .map((r) {
          final copy = Map<String, dynamic>.from(r);
          final cid = (copy['course_id'] ?? '').toString();
          if ((copy['course_name'] ?? '').toString().trim().isEmpty &&
              courseNames[cid] != null) {
            copy['course_name'] = courseNames[cid];
          }
          return copy;
        }).toList();
        final filtered = filterCourseMaterials(
          all,
          kind: _kind,
          courseId: _courseId,
          query: _query,
        );
        final hasCourses = courseNames.isNotEmpty;
        final courseOptions = <AppDropdownOption<String>>[
          const AppDropdownOption<String>(value: '', label: '全部课程'),
          for (final e in courseNames.entries)
            AppDropdownOption<String>(
              value: e.key,
              label: e.value.isEmpty ? '未命名课程' : e.value,
              icon: Icons.menu_book_outlined,
            ),
        ];
        return Scaffold(
          key: const ValueKey('course-materials-page'),
          appBar: AppBar(title: const Text('课程资料库')),
          floatingActionButton: all.isEmpty
              ? null
              : FloatingActionButton.extended(
                  key: const ValueKey('course-materials-add'),
                  onPressed: () => _openForm(),
                  icon: const Icon(Icons.add),
                  label: const Text('添加资料'),
                ),
          body: all.isEmpty
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(16, 48, 16, 32),
                  children: [
                    Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_copy_outlined,
                            size: 44,
                            color: cs.onSurfaceVariant,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '还没有课程资料',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '仅保存在本人这台设备，切换成员或账号不会显示别人的资料。',
                            key: const ValueKey('course-materials-empty-note'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.icon(
                            key: const ValueKey('course-materials-add-first'),
                            onPressed: () => _openForm(),
                            icon: const Icon(Icons.add),
                            label: const Text('添加第一份资料'),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
                  children: [
                    TextField(
                      key: const ValueKey('course-materials-search'),
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _query = v),
                      decoration: const InputDecoration(
                        hintText: '搜索标题 / 内容 / 笔记 / 课程',
                        prefixIcon: Icon(Icons.search_rounded, size: 20),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                _kindChip(cs, 'all', '全部'),
                                _kindChip(cs, 'link', '链接'),
                                _kindChip(cs, 'note', '笔记'),
                                _kindChip(cs, 'file', '资料文本'),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (hasCourses) ...[
                      const SizedBox(height: 8),
                      AppDropdownField<String>(
                        key: const ValueKey('course-materials-course-filter'),
                        label: '按课程筛选',
                        value: _courseId,
                        hint: '全部课程',
                        items: courseOptions,
                        clearable: _courseId.isNotEmpty,
                        prefixIcon: Icons.menu_book_outlined,
                        onChanged: (v) => setState(() => _courseId = v ?? ''),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      '共 ${all.length} 条 · 当前显示 ${filtered.length} 条（仅保存在本人这台设备）',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 6),
                    if (filtered.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 32),
                        child: Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '没有符合条件的资料',
                                style: TextStyle(color: cs.onSurfaceVariant),
                              ),
                              const SizedBox(height: 10),
                              OutlinedButton(
                                key: const ValueKey(
                                  'course-materials-clear-filters',
                                ),
                                onPressed: _clearFilters,
                                child: const Text('清空筛选'),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      for (final row in filtered) _buildCard(cs, row),
                    const SizedBox(height: 8),
                    const PlannerNote(
                      '仅保存在本人这台设备；切换成员或账号后不会显示别人的资料，也不会上传服务器。',
                    ),
                  ],
                ),
        );
      },
    );
  }

  Widget _kindChip(ColorScheme cs, String value, String label) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        key: ValueKey('course-materials-kind-$value'),
        label: Text(label),
        selected: _kind == value,
        visualDensity: VisualDensity.compact,
        onSelected: (_) => setState(() => _kind = value),
      ),
    );
  }

  Widget _buildCard(ColorScheme cs, Map<String, dynamic> row) {
    final id = (row['id'] ?? '').toString();
    final kind = (row['kind'] ?? 'note').toString();
    final title = (row['title'] ?? '').toString().trim();
    final courseName = (row['course_name'] ?? '').toString().trim();
    final content = (row['content'] ?? '').toString().trim();
    final note = (row['note'] ?? '').toString().trim();
    final created = popParseDate(row['created_at']);
    return Card(
      key: ValueKey('course-material-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title.isEmpty ? '未命名资料' : title,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    courseMaterialKindLabel(kind),
                    key: ValueKey('course-material-kind-$id'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 2,
              children: [
                if (courseName.isNotEmpty)
                  Text(
                    '课程：$courseName',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                if (created != null)
                  Text(
                    '创建于 ${popYmd(created)}',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
              ],
            ),
            if (content.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  content,
                  maxLines: kind == 'note' ? 4 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.35,
                    color: cs.onSurface,
                  ),
                ),
              ),
            if (note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('course-material-copy-$id'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => _copy(row),
                  child: const Text('复制'),
                ),
                if (kind == 'link')
                  TextButton(
                    key: ValueKey('course-material-open-$id'),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => _openLink(row),
                    child: const Text('打开链接'),
                  ),
                TextButton(
                  key: ValueKey('course-material-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: row),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('course-material-delete-$id'),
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

class _CourseMaterialFormDialog extends StatefulWidget {
  const _CourseMaterialFormDialog({
    required this.state,
    required this.store,
    required this.expectedStorageKey,
    this.existing,
  });

  final AppState state;
  final PopulationStore store;
  final String expectedStorageKey;
  final Map<String, dynamic>? existing;

  @override
  State<_CourseMaterialFormDialog> createState() =>
      _CourseMaterialFormDialogState();
}

class _CourseMaterialFormDialogState extends State<_CourseMaterialFormDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _contentCtrl;
  late final TextEditingController _noteCtrl;
  String _kind = 'link';
  String _courseId = '';
  String _error = '';
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleCtrl = TextEditingController(text: (e?['title'] ?? '').toString());
    _contentCtrl =
        TextEditingController(text: (e?['content'] ?? '').toString());
    _noteCtrl = TextEditingController(text: (e?['note'] ?? '').toString());
    final k = (e?['kind'] ?? 'link').toString();
    _kind = kCourseMaterialKindLabels.containsKey(k) ? k : 'link';
    _courseId = (e?['course_id'] ?? '').toString();
    widget.store.addListener(_onIdentityChanged);
  }

  @override
  void dispose() {
    widget.store.removeListener(_onIdentityChanged);
    _titleCtrl.dispose();
    _contentCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  void _onIdentityChanged() {
    if (_closing || !mounted) return;
    if (widget.store.storageKey != widget.expectedStorageKey) {
      _cancel();
    }
  }

  void _cancel() {
    if (_closing) return;
    _closing = true;
    Navigator.of(context).pop();
  }

  String? _courseNameOf(String id) {
    for (final c in widget.state.myCourses) {
      if ((c['id'] ?? '').toString() == id) {
        return (c['name'] ?? '').toString().trim();
      }
    }
    return null;
  }

  void _submit() {
    if (_closing) return;
    if (widget.store.storageKey != widget.expectedStorageKey) {
      _cancel();
      return;
    }
    final title = _titleCtrl.text.trim();
    final content = _contentCtrl.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '请填写资料标题');
      return;
    }
    if (_kind == 'link') {
      final uri = Uri.tryParse(content);
      if (uri == null ||
          !(uri.scheme == 'http' || uri.scheme == 'https') ||
          uri.host.isEmpty) {
        setState(() => _error = '链接仅支持 http:// 或 https:// 开头的地址');
        return;
      }
    } else if (content.isEmpty) {
      setState(() => _error = _kind == 'note' ? '请填写笔记内容' : '请填写资料文本');
      return;
    }
    final oldCourseId = (widget.existing?['course_id'] ?? '').toString();
    final oldCourseName =
        (widget.existing?['course_name'] ?? '').toString().trim();
    final courseName = _courseId.isEmpty
        ? ''
        : (_courseNameOf(_courseId) ??
            (_courseId == oldCourseId ? oldCourseName : ''));
    _closing = true;
    Navigator.of(context).pop(<String, dynamic>{
      if (widget.existing?['id'] != null) 'id': widget.existing!['id'],
      'title': title,
      'kind': _kind,
      'course_id': _courseId.isEmpty ? null : _courseId,
      'course_name': courseName,
      'content': content,
      'note': _noteCtrl.text.trim(),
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
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      title: Text(widget.existing == null ? '添加课程资料' : '编辑课程资料'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const ValueKey('course-material-form-title'),
            controller: _titleCtrl,
            decoration: const InputDecoration(labelText: '标题 *'),
          ),
          const SizedBox(height: 10),
          AppDropdownField<String>(
            key: const ValueKey('course-material-form-kind'),
            label: '类型',
            value: _kind,
            items: [
              for (final e in kCourseMaterialKindLabels.entries)
                AppDropdownOption<String>(value: e.key, label: e.value),
            ],
            onChanged: (v) => setState(() => _kind = v ?? 'link'),
          ),
          if (options.length > 1) ...[
            const SizedBox(height: 10),
            AppDropdownField<String>(
              key: const ValueKey('course-material-form-course'),
              label: '关联课程',
              value: _courseId,
              hint: '不关联课程',
              items: options,
              clearable: _courseId.isNotEmpty,
              prefixIcon: Icons.menu_book_outlined,
              onChanged: (v) => setState(() => _courseId = v ?? ''),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('course-material-form-content'),
            controller: _contentCtrl,
            maxLines: _kind == 'link' ? 1 : 5,
            minLines: 1,
            keyboardType:
                _kind == 'link' ? TextInputType.url : TextInputType.multiline,
            decoration: InputDecoration(
              labelText: _kind == 'link'
                  ? '链接地址（http/https）*'
                  : (_kind == 'note' ? '笔记内容 *' : '资料文本 / 摘录 *'),
              hintText: _kind == 'link' ? 'https://' : null,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('course-material-form-note'),
            controller: _noteCtrl,
            maxLines: 2,
            decoration: const InputDecoration(labelText: '备注（选填）'),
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
      actions: [
        TextButton(
          key: const ValueKey('course-material-form-cancel'),
          onPressed: _closing ? null : _cancel,
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('course-material-form-save'),
          onPressed: _closing ? null : _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
