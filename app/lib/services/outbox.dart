import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_client.dart';

/// 持久化 outbox 的 prefs key（值为 OutboxEntry 的 JSON 数组）。
const String kOutboxPrefsKey = 'outbox_v1';

/// 一条待同步的本地写操作。
///
/// 字段与 `wave1-contract.md`「全局接口约定 → 客户端」一致；字段保持可变，
/// 以便 flush 时原地更新 attempts / status / lastError。
class OutboxEntry {
  String op; // 'upsert' | 'delete'
  String resource;
  String id;
  Map<String, dynamic> payload;
  String? baseUpdatedAt;
  int attempts;
  String createdAt;
  String status; // 'pending' | 'failed'
  String? lastError;

  OutboxEntry({
    required this.op,
    required this.resource,
    required this.id,
    Map<String, dynamic>? payload,
    this.baseUpdatedAt,
    this.attempts = 0,
    String? createdAt,
    this.status = 'pending',
    this.lastError,
  }) : payload = payload ?? <String, dynamic>{},
       createdAt = createdAt ?? DateTime.now().toUtc().toIso8601String();

  static const String statusPending = 'pending';
  static const String statusFailed = 'failed';
  static const String opUpsert = 'upsert';
  static const String opDelete = 'delete';

  bool get isPending => status == statusPending;
  bool get isFailed => status == statusFailed;
  bool get isDelete => op == opDelete;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'op': op,
    'resource': resource,
    'id': id,
    'payload': payload,
    'baseUpdatedAt': baseUpdatedAt,
    'attempts': attempts,
    'createdAt': createdAt,
    'status': status,
    'lastError': lastError,
  };

  /// 宽松解析：损坏的单条记录返回 null（由 load 跳过），不抛异常。
  static OutboxEntry? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final op = raw['op']?.toString();
    final resource = raw['resource']?.toString() ?? '';
    final id = raw['id']?.toString() ?? '';
    if ((op != opUpsert && op != opDelete) || resource.isEmpty || id.isEmpty) {
      return null;
    }
    final rawPayload = raw['payload'];
    Map<String, dynamic> payload = <String, dynamic>{};
    if (rawPayload is Map) {
      payload = rawPayload.map((k, v) => MapEntry(k.toString(), v));
    }
    final rawAttempts = raw['attempts'];
    return OutboxEntry(
      op: op!,
      resource: resource,
      id: id,
      payload: payload,
      baseUpdatedAt: raw['baseUpdatedAt']?.toString(),
      attempts: rawAttempts is num ? rawAttempts.toInt() : 0,
      createdAt: raw['createdAt']?.toString(),
      status: raw['status'] == statusFailed ? statusFailed : statusPending,
      lastError: raw['lastError']?.toString(),
    );
  }

  OutboxEntry copy() => OutboxEntry(
    op: op,
    resource: resource,
    id: id,
    payload: Map<String, dynamic>.from(payload),
    baseUpdatedAt: baseUpdatedAt,
    attempts: attempts,
    createdAt: createdAt,
    status: status,
    lastError: lastError,
  );

  @override
  String toString() =>
      'OutboxEntry($op $resource/$id, $status, attempts=$attempts)';
}

/// 一次 flush 的结果统计。
class OutboxFlushResult {
  /// 本次成功送达并出队的条数（含幂等删除的 404）。
  final int succeeded;

  /// 本次遇到 409 且已通过冲突回调（或纯 outbox 模式）出队的条数。
  final int conflicts;

  /// 本次被 4xx（非 409）拒绝、标记为 failed 的条数。
  final int failed;

  /// 本次因网络/5xx 失败、保持 pending 等待下次重试的条数。
  final int retryable;

  /// flush 结束后队列中仍为 pending / failed 的总数。
  final int pendingRemaining;
  final int failedRemaining;

  const OutboxFlushResult({
    this.succeeded = 0,
    this.conflicts = 0,
    this.failed = 0,
    this.retryable = 0,
    this.pendingRemaining = 0,
    this.failedRemaining = 0,
  });

  int get delivered => succeeded + conflicts;
  bool get isEmpty =>
      succeeded == 0 && conflicts == 0 && failed == 0 && retryable == 0;

  @override
  String toString() =>
      'OutboxFlushResult(ok=$succeeded, conflicts=$conflicts, failed=$failed, '
      'retryable=$retryable, pending=$pendingRemaining, failedLeft=$failedRemaining)';
}

/// 离线写队列：纯逻辑、不直接依赖 ApiClient 实例；发送函数由调用方注入。
class OutboxService extends ChangeNotifier {
  OutboxService({SharedPreferences? prefs}) : _prefs = prefs;

  SharedPreferences? _prefs;

  /// 当前队列在 SharedPreferences 中读写的 key。
  ///
  /// 默认是旧版全局 key [kOutboxPrefsKey]；账号分区启用后由 [attach] 绑定为
  /// 该分区的 scoped key（例如 `acct_<scopeId>::outbox_v1`）。
  String storageKey = kOutboxPrefsKey;

  /// true 表示当前绑定为「空队列」：条目清空、不展示、不发送、不写盘，
  /// 也不会覆盖任何已存储的队列 key（退出登录 / 切换账号尚未确认新归属期间）。
  bool _boundEmpty = false;

  List<OutboxEntry> _entries = <OutboxEntry>[];
  Future<OutboxFlushResult>? _activeFlush;

  /// 队列变更版本号：flush 期间发生入队 / retryFailed 时自增，
  /// 用于在同一轮 flush 链内自动补发一次新入队条目。
  int _version = 0;

  /// 从 prefs 读取 `outbox_v1`（或指定 [storageKey]）；内容损坏时按空队列处理（不崩）。
  static Future<OutboxService> load(
    SharedPreferences prefs, {
    String? storageKey,
  }) async {
    final service = OutboxService(prefs: prefs);
    service.storageKey = storageKey ?? kOutboxPrefsKey;
    service._readFromPrefs(prefs);
    return service;
  }

  /// 把已有实例（AppState.outbox）绑定到 prefs 并同步载入已持久化的队列。
  /// 保持同一实例可让已监听它的 Widget 不丢通知。
  ///
  /// [storageKey] 为空时沿用旧版全局 key [kOutboxPrefsKey]；账号分区时传入该分区的
  /// scoped key，各账号的分区队列互不可见、互不覆盖。
  void attach(SharedPreferences prefs, {String? storageKey}) {
    _prefs = prefs;
    this.storageKey = storageKey ?? kOutboxPrefsKey;
    _boundEmpty = false;
    _readFromPrefs(prefs);
    notifyListeners();
  }

  /// 绑定到一个空的占位队列：清空内存条目并停止持久化（不触碰任何已存储的 key）。
  ///
  /// 用于退出登录 / 切换账号尚未确认新归属期间：旧账号队列既不展示也不发送，
  /// 同时不会被新的空队列覆盖，回到旧账号后可原样恢复。
  void bindEmpty() {
    _boundEmpty = true;
    _entries = <OutboxEntry>[];
    _version++;
    notifyListeners();
  }

  /// 当前是否处于 [bindEmpty] 的空占位状态。
  bool get isBoundEmpty => _boundEmpty;

  void _readFromPrefs(SharedPreferences prefs) {
    final raw = prefs.getString(storageKey);
    final restored = <OutboxEntry>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            final entry = OutboxEntry.tryParse(item);
            if (entry != null) restored.add(entry);
          }
        }
      } catch (_) {
        // 损坏的 outbox 直接丢弃，不影响启动。
      }
    }
    _entries = restored;
    _version++;
  }

  List<OutboxEntry> get entries => List<OutboxEntry>.unmodifiable(_entries);

  int get pendingCount => _entries.where((e) => e.isPending).length;

  int get failedCount => _entries.where((e) => e.isFailed).length;

  bool get isFlushing => _activeFlush != null;

  Future<void> _persist() async {
    if (_boundEmpty) return;
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    _prefs = prefs;
    await prefs.setString(
      storageKey,
      jsonEncode(_entries.map((e) => e.toJson()).toList()),
    );
  }

  /// 新增/覆盖一条 upsert。同一 (resource,id) 的旧 failed 记录会被新操作取代，
  /// 避免之后手动重试时旧负载覆盖新值；pending 记录按入队顺序保留，保证发送有序。
  Future<void> enqueueUpsert(
    String resource,
    String id,
    Map<String, dynamic> payload, {
    String? baseUpdatedAt,
  }) async {
    // 持久化失败时整体回滚内存队列：调用方（如分享入箱）以「进 outbox」作为可安全
    // ack/清除草稿的提交点，若只入内存不落盘，重启后会丢失这条写操作。
    final snapshot = List<OutboxEntry>.of(_entries);
    _entries.removeWhere(
      (e) => e.isFailed && e.resource == resource && e.id == id,
    );
    _entries.add(
      OutboxEntry(
        op: OutboxEntry.opUpsert,
        resource: resource,
        id: id,
        payload: <String, dynamic>{...payload, 'id': payload['id'] ?? id},
        baseUpdatedAt: baseUpdatedAt,
      ),
    );
    _version++;
    try {
      await _persist();
    } catch (e) {
      _entries = snapshot;
      _version++;
      try {
        // SharedPreferences 在写盘失败前已更新了进程内缓存：尽力用旧队列覆盖回去，
        // 避免同进程后续 attach/load 读到这条并未真正落盘的记录。
        final prefs = _prefs;
        if (prefs != null && !_boundEmpty) {
          await prefs.setString(
            storageKey,
            jsonEncode(_entries.map((e) => e.toJson()).toList()),
          );
        }
      } catch (_) {}
      rethrow;
    }
    notifyListeners();
  }

  /// 新增一条 delete。
  Future<void> enqueueDelete(String resource, String id) async {
    _entries.removeWhere(
      (e) => e.isFailed && e.resource == resource && e.id == id,
    );
    _entries.add(
      OutboxEntry(
        op: OutboxEntry.opDelete,
        resource: resource,
        id: id,
        payload: <String, dynamic>{'id': id},
      ),
    );
    _version++;
    await _persist();
    notifyListeners();
  }

  /// 手动重试：把所有 failed 记录恢复为 pending 并清空错误信息。
  /// 自动 flush 不会调用本方法（4xx 失败只有用户显式重试才会再发）。
  Future<void> retryFailed() async {
    var changed = false;
    for (final e in _entries) {
      if (e.isFailed) {
        e.status = OutboxEntry.statusPending;
        e.lastError = null;
        changed = true;
      }
    }
    if (!changed) return;
    _version++;
    await _persist();
    notifyListeners();
  }

  /// 清空队列（切换账号/重置时使用）。
  Future<void> clear() async {
    if (_entries.isEmpty) return;
    _entries = <OutboxEntry>[];
    _version++;
    await _persist();
    notifyListeners();
  }

  /// 逐条发送 pending 记录（FIFO），failed 记录默认跳过。
  ///
  /// - 成功：出队
  /// - 409：若提供 [onConflict] 先调用它（由 AppState 拉服务端行覆盖本地）再出队；
  ///   [onConflict] 抛错时该条标 failed；未提供时直接出队（纯逻辑模式）。
  /// - 其他 4xx：标记 failed、保留记录，不再自动重试。
  /// - 网络错误/5xx：attempts 已在发送前 +1，保持 pending 等待下次 flush。
  /// - delete 收到 404 视为幂等成功（服务端已删除）并出队。
  ///
  /// 单飞（single-flight）：同一时刻只跑一条 flush 链，并发调用者共享同一个
  /// 在途结果（不会另起第二轮发送）。若本轮进行期间有新条目入队或被恢复为
  /// pending（[includeFailed] / [retryFailed]），在共享 Future 完成前自动补跑
  /// 至多一轮，仅发送尚未尝试过的条目；返回结果汇总各轮计数，剩余数量取完成时
  /// 的最终队列状态。
  ///
  /// [includeFailed] 为 true 时先把所有 failed 记录恢复为 pending 再参与本轮发送
  /// （手动重试语义）；默认 false 只发送 pending 记录。
  Future<OutboxFlushResult> flush({
    required Future<Map<String, dynamic>> Function(OutboxEntry entry) send,
    Future<void> Function(OutboxEntry entry, ApiException error)? onConflict,
    bool includeFailed = false,
  }) {
    final active = _activeFlush;
    if (active != null) return active;

    final completer = Completer<OutboxFlushResult>();
    final future = completer.future;
    _activeFlush = future;
    Future<OutboxFlushResult> chain;
    try {
      chain = _runFlushChain(
        send: send,
        onConflict: onConflict,
        includeFailed: includeFailed,
      );
    } catch (e, st) {
      chain = Future<OutboxFlushResult>.error(e, st);
    }
    chain.then<void>(
      (result) {
        if (identical(_activeFlush, future)) _activeFlush = null;
        completer.complete(result);
      },
      onError: (Object e, StackTrace st) {
        if (identical(_activeFlush, future)) _activeFlush = null;
        completer.completeError(e, st);
      },
    );
    return future;
  }

  Future<OutboxFlushResult> _runFlushChain({
    required Future<Map<String, dynamic>> Function(OutboxEntry entry) send,
    Future<void> Function(OutboxEntry entry, ApiException error)? onConflict,
    required bool includeFailed,
  }) async {
    if (includeFailed) await retryFailed();

    final startVersion = _version;
    final attempted = Set<OutboxEntry>.identity();
    var succeeded = 0;
    var conflicts = 0;
    var failed = 0;
    var retryable = 0;

    final first = await _doFlushPass(
      send: send,
      onConflict: onConflict,
      attempted: attempted,
    );
    succeeded += first.succeeded;
    conflicts += first.conflicts;
    failed += first.failed;
    retryable += first.retryable;

    // 本轮进行期间有新入队 / 新恢复为 pending 的条目：自动补跑至多一轮。
    if (_version != startVersion) {
      final hasUnattemptedPending = _entries.any(
        (e) => e.isPending && !attempted.contains(e),
      );
      if (hasUnattemptedPending) {
        final second = await _doFlushPass(
          send: send,
          onConflict: onConflict,
          attempted: attempted,
        );
        succeeded += second.succeeded;
        conflicts += second.conflicts;
        failed += second.failed;
        retryable += second.retryable;
      }
    }

    return OutboxFlushResult(
      succeeded: succeeded,
      conflicts: conflicts,
      failed: failed,
      retryable: retryable,
      pendingRemaining: pendingCount,
      failedRemaining: failedCount,
    );
  }

  /// 一轮发送：每条条目最多尝试一次（[attempted] 跨补跑轮次去重，网络失败的条目
  /// 不会在同一轮 flush 链里被再次尝试）。
  Future<_FlushPassCounts> _doFlushPass({
    required Future<Map<String, dynamic>> Function(OutboxEntry entry) send,
    Future<void> Function(OutboxEntry entry, ApiException error)? onConflict,
    required Set<OutboxEntry> attempted,
  }) async {
    var succeeded = 0;
    var conflicts = 0;
    var failed = 0;
    var retryable = 0;

    // 快照遍历：flush 期间新入队的条目只会出现在补跑轮次，且每条最多尝试一次。
    for (final entry in List<OutboxEntry>.of(_entries)) {
      if (!entry.isPending) continue;
      if (attempted.contains(entry)) continue;
      if (!_entries.contains(entry)) continue;
      attempted.add(entry);
      entry.attempts += 1;
      var changed = false;
      try {
        await send(entry);
        _entries.remove(entry);
        succeeded++;
        changed = true;
      } on ApiException catch (e) {
        final code = e.statusCode;
        if (code == 409) {
          if (onConflict == null) {
            _entries.remove(entry);
            conflicts++;
            changed = true;
          } else {
            try {
              await onConflict(entry, e);
              _entries.remove(entry);
              conflicts++;
              changed = true;
            } catch (ce) {
              entry.status = OutboxEntry.statusFailed;
              entry.lastError = '冲突处理失败：$ce';
              failed++;
              changed = true;
            }
          }
        } else if (code == 404 && entry.isDelete) {
          // 目标已不存在：删除幂等成功。
          _entries.remove(entry);
          succeeded++;
          changed = true;
        } else if (code >= 400 && code < 500) {
          entry.status = OutboxEntry.statusFailed;
          entry.lastError = e.toString();
          failed++;
          changed = true;
        } else {
          entry.status = OutboxEntry.statusPending;
          entry.lastError = e.toString();
          retryable++;
          changed = true;
        }
      } catch (e) {
        // 网络错误 / 超时 / 解析异常：保持 pending，等待下次重试。
        entry.status = OutboxEntry.statusPending;
        entry.lastError = e.toString();
        retryable++;
        changed = true;
      }
      if (changed) {
        await _persist();
        notifyListeners();
      }
    }

    return _FlushPassCounts(
      succeeded: succeeded,
      conflicts: conflicts,
      failed: failed,
      retryable: retryable,
    );
  }

  /// F4「照上次买」：回滚时撤销本批新入队、尚未送达的条目，避免界面已提示失败并
  /// 恢复本地状态后，后台补发又把它们写进去。只移除不在 [preExisting] 里的条目
  /// （按对象身份比较），不碰此前就存在的队列项；已成功送达的条目已自行出队。
  Future<void> discardNewEntries(Set<OutboxEntry> preExisting) async {
    final before = _entries.length;
    _entries.removeWhere((e) => !preExisting.contains(e));
    if (_entries.length == before) return;
    _version++;
    await _persist();
    notifyListeners();
  }
}

class _FlushPassCounts {
  final int succeeded;
  final int conflicts;
  final int failed;
  final int retryable;

  const _FlushPassCounts({
    required this.succeeded,
    required this.conflicts,
    required this.failed,
    required this.retryable,
  });
}
