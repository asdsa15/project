// LifeOS 2.8.x · 家庭「谁在负责」只读投影（§5.1）。
//
// 只使用 AppState 已同步、当前成员有权查看的数据：
//   - 全家可见（owner_id 为空）且未完成 / 未删除的待办 → 家庭任务；
//   - 待接手（offered）/ 已接手（accepted）的交接（task_handoffs）。
//
// 不发明负责人：只有能对应当前成员或 familyMembers 里真实姓名的 assignee 才
// 归到「我 / 某成员」；缺失或无法识别时归入「未指定」。私人待办（owner_id 非空）、
// 交接备注、账本等私有内容不进入投影。不触网、不写记录、不依赖 AI。
//
// 本区块挂在根 MaterialApp（flutter/material）下，与 family_plan_hub_page 一致。
// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../../services/app_state.dart';

/// 责任记录的种类。界面标签固定为「家庭任务」「交接」。
enum ResponsibilityKind { familyTask, handoff }

/// 一条责任记录的下一步状态。
enum ResponsibilityBucket {
  /// 交接待我接手（offered 且 assignee 是我）。
  waitingForMe,

  /// 交接我已接手（accepted 且 accepted_by 是我）。
  acceptedByMe,

  /// 交接等别人处理（等对方接手 / 对方已接手待完成 / 负责人缺失）。
  waitingOthers,

  /// 共享待办（负责人可能是我、某成员或未指定）。
  familyTask,
}

/// 投影中的一条只读责任记录。字段均为展示所需的授权摘要。
class ResponsibilityItem {
  const ResponsibilityItem({
    required this.id,
    required this.sourceId,
    required this.kind,
    required this.title,
    required this.groupKey,
    required this.groupLabel,
    required this.bucket,
    required this.nextStep,
    this.due,
  });

  /// 稳定且唯一的键：`task:<todo id>` / `handoff:<handoff id>`。
  final String id;

  /// 原始记录 id，不含类型前缀。
  final String sourceId;

  final ResponsibilityKind kind;

  /// 授权摘要：仅标题，不含 note / 账本等私有内容。
  final String title;

  /// 负责人分组键：`me` / `member:<成员 id>` / `unassigned`。
  final String groupKey;

  /// 负责人标签：`我` / 真实成员名 / `未指定`。
  final String groupLabel;

  final ResponsibilityBucket bucket;

  /// 下一步说明，例如「等我接手」「妈妈已接手，待完成」。
  final String nextStep;

  /// 规范化后的截止日期字符串（通常为 YYYY-MM-DD）；无截止时间为 null。
  final String? due;

  bool get isUnassigned => groupKey == 'unassigned';

  String get kindLabel => kind == ResponsibilityKind.familyTask ? '家庭任务' : '交接';
}

/// 按负责人聚合的一组未处理事项。
class ResponsibilityGroup {
  const ResponsibilityGroup({
    required this.key,
    required this.label,
    required this.items,
  });

  final String key;
  final String label;
  final List<ResponsibilityItem> items;
}

/// 只读投影结果。纯函数 [projectFamilyResponsibility] 的产物，不含任何 UI 状态。
class FamilyResponsibilityProjection {
  FamilyResponsibilityProjection({required List<ResponsibilityGroup> groups})
    : groups = List<ResponsibilityGroup>.unmodifiable(groups),
      items = List<ResponsibilityItem>.unmodifiable(
        groups.expand((g) => g.items),
      );

  /// 分组顺序：我 → 其他成员（按姓名、键排序）→ 未指定。
  final List<ResponsibilityGroup> groups;

  /// 按分组顺序拍平后的记录。
  final List<ResponsibilityItem> items;

  int get total => items.length;

  int get assignedCount => items.where((i) => !i.isUnassigned).length;

  int get unassignedCount => total - assignedCount;

  int get taskCount =>
      items.where((i) => i.kind == ResponsibilityKind.familyTask).length;

  int get handoffCount =>
      items.where((i) => i.kind == ResponsibilityKind.handoff).length;

  int get waitingForMeCount =>
      items.where((i) => i.bucket == ResponsibilityBucket.waitingForMe).length;

  int get acceptedByMeCount =>
      items.where((i) => i.bucket == ResponsibilityBucket.acceptedByMe).length;

  int get waitingOthersCount =>
      items.where((i) => i.bucket == ResponsibilityBucket.waitingOthers).length;

  bool get isEmpty => items.isEmpty;

  /// 顶部摘要：不臆造负责人，未指定数量单独说明。
  String get summaryText {
    if (isEmpty) return '暂无需要跟进的家庭任务或交接';
    final base = '$total 项待跟进：$assignedCount 项有人负责';
    return unassignedCount > 0 ? '$base，$unassignedCount 项未指定负责人' : base;
  }
}

String _s(Object? v) => v == null ? '' : v.toString().trim();

bool _truthy(Object? v) {
  if (v == true) return true;
  if (v is num) return v != 0;
  final s = _s(v).toLowerCase();
  return s == '1' || s == 'true' || s == 'yes';
}

String? _normalizeDue(Object? raw) {
  final s = _s(raw);
  if (s.isEmpty) return null;
  final head = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
  if (head != null) {
    return '${head.group(1)}-${head.group(2)}-${head.group(3)}';
  }
  final dt = DateTime.tryParse(s);
  if (dt == null) return s;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year.toString().padLeft(4, '0')}-${two(dt.month)}-${two(dt.day)}';
}

class _Person {
  const _Person(this.key, this.label);

  static const _Person me = _Person('me', '我');
  static const _Person unassigned = _Person('unassigned', '未指定');

  final String key;
  final String label;

  bool get isMe => key == 'me';
  bool get isUnassigned => key == 'unassigned';
}

class _People {
  _People({
    required List<Map<String, dynamic>> members,
    Map<String, dynamic>? currentMember,
  }) : meId = _s(currentMember?['id']) {
    for (final m in members) {
      final id = _s(m['id']);
      final name = _s(m['name']);
      if (id.isNotEmpty && name.isNotEmpty) {
        names.putIfAbsent(id, () => name);
      }
    }
    final myName = _s(currentMember?['name']);
    if (meId.isNotEmpty && myName.isNotEmpty) {
      names.putIfAbsent(meId, () => myName);
    }
  }

  final String meId;
  final Map<String, String> names = <String, String>{};

  /// 先按成员 id 对应真实姓名，再退到行内自带的名字；都没有 → 未指定。
  /// 不拿 id 当姓名，也不把无法识别的人算到「别人」以外的地方。
  _Person resolve(String rawId, {String fallbackName = ''}) {
    final id = rawId.trim();
    if (id.isEmpty) return _Person.unassigned;
    if (meId.isNotEmpty && id == meId) return _Person.me;
    final name = names[id] ?? fallbackName.trim();
    if (name.isNotEmpty) return _Person('member:$id', name);
    return _Person.unassigned;
  }
}

int _groupRank(String key) {
  if (key == 'me') return 0;
  if (key == 'unassigned') return 2;
  return 1;
}

int _bucketRank(ResponsibilityBucket b) {
  switch (b) {
    case ResponsibilityBucket.waitingForMe:
      return 0;
    case ResponsibilityBucket.acceptedByMe:
      return 1;
    case ResponsibilityBucket.waitingOthers:
      return 2;
    case ResponsibilityBucket.familyTask:
      return 3;
  }
}

int _compareDue(String? a, String? b) {
  if (a == null && b == null) return 0;
  if (a == null) return 1;
  if (b == null) return -1;
  return a.compareTo(b);
}

/// 纯投影：输入 AppState 中的原始列表，输出只读的「谁在负责」分组。
///
/// 排除规则：
/// - 已删除 / 已完成的待办；已删除、已完成、已拒绝、已撤回的交接；
/// - 私人待办（owner_id 非空）不进入家庭视图；
/// - 同一 id 的重复行只取一次；
/// - 若待接手/已接手的交接明确来源于某个待办（source_type=todo），
///   该待办只由交接行代表一次，避免同一事项重复计数。
///
/// 排序稳定：我 → 其他成员（姓名、键）→ 未指定；组内按截止时间（无截止在后）、
/// 状态顺序、稳定 id 排序。
FamilyResponsibilityProjection projectFamilyResponsibility({
  required List<Map<String, dynamic>> todos,
  required List<Map<String, dynamic>> handoffs,
  required List<Map<String, dynamic>> members,
  Map<String, dynamic>? currentMember,
}) {
  final people = _People(members: members, currentMember: currentMember);
  final items = <ResponsibilityItem>[];

  // 先筛出仍待处理的交接，并记录它们已经代表的来源待办。
  final seenHandoffIds = <String>{};
  final openHandoffs = <Map<String, dynamic>>[];
  final linkedTodoIds = <String>{};
  for (final row in handoffs) {
    final id = _s(row['id']);
    if (id.isEmpty || !seenHandoffIds.add(id)) continue;
    if (_s(row['deleted_at']).isNotEmpty) continue;
    final status = _s(row['status']);
    if (status != 'offered' && status != 'accepted') continue;
    openHandoffs.add(row);
    if (_s(row['source_type']) == 'todo') {
      final sourceId = _s(row['source_id']);
      if (sourceId.isNotEmpty) linkedTodoIds.add(sourceId);
    }
  }

  // 共享待办：owner_id 为空 = 全家可见；缺字段时同样视为共享，但绝不展示
  // owner_id 属于某个成员的私人待办。
  final seenTodoIds = <String>{};
  for (final row in todos) {
    final id = _s(row['id']);
    if (id.isEmpty || !seenTodoIds.add(id)) continue;
    if (_s(row['deleted_at']).isNotEmpty) continue;
    if (_truthy(row['is_completed'])) continue;
    if (_s(row['owner_id']).isNotEmpty) continue;
    if (linkedTodoIds.contains(id)) continue;
    final rawTitle = _s(row['title']);
    final person = people.resolve(
      _s(row['assignee_id']),
      fallbackName: _s(row['assignee_name']),
    );
    final nextStep = person.isMe
        ? '由我负责'
        : (person.isUnassigned ? '待指定负责人' : '由${person.label}负责');
    items.add(
      ResponsibilityItem(
        id: 'task:$id',
        sourceId: id,
        kind: ResponsibilityKind.familyTask,
        title: rawTitle.isEmpty ? '未命名任务' : rawTitle,
        groupKey: person.key,
        groupLabel: person.label,
        bucket: ResponsibilityBucket.familyTask,
        nextStep: nextStep,
        due: _normalizeDue(row['due_date']),
      ),
    );
  }

  // 交接：只有 offered / accepted 仍未处理完。
  for (final row in openHandoffs) {
    final id = _s(row['id']);
    final status = _s(row['status']);
    final assigneeId = _s(row['assignee_id']);
    final acceptedBy = _s(row['accepted_by']);
    final rawTitle = _s(row['title']);
    final title = rawTitle.isEmpty ? '未命名任务' : rawTitle;

    late _Person person;
    late ResponsibilityBucket bucket;
    late String nextStep;

    if (status == 'offered') {
      person = people.resolve(
        assigneeId,
        fallbackName: _s(row['assignee_name']),
      );
      if (people.meId.isNotEmpty && assigneeId == people.meId) {
        bucket = ResponsibilityBucket.waitingForMe;
        nextStep = '等我接手';
      } else {
        bucket = ResponsibilityBucket.waitingOthers;
        nextStep = person.isUnassigned ? '待指定接手人' : '等${person.label}接手';
      }
    } else {
      // accepted：谁落实「已接手」就以谁为当前负责人；旧数据没有 accepted_by
      // 时退回 assignee。
      final effectiveId = acceptedBy.isNotEmpty ? acceptedBy : assigneeId;
      person = people.resolve(
        effectiveId,
        fallbackName: _s(row['assignee_name']),
      );
      final mine =
          people.meId.isNotEmpty &&
          (acceptedBy == people.meId ||
              (acceptedBy.isEmpty && assigneeId == people.meId));
      if (mine) {
        bucket = ResponsibilityBucket.acceptedByMe;
        nextStep = '我已接手，待完成';
      } else {
        bucket = ResponsibilityBucket.waitingOthers;
        nextStep = person.isUnassigned ? '待确认谁在跟进' : '${person.label}已接手，待完成';
      }
    }

    items.add(
      ResponsibilityItem(
        id: 'handoff:$id',
        sourceId: id,
        kind: ResponsibilityKind.handoff,
        title: title,
        groupKey: person.key,
        groupLabel: person.label,
        bucket: bucket,
        nextStep: nextStep,
        due: _normalizeDue(row['due_date']),
      ),
    );
  }

  final buckets = <String, List<ResponsibilityItem>>{};
  final labels = <String, String>{};
  for (final item in items) {
    buckets.putIfAbsent(item.groupKey, () => <ResponsibilityItem>[]).add(item);
    labels[item.groupKey] = item.groupLabel;
  }
  for (final list in buckets.values) {
    list.sort((a, b) {
      final due = _compareDue(a.due, b.due);
      if (due != 0) return due;
      final bucket = _bucketRank(a.bucket) - _bucketRank(b.bucket);
      if (bucket != 0) return bucket;
      return a.id.compareTo(b.id);
    });
  }
  final keys = buckets.keys.toList()
    ..sort((a, b) {
      final rank = _groupRank(a) - _groupRank(b);
      if (rank != 0) return rank;
      final label = (labels[a] ?? '').compareTo(labels[b] ?? '');
      if (label != 0) return label;
      return a.compareTo(b);
    });

  return FamilyResponsibilityProjection(
    groups: <ResponsibilityGroup>[
      for (final key in keys)
        ResponsibilityGroup(
          key: key,
          label: labels[key] ?? '未指定',
          items: List<ResponsibilityItem>.unmodifiable(buckets[key]!),
        ),
    ],
  );
}

/// 从 AppState 取只读投影；不修改、不持久化、不触发同步。
FamilyResponsibilityProjection familyResponsibilityFromState(AppState state) {
  return projectFamilyResponsibility(
    todos: state.todos,
    handoffs: state.taskHandoffs,
    members: state.familyMembers,
    currentMember: state.currentMember,
  );
}

/// 家庭协作入口页上的「谁在负责」只读卡片。
///
/// 监听 [state] 的缓存刷新；展开后按负责人查看未完成的事项。
class FamilyResponsibilitySection extends StatelessWidget {
  const FamilyResponsibilitySection({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        return _ResponsibilityCard(
          projection: familyResponsibilityFromState(state),
        );
      },
    );
  }
}

class _ResponsibilityCard extends StatelessWidget {
  const _ResponsibilityCard({required this.projection});

  final FamilyResponsibilityProjection projection;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = projection;
    return Material(
      key: const ValueKey('responsibility_section'),
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  Icons.assignment_ind_outlined,
                  size: 20,
                  color: cs.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '谁在负责',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                Text(
                  '只读',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              p.summaryText,
              key: const ValueKey('responsibility_summary'),
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            if (!p.isEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final group in p.groups) _countChip(cs, group),
                ],
              ),
              if (p.handoffCount > 0) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  '交接：等我接手 ${p.waitingForMeCount} · 我已接手 ${p.acceptedByMeCount} · 等别人处理 ${p.waitingOthersCount}',
                  key: const ValueKey('responsibility_handoff_buckets'),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 4),
              Theme(
                data: Theme.of(context)
                    .copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  key: const ValueKey('responsibility_details'),
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 2),
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  title: Text(
                    '查看谁在负责什么（${p.total} 项）',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                  children: <Widget>[
                    for (final group in p.groups) _groupBlock(context, group),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 4),
            Text(
              p.isEmpty ? '只读 · 仅统计本机已同步的共享待办与交接；不包含私人待办。' : '只读 · 统计本机已同步的共享待办与交接；家务轮值、车辆任务未缓存到 AppState，暂未计入。未指定 = 原记录没有可识别的负责人。',
              key: const ValueKey('responsibility_scope_note'),
              style: TextStyle(
                fontSize: 11,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _countChip(ColorScheme cs, ResponsibilityGroup group) {
    return Container(
      key: ValueKey('responsibility_count_${group.key}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '${group.label} ${group.items.length}',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: cs.onSecondaryContainer,
        ),
      ),
    );
  }

  Widget _groupBlock(BuildContext context, ResponsibilityGroup group) {
    final cs = Theme.of(context).colorScheme;
    final IconData icon;
    if (group.key == 'me') {
      icon = Icons.person_rounded;
    } else if (group.key == 'unassigned') {
      icon = Icons.help_outline_rounded;
    } else {
      icon = Icons.person_outline_rounded;
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 4),
            child: Row(
              children: <Widget>[
                Icon(icon, size: 16, color: cs.primary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    group.label,
                    key: ValueKey('responsibility_group_${group.key}'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                Text(
                  '${group.items.length} 项',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          for (final item in group.items) _itemRow(context, item),
        ],
      ),
    );
  }

  Widget _itemRow(BuildContext context, ResponsibilityItem item) {
    final cs = Theme.of(context).colorScheme;
    final icon = item.kind == ResponsibilityKind.handoff
        ? Icons.swap_horiz_rounded
        : Icons.checklist_rtl_rounded;
    return Padding(
      key: ValueKey('responsibility_item_${item.id}'),
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 15, color: cs.onSurfaceVariant),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.title,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Wrap(
                  spacing: 6,
                  runSpacing: 3,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    _kindBadge(cs, item.kindLabel),
                    Text(
                      item.nextStep,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.3,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if (item.due != null)
                      Text(
                        '截止 ${item.due}',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.3,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _kindBadge(ColorScheme cs, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: cs.onPrimaryContainer,
        ),
      ),
    );
  }
}
