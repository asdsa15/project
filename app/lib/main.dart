import 'dart:async';
import 'package:just_audio_background/just_audio_background.dart';
import 'services/local_playback.dart';
import 'services/leisure_store.dart';
import 'pages/leisure/music_player_page.dart';
import 'pages/leisure/music_search_page.dart';
import 'services/native_bridge.dart';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'pages/action_page.dart';
import 'pages/family_page.dart';
import 'pages/global_search_page.dart';
import 'pages/llm_admin_page.dart';
import 'pages/profile_page.dart';
import 'pages/reconcile_page.dart';
import 'pages/today_page.dart';
import 'pages/universal_scan_page.dart';
import 'services/app_state.dart';
import 'services/error_log_store.dart';
import 'services/events_service.dart';
import 'services/kitchen_feature_flag.dart';
import 'services/local_db.dart';
import 'services/shared_text_inbox_watcher.dart';
import 'services/sync_toggles.dart';
import 'services/widget_service.dart';
import 'theme/app_theme.dart';
import 'theme/template_style.dart';
import 'utils/home_template_prefs.dart';
import 'theme/tokens.dart';
import 'widgets/app_drawer.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // §13.2：保留原有 Flutter 框架错误处理器，同时把未处理异常去重落盘（仅脱敏摘要）。
  final previousFlutterOnError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    unawaited(
      ErrorLogStore.instance.capture(
        details.exception,
        details.stack,
        source: 'flutter',
      ),
    );
    if (previousFlutterOnError != null) {
      previousFlutterOnError(details);
    } else {
      FlutterError.presentError(details);
    }
  };
  // 平台/异步入口：保留原处理器；未处理错误同样入本机异常记录。
  final previousPlatformOnError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    unawaited(
      ErrorLogStore.instance.capture(error, stack, source: 'platform'),
    );
    if (previousPlatformOnError != null) {
      return previousPlatformOnError(error, stack);
    }
    return false;
  };
  runZonedGuarded(
    () async {
      try {
        await JustAudioBackground.init(
          androidNotificationChannelId: 'com.lifeos.lifeos_app.music',
          androidNotificationChannelName: '本地音乐',
          androidNotificationIcon: 'mipmap/ic_launcher',
          androidNotificationOngoing: true,
        );
      } catch (error, stack) {
        unawaited(ErrorLogStore.instance.capture(error, stack, source: 'audio'));
      }
      runApp(const LifeOsApp());
    },
    (Object error, StackTrace stack) {
      unawaited(
        ErrorLogStore.instance.capture(error, stack, source: 'async'),
      );
    },
  );
}

class LifeOsApp extends StatefulWidget {
  const LifeOsApp({super.key});

  @override
  State<LifeOsApp> createState() => _LifeOsAppState();
}

class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
  final AppState _state = AppState();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  bool _consumingMusicShare = false;
  String? _lastMusicShareText;
  DateTime? _lastMusicShareAt;
  late final SharedTextInboxWatcher _shareWatcher;
  int _index = 0;

  /// v1.8.1：桌面小组件「记一笔」深链 → 切到行动页记账 tab 并自动弹出记一笔弹窗。
  int _actionInitialTab = 0;
  String? _actionHighlightId;
  int _inboxOpenSignal = 0;
  int _ledgerOpenSignal = 0;

  /// v1.7 权限版本号轮询：前台每 5 分钟核对一次（AppState 内部自动跳过同步中/未登录）。
  Timer? _permPollTimer;

  /// v1.9 C4：App 级 SSE 实时事件（家庭聊天消息/交接状态/待核对刷新），只在这里持有与销毁。
  EventsService? _eventsService;
  StreamSubscription<LifeOsEvent>? _eventSub;
  String _eventsConfigKey = '';

  /// P0-D §6.1：合并近距离重复的 resume 唤醒（只保证 SSE 已重启，不重复整轮恢复动作）。
  DateTime? _lastResumeAt;

  /// v2.0（widget-drift）：桌面小组件点击流（记一笔 / 拍一拍）。
  StreamSubscription<WidgetLaunchAction>? _widgetActionSub;

  /// v2.0（widget-drift）：Drift 本地库增量镜像的节流状态。
  bool _localDbMirrorScheduled = false;
  String _localDbMirroredKey = '';

  /// §13.2：路由观察者（记录当前具名路由，异常记录带上页面位置）。
  final ErrorRouteObserver _routeObserver = ErrorRouteObserver();

  /// P0-C §5.1：冷启动阶段一次性处理标记（本地就绪 / 后台完成 / 小组件深链 / 本地库迁移）。
  bool _localPhaseHandled = false;
  bool _backgroundPhaseHandled = false;
  bool _widgetLaunchHandled = false;
  bool _localDbPrepared = false;

  @override
  void initState() {
    super.initState();
    // §13.2：启动时载入本机异常记录并检测上次是否未知退出（未干净退出则追加一条记录）。
    unawaited(ErrorLogStore.instance.load());
    unawaited(SessionExitTracker.recordStart());
    _shareWatcher = SharedTextInboxWatcher(
      consumeWithId: () => _state.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, _) => _showSharedSavedHint(id),
      // 身份门槛：未确认 / 切号确认窗口内 readyKey 为 null，不读取原生草稿（文本保留）；
      // 身份确认或切换到已确认分区后由 watcher 监听 AppState 自动补消费一次。
      readyKey: () => _state.shareReadyScopeKey,
      readiness: _state,
    )..attach();
    _state.addListener(_syncTemplateMember);
    _syncTemplateMember();
    _state.addListener(_syncEventsService);
    _state.addListener(_scheduleLocalDbMirror);
    _state.addListener(_onInitPhase);
    // v2.0（widget-drift）：注册小组件后台刷新回调（平台不支持时静默返回 false），并监听前台点击深链。
    unawaited(WidgetService.instance.registerBackgroundRefresh());
    _widgetActionSub =
        WidgetService.instance.launchActions.listen(_onWidgetLaunchAction);
    // P0-C §5.1：不再等待整条 init 完成——本地缓存就绪即可消费分享/小组件深链/推送快照，
    // 网络同步在后台继续（阶段进度由 _onInitPhase 监听）。
    unawaited(
      _state.init().catchError((Object e, StackTrace st) {
        debugPrint('AppState.init 失败：$e');
      }),
    );
    // 批次 0.8：启动时读取本地厨房显示开关（失败时内部回退默认开启，不阻塞启动）。
    KitchenFeatureFlag.instance.ensureLoaded();
    // v1.7：生命周期观察者（回到前台立即核对权限版本号；onResume 无论间隔都 check）。
    WidgetsBinding.instance.addObserver(this);
    _permPollTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      unawaited(_state.pollPermVersionsIfDue());
    });
  }

  /// P0-C §5.1：冷启动阶段监听。
  /// - 本地就绪（initLocalReady）：立即消费分享/小组件深链、推送小组件快照、开始本地库迁移；
  /// - 后台同步完成（initBackgroundDone）：再推一次快照并再检查一次迟到的分享事件。
  /// 每个阶段只处理一次；晚到的回包不会重复路由。
  void _onInitPhase() {
    if (!mounted) return;
    if (_state.initLocalReady && !_localPhaseHandled) {
      _localPhaseHandled = true;
      // 未确认身份时 watcher 会跳过（原生草稿保留），确认后由 readiness 自动补消费。
      _shareWatcher.consumeNow();
      unawaited(_consumeMusicShareAtRoot());
      _syncEventsService();
      // v2.0（widget-drift）：把 AppState 快照推给桌面小组件；冷启动点击深链只处理一次。
      unawaited(WidgetService.instance.syncFromState(_state));
      if (!_widgetLaunchHandled) {
        _widgetLaunchHandled = true;
        unawaited(_handleWidgetInitialLaunch());
      }
      if (!_localDbPrepared) {
        _localDbPrepared = true;
        unawaited(_prepareLocalDatabase());
      }
    }
    if (_state.initBackgroundDone && !_backgroundPhaseHandled) {
      _backgroundPhaseHandled = true;
      unawaited(WidgetService.instance.syncFromState(_state));
      // 后台同步期间新到的分享事件再消费一次（已消费过的不会重复入箱）。
      _shareWatcher.consumeNow();
      unawaited(_consumeMusicShareAtRoot());
      // 自动消费本机待入账支付通知（无需用户手动点右上角铃铛）。
      if (_state.isConfigured) {
        unawaited(_state.syncPendingPaymentNotifications());
      }
    }
  }

  /// v1.9 C4：按当前服务器配置启动/切换 App 级 SSE；未配置服务器时不连接。
  void _syncEventsService() {
    if (!mounted) return;
    final key = '${_state.serverUrl}\n${_state.apiKey}';
    if (key == _eventsConfigKey && _eventsService != null) {
      // 同配置但后台被暂停（stop）过：回到前台时重新启动长连接。
      final existing = _eventsService!;
      if (!existing.isStarted) existing.start();
      return;
    }
    _eventsConfigKey = key;
    final baseUrl = _state.serverUrl.trim();
    final apiKey = _state.apiKey.trim();
    if (baseUrl.isEmpty || apiKey.isEmpty) return;
    final previous = _eventsService;
    final previousSub = _eventSub;
    _eventSub = null;
    unawaited(previousSub?.cancel());
    final service = EventsService(baseUrl: baseUrl, apiKey: apiKey);
    _eventsService = service;
    _state.eventsService = service;
    _eventSub = service.events.listen(_onLifeOsEvent);
    service.start();
    previous?.dispose();
  }

  /// v1.9 C4：全局只需要处理 `reconcile_update`（轻量刷新待核对快照）；家庭聊天页
  /// 自己消费 `family_message` / `task_handoff`，这里不重复触发以免双倍请求。
  void _onLifeOsEvent(LifeOsEvent event) {
    if (event.type == 'reconcile_update') {
      unawaited(_state.refreshReconcileLight());
    }
  }

  /// 「分享到 LifeOS 音乐」统一在根部消费：无论当前停在哪个页面或冷启动，都能直接打开音乐搜索。
  Future<void> _consumeMusicShareAtRoot() async {
    if (!mounted || _consumingMusicShare || !_state.initLocalReady) return;
    _consumingMusicShare = true;
    try {
      await WidgetsBinding.instance.endOfFrame;
      final raw = await NativeBridge.consumeMusicShareText();
      final q = raw == null ? '' : extractSongQueryFromShare(raw);
      if (q.isEmpty || !mounted) return;
      final now = DateTime.now();
      if (_lastMusicShareText == q &&
          _lastMusicShareAt != null &&
          now.difference(_lastMusicShareAt!).inSeconds < 5) {
        return;
      }
      final nav = _navigatorKey.currentState;
      if (nav == null) return;
      _lastMusicShareText = q;
      _lastMusicShareAt = now;
      await nav.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => MusicSearchPage(state: _state, initialQuery: q),
        ),
      );
    } finally {
      _consumingMusicShare = false;
    }
  }

  /// v2.0（widget-drift）：冷启动读取小组件深链；等首帧挂载 Scaffold 后再路由/弹提示。
  Future<void> _handleWidgetInitialLaunch() async {
    final action = await WidgetService.instance.handleInitialLaunch();
    if (action == WidgetLaunchAction.none) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    _onWidgetLaunchAction(action);
  }

  /// v2.0（widget-drift）：小组件深链 → 记一笔（切到「行动记账」tab）/ 万能拍一拍。
  void _onWidgetLaunchAction(WidgetLaunchAction action) {
    if (!mounted) return;
    switch (action) {
      case WidgetLaunchAction.addTransaction:
        // v1.8.1：一步直达 —— ActionPage 切到记账 tab 并自动弹出「记一笔」弹窗。
        setState(() {
          _index = 1;
          _actionInitialTab = 1;
          _ledgerOpenSignal++;
        });
      case WidgetLaunchAction.universalScan:
        _openUniversalScan();
      case WidgetLaunchAction.openReconcile:
        _openReconcile();
      case WidgetLaunchAction.none:
        break;
    }
  }

  /// v2.0：小组件「待核对」角标点击 → 直达今日待核对页。
  void _openReconcile() {
    if (!mounted) return;
    _scaffoldKey.currentState?.closeDrawer();
    final navContext = _scaffoldKey.currentContext;
    if (navContext == null) return;
    Navigator.of(navContext).push(
      MaterialPageRoute<void>(
        builder: (_) => ReconcilePage(state: _state),
      ),
    );
  }

  /// v1.8：万能拍一拍（今日页胶囊 / 侧栏入口 / 小组件深链共用）。
  void _openUniversalScan() {
    if (!mounted) return;
    _scaffoldKey.currentState?.closeDrawer();
    final navContext = _scaffoldKey.currentContext;
    if (navContext == null) return;
    Navigator.of(navContext).push(
      MaterialPageRoute<void>(
        builder: (_) => UniversalScanPage(state: _state),
      ),
    );
  }

  /// v2.0：全局全文搜索页（今日页搜索胶囊 / 侧栏入口）。
  void _openGlobalSearch() {
    if (!mounted) return;
    _scaffoldKey.currentState?.closeDrawer();
    final navContext = _scaffoldKey.currentContext;
    if (navContext == null) return;
    Navigator.of(navContext).push(
      MaterialPageRoute<void>(
        builder: (_) => GlobalSearchPage(state: _state),
      ),
    );
  }

  /// v1.8：AI 模型与密钥管理面板（「我的 → AI 助手设置」里的管理员入口）。
  void _openLlmAdmin() {
    if (!mounted) return;
    final navContext = _scaffoldKey.currentContext;
    if (navContext == null) return;
    Navigator.of(navContext).push(
      MaterialPageRoute<void>(
        builder: (_) => LlmAdminPage(state: _state),
      ),
    );
  }

  /// v2.0（widget-drift）：首次启动把旧 SharedPreferences 缓存迁入 Drift 本地库。
  /// migrateFromLegacy 内部失败即回滚并写降级标记（旧缓存保留），这里只记日志。
  Future<void> _prepareLocalDatabase() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final result = await LocalDatabase.migrateFromLegacy(prefs);
      if (!result.ok) {
        debugPrint('[LocalDB] 迁移未完成，继续使用 SharedPreferences：${result.reason}');
      } else if (!result.skipped) {
        debugPrint('[LocalDB] 旧缓存已迁入本地库：${result.counts}');
      }
    } catch (e) {
      debugPrint('[LocalDB] 迁移异常（忽略，继续使用 SharedPreferences）：$e');
    }
  }

  /// v2.0（widget-drift）：仅在已配置服务器、完成过一次同步且关键列表/账号分区变化时，
  /// 节流 2 秒后镜像。
  void _scheduleLocalDbMirror() {
    if (!mounted || _localDbMirrorScheduled) return;
    if (!_state.isConfigured || _state.lastSyncTime == null) return;
    // 账号分区与数据变化计数一并纳入 key：切换账号或同长度内容变化也会触发镜像。
    final key = '${_state.accountScopeKey}|${_state.lastSyncTime}|'
        '${_state.dataChangeTick}|${_state.transactions.length}|'
        '${_state.messages.length}|${_state.trips.length}';
    if (key == _localDbMirroredKey) return;
    _localDbMirrorScheduled = true;
    Future<void>.delayed(const Duration(seconds: 2), () async {
      _localDbMirrorScheduled = false;
      await _mirrorStateToLocalDb(key);
    });
  }

  /// v2.1 P1-B：旧镜像守卫。`localDeltaTables` 开启且已有账号分区时，跳过已被事务增量
  /// 接管（delta_managed）的表；未接管/旧分区则带上 scope 与 observedCommitVersion 镜像
  /// （读取后若已有 delta 提交，`sync*` 内部守卫会再次跳过）。
  Future<void> _mirrorStateToLocalDb(String key) async {
    if (!mounted || !_state.isConfigured || _state.lastSyncTime == null) return;
    try {
      final db = await LocalDatabase.open();
      final scope = _state.accountScopeKey;
      final guardOn = SyncToggles.instance.localDeltaTables && scope.isNotEmpty;
      Future<int?> observedVersion(String table) async {
        if (!guardOn) return null;
        try {
          return (await db.readSyncState(scope, table))?.commitVersion;
        } catch (_) {
          return null;
        }
      }

      Future<void> mirrorTable(
        String table,
        Future<void> Function(int? observedCommitVersion) run,
      ) async {
        if (guardOn) {
          try {
            if (await db.isDeltaManaged(scope, table)) return;
          } catch (_) {}
        }
        final observed = await observedVersion(table);
        await run(observed);
      }

      await mirrorTable(
        'transactions',
        (v) => db.syncTransactions(
          _state.transactions,
          softDeleteMissing: true,
          scope: scope,
          observedCommitVersion: v,
        ),
      );
      await mirrorTable(
        'family_messages',
        (v) => db.syncFamilyMessages(
          _state.messages,
          softDeleteMissing: true,
          scope: scope,
          observedCommitVersion: v,
        ),
      );
      await mirrorTable(
        'trips',
        (v) => db.syncTrips(
          _state.trips,
          softDeleteMissing: true,
          scope: scope,
          observedCommitVersion: v,
        ),
      );
      _localDbMirroredKey = key;
    } catch (e) {
      // 本地库不可用（如 sqlite 动态库缺失）不影响 App：继续用 SharedPreferences 缓存。
      debugPrint('[LocalDB] 增量镜像失败（忽略）：$e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      // 后台停止 App 级 SSE 与定时轮询，避免后台持活耗电；恢复前台时重启。
      _eventsService?.stop();
      _permPollTimer?.cancel();
      _permPollTimer = null;
      // 音乐未在播放时进入后台立即释放播放器，防止空挂 AudioService 占电。
      if (LocalPlayback.instance.player != null &&
          LocalPlayback.instance.player?.playing != true) {
        LocalPlayback.instance.reset();
      }
      if (state == AppLifecycleState.detached) {
        // §13.2：正常销毁时标记干净退出；否则下次启动记为 unknown_exit。
        unawaited(SessionExitTracker.markCleanExit());
      }
      return;
    }
    if (state == AppLifecycleState.resumed) {
      unawaited(_consumeMusicShareAtRoot());
      final now = DateTime.now();
      final last = _lastResumeAt;
      _lastResumeAt = now;
      // 无论是否重复唤醒都先确保 SSE 与前台权限轮询已重启。
      _syncEventsService();
      _permPollTimer ??= Timer.periodic(const Duration(minutes: 5), (_) {
        unawaited(_state.pollPermVersionsIfDue());
      });
      // P0-D：800ms 内的重复 resume 唤醒只合并 SSE 重启，不重复整轮恢复动作。
      if (last != null &&
          now.difference(last) < const Duration(milliseconds: 800)) {
        return;
      }
      unawaited(_state.pollPermVersionsIfDue(force: true));
      // v2.0：回到前台按当前时间/数据刷新角色与情境（纯本地，不额外发定时器）。
      unawaited(_state.refreshSceneContext());
      // v2.0（widget-drift）：回到前台补推一次小组件快照（后台刷新失败/系统清理后的兜底）。
      unawaited(WidgetService.instance.syncFromState(_state));
      // v1.9 O3：App 回到前台立即补发家庭聊天本机未确认消息（pending/unknown/可重试 failed）。
      unawaited(_state.flushPendingChatMessages());
      // 自动消费后台期间捕获的支付通知（每 5 秒最多触发一次，避免频繁切换重复查询）。
      if (_state.isConfigured &&
          (last == null || now.difference(last) >= const Duration(seconds: 5))) {
        unawaited(_state.syncPendingPaymentNotifications());
      }
    }
  }

  void _showSharedSavedHint(String savedId) {
    if (!mounted) return;
    // 冷启动时首次消费可能早于首页 Scaffold 挂载：推迟到帧结束后再弹提示。
    showSharedSavedHintAfterFrame(
      _scaffoldKey,
      onOpen: () {
        if (!mounted) return;
        setState(() {
          _index = 1;
          _actionInitialTab = 3;
          _actionHighlightId = savedId;
          _inboxOpenSignal++;
        });
      },
    );
  }

  @override
  void dispose() {
    _permPollTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _state.removeListener(_syncTemplateMember);
    _state.removeListener(_syncEventsService);
    _state.removeListener(_scheduleLocalDbMirror);
    _state.removeListener(_onInitPhase);
    unawaited(_widgetActionSub?.cancel());
    _widgetActionSub = null;
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    _eventsService?.dispose();
    _eventsService = null;
    _state.eventsService = null;
    _shareWatcher.detach();
    _state.dispose();
    super.dispose();
  }

  void _openDrawer() => _scaffoldKey.currentState?.openDrawer();

  /// 深浅色一键切换：沿用既有 `state.setTheme(nextDarkMode: ...)` 持久化逻辑。
  void _toggleTheme() {
    unawaited(_state.setTheme(nextDarkMode: !_state.darkMode));
  }

  /// 侧栏「设置」：关闭抽屉并切到「我的」tab。
  void _openSettingsFromDrawer() {
    _scaffoldKey.currentState?.closeDrawer();
    if (!mounted) return;
    setState(() => _index = 3);
  }

  String? _templateMember;
  void _syncTemplateMember() {
    final id = (_state.currentMember?['id'] ?? '').toString();
    if (id == _templateMember) return;
    _templateMember = id;
    LocalPlayback.instance.changeMember(id);
    final templates = HomeTemplateStore.instance;
    templates.clearPreview();
    unawaited(templates.load(id));
  }

  ThemeData _buildTheme(Brightness brightness) {
    return buildLifeOsTheme(
      brightness: brightness,
      seed: kSeedColorOf(_state.themeKey),
      template: HomeTemplateStyle.of(
        HomeTemplateStore.instance.effectiveFor(_templateMember),
        dark: brightness == Brightness.dark,
      ),
      followTemplateAccent: _state.themeKey == 'blue',
    );
  }

  @override
  Widget build(BuildContext context) {
    // v2.1 P1-B §8 D：根部壳只跟随全局外观版本号（主题色 / 深色 / 字号）重建；
    // 普通数据刷新由各页面/卡片（HomeView、ActionPage、FamilyPage、ProfilePage、AppDrawer 等）
    // 各自订阅 AppState，不再触发 MaterialApp 整树重建。
    return ListenableBuilder(
      listenable: Listenable.merge([_state.uiRevision, HomeTemplateStore.instance]),
      builder: (context, _) {
        return MaterialApp(
          navigatorKey: _navigatorKey,
          title: 'LifeOS',
          builder:(ctx,child)=> MediaQuery(
            data:MediaQuery.of(ctx).copyWith(textScaler:TextScaler.linear(_state.fontScale)),
            child:child!),
          debugShowCheckedModeBanner: false,
          navigatorObservers: <NavigatorObserver>[_routeObserver],
          // 中文优先：日期选择器 / 时间选择器等 Material 内置文案不再显示英文
          // （如 "Sun, Dec 20 / December 2026 / Cancel / OK"）。
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
          localizationsDelegates: const [
            // ignore: deprecated_member_use
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            // ignore: deprecated_member_use
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: _buildTheme(Brightness.light),
          darkTheme: _buildTheme(Brightness.dark),
          themeMode: _state.darkMode ? ThemeMode.dark : ThemeMode.light,
          home: Builder(
            builder: (ctx) {
              final pages = [
                TodayPage(
                  state: _state,
                  onOpenSettings: () => setState(() => _index = 3),
                  onOpenFamily: () => setState(() => _index = 2),
                  onOpenDrawer: _openDrawer,
                  onUniversalScan: _openUniversalScan,
                ),
                ActionPage(
                  state: _state,
                  onOpenDrawer: _openDrawer,
                  initialTab: _actionInitialTab,
                  highlightId: _actionHighlightId,
                  addTransactionSignal: _ledgerOpenSignal,
                  inboxOpenSignal: _inboxOpenSignal,
                ),
                FamilyPage(state: _state, onOpenDrawer: _openDrawer),
                ProfilePage(state: _state, onOpenLlmAdmin: _openLlmAdmin),
              ];

              return Scaffold(
                  key: _scaffoldKey,
                  drawer: AppDrawer(
                    state: _state,
                    onOpenSettings: _openSettingsFromDrawer,
                    onToggleTheme: _toggleTheme,
                    onGlobalSearch: _openGlobalSearch,
                    onUniversalScan: _openUniversalScan,
                  ),
                  body: IndexedStack(index: _index, children: pages),
                  bottomNavigationBar: Column(mainAxisSize:MainAxisSize.min,children:[
                    ListenableBuilder(listenable:LocalPlayback.instance,builder:(ctx,_){
                      final audio=LocalPlayback.instance;
                      final track=audio.current;
                      final player=audio.player;
                      if(track==null||track.memberScope!=leisureScopeOfMember(_state.currentMember)||player==null||MediaQuery.viewInsetsOf(ctx).bottom>0)return const SizedBox.shrink();
                      return Material(color:Theme.of(ctx).colorScheme.primaryContainer,child:Row(children:[
                        const SizedBox(width:14),const Icon(Icons.album_outlined),const SizedBox(width:10),
                        Expanded(child:InkWell(onTap:()=>Navigator.push(ctx,MaterialPageRoute<void>(builder:(_)=>MusicPlayerPage(state:_state))),
                          child:Padding(padding:const EdgeInsets.symmetric(vertical:11),child:Text(track.displayName,maxLines:1,overflow:TextOverflow.ellipsis)))),
                        IconButton(tooltip:player.playing?'暂停':'播放',onPressed:audio.toggle,icon:Icon(player.playing?Icons.pause:Icons.play_arrow)),
                        IconButton(tooltip:'下一首',onPressed:player.hasNext?player.seekToNext:null,icon:const Icon(Icons.skip_next)),
                        IconButton(tooltip:'关闭播放',onPressed:audio.reset,icon:const Icon(Icons.close)),
                      ]));
                    }),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(
                            color: Theme.of(ctx).dividerColor,
                            width: 1,
                          ),
                        ),
                      ),
                      child: NavigationBar(
                        selectedIndex: _index,
                        onDestinationSelected: (i) => setState(() => _index = i),
                        destinations: const [
                          NavigationDestination(
                            icon: Icon(Icons.home_outlined),
                            selectedIcon: Icon(Icons.home_rounded),
                            label: '今日',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.assignment_outlined),
                            selectedIcon: Icon(Icons.assignment_rounded),
                            label: '行动',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.chat_bubble_outline_rounded),
                            selectedIcon: Icon(Icons.chat_bubble_rounded),
                            label: '家庭',
                          ),
                          NavigationDestination(
                            icon: Icon(Icons.person_outline_rounded),
                            selectedIcon: Icon(Icons.person_rounded),
                            label: '我的',
                          ),
                        ],
                      ),
                    ),]),
              );
            },
          ),
        );
      },
    );
  }

}
