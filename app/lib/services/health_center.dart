// §13.3 家庭健康中心（客户端模型与纯函数评估，可单测）。
//
// 成员视角的统一「系统健康与数据体检」：服务器连接、同步状态、待发与队列、
// 备份状态、本地数据、权限/系统、版本、异常记录。
// - 每项给出严重度（ok / warn / error / unknown）、影响、上次成功时间与动作；
// - 积压超过 30 分钟提醒（warn），超过 2 小时或存在失败升级（error）；
// - 备份状态「未知」（尚未导出/不可判定）与「失败」（最近备份校验失败）分开；
// - 管理员汇总仅使用客户端已知信息（服务端诊断接口未接入时的兜底）。
import 'app_state.dart';
import 'backup_models.dart';
import 'diagnostics_models.dart';
import '../utils/app_version.dart';

enum HealthSeverity { ok, warn, error, unknown }

extension HealthSeverityLabel on HealthSeverity {
  String get label {
    switch (this) {
      case HealthSeverity.ok:
        return '正常';
      case HealthSeverity.warn:
        return '留意';
      case HealthSeverity.error:
        return '异常';
      case HealthSeverity.unknown:
        return '未知';
    }
  }

  int get rank {
    switch (this) {
      case HealthSeverity.ok:
        return 0;
      case HealthSeverity.unknown:
        return 1;
      case HealthSeverity.warn:
        return 2;
      case HealthSeverity.error:
        return 3;
    }
  }
}

/// 健康项动作标识（页面按此映射导航或调用）。
class HealthActions {
  const HealthActions._();

  static const String syncNow = 'sync_now';
  static const String retryFailed = 'retry_failed';
  static const String probeServer = 'probe_server';
  static const String openDiagnostics = 'open_diagnostics';
  static const String openBackup = 'open_backup';
  static const String openFeedback = 'open_feedback';
  static const String openConnection = 'open_connection';
  static const String openNotificationSettings = 'open_notification_settings';
  static const String openUsageSettings = 'open_usage_settings';
  static const String feedbackError = 'feedback_error';

  static String labelOf(String action) {
    switch (action) {
      case syncNow:
        return '立即同步';
      case retryFailed:
        return '仅重试失败项';
      case probeServer:
        return '探测服务器';
      case openDiagnostics:
        return '同步诊断';
      case openBackup:
        return '导出/导入备份';
      case openFeedback:
        return '反馈报障';
      case openConnection:
        return '连接设置';
      case openNotificationSettings:
        return '通知设置';
      case openUsageSettings:
        return '使用情况权限';
      case feedbackError:
        return '反馈此问题';
      default:
        return action;
    }
  }
}

/// 积压/备份阈值。
const int kBacklogWarnMs = 30 * 60 * 1000;
const int kBacklogErrorMs = 2 * 60 * 60 * 1000;
const int kBackupStaleMs = 7 * 24 * 60 * 60 * 1000;

/// 健康评估输入快照（纯数据，便于单测）。
class HealthInput {
  final bool configured;
  final bool syncing;
  final DateTime? lastSyncedAt;
  final String? lastSyncTime;
  final List<String> failedResources;
  final String? lastError;
  final int pendingOutboxCount;
  final int failedOutboxCount;
  final int chatPendingCount;
  final int chatFailedCount;
  final int? oldestOutboxWaitMs;
  final int? oldestChatWaitMs;
  final int pendingPaymentReviews;
  final int pendingTransactions;
  final int localBackupCount;
  final DateTime? latestBackupAt;
  final bool? latestBackupValid;
  final String appVersion;
  final String? serverVersion;
  final bool? notificationPermission;
  final bool? usagePermission;
  final int recentErrorCount;
  final bool scopeConfirmed;
  final int transactionCount;
  final int messageCount;
  final int tripCount;
  final int localDeltaErrorCount;

  const HealthInput({
    this.configured = false,
    this.syncing = false,
    this.lastSyncedAt,
    this.lastSyncTime,
    this.failedResources = const <String>[],
    this.lastError,
    this.pendingOutboxCount = 0,
    this.failedOutboxCount = 0,
    this.chatPendingCount = 0,
    this.chatFailedCount = 0,
    this.oldestOutboxWaitMs,
    this.oldestChatWaitMs,
    this.pendingPaymentReviews = 0,
    this.pendingTransactions = 0,
    this.localBackupCount = 0,
    this.latestBackupAt,
    this.latestBackupValid,
    this.appVersion = kAppVersion,
    this.serverVersion,
    this.notificationPermission,
    this.usagePermission,
    this.recentErrorCount = 0,
    this.scopeConfirmed = false,
    this.transactionCount = 0,
    this.messageCount = 0,
    this.tripCount = 0,
    this.localDeltaErrorCount = 0,
  });
}

/// 单个健康项。
class HealthItem {
  final String id;
  final String title;
  final HealthSeverity severity;
  final String detail;
  final String impact;
  final DateTime? lastSuccessAt;
  final String lastSuccessLabel;
  final List<String> actions;

  const HealthItem({
    required this.id,
    required this.title,
    required this.severity,
    required this.detail,
    required this.impact,
    this.lastSuccessAt,
    this.lastSuccessLabel = '暂无记录',
    this.actions = const <String>[],
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'title': title,
    'severity': severity.name,
    'detail': detail,
    'impact': impact,
    'last_success_at': lastSuccessAt?.toUtc().toIso8601String(),
    'actions': List<String>.from(actions),
  };

  @override
  String toString() => '$id[${severity.name}] $title - $detail';
}

/// 健康报告：所有健康项 + 总体严重度。
class HealthReport {
  final List<HealthItem> items;

  const HealthReport(this.items);

  HealthSeverity get overall {
    var worst = HealthSeverity.ok;
    for (final item in items) {
      if (item.severity.rank > worst.rank) worst = item.severity;
    }
    return worst;
  }

  int countOf(HealthSeverity sev) =>
      items.where((i) => i.severity == sev).length;

  int get attentionCount => items
      .where(
        (i) =>
            i.severity == HealthSeverity.warn ||
            i.severity == HealthSeverity.error,
      )
      .length;

  HealthItem? byId(String id) {
    for (final i in items) {
      if (i.id == id) return i;
    }
    return null;
  }

  String get overallLabel {
    switch (overall) {
      case HealthSeverity.ok:
        return '系统状态正常';
      case HealthSeverity.warn:
        return '有 ${countOf(HealthSeverity.warn)} 项需要留意';
      case HealthSeverity.error:
        return '有 ${countOf(HealthSeverity.error)} 项异常';
      case HealthSeverity.unknown:
        return '有 ${countOf(HealthSeverity.unknown)} 项状态未知';
    }
  }
}

String _successLabel(DateTime? at, DateTime now) {
  if (at == null) return '暂无记录';
  return '上次成功：${formatRelativeTime(at, now: now)}';
}

int? _maxWait(int? a, int? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a >= b ? a : b;
}

/// 纯函数：按输入快照评估各项健康状态（阈值：>30 分钟 warn，>2 小时或失败 error）。
HealthReport evaluateHealth(HealthInput input, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final items = <HealthItem>[];

  // 1. 服务器连接与探测
  {
    if (!input.configured) {
      items.add(
        HealthItem(
          id: 'server',
          title: '服务器连接',
          severity: HealthSeverity.warn,
          detail: '尚未配置服务器地址与 API Key',
          impact: '离线模式：可本地记账与查看缓存，但无法同步与家庭共享',
          lastSuccessAt: null,
          lastSuccessLabel: '尚未连接',
          actions: const [HealthActions.openConnection, HealthActions.openDiagnostics],
        ),
      );
    } else if (input.lastSyncedAt == null) {
      items.add(
        HealthItem(
          id: 'server',
          title: '服务器连接',
          severity: HealthSeverity.unknown,
          detail: '已配置服务器，但尚未完成首次同步',
          impact: '尚未确认服务端可达与密钥有效',
          lastSuccessAt: null,
          lastSuccessLabel: '尚未同步',
          actions: const [HealthActions.probeServer, HealthActions.syncNow],
        ),
      );
    } else {
      items.add(
        HealthItem(
          id: 'server',
          title: '服务器连接',
          severity: HealthSeverity.ok,
          detail: '已连接（最近同步 ${formatRelativeTime(input.lastSyncedAt, now: n)}）',
          impact: '连接正常时各页面使用最新同步数据',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.probeServer],
        ),
      );
    }
  }

  // 2. 同步状态
  {
    final failed = input.failedResources
        .where((r) => r.trim().isNotEmpty)
        .toList(growable: false);
    if (failed.isNotEmpty) {
      final names = failed.take(6).join('、') +
          (failed.length > 6 ? ' 等 ${failed.length} 项' : '');
      items.add(
        HealthItem(
          id: 'sync',
          title: '同步状态',
          severity: HealthSeverity.error,
          detail: '${failed.length} 项资源同步失败：$names',
          impact: '这些资源可能仍是旧数据；其他资源与本地写入不受影响',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.retryFailed, HealthActions.openDiagnostics],
        ),
      );
    } else if (input.syncing) {
      items.add(
        HealthItem(
          id: 'sync',
          title: '同步状态',
          severity: HealthSeverity.ok,
          detail: '正在同步…',
          impact: '同步完成后自动刷新状态',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.openDiagnostics],
        ),
      );
    } else if (input.lastSyncedAt == null) {
      items.add(
        HealthItem(
          id: 'sync',
          title: '同步状态',
          severity: HealthSeverity.unknown,
          detail: input.configured ? '尚未完成首次同步' : '尚未连接服务器，未同步',
          impact: '离线写入会先进入待发队列，联网后再补发',
          lastSuccessAt: null,
          lastSuccessLabel: '尚未同步',
          actions: input.configured
              ? const [HealthActions.syncNow, HealthActions.openDiagnostics]
              : const [HealthActions.openConnection],
        ),
      );
    } else if ((input.lastError ?? '').trim().isNotEmpty) {
      items.add(
        HealthItem(
          id: 'sync',
          title: '同步状态',
          severity: HealthSeverity.warn,
          detail: '最近一轮同步有未完成步骤（主要资源已更新）',
          impact: '可能缺少今日简报等附属内容，下次同步会重试',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.syncNow, HealthActions.openDiagnostics],
        ),
      );
    } else {
      items.add(
        HealthItem(
          id: 'sync',
          title: '同步状态',
          severity: HealthSeverity.ok,
          detail: '同步正常（最近 ${formatRelativeTime(input.lastSyncedAt, now: n)}）',
          impact: '各资源均已是最新同步结果',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.syncNow, HealthActions.openDiagnostics],
        ),
      );
    }
  }

  // 3. 待发与队列
  {
    final outboxPending = input.pendingOutboxCount;
    final outboxFailed = input.failedOutboxCount;
    final chatPending = input.chatPendingCount;
    final chatFailed = input.chatFailedCount;
    final totalPending = outboxPending + chatPending;
    final totalFailed = outboxFailed + chatFailed;
    final oldest = _maxWait(input.oldestOutboxWaitMs, input.oldestChatWaitMs);
    final extras = <String>[
      if (input.pendingPaymentReviews > 0)
        '待核对通知 ${input.pendingPaymentReviews} 条',
      if (input.pendingTransactions > 0)
        '待核对交易 ${input.pendingTransactions} 笔',
    ];
    final extraText = extras.isEmpty ? '' : '；${extras.join('、')}';
    final queueDetail =
        '写队列待发 $outboxPending / 失败 $outboxFailed；聊天待发 $chatPending / 失败 $chatFailed'
        '${oldest != null && totalPending > 0 ? '（最老等待 ${formatWaitMs(oldest)}）' : ''}$extraText';
    if (totalFailed > 0) {
      items.add(
        HealthItem(
          id: 'queues',
          title: '待发与队列',
          severity: HealthSeverity.error,
          detail: '有 $totalFailed 项发送失败需手动重试；$queueDetail',
          impact: '失败项不会自动重发，对应数据尚未到达服务器',
          actions: const [HealthActions.retryFailed, HealthActions.syncNow],
        ),
      );
    } else if (totalPending == 0) {
      items.add(
        HealthItem(
          id: 'queues',
          title: '待发与队列',
          severity: HealthSeverity.ok,
          detail: '队列为空$extraText',
          impact: '没有等待发送的本地写操作或聊天消息',
          actions: const [HealthActions.syncNow],
        ),
      );
    } else if (oldest != null && oldest >= kBacklogErrorMs) {
      items.add(
        HealthItem(
          id: 'queues',
          title: '待发与队列',
          severity: HealthSeverity.error,
          detail: '积压超过 2 小时；$queueDetail',
          impact: '本地写入长时间未送达，其他设备看不到最新数据',
          actions: const [HealthActions.syncNow, HealthActions.openDiagnostics],
        ),
      );
    } else if (oldest != null && oldest >= kBacklogWarnMs) {
      items.add(
        HealthItem(
          id: 'queues',
          title: '待发与队列',
          severity: HealthSeverity.warn,
          detail: '积压超过 30 分钟；$queueDetail',
          impact: '网络恢复或服务端可用后会自动补发，超 2 小时将升级提示',
          actions: const [HealthActions.syncNow],
        ),
      );
    } else {
      items.add(
        HealthItem(
          id: 'queues',
          title: '待发与队列',
          severity: HealthSeverity.ok,
          detail: '待发送 $totalPending 项（未超过 30 分钟）；$queueDetail',
          impact: '短时间积压通常会在下次同步/回到前台时自动补发',
          actions: const [HealthActions.syncNow],
        ),
      );
    }
  }

  // 4. 备份状态（未知 与 失败 分开）
  {
    const serverUnknown = '服务端备份状态未知（管理员可在控制台查看）';
    if (input.localBackupCount == 0 || input.latestBackupValid == null) {
      items.add(
        HealthItem(
          id: 'backup',
          title: '备份状态',
          severity: HealthSeverity.unknown,
          detail: '尚未导出本机备份（备份状态未知）；$serverUnknown',
          impact: '换机、误删或清缓存时本机草稿与队列可能无法恢复',
          lastSuccessAt: null,
          lastSuccessLabel: '暂无本机备份',
          actions: const [HealthActions.openBackup],
        ),
      );
    } else if (input.latestBackupValid == false) {
      items.add(
        HealthItem(
          id: 'backup',
          title: '备份状态',
          severity: HealthSeverity.error,
          detail: '最近一次本机备份校验失败（文件损坏或格式不支持）；$serverUnknown',
          impact: '该备份不能用于恢复，请重新导出',
          lastSuccessAt: null,
          lastSuccessLabel: '最近备份无效',
          actions: const [HealthActions.openBackup],
        ),
      );
    } else {
      final at = input.latestBackupAt;
      final age = at == null ? null : n.difference(at).inMilliseconds;
      final stale = age != null && age > kBackupStaleMs;
      final backupState = stale
          ? '最近一次本机备份已超过 7 天（${formatRelativeTime(at, now: n)}）'
          : '最近本机备份有效（${at == null ? '时间未知' : formatRelativeTime(at, now: n)}，校验通过）';
      items.add(
        HealthItem(
          id: 'backup',
          title: '备份状态',
          severity: stale ? HealthSeverity.warn : HealthSeverity.ok,
          detail: '$backupState；$serverUnknown',
          impact: '本机备份可用于换机恢复；服务端定时备份由管理员核对',
          lastSuccessAt: at,
          lastSuccessLabel: at == null ? '时间未知' : _successLabel(at, n),
          actions: const [HealthActions.openBackup],
        ),
      );
    }
  }

  // 5. 本地数据
  {
    final counts =
        '本地缓存：账本 ${input.transactionCount} · 消息 ${input.messageCount} · 足迹 ${input.tripCount}';
    final deltaErrors = input.localDeltaErrorCount;
    if (deltaErrors > 0) {
      items.add(
        HealthItem(
          id: 'local_data',
          title: '本地数据',
          severity: HealthSeverity.warn,
          detail: '$counts；本地事务增量写入有 $deltaErrors 项回退到缓存保存',
          impact: '界面与缓存数据正常，本地库镜像可能略滞后',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.syncNow, HealthActions.openBackup],
        ),
      );
    } else if (input.lastSyncedAt == null && !input.scopeConfirmed) {
      items.add(
        HealthItem(
          id: 'local_data',
          title: '本地数据',
          severity: HealthSeverity.unknown,
          detail: '$counts；尚未确认账号数据分区',
          impact: '首次同步后会按账号隔离保存缓存与游标',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.openDiagnostics],
        ),
      );
    } else {
      items.add(
        HealthItem(
          id: 'local_data',
          title: '本地数据',
          severity: HealthSeverity.ok,
          detail: '$counts${input.scopeConfirmed ? '；已按账号分区' : ''}',
          impact: '本地缓存、游标与队列按账号分区保存',
          lastSuccessAt: input.lastSyncedAt,
          lastSuccessLabel: _successLabel(input.lastSyncedAt, n),
          actions: const [HealthActions.openBackup],
        ),
      );
    }
  }

  // 6. 权限/系统
  {
    final notif = input.notificationPermission;
    final usage = input.usagePermission;
    if (notif == null && usage == null) {
      items.add(
        const HealthItem(
          id: 'permissions',
          title: '权限与系统',
          severity: HealthSeverity.unknown,
          detail: '无法读取通知/使用情况权限状态，可在系统设置中手动确认',
          impact: '通知被关闭时提醒可能不送达；使用情况权限影响作息统计',
          lastSuccessLabel: '需在系统设置查看',
          actions: [HealthActions.openNotificationSettings, HealthActions.openUsageSettings],
        ),
      );
    } else if (notif == false || usage == false) {
      final parts = <String>[
        if (notif == false) '通知权限未开启（提醒可能不送达）',
        if (usage == false) '使用情况权限未开启（作息/屏幕时长无法统计）',
      ];
      items.add(
        HealthItem(
          id: 'permissions',
          title: '权限与系统',
          severity: HealthSeverity.warn,
          detail: parts.join('；'),
          impact: '对应功能在授权前不可用，其他功能不受影响',
          lastSuccessLabel: '需在系统设置查看',
          actions: const [HealthActions.openNotificationSettings, HealthActions.openUsageSettings],
        ),
      );
    } else {
      items.add(
        const HealthItem(
          id: 'permissions',
          title: '权限与系统',
          severity: HealthSeverity.ok,
          detail: '通知与使用情况权限已开启',
          impact: '提醒与作息统计可正常工作',
          lastSuccessLabel: '已授权',
          actions: [HealthActions.openNotificationSettings],
        ),
      );
    }
  }

  // 7. 版本
  {
    final serverRaw = (input.serverVersion ?? '').trim();
    if (serverRaw.isEmpty) {
      items.add(
        HealthItem(
          id: 'version',
          title: '版本',
          severity: HealthSeverity.unknown,
          detail: 'App v${normalizeVersion(input.appVersion)}；服务端版本未知（未探测）',
          impact: '版本不一致时可能出现字段缺失或新功能不可用',
          lastSuccessLabel: '未探测',
          actions: const [HealthActions.probeServer, HealthActions.openDiagnostics],
        ),
      );
    } else {
      final local = normalizeVersion(input.appVersion);
      final remote = normalizeVersion(serverRaw);
      final same = local == remote;
      items.add(
        HealthItem(
          id: 'version',
          title: '版本',
          severity: same ? HealthSeverity.ok : HealthSeverity.warn,
          detail: same
              ? 'App v$local · 服务端 v$remote（一致）'
              : 'App v$local · 服务端 v$remote（不一致，可能正在灰度发布）',
          impact: same ? '客户端与服务端版本一致' : '可前往「检查更新」确认是否需要升级',
          lastSuccessLabel: '最近探测',
          actions: const [HealthActions.openDiagnostics],
        ),
      );
    }
  }

  // 8. 异常记录
  {
    final count = input.recentErrorCount;
    items.add(
      HealthItem(
        id: 'errors',
        title: '异常记录',
        severity: count > 0 ? HealthSeverity.warn : HealthSeverity.ok,
        detail: count > 0 ? '最近捕获到 $count 条未处理异常（已脱敏）' : '最近没有捕获到未处理异常',
        impact: count > 0 ? '可查看异常记录并一键反馈，帮助定位重复崩溃或异常退出' : '异常捕获与未知退出检测运行中',
        lastSuccessLabel: '本机记录',
        actions: const [HealthActions.openDiagnostics, HealthActions.feedbackError],
      ),
    );
  }

  return HealthReport(items);
}

/// 从 AppState 与已加载的本机信息组装健康评估输入。
HealthInput healthInputFromState(
  AppState s, {
  List<LocalBackupFileInfo> backups = const <LocalBackupFileInfo>[],
  bool? notificationPermission,
  bool? usagePermission,
  String? serverVersion,
  int recentErrorCount = 0,
}) {
  LocalBackupFileInfo? latest;
  if (backups.isNotEmpty) {
    var best = backups.first;
    final bestMs = best.modifiedAt?.millisecondsSinceEpoch ?? 0;
    for (final b in backups) {
      final a = b.modifiedAt?.millisecondsSinceEpoch ?? 0;
      if (a > bestMs) best = b;
    }
    latest = best;
  }
  DateTime? backupAt;
  if (latest != null) {
    backupAt = latest.modifiedAt ?? DateTime.tryParse(latest.exportedAt ?? '');
  }
  var deltaErrors = 0;
  for (final v in s.localDeltaStatus.values) {
    if (v == 'error') deltaErrors++;
  }
  return HealthInput(
    configured: s.isConfigured,
    syncing: s.isSyncing,
    lastSyncedAt: s.lastSyncedAt,
    lastSyncTime: s.lastSyncTime,
    failedResources: s.failedResources,
    lastError: s.lastError,
    pendingOutboxCount: s.pendingOutboxCount,
    failedOutboxCount: s.failedOutboxCount,
    chatPendingCount: s.chatPendingCount,
    chatFailedCount: s.chatFailedCount,
    oldestOutboxWaitMs: s.oldestOutboxWaitMs,
    oldestChatWaitMs: s.oldestChatWaitMs,
    pendingPaymentReviews: s.pendingReviewCount,
    pendingTransactions: s.pendingTransactions.length,
    localBackupCount: backups.length,
    latestBackupAt: backupAt,
    latestBackupValid: latest?.valid,
    appVersion: kAppVersion,
    serverVersion: serverVersion,
    notificationPermission: notificationPermission,
    usagePermission: usagePermission,
    recentErrorCount: recentErrorCount,
    scopeConfirmed: s.accountScopeKey.isNotEmpty,
    transactionCount: s.transactions.length,
    messageCount: s.messages.length,
    tripCount: s.trips.length,
    localDeltaErrorCount: deltaErrors,
  );
}
