import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import 'dart:math' as math;

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../services/chat_c4_service.dart';
import '../services/chat_delta.dart';
import '../services/events_service.dart';
import '../services/family_chat_queue.dart';
import '../services/search_service.dart';
import '../utils/time_format.dart';
import '../widgets/family_chat/chat_c4_models.dart';
import '../features/pickup_cards/pickup_card_detail_sheet.dart';
import 'settings/health_center_page.dart';
import '../widgets/family_chat/chat_connection_status.dart';
import '../widgets/family_chat/chat_convert_sheet.dart';
import '../widgets/family_chat/chat_info_page.dart';
import '../widgets/family_chat/chat_linked_status_bar.dart';
import '../widgets/family_chat/chat_message_action_sheet.dart';
import '../widgets/family_chat/chat_reply_bar.dart';
import '../widgets/family_chat/chat_search_sheet.dart';
import '../widgets/family_chat/chat_unread_badge.dart';
import '../widgets/family_chat/chat_unread_summary_sheet.dart';
import '../widgets/member_avatar.dart';

/// v1.7 C1：独立全屏家庭聊天页（单一 Scaffold，无主导航/底栏）。
///
/// 构造器必须无参可构造：`FamilyChatPage({String? initialMemberId})`。
/// 推荐显式传 [state]；不传时回退到当前活跃的 [AppState.activeInstance]。
///
/// v1.9 C4：新增可选 [c4Service] / [eventsService] 注入（测试用）；默认走真实
/// `AppState` 的服务器配置与 App 级 SSE（`AppState.eventsService`）。
class FamilyChatPage extends StatefulWidget {
  final AppState? state;
  final String? initialMemberId;

  /// v1.8.1：全局搜索直达 —— 进入页面后定位并高亮指定消息（无效/不存在则忽略）。
  final String? initialMessageId;

  /// 进入时预置的输入内容（例如成员抽屉 @TA 追加的「@名字 」）。
  /// 非空时覆盖本机读取到的草稿并立即写回草稿存储。
  final String? initialText;

  /// v1.9 C4：未读/转换/摘要服务；为 null 时按当前状态自动构造。
  final ChatC4Service? c4Service;

  /// v1.9 C4：SSE 事件服务；为 null 时复用 `AppState.eventsService`（App 级）。
  final EventsService? eventsService;

  /// v2.3：聊天内搜索服务；为 null 时按当前状态惰性构造 `SearchService.fromState`。
  final SearchService? searchService;

  const FamilyChatPage({
    super.key,
    this.state,
    this.initialMemberId,
    this.initialMessageId,
    this.initialText,
    this.c4Service,
    this.eventsService,
    this.searchService,
  });

  @override
  State<FamilyChatPage> createState() => _FamilyChatPageState();
}

class _FamilyChatPageState extends State<FamilyChatPage>
    with WidgetsBindingObserver {
  late AppState _state;
  AppState? _ownedState;

  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _viewportKey = GlobalKey();
  final _picker = ImagePicker();
  final Map<String, GlobalKey> _msgKeys = <String, GlobalKey>{};

  bool _sendingImage = false;
  bool _showPlusPanel = false;
  bool _pinnedExpanded = false;
  bool _draftLoaded = false;
  bool _atBottom = true;
  String? _pendingInitialMemberId;
  Timer? _pollTimer;
  Timer? _draftSaveTimer;
  int _failCount = 0;
  /// P0-D §6.1：SSE 健康时校正轮询逐步放宽的步数（0=10s，1=20s，2=40s，3+=60s）。
  int _healthyPollStep = 0;

  // 阅读锚点
  bool _capturedNearBottom = true;
  String? _capturedAnchorId;
  double _capturedAnchorOffset = 0;

  // ---------- v1.9 C4：未读 / 引用 / @提及 / 转换关联 / SSE ----------
  ChatC4Service? _c4;
  bool _ownsC4 = false;
  String _c4ConfigKey = '';
  EventsService? _events;
  StreamSubscription<LifeOsEvent>? _eventSub;

  bool _unreadLoaded = false;
  int _lastReadSeq = 0;
  int _unreadCount = 0;
  int _maxSeqSeen = 0;
  bool _markingRead = false;
  int? _pendingReadTarget;
  bool _initialLoadDone = false;
  bool _unreadJumpDone = false;
  int _lastTopSeq = 0;

  /// 输入区当前的引用草稿；发送成功后清空。
  ChatReplyDraft? _replyDraft;

  /// 转换成功 / SSE `task_handoff` / `linked_update` 带来的乐观关联状态（按消息 id）。
  final Map<String, Map<String, dynamic>> _linkedOverrides =
      <String, Map<String, dynamic>>{};
  String? _convertBusyId;
  Future<void>? _eventRefreshFuture;
  /// 正在定位首条未读（程序化滚动）：期间不推进已读，避免把「进页」误当成「滚到底」。
  bool _revealingFirstUnread = false;
  /// 用户手指/指针正在拖动列表（区分用户滚动与程序化 jumpTo/ensureVisible）。
  bool _userDragActive = false;

  /// v1.8.1：全局搜索直达需要高亮定位的消息 id。
  String? _highlightMessageId;

  /// v2.3：是否正在拉取消息（「重新拉取」状态）。
  bool _refreshing = false;

  /// v2.3：聊天内搜索服务缓存（按 serverUrl + apiKey 失效）。
  SearchService? _searchService;
  String _searchServiceKey = '';

  static const double _bottomThreshold = 72;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pendingInitialMemberId = widget.initialMemberId;
    final provided = widget.state ?? AppState.activeInstance;
    if (provided != null) {
      _state = provided;
    } else {
      final owned = AppState();
      _ownedState = owned;
      _state = owned;
      unawaited(owned.init());
    }
    _resolveC4();
    _state.addListener(_onStateChanged);
    _scroll.addListener(_onScroll);
    _resolveEvents();
    // 首帧不预先跳到底部：加载完成后若无未读目标由 _initialLoad 滚到底，
    // 有未读目标则定位到首条未读（否则会与 _revealFirstUnread 竞争并误清未读）。
    unawaited(_initialLoad());
  }

  @override
  void didUpdateWidget(covariant FamilyChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.state ?? AppState.activeInstance;
    if (next != null && !identical(next, _state)) {
      _detachEvents();
      _state.removeListener(_onStateChanged);
      _state = next;
      _state.addListener(_onStateChanged);
      _searchService = null;
      _searchServiceKey = '';
      _resolveC4();
      _resolveEvents();
    }
    if (widget.initialMemberId != oldWidget.initialMemberId) {
      _pendingInitialMemberId = widget.initialMemberId;
      _maybeApplyInitialMention();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detachEvents();
    if (_ownsC4) _c4?.dispose();
    _c4 = null;
    _pollTimer?.cancel();
    _draftSaveTimer?.cancel();
    _state.removeListener(_onStateChanged);
    // 退出前把未发送的输入保存为草稿（按 实例+成员 隔离）。
    final draft = _ctrl.text;
    if (draft.isNotEmpty) {
      unawaited(_state.saveChatDraft(draft));
    }
    final owned = _ownedState;
    if (owned != null) {
      if (identical(AppState.activeInstance, owned)) {
        AppState.activeInstance = null;
      }
      owned.dispose();
    }
    _ctrl.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _failCount = 0;
      _healthyPollStep = 0;
      // v1.9 O3：回到前台立即补发本机未确认消息（不依赖首次刷新是否成功），
      // 随后再刷新消息合并服务端回包；_pollOnce 不再重复 flush，保证一次恢复只触发一次。
      unawaited(_state.flushPendingChatMessages());
      unawaited(_pollOnce(flushPending: false));
    } else {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  // ---------- v1.9 C4：服务注入 / SSE 订阅 ----------

  void _resolveC4() {
    final injected = widget.c4Service;
    if (injected != null) {
      if (!identical(_c4, injected)) {
        if (_ownsC4) _c4?.dispose();
        _c4 = injected;
        _ownsC4 = false;
        _c4ConfigKey = '';
      }
      return;
    }
    final baseUrl = _state.serverUrl.trim();
    final apiKey = _state.apiKey.trim();
    final key = '$baseUrl\n$apiKey';
    if (_ownsC4 && _c4ConfigKey == key) return;
    if (_ownsC4) _c4?.dispose();
    _c4ConfigKey = key;
    if (baseUrl.isEmpty || apiKey.isEmpty) {
      _c4 = null;
      _ownsC4 = false;
    } else {
      _c4 = ChatC4Service(baseUrl: baseUrl, apiKey: apiKey);
      _ownsC4 = true;
    }
  }

  void _resolveEvents() {
    final target = widget.eventsService ?? _state.eventsService;
    if (target == null) {
      if (_events != null && widget.eventsService == null) _detachEvents();
      return;
    }
    if (identical(target, _events)) return;
    _detachEvents();
    _events = target;
    _eventSub = target.events.listen(_onLifeOsEvent);
    target.connected.addListener(_onLiveChanged);
    target.reconnectAttempt.addListener(_onLiveChanged);
    _onLiveChanged();
  }

  void _detachEvents() {
    _eventSub?.cancel();
    _eventSub = null;
    _events?.connected.removeListener(_onLiveChanged);
    _events?.reconnectAttempt.removeListener(_onLiveChanged);
    _events = null;
  }

  void _onLiveChanged() {
    final healthy = _sseHealthy;
    if (!healthy) {
      // SSE 断开/重连中：立即回到原始 10s 基线轮询。
      _healthyPollStep = 0;
      if (mounted && _initialLoadDone) _schedulePoll();
    }
    if (mounted) setState(() {});
  }

  // ---------- 生命周期：加载 / 轮询 / 刷新 ----------

  Future<void> _initialLoad() async {
    final stored = await _state.loadChatDraft();
    if (!mounted) return;
    final seed = widget.initialText;
    final draft =
        (seed != null && seed.isNotEmpty) ? seed : stored;
    if (seed != null && seed.isNotEmpty && seed != stored) {
      unawaited(_state.saveChatDraft(seed));
    }
    if (_ctrl.text.isEmpty && draft.isNotEmpty) {
      _ctrl.text = draft;
      _ctrl.selection = TextSelection.collapsed(offset: draft.length);
    }
    _draftLoaded = true;
    _maybeApplyInitialMention();
    setState(() {});
    await _pollOnce(refreshUnread: false);
    if (!mounted) return;
    await _refreshUnread();
    if (!mounted) return;
    // 全局搜索直达消息：优先于未读定位，进入即定位并高亮该条。
    final searchTargetId = (widget.initialMessageId ?? '').trim();
    final hasSearchTarget = searchTargetId.isNotEmpty &&
        _state.messages.any((m) => chatRowId(m) == searchTargetId);
    // 有未读时定位到第一条未读（不强行跳到底部，让「未读 N 条」浮标可见，用户滚到底后才清未读）。
    final firstUnread = _firstUnreadMessageId();
    final hasUnreadTarget =
        _unreadShown > 0 && firstUnread != null && !_unreadJumpDone;
    _initialLoadDone = true;
    if (hasSearchTarget) {
      _unreadJumpDone = true;
      _capturedNearBottom = false;
      _highlightMessageId = searchTargetId;
      _revealMessageById(searchTargetId);
    } else if (hasUnreadTarget) {
      _unreadJumpDone = true;
      _capturedNearBottom = false;
      _revealFirstUnread(firstUnread);
    } else {
      _capturedNearBottom = true;
      _scrollToBottom(animated: false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _updateAtBottom();
        _capturedNearBottom = _isNearBottom();
        // 进入页面本身不清未读：只有用户手动滚到底或点浮标跳转后才推进已读。
      });
    }
  }

  /// 定位到第一条未读并保持「已读只随滚到底推进」。
  ///
  /// `ListView.builder` 只为可见区域（含 cacheExtent）建子项，首条未读离屏幕较远时
  /// 没有 context，故先按序号估算偏移跳过去，再逐屏向后扫直到它被构建，最后
  /// `ensureVisible` 对齐到视口上方 20% 处。全程不改变 `_lastReadSeq`。
  void _revealFirstUnread(String firstUnreadId) =>
      _revealMessageById(firstUnreadId);

  void _revealMessageById(String targetId) {
    _revealingFirstUnread = true;
    var attempts = 0;
    var estimated = false;
    void finish() {
      _revealingFirstUnread = false;
      if (!mounted) return;
      _updateAtBottom();
      _capturedNearBottom = _isNearBottom();
      // 定位首条未读不代表已读：仅记录当前是否接近底部，等用户滚到底再推进。
    }

    void step() {
      if (!mounted || !_scroll.hasClients) return;
      final ctx = _msgKeys[targetId]?.currentContext;
      if (ctx != null) {
        unawaited(Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 1),
          alignment: 0.2,
        ).whenComplete(() {
          if (!mounted) return;
          WidgetsBinding.instance.addPostFrameCallback((_) => finish());
        }));
        return;
      }
      final pos = _scroll.position;
      final msgs = _state.messages;
      var next = pos.pixels;
      if (!estimated) {
        estimated = true;
        final idx = msgs.indexWhere((m) => chatRowId(m) == targetId);
        if (idx >= 0 && msgs.length > 1 && pos.maxScrollExtent > 0) {
          final est = pos.maxScrollExtent * (idx / msgs.length);
          // 往前退一屏再向后扫：行高不完全一致时也不会越过目标。
          next = (est - pos.viewportDimension).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          ).toDouble();
        } else {
          next = pos.pixels + pos.viewportDimension * 0.7;
        }
      } else {
        next = pos.pixels + pos.viewportDimension * 0.7;
      }
      if (next > pos.maxScrollExtent) next = pos.maxScrollExtent;
      final stuck = next <= pos.pixels + 0.5;
      if (stuck || attempts >= 80) {
        WidgetsBinding.instance.addPostFrameCallback((_) => finish());
        return;
      }
      attempts++;
      pos.jumpTo(next.clamp(pos.minScrollExtent, pos.maxScrollExtent).toDouble());
      // 确保下一帧一定会到来（jumpTo 本身不保证调度新帧）。
      WidgetsBinding.instance.scheduleFrame();
      WidgetsBinding.instance.addPostFrameCallback((_) => step());
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => step());
  }

  bool get _sseHealthy =>
      _events?.connected.value == true &&
      (_events?.reconnectAttempt.value ?? 0) == 0;

  void _schedulePoll() {
    _pollTimer?.cancel();
    if (!mounted) return;
    final delay = chatPollDelay(
      failCount: _failCount,
      sseHealthy: _sseHealthy,
      healthyStep: _healthyPollStep,
    );
    _pollTimer = Timer(delay, () {
      unawaited(_pollOnce());
    });
  }

  /// 前台每 10s 增量刷新；失败退避 30s → 60s 封顶；后台不轮询。
  /// P0-D：App 级 SSE 已连接且未重连时，成功后逐步放宽校正间隔（10s→20s→40s→60s）。
  /// v1.9 C4：轮询同时轻量刷新未读数（只读，不会清未读）。
  Future<void> _pollOnce({
    bool refreshUnread = true,
    bool flushPending = true,
  }) async {
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.inactive ||
        lifecycle == AppLifecycleState.detached) {
      return;
    }
    _resolveC4();
    _resolveEvents();
    if (mounted) setState(() => _refreshing = true);
    try {
      await _state.refreshMessages();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
    if (!mounted) return;
    if (_state.messagesRefreshFailed) {
      _failCount = _failCount >= 2 ? 2 : _failCount + 1;
      _healthyPollStep = 0;
    } else {
      _failCount = 0;
      if (_sseHealthy) {
        _healthyPollStep++;
      } else {
        _healthyPollStep = 0;
      }
      if (flushPending) unawaited(_state.flushPendingChatMessages());
    }
    if (refreshUnread) await _refreshUnread(silent: true);
    _schedulePoll();
  }

  Future<void> _manualRefresh() async {
    _resolveC4();
    _resolveEvents();
    if (mounted) setState(() => _refreshing = true);
    try {
      await _state.refreshMessages();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
    if (!mounted) return;
    if (_state.messagesRefreshFailed) {
      _failCount = _failCount >= 2 ? 2 : _failCount + 1;
      _healthyPollStep = 0;
    } else {
      _failCount = 0;
      if (_sseHealthy) {
        _healthyPollStep++;
      } else {
        _healthyPollStep = 0;
      }
      unawaited(_state.flushPendingChatMessages());
    }
    await _refreshUnread(silent: true);
    _schedulePoll();
  }

  // ---------- v1.9 C4：未读计数 / 已读推进 / 未读摘要 ----------

  String get _myMemberId => _state.currentMember?['id']?.toString() ?? '';

  String get _myName => _state.currentMember?['name']?.toString() ?? '';

  bool _isRowDeleted(Map<String, dynamic> m) {
    if (m['deleted_at'] != null) return true;
    if (m['_deleted'] == true) return true;
    return false;
  }

  int? _seqOf(Map<String, dynamic> m) {
    final raw = m['seq'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString() ?? '');
  }

  /// 是否「他人可见」的未读候选：非本人、非本地待发、未删除、有 seq。
  bool _countsAsOthersUnread(Map<String, dynamic> m) {
    if (m['_local_pending'] == true) return false;
    if (_isRowDeleted(m)) return false;
    final owner = m['owner_id']?.toString();
    final myId = _myMemberId;
    if (myId.isNotEmpty && owner == myId) return false;
    final seq = _seqOf(m);
    if (seq == null) return false;
    return true;
  }

  /// 从已加载消息计算「别人发的、seq 超过已读位置」的条数（兜底/交叉校验）。
  int _countUnreadFromMessages() {
    var count = 0;
    for (final m in _state.messages) {
      if (!_countsAsOthersUnread(m)) continue;
      final seq = _seqOf(m)!;
      if (seq > _lastReadSeq) count++;
    }
    return count;
  }

  /// 过滤服务端 unread_seqs 中明显不属于「他人可见未读」的 seq（自己发的 / 已删除）。
  List<int> _sanitizeUnreadSeqs(List<int> raw) {
    final bySeq = <int, Map<String, dynamic>>{};
    for (final m in _state.messages) {
      final s = _seqOf(m);
      if (s != null) bySeq[s] = m;
    }
    final out = <int>[];
    for (final s in raw) {
      final row = bySeq[s];
      if (row != null && !_countsAsOthersUnread(row)) continue;
      out.add(s);
    }
    return out;
  }

  /// 当前展示的未读数：服务端未读计数与本地按消息推导取较大值（只计他人可见消息）。
  int get _unreadShown {
    if (!_unreadLoaded) return 0;
    final fromMessages = _countUnreadFromMessages();
    return math.max(_unreadCount, fromMessages);
  }

  String? _firstUnreadMessageId() {
    for (final m in _state.messages) {
      if (!_countsAsOthersUnread(m)) continue;
      final seq = _seqOf(m)!;
      if (seq > _lastReadSeq) {
        final id = chatRowId(m);
        if (id.isNotEmpty) return id;
      }
    }
    return null;
  }

  List<String> _unreadMessageIds() {
    final out = <String>[];
    for (final m in _state.messages) {
      if (!_countsAsOthersUnread(m)) continue;
      final seq = _seqOf(m)!;
      if (seq > _lastReadSeq) {
        final id = chatRowId(m);
        if (id.isNotEmpty) out.add(id);
      }
    }
    return out;
  }

  void _applyUnread(ChatUnread u) {
    _lastReadSeq = math.max(_lastReadSeq, u.lastReadSeq);
    final seqs = _sanitizeUnreadSeqs(u.unreadSeqs);
    final fromMsgs = _countUnreadFromMessages();
    final serverCount = u.unreadCount < 0 ? 0 : u.unreadCount;
    final serverMax = math.max(serverCount, seqs.length);
    // unread_seqs 非空时以清洗后的 seq 列表为准（避免把本人/已删消息算进去）；
    // 服务端只给计数（没有 seq 列表）时保留计数并按本地消息兜底。
    final base = u.unreadSeqs.isNotEmpty ? seqs.length : serverMax;
    _unreadCount = math.max(base, fromMsgs);
    _maxSeqSeen = math.max(
      _maxSeqSeen,
      math.max(u.maxSeq, math.max(_lastReadSeq, _maxSeqFromMessages())),
    );
    _unreadLoaded = true;
  }

  int _maxSeqFromMessages() {
    var top = 0;
    for (final m in _state.messages) {
      final s = _seqOf(m);
      if (s != null && s > top) top = s;
    }
    return top;
  }

  /// 拉取服务端未读（进入页面 / 定时轮询 / SSE 事件后调用）。失败保持现值。
  Future<void> _refreshUnread({bool silent = false}) async {
    final svc = _c4;
    if (svc == null) return;
    try {
      final u = await svc.fetchUnread();
      if (!mounted) return;
      setState(() => _applyUnread(u));
      if (!silent) _maybeMarkRead();
    } catch (e) {
      debugPrint('family chat unread fetch failed: $e');
    }
  }

  /// 仅在列表已在底部（滚到最新）时，把已读位置单调推进到当前最新 seq。
  void _maybeMarkRead() {
    if (!mounted || !_initialLoadDone) return;
    if (!_unreadLoaded || _atBottom == false) return;
    final svc = _c4;
    if (svc == null) return;
    // 只推进到「本地已加载并展示过的消息」的最大 seq：SSE 提到但尚未拉到的
    // 新消息不会被误标已读（刷新失败时下次滚到底再推进）。
    final target = _maxSeqFromMessages();
    if (target <= _lastReadSeq) return;
    unawaited(_advanceRead(target));
  }

  /// 单调推进已读：并发调用会合并到最大目标 seq；失败不推进本地位置（下次重试）。
  Future<void> _advanceRead(int target) async {
    final svc = _c4;
    if (svc == null) return;
    if (target <= _lastReadSeq) return;
    final queued = _pendingReadTarget ?? 0;
    if (target > queued) _pendingReadTarget = target;
    if (_markingRead) return;
    _markingRead = true;
    try {
      while (mounted) {
        final next = _pendingReadTarget;
        if (next == null || next <= _lastReadSeq) break;
        _pendingReadTarget = null;
        final result = await svc.markRead(next);
        if (!mounted) break;
        setState(() => _applyUnread(result));
      }
    } catch (e) {
      debugPrint('family chat markRead failed: $e');
    } finally {
      _markingRead = false;
    }
  }

  void _updateAtBottom() {
    final at = _isNearBottom();
    if (at != _atBottom && mounted) {
      setState(() => _atBottom = at);
    }
  }

  void _handleUserScroll(ScrollNotification n) {
    if (n.depth != 0) return;
    final at = n.metrics.extentAfter <= _bottomThreshold;
    if (n is ScrollStartNotification && n.dragDetails != null) {
      _userDragActive = true;
      return;
    }
    if (n is ScrollUpdateNotification) {
      if (n.dragDetails != null) _userDragActive = true;
      if (at && _userDragActive) {
        // 用户手动滚到底部：先同步 _atBottom 再推已读。
        if (!_atBottom && mounted) setState(() => _atBottom = true);
        if (!_revealingFirstUnread) _maybeMarkRead();
      }
      return;
    }
    if (n is ScrollEndNotification) {
      _userDragActive = false;
      // 仅用户滚动（拖动 / 惯性 / 滚轮）或显式跳转触发的到底才推进已读；
      // 定位首条未读的 ensureVisible / jumpTo 期间不推进。
      if (at && !_revealingFirstUnread) {
        if (!_atBottom && mounted) setState(() => _atBottom = true);
        _maybeMarkRead();
      }
    }
  }

  void _jumpAndMarkRead() {
    _capturedNearBottom = true;
    // 滚动动画结束后再根据实际位置推进已读（若内容本来就不足一屏则立即推进）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      void settle() {
        if (!mounted) return;
        _updateAtBottom();
        if (!_atBottom) setState(() => _atBottom = true);
        _maybeMarkRead();
      }

      final target = _scroll.position.maxScrollExtent;
      if ((target - _scroll.position.pixels).abs() < 1) {
        settle();
        return;
      }
      _scroll
          .animateTo(
            target,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          )
          .whenComplete(settle);
    });
  }

  Future<void> _openUnreadSummary() async {
    final svc = _c4;
    if (svc == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('未连接服务器，无法生成摘要')));
      return;
    }
    final ids = _unreadMessageIds();
    final count = _unreadShown;
    await showChatUnreadSummarySheet(
      context,
      loader: () async {
        if (ids.isNotEmpty) {
          return svc.summarizeUnread(messageIds: ids);
        }
        return svc.summarizeUnread(limit: count > 0 ? count : 50);
      },
      onCreateTodo: (index, item) =>
          _state.createTodoFromChatSummary(index, item),
      hint: count > 0 ? '将基于 $count 条未读消息生成摘要' : '将基于最近消息生成摘要',
    );
  }

  // ---------- 滚动锚点 ----------

  bool _isNearBottom() {
    if (!_scroll.hasClients) return true;
    final pos = _scroll.position;
    return (pos.maxScrollExtent - pos.pixels) <= _bottomThreshold;
  }

  void _onScroll() {
    final at = _isNearBottom();
    if (at != _atBottom && mounted) {
      setState(() => _atBottom = at);
    }
  }

  void _scrollToBottom({bool animated = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final target = _scroll.position.maxScrollExtent;
      if ((target - _scroll.position.pixels).abs() < 1) return;
      if (animated) {
        _scroll.animateTo(
          target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      } else {
        _scroll.jumpTo(target);
      }
    });
  }

  void _captureAnchor() {
    _capturedNearBottom = _isNearBottom();
    _capturedAnchorId = null;
    if (_capturedNearBottom) return;
    final listBox =
        _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (listBox == null || !listBox.attached) return;
    final listTop = listBox.localToGlobal(Offset.zero).dy;
    for (final m in _state.messages) {
      final id = m['id']?.toString() ?? '';
      final ctx = _msgKeys[id]?.currentContext;
      final box = ctx?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero).dy - listTop;
      if (top + box.size.height > 1) {
        _capturedAnchorId = id;
        _capturedAnchorOffset = top;
        return;
      }
    }
  }

  void _restoreAnchorOrAutoScroll() {
    if (!_scroll.hasClients) return;
    if (_capturedNearBottom) {
      _scrollToBottom();
      return;
    }
    final id = _capturedAnchorId;
    if (id == null) return;
    final listBox =
        _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    final box = _msgKeys[id]?.currentContext?.findRenderObject() as RenderBox?;
    if (listBox == null ||
        box == null ||
        !listBox.attached ||
        !box.attached) {
      return;
    }
    final curTop =
        box.localToGlobal(Offset.zero).dy - listBox.localToGlobal(Offset.zero).dy;
    final delta = curTop - _capturedAnchorOffset;
    if (delta.abs() > 0.5) {
      final pos = _scroll.position;
      final target =
          (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
      _scroll.jumpTo(target.toDouble());
    }
  }

  void _onStateChanged() {
    if (!mounted) return;
    _resolveC4();
    _resolveEvents();
    _maybeApplyInitialMention();
    final hid = _highlightMessageId;
    if (hid != null &&
        !_state.messages.any(
          (m) => chatRowId(m) == hid && !_isRowDeleted(m),
        )) {
      // 高亮中的消息被删除/失效后不再保留定位态。
      _highlightMessageId = null;
    }
    _captureAnchor();
    // 原本停在底部且消息变多（自己发出 / SSE 拉到新消息）时，滚到底后推进已读。
    final topSeq = _maxSeqFromMessages();
    final grew = topSeq > _lastTopSeq;
    if (topSeq > _lastTopSeq) _lastTopSeq = topSeq;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _restoreAnchorOrAutoScroll();
      if (grew && _capturedNearBottom && _atBottom) _maybeMarkRead();
    });
  }

  // ---------- v1.9 C4：SSE 事件联动 ----------

  void _onLifeOsEvent(LifeOsEvent event) {
    if (!mounted) return;
    switch (event.type) {
      case 'family_message':
        final msgId = event.resourceId ?? '';
        final action = event.action ?? '';
        final ownerId = event.ownerId ?? '';
        final hasLink = (event.linkedStatus ?? '').isNotEmpty ||
            (event.linkedEntityType ?? '').isNotEmpty ||
            (event.linkedEntityId ?? '').isNotEmpty;
        if (msgId.isNotEmpty && hasLink && action != 'deleted') {
          _linkedOverrides[msgId] = <String, dynamic>{
            if ((event.linkedEntityType ?? '').isNotEmpty)
              'linked_entity_type': event.linkedEntityType,
            if ((event.linkedEntityId ?? '').isNotEmpty)
              'linked_entity_id': event.linkedEntityId,
            if ((event.linkedStatus ?? '').isNotEmpty)
              'linked_status': event.linkedStatus,
          };
          if (mounted) setState(() {});
        }
        final myId = _myMemberId;
        final fromOthers = ownerId.isEmpty || myId.isEmpty || ownerId != myId;
        // 非本人新消息或关联状态变化：立即增量拉取消息与未读（≤2s，实际一次往返）。
        unawaited(_refreshFromEvent(
          fromOthers: fromOthers,
          pullMessages: fromOthers ||
              action == 'created' ||
              action == 'deleted' ||
              action == 'restored' ||
              action == 'edited' ||
              action == 'linked_update',
        ));
        break;
      case 'task_handoff':
        final payload = event.payload;
        final sourceId = payload['source_id']?.toString() ?? '';
        final status = payload['status']?.toString() ??
            payload['handoff_status']?.toString() ??
            _handoffStatusFromAction(event.action);
        if (sourceId.isNotEmpty && status.isNotEmpty) {
          final prev = _linkedOverrides[sourceId] ?? <String, dynamic>{};
          _linkedOverrides[sourceId] = <String, dynamic>{
            ...prev,
            'linked_entity_type':
                event.linkedEntityType ?? prev['linked_entity_type'] ?? 'task_handoff',
            'linked_entity_id':
                event.linkedEntityId ?? prev['linked_entity_id'] ?? event.resourceId,
            'linked_status': status,
          };
          if (mounted) setState(() {});
        }
        // 交接状态变化通常也带一条 family_message linked_update；这里再轻量拉一次保证一致。
        unawaited(_refreshFromEvent(fromOthers: true, pullMessages: false));
        break;
      case 'reconcile_update':
        // 若当前复用的是 App 级 SSE，main.dart 已统一触发 refreshReconcileLight，避免重复请求。
        if (widget.eventsService != null || _state.eventsService == null) {
          unawaited(_state.refreshReconcileLight());
        }
        break;
      default:
        // permission_bump 等交给既有 perm_version_watcher，这里不重复实现。
        break;
    }
  }

  static String _handoffStatusFromAction(String? action) {
    switch (action) {
      case 'offered':
        return 'offered';
      case 'accepted':
        return 'accepted';
      case 'declined':
        return 'declined';
      case 'withdrawn':
        return 'withdrawn';
      case 'completed':
        return 'completed';
      default:
        return action ?? '';
    }
  }

  Future<void> _refreshFromEvent({
    required bool fromOthers,
    required bool pullMessages,
  }) async {
    // 合并并发事件触发的刷新，避免连发多条消息时重复打满请求。
    final running = _eventRefreshFuture;
    if (running != null) {
      await running;
      if (!mounted) return;
    }
    final future = () async {
      if (pullMessages) {
        try {
          await _state.refreshMessagesFromEvent();
        } catch (e) {
          debugPrint('family chat event refresh failed: $e');
        }
      }
      if (mounted) await _refreshUnread(silent: true);
      if (mounted && fromOthers) {
        // 只更新本地推导用的「最新 seq 上界」，不主动标已读（除非用户仍在底部）。
        _maxSeqSeen = math.max(_maxSeqSeen, _maxSeqFromMessages());
      }
    }();
    _eventRefreshFuture = future;
    try {
      await future;
    } finally {
      if (identical(_eventRefreshFuture, future)) _eventRefreshFuture = null;
    }
  }

  // ---------- 输入 / 草稿 / 发送 ----------

  void _onInputChanged(String value) {
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(_state.saveChatDraft(value));
    });
    if (mounted) setState(() {});
  }

  Future<void> _sendText() async {
    final clean = _ctrl.text.trim();
    if (clean.isEmpty) return;
    // v1.9 C4：引用回复（reply_to_id）与 @提及（按昵称解析成成员 id 列表）。
    final quoted = _replyDraft;
    final replyToId = quoted?.messageId;
    final mentionIds = parseMentionsFromText(clean, _state.familyMembers);
    // 立即清空并发出，不等上一条完成，也不拦下一条文字。
    _ctrl.clear();
    _draftSaveTimer?.cancel();
    unawaited(_state.saveChatDraft(''));
    _focus.requestFocus();
    _capturedNearBottom = true;
    _scrollToBottom();
    setState(() => _replyDraft = null);
    try {
      await _state.postFamilyMessage(
        clean,
        replyToId: replyToId,
        mentions: mentionIds.isEmpty ? null : mentionIds,
      );
    } catch (e) {
      if (!mounted) return;
      if (replyToId != null) {
        setState(() => _replyDraft ??= quoted);
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('发送失败：$e')));
    }
  }

  /// v1.7 C3：选图/拍照 → 压缩至 1080px / 72% → 复制到应用私有媒体目录得到
  /// 可恢复的本机引用 → 弹出预览确认层（可填图片说明、取消/发送）。
  /// 确认发送才正式入队（与文字消息同一队列：同一消息 ID 贯穿上传、提交、
  /// 重试与杀进程恢复）；取消或页面销毁则不产生待发，并删除暂存文件。
  Future<void> _pickAndSendPhoto(ImageSource source) async {
    if (_sendingImage) return;
    final XFile? file;
    try {
      file = await _picker.pickImage(
        source: source,
        maxWidth: 1080,
        maxHeight: 1080,
        imageQuality: 72,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法打开相机/相册：$e')));
      }
      return;
    }
    if (file == null || !mounted) return;
    setState(() => _sendingImage = true);
    final FamilyChatStagedMedia staged;
    try {
      staged = await FamilyChatMediaStore.stage(
        sourcePath: file.path,
        fileNameHint: file.name,
        mime: file.mimeType,
        instanceId: _state.chatInstanceId,
        memberId: _state.chatMemberId,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _sendingImage = false);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法保存图片：$e')));
      }
      return;
    }
    if (!mounted) {
      // 页面已销毁：不留孤儿暂存文件，也不产生待发记录。
      unawaited(FamilyChatMediaStore.discard(staged.localPath));
      return;
    }
    setState(() => _sendingImage = false);
    final draftSnapshot = _ctrl.text;
    final confirmed = await showFamilyChatMediaPreview(
      context: context,
      staged: staged,
      initialCaption: draftSnapshot.trim(),
    );
    if (confirmed == null) {
      // 取消：不产生待发，清理暂存文件。
      await FamilyChatMediaStore.discard(staged.localPath);
      return;
    }
    if (!mounted) return;
    // 确认发送：正式入队；输入框在等待期间若被改动则不覆盖新草稿。
    if (_ctrl.text == draftSnapshot) {
      _ctrl.clear();
      _draftSaveTimer?.cancel();
      unawaited(_state.saveChatDraft(''));
    }
    _capturedNearBottom = true;
    _scrollToBottom();
    setState(() {});
    try {
      await _state.postFamilyMessage(
        confirmed,
        localMediaPath: staged.localPath,
        attachmentId: staged.attachmentId,
        mediaMime: staged.mime,
        mediaWidth: staged.width,
        mediaHeight: staged.height,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('发图失败：$e')));
      }
    }
  }

  void _maybeApplyInitialMention() {
    final target = _pendingInitialMemberId;
    if (target == null) return;
    for (final m in _state.familyMembers) {
      if (m['id']?.toString() == target) {
        _pendingInitialMemberId = null;
        final name = (m['name'] ?? '').toString();
        if (name.isNotEmpty && _draftLoaded) _insertMention(name);
        return;
      }
    }
  }

  void _insertMention(String name) {
    final text = _ctrl.text;
    final sel = _ctrl.selection;
    var start = sel.isValid ? sel.start : text.length;
    var end = sel.isValid ? sel.end : text.length;
    if (start < 0 || start > text.length) start = text.length;
    if (end < start || end > text.length) end = start;
    final before = text.substring(0, start);
    final after = text.substring(end);
    final prefix = (before.isEmpty ||
            before.endsWith(' ') ||
            before.endsWith('\n'))
        ? ''
        : ' ';
    final mention = '$prefix@$name ';
    final next = before + mention + after;
    _ctrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: before.length + mention.length),
    );
    _focus.requestFocus();
    _onInputChanged(next);
  }

  Future<void> _pickMentionMember() async {
    if (_showPlusPanel) setState(() => _showPlusPanel = false);
    final members = _state.familyMembers;
    if (members.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('暂无可 @ 的家庭成员，请先同步')));
      return;
    }
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                title: Text(
                  '选择要 @ 提醒的家人',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              ...members.map((m) {
                final name = (m['name'] ?? '').toString();
                final online = m['is_online'] == true;
                return ListTile(
                  leading: CircleAvatar(
                    radius: 16,
                    child: Text(
                      name.isNotEmpty
                          ? String.fromCharCode(name.runes.first)
                          : '家',
                    ),
                  ),
                  title: Text('@$name'),
                  subtitle: Text(
                    '${online ? '在线' : '离线'} · ${m['role'] == 'admin' ? '管理员' : '家庭成员'}',
                  ),
                  onTap: () => Navigator.pop(ctx, name),
                );
              }),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (chosen != null && chosen.isNotEmpty) _insertMention(chosen);
  }

  // ---------- v2.3：聊天信息 / 聊天内搜索 / 更多菜单 / 连接状态 ----------

  ChatConnectionStatus _connectionStatus() {
    final live = _events;
    // 只有 SSE 通道确实启动过（或已有连接/重连计数）才展示重连态；
    // 未启用实时推送时不要伪装成“正在重连”。
    final sseActive = live != null &&
        (live.isStarted || live.connected.value || live.reconnectAttempt.value > 0);
    return ChatConnectionStatus(
      sseEnabled: sseActive,
      sseConnected: live?.connected.value == true,
      reconnectAttempt: live?.reconnectAttempt.value ?? 0,
      refreshing: _refreshing,
      refreshFailed: _state.messagesRefreshFailed,
      pendingCount: _state.chatPendingCount + _state.chatFailedCount,
    );
  }

  /// 当前可见的置顶消息（过滤已删与本机待发占位），按置顶时间倒序。
  List<Map<String, dynamic>> _pinnedVisibleMessages() {
    final list = _state.pinnedMessages
        .where((m) => !_isRowDeleted(m) && m['_local_pending'] != true)
        .toList();
    list.sort((a, b) {
      final ta = parseServerTime(a['pinned_at'])?.millisecondsSinceEpoch ?? 0;
      final tb = parseServerTime(b['pinned_at'])?.millisecondsSinceEpoch ?? 0;
      return tb.compareTo(ta);
    });
    return list;
  }

  SearchService _resolveSearchService() {
    final injected = widget.searchService;
    if (injected != null) return injected;
    final key = '${_state.serverUrl.trim()}\n${_state.apiKey.trim()}';
    if (_searchService == null || _searchServiceKey != key) {
      _searchServiceKey = key;
      _searchService = SearchService.fromState(_state);
    }
    return _searchService!;
  }

  /// 打开聊天信息页；从置顶消息/图片返回的消息 id 在原聊天内定位（不压入新聊天页）。
  Future<void> _openChatInfo() async {
    _focus.unfocus();
    if (_showPlusPanel) setState(() => _showPlusPanel = false);
    _captureAnchor();
    final picked = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (_) => ChatInfoPage(state: _state),
      ),
    );
    if (!mounted) return;
    if (picked != null && picked.isNotEmpty) {
      _locateFromPanel(picked, highlight: false);
    } else {
      // 返回聊天：保持离开前的阅读位置；期间若有轮询合并，按锚点恢复。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _restoreAnchorOrAutoScroll();
      });
    }
  }

  /// 右上角搜索：只查家庭消息，点选结果后在原聊天内定位并高亮。
  Future<void> _openSearch() async {
    _focus.unfocus();
    if (_showPlusPanel) setState(() => _showPlusPanel = false);
    // 立即落盘当前输入，避免搜索期间应用被回收丢失草稿（页面本身保持挂载）。
    if (_draftLoaded && _ctrl.text.isNotEmpty) {
      _draftSaveTimer?.cancel();
      unawaited(_state.saveChatDraft(_ctrl.text));
    }
    _captureAnchor();
    final visible = <String>{};
    for (final m in _state.messages) {
      if (_isRowDeleted(m) || m['_local_pending'] == true) continue;
      final id = chatRowId(m);
      if (id.isNotEmpty) visible.add(id);
    }
    final picked = await showChatSearchSheet(
      context,
      service: _resolveSearchService(),
      visibleMessageIds: visible,
    );
    if (!mounted) return;
    if (picked != null && picked.isNotEmpty) {
      _locateFromPanel(picked, highlight: true);
    } else {
      // 未选结果返回：保持离开前的阅读位置；期间若有轮询合并，按锚点恢复，
      // 不因打开/关闭搜索把历史浏览滚到底部或清空未读。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _restoreAnchorOrAutoScroll();
      });
    }
  }

  /// 从搜索/聊天信息回到聊天定位消息。消息必须仍在当前可见列表里且未删除，
  /// 否则只提示失效，不显示内容也不高亮。
  void _locateFromPanel(String id, {required bool highlight}) {
    final exists = _state.messages.any(
      (m) => chatRowId(m) == id && !_isRowDeleted(m),
    );
    if (!exists) {
      if (mounted) {
        setState(() => _highlightMessageId = null);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('该消息已失效或无权查看')),
        );
      }
      return;
    }
    _unreadJumpDone = true;
    _capturedNearBottom = false;
    _capturedAnchorId = null;
    setState(() {
      _highlightMessageId = highlight ? id : null;
    });
    _revealMessageById(id);
  }

  void _jumpToFirstUnreadFromMenu() {
    final id = _firstUnreadMessageId();
    if (id == null || _unreadShown <= 0) return;
    _unreadJumpDone = true;
    _capturedNearBottom = false;
    _capturedAnchorId = null;
    _revealFirstUnread(id);
  }

  void _openPinnedFromMenu() {
    final pinned = _pinnedVisibleMessages();
    if (pinned.isEmpty) {
      _toast('暂无置顶消息，长按任意消息可置顶');
      return;
    }
    final id = chatRowId(pinned.first);
    setState(() => _pinnedExpanded = true);
    if (id.isNotEmpty) _revealMessageById(id);
  }

  void _openSyncCenter() {
    _focus.unfocus();
    if (_showPlusPanel) setState(() => _showPlusPanel = false);
    // 整家同步统一收口到同步中心，聊天页不再直接触发 syncAll。
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => HealthCenterPage(state: _state),
      ),
    );
  }

  void _onMoreSelected(String value) {
    switch (value) {
      case 'pinned':
        _openPinnedFromMenu();
        break;
      case 'unread':
        _jumpToFirstUnreadFromMenu();
        break;
      case 'summarize':
        unawaited(_openUnreadSummary());
        break;
      case 'info':
        unawaited(_openChatInfo());
        break;
      case 'refresh':
        unawaited(_manualRefresh());
        break;
      case 'sync_center':
        _openSyncCenter();
        break;
    }
  }

  List<PopupMenuEntry<String>> _buildMoreMenuItems({
    required bool hasPinned,
    required bool hasUnreadJump,
    required bool hasUnreadSummary,
  }) {
    return <PopupMenuEntry<String>>[
      if (hasPinned)
        const PopupMenuItem<String>(
          key: Key('family_chat_more_pinned'),
          value: 'pinned',
          child: _MoreMenuRow(
            icon: Icons.push_pin_outlined,
            label: '置顶消息',
          ),
        )
      else
        const PopupMenuItem<String>(
          key: Key('family_chat_more_pinned_empty'),
          enabled: false,
          child: _MoreMenuRow(
            icon: Icons.push_pin_outlined,
            label: '暂无置顶 · 长按消息可置顶',
            muted: true,
          ),
        ),
      if (hasUnreadJump)
        const PopupMenuItem<String>(
          key: Key('family_chat_more_unread'),
          value: 'unread',
          child: _MoreMenuRow(
            icon: Icons.mark_chat_unread_outlined,
            label: '跳至首条未读',
          ),
        ),
      if (hasUnreadSummary)
        const PopupMenuItem<String>(
          key: Key('family_chat_summarize'),
          value: 'summarize',
          child: _MoreMenuRow(
            icon: Icons.auto_awesome_outlined,
            label: '摘要未读',
          ),
        ),
      const PopupMenuDivider(),
      const PopupMenuItem<String>(
        key: Key('family_chat_more_info'),
        value: 'info',
        child: _MoreMenuRow(icon: Icons.info_outline, label: '聊天信息'),
      ),
      const PopupMenuItem<String>(
        key: Key('family_chat_more_refresh'),
        value: 'refresh',
        child: _MoreMenuRow(icon: Icons.refresh, label: '刷新消息'),
      ),
      const PopupMenuItem<String>(
        key: Key('family_chat_more_sync_center'),
        value: 'sync_center',
        child: _MoreMenuRow(icon: Icons.sync, label: '同步中心'),
      ),
    ];
  }

  // ---------- 消息操作 ----------

  Future<void> _retry(String id) async {
    _capturedNearBottom = true;
    try {
      await _state.retryFamilyMessage(id);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('重试失败：$e')));
    }
  }

  Future<void> _deleteLocal(String id) async {
    try {
      await _state.deleteLocalFamilyMessage(id);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('删除失败：$e')));
    }
  }

  /// 待发图片的本机文件丢失后重新选图：新图暂存到私有目录并写回同一条队列
  /// 记录（同一消息 ID），然后立刻重发；不会产生第二条消息。
  Future<void> _rechooseMedia(String id) async {
    if (_sendingImage) return;
    final XFile? file;
    try {
      file = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1080,
        maxHeight: 1080,
        imageQuality: 72,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('无法打开相册：$e')));
      }
      return;
    }
    if (file == null || !mounted) return;
    setState(() => _sendingImage = true);
    try {
      final staged = await FamilyChatMediaStore.stage(
        sourcePath: file.path,
        fileNameHint: file.name,
        mime: file.mimeType,
        instanceId: _state.chatInstanceId,
        memberId: _state.chatMemberId,
      );
      await _state.replaceLocalChatMedia(
        id,
        localMediaPath: staged.localPath,
        attachmentId: staged.attachmentId,
        mediaMime: staged.mime,
        mediaWidth: staged.width,
        mediaHeight: staged.height,
      );
      await _state.retryFamilyMessage(id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('重新选图失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _sendingImage = false);
    }
  }

  Future<void> _togglePin(String id) async {
    Map<String, dynamic>? row;
    for (final m in _state.messages) {
      if (m['id']?.toString() == id) {
        row = m;
        break;
      }
    }
    if (row == null) return;
    try {
      await _state.togglePinMessage(row);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('置顶操作失败：$e')));
    }
  }

  Future<void> _deleteMessage(String id) async {
    try {
      // 删除失败由 AppState/outbox 回滚；这里只处理自身异常。
      await _state.deleteItem('messages', id);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('删除失败：$e')));
    }
  }

  Future<void> _showMessageActions(
    Map<String, dynamic> m,
    bool isMine,
    bool pinned,
  ) async {
    final id = chatRowId(m);
    if (id.isEmpty) return;
    final canDelete = isMine ||
        _state.currentMember?['role']?.toString() == 'admin';
    final linked = _linkedFor(m);
    final action = await showChatMessageActionSheet(
      context,
      isMine: isMine,
      isPinned: pinned,
      canDelete: canDelete,
      hasLinked: linked != null,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case ChatMessageAction.pin:
      case ChatMessageAction.unpin:
        await _togglePin(id);
        break;
      case ChatMessageAction.quote:
        _startReply(m);
        break;
      case ChatMessageAction.copy:
        unawaited(Clipboard.setData(
          ClipboardData(text: m['content']?.toString() ?? ''),
        ));
        break;
      case ChatMessageAction.delete:
        await _deleteMessage(id);
        break;
      case ChatMessageAction.convertHandoff:
        await _convertMessage(m, ChatConvertTargets.handoff);
        break;
      case ChatMessageAction.convertTodo:
        await _convertMessage(m, ChatConvertTargets.todo);
        break;
      case ChatMessageAction.convertShopping:
        await _convertMessage(m, ChatConvertTargets.shopping);
        break;
      case ChatMessageAction.convertLedger:
        await _convertMessage(m, ChatConvertTargets.ledger);
        break;
    }
  }

  void _startReply(Map<String, dynamic> m) {
    final id = chatRowId(m);
    if (id.isEmpty || m['_local_pending'] == true) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('这条消息暂不可引用')));
      return;
    }
    setState(() {
      _replyDraft = ChatReplyDraft(
        messageId: id,
        authorName: _authorName(m),
        preview: _summaryText(m),
      );
      _showPlusPanel = false;
    });
    _focus.requestFocus();
  }

  void _toast(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// 归一化关联目标类型（服务端 convert target 与消息行 linked_entity_type 两套命名）。
  static String _normTarget(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'handoff':
      case 'task_handoff':
      case 'handoffs':
        return ChatConvertTargets.handoff;
      case 'todo':
      case 'todos':
      case 'todo_item':
        return ChatConvertTargets.todo;
      case 'shopping':
      case 'shopping_item':
      case 'shopping_items':
      case 'shopping_list':
        return ChatConvertTargets.shopping;
      case 'ledger':
      case 'transaction':
      case 'transactions':
      case 'ledger_entry':
        return ChatConvertTargets.ledger;
      default:
        return (raw ?? '').trim().toLowerCase();
    }
  }

  /// 消息当前关联状态：SSE/转换后的乐观覆盖优先，其次服务端随行返回的字段。
  Map<String, dynamic>? _linkedFor(Map<String, dynamic> m) {
    final id = chatRowId(m);
    final ov = _linkedOverrides[id];
    final type = (ov?['linked_entity_type'] ?? m['linked_entity_type'])
            ?.toString()
            .trim() ??
        '';
    final entityId = (ov?['linked_entity_id'] ?? m['linked_entity_id'])
            ?.toString()
            .trim() ??
        '';
    final status = (ov?['linked_status'] ?? m['linked_status'])
            ?.toString()
            .trim() ??
        '';
    if (type.isEmpty && entityId.isEmpty && status.isEmpty) return null;
    if (type == 'none' && entityId.isEmpty) return null;
    return <String, dynamic>{
      'linked_entity_type': type,
      'linked_entity_id': entityId,
      'linked_status': status,
    };
  }

  Future<void> _convertMessage(Map<String, dynamic> m, String target) async {
    final id = chatRowId(m);
    if (id.isEmpty) return;
    if (m['_local_pending'] == true) {
      _toast('消息尚未发送成功，暂不能转换');
      return;
    }
    final svc = _c4;
    if (svc == null) {
      _toast('未连接服务器，无法转换');
      return;
    }
    if (_convertBusyId != null) return;
    final linked = _linkedFor(m);
    if (linked != null && _normTarget(linked['linked_entity_type'] as String?) == _normTarget(target)) {
      // 同目标重复转换：按 source_id 本地去重，不再打服务端。
      _toast('该消息已关联${chatConvertTargetLabel(target)}，无需重复转换');
      return;
    }
    final label = chatConvertTargetLabel(target);
    final req = await showChatConvertSheet(
      context,
      target: target,
      members: _state.familyMembers,
      selfMemberId: _myMemberId.isEmpty ? null : _myMemberId,
      defaultTitle: chatQuotePreview(_summaryText(m), maxChars: 80),
    );
    if (!mounted || req == null) return;
    setState(() => _convertBusyId = id);
    try {
      final res = await svc.convert(
        id,
        req.target,
        assigneeId: req.assigneeId,
        title: req.title,
        dueDate: req.dueDate,
        note: req.note,
        amount: req.amount,
        type: req.type,
        category: req.category,
        qty: req.qty,
      );
      if (!mounted) return;
      setState(() {
        _linkedOverrides[id] = <String, dynamic>{
          'linked_entity_type':
              res.linkedEntityType.isEmpty ? req.target : res.linkedEntityType,
          'linked_entity_id': res.linkedEntityId ?? '',
          'linked_status': res.linkedStatus ?? '',
        };
      });
      if (res.idempotent || !res.created) {
        _toast('该消息已关联$label（无需重复转换）');
      } else {
        _toast('已转为$label');
      }
      // 拉一次最新消息（服务端会随行返回 linked_* 字段与 reply_to 预览）。
      unawaited(_refreshFromEvent(fromOthers: true, pullMessages: true));
    } on ApiException catch (e) {
      if (!mounted) return;
      final msg = e.message.trim();
      _toast(msg.isNotEmpty ? msg : '转换失败（${e.statusCode}）');
    } catch (e) {
      if (!mounted) return;
      _toast('转换失败：$e');
    } finally {
      if (mounted) setState(() => _convertBusyId = null);
    }
  }

  void _previewImage(String url, {String? localPath}) {
    final hasLocal = localPath != null &&
        localPath.isNotEmpty &&
        File(localPath).existsSync();
    Widget broken(BuildContext c, Object e, StackTrace? st) => const Padding(
          padding: EdgeInsets.all(24),
          child: Icon(Icons.broken_image_outlined, size: 48),
        );
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(12),
        child: InteractiveViewer(
          child: hasLocal
              ? Image.file(
                  File(localPath),
                  fit: BoxFit.contain,
                  errorBuilder: broken,
                )
              : Image.network(
                  _state.client.fullUrl(url),
                  headers: _state.client.authHeaders,
                  fit: BoxFit.contain,
                  errorBuilder: broken,
                ),
        ),
      ),
    );
  }

  void _jumpToMessage(String id) {
    final ctx = _msgKeys[id]?.currentContext;
    if (ctx == null) return;
    unawaited(Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 200),
      alignment: 0.15,
    ));
  }

  // ---------- 文案工具 ----------

  String _authorName(Map<String, dynamic> m) {
    final name = m['author_name']?.toString();
    if (name != null && name.isNotEmpty) return name;
    final owner = m['owner_id']?.toString();
    for (final member in _state.familyMembers) {
      if (member['id']?.toString() == owner) {
        final n = (member['name'] ?? '').toString();
        if (n.isNotEmpty) return n;
      }
    }
    return '家人';
  }

  String _summaryText(Map<String, dynamic> m) {
    final content = (m['content'] ?? '').toString().trim();
    final image = '${m['image_url']?.toString() ?? ''}'
        '${m['_local_media_path']?.toString() ?? ''}';
    if (image.isNotEmpty) {
      if (content.isEmpty || content == '[图片]') return '照片';
      return '照片 · $content';
    }
    if (content.isEmpty) return '（空消息）';
    return content.replaceAll('\n', ' ');
  }

  String _dayLabel(DateTime? dt) {
    if (dt == null) return '';
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(dt.year, dt.month, dt.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '昨天';
    if (dt.year == now.year) return '${dt.month}月${dt.day}日';
    return '${dt.year}年${dt.month}月${dt.day}日';
  }

  String _shortError(String raw) {
    var s = raw.trim();
    if (s.startsWith('HTTP ')) {
      final idx = s.indexOf(':');
      if (idx > 0 && idx < 12) s = s.substring(idx + 1).trim();
    }
    if (s.length > 48) s = '${s.substring(0, 48)}…';
    return s;
  }

  Widget _buildMentionText(BuildContext context, String text, TextStyle style) {
    final cs = Theme.of(context).colorScheme;
    final pattern = RegExp(r'(@[^\s@，。！？,!?]{1,16})');
    final spans = <InlineSpan>[];
    var last = 0;
    for (final m in pattern.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      spans.add(TextSpan(
        text: m.group(1),
        style: TextStyle(color: cs.primary, fontWeight: FontWeight.bold),
      ));
      last = m.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last)));
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      softWrap: true,
    );
  }

  GlobalKey _keyFor(String id) => _msgKeys.putIfAbsent(id, () => GlobalKey());

  Widget _avatar(String name, {String? avatarUrl}) {
    return MemberAvatar(
      name: name,
      avatarUrl: avatarUrl,
      state: _state,
      radius: 16,
    );
  }

  // ---------- 构建 ----------

  @override
  Widget build(BuildContext context) {
    final pinned = _state.pinnedMessages;
    final unread = _unreadShown;
    final status = _connectionStatus();
    return Scaffold(
      appBar: AppBar(
        title: InkWell(
          key: const Key('family_chat_info_entry'),
          borderRadius: BorderRadius.circular(8),
          onTap: () => unawaited(_openChatInfo()),
          child: const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child:Text('家庭聊天',maxLines:1,overflow:TextOverflow.ellipsis)),
                SizedBox(width: 2),
                Icon(Icons.chevron_right, size: 20),
              ],
            ),
          ),
        ),
        actions: [
          if (status.live)
            const ChatLiveStatusPill()
          else if (_events != null)
            const SizedBox(width: 4),
          IconButton(
            key: const Key('family_chat_search'),
            icon: const Icon(Icons.search),
            tooltip: '搜索聊天记录',
            onPressed: () => unawaited(_openSearch()),
          ),
          if(MediaQuery.sizeOf(context).width>=345&&MediaQuery.textScalerOf(context).scale(12)<=13)
            IconButton(tooltip:'会话信息与成员',icon:const Icon(Icons.group_outlined),onPressed:()=>unawaited(_openChatInfo())),
          PopupMenuButton<String>(
            key: const Key('family_chat_more'),
            tooltip: '更多',
            icon: const Icon(Icons.more_vert),
            onSelected: _onMoreSelected,
            itemBuilder: (ctx) => _buildMoreMenuItems(
              hasPinned: pinned.isNotEmpty,
              hasUnreadJump: unread > 0 && _firstUnreadMessageId() != null,
              hasUnreadSummary: unread > 0,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          ChatConnectionStatusStrip(status: status),
          if (pinned.isNotEmpty) _buildPinnedBar(context, pinned),
          if (unread > 0) _buildUnreadBanner(context, unread),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () => _focus.unfocus(),
              child: _buildList(context),
            ),
          ),
          if (_replyDraft != null)
            ChatReplyBar(
              draft: _replyDraft!,
              onCancel: () => setState(() => _replyDraft = null),
            ),
          if (_showPlusPanel) _buildPlusPanel(context),
          _buildInputBar(context),
        ],
      ),
    );
  }

  Widget _buildUnreadBanner(BuildContext context, int count) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.tertiaryContainer.withValues(alpha: 0.6),
      child: InkWell(
        key: const Key('family_chat_unread_banner'),
        onTap: _jumpAndMarkRead,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              Icon(
                Icons.mark_chat_unread_outlined,
                size: 15,
                color: cs.onTertiaryContainer,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '未读 $count 条',
                  key: const Key('family_chat_unread_banner_text'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onTertiaryContainer,
                  ),
                ),
              ),
              Text(
                '滚到底部后标为已读',
                style: TextStyle(
                  fontSize: 11,
                  color: cs.onTertiaryContainer.withValues(alpha: 0.8),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final msgs = _state.messages;
    if (msgs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.forum_outlined, size: 40, color: cs.outline),
              const SizedBox(height: 8),
              Text(
                '还没有消息',
                style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Text(
                '发一条消息，让家人看到',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    }
    final ids = msgs.map((m) => m['id']?.toString() ?? '').toSet();
    _msgKeys.removeWhere((k, _) => !ids.contains(k));
    final unread = _unreadShown;
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        _handleUserScroll(n);
        return false;
      },
      child: Stack(
        children: [
          ListView.builder(
            key: _viewportKey,
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
            itemCount: msgs.length,
            itemBuilder: (context, i) => _buildMessageItem(context, msgs, i),
          ),
          if (unread > 0)
            Positioned(
              right: 12,
              bottom: 12,
              child: ChatUnreadBadge(
                count: unread,
                onTap: _jumpAndMarkRead,
              ),
            )
          else if (!_atBottom)
            Positioned(
              right: 12,
              bottom: 12,
              child: Material(
                elevation: 2,
                color: cs.surface,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: _jumpAndMarkRead,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(Icons.keyboard_arrow_down,
                        color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildQuoteBlock(
    BuildContext context,
    ChatQuotedInfo info,
    bool isMine,
  ) {
    final cs = Theme.of(context).colorScheme;
    final baseColor = isMine ? cs.onPrimaryContainer : cs.onSurfaceVariant;
    final quoteId = info.id ?? '';
    final available = !info.unavailable && quoteId.isNotEmpty;
    final text = info.unavailable
        ? '原消息不可用'
        : '${info.authorName.isEmpty ? '家人' : info.authorName}：'
            '${chatQuotePreview(info.content)}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: InkWell(
        key: Key('family_chat_quote_$quoteId'),
        onTap: available ? () => _jumpToMessage(quoteId) : null,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.fromLTRB(7, 4, 8, 4),
          decoration: BoxDecoration(
            color: baseColor.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
            border: Border(
              left: BorderSide(
                color: baseColor.withValues(alpha: info.unavailable ? 0.35 : 0.6),
                width: 2.5,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (info.unavailable)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Icon(
                    Icons.link_off,
                    size: 12,
                    color: baseColor.withValues(alpha: 0.8),
                  ),
                ),
              Flexible(
                child: Text(
                  text,
                  key: Key('family_chat_quote_text_$quoteId'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.25,
                    color: baseColor.withValues(alpha: info.unavailable ? 0.72 : 0.9),
                    fontStyle:
                        info.unavailable ? FontStyle.italic : FontStyle.normal,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _onLinkedBarTap(Map<String, dynamic> linked) async {
    final type = linked['linked_entity_type']?.toString();
    final id = (linked['linked_entity_id'] ?? '').toString().trim();
    if (type == 'pickup_card' && id.isNotEmpty) {
      // 家庭代取：点状态条直达同一张代取卡详情（凭引用进入，不解析消息正文）。
      if (!mounted) return;
      await showPickupCardDetailSheet(context, state: _state, cardId: id);
      return;
    }
    final typeLabel =
        chatLinkedTypeLabel(type) ?? '关联事项';
    final statusLabel =
        chatLinkedStatusLabel(linked['linked_status']?.toString(), linkedType: type);
    _toast('已关联$typeLabel · $statusLabel');
  }

  Widget _buildPinnedBar(
    BuildContext context,
    List<Map<String, dynamic>> pinned,
  ) {
    final cs = Theme.of(context).colorScheme;
    final sorted = [...pinned]..sort((a, b) {
        final ta =
            parseServerTime(a['pinned_at'])?.millisecondsSinceEpoch ?? 0;
        final tb =
            parseServerTime(b['pinned_at'])?.millisecondsSinceEpoch ?? 0;
        return tb.compareTo(ta);
      });
    final first = sorted.first;
    return Material(
      color: cs.primaryContainer.withValues(alpha: 0.45),
      child: InkWell(
        onTap: () => setState(() => _pinnedExpanded = !_pinnedExpanded),
        child: Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.push_pin, size: 16, color: cs.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '置顶 · ${_authorName(first)}：${_summaryText(first)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: cs.onSurface),
                    ),
                  ),
                  Icon(
                    _pinnedExpanded ? Icons.expand_less : Icons.expand_more,
                    size: 20,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ),
              if (_pinnedExpanded)
                Padding(
                  padding: const EdgeInsets.only(top: 4, left: 22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final m in sorted.take(5))
                        InkWell(
                          onTap: () {
                            final id = m['id']?.toString() ?? '';
                            if (id.isNotEmpty) _jumpToMessage(id);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Text(
                              '${_authorName(m)}：${_summaryText(m)}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessageItem(
    BuildContext context,
    List<Map<String, dynamic>> msgs,
    int index,
  ) {
    final cs = Theme.of(context).colorScheme;
    final m = msgs[index];
    final id = m['id']?.toString() ?? '';
    final prev = index > 0 ? msgs[index - 1] : null;
    final created = parseServerTime(m['created_at']);
    final prevCreated = prev == null ? null : parseServerTime(prev['created_at']);
    final localCreated = created?.toLocal();
    final prevLocal = prevCreated?.toLocal();
    final showDay = localCreated != null &&
        (prevLocal == null ||
            prevLocal.year != localCreated.year ||
            prevLocal.month != localCreated.month ||
            prevLocal.day != localCreated.day);
    final isLocal = m['_local_pending'] == true;
    final myId = _state.currentMember?['id']?.toString();
    final ownerId = m['owner_id']?.toString();
    final isMine =
        isLocal || (myId != null && ownerId == myId) || (myId == null && ownerId == null);
    final sameGroup = !showDay &&
        prev != null &&
        prev['owner_id']?.toString() == ownerId &&
        prev['_local_pending'] != true &&
        prevCreated != null &&
        created != null &&
        created.difference(prevCreated).inMinutes.abs() < 5;
    final resolvedAuthor = resolveMemberDisplay(
      _state,
      memberId: ownerId,
      fallbackName: _authorName(m),
    );
    final authorName = resolvedAuthor.name;
    final authorAvatarUrl = resolvedAuthor.avatarUrl;
    final content = m['content']?.toString() ?? '';
    final imageUrl = m['image_url']?.toString() ?? '';
    final localMediaPath = m['_local_media_path']?.toString() ?? '';
    final mediaWidth = (m['_local_media_width'] as num?)?.toInt();
    final mediaHeight = (m['_local_media_height'] as num?)?.toInt();
    final hasLocalMedia = localMediaPath.isNotEmpty;
    final localFileMissing = hasLocalMedia &&
        imageUrl.isEmpty &&
        !File(localMediaPath).existsSync();
    final hasImage = imageUrl.isNotEmpty || hasLocalMedia;
    final pinned = m['is_pinned'] == 1;
    final status = m['_local_status']?.toString() ?? FamilyChatStatus.pending;
    final errorText = m['_local_error']?.toString();
    final mineColor = cs.onPrimaryContainer;
    final otherColor = cs.onSurface;
    // v1.9 C4：引用块 / @提及高亮 / 关联状态条。
    final quote = chatQuotedInfoFor(m, msgs);
    final mentionNames = chatMentionsOf(m);
    final mentionsMe = chatMessageMentionsMe(
      m,
      myMemberId: myId ?? '',
      myName: _myName,
    );
    final linked = _linkedFor(m);
    final converting = _convertBusyId == id;
    final showMentionBadge = mentionsMe || mentionNames.isNotEmpty;

    final highlighted = _highlightMessageId != null && _highlightMessageId == id;
    return Container(
      key: _keyFor(id),
      padding: EdgeInsets.only(top: showDay ? 8 : (sameGroup ? 4 : 12)),
      decoration: highlighted
          ? BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.primary, width: 1.6),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (highlighted)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
              child: Row(
                children: [
                  Icon(Icons.search_rounded, size: 14, color: cs.primary),
                  const SizedBox(width: 4),
                  Text(
                    '搜索定位 · 此处',
                    key: const ValueKey('family-chat-search-highlight'),
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: cs.primary),
                  ),
                ],
              ),
            ),
          if (showDay)
            Padding(
              padding: const EdgeInsets.only(bottom: 8, top: 4),
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _dayLabel(localCreated),
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          Row(
            mainAxisAlignment:
                isMine ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!isMine) ...[
                if (!sameGroup)
                  _avatar(authorName, avatarUrl: authorAvatarUrl)
                else
                  const SizedBox(width: 32),
                const SizedBox(width: 8),
              ],
              Flexible(
                child: Column(
                  crossAxisAlignment:
                      isMine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                  children: [
                    if (!isMine && !sameGroup)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 3, left: 2),
                        child: Text(
                          authorName,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onLongPress: isLocal
                          ? null
                          : () => _showMessageActions(m, isMine, pinned),
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                        ),
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                        decoration: BoxDecoration(
                          color: isMine
                              ? cs.primaryContainer
                              : (mentionsMe
                                  ? cs.primaryContainer.withValues(alpha: 0.55)
                                  : cs.surfaceContainerHighest),
                          border: mentionsMe
                              ? Border.all(color: cs.primary, width: 1.3)
                              : null,
                          borderRadius: BorderRadius.only(
                            topLeft: const Radius.circular(16),
                            topRight: const Radius.circular(16),
                            bottomLeft: Radius.circular(isMine ? 16 : 4),
                            bottomRight: Radius.circular(isMine ? 4 : 16),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (quote != null)
                              _buildQuoteBlock(context, quote, isMine),
                            if (hasImage)
                              Padding(
                                padding: EdgeInsets.only(
                                  bottom: (content.isNotEmpty &&
                                          content != '[图片]')
                                      ? 6
                                      : 0,
                                ),
                                child: hasLocalMedia
                                    ? _buildLocalImage(
                                        localMediaPath,
                                        imageUrl,
                                        mediaWidth,
                                        mediaHeight,
                                      )
                                    : _buildImage(imageUrl),
                              ),
                            if (content.isNotEmpty &&
                                !(hasImage && content == '[图片]'))
                              _buildMentionText(
                                context,
                                content,
                                TextStyle(
                                  fontSize: 15,
                                  height: 1.35,
                                  color: isMine ? mineColor : otherColor,
                                ),
                              ),
                            const SizedBox(height: 2),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (pinned)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 3),
                                    child: Icon(
                                      Icons.push_pin,
                                      size: 12,
                                      color: isMine ? mineColor : cs.primary,
                                    ),
                                  ),
                                if (showMentionBadge)
                                  Container(
                                    key: Key('family_chat_mention_badge_$id'),
                                    margin: const EdgeInsets.only(right: 4),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: (mentionsMe
                                              ? cs.primary
                                              : cs.onSurfaceVariant)
                                          .withValues(alpha: 0.15),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      mentionsMe ? '@我' : '@提及',
                                      style: TextStyle(
                                        fontSize: 9,
                                        height: 1.2,
                                        fontWeight: FontWeight.w600,
                                        color: mentionsMe
                                            ? cs.primary
                                            : cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                Text(
                                  formatMessageTime(m['created_at']),
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: (isMine ? mineColor : cs.onSurfaceVariant)
                                        .withValues(alpha: 0.75),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (linked != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: ChatLinkedStatusBar(
                          messageId: id,
                          linkedEntityType:
                              linked['linked_entity_type']?.toString(),
                          linkedEntityId:
                              linked['linked_entity_id']?.toString(),
                          status: linked['linked_status']?.toString(),
                          onTap: () => _onLinkedBarTap(linked),
                        ),
                      ),
                    if (converting)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Row(
                          key: Key('family_chat_convert_loading_$id'),
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '正在转换…',
                              style: TextStyle(
                                fontSize: 11,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (isLocal)
                      _buildLocalStatus(
                        m,
                        status,
                        errorText,
                        id,
                        missingMedia: localFileMissing,
                      ),
                  ],
                ),
              ),
              if (isMine) ...[
                const SizedBox(width: 8),
                if (!sameGroup)
                  _avatar(authorName, avatarUrl: authorAvatarUrl)
                else
                  const SizedBox(width: 32),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildImage(String url) {
    final full = _state.client.fullUrl(url);
    return GestureDetector(
      onTap: () => _previewImage(url),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.network(
          full,
          headers: _state.client.authHeaders,
          width: 200,
          // v2.1 P1-B §8 D：聊天气泡图固定宽 200，按显示宽度解码（点开大图仍用原图）。
          cacheWidth: (200 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
          fit: BoxFit.cover,
          loadingBuilder: (c, child, progress) {
            if (progress == null) return child;
            return Container(
              width: 200,
              height: 140,
              color: Colors.black12,
              child: const Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          },
          errorBuilder: (c, e, st) => Container(
            width: 200,
            height: 120,
            color: Colors.black12,
            child: const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.broken_image_outlined),
                  SizedBox(height: 4),
                  Text('图片加载失败', style: TextStyle(fontSize: 11)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// v1.7 C3：图片气泡优先展示本机持久引用（上传前/上传中/失败都可见）。
  /// 已知宽高时按比例占位；本地文件已丢失但已有远端地址则回退网络图，
  /// 两者都没有时显示「本地图片已丢失」占位并由状态行提供重新选图/删除。
  Widget _buildLocalImage(
    String path,
    String remoteUrl,
    int? width,
    int? height,
  ) {
    final hasSize = width != null && height != null && width > 0 && height > 0;
    final ratio = hasSize ? width / height : 4 / 3;
    final boxHeight = (200 / ratio).clamp(120.0, 280.0);
    final exists = File(path).existsSync();
    if (!exists) {
      if (remoteUrl.isNotEmpty) return _buildImage(remoteUrl);
      return Container(
        key: const ValueKey('family-chat-local-image-missing'),
        width: 200,
        height: 120,
        decoration: BoxDecoration(
          color: Colors.black12,
          borderRadius: BorderRadius.circular(10),
        ),
        child: const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.broken_image_outlined),
              SizedBox(height: 4),
              Text('本地图片已丢失', style: TextStyle(fontSize: 11)),
            ],
          ),
        ),
      );
    }
    Widget broken(BuildContext c, Object e, StackTrace? st) {
      if (remoteUrl.isNotEmpty) return _buildImage(remoteUrl);
      return Container(
        width: 200,
        height: boxHeight,
        color: Colors.black12,
        child: const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.broken_image_outlined),
              SizedBox(height: 4),
              Text('图片加载失败', style: TextStyle(fontSize: 11)),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: () => _previewImage(remoteUrl, localPath: path),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.file(
          File(path),
          width: 200,
          height: boxHeight,
          // v2.1 P1-B §8 D：本地图片气泡固定宽 200，按显示宽度解码。
          cacheWidth: (200 * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1080).toInt(),
          fit: BoxFit.cover,
          gaplessPlayback: true,
          frameBuilder: (c, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) return child;
            return Container(
              width: 200,
              height: boxHeight,
              color: Colors.black12,
              child: const Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          },
          errorBuilder: broken,
        ),
      ),
    );
  }

  Widget _buildLocalStatus(
    Map<String, dynamic> m,
    String status,
    String? error,
    String id, {
    bool missingMedia = false,
  }
  ) {
    final cs = Theme.of(context).colorScheme;
    final failed = status == FamilyChatStatus.failed;
    final unknown = status == FamilyChatStatus.unknown;
    final uploading = status == FamilyChatStatus.uploading;
    final pending = status == FamilyChatStatus.pending;
    final isImage = (m['_local_media_path']?.toString() ?? '').isNotEmpty ||
        (m['image_url']?.toString() ?? '').isNotEmpty;
    final uploaded = (m['image_url']?.toString() ?? '').isNotEmpty;
    // 图片气泡的状态文案：待发=等待网络；上传阶段=上传中…；已上传只差提交=发送中…。
    // v1.9 O3：文字消息在待发/发送中也明确显示「发送中…」，失败显示「发送失败」+ 点此重试。
    String label;
    if (missingMedia) {
      label = '发送失败';
    } else if (isImage && pending) {
      label = '等待网络';
    } else if (isImage && uploading) {
      label = uploaded ? '发送中…' : '上传中…';
    } else if (pending || uploading) {
      label = '发送中…';
    } else if (failed) {
      label = '发送失败';
    } else {
      label = FamilyChatStatus.label(status);
    }
    final color = failed
        ? cs.error
        : (unknown ? cs.tertiary : cs.onSurfaceVariant);
    final buttonStyle = TextButton.styleFrom(
      minimumSize: const Size(0, 26),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    );
    return Padding(
      key: ValueKey('family-chat-msg-status-$id'),
      padding: const EdgeInsets.only(top: 3, left: 2, right: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (uploading) ...[
                const SizedBox(
                  width: 10,
                  height: 10,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                const SizedBox(width: 4),
              ],
              if (failed)
                Padding(
                  padding: const EdgeInsets.only(right: 3),
                  child: Icon(Icons.error_outline, size: 13, color: color),
                ),
              Text(
                label,
                style: TextStyle(fontSize: 11, color: color),
              ),
              if (missingMedia)
                TextButton(
                  onPressed: () => _rechooseMedia(id),
                  style: buttonStyle,
                  child: const Text('重新选图', style: TextStyle(fontSize: 12)),
                )
              else if (!uploading)
                TextButton(
                  key: ValueKey('family-chat-msg-retry-$id'),
                  onPressed: () => _retry(id),
                  style: buttonStyle,
                  child: Text(
                    failed || unknown ? '点此重试' : '立即发送',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              TextButton(
                onPressed: () => _deleteLocal(id),
                style: buttonStyle,
                child: const Text('删除本地', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          if ((failed || unknown || missingMedia) &&
              error != null &&
              error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                _shortError(error),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: cs.error.withValues(alpha: 0.85),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPlusPanel(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget action(IconData icon, String label, VoidCallback onTap) {
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Text(label, style: const TextStyle(fontSize: 12)),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
        ),
      ),
      child: Row(
        children: [
          action(Icons.photo_camera_outlined, '拍照', () {
            setState(() => _showPlusPanel = false);
            unawaited(_pickAndSendPhoto(ImageSource.camera));
          }),
          action(Icons.photo_library_outlined, '相册', () {
            setState(() => _showPlusPanel = false);
            unawaited(_pickAndSendPhoto(ImageSource.gallery));
          }),
          action(Icons.alternate_email, '@ 提及', () {
            setState(() => _showPlusPanel = false);
            unawaited(_pickMentionMember());
          }),
        ],
      ),
    );
  }

  Widget _buildInputBar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canSend = _ctrl.text.trim().isNotEmpty;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
        decoration: BoxDecoration(
          color: cs.surface,
          border: Border(
            top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            IconButton(
              icon: Icon(
                _showPlusPanel ? Icons.close : Icons.add_circle_outline,
              ),
              tooltip: '更多发送方式',
              onPressed: () => setState(() => _showPlusPanel = !_showPlusPanel),
            ),
            Expanded(
              child: Container(
                constraints: const BoxConstraints(minHeight: 42),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: TextField(
                  controller: _ctrl,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.newline,
                  keyboardType: TextInputType.multiline,
                  onChanged: _onInputChanged,
                  style: const TextStyle(fontSize: 15),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: '发消息…',
                    border: InputBorder.none,
                    contentPadding: EdgeInsets.symmetric(vertical: 10),
                  ),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.alternate_email),
              tooltip: '提及成员',
              onPressed: _pickMentionMember,
            ),
            if (_sendingImage)
              const Padding(
                padding: EdgeInsets.all(10),
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else
              IconButton.filled(
                onPressed: canSend ? () => unawaited(_sendText()) : null,
                icon: const Icon(Icons.arrow_upward, size: 20),
                tooltip: '发送',
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                padding: const EdgeInsets.all(8),
              ),
          ],
        ),
      ),
    );
  }
}

/// v1.7 C3：图片发送前的预览确认层。
///
/// 返回 `null` 表示取消（不产生待发）；返回说明文字（可为空串）表示确认发送。
/// 预览展示的是已复制到私有媒体目录的暂存文件；说明文字可编辑，确认后才入队。
Future<String?> showFamilyChatMediaPreview({
  required BuildContext context,
  required FamilyChatStagedMedia staged,
  String initialCaption = '',
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => FamilyChatMediaPreviewSheet(
      staged: staged,
      initialCaption: initialCaption,
    ),
  );
}

/// 预览确认层内容：图片 + 可选说明输入框 + 取消/发送。
/// 取消时 `Navigator.pop()` 返回 null；发送时返回说明文字（trim 后）。
class FamilyChatMediaPreviewSheet extends StatefulWidget {
  final FamilyChatStagedMedia staged;
  final String initialCaption;

  const FamilyChatMediaPreviewSheet({
    super.key,
    required this.staged,
    this.initialCaption = '',
  });

  @override
  State<FamilyChatMediaPreviewSheet> createState() =>
      _FamilyChatMediaPreviewSheetState();
}

class _FamilyChatMediaPreviewSheetState
    extends State<FamilyChatMediaPreviewSheet> {
  late final TextEditingController _caption =
      TextEditingController(text: widget.initialCaption);

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final media = widget.staged;
    final ratio = media.aspectRatio ?? (4 / 3);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          4,
          16,
          12 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.image_outlined, size: 20),
                  const SizedBox(width: 6),
                  Text(
                    '发送图片前确认',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: AspectRatio(
                    aspectRatio: ratio,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.file(
                        File(media.localPath),
                        key: const ValueKey('family-chat-media-preview-image'),
                        fit: BoxFit.contain,
                        frameBuilder: (c, child, frame, wasSync) {
                          if (wasSync || frame != null) return child;
                          return Container(
                            color: Colors.black12,
                            child: const Center(
                              child: SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            ),
                          );
                        },
                        errorBuilder: (c, e, st) => Container(
                          color: Colors.black12,
                          alignment: Alignment.center,
                          child: const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.broken_image_outlined),
                              SizedBox(height: 4),
                              Text(
                                '图片预览加载失败',
                                style: TextStyle(fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('family-chat-media-caption'),
                controller: _caption,
                minLines: 1,
                maxLines: 3,
                textInputAction: TextInputAction.newline,
                keyboardType: TextInputType.multiline,
                style: const TextStyle(fontSize: 15),
                decoration: InputDecoration(
                  hintText: '给这张图片加个说明（可选）',
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('family-chat-media-cancel'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('family-chat-media-confirm'),
                      onPressed: () {
                        final text = _caption.text.trim();
                        Navigator.of(context).pop(text);
                      },
                      icon: const Icon(Icons.send, size: 16),
                      label: const Text('发送'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 更多菜单的一行：图标 + 文案（禁用态用于“暂无置顶”的提示项）。
class _MoreMenuRow extends StatelessWidget {
  const _MoreMenuRow({
    required this.icon,
    required this.label,
    this.muted = false,
  });

  final IconData icon;
  final String label;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: muted ? cs.onSurfaceVariant : cs.primary),
        const SizedBox(width: 10),
        Text(
          label,
          style: TextStyle(
            fontSize: 14,
            color: muted ? cs.onSurfaceVariant : cs.onSurface,
          ),
        ),
      ],
    );
  }
}
