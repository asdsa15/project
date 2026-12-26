// ignore_for_file: deprecated_member_use
// E2 行前准备：导入/编辑车票行程的底部弹层（预览计划 + 确认导入）。
import 'package:flutter/material.dart';

import '../../services/app_state.dart';
import 'trip_prep_api.dart';
import 'trip_prep_widgets.dart';

Future<Map<String, dynamic>?> showTripImportSheet(
  BuildContext context, {
  required AppState state,
  required TripPrepApi api,
}) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) =>
        _TripImportSheet(state: state, api: api),
  );
}

String _memberIdOf(Map<String, dynamic> member) =>
    asText(member['id'], asText(member['member_id']));

String _memberNameOf(Map<String, dynamic> member, String id) {
  final name = asText(member['name']);
  if (name.isNotEmpty) return name;
  return asText(member['nickname'], id);
}

class _TripImportSheet extends StatefulWidget {
  const _TripImportSheet({required this.state, required this.api});

  final AppState state;
  final TripPrepApi api;

  @override
  State<_TripImportSheet> createState() => _TripImportSheetState();
}

class _TripImportSheetState extends State<_TripImportSheet> {
  late final TextEditingController _ticketNo;
  late final TextEditingController _sourceKey;
  late final TextEditingController _city;
  late final TextEditingController _province;
  late final TextEditingController _country;
  late final TextEditingController _departure;
  late final TextEditingController _returnDate;
  late final TextEditingController _notes;

  final GlobalKey _previewKey = GlobalKey();
  final Set<String> _participantIds = <String>{};
  String _template = 'general';
  String _visibility = 'self';
  Map<String, dynamic>? _preview;
  String? _formError;
  bool _previewBusy = false;
  bool _createBusy = false;

  bool get _busy => _previewBusy || _createBusy;
  bool get _existingPreview => asBool(_preview?['existing']);

  @override
  void initState() {
    super.initState();
    _ticketNo = TextEditingController();
    _sourceKey = TextEditingController();
    _city = TextEditingController();
    _province = TextEditingController();
    _country = TextEditingController();
    _departure = TextEditingController();
    _returnDate = TextEditingController();
    _notes = TextEditingController();
    _fillDemo();
  }

  @override
  void dispose() {
    _ticketNo.dispose();
    _sourceKey.dispose();
    _city.dispose();
    _province.dispose();
    _country.dispose();
    _departure.dispose();
    _returnDate.dispose();
    _notes.dispose();
    super.dispose();
  }

  /// 预填一张“返程已过”的演示车票，导入后即可体验旅后整理。
  void _fillDemo() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    _ticketNo.text = 'G1234';
    _sourceKey.clear();
    _city.text = '成都';
    _province.text = '四川';
    _country.text = '中国';
    _departure.text = isoDate(today.subtract(const Duration(days: 12)));
    _returnDate.text = isoDate(today.subtract(const Duration(days: 8)));
    _notes.clear();
    _template = 'general';
    _visibility = 'self';
    _participantIds.clear();
    _preview = null;
    _formError = null;
  }

  void _onEdited(String _) {
    if (_preview == null && _formError == null) return;
    setState(() {
      _preview = null;
      _formError = null;
    });
  }

  bool _isValidDate(String value) =>
      RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value) &&
      DateTime.tryParse(value) != null;

  String? _validate() {
    if (_ticketNo.text.trim().isEmpty && _sourceKey.text.trim().isEmpty) {
      return '请至少填写车票号或自定义幂等键；同一标识重复导入只会更新同一条行程。';
    }
    if (_city.text.trim().isEmpty) return '请填写目的地城市。';
    final departure = _departure.text.trim();
    if (!_isValidDate(departure)) return '请选择出发日期。';
    final ret = _returnDate.text.trim();
    if (ret.isNotEmpty) {
      if (!_isValidDate(ret)) return '返程日期格式不正确，请重新选择。';
      if (ret.compareTo(departure) < 0) return '返程日期不能早于出发日期。';
    }
    return null;
  }

  Map<String, dynamic> _buildPayload() {
    final payload = <String, dynamic>{
      'city_name': _city.text.trim(),
      'departure_date': _departure.text.trim(),
      'template': _template,
      'visibility': _visibility,
    };
    final ticket = _ticketNo.text.trim();
    final source = _sourceKey.text.trim();
    final province = _province.text.trim();
    final country = _country.text.trim();
    final ret = _returnDate.text.trim();
    final notes = _notes.text.trim();
    if (ticket.isNotEmpty) payload['ticket_no'] = ticket;
    if (source.isNotEmpty) payload['source_key'] = source;
    if (province.isNotEmpty) payload['province'] = province;
    if (country.isNotEmpty) payload['country'] = country;
    if (ret.isNotEmpty) payload['return_date'] = ret;
    if (notes.isNotEmpty) payload['notes'] = notes;
    if (_visibility == 'family') {
      payload['participant_ids'] = _participantIds.toList(growable: false);
    }
    return payload;
  }

  Future<void> _runPreview() async {
    if (_busy) return;
    final error = _validate();
    if (error != null) {
      setState(() {
        _formError = error;
        _preview = null;
      });
      return;
    }
    setState(() {
      _previewBusy = true;
      _formError = null;
    });
    try {
      final res = await widget.api.previewImport(_buildPayload());
      if (!mounted) return;
      setState(() => _preview = res);
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealPreview());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _formError = describeTripPrepError(e);
        _preview = null;
      });
    } finally {
      if (mounted) setState(() => _previewBusy = false);
    }
  }

  Future<void> _runCreate() async {
    if (_busy) return;
    final error = _validate();
    if (error != null) {
      setState(() {
        _formError = error;
        _preview = null;
      });
      return;
    }
    setState(() {
      _createBusy = true;
      _formError = null;
    });
    try {
      final res = await widget.api.createTrip(_buildPayload());
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _createBusy = false;
        _formError = describeTripPrepError(e);
      });
    }
  }

  void _revealPreview() {
    if (!mounted) return;
    final ctx = _previewKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.08,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _pickDate({required bool isReturn}) async {
    if (_busy) return;
    final controller = isReturn ? _returnDate : _departure;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final first = DateTime(today.year - 2, today.month, today.day);
    final last = DateTime(today.year + 3, 12, 31);
    var initial = DateTime.tryParse(controller.text.trim()) ?? today;
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: isReturn ? '选择返程日期' : '选择出发日期',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (!mounted || picked == null) return;
    setState(() {
      controller.text = isoDate(picked);
      _preview = null;
      _formError = null;
    });
  }

  InputDecoration _decoration({
    required String label,
    String? hint,
    IconData? icon,
  }) => InputDecoration(
    labelText: label,
    hintText: hint,
    prefixIcon: icon == null ? null : Icon(icon),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final myId = asText(widget.state.currentMember?['id']);
    final otherMembers = <(String, String)>[];
    for (final m in widget.state.familyMembers) {
      final id = _memberIdOf(m);
      if (id.isEmpty || id == myId) continue;
      if (otherMembers.any((e) => e.$1 == id)) continue;
      otherMembers.add((id, _memberNameOf(m, id)));
    }
    final retFilled = _returnDate.text.trim().isNotEmpty;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.confirmation_number_outlined,
                    size: 22,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '导入车票 / 行程号',
                        style: ts.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '按出发日自动生成倒计时清单，重复导入只更新不重复',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TripPrepInfoBanner(
              icon: Icons.auto_awesome_outlined,
              tone: TripPrepBannerTone.secondary,
              title: '已预填演示车票（返程已过，可直接体验旅后整理）',
              message: '改成真实信息即可；同一票号或同一 source_key 重复导入只会更新同一条行程，不会重复建清单。',
              action: TextButton.icon(
                onPressed: _busy ? null : () => setState(_fillDemo),
                icon: const Icon(Icons.restart_alt_rounded, size: 18),
                label: const Text('一键填入示例'),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _ticketNo,
              enabled: !_busy,
              onChanged: _onEdited,
              textInputAction: TextInputAction.next,
              decoration: _decoration(
                label: '车票号 / 行程号',
                hint: '例如 G1234；同一票号重复导入只更新同一行程',
                icon: Icons.confirmation_number_outlined,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _city,
              enabled: !_busy,
              onChanged: _onEdited,
              textInputAction: TextInputAction.next,
              decoration: _decoration(
                label: '目的地城市（必填）',
                hint: '例如 成都；旅后候选会按它匹配照片说明与消费',
                icon: Icons.location_city_outlined,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _province,
                    enabled: !_busy,
                    onChanged: _onEdited,
                    textInputAction: TextInputAction.next,
                    decoration: _decoration(label: '省份（可选）'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _country,
                    enabled: !_busy,
                    onChanged: _onEdited,
                    textInputAction: TextInputAction.next,
                    decoration: _decoration(label: '国家（可选）'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _departure,
                    enabled: !_busy,
                    readOnly: true,
                    onTap: () => _pickDate(isReturn: false),
                    decoration: _decoration(
                      label: '出发日期（必填）',
                      icon: Icons.flight_takeoff_rounded,
                    ).copyWith(suffixIcon: const Icon(Icons.event_outlined)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _returnDate,
                    enabled: !_busy,
                    readOnly: true,
                    onTap: () => _pickDate(isReturn: true),
                    decoration:
                        _decoration(
                          label: '返程日期（可选）',
                          icon: Icons.flight_land_rounded,
                        ).copyWith(
                          suffixIcon: const Icon(Icons.event_outlined),
                          helperText: '留空则改期时自动顺延',
                        ),
                  ),
                ),
              ],
            ),
            if (retFilled)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _returnDate.clear();
                          _preview = null;
                          _formError = null;
                        }),
                  icon: const Icon(Icons.event_busy_outlined, size: 16),
                  label: const Text('清空返程日期'),
                ),
              ),
            const SizedBox(height: 12),
            InputDecorator(
              decoration: const InputDecoration(labelText: '清单模板'),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: _template,
                  isExpanded: true,
                  borderRadius: BorderRadius.circular(12),
                  items: const <DropdownMenuItem<String>>[
                    DropdownMenuItem<String>(
                      value: 'general',
                      child: Text('通用出行'),
                    ),
                    DropdownMenuItem<String>(
                      value: 'business',
                      child: Text('商务出差'),
                    ),
                    DropdownMenuItem<String>(
                      value: 'family',
                      child: Text('家庭出游'),
                    ),
                  ],
                  onChanged: _busy
                      ? null
                      : (String? value) {
                          if (value == null) return;
                          setState(() {
                            _template = value;
                            _preview = null;
                            _formError = null;
                          });
                        },
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '清单按出发前 7 天 / 3 天 / 1 天与出发当天生成；改期只移动未完成事项的到期日，已完成事项不动。',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '行程可见性',
              style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<String>(
                segments: const <ButtonSegment<String>>[
                  ButtonSegment<String>(
                    value: 'self',
                    icon: Icon(Icons.lock_outline_rounded, size: 18),
                    label: Text('仅自己'),
                  ),
                  ButtonSegment<String>(
                    value: 'family',
                    icon: Icon(Icons.group_outlined, size: 18),
                    label: Text('共享给同行'),
                  ),
                ],
                selected: <String>{_visibility},
                showSelectedIcon: false,
                onSelectionChanged: _busy
                    ? null
                    : (Set<String> selection) {
                        if (selection.isEmpty) return;
                        setState(() {
                          _visibility = selection.first;
                          _preview = null;
                          _formError = null;
                        });
                      },
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _visibility == 'family'
                  ? '仅你勾选且已确认的同行成员可见共享摘要；照片与消费默认不共享，需旅后逐项选入。'
                  : '私人行程：不会出现在他人的列表或摘要中；即使曾勾选同行，也看不到。',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            if (_visibility == 'family') ...<Widget>[
              const SizedBox(height: 12),
              Text(
                '同行成员（只有已确认的成员会看到共享摘要）',
                style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 6),
              if (otherMembers.isEmpty)
                Text(
                  '暂无可选的家庭成员；仍可先创建共享行程，稍后在 App 中管理同行。',
                  style: ts.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    for (final member in otherMembers)
                      FilterChip(
                        label: Text(member.$2),
                        selected: _participantIds.contains(member.$1),
                        onSelected: _busy
                            ? null
                            : (bool selected) {
                                setState(() {
                                  if (selected) {
                                    _participantIds.add(member.$1);
                                  } else {
                                    _participantIds.remove(member.$1);
                                  }
                                  _preview = null;
                                  _formError = null;
                                });
                              },
                      ),
                  ],
                ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _notes,
              enabled: !_busy,
              onChanged: _onEdited,
              maxLines: 2,
              minLines: 1,
              decoration: _decoration(
                label: '私人备注（可选）',
                hint: '仅自己可见，不会进入家庭摘要或导出',
              ),
            ),
            const SizedBox(height: 4),
            Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                title: Text(
                  '幂等键设置（高级）',
                  style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
                ),
                children: <Widget>[
                  TextField(
                    controller: _sourceKey,
                    enabled: !_busy,
                    onChanged: _onEdited,
                    textInputAction: TextInputAction.next,
                    decoration: _decoration(
                      label: '自定义幂等键 source_key（可选）',
                      hint: '没有车票号时用它在本地/会话里去重',
                      icon: Icons.fingerprint_rounded,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '有车票号时按车票号去重（ticket:车票号）；只改这里不会改变已按车票号导入的行程。',
                    style: ts.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
            if (_formError != null) ...<Widget>[
              const SizedBox(height: 8),
              TripPrepInlineError(_formError!),
            ],
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _runPreview,
                    icon: _previewBusy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.fact_check_outlined),
                    label: Text(_previewBusy ? '正在预览…' : '预览计划'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _runCreate,
                    icon: _createBusy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.luggage_outlined),
                    label: Text(
                      _createBusy
                          ? '正在导入…'
                          : (_existingPreview ? '确认更新行程' : '确认导入'),
                    ),
                  ),
                ),
              ],
            ),
            if (_preview != null) ...<Widget>[
              const SizedBox(height: 16),
              KeyedSubtree(
                key: _previewKey,
                child: _ImportPreviewCard(preview: _preview!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 导入预览：会创建还是更新、日期/模板、任务动作（新建/顺延/更新/不变）。
class _ImportPreviewCard extends StatelessWidget {
  const _ImportPreviewCard({required this.preview});

  final Map<String, dynamic> preview;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final trip = asMap(preview['trip']);
    final changes = asMap(preview['changes']);
    final tasks = asMapList(preview['tasks']);
    final existing = asBool(preview['existing']);
    final depChange = asMap(changes['departure_date']);
    final retChange = asMap(changes['return_date']);
    final depFrom = asText(depChange['from'], asText(trip['start_date']));
    final depTo = asText(depChange['to'], asText(trip['start_date']));
    final retFrom = asText(retChange['from'], asText(trip['end_date']));
    final retTo = asText(retChange['to'], asText(trip['end_date']));
    final dateChanged = depFrom != depTo || retFrom != retTo;

    return TripPrepCard(
      padding: const EdgeInsets.all(14),
      color: cs.primaryContainer.withValues(alpha: 0.34),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                existing
                    ? Icons.sync_rounded
                    : Icons.add_circle_outline_rounded,
                size: 20,
                color: cs.onPrimaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  existing ? '将更新已有行程（不会新建第二条）' : '将创建新行程',
                  style: ts.titleSmall?.copyWith(
                    color: cs.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            '${tripPlaceLabel(trip)} · ${templateLabel(preview['template'] ?? trip['template'])}',
            style: ts.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.date_range_outlined,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${formatTripDate(trip['start_date'])} 出发 → ${formatTripDate(trip['end_date'])} 返程',
                  style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          if (dateChanged) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              '出发日期 $depFrom → $depTo；返程日期 $retFrom → $retTo',
              style: ts.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: _countTags(changes, cs, ts),
          ),
          if (tasks.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              existing
                  ? '清单处理计划（${tasks.length} 项）'
                  : '将生成的清单（${tasks.length} 项）',
              style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            for (final task in tasks)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    _TaskActionTag(action: asText(task['action'], 'create')),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            asText(task['title'], '准备事项'),
                            style: ts.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            _taskDueLine(task),
                            style: ts.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (existing)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '确认后以本次填写更新行程信息；清单保持稳定 id，只移动未完成事项的到期日，不重复创建。',
                style: ts.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _countTags(
    Map<String, dynamic> changes,
    ColorScheme cs,
    TextTheme ts,
  ) {
    final tags = <Widget>[];
    final created = asInt(changes['tasks_created']);
    final moved = asInt(changes['pending_due_moves']);
    final pendingSame = asInt(changes['pending_unchanged']);
    final completed = asInt(changes['completed_untouched']);
    final dropped = asInt(changes['dropped_untouched']);
    if (created > 0) tags.add(TripPrepTag('新建 $created 项', dense: true));
    if (moved > 0) {
      tags.add(
        TripPrepTag(
          '移动到期日 $moved 项',
          dense: true,
          color: cs.tertiaryContainer,
          foreground: cs.onTertiaryContainer,
        ),
      );
    }
    if (pendingSame > 0) {
      tags.add(TripPrepTag('待办不变 $pendingSame 项', dense: true));
    }
    if (completed > 0) tags.add(TripPrepTag('已完成不动 $completed 项', dense: true));
    if (dropped > 0) tags.add(TripPrepTag('已丢弃不动 $dropped 项', dense: true));
    if (tags.isEmpty) tags.add(TripPrepTag('清单无变化', dense: true));
    return tags;
  }

  String _taskDueLine(Map<String, dynamic> task) {
    final due = formatTripDate(task['due_date']);
    final action = asText(task['action']);
    final prevRaw = asText(task['previous_due_date']);
    if (action == 'move_due' && prevRaw.isNotEmpty) {
      return '到期 ${formatTripDate(prevRaw)} → $due';
    }
    return '到期 $due';
  }
}

class _TaskActionTag extends StatelessWidget {
  const _TaskActionTag({required this.action});

  final String action;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (String label, Color bg, Color fg) = switch (action) {
      'create' => ('新建', cs.primaryContainer, cs.onPrimaryContainer),
      'move_due' => ('顺延', cs.tertiaryContainer, cs.onTertiaryContainer),
      'update' => ('更新', cs.secondaryContainer, cs.onSecondaryContainer),
      _ => ('不变', cs.surfaceContainerHighest, cs.onSurfaceVariant),
    };
    return TripPrepTag(label, dense: true, color: bg, foreground: fg);
  }
}
