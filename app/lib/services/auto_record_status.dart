// 自动记账状态速览（纯投影，可单测，不依赖 MethodChannel / SharedPreferences）。
//
// 只回答四个事实，并明确区分「没有捕获」与「异常」：
// - 通知权限：来自原生 CaptureHealth.notificationAccess；
// - 最近捕获：来自原生 / 已入账自动流水的最近捕获时间；
// - 待上传：只统计离线写队列（OutboxService）的 pending + failed 条数；
// - 最近成功同步：只使用 AppState 已有的真实同步时间（lastSyncedAt，或持久化的
//   lastSyncTime），没有记录就如实显示「暂无记录」，绝不编造时间。
//
// 长时间没有捕获（超过 staleAfter）只表示「近期暂无新捕获」，不等于掉线或权限异常；
// 只有权限被关闭、监听服务明确报告未连接、或存在未核对的监听中断记录时，
// [AutoRecordStatus.explicitIssue] 才非空。

import 'package:flutter/foundation.dart';

import 'capture_health.dart';

/// 状态事实的语义色调（纯数据，不依赖 Theme）。
enum AutoRecordFactTone {
  /// 中性信息，不代表异常。
  neutral,

  /// 明确的正常 / 已就绪。
  ok,

  /// 明确的异常（权限关闭、上传失败等）；「暂无捕获」不使用此色调。
  warn,
}

/// 一条状态事实：固定标签 + 当前值 + 补充说明。
@immutable
class AutoRecordStatusFact {
  const AutoRecordStatusFact({
    required this.key,
    required this.label,
    required this.value,
    this.detail = '',
    this.tone = AutoRecordFactTone.neutral,
  });

  /// 稳定标识：notification_permission / last_capture / pending_upload / last_sync。
  final String key;

  /// 固定中文标签：通知权限 / 最近捕获 / 待上传 / 最近成功同步。
  final String label;

  /// 当前值（如「已开启」「5 分钟前」「2 笔」「暂无记录」）。
  final String value;

  /// 补充说明（可以为空）。
  final String detail;

  final AutoRecordFactTone tone;
}

/// 自动记账状态速览的四项事实。
@immutable
class AutoRecordStatus {
  const AutoRecordStatus({
    required this.notificationPermission,
    required this.lastCapture,
    required this.pendingUpload,
    required this.lastSync,
    this.explicitIssue,
  });

  final AutoRecordStatusFact notificationPermission;
  final AutoRecordStatusFact lastCapture;
  final AutoRecordStatusFact pendingUpload;
  final AutoRecordStatusFact lastSync;

  /// 仅当存在明确的权限 / 引擎故障信号时非空；长时间没有捕获永远不会触发。
  final String? explicitIssue;

  bool get hasExplicitIssue => explicitIssue != null;

  /// 按界面展示顺序返回四项事实。
  List<AutoRecordStatusFact> get facts => <AutoRecordStatusFact>[
    notificationPermission,
    lastCapture,
    pendingUpload,
    lastSync,
  ];
}

/// 状态卡上的直达操作：三种典型状态分别给不同的下一步。
enum AutoRecordStatusAction {
  /// 通知使用权未开启：直接去系统授权。
  authorize,

  /// 离线写队列有失败条目：直接重试上传。
  retryUpload,

  /// 近期没有捕获（尚未捕获或长期无新捕获）：不判掉线，给文件补导入口。
  importBills,
}

/// 根据四项事实推导状态卡主操作（按优先级返回，最多一个）。
///
/// - 权限未开启 → [AutoRecordStatusAction.authorize]
/// - 有失败待重试的离线写条目 → [AutoRecordStatusAction.retryUpload]
/// - 尚未捕获 / 近期暂无新捕获 → [AutoRecordStatusAction.importBills]
/// - 其余（健康、无法读取）→ null；「补导账单」作为常驻次操作仍在界面上可达。
AutoRecordStatusAction? autoRecordPrimaryAction(AutoRecordStatus status) {
  if (status.notificationPermission.tone == AutoRecordFactTone.warn) {
    return AutoRecordStatusAction.authorize;
  }
  if (status.pendingUpload.tone == AutoRecordFactTone.warn) {
    return AutoRecordStatusAction.retryUpload;
  }
  if (status.lastCapture.tone != AutoRecordFactTone.ok) {
    return AutoRecordStatusAction.importBills;
  }
  return null;
}

DateTime? _parseLastSyncTime(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return null;
  return DateTime.tryParse(text)?.toLocal();
}

String _shortTime(DateTime at) {
  final local = at.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 把本机健康快照、离线写队列计数与真实同步时间投影成四项状态事实。
///
/// [health] 为 null 或 `available == false` 时，权限 / 捕获如实显示「无法读取」，
/// 不会误报为「未开启」或「掉线」。
/// [pendingOutboxCount] / [failedOutboxCount] 只应传入离线写队列的计数，
/// 不要把本机待确认 / 待核对的自动记账流水算进去。
/// [hasLocalState] 为 false 表示尚未登录 / 无法读取本机记账状态，
/// 此时待上传显示「暂不可用」而不是虚构的 0。
AutoRecordStatus projectAutoRecordStatus({
  required CaptureHealth? health,
  required DateTime now,
  int pendingOutboxCount = 0,
  int failedOutboxCount = 0,
  DateTime? lastSyncedAt,
  String? lastSyncTime,
  bool hasLocalState = true,
  Duration staleAfter = kCaptureStaleAfter,
}) {
  final h = (health != null && health.available) ? health : null;
  final pending = pendingOutboxCount < 0 ? 0 : pendingOutboxCount;
  final failed = failedOutboxCount < 0 ? 0 : failedOutboxCount;
  final captureAge = h?.captureAge(now);
  final captureFresh = captureAge != null && captureAge <= staleAfter;

  // ---- 通知权限 -----------------------------------------------------------
  final AutoRecordStatusFact notificationPermission;
  if (h == null) {
    notificationPermission = const AutoRecordStatusFact(
      key: 'notification_permission',
      label: '通知权限',
      value: '无法读取',
      detail: '当前设备可能不是 Android，或原生能力暂不可用，可手动前往系统设置检查。',
    );
  } else if (!h.notificationAccess) {
    notificationPermission = const AutoRecordStatusFact(
      key: 'notification_permission',
      label: '通知权限',
      value: '未开启',
      detail: '开启「通知使用权」后才能读取微信 / 支付宝 / 银行支付通知；本机不会上传通知原文。',
      tone: AutoRecordFactTone.warn,
    );
  } else {
    notificationPermission = const AutoRecordStatusFact(
      key: 'notification_permission',
      label: '通知权限',
      value: '已开启',
      tone: AutoRecordFactTone.ok,
    );
  }

  // ---- 最近捕获 -----------------------------------------------------------
  final AutoRecordStatusFact lastCapture;
  if (h == null) {
    lastCapture = const AutoRecordStatusFact(
      key: 'last_capture',
      label: '最近捕获',
      value: '无法读取',
      detail: '暂时无法读取捕获状态，可下拉刷新重试。',
    );
  } else {
    final last = h.lastEventAt;
    final age = h.captureAge(now);
    final stale = age != null && age > staleAfter;
    if (last == null) {
      lastCapture = const AutoRecordStatusFact(
        key: 'last_capture',
        label: '最近捕获',
        value: '尚未捕获',
        detail: '完成一笔支付后会自动更新；尚未捕获不等于掉线。',
      );
    } else if (stale) {
      lastCapture = AutoRecordStatusFact(
        key: 'last_capture',
        label: '最近捕获',
        value: formatCaptureAge(last, now),
        detail:
            '已开启，近期暂无新捕获（不等于掉线）。最近一次捕获：${_shortTime(last)}。'
            '若期间确实付过款却未捕获，再检查电池优化与自启动设置。',
      );
    } else {
      lastCapture = AutoRecordStatusFact(
        key: 'last_capture',
        label: '最近捕获',
        value: formatCaptureAge(last, now),
        detail: '接收支付通知正常；最近一次捕获：${_shortTime(last)}。',
        tone: AutoRecordFactTone.ok,
      );
    }
  }

  // ---- 待上传（仅离线写队列） ---------------------------------------------
  final AutoRecordStatusFact pendingUpload;
  if (!hasLocalState) {
    pendingUpload = const AutoRecordStatusFact(
      key: 'pending_upload',
      label: '待上传',
      value: '暂不可用',
      detail: '登录后可查看离线写队列；本机待核验账单不会计为上传失败。',
    );
  } else {
    final total = pending + failed;
    if (total == 0) {
      pendingUpload = const AutoRecordStatusFact(
        key: 'pending_upload',
        label: '待上传',
        value: '0 笔',
        detail: '统计范围：仅离线写队列（pending + failed，不含本机待确认 / 待核对的自动记账流水）；当前为空。',
      );
    } else {
      pendingUpload = AutoRecordStatusFact(
        key: 'pending_upload',
        label: '待上传',
        value: '$total 笔',
        detail:
            '统计范围：仅统计离线写队列（不含本机待核验账单）。'
            '待上传 $pending 笔，失败待重试 $failed 笔。',
        tone: failed > 0 ? AutoRecordFactTone.warn : AutoRecordFactTone.neutral,
      );
    }
  }

  // ---- 最近成功同步 -------------------------------------------------------
  final AutoRecordStatusFact lastSync;
  final syncAt = lastSyncedAt ?? _parseLastSyncTime(lastSyncTime);
  if (syncAt == null) {
    lastSync = AutoRecordStatusFact(
      key: 'last_sync',
      label: '最近成功同步',
      value: '暂无记录',
      detail: hasLocalState
          ? '还没有成功同步的记录；完成一次同步后才会显示真实时间。'
          : '登录并完成一次同步后才会显示真实时间。',
    );
  } else {
    lastSync = AutoRecordStatusFact(
      key: 'last_sync',
      label: '最近成功同步',
      value: formatCaptureAge(syncAt, now),
      detail: '成功同步时间：${_shortTime(syncAt)}。',
      tone: AutoRecordFactTone.ok,
    );
  }

  // ---- 明确故障（仅权限 / 引擎信号，不含「久未捕获」） ---------------------
  String? explicitIssue;
  if (h != null) {
    if (!h.notificationAccess) {
      explicitIssue = '通知权限未开启：自动记账不会捕获支付通知。';
    } else if (h.hasUnackedOutage) {
      explicitIssue = '检测到监听服务曾中断，期间支付可能漏记，请核对补录。';
    } else if (h.listenerConnected == false && captureFresh) {
      // 只在最近确有捕获（服务本应在线）时，才把心跳断连视为明确的引擎故障。
      // 尚未捕获或长期没有新捕获只说明近期没有支付通知，不能据此显示「掉线」。
      explicitIssue = '监听服务未连接：支付通知可能无法被接收，请检查保活设置或重新检测。';
    }
  }

  return AutoRecordStatus(
    notificationPermission: notificationPermission,
    lastCapture: lastCapture,
    pendingUpload: pendingUpload,
    lastSync: lastSync,
    explicitIssue: explicitIssue,
  );
}
