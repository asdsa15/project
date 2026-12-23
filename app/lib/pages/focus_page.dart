// 专注计时页（LifeOS 1.5.1）。
//
// - 计时逻辑全部委托给纯 Dart 的 [FocusTimer]：每秒 tick 与回到前台时都用
//   当前时间重算「已计时时长」，不靠累加 tick 次数，后台挂起不丢时间。
// - 时间来源默认 DateTime.now，可通过 [FocusPage.now] 注入（测试用可控时钟）。
// - 计时结束（归零自动 / 提前完成）时调用 AppState.saveFocusSession 保存；
//   失败保留待保存内容，显示「重试保存」，不丢记录。
// - 本机通知：开始/继续时排专注闹钟，暂停/放弃/结束/离开页面时取消；
//   原生通道异常全部吞掉，不影响计时。
// - 历史记录来自 state.focusSessions，按 started_at 倒序取最近 10 条。

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/native_bridge.dart';
import '../theme/tokens.dart';
import '../utils/focus_timer.dart';
import '../widgets/common/common.dart';

/// 时长预设（分钟）：15 / 25 / 45 / 60（默认 25）。
const List<int> kFocusPresetMinutes = <int>[15, 25, 45, 60];

/// 默认计划秒数（25 分钟）。
const int kFocusDefaultSeconds = 1500;

/// 说明文字。
const String kFocusFootnote = '计时基于时间戳，切到后台或息屏也会继续计时';

/// 秒数 → `mm:ss`（分钟不截断到 99 以内，超出两位照常显示）。
String formatFocusClock(int seconds) {
  final s = seconds < 0 ? 0 : seconds;
  final m = s ~/ 60;
  final r = s % 60;
  return '${m.toString().padLeft(2, '0')}:${r.toString().padLeft(2, '0')}';
}

/// 秒数 → 分钟文案（整分钟不带小数，否则保留 1 位小数）。
String formatFocusMinutes(int seconds) {
  final s = seconds < 0 ? 0 : seconds;
  if (s % 60 == 0) return '${s ~/ 60}';
  return (s / 60).toStringAsFixed(1);
}

DateTime? _parseTime(dynamic raw) {
  if (raw == null) return null;
  if (raw is DateTime) return raw;
  final s = raw.toString().trim();
  if (s.isEmpty) return null;
  return DateTime.tryParse(s);
}

String _two(int v) => v.toString().padLeft(2, '0');

String _formatDateTime(DateTime d) {
  final l = d.toLocal();
  return '${l.year}-${_two(l.month)}-${_two(l.day)} '
      '${_two(l.hour)}:${_two(l.minute)}';
}

String _describeError(Object? e) {
  if (e == null) return '未知错误';
  return e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
}

class _PendingFocusSave {
  const _PendingFocusSave({
    required this.task,
    required this.startedAt,
    required this.endedAt,
    required this.durationSec,
  });

  final String task;
  final DateTime startedAt;
  final DateTime endedAt;
  final int durationSec;
}

class _FocusRecord {
  const _FocusRecord({
    required this.task,
    required this.startedAt,
    required this.durationSec,
  });

  final String task;
  final DateTime? startedAt;
  final int durationSec;
}

class FocusPage extends StatefulWidget {
  const FocusPage({super.key, required this.state, this.now});

  final AppState state;

  /// 当前时间来源；默认 [DateTime.now]。测试注入可控时钟以配合 FakeAsync。
  final DateTime Function()? now;

  @override
  State<FocusPage> createState() => _FocusPageState();
}

class _FocusPageState extends State<FocusPage> with WidgetsBindingObserver {
  late final FocusTimer _timer;
  final TextEditingController _taskCtrl = TextEditingController();

  Timer? _ticker;

  /// 最近一次已知的当前时刻（每秒 tick / 回到前台 / 开始 / 暂停时刷新）。
  late DateTime _now;

  /// 本轮专注第一次按下「开始」的时刻（暂停/继续不改变它）。
  DateTime? _sessionStartedAt;

  /// 本轮专注开始时捕获的任务名（开始后输入框锁定，保证与闹钟文案一致）。
  String _sessionTask = '';

  /// 本轮是否已结束（归零或提前完成），用于防重复保存。
  bool _finished = false;

  bool _saving = false;

  /// 最近一次保存的结果。
  bool _saved = false;
  bool _saveFailed = false;
  Object? _saveError;

  /// 待保存内容：保存失败时保留，供「重试保存」使用。
  _PendingFocusSave? _pending;

  /// 本机通知权限未开启时在页内提示一句（不打断计时）。
  bool _notificationDenied = false;

  DateTime _readNow() => (widget.now ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _timer = FocusTimer(plannedSeconds: kFocusDefaultSeconds);
    _now = _readNow();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _ticker = null;
    WidgetsBinding.instance.removeObserver(this);
    _taskCtrl.dispose();
    unawaited(_cancelAlarm());
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 原生闹钟（异常全部吞掉，不影响计时）
  // ---------------------------------------------------------------------------

  String _alarmBody(String task) {
    final t = task.trim();
    return t.isEmpty ? '专注时间到了' : '「$t」的专注时间到了';
  }

  Future<void> _scheduleAlarm(DateTime at, String task) async {
    try {
      await NativeBridge.scheduleFocusAlarm(
        at.millisecondsSinceEpoch,
        '专注结束',
        _alarmBody(task),
      );
    } catch (_) {
      // 平台异常 / 无原生通道（测试环境）不影响计时。
    }
  }

  Future<void> _cancelAlarm() async {
    try {
      await NativeBridge.cancelFocusAlarm();
    } catch (_) {
      // 忽略平台异常。
    }
  }

  Future<void> _refreshNotificationPermission() async {
    bool granted = true;
    try {
      granted = await NativeBridge.hasNotificationPermission();
    } catch (_) {
      granted = true;
    }
    if (!mounted) return;
    final denied = !granted;
    if (denied != _notificationDenied) {
      setState(() => _notificationDenied = denied);
    }
  }

  Future<void> _openNotificationSettings() async {
    try {
      await NativeBridge.openNotificationSettings();
    } catch (_) {
      // 忽略平台异常。
    }
  }

  // ---------------------------------------------------------------------------
  // 计时状态机
  // ---------------------------------------------------------------------------

  bool get _active => _sessionStartedAt != null && !_finished;

  bool get _locked => _active || _finished || _saving;

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
  }

  void _onTick() {
    if (!mounted || _finished || !_timer.running) return;
    final now = _readNow();
    if (_timer.isFinished(now)) {
      _now = now;
      unawaited(_finish(now));
      return;
    }
    setState(() => _now = now);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!mounted || _finished) return;
    // 回到前台：用当前时间重算；后台期间已到点则立即走完成流程。
    final now = _readNow();
    if (_timer.running && _timer.isFinished(now)) {
      _now = now;
      unawaited(_finish(now));
      return;
    }
    setState(() => _now = now);
  }

  void _selectPreset(int minutes) {
    if (_locked || _timer.hasStarted) return;
    setState(() {
      _timer.setPlannedSeconds(minutes * 60);
      _now = _readNow();
    });
  }

  void _onStart() {
    if (_locked || _timer.hasStarted) return;
    final now = _readNow();
    setState(() {
      _sessionStartedAt = now;
      _sessionTask = _taskCtrl.text.trim();
      _finished = false;
      _saved = false;
      _saveFailed = false;
      _saveError = null;
      _pending = null;
      _timer.start(now);
      _now = now;
    });
    _startTicker();
    final endAt = now.add(Duration(seconds: _timer.plannedSeconds));
    unawaited(_scheduleAlarm(endAt, _sessionTask));
    unawaited(_refreshNotificationPermission());
  }

  void _onPause() {
    if (!_timer.running || _finished) return;
    final now = _readNow();
    _timer.pause(now);
    _stopTicker();
    setState(() => _now = now);
    unawaited(_cancelAlarm());
  }

  void _onResume() {
    if (_timer.running || _finished || !_timer.hasStarted) return;
    final now = _readNow();
    _timer.resume(now);
    setState(() => _now = now);
    _startTicker();
    final remainingMs = _timer.plannedSeconds * 1000 - _timer.elapsedMs(now);
    final endAt = now.add(
      Duration(milliseconds: remainingMs < 0 ? 0 : remainingMs),
    );
    unawaited(_scheduleAlarm(endAt, _sessionTask));
  }

  /// 结束本轮（归零自动完成或用户点「提前完成」）：冻结计时、取消闹钟、保存。
  Future<void> _finish(DateTime now) async {
    if (_finished || _saving) return;
    _finished = true;
    _stopTicker();
    _timer.pause(now);
    final startedAt = _sessionStartedAt ?? now;
    final durationSec = math.min(
      _timer.elapsedSeconds(now),
      _timer.plannedSeconds,
    );
    _pending = _PendingFocusSave(
      task: _sessionTask,
      startedAt: startedAt,
      endedAt: now,
      durationSec: durationSec,
    );
    _saveFailed = false;
    _saveError = null;
    _now = now;
    if (mounted) setState(() {});
    await _cancelAlarm();
    await _savePending();
  }

  Future<void> _onFinishEarly() async {
    if (_finished || _saving || !_active) return;
    await _finish(_readNow());
  }

  Future<void> _savePending() async {
    final p = _pending;
    if (p == null || _saving) return;
    final todayBefore = _todaySecondsFromState(p.endedAt);
    setState(() {
      _saving = true;
      _saveFailed = false;
      _saveError = null;
    });
    Object? error;
    var ok = false;
    try {
      await widget.state.saveFocusSession(
        task: p.task,
        startedAt: p.startedAt,
        endedAt: p.endedAt,
        durationSec: p.durationSec,
        note: '',
      );
      ok = true;
    } catch (e) {
      error = e;
    }
    if (!mounted) {
      _saving = false;
      if (ok) {
        _pending = null;
        _saved = true;
      } else {
        _saveFailed = true;
        _saveError = error;
      }
      return;
    }
    if (!ok) {
      setState(() {
        _saving = false;
        _saveFailed = true;
        _saveError = error;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('保存失败：${_describeError(error)}'),
          backgroundColor: kDanger,
        ),
      );
      return;
    }
    final todayAfter = _todaySecondsFromState(p.endedAt);
    final todaySec = math.max(todayBefore + p.durationSec, todayAfter);
    setState(() {
      _saving = false;
      _saved = true;
      _saveFailed = false;
      _saveError = null;
      _pending = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已记录专注 ${formatFocusMinutes(p.durationSec)} 分钟')),
    );
    unawaited(_showDoneDialog(p.durationSec, todaySec));
  }

  Future<void> _showDoneDialog(int durationSec, int todaySec) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('专注完成'),
        content: Text(
          '本次 ${formatFocusMinutes(durationSec)} 分钟 · '
          '今日累计 ${formatFocusMinutes(todaySec)} 分钟',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('好的'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmAbandon() async {
    if (_finished || !_active) return;
    final cs = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('放弃本次专注？'),
        content: const Text('放弃后本次已专注的时间不会保存。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('再想想'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: cs.error),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认放弃'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _resetToIdle();
    unawaited(_cancelAlarm());
  }

  /// 放弃 / 重新开始：清空本轮状态，回到未开始（时长可重新选择）。
  void _resetToIdle() {
    _stopTicker();
    _timer.reset();
    final now = _readNow();
    setState(() {
      _now = now;
      _finished = false;
      _saved = false;
      _saving = false;
      _saveFailed = false;
      _saveError = null;
      _pending = null;
      _sessionStartedAt = null;
      _sessionTask = '';
    });
  }

  // ---------------------------------------------------------------------------
  // 历史记录
  // ---------------------------------------------------------------------------

  int _todaySecondsFromState(DateTime when) {
    final day = when.toLocal();
    var total = 0;
    for (final row in widget.state.focusSessions) {
      if (row['deleted_at'] != null) continue;
      final started = _parseTime(row['started_at']);
      if (started == null) continue;
      final l = started.toLocal();
      if (l.year != day.year || l.month != day.month || l.day != day.day) {
        continue;
      }
      final sec = (row['duration_sec'] as num?)?.toInt() ?? 0;
      if (sec > 0) total += sec;
    }
    return total;
  }

  List<_FocusRecord> _recentSessions() {
    final list = <_FocusRecord>[];
    for (final row in widget.state.focusSessions) {
      if (row['deleted_at'] != null) continue;
      final rawTask = row['task']?.toString().trim() ?? '';
      list.add(
        _FocusRecord(
          task: rawTask.isEmpty ? '未命名专注' : rawTask,
          startedAt: _parseTime(row['started_at']),
          durationSec: math.max(0, (row['duration_sec'] as num?)?.toInt() ?? 0),
        ),
      );
    }
    list.sort((a, b) {
      final da = a.startedAt;
      final db = b.startedAt;
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return db.compareTo(da);
    });
    return list.take(10).toList();
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        // 运行中始终以当前时间重算（不依赖 _now 是否已经刷新过）。
        final now = _timer.running ? _readNow() : _now;
        final remaining = _timer.remainingSeconds(now);
        final elapsedMs = _timer.elapsedMs(now);
        final progress = (elapsedMs / (_timer.plannedSeconds * 1000))
            .clamp(0.0, 1.0)
            .toDouble();
        return Scaffold(
          appBar: AppBar(title: const Text('专注计时')),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(kGapPage),
              children: [
                _buildTimerCard(
                  context,
                  cs: cs,
                  remaining: remaining,
                  progress: progress,
                ),
                const SizedBox(height: kGapCard),
                AppCard(
                  padding: const EdgeInsets.all(kGapPage),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '时长',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: kGapItem),
                      _buildPresets(cs),
                      const SizedBox(height: kGapCard),
                      _buildTaskField(cs),
                      const SizedBox(height: kGapCard),
                      _buildControls(cs),
                      const SizedBox(height: kGapItem),
                      _buildFootnote(cs),
                      if (_notificationDenied) _buildPermissionHint(cs),
                    ],
                  ),
                ),
                const SizedBox(height: kGapCard),
                _buildHistory(cs),
                const SizedBox(height: kGapPage),
              ],
            ),
          ),
        );
      },
    );
  }

  String get _statusLabel {
    if (_finished) {
      if (_saveFailed) return '保存失败，可重试';
      if (_saving) return '正在保存…';
      return _saved ? '已完成' : '已结束';
    }
    if (_timer.running) return '专注中';
    if (_active) return '已暂停';
    return '准备开始';
  }

  Widget _buildTimerCard(
    BuildContext context, {
    required ColorScheme cs,
    required int remaining,
    required double progress,
  }) {
    return AppCard(
      padding: const EdgeInsets.fromLTRB(kGapPage, 16, kGapPage, 16),
      child: Column(
        children: [
          Text(
            _statusLabel,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: _saveFailed ? cs.error : cs.primary,
            ),
          ),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              formatFocusClock(remaining),
              maxLines: 1,
              style: TextStyle(
                fontSize: 72,
                fontWeight: FontWeight.w700,
                height: 1.08,
                letterSpacing: 2,
                color: cs.onSurface,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '计划 ${formatFocusMinutes(_timer.plannedSeconds)} 分钟',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 8,
              backgroundColor: cs.surfaceContainerHighest,
              color: cs.primary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPresets(ColorScheme cs) {
    final locked = _locked || _timer.hasStarted;
    return Wrap(
      spacing: kGapItem,
      runSpacing: kGapItem,
      children: [
        for (final minutes in kFocusPresetMinutes)
          ChoiceChip(
            label: Text('$minutes 分钟'),
            selected: _timer.plannedSeconds == minutes * 60,
            onSelected: locked ? null : (_) => _selectPreset(minutes),
            selectedColor: cs.primaryContainer,
            labelStyle: TextStyle(
              color: _timer.plannedSeconds == minutes * 60
                  ? cs.onPrimaryContainer
                  : cs.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
      ],
    );
  }

  Widget _buildTaskField(ColorScheme cs) {
    return TextField(
      controller: _taskCtrl,
      enabled: !_locked,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        labelText: '任务名（可选）',
        suffixIcon:_locked?null:PopupMenuButton<String>(tooltip:'选择未完成待办',icon:const Icon(Icons.checklist),
          onSelected:(title)=>setState(()=>_taskCtrl.text=title),
          itemBuilder:(_){
            final open=widget.state.todos.where((t)=>![true,1].contains(t['is_completed'])&&t['title']!=null).toList();
            return [if(open.isEmpty)const PopupMenuItem(enabled:false,child:Text('暂无待办')),
              for(final t in open)PopupMenuItem(value:t['title'].toString(),child:Text(t['title'].toString()))];
          }),
        hintText: '例如：复习高数第三章',
        prefixIcon: const Icon(Icons.edit_outlined),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(kRadiusControl),
        ),
      ),
    );
  }

  Widget _buildControls(ColorScheme cs) {
    if (_finished) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_saveFailed)
            Container(
              padding: const EdgeInsets.all(kGapCard),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(kRadiusControl),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '保存失败：${_describeError(_saveError)}',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      color: cs.onErrorContainer,
                    ),
                  ),
                  const SizedBox(height: kGapItem),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.icon(
                      onPressed: _saving
                          ? null
                          : () => unawaited(_savePending()),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(_saving ? '保存中…' : '重试保存'),
                    ),
                  ),
                ],
              ),
            ),
          if (_saveFailed) const SizedBox(height: kGapItem),
          if (_saving)
            const FilledButton(onPressed: null, child: Text('保存中…'))
          else
            FilledButton.icon(
              onPressed: _resetToIdle,
              icon: const Icon(Icons.replay_rounded, size: 18),
              label: const Text('重新开始'),
            ),
          if (_saved) ...[
            const SizedBox(height: kGapItem),
            Text(
              '本次专注已记录',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ],
      );
    }
    final running = _timer.running;
    final active = _active;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!active)
          FilledButton.icon(
            onPressed: _saving ? null : _onStart,
            icon: const Icon(Icons.play_arrow_rounded),
            label: const Text('开始'),
          )
        else
          FilledButton.icon(
            onPressed: running ? _onPause : _onResume,
            icon: Icon(
              running ? Icons.pause_rounded : Icons.play_arrow_rounded,
            ),
            label: Text(running ? '暂停' : '继续'),
          ),
        if (active) ...[
          const SizedBox(height: kGapItem),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: kGapItem,
            runSpacing: 4,
            children: [
              OutlinedButton.icon(
                onPressed: _saving ? null : () => unawaited(_onFinishEarly()),
                icon: const Icon(Icons.flag_outlined, size: 18),
                label: const Text('提前完成'),
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: cs.error),
                onPressed: _saving ? null : () => unawaited(_confirmAbandon()),
                child: const Text('放弃'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildFootnote(ColorScheme cs) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline_rounded, size: 16, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            kFocusFootnote,
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPermissionHint(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.notifications_off_outlined, size: 16, color: cs.error),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '通知权限未开启，到点可能收不到提醒',
              style: TextStyle(fontSize: 12, height: 1.35, color: cs.error),
            ),
          ),
          TextButton(
            onPressed: () => unawaited(_openNotificationSettings()),
            child: const Text('去开启'),
          ),
        ],
      ),
    );
  }

  Widget _buildHistory(ColorScheme cs) {
    final rows = _recentSessions();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const AppSectionTitle('最近专注记录'),
        if (rows.isEmpty)
          AppEmptyState(
            icon: Icons.timer_outlined,
            title: '还没有专注记录',
            message: '完成一次专注后，这里会显示最近 10 条记录（最多保留最近 10 条）',
          )
        else
          for (final r in rows)
            AppCard(
              padding: const EdgeInsets.symmetric(
                horizontal: kGapCard,
                vertical: 10,
              ),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.10),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.timer_outlined,
                      size: 20,
                      color: cs.primary,
                    ),
                  ),
                  const SizedBox(width: kGapItem),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          r.task,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          r.startedAt == null
                              ? '时间未知'
                              : _formatDateTime(r.startedAt!),
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.3,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: kGapItem),
                  Text(
                    '${formatFocusMinutes(r.durationSec)} 分钟',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}
