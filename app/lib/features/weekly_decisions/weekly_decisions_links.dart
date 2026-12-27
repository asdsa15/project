// E3 每周决策：从服务端下发的 route_hint / source_type / source_id
// 解析出可用的站内原记录入口。这里只做“定位”，不拼接、不执行任何路由字符串；
// 每个 source_type 必须同时满足：白名单前缀匹配 + 路径中的 id 与 source_id 一致。
// 解析失败返回 null，页面据此不渲染入口，避免死按钮。

import 'weekly_decisions_models.dart';

/// 决策事项可以回到的站内原记录页面（均复用现有页面，不新建路由）。
enum WeeklyDecisionTarget {
  todos,
  handoffs,
  subscriptions,
  recurringRules,
  reimbursementDetail,
  afterSalesDetail,
}

class _TargetSpec {
  const _TargetSpec({
    required this.target,
    required this.segment,
    required this.destination,
    this.idParts = 1,
  });

  final WeeklyDecisionTarget target;
  final String segment;

  /// 给用户看的落点说明（tooltip / 无障碍语义 / 测试断言）。
  final String destination;

  /// route_hint 里在 `<segment>/` 之后应有的 id 段数。
  /// 普通来源是 1 段（`/<segment>/<source_id>`）；售后条目用 2 段
  /// （`/after-sales/<case_id>/<item_id>`），与 source_id `<case_id>:<item_id>` 对应。
  final int idParts;
}

const Map<String, _TargetSpec> _kSpecs = {
  'todo': _TargetSpec(
    target: WeeklyDecisionTarget.todos,
    segment: 'todos',
    destination: '对应待办（打开待办并定位到该条）',
  ),
  'task_handoff': _TargetSpec(
    target: WeeklyDecisionTarget.handoffs,
    segment: 'task-handoffs',
    destination: '交接列表',
  ),
  'subscription': _TargetSpec(
    target: WeeklyDecisionTarget.subscriptions,
    segment: 'subscriptions',
    destination: '订阅续费管理',
  ),
  'recurring_rule': _TargetSpec(
    target: WeeklyDecisionTarget.recurringRules,
    segment: 'recurring-rules',
    destination: '周期账列表',
  ),
  'reimbursement': _TargetSpec(
    target: WeeklyDecisionTarget.reimbursementDetail,
    segment: 'reimbursements',
    destination: '对应报销单详情',
  ),
  // 售后退货待到账：只在本人周决策出现，点开原售后单详情定位到对应条目。
  'after_sales_item': _TargetSpec(
    target: WeeklyDecisionTarget.afterSalesDetail,
    segment: 'after-sales',
    destination: '对应售后单条目',
    idParts: 2,
  ),
};

/// 解析成功后的原记录定位结果。
class WeeklyDecisionRecordLink {
  const WeeklyDecisionRecordLink({
    required this.target,
    required this.sourceType,
    required this.sourceId,
    required this.routeHint,
    required this.destination,
    required this.sourceParts,
  });

  final WeeklyDecisionTarget target;
  final String sourceType;
  final String sourceId;

  /// source_id 按来源拆开的原始 id 段：一般来源只有 1 段；
  /// after_sales_item 为 `[case_id, item_id]`，页面据此定位原售后单与条目。
  final List<String> sourceParts;

  /// 服务端提示的原始路径（仅用于展示/调试，绝不直接交给 Navigator）。
  final String routeHint;

  /// 落点说明。
  final String destination;

  /// 售后条目才有的条目 id：`sourceParts` 固定为 `[case_id, item_id]`，
  /// 仅当落点是售后详情且恰好拆出两段时返回第二段（用于详情页定位条目）；
  /// 其他来源或结构异常的链接返回 null，调用方不应裸下标访问。
  String? get afterSalesItemId =>
      target == WeeklyDecisionTarget.afterSalesDetail &&
          sourceParts.length == 2
      ? sourceParts[1]
      : null;

  /// 售后条目才有的原单 id（`sourceParts[0]`）；其他来源返回 null。
  String? get afterSalesCaseId =>
      target == WeeklyDecisionTarget.afterSalesDetail &&
          sourceParts.isNotEmpty
      ? sourceParts[0]
      : null;

  @override
  String toString() =>
      'WeeklyDecisionRecordLink(target: $target, sourceType: $sourceType, '
      'sourceId: $sourceId, routeHint: $routeHint)';
}

/// 按 source_type 白名单与 route_hint 解析原记录入口；任一步不合法返回 null。
///
/// 规则：
/// 1. source_type 必须是已知类型，不支持的类型不给入口；
/// 2. route_hint 必须是无 scheme / authority 的绝对路径；
/// 3. 路径必须严格是 `/<expected segment>/<id 段…>`（段数由来源决定，允许尾斜杠、query/fragment 被忽略）；
/// 4. 路径中的 id 段逐个解码、去首尾空白后以 `:` 连接，必须与 source_id（去首尾空白后）完全一致；
/// 5. 任一解码失败都返回 null。
WeeklyDecisionRecordLink? resolveWeeklyDecisionLink(WeeklyDecisionItem item) {
  final spec = _kSpecs[item.sourceType];
  if (spec == null) return null;

  final sourceId = item.sourceId.trim();
  if (sourceId.isEmpty) return null;

  final hint = item.routeHint.trim();
  if (hint.isEmpty) return null;

  final Uri? uri = Uri.tryParse(hint);
  if (uri == null) return null;
  if (uri.hasScheme || uri.hasAuthority) return null;

  final prefix = '/${spec.segment}/';
  final path = uri.path;
  if (!path.startsWith(prefix)) return null;

  final rest = path.substring(prefix.length);
  // 只允许恰好 idParts 个 id 段（可带一个尾斜杠）；多余或缺失子路径都视为不是原记录直链。
  var segmentsPart = rest;
  if (segmentsPart.endsWith('/')) {
    segmentsPart = segmentsPart.substring(0, segmentsPart.length - 1);
  }
  if (segmentsPart.isEmpty) return null;
  final rawParts = segmentsPart.split('/');
  if (rawParts.length != spec.idParts) return null;
  if (rawParts.any((p) => p.isEmpty)) return null;

  List<String> decodedParts;
  try {
    decodedParts = rawParts.map((p) => Uri.decodeComponent(p).trim()).toList();
  } catch (_) {
    return null;
  }
  if (decodedParts.any((p) => p.isEmpty)) return null;
  if (decodedParts.join(':') != sourceId) return null;

  return WeeklyDecisionRecordLink(
    target: spec.target,
    sourceType: item.sourceType,
    sourceId: sourceId,
    routeHint: path,
    destination: spec.destination,
    sourceParts: List<String>.unmodifiable(decodedParts),
  );
}

/// 给入口按钮用的落点说明，例如「去原记录 · 对应待办…」。
String weeklyDecisionOpenTooltip(WeeklyDecisionRecordLink link) =>
    '去原记录（${link.destination}）';
