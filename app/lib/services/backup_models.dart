// v2.2 P0：本机完整备份（换机/迁移）的数据模型。
//
// 放在独立文件里供 AppState 与 LocalBackupService 共用，避免循环依赖。
// 所有模型只承载纯数据，不依赖 Flutter / SharedPreferences。

const String kLocalBackupFormat = 'lifeos_local_backup';
const int kLocalBackupFormatVersion = 1;

Map<String, dynamic> _asMap(Object? raw) {
  if (raw is Map) {
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _asMapList(Object? raw) {
  if (raw is! List) return <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is Map) out.add(item.map((k, v) => MapEntry(k.toString(), v)));
  }
  return out;
}

int _asInt(Object? raw, [int fallback = 0]) {
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw) ?? fallback;
  return fallback;
}

Map<String, int> _asIntMap(Object? raw) {
  final out = <String, int>{};
  if (raw is! Map) return out;
  raw.forEach((k, v) {
    if (v is num) out[k.toString()] = v.toInt();
  });
  return out;
}

/// 一次本机备份快照：完整 `data` 载荷 + 一致性信息。
class LocalBackupSnapshot {
  LocalBackupSnapshot({
    required this.data,
    required this.capturedAt,
    required this.inFlight,
  });

  /// 备份数据载荷（写入文件时位于 `envelope.data`）。
  final Map<String, dynamic> data;
  final DateTime capturedAt;

  /// 捕获时仍有同步/发送在途（未能等到静默）：UI 应提示稍后重试。
  final bool inFlight;

  Map<String, dynamic> get versionManifest => _asMap(data['version_manifest']);
  Map<String, dynamic> get snapshotInfo => _asMap(data['snapshot']);
  String get exportedAt => (data['exported_at'] ?? '').toString();
  Map<String, dynamic> get account => _asMap(data['account']);
  String get scopeKey => (account['scope_key'] ?? '').toString();

  /// 快照一致性指纹：dataChangeTick + lastSyncTime + outbox 计数 + 游标 + 队列数。
  String get fingerprint => (snapshotInfo['fingerprint'] ?? '').toString();
  int get dataChangeTick => _asInt(snapshotInfo['data_change_tick']);
  Map<String, int> get outboxCounts => _asIntMap(snapshotInfo['outbox_counts']);
  Map<String, int> get counts => _asIntMap(versionManifest['counts']);
}

/// 导出结果（文件、校验和、清单摘要）。
class LocalBackupExportResult {
  const LocalBackupExportResult({
    required this.filePath,
    required this.fileName,
    required this.bytes,
    required this.mediaCount,
    required this.mediaBytes,
    required this.mediaSkipped,
    required this.checksum,
    required this.inFlight,
    required this.exportedAt,
    required this.counts,
    required this.dataChangeTick,
    required this.outboxCounts,
  });

  final String filePath;
  final String fileName;

  /// 文件字节数。
  final int bytes;
  final int mediaCount;
  final int mediaBytes;
  final List<Map<String, dynamic>> mediaSkipped;
  final String checksum;
  final bool inFlight;
  final String exportedAt;
  final Map<String, int> counts;
  final int dataChangeTick;
  final Map<String, int> outboxCounts;

  String get checksumShort =>
      checksum.length <= 12 ? checksum : checksum.substring(0, 12);

  String get summary {
    final kb = (bytes / 1024).toStringAsFixed(1);
    final parts = <String>[
      '${(counts['transactions'] ?? 0)} 笔账',
      '${(counts['todos'] ?? 0)} 条待办',
      '${(counts['messages'] ?? 0)} 条消息',
      '待同步 ${outboxCounts['pending'] ?? 0}',
      '失败 ${outboxCounts['failed'] ?? 0}',
      '附件 $mediaCount 个',
    ];
    return '$fileName（$kb KB，校验 $checksumShort…）· ${parts.join(' / ')}';
  }
}

/// 本机备份列表项（含按需解析出的头部清单）。
class LocalBackupFileInfo {
  const LocalBackupFileInfo({
    required this.path,
    required this.fileName,
    required this.sizeBytes,
    this.modifiedAt,
    required this.valid,
    this.error,
    this.exportedAt,
    this.appVersion,
    this.memberName,
    this.memberId,
    this.scopeKey,
    this.formatVersion,
    this.checksum,
    this.counts = const <String, int>{},
    this.mediaCount = 0,
    this.outboxCount = 0,
    this.chatQueueCount = 0,
  });

  final String path;
  final String fileName;
  final int sizeBytes;
  final DateTime? modifiedAt;
  final bool valid;
  final String? error;
  final String? exportedAt;
  final String? appVersion;
  final String? memberName;
  final String? memberId;
  final String? scopeKey;
  final int? formatVersion;
  final String? checksum;
  final Map<String, int> counts;
  final int mediaCount;
  final int outboxCount;
  final int chatQueueCount;

  String get checksumShort => (checksum ?? '').length <= 12
      ? (checksum ?? '')
      : checksum!.substring(0, 12);

  String get sizeLabel {
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  factory LocalBackupFileInfo.fromParsed(
    ParsedLocalBackup parsed, {
    required String fileName,
    required int sizeBytes,
    DateTime? modifiedAt,
  }) {
    final b = parsed.backup;
    return LocalBackupFileInfo(
      path: parsed.path ?? '',
      fileName: fileName,
      sizeBytes: sizeBytes,
      modifiedAt: modifiedAt,
      valid: parsed.valid,
      error: parsed.error,
      exportedAt: b?.exportedAt,
      appVersion: b?.appVersion,
      memberName: b?.memberName,
      memberId: b?.memberId,
      scopeKey: b?.scopeKey,
      formatVersion: b?.formatVersion ?? parsed.formatVersion,
      checksum: parsed.checksum,
      counts: b?.counts ?? const <String, int>{},
      mediaCount: b?.media.length ?? 0,
      outboxCount: b?.outbox.length ?? 0,
      chatQueueCount: b?.chatQueueCount ?? 0,
    );
  }
}

/// 解析后的备份数据（`envelope.data`）类型化视图。
class LocalBackupData {
  LocalBackupData(this.map);

  final Map<String, dynamic> map;

  String get format => (map['format'] ?? '').toString();
  int get formatVersion => _asInt(map['format_version']);
  String get exportedAt => (map['exported_at'] ?? '').toString();

  Map<String, dynamic> get app => _asMap(map['app']);
  String get appVersion => (app['version'] ?? '').toString();

  Map<String, dynamic> get server => _asMap(map['server']);
  String get serverUrl => (server['url'] ?? '').toString();
  String get serverInstance => (server['instance'] ?? '').toString();

  Map<String, dynamic> get account => _asMap(map['account']);
  String get memberId => (account['member_id'] ?? '').toString();
  String get memberName => (account['name'] ?? '').toString();
  String get memberRole => (account['role'] ?? '').toString();
  String get scopeKey => (account['scope_key'] ?? '').toString();
  String get scopeId => (account['scope_id'] ?? '').toString();

  Map<String, dynamic> get versionManifest => _asMap(map['version_manifest']);
  Map<String, dynamic> get snapshotInfo => _asMap(map['snapshot']);
  Map<String, dynamic> get syncToggles => _asMap(versionManifest['sync_toggles']);
  Map<String, dynamic> get syncCursor => _asMap(versionManifest['sync_cursor']);
  String? get lastSyncTime => versionManifest['last_sync_time']?.toString();
  Map<String, int> get counts => _asIntMap(versionManifest['counts']);
  Map<String, int> get outboxCounts => _asIntMap(snapshotInfo['outbox_counts']);
  int get dataChangeTick => _asInt(snapshotInfo['data_change_tick']);
  String get fingerprint => (snapshotInfo['fingerprint'] ?? '').toString();

  Map<String, dynamic> get settings => _asMap(map['settings']);
  Map<String, dynamic> get scopedPrefs => _asMap(map['scoped_prefs']);
  List<Map<String, dynamic>> get outbox => _asMapList(map['outbox']);
  String get outboxStorageKey => (map['outbox_storage_key'] ?? '').toString();

  Map<String, dynamic> get chatQueue => _asMap(map['chat_queue']);
  int get chatQueueCount {
    final raw = chatQueue['entries'];
    return raw is List ? raw.length : 0;
  }

  Map<String, String> get chatDrafts {
    final out = <String, String>{};
    _asMap(map['chat_drafts']).forEach((k, v) {
      if (v is String && v.isNotEmpty) out[k] = v;
    });
    return out;
  }

  List<Map<String, dynamic>> get media => _asMapList(map['media']);
  List<Map<String, dynamic>> get mediaSkipped => _asMapList(map['media_skipped']);

  String get memberLabel {
    final name = memberName.trim();
    final id = memberId.trim();
    if (name.isNotEmpty && id.isNotEmpty) return '$name（$id）';
    if (name.isNotEmpty) return name;
    if (id.isNotEmpty) return id;
    return '未确认账号';
  }
}

/// 读取/校验备份文件的结果。
class ParsedLocalBackup {
  const ParsedLocalBackup({
    this.path,
    required this.valid,
    this.error,
    this.envelope,
    this.backup,
    this.checksum,
    this.formatVersion,
    this.dataBytes,
  });

  factory ParsedLocalBackup.invalid({
    String? path,
    required String error,
    int? formatVersion,
  }) => ParsedLocalBackup(
    path: path,
    valid: false,
    error: error,
    formatVersion: formatVersion,
  );

  final String? path;
  final bool valid;
  final String? error;
  final Map<String, dynamic>? envelope;
  final LocalBackupData? backup;
  final String? checksum;
  final int? formatVersion;
  final int? dataBytes;
}

/// 对账结果（恢复后与服务器核对队列，避免重复发送/覆盖）。
class LocalBackupReconcileResult {
  const LocalBackupReconcileResult({
    this.outboxConfirmedSkipped = 0,
    this.outboxQueued = 0,
    this.outboxConflicts = 0,
    this.outboxErrors = 0,
    this.chatConfirmedSkipped = 0,
    this.chatQueued = 0,
    this.chatConflicts = 0,
    this.chatErrors = 0,
    this.deferredOffline = false,
    this.syncRan = false,
    this.syncError,
    this.dryRun = false,
  });

  /// 发件箱：服务端已有相同版本 → 已确认，直接出队（不重发）。
  final int outboxConfirmedSkipped;

  /// 发件箱：服务端缺行/已删或删除目标仍存在 → 保留待补发/待删除。
  final int outboxQueued;

  /// 发件箱：服务端已有不同版本 → 标记失败冲突（不自动覆盖）。
  final int outboxConflicts;
  final int outboxErrors;

  /// 聊天队列：服务端已有匹配消息 → 已确认，移除待发项（不重发）。
  final int chatConfirmedSkipped;

  /// 聊天队列：服务端没有或未到达确认条件 → 继续排队（可用同 ID 补发）。
  final int chatQueued;

  /// 聊天队列：服务端已有不同内容 → 标记失败冲突（不自动重发）。
  final int chatConflicts;
  final int chatErrors;

  /// 离线/未确认分区：未执行网络对账，队列原样保留。
  final bool deferredOffline;

  /// 对账后是否跑过一次 syncAll。
  final bool syncRan;
  final String? syncError;
  final bool dryRun;

  LocalBackupReconcileResult copyWith({bool? syncRan, String? syncError}) =>
      LocalBackupReconcileResult(
        outboxConfirmedSkipped: outboxConfirmedSkipped,
        outboxQueued: outboxQueued,
        outboxConflicts: outboxConflicts,
        outboxErrors: outboxErrors,
        chatConfirmedSkipped: chatConfirmedSkipped,
        chatQueued: chatQueued,
        chatConflicts: chatConflicts,
        chatErrors: chatErrors,
        deferredOffline: deferredOffline,
        syncRan: syncRan ?? this.syncRan,
        syncError: syncError ?? this.syncError,
        dryRun: dryRun,
      );

  String get summary {
    if (deferredOffline) {
      return '离线或尚未确认账号：对账延后（待发箱 $outboxQueued 条、聊天 $chatQueued 条保留）';
    }
    final parts = <String>[
      '已确认不重发 ${outboxConfirmedSkipped + chatConfirmedSkipped} 条',
      '待补发 ${outboxQueued + chatQueued - chatConflicts - outboxConflicts} 条',
      if (outboxConflicts + chatConflicts > 0)
        '冲突 ${outboxConflicts + chatConflicts} 条',
      if (syncError != null && syncError!.trim().isNotEmpty)
        '同步提示：${syncError!.trim()}',
    ];
    return parts.join('；');
  }
}

/// 恢复结果。
class LocalBackupRestoreResult {
  const LocalBackupRestoreResult({
    required this.settingsCount,
    required this.scopedPrefsRestored,
    required this.outboxRestored,
    required this.outboxKeptCurrent,
    required this.chatQueueRestored,
    required this.chatQueueKeptCurrent,
    required this.draftsRestored,
    required this.draftsKeptCurrent,
    required this.mediaRestored,
    required this.mediaFailed,
    required this.mediaRewritten,
    required this.mediaSkipped,
    required this.accountMismatch,
    required this.appliedToMemory,
    required this.cursorKept,
    required this.cursorCleared,
    required this.deferredOffline,
    this.reconcile,
  });

  final int settingsCount;
  final int scopedPrefsRestored;
  final int outboxRestored;
  final int outboxKeptCurrent;
  final int chatQueueRestored;
  final int chatQueueKeptCurrent;
  final int draftsRestored;
  final int draftsKeptCurrent;
  final int mediaRestored;
  final int mediaFailed;
  final int mediaRewritten;
  final List<Map<String, dynamic>> mediaSkipped;

  /// 当前已确认账号与备份账号不同：只恢复设置，业务数据未导入。
  final bool accountMismatch;
  final bool appliedToMemory;
  final bool cursorKept;
  final bool cursorCleared;
  final bool deferredOffline;
  final LocalBackupReconcileResult? reconcile;

  bool get settingsRestored => settingsCount > 0;

  String get summary {
    final parts = <String>[];
    parts.add('设置 $settingsCount 项');
    if (accountMismatch) {
      parts.add('账号不一致：业务数据未导入');
      return parts.join('；');
    }
    parts.add('缓存键 $scopedPrefsRestored 项');
    parts.add('发件箱 +$outboxRestored（保留本机 $outboxKeptCurrent）');
    parts.add('聊天待发 +$chatQueueRestored（保留本机 $chatQueueKeptCurrent）');
    if (draftsRestored > 0 || draftsKeptCurrent > 0) {
      parts.add('草稿 +$draftsRestored（本机优先 $draftsKeptCurrent）');
    }
    if (mediaRestored > 0 || mediaFailed > 0) {
      parts.add('附件 $mediaRestored');
    }
    if (cursorCleared) parts.add('游标已清（下次全量重建）');
    if (deferredOffline) parts.add('离线：对账延后');
    final r = reconcile;
    if (r != null) parts.add(r.summary);
    return parts.join('；');
  }
}
