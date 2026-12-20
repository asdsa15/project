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
  List<OutboxEntry> _entries = <OutboxEntry>[];
  Future<OutboxFlushResult>? _activeFlush;

  /// 从 prefs 读取 `outbox_v1`；内容损坏时按空队列处理（不崩）。
  static Future<OutboxService> load(SharedPreferences prefs) async {
    final service = OutboxService(prefs: prefs);
    service._readFromPrefs(prefs);
    return service;
  }

  /// 把已有实例（AppState.outbox）绑定到 prefs 并同步载入已持久化的队列。
  /// 保持同一实例可让已监听它的 Widget 不丢通知。
  void attach(SharedPreferences prefs) {
    _prefs = prefs;
    _readFromPrefs(prefs);
    notifyListeners();
  }

  void _readFromPrefs(SharedPreferences prefs) {
    final raw = prefs.getString(kOutboxPrefsKey);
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
  }

  List<OutboxEntry> get entries => List<OutboxEntry>.unmodifiable(_entries);

  int get pendingCount => _entries.where((e) => e.isPending).length;

  int get failedCount => _entries.where((e) => e.isFailed).length;

  bool get isFlushing => _activeFlush != null;

  Future<void> _persist() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    _prefs = prefs;
    await prefs.setString(
      kOutboxPrefsKey,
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
    await _persist();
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
    await _persist();
    notifyListeners();
  }

  /// 清空队列（切换账号/重置时使用）。
  Future<void> clear() async {
    if (_entries.isEmpty) return;
    _entries = <OutboxEntry>[];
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
  Future<OutboxFlushResult> flush({
    required Future<Map<String, dynamic>> Function(OutboxEntry entry) send,
    Future<void> Function(OutboxEntry entry, ApiException error)? onConflict,
  }) async {
    // 串行化并发 flush：后到者等前一次结束后再处理（可能含前一次之后新入队的条目）。
    while (_activeFlush != null) {
      try {
        await _activeFlush;
      } catch (_) {}
    }
    final completer = Completer<OutboxFlushResult>();
    _activeFlush = completer.future;
    try {
      final result = await _doFlush(send: send, onConflict: onConflict);
      completer.complete(result);
      return result;
    } catch (e) {
      completer.complete(
        OutboxFlushResult(
          pendingRemaining: pendingCount,
          failedRemaining: failedCount,
        ),
      );
      rethrow;
    } finally {
      _activeFlush = null;
    }
  }

  Future<OutboxFlushResult> _doFlush({
    required Future<Map<String, dynamic>> Function(OutboxEntry entry) send,
    Future<void> Function(OutboxEntry entry, ApiException error)? onConflict,
  }) async {
    var succeeded = 0;
    var conflicts = 0;
    var failed = 0;
    var retryable = 0;

    // 快照遍历：flush 期间新入队的条目留给下一轮。
    for (final entry in List<OutboxEntry>.of(_entries)) {
      if (!entry.isPending) continue;
      if (!_entries.contains(entry)) continue;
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

    return OutboxFlushResult(
      succeeded: succeeded,
      conflicts: conflicts,
      failed: failed,
      retryable: retryable,
      pendingRemaining: pendingCount,
      failedRemaining: failedCount,
    );
  }
}
