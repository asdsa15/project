// ignore_for_file: deprecated_member_use
// 家庭空闲（E1）入口：约定列表 + 发起表单。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'family_availability_detail_page.dart';
import 'family_availability_support.dart';

class FamilyAvailabilityPage extends StatefulWidget {
  const FamilyAvailabilityPage({super.key, required this.state});

  final AppState state;

  @override
  State<FamilyAvailabilityPage> createState() => _FamilyAvailabilityPageState();
}

class _FamilyAvailabilityPageState extends State<FamilyAvailabilityPage> {
  late final FamilyAvailabilityApi _api = FamilyAvailabilityApi(widget.state);

  List<FaPoll> _polls = const <FaPoll>[];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool showSpinner = false}) async {
    if (showSpinner && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final polls = await _api.listPolls();
      if (!mounted) return;
      setState(() {
        _polls = polls;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final message = faErrorText(e);
      setState(() {
        _loading = false;
        if (_polls.isEmpty) _error = message;
      });
      if (_polls.isNotEmpty) _toast('刷新失败：$message');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openCreate() async {
    final created = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => FamilyAvailabilityCreatePage(state: widget.state),
      ),
    );
    if (!mounted) return;
    if (created == true) {
      _toast('已发起空闲约定');
      await _load();
    }
  }

  Future<void> _openDetail(String pollId) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) =>
            FamilyAvailabilityDetailPage(state: widget.state, pollId: pollId),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭空闲'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => _load(showSpinner: true),
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _openCreate,
        icon: const Icon(Icons.add_rounded),
        label: const Text('发起空闲'),
      ),
      body: RefreshIndicator(
        onRefresh: () => _load(),
        child: _buildBody(context, cs),
      ),
    );
  }

  Widget _buildBody(BuildContext context, ColorScheme cs) {
    if (_loading && _polls.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _polls.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 110, 16, 32),
        children: <Widget>[
          FaErrorView(
            message: _error!,
            onRetry: () => _load(showSpinner: true),
          ),
        ],
      );
    }
    if (_polls.isEmpty) {
      return _buildEmpty(context, cs);
    }
    return ListView.separated(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 112),
      itemCount: _polls.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) => _pollCard(context, _polls[index]),
    );
  }

  Widget _buildEmpty(BuildContext context, ColorScheme cs) {
    final theme = Theme.of(context);
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(28, 72, 28, 120),
      children: <Widget>[
        Icon(
          Icons.event_available_rounded,
          size: 64,
          color: cs.primary.withValues(alpha: 0.75),
        ),
        const SizedBox(height: 16),
        Text(
          '还没有家庭空闲约定',
          textAlign: TextAlign.center,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '发起一个约定，选好参与成员和日期范围。大家只需公开忙/闲时段，系统会找出共同空闲的时间。',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 20),
        Center(
          child: FilledButton.icon(
            onPressed: _openCreate,
            icon: const Icon(Icons.add_rounded),
            label: const Text('发起空闲约定'),
          ),
        ),
        const SizedBox(height: 24),
        Text(
          '只有被选中的家人会收到邀请；对方本人同意参与后，才会公开忙/闲并计入共同空闲。未参与成员的日程不会出现在这里。',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
      ],
    );
  }

  Widget _line(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 15, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: cs.onSurfaceVariant, height: 1.35),
          ),
        ),
      ],
    );
  }

  Widget _pollCard(BuildContext context, FaPoll poll) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final selectedSlot = poll.selectedSlot;
    final myInvitation = poll.myInvitation;
    final stale =
        myInvitation != null &&
        myInvitation.isAccepted &&
        myInvitation.needsReconfirm;
    final roleText = poll.isCreator
        ? '我发起的'
        : (myInvitation != null && myInvitation.isPending
              ? '邀请我的 · 待我确认'
              : '邀请我的');
    return FaCard(
      onTap: () => _openDetail(poll.id),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  poll.displayTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FaStatusChip(
                label: faPollStatusLabel(poll.status),
                color: faPollStatusColor(poll.status),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _line(
            context,
            Icons.date_range_rounded,
            '${poll.dateFrom} 至 ${poll.dateTo} · 每次 ${faDuration(poll.durationMinutes)}',
          ),
          const SizedBox(height: 4),
          _line(
            context,
            Icons.group_outlined,
            '${poll.participantCount} 位参与 · 每日 ${faWindowLabel(poll.earliestTime, poll.latestTime)}',
          ),
          if (selectedSlot != null) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: kSuccess.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: <Widget>[
                  const Icon(
                    Icons.event_available_rounded,
                    size: 17,
                    color: kSuccess,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已约 ${selectedSlot.dateTimeLabel}',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (stale) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                const Icon(
                  Icons.warning_amber_rounded,
                  size: 17,
                  color: kWarning,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '安排有变化，需要重新确认',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kWarning,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Icon(
                poll.isCreator
                    ? Icons.person_outline_rounded
                    : Icons.mail_outline_rounded,
                size: 15,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  roleText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: cs.onSurfaceVariant,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 发起空闲约定
// ---------------------------------------------------------------------------

class FamilyAvailabilityCreatePage extends StatefulWidget {
  const FamilyAvailabilityCreatePage({super.key, required this.state});

  final AppState state;

  @override
  State<FamilyAvailabilityCreatePage> createState() =>
      _FamilyAvailabilityCreatePageState();
}

class _FamilyAvailabilityCreatePageState
    extends State<FamilyAvailabilityCreatePage> {
  late final FamilyAvailabilityApi _api = FamilyAvailabilityApi(widget.state);
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _durationCtrl = TextEditingController(text: '60');
  final TextEditingController _idsCtrl = TextEditingController();
  final Set<String> _selectedIds = <String>{};

  List<Map<String, dynamic>> _members = const <Map<String, dynamic>>[];
  bool _loadingMembers = true;
  String? _membersError;

  late DateTime _start;
  late DateTime _end;
  bool _limitWindow = false;
  TimeOfDay _earliest = const TimeOfDay(hour: 9, minute: 0);
  TimeOfDay _latest = const TimeOfDay(hour: 21, minute: 0);
  bool _submitting = false;

  String get _myId =>
      widget.state.currentMember?['id']?.toString().trim() ?? '';

  @override
  void initState() {
    super.initState();
    _start = faDateOnly(DateTime.now());
    _end = _start.add(const Duration(days: 7));
    _members = _initialMembers();
    if (_members.isNotEmpty) {
      _loadingMembers = false;
      if (_myId.isNotEmpty && _members.any((m) => _memberId(m) == _myId)) {
        _selectedIds.add(_myId);
      }
    } else {
      _fetchMembers();
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _durationCtrl.dispose();
    _idsCtrl.dispose();
    super.dispose();
  }

  String _memberId(Map<String, dynamic> member) =>
      (member['id']?.toString() ?? '').trim();

  String _memberName(Map<String, dynamic> member) {
    final name = (member['name']?.toString() ?? '').trim();
    return name.isEmpty ? '家人' : name;
  }

  List<Map<String, dynamic>> _initialMembers() {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final member in widget.state.familyMembers) {
      final id = _memberId(member);
      if (id.isEmpty || !seen.add(id)) continue;
      out.add(member);
    }
    final me = widget.state.currentMember;
    final myId = _myId;
    if (me != null && myId.isNotEmpty && seen.add(myId)) {
      out.insert(0, me);
    }
    return out;
  }

  Future<void> _fetchMembers() async {
    try {
      final fetched = await widget.state.client.listFamilyMembers();
      if (!mounted) return;
      final merged = <String, Map<String, dynamic>>{};
      for (final member in fetched) {
        final id = _memberId(member);
        if (id.isNotEmpty) merged[id] = member;
      }
      final list = merged.values.toList(growable: false);
      setState(() {
        _members = list;
        _loadingMembers = false;
        _membersError = null;
        if (list.isNotEmpty &&
            _myId.isNotEmpty &&
            list.any((m) => _memberId(m) == _myId)) {
          _selectedIds.add(_myId);
        }
        if (list.isEmpty) {
          if (_myId.isNotEmpty && _idsCtrl.text.trim().isEmpty) {
            _idsCtrl.text = _myId;
          }
          _membersError = '未能读取家庭成员列表，可直接填写成员 ID';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingMembers = false;
        if (_myId.isNotEmpty && _idsCtrl.text.trim().isEmpty) {
          _idsCtrl.text = _myId;
        }
        _membersError = '读取成员列表失败，可直接填写成员 ID';
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _pickStart() async {
    final today = faDateOnly(DateTime.now());
    final initial = _start.isBefore(today) ? today : _start;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: today,
      lastDate: today.add(const Duration(days: 365)),
      helpText: '选择开始日期',
    );
    if (picked == null || !mounted) return;
    final start = faDateOnly(picked);
    setState(() {
      _start = start;
      if (_end.isBefore(_start)) _end = _start;
      final maxEnd = _start.add(const Duration(days: 30));
      if (_end.isAfter(maxEnd)) _end = maxEnd;
    });
  }

  Future<void> _pickEnd() async {
    final minEnd = _start;
    final maxEnd = _start.add(const Duration(days: 30));
    var initial = _end;
    if (initial.isBefore(minEnd)) initial = minEnd;
    if (initial.isAfter(maxEnd)) initial = maxEnd;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: minEnd,
      lastDate: maxEnd,
      helpText: '选择结束日期',
    );
    if (picked == null || !mounted) return;
    setState(() => _end = faDateOnly(picked));
  }

  Future<void> _pickEarliest() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: _earliest,
    );
    if (picked == null || !mounted) return;
    setState(() => _earliest = picked);
  }

  Future<void> _pickLatest() async {
    final picked = await showTimePicker(context: context, initialTime: _latest);
    if (picked == null || !mounted) return;
    setState(() => _latest = picked);
  }

  void _setDuration(int minutes) {
    if (_submitting) return;
    setState(() => _durationCtrl.text = '$minutes');
  }

  String? _durationValidator(String? value) {
    final n = int.tryParse((value ?? '').trim());
    if (n == null) return '请输入分钟数';
    if (n < 15 || n > 720) return '需为 15–720 分钟';
    return null;
  }

  List<String> _manualIds() {
    return _idsCtrl.text
        .split(RegExp(r'[\s,，;；]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
  }

  Future<void> _submit() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    final formValid = _formKey.currentState?.validate() ?? false;
    final ids = _members.isNotEmpty
        ? _selectedIds.toList(growable: false)
        : _manualIds();
    final duration = int.tryParse(_durationCtrl.text.trim());
    final rangeDays = _end.difference(_start).inDays;
    final windowMinutes = faMinutesOf(_latest) - faMinutesOf(_earliest);

    String? error;
    if (ids.isEmpty) {
      error = '请至少选择一位参与成员';
    } else if (duration == null || duration < 15 || duration > 720) {
      error = '所需时长需为 15–720 分钟';
    } else if (rangeDays < 0 || rangeDays > 30) {
      error = '日期范围最多 31 天';
    } else if (_limitWindow) {
      if (windowMinutes <= 0) {
        error = '每日结束时间需晚于开始时间';
      } else if (duration > windowMinutes) {
        error = '所需时长不能超过每天的可用时段';
      }
    }
    if (error != null) {
      _toast(error);
      return;
    }
    if (!formValid || duration == null) return;

    setState(() => _submitting = true);
    try {
      await _api.createPoll(
        title: _titleCtrl.text.trim(),
        memberIds: ids,
        dateFrom: faYmd(_start),
        dateTo: faYmd(_end),
        durationMinutes: duration,
        earliestTime: _limitWindow ? faHm(_earliest) : null,
        latestTime: _limitWindow ? faHm(_latest) : null,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _submitting = false);
      _toast(faErrorText(e));
    }
  }

  Widget _sectionTitle(BuildContext context, String title, {String? hint}) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                hint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _pickerField(
    BuildContext context, {
    required String label,
    required String value,
    VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: InputDecorator(
        isEmpty: false,
        decoration: InputDecoration(
          labelText: label,
          enabled: onTap != null,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 14,
          ),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
        ),
        child: Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium,
        ),
      ),
    );
  }

  Widget _buildMemberPicker(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (_loadingMembers) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: <Widget>[
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text(
              '正在读取家庭成员…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    if (_members.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_membersError != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                _membersError!,
                style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
              ),
            ),
          TextFormField(
            controller: _idsCtrl,
            enabled: !_submitting,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: '成员 ID',
              hintText: '用逗号或空格分隔，例如 id1, id2',
              helperText: '未能读取成员列表，可直接填写成员 ID；只有填写的成员会参与',
              helperMaxLines: 2,
              border: OutlineInputBorder(),
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: _members
              .map((member) {
                final id = _memberId(member);
                final name = _memberName(member);
                final isMe = id == _myId;
                final selected = _selectedIds.contains(id);
                return FilterChip(
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 220),
                    child: Text(
                      isMe ? '$name（我）' : name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  selected: selected,
                  onSelected: _submitting || id.isEmpty
                      ? null
                      : (value) {
                          setState(() {
                            if (value) {
                              _selectedIds.add(id);
                            } else {
                              _selectedIds.remove(id);
                            }
                          });
                        },
                );
              })
              .toList(growable: false),
        ),
        const SizedBox(height: 6),
        Text(
          '已选 ${_selectedIds.length} 位',
          style: theme.textTheme.bodySmall?.copyWith(
            color: _selectedIds.isEmpty ? kWarning : cs.onSurfaceVariant,
            fontWeight: _selectedIds.isEmpty ? FontWeight.w600 : null,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final durationValue = int.tryParse(_durationCtrl.text.trim());
    final windowMinutes = faMinutesOf(_latest) - faMinutesOf(_earliest);
    final windowInvalid = _limitWindow && windowMinutes <= 0;
    final durationExceedsWindow =
        _limitWindow &&
        windowMinutes > 0 &&
        durationValue != null &&
        durationValue > windowMinutes;
    final selectedDuration = _durationCtrl.text.trim();

    return PopScope(
      canPop: !_submitting,
      child: Scaffold(
        appBar: AppBar(title: const Text('发起空闲约定')),
        body: SafeArea(
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: <Widget>[
                Text(
                  '选一个大家都方便的时间',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '只有你选中的家人会被邀请；对方本人同意参与后才会公开忙/闲并计入共同空闲。系统只返回聚合的忙/闲与共同空闲时段，不会展示任何班次详情。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _titleCtrl,
                  enabled: !_submitting,
                  maxLength: 60,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '标题（可选）',
                    hintText: '例如：周末一起看电影',
                    border: OutlineInputBorder(),
                    counterText: '',
                  ),
                ),
                _sectionTitle(
                  context,
                  '参与成员',
                  hint: '只邀请你选中的家人；对方本人同意后才会公开忙闲并计入共同空闲，未选中的成员不参与。',
                ),
                _buildMemberPicker(context),
                _sectionTitle(context, '日期范围', hint: '最多 31 天；只会在这个范围内寻找空闲。'),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: _pickerField(
                        context,
                        label: '开始日期',
                        value: faYmd(_start),
                        onTap: _submitting ? null : _pickStart,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _pickerField(
                        context,
                        label: '结束日期',
                        value: faYmd(_end),
                        onTap: _submitting ? null : _pickEnd,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '共 ${_end.difference(_start).inDays + 1} 天',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                _sectionTitle(context, '每次需要多久', hint: '按分钟计算，可选 15–720 分钟。'),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final minutes in const <int>[30, 60, 90, 120])
                      ChoiceChip(
                        label: Text(faDurationCompact(minutes)),
                        selected: selectedDuration == '$minutes',
                        onSelected: _submitting
                            ? null
                            : (_) => _setDuration(minutes),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _durationCtrl,
                  enabled: !_submitting,
                  keyboardType: TextInputType.number,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  maxLength: 3,
                  textInputAction: TextInputAction.done,
                  validator: _durationValidator,
                  onChanged: (_) {
                    if (mounted) setState(() {});
                  },
                  decoration: const InputDecoration(
                    labelText: '所需时长（分钟）',
                    suffixText: '分钟',
                    border: OutlineInputBorder(),
                    counterText: '',
                  ),
                ),
                if (durationExceedsWindow)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '所需时长不能超过每天的可用时段（$windowMinutes 分钟）',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.error,
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('限定每天的时段'),
                  subtitle: Text(
                    _limitWindow
                        ? '每天只在 ${faHm(_earliest)}–${faHm(_latest)} 内寻找空闲'
                        : '不限定（按全天 00:00–24:00 计算）',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: windowInvalid ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                  value: _limitWindow,
                  onChanged: _submitting
                      ? null
                      : (value) => setState(() => _limitWindow = value),
                ),
                if (_limitWindow) ...<Widget>[
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: _pickerField(
                          context,
                          label: '最早时间',
                          value: faHm(_earliest),
                          onTap: _submitting ? null : _pickEarliest,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _pickerField(
                          context,
                          label: '最晚时间',
                          value: faHm(_latest),
                          onTap: _submitting ? null : _pickLatest,
                        ),
                      ),
                    ],
                  ),
                  if (windowInvalid)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '结束时间需晚于开始时间',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.error,
                        ),
                      ),
                    ),
                ],
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: _submitting || _loadingMembers ? null : _submit,
                  icon: _submitting
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.onPrimary,
                          ),
                        )
                      : const Icon(Icons.send_rounded, size: 18),
                  label: Text(_submitting ? '正在发起…' : '发起并收集空闲'),
                ),
                const SizedBox(height: 8),
                Text(
                  '发起后，其他参与成员需要本人在约定详情中同意参与（你默认同意自己的邀请）。随后可计算最多 3 个候选时段，再选定一个邀请大家确认。',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
