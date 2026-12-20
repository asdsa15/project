import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/recognize_fields.dart';
import '../widgets/common/common.dart';
import '../widgets/recognize_fill_button.dart';
import 'family_album_page.dart';

/// 家庭协作中心（P2）：共享购物清单 / 家务轮值 / 共享纪念日与倒数日 / 家庭用药
class FamilyHubPage extends StatefulWidget {
  final AppState state;
  final int initialTab;
  const FamilyHubPage({super.key, required this.state, this.initialTab = 0});

  @override
  State<FamilyHubPage> createState() => _FamilyHubPageState();
}

class _FamilyHubPageState extends State<FamilyHubPage> {
  late int _tab;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('家庭协作中心')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _tab == 0
              ? _addShoppingDialog
              : (_tab == 1
                    ? _addChoreDialog
                    : (_tab == 2 ? _addEventDialog : _addMedicationDialog)),
          icon: const Icon(Icons.add),
          label: Text(
            _tab == 0
                ? '添购物'
                : (_tab == 1 ? '添家务' : (_tab == 2 ? '添纪念日' : '添用药')),
          ),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Builder(
                builder: (context) {
                  final cs = Theme.of(context).colorScheme;
                  return AppCard(
                    margin: EdgeInsets.zero,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => FamilyAlbumPage(state: s),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.photo_library_outlined,
                          color: cs.primary,
                        ),
                        const SizedBox(width: kGapItem),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '家庭相册',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '共享照片 · ${s.familyPhotos.length} 张',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.chevron_right,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('购物')),
                  ButtonSegment(value: 1, label: Text('家务')),
                  ButtonSegment(value: 2, label: Text('纪念日')),
                  ButtonSegment(value: 3, label: Text('用药')),
                ],
                selected: {_tab},
                onSelectionChanged: (v) => setState(() => _tab = v.first),
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: s.syncAll,
                child: _tab == 0
                    ? _buildShopping(s)
                    : (_tab == 1
                          ? _buildChores(s)
                          : (_tab == 2
                                ? _buildEvents(s)
                                : _buildMedications(s))),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShopping(AppState s) {
    if (s.shopping.isEmpty) {
      return AppEmptyState(
        icon: Icons.shopping_cart_outlined,
        title: '购物清单为空',
        message: '添加需要采买的物品，家人可认领并勾选完成',
        actionLabel: '添购物',
        onAction: _addShoppingDialog,
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.shopping.length,
      itemBuilder: (_, i) {
        final item = s.shopping[i];
        final done = item['is_done'] == 1;
        final ref = (item['claimed_by'] ?? '').toString();
        final claimed = s.memberDisplay(ref);
        final qty = (item['qty'] ?? '').toString();
        return Card(
          child: ListTile(
            leading: Checkbox(
              value: done,
              onChanged: (_) => s.toggleDoneShopping(item),
            ),
            title: Text(
              '${item['title']}${qty.isNotEmpty ? ' × $qty' : ''}',
              style: TextStyle(
                decoration: done ? TextDecoration.lineThrough : null,
              ),
            ),
            subtitle: Text(
              '由 ${item['added_by'] ?? '家人'} 添加${claimed.isNotEmpty ? ' · $claimed 已认领' : ' · 待认领'}',
              style: const TextStyle(fontSize: 12),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!done)
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed:
                        ref.isEmpty ||
                            ref == "id:${s.currentMember?['id']}" ||
                            ref == s.currentMember?['name']
                        ? () async {
                            try {
                              await s.toggleClaimShopping(item);
                            } catch (e) {
                              await s.syncAll();
                              if (context.mounted)
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('请刷新认领状态：$e')),
                                );
                            }
                          }
                        : null,
                    child: Text(claimed.isNotEmpty ? '取消认领' : '我来买'),
                  ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () =>
                      s.deleteItem('shopping', item['id'].toString()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildChores(AppState s) {
    if (s.chores.isEmpty) {
      return AppEmptyState(
        icon: Icons.cleaning_services_outlined,
        title: '暂无家务轮值',
        message: '创建家务后自动按周轮转，全家分工一目了然',
        actionLabel: '添家务',
        onAction: _addChoreDialog,
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.chores.length,
      itemBuilder: (_, i) {
        final c = s.chores[i];
        List<String> members = [];
        try {
          members =
              (jsonDecode((c['rotation_json'] ?? '[]').toString())
                      as List<dynamic>)
                  .map((e) => s.memberDisplay(e.toString()))
                  .toList();
        } catch (_) {}
        final anchor =
            DateTime.tryParse((c['week_anchor'] ?? '').toString()) ?? today;
        final weeksPassed = (today.difference(anchor).inDays ~/ 7);
        final currentPerson = members.isEmpty
            ? '未指定'
            : members[((weeksPassed % members.length) + members.length) %
                  members.length];

        return Card(
          child: ListTile(
            leading: CircleAvatar(
              child: Text(
                currentPerson.isNotEmpty
                    ? String.fromCharCode(currentPerson.runes.first)
                    : '轮',
              ),
            ),
            title: Text('${c['title']}'),
            subtitle: Text(
              '本周值日：$currentPerson\n轮转顺序：${members.join(' → ')}${(c['notes'] ?? '').toString().isNotEmpty ? '\n备注：${c['notes']}' : ''}',
            ),
            isThreeLine: true,
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () => s.deleteItem('chores', c['id'].toString()),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEvents(AppState s) {
    final solarHint = s.upcomingSolarTermHint;
    if (s.events.isEmpty && solarHint.isEmpty) {
      return AppEmptyState(
        icon: Icons.cake_outlined,
        title: '暂无家庭纪念日/倒数日',
        message: '记下生日、纪念日或重要倒数日，到期提前提醒',
        actionLabel: '添纪念日',
        onAction: _addEventDialog,
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      children: [
        if (solarHint.isNotEmpty)
          Card(
            color: Theme.of(context).colorScheme.secondaryContainer
                .withValues(alpha: 0.5),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.eco_outlined),
              title: Text(
                solarHint,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: const Text('本地节气表 · 截至 2027 年 6 月'),
            ),
          ),
        if (s.events.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: AppEmptyState(
              icon: Icons.cake_outlined,
              title: '暂无家庭纪念日/倒数日',
              message: '记下生日、纪念日或重要倒数日，到期提前提醒',
              actionLabel: '添纪念日',
              onAction: _addEventDialog,
            ),
          )
        else
          ...s.events.map((e) {
            final rawDate = DateTime.tryParse(
              (e['event_date'] ?? '').toString(),
            );
            final repeat = e['repeat_yearly'] == 1;
            String badge = '';
            Color badgeColor = Theme.of(context).colorScheme.primary;

            if (rawDate != null) {
              DateTime target = DateTime(
                rawDate.year,
                rawDate.month,
                rawDate.day,
              );
              if (repeat) {
                target = DateTime(today.year, rawDate.month, rawDate.day);
                if (target.isBefore(today)) {
                  target = DateTime(today.year + 1, rawDate.month, rawDate.day);
                }
              }
              final diff = target.difference(today).inDays;
              if (diff == 0) {
                badge = '就是今天 🎉';
                badgeColor = Colors.red;
              } else if (diff > 0) {
                badge = '还有 $diff 天';
                badgeColor = diff <= 7 ? Colors.deepOrange : Colors.teal;
              } else {
                badge = '已过 ${-diff} 天';
                badgeColor = Colors.grey;
              }
            }

            return Card(
              child: ListTile(
                leading: Icon(Icons.cake_outlined, color: badgeColor),
                title: Text('${e['title']}'),
                subtitle: Text(
                  '${e['event_date']}${repeat ? ' · 每年重复' : ''}${(e['notes'] ?? '').toString().isNotEmpty ? ' · ${e['notes']}' : ''}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (badge.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: badgeColor.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          badge,
                          style: TextStyle(
                            fontSize: 11,
                            color: badgeColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () =>
                          s.deleteItem('events', e['id'].toString()),
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Widget _buildMedications(AppState s) {
    if (s.medicationSlots.isEmpty) {
      return AppEmptyState(
        icon: Icons.medication_outlined,
        title: '暂无家庭用药/体检提醒',
        message: '为长辈或自己添加用药与体检时间，按时提醒',
        actionLabel: '添用药',
        onAction: _addMedicationDialog,
      );
    }
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.medicationSlots.length,
      itemBuilder: (_, i) {
        final m = s.medicationSlots[i];
        final taken = m['last_taken_date']?.toString() == today;
        return Card(
          color: taken ? Colors.green.withValues(alpha: 0.08) : null,
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: (taken ? Colors.green : Colors.orange)
                  .withValues(alpha: 0.15),
              child: Icon(
                taken ? Icons.check_circle : Icons.medication_outlined,
                color: taken ? Colors.green : Colors.orange,
              ),
            ),
            title: Text(
              '${m['person_name']} · ${m['med_name']}${(m['dosage'] ?? '').toString().isNotEmpty ? '（${m['dosage']}）' : ''}',
            ),
            subtitle: Text(
              '服药时间：${m['schedule_time']}${(m['notes'] ?? '').toString().isNotEmpty ? '\n说明：${m['notes']}' : ''}',
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: m['owner_id'] == s.currentMember?['id']
                      ? () => s.toggleMedicationTakenToday(m)
                      : null,
                  child: Text(taken ? '今日已服' : '打卡'),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  tooltip: '删除该项目的全部时段',
                  onPressed: m['owner_id'] != s.currentMember?['id']
                      ? null
                      : () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('删除该项目的全部提醒时段？'),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('取消'),
                                ),
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('删除'),
                                ),
                              ],
                            ),
                          );
                          if (ok == true)
                            await s.deleteItem(
                              'medications',
                              m['id'].toString(),
                            );
                        },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _addMedicationDialog() async {
    final personCtrl = TextEditingController(text: '爷爷/奶奶');
    final medCtrl = TextEditingController();
    final doseCtrl = TextEditingController(text: '1片');
    final timeCtrl = TextEditingController(text: '08:00, 20:00');
    final notesCtrl = TextEditingController();
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('用药/体检 · 全家可见，仅创建人可打卡和删除'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  hint: '请核对识别结果后保存；请以医嘱/说明书为准',
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'medication',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(personCtrl, pickField(f, 'person_name'));
                      fillTextIfPresent(medCtrl, pickField(f, 'med_name'));
                      fillTextIfPresent(doseCtrl, pickField(f, 'dosage'));
                      fillTextIfPresent(timeCtrl, pickField(f, 'schedule_time'));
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
                TextField(
                  controller: personCtrl,
                  decoration: const InputDecoration(labelText: '服药人姓名'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: medCtrl,
                  decoration: const InputDecoration(labelText: '药品/体检项目名称'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: doseCtrl,
                  decoration: const InputDecoration(
                    labelText: '剂量（选填，如 1片/饭后）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: timeCtrl,
                  decoration: const InputDecoration(
                    labelText: '提醒时间（如 08:00, 20:00）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '注意事项（选填）'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok == true &&
        personCtrl.text.trim().isNotEmpty &&
        medCtrl.text.trim().isNotEmpty) {
      final times = AppState.medicationTimes(timeCtrl.text);
      if (times.isEmpty ||
          times.any(
            (t) => !RegExp(r'^([01]?\d|2[0-3]):[0-5]\d$').hasMatch(t),
          )) {
        if (mounted)
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('请使用 08:00, 20:00 格式')));
        return;
      }
      await widget.state.addMedication(
        personName: personCtrl.text,
        medName: medCtrl.text,
        dosage: doseCtrl.text,
        scheduleTime: timeCtrl.text,
        notes: notesCtrl.text,
      );
    }
  }

  Future<void> _addShoppingDialog() async {
    final titleCtrl = TextEditingController();
    final qtyCtrl = TextEditingController();
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('添加到共享购物清单'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'shopping',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(titleCtrl, pickField(f, 'title'));
                      fillTextIfPresent(qtyCtrl, pickField(f, 'qty'));
                      setS(() {
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: titleCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: '物品名称（如：鲜牛奶）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: qtyCtrl,
                  decoration: const InputDecoration(
                    labelText: '数量/规格（选填，如：2箱）',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('添加'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      await widget.state.addShoppingItem(titleCtrl.text, qty: qtyCtrl.text);
    }
  }

  Future<void> _addChoreDialog() async {
    final titleCtrl = TextEditingController();
    final defaultNames = widget.state.familyMembers
        .map((m) => m['name'].toString())
        .join('、');
    final rotCtrl = TextEditingController(
      text: defaultNames.isNotEmpty ? defaultNames : '我、家人',
    );
    final notesCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增每周家务轮值'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleCtrl,
              decoration: const InputDecoration(labelText: '家务名称（如：拖地/倒垃圾）'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: rotCtrl,
              decoration: const InputDecoration(labelText: '轮转成员（用顿号或逗号隔开）'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: notesCtrl,
              decoration: const InputDecoration(labelText: '备注（选填）'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      final list = rotCtrl.text
          .split(RegExp(r'[,，、\s]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (list.isNotEmpty) {
        await widget.state.addChore(
          title: titleCtrl.text,
          rotation: list,
          notes: notesCtrl.text,
        );
      }
    }
  }

  Future<void> _addEventDialog() async {
    final titleCtrl = TextEditingController();
    final dateCtrl = TextEditingController(
      text: DateTime.now().toIso8601String().substring(0, 10),
    );
    final notesCtrl = TextEditingController();
    bool repeat = true;
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('新增家庭纪念日/倒数日'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'event',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(titleCtrl, pickField(f, 'title'));
                      fillTextIfPresent(dateCtrl, pickField(f, 'event_date'));
                      fillTextIfPresent(notesCtrl, pickField(f, 'notes'));
                      // repeat_yearly 只在明确为 true/false 时更新开关
                      final repeatYearly = parseRepeatYearly(
                        pickField(f, 'repeat_yearly'),
                      );
                      setS(() {
                        if (repeatYearly != null) repeat = repeatYearly;
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: '名称（如：妈妈生日 / 发薪日）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: dateCtrl,
                  decoration: const InputDecoration(
                    labelText: '日期（YYYY-MM-DD）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注（选填）'),
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('每年重复提醒'),
                  value: repeat,
                  onChanged: (v) => setS(() => repeat = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok == true &&
        titleCtrl.text.trim().isNotEmpty &&
        dateCtrl.text.trim().isNotEmpty) {
      await widget.state.addFamilyEvent(
        title: titleCtrl.text,
        eventDate: dateCtrl.text,
        repeatYearly: repeat,
        notes: notesCtrl.text,
      );
    }
  }
}
