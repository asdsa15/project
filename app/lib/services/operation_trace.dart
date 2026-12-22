// §13.2 操作关联追踪（客户端，仅内存环形缓冲，不落盘、不含任何业务载荷）。
//
// 每次用户动作/手动刷新开启一个逻辑操作号 `op-<毫秒>-<序号>`：
// - ApiClient 在每个请求上附带 `X-Operation-Id`（与既有 `X-Request-Id` 并存）；
// - 请求完成写入脱敏指标时把 requestId 关联到当前操作；
// - 记录起止（单调时钟 Stopwatch）与近似阶段（queue/http/merge/notify）；
// - 最近 20 条操作供诊断页、反馈自动填充与测试查看。
import 'package:flutter/foundation.dart';

/// 已完成的一次逻辑操作（脱敏）。
class OperationEvent {
  final String opId;
  final String action;
  final DateTime startedAt;

  /// 单调时钟测得的操作总耗时（毫秒）。
  final int durationMs;

  /// `ok` | `failed`
  final String status;

  /// 本操作期间产生的请求号（来自 ApiMetrics 写入时的关联）。
  final List<String> requestIds;

  /// 近似阶段耗时（毫秒，自操作开始起算）：`queue` / `http` / `merge` / `notify`。
  final Map<String, int> phasesMs;

  /// 脱敏短错误码（无原始消息）。
  final String? errorCode;

  const OperationEvent({
    required this.opId,
    required this.action,
    required this.startedAt,
    required this.durationMs,
    required this.status,
    this.requestIds = const <String>[],
    this.phasesMs = const <String, int>{},
    this.errorCode,
  });

  OperationEvent copyWith({List<String>? requestIds}) => OperationEvent(
    opId: opId,
    action: action,
    startedAt: startedAt,
    durationMs: durationMs,
    status: status,
    requestIds: requestIds ?? this.requestIds,
    phasesMs: phasesMs,
    errorCode: errorCode,
  );

  String toSummary() {
    final ids = requestIds.isEmpty
        ? '无请求'
        : '请求 ${requestIds.length} 个（${requestIds.first}${requestIds.length > 1 ? '…' : ''}）';
    final phases = phasesMs.isEmpty
        ? ''
        : ' 阶段 ${phasesMs.entries.map((e) => '${e.key}=${e.value}ms').join('/')}';
    final err = errorCode == null ? '' : ' ($errorCode)';
    return '$opId $action ${durationMs}ms $status$err $ids$phases';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'op_id': opId,
    'action': action,
    'started_at': startedAt.toUtc().toIso8601String(),
    'duration_ms': durationMs,
    'status': status,
    'request_ids': List<String>.from(requestIds),
    'phases_ms': Map<String, int>.from(phasesMs),
    'error_code': errorCode,
  };

  @override
  String toString() => toSummary();
}

/// 在途操作句柄：由 [OperationTraceStore.begin] 创建，必须调用 [finish] 或 [fail]。
class OperationHandle {
  OperationHandle._(this._store, this.opId, this.action, this._watch)
    : startedAt = DateTime.now();

  final OperationTraceStore _store;
  final String opId;
  final String action;
  final DateTime startedAt;
  final Stopwatch _watch;

  final List<String> _requestIds = <String>[];
  final Map<String, int> _phasesMs = <String, int>{};
  bool _finished = false;

  bool get isFinished => _finished;
  int get elapsedMs => _watch.elapsedMilliseconds;
  List<String> get requestIds => List<String>.unmodifiable(_requestIds);

  /// 记录阶段时间点（自操作开始起算的毫秒数）：`queue` / `http` / `merge` / `notify`。
  void mark(String phase) {
    if (_finished) return;
    _phasesMs[phase] = _watch.elapsedMilliseconds;
  }

  void _noteRequest(String requestId) {
    if (_finished || requestId.isEmpty) return;
    if (_requestIds.contains(requestId)) return;
    _requestIds.add(requestId);
    if (_requestIds.length > 50) _requestIds.removeAt(0);
  }

  void finish({String status = 'ok', String? errorCode}) {
    if (_finished) return;
    _finished = true;
    _watch.stop();
    _store._complete(this, status: status, errorCode: errorCode);
  }

  void fail({String? errorCode}) =>
      finish(status: 'failed', errorCode: errorCode ?? 'error');
}

/// 最近 [capacity] 条逻辑操作的内存环形缓冲（全局单例，不落盘）。
class OperationTraceStore extends ChangeNotifier {
  OperationTraceStore._();

  static final OperationTraceStore instance = OperationTraceStore._();

  static const int capacity = 20;

  static final RegExp _opIdPattern = RegExp(r'^op-\d+-\d+$');

  int _seq = 0;
  final List<OperationEvent> _events = <OperationEvent>[];
  final List<OperationHandle> _active = <OperationHandle>[];

  /// 当前逻辑操作号（最后开启且未结束的操作）；无在途操作时为空字符串。
  String get currentOpId => _active.isEmpty ? '' : _active.last.opId;

  int get activeCount => _active.length;

  /// 开启一个新的逻辑操作（支持嵌套：内层结束恢复外层为当前操作）。
  OperationHandle begin(String action) {
    _seq++;
    final opId = 'op-${DateTime.now().millisecondsSinceEpoch}-$_seq';
    final handle = OperationHandle._(
      this,
      opId,
      action,
      Stopwatch()..start(),
    );
    _active.add(handle);
    return handle;
  }

  void _complete(
    OperationHandle handle, {
    required String status,
    String? errorCode,
  }) {
    _active.remove(handle);
    final event = OperationEvent(
      opId: handle.opId,
      action: handle.action,
      startedAt: handle.startedAt,
      durationMs: handle.elapsedMs,
      status: status,
      requestIds: List<String>.unmodifiable(handle._requestIds),
      phasesMs: Map<String, int>.unmodifiable(handle._phasesMs),
      errorCode: errorCode,
    );
    _events.add(event);
    while (_events.length > capacity) {
      _events.removeAt(0);
    }
    notifyListeners();
  }

  /// 请求完成写入指标时调用：把 requestId 关联到发请求时携带的操作号。
  /// 操作已结束（例如请求在操作收尾后完成）时补记到最近事件。
  void noteRequest({required String opId, required String requestId}) {
    if (opId.isEmpty || requestId.isEmpty) return;
    for (final h in _active) {
      if (h.opId == opId) {
        h._noteRequest(requestId);
        return;
      }
    }
    final idx = _events.indexWhere((e) => e.opId == opId);
    if (idx >= 0) {
      final cur = _events[idx];
      if (cur.requestIds.contains(requestId)) return;
      final ids = <String>[...cur.requestIds, requestId];
      if (ids.length > 50) ids.removeAt(0);
      _events[idx] = cur.copyWith(requestIds: List<String>.unmodifiable(ids));
    }
  }

  /// 最近操作，最新的在前。
  List<OperationEvent> recent({int limit = capacity}) {
    if (limit <= 0) return const <OperationEvent>[];
    final all = _events.reversed.take(limit).toList(growable: false);
    return all;
  }

  /// 测试/诊断用：按操作号查最近记录。
  OperationEvent? byId(String opId) {
    for (final e in _events) {
      if (e.opId == opId) return e;
    }
    return null;
  }

  void clear() {
    _events.clear();
    notifyListeners();
  }

  /// 仅测试用：清空记录与在途句柄。
  @visibleForTesting
  void resetForTest() {
    _events.clear();
    _active.clear();
    _seq = 0;
  }

  static bool isValidOperationId(String id) => _opIdPattern.hasMatch(id);
}
