// v2.2 P2 长辈简洁首页：大字号、大按钮、少卡片、纵向滚动。
//
// 只读取 [AppState] 中已经过权限过滤的字段（todos / messages / transactions /
// currentMember / region），不新增任何数据访问，也不绕过家庭共享权限。
// 所有读取都是安全的空列表兜底：没有数据时显示温和的空状态文案。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../pages/family_chat_page.dart';
import '../services/app_state.dart';
import '../services/elder_mode_store.dart';
import '../services/home_a11y_prefs.dart';
import '../services/voice_input_service.dart';
import '../utils/lunar_calendar.dart';
import '../utils/solar_terms.dart';
import 'home/home_sheets.dart';

class ElderHomeView extends StatefulWidget {
  const ElderHomeView({
    super.key,
    required this.state,
    required this.onOpenSettings,
    this.onOpenFamily,
    this.onRefresh,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onUniversalScan,
    this.onOpenAi,
    this.voiceService,
    this.store,
    this.now,
  });

  final AppState state;

  /// 去设置（无联系人时的引导卡、底部「去设置」按钮）。
  final VoidCallback onOpenSettings;

  /// 兜底回调：打开家人聊天页失败时回退到主壳切换家庭页签（可为空）。
  final VoidCallback? onOpenFamily;

  /// 「刷新」按钮：通常为 `TodayPage._refresh`（同步全部资源）；为空则按钮禁用。
  final Future<void> Function()? onRefresh;

  /// 「记一笔」：通常为 `TodayPage._showQuickExpenseSheet`。
  final VoidCallback? onQuickExpense;

  /// 「添待办」：通常为 `TodayPage._showQuickAddTodo`。
  final VoidCallback? onQuickTodo;

  /// 「拍一拍 / 识图」：通常为 `TodayPage.onUniversalScan`。
  final VoidCallback? onUniversalScan;

  /// 「问 AI」：通常为 `TodayPage.onOpenAi`。
  final VoidCallback? onOpenAi;

  /// 语音服务（测试可注入带假 [SpeechEngine] 的实例）；为空时自建并在销毁时释放。
  final VoiceInputService? voiceService;

  /// 开关/联系人存储（默认全局 [ElderModeStore.instance]；测试可注入独立实例）。
  final ElderModeStore? store;

  /// 当前时间（测试可固定；默认 `DateTime.now()`）。
  final DateTime? now;

  /// 一键拨号的外呼实现：默认 `launchUrl`；测试可替换为假实现以捕获 `tel:` URI。
  static Future<bool> Function(Uri uri) urlLauncher = launchUrl;

  @override
  State<ElderHomeView> createState() => _ElderHomeViewState();
}

class _ElderHomeViewState extends State<ElderHomeView> {
  VoiceInputService? _voice;
  bool _ownsVoice = false;
  bool _listening = false;
  bool _voiceStarting = false;
  bool _confirming = false;
  String _partial = '';
  String? _voiceNotice;
  VoiceInputStatus? _asyncFailure;
  // 操作失败时固定在页面顶部的恢复卡：不自动消失，给「重试 / 稍后处理」。
  String? _failureMessage;
  Future<void> Function()? _failureRetry;
  // 最近一次办结的待办：持久显示「已完成」反馈与撤销，而不是只靠几秒的提示条。
  String? _doneMessage;
  Map<String, dynamic>? _doneTodo;
  int? _doneNextCompleted;

  ElderModeStore get _store => widget.store ?? ElderModeStore.instance;

  @override
  void initState() {
    super.initState();
    _adoptVoice(widget.voiceService);
    unawaited(HomeA11yPrefs.instance.load());
  }

  void _adoptVoice(VoiceInputService? service) {
    _voice = service ?? VoiceInputService();
    _ownsVoice = service == null;
  }

  @override
  void didUpdateWidget(covariant ElderHomeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.voiceService != widget.voiceService) {
      final old = _voice;
      if (old != null) {
        if (_ownsVoice) {
          unawaited(old.dispose());
        } else if (_listening) {
          unawaited(old.cancel());
        }
      }
      _listening = false;
      _voiceStarting = false;
      _partial = '';
      _adoptVoice(widget.voiceService);
    }
  }

  @override
  void dispose() {
    final voice = _voice;
    if (voice != null) {
      if (_ownsVoice) {
        unawaited(voice.dispose());
      } else if (_listening) {
        unawaited(voice.cancel());
      }
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 通用小工具
  // ---------------------------------------------------------------------------

  void _showMessage(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 失败后显示持续可见的恢复卡，直到用户点「重试」成功或「稍后处理」。
  void _showRecovery(String message, Future<void> Function() retry) {
    if (!mounted) return;
    setState(() {
      _failureMessage = message;
      _failureRetry = retry;
    });
  }

  void _clearRecovery() {
    if (_failureMessage == null && _failureRetry == null) return;
    if (!mounted) {
      _failureMessage = null;
      _failureRetry = null;
      return;
    }
    setState(() {
      _failureMessage = null;
      _failureRetry = null;
    });
  }

  void _dismissFailure() {
    _clearRecovery();
  }

  Future<void> _retryFailed() async {
    final retry = _failureRetry;
    if (!mounted) return;
    setState(() {
      _failureMessage = null;
      _failureRetry = null;
    });
    if (retry == null) return;
    await retry();
  }

  static bool _flagIsDone(Object? raw) {
    if (raw == true || raw == 1) return true;
    final s = raw?.toString().trim().toLowerCase() ?? '';
    return s == '1' || s == 'true' || s == 'done' || s == 'completed';
  }

  static bool _isDeletedRow(Map<String, dynamic> row) {
    if (row['_deleted'] == true || row['is_deleted'] == true) return true;
    final d = row['deleted_at'];
    if (d == null) return false;
    final s = d.toString().trim();
    return s.isNotEmpty && s != '0' && s != 'null' && s != 'false';
  }

  static DateTime? _parseDate(Object? raw) {
    if (raw == null) return null;
    final s = raw.toString().trim();
    if (s.isEmpty) return null;
    final d = DateTime.tryParse(s);
    if (d == null) return null;
    return d.isUtc ? d.toLocal() : d;
  }

  static String _greetingFor(int hour) {
    if (hour >= 5 && hour < 9) return '早上好';
    if (hour >= 9 && hour < 12) return '上午好';
    if (hour >= 12 && hour < 18) return '下午好';
    return '晚上好';
  }

  static String _lunarLine(DateTime now) {
    final parts = <String>[];
    try {
      final holiday = cnHolidayOf(now);
      if (holiday != null) parts.add(holiday);
      final lunar = solarToLunar(now);
      if (lunar != null) parts.add(lunar.label);
      final term = solarTermOn(now);
      if (term != null) parts.add('今日节气：$term');
    } catch (_) {
      // 农历/节气查询失败不影响首页其余内容。
    }
    return parts.join(' · ');
  }

  List<Map<String, dynamic>> _pendingTodos() {
    final out = <Map<String, dynamic>>[];
    for (final t in widget.state.todos) {
      if (_isDeletedRow(t)) continue;
      if (_flagIsDone(t['is_completed']) || _flagIsDone(t['status'])) continue;
      final title = (t['title'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      out.add(t);
    }
    final top = out.where((t) => _flagIsDone(t['is_top_focus'])).toList();
    final rest = out.where((t) => !_flagIsDone(t['is_top_focus'])).toList();
    return <Map<String, dynamic>>[...top, ...rest];
  }

  List<Map<String, dynamic>> _recentMessages() {
    final out = <Map<String, dynamic>>[];
    for (final m in widget.state.messages.reversed) {
      if (_isDeletedRow(m)) continue;
      final content = (m['content'] ?? '').toString().trim();
      final image = (m['image_url'] ?? '').toString().trim();
      if (content.isEmpty && image.isEmpty) continue;
      out.add(m);
      if (out.length >= 2) break;
    }
    return out;
  }

  /// 本月已确认支出（与首页仪表盘同一口径：仅当前成员、confirmed、expense、本月）。
  double _monthSpent(DateTime now) {
    final myId = (widget.state.currentMember?['id'] ?? '').toString().trim();
    final hasMember = myId.isNotEmpty;
    var total = 0.0;
    for (final t in widget.state.transactions) {
      if (_isDeletedRow(t)) continue;
      final owner = (t['owner_id'] ?? '').toString().trim();
      final mine = hasMember ? owner == myId : owner.isEmpty;
      if (!mine) continue;
      final status = (t['confirm_status'] ?? 'confirmed').toString().trim();
      final type = (t['type'] ?? 'expense').toString().trim();
      if (status != 'confirmed' || type != 'expense') continue;
      final occurred = _parseDate(t['occurred_at'] ?? t['occurred_date']);
      if (occurred == null ||
          occurred.year != now.year ||
          occurred.month != now.month) {
        continue;
      }
      final amount = (t['amount'] as num?)?.toDouble() ?? 0.0;
      if (amount.isFinite && amount > 0) total += amount;
    }
    return total;
  }

  // ---------------------------------------------------------------------------
  // 动作
  // ---------------------------------------------------------------------------

  Future<void> _restoreTodo(
    Map<String, dynamic> todo,
    int targetCompleted,
  ) async {
    try {
      await widget.state.toggleTodo(<String, dynamic>{
        ...todo,
        'is_completed': targetCompleted,
      });
    } catch (_) {
      _showRecovery(
        '没有撤销成功，待办还没有恢复。可以重试。',
        () => _restoreTodo(todo, targetCompleted),
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _failureMessage = null;
      _failureRetry = null;
      _doneMessage = null;
      _doneTodo = null;
      _doneNextCompleted = null;
    });
  }

  Future<void> _toggleTodo(Map<String, dynamic> todo) async {
    final title = (todo['title'] ?? '待办').toString().trim();
    final wasDone = _flagIsDone(todo['is_completed']);
    final nextCompleted = wasDone ? 0 : 1;
    try {
      await widget.state.toggleTodo(todo);
    } catch (_) {
      _showRecovery('没能办完「$title」，可以重试。', () => _toggleTodo(todo));
      return;
    }
    if (!mounted) return;
    setState(() {
      _failureMessage = null;
      _failureRetry = null;
      _doneMessage = wasDone ? '已恢复：$title' : '已完成：$title';
      _doneTodo = todo;
      _doneNextCompleted = nextCompleted;
    });
  }

  void _openChat() {
    try {
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => FamilyChatPage(state: widget.state),
          ),
        ),
      );
    } catch (_) {
      widget.onOpenFamily?.call();
    }
  }

  Future<void> _refresh() async {
    final cb = widget.onRefresh;
    if (cb == null) return;
    try {
      await cb();
    } catch (_) {
      _showRecovery('没有刷新成功，请检查网络后再试。', _refresh);
      return;
    }
    if (!mounted) return;
    // 宿主通常把同步错误记在 state.syncErrors 里而不是抛出，这里一并给出恢复入口。
    if (widget.state.syncErrors.isNotEmpty) {
      _showRecovery('有些内容还没刷新成功，可以再试一次。', _refresh);
    } else {
      _clearRecovery();
    }
  }

  Future<void> _callContact(ElderContact contact) async {
    final uri = Uri(scheme: 'tel', path: contact.phone);
    var ok = false;
    try {
      ok = await ElderHomeView.urlLauncher(uri);
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    if (!ok) {
      _showRecovery(
        '没能打开拨号，请手动拨打 ${contact.phone}，或再试一次。',
        () => _callContact(contact),
      );
    } else {
      _clearRecovery();
    }
  }

  // ---------------------------------------------------------------------------
  // 语音
  // ---------------------------------------------------------------------------

  String _voiceFailureMessage(VoiceInputStatus status) {
    if (status == VoiceInputStatus.permissionDenied) {
      return '语音暂不可用：没有麦克风权限。可让家人帮忙开启麦克风权限，或直接点下面的按钮操作。';
    }
    if (status == VoiceInputStatus.unavailable ||
        status == VoiceInputStatus.unsupported) {
      return '语音暂不可用：这台设备暂时不能语音输入。可让家人帮忙看看，或直接点下面的按钮操作。';
    }
    return '语音暂不可用，可让家人帮忙开启麦克风权限或直接点按钮操作。';
  }

  void _setListening(bool value) {
    if (_listening == value) return;
    if (!mounted) {
      _listening = value;
      return;
    }
    setState(() => _listening = value);
  }

  void _showVoiceFailure(VoiceInputStatus status) {
    if (!mounted) return;
    final message = _voiceFailureMessage(status);
    setState(() {
      _listening = false;
      _voiceStarting = false;
      _voiceNotice = message;
    });
  }

  Future<void> _onVoiceTap() async {
    final service = _voice;
    if (service == null || _voiceStarting || _confirming) return;
    if (_listening) {
      await _stopListening();
      return;
    }
    setState(() {
      _voiceStarting = true;
      _partial = '';
      _voiceNotice = null;
      _asyncFailure = null;
    });
    final status = await service.start(
      onPartial: _handlePartial,
      onFinal: _handleFinal,
      onStateChange: _handleStateChange,
    );
    if (!mounted) return;
    setState(() => _voiceStarting = false);
    if (status == VoiceInputStatus.listening) {
      _setListening(true);
    } else if (status != VoiceInputStatus.ready &&
        status != VoiceInputStatus.busy) {
      // 若同一失败状态已经由 onStateChange 回调提示过，则不重复提示。
      if (_asyncFailure != status) _showVoiceFailure(status);
    }
    _asyncFailure = null;
  }

  Future<void> _stopListening() async {
    final service = _voice;
    if (service == null) return;
    _setListening(false);
    final pending = _partial.trim();
    try {
      await service.stop();
    } catch (_) {
      // 停止是尽力而为。
    }
    if (!mounted) return;
    if (pending.isNotEmpty && !_confirming) {
      setState(() => _partial = '');
      unawaited(_showVoiceResult(pending));
    }
  }

  void _handlePartial(String text) {
    if (!mounted) return;
    setState(() => _partial = text);
  }

  void _handleFinal(String text) {
    if (!mounted) return;
    final cleaned = text.trim();
    setState(() {
      _listening = false;
      _voiceStarting = false;
      _partial = '';
    });
    if (cleaned.isEmpty) {
      _showMessage('没听清，请再说一次，或直接点下面的按钮');
      return;
    }
    unawaited(_showVoiceResult(cleaned));
  }

  void _handleStateChange(VoiceInputStatus status) {
    if (!mounted) return;
    if (status == VoiceInputStatus.listening) {
      _setListening(true);
      return;
    }
    _setListening(false);
    if (status.isFailure) {
      _asyncFailure = status;
      _showVoiceFailure(status);
    }
  }

  Future<void> _showVoiceResult(String text) async {
    if (_confirming || !mounted) return;
    _confirming = true;
    try {
      final result = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => _ElderVoiceConfirmSheet(initialText: text),
      );
      final title = result?.trim() ?? '';
      if (title.isEmpty) return;
      await _addVoiceTodo(title);
    } catch (_) {
      if (mounted) {
        _showRecovery('没能打开确认面板，可以重试。', () => _showVoiceResult(text));
      }
    } finally {
      _confirming = false;
    }
  }

  Future<void> _addVoiceTodo(String title) async {
    try {
      await widget.state.addTodo(title);
    } catch (_) {
      _showRecovery('待办没有添加成功，可以重试。', () => _addVoiceTodo(title));
      return;
    }
    if (!mounted) return;
    _clearRecovery();
    _showMessage('已添加待办：$title');
  }

  // ---------------------------------------------------------------------------
  // 布局
  // ---------------------------------------------------------------------------

  BoxDecoration _cardDecoration(ColorScheme cs) => BoxDecoration(
    color: cs.surfaceContainerLowest,
    borderRadius: BorderRadius.circular(18),
    border: Border.all(color: cs.outlineVariant, width: 1.2),
  );

  /// 失败提示固定显示在页面顶部（不随内容滚动、不是一闪而过的提示条）：
  /// 一直保留到重试成功或用户点「稍后处理」。
  Widget _buildRecoveryCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('elder_failure_card'),
      margin: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: cs.error.withValues(alpha: 0.5), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 26,
                color: cs.onErrorContainer,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _failureMessage!,
                  key: const ValueKey('elder_failure_message'),
                  style: TextStyle(
                    fontSize: 18,
                    height: 1.4,
                    fontWeight: FontWeight.w700,
                    color: cs.onErrorContainer,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const ValueKey('elder_failure_retry'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(88, 52),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                ),
                onPressed: () => unawaited(_retryFailed()),
                child: const Text(
                  '重试',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
              ),
              OutlinedButton(
                key: const ValueKey('elder_failure_later'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(108, 52),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                ),
                onPressed: _dismissFailure,
                child: const Text(
                  '稍后处理',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 办完 / 撤销后的常驻反馈：不自动消失，带一个「撤销」按钮。
  Widget _buildDoneNotice(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('elder_done_notice'),
      margin: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        runSpacing: 8,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.check_circle_outline_rounded,
                size: 24,
                color: cs.primary,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _doneMessage!,
                  key: const ValueKey('elder_done_message'),
                  style: TextStyle(
                    fontSize: 18,
                    height: 1.35,
                    fontWeight: FontWeight.w700,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
          OutlinedButton.icon(
            key: const ValueKey('elder_done_undo'),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(88, 52),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            ),
            onPressed: _doneTodo == null
                ? null
                : () => unawaited(
                    _restoreTodo(_doneTodo!, _doneNextCompleted ?? 0),
                  ),
            icon: const Icon(Icons.undo_rounded, size: 22),
            label: const Text(
              '撤销',
              style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String text) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 10),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 22,
          height: 1.25,
          fontWeight: FontWeight.w800,
          color: cs.onSurface,
        ),
      ),
    );
  }

  Widget _emptyCard(BuildContext context, String text, {Key? key}) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: key,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      decoration: _cardDecoration(cs),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 20,
          height: 1.35,
          fontWeight: FontWeight.w600,
          color: cs.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, DateTime now) {
    final cs = Theme.of(context).colorScheme;
    final name = (widget.state.currentMember?['name'] ?? '').toString().trim();
    final displayName = name.isEmpty ? '您好' : name;
    final greeting = _greetingFor(now.hour);
    final weekday = const ['一', '二', '三', '四', '五', '六', '日'][now.weekday - 1];
    final lunar = _lunarLine(now);
    final region = widget.state.region.label;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$greeting，$displayName',
          key: const ValueKey('elder_home_greeting'),
          style: TextStyle(
            fontSize: 28,
            height: 1.25,
            fontWeight: FontWeight.w800,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '今天 ${now.month}月${now.day}日 周$weekday',
          key: const ValueKey('elder_home_date'),
          style: TextStyle(
            fontSize: 20,
            height: 1.3,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
          ),
        ),
        if (lunar.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              lunar,
              key: const ValueKey('elder_home_lunar'),
              style: TextStyle(
                fontSize: 16,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        if (region.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              '地区：$region',
              key: const ValueKey('elder_home_region'),
              style: TextStyle(
                fontSize: 16,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildTodoTile(BuildContext context, Map<String, dynamic> todo) {
    final cs = Theme.of(context).colorScheme;
    final id = (todo['id'] ?? '').toString();
    final title = (todo['title'] ?? '').toString().trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: cs.surfaceContainerLowest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: cs.outlineVariant, width: 1.2),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('elder_todo_$id'),
          onTap: () => unawaited(_toggleTodo(todo)),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 16, 12),
            child: Row(
              children: [
                Semantics(
                  button: true,
                  label: '完成待办 $title',
                  child: InkWell(
                    key: ValueKey('elder_todo_check_$id'),
                    customBorder: const CircleBorder(),
                    onTap: () => unawaited(_toggleTodo(todo)),
                    child: Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: cs.primary.withValues(alpha: 0.06),
                        border: Border.all(color: cs.primary, width: 3),
                      ),
                      child: Icon(
                        Icons.check_rounded,
                        size: 34,
                        color: cs.primary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 22,
                      height: 1.25,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageRow(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final author = (m['author_name'] ?? '').toString().trim();
    final content = (m['content'] ?? '').toString().trim();
    final body = content.isEmpty ? '[图片]' : content;
    return Container(
      key: ValueKey('elder_message_${m['id'] ?? author}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: _cardDecoration(cs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (author.isNotEmpty)
            Text(
              author,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            ),
          if (author.isNotEmpty) const SizedBox(height: 4),
          Text(
            body,
            style: TextStyle(fontSize: 20, height: 1.35, color: cs.onSurface),
          ),
        ],
      ),
    );
  }

  Widget _actionTile(
    BuildContext context, {
    required String tileKey,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    required double width,
  }) {
    final cs = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final fg = enabled ? cs.primary : cs.onSurfaceVariant;
    return SizedBox(
      width: width,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 104),
        child: Material(
          color: enabled
              ? cs.primary.withValues(alpha: 0.08)
              : cs.surfaceContainerHighest.withValues(alpha: 0.4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(
              color: enabled
                  ? cs.primary.withValues(alpha: 0.45)
                  : cs.outlineVariant,
              width: 1.4,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: ValueKey(tileKey),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 32, color: fg),
                  const SizedBox(height: 6),
                  // 大字模式不缩小、不截断：放不下就换行，卡片随内容长高。
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 20,
                      height: 1.25,
                      fontWeight: FontWeight.w700,
                      color: enabled ? cs.onSurface : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContactsSection(BuildContext context) {
    return ListenableBuilder(
      listenable: _store,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final contacts = _store.contacts;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _sectionTitle(context, '一键联系'),
            if (contacts.isEmpty)
              Material(
                color: cs.primary.withValues(alpha: 0.06),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18),
                  side: BorderSide(
                    color: cs.primary.withValues(alpha: 0.45),
                    width: 1.4,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('elder_contacts_empty'),
                  onTap: widget.onOpenSettings,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 18,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.person_add_alt_1_rounded,
                          size: 32,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            '还没有紧急联系人 · 去设置',
                            style: TextStyle(
                              fontSize: 20,
                              height: 1.3,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 28,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              for (var i = 0; i < contacts.length; i++) ...[
                _buildContactButton(context, i, contacts[i]),
                const SizedBox(height: 10),
              ],
          ],
        );
      },
    );
  }

  Widget _buildContactButton(
    BuildContext context,
    int index,
    ElderContact contact,
  ) {
    final cs = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 84),
      child: Material(
        color: cs.primary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('elder_contact_$index'),
          onTap: () => unawaited(_callContact(contact)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                Icon(
                  Icons.phone_in_talk_rounded,
                  size: 30,
                  color: cs.onPrimary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        contact.name,
                        style: TextStyle(
                          fontSize: 22,
                          height: 1.25,
                          fontWeight: FontWeight.w800,
                          color: cs.onPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        contact.phone,
                        style: TextStyle(
                          fontSize: 16,
                          height: 1.3,
                          color: cs.onPrimary.withValues(alpha: 0.92),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.call_rounded, size: 30, color: cs.onPrimary),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildVoiceSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final listening = _listening;
    final label = listening ? '正在听，请说话…' : (_voiceStarting ? '正在准备…' : '说一句话');
    final hint = listening ? '说完再点一下这个按钮' : '点一下，说出想记的事';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionTitle(context, '用嘴说，不用打字'),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 96),
          child: FilledButton(
            key: const ValueKey('elder_voice_button'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              backgroundColor: listening ? cs.tertiary : cs.primary,
              foregroundColor: listening ? cs.onTertiary : cs.onPrimary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            ),
            // 不因确认面板打开而禁用按钮：面板由模态遮罩拦截；关闭后按钮立即恢复可点。
            onPressed: () => unawaited(_onVoiceTap()),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  listening ? Icons.graphic_eq_rounded : Icons.mic_rounded,
                  size: 40,
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24,
                      height: 1.2,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          hint,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16, color: cs.onSurfaceVariant),
        ),
        if (_partial.trim().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              '“${_partial.trim()}”',
              key: const ValueKey('elder_voice_partial'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 22,
                height: 1.3,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
          ),
        if (_voiceNotice != null)
          Container(
            key: const ValueKey('elder_voice_notice'),
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.errorContainer.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  _voiceNotice!,
                  style: TextStyle(
                    fontSize: 17,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                    color: cs.onErrorContainer,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      key: const ValueKey('elder_voice_retry'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(88, 52),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () {
                        setState(() => _voiceNotice = null);
                        unawaited(_onVoiceTap());
                      },
                      child: const Text(
                        '重试',
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    OutlinedButton(
                      key: const ValueKey('elder_voice_later'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(108, 52),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () => setState(() => _voiceNotice = null),
                      child: const Text(
                        '稍后处理',
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// v2.3 H2/H3：打开与首页「全部功能」/「个人工具」同一份目录（长辈版不套标准密集顶栏）。
  Future<void> _openMoreTools() {
    return openFeatureDirectoryPage(context, state: widget.state);
  }

  Widget _buildFooter(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 64),
          child: FilledButton.tonalIcon(
            key: const ValueKey('elder_footer_chat'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            ),
            onPressed: _openChat,
            icon: const Icon(Icons.family_restroom_rounded, size: 28),
            label: const Text(
              '联系家人',
              style: TextStyle(
                fontSize: 22,
                height: 1.2,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        // v2.3 H2/H3：长辈版「更多工具」进同一份「全部功能」目录（个人/家庭/学习与工作/管理），
        // 不套用标准版的密集搜索顶栏；仍是大按钮、单一入口。
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 64),
          child: FilledButton.tonalIcon(
            key: const ValueKey('elder_footer_more_tools'),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            ),
            onPressed: _openMoreTools,
            icon: const Icon(Icons.widgets_outlined, size: 28),
            label: const Text(
              '更多工具',
              style: TextStyle(
                fontSize: 22,
                height: 1.2,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 60),
          child: OutlinedButton.icon(
            key: const ValueKey('elder_footer_settings'),
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            ),
            onPressed: widget.onOpenSettings,
            icon: Icon(Icons.settings_outlined, size: 26, color: cs.onSurface),
            label: Text(
              '去设置',
              style: TextStyle(
                fontSize: 20,
                height: 1.2,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.state,
        HomeA11yPrefs.instance,
      ]),
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final now = widget.now ?? DateTime.now();
        final pendingTodos = _pendingTodos();
        final messages = _recentMessages();
        final spent = _monthSpent(now);
        return ColoredBox(
          key: const ValueKey('elder_home_root'),
          color: cs.surface,
          child: SafeArea(
            top: true,
            bottom: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 失败时固定在顶部，不随内容滚走：始终能点「重试」或「稍后处理」。
                if (_failureMessage != null && _failureRetry != null)
                  _buildRecoveryCard(context),
                // 办结/撤销反馈同样固定在顶部：滚到哪都看得到「已完成」和「撤销」。
                if (_doneMessage != null) _buildDoneNotice(context),
                Expanded(
                  child: SingleChildScrollView(
                    key: const ValueKey('elder_home_scroll'),
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // a. 问候 + 日期 + 农历/节气 + 地区
                        _buildHeader(context, now),
                        const SizedBox(height: 24),

                        _buildVoiceSection(context),
                        const SizedBox(height: 12),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final tileWidth = (constraints.maxWidth - 12) / 2;
                            return Wrap(
                              spacing: 12,
                              runSpacing: 12,
                              children: [
                                _actionTile(
                                  context,
                                  tileKey: 'elder_action_expense',
                                  icon: Icons.edit_note_rounded,
                                  label: '记一笔',
                                  onTap: widget.onQuickExpense,
                                  width: tileWidth,
                                ),
                                _actionTile(
                                  context,
                                  tileKey: 'elder_action_todo',
                                  icon: Icons.playlist_add_rounded,
                                  label: '添待办',
                                  onTap: widget.onQuickTodo,
                                  width: tileWidth,
                                ),
                                _actionTile(
                                  context,
                                  tileKey: 'elder_action_scan',
                                  icon: Icons.camera_alt_outlined,
                                  label: '拍一拍 / 识图',
                                  onTap: widget.onUniversalScan,
                                  width: tileWidth,
                                ),
                                _actionTile(
                                  context,
                                  tileKey: 'elder_action_ai',
                                  icon: Icons.smart_toy_outlined,
                                  label: '问 AI',
                                  onTap: widget.onOpenAi,
                                  width: tileWidth,
                                ),
                              ],
                            );
                          },
                        ),
                        const SizedBox(height: 24),

                        // b. 今天要做什么
                        _sectionTitle(context, '今天要办'),
                        if (pendingTodos.isEmpty)
                          _emptyCard(
                            context,
                            '今天没有待办，真好',
                            key: const ValueKey('elder_todos_empty'),
                          )
                        else
                          for (final t in pendingTodos.take(3))
                            _buildTodoTile(context, t),
                        const SizedBox(height: 20),

                        // c. 家里消息
                        _sectionTitle(context, '家里消息'),
                        if (messages.isEmpty)
                          _emptyCard(
                            context,
                            '还没有家里消息，点下面按钮看看',
                            key: const ValueKey('elder_messages_empty'),
                          )
                        else
                          for (final m in messages)
                            _buildMessageRow(context, m),
                        const SizedBox(height: 4),
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 60),
                          child: FilledButton.icon(
                            key: const ValueKey('elder_open_chat'),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                            ),
                            onPressed: _openChat,
                            icon: const Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 26,
                            ),
                            label: const Text(
                              '打开家人聊天',
                              style: TextStyle(
                                fontSize: 20,
                                height: 1.25,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 56),
                          child: OutlinedButton.icon(
                            key: const ValueKey('elder_refresh'),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                            ),
                            onPressed: widget.onRefresh == null
                                ? null
                                : () => unawaited(_refresh()),
                            icon: const Icon(Icons.refresh_rounded, size: 24),
                            label: const Text(
                              '刷新',
                              style: TextStyle(
                                fontSize: 20,
                                height: 1.25,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),

                        // d. 本月花费 + 大按钮
                        _sectionTitle(context, '这个月的花费'),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 18,
                          ),
                          decoration: _cardDecoration(cs),
                          child: Text(
                            '本月花了 ¥${spent.toStringAsFixed(2)}',
                            key: const ValueKey('elder_month_spend'),
                            style: TextStyle(
                              fontSize: 28,
                              height: 1.25,
                              fontWeight: FontWeight.w800,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '只是帮您记个数，不会自动扣款，也不会替您付款。',
                          style: TextStyle(
                            fontSize: 14,
                            height: 1.4,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 12),
                        // e. 一键联系（v2.3 独立开关：关闭后隐藏拨号区，联系人仍保留）
                        if (HomeA11yPrefs.instance.oneTapContacts) ...[
                          _buildContactsSection(context),
                          const SizedBox(height: 24),
                        ],

                        // g. 底部求助
                        _buildFooter(context),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 语音识别结果确认面板：大字号可编辑输入框 + 「加为待办」/「取消」。
/// 通过 `Navigator.pop(text)` 返回用户确认后的文字（取消返回 null）。
class _ElderVoiceConfirmSheet extends StatefulWidget {
  const _ElderVoiceConfirmSheet({required this.initialText});

  final String initialText;

  @override
  State<_ElderVoiceConfirmSheet> createState() =>
      _ElderVoiceConfirmSheetState();
}

class _ElderVoiceConfirmSheetState extends State<_ElderVoiceConfirmSheet> {
  late final TextEditingController _ctrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _error = '请先说一句话，或点「取消」');
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottom),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '您说的是：',
                style: TextStyle(
                  fontSize: 24,
                  height: 1.25,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('elder_voice_result_field'),
                controller: _ctrl,
                autofocus: false,
                minLines: 1,
                maxLines: 3,
                style: TextStyle(fontSize: 22, color: cs.onSurface),
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  errorText: _error,
                  hintText: '可以在这里改一改',
                ),
              ),
              const SizedBox(height: 16),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 64),
                child: FilledButton.icon(
                  key: const ValueKey('elder_voice_add_todo'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                  ),
                  onPressed: _submit,
                  icon: const Icon(Icons.check_circle_outline, size: 28),
                  label: const Text(
                    '加为待办',
                    style: TextStyle(
                      fontSize: 22,
                      height: 1.2,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 60),
                child: OutlinedButton(
                  key: const ValueKey('elder_voice_cancel'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text(
                    '取消',
                    style: TextStyle(
                      fontSize: 22,
                      height: 1.2,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
