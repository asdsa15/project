// §13.2 诊断模型与脱敏工具（纯 Dart，可单测）。
//
// - [ResourceSyncDiagnostic]：单个资源的最后尝试/最后成功/状态/脱敏错误码/传输方式/
//   待发数/最老等待时长；
// - [sanitizeSyncError] / [sanitizeSyncErrorText]：把任意同步异常收敛为短错误码，
//   绝不保留原始消息、响应体、URL 或密钥；
// - [formatRelativeTime] / [formatWaitMs]：诊断界面用的相对时间与等待时长文案。
import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'api_client.dart';

/// 资源同步诊断状态常量：`ok` / `failed` / `skipped` / `deferred` / `running`。
class SyncDiagStatus {
  const SyncDiagStatus._();

  static const String ok = 'ok';
  static const String failed = 'failed';
  static const String skipped = 'skipped';
  static const String deferred = 'deferred';
  static const String running = 'running';

  static String label(String status) {
    switch (status) {
      case ok:
        return '正常';
      case failed:
        return '失败';
      case skipped:
        return '跳过';
      case deferred:
        return '延后';
      case running:
        return '进行中';
      default:
        return status;
    }
  }
}

/// 资源诊断的传输方式常量：`batch` / `legacy` / `fallback`。
class SyncDiagTransport {
  const SyncDiagTransport._();

  static const String batch = 'batch';
  static const String legacy = 'legacy';
  static const String fallback = 'fallback';

  static String label(String transport) {
    switch (transport) {
      case batch:
        return '批量';
      case legacy:
        return '单资源';
      case fallback:
        return '降级回退';
      default:
        return transport.isEmpty ? '未记录' : transport;
    }
  }
}

/// 单个资源的同步诊断快照（按成员/实例隔离，切换账号分区时清空）。
///
/// [errorCode] 只保存脱敏错误码（如 `timeout` / `network` / `http_503` /
/// `invalid_cursor` / `resource_unavailable` / `cache_write` / `protocol`），
/// 不保存原始错误消息、响应体或 URL。
class ResourceSyncDiagnostic {
  final String resource;
  final DateTime? lastAttemptAt;
  final DateTime? lastSuccessAt;
  final String status;
  final String? errorCode;
  final String transport;
  final int pendingCount;
  final int? oldestWaitMs;

  const ResourceSyncDiagnostic({
    required this.resource,
    this.lastAttemptAt,
    this.lastSuccessAt,
    this.status = SyncDiagStatus.skipped,
    this.errorCode,
    this.transport = SyncDiagTransport.legacy,
    this.pendingCount = 0,
    this.oldestWaitMs,
  });

  bool get isFailed => status == SyncDiagStatus.failed;

  ResourceSyncDiagnostic copyWith({
    DateTime? lastAttemptAt,
    DateTime? lastSuccessAt,
    String? status,
    String? errorCode,
    bool clearErrorCode = false,
    String? transport,
    int? pendingCount,
    int? oldestWaitMs,
    bool clearOldestWait = false,
  }) {
    return ResourceSyncDiagnostic(
      resource: resource,
      lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
      lastSuccessAt: lastSuccessAt ?? this.lastSuccessAt,
      status: status ?? this.status,
      errorCode: clearErrorCode ? null : (errorCode ?? this.errorCode),
      transport: transport ?? this.transport,
      pendingCount: pendingCount ?? this.pendingCount,
      oldestWaitMs:
          clearOldestWait ? null : (oldestWaitMs ?? this.oldestWaitMs),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'resource': resource,
    'last_attempt_at': lastAttemptAt?.toUtc().toIso8601String(),
    'last_success_at': lastSuccessAt?.toUtc().toIso8601String(),
    'status': status,
    'error_code': errorCode,
    'transport': transport,
    'pending_count': pendingCount,
    'oldest_wait_ms': oldestWaitMs,
  };

  String toSummary() {
    final attempt = lastAttemptAt == null
        ? '尝试 -'
        : '尝试 ${formatRelativeTime(lastAttemptAt)}';
    final success = lastSuccessAt == null
        ? '成功 -'
        : '成功 ${formatRelativeTime(lastSuccessAt)}';
    final err = errorCode == null ? '' : ' 错误码=$errorCode';
    final pending = pendingCount > 0
        ? ' 待发=$pendingCount 最老=${formatWaitMs(oldestWaitMs)}'
        : '';
    return '$resource[$status/${SyncDiagTransport.label(transport)}] '
        '$attempt $success$err$pending';
  }

  @override
  String toString() => toSummary();
}

final RegExp _safeCode = RegExp(r'^[a-z][a-z0-9_]{1,31}$');

bool _isSafeCode(String raw) {
  final c = raw.trim().toLowerCase();
  return c.isNotEmpty && c.length <= 32 && _safeCode.hasMatch(c);
}

/// 把异常对象收敛为短错误码（脱敏，绝不含原始消息/URL/响应体）。
String sanitizeSyncError(Object? error) {
  if (error == null) return 'unknown';
  if (error is ApiException) {
    final rawCode = (error.code ?? '').trim();
    if (_isSafeCode(rawCode)) return rawCode.toLowerCase();
    return _statusCode(error.statusCode);
  }
  if (error is TimeoutException) return 'timeout';
  if (error is SocketException ||
      error is http.ClientException ||
      error is HandshakeException ||
      error is HttpException) {
    return 'network';
  }
  if (error is FormatException) return 'parse';
  if (error is StateError) return 'state';
  return sanitizeSyncErrorText(error.toString());
}

String _statusCode(int status) {
  if (status == 408) return 'timeout';
  if (status == 429) return 'http_429';
  if (status >= 400 && status < 600) return 'http_$status';
  return status <= 0 ? 'network' : 'http_error';
}

/// 把同步错误文本（`e.toString()` / `syncErrors[resource]`）收敛为短错误码。
///
/// 只识别已知类型与 `HTTP <status> (<code>)` 结构；其他内容一律落到通用码
/// （`sync_error`），不泄露消息正文、URL 与查询参数。
String sanitizeSyncErrorText(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return 'unknown';
  if (t.contains('缓存写入失败')) return 'cache_write';
  if (t.contains('TimeoutException')) return 'timeout';
  if (t.contains('SocketException') ||
      t.contains('ClientException') ||
      t.contains('HandshakeException') ||
      t.contains('HttpException')) {
    return 'network';
  }
  if (t.contains('FormatException')) return 'parse';
  final httpMatch = RegExp(r'HTTP\s+(\d{3})(?:\s*\(([^)]+)\))?').firstMatch(t);
  if (httpMatch != null) {
    final code = (httpMatch.group(2) ?? '').trim();
    if (_isSafeCode(code)) return code.toLowerCase();
    final status = int.tryParse(httpMatch.group(1) ?? '') ?? 0;
    return _statusCode(status);
  }
  if (t.contains('增量分页') ||
      t.contains('游标') ||
      t.contains('批量响应') ||
      t.contains('重建') ||
      t.contains('分页')) {
    return 'protocol';
  }
  if (t.contains('实例已变化')) return 'instance_changed';
  if (t.contains('unavailable') || t.contains('暂不可用')) {
    return 'resource_unavailable';
  }
  if (t.contains('invalid_cursor')) return 'invalid_cursor';
  return 'sync_error';
}

String _two(int v) => v.toString().padLeft(2, '0');

/// 相对时间文案（诊断/健康中心用）。
String formatRelativeTime(DateTime? time, {DateTime? now}) {
  if (time == null) return '从未';
  final n = now ?? DateTime.now();
  final local = time.toLocal();
  final diff = n.difference(local);
  if (diff.isNegative || diff.inSeconds < 60) return '刚刚';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 天前';
  return '${local.year}-${_two(local.month)}-${_two(local.day)}';
}

/// 等待时长文案：秒 / 分钟 / 小时 / 天。
String formatWaitMs(int? ms) {
  if (ms == null) return '—';
  if (ms < 0) return '0 秒';
  if (ms < 60000) return '${ms ~/ 1000} 秒';
  if (ms < 3600000) return '${ms ~/ 60000} 分钟';
  if (ms < 86400000) {
    final hours = ms / 3600000;
    return hours == hours.roundToDouble()
        ? '${hours.round()} 小时'
        : '${hours.toStringAsFixed(1)} 小时';
  }
  return '${ms ~/ 86400000} 天';
}

/// 解析 ISO 时间并返回距今毫秒数（解析失败返回 null；未来时间按 0）。
int? ageMsSinceRaw(String? raw, {DateTime? now}) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  final t = DateTime.tryParse(s)?.toLocal();
  if (t == null) return null;
  final diff = (now ?? DateTime.now()).difference(t).inMilliseconds;
  return diff < 0 ? 0 : diff;
}
