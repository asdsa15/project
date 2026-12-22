import 'dart:convert';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/family_entry_prefs.dart';
import '../theme/tokens.dart';
import '../utils/recognize_fields.dart';
import '../widgets/common/common.dart';
import '../widgets/recognize_fill_button.dart';
import 'family_album_page.dart';
import 'family_chat_page.dart';
import 'family_memories_page.dart';
import 'family_weekly_page.dart';

/// v2.2 P1：家庭中心入口顺序本机持久化 key 与默认入口集合。
const String kFamilyHubOrderPrefsKey = 'family_hub_order_v1';
const List<String> kFamilyHubEntryIds = <String>['album', 'chat', 'memories', 'weekly'];

/// 规范化已保存的入口顺序：丢弃未知/重复项，补齐缺失入口（默认顺序稳定）。
List<String> normalizeFamilyHubOrder(List<String>? saved) {
  final out = <String>[];
  for (final id in saved ?? const <String>[]) {
    if (kFamilyHubEntryIds.contains(id) && !out.contains(id)) out.add(id);
  }
  for (final id in kFamilyHubEntryIds) {
    if (!out.contains(id)) out.add(id);
  }
  return out;
}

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
    _tab = widget.initialTab.clamp(0, 3);
    widget.state.addListener(_onStateChanged);
    _loadEntryOrder();
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  String get _memberId =>
      (widget.state.currentMember?['id'] ?? '').toString().trim();

  void _onStateChanged() {
    if (!mounted) return;
    if (_memberId != _entriesMemberId) _loadEntryOrder();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('家庭协作中心'),
          actions: [
            IconButton(
              key: const ValueKey('family-hub-edit-entries'),
              tooltip: '编辑入口顺序',
              icon: const Icon(Icons.tune),
              onPressed: _showEditEntriesSheet,
            ),
          ],
        ),
        floatingActionButton: GestureDetector(
          key: const ValueKey('family-hub-fab'),
          onLongPress: _showOtherAddSheet,
          child: FloatingActionButton.extended(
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
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Builder(
                builder: (context) {
                  final cs = Theme.of(context).colorScheme;
                  return AppCard(
                    key: const ValueKey('family-hub-entries'),
                    margin: EdgeInsets.zero,
                    padding: EdgeInsets.zero,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < _entryOrder.length; i++) ...[
                          if (i > 0)
                            Divider(
                              height: 1,
                              indent: kGapItem,
                              endIndent: kGapItem,
                              color: cs.outlineVariant.withValues(alpha: 0.5),
                            ),
                          _buildHubEntryRow(context, _entryOrder[i], s),
                        ],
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
            _sectionHeader(s),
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

  /// v2.3：按成员保存的入口排序/显隐（与本机旧 `family_hub_order_v1` 兼容）。
  FamilyEntryPrefs _entriesPrefs = FamilyEntryPrefs.defaults();
  String _entriesMemberId = '';
  List<String> get _entryOrder => _entriesPrefs.visibleFor(FamilyEntryScope.hub);

  /// 家庭中心入口显示名称（用于「编辑入口」排序面板）。
  String _entryLabel(String id) => FamilyEntryCatalog.hubLabels[id] ?? id;

  /// 读取当前成员的本机入口配置；无分人配置时回退旧 `family_hub_order_v1` / 默认顺序。
  Future<void> _loadEntryOrder() async {
    final id = _memberId;
    final loaded = await FamilyEntryPrefs.load(id);
    if (!mounted) return;
    setState(() {
      _entriesPrefs = loaded;
      _entriesMemberId = id;
    });
  }

  Future<void> _saveEntryOrder() async {
    await _entriesPrefs.save(_memberId);
  }

  Future<void> _showEditEntriesSheet() async {
    const scope = FamilyEntryScope.hub;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          void changed() {
            setState(() {});
            setSheetState(() {});
            _saveEntryOrder();
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                key: const ValueKey('family-hub-order-sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('编辑入口顺序', style: Theme.of(ctx).textTheme.titleMedium),
                      ),
                      TextButton(
                        key: const ValueKey('family-hub-reset'),
                        onPressed: () {
                          _entriesPrefs.reset(scope);
                          changed();
                        },
                        child: const Text('恢复默认'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '用上下箭头调整顺序，开关可隐藏入口；按人保存在本机，隐藏不撤销权限。',
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  ...List<Widget>.generate(_entriesPrefs.hubOrder.length, (i) {
                    final id = _entriesPrefs.hubOrder[i];
                    final isChat = id == FamilyEntryCatalog.chat;
                    return Row(
                      key: ValueKey('family-hub-order-row-$id'),
                      children: [
                        Expanded(child: Text(_entryLabel(id))),
                        IconButton(
                          key: ValueKey('family-hub-move-up-$id'),
                          tooltip: '上移',
                          onPressed: i == 0
                              ? null
                              : () {
                                  _entriesPrefs.move(scope, id, -1);
                                  changed();
                                },
                          icon: const Icon(Icons.arrow_upward, size: 20),
                        ),
                        IconButton(
                          key: ValueKey('family-hub-move-down-$id'),
                          tooltip: '下移',
                          onPressed: i == _entriesPrefs.hubOrder.length - 1
                              ? null
                              : () {
                                  _entriesPrefs.move(scope, id, 1);
                                  changed();
                                },
                          icon: const Icon(Icons.arrow_downward, size: 20),
                        ),
                        Switch(
                          key: ValueKey('family-hub-toggle-$id'),
                          value: !_entriesPrefs.isHidden(scope, id),
                          onChanged: isChat
                              ? null
                              : (v) {
                                  _entriesPrefs.setHidden(scope, id, !v);
                                  changed();
                                },
                        ),
                      ],
                    );
                  }),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      key: const ValueKey('family-hub-order-done'),
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('完成'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// v2.2 P1：长按加号弹出其它新增方式（保留各分区快捷新增）。
  Future<void> _showOtherAddSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('其他新增方式', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 8),
              ListTile(
                key: const ValueKey('family-hub-quick-add-shopping'),
                dense: true,
                leading: const Icon(Icons.shopping_cart_outlined),
                title: const Text('新增购物项'),
                onTap: () {
                  Navigator.pop(ctx);
                  _addShoppingDialog();
                },
              ),
              ListTile(
                key: const ValueKey('family-hub-quick-add-chore'),
                dense: true,
                leading: const Icon(Icons.cleaning_services_outlined),
                title: const Text('新增家务轮值'),
                onTap: () {
                  Navigator.pop(ctx);
                  _addChoreDialog();
                },
              ),
              ListTile(
                key: const ValueKey('family-hub-quick-add-event'),
                dense: true,
                leading: const Icon(Icons.event_outlined),
                title: const Text('新增纪念日/倒数日'),
                onTap: () {
                  Navigator.pop(ctx);
                  _addEventDialog();
                },
              ),
              ListTile(
                key: const ValueKey('family-hub-quick-add-medication'),
                dense: true,
                leading: const Icon(Icons.medication_outlined),
                title: const Text('新增家庭用药'),
                onTap: () {
                  Navigator.pop(ctx);
                  _addMedicationDialog();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHubEntryRow(BuildContext context, String id, AppState s) {
    final cs = Theme.of(context).colorScheme;
    final (Key key, IconData icon, String title, String subtitle, Widget Function() page) = switch (id) {
      'chat' => (
          const ValueKey('family-hub-chat-entry'),
          Icons.forum_outlined,
          '家人聊天',
          '家庭群聊 · 消息与照片一起分享',
          () => FamilyChatPage(state: s),
        ),
      'memories' => (
          const ValueKey('family-hub-memories-entry'),
          Icons.auto_awesome_outlined,
          '共同回忆',
          '那年今日 · 年度地图 · 同城今昔',
          () => FamilyMemoriesPage(state: s),
        ),
      'weekly' => (
          const ValueKey('family-hub-weekly-entry'),
          Icons.calendar_month_outlined,
          '家庭周报',
          '公共支出 · 家务交接 · 共同足迹',
          () => FamilyWeeklyPage(state: s),
        ),
      _ => (
          const ValueKey('family-hub-album-entry'),
          Icons.photo_library_outlined,
          '家庭相册',
          '共享照片 · ${s.familyPhotos.length} 张',
          () => FamilyAlbumPage(state: s),
        ),
    };
    return InkWell(
      key: key,
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => page()),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: kGapItem,
          vertical: 10,
        ),
        child: Row(
          children: [
            Icon(icon, color: cs.primary),
            const SizedBox(width: kGapItem),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  /// 当前分区的标题与数量：把「待办任务 / 家庭事件 / 健康提醒」分区说清楚。
  Widget _sectionHeader(AppState s) {
    final cs = Theme.of(context).colorScheme;
    final (IconData icon, String title, String count) = switch (_tab) {
      0 => (Icons.checklist_rounded, '待办任务 · 购物清单', '${s.shopping.length} 项'),
      1 => (Icons.cleaning_services_outlined, '待办任务 · 家务轮值', '${s.chores.length} 项'),
      2 => (Icons.event_outlined, '家庭事件 · 纪念日与倒数日', '${s.events.length} 个'),
      _ => (Icons.health_and_safety_outlined, '健康提醒 · 家庭用药', '${s.medicationSlots.length} 项'),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Row(
        key: ValueKey('family-hub-section-$_tab'),
        children: [
          Icon(icon, size: 16, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            count,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 可滚动的空态容器：小屏 / 大字号下也不会溢出，且让下拉刷新在空态同样生效。
  Widget _emptyScrollable(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(child: child),
        ),
      ),
    );
  }

  Widget _buildShopping(AppState s) {
    if (s.shopping.isEmpty) {
      return _emptyScrollable(
        AppEmptyState(
          icon: Icons.shopping_cart_outlined,
          title: '购物清单为空',
          message: '添加需要采买的物品，家人可认领并勾选完成',
          actionLabel: '添购物',
          onAction: _addShoppingDialog,
        ),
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
        final cs = Theme.of(context).colorScheme;
        final addedBy = (item['added_by'] ?? '').toString().trim();
        return Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Checkbox(
                      value: done,
                      onChanged: (_) => s.toggleDoneShopping(item),
                    ),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          '${item['title']}${qty.isNotEmpty ? ' × $qty' : ''}',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            decoration: done
                                ? TextDecoration.lineThrough
                                : null,
                            color: done ? cs.onSurfaceVariant : cs.onSurface,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '删除购物项',
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () =>
                          s.deleteItem('shopping', item['id'].toString()),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 44, right: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '由 ${addedBy.isEmpty ? '家人' : addedBy} 添加${claimed.isNotEmpty ? ' · $claimed 已认领' : ' · 待认领'}',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      if (!done)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              minimumSize: const Size(0, 32),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(content: Text('请刷新认领状态：$e')),
                                        );
                                    }
                                  }
                                : null,
                            child: Text(claimed.isNotEmpty ? '取消认领' : '我来买'),
                          ),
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
  }

  Widget _buildChores(AppState s) {
    if (s.chores.isEmpty) {
      return _emptyScrollable(
        AppEmptyState(
          icon: Icons.cleaning_services_outlined,
          title: '暂无家务轮值',
          message: '创建家务后自动按周轮转，全家分工一目了然',
          actionLabel: '添家务',
          onAction: _addChoreDialog,
        ),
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

        final cs = Theme.of(context).colorScheme;
        final notes = (c['notes'] ?? '').toString().trim();
        return Card(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 4, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  child: Text(
                    currentPerson.isNotEmpty
                        ? String.fromCharCode(currentPerson.runes.first)
                        : '轮',
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${c['title']}',
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '本周值日：$currentPerson',
                          style: TextStyle(fontSize: 13, color: cs.primary),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '轮转顺序：${members.isEmpty ? '未指定' : members.join(' → ')}',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        if (notes.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            '备注：$notes',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '删除家务',
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => s.deleteItem('chores', c['id'].toString()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildEvents(AppState s) {
    final solarHint = s.upcomingSolarTermHint;
    if (s.events.isEmpty && solarHint.isEmpty) {
      return _emptyScrollable(
        AppEmptyState(
          icon: Icons.cake_outlined,
          title: '暂无家庭纪念日/倒数日',
          message: '记下生日、纪念日或重要倒数日，到期提前提醒',
          actionLabel: '添纪念日',
          onAction: _addEventDialog,
        ),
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

            final cs = Theme.of(context).colorScheme;
            final notes = (e['notes'] ?? '').toString().trim();
            return Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 4, 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(Icons.cake_outlined, color: badgeColor),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${e['title']}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '${e['event_date']}${repeat ? ' · 每年重复' : ''}',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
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
                            ],
                          ),
                          if (notes.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              '备注：$notes',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '删除纪念日',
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
      return _emptyScrollable(
        AppEmptyState(
          icon: Icons.medication_outlined,
          title: '暂无家庭用药/体检提醒',
          message: '为长辈或自己添加用药与体检时间，按时提醒',
          actionLabel: '添用药',
          onAction: _addMedicationDialog,
        ),
      );
    }
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.medicationSlots.length,
      itemBuilder: (_, i) {
        final m = s.medicationSlots[i];
        final taken = m['last_taken_date']?.toString() == today;
        final cs = Theme.of(context).colorScheme;
        final notes = (m['notes'] ?? '').toString().trim();
        final dosage = (m['dosage'] ?? '').toString().trim();
        final isOwner = m['owner_id'] == s.currentMember?['id'];
        return Card(
          color: taken ? Colors.green.withValues(alpha: 0.08) : null,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 4, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  backgroundColor: (taken ? Colors.green : Colors.orange)
                      .withValues(alpha: 0.15),
                  child: Icon(
                    taken ? Icons.check_circle : Icons.medication_outlined,
                    color: taken ? Colors.green : Colors.orange,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${m['person_name']} · ${m['med_name']}${dosage.isNotEmpty ? '（$dosage）' : ''}',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '服药时间：${m['schedule_time']}',
                        style: TextStyle(fontSize: 12.5, color: cs.primary),
                      ),
                      if (notes.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          '说明：$notes',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                      FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: isOwner
                            ? () => s.toggleMedicationTakenToday(m)
                            : null,
                        child: Text(taken ? '今日已服' : '打卡'),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '删除该项目的全部时段',
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: !isOwner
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
    String personName = '爷爷/奶奶';
    final medCtrl = TextEditingController();
    final doseCtrl = TextEditingController(text: '1片');
    // 多个提醒时间以「, 」连接保存（与既有 schedule_time 格式一致）。
    String timeRaw = '08:00, 20:00';
    final notesCtrl = TextEditingController();
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          final times = AppState.medicationTimes(timeRaw);
          return AlertDialog(
            title: const Text('用药/体检 · 全家可见，仅创建人可打卡和删除'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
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
                        final person = pickField(f, 'person_name');
                        fillTextIfPresent(medCtrl, pickField(f, 'med_name'));
                        fillTextIfPresent(doseCtrl, pickField(f, 'dosage'));
                        final timesText = pickField(f, 'schedule_time');
                        fillTextIfPresent(notesCtrl, pickField(f, 'notes'));
                        setS(() {
                          if (person.isNotEmpty) personName = person;
                          if (timesText.isNotEmpty) timeRaw = timesText;
                          aiWarnings
                            ..clear()
                            ..addAll(outcome.warnings);
                        });
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                  AppMemberDropdown(
                    key: const ValueKey('medication-person-field'),
                    state: widget.state,
                    value: personName.trim().isEmpty ? null : personName.trim(),
                    label: '用药人',
                    hint: '选择家庭成员',
                    customLabel: '其他家人…',
                    allowCustom: true,
                    onChanged: (v) => setS(() => personName = (v ?? '').trim()),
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
                  for (var i = 0; i < times.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: AppTimePickerField(
                        key: ValueKey('medication-time-$i'),
                        label: i == 0 ? '提醒时间' : '提醒时间 ${i + 1}',
                        value: times[i],
                        clearable: times.length > 1,
                        onChanged: (v) {
                          final next = [...times];
                          if (v == null || v.trim().isEmpty) {
                            next.removeAt(i);
                          } else {
                            next[i] = v.trim();
                          }
                          final seen = <String>{};
                          final merged = next.where(seen.add).join(', ');
                          setS(() => timeRaw = merged);
                        },
                      ),
                    ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const ValueKey('medication-time-add'),
                      onPressed: () {
                        final next = [...times, _nextMedicationTime(times)];
                        setS(() => timeRaw = next.join(', '));
                      },
                      icon: const Icon(Icons.add_alarm_outlined, size: 18),
                      label: const Text('添加提醒时间'),
                    ),
                  ),
                  const SizedBox(height: 4),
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
          );
        },
      ),
    );
    if (ok == true &&
        personName.trim().isNotEmpty &&
        medCtrl.text.trim().isNotEmpty) {
      final times = AppState.medicationTimes(timeRaw);
      if (times.isEmpty ||
          times.any(
            (t) => !RegExp(r'^([01]?\d|2[0-3]):[0-5]\d$').hasMatch(t),
          )) {
        if (mounted)
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('请至少选择一个提醒时间（如 08:00）')),
          );
        return;
      }
      await widget.state.addMedication(
        personName: personName,
        medName: medCtrl.text,
        dosage: doseCtrl.text,
        scheduleTime: timeRaw,
        notes: notesCtrl.text,
      );
    }
  }

  String _nextMedicationTime(List<String> existing) {
    for (final candidate in const ['12:00', '18:00', '08:00', '20:00', '22:00']) {
      if (!existing.contains(candidate)) return candidate;
    }
    return '09:00';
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
    final initialRotation = <String>{};
    for (final m in widget.state.familyMembers) {
      final n = (m['name'] ?? '').toString().trim();
      if (n.isNotEmpty) initialRotation.add(n);
    }
    final meName = (widget.state.currentMember?['name'] ?? '').toString().trim();
    if (meName.isNotEmpty) initialRotation.add(meName);
    if (initialRotation.isEmpty) initialRotation.addAll(const ['我', '家人']);
    Set<String> rotation = initialRotation;
    final notesCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('新增每周家务轮值'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '家务名称（如：拖地/倒垃圾）'),
                ),
                const SizedBox(height: 12),
                AppMemberMultiDropdown(
                  key: const ValueKey('chore-rotation-field'),
                  state: widget.state,
                  values: rotation,
                  label: '负责人/轮转',
                  hint: '选择轮转成员（可多选）',
                  allowCustom: true,
                  onChanged: (v) => setS(() => rotation = v),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(labelText: '备注（选填）'),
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
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      final list = rotation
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
    String eventDate = appFormatYmd(DateTime.now());
    String category = '纪念';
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
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
                      final rawDate = pickField(f, 'event_date');
                      fillTextIfPresent(notesCtrl, pickField(f, 'notes'));
                      // repeat_yearly 只在明确为 true/false 时更新开关
                      final repeatYearly = parseRepeatYearly(
                        pickField(f, 'repeat_yearly'),
                      );
                      setS(() {
                        if (rawDate.isNotEmpty) {
                          final parsed = appParseYmd(rawDate);
                          eventDate = parsed == null
                              ? rawDate.trim()
                              : appFormatYmd(parsed);
                        }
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
                AppDatePickerField(
                  key: const ValueKey('event-date-field'),
                  label: '日期',
                  value: eventDate,
                  clearable: false,
                  onChanged: (v) {
                    final d = appParseYmd(v);
                    if (d != null) setS(() => eventDate = appFormatYmd(d));
                  },
                ),
                const SizedBox(height: 12),
                AppDropdownField<String>(
                  key: const ValueKey('event-category-field'),
                  label: '纪念日分类',
                  value: category,
                  items: [
                    for (final c in const ['生日', '结婚纪念', '节日', '纪念', '其他'])
                      AppDropdownOption<String>(value: c, label: c),
                    if (category.isNotEmpty &&
                        !const ['生日', '结婚纪念', '节日', '纪念', '其他'].contains(category))
                      AppDropdownOption<String>(value: category, label: category),
                  ],
                  allowCustom: true,
                  customLabel: '自定义分类…',
                  customDialogTitle: '自定义纪念日分类',
                  onChanged: (v) {
                    final next = (v ?? '').trim();
                    setS(() => category = next.isEmpty ? '纪念' : next);
                  },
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
        eventDate.trim().isNotEmpty) {
      await widget.state.addFamilyEvent(
        title: titleCtrl.text,
        eventDate: eventDate,
        repeatYearly: repeat,
        category: category,
        notes: notesCtrl.text,
      );
    }
  }
}
