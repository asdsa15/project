import 'dart:async';

/// 统一同步调度器（P1-A §7.1 第一步 / §5.2 手动刷新）。
///
/// 与具体网络和 UI 无关，只负责：
/// - 按资源去重：同一资源在排队/执行中时加入在途结果，不重复发起；
/// - 新请求在资源执行中到达：标记需要补拉，本轮完成后自动再跑一轮；
/// - 优先级：当前页/用户动作优先，后台并发上限保留一个名额给用户动作；
/// - 依赖完成即补下一个（无批次栅栏）；
/// - 状态区分排队、执行、成功、失败、需再次拉取；
/// - 强制全量修复（forceFull）覆盖普通去重；
/// - 按账号代次隔离：代次变化后旧任务结果不再推进新状态。
enum SyncTaskState {
  queued,
  running,
  done,
  failed,
  needsRefetch,
}

class SyncTaskOutcome {
  const SyncTaskOutcome({
    required this.resource,
    required this.ok,
    this.error,
    this.refetched = false,
    this.stale = false,
  });

  final String resource;
  final bool ok;
  final String? error;

  /// 执行期间有新请求到达，已自动补拉至少一轮。
  final bool refetched;

  /// 结果返回时会话代次已变化，调用方应丢弃。
  final bool stale;
}

class _Task {
  _Task({
    required this.resource,
    required this.priority,
    required this.forceFull,
    required this.epoch,
  });

  final String resource;
  int priority;
  bool forceFull;
  final int epoch;
  final Completer<SyncTaskOutcome> completer = Completer<SyncTaskOutcome>();
  bool needsRefetch = false;
  bool refetched = false;
}

/// 单资源执行函数：返回 true 表示成功；抛错或返回 false 视为失败。
/// [forceFull] 为 true 时忽略本地游标做全量修复。
typedef SyncTaskRunner =
    Future<bool> Function(String resource, {required bool forceFull});

class SyncScheduler {
  SyncScheduler({
    required this.runTask,
    this.maxConcurrent = 4,
    this.reservedForUser = 1,
    this.userPriorityThreshold = 100,
    this.epoch = 0,
    this.maxRefetchPasses = 3,
    this.onStateChanged,
    this.onFailed,
  });

  final SyncTaskRunner runTask;

  /// 总并发上限（含用户动作）。
  final int maxConcurrent;

  /// 后台任务不可占用的保留名额（留给用户动作）。
  final int reservedForUser;

  /// 达到该优先级的任务视为用户动作（可使用保留名额）。
  final int userPriorityThreshold;

  /// 连续补拉的最大轮数，防止写入狂潮造成无限循环。
  final int maxRefetchPasses;

  /// 账号/会话代次；代次变化后，旧代次任务的结果标记为 stale。
  int epoch;

  final void Function(String resource, SyncTaskState state, String? error)?
  onStateChanged;

  /// 某资源最终失败回调（用于退避/不扇出重试）。
  final void Function(String resource, String error)? onFailed;

  final Map<String, _Task> _active = <String, _Task>{};
  final List<_Task> _queue = <_Task>[];
  final Map<String, SyncTaskState> _states = <String, SyncTaskState>{};
  final Map<String, String?> _errors = <String, String?>{};
  final Set<String> _userRunning = <String>{};
  final Set<String> _backgroundRunning = <String>{};

  bool _disposed = false;

  Map<String, SyncTaskState> get states =>
      Map<String, SyncTaskState>.unmodifiable(_states);

  Map<String, String?> get errors => Map<String, String?>.unmodifiable(_errors);

  SyncTaskState? stateOf(String resource) => _states[resource];

  bool get isIdle => _queue.isEmpty && _active.isEmpty;

  int get activeCount => _active.length;

  bool _isUserTask(_Task t) => t.priority >= userPriorityThreshold;

  int get _backgroundCapacity {
    final cap = maxConcurrent - reservedForUser;
    return cap < 1 ? 1 : cap;
  }

  /// 请求同步某资源。相同资源在执行/排队中时共享同一结果（forceFull 会升级为补拉）。
  Future<SyncTaskOutcome> request(
    String resource, {
    int priority = 0,
    bool forceFull = false,
  }) {
    if (_disposed) {
      return Future<SyncTaskOutcome>.value(
        SyncTaskOutcome(resource: resource, ok: false, error: 'disposed'),
      );
    }
    final existing = _active[resource];
    if (existing != null) {
      if (forceFull) existing.forceFull = true;
      if (priority > existing.priority) existing.priority = priority;
      final running =
          _userRunning.contains(resource) ||
          _backgroundRunning.contains(resource);
      if (running) {
        existing.needsRefetch = true;
        _setState(resource, SyncTaskState.needsRefetch, _errors[resource]);
      }
      return existing.completer.future;
    }
    final task = _Task(
      resource: resource,
      priority: priority,
      forceFull: forceFull,
      epoch: epoch,
    );
    _active[resource] = task;
    _queue.add(task);
    _setState(resource, SyncTaskState.queued, null);
    _pump();
    return task.completer.future;
  }

  /// 账号代次变化：旧代次的排队任务立即以 stale 结束；执行中的任务结束后丢弃。
  void advanceEpoch([int? next]) {
    epoch = next ?? (epoch + 1);
    final staleQueued = _queue
        .where((t) => t.epoch != epoch)
        .toList(growable: false);
    for (final task in staleQueued) {
      _queue.remove(task);
      _active.remove(task.resource);
      _setState(task.resource, SyncTaskState.failed, 'stale');
      if (!task.completer.isCompleted) {
        task.completer.complete(
          SyncTaskOutcome(resource: task.resource, ok: false, stale: true),
        );
      }
    }
    _pump();
  }

  void _setState(String resource, SyncTaskState state, String? error) {
    _states[resource] = state;
    _errors[resource] = error;
    if (!_disposed) onStateChanged?.call(resource, state, error);
  }

  void _pump() {
    if (_disposed) return;
    final ordered = List<_Task>.of(_queue)
      ..sort((a, b) {
        final p = b.priority.compareTo(a.priority);
        if (p != 0) return p;
        return _queue.indexOf(a).compareTo(_queue.indexOf(b));
      });
    for (final task in ordered) {
      if (_active[task.resource] != task) continue;
      final runningNow = _userRunning.length + _backgroundRunning.length;
      if (runningNow >= maxConcurrent) break;
      final user = _isUserTask(task);
      if (!user && _backgroundRunning.length >= _backgroundCapacity) {
        continue;
      }
      if (_queue.remove(task)) {
        _start(task, user: user);
      }
    }
  }

  void _start(_Task task, {required bool user}) {
    final resource = task.resource;
    if (user) {
      _userRunning.add(resource);
    } else {
      _backgroundRunning.add(resource);
    }
    _setState(resource, SyncTaskState.running, null);
    unawaited(_run(task, user: user));
  }

  Future<void> _run(_Task task, {required bool user}) async {
    final resource = task.resource;
    var passes = 0;
    var ok = false;
    String? error;
    while (true) {
      task.needsRefetch = false;
      ok = false;
      error = null;
      try {
        ok = await runTask(resource, forceFull: task.forceFull);
      } catch (e) {
        ok = false;
        error = e.toString();
      }
      if (task.epoch != epoch) {
        if (user) {
          _userRunning.remove(resource);
        } else {
          _backgroundRunning.remove(resource);
        }
        _active.remove(resource);
        _setState(resource, SyncTaskState.failed, 'stale');
        if (!task.completer.isCompleted) {
          task.completer.complete(
            SyncTaskOutcome(resource: resource, ok: false, stale: true),
          );
        }
        _pump();
        return;
      }
      if (task.needsRefetch && passes < maxRefetchPasses) {
        passes++;
        task.refetched = true;
        _setState(resource, SyncTaskState.needsRefetch, ok ? null : error);
        continue;
      }
      break;
    }
    if (user) {
      _userRunning.remove(resource);
    } else {
      _backgroundRunning.remove(resource);
    }
    _active.remove(resource);
    if (ok) {
      _setState(resource, SyncTaskState.done, null);
    } else {
      _setState(resource, SyncTaskState.failed, error);
      onFailed?.call(resource, error ?? 'failed');
    }
    if (!task.completer.isCompleted) {
      task.completer.complete(
        SyncTaskOutcome(
          resource: resource,
          ok: ok,
          error: ok ? null : error,
          refetched: task.refetched,
        ),
      );
    }
    _pump();
  }

  /// 清空排队中的任务（执行中的仍会结束，结果照常返回）。
  void clearPending() {
    for (final task in List<_Task>.of(_queue)) {
      _queue.remove(task);
      if (_active[task.resource] == task) {
        _active.remove(task.resource);
      }
      if (!task.completer.isCompleted) {
        task.completer.complete(
          SyncTaskOutcome(
            resource: task.resource,
            ok: false,
            error: 'cancelled',
          ),
        );
      }
    }
    _pump();
  }

  Future<void> dispose() async {
    _disposed = true;
    clearPending();
  }
}
