// 全 App 标准化选择器组件（v1.8.1）：
// - AppDropdownField<T>：带搜索过滤的单选下拉框，可选「自定义」兜底，不锁死特殊场景；
// - AppMemberDropdown / AppMemberMultiDropdown：由家庭成员自动生成，带头像色块；
// - AppDatePickerField / AppTimePickerField：强制中文日期/时间选择器，禁止手敲格式。

import 'package:flutter/material.dart';

import '../../services/app_state.dart';

// ---------------------------------------------------------------------------
// 日期/时间格式化辅助
// ---------------------------------------------------------------------------

String _two(int v) => v.toString().padLeft(2, '0');

/// DateTime → `YYYY-MM-DD`。
String appFormatYmd(DateTime d) => '${d.year}-${_two(d.month)}-${_two(d.day)}';

/// DateTime → `HH:mm`。
String appFormatHm(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

/// `YYYY-MM-DD`（也接受带时间的 ISO 串）→ DateTime?；非法输入返回 null。
DateTime? appParseYmd(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  final m = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})').firstMatch(s);
  if (m != null) {
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final dt = DateTime(y, mo, d);
    if (dt.year == y && dt.month == mo && dt.day == d) return dt;
    return null;
  }
  return DateTime.tryParse(s);
}

/// `HH:mm` → (hour, minute)?；非法输入返回 null。
(int, int)? appParseHm(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{1,2}):(\d{1,2})').firstMatch(s);
  if (m == null) return null;
  final h = int.parse(m.group(1)!);
  final mi = int.parse(m.group(2)!);
  if (h < 0 || h > 23 || mi < 0 || mi > 59) return null;
  return (h, mi);
}

// ---------------------------------------------------------------------------
// 下拉选项 / 家庭成员头像色
// ---------------------------------------------------------------------------

class AppDropdownOption<T> {
  const AppDropdownOption({
    required this.value,
    required this.label,
    this.icon,
    this.color,
    this.subtitle,
  });

  final T value;
  final String label;
  final IconData? icon;
  final Color? color;
  final String? subtitle;
}

const List<Color> kMemberAvatarPalette = <Color>[
  Color(0xFF0F766E),
  Color(0xFF2563EB),
  Color(0xFFD97706),
  Color(0xFFE11D48),
  Color(0xFF7C3AED),
  Color(0xFF059669),
  Color(0xFFDB2777),
  Color(0xFF0284C7),
];

/// 稳定的成员头像色（同名始终同色）。
Color memberAvatarColor(String key) {
  if (key.isEmpty) return kMemberAvatarPalette.first;
  var h = 0;
  for (final c in key.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return kMemberAvatarPalette[h % kMemberAvatarPalette.length];
}

// ---------------------------------------------------------------------------
// AppDropdownField<T>
// ---------------------------------------------------------------------------

class AppDropdownField<T> extends StatelessWidget {
  const AppDropdownField({
    super.key,
    this.label,
    required this.value,
    required this.items,
    required this.onChanged,
    this.hint = '请选择',
    this.allowCustom = false,
    this.customLabel = '自定义…',
    this.customDialogTitle = '自定义输入',
    this.searchable,
    this.enabled = true,
    this.clearable = false,
    this.dense = true,
    this.prefixIcon,
  });

  final String? label;
  final T? value;
  final List<AppDropdownOption<T>> items;
  final ValueChanged<T?> onChanged;
  final String hint;
  final bool allowCustom;
  final String customLabel;
  final String customDialogTitle;

  /// null = 选项超过 8 个时自动启用搜索框。
  final bool? searchable;
  final bool enabled;
  final bool clearable;
  final bool dense;
  final IconData? prefixIcon;

  AppDropdownOption<T>? get _selected {
    for (final o in items) {
      if (o.value == value) return o;
    }
    return null;
  }

  Future<void> _open(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    final useSearch = searchable ?? items.length > 8;
    final picked = await showModalBottomSheet<Object?>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        var query = '';
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            final q = query.trim().toLowerCase();
            final filtered = q.isEmpty
                ? items
                : items.where((o) => o.label.toLowerCase().contains(q)).toList();
            final maxH = MediaQuery.of(ctx).size.height * 0.62;
            return SafeArea(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxH),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Text(
                        label ?? '请选择',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                    ),
                    if (useSearch)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: TextField(
                          key: const ValueKey('app-dropdown-search'),
                          autofocus: false,
                          decoration: const InputDecoration(
                            isDense: true,
                            prefixIcon: Icon(Icons.search, size: 18),
                            hintText: '搜索…',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (v) => setSheet(() => query = v),
                        ),
                      ),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final o in filtered)
                            ListTile(
                              key: ValueKey('app-dropdown-option-${o.label}'),
                              dense: true,
                              leading: _optionLeading(o),
                              title: Text(o.label),
                              subtitle: o.subtitle == null ? null : Text(o.subtitle!),
                              trailing: o.value == value
                                  ? Icon(Icons.check_rounded, color: cs.primary, size: 20)
                                  : null,
                              onTap: () => Navigator.pop(ctx, o.value),
                            ),
                          if (filtered.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 20),
                              child: Center(
                                child: Text('没有匹配项', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                              ),
                            ),
                          if (allowCustom)
                            ListTile(
                              key: const ValueKey('app-dropdown-custom'),
                              dense: true,
                              leading: Icon(Icons.edit_outlined, size: 20, color: cs.primary),
                              title: Text(customLabel, style: TextStyle(color: cs.primary, fontWeight: FontWeight.w700)),
                              onTap: () async {
                                final custom = await _promptCustom(context);
                                if (custom == null) return;
                                if (ctx.mounted) Navigator.pop(ctx, _CustomPicked<T>(custom));
                              },
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (picked == null) return;
    if (picked is _CustomPicked<T>) {
      // 自定义值以字符串传入；T 非 String 时由调用方自行处理（通常 T 为 String）。
      onChanged(picked.value as T?);
      return;
    }
    onChanged(picked as T?);
  }

  Widget? _optionLeading(AppDropdownOption<T> o) {
    const fallback = Color(0xFF0F766E);
    if (o.icon != null) {
      return CircleAvatar(
        radius: 14,
        backgroundColor: (o.color ?? fallback).withValues(alpha: 0.16),
        child: Icon(o.icon, size: 16, color: o.color ?? fallback),
      );
    }
    if (o.color != null) {
      return CircleAvatar(
        radius: 14,
        backgroundColor: o.color!.withValues(alpha: 0.18),
        child: Text(
          o.label.isEmpty ? '?' : o.label.characters.first,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: o.color),
        ),
      );
    }
    return null;
  }

  Future<String?> _promptCustom(BuildContext context) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(customDialogTitle),
        content: TextField(
          key: const ValueKey('app-dropdown-custom-input'),
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(hintText: label ?? '请输入'),
          onSubmitted: (_) => Navigator.pop(ctx, true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('app-dropdown-custom-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (ok != true) return null;
    final text = ctrl.text.trim();
    if (text.isEmpty) return null;
    return text;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sel = _selected;
    final display = sel?.label ?? (value == null ? hint : value.toString());
    final hasValue = value != null;
    final field = InputDecorator(
      isEmpty: !hasValue,
      decoration: InputDecoration(
        labelText: label,
        // P0-0：空值时 hint 仍由 child 渲染；label 必须始终浮到顶部，且不再重复设 hintText，
        // 否则静止 label 会与 child 里的提示文字画在同一行重叠。
        floatingLabelBehavior:
            label == null ? null : FloatingLabelBehavior.always,
        prefixIcon: prefixIcon == null ? null : Icon(prefixIcon, size: 18),
        suffixIcon: !enabled
            ? null
            : (clearable && hasValue
                ? IconButton(
                    key: const ValueKey('app-dropdown-clear'),
                    tooltip: '清除',
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => onChanged(null),
                  )
                : const Icon(Icons.arrow_drop_down_rounded, size: 22)),
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
      child: Row(
        children: [
          if (sel?.icon != null) ...[
            Icon(sel!.icon, size: 16, color: sel.color ?? cs.primary),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Text(
              display,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                color: hasValue ? cs.onSurface : cs.onSurfaceVariant,
                fontWeight: hasValue ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
    if (!enabled) return Opacity(opacity: 0.55, child: field);
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _open(context),
      child: IgnorePointer(child: field),
    );
  }
}

class _CustomPicked<T> {
  const _CustomPicked(this.value);
  final String value;
}

// ---------------------------------------------------------------------------
// 家庭成员选择器
// ---------------------------------------------------------------------------

List<Map<String, dynamic>> _memberList(AppState state) {
  final out = <Map<String, dynamic>>[];
  final seen = <String>{};
  void add(Map<String, dynamic>? m) {
    if (m == null) return;
    final id = (m['id'] ?? '').toString().trim();
    final name = (m['name'] ?? '').toString().trim();
    if (name.isEmpty) return;
    final key = id.isEmpty ? name : id;
    if (!seen.add(key)) return;
    out.add(m);
  }

  final me = state.currentMember;
  final meId = (me?['id'] ?? '').toString();
  add(me);
  for (final m in state.familyMembers) {
    if (meId.isNotEmpty && (m['id'] ?? '').toString() == meId) continue;
    add(m);
  }
  return out;
}

String _memberName(Map<String, dynamic> m) => (m['name'] ?? '').toString().trim();

/// 家庭成员单选下拉（值为成员姓名；「我」在列表中优先展示）。
class AppMemberDropdown extends StatelessWidget {
  const AppMemberDropdown({
    super.key,
    required this.state,
    required this.value,
    required this.onChanged,
    this.label = '成员',
    this.hint = '选择成员',
    this.allowCustom = true,
    this.customLabel = '其他成员…',
    this.clearable = false,
  });

  final AppState state;
  final String? value;
  final ValueChanged<String?> onChanged;
  final String label;
  final String hint;
  final bool allowCustom;
  final String customLabel;
  final bool clearable;

  @override
  Widget build(BuildContext context) {
    final meId = (state.currentMember?['id'] ?? '').toString();
    final members = _memberList(state);
    final options = <AppDropdownOption<String>>[
      for (final m in members)
        AppDropdownOption<String>(
          value: _memberName(m),
          label: (m['id'] ?? '').toString() == meId ? '${_memberName(m)}（我）' : _memberName(m),
          color: memberAvatarColor(_memberName(m)),
        ),
    ];
    return AppDropdownField<String>(
      label: label,
      value: value,
      items: options,
      hint: hint,
      allowCustom: allowCustom,
      customLabel: customLabel,
      customDialogTitle: '输入成员姓名',
      clearable: clearable,
      searchable: false,
      prefixIcon: Icons.person_outline,
      onChanged: onChanged,
    );
  }
}

/// 家庭成员多选下拉（返回成员姓名集合）。
class AppMemberMultiDropdown extends StatelessWidget {
  const AppMemberMultiDropdown({
    super.key,
    required this.state,
    required this.values,
    required this.onChanged,
    this.label = '同行人',
    this.hint = '选择成员（可多选）',
    this.allowCustom = true,
  });

  final AppState state;
  final Set<String> values;
  final ValueChanged<Set<String>> onChanged;
  final String label;
  final String hint;
  final bool allowCustom;

  Future<void> _open(BuildContext context) async {
    final members = _memberList(state);
    final selected = <String>{...values};
    final allNames = <String>{
      for (final m in members) _memberName(m),
      ...values,
    };
    final picked = await showModalBottomSheet<Set<String>>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(label, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: Theme.of(ctx).colorScheme.onSurface)),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final name in allNames)
                      FilterChip(
                        key: ValueKey('app-member-multi-$name'),
                        label: Text(name),
                        avatar: CircleAvatar(
                          radius: 9,
                          backgroundColor: memberAvatarColor(name),
                          child: Text(
                            name.isEmpty ? '?' : name.characters.first,
                            style: const TextStyle(fontSize: 9, color: Colors.white, fontWeight: FontWeight.w800),
                          ),
                        ),
                        selected: selected.contains(name),
                        onSelected: (on) => setSheet(() {
                          if (on) {
                            selected.add(name);
                          } else {
                            selected.remove(name);
                          }
                        }),
                      ),
                  ],
                ),
                if (allowCustom)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const ValueKey('app-member-multi-custom'),
                      onPressed: () async {
                        final ctrl = TextEditingController();
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (d) => AlertDialog(
                            title: const Text('添加成员'),
                            content: TextField(
                              key: const ValueKey('app-member-multi-custom-input'),
                              controller: ctrl,
                              autofocus: true,
                              decoration: const InputDecoration(hintText: '成员姓名'),
                            ),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('取消')),
                              FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('添加')),
                            ],
                          ),
                        );
                        final name = ctrl.text.trim();
                        if (ok == true && name.isNotEmpty) {
                          setSheet(() {
                            selected.add(name);
                            allNames.add(name);
                          });
                        }
                      },
                      icon: const Icon(Icons.person_add_alt_1_outlined, size: 18),
                      label: const Text('添加其他成员'),
                    ),
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(child: OutlinedButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消'))),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('app-member-multi-confirm'),
                        onPressed: () => Navigator.pop(ctx, selected),
                        child: const Text('确定'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked != null) onChanged(picked);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final list = values.where((e) => e.trim().isNotEmpty).toList()..sort();
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _open(context),
      child: InputDecorator(
        isEmpty: list.isEmpty,
        decoration: InputDecoration(
          labelText: label,
          floatingLabelBehavior: FloatingLabelBehavior.always,
          prefixIcon: const Icon(Icons.group_outlined, size: 18),
          suffixIcon: const Icon(Icons.arrow_drop_down_rounded, size: 22),
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
        child: Text(
          list.isEmpty ? hint : list.join('、'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 14, color: list.isEmpty ? cs.onSurfaceVariant : cs.onSurface, fontWeight: list.isEmpty ? FontWeight.w400 : FontWeight.w600),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 日期 / 时间选择器
// ---------------------------------------------------------------------------

/// 中文日期选择字段：值为 `YYYY-MM-DD`，点击强制弹出系统中文日期选择器。
class AppDatePickerField extends StatelessWidget {
  const AppDatePickerField({
    super.key,
    this.label,
    required this.value,
    required this.onChanged,
    this.hint = '选择日期',
    this.firstDate,
    this.lastDate,
    this.clearable = true,
    this.prefixIcon = Icons.event_outlined,
  });

  final String? label;
  final String? value;
  final ValueChanged<String?> onChanged;
  final String hint;
  final DateTime? firstDate;
  final DateTime? lastDate;
  final bool clearable;
  final IconData? prefixIcon;

  Future<void> _pick(BuildContext context) async {
    final now = DateTime.now();
    final first = firstDate ?? DateTime(1900, 1, 1);
    final last = lastDate ?? DateTime(2100, 12, 31);
    var initial = appParseYmd(value) ?? now;
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      locale: const Locale('zh', 'CN'),
      helpText: label ?? '选择日期',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked != null) onChanged(appFormatYmd(picked));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasValue = (value ?? '').trim().isNotEmpty;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _pick(context),
      child: InputDecorator(
        isEmpty: !hasValue,
        decoration: InputDecoration(
          labelText: label,
          floatingLabelBehavior:
              label == null ? null : FloatingLabelBehavior.always,
          prefixIcon: prefixIcon == null ? null : Icon(prefixIcon, size: 18),
          suffixIcon: clearable && hasValue
              ? IconButton(
                  key: const ValueKey('app-date-clear'),
                  tooltip: '清除',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => onChanged(null),
                )
              : const Icon(Icons.calendar_month_outlined, size: 18),
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
        child: Text(
          hasValue ? value! : hint,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 14, color: hasValue ? cs.onSurface : cs.onSurfaceVariant, fontWeight: hasValue ? FontWeight.w600 : FontWeight.w400),
        ),
      ),
    );
  }
}

/// 中文时间选择字段：值为 `HH:mm`，点击强制弹出 24 小时制中文时间选择器。
class AppTimePickerField extends StatelessWidget {
  const AppTimePickerField({
    super.key,
    this.label,
    required this.value,
    required this.onChanged,
    this.hint = '选择时间',
    this.clearable = true,
  });

  final String? label;
  final String? value;
  final ValueChanged<String?> onChanged;
  final String hint;
  final bool clearable;

  Future<void> _pick(BuildContext context) async {
    final parsed = appParseHm(value);
    final initial = TimeOfDay(hour: parsed?.$1 ?? 9, minute: parsed?.$2 ?? 0);
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
      helpText: label ?? '选择时间',
      cancelText: '取消',
      confirmText: '确定',
      builder: (ctx, child) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: true),
        child: child!,
      ),
    );
    if (picked != null) onChanged(appFormatHm(DateTime(2000, 1, 1, picked.hour, picked.minute)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasValue = (value ?? '').trim().isNotEmpty;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _pick(context),
      child: InputDecorator(
        isEmpty: !hasValue,
        decoration: InputDecoration(
          labelText: label,
          floatingLabelBehavior:
              label == null ? null : FloatingLabelBehavior.always,
          prefixIcon: const Icon(Icons.schedule_outlined, size: 18),
          suffixIcon: clearable && hasValue
              ? IconButton(
                  key: const ValueKey('app-time-clear'),
                  tooltip: '清除',
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => onChanged(null),
                )
              : const Icon(Icons.access_time, size: 18),
          border: const OutlineInputBorder(),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
        child: Text(
          hasValue ? value! : hint,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 14, color: hasValue ? cs.onSurface : cs.onSurfaceVariant, fontWeight: hasValue ? FontWeight.w600 : FontWeight.w400),
        ),
      ),
    );
  }
}
