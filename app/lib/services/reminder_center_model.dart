// 提醒中心只读展示模型（§5.1「设置能查到某项提醒的来源、是否仅本机、最后同步时间及如何关闭」）。
//
// 数据来源只有两处：
//  - AppState.buildReminderPlan：与 scheduleReminders 共用同一计划，不触发原生/网络副作用；
//  - AppState 里的成员提醒设置、成员身份与最近同步时间。
// 本文件不调用 NativeBridge、不发请求、不修改 AppState；页面只负责渲染这里的结果。

import 'app_state.dart';
import 'reminders.dart';

/// 待核对账单汇总提醒的来源 kind。它由待核对数量驱动，不受提醒分类开关控制。
const String pendingReviewKind = 'pending_reviews';

/// 一条未来计划提醒（对应 planReminders 生成的一条本机通知）。
class ReminderCenterRow {
  const ReminderCenterRow({
    required this.kind,
    required this.sourceTitle,
    required this.key,
    required this.title,
    required this.body,
    required this.scheduledAt,
    required this.scheduledLabel,
    required this.enabled,
    required this.shiftedByQuietHours,
    required this.provenance,
  });

  /// 来源 kind（reminderLabels 的 key，或 [pendingReviewKind]）。
  final String kind;

  /// 来源展示名（reminderLabels[kind]；待核对账单为「核对账单」）。
  final String sourceTitle;

  /// 与 planReminders 一致的稳定 key；页面用它对行做 ValueKey。
  final String key;

  /// 通知标题（plan entry 的 title）。
  final String title;

  /// 通知正文（与通知栏会显示的内容相同，不含凭据）。
  final String body;

  /// 计划触发时间（本机本地时间）。
  final DateTime scheduledAt;

  /// 计划触发时间的展示值，例如 `2026-12-22 08:00 周二`。
  final String scheduledLabel;

  /// 该条提醒是否已开启并进入计划（进入计划的条目恒为 true）。
  final bool enabled;

  /// 是否因安静时段被顺延（来自 planReminders 的 shifted_by_quiet_hours 标记）。
  final bool shiftedByQuietHours;

  /// 配置归属：分类提醒为成员配置，待核对账单提醒为自动汇总。
  final String provenance;

  /// 当前唯一通道：仅本机系统通知排程，服务器没有推送。
  static const bool localOnly = true;
  static const String localOnlyLabel = '仅本机：是';
  static const String localOnlyDetail = '此提醒只在本机系统通知排程，不经服务器推送';
  static const String localOnlyText = '$localOnlyLabel（$localOnlyDetail）';

  String get scheduledClockLabel =>
      '${_two(scheduledAt.hour)}:${_two(scheduledAt.minute)}';
}

/// 按来源 kind 分组的展示数据。
class ReminderCenterGroup {
  const ReminderCenterGroup({
    required this.kind,
    required this.sourceTitle,
    required this.enabled,
    required this.controlledBySwitch,
    required this.rows,
    required this.offHint,
  });

  final String kind;
  final String sourceTitle;

  /// 分类开关是否开启；待核对账单自动提醒为 true。
  final bool enabled;

  /// 是否由「日常提醒与静默时段」的分类开关控制。
  final bool controlledBySwitch;

  /// 该来源当前的未来计划条目（已按 planReminders 顺序）。
  final List<ReminderCenterRow> rows;

  /// 如何关闭（或重新开启）该来源。
  final String offHint;

  bool get hasRows => rows.isNotEmpty;

  /// 分类已开启，但当前数据没有可排程项目。
  bool get enabledButEmpty => enabled && rows.isEmpty;

  DateTime? get nextAt => rows.isEmpty ? null : rows.first.scheduledAt;

  String get statusLabel {
    if (!enabled) return '已关闭';
    return controlledBySwitch ? '已开启' : '自动排程';
  }
}

/// 提醒中心页面的完整只读视图数据。
class ReminderCenterModel {
  const ReminderCenterModel({
    required this.generatedAt,
    required this.enabledTypes,
    required this.quietHours,
    required this.quietHoursLabel,
    required this.provenance,
    required this.lastSyncLabel,
    required this.hasLastSyncTime,
    required this.hasSavedPrefs,
    required this.rows,
    required this.groups,
  });

  final DateTime generatedAt;

  /// 已开启的提醒分类（仅 reminderLabels 内的 key）。
  final Set<String> enabledTypes;

  /// 原始 quiet_hours 配置值。
  final String quietHours;

  /// 安静时段摘要：`22:00–08:00` 或 `已关闭`。
  final String quietHoursLabel;

  /// 成员配置归属说明，例如「本人设置（甲 · 成员配置）」。
  final String provenance;

  /// 最近同步时间展示值；无数据为 `尚未同步 / 未知`。
  final String lastSyncLabel;

  final bool hasLastSyncTime;

  /// 成员设置里是否有 notify_prefs_json（是否保存过提醒设置）。
  final bool hasSavedPrefs;

  /// 未来计划条目（保持 planReminders 的顺序）。
  final List<ReminderCenterRow> rows;

  /// 来源分组：全部 7 个分类（含已关闭），以及有待核对计划时的「核对账单」。
  final List<ReminderCenterGroup> groups;

  int get enabledTypeCount => enabledTypes.length;
  int get totalTypeCount => reminderLabels.length;
  int get disabledTypeCount => totalTypeCount - enabledTypeCount;
  int get plannedCount => rows.length;
  bool get hasEnabledTypes => enabledTypes.isNotEmpty;

  DateTime? get nextAt => rows.isEmpty ? null : rows.first.scheduledAt;
  String? get nextLabel => nextAt == null ? null : formatReminderTime(nextAt!);

  /// 已开启但当前没有任何可排程数据的分组。
  List<ReminderCenterGroup> get enabledButEmptyGroups =>
      groups.where((g) => g.enabledButEmpty).toList(growable: false);

  /// 仅从 AppState 读取，不调用 NativeBridge，不写网络或本地状态。
  factory ReminderCenterModel.fromState(AppState state, {DateTime? now}) {
    final at = now ?? DateTime.now();
    final settings = state.memberSettings;
    final quiet = settings?['quiet_hours']?.toString() ?? '22:00-08:00';
    return _fromPlan(
      plan: state.buildReminderPlan(now: at),
      enabledTypes: reminderTypes(settings),
      quietHours: quiet,
      now: at,
      provenance: reminderProvenance(
        hasMemberSettings: settings != null,
        memberName: state.currentMember?['name']?.toString() ?? '',
        memberId: state.currentMember?['id']?.toString() ?? '',
      ),
      hasSavedPrefs: settings?['notify_prefs_json'] != null,
      lastSyncedAt: state.lastSyncedAt,
      lastSyncTime: state.lastSyncTime,
    );
  }

  /// 纯函数入口：直接按 planReminders 的入参生成，便于单测固定时间与数据。
  static ReminderCenterModel build({
    required DateTime now,
    required Set<String> enabledTypes,
    required String quietHours,
    required Map<String, List<Map<String, dynamic>>> data,
    String memberId = '',
    String memberName = '',
    String? provenance,
    bool hasSavedPrefs = true,
    DateTime? lastSyncedAt,
    String? lastSyncTime,
  }) {
    final plan = planReminders(
      now,
      enabledTypes,
      quietHours,
      data,
      memberId,
      memberName,
    );
    return _fromPlan(
      plan: plan,
      enabledTypes: enabledTypes,
      quietHours: quietHours,
      now: now,
      provenance:
          provenance ??
          reminderProvenance(
            hasMemberSettings: true,
            memberName: memberName,
            memberId: memberId,
          ),
      hasSavedPrefs: hasSavedPrefs,
      lastSyncedAt: lastSyncedAt,
      lastSyncTime: lastSyncTime,
    );
  }

  static ReminderCenterModel _fromPlan({
    required List<Map<String, dynamic>> plan,
    required Set<String> enabledTypes,
    required String quietHours,
    required DateTime now,
    required String provenance,
    required bool hasSavedPrefs,
    required DateTime? lastSyncedAt,
    required String? lastSyncTime,
  }) {
    final enabledKnown = reminderLabels.keys
        .where(enabledTypes.contains)
        .toSet();

    final rows = <ReminderCenterRow>[];
    for (final entry in plan) {
      final kind = _kindOfPlanEntry(entry);
      final title = entry['title']?.toString() ?? '';
      final sourceTitle =
          reminderLabels[kind] ??
          (kind == pendingReviewKind
              ? '核对账单'
              : (title.isNotEmpty ? title : '其他来源'));
      final atMillis = (entry['at'] as num?)?.toInt() ?? 0;
      final scheduledAt = DateTime.fromMillisecondsSinceEpoch(atMillis);
      rows.add(
        ReminderCenterRow(
          kind: kind,
          sourceTitle: sourceTitle,
          key: entry['key']?.toString() ?? '',
          title: title.isEmpty ? sourceTitle : title,
          body: entry['body']?.toString() ?? '',
          scheduledAt: scheduledAt,
          scheduledLabel: formatReminderTime(scheduledAt),
          enabled: true,
          shiftedByQuietHours: entry['shifted_by_quiet_hours'] == true,
          provenance: kind == pendingReviewKind
              ? '待核对账单自动汇总（受待核对数量驱动）'
              : provenance,
        ),
      );
    }

    final groups = <ReminderCenterGroup>[];
    for (final entry in reminderLabels.entries) {
      final kind = entry.key;
      final sourceTitle = entry.value;
      final enabled = enabledKnown.contains(kind);
      final kindRows = rows
          .where((row) => row.kind == kind)
          .toList(growable: false);
      groups.add(
        ReminderCenterGroup(
          kind: kind,
          sourceTitle: sourceTitle,
          enabled: enabled,
          controlledBySwitch: true,
          rows: kindRows,
          offHint: enabled
              ? '关闭方式：进入「日常提醒与静默时段」，取消勾选「$sourceTitle」并保存。'
              : '需要时进入「日常提醒与静默时段」勾选「$sourceTitle」并保存即可重新开启。',
        ),
      );
    }

    final pendingRows = rows
        .where((row) => row.kind == pendingReviewKind)
        .toList(growable: false);
    if (pendingRows.isNotEmpty) {
      groups.add(
        ReminderCenterGroup(
          kind: pendingReviewKind,
          sourceTitle: '核对账单',
          enabled: true,
          controlledBySwitch: false,
          rows: pendingRows,
          offHint: '关闭方式：处理完所有待核对账单后自动停止；它不受提醒分类开关控制。',
        ),
      );
    }

    // 未来来源 kind 的行也分组展示，避免静默丢行。
    final knownKinds = <String>{...reminderLabels.keys, pendingReviewKind};
    final extraKinds = <String>[];
    for (final row in rows) {
      if (!knownKinds.contains(row.kind) && !extraKinds.contains(row.kind)) {
        extraKinds.add(row.kind);
      }
    }
    for (final kind in extraKinds) {
      final kindRows = rows
          .where((row) => row.kind == kind)
          .toList(growable: false);
      groups.add(
        ReminderCenterGroup(
          kind: kind,
          sourceTitle: kindRows.first.sourceTitle,
          enabled: true,
          controlledBySwitch: false,
          rows: kindRows,
          offHint: '关闭方式：进入「日常提醒与静默时段」调整提醒类型并保存。',
        ),
      );
    }

    final syncAt = _parseLastSync(lastSyncedAt, lastSyncTime);
    return ReminderCenterModel(
      generatedAt: now,
      enabledTypes: enabledKnown,
      quietHours: quietHours,
      quietHoursLabel: quietHoursSummary(quietHours),
      provenance: provenance,
      lastSyncLabel: formatLastSync(lastSyncedAt, lastSyncTime),
      hasLastSyncTime: syncAt != null,
      hasSavedPrefs: hasSavedPrefs,
      rows: List<ReminderCenterRow>.unmodifiable(rows),
      groups: List<ReminderCenterGroup>.unmodifiable(groups),
    );
  }
}

/// 计划时间展示：`yyyy-MM-dd HH:mm 周X`（本机本地时间）。
String formatReminderTime(DateTime at) {
  final local = at.toLocal();
  const weekdays = <String>['一', '二', '三', '四', '五', '六', '日'];
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)} 周${weekdays[local.weekday - 1]}';
}

/// 最近同步时间：优先 lastSyncedAt，其次 lastSyncTime；都没有时返回「尚未同步 / 未知」。
String formatLastSync(DateTime? lastSyncedAt, String? lastSyncTime) {
  final at = _parseLastSync(lastSyncedAt, lastSyncTime);
  if (at == null) return '尚未同步 / 未知';
  return '${at.year}-${_two(at.month)}-${_two(at.day)} '
      '${_two(at.hour)}:${_two(at.minute)}';
}

DateTime? _parseLastSync(DateTime? lastSyncedAt, String? lastSyncTime) {
  if (lastSyncedAt != null) return lastSyncedAt.toLocal();
  final raw = lastSyncTime?.trim() ?? '';
  if (raw.isEmpty) return null;
  return DateTime.tryParse(raw)?.toLocal();
}

/// 安静时段摘要；解析失败时与 planReminders 一样回落到 22:00-08:00，起止相同表示关闭。
String quietHoursSummary(String quiet) {
  final hours = RegExp(r'^(\d\d):00-(\d\d):00$').firstMatch(quiet);
  final start = int.tryParse(hours?[1] ?? '') ?? 22;
  final end = int.tryParse(hours?[2] ?? '') ?? 8;
  if (start == end) return '已关闭';
  return '${_two(start)}:00–${_two(end)}:00';
}

/// 来源展示名。
String reminderSourceTitle(String kind) =>
    kind == pendingReviewKind ? '核对账单' : (reminderLabels[kind] ?? kind);

/// 配置归属说明；“本人设置”指当前登录成员自己的 memberSettings。
String reminderProvenance({
  required bool hasMemberSettings,
  String memberName = '',
  String memberId = '',
}) {
  if (!hasMemberSettings) return '成员配置未载入';
  final name = memberName.trim();
  if (name.isNotEmpty) return '本人设置（$name · 成员配置）';
  if (memberId.trim().isNotEmpty) return '本人设置（当前成员配置）';
  return '本人设置（成员配置）';
}

String _kindOfPlanEntry(Map<String, dynamic> entry) {
  final key = entry['key']?.toString() ?? '';
  if (key.startsWith('pending-review-')) return pendingReviewKind;
  final prefix = key.contains('-') ? key.substring(0, key.indexOf('-')) : key;
  if (reminderLabels.containsKey(prefix)) return prefix;
  final title = entry['title']?.toString() ?? '';
  for (final item in reminderLabels.entries) {
    if (item.value == title) return item.key;
  }
  if (title == '核对账单') return pendingReviewKind;
  return prefix.isEmpty ? 'other' : prefix;
}

String _two(int value) => value.toString().padLeft(2, '0');
