// 专注计时纯逻辑（不依赖 Flutter，不直接读取 DateTime.now()）。
//
// 设计：计时永远以「累计毫秒 accumulatedMs + 本次运行起点 startedAt」为准，
// 调用方每秒/回到前台时把当前时间传进来重算；即使定时器在后台被挂起，
// 下一次用新的 now 计算也能立刻补回流逝的时间。
//
// 单调性：时钟回拨时（now 早于上次已计入的时间）不允许已计时的时长回退，
// 内部用 _maxElapsedMs 记录已见到的最大已计时毫秒数。

class FocusTimer {
  FocusTimer({int plannedSeconds = 1500})
    : plannedSeconds = plannedSeconds < 1 ? 1 : plannedSeconds;

  /// 计划专注秒数（默认 25 分钟）。
  int plannedSeconds;

  /// 本次运行的起点；暂停时清空（null）。由 [start] / [resume] 设置。
  DateTime? startedAt;

  /// 已结算的累计毫秒数（不含当前这段运行）。
  int accumulatedMs = 0;

  /// 是否正在计时（相对 [startedAt] 而言）。
  bool running = false;

  /// 已见到的最大已计时毫秒数，用于保证时钟回拨时 [elapsedMs] 不回退。
  int _maxElapsedMs = 0;

  /// 是否已经开始过（运行中或已有累计时长）。
  bool get hasStarted => running || accumulatedMs > 0;

  /// 已计时毫秒数：`accumulatedMs + max(0, now - startedAt)`，且单调不减。
  int elapsedMs(DateTime now) {
    var raw = accumulatedMs;
    final since = startedAt;
    if (running && since != null) {
      final delta = now.difference(since).inMilliseconds;
      if (delta > 0) raw += delta;
    }
    if (raw < _maxElapsedMs) raw = _maxElapsedMs;
    if (raw > _maxElapsedMs) _maxElapsedMs = raw;
    return raw;
  }

  /// 已计时整秒数（向下取整，可能大于 plannedSeconds）。
  int elapsedSeconds(DateTime now) => elapsedMs(now) ~/ 1000;

  /// 剩余整秒数：`max(0, plannedSeconds - elapsedSeconds(now))`。
  int remainingSeconds(DateTime now) {
    final left = plannedSeconds - elapsedSeconds(now);
    return left < 0 ? 0 : left;
  }

  /// 是否已到/超过计划时间。
  bool isFinished(DateTime now) => remainingSeconds(now) <= 0;

  /// 开始一段新的专注：清空之前的累计，记录起点。
  void start(DateTime now) {
    accumulatedMs = 0;
    _maxElapsedMs = 0;
    startedAt = now;
    running = true;
  }

  /// 暂停：把当前这段运行结算进 [accumulatedMs] 并清空 [startedAt]。
  /// 未在运行时调用无效果；时钟回拨时本段按 0 计。
  void pause(DateTime now) {
    if (!running) return;
    accumulatedMs = elapsedMs(now);
    _maxElapsedMs = accumulatedMs;
    startedAt = null;
    running = false;
  }

  /// 继续：以 [now] 作为新的运行起点。未暂停时调用无效果。
  void resume(DateTime now) {
    if (running) return;
    startedAt = now;
    running = true;
  }

  /// 重置为未开始状态（保留 [plannedSeconds]）。
  void reset() {
    accumulatedMs = 0;
    _maxElapsedMs = 0;
    startedAt = null;
    running = false;
  }

  /// 延长计划时长 [extraSeconds] 秒（仅接受正数）。
  void extend(int extraSeconds) {
    if (extraSeconds <= 0) return;
    plannedSeconds += extraSeconds;
  }

  /// 切换计划时长（秒）。运行中/已有累计时由页面自行决定是否允许。
  void setPlannedSeconds(int seconds) {
    if (seconds < 1) return;
    plannedSeconds = seconds;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'planned_seconds': plannedSeconds,
    'started_at': startedAt?.toIso8601String(),
    'accumulated_ms': accumulatedMs,
    'running': running,
    'max_elapsed_ms': _maxElapsedMs,
  };

  static FocusTimer fromJson(Map<String, dynamic> json) {
    final timer = FocusTimer(
      plannedSeconds: (json['planned_seconds'] as num?)?.toInt() ?? 1500,
    );
    timer.accumulatedMs = (json['accumulated_ms'] as num?)?.toInt() ?? 0;
    timer._maxElapsedMs =
        (json['max_elapsed_ms'] as num?)?.toInt() ?? timer.accumulatedMs;
    timer.running = json['running'] == true;
    final raw = json['started_at'];
    timer.startedAt = raw is String && raw.isNotEmpty
        ? DateTime.tryParse(raw)
        : null;
    if (timer.running && timer.startedAt == null) timer.running = false;
    return timer;
  }
}
