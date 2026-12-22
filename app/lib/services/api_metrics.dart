import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'api_request_policy.dart';

/// 一次逻辑请求（含重试）的脱敏指标。
///
/// 只保存路径模板与字节数/耗时/结果，绝不保存 API Key、请求/响应体、查询参数值、
/// 成员姓名、位置或消息内容。
class ApiMetricEntry {
  /// 单调递增序号（由 [ApiMetrics] 在写入时分配）。
  final int seq;
  final String requestId;
  final String method;
  final String pathTemplate;
  final ApiRequestKind kind;
  final int attempts;
  final bool retried;
  final int? statusCode;
  final int requestBytes;
  final int responseBytes;
  final int durationMs;

  /// 'ok' | 'http_error' | 'server_error' | 'network_error' | 'timeout' |
  /// 'rate_limited' | 'cancelled'
  final String outcome;

  /// `ApiException.code` 或异常类型名，不含错误正文。
  final String? errorCode;

  /// §13.2：该请求所属的客户端逻辑操作号（`op-<ts>-<n>`，无则 null）。
  final String? operationId;

  const ApiMetricEntry({
    this.seq = 0,
    required this.requestId,
    required this.method,
    required this.pathTemplate,
    required this.kind,
    this.attempts = 1,
    this.retried = false,
    this.statusCode,
    this.requestBytes = 0,
    this.responseBytes = 0,
    required this.durationMs,
    required this.outcome,
    this.errorCode,
    this.operationId,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'seq': seq,
    'requestId': requestId,
    'method': method,
    'pathTemplate': pathTemplate,
    'kind': kind.name,
    'attempts': attempts,
    'retried': retried,
    'statusCode': statusCode,
    'requestBytes': requestBytes,
    'responseBytes': responseBytes,
    'durationMs': durationMs,
    'outcome': outcome,
    'errorCode': errorCode,
    'operationId': operationId,
  };

  String toSummary() {
    final status = statusCode == null ? '-' : '$statusCode';
    final err = errorCode == null ? '' : ' ($errorCode)';
    final op = operationId == null || operationId!.isEmpty
        ? ''
        : ' op=$operationId';
    return '#$seq $method $pathTemplate [${kind.name}] $status $outcome$err '
        '${durationMs}ms attempt=$attempts${retried ? ' retried' : ''}$op';
  }

  @override
  String toString() => toSummary();
}

/// 最近 200 条请求指标的本地环形缓冲（仅内存，不落盘、不上报）。
class ApiMetrics {
  ApiMetrics._();

  static final ApiMetrics instance = ApiMetrics._();

  static const int _capacity = 200;

  int get capacity => _capacity;

  /// 每次 record / clear 自增，供界面或诊断页监听刷新。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  final ListQueue<ApiMetricEntry> _entries = ListQueue<ApiMetricEntry>();
  int _seq = 0;

  /// 写入一条指标。`entry.seq <= 0` 时自动分配递增序号。
  void record(ApiMetricEntry entry) {
    final seq = entry.seq > 0 ? entry.seq : ++_seq;
    if (entry.seq > 0 && entry.seq > _seq) _seq = entry.seq;
    final stored = entry.seq == seq ? entry : _withSeq(entry, seq);
    while (_entries.length >= _capacity) {
      _entries.removeFirst();
    }
    _entries.addLast(stored);
    revision.value++;
  }

  static ApiMetricEntry _withSeq(ApiMetricEntry e, int seq) => ApiMetricEntry(
    seq: seq,
    requestId: e.requestId,
    method: e.method,
    pathTemplate: e.pathTemplate,
    kind: e.kind,
    attempts: e.attempts,
    retried: e.retried,
    statusCode: e.statusCode,
    requestBytes: e.requestBytes,
    responseBytes: e.responseBytes,
    durationMs: e.durationMs,
    outcome: e.outcome,
    errorCode: e.errorCode,
    operationId: e.operationId,
  );

  /// 最近 [limit] 条记录，最新的在前；`limit` 超过容量时按容量截断。
  List<ApiMetricEntry> recent({int limit = 200}) {
    if (limit <= 0) return <ApiMetricEntry>[];
    final all = _entries.toList(growable: false).reversed.toList(growable: false);
    if (all.length <= limit) return all;
    return all.sublist(0, limit);
  }

  void clear() {
    _entries.clear();
    _seq = 0;
    revision.value++;
  }
}

final RegExp _uuidSegment = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final RegExp _numericSegment = RegExp(r'^\d+$');

/// 把请求路径转成可安全记录的模板：
/// - 去掉 `?query` 与 `#fragment`；
/// - 数字段与 UUID 段折叠为 `:id`（保留资源名等静态段）。
String apiPathTemplate(String path) {
  var p = path.trim();
  final q = p.indexOf('?');
  if (q >= 0) p = p.substring(0, q);
  final h = p.indexOf('#');
  if (h >= 0) p = p.substring(0, h);
  if (p.isEmpty) return '/';
  final segments = p.split('/');
  final out = <String>[];
  for (final seg in segments) {
    if (seg.isEmpty) {
      out.add(seg);
    } else if (_numericSegment.hasMatch(seg) || _uuidSegment.hasMatch(seg)) {
      out.add(':id');
    } else {
      out.add(seg);
    }
  }
  return out.join('/');
}
