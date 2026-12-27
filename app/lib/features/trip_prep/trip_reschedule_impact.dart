// LifeOS · T13「改一处先看影响」：把改签预览映射成共享三栏。
//
// 只读取服务端已有的 reschedule/preview 只读响应（当前用户有权看到的行程数据），
// 不新增任何写操作，也不在客户端推算未返回的字段。

import '../change_impact/change_impact_models.dart';
import 'trip_prep_api.dart';

/// 把一次改签预览（[preview] 来自 `POST /api/trip-prep/:tripId/reschedule/preview`）
/// 映射为共享的三栏影响清单：本次要改 / 保留不动 / 需要核对。
ChangeImpactPreview buildTripRescheduleImpactPreview(Map<String, dynamic> preview) {
  final from = asMap(preview['from']);
  final to = asMap(preview['to']);
  final counts = asMap(preview['counts']);
  final pending = asMapList(preview['pending']);
  final completed = asMapList(preview['completed_unchanged']);
  final dropped = asMapList(preview['dropped_unchanged']);

  final oldDep = asText(from['departure_date']);
  final oldRet = asText(from['return_date']);
  final newDep = asText(to['departure_date']);
  final newRet = asText(to['return_date']);
  final version = asInt(preview['version'], 0);

  final willChange = <ChangeImpactLine>[];
  final keep = <ChangeImpactLine>[];
  final manual = <ChangeImpactLine>[];

  // ---- 本次要改 ----------------------------------------------------------
  if (oldDep != newDep) {
    willChange.add(ChangeImpactLine(
      key: 'departure',
      title: '出发日期：$oldDep → $newDep',
      detail: '行程从新的出发日开始；未完成待办的到期日按新的出发日重算。',
    ));
  } else {
    keep.add(const ChangeImpactLine(
      key: 'departure',
      title: '出发日期不变',
      detail: '新出发日与当前行程一致。',
    ));
  }
  if (oldRet != newRet) {
    willChange.add(ChangeImpactLine(
      key: 'return',
      title: '返程日期：$oldRet → $newRet',
      detail: '返程日改为新日期；已完成事项仍按各自的到期日保留。',
    ));
  } else {
    keep.add(const ChangeImpactLine(
      key: 'return',
      title: '返程日期不变',
      detail: '新返程日与当前行程一致。',
    ));
  }

  for (final task in pending) {
    final id = asText(task['id']);
    final title = asText(task['title'], '准备事项');
    final fromDue = asText(task['from_due_date']);
    final toDue = asText(task['to_due_date']);
    if (asBool(task['moves'])) {
      willChange.add(ChangeImpactLine(
        key: 'pending-$id',
        title: '「$title」到期 $fromDue → $toDue',
        detail: '仍是未完成待办：只移动到期日，内容与完成状态不变。',
      ));
    } else {
      keep.add(ChangeImpactLine(
        key: 'pending-$id',
        title: '「$title」到期 $toDue（不变）',
        detail: '这条未完成待办不需要移动到期日。',
      ));
    }
  }
  if (pending.isEmpty) {
    willChange.add(const ChangeImpactLine(
      key: 'pending-none',
      title: '没有需要移动的未完成待办',
      detail: '改期只调整行程日期，不会新增或复制任何待办。',
    ));
  }

  // ---- 保留不动 ----------------------------------------------------------
  final completedDue = asInt(counts['completed_untouched'], completed.length);
  if (completed.isNotEmpty) {
    keep.add(ChangeImpactLine(
      key: 'completed',
      title: '已完成 $completedDue 项：原到期日与完成时间都不动',
      detail: completed
          .map((t) => '「${asText(t['title'], '准备事项')}」到期 ${asText(t['due_date'])}')
          .join('；'),
    ));
  } else {
    keep.add(const ChangeImpactLine(
      key: 'completed',
      title: '没有已完成事项需要保留',
      detail: '本次不会改动任何已完成事项。',
    ));
  }
  final droppedCount = asInt(counts['dropped_untouched'], dropped.length);
  if (dropped.isNotEmpty) {
    keep.add(ChangeImpactLine(
      key: 'dropped',
      title: '已丢弃 $droppedCount 项：保持丢弃，不恢复也不删除',
      detail: dropped.map((t) => '「${asText(t['title'], '准备事项')}」').join('；'),
    ));
  } else {
    keep.add(const ChangeImpactLine(
      key: 'dropped',
      title: '没有已丢弃事项受影响',
      detail: '本次不会恢复任何已丢弃事项。',
    ));
  }
  keep.add(const ChangeImpactLine(
    key: 'tasks-not-added',
    title: '不新增、不重复待办',
    detail: '只更新现有未完成待办的到期日；任务条数不变，也不会产生新任务。',
  ));
  keep.add(const ChangeImpactLine(
    key: 'other-data',
    title: '其他行程数据与已记录费用不动',
    detail: '不自动新增、删除或修改费用/支出记录，也不会自动退款；备注与其他行程字段保持原样。',
  ));

  // ---- 需要核对 ----------------------------------------------------------
  manual.add(const ChangeImpactLine(
    key: 'expense',
    title: '费用、账单与退款请手工核对',
    detail: '改期不会改动已记录的费用、账单或退款；如需调整，请在对应入口自行核对处理。',
  ));
  manual.add(const ChangeImpactLine(
    key: 'calendar',
    title: '日历与外部提醒请手工核对',
    detail: '家庭日历、手机日历或第三方提醒不会随改期自动移动，请自行确认是否需要手动更新。',
  ));
  manual.add(const ChangeImpactLine(
    key: 'companions',
    title: '同行成员与家人请自行告知',
    detail: '对方看到的行程日期会更新；如有共同安排、订票或约定，请自行确认。',
  ));
  manual.add(ChangeImpactLine(
    key: 'version',
    title: version > 0 ? '确认时会复查行程版本（当前 v$version）' : '确认时会复查行程版本',
    detail: '若期间有人更新了行程，会提示你重新预览，不会直接把改期写进去。',
  ));

  return ChangeImpactPreview(
    title: '改签前，先看影响',
    summary: '新行程：$newDep 出发 → $newRet 返程。确认前不会改动任何数据。',
    willChange: willChange,
    keep: keep,
    manualCheck: manual,
    confirmLabel: '确认改签',
    cancelLabel: '先不改签',
    version: version > 0 ? version : null,
  );
}

/// 便于测试与无障碍文案复用：三栏行数摘要（本次要改 N 项 · 保留不动 N 项 · 需要核对 N 项）。
String tripRescheduleImpactCounts(ChangeImpactPreview preview) =>
    '本次要改 ${preview.willChange.length} 项 · 保留不动 ${preview.keep.length} 项 · 需要核对 ${preview.manualCheck.length} 项';
