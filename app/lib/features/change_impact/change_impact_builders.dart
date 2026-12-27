// LifeOS · F1/T13：换班确认与车辆预约取消的「改一处先看影响」预览（客户端 dry-run）。
//
// 只读取服务端现有接口已返回、且当前登录成员有权看到的字段：
//   - 换班：只有被邀请的本人（swap.targetId == 我）且请求仍待回应时才可预览接下；
//   - 车辆取消：只有车主本人（errand.ownerId == 我）且任务仍待接受/进行中时才能预览。
// 不满足条件时返回 null：入口按钮本来就不显示，调用方拿到 null 也不会发任何写请求。
// 这里不预测服务端会做额外写入，只陈述现有 API 的真实影响边界。

import '../family_tasks/family_tasks_models.dart';
import 'change_impact_models.dart';

/// 成员名字：优先成员表，其次接口返回的名字，最后退到「家人」。
String changeImpactName(String? id, String? fallback, Map<String, String> names) {
  final key = (id ?? '').trim();
  final fromNames = names[key]?.trim() ?? '';
  if (fromNames.isNotEmpty) return fromNames;
  final raw = (fallback ?? '').trim();
  return raw.isEmpty ? '家人' : raw;
}

/// 接下换班（accept）前的影响预览。非被邀请人/请求已结束 → null。
ChangeImpactPreview? buildChoreSwapAcceptPreview({
  required FtSwap swap,
  required String myId,
  required Map<String, String> names,
}) {
  if (myId.isEmpty || !swap.isProposed || swap.targetId != myId) return null;
  final title = (swap.choreTitle ?? '').trim().isEmpty ? '家务' : swap.choreTitle!.trim();
  final fromName = changeImpactName(swap.fromAssigneeId, swap.fromAssigneeName, names);
  final toName = changeImpactName(swap.targetId, swap.targetName, names);
  final date = swap.occurrenceDate;
  return ChangeImpactPreview(
    title: '接下这次换班前，先看影响',
    summary: '$title · 本轮（$date 起）',
    confirmLabel: '确认接下',
    cancelLabel: '先不接',
    version: swap.version,
    willChange: <ChangeImpactLine>[
      ChangeImpactLine(
        key: 'assignee',
        title: '仅本轮「$title」的负责人改为 $toName（你）',
        detail: '$date 起的本轮轮值：$fromName → $toName。只覆盖这一项家务在本轮的当次轮值。',
      ),
      ChangeImpactLine(
        key: 'swap_status',
        title: '换班请求标记为「已接受」',
        detail: '该待回应请求结束；这条换班请求的待回应提醒会完成，不再提醒。',
      ),
      if (swap.occurrenceVersion > 0)
        ChangeImpactLine(
          key: 'version',
          title: '提交时按版本 ${swap.version} 复查',
          detail: '若期间请求已变化，服务端会拒绝并重新载入最新影响，需要你再次确认。',
        ),
    ],
    keep: <ChangeImpactLine>[
      const ChangeImpactLine(
        key: 'rotation',
        title: '后续轮值仍按原顺序进行',
        detail: '不改家务的轮值顺序（rotation），下一次及之后的轮次仍由原定成员轮值；换班只覆盖本轮这一次。',
      ),
      ChangeImpactLine(
        key: 'others',
        title: '其他家务、其他成员和其他周的轮值不变',
        detail: '只更新「$title」本轮的负责人为 $toName；其他成员仍是各自轮值的负责人。',
      ),
      const ChangeImpactLine(
        key: 'reminders',
        title: '其他提醒不变',
        detail: '只完成这一条换班请求的提醒；其他家务、车辆与账单提醒不受影响。',
      ),
    ],
    manualCheck: <ChangeImpactLine>[
      const ChangeImpactLine(
        key: 'conflict',
        title: '接手前请先核对自己本轮的空闲安排',
        detail: '系统只对当次轮值人本人提示排班冲突。换班后如你有班次排班，会按新的当次轮值人重新判断是否冲突。',
      ),
      const ChangeImpactLine(
        key: 'decline',
        title: '还没确定接手就不要点确认',
        detail: '不确认不会改动任何数据；婉拒、撤回或超时都会保持原轮值人，之后仍按原轮值顺序进行。',
      ),
    ],
  );
}

bool _errandCancellable(FtErrand e) =>
    e.status == errandStatusOpen || e.status == errandStatusAccepted;

/// 取消车辆预约前的影响预览。非车主/任务已结束 → null。
ChangeImpactPreview? buildVehicleCancelPreview({
  required FtErrand errand,
  required String myId,
  required Map<String, String> names,
}) {
  if (myId.isEmpty || errand.ownerId != myId || !_errandCancellable(errand)) return null;
  final e = errand;
  final assigneeName = changeImpactName(e.assigneeId, null, names);
  final manual = <ChangeImpactLine>[
    ChangeImpactLine(
      key: 'expense',
      title: e.hasLinkedExpense ? '已关联的支出不会删除，请自行核对' : '这条任务没有关联支出',
      detail: e.hasLinkedExpense
          ? '取消不会删除、冲销或修改已关联的那笔支出；如果这笔费用实际并未发生，请到账本里自行核对。'
          : '取消不会新增或修改任何账单；如已为这次保养/预约付费，请自行核对账本。',
    ),
    if (e.status == errandStatusAccepted && (e.assigneeId ?? '').isNotEmpty)
      ChangeImpactLine(
        key: 'assignee',
        title: '已有人接手，取消前请先告知 $assigneeName',
        detail: '$assigneeName 会看到这项任务变为「已取消」，之后不能再标记完成。',
      ),
    const ChangeImpactLine(
      key: 'irreversible',
      title: '取消后不能恢复',
      detail: '若仍需家人代办，请重新发起车辆任务；这不会改动车辆上原来的保养/年检日期。',
    ),
  ];
  return ChangeImpactPreview(
    title: '取消这个车辆任务？',
    summary: '${e.title} · ${errandStatusLabel(e.status)} · 原到期日 ${e.originalDueDate}',
    confirmLabel: '确认取消',
    cancelLabel: '先不取消',
    version: e.version,
    willChange: <ChangeImpactLine>[
      ChangeImpactLine(
        key: 'status',
        title: '任务「${e.title}」改为「已取消」',
        detail: '家庭成员会看到「已取消」；原状态「${errandStatusLabel(e.status)}」不再可接手或完成。',
      ),
      const ChangeImpactLine(
        key: 'reminder',
        title: '这条车辆任务的提醒会取消',
        detail: '和任务一起生成的待处理提醒会被取消，不再提醒；其他任务的提醒不受影响。',
      ),
      ChangeImpactLine(
        key: 'version',
        title: '提交时按版本 ${e.version} 复查',
        detail: '若期间任务已被别人更新，服务端会拒绝并重新载入最新影响，需要你再次确认。',
      ),
    ],
    keep: <ChangeImpactLine>[
      ChangeImpactLine(
        key: 'original_due',
        title: '原到期日 ${e.originalDueDate} 会保留',
        detail: '任务上的到期日（${e.dueDate}）与原到期日（${e.originalDueDate}）都不会被改写或清空。',
      ),
      const ChangeImpactLine(
        key: 'private_records',
        title: '车辆资料与保养计划中的私人记录不会被删除或改动',
        detail: '车辆的保养/年检/保险/ETC 日期、维护计划与历史维护记录全部保持原样。',
      ),
      const ChangeImpactLine(
        key: 'others',
        title: '其他预约任务与它们的费用、提醒不动',
        detail: '其他车辆任务仍按原状态与到期日保留；它们的提醒、关联支出都不受本次取消影响。',
      ),
      if (e.note != null && e.note!.trim().isNotEmpty)
        const ChangeImpactLine(
          key: 'note',
          title: '车主分享的任务备注仍随历史保留',
          detail: '已分享到这项任务的备注不会被改写或删除。',
        ),
    ],
    manualCheck: manual,
  );
}
